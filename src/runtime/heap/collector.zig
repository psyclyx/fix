//! GC collector driver for `ObjectHeap`: marking, generational sweep, and
//! threshold policy over the heap's storage model.
//!
//! These are free functions over `heap: *ObjectHeap` rather than methods (Zig
//! cannot add methods to a struct from another file). Hot allocation helpers
//! remain on `ObjectHeap` so they inline at their call sites.
//!

const std = @import("std");
const heap_mod = @import("../heap.zig");
const heap_edges = @import("edges.zig");
const ObjectHeap = heap_mod.ObjectHeap;
const HeapLocal = heap_mod.HeapLocal;
const Object = heap_mod.Object;
const ObjectId = heap_mod.ObjectId;
const Value = @import("../value.zig").Value;

const gc_debug = heap_mod.gc_debug;
const future_mod = @import("../future.zig");
const thunk_mod = @import("../thunk.zig");

/// Detector: stamp a swept thunk's future state with the poison sentinel.
/// The alloc-bitmap assert (`gcAssertLive`) only fires on id-based reads;
/// a claim loop that captured the `*Thunk` BEFORE parking re-derefs the raw
/// pointer after resume with no id check — the poisoned state makes that
/// `tryClaim` trap at the exact deref (see `future.poisoned_state`).
fn poisonSweptObject(heap: *ObjectHeap, id: ObjectId) void {
    const obj = heap.objects.getMut(id);
    switch (obj.tag()) {
        .thunk => obj.thunk.future.poison(),
        // Inline string text lives in the slot itself; memset it so a
        // dangling borrow reads visible garbage (the range-store analogue
        // is in freeObjectRanges).
        .heap_string_inline => @memset(&obj.heap_string_inline.text, 0xAA),
        else => {},
    }
}

pub const SweepStats = struct {
    objects_freed: u64 = 0,
};

const FreeRange = struct {
    segment: u32,
    offset: u32,
    len: u32,
};

/// Comptime `heap_mod.range_stores` row indices, so `freeObjectRanges` arms
/// name stores without restating field strings.
const si_values = heap_mod.rangeStoreIndex("values");
const si_attrs = heap_mod.rangeStoreIndex("attrs");
const si_attr_pos = heap_mod.rangeStoreIndex("attr_pos");
const si_bytes = heap_mod.rangeStoreIndex("bytes");

/// Collection-local streaming coalescer. Sweep order follows allocation order
/// closely (exactly on one worker, per-worker for a parallel minor), so adjacent
/// dead owners normally arrive consecutively — but not always back to back in
/// the same store: a loop that allocates a large list and a few small objects
/// per step interleaves ranges from a TLAB chunk with ranges reserved directly
/// from the store's tail. A single open interval per store would break the
/// large run at every small range and free each dead list separately, and a
/// growing sequence (`acc ++ [x]` in a fold) then never fits any freed hole.
/// So each store keeps a few open intervals and merges into whichever one
/// the range extends — still no per-range allocation, sorting, or hashing.
const RangeBatch = struct {
    const open_per_store = 4;

    heap: *ObjectHeap,
    fixed_dst: ?*HeapLocal,
    shard: usize = 0,
    pending: [heap_mod.range_stores.len][open_per_store]?FreeRange = @splat(@splat(null)),
    /// Round-robin eviction cursor per store once every interval is open.
    evict: [heap_mod.range_stores.len]u8 = @splat(0),

    fn global(heap: *ObjectHeap) RangeBatch {
        return .{ .heap = heap, .fixed_dst = null };
    }

    fn local(heap: *ObjectHeap, dst: *HeapLocal) RangeBatch {
        return .{ .heap = heap, .fixed_dst = dst };
    }

    fn add(self: *RangeBatch, comptime si: usize, range: FreeRange) void {
        const open = &self.pending[si];
        var empty: ?usize = null;
        for (open, 0..) |*slot, i| {
            const last = if (slot.*) |*last| last else {
                if (empty == null) empty = i;
                continue;
            };
            if (last.segment != range.segment) continue;
            if (last.offset + last.len == range.offset) {
                last.len += range.len;
                return;
            }
            if (range.offset + range.len == last.offset) {
                last.offset = range.offset;
                last.len += range.len;
                return;
            }
        }
        const i = empty orelse blk: {
            const victim = self.evict[si];
            self.evict[si] = @intCast((victim + 1) % open_per_store);
            self.emit(si, open[victim].?);
            break :blk victim;
        };
        open[i] = range;
    }

    fn emit(self: *RangeBatch, comptime si: usize, range: FreeRange) void {
        const dst = self.fixed_dst orelse blk: {
            const selected = &self.heap.worker_locals[self.shard];
            self.shard += 1;
            if (self.shard == self.heap.worker_locals.len) self.shard = 0;
            break :blk selected;
        };
        @field(dst, heap_mod.range_stores[si].free).push(self.heap.allocator, range.segment, range.offset, range.len);
    }

    fn flush(self: *RangeBatch) void {
        inline for (0..heap_mod.range_stores.len) |si| {
            for (&self.pending[si]) |*slot| {
                if (slot.*) |range| self.emit(si, range);
                slot.* = null;
            }
            self.evict[si] = 0;
        }
    }
};

