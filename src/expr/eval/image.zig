//! Persistent heap image for incremental evaluation across processes
//! (docs/incremental.md).
//!
//! An image is a whole evaluated engine: interned strings, the chunk name
//! tree, deferred bodies, chunks, the raw heap stores with their free lists,
//! incremental footprints and retained targets, the import registry, the
//! observed-input table, and derivation records. Loading it into a freshly
//! initialized engine reproduces every id exactly — strings re-intern in id
//! order, chunks and deferred bodies re-register in id order, store slots are
//! refilled segment by segment — so heap values need no remapping. Each
//! reproduction is checked; any mismatch abandons the image and the engine
//! evaluates from scratch. Heap objects carry no raw pointers (spilled
//! capture slices reference `(segment, offset)` in the value store), so
//! loaded stores need no pointer relocation.
//!
//! Loading is followed by an ordinary revision: inputs are re-checked
//! against the host and whatever read a changed one is re-armed, so a stale
//! image can never produce a stale answer.

const std = @import("std");
const runtime = @import("runtime");
const store_domain = @import("store");
const ast_mod = @import("syntax").ast;
const Engine = @import("../evaluator.zig").Engine;
const bytecode = @import("../bytecode.zig");
const deferred_table = @import("../compiler.zig").deferred_table;
const deferred_compile = @import("../compiler.zig").deferred;
const Capture = @import("../compiler/types.zig").Capture;
const key_mod = @import("../bytecode/chunk/cache/key.zig");
const imports_mod = @import("imports.zig");
const incremental_mod = @import("incremental.zig");

const heap_mod = runtime.heap;
const ObjectHeap = heap_mod.ObjectHeap;
const Object = heap_mod.Object;
const Value = runtime.value.Value;
const thunk_mod = runtime.thunk;
const future_mod = runtime.future;
const types = runtime.types;
const Chunk = bytecode.Chunk;
const FileCache = store_domain.FileCache;

const magic = "FIXI";
const checksum_seed: u64 = 0x1a6e_c4ec;

fn profEnabled() bool {
    return std.c.getenv("FIX_INC_PROFILE") != null;
}

fn nowNs() u64 {
    return @import("base").clock.monotonicNs();
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

/// The trailer checksum: a hash of the hashes of each `checksum_block`
/// of the body, so a load can hash its blocks in parallel.
const checksum_block: usize = 64 << 20;

fn checksum(bytes: []const u8) u64 {
    const blocks = (bytes.len + checksum_block - 1) / checksum_block;
    var hashes_buf: [256]u64 = undefined;
    if (blocks > hashes_buf.len) return std.hash.XxHash3.hash(checksum_seed, bytes);
    const hashes = hashes_buf[0..blocks];
    const Block = struct {
        fn run(data: []const u8, out: []u64, first: usize, step: usize) void {
            var b = first;
            while (b < out.len) : (b += step) {
                const lo = b * checksum_block;
                out[b] = std.hash.XxHash3.hash(checksum_seed, data[lo..@min(data.len, lo + checksum_block)]);
            }
        }
    };
    const threads_max = 16;
    const n = @min(threads_max, @max(1, blocks));
    var threads: [threads_max]?std.Thread = @splat(null);
    for (1..n) |i| threads[i] = std.Thread.spawn(.{}, Block.run, .{ bytes, hashes, i, n }) catch blk: {
        Block.run(bytes, hashes, i, n);
        break :blk null;
    };
    Block.run(bytes, hashes, 0, n);
    for (threads[1..n]) |t| if (t) |th| th.join();
    return combineBlockHashes(hashes);
}

fn combineBlockHashes(hashes: []const u64) u64 {
    return std.hash.XxHash3.hash(checksum_seed, std.mem.sliceAsBytes(hashes));
}

/// The writer's side of `checksum`: hashes the stream block by block.
const BlockHasher = struct {
    block: std.hash.XxHash3 = .init(checksum_seed),
    in_block: usize = 0,
    hashes: std.ArrayListUnmanaged(u64) = .empty,
    /// More blocks than `checksum` fans out over: one hash of everything.
    whole: std.hash.XxHash3 = .init(checksum_seed),
    total: usize = 0,

    fn update(self: *BlockHasher, bytes_in: []const u8) void {
        self.whole.update(bytes_in);
        self.total += bytes_in.len;
        var bytes = bytes_in;
        while (bytes.len != 0) {
            const take = @min(bytes.len, checksum_block - self.in_block);
            self.block.update(bytes[0..take]);
            self.in_block += take;
            bytes = bytes[take..];
            if (self.in_block == checksum_block) self.endBlock();
        }
    }

    fn endBlock(self: *BlockHasher) void {
        self.hashes.append(std.heap.page_allocator, self.block.final()) catch {};
        self.block = .init(checksum_seed);
        self.in_block = 0;
    }

    fn final(self: *BlockHasher) u64 {
        defer self.hashes.deinit(std.heap.page_allocator);
        if (self.in_block != 0) self.endBlock();
        const blocks = (self.total + checksum_block - 1) / checksum_block;
        if (blocks > 256 or self.hashes.items.len != blocks) return self.whole.final();
        return combineBlockHashes(self.hashes.items);
    }
};
const format_version: u32 = 11;

pub const Error = error{ ImageMismatch, ImageCorrupt, Unpersistable, UnpersistableSettledThunk, UnpersistableDeferredBody, UnpersistableName, UnpersistableChunk } || std.mem.Allocator.Error;

// --- encoding ---------------------------------------------------------------

/// Image writer: every byte also feeds the trailer checksum.
const Out = struct {
    w: *std.Io.Writer,
    hash: *BlockHasher,

    fn put(self: Out, b: []const u8) !void {
        self.hash.update(b);
        try self.w.writeAll(b);
    }
    fn u8_(self: Out, v: u8) !void {
        try self.put(&.{v});
    }
    fn int(self: Out, comptime T: type, v: T) !void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try self.put(&buf);
    }
    fn u16_(self: Out, v: u16) !void {
        try self.int(u16, v);
    }
    fn u32_(self: Out, v: u32) !void {
        try self.int(u32, v);
    }
    fn u64_(self: Out, v: u64) !void {
        try self.int(u64, v);
    }
    fn bytes(self: Out, b: []const u8) !void {
        try self.u64_(b.len);
        try self.put(b);
    }
    fn raw(self: Out, comptime T: type, items: []const T) !void {
        try self.put(std.mem.sliceAsBytes(items));
    }
    fn slice(self: Out, comptime T: type, items: []const T) !void {
        try self.u64_(items.len);
        try self.raw(T, items);
    }
    fn pod(self: Out, value: anytype) !void {
        try self.put(std.mem.asBytes(&value));
    }
};

const In = struct {
    data: []const u8,
    at: usize = 0,
    /// Large copies deferred by `rawIntoLater`, run in parallel by
    /// `runCopies` (nothing reads their destinations before then).
    copies: ?*std.ArrayListUnmanaged(Copy) = null,
    allocator: std.mem.Allocator = undefined,

    const Copy = struct { dst: [*]u8, src: [*]const u8, len: usize };

    /// `rawInto`, possibly deferred to `runCopies`.
    fn rawIntoLater(self: *In, comptime T: type, dst: []T) Error!void {
        const len = dst.len * @sizeOf(T);
        const src = try self.take(len);
        if (self.copies) |list| if (len >= 1 << 16) {
            try list.append(self.allocator, .{ .dst = @ptrCast(dst.ptr), .src = src.ptr, .len = len });
            return;
        };
        @memcpy(std.mem.sliceAsBytes(dst), src);
    }

    fn take(self: *In, n: usize) Error![]const u8 {
        if (n > self.data.len - self.at) return error.ImageCorrupt;
        const out = self.data[self.at..][0..n];
        self.at += n;
        return out;
    }
    fn u8_(self: *In) Error!u8 {
        return (try self.take(1))[0];
    }
    fn u16_(self: *In) Error!u16 {
        return std.mem.readInt(u16, (try self.take(2))[0..2], .little);
    }
    fn u32_(self: *In) Error!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }
    fn u64_(self: *In) Error!u64 {
        return std.mem.readInt(u64, (try self.take(8))[0..8], .little);
    }
    fn bytes(self: *In) Error![]const u8 {
        return self.take(@intCast(try self.u64_()));
    }
    /// `n` POD items, copied into `allocator`-owned, properly aligned memory.
    fn rawOwned(self: *In, allocator: std.mem.Allocator, comptime T: type, n: usize) Error![]T {
        const src = try self.take(n * @sizeOf(T));
        const out = try allocator.alloc(T, n);
        @memcpy(std.mem.sliceAsBytes(out), src);
        return out;
    }
    fn sliceOwned(self: *In, allocator: std.mem.Allocator, comptime T: type) Error![]T {
        return self.rawOwned(allocator, T, @intCast(try self.u64_()));
    }
    /// Copy `n` POD items straight into `dst`.
    fn rawInto(self: *In, comptime T: type, dst: []T) Error!void {
        @memcpy(std.mem.sliceAsBytes(dst), try self.take(dst.len * @sizeOf(T)));
    }
    fn pod(self: *In, comptime T: type) Error!T {
        var out: T = undefined;
        @memcpy(std.mem.asBytes(&out), try self.take(@sizeOf(T)));
        return out;
    }
};

