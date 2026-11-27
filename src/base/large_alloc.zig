//! Process allocator wrapper for large allocations: attribution and hugetlb.
//!
//! Requests below `direct_map_threshold` pass straight through to the backing
//! allocator. Larger ones are mapped directly (`page_allocator`) and
//! registered with the `Vma` region tracker for `--mem-report` attribution:
//! a malloc-style backing allocator would park freed large blocks in its
//! per-thread arenas, holding RSS that the kernel never gets back. With
//! hugetlb engaged, requests of at least one huge page are mapped with
//! explicit huge pages instead (falling back to an ordinary mapping when the
//! pool can't serve them); an ownership table routes their frees and resizes
//! back to `munmap`.
//!
//! Nothing is retained: a freed large block returns to the kernel
//! immediately.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const SpinMutex = @import("sync.zig").SpinMutex;
const hugetlb = @import("hugetlb.zig");

const huge_page_size: usize = hugetlb.huge_page_size;

/// Requests at least this large are their own mappings. Below it, malloc's
/// per-thread arenas recycle transient blocks (fiber scratch growth, per-file
/// parse/compile arenas, builtin temporaries) with no syscalls; mapping those
/// directly would `munmap` thousands of times per large evaluation, and each
/// unmap in a many-threaded process is a TLB shootdown. Above it, blocks are
/// long-lived or huge (store segments, VM stacks), and an arena would keep
/// their pages after the free.
const direct_map_threshold: usize = 1 << 20;

fn direct(len: usize) bool {
    return len >= direct_map_threshold;
}

const pages = std.heap.page_allocator;

