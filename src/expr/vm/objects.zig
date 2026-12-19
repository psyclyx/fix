//! Data-structure builders: attrset and list literal construction from stack
//! operands, the `//` update merge (lazy layered + strict recursive), and list
//! concatenation.
const std = @import("std");
const vm_mod = @import("context.zig");
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const heap_mod = @import("runtime").heap;
const shapes_mod = @import("runtime").shapes;

const force = @import("force.zig");
const stack = @import("stack.zig");
const trace = @import("trace.zig");
const vm_strings = @import("strings.zig");
const prof = @import("../probe.zig").prof;
const prof_census = @import("../probe.zig").prof_census;
const prof_math = @import("../probe.zig").prof_math;

const VM = vm_mod.VM;

// ---- data structure builders ----

pub fn buildAttrs(self: *VM, count: u16) !void {
    const value_count: u32 = @as(u32, count) * 2;
    const start = self.sp - value_count;
    // Dynamic keys are arbitrary string values; a heap-string key interns
    // here — names are id-keyed. In place: the slot keeps rooting the
    // value across the intern.
    var i: u32 = 0;
    while (i < value_count) : (i += 2) {
        const key = self.stack[start + i];
        try vm_strings.rejectContext(self, key);
        if (key.isHeapString())
            self.stack[start + i] = Value.string(try vm_strings.stringNameId(self, key));
    }
    const id = try self.heap.addAttrsFromStackPairs(self.stack[start..self.sp]);
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_math.shapes.created_dynamic_lit, 1);
        prof_census.ctxInc(&prof_math.shapes.entries_dynamic_lit, count);
    }
    self.sp = start;
    try stack.push(self, Value.attrs(id));
}

/// `attrs_new_dyn_pos`: one dynamic-key pair whose entry keeps `pos` for
/// `unsafeGetAttrPos`. A null key gives `{ }`.
pub fn buildDynamicAttr(self: *VM, pos: heap_mod.SourcePos) !void {
    const start = self.sp - 2;
    const key = self.stack[start];
    try vm_strings.rejectContext(self, key);
    if (key.isHeapString()) self.stack[start] = Value.string(try vm_strings.stringNameId(self, key));
    var position = [_]heap_mod.AttrPosEntry{.{ .name = undefined, .pos = pos }};
    const keyed = self.stack[start].kind() == .string;
    if (keyed) position[0].name = self.stack[start].asInternId();
    const id = try self.heap.addAttrsFromStackPairsSorted(self.stack[start..self.sp], if (keyed) &position else &.{});
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_math.shapes.created_dynamic_lit, 1);
        prof_census.ctxInc(&prof_math.shapes.entries_dynamic_lit, 1);
    }
    self.sp = start;
    try stack.push(self, Value.attrs(id));
}

inline fn lookupOrBuildMergePlan(self: *VM, left_shape: types.ShapeId, right_shape: types.ShapeId) !?u32 {
    if (self.heap.lookupMergePlanL1(left_shape, right_shape)) |plan_id| return plan_id;
    return lookupOrBuildMergePlanCold(self, left_shape, right_shape);
}

noinline fn lookupOrBuildMergePlanCold(self: *VM, left_shape: types.ShapeId, right_shape: types.ShapeId) !?u32 {
    const plan_id = (try self.heap.shapes.getOrBuildMergePlan(self.heap.allocator, left_shape, right_shape)) orelse return null;
    self.heap.storeMergePlanL1(left_shape, right_shape, plan_id);
    return plan_id;
}

/// `attrs_new_named*`: entries are compile-time sorted by interned name and
/// duplicate-free — skip the construction sort and look up the canonical shape
/// via the per-worker L1 cache (zero atomics, zero `ShapeTable.entries` chase).
pub fn buildAttrsNamedSorted(
    self: *VM,
    chunk_id: types.ChunkId,
    ip: u32,
    names: []const u32,
    count: u16,
    positions: heap_mod.AttrPositions,
) !void {
    const start = self.sp - count;
    const values = self.stack[start..self.sp];
    const id = if (count == 0)
        try self.heap.addAttrsFromValuesSorted(names, values, positions)
    else if (self.heap.lookupSiteL1(chunk_id, ip)) |hit|
        try self.heap.addShapedAttrsDirect(hit.shape_id, hit.names_segment, hit.names_offset, values, positions)
    else
        try buildAttrsNamedSortedCold(self, chunk_id, ip, names, values, positions);
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_math.shapes.created_static_named, 1);
        prof_census.ctxInc(&prof_math.shapes.entries_static_named, count);
    }
    self.sp = start;
    try stack.push(self, Value.attrs(id));
}

