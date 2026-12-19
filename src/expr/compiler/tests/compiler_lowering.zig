const std = @import("std");
const testing = std.testing;
const Engine = @import("../../evaluator.zig").Engine;
const disasm = @import("../../tooling/bytecode.zig").disasm;
const effects = @import("../../effects.zig");

/// One decoded disassembler line: the opcode name and its 0-based position
/// in the (depth-first, recursive) disassembly of `source`'s compiled
/// chunk graph. Lets tests assert on opcode-sequence ordering (e.g. "the
/// jump falls between the two operand pushes") without hand-decoding the
/// bytecode stream or pinning byte offsets.
const OpLine = struct { name: []const u8, index: usize };

/// Compile `source` with a fresh single-threaded `Engine`, recursively
/// disassemble every reachable chunk via the real disassembler, and split
/// the result into per-line opcode names in program order. The caller owns
/// the returned text buffer (`text`) and must free it; `lines` borrows from
/// it.
const Disassembly = struct {
    text: []u8,
    lines: []OpLine,

    fn deinit(self: *Disassembly, allocator: std.mem.Allocator) void {
        allocator.free(self.lines);
        allocator.free(self.text);
    }

    /// First line whose opcode is exactly `name`.
    fn find(self: *const Disassembly, name: []const u8) ?usize {
        for (self.lines) |line| {
            if (std.mem.eql(u8, line.name, name)) return line.index;
        }
        return null;
    }

    fn contains(self: *const Disassembly, name: []const u8) bool {
        return self.find(name) != null;
    }

    fn count(self: *const Disassembly, name: []const u8) usize {
        var total: usize = 0;
        for (self.lines) |line| if (std.mem.eql(u8, line.name, name)) {
            total += 1;
        };
        return total;
    }
};

fn disassemble(ev: *Engine, source: []const u8) !Disassembly {
    const chunk_id = try ev.compileSource(source, null);
    const target = ev.getChunk(chunk_id).?;
    const symbols = disasm.Symbols{ .intern = ev.internTable(), .registry = ev.chunkRegistry() };
    const options = disasm.Options{ .recurse = true, .max_depth = 16 };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try disasm.writeChunk(testing.allocator, &out.writer, chunk_id, target, symbols, options);
    const text = try out.toOwnedSlice();
    errdefer testing.allocator.free(text);

    var lines: std.ArrayListUnmanaged(OpLine) = .empty;
    errdefer lines.deinit(testing.allocator);
    var it = std.mem.splitScalar(u8, text, '\n');
    var idx: usize = 0;
    while (it.next()) |raw_line| : (idx += 1) {
        // Every body line starts with the chunk left-margin guide "│ "; strip it.
        const line = if (std.mem.startsWith(u8, raw_line, "│ ")) raw_line["│ ".len..] else raw_line;
        // Instruction lines are "  xxxx  opname<spaces...>operands"; every
        // other line (headers, constants, blanks) starts differently.
        if (line.len < 8 or line[0] != ' ' or line[1] != ' ') continue;
        const hex = line[2..6];
        if (!std.mem.eql(u8, line[6..8], "  ")) continue;
        var hex_ok = true;
        for (hex) |c| {
            if (!std.ascii.isHex(c)) hex_ok = false;
        }
        if (!hex_ok) continue;
        const rest = std.mem.trimStart(u8, line[8..], " ");
        const name_end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        try lines.append(testing.allocator, .{ .name = rest[0..name_end], .index = idx });
    }
    return .{ .text = text, .lines = try lines.toOwnedSlice(testing.allocator) };
}

test "compileBinary emits the runtime add opcode for non-literal operands" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // Locals (lambda params), not literals, so the `+` can't constant-fold
    // — the runtime `int_add` opcode must actually be emitted.
    var d = try disassemble(&ev, "a: b: a + b");
    defer d.deinit(testing.allocator);
    try testing.expect(d.contains("int_add"));
}

test "compileBinary emits the runtime sub/mul/div opcodes for non-literal operands" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var sub_d = try disassemble(&ev, "a: b: a - b");
    defer sub_d.deinit(testing.allocator);
    try testing.expect(sub_d.contains("int_sub"));

    var mul_d = try disassemble(&ev, "a: b: a * b");
    defer mul_d.deinit(testing.allocator);
    try testing.expect(mul_d.contains("int_mul"));

    var div_d = try disassemble(&ev, "a: b: a / b");
    defer div_d.deinit(testing.allocator);
    try testing.expect(div_d.contains("int_div"));
}

test "compileBinary emits comparison opcodes for non-literal operands" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var lt_d = try disassemble(&ev, "a: b: a < b");
    defer lt_d.deinit(testing.allocator);
    try testing.expect(lt_d.contains("cmp_lt"));

    var eq_d = try disassemble(&ev, "a: b: a == b");
    defer eq_d.deinit(testing.allocator);
    try testing.expect(eq_d.contains("cmp_eq"));
}

test "fully applied operator-equivalent builtins lower to VM opcodes" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    const cases = [_]struct { source: []const u8, opcode: []const u8 }{
        .{ .source = "a: b: builtins.sub a b", .opcode = "int_sub" },
        .{ .source = "a: b: builtins.mul a b", .opcode = "int_mul" },
        .{ .source = "a: b: builtins.div a b", .opcode = "int_div" },
        .{ .source = "a: b: builtins.lessThan a b", .opcode = "cmp_lt" },
        .{ .source = "s: builtins.getAttr \"x\" s", .opcode = "loc_get_attr" },
        .{ .source = "s: builtins.hasAttr \"x\" s", .opcode = "attr_has_strict" },
    };
    for (cases) |case| {
        var d = try disassemble(&ev, case.source);
        defer d.deinit(testing.allocator);
        try testing.expect(d.contains(case.opcode));
        try testing.expect(!d.contains("call_n"));
        try testing.expect(!d.contains("call_tail_n"));
        try testing.expect(!d.contains("push_builtins"));
    }
}

test "builtin opcode lowering requires saturation and the global builtins set" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var partial = try disassemble(&ev, "builtins.sub 1");
    defer partial.deinit(testing.allocator);
    try testing.expect(partial.contains("push_builtins"));
    try testing.expect(partial.contains("call") or partial.contains("call_tail"));

    var shadowed = try disassemble(&ev, "let builtins = { sub = a: b: 42; }; in builtins.sub 1 2");
    defer shadowed.deinit(testing.allocator);
    try testing.expect(shadowed.contains("call_n") or shadowed.contains("call_tail_n"));
    try testing.expect(!shadowed.contains("int_sub"));
}

test "inherit-from group compiles one shared source thunk" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var d = try disassemble(&ev, "let inherit (builtins.trace \"once\" { a = 1; b = 2; }) a b; in a + b");
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), d.count("thunk_attr"));
    // The source application exists in one child chunk, not one clone per
    // inherited name.
    try testing.expectEqual(@as(usize, 1), d.count("push_builtins"));
}

test "static literal selection skips attrset construction" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var selected = try disassemble(&ev, "({ a = 1; b = builtins.throw \"unused\"; }).a");
    defer selected.deinit(testing.allocator);
    try testing.expect(!selected.contains("attrs_new"));
    try testing.expect(!selected.contains("attrs_new_srt"));
    try testing.expect(!selected.contains("attrs_new_named_srt"));
    try testing.expect(!selected.contains("attr_get"));
    try testing.expect(!selected.contains("push_builtins"));

    var nested = try disassemble(&ev, "({ a = { b = 2; c = 3; }; x = 4; }).a.b");
    defer nested.deinit(testing.allocator);
    try testing.expect(!nested.contains("attrs_new"));
    try testing.expect(!nested.contains("attr_get"));

    // Dynamic keys and recursive sets keep the general construction path.
    var dynamic = try disassemble(&ev, "name: ({ ${name} = 1; a = 2; }).a");
    defer dynamic.deinit(testing.allocator);
    try testing.expect(dynamic.contains("attrs_new"));
    var recursive = try disassemble(&ev, "(rec { a = 1; }).a");
    defer recursive.deinit(testing.allocator);
    try testing.expect(recursive.contains("attrs_new_named_srt") or recursive.contains("attrs_new_named_pos_srt"));
}

test "static literal membership emits a boolean without member code" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var present = try disassemble(&ev, "({ a = builtins.throw \"unused\"; } ? a)");
    defer present.deinit(testing.allocator);
    try testing.expect(present.contains("push_true"));
    try testing.expect(!present.contains("attr_has_path"));
    try testing.expect(!present.contains("push_builtins"));

    var missing = try disassemble(&ev, "({ a = 1; } ? b)");
    defer missing.deinit(testing.allocator);
    try testing.expect(missing.contains("push_false"));
    try testing.expect(!missing.contains("attr_has_path"));
}

test "repeated constants share one chunk-pool index" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var d = try disassemble(&ev, "x: x + 7 + 7");
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), d.count("push_const"));
    try testing.expect(std.mem.indexOf(u8, d.text, "push_const #0") != null);
    try testing.expect(std.mem.indexOf(u8, d.text, "push_const #1") == null);
}

test "empty containers lower to shared singleton constants" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var attrs = try disassemble(&ev, "{}");
    defer attrs.deinit(testing.allocator);
    try testing.expect(attrs.contains("push_const_ret"));
    try testing.expect(!attrs.contains("attrs_new"));
    try testing.expect(!attrs.contains("attrs_new_srt"));

    var list = try disassemble(&ev, "[]");
    defer list.deinit(testing.allocator);
    try testing.expect(list.contains("push_const_ret"));
    try testing.expect(!list.contains("list_new"));

    // Repeated empties reuse the same two constant-pool entries; the outer
    // populated list is the only runtime container construction.
    var repeated = try disassemble(&ev, "[ {} {} [] [] ]");
    defer repeated.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, repeated.text, "2 consts") != null);
    try testing.expectEqual(@as(usize, 4), repeated.count("push_const"));
    try testing.expectEqual(@as(usize, 1), repeated.count("list_new"));
}

