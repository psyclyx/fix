//! Generic lock-free one-shot claim cell used by thunks, imports, realization
//! claims, and asynchronous I/O: an 8-byte atomic word (`Future.raw`) backed
//! by a cache-line-striped out-of-line waiter parking table.
//!
//! A `Future` is claimed once — the first fiber to CAS the word from
//! `.unresolved` to `.evaluating` (installing its `ClaimerId` in the same
//! atomic 64-bit CAS) runs the work; every other fiber enrolls a `Waiter`
//! via `enrollWaiter` and yields until the claimer publishes a terminal state
//! (`.resolved` / `.errored` / `.blackhole`) or resets it.
//!
//! Layout of `Future.raw` (64 bits, 8 bytes total — lets a 32-byte `Object`
//! carry `Future` + 24-byte `Thunk.Payload` and pack 2 objects per 64-byte
//! cache line with zero loss of inline upvalue capacity):
//!   - bits  0.. 7: immutable embedder tag (`0` standalone, `ObjectTag.thunk`
//!                  when embedded at offset 0 of a heap `Object`). Preserved
//!                  by every transition and flag operation.
//!   - bits  8..11: `FutureState` FSM field (`0..4`; `0xD` = GC-swept poison).
//!   - bits 12..17: per-thunk flags orthogonal to the FSM (`demanded`,
//!                  3-bit `target_kind`, `has_effects`, `footprint`).
//!   - bit      18: `flag_waiters` (set iff waiters may be parked in the
//!                  striped `parking_buckets` table for this `Future`).
//!   - bits 19..31: reserved (0).
//!   - bits 32..63: `ClaimerId` (`u32`, valid only while `state == .evaluating`).
//!
//! Memory model:
//!   - Because `state`, `claimer`, and `flag_waiters` live in the SAME 64-bit
//!     atomic word, uncontended `publish` is ONE `acq_rel` CAS (instead of a
//!     state CAS plus a separate `seq_cst` waiters RMW), and the store-buffer
//!     lost-wakeup gap (`FutureWaitTSO`) is structurally impossible: `enrollWaiter`
//!     acquires the bucket lock and CAS-sets `flag_waiters` on `self.raw` only
//!     while `state == .evaluating`. In `self.raw`'s single modification order,
//!     either enrollment's CAS precedes publication's CAS (so publication sees
//!     `flag_waiters == 1`, takes the bucket lock after enrollment finishes, and
//!     drains the waiter) or publication's CAS precedes enrollment's CAS (so
//!     enrollment observes the non-evaluating state and returns `false`).

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("base").sync;

pub const protocol_checks = builtin.mode == .debug or builtin.mode == .safe;

pub const tag_mask: u64 = 0xFF;
pub const state_shift: u6 = 8;
pub const state_field_mask: u64 = @as(u64, 0xF) << state_shift;

pub const flag_demanded: u64 = @as(u64, 1) << 12;
pub const flag_kind_shift: u6 = 13;
pub const flag_kind_mask: u64 = @as(u64, 0b111) << flag_kind_shift;
pub const flag_has_effects: u64 = @as(u64, 1) << 16;
/// Incremental evaluation: the outcome read a mutable input (its footprint is
/// nonzero), so observers must charge that footprint. Lets the resolved fast
/// path test this and `flag_has_effects` with one mask.
pub const flag_footprint: u64 = @as(u64, 1) << 17;
pub const flag_waiters: u64 = @as(u64, 1) << 18;

pub const claimer_shift: u6 = 32;

/// Bits preserved across FSM transitions (`publish`, `publishErrored`,
/// `reset`, `blackhole`, `tryClaim`): immutable embedder tag + thunk flags.
const preserve_mask: u64 = tag_mask | flag_demanded | flag_kind_mask | flag_has_effects | flag_footprint;

/// State-nibble value stamped by GC-debug sweep poisoning (never collides with
/// any valid `FutureState` 0..4).
pub const poisoned_state_field: u32 = 0xD;

pub inline fn stateFieldRaw(raw: u64) u32 {
    return @intCast((raw >> state_shift) & 0xF);
}

pub inline fn isPoisonedRaw(raw: u64) bool {
    return stateFieldRaw(raw) == poisoned_state_field;
}