/// A resolved thunk retained for incremental re-arming still owns its target's
/// capture range (runtime/incremental.zig); release the retention with it.
fn retainedSpillRange(heap: *ObjectHeap, id: ObjectId, t: *const thunk_mod.Thunk) ?thunk_mod.BytecodeThunk.SpillRange {
    const inc = heap.incremental orelse return null;
    const saved = &inc.saved[id];
    if (!saved.valid) return null;
    saved.checkKind(t.targetKind());
    saved.valid = false;
    return switch (t.targetKind()) {
        .bytecode => saved.target.bytecode.spillRange(),
        .deferred => saved.target.deferred.spillRange(),
        else => null,
    };
}

/// Free every filled object that `mark_bits` left unmarked. Must run at a
/// safepoint with no concurrent allocation.
pub fn sweep(heap: *ObjectHeap, mark_bits: []const u64) SweepStats {
    var stats: SweepStats = .{};
    heap.gcRetireRangeChunks();
    var ranges = RangeBatch.global(heap);
    if (comptime !gc_debug) heap.gcReconstructAllocBits();
    if (comptime gc_debug) verifyMarkClosed(heap, mark_bits);
    const object_count = heap.objects.count();
    const shard_count = heap.worker_locals.len;
    var shard: usize = 0;
    var id: ObjectId = 0;
    while (id < object_count) : (id += 1) {
        const word = id >> 6;
        if (word >= heap.collection.alloc_bits.len) break;
        const bit = @as(u64, 1) << @intCast(id & 63);
        if (heap.collection.alloc_bits[word] & bit == 0) continue;
        const is_marked = word < mark_bits.len and (mark_bits[word] & bit != 0);
        if (is_marked) continue;
        const local = &heap.worker_locals[shard];
        freeObjectRanges(heap, &ranges, id);
        if (comptime gc_debug) poisonSweptObject(heap, id);
        heap.collection.alloc_bits[word] &= ~bit;
        local.gc_free_objects.append(heap.allocator, id) catch {};
        stats.objects_freed += 1;
        shard += 1;
        if (shard >= shard_count) shard = 0;
    }
    ranges.flush();
    heap.gcRebalanceFreeLists();
    return stats;
}

// --- pacing policy ----------------------------------------------------------
//
// An allocation-volume pacer over a generational heap, the same shape as
// Go's GOGC: the heap is allowed to allocate a proportion of its live old
// generation between collections, and the old generation is fully collected
// whenever it has doubled since the last major. Nothing consults the size of
// the machine; the footprint follows the program's live set.
//
//   - Arming: below `arm_bytes` of reserved heap nothing is tracked — no write
//     barrier, no young lists, no free-list probes — so small evaluations pay
//     nothing. Everything allocated before arming is permanently old, which
//     bounds the pinned prefix to `arm_bytes`.
//   - Minor: requested once `alloc_since_gc` reaches
//     `max(min_nursery_bytes, old_bytes × growth_percent / 100)`.
//   - Major: the next collection escalates once `old_bytes` has grown by
//     `max(min_nursery_bytes, old_bytes_at_major)` (i.e. doubled).
//   - `--gc-budget` (optional `limit_bytes`) caps the nursery to the room left
//     under the limit and escalates to a major when the old generation pushes
//     against it. It is a soft limit: a live set larger than it still runs.

