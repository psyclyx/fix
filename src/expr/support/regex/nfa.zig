//! Thompson/Pike NFA instruction set, AST-to-NFA compiler, and static analyses.
//!
//! Compiles a parsed ERE AST into a flat, immutable instruction slice (`[]const Inst`)
//! for the DFAs and the leftmost-start search, plus:
//! - Byte equivalence classes (`byte_classes: [256]u8`) to compress DFA alphabets
//! - Precomputed empty-match flags for all 4 `(at_start, at_end)` anchor contexts
//! - Leading literal prefix and first-byte acceleration metadata

const std = @import("std");
const parser = @import("parser.zig");

pub const no_pc: u16 = std.math.maxInt(u16);
// Capacity limits of this engine. A pattern over one is `error.RegexTooLarge`
// (Nix's "memory limit exceeded"), though libstdc++ may still accept it: its
// own limit, which the parser enforces, is 100000 NFA states.
pub const max_insts: usize = 65000;
pub const max_ast_depth: u16 = 16384;
pub const max_nullable_loops: usize = 256;

pub const ByteSet = struct {
    words: [4]u64 = .{ 0, 0, 0, 0 },

    pub const all: ByteSet = .{ .words = .{
        std.math.maxInt(u64),
        std.math.maxInt(u64),
        std.math.maxInt(u64),
        std.math.maxInt(u64),
    } };

    pub inline fn set(self: *ByteSet, byte: u8) void {
        self.words[byte >> 6] |= @as(u64, 1) << @as(u6, @truncate(byte));
    }

    pub inline fn contains(self: ByteSet, byte: u8) bool {
        return (self.words[byte >> 6] & (@as(u64, 1) << @as(u6, @truncate(byte)))) != 0;
    }

    pub fn unionWith(self: *ByteSet, other: ByteSet) void {
        for (&self.words, other.words) |*dst, src| dst.* |= src;
    }

    pub fn count(self: ByteSet) u16 {
        var total: u16 = 0;
        for (self.words) |w| total += @popCount(w);
        return total;
    }

    pub fn isEmpty(self: ByteSet) bool {
        return (self.words[0] | self.words[1] | self.words[2] | self.words[3]) == 0;
    }

    pub fn extractBytes(self: ByteSet, out: []u8) usize {
        var n: usize = 0;
        for (self.words, 0..) |w_init, wi| {
            var w = w_init;
            while (w != 0) {
                const bit: u6 = @intCast(@ctz(w));
                if (n < out.len) out[n] = @intCast((wi << 6) | bit);
                n += 1;
                w &= w - 1;
            }
        }
        return n;
    }
};

/// The bytes a bracket expression matches (`parser.matchesClass` for every byte).
pub fn classByteSet(class: parser.CharClass) ByteSet {
    var set: ByteSet = .{};
    for (class.items) |item| {
        switch (item.tag) {
            .char => set.set(item.char),
            .range => {
                // Ends compare as signed `char`s.
                var c: i16 = @as(i8, @bitCast(item.range_start));
                const last: i16 = @as(i8, @bitCast(item.range_end));
                while (c <= last) : (c += 1) set.set(@bitCast(@as(i8, @intCast(c))));
            },
            .posix => for (0..256) |b| {
                if (parser.matchesPosixClass(item.posix, @intCast(b))) set.set(@intCast(b));
            },
            .equiv => {
                set.set(item.char);
                set.set(std.ascii.toUpper(item.char));
            },
        }
    }
    if (class.negated) {
        for (&set.words) |*w| w.* = ~w.*;
    }
    return set;
}

test "classByteSet agrees with matchesClass" {
    const cases = [_][]const u8{ "[a-z]", "[^a]", "[\xf0-a]", "[[:alpha:]0-9_]", "[^[:space:]]", "[[=a=]x]", "[]-a]" };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    for (cases) |source| {
        const parsed = try parser.parse(arena_state.allocator(), source);
        const class = parsed.root.class;
        const set = classByteSet(class);
        for (0..256) |b| try std.testing.expectEqual(parser.matchesClass(class, @intCast(b)), set.contains(@intCast(b)));
    }
}

pub const InstTag = enum(u8) {
    literal,
    dot,
    char_class,
    anchor_start,
    anchor_end,
    save,
    jmp,
    split_repeat,
    split_alt,
    loop_mark_first,
    loop_mark_nonempty,
    loop_check,
    match,
};

