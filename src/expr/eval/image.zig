//! Persistent zero-copy `MAP_PRIVATE` heap image for incremental evaluation
//! across processes (docs/incremental.md).
//!
//! Format v13 lays every bulk store out at 4 KB page-aligned file offsets with
//! sparse holes for empty/free pages (free object slots zeroed to inert tag 0),
//! followed by a checksummed metadata directory and a matching 64-bit
//! header/footer cookie. Resumed no-GC saves preserve the base image inode and
//! atomically write a compact `<image>.delta` overlay (`eval/image_delta.zig`)
//! so warm working-set pages stay resident in the OS page cache across edits.
//! On load:
//!   - `load()` maps the image file once with `MAP_PRIVATE` (retained on
//!     `Engine.image_mapping` and unmapped LAST in `lifecycle.zig`), verifies
//!     the header, footer cookie, exact file size, and metadata checksum
//!     without touching the bulk pages.
//!   - Object slots, `values`, `attrs` (both planes), `attr_positions`,
//!     `bytes`, `inc.{footprints, names, sigs, levels, saved, edge_refs, edges}`,
//!     `intern.{entries, data}`, and `name_tree.nodes` overlay `MAP_PRIVATE`
//!     mappings directly from the file descriptor.
//!   - `inc.{memo, strings, base_reverse}`, `intern.base_lookup`,
//!     `registry.{image_records, image_blob, image_dedup, image_heap_const_chunks}`,
//!     `deferred_table.image_data`, and the heap free lists borrow slices
//!     directly inside `Engine.image_mapping` and materialize lazily on demand.
//!
//! Loading is followed by an ordinary revision: inputs are re-checked against
//! the host and whatever read a changed one is verified/recomputed, so a stale
//! image can never produce a stale answer.

const std = @import("std");
const base_mod = @import("base");
const builtin = @import("builtin");
const runtime = @import("runtime");
const store_domain = @import("store");
const Engine = @import("../evaluator.zig").Engine;
const bytecode = @import("../bytecode.zig");
const deferred_table = @import("../compiler.zig").deferred_table;
const deferred_compile = @import("../compiler.zig").deferred;
const key_mod = @import("../bytecode/chunk/cache/key.zig");
const imports_mod = @import("imports.zig");
const incremental_mod = @import("incremental.zig");
const image_delta = @import("image_delta.zig");

const heap_mod = runtime.heap;
const shapes_mod = runtime.shapes;
const ObjectHeap = heap_mod.ObjectHeap;
const Object = heap_mod.Object;
const Value = runtime.value.Value;
const thunk_mod = runtime.thunk;
const future_mod = runtime.future;
const types = runtime.types;
const Chunk = bytecode.Chunk;
const ChunkRegistry = bytecode.chunk.ChunkRegistry;
const InternTable = runtime.intern.InternTable;
const NameTree = bytecode.NameTree;
const inc_rt = runtime.incremental;

const page_size: usize = std.heap.page_size_min;
const magic: [4]u8 = "FIXI".*;
const footer_magic: [4]u8 = "END!".*;
pub const checksum_seed: u64 = 0x1a6e_c4ec;
const format_version: u32 = 18;

pub const BaseSegLayout = struct {
    present: bool = false,
    mapped: bool = false,
    len_slots: u32 = 0,
    p1_mapped_bytes: usize = 0,
    p2_mapped_bytes: usize = 0,
};

pub const BaseLayout = struct {
    cookie: u64 = 0,
    intern_entries_count: u32 = 0,
    names_count: u32 = 0,
    deferred_count: u32 = 0,
    chunks_count: u32 = 0,
    objects_count: u32 = 0,
    objects_mapped_bytes: usize = 0,
    range_counts: [heap_mod.range_stores.len]u32 = @splat(0),
    range_segs: [heap_mod.range_stores.len][32]BaseSegLayout = @splat(@splat(.{})),
    shape_entries_count: u32 = 0,
    shape_entries_segs: [32]BaseSegLayout = @splat(.{}),
    shape_names_count: u32 = 0,
    shape_names_segs: [32]BaseSegLayout = @splat(.{}),
    inc_count: u32 = 0,
    inc_mapped_bytes: [6]usize = @splat(0),
    edges_seg: u32 = 0,
    edges_len: u32 = 0,
    imports_count: u32 = 0,
    inputs_count: u32 = 0,
};

comptime {
    for (heap_mod.range_stores) |row| {
        std.debug.assert(row.Store.segment_count <= 32);
    }
}

pub fn profEnabled() bool {
    return @import("base").env.get("FIX_INC_PROFILE") != null;
}

pub fn nowNs() u64 {
    return @import("base").clock.monotonicNs();
}

pub fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

pub const Error = error{ ImageMismatch, ImageCorrupt, Unpersistable, UnpersistableSettledThunk, UnpersistableDeferredBody, UnpersistableName, UnpersistableChunk, ImageWriteFailed } || std.mem.Allocator.Error;

const FileHeader = extern struct {
    magic: [4]u8,
    version: u32,
    cookie: u64,
    file_size: u64,
    meta_offset: u64,
    meta_len: u64,
    meta_checksum: u64,
};

const FileFooter = extern struct {
    cookie: u64,
    magic: [4]u8,
};

comptime {
    std.debug.assert(@sizeOf(FileHeader) == 48);
    std.debug.assert(@sizeOf(FileFooter) == 16);
}

/// Read the 64-bit cookie from an existing base image header on disk without
/// mapping the file (used under the exclusive lock before writing a delta).
pub fn readHeaderCookie(path: []const u8) ?u64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&path_buf, "{s}", .{path}, 0) catch return null;
    const fd = sys.open(path_z.ptr, @bitCast(std.posix.O{ .ACCMODE = .RDONLY, .CLOEXEC = true }), @as(c_uint, 0));
    if (fd < 0) return null;
    defer _ = sys.close(fd);
    var hdr: FileHeader = undefined;
    const dst = std.mem.asBytes(&hdr);
    const r = sys.pread(fd, dst.ptr, dst.len, 0);
    if (r != dst.len) return null;
    if (!std.mem.eql(u8, &hdr.magic, &magic) or hdr.version != format_version) return null;
    return hdr.cookie;
}

// --- metadata directory encoding --------------------------------------------

pub const MetaOut = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,

    pub fn deinit(self: *MetaOut) void {
        self.buf.deinit(self.allocator);
    }
    pub fn put(self: *MetaOut, b: []const u8) !void {
        try self.buf.appendSlice(self.allocator, b);
    }
    pub fn u8_(self: *MetaOut, v: u8) !void {
        try self.buf.append(self.allocator, v);
    }
    pub fn int(self: *MetaOut, comptime T: type, v: T) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .little);
        try self.put(&tmp);
    }
    pub fn u32_(self: *MetaOut, v: u32) !void {
        try self.int(u32, v);
    }
    pub fn u64_(self: *MetaOut, v: u64) !void {
        try self.int(u64, v);
    }
    pub fn bytes(self: *MetaOut, b: []const u8) !void {
        try self.u64_(b.len);
        try self.put(b);
    }
    pub fn raw(self: *MetaOut, comptime T: type, items: []const T) !void {
        try self.put(std.mem.sliceAsBytes(items));
    }
    pub fn pod(self: *MetaOut, value: anytype) !void {
        try self.put(std.mem.asBytes(&value));
    }
};

pub const MetaIn = struct {
    data: []const u8,
    at: usize = 0,

    pub fn take(self: *MetaIn, n: usize) Error![]const u8 {
        if (n > self.data.len - self.at) return error.ImageCorrupt;
        const out = self.data[self.at..][0..n];
        self.at += n;
        return out;
    }
    pub fn u8_(self: *MetaIn) Error!u8 {
        return (try self.take(1))[0];
    }
    pub fn u32_(self: *MetaIn) Error!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }
    pub fn u64_(self: *MetaIn) Error!u64 {
        return std.mem.readInt(u64, (try self.take(8))[0..8], .little);
    }
    pub fn bytes(self: *MetaIn) Error![]const u8 {
        return self.take(@intCast(try self.u64_()));
    }
    pub fn rawInto(self: *MetaIn, comptime T: type, dst: []T) Error!void {
        @memcpy(std.mem.sliceAsBytes(dst), try self.take(dst.len * @sizeOf(T)));
    }
    pub fn pod(self: *MetaIn, comptime T: type) Error!T {
        var out: T = undefined;
        @memcpy(std.mem.asBytes(&out), try self.take(@sizeOf(T)));
        return out;
    }
};

