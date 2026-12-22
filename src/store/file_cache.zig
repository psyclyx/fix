//! Engine-owned filesystem cache.
//!
//! The VM talks to this cache, not directly to the host filesystem. Cold
//! reads are isolated behind `readFile`/`pathExists` so workers can use
//! the same cache without each call going to the kernel.
//!
//! Concurrency: entries are heap-allocated and pinned, so `*Entry`
//! pointers stay valid across hashmap inserts. The map mutex is held
//! only briefly around lookup/insert; per-entry state is then
//! synchronised under a per-entry mutex, so workers reading *different*
//! files do I/O in parallel and workers reading the *same* file
//! serialise on just that path's mutex (rather than the whole cache).

const std = @import("std");
const sync = @import("base").sync;
const file_io = @import("base").file_io;
const vma = @import("runtime").mem_tag.vma;

pub const FileCache = struct {
    allocator: std.mem.Allocator,
    io: ?std.Io,
    /// Path → heap-allocated entry. The pointer stays valid across
    /// map growth, so workers can release `map_mu` immediately after
    /// the lookup and do I/O against the entry without blocking other
    /// paths.
    entries: std.StringHashMapUnmanaged(*Entry),
    /// Protects the hashmap structure only. Held briefly during
    /// lookup / insert, never across I/O.
    map_mu: sync.BlockingMutex = .{},
    /// Incremental evaluation: told about every host-state read, cached or
    /// not, so the evaluator can record what each computation depended on.
    observer: ?Observer = null,
    /// Contents and listings displaced by `invalidate`. Engine readers
    /// borrow them without retaining (source text outlives the parse), so
    /// they are freed only with the cache.
    retired_contents: std.ArrayListUnmanaged(ImmutableBytes) = .empty,
    retired_listings: std.ArrayListUnmanaged(DirListing) = .empty,
    retired_mu: sync.BlockingMutex = .{},
    /// Store paths whose contents are read from elsewhere on the host, as
    /// Nix mounts a fetched tree at its store path: a tree fetched in plain
    /// eval gets its real store path without the store being written.
    /// Guarded by `map_mu`.
    mounts: std.ArrayListUnmanaged(Mount) = .empty,
    /// See `default_ingest_cache_budget`; `ingest_cached` is what
    /// `openContents` has spent of it.
    ingest_cache_budget: usize = default_ingest_cache_budget,
    ingest_cached: std.atomic.Value(usize) = .init(0),

    /// When set, every path under one of these roots is reached through
    /// directory handles that follow no symlink, and a symlink on the way is
    /// refused with `error.RestrictedInPureEval`. Paths under no root are
    /// opened as given. The caller keeps the slices alive.
    confine_roots: ?[]const []const u8 = null,

    pub const Mount = struct {
        store_path: []u8,
        host_path: []u8,
        /// A name left out of the tree at every depth (a checkout's `.git`),
        /// as its NAR serialization leaves it out.
        hidden: ?[]const u8,
    };

    /// A regular file at most this large is read whole and cached when NAR
    /// serialization asks for it, as `readFile` does; a larger one is
    /// streamed from the host instead (`openContents`), so a tree with a big
    /// blob costs neither a cache entry for it nor a whole-file buffer.
    pub const stream_min_bytes = 8 * 1024 * 1024;

    /// Total bytes NAR serialization may add to the cache (`openContents`
    /// with `.cache`). Ingesting a tree reads every file in it, and a tree
    /// can be far larger than memory, so past this budget files are streamed
    /// through like big ones instead of being kept: ingestion memory stays
    /// bounded whatever the tree holds. Files `readFile`/`import` cached
    /// first are reused either way, and cost nothing here.
    pub const default_ingest_cache_budget = 32 * 1024 * 1024;

    /// What `openContents` may do on a miss.
    pub const ContentsPolicy = enum {
        /// Read a small file whole and cache it, while `ingest_cache_budget`
        /// lasts (hashing a source as it is ingested).
        cache,
        /// Never populate the cache: stream anything not already in it
        /// (re-serializing an ingested tree to add it to the store).
        transient,
    };

    /// What one read observed about `path`, in the cache's own semantics
    /// (lstat existence, lstat kind, followed directory test, bytes, listing,
    /// link target, executable bit). `null` payloads mean the read failed.
    pub const Observation = union(enum) {
        exists: bool,
        kind: ?FileKind,
        directory_following: bool,
        contents: ?[]const u8,
        /// The same aspect as `contents`, for a file that was streamed
        /// rather than held: `contentsDigest` of its bytes.
        contents_digest: ?u64,
        listing: ?[]const DirEntry,
        link: ?[]const u8,
        executable: ?bool,
    };

    /// The digest `Observation.contents_digest` carries. Streaming hashes it
    /// a chunk at a time with `ContentsDigest`, which gives the same value.
    pub fn contentsDigest(bytes: []const u8) u64 {
        return std.hash.Wyhash.hash(0, bytes);
    }

    pub const ContentsDigest = struct {
        hasher: std.hash.Wyhash = .init(0),

        pub fn update(self: *ContentsDigest, bytes: []const u8) void {
            self.hasher.update(bytes);
        }

        pub fn final(self: *ContentsDigest) u64 {
            return self.hasher.final();
        }
    };

    pub const Observer = struct {
        context: *anyopaque,
        observe: *const fn (context: *anyopaque, path: []const u8, observation: Observation) void,
    };

    inline fn note(self: *FileCache, path: []const u8, observation: Observation) void {
        if (self.observer) |o| if (!observation_suppressed) self.noteCanonical(o, path, observation);
    }

    /// Set while this thread re-reads host state on behalf of the store
    /// rather than of an evaluation (re-serializing an already ingested tree
    /// to add it): those reads may run on a store worker with no evaluation
    /// to charge, and evaluation already observed the same paths when it
    /// hashed the tree. Thread-local, so callers must not park a fiber while
    /// it is set; FileCache reads never do.
    threadlocal var observation_suppressed: bool = false;

    /// Stop noting reads on this thread; returns the previous state for
    /// `restoreObservation`.
    pub fn suppressObservation() bool {
        const previous = observation_suppressed;
        observation_suppressed = true;
        return previous;
    }

    pub fn restoreObservation(previous: bool) void {
        observation_suppressed = previous;
    }

    fn noteCanonical(self: *FileCache, o: Observer, path: []const u8, observation: Observation) void {
        // Report under the key the entry is cached by, so invalidation finds it.
        if (!std.fs.path.isAbsolute(path) or !needsNormalize(path)) return o.observe(o.context, path, observation);
        const canonical = std.fs.path.resolve(self.allocator, &.{path}) catch return o.observe(o.context, path, observation);
        defer self.allocator.free(canonical);
        o.observe(o.context, canonical, observation);
    }

    pub const FileKind = enum {
        regular,
        directory,
        symlink,
        unknown,

        pub fn nixTypeName(self: FileKind) []const u8 {
            return switch (self) {
                .regular => "regular",
                .directory => "directory",
                .symlink => "symlink",
                .unknown => "unknown",
            };
        }
    };

    pub const no_intern_id: u32 = std.math.maxInt(u32);

    pub const DirEntry = struct {
        name: []const u8,
        kind: FileKind,
        /// Cached engine-local `InternId`, populated in parallel by
        /// `runReadDirPrefetchTask` or on first `builtinReadDir` (`no_intern_id`
        /// when unset). Fits in trailing padding (`@sizeOf(DirEntry) == 24`).
        intern_id: std.atomic.Value(u32) = .init(no_intern_id),

        comptime {
            std.debug.assert(@sizeOf(DirEntry) == 24);
        }
    };

    const DirListing = struct {
        entries: []DirEntry,
        name_slab: []u8,
    };

    /// Shared ownership of an immutable byte allocation. Handles are cheap to
    /// copy explicitly with `retain`; reading the bytes does not touch the
    /// refcount.
    pub const ImmutableBytes = struct {
        blob: *Blob,

        const Blob = struct {
            allocator: std.mem.Allocator,
            refs: std.atomic.Value(usize),
            owned: []u8,
        };

        /// Takes ownership of `owned` without copying it. On blob allocation
        /// failure, ownership is still consumed and the bytes are freed.
        pub fn fromOwned(allocator: std.mem.Allocator, owned: []u8) !ImmutableBytes {
            const blob = allocator.create(Blob) catch |err| {
                allocator.free(owned);
                return err;
            };
            blob.* = .{
                .allocator = allocator,
                .refs = .init(1),
                .owned = owned,
            };
            return .{ .blob = blob };
        }

        pub fn bytes(self: ImmutableBytes) []const u8 {
            return self.blob.owned;
        }

        pub fn retain(self: ImmutableBytes) ImmutableBytes {
            const previous = self.blob.refs.fetchAdd(1, .monotonic);
            std.debug.assert(previous > 0 and previous < std.math.maxInt(usize));
            return self;
        }

        pub fn release(self: *ImmutableBytes) void {
            if (self.blob.refs.fetchSub(1, .acq_rel) != 1) return;
            const blob = self.blob;
            const allocator = blob.allocator;
            allocator.free(blob.owned);
            allocator.destroy(blob);
        }
    };

    const Entry = struct {
        /// The canonical path, and the cache key.
        path: []u8,
        /// Guards the populated-fields below. Held during I/O so a
        /// concurrent reader for the same path waits on the in-flight
        /// fetch rather than duplicating it. Different paths get
        /// different entries → different mutexes → fully parallel.
        mu: sync.BlockingMutex = .{},
        exists_known: bool = false,
        exists: bool = false,
        kind: ?FileKind = null,
        is_dir_following: ?bool = null,
        contents: ?ImmutableBytes = null,
        dir_entries: ?DirListing = null,
    };

    pub fn init(allocator: std.mem.Allocator) FileCache {
        return .{
            .allocator = allocator,
            .io = null,
            .entries = .empty,
        };
    }

    pub fn deinit(self: *FileCache) void {
        var iter = self.entries.iterator();
        while (iter.next()) |kv| {
            const entry = kv.value_ptr.*;
            self.allocator.free(entry.path);
            if (entry.contents) |*contents| contents.release();
            if (entry.dir_entries) |entries| self.freeDirEntries(entries);
            self.allocator.destroy(entry);
        }
        self.entries.deinit(self.allocator);
        for (self.retired_contents.items) |*contents| contents.release();
        self.retired_contents.deinit(self.allocator);
        for (self.retired_listings.items) |entries| self.freeDirEntries(entries);
        self.retired_listings.deinit(self.allocator);
        for (self.mounts.items) |m| {
            self.allocator.free(m.store_path);
            self.allocator.free(m.host_path);
        }
        self.mounts.deinit(self.allocator);
    }

    /// Forget everything cached about `path` (and its parent's listing) so the
    /// next read goes to the host. Displaced bytes are retired, not freed:
    /// existing borrowers keep reading what they read before.
    pub fn invalidate(self: *FileCache, path: []const u8) void {
        self.map_mu.lock();
        const found = self.entries.get(path);
        self.map_mu.unlock();
        if (found) |entry| {
            entry.mu.lock();
            defer entry.mu.unlock();
            entry.exists_known = false;
            entry.exists = false;
            entry.kind = null;
            entry.is_dir_following = null;
            if (entry.contents) |contents| self.retire(.{ .contents = contents });
            entry.contents = null;
            if (entry.dir_entries) |entries| self.retire(.{ .listing = entries });
            entry.dir_entries = null;
        }
        const parent_path = std.fs.path.dirname(path) orelse return;
        self.map_mu.lock();
        const parent = self.entries.get(parent_path);
        self.map_mu.unlock();
        if (parent) |entry| {
            entry.mu.lock();
            defer entry.mu.unlock();
            if (entry.dir_entries) |entries| self.retire(.{ .listing = entries });
            entry.dir_entries = null;
        }
    }

    fn retire(self: *FileCache, displaced: union(enum) { contents: ImmutableBytes, listing: DirListing }) void {
        self.retired_mu.lock();
        defer self.retired_mu.unlock();
        switch (displaced) {
            .contents => |contents| self.retired_contents.append(self.allocator, contents) catch {},
            .listing => |entries| self.retired_listings.append(self.allocator, entries) catch {},
        }
    }

    const Located = struct {
        dir: std.Io.Dir,
        confined: bool,
        /// The name inside `dir`. A walked name is copied here because the
        /// link target text it came from is freed when the walk returns.
        borrowed: []const u8 = "",
        name_buf: [255]u8 = undefined,
        name_len: usize = 0,

        fn leaf(self: *const Located) []const u8 {
            return if (self.confined) self.name_buf[0..self.name_len] else self.borrowed;
        }

        fn close(self: Located, io: std.Io) void {
            if (self.confined) self.dir.close(io);
        }
    };

    /// Turns a symlink hit on a no-follow open into a refusal. The open has
    /// already failed, so this only picks the error to report.
    fn refuseSymlink(dir: std.Io.Dir, io: std.Io, name: []const u8, err: anyerror) anyerror {
        switch (err) {
            error.SymLinkLoop, error.NotDir => {
                const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return err;
                if (stat.kind == .sym_link) return error.RestrictedInPureEval;
            },
            else => {},
        }
        return err;
    }

    /// The directory handle that holds `path` and the name of `path` inside it.
    /// Under a confine root, the handle is reached from the root one component
    /// at a time with no symlink followed by the kernel. A symlink on the way is
    /// read and its target walked from the same handle, so the root bounds every
    /// step. The root itself is configuration and is opened as given.
    /// `follow_last` also resolves a symlink in the final component.
    fn locate(self: *FileCache, io: std.Io, path: []const u8, follow_last: bool) !Located {
        const roots = self.confine_roots orelse return .{ .dir = std.Io.Dir.cwd(), .borrowed = path, .confined = false };
        for (roots) |root| {
            const base = if (root.len > 1 and root[root.len - 1] == '/') root[0 .. root.len - 1] else root;
            if (base.len == 0 or !std.mem.startsWith(u8, path, base)) continue;
            if (path.len != base.len and path[base.len] != '/') continue;
            return self.walkBeneath(io, base, path[base.len..], follow_last);
        }
        return .{ .dir = std.Io.Dir.cwd(), .borrowed = path, .confined = false };
    }

    const max_symlink_hops = 40;

    fn walkBeneath(self: *FileCache, io: std.Io, base: []const u8, rest: []const u8, follow_last: bool) !Located {
        const gpa = self.allocator;
        // `dirs[0]` is the root. `queue` holds the components still to walk,
        // last one first. `targets` owns the text of every link target read.
        var dirs: std.ArrayListUnmanaged(std.Io.Dir) = .empty;
        defer {
            for (dirs.items) |d| d.close(io);
            dirs.deinit(gpa);
        }
        var queue: std.ArrayListUnmanaged([]const u8) = .empty;
        defer queue.deinit(gpa);
        var targets: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (targets.items) |t| gpa.free(t);
            targets.deinit(gpa);
        }

        try dirs.append(gpa, try std.Io.Dir.openDirAbsolute(io, base, .{}));
        try pushComponents(gpa, &queue, rest);

        var hops: usize = 0;
        var leaf: []const u8 = ".";
        while (queue.pop()) |name| {
            if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                if (dirs.items.len > 1) dirs.pop().?.close(io);
                continue;
            }
            const top = dirs.items[dirs.items.len - 1];
            const last = queue.items.len == 0;
            if (last and !follow_last) {
                leaf = name;
                break;
            }
            const stat = top.statFile(io, name, .{ .follow_symlinks = false }) catch |err| {
                if (last and err == error.FileNotFound) {
                    leaf = name;
                    break;
                }
                return err;
            };
            if (stat.kind == .sym_link) {
                hops += 1;
                if (hops > max_symlink_hops) return error.SymLinkLoop;
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const len = try top.readLink(io, name, &buffer);
                try targets.ensureUnusedCapacity(gpa, 1);
                const target = try gpa.dupe(u8, buffer[0..len]);
                targets.appendAssumeCapacity(target);
                var walk: []const u8 = target;
                if (std.fs.path.isAbsolute(target)) {
                    if (!std.mem.startsWith(u8, target, base) or
                        (target.len != base.len and target[base.len] != '/')) return error.RestrictedInPureEval;
                    while (dirs.items.len > 1) dirs.pop().?.close(io);
                    walk = target[base.len..];
                }
                try pushComponents(gpa, &queue, walk);
                continue;
            }
            if (last) {
                leaf = name;
                break;
            }
            const next = top.openDir(io, name, .{ .follow_symlinks = false }) catch |err|
                return refuseSymlink(top, io, name, err);
            try dirs.append(gpa, next);
        }
        // The returned handle is the last one on the stack; the others close.
        if (leaf.len > 255) return error.NameTooLong;
        var located: Located = .{ .dir = dirs.pop().?, .confined = true, .name_len = leaf.len };
        @memcpy(located.name_buf[0..leaf.len], leaf);
        return located;
    }

    fn pushComponents(gpa: std.mem.Allocator, queue: *std.ArrayListUnmanaged([]const u8), text: []const u8) !void {
        var parts = std.mem.splitBackwardsScalar(u8, text, '/');
        while (parts.next()) |part| try queue.append(gpa, part);
    }

    /// `lstat` of `path`.
    fn lstat(self: *FileCache, io: std.Io, path: []const u8) !std.Io.File.Stat {
        var located = try self.locate(io, path, false);
        defer located.close(io);
        return located.dir.statFile(io, located.leaf(), .{ .follow_symlinks = false });
    }

    /// `stat` of `path`, following a final symlink.
    fn statFollowing(self: *FileCache, io: std.Io, path: []const u8) !std.Io.File.Stat {
        var located = try self.locate(io, path, true);
        defer located.close(io);
        return located.dir.statFile(io, located.leaf(), .{ .follow_symlinks = !located.confined });
    }

    fn readBytes(self: *FileCache, io: std.Io, path: []const u8) ![]u8 {
        var located = try self.locate(io, path, true);
        defer located.close(io);
        if (!located.confined) return file_io.readFileAllocFast(located.dir, io, located.leaf(), self.allocator, .unlimited);
        return file_io.readFileAllocOptions(
            located.dir,
            io,
            located.leaf(),
            self.allocator,
            .unlimited,
            !located.confined,
        ) catch |err| return if (located.confined) refuseSymlink(located.dir, io, located.leaf(), err) else err;
    }

    /// The canonical key `path` is cached (and observed) under.
    pub fn canonicalKey(self: *FileCache, path: []const u8) ![]u8 {
        return self.canonicalPath(path);
    }

    /// Serve `store_path` from `host_path`, leaving out entries named
    /// `hidden`. Mounting a store path again moves it to the new host path:
    /// store paths are content-addressed, so both hold the same tree, and
    /// the newer one is the more likely to still exist.
    pub fn mount(self: *FileCache, store_path: []const u8, host_path: []const u8, hidden: ?[]const u8) !void {
        const owned_host = try self.allocator.dupe(u8, host_path);
        errdefer self.allocator.free(owned_host);
        self.map_mu.lock();
        defer self.map_mu.unlock();
        for (self.mounts.items) |*m| {
            if (!std.mem.eql(u8, m.store_path, store_path)) continue;
            self.allocator.free(m.host_path);
            m.host_path = owned_host;
            m.hidden = hidden;
            return;
        }
        const owned_store = try self.allocator.dupe(u8, store_path);
        errdefer self.allocator.free(owned_store);
        try self.mounts.append(self.allocator, .{ .store_path = owned_store, .host_path = owned_host, .hidden = hidden });
    }

    /// Where a path lives on the host: itself, or its place in a mount.
    const Host = struct {
        path: []const u8,
        mounted: bool = false,
        /// The path is a name its mount leaves out, so it doesn't exist.
        hidden: bool = false,
        /// The name its mount leaves out (static).
        hidden_name: ?[]const u8 = null,
    };

    /// Resolve canonical `path` through the mounts, into `buf` when it is
    /// mounted. Resolved at each host access (rather than once per entry),
    /// so a re-mounted tree is read from its new place.
    fn host(self: *FileCache, path: []const u8, buf: *[std.fs.max_path_bytes]u8) !Host {
        self.map_mu.lock();
        defer self.map_mu.unlock();
        for (self.mounts.items) |m| {
            if (!std.mem.startsWith(u8, path, m.store_path)) continue;
            const rest = path[m.store_path.len..];
            if (rest.len != 0 and rest[0] != '/') continue;
            var hidden = false;
            if (m.hidden) |name| {
                var components = std.mem.tokenizeScalar(u8, rest, '/');
                while (components.next()) |component| {
                    if (std.mem.eql(u8, component, name)) hidden = true;
                }
            }
            if (m.host_path.len + rest.len > buf.len) return error.NameTooLong;
            @memcpy(buf[0..m.host_path.len], m.host_path);
            @memcpy(buf[m.host_path.len..][0..rest.len], rest);
            return .{ .path = buf[0 .. m.host_path.len + rest.len], .mounted = true, .hidden = hidden, .hidden_name = m.hidden };
        }
        return .{ .path = path };
    }

    pub fn setIo(self: *FileCache, io: std.Io) void {
        self.io = io;
    }

    pub fn pathExists(self: *FileCache, path: []const u8) !bool {
        const result = self.pathExistsImpl(path);
        if (result) |exists| self.note(path, .{ .exists = exists }) else |_| {}
        return result;
    }

    fn pathExistsImpl(self: *FileCache, path: []const u8) !bool {
        const entry = try self.entryFor(path);
        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.exists_known) return entry.exists;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return false;

        const io = self.io orelse return error.FileIoUnavailable;
        // lstat-based existence (matching Nix): the final path component exists
        // even if it is a broken symlink, and a trailing `/`/`/.` on a
        // non-directory does not exist.
        const stat = self.lstat(io, host_path.path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                entry.exists_known = true;
                entry.exists = false;
                entry.is_dir_following = false;
                return false;
            },
            else => return err,
        };

        entry.exists_known = true;
        entry.exists = true;
        const kind = fileKindFromStd(stat.kind);
        entry.kind = kind;
        if (kind != .symlink) entry.is_dir_following = kind == .directory;
        return true;
    }

    /// Whether `path`, following symlinks, is a directory. A trailing `/`/`/.`
    /// in `pathExists` requires a directory, and (unlike `fileType`'s lstat)
    /// must resolve a final symlink to its target.
    pub fn isDirectoryFollowing(self: *FileCache, path: []const u8) !bool {
        const result = self.isDirectoryFollowingImpl(path);
        if (result) |is_dir| self.note(path, .{ .directory_following = is_dir }) else |_| {}
        return result;
    }

    fn isDirectoryFollowingImpl(self: *FileCache, path: []const u8) !bool {
        const entry = try self.entryFor(path);
        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.is_dir_following) |is_dir| return is_dir;
        if (entry.kind) |kind| {
            if (kind != .symlink) {
                const is_dir = kind == .directory;
                entry.is_dir_following = is_dir;
                return is_dir;
            }
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return false;
        const io = self.io orelse return error.FileIoUnavailable;
        const stat = self.statFollowing(io, host_path.path) catch |err| {
            if (err == error.RestrictedInPureEval) return err;
            entry.is_dir_following = false;
            return false;
        };
        const is_dir = stat.kind == .directory;
        entry.is_dir_following = is_dir;
        return is_dir;
    }

    /// Trap: deliberately UNcached existence probe. Used by import-from-
    /// derivation to decide whether a demanded store path still needs building,
    /// WITHOUT memoizing the result — a path that becomes valid after an
    /// on-demand build must not be pinned to a stale `false` (as `pathExists`
    /// would). `path` must be absolute (store paths always are).
    pub fn existsUncached(self: *FileCache, path: []const u8) !bool {
        const io = self.io orelse return error.FileIoUnavailable;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(path, &buf);
        if (host_path.hidden) return false;
        _ = self.statFollowing(io, host_path.path) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    pub fn readFile(self: *FileCache, path: []const u8) ![]const u8 {
        const result = self.readFileImpl(path);
        self.note(path, .{ .contents = result catch null });
        return result;
    }

    fn readFileImpl(self: *FileCache, path: []const u8) ![]const u8 {
        const entry = try self.entryFor(path);
        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.contents) |contents| return contents.bytes();
        if (entry.is_dir_following) |is_dir| if (is_dir) return error.IsDir;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return error.FileNotFound;

        const io = self.io orelse return error.FileIoUnavailable;
        // RSS attribution: cached source texts live for the evaluator's
        // lifetime — big ones (≥64 KB) get their own bucket.
        const prev_tag = vma.setAllocTag(.file_cache);
        defer _ = vma.setAllocTag(prev_tag);
        const contents = self.readBytes(io, host_path.path) catch |err| {
            if (err == error.IsDir) {
                entry.exists_known = true;
                entry.exists = true;
                entry.is_dir_following = true;
            }
            return err;
        };
        const handle = try ImmutableBytes.fromOwned(self.allocator, contents);

        entry.exists_known = true;
        entry.exists = true;
        entry.is_dir_following = false;
        entry.contents = handle;
        // Do NOT stamp `kind`: reading follows symlinks, but `kind` is the
        // lstat kind (a symlink-to-regular must still serialize as a symlink
        // node — stamping .regular here poisoned NAR hashing of any tree
        // whose symlinked .nix files were imported first).
        return handle.bytes();
    }

    /// Write `data` to `path` (flake lock generation) and publish the same bytes
    /// into the immutable read cache. The replacement is fully allocated before
    /// host or cache state changes; readers of this path serialize on its entry.
    pub fn writeFile(self: *FileCache, path: []const u8, data: []const u8) !void {
        const io = self.io orelse return error.FileIoUnavailable;
        const owned = try self.allocator.dupe(u8, data);
        var replacement = try ImmutableBytes.fromOwned(self.allocator, owned);
        errdefer replacement.release();

        const entry = try self.entryFor(path);
        // A mounted tree stands in for a read-only store path.
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if ((try self.host(entry.path, &buf)).mounted) return error.ReadOnlyFileSystem;
        entry.mu.lock();
        var located = self.locate(io, entry.path, true) catch |err| {
            entry.mu.unlock();
            return err;
        };
        defer located.close(io);
        located.dir.writeFile(io, .{ .sub_path = located.leaf(), .data = data }) catch |err| {
            entry.mu.unlock();
            return err;
        };
        if (entry.contents) |*contents| contents.release();
        if (entry.dir_entries) |entries| self.freeDirEntries(entries);
        entry.contents = replacement;
        entry.dir_entries = null;
        entry.exists_known = true;
        entry.exists = true;
        entry.is_dir_following = false;
        // See readFile: writes follow a final symlink; `kind` stays lstat-only.
        entry.mu.unlock();

        self.invalidateParentListing(entry.path);
    }

    /// Return a retained immutable handle for a file, populating the same
    /// cache entry used by `readFile` on a cold miss.
    pub fn retainFile(self: *FileCache, path: []const u8) !ImmutableBytes {
        const result = self.retainFileImpl(path);
        self.note(path, .{ .contents = if (result) |handle| handle.bytes() else |_| null });
        return result;
    }

    fn retainFileImpl(self: *FileCache, path: []const u8) !ImmutableBytes {
        const entry = try self.entryFor(path);
        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.contents) |contents| return contents.retain();
        if (entry.is_dir_following) |is_dir| if (is_dir) return error.IsDir;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return error.FileNotFound;

        const io = self.io orelse return error.FileIoUnavailable;
        const prev_tag = vma.setAllocTag(.file_cache);
        defer _ = vma.setAllocTag(prev_tag);
        const owned = self.readBytes(io, host_path.path) catch |err| {
            if (err == error.IsDir) {
                entry.exists_known = true;
                entry.exists = true;
                entry.is_dir_following = true;
            }
            return err;
        };
        const handle = try ImmutableBytes.fromOwned(self.allocator, owned);

        entry.exists_known = true;
        entry.exists = true;
        entry.is_dir_following = false;
        entry.contents = handle;
        // See readFile: `kind` stays lstat-only.
        return handle.retain();
    }

    /// A regular file's contents as NAR serialization takes them: the cached
    /// bytes when the file is at most `stream_min_bytes` (read and cached
    /// here on a miss, exactly as `readFile` would, under `.cache` while the
    /// ingest budget lasts), else an open file for `streamContents` to copy
    /// out without holding it.
    pub const Contents = union(enum) {
        bytes: []const u8,
        stream: Stream,
    };

    pub const Stream = struct {
        file: std.Io.File,
        /// From the open file's stat; `streamContents` copies exactly this
        /// many bytes and fails if the file no longer has that length.
        size: u64,

        pub fn close(self: Stream, io: std.Io) void {
            self.file.close(io);
        }
    };

    pub fn openContents(self: *FileCache, path: []const u8, policy: ContentsPolicy) !Contents {
        const result = self.openContentsImpl(path, policy);
        // A streamed file is noted once `streamContents` has seen its bytes.
        if (result) |contents| switch (contents) {
            .bytes => |bytes| self.note(path, .{ .contents = bytes }),
            .stream => {},
        } else |_| self.note(path, .{ .contents = null });
        return result;
    }

    fn openContentsImpl(self: *FileCache, path: []const u8, policy: ContentsPolicy) !Contents {
        const entry = try self.entryFor(path);
        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.contents) |contents| return .{ .bytes = contents.bytes() };
        if (entry.is_dir_following) |is_dir| if (is_dir) return error.IsDir;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return error.FileNotFound;

        const io = self.io orelse return error.FileIoUnavailable;
        var located = try self.locate(io, host_path.path, true);
        defer located.close(io);
        var file = located.dir.openFile(io, located.leaf(), .{ .follow_symlinks = !located.confined }) catch |err|
            return if (located.confined) refuseSymlink(located.dir, io, located.leaf(), err) else err;
        var keep_open = false;
        defer if (!keep_open) file.close(io);
        const stat = try file.stat(io);
        if (stat.kind == .directory) {
            entry.exists_known = true;
            entry.exists = true;
            entry.is_dir_following = true;
            return error.IsDir;
        }
        if (stat.kind == .file and (stat.size > stream_min_bytes or !self.chargeIngestCache(policy, stat.size))) {
            keep_open = true;
            return .{ .stream = .{ .file = file, .size = stat.size } };
        }

        const prev_tag = vma.setAllocTag(.file_cache);
        defer _ = vma.setAllocTag(prev_tag);
        const owned = try readOpenFile(self.allocator, io, file, stat);
        const handle = try ImmutableBytes.fromOwned(self.allocator, owned);
        entry.exists_known = true;
        entry.exists = true;
        entry.is_dir_following = false;
        entry.contents = handle;
        // See readFile: `kind` stays lstat-only.
        return .{ .bytes = handle.bytes() };
    }

    /// Reserve `size` bytes of the ingest cache budget for a file about to be
    /// cached; false (reserving nothing) when the policy or budget forbids it.
    fn chargeIngestCache(self: *FileCache, policy: ContentsPolicy, size: u64) bool {
        if (policy == .transient) return false;
        const len = std.math.cast(usize, size) orelse return false;
        var spent = self.ingest_cached.load(.monotonic);
        while (true) {
            if (len > self.ingest_cache_budget -| spent) return false;
            spent = self.ingest_cached.cmpxchgWeak(spent, spent + len, .monotonic, .monotonic) orelse return true;
        }
    }

    /// The whole of an already open file: one positional read of its stat
    /// size when it has one (the common case), else read to its end.
    fn readOpenFile(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, stat: std.Io.File.Stat) ![]u8 {
        if (stat.kind == .file and stat.size > 0) {
            const len: usize = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
            const owned = try allocator.alloc(u8, len);
            errdefer allocator.free(owned);
            const n = try file.readPositionalAll(io, owned, 0);
            if (n == len) return owned;
            return allocator.realloc(owned, n);
        }
        var read_buf: [4096]u8 = undefined;
        var reader = file.readerStreaming(io, &read_buf);
        return reader.interface.allocRemaining(allocator, .unlimited) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
            error.OutOfMemory, error.StreamTooLong => |e| return e,
        };
    }

    /// The chunk size `streamContents` callers should provide.
    pub const stream_chunk_bytes = 256 * 1024;

    /// Copy exactly `stream.size` bytes of `path` (opened by `openContents`)
    /// to `writer` through `chunk` (caller scratch, reused across files),
    /// then note them as `path`'s contents. A file that is shorter or longer
    /// than its stat by the end fails with `error.FileChangedWhileReading`
    /// rather than serializing a NAR whose length prefix lies.
    pub fn streamContents(self: *FileCache, path: []const u8, stream: Stream, writer: *std.Io.Writer, chunk: []u8) !void {
        std.debug.assert(chunk.len > 0);
        const io = self.io orelse return error.FileIoUnavailable;
        var digest: ContentsDigest = .{};
        var offset: u64 = 0;
        while (offset < stream.size) {
            const want: usize = @intCast(@min(chunk.len, stream.size - offset));
            const n = try stream.file.readPositional(io, &.{chunk[0..want]}, offset);
            if (n == 0) return error.FileChangedWhileReading;
            digest.update(chunk[0..n]);
            try writer.writeAll(chunk[0..n]);
            offset += n;
        }
        var probe: [1]u8 = undefined;
        if (try stream.file.readPositional(io, &.{&probe}, offset) != 0) return error.FileChangedWhileReading;
        self.note(path, .{ .contents_digest = digest.final() });
    }

    /// Seed the cache so `path` resolves to `contents` as a regular file,
    /// without touching the host filesystem. Used to make a fixed-output store
    /// path readable in storeless eval — its bytes are already known from the
    /// fetch — so `builtins.readFile`/`readFileType` on a `fetchurl` result
    /// behave as they would against Nix's realized store. A no-op if the entry
    /// is already populated.
    pub fn provideRegular(self: *FileCache, path: []const u8, contents: ImmutableBytes) !void {
        const entry = try self.entryFor(path);
        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.contents != null) return;
        entry.contents = contents.retain();
        entry.exists_known = true;
        entry.exists = true;
        entry.kind = .regular;
        entry.is_dir_following = false;
    }

    pub fn fileType(self: *FileCache, path: []const u8) !FileKind {
        const result = self.fileTypeImpl(path);
        self.note(path, .{ .kind = result catch null });
        return result;
    }

    fn fileTypeImpl(self: *FileCache, path: []const u8) !FileKind {
        const entry = try self.entryFor(path);
        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.kind) |kind| return kind;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return error.FileNotFound;

        const io = self.io orelse return error.FileIoUnavailable;
        const stat = self.lstat(io, host_path.path) catch |err| switch (err) {
            error.FileNotFound => {
                entry.exists_known = true;
                entry.exists = false;
                entry.is_dir_following = false;
                return err;
            },
            else => return err,
        };
        const kind = fileKindFromStd(stat.kind);
        entry.exists_known = true;
        entry.exists = true;
        entry.kind = kind;
        if (kind != .symlink) entry.is_dir_following = kind == .directory;
        return kind;
    }

    /// Trap: deliberately UNcached. Unlike `readFile`/`fileType`/`readDir`,
    /// this does not take the per-entry mutex or memoize on the `Entry`; it
    /// stats the file fresh on every call.
    pub fn isExecutable(self: *FileCache, path: []const u8) !bool {
        const result = self.isExecutableImpl(path);
        self.note(path, .{ .executable = result catch null });
        return result;
    }

    fn isExecutableImpl(self: *FileCache, path: []const u8) !bool {
        const entry = try self.entryFor(path);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return error.FileNotFound;
        const io = self.io orelse return error.FileIoUnavailable;
        const stat = try self.lstat(io, host_path.path);
        return @TypeOf(stat.permissions).has_executable_bit and stat.permissions.toMode() & 0o111 != 0;
    }

    /// Trap: deliberately UNcached. Unlike `readFile`/`fileType`/`readDir`,
    /// this does not take the per-entry mutex or memoize on the `Entry`; it
    /// re-reads the symlink target fresh on every call and returns a newly
    /// allocated copy owned by `allocator`.
    pub fn readLink(self: *FileCache, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        const result = self.readLinkImpl(allocator, path);
        self.note(path, .{ .link = result catch null });
        return result;
    }

    fn readLinkImpl(self: *FileCache, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        const entry = try self.entryFor(path);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return error.FileNotFound;
        const io = self.io orelse return error.FileIoUnavailable;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var located = try self.locate(io, host_path.path, false);
        defer located.close(io);
        const len = try located.dir.readLink(io, located.leaf(), &buffer);
        return allocator.dupe(u8, buffer[0..len]);
    }

    pub fn readDir(self: *FileCache, path: []const u8) ![]DirEntry {
        return self.readDirCold(path, null);
    }

    /// `readDir` that also reports whether THIS call did the I/O (a cold
    /// miss) vs returning the cached listing. Exactly one caller observes
    /// `cold = true` per path — concurrent readers of the same path
    /// serialise on the entry mutex and see the populated cache. Used by
    /// the readDir-children prefetch hook to fire once per directory.
    pub fn readDirCold(self: *FileCache, path: []const u8, cold: ?*bool) ![]DirEntry {
        const result = self.readDirColdImpl(path, cold);
        self.note(path, .{ .listing = if (result) |entries| entries else |_| null });
        return result;
    }

    fn readDirColdImpl(self: *FileCache, path: []const u8, cold: ?*bool) ![]DirEntry {
        const entry = try self.entryFor(path);
        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.dir_entries) |listing| return listing.entries;
        if (cold) |c| c.* = true;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const host_path = try self.host(entry.path, &buf);
        if (host_path.hidden) return error.FileNotFound;
        const hidden_name = host_path.hidden_name;

        const io = self.io orelse return error.FileIoUnavailable;
        var located = try self.locate(io, host_path.path, true);
        defer located.close(io);
        var dir = located.dir.openDir(io, located.leaf(), .{ .iterate = true, .follow_symlinks = !located.confined }) catch |err|
            return if (located.confined) refuseSymlink(located.dir, io, located.leaf(), err) else err;
        defer dir.close(io);

        const RawSpan = struct { off: usize, len: usize, kind: FileKind };
        var spans: std.ArrayListUnmanaged(RawSpan) = .empty;
        defer spans.deinit(self.allocator);
        var name_bytes: std.ArrayListUnmanaged(u8) = .empty;
        defer name_bytes.deinit(self.allocator);

        var dir_buf: [32 * 1024]u8 align(@alignOf(usize)) = undefined;
        var reader: std.Io.Dir.Reader = .{
            .dir = dir,
            // Freshly opened directory handle: skip the redundant lseek(0).
            .state = .reading,
            .buffer = &dir_buf,
            .index = 0,
            .end = 0,
        };
        var batch: [64]std.Io.Dir.Entry = undefined;
        while (true) {
            const n = try reader.read(io, &batch);
            if (n == 0) {
                if (reader.state == .finished) break;
                continue;
            }
            for (batch[0..n]) |dir_entry| {
                if (hidden_name) |hidden| if (std.mem.eql(u8, dir_entry.name, hidden)) continue;
                const off = name_bytes.items.len;
                try name_bytes.appendSlice(self.allocator, dir_entry.name);
                try spans.append(self.allocator, .{
                    .off = off,
                    .len = dir_entry.name.len,
                    .kind = fileKindFromStd(dir_entry.kind),
                });
            }
        }

        const name_slab = try name_bytes.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(name_slab);
        const owned_entries = try self.allocator.alloc(DirEntry, spans.items.len);
        for (spans.items, owned_entries) |sp, *dst| {
            dst.* = .{
                .name = name_slab[sp.off .. sp.off + sp.len],
                .kind = sp.kind,
            };
        }

        entry.exists_known = true;
        entry.exists = true;
        entry.is_dir_following = true;
        // See readFile: openDir follows symlinks; `kind` stays lstat-only.
        entry.dir_entries = .{ .entries = owned_entries, .name_slab = name_slab };
        return owned_entries;
    }

    fn entryFor(self: *FileCache, path: []const u8) !*Entry {
        self.map_mu.lock();
        if (self.entries.get(path)) |entry| {
            self.map_mu.unlock();
            return entry;
        }
        // We need to insert. Hold the map mutex through canonicalise +
        // alloc + insert; releasing in the middle would let another
        // worker race in with the same path, and we'd both allocate
        // entries.
        defer self.map_mu.unlock();

        const canonical = try self.canonicalPath(path);
        errdefer self.allocator.free(canonical);

        // Recheck under the lock — `path` and the canonical form may
        // differ, and another worker could have inserted the
        // canonical key while we were normalising.
        if (self.entries.get(canonical)) |entry| {
            self.allocator.free(canonical);
            return entry;
        }

        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .path = canonical };

        try self.entries.put(self.allocator, canonical, entry);
        return entry;
    }

    fn canonicalPath(self: *FileCache, path: []const u8) ![]u8 {
        if (!std.fs.path.isAbsolute(path)) return error.RelativePath;
        if (!needsNormalize(path)) return self.allocator.dupe(u8, path);
        return std.fs.path.resolve(self.allocator, &.{path});
    }

    fn invalidateParentListing(self: *FileCache, path: []const u8) void {
        const parent_path = std.fs.path.dirname(path) orelse return;
        self.map_mu.lock();
        const parent = self.entries.get(parent_path);
        self.map_mu.unlock();
        const entry = parent orelse return;

        entry.mu.lock();
        defer entry.mu.unlock();
        if (entry.dir_entries) |entries| {
            self.freeDirEntries(entries);
            entry.dir_entries = null;
        }
    }

    fn needsNormalize(path: []const u8) bool {
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return true;
        }
        return false;
    }

    fn freeDirEntries(self: *FileCache, listing: DirListing) void {
        self.allocator.free(listing.name_slab);
        self.allocator.free(listing.entries);
    }

    fn fileKindFromStd(kind: std.Io.File.Kind) FileKind {
        return switch (kind) {
            .file => .regular,
            .directory => .directory,
            .sym_link => .symlink,
            else => .unknown,
        };
    }
};

