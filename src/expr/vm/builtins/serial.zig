//! Grab-bag of Nix serialization and parsing builtins: toJSON/toXML,
//! fromJSON/fromTOML, compareVersions/splitVersion, the regex match/split
//! builtins, and parseDrvName.

const std = @import("std");
const VM = @import("../context.zig").VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const ObjectId = types.ObjectId;
const InternId = types.InternId;
const heap_mod = @import("runtime").heap;
const int_mod = @import("runtime").int;
const numeric = @import("runtime").numeric;
const version = @import("runtime").version;
const regex = @import("../../support.zig").regex;
const toml = @import("../../support.zig").toml;
const prof = @import("../../probe.zig").prof;
const prof_census = @import("../../probe.zig").prof_census;
const FutureState = @import("runtime").future.FutureState;
const attrsets = @import("attrsets.zig");
const shared = @import("shared.zig");
const strings = @import("strings.zig");
const string_context = @import("string_context.zig");
const vm_force = @import("../force.zig");
const vm_access = @import("../access.zig");
const vm_strings = @import("../strings.zig");
const vm_closures = @import("../closures.zig");
const vm_trace = @import("../trace.zig");
const equality = @import("../equality.zig");

const appendContextEntry = string_context.appendContextEntry;
const contextEntriesForValue = string_context.contextEntriesForValue;
const isPlainString = strings.isPlainString;
const sourcePathStringValue = strings.sourcePathStringValue;
const stringArg = strings.stringArg;
const stringTextInternId = strings.stringTextInternId;
const sortedAttrEntries = attrsets.sortedAttrEntries;

pub fn builtinToJSON(self: *VM, arg: Value) !Value {
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();

    var context: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer context.deinit(self.allocator);

    try writeJsonValueCollectingContext(self, &out.writer, arg, &context);
    const text = try out.toOwnedSlice();
    defer self.allocator.free(text);
    if (comptime prof.enabled) if (self.workerId() == 0)
        prof_census.recordLongString(text.len, context.items.len != 0);
    if (context.items.len == 0) return vm_strings.makeString(self, text);
    return Value.contextString(try self.heap.addContextStringEntries(try self.intern.intern(text), context.items));
}

/// Serialize as `builtins.toJSON` does, discarding the string context the
/// coercions produce -- a writer has nowhere to put it.
pub fn writeJsonValue(self: *VM, writer: *std.Io.Writer, value: Value) !void {
    try writeJsonValueCollectingContext(self, writer, value, null);
}

const JsonContext = struct {
    entries: *std.ArrayListUnmanaged(heap_mod.AttrEntry),
    gen: u64 = 0,
    rooted_gen: u64 = 0,
};

fn writeJsonValueCollectingContext(
    self: *VM,
    writer: *std.Io.Writer,
    value: Value,
    context: ?*std.ArrayListUnmanaged(heap_mod.AttrEntry),
) !void {
    var seen: std.ArrayListUnmanaged(SeenJsonObject) = .empty;
    defer seen.deinit(self.allocator);

    var ctx_state: JsonContext = if (context) |entries| .{ .entries = entries } else undefined;
    try writeJsonValueInner(self, writer, value, &seen, if (context != null) &ctx_state else null);
}

const SeenJsonObject = shared.SeenJsonObject;

fn writeJsonValueInner(
    self: *VM,
    writer: *std.Io.Writer,
    value: Value,
    seen: *std.ArrayListUnmanaged(SeenJsonObject),
    context: ?*JsonContext,
) anyerror!void {
    // GC: the `context` accumulator holds freshly-produced context values (heap
    // objects not on the VM stack) that must survive the force below and the
    // recursive subtree. Only re-root when GC is armed AND `context.gen` has
    // advanced past the generation already rooted by a live ancestor frame.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    const saved_rooted_gen = if (context) |c| c.rooted_gen else 0;
    defer if (context) |c| {
        c.rooted_gen = saved_rooted_gen;
    };
    if (context) |c| {
        if (self.heap.collection.rootActive() and c.entries.items.len != 0 and c.rooted_gen != c.gen) {
            for (c.entries.items) |held| vm_force.rootKeep(self, held.value);
            c.rooted_gen = c.gen;
        }
    }

    const forced = try vm_force.forceValue(self, value);
    switch (forced.kind()) {
        .null => try writer.writeAll("null"),
        .bool_false => try writer.writeAll("false"),
        .bool_true => try writer.writeAll("true"),
        .int => try writer.print("{}", .{forced.asInt()}),
        .boxed_int => try writer.print("{}", .{try self.heap.getBoxedInt(forced.asObjectId())}),
        .float => {
            var fbuf: [shared.json_float_buffer_size]u8 = undefined;
            try writer.writeAll(shared.jsonFloatText(&fbuf, forced.asFloat()));
        },
        .string, .string_context, .heap_string => try writeJsonStringValue(self, writer, forced, context),
        .path => {
            const string_value = try sourcePathStringValue(self, forced.asInternId());
            try writeJsonStringValue(self, writer, string_value, context);
        },
        .list => try writeJsonList(self, writer, forced.asObjectId(), seen, context),
        .attrs => {
            const peeled = try peelToStringOutPath(self, forced);
            vm_force.rootKeep(self, peeled.value);
            if (peeled.value.isAttrs()) {
                try writeJsonAttrs(self, writer, peeled.value.asObjectId(), seen, context);
            } else if (peeled.through_to_string and peeled.value.isPath()) {
                // Nix's quirk: a path from `__toString` isn't copied.
                try writeJsonStringValue(self, writer, Value.string(peeled.value.asInternId()), context);
            } else {
                try writeJsonValueInner(self, writer, peeled.value, seen, context);
            }
        },
        .closure, .builtin, .builtin_closure, .partial_app => return error.TypeError,
        .thunk => unreachable,
    }
}