/// Direct file writer for page-aligned bulk sections with sparse hole skipping.
const SectionWriter = struct {
    fd: c_int,
    pos: u64 = page_size,

    fn init(fd: c_int) !SectionWriter {
        if (sys.lseek(fd, @intCast(page_size), seek_set) < 0) return error.ImageWriteFailed;
        return .{ .fd = fd, .pos = page_size };
    }

    fn seekTo(self: *SectionWriter, target: u64) !void {
        if (target == self.pos) return;
        if (sys.lseek(self.fd, @intCast(target), seek_set) < 0) return error.ImageWriteFailed;
        self.pos = target;
    }

    fn alignPage(self: *SectionWriter) !void {
        const aligned = std.mem.alignForward(u64, self.pos, page_size);
        try self.seekTo(aligned);
    }

    fn writeAllRaw(self: *SectionWriter, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            const r = sys.write(self.fd, data[off..].ptr, data.len - off);
            if (r <= 0) return error.ImageWriteFailed;
            off += @intCast(r);
        }
        self.pos += data.len;
    }

    /// Write `data` starting at a page boundary and advance `pos` to the next
    /// page boundary (leaving the tail zeroed via file hole). Returns section offset.
    fn writeBytes(self: *SectionWriter, data: []const u8) !u64 {
        if (data.len == 0) return 0;
        try self.alignPage();
        const start = self.pos;
        try self.writeAllRaw(data);
        try self.alignPage();
        return start;
    }

    fn writeSlice(self: *SectionWriter, comptime T: type, items: []const T) !u64 {
        return self.writeBytes(std.mem.sliceAsBytes(items));
    }

    /// Write a slice at a page boundary, skipping all-zero 4 KB pages as sparse
    /// holes (zero disk blocks, zero page cache on load).
    fn writeSparseBytes(self: *SectionWriter, data: []const u8) !u64 {
        if (data.len == 0) return 0;
        try self.alignPage();
        const start = self.pos;
        var off: usize = 0;
        var run_start: usize = 0;
        var in_run = false;
        while (off < data.len) {
            const chunk_len = @min(page_size, data.len - off);
            const chunk = data[off..][0..chunk_len];
            if (isAllZero(chunk)) {
                if (in_run) {
                    try self.seekTo(start + run_start);
                    try self.writeAllRaw(data[run_start..off]);
                    in_run = false;
                }
            } else if (!in_run) {
                run_start = off;
                in_run = true;
            }
            off += chunk_len;
        }
        if (in_run) {
            try self.seekTo(start + run_start);
            try self.writeAllRaw(data[run_start..data.len]);
        }
        try self.seekTo(start + std.mem.alignForward(u64, data.len, page_size));
        return start;
    }

    fn writeSparseSlice(self: *SectionWriter, comptime T: type, items: []const T) !u64 {
        return self.writeSparseBytes(std.mem.sliceAsBytes(items));
    }

    /// Write a store slice whose dead slots are marked in `free`, skipping any
    /// 4 KB page whose overlapping slots are ALL free (or all zero). Live pages
    /// are written directly in contiguous runs with zero copy buffer.
    fn writeSparseFreeAware(
        self: *SectionWriter,
        comptime T: type,
        items: []const T,
        free: *const std.DynamicBitSetUnmanaged,
        first_id: u32,
    ) !u64 {
        if (items.len == 0) return 0;
        const data = std.mem.sliceAsBytes(items);
        try self.alignPage();
        const start = self.pos;
        var off: usize = 0;
        var run_start: usize = 0;
        var in_run = false;
        while (off < data.len) {
            const chunk_len = @min(page_size, data.len - off);
            const slot_lo = off / @sizeOf(T);
            const slot_hi = @min(items.len, (off + chunk_len + @sizeOf(T) - 1) / @sizeOf(T));
            var all_free = true;
            var s = slot_lo;
            while (s < slot_hi) : (s += 1) {
                if (!free.isSet(first_id + s)) {
                    all_free = false;
                    break;
                }
            }
            const skip = all_free or isAllZero(data[off..][0..chunk_len]);
            if (skip) {
                if (in_run) {
                    try self.seekTo(start + run_start);
                    try self.writeAllRaw(data[run_start..off]);
                    in_run = false;
                }
            } else if (!in_run) {
                run_start = off;
                in_run = true;
            }
            off += chunk_len;
        }
        if (in_run) {
            try self.seekTo(start + run_start);
            try self.writeAllRaw(data[run_start..data.len]);
        }
        try self.seekTo(start + std.mem.alignForward(u64, data.len, page_size));
        return start;
    }

    /// Write `objects` `[0, n)` while zeroing every free slot (so dead slots on
    /// mixed pages hold inert tag-0 `.list` bytes for delta normalization and
    /// better compression) and skipping all-free/all-zero pages as sparse holes.
    fn writeObjectsFreeZeroed(
        self: *SectionWriter,
        items: []const Object,
        free: *const std.DynamicBitSetUnmanaged,
    ) !u64 {
        if (items.len == 0) return 0;
        const data = std.mem.sliceAsBytes(items);
        try self.alignPage();
        const start = self.pos;
        var off: usize = 0;
        var run_start: usize = 0;
        var in_run = false;
        var page_buf: [page_size]u8 = undefined;
        while (off < data.len) {
            const chunk_len = @min(page_size, data.len - off);
            const slot_lo = off / @sizeOf(Object);
            const slot_hi = @min(items.len, (off + chunk_len + @sizeOf(Object) - 1) / @sizeOf(Object));
            var all_free = true;
            var any_free = false;
            var s = slot_lo;
            while (s < slot_hi) : (s += 1) {
                if (free.isSet(s)) {
                    any_free = true;
                } else {
                    all_free = false;
                }
            }
            if (all_free) {
                if (in_run) {
                    try self.seekTo(start + run_start);
                    try self.writeAllRaw(data[run_start..off]);
                    in_run = false;
                }
            } else if (!any_free) {
                if (isAllZero(data[off..][0..chunk_len])) {
                    if (in_run) {
                        try self.seekTo(start + run_start);
                        try self.writeAllRaw(data[run_start..off]);
                        in_run = false;
                    }
                } else if (!in_run) {
                    run_start = off;
                    in_run = true;
                }
            } else {
                if (in_run) {
                    try self.seekTo(start + run_start);
                    try self.writeAllRaw(data[run_start..off]);
                    in_run = false;
                }
                @memcpy(page_buf[0..chunk_len], data[off..][0..chunk_len]);
                s = slot_lo;
                while (s < slot_hi) : (s += 1) {
                    if (free.isSet(s)) {
                        const s_lo = @max(off, s * @sizeOf(Object)) - off;
                        const s_hi = @min(off + chunk_len, (s + 1) * @sizeOf(Object)) - off;
                        @memset(page_buf[s_lo..s_hi], 0);
                    }
                }
                if (!isAllZero(page_buf[0..chunk_len])) {
                    try self.seekTo(start + off);
                    try self.writeAllRaw(page_buf[0..chunk_len]);
                }
            }
            off += chunk_len;
        }
        if (in_run) {
            try self.seekTo(start + run_start);
            try self.writeAllRaw(data[run_start..data.len]);
        }
        try self.seekTo(start + std.mem.alignForward(u64, data.len, page_size));
        return start;
    }
};

fn isAllZero(bytes: []const u8) bool {
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        if (std.mem.readInt(u64, bytes[i..][0..8], .little) != 0) return false;
    }
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] != 0) return false;
    }
    return true;
}

/// Borrow a properly aligned slice of `count` elements from `mapped` at `off`.
fn mappedSlice(comptime T: type, mapped: []u8, off: u64, count: usize) Error![]T {
    if (count == 0) return &.{};
    const byte_len = count * @sizeOf(T);
    if (off % page_size != 0 or off > mapped.len or byte_len > mapped.len - @as(usize, @intCast(off)))
        return error.ImageCorrupt;
    const ptr: [*]T = @ptrCast(@alignCast(mapped[@intCast(off)..].ptr));
    return ptr[0..count];
}

fn mappedBytes(mapped: []const u8, off: u64, byte_len: usize) Error![]const u8 {
    if (byte_len == 0) return &.{};
    if (off % page_size != 0 or off > mapped.len or byte_len > mapped.len - @as(usize, @intCast(off)))
        return error.ImageCorrupt;
    return mapped[@intCast(off)..][0..byte_len];
}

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

pub const SaveMode = enum {
    /// Write the image before returning.
    sync,
    /// Write it from a forked child, so a CLI process about to exit does not
    /// wait for the write. The next load waits for it (`lockImage`).
    detached,
};

/// Persist the engine's evaluated state at `path` (world quiescent, no
/// evaluation running). `stopWorldForFork`/`resumeWorldAfterFork` park the
/// engine's workers around a detached fork, so no other thread holds a lock
/// the child needs.
pub fn save(engine: *Engine, io: std.Io, path: []const u8, key_text: []const u8, mode: SaveMode) !void {
    if (engine.heap.incremental == null or engine.incremental_inputs == null) return error.Unpersistable;

    engine.flushChunkCacheWrites();

    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var random: [16]u8 = undefined;
    std.Io.random(io, &random);
    const cookie = std.mem.readInt(u64, random[8..16], .little);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.mem.printSentinel(&tmp_buf, "{s}.tmp-{s}", .{ path, std.fmt.bytesToHex(random[0..8], .lower) }, 0);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try std.mem.printSentinel(&path_buf, "{s}", .{path}, 0);

    // Hugetlb mappings carry MADV_DONTFORK and disappear in a forked child;
    // fall back to synchronous save if any huge pages are active.
    const force_sync = @import("base").env.get("FIX_INC_SYNC_SAVE") != null;
    const effective_mode: SaveMode = if (mode == .detached and !force_sync and @import("base").hugetlb.mappedBytes() == 0) .detached else .sync;

    const lock = try lockImage(path, .exclusive);
    const stopped = engine.stopWorldForFork();
    if (effective_mode == .detached) {
        const pid = sys.fork();
        if (pid == 0) {
            const devnull = sys.open("/dev/null", @bitCast(std.posix.O{ .ACCMODE = .RDWR }), @as(c_uint, 0));
            if (devnull >= 0) {
                _ = sys.dup2(devnull, 0);
                _ = sys.dup2(devnull, 1);
                _ = sys.dup2(devnull, 2);
                if (devnull > 2) _ = sys.close(devnull);
            }
            const ok = blk: {
                const saved_delta = image_delta.trySaveDelta(engine, path, key_text, cookie, random[0..8]) catch break :blk false;
                if (!saved_delta) {
                    normalizeForSave(engine) catch break :blk false;
                    writeImageFile(engine, tmp_path, path_z, key_text, cookie) catch break :blk false;
                    image_delta.unlinkDelta(path);
                }
                break :blk true;
            };
            sys._exit(if (ok) 0 else 1);
        }
        if (pid > 0) {
            if (stopped) engine.resumeWorldAfterFork();
            _ = sys.close(lock);
            return;
        }
    }
    defer if (stopped) engine.resumeWorldAfterFork();
    defer _ = sys.close(lock);
    if (!try image_delta.trySaveDelta(engine, path, key_text, cookie, random[0..8])) {
        try normalizeForSave(engine);
        try writeImageFile(engine, tmp_path, path_z, key_text, cookie);
        image_delta.unlinkDelta(path);
    }
}

fn writeImageFile(engine: *Engine, tmp_path: [:0]const u8, path: [:0]const u8, key_text: []const u8, cookie: u64) !void {
    const fd = sys.open(tmp_path.ptr, @bitCast(std.posix.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }), @as(c_uint, 0o644));
    if (fd < 0) return error.ImageWriteFailed;
    var renamed = false;
    defer if (!renamed) {
        _ = sys.unlink(tmp_path.ptr);
    };
    {
        defer _ = sys.close(fd);
        var sw = try SectionWriter.init(fd);
        var meta: MetaOut = .{ .allocator = engine.allocator };
        defer meta.deinit();

        try writeBody(engine, &sw, &meta, key_text);

        try sw.alignPage();
        const meta_offset = sw.pos;
        const meta_len: u64 = meta.buf.items.len;
        const meta_checksum = base_mod.XxHash3.hash(checksum_seed, meta.buf.items);
        try sw.writeAllRaw(meta.buf.items);
        const footer: FileFooter = .{ .cookie = cookie, .magic = footer_magic };
        try sw.writeAllRaw(std.mem.asBytes(&footer));
        const total_size = sw.pos;

        const header: FileHeader = .{
            .magic = magic,
            .version = format_version,
            .cookie = cookie,
            .file_size = total_size,
            .meta_offset = meta_offset,
            .meta_len = meta_len,
            .meta_checksum = meta_checksum,
        };
        const hdr_bytes = std.mem.asBytes(&header);
        if (sys.pwrite(fd, hdr_bytes.ptr, hdr_bytes.len, 0) != hdr_bytes.len) return error.ImageWriteFailed;
    }
    if (sys.rename(tmp_path.ptr, path.ptr) != 0) return error.ImageWriteFailed;
    renamed = true;
}

const seek_set: c_int = 0;

const LockMode = enum { shared, exclusive };

fn lockImage(path: []const u8, mode: LockMode) !c_int {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const lock_path = try std.mem.printSentinel(&buf, "{s}.lock", .{path}, 0);
    const fd = sys.open(lock_path.ptr, @bitCast(std.posix.O{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }), @as(c_uint, 0o644));
    if (fd < 0) return error.ImageLockFailed;
    const op: c_int = if (mode == .exclusive) 2 else 1; // LOCK_EX / LOCK_SH
    while (sys.flock(fd, op) != 0) {}
    return fd;
}

/// Raw file and process primitives for the save path, in libc convention
/// (`-1` on failure, otherwise the result) so callers read the same on every
/// target. Linux links no libc, so it issues the syscalls directly; Darwin
/// always links libSystem and calls it. No primitive retries `EINTR`.
pub const sys = if (builtin.os.tag == .linux) linux_sys else libc_sys;

