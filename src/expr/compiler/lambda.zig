//! Lowers lambdas and function application into chunks: value-lambda
//! uncurrying (`a: b: …` → one multi-param chunk), attrset-pattern lambdas
//! (formal validation, defaults, mutually-recursive binding cells), and
//! call-spine flattening into `call_n`/`call_tail_n`.
//! Emits per-chunk strictness metadata (`strict_param`/`strict_params`/
//! forwarding upvalue) that drives eager-vs-lazy argument passing.

const std = @import("std");
const compiler_mod = @import("context.zig");
const ast = @import("syntax").ast;
const bytecode = @import("../bytecode.zig");
const chunk = bytecode.chunk;
const heap_mod = @import("runtime").heap;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const OpCode = bytecode.OpCode;
const emit = @import("emit.zig");
const scope = @import("scope.zig");
const thunks = @import("thunks.zig");
const diagnostics = @import("diagnostics.zig");
const attr_names = @import("attr_names.zig");
const access = @import("access.zig");
const control = @import("control.zig");
const strictness = @import("strictness.zig");
const demand_prefix = @import("demand_prefix.zig");
const builtin_strictness = @import("builtin_strictness.zig");
const deforestation = @import("deforestation.zig");
const let = @import("let.zig");
const refs_mod = @import("refs.zig");
const binding_order = @import("binding_order.zig");
const fold = @import("fold.zig");

const Compiler = compiler_mod.Compiler;
const Node = compiler_mod.Node;
const InternId = types.InternId;
const ChunkBuilder = chunk.ChunkBuilder;
const diagnostic_atom = @import("diagnostic_atom.zig");
const diagnosticAtom = diagnostic_atom.diagnosticAtom;
const unwrapParens = ast.unwrapParens;

pub fn compileApply(self: *Compiler, node: *const Node) !void {
    try compileApplyWithOp(self, node, .call);
}

pub fn compileTailExpression(self: *Compiler, node: *const Node) anyerror!void {
    const unwrapped = unwrapParens(node);
    switch (unwrapped.tag) {
        .apply, .if_else, .let_in, .assert, .with_expr => {},
        else => return self.compileNode(node),
    }

    {
        const start = self.builder.code.items.len;
        try compileTailNodeImpl(self, unwrapped);
        const end = self.builder.code.items.len;
        if (try diagnostics.sourceSpanForNode(self, node)) |span| {
            try self.builder.addSourceMapEntry(self.allocator, start, end, span);
        }
        return;
    }
}

fn compileTailNodeImpl(self: *Compiler, node: *const Node) anyerror!void {
    switch (node.tag) {
        .apply => try compileApplyWithOp(self, node, .call_tail),
        .if_else => try control.compileIfElseTail(self, node),
        .let_in => try let.compileLetInWithTailBody(self, node),
        .assert => try control.compileAssertTail(self, node),
        .with_expr => try control.compileWithTail(self, node),
        else => unreachable,
    }
}

/// Compile one argument of a flattened `call_n` spine. We deliberately do
/// NOT use the runtime-adaptive `thunk_arg` op here: its eager-vs-thunk
/// check reads the callee at `stack[sp-1]`, which is the real callee only
/// for the *first* spine arg (later args would see the previous arg). So
/// immediate container values stay thunk-free and everything else becomes
/// a plain lazy thunk; the saturated `call_n` path then eagerly forces the
/// arg positions the callee chunk marks must-force (`strict_params`),
/// recovering eager-arg behavior with the callee actually known.
pub fn compileSpineArg(self: *Compiler, arg: *const Node) !void {
    // `raw_identifier`: a bare local/upvalue argument is already a lazy value in
    // its slot — push it directly (`loc_grab`/`up_grab`) instead of
    // wrapping it in a forwarding thunk that would just return it. Same laziness,
    // one fewer chunk + allocation each (as attr-set values already do).
    if (try access.compileImmediateContainerValue(self, arg, .{ .raw_identifier = true })) return;
    try thunks.compileThunk(self, arg);
}

fn compileApplyWithOp(self: *Compiler, node: *const Node, op: OpCode) !void {
    // Flatten the application spine `f a1 a2 ... aK` and, for K >= 2, emit
    // one `call_n K` instead of K nested `call`s. When the callee is an
    // uncurried (merged) closure of arity K this runs the body in a single
    // frame with no intermediate closure/PAP allocation; otherwise it
    // folds one arg at a time (same result). K == 1 keeps the original
    // single-arg path below (which still carries the eager-strict-arg and
    // tail-call-frame-reuse optimizations).
    {
        var args: [256]*const Node = undefined;
        var k: usize = 0;
        var head: *const Node = unwrapParens(node);
        while (head.tag == .apply and k < args.len) {
            args[k] = head.data.apply.arg;
            k += 1;
            head = unwrapParens(head.data.apply.func);
        }
        if (k >= 1 and head.tag != .apply and !self.registry.preserve_bindings) {
            if (try deforestation.compileDeforestedCall(self, head, args[0..k], op)) return;
        }
        if (k == 2 and head.tag != .apply and try compileFullyAppliedBuiltin(self, head, args[1], args[0])) return;
        if (k >= 2 and head.tag != .apply) {
            if (!self.registry.preserve_bindings) {
                if (try compileSaturatedStrictBuiltin(self, head, args[0..k], op)) return;
                if (try compileDirectlyAppliedMultiLambda(self, head, args[0..k], op)) return;
                if (try compileSelfRecursiveMultiCall(self, head, args[0..k], op)) return;
            }
            // `args` is in reverse (last-applied first); emit head then
            // a1..aK in application order.
            try self.compileNode(head);
            var i: usize = k;
            while (i > 0) {
                i -= 1;
                try compileSpineArg(self, args[i]);
            }
            const call_op: OpCode = if (op == .call_tail) .call_tail_n else .call_n;
            try emit.emitOpByte(self, call_op, @intCast(k));
            return;
        }
    }

    const ap = node.data.apply;
    if (try isImmediateSelfCall(self, ap.func, 1)) {
        if ((self.self_rec_strict_mask & 1) != 0 and isCompactEagerArg(self.source, ap.arg)) {
            try self.compileNode(ap.arg);
        } else if (try access.compileImmediateContainerValue(self, ap.arg, .{ .raw_identifier = true })) {
            // Immediate value or bare local/upvalue reference.
        } else {
            try thunks.compileThunk(self, ap.arg);
        }
        const self_op: OpCode = if (op == .call_tail) .call_self_tail else .call_self;
        try emit.emitOp(self, self_op);
        self.builder.fused_dispatch_weight += 3;
        return;
    }
    try self.compileNode(ap.func);
    // Directly-applied lambda `(x: body) arg` (whose body must-forces `x`) or
    // `({ ... }: body) arg` (whose `attr_bind` unconditionally forces `arg`),
    // or a saturated strict self-recursive call (`fib (n - 1)`): evaluate `arg`
    // straight onto the stack instead of thunking or paying `thunk_arg`'s
    // `runIsolatedFrame` hop per call.
    if (let.isEagerEvalShape(ap.arg) and try directlyAppliedStrictLambda(self, ap.func)) {
        // Statically-known strict callee: eager arg, no runtime check.
        try self.compileNode(ap.arg);
    } else if (!self.registry.preserve_bindings and
        isCompactEagerArg(self.source, ap.arg) and
        try isSelfRecursiveStrictSingleCall(self, ap.func))
    {
        try self.compileNode(ap.arg);
    } else if (try access.compileImmediateContainerValue(self, ap.arg, .{ .raw_identifier = true })) {
        // Immediate value (literal/empty list/...) or a bare local/upvalue
        // reference: already a lazy value, so pass it directly rather than
        // wrapping it in a forwarding thunk (see `compileSpineArg`).
    } else {
        // Dynamically-dispatched call: defer the thunk-vs-eager decision
        // to runtime via `thunk_arg`, which reads the callee's strictness.
        try thunks.compileApplyArgThunk(self, ap.arg);
    }
    try emit.emitOp(self, op);
}

