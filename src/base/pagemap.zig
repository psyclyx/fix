//! Page-table dirty-page scanner for `MAP_PRIVATE` file mappings.
//!
//! Used by incremental heap-image delta saves to discover the exact set of
//! `page_size` pages that have been copy-on-write dirtied since a base image
//! was mapped, without faulting or reading any untouched or clean file pages.
//!
//! Linux: the `PAGEMAP_SCAN` ioctl (>= 6.7, ~20 us over a 3 GB VMA), falling
//! back to chunked `pread()` of `/proc/self/pagemap`.
//!
//! Darwin: `mach_vm_page_range_query`, which reports one disposition per VM
//! page by walking the map entry's VM object shadow chain (XNU
//! `vm_map_page_range_info_internal`). A `MAP_PRIVATE` file mapping is a
//! chain of anonymous (internal) objects over the file's vnode (external)
//! object; a written page lives, resident or compressed, in one of the
//! internal objects, so "COW dirty" is `(PRESENT || PAGED_OUT) && !EXTERNAL`.
//! `PAGED_OUT` is only ever reported for compressor-backed internal objects,
//! and a page that is resident nowhere in the chain over a vnode reports
//! `EXTERNAL` alone. `COPIED` is not used: it is only set for pages in the
//! top object, so it misses pages written before a `fork()` added a shadow.
//! The predicate can over-report, never under-report: the copy-delay copy
//! object at the bottom of the internal chain also receives file pages that
//! XNU pushes out of the vnode object when it modifies them. Closing the
//! descriptor right after `mmap` does this to a sparse file's hole pages.
//! Extra pages only make a delta larger.
//!
//! Elsewhere, or in restricted environments, `open()` returns
//! `error.Unsupported` so the caller can fall back to a full save.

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

const is_darwin = builtin.os.tag.isDarwin();
const backend: enum { linux, darwin, none } = if (builtin.os.tag == .linux) .linux else if (is_darwin) .darwin else .none;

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

/// Mach VM page-range query (`<mach/mach_vm.h>`, `<mach/vm_statistics.h>`,
/// public since macOS 10.13). Disposition bits as in the macOS SDK.
const mach = struct {
    const page_present: i32 = 0x0001;
    const page_paged_out: i32 = 0x0010;
    const page_external: i32 = 0x0080;

    extern "c" fn mach_vm_page_range_query(
        target_map: std.c.mach_port_t,
        address: u64,
        size: u64,
        dispositions: u64,
        dispositions_count: *u64,
    ) c_int;
    extern "c" fn sysctlbyname(name: [*:0]const u8, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*anyopaque, newlen: usize) c_int;
    extern "c" var mach_task_self_: std.c.mach_port_t;

    /// Query `count` VM pages of `qps` bytes starting at `addr`.
    fn query(addr: u64, qps: usize, buf: []i32) bool {
        var count: u64 = buf.len;
        const kr = mach_vm_page_range_query(mach_task_self_, addr, buf.len * qps, @intFromPtr(buf.ptr), &count);
        return kr == 0 and count == buf.len;
    }
};

/// Largest Darwin disposition chunk (one `i32` per VM page, on the stack).
const darwin_chunk_max: usize = 8192;

