//! libstdc++'s regex executor, replayed: the source of Nix's capture groups
//! and of `builtins.split`'s match ends.
//!
//! Nix runs `std::regex` (POSIX `extended`) on libstdc++'s depth-first
//! executor (`bits/regex_executor.tcc`). Its answers are not POSIX's:
//!
//! - `regex_match` keeps the first path, in depth-first order, that ends at
//!   the end of the subject. `(a|ab)(c|bcd)` on `abcd` captures `a`, `bcd`.
//! - `regex_search` keeps the first path that ends furthest among the paths
//!   it explores, and it stops exploring early: once any path has accepted,
//!   a greedy loop's "exit here" branch is skipped (`_S_fopcode_fallback_next`)
//!   unless an untried right-hand alternative reset the flag
//!   (`_S_fopcode_posix_alternative`). So `(a*)(ab)*` finds `aa`, not `aabab`.
//! - A greedy loop tries one more iteration before leaving, and may enter its
//!   body at most twice at the same position (`_M_rep_once_more`), so
//!   `(a|)*` on `aa` ends with an empty iteration and captures `""`.
//!
//! `Program` is the NFA libstdc++'s compiler builds (`regex_compiler.tcc`):
//! binary left-nested alternatives, `*` / `+` / `?` as repeat nodes, `{m,n}`
//! as `m` copies then `n - m` optional copies that each exit to the end.
//! `run` executes it with the same frame stack and the same order. Unlike
//! libstdc++ it memoizes: the future of a path that has just consumed a byte
//! depends only on the state, the position and whether a solution is already
//! known, so each such triple is explored once. That bounds the work by
//! O(consuming states * subject length) closures instead of libstdc++'s
//! exponential worst case, without changing any answer: a repeated subtree
//! finds only ends that are not longer than the best already recorded.

const std = @import("std");
const parser = @import("parser.zig");
const nfa = @import("nfa.zig");
const ByteSet = nfa.ByteSet;

pub const no_offset: usize = std.math.maxInt(usize);
const no_state: u32 = std.math.maxInt(u32);

pub const Op = enum(u8) {
    /// Consume one byte in `classes[data]`; `aux` is the consuming index.
    match,
    /// Greedy loop: `alt` is "once more", `next` is "leave"; `aux` is the repeat index.
    repeat,
    /// `alt` is the left branch, `next` the right.
    alternative,
    /// `data` is the group index.
    group_begin,
    group_end,
    line_begin,
    line_end,
    accept,
    /// Compile-time only; removed before the program is used.
    dummy,
};

pub const Inst = struct {
    op: Op,
    next: u32 = no_state,
    alt: u32 = no_state,
    data: u32 = 0,
    aux: u32 = 0,
};

pub const Program = struct {
    insts: []const Inst,
    classes: []const ByteSet,
    start: u32,
    group_count: u32,
    consuming_count: u32,
    repeat_count: u32,
};

pub fn compile(out_alloc: std.mem.Allocator, scratch: std.mem.Allocator, root: *const parser.Node, group_count: usize) !Program {
    var c = Compiler{ .scratch = scratch };
    const body = try c.node(root);
    const accept = try c.emit(.{ .op = .accept });
    c.link(body.end, accept);

    // `_M_eliminate_dummy`: point every edge past dummies.
    const insts = c.insts.items;
    for (insts) |*inst| {
        inst.next = skipDummies(insts, inst.next);
        inst.alt = skipDummies(insts, inst.alt);
    }
    const start = skipDummies(insts, body.start);

    return .{
        .insts = try out_alloc.dupe(Inst, insts),
        .classes = try out_alloc.dupe(ByteSet, c.classes.items),
        .start = start,
        .group_count = @intCast(group_count),
        .consuming_count = c.consuming,
        .repeat_count = c.repeats,
    };
}

fn skipDummies(insts: []const Inst, target: u32) u32 {
    var t = target;
    while (t != no_state and insts[t].op == .dummy) t = insts[t].next;
    return t;
}

