//! Static recognition and exact strictness metadata for Nix builtins.
//!
//! Used by `strictness.zig` (chunk strictness & per-param strictness masks),
//! `demand_prefix.zig` (effect-order-preserving `let` eagerization), and
//! `lambda.zig` (direct eager argument lowering on saturated builtin calls).
//!
//! Every entry here is verified against its VM handler in `src/expr/vm/builtins/`:
//!   - `ordered_strict` lists argument positions forced unconditionally IN THAT
//!     EXACT ORDER before any fallible type-check or observable effect that could
//!     short-circuit a later argument.
//!   - `may_strict_mask` lists additional arguments forced on the normal path
//!     after a check or effect on an earlier argument (safe for may-force
//!     strictness only — never for `shallow_must`, `demand_prefix`, or eager
//!     argument lowering).
//!   - `deep_mask` lists arguments recursively deep-forced during WHNF reduction.
//!   - `infallible_after_strict` holds iff forcing the `ordered_strict` arguments
//!     is the only potentially-failing / effectful work the builtin performs.
//!
//! Error/effect-catching and debugger builtins (`tryEval`, `addErrorContext`,
//! `traceVerbose`, `break_`) are deliberately omitted (treated as opaque).

const std = @import("std");
const ast = @import("syntax").ast;
const runtime = @import("runtime");
const builtins = runtime.builtins;
const BuiltinId = builtins.BuiltinId;
const InternId = runtime.types.InternId;
const InternTable = runtime.intern.InternTable;
const compiler_mod = @import("context.zig");
const scope = @import("scope.zig");

const Compiler = compiler_mod.Compiler;
const Node = ast.Node;

pub const BuiltinStrictness = struct {
    arity: u8,
    /// Ordered argument indices forced unconditionally before any check/effect
    /// that could prevent forcing a later index. Always strictly ascending so
    /// left-to-right call-site evaluation preserves exact demand order.
    ordered_strict: [3]u8 = .{ 0, 0, 0 },
    ordered_len: u8 = 0,
    /// Additional arguments forced only after a fallible check or effect on an
    /// earlier argument (may-force only).
    may_strict_mask: u8 = 0,
    /// Arguments deep-forced during WHNF evaluation (`deepSeq`, `toJSON`, `toXML`).
    deep_mask: u8 = 0,
    /// True iff no error or observable effect can occur after forcing the
    /// `ordered_strict` arguments (e.g. `is*`, `typeOf`, `seq`).
    infallible_after_strict: bool = false,

    pub fn orderedSlice(self: *const BuiltinStrictness) []const u8 {
        return self.ordered_strict[0..self.ordered_len];
    }
};

pub const ResolvedBuiltin = struct {
    id: BuiltinId,
    from_builtins_attr: bool,
    strictness: BuiltinStrictness,
};

pub const NoInnerShadow = struct {
    pub fn isShadowed(_: NoInnerShadow, _: InternId) bool {
        return false;
    }
};