pub const FutureState = enum(u32) {
    unresolved = 0,
    evaluating = 1,
    resolved = 2,
    blackhole = 3,
    /// The work ran and failed deterministically. The embedder owns the
    /// associated error payload.
    errored = 4,
};

/// Identity of whoever is currently claiming a thunk. Each fiber is
/// assigned a globally unique 32-bit id at allocation time (from the
/// scheduler's `next_fiber_id` counter).
pub const ClaimerId = u32;
pub const invalid_claimer: ClaimerId = std.math.maxInt(ClaimerId);

pub fn makeClaimer(fiber_id: u32) ClaimerId {
    return fiber_id;
}

/// Lightweight linked-list node used to enroll fibers on a future's
/// parking bucket. Embedders use `@fieldParentPtr("waiter", w)` inside
/// `wake_fn` to recover the parent fiber/context.
pub const Waiter = struct {
    next: ?*Waiter = null,
    wake_fn: *const fn (*Waiter) void,
    /// Address of the `Future` this waiter is parked on (0 when idle), with
    /// `parked_claim_wait` in bit 0 when the enrollment came from a claim
    /// (`enrollClaimWaiter`) and so participates in wait-cycle detection.
    /// Written only under the owning parking bucket's lock; read racily (as a
    /// hint) by `closesWaitCycle`'s lock-free pre-walk.
    parked_on: std.atomic.Value(usize) = .init(0),
    /// Debug/safe-build ownership bit: one waiter node may be enrolled on at
    /// most one Future at a time.
    enrolled: if (protocol_checks) std.atomic.Value(u8) else void = if (protocol_checks) .init(0) else {},
};

pub const ClaimResult = enum { already_resolved, claimed, blackhole, busy, errored };

/// Bit 0 of `Waiter.parked_on`: the enrollment is a claim wait (a wait-for
/// edge). Futures are at least 8-byte aligned, so the address bits are free.
pub const parked_claim_wait: usize = 1;

const parking_bucket_bits: u6 = 8;
const parking_bucket_shift: u6 = @intCast(64 - @as(u7, parking_bucket_bits));
const parking_bucket_count: usize = 1 << parking_bucket_bits;

const ParkingBucket = struct {
    mu: sync.SpinMutex = .{},
    head: ?*Waiter = null,
    _pad: [64 - @sizeOf(sync.SpinMutex) - @sizeOf(?*Waiter)]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(ParkingBucket) == 64);
    }
};

var parking_buckets: [parking_bucket_count]ParkingBucket align(64) = @splat(.{});

inline fn bucketIndex(key: usize) usize {
    // Shift out 32-byte object alignment bits, then Fibonacci-hash into 256 buckets.
    const h: u64 = (@as(u64, key) >> 5) *% 0x9e37_79b9_7f4a_7c15;
    return @intCast(h >> parking_bucket_shift);
}

inline fn bucketFor(key: usize) *ParkingBucket {
    return &parking_buckets[bucketIndex(key)];
}

