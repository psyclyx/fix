//! Rewrite-policy planning over immutable let analysis.

const std = @import("std");
const compiler_mod = @import("../context.zig");
const ast = @import("syntax").ast;
const types = @import("runtime").types;
const analysis = @import("../let_analysis/model.zig");
const model = @import("model.zig");
const access = @import("../access.zig");
const attr_names = @import("../attr_names.zig");
const builtin_strictness = @import("../builtin_strictness.zig");

const Compiler = compiler_mod.Compiler;
const Node = compiler_mod.Node;
const InternId = types.InternId;
const BindingId = analysis.BindingId;
const invalid_binding = analysis.invalid_binding;

fn bump(census: ?*model.Stats, comptime field: []const u8) void {
    if (census) |stats| _ = @field(stats, field).fetchAdd(1, .monotonic);
}

fn bumpBy(census: ?*model.Stats, comptime field: []const u8, n: u64) void {
    if (n != 0) {
        if (census) |stats| _ = @field(stats, field).fetchAdd(n, .monotonic);
    }
}

fn rootAstArena(self: *Compiler) ?*ast.AstArena {
    var compiler: *Compiler = self;
    while (compiler.parent) |parent| compiler = parent;
    return compiler.ast_arena;
}

/// Cross-cluster decision context: every cluster of one walk batch decides
/// into the SAME unit-level replacement/wrap maps (one rebuild applies them
/// all), in walk order (outer-first), so an inner cluster can consult the
/// finished plans of enclosing clusters through `walk_clusters`.
pub const UnitCtx = struct {
    state: *model.UnitState,
    walk_clusters: []const *analysis.Cluster,
};

