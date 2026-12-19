//! Compiled POSIX-ERE automata matcher for Nix regex builtins (`builtins.match`, `builtins.split`).
//!
//! Architecture:
//! 1. `regex/parser.zig`: POSIX ERE parser preserving Nix bracket/interval/error semantics.
//! 2. `regex/nfa.zig`: Flat immutable Thompson/Pike NFA instruction array (`[]const Inst`)
//!    with byte equivalence classes, literal prefix, and empty-match flags.
//! 3. `regex/dfa.zig`: Immutable bounded DFAs (`FullDfa` and unanchored `SearchDfa`, capped at
//!    256 states / 16 Ki entries) built once at `Pattern.compile` time for zero-allocation O(n)
//!    matching and fast rejection, plus a `OnePassDfa` that extracts captures of unambiguous
//!    patterns in the same pass.
//! 4. `regex/backtrack.zig`: libstdc++'s depth-first executor replayed over libstdc++'s NFA
//!    shape, memoized to stay polynomial. Nix's capture groups and `builtins.split`'s match
//!    ends are whatever that executor reports, which is not POSIX's leftmost-longest
//!    submatch rule; the automata above decide whether and where a match begins.
//! 5. `regex/pike_vm.zig`: a linear-time unanchored leftmost-start NFA search for patterns
//!    over the DFA budget.
//!
//! All compiled structures inside `Pattern` are strictly immutable after `Pattern.compile`,
//! allowing lock-free concurrent sharing across evaluator worker threads via `PatternCache`.

const std = @import("std");
const arena = @import("base").arena;
const SpinMutex = @import("base").sync.SpinMutex;

const parser = @import("regex/parser.zig");
const nfa = @import("regex/nfa.zig");
const dfa = @import("regex/dfa.zig");
const pike_vm = @import("regex/pike_vm.zig");
const backtrack = @import("regex/backtrack.zig");

pub const Match = struct {
    start: usize,
    end: usize,
    captures: []?[]const u8,

    pub fn deinit(self: Match, allocator: std.mem.Allocator) void {
        if (self.captures.len > 0) allocator.free(self.captures);
    }
};

