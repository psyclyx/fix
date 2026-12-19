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

/// Non-shifting reader key bit for import entries in `Reverse.sources`,
/// `Tables.delta_readers`, and `eval/verify.zig`'s queues. Thunk readers are
/// plain `ObjectId`s (`< entry_key_bit`); import entries are `entry_key_bit | index`.
pub const entry_key_bit: u32 = 0x8000_0000;

pub inline fn thunkReaderKey(id: ObjectId) u32 {
    std.debug.assert(id < entry_key_bit);
    return id;
}

pub inline fn entryReaderKey(index: u32) u32 {
    std.debug.assert(index < entry_key_bit);
    return entry_key_bit | index;
}

pub inline fn isEntryKey(key: u32) bool {
    return (key & entry_key_bit) != 0;
}

pub inline fn entryIndex(key: u32) u32 {
    return key & ~entry_key_bit;
}

/// Target keys for `Tables.delta_readers` (disjoint across thunks, entries, inputs).
pub inline fn deltaThunkTarget(id: ObjectId) u64 {
    return id;
}

pub inline fn deltaEntryTarget(index: u32) u64 {
    return (@as(u64, 1) << 32) | index;
}

pub inline fn deltaInputTarget(index: u32) u64 {
    return (@as(u64, 2) << 32) | index;
}

pub inline fn deltaTargetOfKey(key: u32) u64 {
    return if (isEntryKey(key)) deltaEntryTarget(entryIndex(key)) else deltaThunkTarget(key);
}

/// Sentinel attribute name indicating a whole-value dependency (not key-projected).
pub const whole_edge_name: types.InternId = std.math.maxInt(types.InternId);

/// One dependency edge of a computation: something whose value it read.
/// Thunks are named by slot and slot generation (a recycled slot is a
/// different node); inputs and import entries by their engine index.
/// A `.thunk` edge may be immediately followed by an `.attr_proj` modifier word
/// naming the single attribute key projected from that thunk's attrset value
/// (keeping the preceding `.thunk` word intact so GC dependency walkers trace
/// the target thunk without needing to know about projections).
pub const Edge = u64;

