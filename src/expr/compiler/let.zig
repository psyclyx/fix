//! Lowers `let … in`: runs the demand-driven placement rewrite
//! (`let_float.zig`) first, then classifies each residual binding root
//! (unreferenced/literal/uncaptured/needs_cell) to skip binding cells and
//! dead bindings, and finally drives strict-prefix eager elision — the
//! bindings the body provably forces first (`demand_prefix.analyze`) are
//! evaluated straight into their slots in demand order, with no thunks.

const std = @import("std");
const compiler_mod = @import("context.zig");
const ast = @import("syntax").ast;
const types = @import("runtime").types;
const emit = @import("emit.zig");
const scope = @import("scope.zig");
const diagnostics = @import("diagnostics.zig");
const attrs = @import("attrs.zig");
const attr_names = @import("attr_names.zig");
const access = @import("access.zig");
const strictness = @import("strictness.zig");
const demand_prefix = @import("demand_prefix.zig");
const refs_mod = @import("refs.zig");
const binding_order = @import("binding_order.zig");
const lambda = @import("lambda.zig");
const thunks = @import("thunks.zig");
const let_float = @import("let_float.zig");

const Compiler = compiler_mod.Compiler;
const Node = compiler_mod.Node;
const AttrEntryView = compiler_mod.AttrEntryView;
const InternId = types.InternId;

pub fn compileLetIn(self: *Compiler, node: *const Node) !void {
    try compileLetInBody(self, node, false);
}

pub fn compileLetInWithTailBody(self: *Compiler, node: *const Node) anyerror!void {
    try compileLetInBody(self, node, true);
}

/// One "binding q's RHS mentions binding m" edge, by binding index (the
/// group's first index for merged roots). Drives strict-prefix validation:
/// a prefix member may only be referenced by LATER prefix members, whose
/// pass-3 evaluations read its already-filled slot.
const RhsEdge = struct { from: u32, to: u32 };

const no_single_leaf = std.math.maxInt(u32);

const LetClassification = struct {
    kinds: []LetBindingKind,
    rhs_edges: []RhsEdge,
    /// Root binding indices (`slot_first[s]`) in dependency-first SCC order
    /// for Pass-2 initialization.
    pass2_order: []u32,
    groups: BindingGroups,

    fn deinit(self: *LetClassification, allocator: std.mem.Allocator) void {
        allocator.free(self.kinds);
        allocator.free(self.rhs_edges);
        allocator.free(self.pass2_order);
        self.groups.deinit(allocator);
    }
};

/// Bindings grouped by root name, built once per let in `classifyLetBindings`
/// so no later pass rescans the whole binding list per root (quadratic on the
/// thousands-of-bindings lets that full-laziness floats synthesize).
const BindingGroups = struct {
    /// Binding index → group (unique root name, first-occurrence order).
    slot_of: []u32,
    /// Group → earliest binding index with that root.
    slot_first: []u32,
    /// Group → its sole `path.len == 1`, non-`inherit_outer` binding index
    /// when the group is exactly that one leaf; `no_single_leaf` otherwise.
    single_leaf: []u32,
    /// Group → member binding indices in source order:
    /// `items[offsets[slot]..offsets[slot + 1]]`.
    offsets: []u32,
    items: []u32,

    fn deinit(self: *BindingGroups, allocator: std.mem.Allocator) void {
        allocator.free(self.slot_of);
        allocator.free(self.slot_first);
        allocator.free(self.single_leaf);
        allocator.free(self.offsets);
        allocator.free(self.items);
    }

    /// True when `index` is the first binding of its root-name group.
    fn firstAt(self: *const BindingGroups, index: usize) bool {
        return self.slot_first[self.slot_of[index]] == index;
    }

    fn members(self: *const BindingGroups, index: usize) []const u32 {
        const slot = self.slot_of[index];
        return self.items[self.offsets[slot]..self.offsets[slot + 1]];
    }

    /// The group's single plain leaf (see `single_leaf`), by any member index.
    fn singleLeaf(self: *const BindingGroups, bindings: []const Node.Binding, index: usize) ?Node.Binding {
        const leaf = self.single_leaf[self.slot_of[index]];
        return if (leaf == no_single_leaf) null else bindings[leaf];
    }
};

