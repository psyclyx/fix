//! Canonical outgoing-edge walk for runtime heap objects.
//!
//! Object layout changes must be reflected exactly once, here. Consumers
//! provide policy through a sink: the collector queues physical ranges, GC
//! validators check the referenced values, and inspection records direct
//! object/chunk references without forcing or recursively walking children.

const std = @import("std");
const heap_mod = @import("../heap.zig");
const future_mod = @import("../future.zig");
const thunk_mod = @import("../thunk.zig");
const Value = @import("../value.zig").Value;

const ObjectHeap = heap_mod.ObjectHeap;
const ObjectId = heap_mod.ObjectId;
const FutureState = future_mod.FutureState;

/// Visit the slot accounting, owned side-store ranges, and direct graph edges
/// of one object. `Sink.Error` may be `error{}` for infallible hot paths.
pub fn walkObject(
    comptime Sink: type,
    sink: *Sink,
    heap: *const ObjectHeap,
    id: ObjectId,
) Sink.Error!void {
    try sink.objectSlot();
    const object = heap.objects.get(id);
    switch (object.tag()) {
        .list => try sink.valueRange(heap, object.list.range),
        .mapped_list => {
            const ml = &object.mapped_list;
            try sink.object(heap, ml.base);
            try sink.value(heap, ml.func);
            const flattened = ml.loadFlattened(.acquire);
            if (heap_mod.isPublishedFlat(flattened)) {
                try sink.object(heap, flattened);
            } else switch (ml.loadSlotsState(.acquire)) {
                .empty => {},
                .persisted => |range| if (range.len > 0) try sink.attrRange(heap, range),
                .live => |slots| {
                    if (slots.persisted.len > 0) try sink.attrRange(heap, slots.persisted);
                    var it = slots.entries.valueIterator();
                    while (it.next()) |val| try sink.value(heap, val.*);
                },
            }
        },
        .gen_list => {
            const gl = &object.gen_list;
            try sink.value(heap, gl.func);
            const flattened = gl.loadFlattened(.acquire);
            if (heap_mod.isPublishedFlat(flattened)) {
                try sink.object(heap, flattened);
            } else switch (gl.loadSlotsState(.acquire)) {
                .empty => {},
                .persisted => |range| if (range.len > 0) try sink.attrRange(heap, range),
                .live => |slots| {
                    if (slots.persisted.len > 0) try sink.attrRange(heap, slots.persisted);
                    var it = slots.entries.valueIterator();
                    while (it.next()) |val| try sink.value(heap, val.*);
                },
            }
        },
        .attrs => {
            try sink.attrRange(heap, object.attrs.attrRange());
            try sink.attrPositions(object.attrs.attrPositions());
        },
        .shaped_attrs => {
            try sink.valueRange(heap, object.shaped_attrs.valueRange());
            try sink.attrPositions(object.shaped_attrs.attrPositions());
        },
        .merge_attrs => {
            const merge = &object.merge_attrs;
            try sink.object(heap, merge.base);
            try sink.object(heap, merge.overlay);
            const flattened = merge.loadFlattened(.acquire);
            if (flattened != heap_mod.no_flattened_attrs)
                try sink.object(heap, flattened);
        },
        .mapped_attrs => {
            const mapped = &object.mapped_attrs;
            try sink.object(heap, mapped.base);
            try sink.value(heap, mapped.func);
            try sink.chunk(mapped.apply_chunk_id);
            const flattened = mapped.loadFlattened(.acquire);
            if (flattened != heap_mod.no_flattened_attrs) {
                try sink.object(heap, flattened);
            } else switch (mapped.loadSlotsState(.acquire)) {
                .empty => {},
                .persisted => |range| if (range.len > 0) try sink.attrRange(heap, range),
                .live => |slots| {
                    if (slots.persisted.len > 0) try sink.attrRange(heap, slots.persisted);
                    var it = slots.entries.valueIterator();
                    while (it.next()) |val| try sink.value(heap, val.*);
                },
            }
        },
        .closure => {
            try sink.chunk(object.closure.chunk_id);
            try sink.valueRange(heap, object.closure.upvalues);
        },
        .builtin_closure => try sink.valueRange(heap, object.builtin_closure.args),
        .partial_app => {
            try sink.value(heap, object.partial_app.func);
            try sink.valueRange(heap, object.partial_app.args);
        },
        .context_string => try sink.attrRange(heap, object.context_string.context),
        .thunk => try walkThunk(Sink, sink, heap, id, &object.thunk),
        // Live-byte accounting for string text, for sinks that tally it.
        .heap_string => if (comptime @hasDecl(Sink, "stringBytes")) sink.stringBytes(object.heap_string.bytes.len),
        .boxed_int, .heap_string_inline => {},
    }
}

fn walkThunk(
    comptime Sink: type,
    sink: *Sink,
    heap: *const ObjectHeap,
    id: ObjectId,
    thunk: *const thunk_mod.Thunk,
) Sink.Error!void {
    const raw_state = thunk.future.loadRaw(.acquire);
    if (future_mod.isPoisonedRaw(raw_state)) {
        if (comptime heap_mod.gc_debug)
            @panic("gc: tracing a swept thunk -- a live object still references it (stale edge / missed root)");
        return;
    }

    switch (@as(FutureState, @fromBackingInt(@intCast(future_mod.stateFieldRaw(raw_state))))) {
        .resolved => {
            try sink.value(heap, thunk.payload.result);
            try walkRetainedTarget(Sink, sink, heap, id, thunk);
        },
        // `.errored` reuses the result bits as a heap-owned FailureRef (or an
        // inline degraded error code); `.blackhole` is terminal. Neither is a
        // Value payload.
        .errored => try walkRetainedTarget(Sink, sink, heap, id, thunk),
        .blackhole => {},
        .unresolved => try walkTarget(Sink, sink, heap, thunk.targetKind(), &thunk.payload.target),
        .evaluating => {
            try walkTarget(Sink, sink, heap, thunk.targetKind(), &thunk.payload.target);
            // A binding cell an incremental re-execution took back
            // (`ObjectHeap.reclaimCell`) still retains its old binding.
            try walkRetainedTarget(Sink, sink, heap, id, thunk);
        },
    }
}

