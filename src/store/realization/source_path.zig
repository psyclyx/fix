//! Source path realization: compute the `/nix/store` path for a filesystem
//! source (by NAR hash) and, when a daemon store is attached to the
//! `RealizationStore`, add the source content there. This is the single
//! ingestion chokepoint for `builtins.path`, `filterSource`, and path
//! coercion (`src = ./.`).

const std = @import("std");
const drv_paths = @import("../derivation.zig").paths;
const RealizationStore = @import("store.zig").RealizationStore;
const FileCache = @import("../file_cache.zig").FileCache;
const nar = @import("../nar.zig");
const path_ops = @import("runtime").paths;
const sync = @import("base").sync;

pub fn storePathForSource(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
) ![]u8 {
    if (!std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    if (isStoreRootPath(path, realization.store_dir)) return allocator.dupe(u8, path);

    return storePathForSourceName(allocator, realization, files, path, path_ops.baseName(path));
}

/// `storePathForSource` for a coerced path VALUE: Nix's copyPathToStore
/// fetches every source unconditionally under its full basename, store
/// paths included, so /nix/store/<h>-src becomes /nix/store/<h2>-<h>-src.
/// Store-path STRINGS (an already-coerced source in a derivation context)
/// keep the passthrough above.
pub fn storePathForSourceValue(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
) ![]u8 {
    if (!std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    return storePathForSourceName(allocator, realization, files, path, path_ops.baseName(path));
}

pub fn storePathForSourceName(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    name: []const u8,
) ![]u8 {
    return storePathForFilteredSource(allocator, realization, files, path, name, null, null);
}

/// A source added to (or computed for) the store.
pub const Ingested = struct {
    /// The `/nix/store/...` path (recursive, `fixed:r:sha256`).
    store_path: []u8,
    /// The NAR hash in Nix SRI form (`sha256-<base64>`), for `narHash` attrs.
    nar_hash: []u8,

    pub fn deinit(self: Ingested, allocator: std.mem.Allocator) void {
        allocator.free(self.store_path);
        allocator.free(self.nar_hash);
    }
};

/// Identity of the Nix `filter` predicate for a filtered ingest, so the source
/// memo can reuse a repeated `(path, name, filter)` result. `object_id` is the
/// predicate lambda's heap ObjectId; `token` is the heap GC token — a GC can
/// reuse the id for a different lambda, so the memo entry stores the token and a
/// mismatch is a miss (mirrors `RealizationStore.lookupLazyDerivation`). Built
/// only for heap-object predicates (closures/partial-apps); a bare primop
/// predicate has no such identity and is passed `null` (never memoized).
pub const FilterKey = struct { object_id: u32, token: u64 };

/// Compute the store path + NAR hash for `path` (serialized under `filter`)
/// and, when a daemon is attached, add the content to the store. The NAR is
/// hashed as it is produced; a small one is kept for the add (which then
/// costs only the socket write), a big one is serialized again to add it.
///
/// `filter_key` names the predicate's identity so a repeated identical filter is
/// memoized; pass `null` for unfiltered ingests or predicates without a stable
/// heap identity.
pub fn ingest(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    name: []const u8,
    filter: ?nar.Filter,
    filter_key: ?FilterKey,
) !Ingested {
    return ingestReport(allocator, realization, files, path, name, filter, filter_key, null);
}

/// `ingest`, but records the offending path into `unsupported` (when non-null)
/// on `error.UnsupportedPathType`, so path/filterSource builtins can raise a
/// Nix-style `file '<path>' has an unsupported type` diagnostic.
pub fn ingestReport(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    name: []const u8,
    filter: ?nar.Filter,
    filter_key: ?FilterKey,
    unsupported: ?*nar.Unsupported,
) !Ingested {
    const ingested = try recordIngest(allocator, realization, files, path, name, filter, filter_key, unsupported);
    errdefer ingested.deinit(allocator);
    // Outside `recordIngest` so the ingest stripe lock is already released:
    // materializing parks the fiber on the daemon. A memo hit lands here too,
    // where the store's presence cache makes it a cheap re-check.
    try realization.materializeEagerRecipe(ingested.store_path);
    return ingested;
}

fn recordIngest(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    name: []const u8,
    filter: ?nar.Filter,
    filter_key: ?FilterKey,
    unsupported: ?*nar.Unsupported,
) !Ingested {
    // In-eval source memo (Nix's `srcToStore`): an ingest of the same (path,
    // name[, filter]) is fully determined by content, which `FileCache` freezes
    // for the eval — so reuse the first coercion's store path + NAR hash instead
    // of re-serializing + re-hashing the tree. An unfiltered ingest is always
    // memoizable (content-stable key). A *filtered* ingest is memoized only when
    // we have the predicate's identity (`filter_key`), keyed on its ObjectId +
    // guarded by the GC token; a filter without a stable identity is recomputed.
    const filter_id: ?u32 = if (filter == null) null else if (filter_key) |k| k.object_id else null;
    const token: ?u64 = if (filter_key) |k| k.token else null;
    const memoizable = filter == null or filter_id != null;
    if (memoizable) {
        if (try realization.lookupSourceMemo(allocator, path, name, true, filter_id, token)) |hit| {
            return .{ .store_path = hit.store_path, .nar_hash = hit.nar_hash };
        }
    }

    // Single-flight the actual serialize for UNFILTERED ingests so parallel
    // coercers of the same source don't each re-hash the tree. Take the key's
    // stripe lock and re-check the memo under it: the first worker serializes and
    // memoizes; the rest see the entry here and reuse it. Safe to hold a blocking
    // lock across the serialize because an unfiltered NAR walk has no predicate
    // callback (no reentrancy) and no fiber-park point (no scheduler deadlock).
    // Filtered ingests skip this (their serialize calls back into the VM).
    var ingest_lock: ?*sync.BlockingMutex = null;
    if (filter == null) {
        const lock = realization.sourceIngestLock(path, name);
        lock.lock();
        if (try realization.lookupSourceMemo(allocator, path, name, true, null, null)) |hit| {
            lock.unlock();
            return .{ .store_path = hit.store_path, .nar_hash = hit.nar_hash };
        }
        ingest_lock = lock;
    }
    defer if (ingest_lock) |l| l.unlock();

    const payload_allocator = realization.allocator;
    // A filtered tree too big to keep is re-serialized to add it, without
    // re-running the predicate: remember what it turned down.
    var reject_log: ?nar.RejectLog = if (filter) |f| .{ .allocator = payload_allocator, .inner = f } else null;
    defer if (reject_log) |*log| log.deinit();
    const hashed = try nar.ingest(
        payload_allocator,
        files,
        path,
        if (reject_log) |*log| log.filter() else null,
        unsupported,
        realization.source_retain_limit,
    );
    var nar_bytes = hashed.bytes;
    defer if (nar_bytes) |bytes| payload_allocator.free(bytes);

    const hex = std.fmt.bytesToHex(hashed.digest, .lower);
    const store_path = try drv_paths.sourcePath(allocator, realization.store_dir, name, hex[0..]);
    errdefer allocator.free(store_path);
    const nar_hash = try sriHash(allocator, &hashed.digest);
    errdefer allocator.free(nar_hash);
    if (nar_bytes) |bytes| {
        nar_bytes = null; // recordOwnedNarRecipe consumes on success and error.
        try realization.recordOwnedNarRecipe(store_path, bytes);
    } else {
        const rejected: ?std.StringHashMapUnmanaged(void) = if (reject_log) |*log| log.take() else null;
        try realization.recordOwnedReplayRecipe(store_path, try newReplay(realization, files, path, rejected, hashed.digest));
    }
    // Memoize the result so later coercions of this source skip the serialize +
    // hash above. A memo-insert failure is non-fatal — worst case a future
    // coercion recomputes. `token` is only consulted for filtered entries; pass
    // 0 for the unfiltered case.
    if (memoizable) {
        realization.storeSourceMemo(path, name, true, filter_id, token orelse 0, store_path, nar_hash) catch {};
    }
    return .{ .store_path = store_path, .nar_hash = nar_hash };
}

/// A heap `nar.Replay` for a recipe (consumes `rejected` on success and
/// error).
fn newReplay(
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    rejected_init: ?std.StringHashMapUnmanaged(void),
    digest: nar.Digest,
) !*nar.Replay {
    var rejected = rejected_init;
    errdefer if (rejected) |*set| {
        var keys = set.keyIterator();
        while (keys.next()) |key| realization.allocator.free(key.*);
        set.deinit(realization.allocator);
    };
    const replay = try realization.allocator.create(nar.Replay);
    errdefer realization.allocator.destroy(replay);
    replay.* = try nar.Replay.init(realization.allocator, files, path, rejected, digest);
    rejected = null;
    return replay;
}

/// Add an unfiltered tree whose NAR hash is already known (a fetched tarball
/// checked against its pinned hash) without hashing it again here: it is
/// serialized straight from `path` into the store, and the write fails if
/// the tree no longer has that hash. The returned paths are caller-owned.
pub fn ingestHashedTree(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    name: []const u8,
    digest: *const nar.Digest,
) !Ingested {
    const hex = std.fmt.bytesToHex(digest.*, .lower);
    const store_path = try drv_paths.sourcePath(allocator, realization.store_dir, name, hex[0..]);
    errdefer allocator.free(store_path);
    var replay = try nar.Replay.init(realization.allocator, files, path, null, digest.*);
    defer replay.deinit();
    try realization.instantiateReplay(store_path, &replay);

    return .{ .store_path = store_path, .nar_hash = try sriHash(allocator, digest) };
}

/// Encode a sha256 digest as a Nix SRI hash: `sha256-<standard base64>`.
fn sriHash(allocator: std.mem.Allocator, digest: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, "sha256-".len + enc.calcSize(digest.len));
    errdefer allocator.free(out);
    @memcpy(out[0.."sha256-".len], "sha256-");
    _ = enc.encode(out["sha256-".len..], digest);
    return out;
}

/// Compute the store path for `path` (NAR-serialized under `filter`) and, when
/// a daemon is attached, add the content to the store.
pub fn storePathForFilteredSource(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    name: []const u8,
    filter: ?nar.Filter,
    filter_key: ?FilterKey,
) ![]u8 {
    return storePathForFilteredSourceReport(allocator, realization, files, path, name, filter, filter_key, null);
}

/// `storePathForFilteredSource`, but records the offending path into
/// `unsupported` (when non-null) on `error.UnsupportedPathType`.
pub fn storePathForFilteredSourceReport(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    name: []const u8,
    filter: ?nar.Filter,
    filter_key: ?FilterKey,
    unsupported: ?*nar.Unsupported,
) ![]u8 {
    const ingested = try ingestReport(allocator, realization, files, path, name, filter, filter_key, unsupported);
    allocator.free(ingested.nar_hash);
    return ingested.store_path;
}

/// A single regular file added to (or computed for) the store via FLAT
/// (`fixed:sha256`) ingestion — the `recursive = false` mode of `builtins.path`.
pub const FlatIngested = struct {
    /// The `/nix/store/...` path (flat, `fixed:sha256`).
    store_path: []u8,
    /// sha256 of the file's raw contents, lowercase hex (for FOD locking).
    hash_hex: [64]u8,

    pub fn deinit(self: FlatIngested, allocator: std.mem.Allocator) void {
        allocator.free(self.store_path);
    }
};

/// Compute the flat store path for a single regular file `path` (hashing its
/// raw contents, not a NAR) and, when a daemon is attached, add it to the
/// store. Mirrors `ingest`, but flat: `fixedOutputPath(.., "sha256", hex)`.
pub fn flatStorePathForFile(
    allocator: std.mem.Allocator,
    realization: *RealizationStore,
    files: *FileCache,
    path: []const u8,
    name: []const u8,
) !FlatIngested {
    var contents = try files.retainFile(path);
    defer contents.release();

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    @import("base").sha256.Sha256.hash(contents.bytes(), &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);

    const store_path = try drv_paths.fixedOutputPath(allocator, realization.store_dir, name, "out", "sha256", hex[0..]);
    errdefer allocator.free(store_path);
    try realization.recordFlatRecipe(store_path, contents, true);
    try realization.materializeEagerRecipe(store_path);

    return .{ .store_path = store_path, .hash_hex = hex };
}

pub fn isStoreRootPath(path: []const u8, store_dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, store_dir)) return false;
    if (path.len <= store_dir.len or path[store_dir.len] != '/') return false;
    return std.mem.indexOfScalar(u8, path[store_dir.len + 1 ..], '/') == null;
}