pub const Inst = struct {
    tag: InstTag,
    /// Operand: byte for `.literal`, class index for `.char_class`,
    /// capture slot for `.save`, nullable-loop id for `.loop_*`,
    /// dense byte-state index for `.literal`/`.dot`/`.char_class` is in `byte_state_of`.
    data: u16 = 0,
    /// Primary target PC for `.jmp`, `.split_*`, `.loop_check` (or `no_pc`).
    out: u16 = no_pc,
    /// Secondary target PC for `.split_*`, `.loop_check`.
    out1: u16 = no_pc,

    pub inline fn isByteConsuming(self: Inst) bool {
        return switch (self.tag) {
            .literal, .dot, .char_class => true,
            else => false,
        };
    }

    pub inline fn matchesByte(self: Inst, classes: []const ByteSet, byte: u8) bool {
        return switch (self.tag) {
            .literal => byte == @as(u8, @truncate(self.data)),
            .dot => true,
            .char_class => classes[self.data].contains(byte),
            else => unreachable,
        };
    }
};

pub const FirstByteAccel = union(enum) {
    none,
    single: u8,
    pair: [2]u8,
    triple: [3]u8,
    bitset: ByteSet,
};

pub const CompiledNfa = struct {
    insts: []const Inst,
    char_classes: []const ByteSet,
    /// Maps instruction PC -> dense byte-state ID `[0..num_byte_states)` (or `no_pc`).
    inst_to_byte_state: []const u16,
    /// Maps dense byte-state ID -> instruction PC.
    byte_state_to_inst: []const u16,
    num_byte_states: u16,
    num_nullable_loops: u16,
    capture_count: usize,
    /// Equivalence class index `[0..num_classes)` for every byte value `0..255`.
    byte_classes: [256]u8,
    /// Representative byte for each equivalence class `[0..num_classes)`.
    class_rep: []const u8,
    num_classes: u16,
    /// Required literal prefix for every match (empty if none).
    literal_prefix: []const u8,
    /// First-byte filter for unanchored `find` at `pos > 0` (`start_mid`).
    first_byte_accel: FirstByteAccel,
    /// Precomputed 0-length match truth table indexed by
    /// `(@as(u2, @intFromBool(at_start)) << 1) | @intFromBool(at_end)`.
    empty_match: [4]bool,
    /// True when pattern contains any `^` anchor.
    has_start_anchor: bool,
    /// True when no match (empty or non-empty) can start at `pos > 0`.
    must_start_at_zero: bool,
    /// True when an alternation has trailing context (or, with
    /// `num_nullable_loops`, a loop can iterate empty): paths may compete,
    /// so the `OnePassDfa` is not built and captures come from
    /// `backtrack.zig`.
    needs_posix_disambig: bool,

    pub inline fn matchesEmpty(self: *const CompiledNfa, at_start: bool, at_end: bool) bool {
        const idx: u2 = (@as(u2, @intFromBool(at_start)) << 1) | @as(u2, @intFromBool(at_end));
        return self.empty_match[idx];
    }
};

