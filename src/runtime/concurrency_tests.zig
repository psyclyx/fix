//! Deterministic adversarial tests for the Future waiter protocol.
//!
//! These tests orchestrate the interesting interleavings with atomics rather
//! than sleeps. They intentionally use only Future's public protocol surface:
//! the confidence machinery must not add branches to the production hot path.

const std = @import("std");
const base = @import("base");
const future_mod = @import("future.zig");

const Future = future_mod.Future;
const Waiter = future_mod.Waiter;

fn waitFor(value: *const std.atomic.Value(u32), expected: u32) !void {
    var attempts: usize = 0;
    while (value.load(.acquire) != expected) : (attempts += 1) {
        if (attempts == 1_000_000) return error.ConcurrencyDeadlineExceeded;
        std.Thread.yield() catch {};
    }
}

const CountingWaiter = struct {
    waiter: Waiter,
    wake_count: *std.atomic.Value(u32),

    fn init(wake_count: *std.atomic.Value(u32)) CountingWaiter {
        return .{ .waiter = .{ .wake_fn = wake }, .wake_count = wake_count };
    }

    fn wake(node: *Waiter) void {
        const self: *CountingWaiter = @fieldParentPtr("waiter", node);
        _ = self.wake_count.fetchAdd(1, .acq_rel);
    }
};

test "concurrency: resolve between busy observation and waiter enrollment" {
    var future = Future.initClaimed(1);
    var wake_count: std.atomic.Value(u32) = .init(0);
    var waiter = CountingWaiter.init(&wake_count);
    var busy_seen: std.atomic.Value(u32) = .init(0);
    var may_enroll: std.atomic.Value(u32) = .init(0);
    var enrolled: std.atomic.Value(u32) = .init(2);

    const Actor = struct {
        fn run(
            f: *Future,
            w: *Waiter,
            busy: *std.atomic.Value(u32),
            proceed: *std.atomic.Value(u32),
            result: *std.atomic.Value(u32),
        ) void {
            result.store(if (f.tryClaim(2) == .busy) 2 else 3, .release);
            busy.store(1, .release);
            while (proceed.load(.acquire) == 0) std.atomic.spinLoopHint();
            result.store(if (f.enrollWaiter(w)) 1 else 0, .release);
        }
    };

    var actor = try std.Thread.spawn(.{}, Actor.run, .{ &future, &waiter.waiter, &busy_seen, &may_enroll, &enrolled });
    var actor_joined = false;
    defer if (!actor_joined) {
        may_enroll.store(1, .release);
        actor.join();
    };
    try waitFor(&busy_seen, 1);
    try std.testing.expectEqual(@as(u32, 2), enrolled.load(.acquire));

    future.publish();
    may_enroll.store(1, .release);
    actor.join();
    actor_joined = true;

    try std.testing.expectEqual(@as(u32, 0), enrolled.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), wake_count.load(.acquire));
    try std.testing.expectEqual(future_mod.ClaimResult.already_resolved, future.tryClaim(2));
}

