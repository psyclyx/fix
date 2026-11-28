//! Linear-time POSIX ERE leftmost-longest Pike VMs and unanchored Leftmost-Start NFA.
//!
//! Capture extraction dispatches between two linear-time VMs based on static AST analysis:
//! 1. `FastPikeVm` (`!needs_posix_disambig`): Classic priority-ordered Pike VM with a
//!    generation-stamped `vis_gen` table (zero `@memset` per byte, strictly O(|NFA|)
//!    total work per byte across all active threads, tiny ~2 KB stack frame with no
//!    full-struct zeroing). Provably identical to exact POSIX leftmost-longest whenever
//!    no alternation has trailing variable-length context and no nullable loops exist.
//! 2. `PosixPikeVm` (`needs_posix_disambig`): Exact Okui-Suzuki AST-depth precedence
//!    Pike VM (`Rel{ pending_depth, a_wins }`) for full POSIX leftmost-longest submatch
//!    disambiguation on alternations with trailing context (`(a|ab)(bc|c)`, `(a|aa|aaa)*`)
//!    and nullable repetitions (`(a*)*`, `(|a)*`).
//! 3. `findSpan`: Strictly O(|NFA| * n) leftmost-longest unanchored span finder used when
//!    a pattern exceeds the DFA state cap or when `SearchDfa` needs exact leftmost resolution.

const std = @import("std");
const nfa = @import("nfa.zig");

pub const no_offset: usize = std.math.maxInt(usize);
const no_slot: u16 = std.math.maxInt(u16);

/// Stack-resident capacities (sized conservatively for bounded evaluator fiber stacks).
const stack_active: usize = 16;
const stack_slots_total: usize = 128;
const stack_byte_states: usize = 128;
const stack_insts: usize = 256;
const stack_inst_words: usize = 8; // up to 512 NFA instructions on stack
const stack_dfs_frames: usize = 64;
const stack_undo_entries: usize = 64;

pub const Span = struct {
    start: usize,
    end: usize,
};

/// Run the appropriate linear-time POSIX leftmost-longest Pike VM on `text[start..end]`
/// and populate `out_slots` (`2 * capture_count` entries, `no_offset` for unmatched groups).
pub fn matchSpanCaptures(
    allocator: std.mem.Allocator,
    compiled: *const nfa.CompiledNfa,
    text: []const u8,
    start: usize,
    end: usize,
    out_slots: []usize,
) !bool {
    const slot_count = compiled.capture_count * 2;
    std.debug.assert(out_slots.len == slot_count);

    if (!compiled.needs_posix_disambig) {
        if (text.len < std.math.maxInt(u32)) {
            if (slot_count <= 2) return runSmallFast(2, allocator, compiled, text, start, end, out_slots);
            if (slot_count <= 4) return runSmallFast(4, allocator, compiled, text, start, end, out_slots);
            if (slot_count <= 8) return runSmallFast(8, allocator, compiled, text, start, end, out_slots);
            var vm: FastVm(u32) = undefined;
            try vm.initInPlace(allocator, compiled, text, slot_count);
            defer vm.deinit();
            return vm.run(start, end, out_slots);
        }
        var vm: FastVm(usize) = undefined;
        try vm.initInPlace(allocator, compiled, text, slot_count);
        defer vm.deinit();
        return vm.run(start, end, out_slots);
    }

    var vm: PosixPikeVm = undefined;
    try vm.initInPlace(allocator, compiled, text, slot_count);
    defer vm.deinit();
    return vm.run(start, end, out_slots);
}

// ============================================================================
// 1. Fast priority-ordered Pike VM (`!needs_posix_disambig`)
// ============================================================================

