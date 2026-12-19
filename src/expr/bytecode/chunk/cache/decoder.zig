const std = @import("std");
const runtime = @import("runtime");
const types = runtime.types;
const Value = runtime.value.Value;
const ObjectHeap = runtime.heap.ObjectHeap;
const AttrEntry = runtime.heap.AttrEntry;
const AttrPosEntry = runtime.heap.AttrPosEntry;
const rt_int = runtime.int;

const encoding = @import("../../encoding.zig");
const name_tree = @import("../../name_tree.zig");
const NameId = name_tree.NameId;
const root_name_id = name_tree.root_name_id;
const model = @import("../model.zig");
const Chunk = model.Chunk;
const builder_mod = @import("../builder.zig");
const Capture = @import("../../../compiler/types.zig").Capture;
const deferred_table = @import("../../../compiler/deferred_table.zig");
const arena_mod = @import("base").arena;

const common = @import("wire.zig");
const validator = @import("validator.zig");

const Error = common.Error;
const LoadDeps = common.LoadDeps;
const LoadResult = common.LoadResult;
const Reader = common.Reader;
const corruptAt = common.corruptAt;
const wrapErr = common.wrapErr;
const format_version = common.format_version;
const checksum_end = common.checksum_end;
const checksum_seed = common.checksum_seed;

const max_constant_depth = 1024;

// Per-thread 2-way set-associative SLRU cache for short `strtab` strings.
// Each 2-way set occupies exactly one 64-byte cache line (two 32-byte slots),
// keyed by `InternTable.token` so recreated/restored tables invalidate cleanly.
// Way 0 holds promoted (repeated) entries; way 1 absorbs cold first-seen
// strings so one-shot unique literals do not evict hot identifiers.
const str_cache_sets: usize = 4096;
const str_cache_mask: usize = str_cache_sets - 1;
const str_cache_max_len: usize = 23;

const StrCacheSlot = struct {
    hash32: u32 = 0,
    id: types.InternId = 0,
    len: u8 = 0, // 0 = empty; cached strings always have 1 <= len <= str_cache_max_len
    bytes: [str_cache_max_len]u8 = @splat(0),
};
const StrCacheSet = [2]StrCacheSlot;

comptime {
    std.debug.assert(@sizeOf(StrCacheSlot) == 32);
    std.debug.assert(@sizeOf(StrCacheSet) == 64);
}

threadlocal var str_cache: [str_cache_sets]StrCacheSet align(64) = @splat(.{ .{}, .{} });
threadlocal var str_cache_token: u64 = 0;

inline fn strSlotMatches(slot: *const StrCacheSlot, tag: u32, s: []const u8) bool {
    return slot.len == s.len and slot.hash32 == tag and std.mem.eql(u8, slot.bytes[0..s.len], s);
}

inline fn fillStrSlot(slot: *StrCacheSlot, tag: u32, id: types.InternId, s: []const u8) void {
    slot.hash32 = tag;
    slot.id = id;
    slot.len = @intCast(s.len);
    @memcpy(slot.bytes[0..s.len], s);
}

inline fn l2TagOf(h: u64) u32 {
    const raw: u32 = @truncate(h >> 32);
    return if (raw == 0) 1 else raw;
}

inline fn lookupSharedL2(
    shared: [*]std.atomic.Value(u64),
    intern: *const runtime.intern.InternTable,
    h: u64,
    s: []const u8,
) ?types.InternId {
    const l2_mask = @import("../registry.zig").ChunkRegistry.cache_str_l2_mask;
    const packed_v = shared[@truncate(h & l2_mask)].load(.acquire);
    if (packed_v != 0 and @as(u32, @truncate(packed_v >> 32)) == l2TagOf(h)) {
        const cand_id: types.InternId = @truncate(packed_v);
        if (std.mem.eql(u8, intern.get(cand_id), s)) return cand_id;
    }
    return null;
}

inline fn storeSharedL2(shared: [*]std.atomic.Value(u64), h: u64, id: types.InternId) void {
    const l2_mask = @import("../registry.zig").ChunkRegistry.cache_str_l2_mask;
    shared[@truncate(h & l2_mask)].store((@as(u64, l2TagOf(h)) << 32) | @as(u64, id), .release);
}