pub fn compile(
    out_alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    root: *const parser.Node,
    capture_count: usize,
) !CompiledNfa {
    var compiler = Compiler{
        .scratch = scratch,
    };
    try compiler.compileNode(root, 2);
    try compiler.emit(.{ .tag = .match });

    const insts = try out_alloc.dupe(Inst, compiler.insts.items);
    const char_classes = try out_alloc.dupe(ByteSet, compiler.char_classes.items);

    const inst_to_byte_state = try out_alloc.alloc(u16, insts.len);
    var byte_state_pcs: std.ArrayListUnmanaged(u16) = .empty;
    for (insts, 0..) |inst, pc| {
        if (inst.isByteConsuming()) {
            const sid: u16 = @intCast(byte_state_pcs.items.len);
            inst_to_byte_state[pc] = sid;
            try byte_state_pcs.append(scratch, @intCast(pc));
        } else {
            inst_to_byte_state[pc] = no_pc;
        }
    }
    const byte_state_to_inst = try out_alloc.dupe(u16, byte_state_pcs.items);

    // Byte equivalence classes via partition refinement.
    const eq = computeByteClasses(insts, char_classes);
    const class_rep = try out_alloc.dupe(u8, eq.reps[0..eq.num_classes]);

    // Extract required literal prefix (independent of source lifetime).
    var prefix_buf: std.ArrayListUnmanaged(u8) = .empty;
    try extractLiteralPrefix(scratch, root, &prefix_buf);
    const literal_prefix = try out_alloc.dupe(u8, prefix_buf.items);

    // Precompute empty-match truth table & start_mid reachability.
    var empty_match: [4]bool = .{ false, false, false, false };
    for (0..4) |idx| {
        const at_start = (idx & 2) != 0;
        const at_end = (idx & 1) != 0;
        empty_match[idx] = try canReachMatchEmpty(scratch, insts, at_start, at_end);
    }

    const start_mid_info = try analyzeStartMid(scratch, insts, char_classes);
    const must_start_at_zero = !start_mid_info.has_byte_states and !empty_match[0] and !empty_match[1];
    const first_byte_accel = classifyFirstBytes(start_mid_info.first_bytes, start_mid_info.has_byte_states);
    const needs_posix_disambig = compiler.next_nullable_loop > 0 or needsPosixDisambig(root, false);

    return .{
        .insts = insts,
        .char_classes = char_classes,
        .inst_to_byte_state = inst_to_byte_state,
        .byte_state_to_inst = byte_state_to_inst,
        .num_byte_states = @intCast(byte_state_to_inst.len),
        .num_nullable_loops = compiler.next_nullable_loop,
        .capture_count = capture_count,
        .byte_classes = eq.byte_classes,
        .class_rep = class_rep,
        .num_classes = eq.num_classes,
        .literal_prefix = literal_prefix,
        .first_byte_accel = first_byte_accel,
        .empty_match = empty_match,
        .has_start_anchor = compiler.has_start_anchor,
        .must_start_at_zero = must_start_at_zero,
        .needs_posix_disambig = needs_posix_disambig,
    };
}