/// Fixed-width register-friendly specialization for patterns with <= 4 capture groups
/// (`N` in `{2, 4, 8}` u32 slots). Eliminates `memcpyFast` calls, `work_slots`, and
/// `undo_log` completely; cold heap-spill paths are outlined (`noinline`) so the hot
/// step loop stays completely register-allocated.
fn runSmallFast(
    comptime N: usize,
    allocator: std.mem.Allocator,
    compiled: *const nfa.CompiledNfa,
    text: []const u8,
    start: usize,
    end: usize,
    out_slots: []usize,
) !bool {
    const no32: u32 = std.math.maxInt(u32);
    const Slots = [N]u32;
    const Thread = struct {
        pc: u16,
        slots: Slots,
    };

    const Vm = struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        insts: []const nfa.Inst,
        char_classes: []const nfa.ByteSet,

        curr: []Thread,
        next: []Thread,
        vis: []u16,
        frames: []Thread,
        heap_threads: []Thread,
        heap_vis: []u16,
        heap_frames: []Thread,

        gen: u16,
        curr_len: usize,
        next_len: usize,

        stack_curr: [stack_active]Thread,
        stack_next: [stack_active]Thread,
        stack_vis: [stack_insts]u16,
        stack_frames: [stack_dfs_frames]Thread,

        noinline fn growThreads(self: *Self) !void {
            @branchHint(.cold);
            const new_cap = self.curr.len * 2;
            const buf = try self.allocator.alloc(Thread, new_cap * 2);
            @memcpy(buf[0..self.curr_len], self.curr[0..self.curr_len]);
            @memcpy(buf[new_cap .. new_cap + self.next_len], self.next[0..self.next_len]);
            if (self.heap_threads.len > 0) self.allocator.free(self.heap_threads);
            self.heap_threads = buf;
            self.curr = buf[0..new_cap];
            self.next = buf[new_cap .. new_cap * 2];
        }

        noinline fn growFrames(self: *Self, used: usize) !void {
            @branchHint(.cold);
            const new_cap = self.frames.len * 2;
            const buf = try self.allocator.alloc(Thread, new_cap);
            @memcpy(buf[0..used], self.frames[0..used]);
            if (self.heap_frames.len > 0) self.allocator.free(self.heap_frames);
            self.heap_frames = buf;
            self.frames = buf;
        }

        inline fn writeOut(out: []usize, slots: Slots) void {
            for (out, 0..) |*dst, idx| {
                const v = slots[idx];
                dst.* = if (v == no32) no_offset else @intCast(v);
            }
        }

        inline fn addClosure(
            self: *Self,
            seed_pc: u16,
            seed_slots: Slots,
            pos32: u32,
            at_start: bool,
            at_end: bool,
            want_match: bool,
            out: []usize,
        ) !bool {
            const ins = self.insts;
            const vis = self.vis;
            const cur_gen = self.gen;

            var frame_len: usize = 0;
            var pc = seed_pc;
            var slots = seed_slots;

            while (true) {
                step: while (pc < ins.len) {
                    if (vis[pc] == cur_gen) break :step;
                    vis[pc] = cur_gen;

                    const inst = ins[pc];
                    switch (inst.tag) {
                        .literal, .dot, .char_class => {
                            if (!want_match) {
                                if (self.next_len >= self.next.len) try self.growThreads();
                                self.next[self.next_len] = .{ .pc = pc, .slots = slots };
                                self.next_len += 1;
                            }
                            break :step;
                        },
                        .match => {
                            if (want_match) {
                                writeOut(out, slots);
                                return true;
                            }
                            break :step;
                        },
                        .anchor_start => {
                            if (!at_start) break :step;
                            pc += 1;
                        },
                        .anchor_end => {
                            if (!at_end) break :step;
                            pc += 1;
                        },
                        .save => {
                            if (inst.data < N) slots[inst.data] = pos32;
                            pc += 1;
                        },
                        .jmp => {
                            if (inst.out == nfa.no_pc) break :step;
                            pc = inst.out;
                        },
                        .split_repeat, .split_alt => {
                            if (inst.out1 != nfa.no_pc) {
                                if (frame_len >= self.frames.len) try self.growFrames(frame_len);
                                self.frames[frame_len] = .{ .pc = inst.out1, .slots = slots };
                                frame_len += 1;
                            }
                            pc = inst.out;
                        },
                        .loop_mark_first, .loop_mark_nonempty, .loop_check => unreachable,
                    }
                }
                if (frame_len == 0) return false;
                frame_len -= 1;
                const fr = self.frames[frame_len];
                pc = fr.pc;
                slots = fr.slots;
            }
        }
    };

    var vm: Vm = undefined;
    vm.allocator = allocator;
    vm.insts = compiled.insts;
    vm.char_classes = compiled.char_classes;
    vm.curr = &vm.stack_curr;
    vm.next = &vm.stack_next;
    vm.frames = &vm.stack_frames;
    vm.heap_threads = &.{};
    vm.heap_vis = &.{};
    vm.heap_frames = &.{};
    vm.gen = 1;
    vm.curr_len = 0;
    vm.next_len = 0;

    defer {
        if (vm.heap_threads.len > 0) allocator.free(vm.heap_threads);
        if (vm.heap_vis.len > 0) allocator.free(vm.heap_vis);
        if (vm.heap_frames.len > 0) allocator.free(vm.heap_frames);
    }

    const num_insts = compiled.insts.len;
    if (num_insts <= stack_insts) {
        vm.vis = vm.stack_vis[0..num_insts];
    } else {
        vm.heap_vis = try allocator.alloc(u16, num_insts);
        vm.vis = vm.heap_vis;
    }
    @memset(vm.vis, 0);

    const empty_slots: Slots = @splat(no32);
    const init_hit = try vm.addClosure(0, empty_slots, @intCast(start), start == 0, start == text.len, start == end, out_slots);
    if (start == end) return init_hit;

    std.mem.swap([]Thread, &vm.curr, &vm.next);
    vm.curr_len = vm.next_len;

    const insts = vm.insts;
    const char_classes = vm.char_classes;
    var pos = start;
    while (pos < end) : (pos += 1) {
        if (vm.curr_len == 0) return false;
        const c = text[pos];
        const word_idx = c >> 6;
        const bit_mask = @as(u64, 1) << @as(u6, @truncate(c));
        const next_pos = pos + 1;
        const next_pos32: u32 = @intCast(next_pos);
        const is_final = next_pos == end;
        const at_end = next_pos == text.len;

        vm.gen +%= 1;
        if (vm.gen == 0) {
            @branchHint(.cold);
            @memset(vm.vis, 0);
            vm.gen = 1;
        }
        vm.next_len = 0;

        const cur_gen = vm.gen;
        const curr_slice = vm.curr[0..vm.curr_len];
        for (curr_slice) |t| {
            const inst = insts[t.pc];
            const matched_byte = switch (inst.tag) {
                .literal => c == @as(u8, @truncate(inst.data)),
                .dot => true,
                .char_class => (char_classes[inst.data].words[word_idx] & bit_mask) != 0,
                else => unreachable,
            };
            if (!matched_byte) continue;

            const next_pc = t.pc + 1;
            if (!is_final and next_pc < insts.len and insts[next_pc].isByteConsuming()) {
                if (vm.vis[next_pc] != cur_gen) {
                    vm.vis[next_pc] = cur_gen;
                    if (vm.next_len >= vm.next.len) try vm.growThreads();
                    vm.next[vm.next_len] = .{ .pc = next_pc, .slots = t.slots };
                    vm.next_len += 1;
                }
                continue;
            }

            if (try vm.addClosure(next_pc, t.slots, next_pos32, false, at_end, is_final, out_slots)) {
                return true;
            }
        }

        if (is_final) return false;

        std.mem.swap([]Thread, &vm.curr, &vm.next);
        vm.curr_len = vm.next_len;
    }
    return false;
}

const UndoEntry = struct {
    slot: u16,
    old_val: usize,
};

