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
