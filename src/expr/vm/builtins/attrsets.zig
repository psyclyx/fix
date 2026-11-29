//! Nix attribute-set builtins: attrNames/attrValues, hasAttr/getAttr,
//! mapAttrs, removeAttrs, intersectAttrs, catAttrs, and zipAttrsWith.

const std = @import("std");
const VM = @import("../context.zig").VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const InternId = types.InternId;
const ObjectId = types.ObjectId;
const heap_mod = @import("runtime").heap;
const shared = @import("shared.zig");
const strings = @import("strings.zig");
const deforestation = @import("deforestation.zig");
const vm_force = @import("../force.zig");
const vm_access = @import("../access.zig");
const vm_closures = @import("../closures.zig");
const vm_trace = @import("../trace.zig");
const vm_strings = @import("../strings.zig");
const prof = @import("../../probe.zig").prof;
const prof_census = @import("../../probe.zig").prof_census;
const prof_math = @import("../../probe.zig").prof_math;

fn isMapAttrsThunk(self: *const VM, v: Value) bool {
    if (!v.isThunk()) return false;
    const th = self.heap.getThunkAssumeValid(v.asObjectId());
    return th.targetKind() == .apply2 or
        (th.targetKind() == .bytecode and th.targetLeadingRacy(types.ChunkId) == self.registry.well_known.mapattrs_apply);
}

const makeBuiltinThunk = shared.makeBuiltinThunk;
const isPlainString = strings.isPlainString;
const stringTextInternId = strings.stringTextInternId;

pub fn builtinCatAttrs(self: *VM, name_arg: Value, list_arg: Value) !Value {
    const name = try vm_force.forceValue(self, name_arg);
    const list = try vm_force.forceValue(self, list_arg);
    if (!isPlainString(name) or !list.isList()) return error.TypeError;

    var values: std.ArrayListUnmanaged(Value) = .empty;
    defer values.deinit(self.allocator);

    const list_id = list.asObjectId();
    if (self.heap.isVirtualList(list_id)) {
        if (try deforestation.tryCatAttrsStream(self, name, list, try self.heap.getListLen(list_id))) |res| return res;
    }

    const items = try self.heap.getList(list_id);
    if (comptime prof.enabled) {
        if (items.len > 0 and items[0].isThunk()) {
            const th = self.heap.getThunkAssumeValid(items[0].asObjectId());
            if (th.targetKind() == .apply1 or (th.targetKind() == .bytecode and th.targetLeadingRacy(types.ChunkId) == self.registry.well_known.genlist_apply)) {
                prof_census.ctxInc(&prof_math.fusion.cons_catattrs_calls, 1);
                prof_census.ctxInc(&prof_math.fusion.cons_catattrs_items, items.len);
            }
        }
    }
    // Demand-only fan-out: module-system `catAttrs "unmatchedDefns"` walks
    // large attrValues lists on the critical path, while speculative helpers
    // stay serial to avoid cascading into undemanded subtrees.
    if (self.allowDemandFanout()) vm_force.forceListAccelerate(self, list_id, items);
    const maybe_name_id: ?InternId = vm_strings.selectNameId(self, name) catch |err| switch (err) {
        error.MissingAttribute => null,
        else => return err,
    };
    const n = items.len;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        const attrs = try vm_force.forceValue(self, item);
        if (!attrs.isAttrs()) return error.TypeError;
        const name_id = maybe_name_id orelse continue;
        const value = (try vm_access.lookupAttrOpt(self, attrs.asObjectId(), name_id)) orelse continue;
        try values.append(self.allocator, value);
    }

    return Value.list(try self.heap.addList(values.items));
}

