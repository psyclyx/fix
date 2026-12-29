//! Work-stealing scheduler for parallel evaluation.
//!
//! Workers are symmetric. Every `worker_id ∈ 0..worker_count-1`
//! owns:
//!   - A task queue (`queues[id]`), receiving speculative and urgent
//!     submissions from any worker.
//!   - A ready-fiber queue (`ready_queues[id]`), receiving fibers
//!     woken by thunk resolves (`wakeFiberWaiters`). Both task and
//!     ready queues are stealable across workers.
//!   - A wake word (`wake_words[id]`) for futex-based parking.
//!
//! Worker 0 runs on the calling OS thread (it's the one returning the
//! result to the user); worker_ids 1..N-1 are helper threads spawned
//! in `start()`. There is no behavioral asymmetry beyond who created
//! the thread — submissions, steals, wakes, and ready-fiber routing
//! all treat workers uniformly.
//!
//! Each worker's drain loop:
//!   1. Pop own ready fiber, or steal one from another worker.
//!   2. Pop own task, or steal one from another worker (FIFO at the
//!      victim).
//!   3. Park on its wake_word until a submitter / waker nudges.
//!
//! Submissions may fail (full queue). Speculative submissions are
//! best-effort and additionally gated by a backlog cap. Urgent
//! (demand-driven) submissions skip the cap.

const std = @import("std");
const types = @import("runtime").types;
const sync = @import("base").sync;
const gc = @import("runtime").gc;
const heap_mod = @import("runtime").heap;
const future_mod = @import("runtime").future;
const containers = @import("base");
const clock = @import("base").clock;
const timebase = @import("base").timebase;
const build_options = @import("build_options");
pub const Config = @import("scheduler/config.zig").Config;
const gc_barrier_mod = @import("scheduler/gc_barrier.zig");
const queue = @import("scheduler/queues.zig");
pub const GcMarkHook = gc_barrier_mod.MarkHook;
const GcBarrier = gc_barrier_mod.Barrier;
pub const ReadyNode = queue.ReadyNode;
const ReadyQueue = queue.ReadyQueue;
pub const WakeWord = queue.WakeWord;

/// Idle-scan cost census (piggybacks on `-Dprof-main`, like the probes in
/// `probe/prof.zig` — the scheduler can't import that layer, so the tiny
/// tick + flush machinery is local). Buckets the cycles each drain-loop
/// probe class burns (own pops vs the O(N) per-peer steal scans over the
/// ready queues / urgent deques / novel rings / spec rings / cont deques).
/// Zero-cost when the build flag is off.
const scan_census_on = build_options.prof_main and timebase.supported;

pub const ScanCensus = struct {
    ready_pop_cy: u64 = 0,
    ready_pop_calls: u64 = 0,
    ready_pop_hits: u64 = 0,
    ready_steal_cy: u64 = 0,
    ready_steal_calls: u64 = 0,
    ready_steal_hits: u64 = 0,
    pop_own_cy: u64 = 0,
    pop_own_calls: u64 = 0,
    pop_own_hits: u64 = 0,
    urgent_steal_cy: u64 = 0,
    urgent_steal_calls: u64 = 0,
    urgent_steal_hits: u64 = 0,
    novel_steal_cy: u64 = 0,
    novel_steal_calls: u64 = 0,
    novel_steal_hits: u64 = 0,
    spec_steal_cy: u64 = 0,
    spec_steal_calls: u64 = 0,
    spec_steal_hits: u64 = 0,
};

threadlocal var scan_local: if (scan_census_on) ScanCensus else void = if (scan_census_on) ScanCensus{} else {};
var scan_totals_mu: std.atomic.Value(u8) = .init(0);
var scan_totals: ScanCensus = .{};

inline fn rdtscScan() u64 {
    if (comptime !scan_census_on) return 0;
    return timebase.read();
}

inline fn scanEnd(comptime prefix: []const u8, t0: u64, hit: bool) void {
    if (comptime !scan_census_on) return;
    @field(scan_local, prefix ++ "_cy") += rdtscScan() -% t0;
    @field(scan_local, prefix ++ "_calls") += 1;
    if (hit) @field(scan_local, prefix ++ "_hits") += 1;
}