/// Pacer parameters. Defaults are fixed constants; `FIX_GC_ARM_MB`,
/// `FIX_GC_NURSERY_MB`, and `FIX_GC_GROWTH` (percent, like GOGC) override
/// them for measurement.
pub const Pacing = struct {
    /// Reserved heap bytes at which tracking arms. Evaluations that stay
    /// below it pay nothing for collection. Nix evaluations retain most of
    /// what they allocate early (the package-set fixpoints), so the pinned
    /// prefix this leaves is mostly live anyway, while arming any earlier
    /// costs small evaluations a stop-the-world and barrier overhead that
    /// reclaims almost nothing.
    arm_bytes: u64 = 1 << 30,
    /// Bytes of large ranges (`ObjectHeap.gc_large_range_bytes` and up)
    /// reserved before arming that arm tracking early, whatever the total.
    /// Real evaluations reserve few such ranges; a program that keeps copying
    /// a growing list, attrset, or string reserves them by the gigabyte,
    /// nearly all garbage, and pinning that below `arm_bytes` is what made
    /// `foldl' (a: b: a ++ b)` peak at several GiB.
    large_arm_bytes: u64 = 64 << 20,
    /// Smallest allocation volume between collections. It only binds while
    /// the old generation is under it, which the 1 GiB arm line rules out
    /// until a major finds a small live set or large-range churn arms early.
    /// Then it is the heap's headroom over the live set: a fold with a 240 KB
    /// live accumulator should not grow to half a GiB between collections.
    /// Also the floor of the soft limit's nursery.
    min_nursery_bytes: u64 = 128 << 20,
    /// Allocation allowed between collections per old-generation live byte,
    /// in percent. 100 bounds the steady-state heap near 2× live plus the
    /// major's doubling slack.
    growth_percent: u64 = 100,
    /// Print one line per collection (`FIX_GC_LOG`).
    log: bool = false,
};

/// Install the pacing policy. `limit_bytes` is the optional soft limit (0 =
/// none). `root_always` (`FIX_GC_ROOTS=1`) keeps precise transient rooting
/// live from evaluation start so a major can reclaim the pre-arming region
/// too; `collection.bootstrap_end` (captured now) bounds that region below.
/// Close the bootstrap set: everything allocated so far is never swept. The
/// boundary must be the bootstrap objects' end, not a chunk end: allocations
/// landing below it later would be pinned and rooted for the engine's life.
/// When one partly used chunk is the last reserved, its cursor is that end
/// (later fills of the chunk get ids at or above it); otherwise the partly
/// used chunks are retired, their unfilled tails recorded as at arming.
fn markBootstrapEnd(heap: *ObjectHeap) void {
    heap.collection.bootstrap_end = heap.allocatedObjectsEnd() orelse blk: {
        heap.discardObjectTLABs();
        break :blk heap.objects.count();
    };
}

pub fn enablePacing(heap: *ObjectHeap, limit_bytes: u64, root_always: bool) void {
    heap.collection.policy_enabled = true;
    const arm_bytes = heap.collection.pacing.arm_bytes;
    heap.collection.step_bytes = 0;
    heap.collection.limit_bytes = limit_bytes;
    heap.collection.threshold_bytes.store(if (limit_bytes > 0) @min(arm_bytes, limit_bytes / 2) else arm_bytes, .monotonic);
    markBootstrapEnd(heap);
    heap.collection.root_always = root_always;
    heap.collection.setRootActive(root_always);
    // Detector: with bits live from here (per-fill, gated on root tracking),
    // size the bitmap now — arming won't be the first sizer, and its re-size
    // outside constrained mode would otherwise wipe bits set in between.
    if (comptime gc_debug) if (root_always) heap.gcPresizeAllocBits();
}

/// Eager policy: arm immediately, with transient rooting live from the start
/// so every rooting gate is exercised. `step_bytes` > 0 (`FIX_GC_STEP_MB`)
/// collects every that many bytes of allocation instead of pacing.
pub fn enableCollect(heap: *ObjectHeap, step_bytes: u64) void {
    heap.collection.policy_enabled = true;
    heap.collection.step_bytes = step_bytes;
    heap.collection.limit_bytes = 0;
    // Validation path arms eagerly (bootstrap_end == the arming count, so the
    // pre-arming region is empty).
    markBootstrapEnd(heap);
    heap.collection.root_always = true;
    // Detector: presize the alloc bitmap here. `armTracking` only presizes
    // outside constrained mode, so without this the eager path would arm with
    // a ZERO-length bitmap and every per-fill `gcSetAllocBit` would drop its
    // bit, making the first tracked read false-trap "read after sweep".
    if (comptime gc_debug) heap.gcPresizeAllocBits();
    armTracking(heap);
    heap.collection.old_bytes = heap.totalReservedBytes();
    heap.collection.old_bytes_at_major = heap.collection.old_bytes;
    pace(heap);
}