fn writeJsonStringValue(
    self: *VM,
    writer: *std.Io.Writer,
    value: Value,
    context: ?*JsonContext,
) !void {
    const text = try vm_strings.stringBytes(self, value);
    // Nix's toJSON errors on invalid UTF-8 (JSON strings must be valid UTF-8).
    if (!std.unicode.utf8ValidateSlice(text)) return error.TypeError;
    try shared.writeJsonString(writer, text);
    if (context) |ctx| {
        // GC: `value` may be a FRESH context string (path/attrs coercion by the
        // caller) reachable only through this Zig local. `appendContextEntry`
        // forces (context merge) and can collect; root `value` so the context
        // slice being iterated isn't swept mid-loop (w>1 UAF).
        const gc_roots = vm_force.rootsBegin(self);
        defer vm_force.rootsEnd(self, gc_roots);
        vm_force.rootKeep(self, value);
        const cv_ = try contextEntriesForValue(self, value);
        if (cv_.names.len != 0) {
            for (cv_.names, cv_.values) |entry_name, entry_value| {
                try appendContextEntry(self, ctx.entries, entry_name, entry_value);
            }
            ctx.gen += 1;
        }
    }
}

pub const Peeled = struct {
    /// Forced: anything but a set, or a set with neither attribute.
    value: Value,
    /// Some `__toString` was called on the way.
    through_to_string: bool,
};

/// Nix's `peelToStringOutPath`, how `toJSON` (and structured attrs) see a
/// set: follow `__toString` (called with the set) and else `outPath`, again
/// and again, and serialize whatever is left. So `toJSON { outPath = 1; }`
/// is `1` and `toJSON { outPath.a = 1; }` is `{"a":1}`. A `__toString` must
/// end in a string or a path. The caller roots the result.
pub fn peelToStringOutPath(self: *VM, attrs: Value) !Peeled {
    return peelFrom(self, attrs, false);
}

fn peelFrom(self: *VM, value: Value, through_to_string: bool) anyerror!Peeled {
    const forced = try vm_force.forceValue(self, value);
    if (!forced.isAttrs()) return peeledEnd(self, forced, through_to_string);
    try vm_strings.coercionEnter(self);
    defer vm_strings.coercionExit(self);
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, forced);

    const attrs_id = forced.asObjectId();
    if (try vm_access.lookupAttrOpt(self, attrs_id, try self.intern.wellKnown(.to_string))) |to_string| {
        const result = try vm_closures.callValue(self, try vm_force.forceValue(self, to_string), forced);
        vm_force.rootKeep(self, result);
        return peelFrom(self, result, true);
    }
    if (try vm_access.lookupAttrOpt(self, attrs_id, try self.intern.wellKnown(.out_path))) |out_path| {
        return peelFrom(self, out_path, through_to_string);
    }
    return peeledEnd(self, forced, through_to_string);
}

fn peeledEnd(self: *VM, value: Value, through_to_string: bool) !Peeled {
    // `__toString`'s result is coerced weakly, as Nix does: anything but a
    // string or path fails the coercion (`42` is not stringified).
    if (through_to_string and !isStringLikeValue(value)) return vm_trace.coercionError(self, value);
    return .{ .value = value, .through_to_string = through_to_string };
}

fn isStringLikeValue(value: Value) bool {
    return value.isString() or value.isContextString() or value.isHeapString() or value.isPath();
}

fn writeJsonList(
    self: *VM,
    writer: *std.Io.Writer,
    id: ObjectId,
    seen: *std.ArrayListUnmanaged(SeenJsonObject),
    context: ?*JsonContext,
) !void {
    if (!try shared.enterJsonObject(self, .list, id, seen)) return error.RecursiveThunk;
    defer _ = seen.pop();

    // GC: `id` is a bare list id whose element slice is force-walked below; keep
    // the list live across the child forces.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, Value.list(id));

    const items = try self.heap.getList(id);
    vm_force.forceListCoerceAccelerate(self, id, items);

    try writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try writer.writeByte(',');
        try writeJsonValueInner(self, writer, item, seen, context);
    }
    try writer.writeByte(']');
}