fn compileLetInBody(self: *Compiler, node: *const Node, tail_body: bool) anyerror!void {
    // Demand-driven binding placement first (see `let_float.zig`): dead
    // chains drop, duplicable aliases/literals inline, and single-use
    // bindings sink to their consumers. What remains is the residual let
    // this function classifies and emits. May return a non-let when every
    // binding dissolved into the body.
    const target = try let_float.rewriteLet(self, node);
    if (target.tag != .let_in) {
        if (tail_body) return lambda.compileTailExpression(self, target);
        return self.compileNode(target);
    }
    const let_in = target.data.let_in;

    try scope.beginScope(self);
    const known_fn_mark = self.known_fns.items.len;
    defer self.known_fns.shrinkRetainingCapacity(known_fn_mark);

    var plan = try LetPlan.init(self, let_in.bindings, let_in.body);
    defer plan.deinit(self.allocator);
    try declareBindingSlots(self, let_in.bindings, plan);

    // Hidden locals for `inherit (expr)` sources. They are declared after all
    // user bindings (so they cannot affect lexical resolution) and initialized
    // lazily at the first live member's source position in pass 2.
    var inherit_states: std.AutoHashMapUnmanaged(u32, InheritState) = .empty;
    defer inherit_states.deinit(self.allocator);
    try declareInheritSlots(self, let_in.bindings, plan.kinds, &inherit_states);
    try emitBindingInitializers(self, let_in.bindings, plan, &inherit_states);

    if (tail_body) {
        try lambda.compileTailExpression(self, let_in.body);
    } else {
        try self.compileNode(let_in.body);
    }

    scope.endScope(self);
}

const LetBindingKind = enum { unreferenced, literal, uncaptured, needs_cell };
const InheritState = struct { slot: u16, owner_idx: u32, initialized: bool = false };

