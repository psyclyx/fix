//! Incremental page-diff delta persistence over an immutable `MAP_PRIVATE` base
//! heap image (`eval/image.zig`).
//!
//! Instead of rewriting the entire 2–3 GB base image inode on every small edit
//! (which takes 3–5 s in the background and evicts every warm working-set page
//! from the Linux VFS page cache), a no-GC resumed save leaves the base image
//! inode untouched and atomically writes a compact `<image>.delta` file (`FIXD`):
//!   - `base.pagemap` (Linux `PAGEMAP_SCAN` or `/proc/self/pagemap`, Darwin
//!     `mach_vm_page_range_query`) identifies only the `page_size`
//!     `MAP_PRIVATE` COW-dirtied pages across the object store,
//!     the 4 range stores, and the 6 `inc` arrays, plus newly appended tails.
//!   - `inc.memo` and `inc.strings` stay clean via the `delta_memo` /
//!     `delta_strings` overlay; `inc.base_reverse` stays clean via deduplicated
//!     `delta_readers`.
//!   - Append-only metadata (`intern`, `names`, `deferred`, `chunks`, `inc.edges`)
//!     serializes only post-base additions.
//!   - Whenever GC runs, allocation crosses `save_collect_threshold`, any delta
//!     table hits its cap, or the delta body exceeds `delta_compact_bytes`,
//!     `trySaveDelta` returns `false` and `image.zig` compacts into a fresh base
//!     image and unlinks `<image>.delta`.

const std = @import("std");
const base_mod = @import("base");
const pagemap = base_mod.pagemap;
const runtime = @import("runtime");
const Engine = @import("../evaluator.zig").Engine;
const bytecode = @import("../bytecode.zig");
const deferred_table = @import("../compiler.zig").deferred_table;
const deferred_compile = @import("../compiler.zig").deferred;
const image = @import("image.zig");

const heap_mod = runtime.heap;
const shapes_mod = runtime.shapes;
const ObjectHeap = heap_mod.ObjectHeap;
const Object = heap_mod.Object;
const Value = runtime.value.Value;
const future_mod = runtime.future;
const types = runtime.types;
const Chunk = bytecode.Chunk;
const ChunkRegistry = bytecode.chunk.ChunkRegistry;
const InternTable = runtime.intern.InternTable;
const NameTree = bytecode.NameTree;
const inc_rt = runtime.incremental;

const page_size: usize = std.heap.page_size_min;
const delta_magic: [4]u8 = "FIXD".*;
const delta_footer_magic: [4]u8 = "DEND".*;
const delta_format_version: u32 = 4;

/// Compact into a fresh base image if the consolidated delta exceeds 64 MiB.
const delta_compact_bytes: usize = 64 << 20;

const DeltaHeader = extern struct {
    magic: [4]u8,
    version: u32,
    base_cookie: u64,
    delta_cookie: u64,
    file_size: u64,
    body_checksum: u64,
};

const DeltaFooter = extern struct {
    delta_cookie: u64,
    magic: [4]u8,
};

comptime {
    std.debug.assert(@sizeOf(DeltaHeader) == 40);
    std.debug.assert(@sizeOf(DeltaFooter) == 16);
}

pub const LoadedDelta = struct {
    allocator: std.mem.Allocator,
    raw: []u8,
    body: []const u8,
    meta_at: usize,

    pub fn deinit(self: *LoadedDelta) void {
        self.allocator.free(self.raw);
        self.* = undefined;
    }
};

fn formatDeltaPath(buf: *[std.fs.max_path_bytes]u8, path: []const u8) ![:0]const u8 {
    return std.mem.printSentinel(buf, "{s}.delta", .{path}, 0) catch return error.ImageWriteFailed;
}

fn formatDeltaTmpPath(buf: *[std.fs.max_path_bytes]u8, path: []const u8, rand: *const [8]u8) ![:0]const u8 {
    return std.mem.printSentinel(buf, "{s}.delta.tmp-{s}", .{ path, std.fmt.bytesToHex(rand.*, .lower) }, 0) catch return error.ImageWriteFailed;
}

pub fn unlinkDelta(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dp = std.mem.printSentinel(&buf, "{s}.delta", .{path}, 0) catch return;
    _ = image.sys.unlink(dp.ptr);
}

/// Open and validate `<path>.delta` against `base_cookie` and `key_text`.
/// Reads the compact delta sequentially (serving straight from ARC/page cache
/// with zero `mmap` page faults on filesystems like OpenZFS). Returns `null`
/// if absent, stale (different base cookie), or corrupt so the caller falls
/// back cleanly to loading the base image alone.
pub fn openVerifiedDelta(allocator: std.mem.Allocator, io: std.Io, path: []const u8, base_cookie: u64, key_text: []const u8) ?LoadedDelta {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const delta_path = std.mem.printSentinel(&path_buf, "{s}.delta", .{path}, 0) catch return null;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, delta_path, allocator, .limited(delta_compact_bytes + (4 << 20))) catch return null;
    var ok = false;
    defer if (!ok) allocator.free(raw);

    const size = raw.len;
    if (size < @sizeOf(DeltaHeader) + @sizeOf(DeltaFooter)) return null;

    var hdr: DeltaHeader = undefined;
    @memcpy(std.mem.asBytes(&hdr), raw[0..@sizeOf(DeltaHeader)]);
    if (!std.mem.eql(u8, &hdr.magic, &delta_magic)) return null;
    if (hdr.version != delta_format_version) return null;
    if (hdr.base_cookie != base_cookie) return null;
    if (hdr.file_size != size) return null;

    var ftr: DeltaFooter = undefined;
    @memcpy(std.mem.asBytes(&ftr), raw[size - @sizeOf(DeltaFooter) ..][0..@sizeOf(DeltaFooter)]);
    if (ftr.delta_cookie != hdr.delta_cookie or !std.mem.eql(u8, &ftr.magic, &delta_footer_magic)) return null;

    const body = raw[@sizeOf(DeltaHeader) .. size - @sizeOf(DeltaFooter)];
    if (base_mod.XxHash3.hash(image.checksum_seed, body) != hdr.body_checksum) return null;

    var in: image.MetaIn = .{ .data = body };
    const stored_key = in.bytes() catch return null;
    if (!std.mem.eql(u8, stored_key, key_text)) return null;

    ok = true;
    return .{ .allocator = allocator, .raw = raw, .body = body, .meta_at = in.at };
}

// --- delta save -------------------------------------------------------------