test "right-associated list concatenation lowers to one n-ary opcode" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var chain = try disassemble(&ev, "a: b: c: a ++ b ++ c");
    defer chain.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), chain.count("list_cat_n"));
    try testing.expectEqual(@as(usize, 0), chain.count("list_cat"));

    // Explicit left grouping retains its two binary operations: flattening it
    // would change when the first concatenation's type error is observed.
    var grouped = try disassemble(&ev, "a: b: c: (a ++ b) ++ c");
    defer grouped.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), grouped.count("list_cat_n"));
    try testing.expectEqual(@as(usize, 2), grouped.count("list_cat"));
}

test "compileBinary folds literal-on-literal arithmetic to a constant instead of emitting an opcode" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    var d = try disassemble(&ev, "1 + 2");
    defer d.deinit(testing.allocator);
    try testing.expect(!d.contains("int_add"));
    try testing.expect(d.contains("push_const") or d.contains("push_const_ret"));
}

test "folding stops at max_fold_depth and leaves the rest of the chain to the runtime" {
    const fold = @import("../fold.zig");
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const terms = fold.max_fold_depth + 50;
    var src: std.ArrayListUnmanaged(u8) = .empty;
    defer src.deinit(testing.allocator);
    try src.append(testing.allocator, '1');
    for (1..terms) |_| try src.appendSlice(testing.allocator, "+1");

    var d = try disassemble(&ev, src.items);
    defer d.deinit(testing.allocator);
    try testing.expect(d.contains("int_add"));

    var ev2 = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev2.deinit();
    const result = try ev2.evaluate(src.items);
    try testing.expectEqual(@as(i64, terms), result.asInt());
}

test "compileAnd emits a jump strictly between the two operand pushes" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // Uncurried two-param lambda: both `a` and `b` compile to `loc_get`
    // reads in one chunk, so the two occurrences bracket the jump.
    var d = try disassemble(&ev, "a: b: a && b");
    defer d.deinit(testing.allocator);

    const jump_line = d.find("jump_false").?;
    var first_local: ?usize = null;
    var second_local: ?usize = null;
    for (d.lines) |line| {
        if (!std.mem.eql(u8, line.name, "loc_get")) continue;
        if (first_local == null) {
            first_local = line.index;
        } else if (second_local == null) {
            second_local = line.index;
        }
    }
    try testing.expect(first_local.? < jump_line);
    try testing.expect(jump_line < second_local.?);
}

test "compileOr emits a jump strictly between the two operand pushes" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    var d = try disassemble(&ev, "a: b: a || b");
    defer d.deinit(testing.allocator);

    const false_jump_line = d.find("jump_false").?;
    const end_jump_line = d.find("jump").?;
    try testing.expect(false_jump_line < end_jump_line);

    var first_local: ?usize = null;
    var second_local: ?usize = null;
    for (d.lines) |line| {
        if (!std.mem.eql(u8, line.name, "loc_get")) continue;
        if (first_local == null) {
            first_local = line.index;
        } else if (second_local == null) {
            second_local = line.index;
        }
    }
    // Left operand precedes both jumps; right operand follows both.
    try testing.expect(first_local.? < false_jump_line);
    try testing.expect(end_jump_line < second_local.?);
}

test "&& never evaluates its right-hand side when the left side is false" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // If `1/0` were evaluated, this would raise DivisionByZero.
    const v = try ev.evaluate("false && (1 / 0 == 0)");
    try testing.expect(v.isBool());
    try testing.expect(!v.asBool());
}

test "|| never evaluates its right-hand side when the left side is true" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const v = try ev.evaluate("true || (1 / 0 == 0)");
    try testing.expect(v.isBool());
    try testing.expect(v.asBool());
}

test "&& does evaluate its right-hand side when the left side is true" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    try testing.expectError(error.DivisionByZero, ev.evaluate("true && (1 / 0 == 0)"));
}

test "|| does evaluate its right-hand side when the left side is false" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    try testing.expectError(error.DivisionByZero, ev.evaluate("false || (1 / 0 == 0)"));
}

test "compileLambda and compileLambdaAttrs produce different chunk shapes" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    var value_lambda = try disassemble(&ev, "x: x");
    defer value_lambda.deinit(testing.allocator);
    var attrs_lambda = try disassemble(&ev, "{ x }: x");
    defer attrs_lambda.deinit(testing.allocator);

    // Only the attrset-pattern lambda validates its argument shape.
    try testing.expect(!value_lambda.contains("attr_bind"));
    try testing.expect(attrs_lambda.contains("attr_bind"));

    // Both compile to a top-level closure creation over a nested body chunk.
    try testing.expect(value_lambda.contains("closure"));
    try testing.expect(attrs_lambda.contains("closure"));
}

test "applying a non-callable value raises NotCallable instead of panicking" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    try testing.expectError(error.NotCallable, ev.evaluate("(1) 2"));
}

test "duplicate let bindings raise a parse error instead of panicking" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    try testing.expectError(error.ParseError, ev.evaluate("let x = 1; x = 2; in x"));
}

test "scope nesting past a byte's range compiles instead of wrapping the depth counter" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // Every `with` body opens a lexical scope, and Nix nests them without a
    // ceiling. When `scope_depth` was a u8 the 256th increment overflowed
    // (Debug) or wrapped, leaving `endScope` popping locals against a bogus
    // depth (ReleaseFast).
    const deep = try ev.evaluate(
        @as([300 * "with { a = 1; }; ".len]u8, @bitCast(@as([300]["with { a = 1; }; ".len]u8, @splat("with { a = 1; }; ".*)))) ++ "42",
    );
    try testing.expectEqual(@as(i64, 42), deep.asInt());
    // Resolving a name THROUGH the chain is bounded separately: `with_lookup`
    // encodes its scope count in one byte, and must stay a clean error.
    try testing.expectError(error.TooManyWithScopes, ev.evaluate(
        @as([256 * "with { a = 1; }; ".len]u8, @bitCast(@as([256]["with { a = 1; }; ".len]u8, @splat("with { a = 1; }; ".*)))) ++ "a",
    ));
}

test "dynamic-name bindings move only within an unchanged with-chain" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `x = v` resolves v through the OUTER with. Its use inside the inner
    // `with { v = 2; }` must NOT inline the bare `v` there (it would read
    // the inner scope): fix must agree with Nix's 1, not 2. Regression for
    // the with-mark log-clock bug (a with body with no binders was
    // invisible to the crossing check).
    const crossed = try ev.evaluate("with { v = 1; }; let x = v; in (with { v = 2; }; x)");
    try testing.expectEqual(@as(i64, 1), crossed.asInt());
    // Within the SAME with-chain the binding is free to move (sink/inline):
    // same value at both positions.
    const same_chain = try ev.evaluate("with { v = 5; }; let x = v; in x + x");
    try testing.expectEqual(@as(i64, 10), same_chain.asInt());
}

test "strict prefix continues through a saturated call to a sibling lambda" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `f`'s body demands y (the parameter) — the callee-aware prefix
    // eagerizes `y` at the header. Observable soundness guarantees: a
    // parameter the body does NOT force stays lazy (no throw), and error
    // order under tryEval follows body demand order.
    const unforced = try ev.evaluate("let f = x: y: y; a = builtins.throw \"A\"; b = 2; in f a b");
    try testing.expectEqual(@as(i64, 2), unforced.asInt());
    const order = try ev.evaluate("(builtins.tryEval (let f = x: y: x - y; a = builtins.throw \"A\"; b = 1 / 0; in f a b)).success");
    try testing.expect(!order.asBool());
}

test "alias inlining then sinking cannot capture a rebinding of the alias target" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // Regression (found by the nixpkgs differential, build-rust-crate shape):
    // pass A rewrites `x_` inside `o`'s RHS to a fresh `x` identifier; pass B
    // then sinks single-use `o` into the inner let, where `x` is REBOUND.
    // Without folding the alias target into `o`'s free-name set, the sink's
    // shadow check tested the stale `x_` and created a recursive knot
    // (`x = x + 1`) — a false RecursiveThunk.
    const v = try ev.evaluate("(x: let x_ = x; o = x_ + 1; in let x = o; in x) 5");
    try testing.expectEqual(@as(i64, 6), v.asInt());
}

// ---- let lowering characterization: laziness, sharing, error ordering -----
//
// Guardrails for an upcoming let-optimization pass: these lock down
// OBSERVABLE semantics (values, error identity, trace counts) rather than
// bytecode shapes, so the pass is free to change codegen as long as none of
// these regress.

/// Records `builtins.trace`/`builtins.warn` effects via `Engine.setEffectSink`
/// (mirrors `EffectCapture` in `eval/tests/builtin_errors.zig`) so a test can
/// assert an effect fired a specific number of times, not just that the
/// final value looks right.
const EffectCapture = struct {
    count: usize = 0,
    lengths: [8]usize = undefined,
    messages: [8][128]u8 = undefined,

    fn emit(raw: ?*anyopaque, _: effects.Kind, text: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (self.count == self.messages.len or text.len > self.messages[0].len)
            @panic("effect capture overflow");
        self.lengths[self.count] = text.len;
        @memcpy(self.messages[self.count][0..text.len], text);
        self.count += 1;
    }

    fn message(self: *const @This(), index: usize) []const u8 {
        return self.messages[index][0..self.lengths[index]];
    }
};

test "a let binding referenced twice in the body is forced once and shared" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    const result = try ev.evaluate("let x = builtins.trace \"eval-x\" (1 + 1); in x + x");
    try testing.expectEqual(@as(i64, 4), result.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
    try testing.expectEqualStrings("eval-x", capture.message(0));
}