/// Immutable analysis result consumed by the two bytecode-emission passes.
/// All arrays are region-local to one `let`.
const LetPlan = struct {
    kinds: []LetBindingKind,
    name_ids: []InternId,
    eager: []bool,
    groups: BindingGroups,
    /// Root binding indices in dependency-first SCC order for Pass-2 lazy
    /// initialization (acyclic dependencies fill before their referrers).
    pass2_order: []u32,
    /// Binding indices PROVABLY forced first (in order) when the body runs —
    /// see `demand_prefix.analyze`. Split at `pre_lazy_len`:
    ///   - `strict_prefix[0..pre_lazy_len]` (Pass 1.5) depend only on outer
    ///     scope, Pass-1 literals, and earlier Pass-1.5 members, so they
    ///     evaluate BEFORE Pass 2 — lazy siblings capture their finished
    ///     WHNF values directly instead of demoting them back to thunks.
    ///   - `strict_prefix[pre_lazy_len..]` (Pass 3) may reference lazy
    ///     siblings, so they evaluate AFTER Pass 2 once all sibling thunks
    ///     exist.
    strict_prefix: []u32,
    pre_lazy_len: usize,
    /// Membership mask over `strict_prefix` (indexed by binding index):
    /// pass 2 skips these initializers; passes 1.5 and 3 evaluate them.
    in_prefix: []bool,

    fn init(self: *Compiler, bindings: []const Node.Binding, body: *const Node) !LetPlan {
        const classification = try classifyLetBindings(self, bindings, body);
        defer self.allocator.free(classification.rhs_edges);
        const kinds = classification.kinds;
        errdefer self.allocator.free(kinds);
        const pass2_order = classification.pass2_order;
        errdefer self.allocator.free(pass2_order);
        var groups = classification.groups;
        errdefer groups.deinit(self.allocator);

        const name_ids = try self.allocator.alloc(InternId, bindings.len);
        errdefer self.allocator.free(name_ids);
        for (bindings, name_ids) |binding, *name_id| {
            name_id.* = try self.intern.intern(attr_names.span(self, binding.path[0]));
        }

        const eager = try self.allocator.alloc(bool, bindings.len);
        errdefer self.allocator.free(eager);
        const must_force = try self.allocator.alloc(bool, bindings.len);
        defer self.allocator.free(must_force);
        try strictness.analyzeLetBindings(
            self.allocator,
            self.intern,
            self.source,
            body,
            name_ids,
            eager,
            must_force,
            self,
        );

        // Strict-prefix eligibility per binding: a single plain leaf of a
        // computational (non-structural) shape, non-recursive and cell-free.
        // Cell-backed (cyclic) bindings stay lazy.
        const prefix_bindings = try self.allocator.alloc(demand_prefix.Binding, bindings.len);
        defer self.allocator.free(prefix_bindings);
        for (bindings, kinds, name_ids, prefix_bindings, 0..) |binding, kind, name_id, *pb, index| {
            const leaf: ?Node.Binding = if (kind != .unreferenced and binding.inherit_group == 0)
                groups.singleLeaf(bindings, index)
            else
                null;
            const eligible = leaf != null and kind == .uncaptured and isEagerEvalShape(leaf.?.expr);
            pb.* = .{
                .name_id = name_id,
                .rhs = if (eligible) leaf.?.expr else null,
                .eligible = eligible,
                // A value-lambda leaf lets the prefix continue THROUGH a
                // saturated call to this binding (see `demand_prefix`): the
                // binding itself stays a lazy pre-resolved closure shell
                // (filled in pass 2, effect-free to force), and the body's
                // demand order extends the chain. Any kind of leaf binding
                // qualifies — even cell-backed self-recursive functions.
                .lambda = if (leaf != null)
                    try demand_prefix.lambdaShape(self.allocator, self.intern, self.source, leaf.?.expr)
                else
                    null,
                .is_pattern_lambda = if (leaf) |l| ast.unwrapParens(l.expr).tag == .lambda_attrs else false,
                .static_attrs = if (leaf) |l| blk: {
                    const u = ast.unwrapParens(l.expr);
                    break :blk if (u.tag == .attr_set and !u.data.attr_set.recursive) u.data.attr_set else null;
                } else null,
            };
        }
        var prefix: std.ArrayListUnmanaged(u32) = .empty;
        errdefer prefix.deinit(self.allocator);
        try demand_prefix.analyze(self.allocator, self.intern, self.source, body, prefix_bindings, &prefix, self);

        const in_prefix = try self.allocator.alloc(bool, bindings.len);
        errdefer self.allocator.free(in_prefix);
        @memset(in_prefix, false);
        for (prefix.items) |i| in_prefix[i] = true;

        // Partition the prefix into Pass 1.5 (pre-lazy) and Pass 3 (post-lazy).
        // Pass 1.5 members only reference outer scope, Pass-1 literals, and
        // earlier Pass-1.5 members, so they evaluate BEFORE Pass 2 — lazy
        // siblings capture their finished slots directly without demoting them.
        const pos = try self.allocator.alloc(u32, bindings.len);
        defer self.allocator.free(pos);
        @memset(pos, std.math.maxInt(u32));
        for (prefix.items, 0..) |bi, k| pos[bi] = @intCast(k);

        var pre_lazy_len: usize = 0;
        for (prefix.items, 0..) |bi, k| {
            var ok = true;
            for (classification.rhs_edges) |edge| {
                if (edge.from != bi) continue;
                if (kinds[edge.to] == .unreferenced or kinds[edge.to] == .literal) continue;
                if (pos[edge.to] >= k) {
                    ok = false;
                    break;
                }
            }
            if (!ok) break;
            pre_lazy_len = k + 1;
        }

        // Validate the post-lazy suffix (`prefix[pre_lazy_len..]`) against
        // sibling references: a Pass-3 member may only be referenced by LATER
        // Pass-3 members (never by a Pass-2 lazy sibling, Pass-1.5 member, or
        // earlier Pass-3 member). Demoting a Pass-3 member truncates any later
        // suffix member as well so Pass 3 never evaluates a later binding ahead
        // of an earlier demoted binding's error or effect.
        var changed = true;
        while (changed) {
            changed = false;
            @memset(pos, std.math.maxInt(u32));
            for (prefix.items, 0..) |bi, k| pos[bi] = @intCast(k);
            var first_demoted: usize = prefix.items.len;
            for (classification.rhs_edges) |edge| {
                if (!in_prefix[edge.to]) continue;
                if (pos[edge.to] < pre_lazy_len) continue; // Pass 1.5: already filled before Pass 2
                if (kinds[edge.from] == .unreferenced) continue; // dead RHS never compiles
                const from_post_lazy = in_prefix[edge.from] and pos[edge.from] >= pre_lazy_len;
                if (!from_post_lazy or pos[edge.from] < pos[edge.to]) {
                    if (pos[edge.to] < first_demoted) first_demoted = pos[edge.to];
                }
            }
            if (first_demoted < prefix.items.len) {
                for (prefix.items[first_demoted..]) |bi| in_prefix[bi] = false;
                prefix.shrinkRetainingCapacity(first_demoted);
                changed = true;
            }
        }
        let_float.bumpPrefixMembers(self.let_float.stats, prefix.items.len);

        return .{
            .kinds = kinds,
            .name_ids = name_ids,
            .eager = eager,
            .groups = groups,
            .pass2_order = pass2_order,
            .strict_prefix = try prefix.toOwnedSlice(self.allocator),
            .pre_lazy_len = pre_lazy_len,
            .in_prefix = in_prefix,
        };
    }

    fn deinit(self: *LetPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.kinds);
        allocator.free(self.name_ids);
        allocator.free(self.eager);
        allocator.free(self.pass2_order);
        self.groups.deinit(allocator);
        allocator.free(self.strict_prefix);
        allocator.free(self.in_prefix);
    }
};

