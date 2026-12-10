//! Nix string builtins: stringLength, substring, concatStringsSep,
//! replaceStrings, and toString, plus the string-coercion and string-argument
//! helpers (stringArg/pathArg/isPlainString/coerce*) shared across builtin
//! families.

const std = @import("std");
const VM = @import("../context.zig").VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const InternId = types.InternId;
const ObjectId = types.ObjectId;
const heap_mod = @import("runtime").heap;
const int_mod = @import("runtime").int;
const numeric = @import("runtime").numeric;
const source_paths = @import("store").realization.source_path;
const string_context = @import("string_context.zig");
const deforestation = @import("deforestation.zig");
const purity = @import("purity.zig");
const vm_force = @import("../force.zig");
const vm_strings = @import("../strings.zig");
const vm_closures = @import("../closures.zig");
const vm_trace = @import("../trace.zig");
const prof = @import("../../probe.zig").prof;
const prof_census = @import("../../probe.zig").prof_census;

pub fn pathArg(self: *VM, arg: Value) ![]const u8 {
    const value = try vm_strings.stringLikeValue(self, arg);
    return switch (value.kind()) {
        .path, .string => self.intern.get(value.asInternId()),
        .string_context => self.intern.get((try self.heap.getContextString(value.asObjectId())).text),
        .heap_string => try vm_strings.stringBytes(self, value),
        else => vm_trace.typeErrorExpected(self, "path or string", value),
    };
}

pub fn builtinStringLength(self: *VM, arg: Value) !Value {
    return Value.int(@intCast((try vm_strings.stringBytes(self, try coerceStringContextValue(self, arg))).len));
}