// --- identity ---------------------------------------------------------------

/// Where the image for evaluating `key_text` lives:
/// `<cache>/fix/images/<build-id>/<hash(key_text)>.img`. The binary's
/// identity is the directory, like the chunk cache: a rebuilt `fix` never
/// reads another build's image. Null when no cache root is known.
pub fn imagePath(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, key_text: []const u8) !?[]u8 {
    const root = if (env.get("XDG_CACHE_HOME")) |x| (if (x.len != 0) try std.fs.path.join(allocator, &.{ x, "fix", "images" }) else null) else null;
    const base = root orelse blk: {
        const home = env.get("HOME") orelse return null;
        if (home.len == 0) return null;
        break :blk try std.fs.path.join(allocator, &.{ home, ".cache", "fix", "images" });
    };
    defer allocator.free(base);
    var id_buf: [64]u8 = undefined;
    const build_id = key_mod.selfBuildId(&id_buf) orelse "unknown-build";
    var name: [32]u8 = undefined;
    const name_text = std.fmt.bufPrint(&name, "{x:0>16}.img", .{std.hash.Wyhash.hash(0x1a6e, key_text)}) catch unreachable;
    return try std.fs.path.join(allocator, &.{ base, build_id, name_text });
}

// --- save -------------------------------------------------------------------

/// Write `engine`'s evaluated state to `path` (atomically, via a sibling
/// temporary). The engine must be quiescent — between evaluations, with no
/// fiber mid-body — and in incremental mode.
pub const SaveMode = enum {
    /// Write the image before returning.
    sync,
    /// Write it from a forked child after the heap is prepared, so the
    /// caller (a CLI run about to exit) does not wait for the write. The
    /// next load waits for it (`lockImage`).
    detached,
};

/// Persist the engine's evaluated state at `path` (world quiescent, no
/// evaluation running). `stopWorld`/`resumeWorld` park the engine's workers
/// around a detached fork, so no other thread holds a lock the child needs.
pub fn save(engine: *Engine, io: std.Io, path: []const u8, key_text: []const u8, mode: SaveMode) !void {
    if (engine.heap.incremental == null or engine.incremental_inputs == null) return error.Unpersistable;

    // Quiesce background chunk-cache writer threads before any potential fork.
    engine.flushChunkCacheWrites();

    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var random: [8]u8 = undefined;
    std.Io.random(io, &random);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrintZ(&tmp_buf, "{s}.tmp-{s}", .{ path, std.fmt.bytesToHex(random, .lower) });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try std.fmt.bufPrintZ(&path_buf, "{s}", .{path});

    // Hugetlb mappings carry MADV_DONTFORK and disappear in a forked child;
    // fall back to a synchronous save if any huge pages are active.
    const effective_mode: SaveMode = if (mode == .detached and @import("base").hugetlb.mappedBytes() == 0) .detached else .sync;

    // Held (exclusively) until the image is in place, by whichever process
    // writes it; a load waits for it.
    const lock = try lockImage(path, .exclusive);
    // Stop helper workers before either forking or normalizing the heap so
    // no worker thread holds an allocator lock or mutates TLABs concurrently.
    const stopped = engine.stopWorldForFork();
    if (effective_mode == .detached) {
        const pid = c.fork();
        if (pid == 0) {
            // Child: nothing else runs here. Detach from the caller's
            // output, so a pipe reading it ends when the parent exits.
            const devnull = c.open("/dev/null", @bitCast(std.posix.O{ .ACCMODE = .RDWR }), @as(c_uint, 0));
            if (devnull >= 0) {
                _ = c.dup2(devnull, 0);
                _ = c.dup2(devnull, 1);
                _ = c.dup2(devnull, 2);
                if (devnull > 2) _ = c.close(devnull);
            }
            const ok = blk: {
                normalizeForSave(engine) catch break :blk false;
                writeImageFile(engine, tmp_path, path_z, key_text) catch break :blk false;
                break :blk true;
            };
            c._exit(if (ok) 0 else 1);
        }
        if (pid > 0) {
            if (stopped) engine.resumeWorldAfterFork();
            // The child's copy of the lock descriptor keeps the lock.
            _ = c.close(lock);
            return;
        }
        // Fork failed: fall through to write synchronously while stopped.
    }
    defer if (stopped) engine.resumeWorldAfterFork();
    defer _ = c.close(lock);
    try normalizeForSave(engine);
    try writeImageFile(engine, tmp_path, path_z, key_text);
}

fn writeImageFile(engine: *Engine, tmp_path: [:0]const u8, path: [:0]const u8, key_text: []const u8) !void {
    const fd = c.open(tmp_path.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }), @as(c_uint, 0o644));
    if (fd < 0) return error.ImageWriteFailed;
    var renamed = false;
    defer if (!renamed) {
        _ = c.unlink(tmp_path.ptr);
    };
    {
        defer _ = c.close(fd);
        var buffer: [1 << 20]u8 = undefined;
        var fw: FdWriter = .{ .fd = fd, .interface = .{ .vtable = &.{ .drain = FdWriter.drain }, .buffer = &buffer } };
        var hash: BlockHasher = .{};
        writeBody(engine, .{ .w = &fw.interface, .hash = &hash }, key_text) catch |err| switch (err) {
            error.WriteFailed => return error.ImageWriteFailed,
            else => return err,
        };
        // Trailer: checksum of everything before it, verified before a load
        // touches the engine (writes are not fsynced; a torn image rejects).
        fw.interface.writeInt(u64, hash.final(), .little) catch return error.ImageWriteFailed;
        fw.interface.flush() catch return error.ImageWriteFailed;
    }
    if (c.rename(tmp_path.ptr, path.ptr) != 0) return error.ImageWriteFailed;
    renamed = true;
}

/// A buffered writer straight to a file descriptor (usable in a forked
/// child, where no I/O runtime threads exist).
const FdWriter = struct {
    fd: c_int,
    interface: std.Io.Writer,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FdWriter = @fieldParentPtr("interface", w);
        try self.writeAll(w.buffer[0..w.end]);
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.writeAll(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.writeAll(last);
        return n + last.len * splat;
    }

    fn writeAll(self: *FdWriter, bytes: []const u8) std.Io.Writer.Error!void {
        var off: usize = 0;
        while (off < bytes.len) {
            const r = c.write(self.fd, bytes[off..].ptr, bytes.len - off);
            if (r <= 0) return error.WriteFailed;
            off += @intCast(r);
        }
    }
};

const LockMode = enum { shared, exclusive };

/// The image's lock file: a writer holds it exclusively until its image is
/// in place; a load takes it shared first, so it waits for a save still in
/// flight (a detached one) instead of reading the image before it.
fn lockImage(path: []const u8, mode: LockMode) !c_int {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const lock_path = try std.fmt.bufPrintZ(&buf, "{s}.lock", .{path});
    const fd = c.open(lock_path.ptr, @bitCast(std.posix.O{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }), @as(c_uint, 0o644));
    if (fd < 0) return error.ImageLockFailed;
    const op: c_int = if (mode == .exclusive) 2 else 1; // LOCK_EX / LOCK_SH
    while (c.flock(fd, op) != 0) {}
    return fd;
}

const c = struct {
    extern "c" fn fork() c_int;
    extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
    extern "c" fn pread(fd: c_int, buf: [*]u8, n: usize, offset: i64) isize;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn dup2(old: c_int, new: c_int) c_int;
    extern "c" fn flock(fd: c_int, op: c_int) c_int;
    extern "c" fn _exit(code: c_int) noreturn;
};

fn writeBody(engine: *Engine, o: Out, key_text: []const u8) !void {
    const heap = &engine.heap;
    const inputs = engine.incremental_inputs.?;
    const prof = profEnabled();
    var p_prev = o.hash.total;
    var t_prev = if (prof) nowNs() else 0;
    const step = struct {
        fn log(enabled: bool, name: []const u8, hash: *const BlockHasher, prev_bytes: *usize, prev_t: *u64) void {
            if (!enabled) return;
            const t = nowNs();
            const b = hash.total;
            std.debug.print("inc-prof save.{s}: {d:.2} MB ({d:.1} ms)\n", .{ name, @as(f64, @floatFromInt(b - prev_bytes.*)) / (1024.0 * 1024.0), ms(t - prev_t.*) });
            prev_bytes.* = b;
            prev_t.* = t;
        }
    }.log;
    try o.put(magic);
    try o.u32_(format_version);
    try o.bytes(key_text);
    step(prof, "header", o.hash, &p_prev, &t_prev);
    try writeIntern(o, engine.allocator, &engine.intern);
    step(prof, "intern", o.hash, &p_prev, &t_prev);
    try writeNames(o, &engine.registry);
    step(prof, "names", o.hash, &p_prev, &t_prev);
    try writeDeferred(engine, o);
    step(prof, "deferred", o.hash, &p_prev, &t_prev);
    try writeChunks(o, &engine.registry);
    step(prof, "chunks", o.hash, &p_prev, &t_prev);
    try writeHeap(o, heap);
    step(prof, "heap_total", o.hash, &p_prev, &t_prev);
    try o.u64_(if (engine.builtins_value) |b| b.bits else 0);
    try writeIncremental(o, engine);
    step(prof, "inc_total", o.hash, &p_prev, &t_prev);
    try writeImports(o, heap, &engine.sources.imports);
    step(prof, "imports", o.hash, &p_prev, &t_prev);
    try writeInputs(o, inputs);
    step(prof, "inputs", o.hash, &p_prev, &t_prev);
    try writeDerivations(o, &engine.store.realization.registry);
    step(prof, "derivations", o.hash, &p_prev, &t_prev);
    try o.put("END!");
    if (prof) {
        std.debug.print("inc-prof save.TOTAL: {d:.2} MB (intern={d}, names={d}, deferred={d}, chunks={d}, objects={d}, imports={d}, inputs={d})\n", .{
            @as(f64, @floatFromInt(o.hash.total)) / (1024.0 * 1024.0),
            engine.intern.count(),
            engine.registry.nameCount(),
            engine.compilation.deferred_table.entries.count(),
            engine.registry.count(),
            heap.objects.count(),
            engine.sources.imports.by_index.items.len,
            inputs.list.items.len,
        });
    }
}

