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

/// True when `list_id` is an already-forced list of plain interned strings
/// in strictly ascending lexicographical order (canonical Nix outputs set).
/// Read-only and non-forcing, so callers may use it as an idempotence guard.
fn isCanonicalOutputsList(self: *VM, list_id: ObjectId) bool {
    const items = self.heap.getList(list_id) catch return false;
    for (items, 0..) |item, i| {
        if (!item.isString()) return false;
        if (i > 0) {
            const prev = self.intern.get(items[i - 1].asInternId());
            const cur = self.intern.get(item.asInternId());
            if (std.mem.order(u8, prev, cur) != .lt) return false;
        }
    }
    return true;
}

/// True when `attrs_id` is a flat `.attrs` descriptor whose `outputs` entry
/// (if present) is already a canonical outputs list. Read-only and
/// non-forcing: when true, `mergeContextAttrs(id, id) == id` with no errors
/// and no observable forces.
fn isCanonicalContextAttrs(self: *VM, attrs_id: ObjectId) bool {
    const obj = self.heap.get(attrs_id);
    if (!heap_mod.ObjectHeap.isFlatAttrs(obj)) return false;
    const view = self.heap.flatAttrsView(obj);
    const outputs_id = self.intern.probe("outputs");
    for (view.names, view.values) |name, val| {
        if (outputs_id != null and name == outputs_id.?) {
            if (!val.isList()) return false;
            if (!isCanonicalOutputsList(self, val.asObjectId())) return false;
        }
    }
    return true;
}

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
            // Semiring idempotence (`x ∪ x = x`): when both descriptors are the
            // same already-canonical attrs object, merging cannot force, error,
            // or change the entry — skip the O(N) rootKeep walk and merge call.
            if (entry.value.bits == value.bits and value.isAttrs() and isCanonicalContextAttrs(self, value.asObjectId())) {
                if (comptime prof.enabled) {
                    prof_census.ctxInc(&prof_census.ctx.merge_val_calls, 1);
                    prof_census.ctxInc(&prof_census.ctx.merge_val_same_bits_pre, 1);
                    prof_census.ctxInc(&prof_census.ctx.merge_val_same_bits_post, 1);
                    prof_census.ctxInc(&prof_census.ctx.merge_val_both_attrs, 1);
                }
                return;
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
    if (left.bits == right.bits and left.isAttrs() and isCanonicalContextAttrs(self, left.asObjectId())) {
        if (comptime prof.enabled) {
            prof_census.ctxInc(&prof_census.ctx.merge_val_same_bits_post, 1);
            prof_census.ctxInc(&prof_census.ctx.merge_val_both_attrs, 1);
        }
        return left;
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
    if (left_id == right_id and isCanonicalContextAttrs(self, left_id)) {
        if (comptime prof.enabled) {
            prof_census.ctxInc(&prof_census.ctx.merge_attrs_eq_left, 1);
            prof_census.ctxInc(&prof_census.ctx.merge_attrs_eq_right, 1);
        }
        return left_id;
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
    if (left_len == 0) return right_id;
    if (right_len == 0) return left_id;

    // Single-entry colliding-key fast path: virtually all Nix string-context
    // descriptors have 1 entry (`{ outputs = [...]; }`, `{ path = true; }`,
    // `{ allOutputs = true; }`). Avoids GPA allocation and reuses `left_id` or
    // `right_id` directly on absorption/idempotence (~93-95% of calls).
    if (left_len == 1 and right_len == 1 and left.names[0] == right.names[0]) {
        const key = left.names[0];
        const lv = left.values[0];
        const rv = right.values[0];
        const value = try mergeContextAttrValue(self, key, lv, rv);
        const eq_l = value.bits == lv.bits;
        const eq_r = value.bits == rv.bits;
        if (comptime prof.enabled) {
            prof_census.ctxInc(&prof_census.ctx.merge_attrs_key_collisions, 1);
            if (eq_l) prof_census.ctxInc(&prof_census.ctx.merge_attrs_eq_left, 1);
            if (eq_r) prof_census.ctxInc(&prof_census.ctx.merge_attrs_eq_right, 1);
        }
        if (eq_l) return left_id;
        if (eq_r) return right_id;
        const single = [_]heap_mod.AttrEntry{.{ .name = key, .value = value }};
        return self.heap.addAttrsSorted(&single);
    }

    const total_cap = left_len + right_len;
    var stack_buf: [8]heap_mod.AttrEntry = undefined;
    var heap_buf: []heap_mod.AttrEntry = &.{};
    defer if (heap_buf.len != 0) self.allocator.free(heap_buf);
    const dst = if (total_cap <= stack_buf.len) stack_buf[0..total_cap] else blk: {
        heap_buf = try self.allocator.alloc(heap_mod.AttrEntry, total_cap);
        break :blk heap_buf;
    };

    var out: usize = 0;
    var left_i: usize = 0;
    var right_i: usize = 0;
    var collisions: u64 = 0;
    var passthrough: u64 = 0;
    var same_as_left = true;
    var same_as_right = true;
    while (left_i < left_len and right_i < right_len) {
        const ln = left.names[left_i];
        const rn = right.names[right_i];
        if (ln < rn) {
            dst[out] = .{ .name = ln, .value = left.values[left_i] };
            out += 1;
            left_i += 1;
            passthrough += 1;
            same_as_right = false;
        } else if (ln > rn) {
            dst[out] = .{ .name = rn, .value = right.values[right_i] };
            out += 1;
            right_i += 1;
            passthrough += 1;
            same_as_left = false;
        } else {
            const lv = left.values[left_i];
            const rv = right.values[right_i];
            const value = try mergeContextAttrValue(self, ln, lv, rv);
            vm_force.rootKeep(self, value);
            if (value.bits != lv.bits) same_as_left = false;
            if (value.bits != rv.bits) same_as_right = false;
            dst[out] = .{ .name = ln, .value = value };
            out += 1;
            left_i += 1;
            right_i += 1;
            collisions += 1;
        }
    }
    while (left_i < left_len) : (left_i += 1) {
        dst[out] = .{ .name = left.names[left_i], .value = left.values[left_i] };
        out += 1;
        passthrough += 1;
        same_as_right = false;
    }
    while (right_i < right_len) : (right_i += 1) {
        dst[out] = .{ .name = right.names[right_i], .value = right.values[right_i] };
        out += 1;
        passthrough += 1;
        same_as_left = false;
    }

    const eq_l = same_as_left and out == left_len;
    const eq_r = same_as_right and out == right_len;
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_census.ctx.merge_attrs_key_collisions, collisions);
        prof_census.ctxInc(&prof_census.ctx.merge_attrs_key_passthrough, passthrough);
        if (collisions == 0) prof_census.ctxInc(&prof_census.ctx.merge_attrs_disjoint, 1);
        if (eq_l) prof_census.ctxInc(&prof_census.ctx.merge_attrs_eq_left, 1);
        if (eq_r) prof_census.ctxInc(&prof_census.ctx.merge_attrs_eq_right, 1);
    }
    if (eq_l) return left_id;
    if (eq_r) return right_id;

    return self.heap.addAttrsSorted(dst[0..out]);
}

