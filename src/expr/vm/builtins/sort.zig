//! `builtins.sort`: Timsort-style natural-run stable merge sort with fast paths
//! for the pervasive Nix comparators (`builtins.lessThan`, `a: b: a < b`,
//! `a: b: b < a`, `a: b: a > b`, `a: b: a.k < b.k`, and hoisted 2-arg closures).
//!
//! Preserves exact Nix semantics:
//! - stability (`std::stable_sort`): equal elements keep their input order;
//! - length <= 1 returns the input list without forcing its lone element;
//! - comparator/force errors propagate cleanly without running extra user code.

const std = @import("std");
const VM = @import("../context.zig").VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const InternId = types.InternId;
const rt_builtins = @import("runtime").builtins;
const Chunk = @import("../../bytecode.zig").chunk.Chunk;
const OpCode = @import("../../bytecode/opcode.zig").OpCode;
const vm_access = @import("../access.zig");
const vm_closures = @import("../closures.zig");
const vm_equality = @import("../equality.zig");
const vm_force = @import("../force.zig");
const vm_stack = @import("../stack.zig");
const vm_strings = @import("../strings.zig");
const shared = @import("shared.zig");

const min_run: usize = 24;
const small_buf_len: usize = 32;

const ComparatorKind = union(enum) {
    less_than,
    greater_than_swap, // `a: b: b < a`
    greater_than_op, // `a: b: a > b`
    attr_less_than: InternId, // `a: b: a.k < b.k`
    closure2: struct {
        closure: vm_closures.ClosureRef,
        chunk: *const Chunk,
    },
    generic,
};

fn classifyComparator(self: *VM, cmp: Value) !ComparatorKind {
    if (cmp.isBuiltin()) {
        if (cmp.asBuiltinId() == @backingInt(rt_builtins.BuiltinId.lessThan)) return .less_than;
        return .generic;
    }
    if (cmp.isFunction()) {
        const chunk_id = cmp.asFunctionChunkId();
        const ch = self.registry.get(chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 2) {
            const code = ch.code;
            // `a: b: a < b` / `a: b: b < a` / `a: b: a > b` (7 bytes):
            //   loc_get #p0; loc_get #p1; cmp_lt|cmp_gt; ret; halt
            if (code.len == 7 and
                @as(OpCode, @fromBackingInt(@intCast(code[0]))) == .loc_get and
                @as(OpCode, @fromBackingInt(@intCast(code[2]))) == .loc_get and
                @as(OpCode, @fromBackingInt(@intCast(code[5]))) == .ret and
                @as(OpCode, @fromBackingInt(@intCast(code[6]))) == .halt)
            {
                const p0 = code[1];
                const p1 = code[3];
                const cmp_op: OpCode = @fromBackingInt(@intCast(code[4]));
                if (p0 == 0 and p1 == 1 and cmp_op == .cmp_lt) return .less_than;
                if (p0 == 1 and p1 == 0 and cmp_op == .cmp_lt) return .greater_than_swap;
                if (p0 == 0 and p1 == 1 and cmp_op == .cmp_gt) return .greater_than_op;
            }
            // `a: b: a.k < b.k` (narrow 11 bytes):
            //   loc_get_attr #0 K(2); loc_get_attr #1 K(2); cmp_lt; ret; halt
            if (code.len == 11 and
                @as(OpCode, @fromBackingInt(@intCast(code[0]))) == .loc_get_attr and code[1] == 0 and
                @as(OpCode, @fromBackingInt(@intCast(code[4]))) == .loc_get_attr and code[5] == 1 and
                @as(OpCode, @fromBackingInt(@intCast(code[8]))) == .cmp_lt and
                @as(OpCode, @fromBackingInt(@intCast(code[9]))) == .ret and
                @as(OpCode, @fromBackingInt(@intCast(code[10]))) == .halt)
            {
                const k0 = std.mem.readInt(u16, code[2..4], .little);
                const k1 = std.mem.readInt(u16, code[6..8], .little);
                if (k0 == k1) return .{ .attr_less_than = k0 };
            }
            // `a: b: a.k < b.k` (wide 15 bytes):
            //   loc_get_attr_w #0 K(4); loc_get_attr_w #1 K(4); cmp_lt; ret; halt
            if (code.len == 15 and
                @as(OpCode, @fromBackingInt(@intCast(code[0]))) == .loc_get_attr_w and code[1] == 0 and
                @as(OpCode, @fromBackingInt(@intCast(code[6]))) == .loc_get_attr_w and code[7] == 1 and
                @as(OpCode, @fromBackingInt(@intCast(code[12]))) == .cmp_lt and
                @as(OpCode, @fromBackingInt(@intCast(code[13]))) == .ret and
                @as(OpCode, @fromBackingInt(@intCast(code[14]))) == .halt)
            {
                const k0 = std.mem.readInt(u32, code[2..6], .little);
                const k1 = std.mem.readInt(u32, code[8..12], .little);
                if (k0 == k1) return .{ .attr_less_than = k0 };
            }
            return .{ .closure2 = .{
                .closure = .{ .chunk_id = chunk_id, .upvalues = &.{}, .owner = null },
                .chunk = ch,
            } };
        }
        return .generic;
    }
    if (cmp.isClosure()) {
        const closure = try vm_closures.closureRef(self, cmp);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 2) return .{ .closure2 = .{ .closure = closure, .chunk = ch } };
    }
    return .generic;
}