fn recordKnownFnBinding(self: *Compiler, name_id: InternId, slot: u16, expr: *const Node) !void {
    const meta = self.last_compiled_fn orelse return;
    const u = ast.unwrapParens(expr);
    if (u.tag != .lambda and u.tag != .lambda_attrs) return;
    try self.known_fns.append(self.allocator, .{
        .name_id = name_id,
        .slot = slot,
        .arity = meta.arity,
        .strict_mask = meta.strict_mask,
        .forces_first = meta.forces_first,
    });
}

fn declareBindingSlots(self: *Compiler, bindings: []const Node.Binding, plan: LetPlan) !void {
    for (bindings, plan.kinds, 0..) |binding, kind, index| {
        if (!plan.groups.firstAt(index)) continue;
        if (kind == .unreferenced) continue;
        const name = attr_names.span(self, binding.path[0]);
        const name_id = plan.name_ids[index];
        const slot = try scope.declareLocal(self, name, name_id);
        switch (kind) {
            .literal => {
                const leaf = plan.groups.singleLeaf(bindings, index).?;
                self.armRecursiveName(name_id, leaf.expr);
                defer self.clearNameHint();
                self.last_compiled_fn = null;
                try access.compileContainerValue(self, leaf.expr, .{});
                try emit.emitSetLocal(self, slot);
                try recordKnownFnBinding(self, name_id, slot, leaf.expr);
            },
            .uncaptured => {},
            .needs_cell => try emit.emitInitCellSlot(self, slot),
            .unreferenced => unreachable,
        }
    }
}

fn declareInheritSlots(
    self: *Compiler,
    bindings: []const Node.Binding,
    kinds: []const LetBindingKind,
    states: *std.AutoHashMapUnmanaged(u32, InheritState),
) !void {
    const inherit_name = "\x00inherit-source";
    const inherit_name_id = try self.intern.intern(inherit_name);
    for (bindings, kinds, 0..) |binding, kind, idx| {
        if (binding.inherit_group == 0 or kind == .unreferenced or states.contains(binding.inherit_group)) continue;
        try states.put(self.allocator, binding.inherit_group, .{
            .slot = try scope.declareLocal(self, inherit_name, inherit_name_id),
            .owner_idx = @intCast(idx),
        });
    }
}

