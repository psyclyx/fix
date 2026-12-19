//! Change propagation and verification with early cutoff
//! (docs/incremental.md).
//!
//! A revision flags every settled thunk (and import entry) whose footprint
//! intersects the changed inputs as *suspect*: it may be stale. Nothing reads
//! a suspect before it is settled:
//!
//!   - kept: nothing it read changed. It keeps its value.
//!   - recomputed: something it read changed. It is re-armed and recomputed.
//!     If the new value is intensionally equal to the old one, the old value
//!     graph is kept (Adapton's early cutoff, Salsa's backdating) and its
//!     readers are unaffected; otherwise its readers must recompute.
//!
//! Settling is pushed, not pulled (`propagate`, on the revision's first
//! demand): from the readers of the changed inputs, over the reverse
//! dependency graph, in topological level order, only what read a changed
//! value is recomputed, and updated-in-place thunks join as re-executions
//! update them. When nothing is queued any more, every remaining suspect
//! read nothing that changed and is kept without being looked at. A suspect
//! a recompute reads before propagation reaches it is kept at once if its
//! level shows it cannot depend on anything still changing; otherwise it is
//! verified by walking its recorded edges (an explicit depth-first stack,
//! the pull path), which also settles what demand reaches outside a pass.
//!
//! The pass runs on one fiber (no fan-out until it is done); speculative
//! fibers back off suspects.
//!
//! Intensional equality (`same`) never forces anything: scalars and strings
//! by value; lists and attrsets element-wise; closures by code (deduplicated
//! chunk ids) and captured environment; a thunk that read an input by its
//! computation (code and captures); a pure settled thunk by its outcome. It
//! is bounded; exhausting the bound answers "different", which only costs
//! precision.

const std = @import("std");
const runtime = @import("runtime");
const Engine = @import("../evaluator.zig").Engine;
const VM = @import("../vm.zig").VM;
const imports_mod = @import("imports.zig");
const vm_force = @import("../vm.zig").force;

const heap_mod = runtime.heap;
const ObjectHeap = heap_mod.ObjectHeap;
const Value = runtime.value.Value;
const types = runtime.types;
const thunk_mod = runtime.thunk;
const future_mod = runtime.future;
const inc_rt = runtime.incremental;
const Tables = inc_rt.Tables;

pub const Stats = struct {
    suspects: u64 = 0,
    green: u64 = 0,
    recomputed: u64 = 0,
    cut_off: u64 = 0,
    /// Key-projected attrset edges whose projected attribute stayed equal when
    /// the enclosing attrset changed on another key (skipped invalidation).
    attr_cut_off: u64 = 0,
    /// Equality checks run, value pairs they visited, and checks that ran
    /// out of budget (answered "differs").
    compared: u64 = 0,
    pairs: u64 = 0,
    exhausted: u64 = 0,
    /// Suspects the evaluation never demanded (re-armed by `finish`).
    unvisited: u64 = 0,
    /// Objects a re-execution got back from the previous revision by
    /// content signature.
    reused: u64 = 0,
    /// Thunks a re-execution updated in place (same name, new content).
    updated: u64 = 0,
    /// Nodes verified by walking their edges (pull), rather than settled by
    /// propagation.
    pulled: u64 = 0,
};