pub fn decide(
    self: *Compiler,
    graph: *const analysis.Graph,
    let_bindings: []const Node.Binding,
    census: ?*model.Stats,
    unit: UnitCtx,
) !model.Plan {
    const allocator = self.allocator;
    const n = graph.bindings.len;

    const alive = try computeLiveness(allocator, graph);
    const keep = try allocator.alloc(bool, n);
    // A binding whose keep=false AND rhs_gone: its RHS never compiles
    // (dead / fully inlined). Sunk and floated bindings also drop from the
    // residual let, but their RHS lives on at the new site, so uses inside
    // it still count.
    const rhs_gone = try allocator.alloc(bool, n);
    @memset(rhs_gone, false);
    // Per-binding: some use site was replaced (inline/sink) — exported so
    // enclosing regions that mention this name can expand it (see prelude).
    const replaced_any = try allocator.alloc(bool, n);
    @memset(replaced_any, false);
    const replacements = &unit.state.replacements;
    const wraps = &unit.state.wraps;
    const state_lambda_wraps = &unit.state.lambda_wraps;
    const state_lambda_outer_wraps = &unit.state.lambda_outer_wraps;
    var extra_bindings: std.ArrayListUnmanaged(model.ExtraBinding) = .empty;
    var any_change = false;
    const builtins_id = try self.intern.intern("builtins");

    // Alias collapse appends transferred target uses to planner-local state;
    // the analysis graph remains an immutable snapshot.
    var uses: std.ArrayListUnmanaged(analysis.Use) = .empty;
    try uses.appendSlice(allocator, graph.uses);
    var consumed: std.ArrayListUnmanaged(bool) = .empty;
    try consumed.appendNTimes(allocator, false, uses.items.len);

    // Rewrites can change a containing RHS's effective free-name set. Keep
    // those derived facts beside the plan instead of mutating analysis.
    const facts = try allocator.alloc(PlannerFacts, n);
    @memset(facts, .{});

    // Cross-cluster free expansion: a free name bound by an ENCLOSING
    // cluster (same walk batch, already decided — walk order is outer-first)
    // whose binding had use sites replaced has that RHS's text at sites in
    // this region now. Fold the outer binding's effective free set (and
    // opacity) into the mentioning binding, so later shadow/with checks here
    // judge the rewritten expression — the same facts a fresh re-walk of the
    // rebuilt AST would have produced under the per-let scheme.
    for (graph.bindings, 0..) |*w, wi| {
        for (w.free.items) |f| {
            if (f.src_cluster == analysis.invalid_cluster) continue;
            const outer = unit.walk_clusters[f.src_cluster];
            const o_overlay = unit.state.overlays.get(outer.head) orelse continue;
            const o_plan = if (o_overlay.plan) |*p| p else continue;
            if (!o_plan.replaced_any[f.binding]) continue;
            const ob = &outer.graph.bindings[f.binding];
            // Entries fold in NORMALIZED to this cluster's frame: a
            // `.cluster` entry is a sibling of the OUTER graph — carried
            // verbatim its binding id would be misread against this
            // cluster (shadow checks only used `.id`, but the level
            // fixpoint resolves siblings by index).
            for (ob.free.items) |of| try addPlannerFree(allocator, &facts[wi], w, normalizeForeignFree(of, f.src_cluster));
            for (o_plan.extra_free[f.binding]) |of| try addPlannerFree(allocator, &facts[wi], w, normalizeForeignFree(of, f.src_cluster));
            if (ob.has_opaque) facts[wi].has_opaque = true;
        }
    }

    // Per-binding use-index lists: both passes visit exactly one binding's
    // uses at a time, and generated lets are large — a scan of ALL uses per
    // binding is quadratic.
    const use_lists = try allocator.alloc(std.ArrayListUnmanaged(u32), n);
    @memset(use_lists, .empty);
    for (graph.bindings, 0..) |_, binding| {
        try use_lists[binding].appendSlice(allocator, graph.useIndices(@intCast(binding)));
    }

    for (graph.bindings, 0..) |*binding, i| {
        keep[i] = true;
        if (!alive[i]) {
            switch (binding.kind) {
                .plain, .inherit_outer => {
                    keep[i] = false;
                    rhs_gone[i] = true;
                    any_change = true;
                    bump(census, "dropped_dead");
                },
                .inherit_member => {
                    keep[i] = false;
                    any_change = true;
                    bump(census, "dropped_dead");
                },
                // Dotted groups always compile (their merge/duplicate
                // diagnostics are load-bearing), matching today's behavior.
                .dotted => {},
            }
        }
    }
    // An `inherit (src) a b;` group's shared source expression disappears only
    // when EVERY member of the group has been dropped (its uses were walked
    // under the group's owner binding).
    for (graph.bindings, 0..) |*binding, i| {
        if (binding.kind == .inherit_member and i == graph.ownerFor(@intCast(i))) {
            if (inheritGroupKeptCount(graph, keep, binding.inherit_group) == 0) {
                rhs_gone[i] = true;
            }
        }
    }

    // Ascending SCC index = dependencies before dependents (see
    // `let_analysis.computeSccs`), so a binding sunk into a sibling's RHS has its
    // free names folded into that sibling before the sibling is decided.
    const order = try sccOrder(allocator, graph);

    // ---- Pass A: duplicable inlines (literals, aliases, and unshadowed
    // `builtins.<name>` bindings / `inherit (builtins) …`). --------------
    // Run BEFORE full-laziness float-out so trivial literals, aliases, and
    // `builtins.*` inside lambdas inline directly instead of hoisting out
    // into closure upvalue captures (turning zero-capture `Value.function`s
    // into heap-allocated `Closure`s).
    for (order) |i| {
        const binding = &graph.bindings[i];
        if (!keep[i] or !alive[i]) continue;
        if (binding.kind != .plain and binding.kind != .inherit_member) continue;
        if (binding.scc_recursive) {
            bump(census, "blocked_recursive");
            continue;
        }
        const owner = graph.ownerFor(i);
        const owner_binding = &graph.bindings[owner];
        const expr = if (binding.kind == .plain) binding.leaf.? else let_bindings[binding.first_index].expr;
        // A leaf that already received a replacement (an earlier inline into
        // it — possibly by an ENCLOSING cluster, since the map is unit-wide)
        // is examined through its rewritten shape.
        const shape = ast.unwrapParens(effectiveNode(replacements, expr));

        const is_literal = binding.kind == .plain and access.isLiteralContainerValue(self, shape);
        const is_alias = binding.kind == .plain and !is_literal and shape.tag == .identifier and
            !hasOpaque(binding, facts[i]);
        const is_builtins_attr = !is_literal and !is_alias and !self.scoped_base and
            !hasOpaque(owner_binding, facts[owner]) and
            builtin_strictness.resolveBuiltinsAttrId(self.source, shape) != null and
            isUnshadowedBuiltinFree(owner_binding, facts[owner], builtins_id);
        if (!is_literal and !is_alias and !is_builtins_attr) continue;

        const target_id: InternId = if (is_alias)
            if (shape.data.atom.len == 0)
                @intCast(shape.data.atom.offset)
            else
                try self.intern.intern(self.source[shape.data.atom.offset .. shape.data.atom.offset + shape.data.atom.len])
        else if (is_builtins_attr)
            builtins_id
        else
            0;
        const target_binding: ?BindingId = if (is_alias) graph.findBinding(target_id) else null;
        // Preserve the target's exact FreeName (including Lévy level and
        // `src_cluster`) so Pass B0 below computes accurate float floors for
        // siblings that receive this inlined alias.
        const target_free: analysis.FreeName = if (is_builtins_attr)
            .{ .id = builtins_id, .class = .builtin }
        else if (target_binding) |tb|
            .{ .id = target_id, .class = .cluster, .binding = tb }
        else if (is_alias)
            lookupFreeById(binding, facts[i], target_id) orelse .{ .id = target_id, .class = .dynamic }
        else
            undefined;

        var replaced: u32 = 0;
        var total: u32 = 0;
        var transfers: std.ArrayListUnmanaged(analysis.Use) = .empty;
        defer transfers.deinit(allocator);
        for (use_lists[i].items) |ui| {
            const use = uses.items[ui];
            if (consumed.items[ui]) continue;
            if (use.in_rhs_of != invalid_binding and rhs_gone[use.in_rhs_of]) continue;
            total += 1;
            if (use.pinned or use.site == null) continue;
            if ((is_alias or is_builtins_attr) and graph.shadowedAt(target_id, use.shadow_mark)) {
                bump(census, "blocked_shadow");
                continue;
            }
            // A dynamically-resolved target (`with`-scope name) reads the
            // same value only under an identical with-chain: the window to
            // the site must cross no `with` body.
            if (is_alias and hasDynamicFree(binding, facts[i]) and graph.withCrossedAt(use.shadow_mark)) {
                bump(census, "blocked_dynamic");
                continue;
            }
            const fresh = if (is_builtins_attr)
                try freshBuiltinsAttrCopy(self, use.site.?, shape)
            else
                try freshCopy(self, use.site.?, shape);
            try replacements.put(allocator, use.site.?, fresh);
            consumed.items[ui] = true;
            replaced += 1;
            // The inlined identifier/builtin becomes part of the containing RHS:
            // its TARGET name joins that binding's free set, so later float/sink
            // decisions judge the rewritten expression's true free set and level.
            if ((is_alias or is_builtins_attr) and use.in_rhs_of != invalid_binding) {
                try addPlannerFree(allocator, &facts[use.in_rhs_of], &graph.bindings[use.in_rhs_of], target_free);
            }
            if (target_binding != null) {
                var transferred = use;
                transferred.binding = target_binding.?;
                transferred.site = fresh;
                transferred.pinned = false;
                try transfers.append(allocator, transferred);
            }
        }
        for (transfers.items) |transferred| {
            try use_lists[transferred.binding].append(allocator, @intCast(uses.items.len));
            try uses.append(allocator, transferred);
            try consumed.append(allocator, false);
        }

        if (is_literal)
            bumpBy(census, "inlined_literal_uses", replaced)
        else
            bumpBy(census, "inlined_alias_uses", replaced);
        if (replaced != 0) {
            any_change = true;
            replaced_any[i] = true;
            if (is_builtins_attr) {
                try addPlannerFree(allocator, &facts[i], binding, .{
                    .id = builtins_id,
                    .class = .builtin,
                });
            }
        }
        if (replaced == total and total != 0) {
            keep[i] = false;
            if (binding.kind == .plain) {
                rhs_gone[i] = true;
            } else if (inheritGroupKeptCount(graph, keep, binding.inherit_group) == 0) {
                rhs_gone[owner] = true;
            }
            bump(census, "inlined_bindings");
            // The alias's own RHS (a bare identifier read) disappears with
            // it; its use record of the target is inside this RHS and is
            // filtered by `rhs_gone`.
        }
    }

    // ---- Full-laziness: level fixpoint FUSED with the float decision. ----
    // One outer-first pass in dependency (SCC) order: each binding's floor
    // is the max LANDED level of its effective free set — siblings and
    // outer-cluster references contribute where they ACTUALLY ENDED UP,
    // not their theoretical floor, so a dependent never floats above a
    // sibling whose own float was refused (shadow/chain/nodest). Every
    // refusal resets the binding to its home level before dependents read
    // it. `Plan.assigned_levels` publishes the landed levels for inner
    // clusters' cross-references.
    const assigned = try allocator.alloc(u16, n);
    for (graph.bindings, 0..) |*b, i| assigned[i] = b.home_level;
    if (self.let_float.full_lazy and self.let_float.named_floats) {
        for (order) |i| {
            const b = &graph.bindings[i];
            if (!keep[i] or !alive[i]) continue;
            if (b.kind != .plain or b.scc_recursive) continue;
            if (hasOpaque(b, facts[i]) or hasDynamicFree(b, facts[i])) continue;
            // Never float a surviving duplicable literal/alias/`builtins.*`
            // out of a lambda into a closure upvalue capture.
            if (b.leaf) |leaf| {
                const shape = ast.unwrapParens(effectiveNode(replacements, leaf));
                if (access.isLiteralContainerValue(self, shape) or
                    shape.tag == .identifier or
                    (!self.scoped_base and builtin_strictness.resolveBuiltinsAttrId(self.source, shape) != null and isUnshadowedBuiltinFree(b, facts[i], builtins_id)))
                {
                    continue;
                }
            }
            var lvl: u16 = 0;
            var mobile = true;
            for (b.free.items) |f| {
                // Skip same-cluster siblings already fully inlined away by
                // Pass A: their target's FreeName (if any) was folded into
                // `facts[i].extra_free`.
                if (f.class == .cluster and f.binding < n and rhs_gone[f.binding]) continue;
                const fl = freeLevel(unit, assigned, f) orelse {
                    mobile = false;
                    break;
                };
                if (fl > lvl) lvl = fl;
            }
            if (mobile) for (facts[i].extra_free.items) |f| {
                if (f.class == .cluster and f.binding < n and rhs_gone[f.binding]) continue;
                const fl = freeLevel(unit, assigned, f) orelse {
                    mobile = false;
                    break;
                };
                if (fl > lvl) lvl = fl;
            };
            if (!mobile or lvl >= b.home_level) continue; // stays home
            bump(census, "would_float_bindings");
            bumpBy(census, "would_float_levels", b.home_level - lvl);

            // Destination: ascend the enclosing-lambda chain to the lambda
            // D introducing level lvl+1 (chain levels are consecutive).
            // The wrap goes AROUND D (`let floated… in D`): a level-lvl
            // position in the parent scope, created once per closure
            // creation — this also realizes lvl == 0 (no lambda introduces
            // level 0, but every lambda has a parent expression context).
            const lambdas = graph.tables.lambdas.items;
            var path: [64]u32 = undefined;
            var depth: usize = 0;
            var cursor = graph.header_lambda;
            while (cursor != analysis.invalid_lambda and depth < path.len) {
                path[depth] = cursor;
                depth += 1;
                if (lambdas[cursor].level <= lvl + 1) break;
                cursor = lambdas[cursor].parent;
            }
            if (depth == 0 or depth == path.len or lambdas[path[depth - 1]].level != lvl + 1) {
                bump(census, "blocked_out_nodest");
                continue;
            }
            // Chain guard: wrapping AROUND a chain-inner lambda would turn
            // its parent's body into a let, splitting the uncurried chunk.
            // Clamp such floats DOWN to the chain's post-chain body (the
            // innermost chain member's body top) — still out of everything
            // below the chain.
            var pick: usize = depth - 1;
            var body_position = false;
            if (lambdas[path[pick]].chain_member and !self.let_float.chain_split) {
                body_position = true;
                while (pick > 0 and lambdas[path[pick - 1]].chain_member) pick -= 1;
                if (lambdas[path[pick]].level >= b.home_level) {
                    bump(census, "blocked_out_chain");
                    continue;
                }
            }
            const dest = lambdas[path[pick]];

            // Outward capture proof: no binder of any effective free name —
            // or of the binding's OWN name (its uses inside the cluster
            // must still reach the destination wrap) — may sit between the
            // destination's entry and the cluster header.
            var clear = !graph.tables.shadowedInWindowPub(b.name_id, dest.entry_mark, graph.header_log_len, graph.id);
            if (clear) for (b.free.items) |f| {
                if (f.class == .cluster and f.binding < n and rhs_gone[f.binding]) continue;
                if (graph.tables.shadowedInWindowPub(f.id, dest.entry_mark, graph.header_log_len, graph.id)) {
                    clear = false;
                    break;
                }
            };
            if (clear) for (facts[i].extra_free.items) |f| {
                if (f.class == .cluster and f.binding < n and rhs_gone[f.binding]) continue;
                if (graph.tables.shadowedInWindowPub(f.id, dest.entry_mark, graph.header_log_len, graph.id)) {
                    clear = false;
                    break;
                }
            };
            if (!clear) {
                bump(census, "blocked_out_shadow");
                continue;
            }
            // Inverse capture: hoisting grants this NAME new visibility
            // over the destination's whole body. Any mention of it in the
            // newly-covered region — before the cluster ([dest, header))
            // or after it ([end, ∞): later siblings still inside the
            // destination) — previously resolved elsewhere (outer binder,
            // or dynamically through `with`, which lexical resolution
            // outranks) and would silently re-resolve to the hoisted
            // binder. The cluster's own uses live in [header, end) and
            // are exactly what the float preserves.
            const name_text = self.intern.get(b.name_id);
            if (graph.tables.mentionedInWindow(self.source, name_text, b.name_id, dest.entry_mark, graph.header_log_len) or
                graph.tables.mentionedInWindow(self.source, name_text, b.name_id, graph.end_log_len, std.math.maxInt(u32)))
            {
                bump(census, "blocked_out_capture");
                continue;
            }

            const dest_map = if (body_position) state_lambda_wraps else state_lambda_outer_wraps;
            const gop = try dest_map.getOrPut(allocator, dest.node);
            if (!gop.found_existing) gop.value_ptr.* = .empty;

            // If this floating binding is a non-escaping static attrset literal,
            // scalar-replace it BEFORE floating so only its referenced keys
            // float out (no attrset allocation, no `attr_get`, no dead keys).
            var floated_scalar = false;
            if (b.leaf) |leaf| {
                const shape = ast.unwrapParens(effectiveNode(replacements, leaf));
                if (isStaticAttrShape(shape)) {
                    var live_fl: std.ArrayListUnmanaged(analysis.Use) = .empty;
                    defer live_fl.deinit(allocator);
                    for (use_lists[i].items) |ui| {
                        const use = uses.items[ui];
                        if (consumed.items[ui]) continue;
                        if (use.in_rhs_of != invalid_binding and rhs_gone[use.in_rhs_of]) continue;
                        try live_fl.append(allocator, use);
                    }
                    if (live_fl.items.len > 0) {
                        var synth: std.ArrayListUnmanaged(model.ExtraBinding) = .empty;
                        defer synth.deinit(allocator);
                        if (try tryScalarReplaceAttrSet(
                            self,
                            allocator,
                            i,
                            shape,
                            live_fl.items,
                            unit.state,
                            replacements,
                            &synth,
                        )) {
                            for (synth.items) |eb| try gop.value_ptr.append(allocator, eb.binding);
                            floated_scalar = true;
                        }
                    }
                }
            }
            if (!floated_scalar) {
                try gop.value_ptr.append(allocator, let_bindings[b.first_index]);
            }
            keep[i] = false;
            any_change = true;
            const landed: u16 = if (body_position) dest.level else dest.level - 1;
            assigned[i] = landed;
            bump(census, "floated_out");
            bumpBy(census, "floated_out_levels", b.home_level - landed);
        }
        for (graph.bindings, 0..) |*b, i| b.assigned_level = assigned[i];
    }

    // ---- Pass B: single-use sinking, branch-local floating, and
    // non-escaping static attrset scalar replacement. --------------------
    for (order) |i| {
        const binding = &graph.bindings[i];
        if (!keep[i] or !alive[i]) continue;
        if (binding.kind == .inherit_member) {
            // Sole-live `inherit (src) name;` single-use sinking: when only one
            // member of the inherit clause survives and it has a single
            // at-most-once use, sinking `src.name` eliminates both the hidden
            // source thunk and the `thunk_attr` projection thunk.
            const owner = graph.ownerFor(i);
            const owner_b = &graph.bindings[owner];
            if (binding.scc_recursive or owner_b.scc_recursive) continue;
            if (hasOpaque(owner_b, facts[owner])) {
                bump(census, "blocked_dynamic");
                continue;
            }
            if (inheritGroupKeptCount(graph, keep, binding.inherit_group) != 1) continue;
            var live: std.ArrayListUnmanaged(analysis.Use) = .empty;
            defer live.deinit(allocator);
            for (use_lists[i].items) |ui| {
                const use = uses.items[ui];
                if (consumed.items[ui]) continue;
                if (use.in_rhs_of != invalid_binding and rhs_gone[use.in_rhs_of]) continue;
                try live.append(allocator, use);
            }
            if (live.items.len != 1) continue;
            const use = live.items[0];
            // Non-owner members had their dependencies attributed to `owner`,
            // so restrict them to body uses where sinking cannot introduce a
            // new sibling-RHS cycle.
            if (i != owner and use.in_rhs_of != invalid_binding) continue;
            if (use.pinned or use.site == null) {
                bump(census, "blocked_pinned");
                continue;
            }
            if (use.mult == .many) {
                bump(census, "blocked_many");
                continue;
            }
            if (anyFreeShadowedAt(graph, owner_b, facts[owner], use.shadow_mark)) {
                bump(census, "blocked_shadow");
                continue;
            }
            if (hasDynamicFree(owner_b, facts[owner]) and graph.withCrossedAt(use.shadow_mark)) {
                bump(census, "blocked_dynamic");
                continue;
            }
            const raw_inherit = let_bindings[binding.first_index].expr;
            // `let_analysis` walked and recorded sunken replacements ONLY inside
            // the inherit group's owner (`owner_b`). When sinking a non-owner
            // sole-live member, stitch its attribute segment onto the owner's
            // walked source root so sunken outer bindings remain resolved.
            const inherit_expr: *const Node = blk: {
                if (i == owner) break :blk raw_inherit;
                const arena = rootAstArena(self) orelse continue;
                const cur = ast.unwrapParens(raw_inherit);
                const owner_unwrapped = ast.unwrapParens(let_bindings[owner_b.first_index].expr);
                if (cur.tag != .attr_path or owner_unwrapped.tag != .attr_path) continue;
                const rep = try arena.createNode(.attr_path, .{ .attr_path = .{
                    .root = owner_unwrapped.data.attr_path.root,
                    .segments = cur.data.attr_path.segments,
                } });
                rep.span = cur.span;
                break :blk rep;
            };
            try replacements.put(allocator, use.site.?, inherit_expr);
            keep[i] = false;
            any_change = true;
            replaced_any[i] = true;
            bump(census, "sunk_single_use");
            if (i != owner) {
                for (owner_b.free.items) |f| try addPlannerFree(allocator, &facts[i], binding, f);
                for (facts[owner].extra_free.items) |f| try addPlannerFree(allocator, &facts[i], binding, f);
                facts[i].has_opaque = facts[i].has_opaque or hasOpaque(owner_b, facts[owner]);
            }
            if (use.in_rhs_of != invalid_binding) {
                const target_facts = &facts[use.in_rhs_of];
                const target_b = &graph.bindings[use.in_rhs_of];
                for (owner_b.free.items) |f| try addPlannerFree(allocator, target_facts, target_b, f);
                for (facts[owner].extra_free.items) |f| try addPlannerFree(allocator, target_facts, target_b, f);
                target_facts.has_opaque = target_facts.has_opaque or hasOpaque(owner_b, facts[owner]);
            }
            continue;
        }
        if (binding.kind != .plain) continue;
        if (binding.scc_recursive) continue;
        // Elided (never-parsed) spans stay put; dynamic free names gate
        // per destination below (movement is fine while the with-chain is
        // unchanged between header and site).
        if (hasOpaque(binding, facts[i])) {
            bump(census, "blocked_dynamic");
            continue;
        }
        const leaf = binding.leaf.?;
        const shape = ast.unwrapParens(effectiveNode(replacements, leaf));
        const is_lambda = shape.tag == .lambda or shape.tag == .lambda_attrs;

        // Collect the binding's live use records.
        var live: std.ArrayListUnmanaged(analysis.Use) = .empty;
        defer live.deinit(allocator);
        for (use_lists[i].items) |ui| {
            const use = uses.items[ui];
            if (consumed.items[ui]) continue;
            if (use.in_rhs_of != invalid_binding and rhs_gone[use.in_rhs_of]) continue;
            try live.append(allocator, use);
        }
        if (live.items.len == 0) continue;

        // Single-use sinking. Lambda-valued bindings stay put: the
        // runtime-adaptive call path already eagerizes their call sites, so
        // sinking gains almost nothing — and it would erase the binding's
        // qualified chunk name, which error traces attribute frames by.
        if (live.items.len == 1 and !is_lambda) sink: {
            const use = live.items[0];
            if (use.pinned or use.site == null) {
                bump(census, "blocked_pinned");
                break :sink;
            }
            if (use.mult == .many) {
                bump(census, "blocked_many");
                break :sink;
            }
            if (anyFreeShadowedAt(graph, binding, facts[i], use.shadow_mark)) {
                bump(census, "blocked_shadow");
                break :sink;
            }
            if (hasDynamicFree(binding, facts[i]) and graph.withCrossedAt(use.shadow_mark)) {
                bump(census, "blocked_dynamic");
                break :sink;
            }
            try replacements.put(allocator, use.site.?, leaf);
            keep[i] = false;
            any_change = true;
            replaced_any[i] = true;
            bump(census, "sunk_single_use");
            // The RHS now lives inside the owner's region: fold its free
            // names into the owner so a later sink of the owner checks them.
            if (use.in_rhs_of != invalid_binding) {
                const owner_facts = &facts[use.in_rhs_of];
                const owner = &graph.bindings[use.in_rhs_of];
                for (binding.free.items) |f| try addPlannerFree(allocator, owner_facts, owner, f);
                for (facts[i].extra_free.items) |f| try addPlannerFree(allocator, owner_facts, owner, f);
                owner_facts.has_opaque = owner_facts.has_opaque or hasOpaque(binding, facts[i]);
            }
            continue;
        }

        // Branch-local floating: every live use under one if-branch (wrap
        // that branch in a synthetic let), or split exactly across the two
        // branches of one if (clone the wrap into both — dynamically
        // exclusive, so evaluation is never duplicated; code is, hence the
        // size gate). Lambda RHSes are fine here: the wrap is a real named
        // binding, so qualified chunk names survive.
        if (try floatTargets(allocator, graph, live.items)) |targets| float_blk: {
            var ok = true;
            for (targets.branches) |branch_id| {
                const branch = graph.tables.branches.items[branch_id];
                if (graph.branchMult(branch) == .many) {
                    bump(census, "blocked_many");
                    ok = false;
                    break;
                }
                if (anyFreeShadowedAt(graph, binding, facts[i], branch.shadow_mark)) {
                    bump(census, "blocked_shadow");
                    ok = false;
                    break;
                }
                if (hasDynamicFree(binding, facts[i]) and graph.withCrossedAt(branch.shadow_mark)) {
                    bump(census, "blocked_dynamic");
                    ok = false;
                    break;
                }
            }
            if (!ok) break :float_blk;
            if (targets.branches.len > 1) {
                const span_len = if (leaf.span) |s| s.len else clone_max_bytes + 1;
                if (span_len > clone_max_bytes) break :float_blk;
            }
            for (targets.branches) |branch_id| {
                const branch = graph.tables.branches.items[branch_id];
                const gop = try wraps.getOrPut(allocator, branch.node);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, let_bindings[binding.first_index]);
            }
            keep[i] = false;
            any_change = true;
            if (targets.branches.len > 1)
                bump(census, "floated_cloned")
            else
                bump(census, "floated_branch");
            continue;
        }

        // Non-escaping static attrset scalar replacement (projection elision):
        // when every live use of `s = { a = e1; b = e2; ... }` is a plain
        // static projection `s.k...` on a key present in the literal, replace
        // `s` with one unspellable synthetic binding per referenced key at
        // `s`'s slot position. Eliminates the attrset allocation, unused key
        // thunks, and every `attr_get` while preserving exact call-by-need
        // sharing (including inside `many` regions) and lexical scope.
        if (isStaticAttrShape(shape)) {
            if (try tryScalarReplaceAttrSet(
                self,
                allocator,
                i,
                shape,
                live.items,
                unit.state,
                replacements,
                &extra_bindings,
            )) {
                keep[i] = false;
                any_change = true;
                continue;
            }
        }
    }

    // Freeze the planner facts as the binding's exported effective-free
    // delta (base frees live on in the graph); inner clusters and later
    // unified-rebuild passes read them through the plan.
    const extra_out = try allocator.alloc([]const analysis.FreeName, n);
    for (facts, 0..) |*f, i| extra_out[i] = try f.extra_free.toOwnedSlice(allocator);

    return .{
        .keep = keep,
        .replaced_any = replaced_any,
        .extra_free = extra_out,
        .assigned_levels = assigned,
        .extra_bindings = try extra_bindings.toOwnedSlice(allocator),
        .any_change = any_change,
    };
}