/// Attempt to persist the quiescent engine state as a compact `<path>.delta`
/// overlay on top of the immutable base image `<path>`. Returns `true` if the
/// delta was atomically committed, or `false` if the caller should perform a
/// full compaction base save instead.
pub fn trySaveDelta(
    engine: *Engine,
    path: []const u8,
    key_text: []const u8,
    delta_cookie: u64,
    rand_tag: *const [8]u8,
) !bool {
    if (base_mod.env.get("FIX_INC_NO_DELTA") != null) return false;
    const base = engine.image_base orelse return false;
    const heap = &engine.heap;
    const inc = heap.incremental orelse return false;
    const inputs = engine.incremental_inputs orelse return false;

    if (heap.collection.collect_enabled) return false;
    if (heap.collection.report.collections.load(.monotonic) != 0) return false;

    var allocated = heap.collection.alloc_since_gc.load(.monotonic);
    for (heap.worker_locals) |*local| allocated += local.gc_alloc_pending;
    if (allocated >= image.save_collect_threshold) return false;
    if (inc.dirty_edge_overflow or inc.pending_memo_overflow) return false;

    // Ensure the on-disk base image still has the exact cookie we mapped from.
    if (image.readHeaderCookie(path) != base.cookie) return false;

    var scanner = pagemap.Scanner.open() catch return false;
    defer scanner.close();

    const prof = image.profEnabled();
    const t0 = if (prof) image.nowNs() else 0;

    // 1. Compile newly registered deferred bodies and retire TLABs.
    const dtable = &engine.compilation.deferred_table;
    const deferred_n: u32 = dtable.count();
    var did: u32 = dtable.image_count;
    while (did < deferred_n) : (did += 1) {
        const entry = dtable.get(did);
        if (entry.compiled.load(.acquire) != 0 or entry.node.tag == .elided) continue;
        const line_index = try dtable.lineIndexFor(entry.source);
        const chunk_id = try deferred_compile.compile(dtable.allocator, &engine.registry, &engine.intern, heap, null, dtable.let_float, entry, line_index);
        entry.compiled.store(chunk_id + 1, .release);
    }

    heap.gcRetireRangeChunks();
    heap.gcRetireObjectChunks();

    const a = engine.allocator;
    const raw_n = heap.objectCount();
    if (raw_n < base.objects_count) return false;

    // Build a tiny free bitset ONLY over post-base slots [base.objects_count, raw_n).
    const tail_count: usize = raw_n - base.objects_count;
    var tail_free = try std.DynamicBitSetUnmanaged.initEmpty(a, tail_count);
    defer tail_free.deinit(a);
    for (heap.gc_shared_free_objects.items) |id| {
        if (id >= base.objects_count and id < raw_n) {
            tail_free.set(id - base.objects_count);
            heap.zeroObjectSlot(id);
        }
    }
    for (heap.worker_locals) |*local| {
        for (local.gc_free_objects.items) |id| {
            if (id >= base.objects_count and id < raw_n) {
                tail_free.set(id - base.objects_count);
                heap.zeroObjectSlot(id);
            }
        }
    }

    // Trim unused trailing TLAB tail above `base.objects_count`.
    var live_n = raw_n;
    while (live_n > base.objects_count and tail_free.isSet(live_n - 1 - base.objects_count)) live_n -= 1;

    // 2. Normalize ONLY objects on COW-dirtied base pages + live post-base tail.
    var dirty_pages: std.ArrayListUnmanaged(pagemap.PageRange) = .empty;
    defer dirty_pages.deinit(a);
    if (base.objects_mapped_bytes > 0) {
        const obj_bytes = heap.objectsRawBytesMut(base.objects_mapped_bytes);
        scanner.scanDirtyCowPages(a, obj_bytes.ptr, base.objects_mapped_bytes, &dirty_pages) catch return false;
    }

    var last_checked: u64 = 0;
    for (dirty_pages.items) |pr| {
        const byte_lo = pr.start_page * page_size;
        const byte_hi = pr.end_page * page_size;
        const id_lo: u32 = @intCast(byte_lo / @sizeOf(Object));
        const id_hi: u32 = @intCast(@min(@as(usize, base.objects_count), (byte_hi + @sizeOf(Object) - 1) / @sizeOf(Object)));
        var id: u32 = @max(id_lo, @as(u32, @intCast(last_checked)));
        while (id < id_hi) : (id += 1) {
            if (!try normalizeOneObject(a, heap, inc, id)) return false;
        }
        last_checked = @max(last_checked, id_hi);
    }
    var tid: u32 = base.objects_count;
    while (tid < live_n) : (tid += 1) {
        if (tail_free.isSet(tid - base.objects_count)) continue;
        if (!try normalizeOneObject(a, heap, inc, tid)) return false;
    }

    // Normalization (`internalizeAttrPositions`) may have reserved from attr_positions TLAB.
    heap.gcRetireRangeChunks();
    heap.gcRetireObjectChunks();

    const t_norm = if (prof) image.nowNs() else 0;

    // 3. Flush incremental memo & reverse overlays without mutating base mappings.
    const gc_collections = heap.collection.report.collections.load(.monotonic);
    if (!inc.flushDeltaMemoForSave(a, live_n, gc_collections)) return false;

    const imports = &engine.sources.imports;
    const entry_edges = try a.alloc([]const inc_rt.Edge, imports.by_index.items.len);
    defer a.free(entry_edges);
    const entry_dirty = try a.alloc(bool, imports.by_index.items.len);
    defer a.free(entry_dirty);
    for (imports.by_index.items, entry_edges, entry_dirty) |entry, *edges_out, *dirty_out| {
        const uncommitted_effects = entry.effect_group != 0 and !entry.demanded;
        const resolved = entry.future.stateField(.monotonic) == .resolved and !uncommitted_effects;
        edges_out.* = if (resolved) entry.edges else &.{};
        dirty_out.* = entry.edges_dirty or (!resolved and entry.edges.len != 0);
    }
    if (!try inc.flushDeltaReverseForSave(a, live_n, entry_edges, entry_dirty, @intCast(inputs.count()), gc_collections))
        return false;
    for (imports.by_index.items, entry_dirty) |entry, dirty| entry.edges_dirty = dirty;

    const t_flush = if (prof) image.nowNs() else 0;

    // 4. Serialize delta body into one contiguous buffer, checking compaction cap.
    var out: image.MetaOut = .{ .allocator = a };
    defer out.deinit();
    try out.buf.ensureTotalCapacity(a, 1 << 20);

    try out.bytes(key_text);
    try writeInternDelta(&out, a, &engine.intern);
    try writeNamesDelta(&out, base.names_count, &engine.registry.name_tree);
    try writeDeferredDelta(engine, &out, &scanner, &dirty_pages);
    try writeChunksDelta(a, &out, &engine.registry);
    try writeHeapDelta(&out, a, heap, base, &scanner, &dirty_pages, live_n);
    try out.u64_(if (engine.builtins_value) |b| b.bits else 0);
    try writeIncrementalDelta(&out, a, inc, base, &scanner, &dirty_pages, live_n);
    try image.writeImportsDelta(&out, heap, base.objects_count, &tail_free, live_n, imports);
    try image.writeInputs(&out, inputs);
    try image.writeDerivations(&out, &engine.store.realization.registry);

    if (out.buf.items.len > delta_compact_bytes) {
        if (prof) std.debug.print("inc-prof save.delta: size={d:.2}MB > cap, compacting to full base\n", .{
            @as(f64, @floatFromInt(out.buf.items.len)) / (1024.0 * 1024.0),
        });
        return false;
    }

    const t_ser = if (prof) image.nowNs() else 0;

    // 5. Write `[DeltaHeader | body | DeltaFooter]` atomically to `<path>.delta`.
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try formatDeltaTmpPath(&tmp_buf, path, rand_tag);
    var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dst_path = try formatDeltaPath(&dst_buf, path);

    const body_checksum = base_mod.XxHash3.hash(image.checksum_seed, out.buf.items);
    const total_size: u64 = @sizeOf(DeltaHeader) + out.buf.items.len + @sizeOf(DeltaFooter);
    const hdr: DeltaHeader = .{
        .magic = delta_magic,
        .version = delta_format_version,
        .base_cookie = base.cookie,
        .delta_cookie = delta_cookie,
        .file_size = total_size,
        .body_checksum = body_checksum,
    };
    const ftr: DeltaFooter = .{
        .delta_cookie = delta_cookie,
        .magic = delta_footer_magic,
    };

    const fd = image.sys.open(tmp_path.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }), @as(c_uint, 0o644));
    if (fd < 0) return error.ImageWriteFailed;
    var renamed = false;
    defer if (!renamed) {
        _ = image.sys.unlink(tmp_path.ptr);
    };
    {
        defer _ = image.sys.close(fd);
        try writeAllFd(fd, std.mem.asBytes(&hdr));
        try writeAllFd(fd, out.buf.items);
        try writeAllFd(fd, std.mem.asBytes(&ftr));
    }
    if (image.sys.rename(tmp_path.ptr, dst_path.ptr) != 0) return error.ImageWriteFailed;
    renamed = true;

    if (prof) {
        const t_end = image.nowNs();
        std.debug.print("inc-prof save.DELTA: {d:.2} MB total={d:.1}ms (norm={d:.1}ms flush={d:.1}ms ser={d:.1}ms write={d:.1}ms, objects={d}, d_memo={d}, d_str={d}, d_rev={d})\n", .{
            @as(f64, @floatFromInt(total_size)) / (1024.0 * 1024.0),
            image.ms(t_end - t0),
            image.ms(t_norm - t0),
            image.ms(t_flush - t_norm),
            image.ms(t_ser - t_flush),
            image.ms(t_end - t_ser),
            live_n,
            inc.delta_memo.count(),
            inc.delta_strings.count(),
            inc.delta_edge_count,
        });
    }
    return true;
}