inline fn valueLessThanForced(self: *VM, left: Value, right: Value) !bool {
    if (left.isInt() and right.isInt()) return left.asInt() < right.asInt();
    if ((left.isString() or left.isHeapString()) and (right.isString() or right.isHeapString())) {
        if (left.bits == right.bits) return false;
        return std.mem.order(u8, try vm_strings.stringBytes(self, left), try vm_strings.stringBytes(self, right)) == .lt;
    }
    return (try vm_equality.compareValues(self, left, right)) == .lt;
}

inline fn valueGreaterThanForced(self: *VM, left: Value, right: Value) !bool {
    if (left.isInt() and right.isInt()) return left.asInt() > right.asInt();
    if ((left.isString() or left.isHeapString()) and (right.isString() or right.isHeapString())) {
        if (left.bits == right.bits) return false;
        return std.mem.order(u8, try vm_strings.stringBytes(self, left), try vm_strings.stringBytes(self, right)) == .gt;
    }
    return (try vm_equality.compareValues(self, left, right)) == .gt;
}

const KeyPair = struct {
    key: Value,
    val: Value,
};

pub fn builtinSort(self: *VM, cmp_arg: Value, list_arg: Value) !Value {
    // As in Nix, the list is forced first and an empty one is returned
    // without forcing the comparator.
    const list = try vm_force.forceValue(self, list_arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    if (items.len == 0) return list;
    const cmp = try shared.forceFunction(self, cmp_arg);

    if (items.len > small_buf_len) {
        vm_force.forceListAccelerate(self, list_id, items);
    }

    // Root `cmp` once across the whole sort (covers hoisted closure upvalues
    // and avoids per-comparison root-scope churn).
    const cmp_scope = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, cmp_scope);
    vm_force.rootKeep(self, cmp);

    // Nix forces every element, in order, before sorting, even a lone one
    // that is never compared: `sort lessThan [ (throw "x") ]` fails.
    for (items) |item| _ = try vm_force.forceValue(self, item);
    if (items.len == 1) return list;

    const kind = try classifyComparator(self, cmp);
    switch (kind) {
        .less_than => {
            var stack_buf: [small_buf_len]Value = undefined;
            const heap_buf: []Value = if (items.len > small_buf_len) try self.allocator.alloc(Value, items.len) else &.{};
            defer if (heap_buf.len != 0) self.allocator.free(heap_buf);
            const sorted: []Value = if (items.len <= small_buf_len) stack_buf[0..items.len] else heap_buf;
            // Every element in a len>=2 list is unconditionally forced by `<`;
            // unboxing once turns all O(N log N) comparisons into raw Value
            // checks (or infallible raw i64 comparisons when all keys are inline ints).
            var all_ints = true;
            for (items, sorted) |item, *slot| {
                const v = try vm_force.forceValue(self, item);
                if (!v.isInt()) all_ints = false;
                slot.* = v;
            }
            if (all_ints) {
                try naturalMergeSortInfallible(Value, self.allocator, sorted, struct {
                    inline fn lt(a: Value, b: Value) bool {
                        return a.asInt() < b.asInt();
                    }
                }.lt);
            } else {
                try naturalMergeSort(Value, self.allocator, sorted, self, struct {
                    inline fn lt(vm: *VM, a: Value, b: Value) !bool {
                        return valueLessThanForced(vm, a, b);
                    }
                }.lt);
            }
            return Value.list(try self.heap.addList(sorted));
        },
        .greater_than_op => {
            var stack_buf: [small_buf_len]Value = undefined;
            const heap_buf: []Value = if (items.len > small_buf_len) try self.allocator.alloc(Value, items.len) else &.{};
            defer if (heap_buf.len != 0) self.allocator.free(heap_buf);
            const sorted: []Value = if (items.len <= small_buf_len) stack_buf[0..items.len] else heap_buf;
            var all_ints = true;
            for (items, sorted) |item, *slot| {
                const v = try vm_force.forceValue(self, item);
                if (!v.isInt()) all_ints = false;
                slot.* = v;
            }
            if (all_ints) {
                try naturalMergeSortInfallible(Value, self.allocator, sorted, struct {
                    inline fn lt(a: Value, b: Value) bool {
                        return a.asInt() > b.asInt();
                    }
                }.lt);
            } else {
                try naturalMergeSort(Value, self.allocator, sorted, self, struct {
                    inline fn lt(vm: *VM, a: Value, b: Value) !bool {
                        return valueGreaterThanForced(vm, a, b);
                    }
                }.lt);
            }
            return Value.list(try self.heap.addList(sorted));
        },
        .greater_than_swap => {
            const sorted = try self.allocator.dupe(Value, items);
            defer self.allocator.free(sorted);
            try naturalMergeSort(Value, self.allocator, sorted, self, struct {
                inline fn lt(vm: *VM, a: Value, b: Value) !bool {
                    return (try vm_equality.compareValues(vm, b, a)) == .lt;
                }
            }.lt);
            return Value.list(try self.heap.addList(sorted));
        },
        .attr_less_than => |attr_id| {
            // Schwartzian transform for `a: b: a.k < b.k` (`lib.sortOn`):
            // extract and force each key once (O(N) attr lookups instead of
            // O(N log N) VM frames + attr lookups), then stably sort pairs.
            const pairs = try self.allocator.alloc(KeyPair, items.len);
            defer self.allocator.free(pairs);
            const key_scope = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, key_scope);
            var all_ints = true;
            for (items, pairs) |item, *pair| {
                const key = try vm_access.getAttrValue(self, item, attr_id);
                if (!key.isInt()) {
                    all_ints = false;
                    vm_force.rootKeep(self, key);
                }
                pair.* = .{ .key = key, .val = item };
            }
            if (all_ints) {
                try naturalMergeSortInfallible(KeyPair, self.allocator, pairs, struct {
                    inline fn lt(a: KeyPair, b: KeyPair) bool {
                        return a.key.asInt() < b.key.asInt();
                    }
                }.lt);
            } else {
                try naturalMergeSort(KeyPair, self.allocator, pairs, self, struct {
                    inline fn lt(vm: *VM, a: KeyPair, b: KeyPair) !bool {
                        return valueLessThanForced(vm, a.key, b.key);
                    }
                }.lt);
            }
            const sorted = try self.allocator.alloc(Value, items.len);
            defer self.allocator.free(sorted);
            for (pairs, sorted) |pair, *out| out.* = pair.val;
            return Value.list(try self.heap.addList(sorted));
        },
        .closure2 => |cl2| {
            const sorted = try self.allocator.dupe(Value, items);
            defer self.allocator.free(sorted);
            const Closure2Ctx = struct {
                vm: *VM,
                closure: vm_closures.ClosureRef,
                chunk: *const Chunk,
            };
            const ctx: Closure2Ctx = .{ .vm = self, .closure = cl2.closure, .chunk = cl2.chunk };
            try naturalMergeSort(Value, self.allocator, sorted, ctx, struct {
                fn lt(c: Closure2Ctx, a: Value, b: Value) !bool {
                    const args_base = c.vm.sp;
                    try vm_stack.push(c.vm, a);
                    try vm_stack.push(c.vm, b);
                    vm_closures.forceStrictArgs(c.vm, c.chunk, args_base, 2) catch |err| {
                        c.vm.sp = args_base;
                        return err;
                    };
                    const raw = try vm_closures.runIsolatedFrame(
                        c.vm,
                        c.chunk,
                        c.closure.chunk_id,
                        2,
                        c.closure.upvalues,
                        c.closure.owner,
                        true,
                    );
                    const result = try vm_force.forceValue(c.vm, raw);
                    if (!result.isBool()) return error.TypeError;
                    return result.asBool();
                }
            }.lt);
            return Value.list(try self.heap.addList(sorted));
        },
        .generic => {
            const sorted = try self.allocator.dupe(Value, items);
            defer self.allocator.free(sorted);
            const GenericCtx = struct { vm: *VM, cmp: Value };
            const ctx: GenericCtx = .{ .vm = self, .cmp = cmp };
            try naturalMergeSort(Value, self.allocator, sorted, ctx, struct {
                fn lt(c: GenericCtx, a: Value, b: Value) !bool {
                    const result = try vm_force.forceValue(c.vm, try vm_closures.callValue2(c.vm, c.cmp, a, b));
                    if (!result.isBool()) return error.TypeError;
                    return result.asBool();
                }
            }.lt);
            return Value.list(try self.heap.addList(sorted));
        },
    }
}

