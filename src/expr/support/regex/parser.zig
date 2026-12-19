//! Regex parser and AST for Nix `builtins.match` / `builtins.split`.
//!
//! Nix compiles these patterns with libstdc++'s `std::regex` and its POSIX
//! `extended` grammar, so that implementation (GCC's `bits/regex_scanner.tcc`
//! and `regex_compiler.tcc`), not POSIX, defines which patterns are accepted.
//! This parser follows its grammar; matching stays POSIX leftmost-longest.
//!
//! - A backslash may only escape one of `.[\()*+?{|^$`; `\d`, `\n`, `\]`
//!   and a trailing `\` are errors.
//! - `{` always starts an interval `{m}`, `{m,}` or `{m,n}` (`m`, `n` fit
//!   in an `int`, `m <= n`); anything else, or `{` with nothing to repeat,
//!   is an error. `}` and `]` are ordinary characters.
//! - Quantifiers stack (`a**`, `a*?`, `a{1}{2}`: `?` is not lazy), but
//!   cannot follow `^`, `$`, `(` or `|`, or start the pattern.
//! - Bracket expressions: a leading `]` is a member, `\` is a literal
//!   member, `[:name:]` classes (case-insensitive, plus `d`, `w`, `s`),
//!   `[.name.]` collating symbols and `[=name=]` equivalence classes (the
//!   POSIX names of ASCII characters; `[=a=]` also matches `A`). A range's
//!   ends compare as signed `char`s and must be in order; a `-` that is not
//!   first, last or a range's end may only follow a range's start.
//! - A pattern whose libstdc++ NFA would exceed 100000 states is rejected
//!   with `error.RegexTooLarge` ("memory limit exceeded" in Nix).
//! - `.` matches any byte including `\n`; `^` / `$` match only at the
//!   start / end of the subject.

const std = @import("std");

pub const NodeTag = enum {
    empty,
    literal,
    dot,
    char_class,
    anchor_start,
    anchor_end,
    sequence,
    alternate,
    repeat,
    group,
};

pub const Repeat = struct {
    min: usize,
    max: ?usize,
};

pub const PosixClass = enum {
    alnum,
    alpha,
    blank,
    cntrl,
    digit,
    graph,
    lower,
    print,
    punct,
    space,
    upper,
    xdigit,
    /// libstdc++'s `[:w:]`: alphanumerics and `_`.
    word,
};

pub const ClassItemTag = enum { char, range, posix, equiv };

pub const ClassItem = struct {
    tag: ClassItemTag,
    /// `.char`: the byte; `.equiv`: the byte, lowercased.
    char: u8 = 0,
    /// `.range`: the ends, compared as signed `char`s.
    range_start: u8 = 0,
    range_end: u8 = 0,
    posix: PosixClass = .alnum,
};

pub const CharClass = struct {
    negated: bool,
    items: []const ClassItem,
};

pub const Node = struct {
    tag: NodeTag,
    literal: u8 = 0,
    class: CharClass = .{ .negated = false, .items = &.{} },
    children: []const *Node = &.{},
    child: ?*Node = null,
    repeat: Repeat = .{ .min = 0, .max = null },
    group_index: usize = 0,
};

pub const ParseResult = struct {
    root: *Node,
    capture_count: usize,
};

/// `_GLIBCXX_REGEX_STATE_LIMIT`: the most NFA states libstdc++ builds.
pub const state_limit = 100000;

pub fn parse(allocator: std.mem.Allocator, source: []const u8) !ParseResult {
    var parser = Parser{
        .source = source,
        .allocator = allocator,
    };
    const root = try parser.parse();
    return .{
        .root = root,
        .capture_count = parser.capture_count,
    };
}

pub fn matchesPosixClass(class: PosixClass, c: u8) bool {
    return switch (class) {
        .alnum => std.ascii.isAlphanumeric(c),
        .alpha => std.ascii.isAlphabetic(c),
        .blank => c == ' ' or c == '\t',
        .cntrl => c < 0x20 or c == 0x7f,
        .digit => std.ascii.isDigit(c),
        .graph => c >= 0x21 and c <= 0x7e,
        .lower => std.ascii.isLower(c),
        .print => c >= 0x20 and c <= 0x7e,
        .punct => std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ',
        .space => std.ascii.isWhitespace(c),
        .upper => std.ascii.isUpper(c),
        .xdigit => std.ascii.isHex(c),
        .word => std.ascii.isAlphanumeric(c) or c == '_',
    };
}

