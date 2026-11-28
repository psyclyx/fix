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

fn mapStr(idx: u32, strtab: []const types.InternId, debug: bool) Error!types.InternId {
    if (idx >= strtab.len) return corruptAt(@src(), debug);
    return strtab[idx];
}

fn validateName(biased: u32, name_node_count: u32, debug: bool) Error!NameId {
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
    const offset = try r.u32_();
    const len = try r.u32_();
    const line = try r.u32_();
    const column = try r.u32_();
    return .{ .file = file, .offset = offset, .len = len, .line = line, .column = column };
}

fn readOptSpan(r: *Reader, strtab: []const types.InternId) Error!?Chunk.SourceSpan {
    if (!(try readBoolByte(r))) return null;
    return try readSpan(r, strtab);
}

fn readAttrPosEntry(r: *Reader, strtab: []const types.InternId) Error!AttrPosEntry {
    const name = try mapStr(try r.u32_(), strtab, r.debug);
    const file = try mapStr(try r.u32_(), strtab, r.debug);
    const line = try r.u32_();
    const column = try r.u32_();
    return .{ .name = name, .pos = .{ .file = file, .line = line, .column = column } };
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
            const entries = scratch.alloc(AttrEntry, count) catch return error.OutOfMemory;
            for (entries) |*e| {
                const name = try mapStr(try r.u32_(), strtab, r.debug);
                const val = try readConstant(r, heap, strtab, scratch, depth + 1);
                e.* = .{ .name = name, .value = val };
            }
            const position_count = try r.u32_();
            if (position_count > count) return r.corrupt(@src());
            const positions = scratch.alloc(AttrPosEntry, position_count) catch return error.OutOfMemory;
            for (positions) |*position| position.* = try readAttrPosEntry(r, strtab);
            // Both arrays were serialized in the writer's intern order;
            // `addAttrsWithPositions` restores the reader's order for both.
            const id = heap.addAttrsWithPositions(entries, positions) catch |e| return wrapErr(e);
            return Value.attrs(id);
        },
        8 => {
            const count = try r.u32_();
            const items = scratch.alloc(Value, count) catch return error.OutOfMemory;
            for (items) |*it| it.* = try readConstant(r, heap, strtab, scratch, depth + 1);
            const id = heap.addList(items) catch |e| return wrapErr(e);
            return Value.list(id);
        },
        9 => return Value.builtin(try r.u16_()),
        else => return r.corrupt(@src()),
    }
}

const LoadedChunk = struct {
    name: NameId,
    chunk: Chunk,
};