/// Merge this thread's census into the global totals. Called on every
/// park (natural batching point) and once from the quiescence barrier /
/// report so helper exit paths don't strand their counters.
fn scanFlush() void {
    if (comptime !scan_census_on) return;
    while (scan_totals_mu.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    defer scan_totals_mu.store(0, .release);
    inline for (@typeInfo(ScanCensus).@"struct".field_names) |f| {
        @field(scan_totals, f) += @field(scan_local, f);
    }
    scan_local = .{};
}

/// Snapshot the idle-scan census for the tooling/presentation layer.
pub fn scanCensus() ?ScanCensus {
    if (comptime !scan_census_on) return null;
    scanFlush(); // caller's (worker 0's) residue
    return scan_totals;
}

pub const Task = union(enum) {
    /// Speculatively force a thunk to its result. The thunk lives in the
    /// shared ObjectHeap; ObjectId identifies it.
    force_thunk: types.ObjectId,
    /// Force a contiguous range of items from a list. Used by consumer-
    /// side fan-out so each scheduled task pays the queue + wake overhead
    /// once for a meaningful chunk of work instead of once per thunk.
    /// The helper looks up `list_id` in the heap, iterates
    /// `items[offset..offset+len]`, and forces each thunk-typed slot.
    /// `len` is u8 — batches are O(10s) of items; longer lists submit
    /// multiple batched tasks.
    force_list_range: ForceListRange,
    /// Demand-sibling prefetch (`FIX_SIBLING`): speculatively force every
    /// still-unresolved thunk member of one attrset. Submitted (once per
    /// attrset — see `ObjectHeap.sweep_filter`) when a DEMAND fiber's
    /// attr lookup misses the inline cache and lands on an unresolved
    /// member of a mid-sized attrset. The size gate limits wasted work on
    /// large sets where one lookup says little about sibling demand.
    force_attrs_sweep: types.ObjectId,
    /// Force a contiguous range of an attrset's entries — the attrs
    /// analogue of `force_list_range` (the heap lays attrs out as a
    /// positional slice, so the same offset/len shape works). Used by
    /// strict-attrset fan-out to batch queue submissions.
    force_attrs_range: ForceAttrsRange,
    /// Speculative import prefetch (`FIX_IMPORT_PREFETCH`): resolve +
    /// parse + compile + top-level-eval the `.nix` file named by this
    /// interned absolute path, populating the import registry ahead of
    /// the demand fiber. Discovered from `.path` constants of freshly
    /// compiled chunks (see `ChunkRegistry.register`); deduplicated
    /// per path by the Engine before submission. Holds no heap
    /// ObjectId — nothing to GC-mark.
    import_prefetch: types.InternId,
    /// Speculative readDir-children prefetch (`FIX_READDIR_PREFETCH`):
    /// when a cold `builtins.readDir` returns a directory-of-directories,
    /// the demand fiber may read each child sequentially.
    /// The submitter fans the child index space out as these range tasks;
    /// a helper re-reads the parent listing (warm FileCache hit) and
    /// readDirs the directory-kind children in `[offset, offset+len)`,
    /// warming the FileCache the demand fiber is about to walk. Pure
    /// cache population — no heap objects, no eval side effects, errors
    /// swallowed (failures are NOT cached, so demand replays them
    /// identically). Holds no heap ObjectId — nothing to GC-mark.
    readdir_prefetch: ReadDirPrefetch,
};

pub const ReadDirPrefetch = struct {
    /// Interned parent directory path (any spelling — the FileCache
    /// canonicalises, so helper and demand land on the same entry).
    dir: types.InternId,
    offset: u32,
    len: u16,
};

/// Which queue a popped/stolen task came from. Purely informational —
/// used by the `-Dprof-main` task census to attribute a `force_thunk`
/// to its submission class (urgent fan-out vs novel-lane vs bulk spec).
pub const Lane = enum(u8) { urgent, novel, spec };

pub const ForceListMode = enum(u8) {
    /// Force each thunk item to WHNF.
    shallow,
    /// Coercion-shaped recursive walk (`builtins.toJSON`, `derivationStrict`).
    coerce,
    /// Force each item to WHNF and, if it is an attrset, force its `name`
    /// attribute (`builtins.listToAttrs`), leaving `value` lazy.
    attrs_name,
};

pub const ForceListRange = struct {
    list_id: types.ObjectId,
    offset: u32,
    len: u8,
    mode: ForceListMode = .shallow,
    /// True when originated by the demand fiber, a demand urgent task, or a
    /// demand-rescued helper (propagates demand-safe sub-fan-out to helpers).
    demand: bool = false,
};

pub const ForceAttrsRange = struct {
    attrs_id: types.ObjectId,
    offset: u32,
    len: u8,
    /// Coercion-mode deep walk (see `ForceListMode.coerce`).
    coerce: bool = false,
    demand: bool = false,
};

/// Lock-free Chase-Lev work-stealing deque, specialized to `Task`.
///
/// Owner-only `push` and `pop` (LIFO) — atomic stores on `bottom`
/// with no CAS on the hot path. `steal` is multi-consumer (FIFO),
/// CAS-on-`top` to claim a slot.
///
/// Memory ordering follows the standard Chase-Lev formulation
/// (Le-Pop-Cohen-Nardelli-Padua 2013 revision):
///   - `bottom` writes use release; reads in stealers use acquire.
///   - `top` writes use seq_cst (CAS) so the owner's `pop` race for
///     the last element synchronises with concurrent steals.
///   - The seq_cst fence in `pop` after writing `bottom` is what
///     prevents the owner from "seeing past" a stealer that has
///     already taken the slot.
///
/// Capacity is fixed power-of-two; full push returns false and the
/// caller drops the task (speculation is best-effort; urgent
/// submission's cap is enforced upstream by `pending_tasks`).
///
/// The generic engine lives in `containers.Deque` (extracted so GC mark
/// work can reuse the same lock-free ring for `Deque(ObjectId)`); this is a
/// thin alias plus the `Task`-specific `gcMark` helper.
/// A queued task plus the monotonic-ns timestamp of when it was pushed. The
/// timestamp is only populated when flow tracing is on (`trace_flows`) — it
/// costs one clock read per push and lets the timeline anchor the work-stealing
/// arrow's producer end to the quantum that actually *created* the task (see
/// `Worker.drainStep`). Off the tracing path it's a dead `0` (negligible: the
/// deque slot grows 8 bytes, no clock read).
pub const TracedTask = struct {
    task: Task,
    push_ts: u64 = 0,
};

const TaskQueue = containers.Deque(TracedTask);

const SpecQueue = queue.SpecQueue(TracedTask);

/// GC: mark the objects referenced by pending tasks. A queued
/// `force_thunk`/`force_list_range` is a live reference (a helper — or,
/// after this collection, demand — may still force it). Called only at
/// the STW safepoint, so `top..bottom` is sync.
fn taskQueueGcMark(q: *const TaskQueue, tr: *gc.Tracer, heap: *const heap_mod.ObjectHeap) void {
    const t = q.top.v.load(.monotonic);
    const b = q.bottom.v.load(.monotonic);
    var i = t;
    while (i != b) : (i +%= 1) {
        switch (q.items[@intCast(i & q.mask)].load().task) {
            .force_thunk => |id| tr.markObject(heap, id),
            .force_list_range => |r| tr.markObject(heap, r.list_id),
            .force_attrs_sweep => |id| tr.markObject(heap, id),
            .force_attrs_range => |r| tr.markObject(heap, r.attrs_id),
            .import_prefetch, .readdir_prefetch => {},
        }
    }
}

/// GC: same, for the mutexed spec ring. STW-only — no mutator holds
/// `mu`, so a plain `tail..head` walk is sync.
fn specQueueGcMark(q: *const SpecQueue, tr: *gc.Tracer, heap: *const heap_mod.ObjectHeap) void {
    var i = q.tail;
    while (i != q.head) : (i +%= 1) {
        switch (q.items[i & q.mask].task) {
            .force_thunk => |id| tr.markObject(heap, id),
            .force_list_range => |r| tr.markObject(heap, r.list_id),
            .force_attrs_sweep => |id| tr.markObject(heap, id),
            .force_attrs_range => |r| tr.markObject(heap, r.attrs_id),
            .import_prefetch, .readdir_prefetch => {},
        }
    }
}

const monotonicNs = clock.monotonicNs;

// Demand-driven fanout arrives in bursts: when the urgent queue rejects,
// the caller falls back to serially forcing the rest of the list/attrset.
// Keep enough room that a NixOS toplevel fanout wave does not collapse
// back onto the critical path at 32 workers.
const urgent_queue_capacity: u32 = 4096;
const spec_queue_capacity: u32 = 4096;

/// Thread-local steal-start rotation. Avoids bouncing a global atomic counter
/// across cores on every steal probe while keeping victim selection fair.
threadlocal var steal_cursor: u32 = 0;

inline fn nextStealStart(worker_id: u8, bound: u8) u8 {
    if (bound <= 1) return 0;
    var s = steal_cursor;
    if (s == 0) s = (@as(u32, worker_id) +% 1) *% 0x9e37_79b1;
    s +%= 0x9e37_79b9;
    steal_cursor = s;
    return @intCast((s >> 16) % bound);
}

inline fn taskQueueHasItems(q: *const TaskQueue) bool {
    const t = q.top.v.load(.acquire);
    const b = q.bottom.v.load(.acquire);
    return @as(i64, @bitCast(b -% t)) > 0;
}

inline fn taskQueueLen(q: *const TaskQueue) u32 {
    const t = q.top.v.load(.monotonic);
    const b = q.bottom.v.load(.monotonic);
    const diff = @as(i64, @bitCast(b -% t));
    return if (diff > 0) @intCast(@min(diff, @as(i64, urgent_queue_capacity))) else 0;
}

/// Cap on helpers concurrently in the idle spin-rescan loop (see
/// `Scheduler.spinning_mask`). Warm spinners absorb microsecond inter-task
/// gaps without paying futex wait/wake pairs, while excess helpers past the
/// cap park in `parked_mask` at zero CPU cost.
inline fn maxSpinners(active_workers: u8) u32 {
    return @min(@as(u32, 3), @as(u32, active_workers -| 1));
}

/// Continuous demand-originated urgent work duration (ns) required before
/// elastic Tier-2 scaling expands past the Tier-1 core crew (`spec_helper_cap + 1`)
/// into wider / SMT sibling cores. Filters out sub-4ms option-merge and micro-
/// batch waves while engaging all host cores on genuinely wide parallel workloads.
pub const wide_saturation_ns: u64 = 4_000_000;
/// Maximum Tier-2 helpers added per elastic expansion wave. Graduating Tier-2
/// in bounded waves spaced by `wide_saturation_ns` (after prior helpers finish
/// booting) prevents a single transient stall or short burst from spawning
/// dozens of idle threads at once, while sustained wide workloads (including
/// 16-way package fan-out) still scale smoothly to `worker_count`.
pub const wide_spawn_step: u8 = 4;
const wide_min_backlog: u32 = 2;
const burst_wake_budget: u32 = 4;

pub const Scheduler = struct {
    /// Per-worker, cache-line-padded activity counters. A worker only
    /// ever touches `worker_counters[its_own_id]`, so the adds need no
    /// atomics and generate no inter-core coherence traffic. The
    /// `align(cache_line)` on the first field (128B on x86_64) rounds
    /// `@sizeOf(Counters)` up to a whole interference block AND aligns
    /// the slice allocation — a trailing `_pad` alone left the array
    /// 8-aligned, so slot boundaries could straddle line pairs and
    /// adjacent workers still shared a line.
    /// Pull-based source of cached-run import manifest paths. Tier-1 helpers
    /// drain this after urgent demand queues and before speculative thunks,
    /// avoiding the fragile spec-ring drip that dropped tokens under urgent
    /// fan-out backpressure (`pending_tasks >= cap`).
    pub const ManifestSource = struct {
        context: *anyopaque,
        next: *const fn (context: *anyopaque) ?types.InternId,
        remaining: *const std.atomic.Value(u32),
    };

    pub const Counters = struct {
        spec_ok: u64 align(std.atomic.cache_line) = 0,
        spec_rej: u64 = 0,
        urgent_ok: u64 = 0,
        urgent_rej: u64 = 0,
        pops: u64 = 0,
        steals: u64 = 0,
        parks: u64 = 0,
        sweeps: u64 = 0,
        evicts: u64 = 0,
        novel_ok: u64 = 0,
        spec_bails: u64 = 0,
        spec_adaptive_skipped: u64 = 0,
        spec_adaptive_promoted: u64 = 0,
        spec_adaptive_hits: u64 = 0,

        comptime {
            std.debug.assert(@sizeOf(Counters) % std.atomic.cache_line == 0);
        }
    };

    /// Direct-mapped probation probe table size (`thunk_id -> chunk_id`) for
    /// `FIX_ADAPTIVE_SPEC`. Lazily allocated (64 KiB) only when adaptive
    /// speculation is active; cleared at STW GC exit so recycled ObjectIds
    /// never stale-match.
    pub const spec_probe_count: usize = 8192;

    inline fn specProbeIndex(thunk_id: types.ObjectId) usize {
        const h: u32 = thunk_id *% 0x9E37_79B9;
        return @intCast(h >> (32 - @ctz(@as(u32, spec_probe_count))));
    }

    /// Record a speculative task abandoned at its root via
    /// `error.SpeculativeBail` (budget exhausted / demanded result already
    /// in hand). Called from the worker's task dispatch — off the hot
    /// path (once per bailed TASK, not per unwound thunk).
    pub fn noteSpecBail(self: *Scheduler, id: u8) void {
        self.bump(id, "spec_bails");
    }

    pub inline fn noteAdaptiveSkipped(self: *Scheduler, id: u8) void {
        self.bump(id, "spec_adaptive_skipped");
    }

    pub inline fn noteAdaptivePromoted(self: *Scheduler, id: u8) void {
        self.bump(id, "spec_adaptive_promoted");
    }

    pub inline fn noteAdaptiveHit(self: *Scheduler, id: u8) void {
        self.bump(id, "spec_adaptive_hits");
    }

    /// Bump one field of worker `id`'s own counter slot. `field` is the
    /// `Counters` field name. Bounds-guarded so a stray id can never
    /// corrupt memory — a miscounted stat is harmless, an OOB write is
    /// not. Single-writer per slot, so no RMW: a monotonic load + store
    /// (plain movs on x86) keeps `stats()` race-free when it runs while
    /// helpers are still parking or stealing after an eval returns.
    inline fn bump(self: *Scheduler, id: u8, comptime field: []const u8) void {
        if (id >= self.worker_count) return;
        const slot = &@field(self.resources.worker_counters[id], field);
        @atomicStore(u64, slot, @atomicLoad(u64, slot, .monotonic) + 1, .monotonic);
    }

    /// Cumulative scheduler activity counters. Read via `stats()`.
    /// All values are advisory — monotonic loads are fine.
    pub const Stats = struct {
        speculative_submitted: u64,
        speculative_rejected: u64,
        urgent_submitted: u64,
        urgent_rejected: u64,
        pops: u64,
        steals: u64,
        cont_steals: u64 = 0,
        cont_pushes: u64 = 0,
        parks: u64,
        /// Attrset sibling sweeps submitted (FIX_SIBLING).
        sweeps: u64 = 0,
        /// Novel-lane ring evictions: queued speculative tasks dropped unrun
        /// to admit a fresher first-seen chunk.
        evicts: u64 = 0,
        /// Novel-chunk speculative submissions (FIX_SPEC_NOVEL) — first-
        /// ever creation-time speculation of a code region, routed to the
        /// high-priority novel lane.
        novel_ok: u64 = 0,
        /// Speculative tasks abandoned at their root via
        /// `error.SpeculativeBail` (create/claim budget exhausted, or the
        /// demanded result arrived mid-task).
        spec_bails: u64 = 0,
        /// Creation-time or pre-claim speculative tasks skipped because their
        /// chunk latched cold under `FIX_ADAPTIVE_SPEC`.
        spec_adaptive_skipped: u64 = 0,
        /// Small-chunk speculative submissions promoted under `FIX_ADAPTIVE_SPEC`.
        spec_adaptive_promoted: u64 = 0,
        /// Real demand hits matched against probation speculative resolutions.
        spec_adaptive_hits: u64 = 0,
        /// Deepest VM value-stack sp seen across all workers, in Values.
        /// Multiply by `@sizeOf(Value)` (= 8) for a byte count.
        max_vm_sp: u64,
        /// Summed across all workers (main + helpers): time spent parked
        /// on the wake futex, in nanoseconds. Together with `busy_ns` and
        /// the wall-clock run time, this lets `--stats` show whether
        /// helpers were starved (idle ≫ busy ⇒ not enough parallel work)
        /// or saturated (busy ≈ wall × workers ⇒ CPU-bound).
        idle_ns: u64,
        /// Summed across all workers: time spent inside a fiber's
        /// `inner.resume_` (actual evaluation work). Excludes ready-queue
        /// pops and steal attempts.
        busy_ns: u64,
    };

    const Resources = struct {
        /// Demand-driven tasks, drained before speculative work.
        urgent_queues: []TaskQueue,
        /// Bulk speculative work. Owners pop newest; stealers take oldest.
        spec_queues: []SpecQueue,
        /// First-seen chunk speculation, drained before the bulk lane.
        novel_queues: []SpecQueue,
        /// Woken fibers, indexed by preferred worker.
        ready_queues: []ReadyQueue,
        threads: []std.Thread,
        wake_words: []WakeWord,
        /// Single-writer per-worker activity counters.
        worker_counters: []Counters,
        /// Fiber id to priority-inheritance flag. Atomic slots: a peer
        /// reaches an id through a thunk's claimer word, and the claim CAS
        /// does not release, so it orders nothing against registration.
        fiber_rescue: []std.atomic.Value(?*std.atomic.Value(u8)),
        /// Claimer id to its fiber's waiter: the wait-for graph's claim-edge
        /// resolver for cross-fiber cycle detection (`Future.closesWaitCycle`).
        claimers: future_mod.ClaimerDirectory,
    };

    pub const LazyStart = struct {
        context: *anyopaque,
        start_fn: *const fn (context: *anyopaque) bool,
    };

    const HelperFn = *const fn (worker_id: u8, sched: *Scheduler, raw_ctx: *anyopaque) void;

    fn runHelperEntry(fn_ptr: HelperFn, worker_id: u8, sched: *Scheduler, ctx: *anyopaque) void {
        _ = sched.controls.booting_helpers.fetchSub(1, .release);
        fn_ptr(worker_id, sched, ctx);
    }

    const Controls = struct {
        shutdown_flag: std.atomic.Value(bool) = .init(false),
        /// Helpers that have stopped forcing during shutdown.
        stopped_helpers: std.atomic.Value(u32) = .init(0),
        started: std.atomic.Value(bool) = .init(false),
        /// True once `start()` has armed elastic helper spawning. Allows
        /// `awaitHelpersQuiescent` to distinguish elastic schedulers from unit
        /// tests that spawn manual helper threads without calling `start()`.
        started_once: std.atomic.Value(bool) = .init(false),
        /// Live worker count (`1` = main only; `1 + k` = main plus helpers `1..k`).
        /// Frozen across every GC cycle and across shutdown by `spawn_mu`.
        active_workers: std.atomic.Value(u8) = .init(1),
        /// Helpers spawned via `std.Thread.spawn` that have not yet entered
        /// their thread entry. Prevents tight submit/steal bursts from
        /// over-spawning threads before already-spawned helpers boot.
        booting_helpers: std.atomic.Value(u32) = .init(0),
        /// Monotonic timestamp (ns) of the most recent elastic spawn. Bounds
        /// submitter-side spawns so worker 0 never stalls on repeated thread
        /// creation during a short burst.
        last_spawn_ns: std.atomic.Value(u64) = .init(0),
        /// Monotonic timestamp (ns) of the most recent Tier-2 wide expansion.
        /// Kept separate from `last_spawn_ns` so Tier-1 ramp never delays the
        /// first Tier-2 wave while consecutive Tier-2 waves observe
        /// `wide_saturation_ns`.
        last_wide_spawn_ns: std.atomic.Value(u64) = .init(0),
        /// Monotonic timestamp (ns) when all active helpers first became
        /// continuously saturated with unclaimed urgent work (0 = not
        /// saturated; cleared whenever any helper enters spin or park).
        saturated_since_ns: std.atomic.Value(u64) = .init(0),
        /// Serializes elastic helper spawning against GC barrier entry and
        /// shutdown so `active_workers` is invariant while the world is stopped.
        spawn_mu: sync.BlockingMutex = .{},
        helper_fn: ?HelperFn = null,
        helper_ctx: ?*anyopaque = null,
        /// Prevent workers from starting background tasks after demand finishes.
        suppress_background: std.atomic.Value(bool) = .init(false),
        /// Temporarily serialize evaluation while the debugger is active.
        debug_serial: std.atomic.Value(bool) = .init(false),
        /// Keep demand on one fiber (no fan-out tasks) while speculation
        /// continues: an incremental revision verifies on its demand chain.
        no_fanout: std.atomic.Value(bool) = .init(false),
        /// Blocking/daemon callbacks that still hold pointers into a parked
        /// fiber stack. Helper quiescence includes this count so no worker can
        /// unmap a suspended stack before its completion callback returns.
        external_jobs: std.atomic.Value(u32) = .init(0),
        /// Optional on-demand helper spawner for resumed incremental images:
        /// skips thread creation on no-change/cached runs and starts helpers
        /// on the first real parallel submission after fan-out is enabled.
        lazy_start: ?LazyStart = null,
    };

    const Metrics = struct {
        max_vm_sp: std.atomic.Value(u64) = .init(0),
        idle_ns: std.atomic.Value(u64) = .init(0),
        busy_ns: std.atomic.Value(u64) = .init(0),
    };

    allocator: std.mem.Allocator,
    /// Maximum number of workers, including worker 0 (main). Every worker
    /// slot owns a queue, a wake word, and a ready-fiber queue; worker 0 runs
    /// on the calling OS thread, and helpers `1..worker_count-1` spawn
    /// elastically on demand after `start()`.
    worker_count: u8,
    resources: Resources,
    controls: Controls = .{},
    // Globally hot counters use isolated interference blocks; the comptime
    // check below ensures no neighboring field shares one.
    /// Monotonic counter handing out fresh fiber ids at allocation.
    /// Fiber ids are scheduler-global so a fiber's identity doesn't
    /// change when it migrates across workers. Used to
    /// construct `ClaimerId` and to label the fiber in traces.
    next_fiber_id: containers.Isolated(u32),
    /// Total tasks currently pending across all helper queues. Used to
    /// (a) skip submissions when the backlog already saturates helpers
    /// and (b) synchronize pre-park checks against `parked_mask`.
    pending_tasks: containers.Isolated(u32),
    /// Bit `i` (`1 <= i < 64`) is set iff helper `i` is currently in its
    /// pre-park spin loop (warm and actively polling for work). Lets
    /// `nudgeHelper` skip futex wakes when enough warm spinners are already
    /// polling, while respecting the `spec_helper_cap` lane eligibility mask.
    /// Worker 0 is exempt (it's the demand thread).
    spinning_mask: containers.Isolated(u64),
    /// Per-lane task counts let idle workers skip empty queue classes.
    /// Increments happen after the queue push
    /// and decrements AFTER the take (same lag discipline as
    /// `pending_tasks`), so a zero is only ever transiently stale — the
    /// spin/wake protocol re-runs the scan within the same pass window.
    ready_pending: containers.Isolated(u32),
    urgent_pending: containers.Isolated(u32),
    /// Bit `i` (`1 <= i < 64`) is set iff helper `i` is parked on
    /// `wake_words[i]`. Submitters wake `@ctz(parked_mask)` (lowest ID first)
    /// so active work packs densely onto warm cores while excess helpers stay
    /// asleep at zero CPU cost; `0` means every active helper is busy.
    parked_mask: containers.Isolated(u64),
    /// Non-empty victim mask for `ready_queues`: bit `i` set ⇔ `ready_queues[i]`
    /// holds at least one woken fiber (maintained under each queue's mutex).
    ready_mask: containers.Isolated(u64),
    /// Non-empty victim hint for `urgent_queues`: bit `i` set when
    /// `urgent_queues[i]` has tasks; set lazily on `pushOwn` and cleared lazily
    /// by stealers with a seq_cst recheck so `stealExcluding` stays O(non-empty).
    urgent_mask: containers.Isolated(u64),
    /// Non-empty VICTIM masks for the two mutexed spec-ring lanes: bit i
    /// set ⇔ ring i holds at least one task. Stronger than a count — the
    /// steal scan jumps straight to a non-empty victim instead of
    /// locking every peer's ring in turn. Maintained under each ring's mutex on
    /// its
    /// empty↔non-empty transitions; flip volume is bounded by task
    /// throughput on lanes that are low-volume by design.
    novel_mask: containers.Isolated(u64),
    spec_mask: containers.Isolated(u64),
    metrics: Metrics = .{},

    /// Policy resolved once before workers start. Runtime queue and barrier
    /// state remains in dedicated fields below.
    config: Config = .{},
    /// Installed before `start()`; immutable while helpers run.
    manifest_source: ?ManifestSource = null,
    /// Lazily allocated `[spec_probe_count]std.atomic.Value(u64)` table mapping
    /// probation-resolved `thunk_id -> chunk_id` when `config.spec_adaptive` is
    /// enabled. Null (zero memory) when disabled.
    spec_probes: std.atomic.Value(?[*]std.atomic.Value(u64)) = .init(null),
    /// Remaining child-listing budget (`FIX_READDIR_PREFETCH_MAX`);
    /// decremented per SUBMITTED child range so a pathological readDir
    /// fan-out can't flood the queues. Atomic — any worker's readDir
    /// may submit.
    readdir_prefetch_budget: containers.Isolated(u32) = .init(0),
    /// Stop-the-world and parallel-mark phase coordination.
    gc_barrier: GcBarrier,

    /// `worker_count` includes the main thread (worker 0). The
    /// scheduler spawns `worker_count - 1` helper threads in `start()`;
    /// worker 0 runs on the calling thread.
    pub fn init(allocator: std.mem.Allocator, worker_count: u8) !Scheduler {
        const safe_worker_count: u8 = if (worker_count == 0) 1 else worker_count;

        // Two queues per worker — urgent (demand-driven) and speculative.
        // Plus one ready-fiber queue and one wake word. Symmetric task
        // ownership; the only thing not symmetric is who spawned which
        // thread.
        const urgent_queues = try allocator.alloc(TaskQueue, safe_worker_count);
        errdefer allocator.free(urgent_queues);
        var urgent_init: usize = 0;
        errdefer for (urgent_queues[0..urgent_init]) |*q| q.deinit(allocator);
        for (urgent_queues) |*q| {
            q.* = try TaskQueue.init(allocator, urgent_queue_capacity);
            urgent_init += 1;
        }

        const spec_queues = try allocator.alloc(SpecQueue, safe_worker_count);
        errdefer allocator.free(spec_queues);
        var spec_init: usize = 0;
        errdefer for (spec_queues[0..spec_init]) |*q| q.deinit(allocator);
        for (spec_queues, 0..) |*q, i| {
            q.* = try SpecQueue.init(allocator, spec_queue_capacity, @intCast(i));
            spec_init += 1;
        }

        const novel_queues = try allocator.alloc(SpecQueue, safe_worker_count);
        errdefer allocator.free(novel_queues);
        var novel_init: usize = 0;
        errdefer for (novel_queues[0..novel_init]) |*q| q.deinit(allocator);
        for (novel_queues, 0..) |*q, i| {
            q.* = try SpecQueue.init(allocator, spec_queue_capacity, @intCast(i));
            novel_init += 1;
        }

        const ready_queues = try allocator.alloc(ReadyQueue, safe_worker_count);
        errdefer allocator.free(ready_queues);
        for (ready_queues, 0..) |*r, i| r.* = ReadyQueue.init(@intCast(i));

        const helper_thread_count: u8 = if (safe_worker_count > 1) safe_worker_count - 1 else 0;
        const threads = try allocator.alloc(std.Thread, helper_thread_count);
        errdefer allocator.free(threads);

        const wake_words = try allocator.alloc(WakeWord, safe_worker_count);
        errdefer allocator.free(wake_words);
        for (wake_words) |*w| w.* = .{};

        const worker_counters = try allocator.alloc(Counters, safe_worker_count);
        errdefer allocator.free(worker_counters);
        for (worker_counters) |*c| c.* = .{};

        // Priority-inheritance registry (`FIX_RESCUE`). Sized to a generous
        // fiber high-water bound; ids beyond it skip promotion (advisory).
        const fiber_rescue = try allocator.alloc(std.atomic.Value(?*std.atomic.Value(u8)), 4096);
        errdefer allocator.free(fiber_rescue);
        for (fiber_rescue) |*slot| slot.* = .init(null);

        var claimers = try future_mod.ClaimerDirectory.init(allocator);
        errdefer claimers.deinit(allocator);

        var gc_barrier = try GcBarrier.init(allocator, safe_worker_count);
        errdefer gc_barrier.deinit(allocator);

        return .{
            .allocator = allocator,
            .worker_count = safe_worker_count,
            .resources = .{
                .urgent_queues = urgent_queues,
                .spec_queues = spec_queues,
                .novel_queues = novel_queues,
                .ready_queues = ready_queues,
                .threads = threads,
                .wake_words = wake_words,
                .worker_counters = worker_counters,
                .fiber_rescue = fiber_rescue,
                .claimers = claimers,
            },
            .next_fiber_id = .init(0),
            .pending_tasks = .init(0),
            .spinning_mask = .init(0),
            .ready_pending = .init(0),
            .urgent_pending = .init(0),
            .parked_mask = .init(0),
            .ready_mask = .init(0),
            .urgent_mask = .init(0),
            .novel_mask = .init(0),
            .spec_mask = .init(0),
            .gc_barrier = gc_barrier,
        };
    }

    pub fn configure(self: *Scheduler, config: Config) void {
        std.debug.assert(!self.controls.started.load(.acquire));
        self.config = config;
    }

    pub fn configuration(self: *const Scheduler) Config {
        return self.config;
    }

    pub fn isStarted(self: *const Scheduler) bool {
        return self.controls.started.load(.acquire);
    }

    /// Number of currently live workers (`1` = main only; `1 + k` = main plus
    /// helpers `1..k` spawned so far). Frozen across STW GC and shutdown.
    pub inline fn activeWorkerCount(self: *const Scheduler) u8 {
        return self.controls.active_workers.load(.acquire);
    }

    /// Ensure at least `min(target, worker_count)` workers are active (spawned).
    /// Returns the resulting active worker count (`>= 1`). Used by multi-entry
    /// `runTopLevels` so independent demanded roots start in parallel immediately.
    pub fn ensureActiveWorkers(self: *Scheduler, target: u8) u8 {
        const want: u8 = @max(@as(u8, 1), @min(target, self.worker_count));
        const cur = self.controls.active_workers.load(.acquire);
        if (cur >= want) return cur;
        return self.ensureActiveWorkersSlow(want);
    }

    noinline fn ensureActiveWorkersSlow(self: *Scheduler, want: u8) u8 {
        self.controls.spawn_mu.lock();
        defer self.controls.spawn_mu.unlock();
        var active = self.controls.active_workers.load(.monotonic);
        if (self.controls.shutdown_flag.load(.acquire) or !self.controls.started.load(.acquire)) return active;
        if (!self.gc_barrier.isIdle()) return active;
        const fn_ptr = self.controls.helper_fn orelse return active;
        const ctx = self.controls.helper_ctx orelse return active;
        while (active < want) : (active += 1) {
            if (!self.spawnHelperLocked(fn_ptr, ctx, active)) break;
        }
        return active;
    }

    pub fn setLazyStart(self: *Scheduler, starter: ?LazyStart) void {
        if (!self.isStarted()) self.controls.lazy_start = starter;
    }

    inline fn ensureStartedForSubmit(self: *Scheduler) bool {
        if (self.controls.started.load(.acquire)) return true;
        return self.ensureStartedSlow();
    }

    noinline fn ensureStartedSlow(self: *Scheduler) bool {
        const starter = self.controls.lazy_start orelse return true;
        return starter.start_fn(starter.context);
    }

    /// Toggle whether workers may start new background tasks. Set true
    /// once a demanded result is ready (see `suppress_background`); reset
    /// to false at the start of each top-level entry.
    pub inline fn setSuppressBackground(self: *Scheduler, v: bool) void {
        self.controls.suppress_background.store(v, .release);
    }

    pub fn setDebugSerial(self: *Scheduler, enabled: bool) void {
        self.controls.debug_serial.store(enabled, .release);
    }

    pub fn swapDebugSerial(self: *Scheduler, enabled: bool) bool {
        return self.controls.debug_serial.swap(enabled, .acq_rel);
    }

    pub fn swapNoFanout(self: *Scheduler, enabled: bool) bool {
        return self.controls.no_fanout.swap(enabled, .acq_rel);
    }

    pub fn noFanout(self: *const Scheduler) bool {
        return self.controls.no_fanout.load(.acquire);
    }

    pub inline fn backgroundSuppressed(self: *const Scheduler) bool {
        return self.controls.suppress_background.load(.acquire);
    }

    /// Allocate a fresh globally-unique fiber id. Called from
    /// `Worker.allocateFiber` so claimer identity doesn't depend on
    /// the worker that happened to create the fiber.
    pub fn allocFiberId(self: *Scheduler) u32 {
        return self.next_fiber_id.v.fetchAdd(1, .monotonic);
    }

    /// Register a fiber's `demand_rescue` flag under its id, so a peer that
    /// blocks on a thunk this fiber is computing can promote it. Called once
    /// per fiber allocation (`FIX_RESCUE`).
    pub fn registerRescue(self: *Scheduler, fiber_id: u32, flag: *std.atomic.Value(u8)) void {
        if (fiber_id < self.resources.fiber_rescue.len) self.resources.fiber_rescue[fiber_id].store(flag, .release);
    }

    /// Publish a fiber's waiter under its claimer id before the fiber can
    /// claim anything, so a cycle walk can follow claims back to waits.
    pub fn registerClaimer(self: *Scheduler, claimer: future_mod.ClaimerId, waiter: *future_mod.Waiter) !void {
        try self.resources.claimers.register(self.allocator, claimer, waiter);
    }

    pub fn claimerDirectory(self: *const Scheduler) *const future_mod.ClaimerDirectory {
        return &self.resources.claimers;
    }

    /// Promote the fiber currently computing a demanded thunk into rescue
    /// mode: its sub-forces go urgent and it stops bailing. Advisory — if the
    /// id is stale (fiber moved on) the flag just over-prioritises one task,
    /// and it's cleared at the next task boundary. Id extracted from the
    /// thunk's `ClaimerId` (== fiber id).
    pub fn promoteFiber(self: *Scheduler, fiber_id: u32) void {
        if (fiber_id < self.resources.fiber_rescue.len) {
            if (self.resources.fiber_rescue[fiber_id].load(.acquire)) |flag| flag.store(1, .release);
        }
    }

    pub fn stats(self: *const Scheduler) Stats {
        // Sum the per-worker slots. Usually called after the eval has
        // quiesced, but idle helpers may still bump `parks`/`steals`
        // (`bump`), so read each slot with a monotonic load.
        var c: Counters = .{};
        for (self.resources.worker_counters) |*w| {
            inline for (@typeInfo(Counters).@"struct".field_names) |name| {
                @field(c, name) += @atomicLoad(u64, &@field(w, name), .monotonic);
            }
        }
        return .{
            .speculative_submitted = c.spec_ok,
            .speculative_rejected = c.spec_rej,
            .urgent_submitted = c.urgent_ok,
            .urgent_rejected = c.urgent_rej,
            .pops = c.pops,
            .steals = c.steals,
            .parks = c.parks,
            .sweeps = c.sweeps,
            .evicts = c.evicts,
            .novel_ok = c.novel_ok,
            .spec_bails = c.spec_bails,
            .spec_adaptive_skipped = c.spec_adaptive_skipped,
            .spec_adaptive_promoted = c.spec_adaptive_promoted,
            .spec_adaptive_hits = c.spec_adaptive_hits,
            .max_vm_sp = self.metrics.max_vm_sp.load(.monotonic),
            .idle_ns = self.metrics.idle_ns.load(.monotonic),
            .busy_ns = self.metrics.busy_ns.load(.monotonic),
        };
    }

    /// Worker shutdown reports the deepest fiber stack and VM sp it
    /// observed. We monotonically max into the scheduler counters so
    /// `--stats` can show the high-water across the whole eval.
    pub fn reportVmStackHighWater(self: *Scheduler, max_vm_sp: u64) void {
        atomicMax(&self.metrics.max_vm_sp, max_vm_sp);
    }

    /// Worker shutdown reports its accumulated idle (parked) and busy
    /// (fiber-resume) nanoseconds. Summed across all workers so the
    /// scheduler stats expose total CPU-time spent each way.
    pub fn reportWorkerTiming(self: *Scheduler, idle_ns: u64, busy_ns: u64) void {
        _ = self.metrics.idle_ns.fetchAdd(idle_ns, .monotonic);
        _ = self.metrics.busy_ns.fetchAdd(busy_ns, .monotonic);
    }

    fn atomicMax(slot: *std.atomic.Value(u64), value: u64) void {
        while (true) {
            const current = slot.load(.monotonic);
            if (value <= current) return;
            if (slot.cmpxchgWeak(current, value, .monotonic, .monotonic) == null) return;
        }
    }

    /// GC: mark all objects referenced by pending tasks across
    /// every worker's urgent + spec queues. Roots for the collector — a
    /// queued task will still be forced. STW-only.
    pub fn gcMarkPendingTasks(self: *const Scheduler, tr: *gc.Tracer, heap: *const heap_mod.ObjectHeap) void {
        for (self.resources.urgent_queues) |*q| taskQueueGcMark(q, tr, heap);
        for (self.resources.spec_queues) |*q| specQueueGcMark(q, tr, heap);
        for (self.resources.novel_queues) |*q| specQueueGcMark(q, tr, heap);
    }

    pub fn deinit(self: *Scheduler) void {
        self.shutdown();
        // A completion callback publishes its Future before dropping this
        // count. That publication can let worker 0 finish its fiber and return
        // from evaluation while the callback still holds stack/scheduler
        // pointers. Helper barriers normally drain the count, but a
        // single-worker scheduler has no helper to cross one.
        self.awaitExternalJobs();
        if (self.spec_probes.swap(null, .acq_rel)) |ptr| {
            const table: []std.atomic.Value(u64) = ptr[0..spec_probe_count];
            self.allocator.free(table);
        }
        if (self.resources.fiber_rescue.len != 0) self.allocator.free(self.resources.fiber_rescue);
        self.resources.claimers.deinit(self.allocator);
        self.allocator.free(self.resources.wake_words);
        for (self.resources.urgent_queues) |*q| q.deinit(self.allocator);
        self.allocator.free(self.resources.urgent_queues);
        for (self.resources.spec_queues) |*q| q.deinit(self.allocator);
        self.allocator.free(self.resources.spec_queues);
        for (self.resources.novel_queues) |*q| q.deinit(self.allocator);
        self.allocator.free(self.resources.novel_queues);
        self.allocator.free(self.resources.ready_queues);
        self.allocator.free(self.resources.threads);
        self.allocator.free(self.resources.worker_counters);
        self.gc_barrier.deinit(self.allocator);
    }

    /// Push a woken fiber's ReadyNode onto the target worker's
    /// ready queue and nudge it. A no-op if the node is already
    /// queued — the CAS lets multiple racing wakers / runner tails
    /// safely call this for the same fiber; only the first push
    /// takes effect, the rest are dropped.
    pub fn enqueueReady(self: *Scheduler, target_worker_id: u8, node: *ReadyNode) void {
        if (node.queued.cmpxchgStrong(0, 1, .acq_rel, .monotonic) != null) {
            return;
        }
        self.resources.ready_queues[target_worker_id].push(node, &self.ready_mask.v);
        _ = self.ready_pending.v.fetchAdd(1, .seq_cst);
        if (target_worker_id == 0) {
            // Worker 0 (main) is not tracked in `parked_mask`; always wake it.
            self.wakeWorker(0);
        } else if (target_worker_id < 64) {
            const bit: u64 = @as(u64, 1) << @intCast(target_worker_id);
            if ((self.parked_mask.v.load(.seq_cst) & bit) != 0) {
                if ((self.parked_mask.v.fetchAnd(~bit, .acq_rel) & bit) != 0) {
                    self.wakeWorker(target_worker_id);
                    return;
                }
            }
            // Preferred owner is busy; if no warm spinner is already polling,
            // wake the lowest-ID parked helper so the woken fiber does not
            // wait behind the owner's quantum.
            if (self.spinning_mask.v.load(.seq_cst) == 0) {
                _ = self.nudgeParkedHelper(self.worker_count);
            }
        } else {
            self.wakeWorker(target_worker_id);
        }
    }

    /// Pop from the given worker's own ready queue.
    pub fn popReady(self: *Scheduler, worker_id: u8) ?*ReadyNode {
        const t0 = rdtscScan();
        const n = self.resources.ready_queues[worker_id].pop(&self.ready_mask.v);
        scanEnd("ready_pop", t0, n != null);
        if (n != null) _ = self.ready_pending.v.fetchSub(1, .monotonic);
        return n;
    }

    /// Try to steal a ready fiber from any other worker's queue. Used
    /// when the caller's own ready + task queues are empty so a fiber
    /// woken on a busy worker still gets resumed promptly.
    pub fn stealReady(self: *Scheduler, my_worker_id: u8) ?*ReadyNode {
        if (self.worker_count < 2) return null;
        // Stealable-work summary: no woken fiber is sitting anywhere —
        // skip the queue walk (see `ready_pending`).
        if (self.ready_pending.v.load(.monotonic) == 0) return null;
        const t0 = rdtscScan();
        const bound = @max(self.controls.active_workers.load(.monotonic), @as(u8, 1));
        const start_idx = nextStealStart(my_worker_id, bound);
        var m: u64 = self.ready_mask.v.load(.acquire);
        if (my_worker_id < 64) m &= ~(@as(u64, 1) << @intCast(my_worker_id));
        while (m != 0) {
            const hi = m & (~@as(u64, 0) << @intCast(@min(start_idx, 63)));
            const idx: u8 = @intCast(@ctz(if (hi != 0) hi else m));
            m &= ~(@as(u64, 1) << @intCast(idx));
            if (self.resources.ready_queues[idx].pop(&self.ready_mask.v)) |n| {
                _ = self.ready_pending.v.fetchSub(1, .monotonic);
                scanEnd("ready_steal", t0, true);
                return n;
            }
        }
        if (self.worker_count > 64) {
            var i: u8 = 64;
            while (i < self.worker_count) : (i += 1) {
                if (i == my_worker_id) continue;
                if (self.resources.ready_queues[i].pop(&self.ready_mask.v)) |n| {
                    _ = self.ready_pending.v.fetchSub(1, .monotonic);
                    scanEnd("ready_steal", t0, true);
                    return n;
                }
            }
        }
        scanEnd("ready_steal", t0, false);
        return null;
    }

    /// Arm elastic helper spawning. Records `workerFn(worker_id, sched, ctx)`
    /// without eagerly creating OS threads: helpers `1..worker_count-1` spawn
    /// on demand as parallel backlog outgrows the currently active workers.
    /// Idempotent: subsequent calls return immediately.
    pub fn start(self: *Scheduler, comptime workerFn: anytype, ctx: anytype) !void {
        const Ctx = @TypeOf(ctx);
        comptime {
            const info = @typeInfo(Ctx);
            std.debug.assert(info == .pointer and info.pointer.size == .one);
        }
        const Trampoline = struct {
            fn run(worker_id: u8, sched: *Scheduler, raw: *anyopaque) void {
                const typed: Ctx = @ptrCast(@alignCast(raw));
                workerFn(worker_id, sched, typed);
            }
        };

        self.controls.spawn_mu.lock();
        defer self.controls.spawn_mu.unlock();
        if (self.controls.started.load(.acquire) or self.controls.shutdown_flag.load(.acquire)) return;
        if (self.config.spec_adaptive and self.spec_probes.load(.monotonic) == null) {
            const table = try self.allocator.alloc(std.atomic.Value(u64), spec_probe_count);
            @memset(std.mem.sliceAsBytes(table), 0);
            self.spec_probes.store(table.ptr, .release);
        }
        self.controls.helper_fn = Trampoline.run;
        self.controls.helper_ctx = @ptrCast(ctx);
        self.controls.started_once.store(true, .release);
        self.controls.started.store(true, .release);
    }

    /// Quiescence barrier for shutdown: each helper calls this AFTER its
    /// `run` loop exits and BEFORE it destroys its fibers, so all forcing
    /// has stopped before any fiber is freed. Without it, a helper could
    /// `Worker.deinit` (free) a still-enrolled speculative fiber while
    /// another helper, finishing its last quantum, resolves that fiber's
    /// thunk and wakes the freed fiber → use-after-free. Once every helper
    /// is past this point, no `wakeFiberWaiters` can run, so the orphaned
    /// dangling waiters are never walked.
    pub fn awaitHelpersQuiescent(self: *Scheduler) void {
        if (comptime scan_census_on) scanFlush();
        const live_workers: u8 = if (self.controls.started_once.load(.acquire))
            self.controls.active_workers.load(.acquire)
        else
            self.worker_count;
        const helpers: u32 = if (live_workers > 1) live_workers - 1 else 0;
        if (helpers != 0) {
            const prev = self.controls.stopped_helpers.fetchAdd(1, .acq_rel);
            if (prev + 1 >= helpers) {
                sync.Futex.wake(&self.controls.stopped_helpers, std.math.maxInt(u32));
            } else {
                while (true) {
                    const cur = self.controls.stopped_helpers.load(.acquire);
                    if (cur >= helpers) break;
                    sync.Futex.wait(&self.controls.stopped_helpers, cur);
                }
            }
        }
        // Once every helper crossed the barrier, nobody can submit another
        // fiber-scoped external job. Wait for callbacks already holding stack
        // cells/Future pointers to publish and return before Worker.deinit.
        self.awaitExternalJobs();
    }

    fn awaitExternalJobs(self: *Scheduler) void {
        while (true) {
            const cur = self.controls.external_jobs.load(.acquire);
            if (cur == 0) break;
            sync.Futex.wait(&self.controls.external_jobs, cur);
        }
    }

    pub fn externalJobBegin(self: *Scheduler) void {
        _ = self.controls.external_jobs.fetchAdd(1, .acq_rel);
    }

    pub fn externalJobEnd(self: *Scheduler) void {
        const previous = self.controls.external_jobs.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous == 1) sync.Futex.wake(&self.controls.external_jobs, std.math.maxInt(u32));
    }

    /// Signal helpers to exit and wait for them. Idempotent.
    pub fn shutdown(self: *Scheduler) void {
        if (!self.controls.started.swap(false, .acq_rel)) return;
        // Tell any in-flight speculative force to bail at its next
        // checkpoint instead of running a possibly-huge body to completion
        // — otherwise shutdown blocks on a helper finishing dead work the
        // result never needed (see force.zig SpeculativeBail).
        // Set `no_fanout` alongside `suppress_background` so fibers that
        // were previously promoted by `demand_rescue` also bail immediately
        // instead of bypassing `backgroundSuppressed()` in
        // `enforceSpeculationBudget`.
        self.setSuppressBackground(true);
        _ = self.swapNoFanout(true);
        // Publish `shutdown_flag` and snapshot `active_workers` under
        // `spawn_mu` so no elastic spawn can race teardown and every spawned
        // helper observes the exact final helper count in `awaitHelpersQuiescent`.
        const spawned: u8 = blk: {
            self.controls.spawn_mu.lock();
            defer self.controls.spawn_mu.unlock();
            self.controls.shutdown_flag.store(true, .release);
            const active = self.controls.active_workers.load(.acquire);
            break :blk if (active > 1) active - 1 else 0;
        };
        var i: u8 = 1;
        while (i <= spawned) : (i += 1) self.wakeWorker(i);
        for (self.resources.threads[0..spawned]) |t| t.join();
    }

    /// Enable push-time stamping for the work-stealing flow arrows. Called
    /// once at startup when `--timeline` is active.
    pub fn setTraceFlows(self: *Scheduler, on: bool) void {
        std.debug.assert(!self.isStarted());
        self.config.trace_flows = on;
    }

    pub inline fn bumpSweeps(self: *Scheduler, id: u8) void {
        self.bump(id, "sweeps");
    }

    noinline fn ensureSpecProbesSlow(self: *Scheduler) ?[*]std.atomic.Value(u64) {
        self.controls.spawn_mu.lock();
        defer self.controls.spawn_mu.unlock();
        if (self.spec_probes.load(.acquire)) |existing| return existing;
        const table = self.allocator.alloc(std.atomic.Value(u64), spec_probe_count) catch return null;
        @memset(std.mem.sliceAsBytes(table), 0);
        self.spec_probes.store(table.ptr, .release);
        return table.ptr;
    }

    /// Record a probation speculative resolution (`thunk_id -> chunk_id`) BEFORE
    /// `thunk.resolveDemanded(..., false)` publishes `.resolved` with release
    /// semantics. The thunk's release-acquire pair orders this `.monotonic` store
    /// before any demander's `takeSpecProbe` load on the resolved thunk.
    pub fn recordSpecProbe(self: *Scheduler, thunk_id: types.ObjectId, chunk_id: types.ChunkId) void {
        const ptr = self.spec_probes.load(.acquire) orelse self.ensureSpecProbesSlow() orelse return;
        const packed_entry: u64 = (@as(u64, chunk_id) << 32) | @as(u64, thunk_id +% 1);
        ptr[specProbeIndex(thunk_id)].store(packed_entry, .monotonic);
    }

    /// Consume a probation probe entry if `thunk_id` matches. Misses execute a
    /// single `.monotonic` load with zero writes (cache line stays Shared); hits
    /// atomically clear the slot to prevent duplicate credit across concurrent
    /// demanders or recycled ObjectIds.
    pub inline fn takeSpecProbe(self: *Scheduler, thunk_id: types.ObjectId) ?types.ChunkId {
        const ptr = self.spec_probes.load(.acquire) orelse return null;
        const slot = &ptr[specProbeIndex(thunk_id)];
        const entry = slot.load(.monotonic);
        if (@as(u32, @truncate(entry)) != (thunk_id +% 1)) return null;
        if (slot.cmpxchgStrong(entry, 0, .monotonic, .monotonic) != null) return null;
        return @intCast(entry >> 32);
    }

    /// STW-only: clear probation probes before releasing parked mutators so
    /// ObjectIds swept and reused after GC cannot match pre-GC chunks.
    pub fn clearSpecProbesQuiescent(self: *Scheduler) void {
        if (self.spec_probes.load(.acquire)) |ptr| {
            @memset(std.mem.sliceAsBytes(ptr[0..spec_probe_count]), 0);
        }
    }

    /// Enable/configure readDir-children prefetch. Set once before helpers
    /// start (from `FIX_READDIR_PREFETCH` / `_MIN` / `_MAX`). min = 0
    /// disables. The threshold is immutable after start; the budget is
    /// replenished for each top-level evaluation.
    pub fn setReadDirPrefetch(self: *Scheduler, min: u32, budget: u32) void {
        if (!self.isStarted()) self.config.readdir_prefetch_min = min;
        self.readdir_prefetch_budget.v.store(budget, .monotonic);
    }

    /// Claim up to `want` child listings from the readDir-prefetch budget.
    /// Returns the granted count (0 when exhausted or disabled).
    pub fn readDirPrefetchTake(self: *Scheduler, want: u32) u32 {
        var cur = self.readdir_prefetch_budget.v.load(.monotonic);
        while (true) {
            if (cur == 0) return 0;
            const grant = @min(cur, want);
            cur = self.readdir_prefetch_budget.v.cmpxchgWeak(cur, cur - grant, .monotonic, .monotonic) orelse return grant;
        }
    }

    /// Try to become one of the `maxSpinners` warm spinners. Returns
    /// false when the quota is taken — the caller should park directly
    /// instead of spin-rescanning.
    pub fn tryBeginSpin(self: *Scheduler, worker_id: u8) bool {
        if (worker_id == 0 or worker_id >= 64) return false;
        if (self.controls.saturated_since_ns.load(.monotonic) != 0)
            self.controls.saturated_since_ns.store(0, .monotonic);
        const cap = maxSpinners(self.activeWorkerCount());
        const bit: u64 = @as(u64, 1) << @intCast(worker_id);
        var cur = self.spinning_mask.v.load(.monotonic);
        while (@popCount(cur) < cap) {
            if (self.spinning_mask.v.cmpxchgWeak(cur, cur | bit, .acq_rel, .monotonic)) |actual| {
                cur = actual;
            } else return true;
        }
        return false;
    }

    pub fn endSpin(self: *Scheduler, worker_id: u8) void {
        if (worker_id == 0 or worker_id >= 64) return;
        const bit: u64 = @as(u64, 1) << @intCast(worker_id);
        _ = self.spinning_mask.v.fetchAnd(~bit, .seq_cst);
    }

    /// Eligible bitmask of helpers `1..max_allowed-1` (up to bit 63).
    inline fn eligibleHelperMask(max_allowed: u8) u64 {
        if (max_allowed <= 1) return 0;
        const all: u64 = if (max_allowed >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(max_allowed)) - 1;
        return all & ~@as(u64, 1);
    }

    /// Tier-1 fast-ramp ceiling: scales quickly up to the speculative/core
    /// crew; scaling wider into Tier-2 (`base_cap..worker_count`) requires
    /// sustained saturation on demand-driven (`urgent`) work.
    inline fn tier1Cap(self: *const Scheduler) u8 {
        return @min(self.worker_count, self.config.spec_helper_cap +| 1);
    }

    /// Wake the lowest-ID parked helper in `1..max_allowed-1`. Packing wakes
    /// toward low worker IDs keeps active threads on warm cores while excess
    /// helpers stay asleep on their futex at zero CPU cost.
    inline fn nudgeParkedHelper(self: *Scheduler, max_allowed: u8) bool {
        const eligible = eligibleHelperMask(max_allowed);
        if (eligible != 0) {
            var parked = self.parked_mask.v.load(.seq_cst) & eligible;
            while (parked != 0) {
                const target: u8 = @intCast(@ctz(parked));
                const bit: u64 = @as(u64, 1) << @intCast(target);
                const prev = self.parked_mask.v.fetchAnd(~bit, .acq_rel);
                if (prev & bit != 0) {
                    self.wakeWorker(target);
                    return true;
                }
                parked = prev & eligible;
            }
        }
        const active = self.controls.active_workers.load(.monotonic);
        const limit = @min(active, max_allowed);
        if (limit > 64) {
            const overflow_n: u8 = limit - 64;
            self.wakeWorker(64 + nextStealStart(0, overflow_n));
            return true;
        }
        return false;
    }

    /// Wake up to `max_wakes` lowest-ID parked helpers in `1..max_allowed-1`.
    fn nudgeParkedHelpers(self: *Scheduler, max_allowed: u8, max_wakes: u32) u32 {
        var woken: u32 = 0;
        while (woken < max_wakes) : (woken += 1) {
            if (!self.nudgeParkedHelper(max_allowed)) break;
        }
        return woken;
    }

    /// Cold wake/elastic-scale check called ONLY on burst start (`prev < 4`)
    /// or periodically (`(prev & 63) == 0`, or `(urgent_prev & 15) == 0` for
    /// demand fan-out), keeping the fast push path free of mask/spawn traffic.
    noinline fn nudgeHelper(self: *Scheduler, allow_wide: bool, backlog: u32) void {
        const tier1 = self.tier1Cap();
        const max_allowed: u8 = if (allow_wide) self.worker_count else tier1;
        if (max_allowed <= 1) return;
        const tier1_eligible = eligibleHelperMask(tier1);

        // Warm Tier-1 spinners catch tasks in ~50 ns without futex syscalls.
        const tier1_spinning: u32 = @popCount(self.spinning_mask.v.load(.seq_cst) & tier1_eligible);
        if (tier1_spinning > 0 and backlog <= tier1_spinning) return;

        // Always prefer waking a parked Tier-1 helper (`1..spec_helper_cap`)
        // first so narrow bursts stay packed on low-ID physical cores.
        if (self.nudgeParkedHelper(tier1)) return;

        const active = self.controls.active_workers.load(.monotonic);
        if (active < tier1) {
            if (tier1_spinning != 0) return;
            const threshold: u32 = if (allow_wide or active == 1) 1 else @as(u32, active) * 2;
            if (backlog < threshold) return;
            if (active == 1) {
                self.maybeSpawnHelpers(tier1, 1, false);
            } else if (self.controls.booting_helpers.load(.acquire) == 0) {
                self.maybeSpawnFromSubmit(tier1);
            }
            return;
        }

        // Tier-2 wide wake / scaling (`tier1..worker_count`, genuine demand
        // fan-out from worker 0 only): only wake parked Tier-2 workers or
        // expand past `tier1` when worker 0's own demand queue actually holds
        // a wide wave (`>= tier1` unclaimed tasks).
        if (!allow_wide or self.worker_count <= tier1) return;
        const demand_backlog = taskQueueLen(&self.resources.urgent_queues[0]);
        if (demand_backlog < tier1) return;
        if (active > tier1) {
            const wake_n = @min(demand_backlog - tier1 + 1, @as(u32, active - tier1));
            if (self.nudgeParkedHelpers(self.worker_count, wake_n) != 0) return;
        }
        if (active >= self.worker_count) return;
        const all_eligible = eligibleHelperMask(self.worker_count);
        if ((self.spinning_mask.v.load(.seq_cst) & all_eligible) != 0) return;
        self.checkWideSaturation(demand_backlog);
    }

    noinline fn maybeSpawnFromSubmit(self: *Scheduler, max_allowed: u8) void {
        const now = monotonicNs();
        const last = self.controls.last_spawn_ns.load(.monotonic);
        if (now -| last < 250_000) return;
        self.maybeSpawnHelpers(max_allowed, 1, false);
    }

    inline fn clearWideSaturation(self: *Scheduler) void {
        if (self.controls.saturated_since_ns.load(.monotonic) != 0)
            self.controls.saturated_since_ns.store(0, .monotonic);
    }

    noinline fn checkWideSaturation(self: *Scheduler, _: u32) void {
        const demand_backlog = taskQueueLen(&self.resources.urgent_queues[0]);
        const active = self.controls.active_workers.load(.monotonic);
        if (active >= self.worker_count or demand_backlog < wide_min_backlog) return;
        const now = monotonicNs();
        const since = self.controls.saturated_since_ns.load(.monotonic);
        if (since == 0) {
            _ = self.controls.saturated_since_ns.cmpxchgStrong(0, now, .monotonic, .monotonic);
            return;
        }
        if (now -| since < wide_saturation_ns) return;
        self.controls.saturated_since_ns.store(now, .monotonic);
        self.maybeExpandWide(now);
    }

    /// Called by a helper after finishing a demand-originated URGENT quantum
    /// when its continuous non-idle `urgent_busy_ns` exceeds `wide_saturation_ns`
    /// (reusing the worker's existing quantum timer — zero extra clock reads!).
    /// Expands Tier-2 by at most `wide_spawn_step` when worker 0's own demand
    /// queue still holds unclaimed work (`>= wide_min_backlog`) and zero active
    /// helpers are idle or still booting.
    pub inline fn maybeScaleWideFromBusy(self: *Scheduler) void {
        const active = self.controls.active_workers.load(.monotonic);
        if (active >= self.worker_count) return;
        if (taskQueueLen(&self.resources.urgent_queues[0]) < wide_min_backlog) return;
        self.maybeScaleWideFromBusySlow();
    }

    noinline fn maybeScaleWideFromBusySlow(self: *Scheduler) void {
        self.maybeExpandWide(monotonicNs());
    }

    fn maybeExpandWide(self: *Scheduler, now: u64) void {
        const active = self.controls.active_workers.load(.monotonic);
        if (active >= self.worker_count) return;
        const demand_backlog = taskQueueLen(&self.resources.urgent_queues[0]);
        if (demand_backlog < wide_min_backlog) return;
        const eligible = eligibleHelperMask(self.worker_count);
        if ((self.parked_mask.v.load(.monotonic) & eligible) != 0) return;
        if ((self.spinning_mask.v.load(.monotonic) & eligible) != 0) return;
        if (self.controls.booting_helpers.load(.acquire) != 0) return;
        const last_wide = self.controls.last_wide_spawn_ns.load(.monotonic);
        if (last_wide != 0 and now -| last_wide < wide_saturation_ns) return;
        const remaining_cap: u32 = @min(@as(u32, self.worker_count - active), demand_backlog);
        const want: u8 = @intCast(@min(remaining_cap, @as(u32, wide_spawn_step)));
        self.maybeSpawnHelpers(self.worker_count, want, true);
    }

    inline fn manifestRemaining(self: *const Scheduler, comptime order: std.builtin.AtomicOrder) u32 {
        if (self.config.disable_speculation or self.controls.debug_serial.load(.acquire) or self.controls.no_fanout.load(.acquire))
            return 0;
        const src = self.manifest_source orelse return 0;
        return src.remaining.load(order);
    }

    inline fn manifestTakable(self: *const Scheduler, worker_id: u8, comptime order: std.builtin.AtomicOrder) bool {
        if (worker_id == 0 or worker_id > self.config.spec_helper_cap) return false;
        return self.manifestRemaining(order) != 0;
    }

    pub fn setManifestSource(self: *Scheduler, source: ManifestSource) void {
        std.debug.assert(!self.isStarted());
        self.manifest_source = source;
    }

    /// Wake or ramp Tier-1 helpers after the chunk-cache import manifest is
    /// populated. Caller must have published `manifest_source.remaining` with
    /// `.seq_cst` beforehand so parked helpers cannot miss the notification.
    pub fn notifyManifestAvailable(self: *Scheduler, count: u32) void {
        if (count == 0 or self.worker_count <= 1) return;
        if (self.config.disable_speculation or self.controls.debug_serial.load(.acquire) or self.controls.no_fanout.load(.acquire)) return;
        if (!self.ensureStartedForSubmit()) return;
        const tier1 = self.tier1Cap();
        if (tier1 <= 1) return;
        const wake_n = @min(count, @as(u32, tier1 - 1));
        _ = self.nudgeParkedHelpers(tier1, wake_n);
        const active = self.controls.active_workers.load(.monotonic);
        if (active < tier1) {
            const want: u8 = @intCast(@min(@as(u32, tier1 - active), @min(count, @as(u32, 2))));
            self.maybeSpawnHelpers(tier1, want, false);
        }
    }

    /// Tier-1 helper-cascade ramp: while `active < tier1Cap`, a helper that
    /// just stole a task checks whether unclaimed backlog still remains with
    /// zero idle eligible helpers and binary-doubles up to `tier1Cap` off
    /// worker 0's critical path. Once `active >= tier1Cap`, steady-state
    /// steals pay a single L1 read and exit immediately.
    inline fn maybeCascadeAfterSteal(self: *Scheduler, stealer_id: u8, allow_wide: bool) void {
        if (stealer_id == 0) return;
        const tier1 = self.tier1Cap();
        const active = self.controls.active_workers.load(.monotonic);
        if (active >= tier1) return;
        const remaining: u32 = if (allow_wide)
            self.urgent_pending.v.load(.monotonic)
        else
            self.pending_tasks.v.load(.monotonic) +| self.manifestRemaining(.monotonic);
        const threshold: u32 = if (allow_wide) 1 else @as(u32, active) * 2;
        if (remaining < threshold) return;
        const eligible = eligibleHelperMask(tier1);
        if ((self.parked_mask.v.load(.monotonic) & eligible) != 0) return;
        if ((self.spinning_mask.v.load(.monotonic) & eligible) != 0) return;
        const booting = self.controls.booting_helpers.load(.monotonic);
        if (remaining <= booting) return;
        const want_new: u8 = @intCast(@min(@as(u32, 2), remaining - booting));
        self.maybeSpawnHelpers(tier1, want_new, false);
    }

    /// Spawn helper `worker_id` (== the current `active_workers`). Caller holds
    /// `spawn_mu`. `active_workers` is published BEFORE the thread exists: the
    /// helper can run (steal, claim, cascade) before `std.Thread.spawn` even
    /// returns, and it must never observe — or be observed in — a count that
    /// excludes it. On spawn failure the count is rolled back; every reader
    /// that needs an exact count (GC, shutdown) holds `spawn_mu`, so none can
    /// see the transient value.
    fn spawnHelperLocked(self: *Scheduler, fn_ptr: HelperFn, ctx: *anyopaque, worker_id: u8) bool {
        std.debug.assert(self.controls.active_workers.load(.monotonic) == worker_id);
        _ = self.controls.booting_helpers.fetchAdd(1, .acq_rel);
        self.controls.active_workers.store(worker_id + 1, .release);
        const t = std.Thread.spawn(.{}, runHelperEntry, .{ fn_ptr, worker_id, self, ctx }) catch {
            self.controls.active_workers.store(worker_id, .release);
            _ = self.controls.booting_helpers.fetchSub(1, .release);
            return false;
        };
        self.resources.threads[worker_id - 1] = t;
        return true;
    }

    noinline fn maybeSpawnHelpers(self: *Scheduler, max_allowed: u8, count: u8, is_wide: bool) void {
        // A blocking lock, not `tryLock`: every `spawn_mu` holder only spawns
        // threads or flips flags and never waits on a worker, so the wait is
        // short and deadlock-free. Dropping the request on contention lost
        // ramp-up steps outright: a helper that boots while its spawner still
        // holds the lock steals, cascades, fails the `tryLock`, and nothing
        // re-requests the spawn — the remaining submits are rate-limited or
        // past the burst-nudge window, so the crew stalls below its cap with
        // work queued. Callers already gate on `active < cap`, so contention
        // happens only during ramp-up; the checks below re-validate the request
        // against whatever the previous holder did.
        self.controls.spawn_mu.lock();
        defer self.controls.spawn_mu.unlock();
        if (self.controls.shutdown_flag.load(.acquire) or !self.controls.started.load(.acquire)) return;
        if (!self.gc_barrier.isIdle()) return;
        if (is_wide) {
            if (self.controls.booting_helpers.load(.acquire) != 0) return;
            const now = monotonicNs();
            const last_wide = self.controls.last_wide_spawn_ns.load(.monotonic);
            if (last_wide != 0 and now -| last_wide < wide_saturation_ns) return;
        }
        const eligible = eligibleHelperMask(max_allowed);
        if ((self.spinning_mask.v.load(.acquire) & eligible) != 0) return;
        // A helper may have parked between our fast-path check and acquiring
        // `spawn_mu`; wake it instead of spawning another thread.
        if (self.nudgeParkedHelper(max_allowed)) return;
        const fn_ptr = self.controls.helper_fn orelse return;
        const ctx = self.controls.helper_ctx orelse return;
        var active = self.controls.active_workers.load(.monotonic);
        var spawned: u8 = 0;
        while (spawned < count and active < max_allowed and active < self.worker_count) : ({
            spawned += 1;
            active += 1;
        }) {
            if (!self.spawnHelperLocked(fn_ptr, ctx, active)) break;
        }
        if (spawned != 0) {
            const now = monotonicNs();
            self.controls.last_spawn_ns.store(now, .monotonic);
            if (is_wide) self.controls.last_wide_spawn_ns.store(now, .monotonic);
        }
    }

    /// Submit speculative work to the submitter's queue. Idle helpers steal it.
    pub fn submit(self: *Scheduler, task: Task, submitter_id: u8) bool {
        if (self.worker_count <= 1) return false;
        if (self.config.disable_speculation or self.controls.debug_serial.load(.acquire) or self.controls.no_fanout.load(.acquire)) return false;
        if (submitter_id >= self.worker_count) return false;
        if (!self.ensureStartedForSubmit()) return false;
        const spec_helpers: u32 = @min(@as(u32, self.worker_count - 1), @as(u32, self.config.spec_helper_cap));
        const cap: u32 = spec_helpers * self.config.spec_backlog_per_helper;
        if (self.pending_tasks.v.load(.monotonic) >= cap) {
            self.bump(submitter_id, "spec_rej");
            return false;
        }
        const push_ts: u64 = if (self.config.trace_flows) monotonicNs() else 0;
        const prev: u32 = switch (self.resources.spec_queues[submitter_id].push(
            .{ .task = task, .push_ts = push_ts },
            false,
            &self.spec_mask.v,
        )) {
            .full => {
                self.bump(submitter_id, "spec_rej");
                return false;
            },
            .pushed => self.pending_tasks.v.fetchAdd(1, .seq_cst),
            // Ring overwrite inside our own queue: one task dropped, one
            // added — pending count is unchanged.
            .pushed_evicted => blk: {
                self.bump(submitter_id, "evicts");
                break :blk self.pending_tasks.v.load(.seq_cst);
            },
        };
        if (prev < burst_wake_budget or (prev & 63) == 0) {
            self.nudgeHelper(false, prev + 1);
        }
        self.bump(submitter_id, "spec_ok");
        return true;
    }

    /// Submit a NOVEL-chunk speculative task (`FIX_SPEC_NOVEL`) — the
    /// first-ever creation-time speculation of its chunk. Bypasses the
    /// bulk backlog cap (total volume is bounded at one per chunk) and
    /// lands on the high-priority novel ring, which always ring-overwrites
    /// on full and is consumed newest-first by owner and stealers alike.
    pub fn submitNovel(self: *Scheduler, task: Task, submitter_id: u8) bool {
        if (self.worker_count <= 1) return false;
        if (self.config.disable_speculation or self.controls.debug_serial.load(.acquire) or self.controls.no_fanout.load(.acquire)) return false;
        if (submitter_id >= self.worker_count) return false;
        if (!self.ensureStartedForSubmit()) return false;
        const push_ts: u64 = if (self.config.trace_flows) monotonicNs() else 0;
        const prev: u32 = switch (self.resources.novel_queues[submitter_id].push(
            .{ .task = task, .push_ts = push_ts },
            true,
            &self.novel_mask.v,
        )) {
            .full => unreachable, // evicting push never reports full
            .pushed => self.pending_tasks.v.fetchAdd(1, .seq_cst),
            .pushed_evicted => blk: {
                self.bump(submitter_id, "evicts");
                break :blk self.pending_tasks.v.load(.seq_cst);
            },
        };
        if (prev < burst_wake_budget or (prev & 63) == 0) {
            self.nudgeHelper(false, prev + 1);
        }
        self.bump(submitter_id, "novel_ok");
        return true;
    }

    /// Submit a *demand-driven* task. Goes to the urgent queue —
    /// drained before any speculative backlog so fan-out work
    /// bypasses queued speculation.
    pub fn submitUrgent(self: *Scheduler, task: Task, submitter_id: u8) bool {
        if (self.worker_count <= 1) return false;
        if (self.config.disable_fanout or self.controls.debug_serial.load(.acquire) or self.controls.no_fanout.load(.acquire)) return false;
        if (!self.ensureStartedForSubmit()) return false;
        if (self.pushOwn(self.resources.urgent_queues, task, submitter_id)) {
            self.bump(submitter_id, "urgent_ok");
            return true;
        }
        self.bump(submitter_id, "urgent_rej");
        return false;
    }

    fn pushOwn(self: *Scheduler, queues: []TaskQueue, task: Task, submitter_id: u8) bool {
        // Chase-Lev `push` is owner-only — submitter must own its
        // queue. Helpers set their threadlocal worker id; external callers need
        // a separate submission path.
        if (submitter_id >= self.worker_count) return false;
        // Stamp the push time only when tracing flows — the timeline anchors
        // the steal arrow's producer end here (the creating quantum). Submits
        // always happen inside a fiber quantum, so this ts falls within the
        // submitter's open span and the arrow binds cleanly.
        const push_ts: u64 = if (self.config.trace_flows) monotonicNs() else 0;
        if (!queues[submitter_id].push(.{ .task = task, .push_ts = push_ts })) return false;
        // `urgent_pending.fetchAdd(.seq_cst)` orders `queues[id].bottom` before
        // the `urgent_mask` load so a concurrent stealer's seq_cst clear-and-
        // recheck cannot strand this item.
        const urgent_prev = self.urgent_pending.v.fetchAdd(1, .seq_cst);
        if (submitter_id < 64) {
            const bit: u64 = @as(u64, 1) << @intCast(submitter_id);
            if ((self.urgent_mask.v.load(.seq_cst) & bit) == 0)
                _ = self.urgent_mask.v.fetchOr(bit, .release);
        }
        // `pending_tasks.fetchAdd(.seq_cst)` orders publication before
        // `nudgeHelper`'s `parked_mask.load(.seq_cst)` (zero lost wakeups).
        _ = self.pending_tasks.v.fetchAdd(1, .seq_cst);
        // Only demand-originated non-sweep tasks (`submitter_id == 0`, not
        // speculative `force_attrs_sweep`) may wake or expand Tier-2 wide
        // workers past `spec_helper_cap`. Speculative helper cascades and
        // sibling sweeps keep urgent priority within Tier-1 without pulling
        // extra cores into speculative thrash.
        const allow_wide = submitter_id == 0 and task != .force_attrs_sweep;
        const wake_step: u32 = if (allow_wide) 15 else 63;
        if (urgent_prev < burst_wake_budget or (urgent_prev & wake_step) == 0) {
            self.nudgeHelper(allow_wide, urgent_prev + 1);
        }
        return true;
    }

    /// Pop a task from `worker_id`'s own queues — urgent first, then
    /// speculative. Every worker, including main, owns both queues.
    pub fn pop(self: *Scheduler, worker_id: u8) ?Task {
        return self.popLane(worker_id, null);
    }

    /// `pop`, additionally reporting which lane the task came from (for
    /// the `-Dprof-main` task census). `lane` may be null.
    pub fn popLane(self: *Scheduler, worker_id: u8, lane: ?*Lane) ?Task {
        return self.popLaneWithSpec(worker_id, true, lane);
    }

    /// `popLane`, gating speculative lanes (`.novel`/`.spec`) on `allow_spec`
    /// while leaving `.urgent` demand work always poppable.
    pub fn popLaneWithSpec(self: *Scheduler, worker_id: u8, allow_spec: bool, lane: ?*Lane) ?Task {
        if (worker_id >= self.worker_count) return null;
        const t0 = rdtscScan();
        const traced: TracedTask = blk: {
            if (self.resources.urgent_queues[worker_id].pop()) |t| {
                _ = self.urgent_pending.v.fetchSub(1, .monotonic);
                if (lane) |l| l.* = .urgent;
                break :blk t;
            }
            if (!allow_spec) {
                scanEnd("pop_own", t0, false);
                return null;
            }
            // Prefer peer urgent work and known-demanded manifest imports
            // before popping own speculative thunks.
            if (self.manifestTakable(worker_id, .monotonic)) {
                scanEnd("pop_own", t0, false);
                return null;
            }
            // Lane masks also spare the OWN-pop mutex locks: the novel
            // ring is empty for almost the entire eval (and permanently at
            // w>16, where the lane is gated off), and stealers hammering
            // an owner's ring line made even an empty-own-ring lock a
            // cache miss. Own-bit test is exact (maintained under the
            // ring's mutex) modulo a racing steal, which the pop re-checks.
            const own_bit: u64 = if (worker_id < 64) @as(u64, 1) << @intCast(worker_id) else 0;
            if (worker_id <= self.config.spec_helper_cap and
                (worker_id >= 64 or self.novel_mask.v.load(.monotonic) & own_bit != 0))
            {
                if (self.resources.novel_queues[worker_id].popNewest(&self.novel_mask.v)) |t| {
                    if (lane) |l| l.* = .novel;
                    break :blk t;
                }
            }
            if (worker_id <= self.config.spec_helper_cap and
                (worker_id >= 64 or self.spec_mask.v.load(.monotonic) & own_bit != 0))
            {
                if (self.resources.spec_queues[worker_id].popNewest(&self.spec_mask.v)) |t| {
                    if (lane) |l| l.* = .spec;
                    break :blk t;
                }
            }
            scanEnd("pop_own", t0, false);
            return null;
        };
        scanEnd("pop_own", t0, true);
        _ = self.pending_tasks.v.fetchSub(1, .monotonic);
        self.bump(worker_id, "pops");
        return traced.task;
    }

    /// Try to steal one task from any worker's queues, urgent first
    /// then speculative, excluding the caller's own (`worker_id`).
    pub fn stealForWorker(self: *Scheduler, worker_id: u8) ?Task {
        return self.stealAnyVictimOpt(worker_id, true, null, null, null);
    }

    /// Alias for `stealForWorker` — workers use this from their drain
    /// loop. Kept as a separate name so the call site reads as
    /// "steal anything I can find," not "steal for some specific id."
    pub fn stealAny(self: *Scheduler, worker_id: u8) ?Task {
        return self.stealForWorker(worker_id);
    }

    /// Like `stealForWorker`, but reports the victim worker id and the stolen
    /// task's push timestamp so a timeline-capable caller can draw the work-
    /// stealing flow arrow anchored to the producing quantum. The scheduler
    /// stays free of the probe layer (it returns data, not events).
    pub fn stealAnyVictim(self: *Scheduler, worker_id: u8, victim: *u8, push_ts: *u64) ?Task {
        return self.stealAnyVictimOpt(worker_id, true, victim, push_ts, null);
    }

    /// `stealAnyVictim`, additionally reporting the lane (task census).
    pub fn stealAnyVictimLane(self: *Scheduler, worker_id: u8, victim: *u8, push_ts: *u64, lane: ?*Lane) ?Task {
        return self.stealAnyVictimOpt(worker_id, true, victim, push_ts, lane);
    }

    /// `stealAnyVictimLane`, gating speculative/manifest steals on `allow_spec`
    /// while leaving `.urgent` demand steals always eligible.
    pub fn stealAnyVictimLaneWithSpec(self: *Scheduler, worker_id: u8, allow_spec: bool, victim: *u8, push_ts: *u64, lane: ?*Lane) ?Task {
        return self.stealAnyVictimOpt(worker_id, allow_spec, victim, push_ts, lane);
    }

    fn stealAnyVictimOpt(self: *Scheduler, worker_id: u8, allow_spec: bool, victim: ?*u8, push_ts: ?*u64, lane: ?*Lane) ?Task {
        if (self.worker_count < 2) return null;
        // Skip the peer walk for empty lanes.
        if (self.urgent_pending.v.load(.monotonic) != 0) {
            const t0 = rdtscScan();
            if (self.stealExcluding(self.resources.urgent_queues, worker_id, victim, push_ts)) |t| {
                _ = self.urgent_pending.v.fetchSub(1, .monotonic);
                scanEnd("urgent_steal", t0, true);
                if (lane) |l| l.* = .urgent;
                self.maybeCascadeAfterSteal(worker_id, true);
                return t;
            }
            scanEnd("urgent_steal", t0, false);
        }
        if (!allow_spec) return null;
        // Known-demanded import manifest entries from the chunk cache run
        // right after urgent fan-out and ahead of speculative thunks, so
        // warm-cache decodes never starve behind speculative bursts.
        if (self.manifestTakable(worker_id, .monotonic)) {
            if (self.manifest_source) |src| {
                if (src.next(src.context)) |path_id| {
                    if (lane) |l| l.* = .spec;
                    self.clearWideSaturation();
                    self.maybeCascadeAfterSteal(worker_id, false);
                    return .{ .import_prefetch = path_id };
                }
            }
        }
        // Novel lane before the bulk backlog; always newest-first. Restricted
        // to the speculative crew (`worker_id <= spec_helper_cap`) so wide
        // Tier-2 demand workers stay strictly out of speculative work.
        if (worker_id <= self.config.spec_helper_cap and
            (self.novel_mask.v.load(.monotonic) != 0 or self.worker_count > 64))
        {
            const t1 = rdtscScan();
            if (self.stealSpecExcluding(self.resources.novel_queues, &self.novel_mask.v, worker_id, true, victim, push_ts)) |t| {
                scanEnd("novel_steal", t1, true);
                if (lane) |l| l.* = .novel;
                self.clearWideSaturation();
                self.maybeCascadeAfterSteal(worker_id, false);
                return t;
            }
            scanEnd("novel_steal", t1, false);
        }
        if (worker_id <= self.config.spec_helper_cap and
            (self.spec_mask.v.load(.monotonic) != 0 or self.worker_count > 64))
        {
            const t2 = rdtscScan();
            if (self.stealSpecExcluding(self.resources.spec_queues, &self.spec_mask.v, worker_id, false, victim, push_ts)) |t| {
                scanEnd("spec_steal", t2, true);
                if (lane) |l| l.* = .spec;
                self.clearWideSaturation();
                self.maybeCascadeAfterSteal(worker_id, false);
                return t;
            }
            scanEnd("spec_steal", t2, false);
        }
        return null;
    }

    /// Lane-aware pre-park spin probe: is there any work THIS worker is
    /// allowed to take? Workers past `spec_helper_cap` ignore speculative
    /// lanes (bulk, novel, and helper cascades) and only take worker 0's
    /// demand-originated urgent work.
    pub inline fn takableWork(self: *const Scheduler, worker_id: u8) bool {
        return self.takableWorkWithSpec(worker_id, true);
    }

    pub inline fn takableWorkWithSpec(self: *const Scheduler, worker_id: u8, allow_spec: bool) bool {
        if (worker_id <= self.config.spec_helper_cap) {
            if (allow_spec)
                return self.pending_tasks.v.load(.monotonic) > 0 or self.manifestTakable(worker_id, .monotonic);
            return self.urgent_pending.v.load(.monotonic) > 0;
        }
        return taskQueueHasItems(&self.resources.urgent_queues[0]);
    }

    inline fn takableWorkSeqCst(self: *const Scheduler, worker_id: u8, allow_spec: bool) bool {
        if (worker_id <= self.config.spec_helper_cap) {
            if (allow_spec)
                return self.pending_tasks.v.load(.seq_cst) > 0 or self.manifestTakable(worker_id, .seq_cst);
            return self.urgent_pending.v.load(.seq_cst) > 0;
        }
        const q = &self.resources.urgent_queues[0];
        const t = q.top.v.load(.seq_cst);
        const b = q.bottom.v.load(.seq_cst);
        return @as(i64, @bitCast(b -% t)) > 0;
    }

    /// Spec-lane steal: newest-first when `lifo` (demand-head-adjacent
    /// bets), oldest-first otherwise. Victim-mask-guided: walks only the
    /// rings whose non-empty bit is set (one mask load instead of locking
    /// every peer's ring), rotating the start for fairness. Rings past bit 63
    /// use a full-walk tail.
    fn stealSpecExcluding(self: *Scheduler, queues: []SpecQueue, lane_mask: *std.atomic.Value(u64), exclude: u8, lifo: bool, victim: ?*u8, push_ts: ?*u64) ?Task {
        const bound = @max(self.controls.active_workers.load(.monotonic), @as(u8, 1));
        const start_idx = nextStealStart(exclude, bound);
        var m: u64 = lane_mask.load(.monotonic);
        if (exclude < 64) m &= ~(@as(u64, 1) << @intCast(exclude));
        while (m != 0) {
            // Next set bit at or past the rotated start, wrapping.
            const hi = m & (~@as(u64, 0) << @intCast(@min(start_idx, 63)));
            const idx: u8 = @intCast(@ctz(if (hi != 0) hi else m));
            m &= ~(@as(u64, 1) << @intCast(idx));
            if (queues[idx].steal(lifo, lane_mask)) |traced| {
                _ = self.pending_tasks.v.fetchSub(1, .monotonic);
                self.bump(exclude, "steals");
                if (victim) |v| v.* = idx;
                if (push_ts) |p| p.* = traced.push_ts;
                return traced.task;
            }
        }
        // Rings without a mask bit (only when worker_count > 64).
        if (self.worker_count > 64) {
            var i: u8 = 64;
            while (i < self.worker_count) : (i += 1) {
                if (i == exclude) continue;
                if (queues[i].steal(lifo, lane_mask)) |traced| {
                    _ = self.pending_tasks.v.fetchSub(1, .monotonic);
                    self.bump(exclude, "steals");
                    if (victim) |v| v.* = i;
                    if (push_ts) |p| p.* = traced.push_ts;
                    return traced.task;
                }
            }
        }
        return null;
    }

    fn stealExcluding(self: *Scheduler, queues: []TaskQueue, exclude: u8, victim: ?*u8, push_ts: ?*u64) ?Task {
        // Tier-2 wide demand workers (`exclude > spec_helper_cap`) pull only
        // from worker 0's demand queue in O(1), keeping them out of
        // speculative cascades pushed onto helper urgent queues.
        if (exclude > self.config.spec_helper_cap) {
            if (queues[0].steal()) |traced| {
                _ = self.pending_tasks.v.fetchSub(1, .monotonic);
                self.bump(exclude, "steals");
                if (victim) |v| v.* = 0;
                if (push_ts) |p| p.* = traced.push_ts;
                return traced.task;
            }
            return null;
        }
        const bound = @max(self.controls.active_workers.load(.monotonic), @as(u8, 1));
        const start_idx = nextStealStart(exclude, bound);
        var m: u64 = self.urgent_mask.v.load(.acquire);
        if (exclude < 64) m &= ~(@as(u64, 1) << @intCast(exclude));
        while (m != 0) {
            const hi = m & (~@as(u64, 0) << @intCast(@min(start_idx, 63)));
            const idx: u8 = @intCast(@ctz(if (hi != 0) hi else m));
            const bit: u64 = @as(u64, 1) << @intCast(idx);
            m &= ~bit;
            if (queues[idx].steal()) |traced| {
                _ = self.pending_tasks.v.fetchSub(1, .monotonic);
                self.bump(exclude, "steals");
                if (victim) |v| v.* = idx;
                if (push_ts) |p| p.* = traced.push_ts;
                return traced.task;
            }
            // Clear the non-empty hint only when the deque actually looks
            // empty (not a lost steal CAS), then recheck after the seq_cst
            // clear so a concurrent `pushOwn` cannot strand its item.
            if (!taskQueueHasItems(&queues[idx])) {
                _ = self.urgent_mask.v.fetchAnd(~bit, .seq_cst);
                if (taskQueueHasItems(&queues[idx]))
                    _ = self.urgent_mask.v.fetchOr(bit, .release);
            }
        }
        if (self.worker_count > 64) {
            var i: u8 = 64;
            while (i < self.worker_count) : (i += 1) {
                if (i == exclude) continue;
                if (queues[i].steal()) |traced| {
                    _ = self.pending_tasks.v.fetchSub(1, .monotonic);
                    self.bump(exclude, "steals");
                    if (victim) |v| v.* = i;
                    if (push_ts) |p| p.* = traced.push_ts;
                    return traced.task;
                }
            }
        }
        return null;
    }

    /// Park `worker_id`'s thread on its wake word until awoken or
    /// shutdown. Works for any worker, including worker 0.
    pub fn parkWorker(self: *Scheduler, worker_id: u8) void {
        self.parkWorkerWithSpec(worker_id, true);
    }

    pub fn parkWorkerWithSpec(self: *Scheduler, worker_id: u8, allow_spec: bool) void {
        if (comptime scan_census_on) scanFlush();
        self.bump(worker_id, "parks");
        const word = &self.resources.wake_words[worker_id].word;
        // Consume any pre-park wake signal before publishing `parked_mask`.
        if (word.load(.acquire) != 0) {
            word.store(0, .release);
            return;
        }
        if (self.controls.shutdown_flag.load(.acquire)) return;

        const tracked = worker_id != 0 and worker_id < 64;
        const bit: u64 = if (tracked) @as(u64, 1) << @intCast(worker_id) else 0;
        if (tracked) {
            if (self.controls.saturated_since_ns.load(.monotonic) != 0)
                self.controls.saturated_since_ns.store(0, .monotonic);
            // Publish parked status with seq_cst, then re-verify wake_word,
            // shutdown, GC, ready fibers, and takable tasks. Paired with the
            // submitter's seq_cst counter bump before `parked_mask.load(.seq_cst)`,
            // this guarantees zero lost wakeups.
            _ = self.parked_mask.v.fetchOr(bit, .seq_cst);
            if (word.load(.acquire) != 0 or
                self.controls.shutdown_flag.load(.acquire) or
                self.gc_barrier.requested() or
                self.ready_pending.v.load(.seq_cst) != 0 or
                (!self.backgroundSuppressed() and !self.noFanout() and self.takableWorkSeqCst(worker_id, allow_spec)))
            {
                _ = self.parked_mask.v.fetchAnd(~bit, .acq_rel);
                if (word.load(.acquire) != 0) word.store(0, .release);
                return;
            }
        }

        sync.Futex.wait(word, 0);
        if (tracked) _ = self.parked_mask.v.fetchAnd(~bit, .acq_rel);
        // Drain any wake signal that arrived.
        word.store(0, .release);
    }

    pub fn isShutdown(self: *const Scheduler) bool {
        return self.controls.shutdown_flag.load(.acquire);
    }

    /// Wake the given worker's wake_word and futex_wake it. Public so
    /// remote thunk-resolvers (in worker.zig's wake_fn) can nudge a
    /// worker whose suspended fiber just became resumable.
    pub fn wakeWorkerPublic(self: *Scheduler, worker_id: u8) void {
        self.wakeWorker(worker_id);
    }

    // --- GC stop-the-world barrier ---

    /// Fast check: has a collection been requested? Called at safepoints.
    pub inline fn gcStopRequested(self: *const Scheduler) bool {
        return self.gc_barrier.requested();
    }

    /// Try to become the sole collector for this cycle. Returns true to
    /// exactly one worker (the CAS winner); losers should `gcSafepointPark`.
    /// Serialized against `maybeSpawnHelper` via `spawn_mu` so `active_workers`
    /// stays frozen for the entire stop-the-world cycle.
    pub fn gcTryBeginCollection(self: *Scheduler) bool {
        self.controls.spawn_mu.lock();
        defer self.controls.spawn_mu.unlock();
        return self.gc_barrier.tryBegin();
    }

    /// Collector (worker `collector_id`): wake every live worker so parked ones
    /// loop to a safepoint, then spin until every *peer* has set its parked
    /// flag. On return the caller is the only running mutator — safe to mark
    /// and sweep.
    pub fn gcWaitAllParked(self: *Scheduler, collector_id: u8) void {
        // Helpers not yet spawned hold no roots and never park: a collection
        // with only worker 0 live waits for no one.
        const active = self.activeWorkerCount();
        if (active <= 1) return;
        var id: u8 = 0;
        while (id < active) : (id += 1) {
            if (id != collector_id) self.wakeWorker(id);
        }
        self.gc_barrier.waitAllParkedCount(collector_id, active);
    }

    /// Collector: release the peers, then wait until every peer has observed
    /// the release and cleared its parked flag. The second wait is what makes
    /// this robust across back-to-back collections — no peer can still be
    /// parked (or about to re-park with a stale flag) when the next
    /// collection begins.
    pub fn gcEndCollection(self: *Scheduler, collector_id: u8) void {
        self.clearSpecProbesQuiescent();
        self.gc_barrier.endCount(collector_id, self.activeWorkerCount());
    }

    /// Engine installs the parallel-mark hook (see `GcMarkHook`) once, at
    /// startup, so parked peers can help drain the mark.
    pub fn gcSetMarkHook(self: *Scheduler, hook: GcMarkHook) void {
        self.gc_barrier.setMarkHook(hook);
    }

    /// Collector: the roots are seeded — release the parked peers to help
    /// mark. Paired with `gcCloseMark` after the mark terminates.
    pub fn gcOpenMark(self: *Scheduler) void {
        self.gc_barrier.openMark();
    }

    /// Collector: the mark has terminated (every marker entered and returned).
    /// Close the phase so the next collection starts from a clean gate — must
    /// happen before `gcEndCollection` releases the peers.
    pub fn gcCloseMark(self: *Scheduler) void {
        self.gc_barrier.closeMark();
    }

    /// Peer (worker `worker_id`): park in the barrier until the collector
    /// finishes this cycle. Must be called only at a safepoint (native_depth
    /// 0, no un-rooted in-flight allocation) — the collector scans this
    /// worker's fibers for roots. Once the collector opens the mark, this peer
    /// helps drain the graph (marker slot == `worker_id`) instead of spinning
    /// idle; the mark stays open until termination so no peer can miss it (a
    /// missed marker would hang the work-stealing terminator).
    pub fn gcSafepointPark(self: *Scheduler, worker_id: u8) void {
        self.gc_barrier.park(worker_id);
    }

    fn wakeWorker(self: *Scheduler, worker_id: u8) void {
        const word = &self.resources.wake_words[worker_id].word;
        // Already signalled → a prior waker's futex_wake is still in
        // flight for this word; skip the redundant syscall. (If the
        // sleeper consumed the old signal it also cleared the word, so
        // this swap would see 0 and we fall through to the wake.)
        if (word.swap(1, .release) == 1) return;
        sync.Futex.wake(word, 1);
    }

    comptime {
        // Prove the isolation the `Isolated` wrappers intend:
        // each globally write-hot atomic sits alone in its 128B block —
        // no pair shares one, and no other (read-mostly or cold) field
        // lands inside one. Layout is otherwise the compiler's business,
        // so this is what keeps a future field-shuffle honest.
        @setEvalBranchQuota(12000);
        const hot = .{ "next_fiber_id", "pending_tasks", "spinning_mask", "ready_pending", "urgent_pending", "parked_mask", "ready_mask", "urgent_mask", "novel_mask", "spec_mask" };
        const blk = std.atomic.cache_line;
        const scheduler_info = @typeInfo(Scheduler).@"struct";
        for (scheduler_info.field_names, scheduler_info.field_types) |field_name, field_type| {
            if (@sizeOf(field_type) == 0) continue;
            const lo = @offsetOf(Scheduler, field_name) / blk;
            const hi = (@offsetOf(Scheduler, field_name) + @sizeOf(field_type) - 1) / blk;
            for (hot) |h| {
                if (std.mem.eql(u8, field_name, h)) continue;
                const h_blk = @offsetOf(Scheduler, h) / blk;
                std.debug.assert(lo > h_blk or hi < h_blk);
            }
        }
    }
};

