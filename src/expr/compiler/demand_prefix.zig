//! Ordered, conservative demand-prefix analysis for `let` lowering.
//!
//! This is deliberately separate from chunk strictness: it models evaluation
//! order through let RHSes and statically-known lambda calls so the emitter
//! can fill a proven prefix of slots eagerly without changing which effect or
//! error happens first.

const std = @import("std");
const ast = @import("syntax").ast;
const types = @import("runtime").types;
const InternTable = @import("runtime").intern.InternTable;
const compiler_mod = @import("context.zig");
const builtin_strictness = @import("builtin_strictness.zig");
const scope = @import("scope.zig");

const Compiler = compiler_mod.Compiler;
const Node = ast.Node;
const InternId = types.InternId;

/// One let binding as seen by `analyze`: its interned root name, its
/// single-leaf RHS when eager evaluation is permitted for it, and whether it
/// is eligible to join the strict prefix at all.
pub const Binding = struct {
    name_id: InternId,
    rhs: ?*const Node,
    eligible: bool,
    /// A value-lambda literal chain. Forcing one reads a pre-resolved closure
    /// shell, so a saturated call can continue demand analysis in its body.
    lambda: ?LambdaShape = null,
    /// An attrset-pattern lambda (`{ ... }: body`). Forcing the binding is
    /// effect-free, and calling it unconditionally forces its first argument
    /// to WHNF in `attr_bind` before formal validation.
    is_pattern_lambda: bool = false,
    /// A non-recursive static attrset literal (`{ a = e1; b = e2; }`). Lets
    /// `walkAttrPath` project through let-bound static attrsets (`s.a`) into
    /// the selected attribute's RHS without losing demand order.
    static_attrs: ?Node.AttrSet = null,
};

/// The uncurried parameter chain of a value-lambda literal (`a: b: body`).
pub const LambdaShape = struct {
    params: []const InternId,
    body: *const Node,
};

/// Collect a binding RHS's value-lambda chain. The chain stops at a pattern
/// lambda, a non-lambda body, or a repeated parameter name.
pub fn lambdaShape(
    allocator: std.mem.Allocator,
    intern: *InternTable,
    source: []const u8,
    expr: *const Node,
) !?LambdaShape {
    var cur = ast.unwrapParens(expr);
    if (cur.tag != .lambda) return null;
    var params: std.ArrayListUnmanaged(InternId) = .empty;
    errdefer params.deinit(allocator);
    collect: while (cur.tag == .lambda) {
        const lam = cur.data.lambda;
        const id = try intern.intern(source[lam.param_offset .. lam.param_offset + lam.param_len]);
        for (params.items) |existing| {
            if (existing == id) break :collect;
        }
        try params.append(allocator, id);
        cur = ast.unwrapParens(lam.body);
    }
    return .{ .params = try params.toOwnedSlice(allocator), .body = cur };
}

/// Append the maximal ordered sequence of eligible bindings provably forced
/// before any other observable effect while reducing `body` to WHNF.
pub fn analyze(
    allocator: std.mem.Allocator,
    intern: *InternTable,
    source: []const u8,
    body: *const Node,
    bindings: []const Binding,
    out: *std.ArrayListUnmanaged(u32),
    outer: ?*const Compiler,
) !void {
    if (bindings.len == 0) return;
    var ctx: Context = .{
        .allocator = allocator,
        .intern = intern,
        .source = source,
        .outer = outer,
        .bindings = bindings,
        .emitted = try allocator.alloc(bool, bindings.len),
        .expanding = try allocator.alloc(bool, bindings.len),
        .out = out,
    };
    defer allocator.free(ctx.emitted);
    defer allocator.free(ctx.expanding);
    defer ctx.by_name.deinit(allocator);
    defer ctx.frames.deinit(allocator);
    @memset(ctx.emitted, false);
    @memset(ctx.expanding, false);
    try ctx.by_name.ensureTotalCapacity(allocator, @intCast(bindings.len));
    for (bindings, 0..) |binding, i| {
        const gop = ctx.by_name.getOrPutAssumeCapacity(binding.name_id);
        if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
    }
    _ = try ctx.walk(body, .{ .lo = 0, .hi = 0 });
}

