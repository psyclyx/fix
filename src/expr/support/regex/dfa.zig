//! Immutable bounded DFA built via NFA subset construction at `Pattern.compile` time.
//!
//! Transitions are compressed by byte equivalence class (`[num_states * num_classes]u16`),
//! keeping typical DFAs well inside L1 cache and enabling zero-allocation O(n) execution
//! shared lock-free across all evaluator worker threads.

const std = @import("std");
const nfa = @import("nfa.zig");

pub const dead_state: u16 = 0;
pub const max_states: usize = 256;
pub const max_table_entries: usize = 16384;

pub const flag_accept_mid: u8 = 1 << 0;
pub const flag_accept_end: u8 = 1 << 1;

pub const OnePassTrans = struct {
    /// Target state (`dead_state` if rejected).
    next: u16,
    /// Bitmask of capture slots `0..31` recorded at the current byte position `pos`
    /// BEFORE consuming `text[pos]`.
    slot_mask: u32,
};

/// Strictly unambiguous single-pass DFA with inline capture-slot bitmasks.
/// When a capturing pattern is one-pass (at most one NFA byte transition per
/// `(state, class)` and unique accept paths, up to 16 capture groups), this
/// validates and extracts all captures in a single zero-allocation O(n) pass.
pub const OnePassDfa = struct {
    trans: []const OnePassTrans,
    flags: []const u8,
    accept_mid_mask: []const u32,
    accept_end_mask: []const u32,
    num_states: u16,
    num_classes: u16,
    start_at_zero: u16,
    start_mid: u16,

    inline fn applyMask(out_slots: []usize, mask_in: u32, pos: usize) void {
        var mask = mask_in;
        while (mask != 0) {
            const slot: u5 = @intCast(@ctz(mask));
            out_slots[slot] = pos;
            mask &= mask - 1;
        }
    }

    pub fn matchSpan(
        self: *const OnePassDfa,
        compiled: *const nfa.CompiledNfa,
        text: []const u8,
        start: usize,
        end: usize,
        out_slots: []usize,
    ) bool {
        var state = if (start == 0) self.start_at_zero else self.start_mid;
        if (state == dead_state) return false;
        @memset(out_slots, std.math.maxInt(usize));

        const stride: usize = self.num_classes;
        const trans = self.trans;
        const classes = &compiled.byte_classes;
        var pos = start;
        while (pos < end) : (pos += 1) {
            const entry = trans[@as(usize, state) * stride + classes[text[pos]]];
            if (entry.next == dead_state) return false;
            if (entry.slot_mask != 0) applyMask(out_slots, entry.slot_mask, pos);
            state = entry.next;
        }
        const at_end = end == text.len;
        const f = self.flags[state];
        if (at_end) {
            if ((f & flag_accept_end) == 0) return false;
            const m = self.accept_end_mask[state];
            if (m != 0) applyMask(out_slots, m, end);
            return true;
        } else {
            if ((f & flag_accept_mid) == 0) return false;
            const m = self.accept_mid_mask[state];
            if (m != 0) applyMask(out_slots, m, end);
            return true;
        }
    }
};

pub const FullDfa = struct {
    /// Transition table indexed by `state * num_classes + byte_classes[c]`.
    /// State 0 is always `dead_state`.
    trans: []const u16,
    /// Per-state accept flags (`flag_accept_mid`, `flag_accept_end`).
    flags: []const u8,
    num_states: u16,
    num_classes: u16,
    /// Start state when matching at `pos == 0` (`^` enabled).
    start_at_zero: u16,
    /// Start state when matching at `pos > 0` (`^` disabled).
    start_mid: u16,

    /// Zero-allocation full-string acceptance check.
    pub fn matchesFull(self: *const FullDfa, compiled: *const nfa.CompiledNfa, text: []const u8) bool {
        if (text.len == 0) return compiled.matchesEmpty(true, true);
        var state = self.start_at_zero;
        if (state == dead_state) return false;
        const stride: usize = self.num_classes;
        const trans = self.trans;
        const classes = &compiled.byte_classes;
        for (text) |c| {
            state = trans[@as(usize, state) * stride + classes[c]];
            if (state == dead_state) return false;
        }
        return (self.flags[state] & flag_accept_end) != 0;
    }

    /// Zero-allocation longest match end starting at fixed `start` position.
    pub fn longestMatchAt(self: *const FullDfa, compiled: *const nfa.CompiledNfa, text: []const u8, start: usize) ?usize {
        var best: ?usize = if (compiled.matchesEmpty(start == 0, start == text.len)) start else null;
        var state = if (start == 0) self.start_at_zero else self.start_mid;
        if (state == dead_state) return best;

        const stride: usize = self.num_classes;
        const trans = self.trans;
        const flags = self.flags;
        const classes = &compiled.byte_classes;
        var pos = start;
        while (pos < text.len) : (pos += 1) {
            state = trans[@as(usize, state) * stride + classes[text[pos]]];
            if (state == dead_state) break;
            const f = flags[state];
            if ((f & flag_accept_mid) != 0 or (pos + 1 == text.len and (f & flag_accept_end) != 0)) {
                best = pos + 1;
            }
        }
        return best;
    }
};