const CountingAllocator = struct {
    child: std.mem.Allocator,
    tracked_payload_ptr: std.atomic.Value(usize) = .init(0),
    payload_free_count: std.atomic.Value(usize) = .init(0),

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn init(child: std.mem.Allocator) CountingAllocator {
        return .{ .child = child };
    }

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn trackPayload(self: *CountingAllocator, payload: []u8) void {
        std.debug.assert(self.tracked_payload_ptr.load(.seq_cst) == 0);
        self.tracked_payload_ptr.store(@intFromPtr(payload.ptr), .seq_cst);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const is_payload = @intFromPtr(buf.ptr) == self.tracked_payload_ptr.load(.seq_cst);
        self.child.rawFree(buf, alignment, ret_addr);
        if (is_payload) _ = self.payload_free_count.fetchAdd(1, .monotonic);
    }
};

fn makeOwnedBytes(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const owned = try allocator.alloc(u8, bytes.len);
    @memcpy(owned, bytes);
    return owned;
}

fn hammerRetainRelease(shared: *FileCache.ImmutableBytes, iterations: usize) void {
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var retained = shared.retain();
        std.debug.assert(std.mem.eql(u8, retained.bytes(), "thread-safe"));
        retained.release();
    }
}

test "FileCache.ImmutableBytes.fromOwned preserves pointer and frees once" {
    var counting = CountingAllocator.init(std.testing.allocator);
    const payload_allocator = counting.allocator();
    const original = "payload-transfer";
    const owned = try makeOwnedBytes(payload_allocator, original);
    const original_ptr = @intFromPtr(owned.ptr);
    counting.trackPayload(owned);

    var payload = try FileCache.ImmutableBytes.fromOwned(payload_allocator, owned);
    try std.testing.expectEqual(original_ptr, @intFromPtr(payload.bytes().ptr));
    try std.testing.expectEqualStrings(original, payload.bytes());
    try std.testing.expectEqual(@as(usize, 0), counting.payload_free_count.load(.seq_cst));

    payload.release();
    try std.testing.expectEqual(@as(usize, 1), counting.payload_free_count.load(.seq_cst));
}