/// Shared 8-byte claim+wait state machine (`extern struct` so `Thunk` and
/// `Object` pack 2-per-64B cache line in every build mode).
pub const Future = extern struct {
    raw: u64,

    comptime {
        std.debug.assert(@sizeOf(Future) == 8);
        std.debug.assert(@alignOf(Future) == 8);
    }

    pub fn init() Future {
        return initTagged(0);
    }

    pub fn initTagged(tag: u8) Future {
        return .{ .raw = @as(u64, tag) | (@as(u64, @backingInt(FutureState.unresolved)) << state_shift) };
    }

    /// Construct a Future born in `.resolved`. The embedder writes its own
    /// result slot before making the future reachable.
    pub fn initResolved() Future {
        return initResolvedTagged(0);
    }

    pub fn initResolvedTagged(tag: u8) Future {
        return .{ .raw = @as(u64, tag) | (@as(u64, @backingInt(FutureState.resolved)) << state_shift) };
    }

    /// Construct a Future born in `.evaluating` claimed by `claimer`.
    pub fn initClaimed(claimer: ClaimerId) Future {
        return initClaimedTagged(0, claimer);
    }

    pub fn initClaimedTagged(tag: u8, claimer: ClaimerId) Future {
        return .{
            .raw = @as(u64, tag) |
                (@as(u64, @backingInt(FutureState.evaluating)) << state_shift) |
                (@as(u64, claimer) << claimer_shift),
        };
    }

    pub inline fn loadRaw(self: *const Future, comptime order: std.builtin.AtomicOrder) u64 {
        return @atomicLoad(u64, &self.raw, order);
    }

    pub inline fn fetchOrFlags(self: *Future, flags: u64, comptime order: std.builtin.AtomicOrder) u64 {
        return @atomicRmw(u64, &self.raw, .Or, flags, order);
    }

    pub inline fn setFlagsSolo(self: *Future, flags: u64) void {
        @atomicStore(u64, &self.raw, self.loadRaw(.monotonic) | flags, .monotonic);
    }

    pub inline fn clearHasEffects(self: *Future) void {
        _ = @atomicRmw(u64, &self.raw, .And, ~flag_has_effects, .monotonic);
    }

    /// Stamp the GC-debug poison sentinel while preserving the immutable tag byte.
    pub inline fn poison(self: *Future) void {
        const cur = self.loadRaw(.monotonic);
        const poisoned = (cur & tag_mask) |
            (@as(u64, poisoned_state_field) << state_shift) |
            (@as(u64, 0xDEAD_F00D) << claimer_shift);
        @atomicStore(u64, &self.raw, poisoned, .monotonic);
    }

    pub inline fn isPoisoned(self: *const Future) bool {
        return isPoisonedRaw(self.loadRaw(.monotonic));
    }

    pub inline fn hasWaiters(self: *const Future) bool {
        return (self.loadRaw(.monotonic) & flag_waiters) != 0;
    }

    pub inline fn claimerId(self: *const Future) ClaimerId {
        return @truncate(self.loadRaw(.monotonic) >> claimer_shift);
    }

    /// Non-claiming peek: is this future still being evaluated by *someone*?
    pub inline fn isEvaluating(self: *const Future) bool {
        return stateFieldRaw(self.loadRaw(.acquire)) == @backingInt(FutureState.evaluating);
    }

    /// Masked read of the FSM field (tag and flags stripped).
    pub inline fn stateField(self: *const Future, comptime order: std.builtin.AtomicOrder) FutureState {
        return @fromBackingInt(@intCast(stateFieldRaw(self.loadRaw(order))));
    }

    /// Atomically transition from `expected_raw` (observed by caller) to
    /// `.evaluating` owned by `claimer`. Used by `installUpdate` / `reclaimCell`.
    pub fn tryClaimExpected(self: *Future, expected_raw: u64, claimer: ClaimerId) bool {
        const next = (expected_raw & preserve_mask) |
            (@as(u64, @backingInt(FutureState.evaluating)) << state_shift) |
            (@as(u64, claimer) << claimer_shift);
        return @cmpxchgStrong(u64, &self.raw, expected_raw, next, .acquire, .monotonic) == null;
    }

    /// Try to claim this future for evaluation by `claimer`.
    pub fn tryClaim(self: *Future, claimer: ClaimerId) ClaimResult {
        while (true) {
            const raw = self.loadRaw(.acquire);
            const s_raw = stateFieldRaw(raw);
            if (comptime protocol_checks) {
                if (s_raw == poisoned_state_field)
                    @panic("Future.tryClaim on a GC-swept object — stale reference held across a collection (missing root)");
            }
            const s: FutureState = @fromBackingInt(@intCast(s_raw));
            switch (s) {
                .resolved => return .already_resolved,
                .blackhole => return .blackhole,
                .errored => return .errored,
                .unresolved => {
                    const next = (raw & preserve_mask) |
                        (@as(u64, @backingInt(FutureState.evaluating)) << state_shift) |
                        (@as(u64, claimer) << claimer_shift);
                    if (@cmpxchgWeak(u64, &self.raw, raw, next, .acquire, .monotonic) == null)
                        return .claimed;
                    continue;
                },
                .evaluating => {
                    const c: ClaimerId = @truncate(raw >> claimer_shift);
                    if (c == claimer) return .blackhole;
                    return .busy;
                },
            }
        }
    }

    /// `tryClaim` for a single-worker process (`--workers=1`): single monotonic
    /// load and store, no CAS.
    pub fn tryClaimSolo(self: *Future, claimer: ClaimerId) ClaimResult {
        const raw = self.loadRaw(.monotonic);
        const s_raw = stateFieldRaw(raw);
        if (comptime protocol_checks) {
            if (s_raw == poisoned_state_field)
                @panic("Future.tryClaimSolo on a GC-swept object — stale reference held across a collection (missing root)");
        }
        switch (@as(FutureState, @fromBackingInt(@intCast(s_raw)))) {
            .resolved => return .already_resolved,
            .blackhole => return .blackhole,
            .errored => return .errored,
            .unresolved => {
                const next = (raw & preserve_mask) |
                    (@as(u64, @backingInt(FutureState.evaluating)) << state_shift) |
                    (@as(u64, claimer) << claimer_shift);
                @atomicStore(u64, &self.raw, next, .monotonic);
                return .claimed;
            },
            .evaluating => {
                const c: ClaimerId = @truncate(raw >> claimer_shift);
                return if (c == claimer) .blackhole else .busy;
            },
        }
    }

    /// `publish` for a single-worker process: one load + one store, waking
    /// parked waiters only if `flag_waiters` is set.
    pub inline fn publishSolo(self: *Future) void {
        self.publishSoloWithFlags(0);
    }

    /// `publishSolo` while atomically ORing `extra_flags` (e.g. `flag_demanded`)
    /// into the same word.
    pub inline fn publishSoloWithFlags(self: *Future, extra_flags: u64) void {
        const cur = self.loadRaw(.monotonic);
        const next = (cur & preserve_mask) | (@as(u64, @backingInt(FutureState.resolved)) << state_shift) | extra_flags;
        @atomicStore(u64, &self.raw, next, .monotonic);
        if (cur & flag_waiters != 0) {
            @branchHint(.unlikely);
            self.wakeBucketWaiters();
        }
    }

    /// `reset` for a single-worker process.
    pub fn resetSolo(self: *Future) void {
        const cur = self.loadRaw(.monotonic);
        const next = (cur & preserve_mask) | (@as(u64, @backingInt(FutureState.unresolved)) << state_shift);
        @atomicStore(u64, &self.raw, next, .monotonic);
        if (cur & flag_waiters != 0) {
            @branchHint(.unlikely);
            self.wakeBucketWaiters();
        }
    }

    /// Enroll a fiber waiter on this future. Returns true if enrolled (caller
    /// should yield), or false if the future left `.evaluating` before the
    /// waiter bit could be observed/set.
    pub fn enrollWaiter(self: *Future, waiter: *Waiter) bool {
        return self.enrollTagged(waiter, 0);
    }

    /// `enrollWaiter` for a fiber that lost a claim race (`tryClaim` returned
    /// `.busy`) and holds its own claims while it waits. Such enrollments are
    /// wait-for edges: the caller must follow a successful enrollment with
    /// `closesWaitCycle` before yielding. Non-claim waits (I/O completions,
    /// realization claims) use `enrollWaiter` and are never traversed.
    pub fn enrollClaimWaiter(self: *Future, waiter: *Waiter) bool {
        return self.enrollTagged(waiter, parked_claim_wait);
    }

    /// After a successful `enrollClaimWaiter`: does this wait close a cycle
    /// back to one of `me`'s own claims? On true the waiter was unlinked and
    /// the caller fails as for `.blackhole` instead of yielding. See
    /// "Wait-cycle detection" below.
    pub fn closesWaitCycle(self: *Future, waiter: *Waiter, me: ClaimerId, directory: *const ClaimerDirectory) bool {
        return closesWaitCycleImpl(self, waiter, me, directory);
    }

    fn enrollTagged(self: *Future, waiter: *Waiter, tag: usize) bool {
        const key = @intFromPtr(self);
        const bucket = bucketFor(key);
        bucket.mu.lock();

        // Under the bucket lock, atomically check `state == .evaluating` and
        // ensure `flag_waiters` is set on `self.raw`.
        var raw = self.loadRaw(.acquire);
        while (true) {
            if (stateFieldRaw(raw) != @backingInt(FutureState.evaluating)) {
                bucket.mu.unlock();
                return false;
            }
            if (raw & flag_waiters != 0) break;
            raw = @cmpxchgWeak(u64, &self.raw, raw, raw | flag_waiters, .acq_rel, .acquire) orelse break;
        }

        if (comptime protocol_checks) {
            if (waiter.enrolled.swap(1, .acq_rel) != 0)
                @panic("Future waiter enrolled more than once");
        }
        // seq_cst: the enrollment half of the Dekker pair that makes wait-cycle
        // detection complete (see `closesWaitCycle`). Off the uncontended path.
        waiter.parked_on.store(key | tag, .seq_cst);
        waiter.next = bucket.head;
        bucket.head = waiter;
        bucket.mu.unlock();
        return true;
    }

    /// Single-CAS state transition + wake. Uncontended path performs exactly
    /// ONE atomic RMW (`acq_rel` CAS) and touches zero bucket locks.
    inline fn transitionAndWakeWithFlags(self: *Future, new_state: FutureState, extra_flags: u64) void {
        var cur = self.loadRaw(.monotonic);
        while (true) {
            const next = (cur & preserve_mask) | (@as(u64, @backingInt(new_state)) << state_shift) | extra_flags;
            if (@cmpxchgWeak(u64, &self.raw, cur, next, .acq_rel, .monotonic)) |actual| {
                cur = actual;
                continue;
            }
            if (cur & flag_waiters != 0) {
                @branchHint(.unlikely);
                self.wakeBucketWaiters();
            }
            return;
        }
    }

    inline fn transitionAndWake(self: *Future, new_state: FutureState) void {
        self.transitionAndWakeWithFlags(new_state, 0);
    }

    /// Publish the embedder's already-written result and wake all enrolled
    /// fiber waiters.
    pub fn publish(self: *Future) void {
        self.transitionAndWakeWithFlags(.resolved, 0);
    }

    /// Publish the embedder's already-written result while setting
    /// `extra_flags` (e.g. `flag_demanded`) in the same atomic CAS.
    pub fn publishWithFlags(self: *Future, extra_flags: u64) void {
        self.transitionAndWakeWithFlags(.resolved, extra_flags);
    }

    /// Incremental re-arm: return a terminal (resolved/errored) future to
    /// `.unresolved`, keeping only the immutable embedder tag and target-kind
    /// bits. Quiescent callers only (no claimer, no waiters).
    pub fn rearmQuiescent(self: *Future) void {
        const raw = self.loadRaw(.monotonic);
        std.debug.assert(raw & flag_waiters == 0);
        const next = (raw & (tag_mask | flag_kind_mask)) | (@as(u64, @backingInt(FutureState.unresolved)) << state_shift);
        @atomicStore(u64, &self.raw, next, .release);
    }

    /// Drop back to `.unresolved` and wake waiters so they can retry.
    pub fn reset(self: *Future) void {
        self.transitionAndWake(.unresolved);
    }

    /// Publish a deterministic body failure and wake waiters.
    pub fn publishErrored(self: *Future) void {
        self.transitionAndWake(.errored);
    }

    /// Mark this future as a blackhole and wake waiters.
    pub fn blackhole(self: *Future) void {
        self.transitionAndWake(.blackhole);
    }

    /// Cold path: unlink every waiter parked on `self` from its striped bucket
    /// under the bucket lock, then invoke each `wake_fn` outside the lock.
    noinline fn wakeBucketWaiters(self: *Future) void {
        const key = @intFromPtr(self);
        const bucket = bucketFor(key);
        var to_wake: ?*Waiter = null;
        {
            bucket.mu.lock();
            defer bucket.mu.unlock();
            var link: *?*Waiter = &bucket.head;
            while (link.*) |w| {
                if (w.parked_on.load(.monotonic) & ~parked_claim_wait == key) {
                    link.* = w.next;
                    w.next = to_wake;
                    w.parked_on.store(0, .monotonic);
                    to_wake = w;
                } else {
                    link = &w.next;
                }
            }
        }
        var cur = to_wake;
        while (cur) |w| {
            const next = w.next;
            w.next = null;
            if (comptime protocol_checks) {
                if (w.enrolled.swap(0, .acq_rel) != 1)
                    @panic("Future drained a waiter that was not enrolled");
            }
            w.wake_fn(w);
            cur = next;
        }
    }
};

