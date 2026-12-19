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
    /// Address of the `Future` this waiter is parked on (0 when idle).
    parked_on: usize = 0,
    /// Debug/safe-build ownership bit: one waiter node may be enrolled on at
    /// most one Future at a time.
    enrolled: if (protocol_checks) std.atomic.Value(u8) else void = if (protocol_checks) .init(0) else {},
};

pub const ClaimResult = enum { already_resolved, claimed, blackhole, busy, errored };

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

inline fn bucketFor(key: usize) *ParkingBucket {
    // Shift out 32-byte object alignment bits, then Fibonacci-hash into 256 buckets.
    const h: u64 = (@as(u64, key) >> 5) *% 0x9e37_79b9_7f4a_7c15;
    return &parking_buckets[@intCast(h >> parking_bucket_shift)];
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
        waiter.parked_on = key;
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
                if (w.parked_on == key) {
                    link.* = w.next;
                    w.next = to_wake;
                    w.parked_on = 0;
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
