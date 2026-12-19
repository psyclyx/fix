//! Deterministic adversarial tests for ready dispatch, parking, and GC phases.

const std = @import("std");
const scheduler_mod = @import("scheduler.zig");
const gc_barrier = @import("scheduler/gc_barrier.zig");
const ChunkRegistry = @import("../../bytecode.zig").chunk.ChunkRegistry;
const force_speculate = @import("../../vm/force_speculate.zig");

const Scheduler = scheduler_mod.Scheduler;
const ReadyNode = scheduler_mod.ReadyNode;

fn waitFor(value: *const std.atomic.Value(u32), expected: u32) !void {
    var attempts: usize = 0;
    while (value.load(.acquire) != expected) : (attempts += 1) {
        if (attempts == 1_000_000) return error.ConcurrencyDeadlineExceeded;
        std.Thread.yield() catch {};
    }
}

test "concurrency: racing wakers enqueue one ready token" {
    const actor_count = 32;
    var scheduler = try Scheduler.init(std.testing.allocator, 2);
    defer scheduler.deinit();
    var node: ReadyNode = .{};
    var start: std.atomic.Value(u32) = .init(0);
    var threads: [actor_count]std.Thread = undefined;

    const Actor = struct {
        fn run(s: *Scheduler, n: *ReadyNode, gate: *std.atomic.Value(u32)) void {
            while (gate.load(.acquire) == 0) std.atomic.spinLoopHint();
            s.enqueueReady(1, n);
        }
    };

    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Actor.run, .{ &scheduler, &node, &start });
    start.store(1, .release);
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(@as(?*ReadyNode, &node), scheduler.popReady(1));
    try std.testing.expectEqual(@as(?*ReadyNode, null), scheduler.popReady(1));
    try std.testing.expectEqual(@as(u8, 0), node.queued.load(.acquire));
}

test "concurrency: concurrent ready producers and consumers lose no nodes" {
    const node_count = 256;
    const producer_count = 4;
    const consumer_count = 4;
    var scheduler = try Scheduler.init(std.testing.allocator, 2);
    defer scheduler.deinit();
    var nodes: [node_count]ReadyNode = @splat(.{});
    var seen: [node_count]std.atomic.Value(u8) = undefined;
    for (&seen) |*value| value.* = .init(0);
    var start: std.atomic.Value(u32) = .init(0);
    var producers_done: std.atomic.Value(u32) = .init(0);
    var consumed: std.atomic.Value(u32) = .init(0);
    var duplicates: std.atomic.Value(u32) = .init(0);
    var producers: [producer_count]std.Thread = undefined;
    var consumers: [consumer_count]std.Thread = undefined;

    const Actors = struct {
        fn produce(s: *Scheduler, all: *[node_count]ReadyNode, id: usize, gate: *std.atomic.Value(u32), done: *std.atomic.Value(u32)) void {
            while (gate.load(.acquire) == 0) std.atomic.spinLoopHint();
            var index = id;
            while (index < node_count) : (index += producer_count) s.enqueueReady(1, &all[index]);
            _ = done.fetchAdd(1, .acq_rel);
        }

        fn consume(
            s: *Scheduler,
            all: *[node_count]ReadyNode,
            observed: *[node_count]std.atomic.Value(u8),
            gate: *std.atomic.Value(u32),
            done: *std.atomic.Value(u32),
            count: *std.atomic.Value(u32),
            dupes: *std.atomic.Value(u32),
        ) void {
            while (gate.load(.acquire) == 0) std.atomic.spinLoopHint();
            while (true) {
                if (s.popReady(1)) |node| {
                    const offset = @intFromPtr(node) - @intFromPtr(&all[0]);
                    const index = offset / @sizeOf(ReadyNode);
                    if (index >= node_count or observed[index].swap(1, .acq_rel) != 0)
                        _ = dupes.fetchAdd(1, .acq_rel);
                    _ = count.fetchAdd(1, .acq_rel);
                } else if (done.load(.acquire) == producer_count and count.load(.acquire) == node_count) {
                    return;
                } else {
                    std.Thread.yield() catch {};
                }
            }
        }
    };

    for (&producers, 0..) |*thread, id| thread.* = try std.Thread.spawn(.{}, Actors.produce, .{ &scheduler, &nodes, id, &start, &producers_done });
    for (&consumers) |*thread| thread.* = try std.Thread.spawn(.{}, Actors.consume, .{ &scheduler, &nodes, &seen, &start, &producers_done, &consumed, &duplicates });
    start.store(1, .release);
    for (producers) |thread| thread.join();
    try waitFor(&consumed, node_count);
    for (consumers) |thread| thread.join();

    try std.testing.expectEqual(@as(u32, 0), duplicates.load(.acquire));
    for (seen) |value| try std.testing.expectEqual(@as(u8, 1), value.load(.acquire));
}

