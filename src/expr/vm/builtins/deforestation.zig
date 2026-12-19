//! Fused shortcut-deforestation builtin handlers (Track 2 Layer A).
//!
//! Emitted by `src/expr/compiler/deforestation.zig` for adjacent producer/
//! consumer pipelines (`foldl' op z (map/genList/filter ...)`,
//! `concatStringsSep sep (map/genList/filter ...)`,
//! `listToAttrs (map/genList ...)`, `catAttrs a (map ...)`,
//! `filter/any/all p (map ...)`, `length (filter ...)`).
//!
//! Every handler preserves:
//! - Exact Nix argument force order and error semantics (including `map`,
//!   `filter` and `sort` forcing their list first and their function only
//!   when it is non-empty, `genList` forcing its function after the count
//!   even for 0, `foldl'`'s lazy seed `nul`, and `concatStringsSep`'s
//!   unconditional separator context).
//! - Exact laziness when a consumer does not force its element (`foldl'` with
//!   non-strict 2nd param, `filter`/`any`/`all` with non-strict predicate, or
//!   incremental-mode provenance preservation).
//! - Exact GC rooting of every freshly-produced intermediate value held in
//!   Zig-side buffers across subsequent user calls.
//! - Multi-worker parallel fan-out for heavy user callables (`n >= 16` when
//!   `!solo and incremental == null and allowDemandFanout()`).

const std = @import("std");
const VM = @import("../context.zig").VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const InternId = types.InternId;
const heap_mod = @import("runtime").heap;
const int_mod = @import("runtime").int;
const numeric = @import("runtime").numeric;
const rt_builtins = @import("runtime").builtins;
const Chunk = @import("../../bytecode.zig").chunk.Chunk;
const opcode_mod = @import("../../bytecode/opcode.zig");
const shared = @import("shared.zig");
const strings = @import("strings.zig");
const lists = @import("lists.zig");
const vm_force = @import("../force.zig");
const vm_access = @import("../access.zig");
const vm_closures = @import("../closures.zig");
const vm_stack = @import("../stack.zig");
const vm_strings = @import("../strings.zig");

const isCallable = strings.isCallable;
const isPlainString = strings.isPlainString;

/// Out-of-line dispatcher for all internal deforested builtins so adding them
/// does not inflate `vm/builtins.zig:applyBuiltin` and evict L1 icache.
pub noinline fn applyDeforested(self: *VM, id: rt_builtins.BuiltinId, args: []const Value) !Value {
    return switch (id) {
        .foldlMap => builtinFoldlMap(self, args[0], args[1], args[2], args[3]),
        .foldlGenList => builtinFoldlGenList(self, args[0], args[1], args[2], args[3]),
        .foldlFilter => builtinFoldlFilter(self, args[0], args[1], args[2], args[3]),
        .concatStringsSepMap => builtinConcatStringsSepMap(self, args[0], args[1], args[2]),
        .concatStringsSepGenList => builtinConcatStringsSepGenList(self, args[0], args[1], args[2]),
        .concatStringsSepFilter => builtinConcatStringsSepFilter(self, args[0], args[1], args[2]),
        .listToAttrsMap => builtinListToAttrsMap(self, args[0], args[1]),
        .listToAttrsGenList => builtinListToAttrsGenList(self, args[0], args[1]),
        .catAttrsMap => builtinCatAttrsMap(self, args[0], args[1], args[2]),
        .filterMap => builtinFilterMap(self, args[0], args[1], args[2]),
        .anyMap => builtinAnyMap(self, args[0], args[1], args[2]),
        .allMap => builtinAllMap(self, args[0], args[1], args[2]),
        .lengthFilter => builtinLengthFilter(self, args[0], args[1]),
        else => unreachable,
    };
}

/// One pure 1-arg stage in a virtual `MappedList` / `GenList` stream chain.
pub const PureStage = struct {
    closure: vm_closures.ClosureRef,
    chunk: *const Chunk,
    strict_arg: bool,
};

/// A zero-allocation fused stream over a chain of unflattened virtual lists
/// (`genList` / `map` layers) whose functions are provably effect-free,
/// call-free, and re-entrancy-free.
pub const PureStream = struct {
    len: usize,
    source: union(enum) {
        gen_index,
        flat_list: types.ObjectId,
    },
    stages: [8]PureStage = undefined,
    stage_count: u8 = 0,
};

fn classifyPureStreamChunk(ch: *const Chunk) enum { none, pure_all, pure_no_str_add } {
    if (ch.arity != 1 or ch.code.len == 0 or ch.code.len > 64) return .none;
    var has_int_add = false;
    var pc: usize = 0;
    while (pc < ch.code.len) {
        const op: opcode_mod.OpCode = @fromBackingInt(@intCast(ch.code[pc]));
        switch (op) {
            .push_const,
            .push_null,
            .push_true,
            .push_false,
            .pop,
            .loc_get,
            .loc_get_w,
            .loc_grab,
            .loc_grab_w,
            .up_grab,
            .loc_set,
            .loc_set_w,
            .up_get,
            .int_sub,
            .int_mul,
            .int_div,
            .int_neg,
            .flt_add,
            .flt_sub,
            .flt_mul,
            .flt_div,
            .cmp_eq,
            .cmp_ne,
            .cmp_lt,
            .cmp_le,
            .cmp_gt,
            .cmp_ge,
            .cmp_eq_null,
            .cmp_ne_null,
            .bool_not,
            .bool_check,
            .jump,
            .jump_false,
            .jump_false_pop,
            .fail,
            .push_const_ret,
            .loc_get_ret,
            .loc_get_ret_w,
            .up_get_ret,
            .ret,
            .halt,
            => {},
            .int_add => has_int_add = true,
            else => return .none,
        }
        const oplen = opcode_mod.operandLen(op, ch.code, pc + 1);
        pc += 1 + oplen;
    }
    if (has_int_add) {
        for (ch.constants) |c| {
            if (c.isString() or c.isContextString() or c.isHeapString()) return .none;
        }
        return .pure_no_str_add;
    }
    return .pure_all;
}

fn classifyPureStreamFunc(self: *VM, func: Value) !?PureStage {
    if (!func.isNixClosure()) return null;
    const closure = try vm_closures.closureRef(self, func);
    const ch = self.registry.get(closure.chunk_id) orelse return null;
    const kind = classifyPureStreamChunk(ch);
    if (kind == .none) return null;
    for (closure.upvalues) |uv| {
        switch (uv.kind()) {
            .int, .boxed_int, .float, .bool_true, .bool_false, .null, .path => {},
            .string, .heap_string => if (kind == .pure_no_str_add) return null,
            else => return null,
        }
    }
    return .{
        .closure = closure,
        .chunk = ch,
        .strict_arg = lists.closure1ForcesArg(self, closure),
    };
}

pub fn isPureStreamFunc(self: *VM, func: Value) bool {
    return (classifyPureStreamFunc(self, func) catch null) != null;
}