pub fn builtinConcatStringsSep(self: *VM, sep_arg: Value, list_arg: Value) !Value {
    const sep_value = try vm_force.forceValue(self, sep_arg);
    const list = try vm_force.forceValue(self, list_arg);
    if (!isPlainString(sep_value) or !list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    if (self.heap.isVirtualList(list_id)) {
        if (try deforestation.tryConcatStringsSepStream(self, sep_value, list, try self.heap.getListLen(list_id))) |res| return res;
    }
    const items = try self.heap.getList(list_id);
    vm_force.forceListAccelerate(self, list_id, items);
    const item_values = try self.allocator.alloc(Value, items.len);
    defer self.allocator.free(item_values);
    const item_texts = try self.allocator.alloc([]const u8, items.len);
    defer self.allocator.free(item_texts);
    // GC: each coerced path/attr can be a fresh context string held only in
    // item_values. Root it immediately, before coercing the next item (which
    // may force user code and collect), and retain all items through context
    // merging below.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, sep_value);
    const sep = try vm_strings.stringBytes(self, sep_value);
    var item_bytes: usize = 0;
    var has_ctx = sep_value.isContextString();
    for (item_values, item_texts, 0..) |*value, *text, i| {
        value.* = try coerceStringContextValue(self, try self.heap.getListItem(list_id, i));
        vm_force.rootKeep(self, value.*);
        if (value.*.isContextString()) has_ctx = true;
        // Rooted owner + non-moving byte store: the slice stays valid
        // across the later items' coercion forces.
        text.* = try vm_strings.stringBytes(self, value.*);
        item_bytes = try std.math.add(usize, item_bytes, text.*.len);
    }

    return finishConcatStringsSep(self, sep_value, sep, item_values, item_texts, item_bytes, has_ctx);
}

pub fn finishConcatStringsSep(
    self: *VM,
    sep_value: Value,
    sep: []const u8,
    item_values: []const Value,
    item_texts: []const []const u8,
    item_bytes: usize,
    has_ctx: bool,
) !Value {
    const separator_bytes: usize = if (item_values.len > 1)
        try std.math.mul(usize, sep.len, item_values.len - 1)
    else
        0;
    const total = try std.math.add(usize, item_bytes, separator_bytes);
    const out = try self.allocator.alloc(u8, total);
    defer self.allocator.free(out);

    var ctx: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer ctx.deinit(self.allocator);

    if (has_ctx) {
        // Nix folds the separator's context into the result unconditionally, even
        // when the list has fewer than two elements.
        const sep_cv = try string_context.contextEntriesForValue(self, sep_value);
        for (sep_cv.names, sep_cv.values) |entry_name, entry_value| {
            try string_context.appendContextEntry(self, &ctx, entry_name, entry_value);
        }
    }

    var out_at: usize = 0;
    for (item_values, item_texts, 0..) |item_value, text, i| {
        if (i > 0) {
            @memcpy(out[out_at..][0..sep.len], sep);
            out_at += sep.len;
        }
        @memcpy(out[out_at..][0..text.len], text);
        out_at += text.len;
        if (has_ctx and item_value.isContextString()) {
            const item_cv = try string_context.contextEntriesForValue(self, item_value);
            for (item_cv.names, item_cv.values) |entry_name, entry_value| {
                try string_context.appendContextEntry(self, &ctx, entry_name, entry_value);
            }
        }
    }
    std.debug.assert(out_at == out.len);

    if (comptime prof.enabled) if (self.workerId() == 0)
        prof_census.recordLongString(out.len, ctx.items.len != 0);
    if (ctx.items.len == 0) return vm_strings.makeString(self, out);
    return Value.contextString(try self.heap.addContextStringEntries(try self.intern.intern(out), ctx.items));
}

pub fn coerceStringContextId(self: *VM, arg: Value) !InternId {
    return vm_strings.stringNameId(self, try coerceStringContextValue(self, arg));
}

pub fn coerceStringContextValue(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    return switch (value.kind()) {
        .string, .string_context, .heap_string => value,
        .path => sourcePathStringValue(self, value.asInternId()),
        .attrs => coerceAttrsStringContextValue(self, value),
        else => error.TypeError,
    };
}

pub fn coerceAttrsStringContextValue(self: *VM, attrs: Value) !Value {
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, attrs); // held across getAttrValue + callValue + coerce
    const to_string_id = try self.intern.wellKnown(.to_string);
    if (self.heap.getAttrValue(attrs.asObjectId(), to_string_id)) |to_string| {
        const result = try vm_closures.callValue(self, try vm_force.forceValue(self, to_string), attrs);
        return coerceStringContextValue(self, result);
    } else |err| switch (err) {
        error.MissingAttribute => {},
        else => return err,
    }

    const out_path_id = try self.intern.wellKnown(.out_path);
    const out_path = self.heap.getAttrValue(attrs.asObjectId(), out_path_id) catch |err| switch (err) {
        error.MissingAttribute => return error.TypeError,
        else => return err,
    };
    return coerceStringContextValue(self, out_path);
}

/// Nix's `coerceToString` with `copyToStore = false`: a path stays its own
/// text.
pub fn coerceWithoutCopy(self: *VM, arg: Value) anyerror!Value {
    const value = try vm_force.forceValue(self, arg);
    switch (value.kind()) {
        .string, .string_context, .heap_string => return value,
        .path => return Value.string(value.asInternId()),
        .attrs => {
            try vm_strings.coercionEnter(self);
            defer vm_strings.coercionExit(self);
            const gc_roots = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, gc_roots);
            vm_force.rootKeep(self, value);
            const id = value.asObjectId();
            if (try self.heap.getAttrValueOpt(id, try self.intern.intern("__toString"))) |to_string| {
                return coerceWithoutCopy(self, try vm_closures.callValue(self, try vm_force.forceValue(self, to_string), value));
            }
            if (try self.heap.getAttrValueOpt(id, try self.intern.intern("outPath"))) |out_path| {
                return coerceWithoutCopy(self, out_path);
            }
            return vm_trace.coercionError(self, value);
        },
        else => return vm_trace.coercionError(self, value),
    }
}

pub fn sourcePathStringValue(self: *VM, path_id: InternId) !Value {
    const path = self.intern.get(path_id);
    if (!std.fs.path.isAbsolute(path)) return string_context.contextStringWithPath(self, path_id);
    try purity.enforceReadPath(self, path);
    if (!try self.files.pathExists(path)) return error.FileNotFound;
    const store_path = try source_paths.storePathForSourceValue(self.allocator, self.realization, self.files, path);
    defer self.allocator.free(store_path);
    return string_context.contextStringWithPath(self, try self.intern.intern(store_path));
}