/// Unanchored search DFA (`(?s:.)*?` + pattern with `at_start = false`) used to
/// reject non-matching text in O(n) and locate `earliest_possible_start` for `find`.
pub const SearchDfa = struct {
    trans: []const u16,
    flags: []const u8,
    num_states: u16,
    num_classes: u16,
    idle_state: u16,
    /// A byte-consuming step can land back on `idle_state` (e.g. `T?y` after
    /// `T`), so `ScanResult.earliest_start` may be past the real start.
    idle_reentry: bool,

    pub const ScanResult = struct {
        /// Earliest position where the DFA left `idle_state` before accepting.
        /// Guaranteed that no match starts in `[search_start .. earliest_start)`.
        earliest_start: usize,
        /// End position of the first accepting transition seen.
        first_accept_end: usize,
    };

    /// Scan `text[search_start..]` (with `at_start = false` throughout) to find
    /// whether any non-empty match exists and bound its leftmost possible start.
    pub fn scan(
        self: *const SearchDfa,
        compiled: *const nfa.CompiledNfa,
        text: []const u8,
        search_start: usize,
    ) ?ScanResult {
        const stride: usize = self.num_classes;
        const trans = self.trans;
        const flags = self.flags;
        const classes = &compiled.byte_classes;
        const idle = self.idle_state;

        var state = idle;
        var earliest_start: ?usize = null;
        var pos = search_start;
        while (pos < text.len) {
            if (state == idle) {
                pos = skipToCandidate(compiled, text, pos) orelse return null;
                earliest_start = null;
            }
            const next_state = trans[@as(usize, state) * stride + classes[text[pos]]];
            if (state == idle and next_state != idle) {
                earliest_start = pos;
            }
            state = next_state;
            const f = flags[state];
            if ((f & flag_accept_mid) != 0 or (pos + 1 == text.len and (f & flag_accept_end) != 0)) {
                return .{
                    .earliest_start = earliest_start orelse pos,
                    .first_accept_end = pos + 1,
                };
            }
            if (state == idle) earliest_start = null;
            pos += 1;
        }
        return null;
    }
};

fn skipToCandidate(compiled: *const nfa.CompiledNfa, text: []const u8, pos: usize) ?usize {
    if (compiled.literal_prefix.len >= 2) {
        return std.mem.indexOfPos(u8, text, pos, compiled.literal_prefix);
    }
    return switch (compiled.first_byte_accel) {
        .none => pos,
        .single => |b| std.mem.indexOfScalarPos(u8, text, pos, b),
        .pair => |pair| std.mem.indexOfAnyPos(u8, text, pos, &pair),
        .triple => |triple| std.mem.indexOfAnyPos(u8, text, pos, &triple),
        .bitset => |set| blk: {
            var i = pos;
            while (i < text.len) : (i += 1) {
                if (set.contains(text[i])) break :blk i;
            }
            break :blk null;
        },
    };
}

