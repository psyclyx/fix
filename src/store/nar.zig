//! Minimal NAR serialization for hashing and adding source paths.

const std = @import("std");
const FileCache = @import("file_cache.zig").FileCache;

pub const Filter = struct {
    context: *anyopaque,
    accept: *const fn (context: *anyopaque, path: []const u8, kind: FileCache.FileKind) anyerror!bool,
};

/// Out-parameter for `serialize`: when serialization aborts on a file whose
/// type NAR cannot represent (fifo/socket/device — anything reported as
/// `.unknown`), the offending path is recorded here so callers can build the
/// Nix-style `file '<path>' has an unsupported type` diagnostic. `path` is
/// allocated with the serializer's allocator; the caller owns and frees it.
pub const Unsupported = struct {
    path: ?[]u8 = null,

    pub fn deinit(self: *Unsupported, allocator: std.mem.Allocator) void {
        if (self.path) |p| allocator.free(p);
        self.path = null;
    }
};

/// Serialize `path` to a NAR byte stream (`nix-archive-1` format), applying
/// `filter` to directory descent. Caller owns the returned buffer. The whole
/// archive is held, so this is for tests and small known trees; ingestion
/// uses `ingest`, which keeps the bytes only up to a limit.
pub fn serialize(allocator: std.mem.Allocator, files: *FileCache, path: []const u8, filter: ?Filter) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try writeArchive(.{ .allocator = allocator, .files = files, .filter = filter }, &out.writer, path);
    return out.toOwnedSlice();
}

const Sha256 = @import("base").sha256.Sha256;
pub const Digest = [Sha256.digest_length]u8;

/// One NAR walk: where it reads from and how. `chunk` is scratch for files
/// streamed through (allocated on the first one, freed by `writeArchive`).
const Walk = struct {
    allocator: std.mem.Allocator,
    files: *FileCache,
    filter: ?Filter = null,
    unsupported: ?*Unsupported = null,
    contents: FileCache.ContentsPolicy = .cache,
    chunk: ?[]u8 = null,

    fn streamChunk(self: *Walk) ![]u8 {
        if (self.chunk) |chunk| return chunk;
        // Heap, not stack: walks run on fibers' small stacks.
        const chunk = try self.allocator.alloc(u8, FileCache.stream_chunk_bytes);
        self.chunk = chunk;
        return chunk;
    }
};

fn writeArchive(walk_init: Walk, writer: *std.Io.Writer, path: []const u8) !void {
    var walk = walk_init;
    defer if (walk.chunk) |chunk| walk.allocator.free(chunk);
    try writeString(writer, "nix-archive-1");
    // Nix resolves the *root* source object before serializing: a top-level
    // symlink is followed to its target, which is then dumped as that target's
    // type (e.g. a directory). Only the root is resolved — symlinks encountered
    // as directory entries are still serialized as symlink nodes (below).
    const root = try resolveRootSymlink(walk.allocator, walk.files, path);
    defer walk.allocator.free(root);
    try writeNode(&walk, writer, root);
}

/// A source tree's NAR hash, and the NAR itself when it was small enough to
/// keep (`retain_limit`). The archive is hashed as it is produced, so a tree
/// of any size costs at most `retain_limit` plus the walk's scratch.
pub const Ingested = struct {
    digest: Digest,
    /// The whole archive, when it was at most `retain_limit` bytes; owned by
    /// the allocator given to `ingest`.
    bytes: ?[]u8,
    size: u64,
};

/// Hash `path`'s NAR under `filter`, keeping the archive only while it stays
/// within `retain_limit` bytes. Records the offending path into
/// `unsupported` (when non-null) on `error.UnsupportedPathType`.
pub fn ingest(
    allocator: std.mem.Allocator,
    files: *FileCache,
    path: []const u8,
    filter: ?Filter,
    unsupported: ?*Unsupported,
    retain_limit: usize,
) !Ingested {
    var sink: RetainingHasher = .{ .allocator = allocator, .limit = retain_limit, .hasher = .init(.{}) };
    defer sink.deinit();
    writeArchive(.{ .allocator = allocator, .files = files, .filter = filter, .unsupported = unsupported }, &sink.writer, path) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory, // the only way the sink fails
        else => |e| return e,
    };
    return sink.finish();
}

