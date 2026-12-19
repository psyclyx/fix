//! Nix list builtins: length/head/tail, map/filter/concatMap/genList,
//! sort/partition/groupBy, foldl', elem/elemAt, seq/deepSeq, and
//! genericClosure.
//! map/genList/filter fan per-element apply-thunks out to worker fibers for
//! parallel evaluation (speculative and demand-safe).

const std = @import("std");
const VM = @import("../context.zig").VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const InternId = types.InternId;
const heap_mod = @import("runtime").heap;
const int_mod = @import("runtime").int;
const numeric = @import("runtime").numeric;
const shared = @import("shared.zig");
const strings = @import("strings.zig");
const attrsets = @import("attrsets.zig");
const deforestation = @import("deforestation.zig");
const vm_force = @import("../force.zig");
const vm_force_speculate = @import("../force_speculate.zig");
const vm_access = @import("../access.zig");
const vm_equality = @import("../equality.zig");
const vm_closures = @import("../closures.zig");
const vm_stack = @import("../stack.zig");
const vm_strings = @import("../strings.zig");
const rt_builtins = @import("runtime").builtins;
const Chunk = @import("../../bytecode.zig").chunk.Chunk;
const opcode_mod = @import("../../bytecode/opcode.zig");
const sort_mod = @import("sort.zig");
const prof = @import("../../probe.zig").prof;
const prof_census = @import("../../probe.zig").prof_census;
const prof_math = @import("../../probe.zig").prof_math;

fn listIsMappedOrGen(self: *const VM, items: []const Value) bool {
    if (items.len == 0 or !items[0].isThunk()) return false;
    const th = self.heap.getThunkAssumeValid(items[0].asObjectId());
    return th.targetKind() == .apply1 or
        (th.targetKind() == .bytecode and th.targetLeadingRacy(types.ChunkId) == self.registry.well_known.genlist_apply);
}

const isCallable = strings.isCallable;
const isPlainString = strings.isPlainString;
const stringTextInternId = strings.stringTextInternId;

pub fn builtinLength(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    if (!value.isList()) return error.TypeError;
    if (comptime prof.enabled) {
        if (try self.heap.peekFlatList(value.asObjectId())) |items| {
            if (listIsMappedOrGen(self, items)) {
                prof_census.ctxInc(&prof_math.fusion.cons_length_calls, 1);
                prof_census.ctxInc(&prof_math.fusion.cons_length_items, items.len);
            }
        }
    }
    return Value.int(@intCast(try self.heap.getListLen(value.asObjectId())));
}

pub fn builtinHead(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    if (!value.isList()) return error.TypeError;
    const list_id = value.asObjectId();
    if (try self.heap.getListLen(list_id) == 0) return error.IndexOutOfBounds;
    return vm_force.forceValue(self, try self.heap.getListItem(list_id, 0));
}

pub fn builtinTail(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    if (!value.isList()) return error.TypeError;
    const items = try self.heap.getList(value.asObjectId());
    if (items.len == 0) return error.IndexOutOfBounds;
    return Value.list(try self.heap.addList(items[1..]));
}

pub fn builtinConcatLists(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    if (!value.isList()) return error.TypeError;

    const list_id = value.asObjectId();
    const lists = try self.heap.getList(list_id);
    if (comptime prof.enabled) {
        if (listIsMappedOrGen(self, lists)) {
            prof_census.ctxInc(&prof_math.fusion.cons_concat_calls, 1);
            prof_census.ctxInc(&prof_math.fusion.cons_concat_items, lists.len);
        }
    }
    vm_force.forceListAccelerate(self, list_id, lists);
    const list_values = try self.allocator.alloc(Value, lists.len);
    defer self.allocator.free(list_values);
    // A forced outer thunk points at its result, but root the resolved lists
    // explicitly as well: this keeps the direct-builder contract independent
    // of how each outer element was represented.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    const n = lists.len;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const list_item = try self.heap.getListItem(list_id, i);
        const list = try vm_force.forceValue(self, list_item);
        if (!list.isList()) return error.TypeError;
        list_values[i] = list;
        vm_force.rootKeep(self, list);
    }

    return Value.list(try self.heap.addConcatenatedListValues(list_values));
}

pub fn builtinListToAttrs(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    if (!value.isList()) return error.TypeError;

    const list_id = value.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (n == 0) return Value.attrs(try self.heap.addAttrs(&.{}));
    if (self.heap.isVirtualList(list_id)) {
        if (try deforestation.tryListToAttrsStream(self, value, n)) |res| return res;
    }

    const items = try self.heap.getList(list_id);
    if (comptime prof.enabled) {
        if (listIsMappedOrGen(self, items)) {
            prof_census.ctxInc(&prof_math.fusion.cons_listtoattrs_calls, 1);
            prof_census.ctxInc(&prof_math.fusion.cons_listtoattrs_items, items.len);
        }
    }
    if (self.allowDemandFanout()) vm_force.forceListAttrsNameAccelerate(self, list_id, items);

    const name_id = try self.intern.wellKnown(.name);
    const value_id = try self.intern.wellKnown(.value);
    var entries: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer entries.deinit(self.allocator);
    try entries.ensureTotalCapacity(self.allocator, n);
    // Nix records each result attr's position as the position of the `value`
    // attribute inside the corresponding list element.
    var positions: std.ArrayListUnmanaged(heap_mod.AttrPosEntry) = .empty;
    defer positions.deinit(self.allocator);
    var entry_idx: shared.NameIndex = .{};

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        const item_value = try vm_force.forceValue(self, item);
        if (!item_value.isAttrs()) return error.TypeError;

        const item_id = item_value.asObjectId();
        const raw_name = (try vm_access.lookupAttrOpt(self, item_id, name_id)) orelse return error.MissingAttribute;
        const name_value = try vm_force.forceValue(self, raw_name);
        if (!isPlainString(name_value)) return error.TypeError;
        try vm_strings.rejectContext(self, name_value);
        // Constructive boundary: the name WILL exist, so heap-resident
        // text interns here.
        const name_intern = try vm_strings.stringNameId(self, name_value);
        const gop = try entry_idx.getOrPut(self.allocator, entries.items, name_intern);
        if (gop.found_existing) continue;

        entries.appendAssumeCapacity(.{
            .name = name_intern,
            .value = (try vm_access.lookupAttrOpt(self, item_id, value_id)) orelse return error.MissingAttribute,
        });
        if (self.heap.attrHasPositions(item_id)) {
            if (self.heap.getAttrPos(item_id, value_id)) |pos| {
                try positions.append(self.allocator, .{ .name = name_intern, .pos = pos });
            }
        }
    }

    if (positions.items.len == 0) return Value.attrs(try self.heap.addAttrs(entries.items));
    return Value.attrs(try self.heap.addAttrsWithPositions(entries.items, positions.items));
}