/// Source-size ceiling for cloning a binding's RHS into both arms of an if.
const clone_max_bytes: u32 = 160;

const PlannerFacts = struct {
    extra_free: std.ArrayListUnmanaged(analysis.FreeName) = .empty,
    has_dynamic_free: bool = false,
    has_opaque: bool = false,
};

fn lookupFreeById(binding: *const analysis.Binding, facts: PlannerFacts, id: InternId) ?analysis.FreeName {
    for (binding.free.items) |f| {
        if (f.id == id) return f;
    }
    for (facts.extra_free.items) |f| {
        if (f.id == id) return f;
    }
    return null;
}

fn addPlannerFree(
    allocator: std.mem.Allocator,
    facts: *PlannerFacts,
    binding: *const analysis.Binding,
    name: analysis.FreeName,
) !void {
    for (binding.free.items) |existing| {
        if (existing.id == name.id) return;
    }
    for (facts.extra_free.items) |existing| {
        if (existing.id == name.id) return;
    }
    try facts.extra_free.append(allocator, name);
    if (name.class == .dynamic) facts.has_dynamic_free = true;
}

fn hasDynamicFree(binding: *const analysis.Binding, facts: PlannerFacts) bool {
    return binding.has_dynamic_free or facts.has_dynamic_free;
}