const Compiler = struct {
    scratch: std.mem.Allocator,
    insts: std.ArrayListUnmanaged(Inst) = .empty,
    classes: std.ArrayListUnmanaged(ByteSet) = .empty,
    consuming: u32 = 0,
    repeats: u32 = 0,

    /// A fragment entered at `start` whose `end` state's `next` is open.
    const Seq = struct { start: u32, end: u32 };

    fn emit(self: *Compiler, inst: Inst) !u32 {
        if (self.insts.items.len >= std.math.maxInt(u32) - 1) return error.RegexTooLarge;
        const id: u32 = @intCast(self.insts.items.len);
        try self.insts.append(self.scratch, inst);
        return id;
    }

    fn link(self: *Compiler, from: u32, to: u32) void {
        self.insts.items[from].next = to;
    }

    fn single(self: *Compiler, inst: Inst) !Seq {
        const id = try self.emit(inst);
        return .{ .start = id, .end = id };
    }

    fn matcher(self: *Compiler, set: ByteSet) !Seq {
        const class: u32 = @intCast(self.classes.items.len);
        try self.classes.append(self.scratch, set);
        const index = self.consuming;
        self.consuming += 1;
        return self.single(.{ .op = .match, .data = class, .aux = index });
    }

    fn repeatNode(self: *Compiler, body: u32, exit: u32) !u32 {
        const index = self.repeats;
        self.repeats += 1;
        return self.emit(.{ .op = .repeat, .alt = body, .next = exit, .aux = index });
    }

    fn node(self: *Compiler, n: *const parser.Node) anyerror!Seq {
        switch (n.tag) {
            .empty => return self.single(.{ .op = .dummy }),
            .literal => {
                var set: ByteSet = .{};
                set.set(n.literal);
                return self.matcher(set);
            },
            .dot => return self.matcher(ByteSet.all),
            .char_class => return self.matcher(nfa.classByteSet(n.class)),
            .anchor_start => return self.single(.{ .op = .line_begin }),
            .anchor_end => return self.single(.{ .op = .line_end }),
            .sequence => {
                var seq = try self.node(n.children[0]);
                for (n.children[1..]) |child| {
                    const next = try self.node(child);
                    self.link(seq.end, next.start);
                    seq.end = next.end;
                }
                return seq;
            },
            .group => {
                const begin = try self.emit(.{ .op = .group_begin, .data = @intCast(n.group_index) });
                const inner = try self.node(n.child.?);
                const end = try self.emit(.{ .op = .group_end, .data = @intCast(n.group_index) });
                self.link(begin, inner.start);
                self.link(inner.end, end);
                return .{ .start = begin, .end = end };
            },
            .alternate => {
                // `_M_disjunction`: `a|b|c` is `(a|b)|c`.
                var acc = try self.node(n.children[0]);
                for (n.children[1..]) |child| {
                    const right = try self.node(child);
                    const join = try self.emit(.{ .op = .dummy });
                    self.link(acc.end, join);
                    self.link(right.end, join);
                    const alt = try self.emit(.{ .op = .alternative, .alt = acc.start, .next = right.start });
                    acc = .{ .start = alt, .end = join };
                }
                return acc;
            },
            .repeat => return self.repeat(n.child.?, n.repeat),
        }
    }

    /// `_M_quantifier`.
    fn repeat(self: *Compiler, child: *const parser.Node, rep: parser.Repeat) anyerror!Seq {
        if (rep.max == null and rep.min <= 1) {
            // `*` and `+`: the body loops back to the repeat node.
            const body = try self.node(child);
            const r = try self.repeatNode(body.start, no_state);
            self.link(body.end, r);
            return .{ .start = if (rep.min == 0) r else body.start, .end = r };
        }
        // `{m,n}` / `{m,}` / `?`: `m` copies, then a loop or `n - m` optional
        // copies, each of which may exit straight to the end.
        const head = try self.emit(.{ .op = .dummy });
        var tail = head;
        for (0..rep.min) |_| {
            const copy = try self.node(child);
            self.link(tail, copy.start);
            tail = copy.end;
        }
        if (rep.max) |max| {
            const end = try self.emit(.{ .op = .dummy });
            for (0..max - rep.min) |_| {
                const copy = try self.node(child);
                const r = try self.repeatNode(copy.start, end);
                self.link(tail, r);
                tail = copy.end;
            }
            self.link(tail, end);
            tail = end;
        } else {
            const copy = try self.node(child);
            const r = try self.repeatNode(copy.start, no_state);
            self.link(copy.end, r);
            self.link(tail, r);
            tail = r;
        }
        return .{ .start = head, .end = tail };
    }
};