fn FastVm(comptime Offset: type) type {
    const no_off: Offset = std.math.maxInt(Offset);
    const Frame = struct {
        pc: u16,
        undo_mark: u16,
    };
    const Undo = struct {
        slot: u16,
        old_val: Offset,
    };

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        compiled: *const nfa.CompiledNfa,
        text: []const u8,
        slot_count: usize,

        active_cap: usize,
        curr_pc: []u16,
        next_pc: []u16,
        curr_slots: []Offset,
        next_slots: []Offset,
        vis_gen: []u16,
        work_slots: []Offset,

        heap_pcs: []u16,
        heap_slots: []Offset,
        heap_vis: []u16,
        heap_work: []Offset,
        heap_frames: std.ArrayListUnmanaged(Frame),
        heap_undo: std.ArrayListUnmanaged(Undo),

        gen: u16,
        curr_len: usize,
        next_len: usize,

        // Uninitialized stack-resident fast buffers (~2 KB total for `Offset = u32`).
        stack_curr_pc: [stack_active]u16,
        stack_next_pc: [stack_active]u16,
        stack_curr_slots: [stack_slots_total]Offset,
        stack_next_slots: [stack_slots_total]Offset,
        stack_vis_gen: [stack_insts]u16,
        stack_work_slots: [32]Offset,
        stack_frames: [stack_dfs_frames]Frame,
        stack_undo: [stack_undo_entries]Undo,

        fn initInPlace(
            self: *Self,
            allocator: std.mem.Allocator,
            compiled: *const nfa.CompiledNfa,
            text: []const u8,
            slot_count: usize,
        ) !void {
            self.allocator = allocator;
            self.compiled = compiled;
            self.text = text;
            self.slot_count = slot_count;
            self.active_cap = stack_active;

            self.heap_pcs = &.{};
            self.heap_slots = &.{};
            self.heap_vis = &.{};
            self.heap_work = &.{};
            self.heap_frames = .empty;
            self.heap_undo = .empty;

            self.gen = 1;
            self.curr_len = 0;
            self.next_len = 0;

            self.curr_pc = &self.stack_curr_pc;
            self.next_pc = &self.stack_next_pc;
            self.curr_slots = &self.stack_curr_slots;
            self.next_slots = &self.stack_next_slots;

            const num_insts = compiled.insts.len;
            if (num_insts <= stack_insts) {
                self.vis_gen = self.stack_vis_gen[0..num_insts];
            } else {
                self.heap_vis = try allocator.alloc(u16, num_insts);
                self.vis_gen = self.heap_vis;
            }
            @memset(self.vis_gen, 0);

            if (slot_count <= self.stack_work_slots.len) {
                self.work_slots = self.stack_work_slots[0..slot_count];
            } else {
                self.heap_work = try allocator.alloc(Offset, slot_count);
                self.work_slots = self.heap_work;
            }

            if (slot_count * stack_active > stack_slots_total) {
                try self.growActive(stack_active);
            }
        }

        fn deinit(self: *Self) void {
            if (self.heap_pcs.len > 0) self.allocator.free(self.heap_pcs);
            if (self.heap_slots.len > 0) self.allocator.free(self.heap_slots);
            if (self.heap_vis.len > 0) self.allocator.free(self.heap_vis);
            if (self.heap_work.len > 0) self.allocator.free(self.heap_work);
            self.heap_frames.deinit(self.allocator);
            self.heap_undo.deinit(self.allocator);
        }

        fn growActive(self: *Self, min_cap: usize) !void {
            const new_cap = @max(min_cap, self.active_cap * 2);
            const new_pcs = try self.allocator.alloc(u16, new_cap * 2);
            errdefer self.allocator.free(new_pcs);
            const sc = self.slot_count;
            const new_sl_len = new_cap * sc;
            const new_sl: []Offset = if (new_sl_len > 0) try self.allocator.alloc(Offset, new_sl_len * 2) else &.{};

            @memcpy(new_pcs[0..self.curr_len], self.curr_pc[0..self.curr_len]);
            @memcpy(new_pcs[new_cap .. new_cap + self.next_len], self.next_pc[0..self.next_len]);
            if (sc > 0) {
                @memcpy(new_sl[0 .. self.curr_len * sc], self.curr_slots[0 .. self.curr_len * sc]);
                @memcpy(new_sl[new_sl_len .. new_sl_len + self.next_len * sc], self.next_slots[0 .. self.next_len * sc]);
            }

            if (self.heap_pcs.len > 0) self.allocator.free(self.heap_pcs);
            if (self.heap_slots.len > 0) self.allocator.free(self.heap_slots);
            self.heap_pcs = new_pcs;
            self.heap_slots = new_sl;
            self.active_cap = new_cap;
            self.curr_pc = new_pcs[0..new_cap];
            self.next_pc = new_pcs[new_cap .. new_cap * 2];
            if (new_sl_len > 0) {
                self.curr_slots = new_sl[0..new_sl_len];
                self.next_slots = new_sl[new_sl_len .. new_sl_len * 2];
            }
        }

        inline fn writeOut(out_slots: []usize, src: []const Offset) void {
            for (out_slots, src) |*dst, s| {
                dst.* = if (s == no_off) no_offset else @intCast(s);
            }
        }

        inline fn appendNext(self: *Self, pc: u16, src_slots: []const Offset) !void {
            if (self.next_len >= self.active_cap) {
                try self.growActive(self.next_len + 1);
            }
            const idx = self.next_len;
            self.next_len = idx + 1;
            self.next_pc[idx] = pc;
            if (self.slot_count > 0) {
                const off = idx * self.slot_count;
                @memcpy(self.next_slots[off .. off + self.slot_count], src_slots);
            }
        }

        fn addClosure(
            self: *Self,
            seed_pc: u16,
            pos: usize,
            at_start: bool,
            at_end: bool,
            want_match: bool,
            src_slots: []const Offset,
            out_slots: []usize,
        ) !bool {
            const ins = self.compiled.insts;
            const vis = self.vis_gen;
            const cur_gen = self.gen;
            const sc = self.slot_count;

            var frame_len: usize = 0;
            var undo_len: usize = 0;
            self.heap_frames.clearRetainingCapacity();
            self.heap_undo.clearRetainingCapacity();

            // Defer copying `src_slots -> work_slots` until a `.save` actually mutates a slot.
            var slots_copied = self.work_slots.ptr == src_slots.ptr;
            var pc: u16 = seed_pc;
            var matched = false;

            outer: while (true) {
                step: while (pc < ins.len) {
                    if (vis[pc] == cur_gen) break :step;
                    vis[pc] = cur_gen;

                    const inst = ins[pc];
                    switch (inst.tag) {
                        .literal, .dot, .char_class => {
                            if (!want_match) {
                                const active_slots = if (slots_copied) self.work_slots else src_slots;
                                try self.appendNext(pc, active_slots);
                            }
                            break :step;
                        },
                        .match => {
                            if (want_match) {
                                const active_slots = if (slots_copied) self.work_slots else src_slots;
                                writeOut(out_slots, active_slots);
                                matched = true;
                                break :outer;
                            }
                            break :step;
                        },
                        .anchor_start => {
                            if (!at_start) break :step;
                            pc += 1;
                        },
                        .anchor_end => {
                            if (!at_end) break :step;
                            pc += 1;
                        },
                        .save => {
                            const slot = inst.data;
                            if (slot < sc) {
                                if (!slots_copied) {
                                    @memcpy(self.work_slots, src_slots);
                                    slots_copied = true;
                                }
                                const entry: Undo = .{ .slot = slot, .old_val = self.work_slots[slot] };
                                if (undo_len < stack_undo_entries and self.heap_undo.items.len == 0) {
                                    self.stack_undo[undo_len] = entry;
                                    undo_len += 1;
                                } else {
                                    if (self.heap_undo.items.len == 0) {
                                        try self.heap_undo.ensureTotalCapacity(self.allocator, stack_undo_entries * 2);
                                        self.heap_undo.appendSliceAssumeCapacity(self.stack_undo[0..undo_len]);
                                    }
                                    try self.heap_undo.append(self.allocator, entry);
                                    undo_len = self.heap_undo.items.len;
                                }
                                self.work_slots[slot] = @intCast(pos);
                            }
                            pc += 1;
                        },
                        .jmp => {
                            if (inst.out == nfa.no_pc) break :step;
                            pc = inst.out;
                        },
                        .split_repeat, .split_alt => {
                            if (inst.out1 != nfa.no_pc) {
                                const fr: Frame = .{ .pc = inst.out1, .undo_mark = @intCast(undo_len) };
                                if (frame_len < stack_dfs_frames and self.heap_frames.items.len == 0) {
                                    self.stack_frames[frame_len] = fr;
                                    frame_len += 1;
                                } else {
                                    if (self.heap_frames.items.len == 0) {
                                        try self.heap_frames.ensureTotalCapacity(self.allocator, stack_dfs_frames * 2);
                                        self.heap_frames.appendSliceAssumeCapacity(self.stack_frames[0..frame_len]);
                                    }
                                    try self.heap_frames.append(self.allocator, fr);
                                    frame_len = self.heap_frames.items.len;
                                }
                            }
                            pc = inst.out;
                        },
                        .loop_mark_first, .loop_mark_nonempty, .loop_check => unreachable,
                    }
                }

                if (frame_len == 0) break :outer;
                frame_len -= 1;
                const fr = if (self.heap_frames.items.len > 0) self.heap_frames.pop().? else self.stack_frames[frame_len];
                while (undo_len > fr.undo_mark) {
                    undo_len -= 1;
                    const u = if (self.heap_undo.items.len > 0) self.heap_undo.pop().? else self.stack_undo[undo_len];
                    self.work_slots[u.slot] = u.old_val;
                }
                pc = fr.pc;
            }
            return matched;
        }

        fn run(self: *Self, start: usize, end: usize, out_slots: []usize) !bool {
            const insts = self.compiled.insts;
            const char_classes = self.compiled.char_classes;
            const sc = self.slot_count;

            @memset(self.work_slots, no_off);
            const init_hit = try self.addClosure(0, start, start == 0, start == self.text.len, start == end, self.work_slots, out_slots);
            if (start == end) return init_hit;

            std.mem.swap([]u16, &self.curr_pc, &self.next_pc);
            std.mem.swap([]Offset, &self.curr_slots, &self.next_slots);
            self.curr_len = self.next_len;

            var pos = start;
            while (pos < end) : (pos += 1) {
                if (self.curr_len == 0) return false;
                const c = self.text[pos];
                const next_pos = pos + 1;
                const is_final = next_pos == end;
                const at_end = next_pos == self.text.len;

                self.gen +%= 1;
                if (self.gen == 0) {
                    @memset(self.vis_gen, 0);
                    self.gen = 1;
                }
                self.next_len = 0;

                const cur_gen = self.gen;
                for (0..self.curr_len) |i| {
                    const p_pc = self.curr_pc[i];
                    if (!insts[p_pc].matchesByte(char_classes, c)) continue;

                    const src = if (sc > 0) self.curr_slots[i * sc .. (i + 1) * sc] else &.{};
                    const next_pc_seed = p_pc + 1;

                    // Fast path: next instruction is directly byte-consuming (literal chain),
                    // avoiding epsilon-closure setup altogether.
                    if (!is_final and next_pc_seed < insts.len and insts[next_pc_seed].isByteConsuming()) {
                        if (self.vis_gen[next_pc_seed] != cur_gen) {
                            self.vis_gen[next_pc_seed] = cur_gen;
                            try self.appendNext(next_pc_seed, src);
                        }
                        continue;
                    }

                    const hit = try self.addClosure(next_pc_seed, next_pos, false, at_end, is_final, src, out_slots);
                    if (is_final and hit) return true;
                }

                if (is_final) return false;

                std.mem.swap([]u16, &self.curr_pc, &self.next_pc);
                std.mem.swap([]Offset, &self.curr_slots, &self.next_slots);
                self.curr_len = self.next_len;
            }
            return false;
        }
    };
}