// ---------------------------------------------------------------------------
// Wait-cycle detection
//
// `tryClaim` reports `.blackhole` only when the claimer re-enters its own
// claim. A dependency cycle split across fibers — fiber A holds X and waits on
// Y while fiber B holds Y and waits on X — instead yields `.busy` to both, and
// both would park forever (issue #41). Nix reports "infinite recursion
// encountered" for the same program, so a waiter that closes such a cycle
// must fail the way a same-claimer re-entry does.
//
// The wait-for graph is implicit and costs nothing on the claim/publish path:
//   - a claim edge is the `ClaimerId` already packed into `Future.raw`;
//   - a wait edge is the tagged `Waiter.parked_on` written by
//     `enrollClaimWaiter`, under the parking bucket lock enrollment already
//     takes;
//   - `ClaimerDirectory` maps a `ClaimerId` back to its fiber's waiter. It is
//     written once per fiber allocation.
// Only a fiber that has enrolled walks the graph, so the work is confined to
// the parking slow path.
//
// `closesWaitCycle` runs in two phases.
//
// 1. Suspicion (lock-free, a hint). Follow future -> claimer -> that fiber's
//    tagged `parked_on` until reaching an unclaimed future, a running or
//    non-claim-waiting holder, or ourselves. Reads can be stale, so a hit
//    only means "confirm".
//
//    Completeness — some member of every cycle reaches phase 2. A cycle closes
//    only when its last member enrolls; claims are taken while running, and
//    a running fiber is not part of a cycle. Each enrollment does a seq_cst
//    store of `parked_on` before its pre-walk, and the pre-walk loads
//    `parked_on` seq_cst. Those accesses are totally ordered, so the member
//    whose store comes last sees every other member's store. It also sees
//    each member's claim: member F read "W busy, claimed by G" before its
//    seq_cst (release) store, so a later reader that acquires that store
//    sees G's claim or something newer. Something newer means W was published
//    and F is being woken, so there was no cycle. A member that was woken and
//    then re-parks enrolls again and walks again. Bucket-lock waits and
//    `cycle_check_mu` are bounded, so this never adds a deadlock.
//
// 2. Confirmation (exact, under locks). Take the global `cycle_check_mu`
//    (only one fiber holds more than one bucket lock at a time, so the
//    acquisitions below cannot deadlock; every other bucket-lock holder holds
//    exactly one and never blocks while holding it), then:
//      a. lock our own bucket and check our waiter is still linked. While
//         that lock is held no publish can drain it, so on success we may
//         unlink it ourselves and never yield;
//      b. for each hop from future W: read W's claimer G (racy candidate),
//         read G's tagged `parked_on` = W', lock bucket(W'), re-check that G's
//         `parked_on` is still W', then re-read W and require
//         `.evaluating` claimed by G.
//    Why that re-read is exact: G enrolled on W' under bucket(W')'s lock and
//    we now hold that lock, so we see every write G made before enrolling.
//    G cannot run again until it is drained (a publish of W', which needs the
//    lock) or until it unlinks itself in its own step (a), which also needs
//    the lock. Only fiber G ever writes claimer id G into a thunk or import
//    future (claims, born-claimed binding cells, incremental `reclaimCell`).
//    So "W evaluating by G" means G holds W now and keeps holding it while we
//    hold the lock. By coherence, a publish of W that G made before enrolling
//    would be visible to us, so the read cannot be stale.
//      c. reaching a future claimed by `me` closes the cycle. Our own claims
//         are exact because only we change them, and we are running this
//         code.
//    With all those locks held at once, every other member is frozen,
//    enrolled on the next member's claim. We hold the claim the last member
//    waits on, and the first member holds the future we wait on. That is a
//    real deadlock now, not a stale snapshot: no member can be woken except by
//    another member publishing. So the result is never a false positive. We
//    unlink our waiter before releasing (step a guarantees it is still
//    linked) and return true. The caller fails as for `.blackhole`;
//    unwinding publishes our claims, which drains the next member and lets
//    the error spread around the cycle. A member that later runs its own
//    confirmation finds us no longer parked and continues waiting, so each
//    cycle is broken exactly once.
//
// Memory safety of the racy pre-walk: only claim waits are followed, so
// every future dereferenced is a heap thunk or an import entry. Heap pages are
// never unmapped or relocated and import entries live as long as the
// evaluator. A collection cannot sweep while we walk: the walker's worker is
// not parked at a safepoint, and the stop-the-world barrier waits for it.
// Speculative fibers take part like any other: their claims are real claims,
// and a cancelled (bailed) speculation resets its claim, which drains its
// waiters before any cycle through it could be confirmed.
// ---------------------------------------------------------------------------