const linux_sys = struct {
    const linux = std.os.linux;

    /// Map a raw syscall return (negative errno in `usize`) to libc convention.
    fn ret(comptime T: type, rc: usize) T {
        return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
    }

    pub fn fork() c_int {
        return ret(c_int, linux.fork());
    }
    pub fn open(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int {
        return ret(c_int, linux.openat(linux.AT.FDCWD, path, @bitCast(flags), mode));
    }
    pub fn write(fd: c_int, buf: [*]const u8, n: usize) isize {
        return ret(isize, linux.write(fd, buf, n));
    }
    pub fn pwrite(fd: c_int, buf: [*]const u8, n: usize, offset: i64) isize {
        return ret(isize, linux.pwrite(fd, buf, n, offset));
    }
    pub fn pread(fd: c_int, buf: [*]u8, n: usize, offset: i64) isize {
        return ret(isize, linux.pread(fd, buf, n, offset));
    }
    pub fn lseek(fd: c_int, offset: i64, whence: c_int) i64 {
        return ret(i64, linux.lseek(fd, offset, @intCast(whence)));
    }
    pub fn close(fd: c_int) c_int {
        return ret(c_int, linux.close(fd));
    }
    pub fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int {
        return ret(c_int, linux.renameat(linux.AT.FDCWD, old, linux.AT.FDCWD, new));
    }
    pub fn unlink(path: [*:0]const u8) c_int {
        return ret(c_int, linux.unlinkat(linux.AT.FDCWD, path, 0));
    }
    pub fn dup2(old: c_int, new: c_int) c_int {
        return ret(c_int, linux.dup2(old, new));
    }
    pub fn flock(fd: c_int, op: c_int) c_int {
        return ret(c_int, linux.flock(fd, op));
    }
    pub fn _exit(code: c_int) noreturn {
        linux.exit_group(code);
    }
};

const libc_sys = struct {
    pub extern "c" fn fork() c_int;
    pub extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    pub extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
    pub extern "c" fn pwrite(fd: c_int, buf: [*]const u8, n: usize, offset: i64) isize;
    pub extern "c" fn pread(fd: c_int, buf: [*]u8, n: usize, offset: i64) isize;
    pub extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
    pub extern "c" fn close(fd: c_int) c_int;
    pub extern "c" fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
    pub extern "c" fn unlink(path: [*:0]const u8) c_int;
    pub extern "c" fn dup2(old: c_int, new: c_int) c_int;
    pub extern "c" fn flock(fd: c_int, op: c_int) c_int;
    pub extern "c" fn _exit(code: c_int) noreturn;
};

fn writeBody(engine: *Engine, sw: *SectionWriter, meta: *MetaOut, key_text: []const u8) !void {
    const heap = &engine.heap;
    const inputs = engine.incremental_inputs.?;
    const prof = profEnabled();
    var p_prev = sw.pos;
    var t_prev = if (prof) nowNs() else 0;
    const step = struct {
        fn log(enabled: bool, name: []const u8, cur_pos: u64, prev_pos: *u64, prev_t: *u64) void {
            if (!enabled) return;
            const t = nowNs();
            std.debug.print("inc-prof save.{s}: {d:.2} MB ({d:.1} ms)\n", .{ name, @as(f64, @floatFromInt(cur_pos - prev_pos.*)) / (1024.0 * 1024.0), ms(t - prev_t.*) });
            prev_pos.* = cur_pos;
            prev_t.* = t;
        }
    }.log;

    try meta.bytes(key_text);
    try writeIntern(sw, meta, engine.allocator, &engine.intern);
    step(prof, "intern", sw.pos, &p_prev, &t_prev);
    try writeNames(sw, meta, &engine.registry.name_tree);
    step(prof, "names", sw.pos, &p_prev, &t_prev);
    try writeDeferred(engine, sw, meta);
    step(prof, "deferred", sw.pos, &p_prev, &t_prev);
    try writeChunks(engine.allocator, sw, meta, &engine.registry);
    step(prof, "chunks", sw.pos, &p_prev, &t_prev);

    var free_objects_bits = try heap.freeObjectBits(heap.allocator);
    defer free_objects_bits.deinit(heap.allocator);
    const live_n = liveEnd(&free_objects_bits, heap.objectCount(), heap.collection.bootstrap_end);

    try writeHeap(sw, meta, heap, &free_objects_bits, live_n);
    step(prof, "heap_total", sw.pos, &p_prev, &t_prev);
    try meta.u64_(if (engine.builtins_value) |b| b.bits else 0);
    try writeIncremental(sw, meta, engine, &free_objects_bits, live_n);
    step(prof, "inc_total", sw.pos, &p_prev, &t_prev);
    try writeImports(meta, heap, &free_objects_bits, &engine.sources.imports);
    step(prof, "imports", sw.pos, &p_prev, &t_prev);
    try writeInputs(meta, inputs);
    try writeDerivations(meta, &engine.store.realization.registry);
    step(prof, "meta_tail", sw.pos, &p_prev, &t_prev);
    if (prof) {
        std.debug.print("inc-prof save.TOTAL: {d:.2} MB (meta={d:.2} MB, intern={d}, names={d}, deferred={d}, chunks={d}, objects={d}, imports={d}, inputs={d})\n", .{
            @as(f64, @floatFromInt(sw.pos + meta.buf.items.len)) / (1024.0 * 1024.0),
            @as(f64, @floatFromInt(meta.buf.items.len)) / (1024.0 * 1024.0),
            engine.intern.count(),
            engine.registry.nameCount(),
            engine.compilation.deferred_table.count(),
            engine.registry.count(),
            live_n,
            engine.sources.imports.by_index.items.len,
            inputs.list.items.len,
        });
    }
}

/// Bytes a resumed run may allocate before its save collects first.
pub const save_collect_threshold: u64 = 256 << 20;

fn normalizeForSave(engine: *Engine) !void {
    const prof = profEnabled();
    const t0 = if (prof) nowNs() else 0;
    const heap = &engine.heap;
    const inc = heap.incremental.?;
    // Materialize any deferred image free lists so `freeObjectBits` and
    // `writeHeap` see every free slot and range uniformly.
    heap.ensureImageFreeListsLoaded();
    const t_fl = if (prof) nowNs() else 0;

    // Compile non-elided newly-registered deferred bodies (loaded image
    // deferred bodies are already compiled or `.elided`).
    const table = &engine.compilation.deferred_table;
    const deferred_n: u32 = table.count();
    var did: u32 = table.image_count;
    while (did < deferred_n) : (did += 1) {
        const entry = table.get(did);
        if (entry.compiled.load(.acquire) != 0 or entry.node.tag == .elided) continue;
        const line_index = try table.lineIndexFor(entry.source);
        const chunk_id = try deferred_compile.compile(table.allocator, &engine.registry, &engine.intern, heap, null, table.let_float, entry, line_index);
        entry.compiled.store(chunk_id + 1, .release);
    }
    const t_def = if (prof) nowNs() else 0;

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
    const t_gc = if (prof) nowNs() else 0;

    while (true) {
        heap.gcRetireRangeChunks();
        heap.gcRetireObjectChunks();

        var free = try heap.freeObjectBits(engine.allocator);
        defer free.deinit(engine.allocator);
        const count = heap.objectCount();
        var retry_after_gc = false;
        var id: types.ObjectId = 0;
        while (id < count) : (id += 1) {
            if (free.isSet(id)) continue;
            const object = heap.rawObjectMut(id);
            switch (object.tag()) {
                .thunk => {
                    const t = &object.thunk;
                    const raw = t.future.loadRaw(.monotonic);
                    if (future_mod.isPoisonedRaw(raw)) continue;
                    const state: future_mod.FutureState = @fromBackingInt(@intCast(future_mod.stateFieldRaw(raw)));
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
                                t.clearHasEffects();
                            }
                        },
                        .unresolved => {},
                    }
                },
                .attrs => try heap.internalizeAttrPositions(&object.attrs),
                .shaped_attrs => try heap.internalizeShapedAttrPositions(&object.shaped_attrs),
                .mapped_attrs => {
                    if (!try heap.internalizeMappedSlots(&object.mapped_attrs)) {
                        _ = try heap.flattenMappedAttrs(id);
                        _ = try heap.internalizeMappedSlots(&object.mapped_attrs);
                    }
                },
                .mapped_list => {
                    if (!try heap.internalizeMappedListSlots(&object.mapped_list)) {
                        _ = try heap.flattenList(id);
                        _ = try heap.internalizeMappedListSlots(&object.mapped_list);
                    }
                },
                .gen_list => {
                    if (!try heap.internalizeGenListSlots(&object.gen_list)) {
                        _ = try heap.flattenList(id);
                        _ = try heap.internalizeGenListSlots(&object.gen_list);
                    }
                },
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
    heap.gcRetireRangeChunks();
    heap.gcRetireObjectChunks();
    if (prof) {
        const t_end = nowNs();
        std.debug.print("inc-prof save.normalize: total={d:.1}ms (fl={d:.1}ms def={d:.1}ms gc={d:.1}ms(did={}) scan={d:.1}ms n={d})\n", .{
            ms(t_end - t0),
            ms(t_fl - t0),
            ms(t_def - t_fl),
            ms(t_gc - t_def),
            collected,
            ms(t_end - t_gc),
            heap.objectCount(),
        });
    }
}

fn writeStableSegmentsPlain(
    sw: *SectionWriter,
    meta: *MetaOut,
    comptime Store: type,
    store: *const Store,
    n: u32,
) !void {
    try meta.u32_(n);
    var segs_buf: [Store.segment_count]Store.SegmentMapInfo = undefined;
    var seg_count: usize = 0;
    var start: u32 = 0;
    var segment: u32 = 0;
    while (start < n) : (segment += 1) {
        const cap = Store.segmentCap(segment);
        const len = @min(cap, n - start);
        if (store.segmentBacked(segment)) {
            const range: Store.Range = .{ .segment = segment, .offset = 0, .len = len };
            const p1_off = try sw.writeSparseSlice(Store.Elem, store.slice(range));
            const p2_off: u64 = if (comptime Store.has_second)
                try sw.writeSparseSlice(Store.Paired, store.sliceSecond(range))
            else
                0;
            segs_buf[seg_count] = .{ .segment = segment, .len_slots = len, .p1_off = p1_off, .p2_off = p2_off };
            seg_count += 1;
        }
        start += len;
    }
    try meta.u32_(@intCast(seg_count));
    try meta.raw(Store.SegmentMapInfo, segs_buf[0..seg_count]);
}

fn writeStableSegmentsFreeAware(
    sw: *SectionWriter,
    meta: *MetaOut,
    comptime Store: type,
    store: *const Store,
    free: *const std.DynamicBitSetUnmanaged,
    n: u32,
) !void {
    try meta.u32_(n);
    var segs_buf: [Store.segment_count]Store.SegmentMapInfo = undefined;
    var seg_count: usize = 0;
    var start: u32 = 0;
    var segment: u32 = 0;
    while (start < n) : (segment += 1) {
        const cap = Store.segmentCap(segment);
        const len = @min(cap, n - start);
        if (store.segmentBacked(segment)) {
            const range: Store.Range = .{ .segment = segment, .offset = 0, .len = len };
            const p1_off = try sw.writeSparseFreeAware(Store.Elem, store.slice(range), free, start);
            const p2_off: u64 = if (comptime Store.has_second)
                try sw.writeSparseFreeAware(Store.Paired, store.sliceSecond(range), free, start)
            else
                0;
            segs_buf[seg_count] = .{ .segment = segment, .len_slots = len, .p1_off = p1_off, .p2_off = p2_off };
            seg_count += 1;
        }
        start += len;
    }
    try meta.u32_(@intCast(seg_count));
    try meta.raw(Store.SegmentMapInfo, segs_buf[0..seg_count]);
}

fn writeIntern(sw: *SectionWriter, meta: *MetaOut, allocator: std.mem.Allocator, intern: *InternTable) !void {
    try writeStableSegmentsPlain(sw, meta, runtime.intern.EntryStore, &intern.entries, intern.entries.count());
    try writeStableSegmentsPlain(sw, meta, runtime.intern.ByteStore, &intern.data, intern.data.count());
    const base = try intern.buildBaseLookup(allocator);
    defer allocator.free(base.slots);
    const lookup_off = try sw.writeSparseSlice(runtime.intern.BaseSlot, base.slots);
    try meta.u32_(base.count);
    try meta.u64_(base.slots.len);
    try meta.u64_(lookup_off);
}

fn writeNames(sw: *SectionWriter, meta: *MetaOut, tree: *const NameTree) !void {
    try writeStableSegmentsPlain(sw, meta, NameTree.Store, &tree.nodes, tree.nodes.count());
}

fn writeDeferred(engine: *Engine, sw: *SectionWriter, meta: *MetaOut) !void {
    const a = engine.allocator;
    const table = &engine.compilation.deferred_table;
    const n: u32 = table.count();
    try meta.u32_(n);
    if (n == 0) return;

    var sources_map: std.AutoHashMapUnmanaged(usize, u32) = .empty;
    defer sources_map.deinit(a);
    var sources_meta: std.ArrayListUnmanaged(deferred_table.Table.Span32) = .empty;
    defer sources_meta.deinit(a);
    var sources_blob: std.ArrayListUnmanaged(u8) = .empty;
    defer sources_blob.deinit(a);

    var paths_map: std.StringHashMapUnmanaged(u32) = .empty;
    defer paths_map.deinit(a);
    var paths_meta: std.ArrayListUnmanaged(deferred_table.Table.Span32) = .empty;
    defer paths_meta.deinit(a);
    var paths_blob: std.ArrayListUnmanaged(u8) = .empty;
    defer paths_blob.deinit(a);

    var scopes_map: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer scopes_map.deinit(a);
    var scopes_meta: std.ArrayListUnmanaged(deferred_table.Table.ScopeSpan) = .empty;
    defer scopes_meta.deinit(a);
    var caps_records: std.ArrayListUnmanaged(deferred_table.Table.CapRecord) = .empty;
    defer caps_records.deinit(a);
    var cap_names_blob: std.ArrayListUnmanaged(u8) = .empty;
    defer cap_names_blob.deinit(a);

    const records = try a.alloc(deferred_table.Table.DeferredRecord, n);
    defer a.free(records);

    const internPathIdx = struct {
        fn run(
            alloc: std.mem.Allocator,
            map: *std.StringHashMapUnmanaged(u32),
            smeta: *std.ArrayListUnmanaged(deferred_table.Table.Span32),
            blob: *std.ArrayListUnmanaged(u8),
            maybe_path: ?[]const u8,
        ) !u32 {
            const p = maybe_path orelse return std.math.maxInt(u32);
            const gop = try map.getOrPut(alloc, p);
            if (!gop.found_existing) {
                const idx: u32 = @intCast(smeta.items.len);
                const off: u64 = blob.items.len;
                try blob.appendSlice(alloc, p);
                try smeta.append(alloc, .{ .off = off, .len = @intCast(p.len) });
                gop.value_ptr.* = idx;
            }
            return gop.value_ptr.*;
        }
    }.run;

    const internSourceIdx = struct {
        fn run(
            alloc: std.mem.Allocator,
            map: *std.AutoHashMapUnmanaged(usize, u32),
            smeta: *std.ArrayListUnmanaged(deferred_table.Table.Span32),
            blob: *std.ArrayListUnmanaged(u8),
            text: []const u8,
        ) !u32 {
            const key = @intFromPtr(text.ptr);
            const gop = try map.getOrPut(alloc, key);
            if (!gop.found_existing) {
                const idx: u32 = @intCast(smeta.items.len);
                const off: u64 = blob.items.len;
                try blob.appendSlice(alloc, text);
                try smeta.append(alloc, .{ .off = off, .len = @intCast(text.len) });
                gop.value_ptr.* = idx;
            }
            return gop.value_ptr.*;
        }
    }.run;

    var id: u32 = 0;
    while (id < n) : (id += 1) {
        if (id < table.image_count and table.image_entries[id].load(.acquire) == null) {
            const rec = table.image_data.records[id];
            const scope_key = (@as(u64, 1) << 63) | rec.scope_index;
            const sgop = try scopes_map.getOrPut(a, scope_key);
            if (!sgop.found_existing) {
                const old_span = table.image_data.scopes_meta[rec.scope_index];
                const first_cap: u32 = @intCast(caps_records.items.len);
                var ci: u32 = 0;
                while (ci < old_span.cap_len) : (ci += 1) {
                    const cr = table.image_data.caps[old_span.first_cap + ci];
                    const name_off: u64 = cap_names_blob.items.len;
                    try cap_names_blob.appendSlice(a, table.image_data.cap_names_blob[@intCast(cr.name_off)..][0..cr.name_len]);
                    try caps_records.append(a, .{
                        .name_off = name_off,
                        .name_len = cr.name_len,
                        .name_id = cr.name_id,
                        .kind = cr.kind,
                        .index = cr.index,
                    });
                }
                sgop.value_ptr.* = @intCast(scopes_meta.items.len);
                try scopes_meta.append(a, .{ .first_cap = first_cap, .cap_len = old_span.cap_len });
            }
            const base_path = if (rec.base_path_index == std.math.maxInt(u32)) null else deferred_table.Table.imageSpanSlice(table.image_data.paths_meta, table.image_data.paths_blob, rec.base_path_index);
            const source_path = if (rec.source_path_index == std.math.maxInt(u32)) null else deferred_table.Table.imageSpanSlice(table.image_data.paths_meta, table.image_data.paths_blob, rec.source_path_index);
            const src_idx: u32 = if (rec.compiled == 0)
                try internSourceIdx(a, &sources_map, &sources_meta, &sources_blob, deferred_table.Table.imageSpanSlice(table.image_data.sources_meta, table.image_data.sources_blob, rec.source_index) orelse return error.ImageCorrupt)
            else
                0;
            records[id] = .{
                .compiled = rec.compiled,
                .name_id = rec.name_id,
                .with_count = rec.with_count,
                .scope_index = sgop.value_ptr.*,
                .base_path_index = try internPathIdx(a, &paths_map, &paths_meta, &paths_blob, base_path),
                .source_path_index = try internPathIdx(a, &paths_map, &paths_meta, &paths_blob, source_path),
                .source_file_id_plus1 = rec.source_file_id_plus1,
                .source_index = src_idx,
                .atom_offset = rec.atom_offset,
                .atom_len = rec.atom_len,
            };
            continue;
        }
        const entry = table.get(id);
        const compiled = entry.compiled.load(.acquire);
        if (compiled == 0 and entry.node.tag != .elided) return error.UnpersistableDeferredBody;
        const scope_key: u64 = if (entry.scope.len == 0) 0 else @intFromPtr(entry.scope.ptr);
        const sgop = try scopes_map.getOrPut(a, scope_key);
        if (!sgop.found_existing) {
            const first_cap: u32 = @intCast(caps_records.items.len);
            for (entry.scope) |cap| {
                const name_off: u64 = cap_names_blob.items.len;
                try cap_names_blob.appendSlice(a, cap.name);
                try caps_records.append(a, .{
                    .name_off = name_off,
                    .name_len = @intCast(cap.name.len),
                    .name_id = cap.name_id,
                    .kind = @backingInt(cap.kind),
                    .index = cap.index,
                });
            }
            sgop.value_ptr.* = @intCast(scopes_meta.items.len);
            try scopes_meta.append(a, .{ .first_cap = first_cap, .cap_len = @intCast(entry.scope.len) });
        }
        const src_idx: u32 = if (compiled == 0)
            try internSourceIdx(a, &sources_map, &sources_meta, &sources_blob, entry.source)
        else
            0;
        records[id] = .{
            .compiled = compiled,
            .name_id = entry.name_id,
            .with_count = entry.with_count,
            .scope_index = sgop.value_ptr.*,
            .base_path_index = try internPathIdx(a, &paths_map, &paths_meta, &paths_blob, entry.base_path),
            .source_path_index = try internPathIdx(a, &paths_map, &paths_meta, &paths_blob, entry.source_path),
            .source_file_id_plus1 = if (entry.source_file_id) |f| f + 1 else 0,
            .source_index = src_idx,
            .atom_offset = if (compiled == 0) entry.node.data.atom.offset else 0,
            .atom_len = if (compiled == 0) entry.node.data.atom.len else 0,
        };
    }

    try meta.u64_(records.len);
    try meta.u64_(try sw.writeSlice(deferred_table.Table.DeferredRecord, records));
    try meta.u64_(sources_meta.items.len);
    try meta.u64_(try sw.writeSlice(deferred_table.Table.Span32, sources_meta.items));
    try meta.u64_(sources_blob.items.len);
    try meta.u64_(try sw.writeBytes(sources_blob.items));
    try meta.u64_(paths_meta.items.len);
    try meta.u64_(try sw.writeSlice(deferred_table.Table.Span32, paths_meta.items));
    try meta.u64_(paths_blob.items.len);
    try meta.u64_(try sw.writeBytes(paths_blob.items));
    try meta.u64_(scopes_meta.items.len);
    try meta.u64_(try sw.writeSlice(deferred_table.Table.ScopeSpan, scopes_meta.items));
    try meta.u64_(caps_records.items.len);
    try meta.u64_(try sw.writeSlice(deferred_table.Table.CapRecord, caps_records.items));
    try meta.u64_(cap_names_blob.items.len);
    try meta.u64_(try sw.writeBytes(cap_names_blob.items));
}

pub fn appendAlignedSliceAt(allocator: std.mem.Allocator, blob: *std.ArrayListUnmanaged(u8), base_off: usize, comptime T: type, items: []const T) !u64 {
    if (items.len == 0) return 0;
    const align_to = @alignOf(T);
    const cur = base_off + blob.items.len;
    const aligned = std.mem.alignForward(usize, cur, align_to);
    if (aligned > cur) try blob.appendNTimes(allocator, 0, aligned - cur);
    const off: u64 = base_off + blob.items.len;
    try blob.appendSlice(allocator, std.mem.sliceAsBytes(items));
    return off;
}

fn writeChunks(allocator: std.mem.Allocator, sw: *SectionWriter, meta: *MetaOut, registry: *const ChunkRegistry) !void {
    const n = registry.count();
    try meta.u32_(n);
    const img_n = registry.image_chunk_count;
    const reuse_img = img_n > 0 and img_n <= n and registry.image_records.len >= img_n;
    const start_id: types.ChunkId = if (reuse_img) img_n else 0;

    // Fast path when no new chunks were registered since loading the image:
    // stream the immutable image sections straight out without copying or rehashing.
    if (reuse_img and start_id == n and registry.image_dedup.len != 0 and std.math.isPowerOfTwo(registry.image_dedup.len)) {
        try meta.u64_(try sw.writeSlice(ChunkRegistry.ChunkRecord, registry.image_records[0..n]));
        try meta.u64_(registry.image_blob.len);
        try meta.u64_(try sw.writeBytes(registry.image_blob));
        try meta.u64_(registry.image_dedup.len);
        try meta.u64_(try sw.writeSparseSlice(ChunkRegistry.BaseDedupSlot, registry.image_dedup));
        try meta.u64_(registry.image_heap_const_chunks.len);
        try meta.u64_(try sw.writeSlice(types.ChunkId, registry.image_heap_const_chunks));
        return;
    }

    const records = try allocator.alloc(ChunkRegistry.ChunkRecord, n);
    defer allocator.free(records);
    var extra_blob: std.ArrayListUnmanaged(u8) = .empty;
    defer extra_blob.deinit(allocator);
    var heap_consts: std.ArrayListUnmanaged(types.ChunkId) = .empty;
    defer heap_consts.deinit(allocator);

    const base_blob_off: usize = if (reuse_img) std.mem.alignForward(usize, registry.image_blob.len, 8) else 0;
    if (reuse_img) {
        @memcpy(records[0..img_n], registry.image_records[0..img_n]);
        try heap_consts.appendSlice(allocator, registry.image_heap_const_chunks);
    }

    const dedup_min = @max(@as(usize, n) * 10 / 6 + 1, 64);
    const dedup_cap = std.math.ceilPowerOfTwo(usize, dedup_min) catch return error.OutOfMemory;
    const reuse_dedup = reuse_img and registry.image_dedup.len >= dedup_cap and std.math.isPowerOfTwo(registry.image_dedup.len);
    const actual_dedup_cap = if (reuse_dedup) registry.image_dedup.len else dedup_cap;
    const dedup = try allocator.alloc(ChunkRegistry.BaseDedupSlot, actual_dedup_cap);
    defer allocator.free(dedup);
    const dedup_mask = actual_dedup_cap - 1;
    if (reuse_dedup) {
        @memcpy(dedup, registry.image_dedup);
    } else {
        @memset(dedup, .{});
        var rid: types.ChunkId = 0;
        while (rid < start_id) : (rid += 1) {
            const ch = registry.chunkView(rid) orelse return error.UnpersistableChunk;
            const h = ChunkRegistry.structuralHash(&ch);
            const tag: u32 = @truncate(h >> 32);
            var pos: usize = @truncate(h & dedup_mask);
            while (dedup[pos].id_plus1 != 0) : (pos = (pos + 1) & dedup_mask) {}
            dedup[pos] = .{ .hash32 = tag, .id_plus1 = rid + 1 };
        }
    }

    var id: types.ChunkId = start_id;
    while (id < n) : (id += 1) {
        const ch = registry.chunkView(id) orelse return error.UnpersistableChunk;
        const name = registry.nameOfFast(id) orelse bytecode.root_name_id;
        const code_off = try appendAlignedSliceAt(allocator, &extra_blob, base_blob_off, u8, ch.code);
        const constants_off = try appendAlignedSliceAt(allocator, &extra_blob, base_blob_off, Value, ch.constants);
        const fn_args_off = try appendAlignedSliceAt(allocator, &extra_blob, base_blob_off, heap_mod.AttrEntry, ch.function_args);
        const fn_arg_pos_off = try appendAlignedSliceAt(allocator, &extra_blob, base_blob_off, heap_mod.AttrPosEntry, ch.function_arg_pos);
        const attr_pos_off = try appendAlignedSliceAt(allocator, &extra_blob, base_blob_off, heap_mod.AttrPosEntry, ch.attr_pos);
        const attr_names_off = try appendAlignedSliceAt(allocator, &extra_blob, base_blob_off, types.InternId, ch.attr_names);
        const capture_bytes_off = try appendAlignedSliceAt(allocator, &extra_blob, base_blob_off, u8, ch.capture_bytes);
        const source_map_off = try appendAlignedSliceAt(allocator, &extra_blob, base_blob_off, Chunk.SourceMapEntry, ch.source_map);
        records[id] = ChunkRegistry.encodeRecord(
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
        for (ch.constants) |cv| {
            if (ObjectHeap.gcHeapId(cv) != null) {
                try heap_consts.append(allocator, id);
                break;
            }
        }
        const h = ChunkRegistry.structuralHash(&ch);
        const tag: u32 = @truncate(h >> 32);
        var pos: usize = @truncate(h & dedup_mask);
        while (dedup[pos].id_plus1 != 0) : (pos = (pos + 1) & dedup_mask) {}
        dedup[pos] = .{ .hash32 = tag, .id_plus1 = id + 1 };
    }

    try meta.u64_(try sw.writeSlice(ChunkRegistry.ChunkRecord, records));
    if (reuse_img) {
        const total_blob_len: usize = if (extra_blob.items.len == 0) registry.image_blob.len else base_blob_off + extra_blob.items.len;
        try meta.u64_(total_blob_len);
        if (total_blob_len == 0) {
            try meta.u64_(0);
        } else {
            try sw.alignPage();
            const blob_off = sw.pos;
            if (registry.image_blob.len != 0) try sw.writeAllRaw(registry.image_blob);
            if (extra_blob.items.len != 0) {
                const pad = base_blob_off - registry.image_blob.len;
                if (pad != 0) {
                    const zeros: [8]u8 = @splat(0);
                    try sw.writeAllRaw(zeros[0..pad]);
                }
                try sw.writeAllRaw(extra_blob.items);
            }
            try sw.alignPage();
            try meta.u64_(blob_off);
        }
    } else {
        try meta.u64_(extra_blob.items.len);
        try meta.u64_(try sw.writeBytes(extra_blob.items));
    }
    try meta.u64_(dedup.len);
    try meta.u64_(try sw.writeSparseSlice(ChunkRegistry.BaseDedupSlot, dedup));
    try meta.u64_(heap_consts.items.len);
    try meta.u64_(try sw.writeSlice(types.ChunkId, heap_consts.items));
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

pub const FreeRangeCollector = struct {
    allocator: std.mem.Allocator,
    store_end: u32,
    global: *const fn (u32, u32) u32,
    out: *std.ArrayListUnmanaged(ObjectHeap.DeferredFreeRange),
    pub fn emit(self: *FreeRangeCollector, segment: u32, offset: u32, len: u32) anyerror!void {
        const first = self.global(segment, offset);
        if (first >= self.store_end) return;
        const kept = @min(len, self.store_end - first);
        try self.out.append(self.allocator, .{ .segment = segment, .offset = offset, .len = kept });
    }
};

fn liveEnd(free: *const std.DynamicBitSetUnmanaged, n: u32, floor: u32) u32 {
    var end = n;
    while (end > floor and free.isSet(end - 1)) end -= 1;
    return end;
}

fn writeHeap(
    sw: *SectionWriter,
    meta: *MetaOut,
    heap: *ObjectHeap,
    free_objects_bits: *const std.DynamicBitSetUnmanaged,
    n: u32,
) !void {
    try meta.u32_(n);
    const objects_off: u64 = if (n > 0)
        try sw.writeObjectsFreeZeroed(heap.objectsPrefix(n), free_objects_bits)
    else
        0;
    try meta.u64_(objects_off);

    var store_ends: [heap_mod.range_stores.len]u32 = undefined;
    inline for (heap_mod.range_stores, 0..) |row, si| {
        const store = &@field(heap, row.store);
        var free = try std.DynamicBitSetUnmanaged.initEmpty(heap.allocator, store.count());
        defer free.deinit(heap.allocator);
        try markFreeRanges(row.Store, &@field(heap, row.shared), &free);
        for (heap.worker_locals) |*local| try markFreeRanges(row.Store, &@field(local, row.free), &free);
        store_ends[si] = liveEnd(&free, store.count(), 0);
        try writeStableSegmentsFreeAware(sw, meta, row.Store, store, &free, store_ends[si]);
    }

    // Free object ids below `n` as one flat page-aligned array.
    var free_ids: std.ArrayListUnmanaged(types.ObjectId) = .empty;
    defer free_ids.deinit(heap.allocator);
    if (comptime heap_mod.gc_debug) {
        var fid: types.ObjectId = 0;
        while (fid < n) : (fid += 1) {
            if (free_objects_bits.isSet(fid)) try free_ids.append(heap.allocator, fid);
        }
    } else {
        for (heap.gc_shared_free_objects.items) |id| if (id < n) try free_ids.append(heap.allocator, id);
        for (heap.worker_locals) |*local| for (local.gc_free_objects.items) |id| {
            if (id < n) try free_ids.append(heap.allocator, id);
        };
    }
    try meta.u64_(free_ids.items.len);
    try meta.u64_(try sw.writeSlice(types.ObjectId, free_ids.items));

    // Free ranges below each store's end, per store.
    inline for (heap_mod.range_stores, 0..) |row, si| {
        var ranges: std.ArrayListUnmanaged(ObjectHeap.DeferredFreeRange) = .empty;
        defer ranges.deinit(heap.allocator);
        var collector: FreeRangeCollector = .{
            .allocator = heap.allocator,
            .store_end = store_ends[si],
            .global = &row.Store.globalIdOf,
            .out = &ranges,
        };
        try @field(heap, row.shared).forEachRange(&collector, FreeRangeCollector.emit);
        for (heap.worker_locals) |*local| try @field(local, row.free).forEachRange(&collector, FreeRangeCollector.emit);
        try meta.u64_(ranges.items.len);
        try meta.u64_(try sw.writeSlice(ObjectHeap.DeferredFreeRange, ranges.items));
    }

    try meta.u32_(heap.empty_list_id orelse std.math.maxInt(u32));
    try meta.u32_(heap.empty_attrs_id orelse std.math.maxInt(u32));
    try meta.u32_(heap.collection.bootstrap_end);
    var allocated = heap.collection.alloc_since_gc.load(.monotonic);
    for (heap.worker_locals) |*local| allocated += local.gc_alloc_pending;
    try meta.u64_(allocated);

    try writeStableSegmentsPlain(sw, meta, shapes_mod.EntryStore, &heap.shapes.entries, heap.shapes.entries.count());
    try writeStableSegmentsPlain(sw, meta, shapes_mod.NameStore, &heap.shapes.names, heap.shapes.names.count());
}

/// Write a synthesized dense array `[0, n)` coalescing consecutive non-zero
/// 4 KB pages into large `run_buf` writes while skipping all-zero pages as
/// sparse holes (works for any `@sizeOf(T)`, with a direct typed fast path
/// when `page_size % @sizeOf(T) == 0`).
fn writeSparseGenerated(
    sw: *SectionWriter,
    run_buf: []u8,
    comptime T: type,
    n: u32,
    ctx: anytype,
    comptime fillElem: fn (@TypeOf(ctx), u32) T,
) !u64 {
    if (n == 0) return 0;
    std.debug.assert(run_buf.len >= page_size and run_buf.len % page_size == 0);
    try sw.alignPage();
    const start = sw.pos;
    var page_off: u64 = 0;
    var run_start_off: u64 = 0;
    var run_len: usize = 0;

    if (comptime page_size % @sizeOf(T) == 0) {
        const per_page: u32 = @intCast(page_size / @sizeOf(T));
        var i: u32 = 0;
        while (i < n) {
            const take: u32 = @min(per_page, n - i);
            const dst_bytes = run_buf[run_len..][0..page_size];
            const dst_elems: [*]T = @ptrCast(@alignCast(dst_bytes.ptr));
            var k: u32 = 0;
            while (k < take) : (k += 1) dst_elems[k] = fillElem(ctx, i + k);
            if (take < per_page) @memset(dst_bytes[@as(usize, take) * @sizeOf(T) .. page_size], 0);
            if (isAllZero(dst_bytes)) {
                if (run_len != 0) {
                    try sw.seekTo(start + run_start_off);
                    try sw.writeAllRaw(run_buf[0..run_len]);
                    run_len = 0;
                }
            } else {
                if (run_len == 0) run_start_off = page_off;
                run_len += page_size;
                if (run_len == run_buf.len) {
                    try sw.seekTo(start + run_start_off);
                    try sw.writeAllRaw(run_buf[0..run_len]);
                    run_len = 0;
                }
            }
            page_off += page_size;
            i += take;
        }
    } else {
        var page: [page_size]u8 = @splat(0);
        var in_page: usize = 0;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const elem = fillElem(ctx, i);
            var bytes: []const u8 = std.mem.asBytes(&elem);
            while (bytes.len != 0) {
                const take = @min(bytes.len, page_size - in_page);
                @memcpy(page[in_page..][0..take], bytes[0..take]);
                in_page += take;
                bytes = bytes[take..];
                if (in_page == page_size) {
                    if (isAllZero(&page)) {
                        if (run_len != 0) {
                            try sw.seekTo(start + run_start_off);
                            try sw.writeAllRaw(run_buf[0..run_len]);
                            run_len = 0;
                        }
                    } else {
                        if (run_len == 0) run_start_off = page_off;
                        @memcpy(run_buf[run_len..][0..page_size], &page);
                        run_len += page_size;
                        if (run_len == run_buf.len) {
                            try sw.seekTo(start + run_start_off);
                            try sw.writeAllRaw(run_buf[0..run_len]);
                            run_len = 0;
                        }
                    }
                    @memset(&page, 0);
                    page_off += page_size;
                    in_page = 0;
                }
            }
        }
        if (in_page != 0) {
            if (isAllZero(&page)) {
                if (run_len != 0) {
                    try sw.seekTo(start + run_start_off);
                    try sw.writeAllRaw(run_buf[0..run_len]);
                    run_len = 0;
                }
            } else {
                if (run_len == 0) run_start_off = page_off;
                @memcpy(run_buf[run_len..][0..page_size], &page);
                run_len += page_size;
            }
            page_off += page_size;
        }
    }
    if (run_len != 0) {
        try sw.seekTo(start + run_start_off);
        try sw.writeAllRaw(run_buf[0..run_len]);
    }
    try sw.seekTo(start + page_off);
    return start;
}

fn writeIncremental(
    sw: *SectionWriter,
    meta: *MetaOut,
    engine: *Engine,
    free: *const std.DynamicBitSetUnmanaged,
    n: u32,
) !void {
    const heap = &engine.heap;
    const inc = heap.incremental.?;
    const imports = &engine.sources.imports;
    const inputs = engine.incremental_inputs.?;
    const a = heap.allocator;
    const objects = heap.objectsPrefix(n);

    const prof = profEnabled();
    const t_i0 = if (prof) nowNs() else 0;
    var live_thunks = try std.DynamicBitSetUnmanaged.initEmpty(a, n);
    defer live_thunks.deinit(a);
    var total_edges: u64 = 0;
    for (objects, 0..) |*object, i| {
        if (!free.isSet(i) and object.tag() == .thunk) {
            live_thunks.set(i);
            total_edges += inc.edge_refs[i].len;
        }
    }
    const t_i1 = if (prof) nowNs() else 0;
    if (total_edges > std.math.maxInt(u32)) return error.Unpersistable;
    const total_edges_u32: u32 = @intCast(total_edges);

    // Pick the single `EdgeStore` segment that can hold all flattened edges
    // contiguously so `edge_refs` can be mapped directly with zero scatter.
    var edges_seg: u32 = 0;
    if (total_edges_u32 > 0) {
        while (inc_rt.EdgeStore.segmentCap(edges_seg) < total_edges_u32) edges_seg += 1;
    }
    const edges_base: u32 = if (total_edges_u32 > 0) inc_rt.EdgeStore.globalIdOf(edges_seg, 0) else 0;

    const GenCtx = struct {
        inc: *const inc_rt.Tables,
        free: *const std.DynamicBitSetUnmanaged,
        live_thunks: *const std.DynamicBitSetUnmanaged,
        objects: []const Object,
    };
    const gctx: GenCtx = .{ .inc = inc, .free = free, .live_thunks = &live_thunks, .objects = objects };

    const run_buf = try a.alignedAlloc(u8, .fromByteUnits(page_size), 64 * page_size);
    defer a.free(run_buf);

    try meta.u32_(n);
    const fp_off = try writeSparseGenerated(sw, run_buf, u64, n, gctx, struct {
        fn f(ctx: GenCtx, i: u32) u64 {
            return if (ctx.live_thunks.isSet(i)) ctx.inc.footprints[i] else 0;
        }
    }.f);
    const names_off = try writeSparseGenerated(sw, run_buf, u64, n, gctx, struct {
        fn f(ctx: GenCtx, i: u32) u64 {
            return if (!ctx.free.isSet(i)) ctx.inc.names[i] else 0;
        }
    }.f);
    const sigs_off = try writeSparseGenerated(sw, run_buf, u64, n, gctx, struct {
        fn f(ctx: GenCtx, i: u32) u64 {
            return if (!ctx.free.isSet(i)) ctx.inc.sigs[i] else 0;
        }
    }.f);
    const levels_off = try writeSparseGenerated(sw, run_buf, u32, n, gctx, struct {
        fn f(ctx: GenCtx, i: u32) u32 {
            return if (ctx.live_thunks.isSet(i)) ctx.inc.levels[i] else 0;
        }
    }.f);
    const saved_off = try writeSparseGenerated(sw, run_buf, inc_rt.Saved, n, gctx, struct {
        fn f(ctx: GenCtx, i: u32) inc_rt.Saved {
            if (!ctx.live_thunks.isSet(i) or !ctx.inc.saved[i].valid) {
                var zero: inc_rt.Saved = undefined;
                @memset(std.mem.asBytes(&zero), 0);
                return zero;
            }
            ctx.inc.saved[i].checkKind(ctx.objects[i].thunk.targetKind());
            return ctx.inc.saved[i];
        }
    }.f);

    const EdgeRefCtx = struct {
        inc: *const inc_rt.Tables,
        live_thunks: *const std.DynamicBitSetUnmanaged,
        edges_base: u32,
        at: *u32,
    };
    var edge_at: u32 = 0;
    const erctx: EdgeRefCtx = .{ .inc = inc, .live_thunks = &live_thunks, .edges_base = edges_base, .at = &edge_at };
    const edge_refs_off = try writeSparseGenerated(sw, run_buf, inc_rt.EdgeRef, n, erctx, struct {
        fn f(ctx: EdgeRefCtx, i: u32) inc_rt.EdgeRef {
            if (!ctx.live_thunks.isSet(i)) return .{};
            const len = ctx.inc.edge_refs[i].len;
            if (len == 0) return .{};
            const ref: inc_rt.EdgeRef = .{ .start = ctx.edges_base + ctx.at.*, .len = len };
            ctx.at.* += len;
            return ref;
        }
    }.f);
    std.debug.assert(edge_at == total_edges_u32);

    const t_i2 = if (prof) nowNs() else 0;
    // Flattened re-encoded dependency edges into one contiguous page-aligned section.
    var edges_off: u64 = 0;
    if (total_edges_u32 > 0) {
        try sw.alignPage();
        edges_off = sw.pos;
        var out_buf: [8192]u64 = undefined;
        var out_len: usize = 0;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (!live_thunks.isSet(i)) continue;
            const len = inc.edge_refs[i].len;
            if (len == 0) continue;
            for (inc.edgesOf(i)) |edge| {
                out_buf[out_len] = reencodeEdge(heap, inc, free, edge);
                out_len += 1;
                if (out_len == out_buf.len) {
                    try sw.writeAllRaw(std.mem.sliceAsBytes(out_buf[0..out_len]));
                    out_len = 0;
                }
            }
        }
        if (out_len != 0) try sw.writeAllRaw(std.mem.sliceAsBytes(out_buf[0..out_len]));
        try sw.alignPage();
    }
    const t_i3 = if (prof) nowNs() else 0;

    // Pre-built memo and string indices over live `[0, n)` objects (skipping `free`).
    // When no GC ran since the index was built/loaded and all newly created
    // objects fit under the 70% load cap, incrementally upsert them in place
    // instead of rebuilding the full table from scratch.
    const gc_collections = heap.collection.report.collections.load(.monotonic);
    const synced_memo = inc.syncMemoForSave(n, gc_collections);
    var built_indexes: ?inc_rt.IndexPair = if (synced_memo)
        null
    else
        try inc_rt.buildIndexes(inc.names[0..n], inc.sigs[0..n], free);
    defer if (built_indexes) |*bi| {
        bi.memo.deinit();
        bi.strings.deinit();
    };
    const memo_index: *const inc_rt.Index = if (built_indexes) |*bi| &bi.memo else &inc.memo;
    const strings_index: *const inc_rt.Index = if (built_indexes) |*bi| &bi.strings else &inc.strings;
    const t_i4 = if (prof) nowNs() else 0;
    const memo_off = try sw.writeSparseSlice(std.atomic.Value(u64), memo_index.slots);
    const strings_off = try sw.writeSparseSlice(std.atomic.Value(u64), strings_index.slots);
    const t_i5 = if (prof) nowNs() else 0;

    // Pre-built reverse dependency graph for the reloaded heap (all gen=0).
    const entry_edges = try a.alloc([]const inc_rt.Edge, imports.by_index.items.len);
    defer a.free(entry_edges);
    for (imports.by_index.items, entry_edges) |entry, *edges_out| {
        const uncommitted_effects = entry.effect_group != 0 and !entry.demanded;
        const resolved = entry.future.stateField(.monotonic) == .resolved and !uncommitted_effects;
        edges_out.* = if (resolved) entry.edges else &.{};
    }
    var save_rev = try inc_rt.Reverse.build(a, inc, n, entry_edges, @intCast(inputs.count()), false, &live_thunks);
    defer save_rev.deinit(a);
    const t_i6 = if (prof) nowNs() else 0;
    const rev_offsets_off = try sw.writeSlice(u32, save_rev.offsets);
    const rev_sources_off = try sw.writeSlice(u32, save_rev.sources);
    const rev_source_names_off = try sw.writeSlice(u32, save_rev.source_names);
    const t_i7 = if (prof) nowNs() else 0;
    if (prof) std.debug.print("inc-prof   save.inc breakdown: live={d:.1}ms dense6={d:.1}ms edges={d:.1}ms buildIdx={d:.1}ms writeIdx={d:.1}ms buildRev={d:.1}ms writeRev={d:.1}ms\n", .{
        ms(t_i1 - t_i0),
        ms(t_i2 - t_i1),
        ms(t_i3 - t_i2),
        ms(t_i4 - t_i3),
        ms(t_i5 - t_i4),
        ms(t_i6 - t_i5),
        ms(t_i7 - t_i6),
    });

    try meta.u64_(fp_off);
    try meta.u64_(names_off);
    try meta.u64_(sigs_off);
    try meta.u64_(levels_off);
    try meta.u64_(saved_off);
    try meta.u64_(edge_refs_off);
    try meta.u32_(edges_seg);
    try meta.u32_(total_edges_u32);
    try meta.u64_(edges_off);
    try meta.u64_(memo_index.slots.len);
    try meta.u64_(memo_index.count);
    try meta.u64_(memo_off);
    try meta.u64_(strings_index.slots.len);
    try meta.u64_(strings_index.count);
    try meta.u64_(strings_off);
    try meta.u32_(save_rev.thunks);
    try meta.u32_(save_rev.entries);
    try meta.u32_(save_rev.inputs);
    try meta.u64_(save_rev.offsets.len);
    try meta.u64_(rev_offsets_off);
    try meta.u64_(save_rev.sources.len);
    try meta.u64_(rev_sources_off);
    try meta.u64_(save_rev.source_names.len);
    try meta.u64_(rev_source_names_off);
}

fn writeEdges(meta: *MetaOut, heap: *ObjectHeap, inc: *inc_rt.Tables, free: *const std.DynamicBitSetUnmanaged, edges: []const u64) !void {
    try meta.u32_(@intCast(edges.len));
    for (edges) |edge| try meta.u64_(reencodeEdge(heap, inc, free, edge));
}

fn readEdges(in: *MetaIn, allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u64)) !void {
    const len = try in.u32_();
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(allocator, len);
    var i: u32 = 0;
    while (i < len) : (i += 1) out.appendAssumeCapacity(try in.u64_());
}