fn emitBindingInitializers(
    self: *Compiler,
    bindings: []const Node.Binding,
    plan: LetPlan,
    inherit_states: *std.AutoHashMapUnmanaged(u32, InheritState),
) !void {
    // Pass 1.5 — pre-lazy strict prefix: bindings provably forced first that
    // depend only on outer scope, Pass-1 literals, and earlier Pass-1.5
    // members. Evaluating them before Pass 2 fills their slots with WHNF
    // values so lazy siblings can capture them directly without thunks.
    for (plan.strict_prefix[0..plan.pre_lazy_len]) |index| {
        const binding = bindings[index];
        const leaf = plan.groups.singleLeaf(bindings, index).?;
        const name = attr_names.span(self, binding.path[0]);
        const slot = scope.resolveLocal(self, name) orelse return error.UndefinedVariable;
        self.armRecursiveName(plan.name_ids[index], leaf.expr);
        defer self.clearNameHint();
        self.last_compiled_fn = null;
        try self.compileNode(leaf.expr);
        try emit.emitSetLocal(self, slot);
        try recordKnownFnBinding(self, plan.name_ids[index], slot, leaf.expr);
    }

    // Pass 2 — lazy siblings in dependency-first SCC order: every acyclic
    // `.uncaptured` dependency fills its slot before any sibling that
    // captures it, so only genuinely cyclic bindings need `.needs_cell`.
    for (plan.pass2_order) |index| {
        const binding = bindings[index];
        const kind = plan.kinds[index];
        if (kind == .literal or kind == .unreferenced) continue;
        // Strict-prefix members get no thunk at all: passes 1.5 / 3 evaluate
        // them directly into their slots.
        if (plan.in_prefix[index]) continue;
        const name = attr_names.span(self, binding.path[0]);
        const slot = scope.resolveLocal(self, name) orelse return error.UndefinedVariable;

        var inherit_source_slot: ?u16 = null;
        if (binding.inherit_group != 0) {
            const state = inherit_states.getPtr(binding.inherit_group) orelse return error.InvalidAttributePath;
            if (!state.initialized) {
                // Always compile the source expression from the inherit group's
                // first live member in source order: `let_float` only walks and
                // rewrites the group owner's cloned source AST, never later
                // members' clones.
                const owner_binding = bindings[state.owner_idx];
                const inherited = ast.unwrapParens(owner_binding.expr);
                if (inherited.tag != .attr_path or inherited.data.attr_path.segments.len != 1)
                    return error.InvalidAttributePath;
                try thunks.compileThunk(self, inherited.data.attr_path.root);
                try emit.emitSetLocal(self, state.slot);
                state.initialized = true;
            }
            inherit_source_slot = state.slot;
        }

        const single_leaf = plan.groups.singleLeaf(bindings, index);
        self.armRecursiveName(plan.name_ids[index], if (single_leaf) |l| l.expr else null);
        defer self.clearNameHint();
        self.last_compiled_fn = null;
        try compileLetRootBinding(self, bindings, plan.groups.members(index), slot, plan.eager[index], inherit_source_slot);
        switch (kind) {
            .needs_cell => try emit.emitSetCellLocal(self, slot),
            .uncaptured => try emit.emitSetLocal(self, slot),
            .literal, .unreferenced => unreachable,
        }
        if (single_leaf) |leaf| {
            try recordKnownFnBinding(self, plan.name_ids[index], slot, leaf.expr);
        }
    }

    // Pass 3 — post-lazy strict prefix: bindings provably forced first that
    // reference lazy siblings, evaluated in exact demand order once all
    // sibling thunks exist.
    for (plan.strict_prefix[plan.pre_lazy_len..]) |index| {
        const binding = bindings[index];
        const leaf = plan.groups.singleLeaf(bindings, index).?;
        const name = attr_names.span(self, binding.path[0]);
        const slot = scope.resolveLocal(self, name) orelse return error.UndefinedVariable;
        self.armRecursiveName(plan.name_ids[index], leaf.expr);
        defer self.clearNameHint();
        self.last_compiled_fn = null;
        try self.compileNode(leaf.expr);
        try emit.emitSetLocal(self, slot);
        try recordKnownFnBinding(self, plan.name_ids[index], slot, leaf.expr);
    }
}