/// Inspect `list_id` to see if it is an unflattened chain of virtual lists
/// (`mapped_list` / `gen_list`) with zero sparse slots and pure, call-free,
/// effect-free functions where every outer stage unconditionally forces its
/// argument. Returns `null` immediately for ordinary flat lists.
pub fn tryOpenPureStream(self: *VM, list_id: types.ObjectId) !?PureStream {
    if (self.incremental != null) return null;
    const first_obj = self.heap.get(list_id);
    if (first_obj.tag() == .list) return null;

    var rev_stages: [8]PureStage = undefined;
    var count: u8 = 0;
    var len: usize = 0;
    var cur = list_id;

    while (true) {
        const obj = self.heap.get(cur);
        switch (obj.tag()) {
            .mapped_list => {
                const ml = &obj.mapped_list;
                if (count == 0) len = ml.len;
                const flat = ml.loadFlattened(.acquire);
                if (heap_mod.isPublishedFlat(flat)) {
                    if (count == 0) return null;
                    return finishPureStream(len, .{ .flat_list = flat }, rev_stages[0..count]);
                }
                if (flat == heap_mod.flattening_list) return null;
                if (@atomicLoad(usize, &ml.slots_raw, .acquire) != 0) return null;
                if (count >= rev_stages.len) return null;
                const stage = (try classifyPureStreamFunc(self, ml.func)) orelse return null;
                rev_stages[count] = stage;
                count += 1;
                cur = ml.base;
            },
            .gen_list => {
                const gl = &obj.gen_list;
                if (count == 0) len = gl.len;
                const flat = gl.loadFlattened(.acquire);
                if (heap_mod.isPublishedFlat(flat)) {
                    if (count == 0) return null;
                    return finishPureStream(len, .{ .flat_list = flat }, rev_stages[0..count]);
                }
                if (flat == heap_mod.flattening_list) return null;
                if (@atomicLoad(usize, &gl.slots_raw, .acquire) != 0) return null;
                if (count >= rev_stages.len) return null;
                const stage = (try classifyPureStreamFunc(self, gl.func)) orelse return null;
                rev_stages[count] = stage;
                count += 1;
                return finishPureStream(len, .gen_index, rev_stages[0..count]);
            },
            .list => {
                if (count == 0) return null;
                return finishPureStream(len, .{ .flat_list = cur }, rev_stages[0..count]);
            },
            else => return null,
        }
    }
}

fn finishPureStream(
    len: usize,
    source: @FieldType(PureStream, "source"),
    rev_stages: []const PureStage,
) ?PureStream {
    var stream: PureStream = .{
        .len = len,
        .source = source,
        .stage_count = @intCast(rev_stages.len),
    };
    for (0..rev_stages.len) |i| {
        stream.stages[i] = rev_stages[rev_stages.len - 1 - i];
    }
    // Every stage above stage 0 must unconditionally force its argument so
    // eagerly evaluating the inner stage preserves exact Nix laziness.
    for (stream.stages[1..stream.stage_count]) |st| {
        if (!st.strict_arg) return null;
    }
    return stream;
}

/// Evaluate element `i` of `stream` directly into a forced WHNF value with
/// zero `Apply1` thunk allocations and zero intermediate list buffers.
pub fn evalStreamAt(self: *VM, stream: *const PureStream, i: usize) !Value {
    var v: Value = switch (stream.source) {
        .gen_index => Value.int(@intCast(i)),
        .flat_list => |flat_id| try self.heap.getListItem(flat_id, i),
    };
    var s: usize = 0;
    while (s < stream.stage_count) : (s += 1) {
        const st = stream.stages[s];
        const arg = if (st.strict_arg) try vm_force.forceValue(self, v) else v;
        try vm_stack.push(self, arg);
        const raw = try vm_closures.runIsolatedFrame(self, st.chunk, st.closure.chunk_id, 1, st.closure.upvalues, st.closure.owner, true);
        v = try vm_force.forceValue(self, raw);
    }
    return v;
}

/// Out-of-line PureStream consumers called ONLY when `heap.isVirtualList(id)`
/// is true, keeping hot flat-list loops in `lists.zig`/`strings.zig`/
/// `attrsets.zig` compact in L1 icache.
pub noinline fn tryFoldlStream(self: *VM, op: Value, acc_in: Value, list: Value, n: usize) !?Value {
    const list_id = list.asObjectId();
    const stream = (try tryOpenPureStream(self, list_id)) orelse return null;
    const hop = try hoistFoldOp(self, op);
    if (!hop.isStrictElem()) return null;

    const op_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, op_scope);
    vm_force.rootKeep(self, op);
    vm_force.rootKeep(self, list);
    const acc_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, acc_scope);

    var acc = acc_in;
    const strict_acc = hop.isStrictAcc();
    if (hop == .closure2) {
        const cl = hop.closure2;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
            if (strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
            const item = try evalStreamAt(self, &stream, i);
            try vm_stack.push(self, acc);
            try vm_stack.push(self, item);
            const raw = try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 2, cl.closure.upvalues, cl.closure.owner, true);
            acc = try vm_force.forceValue(self, raw);
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
        return acc;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
        if (strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
        const item = try evalStreamAt(self, &stream, i);
        acc = try stepFoldStrict(self, hop, acc, item);
        vm_force.rootsEnd(self, acc_scope);
        vm_force.rootKeep(self, acc);
    }
    return acc;
}

pub noinline fn tryFilterStream(self: *VM, pred: Value, list: Value, n: usize) !?Value {
    if (self.incremental != null) return null;
    const list_id = list.asObjectId();
    const stream = (try tryOpenPureStream(self, list_id)) orelse return null;
    const hp = try lists.hoistPred(self, pred);
    if (!lists.predForcesArg(hp)) return null;

    var out: std.ArrayListUnmanaged(Value) = .empty;
    defer out.deinit(self.allocator);
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, pred);
    vm_force.rootKeep(self, list);

    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
        const item = try evalStreamAt(self, &stream, i);
        const keep = blk: {
            const elem_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, elem_scope);
            vm_force.rootKeep(self, item);
            break :blk try lists.evalHoistedPred(self, hp, item);
        };
        if (keep) {
            vm_force.rootKeep(self, item);
            try out.append(self.allocator, item);
        }
    }
    return Value.list(try self.heap.addList(out.items));
}

pub noinline fn tryAllOrAnyStream(self: *VM, pred: Value, list: Value, n: usize, comptime is_any: bool) !?Value {
    const list_id = list.asObjectId();
    const stream = (try tryOpenPureStream(self, list_id)) orelse return null;
    const hp = try lists.hoistPred(self, pred);
    if (!lists.predForcesArg(hp)) return null;

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, pred);
    vm_force.rootKeep(self, list);

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try evalStreamAt(self, &stream, i);
        const elem_scope = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, elem_scope);
        vm_force.rootKeep(self, item);
        const matched = try lists.evalHoistedPred(self, hp, item);
        if (is_any and matched) return Value.boolVal(true);
        if (!is_any and !matched) return Value.boolVal(false);
    }
    return Value.boolVal(!is_any);
}

pub noinline fn tryListToAttrsStream(self: *VM, list: Value, n: usize) !?Value {
    const list_id = list.asObjectId();
    const stream = (try tryOpenPureStream(self, list_id)) orelse return null;

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, list);

    const name_id = try self.intern.wellKnown(.name);
    const value_id = try self.intern.wellKnown(.value);
    var entries: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer entries.deinit(self.allocator);
    try entries.ensureTotalCapacity(self.allocator, n);
    var positions: std.ArrayListUnmanaged(heap_mod.AttrPosEntry) = .empty;
    defer positions.deinit(self.allocator);
    var entry_idx: shared.NameIndex = .{};
    defer entry_idx.deinit(self.allocator);

    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
        const item_value = try evalStreamAt(self, &stream, i);
        const kept_val = blk: {
            const item_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, item_scope);
            vm_force.rootKeep(self, item_value);
            break :blk try appendListToAttrsItem(self, item_value, name_id, value_id, &entries, &positions, &entry_idx);
        };
        if (kept_val) |v| vm_force.rootKeep(self, v);
    }
    if (positions.items.len == 0) return Value.attrs(try self.heap.addAttrs(entries.items));
    return Value.attrs(try self.heap.addAttrsWithPositions(entries.items, positions.items));
}