pub const Pattern = struct {
    arena: arena.ArenaAllocator,
    compiled: nfa.CompiledNfa,
    full_dfa: ?dfa.FullDfa,
    search_dfa: ?dfa.SearchDfa,
    onepass_dfa: ?dfa.OnePassDfa,
    /// libstdc++'s NFA, replayed for captures and `find`'s match ends.
    program: backtrack.Program,
    /// Whether libstdc++'s search always ends where the longest match does,
    /// so a capture-free `find` can take its end from the DFA.
    search_ends_longest: bool,
    capture_count: usize,

    pub fn compile(allocator: std.mem.Allocator, source: []const u8) !Pattern {
        var pattern_arena = arena.ArenaAllocator.init(allocator);
        errdefer pattern_arena.deinit();

        // Parse AST and build DFA subset tables in a temporary scratch arena so
        // the cached `Pattern` retains only compact, flat, immutable automata tables.
        var compile_scratch = arena.ArenaAllocator.init(allocator);
        defer compile_scratch.deinit();
        const scratch = compile_scratch.allocator();

        const parsed = try parser.parse(scratch, source);
        const compiled = try nfa.compile(pattern_arena.allocator(), scratch, parsed.root, parsed.capture_count);
        const full_dfa = try dfa.buildFull(pattern_arena.allocator(), scratch, &compiled);
        const search_dfa = try dfa.buildSearch(pattern_arena.allocator(), scratch, &compiled);
        const onepass_dfa = try dfa.buildOnePass(pattern_arena.allocator(), scratch, &compiled);
        const program = try backtrack.compile(pattern_arena.allocator(), scratch, parsed.root, parsed.capture_count);

        return .{
            .arena = pattern_arena,
            .compiled = compiled,
            .full_dfa = full_dfa,
            .search_dfa = search_dfa,
            .onepass_dfa = onepass_dfa,
            .program = program,
            .search_ends_longest = parsed.capture_count == 0 and searchEndsLongest(parsed.root),
            .capture_count = parsed.capture_count,
        };
    }

    pub fn deinit(self: *Pattern) void {
        self.arena.deinit();
    }

    pub fn matchFull(self: *const Pattern, allocator: std.mem.Allocator, text: []const u8) !?Match {
        if (self.compiled.literal_prefix.len > 0 and !std.mem.startsWith(u8, text, self.compiled.literal_prefix)) {
            return null;
        }

        // Single-pass zero-scratch DFA + capture extraction when pattern is strictly one-pass.
        if (self.onepass_dfa) |*op| {
            var stack_slots: [32]usize = undefined;
            const slots = stack_slots[0 .. self.capture_count * 2];
            if (!op.matchSpan(&self.compiled, text, 0, text.len, slots)) return null;
            return try self.materializeMatch(allocator, text, 0, text.len, slots);
        }

        if (self.full_dfa) |*fd| {
            if (!fd.matchesFull(&self.compiled, text)) return null;
            if (self.capture_count == 0) {
                return .{
                    .start = 0,
                    .end = text.len,
                    .captures = &.{},
                };
            }
            return try self.extractCapturesMatch(allocator, text);
        }

        // Over the DFA state budget: the executor decides alone.
        return try self.extractCapturesMatch(allocator, text);
    }

    /// `regex_search` from `start`: the leftmost position where some match
    /// begins, and there the match libstdc++'s executor reports (which need
    /// not be the longest; see `regex/backtrack.zig`).
    pub fn find(self: *const Pattern, allocator: std.mem.Allocator, text: []const u8, start: usize) !?Match {
        if (start > text.len) return null;

        var from = start;
        while (from <= text.len) {
            const span = (try self.findSpan(allocator, text, from)) orelse return null;
            if (self.search_ends_longest) {
                return .{ .start = span.start, .end = span.end, .captures = &.{} };
            }
            if (try self.searchAt(allocator, text, span.start, false)) |m| return m;
            // libstdc++ found nothing where a match begins; never expected,
            // but keep scanning as `_M_search` would.
            from = span.start + 1;
        }
        return null;
    }

    /// `regex_search` with `match_continuous | match_not_null`: a non-empty
    /// match beginning exactly at `start`. `regex_iterator` (and so
    /// `builtins.split`) tries this after an empty match before stepping on.
    pub fn findNonEmptyAt(self: *const Pattern, allocator: std.mem.Allocator, text: []const u8, start: usize) !?Match {
        if (start >= text.len) return null;
        if (self.full_dfa) |*fd| {
            const longest = fd.longestMatchAt(&self.compiled, text, start) orelse return null;
            if (longest == start) return null;
            if (self.search_ends_longest) return .{ .start = start, .end = longest, .captures = &.{} };
        }
        return self.searchAt(allocator, text, start, true);
    }

    fn searchAt(self: *const Pattern, allocator: std.mem.Allocator, text: []const u8, start: usize, not_null: bool) !?Match {
        const slot_count = self.capture_count * 2;
        var stack_slots: [32]usize = undefined;
        const slots = if (slot_count <= stack_slots.len)
            stack_slots[0..slot_count]
        else
            try allocator.alloc(usize, slot_count);
        defer if (slot_count > stack_slots.len) allocator.free(slots);

        const end = (try backtrack.run(&self.program, allocator, text, start, .{
            .mode = .prefix,
            .not_null = not_null,
        }, slots)) orelse return null;
        return try self.materializeMatch(allocator, text, start, end, slots);
    }

    fn findSpan(self: *const Pattern, allocator: std.mem.Allocator, text: []const u8, start: usize) !?pike_vm.Span {
        if (self.full_dfa) |*fd| {
            // Case 1: Pattern can only match starting at byte 0 (`^...`).
            if (self.compiled.must_start_at_zero) {
                if (start > 0) return null;
                const end = fd.longestMatchAt(&self.compiled, text, 0) orelse return null;
                return .{ .start = 0, .end = end };
            }

            // Case 2: Pattern matches empty at any mid position (`a*`, `.*`, `(a|b)?`).
            // The leftmost match always begins right at `start`.
            if (self.compiled.matchesEmpty(false, false)) {
                const end = fd.longestMatchAt(&self.compiled, text, start) orelse return null;
                return .{ .start = start, .end = end };
            }

            // Case 3: General unanchored search.
            var search_pos = start;
            if (search_pos == 0 and (self.compiled.has_start_anchor or self.compiled.matchesEmpty(true, text.len == 0))) {
                if (fd.longestMatchAt(&self.compiled, text, 0)) |end| {
                    return .{ .start = 0, .end = end };
                }
                if (text.len == 0) return null;
                search_pos = 1;
            }

            if (self.search_dfa) |*sd| {
                if (sd.scan(&self.compiled, text, search_pos)) |hit| {
                    if (sd.idle_reentry) return pike_vm.findSpan(allocator, &self.compiled, text, search_pos);
                    // Common case: the leftmost match starts at `hit.earliest_start`.
                    if (fd.longestMatchAt(&self.compiled, text, hit.earliest_start)) |end| {
                        return .{ .start = hit.earliest_start, .end = end };
                    }
                    // Rare case (e.g. `a+b|c` on `"aaac"` where `a+b` started early and died):
                    // resolve exact leftmost-longest span in O(|NFA| * n) without quadratic rescanning.
                    if (try pike_vm.findSpan(allocator, &self.compiled, text, hit.earliest_start + 1)) |s| {
                        return s;
                    }
                }
                // Check zero-length end-anchored match (`$`) at `pos == text.len`.
                if (self.compiled.matchesEmpty(text.len == 0, true)) {
                    return .{ .start = text.len, .end = text.len };
                }
                return null;
            }
        }

        // DFA unavailable (budget exceeded or pure `$` pattern): linear-time Leftmost-Start NFA.
        return pike_vm.findSpan(allocator, &self.compiled, text, start);
    }

    /// `regex_match`'s captures, from libstdc++'s executor.
    fn extractCapturesMatch(self: *const Pattern, allocator: std.mem.Allocator, text: []const u8) !?Match {
        const slot_count = self.capture_count * 2;
        var stack_slots: [32]usize = undefined;
        const slots = if (slot_count <= stack_slots.len)
            stack_slots[0..slot_count]
        else
            try allocator.alloc(usize, slot_count);
        defer if (slot_count > stack_slots.len) allocator.free(slots);

        _ = (try backtrack.run(&self.program, allocator, text, 0, .{ .mode = .exact }, slots)) orelse return null;
        return try self.materializeMatch(allocator, text, 0, text.len, slots);
    }

    fn materializeMatch(
        self: *const Pattern,
        allocator: std.mem.Allocator,
        text: []const u8,
        start: usize,
        end: usize,
        slots: []const usize,
    ) !Match {
        const out_captures = try allocator.alloc(?[]const u8, self.capture_count);
        errdefer allocator.free(out_captures);
        for (0..self.capture_count) |g| {
            const s = slots[g * 2];
            const e = slots[g * 2 + 1];
            std.debug.assert((s == backtrack.no_offset) == (e == backtrack.no_offset));
            out_captures[g] = if (s != backtrack.no_offset) text[s..e] else null;
        }
        return .{
            .start = start,
            .end = end,
            .captures = out_captures,
        };
    }
};

/// Whether libstdc++'s search, which stops trying shorter loop exits once
/// any path has accepted, always ends where the longest match from the same
/// start does. True for alternatives of fixed atoms ending in at most one
/// quantified single-byte atom: such a loop runs as far as it can and then
/// accepts (or, before a `$`, can end in one place only), and every
/// alternative is explored in full. (Capture-free patterns have no
/// parentheses, so the AST is no deeper than this.)
fn searchEndsLongest(root: *parser.Node) bool {
    const branches: []const *parser.Node = if (root.tag == .alternate) root.children else &.{root};
    for (branches) |branch| {
        const terms: []const *parser.Node = if (branch.tag == .sequence) branch.children else &.{branch};
        for (terms, 0..) |term, i| {
            switch (term.tag) {
                .empty, .literal, .dot, .char_class, .anchor_start, .anchor_end => {},
                .repeat => {
                    // Only `$` may follow the loop.
                    for (terms[i + 1 ..]) |rest| if (rest.tag != .anchor_end) return false;
                    switch (term.child.?.tag) {
                        .literal, .dot, .char_class => {},
                        else => return false,
                    }
                },
                else => return false,
            }
        }
    }
    return true;
}