/// Put the heap into a state with no process-local references and no
/// in-flight work: settled errored thunks are re-armed (their failure records
/// live outside the heap), effect annotations are dropped, borrowed attr
/// positions are copied into the heap, and every unfilled reservation is
/// returned to the free lists.
/// Bytes a resumed run may allocate before its save collects first.
const save_collect_threshold: u64 = 256 << 20;

fn normalizeForSave(engine: *Engine) !void {
    const heap = &engine.heap;
    const inc = heap.incremental.?;
    // Compile non-elided deferred bodies first (they may allocate objects/values).
    // An uncompiled deferred body is stored as a source span to re-parse,
    // which only parser-elided bodies support.
    const table = &engine.compilation.deferred_table;
    const deferred_n: u32 = table.entries.count();
    var did: u32 = 0;
    while (did < deferred_n) : (did += 1) {
        const entry = table.get(did);
        if (entry.compiled.load(.acquire) != 0 or entry.node.tag == .elided) continue;
        const line_index = try table.lineIndexFor(entry.source);
        const chunk_id = try deferred_compile.compile(table.allocator, &engine.registry, &engine.intern, heap, null, table.let_float, entry, line_index);
        entry.compiled.store(chunk_id + 1, .release);
    }

    // Reclaim garbage first so the image carries the live set. Below the
    // arming line the first call only arms tracking; the second collects.
    // (Incremental engines root precisely from the start, so nothing
    // allocated before arming stays pinned.)
    // A resumed run that allocated little since the image was loaded (and
    // never armed collection) leaves little garbage: a full collection would
    // cost more than the dead objects it keeps out of the image (a later
    // save collects them).
    var allocated = heap.collection.alloc_since_gc.load(.monotonic);
    for (heap.worker_locals) |*local| allocated += local.gc_alloc_pending;
    var collected = !(engine.image_builtins != null and
        !heap.collection.collect_enabled and
        heap.collection.report.collections.load(.monotonic) == 0 and
        allocated < save_collect_threshold);
    if (collected) {
        if (!heap.collection.collect_enabled) engine.collectMajorSerialForSave();
        engine.collectMajorSerialForSave();
    }

    while (true) {
        // Retire every worker's unfilled TLAB tails BEFORE building `free` so
        // the scan below never reads uninitialized slots.
        heap.gcRetireRangeChunks();
        heap.gcRetireObjectChunks();

        var free = try heap.freeObjectBits(engine.allocator);
        defer free.deinit(engine.allocator);
        const count = heap.objects.count();
        var retry_after_gc = false;
        var id: types.ObjectId = 0;
        while (id < count) : (id += 1) {
            if (free.isSet(id)) continue;
            const object = heap.objects.getMut(id);
            switch (object.*) {
                .thunk => |*t| {
                    const raw = t.future.state.load(.monotonic);
                    if (raw == future_mod.poisoned_state) continue;
                    const state: future_mod.FutureState = @enumFromInt(future_mod.stateFieldRaw(raw));
                    const uncommitted_effects = state == .resolved and
                        (raw & future_mod.flag_has_effects != 0) and
                        (raw & future_mod.flag_demanded == 0);
                    switch (state) {
                        .errored, .blackhole => {
                            if (!inc.saved[id].valid) {
                                if (!collected) {
                                    retry_after_gc = true;
                                    break;
                                }
                                return error.UnpersistableSettledThunk;
                            }
                            t.rearmQuiescent(inc.saved[id].target);
                            inc.saved[id].valid = false;
                            inc.edge_refs[id] = .{};
                            inc.footprints[id] = 0;
                        },
                        .evaluating => {
                            t.future.reset();
                            inc.edge_refs[id] = .{};
                        },
                        .resolved => {
                            if (uncommitted_effects) {
                                if (!inc.saved[id].valid) {
                                    if (!collected) {
                                        retry_after_gc = true;
                                        break;
                                    }
                                    return error.UnpersistableSettledThunk;
                                }
                                t.rearmQuiescent(inc.saved[id].target);
                                inc.saved[id].valid = false;
                                inc.edge_refs[id] = .{};
                                inc.footprints[id] = 0;
                            } else if (raw & future_mod.flag_has_effects != 0) {
                                _ = t.future.state.fetchAnd(~future_mod.flag_has_effects, .monotonic);
                            }
                        },
                        .unresolved => {},
                    }
                },
                .attrs => |*a| try heap.internalizeAttrPositions(a),
                else => {},
            }
        }
        if (retry_after_gc) {
            collected = true;
            if (!heap.collection.collect_enabled) engine.collectMajorSerialForSave();
            engine.collectMajorSerialForSave();
            continue;
        }
        break;
    }
    // `internalizeAttrPositions` may have opened a range TLAB for attr_positions.
    heap.gcRetireRangeChunks();
    heap.gcRetireObjectChunks();
}

fn writeIntern(o: Out, allocator: std.mem.Allocator, intern: *runtime.intern.InternTable) !void {
    var filled = try intern.filledIds(allocator);
    defer filled.deinit(allocator);
    const n = intern.count();
    try o.u32_(n);
    var id: u32 = 0;
    while (id < n) : (id += 1) {
        const is_filled = filled.isSet(id);
        try o.u8_(@intFromBool(is_filled));
        if (is_filled) try o.bytes(intern.get(id));
    }
}

fn writeNames(o: Out, registry: *bytecode.chunk.ChunkRegistry) !void {
    const n = registry.nameCount();
    try o.u32_(n);
    var id: u32 = 1;
    while (id < n) : (id += 1) {
        const node = registry.nameNode(id) orelse return error.UnpersistableName;
        try o.u32_(node.parent);
        try o.u32_(node.segment);
        try o.u8_(@intFromBool(node.synthetic));
    }
}

fn writeDeferred(engine: *Engine, o: Out) !void {
    const table = &engine.compilation.deferred_table;
    const n: u32 = table.entries.count();
    try o.u32_(n);
    // Source texts, deduplicated by identity: entries of one file share one.
    var sources: std.AutoHashMapUnmanaged(usize, u32) = .empty;
    defer sources.deinit(engine.allocator);
    var order: std.ArrayListUnmanaged([]const u8) = .empty;
    defer order.deinit(engine.allocator);
    var id: u32 = 0;
    while (id < n) : (id += 1) {
        const entry = table.get(id);
        if (entry.compiled.load(.acquire) != 0) continue;
        const gop = try sources.getOrPut(engine.allocator, @intFromPtr(entry.source.ptr));
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(order.items.len);
            try order.append(engine.allocator, entry.source);
        }
    }
    try o.u32_(@intCast(order.items.len));
    for (order.items) |text| try o.bytes(text);

    id = 0;
    while (id < n) : (id += 1) {
        const entry = table.get(id);
        const compiled = entry.compiled.load(.acquire);
        try o.u32_(compiled);
        try o.u32_(entry.name_id);
        try o.u16_(entry.with_count);
        try o.u32_(@intCast(entry.scope.len));
        for (entry.scope) |cap| {
            try o.bytes(cap.name);
            try o.u32_(cap.name_id);
            try o.u8_(@intFromEnum(cap.kind));
            try o.u32_(cap.index);
        }
        try o.u8_(@intFromBool(entry.base_path != null));
        if (entry.base_path) |p| try o.bytes(p);
        try o.u8_(@intFromBool(entry.source_path != null));
        if (entry.source_path) |p| try o.bytes(p);
        try o.u32_(if (entry.source_file_id) |f| f + 1 else 0);
        if (compiled != 0) continue;
        // An uncompiled body must re-parse from its span: only parser-elided
        // bodies are guaranteed to (see chunk cache `writeDeferredRecord`).
        if (entry.node.tag != .elided) return error.UnpersistableDeferredBody;
        try o.u32_(sources.get(@intFromPtr(entry.source.ptr)).?);
        try o.u32_(entry.node.data.atom.offset);
        try o.u32_(entry.node.data.atom.len);
    }
}

