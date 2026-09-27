//! Compile-time shortcut list/attrset deforestation (Track 2 Layer A).
//!
//! Recognizes saturated applications of unshadowed Nix builtins whose producer
//! argument is a saturated unshadowed `map` / `genList` / `filter` / `mapAttrs`
//! call, lowering them either to algebraic simplifications (`length (map f xs)
//! -> length xs`, `concatLists (map f xs) -> concatMap f xs`, `attrNames
//! (mapAttrs f s) -> attrNames s`, ...) or to the internal fused builtins in
//! `src/expr/vm/builtins/deforestation.zig`.
//!
//! Soundness invariants:
//! - Every head (`consumer` and `producer`) is resolved via
//!   `builtin_strictness.resolveStaticHead` (guarantees unshadowed lexical scope
//!   and no `scopedImport` base override).
//! - Any rewrite that discards `f` checks BOTH `isPureCallable(f)` (for `map`/
//!   `genList` where `map` forces `f` & checks callability) AND
//!   `isWellScoped(f)` (so compile-time `UndefinedVariable`/`DuplicateAttr` in
//!   `f` is never silently dropped).
//! - Every emitted fused call preserves exact Nix argument force order, lazy
//!   seed semantics (`foldl'`), and `map`-vs-`genList` callability checks.

const std = @import("std");
const ast = @import("syntax").ast;
const runtime = @import("runtime");
const builtins = runtime.builtins;
const BuiltinId = builtins.BuiltinId;
const Value = runtime.value.Value;
const bytecode = @import("../bytecode.zig");
const OpCode = bytecode.OpCode;
const compiler_mod = @import("context.zig");
const emit = @import("emit.zig");
const builtin_strictness = @import("builtin_strictness.zig");
const lambda = @import("lambda.zig");

const Compiler = compiler_mod.Compiler;
const Node = compiler_mod.Node;
const unwrapParens = ast.unwrapParens;

const StaticCall = struct {
    id: BuiltinId,
    args: [3]*const Node,
    arity: u8,
};

fn matchStaticCall(self: *Compiler, expr_raw: *const Node) !?StaticCall {
    var args_rev: [3]*const Node = undefined;
    var k: usize = 0;
    var head: *const Node = unwrapParens(expr_raw);
    while (head.tag == .apply) {
        if (k >= args_rev.len) return null;
        args_rev[k] = head.data.apply.arg;
        k += 1;
        head = unwrapParens(head.data.apply.func);
    }
    if (k == 0) return null;
    const resolved = (try builtin_strictness.resolveStaticHead(
        self.source,
        self.intern,
        head,
        self,
        builtin_strictness.NoInnerShadow{},
    )) orelse return null;
    if (k != resolved.strictness.arity) return null;
    var args_in_order: [3]*const Node = undefined;
    for (0..k) |i| {
        args_in_order[i] = args_rev[k - 1 - i];
    }
    return .{
        .id = resolved.id,
        .args = args_in_order,
        .arity = @intCast(k),
    };
}

/// True iff evaluating `node` is pure (cannot throw or emit trace/warn) and
/// guaranteed to produce a callable value, excluding heavy I/O / import
/// builtins whose `map` call sites participate in speculative prefetching.
fn isPureCallable(self: *Compiler, node_raw: *const Node) !bool {
    const node = unwrapParens(node_raw);
    if (node.tag == .lambda or node.tag == .lambda_attrs) return true;
    const resolved = (try builtin_strictness.resolveStaticHead(
        self.source,
        self.intern,
        node,
        self,
        builtin_strictness.NoInnerShadow{},
    )) orelse return false;
    return switch (resolved.id) {
        .import,
        .scopedImport,
        .fetchurl,
        .fetchTarball,
        .fetchGit,
        .fetchTree,
        .readFile,
        .readFileType,
        .readDir,
        .derivation,
        .derivationStrict,
        => false,
        else => true,
    };
}

fn hasActiveWith(self: *const Compiler) bool {
    var cur: ?*const Compiler = self;
    while (cur) |c| : (cur = c.parent) {
        if (c.with_scopes.items.len > 0) return true;
    }
    return false;
}

fn isNameBound(self: *Compiler, name: []const u8) !bool {
    if (std.mem.eql(u8, name, "builtins") or
        std.mem.eql(u8, name, "__curPos") or
        std.mem.eql(u8, name, "__nixPath") or
        builtins.ambientIdForName(name) != null or
        builtins.hasConstant(name))
    {
        return !self.scoped_base;
    }
    if (hasActiveWith(self)) return true;
    return builtin_strictness.isBoundInCompilerChain(self, try self.intern.intern(name));
}