/// Kept `noinline` so the TLS address is formed once per `load` on the OS
/// thread currently running this fiber (safe across fiber migrations between
/// loads, while keeping the per-string loop completely call-free on hits).
noinline fn decodeStrtab(
    r: *Reader,
    intern: *runtime.intern.InternTable,
    reg: *@import("../registry.zig").ChunkRegistry,
    strtab: []types.InternId,
) Error!void {
    const token = intern.token;
    if (str_cache_token != token) {
        @memset(&str_cache, .{ .{}, .{} });
        str_cache_token = token;
    }
    const l2: ?[*]std.atomic.Value(u64) = if (intern.solo) null else reg.cacheStrL2(token);
    const cache = &str_cache;
    const bytes = r.bytes;
    var pos = r.pos;
    for (strtab) |*out| {
        if (pos >= bytes.len) {
            r.pos = pos;
            return r.corrupt(@src());
        }
        const b = bytes[pos];
        pos += 1;
        const len: usize = if (b < 0xFF) b else blk: {
            if (bytes.len - pos < 4) {
                r.pos = pos;
                return r.corrupt(@src());
            }
            const v = encoding.readU32(bytes, pos);
            pos += 4;
            break :blk v;
        };
        if (len > bytes.len - pos) {
            r.pos = pos;
            return r.corrupt(@src());
        }
        const s = bytes[pos .. pos + len];
        pos += len;

        if (len == 0) {
            out.* = 0;
            continue;
        }
        if (len <= str_cache_max_len) {
            const h = std.hash.Wyhash.hash(0, s);
            const tag: u32 = @truncate(h >> 32);
            const set = &cache[@truncate(h & str_cache_mask)];
            if (strSlotMatches(&set[0], tag, s)) {
                out.* = set[0].id;
                continue;
            }
            if (strSlotMatches(&set[1], tag, s)) {
                const hit = set[1];
                set[1] = set[0];
                set[0] = hit;
                out.* = hit.id;
                continue;
            }
            const id: types.InternId = if (l2) |shared| blk: {
                if (lookupSharedL2(shared, intern, h, s)) |hit_id| break :blk hit_id;
                const fresh = intern.intern(s) catch |e| {
                    r.pos = pos;
                    return wrapErr(e);
                };
                storeSharedL2(shared, h, fresh);
                break :blk fresh;
            } else intern.intern(s) catch |e| {
                r.pos = pos;
                return wrapErr(e);
            };
            const target = if (set[0].len == 0) &set[0] else &set[1];
            fillStrSlot(target, tag, id, s);
            out.* = id;
        } else {
            out.* = if (l2) |shared| blk: {
                const h = std.hash.Wyhash.hash(0, s);
                if (lookupSharedL2(shared, intern, h, s)) |hit_id| break :blk hit_id;
                const fresh = intern.intern(s) catch |e| {
                    r.pos = pos;
                    return wrapErr(e);
                };
                storeSharedL2(shared, h, fresh);
                break :blk fresh;
            } else intern.intern(s) catch |e| {
                r.pos = pos;
                return wrapErr(e);
            };
        }
    }
    r.pos = pos;
}

inline fn mapStr(idx: u32, strtab: []const types.InternId, debug: bool) Error!types.InternId {
    if (idx >= strtab.len) return corruptAt(@src(), debug);
    return strtab[idx];
}

inline fn validateName(biased: u32, name_node_count: u32, debug: bool) Error!NameId {
    if (biased > name_node_count) return corruptAt(@src(), debug);
    return biased;
}

fn readBoolByte(r: *Reader) Error!bool {
    const b = try r.u8_();
    if (b > 1) return r.corrupt(@src());
    return b != 0;
}

fn readSpan(r: *Reader, strtab: []const types.InternId) Error!Chunk.SourceSpan {
    const has_file = try readBoolByte(r);
    const file: ?types.InternId = if (has_file) try mapStr(try r.u32_(), strtab, r.debug) else null;
    const raw = try r.bytesN(16);
    return .{
        .file = file,
        .offset = encoding.readU32(raw, 0),
        .len = encoding.readU32(raw, 4),
        .line = encoding.readU32(raw, 8),
        .column = encoding.readU32(raw, 12),
    };
}

fn decodeAttrPosSection(
    r: *Reader,
    dst: []AttrPosEntry,
    strtab: []const types.InternId,
    default_file: ?types.InternId,
    omit_file: bool,
) Error!void {
    if (dst.len == 0) return;
    if (omit_file) {
        const file_id = default_file orelse return r.corrupt(@src());
        const raw = try r.bytesN(dst.len * 12);
        var p: usize = 0;
        for (dst) |*e| {
            const name_idx = encoding.readU32(raw, p);
            if (name_idx >= strtab.len) return r.corrupt(@src());
            e.* = .{
                .name = strtab[name_idx],
                .pos = .{
                    .file = file_id,
                    .line = encoding.readU32(raw, p + 4),
                    .column = encoding.readU32(raw, p + 8),
                },
            };
            p += 12;
        }
    } else {
        const raw = try r.bytesN(dst.len * 16);
        var p: usize = 0;
        for (dst) |*e| {
            const name_idx = encoding.readU32(raw, p);
            const file_idx = encoding.readU32(raw, p + 4);
            if (name_idx >= strtab.len or file_idx >= strtab.len) return r.corrupt(@src());
            e.* = .{
                .name = strtab[name_idx],
                .pos = .{
                    .file = strtab[file_idx],
                    .line = encoding.readU32(raw, p + 8),
                    .column = encoding.readU32(raw, p + 12),
                },
            };
            p += 16;
        }
    }
}