/// Build the immutable bounded `FullDfa`, returning `null` if the state or table
/// budget is exceeded (callers then fall back to the leftmost-start NFA search and
/// the backtracking executor).
pub fn buildFull(
    out_alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    compiled: *const nfa.CompiledNfa,
) !?FullDfa {
    var builder = try Builder.init(scratch, compiled, false);
    const start_zero_bits = try builder.epsilonClosureFromStart(true);
    const start_at_zero = (try builder.internState(start_zero_bits)) orelse return null;

    const start_mid = if (compiled.has_start_anchor) blk: {
        const start_mid_bits = try builder.epsilonClosureFromStart(false);
        break :blk (try builder.internState(start_mid_bits)) orelse return null;
    } else start_at_zero;

    if (!try builder.runSubsetConstruction()) return null;

    const num_states: u16 = @intCast(builder.state_flags.items.len);
    return .{
        .trans = try out_alloc.dupe(u16, builder.trans.items),
        .flags = try out_alloc.dupe(u8, builder.state_flags.items),
        .num_states = num_states,
        .num_classes = compiled.num_classes,
        .start_at_zero = start_at_zero,
        .start_mid = start_mid,
    };
}

/// Build the immutable bounded unanchored `SearchDfa`, returning `null` when
/// unnecessary (`must_start_at_zero` or `matchesEmpty(false, false)`) or when
/// the state/table budget is exceeded.
pub fn buildSearch(
    out_alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    compiled: *const nfa.CompiledNfa,
) !?SearchDfa {
    if (compiled.must_start_at_zero or compiled.matchesEmpty(false, false)) return null;
    var builder = try Builder.init(scratch, compiled, true);
    const idle_bits = try builder.epsilonClosureFromStart(false);
    // If start_mid is empty (only possible if `empty_match[0b01]` alone is true, e.g. `$`),
    // no non-empty mid match can exist.
    if (isEmptyState(idle_bits)) return null;

    const idle_state = (try builder.internState(idle_bits)) orelse return null;
    builder.idle_state = idle_state;
    if (!try builder.runSubsetConstruction()) return null;

    const num_states: u16 = @intCast(builder.state_flags.items.len);
    return .{
        .trans = try out_alloc.dupe(u16, builder.trans.items),
        .flags = try out_alloc.dupe(u8, builder.state_flags.items),
        .num_states = num_states,
        .num_classes = compiled.num_classes,
        .idle_state = idle_state,
        .idle_reentry = builder.idle_reentry,
    };
}