pub const Pass = struct {
    engine: *Engine,
    /// Thunk slots whose value changed in this revision.
    changed: std.DynamicBitSetUnmanaged = .{},
    /// Thunk slots whose value changed more than once in this pass (e.g.
    /// fixpoint iterations): pull verification treats them conservatively as
    /// whole-value changed rather than consulting `unchanged_proj`.
    multi_changed: std.DynamicBitSetUnmanaged = .{},
    /// `(thunk_id << 32) | name_id` pairs proven unchanged on `thunk_id`'s
    /// first attrset-to-attrset change in this pass (used by pull `scan`).
    unchanged_proj: std.AutoHashMapUnmanaged(u64, void) = .empty,
    stats: Stats = .{},
    /// `same`'s worklist (parallel slices still to compare), reused.
    work: std.ArrayListUnmanaged(Work) = .empty,
    /// Pairs (by Value bits) assumed equal by the comparison in progress.
    assumed: std.AutoHashMapUnmanaged([2]u64, void) = .empty,
    /// Pairs proven equal earlier in this pass, valid until the next
    /// collection (which may free a compared graph and reuse its ids).
    proven: std.AutoHashMapUnmanaged([2]u64, void) = .empty,
    proven_epoch: u64 = 0,
    proven_updates: u64 = 0,

    /// The verification stack (see `run`) and its nodes' copied edges.
    frames: std.ArrayListUnmanaged(Frame) = .empty,
    edge_buf: std.ArrayListUnmanaged(inc_rt.Edge) = .empty,

    /// The scheduler's fan-out mode before the revision turned it off.
    was_no_fanout: bool = false,
    settled_count: u64 = 0,
    fanout_restored: bool = false,
    /// Nodes with an open pull-verification frame on `frames` (cleared on
    /// pop). Separate from propagation so re-queued updated-in-place thunks
    /// are never skipped after an earlier verification finished.
    pull_active: std.DynamicBitSetUnmanaged = .{},
    pull_active_entries: std.DynamicBitSetUnmanaged = .{},
    /// Nodes recomputed while their own pull-verification frame was open
    /// (`verifyThunk`). Cleared when the skipped frame pops.
    early: std.DynamicBitSetUnmanaged = .{},

    /// Change propagation (`propagate`): the nodes known to need recomputing
    /// (keyed by fixed `thunkReaderKey` / `entryReaderKey`), lowest level first.
    /// Reads `Tables.base_reverse` + `Tables.delta_readers`.
    pass_thunks: u32 = 0,
    pass_entries: u32 = 0,
    queue: Queue = .empty,
    /// Lazy min-heap of queued nodes ordered by their minimum reader level,
    /// so an updated-in-place leaf (`level=1`, readers at `>=500` or none)
    /// does not collapse `readerFrontier()` for unrelated higher-level suspects.
    floor_queue: FloorQueue = .empty,
    queued_thunks: std.DynamicBitSetUnmanaged = .{},
    queued_entries: std.DynamicBitSetUnmanaged = .{},
    propagated: bool = false,
    propagating: bool = false,
    /// Set if `raiseReaders` encountered a cycle in `reverse` and could not
    /// maintain strict level ordering; disables `cleanByLevel` for safety.
    level_order_broken: bool = false,
    updated_cursor: usize = 0,
    /// Minimum reader levels of the nodes currently being recomputed (nested),
    /// paired with their reverse-graph keys so nested propagation never pops
    /// an enclosing recompute.
    active: std.ArrayListUnmanaged(ActiveItem) = .empty,
    /// Hard termination fuse: how many times each reverse-graph key has been
    /// recomputed in this pass. Past `max_node_recomputes`, propagation aborts
    /// cleanly by re-arming remaining suspects and falling back to demand.
    recompute_counts: std.AutoHashMapUnmanaged(u32, u8) = .empty,
    /// Number of low-level queued items settled inside `drainBeforeClean`.
    nested_pops: u64 = 0,

    const max_node_recomputes: u8 = 8;

    const ActiveItem = struct { key: u32, floor: u32, edges_start: usize };

    const QItem = struct {
        level: u32,
        key: u32,
        /// A thunk key's slot generation when queued.
        gen: u32,
        fn order(_: void, a: QItem, b: QItem) std.math.Order {
            return std.math.order(a.level, b.level);
        }
    };
    const Queue = std.PriorityQueue(QItem, void, QItem.order);

    const FloorItem = struct {
        floor: u32,
        key: u32,
        pushed_level: u32,
        fn order(_: void, a: FloorItem, b: FloorItem) std.math.Order {
            return std.math.order(a.floor, b.floor);
        }
    };
    const FloorQueue = std.PriorityQueue(FloorItem, void, FloorItem.order);

    const Work = struct { a: []const Value, b: []const Value };

    pub fn deinit(self: *Pass) void {
        const allocator = self.engine.allocator;
        self.changed.deinit(allocator);
        self.multi_changed.deinit(allocator);
        self.unchanged_proj.deinit(allocator);
        self.work.deinit(allocator);
        self.assumed.deinit(allocator);
        self.proven.deinit(allocator);
        self.frames.deinit(allocator);
        self.edge_buf.deinit(allocator);
        self.pull_active.deinit(allocator);
        self.pull_active_entries.deinit(allocator);
        self.early.deinit(allocator);
        self.queue.deinit(allocator);
        self.floor_queue.deinit(allocator);
        self.queued_thunks.deinit(allocator);
        self.queued_entries.deinit(allocator);
        self.active.deinit(allocator);
        self.recompute_counts.deinit(allocator);
    }

    // --- change propagation --------------------------------------------
    //
    // Adapton's push phase over the reverse dependency graph, in level order
    // (a node's level exceeds everything it read; `Tables.levels`): from
    // the readers of the changed inputs, each node known to have a changed
    // dependency is recomputed; only a recompute whose value really differs
    // (`same`) queues its readers. Updated-in-place thunks are queued as they
    // happen. When the queue drains, every other suspect read nothing that
    // changed, and is kept without being looked at.
    //
    // `Tables.suspect_mask` stays non-zero as a safety net while this runs:
    // a recompute that reads a suspect not yet reached verifies it through
    // the ordinary (pull) path first.

    fn isQueued(self: *const Pass, key: u32) bool {
        return if (inc_rt.isEntryKey(key))
            isIn(&self.queued_entries, inc_rt.entryIndex(key))
        else
            isIn(&self.queued_thunks, key);
    }

    fn markQueued(self: *Pass, key: u32) !void {
        if (inc_rt.isEntryKey(key)) {
            try markIn(self.engine.allocator, &self.queued_entries, inc_rt.entryIndex(key));
        } else {
            try markIn(self.engine.allocator, &self.queued_thunks, key);
        }
    }

    fn unsetQueued(self: *Pass, key: u32) void {
        if (inc_rt.isEntryKey(key)) {
            const idx = inc_rt.entryIndex(key);
            if (idx < self.queued_entries.bit_length) self.queued_entries.unset(idx);
        } else if (key < self.queued_thunks.bit_length) {
            self.queued_thunks.unset(key);
        }
    }

    fn clearAllQueued(self: *Pass) void {
        self.queued_thunks.setRangeValue(.{ .start = 0, .end = self.queued_thunks.bit_length }, false);
        self.queued_entries.setRangeValue(.{ .start = 0, .end = self.queued_entries.bit_length }, false);
    }

    /// Refresh the reverse graph (incrementally when valid), queue the readers
    /// of the changed inputs, and return the number of direct suspect thunks
    /// (readers of changed inputs or suspect imports) for reporting.
    pub fn openPropagation(self: *Pass) !u64 {
        const engine = self.engine;
        const allocator = engine.allocator;
        const inc = engine.heap.incremental.?;
        const imports = &engine.sources.imports;
        const inputs = engine.incremental_inputs.?;
        const thunks_count = engine.heap.objectCount();
        const entries_count = imports.by_index.items.len;
        const inputs_count: u32 = @intCast(inputs.count());
        const entry_edges = try allocator.alloc([]const inc_rt.Edge, entries_count);
        defer allocator.free(entry_edges);
        const entry_dirty = try allocator.alloc(bool, entries_count);
        defer allocator.free(entry_dirty);
        for (imports.by_index.items, entry_edges, entry_dirty) |entry, *edges, *dirty| {
            edges.* = entry.edges;
            dirty.* = entry.edges_dirty;
        }
        const gc_epoch = engine.heap.collection.report.collections.load(.monotonic);
        try inc.prepareReverse(allocator, thunks_count, entry_edges, entry_dirty, inputs_count, gc_epoch);
        for (imports.by_index.items, entry_dirty) |entry, dirty| entry.edges_dirty = dirty;
        self.pass_thunks = thunks_count;
        self.pass_entries = @intCast(entries_count);

        var direct_thunks: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer direct_thunks.deinit(allocator);
        var i: u32 = 0;
        while (i < inputs_count) : (i += 1) {
            if (!inputs.changedNow(i)) continue;
            for (inc.base_reverse.readersOfInput(i)) |reader| {
                if (inc.isBaseReaderStale(reader)) continue;
                if (!inc_rt.isEntryKey(reader)) try direct_thunks.put(allocator, reader, {});
            }
            for (inc.deltaReadersOfInput(i)) |reader| {
                if (!inc_rt.isEntryKey(reader.id)) try direct_thunks.put(allocator, reader.id, {});
            }
            try self.enqueueReadersOfInput(i);
        }
        for (imports.by_index.items) |entry| {
            if (!entry.suspect) continue;
            const entry_key = inc_rt.entryReaderKey(entry.index);
            for (inc.base_reverse.readersOfEntry(entry.index)) |reader| {
                if (inc.isBaseReaderStale(reader)) continue;
                if (!inc_rt.isEntryKey(reader)) try direct_thunks.put(allocator, reader, {});
            }
            for (inc.deltaReadersOfKey(entry_key)) |reader| {
                if (!inc_rt.isEntryKey(reader.id)) try direct_thunks.put(allocator, reader.id, {});
            }
        }
        return direct_thunks.count();
    }

    fn levelOfKey(self: *const Pass, key: u32) u32 {
        const inc = self.engine.heap.incremental.?;
        if (inc_rt.isEntryKey(key)) return inc.entryLevel(inc_rt.entryIndex(key));
        return inc.levels[key];
    }

    fn setLevelOfKey(self: *Pass, key: u32, level: u32) void {
        const inc = self.engine.heap.incremental.?;
        if (inc_rt.isEntryKey(key)) {
            inc.setEntryLevel(self.engine.allocator, inc_rt.entryIndex(key), level) catch {};
        } else if (inc.levels[key] != level) {
            inc.levels[key] = level;
        }
    }

    /// Lower bound on the level of any suspect that could transitively read
    /// `key`. If `key` has no recorded readers in the reverse graph, no other
    /// suspect can depend on it (`maxInt(u32)`).
    fn minReaderLevel(self: *const Pass, key: u32) u32 {
        const inc = self.engine.heap.incremental.?;
        if (!inc.base_reverse_valid) return std.math.maxInt(u32);
        const base = inc.base_reverse.readersOfKey(key);
        const delta = inc.deltaReadersOfKey(key);
        const total = base.len + delta.len;
        if (total == 0) return std.math.maxInt(u32);
        if (total > 64) return self.levelOfKey(key) +| 1;
        var low: u32 = std.math.maxInt(u32);
        for (base) |reader| {
            if (inc.isBaseReaderStale(reader)) continue;
            low = @min(low, self.levelOfKey(reader));
        }
        for (delta) |reader| low = @min(low, self.levelOfKey(reader.id));
        return low;
    }

    fn activeFloor(self: *const Pass) u32 {
        var low: u32 = std.math.maxInt(u32);
        for (self.active.items) |a| low = @min(low, a.floor);
        return low;
    }

    fn isKeyActive(self: *const Pass, key: u32) bool {
        for (self.active.items) |a| if (a.key == key) return true;
        return if (inc_rt.isEntryKey(key))
            isIn(&self.pull_active_entries, inc_rt.entryIndex(key))
        else
            isIn(&self.pull_active, key);
    }

    fn queueFloor(self: *Pass) u32 {
        while (self.floor_queue.peek()) |top| {
            if (!self.isQueued(top.key)) {
                _ = self.floor_queue.pop();
                continue;
            }
            const cur_lvl = self.levelOfKey(top.key);
            if (cur_lvl != top.pushed_level) {
                _ = self.floor_queue.pop();
                const new_floor = self.minReaderLevel(top.key);
                if (new_floor < std.math.maxInt(u32)) {
                    self.floor_queue.push(self.engine.allocator, .{
                        .floor = new_floor,
                        .key = top.key,
                        .pushed_level = cur_lvl,
                    }) catch return top.floor;
                }
                continue;
            }
            return top.floor;
        }
        return std.math.maxInt(u32);
    }

    /// Lower bound on the level of any suspect that could depend on anything
    /// currently queued or being recomputed. A non-queued, non-updated suspect
    /// strictly below this level depends on none of them.
    fn readerFrontier(self: *Pass) u32 {
        return @min(self.queueFloor(), self.activeFloor());
    }

    /// Advance propagation over queued nodes strictly below `limit_lvl` when
    /// no active recompute can reach `limit_lvl` (`limit_lvl < activeFloor()`).
    /// This clears low-level updated-in-place thunks (e.g. level 1) out of the
    /// queue so `cleanByLevel` can keep unrelated higher-level suspects in O(1)
    /// instead of pulling hundreds of thousands of transitive dependencies.
    fn drainBeforeClean(self: *Pass, vm: *VM, limit_lvl: u32) anyerror!void {
        if (!self.propagating or self.level_order_broken) return;
        if (limit_lvl == std.math.maxInt(u32)) return;
        if (self.active.items.len >= 32) return;
        while (!self.level_order_broken and self.propagating) {
            try self.drainUpdated();
            if (limit_lvl >= self.activeFloor()) break;
            if (limit_lvl < self.queueFloor()) break;
            const top = blk: {
                while (self.queue.peek()) |peek| {
                    if (!self.isQueued(peek.key)) {
                        _ = self.queue.pop();
                        continue;
                    }
                    break :blk peek;
                }
                break :blk null;
            } orelse break;
            if (top.level >= limit_lvl) break;
            if (self.isKeyActive(top.key)) break;
            const item = self.queue.pop().?;
            const cur_lvl = self.levelOfKey(item.key);
            if (cur_lvl > item.level) {
                try self.queue.push(self.engine.allocator, .{ .level = cur_lvl, .key = item.key, .gen = item.gen });
                continue;
            }
            self.unsetQueued(item.key);
            self.nested_pops += 1;
            if (!try self.processQueueItem(vm, item)) return;
        }
    }

    /// During propagation, a suspect thunk propagation has not queued and
    /// whose level is strictly below `readerFrontier()` read nothing that
    /// changes: keep it without walking its edges.
    fn cleanByLevel(self: *Pass, id: types.ObjectId) bool {
        if (!self.propagating or self.level_order_broken) return false;
        self.drainUpdated() catch return false;
        if (id >= self.pass_thunks or self.isQueued(id)) return false;
        const inc = self.engine.heap.incremental.?;
        if (inc.isUpdated(id)) return false;
        const lvl = inc.levels[id];
        return lvl < std.math.maxInt(u32) and lvl < self.readerFrontier();
    }

    fn cleanEntryByLevel(self: *Pass, entry: *imports_mod.ImportEntry) bool {
        if (!self.propagating or self.level_order_broken) return false;
        self.drainUpdated() catch return false;
        const key = inc_rt.entryReaderKey(entry.index);
        if (entry.index >= self.pass_entries or self.isQueued(key)) return false;
        const lvl = self.levelOfKey(key);
        return lvl < std.math.maxInt(u32) and lvl < self.readerFrontier();
    }

    /// Recomputing `key` gave it level `level`: its readers must stay above
    /// it (the order propagation relies on), transitively.
    fn raiseReaders(self: *Pass, key: u32, level: u32) !void {
        const inc = self.engine.heap.incremental.?;
        if (!inc.base_reverse_valid or level == std.math.maxInt(u32)) return;
        const allocator = self.engine.allocator;
        // True ancestor tracking: `on_stack` holds ONLY nodes currently being
        // expanded (not unvisited siblings waiting on `stack`), so diamond DAGs
        // (`A -> B`, `A -> C`, `C -> B`) raise `B` cleanly without triggering a
        // false cycle. `pushed_level` skips subsumed lower-level copies in O(1).
        const Entry = struct { key: u32, pushed_level: u32 = 0, exiting: bool = false };
        var stack: std.ArrayListUnmanaged(Entry) = .empty;
        defer stack.deinit(allocator);
        var on_stack: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer on_stack.deinit(allocator);
        try stack.append(allocator, .{ .key = key, .pushed_level = level });
        var steps: u32 = 0;
        while (stack.pop()) |top| {
            if (top.exiting) {
                _ = on_stack.remove(top.key);
                continue;
            }
            const top_lvl = self.levelOfKey(top.key);
            if (top_lvl == std.math.maxInt(u32) or top_lvl > top.pushed_level) continue;
            if (on_stack.contains(top.key)) {
                self.level_order_broken = true;
                continue;
            }
            try on_stack.put(allocator, top.key, {});
            try stack.append(allocator, .{ .key = top.key, .exiting = true });
            const next_lvl = top_lvl +| 1;
            for (inc.base_reverse.readersOfKey(top.key)) |reader| {
                if (inc.isBaseReaderStale(reader)) continue;
                if (!try self.raiseOneReader(allocator, &stack, &on_stack, &steps, top_lvl, next_lvl, reader)) return;
            }
            for (inc.deltaReadersOfKey(top.key)) |reader| {
                if (!try self.raiseOneReader(allocator, &stack, &on_stack, &steps, top_lvl, next_lvl, reader.id)) return;
            }
        }
    }

    fn raiseOneReader(
        self: *Pass,
        allocator: std.mem.Allocator,
        stack: anytype,
        on_stack: *const std.AutoHashMapUnmanaged(u32, void),
        steps: *u32,
        top_level: u32,
        next_lvl: u32,
        reader: u32,
    ) !bool {
        if (self.levelOfKey(reader) > top_level) return true;
        if (on_stack.contains(reader)) {
            self.level_order_broken = true;
            return true;
        }
        steps.* += 1;
        if (steps.* > 65536) {
            self.level_order_broken = true;
            return false;
        }
        self.setLevelOfKey(reader, next_lvl);
        if (next_lvl < std.math.maxInt(u32)) {
            try stack.append(allocator, .{ .key = reader, .pushed_level = next_lvl });
        }
        return true;
    }

    /// Queue node `key` (a thunk with slot generation `gen`, or an entry).
    fn enqueue(self: *Pass, key: u32, gen: u32) !void {
        if (!inc_rt.isEntryKey(key) and self.genOf(key) != gen) return; // recycled
        if (self.isQueued(key)) return;
        try self.markQueued(key);
        const lvl = self.levelOfKey(key);
        try self.queue.push(self.engine.allocator, .{ .level = lvl, .key = key, .gen = gen });
        const floor = self.minReaderLevel(key);
        if (floor < std.math.maxInt(u32)) {
            try self.floor_queue.push(self.engine.allocator, .{ .floor = floor, .key = key, .pushed_level = lvl });
        }
    }

    fn enqueueReadersOfInput(self: *Pass, index: u32) !void {
        const inc = self.engine.heap.incremental.?;
        const base = inc.base_reverse.readersOfInput(index);
        if (inc.base_reverse.readerGensOfInput(index)) |gens| {
            for (base, gens) |reader, gen| {
                if (!inc.isBaseReaderStale(reader)) try self.enqueue(reader, gen);
            }
        } else {
            for (base) |reader| {
                if (!inc.isBaseReaderStale(reader)) try self.enqueue(reader, 0);
            }
        }
        for (inc.deltaReadersOfInput(index)) |reader| try self.enqueue(reader.id, reader.gen);
    }

    /// True when an enclosing active recompute `reader` has NOT yet observed
    /// `changed_key` during its current execution. In that case `changed_key`
    /// finished updating before `reader` read it (e.g. via nested verification
    /// or `drainBeforeClean`), so `reader` will read the new value directly
    /// and must not be re-enqueued for a redundant second recomputation.
    fn shouldSkipActiveReader(self: *const Pass, reader: u32, changed_key: u32) bool {
        const items = self.active.items;
        if (items.len == 0) return false;
        const edges = self.engine.heap.incEdges().items;
        const want_entry = inc_rt.isEntryKey(changed_key);
        const want_id = if (want_entry) inc_rt.entryIndex(changed_key) else changed_key;
        for (items, 0..) |a, idx| {
            if (a.key != reader or a.key == changed_key) continue;
            const lo = a.edges_start;
            const hi = if (idx + 1 < items.len) items[idx + 1].edges_start else edges.len;
            if (lo < hi and hi <= edges.len) {
                for (edges[lo..hi]) |edge| switch (inc_rt.decodeEdge(edge)) {
                    .thunk => |dep| if (!want_entry and dep.id == want_id) return false,
                    .import => |eidx| if (want_entry and eidx == want_id) return false,
                    .input, .attr_proj => {},
                };
            }
            return true;
        }
        return false;
    }

    fn enqueueReadersOfKey(self: *Pass, key: u32) !void {
        const inc = self.engine.heap.incremental.?;
        const base = inc.base_reverse.readersOfKey(key);
        if (inc.base_reverse.readerGensOfKey(key)) |gens| {
            for (base, gens) |reader, gen| {
                if (!inc.isBaseReaderStale(reader) and !self.shouldSkipActiveReader(reader, key)) try self.enqueue(reader, gen);
            }
        } else {
            for (base) |reader| {
                if (!inc.isBaseReaderStale(reader) and !self.shouldSkipActiveReader(reader, key)) try self.enqueue(reader, 0);
            }
        }
        for (inc.deltaReadersOfKey(key)) |reader| {
            if (!self.shouldSkipActiveReader(reader.id, key)) try self.enqueue(reader.id, reader.gen);
        }
    }

    /// A node's value changed: its readers must recompute.
    fn pushReaders(self: *Pass, key: u32) !void {
        if (!self.engine.heap.incremental.?.base_reverse_valid) return;
        try self.raiseReaders(key, self.levelOfKey(key));
        try self.enqueueReadersOfKey(key);
    }

    fn projCacheKey(id: types.ObjectId, name_id: types.InternId) u64 {
        return (@as(u64, id) << 32) | name_id;
    }

    /// Thunk `id` changed from attrset `old` to attrset `new`: enqueue all
    /// whole-value readers and only those key-projected readers whose projected
    /// attribute actually changed (added, removed, or value differs under
    /// `sameProjectedValue`). Readers cut off on unchanged keys keep their
    /// previous state, so any newly acquired footprint bits on `id` are widened
    /// onto its readers and levels stay strictly ordered.
    fn pushReadersProjected(
        self: *Pass,
        id: types.ObjectId,
        old: Value,
        new: Value,
        added_fp: inc_rt.Footprint,
        record_unchanged: bool,
    ) !void {
        const inc = self.engine.heap.incremental.?;
        if (!inc.base_reverse_valid) return;
        const base = inc.base_reverse.readersOfThunk(id);
        const base_names = inc.base_reverse.readerNamesOfThunk(id);
        const base_gens = inc.base_reverse.readerGensOfThunk(id);
        const delta = inc.deltaReadersOfKey(id);

        var has_proj = base_names != null;
        if (!has_proj) {
            for (delta) |r| if (r.proj_name != inc_rt.whole_edge_name) {
                has_proj = true;
                break;
            };
        }
        if (!has_proj) {
            try self.pushReaders(id);
            return;
        }

        try self.raiseReaders(id, inc.levels[id]);

        var key_changed: std.AutoHashMapUnmanaged(types.InternId, bool) = .empty;
        defer key_changed.deinit(self.engine.allocator);
        var any_cut_off = false;

        for (base, 0..) |reader, idx| {
            if (inc.isBaseReaderStale(reader)) continue;
            const proj = if (base_names) |names| names[idx] else inc_rt.whole_edge_name;
            const gen = if (base_gens) |gens| gens[idx] else 0;
            if (proj == inc_rt.whole_edge_name) {
                if (!self.shouldSkipActiveReader(reader, id)) try self.enqueue(reader, gen);
            } else {
                const changed = try self.isProjectedKeyChanged(&key_changed, id, old, new, proj, record_unchanged);
                if (!changed) {
                    any_cut_off = true;
                    self.stats.attr_cut_off += 1;
                } else if (!self.shouldSkipActiveReader(reader, id)) {
                    try self.enqueue(reader, gen);
                }
            }
        }
        for (delta) |reader| {
            if (reader.proj_name == inc_rt.whole_edge_name) {
                if (!self.shouldSkipActiveReader(reader.id, id)) try self.enqueue(reader.id, reader.gen);
            } else {
                const changed = try self.isProjectedKeyChanged(&key_changed, id, old, new, reader.proj_name, record_unchanged);
                if (!changed) {
                    any_cut_off = true;
                    self.stats.attr_cut_off += 1;
                } else if (!self.shouldSkipActiveReader(reader.id, id)) {
                    try self.enqueue(reader.id, reader.gen);
                }
            }
        }

        if (any_cut_off and added_fp != 0) {
            try self.widenFootprints(id, added_fp);
        }
    }

    fn isProjectedKeyChanged(
        self: *Pass,
        cache: *std.AutoHashMapUnmanaged(types.InternId, bool),
        id: types.ObjectId,
        old: Value,
        new: Value,
        name_id: types.InternId,
        record_unchanged: bool,
    ) !bool {
        const gop = try cache.getOrPut(self.engine.allocator, name_id);
        if (gop.found_existing) return gop.value_ptr.*;
        const heap = &self.engine.heap;
        const old_opt = heap.getAttrValueOpt(old.asObjectId(), name_id) catch {
            gop.value_ptr.* = true;
            return true;
        };
        const new_opt = heap.getAttrValueOpt(new.asObjectId(), name_id) catch {
            gop.value_ptr.* = true;
            return true;
        };
        const unchanged = self.sameProjectedOpt(old_opt, new_opt);
        const changed = !unchanged;
        gop.value_ptr.* = changed;
        if (unchanged and record_unchanged) {
            try self.unchanged_proj.put(self.engine.allocator, projCacheKey(id, name_id), {});
        }
        return changed;
    }

    fn sameProjectedOpt(self: *Pass, old_opt: ?Value, new_opt: ?Value) bool {
        const ov = old_opt orelse return new_opt == null;
        const nv = new_opt orelse return false;
        return self.sameProjectedValue(ov, nv);
    }

    fn sameProjectedValue(self: *Pass, ov: Value, nv: Value) bool {
        if (ov.bits == nv.bits) {
            if (ov.isThunk()) {
                const tid = ov.asObjectId();
                const inc = self.engine.heap.incremental.?;
                if (inc.footprints[tid] == 0 and (inc.isUpdated(tid) or self.isChanged(tid))) return false;
            }
            return true;
        }
        return self.sameWithMode(ov, nv, false);
    }

    fn drainUpdated(self: *Pass) !void {
        const log = &self.engine.heap.incremental.?.updated_log;
        while (self.updated_cursor < log.items.len) : (self.updated_cursor += 1) {
            const logged = log.items[self.updated_cursor];
            if (logged.id < self.pass_thunks) try self.enqueue(logged.id, logged.gen);
        }
    }

    /// Recompute one popped propagation item. Returns false when the hard
    /// termination fuse fires and aborts propagation.
    fn processQueueItem(self: *Pass, vm: *VM, item: QItem) anyerror!bool {
        const heap = &self.engine.heap;
        const imports = &self.engine.sources.imports;
        if (!inc_rt.isEntryKey(item.key)) {
            const id = item.key;
            if (id >= heap.objectCount() or self.genOf(id) != item.gen) return true; // collected
            const object = heap.rawObject(id);
            if (object.tag() != .thunk) return true;
            const state = object.thunk.future.stateField(.acquire);
            if (state != .resolved and state != .errored) return true;
            const inc = heap.incremental.?;
            if (!inc.saved[id].valid) return true;
            // A pull verification of it is in progress further down.
            if (isIn(&self.pull_active, id)) return true;
            if (!try self.notePropagateRecompute(item.key)) {
                self.abortPropagation(item.key);
                return false;
            }
            if (inc.isSuspect(id)) self.settledOne();
            try self.recomputeThunk(vm, id, self.genOf(id));
        } else {
            const entry = imports.entryAt(inc_rt.entryIndex(item.key)) orelse return true;
            const st = entry.future.stateField(.acquire);
            if (st != .resolved and st != .errored) return true;
            if (isIn(&self.pull_active_entries, entry.index)) return true;
            if (!try self.notePropagateRecompute(item.key)) {
                self.abortPropagation(item.key);
                return false;
            }
            if (entry.suspect) self.settledOne();
            entry.suspect = false;
            try self.recomputeEntry(vm, entry);
        }
        return true;
    }

    /// Run propagation to quiescence (on the first demand of the revision:
    /// the verifying fiber, before anything reads a possibly stale value),
    /// then keep every suspect it did not reach.
    pub fn propagate(self: *Pass, vm: *VM) !void {
        if (self.propagated) return;
        self.propagated = true;
        self.propagating = true;
        defer self.propagating = false;
        const inc_prof = @import("base").env.get("FIX_INC_PROFILE") != null;
        const clock_mod = @import("base").clock;
        const t0 = if (inc_prof) clock_mod.monotonicNs() else 0;
        var pops: u64 = 0;
        const heap = &self.engine.heap;
        while (true) {
            try self.drainUpdated();
            const item = self.queue.pop() orelse break;
            if (!self.isQueued(item.key)) continue;
            const cur_lvl = self.levelOfKey(item.key);
            if (cur_lvl > item.level) {
                try self.queue.push(self.engine.allocator, .{ .level = cur_lvl, .key = item.key, .gen = item.gen });
                continue;
            }
            self.unsetQueued(item.key);
            pops += 1;
            if (!try self.processQueueItem(vm, item)) return;
        }
        const t1 = if (inc_prof) clock_mod.monotonicNs() else 0;
        self.keepUnreached();
        const t2 = if (inc_prof) clock_mod.monotonicNs() else 0;
        if (inc_prof) {
            std.debug.print("inc-prof propagate: loop={d:.1}ms keepUnreached={d:.1}ms pops={d}(nested={d}) rec={d} cut={d} attr_cut={d} pulled={d} broken={} cmp={d} pairs={d} exh={d} upd={d} reused={d}\n", .{
                @as(f64, @floatFromInt(t1 - t0)) / 1e6,
                @as(f64, @floatFromInt(t2 - t1)) / 1e6,
                pops,
                self.nested_pops,
                self.stats.recomputed,
                self.stats.cut_off,
                self.stats.attr_cut_off,
                self.stats.pulled,
                self.level_order_broken,
                self.stats.compared,
                self.stats.pairs,
                self.stats.exhausted,
                heap.incremental.?.updates.load(.monotonic),
                heap.incremental.?.reused.load(.monotonic),
            });
        }
    }

    /// The queue is empty: no remaining suspect read anything that changed
    /// (each change pushed its readers, and they were recomputed). Dropping
    /// `suspect_mask` settles all remaining footprint suspects in O(1) without
    /// touching object slots.
    fn keepUnreached(self: *Pass) void {
        const inc = self.engine.heap.incremental.?;
        inc.suspect_mask.store(0, .release);
        inc.clearAllSettled();
        for (self.engine.sources.imports.by_index.items) |entry| if (entry.suspect) {
            entry.suspect = false;
            self.stats.green += 1;
            self.settledOne();
        };
        self.restoreFanout();
    }

    fn notePropagateRecompute(self: *Pass, key: u32) !bool {
        const gop = try self.recompute_counts.getOrPut(self.engine.allocator, key);
        const count: u8 = if (gop.found_existing) gop.value_ptr.* +| 1 else 1;
        gop.value_ptr.* = count;
        return count <= max_node_recomputes;
    }

    /// Hard termination fuse: if a cyclic fixpoint ever keeps re-queuing a
    /// node past `max_node_recomputes`, stop updating in place, re-arm every
    /// queued node plus its transitive readers and all remaining suspects,
    /// and let ordinary demand evaluation finish cleanly.
    fn abortPropagation(self: *Pass, trigger_key: u32) void {
        const allocator = self.engine.allocator;
        const heap = &self.engine.heap;
        const inc = heap.incremental.?;
        const imports = &self.engine.sources.imports;
        inc.in_place.store(false, .release);

        var stack: std.ArrayListUnmanaged(u32) = .empty;
        defer stack.deinit(allocator);
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(allocator);

        stack.append(allocator, trigger_key) catch {};
        while (self.queue.pop()) |q| stack.append(allocator, q.key) catch {};
        self.clearAllQueued();

        while (stack.pop()) |key| {
            const gop = seen.getOrPut(allocator, key) catch continue;
            if (gop.found_existing) continue;
            if (!inc_rt.isEntryKey(key)) {
                if (key < heap.objectCount()) {
                    const object = heap.rawObjectMut(key);
                    if (object.tag() == .thunk) {
                        const t = &object.thunk;
                        const st = t.future.stateField(.acquire);
                        if ((st == .resolved or st == .errored) and inc.saved[key].valid) {
                            inc.saved[key].checkKind(t.targetKind());
                            t.rearmQuiescent(inc.saved[key].target);
                            inc.saved[key].valid = false;
                        }
                        inc.clearEdges(allocator, key);
                        Tables.clearBit(inc.updated, key);
                    }
                }
            } else if (imports.entryAt(inc_rt.entryIndex(key))) |entry| {
                entry.suspect = false;
                imports.resetEntry(allocator, entry);
            }
            for (inc.base_reverse.readersOfKey(key)) |reader| {
                if (!inc.isBaseReaderStale(reader)) stack.append(allocator, reader) catch {};
            }
            for (inc.deltaReadersOfKey(key)) |reader| stack.append(allocator, reader.id) catch {};
        }
        self.finish();
        self.restoreFanout();
    }

    /// Node `start_key` now also reads `bits`: charge them to everything that
    /// (transitively) read it, so a later change to those inputs flags them.
    fn widenFootprints(self: *Pass, start_key: u32, bits: inc_rt.Footprint) !void {
        const inc = self.engine.heap.incremental.?;
        if (bits == 0 or !inc.base_reverse_valid) return;
        const allocator = self.engine.allocator;
        const imports = &self.engine.sources.imports;
        var stack: std.ArrayListUnmanaged(u32) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, start_key);
        while (stack.pop()) |key| {
            for (inc.base_reverse.readersOfKey(key)) |reader| {
                if (inc.isBaseReaderStale(reader)) continue;
                if (!inc_rt.isEntryKey(reader)) {
                    if (inc.footprints[reader] & bits == bits) continue;
                    inc.footprints[reader] |= bits;
                } else {
                    const entry = imports.entryAt(inc_rt.entryIndex(reader)) orelse continue;
                    if (entry.footprint & bits == bits) continue;
                    entry.footprint |= bits;
                }
                try stack.append(allocator, reader);
            }
            for (inc.deltaReadersOfKey(key)) |reader_log| {
                const reader = reader_log.id;
                if (!inc_rt.isEntryKey(reader)) {
                    if (inc.footprints[reader] & bits == bits) continue;
                    inc.footprints[reader] |= bits;
                } else {
                    const entry = imports.entryAt(inc_rt.entryIndex(reader)) orelse continue;
                    if (entry.footprint & bits == bits) continue;
                    entry.footprint |= bits;
                }
                try stack.append(allocator, reader);
            }
        }
    }

    fn keepClean(self: *Pass, id: types.ObjectId) void {
        self.engine.heap.incremental.?.markSettled(self.engine.allocator, id);
        self.stats.green += 1;
        self.settledOne();
    }

    fn settledOne(self: *Pass) void {
        self.settled_count += 1;
    }

    fn restoreFanout(self: *Pass) void {
        if (self.fanout_restored) return;
        self.fanout_restored = true;
        self.engine.heap.incremental.?.in_place.store(false, .release);
        _ = self.engine.execution.scheduler.swapNoFanout(self.was_no_fanout);
    }

    fn markIn(allocator: std.mem.Allocator, set: *std.DynamicBitSetUnmanaged, index: usize) !void {
        if (index >= set.bit_length) try set.resize(allocator, @max(index + 1, set.bit_length * 2), false);
        set.set(index);
    }

    fn isIn(set: *const std.DynamicBitSetUnmanaged, index: usize) bool {
        return index < set.bit_length and set.isSet(index);
    }

    /// End of the revision (world quiescent): if propagation never completed
    /// (e.g. evaluation aborted before forcing any suspect, or the fuse fired),
    /// re-arm every remaining unsettled suspect and reset suspect imports.
    /// When propagation completed normally (`suspect_mask == 0`), this does
    /// O(1) work and touches zero pages of object slots.
    pub fn finish(self: *Pass) void {
        const heap = &self.engine.heap;
        const inc = heap.incremental.?;
        const mask = inc.suspect_mask.swap(0, .acq_rel);
        if (mask != 0) {
            const count = heap.objectCount();
            var id: types.ObjectId = 0;
            while (id < count) : (id += 1) {
                const updated = inc.isUpdated(id);
                if (!updated and (inc.footprints[id] & mask == 0 or inc.isSettled(id))) continue;
                Tables.clearBit(inc.updated, id);
                const saved = &inc.saved[id];
                if (!saved.valid) continue;
                const object = heap.rawObjectMut(id);
                if (object.tag() != .thunk) continue;
                const state = object.thunk.future.stateField(.acquire);
                if (state != .resolved and state != .errored) continue;
                self.stats.unvisited += 1;
                object.thunk.rearmQuiescent(saved.target);
                saved.valid = false;
                inc.clearEdges(self.engine.allocator, id);
            }
            inc.clearAllSettled();
        }
        for (inc.updated_log.items) |logged| {
            const id = logged.id;
            if (id >= heap.objectCount() or self.genOf(id) != logged.gen) continue;
            if (!inc.isUpdated(id)) continue;
            Tables.clearBit(inc.updated, id);
            const saved = &inc.saved[id];
            if (!saved.valid) continue;
            const object = heap.rawObjectMut(id);
            if (object.tag() != .thunk) continue;
            const state = object.thunk.future.stateField(.acquire);
            if (state != .resolved and state != .errored) continue;
            self.stats.unvisited += 1;
            object.thunk.rearmQuiescent(saved.target);
            saved.valid = false;
            inc.clearEdges(self.engine.allocator, id);
        }
        self.stats.updated = inc.updates.load(.monotonic);
        const imports = &self.engine.sources.imports;
        for (imports.by_index.items) |entry| if (entry.suspect) {
            entry.suspect = false;
            self.stats.unvisited += 1;
            imports.resetEntry(self.engine.allocator, entry);
        };
    }

    fn markChanged(self: *Pass, id: types.ObjectId) !void {
        if (self.isChanged(id)) {
            try markIn(self.engine.allocator, &self.multi_changed, id);
            return;
        }
        if (id >= self.changed.bit_length) try self.changed.resize(self.engine.allocator, @max(id + 1, self.changed.bit_length * 2), false);
        self.changed.set(id);
    }

    fn isChanged(self: *const Pass, id: types.ObjectId) bool {
        return id < self.changed.bit_length and self.changed.isSet(id);
    }

    fn isThunkSuspect(self: *const Pass, id: types.ObjectId) bool {
        const object = self.engine.heap.rawObject(id);
        if (object.tag() != .thunk) return false;
        const state = object.thunk.future.stateField(.acquire);
        if (state != .resolved and state != .errored) return false;
        return self.engine.heap.incremental.?.isSuspect(id);
    }

    /// Settle suspect thunk `id`. True when the caller should look at it
    /// again (settled, or no longer suspect); false when its verification is
    /// already in progress further down this pass (a dependency cycle through
    /// a recompute): the caller reads it as it stands.
    pub fn verifyThunk(self: *Pass, vm: *VM, id: types.ObjectId) anyerror!bool {
        if (!self.isThunkSuspect(id)) return true;
        const inc = self.engine.heap.incremental.?;
        if (self.propagating and !self.level_order_broken and id < self.pass_thunks) {
            try self.drainUpdated();
            if (!self.isQueued(id) and !inc.isUpdated(id)) {
                try self.drainBeforeClean(vm, inc.levels[id]);
                if (!self.isThunkSuspect(id)) return true;
            }
        }
        if (self.cleanByLevel(id)) {
            self.keepClean(id);
            return true;
        }
        if (!try self.claimThunk(id)) {
            if (!isIn(&self.pull_active, id)) return false;
            // Its verification is in progress further down: the recorded
            // (previous-revision) edges form a cycle with what this
            // revision's computations read. A computation needs its value
            // now, and the old one may be stale: recompute it here; its
            // pending frame is skipped when reached.
            try markIn(self.engine.allocator, &self.early, id);
            defer self.noteSettled();
            try self.recomputeThunk(vm, id, self.genOf(id));
            return true;
        }
        try self.run(vm, .{ .thunk = .{ .id = id, .gen = self.genOf(id) } });
        return true;
    }

    /// Settle suspect import entry `entry`; as `verifyThunk`.
    pub fn verifyEntry(self: *Pass, vm: *VM, entry: *imports_mod.ImportEntry) anyerror!bool {
        if (!entry.suspect) return true;
        if (self.propagating and !self.level_order_broken and entry.index < self.pass_entries) {
            try self.drainUpdated();
            const key = inc_rt.entryReaderKey(entry.index);
            if (!self.isQueued(key)) {
                try self.drainBeforeClean(vm, self.levelOfKey(key));
                if (!entry.suspect) return true;
            }
        }
        if (self.cleanEntryByLevel(entry)) {
            entry.suspect = false;
            self.stats.green += 1;
            self.settledOne();
            return true;
        }
        if (!try self.claimEntry(entry)) return false;
        try self.run(vm, .{ .entry = entry });
        return true;
    }

    const Node = union(enum) {
        thunk: struct { id: types.ObjectId, gen: u32 },
        entry: *imports_mod.ImportEntry,
    };

    /// One node being verified: its dependency edges (a copy, in `edge_buf`
    /// at `[cursor, end)`) are checked in recording order.
    const Frame = struct { node: Node, start: u32, end: u32, cursor: u32 };

    fn genOf(self: *const Pass, id: types.ObjectId) u32 {
        return self.engine.heap.incremental.?.gens[id] & ((1 << 30) - 1);
    }

    /// Take suspect thunk `id` for pull verification. False if it is not a
    /// suspect thunk or already on the active pull stack.
    fn claimThunk(self: *Pass, id: types.ObjectId) !bool {
        if (!self.isThunkSuspect(id)) return false;
        if (isIn(&self.pull_active, id)) return false;
        try markIn(self.engine.allocator, &self.pull_active, id);
        return true;
    }

    fn claimEntry(self: *Pass, entry: *imports_mod.ImportEntry) !bool {
        if (!entry.suspect or isIn(&self.pull_active_entries, entry.index)) return false;
        try markIn(self.engine.allocator, &self.pull_active_entries, entry.index);
        return true;
    }

    fn clearPullActive(self: *Pass, node: Node) void {
        switch (node) {
            .thunk => |t| if (t.id < self.pull_active.bit_length) self.pull_active.unset(t.id),
            .entry => |e| if (e.index < self.pull_active_entries.bit_length) self.pull_active_entries.unset(e.index),
        }
    }

    fn pushFrame(self: *Pass, node: Node) !void {
        const allocator = self.engine.allocator;
        const edges = switch (node) {
            .thunk => |t| self.engine.heap.incremental.?.edgesOf(t.id),
            .entry => |e| e.edges,
        };
        self.stats.pulled += 1;
        const start: u32 = @intCast(self.edge_buf.items.len);
        try self.edge_buf.appendSlice(allocator, edges);
        try self.frames.append(allocator, .{ .node = node, .start = start, .end = @intCast(self.edge_buf.items.len), .cursor = start });
    }

    /// Iterative depth-first verification from `root`. A node's edges are
    /// checked in order and the scan stops at the first changed one, so a
    /// dependency is only verified when every earlier one is unchanged (it may
    /// not be needed any more otherwise). An unsettled suspect dependency is
    /// pushed and verified first; recomputation happens only once a node's
    /// scan is done, at this loop's depth, so verification adds no native
    /// recursion along dependency chains (they can be very deep). A recompute
    /// that forces another suspect starts a nested run above this one.
    fn run(self: *Pass, vm: *VM, root: Node) anyerror!void {
        const base = self.frames.items.len;
        const edge_base = self.edge_buf.items.len;
        // An aborted run leaves its nodes flagged; `finish` re-arms them.
        errdefer {
            for (self.frames.items[base..]) |f| self.clearPullActive(f.node);
            self.frames.shrinkRetainingCapacity(base);
            self.edge_buf.shrinkRetainingCapacity(edge_base);
        }
        try self.pushFrame(root);
        while (self.frames.items.len > base) {
            const top = self.frames.items.len - 1;
            const red = (try self.scan(vm, top)) orelse continue; // descended
            const frame = self.frames.pop().?;
            self.clearPullActive(frame.node);
            self.edge_buf.shrinkRetainingCapacity(frame.start);
            switch (frame.node) {
                // Settled early, by a computation that needed it.
                .thunk => |t| if (isIn(&self.early, t.id)) {
                    self.early.unset(t.id);
                    continue;
                },
                .entry => {},
            }
            try self.settle(vm, frame.node, red);
        }
    }

    /// Advance frame `index`'s edge scan: true at the first changed edge,
    /// false when all are unchanged, null after pushing a suspect dependency
    /// (the same edge is re-checked once it is settled).
    fn scan(self: *Pass, vm: *VM, index: usize) anyerror!?bool {
        const heap = &self.engine.heap;
        const inputs = self.engine.incremental_inputs.?;
        const imports = &self.engine.sources.imports;
        while (true) {
            const frame = &self.frames.items[index];
            // Updated in place (a new target): red without looking further.
            // Checked at every step: verifying a dependency may re-execute
            // this node's creator (a fixpoint), which updates it meanwhile.
            switch (frame.node) {
                .thunk => |t| if (heap.incremental.?.isUpdated(t.id)) return true,
                .entry => {},
            }
            if (frame.cursor == frame.end) return false;
            if (inc_rt.decodeEdge(self.edge_buf.items[frame.cursor]) == .attr_proj) {
                self.frames.items[index].cursor += 1;
                continue;
            }
            const entry = inc_rt.readEdgeAt(self.edge_buf.items[0..frame.end], frame.cursor);
            switch (inc_rt.decodeEdge(entry.edge)) {
                .input => |input| if (inputs.changedNow(input)) return true,
                .import => |import_index| {
                    const imp_entry = imports.entryAt(import_index) orelse return true;
                    if (imp_entry.suspect and self.propagating and !self.level_order_broken and imp_entry.index < self.pass_entries) {
                        try self.drainUpdated();
                        const ekey = inc_rt.entryReaderKey(imp_entry.index);
                        if (!self.isQueued(ekey)) try self.drainBeforeClean(vm, self.levelOfKey(ekey));
                    }
                    if (imp_entry.suspect and self.cleanEntryByLevel(imp_entry)) {
                        imp_entry.suspect = false;
                        self.stats.green += 1;
                        self.settledOne();
                    }
                    if (imp_entry.suspect) {
                        // In progress further down: can't vouch for it.
                        if (!try self.claimEntry(imp_entry)) return true;
                        try self.pushFrame(.{ .entry = imp_entry });
                        return null;
                    }
                    if (imp_entry.changed) return true;
                },
                .thunk => |dep| {
                    // A collected dependency (slot recycled) can't be checked.
                    if (dep.id >= heap.objectCount() or self.genOf(dep.id) != dep.gen) return true;
                    const dep_object = heap.rawObject(dep.id);
                    if (dep_object.tag() != .thunk) return true;
                    // Re-armed since (an undemanded suspect of an earlier
                    // revision, or recomputing): its old value is gone.
                    const dep_state = dep_object.thunk.future.stateField(.acquire);
                    if (dep_state != .resolved and dep_state != .errored) return true;
                    const inc = heap.incremental.?;
                    if (inc.isSuspect(dep.id) and self.propagating and !self.level_order_broken and dep.id < self.pass_thunks) {
                        try self.drainUpdated();
                        if (!self.isQueued(dep.id) and !inc.isUpdated(dep.id)) {
                            try self.drainBeforeClean(vm, inc.levels[dep.id]);
                            if (dep.id >= heap.objectCount() or self.genOf(dep.id) != dep.gen) return true;
                            const dep_obj2 = heap.rawObject(dep.id);
                            if (dep_obj2.tag() != .thunk) return true;
                            const dep_st2 = dep_obj2.thunk.future.stateField(.acquire);
                            if (dep_st2 != .resolved and dep_st2 != .errored) return true;
                        }
                    }
                    if (inc.isSuspect(dep.id) and self.cleanByLevel(dep.id)) self.keepClean(dep.id);
                    if (inc.isSuspect(dep.id)) {
                        if (!try self.claimThunk(dep.id)) return true; // in progress
                        try self.pushFrame(.{ .thunk = .{ .id = dep.id, .gen = dep.gen } });
                        return null;
                    }
                    if (self.isChanged(dep.id)) {
                        if (entry.proj_name == inc_rt.whole_edge_name or
                            isIn(&self.multi_changed, dep.id) or
                            !self.unchanged_proj.contains(projCacheKey(dep.id, entry.proj_name)))
                        {
                            return true;
                        }
                        self.stats.attr_cut_off += 1;
                    }
                },
                .attr_proj => {},
            }
            self.frames.items[index].cursor = @intCast(entry.next_index);
        }
    }

    fn settle(self: *Pass, vm: *VM, node: Node, red: bool) !void {
        defer self.noteSettled();
        if (!red) {
            self.stats.green += 1;
            switch (node) {
                .thunk => |t| if (self.genOf(t.id) == t.gen) {
                    const object = self.engine.heap.rawObject(t.id);
                    if (object.tag() == .thunk) {
                        const inc = self.engine.heap.incremental.?;
                        const add_fp = self.footprintOf(inc.edgesOf(t.id));
                        if ((inc.footprints[t.id] & add_fp) != add_fp) inc.footprints[t.id] |= add_fp;
                        inc.markSettled(self.engine.allocator, t.id);
                    }
                },
                .entry => |entry| {
                    const add_fp = self.footprintOf(entry.edges);
                    if ((entry.footprint & add_fp) != add_fp) entry.footprint |= add_fp;
                    entry.suspect = false;
                },
            }
            return;
        }
        switch (node) {
            .thunk => |t| try self.recomputeThunk(vm, t.id, t.gen),
            .entry => |entry| try self.recomputeEntry(vm, entry),
        }
    }

    /// One more suspect settled. Once propagation finishes, `keepUnreached`
    /// restores fan-out and clears `suspect_mask`.
    fn noteSettled(self: *Pass) void {
        self.settled_count += 1;
    }

    /// What a green node now transitively reads: a dependency recomputed to
    /// an equal value keeps its dependents green, but may read different
    /// inputs than before, and they must become its dependents' too (or a
    /// later change to them would not reach them).
    fn footprintOf(self: *Pass, edges: []const inc_rt.Edge) inc_rt.Footprint {
        const heap = &self.engine.heap;
        const inc = heap.incremental.?;
        var fp: inc_rt.Footprint = 0;
        for (edges) |edge| switch (inc_rt.decodeEdge(edge)) {
            .thunk => |dep| if (dep.id < heap.objectCount() and self.genOf(dep.id) == dep.gen) {
                fp |= inc.footprints[dep.id];
            },
            .import => |index| if (self.engine.sources.imports.entryAt(index)) |entry| {
                fp |= entry.footprint;
            },
            .input, .attr_proj => {},
        };
        return fp;
    }

    /// Re-arm red thunk `id` and recompute it, keeping the old value when the
    /// new one is equal.
    fn recomputeThunk(self: *Pass, vm: *VM, id: types.ObjectId, gen: u32) !void {
        const heap = &self.engine.heap;
        const inc = heap.incremental.?;
        self.unsetQueued(id);
        try self.active.append(self.engine.allocator, .{
            .key = id,
            .floor = self.minReaderLevel(id),
            .edges_start = heap.incEdges().items.len,
        });
        defer _ = self.active.pop();
        // Collected while its dependencies were verified: nothing holds it.
        if (self.genOf(id) != gen or heap.rawObject(id).tag() != .thunk) return;
        const thunk = &heap.rawObjectMut(id).thunk;
        const saved = &inc.saved[id];
        Tables.clearBit(inc.updated, id);
        if (!saved.valid) {
            // Nothing to recompute from: treat as changed (its holders were
            // charged with its footprint and re-verify themselves).
            inc.markSettled(self.engine.allocator, id);
            try self.markChanged(id);
            try self.pushReaders(id);
            return;
        }
        const was_resolved = thunk.future.stateField(.acquire) == .resolved;
        const was_demanded = thunk.isDemanded();
        const old = if (was_resolved) thunk.payload.result else Value.null_val;
        const old_fp = inc.footprints[id];
        // Re-arming drops the slot's reference to the old graph; root it
        // across the recompute (which may collect) so `same` can read it.
        const scope = vm_force.rootsBegin(vm);
        defer vm_force.rootsEnd(vm, scope);
        try vm.gc_roots.temporary.append(vm.allocator, old);
        saved.checkKind(thunk.targetKind());
        thunk.rearmQuiescent(saved.target);
        saved.valid = false;
        self.stats.recomputed += 1;
        // Isolate the enclosing computation's footprint/edges/naming from this
        // recompute (which may run nested via pull or low-level queue drain).
        const outer_acc = heap.incAcc();
        const saved_acc = outer_acc.*;
        const outer_edges = heap.incEdges();
        const saved_edges_len = outer_edges.items.len;
        const outer_naming = heap.incNaming();
        const saved_naming = outer_naming.*;
        outer_acc.* = 0;
        defer {
            outer_acc.* = saved_acc;
            outer_edges.items.len = saved_edges_len;
            outer_naming.* = saved_naming;
        }
        // Recomputing a thunk that was only speculatively pre-forced must not
        // emit traces/warnings on the demand path or promote it to demanded;
        // run it with buffered speculative effects while keeping suspect
        // verification enabled (`allow_verify`).
        const prev_spec = vm.speculation.active;
        const prev_allow = vm.speculation.allow_verify;
        const journal_start = vm.effect_journal.items.len;
        vm.speculation.active = !was_demanded;
        vm.speculation.allow_verify = !was_demanded;
        defer {
            if (!was_demanded) vm.effect_journal.shrinkRetainingCapacity(journal_start);
            vm.speculation.active = prev_spec;
            vm.speculation.allow_verify = prev_allow;
        }
        const new = vm_force.forceValue(vm, Value.thunk(id)) catch {
            vm.executionContext().clearFailure();
            try self.markChanged(id);
            try self.pushReaders(id);
            // Leave the failure to ordinary evaluation: re-arm, so whoever
            // needs this thunk recomputes it in its own context (a resource
            // error such as stack depth is no property of the thunk).
            const t = &heap.rawObjectMut(id).thunk;
            if (t.future.stateField(.acquire) == .errored and saved.valid) {
                t.rearmQuiescent(saved.target);
                saved.valid = false;
            }
            return;
        };
        if (was_resolved and self.same(old, new)) {
            // Keep the old value graph: holders may have read into it.
            heap.rawObjectMut(id).thunk.payload.result = old;
            self.stats.cut_off += 1;
            // Equal, but it may read other inputs now: so do its readers;
            // and they stay above its (possibly higher) level.
            try self.widenFootprints(id, inc.footprints[id] & ~old_fp);
            try self.raiseReaders(id, inc.levels[id]);
            return;
        }
        const was_changed_before = self.isChanged(id);
        try self.markChanged(id);
        if (was_resolved and old.isAttrs() and new.isAttrs()) {
            try self.pushReadersProjected(id, old, new, inc.footprints[id] & ~old_fp, !was_changed_before);
        } else {
            try self.pushReaders(id);
        }
    }

    /// Re-import red entry `entry`, keeping the old value when equal.
    fn recomputeEntry(self: *Pass, vm: *VM, entry: *imports_mod.ImportEntry) !void {
        const heap = &self.engine.heap;
        const imports = &self.engine.sources.imports;
        const entry_key = inc_rt.entryReaderKey(entry.index);
        self.unsetQueued(entry_key);
        try self.active.append(self.engine.allocator, .{
            .key = entry_key,
            .floor = self.minReaderLevel(entry_key),
            .edges_start = heap.incEdges().items.len,
        });
        defer _ = self.active.pop();
        const path = imports.pathOf(entry.index) orelse {
            entry.changed = true;
            try self.pushReaders(entry_key);
            return;
        };
        const was_resolved = entry.future.stateField(.acquire) == .resolved;
        const was_demanded = entry.demanded;
        const old = entry.result;
        const old_fp = entry.footprint;
        const scope = vm_force.rootsBegin(vm);
        defer vm_force.rootsEnd(vm, scope);
        try vm.gc_roots.temporary.append(vm.allocator, old);
        imports.resetEntry(self.engine.allocator, entry);
        self.stats.recomputed += 1;
        const outer_acc = heap.incAcc();
        const saved_acc = outer_acc.*;
        const outer_edges = heap.incEdges();
        const saved_edges_len = outer_edges.items.len;
        const outer_naming = heap.incNaming();
        const saved_naming = outer_naming.*;
        outer_acc.* = 0;
        defer {
            outer_acc.* = saved_acc;
            outer_edges.items.len = saved_edges_len;
            outer_naming.* = saved_naming;
        }
        const prev_spec = vm.speculation.active;
        const prev_allow = vm.speculation.allow_verify;
        const journal_start = vm.effect_journal.items.len;
        vm.speculation.active = !was_demanded;
        vm.speculation.allow_verify = !was_demanded;
        defer {
            if (!was_demanded) vm.effect_journal.shrinkRetainingCapacity(journal_start);
            vm.speculation.active = prev_spec;
            vm.speculation.allow_verify = prev_allow;
        }
        const new = self.engine.reimport(vm, path) catch {
            vm.executionContext().clearFailure();
            entry.changed = true;
            try self.pushReaders(entry_key);
            // As for thunks: ordinary evaluation re-imports and reports.
            imports.resetEntry(self.engine.allocator, entry);
            return;
        };
        if (was_resolved and self.same(old, new)) {
            entry.result = old;
            self.stats.cut_off += 1;
            try self.widenFootprints(entry_key, entry.footprint & ~old_fp);
            try self.raiseReaders(entry_key, self.levelOfKey(entry_key));
            return;
        }
        entry.changed = true;
        try self.pushReaders(entry_key);
    }

    // --- intensional equality --------------------------------------------

    /// Intensional equality of two value graphs, without forcing: a
    /// bisimulation check. Iterative (graphs nest far deeper than a fiber
    /// stack); pairs under comparison are assumed equal, so shared and cyclic
    /// (`rec`) structure is visited once. A successful comparison proves every
    /// visited pair equal, and those proofs are reused for the rest of the
    /// pass. Past `budget` pairs the answer is a conservative "differs".
    fn same(self: *Pass, a: Value, b: Value) bool {
        return self.sameWithMode(a, b, true);
    }

    fn sameWithMode(self: *Pass, a: Value, b: Value, allow_distinct_thunks: bool) bool {
        if (a.bits == b.bits) return true;
        const allocator = self.engine.allocator;
        self.stats.compared += 1;
        self.work.clearRetainingCapacity();
        if (self.assumed.count() != 0) self.assumed.clearRetainingCapacity();
        // A collection may have freed a compared graph and reused its ids.
        // So may an in-place update (it changes what a thunk computes).
        const collections = self.engine.heap.collection.report.collections.load(.monotonic);
        const updates = self.engine.heap.incremental.?.updates.load(.monotonic);
        if (collections != self.proven_epoch or updates != self.proven_updates) {
            self.proven.clearRetainingCapacity();
            self.proven_epoch = collections;
            self.proven_updates = updates;
        }
        const equal = self.sameWork(a, b, allow_distinct_thunks) catch false;
        if (equal and allow_distinct_thunks) {
            var it = self.assumed.keyIterator();
            while (it.next()) |key| self.proven.put(allocator, key.*, {}) catch break;
        }
        return equal;
    }

    fn sameWork(self: *Pass, a: Value, b: Value, allow_distinct_thunks: bool) !bool {
        const allocator = self.engine.allocator;
        try self.work.append(allocator, .{ .a = (&a)[0..1], .b = (&b)[0..1] });
        var budget: u32 = 1 << 12;
        while (self.work.items.len != 0) {
            const top = &self.work.items[self.work.items.len - 1];
            if (top.a.len == 0) {
                _ = self.work.pop();
                continue;
            }
            const x = top.a[0];
            const y = top.b[0];
            top.a = top.a[1..];
            top.b = top.b[1..];
            if (x.bits == y.bits) {
                if (!allow_distinct_thunks and x.isThunk()) {
                    const tid = x.asObjectId();
                    const inc = self.engine.heap.incremental.?;
                    if (inc.footprints[tid] == 0 and (inc.isUpdated(tid) or self.isChanged(tid))) return false;
                }
                continue;
            }
            const key: [2]u64 = .{ x.bits, y.bits };
            if (allow_distinct_thunks and self.proven.contains(key)) continue;
            const seen = try self.assumed.getOrPut(allocator, key);
            if (seen.found_existing) continue;
            if (budget == 0) {
                self.stats.exhausted += 1;
                return false;
            }
            budget -= 1;
            self.stats.pairs += 1;
            if (!try self.samePair(x, y, allow_distinct_thunks)) return false;
        }
        return true;
    }

    /// The settled value behind `v`: follows resolved *pure* thunks (no
    /// forcing). A thunk that read an input is not its value: two such
    /// thunks that happen to hold equal values now may diverge in a later
    /// revision (they read different things), so they compare by their
    /// computations instead (`sameThunks`).
    fn settled(heap: *ObjectHeap, v: Value) Value {
        var cur = v;
        var hops: u32 = 0;
        while (cur.isThunk() and hops < 64) : (hops += 1) {
            const t = &heap.rawObject(cur.asObjectId()).thunk;
            if (t.future.stateField(.acquire) != .resolved) return cur;
            if (t.hasFootprint() or t.hasEffects()) return cur;
            cur = t.payload.result;
        }
        return cur;
    }

    fn pushSlices(self: *Pass, a: []const Value, b: []const Value) !bool {
        if (a.len != b.len) return false;
        if (a.len != 0) try self.work.append(self.engine.allocator, .{ .a = a, .b = b });
        return true;
    }

    fn pushPair(self: *Pass, a: *const Value, b: *const Value) !bool {
        if (a.bits != b.bits) try self.work.append(self.engine.allocator, .{ .a = a[0..1], .b = b[0..1] });
        return true;
    }

    /// Compare one pair's top level; queue its children. False on a
    /// definite difference.
    fn samePair(self: *Pass, a_in: Value, b_in: Value, allow_distinct_thunks: bool) !bool {
        const heap = &self.engine.heap;
        const a = settled(heap, a_in);
        const b = settled(heap, b_in);
        if (a.bits == b.bits) {
            if (!allow_distinct_thunks and a.isThunk()) {
                const tid = a.asObjectId();
                const inc = heap.incremental.?;
                if (inc.footprints[tid] == 0 and (inc.isUpdated(tid) or self.isChanged(tid))) return false;
            }
            return true;
        }
        if (a.kind() != b.kind()) return false;
        if (!isObject(a) or !isObject(b)) return false;
        const oa = heap.rawObject(a.asObjectId());
        const ob = heap.rawObject(b.asObjectId());
        const ta = oa.tag();
        const tb = ob.tag();
        return switch (ta) {
            .list, .mapped_list, .gen_list => self.sameLists(a.asObjectId(), b.asObjectId()),
            .attrs, .shaped_attrs, .merge_attrs, .mapped_attrs => self.sameAttrs(a.asObjectId(), b.asObjectId()),
            .closure => tb == .closure and oa.closure.chunk_id == ob.closure.chunk_id and
                try self.pushSlices(heap.valueSlice(oa.closure.upvalues), heap.valueSlice(ob.closure.upvalues)),
            .builtin_closure => tb == .builtin_closure and oa.builtin_closure.builtin_id == ob.builtin_closure.builtin_id and
                try self.pushSlices(heap.valueSlice(oa.builtin_closure.args), heap.valueSlice(ob.builtin_closure.args)),
            .partial_app => tb == .partial_app and try self.pushPair(&oa.partial_app.func, &ob.partial_app.func) and
                try self.pushSlices(heap.valueSlice(oa.partial_app.args), heap.valueSlice(ob.partial_app.args)),
            .context_string => tb == .context_string and oa.context_string.text == ob.context_string.text and
                sameNames(heap.contextNames(oa.context_string.context), heap.contextNames(ob.context_string.context)),
            .boxed_int => tb == .boxed_int and oa.boxed_int.value == ob.boxed_int.value,
            .heap_string, .heap_string_inline => blk: {
                const sa = heap.getHeapString(a.asObjectId()) catch break :blk false;
                const sb = heap.getHeapString(b.asObjectId()) catch break :blk false;
                break :blk std.mem.eql(u8, sa, sb);
            },
            .thunk => if (tb == .thunk and allow_distinct_thunks) self.sameThunks(a.asObjectId(), &oa.thunk, b.asObjectId(), &ob.thunk) else false,
        };
    }

    /// Two thunks (unevaluated, or settled after reading an input) are equal
    /// when they run the same code on equal captures: the same computation,
    /// whatever either holds now.
    fn sameThunks(self: *Pass, ida: types.ObjectId, a: *const thunk_mod.Thunk, idb: types.ObjectId, b: *const thunk_mod.Thunk) !bool {
        if (a.targetKind() != b.targetKind()) return false;
        const ta = self.targetOf(ida, a) orelse return false;
        const tb = self.targetOf(idb, b) orelse return false;
        return switch (a.targetKind()) {
            .bytecode => ta.bytecode.chunk_id == tb.bytecode.chunk_id and
                try self.pushSlices(self.engine.heap.bytecodeUpvalues(&ta.bytecode), self.engine.heap.bytecodeUpvalues(&tb.bytecode)),
            .closure => self.pushPair(&ta.closure, &tb.closure),
            .pass_through => self.pushPair(&ta.pass_through, &tb.pass_through),
            .attr_access => ta.attr_access.name == tb.attr_access.name and
                try self.pushPair(&ta.attr_access.base, &tb.attr_access.base),
            .deferred => blk: {
                const da = &ta.deferred;
                const db = &tb.deferred;
                if (!self.sameDeferred(da.deferred_id, db.deferred_id)) break :blk false;
                break :blk try self.pushSlices(self.engine.heap.deferredEnv(da), self.engine.heap.deferredEnv(db));
            },
            .apply1 => try self.pushPair(&ta.apply1.func, &tb.apply1.func) and
                try self.pushPair(&ta.apply1.arg, &tb.apply1.arg),
            .apply2 => try self.pushPair(&ta.apply2.func, &tb.apply2.func) and
                try self.pushPair(&ta.apply2.arg1, &tb.apply2.arg1) and
                try self.pushPair(&ta.apply2.arg2, &tb.apply2.arg2),
        };
    }

    /// The computation a thunk runs (or ran): its live target while
    /// unevaluated, its retained one once settled. Null when it is gone.
    fn targetOf(self: *Pass, id: types.ObjectId, t: *const thunk_mod.Thunk) ?*const thunk_mod.ThunkTarget {
        return switch (t.future.stateField(.acquire)) {
            .unresolved => &t.payload.target,
            .resolved, .errored => blk: {
                const saved = &self.engine.heap.incremental.?.saved[id];
                break :blk if (saved.valid) &saved.target else null;
            },
            else => null,
        };
    }

    /// Deferred bodies compiled from the same source text, span, and scope.
    fn sameDeferred(self: *Pass, a: u32, b: u32) bool {
        if (a == b) return true;
        const table = &self.engine.compilation.deferred_table;
        const ea = table.get(a);
        const eb = table.get(b);
        const ca = ea.compiled.load(.acquire);
        const cb = eb.compiled.load(.acquire);
        if (ca != 0 and cb != 0) return ca == cb;
        if (ea.node.tag != .elided or eb.node.tag != .elided) return false;
        const sa = ea.node.data.atom;
        const sb = eb.node.data.atom;
        if (sa.offset != sb.offset or sa.len != sb.len) return false;
        if (!std.mem.eql(u8, ea.source[sa.offset..][0..sa.len], eb.source[sb.offset..][0..sb.len])) return false;
        if (ea.with_count != eb.with_count or ea.scope.len != eb.scope.len) return false;
        for (ea.scope, eb.scope) |x, y| if (x.name_id != y.name_id or x.kind != y.kind or x.index != y.index) return false;
        return optEql(ea.source_path, eb.source_path) and optEql(ea.base_path, eb.base_path);
    }

    fn sameLists(self: *Pass, a: types.ObjectId, b: types.ObjectId) !bool {
        const heap = &self.engine.heap;
        const oa = heap.rawObject(a);
        const ob = heap.rawObject(b);
        if (oa.tag() == .mapped_list and ob.tag() == .mapped_list) {
            const ma = &oa.mapped_list;
            const mb = &ob.mapped_list;
            if (ma.len == mb.len and
                ma.loadFlattened(.acquire) == heap_mod.no_flattened_attrs and
                mb.loadFlattened(.acquire) == heap_mod.no_flattened_attrs)
            {
                if (!try self.pushPair(&ma.func, &mb.func)) return false;
                if (ma.base == mb.base) return true;
                return self.sameLists(ma.base, mb.base);
            }
        }
        if (oa.tag() == .gen_list and ob.tag() == .gen_list) {
            const ga = &oa.gen_list;
            const gb = &ob.gen_list;
            if (ga.len == gb.len and
                ga.loadFlattened(.acquire) == heap_mod.no_flattened_attrs and
                gb.loadFlattened(.acquire) == heap_mod.no_flattened_attrs)
            {
                return self.pushPair(&ga.func, &gb.func);
            }
        }
        const sa = heap.getList(a) catch return false;
        const sb = heap.getList(b) catch return false;
        return self.pushSlices(sa, sb);
    }

    fn sameAttrs(self: *Pass, a: types.ObjectId, b: types.ObjectId) !bool {
        const heap = &self.engine.heap;
        // Functorial O(1) comparison for two unflattened lazy `mapped_attrs`
        // views: avoids materializing tens of thousands of thunks during
        // incremental verification.
        const oa = heap.rawObject(a);
        const ob = heap.rawObject(b);
        if (oa.tag() == .mapped_attrs and ob.tag() == .mapped_attrs) {
            const ma = &oa.mapped_attrs;
            const mb = &ob.mapped_attrs;
            if (ma.apply_chunk_id == mb.apply_chunk_id and
                ma.loadFlattened(.acquire) == heap_mod.no_flattened_attrs and
                mb.loadFlattened(.acquire) == heap_mod.no_flattened_attrs)
            {
                if (!try self.pushPair(&ma.func, &mb.func)) return false;
                if (ma.base == mb.base) return true;
                return self.sameAttrs(ma.base, mb.base);
            }
        }
        if (oa.tag() == .shaped_attrs and ob.tag() == .shaped_attrs) {
            if (oa.shaped_attrs.shape_id != ob.shaped_attrs.shape_id) return false;
            if (!samePositions(heap, a, b)) return false;
            return self.pushSlices(
                heap.valueSlice(oa.shaped_attrs.valueRange()),
                heap.valueSlice(ob.shaped_attrs.valueRange()),
            );
        }
        const va = heap.materializeAttrs(a) catch return false;
        const vb = heap.materializeAttrs(b) catch return false;
        if (!std.mem.eql(types.InternId, va.names, vb.names)) return false;
        if (!samePositions(heap, a, b)) return false;
        return self.pushSlices(va.values, vb.values);
    }
};