const Run = struct {
    start: usize,
    len: usize,
};

fn naturalMergeSort(
    comptime T: type,
    allocator: std.mem.Allocator,
    items: []T,
    ctx: anytype,
    comptime lt: anytype,
) !void {
    if (items.len <= 1) return;
    if (items.len <= min_run) {
        return insertionSortFrom(T, items, 1, ctx, lt);
    }

    const scratch = try allocator.alloc(T, items.len);
    defer allocator.free(scratch);

    var runs: [96]Run = undefined;
    var run_count: usize = 0;

    var i: usize = 0;
    while (i < items.len) {
        const run_start = i;
        var run_end = i + 1;
        if (run_end < items.len) {
            if (try lt(ctx, items[run_end], items[run_start])) {
                // Strictly descending run: reversing preserves stability
                // because every adjacent pair is strictly ordered (`<`).
                run_end += 1;
                while (run_end < items.len and try lt(ctx, items[run_end], items[run_end - 1])) : (run_end += 1) {}
                std.mem.reverse(T, items[run_start..run_end]);
            } else {
                // Weakly ascending run.
                run_end += 1;
                while (run_end < items.len and !try lt(ctx, items[run_end], items[run_end - 1])) : (run_end += 1) {}
            }
        }
        const target_end = @min(items.len, run_start + min_run);
        if (run_end < target_end) {
            try insertionSortFrom(T, items[run_start..target_end], run_end - run_start, ctx, lt);
            run_end = target_end;
        }
        runs[run_count] = .{ .start = run_start, .len = run_end - run_start };
        run_count += 1;
        try mergeCollapse(T, items, scratch, &runs, &run_count, ctx, lt);
        i = run_end;
    }

    while (run_count > 1) {
        var n = run_count - 2;
        if (n > 0 and runs[n - 1].len < runs[n + 1].len) n -= 1;
        try mergeAt(T, items, scratch, &runs, &run_count, n, ctx, lt);
    }
}