fn writeAllFd(fd: c_int, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const r = image.sys.write(fd, data[off..].ptr, data.len - off);
        if (r <= 0) return error.ImageWriteFailed;
        off += @intCast(r);
    }
}

/// Normalize one object slot for save. Returns `false` if a full GC compaction
/// is required (errored/uncommitted-effects thunk without a retained target).
fn normalizeOneObject(allocator: std.mem.Allocator, heap: *ObjectHeap, inc: *inc_rt.Tables, id: types.ObjectId) !bool {
    const object = heap.rawObjectMut(id);
    switch (object.tag()) {
        .thunk => {
            const t = &object.thunk;
            const raw = t.future.loadRaw(.monotonic);
            if (future_mod.isPoisonedRaw(raw)) return true;
            const state: future_mod.FutureState = @fromBackingInt(@intCast(future_mod.stateFieldRaw(raw)));
            const uncommitted_effects = state == .resolved and
                (raw & future_mod.flag_has_effects != 0) and
                (raw & future_mod.flag_demanded == 0);
            switch (state) {
                .errored, .blackhole => {
                    if (!inc.saved[id].valid) return false;
                    t.rearmQuiescent(inc.saved[id].target);
                    inc.saved[id].valid = false;
                    inc.clearEdges(allocator, id);
                    inc.footprints[id] = 0;
                },
                .evaluating => {
                    t.future.reset();
                    inc.clearEdges(allocator, id);
                },
                .resolved => {
                    if (uncommitted_effects) {
                        if (!inc.saved[id].valid) return false;
                        t.rearmQuiescent(inc.saved[id].target);
                        inc.saved[id].valid = false;
                        inc.clearEdges(allocator, id);
                        inc.footprints[id] = 0;
                    } else if (raw & future_mod.flag_has_effects != 0) {
                        t.clearHasEffects();
                    }
                },
                .unresolved => {},
            }
        },
        .attrs => try heap.internalizeAttrPositions(&object.attrs),
        .shaped_attrs => try heap.internalizeShapedAttrPositions(&object.shaped_attrs),
        .mapped_attrs => if (!try heap.internalizeMappedSlots(&object.mapped_attrs)) return false,
        .mapped_list => if (!try heap.internalizeMappedListSlots(&object.mapped_list)) return false,
        .gen_list => if (!try heap.internalizeGenListSlots(&object.gen_list)) return false,
        else => {},
    }
    return true;
}

fn writeMappedDiff(
    out: *image.MetaOut,
    scanner: *pagemap.Scanner,
    dirty_scratch: *std.ArrayListUnmanaged(pagemap.PageRange),
    all_bytes: []align(page_size) const u8,
    mapped_bytes: usize,
    total_bytes: usize,
) !void {
    dirty_scratch.clearRetainingCapacity();
    if (mapped_bytes > 0) {
        try scanner.scanDirtyCowPages(out.allocator, all_bytes.ptr, mapped_bytes, dirty_scratch);
    }
    var page_count: u32 = 0;
    for (dirty_scratch.items) |r| page_count += @intCast(r.end_page - r.start_page);
    try out.u32_(page_count);
    for (dirty_scratch.items) |r| {
        var pg = r.start_page;
        while (pg < r.end_page) : (pg += 1) {
            try out.u32_(@intCast(pg));
            try out.put(all_bytes[pg * page_size ..][0..page_size]);
        }
    }
    const tail = if (total_bytes > mapped_bytes) all_bytes[mapped_bytes..total_bytes] else &.{};
    try out.bytes(tail);
}

fn applyMappedDiff(
    in: *image.MetaIn,
    dst: []align(page_size) u8,
    mapped_bytes: usize,
    total_bytes: usize,
) image.Error!void {
    if (total_bytes > dst.len or mapped_bytes > dst.len) return error.ImageCorrupt;
    const page_count = try in.u32_();
    var i: u32 = 0;
    while (i < page_count) : (i += 1) {
        const pg = try in.u32_();
        const off = @as(usize, pg) * page_size;
        if (off + page_size > mapped_bytes) return error.ImageCorrupt;
        @memcpy(dst[off..][0..page_size], try in.take(page_size));
    }
    const tail = try in.bytes();
    const expected_tail: usize = if (total_bytes > mapped_bytes) total_bytes - mapped_bytes else 0;
    if (tail.len != expected_tail) return error.ImageCorrupt;
    if (tail.len > 0) @memcpy(dst[mapped_bytes..total_bytes], tail);
}

fn writeInternDelta(out: *image.MetaOut, allocator: std.mem.Allocator, intern: *const InternTable) !void {
    const ids = try intern.collectDeltaIds(allocator);
    defer allocator.free(ids);
    try out.u32_(intern.count());
    try out.u32_(@intCast(ids.len));
    for (ids) |id| {
        try out.u32_(id);
        try out.bytes(intern.get(id));
    }
}

fn applyInternDelta(in: *image.MetaIn, allocator: std.mem.Allocator, intern: *InternTable) !void {
    const entries_count = try in.u32_();
    const n = try in.u32_();
    if (n == 0 and entries_count == intern.count()) return;
    const ids = try allocator.alloc(types.InternId, n);
    defer allocator.free(ids);
    const texts = try allocator.alloc([]const u8, n);
    defer allocator.free(texts);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        ids[i] = try in.u32_();
        texts[i] = try in.bytes();
    }
    intern.applyDelta(entries_count, ids, texts) catch return error.ImageCorrupt;
}