const Compiler = struct {
    scratch: std.mem.Allocator,
    insts: std.ArrayListUnmanaged(Inst) = .empty,
    char_classes: std.ArrayListUnmanaged(ByteSet) = .empty,
    next_nullable_loop: u16 = 0,
    has_start_anchor: bool = false,

    fn currentPc(self: *const Compiler) !u16 {
        if (self.insts.items.len >= max_insts) return error.RegexTooLarge;
        return @intCast(self.insts.items.len);
    }

    fn emit(self: *Compiler, inst: Inst) !void {
        if (self.insts.items.len >= max_insts) return error.RegexTooLarge;
        try self.insts.append(self.scratch, inst);
    }

    fn emitPlaceholder(self: *Compiler, inst: Inst) !u16 {
        const pc = try self.currentPc();
        try self.emit(inst);
        return pc;
    }

    fn allocNullableLoop(self: *Compiler) !u16 {
        if (self.next_nullable_loop >= max_nullable_loops) return error.RegexTooLarge;
        const id = self.next_nullable_loop;
        self.next_nullable_loop += 1;
        return id;
    }

    fn internCharClass(self: *Compiler, class: parser.CharClass) !u16 {
        const set = classByteSet(class);
        for (self.char_classes.items, 0..) |existing, idx| {
            if (std.mem.eql(u64, &existing.words, &set.words)) return @intCast(idx);
        }
        const idx: u16 = @intCast(self.char_classes.items.len);
        try self.char_classes.append(self.scratch, set);
        return idx;
    }

    fn compileNode(self: *Compiler, node: *const parser.Node, depth: u16) anyerror!void {
        if (depth >= max_ast_depth) return error.RegexTooLarge;
        switch (node.tag) {
            .empty => {},
            .literal => try self.emit(.{ .tag = .literal, .data = node.literal }),
            .dot => try self.emit(.{ .tag = .dot }),
            .char_class => {
                const class_id = try self.internCharClass(node.class);
                try self.emit(.{ .tag = .char_class, .data = class_id });
            },
            .anchor_start => {
                self.has_start_anchor = true;
                try self.emit(.{ .tag = .anchor_start });
            },
            .anchor_end => try self.emit(.{ .tag = .anchor_end }),
            .sequence => {
                for (node.children) |child| try self.compileNode(child, depth + 1);
            },
            .group => {
                const open_slot = std.math.cast(u16, node.group_index * 2) orelse return error.RegexTooLarge;
                const close_slot = std.math.cast(u16, node.group_index * 2 + 1) orelse return error.RegexTooLarge;
                try self.emit(.{ .tag = .save, .data = open_slot });
                try self.compileNode(node.child.?, depth + 1);
                try self.emit(.{ .tag = .save, .data = close_slot });
            },
            .alternate => try self.compileAlternate(node.children, depth),
            .repeat => try self.compileRepeat(node.child.?, node.repeat, depth),
        }
    }

    fn compileAlternate(self: *Compiler, branches: []const *parser.Node, depth: u16) anyerror!void {
        std.debug.assert(branches.len >= 2);
        var branch_end_jmps: std.ArrayListUnmanaged(u16) = .empty;
        defer branch_end_jmps.deinit(self.scratch);

        for (branches[0 .. branches.len - 1]) |branch| {
            const split_pc = try self.emitPlaceholder(.{
                .tag = .split_alt,
            });
            const branch_start = try self.currentPc();
            try self.compileNode(branch, depth + 1);
            const jmp_pc = try self.emitPlaceholder(.{
                .tag = .jmp,
            });
            try branch_end_jmps.append(self.scratch, jmp_pc);
            const next_pc = try self.currentPc();
            self.insts.items[split_pc].out = branch_start;
            self.insts.items[split_pc].out1 = next_pc;
        }
        try self.compileNode(branches[branches.len - 1], depth + 1);

        // Single exit node shared by every branch.
        const end_pc = try self.currentPc();
        for (branch_end_jmps.items) |jmp_pc| {
            self.insts.items[jmp_pc].out = end_pc;
        }
        try self.emit(.{
            .tag = .jmp,
            .out = end_pc + 1,
        });
    }

    fn compileRepeat(self: *Compiler, child: *const parser.Node, rep: parser.Repeat, depth: u16) anyerror!void {
        if (rep.max) |max| {
            if (max == 0) return;
        }
        // Guard against absurd interval bounds before allocating instruction lists.
        if (rep.min > max_insts) return error.RegexTooLarge;
        if (rep.max) |max| {
            if (max > max_insts) return error.RegexTooLarge;
        }

        const nullable = isNullable(child);
        if (!nullable) {
            try self.compileNonNullableRepeat(child, rep, depth);
        } else {
            try self.compileNullableRepeat(child, rep, depth);
        }
    }

    fn compileNonNullableRepeat(self: *Compiler, child: *const parser.Node, rep: parser.Repeat, depth: u16) anyerror!void {
        // Mandatory prefix copies: `min` times (or `min - 1` when unbounded `+` tail follows).
        const unbounded = rep.max == null;
        if (unbounded) {
            if (rep.min == 0) {
                // `child*`
                const split_pc = try self.emitPlaceholder(.{ .tag = .split_repeat });
                const body_pc = try self.currentPc();
                try self.compileNode(child, depth + 1);
                try self.emit(.{ .tag = .jmp, .out = split_pc });
                const exit_pc = try self.currentPc();
                self.insts.items[split_pc].out = body_pc;
                self.insts.items[split_pc].out1 = exit_pc;
                try self.emit(.{ .tag = .jmp, .out = exit_pc + 1 });
            } else {
                // `child{min,}` = `min - 1` mandatory copies + `child+`
                for (0..rep.min - 1) |_| {
                    try self.compileNode(child, depth + 1);
                }
                const body_pc = try self.currentPc();
                try self.compileNode(child, depth + 1);
                const split_pc = try self.emitPlaceholder(.{ .tag = .split_repeat });
                const exit_pc = try self.currentPc();
                self.insts.items[split_pc].out = body_pc;
                self.insts.items[split_pc].out1 = exit_pc;
                try self.emit(.{ .tag = .jmp, .out = exit_pc + 1 });
            }
            return;
        }

        const max = rep.max.?;
        for (0..rep.min) |_| {
            try self.compileNode(child, depth + 1);
        }
        const optional = max - rep.min;
        if (optional == 0) return;

        var exit_splits: std.ArrayListUnmanaged(u16) = .empty;
        defer exit_splits.deinit(self.scratch);
        for (0..optional) |_| {
            const split_pc = try self.emitPlaceholder(.{ .tag = .split_repeat });
            const body_pc = try self.currentPc();
            self.insts.items[split_pc].out = body_pc;
            try exit_splits.append(self.scratch, split_pc);
            try self.compileNode(child, depth + 1);
        }
        const exit_pc = try self.currentPc();
        for (exit_splits.items) |split_pc| {
            self.insts.items[split_pc].out1 = exit_pc;
        }
        try self.emit(.{ .tag = .jmp, .out = exit_pc + 1 });
    }

    fn compileNullableRepeat(self: *Compiler, child: *const parser.Node, rep: parser.Repeat, depth: u16) anyerror!void {
        const unbounded = rep.max == null;
        if (unbounded) {
            const loop_id = try self.allocNullableLoop();
            if (rep.min == 0) {
                // `child*` (nullable body):
                // - count == 0: `L_first` permits 1 empty match then exits; non-empty loops via `L_again`.
                // - count >= 1: `L_again` requires >= 1 byte consumed.
                const init_split = try self.emitPlaceholder(.{ .tag = .split_repeat });
                const first_pc = try self.currentPc();
                try self.emit(.{ .tag = .loop_mark_first, .data = loop_id });
                const jmp_body = try self.emitPlaceholder(.{ .tag = .jmp });
                const again_pc = try self.currentPc();
                try self.emit(.{ .tag = .loop_mark_nonempty, .data = loop_id });
                const body_pc = try self.currentPc();
                self.insts.items[jmp_body].out = body_pc;
                try self.compileNode(child, depth + 1);
                const check_pc = try self.emitPlaceholder(.{
                    .tag = .loop_check,
                    .data = loop_id,
                    .out = again_pc,
                });
                const exit_pc = try self.currentPc();
                self.insts.items[init_split].out = first_pc;
                self.insts.items[init_split].out1 = exit_pc;
                self.insts.items[check_pc].out1 = exit_pc;
                try self.emit(.{ .tag = .jmp, .out = exit_pc + 1 });
            } else if (rep.min == 1) {
                // `child+` (nullable body): mandatory first iteration (may be empty -> exits immediately).
                try self.emit(.{ .tag = .loop_mark_first, .data = loop_id });
                const jmp_body = try self.emitPlaceholder(.{ .tag = .jmp });
                const again_pc = try self.currentPc();
                try self.emit(.{ .tag = .loop_mark_nonempty, .data = loop_id });
                const body_pc = try self.currentPc();
                self.insts.items[jmp_body].out = body_pc;
                try self.compileNode(child, depth + 1);
                const check_pc = try self.emitPlaceholder(.{
                    .tag = .loop_check,
                    .data = loop_id,
                    .out = again_pc,
                });
                const exit_pc = try self.currentPc();
                self.insts.items[check_pc].out1 = exit_pc;
                try self.emit(.{ .tag = .jmp, .out = exit_pc + 1 });
            } else {
                // `child{min,}` (min >= 2): `min` mandatory copies, then non-empty `*` tail.
                for (0..rep.min) |_| {
                    try self.compileNode(child, depth + 1);
                }
                const tail_split = try self.emitPlaceholder(.{ .tag = .split_repeat });
                const again_pc = try self.currentPc();
                try self.emit(.{ .tag = .loop_mark_nonempty, .data = loop_id });
                try self.compileNode(child, depth + 1);
                const check_pc = try self.emitPlaceholder(.{
                    .tag = .loop_check,
                    .data = loop_id,
                    .out = again_pc,
                });
                const exit_pc = try self.currentPc();
                self.insts.items[tail_split].out = again_pc;
                self.insts.items[tail_split].out1 = exit_pc;
                self.insts.items[check_pc].out1 = exit_pc;
                try self.emit(.{ .tag = .jmp, .out = exit_pc + 1 });
            }
            return;
        }

        // Bounded nullable repeat `{min, max}` with `max >= 1`.
        const max = rep.max.?;
        if (rep.min == 0 and max == 1) {
            // `child?`: single optional copy (empty match still preferred over skip).
            const split_pc = try self.emitPlaceholder(.{ .tag = .split_repeat });
            const body_pc = try self.currentPc();
            try self.compileNode(child, depth + 1);
            const exit_pc = try self.currentPc();
            self.insts.items[split_pc].out = body_pc;
            self.insts.items[split_pc].out1 = exit_pc;
            try self.emit(.{ .tag = .jmp, .out = exit_pc + 1 });
            return;
        }

        if (rep.min == max) {
            for (0..rep.min) |_| {
                try self.compileNode(child, depth + 1);
            }
            return;
        }

        const loop_id = try self.allocNullableLoop();
        var exit_checks: std.ArrayListUnmanaged(u16) = .empty;
        defer exit_checks.deinit(self.scratch);
        var exit_splits: std.ArrayListUnmanaged(u16) = .empty;
        defer exit_splits.deinit(self.scratch);

        if (rep.min == 0) {
            // `{0, max}` (`max >= 2`): first copy allows 1 empty match (jumping to exit);
            // remaining `max - 1` copies require >= 1 byte consumed.
            const init_split = try self.emitPlaceholder(.{ .tag = .split_repeat });
            const first_pc = try self.currentPc();
            self.insts.items[init_split].out = first_pc;
            try exit_splits.append(self.scratch, init_split);

            try self.emit(.{ .tag = .loop_mark_first, .data = loop_id });
            try self.compileNode(child, depth + 1);
            var prev_check = try self.emitPlaceholder(.{
                .tag = .loop_check,
                .data = loop_id,
            });
            try exit_checks.append(self.scratch, prev_check);

            for (1..max) |copy_idx| {
                const copy_pc = try self.currentPc();
                self.insts.items[prev_check].out = copy_pc;
                try self.emit(.{ .tag = .loop_mark_nonempty, .data = loop_id });
                try self.compileNode(child, depth + 1);
                prev_check = try self.emitPlaceholder(.{
                    .tag = .loop_check,
                    .data = loop_id,
                    .out = no_pc,
                });
                try exit_checks.append(self.scratch, prev_check);
                if (copy_idx + 1 == max) break;
            }
        } else {
            // `{min, max}` with `1 <= min < max`: `min` mandatory copies, then `max - min` non-empty optional copies.
            for (0..rep.min) |_| {
                try self.compileNode(child, depth + 1);
            }
            const optional = max - rep.min;
            for (0..optional) |opt_idx| {
                const split_pc = try self.emitPlaceholder(.{ .tag = .split_repeat });
                const copy_pc = try self.currentPc();
                self.insts.items[split_pc].out = copy_pc;
                try exit_splits.append(self.scratch, split_pc);

                try self.emit(.{ .tag = .loop_mark_nonempty, .data = loop_id });
                try self.compileNode(child, depth + 1);
                const check_pc = try self.emitPlaceholder(.{
                    .tag = .loop_check,
                    .data = loop_id,
                    .out = no_pc,
                });
                if (opt_idx + 1 < optional) {
                    // Non-empty pass continues into the next optional split (not exit).
                    self.insts.items[check_pc].out1 = try self.currentPc();
                } else {
                    try exit_checks.append(self.scratch, check_pc);
                }
            }
        }

        const exit_pc = try self.currentPc();
        for (exit_splits.items) |split_pc| self.insts.items[split_pc].out1 = exit_pc;
        for (exit_checks.items) |check_pc| self.insts.items[check_pc].out1 = exit_pc;
        try self.emit(.{ .tag = .jmp, .out = exit_pc + 1 });
    }
};

