//! Incremental evaluation (docs/incremental.md): revisions must yield exactly
//! what a fresh engine computes, while reusing work that read nothing changed.

const std = @import("std");
const Engine = @import("../../evaluator.zig").Engine;
const effects_mod = @import("../../effects.zig");

const testing = std.testing;
const io = std.testing.io;

/// Delta sidecar saves need a page-table dirty-page scanner (Linux
/// `PAGEMAP_SCAN` or `/proc/self/pagemap`, Darwin
/// `mach_vm_page_range_query`). Elsewhere every save is a full
/// base-image rewrite, so `.delta` files and a preserved base inode are not
/// expected there; the evaluation results must still match.
fn deltaSavesSupported() bool {
    var scanner = @import("base").pagemap.Scanner.open() catch return false;
    scanner.close();
    return true;
}

const Project = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const cwd = try std.process.currentPathAlloc(io, testing.allocator);
        defer testing.allocator.free(cwd);
        const root = try std.fs.path.resolve(testing.allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Project) void {
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Project, name: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(name)) |dir| try self.tmp.dir.createDirPath(io, dir);
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    fn remove(self: *Project, name: []const u8) !void {
        try self.tmp.dir.deleteFile(io, name);
    }

    /// Source text evaluating `name` (a file in the project) as the root.
    fn importSource(self: *Project, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "import {s}/{s}", .{ self.root, name });
    }
};

fn render(ev: *Engine, source: []const u8) ![]u8 {
    const value = ev.evaluate(source) catch |err| return std.fmt.allocPrint(testing.allocator, "<error {s}>", .{@errorName(err)});
    ev.forceDeep(value) catch |err| return std.fmt.allocPrint(testing.allocator, "<error {s}>", .{@errorName(err)});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try ev.writeValue(&out.writer, value);
    return out.toOwnedSlice();
}

fn renderFresh(source: []const u8, workers: u8) ![]u8 {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = workers });
    defer ev.deinit();
    ev.setFileIo(io);
    return render(&ev, source);
}

test "incremental: a revision recomputes exactly what read the changed input" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("a.nix",
        \\{ x = import ./b.nix; y = import ./c.nix; z = builtins.readFile ./d.txt;
        \\  names = builtins.attrNames (builtins.readDir ./dir);
        \\  extra = if builtins.pathExists ./opt.nix then import ./opt.nix else "none"; }
    );
    try p.write("b.nix", "1");
    try p.write("c.nix", "{ v = 2; w = import ./b.nix; }");
    try p.write("d.txt", "hi");
    try p.write("dir/one", "");

    const source = try p.importSource(testing.allocator, "a.nix");
    defer testing.allocator.free(source);

    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setFileIo(io);
    try ev.enableIncremental();

    const first = try render(&ev, source);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("{ extra = \"none\"; names = [ \"one\" ]; x = 1; y = { v = 2; w = 1; }; z = \"hi\"; }", first);

    // Nothing changed: nothing is invalidated.
    const idle = try ev.beginRevision();
    try testing.expectEqual(@as(usize, 0), idle.changed_inputs);
    try testing.expectEqual(@as(u64, 0), idle.suspect_thunks);

    // An edit to b.nix reaches x and y.w, and only those.
    try p.write("b.nix", "10");
    const r1 = try ev.beginRevision();
    try testing.expectEqual(@as(usize, 1), r1.changed_inputs);
    try testing.expect(r1.suspect_thunks > 0);
    const second = try render(&ev, source);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("{ extra = \"none\"; names = [ \"one\" ]; x = 10; y = { v = 2; w = 10; }; z = \"hi\"; }", second);

    // Rewriting identical bytes is not a change.
    try p.write("d.txt", "hi");
    const same = try ev.beginRevision();
    try testing.expectEqual(@as(usize, 0), same.changed_inputs);

    // Contents, listings, and existence are all inputs.
    try p.write("d.txt", "yo");
    try p.write("dir/two", "");
    try p.write("opt.nix", "\"here\"");
    const r2 = try ev.beginRevision();
    try testing.expect(r2.changed_inputs >= 3);
    const third = try render(&ev, source);
    defer testing.allocator.free(third);
    try testing.expectEqualStrings("{ extra = \"here\"; names = [ \"one\" \"two\" ]; x = 10; y = { v = 2; w = 10; }; z = \"yo\"; }", third);

    const fresh = try renderFresh(source, 0);
    defer testing.allocator.free(fresh);
    try testing.expectEqualStrings(fresh, third);

    // Removing a file read through pathExists flips the guarded branch back.
    try p.remove("opt.nix");
    _ = try ev.beginRevision();
    const fourth = try render(&ev, source);
    defer testing.allocator.free(fourth);
    try testing.expectEqualStrings("{ extra = \"none\"; names = [ \"one\" \"two\" ]; x = 10; y = { v = 2; w = 10; }; z = \"yo\"; }", fourth);
}

test "incremental: unaffected work is reused across a revision" {
    var p = try Project.init();
    defer p.deinit();
    // `big` does real work and reads only big.nix; `small` reads small.nix.
    try p.write("big.nix", "builtins.foldl' (a: b: a + b) 0 (builtins.genList (i: i) 20000)");
    try p.write("small.nix", "1");
    try p.write("root.nix", "{ big = import ./big.nix; small = import ./small.nix; }");
    const source = try p.importSource(testing.allocator, "root.nix");
    defer testing.allocator.free(source);

    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setFileIo(io);
    try ev.enableIncremental();
    const first = try render(&ev, source);
    defer testing.allocator.free(first);

    try p.write("small.nix", "2");
    const r = try ev.beginRevision();
    // Only the small import and the thunks that forced it are invalidated:
    // the genList/foldl' work over big.nix survives.
    try testing.expectEqual(@as(u32, 1), r.suspect_imports);
    try testing.expect(r.suspect_thunks < 10);
    const second = try render(&ev, source);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("{ big = 199990000; small = 2; }", second);
}