fn writeNamesDelta(out: *image.MetaOut, base_names_count: u32, tree: *const NameTree) !void {
    const cur = tree.count();
    if (cur < base_names_count) return error.ImageCorrupt;
    const added = cur - base_names_count;
    try out.u32_(added);
    var id = base_names_count + 1;
    while (id <= cur) : (id += 1) {
        const nv = tree.node(id) orelse return error.ImageCorrupt;
        const node: NameTree.Node = .{ .parent = nv.parent, .segment = nv.segment, .synthetic = nv.synthetic };
        try out.put(std.mem.asBytes(&node));
    }
}

fn applyNamesDelta(in: *image.MetaIn, allocator: std.mem.Allocator, tree: *NameTree) !void {
    const added = try in.u32_();
    if (added == 0) return;
    const nodes = try allocator.alloc(NameTree.Node, added);
    defer allocator.free(nodes);
    try in.rawInto(NameTree.Node, nodes);
    try tree.appendDeltaNodes(allocator, nodes);
}

fn writeDeferredDelta(
    engine: *Engine,
    out: *image.MetaOut,
    scanner: *pagemap.Scanner,
    pages_scratch: *std.ArrayListUnmanaged(pagemap.PageRange),
) !void {
    const a = engine.allocator;
    const table = &engine.compilation.deferred_table;

    // 1. Collect base deferred entries whose `compiled` field changed since base save.
    var patches: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer patches.deinit(a);
    {
        var it = table.compiled_base_patches.iterator();
        while (it.next()) |kv| try patches.put(a, kv.key_ptr.*, kv.value_ptr.*);
    }
    if (table.image_entries.len != 0) {
        pages_scratch.clearRetainingCapacity();
        const byte_len = std.mem.alignForward(usize, table.image_entries.len * @sizeOf(std.atomic.Value(?*anyopaque)), page_size);
        const ptr: [*]align(page_size) const u8 = @ptrCast(@alignCast(table.image_entries.ptr));
        try scanner.scanPresentPages(a, ptr, byte_len, pages_scratch);
        const per_page = page_size / @sizeOf(usize);
        for (pages_scratch.items) |pr| {
            const lo: usize = pr.start_page * per_page;
            const hi: usize = @min(table.image_entries.len, pr.end_page * per_page);
            var id: usize = lo;
            while (id < hi) : (id += 1) {
                if (table.image_entries[id].load(.acquire)) |pair| {
                    const comp = pair.entry.compiled.load(.acquire);
                    if (comp != table.image_data.records[id].compiled) {
                        try patches.put(a, @intCast(id), comp);
                    }
                }
            }
        }
    }
    try out.u32_(patches.count());
    {
        var it = patches.iterator();
        while (it.next()) |kv| {
            try out.u32_(kv.key_ptr.*);
            try out.u32_(kv.value_ptr.*);
        }
    }

    // 2. Serialize newly registered deferred entries `id >= table.image_count`.
    const new_n = table.entries.count();
    try out.u32_(new_n);
    var local_id: u32 = 0;
    while (local_id < new_n) : (local_id += 1) {
        const entry = table.entries.get(local_id).*;
        const compiled = entry.compiled.load(.acquire);
        if (compiled == 0 and entry.node.tag != .elided) return error.UnpersistableDeferredBody;
        try out.u32_(compiled);
        try out.u32_(entry.name_id);
        try out.int(u16, entry.with_count);
        try out.u32_(if (entry.source_file_id) |f| f + 1 else 0);
        try out.u32_(if (compiled == 0) entry.node.data.atom.offset else 0);
        try out.u32_(if (compiled == 0) entry.node.data.atom.len else 0);
        try out.bytes(if (compiled == 0) entry.source else "");
        try out.u8_(@intFromBool(entry.base_path != null));
        if (entry.base_path) |bp| try out.bytes(bp);
        try out.u8_(@intFromBool(entry.source_path != null));
        if (entry.source_path) |sp| try out.bytes(sp);
        try out.u32_(@intCast(entry.scope.len));
        for (entry.scope) |cap| {
            try out.bytes(cap.name);
            try out.u32_(cap.name_id);
            try out.u8_(@backingInt(cap.kind));
            try out.int(u16, cap.index);
        }
    }
}

fn applyDeferredDelta(engine: *Engine, in: *image.MetaIn) !void {
    const table = &engine.compilation.deferred_table;
    const patch_n = try in.u32_();
    var pi: u32 = 0;
    while (pi < patch_n) : (pi += 1) {
        const id = try in.u32_();
        const compiled = try in.u32_();
        try table.patchImageCompiled(id, compiled);
    }

    const new_n = try in.u32_();
    if (new_n == 0) return;
    var caps_buf: std.ArrayListUnmanaged(deferred_table.Capture) = .empty;
    defer caps_buf.deinit(engine.allocator);
    var i: u32 = 0;
    while (i < new_n) : (i += 1) {
        const compiled = try in.u32_();
        const name_id = try in.u32_();
        const with_count = try in.pod(u16);
        const sf_plus1 = try in.u32_();
        const atom_offset = try in.u32_();
        const atom_len = try in.u32_();
        const raw_src = try in.bytes();
        const source: []const u8 = if (raw_src.len != 0) blk: {
            const dup = try engine.allocator.dupe(u8, raw_src);
            try engine.image_sources.append(engine.allocator, dup);
            break :blk dup;
        } else "";
        const has_bp = (try in.u8_()) != 0;
        const base_path = if (has_bp) try table.internPath(try in.bytes()) else null;
        const has_sp = (try in.u8_()) != 0;
        const source_path = if (has_sp) try table.internPath(try in.bytes()) else null;
        const cap_n = try in.u32_();
        caps_buf.clearRetainingCapacity();
        try caps_buf.ensureTotalCapacity(engine.allocator, cap_n);
        var ci: u32 = 0;
        while (ci < cap_n) : (ci += 1) {
            const cname = try in.bytes();
            const cname_id = try in.u32_();
            const ckind = try in.u8_();
            const cidx = try in.pod(u16);
            caps_buf.appendAssumeCapacity(.{
                .name = cname,
                .name_id = cname_id,
                .kind = @fromBackingInt(@intCast(ckind)),
                .index = cidx,
            });
        }
        const scope = if (caps_buf.items.len != 0) try table.adoptScope(caps_buf.items) else &.{};
        _ = try table.registerDeltaElided(
            atom_offset,
            atom_len,
            scope,
            with_count,
            source,
            base_path,
            source_path,
            if (sf_plus1 == 0) null else sf_plus1 - 1,
            compiled,
            name_id,
            engine.policy,
        );
    }
}