pub fn builtinZipAttrsWith(self: *VM, func_arg: Value, list_arg: Value) !Value {
    const func = try vm_force.forceValue(self, func_arg);
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;
    if (n == 0) return Value.attrs(try self.heap.addAttrs(&.{}));
    if (self.allowDemandFanout()) vm_force.forceListAccelerate(self, list_id, items);

    // O(N) two-pass counting-sort scatter: keeps one flat `(group, value)`
    // buffer instead of one heap-allocated `ArrayList` per distinct attr name.
    const Group = struct {
        name: InternId,
        count: u32 = 0,
        cursor: u32 = 0,
    };
    const Pair = struct {
        group: u32,
        value: Value,
    };
    var groups: std.ArrayListUnmanaged(Group) = .empty;
    defer groups.deinit(self.allocator);
    var pairs: std.ArrayListUnmanaged(Pair) = .empty;
    defer pairs.deinit(self.allocator);
    var group_idx: shared.NameIndex = .{};
    defer group_idx.deinit(self.allocator);

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        const attrs = try vm_force.forceValue(self, item);
        if (!attrs.isAttrs()) return error.TypeError;

        const view = try self.heap.materializeAttrs(attrs.asObjectId());
        try pairs.ensureUnusedCapacity(self.allocator, view.len());
        for (view.names, view.values) |entry_name, entry_value| {
            const gop = try group_idx.getOrPut(self.allocator, groups.items, entry_name);
            if (!gop.found_existing) {
                try groups.append(self.allocator, .{ .name = entry_name, .count = 1 });
            } else {
                groups.items[gop.index].count += 1;
            }
            pairs.appendAssumeCapacity(.{ .group = @intCast(gop.index), .value = entry_value });
        }
    }

    if (groups.items.len == 0) return Value.attrs(try self.heap.addAttrs(&.{}));

    const flat_vals = try self.allocator.alloc(Value, pairs.items.len);
    defer self.allocator.free(flat_vals);

    var offset: u32 = 0;
    for (groups.items) |*g| {
        g.cursor = offset;
        offset += g.count;
    }
    for (pairs.items) |p| {
        const g = &groups.items[p.group];
        flat_vals[g.cursor] = p.value;
        g.cursor += 1;
    }

    const entries = try self.allocator.alloc(heap_mod.AttrEntry, groups.items.len);
    defer self.allocator.free(entries);

    for (groups.items, entries) |group, *entry| {
        const start = group.cursor - group.count;
        const values = Value.list(try self.heap.addList(flat_vals[start..group.cursor]));
        const tid = try self.heap.addApply2ThunkKeyed(func, Value.string(group.name), values, group.name);
        entry.* = .{
            .name = group.name,
            .value = Value.thunk(tid),
        };
    }
    return Value.attrs(try self.heap.addAttrs(entries));
}

pub fn builtinZipAttrsValue(self: *VM, func_arg: Value, name_arg: Value, values_arg: Value) !Value {
    return vm_closures.callValue2(self, func_arg, name_arg, values_arg);
}

pub fn attrEntryNameIndex(entries: []const heap_mod.AttrEntry, name: InternId) ?usize {
    for (entries, 0..) |entry, i| {
        if (entry.name == name) return i;
    }
    return null;
}

pub fn builtinAttrNames(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    if (!value.isAttrs()) return error.TypeError;

    // Functorial domain identity: `dom(mapAttrs f A) == dom(A)`, so unwrapping
    // lazy `mapped_attrs` layers returns the exact sorted names without
    // allocating a single mapped thunk.
    const domain_id = self.heap.unwrapMappedDomain(value.asObjectId());
    if (self.heap.flatAttrsShapeId(domain_id)) |shape_id| {
        const lex = try self.heap.shapes.getOrBuildLexOrder(self.heap.allocator, self.intern, shape_id);
        const shape_names = self.heap.shapes.namesOf(shape_id);
        const values = try self.allocator.alloc(Value, lex.len);
        defer self.allocator.free(values);
        for (lex, values) |idx, *slot| slot.* = Value.string(shape_names[idx]);
        return Value.list(try self.heap.addList(values));
    }
    const view = try self.heap.materializeAttrs(domain_id);
    const NameOnly = struct { name: InternId };
    const names = try self.allocator.alloc(NameOnly, view.len());
    defer self.allocator.free(names);
    for (names, view.names) |*dst, n| dst.* = .{ .name = n };
    try self.intern.sortByNameLex(self.allocator, NameOnly, names);

    const values = try self.allocator.alloc(Value, names.len);
    defer self.allocator.free(values);
    for (names, values) |entry, *slot| slot.* = Value.string(entry.name);
    return Value.list(try self.heap.addList(values));
}