pub fn callComparator(self: *VM, cmp: Value, left: Value, right: Value) !bool {
    const result = try vm_force.forceValue(self, try vm_closures.callValue2(self, cmp, left, right));
    if (!result.isBool()) return error.TypeError;
    return result.asBool();
}

/// A hashcode for a forced `genericClosure` key that respects
/// `valuesEqualForced`: equal keys MUST share a hashcode (collisions are
/// fine — they fall back to an exact compare). Numerics hash by their
/// float value (so `1 == 1.0` and the int/float merge rule both hold),
/// with `-0.0` normalized to `0.0`. String-likes hash by their canonical
/// text intern id (string equality is id equality). Compound keys
/// (lists/attrs/closures/...) share one sentinel bucket and are exhaustively
/// compared without inflating the simple-key buckets.
fn gcKeyMix(tag: u64, x: u64) u64 {
    var h = (tag *% 0x9E3779B97F4A7C15) ^ x;
    h *%= 0xC2B2AE3D27D4EB4F;
    return h ^ (h >> 31);
}

fn gcKeyHashCode(self: *VM, key: Value) !u64 {
    if (numeric.isNumeric(key)) {
        const f = try numeric.toFloat(key, self.heap);
        const norm: f64 = if (f == 0.0) 0.0 else f; // collapse -0.0 -> 0.0
        return gcKeyMix(1, @bitCast(norm));
    }
    if (vm_equality.isStringComparable(key)) {
        // Content hash, not intern id: equal keys MUST share a hashcode,
        // and a heap-resident string can be byte-equal to an interned one
        // while having no id at all.
        return gcKeyMix(2, std.hash.Wyhash.hash(0, try vm_strings.stringBytes(self, key)));
    }
    return switch (key.kind()) {
        .null => 3,
        .bool_false => 4,
        .bool_true => 5,
        else => 6, // compound: shared sentinel bucket, exhaustively compared
    };
}

/// Nix's ordering classes, as `CompareValues` sees them: numbers order with
/// numbers, strings with strings, paths with paths, lists lexicographically
/// with lists, and nothing else orders at all. Strings carrying context are
/// ordinary strings here — only `path` is set apart.
const KeyOrder = enum { number, string, path, list, unorderable };

fn keyOrder(key: Value) KeyOrder {
    if (numeric.isNumeric(key)) return .number;
    if (key.isPath()) return .path;
    if (vm_equality.isStringComparable(key)) return .string;
    if (key.isList()) return .list;
    return .unorderable;
}

/// Errors exactly where Nix's `CompareValues` would on this pair, without
/// computing the ordering itself — the answer only gates the insert.
fn requireOrderableKeys(self: *VM, key: Value, other: Value) anyerror!void {
    const order = keyOrder(key);
    if (order == .unorderable or order != keyOrder(other)) return error.TypeError;
    if (order != .list) return;
    return requireOrderableLists(self, key, other);
}

/// Lists order element-wise, so an element pair can be unorderable in turn.
/// Equal elements are skipped, so equal-but-unorderable ones (two identical
/// attrsets) don't spuriously error — same rule as `equality.compareValues`.
fn requireOrderableLists(self: *VM, key: Value, other: Value) anyerror!void {
    const left_id = key.asObjectId();
    const right_id = other.asObjectId();
    const n = @min(try self.heap.getListLen(left_id), try self.heap.getListLen(right_id));
    var i: usize = 0;
    while (i < n) : (i += 1) {
        // Re-fetch each element by index: forcing one can move the segment.
        const left = try vm_force.forceValue(self, try self.heap.getListItem(left_id, i));
        const right = try vm_force.forceValue(self, try self.heap.getListItem(right_id, i));
        if (try vm_equality.valuesEqual(self, left, right)) continue;
        return requireOrderableKeys(self, left, right);
    }
}