/// A `Writer` that SHA-256s everything written and keeps it in one growing
/// buffer until it would pass `limit`; from then on it hashes through a
/// fixed buffer and keeps nothing. A kept archive is hashed once at the end,
/// as one contiguous slice, which keeps small-tree ingestion as cheap as
/// serializing then hashing.
const RetainingHasher = struct {
    allocator: std.mem.Allocator,
    limit: usize,
    // No default: `Sha256.init` probes CPU support at runtime, which a
    // comptime field default cannot do (release builds reject it).
    hasher: Sha256,
    spilled: bool = false,
    /// Bytes already hashed (and dropped) since spilling.
    hashed: u64 = 0,
    writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

    const spill_buffer_bytes = 64 * 1024;

    fn deinit(self: *RetainingHasher) void {
        if (self.writer.buffer.len != 0) self.allocator.free(self.writer.buffer);
        self.writer.buffer = &.{};
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *RetainingHasher = @alignCast(@fieldParentPtr("writer", w));
        if (!self.spilled) {
            var want: usize = w.end;
            for (data[0 .. data.len - 1]) |slice| want += slice.len;
            want += data[data.len - 1].len * splat;
            if (want <= self.limit) {
                // Grow (amortized) and let the writer copy into the space.
                const capacity = @min(self.limit, @max(want, w.buffer.len * 2, 4096));
                self.grow(capacity) catch return error.WriteFailed;
                return 0;
            }
            // Past the limit: hash what was kept, then keep nothing.
            self.hasher.update(w.buffered());
            self.hashed = w.end;
            w.end = 0;
            self.spilled = true;
            if (w.buffer.len < spill_buffer_bytes) self.grow(spill_buffer_bytes) catch return error.WriteFailed;
            return 0;
        }
        self.hasher.update(w.buffered());
        self.hashed += w.end;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            self.hasher.update(slice);
            n += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| self.hasher.update(pattern);
        n += pattern.len * splat;
        self.hashed += n;
        return n;
    }

    fn grow(self: *RetainingHasher, capacity: usize) !void {
        const w = &self.writer;
        if (capacity <= w.buffer.len) return;
        if (w.buffer.len == 0) {
            w.buffer = try self.allocator.alloc(u8, capacity);
            return;
        }
        if (self.allocator.remap(w.buffer, capacity)) |grown| {
            w.buffer = grown;
            return;
        }
        const grown = try self.allocator.alloc(u8, capacity);
        @memcpy(grown[0..w.end], w.buffer[0..w.end]);
        self.allocator.free(w.buffer);
        w.buffer = grown;
    }

    fn finish(self: *RetainingHasher) !Ingested {
        const w = &self.writer;
        var digest: Digest = undefined;
        if (self.spilled) {
            self.hasher.update(w.buffered());
            const size = self.hashed + w.end;
            w.end = 0;
            self.hasher.final(&digest);
            return .{ .digest = digest, .bytes = null, .size = size };
        }
        const kept = w.buffer[0..w.end];
        Sha256.hash(kept, &digest, .{});
        // Hand the buffer over, trimmed to the archive (never empty: it
        // starts with the `nix-archive-1` magic).
        std.debug.assert(kept.len > 0);
        const owned: []u8 = if (kept.len == w.buffer.len)
            w.buffer
        else if (self.allocator.remap(w.buffer, kept.len)) |trimmed|
            trimmed
        else blk: {
            const copy = try self.allocator.dupe(u8, kept);
            self.allocator.free(w.buffer);
            break :blk copy;
        };
        w.buffer = &.{};
        w.end = 0;
        return .{ .digest = digest, .bytes = owned, .size = owned.len };
    }
};