/// True when `expr` is a compact non-branching expression that is safe to
/// inline directly onto the caller's stack for a known strict builtin without
/// inflating the enclosing chunk past `speculation_min_code_bytes` (which
/// would flip `body_is_substantial` on tiny wrapper chunks and trigger
/// speculative cascades) or eagerly evaluating arbitrary calls (`apply`).
pub fn isCompactEagerArg(source: []const u8, expr_in: *const Node) bool {
    var budget: u8 = 4;
    return isCompactEagerArgBudget(source, expr_in, &budget);
}

fn isCompactEagerArgBudget(source: []const u8, expr_in: *const Node, budget: *u8) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    const expr = unwrapParens(expr_in);
    return switch (expr.tag) {
        // Lambdas compile into their own child chunk and emit only a tiny
        // `closure`/`closure_cap` in the parent (smaller than `thunk_shell`).
        .integer, .float_val, .uri, .identifier, .lambda, .lambda_attrs => true,
        .string => blk: {
            const atom = expr.data.atom;
            const text = source[atom.offset .. atom.offset + atom.len];
            if (std.mem.indexOf(u8, text, "${") == null) break :blk true;
            break :blk isCompactInterpolatedString(text);
        },
        .path => blk: {
            const atom = expr.data.atom;
            const text = source[atom.offset .. atom.offset + atom.len];
            break :blk std.mem.indexOf(u8, text, "${") == null;
        },
        .list => expr.data.list.items.len == 0,
        .attr_set => expr.data.attr_set.entries.len == 0 and !expr.data.attr_set.recursive,
        .unary_op => isCompactEagerArgBudget(source, expr.data.unary.expr, budget),
        .binary_op => isCompactEagerArgBudget(source, expr.data.binary.left, budget) and isCompactEagerArgBudget(source, expr.data.binary.right, budget),
        .attr_path => blk: {
            const ap = expr.data.attr_path;
            if (ap.segments.len > budget.*) break :blk false;
            budget.* -= @intCast(ap.segments.len);
            for (ap.segments) |seg| {
                if (builtin_strictness.decodeSimpleStaticSegment(source, seg) == null) break :blk false;
            }
            break :blk isCompactEagerArgBudget(source, ap.root, budget);
        },
        .has_attr => blk: {
            const ha = expr.data.has_attr;
            if (ha.segments.len > budget.*) break :blk false;
            budget.* -= @intCast(ha.segments.len);
            for (ha.segments) |seg| {
                if (builtin_strictness.decodeSimpleStaticSegment(source, seg) == null) break :blk false;
            }
            break :blk isCompactEagerArgBudget(source, ha.root, budget);
        },
        else => false,
    };
}

/// True for a short double-quoted string with at most 4 tiny interpolations
/// (identifiers, static attr paths, or simple 1-arg calls like `${toString i}`),
/// safe to evaluate inline as a saturated strict-builtin argument without
/// bloating caller chunks past `speculation_min_code_bytes`.
fn isCompactInterpolatedString(text: []const u8) bool {
    if (text.len < 2 or text.len > 128 or text[0] != '"' or text[text.len - 1] != '"') return false;
    const inner = text[1 .. text.len - 1];
    var i: usize = 0;
    var interps: u8 = 0;
    while (i < inner.len) {
        if (inner[i] == '\\') {
            if (i + 1 >= inner.len) return false;
            i += 2;
            continue;
        }
        if (inner[i] == '$' and i + 1 < inner.len and inner[i + 1] == '{') {
            interps += 1;
            if (interps > 4) return false;
            const start = i + 2;
            var j = start;
            var tokens: u8 = 0;
            var in_tok = false;
            while (j < inner.len and inner[j] != '}') : (j += 1) {
                const c = inner[j];
                if (c == ' ') {
                    in_tok = false;
                } else if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '\'' or c == '-') {
                    if (!in_tok) {
                        tokens += 1;
                        if (tokens > 2) return false;
                        in_tok = true;
                    }
                } else {
                    return false;
                }
            }
            if (j >= inner.len or j == start or j - start > 32 or tokens == 0) return false;
            i = j + 1;
            continue;
        }
        i += 1;
    }
    return interps > 0;
}