pub noinline fn tryConcatStringsSepStream(self: *VM, sep_value: Value, list: Value, n: usize) !?Value {
    const list_id = list.asObjectId();
    const stream = (try tryOpenPureStream(self, list_id)) orelse return null;

    const item_values = try self.allocator.alloc(Value, n);
    defer self.allocator.free(item_values);
    const item_texts = try self.allocator.alloc([]const u8, n);
    defer self.allocator.free(item_texts);

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, sep_value);
    vm_force.rootKeep(self, list);

    const sep = try vm_strings.stringBytes(self, sep_value);
    var item_bytes: usize = 0;
    var has_ctx = sep_value.isContextString();
    for (item_values, item_texts, 0..) |*value, *text, i| {
        value.* = try strings.coerceStringContextValue(self, try evalStreamAt(self, &stream, i));
        vm_force.rootKeep(self, value.*);
        if (value.*.isContextString()) has_ctx = true;
        text.* = try vm_strings.stringBytes(self, value.*);
        item_bytes = try std.math.add(usize, item_bytes, text.*.len);
    }
    return try strings.finishConcatStringsSep(self, sep_value, sep, item_values, item_texts, item_bytes, has_ctx);
}

pub noinline fn tryCatAttrsStream(self: *VM, name: Value, list: Value, n: usize) !?Value {
    const list_id = list.asObjectId();
    const stream = (try tryOpenPureStream(self, list_id)) orelse return null;

    const maybe_name_id: ?InternId = vm_strings.selectNameId(self, name) catch |err| switch (err) {
        error.MissingAttribute => null,
        else => return err,
    };
    var values: std.ArrayListUnmanaged(Value) = .empty;
    defer values.deinit(self.allocator);
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, name);
    vm_force.rootKeep(self, list);

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const attrs = try evalStreamAt(self, &stream, i);
        if (!attrs.isAttrs()) return error.TypeError;
        const name_id = maybe_name_id orelse continue;
        const maybe_val = blk: {
            const elem_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, elem_scope);
            vm_force.rootKeep(self, attrs);
            break :blk try vm_access.lookupAttrOpt(self, attrs.asObjectId(), name_id);
        };
        const val = maybe_val orelse continue;
        vm_force.rootKeep(self, val);
        try values.append(self.allocator, val);
    }
    return Value.list(try self.heap.addList(values.items));
}

/// Hoisted 2-arg fold operator for `foldlMap` / `foldlGenList` / `foldlFilter`.
const HoistedFoldOp = union(enum) {
    closure2: struct {
        closure: vm_closures.ClosureRef,
        chunk: *const Chunk,
        strict_acc: bool,
        strict_elem: bool,
    },
    builtin_strict2: rt_builtins.BuiltinId,
    closure1: struct {
        closure: vm_closures.ClosureRef,
        chunk: *const Chunk,
    },
    generic: Value,

    fn isStrictElem(self: HoistedFoldOp) bool {
        return switch (self) {
            .closure2 => |cl| cl.strict_elem,
            .builtin_strict2 => true,
            .closure1, .generic => false,
        };
    }

    fn isStrictAcc(self: HoistedFoldOp) bool {
        return switch (self) {
            .closure2 => |cl| cl.strict_acc,
            .builtin_strict2 => true,
            .closure1, .generic => false,
        };
    }
};

fn hoistFoldOp(self: *VM, op: Value) !HoistedFoldOp {
    if (op.isNixClosure()) {
        const closure = try vm_closures.closureRef(self, op);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 2) {
            return .{ .closure2 = .{
                .closure = closure,
                .chunk = ch,
                .strict_acc = (ch.strict_params & 1) != 0,
                .strict_elem = (ch.strict_params & 2) != 0,
            } };
        }
        if (ch.arity == 1) {
            return .{ .closure1 = .{ .closure = closure, .chunk = ch } };
        }
    } else if (op.isBuiltin()) {
        const bid: rt_builtins.BuiltinId = @fromBackingInt(@intCast(op.asBuiltinId()));
        switch (bid) {
            .add, .sub, .mul, .div, .bitAnd, .bitOr, .bitXor => return .{ .builtin_strict2 = bid },
            else => {},
        }
    }
    return .{ .generic = op };
}

fn stepFoldStrict(self: *VM, hop: HoistedFoldOp, acc_in: Value, elem_forced: Value) !Value {
    switch (hop) {
        .closure2 => |cl| {
            try vm_stack.push(self, acc_in);
            try vm_stack.push(self, elem_forced);
            const raw = try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 2, cl.closure.upvalues, cl.closure.owner, true);
            return vm_force.forceValue(self, raw);
        },
        .builtin_strict2 => |bid| {
            return switch (bid) {
                .add => numeric.add(self.heap, acc_in, elem_forced),
                .sub => numeric.sub(self.heap, acc_in, elem_forced),
                .mul => numeric.mul(self.heap, acc_in, elem_forced),
                .div => numeric.div(self.heap, acc_in, elem_forced),
                .bitAnd => numeric.bitAnd(self.heap, acc_in, elem_forced),
                .bitOr => numeric.bitOr(self.heap, acc_in, elem_forced),
                .bitXor => numeric.bitXor(self.heap, acc_in, elem_forced),
                else => unreachable,
            };
        },
        .closure1, .generic => unreachable,
    }
}

fn stepFoldGeneral(self: *VM, hop: HoistedFoldOp, acc_in: Value, elem: Value) !Value {
    switch (hop) {
        .closure2 => |cl| {
            const args_base = self.sp;
            try vm_stack.push(self, acc_in);
            try vm_stack.push(self, elem);
            vm_closures.forceStrictArgs(self, cl.chunk, args_base, 2) catch |err| {
                self.sp = args_base;
                return err;
            };
            const raw = try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 2, cl.closure.upvalues, cl.closure.owner, true);
            return vm_force.forceValue(self, raw);
        },
        .builtin_strict2 => |bid| {
            const a = try vm_force.forceValue(self, acc_in);
            const b = try vm_force.forceValue(self, elem);
            return stepFoldStrict(self, .{ .builtin_strict2 = bid }, a, b);
        },
        .closure1 => |cl| {
            try vm_stack.push(self, acc_in);
            const partial = try vm_force.forceValue(self, try vm_closures.runIsolatedFrame(self, cl.chunk, cl.closure.chunk_id, 1, cl.closure.upvalues, cl.closure.owner, true));
            return vm_force.forceValue(self, try vm_closures.callValue(self, partial, elem));
        },
        .generic => |op| {
            return vm_force.forceValue(self, try vm_closures.callValue2(self, op, acc_in, elem));
        },
    }
}

fn validateGenListCount(self: *VM, count_arg: Value) !usize {
    const count = try vm_force.forceValue(self, count_arg);
    if (!int_mod.isAnyInt(count)) return error.TypeError;
    const count_i = int_mod.get(count, self.heap);
    if (count_i < 0 or count_i > std.math.maxInt(usize)) return error.TypeError;
    return @intCast(count_i);
}

