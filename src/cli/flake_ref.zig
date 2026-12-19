//! Flake references on the command line, resolved as Nix's
//! `parseFlakeRefWithFragment` does with the working directory as base: a
//! path names the flake around it (searching up for `flake.nix`), and inside
//! a git repository it names that repository (`git+file:`, with `dir` for a
//! flake below the repository's root), so that `self` is the repository's
//! tracked files with its `rev`, as in Nix. A relative `path:` reference
//! resolves against the working directory too.

const std = @import("std");
const url = @import("fetchers").url;

/// `flake_ref` (without its `#fragment`) as a reference `builtins.getFlake`
/// takes, owned by `allocator`. References that aren't paths pass through,
/// and so does a path Nix would reject: `getFlake` reports that.
pub fn resolve(allocator: std.mem.Allocator, io: std.Io, base: ?[]const u8, flake_ref: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, flake_ref, "path:") and !std.mem.startsWith(u8, flake_ref, "path:/")) {
        const base_dir = base orelse return allocator.dupe(u8, flake_ref);
        const rest = flake_ref["path:".len..];
        const query = std.mem.indexOfScalar(u8, rest, '?') orelse rest.len;
        const abs = try std.fs.path.resolve(allocator, &.{ base_dir, rest[0..query] });
        defer allocator.free(abs);
        return std.fmt.allocPrint(allocator, "path:{s}{s}", .{ abs, rest[query..] });
    }
    if (flake_ref.len == 0 or (flake_ref[0] != '/' and flake_ref[0] != '.')) return allocator.dupe(u8, flake_ref);
    // An absolute path needs no base. Without this, a caller with no base
    // path (`fix eval --flake /abs/repo#x`) handed the bare path to getFlake,
    // which fetched it as `path:` — the whole live directory, untracked build
    // output included — instead of the repository's tracked files.
    const base_dir = if (flake_ref[0] == '/') "/" else base orelse return allocator.dupe(u8, flake_ref);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const query_start = std.mem.indexOfScalar(u8, flake_ref, '?');
    const query_text = if (query_start) |i| flake_ref[i..] else "";
    var path: []const u8 = try std.fs.path.resolve(arena, &.{ base_dir, flake_ref[0 .. query_start orelse flake_ref.len] });
    const plain = try std.mem.concat(allocator, u8, &.{ path, query_text });
    errdefer allocator.free(plain);

    if (!isDirectory(io, path)) {
        // Nix lets `/foo/bar/flake.nix` mean `/foo/bar`.
        if (!std.mem.eql(u8, std.fs.path.basename(path), "flake.nix")) return plain;
        path = std.fs.path.dirname(path) orelse return plain;
    }
    if (!try exists(arena, io, path, "flake.nix")) {
        var dir = path;
        while (true) {
            const parent = std.fs.path.dirname(dir) orelse return plain;
            if (try exists(arena, io, dir, "flake.nix")) break;
            if (try exists(arena, io, dir, ".git")) return plain;
            dir = parent;
        }
        path = dir;
    }

    var root = path;
    var subdir: []const u8 = "";
    while (std.fs.path.dirname(root)) |parent| {
        if (try exists(arena, io, root, ".git")) {
            // Nix fetches an unborn checkout as git+file too, but the git
            // transport has no revision to fetch there; keep the plain path.
            if (!hasResolvedHead(arena, io, root)) break;
            var query = if (query_start) |i| try url.decodeQuery(arena, flake_ref[i + 1 ..], true) else url.Query{};
            if (subdir.len != 0) try query.put(arena, "dir", subdir);
            if (try exists(arena, io, root, ".git/shallow")) try query.put(arena, "shallow", "1");
            const parsed: url.ParsedUrl = .{
                .scheme = "git+file",
                .authority = .{},
                .path = try url.pathToUrlPath(arena, root),
                .query = query,
            };
            allocator.free(plain);
            return allocator.dupe(u8, try parsed.toString(arena));
        }
        const name = std.fs.path.basename(root);
        subdir = if (subdir.len == 0) name else try std.mem.concat(arena, u8, &.{ name, "/", subdir });
        root = parent;
    }
    allocator.free(plain);
    return std.mem.concat(allocator, u8, &.{ path, query_text });
}