/// Exact strictness contract for builtins with verified VM forcing order.
/// Returns null for opaque builtins (`tryEval`, `addErrorContext`,
/// `traceVerbose`, `break_`, `derivation*`, fetchers, internal continuations).
pub fn info(id: BuiltinId) ?BuiltinStrictness {
    return switch (id) {
        // ---- 1-arg infallible type predicates (force arg0, never fail) ----
        .isAttrs,
        .isList,
        .isString,
        .isInt,
        .isBool,
        .isNull,
        .isFloat,
        .isFunction,
        .isPath,
        .typeOf,
        => .{
            .arity = 1,
            .ordered_strict = .{ 0, 0, 0 },
            .ordered_len = 1,
            .infallible_after_strict = true,
        },

        // ---- 1-arg deep-forcing serializers ----
        .toJSON,
        .toXML,
        => .{
            .arity = 1,
            .ordered_strict = .{ 0, 0, 0 },
            .ordered_len = 1,
            .deep_mask = 0b01,
        },

        // ---- 1-arg shallow-strict builtins (force arg0 first) ----
        .length,
        .head,
        .tail,
        .attrNames,
        .attrValues,
        .concatLists,
        .listToAttrs,
        .stringLength,
        .toString,
        .fromJSON,
        .fromTOML,
        .functionArgs,
        .genericClosure,
        .floor,
        .ceil,
        .baseNameOf,
        .dirOf,
        .splitVersion,
        .parseDrvName,
        .pathExists,
        .readFile,
        .readDir,
        .readFileType,
        .import,
        .unsafeDiscardStringContext,
        .unsafeDiscardOutputDependency,
        .addDrvOutputDependencies,
        .getContext,
        .hasContext,
        .placeholder,
        .storePath,
        .path,
        .throw,
        .abort,
        => .{
            .arity = 1,
            .ordered_strict = .{ 0, 0, 0 },
            .ordered_len = 1,
        },

        // ---- 2-arg infallible sequencer ----
        .seq => .{
            .arity = 2,
            .ordered_strict = .{ 0, 1, 0 },
            .ordered_len = 2,
            .infallible_after_strict = true,
        },

        // ---- 2-arg deep sequencer (deep-forces arg0 before arg1) ----
        .deepSeq => .{
            .arity = 2,
            .ordered_strict = .{ 0, 0, 0 },
            .ordered_len = 1,
            .may_strict_mask = 0b10,
            .deep_mask = 0b01,
        },

        // ---- 2-arg strictly-ordered builtins (force arg0 then arg1, no check between) ----
        .hasAttr,
        .getAttr,
        .elemAt,
        .removeAttrs,
        .intersectAttrs,
        .zipAttrsWith,
        .concatStringsSep,
        .add,
        .sub,
        .mul,
        .div,
        .lessThan,
        .bitAnd,
        .bitOr,
        .bitXor,
        .compareVersions,
        .match,
        .split,
        => .{
            .arity = 2,
            .ordered_strict = .{ 0, 1, 0 },
            .ordered_len = 2,
        },

        // ---- 2-arg second-arg-only strict builtins ----
        // `mapAttrs` never forces `fn` up front; `elem` skips `needle` on `[]`.
        // `map`, `filter` and `sort` force the list first and return an empty
        // one without forcing the function; `genList` forces its count and
        // type-checks it before forcing the function.
        .map,
        .filter,
        .sort,
        .genList,
        => .{
            .arity = 2,
            .ordered_strict = .{ 1, 0, 0 },
            .ordered_len = 1,
            .may_strict_mask = 0b01,
        },
        .mapAttrs => .{
            .arity = 2,
            .ordered_strict = .{ 1, 0, 0 },
            .ordered_len = 1,
        },
        .elem => .{
            .arity = 2,
            .ordered_strict = .{ 1, 0, 0 },
            .ordered_len = 1,
            .may_strict_mask = 0b01,
        },

        // ---- 2-arg builtins that check arg0 is a string without context
        // (Nix's `forceStringNoCtx`) before forcing arg1 ----
        .catAttrs,
        .unsafeGetAttrPos,
        .hashString,
        => .{
            .arity = 2,
            .ordered_strict = .{ 0, 0, 0 },
            .ordered_len = 1,
            .may_strict_mask = 0b10,
        },

        // ---- 2-arg arg0-checked / arg0-before-effect builtins ----
        // `all`/`any`/`concatMap`/`partition`/`groupBy` check that `fn` is
        // callable (Nix's `forceFunction`) before forcing `list`; `trace`/`warn`
        // emit their effect before forcing `val`; the rest type-check arg0 first.
        .all,
        .any,
        .concatMap,
        .partition,
        .groupBy,
        .findFile,
        .scopedImport,
        .appendContext,
        .hashFile,
        .trace,
        .warn,
        => .{
            .arity = 2,
            .ordered_strict = .{ 0, 0, 0 },
            .ordered_len = 1,
            .may_strict_mask = 0b10,
        },

        // ---- 3-arg builtins ----
        // `foldl'` forces `op` (0) and checks it is callable, then forces
        // `list` (2); the seed `nul` (1) is forced only for an empty list.
        .foldlStrict => .{
            .arity = 3,
            .ordered_strict = .{ 0, 0, 0 },
            .ordered_len = 1,
            .may_strict_mask = 0b100,
        },
        // `substring` forces start (0) and len (1), validates non-negative ints, then forces string (2).
        .substring => .{
            .arity = 3,
            .ordered_strict = .{ 0, 1, 0 },
            .ordered_len = 2,
            .may_strict_mask = 0b100,
        },
        // `replaceStrings` forces `from` (0) and its elements before `to` (1) and `str` (2).
        .replaceStrings => .{
            .arity = 3,
            .ordered_strict = .{ 0, 0, 0 },
            .ordered_len = 1,
            .may_strict_mask = 0b110,
        },

        else => null,
    };
}