/// Start young-slot tracking, the old-to-young write barrier, and free-list
/// reuse. Objects already allocated are treated as old. The caller must hold
/// the world stopped while the object TLABs are discarded and tracking is
/// published.
pub fn armTracking(heap: *ObjectHeap) void {
    heap.collection.collect_enabled = true;
    heap.collection.setRootActive(true); // arming turns rooting on (already on if constrained)
    heap.collection.track_from = heap.objects.count();
    heap.collection.threshold_bytes.store(std.math.maxInt(u64), .monotonic);
    // A partially used object TLAB contains reserved ids below the tracking
    // boundary. Discard it so every subsequent object enters the young-slot
    // lists; the discarded tails are recorded so the heap census keeps
    // excluding them (they stay pinned but forever unfilled).
    heap.discardObjectTLABs();
    // Detector build: pre-size the alloc bitmap to the whole object id
    // space so the incremental per-fill bit-set never reallocs (which
    // would free the array under a concurrent reader/setter at
    // --workers>1). With a stable array, set uses atomic-or and read uses
    // atomic-load — no lock on detector paths.
    // Constrained mode already sized-and-populated the bitmap from eval start
    // (enablePacing); re-sizing here would @memset those live bits to zero.
    if (comptime gc_debug) if (!heap.collection.root_always) heap.gcPresizeAllocBits();
}

/// The arming safepoint under the lazy policy: arm tracking and start
/// pacing. No mark, no sweep, no token bump — nothing allocated so far is
/// tracked, so there is nothing to reclaim yet. The pre-arming heap is
/// charged to the old generation as live.
pub fn armLazy(heap: *ObjectHeap) void {
    heap.ensureImageFreeListsLoaded();
    armTracking(heap);
    heap.collection.old_bytes = heap.totalReservedBytes();
    heap.collection.old_bytes_at_major = heap.collection.old_bytes;
    pace(heap);
}

/// Run a collection now via the registered callback (the evaluator's
/// mark+sweep). Caller must be at a safepoint. `collector_id` is the
/// worker driving the collection (its slot in the parallel mark).
pub fn runCollect(heap: *ObjectHeap, collector_id: u8) void {
    if (heap.collection.hook) |h| h.sample(h.ctx, collector_id);
}

/// Should the next collection be a major?
pub fn shouldMajor(heap: *const ObjectHeap) bool {
    const c = &heap.collection;
    // Constrained mode keeps precise transient roots from evaluation start
    // specifically so the pre-arming region can be reclaimed. Until one major
    // reconciles it, `track_from` still points at the later arming boundary.
    if (c.root_always and c.track_from != c.bootstrap_end) return true;
    const min_nursery_bytes = c.pacing.min_nursery_bytes;
    const grown = c.old_bytes -| c.old_bytes_at_major;
    if (grown >= @max(min_nursery_bytes, c.old_bytes_at_major)) return true;
    // Under a soft limit, reclaim old garbage once the old generation crowds
    // it — but only after real tenuring since the last major, so a live set
    // above the limit doesn't major every cycle.
    if (c.limit_bytes > 0 and c.old_bytes + min_nursery_bytes > c.limit_bytes and grown >= min_nursery_bytes) return true;
    return false;
}

/// Record a minor's survivors (all now tenured) against the old generation.
pub fn noteMinor(heap: *ObjectHeap, promoted_bytes: u64) void {
    heap.collection.old_bytes += promoted_bytes;
}

/// Record a major's full live set; it becomes the old generation's baseline.
pub fn noteMajor(heap: *ObjectHeap, live_bytes: u64) void {
    heap.collection.old_bytes = live_bytes;
    heap.collection.old_bytes_at_major = live_bytes;
}

/// Set the next collection trigger from the current old-generation estimate
/// and reset the allocation counters. World stopped.
fn pace(heap: *ObjectHeap) void {
    const c = &heap.collection;
    c.clearCollectRequest();
    heap.gcResetAllocCounters();
    if (c.step_bytes > 0) {
        c.alloc_trigger.store(c.step_bytes, .monotonic);
        return;
    }
    const min_nursery_bytes = c.pacing.min_nursery_bytes;
    var nursery = @max(min_nursery_bytes, (c.old_bytes *| c.pacing.growth_percent) / 100);
    if (c.limit_bytes > 0) nursery = @min(nursery, @max(c.limit_bytes -| c.old_bytes, min_nursery_bytes));
    c.alloc_trigger.store(nursery, .monotonic);
}