pub fn builtinAttrValues(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    if (!value.isAttrs()) return error.TypeError;

    const attrs_id = value.asObjectId();
    const view = try self.heap.materializeAttrs(attrs_id);
    if (self.heap.flatAttrsShapeId(attrs_id)) |shape_id| {
        const lex = try self.heap.shapes.getOrBuildLexOrder(self.heap.allocator, self.intern, shape_id);
        const values = try self.allocator.alloc(Value, lex.len);
        defer self.allocator.free(values);
        for (lex, values) |idx, *slot| slot.* = view.values[idx];
        return Value.list(try self.heap.addList(values));
    }

    const entries = try self.allocator.alloc(heap_mod.AttrEntry, view.len());
    defer self.allocator.free(entries);
    for (entries, view.names, view.values) |*e, n, v| e.* = .{ .name = n, .value = v };
    try self.intern.sortByNameLex(self.allocator, heap_mod.AttrEntry, entries);

    const values = try self.allocator.alloc(Value, entries.len);
    defer self.allocator.free(values);

    for (entries, values) |entry, *slot| {
        slot.* = entry.value;
    }
    return Value.list(try self.heap.addList(values));
}

pub fn sortedAttrEntries(self: *VM, arg: Value) ![]heap_mod.AttrEntry {
    const value = try vm_force.forceValue(self, arg);
    if (!value.isAttrs()) return error.TypeError;

    const attrs_id = value.asObjectId();
    const view = try self.heap.materializeAttrs(attrs_id);
    const sorted = try self.allocator.alloc(heap_mod.AttrEntry, view.len());
    errdefer self.allocator.free(sorted);
    if (self.heap.flatAttrsShapeId(attrs_id)) |shape_id| {
        const lex = try self.heap.shapes.getOrBuildLexOrder(self.heap.allocator, self.intern, shape_id);
        for (lex, sorted) |idx, *e| e.* = .{ .name = view.names[idx], .value = view.values[idx] };
        return sorted;
    }
    for (sorted, view.names, view.values) |*e, n, v| e.* = .{ .name = n, .value = v };
    try self.intern.sortByNameLex(self.allocator, heap_mod.AttrEntry, sorted);
    return sorted;
}

pub fn builtinHasAttr(self: *VM, name_arg: Value, attrs_arg: Value) !Value {
    const name = try vm_force.forceValue(self, name_arg);
    const attrs = try vm_force.forceValue(self, attrs_arg);
    if (!attrs.isAttrs()) return error.TypeError;
    const name_id = vm_strings.selectNameId(self, name) catch |err| switch (err) {
        error.MissingAttribute => return Value.boolVal(false),
        else => return err,
    };
    const obj = self.heap.get(attrs.asObjectId());
    if (obj.tag() == .shaped_attrs) {
        return Value.boolVal((try vm_access.lookupAttrOpt(self, attrs.asObjectId(), name_id)) != null);
    }
    return Value.boolVal(self.heap.attrContains(attrs.asObjectId(), name_id));
}

pub fn builtinGetAttr(self: *VM, name_arg: Value, attrs_arg: Value) !Value {
    const name = try vm_force.forceValue(self, name_arg);
    const attrs = try vm_force.forceValue(self, attrs_arg);
    if (!attrs.isAttrs()) return error.TypeError;
    const raw = (try vm_access.lookupAttrOpt(self, attrs.asObjectId(), try vm_strings.selectNameId(self, name))) orelse return error.MissingAttribute;
    return vm_force.forceValue(self, raw);
}