pub const Mode = enum {
    /// `regex_match`: the path must end at the end of the subject.
    exact,
    /// `regex_search` from one start (`match_continuous`).
    prefix,
};

pub const Options = struct {
    mode: Mode,
    /// `match_not_null`: an empty match does not count.
    not_null: bool = false,
};

const FrameOp = enum(u8) {
    fallback_next,
    posix_alternative,
    merge_sol,
    restore_begin,
    restore_end,
    restore_rep,
    decrement_rep,
    memo_done,
};

const Frame = struct {
    op: FrameOp,
    flag: bool = false,
    /// `restore_rep`: the count to restore.
    count: u8 = 0,
    state: u32 = 0,
    pos: usize = 0,
};

const Capture = struct { first: usize, second: usize, matched: bool };

// Memo bits per (consuming state, position).
const memo_seen_unsolved: u8 = 1;
const memo_found: u8 = 2;
const memo_seen_solved: u8 = 4;

/// Run `prog` on `text` from `start` and write the capture slots (`2 *
/// group_count`, `no_offset` for groups that did not participate) of the
/// path libstdc++ would report. Returns the match end, or null when
/// libstdc++ finds no match from `start`.
pub fn run(
    prog: *const Program,
    allocator: std.mem.Allocator,
    text: []const u8,
    start: usize,
    options: Options,
    out_slots: []usize,
) !?usize {
    std.debug.assert(out_slots.len == prog.group_count * 2);
    // Typical runs (short subjects, small patterns) fit on the stack.
    var buffer: [1536]u8 align(@alignOf(usize)) = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&buffer, allocator);
    var ex: Executor = .{
        .prog = prog,
        .text = text,
        .start = start,
        .options = options,
        .allocator = buffer_first.allocator(),
    };
    defer ex.deinit();
    try ex.init();
    return ex.execute(out_slots);
}