test "concurrency: wake before park is never lost across repeated handoffs" {
    const cycles = 2_000;
    var scheduler = try Scheduler.init(std.testing.allocator, 2);
    defer scheduler.deinit();
    var announced: std.atomic.Value(u32) = .init(0);
    var released: std.atomic.Value(u32) = .init(0);
    var completed: std.atomic.Value(u32) = .init(0);

    const Parker = struct {
        fn run(s: *Scheduler, ready: *std.atomic.Value(u32), go: *std.atomic.Value(u32), done: *std.atomic.Value(u32)) void {
            var cycle: u32 = 1;
            while (cycle <= cycles) : (cycle += 1) {
                ready.store(cycle, .release);
                while (go.load(.acquire) < cycle) std.atomic.spinLoopHint();
                s.parkWorker(1);
                done.store(cycle, .release);
            }
        }
    };

    var parker = try std.Thread.spawn(.{}, Parker.run, .{ &scheduler, &announced, &released, &completed });
    var cycle: u32 = 1;
    while (cycle <= cycles) : (cycle += 1) {
        try waitFor(&announced, cycle);
        scheduler.wakeWorkerPublic(1);
        released.store(cycle, .release);
        try waitFor(&completed, cycle);
    }
    parker.join();
}

test "concurrency: helper teardown waits for external completion callbacks" {
    var scheduler = try Scheduler.init(std.testing.allocator, 3);
    defer scheduler.deinit();
    var arrived: std.atomic.Value(u32) = .init(0);
    var returned: std.atomic.Value(u32) = .init(0);

    const Helper = struct {
        fn run(s: *Scheduler, at_barrier: *std.atomic.Value(u32), done: *std.atomic.Value(u32)) void {
            _ = at_barrier.fetchAdd(1, .acq_rel);
            s.awaitHelpersQuiescent();
            _ = done.fetchAdd(1, .acq_rel);
        }
    };

    scheduler.externalJobBegin();
    var helper1 = try std.Thread.spawn(.{}, Helper.run, .{ &scheduler, &arrived, &returned });
    var helper2 = try std.Thread.spawn(.{}, Helper.run, .{ &scheduler, &arrived, &returned });
    try waitFor(&arrived, 2);
    var probes: usize = 0;
    while (probes < 10_000) : (probes += 1) std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(u32, 0), returned.load(.acquire));

    scheduler.externalJobEnd();
    try waitFor(&returned, 2);
    helper1.join();
    helper2.join();
}

test "concurrency: single-worker scheduler teardown waits for external completion callbacks" {
    var scheduler = try Scheduler.init(std.testing.allocator, 1);
    var entered: std.atomic.Value(bool) = .init(false);
    var returned: std.atomic.Value(bool) = .init(false);

    const Teardown = struct {
        fn run(s: *Scheduler, started: *std.atomic.Value(bool), done: *std.atomic.Value(bool)) void {
            started.store(true, .release);
            s.deinit();
            done.store(true, .release);
        }
    };

    scheduler.externalJobBegin();
    var teardown = try std.Thread.spawn(.{}, Teardown.run, .{ &scheduler, &entered, &returned });
    while (!entered.load(.acquire)) std.atomic.spinLoopHint();
    var probes: usize = 0;
    while (probes < 10_000) : (probes += 1) std.Thread.yield() catch {};
    const returned_early = returned.load(.acquire);

    scheduler.externalJobEnd();
    teardown.join();
    try std.testing.expect(!returned_early);
    try std.testing.expect(returned.load(.acquire));
}

test "concurrency: back-to-back GC generations wait for every peer release" {
    const worker_count = 3;
    const cycles = 100;
    var barrier = try gc_barrier.Barrier.init(std.testing.allocator, worker_count);
    defer barrier.deinit(std.testing.allocator);

    const HookState = struct {
        entered: std.atomic.Value(u32) = .init(0),
        fn help(raw: *anyopaque, _: u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.entered.fetchAdd(1, .acq_rel);
        }
    };
    const Peer = struct {
        fn run(b: *gc_barrier.Barrier, worker_id: u8) void {
            b.park(worker_id);
        }
    };

    var hook: HookState = .{};
    barrier.setMarkHook(.{ .ctx = &hook, .help = HookState.help });
    var cycle: u32 = 0;
    while (cycle < cycles) : (cycle += 1) {
        hook.entered.store(0, .release);
        try std.testing.expect(barrier.tryBegin());
        var peer1 = try std.Thread.spawn(.{}, Peer.run, .{ &barrier, @as(u8, 1) });
        var peer2 = try std.Thread.spawn(.{}, Peer.run, .{ &barrier, @as(u8, 2) });
        barrier.waitAllParked(0);
        barrier.openMark();
        try waitFor(&hook.entered, worker_count - 1);
        barrier.closeMark();
        barrier.end(0);
        peer1.join();
        peer2.join();
    }
}