fn isNullable(node: *const parser.Node) bool {
    return switch (node.tag) {
        .empty, .anchor_start, .anchor_end => true,
        .literal, .dot, .char_class => false,
        .group => isNullable(node.child.?),
        .sequence => {
            for (node.children) |child| {
                if (!isNullable(child)) return false;
            }
            return true;
        },
        .alternate => {
            for (node.children) |child| {
                if (isNullable(child)) return true;
            }
            return false;
        },
        .repeat => node.repeat.min == 0 or (node.repeat.max != null and node.repeat.max.? == 0) or isNullable(node.child.?),
    };
}

fn canConsumeBytes(node: *const parser.Node) bool {
    return switch (node.tag) {
        .empty, .anchor_start, .anchor_end => false,
        .literal, .dot, .char_class => true,
        .group => canConsumeBytes(node.child.?),
        .sequence, .alternate => {
            for (node.children) |child| {
                if (canConsumeBytes(child)) return true;
            }
            return false;
        },
        .repeat => (node.repeat.max == null or node.repeat.max.? > 0) and canConsumeBytes(node.child.?),
    };
}

/// Returns true if any `alternate` subexpression can have variable-length
/// competition (followed by byte-consuming items in an enclosing sequence or
/// multi-iteration repetition), where several paths can compete for one match.
fn needsPosixDisambig(node: *const parser.Node, has_following: bool) bool {
    return switch (node.tag) {
        .empty, .literal, .dot, .char_class, .anchor_start, .anchor_end => false,
        .group => needsPosixDisambig(node.child.?, has_following),
        .alternate => {
            if (has_following) return true;
            for (node.children) |child| {
                if (needsPosixDisambig(child, false)) return true;
            }
            return false;
        },
        .sequence => {
            var trailing_consumes = has_following;
            var i = node.children.len;
            while (i > 0) {
                i -= 1;
                const child = node.children[i];
                if (needsPosixDisambig(child, trailing_consumes)) return true;
                if (canConsumeBytes(child)) trailing_consumes = true;
            }
            return false;
        },
        .repeat => {
            if (node.repeat.max != null and node.repeat.max.? == 0) return false;
            const multi = node.repeat.max == null or node.repeat.max.? > 1;
            return needsPosixDisambig(node.child.?, has_following or multi);
        },
    };
}