fn reencodeEdge(heap: *ObjectHeap, inc: *inc_rt.Tables, free: *const std.DynamicBitSetUnmanaged, edge: u64) u64 {
    return switch (inc_rt.decodeEdge(edge)) {
        .thunk => |dep| if (dep.id < heap.objectCount() and !free.isSet(dep.id) and
            (inc.gens[dep.id] & ((1 << 30) - 1)) == dep.gen and heap.rawObject(dep.id).tag() == .thunk)
            inc_rt.thunkEdge(dep.id, 0)
        else
            dead_edge,
        else => edge,
    };
}

/// An edge no reloaded node matches: verification treats it as changed.
const dead_edge = inc_rt.thunkEdge(std.math.maxInt(u32), 0);

fn writeImports(meta: *MetaOut, heap: *ObjectHeap, free: *const std.DynamicBitSetUnmanaged, registry: *imports_mod.Registry) !void {
    const inc = heap.incremental.?;
    try meta.u32_(@intCast(registry.by_index.items.len));
    for (registry.by_index.items) |entry| {
        try meta.bytes(entry.path);
        const uncommitted_effects = entry.effect_group != 0 and !entry.demanded;
        const resolved = entry.future.stateField(.monotonic) == .resolved and !uncommitted_effects;
        try meta.u8_(@intFromBool(resolved));
        if (!resolved) continue;
        try meta.u8_(@intFromBool(entry.demanded));
        try meta.u64_(entry.result.bits);
        try meta.u64_(entry.footprint);
        try meta.u32_(inc.entryLevel(entry.index));
        try writeEdges(meta, heap, inc, free, entry.edges);
    }
}