/// Decide for each binding whether it can skip the cell. A binding
/// needs a cell iff some *earlier* binding (which gets compiled first
/// in pass 2) references it by name — only then is the cell's
/// mutable-handle behaviour load-bearing. Later bindings and the body
/// always see the bound value because pass 2 fills slots in source
/// order before the body emits.
///
/// To keep compile cost reasonable on big lets, all queries below are
/// membership tests against the let's OWN binding names — so instead of
/// materializing a name set per region (body + every RHS), one walk per
/// region marks which binding names it mentions. Per name we keep how
/// many RHS regions mention it and the earliest such binding index;
/// that pair answers both the "referenced by another RHS" and the
/// "referenced at-or-before index" (cell-needed) predicates exactly.
fn classifyLetBindings(self: *Compiler, bindings: []const Node.Binding, body: *const Node) !LetClassification {
    const kinds = try self.allocator.alloc(LetBindingKind, bindings.len);
    errdefer self.allocator.free(kinds);

    // Slot per unique binding-root name, in first-occurrence order.
    var slots: std.StringHashMapUnmanaged(u32) = .empty;
    defer slots.deinit(self.allocator);
    try slots.ensureTotalCapacity(self.allocator, @intCast(bindings.len));
    var slot_count: u32 = 0;
    for (bindings) |binding| {
        const name = attr_names.span(self, binding.path[0]);
        const gop = slots.getOrPutAssumeCapacity(name);
        if (!gop.found_existing) {
            gop.value_ptr.* = slot_count;
            slot_count += 1;
        }
    }

    // First binding index per slot: all members of a merged dotted group
    // (`a.x = …; a.y = …`) are compiled together at the group's first
    // index, so their RHS references must be credited to that index.
    const slot_of = try self.allocator.alloc(u32, bindings.len);
    errdefer self.allocator.free(slot_of);
    const slot_first = try self.allocator.alloc(u32, slot_count);
    errdefer self.allocator.free(slot_first);
    @memset(slot_first, std.math.maxInt(u32));
    for (bindings, 0..) |binding, i| {
        const slot = slots.get(attr_names.span(self, binding.path[0])).?;
        slot_of[i] = slot;
        if (slot_first[slot] == std.math.maxInt(u32)) slot_first[slot] = @intCast(i);
    }

    // Group membership lists and the per-group single-plain-leaf, one pass.
    const single_leaf = try self.allocator.alloc(u32, slot_count);
    errdefer self.allocator.free(single_leaf);
    @memset(single_leaf, no_single_leaf);
    const group_offsets = try self.allocator.alloc(u32, slot_count + 1);
    errdefer self.allocator.free(group_offsets);
    @memset(group_offsets, 0);
    for (slot_of) |slot| group_offsets[slot + 1] += 1;
    for (1..slot_count + 1) |s| group_offsets[s] += group_offsets[s - 1];
    const group_items = try self.allocator.alloc(u32, bindings.len);
    errdefer self.allocator.free(group_items);
    {
        const cursor = try self.allocator.alloc(u32, slot_count);
        defer self.allocator.free(cursor);
        @memcpy(cursor, group_offsets[0..slot_count]);
        for (slot_of, 0..) |slot, i| {
            group_items[cursor[slot]] = @intCast(i);
            cursor[slot] += 1;
        }
    }
    for (bindings, slot_of, 0..) |binding, slot, i| {
        const sole_member = group_offsets[slot + 1] - group_offsets[slot] == 1;
        if (sole_member and binding.path.len == 1 and !binding.inherit_outer)
            single_leaf[slot] = @intCast(i);
    }

    const body_hit = try self.allocator.alloc(bool, slot_count);
    defer self.allocator.free(body_hit);
    @memset(body_hit, false);
    var body_marker: BodyMarker = .{ .slots = &slots, .hit = body_hit };
    refs_mod.walkReferencedNames(self, body, &body_marker);

    const rhs_counts = try self.allocator.alloc(u32, slot_count);
    defer self.allocator.free(rhs_counts);
    @memset(rhs_counts, 0);
    const rhs_first = try self.allocator.alloc(u32, slot_count);
    defer self.allocator.free(rhs_first);
    const rhs_stamp = try self.allocator.alloc(u32, slot_count);
    defer self.allocator.free(rhs_stamp);
    @memset(rhs_stamp, 0);

    var any_path_nested = false;
    var rhs_marker: RhsMarker = .{
        .allocator = self.allocator,
        .slots = &slots,
        .slot_first = slot_first,
        .counts = rhs_counts,
        .first = rhs_first,
        .stamp_seen = rhs_stamp,
        .stamp = 0,
        .index = 0,
    };
    defer rhs_marker.edges.deinit(self.allocator);
    // Track the first binding in source order per `inherit_group`: `let_float`
    // only rewrites that owner's cloned source AST, and Pass 2 always compiles
    // the shared source thunk from that owner, so every member of the group
    // must take its dependency edges from the owner's source expression.
    var inherit_owner_expr: std.AutoHashMapUnmanaged(u32, *const Node) = .empty;
    defer inherit_owner_expr.deinit(self.allocator);
    for (bindings) |binding| {
        if (binding.inherit_group == 0) continue;
        const gop = try inherit_owner_expr.getOrPut(self.allocator, binding.inherit_group);
        if (!gop.found_existing) gop.value_ptr.* = binding.expr;
    }

    for (bindings, 0..) |binding, i| {
        if (binding.path.len > 1) {
            // Nested-path bindings synthesise an attr-set thunk
            // whose merge/duplicate diagnostics must stay alive.
            any_path_nested = true;
        }
        const slot = slot_of[i];
        const sole_member = group_offsets[slot + 1] - group_offsets[slot] == 1;
        // `let inherit x; in …` resolves `x` strictly outside this `let`
        // (via `skip_local_slot`), so it introduces no sibling dependency edge.
        if (sole_member and binding.path.len == 1 and binding.inherit_outer) continue;
        rhs_marker.stamp += 1;
        rhs_marker.index = slot_first[slot];
        const walk_expr = if (binding.inherit_group != 0)
            inherit_owner_expr.get(binding.inherit_group) orelse binding.expr
        else
            binding.expr;
        refs_mod.walkReferencedNames(self, walk_expr, &rhs_marker);
        // Dotted tail segments may interpolate (`a."${x}" = 1;`): the
        // group's thunk compiles them, so they are RHS references too.
        for (binding.path[1..]) |seg| refs_mod.walkIdentifiersInSpan(self, seg, &rhs_marker);
    }
    if (rhs_marker.err) |err| return err;

    for (bindings, 0..) |binding, i| {
        _ = binding;
        const slot = slot_of[i];
        if (slot_first[slot] != i) {
            kinds[i] = .needs_cell;
            continue;
        }

        const referenced_by_other_rhs = rhs_counts[slot] > 1 or
            (rhs_counts[slot] == 1 and rhs_first[slot] != i);
        const externally_referenced = body_hit[slot] or any_path_nested or
            referenced_by_other_rhs;
        if (!externally_referenced) {
            kinds[i] = .unreferenced;
            continue;
        }
        if (single_leaf[slot] != no_single_leaf and
            access.isLiteralContainerValue(self, bindings[single_leaf[slot]].expr))
        {
            kinds[i] = .literal;
            continue;
        }
        kinds[i] = .uncaptured;
    }

    // Dependency-first SCC ordering over live, non-literal root groups: only
    // bindings participating in a directed cycle (or self-recursion) require
    // mutable cells; every acyclic forward-referenced binding initializes
    // before its referrers in Pass 2 as a plain `.uncaptured` local.
    var slot_edges: std.ArrayListUnmanaged(binding_order.Edge) = .empty;
    defer slot_edges.deinit(self.allocator);
    try slot_edges.ensureTotalCapacity(self.allocator, rhs_marker.edges.items.len);
    for (rhs_marker.edges.items) |edge| {
        if (kinds[edge.from] == .unreferenced or kinds[edge.to] == .unreferenced or kinds[edge.to] == .literal) continue;
        slot_edges.appendAssumeCapacity(.{ .from = slot_of[edge.from], .to = slot_of[edge.to] });
    }
    var scc = try binding_order.analyze(self.allocator, slot_count, slot_edges.items);
    defer scc.deinit(self.allocator);

    const pass2_order = try self.allocator.alloc(u32, slot_count);
    errdefer self.allocator.free(pass2_order);
    for (scc.order, pass2_order) |slot, *out_idx| {
        const first_idx = slot_first[slot];
        out_idx.* = first_idx;
        if (kinds[first_idx] == .uncaptured and scc.needs_cell[slot]) {
            kinds[first_idx] = .needs_cell;
        }
    }

    return .{
        .kinds = kinds,
        .rhs_edges = try rhs_marker.edges.toOwnedSlice(self.allocator),
        .pass2_order = pass2_order,
        .groups = .{
            .slot_of = slot_of,
            .slot_first = slot_first,
            .single_leaf = single_leaf,
            .offsets = group_offsets,
            .items = group_items,
        },
    };
}