noinline fn buildAttrsNamedSortedCold(
    self: *VM,
    chunk_id: types.ChunkId,
    ip: u32,
    names: []const u32,
    values: []const Value,
    positions: heap_mod.AttrPositions,
) !types.ObjectId {
    const sid: types.ShapeId = if (self.heap.shapes.lookupSite(chunk_id, ip)) |hit|
        hit.shape_id
    else blk: {
        const id = try self.heap.shapes.intern(self.heap.allocator, names);
        try self.heap.shapes.insertSite(self.heap.allocator, chunk_id, ip, id, .identity, 0);
        break :blk id;
    };
    const se = self.heap.shapes.entry(sid);
    self.heap.storeSiteL1(chunk_id, ip, sid, se.names_segment, se.names_offset, .identity, 0);
    return self.heap.addShapedAttrsDirect(sid, se.names_segment, se.names_offset, values, positions);
}

/// Unsorted twin of `buildAttrsNamedSorted`, dispatched by the
/// `attrs_new_named`/`attrs_new_named_pos` ops the persistent chunk cache
/// rewrites `_srt` sites to when intern-id remapping breaks their baked
/// name order (see `bytecode/chunk/cache.zig`). Computes and caches the
/// canonical shape + scatter permutation once per process so warm chunk-cache
/// runs keep full shape sharing and never re-sort or re-hash repeated sites.
pub fn buildAttrsNamed(
    self: *VM,
    chunk_id: types.ChunkId,
    ip: u32,
    names: []const u32,
    count: u16,
    positions: heap_mod.AttrPositions,
) !void {
    const start = self.sp - count;
    const values = self.stack[start..self.sp];
    const id = if (count == 0)
        try self.heap.addAttrsFromValues(names, values, positions)
    else if (self.heap.lookupSiteL1(chunk_id, ip)) |hit| switch (hit.kind) {
        .identity => try self.heap.addShapedAttrsDirect(hit.shape_id, hit.names_segment, hit.names_offset, values, positions),
        .inline_perm => try self.heap.addShapedAttrsInlinePermDirect(hit.shape_id, hit.names_segment, hit.names_offset, values, hit.payload, positions),
        .external_perm => try self.heap.addShapedAttrsPermutedDirect(hit.shape_id, hit.names_segment, hit.names_offset, values, self.heap.shapes.sitePermSlice(hit.payload), positions),
    } else try buildAttrsNamedCold(self, chunk_id, ip, names, values, positions);
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_math.shapes.created_static_named, 1);
        prof_census.ctxInc(&prof_math.shapes.entries_static_named, count);
    }
    self.sp = start;
    try stack.push(self, Value.attrs(id));
}