/// Delta save variant of `writeImports`: uses only the small post-base
/// `tail_free` bitset (base free object slots are already zeroed to `.list`).
pub fn writeImportsDelta(
    meta: *MetaOut,
    heap: *ObjectHeap,
    base_objects_count: u32,
    tail_free: *const std.DynamicBitSetUnmanaged,
    live_n: u32,
    registry: *imports_mod.Registry,
) !void {
    const inc = heap.incremental.?;
    try meta.u32_(@intCast(registry.by_index.items.len));
    for (registry.by_index.items) |entry| {
        try meta.bytes(entry.path);
        const uncommitted_effects = entry.effect_group != 0 and !entry.demanded;
        const resolved = entry.future.stateField(.monotonic) == .resolved and !uncommitted_effects;
        try meta.u8_(@intFromBool(resolved));
        if (!resolved) continue;
        try meta.u8_(@intFromBool(entry.demanded));
        try meta.u64_(entry.result.bits);
        try meta.u64_(entry.footprint);
        try meta.u32_(inc.entryLevel(entry.index));
        try meta.u32_(@intCast(entry.edges.len));
        for (entry.edges) |edge| {
            const reencoded: u64 = switch (inc_rt.decodeEdge(edge)) {
                .thunk => |dep| blk: {
                    const tail_is_free = dep.id >= base_objects_count and dep.id < live_n and tail_free.isSet(dep.id - base_objects_count);
                    if (dep.id < live_n and !tail_is_free and
                        (inc.gens[dep.id] & ((1 << 30) - 1)) == dep.gen and heap.rawObject(dep.id).tag() == .thunk)
                        break :blk inc_rt.thunkEdge(dep.id, 0);
                    break :blk dead_edge;
                },
                else => edge,
            };
            try meta.u64_(reencoded);
        }
    }
}

