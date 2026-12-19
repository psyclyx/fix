//! Single-owner reclaiming scratch allocator for fiber and VM temporaries.
//!
//! Combines `ArenaAllocator`'s bulk `reset()`/`deinit()` safety (abandoned
//! allocations on error or speculative bail never leak) with O(1) per-call
//! reclamation so long-lived fibers (like the root evaluation fiber) reuse
//! freed scratch buffers in L1/L2 cache instead of accreting hundreds of
//! megabytes of dead temporaries across builtins (`derivationStrict`, `==`,
//! `toJSON`, `zipAttrsWith`, `listToAttrs`, `removeAttrs`).
//!
//! - Small/medium allocations (`<= 16 KiB`, alignment `<= 64B`): served from
//!   power-of-2 size-class free lists backed by 64-byte-aligned slabs. `free()`
//!   pushes back onto the class free list in O(1) with zero locks or syscalls.
//! - Large or over-aligned allocations (`> 16 KiB` or alignment `> 64B`):
//!   delegated directly to `child_allocator` with an embedded doubly-linked
//!   tracking node. `free()` unlinks and releases immediately; any abandoned
//!   large blocks are freed on `reset()`/`deinit()`.
//!
//! Single-owner-at-a-time usage is required (same threading contract as
//! `base.arena.ArenaAllocator`).

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const ScratchAllocator = struct {
    child_allocator: Allocator,
    free_lists: [num_classes]?*FreeNode = @splat(null),
    slab_head: ?*Slab = null,
    bump_pos: usize = 0,
    large_head: ?*LargeNode = null,

    const min_class_shift: u6 = 5; // 32B
    const max_class_shift: u6 = 14; // 16 KiB
    const min_class_bytes: usize = @as(usize, 1) << min_class_shift;
    const max_class_bytes: usize = @as(usize, 1) << max_class_shift;
    const num_classes: usize = max_class_shift - min_class_shift + 1;
    const max_small_align: usize = 64;

    const slab_align: Alignment = .@"64";
    const slab_header_bytes: usize = 64;
    const first_slab_bytes: usize = 8 * 1024;
    const regular_slab_bytes: usize = 64 * 1024;

    const FreeNode = struct {
        next: ?*FreeNode,
    };

    const Slab = struct {
        next: ?*Slab,
        total_bytes: usize,
    };

    const LargeNode = struct {
        prev: ?*LargeNode,
        next: ?*LargeNode,
        alloc_len: usize,
        header_bytes: u32,
        align_log2: u8,
    };

    comptime {
        assert(slab_header_bytes >= @sizeOf(Slab));
        assert(slab_header_bytes % max_small_align == 0);
        assert(@sizeOf(FreeNode) <= min_class_bytes);
        assert(@sizeOf(LargeNode) == 32);
        assert(@alignOf(LargeNode) == 8);
    }

    pub const ResetMode = union(enum) {
        free_all,
        retain_capacity,
        retain_with_limit: usize,
    };

    pub fn init(child_allocator: Allocator) ScratchAllocator {
        return .{ .child_allocator = child_allocator };
    }

    pub fn allocator(self: *ScratchAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn deinit(self: *ScratchAllocator) void {
        self.freeAllLarge(@returnAddress());
        self.freeAllSlabs(@returnAddress());
        self.free_lists = @splat(null);
        self.bump_pos = 0;
    }

    /// Reclaim every live or abandoned allocation. When retaining capacity,
    /// keeps at most one existing slab within the requested limit so recycled
    /// fibers avoid an immediate refill allocation.
    pub fn reset(self: *ScratchAllocator, mode: ResetMode) bool {
        const ra = @returnAddress();
        self.freeAllLarge(ra);
        self.free_lists = @splat(null);
        self.bump_pos = 0;

        const limit: usize = switch (mode) {
            .free_all => {
                self.freeAllSlabs(ra);
                return true;
            },
            .retain_capacity => std.math.maxInt(usize),
            .retain_with_limit => |lim| lim,
        };

        var kept: ?*Slab = null;
        var it = self.slab_head;
        while (it) |slab| {
            const next = slab.next;
            const usable = slab.total_bytes - slab_header_bytes;
            if (usable <= limit and (kept == null or slab.total_bytes > kept.?.total_bytes)) {
                if (kept) |old_kept| {
                    const raw: [*]u8 = @ptrCast(old_kept);
                    self.child_allocator.rawFree(raw[0..old_kept.total_bytes], slab_align, ra);
                }
                kept = slab;
            } else {
                const raw: [*]u8 = @ptrCast(slab);
                self.child_allocator.rawFree(raw[0..slab.total_bytes], slab_align, ra);
            }
            it = next;
        }
        if (kept) |k| k.next = null;
        self.slab_head = kept;
        return true;
    }

    fn freeAllSlabs(self: *ScratchAllocator, ra: usize) void {
        var it = self.slab_head;
        while (it) |slab| {
            const next = slab.next;
            const raw: [*]u8 = @ptrCast(slab);
            self.child_allocator.rawFree(raw[0..slab.total_bytes], slab_align, ra);
            it = next;
        }
        self.slab_head = null;
    }

    fn freeAllLarge(self: *ScratchAllocator, ra: usize) void {
        var it = self.large_head;
        while (it) |node| {
            const next = node.next;
            const user_addr = @intFromPtr(node) + @sizeOf(LargeNode);
            const raw_ptr: [*]u8 = @ptrFromInt(user_addr - node.header_bytes);
            const alloc_align: Alignment = @fromBackingInt(@intCast(node.align_log2));
            self.child_allocator.rawFree(raw_ptr[0..node.alloc_len], alloc_align, ra);
            it = next;
        }
        self.large_head = null;
    }

    inline fn isSmall(len: usize, alignment: Alignment) bool {
        return len <= max_class_bytes and alignment.toByteUnits() <= max_small_align;
    }

    inline fn classFor(len: usize, alignment: Alignment) usize {
        const eff = @max(len, @max(alignment.toByteUnits(), min_class_bytes));
        const pow2_shift = @bitSizeOf(usize) - @clz(eff - 1);
        return pow2_shift - min_class_shift;
    }

    inline fn classSize(cls: usize) usize {
        return min_class_bytes << @intCast(cls);
    }

    fn allocSlab(self: *ScratchAllocator, min_slot_bytes: usize, ra: usize) ?*Slab {
        const default_bytes = if (self.slab_head == null and min_slot_bytes <= first_slab_bytes - slab_header_bytes)
            first_slab_bytes
        else
            regular_slab_bytes;
        const total = @max(default_bytes, slab_header_bytes + min_slot_bytes);
        const raw = self.child_allocator.rawAlloc(total, slab_align, ra) orelse return null;
        const slab: *Slab = @ptrCast(@alignCast(raw));
        slab.* = .{ .next = self.slab_head, .total_bytes = total };
        self.slab_head = slab;
        self.bump_pos = 0;
        return slab;
    }

    fn allocSmall(self: *ScratchAllocator, cls: usize, ra: usize) ?[*]u8 {
        if (self.free_lists[cls]) |node| {
            self.free_lists[cls] = node.next;
            return @ptrCast(node);
        }
        const slot_size = classSize(cls);
        const slot_align: usize = @min(slot_size, max_small_align);
        var slab = self.slab_head orelse (self.allocSlab(slot_size, ra) orelse return null);
        var aligned_pos = mem.alignForward(usize, self.bump_pos, slot_align);
        if (aligned_pos + slot_size > slab.total_bytes - slab_header_bytes) {
            slab = self.allocSlab(slot_size, ra) orelse return null;
            aligned_pos = 0;
        }
        const slab_data: [*]u8 = @as([*]u8, @ptrCast(slab)) + slab_header_bytes;
        // Recycle the 32B alignment pad left when a >=64B slot follows a 32B slot.
        if (aligned_pos - self.bump_pos == min_class_bytes) {
            const pad_node: *FreeNode = @ptrCast(@alignCast(slab_data + self.bump_pos));
            pad_node.next = self.free_lists[0];
            self.free_lists[0] = pad_node;
        }
        self.bump_pos = aligned_pos + slot_size;
        return slab_data + aligned_pos;
    }

    fn allocLarge(self: *ScratchAllocator, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const req_align = alignment.toByteUnits();
        const alloc_align_bytes = @max(@alignOf(LargeNode), req_align);
        const alloc_align = Alignment.fromByteUnits(alloc_align_bytes);
        const header_bytes = mem.alignForward(usize, @sizeOf(LargeNode), alloc_align_bytes);
        const total = std.math.add(usize, header_bytes, len) catch return null;
        const raw = self.child_allocator.rawAlloc(total, alloc_align, ra) orelse return null;
        const user_ptr = raw + header_bytes;
        const node: *LargeNode = @ptrFromInt(@intFromPtr(user_ptr) - @sizeOf(LargeNode));
        node.* = .{
            .prev = null,
            .next = self.large_head,
            .alloc_len = total,
            .header_bytes = @intCast(header_bytes),
            .align_log2 = @backingInt(alloc_align),
        };
        if (self.large_head) |head| head.prev = node;
        self.large_head = node;
        return user_ptr;
    }

    fn unlinkLarge(self: *ScratchAllocator, node: *LargeNode) void {
        if (node.prev) |p| {
            p.next = node.next;
        } else {
            self.large_head = node.next;
        }
        if (node.next) |n| {
            n.prev = node.prev;
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *ScratchAllocator = @ptrCast(@alignCast(ctx));
        if (isSmall(len, alignment)) {
            return self.allocSmall(classFor(len, alignment), ra);
        }
        return self.allocLarge(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const self: *ScratchAllocator = @ptrCast(@alignCast(ctx));
        if (new_len == 0) return false;
        if (isSmall(buf.len, alignment)) {
            if (!isSmall(new_len, alignment)) return false;
            return classFor(buf.len, alignment) == classFor(new_len, alignment);
        }
        // Large block: stay large so free() still finds its LargeNode header.
        if (isSmall(new_len, alignment)) return false;
        const node: *LargeNode = @ptrFromInt(@intFromPtr(buf.ptr) - @sizeOf(LargeNode));
        const raw_ptr: [*]u8 = @ptrFromInt(@intFromPtr(buf.ptr) - node.header_bytes);
        const alloc_align: Alignment = @fromBackingInt(@intCast(node.align_log2));
        const new_total = std.math.add(usize, node.header_bytes, new_len) catch return false;
        if (self.child_allocator.rawResize(raw_ptr[0..node.alloc_len], alloc_align, new_total, ra)) {
            node.alloc_len = new_total;
            return true;
        }
        return false;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
        if (buf.len == 0) return;
        const self: *ScratchAllocator = @ptrCast(@alignCast(ctx));
        if (isSmall(buf.len, alignment)) {
            const cls = classFor(buf.len, alignment);
            const node: *FreeNode = @ptrCast(@alignCast(buf.ptr));
            node.next = self.free_lists[cls];
            self.free_lists[cls] = node;
            return;
        }
        const node: *LargeNode = @ptrFromInt(@intFromPtr(buf.ptr) - @sizeOf(LargeNode));
        self.unlinkLarge(node);
        const raw_ptr: [*]u8 = @ptrFromInt(@intFromPtr(buf.ptr) - node.header_bytes);
        const alloc_align: Alignment = @fromBackingInt(@intCast(node.align_log2));
        self.child_allocator.rawFree(raw_ptr[0..node.alloc_len], alloc_align, ra);
    }

    /// Test helper: count backing slabs currently held.
    fn slabCount(self: *const ScratchAllocator) usize {
        var n: usize = 0;
        var it = self.slab_head;
        while (it) |s| : (it = s.next) n += 1;
        return n;
    }
};

test "reclaims non-LIFO small allocations without growing slabs" {
    var scratch = ScratchAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    // Hold a pinned allocation so an arena could never rewind past it.
    const pinned = try a.alloc(u8, 64);
    @memset(pinned, 0xAB);

    for (0..4000) |_| {
        const tmp1 = try a.alloc(u8, 1024);
        const tmp2 = try a.alloc(u8, 200);
        tmp1[0] = 1;
        tmp2[0] = 2;
        // Free in FIFO (non-LIFO) order; both must recycle into free lists.
        a.free(tmp1);
        a.free(tmp2);
    }

    try std.testing.expectEqual(@as(usize, 1), scratch.slabCount());
    for (pinned) |b| try std.testing.expectEqual(@as(u8, 0xAB), b);
}

test "large and over-aligned allocations free immediately and clean up on reset" {
    var scratch = ScratchAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    // Immediate free of large and over-aligned blocks.
    for (0..32) |_| {
        const big = try a.alloc(u8, 64 * 1024);
        big[0] = 7;
        big[big.len - 1] = 9;
        a.free(big);

        const aligned = try a.alignedAlloc(u8, .fromByteUnits(256), 128);
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(aligned.ptr) % 256);
        a.free(aligned);
    }
    try std.testing.expect(scratch.large_head == null);

    // Abandoned small + large + over-aligned blocks must all be reclaimed by reset.
    _ = try a.alloc(u8, 50);
    _ = try a.alloc(u8, 40 * 1024);
    _ = try a.alignedAlloc(u8, .fromByteUnits(512), 64);
    try std.testing.expect(scratch.large_head != null);

    try std.testing.expect(scratch.reset(.{ .retain_with_limit = 64 * 1024 }));
    try std.testing.expect(scratch.large_head == null);
    try std.testing.expect(scratch.slabCount() <= 1);
}

test "randomized alloc, resize, remap, free, and abandon fuzz" {
    var scratch = ScratchAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    const Entry = struct {
        buf: []u8,
        align_val: Alignment,
        tag: u8,
    };
    var live: std.ArrayListUnmanaged(Entry) = .empty;
    defer live.deinit(std.testing.allocator);

    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rng = prng.random();
    const aligns = [_]Alignment{ .@"1", .@"2", .@"4", .@"8", .@"16", .@"32", .@"64", .fromByteUnits(128) };

    for (0..3000) |step| {
        const op = rng.uintLessThan(u8, 10);
        if (op < 5 or live.items.len == 0) {
            const al = aligns[rng.uintLessThan(usize, aligns.len)];
            const len: usize = if (rng.uintLessThan(u8, 16) == 0)
                rng.intRangeAtMost(usize, 16385, 48000)
            else
                rng.intRangeAtMost(usize, 1, 4096);
            const raw = a.rawAlloc(len, al, @returnAddress()) orelse unreachable;
            try std.testing.expectEqual(@as(usize, 0), @intFromPtr(raw) % al.toByteUnits());
            const tag: u8 = @truncate(step +% 1);
            const slice = raw[0..len];
            @memset(slice, tag);
            try live.append(std.testing.allocator, .{ .buf = slice, .align_val = al, .tag = tag });
        } else if (op < 8) {
            const idx = rng.uintLessThan(usize, live.items.len);
            const e = live.swapRemove(idx);
            try std.testing.expectEqual(e.tag, e.buf[0]);
            try std.testing.expectEqual(e.tag, e.buf[e.buf.len - 1]);
            a.rawFree(e.buf, e.align_val, @returnAddress());
        } else {
            const idx = rng.uintLessThan(usize, live.items.len);
            var e = &live.items[idx];
            const new_len: usize = rng.intRangeAtMost(usize, 1, 24000);
            if (a.rawResize(e.buf, e.align_val, new_len, @returnAddress())) {
                const kept = @min(e.buf.len, new_len);
                try std.testing.expectEqual(e.tag, e.buf[0]);
                try std.testing.expectEqual(e.tag, e.buf[kept - 1]);
                e.buf = e.buf.ptr[0..new_len];
                @memset(e.buf, e.tag);
            }
        }
        if (step == 1500) {
            // Simulate error-path abandonment and recycle.
            live.clearRetainingCapacity();
            _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        }
    }
    // Abandon remaining allocations; defer deinit must pass testing.allocator leak check.
}