/// Serializes wait-cycle confirmations so at most one thread ever holds more
/// than one parking-bucket lock. Process-global because the buckets are.
var cycle_check_mu: sync.SpinMutex = .{};

/// `ClaimerId` -> the waiter embedded in that claimer's fiber. Two-level,
/// append-only, and lock-free to read. Entries are written once when a fiber
/// is allocated and never cleared: a fiber keeps its id for life. The
/// directory is reached only through the claimer word of an `.evaluating`
/// future, and fibers are destroyed only after the evaluation quiesces.
pub const ClaimerDirectory = struct {
    const page_bits = 10;
    const page_len = 1 << page_bits;
    const top_len = 1 << 13;
    /// 8M fibers — each reserves a 16 MiB stack, so this covers the whole
    /// 47-bit user address space.
    pub const capacity: u32 = page_len * top_len;
    const Page = [page_len]std.atomic.Value(?*Waiter);

    top: []std.atomic.Value(?*Page) = &.{},
    /// One past the highest registered id; bounds a walk's hop count.
    high: std.atomic.Value(u32) = .init(0),

    pub fn init(allocator: std.mem.Allocator) !ClaimerDirectory {
        const top = try allocator.alloc(std.atomic.Value(?*Page), top_len);
        for (top) |*slot| slot.* = .init(null);
        return .{ .top = top };
    }

    pub fn deinit(self: *ClaimerDirectory, allocator: std.mem.Allocator) void {
        for (self.top) |*slot| if (slot.load(.monotonic)) |page| allocator.destroy(page);
        if (self.top.len != 0) allocator.free(self.top);
        self.* = .{};
    }

    /// Publish `waiter` as the waiter of claimer `id`. Safe to call from any
    /// thread; must happen before `id` can claim anything.
    pub fn register(self: *ClaimerDirectory, allocator: std.mem.Allocator, id: ClaimerId, waiter: *Waiter) !void {
        if (id >= capacity or self.top.len == 0) return error.OutOfMemory;
        const top_slot = &self.top[id >> page_bits];
        const page = top_slot.load(.acquire) orelse blk: {
            const fresh = try allocator.create(Page);
            for (fresh) |*slot| slot.* = .init(null);
            if (top_slot.cmpxchgStrong(null, fresh, .acq_rel, .acquire)) |winner| {
                allocator.destroy(fresh);
                break :blk winner.?;
            }
            break :blk fresh;
        };
        page[id & (page_len - 1)].store(waiter, .release);
        _ = self.high.fetchMax(id + 1, .monotonic);
    }

    pub fn lookup(self: *const ClaimerDirectory, id: ClaimerId) ?*Waiter {
        if (id >= capacity or self.top.len == 0) return null;
        const page = self.top[id >> page_bits].load(.acquire) orelse return null;
        return page[id & (page_len - 1)].load(.acquire);
    }

    /// Longest simple wait chain: one hop per registered fiber, plus the hop
    /// back to the walker.
    fn hopLimit(self: *const ClaimerDirectory) u32 {
        return self.high.load(.monotonic) +| 1;
    }
};