/// Ordered strict arguments of a higher-order list builtin whose function
/// (arg 0) is known to be a callable that is effect-free to evaluate (a
/// lambda literal, or a sibling/param lambda): its `forceFunction` check
/// cannot fail, so the list (or count) is unconditionally forced, and
/// evaluating the function early is unobservable even where Nix never forces
/// it (`map f [ ]`). Null for builtins without such a function argument.
pub fn orderedStrictWithCallableFn(id: BuiltinId) ?[]const u8 {
    return switch (id) {
        .map, .filter, .sort, .genList, .all, .any, .concatMap, .partition, .groupBy => &.{ 0, 1 },
        .foldlStrict => &.{ 0, 2 },
        else => null,
    };
}

/// Refine `ordered_strict` for call sites whose leading argument shape rules
/// out the intermediate check:
///   - `map (x: …) xs` (and the other `orderedStrictWithCallableFn`
///     builtins): a lambda literal is guaranteed callable and effect-free,
///     so `xs` is also unconditionally forced.
///   - `substring <non-neg-int> <int> s`: valid literal bounds guarantee `s`
///     (arg 2) is unconditionally forced.
///   - `catAttrs "name" xs` (and `unsafeGetAttrPos`, `hashString`): a plain
///     string literal passes the no-context string check, so arg 1 is also
///     unconditionally forced.
pub fn effectiveOrderedStrict(
    id: BuiltinId,
    strict: BuiltinStrictness,
    args: []const *const Node,
    source: []const u8,
    buf: *[3]u8,
) []const u8 {
    if (orderedStrictWithCallableFn(id)) |refined| {
        if (args.len >= strict.arity) {
            const fn_tag = ast.unwrapParens(args[0]).tag;
            if (fn_tag == .lambda or fn_tag == .lambda_attrs) {
                @memcpy(buf[0..refined.len], refined);
                return buf[0..refined.len];
            }
        }
    }
    if ((id == .catAttrs or id == .unsafeGetAttrPos or id == .hashString) and args.len >= 2) {
        if (isPlainStringLiteral(args[0], source)) {
            buf[0] = 0;
            buf[1] = 1;
            return buf[0..2];
        }
    }
    if (id == .substring and args.len >= 3) {
        if (isNonNegativeIntLiteral(args[0], source) and isIntLiteral(args[1], source)) {
            buf[0] = 0;
            buf[1] = 1;
            buf[2] = 2;
            return buf[0..3];
        }
    }
    const base = strict.orderedSlice();
    @memcpy(buf[0..base.len], base);
    return buf[0..base.len];
}

/// True for builtins whose call head should keep its `builtins.<name>` lookup
/// lowering rather than folding to a direct `Value.builtin` constant (keeps
/// diagnostic/test shapes for effectful error/trace builtins).
pub fn keepExplicitBuiltinsHead(id: BuiltinId) bool {
    return switch (id) {
        .throw, .abort, .trace, .warn => true,
        else => false,
    };
}