test "concurrency: publish after enrollment wakes every waiter exactly once" {
    const waiter_count = 24;
    var future = Future.initClaimed(1);
    var wake_count: std.atomic.Value(u32) = .init(0);
    var enrolled_count: std.atomic.Value(u32) = .init(0);
    var start: std.atomic.Value(u32) = .init(0);
    var failures: std.atomic.Value(u32) = .init(0);
    var enrolled_sem = base.sync.Semaphore.init(0);
    var waiters: [waiter_count]CountingWaiter = undefined;
    var threads: [waiter_count]std.Thread = undefined;
    var spawned: usize = 0;
    var joined = false;
    defer if (!joined) {
        start.store(1, .release);
        for (threads[0..spawned]) |thread| thread.join();
    };

    const Actor = struct {
        fn run(
            f: *Future,
            w: *Waiter,
            gate: *std.atomic.Value(u32),
            enrolled: *std.atomic.Value(u32),
            failed: *std.atomic.Value(u32),
            ready: *base.sync.Semaphore,
        ) void {
            while (gate.load(.acquire) == 0) std.atomic.spinLoopHint();
            defer ready.release();
            if (f.tryClaim(2) != .busy or !f.enrollWaiter(w)) {
                _ = failed.fetchAdd(1, .acq_rel);
                return;
            }
            _ = enrolled.fetchAdd(1, .acq_rel);
        }
    };

    for (&waiters, &threads) |*waiter, *thread| {
        waiter.* = CountingWaiter.init(&wake_count);
        thread.* = try std.Thread.spawn(.{}, Actor.run, .{ &future, &waiter.waiter, &start, &enrolled_count, &failures, &enrolled_sem });
        spawned += 1;
    }
    start.store(1, .release);
    for (0..waiter_count) |_| enrolled_sem.acquire();
    try std.testing.expectEqual(@as(u32, 0), failures.load(.acquire));

    future.publish();
    for (threads) |thread| thread.join();
    joined = true;

    try std.testing.expectEqual(@as(u32, waiter_count), enrolled_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, waiter_count), wake_count.load(.acquire));
    try std.testing.expect(!future.hasWaiters());
    for (waiters) |waiter| try std.testing.expect(waiter.waiter.next == null);
}

test "concurrency: release publication makes payload visible after wake" {
    const Shared = struct {
        future: Future = Future.initClaimed(1),
        payload: u64 = 0,
    };
    const ObservingWaiter = struct {
        waiter: Waiter,
        woke: std.atomic.Value(u32) = .init(0),

        fn wake(node: *Waiter) void {
            const self: *@This() = @fieldParentPtr("waiter", node);
            self.woke.store(1, .release);
        }
    };
    const Reader = struct {
        fn run(shared: *Shared, waiter: *ObservingWaiter, enrolled: *std.atomic.Value(u32), observed: *std.atomic.Value(u64)) void {
            if (shared.future.tryClaim(2) != .busy) return;
            if (!shared.future.enrollWaiter(&waiter.waiter)) return;
            enrolled.store(1, .release);
            while (waiter.woke.load(.acquire) == 0) std.atomic.spinLoopHint();
            if (shared.future.tryClaim(2) != .already_resolved) return;
            observed.store(shared.payload, .release);
        }
    };

    var shared: Shared = .{};
    var waiter: ObservingWaiter = .{ .waiter = .{ .wake_fn = ObservingWaiter.wake } };
    var enrolled: std.atomic.Value(u32) = .init(0);
    var observed: std.atomic.Value(u64) = .init(0);
    var reader = try std.Thread.spawn(.{}, Reader.run, .{ &shared, &waiter, &enrolled, &observed });
    var reader_joined = false;
    defer if (!reader_joined) {
        shared.future.publish();
        reader.join();
    };
    try waitFor(&enrolled, 1);

    shared.payload = 0xfeed_beef_dead_cafe;
    shared.future.publish();
    reader.join();
    reader_joined = true;

    try std.testing.expectEqual(@as(u64, 0xfeed_beef_dead_cafe), observed.load(.acquire));
}

test "concurrency: bucket-colliding futures wake independently without lost wakeups" {
    // Allocate enough adjacent futures to guarantee parking-bucket collisions
    // across 256 buckets, then hammer concurrent enroll vs publish/reset.
    const count = 512;
    const allocator = std.testing.allocator;
    const futures = try allocator.alloc(Future, count);
    defer allocator.free(futures);
    for (futures) |*f| f.* = Future.initClaimed(1);

    const Waker = struct {
        waiter: Waiter,
        woken: std.atomic.Value(u32) = .init(0),
        fn wake(w: *Waiter) void {
            const self: *@This() = @fieldParentPtr("waiter", w);
            _ = self.woken.fetchAdd(1, .acq_rel);
        }
    };
    const wakers = try allocator.alloc(Waker, count);
    defer allocator.free(wakers);
    for (wakers) |*w| w.* = .{ .waiter = .{ .wake_fn = Waker.wake } };

    // Enroll a waiter on every future first (several share each bucket).
    for (futures, wakers) |*f, *w| {
        try std.testing.expect(f.enrollWaiter(&w.waiter));
    }

    // Publish even futures first: ONLY even waiters should wake.
    var i: usize = 0;
    while (i < count) : (i += 2) futures[i].publish();
    for (wakers, 0..) |*w, idx| {
        const want: u32 = if (idx % 2 == 0) 1 else 0;
        try std.testing.expectEqual(want, w.woken.load(.acquire));
    }

    // Publish odd futures next: every remaining waiter wakes exactly once.
    i = 1;
    while (i < count) : (i += 2) futures[i].publish();
    for (wakers) |*w| {
        try std.testing.expectEqual(@as(u32, 1), w.woken.load(.acquire));
        try std.testing.expect(w.waiter.next == null);
    }
}