test "ingestHashedTree uses the supplied digest without rehashing" {
    const testing = std.testing;
    var realization = RealizationStore.init(testing.allocator);
    defer realization.deinit();
    var files = FileCache.init(testing.allocator);
    defer files.deinit();
    files.setIo(testing.io);

    // No store writes: nothing reads the (absent) tree.
    const digest: nar.Digest = @splat(0x5a);
    const ingested = try ingestHashedTree(testing.allocator, &realization, &files, "/nonexistent/tree", "source", &digest);
    defer ingested.deinit(testing.allocator);

    const hex = std.fmt.bytesToHex(digest, .lower);
    const expected_path = try drv_paths.sourcePath(testing.allocator, realization.store_dir, "source", &hex);
    defer testing.allocator.free(expected_path);
    try testing.expectEqualStrings(expected_path, ingested.store_path);
}

/// Live and peak bytes through an allocator: the engine-level measure of
/// what ingestion holds (the process RSS would also count the page cache
/// and the test runner).
const PeakAllocator = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grew(self: *PeakAllocator, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grew(0, len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.grew(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.grew(memory.len, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.grew(memory.len, 0);
    }
};

const RejectNamed = struct {
    name: []const u8,

    fn accept(context: *anyopaque, path: []const u8, _: FileCache.FileKind) anyerror!bool {
        const self: *RejectNamed = @ptrCast(@alignCast(context));
        return !std.mem.eql(u8, path_ops.baseName(path), self.name);
    }
};

test "ingesting a tree far bigger than its memory bound keeps nothing of it" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // ~300 MiB of sparse files: 200 of 1.5 MiB (each under the streaming
    // threshold, so only the ingest cache budget keeps them out of memory)
    // and one past it; plus a directory the filtered ingest turns down.
    const file_count = 200;
    const file_bytes = 3 * 512 * 1024;
    var name_buf: [64]u8 = undefined;
    for (0..file_count) |i| {
        const sub_path = try std.fmt.bufPrint(&name_buf, "tree/d{d}/f{d}", .{ i % 10, i });
        try tmp.dir.createDirPath(testing.io, std.fs.path.dirname(sub_path).?);
        var file = try tmp.dir.createFile(testing.io, sub_path, .{});
        defer file.close(testing.io);
        try file.setLength(testing.io, file_bytes);
        try file.writePositionalAll(testing.io, sub_path, file_bytes - sub_path.len);
    }
    {
        var file = try tmp.dir.createFile(testing.io, "tree/big", .{});
        defer file.close(testing.io);
        try file.setLength(testing.io, FileCache.stream_min_bytes + 4096);
    }
    try tmp.dir.createDirPath(testing.io, "tree/skip");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tree/skip/x", .data = "turned down" });
    const tmp_root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_root);
    const root = try std.fs.path.join(testing.allocator, &.{ tmp_root, "tree" });
    defer testing.allocator.free(root);

    var peak: PeakAllocator = .{ .child = testing.allocator };
    const counted = peak.allocator();
    var realization = RealizationStore.init(counted);
    defer realization.deinit();
    var files = FileCache.init(counted);
    defer files.deinit();
    files.setIo(testing.io);

    // Everything ingestion may hold at once: the ingest cache budget, the
    // largest NAR kept whole, and streaming scratch.
    const bound = files.ingest_cache_budget + realization.source_retain_limit + 8 * 1024 * 1024;
    const tree_bytes = file_count * file_bytes;
    try testing.expect(tree_bytes > 6 * bound);

    const ingested = try ingest(testing.allocator, &realization, &files, root, "tree", null, null);
    defer ingested.deinit(testing.allocator);
    try testing.expect(peak.peak < bound);
    try testing.expectEqual(RealizationStore.TestAccess.RecipeKind.replay, realization.testAccess().recipeKind(ingested.store_path).?);

    var reject: RejectNamed = .{ .name = "skip" };
    const filter: nar.Filter = .{ .context = &reject, .accept = RejectNamed.accept };
    const filtered = try ingest(testing.allocator, &realization, &files, root, "tree", filter, null);
    defer filtered.deinit(testing.allocator);
    try testing.expect(peak.peak < bound);
    try testing.expect(!std.mem.eql(u8, ingested.store_path, filtered.store_path));

    // The store path is the NAR hash the plain hasher computes.
    const digest = try nar.hashPathDigest(testing.allocator, &files, root);
    const hex = std.fmt.bytesToHex(digest, .lower);
    const expected_path = try drv_paths.sourcePath(testing.allocator, realization.store_dir, "tree", &hex);
    defer testing.allocator.free(expected_path);
    try testing.expectEqualStrings(expected_path, ingested.store_path);

    // Adding it serializes it again from the host, still within the bound,
    // and checks it against the hash (the replay recipe does exactly this).
    peak.peak = peak.live;
    var replay = try nar.Replay.init(counted, &files, root, null, digest);
    defer replay.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try replay.write(&sink.writer);
    try testing.expect(sink.fullCount() > tree_bytes);
    try testing.expect(peak.peak - peak.live < 8 * 1024 * 1024);
}