test "a let binding captured by a closure is shared across separate calls" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    // `x` is captured (not re-evaluated) by every call to `f`; only the
    // argument varies per call.
    const result = try ev.evaluate("let x = builtins.trace \"once\" 5; f = y: x + y; in f 1 + f 2");
    try testing.expectEqual(@as(i64, 13), result.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
}

test "an unused let binding is never forced even though it would error" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const result = try ev.evaluate("let x = builtins.throw \"boom\"; in 42");
    try testing.expectEqual(@as(i64, 42), result.asInt());
}

test "the untaken branch of an if inside a let body stays unforced" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const result = try ev.evaluate("let x = builtins.throw \"boom\"; in if true then 1 else x");
    try testing.expectEqual(@as(i64, 1), result.asInt());
}

test "tryEval catches an eagerly thrown left operand ahead of a lazy division error on the right" {
    // `+` forces its left operand before its right operand, so the throw
    // (from a plain let binding, not a dotted/merged group) wins the race
    // against the division error latent in `x` — matches Lix/Nix.
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const success = try ev.evaluate("let x = 1 / 0; in (builtins.tryEval ((builtins.throw \"t\") + x)).success");
    try testing.expect(success.isBool());
    try testing.expect(!success.asBool());

    // The whole evaluation must not abort with DivisionByZero either —
    // tryEval's catch has to run before `x` is ever forced.
    _ = try ev.evaluate("let x = 1 / 0; in builtins.tryEval ((builtins.throw \"t\") + x)");
}

test "an alias binding shares evaluation with the name it aliases" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    const result = try ev.evaluate("let x = builtins.trace \"v\" 7; y = x; in y + x + y");
    try testing.expectEqual(@as(i64, 21), result.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
}

test "nested lambda parameters shadow same-named outer let bindings entirely" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // Both `y` and `x` are re-bound by `f`'s own parameters, so the body
    // resolves to the innermost params (2 + 3), never touching the outer
    // `y = 1;`/`x = 100;` let bindings.
    const result = try ev.evaluate("let y = 1; f = (y: x: x + y); x = 100; in f 2 3");
    try testing.expectEqual(@as(i64, 5), result.asInt());
}

test "a plain let binding may forward-reference a sibling defined later" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const result = try ev.evaluate("let b = a + 1; a = 1; in b");
    try testing.expectEqual(@as(i64, 2), result.asInt());
}

test "an inherit-from source shared by two names is evaluated exactly once" {
    // Complements "inherit-from group compiles one shared source thunk"
    // above (a bytecode-shape assertion) with the observable effect: the
    // shared source thunk's side effect fires once, not once per name.
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    const result = try ev.evaluate("let inherit (builtins.trace \"src\" { a = 1; b = 2; }) a b; in a + b");
    try testing.expectEqual(@as(i64, 3), result.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
    try testing.expectEqualStrings("src", capture.message(0));
}

test "a name split across two dotted let-binding statements merges into one attrset" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const result = try ev.evaluate("let a.x = 1; a.y = 2; in a.x + a.y");
    try testing.expectEqual(@as(i64, 3), result.asInt());
}

test "a lexically bound name takes priority over an enclosing with" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const result = try ev.evaluate("let x = 1; in with { x = 2; }; x");
    try testing.expectEqual(@as(i64, 1), result.asInt());
}

test "a with-introduced name is visible inside a nested let's bindings" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const result = try ev.evaluate("with { z = 5; }; let q = z; in q");
    try testing.expectEqual(@as(i64, 5), result.asInt());
}

test "a let binding captured by a mapped lambda is forced once, not once per element" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    const result = try ev.evaluate("let c = builtins.trace \"c\" 3; in map (i: c + i) [1 2 3]");
    try ev.forceDeep(result);
    try testing.expectEqual(@as(usize, 1), capture.count);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try ev.writeValue(&out.writer, result);
    const rendered = try out.toOwnedSlice();
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings("[ 4 5 6 ]", rendered);
}

test "tryEval catches a throw reached by forcing a let body" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const success = try ev.evaluate("(builtins.tryEval (let x = builtins.throw \"x\"; in x + 1)).success");
    try testing.expect(success.isBool());
    try testing.expect(!success.asBool());
}

test "tryEval catches a throw reached only by demanding an unused-looking let binding" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const success = try ev.evaluate("let x = builtins.throw \"x\"; in (builtins.tryEval x).success");
    try testing.expect(success.isBool());
    try testing.expect(!success.asBool());
}

// ---- let-float bytecode-shape tests ----------------------------------
//
// `let_float.zig` rewrites a `let` before lowering (dead-binding cascade,
// literal/alias inlining, single-use sinking, branch-local floating,
// nested-let flattening); `let.zig`'s strict-prefix eager elision then
// evaluates provably-forced bindings straight into their slots. These lock
// down the resulting bytecode SHAPES the two passes are meant to produce
// (no binding thunk where one is proven unnecessary), complementing the
// observable-semantics guardrails above.

/// True when any thunk-creating opcode (`thunk`, `thunk_w`, `thunk_st`,
/// `thunk_st_cell`, `thunk_w_st`, `thunk_w_st_cell`, `thunk_attr`,
/// `thunk_attr_w`, `thunk_arg`, `thunk_shell`) appears anywhere in the
/// disassembly — every one of these names starts with "thunk".
fn anyThunkOp(d: *const Disassembly) bool {
    for (d.lines) |line| {
        if (std.mem.startsWith(u8, line.name, "thunk")) return true;
    }
    return false;
}

test "let-float sinks a single-use binding to its use site, eliding its thunk entirely" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `b` has exactly one live use (`x + b`) in an at-most-once region, so
    // single-use sinking moves its RHS straight to the use site: no binding
    // slot, no thunk, just the multiply feeding the add.
    var d = try disassemble(&ev, "x: let b = x * 2; in x + b");
    defer d.deinit(testing.allocator);
    try testing.expect(!anyThunkOp(&d));
    try testing.expect(d.contains("int_mul"));
    try testing.expect(d.contains("int_add"));
}

test "let-float's strict prefix collapses a multi-use dependency chain to zero thunks" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `a` is used twice (by `b`'s RHS and the body), so it can't sink and
    // must keep a real slot — but `b` itself has exactly ONE live use in
    // the body, so single-use sinking claims it before the strict prefix
    // ever considers it: `b`'s RHS moves straight to its use site instead
    // of getting its own slot. Net effect either way is the same: `a`
    // evaluates eagerly into its slot, `b`'s multiply happens inline at the
    // `+`, and nothing is ever thunked.
    var d = try disassemble(&ev, "x: let a = x + 1; b = a * 2; in a + b");
    defer d.deinit(testing.allocator);
    try testing.expect(!anyThunkOp(&d));
    try testing.expect(d.contains("int_add"));
    try testing.expect(d.contains("int_mul"));
    try testing.expectEqual(@as(usize, 1), d.count("loc_set"));
}

test "let-float leaves runtime-adaptive thunk_arg in place for a dynamic-dispatch chain" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `f` is an unresolved parameter, so `f input`/`f a`/`f b` are all
    // dynamic calls: their arguments lower to `thunk_arg` (the runtime picks
    // eager-vs-lazy per call), but no binding ever gets an unconditional
    // `thunk`/`thunk_st` — the calls themselves gate everything.
    var d = try disassemble(&ev, "f: input: let a = f input; b = f a; in f b");
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), d.count("thunk_st"));
    try testing.expectEqual(@as(usize, 0), d.count("thunk"));
    try testing.expectEqual(@as(usize, 0), d.count("thunk_w"));
    try testing.expect(d.contains("thunk_arg"));
}

test "let-float collapses an alias binding into its target with no separate slot" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `y = x;` is a duplicable alias: every use of `y` is replaced by a
    // fresh read of `x` instead of getting its own binding slot. Only `x`'s
    // computation is ever stored (one `loc_set`); all three consuming reads
    // (`y`, `y`, `x`) read that same slot.
    var d = try disassemble(&ev, "let x = builtins.length [ 1 2 ]; y = x; in y + y + x");
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), d.count("loc_set"));
    try testing.expectEqual(@as(usize, 3), d.count("loc_get"));
}

test "let-float drops a dead-binding cascade entirely" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `a` is only referenced by the dead `b`, so both drop from the
    // compiled chunk: the body reduces to the bare literal, no thunk survives.
    var d = try disassemble(&ev, "let a = builtins.throw \"a\"; b = a + 1; in 42");
    defer d.deinit(testing.allocator);
    try testing.expect(!anyThunkOp(&d));

    const result = try ev.evaluate("let a = builtins.throw \"a\"; b = a + 1; in 42");
    try testing.expectEqual(@as(i64, 42), result.asInt());
}

test "let-float inlines a literal binding across a lambda boundary, leaving no capture" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `y = 1;` is a literal: every use, including one inside the nested
    // lambda `x: x + y`, is replaced by a fresh copy of the literal. The
    // inner chunk therefore captures nothing — no upvalue list, no
    // `closure_cap`, no `up_get` — it's a plain zero-capture `closure`.
    var d = try disassemble(&ev, "let y = 1; in x: x + y");
    defer d.deinit(testing.allocator);
    try testing.expect(d.contains("closure"));
    try testing.expect(!d.contains("closure_cap"));
    try testing.expect(!d.contains("up_get"));
}

test "let-float floats a branch-local binding so its slot is set only inside the taken branch" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // Every live use of `x` sits under the `then` branch, so it floats into
    // a synthetic let wrapping that branch: its slot is filled strictly
    // after the `jump_false` that skips the branch entirely. (`x` mentions
    // the param `c`, so full laziness leaves it inside the lambda — a
    // param-independent RHS would float past the lambda entirely.)
    var d = try disassemble(&ev, "c: let x = builtins.length [ c ]; in if c then x + x else 0");
    defer d.deinit(testing.allocator);
    const jump_line = d.find("jump_false_pop").?;
    const set_line = d.find("loc_set").?;
    try testing.expect(jump_line < set_line);
}