fn extractLiteralPrefix(allocator: std.mem.Allocator, node: *const parser.Node, out: *std.ArrayListUnmanaged(u8)) !void {
    switch (node.tag) {
        .literal => try out.append(allocator, node.literal),
        .group => try extractLiteralPrefix(allocator, node.child.?, out),
        .sequence => {
            for (node.children) |child| {
                switch (child.tag) {
                    .literal => try out.append(allocator, child.literal),
                    .empty => {},
                    .anchor_start => if (out.items.len > 0) break,
                    .group => {
                        const before = out.items.len;
                        const complete = try extractCompleteLiteral(allocator, child.child.?, out);
                        if (!complete) {
                            if (out.items.len == before) try extractLiteralPrefix(allocator, child.child.?, out);
                            break;
                        }
                    },
                    else => {
                        try extractLiteralPrefix(allocator, child, out);
                        break;
                    },
                }
            }
        },
        else => {},
    }
}

fn extractCompleteLiteral(allocator: std.mem.Allocator, node: *const parser.Node, out: *std.ArrayListUnmanaged(u8)) !bool {
    switch (node.tag) {
        .empty => return true,
        .literal => {
            try out.append(allocator, node.literal);
            return true;
        },
        .group => return extractCompleteLiteral(allocator, node.child.?, out),
        .sequence => {
            for (node.children) |child| {
                if (!try extractCompleteLiteral(allocator, child, out)) return false;
            }
            return true;
        },
        else => return false,
    }
}