/// Lower a saturated multi-arg call (`k >= 2`) to a known strict builtin by
/// eagerly evaluating its compact `ordered_strict` prefix arguments in exact
/// VM force order, folding non-effectful `builtins.<name>` heads to a direct
/// `Value.builtin` constant, and specializing compact WHNF `builtins.seq`.
fn compileSaturatedStrictBuiltin(
    self: *Compiler,
    head: *const Node,
    args_rev: []const *const Node,
    op: OpCode,
) !bool {
    const resolved = (try builtin_strictness.resolveStaticHead(
        self.source,
        self.intern,
        head,
        self,
        builtin_strictness.NoInnerShadow{},
    )) orelse return false;
    const bs = resolved.strictness;
    if (args_rev.len != bs.arity) return false;

    var args_in_order: [3]*const Node = undefined;
    for (0..bs.arity) |i| {
        args_in_order[i] = args_rev[bs.arity - 1 - i];
    }

    // `builtins.seq a b` → `compile(a); pop; compile(b)` when both operands
    // are compact and provably produce WHNF (preserving `seq`'s force of both
    // operands, e.g. keeping `foldl'` lazy-seed returns on the builtin path).
    if (resolved.id == .seq and bs.arity == 2 and
        isCompactEagerArg(self.source, args_in_order[0]) and
        isCompactEagerArg(self.source, args_in_order[1]) and
        builtin_strictness.exprProducesWhnf(self.source, self.intern, args_in_order[0], self) and
        builtin_strictness.exprProducesWhnf(self.source, self.intern, args_in_order[1], self))
    {
        try self.compileNode(args_in_order[0]);
        try emit.emitOp(self, .pop);
        if (op == .call_tail) {
            try compileTailExpression(self, args_in_order[1]);
        } else {
            try self.compileNode(args_in_order[1]);
        }
        return true;
    }

    var ordered_buf: [3]u8 = undefined;
    const ordered = builtin_strictness.effectiveOrderedStrict(resolved.id, bs, args_in_order[0..bs.arity], self.source, &ordered_buf);
    var eager_mask: u8 = 0;
    for (ordered) |idx| {
        if (!isCompactEagerArg(self.source, args_in_order[idx])) break;
        eager_mask |= @as(u8, 1) << @as(u3, @intCast(idx));
        // Stop marking later args eager if this arg might return an unforced
        // thunk (e.g. `foldl' op (throw "x") []`), so we never reorder a later
        // arg's evaluation ahead of forcing that returned thunk.
        if (!builtin_strictness.exprProducesWhnf(self.source, self.intern, args_in_order[idx], self)) break;
    }

    if (!builtin_strictness.keepExplicitBuiltinsHead(resolved.id)) {
        try self.builder.emitConstant(self.allocator, Value.builtin(@backingInt(resolved.id)));
    } else {
        try self.compileNode(head);
    }
    for (0..bs.arity) |idx| {
        if ((eager_mask & (@as(u8, 1) << @as(u3, @intCast(idx)))) != 0) {
            try self.compileNode(args_in_order[idx]);
        } else {
            try compileSpineArg(self, args_in_order[idx]);
        }
    }
    const call_op: OpCode = if (op == .call_tail) .call_tail_n else .call_n;
    try emit.emitOpByte(self, call_op, @intCast(bs.arity));
    return true;
}

/// Lower a directly-applied saturated multi-arg value lambda
/// `(p0: p1: ...: body) a0 a1 ...` by evaluating its strict parameter
/// arguments directly onto the stack instead of wrapping them in thunks that
/// `doCallN`'s `forceStrictArgs` would immediately force.
fn compileDirectlyAppliedMultiLambda(
    self: *Compiler,
    head: *const Node,
    args_rev: []const *const Node,
    op: OpCode,
) !bool {
    if (head.tag != .lambda or args_rev.len > types.max_uncurry_arity) return false;
    var param_ids: [types.max_uncurry_arity]InternId = undefined;
    var n: usize = 0;
    var cur: *const Node = head;
    while (n < types.max_uncurry_arity and cur.tag == .lambda) {
        const lam = cur.data.lambda;
        const id = try self.intern.intern(self.source[lam.param_offset .. lam.param_offset + lam.param_len]);
        for (param_ids[0..n]) |prev| {
            if (prev == id) return false;
        }
        param_ids[n] = id;
        n += 1;
        cur = unwrapParens(lam.body);
    }
    if (n != args_rev.len) return false;

    const strict_mask = try strictness.strictParamsMask(self.allocator, self.intern, self.source, cur, param_ids[0..n], null, self);
    if (strict_mask == 0) return false;

    var eager_mask: u8 = 0;
    for (0..n) |idx| {
        const bit = @as(u8, 1) << @as(u3, @intCast(idx));
        if ((strict_mask & bit) == 0) continue;
        const arg = args_rev[n - 1 - idx];
        if (!let.isEagerEvalShape(arg)) break;
        eager_mask |= bit;
        if (!builtin_strictness.exprProducesWhnf(self.source, self.intern, arg, self)) break;
    }
    if (eager_mask == 0) return false;

    try self.compileNode(head);
    for (0..n) |idx| {
        const arg = args_rev[n - 1 - idx];
        if ((eager_mask & (@as(u8, 1) << @as(u3, @intCast(idx)))) != 0) {
            try self.compileNode(arg);
        } else {
            try compileSpineArg(self, arg);
        }
    }
    const call_op: OpCode = if (op == .call_tail) .call_tail_n else .call_n;
    try emit.emitOpByte(self, call_op, @intCast(n));
    return true;
}