/// Value kinds whose payload is an ObjectId.
fn isObject(v: Value) bool {
    // A bare function (closure-tagged chunk reference) is no heap object;
    // two of them are equal only bit-for-bit, which `sameIn` checks first.
    if (v.isFunction()) return false;
    return switch (v.kind()) {
        .list, .attrs, .closure, .thunk, .builtin_closure, .string_context, .boxed_int, .partial_app, .heap_string => true,
        else => false,
    };
}

fn sameNames(a: []const types.InternId, b: []const types.InternId) bool {
    return std.mem.eql(types.InternId, a, b);
}

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// Attribute source positions are observable (`unsafeGetAttrPos`, error
/// traces), so attrsets that differ only in positions are different.
fn samePositions(heap: *ObjectHeap, a: types.ObjectId, b: types.ObjectId) bool {
    const pa = positionsOf(heap, a);
    const pb = positionsOf(heap, b);
    if (pa.len != pb.len) return false;
    for (pa, pb) |x, y| {
        if (x.name != y.name or x.pos.file != y.pos.file or x.pos.line != y.pos.line or x.pos.column != y.pos.column) return false;
    }
    return true;
}

fn positionsOf(heap: *ObjectHeap, id: types.ObjectId) []const heap_mod.AttrPosEntry {
    const pos = heap_mod.ObjectHeap.flatAttrsPositions(heap.rawObject(id));
    if (pos.len == 0) return &.{};
    return heap.attrPositionsEntries(pos);
}