/// Class membership; compile time only (the NFA flattens classes to byte sets).
pub fn matchesClass(class: CharClass, c: u8) bool {
    for (class.items) |item| {
        const matched = switch (item.tag) {
            .char => c == item.char,
            .range => signed(item.range_start) <= signed(c) and signed(c) <= signed(item.range_end),
            .posix => matchesPosixClass(item.posix, c),
            .equiv => std.ascii.toLower(c) == item.char,
        };
        if (matched) return !class.negated;
    }
    return class.negated;
}

/// libstdc++ compares `char`s, which are signed: `[a-\xc3]` is backwards.
fn signed(c: u8) i8 {
    return @bitCast(c);
}

/// `_M_extended_spec_char`: the bytes with a meaning outside brackets, and
/// the only ones a backslash may escape.
fn isSpecial(c: u8) bool {
    return std.mem.indexOfScalar(u8, ".[\\()*+?{|^$", c) != null;
}

/// `regex_traits::lookup_classname`, which ignores case and knows `d`, `w`
/// and `s` too.
fn lookupClassName(name: []const u8) ?PosixClass {
    const names = [_]struct { []const u8, PosixClass }{
        .{ "d", .digit },     .{ "w", .word },      .{ "s", .space },
        .{ "alnum", .alnum }, .{ "alpha", .alpha }, .{ "blank", .blank },
        .{ "cntrl", .cntrl }, .{ "digit", .digit }, .{ "graph", .graph },
        .{ "lower", .lower }, .{ "print", .print }, .{ "punct", .punct },
        .{ "space", .space }, .{ "upper", .upper }, .{ "xdigit", .xdigit },
    };
    for (names) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    }
    return null;
}

/// `regex_traits::lookup_collatename`: the POSIX names of the ASCII
/// characters. Letters are their own names; `[.0.]` must be `[.zero.]`.
fn lookupCollateName(name: []const u8) ?u8 {
    const names = [128][]const u8{
        "NUL",              "SOH",                  "STX",               "ETX",
        "EOT",              "ENQ",                  "ACK",               "alert",
        "backspace",        "tab",                  "newline",           "vertical-tab",
        "form-feed",        "carriage-return",      "SO",                "SI",
        "DLE",              "DC1",                  "DC2",               "DC3",
        "DC4",              "NAK",                  "SYN",               "ETB",
        "CAN",              "EM",                   "SUB",               "ESC",
        "IS4",              "IS3",                  "IS2",               "IS1",
        "space",            "exclamation-mark",     "quotation-mark",    "number-sign",
        "dollar-sign",      "percent-sign",         "ampersand",         "apostrophe",
        "left-parenthesis", "right-parenthesis",    "asterisk",          "plus-sign",
        "comma",            "hyphen",               "period",            "slash",
        "zero",             "one",                  "two",               "three",
        "four",             "five",                 "six",               "seven",
        "eight",            "nine",                 "colon",             "semicolon",
        "less-than-sign",   "equals-sign",          "greater-than-sign", "question-mark",
        "commercial-at",    "A",                    "B",                 "C",
        "D",                "E",                    "F",                 "G",
        "H",                "I",                    "J",                 "K",
        "L",                "M",                    "N",                 "O",
        "P",                "Q",                    "R",                 "S",
        "T",                "U",                    "V",                 "W",
        "X",                "Y",                    "Z",                 "left-square-bracket",
        "backslash",        "right-square-bracket", "circumflex",        "underscore",
        "grave-accent",     "a",                    "b",                 "c",
        "d",                "e",                    "f",                 "g",
        "h",                "i",                    "j",                 "k",
        "l",                "m",                    "n",                 "o",
        "p",                "q",                    "r",                 "s",
        "t",                "u",                    "v",                 "w",
        "x",                "y",                    "z",                 "left-curly-bracket",
        "vertical-line",    "right-curly-bracket",  "tilde",             "DEL",
    };
    for (names, 0..) |candidate, c| {
        if (std.mem.eql(u8, name, candidate)) return @intCast(c);
    }
    return null;
}

