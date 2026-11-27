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

    /// Every thunk flagged suspect by this revision (with its slot
    /// generation, as the GC may recycle a slot meanwhile): those the
    /// evaluation never demanded are re-armed by `finish`.
    suspects: std.ArrayListUnmanaged(Suspect) = .empty,
    /// The scheduler's fan-out mode before the revision turned it off; and
    /// how many suspects are still unsettled. At zero nothing is left to
    /// verify, and demand may fan out again for the rest of the revision.
    was_no_fanout: bool = false,
    settled_count: u64 = 0,
    fanout_restored: bool = false,
    /// Nodes taken for verification (by slot / entry index). A suspect stays
    /// flagged until it is settled, so speculative fibers back off it; these
    /// sets stop the pass from starting a node twice.
    visiting: std.DynamicBitSetUnmanaged = .{},
    visiting_entries: std.DynamicBitSetUnmanaged = .{},
    /// Nodes recomputed while their own verification was in progress
    /// (`verifyThunk`).
    early: std.DynamicBitSetUnmanaged = .{},

    /// Change propagation (`propagate`): who reads what, and the nodes known
    /// to need recomputing (keyed as in `Reverse`), lowest level first.
    reverse: inc_rt.Reverse = .{},
    queue: Queue = .empty,
    queued: std.DynamicBitSetUnmanaged = .{},
    propagated: bool = false,
    propagating: bool = false,
    updated_cursor: usize = 0,
    /// Levels of the nodes being recomputed (nested).
    active: std.ArrayListUnmanaged(u32) = .empty,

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

    pub const Suspect = struct { id: types.ObjectId, gen: u32 };

    const Work = struct { a: []const Value, b: []const Value };

    pub fn deinit(self: *Pass) void {
        const allocator = self.engine.allocator;
        self.changed.deinit(allocator);
        self.work.deinit(allocator);
        self.assumed.deinit(allocator);
        self.proven.deinit(allocator);
        self.frames.deinit(allocator);
        self.edge_buf.deinit(allocator);
        self.suspects.deinit(allocator);
        self.visiting.deinit(allocator);
        self.visiting_entries.deinit(allocator);
        self.early.deinit(allocator);
        self.reverse.deinit(allocator);
        self.queue.deinit(allocator);
        self.queued.deinit(allocator);
        self.active.deinit(allocator);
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
    // Footprint suspects stay flagged as a safety net while this runs: a
    // recompute that reads a suspect not yet reached verifies it through the
    // ordinary (pull) path first.

    /// Build the reverse graph and queue the readers of the changed inputs.
    pub fn openPropagation(self: *Pass) !void {
        const engine = self.engine;
        const allocator = engine.allocator;
        const inc = engine.heap.incremental.?;
        const imports = &engine.sources.imports;
        const inputs = engine.incremental_inputs.?;
        const entry_edges = try allocator.alloc([]const inc_rt.Edge, imports.by_index.items.len);
        defer allocator.free(entry_edges);
        for (imports.by_index.items, entry_edges) |entry, *edges| edges.* = entry.edges;
        self.reverse = try inc_rt.Reverse.build(allocator, inc, engine.heap.objects.count(), entry_edges, @intCast(inputs.count()));
        var i: u32 = 0;
        while (i < self.reverse.inputs) : (i += 1) {
            if (!inputs.changedNow(i)) continue;
            try self.enqueueReadersOf(self.reverse.inputKey(i));
        }
    }

    fn levelOfKey(self: *const Pass, key: u32) u32 {
        const inc = self.engine.heap.incremental.?;
        if (key >= self.reverse.thunks) return inc.entryLevel(key - self.reverse.thunks);
        return inc.levels[key];
    }

    fn setLevelOfKey(self: *Pass, key: u32, level: u32) void {
        const inc = self.engine.heap.incremental.?;
        if (key >= self.reverse.thunks) {
            inc.setEntryLevel(self.engine.allocator, key - self.reverse.thunks, level) catch {};
        } else inc.levels[key] = level;
    }

    /// The lowest level anything still changing has: a queued node, or one
    /// being recomputed. A node at or below it depends on none of them.
    fn frontier(self: *const Pass) u32 {
        var low: u32 = if (self.queue.peek()) |item| item.level else std.math.maxInt(u32);
        for (self.active.items) |level| low = @min(low, level);
        return low;
    }

    /// During propagation, a suspect thunk propagation has not queued and
    /// whose level is at or below the frontier read nothing that changes:
    /// keep it without walking its edges.
    fn cleanByLevel(self: *Pass, id: types.ObjectId) bool {
        if (!self.propagating) return false;
        if (id >= self.reverse.thunks or isIn(&self.queued, id)) return false;
        if (self.engine.heap.incremental.?.isUpdated(id)) return false;
        return self.engine.heap.incremental.?.levels[id] <= self.frontier();
    }

    fn cleanEntryByLevel(self: *Pass, entry: *imports_mod.ImportEntry) bool {
        if (!self.propagating) return false;
        const key = self.reverse.entryKey(entry.index);
        if (entry.index >= self.reverse.entries or isIn(&self.queued, key)) return false;
        return self.levelOfKey(key) <= self.frontier();
    }

    /// Recomputing `key` gave it level `level`: its readers must stay above
    /// it (the order propagation relies on), transitively.
    fn raiseReaders(self: *Pass, key: u32, level: u32) !void {
        if (self.reverse.offsets.len == 0) return;
        const allocator = self.engine.allocator;
        var stack: std.ArrayListUnmanaged(struct { key: u32, level: u32 }) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, .{ .key = key, .level = level });
        while (stack.pop()) |top| for (self.reverse.readers(top.key)) |reader| {
            if (self.levelOfKey(reader) > top.level) continue;
            self.setLevelOfKey(reader, top.level +| 1);
            try stack.append(allocator, .{ .key = reader, .level = top.level +| 1 });
        };
    }

    /// Queue node `key` (a thunk with slot generation `gen`, or an entry).
    fn enqueue(self: *Pass, key: u32, gen: u32) !void {
        if (key < self.reverse.thunks and self.genOf(key) != gen) return; // recycled
        if (isIn(&self.queued, key)) return;
        try markIn(self.engine.allocator, &self.queued, key);
        try self.queue.push(self.engine.allocator, .{ .level = self.levelOfKey(key), .key = key, .gen = gen });
    }

    fn enqueueReadersOf(self: *Pass, key: u32) !void {
        for (self.reverse.readers(key), self.reverse.readerGens(key)) |reader, gen| try self.enqueue(reader, gen);
    }

    /// A node's value changed: its readers must recompute.
    fn pushReaders(self: *Pass, key: u32) !void {
        if (self.reverse.offsets.len == 0) return;
        try self.raiseReaders(key, self.levelOfKey(key));
        try self.enqueueReadersOf(key);
    }

    fn drainUpdated(self: *Pass) !void {
        const log = &self.engine.heap.incremental.?.updated_log;
        while (self.updated_cursor < log.items.len) : (self.updated_cursor += 1) {
            const logged = log.items[self.updated_cursor];
            if (logged.id < self.reverse.thunks) try self.enqueue(logged.id, logged.gen);
        }
    }

    /// Run propagation to quiescence (on the first demand of the revision:
    /// the verifying fiber, before anything reads a possibly stale value),
    /// then keep every suspect it did not reach.
    pub fn propagate(self: *Pass, vm: *VM) !void {
        if (self.propagated) return;
        self.propagated = true;
        self.propagating = true;
        defer self.propagating = false;
        const heap = &self.engine.heap;
        const imports = &self.engine.sources.imports;
        while (true) {
            try self.drainUpdated();
            const item = self.queue.pop() orelse break;
            if (!isIn(&self.queued, item.key)) continue;
            self.queued.unset(item.key);
            if (item.key < self.reverse.thunks) {
                const id = item.key;
                if (id >= heap.objects.count() or self.genOf(id) != item.gen) continue; // collected
                const object = heap.objects.get(id);
                if (object.* != .thunk) continue;
                const state = object.thunk.future.stateField(.acquire);
                if (state != .resolved and state != .errored) continue;
                if (!heap.incremental.?.saved[id].valid) continue;
                // A pull verification of it is in progress further down.
                if (isIn(&self.visiting, id) and object.thunk.isSuspect()) continue;
                try markIn(self.engine.allocator, &self.visiting, id);
                defer Tables.clearBit(heap.incremental.?.updated, id);
                if (object.thunk.isSuspect()) self.settledOne();
                try self.recomputeThunk(vm, id, self.genOf(id));
            } else {
                const entry = imports.entryAt(item.key - self.reverse.thunks) orelse continue;
                if (entry.future.stateField(.acquire) != .resolved and entry.future.stateField(.acquire) != .errored) continue;
                if (isIn(&self.visiting_entries, entry.index) and entry.suspect) continue;
                try markIn(self.engine.allocator, &self.visiting_entries, entry.index);
                if (entry.suspect) self.settledOne();
                entry.suspect = false;
                try self.recomputeEntry(vm, entry);
            }
        }
        self.keepUnreached();
    }

    /// The queue is empty: no suspect still flagged read anything that
    /// changed (each change pushed its readers, and they were recomputed).
    fn keepUnreached(self: *Pass) void {
        const heap = &self.engine.heap;
        const inc = heap.incremental.?;
        for (self.suspects.items) |sus| {
            if (self.genOf(sus.id) != sus.gen) continue;
            const object = heap.objects.getMut(sus.id);
            if (object.* != .thunk or !object.thunk.isSuspect()) continue;
            if (inc.isUpdated(sus.id)) continue;
            object.thunk.clearSuspect();
            self.stats.green += 1;
            self.settledOne();
        }
        for (self.engine.sources.imports.by_index.items) |entry| if (entry.suspect) {
            entry.suspect = false;
            self.stats.green += 1;
            self.settledOne();
        };
        self.restoreFanout();
    }

    /// Thunk `id` now also reads `bits`: charge them to everything that
    /// (transitively) read it, so a later change to those inputs flags them.
    fn widenFootprints(self: *Pass, id: types.ObjectId, bits: inc_rt.Footprint) !void {
        if (bits == 0 or self.reverse.offsets.len == 0) return;
        const allocator = self.engine.allocator;
        const inc = self.engine.heap.incremental.?;
        const imports = &self.engine.sources.imports;
        var stack: std.ArrayListUnmanaged(u32) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, id);
        while (stack.pop()) |key| for (self.reverse.readers(key)) |reader| {
            if (reader < self.reverse.thunks) {
                if (inc.footprints[reader] & bits == bits) continue;
                inc.footprints[reader] |= bits;
            } else {
                const entry = imports.entryAt(reader - self.reverse.thunks) orelse continue;
                if (entry.footprint & bits == bits) continue;
                entry.footprint |= bits;
            }
            try stack.append(allocator, reader);
        };
    }

    fn keepClean(self: *Pass, id: types.ObjectId) void {
        self.engine.heap.objects.getMut(id).thunk.clearSuspect();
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

    /// Record `ids` (just flagged suspect) for `settle`.
    pub fn track(self: *Pass, ids: []const types.ObjectId) !void {
        try self.suspects.ensureUnusedCapacity(self.engine.allocator, ids.len);
        for (ids) |id| self.suspects.appendAssumeCapacity(.{ .id = id, .gen = self.genOf(id) });
    }

    /// End of the revision (world quiescent): every suspect nothing demanded
    /// is re-armed, and every suspect import entry reset. A later revision
    /// cannot verify them: "changed" is only known within this one.
    pub fn finish(self: *Pass) void {
        const heap = &self.engine.heap;
        const inc = heap.incremental.?;
        for (self.suspects.items) |s| {
            if (self.genOf(s.id) != s.gen) continue;
            const object = heap.objects.getMut(s.id);
            if (object.* != .thunk or !object.thunk.isSuspect()) continue;
            object.thunk.clearSuspect();
            const saved = &inc.saved[s.id];
            if (!saved.valid) continue;
            self.stats.unvisited += 1;
            object.thunk.rearmQuiescent(saved.target);
            saved.valid = false;
        }
        for (inc.updated_log.items) |logged| {
            const id = logged.id;
            if (id >= heap.objects.count() or self.genOf(id) != logged.gen) continue;
            const object = heap.objects.getMut(id);
            if (object.* != .thunk or !object.thunk.isSuspect()) continue;
            object.thunk.clearSuspect();
            const saved = &inc.saved[id];
            if (!saved.valid) continue;
            const state = object.thunk.future.stateField(.acquire);
            if (state != .resolved and state != .errored) continue;
            self.stats.unvisited += 1;
            object.thunk.rearmQuiescent(saved.target);
            saved.valid = false;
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
        if (id >= self.changed.bit_length) try self.changed.resize(self.engine.allocator, @max(id + 1, self.changed.bit_length * 2), false);
        self.changed.set(id);
    }

    fn isChanged(self: *const Pass, id: types.ObjectId) bool {
        return id < self.changed.bit_length and self.changed.isSet(id);
    }

    /// Settle suspect thunk `id`. True when the caller should look at it
    /// again (settled, or no longer suspect); false when its verification is
    /// already in progress further down this pass (a dependency cycle through
    /// a recompute): the caller reads it as it stands.
    pub fn verifyThunk(self: *Pass, vm: *VM, id: types.ObjectId) anyerror!bool {
        const object = self.engine.heap.objects.get(id);
        if (object.* != .thunk or !object.thunk.isSuspect()) return true;
        if (self.cleanByLevel(id)) {
            self.keepClean(id);
            return true;
        }
        if (!try self.claimThunk(id)) {
            if (!isIn(&self.visiting, id)) return false;
            // Its verification is in progress further down: the recorded
            // (previous-revision) edges form a cycle with what this
            // revision's computations read. A computation needs its value
            // now, and the old one may be stale: recompute it here; its
            // pending frame is skipped when reached.
            try markIn(self.engine.allocator, &self.early, id);
            defer self.noteSettled();
            defer Tables.clearBit(self.engine.heap.incremental.?.updated, id);
            try self.recomputeThunk(vm, id, self.genOf(id));
            return true;
        }
        try self.run(vm, .{ .thunk = .{ .id = id, .gen = self.genOf(id) } });
        return true;
    }

    /// Settle suspect import entry `entry`; as `verifyThunk`.
    pub fn verifyEntry(self: *Pass, vm: *VM, entry: *imports_mod.ImportEntry) anyerror!bool {
        if (!entry.suspect) return true;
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

    /// Take suspect thunk `id` for verification. False if it is not a
    /// suspect thunk or already taken.
    fn claimThunk(self: *Pass, id: types.ObjectId) !bool {
        const object = self.engine.heap.objects.get(id);
        if (object.* != .thunk or !object.thunk.isSuspect()) return false;
        if (isIn(&self.visiting, id)) return false;
        try markIn(self.engine.allocator, &self.visiting, id);
        return true;
    }

    fn claimEntry(self: *Pass, entry: *imports_mod.ImportEntry) !bool {
        if (!entry.suspect or isIn(&self.visiting_entries, entry.index)) return false;
        try markIn(self.engine.allocator, &self.visiting_entries, entry.index);
        return true;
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
            self.frames.shrinkRetainingCapacity(base);
            self.edge_buf.shrinkRetainingCapacity(edge_base);
        }
        try self.pushFrame(root);
        while (self.frames.items.len > base) {
            const top = self.frames.items.len - 1;
            const red = (try self.scan(top)) orelse continue; // descended
            const frame = self.frames.pop().?;
            self.edge_buf.shrinkRetainingCapacity(frame.start);
            switch (frame.node) {
                // Settled early, by a computation that needed it.
                .thunk => |t| if (isIn(&self.early, t.id)) continue,
                .entry => {},
            }
            try self.settle(vm, frame.node, red);
        }
    }

    /// Advance frame `index`'s edge scan: true at the first changed edge,
    /// false when all are unchanged, null after pushing a suspect dependency
    /// (the same edge is re-checked once it is settled).
    fn scan(self: *Pass, index: usize) !?bool {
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
            const edge = self.edge_buf.items[frame.cursor];
            switch (inc_rt.decodeEdge(edge)) {
                .input => |input| if (inputs.changedNow(input)) return true,
                .import => |import_index| {
                    const entry = imports.entryAt(import_index) orelse return true;
                    if (entry.suspect and self.cleanEntryByLevel(entry)) {
                        entry.suspect = false;
                        self.stats.green += 1;
                        self.settledOne();
                    }
                    if (entry.suspect) {
                        // In progress further down: can't vouch for it.
                        if (!try self.claimEntry(entry)) return true;
                        try self.pushFrame(.{ .entry = entry });
                        return null;
                    }
                    if (entry.changed) return true;
                },
                .thunk => |dep| {
                    // A collected dependency (slot recycled) can't be checked.
                    if (dep.id >= heap.objects.count() or self.genOf(dep.id) != dep.gen) return true;
                    const dep_object = heap.objects.get(dep.id);
                    if (dep_object.* != .thunk) return true;
                    if (dep_object.thunk.isSuspect() and self.cleanByLevel(dep.id)) self.keepClean(dep.id);
                    if (dep_object.thunk.isSuspect()) {
                        if (!try self.claimThunk(dep.id)) return true; // in progress
                        try self.pushFrame(.{ .thunk = .{ .id = dep.id, .gen = dep.gen } });
                        return null;
                    }
                    // Re-armed since (an undemanded suspect of an earlier
                    // revision, or recomputing): its old value is gone.
                    const dep_state = dep_object.thunk.future.stateField(.acquire);
                    if (dep_state != .resolved and dep_state != .errored) return true;
                    if (self.isChanged(dep.id)) return true;
                },
            }
            self.frames.items[index].cursor += 1;
        }
    }

    fn settle(self: *Pass, vm: *VM, node: Node, red: bool) !void {
        defer self.noteSettled();
        if (!red) {
            self.stats.green += 1;
            switch (node) {
                .thunk => |t| if (self.genOf(t.id) == t.gen) {
                    const object = self.engine.heap.objects.getMut(t.id);
                    if (object.* == .thunk) {
                        const inc = self.engine.heap.incremental.?;
                        inc.footprints[t.id] |= self.footprintOf(inc.edgesOf(t.id));
                        object.thunk.clearSuspect();
                    }
                },
                .entry => |entry| {
                    entry.footprint |= self.footprintOf(entry.edges);
                    entry.suspect = false;
                },
            }
            return;
        }
        switch (node) {
            .thunk => |t| {
                defer Tables.clearBit(self.engine.heap.incremental.?.updated, t.id);
                try self.recomputeThunk(vm, t.id, t.gen);
            },
            .entry => |entry| try self.recomputeEntry(vm, entry),
        }
    }

    /// One more suspect settled. Once none is left, demand may fan out
    /// again, and nothing may be updated in place any more.
    fn noteSettled(self: *Pass) void {
        self.settled_count += 1;
        // Propagation decides when nothing is left (`keepUnreached`).
        if (!self.propagated or self.queue.count() != 0) return;
        if (self.settled_count >= self.stats.suspects) self.restoreFanout();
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
            .thunk => |dep| if (dep.id < heap.objects.count() and self.genOf(dep.id) == dep.gen) {
                fp |= inc.footprints[dep.id];
            },
            .import => |index| if (self.engine.sources.imports.entryAt(index)) |entry| {
                fp |= entry.footprint;
            },
            .input => {},
        };
        return fp;
    }

    /// Re-arm red thunk `id` and recompute it, keeping the old value when the
    /// new one is equal.
    fn recomputeThunk(self: *Pass, vm: *VM, id: types.ObjectId, gen: u32) !void {
        const heap = &self.engine.heap;
        const inc = heap.incremental.?;
        try self.active.append(self.engine.allocator, inc.levels[id]);
        defer _ = self.active.pop();
        // Collected while its dependencies were verified: nothing holds it.
        if (self.genOf(id) != gen or heap.objects.get(id).* != .thunk) return;
        const thunk = &heap.objects.getMut(id).thunk;
        const saved = &inc.saved[id];
        if (!saved.valid) {
            // Nothing to recompute from: treat as changed (its holders were
            // charged with its footprint and re-verify themselves).
            thunk.clearSuspect();
            try self.markChanged(id);
            try self.pushReaders(id);
            return;
        }
        const was_resolved = thunk.future.stateField(.acquire) == .resolved;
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
        const new = vm_force.forceValue(vm, Value.thunk(id)) catch {
            vm.executionContext().clearFailure();
            try self.markChanged(id);
            try self.pushReaders(id);
            // Leave the failure to ordinary evaluation: re-arm, so whoever
            // needs this thunk recomputes it in its own context (a resource
            // error such as stack depth is no property of the thunk).
            const t = &heap.objects.getMut(id).thunk;
            if (t.future.stateField(.acquire) == .errored and saved.valid) {
                t.rearmQuiescent(saved.target);
                saved.valid = false;
            }
            return;
        };
        if (was_resolved and self.same(old, new)) {
            // Keep the old value graph: holders may have read into it.
            heap.objects.getMut(id).thunk.payload.result = old;
            self.stats.cut_off += 1;
            // Equal, but it may read other inputs now: so do its readers;
            // and they stay above its (possibly higher) level.
            try self.widenFootprints(id, inc.footprints[id] & ~old_fp);
            try self.raiseReaders(id, inc.levels[id]);
            return;
        }
        try self.markChanged(id);
        try self.pushReaders(id);
    }

    /// Re-import red entry `entry`, keeping the old value when equal.
    fn recomputeEntry(self: *Pass, vm: *VM, entry: *imports_mod.ImportEntry) !void {
        const imports = &self.engine.sources.imports;
        try self.active.append(self.engine.allocator, self.engine.heap.incremental.?.entryLevel(entry.index));
        defer _ = self.active.pop();
        const path = imports.pathOf(entry.index) orelse {
            entry.changed = true;
            try self.pushReaders(self.reverse.entryKey(entry.index));
            return;
        };
        const was_resolved = entry.future.stateField(.acquire) == .resolved;
        const old = entry.result;
        const scope = vm_force.rootsBegin(vm);
        defer vm_force.rootsEnd(vm, scope);
        try vm.gc_roots.temporary.append(vm.allocator, old);
        imports.resetEntry(self.engine.allocator, entry);
        self.stats.recomputed += 1;
        const new = self.engine.reimport(vm, path) catch {
            vm.executionContext().clearFailure();
            entry.changed = true;
            try self.pushReaders(self.reverse.entryKey(entry.index));
            // As for thunks: ordinary evaluation re-imports and reports.
            imports.resetEntry(self.engine.allocator, entry);
            return;
        };
        if (was_resolved and self.same(old, new)) {
            entry.result = old;
            self.stats.cut_off += 1;
            return;
        }
        entry.changed = true;
        try self.pushReaders(self.reverse.entryKey(entry.index));
    }

    // --- intensional equality --------------------------------------------

    /// Intensional equality of two value graphs, without forcing: a
    /// bisimulation check. Iterative (graphs nest far deeper than a fiber
    /// stack); pairs under comparison are assumed equal, so shared and cyclic
    /// (`rec`) structure is visited once. A successful comparison proves every
    /// visited pair equal, and those proofs are reused for the rest of the
    /// pass. Past `budget` pairs the answer is a conservative "differs".
    fn same(self: *Pass, a: Value, b: Value) bool {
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
        const equal = self.sameWork(a, b) catch false;
        if (equal) {
            var it = self.assumed.keyIterator();
            while (it.next()) |key| self.proven.put(allocator, key.*, {}) catch break;
        }
        return equal;
    }

    fn sameWork(self: *Pass, a: Value, b: Value) !bool {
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
            if (x.bits == y.bits) continue;
            const key: [2]u64 = .{ x.bits, y.bits };
            if (self.proven.contains(key)) continue;
            const seen = try self.assumed.getOrPut(allocator, key);
            if (seen.found_existing) continue;
            if (budget == 0) {
                self.stats.exhausted += 1;
                return false;
            }
            budget -= 1;
            self.stats.pairs += 1;
            if (!try self.samePair(x, y)) return false;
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
            const t = &heap.objects.get(cur.asObjectId()).thunk;
            if (t.future.stateField(.acquire) != .resolved) return cur;
            if (t.future.state.load(.acquire) & future_mod.flag_footprint != 0) return cur;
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
    fn samePair(self: *Pass, a_in: Value, b_in: Value) !bool {
        const heap = &self.engine.heap;
        const a = settled(heap, a_in);
        const b = settled(heap, b_in);
        if (a.bits == b.bits) return true;
        if (a.kind() != b.kind()) return false;
        if (!isObject(a) or !isObject(b)) return false;
        const oa = heap.objects.get(a.asObjectId());
        const ob = heap.objects.get(b.asObjectId());
        return switch (oa.*) {
            .list => |ra| switch (ob.*) {
                .list => |rb| self.pushSlices(heap.values.slice(ra), heap.values.slice(rb)),
                else => false,
            },
            .attrs, .merge_attrs => self.sameAttrs(a.asObjectId(), b.asObjectId()),
            .closure => |ca| switch (ob.*) {
                .closure => |cb| ca.chunk_id == cb.chunk_id and
                    try self.pushSlices(heap.values.slice(ca.upvalues), heap.values.slice(cb.upvalues)),
                else => false,
            },
            .builtin_closure => |ca| switch (ob.*) {
                .builtin_closure => |cb| ca.builtin_id == cb.builtin_id and
                    try self.pushSlices(heap.values.slice(ca.args), heap.values.slice(cb.args)),
                else => false,
            },
            .partial_app => |*pa| switch (ob.*) {
                .partial_app => |*pb| try self.pushPair(&pa.func, &pb.func) and
                    try self.pushSlices(heap.values.slice(pa.args), heap.values.slice(pb.args)),
                else => false,
            },
            .context_string => |sa| switch (ob.*) {
                .context_string => |sb| sa.text == sb.text and sameNames(heap.attrs.sliceSecond(sa.context), heap.attrs.sliceSecond(sb.context)),
                else => false,
            },
            .boxed_int => |ia| switch (ob.*) {
                .boxed_int => |ib| ia == ib,
                else => false,
            },
            .heap_string, .heap_string_inline => blk: {
                const ta = heap.getHeapString(a.asObjectId()) catch break :blk false;
                const tb = heap.getHeapString(b.asObjectId()) catch break :blk false;
                break :blk std.mem.eql(u8, ta, tb);
            },
            .thunk => |*ta| switch (ob.*) {
                .thunk => |*tb| self.sameThunks(a.asObjectId(), ta, b.asObjectId(), tb),
                else => false,
            },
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
                try self.pushSlices(ta.bytecode.upvalues(), tb.bytecode.upvalues()),
            .closure => self.pushPair(&ta.closure, &tb.closure),
            .pass_through => self.pushPair(&ta.pass_through, &tb.pass_through),
            .attr_access => ta.attr_access.name == tb.attr_access.name and
                try self.pushPair(&ta.attr_access.base, &tb.attr_access.base),
            .deferred => blk: {
                const da = &ta.deferred;
                const db = &tb.deferred;
                if (!self.sameDeferred(da.deferred_id, db.deferred_id)) break :blk false;
                break :blk try self.pushSlices(da.env(), db.env());
            },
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

    fn sameAttrs(self: *Pass, a: types.ObjectId, b: types.ObjectId) !bool {
        const heap = &self.engine.heap;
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
    const object = heap.objects.get(id);
    const attrs = switch (object.*) {
        .attrs => |a| a,
        // A layered merge's positions live in its leaves; compare none and
        // let names/values decide (merges of equal layers have equal leaves).
        else => return &.{},
    };
    const positions = attrs.positions;
    return switch (positions.kind) {
        .none => &.{},
        .heap => heap.attr_positions.slice(positions.heapRange()),
        .borrowed => positions.storage.borrowed[0..positions.len],
    };
}