fn hasOpaque(binding: *const analysis.Binding, facts: PlannerFacts) bool {
    return binding.has_opaque or facts.has_opaque;
}

fn anyFreeShadowedAt(
    graph: *const analysis.Graph,
    binding: *const analysis.Binding,
    facts: PlannerFacts,
    mark: u32,
) bool {
    for (binding.free.items) |f| {
        if (graph.shadowedAt(f.id, mark)) return true;
    }
    for (facts.extra_free.items) |f| {
        if (graph.shadowedAt(f.id, mark)) return true;
    }
    return false;
}

/// Re-frame a free name folded in from an ENCLOSING cluster `src` (walk-
/// local id): its `.cluster` entries are siblings of THAT graph, so they
/// become cross-cluster `.lexical` links here; everything else passes
/// through (already position-independent).
fn normalizeForeignFree(f: analysis.FreeName, src: u32) analysis.FreeName {
    if (f.class != .cluster) return f;
    return .{
        .id = f.id,
        .class = .lexical,
        .binding = f.binding,
        .src_cluster = src,
        .level = f.level,
    };
}

/// The Lévy level a free name's binder resolves at, following sibling and
/// cross-cluster bindings to their POST-fixpoint assigned levels. Null =
/// immobile (dynamic resolution).
fn freeLevel(
    unit: UnitCtx,
    assigned: []const u16,
    f: analysis.FreeName,
) ?u16 {
    return switch (f.class) {
        .builtin => 0,
        .dynamic => null,
        // Same-cluster sibling. Planner-fact entries without a resolvable
        // binding (alias-target folds) conservatively pin: level unknown.
        .cluster => if (f.binding < assigned.len) assigned[f.binding] else null,
        .lexical => blk: {
            if (f.src_cluster != analysis.invalid_cluster) {
                const outer = unit.walk_clusters[f.src_cluster];
                if (unit.state.overlays.get(outer.head)) |o|
                    if (o.plan) |*p| break :blk p.assigned_levels[f.binding];
                break :blk outer.graph.bindings[f.binding].assigned_level;
            }
            break :blk f.level;
        },
    };
}