test "let-float's branch-local float never evaluates the untaken branch's binding, and evaluates the taken one exactly once" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    const source = "c: let x = builtins.trace \"hit\" 5; in if c then x + x else 0";

    const off = try ev.evaluate("(" ++ source ++ ") false");
    try testing.expectEqual(@as(i64, 0), off.asInt());
    try testing.expectEqual(@as(usize, 0), capture.count);

    const on = try ev.evaluate("(" ++ source ++ ") true");
    try testing.expectEqual(@as(i64, 10), on.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
}

test "let-float flattens a nested let so a cross-let strict prefix collapses to zero thunks" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    // `let a = …; in let b = …; in a + b` merges into one cluster: `a` and
    // `b` join a single strict prefix spanning both original let levels,
    // same as the single-level chain above.
    var d = try disassemble(&ev, "x: let a = x + 1; in let b = a * 2; in a + b");
    defer d.deinit(testing.allocator);
    try testing.expect(!anyThunkOp(&d));
    try testing.expect(d.contains("int_add"));
    try testing.expect(d.contains("int_mul"));
}

test "strict-prefix validation demotes a binding referenced before its slot is filled instead of false-blackholing (regression)" {
    // HEAD bug: `l`'s RHS forward-references `r`, which is itself defined
    // AFTER `p` (whose RHS references `l`). A naive strict prefix could try
    // to evaluate `l` into its slot before `r`'s slot is filled, or emit `l`
    // and `p` in an order that reads an unset slot — either way raising a
    // spurious RecursiveThunk. Validation must demote any member whose
    // dependency isn't provably ready in slot order, falling back to lazy
    // thunks so the answer matches ordinary lazy evaluation.
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const result = try ev.evaluate("let l = r + 1; p = l + 2; r = 5 + 5; in p");
    try testing.expectEqual(@as(i64, 13), result.asInt());
}

test "let-float does not sink a binding whose use sits inside a shadowing inner lambda" {
    // `x`'s only use is inside `(y: x + y) 5`, which rebinds `y` — a name
    // free in NOTHING here, but the sink safety check still must not move
    // `x` across a lambda boundary that could shadow one of ITS free names.
    // This is a guardrail: the outer `y` and `x` must keep evaluating to the
    // right values regardless of how the optimizer places them.
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    const result = try ev.evaluate("let y = 1; x = y + 1; in (y: x + y) 5");
    try testing.expectEqual(@as(i64, 7), result.asInt());
}

// ---- cross-chunk strictness, cardinality & projection elision ----------

test "saturated strict builtins fold head constants and lower strict arguments eagerly" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // 1-arg strict builtins stay on `thunk_arg` so compound arguments do not
    // bloat enclosing chunks past `speculation_min_code_bytes`; verify exact
    // evaluation parity on the same expressions.
    try testing.expectEqual(@as(i64, 3), (try ev.evaluate("(x: builtins.length (x ++ [1])) [ 10 20 ]")).asInt());
    try testing.expect((try ev.evaluate("(x: builtins.isAttrs (x // { a = 1; })) {}")).asBool());
    try testing.expectEqual(@as(i64, 10), (try ev.evaluate("(x: builtins.head (x ++ [1])) [ 10 ]")).asInt());
    try testing.expect((try ev.evaluate("(x: toString (x + 1)) 2 == \"3\"")).asBool());
    try testing.expect(!(try ev.evaluate("(x: isNull (x + 1)) 2")).asBool());

    // Multi-arg strict builtins: compact ordered strict args evaluate eagerly,
    // while lazy args (`mapAttrs` fn, `foldl'` seed) remain thunked when non-immediate.
    {
        var d = try disassemble(&ev, "xs: builtins.filter (x: x > 0) (xs ++ [1])");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("push_builtins"));
    }
    {
        var d = try disassemble(&ev, "xs: builtins.map (x: x + 1) (xs ++ [1])");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("push_builtins"));
    }
    {
        var d = try disassemble(&ev, "s: builtins.substring 0 3 (s + \"x\")");
        defer d.deinit(testing.allocator);
        try testing.expect(!anyThunkOp(&d));
        try testing.expect(!d.contains("push_builtins"));
    }
    {
        // `mapAttrs` must keep arg 0 lazy (`throw "fn"` must not run on `{}`),
        // while eagerly evaluating arg 1 (`s`).
        const v = try ev.evaluate("builtins.mapAttrs (builtins.throw \"fn\") {}");
        try testing.expect(v.isAttrs());
    }
    {
        // `foldl'` must keep its seed lazy (`throw "seed"` stays unforced when
        // list is empty, and `seq` forces that returned thunk before `1 / 0`).
        const ok = try ev.evaluate("(builtins.tryEval (builtins.seq (builtins.foldl' (_: x: x) (builtins.throw \"seed\") []) (1 / 0))).success");
        try testing.expect(!ok.asBool());
    }
    {
        // `elem` must not force `needle` on an empty list.
        const v = try ev.evaluate("builtins.elem (builtins.throw \"needle\") []");
        try testing.expect(v.isBool());
        try testing.expect(!v.asBool());
    }
    {
        // `map` forces its list (arg 1) before its function (arg 0), as in Nix.
        try testing.expectError(error.DivisionByZero, ev.evaluate("(builtins.tryEval (builtins.map (builtins.throw \"fn\") (1 / 0))).success"));
        // `all` must check callability of arg 0 before forcing arg 1.
        try testing.expectError(error.NotCallable, ev.evaluate("builtins.all 42 (1 / 0)"));
    }
    {
        // `substring` must check negative start before forcing string arg 2.
        try testing.expectError(error.TypeError, ev.evaluate("builtins.substring (-1) 2 (1 / 0)"));
    }
}

test "strict builtin lowering respects lexical shadowing, tryEval, abort, and trace ordering" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    // Shadowed `builtins` and shadowed ambient `map` must keep args lazy.
    const shadowed_b = try ev.evaluate("let builtins = { length = _: 99; }; in builtins.length (builtins.throw \"never\")");
    try testing.expectEqual(@as(i64, 99), shadowed_b.asInt());

    const shadowed_map = try ev.evaluate("let map = _: _: 7; in map (x: x) (builtins.throw \"never\")");
    try testing.expectEqual(@as(i64, 7), shadowed_map.asInt());

    // `builtins.trace` emits its message strictly BEFORE evaluating its value arg.
    const traced = try ev.evaluate("builtins.trace \"first\" (builtins.trace \"second\" 42)");
    try testing.expectEqual(@as(i64, 42), traced.asInt());
    try testing.expectEqual(@as(usize, 2), capture.count);
    try testing.expectEqualStrings("first", capture.message(0));
    try testing.expectEqualStrings("second", capture.message(1));

    // `builtins.trace` throwing on msg must fire before forcing value arg `1 / 0`.
    const trace_err = try ev.evaluate("(builtins.tryEval (builtins.trace (builtins.throw \"msg\") (1 / 0))).success");
    try testing.expect(!trace_err.asBool());

    // `builtins.tryEval` stays opaque (catches throw without eagerizing past it).
    const te = try ev.evaluate("let x = builtins.throw \"boom\"; in (builtins.tryEval x).success");
    try testing.expect(!te.asBool());

    // `builtins.abort` remains uncatchable by `tryEval`.
    try testing.expectError(error.NixAbort, ev.evaluate("builtins.tryEval (builtins.abort \"fatal\")"));
}

test "demand_prefix continues through infallible builtins and pattern lambdas without reordering errors" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // `isInt` is infallible after forcing `a`, so `demand_prefix` eagerizes
    // both `a` and `b` across `builtins.seq (builtins.isInt a) b` (only the
    // non-compact `builtins.isInt a` arg to `seq` may use a spine thunk; both
    // `let` bindings `a` and `b` are evaluated directly with zero `let` thunks).
    {
        var d = try disassemble(&ev, "x: let a = x + 1; b = a * 2; in builtins.seq (builtins.isInt a) (a + b)");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("thunk_attr"));
        try testing.expect(!d.contains("cell_init"));
        try testing.expectEqual(@as(i64, 15), (try ev.evaluate("(x: let a = x + 1; b = a * 2; in builtins.seq (builtins.isInt a) (a + b)) 4")).asInt());
    }

    // Directly-applied pattern lambda forces its argument unconditionally.
    {
        var d = try disassemble(&ev, "x: ({ a }: a) (x // { a = 1; })");
        defer d.deinit(testing.allocator);
        try testing.expect(!anyThunkOp(&d));
    }

    // Directly-applied multi-arg strict lambda lowers strict args eagerly.
    {
        var d = try disassemble(&ev, "x: (a: b: a + b) (x + 1) (x + 2)");
        defer d.deinit(testing.allocator);
        try testing.expect(!anyThunkOp(&d));
    }

    // Demand-order soundness: `b` (thrown) is demanded before `a` (`1 / 0`),
    // so `tryEval` catches `"b"` rather than aborting with DivisionByZero.
    const ok = try ev.evaluate("let a = 1 / 0; b = builtins.throw \"b\"; in (builtins.tryEval (builtins.seq b a)).success");
    try testing.expect(!ok.asBool());

    // Fallible `builtins.head` stops prefix continuation: `b = 1 / 0` must NOT
    // run before `builtins.head []` raises IndexOutOfBounds.
    try testing.expectError(error.IndexOutOfBounds, ev.evaluate("let a = []; b = 1 / 0; in builtins.seq (builtins.head a) b"));
}