fn decodeChunk(
    r: *Reader,
    deps: LoadDeps,
    unit_alloc: std.mem.Allocator,
    strtab: []const types.InternId,
    name_node_count: u32,
    scratch: std.mem.Allocator,
) Error!LoadedChunk {
    const name_id = try validateName(try r.u32_(), name_node_count, r.debug);

    const local_count = try r.u16_();
    const arity = try r.u16_();
    const strict_params = try r.u8_();
    if (arity == 0 or arity > types.max_uncurry_arity) return r.corrupt(@src());
    if (arity > 1 and local_count < arity) return r.corrupt(@src());
    if (arity == 1 and strict_params != 0) return r.corrupt(@src());
    if (arity > 1) {
        const allowed: u8 = if (arity >= 8) std.math.maxInt(u8) else (@as(u8, 1) << @intCast(arity)) - 1;
        if (strict_params & ~allowed != 0) return r.corrupt(@src());
    }

    const forced = try r.u64_();
    const deep = try r.u64_();
    const body_is_substantial = try readBoolByte(r);
    const spec_band_small = try readBoolByte(r);
    const strict_param = try readBoolByte(r);
    const svu_present = try readBoolByte(r);
    const svu_val = try r.u16_();
    const strict_via_upvalue: ?u16 = if (svu_present) svu_val else null;

    const lp_tag = try r.u8_();
    const lambda_pattern: model.LambdaPattern = switch (lp_tag) {
        0 => .none,
        1 => .{ .var_pat = try mapStr(try r.u32_(), strtab, r.debug) },
        2 => blk: {
            const bind_id = try mapStr(try r.u32_(), strtab, r.debug);
            const has_bind = try readBoolByte(r);
            const ellipsis = try readBoolByte(r);
            break :blk .{ .attrs_pat = .{ .bind_name = bind_id, .has_bind = has_bind, .ellipsis = ellipsis } };
        },
        else => return r.corrupt(@src()),
    };

    const body_span = try readOptSpan(r, strtab);

    const code_len = try r.u32_();
    const code_src = try r.bytesN(code_len);
    const code = unit_alloc.dupe(u8, code_src) catch return error.OutOfMemory;

    const const_count = try r.u32_();
    const constants = unit_alloc.alloc(Value, const_count) catch return error.OutOfMemory;
    for (constants) |*c| c.* = try readConstant(r, deps.heap, strtab, scratch, 0);

    const attr_names_count = try r.u32_();
    const attr_names = unit_alloc.alloc(types.InternId, attr_names_count) catch return error.OutOfMemory;
    for (attr_names) |*a| a.* = try mapStr(try r.u32_(), strtab, r.debug);

    const attr_pos_count = try r.u32_();
    const attr_pos = unit_alloc.alloc(AttrPosEntry, attr_pos_count) catch return error.OutOfMemory;
    for (attr_pos) |*e| e.* = try readAttrPosEntry(r, strtab);

    const function_args_count = try r.u32_();
    const function_args = unit_alloc.alloc(AttrEntry, function_args_count) catch return error.OutOfMemory;
    for (function_args) |*e| {
        const name = try mapStr(try r.u32_(), strtab, r.debug);
        const is_bool = try readBoolByte(r);
        e.* = .{ .name = name, .value = Value.boolVal(is_bool) };
    }

    const function_arg_pos_count = try r.u32_();
    const function_arg_pos = unit_alloc.alloc(AttrPosEntry, function_arg_pos_count) catch return error.OutOfMemory;
    for (function_arg_pos) |*e| e.* = try readAttrPosEntry(r, strtab);

    const capture_bytes_len = try r.u32_();
    const capture_src = try r.bytesN(capture_bytes_len);
    if (capture_src.len % 3 != 0) return r.corrupt(@src());
    {
        var ci: usize = 0;
        while (ci < capture_src.len) : (ci += 3) {
            if (capture_src[ci] > 1) return r.corrupt(@src());
        }
    }
    const capture_bytes = unit_alloc.dupe(u8, capture_src) catch return error.OutOfMemory;

    const source_map_count = try r.u32_();
    const source_map = unit_alloc.alloc(Chunk.SourceMapEntry, source_map_count) catch return error.OutOfMemory;
    for (source_map) |*sm| {
        const start = try r.u32_();
        const end = try r.u32_();
        if (start > end or end > code.len) return r.corrupt(@src());
        const span = try readSpan(r, strtab);
        sm.* = .{ .start = start, .end = end, .span = span };
    }

    const chunk: Chunk = .{
        .code = code,
        .constants = constants,
        .local_count = local_count,
        .arity = arity,
        .strict_params = strict_params,
        .scheduling = .{
            .body_is_substantial = body_is_substantial,
            .spec_band_small = spec_band_small,
            .strictness = .{ .forced_upvalues = forced, .deep_upvalues = deep },
            // Recomputed in the batch prepare step after ordinal remapping.
            .trivial = .none,
            .strict_param = strict_param,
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

    return .{ .name = name_id, .chunk = chunk };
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
    const chunk_count = try r.u32_();
    const deferred_count = try r.u32_();
    const scope_count = try r.u32_();
    const strtab_count = try r.u32_();
    const name_node_count = try r.u32_();
    const top_ordinal = try r.u32_();
    if (chunk_count == 0 or top_ordinal >= chunk_count) return r.corrupt(@src());

    var base_arena = arena_mod.ArenaAllocator.init(deps.allocator);
    defer base_arena.deinit();
    const scratch = base_arena.allocator();

    const strtab = scratch.alloc(types.InternId, strtab_count) catch return error.OutOfMemory;
    for (strtab) |*slot| {
        const len = try r.u32_();
        const s = try r.bytesN(len);
        slot.* = deps.intern.intern(s) catch |e| return wrapErr(e);
    }

    const name_bytes_len = std.math.mul(usize, name_node_count, 9) catch return r.corrupt(@src());
    const name_raw = try r.bytesN(name_bytes_len);
    const name_nodes = scratch.alloc(name_tree.NameTree.Node, name_node_count) catch return error.OutOfMemory;
    for (name_nodes, 0..) |*slot, i| {
        const off = i * 9;
        const parent_biased = encoding.readU32(name_raw, off);
        const seg_stridx = encoding.readU32(name_raw, off + 4);
        const syn_byte = name_raw[off + 8];
        if (syn_byte > 1) return r.corrupt(@src());
        if (parent_biased > i) return r.corrupt(@src()); // parent must precede child (0 or 1..=i)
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
        const caps = scratch.alloc(Capture, capture_count) catch return error.OutOfMemory;
        for (caps) |*cap| {
            const kind_byte = try r.u8_();
            if (kind_byte > 1) return r.corrupt(@src());
            const index = try r.u16_();
            const nid = try mapStr(try r.u32_(), strtab, r.debug);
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
        for (deferred_entries) |*entry| {
            const offset = try r.u32_();
            const span_len = try r.u32_();
            const span_end = std.math.add(u32, offset, span_len) catch return r.corrupt(@src());
            if (@as(usize, span_end) > deps.source.len) return r.corrupt(@src());
            const name_biased = try r.u32_();
            const with_count = try r.u16_();
            const scope_ordinal = try r.u32_();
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

    var unit_arena = arena_mod.ArenaAllocator.init(deps.allocator);
    var unit_arena_owned = true;
    errdefer if (unit_arena_owned) unit_arena.deinit();
    const unit_alloc = unit_arena.allocator();

    const new_chunk_ids = scratch.alloc(types.ChunkId, chunk_count) catch return error.OutOfMemory;
    const names = scratch.alloc(NameId, chunk_count) catch return error.OutOfMemory;
    const chunks = unit_alloc.alloc(Chunk, chunk_count) catch return error.OutOfMemory;
    for (names, chunks) |*name, *chunk| {
        const item = try decodeChunk(&r, deps, unit_alloc, strtab, name_node_count, scratch);
        name.* = item.name;
        chunk.* = item.chunk;
    }
    if (r.pos != bytes.len) return r.corrupt(@src());

    var patches: validator.PatchList = .{};
    patches.chunk_b4.ensureTotalCapacity(scratch, chunk_count) catch return error.OutOfMemory;
    if (deferred_count > 0) {
        patches.deferred_b4.ensureTotalCapacity(scratch, deferred_count) catch return error.OutOfMemory;
    }
    for (chunks, 0..) |*chunk, i| {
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
        const trivial = builder_mod.classifyTrivialBody(chunk.code, chunk.constants, chunk.local_count);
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
        .chunks = chunks,
        .patches = &patches,
        .deferred_entries = deferred_entries,
        .deferred_ids = new_deferred_ids,
    };
    deps.registry.registerNamedBatchArena(chunks, names, new_chunk_ids, unit_arena, &commit, CommitContext.prepare) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unfit => return error.Unfit,
        error.Corrupt => return error.Corrupt,
        error.Stale => return error.Stale,
        else => return error.Uncacheable,
    };
    unit_arena_owned = false;

    return .{
        .top = new_chunk_ids[top_ordinal],
        .chunk_count = chunk_count,
        .deferred_count = deferred_count,
    };
}