/// Compiled-pattern cache for `builtins.match` and `builtins.split`.
/// Keyed by the pattern text's InternId (the intern table dedupes by content).
/// Entries live until `deinit`. A compiled `Pattern` is strictly immutable after
/// `compile` (matching uses stack/per-call scratch), so concurrent workers share
/// them without locking on match or find.
pub const PatternCache = struct {
    allocator: std.mem.Allocator,
    mu: SpinMutex = .{},
    map: std.AutoHashMapUnmanaged(u32, *Pattern) = .empty,

    pub fn init(allocator: std.mem.Allocator) PatternCache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PatternCache) void {
        var it = self.map.valueIterator();
        while (it.next()) |p| {
            p.*.deinit();
            self.allocator.destroy(p.*);
        }
        self.map.deinit(self.allocator);
    }

    /// The compiled pattern for `source` (interned under `key`),
    /// compiling and caching on first use. Compile errors are not
    /// cached — they propagate each time (regex errors are terminal
    /// in practice, so the recompile cost is irrelevant).
    pub fn get(self: *PatternCache, key: u32, source: []const u8) !*const Pattern {
        self.mu.lock();
        defer self.mu.unlock();
        const gop = try self.map.getOrPut(self.allocator, key);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = self.map.remove(key);
        const p = try self.allocator.create(Pattern);
        errdefer self.allocator.destroy(p);
        p.* = try Pattern.compile(self.allocator, source);
        gop.value_ptr.* = p;
        return p;
    }
};

test {
    _ = parser;
    _ = nfa;
    _ = dfa;
    _ = pike_vm;
    _ = backtrack;
}

fn expectMatchCaptures(pattern_src: []const u8, text: []const u8, expected: []const ?[]const u8) !void {
    var pat = try Pattern.compile(std.testing.allocator, pattern_src);
    defer pat.deinit();
    const res = (try pat.matchFull(std.testing.allocator, text)) orelse return error.TestUnexpectedNull;
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), res.start);
    try std.testing.expectEqual(text.len, res.end);
    try std.testing.expectEqual(expected.len, res.captures.len);
    for (expected, res.captures) |exp, act| {
        if (exp) |e| {
            try std.testing.expect(act != null);
            try std.testing.expectEqualStrings(e, act.?);
        } else {
            try std.testing.expect(act == null);
        }
    }
}

fn expectNoMatch(pattern_src: []const u8, text: []const u8) !void {
    var pat = try Pattern.compile(std.testing.allocator, pattern_src);
    defer pat.deinit();
    try std.testing.expect((try pat.matchFull(std.testing.allocator, text)) == null);
}

test "PatternCache returns the same compiled pattern for repeated keys" {
    var cache = PatternCache.init(std.testing.allocator);
    defer cache.deinit();

    const a = try cache.get(7, "a(b|c)*");
    const b = try cache.get(7, "a(b|c)*");
    try std.testing.expectEqual(a, b);

    const other = try cache.get(9, "[[:digit:]]+");
    try std.testing.expect(a != other);

    const matched = (try a.matchFull(std.testing.allocator, "abcb")).?;
    defer matched.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("b", matched.captures[0].?);
}

test "regex match returns captures for full matches" {
    try expectMatchCaptures("(.*)e?abi.*", "gnueabihf", &.{"gnue"});
}

test "regex supports posix classes alternation and search" {
    try expectMatchCaptures("[[:space:]]*(-?[[:digit:]]+)[[:space:]]*", " -42 ", &.{"-42"});

    var split_pattern = try Pattern.compile(std.testing.allocator, "[^[:alnum:]+._?=-]+");
    defer split_pattern.deinit();
    const found = (try split_pattern.find(std.testing.allocator, "abc///def", 0)).?;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), found.start);
    try std.testing.expectEqual(@as(usize, 6), found.end);

    try expectMatchCaptures("^$|^[[:alnum:]]([[:alnum:]_-]{0,61}[[:alnum:]])?$", "nixos", &.{"ixos"});
    try expectMatchCaptures("^$|^[[:alnum:]]([[:alnum:]_-]{0,61}[[:alnum:]])?$", "", &.{null});
}

// Every C-locale class `std::regex` exposes to `builtins.match`. nixpkgs relies
// on `[:graph:]` (system printer names) and `[:print:]` (wifi PSKs), so a missing
// class aborts whole NixOS evaluations with `InvalidRegex`.
test "regex supports every POSIX bracket class" {
    try expectMatchCaptures("[[:alnum:]]+", "aZ09", &.{});
    try expectNoMatch("[[:alnum:]]+", "a-b");

    try expectMatchCaptures("[[:alpha:]]+", "aZ", &.{});
    try expectNoMatch("[[:alpha:]]+", "a1");

    try expectMatchCaptures("[[:blank:]]+", " \t", &.{});
    try expectNoMatch("[[:blank:]]+", "\n");

    try expectMatchCaptures("[[:cntrl:]]+", "\x01\x1f\x7f", &.{});
    try expectNoMatch("[[:cntrl:]]+", "a");

    try expectMatchCaptures("[[:digit:]]+", "0123", &.{});
    try expectNoMatch("[[:digit:]]+", "a1");

    try expectMatchCaptures("[[:graph:]]+", "a!~", &.{});
    try expectNoMatch("[[:graph:]]+", "a b");

    try expectMatchCaptures("[[:lower:]]+", "ab", &.{});
    try expectNoMatch("[[:lower:]]+", "aB");

    try expectMatchCaptures("[[:print:]]+", "a ~", &.{});
    try expectNoMatch("[[:print:]]+", "a\tb");

    try expectMatchCaptures("[[:punct:]]+", "!@#", &.{});
    try expectNoMatch("[[:punct:]]+", "a!");

    try expectMatchCaptures("[[:space:]]+", " \t\n", &.{});
    try expectNoMatch("[[:space:]]+", "a");

    try expectMatchCaptures("[[:upper:]]+", "AB", &.{});
    try expectNoMatch("[[:upper:]]+", "Ab");

    try expectMatchCaptures("[[:xdigit:]]+", "0aF9", &.{});
    try expectNoMatch("[[:xdigit:]]+", "g");

    // Negated classes and the nixpkgs patterns that used to fail.
    try expectMatchCaptures("[^[:graph:]]+", " \t\n", &.{});
    try expectMatchCaptures("[[:graph:]]+", "my-printer", &.{});
    try expectMatchCaptures("[[:print:]]{8,63}", "AaPNa2gt", &.{});
    try expectNoMatch("[[:print:]]{8,63}", "short");
}