fn writeJsonAttrs(
    self: *VM,
    writer: *std.Io.Writer,
    id: ObjectId,
    seen: *std.ArrayListUnmanaged(SeenJsonObject),
    context: ?*JsonContext,
) !void {
    if (!try shared.enterJsonObject(self, .attrs, id, seen)) return error.RecursiveThunk;
    defer _ = seen.pop();

    // GC: `sorted` is a private copy of the attr entries whose values reference
    // heap objects reachable only via the attrs object; keep it live across the
    // per-entry forces below.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, Value.attrs(id));

    // Start parallel coercion fan-out before sorting keys so idle workers begin
    // evaluating option/attr subtrees immediately while this thread sorts.
    const view = try self.heap.materializeAttrs(id);
    vm_force.forceAttrsCoerceAccelerate(self, id, view.values);

    if (self.heap.flatAttrsShapeId(id)) |shape_id| {
        const lex = try self.heap.shapes.getOrBuildLexOrder(self.heap.allocator, self.intern, shape_id);
        try writer.writeByte('{');
        for (lex, 0..) |idx, i| {
            if (i > 0) try writer.writeByte(',');
            try shared.writeJsonString(writer, self.intern.get(view.names[idx]));
            try writer.writeByte(':');
            try writeJsonValueInner(self, writer, view.values[idx], seen, context);
        }
        try writer.writeByte('}');
        return;
    }

    const sorted = try sortedAttrEntries(self, Value.attrs(id));
    defer self.allocator.free(sorted);

    try writer.writeByte('{');
    for (sorted, 0..) |entry, i| {
        if (i > 0) try writer.writeByte(',');
        try shared.writeJsonString(writer, self.intern.get(entry.name));
        try writer.writeByte(':');
        try writeJsonValueInner(self, writer, entry.value, seen, context);
    }
    try writer.writeByte('}');
}

pub fn builtinToXML(self: *VM, arg: Value) !Value {
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();

    var context: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer context.deinit(self.allocator);

    // No deep force first: `.strict` forces each value as the walk reaches it,
    // which is how Nix does it and is what lets the `<repeated />` short-circuit
    // work at all. Deep-forcing up front walks a derivation's out/all
    // self-reference before the writer can collapse it.
    try writeXmlDocument(self, &out.writer, try vm_force.forceValue(self, arg), &context, .strict);

    const text = try out.toOwnedSlice();
    defer self.allocator.free(text);
    if (comptime prof.enabled) if (self.workerId() == 0)
        prof_census.recordLongString(text.len, context.items.len != 0);
    if (context.items.len == 0) return vm_strings.makeString(self, text);
    return Value.contextString(try self.heap.addContextStringEntries(try self.intern.intern(text), context.items));
}

pub fn writeLazyXmlValue(self: *VM, writer: *std.Io.Writer, value: Value) !void {
    try writeXmlDocument(self, writer, try vm_force.forceValue(self, value), null, .lazy);
}

/// `builtins.toXML` must render every value (Nix forces during traversal);
/// only the CLI's lazy `--xml` renderer shows still-undemanded thunks as
/// `<unevaluated />`. The distinction matters under speculation: a
/// speculative force resolves thunks WITHOUT marking them demanded, so a
/// demand-flag-sensitive strict render would bake `<unevaluated />` into a
/// cached string that the real demander then observes.
const XmlMode = enum { strict, lazy };

/// Derivations already expanded in this document, keyed by `drvPath`. A
/// derivation reached a second time renders as `<repeated />` instead of its
/// attrs, which is what stops the `out`/`all` self-reference every derivation
/// carries from recursing forever. Document-scoped, as in Nix: two occurrences
/// of one derivation collapse even when neither encloses the other.
const DrvsSeen = std.AutoHashMapUnmanaged(InternId, void);

fn writeXmlDocument(
    self: *VM,
    writer: *std.Io.Writer,
    value: Value,
    context: ?*std.ArrayListUnmanaged(heap_mod.AttrEntry),
    mode: XmlMode,
) !void {
    var drvs_seen: DrvsSeen = .empty;
    defer drvs_seen.deinit(self.allocator);
    try writer.writeAll("<?xml version='1.0' encoding='utf-8'?>\n<expr>\n");
    try writeXmlValue(self, writer, value, 1, context, mode, &drvs_seen);
    try writer.writeAll("</expr>\n");
}

fn writeXmlValue(
    self: *VM,
    writer: *std.Io.Writer,
    value: Value,
    depth: usize,
    context: ?*std.ArrayListUnmanaged(heap_mod.AttrEntry),
    mode: XmlMode,
    drvs_seen: *DrvsSeen,
) anyerror!void {
    // A cyclic value (`let x = { a = x; }; in x`) has no other bound: the walk
    // below recurses on the native stack and the writer keeps producing output,
    // so `--xml` runs until the stack faults or the disk fills. Bound it by call
    // depth rather than a `seen` set — Nix bounds the same shape that way, and a
    // `seen` set would also collapse legitimate sharing, where a DAG's repeated
    // subtree must render once per occurrence.
    try vm_strings.coercionEnter(self);
    defer vm_strings.coercionExit(self);

    const maybe_forced = switch (mode) {
        .strict => try vm_force.forceValue(self, value),
        .lazy => try xmlVisibleValue(self, value),
    };
    const forced = maybe_forced orelse {
        try writeXmlIndent(writer, depth);
        try writer.writeAll("<unevaluated />\n");
        return;
    };

    try writeXmlIndent(writer, depth);
    switch (forced.kind()) {
        .null => try writer.writeAll("<null />\n"),
        .bool_false => try writer.writeAll("<bool value=\"false\" />\n"),
        .bool_true => try writer.writeAll("<bool value=\"true\" />\n"),
        .int => try writer.print("<int value=\"{}\" />\n", .{forced.asInt()}),
        .boxed_int => try writer.print("<int value=\"{}\" />\n", .{try self.heap.getBoxedInt(forced.asObjectId())}),
        .float => {
            // Nix streams the double with the default precision: `%g`.
            var buf: [numeric.g_max_len]u8 = undefined;
            try writer.print("<float value=\"{s}\" />\n", .{numeric.formatG(&buf, forced.asFloat(), 6)});
        },
        .string => {
            try writer.writeAll("<string value=\"");
            try writeXmlEscaped(writer, self.intern.get(forced.asInternId()));
            try writer.writeAll("\" />\n");
        },
        .heap_string => {
            try writer.writeAll("<string value=\"");
            try writeXmlEscaped(writer, try vm_strings.stringBytes(self, forced));
            try writer.writeAll("\" />\n");
        },
        .string_context => {
            try writer.writeAll("<string value=\"");
            try writeXmlEscaped(writer, try vm_strings.stringBytes(self, forced));
            try writer.writeAll("\" />\n");
            if (context) |entries| {
                const cv = try contextEntriesForValue(self, forced);
                for (cv.names, cv.values) |entry_name, entry_value| {
                    try appendContextEntry(self, entries, entry_name, entry_value);
                }
            }
        },
        .path => {
            try writer.writeAll("<path value=\"");
            try writeXmlEscaped(writer, self.intern.get(forced.asInternId()));
            try writer.writeAll("\" />\n");
        },
        .list => try writeXmlList(self, writer, forced.asObjectId(), depth, context, mode, drvs_seen),
        .attrs => try writeXmlAttrs(self, writer, forced.asObjectId(), depth, context, mode, drvs_seen),
        .closure => try writeXmlFunction(self, writer, forced, depth),
        // Nix only describes lambdas; a primop, applied or not, is
        // `<unevaluated />`.
        .builtin, .builtin_closure => try writer.writeAll("<unevaluated />\n"),
        .partial_app => try writer.writeAll("<function />\n"),
        .thunk => unreachable,
    }
}