/// Fused `builtins.foldl' op z (builtins.map f xs)`.
pub fn builtinFoldlMap(self: *VM, op_arg: Value, nul_arg: Value, fn_arg: Value, list_arg: Value) !Value {
    const op = try shared.forceFunction(self, op_arg);
    var acc = nul_arg;
    // `map` forces its list first and only forces `f` when there is an
    // element to apply it to.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;
    if (n == 0) return vm_force.forceValue(self, acc);
    const func = try shared.forceFunction(self, fn_arg);

    const root_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, root_scope);
    vm_force.rootKeep(self, op);
    vm_force.rootKeep(self, func);

    const hop = try hoistFoldOp(self, op);

    // Parallel fan-out for heavy `f` when we have worker threads and `op` is
    // strict in its element argument.
    if (hop.isStrictElem() and !self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, func))
    {
        const apply_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(apply_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const tid = try self.heap.addApply1Thunk(func, try self.heap.getListItem(list_id, i));
            apply_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(apply_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, apply_thunks);
        const acc_scope = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, acc_scope);
        i = 0;
        while (i < n) : (i += 1) {
            if (hop.isStrictAcc() and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
            const elem = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            acc = try stepFoldStrict(self, hop, acc, elem);
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
        return acc;
    }

    const acc_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, acc_scope);

    if (hop.isStrictElem()) {
        vm_force.forceListAccelerate(self, list_id, items);
        const hf = try lists.hoistFunc1(self, func);
        const strict_acc = hop.isStrictAcc();
        if (hf == .closure1 and hop == .closure2) {
            const fcl = hf.closure1;
            const ocl = hop.closure2;
            const f_strict = fcl.strict_arg;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
                const item = try self.heap.getListItem(list_id, i);
                const farg = if (f_strict) try vm_force.forceValue(self, item) else item;
                try vm_stack.push(self, farg);
                const fraw = try vm_closures.runIsolatedFrame(self, fcl.chunk, fcl.closure.chunk_id, 1, fcl.closure.upvalues, fcl.closure.owner, true);
                const mapped = try vm_force.forceValue(self, fraw);
                try vm_stack.push(self, acc);
                try vm_stack.push(self, mapped);
                const oraw = try vm_closures.runIsolatedFrame(self, ocl.chunk, ocl.closure.chunk_id, 2, ocl.closure.upvalues, ocl.closure.owner, true);
                acc = try vm_force.forceValue(self, oraw);
                vm_force.rootsEnd(self, acc_scope);
                vm_force.rootKeep(self, acc);
            }
            return acc;
        }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
            const item = try self.heap.getListItem(list_id, i);
            const mapped = try vm_force.forceValue(self, try lists.evalHoistedFunc1(self, hf, item));
            acc = try stepFoldStrict(self, hop, acc, mapped);
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
        return acc;
    }

    // `op` may be lazy in its element arg: materialize individual Apply1 thunks
    // on demand without allocating an intermediate list container.
    const speculatable = shared.isSpeculatableUserFunc(self, func);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        const tid = try self.heap.addApply1Thunk(func, item);
        if (speculatable) _ = self.workers.submitSpeculativeThunk(tid, self.workerId());
        acc = try stepFoldGeneral(self, hop, acc, Value.thunk(tid));
        vm_force.rootsEnd(self, acc_scope);
        vm_force.rootKeep(self, acc);
    }
    return acc;
}

/// Fused `builtins.foldl' op z (builtins.genList f n)`.
pub fn builtinFoldlGenList(self: *VM, op_arg: Value, nul_arg: Value, fn_arg: Value, count_arg: Value) !Value {
    const op = try shared.forceFunction(self, op_arg);
    var acc = nul_arg;
    // `genList` forces its count, then its function even for a count of 0.
    const n = try validateGenListCount(self, count_arg);
    const func = try shared.forceFunction(self, fn_arg);
    if (n == 0) return vm_force.forceValue(self, acc);

    const root_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, root_scope);
    vm_force.rootKeep(self, op);
    vm_force.rootKeep(self, func);

    const hop = try hoistFoldOp(self, op);

    if (hop.isStrictElem() and !self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, func))
    {
        const apply_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(apply_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
            const tid = try self.heap.addApply1Thunk(func, Value.int(@intCast(i)));
            apply_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(apply_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, apply_thunks);
        const acc_scope = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, acc_scope);
        i = 0;
        while (i < n) : (i += 1) {
            if (hop.isStrictAcc() and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
            const elem = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            acc = try stepFoldStrict(self, hop, acc, elem);
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
        return acc;
    }

    const acc_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, acc_scope);

    // Trivial `genList` generators (`i: i`, `_: C`) produce WHNF values
    // directly with zero possibility of error or divergence, so we never need
    // `Apply1` thunks or generator frames even when `op` is non-strict in its
    // element argument.
    const hf = try lists.hoistFunc1(self, func);
    const strict_acc = hop.isStrictAcc();
    if (hf == .identity) {
        if (hop == .closure2) {
            const ocl = hop.closure2;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
                if (strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
                try vm_stack.push(self, acc);
                try vm_stack.push(self, Value.int(@intCast(i)));
                const oraw = try vm_closures.runIsolatedFrame(self, ocl.chunk, ocl.closure.chunk_id, 2, ocl.closure.upvalues, ocl.closure.owner, true);
                acc = try vm_force.forceValue(self, oraw);
                vm_force.rootsEnd(self, acc_scope);
                vm_force.rootKeep(self, acc);
            }
            return acc;
        }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
            acc = try stepFoldGeneral(self, hop, acc, Value.int(@intCast(i)));
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
        return acc;
    }
    if (hf == .constant) {
        const elem = hf.constant;
        if (hop == .closure2) {
            const ocl = hop.closure2;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
                if (strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
                try vm_stack.push(self, acc);
                try vm_stack.push(self, elem);
                const oraw = try vm_closures.runIsolatedFrame(self, ocl.chunk, ocl.closure.chunk_id, 2, ocl.closure.upvalues, ocl.closure.owner, true);
                acc = try vm_force.forceValue(self, oraw);
                vm_force.rootsEnd(self, acc_scope);
                vm_force.rootKeep(self, acc);
            }
            return acc;
        }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
            acc = try stepFoldGeneral(self, hop, acc, elem);
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
        return acc;
    }

    if (hop.isStrictElem()) {
        if (hf == .closure1 and hop == .closure2) {
            const fcl = hf.closure1;
            const ocl = hop.closure2;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
                if (strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
                try vm_stack.push(self, Value.int(@intCast(i)));
                const fraw = try vm_closures.runIsolatedFrame(self, fcl.chunk, fcl.closure.chunk_id, 1, fcl.closure.upvalues, fcl.closure.owner, true);
                const mapped = try vm_force.forceValue(self, fraw);
                try vm_stack.push(self, acc);
                try vm_stack.push(self, mapped);
                const oraw = try vm_closures.runIsolatedFrame(self, ocl.chunk, ocl.closure.chunk_id, 2, ocl.closure.upvalues, ocl.closure.owner, true);
                acc = try vm_force.forceValue(self, oraw);
                vm_force.rootsEnd(self, acc_scope);
                vm_force.rootKeep(self, acc);
            }
            return acc;
        }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
            if (strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
            const mapped = try vm_force.forceValue(self, try lists.evalHoistedFunc1(self, hf, Value.int(@intCast(i))));
            acc = try stepFoldStrict(self, hop, acc, mapped);
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
        return acc;
    }

    const speculatable = shared.isSpeculatableUserFunc(self, func);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
        const tid = try self.heap.addApply1Thunk(func, Value.int(@intCast(i)));
        if (speculatable) _ = self.workers.submitSpeculativeThunk(tid, self.workerId());
        acc = try stepFoldGeneral(self, hop, acc, Value.thunk(tid));
        vm_force.rootsEnd(self, acc_scope);
        vm_force.rootKeep(self, acc);
    }
    return acc;
}