// POSIX bracket expressions treat `\` as a literal member. The class `[\-]`
// therefore matches both backslash and hyphen — matching Nix `builtins.match`
// and the nixpkgs `unitNameType` pattern, which must accept unit names that
// embed systemd escapes such as `\x3d` for `=`.
test "regex char class treats backslash as literal (POSIX ERE)" {
    var slash_hyphen = try Pattern.compile(std.testing.allocator, "[\\-]+");
    defer slash_hyphen.deinit();

    const only_bs = (try slash_hyphen.matchFull(std.testing.allocator, "\\")).?;
    defer only_bs.deinit(std.testing.allocator);
    const only_hyphen = (try slash_hyphen.matchFull(std.testing.allocator, "-")).?;
    defer only_hyphen.deinit(std.testing.allocator);
    const both = (try slash_hyphen.matchFull(std.testing.allocator, "\\-\\")).?;
    defer both.deinit(std.testing.allocator);
    try std.testing.expect((try slash_hyphen.matchFull(std.testing.allocator, "a")) == null);

    // nixpkgs nixos/lib/systemd-lib.nix unitNameType (pattern text as the
    // Nix string produces it after `\\` → `\`).
    const unit_pat = "[a-zA-Z0-9@%:_.\\-]+[.](service|socket|device|mount|automount|swap|target|path|timer|scope|slice)";
    try expectMatchCaptures(
        unit_pat,
        "wireguard-mullvad0-peer-q8TC-ILZWlaydPdkJLkL-pWB8qrK0dWkKtZMGqEElh8\\x3d.service",
        &.{"service"},
    );
    try expectMatchCaptures(unit_pat, "sshd.service", &.{"service"});
}

// Nix's overall match is leftmost-longest, but its captures come from the
// first path libstdc++'s depth-first executor finds to that end: left
// alternatives first, greedy loops trying one more iteration first. Each
// expectation here was checked against Lix 2.95 and Nix 3.24.
test "regex captures follow libstdc++'s first path, not POSIX's longest submatches" {
    // Whole-match longest on alternation (`find` and `matchFull`).
    var alt1 = try Pattern.compile(std.testing.allocator, "(a|ab)");
    defer alt1.deinit();
    const f1 = (try alt1.find(std.testing.allocator, "ab", 0)).?;
    defer f1.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), f1.start);
    try std.testing.expectEqual(@as(usize, 2), f1.end);
    try std.testing.expectEqualStrings("ab", f1.captures[0].?);

    var alt2 = try Pattern.compile(std.testing.allocator, "(ab|a)");
    defer alt2.deinit();
    const f2 = (try alt2.find(std.testing.allocator, "ab", 0)).?;
    defer f2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), f2.end);
    try std.testing.expectEqualStrings("ab", f2.captures[0].?);

    // The left alternative wins whenever some path through it reaches the end;
    // POSIX would maximize group 1 ("ab") instead.
    try expectMatchCaptures("(a|ab)(bc|c)", "abc", &.{ "a", "bc" });
    try expectMatchCaptures("(ab|a)(c|bc)", "abc", &.{ "ab", "c" });
    try expectMatchCaptures("(a|ab)(c|bc)", "abc", &.{ "a", "bc" });
    try expectMatchCaptures("(ab|a)(bc|c)", "abc", &.{ "ab", "c" });
    try expectMatchCaptures("(a|ab)(c|bcd)(d*)", "abcd", &.{ "a", "bcd", "" });

    // Non-capturing greedy subexpression to the left of a capturing group must still be maximized.
    try expectMatchCaptures(".*([0-9]+)", "foo123", &.{"3"});
    try expectMatchCaptures("a*(a|aa)", "aaa", &.{"a"});
    try expectMatchCaptures("(a|b)*(a|aa)", "aaa", &.{ "a", "a" });

    // Equal-length alternation tie-break favors leftmost branch.
    try expectMatchCaptures("((a)(b)|(ab))(c|)", "abc", &.{ "ab", "a", "b", null, "c" });
    try expectMatchCaptures("((a)(bc)|(ab)(c))", "abc", &.{ "abc", "a", "bc", null, null });
    try expectMatchCaptures("(a|ab)(b|bc)d|a(bb|bbc)d", "abbcd", &.{ "ab", "bc", null });

    // Each iteration takes the first alternative that still lets the match finish.
    try expectMatchCaptures("(a|aa)*", "aaa", &.{"a"});
    try expectMatchCaptures("(a|aa|aaa)*", "aaaaa", &.{"a"});
    try expectMatchCaptures("(a?|ab)b?", "ab", &.{"a"});
}

test "captures on repeated optional nested and empty-matching groups" {
    // Repeated groups record their last match.
    try expectMatchCaptures("(a|b)*", "abba", &.{"a"});
    try expectMatchCaptures("(a(b)?)*", "aba", &.{ "a", "b" });
    try expectMatchCaptures("(a(b)?)*", "aa", &.{ "a", null });
    try expectMatchCaptures("(a)(b)?", "a", &.{ "a", null });
    try expectMatchCaptures("(a|b)?", "", &.{null});
    try expectMatchCaptures("(a?)(a?)", "a", &.{ "a", "" });
    try expectMatchCaptures("((a)(b))", "ab", &.{ "ab", "a", "b" });
    try expectMatchCaptures("(a){0}", "", &.{null});

    // Empty-matching loops: a greedy loop may enter its body twice at one
    // position (`_M_rep_once_more`), so after consuming everything it runs
    // empty iterations and the group's last value is "".
    try expectMatchCaptures("(a*)*", "", &.{""});
    try expectMatchCaptures("(a*)*", "aa", &.{""});
    try expectMatchCaptures("((a*)*)*", "", &.{ "", "" });
    try expectMatchCaptures("((a*)*)*", "aaa", &.{ "", "" });
    try expectMatchCaptures("(a?)*", "", &.{""});
    try expectMatchCaptures("(a?)*", "aa", &.{""});
    try expectMatchCaptures("(a?)+", "", &.{""});
    try expectMatchCaptures("(|a)*", "", &.{""});
    try expectMatchCaptures("(|a)*", "a", &.{""});
    try expectMatchCaptures("(|a)*a", "a", &.{""});
    try expectMatchCaptures("(|a)*a?", "a", &.{""});
    try expectMatchCaptures("(a|)*", "aa", &.{""});
    try expectMatchCaptures("(a?){2,3}", "a", &.{""});
    try expectMatchCaptures("(a?){0,3}", "a", &.{""});
    try expectMatchCaptures("(a?){0,3}", "", &.{""});
    try expectMatchCaptures("(a|ab|abc)(d|cd|bcd)", "abcd", &.{ "a", "bcd" });
    try expectMatchCaptures("([0-9]+|[0-9]+\\.[0-9]+)(.*)", "12.34foo", &.{ "12", ".34foo" });
}