test "concurrency: tight enroll-vs-publish race never strands a waiter" {
    const rounds = 4000;
    const WaiterBox = struct {
        waiter: Waiter,
        woken: std.atomic.Value(u32) = .init(0),
        fn wake(w: *Waiter) void {
            const self: *@This() = @fieldParentPtr("waiter", w);
            self.woken.store(1, .release);
        }
    };
    const Shared = struct {
        future: Future = Future.init(),
        round: std.atomic.Value(u32) = .init(0),
        done: std.atomic.Value(u32) = .init(0),
    };
    var shared: Shared = .{};
    const Enroller = struct {
        fn run(s: *Shared) void {
            var cur_round: u32 = 1;
            while (cur_round <= rounds) : (cur_round += 1) {
                while (s.round.load(.acquire) < cur_round) std.atomic.spinLoopHint();
                var wb: WaiterBox = .{ .waiter = .{ .wake_fn = WaiterBox.wake } };
                if (s.future.enrollWaiter(&wb.waiter)) {
                    while (wb.woken.load(.acquire) == 0) std.atomic.spinLoopHint();
                }
                s.done.store(cur_round, .release);
            }
        }
    };
    var t = try std.Thread.spawn(.{}, Enroller.run, .{&shared});
    defer t.join();
    var r: u32 = 1;
    while (r <= rounds) : (r += 1) {
        shared.future = Future.initClaimed(1);
        shared.round.store(r, .release);
        if (r & 3 == 0) std.atomic.spinLoopHint();
        shared.future.publish();
        while (shared.done.load(.acquire) < r) std.atomic.spinLoopHint();
    }
}

// Wait-cycle detection (#41). Each `Fiber` stands in for a worker fiber: a
// claimer id, an embedded waiter registered in the directory, and a wake count.
const ClaimerDirectory = future_mod.ClaimerDirectory;

const CycleFiber = struct {
    id: future_mod.ClaimerId,
    waiter: Waiter = .{ .wake_fn = wake },
    woken: std.atomic.Value(u32) = .init(0),

    fn wake(node: *Waiter) void {
        const self: *CycleFiber = @fieldParentPtr("waiter", node);
        _ = self.woken.fetchAdd(1, .acq_rel);
    }

    /// The production claim-wait sequence (`waitForBusyThunk`/`parkOnClaim`):
    /// lose the claim, enroll, then ask whether the wait closes a cycle.
    fn claimWait(self: *CycleFiber, future: *Future, dir: *const ClaimerDirectory) enum { not_enrolled, parked, cycle } {
        if (future.tryClaim(self.id) != .busy) return .not_enrolled;
        if (!future.enrollClaimWaiter(&self.waiter)) return .not_enrolled;
        return if (future.closesWaitCycle(&self.waiter, self.id, dir)) .cycle else .parked;
    }
};

fn cycleDirectory(fibers: []CycleFiber) !ClaimerDirectory {
    var dir = try ClaimerDirectory.init(std.testing.allocator);
    errdefer dir.deinit(std.testing.allocator);
    for (fibers) |*f| try dir.register(std.testing.allocator, f.id, &f.waiter);
    return dir;
}

