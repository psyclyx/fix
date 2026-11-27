//! Linux page-table dirty-page scanner for `MAP_PRIVATE` file mappings.
//!
//! Used by incremental heap-image delta saves to discover the exact set of
//! 4 KB pages that have been copy-on-write dirtied since a base image was
//! mapped, without faulting or reading any untouched or clean file pages.
//!
//! On Linux >= 6.7 this uses the `PAGEMAP_SCAN` ioctl (~20 us over a 3 GB VMA);
//! on older Linux kernels it falls back to chunked `pread()` of
//! `/proc/self/pagemap`. On non-Linux or restricted environments `open()`
//! returns `error.Unsupported` so the caller can fall back to a full save.

const std = @import("std");
const builtin = @import("builtin");

pub const page_size: usize = std.heap.page_size_min;

pub const PageRange = struct {
    /// Inclusive starting page index relative to the scanned region's base.
    start_page: usize,
    /// Exclusive ending page index relative to the scanned region's base.
    end_page: usize,
};

pub const Error = error{Unsupported} || std.mem.Allocator.Error;

const linux = std.os.linux;

// Linux `PAGEMAP_SCAN` ioctl ABI (`include/uapi/linux/fs.h`, Linux 6.7+).
const pagemap_scan_ioctl: u32 = 0xc060_6610;
const page_is_file: u64 = 1 << 2;
const page_is_present: u64 = 1 << 3;
const page_is_swapped: u64 = 1 << 4;

// `/proc/self/pagemap` 64-bit entry bits.
const pme_present: u64 = @as(u64, 1) << 63;
const pme_swapped: u64 = @as(u64, 1) << 62;
const pme_file_or_shared: u64 = @as(u64, 1) << 61;

const PageRegion = extern struct {
    start: u64,
    end: u64,
    categories: u64,
};

const PmScanArg = extern struct {
    size: u64,
    flags: u64,
    start: u64,
    end: u64,
    walk_end: u64,
    vec: u64,
    vec_len: u64,
    max_pages: u64,
    category_inverted: u64,
    category_mask: u64,
    category_anyof_mask: u64,
    return_mask: u64,
};

comptime {
    std.debug.assert(@sizeOf(PageRegion) == 24);
    std.debug.assert(@sizeOf(PmScanArg) == 96);
}