/// Fused `builtins.foldl' op z (builtins.filter pred xs)`.
pub fn builtinFoldlFilter(self: *VM, op_arg: Value, nul_arg: Value, pred_arg: Value, list_arg: Value) !Value {
    const op = try shared.forceFunction(self, op_arg);
    var acc = nul_arg;
    // `filter` forces its list first and its predicate only when non-empty.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (n == 0) return vm_force.forceValue(self, acc);
    const pred = try shared.forceFunction(self, pred_arg);

    const root_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, root_scope);
    vm_force.rootKeep(self, op);
    vm_force.rootKeep(self, pred);
    vm_force.rootKeep(self, list);

    const hop = try hoistFoldOp(self, op);
    const hp = try lists.hoistPred(self, pred);

    // Zero-thunk pure-stream fast path: streams `map`/`genList` virtual chains
    // directly into `pred` and `op` without materializing intermediate lists
    // or `Apply1` thunks.
    if (lists.predForcesArg(hp)) {
        if (try tryOpenPureStream(self, list_id)) |stream| {
            const acc_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, acc_scope);
            if (hp == .closure1 and hop == .closure2) {
                const pcl = hp.closure1;
                const ocl = hop.closure2;
                const o_strict_acc = ocl.strict_acc;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
                    const item = try evalStreamAt(self, &stream, i);
                    const keep = blk: {
                        const elem_scope = vm_force.rootsBegin(self);
                        defer vm_force.rootsEnd(self, elem_scope);
                        vm_force.rootKeep(self, item);
                        try vm_stack.push(self, item);
                        const praw = try vm_closures.runIsolatedFrame(self, pcl.chunk, pcl.closure.chunk_id, 1, pcl.closure.upvalues, pcl.closure.owner, true);
                        const pres = try vm_force.forceValue(self, praw);
                        if (!pres.isBool()) return error.TypeError;
                        break :blk pres.asBool();
                    };
                    if (!keep) continue;
                    if (o_strict_acc and acc.isThunk()) {
                        const elem_scope = vm_force.rootsBegin(self);
                        defer vm_force.rootsEnd(self, elem_scope);
                        vm_force.rootKeep(self, item);
                        acc = try vm_force.forceValue(self, acc);
                    }
                    try vm_stack.push(self, acc);
                    try vm_stack.push(self, item);
                    const oraw = try vm_closures.runIsolatedFrame(self, ocl.chunk, ocl.closure.chunk_id, 2, ocl.closure.upvalues, ocl.closure.owner, true);
                    acc = try vm_force.forceValue(self, oraw);
                    vm_force.rootsEnd(self, acc_scope);
                    vm_force.rootKeep(self, acc);
                }
                return if (acc.isThunk()) vm_force.forceValue(self, acc) else acc;
            }
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
                const item = try evalStreamAt(self, &stream, i);
                const keep = blk: {
                    const elem_scope = vm_force.rootsBegin(self);
                    defer vm_force.rootsEnd(self, elem_scope);
                    vm_force.rootKeep(self, item);
                    break :blk try lists.evalHoistedPred(self, hp, item);
                };
                if (keep) {
                    const elem_scope = vm_force.rootsBegin(self);
                    vm_force.rootKeep(self, item);
                    const next_acc = try stepFoldGeneral(self, hop, acc, item);
                    vm_force.rootsEnd(self, elem_scope);
                    acc = next_acc;
                    vm_force.rootsEnd(self, acc_scope);
                    vm_force.rootKeep(self, acc);
                }
            }
            return if (acc.isThunk()) vm_force.forceValue(self, acc) else acc;
        }
    }

    const items = try self.heap.getList(list_id);

    // Parallel predicate fan-out when `pred` is heavy.
    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, pred))
    {
        const pred_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(pred_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const tid = try self.heap.addApply1Thunk(pred, try self.heap.getListItem(list_id, i));
            pred_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(pred_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, pred_thunks);
        const acc_scope = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, acc_scope);
        i = 0;
        while (i < n) : (i += 1) {
            const res = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            if (!res.isBool()) return error.TypeError;
            if (res.asBool()) {
                acc = try stepFoldGeneral(self, hop, acc, try self.heap.getListItem(list_id, i));
                vm_force.rootsEnd(self, acc_scope);
                vm_force.rootKeep(self, acc);
            }
        }
        return if (acc.isThunk()) vm_force.forceValue(self, acc) else acc;
    }

    vm_force.forceListAccelerate(self, list_id, items);
    const acc_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, acc_scope);

    if (hp == .closure1 and hop == .closure2) {
        const pcl = hp.closure1;
        const ocl = hop.closure2;
        const p_strict = pcl.strict_arg;
        const o_strict_acc = ocl.strict_acc;
        const o_strict_elem = ocl.strict_elem;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const item = try self.heap.getListItem(list_id, i);
            const arg = if (p_strict) try vm_force.forceValue(self, item) else item;
            try vm_stack.push(self, arg);
            const praw = try vm_closures.runIsolatedFrame(self, pcl.chunk, pcl.closure.chunk_id, 1, pcl.closure.upvalues, pcl.closure.owner, true);
            const pres = try vm_force.forceValue(self, praw);
            if (!pres.isBool()) return error.TypeError;
            if (!pres.asBool()) continue;
            if (o_strict_acc and acc.isThunk()) acc = try vm_force.forceValue(self, acc);
            const elem = if (o_strict_elem and !p_strict) try vm_force.forceValue(self, arg) else arg;
            try vm_stack.push(self, acc);
            try vm_stack.push(self, elem);
            const oraw = try vm_closures.runIsolatedFrame(self, ocl.chunk, ocl.closure.chunk_id, 2, ocl.closure.upvalues, ocl.closure.owner, true);
            acc = try vm_force.forceValue(self, oraw);
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
        return if (acc.isThunk()) vm_force.forceValue(self, acc) else acc;
    }

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        if (try lists.evalHoistedPred(self, hp, item)) {
            acc = try stepFoldGeneral(self, hop, acc, item);
            vm_force.rootsEnd(self, acc_scope);
            vm_force.rootKeep(self, acc);
        }
    }
    return if (acc.isThunk()) vm_force.forceValue(self, acc) else acc;
}

/// Fused `builtins.concatStringsSep sep (builtins.map f xs)`.
pub fn builtinConcatStringsSepMap(self: *VM, sep_arg: Value, fn_arg: Value, list_arg: Value) !Value {
    const sep_value = try vm_force.forceValue(self, sep_arg);
    // `map` forces its list first and `f` only when non-empty.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;
    if (!isPlainString(sep_value)) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, sep_value);

    var has_ctx = sep_value.isContextString();
    if (n == 0) {
        return strings.finishConcatStringsSep(self, sep_value, try vm_strings.stringBytes(self, sep_value), &.{}, &.{}, 0, has_ctx);
    }
    const func = try shared.forceFunction(self, fn_arg);
    vm_force.rootKeep(self, func);
    const sep = try vm_strings.stringBytes(self, sep_value);

    const item_values = try self.allocator.alloc(Value, n);
    defer self.allocator.free(item_values);
    const item_texts = try self.allocator.alloc([]const u8, n);
    defer self.allocator.free(item_texts);
    var item_bytes: usize = 0;

    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, func))
    {
        const apply_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(apply_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const tid = try self.heap.addApply1Thunk(func, try self.heap.getListItem(list_id, i));
            apply_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(apply_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, apply_thunks);
        for (item_values, item_texts, 0..) |*val, *text, idx| {
            val.* = try strings.coerceStringContextValue(self, try self.heap.getListItem(thunks_list_id, idx));
            vm_force.rootKeep(self, val.*);
            if (val.*.isContextString()) has_ctx = true;
            text.* = try vm_strings.stringBytes(self, val.*);
            item_bytes = try std.math.add(usize, item_bytes, text.*.len);
        }
        return try strings.finishConcatStringsSep(self, sep_value, sep, item_values, item_texts, item_bytes, has_ctx);
    }

    vm_force.forceListAccelerate(self, list_id, items);
    const hf = try lists.hoistFunc1(self, func);
    for (item_values, item_texts, 0..) |*val, *text, i| {
        const mapped = try lists.evalHoistedFunc1(self, hf, try self.heap.getListItem(list_id, i));
        val.* = try strings.coerceStringContextValue(self, mapped);
        vm_force.rootKeep(self, val.*);
        if (val.*.isContextString()) has_ctx = true;
        text.* = try vm_strings.stringBytes(self, val.*);
        item_bytes = try std.math.add(usize, item_bytes, text.*.len);
    }
    return try strings.finishConcatStringsSep(self, sep_value, sep, item_values, item_texts, item_bytes, has_ctx);
}