fn writeChunks(o: Out, registry: *bytecode.chunk.ChunkRegistry) !void {
    const n = registry.count();
    try o.u32_(n);
    var id: types.ChunkId = 0;
    while (id < n) : (id += 1) {
        const chunk = registry.get(id) orelse return error.UnpersistableChunk;
        try o.u32_(registry.nameOf(id) orelse bytecode.root_name_id);
        try o.slice(u8, chunk.code);
        try o.slice(Value, chunk.constants);
        try o.u16_(chunk.local_count);
        try o.u16_(chunk.arity);
        try o.u8_(chunk.strict_params);
        try o.pod(chunk.scheduling);
        try o.slice(heap_mod.AttrEntry, chunk.function_args);
        try o.slice(heap_mod.AttrPosEntry, chunk.function_arg_pos);
        try o.slice(heap_mod.AttrPosEntry, chunk.attr_pos);
        try o.slice(types.InternId, chunk.attr_names);
        try o.slice(u8, chunk.capture_bytes);
        try o.slice(Chunk.SourceMapEntry, chunk.source_map);
        try o.pod(chunk.body_span);
        try o.pod(chunk.lambda_pattern);
    }
}

/// A store's slots as alternating runs: `live` slots carry their bytes,
/// `free` slots (on a free list: stale dead contents) carry only a length and
/// are not restored. Keeps an image near the live set, not the reserved heap.
/// Free gaps shorter than this are written as if live (their contents are
/// dead and never read): a load then copies a few long runs, not millions of
/// short ones.
const min_free_gap = 256;

/// Whether `[i, i + min_free_gap)` is all free (a gap worth skipping).
fn longGap(free: *const std.DynamicBitSetUnmanaged, first_id: u32, i: usize, len: usize) bool {
    const end = @min(len, i + min_free_gap);
    if (end - i < min_free_gap and end != len) return false;
    var k = i;
    while (k < end) : (k += 1) if (!free.isSet(first_id + k)) return false;
    return true;
}

fn writeRuns(o: Out, comptime Elem: type, comptime Second: type, elems: []const Elem, seconds: ?[]const Second, free: *const std.DynamicBitSetUnmanaged, first_id: u32) !void {
    var i: usize = 0;
    while (i < elems.len) {
        const live_start = i;
        while (i < elems.len and (!free.isSet(first_id + i) or !longGap(free, first_id, i, elems.len))) i += 1;
        try o.u32_(@intCast(i - live_start));
        try o.raw(Elem, elems[live_start..i]);
        if (seconds) |sec| try o.raw(Second, sec[live_start..i]);
        const free_start = i;
        while (i < elems.len and free.isSet(first_id + i)) i += 1;
        try o.u32_(@intCast(i - free_start));
    }
}

fn readRuns(in: *In, comptime Elem: type, comptime Second: type, elems: []Elem, seconds: ?[]Second) !void {
    var i: usize = 0;
    while (i < elems.len) {
        const live: usize = try in.u32_();
        if (live > elems.len - i) return error.ImageCorrupt;
        try in.rawIntoLater(Elem, elems[i..][0..live]);
        if (seconds) |sec| try in.rawIntoLater(Second, sec[i..][0..live]);
        i += live;
        // Free slots are left untouched (never faulted in): their contents
        // are dead by definition, and readers consult the free lists.
        const free: usize = try in.u32_();
        if (free > elems.len - i) return error.ImageCorrupt;
        i += free;
        if (live == 0 and free == 0) return error.ImageCorrupt;
    }
}

fn writeStableStore(o: Out, comptime Store: type, store: *const Store, free: *const std.DynamicBitSetUnmanaged, n: u32) !void {
    try o.u32_(n);
    var start: u32 = 0;
    var segment: u32 = 0;
    while (start < n) : (segment += 1) {
        const cap = Store.globalIdOf(segment + 1, 0) - Store.globalIdOf(segment, 0);
        const len = @min(cap, n - start);
        const range: Store.Range = .{ .segment = segment, .offset = 0, .len = len };
        const backed = store.segmentBacked(segment);
        try o.u8_(@intFromBool(backed));
        if (backed) try writeRuns(o, Store.Elem, Store.Paired, store.slice(range), if (comptime Store.has_second) store.sliceSecond(range) else null, free, start);
        start += len;
    }
}

const FreeRangeMarker = struct {
    free: *std.DynamicBitSetUnmanaged,
    fn mark(comptime Store: type) fn (FreeRangeMarker, u32, u32, u32) anyerror!void {
        return struct {
            fn f(self: FreeRangeMarker, segment: u32, offset: u32, len: u32) anyerror!void {
                const first = Store.globalIdOf(segment, offset);
                if (first + len > self.free.bit_length) return error.ImageCorrupt;
                self.free.setRangeValue(.{ .start = first, .end = first + len }, true);
            }
        }.f;
    }
};

fn markFreeRanges(comptime Store: type, list: anytype, free: *std.DynamicBitSetUnmanaged) !void {
    const marker: FreeRangeMarker = .{ .free = free };
    try list.forEachRange(marker, FreeRangeMarker.mark(Store));
}

/// Emits free ranges clipped to a store's written end (`writeHeap`).
const FreeRangeWriter = struct {
    o: Out,
    store_end: u32,
    global: *const fn (u32, u32) u32,
    count_only: bool = false,
    counted: u64 = 0,
    fn emit(self: *FreeRangeWriter, segment: u32, offset: u32, len: u32) anyerror!void {
        const first = self.global(segment, offset);
        if (first >= self.store_end) return;
        const kept = @min(len, self.store_end - first);
        self.counted += 1;
        if (self.count_only) return;
        try self.o.u32_(segment);
        try self.o.u32_(offset);
        try self.o.u32_(kept);
    }
};

fn writeIdsBelow(o: Out, allocator: std.mem.Allocator, ids: []const types.ObjectId, n: u32) !void {
    var all_below = true;
    for (ids) |id| all_below = all_below and id < n;
    if (all_below) return o.raw(types.ObjectId, ids);
    var kept: std.ArrayListUnmanaged(types.ObjectId) = .empty;
    defer kept.deinit(allocator);
    for (ids) |id| if (id < n) try kept.append(allocator, id);
    try o.raw(types.ObjectId, kept.items);
}

/// One past the last slot of `[0, n)` not in `free` (at least `floor`): the
/// free tail of an id space is dropped from the image, so its size tracks
/// the live set rather than the run's high-water mark.
fn liveEnd(free: *const std.DynamicBitSetUnmanaged, n: u32, floor: u32) u32 {
    var end = n;
    while (end > floor and free.isSet(end - 1)) end -= 1;
    return end;
}

fn writeHeap(o: Out, heap: *ObjectHeap) !void {
    var free_objects_bits = try heap.freeObjectBits(heap.allocator);
    defer free_objects_bits.deinit(heap.allocator);
    const n = liveEnd(&free_objects_bits, heap.objects.count(), heap.collection.bootstrap_end);
    try o.u32_(n);
    if (n > 0) try writeRuns(o, Object, void, @as([*]const Object, @ptrCast(heap.objects.get(0)))[0..n], null, &free_objects_bits, 0);
    var store_ends: [heap_mod.range_stores.len]u32 = undefined;
    inline for (heap_mod.range_stores, 0..) |row, si| {
        const store = &@field(heap, row.store);
        var free = try std.DynamicBitSetUnmanaged.initEmpty(heap.allocator, store.count());
        defer free.deinit(heap.allocator);
        try markFreeRanges(row.Store, &@field(heap, row.shared), &free);
        for (heap.worker_locals) |*local| try markFreeRanges(row.Store, &@field(local, row.free), &free);
        store_ends[si] = liveEnd(&free, store.count(), 0);
        try writeStableStore(o, row.Store, store, &free, store_ends[si]);
    }

    // Free object slots (all shards and the shared overflow) below `n`.
    if (comptime heap_mod.gc_debug) {
        var free_ids: std.ArrayListUnmanaged(types.ObjectId) = .empty;
        defer free_ids.deinit(heap.allocator);
        var fid: types.ObjectId = 0;
        while (fid < n) : (fid += 1) {
            if (free_objects_bits.isSet(fid)) try free_ids.append(heap.allocator, fid);
        }
        try o.u64_(free_ids.items.len);
        try o.raw(types.ObjectId, free_ids.items);
    } else {
        var free_objects: u64 = 0;
        for (heap.gc_shared_free_objects.items) |id| free_objects += @intFromBool(id < n);
        for (heap.worker_locals) |*local| for (local.gc_free_objects.items) |id| {
            free_objects += @intFromBool(id < n);
        };
        try o.u64_(free_objects);
        try writeIdsBelow(o, heap.allocator, heap.gc_shared_free_objects.items, n);
        for (heap.worker_locals) |*local| try writeIdsBelow(o, heap.allocator, local.gc_free_objects.items, n);
    }
    // Free ranges below each store's end, per store.
    inline for (heap_mod.range_stores, 0..) |row, si| {
        var counter: FreeRangeWriter = .{ .o = o, .store_end = store_ends[si], .global = &row.Store.globalIdOf, .count_only = true };
        try @field(heap, row.shared).forEachRange(&counter, FreeRangeWriter.emit);
        for (heap.worker_locals) |*local| try @field(local, row.free).forEachRange(&counter, FreeRangeWriter.emit);
        try o.u64_(counter.counted);
        var writer: FreeRangeWriter = .{ .o = o, .store_end = store_ends[si], .global = &row.Store.globalIdOf };
        try @field(heap, row.shared).forEachRange(&writer, FreeRangeWriter.emit);
        for (heap.worker_locals) |*local| try @field(local, row.free).forEachRange(&writer, FreeRangeWriter.emit);
    }
    try o.u32_(heap.empty_list_id orelse std.math.maxInt(u32));
    try o.u32_(heap.empty_attrs_id orelse std.math.maxInt(u32));
    try o.u32_(heap.collection.bootstrap_end);
    // Allocation since the last collection, carried across processes (a
    // resumed run's save collects once enough has accumulated).
    var allocated = heap.collection.alloc_since_gc.load(.monotonic);
    for (heap.worker_locals) |*local| allocated += local.gc_alloc_pending;
    try o.u64_(allocated);
}