/// Random project: files f0..f(n-1), each an attrset whose fields import
/// lower-numbered files, read data files, branch on existence, and list a
/// directory. Random edits rewrite constants, data, existence, and listings.
const Fuzz = struct {
    // See `fuzzRun`.
    rng: std.Random.DefaultPrng,
    project: *Project,
    files: usize,
    buf: std.ArrayListUnmanaged(u8) = .empty,

    fn int(self: *Fuzz, bound: usize) usize {
        return self.rng.random().uintLessThan(usize, bound);
    }

    fn writeFile(self: *Fuzz, index: usize) !void {
        self.buf.clearRetainingCapacity();
        try self.buf.print(testing.allocator, "rec {{ k = {d};", .{self.int(100)});
        if (index > 0) {
            const dep = self.int(index);
            try self.buf.print(testing.allocator, " dep = (import ./f{d}.nix).k + 1;", .{dep});
            const other = self.int(index);
            try self.buf.print(testing.allocator, " deep = (import ./f{d}.nix);", .{other});
        }
        try self.buf.print(testing.allocator, " data = builtins.readFile ./d{d}.txt;", .{self.int(4)});
        const o = self.int(3);
        try self.buf.print(testing.allocator, " opt = if builtins.pathExists ./o{d}.nix then import ./o{d}.nix else null;", .{ o, o });
        try self.buf.appendSlice(testing.allocator, " ls = builtins.attrNames (builtins.readDir ./dir);");
        try self.buf.print(testing.allocator, " lazy = builtins.length (builtins.genList (x: x * {d}) {d});", .{ self.int(9), self.int(50) });
        // Environment-capture flows: closures, rec, strict lets, merges.
        try self.buf.print(testing.allocator, " fn = x: x + k + {d};", .{self.int(7)});
        if (index > 0) {
            const j = self.int(index);
            try self.buf.print(testing.allocator, " use = (import ./f{d}.nix).fn {d};", .{ j, self.int(5) });
            try self.buf.print(testing.allocator, " merged = ((import ./f{d}.nix) // {{ extra = {d}; }}).k;", .{ self.int(index), self.int(5) });
            try self.buf.print(testing.allocator, " twice = map (import ./f{d}.nix).fn [ 1 2 ];", .{self.int(index)});
        }
        try self.buf.print(testing.allocator, " r = rec {{ a = builtins.readFile ./d{d}.txt; b = a + \"-\"; c = builtins.stringLength b; }};", .{self.int(4)});
        try self.buf.print(testing.allocator, " strict = let s = builtins.readFile ./d{d}.txt; n = builtins.stringLength s; in {{ len = n * 2; f = y: n + y; }};", .{self.int(4)});
        try self.buf.appendSlice(testing.allocator, " dirmap = builtins.mapAttrs (n: t: n + t) (builtins.readDir ./dir);");
        // Wide captures spill to the value store (raw pointers in the heap).
        try self.buf.print(testing.allocator, " spillf = p: q: r: [ (p + q + r + k) (q * r) ]; spill = spillf {d} (k + 1) (builtins.stringLength (builtins.readFile ./d{d}.txt));", .{ self.int(5), self.int(4) });
        try self.buf.appendSlice(testing.allocator, " }");
        var name: [16]u8 = undefined;
        try self.project.write(try std.fmt.bufPrint(&name, "f{d}.nix", .{index}), self.buf.items);
    }

    /// Module-system-shaped files: `mK.nix` is a function of the merged
    /// configuration (a fixpoint over all modules, see `fuzzRoot`), reading
    /// other modules' options through it, with recursive lets and
    /// attrset maps, so re-executions rebuild the fixpoint.
    const modules = 4;

    fn writeModule(self: *Fuzz, index: usize) !void {
        self.buf.clearRetainingCapacity();
        const b = &self.buf;
        const a = testing.allocator;
        try b.print(a, "cfg: let base{d} = {d}; twice = base{d} * 2; in {{ a{d} = base{d} + {d};", .{ index, self.int(50), index, index, index, self.int(3) });
        try b.print(a, " s{d} = builtins.readFile ./d{d}.txt;", .{ index, self.int(4) });
        const j = self.int(modules);
        try b.print(a, " b{d} = cfg.a{d} + twice;", .{ index, j });
        try b.print(a, " l{d} = map (x: x + cfg.a{d}) [ 1 {d} ];", .{ index, self.int(modules), self.int(9) });
        try b.print(a, " m{d} = builtins.mapAttrs (n: v: v + {d}) {{ x = cfg.a{d}; y = {d}; }};", .{ index, self.int(4), self.int(modules), self.int(9) });
        try b.print(a, " r{d} = rec {{ p = cfg.s{d}; q = p + \"!\"; n = builtins.stringLength q; }};", .{ index, self.int(modules) });
        if (self.int(2) == 0) try b.print(a, " e{d} = cfg.b{d} + 1;", .{ index, self.int(modules) });
        try b.print(a, " has{d} = cfg ? e{d};", .{ index, self.int(modules) });
        try b.print(a, " opt{d} = cfg.e{d} or {d};", .{ index, self.int(modules), self.int(7) });
        try b.print(a, " w{d} = with cfg; a{d};", .{ index, self.int(modules) });
        // `lib.setAttrByPath`'s shape: a recursive closure capturing a lazy
        // argument that a nested thunk forces later.
        try b.print(a, " p{d} = (value: let len = 2; at = n: if n == len then value else {{ x = at (n + 1); }}; in at 0) cfg.s{d};", .{ index, self.int(modules) });
        try b.appendSlice(a, " }");
        var name: [16]u8 = undefined;
        try self.project.write(try std.fmt.bufPrint(&name, "m{d}.nix", .{index}), self.buf.items);
    }

    fn edit(self: *Fuzz) !void {
        var name: [16]u8 = undefined;
        switch (self.int(7)) {
            5, 6 => try self.writeModule(self.int(modules)),
            0, 1 => try self.writeFile(self.int(self.files)),
            2 => try self.project.write(try std.fmt.bufPrint(&name, "d{d}.txt", .{self.int(4)}), try std.fmt.bufPrint(name[8..], "v{d}", .{self.int(10)})),
            3 => {
                const o = self.int(3);
                const path = try std.fmt.bufPrint(&name, "o{d}.nix", .{o});
                if (self.int(2) == 0) self.project.remove(path) catch {} else try self.project.write(path, "\"opt\"");
            },
            else => {
                const path = try std.fmt.bufPrint(&name, "dir/e{d}", .{self.int(4)});
                if (self.int(2) == 0) self.project.remove(path) catch {} else try self.project.write(path, "");
            },
        }
    }
};

/// The root: every file, and a fixpoint merging every module (the shape of
/// the NixOS module system's `config`).
fn fuzzRoot(fuzz: *Fuzz) !void {
    for (0..Fuzz.modules) |i| try fuzz.writeModule(i);
    var root_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer root_buf.deinit(testing.allocator);
    const a = testing.allocator;
    try root_buf.appendSlice(a, "let mods = [");
    for (0..Fuzz.modules) |i| try root_buf.print(a, " (import ./m{d}.nix)", .{i});
    try root_buf.appendSlice(a, " ]; config = builtins.foldl' (acc: m: acc // m config) { } mods; in [");
    for (0..fuzz.files) |i| try root_buf.print(a, " (import ./f{d}.nix)", .{i});
    try root_buf.appendSlice(a, " config ]");
    try fuzz.project.write("root.nix", root_buf.items);
}

fn fuzzRun(seed: u64, workers: u8) !void {
    var p = try Project.init();
    defer p.deinit();
    var fuzz: Fuzz = .{ .rng = .init(seed), .project = &p, .files = 6 };
    defer fuzz.buf.deinit(testing.allocator);
    for (0..4) |i| {
        var name: [16]u8 = undefined;
        try p.write(try std.fmt.bufPrint(&name, "d{d}.txt", .{i}), "init");
    }
    try p.write("dir/e0", "");
    for (0..fuzz.files) |i| try fuzz.writeFile(i);
    try fuzzRoot(&fuzz);
    const source = try p.importSource(testing.allocator, "root.nix");
    defer testing.allocator.free(source);

    var ev = try Engine.init(testing.allocator, .{ .worker_count = workers });
    defer ev.deinit();
    ev.setFileIo(io);
    try ev.enableIncremental();

    for (0..30) |step| {
        const got = try render(&ev, source);
        defer testing.allocator.free(got);
        const want = try renderFresh(source, workers);
        defer testing.allocator.free(want);
        // A fuzz that only ever renders errors proves nothing.
        if (std.mem.startsWith(u8, want, "<error")) {
            std.debug.print("seed {d} step {d}: fresh evaluation failed: {s}\n", .{ seed, step, want });
            return error.FuzzProjectInvalid;
        }
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("seed {d} workers {d} step {d}\n want: {s}\n  got: {s}\n", .{ seed, workers, step, want, got });
            return error.IncrementalDiverged;
        }
        for (0..1 + fuzz.int(2)) |_| try fuzz.edit();
        _ = try ev.beginRevision();
        // Collections between revisions: retained targets must stay traced,
        // re-armed thunks must keep their captures, and recycled ids must not
        // inherit a dead thunk's footprint or target.
        switch (fuzz.int(3)) {
            0 => _ = ev.collectNow(),
            1 => _ = ev.collectMajorNow(),
            else => {},
        }
    }
}

/// `FIX_FUZZ_SEEDS=n` widens every fuzz run to n seeds.
fn seeds(default: u64) u64 {
    const text = @import("base").env.get("FIX_FUZZ_SEEDS") orelse return default;
    return std.fmt.parseInt(u64, text, 10) catch default;
}

test "incremental: random edits match a fresh evaluation (1 worker)" {
    for (0..seeds(8)) |seed| try fuzzRun(seed, 1);
}

test "incremental: random edits match a fresh evaluation (4 workers)" {
    for (100..100 + seeds(6)) |seed| try fuzzRun(seed, 4);
}

// --- heap images: incremental evaluation across processes -------------------

/// One "process": a fresh engine that loads the previous image (if any),
/// starts a revision against the current files, evaluates, and saves. The
/// previous step's engine stays alive until this one has loaded, so the
/// reloaded stores land at different addresses (as in a new process) and raw
/// pointers that escaped relocation would be caught.
const ImageSession = struct {
    previous: ?*Engine = null,

    fn deinit(self: *ImageSession) void {
        if (self.previous) |ev| {
            ev.deinit();
            testing.allocator.destroy(ev);
        }
        self.previous = null;
    }

    fn step(self: *ImageSession, source: []const u8, image_path: []const u8, workers: u8, expect_loaded: ?bool) ![]u8 {
        const ev = try testing.allocator.create(Engine);
        ev.* = Engine.init(testing.allocator, .{ .worker_count = workers }) catch |err| {
            testing.allocator.destroy(ev);
            return err;
        };
        var adopted = false;
        defer if (!adopted) {
            ev.deinit();
            testing.allocator.destroy(ev);
        };
        ev.setFileIo(io);
        try ev.enableIncremental();
        const loaded = try ev.loadImage(image_path, source);
        self.deinit();
        if (expect_loaded) |want| try testing.expectEqual(want, loaded == .loaded);
        if (loaded == .mismatch) return error.ImageMismatchInTest;
        if (loaded == .loaded) _ = try ev.beginRevision();
        const out = try render(ev, source);
        errdefer testing.allocator.free(out);
        try ev.saveImage(image_path, source);
        self.previous = ev;
        adopted = true;
        return out;
    }
};

fn imageStep(source: []const u8, image_path: []const u8, workers: u8, expect_loaded: ?bool) ![]u8 {
    var session: ImageSession = .{};
    defer session.deinit();
    return session.step(source, image_path, workers, expect_loaded);
}

test "image: a later process reuses an earlier one's evaluation" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("a.nix", "{ x = import ./b.nix; y = builtins.readFile ./c.txt; z = map (n: n * 2) [ 1 2 3 ]; }");
    try p.write("b.nix", "{ v = 1; }");
    try p.write("c.txt", "hi");
    const source = try p.importSource(testing.allocator, "a.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "state.img" });
    defer testing.allocator.free(image_path);

    const first = try imageStep(source, image_path, 0, false);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("{ x = { v = 1; }; y = \"hi\"; z = [ 2 4 6 ]; }", first);

    const again = try imageStep(source, image_path, 0, true);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(first, again);

    try p.write("b.nix", "{ v = 2; w = 3; }");
    const edited = try imageStep(source, image_path, 0, true);
    defer testing.allocator.free(edited);
    try testing.expectEqualStrings("{ x = { v = 2; w = 3; }; y = \"hi\"; z = [ 2 4 6 ]; }", edited);
}