/// Whether the work tree at `root` has a HEAD the git transport can fetch.
/// `git init` leaves HEAD symbolic (`ref: refs/heads/main`) with no ref behind
/// it. Anything this cannot prove resolvable (unborn, empty, garbage, an
/// unreadable `.git`) answers false, so a broken repository degrades to a path
/// ref instead of a failed fetch. A `.git` file (linked work tree, submodule)
/// names its own gitdir and is trusted.
fn hasResolvedHead(arena: std.mem.Allocator, io: std.Io, root: []const u8) bool {
    const git_dir = std.fs.path.join(arena, &.{ root, ".git" }) catch return false;
    const stat = std.Io.Dir.cwd().statFile(io, git_dir, .{}) catch return false;
    switch (stat.kind) {
        .directory => {},
        .file => return true,
        else => return false,
    }

    const head_path = std.fs.path.join(arena, &.{ git_dir, "HEAD" }) catch return false;
    const head_raw = std.Io.Dir.cwd().readFileAlloc(io, head_path, arena, .limited(4096)) catch return false;
    const head = std.mem.trim(u8, head_raw, " \t\r\n");

    if (std.mem.startsWith(u8, head, "ref: ")) {
        const ref = std.mem.trim(u8, head["ref: ".len..], " \t");
        if (ref.len == 0) return false;
        if (exists(arena, io, git_dir, ref) catch false) return true;

        const packed_path = std.fs.path.join(arena, &.{ git_dir, "packed-refs" }) catch return false;
        const packed_refs = std.Io.Dir.cwd().readFileAlloc(io, packed_path, arena, .limited(64 << 20)) catch return false;
        var lines = std.mem.splitScalar(u8, packed_refs, '\n');
        while (lines.next()) |line| {
            const entry = std.mem.trim(u8, line, " \t\r");
            if (entry.len == 0 or entry[0] == '#' or entry[0] == '^') continue;
            const space = std.mem.indexOfScalar(u8, entry, ' ') orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, entry[space + 1 ..], " \t"), ref)) return true;
        }
        return false;
    }

    // Detached HEAD: only a full object id (SHA-1 or SHA-256) proves there is
    // a revision.
    if (head.len != 40 and head.len != 64) return false;
    for (head) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn isDirectory(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

fn exists(arena: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !bool {
    const path = try std.fs.path.join(arena, &.{ dir, name });
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

test "a path in a git repository is the repository, with dir for a subdirectory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/refs/heads/main", .data = "6b9e77a289bf1270bc129dedbfe779c8007a0fb1\n" });
    try tmp.dir.createDirPath(io, "repo/sub/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/flake.nix", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/flake.nix", .data = "{}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "./repo", "git+file://{s}/repo" },
        .{ "./repo/flake.nix", "git+file://{s}/repo" },
        .{ "./repo/sub", "git+file://{s}/repo?dir=sub" },
        // Nix searches up for the flake.nix.
        .{ "./repo/sub/deeper", "git+file://{s}/repo?dir=sub" },
        // Not a flake: `getFlake` says so.
        .{ "./missing", "{s}/missing" },
        .{ "./missing?x=1", "{s}/missing?x=1" },
    };
    inline for (cases) |case| {
        const got = try resolve(std.testing.allocator, io, base, case[0]);
        defer std.testing.allocator.free(got);
        const want = try std.fmt.allocPrint(std.testing.allocator, case[1], .{base});
        defer std.testing.allocator.free(want);
        try std.testing.expectEqualStrings(want, got);
    }

    const passthrough = try resolve(std.testing.allocator, io, base, "github:o/r");
    defer std.testing.allocator.free(passthrough);
    try std.testing.expectEqualStrings("github:o/r", passthrough);
}

test "an absolute path resolves as the repository even without a base" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/refs/heads/main", .data = "6b9e77a289bf1270bc129dedbfe779c8007a0fb1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/flake.nix", .data = "{}" });
    const repo = try tmp.dir.realPathFileAlloc(io, "repo", std.testing.allocator);
    defer std.testing.allocator.free(repo);

    const got = try resolve(std.testing.allocator, io, null, repo);
    defer std.testing.allocator.free(got);
    const want = try std.fmt.allocPrint(std.testing.allocator, "git+file://{s}", .{repo});
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(want, got);
}

test "a shallow checkout gets shallow=1, and a relative path: ref resolves" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git/refs/heads");
    try tmp.dir.createDirPath(io, "repo/sub/flake");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/refs/heads/main", .data = "6b9e77a289bf1270bc129dedbfe779c8007a0fb1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/shallow", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/flake/flake.nix", .data = "{}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);

    const nested = try resolve(std.testing.allocator, io, base, "./repo/sub/flake");
    defer std.testing.allocator.free(nested);
    const want_nested = try std.fmt.allocPrint(std.testing.allocator, "git+file://{s}/repo?dir=sub/flake&shallow=1", .{base});
    defer std.testing.allocator.free(want_nested);
    try std.testing.expectEqualStrings(want_nested, nested);

    const path_ref = try resolve(std.testing.allocator, io, base, "path:repo/sub?x=1");
    defer std.testing.allocator.free(path_ref);
    const want_path = try std.fmt.allocPrint(std.testing.allocator, "path:{s}/repo/sub?x=1", .{base});
    defer std.testing.allocator.free(want_path);
    try std.testing.expectEqualStrings(want_path, path_ref);
}

test "an unborn git checkout stays a path ref" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `git init` with nothing committed: HEAD names a branch with no ref.
    try tmp.dir.createDirPath(io, "repo/.git/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/flake.nix", .data = "{}" });
    try tmp.dir.createDirPath(io, "linked");
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/flake.nix", .data = "{}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const plain = try std.fmt.allocPrint(std.testing.allocator, "{s}/repo", .{base});
    defer std.testing.allocator.free(plain);
    const git = try std.fmt.allocPrint(std.testing.allocator, "git+file://{s}/repo", .{base});
    defer std.testing.allocator.free(git);

    const expectResolves = struct {
        fn f(b: []const u8, ref: []const u8, want: []const u8) !void {
            const got = try resolve(std.testing.allocator, std.testing.io, b, ref);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualStrings(want, got);
        }
    }.f;
    try expectResolves(base, "./repo", plain);

    // A ref that lives only in packed-refs resolves.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/packed-refs", .data = "# pack-refs with: peeled fully-peeled sorted\n6b9e77a289bf1270bc129dedbfe779c8007a0fb1 refs/heads/main\n" });
    try expectResolves(base, "./repo", git);

    // A detached HEAD needs a full object id; garbage stays a path.
    try tmp.dir.deleteFile(io, "repo/.git/packed-refs");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "6b9e77a289bf1270bc129dedbfe779c8007a0fb1\n" });
    try expectResolves(base, "./repo", git);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "nonsense\n" });
    try expectResolves(base, "./repo", plain);

    // A `.git` file (linked work tree, submodule) is trusted to name its gitdir.
    try tmp.dir.writeFile(io, .{ .sub_path = "linked/.git", .data = "gitdir: ../repo/.git/worktrees/linked\n" });
    const linked = try std.fmt.allocPrint(std.testing.allocator, "git+file://{s}/linked", .{base});
    defer std.testing.allocator.free(linked);
    try expectResolves(base, "./linked", linked);
}
