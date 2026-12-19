//! Helpers shared across the builtin families: builtin-thunk/closure
//! construction, the recursive-JSON cycle guard (SeenJsonObject), and the
//! adaptive name->index lookup (NameIndex) for accumulate-by-name builtins.

const std = @import("std");
const VM = @import("../context.zig").VM;
const Value = @import("runtime").value.Value;
const BuiltinId = @import("runtime").builtins.BuiltinId;
const InternId = @import("runtime").types.InternId;
const ObjectId = @import("runtime").types.ObjectId;
const vm_force = @import("../force.zig");
const vm_strings = @import("../strings.zig");
const vm_equality = @import("../equality.zig");
const vm_closures = @import("../closures.zig");
const vm_trace = @import("../trace.zig");
const grisu2 = @import("runtime").grisu2;

/// Nix's `forceFunction`: force `arg`, which must be callable (a lambda, a
/// builtin, or a set with `__functor`) even if it is never called.
pub fn forceFunction(self: *VM, arg: Value) !Value {
    const func = try vm_force.forceValue(self, arg);
    if (!try @import("strings.zig").isCallable(self, func)) return vm_trace.notCallableError(self, func);
    return func;
}

/// Format a float exactly as Nix's `builtins.toJSON` does (via nlohmann::json).
/// nlohmann's Grisu2 is usually the shortest round-tripping decimal but is not
/// always optimal, so it disagrees with Zig's Ryu (`{d}`/`{e}`) on ~0.6% of
/// doubles — enough to change a generated JSON file's bytes and every drvPath
/// built from it. `grisu2.format` is a faithful port of nlohmann's `to_chars`,
/// validated byte-for-byte against the nlohmann oracle over ~2M random doubles,
/// so this matches Nix exactly (fixed vs `e±NN` notation, the `.0` suffix, and
/// the shortest-or-one-longer digit string). Non-finite serializes as `null`.
pub const json_float_buffer_size = 512;
pub fn jsonFloatText(buf: []u8, v: f64) []const u8 {
    return grisu2.format(buf, v);
}

// SIMD scan for JSON string escaping (0x00..0x1F, '"', '\\'). Matches
// std.json.Stringify.encodeJsonString(., .{}) byte-for-byte while bulk-copying
// escape-free spans instead of switching byte-by-byte.
const json_vec_len: comptime_int = std.simd.suggestVectorLength(u8) orelse 0;
const JsonVec = @Vector(json_vec_len, u8);
const JsonMask = @Int(.unsigned, if (json_vec_len == 0) 1 else json_vec_len);

inline fn nextJsonEscape(text: []const u8, start: usize) usize {
    var i = start;
    if (comptime json_vec_len > 0) {
        while (i + json_vec_len <= text.len) {
            const v: JsonVec = text[i..][0..json_vec_len].*;
            var m: JsonMask = @bitCast(v < @as(JsonVec, @splat(0x20)));
            m |= @bitCast(v == @as(JsonVec, @splat('"')));
            m |= @bitCast(v == @as(JsonVec, @splat('\\')));
            if (m != 0) return i + @ctz(m);
            i += json_vec_len;
        }
    }
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c < 0x20 or c == '"' or c == '\\') return i;
    }
    return text.len;
}