pub const Scanner = struct {
    fd: std.posix.fd_t = -1,
    use_ioctl: bool = true,

    pub fn open() Error!Scanner {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        const rc = linux.open("/proc/self/pagemap", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.Unsupported;
        return .{ .fd = @intCast(rc), .use_ioctl = true };
    }

    pub fn close(self: *Scanner) void {
        if (self.fd >= 0) {
            if (comptime builtin.os.tag == .linux) _ = linux.close(self.fd);
            self.fd = -1;
        }
    }

    /// Append page ranges `[start_page, end_page)` within `[base, base + byte_len)`
    /// that hold private anonymous COW pages (`(PRESENT && !FILE) || SWAPPED`).
    /// `base` and `byte_len` must be 4 KB page-aligned.
    pub fn scanDirtyCowPages(
        self: *Scanner,
        allocator: std.mem.Allocator,
        base: [*]align(page_size) const u8,
        byte_len: usize,
        out: *std.ArrayListUnmanaged(PageRange),
    ) Error!void {
        return self.scanImpl(allocator, base, byte_len, true, out);
    }

    /// Append page ranges `[start_page, end_page)` within `[base, base + byte_len)`
    /// that are currently present or swapped (`PRESENT || SWAPPED`). Intended
    /// for scanning anonymous `MAP_NORESERVE` mappings without faulting zero pages.
    pub fn scanPresentPages(
        self: *Scanner,
        allocator: std.mem.Allocator,
        base: [*]align(page_size) const u8,
        byte_len: usize,
        out: *std.ArrayListUnmanaged(PageRange),
    ) Error!void {
        return self.scanImpl(allocator, base, byte_len, false, out);
    }

    fn scanImpl(
        self: *Scanner,
        allocator: std.mem.Allocator,
        base: [*]align(page_size) const u8,
        byte_len: usize,
        exclude_file: bool,
        out: *std.ArrayListUnmanaged(PageRange),
    ) Error!void {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        std.debug.assert(byte_len % page_size == 0);
        if (byte_len == 0) return;

        const start_addr: u64 = @intFromPtr(base);
        const end_addr: u64 = start_addr + byte_len;

        if (self.use_ioctl) {
            if (try self.scanWithIoctl(allocator, start_addr, end_addr, exclude_file, out)) return;
            self.use_ioctl = false;
        }
        try self.scanWithPread(allocator, start_addr, byte_len / page_size, exclude_file, out);
    }

    fn appendRange(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(PageRange), start_page: usize, end_page: usize) Error!void {
        if (start_page >= end_page) return;
        if (out.items.len != 0) {
            const last = &out.items[out.items.len - 1];
            if (last.end_page == start_page) {
                last.end_page = end_page;
                return;
            }
        }
        try out.append(allocator, .{ .start_page = start_page, .end_page = end_page });
    }

    fn scanWithIoctl(
        self: *Scanner,
        allocator: std.mem.Allocator,
        base_addr: u64,
        end_addr: u64,
        exclude_file: bool,
        out: *std.ArrayListUnmanaged(PageRange),
    ) Error!bool {
        const out_mark = out.items.len;
        var vec: [256]PageRegion = undefined;
        var cur = base_addr;
        while (cur < end_addr) {
            var arg: PmScanArg = .{
                .size = @sizeOf(PmScanArg),
                .flags = 0,
                .start = cur,
                .end = end_addr,
                .walk_end = 0,
                .vec = @intFromPtr(&vec),
                .vec_len = vec.len,
                .max_pages = 0,
                .category_inverted = if (exclude_file) page_is_file else 0,
                .category_mask = if (exclude_file) page_is_file else 0,
                .category_anyof_mask = page_is_present | page_is_swapped,
                .return_mask = page_is_present | page_is_swapped,
            };
            const rc = linux.ioctl(self.fd, pagemap_scan_ioctl, @intFromPtr(&arg));
            const err = linux.errno(rc);
            if (err != .SUCCESS) {
                if (err == .INTR) continue;
                out.shrinkRetainingCapacity(out_mark);
                return false;
            }
            const count: usize = @intCast(rc);
            for (vec[0..count]) |r| {
                if (r.start < base_addr or r.end > end_addr or r.end <= r.start) continue;
                const p0: usize = @intCast((r.start - base_addr) / page_size);
                const p1: usize = @intCast((r.end - base_addr) / page_size);
                try appendRange(allocator, out, p0, p1);
            }
            if (arg.walk_end <= cur) break;
            cur = arg.walk_end;
        }
        return true;
    }

    fn scanWithPread(
        self: *Scanner,
        allocator: std.mem.Allocator,
        base_addr: u64,
        total_pages: usize,
        exclude_file: bool,
        out: *std.ArrayListUnmanaged(PageRange),
    ) Error!void {
        var buf: [4096]u64 = undefined;
        const base_vpn: u64 = base_addr / page_size;
        var page: usize = 0;
        while (page < total_pages) {
            const take = @min(buf.len, total_pages - page);
            const want_bytes = take * @sizeOf(u64);
            const file_off: i64 = @intCast((base_vpn + page) * @sizeOf(u64));
            var got: usize = 0;
            const raw = std.mem.sliceAsBytes(buf[0..take]);
            while (got < want_bytes) {
                const rc = linux.pread(self.fd, raw[got..].ptr, want_bytes - got, file_off + @as(i64, @intCast(got)));
                const err = linux.errno(rc);
                if (err == .INTR) continue;
                if (err != .SUCCESS or rc == 0) return error.Unsupported;
                got += @intCast(rc);
            }
            var run_start: ?usize = null;
            for (buf[0..take], 0..) |entry, i| {
                const present = (entry & pme_present) != 0;
                const swapped = (entry & pme_swapped) != 0;
                const file_page = (entry & pme_file_or_shared) != 0;
                const match = if (exclude_file)
                    (present and !file_page) or swapped
                else
                    present or swapped;
                if (match) {
                    if (run_start == null) run_start = page + i;
                } else if (run_start) |rs| {
                    try appendRange(allocator, out, rs, page + i);
                    run_start = null;
                }
            }
            if (run_start) |rs| try appendRange(allocator, out, rs, page + take);
            page += take;
        }
    }
};

test "pagemap scanner distinguishes clean, sparse hole, and COW dirty pages" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var file = try tmp.dir.createFile(io, "sparse.bin", .{ .read = true, .truncate = true });
    defer file.close(io);

    const n_pages = 8;
    const total_len = n_pages * page_size;
    var page_buf: [page_size]u8 = undefined;
    // Write 4 data pages; leave pages 4..7 as sparse holes via ftruncate.
    var p: usize = 0;
    while (p < 4) : (p += 1) {
        @memset(&page_buf, @intCast('A' + p));
        const wr = linux.pwrite(file.handle, &page_buf, page_buf.len, @intCast(p * page_size));
        try std.testing.expect(linux.errno(wr) == .SUCCESS and wr == page_buf.len);
    }
    std.debug.assert(linux.errno(linux.ftruncate(file.handle, @intCast(total_len))) == .SUCCESS);

    const mapped = try std.posix.mmap(
        null,
        total_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE },
        file.handle,
        0,
    );
    defer std.posix.munmap(mapped);

    // 0: untouched data, 1: RO data, 2: COW diff, 3: COW same,
    // 4: untouched hole, 5: RO hole, 6: COW hole nz, 7: COW hole zero.
    const r1: u8 = @as(*const volatile u8, &mapped[1 * page_size]).*;
    std.mem.doNotOptimizeAway(r1);
    mapped[2 * page_size] = 'X';
    mapped[3 * page_size] = 'D';
    const r5: u8 = @as(*const volatile u8, &mapped[5 * page_size]).*;
    std.mem.doNotOptimizeAway(r5);
    mapped[6 * page_size] = 'Y';
    mapped[7 * page_size] = 0;

    var scanner = Scanner.open() catch return error.SkipZigTest;
    defer scanner.close();

    // Test ioctl path (if supported) and explicit pread fallback.
    var out_ioctl: std.ArrayListUnmanaged(PageRange) = .empty;
    defer out_ioctl.deinit(std.testing.allocator);
    try scanner.scanDirtyCowPages(std.testing.allocator, mapped.ptr, total_len, &out_ioctl);
    try std.testing.expectEqual(@as(usize, 2), out_ioctl.items.len);
    try std.testing.expectEqual(PageRange{ .start_page = 2, .end_page = 4 }, out_ioctl.items[0]);
    try std.testing.expectEqual(PageRange{ .start_page = 6, .end_page = 8 }, out_ioctl.items[1]);

    scanner.use_ioctl = false;
    var out_pread: std.ArrayListUnmanaged(PageRange) = .empty;
    defer out_pread.deinit(std.testing.allocator);
    try scanner.scanDirtyCowPages(std.testing.allocator, mapped.ptr, total_len, &out_pread);
    try std.testing.expectEqualSlices(PageRange, out_ioctl.items, out_pread.items);
}