fn writeChunksDelta(allocator: std.mem.Allocator, out: *image.MetaOut, registry: *const ChunkRegistry) !void {
    const n = registry.count();
    const base_n = registry.imageChunkCount();
    if (n < base_n) return error.ImageCorrupt;
    const added = n - base_n;
    try out.u32_(added);
    if (added == 0) return;

    const records = try allocator.alloc(ChunkRegistry.ChunkRecord, added);
    defer allocator.free(records);
    var blob: std.ArrayListUnmanaged(u8) = .empty;
    defer blob.deinit(allocator);

    var k: u32 = 0;
    while (k < added) : (k += 1) {
        const id: types.ChunkId = base_n + k;
        const ch = registry.chunkView(id) orelse return error.UnpersistableChunk;
        const name = registry.nameOfFast(id) orelse bytecode.root_name_id;
        const code_off = try image.appendAlignedSliceAt(allocator, &blob, 0, u8, ch.code);
        const constants_off = try image.appendAlignedSliceAt(allocator, &blob, 0, Value, ch.constants);
        const fn_args_off = try image.appendAlignedSliceAt(allocator, &blob, 0, heap_mod.AttrEntry, ch.function_args);
        const fn_arg_pos_off = try image.appendAlignedSliceAt(allocator, &blob, 0, heap_mod.AttrPosEntry, ch.function_arg_pos);
        const attr_pos_off = try image.appendAlignedSliceAt(allocator, &blob, 0, heap_mod.AttrPosEntry, ch.attr_pos);
        const attr_names_off = try image.appendAlignedSliceAt(allocator, &blob, 0, types.InternId, ch.attr_names);
        const capture_bytes_off = try image.appendAlignedSliceAt(allocator, &blob, 0, u8, ch.capture_bytes);
        const source_map_off = try image.appendAlignedSliceAt(allocator, &blob, 0, Chunk.SourceMapEntry, ch.source_map);
        records[k] = ChunkRegistry.encodeRecord(
            &ch,
            name,
            code_off,
            constants_off,
            fn_args_off,
            fn_arg_pos_off,
            attr_pos_off,
            attr_names_off,
            capture_bytes_off,
            source_map_off,
        );
    }

    try out.raw(ChunkRegistry.ChunkRecord, records);
    try out.bytes(blob.items);
}

fn applyChunksDelta(allocator: std.mem.Allocator, in: *image.MetaIn, registry: *ChunkRegistry) !void {
    const added = try in.u32_();
    if (added == 0) return;
    const records = try allocator.alloc(ChunkRegistry.ChunkRecord, added);
    defer allocator.free(records);
    try in.rawInto(ChunkRegistry.ChunkRecord, records);
    const blob_raw = try in.bytes();
    // Copy blob to an 8-byte aligned buffer so `decodeRecordOwned` slice casts are aligned.
    const blob_aligned = try allocator.alignedAlloc(u8, .fromByteUnits(8), blob_raw.len);
    defer allocator.free(blob_aligned);
    @memcpy(blob_aligned, blob_raw);

    for (records) |*rec| {
        var ch = try ChunkRegistry.decodeRecordOwned(registry.allocator, rec, blob_aligned);
        errdefer ch.deinit(registry.allocator);
        _ = try registry.registerDeltaChunk(ch, rec.name);
    }
}

const TailRangeMarker = struct {
    base_count: u32,
    cur_count: u32,
    bits: *std.DynamicBitSetUnmanaged,

    fn mark(comptime Store: type) fn (TailRangeMarker, u32, u32, u32) anyerror!void {
        return struct {
            fn f(self: TailRangeMarker, segment: u32, offset: u32, len: u32) anyerror!void {
                const first = Store.globalIdOf(segment, offset);
                const end = @min(self.cur_count, first + len);
                if (end <= self.base_count) return;
                const lo = @max(first, self.base_count) - self.base_count;
                const hi = end - self.base_count;
                self.bits.setRangeValue(.{ .start = lo, .end = hi }, true);
            }
        }.f;
    }
};

fn writeHeapDelta(
    out: *image.MetaOut,
    allocator: std.mem.Allocator,
    heap: *ObjectHeap,
    base: *const image.BaseLayout,
    scanner: *pagemap.Scanner,
    dirty_scratch: *std.ArrayListUnmanaged(pagemap.PageRange),
    live_n: u32,
) !void {
    // 1. Objects store diff (dirty base pages + newly grown tail).
    try out.u32_(live_n);
    const obj_total_bytes: usize = @as(usize, live_n) * @sizeOf(Object);
    const obj_span_bytes = @max(base.objects_mapped_bytes, obj_total_bytes);
    const obj_bytes = heap.objectsRawBytesMut(obj_span_bytes);
    try writeMappedDiff(out, scanner, dirty_scratch, obj_bytes, base.objects_mapped_bytes, obj_total_bytes);

    // 2. The 4 range stores (`values`, `attrs`, `attr_positions`, `bytes`).
    var store_ends: [heap_mod.range_stores.len]u32 = undefined;
    inline for (heap_mod.range_stores, 0..) |row, si| {
        const store = &@field(heap, row.store);
        const cur_count = store.count();
        const base_count = base.range_counts[si];
        if (cur_count < base_count) return error.ImageCorrupt;

        // Trim unused trailing TLAB tail above `base_count` using only non-deferred free ranges.
        var store_end = cur_count;
        if (cur_count > base_count) {
            var tfree = try std.DynamicBitSetUnmanaged.initEmpty(allocator, cur_count - base_count);
            defer tfree.deinit(allocator);
            const marker: TailRangeMarker = .{ .base_count = base_count, .cur_count = cur_count, .bits = &tfree };
            try @field(heap, row.shared).forEachRange(marker, TailRangeMarker.mark(row.Store));
            for (heap.worker_locals) |*local| try @field(local, row.free).forEachRange(marker, TailRangeMarker.mark(row.Store));
            while (store_end > base_count and tfree.isSet(store_end - 1 - base_count)) store_end -= 1;
        }
        store_ends[si] = store_end;
        try out.u32_(store_end);

        // Count backed segments up to `store_end`.
        var seg_count: u32 = 0;
        {
            var start: u32 = 0;
            var seg: u32 = 0;
            while (start < store_end) : (seg += 1) {
                const len = @min(row.Store.segmentCap(seg), store_end - start);
                if (store.segmentBacked(seg)) seg_count += 1;
                start += len;
            }
        }
        try out.u32_(seg_count);

        var start: u32 = 0;
        var seg: u32 = 0;
        while (start < store_end) : (seg += 1) {
            const cap = row.Store.segmentCap(seg);
            const len = @min(cap, store_end - start);
            if (store.segmentBacked(seg)) {
                try out.u32_(seg);
                try out.u32_(len);
                const bseg = base.range_segs[si][seg];
                if (bseg.present and bseg.mapped) {
                    try out.u8_(0); // mapped page-diff mode
                    const p1_total = @as(usize, len) * @sizeOf(row.Store.Elem);
                    const p1_span = @max(bseg.p1_mapped_bytes, p1_total);
                    const p1_bytes = store.mappedPlane1BytesMut(seg, p1_span);
                    try writeMappedDiff(out, scanner, dirty_scratch, p1_bytes, bseg.p1_mapped_bytes, p1_total);
                    if (comptime row.Store.has_second) {
                        const p2_total = @as(usize, len) * @sizeOf(row.Store.Paired);
                        const p2_span = @max(bseg.p2_mapped_bytes, p2_total);
                        const p2_bytes = store.mappedPlane2BytesMut(seg, p2_span);
                        try writeMappedDiff(out, scanner, dirty_scratch, p2_bytes, bseg.p2_mapped_bytes, p2_total);
                    }
                } else {
                    try out.u8_(1); // full segment mode (tiny < 4KB or brand-new segment)
                    const range: row.Store.Range = .{ .segment = seg, .offset = 0, .len = len };
                    try out.bytes(std.mem.sliceAsBytes(store.slice(range)));
                    if (comptime row.Store.has_second) {
                        try out.bytes(std.mem.sliceAsBytes(store.sliceSecond(range)));
                    }
                }
            }
            start += len;
        }
    }

    // 3. Extra (post-base, non-deferred) free object ids and ranges below trimmed ends.
    var extra_objs: std.ArrayListUnmanaged(types.ObjectId) = .empty;
    defer extra_objs.deinit(allocator);
    for (heap.gc_shared_free_objects.items) |id| if (id < live_n) try extra_objs.append(allocator, id);
    for (heap.worker_locals) |*local| for (local.gc_free_objects.items) |id| {
        if (id < live_n) try extra_objs.append(allocator, id);
    };
    try out.u32_(@intCast(extra_objs.items.len));
    try out.raw(types.ObjectId, extra_objs.items);

    inline for (heap_mod.range_stores, 0..) |row, si| {
        var ranges: std.ArrayListUnmanaged(ObjectHeap.DeferredFreeRange) = .empty;
        defer ranges.deinit(allocator);
        var collector: image.FreeRangeCollector = .{
            .allocator = allocator,
            .store_end = store_ends[si],
            .global = &row.Store.globalIdOf,
            .out = &ranges,
        };
        try @field(heap, row.shared).forEachRange(&collector, image.FreeRangeCollector.emit);
        for (heap.worker_locals) |*local| try @field(local, row.free).forEachRange(&collector, image.FreeRangeCollector.emit);
        try out.u32_(@intCast(ranges.items.len));
        try out.raw(ObjectHeap.DeferredFreeRange, ranges.items);
    }

    try out.u32_(heap.empty_list_id orelse std.math.maxInt(u32));
    try out.u32_(heap.empty_attrs_id orelse std.math.maxInt(u32));
    try out.u32_(heap.collection.bootstrap_end);
    var allocated = heap.collection.alloc_since_gc.load(.monotonic);
    for (heap.worker_locals) |*local| allocated += local.gc_alloc_pending;
    try out.u64_(allocated);

    try writePlainStoreDelta(out, shapes_mod.EntryStore, &heap.shapes.entries, base.shape_entries_count, &base.shape_entries_segs, scanner, dirty_scratch);
    try writePlainStoreDelta(out, shapes_mod.NameStore, &heap.shapes.names, base.shape_names_count, &base.shape_names_segs, scanner, dirty_scratch);
}

