//! `fix eval` — evaluate a Nix expression, file, or flake output and print it.

const std = @import("std");
const engine = @import("expr");
const progress_ui = @import("../progress.zig");
const args = @import("../args.zig");
const render = @import("../render.zig");
const setup = @import("../setup.zig");
const config_discovery = @import("../config_discovery.zig");
const eval_support = @import("../eval_support.zig");
const debugger = @import("../debugger.zig");
const trace_setup = @import("../trace_setup.zig");
const stats = @import("../stats.zig");

const Engine = engine.Engine;

pub const synopsis =
    \\usage: fix eval [options] [paths... | -E <expression>... | --flake <installable>...]
    \\
    \\evaluate Nix expressions, files, or flake outputs and print each value in
    \\input order.
    \\with no source, evaluates ./default.nix.
;

pub fn run(process: @import("../process_context.zig").ProcessContext, init: std.process.Init, args_iter: *std.process.Args.Iterator) !u8 {
    const allocator = process.allocator;
    var diag: args.Diag = .{};
    var options = args.parse(allocator, args_iter, null, .eval, &diag) catch |err| switch (err) {
        error.Help => {
            args.writeHelp(init.io, synopsis, .eval);
            return 0;
        },
        else => {
            render.usageError(init.io, init.environ_map, args.errorMessage(err), diag.offending, synopsis);
            return 2;
        },
    };
    defer options.deinit(allocator);

    // The debugger needs a deterministic pause point: one worker, no
    // speculative forcing racing ahead of the break.
    const worker_count = if (options.debugger) 1 else try setup.workerCount(&options);
    // Incremental images fork to save in the background and map file pages on
    // resume; explicit hugetlb uses MADV_DONTFORK (which unmaps pages in the
    // child), so keep hugetlb off in incremental mode.
    const memory_backing = setup.applyMemoryBacking(process, if (options.incremental) .off else options.hugetlb);
    var settings = try config_discovery.loadLocal(allocator, init, &options);
    config_discovery.fetchFlakeSettings(allocator, init, &options, &settings);
    defer settings.deinit();
    var ev = try Engine.init(allocator, setup.engineConfig(init, worker_count, memory_backing, &options));
    ev.setTransientChunkRegistration(process.exits_after_command and !options.debugger);
    var session = setup.Session.init(&ev);
    // `main` terminates the process immediately after this command returns.
    // Releasing a nixpkgs-sized heap node-by-node on that path only delays
    // exit; the kernel will reclaim it wholesale. Keep explicit teardown for
    // embedders/tests and for reports emitted by Engine.deinit().
    // Even on that fast path, Session drains the chunk-cache writer before it
    // releases the output sink borrowed by the evaluator.
    defer session.deinit(if (!process.exits_after_command or options.mem_report != null or options.gc_report or
        ev.letFloatCensusEnabled()) .full else .fast_exit);
    const term = try session.configure(init, &options, &settings);
    // Incremental tracking must see every read, so it starts before the first
    // evaluation.
    if (options.watch or options.incremental) try ev.enableIncremental();
    if (options.read_write_mode) {
        // Store writes are observable. Disable speculative forcing so helpers
        // cannot instantiate undemanded derivations, while keeping demand-driven
        // fan-out enabled for strictly walked lists and attrsets.
        ev.setParallelismToggles(true, options.disable_fanout);
        ev.enableReadWriteEvaluation();
    }

    var console: debugger.Console = undefined;
    defer if (options.debugger) console.deinit();
    if (options.debugger) {
        ev.setParallelismToggles(true, true);
        // Named chunks make the backtrace read like `pkgs.hello (chunk[0x2a])`.
        ev.setCaptureChunkNames(true);
        console = .{ .allocator = allocator, .io = init.io, .use_color = term.use_color };
        console.install(&ev);
    }

    var watch_arena = std.heap.ArenaAllocator.init(allocator);
    defer watch_arena.deinit();
    if (options.watch or options.incremental) try importFileSources(allocator, watch_arena.allocator(), init.io, &options);
    // `--incremental`: resume from the image a previous run of this same
    // evaluation saved. Loading happens before anything is evaluated; the
    // revision then re-arms whatever read a file that changed since.
    var image: ?Image = null;
    if (options.incremental) image = try Image.resume_(watch_arena.allocator(), init, &ev, &options);

    const input_plan = eval_support.InputPlan.init(&options, init.io);
    input_plan.validate(&ev) catch |err| {
        render.usageError(init.io, init.environ_map, args.errorMessage(err), null, synopsis);
        return 2;
    };
    const input_count = try input_plan.count();

    const timeline_source = if (input_count == 1)
        eval_support.sourceLabel(input_plan.selected(0).source_arg)
    else
        "multiple inputs";
    var progress = try progress_ui.Session.init(
        allocator,
        init.io,
        &ev,
        term,
        &options,
        timeline_source,
    );
    var ok = false;
    defer progress.deinit(ok);
    progress.install();

    var vm_trace = try trace_setup.setupVmTrace(allocator, init.io, term.use_color, &options);
    defer vm_trace.deinit(allocator);
    if (vm_trace.trace) |t| ev.setVmTrace(t);

    var thunks_setup = try trace_setup.setupThunkTrace(allocator, init.io, term.use_color, &ev, &options);
    defer thunks_setup.deinit(allocator);
    if (thunks_setup.trace) |t| ev.setThunkTrace(t);

    ok = try evaluateInputs(init, &ev, term, &options, input_plan, input_count);
    if (image) |img| img.save(init, &ev, options.verbose > 0);
    if (options.watch) return watch(init, &ev, term, &options, input_plan, input_count);
    vm_trace.finish();
    thunks_setup.finish();
    if (options.stats) stats.report(&ev);
    return if (ok) 0 else 1;
}