test "one-shot directly-applied lambda sinks single-use let, while under-applied curried lambda preserves sharing" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    // Directly-applied `(y: x + y) 5` is provably one-shot, so `x` sinks into
    // it with zero binding thunks.
    {
        var d = try disassemble(&ev, "a: let x = a * 2; in (y: x + y) 5");
        defer d.deinit(testing.allocator);
        try testing.expect(!anyThunkOp(&d));
    }
    const v1 = try ev.evaluate("(a: let x = a * 2; in (y: x + y) 5) 10");
    try testing.expectEqual(@as(i64, 25), v1.asInt());

    // Under-applied `(y: z: x + y + z) 1` escapes its inner `z:` lambda: `x`
    // MUST stay at the `let` header so calling `f` twice forces `x` only once.
    const v2 = try ev.evaluate("let x = builtins.trace \"once\" 5; f = (y: z: x + y + z) 1; in f 2 + f 3");
    try testing.expectEqual(@as(i64, 17), v2.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
    try testing.expectEqualStrings("once", capture.message(0));
}

test "inherit (builtins) inlines directly and sole-live inherit (cfg) sinks without thunk_attr" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    // `inherit (builtins) length isAttrs;` inlines directly to `builtins.<name>`,
    // dropping the hidden source thunk and every `thunk_attr`.
    {
        var d = try disassemble(&ev, "xs: let inherit (builtins) length isAttrs; in if isAttrs xs then 0 else length xs");
        defer d.deinit(testing.allocator);
        try testing.expect(!anyThunkOp(&d));
    }
    const bi_val = try ev.evaluate("(xs: let inherit (builtins) length isAttrs; in if isAttrs xs then 0 else length xs) [ 1 2 3 ]");
    try testing.expectEqual(@as(i64, 3), bi_val.asInt());

    // Shadowing `builtins` inside the body blocks inlining at the shadowed site.
    const bi_shadow = try ev.evaluate("let inherit (builtins) length; in let builtins = { length = _: 99; }; in length [ 1 2 ]");
    try testing.expectEqual(@as(i64, 2), bi_shadow.asInt());

    // Shadowing `builtins` at the outer scope prevents treating it as global builtins.
    const bi_outer = try ev.evaluate("let builtins = { length = _: 77; }; in let inherit (builtins) length; in length [ 1 ]");
    try testing.expectEqual(@as(i64, 77), bi_outer.asInt());

    // Sole-live single-use `inherit (cfg) enable unused;` drops `unused` and
    // sinks `cfg.enable` directly without a hidden inherit slot or `thunk_attr`.
    {
        var d = try disassemble(&ev, "cfg: let inherit (cfg) enable unused; in if enable then 1 else 2");
        defer d.deinit(testing.allocator);
        try testing.expect(!anyThunkOp(&d));
    }
    const inh_val = try ev.evaluate("(cfg: let inherit (cfg) enable unused; in if enable then 1 else 2) { enable = true; }");
    try testing.expectEqual(@as(i64, 1), inh_val.asInt());

    // Sole-live non-owner (`dead` first, `live` second) also sinks safely.
    {
        var d = try disassemble(&ev, "cfg: let inherit (cfg) dead live; in live + 1");
        defer d.deinit(testing.allocator);
        try testing.expect(!anyThunkOp(&d));
    }
    const non_owner = try ev.evaluate("(cfg: let inherit (cfg) dead live; in live + 1) { live = 41; }");
    try testing.expectEqual(@as(i64, 42), non_owner.asInt());

    // Multi-live `inherit (src) a b;` MUST keep one shared source thunk.
    const multi = try ev.evaluate("let inherit (builtins.trace \"shared\" { a = 1; b = 2; }) a b; in a + b");
    try testing.expectEqual(@as(i64, 3), multi.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
}

test "non-escaping static attrset bindings scalar-replace without allocating an attrset" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    // Multi-use non-escaping attrset: drops unused `c`, emits no attrset or `attr_get`.
    {
        var d = try disassemble(&ev, "x: let s = { a = x + 1; b = x + 2; c = builtins.throw \"unused\"; }; in s.a + s.a + s.b");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("attrs_new"));
        try testing.expect(!d.contains("attrs_new_srt"));
        try testing.expect(!d.contains("attrs_new_named_srt"));
        try testing.expect(!d.contains("attr_get"));
        try testing.expect(!d.contains("push_builtins"));
    }
    const r1 = try ev.evaluate("let s = { a = builtins.trace \"a\" 10; b = 5; c = builtins.throw \"unused\"; }; in s.a + s.a + s.b");
    try testing.expectEqual(@as(i64, 25), r1.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
    try testing.expectEqualStrings("a", capture.message(0));

    // `many`-region projection: scalar-replaces at header so `s.a` is shared
    // across all mapped elements and never constructs the attrset.
    capture.count = 0;
    {
        var d = try disassemble(&ev, "xs: let s = { a = 1 + 2; b = builtins.throw \"unused\"; }; in map (i: s.a + i) xs");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("attrs_new"));
        try testing.expect(!d.contains("attrs_new_srt"));
        try testing.expect(!d.contains("attr_get"));
    }
    const r2 = try ev.evaluate("let s = { a = builtins.trace \"m\" 10; b = builtins.throw \"unused\"; }; in map (i: s.a + i) [ 1 2 3 ]");
    try ev.forceDeep(r2);
    try testing.expectEqual(@as(usize, 1), capture.count);

    // Alias chain + nested let reading scalar-replaced attrset.
    const r3 = try ev.evaluate("let s = { a = 3; b = 4; }; t = s; in let y = t.a; in y + y + t.b");
    try testing.expectEqual(@as(i64, 10), r3.asInt());

    // Soundness guardrails: missing key still raises MissingAttribute;
    // `attr_or`, `?`, `inherit (s)`, and `{ inherit (src) a b; }` preserve exact semantics.
    try testing.expectError(error.MissingAttribute, ev.evaluate("let s = { a = 1; }; in s.a + s.missing"));
    const or_val = try ev.evaluate("let s = { a = 1; }; in (s.a + (s.b or 9))");
    try testing.expectEqual(@as(i64, 10), or_val.asInt());
    const has_val = try ev.evaluate("let s = { a = 1; }; in (if s ? a then s.a else 0)");
    try testing.expectEqual(@as(i64, 1), has_val.asInt());
    const inh_val = try ev.evaluate("let s = { a = 1; b = 2; }; in ({ inherit (s) a; }.a + s.b)");
    try testing.expectEqual(@as(i64, 3), inh_val.asInt());

    // `inherit (src) a b;` inside an attrset literal must evaluate `src` once.
    capture.count = 0;
    const inner_inh = try ev.evaluate("let s = { inherit (builtins.trace \"once\" { a = 1; b = 2; }) a b; }; in s.a + s.b");
    try testing.expectEqual(@as(i64, 3), inner_inh.asInt());
    try testing.expectEqual(@as(usize, 1), capture.count);
}

test "static update (//) projection, attr_or, and has_attr simplify while preserving left type-check and error order" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    // Key present in static right: no attrs_merge, no attrs_new*, no attr_get;
    // enforces left attrs type-check via attr_has_strict + pop.
    {
        var d = try disassemble(&ev, "a: (a // { k = 42; unused = builtins.throw \"u\"; }).k");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("attrs_merge"));
        try testing.expect(!d.contains("attrs_new"));
        try testing.expect(!d.contains("attrs_new_srt"));
        try testing.expect(!d.contains("attrs_new_named_srt"));
        try testing.expect(!d.contains("attr_get"));
        try testing.expect(!d.contains("push_builtins"));
        try testing.expect(d.contains("attr_has_strict"));
    }

    // Key absent from static right: reduces directly to `a.k`.
    {
        var d = try disassemble(&ev, "a: (a // { other = builtins.throw \"u\"; }).k");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("attrs_merge"));
        try testing.expect(!d.contains("attrs_new"));
        try testing.expect(!d.contains("attrs_new_srt"));
        try testing.expect(!d.contains("attrs_new_named_srt"));
        try testing.expect(!d.contains("push_builtins"));
    }

    // Pure static chain `({ a = 1; } // { b = 2; }).a` drops everything.
    {
        var d = try disassemble(&ev, "({ a = 1; b = builtins.throw \"b\"; } // { b = 2; }).a");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("attrs_merge"));
        try testing.expect(!d.contains("attrs_new"));
        try testing.expect(!d.contains("attr_get"));
        try testing.expect(!d.contains("attr_has_strict"));
    }

    // `builtins.getAttr` / `builtins.hasAttr` on static updates also simplify.
    {
        var d = try disassemble(&ev, "a: builtins.getAttr \"k\" (a // { k = 7; })");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("attrs_merge"));
        try testing.expect(!d.contains("attr_get"));
    }
    {
        var d = try disassemble(&ev, "a: (a // { k = builtins.throw \"u\"; }) ? k");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("attrs_merge"));
        try testing.expect(!d.contains("push_builtins"));
        try testing.expect(d.contains("push_true"));
    }

    // Exact values for simplified forms.
    try testing.expectEqual(@as(i64, 42), (try ev.evaluate("({ x = 1; } // { k = 42; }).k")).asInt());
    try testing.expectEqual(@as(i64, 1), (try ev.evaluate("({ k = 1; } // { other = 2; }).k")).asInt());
    try testing.expectEqual(@as(i64, 99), (try ev.evaluate("({ a = 1; } // { b = 2; }).c or 99")).asInt());
    try testing.expectEqual(@as(i64, 42), (try ev.evaluate("({ a = 1; } // { k = 42; }).k or 99")).asInt());
    try testing.expect((try ev.evaluate("({ a = 1; } // { k = builtins.throw \"u\"; }) ? k")).asBool());
    try testing.expect(!(try ev.evaluate("({ a = 1; } // { b = 2; }) ? c")).asBool());

    // CRITICAL SOUNDNESS: non-attrset left operand of `//` MUST still raise TypeError
    // across `.k`, `.k or d`, and `? k` (both when key is in right and when absent)!
    try testing.expectError(error.TypeError, ev.evaluate("(1 // { k = 2; }).k"));
    try testing.expectError(error.TypeError, ev.evaluate("(1 // { other = 2; }).k"));
    try testing.expectError(error.TypeError, ev.evaluate("(1 // { k = 2; }).k or 99"));
    try testing.expectError(error.TypeError, ev.evaluate("(1 // { other = 2; }).k or 99"));
    try testing.expectError(error.TypeError, ev.evaluate("(1 // { k = 2; }) ? k"));
    try testing.expectError(error.TypeError, ev.evaluate("(1 // { other = 2; }) ? k"));
    try testing.expectError(error.TypeError, ev.evaluate("builtins.hasAttr \"k\" (1 // { k = 2; })"));
    try testing.expectError(error.TypeError, ev.evaluate("builtins.hasAttr \"k\" (1 // { other = 2; })"));
    try testing.expectError(error.TypeError, ev.evaluate("builtins.getAttr \"k\" (1 // { k = 2; })"));

    // Error & trace ordering: left operand forces BEFORE right's value!
    const left_throw = try ev.evaluate("(builtins.tryEval (((builtins.throw \"left\") // { k = 1 / 0; }).k)).success");
    try testing.expect(!left_throw.asBool());
    const mid_throw = try ev.evaluate("(builtins.tryEval (((1 // builtins.throw \"mid\") // { k = 2; }).k)).success");
    try testing.expect(!mid_throw.asBool());

    const traced = try ev.evaluate("(builtins.trace \"l\" {} // { k = builtins.trace \"r\" 7; }).k");
    try testing.expectEqual(@as(i64, 7), traced.asInt());
    try testing.expectEqual(@as(usize, 2), capture.count);
    try testing.expectEqualStrings("l", capture.message(0));
    try testing.expectEqualStrings("r", capture.message(1));
}