fn imageFuzzRun(seed: u64, workers: u8) !void {
    var p = try Project.init();
    defer p.deinit();
    var fuzz: Fuzz = .{ .rng = .init(seed), .project = &p, .files = 6 };
    defer fuzz.buf.deinit(testing.allocator);
    for (0..4) |i| {
        var name: [16]u8 = undefined;
        try p.write(try std.fmt.bufPrint(&name, "d{d}.txt", .{i}), "init");
    }
    try p.write("dir/e0", "");
    for (0..fuzz.files) |i| try fuzz.writeFile(i);
    try fuzzRoot(&fuzz);
    const source = try p.importSource(testing.allocator, "root.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "state.img" });
    defer testing.allocator.free(image_path);

    var session: ImageSession = .{};
    defer session.deinit();
    for (0..12) |step| {
        const got = try session.step(source, image_path, workers, step > 0);
        defer testing.allocator.free(got);
        const want = try renderFresh(source, workers);
        defer testing.allocator.free(want);
        if (std.mem.startsWith(u8, want, "<error")) return error.FuzzProjectInvalid;
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("image seed {d} workers {d} step {d}\n want: {s}\n  got: {s}\n", .{ seed, workers, step, want, got });
            return error.IncrementalDiverged;
        }
        for (0..1 + fuzz.int(2)) |_| try fuzz.edit();
    }
}

test "image: random edits across processes match a fresh evaluation (1 worker)" {
    for (0..seeds(5)) |seed| try imageFuzzRun(seed, 1);
}

test "image: random edits across processes match a fresh evaluation (4 workers)" {
    for (200..200 + seeds(4)) |seed| try imageFuzzRun(seed, 4);
}

test "incremental: recursive let fixpoint rebinds cells cleanly across edits" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("cfg.nix", "{ host = \"alpha\"; extra = 1; }");
    try p.write("top.nix",
        \\let
        \\  fix = f: let x = f x; in x;
        \\  cfg = import ./cfg.nix;
        \\  mod = fix (self: {
        \\    name = cfg.host;
        \\    label = "${self.name}-${toString self.n}";
        \\    n = cfg.extra + 10;
        \\    derived = builtins.mapAttrs (k: v: "${k}=${toString v}") { a = self.label; b = self.n; };
        \\  });
        \\in mod.derived
    );
    const source = try p.importSource(testing.allocator, "top.nix");
    defer testing.allocator.free(source);

    var ev = try Engine.init(testing.allocator, .{ .worker_count = 1 });
    defer ev.deinit();
    ev.setFileIo(io);
    try ev.enableIncremental();

    const r1 = try render(&ev, source);
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings("{ a = \"a=alpha-11\"; b = \"b=11\"; }", r1);

    try p.write("cfg.nix", "{ host = \"beta\"; extra = 1; }");
    _ = try ev.beginRevision();
    const r2 = try render(&ev, source);
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings("{ a = \"a=beta-11\"; b = \"b=11\"; }", r2);

    try p.write("cfg.nix", "{ host = \"beta\"; extra = 2; }");
    _ = try ev.beginRevision();
    const r3 = try render(&ev, source);
    defer testing.allocator.free(r3);
    try testing.expectEqualStrings("{ a = \"a=beta-12\"; b = \"b=12\"; }", r3);
}

test "incremental: speculative undemanded trace does not leak on revision or image reload" {
    const Capture = struct {
        count: usize = 0,
        fn emit(raw: ?*anyopaque, _: effects_mod.Kind, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.count += 1;
        }
    };
    var p = try Project.init();
    defer p.deinit();
    try p.write("cfg.nix", "{ v = 1; }");
    try p.write("top.nix",
        \\let cfg = import ./cfg.nix; in {
        \\  used = cfg.v + 1;
        \\  unused = builtins.trace "phantom-spec-trace" (cfg.v + 100);
        \\}
    );
    const source = try p.importSource(testing.allocator, "top.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "spec.img" });
    defer testing.allocator.free(image_path);

    // 1. In-process revision: speculatively force `unused`, edit cfg.nix,
    //    begin revision, force only `used`. The trace must never fire.
    var capture: Capture = .{};
    {
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        ev.setEffectSink(.{ .context = &capture, .emit_fn = Capture.emit });
        try ev.enableIncremental();

        const attrs = try ev.evaluate(source);
        const used_name = try ev.intern.intern("used");
        const unused_name = try ev.intern.intern("unused");
        const used_v = try ev.forceValue(try ev.heap.getAttrValue(attrs.asObjectId(), used_name));
        try testing.expectEqual(@as(i64, 2), used_v.asInt());
        const unused_thunk = try ev.heap.getAttrValue(attrs.asObjectId(), unused_name);
        const spec_v = try ev.forceValueSpeculative(unused_thunk);
        try testing.expectEqual(@as(i64, 101), spec_v.asInt());
        try testing.expectEqual(@as(usize, 0), capture.count);

        // Save image while `unused` has uncommitted speculative effects.
        try ev.saveImage(image_path, source);

        // In-process edit + revision: forcing `used` runs propagate() which
        // must keep `unused` silent.
        try p.write("cfg.nix", "{ v = 2; }");
        _ = try ev.beginRevision();
        const attrs2 = try ev.evaluate(source);
        const used_v2 = try ev.forceValue(try ev.heap.getAttrValue(attrs2.asObjectId(), used_name));
        try testing.expectEqual(@as(i64, 3), used_v2.asInt());
        try testing.expectEqual(@as(usize, 0), capture.count);
    }

    // 2. Across image load: reload image saved at v=1 against edited cfg.nix (v=2).
    //    Forcing `used` must still emit zero traces; explicitly demanding `unused`
    //    must emit its trace exactly once.
    {
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        ev.setEffectSink(.{ .context = &capture, .emit_fn = Capture.emit });
        try ev.enableIncremental();

        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const attrs = try ev.evaluate(source);
        const used_name = try ev.intern.intern("used");
        const unused_name = try ev.intern.intern("unused");
        const used_v = try ev.forceValue(try ev.heap.getAttrValue(attrs.asObjectId(), used_name));
        try testing.expectEqual(@as(i64, 3), used_v.asInt());
        try testing.expectEqual(@as(usize, 0), capture.count);

        const unused_v = try ev.forceValue(try ev.heap.getAttrValue(attrs.asObjectId(), unused_name));
        try testing.expectEqual(@as(i64, 102), unused_v.asInt());
        try testing.expectEqual(@as(usize, 1), capture.count);
    }
}

test "image: rejects truncated, wrong-cookie, and corrupt-metadata images cleanly" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("a.nix", "{ x = import ./b.nix; }");
    try p.write("b.nix", "42");
    const source = try p.importSource(testing.allocator, "a.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "state.img" });
    defer testing.allocator.free(image_path);

    const out = try imageStep(source, image_path, 0, false);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("{ x = 42; }", out);

    const orig = try std.Io.Dir.cwd().readFileAlloc(io, image_path, testing.allocator, .limited(64 << 20));
    defer testing.allocator.free(orig);

    // 1. Truncated image -> .mismatch
    {
        const bad_path = try std.fs.path.join(testing.allocator, &.{ p.root, "trunc.img" });
        defer testing.allocator.free(bad_path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bad_path, .data = orig[0 .. orig.len - 8] });
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.mismatch, try ev.loadImage(bad_path, source));
    }

    // 2. Flipped footer cookie -> .mismatch
    {
        const bad_path = try std.fs.path.join(testing.allocator, &.{ p.root, "cookie.img" });
        defer testing.allocator.free(bad_path);
        const dup = try testing.allocator.dupe(u8, orig);
        defer testing.allocator.free(dup);
        dup[dup.len - 16] ^= 0xff;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bad_path, .data = dup });
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.mismatch, try ev.loadImage(bad_path, source));
    }

    // 3. Flipped metadata byte -> checksum .mismatch
    {
        const bad_path = try std.fs.path.join(testing.allocator, &.{ p.root, "meta.img" });
        defer testing.allocator.free(bad_path);
        const dup = try testing.allocator.dupe(u8, orig);
        defer testing.allocator.free(dup);
        dup[dup.len - 20] ^= 0x55;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bad_path, .data = dup });
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.mismatch, try ev.loadImage(bad_path, source));
    }
}