/// Called by the evaluator after every collection (after `noteMinor` /
/// `noteMajor`): repace, and advance the heap token.
pub fn afterCollect(heap: *ObjectHeap) void {
    if (comptime gc_debug) heap.gcVerifyByteRanges();
    pace(heap);
    // Invalidate all thread-local caches (thunk memo, attr IC, call IC)
    // that key on `token`. Current thunk-memo and attr-cache values were
    // traced as roots for this collection because a cache may momentarily be
    // their sole owner; the fresh token makes every old slot miss afterward,
    // before a recycled ObjectId can be mistaken for that prior value.
    heap.token = heap_mod.next_heap_token.fetchAdd(1, .monotonic);
}

/// Visit every remembered old source (STW). `cb(ctx, source_id)`.
pub fn forEachRemsetSource(heap: *ObjectHeap, ctx: anytype, comptime cb: fn (@TypeOf(ctx), ObjectId) void) void {
    for (heap.worker_locals) |*wl| for (wl.gc_remset.items) |sid| cb(ctx, sid);
}

pub fn remsetClear(heap: *ObjectHeap) void {
    for (heap.worker_locals) |*wl| wl.gc_remset.clearRetainingCapacity();
}

fn bitSet(bits: []const u64, id: ObjectId) bool {
    const word = id >> 6;
    return word < bits.len and bits[word] & (@as(u64, 1) << @intCast(id & 63)) != 0;
}

const ClosureCheck = enum { minor, full };

/// Verification policy over the canonical object-edge walk. Keeping the
/// checker separate from graph shape makes it impossible for diagnostics to
/// silently omit a newly-added object arm or thunk target.
const ClosureSink = struct {
    pub const Error = error{};

    heap: *const ObjectHeap,
    mark_bits: []const u64,
    parent: ObjectId,
    shown: *u32,
    check: ClosureCheck,

    fn checkObject(self: *ClosureSink, child: ObjectId) void {
        switch (self.check) {
            .minor => {
                if (!self.heap.gcIsYoung(child) or bitSet(self.mark_bits, child)) return;
                if (self.shown.* < 8) {
                    std.debug.print("GC MISSED EDGE: {s} {d} -> unmarked young {s} {d}\n", .{
                        @tagName(self.heap.objects.get(self.parent).tag()),
                        self.parent,
                        @tagName(self.heap.objects.get(child).tag()),
                        child,
                    });
                    self.shown.* += 1;
                }
            },
            .full => {
                if (!bitSet(self.heap.collection.alloc_bits, child) or bitSet(self.mark_bits, child)) return;
                if (self.shown.* < 8) {
                    std.debug.print("  TRACER-MISSED EDGE: marked {d} ({s}) -> unmarked {d} ({s})\n", .{
                        self.parent,
                        @tagName(self.heap.objects.get(self.parent).tag()),
                        child,
                        @tagName(self.heap.objects.get(child).tag()),
                    });
                    self.shown.* += 1;
                }
            },
        }
    }

    pub inline fn objectSlot(_: *ClosureSink) Error!void {}
    pub inline fn object(self: *ClosureSink, _: *const ObjectHeap, child: ObjectId) Error!void {
        self.checkObject(child);
    }
    pub inline fn chunk(_: *ClosureSink, _: heap_mod.ChunkId) Error!void {}
    pub inline fn value(self: *ClosureSink, _: *const ObjectHeap, child: Value) Error!void {
        if (ObjectHeap.gcHeapId(child)) |id| self.checkObject(id);
    }
    pub inline fn valueRange(self: *ClosureSink, heap: *const ObjectHeap, range: heap_mod.ValueRange) Error!void {
        for (heap.values.slice(range)) |child| try self.value(heap, child);
    }
    pub inline fn attrRange(self: *ClosureSink, heap: *const ObjectHeap, range: heap_mod.AttrRange) Error!void {
        // SoA: the T plane holds the values directly.
        for (heap.attrs.slice(range)) |entry_value| try self.value(heap, entry_value);
    }
    pub inline fn attrPositions(_: *ClosureSink, _: heap_mod.AttrPositions) Error!void {}
    pub inline fn capturedValues(self: *ClosureSink, heap: *const ObjectHeap, values: []const Value, _: bool) Error!void {
        for (values) |child| try self.value(heap, child);
    }
};