test "soundness guardrails: rec, mutual recursion, assert, with, and short-circuit operators" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // `rec` attrset with self-reference and builtin shadowing.
    const rec_val = try ev.evaluate("(rec { a = 1; b = a + 2; }).b");
    try testing.expectEqual(@as(i64, 3), rec_val.asInt());
    const rec_shadow = try ev.evaluate("(rec { builtins = { length = _: 55; }; r = builtins.length (1 / 0); }).r");
    try testing.expectEqual(@as(i64, 55), rec_shadow.asInt());

    // Mutual recursion in `let`.
    const mut_rec = try ev.evaluate("let even = n: if n == 0 then true else odd (n - 1); odd = n: if n == 0 then false else even (n - 1); in even 6");
    try testing.expect(mut_rec.asBool());

    // `assert` failure caught by `tryEval` before forcing body binding `1 / 0`.
    const assert_err = try ev.evaluate("let x = 1 / 0; in (builtins.tryEval (assert false; x)).success");
    try testing.expect(!assert_err.asBool());

    // Short-circuit `&&`, `||`, `->` keep right-hand bindings unforced.
    const impl_ok = try ev.evaluate("let x = builtins.throw \"rhs\"; in false -> x");
    try testing.expect(impl_ok.asBool());
    const and_ok = try ev.evaluate("let x = builtins.throw \"rhs\"; in false && x");
    try testing.expect(!and_ok.asBool());
    const or_ok = try ev.evaluate("let x = builtins.throw \"rhs\"; in true || x");
    try testing.expect(or_ok.asBool());

    // `with` never shadows lexical `let` or `builtins`, and `with` scope stays lazy when unused.
    const with_lazy = try ev.evaluate("let w = builtins.throw \"w\"; in with w; 42");
    try testing.expectEqual(@as(i64, 42), with_lazy.asInt());
    const with_builtins = try ev.evaluate("with { builtins = { length = _: 99; }; }; builtins.length [ 1 2 ]");
    try testing.expectEqual(@as(i64, 2), with_builtins.asInt());
}

test "topological cell elimination drops cells for acyclic rec, let, and lambda_attrs while preserving blackholes and __overrides" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // Forward-referenced acyclic `rec` needs zero binding cells.
    {
        var d = try disassemble(&ev, "x: rec { a = b + 1; b = c * 2; c = x + 3; }");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("cell_init"));
        try testing.expect(!d.contains("cell_set"));
    }
    try testing.expectEqual(@as(i64, 17), (try ev.evaluate("(x: (rec { a = b + 1; b = c * 2; c = x + 3; }).a) 5")).asInt());

    // Forward-referenced acyclic `let` needs zero binding cells.
    {
        var d = try disassemble(&ev, "x: let a = b + 1; b = c * 2; c = x + 3; in [ a b c ]");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("cell_init"));
        try testing.expect(!d.contains("cell_set"));
    }
    try testing.expectEqual(@as(i64, 17), (try ev.evaluate("(x: let a = b + 1; b = c * 2; c = x + 3; in a) 5")).asInt());

    // `lambda_attrs` with defaults referencing required formals and acyclic optional
    // chains (`mkOptionType` shape) emits zero cells.
    {
        var d = try disassemble(&ev, "f: g: { name, typeMerge ? g functor, functor ? f name }: typeMerge");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("cell_init"));
        try testing.expect(!d.contains("cell_set"));
    }
    try testing.expectEqual(
        @as(i64, 21),
        (try ev.evaluate("(f: g: ({ name, typeMerge ? g functor, functor ? f name }: typeMerge) { name = 10; }) (n: n * 2) (x: x + 1)")).asInt(),
    );

    // Cyclic `rec` and cyclic `lambda_attrs` defaults still detect RecursiveThunk blackholes.
    try testing.expectError(error.RecursiveThunk, ev.evaluate("(rec { a = b; b = a; }).a"));
    try testing.expectError(error.RecursiveThunk, ev.evaluate("(rec { a = a; }).a"));
    try testing.expectError(error.RecursiveThunk, ev.evaluate("({ a ? b, b ? a }: a) {}"));
    try testing.expectError(error.RecursiveThunk, ev.evaluate("({ a ? a }: a) {}"));
    try testing.expectEqual(@as(i64, 42), (try ev.evaluate("({ a ? b, b ? a }: a) { b = 42; }")).asInt());
    try testing.expectEqual(@as(i64, 42), (try ev.evaluate("({ a ? b, b ? a }: b) { a = 42; }")).asInt());
    try testing.expectEqual(@as(i64, 7), (try ev.evaluate("({ a ? a }: a) { a = 7; }")).asInt());

    // Deprecated `rec { __overrides = ...; }` keeps cell semantics intact.
    {
        var ov_ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
        defer ov_ev.deinit();
        var policy = ov_ev.languagePolicy();
        policy.allow_rec_set_overrides = true;
        ov_ev.configureLanguage(policy);
        try testing.expectEqual(
            @as(i64, 12),
            (try ov_ev.evaluate("(rec { __overrides = { a = 10; }; a = 1; b = a + 2; }).b")).asInt(),
        );
    }

    // Regression: reordered `inherit (sunk)` and dead-first-member `inherit (sunk) dead live;`
    // must always compile the rewritten owner source expression.
    try testing.expectEqual(
        @as(i64, 3),
        (try ev.evaluate("({ f, x ? \"a\" }: let v = { a = rec { r = 1; rev = 2; s = f { inherit rev; }; }; }; in let inherit (v.${x}) r rev s; in r + rev) { f = a: a; }")).asInt(),
    );
    try testing.expectEqual(
        @as(i64, 2),
        (try ev.evaluate("({ f, x ? \"a\" }: let v = { a = rec { r = 1; rev = 2; s = f { inherit rev; }; }; }; in let inherit (v.${x}) r rev s; in rev) { f = a: a; }")).asInt(),
    );

    // `unsafeGetAttrPos` retains exact line/column positions on reordered acyclic `rec`.
    const pos = try ev.evaluatePath(
        "(builtins.unsafeGetAttrPos \"a\" (rec { a = b; b = 1; })).line",
        "/test.nix",
    );
    try testing.expectEqual(@as(i64, 1), pos.asInt());
}