pub fn writeInputs(meta: *MetaOut, inputs: *incremental_mod.Inputs) !void {
    try meta.u32_(@intCast(inputs.list.items.len));
    for (inputs.list.items) |input| {
        try meta.bytes(input.path);
        try meta.u8_(input.observed);
        try meta.raw(u64, &input.fingerprints);
    }
}

pub fn writeDerivations(meta: *MetaOut, registry: *store_domain.derivation.Registry) !void {
    registry.mu.lock();
    defer registry.mu.unlock();
    try meta.u32_(registry.records.count());
    var it = registry.records.iterator();
    while (it.next()) |kv| {
        try meta.bytes(kv.key_ptr.*);
        const record = kv.value_ptr.*;
        switch (record.hash_modulo) {
            .drv => |hash| {
                try meta.u8_(0);
                try meta.bytes(hash);
            },
            .outputs => |outputs| {
                try meta.u8_(1);
                try meta.u32_(@intCast(outputs.len));
                for (outputs) |out| {
                    try meta.bytes(out.output);
                    try meta.bytes(out.hash);
                }
            },
        }
        try meta.u32_(@intCast(record.outputs.len));
        for (record.outputs) |name| try meta.bytes(name);
    }
}

// --- load -------------------------------------------------------------------

pub const LoadResult = enum { loaded, absent, mismatch };