/// True iff reducing `body` to WHNF provably forces `name_id` BEFORE any other
/// observable effect or fallible operation. Used to set `strict_param` on
/// single-param value lambdas that allocate additional locals (e.g. `let` /
/// `with`) without reordering effects or errors.
pub fn forcesNameFirst(
    allocator: std.mem.Allocator,
    intern: *InternTable,
    source: []const u8,
    body: *const Node,
    name_id: InternId,
    outer: ?*const Compiler,
) !bool {
    const bindings = [_]Binding{.{
        .name_id = name_id,
        .rhs = null,
        .eligible = true,
    }};
    var out: std.ArrayListUnmanaged(u32) = .empty;
    defer out.deinit(allocator);
    try analyze(allocator, intern, source, body, &bindings, &out, outer);
    return out.items.len > 0;
}

const max_prefix_len = 32;
const max_call_depth = 4;
const max_frame_depth = 6;

/// One lexical frame pushed during demand-order walking:
///   - `.call`: a statically-known lambda application; `params` map to call-site
///     `args` evaluated in the caller's frame window `[caller_lo, frame_idx)`.
///   - `.let_in`: a nested `let ... in`; `params` list every root name bound by
///     the inner let (so shadowing of outer bindings/params is exact), `let_rhs`
///     holds the single-leaf RHS (or `null` for dotted/duplicate/`inherit_outer`
///     bindings), and `let_state` tracks `0=unvisited, 1=expanding, 2=clean`.
const FrameKind = enum { call, let_in };
const Frame = struct {
    kind: FrameKind,
    params: []const InternId,
    args: []const *const Node = &.{},
    let_rhs: []const ?*const Node = &.{},
    let_state: []u8 = &.{},
    caller_lo: usize,
};

/// Contiguous frame window through which an expression resolves inner scopes.
const Window = struct { lo: usize, hi: usize };

const FrameHit = union(enum) {
    call: struct { arg: *const Node, window: Window },
    let_binding: struct { frame_idx: usize, entry_idx: usize },
};