/// Fused `builtins.concatStringsSep sep (builtins.genList f n)`.
pub fn builtinConcatStringsSepGenList(self: *VM, sep_arg: Value, fn_arg: Value, count_arg: Value) !Value {
    const sep_value = try vm_force.forceValue(self, sep_arg);
    const n = try validateGenListCount(self, count_arg);
    // `genList` forces its function after the count, even for a count of 0.
    const func = try shared.forceFunction(self, fn_arg);
    if (!isPlainString(sep_value)) return error.TypeError;

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, sep_value);
    vm_force.rootKeep(self, func);

    const sep = try vm_strings.stringBytes(self, sep_value);
    var has_ctx = sep_value.isContextString();
    if (n == 0) {
        return strings.finishConcatStringsSep(self, sep_value, sep, &.{}, &.{}, 0, has_ctx);
    }

    const item_values = try self.allocator.alloc(Value, n);
    defer self.allocator.free(item_values);
    const item_texts = try self.allocator.alloc([]const u8, n);
    defer self.allocator.free(item_texts);
    var item_bytes: usize = 0;

    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, func))
    {
        const apply_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(apply_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
            const tid = try self.heap.addApply1Thunk(func, Value.int(@intCast(i)));
            apply_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(apply_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, apply_thunks);
        for (item_values, item_texts, 0..) |*val, *text, idx| {
            val.* = try strings.coerceStringContextValue(self, try self.heap.getListItem(thunks_list_id, idx));
            vm_force.rootKeep(self, val.*);
            if (val.*.isContextString()) has_ctx = true;
            text.* = try vm_strings.stringBytes(self, val.*);
            item_bytes = try std.math.add(usize, item_bytes, text.*.len);
        }
        return try strings.finishConcatStringsSep(self, sep_value, sep, item_values, item_texts, item_bytes, has_ctx);
    }

    const hf = try lists.hoistFunc1(self, func);
    for (item_values, item_texts, 0..) |*val, *text, i| {
        if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
        const mapped = try lists.evalHoistedFunc1(self, hf, Value.int(@intCast(i)));
        val.* = try strings.coerceStringContextValue(self, mapped);
        vm_force.rootKeep(self, val.*);
        if (val.*.isContextString()) has_ctx = true;
        text.* = try vm_strings.stringBytes(self, val.*);
        item_bytes = try std.math.add(usize, item_bytes, text.*.len);
    }
    return try strings.finishConcatStringsSep(self, sep_value, sep, item_values, item_texts, item_bytes, has_ctx);
}

/// Fused `builtins.concatStringsSep sep (builtins.filter pred xs)`.
pub fn builtinConcatStringsSepFilter(self: *VM, sep_arg: Value, pred_arg: Value, list_arg: Value) !Value {
    const sep_value = try vm_force.forceValue(self, sep_arg);
    // `filter` forces its list first and its predicate only when non-empty.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;
    if (!isPlainString(sep_value)) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, sep_value);

    var has_ctx = sep_value.isContextString();
    if (n == 0) {
        return strings.finishConcatStringsSep(self, sep_value, try vm_strings.stringBytes(self, sep_value), &.{}, &.{}, 0, has_ctx);
    }
    const pred = try shared.forceFunction(self, pred_arg);
    vm_force.rootKeep(self, pred);
    const sep = try vm_strings.stringBytes(self, sep_value);

    var item_values: std.ArrayListUnmanaged(Value) = .empty;
    defer item_values.deinit(self.allocator);
    var item_texts: std.ArrayListUnmanaged([]const u8) = .empty;
    defer item_texts.deinit(self.allocator);
    var item_bytes: usize = 0;

    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, pred))
    {
        const pred_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(pred_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const tid = try self.heap.addApply1Thunk(pred, try self.heap.getListItem(list_id, i));
            pred_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(pred_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, pred_thunks);
        i = 0;
        while (i < n) : (i += 1) {
            const res = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            if (!res.isBool()) return error.TypeError;
            if (!res.asBool()) continue;
            const val = try strings.coerceStringContextValue(self, try self.heap.getListItem(list_id, i));
            vm_force.rootKeep(self, val);
            if (val.isContextString()) has_ctx = true;
            const text = try vm_strings.stringBytes(self, val);
            item_bytes = try std.math.add(usize, item_bytes, text.len);
            try item_values.append(self.allocator, val);
            try item_texts.append(self.allocator, text);
        }
        return strings.finishConcatStringsSep(self, sep_value, sep, item_values.items, item_texts.items, item_bytes, has_ctx);
    }

    vm_force.forceListAccelerate(self, list_id, items);
    const hp = try lists.hoistPred(self, pred);
    if (hp == .is_string) {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const forced = try vm_force.forceValue(self, try self.heap.getListItem(list_id, i));
            if (!isPlainString(forced)) continue;
            vm_force.rootKeep(self, forced);
            if (forced.isContextString()) has_ctx = true;
            const text = try vm_strings.stringBytes(self, forced);
            item_bytes = try std.math.add(usize, item_bytes, text.len);
            try item_values.append(self.allocator, forced);
            try item_texts.append(self.allocator, text);
        }
    } else {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const item = try self.heap.getListItem(list_id, i);
            if (!try lists.evalHoistedPred(self, hp, item)) continue;
            const val = try strings.coerceStringContextValue(self, item);
            vm_force.rootKeep(self, val);
            if (val.isContextString()) has_ctx = true;
            const text = try vm_strings.stringBytes(self, val);
            item_bytes = try std.math.add(usize, item_bytes, text.len);
            try item_values.append(self.allocator, val);
            try item_texts.append(self.allocator, text);
        }
    }
    return strings.finishConcatStringsSep(self, sep_value, sep, item_values.items, item_texts.items, item_bytes, has_ctx);
}

fn appendListToAttrsItem(
    self: *VM,
    item_value: Value,
    name_id: InternId,
    value_id: InternId,
    entries: *std.ArrayListUnmanaged(heap_mod.AttrEntry),
    positions: *std.ArrayListUnmanaged(heap_mod.AttrPosEntry),
    entry_idx: *shared.NameIndex,
) !?Value {
    if (!item_value.isAttrs()) return error.TypeError;
    const item_id = item_value.asObjectId();
    const raw_name = (try vm_access.lookupAttrOpt(self, item_id, name_id)) orelse return error.MissingAttribute;
    const name_value = try vm_force.forceValue(self, raw_name);
    if (!isPlainString(name_value)) return error.TypeError;
    try vm_strings.rejectContext(self, name_value);
    const name_intern = try vm_strings.stringNameId(self, name_value);
    const gop = try entry_idx.getOrPut(self.allocator, entries.items, name_intern);
    if (gop.found_existing) return null;

    const attr_val = (try vm_access.lookupAttrOpt(self, item_id, value_id)) orelse return error.MissingAttribute;
    entries.appendAssumeCapacity(.{
        .name = name_intern,
        .value = attr_val,
    });
    if (self.heap.attrHasPositions(item_id)) {
        if (self.heap.getAttrPos(item_id, value_id)) |pos| {
            try positions.append(self.allocator, .{ .name = name_intern, .pos = pos });
        }
    }
    return attr_val;
}