/// `--watch` evaluates a file source as `import <file>`, so the file's own
/// value is a memoized import entry: a revision then keeps every part of it
/// that read nothing changed, instead of re-running the whole root.
fn importFileSources(allocator: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, options: *args.Options) !void {
    // `options` owns its source list (freed with `allocator`); rewritten text
    // lives in `arena`.
    if (options.sources.items.len == 0) try options.sources.append(allocator, options.defaultSource());
    const cwd = try std.process.currentPathAlloc(io, arena);
    for (options.sources.items) |*source| switch (source.*) {
        .file => |path| if (fileish.classify(path) == .path) {
            const abs = try std.fs.path.resolve(arena, &.{ cwd, path });
            var text: std.ArrayListUnmanaged(u8) = .empty;
            try text.appendSlice(arena, "import (/. + \"");
            for (abs) |c| {
                if (c == '"' or c == '\\' or c == '$') try text.append(arena, '\\');
                try text.append(arena, c);
            }
            try text.appendSlice(arena, "\")");
            source.* = .{ .expr = text.items };
        },
        else => {},
    };
}

/// A `--incremental` run's heap image: where it lives and the identity of the
/// evaluation it captures.
const Image = struct {
    path: []const u8,
    key: []const u8,
    /// Resumed with no input changed: the evaluation recomputed nothing the
    /// image does not already hold, so it need not be rewritten.
    unchanged: bool,

    fn resume_(arena: std.mem.Allocator, init: std.process.Init, ev: *Engine, options: *const args.Options) !?Image {
        const key = try imageKey(arena, init, ev, options);
        const path = (try ev.imagePathFor(arena, key)) orelse {
            status(init.io, "incremental: no cache directory (set XDG_CACHE_HOME or HOME); evaluating from scratch", .{});
            return null;
        };
        const t0 = clock.monotonicNs();
        var unchanged = false;
        switch (try ev.loadImage(path, key)) {
            .absent => {},
            .mismatch => {
                // A load is validated (checksum, binary, key) before it touches
                // the engine; reaching here means the image disagreed with this
                // engine part-way. Drop it so the next run starts clean.
                std.Io.Dir.deleteFileAbsolute(init.io, path) catch {};
                return error.IncrementalImageMismatch;
            },
            .loaded => {
                const revision = try ev.beginRevision();
                unchanged = revision.changed_inputs == 0;
                if (options.verbose > 0) status(init.io, "incremental: resumed in {d:.1} ms; {d} changed input(s); {d} suspect", .{
                    @as(f64, @floatFromInt(clock.monotonicNs() - t0)) / 1e6,
                    revision.changed_inputs,
                    revision.suspect_thunks + revision.suspect_imports,
                });
            },
        }
        return .{ .path = path, .key = key, .unchanged = unchanged };
    }

    fn save(self: Image, init: std.process.Init, ev: *Engine, verbose: bool) void {
        if (self.unchanged) return;
        // Settling ends verification (its statistics are final after it).
        ev.settleRevision();
        if (verbose) status(init.io, "incremental: verified {f}", .{VerifySummary{ .stats = ev.verifyStats() }});
        const t0 = clock.monotonicNs();
        // This process exits next: a forked child writes the image, so the
        // result is not held up by it (the next run waits for the write).
        ev.saveImageMode(self.path, self.key, .detached) catch |err|
            return status(init.io, "incremental: could not save state: {s}", .{@errorName(err)});
        if (verbose) status(init.io, "incremental: saved in {d:.1} ms (written in the background)", .{@as(f64, @floatFromInt(clock.monotonicNs() - t0)) / 1e6});
    }
};