/// Walk enclosing compilers to see if `head_raw` is an unshadowed identifier
/// referring to a known local `let`-bound lambda or enclosing self-recursive
/// lambda of arity `arity`. Returns its strict-parameter bitmask, or 0 if not
/// a matching known call.
fn resolveSelfRecursiveStrictMask(self: *Compiler, head_raw: *const Node, arity: usize) !u8 {
    const head = unwrapParens(head_raw);
    if (head.tag != .identifier) return 0;
    const atom = head.data.atom;
    const name_id = if (atom.len == 0)
        @as(InternId, @intCast(atom.offset))
    else
        try self.intern.intern(self.source[atom.offset .. atom.offset + atom.len]);

    var cur: ?*const Compiler = self;
    while (cur) |c| : (cur = c.parent) {
        if (scope.resolveLocalId(c, name_id)) |local_slot| {
            var i: usize = c.known_fns.items.len;
            while (i > 0) {
                i -= 1;
                const kf = c.known_fns.items[i];
                if (kf.name_id == name_id and kf.slot == local_slot) {
                    if (kf.arity != arity) return 0;
                    return if (arity == 1) (if (kf.forces_first) 1 else 0) else kf.strict_mask;
                }
            }
            return 0;
        }
        if (c.self_rec_name) |rec_name| {
            if (rec_name == name_id) {
                return if (c.self_rec_arity == arity) c.self_rec_strict_mask else 0;
            }
        }
    }
    return 0;
}

fn isImmediateSelfCall(self: *const Compiler, head_raw: *const Node, arity: usize) !bool {
    if (self.registry.preserve_bindings) return false;
    const rec_name = self.self_rec_name orelse return false;
    if (self.self_rec_arity != arity) return false;
    const head = unwrapParens(head_raw);
    if (head.tag != .identifier) return false;
    const atom = head.data.atom;
    const name_id = if (atom.len == 0)
        @as(InternId, @intCast(atom.offset))
    else
        try self.intern.intern(self.source[atom.offset .. atom.offset + atom.len]);
    if (name_id != rec_name) return false;
    return scope.resolveLocalId(self, name_id) == null;
}

fn isSelfRecursiveStrictSingleCall(self: *Compiler, func_raw: *const Node) !bool {
    return (try resolveSelfRecursiveStrictMask(self, func_raw, 1) & 1) != 0;
}

/// Lower a saturated self-recursive multi-arg call `go a0 a1 ...` by evaluating
/// its compact strict arguments directly onto the stack instead of wrapping
/// them in spine thunks that `forceStrictArgs` would immediately force. When
/// targeting the immediately executing chunk (`isImmediateSelfCall`), also
/// emit `call_self_n` / `call_self_tail_n` to stay directly on `frame.chunk_ptr`.
fn compileSelfRecursiveMultiCall(
    self: *Compiler,
    head: *const Node,
    args_rev: []const *const Node,
    op: OpCode,
) !bool {
    const n = args_rev.len;
    if (n > types.max_uncurry_arity) return false;
    const immediate_self = try isImmediateSelfCall(self, head, n);
    const strict_mask = if (immediate_self)
        self.self_rec_strict_mask
    else
        try resolveSelfRecursiveStrictMask(self, head, n);
    if (!immediate_self and strict_mask == 0) return false;

    var eager_mask: u8 = 0;
    for (0..n) |idx| {
        const bit = @as(u8, 1) << @as(u3, @intCast(idx));
        if ((strict_mask & bit) == 0) continue;
        const arg = args_rev[n - 1 - idx];
        if (!isCompactEagerArg(self.source, arg)) break;
        eager_mask |= bit;
        if (!builtin_strictness.exprProducesWhnf(self.source, self.intern, arg, self)) break;
    }
    if (!immediate_self and eager_mask == 0) return false;

    if (!immediate_self) try self.compileNode(head);
    for (0..n) |idx| {
        const arg = args_rev[n - 1 - idx];
        if ((eager_mask & (@as(u8, 1) << @as(u3, @intCast(idx)))) != 0) {
            try self.compileNode(arg);
        } else {
            try compileSpineArg(self, arg);
        }
    }
    if (immediate_self) {
        const self_op: OpCode = if (op == .call_tail) .call_self_tail_n else .call_self_n;
        try emit.emitOpByte(self, self_op, @intCast(n));
        self.builder.fused_dispatch_weight += 3;
    } else {
        const call_op: OpCode = if (op == .call_tail) .call_tail_n else .call_n;
        try emit.emitOpByte(self, call_op, @intCast(n));
    }
    return true;
}

const InlineBuiltin = enum { sub, mul, div, less_than, get_attr, has_attr };

/// Recognize `builtins.<name>` only when `builtins` really denotes the global
/// set. A local/ancestor binding shadows it, and scopedImport replaces the
/// whole base environment, so neither case may use this intrinsic path.
fn inlineBuiltinHead(self: *Compiler, head_raw: *const Node) !?InlineBuiltin {
    if (self.scoped_base) return null;
    const head = unwrapParens(head_raw);
    if (head.tag != .attr_path or head.data.attr_path.segments.len != 1) return null;
    const root = unwrapParens(head.data.attr_path.root);
    if (root.tag != .identifier) return null;
    const root_name = attr_names.identText(self, root.data.atom);
    if (!std.mem.eql(u8, root_name, "builtins")) return null;

    const builtins_id = try self.intern.intern("builtins");
    if (scope.resolveLocalId(self, builtins_id) != null) return null;
    var parent = self.parent;
    while (parent) |p| : (parent = p.parent) {
        if (scope.resolveLocalId(p, builtins_id) != null) return null;
    }

    const segment = head.data.attr_path.segments[0];
    if (attr_names.hasInterpolation(self, segment)) return null;
    const name = self.intern.get(try attr_names.intern(self, segment));
    if (std.mem.eql(u8, name, "sub")) return .sub;
    if (std.mem.eql(u8, name, "mul")) return .mul;
    if (std.mem.eql(u8, name, "div")) return .div;
    if (std.mem.eql(u8, name, "lessThan")) return .less_than;
    if (std.mem.eql(u8, name, "getAttr")) return .get_attr;
    if (std.mem.eql(u8, name, "hasAttr")) return .has_attr;
    return null;
}