noinline fn buildAttrsNamedCold(
    self: *VM,
    chunk_id: types.ChunkId,
    ip: u32,
    names: []const u32,
    values: []const Value,
    positions: heap_mod.AttrPositions,
) !types.ObjectId {
    if (self.heap.shapes.lookupSite(chunk_id, ip)) |hit| {
        const se = self.heap.shapes.entry(hit.shape_id);
        self.heap.storeSiteL1(chunk_id, ip, hit.shape_id, se.names_segment, se.names_offset, hit.kind, hit.payload);
        return switch (hit.kind) {
            .identity => self.heap.addShapedAttrsDirect(hit.shape_id, se.names_segment, se.names_offset, values, positions),
            .inline_perm => self.heap.addShapedAttrsInlinePermDirect(hit.shape_id, se.names_segment, se.names_offset, values, hit.payload, positions),
            .external_perm => self.heap.addShapedAttrsPermutedDirect(hit.shape_id, se.names_segment, se.names_offset, values, self.heap.shapes.sitePermSlice(hit.payload), positions),
        };
    }

    const n = names.len;
    var stack_perm: [64]u16 = undefined;
    var stack_names: [64]u32 = undefined;
    const perm = if (n <= stack_perm.len) stack_perm[0..n] else try self.allocator.alloc(u16, n);
    defer if (n > stack_perm.len) self.allocator.free(perm);
    const sorted_names = if (n <= stack_names.len) stack_names[0..n] else try self.allocator.alloc(u32, n);
    defer if (n > stack_names.len) self.allocator.free(sorted_names);

    for (perm, 0..) |*p, i| p.* = @intCast(i);
    if (n <= 24) {
        var a: usize = 1;
        while (a < n) : (a += 1) {
            const key_idx = perm[a];
            const key_name = names[key_idx];
            var b: usize = a;
            while (b > 0 and names[perm[b - 1]] > key_name) : (b -= 1) {
                perm[b] = perm[b - 1];
            }
            perm[b] = key_idx;
        }
    } else {
        std.mem.sortUnstable(u16, perm, names, struct {
            fn lt(ctx: []const u32, a: u16, b: u16) bool {
                return ctx[a] < ctx[b];
            }
        }.lt);
    }

    var is_identity = true;
    for (perm, 0..) |src_idx, k| {
        if (src_idx != k) is_identity = false;
        sorted_names[k] = names[src_idx];
        if (k > 0 and sorted_names[k - 1] == sorted_names[k]) {
            return self.heap.addAttrsFromValues(names, values, positions);
        }
    }

    const sid = try self.heap.shapes.intern(self.heap.allocator, sorted_names);
    const se = self.heap.shapes.entry(sid);
    if (is_identity) {
        try self.heap.shapes.insertSite(self.heap.allocator, chunk_id, ip, sid, .identity, 0);
        self.heap.storeSiteL1(chunk_id, ip, sid, se.names_segment, se.names_offset, .identity, 0);
        return self.heap.addShapedAttrsDirect(sid, se.names_segment, se.names_offset, values, positions);
    }
    if (n <= 8) {
        const packed_perm = shapes_mod.packInlinePerm(perm);
        try self.heap.shapes.insertSite(self.heap.allocator, chunk_id, ip, sid, .inline_perm, packed_perm);
        self.heap.storeSiteL1(chunk_id, ip, sid, se.names_segment, se.names_offset, .inline_perm, packed_perm);
        return self.heap.addShapedAttrsInlinePermDirect(sid, se.names_segment, se.names_offset, values, packed_perm, positions);
    }

    const perm_idx = try self.heap.shapes.addSitePerm(self.heap.allocator, perm);
    try self.heap.shapes.insertSite(self.heap.allocator, chunk_id, ip, sid, .external_perm, perm_idx);
    self.heap.storeSiteL1(chunk_id, ip, sid, se.names_segment, se.names_offset, .external_perm, perm_idx);
    return self.heap.addShapedAttrsPermutedDirect(sid, se.names_segment, se.names_offset, values, perm, positions);
}

pub fn buildAttrsSorted(self: *VM, count: u16, positions: []const heap_mod.AttrPosEntry) !void {
    const value_count: u32 = @as(u32, count) * 2;
    const start = self.sp - value_count;
    const id = try self.heap.addAttrsFromStackPairsSorted(self.stack[start..self.sp], positions);
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_math.shapes.created_static_named, 1);
        prof_census.ctxInc(&prof_math.shapes.entries_static_named, count);
    }
    self.sp = start;
    try stack.push(self, Value.attrs(id));
}

pub fn buildList(self: *VM, count: u16) !void {
    const start = self.sp - count;
    const id = try self.heap.addList(self.stack[start..self.sp]);
    self.sp = start;
    try stack.push(self, Value.list(id));
}