/// Map the heap image at `path` directly into a freshly initialized incremental
/// `engine` via `MAP_PRIVATE`. Retains the file mapping on `engine.image_mapping`
/// until `lifecycle.destroy` tears down every store borrowing from it.
pub fn load(engine: *Engine, io: std.Io, path: []const u8, key_text: []const u8) !LoadResult {
    const prof = profEnabled();
    const t0 = if (prof) nowNs() else 0;
    if (lockImage(path, .shared)) |lock| {
        _ = sys.close(lock);
    } else |_| {}
    const t_lock = if (prof) nowNs() else 0;
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return err,
    };
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size < @sizeOf(FileHeader) + @sizeOf(FileFooter)) return .mismatch;

    const mapped = try std.posix.mmap(
        null,
        size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE },
        file.handle,
        0,
    );
    var adopted = false;
    defer if (!adopted) std.posix.munmap(mapped);

    const t_map = if (prof) nowNs() else 0;
    var header: FileHeader = undefined;
    @memcpy(std.mem.asBytes(&header), mapped[0..@sizeOf(FileHeader)]);
    if (!std.mem.eql(u8, &header.magic, &magic)) return .mismatch;
    if (header.version != format_version) return .mismatch;
    if (header.file_size != size) return .mismatch;
    if (header.meta_offset < page_size or header.meta_offset > size) return .mismatch;
    if (header.meta_len > size - header.meta_offset) return .mismatch;
    if (header.meta_offset + header.meta_len + @sizeOf(FileFooter) != size) return .mismatch;

    var footer: FileFooter = undefined;
    @memcpy(std.mem.asBytes(&footer), mapped[size - @sizeOf(FileFooter) ..][0..@sizeOf(FileFooter)]);
    if (footer.cookie != header.cookie or !std.mem.eql(u8, &footer.magic, &footer_magic)) return .mismatch;

    const meta_slice = mapped[@intCast(header.meta_offset)..][0..@intCast(header.meta_len)];
    if (base_mod.XxHash3.hash(checksum_seed, meta_slice) != header.meta_checksum) return .mismatch;
    const t_ck = if (prof) nowNs() else 0;
    if (prof) std.debug.print("inc-prof load: size={d:.2}MB lock={d:.1}ms mmap={d:.2}ms meta_ck={d:.2}ms (meta={d:.2}MB)\n", .{
        @as(f64, @floatFromInt(size)) / (1024.0 * 1024.0),
        ms(t_lock - t0),
        ms(t_map - t_lock),
        ms(t_ck - t_map),
        @as(f64, @floatFromInt(header.meta_len)) / (1024.0 * 1024.0),
    });

    var in: MetaIn = .{ .data = meta_slice };
    const stored_key = in.bytes() catch return .mismatch;
    if (!std.mem.eql(u8, stored_key, key_text)) return .mismatch;

    // Attach the mapping before mutating engine tables so even if a partial
    // load fails mid-way, `engine.deinit()` unmaps it AFTER any mapped tables.
    engine.image_mapping = mapped;
    adopted = true;

    const base = try engine.allocator.create(BaseLayout);
    base.* = .{ .cookie = header.cookie };
    engine.image_base = base;

    var maybe_delta = image_delta.openVerifiedDelta(engine.allocator, io, path, header.cookie, key_text);
    defer if (maybe_delta) |*d| d.deinit();

    readAll(engine, &in, file.handle, mapped, base, maybe_delta != null) catch |err| switch (err) {
        error.ImageMismatch, error.ImageCorrupt, error.InvalidInternImage, error.InvalidMapping => return .mismatch,
        else => return err,
    };
    if (maybe_delta) |*d| {
        image_delta.applyDelta(engine, base, d) catch |err| switch (err) {
            error.ImageMismatch, error.ImageCorrupt, error.InvalidMapping => return .mismatch,
            else => return err,
        };
    } else {
        if (in.at != meta_slice.len) return .mismatch;
    }
    return .loaded;
}

fn readAll(engine: *Engine, in: *MetaIn, fd: std.posix.fd_t, mapped: []u8, base: *BaseLayout, has_delta: bool) !void {
    const prof = profEnabled();
    var t_prev = if (prof) nowNs() else 0;
    const mark = struct {
        fn log(enabled: bool, name: []const u8, prev_t: *u64) void {
            if (!enabled) return;
            const t = nowNs();
            std.debug.print("inc-prof load.{s}: {d:.2} ms\n", .{ name, ms(t - prev_t.*) });
            prev_t.* = t;
        }
    }.log;

    try readIntern(in, engine.allocator, &engine.intern, fd, mapped, base);
    mark(prof, "intern", &t_prev);
    try readNames(in, engine.allocator, &engine.registry.name_tree, fd, mapped, base);
    mark(prof, "names", &t_prev);
    try readDeferred(engine, in, mapped, base);
    mark(prof, "deferred", &t_prev);
    try readChunks(in, &engine.registry, mapped, base);
    engine.collection.chunks_scanned = engine.registry.count();
    mark(prof, "chunks", &t_prev);
    try readHeap(in, &engine.heap, fd, mapped, base);
    mark(prof, "heap", &t_prev);
    const builtins_bits = try in.u64_();
    if (builtins_bits == 0) return error.ImageCorrupt;
    engine.image_builtins = .{ .bits = builtins_bits };
    try readIncremental(in, &engine.heap, fd, mapped, base);
    mark(prof, "inc", &t_prev);
    if (has_delta) {
        // Delta carries the authoritative post-edit imports, inputs, and derivations.
        return;
    }
    try readImports(in, engine);
    base.imports_count = @intCast(engine.sources.imports.by_index.items.len);
    mark(prof, "imports", &t_prev);
    try readInputs(in, engine.incremental_inputs.?);
    base.inputs_count = @intCast(engine.incremental_inputs.?.count());
    mark(prof, "inputs", &t_prev);
    const rev = &engine.heap.incremental.?.base_reverse;
    if (engine.sources.imports.by_index.items.len != rev.entries or engine.incremental_inputs.?.count() != rev.inputs)
        return error.ImageCorrupt;
    try readDerivations(in, &engine.store.realization.registry);
    mark(prof, "derivations", &t_prev);
    engine.image_bootstrap_end = engine.heap.collection.bootstrap_end;
}

fn readSegmentInfos(in: *MetaIn, comptime Store: type, buf: *[Store.segment_count]Store.SegmentMapInfo) Error![]const Store.SegmentMapInfo {
    const count = try in.u32_();
    if (count > Store.segment_count) return error.ImageCorrupt;
    try in.rawInto(Store.SegmentMapInfo, buf[0..count]);
    return buf[0..count];
}

fn readIntern(in: *MetaIn, allocator: std.mem.Allocator, intern: *InternTable, fd: std.posix.fd_t, mapped: []u8, base: *BaseLayout) !void {
    _ = allocator;
    const entries_count = try in.u32_();
    var entry_segs_buf: [runtime.intern.EntryStore.segment_count]runtime.intern.EntryStore.SegmentMapInfo = undefined;
    const entry_segs = try readSegmentInfos(in, runtime.intern.EntryStore, &entry_segs_buf);

    const data_count = try in.u32_();
    var data_segs_buf: [runtime.intern.ByteStore.segment_count]runtime.intern.ByteStore.SegmentMapInfo = undefined;
    const data_segs = try readSegmentInfos(in, runtime.intern.ByteStore, &data_segs_buf);

    const base_count = try in.u32_();
    const lookup_slots: usize = @intCast(try in.u64_());
    const lookup_off = try in.u64_();
    const base_lookup = try mappedSlice(runtime.intern.BaseSlot, mapped, lookup_off, lookup_slots);

    try intern.restoreMapped(entries_count, data_count, base_count, base_lookup, fd, mapped, entry_segs, data_segs);
    base.intern_entries_count = entries_count;
}

fn readNames(in: *MetaIn, allocator: std.mem.Allocator, tree: *NameTree, fd: std.posix.fd_t, mapped: []u8, base: *BaseLayout) !void {
    const n = try in.u32_();
    var segs_buf: [NameTree.Store.segment_count]NameTree.Store.SegmentMapInfo = undefined;
    const segs = try readSegmentInfos(in, NameTree.Store, &segs_buf);
    try tree.restoreMapped(allocator, n, fd, mapped, segs);
    base.names_count = n;
}

fn readDeferred(engine: *Engine, in: *MetaIn, mapped: []u8, base: *BaseLayout) !void {
    const table = &engine.compilation.deferred_table;
    const n = try in.u32_();
    base.deferred_count = n;
    if (n == 0) return;

    const rec_len: usize = @intCast(try in.u64_());
    const rec_off = try in.u64_();
    if (rec_len != n) return error.ImageCorrupt;
    const src_meta_len: usize = @intCast(try in.u64_());
    const src_meta_off = try in.u64_();
    const src_blob_len: usize = @intCast(try in.u64_());
    const src_blob_off = try in.u64_();
    const path_meta_len: usize = @intCast(try in.u64_());
    const path_meta_off = try in.u64_();
    const path_blob_len: usize = @intCast(try in.u64_());
    const path_blob_off = try in.u64_();
    const scope_meta_len: usize = @intCast(try in.u64_());
    const scope_meta_off = try in.u64_();
    const caps_len: usize = @intCast(try in.u64_());
    const caps_off = try in.u64_();
    const cap_names_len: usize = @intCast(try in.u64_());
    const cap_names_off = try in.u64_();

    try table.restoreMapped(.{
        .records = try mappedSlice(deferred_table.Table.DeferredRecord, mapped, rec_off, rec_len),
        .sources_meta = try mappedSlice(deferred_table.Table.Span32, mapped, src_meta_off, src_meta_len),
        .sources_blob = try mappedBytes(mapped, src_blob_off, src_blob_len),
        .paths_meta = try mappedSlice(deferred_table.Table.Span32, mapped, path_meta_off, path_meta_len),
        .paths_blob = try mappedBytes(mapped, path_blob_off, path_blob_len),
        .scopes_meta = try mappedSlice(deferred_table.Table.ScopeSpan, mapped, scope_meta_off, scope_meta_len),
        .caps = try mappedSlice(deferred_table.Table.CapRecord, mapped, caps_off, caps_len),
        .cap_names_blob = try mappedBytes(mapped, cap_names_off, cap_names_len),
        .policy = engine.policy,
    });
}

