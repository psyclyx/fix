//! Linear-time unanchored leftmost-start NFA search.
//!
//! `findSpan` simulates the NFA from every start position at once and keeps,
//! per byte state, the earliest start that reaches it: O(|NFA| * n). It finds
//! where the leftmost match begins when the pattern exceeds the DFA state
//! cap or when `SearchDfa` cannot resolve the start itself. (Captures and
//! `find`'s match ends come from `backtrack.zig`.)

const std = @import("std");
const nfa = @import("nfa.zig");

pub const no_offset: usize = std.math.maxInt(usize);

/// Stack-resident capacities (sized conservatively for bounded evaluator fiber stacks).
const stack_byte_states: usize = 128;
const stack_inst_words: usize = 8; // up to 512 NFA instructions on stack

pub const Span = struct {
    start: usize,
    end: usize,
};

/// Strictly linear-time O(|NFA| * n) leftmost-longest unanchored span search on `text[search_start..]`.
/// Used when the pattern exceeded the DFA state cap or when `SearchDfa` needs exact leftmost disambiguation.
pub fn findSpan(
    allocator: std.mem.Allocator,
    compiled: *const nfa.CompiledNfa,
    text: []const u8,
    search_start: usize,
) !?Span {
    const num_bs: usize = compiled.num_byte_states;
    const insts = compiled.insts;
    const num_insts = insts.len;

    var stack_curr_bs: [stack_byte_states]u16 = undefined;
    var stack_next_bs: [stack_byte_states]u16 = undefined;
    var stack_curr_start: [stack_byte_states]usize = undefined;
    var stack_next_start: [stack_byte_states]usize = undefined;
    var stack_vis: [stack_inst_words]u64 = undefined;

    const curr_bs = if (num_bs <= stack_byte_states) stack_curr_bs[0..num_bs] else try allocator.alloc(u16, num_bs);
    defer if (num_bs > stack_byte_states) allocator.free(curr_bs);
    const next_bs = if (num_bs <= stack_byte_states) stack_next_bs[0..num_bs] else try allocator.alloc(u16, num_bs);
    defer if (num_bs > stack_byte_states) allocator.free(next_bs);
    const curr_start = if (num_bs <= stack_byte_states) stack_curr_start[0..num_bs] else try allocator.alloc(usize, num_bs);
    defer if (num_bs > stack_byte_states) allocator.free(curr_start);
    const next_start = if (num_bs <= stack_byte_states) stack_next_start[0..num_bs] else try allocator.alloc(usize, num_bs);
    defer if (num_bs > stack_byte_states) allocator.free(next_start);

    const vis_words = (num_insts + 63) / 64;
    const vis = if (vis_words <= stack_inst_words) stack_vis[0..vis_words] else try allocator.alloc(u64, vis_words);
    defer if (vis_words > stack_inst_words) allocator.free(vis);

    var work_stack: std.ArrayListUnmanaged(u16) = .empty;
    defer work_stack.deinit(allocator);

    @memset(curr_start, no_offset);
    @memset(next_start, no_offset);
    var curr_len: usize = 0;
    var next_len: usize = 0;

    var best_start: ?usize = null;
    var best_end: usize = 0;

    const addClosure = struct {
        fn run(
            alloc: std.mem.Allocator,
            comp: *const nfa.CompiledNfa,
            seed_pc: u16,
            thread_start: usize,
            at_start: bool,
            at_end: bool,
            vis_buf: []u64,
            stack: *std.ArrayListUnmanaged(u16),
            dst_list: []u16,
            dst_len: *usize,
            dst_starts: []usize,
        ) !bool {
            @memset(vis_buf, 0);
            stack.clearRetainingCapacity();
            try stack.append(alloc, seed_pc);
            var matched = false;
            const ins = comp.insts;
            const i2bs = comp.inst_to_byte_state;

            while (stack.items.len > 0) {
                const pc = stack.pop().?;
                if (pc >= ins.len) continue;
                const w = pc >> 6;
                const mask = @as(u64, 1) << @as(u6, @truncate(pc));
                if ((vis_buf[w] & mask) != 0) continue;
                vis_buf[w] |= mask;

                const inst = ins[pc];
                switch (inst.tag) {
                    .match => matched = true,
                    .literal, .dot, .char_class => {
                        const bs = i2bs[pc];
                        if (dst_starts[bs] == no_offset) {
                            dst_starts[bs] = thread_start;
                            dst_list[dst_len.*] = bs;
                            dst_len.* += 1;
                        } else if (thread_start < dst_starts[bs]) {
                            dst_starts[bs] = thread_start;
                        }
                    },
                    .anchor_start => if (at_start) try stack.append(alloc, pc + 1),
                    .anchor_end => if (at_end) try stack.append(alloc, pc + 1),
                    .save, .loop_mark_first, .loop_mark_nonempty => try stack.append(alloc, pc + 1),
                    .jmp => if (inst.out != nfa.no_pc) try stack.append(alloc, inst.out),
                    .split_repeat, .split_alt, .loop_check => {
                        if (inst.out1 != nfa.no_pc) try stack.append(alloc, inst.out1);
                        if (inst.out != nfa.no_pc) try stack.append(alloc, inst.out);
                    },
                }
            }
            return matched;
        }
    }.run;

    var pos = search_start;
    while (pos <= text.len) : (pos += 1) {
        const at_start = pos == 0;
        const at_end = pos == text.len;

        if (best_start == null) {
            if (try addClosure(allocator, compiled, 0, pos, at_start, at_end, vis, &work_stack, curr_bs, &curr_len, curr_start)) {
                best_start = pos;
                best_end = pos;
            }
        }

        if (pos == text.len) break;
        if (curr_len == 0) {
            if (best_start != null) break;
            continue;
        }

        const c = text[pos];
        const next_at_end = (pos + 1 == text.len);
        next_len = 0;

        for (curr_bs[0..curr_len]) |bs| {
            const t_start = curr_start[bs];
            curr_start[bs] = no_offset;
            if (best_start) |bs_best| {
                if (t_start > bs_best) continue;
            }
            const pc = compiled.byte_state_to_inst[bs];
            if (!insts[pc].matchesByte(compiled.char_classes, c)) continue;

            if (try addClosure(allocator, compiled, pc + 1, t_start, false, next_at_end, vis, &work_stack, next_bs, &next_len, next_start)) {
                if (best_start == null or t_start < best_start.? or (t_start == best_start.? and pos + 1 > best_end)) {
                    best_start = t_start;
                    best_end = pos + 1;
                }
            }
        }

        for (next_bs[0..next_len], 0..) |bs, idx| {
            curr_bs[idx] = bs;
            curr_start[bs] = next_start[bs];
            next_start[bs] = no_offset;
        }
        curr_len = next_len;
        if (curr_len == 0 and best_start != null) break;
    }

    if (best_start) |s| return .{ .start = s, .end = best_end };
    return null;
}