pub fn mergeAttrs(self: *VM, left: Value, right: Value) !Value {
    if (!left.isAttrs()) return trace.typeErrorExpected(self, "attrs", left);
    if (!right.isAttrs()) return trace.typeErrorExpected(self, "attrs", right);
    const left_id = left.asObjectId();
    const right_id = right.asObjectId();
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.merge_ops.merge_calls, 1);
        const l = self.heap.get(left_id);
        const r = self.heap.get(right_id);
        const l_empty = heap_mod.ObjectHeap.isFlatAttrs(l) and heap_mod.ObjectHeap.flatAttrsLen(l) == 0;
        const r_empty = heap_mod.ObjectHeap.isFlatAttrs(r) and heap_mod.ObjectHeap.flatAttrsLen(r) == 0;
        if (left_id == right_id) {
            prof_census.ctxInc(&prof_census.merge_ops.merge_same_id, 1);
            if (!l_empty) prof_census.ctxInc(&prof_census.merge_ops.merge_same_id_nonempty, 1);
        }
        if (l_empty) prof_census.ctxInc(&prof_census.merge_ops.merge_empty_left, 1);
        if (r_empty) prof_census.ctxInc(&prof_census.merge_ops.merge_empty_right, 1);
    }
    // Idempotence: `A // A == A` (same entries, values, and positions).
    if (left_id == right_id) return left;
    // Fast path: two small shaped attrsets use the per-worker L1 MergePlan cache
    // directly with zero locks, zero `names` copy, and zero key comparisons.
    const l_obj = self.heap.get(left_id);
    const r_obj = self.heap.get(right_id);
    if (l_obj.tag() == .shaped_attrs and r_obj.tag() == .shaped_attrs and
        l_obj.shaped_attrs.range_len > 0 and r_obj.shaped_attrs.range_len > 0 and
        l_obj.shaped_attrs.range_len < heap_mod.merge_layer_min_size and
        r_obj.shaped_attrs.range_len < heap_mod.merge_layer_min_size)
    {
        if (try lookupOrBuildMergePlan(self, l_obj.shaped_attrs.shape_id, r_obj.shaped_attrs.shape_id)) |plan_id| {
            return Value.attrs(try self.heap.addMergedShapedAttrs(left_id, right_id, plan_id));
        }
    }
    return Value.attrs(try self.heap.mergeAttrsLayered(left_id, right_id));
}

pub fn mergeAttrsStrict(self: *VM, left: Value, right: Value) !Value {
    if (!left.isAttrs()) return trace.typeErrorExpected(self, "attrs", left);
    if (!right.isAttrs()) return trace.typeErrorExpected(self, "attrs", right);
    const left_id = left.asObjectId();
    const right_id = right.asObjectId();
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.merge_ops.strict_calls, 1);
        if (left_id == right_id) prof_census.ctxInc(&prof_census.merge_ops.strict_same_id, 1);
        const l = self.heap.get(left_id);
        const r = self.heap.get(right_id);
        const l_empty = heap_mod.ObjectHeap.isFlatAttrs(l) and heap_mod.ObjectHeap.flatAttrsLen(l) == 0;
        const r_empty = heap_mod.ObjectHeap.isFlatAttrs(r) and heap_mod.ObjectHeap.flatAttrsLen(r) == 0;
        if (l_empty) {
            prof_census.ctxInc(&prof_census.merge_ops.strict_empty_left, 1);
            if (!r_empty and heap_mod.ObjectHeap.isFlatAttrs(r)) prof_census.ctxInc(&prof_census.merge_ops.strict_empty_entries_skipped, heap_mod.ObjectHeap.flatAttrsLen(r));
        }
        if (r_empty) {
            prof_census.ctxInc(&prof_census.merge_ops.strict_empty_right, 1);
            if (!l_empty and heap_mod.ObjectHeap.isFlatAttrs(l)) prof_census.ctxInc(&prof_census.merge_ops.strict_empty_entries_skipped, heap_mod.ObjectHeap.flatAttrsLen(l));
        }
    }
    return Value.attrs(try mergeAttrLiteralObjects(self, left_id, right_id));
}