test "concurrency: a claim wait closing a two-fiber cycle fails instead of parking" {
    // The #41 shape: A holds x and waits on y; B holds y and waits on x.
    var fibers = [_]CycleFiber{ .{ .id = 1 }, .{ .id = 2 } };
    const a = &fibers[0];
    const b = &fibers[1];
    var dir = try cycleDirectory(&fibers);
    defer dir.deinit(std.testing.allocator);
    var x = Future.initClaimed(a.id);
    var y = Future.initClaimed(b.id);

    // The first wait closes nothing: B is still running.
    try std.testing.expectEqual(.parked, a.claimWait(&y, &dir));
    // The second closes the cycle. B is unlinked rather than parked.
    try std.testing.expectEqual(.cycle, b.claimWait(&x, &dir));
    try std.testing.expectEqual(@as(usize, 0), b.waiter.parked_on.load(.acquire));
    try std.testing.expect(b.waiter.next == null);

    // B unwinds with the error, publishing its claim: A wakes. x's eventual
    // publish wakes nobody, since B was never left enrolled.
    y.publishErrored();
    try std.testing.expectEqual(@as(u32, 1), a.woken.load(.acquire));
    x.publishErrored();
    try std.testing.expectEqual(@as(u32, 0), b.woken.load(.acquire));
    try std.testing.expectEqual(future_mod.ClaimResult.errored, x.tryClaim(b.id));
}

test "concurrency: a three-fiber claim cycle is detected by the fiber closing it" {
    var fibers = [_]CycleFiber{ .{ .id = 7 }, .{ .id = 8 }, .{ .id = 9 } };
    var dir = try cycleDirectory(&fibers);
    defer dir.deinit(std.testing.allocator);
    var held = [_]Future{ Future.initClaimed(7), Future.initClaimed(8), Future.initClaimed(9) };

    try std.testing.expectEqual(.parked, fibers[0].claimWait(&held[1], &dir));
    try std.testing.expectEqual(.parked, fibers[1].claimWait(&held[2], &dir));
    try std.testing.expectEqual(.cycle, fibers[2].claimWait(&held[0], &dir));

    held[2].publishErrored();
    held[1].publishErrored();
    held[0].publishErrored();
    try std.testing.expectEqual(@as(u32, 1), fibers[0].woken.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), fibers[1].woken.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), fibers[2].woken.load(.acquire));
}

test "concurrency: wait chains that only look cyclic are never reported" {
    var fibers = [_]CycleFiber{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 } };
    const p = &fibers[0];
    const b = &fibers[1];
    const c = &fibers[2];
    var dir = try cycleDirectory(&fibers);
    defer dir.deinit(std.testing.allocator);

    // Holder still running: plain contention.
    {
        var y = Future.initClaimed(b.id);
        try std.testing.expectEqual(.parked, p.claimWait(&y, &dir));
        y.publish();
        try std.testing.expectEqual(@as(u32, 1), p.woken.load(.acquire));
    }
    // Holder parked on a non-claim wait (an I/O completion, or a realization
    // claim whose claimer word is not a fiber id) whose claimer word
    // happens to name the walker. That edge is never followed.
    {
        var y = Future.initClaimed(b.id);
        var external = Future.initClaimed(p.id);
        try std.testing.expect(external.enrollWaiter(&b.waiter));
        try std.testing.expectEqual(.parked, p.claimWait(&y, &dir));
        external.publish();
        y.publish();
        try std.testing.expectEqual(@as(u32, 2), p.woken.load(.acquire));
        try std.testing.expectEqual(@as(u32, 1), b.woken.load(.acquire));
    }
    // Holder's wait edge is stale: it parked on a claim of ours, was woken
    // by its publication, and is running again (now holding y).
    {
        var mine = Future.initClaimed(p.id);
        try std.testing.expectEqual(.parked, b.claimWait(&mine, &dir));
        mine.publish();
        try std.testing.expectEqual(@as(u32, 2), b.woken.load(.acquire));
        var y = Future.initClaimed(b.id);
        try std.testing.expectEqual(.parked, p.claimWait(&y, &dir));
        y.publish();
        try std.testing.expectEqual(@as(u32, 3), p.woken.load(.acquire));
    }
    // A chain that runs into a deadlock between two other fibers: the walk
    // is bounded and does not blame the walker.
    {
        var y = Future.initClaimed(b.id);
        var z = Future.initClaimed(c.id);
        try std.testing.expect(z.enrollClaimWaiter(&b.waiter));
        try std.testing.expect(y.enrollClaimWaiter(&c.waiter));
        try std.testing.expectEqual(.parked, p.claimWait(&y, &dir));
        z.publish();
        y.publish();
        try std.testing.expectEqual(@as(u32, 4), p.woken.load(.acquire));
    }
    // Unregistered claimer ids (non-fiber claims) end the walk.
    {
        var y = Future.initClaimed(42);
        try std.testing.expectEqual(.parked, p.claimWait(&y, &dir));
        y.publish();
        try std.testing.expectEqual(@as(u32, 5), p.woken.load(.acquire));
    }
}