const Executor = struct {
    prog: *const Program,
    text: []const u8,
    start: usize,
    options: Options,
    allocator: std.mem.Allocator,

    frames: std.ArrayListUnmanaged(Frame) = .empty,
    caps: []Capture = &.{},
    rep_pos: []usize = &.{},
    rep_count: []u8 = &.{},
    /// Indexed by `(pos - start) * consuming_count + consuming index`; grown
    /// as the search reaches further positions.
    memo: std.ArrayListUnmanaged(u8) = .empty,

    cur: usize = 0,
    has_sol: bool = false,
    best_end: ?usize = null,

    fn init(self: *Executor) !void {
        self.caps = try self.allocator.alloc(Capture, self.prog.group_count);
        @memset(self.caps, .{ .first = no_offset, .second = no_offset, .matched = false });
        self.rep_pos = try self.allocator.alloc(usize, self.prog.repeat_count);
        @memset(self.rep_pos, no_offset);
        self.rep_count = try self.allocator.alloc(u8, self.prog.repeat_count);
        @memset(self.rep_count, 0);
    }

    fn deinit(self: *Executor) void {
        self.frames.deinit(self.allocator);
        self.memo.deinit(self.allocator);
        self.allocator.free(self.caps);
        self.allocator.free(self.rep_pos);
        self.allocator.free(self.rep_count);
    }

    fn saveCaptures(self: *const Executor, out_slots: []usize) void {
        for (self.caps, 0..) |c, g| {
            out_slots[g * 2] = if (c.matched) c.first else no_offset;
            out_slots[g * 2 + 1] = if (c.matched) c.second else no_offset;
        }
    }

    fn memoEntry(self: *Executor, consuming: u32, pos: usize) !*u8 {
        const stride: usize = self.prog.consuming_count;
        const index = (pos - self.start) * stride + consuming;
        if (index >= self.memo.items.len) {
            const want = (pos - self.start + 1) * stride;
            const grown = @max(want, self.memo.items.len * 2);
            const old = self.memo.items.len;
            try self.memo.resize(self.allocator, grown);
            @memset(self.memo.items[old..], 0);
        }
        return &self.memo.items[index];
    }

    fn push(self: *Executor, frame: Frame) !void {
        try self.frames.append(self.allocator, frame);
    }

    fn execute(self: *Executor, out_slots: []usize) !?usize {
        const insts = self.prog.insts;
        const text = self.text;
        const exact = self.options.mode == .exact;
        self.cur = self.start;

        var pending: u32 = self.prog.start;
        while (true) {
            if (pending == no_state) {
                const frame = self.frames.pop() orelse break;
                switch (frame.op) {
                    .fallback_next => {
                        if (self.has_sol) continue;
                        self.cur = frame.pos;
                        pending = frame.state;
                    },
                    .posix_alternative => {
                        try self.push(.{ .op = .merge_sol, .flag = self.has_sol });
                        self.cur = frame.pos;
                        self.has_sol = false;
                        pending = frame.state;
                    },
                    .merge_sol => self.has_sol = self.has_sol or frame.flag,
                    .restore_begin => self.caps[frame.state].first = frame.pos,
                    .restore_end => {
                        self.caps[frame.state].second = frame.pos;
                        self.caps[frame.state].matched = frame.flag;
                    },
                    .restore_rep => {
                        self.rep_pos[frame.state] = frame.pos;
                        self.rep_count[frame.state] = frame.count;
                    },
                    .decrement_rep => self.rep_count[frame.state] -= 1,
                    .memo_done => {
                        if (self.has_sol) (try self.memoEntry(frame.state, frame.pos)).* |= memo_found;
                    },
                }
                continue;
            }

            const inst = insts[pending];
            pending = no_state;
            switch (inst.op) {
                .match => {
                    if (self.cur == text.len) continue;
                    if (!self.prog.classes[inst.data].contains(text[self.cur])) continue;
                    const entry = try self.memoEntry(inst.aux, self.cur);
                    if (exact) {
                        // Exact mode stops at its first solution, so a
                        // revisited state is known to fail.
                        if (entry.* != 0) continue;
                        entry.* = memo_seen_unsolved;
                    } else if (self.has_sol) {
                        if (entry.* & memo_seen_solved != 0) continue;
                        entry.* |= memo_seen_solved;
                    } else {
                        if (entry.* & memo_seen_unsolved != 0) {
                            if (entry.* & memo_found != 0) self.has_sol = true;
                            continue;
                        }
                        entry.* |= memo_seen_unsolved;
                        try self.push(.{ .op = .memo_done, .state = inst.aux, .pos = self.cur });
                    }
                    self.cur += 1;
                    pending = inst.next;
                },
                .repeat => {
                    try self.push(.{ .op = .fallback_next, .state = inst.next, .pos = self.cur });
                    // `_M_rep_once_more`.
                    const r = inst.aux;
                    if (self.rep_count[r] == 0 or self.rep_pos[r] != self.cur) {
                        try self.push(.{
                            .op = .restore_rep,
                            .state = r,
                            .pos = self.rep_pos[r],
                            .count = self.rep_count[r],
                        });
                        self.rep_pos[r] = self.cur;
                        self.rep_count[r] = 1;
                        pending = inst.alt;
                    } else if (self.rep_count[r] < 2) {
                        self.rep_count[r] += 1;
                        try self.push(.{ .op = .decrement_rep, .state = r });
                        pending = inst.alt;
                    }
                },
                .alternative => {
                    try self.push(.{ .op = .posix_alternative, .state = inst.next, .pos = self.cur });
                    pending = inst.alt;
                },
                .group_begin => {
                    const g = inst.data;
                    try self.push(.{ .op = .restore_begin, .state = g, .pos = self.caps[g].first });
                    self.caps[g].first = self.cur;
                    pending = inst.next;
                },
                .group_end => {
                    const g = inst.data;
                    try self.push(.{
                        .op = .restore_end,
                        .state = g,
                        .pos = self.caps[g].second,
                        .flag = self.caps[g].matched,
                    });
                    self.caps[g].second = self.cur;
                    self.caps[g].matched = true;
                    pending = inst.next;
                },
                .line_begin => {
                    if (self.cur == 0) pending = inst.next;
                },
                .line_end => {
                    if (self.cur == text.len) pending = inst.next;
                },
                .accept => {
                    if (exact) {
                        if (self.cur != text.len) continue;
                        if (self.options.not_null and self.cur == self.start) continue;
                        self.saveCaptures(out_slots);
                        return self.cur;
                    }
                    if (self.options.not_null and self.cur == self.start) continue;
                    self.has_sol = true;
                    if (self.best_end == null or self.cur > self.best_end.?) {
                        self.best_end = self.cur;
                        self.saveCaptures(out_slots);
                    }
                },
                .dummy => unreachable,
            }
        }
        return self.best_end;
    }
};