/// O(1)-amortized deduplication for `genericClosure` keys. Buckets use
/// `gcKeyHashCode`; membership is confirmed by `valuesEqualForced`.
pub const GcKeySet = struct {
    index: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(Value)) = .empty,
    seen: vm_equality.EqualityPairSet = .empty,
    /// Any one key already in the set, plus its order class. Nix stores keys
    /// in an ORDERED set, so every insertion into a non-empty set compares
    /// the new key against at least one resident key and fails when that pair
    /// has no ordering. A mismatch errors on the spot, so all resident keys
    /// share one class and a single representative decides exactly as the
    /// tree does. Caching the class keeps the check to one classification per
    /// key; only list keys need the representative value itself.
    representative: ?Value = null,
    representative_order: KeyOrder = undefined,

    pub fn deinit(self: *GcKeySet, allocator: std.mem.Allocator) void {
        var it = self.index.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        self.index.deinit(allocator);
        self.seen.deinit(allocator);
    }

    /// True if `key` was already present (skip it); otherwise inserts it
    /// and returns false.
    fn contains(self: *GcKeySet, vm: *VM, key: Value) !bool {
        // Before dedup: Nix orders first, and can only conclude equality from
        // the very comparison it would have failed on.
        if (self.representative) |rep| {
            const order = keyOrder(key);
            if (order == .unorderable or order != self.representative_order) return error.TypeError;
            if (order == .list) try requireOrderableLists(vm, key, rep);
        } else {
            self.representative = key;
            self.representative_order = keyOrder(key);
        }
        const hc = try gcKeyHashCode(vm, key);
        const gop = try self.index.getOrPut(vm.allocator, hc);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |stored| {
            self.seen.clearRetainingCapacity();
            if (try vm_equality.valuesEqualForced(vm, key, stored, &self.seen)) return true;
        }
        try gop.value_ptr.append(vm.allocator, key);
        return false;
    }
};

pub fn genericClosureAppend(
    self: *VM,
    key_name: InternId,
    item: Value,
    result: *std.ArrayListUnmanaged(Value),
    keys: *GcKeySet,
) !void {
    const forced = try vm_force.forceValue(self, item);
    if (!forced.isAttrs()) return error.TypeError;
    const key = try vm_force.forceValue(self, try self.heap.getAttrValue(forced.asObjectId(), key_name));
    if (try keys.contains(self, key)) return;
    try result.append(self.allocator, item);
}

pub fn builtinElemAt(self: *VM, list_arg: Value, index_arg: Value) !Value {
    const list = try vm_force.forceValue(self, list_arg);
    const index = try vm_force.forceValue(self, index_arg);
    if (!list.isList() or !int_mod.isAnyInt(index)) return error.TypeError;
    const idx = int_mod.get(index, self.heap);
    if (idx < 0) return error.IndexOutOfBounds;

    const list_id = list.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (idx > std.math.maxInt(usize)) return error.IndexOutOfBounds;
    const i: usize = @intCast(idx);
    if (i >= n) return error.IndexOutOfBounds;
    return vm_force.forceValue(self, try self.heap.getListItem(list_id, i));
}

pub fn builtinElem(self: *VM, needle: Value, list_arg: Value) !Value {
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    return Value.boolVal(try vm_equality.listContainsValue(self, needle, list.asObjectId()));
}

// seq/deepSeq are general forcing operations, not list-specific, but they
// live here grouped as sequence operations.
pub fn builtinSeq(self: *VM, first: Value, second: Value) !Value {
    _ = try vm_force.forceValue(self, first);
    return vm_force.forceValue(self, second);
}

pub fn builtinDeepSeq(self: *VM, first: Value, second: Value) !Value {
    try vm_force.forceDeep(self, first);
    return vm_force.forceValue(self, second);
}

/// True iff a 1-arg Nix closure unconditionally forces its parameter
/// (directly via `strict_param` or one-level forwarding `strictViaUpvalue`).
/// Note: `Chunk.strict_params` is always 0 for `arity == 1`; arity-1 strictness
/// lives on `ChunkSlot.strict_param`.
pub fn closure1ForcesArg(self: *VM, closure: vm_closures.ClosureRef) bool {
    const slot = self.registry.slot(closure.chunk_id) orelse return false;
    if (slot.strict_param) return true;
    if (slot.strictViaUpvalue()) |idx| {
        if (idx < closure.upvalues.len) {
            const f = closure.upvalues[idx];
            if (f.isNixClosure()) {
                const fcl = vm_closures.closureRef(self, f) catch return false;
                const fslot = self.registry.slot(fcl.chunk_id) orelse return false;
                return fslot.strict_param;
            }
        }
    }
    return false;
}

const TrivialFunc1 = union(enum) {
    identity,
    constant: Value,
};

/// Classify trivial 1-arg lambdas whose body needs no VM frame:
/// - identity `i: i` (`loc_get_ret #0; halt`)
/// - constant literal `_: C` (`push_const_ret #idx; halt` or `push_null/true/false; ret; halt`)
/// - constant non-thunk capture `_: up` (`up_get_ret #idx; halt`, outside incremental mode)
fn classifyTrivialFunc1(self: *const VM, func: Value) ?TrivialFunc1 {
    if (func.isFunction()) {
        const slot = self.registry.slot(func.asFunctionChunkId()) orelse return null;
        const ch = slot.ptr;
        if (ch.arity != 1 or ch.code.len < 3) return null;
        const op0: opcode_mod.OpCode = @fromBackingInt(@intCast(ch.code[0]));
        if (op0 == .loc_get_ret and ch.code.len == 3 and ch.code[1] == 0 and
            @as(opcode_mod.OpCode, @fromBackingInt(@intCast(ch.code[2]))) == .halt)
        {
            return .identity;
        }
        if (op0 == .push_const_ret and ch.code.len == 4 and
            @as(opcode_mod.OpCode, @fromBackingInt(@intCast(ch.code[3]))) == .halt)
        {
            const idx = std.mem.readInt(u16, ch.code[1..3], .little);
            if (idx < ch.constants.len) return .{ .constant = ch.constants[idx] };
        }
        if ((op0 == .push_null or op0 == .push_true or op0 == .push_false) and ch.code.len == 3 and
            @as(opcode_mod.OpCode, @fromBackingInt(@intCast(ch.code[1]))) == .ret and
            @as(opcode_mod.OpCode, @fromBackingInt(@intCast(ch.code[2]))) == .halt)
        {
            return .{ .constant = switch (op0) {
                .push_null => Value.null_val,
                .push_true => Value.boolVal(true),
                .push_false => Value.boolVal(false),
                else => unreachable,
            } };
        }
        return null;
    }
    if (self.incremental == null and func.isClosure()) {
        const cl = self.heap.getClosure(func.asObjectId()) catch return null;
        const slot = self.registry.slot(cl.chunk_id) orelse return null;
        const ch = slot.ptr;
        if (ch.arity == 1 and ch.code.len == 4 and
            @as(opcode_mod.OpCode, @fromBackingInt(@intCast(ch.code[0]))) == .up_get_ret and
            @as(opcode_mod.OpCode, @fromBackingInt(@intCast(ch.code[3]))) == .halt)
        {
            const idx = std.mem.readInt(u16, ch.code[1..3], .little);
            if (idx < cl.upvalues.len and !cl.upvalues[idx].isThunk()) {
                return .{ .constant = cl.upvalues[idx] };
            }
        }
    }
    return null;
}