test "FileCache.ImmutableBytes retain release holds bytes until final release" {
    var counting = CountingAllocator.init(std.testing.allocator);
    const payload_allocator = counting.allocator();
    const original = "retained-payload";
    const owned = try makeOwnedBytes(payload_allocator, original);
    const original_ptr = @intFromPtr(owned.ptr);
    counting.trackPayload(owned);

    var payload = try FileCache.ImmutableBytes.fromOwned(payload_allocator, owned);
    var retained = payload.retain();

    try std.testing.expectEqual(original_ptr, @intFromPtr(payload.bytes().ptr));
    try std.testing.expectEqual(@intFromPtr(payload.bytes().ptr), @intFromPtr(retained.bytes().ptr));
    payload.release();
    try std.testing.expectEqual(@as(usize, 0), counting.payload_free_count.load(.seq_cst));
    try std.testing.expectEqualStrings(original, retained.bytes());

    retained.release();
    try std.testing.expectEqual(@as(usize, 1), counting.payload_free_count.load(.seq_cst));
}

test "FileCache aliases share blob pointers and metadata" {
    var counting = CountingAllocator.init(std.testing.allocator);
    const payload_allocator = counting.allocator();
    var cache = FileCache.init(std.testing.allocator);
    const original = "shared-alias-payload";
    const owned = try makeOwnedBytes(payload_allocator, original);
    const original_ptr = @intFromPtr(owned.ptr);
    counting.trackPayload(owned);

    var payload = try FileCache.ImmutableBytes.fromOwned(payload_allocator, owned);
    var alias_seed = payload.retain();

    try cache.provideRegular("/virtual/cache-alpha", payload);
    try cache.provideRegular("/virtual/cache-beta", alias_seed);
    payload.release();
    alias_seed.release();
    try std.testing.expectEqual(@as(usize, 0), counting.payload_free_count.load(.seq_cst));

    try std.testing.expect(try cache.pathExists("/virtual/cache-alpha"));
    try std.testing.expect(try cache.pathExists("/virtual/cache-beta"));
    try std.testing.expectEqual(FileCache.FileKind.regular, try cache.fileType("/virtual/cache-alpha"));
    try std.testing.expectEqual(FileCache.FileKind.regular, try cache.fileType("/virtual/cache-beta"));

    const alpha_read = try cache.readFile("/virtual/cache-alpha");
    const beta_read = try cache.readFile("/virtual/cache-beta");
    try std.testing.expectEqual(original_ptr, @intFromPtr(alpha_read.ptr));
    try std.testing.expectEqual(@intFromPtr(alpha_read.ptr), @intFromPtr(beta_read.ptr));
    try std.testing.expectEqualStrings(original, alpha_read);
    try std.testing.expectEqualStrings(original, beta_read);

    var retained_alpha = try cache.retainFile("/virtual/cache-alpha");
    var retained_beta = try cache.retainFile("/virtual/cache-beta");
    try std.testing.expectEqual(original_ptr, @intFromPtr(retained_alpha.bytes().ptr));
    try std.testing.expectEqual(@intFromPtr(retained_alpha.bytes().ptr), @intFromPtr(retained_beta.bytes().ptr));

    retained_alpha.release();
    retained_beta.release();
    try std.testing.expectEqual(@as(usize, 0), counting.payload_free_count.load(.seq_cst));
    cache.deinit();
    try std.testing.expectEqual(@as(usize, 1), counting.payload_free_count.load(.seq_cst));
}