test "concurrency: elastic spawning scales on urgent demand and serializes with GC" {
    var sched = try Scheduler.init(std.testing.allocator, 8);
    defer sched.deinit();

    const Ctx = struct {
        queued: std.atomic.Value(bool) = .init(false),
        hold: std.atomic.Value(bool) = .init(true),
        claimed: std.atomic.Value(u32) = .init(0),
        done: std.atomic.Value(u32) = .init(0),
    };
    var ctx: Ctx = .{};

    const Worker = struct {
        fn run(worker_id: u8, s: *Scheduler, c: *Ctx) void {
            while (!s.isShutdown()) {
                if (s.gcStopRequested()) s.gcSafepointPark(worker_id);
                // Claim nothing until the whole batch is queued: the ramp
                // cascades from steals that observe backlog, and these tasks
                // never finish, so a helper that stole before the rest were
                // pushed would never cascade (and late submits past the
                // burst-nudge window deliberately do not spawn).
                if (!c.queued.load(.acquire)) {
                    std.Thread.yield() catch {};
                    continue;
                }
                if (s.pop(worker_id) orelse s.stealAny(worker_id)) |_| {
                    _ = c.claimed.fetchAdd(1, .acq_rel);
                    while (c.hold.load(.acquire) and !s.isShutdown()) {
                        if (s.gcStopRequested()) s.gcSafepointPark(worker_id);
                        std.Thread.yield() catch {};
                    }
                    _ = c.done.fetchAdd(1, .acq_rel);
                } else {
                    if (s.isShutdown()) break;
                    s.parkWorker(worker_id);
                }
            }
            s.awaitHelpersQuiescent();
        }
    };

    try sched.start(Worker.run, &ctx);
    // No helpers spawned before work arrives.
    try std.testing.expectEqual(@as(u8, 1), sched.activeWorkerCount());

    // Submit 7 blocking urgent tasks -> must ramp up helpers on demand.
    var i: u32 = 0;
    while (i < 7) : (i += 1) {
        try std.testing.expect(sched.submitUrgent(.{ .force_thunk = i }, 0));
    }
    ctx.queued.store(true, .release);
    try waitFor(&ctx.claimed, 7);
    try std.testing.expectEqual(@as(u8, 8), sched.activeWorkerCount());

    // Stop-the-world GC must park all 7 live helpers and release them cleanly.
    var cycle: usize = 0;
    while (cycle < 10) : (cycle += 1) {
        try std.testing.expect(sched.gcTryBeginCollection());
        sched.gcWaitAllParked(0);
        sched.gcEndCollection(0);
    }

    ctx.hold.store(false, .release);
    try waitFor(&ctx.done, 7);
}

test "concurrency: Tier-2 wide demand expands past spec_helper_cap in graduated steps" {
    var sched = try Scheduler.init(std.testing.allocator, 8);
    defer sched.deinit();
    sched.configure(.{ .spec_helper_cap = 2 }); // Tier-1 = 3 workers (main + helpers 1..2)

    const Ctx = struct {
        queued: std.atomic.Value(bool) = .init(false),
        hold: std.atomic.Value(bool) = .init(true),
        sustained: std.atomic.Value(bool) = .init(false),
        claimed: std.atomic.Value(u32) = .init(0),
        done: std.atomic.Value(u32) = .init(0),
    };
    var ctx: Ctx = .{};

    const Worker = struct {
        fn run(worker_id: u8, s: *Scheduler, c: *Ctx) void {
            while (!s.isShutdown()) {
                // Same batch gate as the elastic-spawning test.
                if (!c.queued.load(.acquire)) {
                    std.Thread.yield() catch {};
                    continue;
                }
                if (s.pop(worker_id) orelse s.stealAny(worker_id)) |_| {
                    _ = c.claimed.fetchAdd(1, .acq_rel);
                    // Wait until both Tier-1 helpers are busy before simulating a
                    // single transient heavy quantum, then expand on sustained load.
                    if (worker_id <= 2) {
                        while (c.claimed.load(.acquire) < 2 and !s.isShutdown()) std.Thread.yield() catch {};
                        s.maybeScaleWideFromBusy();
                    }
                    while (c.hold.load(.acquire) and !s.isShutdown()) {
                        if (c.sustained.load(.acquire)) s.maybeScaleWideFromBusy();
                        std.Thread.yield() catch {};
                    }
                    _ = c.done.fetchAdd(1, .acq_rel);
                } else {
                    if (s.isShutdown()) break;
                    s.parkWorker(worker_id);
                }
            }
            s.awaitHelpersQuiescent();
        }
    };

    try sched.start(Worker.run, &ctx);
    // Keep worker 0's backlog >= wide_min_backlog through the graduated expansion.
    const total_tasks: u32 = 10;
    var i: u32 = 0;
    while (i < total_tasks) : (i += 1) {
        try std.testing.expect(sched.submitUrgent(.{ .force_thunk = i }, 0));
    }
    // One wave expands by at most `wide_spawn_step` past Tier-1 (3 -> 7),
    // instead of dumping all remaining threads on a single transient stall.
    const expected_first_wave: u8 = 3 + scheduler_mod.wide_spawn_step;
    ctx.queued.store(true, .release);
    try waitFor(&ctx.claimed, expected_first_wave - 1);
    try std.testing.expectEqual(expected_first_wave, sched.activeWorkerCount());

    // Under sustained saturation across cooldown windows, Tier-2 still reaches
    // all 8 workers.
    ctx.sustained.store(true, .release);
    try waitFor(&ctx.claimed, 7);
    try std.testing.expectEqual(@as(u8, 8), sched.activeWorkerCount());

    ctx.hold.store(false, .release);
    try waitFor(&ctx.done, total_tasks);
}