const BodyMarker = struct {
    slots: *const std.StringHashMapUnmanaged(u32),
    hit: []bool,

    pub fn mark(self: *BodyMarker, name: []const u8) void {
        if (self.slots.get(name)) |slot| self.hit[slot] = true;
    }
};

/// Per-slot RHS aggregation: `counts[slot]` = number of RHS regions
/// mentioning the name, `first[slot]` = earliest such binding index.
/// `stamp_seen` deduplicates within one region, so repeated mentions in the
/// same RHS count once. Also collects the full reference edge list
/// (`RhsEdge`) for strict-prefix validation.
const RhsMarker = struct {
    allocator: std.mem.Allocator,
    slots: *const std.StringHashMapUnmanaged(u32),
    slot_first: []const u32,
    counts: []u32,
    first: []u32,
    stamp_seen: []u32,
    stamp: u32,
    index: u32,
    edges: std.ArrayListUnmanaged(RhsEdge) = .empty,
    err: ?anyerror = null,

    pub fn mark(self: *RhsMarker, name: []const u8) void {
        const slot = self.slots.get(name) orelse return;
        if (self.stamp_seen[slot] == self.stamp) return;
        self.stamp_seen[slot] = self.stamp;
        self.counts[slot] += 1;
        // Regions are visited in binding order but carry their group's first
        // index, which is not monotone — keep the minimum, not the first seen.
        if (self.counts[slot] == 1 or self.index < self.first[slot]) self.first[slot] = self.index;
        self.edges.append(self.allocator, .{ .from = self.index, .to = self.slot_first[slot] }) catch |err| {
            self.err = err;
        };
    }
};