pub fn builtinMapAttrs(self: *VM, fn_arg: Value, attrs_arg: Value) !Value {
    const attrs = try vm_force.forceValue(self, attrs_arg);
    if (!attrs.isAttrs()) return error.TypeError;

    const attrs_id = attrs.asObjectId();
    const apply_chunk_id = self.registry.well_known.mapattrs_apply;

    // Functorial virtual view: large attrsets (e.g. `pkgs`/`options`, where
    // ~99% of mapped entries go undemanded) and compositions over existing
    // `mapped_attrs` stay O(1) without copying keys or allocating thunks until
    // individual keys are projected or materialized. Bypassed when `fn_arg` is
    // an unevaluated thunk (preserves `rec` blackhole safety).
    if (!fn_arg.isThunk() and
        (self.heap.isMappedAttrs(attrs_id) or self.heap.attrDomainMinLen(attrs_id) >= heap_mod.map_attrs_lazy_min_size))
    {
        if (comptime prof.enabled) {
            const min_len = self.heap.attrDomainMinLen(attrs_id);
            prof_math.recordMapAttrsCall(min_len, self.heap.isMappedAttrs(attrs_id));
            prof_census.ctxInc(&prof_math.shapes.created_mapattrs, 1);
            prof_census.ctxInc(&prof_math.shapes.entries_mapattrs, min_len);
        }
        return Value.attrs(try self.heap.addMappedAttrs(attrs_id, fn_arg, apply_chunk_id));
    }

    const attr_entries = try self.heap.materializeAttrs(attrs_id);
    if (comptime prof.enabled) {
        const chained = attr_entries.values.len > 0 and isMapAttrsThunk(self, attr_entries.values[0]);
        prof_math.recordMapAttrsCall(attr_entries.len(), chained);
        prof_census.ctxInc(&prof_math.shapes.created_mapattrs, 1);
        prof_census.ctxInc(&prof_math.shapes.entries_mapattrs, attr_entries.len());
    }
    const speculatable = !fn_arg.isThunk() and shared.isSpeculatableUserFunc(self, fn_arg);
    if (self.heap.flatAttrsShapeId(attrs_id)) |shape_id| {
        const out_vals = try self.allocator.alloc(Value, attr_entries.len());
        defer self.allocator.free(out_vals);
        for (attr_entries.names, attr_entries.values, out_vals) |entry_name, entry_value, *mapped| {
            const tid = try self.heap.addApply2ThunkKeyed(fn_arg, Value.string(entry_name), entry_value, entry_name);
            if (speculatable) _ = self.workers.submitSpeculativeThunk(tid, self.workerId());
            mapped.* = Value.thunk(tid);
        }
        return Value.attrs(try self.heap.addShapedAttrs(shape_id, out_vals, .none));
    }
    const out = try self.allocator.alloc(heap_mod.AttrEntry, attr_entries.len());
    defer self.allocator.free(out);

    // Inline `.apply2` thunks store `(fn_arg, name, value)` directly inside the
    // 24-byte `ThunkTarget` with zero `values`-store spill and zero
    // `BuiltinClosure` object. When `fn_arg` is still a thunk, `evalThunkTarget`
    // forces it on the forcing fiber (preserving `rec` blackhole safety), and we
    // skip speculative submission until it is known callable.
    for (attr_entries.names, attr_entries.values, out) |entry_name, entry_value, *mapped| {
        const tid = try self.heap.addApply2ThunkKeyed(fn_arg, Value.string(entry_name), entry_value, entry_name);
        if (speculatable) _ = self.workers.submitSpeculativeThunk(tid, self.workerId());
        mapped.* = .{ .name = entry_name, .value = Value.thunk(tid) };
    }
    // `out` preserves the input's order (names copied 1:1 from the already
    // sorted+deduped source attrs), so skip the redundant sort+dedup in `addAttrs`.
    return Value.attrs(try self.heap.addAttrsSorted(out));
}

pub fn builtinMapAttrValue(self: *VM, func_arg: Value, name_arg: Value, value_arg: Value) !Value {
    const func = try vm_force.forceValue(self, func_arg);
    return vm_closures.callValue2(self, func, name_arg, value_arg);
}

pub fn builtinFunctionArgs(self: *VM, arg: Value) !Value {
    const func = try vm_force.forceValue(self, arg);
    // PAPs wrap merged *value*-lambda chunks, which carry no formal-arg
    // metadata — `functionArgs` of a simple-param lambda is `{}`, same as
    // for builtins.
    if (func.isBuiltin() or func.isBuiltinClosure() or func.isPartialApp()) {
        return Value.attrs(try self.heap.addAttrs(&.{}));
    }
    if (!func.isNixClosure()) return vm_trace.typeErrorExpected(self, "a function", func);

    const closure = try vm_closures.closureRef(self, func);
    const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
    // Carry the formals' source positions so unsafeGetAttrPos works on the
    // result (Nix records a parameter's declaration site).
    if (ch.function_arg_pos.len != 0) {
        return Value.attrs(try self.heap.addAttrsWithPositions(ch.function_args, ch.function_arg_pos));
    }
    return Value.attrs(try self.heap.addAttrs(ch.function_args));
}