/// Parking buckets held by a confirmation, in acquisition order. Bucket
/// collisions along a chain are expected, so each bucket is taken at most once.
const HeldBuckets = struct {
    mask: [parking_bucket_count / 64]u64 = @splat(0),

    fn lock(self: *HeldBuckets, index: usize) void {
        const bit = @as(u64, 1) << @intCast(index % 64);
        if (self.mask[index / 64] & bit != 0) return;
        self.mask[index / 64] |= bit;
        parking_buckets[index].mu.lock();
    }

    fn unlockAll(self: *HeldBuckets) void {
        for (self.mask, 0..) |word, w| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1)
                parking_buckets[w * 64 + @ctz(bits)].mu.unlock();
        }
    }
};

inline fn evaluatingBy(raw: u64) ?ClaimerId {
    if (stateFieldRaw(raw) != @backingInt(FutureState.evaluating)) return null;
    return @truncate(raw >> claimer_shift);
}

inline fn parkedFuture(parked: usize) ?*Future {
    if (parked & parked_claim_wait == 0) return null;
    return @ptrFromInt(parked & ~parked_claim_wait);
}

/// After a successful `enrollClaimWaiter(waiter)` on `self` by claimer `me`:
/// true iff that wait closes a cycle of claim waits back to a future `me`
/// holds. That would be a permanent deadlock, the cross-fiber form of
/// `.blackhole`. On true, `waiter` has been unlinked, so the caller must not
/// yield and should fail as for `.blackhole`. On false, yield as usual.
/// See the section comment above for the protocol and its race analysis.
fn closesWaitCycleImpl(self: *Future, waiter: *Waiter, me: ClaimerId, directory: *const ClaimerDirectory) bool {
    if (!suspectWaitCycle(self, me, directory)) return false;
    return confirmWaitCycle(self, waiter, me, directory);
}