pub fn mergeAttrLiteralObjects(self: *VM, left_id: types.ObjectId, right_id: types.ObjectId) anyerror!types.ObjectId {
    // Monoid empty identity: `{} //_strict R == R` and `L //_strict {} == L`.
    const left_obj = self.heap.get(left_id);
    if (heap_mod.ObjectHeap.isFlatAttrs(left_obj) and heap_mod.ObjectHeap.flatAttrsLen(left_obj) == 0) return right_id;
    const right_obj = self.heap.get(right_id);
    if (heap_mod.ObjectHeap.isFlatAttrs(right_obj) and heap_mod.ObjectHeap.flatAttrsLen(right_obj) == 0) return left_id;

    // Cached MergePlan fast path for two shaped attrsets: zero `names` copy,
    // zero key comparisons, and when `!plan.has_collisions`, zero forces/roots!
    if (left_obj.tag() == .shaped_attrs and right_obj.tag() == .shaped_attrs and
        @as(u32, left_obj.shaped_attrs.range_len) + @as(u32, right_obj.shaped_attrs.range_len) <= shapes_mod.max_merge_plan_len)
    {
        if (try lookupOrBuildMergePlan(self, left_obj.shaped_attrs.shape_id, right_obj.shaped_attrs.shape_id)) |plan_id| {
            const plan = self.heap.shapes.mergePlan(plan_id);
            const steps = self.heap.shapes.mergeSteps(plan);
            if (comptime prof.enabled) {
                prof_census.ctxInc(&prof_math.shapes.created_strict_merge, 1);
                prof_census.ctxInc(&prof_math.shapes.entries_strict_merge, left_obj.shaped_attrs.range_len + right_obj.shaped_attrs.range_len);
                if (self.workerId() == 0) prof_math.recordMergeShapePair(
                    self.heap.shapes.namesOf(left_obj.shaped_attrs.shape_id),
                    self.heap.shapes.namesOf(right_obj.shaped_attrs.shape_id),
                );
            }
            if (!plan.has_collisions) {
                const reserved = try self.heap.reserveValuesForMerge(plan.out_len);
                errdefer self.heap.abortMergedValues(reserved);
                const dst = self.heap.valuesMutSlice(reserved);
                const left_vals = self.heap.valueSlice(left_obj.shaped_attrs.valueRange());
                const right_vals = self.heap.valueSlice(right_obj.shaped_attrs.valueRange());
                for (steps, dst) |step, *slot| {
                    slot.* = if (step.src == .left) left_vals[step.left_idx] else right_vals[step.right_idx];
                }
                if (comptime prof.enabled) {
                    prof_census.ctxInc(&prof_census.merge_ops.strict_key_passthrough, plan.out_len);
                }
                const positions = try self.heap.mergeAttrPositionsStrict(left_id, right_id);
                return self.heap.publishMergedShapedAttrsWithPositions(reserved, plan.out_shape, plan.out_names_segment, plan.out_names_offset, positions);
            }

            const gc_roots = force.rootsBegin(self);
            defer force.rootsEnd(self, gc_roots);
            force.rootKeep(self, Value.attrs(left_id));
            force.rootKeep(self, Value.attrs(right_id));

            const reserved = try self.heap.reserveValuesForMerge(plan.out_len);
            errdefer self.heap.abortMergedValues(reserved);
            const dst = self.heap.valuesMutSlice(reserved);
            const left_vals = self.heap.valueSlice(left_obj.shaped_attrs.valueRange());
            const right_vals = self.heap.valueSlice(right_obj.shaped_attrs.valueRange());
            var collisions: u64 = 0;
            for (steps, dst) |step, *slot| {
                switch (step.src) {
                    .left => slot.* = left_vals[step.left_idx],
                    .right => slot.* = right_vals[step.right_idx],
                    .both => {
                        collisions += 1;
                        const merged_val = try mergeAttrLiteralValue(self, left_vals[step.left_idx], right_vals[step.right_idx]);
                        force.rootKeep(self, merged_val);
                        slot.* = merged_val;
                    },
                }
            }
            if (comptime prof.enabled) {
                prof_census.ctxInc(&prof_census.merge_ops.strict_key_collisions, collisions);
                prof_census.ctxInc(&prof_census.merge_ops.strict_key_passthrough, plan.out_len - collisions);
            }
            const positions = try self.heap.mergeAttrPositionsStrict(left_id, right_id);
            return self.heap.publishMergedShapedAttrsWithPositions(reserved, plan.out_shape, plan.out_names_segment, plan.out_names_offset, positions);
        }
    }

    // Recursive calls receive nested attr ids that are NOT on the operand
    // stack; root the input objects so their `left`/`right` slices survive
    // the forces inside mergeAttrLiteralValue.
    const gc_roots = force.rootsBegin(self);
    defer force.rootsEnd(self, gc_roots);
    force.rootKeep(self, Value.attrs(left_id));
    force.rootKeep(self, Value.attrs(right_id));

    const left = try self.heap.materializeAttrs(left_id);
    const right = try self.heap.materializeAttrs(right_id);
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_math.shapes.created_strict_merge, 1);
        prof_census.ctxInc(&prof_math.shapes.entries_strict_merge, left.len() + right.len());
        if (self.workerId() == 0) prof_math.recordMergeShapePair(left.names, right.names);
    }
    const left_len = left.len();
    const right_len = right.len();

    // Reserve worst-case (no overlap) directly in heap attr storage
    // and walk both sides in lockstep, writing the merge in place.
    // Both inputs are sorted+deduped (heap invariant), so the output
    // is sorted+unique by construction. Skips a per-merge ArrayList
    // alloc + one copy compared to the staged-then-flush pattern.
    const cap: u32 = @intCast(left_len + right_len);
    const reserved = try self.heap.reserveAttrsForMerge(cap);
    errdefer self.heap.abortMergedAttrs(reserved);
    const dst = self.heap.attrsMutSlice(reserved);

    var out: usize = 0;
    var left_i: usize = 0;
    var right_i: usize = 0;
    var collisions: u64 = 0;
    while (left_i < left_len and right_i < right_len) {
        const ln = left.names[left_i];
        const rn = right.names[right_i];
        if (ln < rn) {
            dst.names[out] = ln;
            dst.values[out] = left.values[left_i];
            out += 1;
            left_i += 1;
        } else if (ln > rn) {
            dst.names[out] = rn;
            dst.values[out] = right.values[right_i];
            out += 1;
            right_i += 1;
        } else {
            collisions += 1;
            // Duplicate name. `mergeAttrLiteralValue` reads from the
            // heap so it's safe to call while we hold a reserved
            // range — the merge target is its own segment of the
            // attr store, not the inputs we're reading.
            const value = try mergeAttrLiteralValue(self, left.values[left_i], right.values[right_i]);
            // GC: `value` is a freshly-merged young object held ONLY in the
            // reserved-but-unpublished `dst` slice — which `markVm` cannot
            // scan (it is neither on the operand stack, nor in temp-roots,
            // nor reachable through `left`/`right`, nor via the remembered
            // set, since no owning object exists until `publishMergedAttrs`).
            // A later iteration's `mergeAttrLiteralValue` forces (and may
            // park for a collection), so root `value` for the rest of the
            // merge — same discipline as concatMap/foldl'/genericClosure.
            // Without this, a collection between here and publish sweeps
            // `value` (and its subtree); its slot is reused and a stale
            // reference in the published merge later corrupts it (w>1 UAF).
            force.rootKeep(self, value);
            dst.names[out] = ln;
            dst.values[out] = value;
            out += 1;
            left_i += 1;
            right_i += 1;
        }
    }
    if (left_i < left_len) {
        const n = left_len - left_i;
        @memcpy(dst.names[out..][0..n], left.names[left_i..]);
        @memcpy(dst.values[out..][0..n], left.values[left_i..]);
        out += n;
    }
    if (right_i < right_len) {
        const n = right_len - right_i;
        @memcpy(dst.names[out..][0..n], right.names[right_i..]);
        @memcpy(dst.values[out..][0..n], right.values[right_i..]);
        out += n;
    }
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.merge_ops.strict_key_collisions, collisions);
        prof_census.ctxInc(&prof_census.merge_ops.strict_key_passthrough, out - collisions);
    }

    // Attach the merged position tables: without this, any attrset literal
    // containing a dynamic entry (compiled as static-part + per-entry strict
    // merges) silently loses unsafeGetAttrPos for ALL its attrs.
    const positions = try self.heap.mergeAttrPositionsStrict(left_id, right_id);
    return self.heap.publishMergedAttrsWithPositions(reserved, @intCast(out), positions);
}