pub const Scanner = struct {
    fd: std.posix.fd_t = -1,
    use_ioctl: bool = true,
    /// Darwin: bytes per disposition, the task's VM map page size.
    query_page_size: usize = 0,
    /// Darwin: VM pages per query (tests shrink it to cross chunk edges).
    chunk_pages: usize = darwin_chunk_max,

    pub fn open() Error!Scanner {
        switch (comptime backend) {
            .none => return error.Unsupported,
            .linux => {
                const rc = linux.open("/proc/self/pagemap", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
                if (linux.errno(rc) != .SUCCESS) return error.Unsupported;
                return .{ .fd = @intCast(rc), .use_ioctl = true };
            },
            .darwin => return .{ .query_page_size = try darwinQueryPageSize() },
        }
    }

    /// Probe the disposition granularity instead of trusting `vm_page_size`:
    /// querying a 64 KB window returns `64 KB / map page size` entries
    /// whatever is mapped there. Also refuses when the task has opted into
    /// `vm.self_region_footprint`, which replaces per-object dispositions
    /// with footprint accounting.
    fn darwinQueryPageSize() Error!usize {
        var footprint: c_int = 0;
        var len: usize = @sizeOf(c_int);
        if (mach.sysctlbyname("vm.self_region_footprint", &footprint, &len, null, 0) != 0) return error.Unsupported;
        if (footprint != 0) return error.Unsupported;

        const window: usize = 64 << 10;
        const S = struct {
            var anchor: u8 = 0;
        };
        const addr = std.mem.alignBackward(usize, @intFromPtr(&S.anchor), window);
        var buf: [window / 4096 + 1]i32 = undefined;
        var count: u64 = buf.len;
        if (mach.mach_vm_page_range_query(mach.mach_task_self_, addr, window, @intFromPtr(&buf), &count) != 0) return error.Unsupported;
        if (count == 0 or window % count != 0) return error.Unsupported;
        const qps: usize = window / @as(usize, @intCast(count));
        if (!std.math.isPowerOfTwo(qps) or qps < 4096) return error.Unsupported;
        return qps;
    }

    pub fn close(self: *Scanner) void {
        if (self.fd >= 0) {
            if (comptime backend == .linux) _ = linux.close(self.fd);
            self.fd = -1;
        }
    }

    /// Append page ranges `[start_page, end_page)` within `[base, base + byte_len)`
    /// that hold private anonymous COW pages, resident or swapped/compressed.
    /// `base` and `byte_len` must be `page_size`-aligned.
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
    /// that are currently present or swapped/compressed. Intended for scanning
    /// anonymous `MAP_NORESERVE` mappings without faulting zero pages.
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
        std.debug.assert(byte_len % page_size == 0);
        switch (comptime backend) {
            .none => return error.Unsupported,
            .darwin => {
                if (byte_len == 0) return;
                const out_mark = out.items.len;
                errdefer out.shrinkRetainingCapacity(out_mark);
                return self.scanWithMach(allocator, @intFromPtr(base), byte_len, exclude_file, out);
            },
            .linux => {
                if (byte_len == 0) return;
                const start_addr: u64 = @intFromPtr(base);
                const end_addr: u64 = start_addr + byte_len;

                if (self.use_ioctl) {
                    if (try self.scanWithIoctl(allocator, start_addr, end_addr, exclude_file, out)) return;
                    self.use_ioctl = false;
                }
                try self.scanWithPread(allocator, start_addr, byte_len / page_size, exclude_file, out);
            },
        }
    }

    /// Append `[start_page, end_page)`, merging with the last range when they
    /// touch or overlap. Callers append in ascending order.
    fn appendRange(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(PageRange), start_page: usize, end_page: usize) Error!void {
        if (start_page >= end_page) return;
        if (out.items.len != 0) {
            const last = &out.items[out.items.len - 1];
            std.debug.assert(start_page >= last.start_page);
            if (last.end_page >= start_page) {
                last.end_page = @max(last.end_page, end_page);
                return;
            }
        }
        try out.append(allocator, .{ .start_page = start_page, .end_page = end_page });
    }

    /// One disposition per VM page of `query_page_size` bytes, which may be
    /// larger or smaller than `page_size`: a `page_size` unit is reported if
    /// any VM page overlapping it matches, so a mismatch only over-reports.
    fn scanWithMach(
        self: *Scanner,
        allocator: std.mem.Allocator,
        start_addr: usize,
        byte_len: usize,
        exclude_file: bool,
        out: *std.ArrayListUnmanaged(PageRange),
    ) Error!void {
        const qps = self.query_page_size;
        std.debug.assert(qps != 0);
        const end_addr = start_addr + byte_len;
        const q_end = std.mem.alignForward(usize, end_addr, qps);
        const chunk = @max(1, @min(self.chunk_pages, darwin_chunk_max));
        var buf: [darwin_chunk_max]i32 = undefined;
        var addr = std.mem.alignBackward(usize, start_addr, qps);
        while (addr < q_end) {
            const n = @min(chunk, (q_end - addr) / qps);
            if (!mach.query(addr, qps, buf[0..n])) return error.Unsupported;
            for (buf[0..n], 0..) |disp, i| {
                const resident = disp & (mach.page_present | mach.page_paged_out) != 0;
                const match = resident and (!exclude_file or disp & mach.page_external == 0);
                if (!match) continue;
                const lo = @max(addr + i * qps, start_addr) - start_addr;
                const hi = @min(addr + (i + 1) * qps, end_addr) - start_addr;
                try appendRange(allocator, out, lo / page_size, std.math.divCeil(usize, hi, page_size) catch unreachable);
            }
            addr += n * qps;
        }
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

// --- tests ------------------------------------------------------------------

/// Process primitives for the fork test, in libc convention.
const test_sys = if (builtin.os.tag == .linux) struct {
    fn fork() c_int {
        const rc = linux.fork();
        return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
    }
    fn waitExit(pid: c_int) ?u8 {
        var status: i32 = 0;
        while (true) {
            const rc = linux.wait4(pid, &status, 0, null);
            if (linux.errno(rc) == .INTR) continue;
            if (linux.errno(rc) != .SUCCESS) return null;
            break;
        }
        const s: u32 = @bitCast(status);
        return if (s & 0x7f == 0) @intCast((s >> 8) & 0xff) else null;
    }
    fn exit(code: u8) noreturn {
        linux.exit_group(code);
    }
} else struct {
    extern "c" fn fork() c_int;
    extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
    extern "c" fn _exit(code: c_int) noreturn;
    fn waitExit(pid: c_int) ?u8 {
        var status: c_int = 0;
        while (waitpid(pid, &status, 0) < 0) {
            if (std.c._errno().* != @backingInt(std.c.E.INTR)) return null;
        }
        const s: u32 = @bitCast(status);
        return if (s & 0x7f == 0) @intCast((s >> 8) & 0xff) else null;
    }
    fn exit(code: u8) noreturn {
        _exit(code);
    }
};

const n_test_pages = 8;

/// An 8-page file mapped `MAP_PRIVATE`: pages 0..3 hold data, 4..7 are a
/// sparse hole. `init` touches them as 0: untouched data, 1: read data, 2: COW
/// written different, 3: COW written same, 4: untouched hole, 5: read hole,
/// 6: COW hole nonzero, 7: COW hole zero. COW dirty pages are exactly 2, 3, 6, 7.
const TestMapping = struct {
    file: ?std.Io.File,
    mapped: []align(std.heap.page_size_min) u8,

    /// `close_file` closes the descriptor right after mapping, as image
    /// loading does; the file stays open otherwise.
    fn init(dir: std.Io.Dir, name: []const u8, close_file: bool) !TestMapping {
        const io = std.testing.io;
        var file = try dir.createFile(io, name, .{ .read = true, .truncate = true });
        errdefer file.close(io);
        var page_buf: [page_size]u8 = undefined;
        for (0..4) |p| {
            @memset(&page_buf, @intCast('A' + p));
            try file.writePositionalAll(io, &page_buf, p * page_size);
        }
        try file.setLength(io, n_test_pages * page_size);

        const mapped = try std.posix.mmap(
            null,
            n_test_pages * page_size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE },
            file.handle,
            0,
        );
        var self: TestMapping = .{ .file = file, .mapped = mapped };
        if (close_file) self.closeFile();
        readPage(mapped, 1);
        mapped[2 * page_size] = 'X';
        mapped[3 * page_size] = 'D';
        readPage(mapped, 5);
        mapped[6 * page_size] = 'Y';
        mapped[7 * page_size] = 0;
        return self;
    }

    fn closeFile(self: *TestMapping) void {
        if (self.file) |f| f.close(std.testing.io);
        self.file = null;
    }

    fn deinit(self: *TestMapping) void {
        std.posix.munmap(self.mapped);
        self.closeFile();
    }
};

const test_dirty = [_]PageRange{ .{ .start_page = 2, .end_page = 4 }, .{ .start_page = 6, .end_page = 8 } };

fn readPage(mapped: []u8, page: usize) void {
    // Touch every byte so each VM page under a larger `page_size` faults too.
    var sum: u8 = 0;
    var off: usize = 0;
    while (off < page_size) : (off += 1024) sum +%= @as(*const volatile u8, &mapped[page * page_size + off]).*;
    std.mem.doNotOptimizeAway(sum);
}

fn rangesEql(a: []const PageRange, b: []const PageRange) bool {
    return std.mem.eql(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
}

fn expectRanges(scanner: *Scanner, mapped: []align(std.heap.page_size_min) const u8, dirty: bool, expected: []const PageRange) !void {
    var out: std.ArrayListUnmanaged(PageRange) = .empty;
    defer out.deinit(std.testing.allocator);
    if (dirty)
        try scanner.scanDirtyCowPages(std.testing.allocator, mapped.ptr, mapped.len, &out)
    else
        try scanner.scanPresentPages(std.testing.allocator, mapped.ptr, mapped.len, &out);
    try std.testing.expectEqualSlices(PageRange, expected, out.items);
}

/// The scanner must exist where delta saves are expected to work, so a
/// regression there fails instead of silently skipping.
fn openTestScanner() !Scanner {
    return Scanner.open() catch |err| switch (backend) {
        .darwin => return err,
        else => return error.SkipZigTest,
    };
}

test "pagemap scanner distinguishes clean, sparse hole, and COW dirty pages" {
    if (comptime backend == .none) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tm = try TestMapping.init(tmp.dir, "sparse.bin", false);
    defer tm.deinit();
    const mapped = tm.mapped;

    var scanner = try openTestScanner();
    defer scanner.close();

    const dirty = test_dirty;
    try expectRanges(&scanner, mapped, true, &dirty);

    switch (comptime backend) {
        // Explicit `/proc/self/pagemap` fallback must agree with the ioctl.
        .linux => scanner.use_ioctl = false,
        // One VM page per query crosses a chunk edge at every page.
        .darwin => scanner.chunk_pages = 1,
        .none => unreachable,
    }
    try expectRanges(&scanner, mapped, true, &dirty);
    // A partial window still reports exactly its own pages, rebased.
    var out: std.ArrayListUnmanaged(PageRange) = .empty;
    defer out.deinit(std.testing.allocator);
    try scanner.scanDirtyCowPages(std.testing.allocator, @alignCast(mapped[3 * page_size ..].ptr), 4 * page_size, &out);
    try std.testing.expectEqualSlices(PageRange, &.{ .{ .start_page = 0, .end_page = 1 }, .{ .start_page = 3, .end_page = 4 } }, out.items);
}

test "pagemap scanner keeps COW dirty pages across fork" {
    if (comptime backend == .none) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tm = try TestMapping.init(tmp.dir, "fork.bin", false);
    defer tm.deinit();
    const mapped = tm.mapped;

    var scanner = try openTestScanner();
    defer scanner.close();

    // The detached image writer scans from a forked child: pages the parent
    // wrote before the fork now sit below a fresh COW shadow in both.
    const pid = test_sys.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        const code: u8 = blk: {
            var child_scanner = Scanner.open() catch break :blk 10;
            defer child_scanner.close();
            var buf: [16]PageRange = undefined;
            var out: std.ArrayListUnmanaged(PageRange) = .initBuffer(&buf);
            var fba_buf: [256]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
            const a = fba.allocator();
            child_scanner.scanDirtyCowPages(a, mapped.ptr, mapped.len, &out) catch break :blk 11;
            if (!rangesEql(out.items, &test_dirty)) break :blk 12;
            // A child write lands in the child's own new shadow.
            mapped[0] = 'Z';
            out.clearRetainingCapacity();
            child_scanner.scanDirtyCowPages(a, mapped.ptr, mapped.len, &out) catch break :blk 13;
            if (!rangesEql(out.items, &.{ .{ .start_page = 0, .end_page = 1 }, .{ .start_page = 2, .end_page = 4 }, .{ .start_page = 6, .end_page = 8 } })) break :blk 14;
            break :blk 0;
        };
        test_sys.exit(code);
    }
    try std.testing.expectEqual(@as(?u8, 0), test_sys.waitExit(pid));

    // The parent keeps its pre-fork writes, does not see the child's, and a
    // post-fork write (new shadow over the shared one) adds page 5.
    try std.testing.expectEqual(@as(u8, 'A'), mapped[0]);
    try expectRanges(&scanner, mapped, true, &test_dirty);
    mapped[5 * page_size + 1] = 'W';
    try expectRanges(&scanner, mapped, true, &.{ .{ .start_page = 2, .end_page = 4 }, .{ .start_page = 5, .end_page = 8 } });
    // Rewriting an already-private page keeps it reported.
    mapped[2 * page_size] = 'A';
    try expectRanges(&scanner, mapped, true, &.{ .{ .start_page = 2, .end_page = 4 }, .{ .start_page = 5, .end_page = 8 } });
}

test "pagemap scanner reports touched anonymous noreserve pages as present" {
    if (comptime backend == .none) return error.SkipZigTest;

    const mapped = try std.posix.mmap(
        null,
        n_test_pages * page_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
        -1,
        0,
    );
    defer std.posix.munmap(mapped);
    mapped[1 * page_size] = 1;
    mapped[2 * page_size + 7] = 2;
    mapped[6 * page_size] = 3;

    var scanner = try openTestScanner();
    defer scanner.close();
    try expectRanges(&scanner, mapped, false, &.{ .{ .start_page = 1, .end_page = 3 }, .{ .start_page = 6, .end_page = 7 } });
}

fn coversPage(ranges: []const PageRange, page: usize) bool {
    for (ranges) |r| {
        if (page >= r.start_page and page < r.end_page) return true;
    }
    return false;
}

/// Every written page is reported and nothing outside the region is.
fn coversWritten(ranges: []const PageRange, written: []const usize) bool {
    for (written) |p| if (!coversPage(ranges, p)) return false;
    for (ranges) |r| if (r.end_page > n_test_pages or r.start_page >= r.end_page) return false;
    return true;
}

test "pagemap scanner never drops COW dirty pages when the file is closed after mapping" {
    if (comptime backend == .none) return error.SkipZigTest;

    // Image loading closes the descriptor right after `mmap`. On Darwin that
    // pushes the file's sparse-hole pages into the mapping's copy-delay copy
    // object (internal, so reported dirty although never written). Extra
    // pages only grow a delta; a missing one would corrupt it.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tm = try TestMapping.init(tmp.dir, "closed.bin", true);
    defer tm.deinit();
    const mapped = tm.mapped;

    var scanner = try openTestScanner();
    defer scanner.close();
    var out: std.ArrayListUnmanaged(PageRange) = .empty;
    defer out.deinit(std.testing.allocator);
    try scanner.scanDirtyCowPages(std.testing.allocator, mapped.ptr, mapped.len, &out);
    try std.testing.expect(coversWritten(out.items, &.{ 2, 3, 6, 7 }));

    const pid = test_sys.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        const code: u8 = blk: {
            var child_scanner = Scanner.open() catch break :blk 10;
            defer child_scanner.close();
            var buf: [16]PageRange = undefined;
            var child_out: std.ArrayListUnmanaged(PageRange) = .initBuffer(&buf);
            var fba_buf: [256]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
            child_scanner.scanDirtyCowPages(fba.allocator(), mapped.ptr, mapped.len, &child_out) catch break :blk 11;
            if (!coversWritten(child_out.items, &.{ 2, 3, 6, 7 })) break :blk 12;
            mapped[1 * page_size + 3] = 'Z';
            child_out.clearRetainingCapacity();
            child_scanner.scanDirtyCowPages(fba.allocator(), mapped.ptr, mapped.len, &child_out) catch break :blk 13;
            if (!coversWritten(child_out.items, &.{ 1, 2, 3, 6, 7 })) break :blk 14;
            break :blk 0;
        };
        test_sys.exit(code);
    }
    try std.testing.expectEqual(@as(?u8, 0), test_sys.waitExit(pid));

    mapped[0] = 'W';
    out.clearRetainingCapacity();
    try scanner.scanDirtyCowPages(std.testing.allocator, mapped.ptr, mapped.len, &out);
    try std.testing.expect(coversWritten(out.items, &.{ 0, 2, 3, 6, 7 }));
}
