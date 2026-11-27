//! Heap-side state for incremental evaluation (see docs/incremental.md).
//!
//! Every computation (a thunk force, an import, a top-level evaluation)
//! accumulates a *footprint*: a 64-bit set of the mutable host inputs it read,
//! directly or through anything it forced — forcing a thunk ORs that thunk's
//! footprint into the forcer's. A body's captured environment carries no bits
//! of its own: whatever a computation creates escapes it only through its
//! result, and every holder of that result forced it.
//!
//! A resolved thunk keeps its footprint and a copy of the target it ran
//! (`Saved`), so when a revision changes one of its inputs it can be re-armed
//! in place: reset to unevaluated, ready to recompute on next demand, while
//! every thunk whose footprint is disjoint from the change keeps its value.
//!
//! The tables are indexed by `ObjectId` over the same sparse id space as the
//! object store and are only mapped when an engine enables incremental mode;
//! untouched pages cost nothing.

const std = @import("std");
const thunk_mod = @import("thunk.zig");
const types = @import("types.zig");

pub const Footprint = u64;
pub const ObjectId = types.ObjectId;

/// One dependency edge of a computation: something whose value it read.
/// Thunks are named by slot and slot generation (a recycled slot is a
/// different node); inputs and import entries by their engine index.
pub const Edge = u64;

pub const EdgeTarget = union(enum) {
    thunk: struct { id: ObjectId, gen: u32 },
    input: u32,
    import: u32,
};

const edge_kind_shift: u6 = 62;
const edge_gen_mask: u64 = (1 << 30) - 1;

pub fn thunkEdge(id: ObjectId, gen: u32) Edge {
    return (@as(u64, gen & edge_gen_mask) << 32) | id;
}
pub fn inputEdge(index: u32) Edge {
    return (@as(u64, 1) << edge_kind_shift) | index;
}
pub fn importEdge(index: u32) Edge {
    return (@as(u64, 2) << edge_kind_shift) | index;
}
pub fn decodeEdge(edge: Edge) EdgeTarget {
    return switch (edge >> edge_kind_shift) {
        0 => .{ .thunk = .{ .id = @truncate(edge), .gen = @intCast((edge >> 32) & edge_gen_mask) } },
        1 => .{ .input = @truncate(edge) },
        else => .{ .import = @truncate(edge) },
    };
}

/// Drop immediately repeated edges (a body reading one thunk in a loop), in
/// place; returns the kept prefix.
pub fn dedupConsecutive(edges: []Edge) []Edge {
    if (edges.len < 2) return edges;
    var kept: usize = 1;
    for (edges[1..]) |edge| {
        if (edge == edges[kept - 1]) continue;
        edges[kept] = edge;
        kept += 1;
    }
    return edges[0..kept];
}

/// A thunk's recorded edges: `len` entries from global id `start` of the
/// edge store.
pub const EdgeRef = struct { start: u32 = 0, len: u32 = 0 };

pub const EdgeStore = @import("base").segments.StableSegments(Edge, .{ .first_segment_size = 1 << 16, .tlab_chunk_slots = 4096 }, @import("mem_tag.zig").vma);

/// A resolved thunk's evaluation target, retained so the thunk can be
/// re-armed. Valid only while the thunk is resolved/errored: re-arming moves
/// the target back into the payload and clears `valid`.
pub const Saved = struct {
    target: thunk_mod.ThunkTarget,
    valid: bool = false,

    /// Safety builds trap unless the retained target's active arm is `kind`
    /// (the thunk's own target kind): a record left by a slot's previous
    /// occupant would otherwise be traced and freed as the wrong shape.
    pub fn checkKind(self: *const Saved, kind: thunk_mod.TargetKind) void {
        if (!std.debug.runtime_safety) return;
        switch (kind) {
            .closure => std.mem.doNotOptimizeAway(self.target.closure),
            .bytecode => std.mem.doNotOptimizeAway(self.target.bytecode),
            .pass_through => std.mem.doNotOptimizeAway(self.target.pass_through),
            .attr_access => std.mem.doNotOptimizeAway(self.target.attr_access),
            .deferred => std.mem.doNotOptimizeAway(self.target.deferred),
        }
    }
};