test "scheduler push/pop/steal work for a single worker" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();
    try std.testing.expectEqual(@as(u8, 2), sched.worker_count);

    const t1: TracedTask = .{ .task = .{ .force_thunk = 7 } };
    const t2: TracedTask = .{ .task = .{ .force_thunk = 13 } };
    // Push directly to worker 1's urgent queue. Direct pushes bypass
    // `pushOwn`, so mirror its lane-summary bookkeeping by hand.
    try std.testing.expect(sched.resources.urgent_queues[1].push(t1));
    try std.testing.expect(sched.resources.urgent_queues[1].push(t2));
    sched.urgent_pending.v.store(2, .release);

    // LIFO from owner.
    const popped = sched.pop(1).?;
    try std.testing.expectEqual(@as(types.ObjectId, 13), popped.force_thunk);

    // Steal sees the older one.
    const stolen = sched.resources.urgent_queues[1].steal().?;
    try std.testing.expectEqual(@as(types.ObjectId, 7), stolen.task.force_thunk);

    try std.testing.expectEqual(@as(?Task, null), sched.pop(1));
}

test "scheduler.submit round-robins across workers" {
    var sched = try Scheduler.init(std.testing.allocator, 4);
    defer sched.deinit();
    try std.testing.expectEqual(@as(u8, 4), sched.worker_count);

    var i: types.ObjectId = 0;
    while (i < 6) : (i += 1) {
        try std.testing.expect(sched.submit(.{ .force_thunk = i }, 0));
    }

    // submit pushes to spec_queues.
    var total: u32 = 0;
    for (sched.resources.spec_queues) |*q| {
        var count: u32 = 0;
        while (q.steal(false, &sched.spec_mask.v)) |_| count += 1;
        total += count;
    }
    try std.testing.expectEqual(@as(u32, 6), total);
}