pub fn builtinSubstring(self: *VM, start_arg: Value, len_arg: Value, string_arg: Value) !Value {
    const start_value = try vm_force.forceValue(self, start_arg);
    const len_value = try vm_force.forceValue(self, len_arg);
    if (!int_mod.isAnyInt(start_value) or !int_mod.isAnyInt(len_value)) return error.TypeError;
    const start_i = int_mod.get(start_value, self.heap);
    const len_i = int_mod.get(len_value, self.heap);
    if (start_i < 0) return error.TypeError;

    const string_value = try coerceStringContextValue(self, string_arg);
    const string = try vm_strings.stringBytes(self, string_value);
    // Nix always attaches the source string's context to the result — even for
    // an out-of-range slice that yields "".
    if (start_i > std.math.maxInt(usize)) return substringResult(self, "", string_value);
    const start: usize = @intCast(start_i);
    if (start >= string.len) return substringResult(self, "", string_value);
    const available = string.len - start;
    const requested_len: usize = if (len_i < 0)
        available
    else if (len_i > std.math.maxInt(usize))
        available
    else
        @intCast(len_i);
    const end = start + @min(available, requested_len);
    return substringResult(self, string[start..end], string_value);
}

fn substringResult(self: *VM, text: []const u8, source: Value) !Value {
    if (comptime prof.enabled) if (self.workerId() == 0)
        prof_census.recordLongString(text.len, source.isContextString());
    const ctx = try string_context.contextEntriesForValue(self, source);
    if (ctx.len() == 0) return vm_strings.makeString(self, text);
    // Contexted text stays interned (context_string.text is id-keyed).
    return Value.contextString(try self.heap.addContextString(try self.intern.intern(text), ctx));
}