/// The incremental tables, as dense arrays over the live id range (a load
/// copies them in place): footprints, names and signatures per slot; the
/// retained targets of the thunks that have one; every thunk's edges,
/// flattened, with per-slot lengths; and the pre-built memo/string indices and
/// reverse dependency graph so resumed revisions skip rebuilding them.
fn writeIncremental(o: Out, engine: *Engine) !void {
    const heap = &engine.heap;
    const inc = heap.incremental.?;
    const imports = &engine.sources.imports;
    const inputs = engine.incremental_inputs.?;
    const a = heap.allocator;
    var free = try heap.freeObjectBits(a);
    defer free.deinit(a);
    const n = liveEnd(&free, heap.objects.count(), heap.collection.bootstrap_end);
    const objects = if (n > 0) @as([*]const Object, @ptrCast(heap.objects.get(0)))[0..n] else &[_]Object{};

    // Free slots carry nothing (a recycled slot must not answer to its
    // previous occupant's name).
    const fps = try a.alloc(u64, n);
    defer a.free(fps);
    const names = try a.alloc(u64, n);
    defer a.free(names);
    const sigs = try a.alloc(u64, n);
    defer a.free(sigs);
    const lens = try a.alloc(u32, n);
    defer a.free(lens);
    var live_thunks = try std.DynamicBitSetUnmanaged.initEmpty(a, n);
    defer live_thunks.deinit(a);
    var retained: std.ArrayListUnmanaged(u32) = .empty;
    defer retained.deinit(a);
    var total_edges: u64 = 0;
    for (objects, 0..) |*object, i| {
        const live = !free.isSet(i);
        const thunk = live and object.* == .thunk;
        if (thunk) live_thunks.set(i);
        fps[i] = if (thunk) inc.footprints[i] else 0;
        names[i] = if (live) inc.names[i] else 0;
        sigs[i] = if (live) inc.sigs[i] else 0;
        lens[i] = if (thunk) inc.edge_refs[i].len else 0;
        total_edges += lens[i];
        if (thunk and inc.saved[i].valid) try retained.append(a, @intCast(i));
    }
    // In live runs, like the object store: an id space can be mostly free.
    try o.u32_(n);
    try writeRuns(o, u64, void, fps, null, &free, 0);
    try writeRuns(o, u64, void, names, null, &free, 0);
    try writeRuns(o, u64, void, sigs, null, &free, 0);
    try writeRuns(o, u32, void, inc.levels[0..n], null, &free, 0);

    try o.u64_(retained.items.len);
    try o.raw(u32, retained.items);
    for (retained.items) |id| {
        inc.saved[id].checkKind(heap.objects.get(id).thunk.targetKind());
        try o.pod(inc.saved[id].target);
    }

    // Dependency edges, re-encoded for the reloaded heap: every live
    // dependency gets generation 0 (generations restart at load), and an edge
    // to a dependency already collected becomes `dead_edge` (always red).
    try writeRuns(o, u32, void, lens, null, &free, 0);
    try o.u64_(total_edges);
    var buf: std.ArrayListUnmanaged(u64) = .empty;
    defer buf.deinit(a);
    for (0..n) |i| {
        if (lens[i] == 0) continue;
        buf.clearRetainingCapacity();
        for (inc.edgesOf(@intCast(i))) |edge| try buf.append(a, reencodeEdge(heap, inc, &free, edge));
        try o.raw(u64, buf.items);
    }

    // Pre-built memo and string indices over live `[0, n)` objects (free slots
    // are already zeroed in `names`/`sigs`). Built locally so `.sync` saves do
    // not disturb a live engine's tables.
    var indexes = try runtime.incremental.buildIndexes(names, sigs, null);
    defer {
        indexes.memo.deinit();
        indexes.strings.deinit();
    }
    try o.u64_(indexes.memo.slots.len);
    try o.u64_(indexes.memo.count);
    try o.raw(std.atomic.Value(u64), indexes.memo.slots);
    try o.u64_(indexes.strings.slots.len);
    try o.u64_(indexes.strings.count);
    try o.raw(std.atomic.Value(u64), indexes.strings.slots);

    // Pre-built reverse dependency graph for the reloaded heap (all gen=0,
    // matching `reencodeEdge` and `writeImports`' resolved filter).
    const entry_edges = try a.alloc([]const runtime.incremental.Edge, imports.by_index.items.len);
    defer a.free(entry_edges);
    for (imports.by_index.items, entry_edges) |entry, *edges_out| {
        const uncommitted_effects = entry.effect_group != 0 and !entry.demanded;
        const resolved = entry.future.stateField(.monotonic) == .resolved and !uncommitted_effects;
        edges_out.* = if (resolved) entry.edges else &.{};
    }
    var save_rev = try runtime.incremental.Reverse.build(a, inc, n, entry_edges, @intCast(inputs.count()), false, &live_thunks);
    defer save_rev.deinit(a);
    try o.u32_(save_rev.thunks);
    try o.u32_(save_rev.entries);
    try o.u32_(save_rev.inputs);
    try o.u64_(save_rev.offsets.len);
    try o.raw(u32, save_rev.offsets);
    try o.u64_(save_rev.sources.len);
    try o.raw(u32, save_rev.sources);
}

fn writeEdges(o: Out, heap: *ObjectHeap, inc: *runtime.incremental.Tables, free: *const std.DynamicBitSetUnmanaged, edges: []const u64) !void {
    try o.u32_(@intCast(edges.len));
    for (edges) |edge| try o.u64_(reencodeEdge(heap, inc, free, edge));
}

fn readEdges(in: *In, allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u64)) !void {
    const len = try in.u32_();
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(allocator, len);
    var i: u32 = 0;
    while (i < len) : (i += 1) out.appendAssumeCapacity(try in.u64_());
}

fn reencodeEdge(heap: *ObjectHeap, inc: *runtime.incremental.Tables, free: *const std.DynamicBitSetUnmanaged, edge: u64) u64 {
    return switch (runtime.incremental.decodeEdge(edge)) {
        .thunk => |dep| if (dep.id < heap.objects.count() and !free.isSet(dep.id) and
            (inc.gens[dep.id] & ((1 << 30) - 1)) == dep.gen and heap.objects.get(dep.id).* == .thunk)
            runtime.incremental.thunkEdge(dep.id, 0)
        else
            dead_edge,
        else => edge,
    };
}

/// An edge no reloaded node matches: verification treats it as changed.
const dead_edge = runtime.incremental.thunkEdge(std.math.maxInt(u32), 0);

fn writeImports(o: Out, heap: *ObjectHeap, registry: *imports_mod.Registry) !void {
    var free = try heap.freeObjectBits(heap.allocator);
    defer free.deinit(heap.allocator);
    const inc = heap.incremental.?;
    // In index order: dependency edges name entries by index.
    try o.u32_(@intCast(registry.by_index.items.len));
    for (registry.by_index.items) |entry| {
        try o.bytes(entry.path);
        const uncommitted_effects = entry.effect_group != 0 and !entry.demanded;
        const resolved = entry.future.stateField(.monotonic) == .resolved and !uncommitted_effects;
        try o.u8_(@intFromBool(resolved));
        if (!resolved) continue;
        try o.u8_(@intFromBool(entry.demanded));
        try o.u64_(entry.result.bits);
        try o.u64_(entry.footprint);
        try o.u32_(inc.entryLevel(entry.index));
        try writeEdges(o, heap, inc, &free, entry.edges);
    }
}

fn writeInputs(o: Out, inputs: *incremental_mod.Inputs) !void {
    try o.u32_(@intCast(inputs.list.items.len));
    for (inputs.list.items) |input| {
        try o.bytes(input.path);
        try o.u8_(input.observed);
        try o.raw(u64, &input.fingerprints);
    }
}

fn writeDerivations(o: Out, registry: *store_domain.derivation.Registry) !void {
    registry.mu.lock();
    defer registry.mu.unlock();
    try o.u32_(registry.records.count());
    var it = registry.records.iterator();
    while (it.next()) |kv| {
        try o.bytes(kv.key_ptr.*);
        const record = kv.value_ptr.*;
        switch (record.hash_modulo) {
            .drv => |hash| {
                try o.u8_(0);
                try o.bytes(hash);
            },
            .outputs => |outputs| {
                try o.u8_(1);
                try o.u32_(@intCast(outputs.len));
                for (outputs) |out| {
                    try o.bytes(out.output);
                    try o.bytes(out.hash);
                }
            },
        }
        try o.u32_(@intCast(record.outputs.len));
        for (record.outputs) |name| try o.bytes(name);
    }
}