test "raiseReaders handles diamond DAGs without false cycles and still detects real cycles" {
    const a = std.testing.allocator;
    var ev = try Engine.init(a, .{ .worker_count = 0 });
    defer ev.deinit();
    try ev.enableIncremental();
    const inc = ev.heap.incremental.?;

    // Diamond DAG: 0 -> 1, 0 -> 2, and 2 -> 1 (sibling 1 pushed before 2, so 2
    // expands while 1 is still waiting on the stack). Must raise 1 above 2
    // without setting `level_order_broken`.
    var e1 = [_]inc_rt.Edge{ inc_rt.thunkEdge(0, 0), inc_rt.thunkEdge(2, 0) };
    var e2 = [_]inc_rt.Edge{inc_rt.thunkEdge(0, 0)};
    try inc.setEdges(a, 1, &e1, null);
    try inc.setEdges(a, 2, &e2, null);
    inc.levels[0] = 5;
    inc.levels[1] = 2;
    inc.levels[2] = 2;
    var entry_dirty: [0]bool = .{};
    try inc.prepareReverse(a, 4, &.{}, &entry_dirty, 0, 0);

    var pass: Pass = .{ .engine = &ev };
    defer pass.deinit();
    try pass.raiseReaders(0, 5);
    try std.testing.expect(!pass.level_order_broken);
    try std.testing.expect(inc.levels[2] > inc.levels[0]);
    try std.testing.expect(inc.levels[1] > inc.levels[2]);

    // Real cycle: 1 -> 2 and 2 -> 1 must set `level_order_broken` and terminate.
    var e2_cyc = [_]inc_rt.Edge{ inc_rt.thunkEdge(0, 0), inc_rt.thunkEdge(1, 0) };
    try inc.setEdges(a, 2, &e2_cyc, null);
    try inc.prepareReverse(a, 4, &.{}, &entry_dirty, 0, 0);
    inc.levels[0] = 20;
    try pass.raiseReaders(0, 20);
    try std.testing.expect(pass.level_order_broken);
}