/// What it takes to serialize an ingested tree again, to add it to the store
/// when its NAR was too big to keep: the root, the entries its filter turned
/// down (a Nix predicate can't be re-run from a store worker, and its
/// verdicts are part of what was hashed), and the NAR hash it must still
/// have. Nix's addToStore likewise dumps the path to the daemon's sink a
/// second time.
pub const Replay = struct {
    allocator: std.mem.Allocator,
    files: *FileCache,
    root: []u8,
    /// Absolute paths the ingest filter rejected; null for an unfiltered tree.
    rejected: ?std.StringHashMapUnmanaged(void),
    digest: Digest,

    /// Takes ownership of `rejected` (keys included) on success.
    pub fn init(
        allocator: std.mem.Allocator,
        files: *FileCache,
        root: []const u8,
        rejected: ?std.StringHashMapUnmanaged(void),
        digest: Digest,
    ) !Replay {
        return .{
            .allocator = allocator,
            .files = files,
            .root = try allocator.dupe(u8, root),
            .rejected = rejected,
            .digest = digest,
        };
    }

    pub fn deinit(self: *Replay) void {
        self.allocator.free(self.root);
        if (self.rejected) |*rejected| freeRejected(self.allocator, rejected);
        self.* = undefined;
    }

    /// Serialize the tree to `writer` again, straight from the host (nothing
    /// is cached or noted for incremental evaluation: it was observed when it
    /// was hashed). Fails with `error.SourceChangedWhileAdding` when the NAR
    /// no longer has the hash it was ingested with, before `writer` is
    /// flushed: a buffered consumer that holds its tail back until the
    /// producer returns never delivers the changed archive whole.
    pub fn write(self: *const Replay, writer: *std.Io.Writer) !void {
        const previous = FileCache.suppressObservation();
        defer FileCache.restoreObservation(previous);
        var hashed = writer.hashed(Sha256.init(.{}), &.{});
        var context: RejectedContext = .{ .rejected = if (self.rejected) |*r| r else null };
        const filter: ?Filter = if (self.rejected != null) .{ .context = &context, .accept = RejectedContext.accept } else null;
        try writeArchive(.{
            .allocator = self.allocator,
            .files = self.files,
            .filter = filter,
            .contents = .transient,
        }, &hashed.writer, self.root);
        try hashed.writer.flush();
        var digest: Digest = undefined;
        hashed.hasher.final(&digest);
        if (!std.mem.eql(u8, &digest, &self.digest)) return error.SourceChangedWhileAdding;
    }

    const RejectedContext = struct {
        rejected: ?*const std.StringHashMapUnmanaged(void),

        fn accept(context: *anyopaque, path: []const u8, _: FileCache.FileKind) anyerror!bool {
            const self: *RejectedContext = @ptrCast(@alignCast(context));
            return !self.rejected.?.contains(path);
        }
    };
};

/// Wraps an ingest filter to remember what it rejected, for a `Replay`.
pub const RejectLog = struct {
    allocator: std.mem.Allocator,
    inner: Filter,
    rejected: std.StringHashMapUnmanaged(void) = .empty,

    pub fn filter(self: *RejectLog) Filter {
        return .{ .context = self, .accept = accept };
    }

    /// Hand the recorded set over (the log is left empty).
    pub fn take(self: *RejectLog) std.StringHashMapUnmanaged(void) {
        const taken = self.rejected;
        self.rejected = .empty;
        return taken;
    }

    pub fn deinit(self: *RejectLog) void {
        freeRejected(self.allocator, &self.rejected);
    }

    fn accept(context: *anyopaque, path: []const u8, kind: FileCache.FileKind) anyerror!bool {
        const self: *RejectLog = @ptrCast(@alignCast(context));
        if (try self.inner.accept(self.inner.context, path, kind)) return true;
        const slot = try self.rejected.getOrPut(self.allocator, path);
        if (!slot.found_existing) {
            slot.key_ptr.* = self.allocator.dupe(u8, path) catch |err| {
                _ = self.rejected.remove(path);
                return err;
            };
        }
        return false;
    }
};

fn freeRejected(allocator: std.mem.Allocator, rejected: *std.StringHashMapUnmanaged(void)) void {
    var keys = rejected.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    rejected.deinit(allocator);
}

/// Follow a chain of symlinks at the *root* of a source path, returning the
/// resolved path (caller owns it). Matches Nix: the top-level object of a
/// `filterSource`/`builtins.path`/path-coercion ingest is resolved before
/// serialization, while nested symlinks are left alone. A non-symlink root, a
/// broken/dangling chain, or a symlink cycle falls back to the original path
/// (so a dangling root still serializes as a symlink node, as before).
fn resolveRootSymlink(allocator: std.mem.Allocator, files: *FileCache, path: []const u8) ![]u8 {
    const kind = files.fileType(path) catch return allocator.dupe(u8, path);
    if (kind != .symlink) return allocator.dupe(u8, path);

    var current = try allocator.dupe(u8, path);
    errdefer allocator.free(current);
    var depth: usize = 0;
    while (depth < 256) : (depth += 1) {
        const cur_kind = files.fileType(current) catch {
            // Allocate the fallback before freeing `current`: if the dupe fails,
            // `errdefer allocator.free(current)` must be the only free of it.
            const fallback = try allocator.dupe(u8, path);
            allocator.free(current);
            return fallback;
        };
        if (cur_kind != .symlink) return current;
        const target = try files.readLink(allocator, current);
        defer allocator.free(target);
        const dir = std.fs.path.dirname(current) orelse "/";
        const next = try std.fs.path.resolve(allocator, &.{ dir, target });
        allocator.free(current);
        current = next;
    }
    // Symlink cycle: give up and serialize the original as a symlink node.
    // Allocate the fallback before freeing `current` so an allocation failure
    // leaves exactly one owner for `errdefer` to free.
    const fallback = try allocator.dupe(u8, path);
    allocator.free(current);
    return fallback;
}