// --- load -------------------------------------------------------------------

pub const LoadResult = enum { loaded, absent, mismatch };

/// Replace a freshly initialized, never-evaluated incremental `engine`'s
/// state with the image at `path`. `.mismatch` leaves the engine unusable
/// for anything but `deinit` only if a partial load already touched it, so
/// callers rebuild the engine in that case (see `fix eval --incremental`).
pub fn load(engine: *Engine, io: std.Io, path: []const u8, key_text: []const u8) !LoadResult {
    const prof = profEnabled();
    const t0 = if (prof) nowNs() else 0;
    // A detached save of this image may still be writing it: wait for it
    // before opening (it renames the finished image into place).
    if (lockImage(path, .shared)) |lock| {
        _ = c.close(lock);
    } else |_| {}
    const t_lock = if (prof) nowNs() else 0;
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return err,
    };
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size < 16) return .mismatch;
    // Read it whole into anonymous memory backed by huge pages where the
    // kernel allows: every byte is read (checksum, then copy) anyway, and
    // populating a file mapping costs a fault per 4 KB page (far slower
    // than the read itself on a large image).
    const mapped = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    defer std.posix.munmap(mapped);
    try readWhole(file.handle, mapped);
    const t_read = if (prof) nowNs() else 0;
    const body = mapped[0 .. size - 8];
    if (std.mem.readInt(u64, mapped[size - 8 ..][0..8], .little) != checksum(body)) return .mismatch;
    const t_ck = if (prof) nowNs() else 0;
    if (prof) std.debug.print("inc-prof load: size={d:.2}MB lock={d:.1}ms readWhole={d:.1}ms checksum={d:.1}ms\n", .{
        @as(f64, @floatFromInt(size)) / (1024.0 * 1024.0),
        ms(t_lock - t0),
        ms(t_read - t_lock),
        ms(t_ck - t_read),
    });
    var in: In = .{ .data = body };

    if (!std.mem.eql(u8, try in.take(4), magic)) return .mismatch;
    if (try in.u32_() != format_version) return .mismatch;
    if (!std.mem.eql(u8, try in.bytes(), key_text)) return .mismatch;

    readAll(engine, &in) catch |err| switch (err) {
        error.ImageMismatch, error.ImageCorrupt => return .mismatch,
        else => return err,
    };
    if (!std.mem.eql(u8, try in.take(4), "END!")) return .mismatch;
    return .loaded;
}

/// Run the copies `rawIntoLater` deferred, split into slices across
/// threads (the copy, and the faults on the fresh destination pages, are
/// most of a load).
fn runCopies(copies: []const In.Copy) void {
    var total: usize = 0;
    for (copies) |cp| total += cp.len;
    if (total == 0) return;
    const threads_max = 16;
    const n: usize = @min(threads_max, @max(1, total >> 24));
    const share = (total + n - 1) / n;
    const Worker = struct {
        /// Copy bytes `[lo, hi)` of the concatenation of `list`.
        fn run(list: []const In.Copy, lo: usize, hi: usize) void {
            var base: usize = 0;
            for (list) |cp| {
                defer base += cp.len;
                const a = @max(lo, base);
                const b = @min(hi, base + cp.len);
                if (a >= b) continue;
                @memcpy(cp.dst[a - base .. b - base], cp.src[a - base .. b - base]);
            }
        }
    };
    var threads: [threads_max]?std.Thread = @splat(null);
    for (1..n) |i| {
        const lo = i * share;
        const hi = @min(total, lo + share);
        if (lo >= hi) break;
        threads[i] = std.Thread.spawn(.{}, Worker.run, .{ copies, lo, hi }) catch blk: {
            Worker.run(copies, lo, hi);
            break :blk null;
        };
    }
    Worker.run(copies, 0, @min(total, share));
    for (threads[1..n]) |t| if (t) |th| th.join();
}