pub fn builtinReplaceStrings(self: *VM, from_arg: Value, to_arg: Value, string_arg: Value) !Value {
    const from_ids = try stringListInternIdsArg(self, from_arg);
    defer self.allocator.free(from_ids);
    // `to` stays lazy: Nix forces `to[i]` only when `from[i]` actually matches,
    // so an unused replacement may be `throw`.
    const to_list = try vm_force.forceValue(self, to_arg);
    if (!to_list.isList()) return error.TypeError;
    const to_id = to_list.asObjectId();
    const input_value = try vm_force.forceValue(self, string_arg);
    if (from_ids.len != (try self.heap.getList(to_id)).len or !isPlainString(input_value)) return error.TypeError;
    if (from_ids.len == 0) return input_value;

    // GC: the lazy replacement forces below are safepoints; root `input_value`,
    // `to_list`, and every lazily-resolved replacement + context value in this
    // scope so their byte slices stay valid across later replacement forces.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, input_value);
    vm_force.rootKeep(self, to_list);
    const input = try vm_strings.stringBytes(self, input_value);

    const needles = try self.allocator.alloc([]const u8, from_ids.len);
    defer self.allocator.free(needles);
    var has_empty_needle = false;
    var first_byte_mask: [4]u64 = @splat(0);
    var distinct_first_bytes: usize = 0;
    var sole_first_byte: u8 = 0;
    for (from_ids, needles) |id, *dst| {
        const s = self.intern.get(id);
        dst.* = s;
        if (s.len == 0) {
            has_empty_needle = true;
        } else {
            const b = s[0];
            const bit = @as(u64, 1) << @intCast(b & 63);
            if ((first_byte_mask[b >> 6] & bit) == 0) {
                first_byte_mask[b >> 6] |= bit;
                distinct_first_bytes += 1;
                sole_first_byte = b;
            }
        }
    }

    // Cache each `to[i]` on its first match so repeated matches skip forcing,
    // rooting, and redundant context merging (string context is a set union).
    const to_cache = try self.allocator.alloc(?[]const u8, from_ids.len);
    defer self.allocator.free(to_cache);
    @memset(to_cache, null);

    var ctx: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer ctx.deinit(self.allocator);
    if (input_value.isContextString()) {
        const input_cv = try string_context.contextEntriesForValue(self, input_value);
        for (input_cv.names, input_cv.values) |entry_name, entry_value| {
            try string_context.appendContextEntry(self, &ctx, entry_name, entry_value);
            vm_force.rootKeep(self, entry_value);
        }
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(self.allocator);

    const resolveReplacement = struct {
        fn get(
            vm: *VM,
            list_id: ObjectId,
            cache: []?[]const u8,
            ctx_list: *std.ArrayListUnmanaged(heap_mod.AttrEntry),
            idx: usize,
        ) ![]const u8 {
            if (cache[idx]) |bytes| return bytes;
            // Re-root merged context values before forcing `to[idx]` (a GC safepoint).
            for (ctx_list.items) |e| vm_force.rootKeep(vm, e.value);
            const replacement = try vm_force.forceValue(vm, try vm.heap.getListItem(list_id, idx));
            if (!isPlainString(replacement)) return error.TypeError;
            vm_force.rootKeep(vm, replacement);
            const bytes = try vm_strings.stringBytes(vm, replacement);
            if (replacement.isContextString()) {
                const repl_cv = try string_context.contextEntriesForValue(vm, replacement);
                for (repl_cv.names, repl_cv.values) |entry_name, entry_value| {
                    try string_context.appendContextEntry(vm, ctx_list, entry_name, entry_value);
                }
            }
            cache[idx] = bytes;
            return bytes;
        }
    }.get;

    if (!has_empty_needle) {
        var copy_start: usize = 0;
        var index: usize = 0;
        while (index < input.len) {
            if (distinct_first_bytes == 1) {
                index = std.mem.indexOfScalarPos(u8, input, index, sole_first_byte) orelse break;
            } else {
                while (index < input.len) : (index += 1) {
                    const b = input[index];
                    if ((first_byte_mask[b >> 6] & (@as(u64, 1) << @intCast(b & 63))) != 0) break;
                }
                if (index >= input.len) break;
            }
            const rest = input[index..];
            var matched: ?usize = null;
            for (needles, 0..) |needle, i| {
                if (needle[0] == rest[0] and std.mem.startsWith(u8, rest, needle)) {
                    matched = i;
                    break;
                }
            }
            if (matched) |replacement_index| {
                if (out.capacity == 0) try out.ensureTotalCapacity(self.allocator, input.len);
                if (index > copy_start) try out.appendSlice(self.allocator, input[copy_start..index]);
                const repl_bytes = try resolveReplacement(self, to_id, to_cache, &ctx, replacement_index);
                try out.appendSlice(self.allocator, repl_bytes);
                index += needles[replacement_index].len;
                copy_start = index;
            } else {
                index += 1;
            }
        }
        if (copy_start == 0) return input_value;
        if (copy_start < input.len) try out.appendSlice(self.allocator, input[copy_start..]);
    } else {
        try out.ensureTotalCapacity(self.allocator, input.len);
        // Iterate one past the end so an empty needle can match at the final
        // position (`replaceStrings [""] ["X"] "abc"` → "XaXbXcX"), matching Nix.
        var index: usize = 0;
        while (index <= input.len) {
            const rest = input[index..];
            var matched: ?usize = null;
            for (needles, 0..) |needle, i| {
                if (std.mem.startsWith(u8, rest, needle)) {
                    matched = i;
                    break;
                }
            }
            if (matched) |replacement_index| {
                const repl_bytes = try resolveReplacement(self, to_id, to_cache, &ctx, replacement_index);
                try out.appendSlice(self.allocator, repl_bytes);
                const needle_len = needles[replacement_index].len;
                if (needle_len == 0) {
                    if (index < input.len) try out.append(self.allocator, input[index]);
                    index += 1;
                } else {
                    index += needle_len;
                }
            } else {
                if (index < input.len) try out.append(self.allocator, input[index]);
                index += 1;
            }
        }
    }

    if (comptime prof.enabled) if (self.workerId() == 0)
        prof_census.recordLongString(out.items.len, ctx.items.len != 0);
    if (ctx.items.len == 0) return vm_strings.makeString(self, out.items);
    return Value.contextString(try self.heap.addContextStringEntries(try self.intern.intern(out.items), ctx.items));
}

pub fn stringArg(self: *VM, arg: Value) ![]const u8 {
    const value = try vm_force.forceValue(self, arg);
    if (!isStringLike(value) or value.isPath()) return vm_trace.typeErrorExpected(self, "a string", value);
    return try vm_strings.stringBytes(self, value);
}

pub fn isStringLike(value: Value) bool {
    return value.isString() or value.isPath() or value.isContextString() or value.isHeapString();
}

/// Re-export of the canonical predicate (vm/strings.zig) — a duplicate
/// definition here once shadowed it and silently rejected heap strings.
pub const isPlainString = vm_strings.isPlainString;

pub fn isCallable(self: *VM, value: Value) !bool {
    return switch (value.kind()) {
        .closure, .builtin, .builtin_closure, .partial_app => true,
        .attrs => blk: {
            _ = self.heap.getAttrValue(value.asObjectId(), try self.intern.intern("__functor")) catch |err| switch (err) {
                error.MissingAttribute => break :blk false,
                else => return err,
            };
            break :blk true;
        },
        else => false,
    };
}

/// Re-exports of the canonical accessor seam (vm/strings.zig) for the
/// builtin families that import this hub. The former duplicate
/// definition of `stringTextInternId` lived here; one seam now.
pub const stringTextInternId = vm_strings.stringTextInternId;
pub const stringNameId = vm_strings.stringNameId;
pub const stringBytes = vm_strings.stringBytes;
pub const lookupNameId = vm_strings.lookupNameId;

pub fn stringListArg(self: *VM, arg: Value) ![][]const u8 {
    const list = try vm_force.forceValue(self, arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const out = try self.allocator.alloc([]const u8, items.len);
    errdefer self.allocator.free(out);
    for (out, 0..) |*string, i| string.* = try stringArg(self, try self.heap.getListItem(list_id, i));
    return out;
}

pub fn stringListInternIdsArg(self: *VM, arg: Value) ![]InternId {
    const list = try vm_force.forceValue(self, arg);
    if (!list.isList()) return error.TypeError;

    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    const ids = try self.allocator.alloc(InternId, items.len);
    errdefer self.allocator.free(ids);
    for (ids, 0..) |*id, i| {
        const value = try vm_force.forceValue(self, try self.heap.getListItem(list_id, i));
        if (!isPlainString(value)) return error.TypeError;
        // Needles are matched by id-resolved bytes repeatedly; heap-resident
        // needles intern here (short, bounded set).
        id.* = try vm_strings.stringNameId(self, value);
    }
    return ids;
}

pub fn builtinToString(self: *VM, arg: Value) !Value {
    return coerceToStringValue(self, arg);
}

pub fn coerceToStringId(self: *VM, arg: Value) !InternId {
    return vm_strings.stringNameId(self, try coerceToStringValue(self, arg));
}

pub fn coerceToStringValue(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    switch (value.kind()) {
        .string, .string_context, .heap_string => return value,
        .path => return Value.string(value.asInternId()),
        .int, .boxed_int => {
            var buf: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{}", .{int_mod.get(value, self.heap)}) catch unreachable;
            return vm_strings.makeUniqueString(self, s);
        },
        .float => {
            // Nix coerces a float with C++ `std::to_string` — fixed-point with
            // 6 fractional digits (`1.0` → "1.000000", `1.5e-6` → "0.000002"),
            // NOT the shortest `%g` form used to *print* a value.
            var buf: [numeric.to_string_max_len]u8 = undefined;
            return vm_strings.makeUniqueString(self, numeric.formatToString(&buf, value.asFloat()));
        },
        .bool_false, .null => return Value.string(try self.intern.intern("")),
        .bool_true => return Value.string(try self.intern.intern("1")),
        .list => return coerceListToStringValue(self, value.asObjectId()),
        .attrs => return coerceAttrsToStringValue(self, value),
        else => return error.TypeError,
    }
}

pub fn coerceListToStringId(self: *VM, list_id: ObjectId) !InternId {
    return vm_strings.stringNameId(self, try coerceListToStringValue(self, list_id));
}

pub fn coerceListToStringValue(self: *VM, list_id: ObjectId) !Value {
    // A nested list recurses here just as an attrset does through
    // `coerceAttrsToStringValue`, so it takes a level too.
    try vm_strings.coercionEnter(self);
    defer vm_strings.coercionExit(self);

    // GC: `list_id` is a bare id and we force-walk the list (recursively for
    // nested lists/attrs); root the container across the walk.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, Value.list(list_id));
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(self.allocator);
    var ctx: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer ctx.deinit(self.allocator);

    var first = true;
    var trailing_empty_list = false;
    const list_len = try self.heap.getListLen(list_id);
    var i: usize = 0;
    while (i < list_len) : (i += 1) {
        const item = try self.heap.getListItem(list_id, i);
        // GC: re-root the accumulated context values across each item's forces.
        const iter_roots = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, iter_roots);
        for (ctx.items) |e| vm_force.rootKeep(self, e.value);
        const forced = try vm_force.forceValue(self, item);
        if (try isEmptyListStringItem(self, forced)) {
            if (!first) trailing_empty_list = true;
            continue;
        }
        if (!first) try out.append(self.allocator, ' ');
        first = false;
        trailing_empty_list = false;
        const item_value = try coerceToStringValue(self, forced);
        // GC: `item_value` may be a FRESH context string (nested-list/attrs
        // coercion), reachable only through this Zig local — not the rooted
        // list arg. `appendContextEntry` below forces (context merge), which
        // can collect; root `item_value` so its context slice isn't swept
        // mid-iteration (w>1 UAF). Same discipline as concatStringsSep.
        vm_force.rootKeep(self, item_value);
        try out.appendSlice(self.allocator, try vm_strings.stringBytes(self, item_value));
        const item_cv = try string_context.contextEntriesForValue(self, item_value);
        for (item_cv.names, item_cv.values) |entry_name, entry_value| {
            try string_context.appendContextEntry(self, &ctx, entry_name, entry_value);
        }
    }
    if (trailing_empty_list) try out.append(self.allocator, ' ');

    if (ctx.items.len == 0) return vm_strings.makeString(self, out.items);
    return Value.contextString(try self.heap.addContextStringEntries(try self.intern.intern(out.items), ctx.items));
}

pub fn isEmptyListStringItem(self: *VM, value: Value) !bool {
    return value.isList() and (try self.heap.getList(value.asObjectId())).len == 0;
}

pub fn coerceAttrsToStringValue(self: *VM, attrs: Value) !Value {
    try vm_strings.coercionEnter(self);
    defer vm_strings.coercionExit(self);

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, attrs); // held across getAttrValue + callValue + coerce
    const to_string_id = try self.intern.wellKnown(.to_string);
    if (self.heap.getAttrValue(attrs.asObjectId(), to_string_id)) |to_string| {
        const result = try vm_closures.callValue(self, try vm_force.forceValue(self, to_string), attrs);
        return coerceToStringValue(self, result);
    } else |err| switch (err) {
        error.MissingAttribute => {},
        else => return err,
    }

    const out_path_id = try self.intern.wellKnown(.out_path);
    const out_path = self.heap.getAttrValue(attrs.asObjectId(), out_path_id) catch |err| switch (err) {
        error.MissingAttribute => return error.TypeError,
        else => return err,
    };
    return coerceToStringValue(self, out_path);
}