pub fn mergeAttrLiteralValue(self: *VM, left: Value, right: Value) anyerror!Value {
    const left_forced = try force.forceValue(self, left);
    const right_forced = try force.forceValue(self, right);
    if (left_forced.isAttrs() and right_forced.isAttrs()) {
        return Value.attrs(try mergeAttrLiteralObjects(self, left_forced.asObjectId(), right_forced.asObjectId()));
    }
    return error.DuplicateAttribute;
}

pub fn concatLists(self: *VM, left: Value, right: Value) !Value {
    if (!left.isList()) return trace.typeErrorExpected(self, "list", left);
    if (!right.isList()) return trace.typeErrorExpected(self, "list", right);
    return Value.list(try self.heap.addConcatenatedLists(left.asObjectId(), right.asObjectId()));
}

/// `list_cat_n`: validate a right-associated concat chain in the same order as
/// the original binary operations, then build the final immutable list once.
/// For `a ++ (b ++ (c ++ d))`, binary evaluation checks c,d,b,a.
pub fn concatStackLists(self: *VM, count: u16) !Value {
    std.debug.assert(count >= 3 and self.sp >= count);
    const base = self.sp - count;

    var i: u32 = count - 2;
    if (!self.stack[base + i].isList()) return trace.typeErrorExpected(self, "list", self.stack[base + i]);
    if (!self.stack[base + i + 1].isList()) return trace.typeErrorExpected(self, "list", self.stack[base + i + 1]);
    while (i > 0) {
        i -= 1;
        if (!self.stack[base + i].isList()) return trace.typeErrorExpected(self, "list", self.stack[base + i]);
    }

    return Value.list(try self.heap.addConcatenatedListValues(self.stack[base..self.sp]));
}