/// Nominal reuse. Each computation (a thunk body, an import) names the
/// objects it creates after itself: a child's name hashes the creator's name,
/// the code being instantiated, and how many instances of that code (modulo a
/// small table) the creator made before it, so a re-execution that takes the
/// same path reproduces its children's names. An object created while a
/// revision is open whose name and content signature both match an object of
/// the previous revision is that object: the old one is returned, settled
/// value included (a thunk whose inputs changed is suspect and re-verified
/// like any other).
///
/// The signature covers kind, code and contents *by identity* (Value bits),
/// and names are unique per creation, so reuse maps this revision's objects
/// one-to-one onto the previous revision's and the object graph — sharing
/// included, which printing and `==` can observe — is exactly the one a fresh
/// evaluation builds. Name 0 is anonymous (never reused).
///
/// A *thunk* whose name matches but whose content differs is updated in
/// place instead (`ObjectHeap.installUpdate`, Adapton's nominal update): it
/// keeps its identity, so everything that captured it (and is otherwise
/// unchanged) is reused as is, and change propagation recomputes it and,
/// should its value change, its readers. Recursive `let` cells are taken
/// back by name when created and compared once bound (`reclaimCell`). This
/// is what carries a fixpoint such as the module system's `config` across
/// revisions: every module captures it.
pub const Naming = struct {
    name: u64 = 0,
    counters: [32]u32 = [_]u32{0} ** 32,
    /// Whether this computation may update the previous revision's objects
    /// in place (Adapton's nominal update; see `Tables.in_place`). A
    /// speculative computation never does: it only reuses exact matches.
    update: bool = false,

    /// Scope this naming state to the computation named `name`.
    pub fn scoped(name: u64, update: bool) Naming {
        return .{ .name = name, .update = update };
    }

    /// The name of the next object instantiating `code`, or 0.
    pub inline fn next(self: *Naming, code: u64) u64 {
        if (self.name == 0) return 0;
        const slot = &self.counters[@as(usize, @truncate(code ^ (code >> 40))) & 31];
        const n = mix(mix(self.name ^ 0x9e3779b97f4a7c15, code), slot.*);
        slot.* +%= 1;
        return n | 1;
    }
};

/// Content signature by identity (see `Naming`).
pub fn signature(code: u64, values: []const @import("value.zig").Value, extra: u64) u64 {
    var h = mix(0x51ed270b27e1a5c3 ^ extra, code);
    for (values) |v| h = mix(h, v.bits);
    return h | 1;
}

/// The name of an import's top-level computation (stable across processes).
pub fn importName(path: []const u8) u64 {
    return std.hash.Wyhash.hash(0x1f3c_0de5, path) | 1;
}

pub inline fn mix(h: u64, v: u64) u64 {
    var x = (h ^ v) *% 0xff51afd7ed558ccd;
    x ^= x >> 33;
    x *%= 0xc4ceb9fe1a85ec53;
    return x ^ (x >> 29);
}

/// A thunk slot named with its generation (the GC may recycle the slot).
pub const Logged = struct { id: ObjectId, gen: u32 };