const FloatTargets = struct { branches: []const u32 };

/// The wrap target(s) for a multi-use float: the deepest branch common to
/// all live uses, or — when the chains diverge exactly at one `if` with
/// every use inside one of its two branches — both branches of that if.
/// Null when some use lies outside any common branch.
fn floatTargets(
    allocator: std.mem.Allocator,
    graph: *const analysis.Graph,
    live: []const analysis.Use,
) !?FloatTargets {
    std.debug.assert(live.len > 0);
    if (live[0].branch == analysis.invalid_branch) return null;
    var common = try graph.branchChain(allocator, live[0].branch);
    for (live[1..]) |use| {
        if (use.branch == analysis.invalid_branch) return null;
        const chain = try graph.branchChain(allocator, use.branch);
        defer allocator.free(chain);
        var k: usize = 0;
        while (k < common.len and k < chain.len and common[k] == chain[k]) : (k += 1) {}
        common = common[0..k];
    }
    if (common.len > 0) {
        const branches = try allocator.alloc(u32, 1);
        branches[0] = common[common.len - 1];
        return .{ .branches = branches };
    }

    // No common branch: try the clone case — every chain must start at one
    // of the two branches of a single if node.
    var then_branch: ?u32 = null;
    var else_branch: ?u32 = null;
    var if_node: ?*const Node = null;
    for (live) |use| {
        const chain = try graph.branchChain(allocator, use.branch);
        defer allocator.free(chain);
        if (chain.len == 0) return null;
        const top = graph.tables.branches.items[chain[0]];
        if (if_node == null) if_node = top.if_node;
        if (top.if_node != if_node.?) return null;
        if (top.is_then) then_branch = chain[0] else else_branch = chain[0];
    }
    if (then_branch == null or else_branch == null) return null;
    const branches = try allocator.alloc(u32, 2);
    branches[0] = then_branch.?;
    branches[1] = else_branch.?;
    return .{ .branches = branches };
}