fn xmlVisibleValue(self: *VM, value: Value) anyerror!?Value {
    return switch (value.kind()) {
        .thunk => xmlThunkValue(self, value.asObjectId()),
        else => value,
    };
}

fn xmlThunkValue(self: *VM, id: ObjectId) anyerror!?Value {
    const thunk = try self.heap.getThunk(id);
    const state: FutureState = thunk.future.stateField(.acquire);
    if (state != .resolved) return null;
    // Speculation can resolve a thunk before any real observer touches it.
    // Lazy XML treats those as still unevaluated so speculation stays
    // invisible — the rendered output matches the no-helper case.
    if (!thunk.isDemanded()) return null;
    if (self.incremental) |inc| if (inc.isSuspect(id)) {
        // Verify (incremental revision) before reading, then look again.
        _ = try vm_force.forceValue(self, Value.thunk(id));
        return xmlThunkValue(self, id);
    };
    vm_force.incObserve(self, id);
    return xmlVisibleValue(self, thunk.payload.result);
}

fn writeXmlList(
    self: *VM,
    writer: *std.Io.Writer,
    id: ObjectId,
    depth: usize,
    context: ?*std.ArrayListUnmanaged(heap_mod.AttrEntry),
    mode: XmlMode,
    drvs_seen: *DrvsSeen,
) !void {
    // GC: keep the bare list id live across the child force-walk below, plus the
    // accumulated `context` values (heap objects not on the VM stack).
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, Value.list(id));
    if (context) |entries| for (entries.items) |held| vm_force.rootKeep(self, held.value);

    try writer.writeAll("<list>\n");
    const n = try self.heap.getListLen(id);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (mode == .lazy) {
            if (try self.heap.peekListItem(id, i)) |item| {
                try writeXmlValue(self, writer, item, depth + 1, context, mode, drvs_seen);
            } else {
                try writeXmlIndent(writer, depth + 1);
                try writer.writeAll("<unevaluated />\n");
            }
        } else {
            try writeXmlValue(self, writer, try self.heap.getListItem(id, i), depth + 1, context, mode, drvs_seen);
        }
    }
    try writeXmlIndent(writer, depth);
    try writer.writeAll("</list>\n");
}

fn writeXmlAttrs(
    self: *VM,
    writer: *std.Io.Writer,
    id: ObjectId,
    depth: usize,
    context: ?*std.ArrayListUnmanaged(heap_mod.AttrEntry),
    mode: XmlMode,
    drvs_seen: *DrvsSeen,
) !void {
    // GC: `sorted` holds attr-entry values reachable only via the attrs object;
    // keep it live across the per-entry force-walk below, plus the accumulated
    // `context` values (heap objects not on the VM stack).
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, Value.attrs(id));
    if (context) |entries| for (entries.items) |held| vm_force.rootKeep(self, held.value);

    const sorted = try sortedAttrEntries(self, Value.attrs(id));
    defer self.allocator.free(sorted);

    if (try xmlDerivationHeader(self, id, mode)) |drv| {
        try writer.writeAll("<derivation");
        if (drv.drv_path) |p| {
            try writer.writeAll(" drvPath=\"");
            try writeXmlEscaped(writer, self.intern.get(p));
            try writer.writeAll("\"");
        }
        if (drv.out_path) |p| {
            try writer.writeAll(" outPath=\"");
            try writer.writeAll(self.intern.get(p));
            try writer.writeAll("\"");
        }
        try writer.writeAll(">\n");
        // Expand once per document. Without a drvPath there is nothing to key
        // the identity on, so Nix collapses it too rather than risk recursing.
        const expand = if (drv.drv_path) |p| (try drvs_seen.fetchPut(self.allocator, p, {})) == null else false;
        if (expand) {
            try writeXmlAttrEntries(self, writer, sorted, depth, context, mode, drvs_seen);
        } else {
            try writeXmlIndent(writer, depth + 1);
            try writer.writeAll("<repeated />\n");
        }
        try writeXmlIndent(writer, depth);
        try writer.writeAll("</derivation>\n");
        return;
    }

    try writer.writeAll("<attrs>\n");
    try writeXmlAttrEntries(self, writer, sorted, depth, context, mode, drvs_seen);
    try writeXmlIndent(writer, depth);
    try writer.writeAll("</attrs>\n");
}