test "FileCache.ImmutableBytes concurrent retain release frees once" {
    var counting = CountingAllocator.init(std.testing.allocator);
    const payload_allocator = counting.allocator();
    const owned = try makeOwnedBytes(payload_allocator, "thread-safe");
    const original_ptr = @intFromPtr(owned.ptr);
    counting.trackPayload(owned);
    var payload = try FileCache.ImmutableBytes.fromOwned(payload_allocator, owned);
    try std.testing.expectEqual(original_ptr, @intFromPtr(payload.bytes().ptr));

    const thread_count = 4;
    var threads: [thread_count]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, hammerRetainRelease, .{ &payload, 2_000 + index });
    }
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(@as(usize, 0), counting.payload_free_count.load(.seq_cst));
    payload.release();
    try std.testing.expectEqual(@as(usize, 1), counting.payload_free_count.load(.seq_cst));
}

test "FileCache provideRegular idempotent seeding preserves payload pointer without leaks" {
    var counting = CountingAllocator.init(std.testing.allocator);
    const payload_allocator = counting.allocator();
    var cache = FileCache.init(std.testing.allocator);
    const original = "idempotent-payload";
    const owned = try makeOwnedBytes(payload_allocator, original);
    const original_ptr = @intFromPtr(owned.ptr);
    counting.trackPayload(owned);

    var payload = try FileCache.ImmutableBytes.fromOwned(payload_allocator, owned);
    var duplicate_seed = payload.retain();

    try cache.provideRegular("/virtual/cache-dup", payload);
    try cache.provideRegular("/virtual/cache-dup", duplicate_seed);
    payload.release();
    duplicate_seed.release();
    try std.testing.expectEqual(@as(usize, 0), counting.payload_free_count.load(.seq_cst));

    const read_back = try cache.readFile("/virtual/cache-dup");
    try std.testing.expectEqual(original_ptr, @intFromPtr(read_back.ptr));
    try std.testing.expectEqualStrings(original, read_back);

    var retained = try cache.retainFile("/virtual/cache-dup");
    try std.testing.expectEqual(original_ptr, @intFromPtr(retained.bytes().ptr));
    retained.release();

    try std.testing.expectEqual(@as(usize, 0), counting.payload_free_count.load(.seq_cst));
    cache.deinit();
    try std.testing.expectEqual(@as(usize, 1), counting.payload_free_count.load(.seq_cst));
}