fn insertionSortFrom(
    comptime T: type,
    items: []T,
    start: usize,
    ctx: anytype,
    comptime lt: anytype,
) !void {
    var i = start;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j = i;
        while (j > 0 and try lt(ctx, key, items[j - 1])) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = key;
    }
}

fn mergeCollapse(
    comptime T: type,
    items: []T,
    scratch: []T,
    runs: *[96]Run,
    run_count: *usize,
    ctx: anytype,
    comptime lt: anytype,
) !void {
    while (run_count.* > 1) {
        var n = run_count.* - 2;
        if ((n > 0 and runs[n - 1].len <= runs[n].len + runs[n + 1].len) or
            (n > 1 and runs[n - 2].len <= runs[n - 1].len + runs[n].len))
        {
            if (runs[n - 1].len < runs[n + 1].len) n -= 1;
        } else if (runs[n].len > runs[n + 1].len) {
            break;
        }
        try mergeAt(T, items, scratch, runs, run_count, n, ctx, lt);
    }
}

fn mergeAt(
    comptime T: type,
    items: []T,
    scratch: []T,
    runs: *[96]Run,
    run_count: *usize,
    idx: usize,
    ctx: anytype,
    comptime lt: anytype,
) !void {
    const a = runs[idx];
    const b = runs[idx + 1];
    std.debug.assert(a.start + a.len == b.start);

    runs[idx].len = a.len + b.len;
    if (idx + 2 < run_count.*) {
        runs[idx + 1] = runs[idx + 2];
    }
    run_count.* -= 1;

    if (a.len <= b.len) {
        // Copy left run into scratch and merge forward (stable: take right only
        // when right < left).
        const tmp = scratch[0..a.len];
        @memcpy(tmp, items[a.start .. a.start + a.len]);
        var li: usize = 0;
        var ri: usize = b.start;
        const r_end = b.start + b.len;
        var dst: usize = a.start;
        while (li < a.len and ri < r_end) : (dst += 1) {
            if (try lt(ctx, items[ri], tmp[li])) {
                items[dst] = items[ri];
                ri += 1;
            } else {
                items[dst] = tmp[li];
                li += 1;
            }
        }
        if (li < a.len) @memcpy(items[dst .. dst + (a.len - li)], tmp[li..a.len]);
    } else {
        // Copy right run into scratch and merge backward (stable: take left only
        // when right < left, so equal elements leave right after left).
        const tmp = scratch[0..b.len];
        @memcpy(tmp, items[b.start .. b.start + b.len]);
        var li: usize = a.start + a.len;
        var ri: usize = b.len;
        var dst: usize = b.start + b.len;
        while (li > a.start and ri > 0) {
            dst -= 1;
            if (try lt(ctx, tmp[ri - 1], items[li - 1])) {
                li -= 1;
                items[dst] = items[li];
            } else {
                ri -= 1;
                items[dst] = tmp[ri];
            }
        }
        if (ri > 0) @memcpy(items[a.start .. a.start + ri], tmp[0..ri]);
    }
}