test "image: resumed run survives major GC and multi-generation re-save" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("a.nix", "let b = import ./b.nix; in { n = b.n; sum = builtins.foldl' (x: y: x + y) 0 (builtins.genList (i: i + b.n) 200); }");
    try p.write("b.nix", "{ n = 1; }");
    const source = try p.importSource(testing.allocator, "a.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "gc.img" });
    defer testing.allocator.free(image_path);

    // Gen 1: cold eval -> save
    {
        const out = try imageStep(source, image_path, 2, false);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ n = 1; sum = 20100; }", out);
    }
    // Gen 2: reload -> edit -> force major GC -> re-save
    try p.write("b.nix", "{ n = 2; }");
    {
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 2 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ n = 2; sum = 20300; }", out);
        // Trigger both arming and a real major GC over the mapped image!
        _ = ev.collectMajorNow();
        _ = ev.collectMajorNow();
        try ev.saveImage(image_path, source);
    }
    // Gen 3: reload image saved after major GC -> edit again -> verify parity
    try p.write("b.nix", "{ n = 3; }");
    {
        const out = try imageStep(source, image_path, 2, true);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ n = 3; sum = 20500; }", out);
    }
}

test "incremental: deferred compile and chunk cache do not perturb naming" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("cfg.nix", "{ host = \"alpha\"; }");

    // Build a file large enough to trigger deferred attrset compilation and
    // compile-time constant folding both at top level and inside deferred bodies.
    var top_src: std.ArrayListUnmanaged(u8) = .empty;
    defer top_src.deinit(testing.allocator);
    try top_src.appendSlice(testing.allocator,
        \\let
        \\  cfg = import ./cfg.nix;
        \\  folded_top = { a = [ 1 2 3 ]; b = { x = 10; y = 20; }; };
        \\  big = {
        \\    k0 = [ 10 20 30 ] ++ [ 40 ];
        \\    k1 = { p = 1; q = [ 2 3 ]; }.p + 1;
        \\
    );
    for (2..80) |i| {
        try top_src.print(testing.allocator, "    k{d} = [ {d} {d} ];\n", .{ i, i, i + 1 });
    }
    try top_src.appendSlice(testing.allocator,
        \\  };
        \\  heavy = builtins.foldl' (a: b: a + b) 0 (builtins.genList (i: i + 1) 200);
        \\in {
        \\  tag = "${cfg.host}-${toString (builtins.length big.k0)}-${toString big.k1}-${toString (builtins.length folded_top.a)}";
        \\  sum = heavy;
        \\}
        \\
    );
    try p.write("top.nix", top_src.items);

    const source = try p.importSource(testing.allocator, "top.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "naming.img" });
    defer testing.allocator.free(image_path);

    // Gen 1: cold eval triggers lazy deferred compilation of big.k0/k1 while
    // `top.nix`'s Naming scope is active, then saves the image (compiled chunks cached).
    {
        const out = try imageStep(source, image_path, 0, false);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ sum = 20100; tag = \"alpha-4-2-3\"; }", out);
    }

    // Gen 2: edit cfg.nix and reload image (deferred bodies already compiled).
    // Nominal reuse must survive so `heavy` (200 genList elements) is not recomputed.
    try p.write("cfg.nix", "{ host = \"beta\"; }");
    {
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ sum = 20100; tag = \"beta-4-2-3\"; }", out);
        const st = ev.verifyStats();
        // With unary strict-builtin lowering, `tag` allocates zero redundant
        // argument thunks for `toString (builtins.length ...)`, so Gen 2 only
        // recomputes `cfg` and `tag` without touching `heavy` (200 elements).
        try testing.expect(st.recomputed > 0);
        try testing.expect(st.recomputed < 25);
        try ev.saveImage(image_path, source);
    }

    // Gen 3: edit top.nix itself (forcing a fresh compile with constant folding)
    // while keeping `heavy` identical -> `heavy` must still be reused!
    try top_src.appendSlice(testing.allocator, "# harmless edit\n");
    try p.write("top.nix", top_src.items);
    {
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ sum = 20100; tag = \"beta-4-2-3\"; }", out);
        const st = ev.verifyStats();
        try testing.expect(st.reused > 0);
        try testing.expect(st.recomputed < 25);
    }
}

test "incremental: nested low-level drain keeps unrelated high-level suspects without pulling" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("cfg.nix", "{ a = 1; b = 2; }");
    try p.write("top.nix",
        \\let
        \\  cfg = import ./cfg.nix;
        \\  mkChain = n: if n == 0 then cfg.b else let prev = mkChain (n - 1); in prev + 1;
        \\  deep = mkChain 40;
        \\  # Reads cfg directly and allocates a low-level thunk updated in place,
        \\  # then reads the unrelated high-level suspect `deep`.
        \\  box = let low = cfg.a + 10; in { inherit low; val = low + deep; };
        \\in { inherit deep; out = box.val; low = box.low; }
    );
    const source = try p.importSource(testing.allocator, "top.nix");
    defer testing.allocator.free(source);

    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setFileIo(io);
    try ev.enableIncremental();

    const first = try render(&ev, source);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("{ deep = 42; low = 11; out = 53; }", first);

    try p.write("cfg.nix", "{ a = 2; b = 2; }");
    _ = try ev.beginRevision();
    const second = try render(&ev, source);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("{ deep = 42; low = 12; out = 54; }", second);

    const st = ev.verifyStats();
    // Without nested low-level drain, `deep` (level ~40) would be pulled all the
    // way down its 40-thunk chain while `low` (level 1) sits in the queue.
    try testing.expect(st.pulled < 10);
}

test "incremental: editing root file does not re-enqueue active root or lose callee reuse" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("lib.nix",
        \\{ x, y ? { }, z ? "const" }:
        \\let
        \\  heavy = builtins.foldl' (a: b: a + b) 0 (builtins.genList (i: i + 1) 200);
        \\in {
        \\  out = "${toString x}-${z}-${toString (builtins.length (builtins.attrNames y))}-${toString heavy}";
        \\}
    );
    try p.write("top.nix", "((import ./lib.nix) { x = 1; }).out");
    const source = try p.importSource(testing.allocator, "top.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "root_edit.img" });
    defer testing.allocator.free(image_path);

    {
        const out = try imageStep(source, image_path, 0, false);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("\"1-const-0-20100\"", out);
    }

    for ([_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "((import ./lib.nix) { x = 2; }).out", .want = "\"2-const-0-20100\"" },
        .{ .src = "((import ./lib.nix) { x = 3; }).out", .want = "\"3-const-0-20100\"" },
        .{ .src = "((import ./lib.nix) { x = 4; }).out", .want = "\"4-const-0-20100\"" },
    }) |step| {
        try p.write("top.nix", step.src);
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(step.want, out);
        const st = ev.verifyStats();
        try testing.expect(st.recomputed < 15);
        try ev.saveImage(image_path, source);
    }
}

test "image: delta saves preserve base inode across edits, new imports, and deferred bodies" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("cfg.nix", "{ host = \"h0\"; extra = false; }");
    try p.write("mod.nix", "let c = import ./cfg.nix; in { label = \"srv-\" + c.host; more = if c.extra then import ./extra.nix else { a = 1; }; }");
    const source = try p.importSource(testing.allocator, "mod.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "delta.img" });
    defer testing.allocator.free(image_path);
    const delta_path = try std.fmt.allocPrint(testing.allocator, "{s}.delta", .{image_path});
    defer testing.allocator.free(delta_path);

    // Cold save writes the base image with no delta sidecar.
    {
        const out = try imageStep(source, image_path, 0, false);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ label = \"srv-h0\"; more = { a = 1; }; }", out);
    }
    const base_stat = try std.Io.Dir.cwd().statFile(io, image_path, .{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, delta_path, .{}));
    const has_delta = deltaSavesSupported();

    // Edit 1: modify existing file -> delta save preserves base inode.
    try p.write("cfg.nix", "{ host = \"h1\"; extra = false; }");
    {
        const out = try imageStep(source, image_path, 0, true);
        defer testing.allocator.free(out);
        const want = try renderFresh(source, 0);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, out);
    }
    if (has_delta) {
        try testing.expectEqual(base_stat.inode, (try std.Io.Dir.cwd().statFile(io, image_path, .{})).inode);
        const d1_stat = try std.Io.Dir.cwd().statFile(io, delta_path, .{});
        try testing.expect(d1_stat.size > 0);
    }

    // Edit 2: add a brand-new imported file with new interned names & chunks.
    try p.write("extra.nix", "{ added_attr = \"hello-extra\"; nested = { k = 7 + 8; }; }");
    try p.write("cfg.nix", "{ host = \"h2\"; extra = true; }");
    {
        const out = try imageStep(source, image_path, 0, true);
        defer testing.allocator.free(out);
        const want = try renderFresh(source, 0);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, out);
    }
    if (has_delta) try testing.expectEqual(base_stat.inode, (try std.Io.Dir.cwd().statFile(io, image_path, .{})).inode);

    // Edit 3: edit the newly imported file (exercises delta_readers on new import).
    try p.write("extra.nix", "{ added_attr = \"updated-extra\"; nested = { k = 99; }; }");
    {
        const out = try imageStep(source, image_path, 0, true);
        defer testing.allocator.free(out);
        const want = try renderFresh(source, 0);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, out);
    }
    if (has_delta) try testing.expectEqual(base_stat.inode, (try std.Io.Dir.cwd().statFile(io, image_path, .{})).inode);

    // Edit 4: major GC compacts into a new base image and removes `.delta`.
    try p.write("cfg.nix", "{ host = \"h4\"; extra = true; }");
    {
        var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer testing.allocator.free(out);
        const want = try renderFresh(source, 0);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, out);
        _ = ev.collectMajorNow();
        _ = ev.collectMajorNow();
        try ev.saveImage(image_path, source);
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, delta_path, .{}));

    // Edit 5: delta on top of the compacted base works cleanly too.
    try p.write("cfg.nix", "{ host = \"h5\"; extra = false; }");
    {
        const out = try imageStep(source, image_path, 0, true);
        defer testing.allocator.free(out);
        const want = try renderFresh(source, 0);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, out);
    }
    if (has_delta) _ = try std.Io.Dir.cwd().statFile(io, delta_path, .{});
}