const Context = struct {
    allocator: std.mem.Allocator,
    intern: *InternTable,
    source: []const u8,
    outer: ?*const Compiler,
    bindings: []const Binding,
    emitted: []bool,
    expanding: []bool,
    out: *std.ArrayListUnmanaged(u32),
    by_name: std.AutoHashMapUnmanaged(InternId, u32) = .empty,
    frames: std.ArrayListUnmanaged(Frame) = .empty,

    const WindowShadow = struct {
        ctx: *Context,
        window: Window,

        pub fn isShadowed(self: WindowShadow, name_id: InternId) bool {
            if (self.ctx.findFrame(name_id, self.window) != null) return true;
            if (self.ctx.findBinding(name_id) != null) return true;
            return false;
        }
    };

    fn findBinding(self: *Context, name_id: InternId) ?u32 {
        return self.by_name.get(name_id);
    }

    fn findFrame(self: *Context, name_id: InternId, window: Window) ?FrameHit {
        var i = window.hi;
        while (i > window.lo) {
            i -= 1;
            const frame = self.frames.items[i];
            for (frame.params, 0..) |param, j| {
                if (param == name_id) {
                    return switch (frame.kind) {
                        .call => .{ .call = .{
                            .arg = frame.args[j],
                            .window = .{ .lo = frame.caller_lo, .hi = i },
                        } },
                        .let_in => .{ .let_binding = .{
                            .frame_idx = i,
                            .entry_idx = j,
                        } },
                    };
                }
            }
        }
        return null;
    }

    const Callee = union(enum) {
        value_lambda: struct { shape: LambdaShape, body_lo: usize },
        pattern_lambda,
    };

    /// Collect a value-lambda chain into a caller-owned stack buffer (zero heap
    /// allocation, capped at `params_buf.len`).
    fn inlineLambdaShape(
        self: *Context,
        expr: *const Node,
        params_buf: *[types.max_uncurry_arity]InternId,
    ) ?LambdaShape {
        var cur = ast.unwrapParens(expr);
        if (cur.tag != .lambda) return null;
        var count: usize = 0;
        collect: while (cur.tag == .lambda and count < params_buf.len) {
            const lam = cur.data.lambda;
            const id = self.intern.intern(self.source[lam.param_offset .. lam.param_offset + lam.param_len]) catch return null;
            for (params_buf[0..count]) |existing| {
                if (existing == id) break :collect;
            }
            params_buf[count] = id;
            count += 1;
            cur = ast.unwrapParens(lam.body);
        }
        if (count == 0) return null;
        return .{ .params = params_buf[0..count], .body = cur };
    }

    /// Resolve a statically-known value or pattern lambda through sibling
    /// bindings, nested `let` bindings, parameters bound to known callees,
    /// or a direct lambda literal. When `params_buf` is `null`, only checks
    /// that reducing `callee_in` to WHNF yields an effect-free closure (used
    /// for `builtins.map` arg 0 without walking the lambda body).
    fn resolveCallee(
        self: *Context,
        callee_in: *const Node,
        window_in: Window,
        params_buf: ?*[types.max_uncurry_arity]InternId,
    ) ?Callee {
        var callee = ast.unwrapParens(callee_in);
        var window = window_in;
        var hops: usize = 0;
        while (hops < max_call_depth) : (hops += 1) {
            switch (callee.tag) {
                .identifier => {
                    const atom = callee.data.atom;
                    const name_id = if (atom.len == 0) @as(@import("runtime").types.InternId, @intCast(atom.offset)) else self.intern.intern(self.source[atom.offset .. atom.offset + atom.len]) catch return null;
                    if (self.findFrame(name_id, window)) |hit| {
                        switch (hit) {
                            .call => |c| {
                                callee = ast.unwrapParens(c.arg);
                                window = c.window;
                                continue;
                            },
                            .let_binding => |lb| {
                                const frame = self.frames.items[lb.frame_idx];
                                if (frame.let_state[lb.entry_idx] == 1) return null;
                                const rhs = frame.let_rhs[lb.entry_idx] orelse return null;
                                callee = ast.unwrapParens(rhs);
                                window = .{ .lo = frame.caller_lo, .hi = lb.frame_idx + 1 };
                                continue;
                            },
                        }
                    }
                    const index = self.findBinding(name_id) orelse return null;
                    if (self.bindings[index].lambda) |shape| {
                        // Top-level sibling lambda closes over no inner frames.
                        return .{ .value_lambda = .{ .shape = shape, .body_lo = std.math.maxInt(usize) } };
                    }
                    if (self.bindings[index].is_pattern_lambda) return .pattern_lambda;
                    return null;
                },
                .lambda => {
                    const buf = params_buf orelse return .pattern_lambda;
                    // Only walk a lambda body when its enclosing frame window is
                    // either empty or sits directly below the new call frame —
                    // never skip intermediate shadowing frames.
                    const body_lo: usize = if (window.hi == self.frames.items.len)
                        window.lo
                    else if (window.lo == window.hi)
                        std.math.maxInt(usize)
                    else
                        return null;
                    const shape = self.inlineLambdaShape(callee, buf) orelse return null;
                    return .{ .value_lambda = .{ .shape = shape, .body_lo = body_lo } };
                },
                .lambda_attrs => return .pattern_lambda,
                else => return null,
            }
        }
        return null;
    }

    fn isUnshadowedNull(self: *Context, node_raw: *const Node, window: Window) bool {
        const node = ast.unwrapParens(node_raw);
        if (node.tag != .identifier) return false;
        const atom = node.data.atom;
        if (atom.len == 0) return false;
        const text = self.source[atom.offset .. atom.offset + atom.len];
        if (!std.mem.eql(u8, text, "null")) return false;
        const name_id = self.intern.intern(text) catch return false;
        if (self.findFrame(name_id, window) != null) return false;
        if (self.findBinding(name_id) != null) return false;
        return self.isBaseConstant(text, name_id);
    }

    fn isKnownWhnfOuterLocal(self: *const Context, name_id: InternId) bool {
        const outer = self.outer orelse return false;
        if (outer.known_whnf_locals == 0) return false;
        const slot = scope.resolveLocalId(outer, name_id) orelse return false;
        return slot < 8 and (outer.known_whnf_locals & (@as(u8, 1) << @as(u3, @intCast(slot)))) != 0;
    }

    fn isBaseConstant(self: *Context, text: []const u8, name_id: InternId) bool {
        if (!std.mem.eql(u8, text, "true") and !std.mem.eql(u8, text, "false") and !std.mem.eql(u8, text, "null"))
            return false;
        if (self.outer) |c| {
            if (c.scoped_base) return false;
        }
        return !builtin_strictness.isBoundInCompilerChain(self.outer, name_id);
    }

    fn isStaticEffectFreeAttrSet(self: *Context, set: Node.AttrSet) bool {
        if (set.recursive) return false;
        for (set.entries) |entry| {
            if (entry.dynamic_name != null) return false;
            for (entry.path) |seg| {
                if (seg.len == 0) continue;
                const text = self.source[seg.offset .. seg.offset + seg.len];
                if (std.mem.indexOf(u8, text, "${") != null) return false;
            }
        }
        return true;
    }

    fn isSimpleStaticAttrSet(self: *Context, set: Node.AttrSet) !bool {
        if (set.recursive) return false;
        var seen: std.AutoHashMapUnmanaged(InternId, void) = .empty;
        defer seen.deinit(self.allocator);
        for (set.entries) |entry| {
            if (entry.dynamic_name != null or entry.path.len != 1) return false;
            const name = builtin_strictness.decodeSimpleStaticSegment(self.source, entry.path[0]) orelse return false;
            const id = try self.intern.intern(name);
            if ((try seen.getOrPut(self.allocator, id)).found_existing) return false;
        }
        return true;
    }

    fn isPureStaticAttrSetExpr(self: *Context, node_raw: *const Node) anyerror!bool {
        const node = ast.unwrapParens(node_raw);
        return switch (node.tag) {
            .attr_set => self.isSimpleStaticAttrSet(node.data.attr_set),
            .binary_op => node.data.binary.op == .update and
                try self.isPureStaticAttrSetExpr(node.data.binary.left) and
                try self.isPureStaticAttrSetExpr(node.data.binary.right),
            else => false,
        };
    }

    fn lookupSimpleStaticAttr(self: *Context, set: Node.AttrSet, wanted_id: InternId) !?*const Node {
        if (!try self.isSimpleStaticAttrSet(set)) return null;
        for (set.entries) |entry| {
            const name = builtin_strictness.decodeSimpleStaticSegment(self.source, entry.path[0]) orelse return null;
            if (try self.intern.intern(name) == wanted_id) return entry.expr;
        }
        return null;
    }

    fn walkAttrPath(self: *Context, root_raw: *const Node, segments: []const Node.Atom, window: Window) anyerror!bool {
        if (segments.len == 0) return false;
        const wanted_name = builtin_strictness.decodeSimpleStaticSegment(self.source, segments[0]) orelse {
            _ = try self.walk(root_raw, window);
            return false;
        };
        const wanted_id = try self.intern.intern(wanted_name);
        const root = ast.unwrapParens(root_raw);
        switch (root.tag) {
            .attr_set => {
                if (try self.lookupSimpleStaticAttr(root.data.attr_set, wanted_id)) |selected| {
                    if (segments.len == 1) return self.walk(selected, window);
                    return self.walkAttrPath(selected, segments[1..], window);
                }
                return false;
            },
            .identifier => {
                const atom = root.data.atom;
                const name_id = if (atom.len == 0)
                    @as(InternId, @intCast(atom.offset))
                else
                    try self.intern.intern(self.source[atom.offset .. atom.offset + atom.len]);
                if (self.findFrame(name_id, window)) |hit| {
                    switch (hit) {
                        .call => |c| return self.walkAttrPath(c.arg, segments, c.window),
                        .let_binding => |lb| {
                            const frame = self.frames.items[lb.frame_idx];
                            if (frame.let_state[lb.entry_idx] == 1) return false;
                            if (frame.let_rhs[lb.entry_idx]) |rhs| {
                                const prev = frame.let_state[lb.entry_idx];
                                frame.let_state[lb.entry_idx] = 1;
                                defer frame.let_state[lb.entry_idx] = prev;
                                const let_win: Window = .{ .lo = frame.caller_lo, .hi = lb.frame_idx + 1 };
                                return self.walkAttrPath(rhs, segments, let_win);
                            }
                            return false;
                        },
                    }
                }
                if (self.findBinding(name_id)) |index| {
                    if (self.bindings[index].static_attrs) |set| {
                        if (self.expanding[index]) return false;
                        if (try self.lookupSimpleStaticAttr(set, wanted_id)) |selected| {
                            self.expanding[index] = true;
                            defer self.expanding[index] = false;
                            if (segments.len == 1) return self.walk(selected, .{ .lo = 0, .hi = 0 });
                            return self.walkAttrPath(selected, segments[1..], .{ .lo = 0, .hi = 0 });
                        }
                        return false;
                    }
                }
                _ = try self.walk(root_raw, window);
                return false;
            },
            .binary_op => {
                const bin = root.data.binary;
                if (bin.op == .update) {
                    const right = ast.unwrapParens(bin.right);
                    if (right.tag == .attr_set and try self.isSimpleStaticAttrSet(right.data.attr_set)) {
                        if (try self.lookupSimpleStaticAttr(right.data.attr_set, wanted_id)) |selected| {
                            // `(left // { k = v; }).k`: only continue into `v` if `left` is
                            // provably a static attrset; otherwise `left`'s attrs type-check
                            // could fail before `v` runs.
                            if (try self.isPureStaticAttrSetExpr(bin.left)) {
                                if (segments.len == 1) return self.walk(selected, window);
                                return self.walkAttrPath(selected, segments[1..], window);
                            }
                            _ = try self.walk(bin.left, window);
                            return false;
                        }
                        return self.walkAttrPath(bin.left, segments, window);
                    }
                }
                _ = try self.walk(root_raw, window);
                return false;
            },
            else => {
                _ = try self.walk(root_raw, window);
                return false;
            },
        }
    }

    /// Walk in demand order. True means reducing `node` to WHNF performs no
    /// work beyond the emitted prefix and effect-free operations, so its
    /// caller may continue demanding the next expression.
    fn walk(self: *Context, node: *const Node, window: Window) anyerror!bool {
        switch (node.tag) {
            .integer, .float_val, .uri, .lambda, .lambda_attrs, .list => return true,
            .attr_set => return self.isStaticEffectFreeAttrSet(node.data.attr_set),
            .string, .path => {
                const atom = node.data.atom;
                return std.mem.indexOf(u8, self.source[atom.offset .. atom.offset + atom.len], "${") == null;
            },
            .identifier => {
                const atom = node.data.atom;
                // Synthetic (full-laziness) atoms carry an interned id, len 0.
                const text: ?[]const u8 = if (atom.len == 0) null else self.source[atom.offset .. atom.offset + atom.len];
                const name_id = if (atom.len == 0) @as(InternId, @intCast(atom.offset)) else blk: {
                    if (std.mem.eql(u8, text.?, "__curPos")) return true;
                    break :blk try self.intern.intern(text.?);
                };
                if (self.findFrame(name_id, window)) |hit| {
                    switch (hit) {
                        .call => |c| return self.walk(c.arg, c.window),
                        .let_binding => |lb| {
                            const frame = self.frames.items[lb.frame_idx];
                            const state = &frame.let_state[lb.entry_idx];
                            if (state.* == 2) return true;
                            if (state.* == 1) return false;
                            const rhs = frame.let_rhs[lb.entry_idx] orelse return false;
                            state.* = 1;
                            const let_win: Window = .{ .lo = frame.caller_lo, .hi = lb.frame_idx + 1 };
                            const clean = self.walk(rhs, let_win) catch |err| {
                                state.* = 0;
                                return err;
                            };
                            state.* = if (clean) 2 else 0;
                            return clean;
                        },
                    }
                }
                const index = self.findBinding(name_id) orelse {
                    if (self.isKnownWhnfOuterLocal(name_id)) return true;
                    if (text) |t| return self.isBaseConstant(t, name_id);
                    return false;
                };
                if (self.emitted[index]) return true;
                if (self.expanding[index]) return false;
                const binding = self.bindings[index];
                if (binding.lambda != null or binding.is_pattern_lambda) return true;
                if (!binding.eligible) return false;
                if (self.out.items.len >= max_prefix_len) return false;
                if (binding.rhs) |rhs| {
                    self.expanding[index] = true;
                    defer self.expanding[index] = false;
                    _ = try self.walk(rhs, .{ .lo = 0, .hi = 0 });
                    if (self.out.items.len >= max_prefix_len) return false;
                    self.emitted[index] = true;
                    try self.out.append(self.allocator, index);
                    return true;
                }
                // Abstract target (`forcesNameFirst` parameter query): forcing
                // an unknown argument may itself throw or trace, so record the
                // hit and stop continuing past it.
                self.emitted[index] = true;
                try self.out.append(self.allocator, index);
                return false;
            },
            .parens => return self.walk(node.data.parens, window),
            .unary_op => {
                _ = try self.walk(node.data.unary.expr, window);
                return false;
            },
            .binary_op => {
                const binary = node.data.binary;
                switch (binary.op) {
                    .eq, .neq => {
                        // Comparing any WHNF value against `null` is infallible
                        // (no deep equality or TypeError), so clean operands
                        // allow demand to continue past `x == null` / `x != null`.
                        if (self.isUnshadowedNull(binary.right, window)) {
                            return self.walk(binary.left, window);
                        }
                        if (self.isUnshadowedNull(binary.left, window)) {
                            return self.walk(binary.right, window);
                        }
                        if (try self.walk(binary.left, window)) _ = try self.walk(binary.right, window);
                        return false;
                    },
                    .add, .sub, .mul, .div, .lt, .lte, .gt, .gte, .update, .concat => {
                        if (try self.walk(binary.left, window)) _ = try self.walk(binary.right, window);
                        return false;
                    },
                    .and_, .or_, .impl => {
                        _ = try self.walk(binary.left, window);
                        return false;
                    },
                }
            },
            .apply => {
                var args_rev: [types.max_uncurry_arity]*const Node = undefined;
                var arg_count: usize = 0;
                var head: *const Node = node;
                while (head.tag == .apply and arg_count < args_rev.len) {
                    args_rev[arg_count] = head.data.apply.arg;
                    arg_count += 1;
                    head = ast.unwrapParens(head.data.apply.func);
                }
                if (head.tag != .apply) {
                    if (self.frames.items.len < max_frame_depth) {
                        var inline_params_buf: [types.max_uncurry_arity]InternId = undefined;
                        if (self.resolveCallee(head, window, &inline_params_buf)) |callee| {
                            switch (callee) {
                                .value_lambda => |vl| {
                                    const shape = vl.shape;
                                    if (arg_count >= shape.params.len and shape.params.len > 0) {
                                        var args_buf: [types.max_uncurry_arity]*const Node = undefined;
                                        for (shape.params, 0..) |_, i| {
                                            args_buf[i] = args_rev[arg_count - 1 - i];
                                        }
                                        const frame_index = self.frames.items.len;
                                        try self.frames.append(self.allocator, .{
                                            .kind = .call,
                                            .params = shape.params,
                                            .args = args_buf[0..shape.params.len],
                                            .caller_lo = window.lo,
                                        });
                                        defer _ = self.frames.pop();
                                        const body_lo = if (vl.body_lo == std.math.maxInt(usize)) frame_index else vl.body_lo;
                                        const body_window: Window = .{ .lo = body_lo, .hi = frame_index + 1 };
                                        const clean = try self.walk(shape.body, body_window);
                                        return clean and arg_count == shape.params.len;
                                    }
                                },
                                .pattern_lambda => {
                                    if (arg_count >= 1) {
                                        // `attr_bind` unconditionally forces the argument to WHNF
                                        // before validating formal keys.
                                        _ = try self.walk(args_rev[arg_count - 1], window);
                                        return false;
                                    }
                                },
                            }
                        }
                    }

                    // Statically known saturated strict builtin: walk its
                    // ordered-strict arguments in exact VM force order.
                    const shadow: WindowShadow = .{ .ctx = self, .window = window };
                    if (try builtin_strictness.resolveStaticHead(self.source, self.intern, head, self.outer, shadow)) |resolved| {
                        const bs = resolved.strictness;
                        if (arg_count >= bs.arity) {
                            var args_buf: [3]*const Node = undefined;
                            for (0..bs.arity) |i| {
                                args_buf[i] = args_rev[arg_count - 1 - i];
                            }
                            var ordered_buf: [3]u8 = undefined;
                            var ordered = builtin_strictness.effectiveOrderedStrict(resolved.id, bs, args_buf[0..bs.arity], self.source, &ordered_buf);
                            // Also recognize sibling/param lambdas as arg 0 of `map`
                            // and friends: guaranteed callable and effect-free, so the
                            // list is forced too.
                            if (builtin_strictness.orderedStrictWithCallableFn(resolved.id)) |refined| {
                                if (ordered.len < refined.len and self.resolveCallee(args_buf[0], window, null) != null) {
                                    @memcpy(ordered_buf[0..refined.len], refined);
                                    ordered = ordered_buf[0..refined.len];
                                }
                            }
                            var all_clean = true;
                            for (ordered) |idx| {
                                if (!try self.walk(args_buf[idx], window)) {
                                    all_clean = false;
                                    break;
                                }
                            }
                            return all_clean and arg_count == bs.arity and bs.infallible_after_strict;
                        }
                    }
                }
                _ = try self.walk(node.data.apply.func, window);
                return false;
            },
            .if_else => {
                _ = try self.walk(node.data.if_else.cond, window);
                return false;
            },
            .assert => {
                _ = try self.walk(node.data.assert.cond, window);
                return false;
            },
            .with_expr => return self.walk(node.data.with_expr.body, window),
            .attr_path => return self.walkAttrPath(node.data.attr_path.root, node.data.attr_path.segments, window),
            .attr_dynamic => {
                if (try self.walk(node.data.attr_dynamic.root, window))
                    _ = try self.walk(node.data.attr_dynamic.name, window);
                return false;
            },
            .has_attr => {
                const ha = node.data.has_attr;
                // Single-segment static `x ? a` only forces `x` to WHNF and
                // checks membership without TypeError; multi-segment `x ? a.b`
                // may force intermediate attr thunks.
                if (ha.segments.len == 1 and builtin_strictness.decodeSimpleStaticSegment(self.source, ha.segments[0]) != null) {
                    return self.walk(ha.root, window);
                }
                _ = try self.walk(ha.root, window);
                return false;
            },
            .has_attr_mixed => {
                _ = try self.walk(node.data.has_attr_mixed.root, window);
                return false;
            },
            .attr_or => {
                var base = node.data.attr_or.attr_path;
                chase: while (true) {
                    base = switch (base.tag) {
                        .attr_path => base.data.attr_path.root,
                        .attr_dynamic => base.data.attr_dynamic.root,
                        .has_attr => base.data.has_attr.root,
                        .has_attr_mixed => base.data.has_attr_mixed.root,
                        .parens => base.data.parens,
                        else => break :chase,
                    };
                }
                _ = try self.walk(base, window);
                return false;
            },
            .let_in => {
                if (self.frames.items.len >= max_frame_depth) return false;
                const li = node.data.let_in;
                if (li.bindings.len == 0) return self.walk(li.body, window);

                var params: std.ArrayListUnmanaged(InternId) = .empty;
                defer params.deinit(self.allocator);
                var rhs_list: std.ArrayListUnmanaged(?*const Node) = .empty;
                defer rhs_list.deinit(self.allocator);
                var seen: std.AutoHashMapUnmanaged(InternId, usize) = .empty;
                defer seen.deinit(self.allocator);
                try params.ensureTotalCapacity(self.allocator, li.bindings.len);
                try rhs_list.ensureTotalCapacity(self.allocator, li.bindings.len);
                try seen.ensureTotalCapacity(self.allocator, @intCast(li.bindings.len));

                for (li.bindings) |b| {
                    if (b.path.len == 0) return false;
                    const root_atom = b.path[0];
                    const name_id: InternId = if (root_atom.len == 0)
                        @intCast(root_atom.offset)
                    else blk: {
                        const seg_name = builtin_strictness.decodeSimpleStaticSegment(self.source, root_atom) orelse return false;
                        break :blk try self.intern.intern(seg_name);
                    };
                    const gop = seen.getOrPutAssumeCapacity(name_id);
                    if (gop.found_existing) {
                        // Duplicate or merged dotted root: keep name in frame
                        // for shadowing, but refuse RHS expansion.
                        rhs_list.items[gop.value_ptr.*] = null;
                    } else {
                        const idx = params.items.len;
                        gop.value_ptr.* = idx;
                        params.appendAssumeCapacity(name_id);
                        const rhs: ?*const Node = if (b.path.len == 1 and !b.inherit_outer) b.expr else null;
                        rhs_list.appendAssumeCapacity(rhs);
                    }
                }

                const state = try self.allocator.alloc(u8, params.items.len);
                defer self.allocator.free(state);
                @memset(state, 0);

                const frame_index = self.frames.items.len;
                try self.frames.append(self.allocator, .{
                    .kind = .let_in,
                    .params = params.items,
                    .let_rhs = rhs_list.items,
                    .let_state = state,
                    .caller_lo = window.lo,
                });
                defer _ = self.frames.pop();
                return self.walk(li.body, .{ .lo = window.lo, .hi = frame_index + 1 });
            },
            .search_path, .elided => return false,
        }
    }
};
