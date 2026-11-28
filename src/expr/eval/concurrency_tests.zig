//! End-to-end semantic differentials for parallel evaluator execution.

const std = @import("std");
const Engine = @import("../evaluator.zig").Engine;
const effects_mod = @import("../effects.zig");

test "concurrency: parallel shared-thunk fan-in agrees with serial evaluation" {
    const source =
        \\let
        \\  shared = builtins.foldl' (acc: x: acc + x) 0 (builtins.genList (x: x + 1) 400);
        \\  demands = builtins.genList (_: shared) 400;
        \\in builtins.deepSeq demands shared
    ;

    var serial = try Engine.init(std.testing.allocator, .{ .worker_count = 1 });
    defer serial.deinit();
    const expected = try serial.evaluate(source);

    var parallel = try Engine.init(std.testing.allocator, .{ .worker_count = 8 });
    defer parallel.deinit();
    const actual = try parallel.evaluate(source);

    try std.testing.expectEqual(expected.asInt(), actual.asInt());
}

test "concurrency: cached parallel failures preserve the serial error" {
    const source =
        \\let
        \\  shared = builtins.throw "shared failure";
        \\  demands = builtins.genList (_: shared) 128;
        \\in builtins.deepSeq demands 0
    ;

    var serial = try Engine.init(std.testing.allocator, .{ .worker_count = 1 });
    defer serial.deinit();
    try std.testing.expectError(error.NixThrow, serial.evaluate(source));
    const serial_message = serial.getTrace().message orelse return error.MissingSerialMessage;

    var parallel = try Engine.init(std.testing.allocator, .{ .worker_count = 8 });
    defer parallel.deinit();
    try std.testing.expectError(error.NixThrow, parallel.evaluate(source));
    const parallel_message = parallel.getTrace().message orelse return error.MissingParallelMessage;

    try std.testing.expectEqualStrings(serial_message, parallel_message);
}