test "image: corrupt, truncated, or stale delta falls back cleanly to base image" {
    var p = try Project.init();
    defer p.deinit();
    try p.write("a.nix", "{ v = import ./b.nix; }");
    try p.write("b.nix", "10");
    const source = try p.importSource(testing.allocator, "a.nix");
    defer testing.allocator.free(source);
    const image_path = try std.fs.path.join(testing.allocator, &.{ p.root, "recover.img" });
    defer testing.allocator.free(image_path);
    const delta_path = try std.fmt.allocPrint(testing.allocator, "{s}.delta", .{image_path});
    defer testing.allocator.free(delta_path);

    // Cold save + 1 delta save.
    {
        const out = try imageStep(source, image_path, 0, false);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ v = 10; }", out);
    }
    try p.write("b.nix", "20");
    {
        const out = try imageStep(source, image_path, 0, true);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ v = 20; }", out);
    }
    // Without delta saves there is no sidecar to corrupt; the base-only
    // round trip above is the whole test.
    if (!deltaSavesSupported()) return;
    const orig_delta = try std.Io.Dir.cwd().readFileAlloc(io, delta_path, testing.allocator, .limited(64 << 20));
    defer testing.allocator.free(orig_delta);

    // 1. Corrupt body byte -> delta ignored, base image loaded and recomputed cleanly.
    try p.write("b.nix", "30");
    {
        const dup = try testing.allocator.dupe(u8, orig_delta);
        defer testing.allocator.free(dup);
        dup[dup.len / 2] ^= 0xaa;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = delta_path, .data = dup });
        const out = try imageStep(source, image_path, 0, true);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ v = 30; }", out);
    }

    // 2. Wrong base_cookie (offset 8..16 in DeltaHeader) -> stale delta ignored.
    try p.write("b.nix", "40");
    {
        const dup = try testing.allocator.dupe(u8, orig_delta);
        defer testing.allocator.free(dup);
        dup[8] ^= 0xff;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = delta_path, .data = dup });
        const out = try imageStep(source, image_path, 0, true);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ v = 40; }", out);
    }

    // 3. Truncated delta -> ignored, falls back cleanly to base.
    try p.write("b.nix", "50");
    {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = delta_path, .data = orig_delta[0..16] });
        const out = try imageStep(source, image_path, 0, true);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("{ v = 50; }", out);
    }
}

test "incremental: key-projected attrset slicing cuts off disjoint key readers (100 keys + evalModules fixpoint)" {
    var p = try Project.init();
    defer p.deinit();
    const a = testing.allocator;

    // Part A: 100 disjoint readers projecting k0..k99 from a single imported attrset thunk.
    var cfg_v0: std.ArrayListUnmanaged(u8) = .empty;
    defer cfg_v0.deinit(a);
    var cfg_v1: std.ArrayListUnmanaged(u8) = .empty;
    defer cfg_v1.deinit(a);
    var top_src: std.ArrayListUnmanaged(u8) = .empty;
    defer top_src.deinit(a);

    try cfg_v0.appendSlice(a, "{\n");
    try cfg_v1.appendSlice(a, "{\n");
    // Use a fixpoint-shaped binding so `cfg` stays a thunk (not eagerly unboxed by strict-let).
    try top_src.appendSlice(a, "let cfg = (x: import ./cfg.nix) 0; in {\n");
    for (0..100) |i| {
        try cfg_v0.print(a, "  k{d} = {d};\n", .{ i, i });
        try cfg_v1.print(a, "  k{d} = {d};\n", .{ i, if (i == 0) @as(usize, 999) else i });
        try top_src.print(a, "  r{d} = cfg.k{d} + 1000;\n", .{ i, i });
    }
    try cfg_v0.appendSlice(a, "}\n");
    try cfg_v1.appendSlice(a, "}\n");
    try top_src.appendSlice(a, "}\n");

    try p.write("cfg.nix", cfg_v0.items);
    try p.write("top.nix", top_src.items);
    const source = try p.importSource(a, "top.nix");
    defer a.free(source);

    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();

        const out0 = try render(&ev, source);
        defer a.free(out0);
        const want0 = try renderFresh(source, 0);
        defer a.free(want0);
        try testing.expectEqualStrings(want0, out0);

        // Edit ONLY k0: the 99 readers of k1..k99 must be cut off.
        try p.write("cfg.nix", cfg_v1.items);
        _ = try ev.beginRevision();
        const out1 = try render(&ev, source);
        defer a.free(out1);
        const want1 = try renderFresh(source, 0);
        defer a.free(want1);
        try testing.expectEqualStrings(want1, out1);

        const st = ev.verifyStats();
        // Without key-projected slicing, editing k0 recomputes ~102 thunks (cfg + all 100 r_i).
        // With slicing, only import(cfg.nix), cfg, and r0 recompute (~3).
        try testing.expect(st.recomputed <= 6);
        try testing.expect(st.attr_cut_off >= 99);
    }

    // Part B: evalModules-shaped `config` fixpoint with 100 options; edit 1 option in one module.
    try p.write("m_edit.nix", "cfg: { k0 = 10; }");
    var m_rest: std.ArrayListUnmanaged(u8) = .empty;
    defer m_rest.deinit(a);
    try m_rest.appendSlice(a, "cfg: {\n");
    for (1..100) |i| {
        try m_rest.print(a, "  k{d} = {d};\n", .{ i, i });
    }
    try m_rest.appendSlice(a, "}\n");
    try p.write("m_rest.nix", m_rest.items);

    var mod_top: std.ArrayListUnmanaged(u8) = .empty;
    defer mod_top.deinit(a);
    try mod_top.appendSlice(a,
        \\let
        \\  mods = [ (import ./m_rest.nix) (import ./m_edit.nix) ];
        \\  config = builtins.foldl' (acc: m: acc // m config) { } mods;
        \\in {
        \\
    );
    for (0..100) |i| {
        try mod_top.print(a, "  out{d} = config.k{d} * 2;\n", .{ i, i });
    }
    try mod_top.appendSlice(a, "}\n");
    try p.write("mod_top.nix", mod_top.items);
    const mod_source = try p.importSource(a, "mod_top.nix");
    defer a.free(mod_source);

    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();

        const out0 = try render(&ev, mod_source);
        defer a.free(out0);
        const want0 = try renderFresh(mod_source, 0);
        defer a.free(want0);
        try testing.expectEqualStrings(want0, out0);

        try p.write("m_edit.nix", "cfg: { k0 = 42; }");
        _ = try ev.beginRevision();
        const out1 = try render(&ev, mod_source);
        defer a.free(out1);
        const want1 = try renderFresh(mod_source, 0);
        defer a.free(want1);
        try testing.expectEqualStrings(want1, out1);

        const st = ev.verifyStats();
        try testing.expect(st.recomputed <= 12);
        try testing.expect(st.attr_cut_off >= 99);
    }
}