fn readChunks(in: *MetaIn, registry: *ChunkRegistry, mapped: []u8, base: *BaseLayout) !void {
    const n = try in.u32_();
    base.chunks_count = n;
    const rec_off = try in.u64_();
    const blob_len: usize = @intCast(try in.u64_());
    const blob_off = try in.u64_();
    const dedup_len: usize = @intCast(try in.u64_());
    const dedup_off = try in.u64_();
    const heap_const_len: usize = @intCast(try in.u64_());
    const heap_const_off = try in.u64_();

    const records = try mappedSlice(ChunkRegistry.ChunkRecord, mapped, rec_off, n);
    const blob = try mappedBytes(mapped, blob_off, blob_len);
    const dedup = try mappedSlice(ChunkRegistry.BaseDedupSlot, mapped, dedup_off, dedup_len);
    const heap_consts = try mappedSlice(types.ChunkId, mapped, heap_const_off, heap_const_len);
    try registry.restoreMapped(records, blob, dedup, heap_consts);
}

fn readHeap(in: *MetaIn, heap: *ObjectHeap, fd: std.posix.fd_t, mapped: []u8, base: *BaseLayout) !void {
    const n = try in.u32_();
    const objects_off = try in.u64_();
    if (heap.objectCount() != 0) return error.ImageMismatch;
    try heap.mapObjectsFromFile(fd, objects_off, mapped.len, n);
    base.objects_count = n;
    base.objects_mapped_bytes = if (n > 0) std.mem.alignForward(usize, @as(usize, n) * @sizeOf(Object), page_size) else 0;

    inline for (heap_mod.range_stores, 0..) |row, si| {
        const store = &@field(heap, row.store);
        if (store.count() != 0) return error.ImageMismatch;
        const count = try in.u32_();
        var segs_buf: [row.Store.segment_count]row.Store.SegmentMapInfo = undefined;
        const segs = try readSegmentInfos(in, row.Store, &segs_buf);
        for (segs) |info| {
            try store.mapSegmentFromFile(heap.allocator, fd, mapped, info);
            const is_mapped = row.Store.canMapSegment(info.segment);
            base.range_segs[si][info.segment] = .{
                .present = true,
                .mapped = is_mapped,
                .len_slots = info.len_slots,
                .p1_mapped_bytes = if (is_mapped and info.len_slots > 0) std.mem.alignForward(usize, @as(usize, info.len_slots) * @sizeOf(row.Store.Elem), page_size) else 0,
                .p2_mapped_bytes = if (comptime row.Store.has_second)
                    (if (is_mapped and info.len_slots > 0) std.mem.alignForward(usize, @as(usize, info.len_slots) * @sizeOf(row.Store.Paired), page_size) else 0)
                else
                    0,
            };
        }
        store.setLoadedCount(count);
        base.range_counts[si] = count;
    }

    const free_objects_len: usize = @intCast(try in.u64_());
    const free_objects_off = try in.u64_();
    const free_objects = try mappedSlice(types.ObjectId, mapped, free_objects_off, free_objects_len);

    var free_ranges: [heap_mod.range_stores.len][]const ObjectHeap.DeferredFreeRange = @splat(&.{});
    inline for (heap_mod.range_stores, 0..) |_, i| {
        const range_len: usize = @intCast(try in.u64_());
        const range_off = try in.u64_();
        free_ranges[i] = try mappedSlice(ObjectHeap.DeferredFreeRange, mapped, range_off, range_len);
    }
    heap.setDeferredFreeLists(free_objects, free_ranges);

    const empty_list = try in.u32_();
    const empty_attrs = try in.u32_();
    heap.empty_list_id = if (empty_list == std.math.maxInt(u32)) null else empty_list;
    heap.empty_attrs_id = if (empty_attrs == std.math.maxInt(u32)) null else empty_attrs;
    heap.collection.bootstrap_end = try in.u32_();
    heap.collection.alloc_since_gc.store(try in.u64_(), .monotonic);

    try readPlainSegments(in, heap.allocator, shapes_mod.EntryStore, &heap.shapes.entries, fd, mapped, &base.shape_entries_count, &base.shape_entries_segs);
    try readPlainSegments(in, heap.allocator, shapes_mod.NameStore, &heap.shapes.names, fd, mapped, &base.shape_names_count, &base.shape_names_segs);
    heap.shapes.noteImageLoaded();
}

fn readPlainSegments(
    in: *MetaIn,
    allocator: std.mem.Allocator,
    comptime Store: type,
    store: *Store,
    fd: std.posix.fd_t,
    mapped: []u8,
    out_count: *u32,
    out_segs: *[32]BaseSegLayout,
) !void {
    if (store.count() != 0) return error.ImageMismatch;
    const count = try in.u32_();
    var segs_buf: [Store.segment_count]Store.SegmentMapInfo = undefined;
    const segs = try readSegmentInfos(in, Store, &segs_buf);
    for (segs) |info| {
        try store.mapSegmentFromFile(allocator, fd, mapped, info);
        const is_mapped = Store.canMapSegment(info.segment);
        out_segs[info.segment] = .{
            .present = true,
            .mapped = is_mapped,
            .len_slots = info.len_slots,
            .p1_mapped_bytes = if (is_mapped and info.len_slots > 0) std.mem.alignForward(usize, @as(usize, info.len_slots) * @sizeOf(Store.Elem), page_size) else 0,
            .p2_mapped_bytes = 0,
        };
    }
    store.setLoadedCount(count);
    out_count.* = count;
}

fn readIncremental(in: *MetaIn, heap: *ObjectHeap, fd: std.posix.fd_t, mapped: []u8, base: *BaseLayout) !void {
    const inc = heap.incremental orelse return error.ImageMismatch;
    const count = heap.objectCount();
    const n = try in.u32_();
    if (n > count) return error.ImageCorrupt;

    const fp_off = try in.u64_();
    const names_off = try in.u64_();
    const sigs_off = try in.u64_();
    const levels_off = try in.u64_();
    const saved_off = try in.u64_();
    const edge_refs_off = try in.u64_();
    const edges_seg = try in.u32_();
    const total_edges = try in.u32_();
    const edges_off = try in.u64_();
    const memo_len: usize = @intCast(try in.u64_());
    const memo_count: usize = @intCast(try in.u64_());
    const memo_off = try in.u64_();
    const strings_len: usize = @intCast(try in.u64_());
    const strings_count: usize = @intCast(try in.u64_());
    const strings_off = try in.u64_();
    const rev_thunks = try in.u32_();
    const rev_entries = try in.u32_();
    const rev_inputs = try in.u32_();
    const rev_offsets_len: usize = @intCast(try in.u64_());
    const rev_offsets_off = try in.u64_();
    const rev_sources_len: usize = @intCast(try in.u64_());
    const rev_sources_off = try in.u64_();
    const rev_source_names_len: usize = @intCast(try in.u64_());
    const rev_source_names_off = try in.u64_();

    try inc_rt.Tables.mapSliceFromFile(u64, inc.footprints, fd, fp_off, mapped.len, n);
    try inc_rt.Tables.mapSliceFromFile(u64, inc.names, fd, names_off, mapped.len, n);
    try inc_rt.Tables.mapSliceFromFile(u64, inc.sigs, fd, sigs_off, mapped.len, n);
    try inc_rt.Tables.mapSliceFromFile(u32, inc.levels, fd, levels_off, mapped.len, n);
    try inc_rt.Tables.mapSliceFromFile(inc_rt.Saved, inc.saved, fd, saved_off, mapped.len, n);
    try inc_rt.Tables.mapSliceFromFile(inc_rt.EdgeRef, inc.edge_refs, fd, edge_refs_off, mapped.len, n);

    base.inc_count = n;
    base.inc_mapped_bytes = .{
        if (n > 0) std.mem.alignForward(usize, @as(usize, n) * @sizeOf(u64), page_size) else 0,
        if (n > 0) std.mem.alignForward(usize, @as(usize, n) * @sizeOf(u64), page_size) else 0,
        if (n > 0) std.mem.alignForward(usize, @as(usize, n) * @sizeOf(u64), page_size) else 0,
        if (n > 0) std.mem.alignForward(usize, @as(usize, n) * @sizeOf(u32), page_size) else 0,
        if (n > 0) std.mem.alignForward(usize, @as(usize, n) * @sizeOf(inc_rt.Saved), page_size) else 0,
        if (n > 0) std.mem.alignForward(usize, @as(usize, n) * @sizeOf(inc_rt.EdgeRef), page_size) else 0,
    };
    base.edges_seg = edges_seg;
    base.edges_len = total_edges;

    if (total_edges != 0) {
        try inc.edges.mapSegmentFromFile(heap.allocator, fd, mapped, .{
            .segment = edges_seg,
            .len_slots = total_edges,
            .p1_off = edges_off,
            .p2_off = 0,
        });
        inc.edges.setLoadedCursor(edges_seg, total_edges);
    }

    if (memo_len != 0) {
        const memo_slots = try mappedSlice(std.atomic.Value(u64), mapped, memo_off, memo_len);
        inc.memo = try inc_rt.Index.fromBorrowed(memo_slots, memo_count);
    }
    if (strings_len != 0) {
        const string_slots = try mappedSlice(std.atomic.Value(u64), mapped, strings_off, strings_len);
        inc.strings = try inc_rt.Index.fromBorrowed(string_slots, strings_count);
    }

    const expected_offsets = @as(usize, rev_thunks) + rev_entries + rev_inputs + 1;
    if (rev_thunks != n or rev_offsets_len != expected_offsets) return error.ImageCorrupt;
    if (rev_source_names_len != 0 and rev_source_names_len != rev_sources_len) return error.ImageCorrupt;
    const rev_offsets = try mappedSlice(u32, mapped, rev_offsets_off, rev_offsets_len);
    const rev_sources = try mappedSlice(u32, mapped, rev_sources_off, rev_sources_len);
    const rev_source_names = try mappedSlice(u32, mapped, rev_source_names_off, rev_source_names_len);
    if (rev_offsets.len == 0 or rev_offsets[rev_offsets.len - 1] != rev_sources.len) return error.ImageCorrupt;
    inc.base_reverse = .{
        .thunks = rev_thunks,
        .entries = rev_entries,
        .inputs = rev_inputs,
        .offsets = rev_offsets,
        .sources = rev_sources,
        .source_names = rev_source_names,
        .source_gens = &.{},
        .borrowed = true,
    };

    const gc_epoch = heap.collection.report.collections.load(.monotonic);
    inc.memo_built = true;
    inc.memo_overlay_mode = true;
    inc.memo_gc_epoch = gc_epoch;
    inc.memo_count = n;
    inc.base_reverse_valid = true;
    inc.base_reverse_gc_epoch = gc_epoch;
    inc.base_reverse_thunks = rev_thunks;
    inc.base_reverse_entries = rev_entries;
}

pub fn readImports(in: *MetaIn, engine: *Engine) !void {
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
        if (entry.demanded) entry.imported.store(true, .monotonic);
        entry.result = .{ .bits = try in.u64_() };
        entry.footprint = try in.u64_();
        try engine.heap.incremental.?.setEntryLevel(engine.allocator, entry.index, try in.u32_());
        try readEdges(in, engine.allocator, &scratch);
        entry.edges = try engine.allocator.dupe(u64, scratch.items);
        entry.future = future_mod.Future.initResolved();
    }
}

pub fn readInputs(in: *MetaIn, inputs: *incremental_mod.Inputs) !void {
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

pub fn readDerivations(in: *MetaIn, registry: *store_domain.derivation.Registry) !void {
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