fn writeXmlAttrEntries(
    self: *VM,
    writer: *std.Io.Writer,
    sorted: []const heap_mod.AttrEntry,
    depth: usize,
    context: ?*std.ArrayListUnmanaged(heap_mod.AttrEntry),
    mode: XmlMode,
    drvs_seen: *DrvsSeen,
) !void {
    for (sorted) |entry| {
        try writeXmlIndent(writer, depth + 1);
        try writer.writeAll("<attr name=\"");
        try writeXmlEscaped(writer, self.intern.get(entry.name));
        try writer.writeAll("\">\n");
        try writeXmlValue(self, writer, entry.value, depth + 2, context, mode, drvs_seen);
        try writeXmlIndent(writer, depth + 1);
        try writer.writeAll("</attr>\n");
    }
}

const XmlDerivation = struct { drv_path: ?InternId, out_path: ?InternId };

/// A `<derivation>` header for an attrset carrying `type = "derivation"`, or
/// null for an ordinary attrset. `drvPath`/`outPath` are omitted individually
/// when absent or non-string, as in Nix -- the element is still a
/// `<derivation>`, since the `type` attr is what decides that.
fn xmlDerivationHeader(self: *VM, id: ObjectId, mode: XmlMode) !?XmlDerivation {
    const type_id = try self.intern.intern("type");
    if (!try equality.attrsHaveDerivationType(self, id, type_id)) return null;
    return .{
        .drv_path = try xmlStringAttr(self, id, "drvPath", mode),
        .out_path = try xmlStringAttr(self, id, "outPath", mode),
    };
}

/// The text of a string-valued attr, interned, or null when it is absent, not
/// a string, or (under `lazy`) not yet evaluated -- a lazy render must not
/// force a thunk just to label the element.
fn xmlStringAttr(self: *VM, id: ObjectId, name: []const u8, mode: XmlMode) !?InternId {
    const name_id = try self.intern.intern(name);
    const raw = self.heap.getAttrValue(id, name_id) catch |err| switch (err) {
        error.MissingAttribute => return null,
        else => return err,
    };
    const forced = switch (mode) {
        .strict => try vm_force.forceValue(self, raw),
        .lazy => (try xmlVisibleValue(self, raw)) orelse return null,
    };
    return switch (forced.kind()) {
        .string, .path => forced.asInternId(),
        .string_context, .heap_string => try self.intern.intern(try vm_strings.stringBytes(self, forced)),
        else => null,
    };
}

/// Render a user closure as Nix does under `--xml`: `<function>` wrapping a
/// `<varpat>` (value lambda) or `<attrspat>` (attrset-pattern lambda). The
/// opening `<function>`'s indent is already emitted by the caller. Falls back
/// to a self-closing `<function />` when the chunk carries no pattern (never
/// happens for real lambdas, but keeps non-lambda closures well-formed).
fn writeXmlFunction(self: *VM, writer: *std.Io.Writer, value: Value, depth: usize) !void {
    const closure = try @import("../closures.zig").closureRef(self, value);
    const ch = self.registry.get(closure.chunk_id) orelse {
        try writer.writeAll("<function />\n");
        return;
    };
    switch (ch.lambda_pattern) {
        .none => {
            try writer.writeAll("<function />\n");
            return;
        },
        .var_pat => |name_id| {
            try writer.writeAll("<function>\n");
            try writeXmlIndent(writer, depth + 1);
            try writer.writeAll("<varpat name=\"");
            try writeXmlEscaped(writer, self.intern.get(name_id));
            try writer.writeAll("\" />\n");
        },
        .attrs_pat => |ap| {
            try writer.writeAll("<function>\n");
            try writeXmlIndent(writer, depth + 1);
            try writer.writeAll("<attrspat");
            if (ap.ellipsis) try writer.writeAll(" ellipsis=\"1\"");
            if (ap.has_bind) {
                try writer.writeAll(" name=\"");
                try writeXmlEscaped(writer, self.intern.get(ap.bind_name));
                try writer.writeAll("\"");
            }
            try writer.writeAll(">\n");

            // Formal names, sorted lexicographically (as Nix prints them).
            const sorted = try self.allocator.dupe(heap_mod.AttrEntry, ch.function_args);
            defer self.allocator.free(sorted);
            try self.intern.sortByNameLex(self.allocator, heap_mod.AttrEntry, sorted);
            for (sorted) |entry| {
                try writeXmlIndent(writer, depth + 2);
                try writer.writeAll("<attr name=\"");
                try writeXmlEscaped(writer, self.intern.get(entry.name));
                try writer.writeAll("\" />\n");
            }
            try writeXmlIndent(writer, depth + 1);
            try writer.writeAll("</attrspat>\n");
        },
    }
    try writeXmlIndent(writer, depth);
    try writer.writeAll("</function>\n");
}