test "incremental: key-projected slicing soundness across hasAttr, or-default, merge_attrs, type-change, attrNames, with, and footprint widening" {
    var p = try Project.init();
    defer p.deinit();
    const a = testing.allocator;

    // 1. hasAttr, or-default (static + nested + dynamic), whole-attrset (attrNames), mixed reader, aliased local, type change.
    try p.write("cfg.nix", "{ foo = 1; bar = 2; sub = { leaf = 10; other = 20; }; key = \"leaf\"; }");
    try p.write("top.nix",
        \\let
        \\  cfg = (x: import ./cfg.nix) 0;
        \\  sub = (x: cfg.sub) 0;
        \\  observeAndReturn = x: builtins.seq (builtins.attrNames x) x;
        \\in {
        \\  only_foo = cfg.foo;
        \\  has_foo = cfg ? foo;
        \\  has_opt = cfg ? opt;
        \\  or_opt = cfg.opt or "def";
        \\  nested_or = cfg.sub.leaf or "subdef";
        \\  dyn_or = cfg.sub.${cfg.key} or "dyndef";
        \\  sub_leaf = sub.leaf;
        \\  names = builtins.attrNames cfg;
        \\  mixed = [ cfg.foo (builtins.attrNames cfg) ];
        \\  aliased_local = let x = cfg; in (x ? foo) && (builtins.length (builtins.attrNames x) > 0);
        \\  via_fn = (observeAndReturn cfg) ? foo;
        \\  try_foo = (builtins.tryEval cfg.foo).success;
        \\}
    );
    const source = try p.importSource(a, "top.nix");
    defer a.free(source);

    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();

        const checkParity = struct {
            fn run(eng: *Engine, src: []const u8, allow_error: bool) !void {
                const got = try render(eng, src);
                defer testing.allocator.free(got);
                const want = try renderFresh(src, 0);
                defer testing.allocator.free(want);
                if (!allow_error) try testing.expect(!std.mem.startsWith(u8, want, "<error"));
                try testing.expectEqualStrings(want, got);
            }
        }.run;

        try checkParity(&ev, source, false);

        // Edit ONLY `bar` (same column width so `sub`'s source positions stay identical):
        // only_foo, has_foo, has_opt, or_opt, nested_or, dyn_or, sub_leaf, try_foo ALL cut off!
        try p.write("cfg.nix", "{ foo = 1; bar = 9; sub = { leaf = 10; other = 20; }; key = \"leaf\"; }");
        _ = try ev.beginRevision();
        try checkParity(&ev, source, false);
        const st1 = ev.verifyStats();
        try testing.expect(st1.attr_cut_off >= 8);

        // Add `opt` (keeping `foo` present so every field renders non-error) -> has_opt flips
        // false->true, or_opt flips "def"->"present", names & mixed & aliased_local update,
        // while `only_foo`, `has_foo`, `try_foo` still cut off!
        try p.write("cfg.nix", "{ foo = 1; bar = 9; opt = \"present\"; sub = { leaf = 10; other = 999; }; key = \"leaf\"; }");
        _ = try ev.beginRevision();
        try checkParity(&ev, source, false);
        try testing.expect(ev.verifyStats().attr_cut_off >= 4);

        // Remove `foo` -> `only_foo` fails with MissingAttribute (parity with fresh eval).
        try p.write("cfg.nix", "{ bar = 9; opt = \"present\"; sub = { leaf = 10; other = 999; }; key = \"leaf\"; }");
        _ = try ev.beginRevision();
        try checkParity(&ev, source, true);

        // Flip `cfg.sub` from attrset to int -> `sub_leaf` errors, matching fresh eval.
        try p.write("cfg.nix", "{ foo = 1; bar = 9; opt = \"present\"; sub = 42; key = \"leaf\"; }");
        _ = try ev.beginRevision();
        try checkParity(&ev, source, true);

        // Flip ENTIRE `cfg` from attrset to int -> ALL readers invalidate (TypeError parity).
        try p.write("cfg.nix", "123");
        _ = try ev.beginRevision();
        try checkParity(&ev, source, true);

        // Flip `cfg` back to attrset -> recovers cleanly!
        try p.write("cfg.nix", "{ foo = 7; bar = 8; sub = { leaf = 77; }; key = \"leaf\"; }");
        _ = try ev.beginRevision();
        try checkParity(&ev, source, false);

        // Add a new attribute `extra` while keeping `foo = 7` -> `names`, `mixed`, `aliased_local` MUST see `extra`,
        // while `only_foo`, `has_foo`, `has_opt`, `or_opt`, `try_foo` cut off!
        try p.write("cfg.nix", "{ foo = 7; bar = 8; extra = 1; sub = { leaf = 77; }; key = \"leaf\"; }");
        _ = try ev.beginRevision();
        try checkParity(&ev, source, false);
        try testing.expect(ev.verifyStats().attr_cut_off >= 5);
    }

    // 1b. Non-erroring attrset -> int -> attrset type flip & key removal observing EVERY field.
    {
        try p.write("tf_cfg.nix", "{ foo = 1; bar = 2; sub = { leaf = 10; }; }");
        try p.write("tf_top.nix",
            \\let cfg = (x: import ./tf_cfg.nix) 0; in {
            \\  has_foo = cfg ? foo;
            \\  or_foo = cfg.foo or 99;
            \\  nested_or = cfg.sub.leaf or (-1);
            \\  try_foo = (builtins.tryEval (cfg.foo or (throw "missing"))).success;
            \\}
        );
        const tf_src = try p.importSource(a, "tf_top.nix");
        defer a.free(tf_src);

        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();

        const checkTf = struct {
            fn run(eng: *Engine, src: []const u8, expected: []const u8) !void {
                const got = try render(eng, src);
                defer testing.allocator.free(got);
                const want = try renderFresh(src, 0);
                defer testing.allocator.free(want);
                try testing.expectEqualStrings(expected, want);
                try testing.expectEqualStrings(expected, got);
            }
        }.run;

        try checkTf(&ev, tf_src, "{ has_foo = true; nested_or = 10; or_foo = 1; try_foo = true; }");

        // Remove `foo` while keeping `sub` intact.
        try p.write("tf_cfg.nix", "{ bar = 2; sub = { leaf = 10; }; }");
        _ = try ev.beginRevision();
        try checkTf(&ev, tf_src, "{ has_foo = false; nested_or = 10; or_foo = 99; try_foo = false; }");

        // `foo` present but throws -> `or_foo` throws `<error NixThrow>`, matching fresh eval!
        try p.write("tf_cfg.nix", "{ foo = throw \"boom\"; bar = 2; sub = { leaf = 10; }; }");
        _ = try ev.beginRevision();
        try checkTf(&ev, tf_src, "<error NixThrow>");

        // Flip `sub` to an integer -> nested_or falls back to -1.
        try p.write("tf_cfg.nix", "{ foo = 5; bar = 2; sub = 42; }");
        _ = try ev.beginRevision();
        try checkTf(&ev, tf_src, "{ has_foo = true; nested_or = -1; or_foo = 5; try_foo = true; }");

        // Flip ENTIRE `cfg` from attrset to int -> ALL 4 projected readers MUST invalidate!
        try p.write("tf_cfg.nix", "123");
        _ = try ev.beginRevision();
        try checkTf(&ev, tf_src, "{ has_foo = false; nested_or = -1; or_foo = 99; try_foo = false; }");

        // Flip back from int to attrset -> ALL 4 recover!
        try p.write("tf_cfg.nix", "{ foo = 8; bar = 2; sub = { leaf = 88; }; }");
        _ = try ev.beginRevision();
        try checkTf(&ev, tf_src, "{ has_foo = true; nested_or = 88; or_foo = 8; try_foo = true; }");
    }

    // 2. Layered `merge_attrs` (`base // overlay` with > 64 keys so it stays layered).
    {
        var base_src: std.ArrayListUnmanaged(u8) = .empty;
        defer base_src.deinit(a);
        try base_src.appendSlice(a, "{\n");
        for (0..80) |i| try base_src.print(a, "  k{d} = {d};\n", .{ i, i });
        try base_src.appendSlice(a, "}\n");
        try p.write("base.nix", base_src.items);
        try p.write("overlay.nix", "{ k0 = 100; }");

        var m_top: std.ArrayListUnmanaged(u8) = .empty;
        defer m_top.deinit(a);
        try m_top.appendSlice(a, "let merged = (x: (import ./base.nix) // (import ./overlay.nix)) 0; in {\n");
        for (0..80) |i| try m_top.print(a, "  r{d} = merged.k{d} + 1;\n", .{ i, i });
        try m_top.appendSlice(a, "}\n");
        try p.write("merge_top.nix", m_top.items);
        const m_src = try p.importSource(a, "merge_top.nix");
        defer a.free(m_src);

        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();

        const out0 = try render(&ev, m_src);
        defer a.free(out0);
        const want0 = try renderFresh(m_src, 0);
        defer a.free(want0);
        try testing.expectEqualStrings(want0, out0);

        // Edit overlay k0: 79 readers of k1..k79 must cut off on layered merge_attrs!
        try p.write("overlay.nix", "{ k0 = 200; }");
        _ = try ev.beginRevision();
        const out1 = try render(&ev, m_src);
        defer a.free(out1);
        const want1 = try renderFresh(m_src, 0);
        defer a.free(want1);
        try testing.expectEqualStrings(want1, out1);
        try testing.expect(ev.verifyStats().recomputed <= 8);
        try testing.expect(ev.verifyStats().attr_cut_off >= 79);

        // Add overlay override for k5 (shadowing base.k5): k5 invalidates, other 79 cut off!
        try p.write("overlay.nix", "{ k0 = 200; k5 = 555; }");
        _ = try ev.beginRevision();
        const out2 = try render(&ev, m_src);
        defer a.free(out2);
        const want2 = try renderFresh(m_src, 0);
        defer a.free(want2);
        try testing.expectEqualStrings(want2, out2);
        try testing.expect(ev.verifyStats().recomputed <= 8);
        try testing.expect(ev.verifyStats().attr_cut_off >= 79);
    }

    // 3. `with` scope lookup: shadowing, unshadowing, unrelated edit cutoff, non-attrs error.
    {
        try p.write("inner.nix", "{ local_k = 1; unrelated = 10; }");
        try p.write("outer.nix", "{ target = \"from-outer\"; other = 20; }");
        try p.write("with_top.nix",
            \\let
            \\  inner = (x: import ./inner.nix) 0;
            \\  outer = (x: import ./outer.nix) 0;
            \\in {
            \\  a = with outer; with inner; target;
            \\  b = with outer; with inner; local_k;
            \\}
        );
        const w_src = try p.importSource(a, "with_top.nix");
        defer a.free(w_src);

        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();

        const out0 = try render(&ev, w_src);
        defer a.free(out0);
        try testing.expectEqualStrings("{ a = \"from-outer\"; b = 1; }", out0);

        // Edit unrelated key in inner: both `a` and `b` cut off!
        try p.write("inner.nix", "{ local_k = 1; unrelated = 999; }");
        _ = try ev.beginRevision();
        const out1 = try render(&ev, w_src);
        defer a.free(out1);
        try testing.expectEqualStrings("{ a = \"from-outer\"; b = 1; }", out1);
        try testing.expect(ev.verifyStats().attr_cut_off >= 2);
        try testing.expect(ev.verifyStats().recomputed <= 4);

        // Add `target` to inner: shadows outer, `a` MUST invalidate while `b` cuts off!
        try p.write("inner.nix", "{ local_k = 1; target = \"shadowed\"; unrelated = 999; }");
        _ = try ev.beginRevision();
        const out2 = try render(&ev, w_src);
        defer a.free(out2);
        try testing.expectEqualStrings("{ a = \"shadowed\"; b = 1; }", out2);

        // Remove `target` from inner: unshadows outer, `a` MUST revert!
        try p.write("inner.nix", "{ local_k = 1; unrelated = 999; }");
        _ = try ev.beginRevision();
        const out3 = try render(&ev, w_src);
        defer a.free(out3);
        try testing.expectEqualStrings("{ a = \"from-outer\"; b = 1; }", out3);

        // Change inner to non-attrs -> TypeError!
        try p.write("inner.nix", "42");
        _ = try ev.beginRevision();
        const out4 = try render(&ev, w_src);
        defer a.free(out4);
        const want4 = try renderFresh(w_src, 0);
        defer a.free(want4);
        try testing.expectEqualStrings(want4, out4);
    }

    // 4. Footprint widening through a cut-off projected reader:
    //    Rev 0: a.nix reads only itself -> `{ bar = 1; }`, `res` reads `a.foo or 0` -> `0`.
    //    Rev 1: a.nix now also reads b.nix (`1`), resolves to `{ bar = 2; }` -> `res` cuts off on `foo`
    //           but MUST inherit b.nix's footprint bit via `widenFootprints`!
    //    Rev 2: edit ONLY b.nix (`1` -> `2`) -> a.nix now has `{ foo = 99; bar = 2; }`.
    //           Forcing ONLY `res` directly MUST see `99` (proving `res` itself became suspect on b.nix)!
    {
        try p.write("b.nix", "1");
        try p.write("a.nix", "{ bar = 1; }");
        try p.write("fp_top.nix", "let a = (x: import ./a.nix) 0; in { res = a.foo or 0; keep = a.bar; }");
        const fp_src = try p.importSource(a, "fp_top.nix");
        defer a.free(fp_src);

        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();

        const res_name = try ev.intern.intern("res");
        const attrs0 = try ev.evaluate(fp_src);
        const r0 = try ev.forceValue(try ev.heap.getAttrValue(attrs0.asObjectId(), res_name));
        try testing.expectEqual(@as(i64, 0), r0.asInt());

        try p.write("a.nix", "let b = import ./b.nix; in if b == 1 then { bar = 2; } else { foo = 99; bar = 2; }");
        _ = try ev.beginRevision();
        const attrs1 = try ev.evaluate(fp_src);
        const r1 = try ev.forceValue(try ev.heap.getAttrValue(attrs1.asObjectId(), res_name));
        try testing.expectEqual(@as(i64, 0), r1.asInt());
        try testing.expect(ev.verifyStats().attr_cut_off >= 1);

        try p.write("b.nix", "2");
        _ = try ev.beginRevision();
        const attrs2 = try ev.evaluate(fp_src);
        const r2 = try ev.forceValue(try ev.heap.getAttrValue(attrs2.asObjectId(), res_name));
        try testing.expectEqual(@as(i64, 99), r2.asInt());
    }
}