pub const Tables = struct {
    footprints: []Footprint,
    saved: []Saved,
    /// Per object slot: its name and content signature (0: none; `Naming`).
    names: []u64,
    sigs: []u64,
    /// Name -> object of the previous revision, built when a revision opens
    /// (`buildMemo`) and dropped when it settles; read-only meanwhile.
    memo: Index = .{},
    /// Content-addressed heap strings of the previous revision (a string has
    /// no identity Nix can observe): signature -> object.
    strings: Index = .{},
    /// Per-revision overlay for objects created while `in_place` is active
    /// (single-threaded on the verifying fiber): if a fixpoint node runs more
    /// than once in one revision, its 2nd trip reuses the 1st trip's newly
    /// created objects instead of allocating fresh ids and oscillating.
    rev_memo: std.AutoHashMapUnmanaged(u64, ObjectId) = .empty,
    rev_strings: std.AutoHashMapUnmanaged(u64, ObjectId) = .empty,
    /// Unresolved binding cells reclaimed by `reclaimCell` awaiting `rebindCell`
    /// (kept separate from `updated` so an aborted/fused cell never leaks an
    /// `updated` bit).
    reclaimed_unresolved: std.AutoHashMapUnmanaged(ObjectId, void) = .empty,
    memo_active: bool = false,
    /// Objects handed out again this revision.
    reused: std.atomic.Value(u64) = .init(0),
    /// Per slot: bumped whenever the GC frees a thunk there, so an edge to a
    /// collected thunk never matches the slot's next occupant.
    gens: []u32,
    /// Per thunk slot: its last published body's dependency edges.
    edge_refs: []EdgeRef,
    edges: EdgeStore = .empty,
    edges_mu: @import("base").sync.SpinMutex = .{},
    /// Bumped by every revision. A body claimed under an earlier revision may
    /// have read pre-revision state, so its outcome must not be published.
    revision: std.atomic.Value(u64) = .init(0),

    /// Nominal update (Adapton): while set, a re-execution that creates a
    /// thunk under the name of a previous-revision thunk whose content
    /// differs takes that thunk's identity and installs the new target in
    /// place; the old value stays for early cutoff, and the thunk is flagged
    /// `updated` (red) and logged for change propagation, which recomputes it
    /// and, if its value changed, its readers. Only the verifying fiber
    /// updates, and only while the revision verifies (one demand fiber, no
    /// fan-out).
    in_place: std.atomic.Value(bool) = .init(false),
    /// Non-zero while a revision's verification pass has unsettled footprint
    /// suspects: a settled thunk `id` is suspect iff `isUpdated(id)` or
    /// `(footprints[id] & mask != 0 and !isSettled(id))`. Avoids writing a
    /// per-thunk suspect flag into `heap.objects` (which would COW every
    /// touched page of an mmap'd image). Cleared to 0 when propagation drains.
    suspect_mask: std.atomic.Value(Footprint) = .init(0),
    /// Per-slot bitset of thunks settled during the current verification pass.
    /// Accessed only on the single verifying fiber while `suspect_mask != 0`;
    /// `noteFreed` clears a recycled slot's bit so GC reuse cannot alias it.
    settled_bits: []u64,
    /// Word indices dirtied in `settled_bits` this pass, for O(touched) reset.
    settled_words: std.ArrayListUnmanaged(u32) = .empty,
    /// Per slot, this revision: updated in place (must recompute).
    updated: []std.atomic.Value(u64),
    /// Settled thunks updated in place this revision, for the verification
    /// pass to recompute (and through them, their readers). Appended by the
    /// verifying fiber only.
    updated_log: std.ArrayListUnmanaged(Logged) = .empty,
    /// Updates performed this revision.
    updates: std.atomic.Value(u64) = .init(0),
    /// Per slot: its thunk's topological level, one more than the highest
    /// level of anything it read (inputs are level 0), so everything a node
    /// depends on has a lower level. Change propagation (eval/verify.zig)
    /// runs in level order. Import entries' levels are in `entry_levels`.
    levels: []u32,
    entry_levels: std.ArrayListUnmanaged(u32) = .empty,
    entry_levels_mu: @import("base").sync.SpinMutex = .{},

    pub fn init(max_slots: usize) !Tables {
        const footprints = try mapZeroed(Footprint, max_slots);
        errdefer unmap(Footprint, footprints);
        const saved = try mapZeroed(Saved, max_slots);
        errdefer unmap(Saved, saved);
        const gens = try mapZeroed(u32, max_slots);
        errdefer unmap(u32, gens);
        const edge_refs = try mapZeroed(EdgeRef, max_slots);
        errdefer unmap(EdgeRef, edge_refs);
        const names = try mapZeroed(u64, max_slots);
        errdefer unmap(u64, names);
        const sigs = try mapZeroed(u64, max_slots);
        errdefer unmap(u64, sigs);
        const words = max_slots / 64 + 1;
        const settled_bits = try mapZeroed(u64, words);
        errdefer unmap(u64, settled_bits);
        const updated = try mapZeroed(std.atomic.Value(u64), words);
        errdefer unmap(std.atomic.Value(u64), updated);
        const levels = try mapZeroed(u32, max_slots);
        return .{ .footprints = footprints, .saved = saved, .gens = gens, .edge_refs = edge_refs, .names = names, .sigs = sigs, .settled_bits = settled_bits, .updated = updated, .levels = levels };
    }

    pub inline fn testBit(bits: []std.atomic.Value(u64), id: ObjectId) bool {
        return bits[id >> 6].load(.monotonic) & (@as(u64, 1) << @as(u6, @truncate(id))) != 0;
    }

    /// Set bit `id`; true if it was clear.
    pub inline fn setBit(bits: []std.atomic.Value(u64), id: ObjectId) bool {
        const mask = @as(u64, 1) << @as(u6, @truncate(id));
        return bits[id >> 6].fetchOr(mask, .monotonic) & mask == 0;
    }

    pub inline fn clearBit(bits: []std.atomic.Value(u64), id: ObjectId) void {
        _ = bits[id >> 6].fetchAnd(~(@as(u64, 1) << @as(u6, @truncate(id))), .monotonic);
    }

    pub inline fn isUpdated(self: *const Tables, id: ObjectId) bool {
        return testBit(self.updated, id);
    }

    pub inline fn isSettled(self: *const Tables, id: ObjectId) bool {
        return self.settled_bits[id >> 6] & (@as(u64, 1) << @as(u6, @truncate(id))) != 0;
    }

    pub inline fn markSettled(self: *Tables, allocator: std.mem.Allocator, id: ObjectId) void {
        const w: u32 = id >> 6;
        const prev = self.settled_bits[w];
        if (prev == 0) self.settled_words.append(allocator, w) catch @panic("incremental: settled words exhausted");
        self.settled_bits[w] = prev | (@as(u64, 1) << @as(u6, @truncate(id)));
    }

    pub inline fn clearSettled(self: *Tables, id: ObjectId) void {
        self.settled_bits[id >> 6] &= ~(@as(u64, 1) << @as(u6, @truncate(id)));
    }

    pub fn clearAllSettled(self: *Tables) void {
        for (self.settled_words.items) |w| self.settled_bits[w] = 0;
        self.settled_words.clearRetainingCapacity();
    }

    /// True when settled thunk `id` may be stale in the active verification
    /// pass (read a changed input and not yet settled, or updated in place).
    /// Fast path outside propagation is a single load of `suspect_mask == 0`.
    pub inline fn isSuspect(self: *const Tables, id: ObjectId) bool {
        const mask = self.suspect_mask.load(.acquire);
        if (mask == 0) return false;
        if (self.isUpdated(id)) return true;
        if (self.footprints[id] & mask == 0) return false;
        return !self.isSettled(id);
    }

    /// The previous revision's (or this revision's) object named `name` (any content).
    pub inline fn lookupName(self: *const Tables, name: u64) ?ObjectId {
        if (!self.memo_active or name == 0) return null;
        if (self.in_place.load(.acquire)) {
            if (self.rev_memo.get(name)) |id| {
                if (self.names[id] == name) return id;
            }
        }
        const id = self.memo.get(name) orelse return null;
        if (self.names[id] != name) return null;
        return id;
    }

    /// Record a freshly created object in the per-revision overlay (only while
    /// single-threaded `in_place` verification is active).
    pub inline fn noteRevObject(self: *Tables, allocator: std.mem.Allocator, name: u64, id: ObjectId) void {
        if (name == 0 or !self.in_place.load(.acquire)) return;
        self.rev_memo.put(allocator, name, id) catch {};
    }

    pub inline fn noteRevString(self: *Tables, allocator: std.mem.Allocator, sig: u64, id: ObjectId) void {
        if (sig == 0 or !self.in_place.load(.acquire)) return;
        self.rev_strings.put(allocator, sig, id) catch {};
    }

    /// A recycled slot must not answer to its previous occupant.
    pub inline fn clearName(self: *Tables, id: ObjectId) void {
        self.names[id] = 0;
        self.sigs[id] = 0;
    }

    /// Whether `id` is the previous revision's (or this revision's) object of its name.
    pub inline fn isMemoized(self: *const Tables, id: ObjectId) bool {
        const name = self.names[id];
        if (!self.memo_active or name == 0) return false;
        if (self.in_place.load(.acquire)) {
            if (self.rev_memo.get(name) == id) return true;
        }
        return self.memo.get(name) == id;
    }

    /// The previous revision's (or this revision's) object named `name`, if its signature is `sig`.
    pub inline fn lookup(self: *const Tables, name: u64, sig: u64) ?ObjectId {
        if (!self.memo_active or name == 0) return null;
        if (self.in_place.load(.acquire)) {
            if (self.rev_memo.get(name)) |id| {
                if (self.names[id] == name and self.sigs[id] == sig) return id;
            }
        }
        const id = self.memo.get(name) orelse return null;
        if (self.names[id] != name or self.sigs[id] != sig) return null;
        return id;
    }

    /// The previous revision's (or this revision's) heap string with content signature `sig`.
    pub inline fn lookupString(self: *const Tables, sig: u64) ?ObjectId {
        if (!self.memo_active) return null;
        if (self.in_place.load(.acquire)) {
            if (self.rev_strings.get(sig)) |id| {
                if (self.names[id] == 0 and self.sigs[id] == sig) return id;
            }
        }
        const id = self.strings.get(sig) orelse return null;
        if (self.names[id] != 0 or self.sigs[id] != sig) return null;
        return id;
    }

    /// Index the live objects in `[0, count)` for this revision's reuse
    /// (in parallel: the heap has millions of named objects).
    pub fn buildMemo(self: *Tables, allocator: std.mem.Allocator, count: ObjectId, free: *const std.DynamicBitSetUnmanaged) !void {
        _ = allocator;
        self.memo.deinit();
        self.strings.deinit();
        var named: usize = 0;
        var strings: usize = 0;
        for (self.names[0..count], self.sigs[0..count]) |name, sig| {
            named += @intFromBool(name != 0);
            strings += @intFromBool(name == 0 and sig != 0);
        }
        self.memo = try Index.init(named);
        errdefer self.memo.deinit();
        self.strings = try Index.init(strings);
        const Ctx = struct {
            tables: *Tables,
            free: *const std.DynamicBitSetUnmanaged,
            fn run(ctx: *const @This(), lo: ObjectId, hi: ObjectId) void {
                const t = ctx.tables;
                var id = lo;
                while (id < hi) : (id += 1) {
                    if (t.sigs[id] == 0 or ctx.free.isSet(id)) continue;
                    if (t.names[id] != 0) t.memo.insert(t.names[id], id) else t.strings.insert(t.sigs[id], id);
                }
            }
        };
        const ctx: Ctx = .{ .tables = self, .free = free };
        const threads_max = 32;
        const n_threads: usize = @min(threads_max, @max(1, std.Thread.getCpuCount() catch 1), @as(usize, count / 65536) + 1);
        var threads: [threads_max]?std.Thread = @splat(null);
        const per: ObjectId = @intCast((@as(usize, count) + n_threads - 1) / n_threads);
        for (1..n_threads) |i| {
            const lo: ObjectId = @intCast(@min(@as(usize, count), i * per));
            const hi: ObjectId = @intCast(@min(@as(usize, count), (i + 1) * per));
            threads[i] = std.Thread.spawn(.{}, Ctx.run, .{ &ctx, lo, hi }) catch blk: {
                ctx.run(lo, hi);
                break :blk null;
            };
        }
        ctx.run(0, @min(count, per));
        for (threads[1..n_threads]) |t| if (t) |th| th.join();
        self.memo_active = true;
        self.reused.store(0, .monotonic);
        self.updates.store(0, .monotonic);
        const words = @as(usize, count) / 64 + 1;
        @memset(std.mem.sliceAsBytes(self.updated[0..words]), 0);
        self.updated_log.clearRetainingCapacity();
        self.rev_memo.clearRetainingCapacity();
        self.rev_strings.clearRetainingCapacity();
        self.reclaimed_unresolved.clearRetainingCapacity();
    }

    pub fn dropMemo(self: *Tables, allocator: std.mem.Allocator) void {
        self.memo.deinit();
        self.strings.deinit();
        self.rev_memo.clearAndFree(allocator);
        self.rev_strings.clearAndFree(allocator);
        self.reclaimed_unresolved.clearAndFree(allocator);
        self.clearAllSettled();
        self.settled_words.clearAndFree(allocator);
        self.suspect_mask.store(0, .release);
        self.memo_active = false;
        self.in_place.store(false, .release);
        self.updated_log.clearAndFree(allocator);
    }

    pub fn deinit(self: *Tables, allocator: std.mem.Allocator) void {
        unmap(Footprint, self.footprints);
        unmap(Saved, self.saved);
        unmap(u32, self.gens);
        unmap(EdgeRef, self.edge_refs);
        unmap(u64, self.names);
        unmap(u64, self.sigs);
        unmap(u64, self.settled_bits);
        unmap(std.atomic.Value(u64), self.updated);
        unmap(u32, self.levels);
        self.entry_levels.deinit(allocator);
        self.updated_log.deinit(allocator);
        self.memo.deinit();
        self.strings.deinit();
        self.rev_memo.deinit(allocator);
        self.rev_strings.deinit(allocator);
        self.reclaimed_unresolved.deinit(allocator);
        self.settled_words.deinit(allocator);
        self.edges.deinit(allocator);
        self.* = undefined;
    }

    /// Record `edges` as thunk `id`'s dependencies (replacing earlier ones).
    /// `tlab` is the publishing worker's own edge buffer (lock-free); null
    /// reserves under the store's lock.
    pub fn setEdges(self: *Tables, allocator: std.mem.Allocator, id: ObjectId, edges_in: []Edge, tlab: ?*EdgeStore.Tlab) !void {
        const edges = dedupConsecutive(edges_in);
        if (edges.len == 0) {
            self.edge_refs[id] = .{};
            return;
        }
        const range = if (tlab) |t| try self.edges.reserveLocal(allocator, t, @intCast(edges.len)) else blk: {
            self.edges_mu.lock();
            defer self.edges_mu.unlock();
            break :blk try self.edges.reserve(allocator, @intCast(edges.len));
        };
        @memcpy(self.edges.sliceMut(range), edges);
        self.edge_refs[id] = .{ .start = EdgeStore.globalIdOf(range.segment, range.offset), .len = range.len };
    }

    /// Thunk `id`'s recorded dependency edges.
    pub fn edgesOf(self: *const Tables, id: ObjectId) []const Edge {
        const ref = self.edge_refs[id];
        if (ref.len == 0) return &.{};
        const loc = EdgeStore.locationOf(ref.start);
        return self.edges.slice(.{ .segment = loc.segment, .offset = loc.offset, .len = ref.len });
    }

    /// The level of a computation that read `edges` (see `levels`).
    pub fn levelOf(self: *Tables, edges: []const Edge) u32 {
        var level: u32 = 0;
        for (edges) |edge| switch (decodeEdge(edge)) {
            .thunk => |dep| level = @max(level, self.levels[dep.id]),
            .import => |index| level = @max(level, self.entryLevel(index)),
            .input => {},
        };
        return level +| 1;
    }

    pub fn entryLevel(self: *Tables, index: u32) u32 {
        self.entry_levels_mu.lock();
        defer self.entry_levels_mu.unlock();
        return if (index < self.entry_levels.items.len) self.entry_levels.items[index] else 0;
    }

    pub fn setEntryLevel(self: *Tables, allocator: std.mem.Allocator, index: u32, level: u32) !void {
        self.entry_levels_mu.lock();
        defer self.entry_levels_mu.unlock();
        if (index >= self.entry_levels.items.len) try self.entry_levels.appendNTimes(allocator, 0, index + 1 - self.entry_levels.items.len);
        self.entry_levels.items[index] = level;
    }

    /// The GC freed the thunk in slot `id`.
    pub inline fn noteFreed(self: *Tables, id: ObjectId) void {
        // The slot may be reused by a thunk that never retains a target: a
        // stale record would be traced (and its range freed) under the new
        // occupant's target kind.
        self.saved[id].valid = false;
        self.gens[id] +%= 1;
        self.edge_refs[id] = .{};
        self.footprints[id] = 0;
        self.clearSettled(id);
        clearBit(self.updated, id);
    }

    pub inline fn footprint(self: *const Tables, id: ObjectId) Footprint {
        return self.footprints[id];
    }

    pub inline fn setFootprint(self: *Tables, id: ObjectId, fp: Footprint) void {
        self.footprints[id] = fp;
    }
};