/// Hoisted 1-arg callable for fused list/string loops: resolves trivial
/// identity/constant lambdas, 1-arg Nix closures, and saturated multi-arg
/// partial applications once outside the loop.
pub const HoistedFunc1 = union(enum) {
    identity,
    constant: Value,
    closure1: struct {
        closure: vm_closures.ClosureRef,
        chunk: *const Chunk,
        strict_arg: bool,
    },
    pap_sat: struct {
        closure: vm_closures.ClosureRef,
        chunk: *const Chunk,
        pa_args: []const Value,
    },
    generic: Value,
};

pub fn hoistFunc1(self: *VM, func: Value) !HoistedFunc1 {
    if (classifyTrivialFunc1(self, func)) |triv| {
        return switch (triv) {
            .identity => .identity,
            .constant => |v| .{ .constant = v },
        };
    }
    if (func.isNixClosure()) {
        const closure = try vm_closures.closureRef(self, func);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 1) {
            return .{ .closure1 = .{
                .closure = closure,
                .chunk = ch,
                .strict_arg = closure1ForcesArg(self, closure),
            } };
        }
    } else if (func.isPartialApp()) {
        const pa = try self.heap.getPartialApp(func.asObjectId());
        if (pa.func.isNixClosure()) {
            const closure = try vm_closures.closureRef(self, pa.func);
            const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
            if (pa.args.len + 1 == ch.arity) {
                return .{ .pap_sat = .{
                    .closure = closure,
                    .chunk = ch,
                    .pa_args = pa.args,
                } };
            }
        }
    }
    return .{ .generic = func };
}

pub fn evalHoistedFunc1(self: *VM, hf: HoistedFunc1, item: Value) !Value {
    switch (hf) {
        .identity => return vm_force.forceValue(self, item),
        .constant => |val| return val,
        .closure1 => |cl| {
            const arg = if (cl.strict_arg) try vm_force.forceValue(self, item) else item;
            try vm_stack.push(self, arg);
            return vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 1, cl.closure.upvalues, cl.closure.owner, true);
        },
        .pap_sat => |ps| {
            const args_base = self.sp;
            for (ps.pa_args) |a| try vm_stack.push(self, a);
            try vm_stack.push(self, item);
            vm_closures.forceStrictArgs(self, ps.chunk, args_base, ps.chunk.arity) catch |err| {
                self.sp = args_base;
                return err;
            };
            return vm_closures.runIsolatedFrame(self, ps.chunk, ps.closure.chunk_id, ps.chunk.arity, ps.closure.upvalues, ps.closure.owner, true);
        },
        .generic => |func| return vm_closures.callValue(self, func, item),
    }
}

/// Hoisted predicate classification for `filter`/`all`/`any`/`partition`:
/// resolves builtin type predicates, 1-arg Nix closures, and saturated PAPs
/// once outside the loop instead of paying `callValue` + root-scope + registry
/// lookup per item.
pub const HoistedPred = union(enum) {
    is_attrs,
    is_list,
    is_string,
    is_int,
    is_bool,
    is_null,
    is_float,
    is_path,
    closure1: struct {
        closure: vm_closures.ClosureRef,
        chunk: *const Chunk,
        strict_arg: bool,
    },
    pap_sat: struct {
        closure: vm_closures.ClosureRef,
        chunk: *const Chunk,
        pa_args: []const Value,
    },
    generic: Value,
};

pub fn predForcesArg(hp: HoistedPred) bool {
    return switch (hp) {
        .is_attrs, .is_list, .is_string, .is_int, .is_bool, .is_null, .is_float, .is_path => true,
        .closure1 => |cl| cl.strict_arg,
        .pap_sat, .generic => false,
    };
}

pub fn hoistPred(self: *VM, pred: Value) !HoistedPred {
    if (pred.isBuiltin()) {
        return switch (@as(rt_builtins.BuiltinId, @fromBackingInt(@intCast(pred.asBuiltinId())))) {
            .isAttrs => .is_attrs,
            .isList => .is_list,
            .isString => .is_string,
            .isInt => .is_int,
            .isBool => .is_bool,
            .isNull => .is_null,
            .isFloat => .is_float,
            .isPath => .is_path,
            else => .{ .generic = pred },
        };
    }
    if (pred.isNixClosure()) {
        const closure = try vm_closures.closureRef(self, pred);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 1) {
            return .{ .closure1 = .{
                .closure = closure,
                .chunk = ch,
                .strict_arg = closure1ForcesArg(self, closure),
            } };
        }
    } else if (pred.isPartialApp()) {
        const pa = try self.heap.getPartialApp(pred.asObjectId());
        if (pa.func.isNixClosure()) {
            const closure = try vm_closures.closureRef(self, pa.func);
            const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
            if (pa.args.len + 1 == ch.arity) {
                return .{ .pap_sat = .{
                    .closure = closure,
                    .chunk = ch,
                    .pa_args = pa.args,
                } };
            }
        }
    }
    return .{ .generic = pred };
}