test "submitUrgent bypasses the speculation backlog cap" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();
    try std.testing.expectEqual(@as(u8, 2), sched.worker_count);

    // Fill the speculation cap via `submit` and confirm the next
    // speculative task is rejected.
    var i: types.ObjectId = 0;
    while (i < sched.config.spec_backlog_per_helper) : (i += 1) try std.testing.expect(sched.submit(.{ .force_thunk = i }, 0));
    try std.testing.expect(!sched.submit(.{ .force_thunk = 999 }, 0));

    // `submitUrgent` should still go through — it lives on a separate
    // queue with its own capacity (`urgent_queue_capacity`).
    try std.testing.expect(sched.submitUrgent(.{ .force_thunk = 100 }, 0));
    try std.testing.expect(sched.submitUrgent(.{ .force_thunk = 101 }, 0));

    var drained: u32 = 0;
    for (sched.resources.urgent_queues) |*q| while (q.steal()) |_| {
        drained += 1;
    };
    for (sched.resources.spec_queues) |*q| while (q.steal(false, &sched.spec_mask.v)) |_| {
        drained += 1;
    };
    // Backlog-cap speculative tasks plus two urgent tasks.
    try std.testing.expectEqual(sched.config.spec_backlog_per_helper + 2, drained);
}

test "spec ring: LIFO owner pop and FIFO steal" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    try std.testing.expect(sched.submit(.{ .force_thunk = 1 }, 0));
    try std.testing.expect(sched.submit(.{ .force_thunk = 2 }, 0));
    try std.testing.expect(sched.submit(.{ .force_thunk = 3 }, 0));

    // Owner pops newest.
    try std.testing.expectEqual(@as(types.ObjectId, 3), sched.pop(0).?.force_thunk);
    // Default steal takes oldest.
    try std.testing.expectEqual(@as(types.ObjectId, 1), sched.resources.spec_queues[0].steal(false, &sched.spec_mask.v).?.task.force_thunk);
    // LIFO steal takes newest.
    try std.testing.expectEqual(@as(types.ObjectId, 2), sched.resources.spec_queues[0].steal(true, &sched.spec_mask.v).?.task.force_thunk);
    try std.testing.expectEqual(@as(?TracedTask, null), sched.resources.spec_queues[0].steal(false, &sched.spec_mask.v));
}