/// Fused `builtins.listToAttrs (builtins.map f xs)`.
pub fn builtinListToAttrsMap(self: *VM, fn_arg: Value, list_arg: Value) !Value {
    // `map` forces its list first and `f` only when non-empty.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;
    if (n == 0) return Value.attrs(try self.heap.addAttrs(&.{}));
    const func = try shared.forceFunction(self, fn_arg);

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, func);

    const name_id = try self.intern.wellKnown(.name);
    const value_id = try self.intern.wellKnown(.value);
    var entries: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer entries.deinit(self.allocator);
    try entries.ensureTotalCapacity(self.allocator, n);
    var positions: std.ArrayListUnmanaged(heap_mod.AttrPosEntry) = .empty;
    defer positions.deinit(self.allocator);
    var entry_idx: shared.NameIndex = .{};
    defer entry_idx.deinit(self.allocator);

    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, func))
    {
        const apply_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(apply_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const tid = try self.heap.addApply1Thunk(func, try self.heap.getListItem(list_id, i));
            apply_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(apply_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListAttrsNameAccelerate(self, thunks_list_id, apply_thunks);
        i = 0;
        while (i < n) : (i += 1) {
            const item_value = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            if (try appendListToAttrsItem(self, item_value, name_id, value_id, &entries, &positions, &entry_idx)) |v| {
                vm_force.rootKeep(self, v);
            }
        }
    } else {
        vm_force.forceListAccelerate(self, list_id, items);
        const hf = try lists.hoistFunc1(self, func);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const mapped = try lists.evalHoistedFunc1(self, hf, try self.heap.getListItem(list_id, i));
            const item_value = try vm_force.forceValue(self, mapped);
            // Keep `item_value` alive while forcing its `.name` attribute, then
            // promote the kept `.value` into the outer `gc_roots` scope.
            const kept_val = blk: {
                const item_scope = vm_force.rootsBegin(self);
                defer vm_force.rootsEnd(self, item_scope);
                vm_force.rootKeep(self, item_value);
                break :blk try appendListToAttrsItem(self, item_value, name_id, value_id, &entries, &positions, &entry_idx);
            };
            if (kept_val) |v| vm_force.rootKeep(self, v);
        }
    }

    if (positions.items.len == 0) return Value.attrs(try self.heap.addAttrs(entries.items));
    return Value.attrs(try self.heap.addAttrsWithPositions(entries.items, positions.items));
}

/// Fused `builtins.listToAttrs (builtins.genList f n)`.
pub fn builtinListToAttrsGenList(self: *VM, fn_arg: Value, count_arg: Value) !Value {
    // `genList` forces its function after the count, even for a count of 0.
    const n = try validateGenListCount(self, count_arg);
    const func = try shared.forceFunction(self, fn_arg);
    if (n == 0) return Value.attrs(try self.heap.addAttrs(&.{}));

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, func);

    const name_id = try self.intern.wellKnown(.name);
    const value_id = try self.intern.wellKnown(.value);
    var entries: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer entries.deinit(self.allocator);
    try entries.ensureTotalCapacity(self.allocator, n);
    var positions: std.ArrayListUnmanaged(heap_mod.AttrPosEntry) = .empty;
    defer positions.deinit(self.allocator);
    var entry_idx: shared.NameIndex = .{};
    defer entry_idx.deinit(self.allocator);

    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, func))
    {
        const apply_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(apply_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
            const tid = try self.heap.addApply1Thunk(func, Value.int(@intCast(i)));
            apply_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(apply_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListAttrsNameAccelerate(self, thunks_list_id, apply_thunks);
        i = 0;
        while (i < n) : (i += 1) {
            const item_value = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            if (try appendListToAttrsItem(self, item_value, name_id, value_id, &entries, &positions, &entry_idx)) |v| {
                vm_force.rootKeep(self, v);
            }
        }
    } else {
        const hf = try lists.hoistFunc1(self, func);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (i & 8191 == 0 and vm_force.specBailRequested(self)) return error.SpeculativeBail;
            const mapped = try lists.evalHoistedFunc1(self, hf, Value.int(@intCast(i)));
            const item_value = try vm_force.forceValue(self, mapped);
            const kept_val = blk: {
                const item_scope = vm_force.rootsBegin(self);
                defer vm_force.rootsEnd(self, item_scope);
                vm_force.rootKeep(self, item_value);
                break :blk try appendListToAttrsItem(self, item_value, name_id, value_id, &entries, &positions, &entry_idx);
            };
            if (kept_val) |v| vm_force.rootKeep(self, v);
        }
    }

    if (positions.items.len == 0) return Value.attrs(try self.heap.addAttrs(entries.items));
    return Value.attrs(try self.heap.addAttrsWithPositions(entries.items, positions.items));
}

/// Fused `builtins.catAttrs name (builtins.map f xs)`.
pub fn builtinCatAttrsMap(self: *VM, name_arg: Value, fn_arg: Value, list_arg: Value) !Value {
    // `catAttrs` checks its name (a string without context) before forcing
    // the list; `map` forces its list first and `f` only when non-empty.
    const name = try vm_force.forceValue(self, name_arg);
    if (!isPlainString(name)) return error.TypeError;
    try vm_strings.rejectContext(self, name);
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;
    if (n == 0) return Value.list(try self.heap.addList(&.{}));
    const func = try shared.forceFunction(self, fn_arg);

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, name);
    vm_force.rootKeep(self, func);

    var values: std.ArrayListUnmanaged(Value) = .empty;
    defer values.deinit(self.allocator);

    const maybe_name_id: ?InternId = vm_strings.selectNameId(self, name) catch |err| switch (err) {
        error.MissingAttribute => null,
        else => return err,
    };

    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, func))
    {
        const apply_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(apply_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const tid = try self.heap.addApply1Thunk(func, try self.heap.getListItem(list_id, i));
            apply_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(apply_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, apply_thunks);
        i = 0;
        while (i < n) : (i += 1) {
            const attrs = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            if (!attrs.isAttrs()) return error.TypeError;
            const name_id = maybe_name_id orelse continue;
            const value = (try vm_access.lookupAttrOpt(self, attrs.asObjectId(), name_id)) orelse continue;
            vm_force.rootKeep(self, value);
            try values.append(self.allocator, value);
        }
        return Value.list(try self.heap.addList(values.items));
    }

    if (self.allowDemandFanout()) vm_force.forceListAccelerate(self, list_id, items);
    const hf = try lists.hoistFunc1(self, func);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const mapped = try lists.evalHoistedFunc1(self, hf, try self.heap.getListItem(list_id, i));
        const attrs = try vm_force.forceValue(self, mapped);
        if (!attrs.isAttrs()) return error.TypeError;
        const name_id = maybe_name_id orelse continue;
        const maybe_val = blk: {
            const elem_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, elem_scope);
            vm_force.rootKeep(self, attrs);
            break :blk try vm_access.lookupAttrOpt(self, attrs.asObjectId(), name_id);
        };
        const value = maybe_val orelse continue;
        vm_force.rootKeep(self, value);
        try values.append(self.allocator, value);
    }
    return Value.list(try self.heap.addList(values.items));
}