inline fn jsonEscapeSeq(c: u8, hex_buf: *[6]u8) []const u8 {
    return switch (c) {
        '"' => "\\\"",
        '\\' => "\\\\",
        0x08 => "\\b",
        0x0c => "\\f",
        '\n' => "\\n",
        '\r' => "\\r",
        '\t' => "\\t",
        else => blk: {
            const hex = "0123456789abcdef";
            hex_buf.* = .{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
            break :blk hex_buf[0..];
        },
    };
}

pub fn writeJsonString(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeByte('"');
    var start: usize = 0;
    var hex_buf: [6]u8 = undefined;
    var i = nextJsonEscape(text, 0);
    while (i < text.len) : (i = nextJsonEscape(text, i)) {
        if (i > start) try writer.writeAll(text[start..i]);
        try writer.writeAll(jsonEscapeSeq(text[i], &hex_buf));
        start = i + 1;
        i += 1;
    }
    if (start < text.len) try writer.writeAll(text[start..]);
    try writer.writeByte('"');
}

pub fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) !void {
    try out.append(allocator, '"');
    var start: usize = 0;
    var hex_buf: [6]u8 = undefined;
    var i = nextJsonEscape(text, 0);
    while (i < text.len) : (i = nextJsonEscape(text, i)) {
        if (i > start) try out.appendSlice(allocator, text[start..i]);
        try out.appendSlice(allocator, jsonEscapeSeq(text[i], &hex_buf));
        start = i + 1;
        i += 1;
    }
    if (start < text.len) try out.appendSlice(allocator, text[start..]);
    try out.append(allocator, '"');
}

/// Cycle-guard for the recursive JSON writers (`toJSON`, structured
/// derivation env). A stack of (kind, id) pairs; `enterJsonObject` refuses a
/// re-entry into an object already on the stack so a self-referential
/// list/attrset raises `RecursiveThunk` instead of looping. Callers push on
/// descent and `pop()` on the way out.
pub const SeenJsonKind = enum { list, attrs };

pub const SeenJsonObject = struct {
    kind: SeenJsonKind,
    id: ObjectId,
};

pub fn enterJsonObject(self: *VM, kind: SeenJsonKind, id: ObjectId, seen: *std.ArrayListUnmanaged(SeenJsonObject)) !bool {
    for (seen.items) |item| {
        if (item.kind == kind and item.id == id) return false;
    }
    try seen.append(self.allocator, .{ .kind = kind, .id = id });
    return true;
}

pub fn makeBuiltinClosure(self: *VM, builtin_id: u16, args: []const Value) !Value {
    return Value.builtinClosure(try self.heap.addBuiltinClosure(builtin_id, args));
}

pub fn makeBuiltinThunk(self: *VM, id: BuiltinId, args: []const Value) !Value {
    return vm_force.makeThunk(self, try makeBuiltinClosure(self, @backingInt(id), args));
}

/// Cross-category helper: linear index of a group whose `.name` matches
/// `name`. Used by both `zipAttrsWith` (attrsets) and `groupBy` (lists).
pub fn groupIndex(groups: anytype, name: InternId) ?usize {
    for (groups, 0..) |group, i| {
        if (group.name == name) return i;
    }
    return null;
}