test "concurrency: racing cycle closers break every cycle exactly once" {
    // Both halves of a two-fiber cycle park concurrently. Whatever the
    // interleaving, exactly one side detects it: never zero (completeness:
    // no deadlock), never two (the detector unlinks itself under the bucket
    // locks, so the other side's confirmation sees no cycle). The survivor
    // is woken by the detector's unwinding publication.
    const rounds = 2000;
    var fibers = [_]CycleFiber{ .{ .id = 1 }, .{ .id = 2 } };
    var dir = try cycleDirectory(&fibers);
    defer dir.deinit(std.testing.allocator);

    const Shared = struct {
        x: Future = Future.initClaimed(1),
        y: Future = Future.initClaimed(2),
        start: std.atomic.Value(u32) = .init(0),
        finished: std.atomic.Value(u32) = .init(0),
        cycles: std.atomic.Value(u32) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
    };
    const Side = struct {
        fn run(s: *Shared, me: *CycleFiber, held: *Future, wanted: *Future, d: *const ClaimerDirectory) void {
            var round: u32 = 1;
            while (round <= rounds) : (round += 1) {
                while (s.start.load(.acquire) < round) {
                    if (s.stop.load(.acquire)) return;
                    std.atomic.spinLoopHint();
                }
                const before = me.woken.load(.acquire);
                switch (me.claimWait(wanted, d)) {
                    .cycle => _ = s.cycles.fetchAdd(1, .acq_rel),
                    .parked => while (me.woken.load(.acquire) == before) {
                        if (s.stop.load(.acquire)) return;
                        std.atomic.spinLoopHint();
                    },
                    .not_enrolled => {},
                }
                // Unwind: the held claim is published (errored).
                held.publishErrored();
                _ = s.finished.fetchAdd(1, .acq_rel);
            }
        }
    };

    var shared: Shared = .{};
    var threads: [2]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        shared.stop.store(true, .release);
        for (threads[0..spawned]) |t| t.join();
    }
    threads[0] = try std.Thread.spawn(.{}, Side.run, .{ &shared, &fibers[0], &shared.x, &shared.y, &dir });
    spawned += 1;
    threads[1] = try std.Thread.spawn(.{}, Side.run, .{ &shared, &fibers[1], &shared.y, &shared.x, &dir });
    spawned += 1;

    var round: u32 = 1;
    while (round <= rounds) : (round += 1) {
        shared.x = Future.initClaimed(1);
        shared.y = Future.initClaimed(2);
        shared.cycles.store(0, .release);
        shared.start.store(round, .release);
        var attempts: usize = 0;
        while (shared.finished.load(.acquire) < 2 * round) : (attempts += 1) {
            if (attempts == 50_000_000) return error.ConcurrencyDeadlineExceeded;
            std.atomic.spinLoopHint();
        }
        try std.testing.expectEqual(@as(u32, 1), shared.cycles.load(.acquire));
    }
}