/// `pread` all of `buf` from `fd`, in parallel slices (the copy out of the
/// page cache is the cost; one thread leaves most of it on the table).
fn readWhole(fd: std.posix.fd_t, buf: []u8) !void {
    const Slice = struct {
        fn run(f: std.posix.fd_t, part: []u8, offset: u64, failed: *std.atomic.Value(bool)) void {
            var done: usize = 0;
            while (done < part.len) {
                const r = c.pread(f, part[done..].ptr, part.len - done, @intCast(offset + done));
                if (r <= 0) {
                    failed.store(true, .monotonic);
                    return;
                }
                done += @intCast(r);
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    const threads_max = 16;
    const n: usize = @min(threads_max, @max(1, buf.len >> 26)); // ~64 MB per thread at least
    const per = std.mem.alignForward(usize, (buf.len + n - 1) / n, 1 << 21);
    var threads: [threads_max]?std.Thread = @splat(null);
    var i: usize = 1;
    while (i < n) : (i += 1) {
        const lo = @min(buf.len, i * per);
        const hi = @min(buf.len, lo + per);
        if (lo == hi) break;
        threads[i] = std.Thread.spawn(.{}, Slice.run, .{ fd, buf[lo..hi], @as(u64, lo), &failed }) catch blk: {
            Slice.run(fd, buf[lo..hi], lo, &failed);
            break :blk null;
        };
    }
    Slice.run(fd, buf[0..@min(buf.len, per)], 0, &failed);
    for (threads[1..n]) |t| if (t) |th| th.join();
    if (failed.load(.monotonic)) return error.ImageReadFailed;
}

fn readAll(engine: *Engine, in: *In) !void {
    const prof = profEnabled();
    var t_prev = if (prof) nowNs() else 0;
    var at_prev = in.at;
    const mark = struct {
        fn log(enabled: bool, name: []const u8, cur_at: usize, prev_at: *usize, prev_t: *u64) void {
            if (!enabled) return;
            const t = nowNs();
            std.debug.print("inc-prof load.{s}: {d:.1} ms ({d:.2} MB)\n", .{ name, ms(t - prev_t.*), @as(f64, @floatFromInt(cur_at - prev_at.*)) / (1024.0 * 1024.0) });
            prev_at.* = cur_at;
            prev_t.* = t;
        }
    }.log;
    try readIntern(in, engine.allocator, &engine.intern);
    mark(prof, "intern", in.at, &at_prev, &t_prev);
    try readNames(in, &engine.registry);
    mark(prof, "names", in.at, &at_prev, &t_prev);
    try readDeferred(engine, in);
    mark(prof, "deferred", in.at, &at_prev, &t_prev);
    try readChunks(engine, in, &engine.registry);
    mark(prof, "chunks", in.at, &at_prev, &t_prev);
    var copies: std.ArrayListUnmanaged(In.Copy) = .empty;
    defer copies.deinit(engine.allocator);
    in.copies = &copies;
    in.allocator = engine.allocator;
    try readHeap(in, &engine.heap);
    mark(prof, "heap_meta", in.at, &at_prev, &t_prev);
    const builtins_bits = try in.u64_();
    if (builtins_bits == 0) return error.ImageCorrupt;
    engine.image_builtins = .{ .bits = builtins_bits };
    var loaded: LoadedIncremental = .{};
    try readIncremental(in, &engine.heap, &loaded);
    mark(prof, "inc_meta", in.at, &at_prev, &t_prev);
    in.copies = null;
    var copy_bytes: usize = 0;
    for (copies.items) |cp| copy_bytes += cp.len;
    runCopies(copies.items);
    if (prof) {
        const t = nowNs();
        std.debug.print("inc-prof load.runCopies: {d:.1} ms ({d:.2} MB, {d} spans)\n", .{ ms(t - t_prev), @as(f64, @floatFromInt(copy_bytes)) / (1024.0 * 1024.0), copies.items.len });
        t_prev = t;
    }
    try finishIncremental(&engine.heap, &loaded);
    mark(prof, "finishInc", in.at, &at_prev, &t_prev);
    try readImports(in, engine);
    mark(prof, "imports", in.at, &at_prev, &t_prev);
    try readInputs(in, engine.incremental_inputs.?);
    mark(prof, "inputs", in.at, &at_prev, &t_prev);
    const rev = &engine.heap.incremental.?.base_reverse;
    if (engine.sources.imports.by_index.items.len != rev.entries or engine.incremental_inputs.?.count() != rev.inputs)
        return error.ImageCorrupt;
    try readDerivations(in, &engine.store.realization.registry);
    mark(prof, "derivations", in.at, &at_prev, &t_prev);
    engine.image_bootstrap_end = engine.heap.collection.bootstrap_end;
}

fn readIntern(in: *In, allocator: std.mem.Allocator, intern: *runtime.intern.InternTable) !void {
    const n = try in.u32_();
    const strings = try allocator.alloc(?[]const u8, n);
    defer allocator.free(strings);
    for (strings) |*slot| slot.* = if (try in.u8_() != 0) try in.bytes() else null;
    // Strings this engine interned while initializing may already be held by
    // id; the image must agree on every one of them.
    var filled = try intern.filledIds(allocator);
    defer filled.deinit(allocator);
    var id: u32 = 0;
    const existing = intern.count();
    while (id < existing) : (id += 1) {
        if (!filled.isSet(id)) continue;
        const text = if (id < n) strings[id] else null;
        if (text == null or !std.mem.eql(u8, text.?, intern.get(id))) return error.ImageMismatch;
    }
    intern.restoreExact(strings) catch |err| switch (err) {
        error.InvalidInternImage => return error.ImageCorrupt,
        else => |e| return e,
    };
}

fn readNames(in: *In, registry: *bytecode.chunk.ChunkRegistry) !void {
    const n = try in.u32_();
    var id: u32 = 1;
    while (id < n) : (id += 1) {
        const parent = try in.u32_();
        const segment = try in.u32_();
        const synthetic = try in.u8_() != 0;
        if (try registry.childName(parent, segment, synthetic) != id) return error.ImageMismatch;
    }
}

fn readDeferred(engine: *Engine, in: *In) !void {
    const table = &engine.compilation.deferred_table;
    const n = try in.u32_();
    if (table.entries.count() != 0) return error.ImageMismatch;
    const source_count = try in.u32_();
    const sources = try engine.allocator.alloc([]const u8, source_count);
    defer engine.allocator.free(sources);
    for (sources) |*text| {
        const owned = try engine.allocator.dupe(u8, try in.bytes());
        try engine.image_sources.append(engine.allocator, owned);
        text.* = owned;
    }
    var arena = ast_mod.AstArena.init(engine.allocator);
    var retained = false;
    defer if (!retained) arena.deinit();
    var scratch = std.heap.ArenaAllocator.init(engine.allocator);
    defer scratch.deinit();

    var id: u32 = 0;
    while (id < n) : (id += 1) {
        const compiled = try in.u32_();
        const name_id = try in.u32_();
        const with_count = try in.u16_();
        const scope_len = try in.u32_();
        const caps = try scratch.allocator().alloc(Capture, scope_len);
        for (caps) |*cap| {
            cap.* = .{
                .name = try in.bytes(),
                .name_id = try in.u32_(),
                .kind = @enumFromInt(try in.u8_()),
                .index = @intCast(try in.u32_()),
            };
        }
        const base_path = if (try in.u8_() != 0) try in.bytes() else null;
        const source_path = if (try in.u8_() != 0) try in.bytes() else null;
        const file_biased = try in.u32_();
        var source: []const u8 = "";
        var offset: u32 = 0;
        var len: u32 = 0;
        if (compiled == 0) {
            const source_index = try in.u32_();
            if (source_index >= sources.len) return error.ImageCorrupt;
            source = sources[source_index];
            offset = try in.u32_();
            len = try in.u32_();
        }
        const node = try arena.createNode(.elided, .{ .atom = .{ .offset = offset, .len = len } });
        var entry: deferred_table.Entry = .{
            .node = node,
            .scope = try table.adoptScope(caps),
            .with_count = with_count,
            .source = source,
            .base_path = try table.internPath(base_path),
            .source_path = try table.internPath(source_path),
            .source_file_id = if (file_biased == 0) null else file_biased - 1,
            .policy = engine.policy,
            .name_id = name_id,
        };
        entry.compiled.store(compiled, .release);
        if (try table.register(entry) != id) return error.ImageMismatch;
    }
    engine.retainDeferredArenaPublic(arena);
    retained = true;
}

fn readChunks(engine: *Engine, in: *In, registry: *bytecode.chunk.ChunkRegistry) !void {
    const n = try in.u32_();
    const startup = registry.count();
    if (n < startup) return error.ImageMismatch;
    const a = engine.allocator;
    var id: types.ChunkId = 0;
    while (id < n) : (id += 1) {
        const name = try in.u32_();
        var chunk: Chunk = .{
            .code = try in.sliceOwned(a, u8),
            .constants = try in.sliceOwned(a, Value),
            .local_count = undefined,
        };
        var owned = true;
        errdefer if (owned) chunk.deinit(a);
        chunk.local_count = try in.u16_();
        chunk.arity = try in.u16_();
        chunk.strict_params = try in.u8_();
        chunk.scheduling = try in.pod(bytecode.chunk.SchedulingHints);
        chunk.function_args = try in.sliceOwned(a, heap_mod.AttrEntry);
        chunk.function_arg_pos = try in.sliceOwned(a, heap_mod.AttrPosEntry);
        chunk.attr_pos = try in.sliceOwned(a, heap_mod.AttrPosEntry);
        chunk.attr_names = try in.sliceOwned(a, types.InternId);
        chunk.capture_bytes = try in.sliceOwned(a, u8);
        chunk.source_map = try in.sliceOwned(a, Chunk.SourceMapEntry);
        chunk.body_span = try in.pod(?Chunk.SourceSpan);
        chunk.lambda_pattern = try in.pod(bytecode.chunk.LambdaPattern);
        if (id < startup) {
            // Startup chunks (the well-known apply stubs) already exist; the
            // image must agree with this binary's.
            const existing = registry.get(id) orelse return error.ImageMismatch;
            if (!bytecode.chunk.ChunkRegistry.structurallyEqual(existing, &chunk)) return error.ImageMismatch;
            chunk.deinit(a);
            owned = false;
            continue;
        }
        owned = false;
        if (try registry.registerNamed(chunk, name) != id) return error.ImageMismatch;
    }
    registry.deferDedupIndex(startup, n);
}

fn readStableStore(in: *In, allocator: std.mem.Allocator, comptime Store: type, store: *Store) !void {
    const n = try in.u32_();
    if (store.count() != 0) return error.ImageMismatch;
    var start: u32 = 0;
    var segment: u32 = 0;
    while (start < n) : (segment += 1) {
        const cap = Store.globalIdOf(segment + 1, 0) - Store.globalIdOf(segment, 0);
        const len = @min(cap, n - start);
        const range = try store.reserve(allocator, len);
        if (range.segment != segment or range.offset != 0) return error.ImageMismatch;
        if (try in.u8_() != 0) try readRuns(in, Store.Elem, Store.Paired, store.sliceMut(range), if (comptime Store.has_second) store.sliceSecondMut(range) else null);
        start += len;
    }
}

fn readHeap(in: *In, heap: *ObjectHeap) !void {
    const prof = profEnabled();
    const at0 = in.at;
    const n = try in.u32_();
    if (heap.objects.count() != 0) return error.ImageMismatch;
    if (n > 0) {
        const range = try heap.objects.reserve(heap.allocator, n);
        if (range.offset != 0) return error.ImageMismatch;
        try readRuns(in, Object, void, @as([*]Object, @ptrCast(heap.objects.getMut(0)))[0..n], null);
    }
    const at_obj = in.at;
    if (prof) std.debug.print("inc-prof   heap.objects: {d:.2} MB (slots={d})\n", .{ @as(f64, @floatFromInt(at_obj - at0)) / (1024.0 * 1024.0), n });
    inline for (heap_mod.range_stores) |row| {
        const at_s = in.at;
        try readStableStore(in, heap.allocator, row.Store, &@field(heap, row.store));
        if (prof) std.debug.print("inc-prof   heap.{s}: {d:.2} MB (slots={d})\n", .{ row.name, @as(f64, @floatFromInt(in.at - at_s)) / (1024.0 * 1024.0), @field(heap, row.store).count() });
    }
    const at_free = in.at;

    const free_objects: usize = @intCast(try in.u64_());
    try heap.gc_shared_free_objects.ensureTotalCapacity(heap.allocator, free_objects);
    heap.gc_shared_free_objects.items.len = free_objects;
    try in.rawInto(types.ObjectId, heap.gc_shared_free_objects.items);
    for (heap.gc_shared_free_objects.items) |id| if (id >= n) return error.ImageCorrupt;
    heap.gc_shared_free_count.store(free_objects, .release);
    inline for (heap_mod.range_stores, 0..) |row, i| {
        const ranges = try in.u64_();
        var k: u64 = 0;
        while (k < ranges) : (k += 1) {
            const segment = try in.u32_();
            const offset = try in.u32_();
            const len = try in.u32_();
            @field(heap, row.shared).push(heap.allocator, segment, offset, len);
        }
        heap.gc_shared_free_range_max[i].store(@field(heap, row.shared).maxLen(), .release);
    }
    if (prof) std.debug.print("inc-prof   heap.freelists: {d:.2} MB (free_objects={d})\n", .{ @as(f64, @floatFromInt(in.at - at_free)) / (1024.0 * 1024.0), free_objects });
    const empty_list = try in.u32_();
    const empty_attrs = try in.u32_();
    heap.empty_list_id = if (empty_list == std.math.maxInt(u32)) null else empty_list;
    heap.empty_attrs_id = if (empty_attrs == std.math.maxInt(u32)) null else empty_attrs;
    heap.collection.bootstrap_end = try in.u32_();
    heap.collection.alloc_since_gc.store(try in.u64_(), .monotonic);
}

/// The incremental tables' dense arrays are copied in with the heap's
/// (`runCopies`); what depends on loaded objects waits for `finishIncremental`.
const LoadedIncremental = struct {
    n: u32 = 0,
    retained_ids: []const u8 = &.{},
    retained_targets: []const u8 = &.{},
    lens: []u32 = &.{},
    edges_base: u32 = 0,
    total: usize = 0,
};

fn readIncremental(in: *In, heap: *ObjectHeap, out: *LoadedIncremental) !void {
    const prof = profEnabled();
    const inc = heap.incremental orelse return error.ImageMismatch;
    const count = heap.objects.count();
    const n = try in.u32_();
    if (n > count) return error.ImageCorrupt;
    out.n = n;
    const a0 = in.at;
    try readRuns(in, u64, void, inc.footprints[0..n], null);
    const a1 = in.at;
    try readRuns(in, u64, void, inc.names[0..n], null);
    const a2 = in.at;
    try readRuns(in, u64, void, inc.sigs[0..n], null);
    const a3 = in.at;
    try readRuns(in, u32, void, inc.levels[0..n], null);
    const a4 = in.at;

    const retained: usize = @intCast(try in.u64_());
    out.retained_ids = try in.take(retained * @sizeOf(u32));
    out.retained_targets = try in.take(retained * @sizeOf(thunk_mod.ThunkTarget));
    const a5 = in.at;

    // Zeroed: free gaps are skipped (they have no edges).
    const lens = try heap.allocator.alloc(u32, n);
    @memset(lens, 0);
    out.lens = lens;
    try readRuns(in, u32, void, lens, null);
    const a6 = in.at;
    const total: usize = @intCast(try in.u64_());
    out.total = total;
    if (prof) {
        std.debug.print("inc-prof   inc: fp={d:.1}MB names={d:.1}MB sigs={d:.1}MB lvls={d:.1}MB retained={d:.1}MB({d}) lens={d:.1}MB edges={d:.1}MB({d})\n", .{
            @as(f64, @floatFromInt(a1 - a0)) / 1048576.0,
            @as(f64, @floatFromInt(a2 - a1)) / 1048576.0,
            @as(f64, @floatFromInt(a3 - a2)) / 1048576.0,
            @as(f64, @floatFromInt(a4 - a3)) / 1048576.0,
            @as(f64, @floatFromInt(a5 - a4)) / 1048576.0,
            retained,
            @as(f64, @floatFromInt(a6 - a5)) / 1048576.0,
            @as(f64, @floatFromInt(total * 8)) / 1048576.0,
            total,
        });
    }
    if (total != 0) {
        // One reservation for all of them; each thunk's run is a slice of it.
        const range = try inc.edges.reserve(heap.allocator, @intCast(total));
        if (range.len != total) return error.ImageCorrupt;
        try in.rawIntoLater(u64, inc.edges.sliceMut(range));
        out.edges_base = runtime.incremental.EdgeStore.globalIdOf(range.segment, range.offset);
    }

    const memo_len: usize = @intCast(try in.u64_());
    const memo_count: usize = @intCast(try in.u64_());
    if (memo_len != 0) {
        if (memo_len < 64 or (memo_len & (memo_len - 1)) != 0) return error.ImageCorrupt;
        inc.memo = try runtime.incremental.Index.initExact(memo_len, memo_count);
        try in.rawIntoLater(std.atomic.Value(u64), inc.memo.slots);
    }
    const strings_len: usize = @intCast(try in.u64_());
    const strings_count: usize = @intCast(try in.u64_());
    if (strings_len != 0) {
        if (strings_len < 64 or (strings_len & (strings_len - 1)) != 0) return error.ImageCorrupt;
        inc.strings = try runtime.incremental.Index.initExact(strings_len, strings_count);
        try in.rawIntoLater(std.atomic.Value(u64), inc.strings.slots);
    }

    const rev_thunks = try in.u32_();
    const rev_entries = try in.u32_();
    const rev_inputs = try in.u32_();
    const rev_offsets_len: usize = @intCast(try in.u64_());
    const expected_offsets = @as(usize, rev_thunks) + rev_entries + rev_inputs + 1;
    if (rev_thunks != n or rev_offsets_len != expected_offsets) return error.ImageCorrupt;
    const offsets = try heap.allocator.alloc(u32, rev_offsets_len);
    errdefer heap.allocator.free(offsets);
    try in.rawIntoLater(u32, offsets);
    const rev_sources_len: usize = @intCast(try in.u64_());
    const sources = try heap.allocator.alloc(u32, rev_sources_len);
    errdefer heap.allocator.free(sources);
    try in.rawIntoLater(u32, sources);
    inc.base_reverse = .{
        .thunks = rev_thunks,
        .entries = rev_entries,
        .inputs = rev_inputs,
        .offsets = offsets,
        .sources = sources,
        .source_gens = &.{},
    };
}

fn finishIncremental(heap: *ObjectHeap, loaded: *LoadedIncremental) !void {
    const inc = heap.incremental.?;
    defer heap.allocator.free(loaded.lens);
    const retained: u32 = @intCast(loaded.retained_ids.len / @sizeOf(u32));
    const Place = struct {
        heap: *ObjectHeap,
        loaded: *const LoadedIncremental,
        corrupt: std.atomic.Value(bool) = .init(false),
        fn run(ctx: *@This(), lo: u32, hi: u32) void {
            const tables = ctx.heap.incremental.?;
            var k = lo;
            while (k < hi) : (k += 1) {
                const id = std.mem.readInt(u32, ctx.loaded.retained_ids[k * 4 ..][0..4], .little);
                if (id >= ctx.loaded.n or ctx.heap.objects.get(id).* != .thunk) {
                    ctx.corrupt.store(true, .monotonic);
                    return;
                }
                var target: thunk_mod.ThunkTarget = undefined;
                @memcpy(std.mem.asBytes(&target), ctx.loaded.retained_targets[@as(usize, k) * @sizeOf(thunk_mod.ThunkTarget) ..][0..@sizeOf(thunk_mod.ThunkTarget)]);
                tables.saved[id] = .{ .target = target, .valid = true };
                tables.saved[id].checkKind(ctx.heap.objects.get(id).thunk.targetKind());
            }
        }
    };
    var place: Place = .{ .heap = heap, .loaded = loaded };
    runtime.incremental.parallelRanges(retained, &place, Place.run);
    if (place.corrupt.load(.monotonic)) return error.ImageCorrupt;
    if (loaded.total != 0) {
        var at: u32 = 0;
        for (loaded.lens, 0..) |len, i| {
            if (len == 0) continue;
            if (at + len > loaded.total) return error.ImageCorrupt;
            inc.edge_refs[i] = .{ .start = loaded.edges_base + at, .len = len };
            at += len;
        }
    }
    const rev = &inc.base_reverse;
    if (rev.offsets.len == 0 or rev.offsets[rev.offsets.len - 1] != rev.sources.len) return error.ImageCorrupt;
    const gc_epoch = heap.collection.report.collections.load(.monotonic);
    inc.memo_built = true;
    inc.memo_gc_epoch = gc_epoch;
    inc.memo_count = loaded.n;
    inc.base_reverse_valid = true;
    inc.base_reverse_gc_epoch = gc_epoch;
    inc.base_reverse_thunks = rev.thunks;
}

fn readImports(in: *In, engine: *Engine) !void {
    const n = try in.u32_();
    var scratch: std.ArrayListUnmanaged(u64) = .empty;
    defer scratch.deinit(engine.allocator);
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        const path = try in.bytes();
        const entry = try engine.sources.imports.lookupOrCreate(engine.allocator, path, false);
        if (entry.index != k) return error.ImageMismatch;
        if (try in.u8_() == 0) continue;
        entry.demanded = try in.u8_() != 0;
        entry.result = .{ .bits = try in.u64_() };
        entry.footprint = try in.u64_();
        try engine.heap.incremental.?.setEntryLevel(engine.allocator, entry.index, try in.u32_());
        try readEdges(in, engine.allocator, &scratch);
        entry.edges = try engine.allocator.dupe(u64, scratch.items);
        entry.future = future_mod.Future.initResolved();
    }
}

fn readInputs(in: *In, inputs: *incremental_mod.Inputs) !void {
    const n = try in.u32_();
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        const path = try in.bytes();
        const observed = try in.u8_();
        var fingerprints: [7]u64 = undefined;
        try in.rawInto(u64, &fingerprints);
        try inputs.restore(path, observed, fingerprints);
    }
}

fn readDerivations(in: *In, registry: *store_domain.derivation.Registry) !void {
    var scratch = std.heap.ArenaAllocator.init(registry.allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const n = try in.u32_();
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        const drv_path = try in.bytes();
        const view: store_domain.derivation.HashModuloView = switch (try in.u8_()) {
            0 => .{ .drv = try in.bytes() },
            1 => blk: {
                const outputs = try sa.alloc(store_domain.derivation.OutputHash, try in.u32_());
                for (outputs) |*out| out.* = .{ .output = try in.bytes(), .hash = try in.bytes() };
                break :blk .{ .outputs = outputs };
            },
            else => return error.ImageCorrupt,
        };
        const names = try sa.alloc(store_domain.derivation.DrvOutput, try in.u32_());
        for (names) |*name| name.* = .{ .name = try in.bytes() };
        try registry.record(drv_path, view, names);
    }
}