pub fn builtinUnsafeGetAttrPos(self: *VM, name_arg: Value, attrs_arg: Value) !Value {
    const name = try vm_force.forceValue(self, name_arg);
    const attrs = try vm_force.forceValue(self, attrs_arg);
    if (!isPlainString(name) or !attrs.isAttrs()) return error.TypeError;
    const object_id = attrs.asObjectId();
    const name_id = if (name.isHeapString())
        (try vm_strings.lookupNameId(self, name)) orelse return Value.null_val
    else
        try stringTextInternId(self, name);
    _ = self.heap.getAttrValue(object_id, name_id) catch |err| switch (err) {
        error.MissingAttribute => return Value.null_val,
        else => return err,
    };

    const pos = self.heap.getAttrPos(object_id, name_id) orelse return Value.null_val;
    const entries = [_]heap_mod.AttrEntry{
        .{
            .name = try self.intern.intern("column"),
            .value = try makeBuiltinThunk(self, .constantValue, &.{Value.int(@intCast(pos.column))}),
        },
        .{
            .name = try self.intern.intern("file"),
            .value = Value.string(pos.file),
        },
        .{
            .name = try self.intern.intern("line"),
            .value = try makeBuiltinThunk(self, .constantValue, &.{Value.int(@intCast(pos.line))}),
        },
    };
    return Value.attrs(try self.heap.addAttrs(&entries));
}

pub fn builtinRemoveAttrs(self: *VM, attrs_arg: Value, names_arg: Value) !Value {
    const attrs = try vm_force.forceValue(self, attrs_arg);
    const names = try vm_force.forceValue(self, names_arg);
    if (!attrs.isAttrs() or !names.isList()) return error.TypeError;

    const attrs_id = attrs.asObjectId();
    const names_id = names.asObjectId();
    const names_len = try self.heap.getListLen(names_id);
    // Monoid empty identity: removing nothing returns the input attrset
    // unchanged without flattening lazy `mapped_attrs` / `merge_attrs`.
    if (names_len == 0) return attrs;

    const initial_view = try self.heap.materializeAttrs(attrs_id);
    const n = initial_view.len();
    if (n == 0) return attrs;

    var entries: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer entries.deinit(self.allocator);
    try entries.ensureTotalCapacity(self.allocator, n);

    // Resolve names into a prefix cache at most once. Stop extending the
    // prefix after a match so unused later names remain lazy. Switch from
    // linear scan to an O(1) hash set once the resolved prefix grows past
    // `linear_limit` so large module-system removals stay O(N + M).
    const linear_limit = 16;
    var resolved: std.ArrayListUnmanaged(InternId) = .empty;
    defer resolved.deinit(self.allocator);
    var resolved_set: std.AutoHashMapUnmanaged(InternId, void) = .empty;
    defer resolved_set.deinit(self.allocator);

    var cur_view = initial_view;
    var i: usize = 0;
    outer: while (i < n) : (i += 1) {
        const entry_name = cur_view.names[i];
        if (resolved_set.count() > 0) {
            if (resolved_set.contains(entry_name)) continue :outer;
        } else {
            for (resolved.items) |name_id| {
                if (name_id == entry_name) continue :outer;
            }
        }
        var forced_any = false;
        while (resolved.items.len < names_len) {
            const item = try self.heap.getListItem(names_id, resolved.items.len);
            const value = try vm_force.forceValue(self, item);
            forced_any = true;
            if (!isPlainString(value)) return error.TypeError;
            // A name absent from the intern table matches no entry; the
            // sentinel keeps the resolved-names memo advancing in step
            // with the list without interning the miss.
            const name_id = (try vm_strings.lookupNameId(self, value)) orelse std.math.maxInt(InternId);
            try resolved.append(self.allocator, name_id);
            if (resolved_set.count() > 0) {
                try resolved_set.put(self.allocator, name_id, {});
            } else if (resolved.items.len == linear_limit) {
                try resolved_set.ensureTotalCapacity(self.allocator, @intCast(@min(names_len, 1024)));
                for (resolved.items) |prev_id| resolved_set.putAssumeCapacity(prev_id, {});
            }
            if (name_id == entry_name) {
                cur_view = try self.heap.materializeAttrs(attrs_id);
                continue :outer;
            }
        }
        if (forced_any) cur_view = try self.heap.materializeAttrs(attrs_id);
        entries.appendAssumeCapacity(.{ .name = entry_name, .value = cur_view.values[i] });
    }

    // Surviving entries are a subsequence of the (sorted, unique) input,
    // so the output is sorted+unique by construction — skip the re-sort.
    // Nix keeps each surviving attr's source position; skip the scan
    // altogether when the source carries no positions.
    if (!self.heap.attrHasPositions(attrs_id)) {
        return Value.attrs(try self.heap.addAttrsSorted(entries.items));
    }
    var positions: std.ArrayListUnmanaged(heap_mod.AttrPosEntry) = .empty;
    defer positions.deinit(self.allocator);
    for (entries.items) |entry| {
        if (self.heap.getAttrPos(attrs_id, entry.name)) |pos| {
            try positions.append(self.allocator, .{ .name = entry.name, .pos = pos });
        }
    }
    if (positions.items.len == 0) return Value.attrs(try self.heap.addAttrsSorted(entries.items));
    return Value.attrs(try self.heap.addAttrsWithPositions(entries.items, positions.items));
}