pub fn evalHoistedPred(self: *VM, hp: HoistedPred, item: Value) !bool {
    switch (hp) {
        .is_attrs => return (try vm_force.forceValue(self, item)).isAttrs(),
        .is_list => return (try vm_force.forceValue(self, item)).isList(),
        .is_string => return isPlainString(try vm_force.forceValue(self, item)),
        .is_int => return int_mod.isAnyInt(try vm_force.forceValue(self, item)),
        .is_bool => return (try vm_force.forceValue(self, item)).isBool(),
        .is_null => return (try vm_force.forceValue(self, item)).isNull(),
        .is_float => return (try vm_force.forceValue(self, item)).isFloat(),
        .is_path => return (try vm_force.forceValue(self, item)).isPath(),
        .closure1 => |cl| {
            const arg = if (cl.strict_arg) try vm_force.forceValue(self, item) else item;
            try vm_stack.push(self, arg);
            const raw = try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 1, cl.closure.upvalues, cl.closure.owner, true);
            const result = try vm_force.forceValue(self, raw);
            if (!result.isBool()) return error.TypeError;
            return result.asBool();
        },
        .pap_sat => |ps| {
            const args_base = self.sp;
            for (ps.pa_args) |a| try vm_stack.push(self, a);
            try vm_stack.push(self, item);
            vm_closures.forceStrictArgs(self, ps.chunk, args_base, ps.chunk.arity) catch |err| {
                self.sp = args_base;
                return err;
            };
            const raw = try vm_closures.runIsolatedFrame(self, ps.chunk, ps.closure.chunk_id, ps.chunk.arity, ps.closure.upvalues, ps.closure.owner, true);
            const result = try vm_force.forceValue(self, raw);
            if (!result.isBool()) return error.TypeError;
            return result.asBool();
        },
        .generic => |pred| {
            const result = try vm_force.forceValue(self, try vm_closures.callValue(self, pred, item));
            if (!result.isBool()) return error.TypeError;
            return result.asBool();
        },
    }
}

pub fn builtinAll(self: *VM, pred_arg: Value, list_arg: Value) !Value {
    const pred = try shared.forceFunction(self, pred_arg);
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (comptime prof.enabled) {
        if (try self.heap.peekFlatList(list_id)) |items| {
            if (listIsMappedOrGen(self, items)) {
                prof_census.ctxInc(&prof_math.fusion.cons_any_all_calls, 1);
                prof_census.ctxInc(&prof_math.fusion.cons_any_all_items, items.len);
            }
        }
    }
    const pred_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, pred_scope);
    vm_force.rootKeep(self, pred);
    if (self.heap.isVirtualList(list_id)) {
        if (try deforestation.tryAllOrAnyStream(self, pred, list, n, false)) |res| return res;
    }
    const hp = try hoistPred(self, pred);

    switch (hp) {
        .closure1 => |cl| {
            const strict_arg = cl.strict_arg;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                const arg = if (strict_arg) try vm_force.forceValue(self, item) else item;
                try vm_stack.push(self, arg);
                const raw = try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 1, cl.closure.upvalues, cl.closure.owner, true);
                const result = try vm_force.forceValue(self, raw);
                if (!result.isBool()) return error.TypeError;
                if (!result.asBool()) return Value.boolVal(false);
            }
        },
        else => {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                if (!try evalHoistedPred(self, hp, item)) return Value.boolVal(false);
            }
        },
    }
    return Value.boolVal(true);
}

pub fn builtinAny(self: *VM, pred_arg: Value, list_arg: Value) !Value {
    const pred = try shared.forceFunction(self, pred_arg);
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (comptime prof.enabled) {
        if (try self.heap.peekFlatList(list_id)) |items| {
            if (listIsMappedOrGen(self, items)) {
                prof_census.ctxInc(&prof_math.fusion.cons_any_all_calls, 1);
                prof_census.ctxInc(&prof_math.fusion.cons_any_all_items, items.len);
            }
        }
    }
    const pred_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, pred_scope);
    vm_force.rootKeep(self, pred);
    if (self.heap.isVirtualList(list_id)) {
        if (try deforestation.tryAllOrAnyStream(self, pred, list, n, true)) |res| return res;
    }
    const hp = try hoistPred(self, pred);

    switch (hp) {
        .closure1 => |cl| {
            const strict_arg = cl.strict_arg;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                const arg = if (strict_arg) try vm_force.forceValue(self, item) else item;
                try vm_stack.push(self, arg);
                const raw = try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 1, cl.closure.upvalues, cl.closure.owner, true);
                const result = try vm_force.forceValue(self, raw);
                if (!result.isBool()) return error.TypeError;
                if (result.asBool()) return Value.boolVal(true);
            }
        },
        else => {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                if (try evalHoistedPred(self, hp, item)) return Value.boolVal(true);
            }
        },
    }
    return Value.boolVal(false);
}