fn expectFind(pattern_src: []const u8, text: []const u8, start: usize, non_empty_at: bool, expected: ?struct { usize, usize, []const ?[]const u8 }) !void {
    var pat = try Pattern.compile(std.testing.allocator, pattern_src);
    defer pat.deinit();
    const found = if (non_empty_at)
        try pat.findNonEmptyAt(std.testing.allocator, text, start)
    else
        try pat.find(std.testing.allocator, text, start);
    const exp = expected orelse return std.testing.expect(found == null);
    const m = found orelse return error.TestUnexpectedNull;
    defer m.deinit(std.testing.allocator);
    try std.testing.expectEqual(exp[0], m.start);
    try std.testing.expectEqual(exp[1], m.end);
    try std.testing.expectEqual(exp[2].len, m.captures.len);
    for (exp[2], m.captures) |e, act| {
        if (e) |want| try std.testing.expectEqualStrings(want, act.?) else try std.testing.expect(act == null);
    }
}

// `regex_search` keeps the first path that ends furthest among those it
// tries, and it stops trying greedy loop exits once a path has accepted, so
// `find` can end short of the longest match.
test "find ends where libstdc++'s search does" {
    try expectFind("(a*)(ab)*", "aabab", 0, false, .{ 0, 2, &.{ "aa", null } });
    try expectFind("(a*)(ab)*", "aabab", 3, false, .{ 3, 4, &.{ "a", null } });
    try expectFind("a*(ab)*b", "aababb", 0, false, .{ 0, 3, &.{null} });
    // Untried right alternatives are still explored, and may run longer.
    try expectFind("(a|ab)(c|bcd)(d*)", "xabcd", 0, false, .{ 1, 5, &.{ "a", "bcd", "" } });
    try expectFind("(a*)|b", "aab", 0, false, .{ 0, 2, &.{"aa"} });
    // Capture-free patterns whose loop is last take the DFA's longest end.
    try expectFind("[a-z]+", "12abc3", 0, false, .{ 2, 5, &.{} });
    try expectFind("x|y*", "yyy", 0, false, .{ 0, 3, &.{} });
    try expectFind(".{2,3}+", "bcaabbcccc", 0, false, .{ 0, 9, &.{} });

    // `match_not_null | match_continuous`, which `split` tries after an empty match.
    try expectFind("([ab]+^|aa|){1,}", "aaaaa", 0, true, .{ 0, 4, &.{""} });
    try expectFind("([ab]+^|aa|){1,}", "aaaaa", 4, true, null);
    try expectFind("(a*)", "baa", 0, true, null);
    try expectFind("(a*)", "baa", 1, true, .{ 1, 3, &.{"aa"} });
    try expectFind("a*", "aab", 3, true, null);
}

test "search ends at the longest match only for trailing single-byte loops" {
    const cases = [_]struct { []const u8, bool }{
        .{ "[^[:alnum:]+._?=-]+", true },
        .{ "\\.", true },
        .{ ", *", true },
        .{ "a|b+|c{2,4}", true },
        .{ "^x[0-9]*$", true },
        .{ "a*$b", false },
        .{ "a*b", false },
        .{ "(a)", false },
        .{ "a**", false },
    };
    for (cases) |c| {
        var pat = try Pattern.compile(std.testing.allocator, c[0]);
        defer pat.deinit();
        try std.testing.expectEqual(c[1], pat.search_ends_longest);
    }
}

test "multiline dot anchors bracket quirks and invalid regex errors" {
    // Dot matches newline; `^` and `$` anchor strictly to full string bounds.
    try expectMatchCaptures("(.*)", "a\nb", &.{"a\nb"});
    {
        var start_b = try Pattern.compile(std.testing.allocator, "^b");
        defer start_b.deinit();
        try std.testing.expect((try start_b.find(std.testing.allocator, "a\nb", 0)) == null);

        var end_a = try Pattern.compile(std.testing.allocator, "a$");
        defer end_a.deinit();
        try std.testing.expect((try end_a.find(std.testing.allocator, "a\nb", 0)) == null);
    }

    // Leading `]` and trailing `-` inside `[...]`.
    try expectMatchCaptures("([]a-]+)", "]a-]", &.{"]a-]"});

    // Invalid ERE syntax errors.
    const invalid_patterns = [_][]const u8{
        "a(b))c",
        "(abc",
        "[abc",
        "*a",
        "+a",
        "?a",
        "a\\",
        "a{3,2}",
        "[[:bogus:]]",
        "a{999999999999999999999999}",
        "a{foo}",
        "a{}",
    };
    for (invalid_patterns) |bad| {
        try std.testing.expectError(error.InvalidRegex, Pattern.compile(std.testing.allocator, bad));
    }
    try std.testing.expectError(error.RegexTooLarge, Pattern.compile(std.testing.allocator, "a{100000}"));
}

fn expectInvalid(source: []const u8) !void {
    const result = Pattern.compile(std.testing.allocator, source);
    if (result) |compiled| {
        var p = compiled;
        p.deinit();
        std.debug.print("accepted: {s}\n", .{source});
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.InvalidRegex, err);
}