/// The reverse dependency graph of one revision (built when it opens): for
/// every node, the nodes whose recorded edges read it. Nodes are keyed in
/// one space: thunk slots `[0, thunks)`, then import entries, then inputs.
/// Sources (readers) are thunks and entries. A key whose slot the GC
/// recycles since names some other node, which at worst is recomputed for
/// nothing.
pub const Reverse = struct {
    thunks: u32 = 0,
    entries: u32 = 0,
    inputs: u32 = 0,
    offsets: []u32 = &.{},
    sources: []u32 = &.{},
    /// Each thunk source's slot generation at build time: the GC may free
    /// and recycle the slot meanwhile.
    source_gens: []u32 = &.{},

    pub fn entryKey(self: *const Reverse, index: u32) u32 {
        return self.thunks + index;
    }
    pub fn inputKey(self: *const Reverse, index: u32) u32 {
        return self.thunks + self.entries + index;
    }

    /// The readers of node `key` (and, in `readerGens`, their generations).
    pub fn readers(self: *const Reverse, key: u32) []const u32 {
        if (key + 1 >= self.offsets.len) return &.{};
        return self.sources[self.offsets[key]..self.offsets[key + 1]];
    }

    pub fn readerGens(self: *const Reverse, key: u32) []const u32 {
        if (key + 1 >= self.offsets.len) return &.{};
        return self.source_gens[self.offsets[key]..self.offsets[key + 1]];
    }

    fn targetKey(self: *const Reverse, tables: *const Tables, edge: Edge) ?u32 {
        return switch (decodeEdge(edge)) {
            .thunk => |dep| if (dep.id < self.thunks and tables.gens[dep.id] & edge_gen_mask == dep.gen) dep.id else null,
            .import => |index| if (index < self.entries) self.thunks + index else null,
            .input => |index| if (index < self.inputs) self.thunks + self.entries + index else null,
        };
    }

    /// Index the edges of thunks `[0, thunks)` and of `entry_edges` (entry
    /// `e`'s edges at `entry_edges[e]`). Parallel over thunk ranges (the
    /// graph has tens of millions of edges); a run's order is arbitrary.
    pub fn build(allocator: std.mem.Allocator, tables: *const Tables, thunks: u32, entry_edges: []const []const Edge, inputs: u32) !Reverse {
        var self: Reverse = .{ .thunks = thunks, .entries = @intCast(entry_edges.len), .inputs = inputs };
        const keys = @as(usize, thunks) + entry_edges.len + inputs;
        const offsets = try allocator.alloc(u32, keys + 1);
        errdefer allocator.free(offsets);
        @memset(offsets, 0);
        self.offsets = offsets;
        const counts: []std.atomic.Value(u32) = @ptrCast(offsets);

        const Pass = struct {
            rev: *const Reverse,
            tables: *const Tables,
            counts: []std.atomic.Value(u32),
            sources: []u32 = &.{},
            gens: []u32 = &.{},
            fn count(ctx: *const @This(), lo: u32, hi: u32) void {
                var id = lo;
                while (id < hi) : (id += 1) for (ctx.tables.edgesOf(id)) |edge| if (ctx.rev.targetKey(ctx.tables, edge)) |k| {
                    _ = ctx.counts[k + 1].fetchAdd(1, .monotonic);
                };
            }
            fn fill(ctx: *const @This(), lo: u32, hi: u32) void {
                var id = lo;
                while (id < hi) : (id += 1) for (ctx.tables.edgesOf(id)) |edge| if (ctx.rev.targetKey(ctx.tables, edge)) |k| {
                    const at = ctx.counts[k + 1].fetchSub(1, .monotonic) - 1;
                    ctx.sources[at] = id;
                    ctx.gens[at] = @intCast(ctx.tables.gens[id] & edge_gen_mask);
                };
            }
        };
        var ctx: Pass = .{ .rev = &self, .tables = tables, .counts = counts };
        parallelRanges(thunks, &ctx, Pass.count);
        for (entry_edges) |edges| for (edges) |edge| if (self.targetKey(tables, edge)) |k| {
            offsets[k + 1] += 1;
        };
        var total: u32 = 0;
        for (offsets) |*o| {
            total += o.*;
            o.* = total;
        }
        const sources = try allocator.alloc(u32, total);
        self.sources = sources;
        ctx.sources = sources;
        const gens = try allocator.alloc(u32, total);
        self.source_gens = gens;
        ctx.gens = gens;
        // Fill each run from its end, so `offsets[k + 1]` ends at run k's
        // start; then shift into CSR form.
        for (entry_edges, 0..) |edges, e| for (edges) |edge| if (self.targetKey(tables, edge)) |k| {
            offsets[k + 1] -= 1;
            sources[offsets[k + 1]] = thunks + @as(u32, @intCast(e));
            gens[offsets[k + 1]] = 0;
        };
        parallelRanges(thunks, &ctx, Pass.fill);
        var i: usize = 0;
        while (i < keys) : (i += 1) offsets[i] = offsets[i + 1];
        offsets[keys] = total;
        return self;
    }

    pub fn deinit(self: *Reverse, allocator: std.mem.Allocator) void {
        allocator.free(self.offsets);
        allocator.free(self.sources);
        allocator.free(self.source_gens);
        self.* = .{};
    }
};

