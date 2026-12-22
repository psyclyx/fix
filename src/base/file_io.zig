//! Exact-size file reader that avoids `readFileAlloc`'s redundant EOF `preadv`
//! and `readv(EISDIR)` probes on directories.

const std = @import("std");
const builtin = @import("builtin");

/// Read the entire contents of `sub_path` under `dir` into an owned slice.
///
/// For non-empty regular files (`st.kind == .file and st.size > 0`), allocates
/// the exact stat size and reads via positional `pread` in a single syscall
/// (avoiding both `ArrayList` growth/shrink reallocations and the trailing EOF
/// `preadv` that `std.Io.Dir.readFileAlloc` issues). Directories immediately
/// return `error.IsDir` from `stat` without issuing a failing `readv`.
/// Zero-size regular files and non-regular files (pipes, `/proc`, `/sys`) fall
/// back to streaming reads so virtual filesystems remain exact.
pub fn readFileAllocFast(
    dir: std.Io.Dir,
    io: std.Io,
    sub_path: []const u8,
    allocator: std.mem.Allocator,
    limit: std.Io.Limit,
) ![]u8 {
    return readFileAllocOptions(dir, io, sub_path, allocator, limit, true);
}

/// `readFileAllocFast` that can refuse to follow a symlink at `sub_path`.
pub fn readFileAllocOptions(
    dir: std.Io.Dir,
    io: std.Io,
    sub_path: []const u8,
    allocator: std.mem.Allocator,
    limit: std.Io.Limit,
    follow_symlinks: bool,
) ![]u8 {
    var file = try dir.openFile(io, sub_path, .{
        .allow_directory = if (builtin.os.tag == .windows) false else true,
        .follow_symlinks = follow_symlinks,
    });
    defer file.close(io);

    if (file.stat(io)) |st| {
        if (st.kind == .directory) return error.IsDir;
        if (st.kind == .file and st.size > 0) {
            const max_bytes = limit.toInt() orelse std.math.maxInt(usize);
            if (st.size > max_bytes) return error.StreamTooLong;
            const len: usize = @intCast(st.size);
            const buf = try allocator.alloc(u8, len);
            errdefer allocator.free(buf);
            const n = try file.readPositionalAll(io, buf, 0);
            if (n == len) return buf;
            return try allocator.realloc(buf, n);
        }
    } else |_| {}

    var read_buf: [4096]u8 = undefined;
    var file_reader = file.readerStreaming(io, &read_buf);
    return file_reader.interface.allocRemaining(allocator, limit) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        error.OutOfMemory, error.StreamTooLong => |e| return e,
    };
}

test "readFileAllocFast handles regular, empty, oversized, and directory paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "hello.txt", .data = "hello world" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.txt", .data = "" });
    try tmp.dir.createDir(std.testing.io, "subdir", .default_dir);

    const content = try readFileAllocFast(tmp.dir, std.testing.io, "hello.txt", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("hello world", content);

    const empty = try readFileAllocFast(tmp.dir, std.testing.io, "empty.txt", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    try std.testing.expectError(
        error.StreamTooLong,
        readFileAllocFast(tmp.dir, std.testing.io, "hello.txt", std.testing.allocator, .limited(4)),
    );
    try std.testing.expectError(
        error.IsDir,
        readFileAllocFast(tmp.dir, std.testing.io, "subdir", std.testing.allocator, .limited(1024)),
    );
}