/// Build an immutable `OnePassDfa` if the capturing pattern is strictly one-pass
/// (unique byte transitions per `(state, class)`, unique accept paths, <= 16 captures,
/// no nullable loops, within state/table budget). Returns `null` otherwise.
pub fn buildOnePass(
    out_alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    compiled: *const nfa.CompiledNfa,
) !?OnePassDfa {
    if (compiled.capture_count == 0 or compiled.capture_count > 16) return null;
    if (compiled.num_nullable_loops > 0 or compiled.needs_posix_disambig) return null;

    const stride = @max(@as(usize, compiled.num_classes), 1);
    const max_allowed = @min(max_states, max_table_entries / stride);
    if (max_allowed < 3) return null;

    const StateKey = struct {
        pc: u16,
        at_start: bool,
    };

    var states: std.ArrayListUnmanaged(StateKey) = .empty;
    var state_map: std.AutoHashMapUnmanaged(u32, u16) = .empty;
    var flags: std.ArrayListUnmanaged(u8) = .empty;
    var accept_mid_mask: std.ArrayListUnmanaged(u32) = .empty;
    var accept_end_mask: std.ArrayListUnmanaged(u32) = .empty;
    var trans: std.ArrayListUnmanaged(OnePassTrans) = .empty;

    // State 0 = `dead_state`.
    try states.append(scratch, .{ .pc = nfa.no_pc, .at_start = false });
    try flags.append(scratch, 0);
    try accept_mid_mask.append(scratch, 0);
    try accept_end_mask.append(scratch, 0);
    try trans.appendNTimes(scratch, .{ .next = dead_state, .slot_mask = 0 }, compiled.num_classes);

    const intern = struct {
        fn call(
            alloc: std.mem.Allocator,
            st: *std.ArrayListUnmanaged(StateKey),
            smap: *std.AutoHashMapUnmanaged(u32, u16),
            fl: *std.ArrayListUnmanaged(u8),
            amid: *std.ArrayListUnmanaged(u32),
            aend: *std.ArrayListUnmanaged(u32),
            tr: *std.ArrayListUnmanaged(OnePassTrans),
            n_cls: u16,
            cap: usize,
            pc: u16,
            at_start: bool,
        ) !?u16 {
            const k: u32 = (@as(u32, pc) << 1) | @intFromBool(at_start);
            if (smap.get(k)) |existing| return existing;
            if (st.items.len >= cap) return null;
            const id: u16 = @intCast(st.items.len);
            try st.append(alloc, .{ .pc = pc, .at_start = at_start });
            try fl.append(alloc, 0);
            try amid.append(alloc, 0);
            try aend.append(alloc, 0);
            try tr.appendNTimes(alloc, .{ .next = dead_state, .slot_mask = 0 }, n_cls);
            try smap.put(alloc, k, id);
            return id;
        }
    }.call;

    const start_at_zero = (try intern(
        scratch,
        &states,
        &state_map,
        &flags,
        &accept_mid_mask,
        &accept_end_mask,
        &trans,
        compiled.num_classes,
        max_allowed,
        0,
        true,
    )) orelse return null;

    const start_mid = if (compiled.has_start_anchor)
        (try intern(
            scratch,
            &states,
            &state_map,
            &flags,
            &accept_mid_mask,
            &accept_end_mask,
            &trans,
            compiled.num_classes,
            max_allowed,
            0,
            false,
        )) orelse return null
    else
        start_at_zero;

    const DfsItem = struct { pc: u16, mask: u32 };
    var work: std.ArrayListUnmanaged(DfsItem) = .empty;
    const visited = try scratch.alloc(bool, compiled.insts.len);
    const insts = compiled.insts;
    const char_classes = compiled.char_classes;

    var s_idx: usize = 1;
    while (s_idx < states.items.len) : (s_idx += 1) {
        const sk = states.items[s_idx];

        // Pass 1: enumerate all byte-consuming targets + `accept_mid` (`at_end = false`).
        @memset(visited, false);
        work.clearRetainingCapacity();
        try work.append(scratch, .{ .pc = sk.pc, .mask = 0 });
        var mid_hits: u8 = 0;
        var mid_mask: u32 = 0;

        while (work.items.len > 0) {
            const item = work.pop().?;
            if (item.pc >= insts.len) continue;
            // Any instruction reached via two epsilon paths implies ambiguity -> bail out.
            if (visited[item.pc]) return null;
            visited[item.pc] = true;

            const inst = insts[item.pc];
            switch (inst.tag) {
                .literal, .dot, .char_class => {
                    const next_state = (try intern(
                        scratch,
                        &states,
                        &state_map,
                        &flags,
                        &accept_mid_mask,
                        &accept_end_mask,
                        &trans,
                        compiled.num_classes,
                        max_allowed,
                        item.pc + 1,
                        false,
                    )) orelse return null;

                    const row = trans.items[s_idx * compiled.num_classes .. (s_idx + 1) * compiled.num_classes];
                    for (0..compiled.num_classes) |cls| {
                        if (inst.matchesByte(char_classes, compiled.class_rep[cls])) {
                            if (row[cls].next != dead_state) return null; // Conflict! Not one-pass.
                            row[cls] = .{ .next = next_state, .slot_mask = item.mask };
                        }
                    }
                },
                .match => {
                    mid_hits += 1;
                    if (mid_hits > 1) return null;
                    mid_mask = item.mask;
                },
                .anchor_start => if (sk.at_start) try work.append(scratch, .{ .pc = item.pc + 1, .mask = item.mask }),
                .anchor_end => {},
                .save => {
                    const bit = @as(u32, 1) << @as(u5, @intCast(inst.data));
                    if ((item.mask & bit) != 0) return null;
                    try work.append(scratch, .{ .pc = item.pc + 1, .mask = item.mask | bit });
                },
                .jmp => if (inst.out != nfa.no_pc) try work.append(scratch, .{ .pc = inst.out, .mask = item.mask }),
                .split_repeat, .split_alt => {
                    if (inst.out1 != nfa.no_pc) try work.append(scratch, .{ .pc = inst.out1, .mask = item.mask });
                    if (inst.out != nfa.no_pc) try work.append(scratch, .{ .pc = inst.out, .mask = item.mask });
                },
                .loop_mark_first, .loop_mark_nonempty, .loop_check => return null,
            }
        }

        if (mid_hits == 1) {
            flags.items[s_idx] |= flag_accept_mid;
            accept_mid_mask.items[s_idx] = mid_mask;
        }

        // Pass 2: check `accept_end` (`at_end = true`).
        @memset(visited, false);
        work.clearRetainingCapacity();
        try work.append(scratch, .{ .pc = sk.pc, .mask = 0 });
        var end_hits: u8 = 0;
        var end_mask: u32 = 0;

        while (work.items.len > 0) {
            const item = work.pop().?;
            if (item.pc >= insts.len) continue;
            if (visited[item.pc]) return null;
            visited[item.pc] = true;

            const inst = insts[item.pc];
            switch (inst.tag) {
                .literal, .dot, .char_class => {},
                .match => {
                    end_hits += 1;
                    if (end_hits > 1) return null;
                    end_mask = item.mask;
                },
                .anchor_start => if (sk.at_start) try work.append(scratch, .{ .pc = item.pc + 1, .mask = item.mask }),
                .anchor_end => try work.append(scratch, .{ .pc = item.pc + 1, .mask = item.mask }),
                .save => {
                    const bit = @as(u32, 1) << @as(u5, @intCast(inst.data));
                    if ((item.mask & bit) != 0) return null;
                    try work.append(scratch, .{ .pc = item.pc + 1, .mask = item.mask | bit });
                },
                .jmp => if (inst.out != nfa.no_pc) try work.append(scratch, .{ .pc = inst.out, .mask = item.mask }),
                .split_repeat, .split_alt => {
                    if (inst.out1 != nfa.no_pc) try work.append(scratch, .{ .pc = inst.out1, .mask = item.mask });
                    if (inst.out != nfa.no_pc) try work.append(scratch, .{ .pc = inst.out, .mask = item.mask });
                },
                .loop_mark_first, .loop_mark_nonempty, .loop_check => return null,
            }
        }

        if (end_hits == 1) {
            flags.items[s_idx] |= flag_accept_end;
            accept_end_mask.items[s_idx] = end_mask;
        }
    }

    return .{
        .trans = try out_alloc.dupe(OnePassTrans, trans.items),
        .flags = try out_alloc.dupe(u8, flags.items),
        .accept_mid_mask = try out_alloc.dupe(u32, accept_mid_mask.items),
        .accept_end_mask = try out_alloc.dupe(u32, accept_end_mask.items),
        .num_states = @intCast(states.items.len),
        .num_classes = compiled.num_classes,
        .start_at_zero = start_at_zero,
        .start_mid = start_mid,
    };
}