/// Fused `builtins.filter pred (builtins.map f xs)`.
pub fn builtinFilterMap(self: *VM, pred_arg: Value, fn_arg: Value, list_arg: Value) !Value {
    // `filter` forces `map f xs` first, which forces `xs` and then `f` only
    // when non-empty; `filter` forces `p` only when that list is non-empty.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;
    if (n == 0) return Value.list(try self.heap.addList(&.{}));
    const func = try shared.forceFunction(self, fn_arg);
    const pred = try shared.forceFunction(self, pred_arg);

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, pred);
    vm_force.rootKeep(self, func);

    var out: std.ArrayListUnmanaged(Value) = .empty;
    defer out.deinit(self.allocator);

    const hp = try lists.hoistPred(self, pred);
    const direct_strict = self.incremental == null and lists.predForcesArg(hp);

    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and (shared.isParallelizableMapFunc(self, pred) or shared.isParallelizableMapFunc(self, func)))
    {
        const map_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(map_thunks);
        const pred_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(pred_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const mtid = try self.heap.addApply1Thunk(func, try self.heap.getListItem(list_id, i));
            const mval = Value.thunk(mtid);
            map_thunks[i] = mval;
            const ptid = try self.heap.addApply1Thunk(pred, mval);
            pred_thunks[i] = Value.thunk(ptid);
        }
        const map_list_id = try self.heap.addList(map_thunks);
        const pred_list_id = try self.heap.addList(pred_thunks);
        vm_force.rootKeep(self, Value.list(map_list_id));
        vm_force.rootKeep(self, Value.list(pred_list_id));
        vm_force.forceListWorkAccelerate(self, pred_list_id, pred_thunks);
        i = 0;
        while (i < n) : (i += 1) {
            const res = try vm_force.forceValue(self, try self.heap.getListItem(pred_list_id, i));
            if (!res.isBool()) return error.TypeError;
            if (res.asBool()) try out.append(self.allocator, try self.heap.getListItem(map_list_id, i));
        }
        return Value.list(try self.heap.addList(out.items));
    }

    if (direct_strict) {
        vm_force.forceListAccelerate(self, list_id, items);
        const hf = try lists.hoistFunc1(self, func);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const mapped = try vm_force.forceValue(self, try lists.evalHoistedFunc1(self, hf, try self.heap.getListItem(list_id, i)));
            // Keep `mapped` alive while `hp` runs; if kept, root it in `gc_roots`.
            const kept = blk: {
                const elem_scope = vm_force.rootsBegin(self);
                defer vm_force.rootsEnd(self, elem_scope);
                vm_force.rootKeep(self, mapped);
                break :blk try lists.evalHoistedPred(self, hp, mapped);
            };
            if (kept) {
                vm_force.rootKeep(self, mapped);
                try out.append(self.allocator, mapped);
            }
        }
        return Value.list(try self.heap.addList(out.items));
    }

    // Non-strict predicate or incremental provenance mode: build Apply1 thunks
    // per item without materializing an intermediate list container.
    const speculatable = shared.isSpeculatableUserFunc(self, func);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const tid = try self.heap.addApply1Thunk(func, try self.heap.getListItem(list_id, i));
        if (speculatable) _ = self.workers.submitSpeculativeThunk(tid, self.workerId());
        const mval = Value.thunk(tid);
        const kept = blk: {
            const elem_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, elem_scope);
            vm_force.rootKeep(self, mval);
            break :blk try lists.evalHoistedPred(self, hp, mval);
        };
        if (kept) {
            vm_force.rootKeep(self, mval);
            try out.append(self.allocator, mval);
        }
    }
    return Value.list(try self.heap.addList(out.items));
}

/// Fused `builtins.any pred (builtins.map f xs)`.
pub fn builtinAnyMap(self: *VM, pred_arg: Value, fn_arg: Value, list_arg: Value) !Value {
    const pred = try shared.forceFunction(self, pred_arg);
    // `map` forces its list first and `f` only when non-empty.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (n == 0) return Value.boolVal(false);
    const func = try shared.forceFunction(self, fn_arg);

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, pred);
    vm_force.rootKeep(self, func);

    const hp = try lists.hoistPred(self, pred);
    if (lists.predForcesArg(hp)) {
        const hf = try lists.hoistFunc1(self, func);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const mapped = try lists.evalHoistedFunc1(self, hf, try self.heap.getListItem(list_id, i));
            const elem_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, elem_scope);
            vm_force.rootKeep(self, mapped);
            if (try lists.evalHoistedPred(self, hp, mapped)) return Value.boolVal(true);
        }
        return Value.boolVal(false);
    }

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const tid = try self.heap.addApply1Thunk(func, try self.heap.getListItem(list_id, i));
        const mval = Value.thunk(tid);
        const elem_scope = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, elem_scope);
        vm_force.rootKeep(self, mval);
        if (try lists.evalHoistedPred(self, hp, mval)) return Value.boolVal(true);
    }
    return Value.boolVal(false);
}

/// Fused `builtins.all pred (builtins.map f xs)`.
pub fn builtinAllMap(self: *VM, pred_arg: Value, fn_arg: Value, list_arg: Value) !Value {
    const pred = try shared.forceFunction(self, pred_arg);
    // `map` forces its list first and `f` only when non-empty.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const n = try self.heap.getListLen(list_id);
    if (n == 0) return Value.boolVal(true);
    const func = try shared.forceFunction(self, fn_arg);

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, pred);
    vm_force.rootKeep(self, func);

    const hp = try lists.hoistPred(self, pred);
    if (lists.predForcesArg(hp)) {
        const hf = try lists.hoistFunc1(self, func);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const mapped = try lists.evalHoistedFunc1(self, hf, try self.heap.getListItem(list_id, i));
            const elem_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, elem_scope);
            vm_force.rootKeep(self, mapped);
            if (!try lists.evalHoistedPred(self, hp, mapped)) return Value.boolVal(false);
        }
        return Value.boolVal(true);
    }

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const tid = try self.heap.addApply1Thunk(func, try self.heap.getListItem(list_id, i));
        const mval = Value.thunk(tid);
        const elem_scope = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, elem_scope);
        vm_force.rootKeep(self, mval);
        if (!try lists.evalHoistedPred(self, hp, mval)) return Value.boolVal(false);
    }
    return Value.boolVal(true);
}

/// Fused `builtins.length (builtins.filter pred xs)`.
pub fn builtinLengthFilter(self: *VM, pred_arg: Value, list_arg: Value) !Value {
    // `filter` forces its list first and its predicate only when non-empty.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const n = items.len;
    if (n == 0) return Value.int(0);
    const pred = try shared.forceFunction(self, pred_arg);

    const pred_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, pred_scope);
    vm_force.rootKeep(self, pred);

    var count: i64 = 0;
    if (!self.solo and self.incremental == null and n >= 16 and
        self.allowDemandFanout() and shared.isParallelizableMapFunc(self, pred))
    {
        const pred_thunks = try self.allocator.alloc(Value, n);
        defer self.allocator.free(pred_thunks);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const tid = try self.heap.addApply1Thunk(pred, try self.heap.getListItem(list_id, i));
            pred_thunks[i] = Value.thunk(tid);
        }
        const thunks_list_id = try self.heap.addList(pred_thunks);
        vm_force.rootKeep(self, Value.list(thunks_list_id));
        vm_force.forceListWorkAccelerate(self, thunks_list_id, pred_thunks);
        i = 0;
        while (i < n) : (i += 1) {
            const res = try vm_force.forceValue(self, try self.heap.getListItem(thunks_list_id, i));
            if (!res.isBool()) return error.TypeError;
            if (res.asBool()) count += 1;
        }
        return Value.int(count);
    }

    vm_force.forceListAccelerate(self, list_id, items);
    const hp = try lists.hoistPred(self, pred);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (try lists.evalHoistedPred(self, hp, try self.heap.getListItem(list_id, i))) count += 1;
    }
    return Value.int(count);
}
