//! Incremental evaluation: mutable host inputs, their fingerprints, and the
//! revision step (see docs/incremental.md and runtime/incremental.zig).
//!
//! An *input* is one host path outside the store, observed through the
//! engine's `FileCache` in one or more aspects (existence, kind, contents,
//! listing, link target, executable bit). Store paths are immutable and are
//! never inputs. Each input owns one bit of the 64-bit footprint space; the
//! first `exact_bits` inputs get a private bit and later ones share a hashed
//! overflow bit (sound, merely coarser).
//!
//! A revision re-reads every observed aspect of every input from the host,
//! compares it with the fingerprint of what evaluation saw (content hashes,
//! so an untouched save is not a change), and reports the changed bits.

const std = @import("std");
const SpinMutex = @import("base").sync.SpinMutex;
const FileCache = @import("store").FileCache;
const Footprint = @import("runtime").incremental.Footprint;

pub const exact_bits: u32 = 56;
const overflow_bits: u32 = 64 - exact_bits;

pub const Aspect = enum(u3) {
    exists,
    kind,
    directory_following,
    contents,
    listing,
    link,
    executable,

    fn of(observation: FileCache.Observation) Aspect {
        return switch (observation) {
            .exists => .exists,
            .kind => .kind,
            .directory_following => .directory_following,
            .contents, .contents_digest => .contents,
            .listing => .listing,
            .link => .link,
            .executable => .executable,
        };
    }
};
const aspect_count = @typeInfo(Aspect).@"enum".field_names.len;

pub const Input = struct {
    path: []u8,
    bit: Footprint,
    index: u32,
    observed: u8 = 0,
    /// Changed in the latest refresh.
    changed: bool = false,
    fingerprints: [aspect_count]u64 = @splat(0),

    fn has(self: *const Input, aspect: Aspect) bool {
        return self.observed & (@as(u8, 1) << @backingInt(aspect)) != 0;
    }
};

/// Fingerprint an observation. Distinct observations hash differently with
/// overwhelming probability; equal ones always hash equal.
pub fn fingerprint(observation: FileCache.Observation) u64 {
    var h = std.hash.Wyhash.init(@backingInt(Aspect.of(observation)));
    switch (observation) {
        .exists => |e| h.update(&.{@intFromBool(e)}),
        .kind => |k| h.update(&.{if (k) |kind| @as(u8, @backingInt(kind)) + 1 else 0}),
        .directory_following => |d| h.update(&.{@intFromBool(d)}),
        // Held and streamed contents fingerprint alike: both by the digest
        // `FileCache` defines, so reading a file whole and streaming it
        // (as NAR serialization does past `stream_min_bytes`) agree.
        .contents => |c| fingerprintContents(&h, if (c) |bytes| FileCache.contentsDigest(bytes) else null),
        .contents_digest => |d| fingerprintContents(&h, d),
        .listing => |l| if (l) |entries| {
            h.update(&.{1});
            // Listings are unordered; hash a sorted projection.
            var acc: u64 = 0;
            for (entries) |entry| {
                var eh = std.hash.Wyhash.init(@backingInt(entry.kind));
                eh.update(entry.name);
                acc +%= eh.final();
            }
            h.update(std.mem.asBytes(&acc));
            h.update(std.mem.asBytes(&entries.len));
        } else h.update(&.{0}),
        .link => |l| if (l) |target| {
            h.update(&.{1});
            h.update(target);
        } else h.update(&.{0}),
        .executable => |x| h.update(&.{if (x) |e| @as(u8, @intFromBool(e)) + 1 else 0}),
    }
    return h.final();
}

fn fingerprintContents(h: *std.hash.Wyhash, digest: ?u64) void {
    if (digest) |d| {
        h.update(&.{1});
        h.update(std.mem.asBytes(&d));
    } else h.update(&.{0});
}

pub const Changes = struct {
    mask: Footprint = 0,
    /// Canonical paths of the changed inputs (owned by `Inputs`).
    paths: []const []const u8 = &.{},
};