fn readConstant(r: *Reader, heap: *ObjectHeap, strtab: []const types.InternId, scratch: std.mem.Allocator, depth: usize) Error!Value {
    if (depth >= max_constant_depth) return r.corrupt(@src());
    const tag = try r.u8_();
    switch (tag) {
        0 => return Value.null_val,
        1 => return Value.boolVal(false),
        2 => return Value.boolVal(true),
        3 => {
            const v = try r.i64_();
            return rt_int.make(heap, v) catch return error.OutOfMemory;
        },
        4 => {
            const bits = try r.u64_();
            return Value.float(@bitCast(bits));
        },
        5 => return Value.string(try mapStr(try r.u32_(), strtab, r.debug)),
        6 => return Value.path(try mapStr(try r.u32_(), strtab, r.debug)),
        7 => {
            const count = try r.u32_();
            if (count > (r.bytes.len - r.pos) / 5) return r.corrupt(@src());
            var stack_entries: [16]AttrEntry = undefined;
            const entries = if (count <= stack_entries.len)
                stack_entries[0..count]
            else
                scratch.alloc(AttrEntry, count) catch return error.OutOfMemory;
            for (entries) |*e| {
                const name = try mapStr(try r.u32_(), strtab, r.debug);
                const val = try readConstant(r, heap, strtab, scratch, depth + 1);
                e.* = .{ .name = name, .value = val };
            }
            const position_count = try r.u32_();
            if (position_count > count or position_count > (r.bytes.len - r.pos) / 16) return r.corrupt(@src());
            var stack_positions: [16]AttrPosEntry = undefined;
            const positions = if (position_count <= stack_positions.len)
                stack_positions[0..position_count]
            else
                scratch.alloc(AttrPosEntry, position_count) catch return error.OutOfMemory;
            try decodeAttrPosSection(r, positions, strtab, null, false);
            // Both arrays were serialized in the writer's intern order;
            // `addAttrsWithPositions` restores the reader's order for both.
            const id = heap.addAttrsWithPositions(entries, positions) catch |e| return wrapErr(e);
            return Value.attrs(id);
        },
        8 => {
            const count = try r.u32_();
            if (count > r.bytes.len - r.pos) return r.corrupt(@src());
            var stack_items: [16]Value = undefined;
            const items = if (count <= stack_items.len)
                stack_items[0..count]
            else
                scratch.alloc(Value, count) catch return error.OutOfMemory;
            for (items) |*it| it.* = try readConstant(r, heap, strtab, scratch, depth + 1);
            const id = heap.addList(items) catch |e| return wrapErr(e);
            return Value.list(id);
        },
        9 => return Value.builtin(try r.u16_()),
        else => return r.corrupt(@src()),
    }
}

const UnitSlabs = struct {
    backing: []align(8) u8,
    chunks: []Chunk,
    consts: []Value,
    fargs: []AttrEntry,
    attr_pos: []AttrPosEntry,
    farg_pos: []AttrPosEntry,
    smap: []Chunk.SourceMapEntry,
    attr_names: []types.InternId,
    code: []u8,
    caps: []u8,
};

fn alignUp(off: usize, comptime T: type) usize {
    return std.mem.alignForward(usize, off, @alignOf(T));
}

fn allocUnitSlabs(
    allocator: std.mem.Allocator,
    chunk_count: usize,
    total_code_bytes: usize,
    total_const_count: usize,
    total_attr_names: usize,
    total_attr_pos: usize,
    total_fargs: usize,
    total_farg_pos: usize,
    total_capture_bytes: usize,
    total_source_map: usize,
) Error!UnitSlabs {
    const max_align = comptime @max(
        @alignOf(Chunk),
        @max(
            @alignOf(Value),
            @max(
                @alignOf(AttrEntry),
                @max(@alignOf(AttrPosEntry), @alignOf(Chunk.SourceMapEntry)),
            ),
        ),
    );
    comptime std.debug.assert(max_align <= 8);
    var off: usize = 0;
    const chunks_off = off;
    off += chunk_count * @sizeOf(Chunk);
    const consts_off = alignUp(off, Value);
    off = consts_off + total_const_count * @sizeOf(Value);
    const fargs_off = alignUp(off, AttrEntry);
    off = fargs_off + total_fargs * @sizeOf(AttrEntry);
    const attr_pos_off = alignUp(off, AttrPosEntry);
    off = attr_pos_off + total_attr_pos * @sizeOf(AttrPosEntry);
    const farg_pos_off = alignUp(off, AttrPosEntry);
    off = farg_pos_off + total_farg_pos * @sizeOf(AttrPosEntry);
    const smap_off = alignUp(off, Chunk.SourceMapEntry);
    off = smap_off + total_source_map * @sizeOf(Chunk.SourceMapEntry);
    const attr_names_off = alignUp(off, types.InternId);
    off = attr_names_off + total_attr_names * @sizeOf(types.InternId);
    const code_off = off;
    off = code_off + total_code_bytes;
    const caps_off = off;
    off = caps_off + total_capture_bytes;

    // Single exact-sized 8-byte-aligned backing buffer for the unit: avoids
    // ArenaAllocator's 1.5x growth slack while remaining completely lock-free.
    const backing = allocator.alignedAlloc(u8, .@"8", off) catch return error.OutOfMemory;
    const base = backing.ptr;

    const sliceAt = struct {
        fn f(comptime T: type, ptr: [*]u8, byte_off: usize, count: usize) []T {
            if (count == 0) return &.{};
            const typed: [*]T = @ptrCast(@alignCast(ptr + byte_off));
            return typed[0..count];
        }
    }.f;

    return .{
        .backing = backing,
        .chunks = sliceAt(Chunk, base, chunks_off, chunk_count),
        .consts = sliceAt(Value, base, consts_off, total_const_count),
        .fargs = sliceAt(AttrEntry, base, fargs_off, total_fargs),
        .attr_pos = sliceAt(AttrPosEntry, base, attr_pos_off, total_attr_pos),
        .farg_pos = sliceAt(AttrPosEntry, base, farg_pos_off, total_farg_pos),
        .smap = sliceAt(Chunk.SourceMapEntry, base, smap_off, total_source_map),
        .attr_names = sliceAt(types.InternId, base, attr_names_off, total_attr_names),
        .code = sliceAt(u8, base, code_off, total_code_bytes),
        .caps = sliceAt(u8, base, caps_off, total_capture_bytes),
    };
}