/// In detector builds, verify that every young child of a live object was
/// marked before sweeping. A failure identifies the missed parent-child edge.
pub fn verifyMinorClosure(heap: *ObjectHeap, mark_bits: []const u64) void {
    if (comptime !gc_debug) return;
    var shown: u32 = 0;
    // Include pinned objects because they may point into the young generation.
    var id: ObjectId = 0;
    const n = heap.objects.count();
    const pinned_floor = if (heap.collection.root_always)
        heap.collection.bootstrap_end
    else
        heap.collection.track_from;
    while (id < n and shown < 8) : (id += 1) {
        // Pinned pre-arming ids have no alloc bits (per-fill bit setting is
        // gated on root tracking) but are permanently live — and they are
        // exactly the OLD parents whose young referents depend entirely on
        // the remembered set. Verify their edges too, or a missed pinned→
        // young edge surfaces only later as a read-after-sweep.
        if (id >= pinned_floor) {
            const word = id >> 6;
            if (word >= heap.collection.alloc_bits.len) break;
            if (heap.collection.alloc_bits[word] & (@as(u64, 1) << @intCast(id & 63)) == 0) continue;
            // Only LIVE parents constrain the mark: a dead young object
            // (unmarked, about to be swept) may freely reference dead young
            // children. Old and marked-young parents are live.
            if (heap.gcIsYoung(id) and !bitSet(mark_bits, id)) continue;
        }
        var sink = ClosureSink{ .heap = heap, .mark_bits = mark_bits, .parent = id, .shown = &shown, .check = .minor };
        heap_edges.walkObject(ClosureSink, &sink, heap, id) catch unreachable;
    }
    if (shown > 0) @panic("gc: minor mark not closed — missed edge (see MISSED EDGE lines)");
}

/// Sweep the per-worker young-object lists. Marked objects are promoted in
/// place; unmarked objects return their slots and owned ranges to free lists.
pub fn minorCollect(heap: *ObjectHeap, mark_bits: []const u64) ObjectHeap.MinorStats {
    var st: ObjectHeap.MinorStats = .{};
    heap.gcGrowOldBits(heap.objects.count());
    heap.gcRetireRangeChunks();
    verifyMinorClosure(heap, mark_bits);
    // Return each dead allocation to its originating worker's shard. This
    // keeps mutator reuse local and lock-free even though the coordinator is
    // performing this serial sweep on every worker's behalf.
    for (heap.worker_locals) |*local| {
        var ranges = RangeBatch.local(heap, local);
        sweepYoungListInto(heap, local.gc_young_slots.items, local, &ranges, mark_bits, &st);
        ranges.flush();
        local.gc_young_slots.clearRetainingCapacity();
    }
    heap.gcRebalanceFreeLists();
    return st;
}

/// Sweep one young-object list into its allocation worker's free-list shard.
/// Lists are disjoint, so parallel helpers still have exactly one writer per
/// destination even when the helper and allocation worker differ.
fn sweepYoungListInto(heap: *ObjectHeap, src_ids: []const ObjectId, dst: *HeapLocal, ranges: *RangeBatch, mark_bits: []const u64, st: *ObjectHeap.MinorStats) void {
    for (src_ids) |id| {
        const word = id >> 6;
        const bit = @as(u64, 1) << @intCast(id & 63);
        const marked = word < mark_bits.len and (mark_bits[word] & bit != 0);
        if (marked) {
            heap.gcSetOld(id);
            st.promoted += 1;
        } else {
            // Detector builds retain the slot so stale reads trap reliably.
            freeObjectRanges(heap, ranges, id);
            if (comptime gc_debug) {
                poisonSweptObject(heap, id);
                if (word < heap.collection.alloc_bits.len) _ = @atomicRmw(u64, &heap.collection.alloc_bits[word], .And, ~bit, .monotonic);
            } else {
                dst.gc_free_objects.append(heap.allocator, id) catch {};
            }
            st.freed += 1;
        }
    }
}

// --- parallel minor sweep -------------------------------------------------