/// Lower saturated builtins with exact VM-operator equivalents. Arithmetic
/// operands are evaluated in builtin argument order. Attribute operations are
/// limited to a compile-time string name, which removes both applications and
/// the builtins-set lookup without changing name-vs-set error ordering.
pub fn compileFullyAppliedBuiltin(self: *Compiler, head: *const Node, first: *const Node, second: *const Node) !bool {
    const builtin = try inlineBuiltinHead(self, head) orelse return false;
    switch (builtin) {
        .sub, .mul, .div, .less_than => {
            try self.compileNode(first);
            try self.compileNode(second);
            try emit.emitOp(self, switch (builtin) {
                .sub => .int_sub,
                .mul => .int_mul,
                .div => .int_div,
                .less_than => .cmp_lt,
                else => unreachable,
            });
        },
        .get_attr, .has_attr => {
            const name = (try fold.tryFoldConstant(self, first)) orelse return false;
            if (!name.isString()) return false;
            const name_id = name.asInternId();
            if (builtin == .get_attr) {
                if (try access.compileStaticAttrSelectionById(self, second, name_id)) return true;
                try self.compileNode(second);
                try emit.emitGetAttr(self, name_id);
            } else {
                if (try access.compileStaticHasAttrById(self, second, name_id)) return true;
                try self.compileNode(second);
                try emit.emitInternOp(self, .attr_has_strict, .attr_has_strict_w, name_id);
            }
        },
    }
    return true;
}

/// Detect the forwarding shape `param: f param` where `f` is a captured
/// free variable, returning `f`'s upvalue index (its position in the
/// child's capture list). The lambda then forces its parameter iff `f`
/// does — resolved at the call site. `null` when the body is not this
/// exact shape.
fn forwardingUpvalue(self: *Compiler, child: *Compiler, body: *const Node, param_name: []const u8) ?u16 {
    const b = unwrapParens(body);
    if (b.tag != .apply) return null;
    const func = unwrapParens(b.data.apply.func);
    const arg = unwrapParens(b.data.apply.arg);
    if (func.tag != .identifier or arg.tag != .identifier) return null;
    const arg_name = attr_names.identText(self, arg.data.atom);
    if (!std.mem.eql(u8, arg_name, param_name)) return null;
    const func_name = attr_names.identText(self, func.data.atom);
    if (std.mem.eql(u8, func_name, param_name)) return null;
    // Upvalue index == position in the child's capture list (upvalues
    // are staged from captures in order).
    for (child.captures.items, 0..) |cap, idx| {
        if (std.mem.eql(u8, cap.name, func_name)) {
            return if (idx <= std.math.maxInt(u16)) @intCast(idx) else null;
        }
    }
    return null;
}

/// True iff `func` is a `x: body` lambda whose body must-force its
/// parameter (so a caller may pass its argument eagerly). Unwraps parens
/// first — a directly-applied lambda is nearly always written parenthesized
/// (`(x: body) arg`), so without this the check was dead (`func.tag == .parens`
/// → false) and only beta-inlining eagerized such args.
fn directlyAppliedStrictLambda(self: *Compiler, func_raw: *const Node) !bool {
    const func = unwrapParens(func_raw);
    if (func.tag == .lambda_attrs) return true;
    if (func.tag != .lambda) return false;
    const lambda = func.data.lambda;
    const param_name = self.source[lambda.param_offset .. lambda.param_offset + lambda.param_len];
    const param_id = try self.intern.intern(param_name);
    return strictness.bodyMustForceName(self.allocator, self.intern, self.source, lambda.body, param_id, self);
}