/// Incremental evaluation keeps a resolved thunk's target so a revision can
/// re-arm it (runtime/incremental.zig); its captures stay live and owned.
inline fn walkRetainedTarget(
    comptime Sink: type,
    sink: *Sink,
    heap: *const ObjectHeap,
    id: ObjectId,
    thunk: *const thunk_mod.Thunk,
) Sink.Error!void {
    const inc = heap.incremental orelse return;
    const saved = &inc.saved[id];
    if (saved.valid) saved.checkKind(thunk.targetKind());
    if (saved.valid) try walkTarget(Sink, sink, heap, thunk.targetKind(), &saved.target);
    try walkDependencies(Sink, sink, heap, inc.edgesOf(id));
}

/// A computation's recorded dependencies stay live while it does (the
/// dependency graph is the memo table: a revision verifies through it, and
/// re-executions get its nodes back by name).
pub inline fn walkDependencies(
    comptime Sink: type,
    sink: *Sink,
    heap: *const ObjectHeap,
    deps: []const u64,
) Sink.Error!void {
    const inc = heap.incremental orelse return;
    const incremental = @import("../incremental.zig");
    for (deps) |edge| switch (incremental.decodeEdge(edge)) {
        .thunk => |dep| {
            if (dep.id >= heap.objects.count()) continue;
            if (inc.gens[dep.id] & ((1 << 30) - 1) != dep.gen) continue;
            if (heap.objects.get(dep.id).tag() != .thunk) continue;
            try sink.value(heap, Value.thunk(dep.id));
        },
        else => {},
    };
}

fn walkTarget(
    comptime Sink: type,
    sink: *Sink,
    heap: *const ObjectHeap,
    kind: thunk_mod.TargetKind,
    target: *const thunk_mod.ThunkTarget,
) Sink.Error!void {
    switch (kind) {
        .closure => try sink.value(heap, target.closure),
        .pass_through => try sink.value(heap, target.pass_through),
        .attr_access => try sink.value(heap, target.attr_access.base),
        .apply1 => {
            try sink.value(heap, target.apply1.func);
            try sink.value(heap, target.apply1.arg);
        },
        .apply2 => {
            try sink.value(heap, target.apply2.func);
            try sink.value(heap, target.apply2.arg1);
            try sink.value(heap, target.apply2.arg2);
        },
        .bytecode => {
            const bytecode = &target.bytecode;
            try sink.chunk(bytecode.chunk_id);
            try sink.capturedValues(
                heap,
                bytecode.upvalues(&heap.values),
                bytecode.upvalue_count > thunk_mod.BytecodeThunk.inline_capacity,
            );
        },
        .deferred => {
            const deferred = &target.deferred;
            try sink.capturedValues(
                heap,
                deferred.env(&heap.values),
                deferred.env_count > thunk_mod.DeferredThunk.inline_capacity,
            );
        },
    }
}

/// Tooling projection of `walkObject`: collect direct object/chunk references
/// without forcing thunks, flattening attrs, compiling deferred bodies, or
/// recursively traversing children.
pub fn collectReferences(
    heap: *const ObjectHeap,
    snapshot: *const ObjectHeap.ObjectSnapshot,
    id: ObjectId,
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(heap_mod.HeapReference),
) !void {
    if (!snapshot.isLive(id)) return error.InvalidObjectId;
    var sink = ReferenceSink{ .allocator = allocator, .out = out };
    try walkObject(ReferenceSink, &sink, heap, id);
}

const ReferenceSink = struct {
    pub const Error = std.mem.Allocator.Error;

    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(heap_mod.HeapReference),

    pub inline fn objectSlot(_: *ReferenceSink) Error!void {}

    pub fn object(self: *ReferenceSink, _: *const ObjectHeap, id: ObjectId) Error!void {
        try self.out.append(self.allocator, .{ .object = id });
    }

    pub fn chunk(self: *ReferenceSink, id: heap_mod.ChunkId) Error!void {
        try self.out.append(self.allocator, .{ .chunk = id });
    }

    pub fn value(self: *ReferenceSink, heap: *const ObjectHeap, child: Value) Error!void {
        switch (heap_mod.inspection.valueRef(child).target) {
            .object => |id| try self.object(heap, id),
            .chunk => |id| try self.chunk(id),
            .none, .intern, .builtin => {},
        }
    }

    pub fn valueRange(self: *ReferenceSink, heap: *const ObjectHeap, range: heap_mod.ValueRange) Error!void {
        for (heap.values.slice(range)) |child| try self.value(heap, child);
    }

    pub fn attrRange(self: *ReferenceSink, heap: *const ObjectHeap, range: heap_mod.AttrRange) Error!void {
        // SoA: the T plane holds the values; names carry no references.
        for (heap.attrs.slice(range)) |entry_value| try self.value(heap, entry_value);
    }

    pub inline fn attrPositions(_: *ReferenceSink, _: heap_mod.AttrPositions) Error!void {}

    pub fn capturedValues(self: *ReferenceSink, heap: *const ObjectHeap, values: []const Value, _: bool) Error!void {
        for (values) |child| try self.value(heap, child);
    }
};