fn writePlainStoreDelta(
    out: *image.MetaOut,
    comptime Store: type,
    store: *Store,
    base_count: u32,
    base_segs: *const [32]image.BaseSegLayout,
    scanner: *pagemap.Scanner,
    dirty_scratch: *std.ArrayListUnmanaged(pagemap.PageRange),
) !void {
    const cur_count = store.count();
    if (cur_count < base_count) return error.ImageCorrupt;
    try out.u32_(cur_count);

    var seg_count: u32 = 0;
    if (cur_count > base_count) {
        var start: u32 = 0;
        var seg: u32 = 0;
        while (start < cur_count) : (seg += 1) {
            const len = @min(Store.segmentCap(seg), cur_count - start);
            if (start + len > base_count and store.segmentBacked(seg)) seg_count += 1;
            start += len;
        }
    }
    try out.u32_(seg_count);
    if (seg_count == 0) return;

    var start: u32 = 0;
    var seg: u32 = 0;
    while (start < cur_count) : (seg += 1) {
        const len = @min(Store.segmentCap(seg), cur_count - start);
        if (start + len > base_count and store.segmentBacked(seg)) {
            try out.u32_(seg);
            try out.u32_(len);
            const bseg = base_segs[seg];
            if (bseg.present and bseg.mapped) {
                try out.u8_(0);
                const p1_total = @as(usize, len) * @sizeOf(Store.Elem);
                const p1_span = @max(bseg.p1_mapped_bytes, p1_total);
                const p1_bytes = store.mappedPlane1BytesMut(seg, p1_span);
                try writeMappedDiff(out, scanner, dirty_scratch, p1_bytes, bseg.p1_mapped_bytes, p1_total);
            } else {
                try out.u8_(1);
                const range: Store.Range = .{ .segment = seg, .offset = 0, .len = len };
                try out.bytes(std.mem.sliceAsBytes(store.slice(range)));
            }
        }
        start += len;
    }
}

fn applyPlainStoreDelta(
    in: *image.MetaIn,
    allocator: std.mem.Allocator,
    comptime Store: type,
    store: *Store,
    base_segs: *const [32]image.BaseSegLayout,
) !void {
    const cur_count = try in.u32_();
    const seg_count = try in.u32_();
    var k: u32 = 0;
    while (k < seg_count) : (k += 1) {
        const seg = try in.u32_();
        const len = try in.u32_();
        const mode = try in.u8_();
        if (seg >= Store.segment_count or len > Store.segmentCap(seg)) return error.ImageCorrupt;
        if (mode == 0) {
            const bseg = base_segs[seg];
            if (!bseg.present or !bseg.mapped) return error.ImageCorrupt;
            const p1_total = @as(usize, len) * @sizeOf(Store.Elem);
            const p1_span = @max(bseg.p1_mapped_bytes, p1_total);
            try applyMappedDiff(in, store.mappedPlane1BytesMut(seg, p1_span), bseg.p1_mapped_bytes, p1_total);
        } else if (mode == 1) {
            if (!store.segmentBacked(seg)) try store.ensureSegmentForDelta(allocator, seg);
            const range: Store.Range = .{ .segment = seg, .offset = 0, .len = len };
            const p1_raw = try in.bytes();
            const p1_dst = std.mem.sliceAsBytes(store.sliceMut(range));
            if (p1_raw.len != p1_dst.len) return error.ImageCorrupt;
            @memcpy(p1_dst, p1_raw);
        } else return error.ImageCorrupt;
    }
    store.setLoadedCount(cur_count);
}