test "spec ring: push evict wraps correctly at ring capacity" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    // Drive the RING (not the cap) to full and overwrite: push directly.
    var q = &sched.resources.spec_queues[0];
    var i: types.ObjectId = 0;
    while (i < spec_queue_capacity) : (i += 1)
        try std.testing.expectEqual(SpecQueue.PushResult.pushed, q.push(.{ .task = .{ .force_thunk = i } }, true, &sched.spec_mask.v));
    // Full: non-evicting push rejects, evicting push overwrites the oldest.
    try std.testing.expectEqual(SpecQueue.PushResult.full, q.push(.{ .task = .{ .force_thunk = 7777 } }, false, &sched.spec_mask.v));
    try std.testing.expectEqual(SpecQueue.PushResult.pushed_evicted, q.push(.{ .task = .{ .force_thunk = 8888 } }, true, &sched.spec_mask.v));
    try std.testing.expectEqual(@as(types.ObjectId, 1), q.steal(false, &sched.spec_mask.v).?.task.force_thunk);
    try std.testing.expectEqual(@as(types.ObjectId, 8888), q.steal(true, &sched.spec_mask.v).?.task.force_thunk);
}

test "stealForWorker: each worker excludes its own queue" {
    var sched = try Scheduler.init(std.testing.allocator, 3);
    defer sched.deinit();
    try std.testing.expectEqual(@as(u8, 3), sched.worker_count);

    // Put one task in each of worker 1 and worker 2's urgent queues.
    // (Direct pushes — mirror `pushOwn`'s lane-summary bookkeeping.)
    try std.testing.expect(sched.resources.urgent_queues[1].push(.{ .task = .{ .force_thunk = 100 } }));
    try std.testing.expect(sched.resources.urgent_queues[2].push(.{ .task = .{ .force_thunk = 200 } }));
    sched.pending_tasks.v.store(2, .release);
    sched.urgent_pending.v.store(2, .release);
    sched.urgent_mask.v.store((@as(u64, 1) << 1) | (@as(u64, 1) << 2), .release);

    // Worker 1 must not steal from its own queue.
    const stolen_by_w1 = sched.stealForWorker(1).?;
    try std.testing.expectEqual(@as(types.ObjectId, 200), stolen_by_w1.force_thunk);

    // Worker 2 must not steal from its own queue.
    const stolen_by_w2 = sched.stealForWorker(2).?;
    try std.testing.expectEqual(@as(types.ObjectId, 100), stolen_by_w2.force_thunk);

    // No more tasks anywhere.
    try std.testing.expectEqual(@as(?Task, null), sched.stealForWorker(0));

    // Worker 0 (main) likewise excludes its own queue but can take
    // from any other.
    try std.testing.expect(sched.resources.urgent_queues[1].push(.{ .task = .{ .force_thunk = 7 } }));
    sched.pending_tasks.v.store(1, .release);
    sched.urgent_pending.v.store(1, .release);
    sched.urgent_mask.v.store(@as(u64, 1) << 1, .release);
    const stolen_by_main = sched.stealForWorker(0).?;
    try std.testing.expectEqual(@as(types.ObjectId, 7), stolen_by_main.force_thunk);
}