fn writeXmlIndent(writer: *std.Io.Writer, depth: usize) !void {
    for (0..depth) |_| try writer.writeAll("  ");
}

/// Exactly Nix's `XMLWriter` escape set, byte for byte — `toXML` output is a
/// string value programs diff and hash, so parity outranks XML hygiene here.
/// Notably `'` stays literal (attributes are always `"`-delimited), while a
/// newline becomes a character reference because an XML parser would otherwise
/// normalise it to a space inside an attribute. Tab and CR are left raw despite
/// suffering the same normalisation; Nix does not escape them either.
fn writeXmlEscaped(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try writer.writeAll("&amp;"),
        '<' => try writer.writeAll("&lt;"),
        '>' => try writer.writeAll("&gt;"),
        '"' => try writer.writeAll("&quot;"),
        '\n' => try writer.writeAll("&#xA;"),
        else => try writer.writeByte(c),
    };
}

pub fn builtinFromJSON(self: *VM, arg: Value) !Value {
    const text = try vm_strings.noContextString(self, arg);
    // Duplicate object keys keep the last value, matching Nix (`{"k":1,"k":2}`
    // → `{ k = 2; }`) rather than erroring.
    var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, text, .{
        .duplicate_field_behavior = .use_last,
    });
    defer parsed.deinit();
    return valueFromJson(self, parsed.value);
}

/// Lower a parsed JSON document to a Nix value. Iterative, with an explicit
/// frame stack: the parse itself is iterative, and nesting depth is bounded only
/// by input size (Nix accepts millions of levels), so recursing here would
/// overrun the fiber stack on adversarial input.
fn valueFromJson(self: *VM, root: std.json.Value) anyerror!Value {
    if (try scalarFromJson(self, root)) |v| return v;

    var stack: std.ArrayListUnmanaged(JsonFrame) = .empty;
    defer {
        for (stack.items) |*frame| frame.deinit(self.allocator);
        stack.deinit(self.allocator);
    }
    try stack.append(self.allocator, try JsonFrame.init(self, root));

    while (true) {
        const top = &stack.items[stack.items.len - 1];
        // Descend into the next unfilled child, or finish this container.
        if (try top.nextChild(self)) |child| {
            if (try scalarFromJson(self, child)) |v| {
                top.store(v);
                continue;
            }
            try stack.ensureUnusedCapacity(self.allocator, 1);
            stack.appendAssumeCapacity(try JsonFrame.init(self, child));
            continue;
        }
        var done = stack.pop().?;
        defer done.deinit(self.allocator);
        const value = try done.finish(self);
        if (stack.items.len == 0) return value;
        stack.items[stack.items.len - 1].store(value);
    }
}

/// A JSON leaf as a Nix value, or null for an array/object.
fn scalarFromJson(self: *VM, value: std.json.Value) !?Value {
    return switch (value) {
        .null => Value.null_val,
        .bool => |b| Value.boolVal(b),
        .integer => |i| try int_mod.make(self.heap, i),
        .float => |f| Value.float(f),
        .number_string => |s| try numberStringFromJson(self, s),
        .string => |s| try vm_strings.makeString(self, s),
        .array, .object => null,
    };
}

fn numberStringFromJson(self: *VM, text: []const u8) !Value {
    if (std.fmt.parseInt(i64, text, 10)) |i| return int_mod.make(self.heap, i) else |_| {}
    return Value.float(std.fmt.parseFloat(f64, text) catch return error.TypeError);
}

/// One in-progress array/object of `valueFromJson`: the children converted so
/// far, filled left to right.
const JsonFrame = union(enum) {
    list: struct {
        src: []const std.json.Value,
        items: []Value,
        filled: usize = 0,
    },
    attrs: struct {
        iter: std.json.ObjectMap.Iterator,
        entries: []heap_mod.AttrEntry,
        filled: usize = 0,
        /// Value of entry `filled`, whose name is already interned.
        pending: ?std.json.Value = null,
    },

    fn init(self: *VM, value: std.json.Value) !JsonFrame {
        return switch (value) {
            .array => |array| .{ .list = .{
                .src = array.items,
                .items = try self.allocator.alloc(Value, array.items.len),
            } },
            .object => |object| .{ .attrs = .{
                .iter = object.iterator(),
                .entries = try self.allocator.alloc(heap_mod.AttrEntry, object.count()),
            } },
            else => unreachable,
        };
    }

    fn deinit(frame: *JsonFrame, allocator: std.mem.Allocator) void {
        switch (frame.*) {
            .list => |l| allocator.free(l.items),
            .attrs => |a| allocator.free(a.entries),
        }
    }

    /// The next child still to convert, or null once every child is stored.
    fn nextChild(frame: *JsonFrame, self: *VM) !?std.json.Value {
        switch (frame.*) {
            .list => |*l| return if (l.filled < l.src.len) l.src[l.filled] else null,
            .attrs => |*a| {
                if (a.pending) |v| return v;
                const entry = a.iter.next() orelse return null;
                a.entries[a.filled].name = try self.intern.intern(entry.key_ptr.*);
                a.pending = entry.value_ptr.*;
                return a.pending;
            },
        }
    }

    /// Store the converted value of the child `nextChild` last returned.
    fn store(frame: *JsonFrame, value: Value) void {
        switch (frame.*) {
            .list => |*l| {
                l.items[l.filled] = value;
                l.filled += 1;
            },
            .attrs => |*a| {
                a.entries[a.filled].value = value;
                a.filled += 1;
                a.pending = null;
            },
        }
    }

    fn finish(frame: *JsonFrame, self: *VM) !Value {
        return switch (frame.*) {
            .list => |l| Value.list(try self.heap.addList(l.items)),
            .attrs => |a| Value.attrs(try self.heap.addAttrs(a.entries)),
        };
    }
};