test "FileCache writeFile replaces cached bytes and invalidates parent listing" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "flake.lock", .data = "old" });

    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const root = try std.fs.path.resolve(testing.allocator, &.{
        cwd,
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
    });
    defer testing.allocator.free(root);
    const lock_path = try std.fs.path.join(testing.allocator, &.{ root, "flake.lock" });
    defer testing.allocator.free(lock_path);
    const added_path = try std.fs.path.join(testing.allocator, &.{ root, "added.lock" });
    defer testing.allocator.free(added_path);

    var cache = FileCache.init(testing.allocator);
    defer cache.deinit();
    cache.setIo(testing.io);

    try testing.expectEqualStrings("old", try cache.readFile(lock_path));
    _ = try cache.readDir(root);
    try cache.writeFile(lock_path, "new");
    try testing.expectEqualStrings("new", try cache.readFile(lock_path));

    try cache.writeFile(added_path, "added");
    try testing.expect(try cache.pathExists(added_path));
    try testing.expectEqual(FileCache.FileKind.regular, try cache.fileType(added_path));
    try testing.expectEqualStrings("added", try cache.readFile(added_path));

    var found_added = false;
    for (try cache.readDir(root)) |*entry| {
        try testing.expectEqual(FileCache.no_intern_id, entry.intern_id.load(.monotonic));
        entry.intern_id.store(77, .monotonic);
        if (std.mem.eql(u8, entry.name, "added.lock")) found_added = true;
    }
    try testing.expect(found_added);

    // Cached listing preserves populated `intern_id` until invalidated.
    for (try cache.readDir(root)) |*entry| {
        try testing.expectEqual(@as(u32, 77), entry.intern_id.load(.monotonic));
    }
    cache.invalidate(root);
    for (try cache.readDir(root)) |*entry| {
        try testing.expectEqual(FileCache.no_intern_id, entry.intern_id.load(.monotonic));
    }
}