// Nix compiles patterns with libstdc++'s `std::regex` (POSIX extended
// grammar), so that decides what is valid. Each case here was checked
// against `nix-instantiate --eval` (Lix 2.95).
test "regex syntax is libstdc++'s extended grammar" {
    const invalid = [_][]const u8{
        // `{` must begin a well-formed interval on an operand.
        "{",         "a{",        "a{1",         "a{,1}",         "a{,}",      "a{2,1}",
        "a{ 1}",     "a{1,2,3}",  "{1}",         "a|{1}",         "(){",       "a{2147483648}",
        // Quantifiers need an operand; anchors are not one.
        "*a",        "^*",        "^*a",         "$*",            "a|*",       "(*)",
        "a(*b)",     "(?:a)",
        // Parentheses.
            "(",           ")",             "a)",
        // Only special characters may be escaped.
               "\\",
        "\\d",       "\\w",       "\\n",         "\\]",           "\\}",       "\\a",
        "\\-",       "\\/",
        // Bracket expressions.
              "[a",          "[[",            "[]",        "[^]",
        "[z-a]",     "[a--]",     "[a-z-9]",     "[[:alpha:]-z]", "[[=a=]-z]", "[a-[.z.]]",
        "[[.z.]-a]", "[[:foo:]]", "[[:alpha:]",  "[[:alpha:",     "[[:]",      "[[:a:b:]]",
        "[[.0.]]",
        // Ranges compare signed bytes.
          "[a-\xc3]",  "[\x01-\xff]",
    };
    for (invalid) |source| try expectInvalid(source);

    // `}` and `]` are ordinary; quantifiers stack and `?` is not lazy.
    try expectMatchCaptures("a}]", "a}]", &.{});
    try expectMatchCaptures("a*?", "aa", &.{});
    try expectMatchCaptures("a**", "aa", &.{});
    try expectMatchCaptures("a+*", "", &.{});
    try expectMatchCaptures("a{1}*", "aa", &.{});
    try expectMatchCaptures("a?{2}", "a", &.{});
    try expectNoMatch("a{1}{2}", "a");
    try expectMatchCaptures("x{1,2}{3}", "xxxx", &.{});
    try expectMatchCaptures("a{01}", "a", &.{});
    // Escapes of special characters.
    try expectMatchCaptures("\\{\\.", "{.", &.{});
    try expectMatchCaptures("\\^\\$\\(\\)\\*\\+\\?\\[\\|\\\\", "^$()*+?[|\\", &.{});
    // Empty alternatives and assertions in the middle.
    try expectMatchCaptures("|a", "", &.{});
    try expectMatchCaptures("a||b", "", &.{});
    try expectNoMatch("a^", "a");

    // Brackets: `]` first, `-` first or last or as a range end, `[` alone.
    try expectMatchCaptures("[]a]", "]", &.{});
    try expectMatchCaptures("[^]a]", "b", &.{});
    try expectNoMatch("[]-a]", "b");
    try expectMatchCaptures("[]-a]", "^", &.{});
    try expectMatchCaptures("[--z]", "a", &.{});
    try expectMatchCaptures("[!--]", ",", &.{});
    try expectMatchCaptures("[a-z-]", "-", &.{});
    try expectMatchCaptures("[[:alpha:]-]", "-", &.{});
    try expectMatchCaptures("[[a]", "[", &.{});
    try expectMatchCaptures("[.a.]", ".", &.{});
    // Collating symbols, equivalence classes (which fold case) and class
    // names (case-insensitive, with `d`, `w` and `s`).
    try expectMatchCaptures("[[.a.]][[.hyphen.]-z][[.space.]]", "a- ", &.{});
    try expectMatchCaptures("[[.space.]-z]", "m", &.{});
    try expectMatchCaptures("[[.left-square-bracket.]]", "[", &.{});
    try expectMatchCaptures("[[=a=]]+", "aA", &.{});
    try expectMatchCaptures("[[=A=]]", "a", &.{});
    try expectMatchCaptures("[[=hyphen=]]", "-", &.{});
    try expectMatchCaptures("[[:W:]][[:d:]][[:BLANK:]][[:s:]]", "_1\t\n", &.{});
    try expectMatchCaptures("[[:w:]]+", "a_1", &.{});
    try expectNoMatch("[[:w:]]", "-");
    // Signed ranges: `[\xf0-a]` runs from 0xf0 through 0xff and 0x00 to `a`.
    try expectMatchCaptures("[\x80-\xff]+", "\xc3\xa9", &.{});
    try expectMatchCaptures("[\xff-\x01]", "\x01", &.{});
    try expectMatchCaptures("[\xf0-a]+", "\xf5A", &.{});
    try expectNoMatch("[\xf0-a]", "b");
    try expectMatchCaptures("[^a]", "\xc3", &.{});
}

// libstdc++ rejects a pattern whose NFA would exceed 100000 states (Nix:
// "memory limit exceeded by regular expression"). The parser counts those
// states; these boundaries were checked against Lix.
test "regex state limit follows libstdc++'s NFA size" {
    const accepted = [_][]const u8{ "a{99993}", "(ab|c){11109}", "(a{100}){951}" };
    for (accepted) |source| {
        // Within libstdc++'s limit but over this engine's; either way no
        // syntax error.
        var p = Pattern.compile(std.testing.allocator, source) catch |err| {
            try std.testing.expectEqual(error.RegexTooLarge, err);
            continue;
        };
        p.deinit();
    }
    const too_large = [_][]const u8{
        "a{99994}",      "(ab|c){11110}", "(a{100}){952}", "a{1,99999}",
        "a{2147483647}", "a{99999,1}",    "a{0,99999}",
    };
    for (too_large) |source| {
        try std.testing.expectError(error.RegexTooLarge, Pattern.compile(std.testing.allocator, source));
    }
    // The limit is checked as libstdc++ builds the NFA: in order.
    try std.testing.expectError(error.RegexTooLarge, Pattern.compile(std.testing.allocator, "a{99999}("));
    try std.testing.expectError(error.InvalidRegex, Pattern.compile(std.testing.allocator, ")a{99999}"));
}