/// Compile one root-name group's initializer. `members` is the group's
/// binding-index list from `BindingGroups` (source order).
fn compileLetRootBinding(self: *Compiler, bindings: []const Node.Binding, members: []const u32, slot: u16, eager: bool, inherit_source_slot: ?u16) !void {
    var leaf_count: usize = 0;
    var tail_count: usize = 0;
    for (members) |member| {
        if (bindings[member].path.len == 1) leaf_count += 1 else tail_count += 1;
    }

    if (leaf_count == 1 and tail_count == 0) {
        const binding = bindings[members[0]];
        if (inherit_source_slot) |source_slot| {
            try emit.emitThunkAttr(self, .{
                .name = "\x00inherit-source",
                .name_id = try self.intern.intern("\x00inherit-source"),
                .kind = .local,
                .index = source_slot,
            }, try attr_names.intern(self, binding.path[0]));
            return;
        }
        const previous_skip = self.skip_local_slot;
        if (binding.inherit_outer) self.skip_local_slot = slot;
        const compile_result = access.compileContainerValue(self, binding.expr, .{ .eager = eager });
        self.skip_local_slot = previous_skip;
        return compile_result;
    }
    if (leaf_count == 0 and tail_count == 0) return error.UndefinedVariable;

    const views = try self.allocator.alloc(AttrEntryView, members.len);
    defer self.allocator.free(views);
    const leaves = views[0..leaf_count];
    const tails = views[leaf_count..];
    var leaf_i: usize = 0;
    var tail_i: usize = 0;
    for (members) |member| {
        const binding = bindings[member];
        const leafy = binding.path.len == 1;
        const dst = if (leafy) &leaves[leaf_i] else &tails[tail_i];
        dst.* = .{
            .path = if (leafy) binding.path else binding.path[1..],
            .expr = binding.expr,
            .inherit_outer = binding.inherit_outer,
            .inherit_group = binding.inherit_group,
            .origin = if (leafy) null else binding.path[0],
        };
        if (leafy) leaf_i += 1 else tail_i += 1;
    }

    if (leaf_count == 0) return attrs.compileAttrEntriesThunk(self, tails, true);

    // Definitions of one root merge only when every one of them is an
    // attr-set literal — including the wrapper sets the parser synthesizes
    // for a dynamic tail (`c.${x} = 1` parses as `c = { ${x} = 1; }`), which
    // is why two dynamic prefixes on the same root merge just like a static
    // one. Anything else is a genuine redefinition.
    for (leaves) |lv| {
        if (lv.expr.tag == .attr_set) continue;
        if (leaf_count > 1) {
            // Report at the second definition, as a plain `c = 1; c = 2;`
            // redefinition does, whichever of the two has the bad shape.
            const binding = bindings[members[nthLeafMember(bindings, members, 1)]];
            const previous = bindings[members[nthLeafMember(bindings, members, 0)]];
            const span = self.source[binding.name_offset .. binding.name_offset + binding.name_len];
            const message = try std.fmt.allocPrint(self.allocator, "variable '{s}' already defined", .{span});
            try self.owned_diagnostic_messages.append(self.allocator, message);
            try diagnostics.reportCompileError(self, binding.name_offset, binding.name_len, message);
            try diagnostics.reportCompileNote(self, previous.name_offset, previous.name_len, "first binding defined here");
            return error.DuplicateBinding;
        }
        try diagnostics.reportDuplicateAttribute(self, tails[0].path[0], lv.path[0]);
        return error.DuplicateAttribute;
    }

    return attrs.compileExtendedAttrSetLiteralThunk(self, leaves, tails);
}

/// Index into `members` of its `n`-th `path.len == 1` binding.
fn nthLeafMember(bindings: []const Node.Binding, members: []const u32, n: usize) usize {
    var seen: usize = 0;
    for (members, 0..) |member, i| {
        if (bindings[member].path.len != 1) continue;
        if (seen == n) return i;
        seen += 1;
    }
    unreachable;
}

/// Structural builders (attrset/lambda/list) stay lazy: they're already
/// inlined thunk-free where eager, and eagerly building an attrset value
/// can perturb module fixpoints. Everything else is a scalar/
/// computational expression whose strict evaluation is exactly what
/// forcing the binding-thunk would have done.
pub fn isEagerEvalShape(expr: *const Node) bool {
    return switch (ast.unwrapParens(expr).tag) {
        .attr_set, .lambda, .lambda_attrs, .list => false,
        else => true,
    };
}