test "pre-lazy strict prefix, strict_param effect ordering, mapAttrs call_tail_n, and list thunk_attr parity" {
    var capture: EffectCapture = .{};
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();
    ev.setEffectSink(.{ .context = &capture, .emit_fn = EffectCapture.emit });

    // Pre-lazy strict prefix (Pass 1.5): `a` is demanded first and referenced by
    // a lazy sibling `lazy` used across two separate `if`s (so `lazy` cannot sink
    // or branch-float); `a` still evaluates directly into its slot before `lazy`
    // is allocated (no thunk and no cell for `a`; only `lazy` keeps a `thunk_st`).
    {
        var d = try disassemble(&ev, "x: c: let a = x + 1; lazy = a * 2; in a + (if c then lazy else 0) + (if c then lazy else 0)");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("cell_init"));
        try testing.expectEqual(@as(usize, 1), d.count("thunk_st") + d.count("thunk"));
        try testing.expect(d.find("loc_set").? < d.find("thunk_st").?);
    }
    try testing.expectEqual(@as(i64, 30), (try ev.evaluate("(x: c: let a = x + 1; lazy = a * 2; in a + (if c then lazy else 0) + (if c then lazy else 0)) 5 true")).asInt());
    try testing.expectEqual(@as(i64, 6), (try ev.evaluate("(x: c: let a = x + 1; lazy = a * 2; in a + (if c then lazy else 0) + (if c then lazy else 0)) 5 false")).asInt());

    // Multi-local 1-arg value lambda sets `strict_param` ONLY when param is forced
    // first: `c = x + 1` keeps `slot_count > 1` while `a` runs before `x`, so
    // `"A"` MUST fire before `"B"`.
    const ordered_trace = try ev.evaluate("let f = x: let a = builtins.trace \"A\" 1; c = x + 1; in a + a + c + c; in f (builtins.trace \"B\" 2)");
    try testing.expectEqual(@as(i64, 8), ordered_trace.asInt());
    try testing.expectEqual(@as(usize, 2), capture.count);
    try testing.expectEqualStrings("A", capture.message(0));
    try testing.expectEqualStrings("B", capture.message(1));

    // `lambda_attrs` and first-forced multi-local 1-arg value lambdas set `strict_param`.
    {
        const pat_id = try ev.compileSource("{ a, b ? 1 }: a + b", null);
        const pat_top = ev.getChunk(pat_id).?;
        // Find the inner lambda chunk (first registered non-well-known chunk before top).
        try testing.expect(pat_top.code.len > 0);
        const inner_pat = ev.getChunk(pat_id - 1).?;
        try testing.expect(inner_pat.scheduling.strict_param);

        const let_lam_id = try ev.compileSource("x: let y = x + 1; z = y * 2; in z", null);
        const inner_let_lam = ev.getChunk(let_lam_id - 1).?;
        try testing.expect(inner_let_lam.scheduling.strict_param);
    }

    // `mapAttrs` `call_tail_n 2` handles uncurried 2-arg lambdas, curried arity-1
    // lambdas, builtins, functors, and lazy recursive attrsets identically.
    try testing.expectEqual(@as(i64, 11), (try ev.evaluate("(builtins.mapAttrs (n: v: v + 1) { a = 10; }).a")).asInt());
    try testing.expectEqual(@as(i64, 12), (try ev.evaluate("(builtins.mapAttrs (n: let k = 2; in v: v + k) { a = 10; }).a")).asInt());
    try testing.expectEqual(@as(i64, 5), (try ev.evaluate("(builtins.mapAttrs (builtins.seq) { a = 5; }).a")).asInt());
    try testing.expectEqual(@as(i64, 15), (try ev.evaluate("let fn = { __functor = self: n: v: v + self.d; d = 5; }; in (builtins.mapAttrs fn { a = 10; }).a")).asInt());
    try testing.expectEqual(@as(i64, 2), (try ev.evaluate("(rec { a = 1; m = builtins.mapAttrs (n: v: if n == \"x\" then a + 1 else v) { x = builtins.throw \"unused\"; y = 9; }; }).m.x")).asInt());

    // Higher-order strict builtins (`map`, `filter`, `foldl'`, `seq`) eagerize
    // lambda arg 0 and compact arg 1/2 without `thunk_shell`.
    {
        var d = try disassemble(&ev, "xs: builtins.filter (x: x > 0) (xs.items)");
        defer d.deinit(testing.allocator);
        try testing.expect(!anyThunkOp(&d));
    }
    {
        var d = try disassemble(&ev, "a: b: builtins.seq (a + 1) (b + 2)");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("call_n"));
        try testing.expect(!d.contains("call_tail_n"));
        try testing.expect(d.contains("pop"));
    }

    // List element `[ a.b ]` uses `thunk_attr` (no child bytecode chunk) while
    // remaining an unforced thunk in non-strict evaluation.
    {
        var d = try disassemble(&ev, "a: [ a.b ]");
        defer d.deinit(testing.allocator);
        try testing.expect(d.contains("thunk_attr"));
        try testing.expect(!d.contains("thunk"));
        try testing.expect(!d.contains("thunk_st"));
    }
    const list_val = try ev.evaluate("let a = { b = 1; }; in [ a.b ]");
    try testing.expect(list_val.isList());
    const elem0 = try ev.heap.getListItem(list_val.asObjectId(), 0);
    try testing.expect(elem0.isThunk());
}

test "demand_prefix crosses nested lets and static attrsets; let_float inlines literals before float-out" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // `let_float` Pass A runs before Pass B0: literals inside a lambda inline
    // directly with zero upvalue captures (no `closure_cap`).
    {
        var d = try disassemble(&ev, "x: let y = 1; in x + y");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("closure_cap"));
        try testing.expect(!d.contains("up_get"));
        try testing.expect(d.contains("closure"));
    }

    // Nested `.let_in` inside a sibling lambda body propagates demand order
    // back to outer bindings while respecting inner shadowing and cycles.
    {
        var d = try disassemble(&ev, "x: let f = y: let z = y + x; in z * 2; a = x + 3; in f a + a");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("thunk"));
        try testing.expect(!d.contains("thunk_st"));
        try testing.expect(!d.contains("cell_init"));
    }
    try testing.expectEqual(@as(i64, 29), (try ev.evaluate("(x: let f = y: let z = y + x; in z * 2; a = x + 3; in f a + a) 4")).asInt());

    // Inner `let` shadowing an outer binding must NOT force the outer binding,
    // even across an intervening inner `let` frame when calling a closure.
    try testing.expectEqual(
        @as(i64, 11),
        (try ev.evaluate("let a = builtins.throw \"outer\"; in let a = 10; in a + 1")).asInt(),
    );
    try testing.expectEqual(
        @as(i64, 20),
        (try ev.evaluate("let z = builtins.throw \"outer\"; in let z = 10; h = y: z; in let w = 1; in h 2 + z")).asInt(),
    );
    // Inner `let` cycle must NOT allow demand to continue to later outer bindings.
    try testing.expectError(
        error.RecursiveThunk,
        ev.evaluate("let outer = 1 / 0; in let loop = loop; in loop + outer"),
    );

    // Let-bound static attrset projection (`let s = { a = x; }; in s.a`) propagates
    // demand and stays cycle-safe on self-referential static attrsets.
    try testing.expectEqual(
        @as(i64, 14),
        (try ev.evaluate("(n: let a = n + 1; s = { k = a; unused = builtins.throw \"u\"; }; in s.k + a) 6")).asInt(),
    );
    try testing.expectError(
        error.RecursiveThunk,
        ev.evaluate("let s = { k = s.k; }; in s.k"),
    );
}

test "known-WHNF strict lambda params propagate demand_prefix and compact interpolated builtin args lower eagerly" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // Multi-arg strict lambda (`step = acc: i: let ... in acc + adj ...`):
    // `acc` is forced before ip=0 by `forceStrictArgs`, so `demand_prefix`
    // continues past `acc` into `adj` and eagerizes `half = i / 2` with zero thunks.
    {
        var d = try disassemble(
            &ev,
            "acc: i: let sq = i * i; half = i / 2; adj = if half * 2 == i then sq else sq - half; in acc + adj",
        );
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("thunk_st"));
        try testing.expect(!d.contains("thunk "));
    }
    try testing.expectEqual(
        @as(i64, 26),
        (try ev.evaluate("(acc: i: let sq = i * i; half = i / 2; adj = if half * 2 == i then sq else sq - half; in acc + adj) 10 4")).asInt(),
    );
    try testing.expectEqual(
        @as(i64, 33),
        (try ev.evaluate("(acc: i: let sq = i * i; half = i / 2; adj = if half * 2 == i then sq else sq - half; in acc + adj) 10 5")).asInt(),
    );
    // Shadowing a strict outer param in an enclosing `let` must NOT inherit
    // known-WHNF status — error order must still hit the shadowing binding first.
    try testing.expectError(
        error.NixThrow,
        ev.evaluate("(a: b: let a = builtins.throw \"shadow\"; in let x = 1 / 0; in a + x) 1 2"),
    );
    // Non-strict param + unused failing binding stays completely lazy.
    try testing.expectEqual(
        @as(i64, 9),
        (try ev.evaluate("(a: b: let x = 1 / 0; in a) 9 (builtins.throw \"unused\")")).asInt(),
    );

    // Compact interpolated string passed to a saturated strict builtin
    // (`builtins.substring 0 64 "u${toString i}-${acc}"`) lowers eagerly
    // without allocating a thunk.
    {
        var d = try disassemble(&ev, "acc: i: builtins.substring 0 64 \"u${toString i}-${acc}\"");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("thunk "));
        try testing.expect(!d.contains("thunk_st"));
        try testing.expect(d.contains("str_cat") or d.contains("str_cat_fmt"));
    }
    try testing.expect((try ev.evaluate("((acc: i: builtins.substring 0 64 \"u${toString i}-${acc}\") \"seed\" 7) == \"u7-seed\"")).asBool());
    // Negative start index must fail before evaluating the interpolated string.
    try testing.expectError(
        error.TypeError,
        ev.evaluate("builtins.substring (-1) 64 \"u${builtins.throw \"late\"}\""),
    );
}

test "strict self-recursive calls lower compact args inline while respecting lexical shadowing" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // Single-arg strict recursion (`fib`): no `thunk_arg` or arg-thunk chunks.
    {
        var d = try disassemble(&ev, "let fib = n: if n < 2 then n else fib (n - 1) + fib (n - 2); in fib 10");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("thunk_arg"));
        try testing.expect(!d.contains("thunk "));
    }
    try testing.expectEqual(
        @as(i64, 55),
        (try ev.evaluate("let fib = n: if n < 2 then n else fib (n - 1) + fib (n - 2); in fib 10")).asInt(),
    );

    // Multi-arg strict tail recursion (`go`): compact strict args lower inline.
    {
        var d = try disassemble(&ev, "let go = acc: i: if i == 0 then acc else go (acc + i) (i - 1); in go 0 10");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("thunk_arg"));
        try testing.expect(!d.contains("thunk "));
        try testing.expect(d.contains("call_tail_n") or d.contains("call_self_tail_n"));
    }
    try testing.expectEqual(
        @as(i64, 55),
        (try ev.evaluate("let go = acc: i: if i == 0 then acc else go (acc + i) (i - 1); in go 0 10")).asInt(),
    );

    // Shadowing the recursive name in an inner `let` must NOT inherit strictness.
    try testing.expectEqual(
        @as(i64, 1),
        (try ev.evaluate("let f = n: if n == 0 then 0 else let f = _: 1; in f (1 / 0); in f 5")).asInt(),
    );
    // Non-strict parameter in a multi-arg recursion stays lazy.
    try testing.expectEqual(
        @as(i64, 7),
        (try ev.evaluate("let f = a: b: if b == 0 then 7 else f (1 / 0) (b - 1); in f 0 3")).asInt(),
    );
}