pub const Inputs = struct {
    allocator: std.mem.Allocator,
    store_dir: []const u8,
    mu: SpinMutex = .{},
    map: std.StringHashMapUnmanaged(*Input) = .empty,
    list: std.ArrayListUnmanaged(*Input) = .empty,
    changed: std.ArrayListUnmanaged([]const u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, store_dir: []const u8) Inputs {
        return .{ .allocator = allocator, .store_dir = store_dir };
    }

    pub fn deinit(self: *Inputs) void {
        for (self.list.items) |input| {
            self.allocator.free(input.path);
            self.allocator.destroy(input);
        }
        self.list.deinit(self.allocator);
        self.map.deinit(self.allocator);
        self.changed.deinit(self.allocator);
    }

    /// Whether a host path can change under a running engine. Store paths
    /// are content-addressed and immutable.
    pub fn mutable(self: *const Inputs, path: []const u8) bool {
        if (!std.fs.path.isAbsolute(path)) return false;
        if (std.mem.startsWith(u8, path, self.store_dir) and
            (path.len == self.store_dir.len or path[self.store_dir.len] == '/')) return false;
        return true;
    }

    fn bitFor(index: usize, path: []const u8) Footprint {
        if (index < exact_bits) return @as(Footprint, 1) << @intCast(index);
        const slot = std.hash.Wyhash.hash(0x5eed, path) % overflow_bits;
        return @as(Footprint, 1) << @intCast(exact_bits + slot);
    }

    /// Record one observation of canonical `path`; returns its bit (0 for an
    /// immutable path). The first observation of each aspect is its baseline.
    pub const Observed = struct { bit: Footprint, index: u32 };

    pub fn observe(self: *Inputs, path: []const u8, observation: FileCache.Observation) Observed {
        if (!self.mutable(path)) return .{ .bit = 0, .index = 0 };
        const aspect = Aspect.of(observation);
        self.mu.lock();
        defer self.mu.unlock();
        const input = self.map.get(path) orelse blk: {
            const owned = self.allocator.dupe(u8, path) catch @panic("incremental: input table exhausted");
            const created = self.allocator.create(Input) catch @panic("incremental: input table exhausted");
            created.* = .{ .path = owned, .bit = bitFor(self.list.items.len, owned), .index = @intCast(self.list.items.len) };
            self.list.append(self.allocator, created) catch @panic("incremental: input table exhausted");
            self.map.put(self.allocator, owned, created) catch @panic("incremental: input table exhausted");
            break :blk created;
        };
        if (!input.has(aspect)) {
            input.fingerprints[@backingInt(aspect)] = fingerprint(observation);
            input.observed |= @as(u8, 1) << @backingInt(aspect);
        }
        return .{ .bit = input.bit, .index = input.index };
    }

    /// Whether input `index` changed in the latest `refresh`.
    pub fn changedNow(self: *const Inputs, index: u32) bool {
        return index < self.list.items.len and self.list.items[index].changed;
    }

    /// Re-create an input from a heap image, in its original order (bits are
    /// assigned by position), with the fingerprints evaluation saw then.
    pub fn restore(self: *Inputs, path: []const u8, observed: u8, fingerprints: [aspect_count]u64) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.map.contains(path)) return error.ImageMismatch;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        const input = try self.allocator.create(Input);
        errdefer self.allocator.destroy(input);
        input.* = .{ .path = owned, .bit = bitFor(self.list.items.len, owned), .index = @intCast(self.list.items.len), .observed = observed, .fingerprints = fingerprints };
        try self.list.append(self.allocator, input);
        errdefer _ = self.list.pop();
        try self.map.put(self.allocator, owned, input);
    }

    pub fn count(self: *Inputs) usize {
        self.mu.lock();
        defer self.mu.unlock();
        return self.list.items.len;
    }

    /// Re-read every observed aspect from the host and report what changed.
    /// The new state becomes the baseline. Caller holds the engine quiescent.
    pub fn refresh(self: *Inputs, io: std.Io, scratch: std.mem.Allocator) !Changes {
        self.mu.lock();
        defer self.mu.unlock();
        self.changed.clearRetainingCapacity();
        var mask: Footprint = 0;
        for (self.list.items) |input| {
            var differs = false;
            inline for (@typeInfo(Aspect).@"enum".field_values) |field_value| {
                const aspect: Aspect = @fromBackingInt(@intCast(field_value));
                if (input.has(aspect)) {
                    const now = try freshFingerprint(io, scratch, input.path, aspect);
                    if (now != input.fingerprints[field_value]) {
                        input.fingerprints[field_value] = now;
                        differs = true;
                    }
                }
            }
            input.changed = differs;
            if (differs) {
                mask |= input.bit;
                try self.changed.append(self.allocator, input.path);
            }
        }
        return .{ .mask = mask, .paths = self.changed.items };
    }
};

/// `FileCache.contentsDigest` of `path`'s bytes, read a chunk at a time so
/// no file is too big to re-check.
fn streamedDigest(io: std.Io, path: []const u8) !u64 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var digest: FileCache.ContentsDigest = .{};
    var buffer: [32 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err.?,
        };
        digest.update(chunk);
        reader.interface.toss(chunk.len);
    }
    return digest.final();
}