test "FileCache serves a mounted store path from its host directory" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "tree/sub/.git");
    try tmp.dir.createDirPath(testing.io, "tree/.git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tree/sub/file", .data = "contents" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tree/.git/HEAD", .data = "ref" });
    try tmp.dir.symLink(testing.io, "sub/file", "tree/link", .{});
    const host = try tmp.dir.realPathFileAlloc(testing.io, "tree", testing.allocator);
    defer testing.allocator.free(host);

    var cache = FileCache.init(testing.allocator);
    defer cache.deinit();
    cache.setIo(testing.io);
    const store_path = "/nix/store/00000000000000000000000000000000-source";
    try cache.mount(store_path, host, ".git");

    try testing.expectEqualStrings("contents", try cache.readFile(store_path ++ "/sub/file"));
    try testing.expectEqualStrings("contents", try cache.readFile(store_path ++ "/link"));
    try testing.expectEqual(FileCache.FileKind.symlink, try cache.fileType(store_path ++ "/link"));
    const link = try cache.readLink(testing.allocator, store_path ++ "/link");
    defer testing.allocator.free(link);
    try testing.expectEqualStrings("sub/file", link);
    try testing.expect(try cache.pathExists(store_path));
    try testing.expect(try cache.existsUncached(store_path ++ "/sub"));

    // The hidden name is gone at every depth.
    for ([_][]const u8{ store_path, store_path ++ "/sub" }) |dir| {
        const listing = try cache.readDir(dir);
        for (listing) |entry| try testing.expect(!std.mem.eql(u8, entry.name, ".git"));
    }
    try testing.expect(!try cache.pathExists(store_path ++ "/.git"));
    try testing.expect(!try cache.existsUncached(store_path ++ "/sub/.git"));
    try testing.expectError(error.FileNotFound, cache.readFile(store_path ++ "/.git/HEAD"));

    // A mount stands in for a read-only store path.
    try testing.expectError(error.ReadOnlyFileSystem, cache.writeFile(store_path ++ "/new", "x"));
    // Paths that merely share the prefix are not in the mount.
    try testing.expect(!try cache.pathExists(store_path ++ "x"));

    // Mounting the store path again (the same tree, elsewhere) moves it, so
    // it stays readable when the first copy is gone.
    try tmp.dir.createDirPath(testing.io, "copy/sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "copy/sub/other", .data = "contents" });
    const copy = try tmp.dir.realPathFileAlloc(testing.io, "copy", testing.allocator);
    defer testing.allocator.free(copy);
    try cache.mount(store_path, copy, ".git");
    try tmp.dir.deleteTree(testing.io, "tree");
    try testing.expectEqualStrings("contents", try cache.readFile(store_path ++ "/sub/other"));
}

test "FileCache openContents caches a small file and streams a big one uncached" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "small", .data = "small" });
    {
        var file = try tmp.dir.createFile(testing.io, "big", .{});
        defer file.close(testing.io);
        try file.setLength(testing.io, FileCache.stream_min_bytes + 1);
    }
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const small = try std.fs.path.join(testing.allocator, &.{ root, "small" });
    defer testing.allocator.free(small);
    const big = try std.fs.path.join(testing.allocator, &.{ root, "big" });
    defer testing.allocator.free(big);

    var files = FileCache.init(testing.allocator);
    defer files.deinit();
    files.setIo(testing.io);

    const small_contents = try files.openContents(small, .cache);
    try testing.expectEqualStrings("small", small_contents.bytes);
    // The same cached allocation `readFile` serves.
    try testing.expectEqual(small_contents.bytes.ptr, (try files.readFile(small)).ptr);

    const big_contents = try files.openContents(big, .cache);
    const stream = big_contents.stream;
    defer stream.close(testing.io);
    try testing.expectEqual(@as(u64, FileCache.stream_min_bytes + 1), stream.size);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var chunk: [4096]u8 = undefined;
    try files.streamContents(big, stream, &sink.writer, &chunk);
    try testing.expectEqual(@as(u64, FileCache.stream_min_bytes + 1), sink.fullCount());
    try testing.expect((try files.entryFor(big)).contents == null);
}