/// Conservative compile-time check that discarding `node` cannot hide a
/// compile-time error (`UndefinedVariable`, `DuplicateAttr`, invalid
/// interpolation, etc.).
fn isWellScoped(self: *Compiler, node_raw: *const Node) !bool {
    if ((try builtin_strictness.resolveStaticHead(
        self.source,
        self.intern,
        node_raw,
        self,
        builtin_strictness.NoInnerShadow{},
    )) != null) return true;

    var locals: [16][]const u8 = undefined;
    var budget: u8 = 64;
    return isWellScopedRec(self, node_raw, &locals, 0, &budget);
}

fn isWellScopedRec(
    self: *Compiler,
    node_raw: *const Node,
    locals: *[16][]const u8,
    local_len: usize,
    budget: *u8,
) !bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    const node = unwrapParens(node_raw);
    return switch (node.tag) {
        .integer, .float_val, .uri => true,
        .string, .path => blk: {
            const atom = node.data.atom;
            const text = self.source[atom.offset .. atom.offset + atom.len];
            break :blk std.mem.indexOf(u8, text, "${") == null;
        },
        .identifier => blk: {
            const atom = node.data.atom;
            const name = if (atom.len == 0)
                self.intern.get(@intCast(atom.offset))
            else
                self.source[atom.offset .. atom.offset + atom.len];
            for (locals[0..local_len]) |bound| {
                if (std.mem.eql(u8, bound, name)) break :blk true;
            }
            break :blk try isNameBound(self, name);
        },
        .unary_op => try isWellScopedRec(self, node.data.unary.expr, locals, local_len, budget),
        .binary_op => try isWellScopedRec(self, node.data.binary.left, locals, local_len, budget) and
            try isWellScopedRec(self, node.data.binary.right, locals, local_len, budget),
        .apply => try isWellScopedRec(self, node.data.apply.func, locals, local_len, budget) and
            try isWellScopedRec(self, node.data.apply.arg, locals, local_len, budget),
        .if_else => try isWellScopedRec(self, node.data.if_else.cond, locals, local_len, budget) and
            try isWellScopedRec(self, node.data.if_else.then_branch, locals, local_len, budget) and
            try isWellScopedRec(self, node.data.if_else.else_branch, locals, local_len, budget),
        .attr_path => blk: {
            const ap = node.data.attr_path;
            for (ap.segments) |seg| {
                if (builtin_strictness.decodeSimpleStaticSegment(self.source, seg) == null) break :blk false;
            }
            break :blk try isWellScopedRec(self, ap.root, locals, local_len, budget);
        },
        .has_attr => blk: {
            const ha = node.data.has_attr;
            for (ha.segments) |seg| {
                if (builtin_strictness.decodeSimpleStaticSegment(self.source, seg) == null) break :blk false;
            }
            break :blk try isWellScopedRec(self, ha.root, locals, local_len, budget);
        },
        .list => blk: {
            for (node.data.list.items) |item| {
                if (!try isWellScopedRec(self, item, locals, local_len, budget)) break :blk false;
            }
            break :blk true;
        },
        .lambda => blk: {
            if (local_len >= locals.len) break :blk false;
            const lam = node.data.lambda;
            locals[local_len] = self.source[lam.param_offset .. lam.param_offset + lam.param_len];
            break :blk try isWellScopedRec(self, lam.body, locals, local_len + 1, budget);
        },
        else => false,
    };
}

/// True iff `node` is literally the identity lambda `i: i`.
fn isIdentityLambda(source: []const u8, node_raw: *const Node) bool {
    const node = unwrapParens(node_raw);
    if (node.tag != .lambda) return false;
    const lam = node.data.lambda;
    const param = source[lam.param_offset .. lam.param_offset + lam.param_len];
    const body = unwrapParens(lam.body);
    if (body.tag != .identifier) return false;
    const atom = body.data.atom;
    if (atom.len == 0) return false;
    return std.mem.eql(u8, param, source[atom.offset .. atom.offset + atom.len]);
}