/// The host's current answer for one aspect, fingerprinted with the same
/// semantics `FileCache` uses when it serves a read.
fn freshFingerprint(io: std.Io, scratch: std.mem.Allocator, path: []const u8, aspect: Aspect) !u64 {
    const cwd = std.Io.Dir.cwd();
    switch (aspect) {
        .exists => {
            const exists = if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |_| true else |_| false;
            return fingerprint(.{ .exists = exists });
        },
        .kind => {
            const kind: ?FileCache.FileKind = if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |stat|
                kindOf(stat.kind)
            else |_|
                null;
            return fingerprint(.{ .kind = kind });
        },
        .directory_following => {
            const is_dir = if (cwd.statFile(io, path, .{ .follow_symlinks = true })) |stat| stat.kind == .directory else |_| false;
            return fingerprint(.{ .directory_following = is_dir });
        },
        .contents => return fingerprint(.{ .contents_digest = streamedDigest(io, path) catch null }),
        .listing => {
            var dir = cwd.openDir(io, path, .{ .iterate = true }) catch return fingerprint(.{ .listing = null });
            defer dir.close(io);
            var entries: std.ArrayListUnmanaged(FileCache.DirEntry) = .empty;
            defer {
                for (entries.items) |entry| scratch.free(entry.name);
                entries.deinit(scratch);
            }
            var iter = dir.iterate();
            while (iter.next(io) catch return fingerprint(.{ .listing = null })) |entry| {
                const name = try scratch.dupe(u8, entry.name);
                entries.append(scratch, .{ .name = name, .kind = kindOf(entry.kind) }) catch |err| {
                    scratch.free(name);
                    return err;
                };
            }
            return fingerprint(.{ .listing = entries.items });
        },
        .link => {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const len = std.Io.Dir.readLinkAbsolute(io, path, &buffer) catch return fingerprint(.{ .link = null });
            return fingerprint(.{ .link = buffer[0..len] });
        },
        .executable => {
            const stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch
                return fingerprint(.{ .executable = null });
            const exec = @TypeOf(stat.permissions).has_executable_bit and stat.permissions.toMode() & 0o111 != 0;
            return fingerprint(.{ .executable = exec });
        },
    }
}

fn kindOf(kind: std.Io.File.Kind) FileCache.FileKind {
    return switch (kind) {
        .file => .regular,
        .directory => .directory,
        .sym_link => .symlink,
        else => .unknown,
    };
}

test "inputs: store paths are immutable, others get stable bits" {
    var inputs = Inputs.init(std.testing.allocator, "/nix/store");
    defer inputs.deinit();
    try std.testing.expectEqual(@as(Footprint, 0), inputs.observe("/nix/store/abc-x/default.nix", .{ .exists = true }).bit);
    const a = inputs.observe("/home/u/a.nix", .{ .contents = "x" }).bit;
    const b = inputs.observe("/home/u/b.nix", .{ .exists = true }).bit;
    try std.testing.expect(a != 0 and b != 0 and a != b);
    try std.testing.expectEqual(a, inputs.observe("/home/u/a.nix", .{ .contents = "changed but baseline kept" }).bit);
    try std.testing.expectEqual(@as(usize, 2), inputs.count());
}

test "fingerprint: listings are order-insensitive, contents are exact" {
    var n1 = "a".*;
    var n2 = "b".*;
    const one = [_]FileCache.DirEntry{ .{ .name = &n1, .kind = .regular }, .{ .name = &n2, .kind = .directory } };
    const two = [_]FileCache.DirEntry{ .{ .name = &n2, .kind = .directory }, .{ .name = &n1, .kind = .regular } };
    try std.testing.expectEqual(fingerprint(.{ .listing = &one }), fingerprint(.{ .listing = &two }));
    try std.testing.expect(fingerprint(.{ .contents = "a" }) != fingerprint(.{ .contents = "b" }));
    try std.testing.expect(fingerprint(.{ .contents = null }) != fingerprint(.{ .contents = "" }));
}

test "fingerprint: streamed contents match held contents" {
    const bytes = "a file NAR serialization streamed rather than held";
    var digest: FileCache.ContentsDigest = .{};
    digest.update(bytes[0..7]);
    digest.update(bytes[7..]);
    try std.testing.expectEqual(fingerprint(.{ .contents = bytes }), fingerprint(.{ .contents_digest = digest.final() }));
    try std.testing.expectEqual(fingerprint(.{ .contents = null }), fingerprint(.{ .contents_digest = null }));
}