/// Arm the young-list work queue while the object count is quiescent.
pub fn beginMinorSweep(heap: *ObjectHeap, worker_count: u8) void {
    heap.gcGrowOldBits(heap.objects.count());
    heap.gcRetireRangeChunks();
    heap.collection.mark_slot.store(0, .release);
    heap.collection.minor_sweep_count = worker_count;
    heap.collection.minor_sweep_next.store(0, .monotonic);
    heap.collection.minor_sweep_done.store(0, .monotonic);
    heap.collection.minor_sweep_promoted.store(0, .monotonic);
    heap.collection.minor_sweep_freed.store(0, .monotonic);
    heap.collection.minor_sweep_open.store(false, .release);
}

/// Release helpers after the mark reaches closure.
pub fn openMinorSweep(heap: *ObjectHeap) void {
    heap.collection.minor_sweep_open.store(true, .release);
}

/// Claim and sweep young-object lists until the queue drains.
pub fn minorSweepClaimLoop(heap: *ObjectHeap, mark_bits: []const u64) void {
    while (!heap.collection.minor_sweep_open.load(.acquire)) std.atomic.spinLoopHint();
    var local_st: ObjectHeap.MinorStats = .{};
    while (true) {
        const i = heap.collection.minor_sweep_next.fetchAdd(1, .monotonic);
        if (i >= heap.collection.minor_sweep_count) break;
        const dst = &heap.worker_locals[i];
        var ranges = RangeBatch.local(heap, dst);
        sweepYoungListInto(heap, dst.gc_young_slots.items, dst, &ranges, mark_bits, &local_st);
        // Publish the final pending intervals before declaring this source
        // list swept; the coordinator uses `minor_sweep_done` as its fence.
        ranges.flush();
        dst.gc_young_slots.clearRetainingCapacity();
        _ = heap.collection.minor_sweep_done.fetchAdd(1, .release);
    }
    _ = heap.collection.minor_sweep_promoted.fetchAdd(local_st.promoted, .monotonic);
    _ = heap.collection.minor_sweep_freed.fetchAdd(local_st.freed, .monotonic);
}

/// Block until every young-object list has been swept.
pub fn waitMinorSweepDone(heap: *ObjectHeap) void {
    while (heap.collection.minor_sweep_done.load(.acquire) < heap.collection.minor_sweep_count) std.atomic.spinLoopHint();
}

/// Return the aggregate result after every list has drained.
pub fn finishMinorSweep(heap: *ObjectHeap) ObjectHeap.MinorStats {
    heap.gcRebalanceFreeLists();
    return .{
        .promoted = heap.collection.minor_sweep_promoted.load(.monotonic),
        .freed = heap.collection.minor_sweep_freed.load(.monotonic),
    };
}

/// Debug: verify the mark is closed — no MARKED object may reference an
/// unmarked filled object. A violation means the tracer missed an edge
/// (systematic bug); silence means marking is complete and any swept
/// object is genuinely unreachable (held only by a Zig local / untracked
/// root). Prints up to a few violations. STW-only.
pub fn verifyMarkClosed(heap: *ObjectHeap, mark_bits: []const u64) void {
    var shown: u32 = 0;
    var id: ObjectId = 0;
    const n = heap.objects.count();
    while (id < n and shown < 8) : (id += 1) {
        if (!bitSet(heap.collection.alloc_bits, id) or !bitSet(mark_bits, id)) continue;
        var sink = ClosureSink{ .heap = heap, .mark_bits = mark_bits, .parent = id, .shown = &shown, .check = .full };
        heap_edges.walkObject(ClosureSink, &sink, heap, id) catch unreachable;
    }
    if (shown > 0) std.debug.print("=== ^ mark NOT closed: tracer missed edges (bug) ===\n", .{});
}

