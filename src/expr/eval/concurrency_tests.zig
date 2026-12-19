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

test "concurrency: warm import manifest excludes unreferenced speculative prefetches" {
    const testing = std.testing;
    const io = std.testing.io;
    const chunk_cache_store = @import("../bytecode/chunk/cache/store.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);
    const root = try std.fs.path.resolve(testing.allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer testing.allocator.free(root);

    try tmp.dir.writeFile(io, .{ .sub_path = "used.nix", .data = "42\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "unused.nix", .data = "999\n" });
    const entry_src =
        \\let
        \\  unused = ./unused.nix;
        \\  used = import ./used.nix;
        \\in used + (if false then import unused else 0)
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "entry.nix", .data = entry_src });
    try tmp.dir.createDirPath(io, "cache");

    const entry_path = try std.fs.path.join(testing.allocator, &.{ root, "entry.nix" });
    defer testing.allocator.free(entry_path);
    const used_path = try std.fs.path.join(testing.allocator, &.{ root, "used.nix" });
    defer testing.allocator.free(used_path);
    const unused_path = try std.fs.path.join(testing.allocator, &.{ root, "unused.nix" });
    defer testing.allocator.free(unused_path);
    const cache_dir = try std.fs.path.join(testing.allocator, &.{ root, "cache" });
    defer testing.allocator.free(cache_dir);

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();

    // Cold run: `unused.nix` may be speculatively prefetched via its `.path`
    // constant, but only `used.nix` is referenced by a real `import`.
    {
        var ev = try Engine.init(testing.allocator, .{
            .worker_count = 4,
            .environment = &env,
            .compile_cache = .{ .dir = cache_dir },
        });
        defer ev.deinit();
        ev.setFileIo(io);
        const val = try ev.evaluatePathAt(entry_src, root, entry_path);
        try testing.expectEqual(@as(i64, 42), val.asInt());
    }

    var name_buf: [33]u8 = undefined;
    const manifest_name = chunk_cache_store.Store.manifestName(entry_path, &name_buf);

    // Find the manifest file under `cache/<fingerprint>/imports-*.manifest`.
    var manifest_bytes: ?[]u8 = null;
    defer if (manifest_bytes) |b| testing.allocator.free(b);
    var cache_d = try tmp.dir.openDir(io, "cache", .{ .iterate = true });
    defer cache_d.close(io);
    var it = cache_d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const rel = try std.fs.path.join(testing.allocator, &.{ "cache", entry.name, manifest_name });
        defer testing.allocator.free(rel);
        if (tmp.dir.readFileAlloc(io, rel, testing.allocator, .limited(1024 * 1024))) |bytes| {
            manifest_bytes = bytes;
            break;
        } else |_| {}
    }
    const content = manifest_bytes orelse return error.MissingManifest;
    try testing.expect(std.mem.indexOf(u8, content, used_path) != null);
    try testing.expect(std.mem.indexOf(u8, content, unused_path) == null);

    // Warm run: manifest preloads `used.nix` and keeps `unused.nix` excluded.
    {
        var ev = try Engine.init(testing.allocator, .{
            .worker_count = 4,
            .environment = &env,
            .compile_cache = .{ .dir = cache_dir },
        });
        defer ev.deinit();
        ev.setFileIo(io);
        const val = try ev.evaluatePathAt(entry_src, root, entry_path);
        try testing.expectEqual(@as(i64, 42), val.asInt());
    }
}

test "concurrency: lazy MappedAttrs preserves call-by-need sharing, composition, and intersectAttrs" {
    const testing = std.testing;
    const Capture = struct {
        count: std.atomic.Value(usize) = .init(0),
        fn emit(raw: ?*anyopaque, _: effects_mod.Kind, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.count.fetchAdd(1, .acq_rel);
        }
    };

    const source =
        \\let
        \\  base = builtins.listToAttrs (builtins.genList (i: {
        \\    name = "k${toString i}";
        \\    value = i;
        \\  }) 160);
        \\  m1 = builtins.mapAttrs (n: v: builtins.trace n (v * 2)) base;
        \\  m2 = builtins.mapAttrs (n: v: v + 1) m1;
        \\  # Domain-only checks must not force any element.
        \\  has10 = builtins.hasAttr "k10" m2;
        \\  hasNo = builtins.hasAttr "missing" m2;
        \\  nCount = builtins.length (builtins.attrNames m2);
        \\  # Skewed intersectAttrs over lazy mapped_attrs and layered merge_attrs.
        \\  layered = m2 // { extra = 999; };
        \\  sub = builtins.intersectAttrs { k5 = 0; k10 = 0; extra = 0; nope = 0; } layered;
        \\  # Repeated access before and after materialization (via removeAttrs) must share thunks.
        \\  a = m2.k5;
        \\  b = sub.k5;
        \\  c = (builtins.removeAttrs m2 [ "k0" ]).k5;
        \\  d = m2.k10 + sub.k10 + sub.extra;
        \\  posNull = builtins.unsafeGetAttrPos "k5" m2 == null;
        \\in
        \\  (if has10 && !hasNo && posNull then 1 else 0) * (nCount + a + b + c + d)
    ;

    var serial_cap: Capture = .{};
    var serial = try Engine.init(testing.allocator, .{ .worker_count = 1 });
    defer serial.deinit();
    serial.setEffectSink(.{ .context = &serial_cap, .emit_fn = Capture.emit });
    const expected = (try serial.evaluate(source)).asInt();
    // Only k5 and k10 are ever demanded; each trace must fire exactly once.
    try testing.expectEqual(@as(usize, 2), serial_cap.count.load(.acquire));

    var par_cap: Capture = .{};
    var parallel = try Engine.init(testing.allocator, .{ .worker_count = 8 });
    defer parallel.deinit();
    parallel.setEffectSink(.{ .context = &par_cap, .emit_fn = Capture.emit });
    const actual = (try parallel.evaluate(source)).asInt();
    try testing.expectEqual(expected, actual);
    try testing.expectEqual(@as(usize, 2), par_cap.count.load(.acquire));
}

test "concurrency: lazy MappedList and GenList preserve call-by-need sharing across sparse access and flattening" {
    const testing = std.testing;
    const Capture = struct {
        count: std.atomic.Value(usize) = .init(0),
        fn emit(raw: ?*anyopaque, _: effects_mod.Kind, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.count.fetchAdd(1, .acq_rel);
        }
    };

    const source =
        \\let
        \\  g = builtins.genList (i: builtins.trace "g${toString i}" (i * 2 + 1)) 512;
        \\  m = builtins.map (x: x + 10) g;
        \\  # Domain-only length must not force any element.
        \\  len = builtins.length m;
        \\  # Repeated sparse accesses and tail/flatten sharing on index 5 & 12.
        \\  a = builtins.elemAt m 5;
        \\  b = builtins.elemAt m 5;
        \\  c = builtins.elemAt (builtins.tail m) 4;
        \\  d = builtins.elemAt m 12 + builtins.elemAt (builtins.tail m) 11;
        \\in len + a + b + c + d
    ;

    var serial_cap: Capture = .{};
    var serial = try Engine.init(testing.allocator, .{ .worker_count = 1 });
    defer serial.deinit();
    serial.setEffectSink(.{ .context = &serial_cap, .emit_fn = Capture.emit });
    const expected = (try serial.evaluate(source)).asInt();
    // Only indices 5 and 12 are demanded; each trace must fire exactly once
    // even across `tail` materialization.
    try testing.expectEqual(@as(usize, 2), serial_cap.count.load(.acquire));

    var par_cap: Capture = .{};
    var parallel = try Engine.init(testing.allocator, .{ .worker_count = 8 });
    defer parallel.deinit();
    parallel.setEffectSink(.{ .context = &par_cap, .emit_fn = Capture.emit });
    const actual = (try parallel.evaluate(source)).asInt();
    try testing.expectEqual(expected, actual);
    try testing.expectEqual(@as(usize, 2), par_cap.count.load(.acquire));
}

test "concurrency: groupBy and zipAttrsWith counting-sort scatter preserve order across scale" {
    const testing = std.testing;
    const source =
        \\let
        \\  # >32 unique keys so NameIndex promotes from linear scan to hash map,
        \\  # mixing 1-element and multi-element groups.
        \\  items = builtins.genList (i: {
        \\    k = "g${toString (i - (i / 48) * 48)}";
        \\    v = i;
        \\  }) 200;
        \\  grouped = builtins.groupBy (x: x.k) items;
        \\  g0 = builtins.map (x: x.v) grouped.g0;
        \\  g47 = builtins.map (x: x.v) grouped.g47;
        \\  sets = builtins.genList (i: builtins.listToAttrs (builtins.genList (j: {
        \\    name = "k${toString j}";
        \\    value = i * 100 + j;
        \\  }) 40)) 4;
        \\  zipped = builtins.zipAttrsWith (_: vs: builtins.foldl' (a: b: a + b) 0 vs) sets;
        \\  remEmpty = builtins.removeAttrs zipped [];
        \\  remSome = builtins.removeAttrs zipped [ "k0" "k39" "missing" ];
        \\in
        \\  if g0 == [ 0 48 96 144 192 ] && g47 == [ 47 95 143 191 ]
        \\     && remEmpty.k0 == zipped.k0
        \\     && !(remSome ? k0) && !(remSome ? k39) && remSome.k1 == zipped.k1
        \\  then zipped.k0 + zipped.k39 else -1
    ;

    var serial = try Engine.init(testing.allocator, .{ .worker_count = 1 });
    defer serial.deinit();
    const expected = (try serial.evaluate(source)).asInt();
    // k0 = 0+100+200+300 = 600; k39 = 39+139+239+339 = 756 -> 1356.
    try testing.expectEqual(@as(i64, 1356), expected);

    var parallel = try Engine.init(testing.allocator, .{ .worker_count = 8 });
    defer parallel.deinit();
    const actual = (try parallel.evaluate(source)).asInt();
    try testing.expectEqual(expected, actual);
}

test "concurrency: a dependency cycle split across fibers reports infinite recursion instead of deadlocking" {
    // #41. Urgent list fan-out forces 16-item batches on different fibers.
    // Elements 16 and 32 head two batches, and each does long work before
    // forcing the other. So one fiber holds 16 and waits on 32 while another
    // holds 32 and waits on 16. Without cross-fiber cycle detection both
    // park forever; main hung on every run of this program. Every run must
    // now fail the way serial evaluation does. The second source is the
    // issue's original program, which splits the cycle only occasionally.
    // (Detection itself is tested deterministically in
    // runtime/concurrency_tests.zig.)
    const sources = [_][]const u8{
        \\let
        \\  work = n: builtins.foldl' (a: b: a + b) 0 (builtins.genList (i: i) n);
        \\  xs = builtins.genList (i:
        \\        if i == 16 then (work 300000) + (builtins.elemAt xs 32)
        \\        else if i == 32 then (work 300000) + (builtins.elemAt xs 16)
        \\        else i) 64;
        \\in builtins.deepSeq xs 1
        ,
        \\let
        \\  work = n: builtins.foldl' (a: b: a + b) 0 (builtins.genList (i: i) n);
        \\  xs = builtins.genList (i:
        \\        if i == 17 then (work 20000) + (builtins.elemAt xs 33)
        \\        else if i == 33 then (work 20000) + (builtins.elemAt xs 17)
        \\        else work 30000) 64;
        \\in builtins.deepSeq xs 1
        ,
    };

    for (sources) |source| {
        var serial = try Engine.init(std.testing.allocator, .{ .worker_count = 1 });
        defer serial.deinit();
        try std.testing.expectError(error.RecursiveThunk, serial.evaluate(source));
        const serial_message = serial.getTrace().message orelse return error.MissingSerialMessage;

        for ([_]u8{ 2, 2, 2, 2, 4, 4, 8 }) |workers| {
            var parallel = try Engine.init(std.testing.allocator, .{ .worker_count = workers });
            defer parallel.deinit();
            try std.testing.expectError(error.RecursiveThunk, parallel.evaluate(source));
            const message = parallel.getTrace().message orelse return error.MissingParallelMessage;
            try std.testing.expectEqualStrings(serial_message, message);
        }
    }
}