test "concurrency: adaptive ChunkSlot transitions and spec_probes are race-free under contention" {
    var sched = try Scheduler.init(std.testing.allocator, 8);
    defer sched.deinit();
    sched.configure(.{ .spec_adaptive = true });

    const slot_count = 16;
    var slots: [slot_count]ChunkRegistry.ChunkSlot = undefined;
    for (&slots, 0..) |*slot, i| {
        const substantial = (i & 1) == 0;
        slot.* = .{
            .ptr = undefined,
            .body_is_substantial = substantial,
            .spec_band_small = !substantial,
            .strict_param = false,
        };
    }

    var start: std.atomic.Value(u32) = .init(0);
    const thread_count = 8;
    var threads: [thread_count]std.Thread = undefined;

    const Actor = struct {
        fn run(s: *Scheduler, all: *[slot_count]ChunkRegistry.ChunkSlot, tid: usize, gate: *std.atomic.Value(u32)) void {
            while (gate.load(.acquire) == 0) std.atomic.spinLoopHint();
            var iter: u32 = 0;
            while (iter < 500) : (iter += 1) {
                const slot_idx = (tid + iter) % slot_count;
                const thunk_id: u32 = @intCast(tid * 1024 + iter);
                const slot = &all[slot_idx];
                if (slot_idx < 4) {
                    // Pure cold substantial slots (trials only, never hit).
                    force_speculate.recordProbationTrialOnSlot(slot);
                } else if (slot_idx < 8) {
                    // Contended probe-table + hot/cold substantial slots.
                    s.recordSpecProbe(thunk_id, @intCast(slot_idx));
                    force_speculate.recordProbationTrialOnSlot(slot);
                    if (s.takeSpecProbe(thunk_id)) |cid| {
                        force_speculate.recordDemandHitOnSlot(&all[cid]);
                    }
                } else if (slot_idx < 12) {
                    // Small heavy slots promoting and racing hits vs trials.
                    force_speculate.recordSmallHeavyDemandOnSlot(slot);
                    force_speculate.recordProbationTrialOnSlot(slot);
                    if ((iter & 3) == 0) force_speculate.recordDemandHitOnSlot(slot);
                } else {
                    // Small slots hitting budget bail -> must lock cold+vetoed.
                    force_speculate.recordSmallHeavyDemandOnSlot(slot);
                    force_speculate.recordBudgetBailOnSlot(slot);
                }
            }
        }
    };

    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Actor.run, .{ &sched, &slots, i, &start });
    start.store(1, .release);
    for (threads) |t| t.join();

    // Pure cold substantial slots must have latched cold.
    for (slots[0..4]) |*slot| {
        if (slot.body_is_substantial) try std.testing.expect(force_speculate.isSlotCold(slot));
    }
    // Budget-bailed small slots must be permanently cold + vetoed.
    for (slots[12..16]) |*slot| {
        if (!slot.body_is_substantial) {
            const st: ChunkRegistry.AdaptiveSpecState = @bitCast(slot.spec_adaptive.load(.acquire));
            try std.testing.expectEqual(ChunkRegistry.AdaptiveSpecMode.cold, st.mode);
            try std.testing.expect(st.vetoed);
        }
    }

    // Quiescent GC clear must wipe all residual probe entries.
    sched.recordSpecProbe(12345, 7);
    sched.clearSpecProbesQuiescent();
    try std.testing.expectEqual(@as(?u32, null), sched.takeSpecProbe(12345));
}