pub fn hashPath(allocator: std.mem.Allocator, files: *FileCache, path: []const u8) ![]u8 {
    return hashPathFiltered(allocator, files, path, null);
}

pub fn hashPathFiltered(allocator: std.mem.Allocator, files: *FileCache, path: []const u8, filter: ?Filter) ![]u8 {
    const digest = try hashPathDigestFiltered(allocator, files, path, filter);
    const encoded = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &encoded);
}

/// SHA-256 of a canonical NAR stream, produced incrementally. Traversal still
/// allocates bounded path/sort scratch, but never retains the archive payload.
pub fn hashPathDigest(allocator: std.mem.Allocator, files: *FileCache, path: []const u8) ![std.crypto.hash.sha2.Sha256.digest_length]u8 {
    return hashPathDigestFiltered(allocator, files, path, null);
}

pub fn hashPathDigestFiltered(
    allocator: std.mem.Allocator,
    files: *FileCache,
    path: []const u8,
    filter: ?Filter,
) !Digest {
    var hashing: std.Io.Writer.Hashing(Sha256) = .initHasher(.init(.{}), &.{});
    try writeArchive(.{ .allocator = allocator, .files = files, .filter = filter }, &hashing.writer, path);
    try hashing.writer.flush();
    var digest: Digest = undefined;
    hashing.hasher.final(&digest);
    return digest;
}

/// Hex sha256 of an already-serialized NAR byte stream (caller owns result).
pub fn hashSerialized(allocator: std.mem.Allocator, nar_bytes: []const u8) ![]u8 {
    var digest: Digest = undefined;
    Sha256.hash(nar_bytes, &digest, .{});
    const encoded = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &encoded);
}

fn writeNode(walk: *Walk, writer: *std.Io.Writer, path: []const u8) !void {
    const allocator = walk.allocator;
    const files = walk.files;
    try writeString(writer, "(");
    switch (try files.fileType(path)) {
        .regular => {
            try writeString(writer, "type");
            try writeString(writer, "regular");
            if (try files.isExecutable(path)) {
                try writeString(writer, "executable");
                try writeString(writer, "");
            }
            try writeString(writer, "contents");
            switch (try files.openContents(path, walk.contents)) {
                .bytes => |bytes| try writeString(writer, bytes),
                // Past `FileCache.stream_min_bytes` (or the ingest cache
                // budget): copied through in chunks, never held whole, so no
                // file or tree is too big to ingest.
                .stream => |stream| {
                    defer stream.close(files.io.?);
                    try writeLength(writer, stream.size);
                    try files.streamContents(path, stream, writer, try walk.streamChunk());
                    try writePadding(writer, stream.size);
                },
            }
        },
        .directory => {
            try writeString(writer, "type");
            try writeString(writer, "directory");
            const entries = try sortedDirEntries(allocator, try files.readDir(path));
            defer allocator.free(entries);
            for (entries) |entry| {
                const child = try std.fs.path.join(allocator, &.{ path, entry.name });
                defer allocator.free(child);
                if (walk.filter) |f| {
                    // Use the stat-accurate type (like Nix's lstat), not the
                    // readdir d_type — they can disagree (DT_UNKNOWN on some
                    // filesystems, or a bind-mounted node), and the type handed
                    // to the filter must match what serialization sees below.
                    const kind = files.fileType(child) catch entry.kind;
                    if (!try f.accept(f.context, child, kind)) continue;
                }
                try writeString(writer, "entry");
                try writeString(writer, "(");
                try writeString(writer, "name");
                try writeString(writer, entry.name);
                try writeString(writer, "node");
                try writeNode(walk, writer, child);
                try writeString(writer, ")");
            }
        },
        .symlink => {
            const target = try files.readLink(allocator, path);
            defer allocator.free(target);
            try writeString(writer, "type");
            try writeString(writer, "symlink");
            try writeString(writer, "target");
            try writeString(writer, target);
        },
        .unknown => {
            if (walk.unsupported) |u| {
                if (u.path == null) u.path = try allocator.dupe(u8, path);
            }
            return error.UnsupportedPathType;
        },
    }
    try writeString(writer, ")");
}