const ByteClassesResult = struct {
    byte_classes: [256]u8,
    reps: [256]u8,
    num_classes: u16,
};

fn computeByteClasses(insts: []const Inst, char_classes: []const ByteSet) ByteClassesResult {
    var class_of: [256]u8 = @splat(0);
    var num_classes: u16 = 1;

    for (insts) |inst| {
        switch (inst.tag) {
            .literal => {
                var set: ByteSet = .{};
                set.set(@truncate(inst.data));
                refinePartition(&class_of, &num_classes, set);
            },
            .char_class => refinePartition(&class_of, &num_classes, char_classes[inst.data]),
            else => {},
        }
        if (num_classes == 256) break;
    }

    var reps: [256]u8 = @splat(0);
    var seen: [256]bool = @splat(false);
    for (0..256) |b| {
        const cls = class_of[b];
        if (!seen[cls]) {
            seen[cls] = true;
            reps[cls] = @intCast(b);
        }
    }

    return .{
        .byte_classes = class_of,
        .reps = reps,
        .num_classes = num_classes,
    };
}

fn refinePartition(class_of: *[256]u8, num_classes: *u16, set: ByteSet) void {
    var has_in: [256]bool = @splat(false);
    var has_out: [256]bool = @splat(false);
    for (0..256) |b| {
        const cls = class_of[b];
        if (set.contains(@intCast(b))) {
            has_in[cls] = true;
        } else {
            has_out[cls] = true;
        }
    }

    var remap: [256]u8 = undefined;
    var split_any = false;
    const old_count: usize = num_classes.*;
    for (0..old_count) |cls| {
        if (has_in[cls] and has_out[cls]) {
            remap[cls] = @intCast(num_classes.*);
            num_classes.* += 1;
            split_any = true;
        } else {
            remap[cls] = @intCast(cls);
        }
    }
    if (!split_any) return;

    for (0..256) |b| {
        if (set.contains(@intCast(b))) {
            class_of[b] = remap[class_of[b]];
        }
    }
}