/// A parsed piece of the pattern, with the number of libstdc++ NFA states
/// a copy of it takes (`_StateSeq::_M_clone` copies what is reachable,
/// which leaves out the original operand of a bounded interval).
const Piece = struct {
    node: *Node,
    reach: usize,
};

/// A token inside a bracket expression (`_Scanner::_M_scan_in_bracket`).
const BracketToken = union(enum) {
    end,
    dash,
    char: u8,
    collsym: []const u8,
    class: []const u8,
    equiv: []const u8,
};

const Parser = struct {
    source: []const u8,
    index: usize = 0,
    allocator: std.mem.Allocator,
    capture_count: usize = 0,
    /// States libstdc++'s compiler would have inserted so far, in the
    /// same order, so the limit trips where it does in Nix.
    states: usize = 0,

    fn parse(self: *Parser) anyerror!*Node {
        try self.addStates(1); // subexpression 0 begin
        const root = try self.parseAlternation();
        if (!self.atEnd()) return error.InvalidRegex;
        try self.addStates(2); // subexpression 0 end, accept
        return root.node;
    }

    fn addStates(self: *Parser, n: usize) error{RegexTooLarge}!void {
        self.states +|= n;
        if (self.states > state_limit) return error.RegexTooLarge;
    }

    fn parseAlternation(self: *Parser) anyerror!Piece {
        var branches: std.ArrayListUnmanaged(*Node) = .empty;
        defer branches.deinit(self.allocator);

        const first = try self.parseSequence();
        var reach = first.reach;
        try branches.append(self.allocator, first.node);
        while (self.peek() == '|') {
            self.index += 1;
            const branch = try self.parseSequence();
            try self.addStates(2); // join dummy, alternative
            reach +|= branch.reach +| 2;
            try branches.append(self.allocator, branch.node);
        }
        if (branches.items.len == 1) return first;
        return .{ .reach = reach, .node = try self.node(.{
            .tag = .alternate,
            .children = try self.allocator.dupe(*Node, branches.items),
        }) };
    }

    fn parseSequence(self: *Parser) anyerror!Piece {
        var nodes: std.ArrayListUnmanaged(*Node) = .empty;
        defer nodes.deinit(self.allocator);

        var reach: usize = 1;
        while (try self.parseTerm()) |term| {
            reach +|= term.reach;
            try nodes.append(self.allocator, term.node);
        }
        try self.addStates(1); // trailing dummy
        const out = switch (nodes.items.len) {
            0 => try self.node(.{ .tag = .empty }),
            1 => nodes.items[0],
            else => try self.node(.{
                .tag = .sequence,
                .children = try self.allocator.dupe(*Node, nodes.items),
            }),
        };
        return .{ .node = out, .reach = reach };
    }

    /// An assertion, or an atom and its quantifiers; null at a token that
    /// cannot start a term (`|`, `)`, a quantifier, the end).
    fn parseTerm(self: *Parser) anyerror!?Piece {
        if (self.atEnd()) return null;
        const tag: NodeTag = switch (self.peek()) {
            '^' => .anchor_start,
            '$' => .anchor_end,
            '*', '+', '?', '{', '|', ')' => return null,
            else => {
                var piece = try self.parseAtom();
                while (try self.parseQuantifier(piece.reach)) |q| {
                    piece = .{ .reach = q.reach, .node = try self.node(.{
                        .tag = .repeat,
                        .child = piece.node,
                        .repeat = q.repeat,
                    }) };
                }
                return piece;
            },
        };
        self.index += 1;
        try self.addStates(1);
        return .{ .node = try self.node(.{ .tag = tag }), .reach = 1 };
    }

    fn parseAtom(self: *Parser) anyerror!Piece {
        const c = self.advance();
        const out = switch (c) {
            '(' => return self.parseGroup(),
            '[' => try self.parseCharClass(),
            '.' => try self.node(.{ .tag = .dot }),
            '\\' => blk: {
                // `_M_eat_escape_posix`: only special characters escape.
                if (self.atEnd() or !isSpecial(self.peek())) return error.InvalidRegex;
                break :blk try self.node(.{ .tag = .literal, .literal = self.advance() });
            },
            else => try self.node(.{ .tag = .literal, .literal = c }),
        };
        try self.addStates(1);
        return .{ .node = out, .reach = 1 };
    }

    const Quantifier = struct { repeat: Repeat, reach: usize };

    /// The next quantifier on an operand whose copy takes `reach` states.
    fn parseQuantifier(self: *Parser, reach: usize) anyerror!?Quantifier {
        if (self.atEnd()) return null;
        const q: Quantifier = switch (self.peek()) {
            '*' => .{ .repeat = .{ .min = 0, .max = null }, .reach = reach +| 1 },
            '+' => .{ .repeat = .{ .min = 1, .max = null }, .reach = reach +| 1 },
            '?' => .{ .repeat = .{ .min = 0, .max = 1 }, .reach = reach +| 2 },
            '{' => return try self.parseInterval(reach),
            else => return null,
        };
        self.index += 1;
        try self.addStates(q.reach - reach);
        return q;
    }

    fn parseInterval(self: *Parser, reach: usize) anyerror!Quantifier {
        self.index += 1;
        const min = try self.parseCount() orelse return error.InvalidRegex;
        try self.addStates(1); // leading dummy
        var max: ?usize = min;
        if (self.peek() == ',') {
            self.index += 1;
            max = try self.parseCount();
        }
        if (self.peek() != '}') return error.InvalidRegex;
        self.index += 1;

        // `min` copies, then either a looping copy or `max - min` optional ones.
        try self.addStates(min *| reach);
        var total = 1 +| min *| reach;
        if (max) |limit| {
            if (limit < min) return error.InvalidRegex;
            const optional = 1 +| (limit - min) *| (reach +| 1);
            try self.addStates(optional);
            total +|= optional;
        } else {
            try self.addStates(reach +| 1);
            total +|= reach +| 1;
        }
        return .{ .repeat = .{ .min = min, .max = max }, .reach = total };
    }

    /// An interval count; `_M_cur_int_value` rejects one that overflows an `int`.
    fn parseCount(self: *Parser) error{InvalidRegex}!?usize {
        const start = self.index;
        var value: i32 = 0;
        while (!self.atEnd() and std.ascii.isDigit(self.peek())) {
            value = std.math.mul(i32, value, 10) catch return error.InvalidRegex;
            value = std.math.add(i32, value, self.advance() - '0') catch return error.InvalidRegex;
        }
        if (self.index == start) return null;
        return @intCast(value);
    }

    fn parseGroup(self: *Parser) anyerror!Piece {
        const group_index = self.capture_count;
        self.capture_count += 1;
        try self.addStates(1); // subexpression begin
        const child = try self.parseAlternation();
        if (self.atEnd() or self.advance() != ')') return error.InvalidRegex;
        try self.addStates(1); // subexpression end
        return .{ .reach = child.reach +| 2, .node = try self.node(.{
            .tag = .group,
            .child = child.node,
            .group_index = group_index,
        }) };
    }

    /// `_M_insert_bracket_matcher` and `_M_expression_term`, after the `[`.
    fn parseCharClass(self: *Parser) anyerror!*Node {
        const negated = self.peek() == '^';
        if (negated) self.index += 1;

        var items: std.ArrayListUnmanaged(ClassItem) = .empty;
        defer items.deinit(self.allocator);
        // The last single character, which may yet start a range.
        var last: union(enum) { none, char: u8, class } = .none;

        // A `]` or `-` first is a character.
        var token = try self.bracketToken(true);
        switch (token) {
            .char => |c| last = .{ .char = c },
            .dash => last = .{ .char = '-' },
            else => {},
        }
        if (last != .none) token = try self.bracketToken(false);

        while (true) : (token = try self.bracketToken(false)) {
            switch (token) {
                .end => break,
                .collsym => |name| {
                    const c = lookupCollateName(name) orelse return error.InvalidRegex;
                    if (last == .char) try self.classChar(&items, last.char);
                    last = .{ .char = c };
                },
                .equiv => |name| {
                    if (last == .char) try self.classChar(&items, last.char);
                    last = .class;
                    const c = lookupCollateName(name) orelse return error.InvalidRegex;
                    try items.append(self.allocator, .{ .tag = .equiv, .char = std.ascii.toLower(c) });
                },
                .class => |name| {
                    if (last == .char) try self.classChar(&items, last.char);
                    last = .class;
                    const posix = lookupClassName(name) orelse return error.InvalidRegex;
                    try items.append(self.allocator, .{ .tag = .posix, .posix = posix });
                },
                .char => |c| {
                    if (last == .char) try self.classChar(&items, last.char);
                    last = .{ .char = c };
                },
                .dash => {
                    const next = try self.bracketToken(false);
                    if (next == .end) {
                        // A dash before `]` is a character.
                        if (last == .char) try self.classChar(&items, last.char);
                        last = .{ .char = '-' };
                        break;
                    }
                    // Otherwise it must follow a range's start.
                    const first = switch (last) {
                        .char => |c| c,
                        .class, .none => return error.InvalidRegex,
                    };
                    const end: u8 = switch (next) {
                        .char => |c| c,
                        .dash => '-',
                        else => return error.InvalidRegex,
                    };
                    if (signed(first) > signed(end)) return error.InvalidRegex;
                    try items.append(self.allocator, .{ .tag = .range, .range_start = first, .range_end = end });
                    last = .none;
                },
            }
        }
        if (last == .char) try self.classChar(&items, last.char);

        return self.node(.{
            .tag = .char_class,
            .class = .{
                .negated = negated,
                .items = try self.allocator.dupe(ClassItem, items.items),
            },
        });
    }

    fn classChar(self: *Parser, items: *std.ArrayListUnmanaged(ClassItem), c: u8) !void {
        try items.append(self.allocator, .{ .tag = .char, .char = c });
    }

    /// POSIX: inside `[...]`, `.` `*` and `\` lose their special meaning
    /// (a backslash is a literal member, not an escape; nixpkgs systemd
    /// unit names rely on `[\-]` matching `\`). `]` first is a member.
    fn bracketToken(self: *Parser, at_start: bool) error{InvalidRegex}!BracketToken {
        if (self.atEnd()) return error.InvalidRegex;
        const c = self.advance();
        return switch (c) {
            '-' => .dash,
            ']' => if (at_start) .{ .char = ']' } else .end,
            '[' => {
                if (self.atEnd()) return error.InvalidRegex;
                const delimiter = self.peek();
                if (delimiter != '.' and delimiter != ':' and delimiter != '=') return .{ .char = '[' };
                const name = try self.bracketName(delimiter);
                return switch (delimiter) {
                    '.' => .{ .collsym = name },
                    ':' => .{ .class = name },
                    else => .{ .equiv = name },
                };
            },
            else => .{ .char = c },
        };
    }

    /// The name in `[:name:]`, `[.name.]` or `[=name=]`, from the delimiter
    /// after `[`: it runs to the next delimiter, which `]` must follow.
    fn bracketName(self: *Parser, delimiter: u8) error{InvalidRegex}![]const u8 {
        const start = self.index + 1;
        const end = std.mem.indexOfScalarPos(u8, self.source, start, delimiter) orelse return error.InvalidRegex;
        if (end + 1 >= self.source.len or self.source[end + 1] != ']') return error.InvalidRegex;
        self.index = end + 2;
        return self.source[start..end];
    }

    fn node(self: *Parser, value: Node) anyerror!*Node {
        const out = try self.allocator.create(Node);
        out.* = value;
        return out;
    }

    fn atEnd(self: *const Parser) bool {
        return self.index >= self.source.len;
    }

    fn peek(self: *const Parser) u8 {
        return if (self.atEnd()) 0 else self.source[self.index];
    }

    fn advance(self: *Parser) u8 {
        const c = self.source[self.index];
        self.index += 1;
        return c;
    }
};