inline fn readCompactFrom(bytes: []const u8, pos: *usize, debug: bool) Error!u32 {
    if (pos.* >= bytes.len) return corruptAt(@src(), debug);
    const b = bytes[pos.*];
    pos.* += 1;
    if (b < 0xFF) return b;
    if (bytes.len - pos.* < 4) return corruptAt(@src(), debug);
    const v = encoding.readU32(bytes, pos.*);
    pos.* += 4;
    return v;
}

fn takeSlice(comptime T: type, slab: []T, cursor: *usize, count: usize, debug: bool) Error![]T {
    if (count == 0) return &.{};
    if (count > slab.len - cursor.*) return corruptAt(@src(), debug);
    const out = slab[cursor.* .. cursor.* + count];
    cursor.* += count;
    return out;
}

const CommitContext = struct {
    deps: LoadDeps,
    chunks: []Chunk,
    patches: *const validator.PatchList,
    deferred_entries: []const deferred_table.Entry,
    deferred_ids: []u32,

    fn prepare(raw: *anyopaque, chunk_ids: []const types.ChunkId) anyerror!void {
        const self: *CommitContext = @ptrCast(@alignCast(raw));
        const first_chunk_id = chunk_ids[0];
        std.debug.assert(chunk_ids[chunk_ids.len - 1] == first_chunk_id + @as(types.ChunkId, @intCast(chunk_ids.len - 1)));
        // Only narrow-chunk-id blobs can fail `error.Unfit` here; check the
        // precomputed maximum narrow ordinal in O(1) before mutating anything.
        if (self.patches.has_narrow_chunk_id and
            @as(u64, first_chunk_id) + self.patches.max_narrow_chunk_ordinal > 0xFFFF)
        {
            return error.Unfit;
        }
        if (self.deferred_entries.len > 0) {
            try self.deps.deferred.registerBatch(self.deferred_entries, self.deferred_ids);
            const first_deferred_id = self.deferred_ids[0];
            std.debug.assert(self.deferred_ids[self.deferred_ids.len - 1] == first_deferred_id + @as(u32, @intCast(self.deferred_ids.len - 1)));
            for (self.patches.deferred_b4.items) |ptr| {
                const cur = std.mem.readInt(u32, ptr[0..4], .little);
                std.mem.writeInt(u32, ptr[0..4], cur + first_deferred_id, .little);
            }
        }
        for (self.patches.chunk_b4.items) |ptr| {
            const cur = std.mem.readInt(u32, ptr[0..4], .little);
            std.mem.writeInt(u32, ptr[0..4], cur + first_chunk_id, .little);
        }
        if (self.patches.has_narrow_chunk_id) {
            const delta: u16 = @intCast(first_chunk_id);
            for (self.patches.chunk_b2.items) |ptr| {
                const cur = std.mem.readInt(u16, ptr[0..2], .little);
                std.mem.writeInt(u16, ptr[0..2], cur + delta, .little);
            }
        }
        for (self.patches.trivial_closure_chunks.items) |idx| {
            switch (self.chunks[idx].scheduling.trivial) {
                .closure_zero => |*cid| cid.* += first_chunk_id,
                .closure_captures => |*cc| cc.closure_chunk_id += first_chunk_id,
                else => unreachable,
            }
        }
    }
};