test "arg_or_jump, local known-fn strictness, and calleeForcesArg preserve laziness and error order" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // 1. Optional attrset-pattern defaults emit `arg_or_jump` so supplied keys
    //    bind directly without allocating a wrapper or default thunk.
    {
        var d = try disassemble(&ev, "{ a ? 1 + 1, b ? [ 2 ], ... }: a + builtins.head b");
        defer d.deinit(testing.allocator);
        try testing.expect(d.contains("arg_or_jump"));
    }
    try testing.expectEqual(
        @as(i64, 15),
        (try ev.evaluate("({ a ? builtins.throw \"unused\", b ? [ 5 ] }: a + builtins.head b) { a = 10; }")).asInt(),
    );
    // Absent throwing default remains lazy when unused.
    try testing.expectEqual(
        @as(i64, 7),
        (try ev.evaluate("({ a ? builtins.throw \"absent\" }: 7) {}")).asInt(),
    );
    // Acyclic and cyclic optional defaults keep exact Nix semantics.
    try testing.expectEqual(
        @as(i64, 42),
        (try ev.evaluate("({ a ? b + 2, b ? 40 }: a) {}")).asInt(),
    );
    try testing.expectEqual(
        @as(i64, 99),
        (try ev.evaluate("({ a ? b, b ? a }: a) { b = 99; }")).asInt(),
    );
    try testing.expectError(
        error.RecursiveThunk,
        ev.evaluate("({ a ? b, b ? a }: a) {}"),
    );

    // 2. Local let-bound known functions propagate strictness to non-recursive
    //    call sites (and respect lexical shadowing).
    {
        var d = try disassemble(&ev, "let add1 = x: x + 1; in y: add1 (y * 2)");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("thunk_arg"));
        try testing.expect(!d.contains("thunk "));
    }
    try testing.expectEqual(
        @as(i64, 11),
        (try ev.evaluate("let add1 = x: x + 1; in add1 (5 * 2)")).asInt(),
    );
    try testing.expectEqual(
        @as(i64, 1),
        (try ev.evaluate("let f = x: x + 1; in let f = _: 1; in f (builtins.throw \"shadowed\")")).asInt(),
    );

    // 3. `calleeForcesArg` on strict arity-1 builtins, saturated builtin closures,
    //    and partial applications preserves exact Nix laziness and error order.
    try testing.expectEqual(
        @as(i64, 3),
        (try ev.evaluate("let f = builtins.length; in f ([ 1 2 ] ++ [ 3 ])")).asInt(),
    );
    try testing.expectEqual(
        @as(i64, 9),
        (try ev.evaluate("let p = builtins.add 4; in p (2 + 3)")).asInt(),
    );
    // Partial application with an unforced throwing arg0 must force arg0 BEFORE arg1.
    try testing.expectError(
        error.NixThrow,
        ev.evaluate("let p = builtins.add (builtins.throw \"first\"); in p (1 / 0)"),
    );
    // Partial application of `all` with non-callable arg0 must fail NotCallable before arg1.
    try testing.expectError(
        error.NotCallable,
        ev.evaluate("let p = builtins.all 42; in p (builtins.throw \"late\")"),
    );
    // `map` forces its list first, as Nix does.
    try testing.expectError(
        error.NixThrow,
        ev.evaluate("let p = builtins.map 42; in p (builtins.throw \"late\")"),
    );
    // Unapplied partial builtin must NEVER force its first argument.
    try testing.expectEqual(
        @as(i64, 1),
        (try ev.evaluate("let p = builtins.add (builtins.throw \"never\"); in 1")).asInt(),
    );
}

test "Track 3 Phase C: jump_false_pop, tail-if ret, call_self, str_cat_fmt, and projection pushdown" {
    var ev = try Engine.init(testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    // 1. `jump_false_pop` + tail-`if` fused `loc_get_ret` + `call_self` on recursive fib.
    {
        var d = try disassemble(&ev, "let fib = n: if n < 2 then n else fib (n - 1) + fib (n - 2); in fib");
        defer d.deinit(testing.allocator);
        try testing.expect(d.contains("jump_false_pop"));
        try testing.expect(d.contains("loc_get_ret"));
        try testing.expect(d.contains("call_self"));
        try testing.expect(!d.contains("jump "));
        try testing.expect(!d.contains("up_get"));
    }
    try testing.expectEqual(
        @as(i64, 6765),
        (try ev.evaluate("let fib = n: if n < 2 then n else fib (n - 1) + fib (n - 2); in fib 20")).asInt(),
    );

    // Tail self-recursion (1-arg and multi-arg) + shadowing + rec __overrides + max-call-depth.
    {
        var d = try disassemble(&ev, "let go = acc: n: if n == 0 then acc else go (acc + n) (n - 1); in go");
        defer d.deinit(testing.allocator);
        try testing.expect(d.contains("call_self_tail_n"));
    }
    try testing.expectEqual(
        @as(i64, 5050),
        (try ev.evaluate("let go = acc: n: if n == 0 then acc else go (acc + n) (n - 1); in go 0 100")).asInt(),
    );
    // Shadowed inner binding must NOT emit a self-call to the outer function.
    try testing.expectEqual(
        @as(i64, 99),
        (try ev.evaluate("let f = x: let f = _: 99; in f x; in f 1")).asInt(),
    );
    // Dangling `let inherit (s) verify;` or compound RHS `let f = wrap (x: ...);`
    // must NEVER misattribute self-recursion to an unrelated lambda.
    try testing.expectEqual(
        @as(i64, 7),
        (try ev.evaluate("let s = { verify = x: x == 7; }; mk = let inherit (s) verify; in c: assert verify c; c; in mk 7")).asInt(),
    );
    try testing.expectEqual(
        @as(i64, 42),
        (try ev.evaluate("let wrap = g: x: if x == 0 then 42 else g x; f = wrap (x: f (x - 1)); in f 3")).asInt(),
    );
    // `rec` with `__overrides` must NOT bypass the override via `call_self`.
    {
        var p = ev.languagePolicy();
        p.allow_rec_set_overrides = true;
        ev.configureLanguage(p);
        defer {
            p.allow_rec_set_overrides = false;
            ev.configureLanguage(p);
        }
        try testing.expectEqual(
            @as(i64, 142),
            (try ev.evaluate("(rec { f = n: if n <= 0 then 0 else f (n - 1); __overrides = { f = _: 142; }; }).f 5")).asInt(),
        );
    }
    // Infinite tail self-recursion still respects `max-call-depth`.
    {
        var p = ev.languagePolicy();
        p.max_call_depth = 32;
        ev.configureLanguage(p);
        defer {
            p.max_call_depth = 10000;
            ev.configureLanguage(p);
        }
        try testing.expectError(
            error.CallDepthExceeded,
            ev.evaluate("let loop = x: loop (x + 1); in loop 0"),
        );
    }

    // 2. `str_cat_fmt` inlines unshadowed `${toString expr}` without a call or intermediate intern.
    {
        var d = try disassemble(&ev, "g: i: \"group-${toString g}-entry-${builtins.toString i}\"");
        defer d.deinit(testing.allocator);
        try testing.expect(d.contains("str_cat_fmt"));
        try testing.expect(!d.contains("call"));
    }
    const fmt_val = try ev.evaluate("let g = -7; i = 42; b = true; f = false; n = null; in \"${toString g}:${toString i}:${toString b}:${toString f}:${toString n}:${toString [ 1 2 ]}\"");
    try testing.expectEqualStrings("-7:42:1:::1 2", ev.intern.get(fmt_val.asInternId()));
    // Shadowed `toString` must NOT use `str_cat_fmt`.
    const shadow_val = try ev.evaluate("let toString = _: \"custom\"; in \"x-${toString 5}\"");
    try testing.expectEqualStrings("x-custom", ev.intern.get(shadow_val.asInternId()));
    // Uncoercible value in `${toString ...}` still raises TypeError.
    try testing.expectError(error.TypeError, ev.evaluate("\"x-${toString (y: y)}\""));

    // 3. Extended projection pushdown: `s.k or def`, `s ? k`, and static literal `//` chains.
    {
        var d = try disassemble(&ev, "x: let s = { a = x + 1; b = 2; } // { b = x * 3; c = 9; }; in (s.a or 0) + (s.missing or 5) + (if s ? b && !(s ? nope) then s.b else 0)");
        defer d.deinit(testing.allocator);
        try testing.expect(!d.contains("attrs_new"));
        try testing.expect(!d.contains("attrs_merge"));
    }
    try testing.expectEqual(
        @as(i64, 23),
        (try ev.evaluate("let x = 4; s = { a = x + 1; b = 2; } // { b = x * 3; c = 9; }; in (s.a or 0) + (s.missing or 5) + (if s ? b && !(s ? nope) then s.b else 0) + (if s ? a then 1 else 0)")).asInt(),
    );
    // Shadowing `true`/`false` must NOT corrupt scalar-replaced `s ? k` booleans.
    try testing.expectEqual(
        @as(i64, 1),
        (try ev.evaluate("let true = 99; false = 88; s = { a = 1; }; in if s ? a && !(s ? b) then 1 else 0")).asInt(),
    );
}
