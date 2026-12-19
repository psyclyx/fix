//! Public value types for source acquisition.

const std = @import("std");
const forge_mod = @import("../forge.zig");

pub const Forge = forge_mod.Forge;

pub const GitSpec = struct {
    url: []const u8,
    name: []const u8 = "source",
    rev: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    submodules: bool = false,
    all_refs: bool = false,
    shallow: bool = false,
};

pub const UrlSpec = struct {
    url: []const u8,
    name: []const u8,
    forge: ?Forge = null,
    auth_url: ?[]const u8 = null,
};

pub const TarballSpec = struct {
    url: []const u8,
    name: []const u8 = "source",
    forge: ?Forge = null,
    metadata_url: ?[]const u8 = null,
    metadata_ref: ?[]const u8 = null,
    metadata_head_url: ?[]const u8 = null,
    resolved_rev: ?[]const u8 = null,
    resolved_url_template: ?[]const u8 = null,
    serialize_nar: bool = false,
};

pub const MercurialSpec = struct {
    url: []const u8,
    name: []const u8 = "source",
    rev: ?[]const u8 = null,
};

pub const Reporter = struct {
    ctx: *anyopaque,
    report: *const fn (ctx: *anyopaque, downloaded: u64, total: u64) void,

    pub fn emit(self: ?Reporter, downloaded: u64, total: u64) void {
        if (self) |reporter| reporter.report(reporter.ctx, downloaded, total);
    }
};

/// Why a fetch failed, in words: the specific fault a transport collapsed
/// into one of the coarse `Fetch*` error names (which `retryable()` and
/// callers switch on), plus whatever short context the transport had. A
/// fixed buffer, so recording a failure never allocates on a path that may
/// be failing for lack of memory; overlong text is truncated.
pub const Failure = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Failure, comptime fmt: []const u8, args: anytype) void {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        writer.print(fmt, args) catch {};
        self.len = writer.end;
    }

    pub fn clear(self: *Failure) void {
        self.len = 0;
    }

    pub fn text(self: *const Failure) ?[]const u8 {
        return if (self.len == 0) null else self.buffer[0..self.len];
    }
};

pub const UrlResult = struct {
    path: []u8,
    hash: []u8,
    cached: bool = false,

    pub fn deinit(self: UrlResult, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.hash);
    }
};

pub const TarballNar = struct {
    bytes: []u8,
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
};

pub const ForgeMetadata = struct {
    rev: []u8,
    last_modified: i64,
    last_modified_date: []u8,

    pub fn deinit(self: ForgeMetadata, allocator: std.mem.Allocator) void {
        allocator.free(self.rev);
        allocator.free(self.last_modified_date);
    }
};

pub const TarballResult = struct {
    path: []u8,
    nar_payload: ?TarballNar,
    forge_metadata: ?ForgeMetadata,
    /// The newest mtime of the archive's entries (Nix's `lastModified`).
    last_modified: i64 = 0,
    cached: bool = false,

    pub fn deinit(self: TarballResult, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.nar_payload) |payload| allocator.free(payload.bytes);
        if (self.forge_metadata) |metadata| metadata.deinit(allocator);
    }
};

pub const GitResult = struct {
    out_path: []u8,
    rev: []u8,
    short_rev: []u8,
    rev_count: i64,
    last_modified: i64,
    last_modified_date: []u8,
    submodules: bool,
    /// A local worktree with uncommitted tracked changes; `rev` is its HEAD.
    dirty: bool = false,
    /// Served from the fetch cache without contacting the remote: a pinned
    /// rev already cloned, or a ref still within `tarball-ttl`. A local
    /// repository is snapshotted afresh on every fetch, so it never is.
    cached: bool = false,

    pub fn deinit(self: GitResult, allocator: std.mem.Allocator) void {
        allocator.free(self.out_path);
        allocator.free(self.rev);
        allocator.free(self.short_rev);
        allocator.free(self.last_modified_date);
    }
};

pub const MercurialResult = struct {
    out_path: []u8,
    rev: []u8,
    short_rev: []u8,

    pub fn deinit(self: MercurialResult, allocator: std.mem.Allocator) void {
        allocator.free(self.out_path);
        allocator.free(self.rev);
        allocator.free(self.short_rev);
    }
};