pub fn coerceDerivationStringValue(self: *VM, arg: Value) !Value {
    const value = try vm_force.forceValue(self, arg);
    switch (value.kind()) {
        .string, .string_context, .heap_string => return value,
        .path => return sourcePathStringValue(self, value.asInternId()),
        .int, .boxed_int => {
            var buf: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{}", .{int_mod.get(value, self.heap)}) catch unreachable;
            return vm_strings.makeUniqueString(self, s);
        },
        .float => {
            // Nix coerces a float with C++ `std::to_string` — fixed-point with
            // 6 fractional digits (`1.0` → "1.000000", `1.5e-6` → "0.000002"),
            // NOT the shortest `%g` form used to *print* a value.
            var buf: [numeric.to_string_max_len]u8 = undefined;
            return vm_strings.makeUniqueString(self, numeric.formatToString(&buf, value.asFloat()));
        },
        .bool_false, .null => return Value.string(try self.intern.intern("")),
        .bool_true => return Value.string(try self.intern.intern("1")),
        .list => return coerceDerivationListToStringValue(self, value.asObjectId()),
        .attrs => return coerceDerivationAttrsToStringValue(self, value),
        else => return error.TypeError,
    }
}

pub fn coerceDerivationListToStringValue(self: *VM, list_id: ObjectId) !Value {
    // Each nested list/attrs level counts against `max-call-depth`, as in
    // `coerceListToStringValue`; a self-referential value errs instead of
    // overflowing the native stack.
    try vm_strings.coercionEnter(self);
    defer vm_strings.coercionExit(self);

    // GC: root the (bare-id) list across the recursive force-walk.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, Value.list(list_id));
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(self.allocator);
    var ctx: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer ctx.deinit(self.allocator);

    var first = true;
    var trailing_empty_list = false;
    const items = try self.heap.getList(list_id);
    vm_force.forceListCoerceAccelerate(self, list_id, items);
    for (items) |item| {
        // GC: the `ctx` accumulator holds merged context values (new attrs) in
        // Zig memory across each later item's forces; re-root them per item.
        const iter_roots = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, iter_roots);
        if (self.heap.collection.rootActive()) {
            for (ctx.items) |e| vm_force.rootKeep(self, e.value);
        }
        const forced = try vm_force.forceValue(self, item);
        if (try isEmptyListStringItem(self, forced)) {
            if (!first) trailing_empty_list = true;
            continue;
        }
        if (!first) try out.append(self.allocator, ' ');
        first = false;
        trailing_empty_list = false;
        const item_value = try coerceDerivationStringValue(self, forced);
        // GC: `item_value` may be a FRESH context string (nested-list/attrs
        // coercion) held only in this Zig local — not the rooted list arg.
        // `appendContextEntry` forces (context merge) and can collect; root
        // `item_value` so its context slice survives (w>1 UAF on the drv
        // env-building hot path). Same discipline as concatStringsSep.
        vm_force.rootKeep(self, item_value);
        try out.appendSlice(self.allocator, try vm_strings.stringBytes(self, item_value));
        const item_cv = try string_context.contextEntriesForValue(self, item_value);
        for (item_cv.names, item_cv.values) |entry_name, entry_value| {
            try string_context.appendContextEntry(self, &ctx, entry_name, entry_value);
        }
    }
    if (trailing_empty_list) try out.append(self.allocator, ' ');

    if (ctx.items.len == 0) return vm_strings.makeString(self, out.items);
    return Value.contextString(try self.heap.addContextStringEntries(try self.intern.intern(out.items), ctx.items));
}

pub fn coerceDerivationAttrsToStringValue(self: *VM, attrs: Value) !Value {
    try vm_strings.coercionEnter(self);
    defer vm_strings.coercionExit(self);

    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, attrs); // held across getAttrValue + callValue + coerce
    const to_string_id = try self.intern.wellKnown(.to_string);
    if (self.heap.getAttrValue(attrs.asObjectId(), to_string_id)) |to_string| {
        const result = try vm_closures.callValue(self, try vm_force.forceValue(self, to_string), attrs);
        return coerceDerivationStringValue(self, result);
    } else |err| switch (err) {
        error.MissingAttribute => {},
        else => return err,
    }

    const out_path_id = try self.intern.wellKnown(.out_path);
    const out_path = self.heap.getAttrValue(attrs.asObjectId(), out_path_id) catch |err| switch (err) {
        error.MissingAttribute => return error.TypeError,
        else => return err,
    };
    return coerceDerivationStringValue(self, out_path);
}