test "FileCache openContents caches within the ingest budget and never when transient" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "aaaa" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b", .data = "bbbb" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c", .data = "cccc" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var paths: [3][]u8 = undefined;
    for (&paths, [_][]const u8{ "a", "b", "c" }) |*path, name| path.* = try std.fs.path.join(testing.allocator, &.{ root, name });
    defer for (paths) |path| testing.allocator.free(path);

    var files = FileCache.init(testing.allocator);
    defer files.deinit();
    files.setIo(testing.io);
    files.ingest_cache_budget = 6;

    // Within the budget: read whole and cached.
    try testing.expectEqualStrings("aaaa", (try files.openContents(paths[0], .cache)).bytes);
    // Past it: streamed, not cached.
    var chunk: [3]u8 = undefined;
    for ([_]ContentsPolicyCase{ .{ .path = paths[1], .policy = .cache }, .{ .path = paths[2], .policy = .transient } }) |case| {
        const stream = (try files.openContents(case.path, case.policy)).stream;
        defer stream.close(testing.io);
        var sink: std.Io.Writer.Allocating = .init(testing.allocator);
        defer sink.deinit();
        try files.streamContents(case.path, stream, &sink.writer, &chunk);
        try testing.expectEqual(@as(usize, 4), sink.written().len);
        try testing.expect((try files.entryFor(case.path)).contents == null);
    }
    // Already cached: served from the cache whatever the policy.
    try testing.expectEqualStrings("aaaa", (try files.openContents(paths[0], .transient)).bytes);
    try testing.expectEqual(@as(usize, 4), files.ingest_cached.load(.monotonic));
}