test "a source too big to keep is added by serializing it again, and must not change" {
    const testing = std.testing;
    const DummyStore = @import("../testing/dummy_store.zig").DummyStore;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src/skip");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a", .data = "alpha" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/skip/b", .data = "beta" });
    const tmp_root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_root);
    const root = try std.fs.path.join(testing.allocator, &.{ tmp_root, "src" });
    defer testing.allocator.free(root);

    var dummy = DummyStore.init(testing.allocator);
    defer dummy.deinit();
    var realization = RealizationStore.init(testing.allocator);
    defer realization.deinit();
    try realization.setBackend(dummy.driver());
    realization.source_retain_limit = 0;
    var files = FileCache.init(testing.allocator);
    defer files.deinit();
    files.setIo(testing.io);
    // Nothing cached, so a re-serialization reads the host again.
    files.ingest_cache_budget = 0;

    var reject: RejectNamed = .{ .name = "skip" };
    const filter: nar.Filter = .{ .context = &reject, .accept = RejectNamed.accept };
    const ingested = try ingest(testing.allocator, &realization, &files, root, "src", filter, null);
    defer ingested.deinit(testing.allocator);
    try testing.expectEqual(RealizationStore.TestAccess.RecipeKind.replay, realization.testAccess().recipeKind(ingested.store_path).?);

    // The filter is not called again: its rejections were recorded.
    reject.name = "a";
    realization.enableStoreWrites();
    try realization.ensureClosure(ingested.store_path);
    reject.name = "skip";
    const expected = try nar.serialize(testing.allocator, &files, root, filter);
    defer testing.allocator.free(expected);
    const added = dummy.effectAt(dummy.effectsLen() - 1).?;
    try testing.expectEqual(DummyStore.Kind.nar, added.kind);
    try testing.expectEqualStrings(ingested.store_path, added.subject);
    try testing.expectEqualSlices(u8, expected, added.payload);

    // Changed between hashing and adding: the add fails rather than storing
    // other content under the path.
    const second = try ingest(testing.allocator, &realization, &files, root, "src2", null, null);
    defer second.deinit(testing.allocator);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a", .data = "ALPHA!" });
    try testing.expectError(error.SourceChangedWhileAdding, realization.ensureClosure(second.store_path));
    try testing.expect(!dummy.contains(second.store_path));
}