/// True iff `id` is guaranteed to return a WHNF (non-thunk) value on normal
/// return. `foldl'` on an empty list returns its lazy seed unforced, and
/// `import`/`scopedImport` may evaluate arbitrary expressions; every other
/// builtin in `info` returns a WHNF value.
pub fn returnsWhnf(id: BuiltinId) bool {
    return switch (id) {
        .foldlStrict, .import, .scopedImport => false,
        else => info(id) != null,
    };
}

/// True iff `name_id` is lexically bound in `outer` or any of its ancestor
/// compilers (respecting `skip_local_slot`, matching `literals.compileIdent`).
pub fn isBoundInCompilerChain(outer: ?*const Compiler, name_id: InternId) bool {
    var cur = outer;
    while (cur) |c| : (cur = c.parent) {
        if (scope.resolveLocalId(c, name_id) != null) return true;
    }
    return false;
}

/// Resolve a call head to a static `BuiltinId` if and only if it is provably
/// unshadowed (no `scopedImport` base replacement, not lexically bound in
/// `outer` or `shadow_ctx`). Note that `with` never shadows `builtins` or
/// ambient builtins in Nix.
pub fn resolveStaticHead(
    source: []const u8,
    intern: *InternTable,
    head_raw: *const Node,
    outer: ?*const Compiler,
    shadow_ctx: anytype,
) !?ResolvedBuiltin {
    if (outer) |c| {
        if (c.scoped_base) return null;
    }
    const head = ast.unwrapParens(head_raw);
    switch (head.tag) {
        .attr_path => {
            const ap = head.data.attr_path;
            if (ap.segments.len != 1) return null;
            const root = ast.unwrapParens(ap.root);
            if (root.tag != .identifier) return null;
            const atom = root.data.atom;
            if (atom.len == 0) return null;
            const root_name = source[atom.offset .. atom.offset + atom.len];
            if (!std.mem.eql(u8, root_name, "builtins")) return null;

            const builtins_id = try intern.intern("builtins");
            if (shadow_ctx.isShadowed(builtins_id)) return null;
            if (isBoundInCompilerChain(outer, builtins_id)) return null;

            const name = decodeSimpleStaticSegment(source, ap.segments[0]) orelse return null;
            const id = builtins.idForName(name) orelse return null;
            const strict = info(id) orelse return null;
            return .{ .id = id, .from_builtins_attr = true, .strictness = strict };
        },
        .identifier => {
            const atom = head.data.atom;
            if (atom.len == 0) return null;
            const name = source[atom.offset .. atom.offset + atom.len];
            const id = builtins.ambientIdForName(name) orelse return null;
            const strict = info(id) orelse return null;
            const name_id = try intern.intern(name);
            if (shadow_ctx.isShadowed(name_id)) return null;
            if (isBoundInCompilerChain(outer, name_id)) return null;
            return .{ .id = id, .from_builtins_attr = false, .strictness = strict };
        },
        else => return null,
    }
}

/// Resolve `builtins.<name>` (any public `BuiltinId`, even opaque ones) when
/// unshadowed — used by `let_float` to inline `inherit (builtins) <name>;`
/// aliases without creating a hidden source thunk + `thunk_attr` pair.
pub fn resolveBuiltinsAttrId(source: []const u8, node_raw: *const Node) ?BuiltinId {
    const node = ast.unwrapParens(node_raw);
    if (node.tag != .attr_path or node.data.attr_path.segments.len != 1) return null;
    const root = ast.unwrapParens(node.data.attr_path.root);
    if (root.tag != .identifier or root.data.atom.len == 0) return null;
    const root_name = source[root.data.atom.offset .. root.data.atom.offset + root.data.atom.len];
    if (!std.mem.eql(u8, root_name, "builtins")) return null;
    const name = decodeSimpleStaticSegment(source, node.data.attr_path.segments[0]) orelse return null;
    return builtins.idForName(name);
}