fn isEmptyState(words: []const u64) bool {
    for (words) |w| {
        if (w != 0) return false;
    }
    return true;
}

const StateKeyContext = struct {
    pub fn hash(_: StateKeyContext, key: []const u64) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(key));
    }
    pub fn eql(_: StateKeyContext, a: []const u64, b: []const u64) bool {
        return std.mem.eql(u64, a, b);
    }
};

const Builder = struct {
    scratch: std.mem.Allocator,
    compiled: *const nfa.CompiledNfa,
    unanchored: bool,
    /// Number of u64 words per DFA state key:
    /// bits `0 .. num_byte_states - 1` = active NFA byte states;
    /// bit `num_byte_states` = `flag_accept_mid`;
    /// bit `num_byte_states + 1` = `flag_accept_end`.
    key_words: usize,
    max_allowed_states: usize,
    /// Start-mid NFA byte-state bits (re-unioned into every step when `unanchored == true`).
    start_mid_bits: []u64,
    /// State keys stored flat (`state_id * key_words`).
    state_keys: std.ArrayListUnmanaged(u64) = .empty,
    state_flags: std.ArrayListUnmanaged(u8) = .empty,
    trans: std.ArrayListUnmanaged(u16) = .empty,
    state_map: std.HashMapUnmanaged([]const u64, u16, StateKeyContext, 80) = .empty,
    /// Scratch buffers reused across epsilon closures.
    visited_mid: []bool,
    visited_end: []bool,
    work_stack: std.ArrayListUnmanaged(u16) = .empty,
    tmp_key: []u64,
    tmp_seed: std.ArrayListUnmanaged(u16) = .empty,
    idle_state: ?u16 = null,
    idle_reentry: bool = false,

    fn init(scratch: std.mem.Allocator, compiled: *const nfa.CompiledNfa, unanchored: bool) !Builder {
        const total_bits = @as(usize, compiled.num_byte_states) + 2;
        const key_words = (total_bits + 63) / 64;
        const stride = @max(@as(usize, compiled.num_classes), 1);
        const max_allowed_states = @min(max_states, max_table_entries / stride);

        var b = Builder{
            .scratch = scratch,
            .compiled = compiled,
            .unanchored = unanchored,
            .key_words = key_words,
            .max_allowed_states = max_allowed_states,
            .start_mid_bits = try scratch.alloc(u64, key_words),
            .visited_mid = try scratch.alloc(bool, compiled.insts.len),
            .visited_end = try scratch.alloc(bool, compiled.insts.len),
            .tmp_key = try scratch.alloc(u64, key_words),
        };
        @memset(b.start_mid_bits, 0);

        // State 0 is always `dead_state` (all-zero key, self-loop on every class).
        try b.state_keys.appendNTimes(scratch, 0, key_words);
        try b.state_flags.append(scratch, 0);
        try b.trans.appendNTimes(scratch, dead_state, compiled.num_classes);

        if (unanchored) {
            const start_bits = try b.epsilonClosureFromStart(false);
            @memcpy(b.start_mid_bits, start_bits);
            // Clear accept bits from `start_mid_bits` so re-entering idle doesn't forge an accept.
            b.clearBit(b.start_mid_bits, compiled.num_byte_states);
            b.clearBit(b.start_mid_bits, @as(usize, compiled.num_byte_states) + 1);
        }
        return b;
    }

    inline fn setBit(words: []u64, bit_index: usize) void {
        words[bit_index >> 6] |= @as(u64, 1) << @as(u6, @truncate(bit_index));
    }

    inline fn clearBit(_: *const Builder, words: []u64, bit_index: usize) void {
        words[bit_index >> 6] &= ~(@as(u64, 1) << @as(u6, @truncate(bit_index)));
    }

    inline fn testBit(words: []const u64, bit_index: usize) bool {
        return (words[bit_index >> 6] & (@as(u64, 1) << @as(u6, @truncate(bit_index)))) != 0;
    }

    fn epsilonClosureFromStart(self: *Builder, at_start: bool) ![]const u64 {
        self.tmp_seed.clearRetainingCapacity();
        try self.tmp_seed.append(self.scratch, 0);
        return self.computeClosure(self.tmp_seed.items, at_start, false);
    }

    fn computeClosure(self: *Builder, seeds: []const u16, at_start: bool, union_start_mid: bool) ![]const u64 {
        @memset(self.tmp_key, 0);
        @memset(self.visited_mid, false);
        self.work_stack.clearRetainingCapacity();

        const insts = self.compiled.insts;
        const inst_to_bs = self.compiled.inst_to_byte_state;

        for (seeds) |pc| try self.work_stack.append(self.scratch, pc);

        // Pass 1: epsilon closure with `at_end = false` -> reachable byte states + `accept_mid`.
        var accept_mid = false;
        while (self.work_stack.items.len > 0) {
            const pc = self.work_stack.pop().?;
            if (pc >= insts.len or self.visited_mid[pc]) continue;
            self.visited_mid[pc] = true;
            const inst = insts[pc];
            switch (inst.tag) {
                .literal, .dot, .char_class => setBit(self.tmp_key, inst_to_bs[pc]),
                .match => accept_mid = true,
                .anchor_start => if (at_start) try self.work_stack.append(self.scratch, pc + 1),
                .anchor_end => {},
                .save, .loop_mark_first, .loop_mark_nonempty => try self.work_stack.append(self.scratch, pc + 1),
                .jmp => if (inst.out != nfa.no_pc) try self.work_stack.append(self.scratch, inst.out),
                .split_repeat, .split_alt, .loop_check => {
                    if (inst.out1 != nfa.no_pc) try self.work_stack.append(self.scratch, inst.out1);
                    if (inst.out != nfa.no_pc) try self.work_stack.append(self.scratch, inst.out);
                },
            }
        }

        // Pass 2: check `accept_end` (`at_end = true`) from the same seeds (only needed if `!accept_mid`).
        var accept_end = accept_mid;
        if (!accept_end) {
            @memset(self.visited_end, false);
            self.work_stack.clearRetainingCapacity();
            for (seeds) |pc| try self.work_stack.append(self.scratch, pc);
            while (self.work_stack.items.len > 0) {
                const pc = self.work_stack.pop().?;
                if (pc >= insts.len or self.visited_end[pc]) continue;
                self.visited_end[pc] = true;
                const inst = insts[pc];
                switch (inst.tag) {
                    .match => {
                        accept_end = true;
                        break;
                    },
                    .literal, .dot, .char_class => {},
                    .anchor_start => if (at_start) try self.work_stack.append(self.scratch, pc + 1),
                    .anchor_end => try self.work_stack.append(self.scratch, pc + 1),
                    .save, .loop_mark_first, .loop_mark_nonempty => try self.work_stack.append(self.scratch, pc + 1),
                    .jmp => if (inst.out != nfa.no_pc) try self.work_stack.append(self.scratch, inst.out),
                    .split_repeat, .split_alt, .loop_check => {
                        if (inst.out1 != nfa.no_pc) try self.work_stack.append(self.scratch, inst.out1);
                        if (inst.out != nfa.no_pc) try self.work_stack.append(self.scratch, inst.out);
                    },
                }
            }
        }

        if (union_start_mid) {
            for (self.tmp_key, self.start_mid_bits) |*dst, src| dst.* |= src;
        }
        if (accept_mid) setBit(self.tmp_key, self.compiled.num_byte_states);
        if (accept_end) setBit(self.tmp_key, @as(usize, self.compiled.num_byte_states) + 1);
        return self.tmp_key;
    }

    fn internState(self: *Builder, key: []const u64) !?u16 {
        if (isEmptyState(key)) return dead_state;
        if (self.state_map.get(key)) |existing| return existing;
        if (self.state_flags.items.len >= self.max_allowed_states) return null;

        const id: u16 = @intCast(self.state_flags.items.len);
        const owned_key = try self.scratch.dupe(u64, key);
        try self.state_keys.appendSlice(self.scratch, owned_key);

        var flags: u8 = 0;
        if (testBit(key, self.compiled.num_byte_states)) flags |= flag_accept_mid;
        if (testBit(key, @as(usize, self.compiled.num_byte_states) + 1)) flags |= flag_accept_end;
        try self.state_flags.append(self.scratch, flags);
        try self.trans.appendNTimes(self.scratch, dead_state, self.compiled.num_classes);
        try self.state_map.put(self.scratch, owned_key, id);
        return id;
    }

    fn runSubsetConstruction(self: *Builder) !bool {
        const num_classes: usize = self.compiled.num_classes;
        const bs_to_inst = self.compiled.byte_state_to_inst;
        const insts = self.compiled.insts;
        const char_classes = self.compiled.char_classes;

        var state_id: usize = 1;
        while (state_id < self.state_flags.items.len) : (state_id += 1) {
            const key_start = state_id * self.key_words;
            for (0..num_classes) |cls| {
                const rep_byte = self.compiled.class_rep[cls];
                self.tmp_seed.clearRetainingCapacity();

                // Iterate set byte-state bits in `state_keys[key_start .. key_start + key_words]`.
                const key = self.state_keys.items[key_start .. key_start + self.key_words];
                const num_bs: usize = self.compiled.num_byte_states;
                for (key, 0..) |w_init, wi| {
                    var w = w_init;
                    const base = wi << 6;
                    while (w != 0) {
                        const bit: u6 = @intCast(@ctz(w));
                        const bs = base | bit;
                        w &= w - 1;
                        if (bs >= num_bs) break;
                        const pc = bs_to_inst[bs];
                        if (insts[pc].matchesByte(char_classes, rep_byte)) {
                            try self.tmp_seed.append(self.scratch, pc + 1);
                        }
                    }
                }

                const next_key = try self.computeClosure(self.tmp_seed.items, false, self.unanchored);
                const next_id = (try self.internState(next_key)) orelse return false;
                if (self.tmp_seed.items.len > 0 and next_id == self.idle_state) self.idle_reentry = true;
                self.trans.items[state_id * num_classes + cls] = next_id;
            }
        }
        return true;
    }
};
