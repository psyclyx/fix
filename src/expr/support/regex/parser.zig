//! POSIX Extended Regular Expression (ERE) parser and AST.
//!
//! Preserves exact Nix `builtins.match` / `builtins.split` ERE syntax:
//! - POSIX bracket classes (`[:alnum:]`, `[:alpha:]`, `[:blank:]`, `[:cntrl:]`,
//!   `[:digit:]`, `[:graph:]`, `[:lower:]`, `[:print:]`, `[:punct:]`, `[:space:]`,
//!   `[:upper:]`, `[:xdigit:]`)
//! - Literal `\` inside `[...]` (POSIX ERE rule, not PCRE escape)
//! - Interval quantifiers `{m}`, `{m,}`, `{m,n}` (malformed `{...}` falls back
//!   to literal `{`)
//! - `.` matches any byte including `\n`
//! - `^` / `$` match start / end of the full subject string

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
};

pub const ClassItemTag = enum { char, range, posix };

pub const ClassItem = struct {
    tag: ClassItemTag,
    char: u8 = 0,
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
    };
}

pub fn matchesClass(class: CharClass, c: u8) bool {
    for (class.items) |item| {
        const matched = switch (item.tag) {
            .char => c == item.char,
            .range => c >= item.range_start and c <= item.range_end,
            .posix => matchesPosixClass(item.posix, c),
        };
        if (matched) return !class.negated;
    }
    return class.negated;
}