fn applyHeapDelta(in: *image.MetaIn, heap: *ObjectHeap, base: *const image.BaseLayout) !void {
    const live_n = try in.u32_();
    if (live_n < base.objects_count) return error.ImageCorrupt;
    const obj_total_bytes: usize = @as(usize, live_n) * @sizeOf(Object);
    const obj_span_bytes = @max(base.objects_mapped_bytes, obj_total_bytes);
    const obj_bytes = heap.objectsRawBytesMut(obj_span_bytes);
    try applyMappedDiff(in, obj_bytes, base.objects_mapped_bytes, obj_total_bytes);
    try heap.setObjectCountForDelta(live_n);

    inline for (heap_mod.range_stores, 0..) |row, si| {
        const store = &@field(heap, row.store);
        const store_end = try in.u32_();
        const seg_count = try in.u32_();
        var k: u32 = 0;
        while (k < seg_count) : (k += 1) {
            const seg = try in.u32_();
            const len = try in.u32_();
            const mode = try in.u8_();
            if (seg >= row.Store.segment_count or len > row.Store.segmentCap(seg)) return error.ImageCorrupt;
            if (mode == 0) {
                const bseg = base.range_segs[si][seg];
                if (!bseg.present or !bseg.mapped) return error.ImageCorrupt;
                const p1_total = @as(usize, len) * @sizeOf(row.Store.Elem);
                const p1_span = @max(bseg.p1_mapped_bytes, p1_total);
                try applyMappedDiff(in, store.mappedPlane1BytesMut(seg, p1_span), bseg.p1_mapped_bytes, p1_total);
                if (comptime row.Store.has_second) {
                    const p2_total = @as(usize, len) * @sizeOf(row.Store.Paired);
                    const p2_span = @max(bseg.p2_mapped_bytes, p2_total);
                    try applyMappedDiff(in, store.mappedPlane2BytesMut(seg, p2_span), bseg.p2_mapped_bytes, p2_total);
                }
            } else if (mode == 1) {
                if (!store.segmentBacked(seg)) try store.ensureSegmentForDelta(heap.allocator, seg);
                const range: row.Store.Range = .{ .segment = seg, .offset = 0, .len = len };
                const p1_raw = try in.bytes();
                const p1_dst = std.mem.sliceAsBytes(store.sliceMut(range));
                if (p1_raw.len != p1_dst.len) return error.ImageCorrupt;
                @memcpy(p1_dst, p1_raw);
                if (comptime row.Store.has_second) {
                    const p2_raw = try in.bytes();
                    const p2_dst = std.mem.sliceAsBytes(store.sliceSecondMut(range));
                    if (p2_raw.len != p2_dst.len) return error.ImageCorrupt;
                    @memcpy(p2_dst, p2_raw);
                }
            } else return error.ImageCorrupt;
        }
        store.setLoadedCount(store_end);
    }

    const extra_objs_n = try in.u32_();
    if (extra_objs_n != 0) {
        const start = heap.gc_shared_free_objects.items.len;
        try heap.gc_shared_free_objects.resize(heap.allocator, start + extra_objs_n);
        try in.rawInto(types.ObjectId, heap.gc_shared_free_objects.items[start..]);
        heap.gc_shared_free_count.store(heap.gc_shared_free_objects.items.len, .release);
    }
    inline for (heap_mod.range_stores, 0..) |row, si| {
        const rn = try in.u32_();
        var ri: u32 = 0;
        while (ri < rn) : (ri += 1) {
            const r = try in.pod(ObjectHeap.DeferredFreeRange);
            @field(heap, row.shared).push(heap.allocator, r.segment, r.offset, r.len);
        }
        if (rn != 0) heap.gc_shared_free_range_max[si].store(@field(heap, row.shared).maxLen(), .release);
    }

    const empty_list = try in.u32_();
    const empty_attrs = try in.u32_();
    heap.empty_list_id = if (empty_list == std.math.maxInt(u32)) null else empty_list;
    heap.empty_attrs_id = if (empty_attrs == std.math.maxInt(u32)) null else empty_attrs;
    heap.collection.bootstrap_end = try in.u32_();
    heap.collection.alloc_since_gc.store(try in.u64_(), .monotonic);

    try applyPlainStoreDelta(in, heap.allocator, shapes_mod.EntryStore, &heap.shapes.entries, &base.shape_entries_segs);
    try applyPlainStoreDelta(in, heap.allocator, shapes_mod.NameStore, &heap.shapes.names, &base.shape_names_segs);
    heap.shapes.noteImageLoaded();
}

fn sliceAsAlignedBytesMut(comptime T: type, s: []T, byte_len: usize) []align(page_size) u8 {
    std.debug.assert(byte_len <= s.len * @sizeOf(T));
    const ptr: [*]align(page_size) u8 = @ptrCast(@alignCast(s.ptr));
    return ptr[0..byte_len];
}

fn writeIncrementalDelta(
    out: *image.MetaOut,
    allocator: std.mem.Allocator,
    inc: *inc_rt.Tables,
    base: *const image.BaseLayout,
    scanner: *pagemap.Scanner,
    dirty_scratch: *std.ArrayListUnmanaged(pagemap.PageRange),
    live_n: u32,
) !void {
    try out.u32_(live_n);
    const inc_fields = .{
        .{ .field = "footprints", .T = u64, .idx = 0 },
        .{ .field = "names", .T = u64, .idx = 1 },
        .{ .field = "sigs", .T = u64, .idx = 2 },
        .{ .field = "levels", .T = u32, .idx = 3 },
        .{ .field = "saved", .T = inc_rt.Saved, .idx = 4 },
        .{ .field = "edge_refs", .T = inc_rt.EdgeRef, .idx = 5 },
    };
    inline for (inc_fields) |f| {
        const mapped_bytes = base.inc_mapped_bytes[f.idx];
        const total_bytes = @as(usize, live_n) * @sizeOf(f.T);
        const span_bytes = @max(mapped_bytes, total_bytes);
        const bytes = sliceAsAlignedBytesMut(f.T, @field(inc, f.field), span_bytes);
        try writeMappedDiff(out, scanner, dirty_scratch, bytes, mapped_bytes, total_bytes);
    }

    // Appended edges since `(base.edges_seg, base.edges_len)`.
    const cur = inc.edges.cursorParts();
    try out.u32_(cur.segment);
    try out.u32_(cur.used);
    const ChunkDesc = struct { seg: u32, start: u32, len: u32 };
    var chunks: std.ArrayListUnmanaged(ChunkDesc) = .empty;
    defer chunks.deinit(allocator);
    if (cur.segment > base.edges_seg or (cur.segment == base.edges_seg and cur.used > base.edges_len)) {
        var seg = base.edges_seg;
        while (seg <= cur.segment) : (seg += 1) {
            if (!inc.edges.segmentBacked(seg)) continue;
            const start_slot: u32 = if (seg == base.edges_seg) base.edges_len else 0;
            const end_slot: u32 = if (seg == cur.segment) cur.used else inc_rt.EdgeStore.segmentCap(seg);
            if (end_slot > start_slot) {
                try chunks.append(allocator, .{ .seg = seg, .start = start_slot, .len = end_slot - start_slot });
            }
        }
    }
    try out.u32_(@intCast(chunks.items.len));
    for (chunks.items) |ch| {
        try out.u32_(ch.seg);
        try out.u32_(ch.start);
        try out.u32_(ch.len);
        const slice = inc.edges.slice(.{ .segment = ch.seg, .offset = ch.start, .len = ch.len });
        try out.raw(u64, slice);
    }

    // Compact `delta_memo` and `delta_strings` overlays (never mutates base index).
    try out.u32_(inc.delta_memo.count());
    {
        var it = inc.delta_memo.iterator();
        while (it.next()) |kv| {
            try out.u64_(kv.key_ptr.*);
            try out.u32_(kv.value_ptr.*);
        }
    }
    try out.u32_(inc.delta_strings.count());
    {
        var it = inc.delta_strings.iterator();
        while (it.next()) |kv| {
            try out.u64_(kv.key_ptr.*);
            try out.u32_(kv.value_ptr.*);
        }
    }

    // Superseded base reader keys (their current edges live in `delta_readers`).
    try out.u32_(inc.stale_base_readers.count());
    {
        var it = inc.stale_base_readers.keyIterator();
        while (it.next()) |key_ptr| try out.u32_(key_ptr.*);
    }

    // Deduplicated `delta_readers` overlay (all gen == 0 since no GC ran).
    try out.u32_(inc.delta_readers.count());
    {
        var it = inc.delta_readers.iterator();
        while (it.next()) |kv| {
            try out.u64_(kv.key_ptr.*);
            const items = kv.value_ptr.items;
            try out.u32_(@intCast(items.len));
            for (items) |reader| {
                try out.u32_(reader.id);
                try out.u32_(reader.proj_name);
            }
        }
    }
}