/// True iff compiling `node` with `compileNode` is guaranteed to leave a WHNF
/// (non-thunk) value on the stack. Guards multi-argument eager builtin calls
/// against reordering a lazy returned thunk (e.g. `foldl' op (throw "x") []`)
/// behind a subsequent eager argument.
pub fn exprProducesWhnf(
    source: []const u8,
    intern: *InternTable,
    node_raw: *const Node,
    outer: ?*const Compiler,
) bool {
    const node = ast.unwrapParens(node_raw);
    return switch (node.tag) {
        .integer,
        .float_val,
        .string,
        .path,
        .uri,
        .identifier,
        .binary_op,
        .unary_op,
        .attr_set,
        .list,
        .lambda,
        .lambda_attrs,
        .attr_path,
        .attr_dynamic,
        .attr_or,
        .has_attr,
        .has_attr_mixed,
        => true,
        .if_else => exprProducesWhnf(source, intern, node.data.if_else.then_branch, outer) and
            exprProducesWhnf(source, intern, node.data.if_else.else_branch, outer),
        .assert => exprProducesWhnf(source, intern, node.data.assert.body, outer),
        .with_expr => exprProducesWhnf(source, intern, node.data.with_expr.body, outer),
        .apply => blk: {
            var k: usize = 0;
            var head = node;
            while (head.tag == .apply and k < 8) {
                k += 1;
                head = ast.unwrapParens(head.data.apply.func);
            }
            if (head.tag == .apply) break :blk false;
            const resolved = (resolveStaticHead(source, intern, head, outer, NoInnerShadow{}) catch null) orelse break :blk false;
            break :blk k == resolved.strictness.arity and returnsWhnf(resolved.id);
        },
        else => false,
    };
}

/// Decode a static (non-interpolated, escape-free) attribute path segment.
pub fn decodeSimpleStaticSegment(source: []const u8, atom: Node.Atom) ?[]const u8 {
    if (atom.len == 0) return null;
    const text = source[atom.offset .. atom.offset + atom.len];
    if (text.len == 0) return null;
    if (text[0] == '"') {
        if (text.len < 2 or text[text.len - 1] != '"') return null;
        const inner = text[1 .. text.len - 1];
        if (std.mem.indexOfAny(u8, inner, "\\$\"") != null) return null;
        return inner;
    }
    if (text[0] == '\'') return null;
    return text;
}

/// A string literal without interpolation: a string with no context.
pub fn isPlainStringLiteral(node_raw: *const Node, source: []const u8) bool {
    const node = ast.unwrapParens(node_raw);
    if (node.tag != .string) return false;
    const atom = node.data.atom;
    return std.mem.indexOf(u8, source[atom.offset .. atom.offset + atom.len], "${") == null;
}

pub fn isNonNegativeIntLiteral(node_raw: *const Node, source: []const u8) bool {
    const node = ast.unwrapParens(node_raw);
    if (node.tag != .integer) return false;
    const atom = node.data.atom;
    const val = std.fmt.parseInt(i64, source[atom.offset .. atom.offset + atom.len], 10) catch return false;
    return val >= 0;
}

fn isIntLiteral(node_raw: *const Node, source: []const u8) bool {
    const node = ast.unwrapParens(node_raw);
    if (node.tag == .integer) {
        const atom = node.data.atom;
        _ = std.fmt.parseInt(i64, source[atom.offset .. atom.offset + atom.len], 10) catch return false;
        return true;
    }
    if (node.tag == .unary_op and node.data.unary.op == .negate) {
        const inner = ast.unwrapParens(node.data.unary.expr);
        if (inner.tag != .integer) return false;
        const atom = inner.data.atom;
        _ = std.fmt.parseInt(i64, source[atom.offset .. atom.offset + atom.len], 10) catch return false;
        return true;
    }
    return false;
}