test "strict attrset merge empty identity preserves entries and positions" {
    const Engine = @import("../evaluator.zig").Engine;
    var ev = try Engine.init(std.testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    const pos_right_empty = try ev.evaluatePath(
        \\let s = { a = 1; ${null} = 2; };
        \\in s.a == 1 && (builtins.unsafeGetAttrPos "a" s).file == "/test/pos.nix" && builtins.attrNames s == [ "a" ]
    , "/test/pos.nix");
    try std.testing.expect(pos_right_empty.asBool());

    const pos_left_empty = try ev.evaluatePath(
        \\let s = { ${null} = 1; a = 2; };
        \\in s.a == 2 && (builtins.unsafeGetAttrPos "a" s).file == "/test/pos.nix" && builtins.attrNames s == [ "a" ]
    , "/test/pos.nix");
    try std.testing.expect(pos_left_empty.asBool());

    const nested = try ev.evaluatePath(
        \\let s = { a.${null} = 1; a.b = 42; };
        \\in s.a.b == 42 && (builtins.unsafeGetAttrPos "b" s.a).file == "/test/pos.nix"
    , "/test/pos.nix");
    try std.testing.expect(nested.asBool());

    try std.testing.expectError(error.DuplicateAttribute, ev.evaluate("let k = \"a\"; in { a = 1; ${k} = 2; }"));
}

test "lazy attrset merge idempotence reuses the operand object" {
    const Engine = @import("../evaluator.zig").Engine;
    var ev = try Engine.init(std.testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    const ok = try ev.evaluatePath(
        \\let
        \\  x = { a = 1; b = 2; };
        \\  y = x // x;
        \\in y.a == 1 && y.b == 2 && (builtins.unsafeGetAttrPos "a" y).file == "/test/pos.nix"
    , "/test/pos.nix");
    try std.testing.expect(ok.asBool());

    const pair = try ev.evaluate("let x = { a = 1; b = 2; }; in [ x (x // x) ]");
    const items = try ev.heap.getList(pair.asObjectId());
    const x_val = try ev.forceValue(items[0]);
    const y_val = try ev.forceValue(items[1]);
    try std.testing.expectEqual(x_val.bits, y_val.bits);
}