pub fn load(bytes: []const u8, deps: LoadDeps) Error!LoadResult {
    var r: Reader = .{ .bytes = bytes, .debug = deps.debug };
    const magic = try r.bytesN(4);
    if (!std.mem.eql(u8, magic, "FIXC")) return r.corrupt(@src());
    const version = try r.u32_();
    if (version != format_version) return error.Stale;
    // Single whole-payload integrity pass before any deserialization: a torn
    // write or bit flip never reaches the operand decoders.
    const sum = try r.u64_();
    if (sum != std.hash.Wyhash.hash(checksum_seed, bytes[checksum_end..])) return r.corrupt(@src());

    const hdr = try r.bytesN(common.header_size - checksum_end);
    const chunk_count = encoding.readU32(hdr, 0);
    const deferred_count = encoding.readU32(hdr, 4);
    const scope_count = encoding.readU32(hdr, 8);
    const strtab_count = encoding.readU32(hdr, 12);
    const name_node_count = encoding.readU32(hdr, 16);
    const top_ordinal = encoding.readU32(hdr, 20);
    const unit_flags = encoding.readU32(hdr, 24);
    const default_file_stridx = encoding.readU32(hdr, 28);
    const total_code_bytes = encoding.readU32(hdr, 32);
    const total_const_count = encoding.readU32(hdr, 36);
    const total_attr_names = encoding.readU32(hdr, 40);
    const total_attr_pos = encoding.readU32(hdr, 44);
    const total_fargs = encoding.readU32(hdr, 48);
    const total_farg_pos = encoding.readU32(hdr, 52);
    const total_capture_bytes = encoding.readU32(hdr, 56);
    const total_source_map = encoding.readU32(hdr, 60);

    if (chunk_count == 0 or top_ordinal >= chunk_count) return r.corrupt(@src());
    if (unit_flags & ~common.unit_flags_valid_mask != 0) return r.corrupt(@src());
    if (total_capture_bytes % 3 != 0) return r.corrupt(@src());

    const smap_compact = (unit_flags & common.unit_flag_smap_compact) != 0;
    const attr_pos_default_file = (unit_flags & common.unit_flag_attr_pos_default_file) != 0;
    const has_default_file = (unit_flags & common.unit_flag_has_default_file) != 0;
    if (attr_pos_default_file and !has_default_file) return r.corrupt(@src());
    if (!has_default_file and default_file_stridx != std.math.maxInt(u32)) return r.corrupt(@src());

    // Bound every header total against remaining wire bytes BEFORE allocating
    // scratch or slab buffers so a corrupt header cannot trigger OOM.
    {
        const attr_pos_stride: u64 = if (attr_pos_default_file) 12 else 16;
        const smap_min_stride: u64 = if (smap_compact) 16 else 25;
        const min_wire: u64 =
            @as(u64, strtab_count) +
            @as(u64, name_node_count) * 9 +
            @as(u64, scope_count) * 2 +
            @as(u64, deferred_count) * 18 +
            @as(u64, chunk_count) * 10 +
            @as(u64, total_code_bytes) +
            @as(u64, total_capture_bytes) +
            @as(u64, total_attr_names) * 4 +
            @as(u64, total_attr_pos) * attr_pos_stride +
            @as(u64, total_fargs) * 5 +
            @as(u64, total_farg_pos) * attr_pos_stride +
            @as(u64, total_const_count) +
            @as(u64, total_source_map) * smap_min_stride;
        if (min_wire > bytes.len - r.pos) return r.corrupt(@src());
    }

    var base_arena = arena_mod.ArenaAllocator.init(deps.allocator);
    defer base_arena.deinit();
    const scratch = base_arena.allocator();

    const strtab = scratch.alloc(types.InternId, strtab_count) catch return error.OutOfMemory;
    try decodeStrtab(&r, deps.intern, deps.registry, strtab);

    const default_file: ?types.InternId = if (has_default_file)
        try mapStr(default_file_stridx, strtab, r.debug)
    else
        null;

    const name_raw = try r.bytesN(@as(usize, name_node_count) * 9);
    const name_nodes = scratch.alloc(name_tree.NameTree.Node, name_node_count) catch return error.OutOfMemory;
    for (name_nodes, 0..) |*slot, i| {
        const off = i * 9;
        const parent_biased = encoding.readU32(name_raw, off);
        const seg_stridx = encoding.readU32(name_raw, off + 4);
        const syn_byte = name_raw[off + 8];
        if (syn_byte > 1 or parent_biased > i) return r.corrupt(@src());
        const seg_id = try mapStr(seg_stridx, strtab, r.debug);
        slot.* = .{
            .parent = parent_biased,
            .segment = seg_id,
            .synthetic = syn_byte != 0,
        };
    }

    const scopes = scratch.alloc([]const Capture, scope_count) catch return error.OutOfMemory;
    for (scopes) |*scope| {
        const capture_count = try r.u16_();
        const cap_raw = try r.bytesN(@as(usize, capture_count) * 7);
        const caps = scratch.alloc(Capture, capture_count) catch return error.OutOfMemory;
        for (caps, 0..) |*cap, ci| {
            const off = ci * 7;
            const kind_byte = cap_raw[off];
            if (kind_byte > 1) return r.corrupt(@src());
            const index = encoding.readU16(cap_raw, off + 1);
            const nid = try mapStr(encoding.readU32(cap_raw, off + 3), strtab, r.debug);
            cap.* = .{
                .name = deps.intern.get(nid),
                .name_id = nid,
                .kind = if (kind_byte == 0) .local else .upvalue,
                .index = index,
            };
        }
        scope.* = deps.deferred.adoptScope(caps) catch |e| return wrapErr(e);
    }

    const deferred_entries = scratch.alloc(deferred_table.Entry, deferred_count) catch return error.OutOfMemory;
    if (deferred_count > 0) {
        const base_path = deps.deferred.internPath(deps.base_path) catch |e| return wrapErr(e);
        const source_path = deps.deferred.internPath(deps.source_path) catch |e| return wrapErr(e);
        const def_raw = try r.bytesN(@as(usize, deferred_count) * 18);
        for (deferred_entries, 0..) |*entry, di| {
            const off = di * 18;
            const offset = encoding.readU32(def_raw, off);
            const span_len = encoding.readU32(def_raw, off + 4);
            const span_end = std.math.add(u32, offset, span_len) catch return r.corrupt(@src());
            if (@as(usize, span_end) > deps.source.len) return r.corrupt(@src());
            const name_biased = encoding.readU32(def_raw, off + 8);
            const with_count = encoding.readU16(def_raw, off + 12);
            const scope_ordinal = encoding.readU32(def_raw, off + 14);
            if (scope_ordinal >= scope_count) return r.corrupt(@src());
            if (with_count > scopes[scope_ordinal].len) return r.corrupt(@src());

            const node = deps.ast_arena.createNode(.elided, .{ .atom = .{ .offset = offset, .len = span_len } }) catch return error.OutOfMemory;
            const name_id = try validateName(name_biased, name_node_count, r.debug);

            entry.* = .{
                .node = node,
                .scope = scopes[scope_ordinal],
                .with_count = with_count,
                .source = deps.source,
                .base_path = base_path,
                .source_path = source_path,
                .source_file_id = null,
                .policy = deps.policy,
                .name_id = name_id,
            };
        }
    }

    const slabs = try allocUnitSlabs(
        deps.allocator,
        chunk_count,
        total_code_bytes,
        total_const_count,
        total_attr_names,
        total_attr_pos,
        total_fargs,
        total_farg_pos,
        total_capture_bytes,
        total_source_map,
    );
    var slab_committed = false;
    errdefer if (!slab_committed) deps.allocator.free(slabs.backing);

    const new_chunk_ids = scratch.alloc(types.ChunkId, chunk_count) catch return error.OutOfMemory;
    const names = scratch.alloc(NameId, chunk_count) catch return error.OutOfMemory;

    // Decode compact chunk metadata using register-local cursor and assign
    // contiguous slices out of `slabs`, skipping empty-flag slice lookups.
    var code_pos: usize = 0;
    var const_pos: usize = 0;
    var attr_names_pos: usize = 0;
    var attr_pos_pos: usize = 0;
    var fargs_pos: usize = 0;
    var farg_pos_pos: usize = 0;
    var caps_pos: usize = 0;
    var smap_pos: usize = 0;
    var pos = r.pos;

    for (names, slabs.chunks) |*name_out, *chunk_out| {
        if (bytes.len - pos < 12) return r.corrupt(@src());
        const flags = encoding.readU32(bytes, pos);
        if (flags & ~common.chunk_flags_valid_mask != 0) return r.corrupt(@src());
        const name_id = try validateName(encoding.readU32(bytes, pos + 4), name_node_count, r.debug);
        const local_count = encoding.readU16(bytes, pos + 8);
        const code_len_small = encoding.readU16(bytes, pos + 10);
        pos += 12;
        const code_len: usize = if (code_len_small < 0xFFFF) code_len_small else blk: {
            if (bytes.len - pos < 4) return r.corrupt(@src());
            const v = encoding.readU32(bytes, pos);
            pos += 4;
            break :blk v;
        };

        var arity: u16 = 1;
        var strict_params: u8 = 0;
        if ((flags & common.chunk_flag_non_default_arity) != 0) {
            if (bytes.len - pos < 3) return r.corrupt(@src());
            arity = encoding.readU16(bytes, pos);
            strict_params = bytes[pos + 2];
            pos += 3;
            if (arity == 0 or arity > types.max_uncurry_arity) return r.corrupt(@src());
            if (arity > 1 and local_count < arity) return r.corrupt(@src());
            if (arity == 1 and strict_params != 0) return r.corrupt(@src());
            if (arity > 1) {
                const allowed: u8 = if (arity >= 8) std.math.maxInt(u8) else (@as(u8, 1) << @intCast(arity)) - 1;
                if (strict_params & ~allowed != 0) return r.corrupt(@src());
            }
        }

        const forced: u64 = if ((flags & common.chunk_flag_has_forced_upvalues) != 0) blk: {
            if (bytes.len - pos < 8) return r.corrupt(@src());
            const v = std.mem.readInt(u64, bytes[pos..][0..8], .little);
            pos += 8;
            break :blk v;
        } else 0;
        const deep: u64 = if ((flags & common.chunk_flag_deep_differs) != 0) blk: {
            if (bytes.len - pos < 8) return r.corrupt(@src());
            const v = std.mem.readInt(u64, bytes[pos..][0..8], .little);
            pos += 8;
            break :blk v;
        } else forced;
        const strict_via_upvalue: ?u16 = if ((flags & common.chunk_flag_has_strict_via_upvalue) != 0) blk: {
            if (bytes.len - pos < 2) return r.corrupt(@src());
            const v = encoding.readU16(bytes, pos);
            pos += 2;
            break :blk v;
        } else null;

        const lp_tag = (flags & common.chunk_flag_lp_mask) >> common.chunk_flag_lp_shift;
        const lambda_pattern: model.LambdaPattern = switch (lp_tag) {
            0 => .none,
            1 => blk: {
                if (bytes.len - pos < 4) return r.corrupt(@src());
                const sid = try mapStr(encoding.readU32(bytes, pos), strtab, r.debug);
                pos += 4;
                break :blk .{ .var_pat = sid };
            },
            2 => blk: {
                if (bytes.len - pos < 5) return r.corrupt(@src());
                const bind_id = try mapStr(encoding.readU32(bytes, pos), strtab, r.debug);
                const bits = bytes[pos + 4];
                pos += 5;
                if (bits > 3) return r.corrupt(@src());
                break :blk .{ .attrs_pat = .{
                    .bind_name = bind_id,
                    .has_bind = (bits & 1) != 0,
                    .ellipsis = (bits & 2) != 0,
                } };
            },
            else => return r.corrupt(@src()),
        };

        const has_body_span = (flags & common.chunk_flag_has_body_span) != 0;
        const body_span_compact = (flags & common.chunk_flag_body_span_compact) != 0;
        if (body_span_compact and !has_body_span) return r.corrupt(@src());
        const body_span: ?Chunk.SourceSpan = if (!has_body_span) null else if (body_span_compact) blk: {
            if (bytes.len - pos < 12) return r.corrupt(@src());
            const sp: Chunk.SourceSpan = .{
                .file = default_file,
                .offset = encoding.readU32(bytes, pos),
                .len = encoding.readU16(bytes, pos + 4),
                .column = encoding.readU16(bytes, pos + 6),
                .line = encoding.readU32(bytes, pos + 8),
            };
            pos += 12;
            break :blk sp;
        } else blk: {
            r.pos = pos;
            const sp = try readSpan(&r, strtab);
            pos = r.pos;
            break :blk sp;
        };

        const constants: []Value = if ((flags & common.chunk_flag_has_consts) != 0)
            try takeSlice(Value, slabs.consts, &const_pos, try readCompactFrom(bytes, &pos, r.debug), r.debug)
        else
            &.{};
        var attr_names: []const types.InternId = &.{};
        var attr_pos: []const AttrPosEntry = &.{};
        if ((flags & common.chunk_flag_has_attrs) != 0) {
            attr_names = try takeSlice(types.InternId, slabs.attr_names, &attr_names_pos, try readCompactFrom(bytes, &pos, r.debug), r.debug);
            attr_pos = try takeSlice(AttrPosEntry, slabs.attr_pos, &attr_pos_pos, try readCompactFrom(bytes, &pos, r.debug), r.debug);
        }
        var function_args: []const AttrEntry = &.{};
        var function_arg_pos: []const AttrPosEntry = &.{};
        if ((flags & common.chunk_flag_has_fargs) != 0) {
            function_args = try takeSlice(AttrEntry, slabs.fargs, &fargs_pos, try readCompactFrom(bytes, &pos, r.debug), r.debug);
            function_arg_pos = try takeSlice(AttrPosEntry, slabs.farg_pos, &farg_pos_pos, try readCompactFrom(bytes, &pos, r.debug), r.debug);
        }
        const capture_bytes: []const u8 = if ((flags & common.chunk_flag_has_caps) != 0) blk: {
            const caps_len = try readCompactFrom(bytes, &pos, r.debug);
            if (caps_len % 3 != 0) return r.corrupt(@src());
            break :blk try takeSlice(u8, slabs.caps, &caps_pos, caps_len, r.debug);
        } else &.{};
        const source_map: []const Chunk.SourceMapEntry = if ((flags & common.chunk_flag_has_smap) != 0)
            try takeSlice(Chunk.SourceMapEntry, slabs.smap, &smap_pos, try readCompactFrom(bytes, &pos, r.debug), r.debug)
        else
            &.{};

        name_out.* = name_id;
        chunk_out.* = .{
            .code = try takeSlice(u8, slabs.code, &code_pos, code_len, r.debug),
            .constants = constants,
            .local_count = local_count,
            .arity = arity,
            .strict_params = strict_params,
            .scheduling = .{
                .body_is_substantial = (flags & common.chunk_flag_body_is_substantial) != 0,
                .spec_band_small = (flags & common.chunk_flag_spec_band_small) != 0,
                .strictness = .{ .forced_upvalues = forced, .deep_upvalues = deep },
                .trivial = .none,
                .strict_param = (flags & common.chunk_flag_strict_param) != 0,
                .pinned_thunk = (flags & common.chunk_flag_pinned_thunk) != 0,
                .strict_via_upvalue = strict_via_upvalue,
            },
            .function_args = function_args,
            .function_arg_pos = function_arg_pos,
            .attr_pos = attr_pos,
            .attr_names = attr_names,
            .capture_bytes = capture_bytes,
            .source_map = source_map,
            .body_span = body_span,
            .lambda_pattern = lambda_pattern,
        };
    }
    r.pos = pos;

    if (code_pos != total_code_bytes or
        const_pos != total_const_count or
        attr_names_pos != total_attr_names or
        attr_pos_pos != total_attr_pos or
        fargs_pos != total_fargs or
        farg_pos_pos != total_farg_pos or
        caps_pos != total_capture_bytes or
        smap_pos != total_source_map)
    {
        return r.corrupt(@src());
    }

    // Bulk section decodes: one bounds check + tight linear pass per section.
    if (total_code_bytes > 0) {
        const code_raw = try r.bytesN(total_code_bytes);
        @memcpy(slabs.code, code_raw);
    }
    if (total_capture_bytes > 0) {
        const caps_raw = try r.bytesN(total_capture_bytes);
        var ci: usize = 0;
        while (ci < caps_raw.len) : (ci += 3) {
            if (caps_raw[ci] > 1) return r.corrupt(@src());
        }
        @memcpy(slabs.caps, caps_raw);
    }
    if (total_attr_names > 0) {
        const an_raw = try r.bytesN(@as(usize, total_attr_names) * 4);
        var p: usize = 0;
        for (slabs.attr_names) |*dst| {
            const idx = encoding.readU32(an_raw, p);
            if (idx >= strtab.len) return r.corrupt(@src());
            dst.* = strtab[idx];
            p += 4;
        }
    }
    try decodeAttrPosSection(&r, slabs.attr_pos, strtab, default_file, attr_pos_default_file);
    if (total_fargs > 0) {
        const fa_raw = try r.bytesN(@as(usize, total_fargs) * 5);
        var p: usize = 0;
        for (slabs.fargs) |*e| {
            const idx = encoding.readU32(fa_raw, p);
            const b = fa_raw[p + 4];
            if (idx >= strtab.len or b > 1) return r.corrupt(@src());
            e.* = .{ .name = strtab[idx], .value = Value.boolVal(b != 0) };
            p += 5;
        }
    }
    try decodeAttrPosSection(&r, slabs.farg_pos, strtab, default_file, attr_pos_default_file);
    for (slabs.consts) |*c| c.* = try readConstant(&r, deps.heap, strtab, scratch, 0);

    if (total_source_map > 0) {
        if (smap_compact) {
            const sm_raw = try r.bytesN(@as(usize, total_source_map) * 16);
            var p: usize = 0;
            for (slabs.chunks) |chunk| {
                const limit = chunk.code.len;
                for (@constCast(chunk.source_map)) |*sm| {
                    const start: u32 = encoding.readU16(sm_raw, p);
                    const end: u32 = encoding.readU16(sm_raw, p + 2);
                    if (start > end or end > limit) return r.corrupt(@src());
                    sm.* = .{
                        .start = start,
                        .end = end,
                        .span = .{
                            .file = default_file,
                            .offset = encoding.readU32(sm_raw, p + 4),
                            .len = encoding.readU16(sm_raw, p + 8),
                            .column = encoding.readU16(sm_raw, p + 10),
                            .line = encoding.readU32(sm_raw, p + 12),
                        },
                    };
                    p += 16;
                }
            }
            std.debug.assert(p == sm_raw.len);
        } else {
            for (slabs.chunks) |chunk| {
                const limit = chunk.code.len;
                for (@constCast(chunk.source_map)) |*sm| {
                    const se_raw = try r.bytesN(8);
                    const start = encoding.readU32(se_raw, 0);
                    const end = encoding.readU32(se_raw, 4);
                    if (start > end or end > limit) return r.corrupt(@src());
                    sm.* = .{ .start = start, .end = end, .span = try readSpan(&r, strtab) };
                }
            }
        }
    }
    if (r.pos != bytes.len) return r.corrupt(@src());

    var patches: validator.PatchList = .{};
    patches.chunk_b4.ensureTotalCapacity(scratch, chunk_count) catch return error.OutOfMemory;
    if (deferred_count > 0) {
        patches.deferred_b4.ensureTotalCapacity(scratch, deferred_count) catch return error.OutOfMemory;
    }
    for (slabs.chunks, 0..) |*chunk, i| {
        try validator.validateAndRemapInterns(
            @constCast(chunk.code),
            @intCast(i),
            deferred_count,
            strtab,
            @intCast(chunk.constants.len),
            chunk.attr_names,
            @constCast(chunk.attr_pos),
            @intCast(chunk.capture_bytes.len),
            &patches,
            scratch,
            deps.debug,
        );
        // Classify trivial shapes lock-free now that intern operands are
        // remapped; `.closure_zero`/`.closure_captures` still carry unit-local
        // ordinals and get shifted by `first_chunk_id` inside `prepare`.
        const trivial: model.TrivialBody = if (chunk.scheduling.pinned_thunk)
            .none
        else
            builder_mod.classifyTrivialBody(chunk.code, chunk.constants, chunk.local_count);
        chunk.scheduling.trivial = trivial;
        switch (trivial) {
            .closure_zero, .closure_captures => patches.trivial_closure_chunks.append(scratch, @intCast(i)) catch return error.OutOfMemory,
            else => {},
        }
    }

    if (name_node_count > 0) {
        const first_name_idx = deps.registry.registerNameBatch(name_nodes) catch |e| return wrapErr(e);
        for (names) |*name| {
            if (name.* != root_name_id) name.* += first_name_idx;
        }
        for (deferred_entries) |*entry| {
            if (entry.name_id != root_name_id) entry.name_id += first_name_idx;
        }
    }

    const new_deferred_ids = scratch.alloc(u32, deferred_count) catch return error.OutOfMemory;
    var commit: CommitContext = .{
        .deps = deps,
        .chunks = slabs.chunks,
        .patches = &patches,
        .deferred_entries = deferred_entries,
        .deferred_ids = new_deferred_ids,
    };
    deps.registry.registerNamedBatchSlab(
        slabs.chunks,
        names,
        new_chunk_ids,
        .{ .allocator = deps.allocator, .bytes = slabs.backing },
        &commit,
        CommitContext.prepare,
    ) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unfit => return error.Unfit,
        error.Corrupt => return error.Corrupt,
        error.Stale => return error.Stale,
        else => return error.Uncacheable,
    };
    slab_committed = true;

    return .{
        .top = new_chunk_ids[top_ordinal],
        .chunk_count = chunk_count,
        .deferred_count = deferred_count,
    };
}