fn writeString(writer: *std.Io.Writer, text: []const u8) !void {
    try writeLength(writer, text.len);
    try writer.writeAll(text);
    try writePadding(writer, text.len);
}

fn writeLength(writer: *std.Io.Writer, len: u64) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, len, .little);
    try writer.writeAll(&bytes);
}

fn writePadding(writer: *std.Io.Writer, len: u64) !void {
    try writer.splatByteAll(0, @intCast((8 - len % 8) % 8));
}

fn sortedDirEntries(allocator: std.mem.Allocator, entries: []const FileCache.DirEntry) ![]FileCache.DirEntry {
    const sorted = try allocator.dupe(FileCache.DirEntry, entries);
    std.mem.sort(FileCache.DirEntry, sorted, {}, struct {
        fn lessThan(_: void, left: FileCache.DirEntry, right: FileCache.DirEntry) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.lessThan);
    return sorted;
}

test "streaming path digest matches retained canonical NAR bytes" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "payload",
        .data = "stream me without retaining a second archive",
    });
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const path = try std.fs.path.resolve(testing.allocator, &.{
        cwd,
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "payload",
    });
    defer testing.allocator.free(path);

    var files = FileCache.init(testing.allocator);
    defer files.deinit();
    files.setIo(testing.io);

    const serialized = try serialize(testing.allocator, &files, path, null);
    defer testing.allocator.free(serialized);
    const retained_hash = try hashSerialized(testing.allocator, serialized);
    defer testing.allocator.free(retained_hash);

    const digest = try hashPathDigest(testing.allocator, &files, path);
    const streaming_hash = std.fmt.bytesToHex(digest, .lower);
    try testing.expectEqualStrings(retained_hash, &streaming_hash);
}

test "a file past the streaming threshold serializes as if read whole" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const size = FileCache.stream_min_bytes + 13;
    {
        var file = try tmp.dir.createFile(testing.io, "big", .{});
        defer file.close(testing.io);
        try file.setLength(testing.io, size);
        try file.writePositionalAll(testing.io, "tail", size - 4);
    }
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "big" });
    defer testing.allocator.free(path);

    var files = FileCache.init(testing.allocator);
    defer files.deinit();
    files.setIo(testing.io);

    const digest = try hashPathDigest(testing.allocator, &files, path);

    const contents = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(contents);
    @memset(contents, 0);
    @memcpy(contents[size - 4 ..], "tail");
    var expected: std.Io.Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    for ([_][]const u8{ "nix-archive-1", "(", "type", "regular", "contents", contents, ")" }) |text|
        try writeString(&expected.writer, text);
    var expected_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    @import("base").sha256.Sha256.hash(expected.written(), &expected_digest, .{});
    try testing.expectEqualSlices(u8, &expected_digest, &digest);

    const serialized = try serialize(testing.allocator, &files, path, null);
    defer testing.allocator.free(serialized);
    try testing.expectEqualSlices(u8, expected.written(), serialized);
}

test "hashing symlinks with a separate scratch allocator does not cross-free into FileCache" {
    const testing = std.testing;
    const ScratchAllocator = @import("base").scratch_alloc.ScratchAllocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "tree", .default_dir);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "tree/a",
        .data = "hello",
    });
    // Short target (<= 16 bytes) exercises ScratchAllocator's 32B minimum size
    // class when a foreign allocation is wrongly freed into it.
    try tmp.dir.symLink(testing.io, "a", "tree/link", .{});
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "tree/z",
        .data = "world",
    });
    // Root symlink exercises `resolveRootSymlink`.
    try tmp.dir.symLink(testing.io, "tree", "root-link", .{});

    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const root_link = try std.fs.path.resolve(testing.allocator, &.{
        cwd,
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "root-link",
    });
    defer testing.allocator.free(root_link);

    var files = FileCache.init(testing.allocator);
    defer files.deinit();
    files.setIo(testing.io);

    var scratch = ScratchAllocator.init(testing.allocator);
    defer scratch.deinit();

    const digest = try hashPathDigest(scratch.allocator(), &files, root_link);
    const expected = try hashPathDigest(testing.allocator, &files, root_link);
    try testing.expectEqualSlices(u8, &expected, &digest);
}