fn canReachMatchEmpty(
    scratch: std.mem.Allocator,
    insts: []const Inst,
    at_start: bool,
    at_end: bool,
) !bool {
    const visited = try scratch.alloc(bool, insts.len);
    @memset(visited, false);
    var stack: std.ArrayListUnmanaged(u16) = .empty;
    try stack.append(scratch, 0);

    while (stack.items.len > 0) {
        const pc = stack.pop().?;
        if (pc >= insts.len or visited[pc]) continue;
        visited[pc] = true;
        const inst = insts[pc];
        switch (inst.tag) {
            .match => return true,
            .literal, .dot, .char_class => {},
            .anchor_start => if (at_start) try stack.append(scratch, pc + 1),
            .anchor_end => if (at_end) try stack.append(scratch, pc + 1),
            .save, .loop_mark_first, .loop_mark_nonempty => try stack.append(scratch, pc + 1),
            .jmp => if (inst.out != no_pc) try stack.append(scratch, inst.out),
            .split_repeat, .split_alt => {
                if (inst.out1 != no_pc) try stack.append(scratch, inst.out1);
                if (inst.out != no_pc) try stack.append(scratch, inst.out);
            },
            .loop_check => {
                if (inst.out1 != no_pc) try stack.append(scratch, inst.out1);
                if (inst.out != no_pc) try stack.append(scratch, inst.out);
            },
        }
    }
    return false;
}

const StartMidInfo = struct {
    first_bytes: ByteSet,
    has_byte_states: bool,
};

fn analyzeStartMid(
    scratch: std.mem.Allocator,
    insts: []const Inst,
    char_classes: []const ByteSet,
) !StartMidInfo {
    const visited = try scratch.alloc(bool, insts.len);
    @memset(visited, false);
    var stack: std.ArrayListUnmanaged(u16) = .empty;
    try stack.append(scratch, 0);

    var first_bytes: ByteSet = .{};
    var has_byte_states = false;

    while (stack.items.len > 0) {
        const pc = stack.pop().?;
        if (pc >= insts.len or visited[pc]) continue;
        visited[pc] = true;
        const inst = insts[pc];
        switch (inst.tag) {
            .literal => {
                has_byte_states = true;
                first_bytes.set(@truncate(inst.data));
            },
            .dot => {
                has_byte_states = true;
                first_bytes = ByteSet.all;
            },
            .char_class => {
                has_byte_states = true;
                first_bytes.unionWith(char_classes[inst.data]);
            },
            .anchor_start, .anchor_end, .match => {},
            .save, .loop_mark_first, .loop_mark_nonempty => try stack.append(scratch, pc + 1),
            .jmp => if (inst.out != no_pc) try stack.append(scratch, inst.out),
            .split_repeat, .split_alt, .loop_check => {
                if (inst.out1 != no_pc) try stack.append(scratch, inst.out1);
                if (inst.out != no_pc) try stack.append(scratch, inst.out);
            },
        }
    }
    return .{ .first_bytes = first_bytes, .has_byte_states = has_byte_states };
}

fn classifyFirstBytes(set: ByteSet, has_byte_states: bool) FirstByteAccel {
    if (!has_byte_states) return .none;
    const n = set.count();
    if (n == 0 or n == 256) return .none;
    var buf: [3]u8 = undefined;
    if (n == 1) {
        _ = set.extractBytes(buf[0..1]);
        return .{ .single = buf[0] };
    }
    if (n == 2) {
        _ = set.extractBytes(buf[0..2]);
        return .{ .pair = .{ buf[0], buf[1] } };
    }
    if (n == 3) {
        _ = set.extractBytes(buf[0..3]);
        return .{ .triple = buf };
    }
    return .{ .bitset = set };
}