test "image: key-projected edges persist across base image and delta sidecar round-trips" {
    var p = try Project.init();
    defer p.deinit();
    const a = testing.allocator;

    var cfg_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer cfg_buf.deinit(a);
    var top_src: std.ArrayListUnmanaged(u8) = .empty;
    defer top_src.deinit(a);

    try top_src.appendSlice(a, "let cfg = (x: import ./cfg.nix) 0; in {\n");
    for (0..80) |i| try top_src.print(a, "  r{d} = cfg.k{d} or (-1);\n", .{ i, i });
    try top_src.appendSlice(a, "}\n");
    try p.write("top.nix", top_src.items);

    const writeCfg = struct {
        fn run(proj: *Project, buf: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, k0: i64, k1: i64, omit_k2: bool) !void {
            buf.clearRetainingCapacity();
            try buf.appendSlice(alloc, "{\n");
            try buf.print(alloc, "  k0 = {d};\n", .{k0});
            try buf.print(alloc, "  k1 = {d};\n", .{k1});
            if (!omit_k2) try buf.appendSlice(alloc, "  k2 = 2;\n");
            for (3..80) |i| try buf.print(alloc, "  k{d} = {d};\n", .{ i, i });
            try buf.appendSlice(alloc, "}\n");
            try proj.write("cfg.nix", buf.items);
        }
    }.run;

    try writeCfg(&p, &cfg_buf, a, 0, 1, false);
    const source = try p.importSource(a, "top.nix");
    defer a.free(source);
    const image_path = try std.fs.path.join(a, &.{ p.root, "proj.img" });
    defer a.free(image_path);
    const delta_path = try std.fmt.allocPrint(a, "{s}.delta", .{image_path});
    defer a.free(delta_path);

    // 1. Cold eval -> save base image.
    {
        const out = try imageStep(source, image_path, 0, false);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expect(!std.mem.startsWith(u8, want, "<error"));
        try testing.expectEqualStrings(want, out);
    }
    const base_ino = (try std.Io.Dir.cwd().statFile(io, image_path, .{})).inode;
    const has_delta = deltaSavesSupported();

    // 2. Reload base image, edit k0 -> verify key-projected cutoff + save delta sidecar.
    try writeCfg(&p, &cfg_buf, a, 100, 1, false);
    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expect(!std.mem.startsWith(u8, want, "<error"));
        try testing.expectEqualStrings(want, out);
        const st = ev.verifyStats();
        try testing.expect(st.recomputed <= 6);
        try testing.expect(st.attr_cut_off >= 79);
        try ev.saveImage(image_path, source);
    }
    if (has_delta) {
        try testing.expectEqual(base_ino, (try std.Io.Dir.cwd().statFile(io, image_path, .{})).inode);
        _ = try std.Io.Dir.cwd().statFile(io, delta_path, .{});
    }

    // 3. Reload base + delta, edit k1 and remove k2 -> verify delta_readers preserved projections!
    try writeCfg(&p, &cfg_buf, a, 100, 200, true);
    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expect(!std.mem.startsWith(u8, want, "<error"));
        try testing.expectEqualStrings(want, out);
        const st = ev.verifyStats();
        try testing.expect(st.recomputed <= 8);
        try testing.expect(st.attr_cut_off >= 78);
        try ev.saveImage(image_path, source);
    }

    // 4. Reload base + delta, flip cfg.nix to non-attrs -> all 80 readers must fall back to -1!
    try p.write("cfg.nix", "999");
    {
        const out = try imageStep(source, image_path, 0, true);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expect(!std.mem.startsWith(u8, want, "<error"));
        try testing.expectEqualStrings(want, out);
    }
}