test "scheduler helpers run their loop and shut down cleanly" {
    var sched = try Scheduler.init(std.testing.allocator, 3);
    defer sched.deinit();

    const Ctx = struct {
        // Indexed by worker_id; entry 0 unused since main doesn't run
        // this loop in the test (no caller is driving worker 0).
        observed: [3]std.atomic.Value(u32) = [_]std.atomic.Value(u32){ .init(0), .init(0), .init(0) },
    };
    var ctx: Ctx = .{};

    const Worker = struct {
        fn run(worker_id: u8, s: *Scheduler, c: *Ctx) void {
            while (!s.isShutdown()) {
                const task = s.pop(worker_id) orelse s.stealAny(worker_id) orelse {
                    s.parkWorker(worker_id);
                    continue;
                };
                _ = c.observed[worker_id].fetchAdd(switch (task) {
                    .force_thunk => |id| @as(u32, @intCast(id)),
                    .force_list_range, .force_attrs_sweep, .force_attrs_range, .import_prefetch, .readdir_prefetch => 0,
                }, .acq_rel);
            }
        }
    };

    try sched.start(Worker.run, &ctx);

    try std.testing.expect(sched.submit(.{ .force_thunk = 5 }, 0));
    try std.testing.expect(sched.submit(.{ .force_thunk = 7 }, 0));

    // Spin until the total is observed. Futex wake latency can easily
    // dominate a tight spin loop, so we yield to the OS on every probe.
    var spins: u32 = 0;
    while (true) : (spins += 1) {
        const total = ctx.observed[1].load(.acquire) + ctx.observed[2].load(.acquire);
        if (total == 12) break;
        if (spins > 100_000) return error.HelpersDidNotProcess;
        std.Thread.yield() catch {};
    }

    // shutdown via deinit join
}