/// Group-aware liveness fixpoint: a binding is live when the body (or a
/// pinned mention in a live region) reaches it through live sibling RHSes.
/// Inherit clauses count as one unit — the shared source expression is
/// walked once but keeps its names alive for every member of the clause.
fn computeLiveness(allocator: std.mem.Allocator, graph: *const analysis.Graph) ![]bool {
    const n = graph.bindings.len;
    const alive = try allocator.alloc(bool, n);
    @memset(alive, false);

    const activated = try allocator.alloc(bool, n);
    @memset(activated, false);
    var work: std.ArrayListUnmanaged(BindingId) = .empty;
    for (graph.root_dependencies) |binding| {
        if (alive[binding]) continue;
        alive[binding] = true;
        try work.append(allocator, binding);
    }

    var next: usize = 0;
    while (next < work.items.len) : (next += 1) {
        const owner = graph.ownerFor(work.items[next]);
        if (activated[owner]) continue;
        activated[owner] = true;
        for (graph.dependencies(owner)) |binding| {
            if (alive[binding]) continue;
            alive[binding] = true;
            try work.append(allocator, binding);
        }
    }
    return alive;
}

/// Binding indices in ascending SCC order (stable within an SCC).
fn sccOrder(allocator: std.mem.Allocator, graph: *const analysis.Graph) ![]u32 {
    const order = try allocator.alloc(u32, graph.bindings.len);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.mem.sort(u32, order, graph, struct {
        fn lessThan(g: *const analysis.Graph, a: u32, b: u32) bool {
            if (g.bindings[a].scc != g.bindings[b].scc)
                return g.bindings[a].scc < g.bindings[b].scc;
            return a < b;
        }
    }.lessThan);
    return order;
}