/// Run `func(ctx, lo, hi)` over `[0, n)` split across threads.
pub fn parallelRanges(n: u32, ctx: anytype, comptime func: anytype) void {
    const threads_max = 32;
    const want: usize = @min(threads_max, @max(1, std.Thread.getCpuCount() catch 1), @as(usize, n / 65536) + 1);
    var threads: [threads_max]?std.Thread = @splat(null);
    const per: u32 = @intCast((@as(usize, n) + want - 1) / want);
    for (1..want) |i| {
        const lo: u32 = @intCast(@min(@as(usize, n), i * per));
        const hi: u32 = @intCast(@min(@as(usize, n), (i + 1) * @as(usize, per)));
        threads[i] = std.Thread.spawn(.{}, func, .{ ctx, lo, hi }) catch blk: {
            func(ctx, lo, hi);
            break :blk null;
        };
    }
    func(ctx, 0, @min(n, per));
    for (threads[1..want]) |t| if (t) |th| th.join();
}

/// Open-addressing u64 -> object index, filled concurrently by
/// `Tables.buildMemo` and read-only after. Keys are hashes already (names,
/// signatures; never 0), so their low bits pick the slot. A key inserted
/// twice (two live objects of one name) keeps the lowest id, whatever the
/// insertion order. Backed by lazily-zeroed mappings: an empty slot is 0.
pub const Index = struct {
    keys: []std.atomic.Value(u64) = &.{},
    /// `~id` of the slot's object (0: being inserted).
    vals: []std.atomic.Value(u32) = &.{},
    mask: usize = 0,

    pub fn init(capacity: usize) !Index {
        const size = std.math.ceilPowerOfTwo(usize, @max(capacity * 2, 64)) catch return error.OutOfMemory;
        // Populated up front: the parallel fill touches every page at once,
        // and concurrent first-touch faults serialize in the kernel.
        const keys = try mapPopulated(std.atomic.Value(u64), size);
        errdefer unmap(std.atomic.Value(u64), keys);
        const vals = try mapPopulated(std.atomic.Value(u32), size);
        return .{ .keys = keys, .vals = vals, .mask = size - 1 };
    }

    pub fn deinit(self: *Index) void {
        if (self.keys.len != 0) {
            unmap(std.atomic.Value(u64), self.keys);
            unmap(std.atomic.Value(u32), self.vals);
        }
        self.* = .{};
    }

    pub fn insert(self: *Index, key: u64, id: ObjectId) void {
        var i: usize = @truncate(key & self.mask);
        while (true) : (i = (i + 1) & self.mask) {
            const k = self.keys[i].load(.monotonic);
            if (k == 0) {
                if (self.keys[i].cmpxchgStrong(0, key, .monotonic, .monotonic)) |seen| {
                    if (seen != key) continue;
                }
            } else if (k != key) continue;
            _ = self.vals[i].fetchMax(~id, .monotonic);
            return;
        }
    }

    pub fn get(self: *const Index, key: u64) ?ObjectId {
        if (self.keys.len == 0) return null;
        var i: usize = @truncate(key & self.mask);
        while (true) : (i = (i + 1) & self.mask) {
            const k = self.keys[i].load(.monotonic);
            if (k == key) return ~self.vals[i].load(.monotonic);
            if (k == 0) return null;
        }
    }
};