// ============================================================================
// 2. Exact Okui-Suzuki POSIX Leftmost-Longest Pike VM (`needs_posix_disambig`)
// ============================================================================

/// Pairwise POSIX disambiguation relation between two active threads `(a, b)`.
const Rel = packed struct(u16) {
    /// `0` = permanently settled; `>= 2` = pending at an `alternate` node of this AST depth.
    pending_depth: u15,
    /// Winner if settled, or tie-breaker if both exit `pending_depth` simultaneously.
    a_wins: bool,

    inline fn flip(self: Rel) Rel {
        return .{ .pending_depth = self.pending_depth, .a_wins = !self.a_wins };
    }
};

inline fn combineRel(r: Rel, min_d_a: u16, min_d_b: u16) Rel {
    if (r.pending_depth == 0) return r;
    const d: u16 = r.pending_depth;
    const a_exited = min_d_a < d;
    const b_exited = min_d_b < d;
    if (!a_exited and !b_exited) return r;
    if (a_exited and !b_exited) return .{ .pending_depth = 0, .a_wins = false };
    if (!a_exited and b_exited) return .{ .pending_depth = 0, .a_wins = true };
    return .{ .pending_depth = 0, .a_wins = r.a_wins };
}

inline fn splitRel(is_alt: bool, split_depth: u16, min_d_a: u16, min_d_b: u16) Rel {
    if (!is_alt) return .{ .pending_depth = 0, .a_wins = true };
    return combineRel(.{ .pending_depth = @intCast(split_depth), .a_wins = true }, min_d_a, min_d_b);
}

const LoopMask = struct {
    words: [4]u64 = .{ 0, 0, 0, 0 },

    inline fn isSet(self: LoopMask, id: u16) bool {
        return (self.words[id >> 6] & (@as(u64, 1) << @as(u6, @truncate(id)))) != 0;
    }
    inline fn set(self: *LoopMask, id: u16) void {
        self.words[id >> 6] |= @as(u64, 1) << @as(u6, @truncate(id));
    }
    inline fn clear(self: *LoopMask, id: u16) void {
        self.words[id >> 6] &= ~(@as(u64, 1) << @as(u6, @truncate(id)));
    }
};

const ThreadMeta = struct {
    pc: u16,
    parent: u16,
    min_depth: u16,
};

const KidMeta = struct {
    pc: u16,
    min_depth: u16,
    assigned_slot: u16,
};

const LoopUndo = struct {
    loop_id: u16,
    is_nonempty: bool,
};

const DfsFrameTag = enum(u8) { enter, after_branch0, after_branch1 };