pub fn mergeContextAttrValue(self: *VM, name: InternId, left: Value, right: Value) !Value {
    if (self.intern.probe("outputs")) |outputs_id| {
        if (name == outputs_id) return mergeContextOutputs(self, left, right);
    }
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

    const left_id = left_list.asObjectId();
    const left_n = try self.heap.getListLen(left_id);
    const right_id = right_list.asObjectId();
    const right_n = try self.heap.getListLen(right_id);
    if (comptime prof.enabled) {
        if (left_id == right_id) prof_census.ctxInc(&prof_census.ctx.merge_outputs_same_id, 1);
        if (left_n == 0) prof_census.ctxInc(&prof_census.ctx.merge_outputs_empty_left, 1);
        if (right_n == 0) prof_census.ctxInc(&prof_census.ctx.merge_outputs_empty_right, 1);
    }

    // Idempotence: identical canonical list needs no copy, dedup, or sort.
    if (left_id == right_id and isCanonicalOutputsList(self, left_id)) {
        if (comptime prof.enabled) {
            if (left_n == 1) prof_census.ctxInc(&prof_census.ctx.merge_outputs_single_same, 1);
            prof_census.ctxInc(&prof_census.ctx.merge_outputs_eq_left, 1);
            prof_census.ctxInc(&prof_census.ctx.merge_outputs_eq_right, 1);
        }
        return left_list;
    }

    // Single-element fast path (`["out"] ∪ ["out"]` or `["out"] ∪ ["dev"]`):
    // avoids GPA ArrayList and `std.mem.sort`, and reuses the existing list
    // object on equality (~73-82% of all mergeContextOutputs calls).
    if (left_n == 1 and right_n == 1) {
        const l_raw = try self.heap.getListItem(left_id, 0);
        const lv = try vm_force.forceValue(self, l_raw);
        if (!strings.isPlainString(lv)) return error.TypeError;
        const lt = try strings.stringTextInternId(self, lv);

        const r_raw = try self.heap.getListItem(right_id, 0);
        const rv = try vm_force.forceValue(self, r_raw);
        if (!strings.isPlainString(rv)) return error.TypeError;
        const rt = try strings.stringTextInternId(self, rv);

        if (lt == rt) {
            if (comptime prof.enabled) {
                prof_census.ctxInc(&prof_census.ctx.merge_outputs_single_same, 1);
                prof_census.ctxInc(&prof_census.ctx.merge_outputs_eq_left, 1);
                prof_census.ctxInc(&prof_census.ctx.merge_outputs_eq_right, 1);
            }
            const canonical = Value.string(lt);
            if (l_raw.bits == canonical.bits) return left_list;
            if (r_raw.bits == canonical.bits) return right_list;
            const one = [_]Value{canonical};
            return Value.list(try self.heap.addList(&one));
        }
        if (comptime prof.enabled) prof_census.ctxInc(&prof_census.ctx.merge_outputs_grew, 1);
        const pair = if (std.mem.order(u8, self.intern.get(lt), self.intern.get(rt)) == .lt)
            [_]Value{ Value.string(lt), Value.string(rt) }
        else
            [_]Value{ Value.string(rt), Value.string(lt) };
        return Value.list(try self.heap.addList(&pair));
    }

    var outputs: std.ArrayListUnmanaged(Value) = .empty;
    defer outputs.deinit(self.allocator);

    var li: usize = 0;
    while (li < left_n) : (li += 1) try appendUniqueContextOutput(self, &outputs, try self.heap.getListItem(left_id, li));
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

    const eq_l = left_n == outputs.items.len and outputsMatchList(self, outputs.items, left_id);
    const eq_r = right_n == outputs.items.len and outputsMatchList(self, outputs.items, right_id);
    if (comptime prof.enabled) {
        if (eq_l) prof_census.ctxInc(&prof_census.ctx.merge_outputs_eq_left, 1);
        if (eq_r) prof_census.ctxInc(&prof_census.ctx.merge_outputs_eq_right, 1);
        if (!eq_l and !eq_r) prof_census.ctxInc(&prof_census.ctx.merge_outputs_grew, 1);
    }
    if (eq_l) return left_list;
    if (eq_r) return right_list;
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
        if (existing.asInternId() == text) return;
    }
    try outputs.append(self.allocator, Value.string(text));
}