fn suspectWaitCycle(start: *Future, me: ClaimerId, directory: *const ClaimerDirectory) bool {
    var future = start;
    var hops = directory.hopLimit();
    while (hops != 0) : (hops -= 1) {
        const holder = evaluatingBy(future.loadRaw(.acquire)) orelse return false;
        if (holder == me) return true;
        const waiter = directory.lookup(holder) orelse return false;
        future = parkedFuture(waiter.parked_on.load(.seq_cst)) orelse return false;
    }
    return false;
}

noinline fn confirmWaitCycle(start: *Future, own: *Waiter, me: ClaimerId, directory: *const ClaimerDirectory) bool {
    cycle_check_mu.lock();
    defer cycle_check_mu.unlock();
    var held: HeldBuckets = .{};
    defer held.unlockAll();

    const start_key = @intFromPtr(start);
    held.lock(bucketIndex(start_key));
    // (a) Still linked: no publish has drained us, and none can while held.
    if (own.parked_on.load(.monotonic) != start_key | parked_claim_wait) return false;

    var future = start;
    var hops = directory.hopLimit();
    while (hops != 0) : (hops -= 1) {
        const holder = evaluatingBy(future.loadRaw(.acquire)) orelse return false;
        if (holder == me) {
            // (c) A cycle back to our own claim: genuine deadlock.
            unlinkLocked(bucketFor(start_key), own);
            return true;
        }
        // (b) Freeze the holder: lock the bucket it is enrolled in, then
        // re-validate both of its edges.
        const waiter = directory.lookup(holder) orelse return false;
        const parked = waiter.parked_on.load(.monotonic);
        const next = parkedFuture(parked) orelse return false;
        held.lock(bucketIndex(@intFromPtr(next)));
        if (waiter.parked_on.load(.monotonic) != parked) return false;
        const confirmed = evaluatingBy(future.loadRaw(.acquire)) orelse return false;
        if (confirmed != holder) return false;
        future = next;
    }
    return false;
}

/// Remove `waiter` from `bucket` (whose lock the caller holds), undoing an
/// enrollment that will never be drained.
fn unlinkLocked(bucket: *ParkingBucket, waiter: *Waiter) void {
    var link: *?*Waiter = &bucket.head;
    while (link.*) |w| : (link = &w.next) {
        if (w == waiter) {
            link.* = w.next;
            break;
        }
    } else unreachable; // step (a) proved it linked, under this lock
    waiter.next = null;
    waiter.parked_on.store(0, .monotonic);
    if (comptime protocol_checks) {
        if (waiter.enrolled.swap(0, .acq_rel) != 1)
            @panic("Future unlinked a waiter that was not enrolled");
    }
}