/// Compact 16-byte DFS frame (loop-mask mutations are undone via `loop_undo`).
const DfsFrame = struct {
    tag: DfsFrameTag,
    is_alt: bool = false,
    pc: u16 = 0,
    min_d: u16 = 0,
    split_depth: u16 = 0,
    kid_start: u16 = 0,
    kid_mid: u16 = 0,
    undo_mark: u16 = 0,
    loop_undo_mark: u16 = 0,
};

const PosixPikeVm = struct {
    allocator: std.mem.Allocator,
    compiled: *const nfa.CompiledNfa,
    text: []const u8,
    slot_count: usize,

    active_cap: usize,
    curr_meta: []ThreadMeta,
    next_meta: []ThreadMeta,
    kids_meta: []KidMeta,
    curr_slots: []usize,
    next_slots: []usize,
    kids_slots: []usize,
    p_curr: []Rel,
    p_next: []Rel,
    local_rel: []Rel,
    next_slot_map: []u16,
    vis: []u64,
    work_slots: []usize,
    best_slots: []usize,

    heap_active_meta: []ThreadMeta,
    heap_kids_meta: []KidMeta,
    heap_slots: []usize,
    heap_rel: []Rel,
    heap_next_slot_map: []u16,
    heap_vis: []u64,
    heap_work_slots: []usize,
    heap_frames: std.ArrayListUnmanaged(DfsFrame),
    heap_undo: std.ArrayListUnmanaged(UndoEntry),
    heap_loop_undo: std.ArrayListUnmanaged(LoopUndo),

    curr_len: usize,
    next_len: usize,
    kids_len: usize,
    has_match_kid: bool,
    best_matched: bool,
    best_match_parent: u16,

    // Uninitialized stack buffers (never bulk-zeroed in `initInPlace`!).
    stack_curr_meta: [stack_active]ThreadMeta,
    stack_next_meta: [stack_active]ThreadMeta,
    stack_kids_meta: [stack_active]KidMeta,
    stack_curr_slots: [stack_slots_total]usize,
    stack_next_slots: [stack_slots_total]usize,
    stack_kids_slots: [stack_slots_total]usize,
    stack_p_curr: [stack_active * stack_active]Rel,
    stack_p_next: [stack_active * stack_active]Rel,
    stack_local_rel: [stack_active * stack_active]Rel,
    stack_next_slot_map: [stack_byte_states]u16,
    stack_vis: [stack_inst_words]u64,
    stack_work_slots: [32]usize,
    stack_best_slots: [32]usize,
    stack_frames: [stack_dfs_frames]DfsFrame,
    stack_undo: [stack_undo_entries]UndoEntry,
    stack_loop_undo: [32]LoopUndo,

    fn initInPlace(
        self: *PosixPikeVm,
        allocator: std.mem.Allocator,
        compiled: *const nfa.CompiledNfa,
        text: []const u8,
        slot_count: usize,
    ) !void {
        self.allocator = allocator;
        self.compiled = compiled;
        self.text = text;
        self.slot_count = slot_count;
        self.active_cap = stack_active;

        self.heap_active_meta = &.{};
        self.heap_kids_meta = &.{};
        self.heap_slots = &.{};
        self.heap_rel = &.{};
        self.heap_next_slot_map = &.{};
        self.heap_vis = &.{};
        self.heap_work_slots = &.{};
        self.heap_frames = .empty;
        self.heap_undo = .empty;
        self.heap_loop_undo = .empty;

        self.curr_len = 0;
        self.next_len = 0;
        self.kids_len = 0;
        self.has_match_kid = false;
        self.best_matched = false;
        self.best_match_parent = no_slot;

        self.curr_meta = &self.stack_curr_meta;
        self.next_meta = &self.stack_next_meta;
        self.kids_meta = &self.stack_kids_meta;
        self.curr_slots = &self.stack_curr_slots;
        self.next_slots = &self.stack_next_slots;
        self.kids_slots = &self.stack_kids_slots;
        self.p_curr = &self.stack_p_curr;
        self.p_next = &self.stack_p_next;
        self.local_rel = &self.stack_local_rel;

        const num_bs: usize = compiled.num_byte_states;
        if (num_bs > stack_byte_states) {
            self.heap_next_slot_map = try allocator.alloc(u16, num_bs);
            self.next_slot_map = self.heap_next_slot_map;
        } else {
            self.next_slot_map = self.stack_next_slot_map[0..num_bs];
        }
        @memset(self.next_slot_map, no_slot);

        const vis_words = (compiled.insts.len + 63) / 64;
        if (vis_words > stack_inst_words) {
            self.heap_vis = try allocator.alloc(u64, vis_words);
            self.vis = self.heap_vis;
        } else {
            self.vis = self.stack_vis[0..vis_words];
        }

        if (slot_count > self.stack_work_slots.len) {
            self.heap_work_slots = try allocator.alloc(usize, slot_count * 2);
            self.work_slots = self.heap_work_slots[0..slot_count];
            self.best_slots = self.heap_work_slots[slot_count .. slot_count * 2];
        } else {
            self.work_slots = self.stack_work_slots[0..slot_count];
            self.best_slots = self.stack_best_slots[0..slot_count];
        }

        if (slot_count * stack_active > stack_slots_total) {
            try self.growActive(stack_active);
        }
    }

    fn deinit(self: *PosixPikeVm) void {
        if (self.heap_active_meta.len > 0) self.allocator.free(self.heap_active_meta);
        if (self.heap_kids_meta.len > 0) self.allocator.free(self.heap_kids_meta);
        if (self.heap_slots.len > 0) self.allocator.free(self.heap_slots);
        if (self.heap_rel.len > 0) self.allocator.free(self.heap_rel);
        if (self.heap_next_slot_map.len > 0) self.allocator.free(self.heap_next_slot_map);
        if (self.heap_vis.len > 0) self.allocator.free(self.heap_vis);
        if (self.heap_work_slots.len > 0) self.allocator.free(self.heap_work_slots);
        self.heap_frames.deinit(self.allocator);
        self.heap_undo.deinit(self.allocator);
        self.heap_loop_undo.deinit(self.allocator);
    }

    fn growActive(self: *PosixPikeVm, min_cap: usize) !void {
        const old_cap = self.active_cap;
        const new_cap = @max(min_cap, old_cap * 2);
        const new_meta = try self.allocator.alloc(ThreadMeta, new_cap * 2);
        errdefer self.allocator.free(new_meta);
        const new_kids = try self.allocator.alloc(KidMeta, new_cap);
        errdefer self.allocator.free(new_kids);
        const new_slots_len = new_cap * self.slot_count;
        const new_slots: []usize = if (new_slots_len > 0) try self.allocator.alloc(usize, new_slots_len * 3) else &.{};
        errdefer if (new_slots.len > 0) self.allocator.free(new_slots);
        const new_rel = try self.allocator.alloc(Rel, new_cap * new_cap * 3);
        errdefer self.allocator.free(new_rel);

        @memcpy(new_meta[0..self.curr_len], self.curr_meta[0..self.curr_len]);
        @memcpy(new_meta[new_cap .. new_cap + self.next_len], self.next_meta[0..self.next_len]);
        @memcpy(new_kids[0..self.kids_len], self.kids_meta[0..self.kids_len]);

        if (self.slot_count > 0) {
            const c_bytes = self.curr_len * self.slot_count;
            const n_bytes = self.next_len * self.slot_count;
            const k_bytes = self.kids_len * self.slot_count;
            @memcpy(new_slots[0..c_bytes], self.curr_slots[0..c_bytes]);
            @memcpy(new_slots[new_slots_len .. new_slots_len + n_bytes], self.next_slots[0..n_bytes]);
            @memcpy(new_slots[new_slots_len * 2 .. new_slots_len * 2 + k_bytes], self.kids_slots[0..k_bytes]);
        }

        const new_p_curr = new_rel[0 .. new_cap * new_cap];
        const new_p_next = new_rel[new_cap * new_cap .. new_cap * new_cap * 2];
        const new_local_rel = new_rel[new_cap * new_cap * 2 .. new_cap * new_cap * 3];

        for (0..self.curr_len) |r| {
            @memcpy(new_p_curr[r * new_cap .. r * new_cap + self.curr_len], self.p_curr[r * old_cap .. r * old_cap + self.curr_len]);
        }
        for (0..self.next_len) |r| {
            @memcpy(new_p_next[r * new_cap .. r * new_cap + self.next_len], self.p_next[r * old_cap .. r * old_cap + self.next_len]);
        }
        for (0..self.kids_len) |r| {
            @memcpy(new_local_rel[r * new_cap .. r * new_cap + self.kids_len], self.local_rel[r * old_cap .. r * old_cap + self.kids_len]);
        }

        if (self.heap_active_meta.len > 0) self.allocator.free(self.heap_active_meta);
        if (self.heap_kids_meta.len > 0) self.allocator.free(self.heap_kids_meta);
        if (self.heap_slots.len > 0) self.allocator.free(self.heap_slots);
        if (self.heap_rel.len > 0) self.allocator.free(self.heap_rel);

        self.heap_active_meta = new_meta;
        self.heap_kids_meta = new_kids;
        self.heap_slots = new_slots;
        self.heap_rel = new_rel;
        self.active_cap = new_cap;

        self.curr_meta = new_meta[0..new_cap];
        self.next_meta = new_meta[new_cap .. new_cap * 2];
        self.kids_meta = new_kids;
        if (new_slots_len > 0) {
            self.curr_slots = new_slots[0..new_slots_len];
            self.next_slots = new_slots[new_slots_len .. new_slots_len * 2];
            self.kids_slots = new_slots[new_slots_len * 2 .. new_slots_len * 3];
        }
        self.p_curr = new_p_curr;
        self.p_next = new_p_next;
        self.local_rel = new_local_rel;
    }

    fn run(self: *PosixPikeVm, start: usize, end: usize, out_slots: []usize) !bool {
        @memset(self.work_slots, no_offset);
        self.next_len = 0;
        self.best_matched = false;
        self.best_match_parent = no_slot;

        try self.epsilonClosure(0, start, 2, start == 0, start == self.text.len, start == end);
        if (start == end) {
            if (!self.has_match_kid) return false;
            @memcpy(out_slots, self.best_slots);
            return true;
        }

        const init_stride = self.active_cap;
        for (0..self.kids_len) |i| {
            self.curr_meta[i] = .{
                .pc = self.kids_meta[i].pc,
                .parent = 0,
                .min_depth = self.kids_meta[i].min_depth,
            };
            if (self.slot_count > 0) {
                const off = i * self.slot_count;
                @memcpy(self.curr_slots[off .. off + self.slot_count], self.kids_slots[off .. off + self.slot_count]);
            }
        }
        for (0..self.kids_len) |a| {
            for (a + 1..self.kids_len) |b| {
                const r = self.local_rel[a * init_stride + b];
                self.p_curr[a * init_stride + b] = r;
                self.p_curr[b * init_stride + a] = r.flip();
            }
        }
        self.curr_len = self.kids_len;

        const insts = self.compiled.insts;
        const char_classes = self.compiled.char_classes;
        const inst_to_bs = self.compiled.inst_to_byte_state;

        var pos = start;
        while (pos < end) : (pos += 1) {
            if (self.curr_len == 0) return false;
            const c = self.text[pos];
            const next_pos = pos + 1;
            const is_final = next_pos == end;
            const at_end = next_pos == self.text.len;

            self.next_len = 0;
            self.best_matched = false;
            self.best_match_parent = no_slot;

            for (0..self.curr_len) |p_idx| {
                const p_pc = self.curr_meta[p_idx].pc;
                const inst = insts[p_pc];
                if (!inst.matchesByte(char_classes, c)) continue;

                if (is_final and self.best_matched) {
                    const prev_p: usize = self.best_match_parent;
                    if (!self.p_curr[p_idx * self.active_cap + prev_p].a_wins) continue;
                }

                if (self.slot_count > 0) {
                    const p_off = p_idx * self.slot_count;
                    @memcpy(self.work_slots, self.curr_slots[p_off .. p_off + self.slot_count]);
                }

                try self.epsilonClosure(p_pc + 1, next_pos, inst.depth, false, at_end, is_final);

                if (is_final) {
                    if (self.has_match_kid) {
                        self.best_matched = true;
                        self.best_match_parent = @intCast(p_idx);
                    }
                    continue;
                }

                try self.mergeKidsIntoNext(@intCast(p_idx), inst_to_bs);
            }

            if (is_final) {
                if (!self.best_matched) return false;
                @memcpy(out_slots, self.best_slots);
                return true;
            }

            for (0..self.next_len) |i| {
                self.next_slot_map[inst_to_bs[self.next_meta[i].pc]] = no_slot;
            }
            std.mem.swap([]ThreadMeta, &self.curr_meta, &self.next_meta);
            std.mem.swap([]usize, &self.curr_slots, &self.next_slots);
            std.mem.swap([]Rel, &self.p_curr, &self.p_next);
            self.curr_len = self.next_len;
        }
        return false;
    }

    fn mergeKidsIntoNext(self: *PosixPikeVm, p_idx: u16, inst_to_bs: []const u16) !void {
        const kids_n = self.kids_len;
        if (kids_n == 0) return;

        if (self.next_len + kids_n > self.active_cap) {
            try self.growActive(self.next_len + kids_n);
        }
        const stride = self.active_cap;

        for (0..kids_n) |u| {
            const kid = &self.kids_meta[u];
            const bs = inst_to_bs[kid.pc];
            const existing = self.next_slot_map[bs];
            if (existing == no_slot) {
                const slot: u16 = @intCast(self.next_len);
                self.next_len += 1;
                self.next_slot_map[bs] = slot;
                self.next_meta[slot] = .{
                    .pc = kid.pc,
                    .parent = p_idx,
                    .min_depth = kid.min_depth,
                };
                if (self.slot_count > 0) {
                    const dst = @as(usize, slot) * self.slot_count;
                    const src = u * self.slot_count;
                    @memcpy(self.next_slots[dst .. dst + self.slot_count], self.kids_slots[src .. src + self.slot_count]);
                }
                kid.assigned_slot = slot;
            } else {
                const old_meta = self.next_meta[existing];
                std.debug.assert(old_meta.parent != p_idx);
                const rel = combineRel(
                    self.p_curr[@as(usize, p_idx) * stride + old_meta.parent],
                    kid.min_depth,
                    old_meta.min_depth,
                );
                if (rel.a_wins) {
                    self.next_meta[existing] = .{
                        .pc = kid.pc,
                        .parent = p_idx,
                        .min_depth = kid.min_depth,
                    };
                    if (self.slot_count > 0) {
                        const dst = @as(usize, existing) * self.slot_count;
                        const src = u * self.slot_count;
                        @memcpy(self.next_slots[dst .. dst + self.slot_count], self.kids_slots[src .. src + self.slot_count]);
                    }
                    kid.assigned_slot = existing;
                } else {
                    kid.assigned_slot = no_slot;
                }
            }
        }

        if (self.next_len <= 1) return;

        for (0..kids_n) |u| {
            const slot_u = self.kids_meta[u].assigned_slot;
            if (slot_u == no_slot) continue;
            const min_u = self.kids_meta[u].min_depth;

            for (0..self.next_len) |v_slot| {
                const v_meta = self.next_meta[v_slot];
                if (v_meta.parent == p_idx) continue;
                const r = combineRel(
                    self.p_curr[@as(usize, p_idx) * stride + v_meta.parent],
                    min_u,
                    v_meta.min_depth,
                );
                self.p_next[@as(usize, slot_u) * stride + v_slot] = r;
                self.p_next[v_slot * stride + slot_u] = r.flip();
            }

            for (u + 1..kids_n) |w| {
                const slot_w = self.kids_meta[w].assigned_slot;
                if (slot_w == no_slot) continue;
                const r = self.local_rel[u * stride + w];
                self.p_next[@as(usize, slot_u) * stride + slot_w] = r;
                self.p_next[@as(usize, slot_w) * stride + slot_u] = r.flip();
            }
        }
    }

    fn epsilonClosure(
        self: *PosixPikeVm,
        start_pc: u16,
        pos: usize,
        init_min_d: u16,
        at_start: bool,
        at_end: bool,
        want_match: bool,
    ) !void {
        @memset(self.vis, 0);
        self.kids_len = 0;
        self.has_match_kid = false;

        var frame_len: usize = 0;
        var undo_len: usize = 0;
        var loop_undo_len: usize = 0;
        var first_mask: LoopMask = .{};
        var nonempty_mask: LoopMask = .{};
        self.heap_frames.clearRetainingCapacity();
        self.heap_undo.clearRetainingCapacity();
        self.heap_loop_undo.clearRetainingCapacity();

        try self.pushFrame(&frame_len, .{
            .tag = .enter,
            .pc = start_pc,
            .min_d = init_min_d,
        });

        const insts = self.compiled.insts;

        while (frame_len > 0) {
            if (want_match and self.has_match_kid) break;
            const frame = self.popFrame(&frame_len);
            switch (frame.tag) {
                .enter => {
                    var pc = frame.pc;
                    var min_d = frame.min_d;

                    step_loop: while (pc < insts.len) {
                        const w = pc >> 6;
                        const mask = @as(u64, 1) << @as(u6, @truncate(pc));
                        if ((self.vis[w] & mask) != 0) break :step_loop;
                        self.vis[w] |= mask;

                        const inst = insts[pc];
                        min_d = @min(min_d, inst.depth);

                        switch (inst.tag) {
                            .literal, .dot, .char_class => {
                                if (want_match) break :step_loop;
                                if (self.kids_len >= self.active_cap) {
                                    try self.growActive(self.kids_len + 1);
                                }
                                const k = self.kids_len;
                                self.kids_len += 1;
                                self.kids_meta[k] = .{
                                    .pc = pc,
                                    .min_depth = min_d,
                                    .assigned_slot = no_slot,
                                };
                                if (self.slot_count > 0) {
                                    const off = k * self.slot_count;
                                    @memcpy(self.kids_slots[off .. off + self.slot_count], self.work_slots);
                                }
                                break :step_loop;
                            },
                            .match => {
                                if (want_match and !self.has_match_kid) {
                                    self.has_match_kid = true;
                                    if (self.slot_count > 0) @memcpy(self.best_slots, self.work_slots);
                                }
                                break :step_loop;
                            },
                            .anchor_start => {
                                if (!at_start) break :step_loop;
                                pc += 1;
                            },
                            .anchor_end => {
                                if (!at_end) break :step_loop;
                                pc += 1;
                            },
                            .save => {
                                const slot = inst.data;
                                if (slot < self.slot_count) {
                                    try self.pushUndo(&undo_len, .{ .slot = slot, .old_val = self.work_slots[slot] });
                                    self.work_slots[slot] = pos;
                                }
                                pc += 1;
                            },
                            .jmp => {
                                if (inst.out == nfa.no_pc) break :step_loop;
                                pc = inst.out;
                            },
                            .loop_mark_first => {
                                if (!first_mask.isSet(inst.data)) {
                                    try self.pushLoopUndo(&loop_undo_len, .{ .loop_id = inst.data, .is_nonempty = false });
                                    first_mask.set(inst.data);
                                }
                                pc += 1;
                            },
                            .loop_mark_nonempty => {
                                if (!nonempty_mask.isSet(inst.data)) {
                                    try self.pushLoopUndo(&loop_undo_len, .{ .loop_id = inst.data, .is_nonempty = true });
                                    nonempty_mask.set(inst.data);
                                }
                                pc += 1;
                            },
                            .loop_check => {
                                const loop_id = inst.data;
                                if (nonempty_mask.isSet(loop_id)) break :step_loop;
                                if (first_mask.isSet(loop_id) or inst.out == nfa.no_pc) {
                                    if (inst.out1 == nfa.no_pc) break :step_loop;
                                    pc = inst.out1;
                                } else {
                                    try self.pushFrame(&frame_len, .{
                                        .tag = .after_branch0,
                                        .pc = inst.out1,
                                        .min_d = min_d,
                                        .split_depth = inst.depth,
                                        .is_alt = false,
                                        .kid_start = @intCast(self.kids_len),
                                        .undo_mark = @intCast(undo_len),
                                        .loop_undo_mark = @intCast(loop_undo_len),
                                    });
                                    pc = inst.out;
                                    min_d = inst.depth;
                                }
                            },
                            .split_repeat, .split_alt => {
                                const is_alt = inst.tag == .split_alt;
                                try self.pushFrame(&frame_len, .{
                                    .tag = .after_branch0,
                                    .pc = inst.out1,
                                    .min_d = min_d,
                                    .split_depth = inst.depth,
                                    .is_alt = is_alt,
                                    .kid_start = @intCast(self.kids_len),
                                    .undo_mark = @intCast(undo_len),
                                    .loop_undo_mark = @intCast(loop_undo_len),
                                });
                                pc = inst.out;
                                min_d = inst.depth;
                            },
                        }
                    }
                },
                .after_branch0 => {
                    self.rewindUndo(&undo_len, frame.undo_mark);
                    self.rewindLoopUndo(&loop_undo_len, frame.loop_undo_mark, &first_mask, &nonempty_mask);
                    try self.pushFrame(&frame_len, .{
                        .tag = .after_branch1,
                        .min_d = frame.min_d,
                        .split_depth = frame.split_depth,
                        .is_alt = frame.is_alt,
                        .kid_start = frame.kid_start,
                        .kid_mid = @intCast(self.kids_len),
                    });
                    if (frame.pc != nfa.no_pc) {
                        try self.pushFrame(&frame_len, .{
                            .tag = .enter,
                            .pc = frame.pc,
                            .min_d = frame.split_depth,
                        });
                    }
                },
                .after_branch1 => {
                    const k0: usize = frame.kid_start;
                    const km: usize = frame.kid_mid;
                    const k1: usize = self.kids_len;
                    const stride = self.active_cap;

                    if (k0 < km and km < k1) {
                        for (k0..km) |u| {
                            const du = self.kids_meta[u].min_depth;
                            for (km..k1) |w| {
                                const dw = self.kids_meta[w].min_depth;
                                const r = splitRel(frame.is_alt, frame.split_depth, du, dw);
                                self.local_rel[u * stride + w] = r;
                                self.local_rel[w * stride + u] = r.flip();
                            }
                        }
                    }

                    for (k0..k1) |k| {
                        self.kids_meta[k].min_depth = @min(self.kids_meta[k].min_depth, frame.min_d);
                    }
                },
            }
        }
        self.rewindUndo(&undo_len, 0);
    }

    inline fn pushFrame(self: *PosixPikeVm, len: *usize, frame: DfsFrame) !void {
        if (len.* < stack_dfs_frames and self.heap_frames.items.len == 0) {
            self.stack_frames[len.*] = frame;
            len.* += 1;
            return;
        }
        if (self.heap_frames.items.len == 0) {
            try self.heap_frames.ensureTotalCapacity(self.allocator, stack_dfs_frames * 2);
            self.heap_frames.appendSliceAssumeCapacity(self.stack_frames[0..len.*]);
        }
        try self.heap_frames.append(self.allocator, frame);
        len.* = self.heap_frames.items.len;
    }

    inline fn popFrame(self: *PosixPikeVm, len: *usize) DfsFrame {
        len.* -= 1;
        if (self.heap_frames.items.len > 0) return self.heap_frames.pop().?;
        return self.stack_frames[len.*];
    }

    inline fn pushUndo(self: *PosixPikeVm, len: *usize, entry: UndoEntry) !void {
        if (len.* < stack_undo_entries and self.heap_undo.items.len == 0) {
            self.stack_undo[len.*] = entry;
            len.* += 1;
            return;
        }
        if (self.heap_undo.items.len == 0) {
            try self.heap_undo.ensureTotalCapacity(self.allocator, stack_undo_entries * 2);
            self.heap_undo.appendSliceAssumeCapacity(self.stack_undo[0..len.*]);
        }
        try self.heap_undo.append(self.allocator, entry);
        len.* = self.heap_undo.items.len;
    }

    inline fn rewindUndo(self: *PosixPikeVm, len: *usize, mark: u16) void {
        while (len.* > mark) {
            len.* -= 1;
            const entry = if (self.heap_undo.items.len > 0) self.heap_undo.pop().? else self.stack_undo[len.*];
            self.work_slots[entry.slot] = entry.old_val;
        }
    }

    inline fn pushLoopUndo(self: *PosixPikeVm, len: *usize, entry: LoopUndo) !void {
        if (len.* < self.stack_loop_undo.len and self.heap_loop_undo.items.len == 0) {
            self.stack_loop_undo[len.*] = entry;
            len.* += 1;
            return;
        }
        if (self.heap_loop_undo.items.len == 0) {
            try self.heap_loop_undo.ensureTotalCapacity(self.allocator, self.stack_loop_undo.len * 2);
            self.heap_loop_undo.appendSliceAssumeCapacity(self.stack_loop_undo[0..len.*]);
        }
        try self.heap_loop_undo.append(self.allocator, entry);
        len.* = self.heap_loop_undo.items.len;
    }

    inline fn rewindLoopUndo(
        self: *PosixPikeVm,
        len: *usize,
        mark: u16,
        first_mask: *LoopMask,
        nonempty_mask: *LoopMask,
    ) void {
        while (len.* > mark) {
            len.* -= 1;
            const entry = if (self.heap_loop_undo.items.len > 0) self.heap_loop_undo.pop().? else self.stack_loop_undo[len.*];
            if (entry.is_nonempty) {
                nonempty_mask.clear(entry.loop_id);
            } else {
                first_mask.clear(entry.loop_id);
            }
        }
    }
};

// ============================================================================
// 3. Linear-time Leftmost-Start NFA (`findSpan`)
// ============================================================================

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