/// Infallible twin of `naturalMergeSort` for all-inline-int slices and keyed
/// pairs: compiles comparisons directly into 1-cycle integer instructions with
/// zero error-union checks in the O(N log N) inner merge loop.
fn naturalMergeSortInfallible(
    comptime T: type,
    allocator: std.mem.Allocator,
    items: []T,
    comptime lt: anytype,
) !void {
    if (items.len <= 1) return;
    if (items.len <= min_run) {
        insertionSortInfallible(T, items, 1, lt);
        return;
    }

    const scratch = try allocator.alloc(T, items.len);
    defer allocator.free(scratch);

    var runs: [96]Run = undefined;
    var run_count: usize = 0;

    var i: usize = 0;
    while (i < items.len) {
        const run_start = i;
        var run_end = i + 1;
        if (run_end < items.len) {
            if (lt(items[run_end], items[run_start])) {
                run_end += 1;
                while (run_end < items.len and lt(items[run_end], items[run_end - 1])) : (run_end += 1) {}
                std.mem.reverse(T, items[run_start..run_end]);
            } else {
                run_end += 1;
                while (run_end < items.len and !lt(items[run_end], items[run_end - 1])) : (run_end += 1) {}
            }
        }
        const target_end = @min(items.len, run_start + min_run);
        if (run_end < target_end) {
            insertionSortInfallible(T, items[run_start..target_end], run_end - run_start, lt);
            run_end = target_end;
        }
        runs[run_count] = .{ .start = run_start, .len = run_end - run_start };
        run_count += 1;
        mergeCollapseInfallible(T, items, scratch, &runs, &run_count, lt);
        i = run_end;
    }

    while (run_count > 1) {
        var n = run_count - 2;
        if (n > 0 and runs[n - 1].len < runs[n + 1].len) n -= 1;
        mergeAtInfallible(T, items, scratch, &runs, &run_count, n, lt);
    }
}