pub fn compileLambda(self: *Compiler, node: *const Node) !void {
    // Uncurry: collect the maximal chain of adjacent *value* lambdas
    // `a: b: ...: body` into ONE chunk with N params (each a frame local)
    // and `arity = N`. Nested lambdas reference outer parameters as locals,
    // and a `call_n` site supplying N args runs the body in one frame. Stop at the first
    // non-value-lambda (attrset-pattern lambda or non-lambda body), at the
    // `max_uncurry_arity` cap, or at a repeated param name (so we never
    // rely on within-frame shadow ordering of identically-named locals).
    const max_arity = types.max_uncurry_arity;
    var params: [max_arity][]const u8 = undefined;
    var param_ids: [max_arity]InternId = undefined;
    var n: u16 = 0;
    var cur: *const Node = node;
    while (n < max_arity and cur.tag == .lambda) {
        const lam = cur.data.lambda;
        const name = self.source[lam.param_offset .. lam.param_offset + lam.param_len];
        const id = try self.intern.intern(name);
        var dup = false;
        var k: u16 = 0;
        while (k < n) : (k += 1) {
            if (param_ids[k] == id) {
                dup = true;
                break;
            }
        }
        if (dup) break;
        params[n] = name;
        param_ids[n] = id;
        n += 1;
        cur = unwrapParens(lam.body);
    }
    const body = cur;

    // Only recognize self-recursion when `compileLambda` is compiling the exact
    // `.lambda` AST node pinned by `let.zig`'s `armRecursiveName` — never a
    // sibling lambda in the `let` body (`let inherit (s) verify; in x: verify x`)
    // or a lambda nested inside a compound RHS (`let f = wrap (x: f x);`).
    const self_name_id: ?InternId =
        if (self.name_hint_recursive_node == node and !self.name_hint_synthetic) self.name_hint else null;

    // Unbound lambda (no attr/let binding armed a name): synthesize one from
    // the parameter, so e.g. a module's top `pkgs: …` reads as `λpkgs`.
    if (self.registry.capture_names and n > 0) {
        var nbuf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&nbuf, "λ{s}", .{params[0]})) |txt| self.armSyntheticName(txt) else |_| {}
    }

    var child_builder = try self.acquireBuilder();
    defer self.releaseBuilder(&child_builder);

    var child = self.initChild(&child_builder);
    defer child.deinit();

    // Which parameters does the body unconditionally force? A saturated call
    // may then evaluate those argument positions eagerly instead of thunking
    // them. `strictParamsMask` folds in a self-recursion fixpoint keyed off the
    // lambda's own binding name (`self_name_id`), so a tail-recursive
    // accumulator is seen as strict in its accumulator — evaluated eagerly
    // rather than left to build a lazy `+`-thunk chain.
    // Computed before compiling `body` so an uncurried (`n > 1`) chunk's
    // `demand_prefix` knows its strict parameter slots are already in WHNF on
    // entry (every `arity > 1` call site runs `forceStrictArgs` before `ip = 0`).
    const strict_mask = try strictness.strictParamsMask(self.allocator, self.intern, self.source, body, param_ids[0..n], self_name_id, self);

    var pi: u16 = 0;
    while (pi < n) : (pi += 1) {
        _ = try scope.declareLocal(&child, params[pi], param_ids[pi]);
    }
    const n1_forces_first = n == 1 and (strict_mask & 1) != 0 and
        try demand_prefix.forcesNameFirst(self.allocator, self.intern, self.source, body, param_ids[0], self);
    if (n > 1) child.known_whnf_locals = strict_mask;
    if (self_name_id) |rec_name| {
        child.self_rec_name = rec_name;
        child.self_rec_arity = n;
        child.self_rec_strict_mask = if (n == 1) (if (n1_forces_first) 1 else 0) else strict_mask;
    }
    compileTailExpression(&child, body) catch |err| {
        try diagnostics.absorbChildDiagnostics(self, &child);
        return err;
    };
    try strictness.stampOnBuilder(&child, body);
    // Strict-param / forwarding analysis only applies to the single-param
    // (curried) shape — `finish` gates `strict_param` to `local_count == 1`
    // anyway, and an uncurried chunk's params are locals, not upvalues.
    if (n == 1) {
        child_builder.strict_param = if (child.slot_count == 1)
            (strict_mask & 1) != 0
        else
            n1_forces_first;
        // Forwarding `x: f x` forces x iff `f` does — record `f`'s upvalue
        // index so the caller can resolve it at the call site.
        if (!child_builder.strict_param) {
            child_builder.strict_via_upvalue = forwardingUpvalue(self, &child, body, params[0]);
        }
    } else {
        // Uncurried chunk: the saturated `call_n` path forces these arg
        // positions eagerly, recovering the eager-arg behavior `thunk_arg`
        // gives the single-param shape.
        child_builder.strict_params = strict_mask;
    }
    child_builder.arity = n;
    // For `--xml`, a value lambda renders as `<varpat name="…">` using its
    // (first) parameter name — matching how Nix prints a merged curried chain.
    child_builder.lambda_pattern = .{ .var_pat = param_ids[0] };
    try emit.emitRet(&child);
    try emit.emitOp(&child, .halt);

    const child_chunk = try child_builder.finish(self.persistent, child.slot_count);
    const child_id = try child.registerChunk(child_chunk);
    try emit.emitClosureWithCaptures(self, child_id, child.captures.items);
    self.last_compiled_fn = .{
        .arity = @intCast(n),
        .strict_mask = strict_mask,
        .forces_first = n1_forces_first,
    };
}