test "captures with many groups, wide alternations and long counted repeats" {
    // More than 16 groups (past the stack slot buffer and the one-pass DFA).
    try expectMatchCaptures(
        "(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)(l)(m)(n)(o)(p)(q)(r)(s)(t)",
        "abcdefghijklmnopqrst",
        &.{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t" },
    );

    // A wide alternation.
    try expectMatchCaptures(
        "(a0|a1|a2|a3|a4|a5|a6|a7|a8|a9|aa|ab|ac|ad|ae|af|ag|ah|ai|aj)(x)",
        "ahx",
        &.{ "ah", "x" },
    );

    // Long counted repeats: one optional copy (and repeat node) per count.
    try expectMatchCaptures("([a-z]{0,160})(x)", "abcdefghijx", &.{ "abcdefghij", "x" });
    try expectMatchCaptures("a{0,80}(b)", "aaaab", &.{"b"});
}

test "OnePassDfa agrees with the libstdc++ executor on capturing patterns" {
    const cases = [_]struct { pat: []const u8, text: []const u8, expected: []const ?[]const u8 }{
        .{ .pat = "/nix/store/([0-9a-df-np-sv-z]{32})-(.*)", .text = "/nix/store/4g4g9i669dl63abpww0djbl2jxl6bwiz-hello-1.0", .expected = &.{ "4g4g9i669dl63abpww0djbl2jxl6bwiz", "hello-1.0" } },
        .{ .pat = "/nix/store/([0-9a-df-np-sv-z]{32})-(.*)", .text = "/nix/store/4g4g9i669dl63abpww0djbl2jxl6bwiz-", .expected = &.{ "4g4g9i669dl63abpww0djbl2jxl6bwiz", "" } },
        .{ .pat = "([a-z]+)", .text = "abc", .expected = &.{"abc"} },
        .{ .pat = "([a-z])+", .text = "abc", .expected = &.{"c"} },
        .{ .pat = "(a)(b)*", .text = "a", .expected = &.{ "a", null } },
        .{ .pat = "(a)(b)*", .text = "abb", .expected = &.{ "a", "b" } },
        .{ .pat = "(a(b)?)+", .text = "aba", .expected = &.{ "a", "b" } },
        .{ .pat = "([a-z]*)([0-9]*)", .text = "a1", .expected = &.{ "a", "1" } },
        .{ .pat = "([a-z]*)([0-9]*)", .text = "a", .expected = &.{ "a", "" } },
        .{ .pat = "([a-z]*)([0-9]*)", .text = "1", .expected = &.{ "", "1" } },
        .{ .pat = "([a-z]*)([0-9]*)", .text = "", .expected = &.{ "", "" } },
        .{ .pat = "(a)|b", .text = "a", .expected = &.{"a"} },
        .{ .pat = "(a)|b", .text = "b", .expected = &.{null} },
        .{ .pat = "()a", .text = "a", .expected = &.{""} },
        .{ .pat = "^(a)$", .text = "a", .expected = &.{"a"} },
    };

    for (cases) |c| {
        var pat = try Pattern.compile(std.testing.allocator, c.pat);
        defer pat.deinit();
        try std.testing.expect(pat.onepass_dfa != null);

        // Verify OnePassDfa matchFull result.
        const m = (try pat.matchFull(std.testing.allocator, c.text)).?;
        defer m.deinit(std.testing.allocator);
        try std.testing.expectEqual(c.expected.len, m.captures.len);

        // Cross-check against the executor that decides captures elsewhere.
        const vm_slots = try std.testing.allocator.alloc(usize, pat.capture_count * 2);
        defer std.testing.allocator.free(vm_slots);
        try std.testing.expect(try backtrack.run(&pat.program, std.testing.allocator, c.text, 0, .{ .mode = .exact }, vm_slots) != null);

        for (c.expected, m.captures, 0..) |exp, act, g| {
            const vm_s = vm_slots[g * 2];
            const vm_e = vm_slots[g * 2 + 1];
            const vm_cap: ?[]const u8 = if (vm_s != backtrack.no_offset) c.text[vm_s..vm_e] else null;
            if (exp) |e| {
                try std.testing.expectEqualStrings(e, act.?);
                try std.testing.expectEqualStrings(e, vm_cap.?);
            } else {
                try std.testing.expect(act == null);
                try std.testing.expect(vm_cap == null);
            }
        }
    }
}

test "find edge cases: zero-length matches anchors and tricky leftmost overlaps" {
    // Zero-length matches and stepping (`builtins.split` protocol).
    {
        var pat = try Pattern.compile(std.testing.allocator, "(a*)");
        defer pat.deinit();
        const m0 = (try pat.find(std.testing.allocator, "b", 0)).?;
        defer m0.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), m0.start);
        try std.testing.expectEqual(@as(usize, 0), m0.end);
        try std.testing.expectEqualStrings("", m0.captures[0].?);

        const m1 = (try pat.find(std.testing.allocator, "b", 1)).?;
        defer m1.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), m1.start);
        try std.testing.expectEqual(@as(usize, 1), m1.end);
        try std.testing.expectEqualStrings("", m1.captures[0].?);

        try std.testing.expect((try pat.find(std.testing.allocator, "b", 2)) == null);
    }

    // Start anchor `^` only matches at position 0 of full text, never at `start > 0`.
    {
        var pat = try Pattern.compile(std.testing.allocator, "^(a)");
        defer pat.deinit();
        const m0 = (try pat.find(std.testing.allocator, "aa", 0)).?;
        defer m0.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), m0.start);
        try std.testing.expectEqual(@as(usize, 1), m0.end);
        try std.testing.expectEqualStrings("a", m0.captures[0].?);

        try std.testing.expect((try pat.find(std.testing.allocator, "aa", 1)) == null);
        try std.testing.expect((try pat.find(std.testing.allocator, "ba", 0)) == null);
    }

    // End anchor `$` only matches at `text.len` (including standalone `$` and `a|$`).
    {
        var dollar = try Pattern.compile(std.testing.allocator, "$");
        defer dollar.deinit();
        const m = (try dollar.find(std.testing.allocator, "abc", 0)).?;
        defer m.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 3), m.start);
        try std.testing.expectEqual(@as(usize, 3), m.end);

        var end_a = try Pattern.compile(std.testing.allocator, "(a)$");
        defer end_a.deinit();
        const ma = (try end_a.find(std.testing.allocator, "aba", 0)).?;
        defer ma.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 2), ma.start);
        try std.testing.expectEqual(@as(usize, 3), ma.end);
        try std.testing.expectEqualStrings("a", ma.captures[0].?);
    }

    // Tricky unanchored leftmost cases where naive forward-only DFA fails:
    // 1. `a.*b|c` on `"xxxxacxb"` must find `"acxb"` at [4,8], NOT `"c"` at [5,6].
    {
        var pat = try Pattern.compile(std.testing.allocator, "(a.*b|c)");
        defer pat.deinit();
        const m = (try pat.find(std.testing.allocator, "xxxxacxb", 0)).?;
        defer m.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 4), m.start);
        try std.testing.expectEqual(@as(usize, 8), m.end);
        try std.testing.expectEqualStrings("acxb", m.captures[0].?);
    }

    // 2. `a+b|c` on `"aaac"` starts early on `'a'` (fails) and must still find `"c"` at [3,4].
    {
        var pat = try Pattern.compile(std.testing.allocator, "(a+b|c)");
        defer pat.deinit();
        const m = (try pat.find(std.testing.allocator, "aaac", 0)).?;
        defer m.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 3), m.start);
        try std.testing.expectEqual(@as(usize, 4), m.end);
        try std.testing.expectEqualStrings("c", m.captures[0].?);
    }

    // 3. `^a|b` on `"xb"` must skip `^a` and find `"b"` at [1,2].
    {
        var pat = try Pattern.compile(std.testing.allocator, "(^a)|(b)");
        defer pat.deinit();
        const m = (try pat.find(std.testing.allocator, "xb", 0)).?;
        defer m.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), m.start);
        try std.testing.expectEqual(@as(usize, 2), m.end);
        try std.testing.expect(m.captures[0] == null);
        try std.testing.expectEqualStrings("b", m.captures[1].?);
    }
}