/// True iff `node` is an identity or literal-constant 1-arg lambda that would
/// hit `builtinGenList`'s eager non-thunk fast path (which alters non-strict
/// `<CODE>` rendering compared to `map`).
fn isTrivialGenListLambda(source: []const u8, node_raw: *const Node) bool {
    if (isIdentityLambda(source, node_raw)) return true;
    const node = unwrapParens(node_raw);
    if (node.tag != .lambda) return false;
    const body = unwrapParens(node.data.lambda.body);
    return switch (body.tag) {
        .integer, .float_val, .uri => true,
        .string => blk: {
            const atom = body.data.atom;
            break :blk std.mem.indexOf(u8, source[atom.offset .. atom.offset + atom.len], "${") == null;
        },
        .identifier => blk: {
            const atom = body.data.atom;
            if (atom.len == 0) break :blk false;
            const name = source[atom.offset .. atom.offset + atom.len];
            break :blk std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false") or std.mem.eql(u8, name, "null");
        },
        else => false,
    };
}

fn emitSingleArgBuiltin(self: *Compiler, id: BuiltinId, arg: *const Node, op: OpCode) !void {
    try self.builder.emitConstant(self.allocator, Value.builtin(@intFromEnum(id)));
    if (lambda.isCompactEagerArg(self.source, arg)) {
        try self.compileNode(arg);
    } else {
        try lambda.compileSpineArg(self, arg);
    }
    try emit.emitOp(self, op);
}