pub fn builtinFilter(self: *VM, pred_arg: Value, list_arg: Value) !Value {
    // Like `map` and `sort`, an empty list is returned before the predicate
    // is forced.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (n == 0) return list;
    const pred = try shared.forceFunction(self, pred_arg);
    if (self.heap.isVirtualList(list_id)) {
        if (try deforestation.tryFilterStream(self, pred, list, n)) |res| return res;
    }

    var out: std.ArrayListUnmanaged(Value) = .empty;
    defer out.deinit(self.allocator);

    const pred_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, pred_scope);
    vm_force.rootKeep(self, pred);

    const items = try self.heap.getList(list_id);
    if (comptime prof.enabled) {
        if (listIsMappedOrGen(self, items)) {
            prof_census.ctxInc(&prof_math.fusion.cons_filter_calls, 1);
            prof_census.ctxInc(&prof_math.fusion.cons_filter_items, items.len);
        }
    }
    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, pred))
    {
        const pred_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(pred_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const item = try self.heap.getListItem(list_id, i);
            const tid = try self.heap.addApply1Thunk(pred, item);
            pred_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(pred_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, pred_thunks);
        i = 0;
        while (i < n) : (i += 1) {
            const result = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            if (!result.isBool()) return error.TypeError;
            if (result.asBool()) try out.append(self.allocator, try self.heap.getListItem(list_id, i));
        }
        return Value.list(try self.heap.addList(out.items));
    }

    vm_force.forceListAccelerate(self, list_id, items);
    const hp = try hoistPred(self, pred);

    switch (hp) {
        .is_string => {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                const forced = try vm_force.forceValue(self, item);
                if (isPlainString(forced)) try out.append(self.allocator, if (self.incremental == null) forced else item);
            }
        },
        .closure1 => |cl| {
            const strict_arg = cl.strict_arg;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                const arg = if (strict_arg) try vm_force.forceValue(self, item) else item;
                try vm_stack.push(self, arg);
                const raw = try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 1, cl.closure.upvalues, cl.closure.owner, true);
                const result = try vm_force.forceValue(self, raw);
                if (!result.isBool()) return error.TypeError;
                if (result.asBool()) try out.append(self.allocator, if (strict_arg and self.incremental == null) arg else item);
            }
        },
        else => {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                if (try evalHoistedPred(self, hp, item)) try out.append(self.allocator, item);
            }
        },
    }

    return Value.list(try self.heap.addList(out.items));
}

pub fn builtinMap(self: *VM, fn_arg: Value, list_arg: Value) !Value {
    // Nix forces the list first and returns an empty one as it is, without
    // forcing the function: `map (throw "f") [ ]` is `[ ]`.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const len = try self.heap.getListLen(list_id);
    if (len == 0) return list;
    const func = try shared.forceFunction(self, fn_arg);

    const speculatable = vm_force_speculate.isSpeculatableMapFunc(self, func);
    const submit_spec = !self.solo and self.incremental == null and speculatable;
    if (!submit_spec and len <= std.math.maxInt(u32) and
        (self.heap.isVirtualList(list_id) or
            len >= heap_mod.list_lazy_min_size or
            (len >= heap_mod.list_pure_lazy_min_size and deforestation.isPureStreamFunc(self, func))))
    {
        return Value.list(try self.heap.addMappedList(list_id, @intCast(len), func));
    }

    const items = try self.heap.getList(list_id);
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_math.fusion.map_calls, 1);
        prof_census.ctxInc(&prof_math.fusion.map_items, items.len);
        if (listIsMappedOrGen(self, items)) {
            prof_census.ctxInc(&prof_math.fusion.cons_map_calls, 1);
            prof_census.ctxInc(&prof_math.fusion.cons_map_items, items.len);
        }
    }
    const out = try self.allocator.alloc(Value, items.len);
    defer self.allocator.free(out);

    for (items, out) |item, *mapped| {
        const tid = try self.heap.addApply1Thunk(func, item);
        if (speculatable) _ = self.workers.submitSpeculativeThunk(tid, self.workerId());
        mapped.* = Value.thunk(tid);
    }
    return Value.list(try self.heap.addList(out));
}

pub fn builtinMapValue(self: *VM, func_arg: Value, item_arg: Value) !Value {
    const func = try vm_force.forceValue(self, func_arg);
    return vm_closures.callValue(self, func, item_arg);
}

pub fn builtinConcatMap(self: *VM, fn_arg: Value, list_arg: Value) !Value {
    const func = try shared.forceFunction(self, fn_arg);
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;
    if (n == 0) return Value.list(try self.heap.addList(&.{}));
    const mapped_lists = try self.allocator.alloc(Value, n);
    defer self.allocator.free(mapped_lists);
    // GC: mapped_lists holds NEW lists produced by `func` — not reachable
    // through any argument — across later iterations' forces. Root each one.
    // The final direct heap builder copies their elements exactly once.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, func);
    if (!self.solo and self.incremental == null and n >= 8 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, func))
    {
        const apply_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(apply_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const item = try self.heap.getListItem(list_id, i);
            const tid = try self.heap.addApply1Thunk(func, item);
            apply_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(apply_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, apply_thunks);
        i = 0;
        while (i < n) : (i += 1) {
            const mapped = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            if (!mapped.isList()) return error.TypeError;
            vm_force.rootKeep(self, mapped);
            mapped_lists[i] = mapped;
        }
        return Value.list(try self.heap.addConcatenatedListValues(mapped_lists));
    }
    vm_force.forceListAccelerate(self, list_id, items);
    const hf = try hoistFunc1(self, func);
    switch (hf) {
        .closure1 => |cl| {
            const strict_arg = cl.strict_arg;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                const arg = if (strict_arg) try vm_force.forceValue(self, item) else item;
                try vm_stack.push(self, arg);
                const raw = try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 1, cl.closure.upvalues, cl.closure.owner, true);
                const mapped = try vm_force.forceValue(self, raw);
                if (!mapped.isList()) return error.TypeError;
                vm_force.rootKeep(self, mapped);
                mapped_lists[i] = mapped;
            }
        },
        else => {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                const mapped = try vm_force.forceValue(self, try evalHoistedFunc1(self, hf, item));
                if (!mapped.isList()) return error.TypeError;
                vm_force.rootKeep(self, mapped);
                mapped_lists[i] = mapped;
            }
        },
    }
    return Value.list(try self.heap.addConcatenatedListValues(mapped_lists));
}