fn mapZeroed(comptime T: type, count: usize) ![]T {
    const bytes = std.mem.alignForward(usize, count * @sizeOf(T), std.heap.page_size_min);
    const mem = try std.posix.mmap(
        null,
        bytes,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
        -1,
        0,
    );
    const ptr: [*]T = @ptrCast(@alignCast(mem.ptr));
    return ptr[0..count];
}

fn mapPopulated(comptime T: type, count: usize) ![]T {
    const bytes = std.mem.alignForward(usize, count * @sizeOf(T), std.heap.page_size_min);
    const mem = try std.posix.mmap(
        null,
        bytes,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .POPULATE = true },
        -1,
        0,
    );
    const ptr: [*]T = @ptrCast(@alignCast(mem.ptr));
    return ptr[0..count];
}

fn unmap(comptime T: type, slice: []T) void {
    const bytes = std.mem.alignForward(usize, slice.len * @sizeOf(T), std.heap.page_size_min);
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(slice.ptr));
    std.posix.munmap(ptr[0..bytes]);
}

test "edges round-trip their encoding" {
    const t = decodeEdge(thunkEdge(12345, 7));
    try std.testing.expectEqual(@as(ObjectId, 12345), t.thunk.id);
    try std.testing.expectEqual(@as(u32, 7), t.thunk.gen);
    try std.testing.expectEqual(@as(u32, 9), decodeEdge(inputEdge(9)).input);
    try std.testing.expectEqual(@as(u32, 3), decodeEdge(importEdge(3)).import);
}

test "tables start zeroed" {
    var t = try Tables.init(1 << 20);
    defer t.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(Footprint, 0), t.footprint(12345));
    t.setFootprint(7, 0b101);
    try std.testing.expectEqual(@as(Footprint, 0b101), t.footprint(7));
    try std.testing.expect(!t.saved[7].valid);
}