test "ReadyNode.queued CAS guard makes a second enqueue a no-op" {
    // Regression coverage for the double-resume race: multiple racing
    // wakers (or a waker racing a runner-tail path) may call
    // `enqueueReady` for the same node. Only the first should land the
    // node on the queue; the rest must be dropped so the same fiber is
    // never resumable from two places at once.
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    var node: ReadyNode = .{};
    sched.enqueueReady(1, &node);
    try std.testing.expectEqual(@as(u8, 1), node.queued.load(.monotonic));

    // A second enqueue for the still-queued node must not push it again
    // (which would corrupt the singly-linked `next` pointer and/or hand
    // the same node to two poppers).
    sched.enqueueReady(1, &node);

    const first = sched.popReady(1);
    try std.testing.expectEqual(@as(?*ReadyNode, &node), first);
    // Queue is empty — proof there was only ever one entry.
    try std.testing.expectEqual(@as(?*ReadyNode, null), sched.popReady(1));
}

test "popReady resets queued so the node can be re-enqueued later" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    var node: ReadyNode = .{};
    sched.enqueueReady(1, &node);
    _ = sched.popReady(1);
    try std.testing.expectEqual(@as(u8, 0), node.queued.load(.monotonic));

    // Now that it's off-queue, a fresh enqueue must succeed again.
    sched.enqueueReady(1, &node);
    try std.testing.expectEqual(@as(u8, 1), node.queued.load(.monotonic));
    try std.testing.expectEqual(@as(?*ReadyNode, &node), sched.popReady(1));
}