pub fn builtinGenList(self: *VM, fn_arg: Value, count_arg: Value) !Value {
    const count = try vm_force.forceValue(self, count_arg);
    if (!int_mod.isAnyInt(count)) return error.TypeError;
    const count_i = int_mod.get(count, self.heap);
    if (count_i < 0 or count_i > std.math.maxInt(usize)) return error.TypeError;
    // Forced even for a length of 0, as in Nix.
    const func = try shared.forceFunction(self, fn_arg);

    const len: usize = @intCast(count_i);
    if (len == 0) return Value.list(try self.heap.addList(&.{}));
    if (comptime prof.enabled) {
        prof_census.ctxInc(&prof_math.fusion.genlist_calls, 1);
        prof_census.ctxInc(&prof_math.fusion.genlist_items, len);
    }

    // Direct fast paths for trivial 1-arg lambdas (`i: i`, `_: C`) — avoids
    // allocating `len` `genlist_apply` thunks + `len` forced frames on the
    // pervasive `builtins.genList (i: i) n` idiom.
    if (classifyTrivialFunc1(self, func)) |triv| {
        const out = try self.allocator.alloc(Value, len);
        defer self.allocator.free(out);
        switch (triv) {
            .identity => for (out, 0..) |*value, i| {
                value.* = Value.int(@intCast(i));
            },
            .constant => |lit| @memset(out, lit),
        }
        return Value.list(try self.heap.addList(out));
    }

    const speculatable = vm_force_speculate.isSpeculatableMapFunc(self, func);
    const submit_spec = !self.solo and self.incremental == null and speculatable;
    if (!submit_spec and len <= std.math.maxInt(u32) and
        (len >= heap_mod.list_lazy_min_size or
            (len >= heap_mod.list_pure_lazy_min_size and deforestation.isPureStreamFunc(self, func))))
    {
        return Value.list(try self.heap.addGenList(@intCast(len), func));
    }

    const out = try self.allocator.alloc(Value, len);
    defer self.allocator.free(out);

    // Each element is an inline `.apply1` thunk `(func, index)`. Submit heavy
    // user functions for speculative forcing.
    for (out, 0..) |*value, i| {
        // Abandon a speculative genList of a never-demanded result rather
        // than allocate the whole list (see force.specBailRequested).
        if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
        const tid = try self.heap.addApply1Thunk(func, Value.int(@intCast(i)));
        if (speculatable) _ = self.workers.submitSpeculativeThunk(tid, self.workerId());
        value.* = Value.thunk(tid);
    }
    return Value.list(try self.heap.addList(out));
}

pub fn builtinSort(self: *VM, cmp_arg: Value, list_arg: Value) !Value {
    return sort_mod.builtinSort(self, cmp_arg, list_arg);
}

pub fn builtinPartition(self: *VM, pred_arg: Value, list_arg: Value) !Value {
    const pred = try shared.forceFunction(self, pred_arg);
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    var right: std.ArrayListUnmanaged(Value) = .empty;
    defer right.deinit(self.allocator);
    var wrong: std.ArrayListUnmanaged(Value) = .empty;
    defer wrong.deinit(self.allocator);

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    vm_force.forceListAccelerate(self, list_id, items);
    const pred_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, pred_scope);
    vm_force.rootKeep(self, pred);
    const hp = try hoistPred(self, pred);
    const n = items.len;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        // Nix forces each element before handing it to the predicate.
        _ = try vm_force.forceValue(self, item);
        if (try evalHoistedPred(self, hp, item)) {
            try right.append(self.allocator, item);
        } else {
            try wrong.append(self.allocator, item);
        }
    }

    const entries = [_]heap_mod.AttrEntry{
        .{ .name = try self.intern.intern("right"), .value = Value.list(try self.heap.addList(right.items)) },
        .{ .name = try self.intern.intern("wrong"), .value = Value.list(try self.heap.addList(wrong.items)) },
    };
    return Value.attrs(try self.heap.addAttrs(&entries));
}

pub fn builtinGroupBy(self: *VM, fn_arg: Value, list_arg: Value) !Value {
    const func = try shared.forceFunction(self, fn_arg);
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;
    if (n == 0) return Value.attrs(try self.heap.addAttrs(&.{}));

    // O(N) two-pass counting-sort scatter: avoids allocating one heap
    // `ArrayList` per distinct group key (which dominates large option-merge
    // groupings where most keys have 1 element).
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
    var group_idx: shared.NameIndex = .{};
    defer group_idx.deinit(self.allocator);

    const pairs = try self.allocator.alloc(Pair, n);
    defer self.allocator.free(pairs);

    vm_force.forceListAccelerate(self, list_id, items);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        const key = try vm_force.forceValue(self, try vm_closures.callValue(self, func, item));
        if (!isPlainString(key)) return error.TypeError;
        try vm_strings.rejectContext(self, key);
        // Constructive name boundary: groupBy keys become attr names.
        const key_id = try vm_strings.stringNameId(self, key);
        const gop = try group_idx.getOrPut(self.allocator, groups.items, key_id);
        if (!gop.found_existing) {
            try groups.append(self.allocator, .{ .name = key_id, .count = 1 });
        } else {
            groups.items[gop.index].count += 1;
        }
        pairs[i] = .{ .group = @intCast(gop.index), .value = item };
    }

    const flat_vals = try self.allocator.alloc(Value, n);
    defer self.allocator.free(flat_vals);

    var offset: u32 = 0;
    for (groups.items) |*g| {
        g.cursor = offset;
        offset += g.count;
    }
    for (pairs) |p| {
        const g = &groups.items[p.group];
        flat_vals[g.cursor] = p.value;
        g.cursor += 1;
    }

    const entries = try self.allocator.alloc(heap_mod.AttrEntry, groups.items.len);
    defer self.allocator.free(entries);

    for (groups.items, entries) |group, *entry| {
        const start = group.cursor - group.count;
        entry.* = .{
            .name = group.name,
            .value = Value.list(try self.heap.addList(flat_vals[start..group.cursor])),
        };
    }
    return Value.attrs(try self.heap.addAttrs(entries));
}