fn applyIncrementalDelta(in: *image.MetaIn, allocator: std.mem.Allocator, heap: *ObjectHeap, base: *const image.BaseLayout) !void {
    const inc = heap.incremental orelse return error.ImageMismatch;
    const live_n = try in.u32_();
    if (live_n > heap.objectCount() or live_n < base.inc_count) return error.ImageCorrupt;

    const inc_fields = .{
        .{ .field = "footprints", .T = u64, .idx = 0 },
        .{ .field = "names", .T = u64, .idx = 1 },
        .{ .field = "sigs", .T = u64, .idx = 2 },
        .{ .field = "levels", .T = u32, .idx = 3 },
        .{ .field = "saved", .T = inc_rt.Saved, .idx = 4 },
        .{ .field = "edge_refs", .T = inc_rt.EdgeRef, .idx = 5 },
    };
    inline for (inc_fields) |f| {
        const mapped_bytes = base.inc_mapped_bytes[f.idx];
        const total_bytes = @as(usize, live_n) * @sizeOf(f.T);
        const span_bytes = @max(mapped_bytes, total_bytes);
        const bytes = sliceAsAlignedBytesMut(f.T, @field(inc, f.field), span_bytes);
        try applyMappedDiff(in, bytes, mapped_bytes, total_bytes);
    }

    const cur_seg = try in.u32_();
    const cur_used = try in.u32_();
    const chunk_n = try in.u32_();
    var ci: u32 = 0;
    while (ci < chunk_n) : (ci += 1) {
        const seg = try in.u32_();
        const start_slot = try in.u32_();
        const len = try in.u32_();
        if (seg >= inc_rt.EdgeStore.segment_count or start_slot + len > inc_rt.EdgeStore.segmentCap(seg))
            return error.ImageCorrupt;
        if (!inc.edges.segmentBacked(seg)) try inc.edges.ensureSegmentForDelta(allocator, seg);
        const dst = inc.edges.sliceMut(.{ .segment = seg, .offset = start_slot, .len = len });
        try in.rawInto(u64, dst);
    }
    if (cur_seg != 0 or cur_used != 0) {
        inc.edges.setLoadedCursor(cur_seg, cur_used);
    }

    const dm_n = try in.u32_();
    if (dm_n != 0) {
        try inc.delta_memo.ensureTotalCapacity(allocator, dm_n);
        var i: u32 = 0;
        while (i < dm_n) : (i += 1) {
            const key = try in.u64_();
            const id = try in.u32_();
            if (id >= live_n) return error.ImageCorrupt;
            inc.delta_memo.putAssumeCapacity(key, id);
        }
    }
    const ds_n = try in.u32_();
    if (ds_n != 0) {
        try inc.delta_strings.ensureTotalCapacity(allocator, ds_n);
        var i: u32 = 0;
        while (i < ds_n) : (i += 1) {
            const key = try in.u64_();
            const id = try in.u32_();
            if (id >= live_n) return error.ImageCorrupt;
            inc.delta_strings.putAssumeCapacity(key, id);
        }
    }

    const stale_n = try in.u32_();
    if (stale_n != 0) {
        try inc.stale_base_readers.ensureTotalCapacity(allocator, stale_n);
        var si: u32 = 0;
        while (si < stale_n) : (si += 1) {
            inc.stale_base_readers.putAssumeCapacity(try in.u32_(), {});
        }
    }

    const dr_targets = try in.u32_();
    if (dr_targets != 0) {
        try inc.delta_readers.ensureTotalCapacity(allocator, dr_targets);
        var total_edges: usize = 0;
        var ti: u32 = 0;
        while (ti < dr_targets) : (ti += 1) {
            const target = try in.u64_();
            const rlen = try in.u32_();
            var list: std.ArrayListUnmanaged(inc_rt.DeltaReader) = .empty;
            errdefer list.deinit(allocator);
            try list.ensureTotalCapacity(allocator, rlen);
            var ri: u32 = 0;
            while (ri < rlen) : (ri += 1) {
                const rid = try in.u32_();
                const proj_name = try in.u32_();
                list.appendAssumeCapacity(.{ .id = rid, .gen = 0, .proj_name = proj_name });
            }
            inc.delta_readers.putAssumeCapacity(target, list);
            total_edges += rlen;
        }
        inc.delta_edge_count = total_edges;
    }

    inc.memo_count = live_n;
    inc.base_reverse_thunks = live_n;
}

// --- delta apply (load) -----------------------------------------------------

/// Apply a verified `<path>.delta` body on top of an already-mapped base image.
pub fn applyDelta(engine: *Engine, base: *const image.BaseLayout, loaded: *const LoadedDelta) !void {
    const prof = image.profEnabled();
    const t0 = if (prof) image.nowNs() else 0;
    var in: image.MetaIn = .{ .data = loaded.body, .at = loaded.meta_at };

    try applyInternDelta(&in, engine.allocator, &engine.intern);
    try applyNamesDelta(&in, engine.allocator, &engine.registry.name_tree);
    try applyDeferredDelta(engine, &in);
    try applyChunksDelta(engine.allocator, &in, &engine.registry);
    engine.collection.chunks_scanned = engine.registry.count();
    try applyHeapDelta(&in, &engine.heap, base);
    const builtins_bits = try in.u64_();
    if (builtins_bits == 0) return error.ImageCorrupt;
    engine.image_builtins = .{ .bits = builtins_bits };
    try applyIncrementalDelta(&in, engine.allocator, &engine.heap, base);
    try image.readImports(&in, engine);
    try image.readInputs(&in, engine.incremental_inputs.?);
    const inc_loaded = engine.heap.incremental.?;
    const rev = &inc_loaded.base_reverse;
    if (engine.sources.imports.by_index.items.len < rev.entries or engine.incremental_inputs.?.count() < rev.inputs)
        return error.ImageCorrupt;
    inc_loaded.base_reverse_entries = @intCast(engine.sources.imports.by_index.items.len);
    try image.readDerivations(&in, &engine.store.realization.registry);
    if (in.at != loaded.body.len) return error.ImageCorrupt;
    engine.image_bootstrap_end = engine.heap.collection.bootstrap_end;

    if (prof) {
        const inc = engine.heap.incremental.?;
        std.debug.print("inc-prof load.DELTA: {d:.2} MB in {d:.2} ms (objects={d}, d_memo={d}, d_str={d}, d_rev={d})\n", .{
            @as(f64, @floatFromInt(loaded.raw.len)) / (1024.0 * 1024.0),
            image.ms(image.nowNs() - t0),
            engine.heap.objectCount(),
            inc.delta_memo.count(),
            inc.delta_strings.count(),
            inc.delta_edge_count,
        });
    }
}