/// Return a dead object's owned store ranges to the free lists. Ranges
/// are single-owner (every construction site reserves fresh + copies),
/// so this is the only owner — see docs/gc.md. Thunk *spilled*
/// upvalue/env storage records its segment range and is reclaimed either here
/// (unresolved dead thunk) or immediately after a force publishes its result.
/// `attrs_merge`/`boxed_int` own no ranges.
fn freeObjectRanges(heap: *ObjectHeap, ranges: *RangeBatch, id: ObjectId) void {
    const obj = heap.objects.get(id);
    const obj_tag = obj.tag();
    // A recycled slot must not answer to its previous occupant.
    if (heap.incremental) |inc| inc.clearName(id);
    if (comptime gc_debug) {
        const poison = Value.thunk(heap_mod.object_max_slots - 1);
        switch (obj_tag) {
            .list => for (heap.values.sliceMut(obj.list.range)) |*v| {
                v.* = poison;
            },
            .closure => for (heap.values.sliceMut(obj.closure.upvalues)) |*v| {
                v.* = poison;
            },
            .attrs => {
                const ar = obj.attrs.attrRange();
                for (heap.attrs.sliceMut(ar)) |*v| v.* = poison;
                for (heap.attrs.sliceSecondMut(ar)) |*n| n.* = heap_mod.gc_poison_name;
            },
            .shaped_attrs => for (heap.values.sliceMut(obj.shaped_attrs.valueRange())) |*v| {
                v.* = poison;
            },
            .builtin_closure => for (heap.values.sliceMut(obj.builtin_closure.args)) |*v| {
                v.* = poison;
            },
            .partial_app => for (heap.values.sliceMut(obj.partial_app.args)) |*v| {
                v.* = poison;
            },
            .context_string => {
                for (heap.attrs.sliceMut(obj.context_string.context)) |*v| v.* = poison;
                for (heap.attrs.sliceSecondMut(obj.context_string.context)) |*n| n.* = heap_mod.gc_poison_name;
            },
            .heap_string => @memset(heap.bytes.sliceMut(obj.heap_string.bytes), 0xAA),
            else => {},
        }
    }
    switch (obj_tag) {
        .list => {
            const r = obj.list.range;
            if (r.len > 0) ranges.add(si_values, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
        },
        .closure => {
            const r = obj.closure.upvalues;
            if (r.len > 0) ranges.add(si_values, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
        },
        .attrs => {
            const ar = obj.attrs.attrRange();
            if (ar.len > 0) ranges.add(si_attrs, .{ .segment = ar.segment, .offset = ar.offset, .len = ar.len });
            const pos = obj.attrs.attrPositions();
            if (pos.heapLen() > 0) {
                const pr = pos.heapRange();
                ranges.add(si_attr_pos, .{ .segment = pr.segment, .offset = pr.offset, .len = pr.len });
            }
        },
        .shaped_attrs => {
            const vr = obj.shaped_attrs.valueRange();
            if (vr.len > 0) ranges.add(si_values, .{ .segment = vr.segment, .offset = vr.offset, .len = vr.len });
            const pos = obj.shaped_attrs.attrPositions();
            if (pos.heapLen() > 0) {
                const pr = pos.heapRange();
                ranges.add(si_attr_pos, .{ .segment = pr.segment, .offset = pr.offset, .len = pr.len });
            }
        },
        .builtin_closure => {
            const r = obj.builtin_closure.args;
            if (r.len > 0) ranges.add(si_values, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
        },
        .partial_app => {
            const r = obj.partial_app.args;
            if (r.len > 0) ranges.add(si_values, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
        },
        .context_string => {
            const r = obj.context_string.context;
            if (r.len > 0) ranges.add(si_attrs, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
        },
        .thunk => {
            const t = &obj.thunk;
            if (t.targetSpillRange() orelse retainedSpillRange(heap, id, t)) |r|
                ranges.add(si_values, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
            if (heap.incremental) |inc| inc.noteFreed(id);
        },
        .heap_string => {
            const r = obj.heap_string.bytes;
            if (r.len > 0) ranges.add(si_bytes, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
        },
        .mapped_attrs => freeSparseSlotRanges(heap, ranges, &heap.objects.getMut(id).mapped_attrs.slots_raw),
        .mapped_list => freeSparseSlotRanges(heap, ranges, &heap.objects.getMut(id).mapped_list.slots_raw),
        .gen_list => freeSparseSlotRanges(heap, ranges, &heap.objects.getMut(id).gen_list.slots_raw),
        .merge_attrs, .boxed_int, .heap_string_inline => {},
    }
}

fn freeSparseSlotRanges(heap: *ObjectHeap, ranges: *RangeBatch, slots_raw: *usize) void {
    const raw = @atomicLoad(usize, slots_raw, .monotonic);
    if (raw == 0) return;
    slots_raw.* = 0;
    if ((raw & heap_mod.MappedAttrsObject.persisted_slots_tag) != 0) {
        const r = heap_mod.MappedAttrsObject.unpackSlotsRange(raw);
        if (r.len > 0) ranges.add(si_attrs, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
        return;
    }
    const slots: *heap_mod.MappedAttrsSlots = @ptrFromInt(raw);
    if (slots.persisted.len > 0) {
        const r = slots.persisted;
        ranges.add(si_attrs, .{ .segment = r.segment, .offset = r.offset, .len = r.len });
    }
    heap.freeMappedSlots(slots);
}
