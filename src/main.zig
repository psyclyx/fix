//! fix — blazing fast Nix evaluator CLI entry point.

const std = @import("std");
const builtin = @import("builtin");
const base = @import("base");
const cli = @import("cli");
const process_support = @import("process_support");
const commands = cli.commands;
const command_match = cli.command_match;
const command_meta = cli.command_meta;

const ArgsIterator = std.process.Args.Iterator;
const Subcommand = struct {
    meta: command_meta.Command,
    run: commands.Runner,
};

const subcommand_count = blk: {
    var count = 0;
    for (command_meta.table) |command| {
        if (command_meta.enabled(command.kind)) count += 1;
    }
    break :blk count;
};

const subcommands = blk: {
    var result: [subcommand_count]Subcommand = undefined;
    var index = 0;
    for (command_meta.table) |command| {
        if (command_meta.enabled(command.kind)) {
            result[index] = .{ .meta = command, .run = commands.runner(command.kind) };
            index += 1;
        }
    }
    break :blk result;
};

const subcommand_names = blk: {
    var names: [subcommands.len][]const u8 = undefined;
    for (subcommands, 0..) |subcommand, index| names[index] = subcommand.meta.name;
    break :blk names;
};

fn writeTopUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll("usage: fix <command> [options]\n\ncommands:\n");
    inline for (subcommands) |c| {
        try writer.print("  {s:<12} {s}\n", .{ c.meta.name, c.meta.summary });
    }
    try writer.writeAll("\nrun `fix <command> -h` for command-specific help; `fix --version` prints the version.\n");
}

fn printTopUsage(io: std.Io) void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    writeTopUsage(&stdout.interface) catch return;
    stdout.interface.flush() catch {};
}

pub fn main(init: std.process.Init) !void {
    base.env.seed(init.minimal.environ);
    // Debug builds retain allocator diagnostics without capturing a stack on
    // every allocation, which would serialize evaluation on the unwind path.
    var debug_gpa: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    defer _ = debug_gpa.deinit();
    // Release builds attribute large mappings for `--mem-report` and back
    // them with explicit huge pages when `--hugetlb` engages. The small-object
    // backing is chosen here rather than taken from `init.gpa`: without libc,
    // `std.start` hands ReleaseSafe builds a leak-reporting DebugAllocator.
    const release_gpa = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    var large = process_support.LargeAllocator.init(release_gpa);
    const allocator = if (comptime builtin.mode == .debug) debug_gpa.allocator() else large.allocator();
    const process: cli.ProcessContext = .{
        .allocator = allocator,
        .memory_backing = large.hugePolicy(),
        .exits_after_command = true,
    };

    var args_iter = try init.minimal.args.iterateAllocator(allocator);
    defer args_iter.deinit();

    _ = args_iter.next(); // argv[0]

    // A subcommand is required. Missing/unknown commands are a usage error:
    // print to stderr and exit nonzero (2). `-h`/`--help` prints to stdout and
    // exits 0 (POSIX).
    const command = args_iter.next() orelse {
        usageFailure(init, "missing command", .{});
    };

    if (cli.presentation.isHelpFlag(command)) {
        printTopUsage(init.io);
        std.process.exit(0);
    }

    if (std.mem.eql(u8, command, "--version")) {
        var buffer: [128]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
        stdout.interface.print("{s}\n", .{cli.version_line}) catch {};
        stdout.interface.flush() catch {};
        std.process.exit(0);
    }

    const subcommand = switch (command_match.resolve(&subcommand_names, command)) {
        .match => |index| &subcommands[index],
        .ambiguous => {
            var candidate_buffer: [512]u8 = undefined;
            var candidates = std.Io.Writer.fixed(&candidate_buffer);
            for (subcommands) |candidate| {
                if (std.mem.startsWith(u8, candidate.meta.name, command))
                    candidates.print(" {s}", .{candidate.meta.name}) catch {};
            }
            usageFailure(init, "ambiguous command '{s}' (could be:{s})", .{ command, candidates.buffered() });
        },
        .none => {
            usageFailure(init, "unknown command '{s}'", .{command});
        },
    };
    std.process.exit(runSubcommand(subcommand, process, init, &args_iter));
}

/// Report a top-level usage error with the shared colored `error:` label,
/// follow with the command list, and exit 2.
fn usageFailure(init: std.process.Init, comptime format: []const u8, format_args: anytype) noreturn {
    const use_color = cli.presentation.colorDepth(.auto, init.io, init.environ_map).enabled();
    failure: {
        var stderr_buffer: [4096]u8 = undefined;
        var stderr = cli.presentation.lockStderr(init.io, &stderr_buffer) catch break :failure;
        defer stderr.deinit();
        cli.render.messageErrorTo(stderr.writer(), use_color, format, format_args) catch break :failure;
        stderr.writer().writeByte('\n') catch break :failure;
        writeTopUsage(stderr.writer()) catch break :failure;
        stderr.flush() catch {};
    }
    std.process.exit(2);
}

fn runSubcommand(subcommand: *const Subcommand, process: cli.ProcessContext, init: std.process.Init, args_iter: *ArgsIterator) u8 {
    return subcommand.run(process, init, args_iter) catch |err| {
        // `error.ConfigError` (e.g. a bad nix.conf include) already printed
        // its own message; don't double-report.
        if (err != error.ConfigError) {
            const use_color = cli.presentation.colorDepth(.auto, init.io, init.environ_map).enabled();
            cli.render.caughtError(init.io, use_color, err, "", .{});
        }
        return 1;
    };
}
