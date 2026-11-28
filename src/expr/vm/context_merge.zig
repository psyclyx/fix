//! Canonical GC-safe string-context merge algorithm.
//!
//! String concatenation (`vm/strings.zig`) and the context builtins
//! (`vm/builtins/string_context.zig`) share descriptor insertion, `outputs`
//! union/dedup/sort, and GC rooting here.
//!
//! Every operation takes the concrete `*VM` interface used by the builtins.

const std = @import("std");
const VM = @import("context.zig").VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const InternId = types.InternId;
const ObjectId = types.ObjectId;
const heap_mod = @import("runtime").heap;
const vm_force = @import("force.zig");
const strings = @import("strings.zig");
const prof = @import("../probe.zig").prof;
const prof_census = @import("../probe.zig").prof_census;

/// Insert `value` under `name`, merging into any existing entry for `name`.
pub fn appendContextEntry(self: *VM, context: *std.ArrayListUnmanaged(heap_mod.AttrEntry), name: InternId, value: Value) !void {
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.ctx.append_calls, 1);
        if (context.items.len == 0) prof_census.ctxInc(&prof_census.ctx.append_into_empty, 1);
    }
    for (context.items, 0..) |*entry, idx| {
        if (entry.name == name) {
            if (comptime prof.enabled) {
                prof_census.ctxInc(&prof_census.ctx.append_collision, 1);
                prof_census.ctxInc(&prof_census.ctx.append_scan_steps, idx + 1);
            }
            // GC: mergeContextValues forces; the already-accumulated entries in
            // `context` (caller-owned, not on the VM stack) plus the incoming
            // `value` must survive the walk.
            const gc_roots = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, gc_roots);
            for (context.items) |held| vm_force.rootKeep(self, held.value);
            vm_force.rootKeep(self, value);
            entry.value = try mergeContextValues(self, entry.value, value);
            return;
        }
    }
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.ctx.append_disjoint, 1);
        prof_census.ctxInc(&prof_census.ctx.append_scan_steps, context.items.len);
        prof_census.ctxMax(&prof_census.ctx.append_max_ctx_len, context.items.len + 1);
    }
    try context.append(self.allocator, .{ .name = name, .value = value });
}

pub fn mergeContextValues(self: *VM, left: Value, right: Value) !Value {
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.ctx.merge_val_calls, 1);
        if (left.bits == right.bits) prof_census.ctxInc(&prof_census.ctx.merge_val_same_bits_pre, 1);
    }
    // GC: `left` is held across the force of `right`, and both forced ids are
    // held across mergeContextAttrs (which forces). Root both across the walk.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, left);
    vm_force.rootKeep(self, right);
    const left_forced = try vm_force.forceValue(self, left);
    const right_forced = try vm_force.forceValue(self, right);
    if (comptime prof.enabled) {
        if (left_forced.bits == right_forced.bits) prof_census.ctxInc(&prof_census.ctx.merge_val_same_bits_post, 1);
    }
    if (left_forced.isAttrs() and right_forced.isAttrs()) {
        if (comptime prof.enabled) prof_census.ctxInc(&prof_census.ctx.merge_val_both_attrs, 1);
        return Value.attrs(try mergeContextAttrs(self, left_forced.asObjectId(), right_forced.asObjectId()));
    }
    if (comptime prof.enabled) prof_census.ctxInc(&prof_census.ctx.merge_val_non_attrs, 1);
    return right;
}

pub fn mergeContextAttrs(self: *VM, left_id: ObjectId, right_id: ObjectId) !ObjectId {
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.ctx.merge_attrs_calls, 1);
        if (left_id == right_id) prof_census.ctxInc(&prof_census.ctx.merge_attrs_same_id, 1);
    }
    // GC: `left`/`right` are raw attr slices held across mergeContextAttrValue
    // -> mergeContextOutputs forces; keep their owner objects live.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, Value.attrs(left_id));
    vm_force.rootKeep(self, Value.attrs(right_id));
    const left = try self.heap.materializeAttrs(left_id);
    const right = try self.heap.materializeAttrs(right_id);
    const left_len = left.len();
    const right_len = right.len();
    if (comptime prof.enabled) {
        if (left_len == 0) prof_census.ctxInc(&prof_census.ctx.merge_attrs_empty_left, 1);
        if (right_len == 0) prof_census.ctxInc(&prof_census.ctx.merge_attrs_empty_right, 1);
    }

    var merged = try std.ArrayListUnmanaged(heap_mod.AttrEntry).initCapacity(self.allocator, left_len + right_len);
    defer merged.deinit(self.allocator);

    var left_i: usize = 0;
    var right_i: usize = 0;
    var collisions: u64 = 0;
    var passthrough: u64 = 0;
    while (left_i < left_len and right_i < right_len) {
        const ln = left.names[left_i];
        const rn = right.names[right_i];
        if (ln < rn) {
            merged.appendAssumeCapacity(.{ .name = ln, .value = left.values[left_i] });
            left_i += 1;
            passthrough += 1;
        } else if (ln > rn) {
            merged.appendAssumeCapacity(.{ .name = rn, .value = right.values[right_i] });
            right_i += 1;
            passthrough += 1;
        } else {
            const value = try mergeContextAttrValue(self, ln, left.values[left_i], right.values[right_i]);
            merged.appendAssumeCapacity(.{ .name = ln, .value = value });
            left_i += 1;
            right_i += 1;
            collisions += 1;
        }
    }
    while (left_i < left_len) : (left_i += 1) {
        merged.appendAssumeCapacity(.{ .name = left.names[left_i], .value = left.values[left_i] });
        passthrough += 1;
    }
    while (right_i < right_len) : (right_i += 1) {
        merged.appendAssumeCapacity(.{ .name = right.names[right_i], .value = right.values[right_i] });
        passthrough += 1;
    }

    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.ctx.merge_attrs_key_collisions, collisions);
        prof_census.ctxInc(&prof_census.ctx.merge_attrs_key_passthrough, passthrough);
        if (collisions == 0) prof_census.ctxInc(&prof_census.ctx.merge_attrs_disjoint, 1);
        if (attrsMatchView(self, merged.items, left)) prof_census.ctxInc(&prof_census.ctx.merge_attrs_eq_left, 1);
        if (attrsMatchView(self, merged.items, right)) prof_census.ctxInc(&prof_census.ctx.merge_attrs_eq_right, 1);
    }

    return self.heap.addAttrsSorted(merged.items);
}