pub fn compileLambdaAttrs(self: *Compiler, node: *const Node) !void {
    const lambda = node.data.lambda_attrs;

    // Unbound pattern lambda: synthesize `λ{first,…}` from the pattern (or the
    // @-binding when present), so module toplevels read as `λ{config,…}`.
    if (self.registry.capture_names) {
        var nbuf: [128]u8 = undefined;
        const txt: ?[]const u8 = if (lambda.bind_name) |bn|
            std.fmt.bufPrint(&nbuf, "λ{s}@", .{self.source[bn.offset .. bn.offset + bn.len]}) catch null
        else if (lambda.params.len == 0)
            "λ{}"
        else blk: {
            const p0 = lambda.params[0].name;
            const first = self.source[p0.offset .. p0.offset + p0.len];
            break :blk std.fmt.bufPrint(&nbuf, "λ{{{s}{s}}}", .{ first, if (lambda.params.len > 1) ",…" else "" }) catch null;
        };
        if (txt) |t| self.armSyntheticName(t);
    }

    var child_builder = try self.acquireBuilder();
    defer self.releaseBuilder(&child_builder);

    var child = self.initChild(&child_builder);
    defer child.deinit();

    const arg_slot = try scope.declareLocal(&child, "\x00args", try self.intern.intern("\x00args"));
    if (lambda.bind_name) |bind_name| {
        const name = self.source[bind_name.offset .. bind_name.offset + bind_name.len];
        const name_id = try self.intern.intern(name);
        const slot = try scope.declareLocal(&child, name, name_id);
        try emit.emitCaptureLocal(&child, arg_slot);
        try emit.emitSetLocal(&child, slot);
    }

    const param_count = try diagnostics.requireU16At(self, lambda.params.len, diagnosticAtom(node), "too many function parameters");
    const ParamBinding = struct {
        name_id: InternId,
        slot: u16,
        has_default: bool,
    };
    const param_bindings = try self.allocator.alloc(ParamBinding, lambda.params.len);
    defer self.allocator.free(param_bindings);

    var wide_params = self.emit_wide_ids;
    var function_args: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer function_args.deinit(self.allocator);
    try function_args.ensureTotalCapacity(self.allocator, lambda.params.len);
    // Source positions of the formals, so `unsafeGetAttrPos` can report where a
    // parameter was declared. Only recorded when compiling a real file.
    var function_arg_pos: std.ArrayListUnmanaged(heap_mod.AttrPosEntry) = .empty;
    defer function_arg_pos.deinit(self.allocator);
    const record_positions = self.source_path != null;
    for (lambda.params, param_bindings) |param, *binding| {
        const name = self.source[param.name.offset .. param.name.offset + param.name.len];
        const name_id = try self.intern.intern(name);
        if (name_id > std.math.maxInt(u16)) wide_params = true;
        binding.* = .{
            .name_id = name_id,
            .slot = try scope.declareLocal(&child, name, name_id),
            .has_default = param.default != null,
        };
        function_args.appendAssumeCapacity(.{
            .name = name_id,
            .value = Value.boolVal(param.default != null),
        });
        if (record_positions) {
            const pos = try diagnostics.sourcePositionForOffset(self, param.name.offset);
            try function_arg_pos.append(self.allocator, .{
                .name = name_id,
                .pos = .{ .file = try diagnostics.sourceFileId(self), .line = pos.line, .column = pos.column },
            });
        }
    }
    try child_builder.setFunctionArgs(self.allocator, function_args.items);
    if (function_arg_pos.items.len > 0) try child_builder.setFunctionArgPositions(self.allocator, function_arg_pos.items);

    // For `--xml`, an attrset-pattern lambda renders as `<attrspat>` with the
    // formal names (from `function_args`), plus the optional `@`-binding name
    // and `...` ellipsis flag.
    child_builder.lambda_pattern = .{ .attrs_pat = .{
        .has_bind = lambda.bind_name != null,
        .bind_name = if (lambda.bind_name) |bn|
            try self.intern.intern(self.source[bn.offset .. bn.offset + bn.len])
        else
            0,
        .ellipsis = lambda.allow_extra,
    } };

    // Required formals are ALWAYS bound first by `attr_bind` before any
    // optional default is compiled, so required formals never need binding
    // cells (even when a default references them, e.g. `{ name, functor ? f name }`).
    // Optional formals (`p ? default`) are ordered topologically via
    // `binding_order`: acyclic chains (`{ functor ? ..., typeMerge ? g functor }`)
    // initialize dependencies first with zero cells, and only genuinely cyclic
    // optional defaults receive minimal feedback cells.
    var opt_indices: std.ArrayListUnmanaged(u32) = .empty;
    defer opt_indices.deinit(self.allocator);
    for (param_bindings, 0..) |binding, idx| {
        if (binding.has_default) try opt_indices.append(self.allocator, @intCast(idx));
    }

    // One sorted merge walk validates the argument set and installs every
    // required formal directly into its local slot (never a cell). Optional
    // names use the 0xffff slot sentinel so they participate in unexpected-
    // attribute validation and are bound below.
    const sorted_bindings = try self.allocator.dupe(ParamBinding, param_bindings);
    defer self.allocator.free(sorted_bindings);
    std.mem.sort(ParamBinding, sorted_bindings, {}, struct {
        fn lessThan(_: void, a: ParamBinding, b: ParamBinding) bool {
            return a.name_id < b.name_id;
        }
    }.lessThan);

    try emit.emitCaptureLocal(&child, arg_slot);
    try emit.emitOp(&child, if (wide_params) .attr_bind_w else .attr_bind);
    try child.builder.writeByte(child.allocator, if (lambda.allow_extra) 1 else 0);
    try child.builder.writeByte(child.allocator, 0); // required formals never need cells
    try child.builder.writeU16(child.allocator, param_count);
    for (sorted_bindings) |binding| {
        try emit.writeInternId(&child, binding.name_id, wide_params);
        try child.builder.writeU16(child.allocator, if (binding.has_default) std.math.maxInt(u16) else binding.slot);
    }

    if (opt_indices.items.len > 0) {
        var opt_plan = try planOptionalAttrParamOrder(self, lambda.params, opt_indices.items);
        defer opt_plan.deinit(self.allocator);
        for (opt_indices.items, opt_plan.needs_cell) |pidx, need_cell| {
            if (need_cell) try emit.emitInitCellSlot(&child, param_bindings[pidx].slot);
        }
        for (opt_plan.order) |opt_i| {
            const pidx = opt_indices.items[opt_i];
            const param = lambda.params[pidx];
            const binding = param_bindings[pidx];
            try compileAttrParam(&child, arg_slot, binding.name_id, param.default);
            if (opt_plan.needs_cell[opt_i]) {
                try emit.emitSetCellLocal(&child, binding.slot);
            } else {
                try emit.emitSetLocal(&child, binding.slot);
            }
        }
    }

    compileTailExpression(&child, lambda.body) catch |err| {
        try diagnostics.absorbChildDiagnostics(self, &child);
        return err;
    };
    try strictness.stampOnBuilder(&child, lambda.body);
    // `attr_bind` unconditionally forces the argument to WHNF before any
    // formal default or body expression runs, so `thunk_arg` call sites can
    // evaluate the argument eagerly with exact Nix evaluation/effect ordering.
    child_builder.arity = 1;
    child_builder.strict_param = true;
    try emit.emitRet(&child);
    try emit.emitOp(&child, .halt);

    const child_chunk = try child_builder.finish(self.persistent, child.slot_count);
    const child_id = try child.registerChunk(child_chunk);
    try emit.emitClosureWithCaptures(self, child_id, child.captures.items);
    self.last_compiled_fn = .{
        .arity = 1,
        .strict_mask = 1,
        .forces_first = true,
    };
}

const OptParamRefMarker = struct {
    allocator: std.mem.Allocator,
    by_name: *const std.StringHashMapUnmanaged(u32),
    from: u32,
    edges: *std.ArrayListUnmanaged(binding_order.Edge),
    err: ?anyerror = null,

    pub fn mark(self: *OptParamRefMarker, name: []const u8) void {
        const to = self.by_name.get(name) orelse return;
        self.edges.append(self.allocator, .{ .from = self.from, .to = to }) catch |err| {
            self.err = err;
        };
    }
};

/// Compute dependency-first emission order and minimal feedback cells for an
/// attrset pattern's optional formals (`p ? default`). Required formals are
/// excluded because `attr_bind` populates them before any default compiles.
fn planOptionalAttrParamOrder(
    self: *Compiler,
    params: []const Node.LambdaAttrParam,
    opt_indices: []const u32,
) !binding_order.Result {
    var by_name: std.StringHashMapUnmanaged(u32) = .empty;
    defer by_name.deinit(self.allocator);
    try by_name.ensureTotalCapacity(self.allocator, @intCast(opt_indices.len));
    for (opt_indices, 0..) |pidx, opt_i| {
        const p = params[pidx];
        const name = self.source[p.name.offset .. p.name.offset + p.name.len];
        by_name.putAssumeCapacity(name, @intCast(opt_i));
    }

    var edges: std.ArrayListUnmanaged(binding_order.Edge) = .empty;
    defer edges.deinit(self.allocator);
    var marker: OptParamRefMarker = .{
        .allocator = self.allocator,
        .by_name = &by_name,
        .from = 0,
        .edges = &edges,
    };
    for (opt_indices, 0..) |pidx, opt_i| {
        marker.from = @intCast(opt_i);
        refs_mod.walkReferencedNames(self, params[pidx].default.?, &marker);
    }
    if (marker.err) |err| return err;
    return binding_order.analyze(self.allocator, opt_indices.len, edges.items);
}