/// Everything that shapes what this evaluation computes, other than file
/// contents (those are inputs, re-checked on load): the sources, selectors
/// and arguments, working directory, search path, store, and language policy.
fn imageKey(arena: std.mem.Allocator, init: std.process.Init, ev: *Engine, options: *const args.Options) ![]const u8 {
    var key: std.ArrayListUnmanaged(u8) = .empty;
    const w = struct {
        fn field(list: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, tag: []const u8, text: []const u8) !void {
            try list.print(a, "{s}={d}:{s}\n", .{ tag, text.len, text });
        }
    }.field;
    try w(&key, arena, "cwd", try std.process.currentPathAlloc(init.io, arena));
    for (options.sources.items) |source| switch (source) {
        .expr => |t| try w(&key, arena, "expr", t),
        .file => |t| try w(&key, arena, "file", t),
        .flake => |t| try w(&key, arena, "flake", t),
    };
    for (options.attrs.items) |attr| try w(&key, arena, "attr", attr);
    for (options.arg_defs.items) |a| {
        try w(&key, arena, if (a.is_string) "argstr" else "arg", a.name);
        try w(&key, arena, "value", a.value);
    }
    try w(&key, arena, "nix_path", try ev.nixPathText(arena));
    try w(&key, arena, "store", ev.storeDir());
    try key.print(arena, "policy={x}\n", .{Engine.policyFingerprint(&ev.policy)});
    return key.items;
}

fn evaluateInputs(
    init: std.process.Init,
    ev: *Engine,
    term: setup.Terminal,
    options: *const args.Options,
    input_plan: eval_support.InputPlan,
    input_count: usize,
) !bool {
    if (input_count > 1 and !options.debugger and !options.incremental and !options.watch and ev.workerCount() > 1) {
        return evaluateInputsParallel(init, ev, term, options, input_plan, input_count);
    }
    var ok = true;
    for (0..input_count) |index| {
        var input = input_plan.load(ev, index) catch |err| {
            eval_support.reportInputReadError(init.io, term.use_color, input_count, index, err);
            ok = false;
            continue;
        };
        defer input.deinit(ev);
        // Let the debugger show snippets for synthesized expressions.
        if (options.debugger) ev.setDebugSource(input.source.slice());
        const input_ok = try eval_support.evaluateAndWrite(
            init.io,
            options.evaluationMode(),
            term.use_color,
            options.show_trace,
            ev,
            input.source,
            input.label(),
        );
        ok = input_ok and ok;
    }
    return ok;
}