fn attrsMatchView(self: *VM, merged: []const heap_mod.AttrEntry, view: heap_mod.AttrsView) bool {
    if (merged.len != view.len()) return false;
    for (merged, view.names, view.values) |m, vn, vv| {
        if (m.name != vn) return false;
        if (m.value.bits == vv.bits) continue;
        // Compare outputs lists structurally when both are lists.
        if (m.value.isList() and vv.isList()) {
            const ml = self.heap.getList(m.value.asObjectId()) catch return false;
            const vl = self.heap.getList(vv.asObjectId()) catch return false;
            if (ml.len != vl.len) return false;
            for (ml, vl) |a, b| {
                if (a.bits != b.bits) return false;
            }
            continue;
        }
        return false;
    }
    return true;
}

pub fn mergeContextAttrValue(self: *VM, name: InternId, left: Value, right: Value) !Value {
    if (name == try self.intern.intern("outputs")) return mergeContextOutputs(self, left, right);
    return right;
}

pub fn mergeContextOutputs(self: *VM, left: Value, right: Value) !Value {
    if (comptime prof.enabled) prof_census.ctxInc(&prof_census.ctx.merge_outputs_calls, 1);
    // GC: `left`/`right` (and their forced list slices) are held across the
    // per-item forces in appendUniqueContextOutput; keep the lists live.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, left);
    vm_force.rootKeep(self, right);
    const left_list = try vm_force.forceValue(self, left);
    const right_list = try vm_force.forceValue(self, right);
    if (!left_list.isList() or !right_list.isList()) return error.TypeError;

    var outputs: std.ArrayListUnmanaged(Value) = .empty;
    defer outputs.deinit(self.allocator);

    const left_id = left_list.asObjectId();
    const left_n = try self.heap.getListLen(left_id);
    const right_id = right_list.asObjectId();
    const right_n = try self.heap.getListLen(right_id);
    if (comptime prof.enabled) {
        if (left_id == right_id) prof_census.ctxInc(&prof_census.ctx.merge_outputs_same_id, 1);
        if (left_n == 0) prof_census.ctxInc(&prof_census.ctx.merge_outputs_empty_left, 1);
        if (right_n == 0) prof_census.ctxInc(&prof_census.ctx.merge_outputs_empty_right, 1);
    }
    var li: usize = 0;
    while (li < left_n) : (li += 1) try appendUniqueContextOutput(self, &outputs, try self.heap.getListItem(left_id, li));
    const after_left_n = outputs.items.len;
    var ri: usize = 0;
    while (ri < right_n) : (ri += 1) try appendUniqueContextOutput(self, &outputs, try self.heap.getListItem(right_id, ri));

    // Nix stores output names in a sorted set; sort so context identity
    // comparisons hold regardless of merge order.
    const Ctx = struct {
        intern: @TypeOf(self.intern),
        fn lt(ctx: @This(), a: Value, b: Value) bool {
            return std.mem.order(u8, ctx.intern.get(a.asInternId()), ctx.intern.get(b.asInternId())) == .lt;
        }
    };
    std.mem.sort(Value, outputs.items, Ctx{ .intern = self.intern }, Ctx.lt);
    if (comptime prof.enabled) {
        if (left_n == 1 and right_n == 1 and outputs.items.len == 1)
            prof_census.ctxInc(&prof_census.ctx.merge_outputs_single_same, 1);
        const eq_l = after_left_n == outputs.items.len and left_n == outputs.items.len;
        const eq_r = right_n == outputs.items.len and outputsMatchList(self, outputs.items, right_id);
        if (eq_l) prof_census.ctxInc(&prof_census.ctx.merge_outputs_eq_left, 1);
        if (eq_r) prof_census.ctxInc(&prof_census.ctx.merge_outputs_eq_right, 1);
        if (!eq_l and !eq_r) prof_census.ctxInc(&prof_census.ctx.merge_outputs_grew, 1);
    }
    return Value.list(try self.heap.addList(outputs.items));
}

fn outputsMatchList(self: *VM, sorted_out: []const Value, list_id: ObjectId) bool {
    const items = self.heap.getList(list_id) catch return false;
    if (items.len != sorted_out.len) return false;
    for (sorted_out, items) |a, b| {
        if (a.bits != b.bits) return false;
    }
    return true;
}

pub fn appendUniqueContextOutput(self: *VM, outputs: *std.ArrayListUnmanaged(Value), item: Value) !void {
    const value = try vm_force.forceValue(self, item);
    if (!strings.isPlainString(value)) return error.TypeError;
    const text = try strings.stringTextInternId(self, value);
    for (outputs.items) |existing| {
        if (try strings.stringTextInternId(self, existing) == text) return;
    }
    try outputs.append(self.allocator, Value.string(text));
}