fn effectiveNode(
    replacements: *const std.AutoHashMapUnmanaged(*const Node, *const Node),
    node: *const Node,
) *const Node {
    var cur = node;
    while (replacements.get(cur)) |r| cur = r;
    return cur;
}

/// A fresh shallow copy of a duplicable replacement (identifier/literal
/// atom), one per site: replacement subtrees must stay pointer-unique so a
/// nested let's node-keyed decisions never conflate two occurrences. The
/// copy keeps the ORIGINAL use site's span, so stack traces and the
/// debugger still point at the place the value is consumed.
fn freshCopy(self: *Compiler, site: *const Node, template: *const Node) !*const Node {
    const arena = rootAstArena(self).?;
    const node = try arena.createNode(template.tag, template.data);
    node.span = site.span;
    return node;
}

/// Fresh pointer-unique copy of `builtins.<name>` (both the `.attr_path` and
/// its `.identifier` root), preserving `site.span` for diagnostics.
fn freshBuiltinsAttrCopy(self: *Compiler, site: *const Node, template: *const Node) !*const Node {
    const arena = rootAstArena(self).?;
    const ap = template.data.attr_path;
    const root_src = ast.unwrapParens(ap.root);
    const root = try arena.createNode(.identifier, root_src.data);
    root.span = site.span;
    const node = try arena.createNode(.attr_path, .{
        .attr_path = .{
            .root = root,
            .segments = ap.segments,
        },
    });
    node.span = site.span;
    return node;
}

/// True iff `builtins_id` resolves strictly as `.builtin` (never lexically
/// shadowed by an enclosing cluster/lambda/compiler scope or `scopedImport`)
/// in `binding`'s effective free set.
fn isUnshadowedBuiltinFree(binding: *const analysis.Binding, facts: PlannerFacts, builtins_id: InternId) bool {
    var saw_builtin = false;
    for (binding.free.items) |f| {
        if (f.id == builtins_id) {
            if (f.class != .builtin) return false;
            saw_builtin = true;
        }
    }
    for (facts.extra_free.items) |f| {
        if (f.id == builtins_id) {
            if (f.class != .builtin) return false;
            saw_builtin = true;
        }
    }
    return saw_builtin;
}

fn inheritGroupKeptCount(graph: *const analysis.Graph, keep: []const bool, group: u32) u32 {
    var count: u32 = 0;
    for (graph.bindings, keep) |b, k| {
        if (k and b.kind == .inherit_member and b.inherit_group == group) count += 1;
    }
    return count;
}

fn isStaticAttrShape(node: *const Node) bool {
    return node.tag == .attr_set or (node.tag == .binary_op and node.data.binary.op == .update);
}

fn collectStaticAttrKeys(
    self: *Compiler,
    allocator: std.mem.Allocator,
    node_raw: *const Node,
    replacements: *const std.AutoHashMapUnmanaged(*const Node, *const Node),
    key_exprs: *std.AutoHashMapUnmanaged(InternId, *const Node),
) !bool {
    const node = ast.unwrapParens(effectiveNode(replacements, node_raw));
    switch (node.tag) {
        .attr_set => {
            const set = node.data.attr_set;
            if (!try access.literalSetHasSimpleStaticShape(self, set)) return false;
            for (set.entries) |entry| {
                // `inherit (src) a b;` entries inside an attrset share one lazy
                // evaluation of `src`; splitting keys into independent let
                // bindings would evaluate `src` once per referenced key.
                if (entry.inherit_group != 0) return false;
            }
            for (set.entries) |entry| {
                const key_id = try attr_names.intern(self, entry.path[0]);
                try key_exprs.put(allocator, key_id, entry.expr);
            }
            return true;
        },
        .binary_op => {
            if (node.data.binary.op != .update) return false;
            if (!try collectStaticAttrKeys(self, allocator, node.data.binary.left, replacements, key_exprs)) return false;
            return collectStaticAttrKeys(self, allocator, node.data.binary.right, replacements, key_exprs);
        },
        else => return false,
    }
}