/// Adaptive name→index lookup for accumulate-by-name builtins
/// (`zipAttrsWith`, `groupBy`, `listToAttrs`). Small accumulations keep
/// the allocation-free linear scan; once the item list crosses a
/// threshold, a hash map is built once and kept in sync, replacing the
/// O(n) rescan per element (O(n²) total on large inputs — hit hard by
/// nixpkgs-scale attrset merges, but generic to any large workload).
/// Purely a lookup-structure swap: match results, and therefore
/// insertion order and output bytes, are identical.
pub const NameIndex = struct {
    map: std.AutoHashMapUnmanaged(InternId, usize) = .empty,
    built: bool = false,

    /// Linear-scan cutoff. Below this the scan is cheaper than hashing;
    /// crossing it pays one O(n) build and then O(1) per lookup.
    const streaming_threshold: usize = 32;

    pub fn deinit(self: *NameIndex, allocator: std.mem.Allocator) void {
        self.map.deinit(allocator);
    }

    /// Index of the item whose `.name == name`, or null. `items` must be
    /// the same list every call and must only grow via `record`ed
    /// appends (names unique), so the built map stays in sync.
    pub fn find(self: *NameIndex, allocator: std.mem.Allocator, items: anytype, name: InternId) !?usize {
        if (!self.built) {
            if (items.len < streaming_threshold) return groupIndex(items, name);
            try self.map.ensureTotalCapacity(allocator, @intCast(items.len));
            for (items, 0..) |item, i| self.map.putAssumeCapacity(item.name, i);
            self.built = true;
        }
        return self.map.get(name);
    }

    /// Tell the index the caller appended `name` at `index`.
    pub fn record(self: *NameIndex, allocator: std.mem.Allocator, name: InternId, index: usize) !void {
        if (self.built) try self.map.put(allocator, name, index);
    }

    pub const GetOrPutResult = struct {
        found_existing: bool,
        index: usize,
    };

    /// Single-lookup find-or-insert for unique-key accumulators. When the hash
    /// map is active this performs one hash probe instead of `find` + `record`.
    /// When `found_existing == false`, the caller must append `name` at
    /// `items.len` immediately so the index stays in sync.
    pub fn getOrPut(self: *NameIndex, allocator: std.mem.Allocator, items: anytype, name: InternId) !GetOrPutResult {
        if (!self.built) {
            if (groupIndex(items, name)) |existing| {
                return .{ .found_existing = true, .index = existing };
            }
            if (items.len < streaming_threshold) {
                return .{ .found_existing = false, .index = items.len };
            }
            try self.map.ensureTotalCapacity(allocator, @intCast(items.len + 1));
            for (items, 0..) |item, i| self.map.putAssumeCapacity(item.name, i);
            self.map.putAssumeCapacity(name, items.len);
            self.built = true;
            return .{ .found_existing = false, .index = items.len };
        }
        const gop = try self.map.getOrPut(allocator, name);
        if (gop.found_existing) return .{ .found_existing = true, .index = gop.value_ptr.* };
        gop.value_ptr.* = items.len;
        return .{ .found_existing = false, .index = items.len };
    }
};

/// Cross-category helper: the closure half of
/// `force.isSpeculatableBuiltinClosure`'s map-style branch: speculate iff
/// the user function is a `.closure` whose body chunk is substantial. (That
/// branch also speculates on expensive builtins via `isSpeculatableMapFunc`;
/// this fast path only handles the closure case.) Used by `map`/`genList`
/// (lists) and `mapAttrs` (attrsets).
pub fn isSpeculatableUserFunc(self: *VM, func: Value) bool {
    if (!func.isNixClosure()) return false;
    return @import("../force_speculate.zig").isSpeculatableClosureChunk(self, func);
}

/// Minimum bytecode size for a 1-arg callable to be worth wrapping in
/// per-element thunks and fanning out in demand-guaranteed list builtins
/// (`concatMap`, `filter`). Filters trivial inline lambdas (`x: [x]`,
/// `x: x != null`, `x: x.foo`) while admitting recursive/multi-call bodies
/// (e.g. `lib.collect`) below creation-time speculation's 256B threshold.
pub const parallel_map_min_code_bytes: usize = 24;

pub fn isParallelizableMapFunc(self: *VM, func: Value) bool {
    if (func.isNixClosure()) {
        const c = vm_closures.closureRef(self, func) catch return false;
        const ch = self.registry.get(c.chunk_id) orelse return false;
        return ch.arity == 1 and ch.code.len >= parallel_map_min_code_bytes;
    }
    if (func.isPartialApp()) {
        const pa = self.heap.getPartialApp(func.asObjectId()) catch return false;
        if (!pa.func.isNixClosure()) return false;
        const c = vm_closures.closureRef(self, pa.func) catch return false;
        const ch = self.registry.get(c.chunk_id) orelse return false;
        return pa.args.len + 1 == ch.arity and ch.code.len >= parallel_map_min_code_bytes;
    }
    if (func.isBuiltin()) {
        return @import("../force_speculate.zig").isExpensiveBuiltin(@fromBackingInt(@intCast(func.asBuiltinId())));
    }
    return false;
}