const ContentsPolicyCase = struct { path: []const u8, policy: FileCache.ContentsPolicy };

const ConfineFixture = struct {
    outside: std.testing.TmpDir,
    root: std.testing.TmpDir,
    outside_path: []u8,
    root_path: []u8,
    roots: [1][]const u8,
    cache: FileCache,

    fn init(self: *ConfineFixture) !void {
        const io = std.testing.io;
        self.outside = std.testing.tmpDir(.{});
        self.root = std.testing.tmpDir(.{});
        var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.outside_path = try std.testing.allocator.dupe(u8, outside_buf[0..try self.outside.dir.realPath(io, &outside_buf)]);
        self.root_path = try std.testing.allocator.dupe(u8, root_buf[0..try self.root.dir.realPath(io, &root_buf)]);
        self.cache = FileCache.init(std.testing.allocator);
        self.cache.setIo(io);
        self.roots = .{self.root_path};
        self.cache.confine_roots = &self.roots;
    }

    fn deinit(self: *ConfineFixture) void {
        self.cache.deinit();
        std.testing.allocator.free(self.outside_path);
        std.testing.allocator.free(self.root_path);
        self.root.cleanup();
        self.outside.cleanup();
    }

    fn inRoot(self: *ConfineFixture, comptime fmt: []const u8, args: anytype) ![]u8 {
        const tail = try std.fmt.allocPrint(std.testing.allocator, fmt, args);
        defer std.testing.allocator.free(tail);
        return std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ self.root_path, tail });
    }
};

test "FileCache under a confine root follows a symlink that stays inside the root" {
    const io = std.testing.io;
    var fx: ConfineFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.root.dir.createDir(io, "sub", .default_dir);
    try fx.root.dir.writeFile(io, .{ .sub_path = "sub/file", .data = "inside" });
    try fx.root.dir.symLink(io, "sub", "relative", .{});
    try fx.root.dir.symLink(io, "sub/file", "to-file", .{});
    try fx.root.dir.symLink(io, "../sub/file", "sub/up", .{});
    const absolute_target = try fx.inRoot("sub", .{});
    defer std.testing.allocator.free(absolute_target);
    try fx.root.dir.symLink(io, absolute_target, "absolute", .{});

    for ([_][]const u8{ "relative/file", "to-file", "absolute/file", "sub/up" }) |name| {
        const path = try fx.inRoot("{s}", .{name});
        defer std.testing.allocator.free(path);
        try std.testing.expectEqualStrings("inside", try fx.cache.readFile(path));
    }
    const dir_link = try fx.inRoot("relative", .{});
    defer std.testing.allocator.free(dir_link);
    try std.testing.expectEqual(@as(usize, 2), (try fx.cache.readDir(dir_link)).len);
    try std.testing.expect(try fx.cache.isDirectoryFollowing(dir_link));
    try std.testing.expectEqual(FileCache.FileKind.symlink, try fx.cache.fileType(dir_link));
}

test "FileCache under a confine root refuses a symlink that leaves the root" {
    const io = std.testing.io;
    var fx: ConfineFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.outside.dir.writeFile(io, .{ .sub_path = "secret", .data = "s" });
    try fx.root.dir.symLink(io, fx.outside_path, "link", .{});
    const secret_target = try std.fmt.allocPrint(std.testing.allocator, "{s}/secret", .{fx.outside_path});
    defer std.testing.allocator.free(secret_target);
    try fx.root.dir.symLink(io, secret_target, "file-link", .{});
    // A relative climb stops at the root, so it cannot reach the outside file.
    try fx.root.dir.symLink(io, "../../../../../../../../../../secret", "climb", .{});

    const through = try fx.inRoot("link/secret", .{});
    defer std.testing.allocator.free(through);
    const file_link = try fx.inRoot("file-link", .{});
    defer std.testing.allocator.free(file_link);
    const dir_link = try fx.inRoot("link", .{});
    defer std.testing.allocator.free(dir_link);
    const climb = try fx.inRoot("climb", .{});
    defer std.testing.allocator.free(climb);

    try std.testing.expectError(error.RestrictedInPureEval, fx.cache.readFile(through));
    try std.testing.expectError(error.RestrictedInPureEval, fx.cache.readFile(file_link));
    try std.testing.expectError(error.RestrictedInPureEval, fx.cache.readDir(dir_link));
    try std.testing.expectError(error.FileNotFound, fx.cache.readFile(climb));
    try std.testing.expectEqual(FileCache.FileKind.symlink, try fx.cache.fileType(dir_link));
}

test "FileCache under a confine root ends a symlink cycle" {
    const io = std.testing.io;
    var fx: ConfineFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.root.dir.symLink(io, "b", "a", .{});
    try fx.root.dir.symLink(io, "a", "b", .{});
    const path = try fx.inRoot("a", .{});
    defer std.testing.allocator.free(path);
    try std.testing.expectError(error.SymLinkLoop, fx.cache.readFile(path));
}