test "context semiring identities preserve sorted unique outputs across concat and interpolation" {
    const Engine = @import("../evaluator.zig").Engine;
    var ev = try Engine.init(std.testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    const single_ctx_concat = try ev.evaluate(
        \\let
        \\  d = builtins.derivation { name = "pkg"; outputs = [ "out" "dev" ]; system = "x86_64-linux"; builder = "/bin/sh"; };
        \\  s1 = d.outPath + "/bin";
        \\  s2 = "--prefix=" + d.outPath;
        \\  s3 = "pre:${d.outPath}:post";
        \\  c0 = builtins.getContext d.outPath;
        \\in builtins.getContext s1 == c0 && builtins.getContext s2 == c0 && builtins.getContext s3 == c0
    );
    try std.testing.expect(single_ctx_concat.asBool());

    const idempotent_and_union = try ev.evaluate(
        \\let
        \\  d = builtins.derivation { name = "pkg"; outputs = [ "out" "dev" "bin" ]; system = "x86_64-linux"; builder = "/bin/sh"; };
        \\  key = builtins.unsafeDiscardStringContext d.drvPath;
        \\  same = "${d.out}:${d.out}";
        \\  pair = "${d.out}:${d.dev}";
        \\  absorbed = "${pair}:${d.out}:${d.dev}";
        \\  triple = "${d.out}:${d.bin}:${d.dev}:${d.bin}";
        \\in (builtins.getContext same).${key}.outputs == [ "out" ]
        \\  && (builtins.getContext pair).${key}.outputs == [ "dev" "out" ]
        \\  && (builtins.getContext absorbed).${key}.outputs == [ "dev" "out" ]
        \\  && (builtins.getContext triple).${key}.outputs == [ "bin" "dev" "out" ]
    );
    try std.testing.expect(idempotent_and_union.asBool());
}

test "context semiring non-canonical appendContext still validates, dedups, and sorts" {
    const Engine = @import("../evaluator.zig").Engine;
    var ev = try Engine.init(std.testing.allocator, .{ .worker_count = 0 });
    defer ev.deinit();

    const normalized = try ev.evaluate(
        \\let
        \\  k = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-a.drv";
        \\  desc = { outputs = [ "z" "a" "z" ]; };
        \\  s = builtins.appendContext "x" { ${k} = desc; };
        \\  merged = s + s;
        \\in (builtins.getContext merged).${k}.outputs == [ "a" "z" ]
    );
    try std.testing.expect(normalized.asBool());

    const empty_desc = try ev.evaluate(
        \\let
        \\  k = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-a.drv";
        \\  a = builtins.appendContext "x" { ${k} = {}; };
        \\  b = builtins.appendContext "y" { ${k} = { outputs = [ "out" ]; }; };
        \\in (builtins.getContext (a + b)).${k}.outputs == [ "out" ]
        \\  && (builtins.getContext (b + a)).${k}.outputs == [ "out" ]
    );
    try std.testing.expect(empty_desc.asBool());

    const invalid_outputs =
        \\let
        \\  k = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-a.drv";
        \\  s = builtins.appendContext "x" { ${k} = { outputs = 42; }; };
        \\in s + s
    ;
    try std.testing.expectError(error.TypeError, ev.evaluate(invalid_outputs));

    const invalid_output_item =
        \\let
        \\  k = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-a.drv";
        \\  s = builtins.appendContext "x" { ${k} = { outputs = [ 1 ]; }; };
        \\in s + s
    ;
    try std.testing.expectError(error.TypeError, ev.evaluate(invalid_output_item));
}