/// Generic over an instantiated `Vma` region tracker (see `vma.zig`); the
/// evaluator's instantiation is `runtime.mem_tag.vma`.
pub fn LargeAllocator(comptime Vma: type) type {
    return struct {
        const Self = @This();

        backing: Allocator,
        huge_policy: hugetlb.Policy,
        mu: SpinMutex = .{},
        /// Hugetlb blocks owned by this wrapper. A full table makes later
        /// requests fall back to the backing allocator. Every lookup is
        /// guarded by `len >= huge_page_size`, so smaller traffic never
        /// scans it.
        huge_ptrs: [max_tracked_huge_blocks]usize = @splat(0),
        huge_lens: [max_tracked_huge_blocks]usize = @splat(0),
        huge_count: usize = 0,

        const max_tracked_huge_blocks = 512;

        pub fn init(backing: Allocator) Self {
            return .{ .backing = backing, .huge_policy = .init(.off) };
        }

        pub fn hugePolicy(self: *Self) *hugetlb.Policy {
            return &self.huge_policy;
        }

        pub fn allocator(self: *Self) Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }

        const vtable: Allocator.VTable = .{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        fn hugeTrack(self: *Self, ptr: [*]u8, rounded_len: usize) bool {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.huge_count == max_tracked_huge_blocks) return false;
            self.huge_ptrs[self.huge_count] = @intFromPtr(ptr);
            self.huge_lens[self.huge_count] = rounded_len;
            self.huge_count += 1;
            return true;
        }

        /// Rounded length of a hugetlb-owned block, or null. `remove` drops
        /// the entry (for frees that unmap).
        fn hugeLookup(self: *Self, ptr: [*]const u8, remove: bool) ?usize {
            const addr = @intFromPtr(ptr);
            self.mu.lock();
            defer self.mu.unlock();
            for (self.huge_ptrs[0..self.huge_count], 0..) |p, i| {
                if (p != addr) continue;
                const len = self.huge_lens[i];
                if (remove) {
                    self.huge_count -= 1;
                    self.huge_ptrs[i] = self.huge_ptrs[self.huge_count];
                    self.huge_lens[i] = self.huge_lens[self.huge_count];
                }
                return len;
            }
            return null;
        }

        fn hugeEligible(self: *Self, len: usize, alignment: Alignment) bool {
            return len >= huge_page_size and
                alignment.toByteUnits() <= std.heap.page_size_min and
                self.huge_policy.wanted();
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.hugeEligible(len, alignment)) {
                if (hugetlb.map(&self.huge_policy, len)) |hp| {
                    const rounded = hugetlb.roundedLen(len);
                    if (self.hugeTrack(hp, rounded)) {
                        Vma.registerRegion(hp, len, Vma.currentAllocTag());
                        return hp;
                    }
                    hugetlb.unmap(hp, rounded);
                }
            }
            if (!direct(len)) return self.backing.rawAlloc(len, alignment, ret_addr);
            const ptr = pages.rawAlloc(len, alignment, ret_addr) orelse return null;
            Vma.registerRegion(ptr, len, Vma.currentAllocTag());
            return ptr;
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (memory.len >= huge_page_size) {
                if (self.hugeLookup(memory.ptr, false)) |rounded|
                    return new_len >= huge_page_size and hugetlb.roundedLen(new_len) == rounded;
            }
            // Owner follows length: never resize across the direct-map line.
            if (direct(memory.len) != direct(new_len)) return false;
            if (!direct(memory.len)) return self.backing.rawResize(memory, alignment, new_len, ret_addr);
            const ok = pages.rawResize(memory, alignment, new_len, ret_addr);
            if (ok) retrack(memory.ptr, memory.ptr, new_len);
            return ok;
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (memory.len >= huge_page_size) {
                if (self.hugeLookup(memory.ptr, false)) |rounded| {
                    const ok = new_len >= huge_page_size and hugetlb.roundedLen(new_len) == rounded;
                    return if (ok) memory.ptr else null;
                }
            }
            if (direct(memory.len) != direct(new_len)) return null;
            if (!direct(memory.len)) return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
            const new_ptr = pages.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            retrack(memory.ptr, new_ptr, new_len);
            return new_ptr;
        }

        /// Keep the attribution registry in step with a direct mapping whose
        /// address or length changed.
        fn retrack(old_ptr: [*]u8, new_ptr: [*]u8, new_len: usize) void {
            Vma.unregisterRegion(old_ptr);
            Vma.registerRegion(new_ptr, new_len, Vma.currentAllocTag());
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (memory.len >= huge_page_size) {
                if (self.hugeLookup(memory.ptr, true)) |rounded| {
                    Vma.unregisterRegion(memory.ptr);
                    return hugetlb.unmap(memory.ptr, rounded);
                }
            }
            if (!direct(memory.len)) return self.backing.rawFree(memory, alignment, ret_addr);
            Vma.unregisterRegion(memory.ptr);
            pages.rawFree(memory, alignment, ret_addr);
        }
    };
}

/// A throwaway `Vma` instantiation: these tests exercise routing only.
const TestTag = enum { none };
const TestVma = @import("vma.zig").Vma(TestTag, .none, struct {
    fn n(_: TestTag) [:0]const u8 {
        return "none";
    }
}.n);

test "large allocator: small and large blocks round-trip" {
    var wrapper = LargeAllocator(TestVma).init(std.testing.allocator);
    const a = wrapper.allocator();
    for ([_]usize{ 16, 4096, 40 * 1024, 3 << 20 }) |len| {
        const block = try a.alloc(u8, len);
        @memset(block, 0xA5);
        a.free(block);
    }
}

test "large allocator: hugetlb-eligible blocks round-trip in every mode" {
    // The kernel pool may be empty or absent; every mode must still serve
    // the request (directly or via fallback) and route the free correctly.
    for ([_]hugetlb.Mode{ .off, .auto, .on }) |mode| {
        var wrapper = LargeAllocator(TestVma).init(std.testing.allocator);
        wrapper.huge_policy.setMode(mode);
        const a = wrapper.allocator();
        var block = try a.alloc(u8, 4 << 20);
        block[0] = 1;
        block[block.len - 1] = 2;
        if (a.resize(block, 4 << 20)) block = block.ptr[0 .. 4 << 20];
        a.free(block);
    }
}