pub fn builtinGenericClosure(self: *VM, arg: Value) !Value {
    const attrs = try vm_force.forceValue(self, arg);
    if (!attrs.isAttrs()) return error.TypeError;

    const start_set = try vm_force.forceValue(self, try self.heap.getAttrValue(attrs.asObjectId(), try self.intern.intern("startSet")));
    if (!start_set.isList()) return error.TypeError;
    // As in Nix, the closure of nothing is the start set itself, and
    // `operator` is neither looked up nor forced.
    if (try self.heap.getListLen(start_set.asObjectId()) == 0) return start_set;
    const operator = try vm_force.forceValue(self, try self.heap.getAttrValue(attrs.asObjectId(), try self.intern.intern("operator")));

    var result: std.ArrayListUnmanaged(Value) = .empty;
    defer result.deinit(self.allocator);
    var keys: GcKeySet = .{};
    defer keys.deinit(self.allocator);

    // GC: `result` (a Zig-side list) holds items from `start_set` (reachable
    // through the arg) and from NEW lists `operator` produces, read back across
    // later forces. Root each produced list so its items — and thus `result`'s
    // contents and the `keys` set — stay alive.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);

    const key_name = try self.intern.intern("key");
    const start_id = start_set.asObjectId();
    const start_n = try self.heap.getListLen(start_id);
    var s: usize = 0;
    while (s < start_n) : (s += 1) {
        const item = try self.heap.getListItem(start_id, s);
        try genericClosureAppend(self, key_name, item, &result, &keys);
    }

    var index: usize = 0;
    while (index < result.items.len) : (index += 1) {
        const produced = try vm_force.forceValue(self, try vm_closures.callValue(self, operator, result.items[index]));
        if (!produced.isList()) return error.TypeError;
        vm_force.rootKeep(self, produced);
        const produced_id = produced.asObjectId();
        const produced_n = try self.heap.getListLen(produced_id);
        var p: usize = 0;
        while (p < produced_n) : (p += 1) {
            const item = try self.heap.getListItem(produced_id, p);
            try genericClosureAppend(self, key_name, item, &result, &keys);
        }
    }

    return Value.list(try self.heap.addList(result.items));
}

pub fn builtinFoldlStrict(self: *VM, op_arg: Value, nul_arg: Value, list_arg: Value) !Value {
    const op = try shared.forceFunction(self, op_arg);
    // The initial accumulator stays lazy — Nix's foldl' is not strict in the
    // seed, so `foldl' (_: x: x) (throw "…") xs` never forces the throw. Only
    // each op *result* is forced, below.
    var acc = nul_arg;
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (n == 0) return vm_force.forceValue(self, acc);
    if (self.heap.isVirtualList(list_id)) {
        if (try deforestation.tryFoldlStream(self, op, acc, list, n)) |res| return res;
    }

    const items = try self.heap.getList(list_id);
    if (comptime prof.enabled) {
        if (listIsMappedOrGen(self, items)) {
            prof_census.ctxInc(&prof_math.fusion.cons_foldl_calls, 1);
            prof_census.ctxInc(&prof_math.fusion.cons_foldl_items, items.len);
        }
    }
    vm_force.forceListAccelerate(self, list_id, items);
    const op_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, op_scope);
    vm_force.rootKeep(self, op);
    const acc_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, acc_scope);

    // Fast path: hoist Nix closure + chunk lookup outside the loop to skip
    // per-iteration PartialApp allocation, closureRef, and registry lookup.
    if (op.isNixClosure()) {
        const closure = try vm_closures.closureRef(self, op);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 2) {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                const args_base = self.sp;
                try vm_stack.push(self, acc);
                try vm_stack.push(self, item);
                vm_closures.forceStrictArgs(self, ch, args_base, 2) catch |err| {
                    self.sp = args_base;
                    return err;
                };
                const raw = try vm_closures.runIsolatedFrame(self, ch, closure.chunk_id, 2, closure.upvalues, closure.owner, true);
                acc = try vm_force.forceValue(self, raw);
                vm_force.rootsEnd(self, acc_scope);
                vm_force.rootKeep(self, acc);
            }
            return acc;
        }
        if (ch.arity == 1) {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const item = try self.heap.getListItem(list_id, i);
                try vm_stack.push(self, acc);
                const partial = try vm_force.forceValue(self, try vm_closures.runIsolatedFrame(self, ch, closure.chunk_id, 1, closure.upvalues, closure.owner, true));
                acc = try vm_force.forceValue(self, try vm_closures.callValue(self, partial, item));
                vm_force.rootsEnd(self, acc_scope);
                vm_force.rootKeep(self, acc);
            }
            return acc;
        }
    }

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        acc = try vm_force.forceValue(self, try vm_closures.callValue2(self, op, acc, item));
        vm_force.rootsEnd(self, acc_scope);
        vm_force.rootKeep(self, acc);
    }

    return acc;
}