pub fn builtinFromTOML(self: *VM, arg: Value) !Value {
    const text = try vm_strings.noContextString(self, arg);
    var parsed = try toml.parse(self.allocator, text);
    defer parsed.deinit();
    return valueFromToml(self, .{ .table = parsed.root });
}

fn valueFromToml(self: *VM, value: toml.Value) anyerror!Value {
    return switch (value) {
        .boolean => |b| Value.boolVal(b),
        .integer => |i| int_mod.make(self.heap, i),
        .float => |f| Value.float(f),
        .string => |s| try vm_strings.makeString(self, s),
        .array => |items| listFromToml(self, items),
        .table => |table| attrsFromToml(self, table),
    };
}

fn listFromToml(self: *VM, values: []const toml.Value) !Value {
    const items = try self.allocator.alloc(Value, values.len);
    defer self.allocator.free(items);
    for (values, items) |item, *out| out.* = try valueFromToml(self, item);
    return Value.list(try self.heap.addList(items));
}

fn attrsFromToml(self: *VM, table: *toml.Table) !Value {
    const entries = try self.allocator.alloc(heap_mod.AttrEntry, table.entries.items.len);
    defer self.allocator.free(entries);
    for (table.entries.items, entries) |entry, *out| {
        out.* = .{
            .name = try self.intern.intern(entry.key),
            .value = try valueFromToml(self, entry.value),
        };
    }
    return Value.attrs(try self.heap.addAttrs(entries));
}

pub fn builtinCompareVersions(self: *VM, left_arg: Value, right_arg: Value) !Value {
    const left_value = try vm_force.forceValue(self, left_arg);
    const right_value = try vm_force.forceValue(self, right_arg);
    if (!isPlainString(left_value) or !isPlainString(right_value)) return error.TypeError;
    try vm_strings.rejectContext(self, left_value);
    try vm_strings.rejectContext(self, right_value);
    const left = try vm_strings.stringBytes(self, left_value);
    const right = try vm_strings.stringBytes(self, right_value);
    return Value.int(version.compareVersions(left, right));
}

pub fn builtinSplitVersion(self: *VM, arg: Value) !Value {
    const text = try vm_strings.noContextString(self, arg);
    const parts = try version.splitVersion(self.allocator, text);
    defer self.allocator.free(parts);

    const values = try self.allocator.alloc(Value, parts.len);
    defer self.allocator.free(values);
    for (parts, values) |part, *value| {
        value.* = Value.string(try self.intern.intern(part));
    }
    return Value.list(try self.heap.addList(values));
}

/// Resolve the compiled pattern for a regex builtin: through the
/// evaluator's shared `PatternCache` when wired (`owned` stays null),
/// else compiled locally into `owned` (standalone test VMs), which the
/// caller deinits via `defer`. A pattern that does not compile fails with
/// Nix's message.
fn resolvePattern(self: *VM, pattern_id: InternId, owned: *?regex.Pattern) !*const regex.Pattern {
    const source = self.intern.get(pattern_id);
    const compiled = if (self.regexes) |cache|
        cache.get(pattern_id, source)
    else if (regex.Pattern.compile(self.allocator, source)) |pattern| blk: {
        owned.* = pattern;
        break :blk &owned.*.?;
    } else |err| err;
    return compiled catch |err| {
        const message = switch (err) {
            error.InvalidRegex => try std.fmt.allocPrint(self.allocator, "invalid regular expression '{s}'", .{source}),
            error.RegexTooLarge => try std.fmt.allocPrint(self.allocator, "memory limit exceeded by regular expression '{s}'", .{source}),
            else => return err,
        };
        defer self.allocator.free(message);
        try vm_trace.setErrorMessage(self, message);
        return err;
    };
}

/// The forced pattern argument of `match` or `split`. Nix compiles the
/// pattern before it forces the string, so a bad pattern is reported first.
fn forcePatternArg(self: *VM, arg: Value) !Value {
    const pattern_value = try vm_force.forceValue(self, arg);
    if (!isPlainString(pattern_value)) return vm_trace.typeErrorExpected(self, "a string", pattern_value);
    try vm_strings.rejectContext(self, pattern_value);
    return pattern_value;
}

fn forceTextArg(self: *VM, arg: Value) !Value {
    const text_value = try vm_force.forceValue(self, arg);
    if (!isPlainString(text_value)) return vm_trace.typeErrorExpected(self, "a string", text_value);
    return text_value;
}

pub fn builtinMatch(self: *VM, regex_arg: Value, text_arg: Value) !Value {
    const pattern_value = try forcePatternArg(self, regex_arg);
    // The PatternCache is keyed by intern id, so a heap-resident pattern
    // interns here (patterns are short and bounded in number).
    const pattern_id = try vm_strings.stringNameId(self, pattern_value);

    var owned: ?regex.Pattern = null;
    defer if (owned) |*p| p.deinit();
    const pattern = try resolvePattern(self, pattern_id, &owned);

    const text_value = try forceTextArg(self, text_arg);
    const text = try vm_strings.stringBytes(self, text_value);

    const matched = (try pattern.matchFull(self.allocator, text)) orelse return Value.null_val;
    defer matched.deinit(self.allocator);
    return regexCapturesValue(self, matched.captures);
}