/// Binary search a sorted attr-entry slice by name (heap invariant:
/// entries are sorted by InternId, no duplicates).
fn sortedEntryIndex(names: []const InternId, name: InternId) ?usize {
    var lo: usize = 0;
    var hi: usize = names.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const n = names[mid];
        if (n == name) return mid;
        if (n < name) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// Size ratio beyond which `intersectAttrs` walks the smaller operand and
/// binary-searches the larger instead of merge-walking both. This bounds work
/// for highly skewed sets such as function arguments intersected with `pkgs`.
const intersection_skew = 8;

pub fn builtinIntersectAttrs(self: *VM, left_arg: Value, right_arg: Value) !Value {
    const left = try vm_force.forceValue(self, left_arg);
    const right = try vm_force.forceValue(self, right_arg);
    if (!left.isAttrs() or !right.isAttrs()) return error.TypeError;

    const left_id = left.asObjectId();
    const right_id = right.asObjectId();
    const left_obj = self.heap.get(left_id);
    const right_obj = self.heap.get(right_id);

    // Naturality of restriction over lazy layers (`merge_attrs`, `mapped_attrs`):
    // when one side is a small flat set (e.g. `functionArgs fn` in `callPackage`)
    // and the other is a lazy layered/mapped set (e.g. `pkgs`), probe only the
    // small side's keys without flattening the large side or allocating thunks
    // for unreferenced keys.
    if (heap_mod.ObjectHeap.isFlatAttrs(left_obj) and heap_mod.ObjectHeap.flatAttrsLen(left_obj) <= 256 and !heap_mod.ObjectHeap.isFlatAttrs(right_obj)) {
        const left_view = self.heap.flatAttrsView(left_obj);
        var entries = try std.ArrayListUnmanaged(heap_mod.AttrEntry).initCapacity(self.allocator, left_view.len());
        defer entries.deinit(self.allocator);
        if (comptime prof.enabled) {
            if (right_obj.tag() == .mapped_attrs) prof_census.ctxInc(&prof_math.mapattrs.intersect_on_mapattrs, 1);
            prof_census.ctxInc(&prof_math.shapes.created_other, 1);
            prof_census.ctxInc(&prof_math.shapes.entries_other, left_view.len());
        }
        for (left_view.names) |ln| {
            if (try self.heap.getAttrValueOpt(right_id, ln)) |rv| {
                entries.appendAssumeCapacity(.{ .name = ln, .value = rv });
            }
        }
        const inherited: ?types.ShapeId = if (left_obj.tag() == .shaped_attrs and entries.items.len == left_view.len())
            left_obj.shaped_attrs.shape_id
        else
            null;
        return finishIntersectAttrs(self, right_id, entries.items, inherited);
    }
    if (heap_mod.ObjectHeap.isFlatAttrs(right_obj) and heap_mod.ObjectHeap.flatAttrsLen(right_obj) <= 256 and !heap_mod.ObjectHeap.isFlatAttrs(left_obj)) {
        const right_view = self.heap.flatAttrsView(right_obj);
        var entries = try std.ArrayListUnmanaged(heap_mod.AttrEntry).initCapacity(self.allocator, right_view.len());
        defer entries.deinit(self.allocator);
        if (comptime prof.enabled) {
            prof_census.ctxInc(&prof_math.shapes.created_other, 1);
            prof_census.ctxInc(&prof_math.shapes.entries_other, right_view.len());
        }
        for (right_view.names, right_view.values) |rn, rv| {
            if (self.heap.attrContains(left_id, rn)) {
                entries.appendAssumeCapacity(.{ .name = rn, .value = rv });
            }
        }
        const inherited: ?types.ShapeId = if (right_obj.tag() == .shaped_attrs and entries.items.len == right_view.len())
            right_obj.shaped_attrs.shape_id
        else
            null;
        return finishIntersectAttrs(self, right_id, entries.items, inherited);
    }

    const left_entries = try self.heap.materializeAttrs(left_id);
    const right_entries = try self.heap.materializeAttrs(right_id);
    if (comptime prof.enabled) {
        const right_mapped = right_entries.values.len > 0 and isMapAttrsThunk(self, right_entries.values[0]);
        if (right_mapped) prof_census.ctxInc(&prof_math.mapattrs.intersect_on_mapattrs, 1);
        prof_census.ctxInc(&prof_math.shapes.created_other, 1);
        prof_census.ctxInc(&prof_math.shapes.entries_other, @min(left_entries.len(), right_entries.len()));
    }

    var entries = try std.ArrayListUnmanaged(heap_mod.AttrEntry).initCapacity(self.allocator, @min(left_entries.len(), right_entries.len()));
    defer entries.deinit(self.allocator);

    // All three paths emit the same set — the RIGHT entry for every name
    // present in both — walking names in ascending order, so the output
    // is identical regardless of which strategy runs. Skew probes and the
    // two-pointer walk read ONLY the name planes.
    if (left_entries.len() / intersection_skew > right_entries.len()) {
        for (right_entries.names, right_entries.values) |rn, rv| {
            if (sortedEntryIndex(left_entries.names, rn) != null) entries.appendAssumeCapacity(.{ .name = rn, .value = rv });
        }
    } else if (right_entries.len() / intersection_skew > left_entries.len()) {
        for (left_entries.names) |ln| {
            if (sortedEntryIndex(right_entries.names, ln)) |ri| entries.appendAssumeCapacity(.{ .name = ln, .value = right_entries.values[ri] });
        }
    } else {
        var left_i: usize = 0;
        var right_i: usize = 0;
        while (left_i < left_entries.len() and right_i < right_entries.len()) {
            const ln = left_entries.names[left_i];
            const rn = right_entries.names[right_i];
            if (ln < rn) {
                left_i += 1;
            } else if (ln > rn) {
                right_i += 1;
            } else {
                entries.appendAssumeCapacity(.{ .name = rn, .value = right_entries.values[right_i] });
                left_i += 1;
                right_i += 1;
            }
        }
    }

    const inherited: ?types.ShapeId = if (entries.items.len == left_entries.len())
        self.heap.flatAttrsShapeId(left_id)
    else if (entries.items.len == right_entries.len())
        self.heap.flatAttrsShapeId(right_id)
    else
        null;
    return finishIntersectAttrs(self, right_id, entries.items, inherited);
}

fn finishIntersectAttrs(self: *VM, right_id: ObjectId, entries: []const heap_mod.AttrEntry, inherited_shape: ?types.ShapeId) !Value {
    // Entries are sorted by name and duplicate-free by construction.
    // The emitted entries are the RIGHT ones, so their positions come from right.
    if (!self.heap.attrHasPositions(right_id)) {
        if (inherited_shape) |shape_id| {
            if (entries.len > 0) {
                var stack_vals: [64]Value = undefined;
                const vals = if (entries.len <= stack_vals.len)
                    stack_vals[0..entries.len]
                else
                    try self.allocator.alloc(Value, entries.len);
                defer if (entries.len > stack_vals.len) self.allocator.free(vals);
                for (entries, vals) |e, *slot| slot.* = e.value;
                return Value.attrs(try self.heap.addShapedAttrs(shape_id, vals, .none));
            }
        }
        return Value.attrs(try self.heap.addAttrsSorted(entries));
    }
    var positions: std.ArrayListUnmanaged(heap_mod.AttrPosEntry) = .empty;
    defer positions.deinit(self.allocator);
    for (entries) |entry| {
        if (self.heap.getAttrPos(right_id, entry.name)) |pos| {
            try positions.append(self.allocator, .{ .name = entry.name, .pos = pos });
        }
    }
    if (positions.items.len == 0) return Value.attrs(try self.heap.addAttrsSorted(entries));
    return Value.attrs(try self.heap.addAttrsWithPositions(entries, positions.items));
}