test "zero-capture DFA matchFull and find perform zero heap allocations" {
    var pat = try Pattern.compile(std.testing.allocator, "[a-zA-Z0-9._-]+");
    defer pat.deinit();
    try std.testing.expect(pat.full_dfa != null);
    try std.testing.expect(pat.search_dfa != null);

    // Passing `std.testing.failing_allocator` proves the zero-capture DFA path never allocates!
    const fail_alloc = std.testing.failing_allocator;
    const m1 = (try pat.matchFull(fail_alloc, "hello-world_1.2")).?;
    defer m1.deinit(fail_alloc);
    try std.testing.expectEqual(@as(usize, 0), m1.start);
    try std.testing.expectEqual(@as(usize, 15), m1.end);

    try std.testing.expect((try pat.matchFull(fail_alloc, "no spaces!")) == null);

    const f1 = (try pat.find(fail_alloc, "///abc-1///", 0)).?;
    defer f1.deinit(fail_alloc);
    try std.testing.expectEqual(@as(usize, 3), f1.start);
    try std.testing.expectEqual(@as(usize, 8), f1.end);

    // Rejecting a capturing pattern via DFA also performs zero heap allocations!
    var cap_pat = try Pattern.compile(std.testing.allocator, "/nix/store/([0-9a-df-np-sv-z]{32})-(.*)");
    defer cap_pat.deinit();
    try std.testing.expect(cap_pat.full_dfa != null);
    try std.testing.expect((try cap_pat.matchFull(fail_alloc, "/nix/store/short-pkg")) == null);
    try std.testing.expect((try cap_pat.matchFull(fail_alloc, "/etc/passwd")) == null);
}

test "patterns exceeding the DFA state budget still match and capture" {
    // `(a|b)*a(a|b){9}` requires 2^10 = 1024 DFA states (> 256 cap).
    var pat = try Pattern.compile(std.testing.allocator, "((a|b)*)a((a|b){9})");
    defer pat.deinit();
    try std.testing.expect(pat.full_dfa == null);
    try std.testing.expect(pat.search_dfa == null);

    const ok = (try pat.matchFull(std.testing.allocator, "bbbabbbbbbbbb")).?;
    defer ok.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("bbb", ok.captures[0].?);
    try std.testing.expectEqualStrings("bbbbbbbbb", ok.captures[2].?);

    try std.testing.expect((try pat.matchFull(std.testing.allocator, "bbbbbbbbbbbbb")) == null);

    const found = (try pat.find(std.testing.allocator, "xxxbbabbbbbbbbbzzz", 0)).?;
    defer found.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), found.start);
    try std.testing.expectEqual(@as(usize, 15), found.end);
    try std.testing.expectEqualStrings("bb", found.captures[0].?);

    // Classic backtracking-killer `a?{25}a{25}` completes in linear time.
    var pathological = try Pattern.compile(std.testing.allocator, "(a?){25}a{25}");
    defer pathological.deinit();
    const res = (try pathological.matchFull(std.testing.allocator, "aaaaaaaaaaaaaaaaaaaaaaaaa")).?;
    defer res.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", res.captures[0].?);
}

test "concurrency: shared PatternCache supports parallel matchFull and find across threads" {
    var cache = PatternCache.init(std.testing.allocator);
    defer cache.deinit();

    const patterns = [_][]const u8{
        "/nix/store/([0-9a-df-np-sv-z]{32})-(.*)",
        "^$|^[[:alnum:]]([[:alnum:]_-]{0,61}[[:alnum:]])?$",
        "[a-zA-Z0-9@%:_.\\-]+[.](service|socket|target|timer)",
        "[^[:alnum:]+._?=-]+",
        "(a|ab)(bc|c)",
        "((a|b)*)a((a|b){9})",
    };

    const Worker = struct {
        fn run(c: *PatternCache, pats: []const []const u8, tid: usize) !void {
            var gpa: std.heap.DebugAllocator(.{}) = .init;
            defer std.debug.assert(gpa.deinit() == .ok);
            const alloc = gpa.allocator();

            for (0..200) |iter| {
                const idx = (iter + tid) % pats.len;
                const pat = try c.get(@intCast(idx + 1), pats[idx]);
                switch (idx) {
                    0 => {
                        const m = (try pat.matchFull(alloc, "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-hello-1.0")).?;
                        defer m.deinit(alloc);
                        try std.testing.expectEqualStrings("hello-1.0", m.captures[1].?);
                        try std.testing.expect((try pat.matchFull(alloc, "/tmp/not-store")) == null);
                    },
                    1 => {
                        const m = (try pat.matchFull(alloc, "nixos-host")).?;
                        defer m.deinit(alloc);
                        try std.testing.expectEqualStrings("ixos-host", m.captures[0].?);
                    },
                    2 => {
                        const m = (try pat.matchFull(alloc, "sshd.service")).?;
                        defer m.deinit(alloc);
                        try std.testing.expectEqualStrings("service", m.captures[0].?);
                    },
                    3 => {
                        const f = (try pat.find(alloc, "abc///def", 0)).?;
                        defer f.deinit(alloc);
                        try std.testing.expectEqual(@as(usize, 3), f.start);
                        try std.testing.expectEqual(@as(usize, 6), f.end);
                    },
                    4 => {
                        const m = (try pat.matchFull(alloc, "abc")).?;
                        defer m.deinit(alloc);
                        try std.testing.expectEqualStrings("a", m.captures[0].?);
                        try std.testing.expectEqualStrings("bc", m.captures[1].?);
                    },
                    5 => {
                        const m = (try pat.matchFull(alloc, "bbabbbbbbbbb")).?;
                        defer m.deinit(alloc);
                        try std.testing.expectEqualStrings("bb", m.captures[0].?);
                    },
                    else => unreachable,
                }
            }
        }
    };

    var threads: [6]std.Thread = undefined;
    for (&threads, 0..) |*t, tid| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ &cache, &patterns, tid });
    }
    for (threads) |t| t.join();
}

test "unanchored find starts at an optional leading atom" {
    const cases = [_]struct { pat: []const u8, text: []const u8, start: usize, end: usize }{
        .{ .pat = "T?y", .text = "aTy", .start = 1, .end = 3 },
        .{ .pat = "T?y", .text = "Ty", .start = 0, .end = 2 },
        .{ .pat = "T*y", .text = "aTy", .start = 1, .end = 3 },
        .{ .pat = "([[:upper:]]?[[:lower:]]+|[[:digit:]]+)", .text = "contentType", .start = 0, .end = 7 },
    };
    for (cases) |c| {
        var p = try Pattern.compile(std.testing.allocator, c.pat);
        defer p.deinit();
        const m = (try p.find(std.testing.allocator, c.text, 0)).?;
        defer m.deinit(std.testing.allocator);
        try std.testing.expectEqual(c.start, m.start);
        try std.testing.expectEqual(c.end, m.end);
    }
}