fn isLiteralRegex(pattern: []const u8) bool {
    if (pattern.len == 0) return false;
    for (pattern) |b| {
        switch (b) {
            '.', '[', '\\', '(', ')', '*', '+', '?', '{', '}', '|', '^', '$' => return false,
            else => {},
        }
    }
    return true;
}

pub fn builtinSplit(self: *VM, regex_arg: Value, text_arg: Value) !Value {
    const pattern_value = try forcePatternArg(self, regex_arg);
    // A literal separator is always a valid pattern; anything else compiles
    // before the string is forced.
    const literal = isLiteralRegex(try vm_strings.stringBytes(self, pattern_value));
    var owned: ?regex.Pattern = null;
    defer if (owned) |*p| p.deinit();
    const compiled: ?*const regex.Pattern = if (literal)
        null
    else
        try resolvePattern(self, try vm_strings.stringNameId(self, pattern_value), &owned);

    const text_value = try forceTextArg(self, text_arg);
    const pattern_text = try vm_strings.stringBytes(self, pattern_value);
    const text = try vm_strings.stringBytes(self, text_value);

    var out: std.ArrayListUnmanaged(Value) = .empty;
    defer out.deinit(self.allocator);

    // Fast path for non-empty literal separators (no POSIX ERE metacharacters):
    // scan with SIMD `indexOfScalarPos` / `indexOfPos` and share a single empty
    // capture list instead of invoking the regex engine per match.
    if (literal) {
        var shared_empty: ?Value = null;
        var cursor: usize = 0;
        while (cursor <= text.len) {
            const found = if (pattern_text.len == 1)
                std.mem.indexOfScalarPos(u8, text, cursor, pattern_text[0])
            else
                std.mem.indexOfPos(u8, text, cursor, pattern_text);
            const pos = found orelse break;
            try out.append(self.allocator, try vm_strings.makeUniqueString(self, text[cursor..pos]));
            const empty_caps = if (self.incremental == null)
                (shared_empty orelse blk: {
                    const v = Value.list(try self.heap.addList(&.{}));
                    shared_empty = v;
                    break :blk v;
                })
            else
                Value.list(try self.heap.addList(&.{}));
            try out.append(self.allocator, empty_caps);
            cursor = pos + pattern_text.len;
        }
        // Without a match Nix returns the argument itself, so its context
        // survives; the pieces around a match never carry context.
        if (out.items.len == 0) return Value.list(try self.heap.addList(&.{text_value}));
        try out.append(self.allocator, try vm_strings.makeUniqueString(self, text[cursor..]));
        return Value.list(try self.heap.addList(out.items));
    }

    const pattern = compiled.?;

    var shared_empty: ?Value = null;
    var cursor: usize = 0;
    // `std::sregex_iterator`, which Nix walks: after an empty match it first
    // looks for a non-empty match at the same position, then searches on
    // from the next one.
    var next_match = try pattern.find(self.allocator, text, 0);
    while (next_match) |found| {
        defer found.deinit(self.allocator);

        try out.append(self.allocator, try vm_strings.makeUniqueString(self, text[cursor..found.start]));
        const caps_val = if (found.captures.len == 0 and self.incremental == null)
            (shared_empty orelse blk: {
                const v = Value.list(try self.heap.addList(&.{}));
                shared_empty = v;
                break :blk v;
            })
        else
            try regexCapturesValue(self, found.captures);
        try out.append(self.allocator, caps_val);

        // A zero-length match does not advance `cursor`: the character
        // stepped over belongs to the following separator's prefix, keeping
        // the 2n+1 string/list alternation consumers index by parity.
        cursor = found.end;
        next_match = null;
        if (found.start == found.end) {
            if (cursor == text.len) break;
            next_match = try pattern.findNonEmptyAt(self.allocator, text, cursor);
            if (next_match == null) next_match = try pattern.find(self.allocator, text, cursor + 1);
        } else {
            next_match = try pattern.find(self.allocator, text, cursor);
        }
    }

    if (out.items.len == 0) return Value.list(try self.heap.addList(&.{text_value}));
    try out.append(self.allocator, try vm_strings.makeUniqueString(self, text[cursor..]));
    return Value.list(try self.heap.addList(out.items));
}

fn regexCapturesValue(self: *VM, captures: []const ?[]const u8) !Value {
    const values = try self.allocator.alloc(Value, captures.len);
    defer self.allocator.free(values);

    for (captures, values) |capture, *value| {
        value.* = if (capture) |text|
            try vm_strings.makeString(self, text)
        else
            Value.null_val;
    }
    return Value.list(try self.heap.addList(values));
}

pub fn builtinParseDrvName(self: *VM, arg: Value) !Value {
    const parsed = version.parseDrvName(try vm_strings.noContextString(self, arg));
    const entries = [_]heap_mod.AttrEntry{
        .{
            .name = try self.intern.intern("name"),
            .value = Value.string(try self.intern.intern(parsed.name)),
        },
        .{
            .name = try self.intern.intern("version"),
            .value = Value.string(try self.intern.intern(parsed.version)),
        },
    };
    return Value.attrs(try self.heap.addAttrs(&entries));
}