test "concurrency: FIX_ADAPTIVE_SPEC matches serial and baseline across cold, hot, promoted, and effectful thunks" {
    const testing = std.testing;
    const Capture = struct {
        count: std.atomic.Value(usize) = .init(0),
        fn emit(raw: ?*anyopaque, _: effects_mod.Kind, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.count.fetchAdd(1, .acq_rel);
        }
    };

    // Build a substantial expression (>256B bytecode) used in BOTH a cold
    // (never-demanded) path and a hot (always-demanded) path, plus a small
    // heavy-work chunk (calls foldl' over genList 32 -> >16 child thunks) and
    // undemanded/demanded trace + tryEval sites.
    var src_buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer src_buf.deinit();
    const w = &src_buf.writer;
    try w.writeAll(
        \\let
        \\  heavy = n: builtins.foldl' (acc: x: acc + x) 0 (builtins.genList (i: i + n) 32);
        \\  coldFn = x:
        \\    let
        \\      t = builtins.trace "cold-phantom" x;
        \\    in
        \\
    );
    for (0..85) |_| try w.writeAll("t + ");
    try w.writeAll(
        \\t;
        \\  hotFn = x:
        \\
    );
    for (0..85) |_| try w.writeAll("x + ");
    try w.writeAll(
        \\x;
        \\  coldList = builtins.genList (i: let v = coldFn i; in { unused = v; used = i; }) 180;
        \\  hotList = builtins.genList (i: hotFn i) 64;
        \\  smallHeavy = builtins.genList (i: let r = heavy i; in r) 48;
        \\  mapped = builtins.mapAttrs (_: v: hotFn v) { a = 1; b = 2; c = 3; d = 4; e = 5; f = 6; };
        \\  safeErr = builtins.tryEval (builtins.throw "adaptive-boom");
        \\  coldSum = builtins.foldl' (acc: e: acc + e.used) 0 coldList;
        \\  hotSum = builtins.foldl' (acc: x: acc + x) 0 hotList;
        \\  smallSum = builtins.foldl' (acc: x: acc + x) 0 smallHeavy;
        \\  mapSum = builtins.foldl' (acc: x: acc + x) 0 (builtins.attrValues mapped);
        \\  demandedTrace = builtins.trace "demanded-once" 7;
        \\in coldSum + hotSum + smallSum + mapSum + demandedTrace + (if safeErr.success then 1 else 0)
    );
    const source = src_buf.written();

    var serial_capture: Capture = .{};
    var serial = try Engine.init(testing.allocator, .{ .worker_count = 1 });
    defer serial.deinit();
    serial.setEffectSink(.{ .context = &serial_capture, .emit_fn = Capture.emit });
    const expected = (try serial.evaluate(source)).asInt();
    try testing.expectEqual(@as(usize, 1), serial_capture.count.load(.acquire));

    // Baseline: FIX_ADAPTIVE_SPEC=0 (zero-cost off-path).
    var env_off = std.process.Environ.Map.init(testing.allocator);
    defer env_off.deinit();
    try env_off.put("FIX_ADAPTIVE_SPEC", "0");
    var off_capture: Capture = .{};
    var ev_off = try Engine.init(testing.allocator, .{ .worker_count = 8, .environment = &env_off });
    defer ev_off.deinit();
    ev_off.setEffectSink(.{ .context = &off_capture, .emit_fn = Capture.emit });
    const off_val = (try ev_off.evaluate(source)).asInt();
    try testing.expectEqual(expected, off_val);
    try testing.expectEqual(@as(usize, 1), off_capture.count.load(.acquire));
    const off_stats = ev_off.schedulerStats();
    try testing.expectEqual(@as(u64, 0), off_stats.spec_adaptive_skipped);
    try testing.expectEqual(@as(u64, 0), off_stats.spec_adaptive_promoted);
    try testing.expectEqual(@as(u64, 0), off_stats.spec_adaptive_hits);

    // Full adaptive: FIX_ADAPTIVE_SPEC=1 (demotion + bounded small promotion).
    var env_on = std.process.Environ.Map.init(testing.allocator);
    defer env_on.deinit();
    try env_on.put("FIX_ADAPTIVE_SPEC", "1");
    var on_capture: Capture = .{};
    var ev_on = try Engine.init(testing.allocator, .{ .worker_count = 8, .environment = &env_on });
    defer ev_on.deinit();
    ev_on.setEffectSink(.{ .context = &on_capture, .emit_fn = Capture.emit });
    const on_val = (try ev_on.evaluate(source)).asInt();
    try testing.expectEqual(expected, on_val);
    try testing.expectEqual(@as(usize, 1), on_capture.count.load(.acquire));

    // Demote-only ablation: FIX_ADAPTIVE_SPEC=1 FIX_ADAPTIVE_SPEC_PROMOTE=0.
    var env_demote = std.process.Environ.Map.init(testing.allocator);
    defer env_demote.deinit();
    try env_demote.put("FIX_ADAPTIVE_SPEC", "1");
    try env_demote.put("FIX_ADAPTIVE_SPEC_PROMOTE", "0");
    var demote_capture: Capture = .{};
    var ev_demote = try Engine.init(testing.allocator, .{ .worker_count = 8, .environment = &env_demote });
    defer ev_demote.deinit();
    ev_demote.setEffectSink(.{ .context = &demote_capture, .emit_fn = Capture.emit });
    const demote_val = (try ev_demote.evaluate(source)).asInt();
    try testing.expectEqual(expected, demote_val);
    try testing.expectEqual(@as(usize, 1), demote_capture.count.load(.acquire));
    try testing.expectEqual(@as(u64, 0), ev_demote.schedulerStats().spec_adaptive_promoted);
}

test "concurrency: FIX_ADAPTIVE_SPEC preserves rec __overrides semantics" {
    const testing = std.testing;
    const source =
        \\let
        \\  heavy = n: builtins.foldl' (acc: x: acc + x) 0 (builtins.genList (i: i + n) 24);
        \\  mk = n: (rec {
        \\    x = heavy n;
        \\    y = x + 1;
        \\    __overrides = { x = n * 10; };
        \\  }).y;
        \\in builtins.foldl' (acc: x: acc + x) 0 (builtins.genList mk 32)
    ;

    var serial = try Engine.init(testing.allocator, .{ .worker_count = 1 });
    defer serial.deinit();
    var policy = serial.languagePolicy();
    policy.allow_rec_set_overrides = true;
    serial.configureLanguage(policy);
    const expected = (try serial.evaluate(source)).asInt();

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("FIX_ADAPTIVE_SPEC", "1");
    var parallel = try Engine.init(testing.allocator, .{ .worker_count = 8, .environment = &env });
    defer parallel.deinit();
    parallel.configureLanguage(policy);
    const actual = (try parallel.evaluate(source)).asInt();

    try testing.expectEqual(expected, actual);
}