const Parser = struct {
    source: []const u8,
    index: usize = 0,
    allocator: std.mem.Allocator,
    capture_count: usize = 0,

    fn parse(self: *Parser) anyerror!*Node {
        const root = try self.parseAlternation();
        if (!self.atEnd()) return error.InvalidRegex;
        return root;
    }

    fn parseAlternation(self: *Parser) anyerror!*Node {
        var branches: std.ArrayListUnmanaged(*Node) = .empty;
        defer branches.deinit(self.allocator);

        try branches.append(self.allocator, try self.parseSequence());
        while (self.peek() == '|') {
            self.index += 1;
            try branches.append(self.allocator, try self.parseSequence());
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.node(.{
            .tag = .alternate,
            .children = try self.allocator.dupe(*Node, branches.items),
        });
    }

    fn parseSequence(self: *Parser) anyerror!*Node {
        var nodes: std.ArrayListUnmanaged(*Node) = .empty;
        defer nodes.deinit(self.allocator);

        while (!self.atEnd()) {
            switch (self.peek()) {
                ')', '|' => break,
                else => try nodes.append(self.allocator, try self.parseRepeat()),
            }
        }
        if (nodes.items.len == 0) return self.node(.{ .tag = .empty });
        if (nodes.items.len == 1) return nodes.items[0];
        return self.node(.{
            .tag = .sequence,
            .children = try self.allocator.dupe(*Node, nodes.items),
        });
    }

    fn parseRepeat(self: *Parser) anyerror!*Node {
        const atom = try self.parseAtom();
        const repeat = try self.parseRepeatSuffix() orelse return atom;
        return self.node(.{
            .tag = .repeat,
            .child = atom,
            .repeat = repeat,
        });
    }

    fn parseRepeatSuffix(self: *Parser) anyerror!?Repeat {
        if (self.atEnd()) return null;
        const repeat: ?Repeat = switch (self.peek()) {
            '*' => .{ .min = 0, .max = null },
            '+' => .{ .min = 1, .max = null },
            '?' => .{ .min = 0, .max = 1 },
            '{' => return self.parseIntervalRepeat(),
            else => null,
        };
        const r = repeat orelse return null;
        self.index += 1;
        return r;
    }

    fn parseIntervalRepeat(self: *Parser) anyerror!?Repeat {
        const start = self.index;
        self.index += 1;

        const min = (try self.parseDecimal()) orelse {
            self.index = start;
            return null;
        };

        if (self.peek() == '}') {
            self.index += 1;
            return .{ .min = min, .max = min };
        }

        if (self.peek() != ',') {
            self.index = start;
            return null;
        }
        self.index += 1;

        const max = try self.parseDecimal();
        if (self.peek() != '}') {
            self.index = start;
            return null;
        }
        self.index += 1;

        if (max) |limit| {
            if (limit < min) return error.InvalidRegex;
        }
        return .{ .min = min, .max = max };
    }

    fn parseDecimal(self: *Parser) anyerror!?usize {
        const start = self.index;
        var value: usize = 0;
        while (!self.atEnd() and std.ascii.isDigit(self.peek())) {
            const mul = @mulWithOverflow(value, 10);
            if (mul[1] != 0) return error.InvalidRegex;
            const add = @addWithOverflow(mul[0], @as(usize, self.advance() - '0'));
            if (add[1] != 0) return error.InvalidRegex;
            value = add[0];
        }
        if (self.index == start) return null;
        return value;
    }

    fn parseAtom(self: *Parser) anyerror!*Node {
        if (self.atEnd()) return error.InvalidRegex;
        const c = self.advance();
        return switch (c) {
            '(' => self.parseGroup(),
            '[' => self.parseCharClass(),
            '.' => self.node(.{ .tag = .dot }),
            '^' => self.node(.{ .tag = .anchor_start }),
            '$' => self.node(.{ .tag = .anchor_end }),
            '\\' => self.node(.{ .tag = .literal, .literal = try self.escapedByte() }),
            '*', '+', '?' => error.InvalidRegex,
            else => self.node(.{ .tag = .literal, .literal = c }),
        };
    }

    fn parseGroup(self: *Parser) anyerror!*Node {
        const group_index = self.capture_count;
        self.capture_count += 1;
        const child = try self.parseAlternation();
        if (self.atEnd() or self.advance() != ')') return error.InvalidRegex;
        return self.node(.{
            .tag = .group,
            .child = child,
            .group_index = group_index,
        });
    }

    fn parseCharClass(self: *Parser) anyerror!*Node {
        const negated = if (self.peek() == '^') negated: {
            self.index += 1;
            break :negated true;
        } else false;

        var items: std.ArrayListUnmanaged(ClassItem) = .empty;
        defer items.deinit(self.allocator);

        while (!self.atEnd()) {
            if (self.peek() == ']' and items.items.len > 0) {
                self.index += 1;
                return self.node(.{
                    .tag = .char_class,
                    .class = .{
                        .negated = negated,
                        .items = try self.allocator.dupe(ClassItem, items.items),
                    },
                });
            }

            if (try self.parsePosixClass()) |posix| {
                try items.append(self.allocator, .{ .tag = .posix, .posix = posix });
                continue;
            }

            const first = try self.classByte();
            if (self.peek() == '-' and self.index + 1 < self.source.len and self.source[self.index + 1] != ']') {
                self.index += 1;
                const last = try self.classByte();
                try items.append(self.allocator, .{
                    .tag = .range,
                    .range_start = @min(first, last),
                    .range_end = @max(first, last),
                });
            } else {
                try items.append(self.allocator, .{ .tag = .char, .char = first });
            }
        }
        return error.InvalidRegex;
    }

    fn parsePosixClass(self: *Parser) anyerror!?PosixClass {
        if (self.index + 3 > self.source.len) return null;
        if (self.source[self.index] != '[' or self.source[self.index + 1] != ':') return null;
        const start = self.index + 2;
        var end = start;
        while (end + 1 < self.source.len) : (end += 1) {
            if (self.source[end] == ':' and self.source[end + 1] == ']') {
                const name = self.source[start..end];
                self.index = end + 2;
                if (std.mem.eql(u8, name, "alnum")) return .alnum;
                if (std.mem.eql(u8, name, "alpha")) return .alpha;
                if (std.mem.eql(u8, name, "blank")) return .blank;
                if (std.mem.eql(u8, name, "cntrl")) return .cntrl;
                if (std.mem.eql(u8, name, "digit")) return .digit;
                if (std.mem.eql(u8, name, "graph")) return .graph;
                if (std.mem.eql(u8, name, "lower")) return .lower;
                if (std.mem.eql(u8, name, "print")) return .print;
                if (std.mem.eql(u8, name, "punct")) return .punct;
                if (std.mem.eql(u8, name, "space")) return .space;
                if (std.mem.eql(u8, name, "upper")) return .upper;
                if (std.mem.eql(u8, name, "xdigit")) return .xdigit;
                return error.InvalidRegex;
            }
        }
        return null;
    }

    fn escapedByte(self: *Parser) anyerror!u8 {
        if (self.atEnd()) return error.InvalidRegex;
        return self.advance();
    }

    /// Next byte of a bracket expression body.
    ///
    /// POSIX ERE: inside `[...]`, `.` `*` `[` and `\` lose their special
    /// meaning — a backslash is a literal class member, not an escape.
    /// (Nix `builtins.match` follows this; PCRE-style `[\-]` → only `-`
    /// would reject systemd unit names that embed `\xNN` escapes, e.g.
    /// nixpkgs wireguard peer units ending in `\x3d` for base64 `=`.)
    fn classByte(self: *Parser) anyerror!u8 {
        if (self.atEnd()) return error.InvalidRegex;
        return self.advance();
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