test "incremental: lazy MappedAttrs persists sparse slots across base+delta images and cuts off unchanged keys" {
    const a = testing.allocator;
    var p = try Project.init();
    defer p.deinit();

    // >64 keys so builtins.mapAttrs creates a lazy MappedAttrsObject in incremental mode.
    try p.write("top.nix",
        \\let
        \\  cfg = import ./cfg.nix;
        \\  mapped = builtins.mapAttrs (n: v:
        \\    builtins.trace "eval:${n}" (v * 10 + 1)
        \\  ) cfg;
        \\  composed = builtins.mapAttrs (_: v: v + 2) mapped;
        \\  sel = import ./sel.nix;
        \\  baseSum = composed.k0 + composed.k5 + (if sel.extra then composed.k10 else 0);
        \\  hasMissing = builtins.hasAttr "missing" composed;
        \\  nameCount = builtins.length (builtins.attrNames composed);
        \\  flatCheck = if sel.flatten then (builtins.removeAttrs composed [ "k1" ]).k5 else 0;
        \\in {
        \\  sum = baseSum + flatCheck;
        \\  count = nameCount;
        \\  hasMissing = hasMissing;
        \\}
    );
    try p.write("sel.nix", "{ extra = false; flatten = false; }");

    var cfg_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer cfg_buf.deinit(a);
    const writeCfg = struct {
        fn run(proj: *Project, buf: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v0: usize, v5: usize, add_k80: bool) !void {
            buf.clearRetainingCapacity();
            try buf.appendSlice(alloc, "{\n");
            try buf.print(alloc, "  k0 = {d};\n", .{v0});
            try buf.print(alloc, "  k5 = {d};\n", .{v5});
            for (1..80) |i| {
                if (i == 5) continue;
                try buf.print(alloc, "  k{d} = {d};\n", .{ i, i });
            }
            if (add_k80) try buf.appendSlice(alloc, "  k80 = 80;\n");
            try buf.appendSlice(alloc, "}\n");
            try proj.write("cfg.nix", buf.items);
        }
    }.run;

    try writeCfg(&p, &cfg_buf, a, 1, 5, false);
    const source = try p.importSource(a, "top.nix");
    defer a.free(source);
    const image_path = try std.fs.path.join(a, &.{ p.root, "mapped.img" });
    defer a.free(image_path);

    const TraceCount = struct {
        n: usize = 0,
        fn emit(raw: ?*anyopaque, _: effects_mod.Kind, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.n += 1;
        }
    };

    // 1. Cold eval -> only k0 and k5 are demanded (2 traces, NOT 80), then save base image.
    {
        var tc: TraceCount = .{};
        var ev = try Engine.init(a, .{ .worker_count = 4 });
        defer ev.deinit();
        ev.setFileIo(io);
        ev.setEffectSink(.{ .context = &tc, .emit_fn = TraceCount.emit });
        try ev.enableIncremental();
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expectEqualStrings(want, out);
        try testing.expectEqual(@as(usize, 2), tc.n);
        try ev.saveImage(image_path, source);
    }

    // 2. Reload base image with no edits -> persisted sparse slots serve k0/k5 cleanly.
    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        const rev = try ev.beginRevision();
        try testing.expectEqual(@as(usize, 0), rev.changed_inputs);
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expectEqualStrings(want, out);
    }

    // 3. Reload base image, project a brand-new key (k10) -> hydrates live slots and saves delta!
    try p.write("sel.nix", "{ extra = true; flatten = false; }");
    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expectEqualStrings(want, out);
        try ev.saveImage(image_path, source);
    }

    // 4. Reload base+delta, edit k0 AND add k80 -> exact parity, saves delta cleanly.
    try writeCfg(&p, &cfg_buf, a, 100, 5, true);
    {
        var ev = try Engine.init(a, .{ .worker_count = 4 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expectEqualStrings(want, out);
        try ev.saveImage(image_path, source);
    }

    // 5. Reload base+delta, trigger flatten (removeAttrs) -> preserves persisted k5 sharing!
    try p.write("sel.nix", "{ extra = true; flatten = true; }");
    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expectEqualStrings(want, out);
    }
}

test "incremental: topological cell elimination, pattern defaults, mapAttrs, and nested let prefix stay sound across edits" {
    const a = testing.allocator;
    var p = try Project.init();
    defer p.deinit();

    try p.write("cfg.nix", "{ n = 10; tag = \"v1\"; }");
    try p.write("top.nix",
        \\let
        \\  cfg = import ./cfg.nix;
        \\  mk = { base, doubled ? base * 2, label ? "${cfg.tag}-${toString doubled}" }: {
        \\    inherit doubled label;
        \\  };
        \\  r = rec {
        \\    out = mid + 1;
        \\    mid = cfg.n * 3;
        \\  };
        \\  mapped = builtins.mapAttrs (k: v: v + 1) { x = r.out; y = 100; };
        \\  nested = let f = z: let w = z + 5; in w * 2; in f r.out;
        \\  heavy = builtins.foldl' (acc: i: acc + i) 0 (builtins.genList (i: i + 1) 150);
        \\in {
        \\  info = mk { base = cfg.n; };
        \\  mx = mapped.x;
        \\  my = mapped.y;
        \\  nv = nested;
        \\  sum = heavy;
        \\}
    );

    const source = try p.importSource(a, "top.nix");
    defer a.free(source);

    var ev = try Engine.init(a, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setFileIo(std.testing.io);
    try ev.enableIncremental();

    const out1 = try render(&ev, source);
    defer a.free(out1);
    const want1 = try renderFresh(source, 0);
    defer a.free(want1);
    try testing.expectEqualStrings(want1, out1);

    // Edit cfg.nix: `info`, `mx`, `nv` must update cleanly to match fresh eval while
    // unaffected `heavy` / `my` avoid recomputation.
    try p.write("cfg.nix", "{ n = 20; tag = \"v2\"; }");
    _ = try ev.beginRevision();
    const out2 = try render(&ev, source);
    defer a.free(out2);
    const want2 = try renderFresh(source, 0);
    defer a.free(want2);
    try testing.expectEqualStrings(want2, out2);
    const st = ev.verifyStats();
    try testing.expect(st.recomputed < 40);
}

test "incremental: lazy MappedList and GenList persist sparse slots across base+delta images" {
    const a = testing.allocator;
    var p = try Project.init();
    defer p.deinit();

    try p.write("top.nix",
        \\let
        \\  cfg = import ./cfg.nix;
        \\  g = builtins.genList (i: builtins.trace "g:${toString i}" (i * 10 + cfg.bias)) 512;
        \\  m = builtins.map (x: x + 1) g;
        \\in {
        \\  len = builtins.length m;
        \\  e3 = builtins.elemAt m 3;
        \\  e7 = builtins.elemAt m 7;
        \\}
    );
    try p.write("cfg.nix", "{ bias = 5; }");

    const source = try p.importSource(a, "top.nix");
    defer a.free(source);
    const image_path = try std.fs.path.join(a, &.{ p.root, "vlist.img" });
    defer a.free(image_path);

    const TraceCount = struct {
        n: usize = 0,
        fn emit(raw: ?*anyopaque, _: effects_mod.Kind, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.n += 1;
        }
    };

    // 1. Cold eval + save base image: only indices 3 and 7 fire (2 traces, NOT 48).
    {
        var tc: TraceCount = .{};
        var ev = try Engine.init(a, .{ .worker_count = 4 });
        defer ev.deinit();
        ev.setFileIo(std.testing.io);
        ev.setEffectSink(.{ .context = &tc, .emit_fn = TraceCount.emit });
        try ev.enableIncremental();
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expectEqualStrings(want, out);
        try testing.expectEqual(@as(usize, 2), tc.n);
        try ev.saveImage(image_path, source);
    }

    // 2. Reload unchanged -> 0 traces, identical result.
    {
        var tc: TraceCount = .{};
        var ev = try Engine.init(a, .{ .worker_count = 4 });
        defer ev.deinit();
        ev.setFileIo(std.testing.io);
        ev.setEffectSink(.{ .context = &tc, .emit_fn = TraceCount.emit });
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        const rev = try ev.beginRevision();
        try testing.expectEqual(@as(usize, 0), rev.changed_inputs);
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expectEqualStrings(want, out);
        try testing.expectEqual(@as(usize, 0), tc.n);
    }

    // 3. Edit cfg.nix -> updates cleanly and matches fresh eval.
    try p.write("cfg.nix", "{ bias = 9; }");
    {
        var ev = try Engine.init(a, .{ .worker_count = 4 });
        defer ev.deinit();
        ev.setFileIo(std.testing.io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer a.free(out);
        const want = try renderFresh(source, 0);
        defer a.free(want);
        try testing.expectEqualStrings(want, out);
    }
}

test "incremental: arg_or_jump preserves nominal reuse and early cutoff on edited optional formals" {
    const a = testing.allocator;
    var p = try Project.init();
    defer p.deinit();

    // Models `nixpkgs/nixos/default.nix`: non-literal optional formals
    // (`configuration ? {}`, `extra ? []`) lower to `arg_or_jump`. Editing a
    // single field in the caller's `configuration` attrset must update the
    // optional-formal cell in place so `base` early-cutoffs and `heavy` is not
    // recomputed.
    try p.write("eval_cfg.nix",
        \\{ configuration ? {}, extra ? [] }:
        \\let
        \\  base = configuration.base;
        \\  heavy = builtins.foldl' (acc: x: acc + x) 0 (builtins.genList (i: i + base) 200);
        \\  host = configuration.hostName;
        \\in { inherit heavy host; extraLen = builtins.length extra; }
    );
    try p.write("top.nix",
        \\(import ./eval_cfg.nix) {
        \\  configuration = { base = 1; hostName = "alpha"; };
        \\}
    );

    const source = try p.importSource(a, "top.nix");
    defer a.free(source);
    const image_path = try std.fs.path.join(a, &.{ p.root, "arg_or_jump.img" });
    defer a.free(image_path);

    {
        const out = try imageStep(source, image_path, 0, false);
        defer a.free(out);
        try testing.expectEqualStrings("{ extraLen = 0; heavy = 20100; host = \"alpha\"; }", out);
    }

    try p.write("top.nix",
        \\(import ./eval_cfg.nix) {
        \\  configuration = { base = 1; hostName = "beta"; };
        \\}
    );
    {
        var ev = try Engine.init(a, .{ .worker_count = 0 });
        defer ev.deinit();
        ev.setFileIo(std.testing.io);
        try ev.enableIncremental();
        try testing.expectEqual(.loaded, try ev.loadImage(image_path, source));
        _ = try ev.beginRevision();
        const out = try render(&ev, source);
        defer a.free(out);
        try testing.expectEqualStrings("{ extraLen = 0; heavy = 20100; host = \"beta\"; }", out);
        const st = ev.verifyStats();
        try testing.expect(st.reused > 0);
        try testing.expect(st.cut_off > 0);
        try testing.expect(st.recomputed < 30);
    }
}