/// Evaluate multiple independent CLI inputs concurrently on separate demand
/// fibers (`Engine.evaluatePathsParallel`), then emit results and failures in
/// deterministic command-line order.
fn evaluateInputsParallel(
    init: std.process.Init,
    ev: *Engine,
    term: setup.Terminal,
    options: *const args.Options,
    input_plan: eval_support.InputPlan,
    input_count: usize,
) !bool {
    const allocator = ev.hostAllocator();
    const Slot = struct {
        loaded: ?eval_support.LoadedInput = null,
        read_err: ?anyerror = null,
        value: ?@import("runtime").Value = null,
        failure_text: ?[]u8 = null,
        failure_err: ?anyerror = null,
    };

    const slots = try allocator.alloc(Slot, input_count);
    defer {
        for (slots) |*slot| {
            if (slot.loaded) |*loaded| loaded.deinit(ev);
            if (slot.failure_text) |text| allocator.free(text);
        }
        allocator.free(slots);
    }
    @memset(slots, .{});

    var parallel_inputs: std.ArrayListUnmanaged(Engine.ParallelInput) = .empty;
    defer parallel_inputs.deinit(allocator);
    try parallel_inputs.ensureTotalCapacity(allocator, input_count);
    var slot_indices: std.ArrayListUnmanaged(usize) = .empty;
    defer slot_indices.deinit(allocator);
    try slot_indices.ensureTotalCapacity(allocator, input_count);

    const mode = options.evaluationMode();
    const strict_in_parallel = mode.strict or mode.output == .json or mode.output == .xml;

    for (0..input_count) |index| {
        const loaded = input_plan.load(ev, index) catch |err| {
            slots[index].read_err = err;
            continue;
        };
        slots[index].loaded = loaded;
        parallel_inputs.appendAssumeCapacity(.{
            .source = loaded.source.slice(),
            .base_path = loaded.source.base_path,
            .source_path = loaded.source.abs_path,
            .strict = strict_in_parallel,
        });
        slot_indices.appendAssumeCapacity(index);
    }

    if (parallel_inputs.items.len > 0) {
        const SinkCtx = struct {
            allocator: std.mem.Allocator,
            ev: *Engine,
            slots: []Slot,
            slot_indices: []const usize,
            use_color: bool,
            show_trace: bool,
            mu: @import("base").sync.SpinMutex = .{},

            fn complete(raw: *anyopaque, pindex: usize, value: ?@import("runtime").Value, failure: ?Engine.ParallelFailure) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                const slot_idx = self.slot_indices[pindex];
                if (failure) |f| {
                    self.mu.lock();
                    defer self.mu.unlock();
                    const src = self.slots[slot_idx].loaded.?.source.slice();
                    self.slots[slot_idx].failure_text = render.captureEvalFailure(
                        self.allocator,
                        self.use_color,
                        self.show_trace,
                        self.ev,
                        src,
                        f,
                    ) catch null;
                    self.slots[slot_idx].failure_err = f.err;
                    return;
                }
                self.slots[slot_idx].value = value;
            }
        };
        var ctx: SinkCtx = .{
            .allocator = allocator,
            .ev = ev,
            .slots = slots,
            .slot_indices = slot_indices.items,
            .use_color = term.use_color,
            .show_trace = options.show_trace,
        };
        ev.evaluatePathsParallel(parallel_inputs.items, .{ .context = &ctx, .complete_fn = SinkCtx.complete });
    }

    ev.setValueColor(term.use_color);
    var write_mode = mode;
    write_mode.strict = false;
    var ok = true;
    var last_source: ?[]const u8 = null;
    for (slots, 0..) |slot, index| {
        if (slot.read_err) |err| {
            eval_support.reportInputReadError(init.io, term.use_color, input_count, index, err);
            ok = false;
            continue;
        }
        const source_slice = slot.loaded.?.source.slice();
        last_source = source_slice;
        if (slot.failure_err) |err| {
            if (slot.failure_text) |text| {
                var stderr_buffer: [4096]u8 = undefined;
                var stderr = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
                stderr.interface.writeAll(text) catch {};
                stderr.interface.flush() catch {};
            } else {
                try render.evaluationError(init.io, term.use_color, options.show_trace, ev, source_slice, err);
            }
            ok = false;
            continue;
        }
        eval_support.writeResult(init.io, write_mode, ev, slot.value.?) catch |err| {
            try render.evaluationError(init.io, term.use_color, options.show_trace, ev, source_slice, err);
            ok = false;
            continue;
        };
    }
    if (last_source) |src| {
        try render.evalDiagnostics(init.io, term.use_color, ev, src);
    }
    return ok;
}

/// `--watch`: poll the inputs the evaluation read; on any change, start a new
/// revision (invalidating only what read the changed inputs) and re-evaluate.
/// Runs until interrupted.
fn watch(
    init: std.process.Init,
    ev: *Engine,
    term: setup.Terminal,
    options: *const args.Options,
    input_plan: eval_support.InputPlan,
    input_count: usize,
) !u8 {
    const poll = std.Io.Duration.fromMilliseconds(200);
    status(init.io, "watching {d} input(s); edit one to re-evaluate", .{ev.incrementalInputCount()});
    while (true) {
        init.io.sleep(poll, .awake) catch {};
        const t0 = clock.monotonicNs();
        const revision = ev.beginRevision() catch |err| {
            status(init.io, "revision failed: {s}", .{@errorName(err)});
            continue;
        };
        if (revision.changed_inputs == 0) continue;
        status(init.io, "revision {d}: {d} input(s) changed; {d} suspect", .{
            revision.revision,
            revision.changed_inputs,
            revision.suspect_thunks + revision.suspect_imports,
        });
        const ok = try evaluateInputs(init, ev, term, options, input_plan, input_count);
        const ms = @as(f64, @floatFromInt(clock.monotonicNs() - t0)) / 1e6;
        status(init.io, "re-evaluated in {d:.1} ms{s}; verified {f}", .{ ms, if (ok) "" else " (with errors)", VerifySummary{ .stats = ev.verifyStats() } });
    }
}

/// "G kept, R recomputed (C to an equal value), U not needed".
pub const VerifySummary = struct {
    stats: Engine.VerifyStats,

    pub fn format(self: VerifySummary, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v = self.stats;
        try w.print("{d} kept, {d} recomputed ({d} to an equal value), {d} not needed; {d} reused, {d} updated in place", .{ v.green, v.recomputed, v.cut_off, v.unvisited, v.reused, v.updated });
    }
};

fn status(io: std.Io, comptime format: []const u8, format_args: anytype) void {
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
    stderr.interface.print("fix: " ++ format ++ "\n", format_args) catch {};
    stderr.interface.flush() catch {};
}

const clock = @import("base").clock;
const fileish = @import("../fileish.zig");