/// Scalar-replace a non-escaping static attrset binding `s = { k = e; ... }`
/// (or static literal `//` chain `{ ... } // { ... }`) when every live use of
/// `s` is a plain static projection (`s.k...`, `s.k... or def`, or `s ? k...`).
/// Emits one synthetic `\x00pr.<n>` binding per distinct referenced key at
/// `origin_group` and rewrites every projection site.
fn tryScalarReplaceAttrSet(
    self: *Compiler,
    allocator: std.mem.Allocator,
    origin_group: u32,
    shape: *const Node,
    live: []const analysis.Use,
    state: *model.UnitState,
    replacements: *std.AutoHashMapUnmanaged(*const Node, *const Node),
    extra_bindings: *std.ArrayListUnmanaged(model.ExtraBinding),
) !bool {
    var key_exprs: std.AutoHashMapUnmanaged(InternId, *const Node) = .empty;
    defer key_exprs.deinit(allocator);
    if (!try collectStaticAttrKeys(self, allocator, shape, replacements, &key_exprs)) return false;

    // Validate EVERY live use before mutating `replacements` or `extra_bindings`.
    for (live) |use| {
        if (use.pinned or use.site == null) return false;
        const proj = use.attr_path_site orelse return false;
        if (replacements.contains(proj)) return false;
        switch (proj.tag) {
            .attr_path => {
                const ap = proj.data.attr_path;
                if (ap.segments.len == 0) return false;
                if (attr_names.hasInterpolation(self, ap.segments[0])) return false;
                if (effectiveNode(replacements, ast.unwrapParens(ap.root)) != use.site.?) return false;
                const key_id = try attr_names.intern(self, ap.segments[0]);
                if (!key_exprs.contains(key_id)) return false;
            },
            .attr_or => {
                const ap_node = ast.unwrapParens(proj.data.attr_or.attr_path);
                if (ap_node.tag != .attr_path or ap_node.data.attr_path.segments.len == 0) return false;
                const ap = ap_node.data.attr_path;
                if (attr_names.hasInterpolation(self, ap.segments[0])) return false;
                if (effectiveNode(replacements, ast.unwrapParens(ap.root)) != use.site.?) return false;
            },
            .has_attr => {
                const ha = proj.data.has_attr;
                if (ha.segments.len == 0) return false;
                if (attr_names.hasInterpolation(self, ha.segments[0])) return false;
                if (effectiveNode(replacements, ast.unwrapParens(ha.root)) != use.site.?) return false;
            },
            else => return false,
        }
    }

    const arena = rootAstArena(self) orelse return false;
    var key_to_atom: std.AutoHashMapUnmanaged(InternId, Node.Atom) = .empty;
    defer key_to_atom.deinit(allocator);

    const getOrEmitKey = struct {
        fn run(
            c: *Compiler,
            alloc: std.mem.Allocator,
            ast_arena: *ast.AstArena,
            st: *model.UnitState,
            orig_group: u32,
            k_exprs: *const std.AutoHashMapUnmanaged(InternId, *const Node),
            k_atoms: *std.AutoHashMapUnmanaged(InternId, Node.Atom),
            extras: *std.ArrayListUnmanaged(model.ExtraBinding),
            key_id: InternId,
        ) !Node.Atom {
            const gop = try k_atoms.getOrPut(alloc, key_id);
            if (!gop.found_existing) {
                var buf: [24]u8 = undefined;
                const synth_name = std.fmt.bufPrint(&buf, "\x00pr.{d}", .{st.synth_counter}) catch unreachable;
                st.synth_counter += 1;
                const synth_id = try c.intern.intern(synth_name);
                const atom = Node.Atom{ .offset = @intCast(synth_id), .len = 0 };
                const path = try ast_arena.allocSlice(Node.Atom, 1);
                path[0] = atom;
                try extras.append(alloc, .{
                    .origin_group = orig_group,
                    .binding = .{
                        .name_offset = atom.offset,
                        .name_len = 0,
                        .path = path,
                        .expr = @constCast(k_exprs.get(key_id).?),
                    },
                });
                gop.value_ptr.* = atom;
            }
            return gop.value_ptr.*;
        }
    }.run;

    for (live) |use| {
        const proj = use.attr_path_site.?;
        switch (proj.tag) {
            .attr_path => {
                const ap = proj.data.attr_path;
                const key_id = try attr_names.intern(self, ap.segments[0]);
                const atom = try getOrEmitKey(self, allocator, arena, state, origin_group, &key_exprs, &key_to_atom, extra_bindings, key_id);
                const ident = try arena.createNode(.identifier, .{ .atom = atom });
                ident.span = proj.span;
                if (ap.segments.len == 1) {
                    try replacements.put(allocator, proj, ident);
                } else {
                    const new_ap = try arena.createNode(.attr_path, .{
                        .attr_path = .{
                            .root = ident,
                            .segments = ap.segments[1..],
                        },
                    });
                    new_ap.span = proj.span;
                    try replacements.put(allocator, proj, new_ap);
                }
            },
            .attr_or => {
                const ao = proj.data.attr_or;
                const ap = ast.unwrapParens(ao.attr_path).data.attr_path;
                const key_id = try attr_names.intern(self, ap.segments[0]);
                if (key_exprs.contains(key_id)) {
                    const atom = try getOrEmitKey(self, allocator, arena, state, origin_group, &key_exprs, &key_to_atom, extra_bindings, key_id);
                    const ident = try arena.createNode(.identifier, .{ .atom = atom });
                    ident.span = proj.span;
                    if (ap.segments.len == 1) {
                        try replacements.put(allocator, proj, ident);
                    } else {
                        const new_ap = try arena.createNode(.attr_path, .{
                            .attr_path = .{
                                .root = ident,
                                .segments = ap.segments[1..],
                            },
                        });
                        new_ap.span = proj.span;
                        const new_or = try arena.createNode(.attr_or, .{
                            .attr_or = .{
                                .attr_path = new_ap,
                                .default = ao.default,
                            },
                        });
                        new_or.span = proj.span;
                        try replacements.put(allocator, proj, new_or);
                    }
                } else {
                    try replacements.put(allocator, proj, ao.default);
                }
            },
            .has_attr => {
                const ha = proj.data.has_attr;
                const key_id = try attr_names.intern(self, ha.segments[0]);
                if (key_exprs.contains(key_id)) {
                    if (ha.segments.len == 1) {
                        // `{ k = {}; } ? k` folds to `push_true` immune to
                        // `let true = ...` shadowing or `scopedImport`.
                        const empty = try arena.createNode(.attr_set, .{ .attr_set = .{ .entries = &.{}, .recursive = false } });
                        empty.span = proj.span;
                        const entries = try arena.allocSlice(Node.AttrSetEntry, 1);
                        entries[0] = .{ .path = ha.segments[0..1], .expr = empty };
                        const singleton = try arena.createNode(.attr_set, .{ .attr_set = .{ .entries = entries, .recursive = false } });
                        singleton.span = proj.span;
                        const const_true = try arena.createNode(.has_attr, .{
                            .has_attr = .{ .root = singleton, .segments = ha.segments[0..1] },
                        });
                        const_true.span = proj.span;
                        try replacements.put(allocator, proj, const_true);
                    } else {
                        const atom = try getOrEmitKey(self, allocator, arena, state, origin_group, &key_exprs, &key_to_atom, extra_bindings, key_id);
                        const ident = try arena.createNode(.identifier, .{ .atom = atom });
                        ident.span = proj.span;
                        const new_ha = try arena.createNode(.has_attr, .{
                            .has_attr = .{ .root = ident, .segments = ha.segments[1..] },
                        });
                        new_ha.span = proj.span;
                        try replacements.put(allocator, proj, new_ha);
                    }
                } else {
                    // `{} ? k` folds to `push_false` immune to shadowing.
                    const empty = try arena.createNode(.attr_set, .{ .attr_set = .{ .entries = &.{}, .recursive = false } });
                    empty.span = proj.span;
                    const const_false = try arena.createNode(.has_attr, .{
                        .has_attr = .{ .root = empty, .segments = ha.segments[0..1] },
                    });
                    const_false.span = proj.span;
                    try replacements.put(allocator, proj, const_false);
                }
            },
            else => unreachable,
        }
    }
    return true;
}