test "ready queue is FIFO" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    var a: ReadyNode = .{};
    var b: ReadyNode = .{};
    var c: ReadyNode = .{};
    sched.enqueueReady(1, &a);
    sched.enqueueReady(1, &b);
    sched.enqueueReady(1, &c);

    try std.testing.expectEqual(@as(?*ReadyNode, &a), sched.popReady(1));
    try std.testing.expectEqual(@as(?*ReadyNode, &b), sched.popReady(1));
    try std.testing.expectEqual(@as(?*ReadyNode, &c), sched.popReady(1));
    try std.testing.expectEqual(@as(?*ReadyNode, null), sched.popReady(1));
}

test "stealReady finds a ready fiber on another worker's queue" {
    var sched = try Scheduler.init(std.testing.allocator, 3);
    defer sched.deinit();

    var node: ReadyNode = .{};
    sched.enqueueReady(2, &node);

    // Worker 1 has no ready work of its own but can steal worker 2's.
    try std.testing.expectEqual(@as(?*ReadyNode, null), sched.popReady(1));
    const stolen = sched.stealReady(1);
    try std.testing.expectEqual(@as(?*ReadyNode, &node), stolen);

    // Gone now — nothing left to steal.
    try std.testing.expectEqual(@as(?*ReadyNode, null), sched.stealReady(1));
}

test "stealReady never returns the caller's own queue" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    var node: ReadyNode = .{};
    sched.enqueueReady(0, &node);

    // Only worker 0 has ready work, and worker 0 is asking — must not
    // steal from itself.
    try std.testing.expectEqual(@as(?*ReadyNode, null), sched.stealReady(0));

    // A worker that isn't 0 can still steal it.
    try std.testing.expectEqual(@as(?*ReadyNode, &node), sched.stealReady(1));
}

test "pop drains urgent tasks before speculative ones" {
    // Documented priority: "Pop a task from `worker_id`'s own queues —
    // urgent first, then speculative." Fan-out (demand-driven) work must
    // not sit behind a queued speculation backlog.
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    try std.testing.expect(sched.submit(.{ .force_thunk = 1 }, 1));
    try std.testing.expect(sched.submitUrgent(.{ .force_thunk = 2 }, 1));

    const first = sched.pop(1).?;
    try std.testing.expectEqual(@as(types.ObjectId, 2), first.force_thunk);
    const second = sched.pop(1).?;
    try std.testing.expectEqual(@as(types.ObjectId, 1), second.force_thunk);
    try std.testing.expectEqual(@as(?Task, null), sched.pop(1));
}

test "parkWorker returns immediately when already woken" {
    // Single-threaded regression for the lost-wakeup guard: if a wake
    // arrives (word set to 1) before the worker parks, `parkWorker` must
    // observe it and return without blocking on the futex syscall.
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    sched.wakeWorkerPublic(1);
    try std.testing.expectEqual(@as(u32, 1), sched.resources.wake_words[1].word.load(.monotonic));

    // Must return promptly (no real wait to service) and drain the word.
    sched.parkWorker(1);
    try std.testing.expectEqual(@as(u32, 0), sched.resources.wake_words[1].word.load(.monotonic));
}

test "parkWorker returns immediately once shutdown is flagged" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    sched.controls.shutdown_flag.store(true, .release);
    // No wake pending and shutdown is set — parkWorker must not block
    // waiting for a wake that will never come.
    sched.parkWorker(1);
}

test "the scan census follows the build flag on every supported arch" {
    if (!build_options.prof_main) return error.SkipZigTest;
    if (!timebase.supported) return error.SkipZigTest;
    try std.testing.expect(scan_census_on);
    try std.testing.expect(rdtscScan() != 0);
}

test "shutdown sets noFanout alongside backgroundSuppressed" {
    var sched = try Scheduler.init(std.testing.allocator, 2);
    defer sched.deinit();

    var dummy: u8 = 0;
    const Noop = struct {
        fn run(_: u8, s: *Scheduler, _: *u8) void {
            s.awaitHelpersQuiescent();
        }
    };
    try sched.start(Noop.run, &dummy);
    try std.testing.expect(!sched.backgroundSuppressed());
    try std.testing.expect(!sched.noFanout());

    sched.shutdown();
    try std.testing.expect(sched.backgroundSuppressed());
    try std.testing.expect(sched.noFanout());
}

test "awaitHelpersQuiescent waits on stopped helpers and external jobs via futex" {
    var sched = try Scheduler.init(std.testing.allocator, 3);
    defer sched.deinit();

    sched.externalJobBegin();
    const Ctx = struct {
        sched: *Scheduler,
        done: std.atomic.Value(u32) = .init(0),
    };
    var ctx: Ctx = .{ .sched = &sched };
    const Helper = struct {
        fn run(c: *Ctx) void {
            c.sched.awaitHelpersQuiescent();
            _ = c.done.fetchAdd(1, .acq_rel);
        }
    };
    const t1 = try std.Thread.spawn(.{}, Helper.run, .{&ctx});
    const t2 = try std.Thread.spawn(.{}, Helper.run, .{&ctx});

    while (sched.controls.stopped_helpers.load(.acquire) < 2) std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(u32, 0), ctx.done.load(.acquire));

    sched.externalJobEnd();
    t1.join();
    t2.join();
    try std.testing.expectEqual(@as(u32, 2), ctx.done.load(.acquire));
}