pub const EdgeTarget = union(enum) {
    thunk: struct { id: ObjectId, gen: u32 },
    input: u32,
    import: u32,
    attr_proj: types.InternId,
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
pub fn attrProjEdge(name_id: types.InternId) Edge {
    std.debug.assert(name_id != whole_edge_name);
    return (@as(u64, 3) << edge_kind_shift) | name_id;
}
pub fn decodeEdge(edge: Edge) EdgeTarget {
    return switch (edge >> edge_kind_shift) {
        0 => .{ .thunk = .{ .id = @truncate(edge), .gen = @intCast((edge >> 32) & edge_gen_mask) } },
        1 => .{ .input = @truncate(edge) },
        2 => .{ .import = @truncate(edge) },
        else => .{ .attr_proj = @truncate(edge) },
    };
}

/// One logical dependency unit decoded from an `Edge` slice: the base edge
/// plus an optional projected attribute name (`whole_edge_name` for whole reads).
pub const EdgeEntry = struct {
    edge: Edge,
    proj_name: types.InternId,
    next_index: usize,
};

pub inline fn readEdgeAt(edges: []const Edge, index: usize) EdgeEntry {
    const edge = edges[index];
    if (index + 1 < edges.len) {
        switch (decodeEdge(edges[index + 1])) {
            .attr_proj => |name_id| return .{
                .edge = edge,
                .proj_name = name_id,
                .next_index = index + 2,
            },
            else => {},
        }
    }
    return .{ .edge = edge, .proj_name = whole_edge_name, .next_index = index + 1 };
}

/// Drop immediately repeated logical edges (a body reading one thunk or
/// `(thunk, attr)` projection in a loop), in place; returns the kept prefix.
/// Preserves distinct whole-value vs key-projected reads of the same thunk.
pub fn dedupConsecutive(edges: []Edge) []Edge {
    if (edges.len < 2) return edges;
    var read_i: usize = 0;
    var write_i: usize = 0;
    var have_prev = false;
    var prev_edge: Edge = 0;
    var prev_proj: types.InternId = whole_edge_name;
    while (read_i < edges.len) {
        if (decodeEdge(edges[read_i]) == .attr_proj) {
            read_i += 1;
            continue;
        }
        const entry = readEdgeAt(edges, read_i);
        read_i = entry.next_index;
        if (have_prev and entry.edge == prev_edge and entry.proj_name == prev_proj) continue;
        edges[write_i] = entry.edge;
        write_i += 1;
        if (entry.proj_name != whole_edge_name) {
            edges[write_i] = attrProjEdge(entry.proj_name);
            write_i += 1;
        }
        have_prev = true;
        prev_edge = entry.edge;
        prev_proj = entry.proj_name;
    }
    return edges[0..write_i];
}

/// A thunk's recorded edges: `len` entries from global id `start` of the
/// edge store.
pub const EdgeRef = extern struct { start: u32 = 0, len: u32 = 0 };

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
            .apply1 => std.mem.doNotOptimizeAway(self.target.apply1),
            .apply2 => std.mem.doNotOptimizeAway(self.target.apply2),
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
/// Most recent thunk→attrset force in the active bytecode frame, used by
/// `expr/vm/access.zig` to refine a just-recorded whole-thunk edge into a
/// key-projected edge when an op like `up_get; attr_has_path` or
/// `up_get; thunk(def); attr_get_path_or` forced the attrset immediately
/// before projecting one attribute from it. Stored inside `Naming` so it is
/// fiber-local and automatically scoped per `IncFrame`.
pub const LastForcedAttrs = struct {
    attrs_id: ObjectId = std.math.maxInt(ObjectId),
    thunk_id: ObjectId = 0,
    edge_pos: u32 = 0,
    frame_depth: u32 = 0,
    call_depth: u32 = 0,
    chunk_id: types.ChunkId = 0,
    native_depth: u32 = 0,
};

pub const Naming = struct {
    name: u64 = 0,
    /// Open-addressed inline table of `(tag40 << 24) | count24` tracking exact
    /// per-`code` instantiation counts for the first 26 distinct `code`s in
    /// this scope (1-in-2^40 false collision rate). Prevents a newly compiled
    /// chunk id in an edited file from colliding mod 32 with an unchanged
    /// callee's chunk id and shifting its nominal names.
    slots: [32]u64 = [_]u64{0} ** 32,
    /// Fallback buckets for scopes that instantiate more than 26 distinct
    /// `code`s, keeping those loops isolated from the inline table.
    overflow: [16]u32 = [_]u32{0} ** 16,
    used: u8 = 0,
    /// Whether this computation may update the previous revision's objects
    /// in place (Adapton's nominal update; see `Tables.in_place`). A
    /// speculative computation never does: it only reuses exact matches.
    update: bool = false,
    last_forced_attrs: LastForcedAttrs = .{},
    /// Last consecutive non-attr thunk edge recorded in this scope, used to
    /// collapse tight recursive re-reads of the same resolved cell (e.g. `fib`)
    /// without losing edges across nested `IncFrame` scopes.
    last_dedup_edge: ?Edge = null,

    const inline_limit: u8 = 26;
    const count_mask: u64 = 0xFF_FFFF;

    /// Scope this naming state to the computation named `name`.
    pub fn scoped(name: u64, update: bool) Naming {
        return .{ .name = name, .update = update };
    }

    /// The name of the next object instantiating `code`, or 0.
    /// Places repeated instantiations of the same `(creator, code)` at stride 4
    /// in `Index.slots` (128 items per 4 KB page) so loops like `map`/`genList`
    /// probe contiguous memo pages without piling unrelated `code`s onto one
    /// bucket (e.g. a large attrset with thousands of distinct bindings) or
    /// forming dense linear-probe clusters. High 32 bits carry a full avalanche
    /// tag with bit 63 set so names and 32-bit Index tags are always non-zero.
    pub inline fn next(self: *Naming, code: u64) u64 {
        if (self.name == 0) return 0;
        const h_code = mix(self.name ^ 0x9e3779b97f4a7c15, code);
        const raw_tag: u64 = h_code >> 24;
        const shifted_tag: u64 = (if (raw_tag == 0) 1 else raw_tag) << 24;
        var pos: usize = @as(usize, @truncate(h_code)) & 31;
        var idx: u32 = undefined;
        while (true) : (pos = (pos + 1) & 31) {
            const s = self.slots[pos];
            if (s == 0) {
                if (self.used < inline_limit) {
                    self.slots[pos] = shifted_tag | 1;
                    self.used += 1;
                    idx = 0;
                } else {
                    const ob = &self.overflow[@as(usize, @truncate(h_code)) & 15];
                    idx = ob.*;
                    ob.* +%= 1;
                }
                break;
            }
            if ((s & ~count_mask) == shifted_tag) {
                idx = @truncate(s & count_mask);
                self.slots[pos] = shifted_tag | ((idx +% 1) & count_mask);
                break;
            }
        }
        const low32: u32 = @as(u32, @truncate(h_code)) +% (idx *% 4);
        const high32: u32 = @truncate(mix(h_code, idx) >> 32);
        return ((@as(u64, high32) << 32) | low32) | (@as(u64, 1) << 63);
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

/// One reverse-graph reader entry in `Tables.delta_readers`: reader key,
/// reader generation, and optional projected attribute name (`whole_edge_name`
/// for whole-value reads).
pub const DeltaReader = struct {
    id: ObjectId,
    gen: u32,
    proj_name: types.InternId = whole_edge_name,
};

pub const Tables = struct {
    footprints: []Footprint,
    saved: []Saved,
    /// Per object slot: its name and content signature (0: none; `Naming`).
    names: []u64,
    sigs: []u64,
    /// Name -> object of the previous revision, built when a revision opens
    /// (`buildMemo`) or loaded from a heap image, and kept alive across
    /// revisions (`prepareMemoFast` / `deactivateMemo`); read-only while
    /// `memo_active` is true.
    memo: Index = .{},
    /// Content-addressed heap strings of the previous revision (a string has
    /// no identity Nix can observe): signature -> object.
    strings: Index = .{},
    memo_built: bool = false,
    /// When true (loaded from a base heap image), incremental memo/string
    /// updates go into `delta_memo` / `delta_strings` instead of mutating
    /// the `MAP_PRIVATE` base index tables (avoiding thousands of COW faults
    /// and enabling compact delta saves).
    memo_overlay_mode: bool = false,
    memo_gc_epoch: u64 = 0,
    memo_count: ObjectId = 0,
    delta_memo: std.AutoHashMapUnmanaged(u64, ObjectId) = .empty,
    delta_strings: std.AutoHashMapUnmanaged(u64, ObjectId) = .empty,
    /// Newly named/string object slots created since `memo`/`strings` were last
    /// refreshed (only recorded once `memo_built == true`). Applied in place
    /// when the next revision opens if no GC ran and load stays <= 70%.
    pending_memo_ids: std.ArrayListUnmanaged(ObjectId) = .empty,
    pending_memo_mu: @import("base").sync.SpinMutex = .{},
    pending_memo_overflow: bool = false,
    /// Persistent reverse dependency graph of the base snapshot, plus a delta
    /// map for edges added/changed in subsequent revisions without a GC.
    base_reverse: Reverse = .{},
    base_reverse_valid: bool = false,
    base_reverse_gc_epoch: u64 = 0,
    base_reverse_thunks: u32 = 0,
    base_reverse_entries: u32 = 0,
    /// Base reader keys (`< base_reverse.thunks` / `< base_reverse.entries`)
    /// whose edge lists have been replaced or cleared since `base_reverse` was
    /// built. Callers iterating `base_reverse` skip these keys because their
    /// current edges live exclusively in `delta_readers`.
    stale_base_readers: std.AutoHashMapUnmanaged(u32, void) = .empty,
    dirty_edge_thunks: std.ArrayListUnmanaged(ObjectId) = .empty,
    dirty_edges_mu: @import("base").sync.SpinMutex = .{},
    dirty_edge_overflow: bool = false,
    delta_readers: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(DeltaReader)) = .empty,
    delta_edge_count: usize = 0,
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
    /// Atomic because parallel minor GC sweep clears recycled slots' bits via
    /// `noteFreed` -> `clearSettled` concurrently across sweep threads.
    settled_bits: []std.atomic.Value(u64),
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
        const settled_bits = try mapZeroed(std.atomic.Value(u64), words);
        errdefer unmap(std.atomic.Value(u64), settled_bits);
        const updated = try mapZeroed(std.atomic.Value(u64), words);
        errdefer unmap(std.atomic.Value(u64), updated);
        const levels = try mapZeroed(u32, max_slots);
        return .{ .footprints = footprints, .saved = saved, .gens = gens, .edge_refs = edge_refs, .names = names, .sigs = sigs, .settled_bits = settled_bits, .updated = updated, .levels = levels };
    }

    /// Overlay the prefix `[0, count)` of a page-aligned `Tables` slice with
    /// a `MAP_PRIVATE | MAP_FIXED` file mapping from `fd` at `file_offset`.
    pub fn mapSliceFromFile(comptime T: type, dst: []T, fd: std.posix.fd_t, file_offset: u64, file_size: usize, count: usize) !void {
        if (count == 0) return;
        if (count > dst.len) return error.InvalidMapping;
        const map_len = std.mem.alignForward(usize, count * @sizeOf(T), std.heap.page_size_min);
        if (file_offset % std.heap.page_size_min != 0 or file_offset + map_len > file_size)
            return error.InvalidMapping;
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(dst.ptr));
        _ = std.posix.mmap(
            ptr,
            map_len,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .FIXED = true },
            fd,
            @intCast(file_offset),
        ) catch return error.OutOfMemory;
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
        return testBit(self.settled_bits, id);
    }

    pub inline fn markSettled(self: *Tables, allocator: std.mem.Allocator, id: ObjectId) void {
        const w: u32 = id >> 6;
        const mask = @as(u64, 1) << @as(u6, @truncate(id));
        if (self.settled_bits[w].fetchOr(mask, .monotonic) == 0) {
            self.settled_words.append(allocator, w) catch @panic("incremental: settled words exhausted");
        }
    }

    pub inline fn clearSettled(self: *Tables, id: ObjectId) void {
        clearBit(self.settled_bits, id);
    }

    pub fn clearAllSettled(self: *Tables) void {
        for (self.settled_words.items) |w| self.settled_bits[w].store(0, .monotonic);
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

    const max_pending_memo_ids: usize = 250_000;
    const max_delta_memo_entries: usize = 250_000;
    const max_delta_dirty_thunks: usize = 250_000;
    const max_delta_edges: usize = 250_000;

    fn recordPendingMemo(self: *Tables, allocator: std.mem.Allocator, id: ObjectId) void {
        if (self.pending_memo_overflow) return;
        self.pending_memo_mu.lock();
        defer self.pending_memo_mu.unlock();
        if (self.pending_memo_overflow) return;
        if (self.pending_memo_ids.items.len >= max_pending_memo_ids) {
            self.pending_memo_overflow = true;
            self.pending_memo_ids.clearRetainingCapacity();
            return;
        }
        self.pending_memo_ids.append(allocator, id) catch {
            self.pending_memo_overflow = true;
            self.pending_memo_ids.clearRetainingCapacity();
        };
    }

    /// The previous revision's (or this revision's) object named `name` (any content).
    pub inline fn lookupName(self: *const Tables, name: u64, allow_rev: bool) ?ObjectId {
        if (!self.memo_active or name == 0) return null;
        if (allow_rev and self.in_place.load(.acquire)) {
            if (self.rev_memo.get(name)) |id| {
                if (self.names[id] == name) return id;
            }
        }
        if (self.delta_memo.count() != 0) {
            if (self.delta_memo.get(name)) |id| {
                if (self.names[id] == name) return id;
            }
        }
        return self.memo.get(name, self.names);
    }

    /// Record a freshly created object in the per-revision overlay (only while
    /// single-threaded `in_place` verification is active on the verifying fiber)
    /// and in the pending memo update log once `memo_built` is active.
    pub inline fn noteRevObject(self: *Tables, allocator: std.mem.Allocator, name: u64, id: ObjectId, allow_rev: bool) void {
        if (name == 0) return;
        if (allow_rev and self.in_place.load(.acquire)) {
            self.rev_memo.put(allocator, name, id) catch {};
        }
        if (self.memo_built) self.recordPendingMemo(allocator, id);
    }

    pub inline fn noteRevString(self: *Tables, allocator: std.mem.Allocator, sig: u64, id: ObjectId, allow_rev: bool) void {
        if (sig == 0) return;
        if (allow_rev and self.in_place.load(.acquire)) {
            self.rev_strings.put(allocator, sig, id) catch {};
        }
        if (self.memo_built) self.recordPendingMemo(allocator, id);
    }

    /// A recycled slot must not answer to its previous occupant.
    pub inline fn clearName(self: *Tables, id: ObjectId) void {
        self.names[id] = 0;
        self.sigs[id] = 0;
    }

    /// Whether `id` is the previous revision's (or this revision's) object of its name.
    pub inline fn isMemoized(self: *const Tables, id: ObjectId, allow_rev: bool) bool {
        const name = self.names[id];
        if (!self.memo_active or name == 0) return false;
        if (allow_rev and self.in_place.load(.acquire)) {
            if (self.rev_memo.get(name) == id) return true;
        }
        if (self.delta_memo.count() != 0) {
            if (self.delta_memo.get(name)) |did| return did == id;
        }
        return self.memo.get(name, self.names) == id;
    }

    /// The previous revision's (or this revision's) object named `name`, if its signature is `sig`.
    pub inline fn lookup(self: *const Tables, name: u64, sig: u64, allow_rev: bool) ?ObjectId {
        if (!self.memo_active or name == 0) return null;
        if (allow_rev and self.in_place.load(.acquire)) {
            if (self.rev_memo.get(name)) |id| {
                if (self.names[id] == name and self.sigs[id] == sig) return id;
            }
        }
        if (self.delta_memo.count() != 0) {
            if (self.delta_memo.get(name)) |id| {
                if (self.names[id] == name) {
                    return if (self.sigs[id] == sig) id else null;
                }
            }
        }
        const id = self.memo.get(name, self.names) orelse return null;
        if (self.sigs[id] != sig) return null;
        return id;
    }

    /// The previous revision's (or this revision's) heap string with content signature `sig`.
    pub inline fn lookupString(self: *const Tables, sig: u64, allow_rev: bool) ?ObjectId {
        if (!self.memo_active) return null;
        if (allow_rev and self.in_place.load(.acquire)) {
            if (self.rev_strings.get(sig)) |id| {
                if (self.names[id] == 0 and self.sigs[id] == sig) return id;
            }
        }
        if (self.delta_strings.count() != 0) {
            if (self.delta_strings.get(sig)) |id| {
                if (self.names[id] == 0 and self.sigs[id] == sig) return id;
            }
        }
        const id = self.strings.get(sig, self.sigs) orelse return null;
        if (self.names[id] != 0) return null;
        return id;
    }

    fn applyPendingToOverlay(self: *Tables, allocator: std.mem.Allocator, count: ObjectId, gc_collections: u64) bool {
        if (!self.memo_built or gc_collections != self.memo_gc_epoch or self.pending_memo_overflow) return false;
        var added_named: usize = 0;
        var added_strings: usize = 0;
        for (self.pending_memo_ids.items) |id| {
            if (id >= count or self.sigs[id] == 0) continue;
            if (self.names[id] != 0) added_named += 1 else added_strings += 1;
        }
        if (self.delta_memo.count() + self.delta_strings.count() + added_named + added_strings > max_delta_memo_entries)
            return false;
        if (added_named != 0) {
            self.delta_memo.ensureUnusedCapacity(allocator, @intCast(added_named)) catch return false;
        }
        if (added_strings != 0) {
            self.delta_strings.ensureUnusedCapacity(allocator, @intCast(added_strings)) catch return false;
        }
        for (self.pending_memo_ids.items) |id| {
            if (id >= count or self.sigs[id] == 0) continue;
            if (self.names[id] != 0) {
                self.delta_memo.putAssumeCapacity(self.names[id], id);
            } else {
                self.delta_strings.putAssumeCapacity(self.sigs[id], id);
            }
        }
        self.pending_memo_ids.clearRetainingCapacity();
        self.memo_count = count;
        return true;
    }

    fn applyPendingMemo(self: *Tables, allocator: std.mem.Allocator, count: ObjectId, gc_collections: u64) bool {
        if (self.memo_overlay_mode) return self.applyPendingToOverlay(allocator, count, gc_collections);
        if (!self.memo_built or gc_collections != self.memo_gc_epoch or self.pending_memo_overflow) return false;
        var added_named: usize = 0;
        var added_strings: usize = 0;
        for (self.pending_memo_ids.items) |id| {
            if (id >= count or self.sigs[id] == 0) continue;
            if (self.names[id] != 0) added_named += 1 else added_strings += 1;
        }
        const memo_fits = added_named == 0 or (self.memo.slots.len != 0 and (self.memo.count + added_named) * 10 <= self.memo.slots.len * 7);
        const strings_fits = added_strings == 0 or (self.strings.slots.len != 0 and (self.strings.count + added_strings) * 10 <= self.strings.slots.len * 7);
        if (!memo_fits or !strings_fits) return false;

        for (self.pending_memo_ids.items) |id| {
            if (id >= count or self.sigs[id] == 0) continue;
            if (self.names[id] != 0) {
                if (self.memo.upsert(self.names[id], id, self.names)) self.memo.count += 1;
            } else {
                if (self.strings.upsert(self.sigs[id], id, self.sigs)) self.strings.count += 1;
            }
        }
        self.pending_memo_ids.clearRetainingCapacity();
        self.memo_count = count;
        return true;
    }

    /// Flush newly created objects into `delta_memo` / `delta_strings` without
    /// mutating the `MAP_PRIVATE` base index tables (used by delta image saves).
    pub fn flushDeltaMemoForSave(self: *Tables, allocator: std.mem.Allocator, count: ObjectId, gc_collections: u64) bool {
        return self.applyPendingToOverlay(allocator, count, gc_collections);
    }

    /// Bring persisted `memo` and `strings` up to date for a full base image
    /// save when no GC ran since the table was built/loaded and all overlay +
    /// newly created objects fit under the 70% load cap. Avoids rebuilding the
    /// full index and preserves `upsert` (latest-id) semantics across revisions.
    pub fn syncMemoForSave(self: *Tables, count: ObjectId, gc_collections: u64) bool {
        if (!self.memo_built or gc_collections != self.memo_gc_epoch or self.pending_memo_overflow) return false;
        var added_named: usize = self.delta_memo.count();
        var added_strings: usize = self.delta_strings.count();
        for (self.pending_memo_ids.items) |id| {
            if (id >= count or self.sigs[id] == 0) continue;
            if (self.names[id] != 0) added_named += 1 else added_strings += 1;
        }
        const memo_fits = added_named == 0 or (self.memo.slots.len != 0 and (self.memo.count + added_named) * 10 <= self.memo.slots.len * 7);
        const strings_fits = added_strings == 0 or (self.strings.slots.len != 0 and (self.strings.count + added_strings) * 10 <= self.strings.slots.len * 7);
        if (!memo_fits or !strings_fits) return false;

        if (self.delta_memo.count() != 0) {
            var it = self.delta_memo.iterator();
            while (it.next()) |kv| {
                const id = kv.value_ptr.*;
                if (id >= count or self.sigs[id] == 0 or self.names[id] != kv.key_ptr.*) continue;
                if (self.memo.upsert(kv.key_ptr.*, id, self.names)) self.memo.count += 1;
            }
            self.delta_memo.clearRetainingCapacity();
        }
        if (self.delta_strings.count() != 0) {
            var it = self.delta_strings.iterator();
            while (it.next()) |kv| {
                const id = kv.value_ptr.*;
                if (id >= count or self.names[id] != 0 or self.sigs[id] != kv.key_ptr.*) continue;
                if (self.strings.upsert(kv.key_ptr.*, id, self.sigs)) self.strings.count += 1;
            }
            self.delta_strings.clearRetainingCapacity();
        }
        for (self.pending_memo_ids.items) |id| {
            if (id >= count or self.sigs[id] == 0) continue;
            if (self.names[id] != 0) {
                if (self.memo.upsert(self.names[id], id, self.names)) self.memo.count += 1;
            } else {
                if (self.strings.upsert(self.sigs[id], id, self.sigs)) self.strings.count += 1;
            }
        }
        self.pending_memo_ids.clearRetainingCapacity();
        self.memo_count = count;
        return true;
    }

    /// Fast path for opening a revision's memo index without computing
    /// `freeObjectBits` or scanning the heap: valid whenever `memo` is already
    /// built (from a previous revision or a loaded image), no GC ran since, and
    /// all objects created since fit under the cap. Returns false if the caller
    /// should compute `freeObjectBits` and call `buildMemo`.
    pub fn prepareMemoFast(self: *Tables, allocator: std.mem.Allocator, count: ObjectId, gc_collections: u64) bool {
        if (!self.applyPendingMemo(allocator, count, gc_collections)) return false;
        self.memo_active = true;
        self.reused.store(0, .monotonic);
        self.updates.store(0, .monotonic);
        self.updated_log.clearRetainingCapacity();
        self.rev_memo.clearRetainingCapacity();
        self.rev_strings.clearRetainingCapacity();
        self.reclaimed_unresolved.clearRetainingCapacity();
        return true;
    }

    /// Index the live objects in `[0, count)` for this revision's reuse
    /// (in parallel: the heap has millions of named objects).
    pub fn buildMemo(self: *Tables, allocator: std.mem.Allocator, count: ObjectId, gc_collections: u64, free: *const std.DynamicBitSetUnmanaged) !void {
        self.memo.deinit();
        self.strings.deinit();
        self.delta_memo.clearAndFree(allocator);
        self.delta_strings.clearAndFree(allocator);
        const built = try buildIndexes(self.names[0..count], self.sigs[0..count], free);
        self.memo = built.memo;
        self.strings = built.strings;
        self.memo_built = true;
        self.memo_overlay_mode = false;
        self.memo_gc_epoch = gc_collections;
        self.memo_count = count;
        self.pending_memo_ids.clearRetainingCapacity();
        self.pending_memo_overflow = false;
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

    /// End a revision's memo lookup while keeping `memo`, `strings`, and
    /// `base_reverse` alive for the next revision.
    pub fn deactivateMemo(self: *Tables, allocator: std.mem.Allocator) void {
        for (self.updated_log.items) |logged| clearBit(self.updated, logged.id);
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

    pub fn dropMemo(self: *Tables, allocator: std.mem.Allocator) void {
        self.deactivateMemo(allocator);
        self.memo.deinit();
        self.strings.deinit();
        self.delta_memo.clearAndFree(allocator);
        self.delta_strings.clearAndFree(allocator);
        self.memo_built = false;
        self.memo_overlay_mode = false;
        self.memo_count = 0;
        self.pending_memo_ids.clearAndFree(allocator);
        self.pending_memo_overflow = false;
    }

    fn clearDeltaReaders(self: *Tables, allocator: std.mem.Allocator) void {
        var it = self.delta_readers.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        self.delta_readers.clearRetainingCapacity();
        self.delta_edge_count = 0;
    }

    /// Sort and deduplicate every target's reader list in `delta_readers` so
    /// repeated edits to the same computations do not grow `delta_readers`.
    pub fn dedupDeltaReaders(self: *Tables) void {
        var total: usize = 0;
        var it = self.delta_readers.valueIterator();
        while (it.next()) |list| {
            const items = list.items;
            if (items.len > 1) {
                std.mem.sortUnstable(DeltaReader, items, {}, struct {
                    fn lessThan(_: void, a: DeltaReader, b: DeltaReader) bool {
                        if (a.id != b.id) return a.id < b.id;
                        if (a.gen != b.gen) return a.gen < b.gen;
                        return a.proj_name < b.proj_name;
                    }
                }.lessThan);
                var w: usize = 1;
                for (items[1..]) |item| {
                    const prev = items[w - 1];
                    if (item.id != prev.id or item.gen != prev.gen or item.proj_name != prev.proj_name) {
                        items[w] = item;
                        w += 1;
                    }
                }
                list.shrinkRetainingCapacity(w);
            }
            total += list.items.len;
        }
        self.delta_edge_count = total;
    }

    /// Exact incremental maintenance of `stale_base_readers` + `delta_readers`
    /// over an immutable `base_reverse`: every modified base reader is added to
    /// `stale_base_readers` (so its superseded edges in `base_reverse` are
    /// ignored), and whenever any reader already represented in `delta_readers`
    /// changes again, `delta_readers` is rebuilt cleanly from only
    /// `stale_base_readers` plus post-base thunks/entries (typically < 1 ms).
    /// This guarantees `(base_reverse \ stale_base_readers) U delta_readers`
    /// matches a full `Reverse.build()` edge-for-edge with zero stale edges or
    /// phantom cycles.
    fn syncDeltaReverse(
        self: *Tables,
        allocator: std.mem.Allocator,
        thunks: u32,
        entry_edges: []const []const Edge,
        entry_dirty: []bool,
        inputs: u32,
        dedup: bool,
    ) !bool {
        const entries_count: u32 = @intCast(entry_edges.len);
        const old_thunks = self.base_reverse_thunks;
        const old_entries = self.base_reverse_entries;
        var needs_rebuild = false;

        for (self.dirty_edge_thunks.items) |id| {
            if (id >= thunks) continue;
            if (id < self.base_reverse.thunks) {
                const gop = try self.stale_base_readers.getOrPut(allocator, thunkReaderKey(id));
                if (gop.found_existing) needs_rebuild = true;
            } else if (id < old_thunks) {
                needs_rebuild = true;
            }
        }
        for (entry_dirty, 0..) |dirty, e| {
            if (!dirty) continue;
            if (e < self.base_reverse.entries) {
                const gop = try self.stale_base_readers.getOrPut(allocator, entryReaderKey(@intCast(e)));
                if (gop.found_existing) needs_rebuild = true;
            } else if (e < old_entries) {
                needs_rebuild = true;
            }
        }
        if (self.stale_base_readers.count() > max_delta_dirty_thunks) return false;

        if (needs_rebuild) {
            self.clearDeltaReaders(allocator);
            var it = self.stale_base_readers.keyIterator();
            while (it.next()) |key_ptr| {
                const key = key_ptr.*;
                if (isEntryKey(key)) {
                    const e = entryIndex(key);
                    if (e < entries_count and entry_edges[e].len != 0) {
                        try self.addDeltaEdges(allocator, key, 0, entry_edges[e], thunks, entries_count, inputs);
                    }
                } else if (key < thunks) {
                    const edges = self.edgesOf(key);
                    if (edges.len != 0) {
                        try self.addDeltaEdges(allocator, key, @intCast(self.gens[key] & edge_gen_mask), edges, thunks, entries_count, inputs);
                    }
                }
            }
            var id = self.base_reverse.thunks;
            while (id < thunks) : (id += 1) {
                const edges = self.edgesOf(id);
                if (edges.len == 0) continue;
                try self.addDeltaEdges(allocator, thunkReaderKey(id), @intCast(self.gens[id] & edge_gen_mask), edges, thunks, entries_count, inputs);
            }
            var e = self.base_reverse.entries;
            while (e < entries_count) : (e += 1) {
                const edges = entry_edges[e];
                if (edges.len == 0) continue;
                try self.addDeltaEdges(allocator, entryReaderKey(e), 0, edges, thunks, entries_count, inputs);
            }
        } else {
            for (self.dirty_edge_thunks.items) |id| {
                if (id >= thunks) continue;
                const edges = self.edgesOf(id);
                if (edges.len == 0) continue;
                try self.addDeltaEdges(allocator, thunkReaderKey(id), @intCast(self.gens[id] & edge_gen_mask), edges, thunks, entries_count, inputs);
            }
            var id = old_thunks;
            while (id < thunks) : (id += 1) {
                const edges = self.edgesOf(id);
                if (edges.len == 0) continue;
                try self.addDeltaEdges(allocator, thunkReaderKey(id), @intCast(self.gens[id] & edge_gen_mask), edges, thunks, entries_count, inputs);
            }
            for (entry_edges, entry_dirty, 0..) |edges, dirty, e| {
                if (!dirty and e < old_entries) continue;
                if (edges.len == 0) continue;
                try self.addDeltaEdges(allocator, entryReaderKey(@intCast(e)), 0, edges, thunks, entries_count, inputs);
            }
        }

        self.dirty_edge_thunks.clearRetainingCapacity();
        @memset(entry_dirty, false);
        self.base_reverse_thunks = thunks;
        self.base_reverse_entries = entries_count;
        if (dedup or self.delta_edge_count > max_delta_edges) self.dedupDeltaReaders();
        return self.delta_edge_count <= max_delta_edges;
    }

    /// Flush dirty/new edges into `stale_base_readers` + `delta_readers` for a
    /// delta image save and deduplicate. Returns false if compaction is needed.
    pub fn flushDeltaReverseForSave(
        self: *Tables,
        allocator: std.mem.Allocator,
        thunks: u32,
        entry_edges: []const []const Edge,
        entry_dirty: []bool,
        inputs: u32,
        gc_collections: u64,
    ) !bool {
        if (!self.base_reverse_valid or gc_collections != self.base_reverse_gc_epoch or self.dirty_edge_overflow)
            return false;
        return self.syncDeltaReverse(allocator, thunks, entry_edges, entry_dirty, inputs, true);
    }

    fn addDeltaEdges(self: *Tables, allocator: std.mem.Allocator, reader_key: u32, reader_gen: u32, edges: []const Edge, thunks_count: u32, entries_count: u32, inputs_count: u32) !void {
        var i: usize = 0;
        while (i < edges.len) {
            if (decodeEdge(edges[i]) == .attr_proj) {
                i += 1;
                continue;
            }
            const entry = readEdgeAt(edges, i);
            i = entry.next_index;
            const target: u64 = switch (decodeEdge(entry.edge)) {
                .thunk => |dep| blk: {
                    if (dep.id >= thunks_count or (self.gens[dep.id] & edge_gen_mask) != dep.gen) continue;
                    break :blk deltaThunkTarget(dep.id);
                },
                .import => |index| blk: {
                    if (index >= entries_count) continue;
                    break :blk deltaEntryTarget(index);
                },
                .input => |index| blk: {
                    if (index >= inputs_count) continue;
                    break :blk deltaInputTarget(index);
                },
                .attr_proj => continue,
            };
            const gop = try self.delta_readers.getOrPut(allocator, target);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, .{ .id = reader_key, .gen = reader_gen, .proj_name = entry.proj_name });
            self.delta_edge_count += 1;
        }
    }

    /// Ensure `(base_reverse \ stale_base_readers) U delta_readers` covers all
    /// edges of `[0, thunks)`, `entry_edges`, and `[0, inputs)` with zero stale
    /// edges. Updates incrementally when `base_reverse` is valid, no GC ran
    /// since, and the delta has not grown past the compaction threshold;
    /// otherwise runs a full parallel `Reverse.build`.
    pub fn prepareReverse(
        self: *Tables,
        allocator: std.mem.Allocator,
        thunks: u32,
        entry_edges: []const []const Edge,
        entry_dirty: []bool,
        inputs: u32,
        gc_collections: u64,
    ) !void {
        if (self.base_reverse_valid and gc_collections == self.base_reverse_gc_epoch and !self.dirty_edge_overflow and self.delta_edge_count <= max_delta_edges) {
            if (try self.syncDeltaReverse(allocator, thunks, entry_edges, entry_dirty, inputs, false)) return;
        }
        self.base_reverse.deinit(allocator);
        self.stale_base_readers.clearRetainingCapacity();
        self.clearDeltaReaders(allocator);
        self.dirty_edge_thunks.clearRetainingCapacity();
        self.dirty_edge_overflow = false;
        self.base_reverse = try Reverse.build(allocator, self, thunks, entry_edges, inputs, gc_collections != 0, null);
        self.base_reverse_valid = true;
        self.base_reverse_gc_epoch = gc_collections;
        self.base_reverse_thunks = thunks;
        self.base_reverse_entries = @intCast(entry_edges.len);
        @memset(entry_dirty, false);
    }

    pub inline fn isBaseReaderStale(self: *const Tables, reader_key: u32) bool {
        return self.stale_base_readers.count() != 0 and self.stale_base_readers.contains(reader_key);
    }

    pub inline fn deltaReadersOfKey(self: *const Tables, key: u32) []const DeltaReader {
        if (self.delta_edge_count == 0) return &.{};
        return if (self.delta_readers.get(deltaTargetOfKey(key))) |list| list.items else &.{};
    }

    pub inline fn deltaReadersOfInput(self: *const Tables, index: u32) []const DeltaReader {
        if (self.delta_edge_count == 0) return &.{};
        return if (self.delta_readers.get(deltaInputTarget(index))) |list| list.items else &.{};
    }

    pub fn deinit(self: *Tables, allocator: std.mem.Allocator) void {
        unmap(Footprint, self.footprints);
        unmap(Saved, self.saved);
        unmap(u32, self.gens);
        unmap(EdgeRef, self.edge_refs);
        unmap(u64, self.names);
        unmap(u64, self.sigs);
        unmap(std.atomic.Value(u64), self.settled_bits);
        unmap(std.atomic.Value(u64), self.updated);
        unmap(u32, self.levels);
        self.entry_levels.deinit(allocator);
        self.updated_log.deinit(allocator);
        self.memo.deinit();
        self.strings.deinit();
        self.delta_memo.deinit(allocator);
        self.delta_strings.deinit(allocator);
        self.pending_memo_ids.deinit(allocator);
        self.base_reverse.deinit(allocator);
        self.stale_base_readers.deinit(allocator);
        self.dirty_edge_thunks.deinit(allocator);
        self.clearDeltaReaders(allocator);
        self.delta_readers.deinit(allocator);
        self.rev_memo.deinit(allocator);
        self.rev_strings.deinit(allocator);
        self.reclaimed_unresolved.deinit(allocator);
        self.settled_words.deinit(allocator);
        self.edges.deinit(allocator);
        self.* = undefined;
    }

    fn recordDirtyEdgeThunk(self: *Tables, allocator: std.mem.Allocator, id: ObjectId) void {
        if (self.base_reverse_valid and id < self.base_reverse_thunks and !self.dirty_edge_overflow) {
            self.dirty_edges_mu.lock();
            defer self.dirty_edges_mu.unlock();
            if (!self.dirty_edge_overflow) {
                if (self.dirty_edge_thunks.items.len >= max_delta_dirty_thunks) {
                    self.dirty_edge_overflow = true;
                    self.dirty_edge_thunks.clearRetainingCapacity();
                } else {
                    self.dirty_edge_thunks.append(allocator, id) catch {
                        self.dirty_edge_overflow = true;
                        self.dirty_edge_thunks.clearRetainingCapacity();
                    };
                }
            }
        }
    }

    /// Clear thunk `id`'s recorded dependency edges and mark it dirty for
    /// incremental reverse-graph maintenance.
    pub fn clearEdges(self: *Tables, allocator: std.mem.Allocator, id: ObjectId) void {
        if (self.edge_refs[id].len == 0) return;
        self.edge_refs[id] = .{};
        self.recordDirtyEdgeThunk(allocator, id);
    }

    /// Record `edges` as thunk `id`'s dependencies (replacing earlier ones).
    /// `tlab` is the publishing worker's own edge buffer (lock-free); null
    /// reserves under the store's lock.
    pub fn setEdges(self: *Tables, allocator: std.mem.Allocator, id: ObjectId, edges_in: []Edge, tlab: ?*EdgeStore.Tlab) !void {
        const edges = dedupConsecutive(edges_in);
        if (edges.len == 0) {
            self.clearEdges(allocator, id);
            return;
        }
        const range = if (tlab) |t| try self.edges.reserveLocal(allocator, t, @intCast(edges.len)) else blk: {
            self.edges_mu.lock();
            defer self.edges_mu.unlock();
            break :blk try self.edges.reserve(allocator, @intCast(edges.len));
        };
        @memcpy(self.edges.sliceMut(range), edges);
        self.edge_refs[id] = .{ .start = EdgeStore.globalIdOf(range.segment, range.offset), .len = range.len };
        self.recordDirtyEdgeThunk(allocator, id);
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
            .input, .attr_proj => {},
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
        if (self.footprints[id] != fp) self.footprints[id] = fp;
    }
};

/// The reverse dependency graph of a snapshot: for every target node (thunk,
/// import entry, or host input), the nodes whose recorded edges read it.
/// Target CSR slots are densely packed `[0, thunks)`, then entries, then inputs;
/// stored reader keys in `sources` are non-shifting (`thunkReaderKey(id)` or
/// `entryReaderKey(e)`), so the CSR stays valid as the heap grows. When
/// `source_gens` is empty (loaded image or built before any GC), every base
/// thunk reader has generation 0.
pub const Reverse = struct {
    thunks: u32 = 0,
    entries: u32 = 0,
    inputs: u32 = 0,
    offsets: []u32 = &.{},
    sources: []u32 = &.{},
    /// Parallel to `sources`: projected attribute `InternId`, or `whole_edge_name`
    /// for whole-value reads. Empty when no projected edges exist in the snapshot.
    source_names: []u32 = &.{},
    /// Each thunk source's slot generation at build time (empty when all are 0).
    source_gens: []u32 = &.{},
    /// True when `offsets`, `sources`, and `source_names` borrow a retained image mapping.
    borrowed: bool = false,

    fn slotReaders(self: *const Reverse, slot: usize) []const u32 {
        if (slot + 1 >= self.offsets.len) return &.{};
        return self.sources[self.offsets[slot]..self.offsets[slot + 1]];
    }

    fn slotNames(self: *const Reverse, slot: usize) ?[]const u32 {
        if (self.source_names.len == 0 or slot + 1 >= self.offsets.len) return null;
        return self.source_names[self.offsets[slot]..self.offsets[slot + 1]];
    }

    fn slotGens(self: *const Reverse, slot: usize) ?[]const u32 {
        if (self.source_gens.len == 0 or slot + 1 >= self.offsets.len) return null;
        return self.source_gens[self.offsets[slot]..self.offsets[slot + 1]];
    }

    pub fn readersOfThunk(self: *const Reverse, id: ObjectId) []const u32 {
        if (id >= self.thunks) return &.{};
        return self.slotReaders(id);
    }

    pub fn readerNamesOfThunk(self: *const Reverse, id: ObjectId) ?[]const u32 {
        if (id >= self.thunks) return null;
        return self.slotNames(id);
    }

    pub fn readerGensOfThunk(self: *const Reverse, id: ObjectId) ?[]const u32 {
        if (id >= self.thunks) return null;
        return self.slotGens(id);
    }

    pub fn readersOfEntry(self: *const Reverse, index: u32) []const u32 {
        if (index >= self.entries) return &.{};
        return self.slotReaders(@as(usize, self.thunks) + index);
    }

    pub fn readerGensOfEntry(self: *const Reverse, index: u32) ?[]const u32 {
        if (index >= self.entries) return null;
        return self.slotGens(@as(usize, self.thunks) + index);
    }

    pub fn readersOfInput(self: *const Reverse, index: u32) []const u32 {
        if (index >= self.inputs) return &.{};
        return self.slotReaders(@as(usize, self.thunks) + self.entries + index);
    }

    pub fn readerGensOfInput(self: *const Reverse, index: u32) ?[]const u32 {
        if (index >= self.inputs) return null;
        return self.slotGens(@as(usize, self.thunks) + self.entries + index);
    }

    pub fn readersOfKey(self: *const Reverse, key: u32) []const u32 {
        return if (isEntryKey(key)) self.readersOfEntry(entryIndex(key)) else self.readersOfThunk(key);
    }

    pub fn readerGensOfKey(self: *const Reverse, key: u32) ?[]const u32 {
        return if (isEntryKey(key)) self.readerGensOfEntry(entryIndex(key)) else self.readerGensOfThunk(key);
    }

    fn targetSlot(self: *const Reverse, tables: *const Tables, edge: Edge, live_thunks: ?*const std.DynamicBitSetUnmanaged) ?usize {
        return switch (decodeEdge(edge)) {
            .thunk => |dep| blk: {
                if (dep.id >= self.thunks) break :blk null;
                if (live_thunks) |lt| if (!lt.isSet(dep.id)) break :blk null;
                if ((tables.gens[dep.id] & edge_gen_mask) != dep.gen) break :blk null;
                break :blk dep.id;
            },
            .import => |index| if (index < self.entries) @as(usize, self.thunks) + index else null,
            .input => |index| if (index < self.inputs) @as(usize, self.thunks) + self.entries + index else null,
            .attr_proj => null,
        };
    }

    /// Index the edges of thunks `[0, thunks)` and of `entry_edges` (entry
    /// `e`'s edges at `entry_edges[e]`). Parallel over thunk ranges; a run's
    /// order is arbitrary. When `record_gens` is false, `source_gens` is left
    /// empty (all generations are 0). When `live_thunks` is non-null, only
    /// source and target thunk slots marked in it are indexed (image save).
    pub fn build(
        allocator: std.mem.Allocator,
        tables: *const Tables,
        thunks: u32,
        entry_edges: []const []const Edge,
        inputs: u32,
        record_gens: bool,
        live_thunks: ?*const std.DynamicBitSetUnmanaged,
    ) !Reverse {
        var self: Reverse = .{ .thunks = thunks, .entries = @intCast(entry_edges.len), .inputs = inputs };
        const keys = @as(usize, thunks) + entry_edges.len + inputs;
        const offsets = try allocator.alloc(u32, keys + 1);
        errdefer allocator.free(offsets);
        @memset(offsets, 0);
        self.offsets = offsets;
        const counts: []std.atomic.Value(u32) = @ptrCast(offsets);
        var has_proj: std.atomic.Value(bool) = .init(false);

        const Pass = struct {
            rev: *const Reverse,
            tables: *const Tables,
            counts: []std.atomic.Value(u32),
            live_thunks: ?*const std.DynamicBitSetUnmanaged,
            has_proj: *std.atomic.Value(bool),
            sources: []u32 = &.{},
            names: []u32 = &.{},
            gens: []u32 = &.{},
            fn count(ctx: *const @This(), lo: u32, hi: u32) void {
                var local_proj = false;
                var id = lo;
                while (id < hi) : (id += 1) {
                    if (ctx.live_thunks) |lt| if (!lt.isSet(id)) continue;
                    const edges = ctx.tables.edgesOf(id);
                    var ei: usize = 0;
                    while (ei < edges.len) {
                        if (decodeEdge(edges[ei]) == .attr_proj) {
                            ei += 1;
                            continue;
                        }
                        const entry = readEdgeAt(edges, ei);
                        ei = entry.next_index;
                        if (ctx.rev.targetSlot(ctx.tables, entry.edge, ctx.live_thunks)) |k| {
                            _ = ctx.counts[k + 1].fetchAdd(1, .monotonic);
                            if (entry.proj_name != whole_edge_name) local_proj = true;
                        }
                    }
                }
                if (local_proj) ctx.has_proj.store(true, .monotonic);
            }
            fn fill(ctx: *const @This(), lo: u32, hi: u32) void {
                var id = lo;
                while (id < hi) : (id += 1) {
                    if (ctx.live_thunks) |lt| if (!lt.isSet(id)) continue;
                    const edges = ctx.tables.edgesOf(id);
                    var ei: usize = 0;
                    while (ei < edges.len) {
                        if (decodeEdge(edges[ei]) == .attr_proj) {
                            ei += 1;
                            continue;
                        }
                        const entry = readEdgeAt(edges, ei);
                        ei = entry.next_index;
                        if (ctx.rev.targetSlot(ctx.tables, entry.edge, ctx.live_thunks)) |k| {
                            const at = ctx.counts[k + 1].fetchSub(1, .monotonic) - 1;
                            ctx.sources[at] = thunkReaderKey(id);
                            if (ctx.names.len != 0) ctx.names[at] = entry.proj_name;
                            if (ctx.gens.len != 0) ctx.gens[at] = @intCast(ctx.tables.gens[id] & edge_gen_mask);
                        }
                    }
                }
            }
        };
        var ctx: Pass = .{ .rev = &self, .tables = tables, .counts = counts, .live_thunks = live_thunks, .has_proj = &has_proj };
        parallelRanges(thunks, &ctx, Pass.count);
        for (entry_edges) |edges| {
            var ei: usize = 0;
            while (ei < edges.len) {
                if (decodeEdge(edges[ei]) == .attr_proj) {
                    ei += 1;
                    continue;
                }
                const entry = readEdgeAt(edges, ei);
                ei = entry.next_index;
                if (self.targetSlot(tables, entry.edge, live_thunks)) |k| {
                    offsets[k + 1] += 1;
                    if (entry.proj_name != whole_edge_name) has_proj.store(true, .monotonic);
                }
            }
        }
        var total: u32 = 0;
        for (offsets) |*o| {
            total += o.*;
            o.* = total;
        }
        const sources = try allocator.alloc(u32, total);
        errdefer allocator.free(sources);
        self.sources = sources;
        ctx.sources = sources;
        if (has_proj.load(.monotonic) and total != 0) {
            const names = try allocator.alloc(u32, total);
            self.source_names = names;
            ctx.names = names;
        }
        errdefer if (self.source_names.len != 0) allocator.free(self.source_names);
        if (record_gens) {
            const gens = try allocator.alloc(u32, total);
            self.source_gens = gens;
            ctx.gens = gens;
        }
        // Fill each run from its end, so `offsets[k + 1]` ends at run k's
        // start; then shift into CSR form.
        for (entry_edges, 0..) |edges, e| {
            var ei: usize = 0;
            while (ei < edges.len) {
                if (decodeEdge(edges[ei]) == .attr_proj) {
                    ei += 1;
                    continue;
                }
                const entry = readEdgeAt(edges, ei);
                ei = entry.next_index;
                if (self.targetSlot(tables, entry.edge, live_thunks)) |k| {
                    offsets[k + 1] -= 1;
                    sources[offsets[k + 1]] = entryReaderKey(@intCast(e));
                    if (self.source_names.len != 0) self.source_names[offsets[k + 1]] = entry.proj_name;
                    if (self.source_gens.len != 0) self.source_gens[offsets[k + 1]] = 0;
                }
            }
        }
        parallelRanges(thunks, &ctx, Pass.fill);
        var i: usize = 0;
        while (i < keys) : (i += 1) offsets[i] = offsets[i + 1];
        offsets[keys] = total;
        return self;
    }

    pub fn deinit(self: *Reverse, allocator: std.mem.Allocator) void {
        if (!self.borrowed) {
            if (self.offsets.len != 0) allocator.free(self.offsets);
            if (self.sources.len != 0) allocator.free(self.sources);
            if (self.source_names.len != 0) allocator.free(self.source_names);
        }
        if (self.source_gens.len != 0) allocator.free(self.source_gens);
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

pub const IndexPair = struct {
    memo: Index,
    strings: Index,
};

/// Build the `(memo, strings)` index pair in parallel from dense `names` and
/// `sigs` slices. Shared by `Tables.buildMemo` (passing `free`) and image save
/// (passing `null` over already-zeroed free slots).
pub fn buildIndexes(names: []const u64, sigs: []const u64, free: ?*const std.DynamicBitSetUnmanaged) !IndexPair {
    const count: ObjectId = @intCast(names.len);
    var named: usize = 0;
    var strings_n: usize = 0;
    for (names, sigs, 0..) |name, sig, i| {
        if (sig == 0) continue;
        if (free) |f| if (f.isSet(i)) continue;
        named += @intFromBool(name != 0);
        strings_n += @intFromBool(name == 0);
    }
    var memo = try Index.init(named);
    errdefer memo.deinit();
    var strings = try Index.init(strings_n);
    errdefer strings.deinit();
    memo.count = named;
    strings.count = strings_n;
    const Ctx = struct {
        names: []const u64,
        sigs: []const u64,
        free: ?*const std.DynamicBitSetUnmanaged,
        memo: *Index,
        strings: *Index,
        fn run(ctx: *const @This(), lo: ObjectId, hi: ObjectId) void {
            var id = lo;
            while (id < hi) : (id += 1) {
                const sig = ctx.sigs[id];
                if (sig == 0) continue;
                if (ctx.free) |f| if (f.isSet(id)) continue;
                const name = ctx.names[id];
                if (name != 0) {
                    _ = ctx.memo.insert(name, id, ctx.names);
                } else {
                    _ = ctx.strings.insert(sig, id, ctx.sigs);
                }
            }
        }
    };
    const ctx: Ctx = .{ .names = names, .sigs = sigs, .free = free, .memo = &memo, .strings = &strings };
    parallelRanges(count, &ctx, Ctx.run);
    return .{ .memo = memo, .strings = strings };
}

/// Compact open-addressing u64 -> object index. Each 64-bit slot packs a
/// non-zero 32-bit key tag in the high half and `~id` in the low half, so one
/// cache line carries 8 entries and a probe checks a single word before
/// confirming the full key in `full_keys[id]` (`Tables.names` or `Tables.sigs`).
/// Backed by lazily-zeroed/populated mappings (or borrowed directly from an
/// mmap'd heap image); an empty slot is 0.
pub const Index = struct {
    slots: []std.atomic.Value(u64) = &.{},
    mask: usize = 0,
    count: usize = 0,
    borrowed: bool = false,

    pub inline fn tagOf(key: u64) u32 {
        const t: u32 = @truncate(key >> 32);
        return if (t == 0) 1 else t;
    }

    pub fn init(capacity: usize) !Index {
        if (capacity == 0) return .{};
        const min_slots = @max(capacity * 10 / 7 + 1, 64);
        const size = std.math.ceilPowerOfTwo(usize, min_slots) catch return error.OutOfMemory;
        // Populated up front: the parallel fill touches every page at once,
        // and concurrent first-touch faults serialize in the kernel.
        const slots = try mapPopulated(std.atomic.Value(u64), size);
        return .{ .slots = slots, .mask = size - 1, .count = 0 };
    }

    /// Allocate an exact power-of-two table backed by lazily-zeroed pages
    /// (for loading a persisted table via `rawIntoLater`).
    pub fn initExact(slot_count: usize, count: usize) !Index {
        if (slot_count == 0) return .{};
        if (slot_count < 64 or (slot_count & (slot_count - 1)) != 0) return error.OutOfMemory;
        const slots = try mapZeroed(std.atomic.Value(u64), slot_count);
        return .{ .slots = slots, .mask = slot_count - 1, .count = count };
    }

    /// Borrow a persisted power-of-two slot table directly from a retained
    /// `MAP_PRIVATE` heap image mapping (zero-copy; COW on future upsert).
    pub fn fromBorrowed(slots: []std.atomic.Value(u64), count: usize) !Index {
        if (slots.len == 0) return .{};
        if (slots.len < 64 or (slots.len & (slots.len - 1)) != 0) return error.InvalidMapping;
        return .{ .slots = slots, .mask = slots.len - 1, .count = count, .borrowed = true };
    }

    pub fn deinit(self: *Index) void {
        if (self.slots.len != 0 and !self.borrowed) {
            unmap(std.atomic.Value(u64), self.slots);
        }
        self.* = .{};
    }

    /// Concurrent insert used during parallel `buildIndexes`: keeps the highest
    /// `id` for any duplicate `key`, regardless of insertion order (consistent
    /// with `upsert` keeping newer revisions' objects). Returns true if a
    /// previously empty slot was claimed.
    pub fn insert(self: *Index, key: u64, id: ObjectId, full_keys: []const u64) bool {
        const tag = tagOf(key);
        const want: u64 = (@as(u64, tag) << 32) | (~id);
        var i: usize = @truncate(key & self.mask);
        while (true) : (i = (i + 1) & self.mask) {
            var cur = self.slots[i].load(.monotonic);
            while (true) {
                if (cur == 0) {
                    if (self.slots[i].cmpxchgWeak(0, want, .monotonic, .monotonic)) |seen| {
                        cur = seen;
                        continue;
                    }
                    return true;
                }
                if (@as(u32, @truncate(cur >> 32)) != tag) break;
                const cur_id: ObjectId = ~@as(u32, @truncate(cur));
                if (full_keys[cur_id] != key) break;
                if (cur_id >= id) return false;
                if (self.slots[i].cmpxchgWeak(cur, want, .monotonic, .monotonic)) |seen| {
                    cur = seen;
                    continue;
                }
                return false;
            }
        }
    }

    /// Single-threaded incremental update (`prepareMemoFast`): replaces an
    /// earlier revision's entry for `key` with the newer `id`, or claims an
    /// empty slot. Returns true if a new slot was claimed.
    pub fn upsert(self: *Index, key: u64, id: ObjectId, full_keys: []const u64) bool {
        const tag = tagOf(key);
        const want: u64 = (@as(u64, tag) << 32) | (~id);
        var i: usize = @truncate(key & self.mask);
        while (true) : (i = (i + 1) & self.mask) {
            const cur = self.slots[i].load(.monotonic);
            if (cur == 0) {
                self.slots[i].store(want, .monotonic);
                return true;
            }
            if (@as(u32, @truncate(cur >> 32)) != tag) continue;
            const cur_id: ObjectId = ~@as(u32, @truncate(cur));
            if (cur_id < full_keys.len and full_keys[cur_id] == key) {
                self.slots[i].store(want, .monotonic);
                return false;
            }
        }
    }

    pub fn get(self: *const Index, key: u64, full_keys: []const u64) ?ObjectId {
        if (self.slots.len == 0) return null;
        const tag = tagOf(key);
        var i: usize = @truncate(key & self.mask);
        while (true) : (i = (i + 1) & self.mask) {
            const cur = self.slots[i].load(.monotonic);
            if (cur == 0) return null;
            if (@as(u32, @truncate(cur >> 32)) != tag) continue;
            const id: ObjectId = ~@as(u32, @truncate(cur));
            if (id < full_keys.len and full_keys[id] == key) return id;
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
        if (@hasField(std.posix.MAP, "POPULATE")) .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .POPULATE = true } else .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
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
    try std.testing.expectEqual(@as(types.InternId, 42), decodeEdge(attrProjEdge(42)).attr_proj);

    // dedupConsecutive must deduplicate identical (edge, proj) units without
    // collapsing a whole-value edge followed by a projected edge on the same thunk.
    var buf = [_]Edge{
        thunkEdge(5, 0),
        thunkEdge(5, 0),
        attrProjEdge(10),
        thunkEdge(5, 0),
        attrProjEdge(10),
        thunkEdge(5, 0),
        attrProjEdge(11),
    };
    const kept = dedupConsecutive(&buf);
    try std.testing.expectEqual(@as(usize, 5), kept.len);
    const e0 = readEdgeAt(kept, 0);
    try std.testing.expectEqual(whole_edge_name, e0.proj_name);
    const e1 = readEdgeAt(kept, e0.next_index);
    try std.testing.expectEqual(@as(types.InternId, 10), e1.proj_name);
    const e2 = readEdgeAt(kept, e1.next_index);
    try std.testing.expectEqual(@as(types.InternId, 11), e2.proj_name);
    try std.testing.expectEqual(kept.len, e2.next_index);
}

test "tables start zeroed" {
    var t = try Tables.init(1 << 20);
    defer t.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(Footprint, 0), t.footprint(12345));
    t.setFootprint(7, 0b101);
    try std.testing.expectEqual(@as(Footprint, 0b101), t.footprint(7));
    try std.testing.expect(!t.saved[7].valid);
}

test "naming isolates distinct codes that collide mod 32" {
    const scope_name = importName("/example/nixos-minimal.nix");
    var rev0 = Naming.scoped(scope_name, true);
    _ = rev0.next(15); // old chunk id
    const special_rev0 = rev0.next(24);
    const eval_rev0 = rev0.next(26);

    var rev1 = Naming.scoped(scope_name, true);
    // New chunk id after an edit whose low 5 bits equal 24 (103448 & 31 == 24).
    _ = rev1.next(103448);
    const special_rev1 = rev1.next(24);
    const eval_rev1 = rev1.next(26);

    try std.testing.expectEqual(special_rev0, special_rev1);
    try std.testing.expectEqual(eval_rev0, eval_rev1);
    // Repeated instantiations of the same code still get distinct stride-4 names.
    const special_second = rev1.next(24);
    try std.testing.expect(special_second != special_rev1);
    try std.testing.expectEqual(@as(u32, @truncate(special_rev1)) +% 4, @as(u32, @truncate(special_second)));
}

test "compact index handles tag collisions, highest-id insert, and upsert" {
    var keys = [_]u64{ 0, 0, 0, 0, 0, 0 };
    // Two distinct keys sharing both low bucket bits and top 32-bit tag (32-bit tag collision).
    const k1: u64 = (@as(u64, 0xdead_beef) << 32) | 0x0000_0005;
    const k2: u64 = (@as(u64, 0xdead_beef) << 32) | 0x0001_0005;
    keys[1] = k1;
    keys[2] = k2;
    keys[3] = k1; // duplicate key, higher id
    keys[4] = k1; // newer revision object for upsert

    var idx = try Index.init(4);
    defer idx.deinit();
    try std.testing.expect(idx.insert(k1, 1, &keys));
    try std.testing.expect(idx.insert(k2, 2, &keys));
    try std.testing.expect(!idx.insert(k1, 3, &keys)); // keeps highest id = 3
    try std.testing.expectEqual(@as(?ObjectId, 3), idx.get(k1, &keys));
    try std.testing.expectEqual(@as(?ObjectId, 2), idx.get(k2, &keys));
    try std.testing.expectEqual(@as(?ObjectId, null), idx.get(0x1234_5678_0000_0005, &keys));

    // Upsert replaces previous revision's id with newer id = 4.
    try std.testing.expect(!idx.upsert(k1, 4, &keys));
    try std.testing.expectEqual(@as(?ObjectId, 4), idx.get(k1, &keys));
    try std.testing.expectEqual(@as(?ObjectId, 2), idx.get(k2, &keys));
}

test "reverse fixed keys and incremental delta maintenance" {
    const a = std.testing.allocator;
    var t = try Tables.init(1024);
    defer t.deinit(a);

    var e0 = [_]Edge{inputEdge(0)};
    try t.setEdges(a, 1, &e0, null);
    var e1 = [_]Edge{thunkEdge(1, 0)};
    try t.setEdges(a, 2, &e1, null);
    var entry0_edges = [_]Edge{thunkEdge(2, 0)};
    var entry_edges = [_][]const Edge{&entry0_edges};
    var entry_dirty = [_]bool{true};

    // Initial full build (gc_collections = 0 -> no source_gens allocated).
    try t.prepareReverse(a, 3, &entry_edges, &entry_dirty, 1, 0);
    try std.testing.expect(t.base_reverse_valid);
    try std.testing.expectEqual(@as(usize, 0), t.base_reverse.source_gens.len);
    try std.testing.expectEqualSlices(u32, &.{1}, t.base_reverse.readersOfInput(0));
    try std.testing.expectEqualSlices(u32, &.{2}, t.base_reverse.readersOfThunk(1));
    try std.testing.expectEqualSlices(u32, &.{entryReaderKey(0)}, t.base_reverse.readersOfThunk(2));
    try std.testing.expect(!entry_dirty[0]);

    // Update existing thunk 2 (superseding its base edge thunk 1 -> 2) and add
    // brand-new thunk 3 reading new input 1 (no GC).
    var e2_new = [_]Edge{ inputEdge(1), thunkEdge(1, 0) };
    try t.setEdges(a, 2, &e2_new, null);
    var e3 = [_]Edge{ importEdge(0), inputEdge(1) };
    try t.setEdges(a, 3, &e3, null);
    try t.prepareReverse(a, 4, &entry_edges, &entry_dirty, 2, 0);

    try std.testing.expect(t.isBaseReaderStale(thunkReaderKey(2)));
    try std.testing.expect(!t.isBaseReaderStale(thunkReaderKey(1)));
    try std.testing.expectEqual(@as(usize, 2), t.deltaReadersOfInput(1).len);
    try std.testing.expectEqual(@as(usize, 1), t.deltaReadersOfKey(entryReaderKey(0)).len);
    try std.testing.expectEqual(@as(ObjectId, 3), t.deltaReadersOfKey(entryReaderKey(0))[0].id);

    // Re-updating thunk 2 so it no longer reads thunk 1 (and thunk 1 now reads
    // thunk 2) must drop the old delta edge 1 -> 2 and leave zero phantom cycle.
    var e2_only_in1 = [_]Edge{inputEdge(1)};
    try t.setEdges(a, 2, &e2_only_in1, null);
    var e1_reads_2 = [_]Edge{ thunkEdge(2, 0), inputEdge(0) };
    try t.setEdges(a, 1, &e1_reads_2, null);
    try t.prepareReverse(a, 4, &entry_edges, &entry_dirty, 2, 0);

    try std.testing.expect(t.isBaseReaderStale(thunkReaderKey(1)));
    try std.testing.expect(t.isBaseReaderStale(thunkReaderKey(2)));
    try std.testing.expectEqual(@as(usize, 0), t.deltaReadersOfKey(thunkReaderKey(1)).len);
    try std.testing.expectEqual(@as(usize, 1), t.deltaReadersOfKey(thunkReaderKey(2)).len);
    try std.testing.expectEqual(@as(ObjectId, 1), t.deltaReadersOfKey(thunkReaderKey(2))[0].id);
}