/// Ascending list of fused-call argument indices that are unconditionally
/// forced, in VM force order (see `emitFusedCall`).
const EagerOrder = struct {
    buf: [4]u8 = undefined,
    len: u8 = 0,

    fn add(self: *EagerOrder, idx: u8, cond: bool) void {
        if (!cond) return;
        std.debug.assert(self.len == 0 or self.buf[self.len - 1] < idx);
        self.buf[self.len] = idx;
        self.len += 1;
    }

    fn slice(self: *const EagerOrder) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Eager order for a fused `foldl' op nul (producer fn src)` (args
/// `op, nul, fn, src`): `op` is forced and checked callable, then `src` is
/// forced, and `fn` is forced after `src` (`map`/`filter` only when it is
/// non-empty). So `src` is eager only when `op`'s check cannot fail, and `fn`
/// only when it is a pure callable, whose early evaluation is unobservable.
fn foldlFusedOrder(self: *Compiler, op_node: *const Node, fn_node: *const Node) !EagerOrder {
    var order: EagerOrder = .{};
    order.add(0, true);
    if (!try isPureCallable(self, op_node)) return order;
    order.add(2, try isPureCallable(self, fn_node));
    order.add(3, true);
    return order;
}

fn emitFusedCall(
    self: *Compiler,
    id: BuiltinId,
    args: []const *const Node,
    ordered_strict: []const u8,
    op: OpCode,
) !void {
    std.debug.assert(args.len >= 2 and args.len <= 4);
    var eager_mask: u8 = 0;
    for (ordered_strict) |idx| {
        if (!lambda.isCompactEagerArg(self.source, args[idx])) break;
        eager_mask |= @as(u8, 1) << @as(u3, @intCast(idx));
        if (!builtin_strictness.exprProducesWhnf(self.source, self.intern, args[idx], self)) break;
    }

    try self.builder.emitConstant(self.allocator, Value.builtin(@intFromEnum(id)));
    for (0..args.len) |idx| {
        if ((eager_mask & (@as(u8, 1) << @as(u3, @intCast(idx)))) != 0) {
            try self.compileNode(args[idx]);
        } else {
            try lambda.compileSpineArg(self, args[idx]);
        }
    }
    const call_op: OpCode = if (op == .call_tail) .call_tail_n else .call_n;
    try emit.emitOpByte(self, call_op, @intCast(args.len));
}

/// Attempt to compile a saturated application `head args_rev[k-1] ... args_rev[0]`
/// via algebraic list/attrset deforestation or an internal fused builtin.
/// Returns `true` iff compilation was handled.
pub fn compileDeforestedCall(
    self: *Compiler,
    head: *const Node,
    args_rev: []const *const Node,
    op: OpCode,
) !bool {
    if (args_rev.len == 0 or args_rev.len > 3) return false;
    const resolved = (try builtin_strictness.resolveStaticHead(
        self.source,
        self.intern,
        head,
        self,
        builtin_strictness.NoInnerShadow{},
    )) orelse return false;
    if (args_rev.len != resolved.strictness.arity) return false;

    var args: [3]*const Node = undefined;
    for (0..args_rev.len) |i| {
        args[i] = args_rev[args_rev.len - 1 - i];
    }

    switch (resolved.id) {
        .length => {
            var cur = args[0];
            var peeled = false;
            while (try matchStaticCall(self, cur)) |inner| {
                if (inner.id == .map and try isPureCallable(self, inner.args[0]) and try isWellScoped(self, inner.args[0])) {
                    cur = inner.args[1];
                    peeled = true;
                    continue;
                }
                break;
            }
            if (try matchStaticCall(self, cur)) |inner| {
                if (inner.id == .genList and
                    try isPureCallable(self, inner.args[0]) and
                    try isWellScoped(self, inner.args[0]) and
                    builtin_strictness.isNonNegativeIntLiteral(inner.args[1], self.source))
                {
                    if (op == .call_tail) {
                        try lambda.compileTailExpression(self, inner.args[1]);
                    } else {
                        try self.compileNode(inner.args[1]);
                    }
                    return true;
                }
                if (inner.id == .filter) {
                    // `filter` forces its list first, its predicate only when non-empty.
                    var order: EagerOrder = .{};
                    order.add(0, try isPureCallable(self, inner.args[0]));
                    order.add(1, true);
                    try emitFusedCall(self, .lengthFilter, &.{ inner.args[0], inner.args[1] }, order.slice(), op);
                    return true;
                }
            }
            if (peeled) {
                try emitSingleArgBuiltin(self, .length, cur, op);
                return true;
            }
            return false;
        },

        .attrNames => {
            var cur = args[0];
            var peeled = false;
            while (try matchStaticCall(self, cur)) |inner| {
                if (inner.id == .mapAttrs and try isWellScoped(self, inner.args[0])) {
                    cur = inner.args[1];
                    peeled = true;
                    continue;
                }
                break;
            }
            if (peeled) {
                try emitSingleArgBuiltin(self, .attrNames, cur, op);
                return true;
            }
            return false;
        },

        .hasAttr => {
            var cur = args[1];
            var peeled = false;
            while (try matchStaticCall(self, cur)) |inner| {
                if (inner.id == .mapAttrs and try isWellScoped(self, inner.args[0])) {
                    cur = inner.args[1];
                    peeled = true;
                    continue;
                }
                break;
            }
            if (peeled) {
                if (try lambda.compileFullyAppliedBuiltin(self, head, args[0], cur)) return true;
                try emitFusedCall(self, .hasAttr, &.{ args[0], cur }, &.{ 0, 1 }, op);
                return true;
            }
            return false;
        },

        .concatLists => {
            const inner = (try matchStaticCall(self, args[0])) orelse return false;
            if (inner.id == .map and try isPureCallable(self, inner.args[0])) {
                try emitFusedCall(self, .concatMap, &.{ inner.args[0], inner.args[1] }, &.{ 0, 1 }, op);
                return true;
            }
            return false;
        },

        .map => {
            const inner = (try matchStaticCall(self, args[1])) orelse return false;
            if (inner.id == .genList and
                isIdentityLambda(self.source, inner.args[0]) and
                try isPureCallable(self, args[0]) and
                !isTrivialGenListLambda(self.source, args[0]))
            {
                try emitFusedCall(self, .genList, &.{ args[0], inner.args[1] }, &.{ 0, 1 }, op);
                return true;
            }
            return false;
        },

        .foldlStrict => {
            const inner = (try matchStaticCall(self, args[2])) orelse return false;
            switch (inner.id) {
                .map => {
                    const order = try foldlFusedOrder(self, args[0], inner.args[0]);
                    if (try isPureCallable(self, inner.args[0])) {
                        if (try matchStaticCall(self, inner.args[1])) |gen| {
                            if (gen.id == .genList and isIdentityLambda(self.source, gen.args[0])) {
                                try emitFusedCall(self, .foldlGenList, &.{ args[0], args[1], inner.args[0], gen.args[1] }, order.slice(), op);
                                return true;
                            }
                        }
                    }
                    try emitFusedCall(self, .foldlMap, &.{ args[0], args[1], inner.args[0], inner.args[1] }, order.slice(), op);
                    return true;
                },
                .genList => {
                    const order = try foldlFusedOrder(self, args[0], inner.args[0]);
                    try emitFusedCall(self, .foldlGenList, &.{ args[0], args[1], inner.args[0], inner.args[1] }, order.slice(), op);
                    return true;
                },
                .filter => {
                    const order = try foldlFusedOrder(self, args[0], inner.args[0]);
                    try emitFusedCall(self, .foldlFilter, &.{ args[0], args[1], inner.args[0], inner.args[1] }, order.slice(), op);
                    return true;
                },
                else => return false,
            }
        },

        .concatStringsSep => {
            const inner = (try matchStaticCall(self, args[1])) orelse return false;
            switch (inner.id) {
                // `sep`, then the producer's list (or count), then its function
                // (only when non-empty for `map`/`filter`): the function is
                // eager only when it is a pure callable.
                .map, .genList, .filter => {
                    const pure_f = try isPureCallable(self, inner.args[0]);
                    var order: EagerOrder = .{};
                    order.add(0, true);
                    order.add(1, pure_f);
                    order.add(2, true);
                    if (inner.id == .map and pure_f) {
                        if (try matchStaticCall(self, inner.args[1])) |gen| {
                            if (gen.id == .genList and isIdentityLambda(self.source, gen.args[0])) {
                                try emitFusedCall(self, .concatStringsSepGenList, &.{ args[0], inner.args[0], gen.args[1] }, order.slice(), op);
                                return true;
                            }
                        }
                    }
                    const fused: BuiltinId = switch (inner.id) {
                        .map => .concatStringsSepMap,
                        .genList => .concatStringsSepGenList,
                        else => .concatStringsSepFilter,
                    };
                    try emitFusedCall(self, fused, &.{ args[0], inner.args[0], inner.args[1] }, order.slice(), op);
                    return true;
                },
                else => return false,
            }
        },

        .listToAttrs => {
            const inner = (try matchStaticCall(self, args[0])) orelse return false;
            switch (inner.id) {
                // The producer's list (or count) first, then its function.
                .map, .genList => {
                    const pure_f = try isPureCallable(self, inner.args[0]);
                    var order: EagerOrder = .{};
                    order.add(0, pure_f);
                    order.add(1, true);
                    if (inner.id == .map and pure_f) {
                        if (try matchStaticCall(self, inner.args[1])) |gen| {
                            if (gen.id == .genList and isIdentityLambda(self.source, gen.args[0])) {
                                try emitFusedCall(self, .listToAttrsGenList, &.{ inner.args[0], gen.args[1] }, order.slice(), op);
                                return true;
                            }
                        }
                    }
                    const fused: BuiltinId = if (inner.id == .map) .listToAttrsMap else .listToAttrsGenList;
                    try emitFusedCall(self, fused, &.{ inner.args[0], inner.args[1] }, order.slice(), op);
                    return true;
                },
                else => return false,
            }
        },

        .catAttrs => {
            const inner = (try matchStaticCall(self, args[1])) orelse return false;
            if (inner.id == .map) {
                // `name` (checked to be a string without context), then `xs`,
                // then `f` only when `xs` is non-empty.
                var order: EagerOrder = .{};
                order.add(0, true);
                if (builtin_strictness.isPlainStringLiteral(args[0], self.source)) {
                    order.add(1, try isPureCallable(self, inner.args[0]));
                    order.add(2, true);
                }
                try emitFusedCall(self, .catAttrsMap, &.{ args[0], inner.args[0], inner.args[1] }, order.slice(), op);
                return true;
            }
            return false;
        },

        .filter => {
            const inner = (try matchStaticCall(self, args[1])) orelse return false;
            if (inner.id == .map) {
                // `xs` first; `f` and then `p` only when it is non-empty.
                var order: EagerOrder = .{};
                order.add(0, try isPureCallable(self, args[0]));
                order.add(1, try isPureCallable(self, inner.args[0]));
                order.add(2, true);
                try emitFusedCall(self, .filterMap, &.{ args[0], inner.args[0], inner.args[1] }, order.slice(), op);
                return true;
            }
            return false;
        },

        .any => {
            const inner = (try matchStaticCall(self, args[1])) orelse return false;
            if (inner.id == .map) {
                // `p` is forced and checked callable, then `xs`, then `f`
                // only when `xs` is non-empty.
                var order: EagerOrder = .{};
                order.add(0, true);
                if (try isPureCallable(self, args[0])) {
                    order.add(1, try isPureCallable(self, inner.args[0]));
                    order.add(2, true);
                }
                try emitFusedCall(self, .anyMap, &.{ args[0], inner.args[0], inner.args[1] }, order.slice(), op);
                return true;
            }
            return false;
        },

        .all => {
            const inner = (try matchStaticCall(self, args[1])) orelse return false;
            if (inner.id == .map) {
                // `p` is forced and checked callable, then `xs`, then `f`
                // only when `xs` is non-empty.
                var order: EagerOrder = .{};
                order.add(0, true);
                if (try isPureCallable(self, args[0])) {
                    order.add(1, try isPureCallable(self, inner.args[0]));
                    order.add(2, true);
                }
                try emitFusedCall(self, .allMap, &.{ args[0], inner.args[0], inner.args[1] }, order.slice(), op);
                return true;
            }
            return false;
        },

        else => return false,
    }
}