fn insertionSortInfallible(comptime T: type, items: []T, start: usize, comptime lt: anytype) void {
    var i = start;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j = i;
        while (j > 0 and lt(key, items[j - 1])) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = key;
    }
}

fn mergeCollapseInfallible(comptime T: type, items: []T, scratch: []T, runs: *[96]Run, run_count: *usize, comptime lt: anytype) void {
    while (run_count.* > 1) {
        var n = run_count.* - 2;
        if ((n > 0 and runs[n - 1].len <= runs[n].len + runs[n + 1].len) or
            (n > 1 and runs[n - 2].len <= runs[n - 1].len + runs[n].len))
        {
            if (runs[n - 1].len < runs[n + 1].len) n -= 1;
        } else if (runs[n].len > runs[n + 1].len) {
            break;
        }
        mergeAtInfallible(T, items, scratch, runs, run_count, n, lt);
    }
}

fn mergeAtInfallible(comptime T: type, items: []T, scratch: []T, runs: *[96]Run, run_count: *usize, idx: usize, comptime lt: anytype) void {
    const a = runs[idx];
    const b = runs[idx + 1];
    std.debug.assert(a.start + a.len == b.start);

    runs[idx].len = a.len + b.len;
    if (idx + 2 < run_count.*) {
        runs[idx + 1] = runs[idx + 2];
    }
    run_count.* -= 1;

    if (a.len <= b.len) {
        const tmp = scratch[0..a.len];
        @memcpy(tmp, items[a.start .. a.start + a.len]);
        var li: usize = 0;
        var ri: usize = b.start;
        const r_end = b.start + b.len;
        var dst: usize = a.start;
        while (li < a.len and ri < r_end) : (dst += 1) {
            if (lt(items[ri], tmp[li])) {
                items[dst] = items[ri];
                ri += 1;
            } else {
                items[dst] = tmp[li];
                li += 1;
            }
        }
        if (li < a.len) @memcpy(items[dst .. dst + (a.len - li)], tmp[li..a.len]);
    } else {
        const tmp = scratch[0..b.len];
        @memcpy(tmp, items[b.start .. b.start + b.len]);
        var li: usize = a.start + a.len;
        var ri: usize = b.len;
        var dst: usize = b.start + b.len;
        while (li > a.start and ri > 0) {
            dst -= 1;
            if (lt(tmp[ri - 1], items[li - 1])) {
                li -= 1;
                items[dst] = items[li];
            } else {
                ri -= 1;
                items[dst] = tmp[ri];
            }
        }
        if (ri > 0) @memcpy(items[a.start .. a.start + ri], tmp[0..ri]);
    }
}