/// Does this default expression bind directly as a value (no thunk) under
/// Nix's `Expr::maybeThunk`? Only trivial scalar literals qualify — a computed
/// default (`1 + 1`, `-1`), an identifier (`bar`), a list/set/lambda, etc. all
/// thunk (printing `<CODE>` when the fallback is taken and left unforced).
fn defaultIsTrivialLiteral(self: *Compiler, default: *const Node) bool {
    const unwrapped = ast.unwrapParens(default);
    return switch (unwrapped.tag) {
        .integer, .float_val => true,
        // `true`/`false`/`null` are unshadowed base-env variables here, which
        // Nix's `ExprVar::maybeThunk` binds as the value they denote.
        .identifier => fold.globalConstant(self, unwrapped) != null,
        .string, .path => blk: {
            // Interpolated forms are `ExprConcatStrings` — not literals.
            const atom = unwrapped.data.atom;
            const span = self.source[atom.offset .. atom.offset + atom.len];
            break :blk std.mem.indexOf(u8, span, "${") == null;
        },
        else => false,
    };
}

/// Fallbacks `compileAttrParam` compiles through the ordinary (eliding)
/// thunk path rather than as a genuine thunk.
fn defaultBindsDirectly(node: *const Node) bool {
    return switch (node.tag) {
        .identifier, .lambda, .lambda_attrs => true,
        .list => node.data.list.items.len == 0,
        .attr_set => node.data.attr_set.entries.len == 0 and !node.data.attr_set.recursive,
        else => false,
    };
}

/// Emit the value bound to one attrset-pattern formal, leaving it on the stack
/// for the caller's `loc_set`/`cell_set`. A formal whose default is a trivial
/// literal binds the argument (unforced) or the literal directly via
/// `arg_or_lit` — matching Nix, which does NOT thunk a literal fallback (so
/// `({ foo ? 12 }: [ foo ]) { }` prints `[ 12 ]`, not `[ <CODE> ]`). Everything
/// else keeps the lazy per-formal thunk.
fn compileAttrParam(self: *Compiler, arg_slot: u16, name_id: InternId, default: ?*const Node) !void {
    if (default) |default_expr| {
        if (defaultIsTrivialLiteral(self, default_expr)) {
            try emit.emitGetLocal(self, arg_slot); // push args attrset
            const pushed = try access.compileImmediateContainerValue(self, ast.unwrapParens(default_expr), .{});
            std.debug.assert(pushed); // trivial literals always emit an immediate value
            try emit.emitArgOrLit(self, name_id);
            return;
        }
        // Check whether `name_id` is already present in `args` BEFORE creating
        // a default thunk: when supplied by the caller (the common case in
        // nixpkgs/NixOS), binds the stored attr value directly with zero thunk
        // allocation and zero wrapper chunk; when absent, falls through to emit
        // one lazy thunk for `default_expr` (preserving Nix's `<CODE>` print and
        // lazy error semantics). Suppress creation-time speculation on the
        // absent default thunk (matching the prior wrapper thunk) and exclude
        // prologue bytes from `scheduling_weight` so large formal lists do not
        // tip small lambdas over `speculation_min_code_bytes`.
        const before = self.builder.code.items.len;
        try emit.emitGetLocal(self, arg_slot);
        const jump_pos = try emit.emitArgOrJump(self, name_id);
        const prev_suppress = self.suppress_direct_child_speculation;
        self.suppress_direct_child_speculation = true;
        defer self.suppress_direct_child_speculation = prev_suppress;
        // Nix binds the fallback with `Expr::maybeThunk`: a variable binds
        // the value it names (so `foo ? bar` shares `bar`'s thunk), and a
        // computed fallback gets a fresh thunk even when fix could fold it
        // (`12 + 1`, `-1`), so an unforced one prints as `<CODE>` in a
        // non-strict print, as it does in Nix. Empty sets/lists and lambdas
        // keep the cheaper direct value: they are the common `args ? { }`
        // fallbacks, and Nix prints `[ ]` for an empty list too.
        if (defaultBindsDirectly(ast.unwrapParens(default_expr))) {
            try thunks.compileThunk(self, default_expr);
        } else {
            try thunks.compileListElementThunk(self, default_expr);
        }
        emit.patchJumpAt(self, jump_pos, self.builder.code.items.len);
        self.builder.prologue_code_bytes += @intCast(self.builder.code.items.len - before);
        return;
    }
    try compileAttrParamThunk(self, arg_slot, name_id, default);
}

fn compileAttrParamThunk(self: *Compiler, arg_slot: u16, name_id: InternId, default: ?*const Node) !void {
    var child_builder = try self.acquireBuilder();
    defer self.releaseBuilder(&child_builder);

    var child = self.initChild(&child_builder);
    defer child.deinit();

    _ = try scope.addCapture(&child, "\x00args", .local, arg_slot);
    try emit.emitOpU16(&child, .up_get, 0);
    if (default) |default_expr| {
        const wide = self.emit_wide_ids or name_id > std.math.maxInt(u16);
        try thunks.compileThunk(&child, default_expr);
        try emit.emitOp(&child, if (wide) .attr_get_path_or_w else .attr_get_path_or);
        try child.builder.writeByte(child.allocator, 1);
        try emit.writeInternId(&child, name_id, wide);
    } else {
        try emit.emitGetAttr(&child, name_id);
    }
    try emit.emitRet(&child);
    try emit.emitOp(&child, .halt);

    const child_chunk = try child_builder.finish(self.persistent, child.slot_count);
    const child_id = try child.registerChunk(child_chunk);
    try emit.emitThunkWithCaptures(self, child_id, child.captures.items);
}
