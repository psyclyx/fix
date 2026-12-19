//! Runtime object heap.
//!
//! Values refer to boxed runtime objects by ObjectId rather than by host
//! pointers. This keeps the value representation position-independent and
//! centralizes object layout behind heap accessors.
//!
//! Thread safety:
//!   - The five backing stores are non-relocating: `objects` is a flat
//!     mmap `FlatStore`, `values`/`attrs`/`attr_positions`/`bytes` are
//!     `StableSegments`. Readers are lock-free; writers serialize per-store
//!     on the store's internal `SpinMutex`.
//!   - In-place mutation of an object payload is restricted to atomics:
//!       * `*Thunk` state (via `getThunk` -> CAS / release-store).
//!       * `merge_attrs.flattened` (cmpxchg memoizing the flattened attrs id).
//!   - The union tag of an object slot is fixed at creation and never changes,
//!     so concurrent readers can pattern-match without synchronization once
//!     they have a published ObjectId.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const shapes_mod = @import("shapes.zig");

/// Deterministic use-after-free detector (ReleaseSafe only): when
/// on, freed object slots are NOT reused and every object read asserts the
/// slot's alloc-bit is set — so a collection that frees a still-live object
/// traps at the first stale read with a stack trace, instead of a
/// nondeterministic segfault much later. Off in ReleaseFast (production).
pub const gc_debug = builtin.mode == .safe;
const segments = @import("base").segments;
const hugetlb = @import("base").hugetlb;
const sync = @import("base").sync;
const worker_id_mod = @import("base").worker_id;
const Value = @import("value.zig").Value;
const future_mod = @import("future.zig");
pub const ValueType = @import("value.zig").ValueType;
const Thunk = @import("thunk.zig").Thunk;
const BytecodeThunk = @import("thunk.zig").BytecodeThunk;
const DeferredThunk = @import("thunk.zig").DeferredThunk;
const FailureStore = @import("failure.zig").FailureStore;
const FailureFrame = @import("failure.zig").FailureFrame;
const FailureRef = @import("failure.zig").FailureRef;
pub const inspection = @import("heap/inspection.zig");
const reuse = @import("heap/reuse.zig");
pub const incremental = @import("incremental.zig");
const RangeFreeList = reuse.RangeFreeList;
const nextSetBit = reuse.nextSetBit;
const nextClearBit = reuse.nextClearBit;
pub const ValueRef = inspection.ValueRef;
pub const HeapReference = inspection.HeapReference;
pub const ThunkState = inspection.ThunkState;
pub const ThunkTargetInfo = inspection.ThunkTargetInfo;
pub const ThunkInfo = inspection.ThunkInfo;
pub const ObjectInfo = inspection.ObjectInfo;
const prof_census_enabled = @import("thunk.zig").created_tsc_enabled;

pub const ObjectId = types.ObjectId;
pub const ChunkId = types.ChunkId;
pub const InternId = types.InternId;
pub const ShapeId = types.ShapeId;
pub const ShapeTable = shapes_mod.ShapeTable;

pub const AttrEntry = struct {
    name: InternId,
    value: Value,
};

pub const SourcePos = struct {
    file: InternId,
    line: u32,
    column: u32,
};

pub const AttrPosEntry = struct {
    name: InternId,
    pos: SourcePos,
};

/// Per-heap collector diagnostics. Atomics keep worker and coordinator updates
/// data-race-free.
pub const GcReportState = struct {
    collections: std.atomic.Value(u64) = .init(0),
    minor_collections: std.atomic.Value(u64) = .init(0),
    major_collections: std.atomic.Value(u64) = .init(0),
    objects_freed_total: std.atomic.Value(u64) = .init(0),
    last_live_bytes: std.atomic.Value(u64) = .init(0),
    /// Per-field maxima from full-heap marks: objects, values, attrs,
    /// attr-positions, and aggregate bytes.
    peak_major_live: [5]std.atomic.Value(u64) = @splat(.init(0)),
    peak_total_bytes: std.atomic.Value(u64) = .init(0),
    final_total_bytes: std.atomic.Value(u64) = .init(0),
    mark_ns_total: std.atomic.Value(u64) = .init(0),
    sweep_ns_total: std.atomic.Value(u64) = .init(0),
    barrier_ns_total: std.atomic.Value(u64) = .init(0),
    reset_ns_total: std.atomic.Value(u64) = .init(0),
    roots_ns_total: std.atomic.Value(u64) = .init(0),
    remset_ns_total: std.atomic.Value(u64) = .init(0),
    drain_ns_total: std.atomic.Value(u64) = .init(0),
    remset_sources_total: std.atomic.Value(u64) = .init(0),
    breakdown: [8]std.atomic.Value(u64) = @splat(.init(0)),
};

/// The object store is backed by a single mmap-reserved contiguous
/// region rather than geometric segments: it is referenced *only* by
/// flat ObjectId (never via an externally-handed-out `Range`/`slice`,
/// unlike the value/attr stores), so `get(id)` collapses to one load —
/// `base[id]` — with no segment decode (`clz` + shifts) and no per-access
/// atomic segment-pointer load. `object_max_slots` is a sparse virtual
/// reservation (`MAP_NORESERVE`), so unused slots consume no physical memory.
pub const object_max_slots: u32 = 1 << 30;
const mem_tag = @import("mem_tag.zig");
const ObjectStore = segments.FlatStore(Object, .{ .max_slots = object_max_slots, .vma_tag = .objects }, mem_tag.vma);
// Large tail segments use sparse mappings with a chunk-grown hugetlb prefix.
// Their cursors advance only under `write_mu`, as the overlay requires.
const ValueStore = segments.StableSegments(Value, .{ .first_segment_size = value_chunk_size, .vma_tag = .values, .huge_overlay_min = 64 << 20 }, mem_tag.vma);
// Structure-of-arrays attrset storage: the T plane holds VALUES (8-aligned,
// covered by the hugetlb overlay prefix), the paired plane holds NAMES
// (u32). One Range addresses both; the 4B/entry padding of the old
// interleaved {name, value} layout (~2.4GB across a universe eval) is gone,
// and name-only binary searches touch 16 names per cache line instead of 4.
const AttrStore = segments.StableSegments(Value, .{ .first_segment_size = attr_chunk_size, .vma_tag = .attrs, .huge_overlay_min = 64 << 20, .paired_second = InternId }, mem_tag.vma);

/// Read view of one attrset's storage planes. Entry i is
/// (names[i], values[i]); names are sorted unique post-publish.
pub const AttrsView = struct {
    names: []const InternId,
    values: []const Value,

    pub inline fn len(self: AttrsView) usize {
        return self.names.len;
    }
};

/// True per-slot storage cost of the SoA attr planes.
pub const attr_slot_bytes: usize = AttrStore.stored_slot_bytes;

/// Side table for the RARE thunks that carry a speculative effect group
/// (`Thunk.markHasEffects` gates every read, so the map is touched only
/// for actually-effectful thunks). Entries for swept thunks linger
/// harmlessly: a reused ObjectId's fresh thunk lacks the flag bit and a
/// re-attach overwrites. Moving the u32 out of `Thunk` (with the flag
/// packing) shrinks every heap Object by 8 bytes.
pub const EffectGroups = struct {
    map: std.AutoHashMapUnmanaged(ObjectId, u32) = .empty,
    mu: sync.SpinMutex = .{},

    /// `allocator` must be the OWNING heap's allocator on every call —
    /// mixing per-worker allocators would leave map storage owned by a
    /// context that can die before the heap does.
    pub fn set(self: *EffectGroups, allocator: std.mem.Allocator, id: ObjectId, group: u32) !void {
        self.mu.lock();
        defer self.mu.unlock();
        try self.map.put(allocator, id, group);
    }

    pub fn of(self: *EffectGroups, id: ObjectId) u32 {
        self.mu.lock();
        defer self.mu.unlock();
        return self.map.get(id) orelse 0;
    }

    pub fn deinit(self: *EffectGroups, allocator: std.mem.Allocator) void {
        self.map.deinit(allocator);
    }
};

comptime {
    // Two Objects per 64-byte cache line (128 Objects per 4 KB page, zero
    // cache-line or page straddling): 8-byte single-word atomic Future +
    // 24-byte Payload => 32-byte Thunk and 32-byte extern union Object across
    // every non-prof build mode (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall).
    if (!@import("build_options").prof_main) {
        std.debug.assert(@sizeOf(Thunk) == 32);
        std.debug.assert(@sizeOf(Object) == 32);
        std.debug.assert(@alignOf(Object) == 8);
    }
}

pub const AttrsViewMut = struct {
    names: []InternId,
    values: []Value,
};
const AttrPosStore = segments.StableSegments(AttrPosEntry, .{ .first_segment_size = attr_position_chunk_size, .vma_tag = .attrpos, .huge_overlay_min = 64 << 20 }, mem_tag.vma);
/// GC-able string text (`Object.heap_string`). Byte-granular: one "slot"
/// is one byte, so range lengths are byte counts. Deliberately NO hugetlb
/// overlay: this is a churn store — huge pages would pin 2 MiB of
/// physical memory per surviving shard and hide the footprint from RSS.
const ByteStore = segments.StableSegments(u8, .{ .first_segment_size = byte_chunk_size, .vma_tag = .strbytes }, mem_tag.vma);

pub var next_heap_token: std.atomic.Value(u64) = .init(1);

pub const ValueRange = ValueStore.Range;
pub const AttrRange = AttrStore.Range;
pub const AttrPosRange = AttrPosStore.Range;
pub const ByteRange = ByteStore.Range;

/// A zero-length attr-position range: the attrset carries no source
/// positions. Sliced only after a `len == 0` guard, so the (possibly
/// segment-less) store is never indexed.
pub const empty_attr_positions: AttrPosRange = .{ .segment = 0, .offset = 0, .len = 0 };

const AttrPositionStorage = extern union {
    heap: extern struct { segment: u32, offset: u32 },
    borrowed: [*]const AttrPosEntry,
};

pub const AttrPosKind = enum(u8) { none = 0, heap = 1, borrowed = 2 };

/// Where an attrset's source positions live: nowhere, in the heap's
/// attr-position store (dynamic builders — `listToAttrs`, `//` merges), or in
/// borrowed immutable storage owned by the expression engine (literal
/// attrsets). Runtime objects retain only the view they need; they do not know
/// which compiler storage object owns it.
pub const AttrPositions = extern struct {
    storage: AttrPositionStorage,
    len: u32,
    kind: AttrPosKind,
    _pad: [3]u8 = @splat(0),

    pub const none: AttrPositions = .{
        .storage = .{ .heap = .{ .segment = 0, .offset = 0 } },
        .len = 0,
        .kind = .none,
    };

    pub fn fromRange(r: AttrPosRange) AttrPositions {
        if (r.len == 0) return none;
        return .{
            .storage = .{ .heap = .{ .segment = r.segment, .offset = r.offset } },
            .len = r.len,
            .kind = .heap,
        };
    }

    pub fn borrowed(entries: []const AttrPosEntry) AttrPositions {
        if (entries.len == 0) return none;
        return .{
            .storage = .{ .borrowed = entries.ptr },
            .len = @intCast(entries.len),
            .kind = .borrowed,
        };
    }

    pub fn isBorrowed(self: AttrPositions) bool {
        return self.kind == .borrowed;
    }

    /// Entries resident in the heap store (0 for borrowed views) — the store
    /// accounting/sweep quantity.
    pub fn heapLen(self: AttrPositions) u32 {
        return if (self.kind == .heap) self.len else 0;
    }

    pub fn heapRange(self: AttrPositions) AttrPosRange {
        std.debug.assert(self.kind == .heap);
        return .{
            .segment = self.storage.heap.segment,
            .offset = self.storage.heap.offset,
            .len = self.len,
        };
    }
};

pub const Closure = struct {
    chunk_id: ChunkId,
    upvalues: []const Value,
};

pub const BuiltinClosure = struct {
    builtin_id: u16,
    args: []const Value,
};

pub const PartialApp = struct {
    func: Value,
    args: []const Value,
};

pub const ContextString = struct {
    text: InternId,
    context: AttrsView,
};

pub const PendingBytecodeThunk = struct {
    chunk_id: ChunkId,
    object: PendingObjectSlot,
    range: ValueRange,
};

pub const PendingClosure = struct {
    chunk_id: ChunkId,
    object: PendingObjectSlot,
    range: ValueRange,
};

/// An object id reserved but not yet published. Construction APIs keep this
/// token across their fallible side-store work, then either commit a fully
/// initialized object or abort the reservation. The source bit lets abort
/// restore a reclaimed id without allocation; fresh ids rewind the owning
/// worker's TLAB.
pub const PendingObjectSlot = struct {
    id: ObjectId,
    reused: bool,
};

/// Worst-case attr storage filled by a merge before its final length is
/// known. The token must be published or aborted exactly once.
pub const PendingAttrs = struct {
    range: AttrRange,
};

pub const ObjectTag = types.ObjectTag;

const ListSlot = extern struct {
    tag: ObjectTag = .list,
    _pad: [3]u8 = @splat(0),
    range: ValueRange,
};

const BuiltinClosureSlot = extern struct {
    tag: ObjectTag = .builtin_closure,
    _pad: u8 = 0,
    builtin_id: u16,
    args: ValueRange,
};

const ClosureSlot = extern struct {
    tag: ObjectTag = .closure,
    _pad: [3]u8 = @splat(0),
    chunk_id: ChunkId,
    upvalues: ValueRange,
};

/// A partial application: an uncurried (arity>1) `func` closure with
/// `0 < args.len < arity` parameters already supplied. Applying the
/// remaining args runs the body.
const PartialAppSlot = extern struct {
    tag: ObjectTag = .partial_app,
    _pad: [3]u8 = @splat(0),
    args: ValueRange,
    func: Value,
};

const ContextStringSlot = extern struct {
    tag: ObjectTag = .context_string,
    _pad: [3]u8 = @splat(0),
    text: InternId,
    context: AttrRange,
};

const BoxedIntSlot = extern struct {
    tag: ObjectTag = .boxed_int,
    _pad: [7]u8 = @splat(0),
    value: i64,
};

/// Sorted attr entries plus optional source positions for diagnostics.
/// Packs `range.segment` (u8, max 32 segments) and `pos_kind` (u8) into the
/// leading header bytes alongside the object tag so `AttrsObject` fits in 24 B.
pub const AttrsObject = extern struct {
    tag: ObjectTag = .attrs,
    range_segment: u8,
    pos_kind: AttrPosKind = .none,
    _pad: u8 = 0,
    pos_len: u32 = 0,
    range_offset: u32,
    range_len: u32,
    pos_storage: AttrPositionStorage = .{ .heap = .{ .segment = 0, .offset = 0 } },

    pub inline fn init(range: AttrRange, positions: AttrPositions) AttrsObject {
        std.debug.assert(range.segment <= std.math.maxInt(u8));
        return .{
            .tag = .attrs,
            .range_segment = @intCast(range.segment),
            .pos_kind = positions.kind,
            .pos_len = positions.len,
            .range_offset = range.offset,
            .range_len = range.len,
            .pos_storage = positions.storage,
        };
    }

    pub inline fn attrRange(self: *const AttrsObject) AttrRange {
        return .{ .segment = self.range_segment, .offset = self.range_offset, .len = self.range_len };
    }

    pub inline fn attrPositions(self: *const AttrsObject) AttrPositions {
        return .{ .storage = self.pos_storage, .len = self.pos_len, .kind = self.pos_kind };
    }

    pub inline fn setPositions(self: *AttrsObject, positions: AttrPositions) void {
        self.pos_storage = positions.storage;
        self.pos_len = positions.len;
        self.pos_kind = positions.kind;
    }
};

/// Shaped attrset whose canonical ascending `InternId` key names live once in
/// `ObjectHeap.shapes` (`ShapeTable`), while this object owns only the 8-byte
/// `Value` payload in `ObjectHeap.values` (saving 4 B/entry and zero `names`
/// copying per instance). Stores `names_segment` and `names_offset` inline in
/// the 5 otherwise-unused padding bytes so reads hit `shapes.names` in 1 hop
/// without touching `ShapeTable.entries`. Fits inside the 32-byte `Object` union.
pub const ShapedAttrsObject = extern struct {
    tag: ObjectTag = .shaped_attrs,
    range_segment: u8,
    pos_kind: AttrPosKind = .none,
    names_segment: u8,
    pos_len: u32 = 0,
    range_offset: u32,
    range_len: u32,
    pos_storage: AttrPositionStorage = .{ .heap = .{ .segment = 0, .offset = 0 } },
    shape_id: ShapeId,
    names_offset: u32,

    comptime {
        std.debug.assert(@sizeOf(ShapedAttrsObject) == 32);
        std.debug.assert(ValueStore.segment_count <= std.math.maxInt(u8));
        std.debug.assert(shapes_mod.NameStore.segment_count <= std.math.maxInt(u8));
    }

    pub inline fn init(
        range: ValueRange,
        shape_id: ShapeId,
        names_segment: u8,
        names_offset: u32,
        positions: AttrPositions,
    ) ShapedAttrsObject {
        std.debug.assert(range.segment <= std.math.maxInt(u8));
        return .{
            .tag = .shaped_attrs,
            .range_segment = @intCast(range.segment),
            .pos_kind = positions.kind,
            .names_segment = names_segment,
            .pos_len = positions.len,
            .range_offset = range.offset,
            .range_len = range.len,
            .pos_storage = positions.storage,
            .shape_id = shape_id,
            .names_offset = names_offset,
        };
    }

    pub inline fn valueRange(self: *const ShapedAttrsObject) ValueRange {
        return .{ .segment = self.range_segment, .offset = self.range_offset, .len = self.range_len };
    }

    pub inline fn nameRange(self: *const ShapedAttrsObject) shapes_mod.NameStore.Range {
        return .{ .segment = self.names_segment, .offset = self.names_offset, .len = self.range_len };
    }

    pub inline fn attrPositions(self: *const ShapedAttrsObject) AttrPositions {
        return .{ .storage = self.pos_storage, .len = self.pos_len, .kind = self.pos_kind };
    }

    pub inline fn setPositions(self: *ShapedAttrsObject, positions: AttrPositions) void {
        self.pos_storage = positions.storage;
        self.pos_len = positions.len;
        self.pos_kind = positions.kind;
    }
};

/// A lazy, layered `//` (update) result: `base // overlay`, both attrset
/// objects (either may itself be a `merge_attrs`, forming a chain).
pub const MergeAttrsObject = extern struct {
    tag: ObjectTag = .merge_attrs,
    _pad: u8 = 0,
    depth: u16,
    base: ObjectId,
    overlay: ObjectId,
    flattened_raw: ObjectId,

    pub inline fn loadFlattened(self: *const MergeAttrsObject, comptime order: std.builtin.AtomicOrder) ObjectId {
        return @atomicLoad(ObjectId, &self.flattened_raw, order);
    }

    pub inline fn cmpxchgFlattened(self: *MergeAttrsObject, expected: ObjectId, new_val: ObjectId) ?ObjectId {
        return @cmpxchgStrong(ObjectId, &self.flattened_raw, expected, new_val, .acq_rel, .acquire);
    }
};

/// Sentinel for `MergeAttrsObject.flattened_raw` / `MappedAttrsObject.flattened_raw`
/// meaning "not yet flattened".
pub const no_flattened_attrs: ObjectId = std.math.maxInt(ObjectId);

/// Per-object sparse slot cache for a lazy `MappedAttrsObject`. Stores only the
/// keys actually projected so large `mapAttrs` (e.g. `pkgs` / `options`, where
/// ~99% of entries are never demanded) avoid allocating thunks for untouched
/// keys while preserving exact call-by-need sharing for touched keys.
pub const MappedAttrsSlots = struct {
    mu: sync.SpinMutex = .{},
    /// Immutable sorted sparse slots internalized by a previous image save,
    /// consulted lock-free before `entries` so reloaded keys never allocate
    /// or re-insert.
    persisted: AttrRange = .{ .segment = 0, .offset = 0, .len = 0 },
    entries: std.AutoHashMapUnmanaged(InternId, Value) = .empty,
    prev: ?*MappedAttrsSlots = null,
    next: ?*MappedAttrsSlots = null,
};

/// A lazy functorial `builtins.mapAttrs f base` result: preserves `dom(base)`
/// in O(1) without copying keys or allocating per-entry thunks up front.
/// Point lookups materialize and memoize individual thunks on demand in
/// `slots_raw`; whole-set consumers (`materializeAttrs`) flatten once and
/// publish `flattened_raw` linearly under `slots.mu`.
///
/// `slots_raw` carries a 1-bit tag so incremental heap images stay
/// process-independent with zero extra sections or CoW dirtying on reload:
///   - `0`: no lazily projected slots yet
///   - bit 0 == `1`: packed sorted sparse `AttrRange` in `ObjectHeap.attrs`
///   - bit 0 == `0` (non-zero): live `*MappedAttrsSlots` pointer
pub const MappedAttrsObject = extern struct {
    tag: ObjectTag = .mapped_attrs,
    _pad: [3]u8 = @splat(0),
    base: ObjectId,
    func: Value,
    apply_chunk_id: ChunkId,
    flattened_raw: ObjectId,
    slots_raw: usize,

    pub const persisted_slots_tag: usize = 1;

    pub const SlotsState = union(enum) {
        empty,
        persisted: AttrRange,
        live: *MappedAttrsSlots,
    };

    comptime {
        std.debug.assert(@sizeOf(MappedAttrsObject) == 32);
        std.debug.assert(@sizeOf(usize) == 8);
        std.debug.assert(@alignOf(MappedAttrsSlots) >= 2);
        std.debug.assert(AttrStore.segment_count <= 32);
    }

    pub inline fn packSlotsRange(r: AttrRange) ?usize {
        if (r.segment >= 32 or r.offset >= (@as(u32, 1) << 30) or r.len >= (@as(u32, 1) << 28)) return null;
        return (@as(usize, r.len) << 36) | (@as(usize, r.offset) << 6) | (@as(usize, r.segment) << 1) | persisted_slots_tag;
    }

    pub inline fn unpackSlotsRange(raw: usize) AttrRange {
        return .{
            .segment = @intCast((raw >> 1) & 0x1F),
            .offset = @intCast((raw >> 6) & 0x3FFF_FFFF),
            .len = @intCast(raw >> 36),
        };
    }

    pub inline fn loadFlattened(self: *const MappedAttrsObject, comptime order: std.builtin.AtomicOrder) ObjectId {
        return @atomicLoad(ObjectId, &self.flattened_raw, order);
    }

    pub inline fn storeFlattened(self: *MappedAttrsObject, val: ObjectId, comptime order: std.builtin.AtomicOrder) void {
        @atomicStore(ObjectId, &self.flattened_raw, val, order);
    }

    pub inline fn loadSlotsState(self: *const MappedAttrsObject, comptime order: std.builtin.AtomicOrder) SlotsState {
        const raw = @atomicLoad(usize, &self.slots_raw, order);
        if (raw == 0) return .empty;
        if ((raw & persisted_slots_tag) != 0) return .{ .persisted = unpackSlotsRange(raw) };
        return .{ .live = @ptrFromInt(raw) };
    }

    pub inline fn cmpxchgSlotsRaw(self: *MappedAttrsObject, expected: usize, new_slots: *MappedAttrsSlots) ?usize {
        return @cmpxchgStrong(usize, &self.slots_raw, expected, @intFromPtr(new_slots), .acq_rel, .acquire);
    }
};

/// A lazy functorial `builtins.map f base` result: preserves `len(base)` in
/// O(1) without allocating per-element `Apply1` thunks or a flat `ValueRange`
/// up front. Point projections (`head`, `elemAt`, short-circuiting `any`/`all`)
/// memoize individual thunks in `slots_raw` (reusing `MappedAttrsSlots` with
/// `u32` list index keys and `AttrRange` image persistence); pure-stream
/// consumers evaluate chains directly in registers; general whole-list
/// consumers flatten once into `flattened_raw`.
pub const MappedListObject = extern struct {
    tag: ObjectTag = .mapped_list,
    _pad: [3]u8 = @splat(0),
    base: ObjectId,
    func: Value,
    slots_raw: usize,
    flattened_raw: ObjectId,
    len: u32,

    comptime {
        std.debug.assert(@sizeOf(MappedListObject) == 32);
    }

    pub inline fn loadFlattened(self: *const MappedListObject, comptime order: std.builtin.AtomicOrder) ObjectId {
        return @atomicLoad(ObjectId, &self.flattened_raw, order);
    }

    pub inline fn storeFlattened(self: *MappedListObject, val: ObjectId, comptime order: std.builtin.AtomicOrder) void {
        @atomicStore(ObjectId, &self.flattened_raw, val, order);
    }

    pub inline fn loadSlotsState(self: *const MappedListObject, comptime order: std.builtin.AtomicOrder) MappedAttrsObject.SlotsState {
        const raw = @atomicLoad(usize, &self.slots_raw, order);
        if (raw == 0) return .empty;
        if ((raw & MappedAttrsObject.persisted_slots_tag) != 0) return .{ .persisted = MappedAttrsObject.unpackSlotsRange(raw) };
        return .{ .live = @ptrFromInt(raw) };
    }
};

/// A lazy `builtins.genList f len` result: preserves `len` in O(1) without
/// allocating `len` per-element `Apply1` thunks up front. Shares the exact
/// same `slots_raw` / `flattened_raw` sparse-memoization and image-persistence
/// protocol as `MappedListObject` and `MappedAttrsObject`.
pub const GenListObject = extern struct {
    tag: ObjectTag = .gen_list,
    _pad: [3]u8 = @splat(0),
    len: u32,
    func: Value,
    slots_raw: usize,
    flattened_raw: ObjectId,
    _pad2: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(GenListObject) == 32);
    }

    pub inline fn loadFlattened(self: *const GenListObject, comptime order: std.builtin.AtomicOrder) ObjectId {
        return @atomicLoad(ObjectId, &self.flattened_raw, order);
    }

    pub inline fn storeFlattened(self: *GenListObject, val: ObjectId, comptime order: std.builtin.AtomicOrder) void {
        @atomicStore(ObjectId, &self.flattened_raw, val, order);
    }

    pub inline fn loadSlotsState(self: *const GenListObject, comptime order: std.builtin.AtomicOrder) MappedAttrsObject.SlotsState {
        const raw = @atomicLoad(usize, &self.slots_raw, order);
        if (raw == 0) return .empty;
        if ((raw & MappedAttrsObject.persisted_slots_tag) != 0) return .{ .persisted = MappedAttrsObject.unpackSlotsRange(raw) };
        return .{ .live = @ptrFromInt(raw) };
    }
};

/// Sentinel in `MappedListObject.flattened_raw` / `GenListObject.flattened_raw`
/// while one worker is constructing the flat backing list. Concurrent flatteners
/// and sparse-slot writers spin-wait until publication instead of duplicating
/// `len` element thunks or allocating a `MappedAttrsSlots` table.
pub const flattening_list: ObjectId = no_flattened_attrs - 1;

pub inline fn isPublishedFlat(flat: ObjectId) bool {
    return flat < flattening_list;
}

/// Minimum length to wrap a general (non-pure-stream, non-speculatable)
/// `map`/`genList` lazily. Small/medium lists (1..511) that get wholly consumed
/// stay flat (preserving immediate multi-worker parallel fan-out and avoiding
/// materialize overhead); huge lists (`>= 512`) stay O(1) virtual for sparse
/// access, and pure-stream scalar callables wrap at `list_pure_lazy_min_size`
/// so consumers stream them with zero `Apply1` thunks.
pub const list_lazy_min_size: u32 = 512;
pub const list_pure_lazy_min_size: u32 = 4;

/// Minimum domain size to wrap `builtins.mapAttrs f base` lazily instead of
/// eagerly allocating per-entry thunks. Small/medium sets keep eager flat
/// layout and sibling/speculative fan-out; large sets (where census shows ~99%
/// of entries go undemanded) stay O(1) virtual views.
pub const map_attrs_lazy_min_size: u32 = 64;

/// Only layer `a // b` when at least one side is at least this large (or
/// already layered/mapped) — small merges (literal `{..} // {..}`) stay eager
/// so the common cheap case keeps its flat single-binary-search lookup.
pub const merge_layer_min_size: u32 = 16;

/// Flatten a layer chain once it gets this deep, so `getAttrValue` walks
/// at most this many overlays and each flatten merges a bounded chain.
const merge_flatten_depth: u16 = 8;

/// 32-byte heap object slot (2 per 64-byte cache line, 128 per 4 KB page).
/// Every arm carries its immutable `ObjectTag` at byte 0 (for `.thunk`, byte 0
/// of `Future.raw`). `Object.tag()` reads byte 0 via a monotonic 64-bit load
/// so concurrent thunk `Future` atomics stay TSan-clean at zero runtime cost.
pub const Object = extern union {
    raw: extern struct {
        header: u64,
        words: [3]u64,
    },
    list: ListSlot,
    mapped_list: MappedListObject,
    gen_list: GenListObject,
    attrs: AttrsObject,
    shaped_attrs: ShapedAttrsObject,
    merge_attrs: MergeAttrsObject,
    mapped_attrs: MappedAttrsObject,
    closure: ClosureSlot,
    builtin_closure: BuiltinClosureSlot,
    thunk: Thunk,
    context_string: ContextStringSlot,
    boxed_int: BoxedIntSlot,
    partial_app: PartialAppSlot,
    heap_string: HeapStringObject,
    heap_string_inline: InlineStringObject,

    pub inline fn zero() Object {
        var obj: Object = undefined;
        @memset(std.mem.asBytes(&obj), 0);
        return obj;
    }

    pub inline fn tag(self: *const Object) ObjectTag {
        return @fromBackingInt(@intCast(@as(u8, @truncate(@atomicLoad(u64, &self.raw.header, .monotonic)))));
    }

    pub inline fn isThunk(self: *const Object) bool {
        return self.tag() == .thunk;
    }

    pub inline fn initList(range: ValueRange) Object {
        var obj = Object.zero();
        obj.list = .{ .range = range };
        return obj;
    }

    pub inline fn initMappedList(base: ObjectId, len: u32, func: Value) Object {
        var obj = Object.zero();
        obj.mapped_list = .{
            .base = base,
            .func = func,
            .slots_raw = 0,
            .flattened_raw = no_flattened_attrs,
            .len = len,
        };
        return obj;
    }

    pub inline fn initGenList(len: u32, func: Value) Object {
        var obj = Object.zero();
        obj.gen_list = .{
            .len = len,
            .func = func,
            .slots_raw = 0,
            .flattened_raw = no_flattened_attrs,
        };
        return obj;
    }

    pub inline fn initAttrs(range: AttrRange, positions: AttrPositions) Object {
        var obj = Object.zero();
        obj.attrs = AttrsObject.init(range, positions);
        return obj;
    }

    pub inline fn initShapedAttrs(
        range: ValueRange,
        shape_id: ShapeId,
        names_segment: u8,
        names_offset: u32,
        positions: AttrPositions,
    ) Object {
        return .{ .shaped_attrs = ShapedAttrsObject.init(range, shape_id, names_segment, names_offset, positions) };
    }

    pub inline fn initMergeAttrs(base: ObjectId, overlay: ObjectId, depth: u16) Object {
        var obj = Object.zero();
        obj.merge_attrs = .{ .depth = depth, .base = base, .overlay = overlay, .flattened_raw = no_flattened_attrs };
        return obj;
    }

    pub inline fn initMappedAttrs(base: ObjectId, func: Value, apply_chunk_id: ChunkId) Object {
        var obj = Object.zero();
        obj.mapped_attrs = .{
            .base = base,
            .func = func,
            .apply_chunk_id = apply_chunk_id,
            .flattened_raw = no_flattened_attrs,
            .slots_raw = 0,
        };
        return obj;
    }

    pub inline fn initClosure(chunk_id: ChunkId, upvalues: ValueRange) Object {
        var obj = Object.zero();
        obj.closure = .{ .chunk_id = chunk_id, .upvalues = upvalues };
        return obj;
    }

    pub inline fn initBuiltinClosure(builtin_id: u16, args: ValueRange) Object {
        var obj = Object.zero();
        obj.builtin_closure = .{ .builtin_id = builtin_id, .args = args };
        return obj;
    }

    pub inline fn initThunk(thunk: Thunk) Object {
        std.debug.assert(@as(u8, @truncate(thunk.future.raw)) == @backingInt(ObjectTag.thunk));
        return .{ .thunk = thunk };
    }

    pub inline fn initContextString(text: InternId, context: AttrRange) Object {
        var obj = Object.zero();
        obj.context_string = .{ .text = text, .context = context };
        return obj;
    }

    pub inline fn initBoxedInt(value: i64) Object {
        var obj = Object.zero();
        obj.boxed_int = .{ .value = value };
        return obj;
    }

    pub inline fn initPartialApp(func: Value, args: ValueRange) Object {
        var obj = Object.zero();
        obj.partial_app = .{ .args = args, .func = func };
        return obj;
    }

    pub inline fn initHeapString(bytes: ByteRange, text_len: u32) Object {
        var obj = Object.zero();
        obj.heap_string = .{ .text_len = text_len, .bytes = bytes };
        return obj;
    }

    pub inline fn initInlineString(inline_str: InlineStringObject) Object {
        var obj = Object.zero();
        obj.heap_string_inline = inline_str;
        return obj;
    }
};

/// `bytes.len` is the size-class-padded allocation (`byteAllocSize`) so
/// churn recycles exact-fit instead of shredding the free pool with split
/// remainders; `text_len` is the string's real length within it.
pub const HeapStringObject = extern struct {
    tag: ObjectTag = .heap_string,
    _pad: [3]u8 = @splat(0),
    text_len: u32,
    bytes: ByteRange,
};

/// Text short enough to live INSIDE the 32-byte object slot: byte 0 is the
/// object tag, byte 1 is `len`, and bytes 2..31 hold up to 30 UTF-8 bytes.
pub const InlineStringObject = extern struct {
    pub const capacity = 30;
    tag: ObjectTag = .heap_string_inline,
    len: u8,
    text: [capacity]u8,

    pub fn slice(self: *const InlineStringObject) []const u8 {
        return self.text[0..self.len];
    }
};

/// Size-class rounding for heap-string byte allocations. Near-uniform
/// alloc/free traffic (a fold's churn) with EXACT lengths fragments the
/// best-fit free list: a 70-byte free range serves a 64-byte request and
/// leaves a 6-byte shard, and the pool degenerates into sub-request-size
/// fragments (measured: 400k free ranges, max len 61, 60% miss rate).
/// Classes make equal-class traffic self-recycling; waste is bounded
/// (<=15/255/4095 bytes per string by band).
fn byteAllocSize(n: u32) u32 {
    if (n <= 256) return (n + 15) & ~@as(u32, 15);
    if (n <= 4096) return (n + 255) & ~@as(u32, 255);
    return (n + 4095) & ~@as(u32, 4095);
}

/// Per-worker thread-local allocation buffer. Each worker reserves a
/// chunk of slots from the global stores under their mutex once, then
/// hands them out lock-free for subsequent ops until the chunk is used.
/// This keeps the hot path off the global mutex on workloads that
/// allocate many small ranges (lists, attrsets, closure upvalues).
///
/// All four range stores TLAB their allocation: a worker reserves a chunk under
/// the store mutex, then hands out slots lock-free. The separate `objects`
/// store does the same and also supports reserving a slot up front
/// (`beginObjectSlot`/`commitObjectSlot`) so a value can learn its own ObjectId
/// before the object exists — how `buildAttrSet` builds the `builtins.builtins`
/// self-reference.
const object_chunk_size: u32 = 8192;
const value_chunk_size: u32 = 8192;
const attr_chunk_size: u32 = 8192;
const attr_position_chunk_size: u32 = 4096;
/// Byte-granular slots: 64 KiB TLABs (comparable byte volume to the
/// 8192-slot value chunks).
const byte_chunk_size: u32 = 65536;

/// Single source of truth for the heap's range side-stores. Everything
/// indexed per-store — the `HeapLocal` reuse-stat arrays, the shared free
/// lists and their max-length hints, the free-list rebalance/coalesce
/// sweeps, reserved-byte accounting, and the collector's sweep coalescer
/// (`collector.RangeBatch`) — derives from this table. Adding a store is
/// adding one row plus the `ObjectHeap`/`HeapLocal` fields the row names.
pub const range_stores = .{
    .{
        .name = "values",
        .Store = ValueStore,
        .Elem = Value,
        .store = "values",
        .chunk = "value",
        .free = "gc_free_values",
        .shared = "gc_shared_free_values",
        .chunk_size = value_chunk_size,
    },
    .{
        .name = "attrs",
        .Store = AttrStore,
        .Elem = AttrEntry,
        .store = "attrs",
        .chunk = "attr",
        .free = "gc_free_attrs",
        .shared = "gc_shared_free_attrs",
        .chunk_size = attr_chunk_size,
    },
    .{
        .name = "attr_pos",
        .Store = AttrPosStore,
        .Elem = AttrPosEntry,
        .store = "attr_positions",
        .chunk = "attr_pos",
        .free = "gc_free_attr_pos",
        .shared = "gc_shared_free_attr_pos",
        .chunk_size = attr_position_chunk_size,
    },
    .{
        .name = "bytes",
        .Store = ByteStore,
        .Elem = u8,
        .store = "bytes",
        .chunk = "byte",
        .free = "gc_free_bytes",
        .shared = "gc_shared_free_bytes",
        .chunk_size = byte_chunk_size,
    },
};

/// Table row index by short store name; comptime-only.
pub fn rangeStoreIndex(comptime name: []const u8) comptime_int {
    inline for (range_stores, 0..) |row, i| {
        if (comptime std.mem.eql(u8, row.name, name)) return i;
    }
    @compileError("unknown range store: " ++ name);
}

const LocalSlice = struct { segment: u32, offset: u32, len: u32 };

const LocalChunk = struct {
    segment: u32 = 0,
    cursor: u32 = 0,
    end: u32 = 0,

    fn fits(self: LocalChunk, n: u32) bool {
        return self.cursor + n <= self.end;
    }

    fn take(self: *LocalChunk, n: u32) LocalSlice {
        const r: LocalSlice = .{ .segment = self.segment, .offset = self.cursor, .len = n };
        self.cursor += n;
        return r;
    }
};

pub const HeapLocal = struct {
    object: LocalChunk = .{},
    value: LocalChunk = .{},
    attr: LocalChunk = .{},
    attr_pos: LocalChunk = .{},
    byte: LocalChunk = .{},
    /// Monotonic count of thunks this worker has created. One plain add
    /// on a cache line the allocation already touches; used by the
    /// sibling-sweep diagnostics (`FIX_SIBLING_LOG`) to attribute
    /// evaluation cascades to individual speculative member forces.
    thunks_created: u64 = 0,
    /// Creation-context flag: true while the fiber currently running on
    /// this worker thread is doing SPECULATIVE work (any
    /// `forceValueSpeculative`, including nested import VMs it spawns),
    /// false on the demand chain. Maintained by `Worker.runFiber` (from
    /// the resumed fiber's `vm.speculation.active`) and toggled by
    /// `forceValueSpeculative` itself. Single-writer (the owning thread);
    /// read at thunk creation to tag demand-created thunks for the
    /// `-Dprof-main` creation-context probe.
    spec_ctx: bool = false,
    /// Incremental evaluation: the footprint accumulator of the computation
    /// running on this worker thread (see runtime/incremental.zig). Points at
    /// the running fiber's accumulator, installed by `Worker.runFiber` on
    /// every resume like `spec_ctx`; null means `inc_default` (work outside
    /// any evaluator fiber).
    inc_acc: ?*incremental.Footprint = null,
    inc_default: incremental.Footprint = 0,
    /// Likewise the running computation's dependency-edge buffer (frames
    /// push and truncate it LIFO; see vm/force.zig `IncFrame`).
    inc_edges: ?*std.ArrayListUnmanaged(incremental.Edge) = null,
    inc_edges_default: std.ArrayListUnmanaged(incremental.Edge) = .empty,
    /// Likewise the running computation's nominal-reuse naming state.
    inc_naming: ?*incremental.Naming = null,
    inc_naming_default: incremental.Naming = .{},
    /// This worker's bump buffer into the incremental edge store.
    inc_edge_tlab: incremental.EdgeStore.Tlab = .{},

    // Per-worker reclamation caches. Minor sweep returns each allocation
    // worker's dead storage to that same worker, then the STW coordinator
    // publishes unused entries to shared overflow. Only the owning mutator
    // reads/writes these lists outside a collection, so allocation and
    // thunk-spill release need no local lock or peer probes.
    gc_free_objects: std.ArrayListUnmanaged(ObjectId) = .empty,
    gc_free_values: RangeFreeList = .{},
    gc_free_attrs: RangeFreeList = .{},
    gc_free_attr_pos: RangeFreeList = .{},
    gc_free_bytes: RangeFreeList = .{},
    /// Old objects that gained a young reference since the last minor. The
    /// worker-owned write barrier appends without locking; the next stop-the-
    /// world mark drains and clears the list.
    gc_remset: std.ArrayListUnmanaged(ObjectId) = .empty,
    /// This worker's young objects since the last minor (every id from
    /// `beginObjectSlot`, including reused slots). The STW minor iterates
    /// exactly these — O(young) — and clears the list. Reuse- and TLAB-tail-
    /// safe, unlike an id-range frontier.
    gc_young_slots: std.ArrayListUnmanaged(ObjectId) = .empty,
    /// Pacer bytes allocated on this worker not yet published to
    /// `collection.alloc_since_gc`. Single-writer; reset at STW.
    gc_alloc_pending: u64 = 0,
    /// Range-reuse diagnostics, indexed by `range_stores` row. Single-writer
    /// (this worker's allocation path), read only after evaluation has
    /// quiesced for `--mem-report`.
    range_reuse_exact: [range_stores.len]u64 = @splat(0),
    range_reuse_split: [range_stores.len]u64 = @splat(0),
    range_reuse_miss: [range_stores.len]u64 = @splat(0),
    range_reuse_miss_slots: [range_stores.len]u64 = @splat(0),
    range_fresh_refills: [range_stores.len]u64 = @splat(0),
    range_fresh_slots: [range_stores.len]u64 = @splat(0),
    object_reuse_hits: u64 = 0,
    object_reuse_misses: u64 = 0,
    object_fresh_refills: u64 = 0,
    /// Per-worker direct-mapped L1 caches for static literal sites and merge
    /// plans (allocated lazily on first use). Zero atomics on hit and inline
    /// `names_segment`/`names_offset` to skip `ShapeTable.entries` on every hit.
    shape_site_l1: ?*[shapes_mod.site_l1_len]shapes_mod.LocalSiteEntry = null,
    merge_plan_l1: ?*[shapes_mod.plan_l1_len]shapes_mod.LocalPlanEntry = null,

    fn deinit(self: *HeapLocal, allocator: std.mem.Allocator) void {
        if (self.shape_site_l1) |p| allocator.destroy(p);
        if (self.merge_plan_l1) |p| allocator.destroy(p);
        self.inc_edges_default.deinit(allocator);
        self.gc_free_objects.deinit(allocator);
        inline for (range_stores) |row|
            @field(self, row.free).deinit(allocator);
        self.gc_remset.deinit(allocator);
        self.gc_young_slots.deinit(allocator);
    }
};

/// GC collect hook. The heap can't reach the
/// evaluator's roots, so the evaluator registers a mark+sweep callback the
/// heap fires from `gcRunCollect` at a safepoint. Type-erased to keep the
/// heap free of an `eval`/`gc` import cycle. `collector_id` is the worker
/// that won the collection (its marker slot in the parallel mark).
pub const GcHook = struct {
    ctx: *anyopaque,
    sample: *const fn (*anyopaque, collector_id: u8) void,
};

pub const HeapCollectionState = struct {
    hook: ?GcHook = null,
    /// Safepoint poll byte: `poll_root_active` (transient rooting is live;
    /// set at arming or eval start, world stopped) and `poll_collect` (an
    /// advisory collection request, raised by any worker crossing a
    /// threshold, cleared with the world stopped). One byte so a native loop
    /// that re-roots its accumulator every step tests both with the single
    /// load `rootKeep` already paid for (`force.rootReplaceAtSafepoint`).
    /// Atomic: a plain byte load on x86, TSan-clean.
    poll: std.atomic.Value(u8) = .init(0),
    /// Pre-arming trigger only: reserved bytes at which the safepoint arms
    /// tracking (`collector.armLazy`). Disarmed (maxInt) once armed — from
    /// then on the allocation pacer below decides.
    /// Atomic: helpers already running (import prefetch) read it at TLAB
    /// refill while the main thread installs the policy.
    threshold_bytes: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    /// Pre-arming trigger for large ranges (at least
    /// `ObjectHeap.gc_large_range_bytes`). Bytes of such reservations so far;
    /// arming is requested once this reaches `pacing.large_arm_bytes`. See
    /// `collector.Pacing.large_arm_bytes`.
    large_reserved_bytes: std.atomic.Value(u64) = .init(0),
    /// Validation override (`FIX_GC_STEP_MB`): collect every this many bytes
    /// of allocation, ignoring the pacer.
    step_bytes: u64 = 0,
    /// Optional soft heap limit (`--gc-budget`); 0 = none.
    limit_bytes: u64 = 0,
    /// Pacer parameters (see `collector.Pacing`).
    pacing: @import("heap/collector.zig").Pacing = .{},
    /// A collection policy is installed (false: never collect, bump-only).
    policy_enabled: bool = false,
    disable_reuse: bool = false,
    report: GcReportState = .{},
    /// Allocation pacer. Bytes allocated since the last collection, flushed
    /// from per-worker `HeapLocal.gc_alloc_pending` in coarse increments.
    alloc_since_gc: std.atomic.Value(u64) = .init(0),
    /// `alloc_since_gc` value that requests the next collection. Written with
    /// the world stopped (or at policy install); read by allocating workers.
    alloc_trigger: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    /// Estimated live bytes in the old generation: the full live set after a
    /// major, plus each later minor's survivors.
    old_bytes: u64 = 0,
    /// `old_bytes` as of the last major (or arming). The next collection is a
    /// major once the old generation has grown by `gc_major_growth` of this.
    old_bytes_at_major: u64 = 0,
    collect_enabled: bool = false,
    track_from: ObjectId = 0,
    bootstrap_end: ObjectId = 0,
    root_always: bool = false,
    alloc_bits: []u64 = &.{},
    old_bits: []u64 = &.{},
    minor_sweep_open: std.atomic.Value(bool) = .init(false),
    minor_sweep_next: std.atomic.Value(u32) = .init(0),
    minor_sweep_done: std.atomic.Value(u32) = .init(0),
    minor_sweep_count: u32 = 0,
    mark_slot: std.atomic.Value(u32) = .init(0),
    /// Set before opening a parallel full mark so helpers skip the minor-only
    /// young-list sweep after they drain their marker slot. The mark-open
    /// release/acquire handshake publishes this non-atomic phase bit.
    collecting_major: bool = false,
    minor_sweep_promoted: std.atomic.Value(u64) = .init(0),
    minor_sweep_freed: std.atomic.Value(u64) = .init(0),

    /// The collection request is the low bit and rooting the next one, so
    /// "rooting is live" is `poll >= poll_root_active`: one compare against
    /// memory, as cheap as the plain flag it replaced on the rooting hot paths.
    pub const poll_collect: u8 = 1;
    pub const poll_root_active: u8 = 2;

    /// Unordered: a polled hint needs no ordering, and unlike a monotonic
    /// load it folds into the compare (`cmpb $imm, mem`) on x86.
    pub inline fn pollBits(self: *const HeapCollectionState) u8 {
        return self.poll.load(.unordered);
    }

    /// Transient rooting (temp roots, force chain) is live.
    pub inline fn rootActive(self: *const HeapCollectionState) bool {
        return self.pollBits() >= poll_root_active;
    }

    /// World stopped (or before evaluation starts).
    pub fn setRootActive(self: *HeapCollectionState, on: bool) void {
        if (on) _ = self.poll.fetchOr(poll_root_active, .monotonic) else _ = self.poll.fetchAnd(~poll_root_active, .monotonic);
    }

    pub inline fn collectRequested(self: *const HeapCollectionState) bool {
        return self.pollBits() & poll_collect != 0;
    }

    /// Raise the advisory request. Cold (threshold crossings); skips the RMW
    /// when already raised.
    pub fn requestCollect(self: *HeapCollectionState) void {
        if (!self.collectRequested()) _ = self.poll.fetchOr(poll_collect, .monotonic);
    }

    /// World stopped.
    pub fn clearCollectRequest(self: *HeapCollectionState) void {
        _ = self.poll.fetchAnd(~poll_collect, .monotonic);
    }
};

pub const ObjectHeap = struct {
    pub const ObjectSnapshot = inspection.ObjectSnapshot;
    pub const Counts = inspection.Counts;
    pub const Stats = inspection.Stats;

    allocator: std.mem.Allocator,
    /// Unique owner for immutable failures borrowed by thunks, imports, and
    /// fiber exception carriers. Lives exactly as long as this heap.
    failure_store: FailureStore,
    objects: ObjectStore,
    values: ValueStore,
    effect_groups: EffectGroups = .{},
    attrs: AttrStore,
    attr_positions: AttrPosStore,
    bytes: ByteStore,
    /// One entry per worker (including the main thread). Indexed by
    /// `worker_id_mod.currentId()`.
    worker_locals: []HeapLocal,
    /// Demand-sibling sweep dedup (`FIX_SIBLING`): one atomic bit per hashed
    /// ObjectId. This lives OUTSIDE the object store because attrs objects
    /// are copied by value on every lookup — a mutable byte inside the union
    /// is a data race with those plain reads (caught by TSan on real
    /// workloads). The filter is approximate by design: a hash collision or
    /// a GC-recycled id can skip one prefetch or admit one duplicate sweep,
    /// both benign (sweep tasks are idempotent via the per-thunk claim CAS).
    sweep_filter: []std.atomic.Value(u64),
    /// Cross-worker overflow for reclaimed object ids. Mutators refill their
    /// lock-free local stack in large batches, so imbalance costs one lock per
    /// thousands of allocations rather than one lock (plus peer probes) per
    /// allocation. Collection publishes local leftovers here at STW.
    gc_shared_free_objects: std.ArrayListUnmanaged(ObjectId),
    /// Borrowed free object ids from a `MAP_PRIVATE`-mapped heap image, loaded
    /// lazily on first GC/save instead of eagerly copying millions of ids and
    /// scattering COW writes across the clean image on small resumed edits.
    deferred_free_objects: []const ObjectId = &.{},
    /// Borrowed free ranges per range store from a mapped heap image.
    deferred_free_ranges: [range_stores.len][]const DeferredFreeRange = @splat(&.{}),
    gc_shared_free_mu: sync.SpinMutex,
    gc_shared_free_count: std.atomic.Value(usize),
    /// Central overflow for range classes. Worker-local lists are mutator
    /// caches; collection publishes their leftovers here, and mutators refill
    /// a compatible class in batches. The per-store maximum is a stable
    /// lock-avoidance hint between collections/refills.
    gc_shared_free_values: RangeFreeList,
    gc_shared_free_attrs: RangeFreeList,
    gc_shared_free_attr_pos: RangeFreeList,
    gc_shared_free_bytes: RangeFreeList,
    gc_shared_free_range_mu: sync.SpinMutex,
    gc_shared_free_range_max: [range_stores.len]std.atomic.Value(u32),
    /// Unique-per-init id for cache invalidation. Same trick as the
    /// intern table: thread-local caches outlive an Engine, and the
    /// allocator can reuse heap addresses, so a stale slot would match
    /// pointer equality even though it refers to a freed heap.
    token: u64,
    /// Incremental-evaluation tables (null unless enabled; see
    /// `enableIncremental`).
    incremental: ?*incremental.Tables = null,
    /// Collection policy, barriers, bitmaps, and parallel minor-sweep state.
    collection: HeapCollectionState,
    /// Shared immutable singletons for `[]` and `{}`: every empty list/attrs
    /// literal (and every builtin that produces one) returns these ids instead
    /// of allocating a fresh slot. Both are created once by
    /// `ensureEmptySingletons` at bootstrap — before GC arming, so they land
    /// below `collection.bootstrap_end` and the collector pins them for the
    /// heap's lifetime (never marked-out, never swept). Lists and attrsets are
    /// immutable, so sharing is safe: value equality is unaffected (and the
    /// `asObjectId() == asObjectId()` fast path now fires for `[] == []` /
    /// `{} == {}`), and the value printer already renders empty containers in
    /// full *before* its «repeated» identity check (see `print.writeList`).
    /// Null until bootstrapped: direct-heap unit tests that skip the bootstrap
    /// keep the old fresh-allocation behavior.
    empty_list_id: ?ObjectId = null,
    empty_attrs_id: ?ObjectId = null,
    /// Object-slot `[start, end)` ranges reserved into a worker TLAB but
    /// discarded (never filled) when `armTracking` reset the TLABs at GC
    /// arming. They sit below the tracking floor — pinned, never reused — so
    /// the heap census (`stats`, `objectSnapshot`, `usage`) must exclude them;
    /// otherwise their zeroed memory reads as live empty `[ ]` (the object
    /// union's tag-0 variant). See `discardObjectTLABs`.
    discarded_object_tails: std.ArrayListUnmanaged([2]ObjectId) = .empty,
    /// Intrusive list of live `MappedAttrsSlots` tables owned by `.mapped_attrs`
    /// objects. Unlinked and freed on GC sweep (`freeMappedSlots`) and drained
    /// wholesale in `ObjectHeap.deinit`.
    mapped_slots_mu: sync.SpinMutex = .{},
    mapped_slots_head: ?*MappedAttrsSlots = null,
    /// Interned attrset shapes, cached merge plans, and lazy lex orders.
    shapes: shapes_mod.ShapeTable = undefined,

    pub const DeferredFreeRange = extern struct {
        segment: u32,
        offset: u32,
        len: u32,
    };

    pub fn init(allocator: std.mem.Allocator, worker_count: u8) !ObjectHeap {
        return initWithMemoryPolicy(allocator, worker_count, null);
    }

    pub fn initWithMemoryPolicy(
        allocator: std.mem.Allocator,
        worker_count: u8,
        huge_policy: ?*hugetlb.Policy,
    ) !ObjectHeap {
        var objects = try ObjectStore.initWithPolicy(huge_policy);
        errdefer objects.deinit(allocator);
        var values: ValueStore = .empty;
        values.setHugePolicy(huge_policy);
        var attrs: AttrStore = .empty;
        attrs.setHugePolicy(huge_policy);
        var attr_positions: AttrPosStore = .empty;
        attr_positions.setHugePolicy(huge_policy);
        var bytes: ByteStore = .empty;
        bytes.setHugePolicy(huge_policy);
        const locals = try allocator.alloc(HeapLocal, @max(worker_count, 1));
        errdefer allocator.free(locals);
        for (locals) |*l| l.* = .{};
        const sweep_filter = try allocator.alloc(std.atomic.Value(u64), sweep_filter_words);
        for (sweep_filter) |*word| word.* = .init(0);
        return .{
            .allocator = allocator,
            .failure_store = FailureStore.init(allocator),
            .objects = objects,
            .values = values,
            .attrs = attrs,
            .attr_positions = attr_positions,
            .bytes = bytes,
            .worker_locals = locals,
            .sweep_filter = sweep_filter,
            .gc_shared_free_objects = .empty,
            .gc_shared_free_mu = .{},
            .gc_shared_free_count = .init(0),
            .gc_shared_free_values = .{},
            .gc_shared_free_attrs = .{},
            .gc_shared_free_attr_pos = .{},
            .gc_shared_free_bytes = .{},
            .gc_shared_free_range_mu = .{},
            .gc_shared_free_range_max = @splat(.init(0)),
            .token = next_heap_token.fetchAdd(1, .monotonic),
            .collection = .{},
            .shapes = shapes_mod.ShapeTable.init(),
        };
    }

    pub fn deinit(self: *ObjectHeap) void {
        self.shapes.deinit(self.allocator);
        if (self.incremental) |inc| {
            inc.deinit(self.allocator);
            self.allocator.destroy(inc);
        }
        self.effect_groups.deinit(self.allocator);
        self.failure_store.deinit();
        {
            var cursor = self.mapped_slots_head;
            while (cursor) |node| {
                const next = node.next;
                node.entries.deinit(self.allocator);
                self.allocator.destroy(node);
                cursor = next;
            }
            self.mapped_slots_head = null;
        }
        self.discarded_object_tails.deinit(self.allocator);
        self.allocator.free(self.collection.alloc_bits);
        self.allocator.free(self.collection.old_bits);
        for (self.worker_locals) |*l| l.deinit(self.allocator);
        self.allocator.free(self.worker_locals);
        self.allocator.free(self.sweep_filter);
        self.gc_shared_free_objects.deinit(self.allocator);
        inline for (range_stores) |row|
            @field(self, row.shared).deinit(self.allocator);
        self.bytes.deinit(self.allocator);
        self.attr_positions.deinit(self.allocator);
        self.attrs.deinit(self.allocator);
        self.values.deinit(self.allocator);
        self.objects.deinit(self.allocator);
    }

    /// Whether allocation tracking has armed and heap-owned transient values
    /// can actually be reclaimed. Before this point a GC-able string costs an
    /// object forever, just like an interned string, but without deduplication.
    pub inline fn collectionEnabled(self: *const ObjectHeap) bool {
        return self.collection.collect_enabled;
    }

    /// Retain a terminal runtime failure for as long as the heap lives.
    pub fn captureFailure(
        self: *ObjectHeap,
        err_value: anyerror,
        message: []const u8,
        frames: []const FailureFrame,
    ) FailureRef {
        return self.failure_store.captureOrigin(err_value, message, frames);
    }

    /// Retain one immutable context layer without exposing the backing store.
    pub fn addFailureContext(self: *ObjectHeap, cause: FailureRef, message: []const u8) FailureRef {
        return self.failure_store.addContext(cause, message);
    }

    /// Append the discarded-TLAB tails to an object-store `SkipSet` (from
    /// `collectUnfilled(.object)`) so slot scans skip their zeroed payload.
    /// Both lists are bounded by worker count, so the fixed `SkipSet` capacity
    /// is never a constraint in practice; excess is dropped defensively.
    pub fn addDiscardedObjectTails(self: *const ObjectHeap, set: *SkipSet) void {
        for (self.discarded_object_tails.items) |r| {
            if (set.len >= set.starts.len) break;
            set.starts[set.len] = r[0];
            set.ends[set.len] = r[1];
            set.len += 1;
        }
    }

    /// One past every object allocated so far, when that is a point all later
    /// allocations lie at or above: no partly used object chunk, or exactly
    /// one that is the last reserved (its cursor). Null otherwise.
    pub fn allocatedObjectsEnd(self: *const ObjectHeap) ?ObjectId {
        const count = self.objects.count();
        var open: ?ObjectId = null;
        var partial: usize = 0;
        for (self.worker_locals) |*l| {
            if (l.object.end <= l.object.cursor) continue;
            partial += 1;
            if (ObjectStore.globalIdOf(l.object.segment, l.object.end) == count)
                open = ObjectStore.globalIdOf(l.object.segment, l.object.cursor);
        }
        return switch (partial) {
            0 => count,
            1 => open,
            else => null,
        };
    }

    /// Discard every worker's partially-used object TLAB at GC arming: the
    /// reserved ids below the new tracking boundary must not be handed out
    /// again (so subsequent allocations enter the young-slot lists). Record
    /// each discarded `[cursor, end)` tail first — those slots stay reserved
    /// but forever unfilled, and `stats`/`objectSnapshot` must exclude them or
    /// they masquerade as live empty lists. Called at STW by `armTracking`.
    pub fn discardObjectTLABs(self: *ObjectHeap) void {
        for (self.worker_locals) |*l| {
            if (l.object.end > l.object.cursor) {
                const start = ObjectStore.globalIdOf(l.object.segment, l.object.cursor);
                const end = ObjectStore.globalIdOf(l.object.segment, l.object.end);
                self.discarded_object_tails.append(self.allocator, .{ start, end }) catch {};
            }
            l.object = .{};
        }
    }

    /// Attach borrowed free-list slices from a retained `MAP_PRIVATE` heap
    /// image without copying or scattering them into live free structures until
    /// a GC or save actually needs them.
    pub fn setDeferredFreeLists(
        self: *ObjectHeap,
        free_objects: []const ObjectId,
        free_ranges: [range_stores.len][]const DeferredFreeRange,
    ) void {
        self.deferred_free_objects = free_objects;
        self.deferred_free_ranges = free_ranges;
    }

    /// Materialize any deferred heap-image free lists into the shared free
    /// structures (world stopped: GC arm/collect, `gc_debug` bitmap setup, or
    /// image save). Idempotent.
    pub fn ensureImageFreeListsLoaded(self: *ObjectHeap) void {
        if (self.deferred_free_objects.len != 0) {
            self.gc_shared_free_objects.appendSlice(self.allocator, self.deferred_free_objects) catch @panic("image free objects load OOM");
            self.gc_shared_free_count.store(self.gc_shared_free_objects.items.len, .release);
            self.deferred_free_objects = &.{};
        }
        inline for (range_stores, 0..) |row, i| {
            if (self.deferred_free_ranges[i].len != 0) {
                for (self.deferred_free_ranges[i]) |r| {
                    @field(self, row.shared).push(self.allocator, r.segment, r.offset, r.len);
                }
                self.gc_shared_free_range_max[i].store(@field(self, row.shared).maxLen(), .release);
                self.deferred_free_ranges[i] = &.{};
            }
        }
    }

    /// Ids of object slots currently on a free list or reserved-but-unfilled
    /// (their contents are stale/uninitialized). Caller owns the result; world stopped.
    pub fn freeObjectBits(self: *const ObjectHeap, allocator: std.mem.Allocator) !std.DynamicBitSetUnmanaged {
        const n = self.objects.count();
        var bits = try std.DynamicBitSetUnmanaged.initEmpty(allocator, n);
        for (self.deferred_free_objects) |id| if (id < n) bits.set(id);
        for (self.gc_shared_free_objects.items) |id| if (id < n) bits.set(id);
        for (self.worker_locals) |*local| {
            for (local.gc_free_objects.items) |id| if (id < n) bits.set(id);
            if (local.object.end > local.object.cursor) {
                const lo = ObjectStore.globalIdOf(local.object.segment, local.object.cursor);
                const hi = @min(n, ObjectStore.globalIdOf(local.object.segment, local.object.end));
                if (hi > lo) bits.setRangeValue(.{ .start = lo, .end = hi }, true);
            }
        }
        for (self.discarded_object_tails.items) |tail| {
            const lo = @min(n, tail[0]);
            const hi = @min(n, tail[1]);
            if (hi > lo) bits.setRangeValue(.{ .start = lo, .end = hi }, true);
        }
        if (comptime gc_debug) if (self.collection.collect_enabled) {
            var id = self.gcSweepFloor();
            while (id < n) : (id += 1) {
                if (!self.gcAllocBitSet(id)) bits.set(id);
            }
        };
        return bits;
    }

    /// Image save (world stopped): copy borrowed, compiler-owned attr
    /// positions into the heap's own store, so the object carries no
    /// process-local pointer. The copy is owned by the attrset like any
    /// dynamically built positions.
    pub fn internalizeAttrPositions(self: *ObjectHeap, attrs: *AttrsObject) !void {
        const pos = attrs.attrPositions();
        if (!pos.isBorrowed()) return;
        const len = pos.len;
        const src = pos.storage.borrowed[0..len];
        const range = try self.reserveAttrPositionsLocal(len);
        @memcpy(self.attr_positions.sliceMut(range), src);
        attrs.setPositions(AttrPositions.fromRange(range));
    }

    pub fn internalizeShapedAttrPositions(self: *ObjectHeap, attrs: *ShapedAttrsObject) !void {
        const pos = attrs.attrPositions();
        if (!pos.isBorrowed()) return;
        const len = pos.len;
        const src = pos.storage.borrowed[0..len];
        const range = try self.reserveAttrPositionsLocal(len);
        @memcpy(self.attr_positions.sliceMut(range), src);
        attrs.setPositions(AttrPositions.fromRange(range));
    }

    /// Image save (world stopped): convert a live `*MappedAttrsSlots` table
    /// into a process-independent sorted `AttrRange` packed into `slots_raw`
    /// (bit 0 == 1) and free the heap-allocated map. Returns false only if
    /// the reserved `AttrRange` exceeds the 63-bit packed representation.
    fn internalizeSparseSlots(self: *ObjectHeap, flattened_raw: *const ObjectId, slots_raw: *usize) !bool {
        const raw = @atomicLoad(usize, slots_raw, .monotonic);
        if (raw == 0 or (raw & MappedAttrsObject.persisted_slots_tag) != 0) return true;
        const slots: *MappedAttrsSlots = @ptrFromInt(raw);
        if (@atomicLoad(ObjectId, flattened_raw, .monotonic) != no_flattened_attrs) {
            slots_raw.* = 0;
            self.freeMappedSlots(slots);
            return true;
        }
        const persisted_len: usize = slots.persisted.len;
        const entries_len: usize = slots.entries.count();
        const total_len = persisted_len + entries_len;
        if (total_len == 0) {
            slots_raw.* = 0;
            self.freeMappedSlots(slots);
            return true;
        }
        const range = try self.reserveAttrsLocal(@intCast(total_len));
        const packed_raw = MappedAttrsObject.packSlotsRange(range) orelse return false;
        const dst = self.attrsViewMutOf(range);
        var out_i: usize = 0;
        if (persisted_len != 0) {
            const pv = self.attrsViewOf(slots.persisted);
            @memcpy(dst.names[0..persisted_len], pv.names);
            @memcpy(dst.values[0..persisted_len], pv.values);
            out_i = persisted_len;
        }
        var it = slots.entries.iterator();
        while (it.next()) |kv| {
            dst.names[out_i] = kv.key_ptr.*;
            dst.values[out_i] = kv.value_ptr.*;
            out_i += 1;
        }
        self.sortAttrs(range);
        slots_raw.* = packed_raw;
        self.freeMappedSlots(slots);
        return true;
    }

    pub fn internalizeMappedSlots(self: *ObjectHeap, mapped: *MappedAttrsObject) !bool {
        return self.internalizeSparseSlots(&mapped.flattened_raw, &mapped.slots_raw);
    }

    pub fn internalizeMappedListSlots(self: *ObjectHeap, mapped: *MappedListObject) !bool {
        return self.internalizeSparseSlots(&mapped.flattened_raw, &mapped.slots_raw);
    }

    pub fn internalizeGenListSlots(self: *ObjectHeap, gen: *GenListObject) !bool {
        return self.internalizeSparseSlots(&gen.flattened_raw, &gen.slots_raw);
    }

    /// Image save (world stopped): hand every reserved-but-unfilled object
    /// slot — current worker chunks and the tails discarded at arming — to
    /// the shared free list, so the image describes each slot as live or free.
    pub fn gcRetireObjectChunks(self: *ObjectHeap) void {
        self.discardObjectTLABs();
        // Slots below the sweep floor (a tail retired when the bootstrap set
        // closed) must stay unused: an object placed there would be pinned.
        const floor = self.gcSweepFloor();
        for (self.discarded_object_tails.items) |tail| {
            var id = @max(tail[0], floor);
            while (id < tail[1]) : (id += 1) self.gc_shared_free_objects.append(self.allocator, id) catch return;
        }
        self.discarded_object_tails.clearRetainingCapacity();
        self.gc_shared_free_count.store(self.gc_shared_free_objects.items.len, .release);
    }

    pub fn objectSnapshot(self: *const ObjectHeap, allocator: std.mem.Allocator) !ObjectSnapshot {
        const high_water = self.objects.count();
        const words = (@as(usize, high_water) + 63) >> 6;
        const bits = try allocator.alloc(u64, words);
        @memset(bits, ~@as(u64, 0));
        if (words > 0 and high_water & 63 != 0) {
            bits[words - 1] = (@as(u64, 1) << @intCast(high_water & 63)) - 1;
        }

        const unfilled = self.collectUnfilled(.object);
        for (unfilled.starts[0..unfilled.len], unfilled.ends[0..unfilled.len]) |start, end| {
            clearSnapshotRange(bits, start, @min(end, high_water));
        }
        // Object TLAB tails discarded at GC arming: reserved, never filled.
        for (self.discarded_object_tails.items) |r| {
            clearSnapshotRange(bits, r[0], @min(r[1], high_water));
        }
        for (self.worker_locals) |*local| {
            for (local.gc_free_objects.items) |id| clearSnapshotBit(bits, id);
        }
        for (self.deferred_free_objects) |id| clearSnapshotBit(bits, id);
        for (self.gc_shared_free_objects.items) |id| clearSnapshotBit(bits, id);

        // In the detector build reclaimed ids deliberately never enter a free
        // list. Its authoritative allocation bitmap supplies those holes.
        if (comptime gc_debug) if (self.collection.collect_enabled) {
            const floor = self.gcSweepFloor();
            var id = floor;
            while (id < high_water) : (id += 1) {
                if (!self.gcAllocBitSet(id)) clearSnapshotBit(bits, id);
            }
        };

        var live: u32 = 0;
        for (bits) |word| live += @intCast(@popCount(word));
        return .{ .allocator = allocator, .live_bits = bits, .high_water = high_water, .live_count = live };
    }

    /// Live-slot bitmap for a range-allocated store (values/attrs/attr_positions),
    /// mirroring `objectSnapshot`: every reserved id minus GC-freed ranges minus
    /// each worker's unfilled TLAB tail. Lets the explorer browse only the real
    /// records instead of the reserved backing capacity. Reuses `ObjectSnapshot`
    /// (a plain id bitmap).
    fn rangeStoreSnapshot(
        self: *const ObjectHeap,
        allocator: std.mem.Allocator,
        comptime StoreT: type,
        comptime store_field: []const u8,
        comptime local_free_field: []const u8,
        comptime shared_free_field: []const u8,
        comptime tlab_field: []const u8,
    ) !ObjectSnapshot {
        const high_water = @field(self, store_field).count();
        const words = (@as(usize, high_water) + 63) >> 6;
        const bits = try allocator.alloc(u64, words);
        @memset(bits, ~@as(u64, 0));
        if (words > 0 and high_water & 63 != 0) {
            bits[words - 1] = (@as(u64, 1) << @intCast(high_water & 63)) - 1;
        }

        if (high_water > 0) {
            const freed = try allocator.alloc(u64, words);
            defer allocator.free(freed);
            @memset(freed, 0);
            @field(self, shared_free_field).markBitmap(StoreT, freed, high_water);
            for (self.worker_locals) |*local| @field(local, local_free_field).markBitmap(StoreT, freed, high_water);
            for (bits, freed) |*b, f| b.* &= ~f;
        }

        for (self.worker_locals) |*local| {
            const chunk = @field(local, tlab_field);
            if (chunk.cursor >= chunk.end) continue;
            const start = StoreT.globalIdOf(chunk.segment, chunk.cursor);
            const end = StoreT.globalIdOf(chunk.segment, chunk.end);
            clearSnapshotRange(bits, start, @min(end, high_water));
        }

        var live: u32 = 0;
        for (bits) |word| live += @intCast(@popCount(word));
        return .{ .allocator = allocator, .live_bits = bits, .high_water = high_water, .live_count = live };
    }

    pub fn valueSnapshot(self: *const ObjectHeap, allocator: std.mem.Allocator) !ObjectSnapshot {
        return self.rangeStoreSnapshot(allocator, ValueStore, "values", "gc_free_values", "gc_shared_free_values", "value");
    }

    pub fn attrSnapshot(self: *const ObjectHeap, allocator: std.mem.Allocator) !ObjectSnapshot {
        return self.rangeStoreSnapshot(allocator, AttrStore, "attrs", "gc_free_attrs", "gc_shared_free_attrs", "attr");
    }

    pub fn attrPosSnapshot(self: *const ObjectHeap, allocator: std.mem.Allocator) !ObjectSnapshot {
        return self.rangeStoreSnapshot(allocator, AttrPosStore, "attr_positions", "gc_free_attr_pos", "gc_shared_free_attr_pos", "attr_pos");
    }

    pub fn inspectObject(self: *const ObjectHeap, snapshot: *const ObjectSnapshot, id: ObjectId) !ObjectInfo {
        return inspection.objectInfo(self, snapshot, id);
    }

    fn clearSnapshotBit(bits: []u64, id: ObjectId) void {
        const word = id >> 6;
        if (word >= bits.len) return;
        bits[word] &= ~(@as(u64, 1) << @intCast(id & 63));
    }

    fn clearSnapshotRange(bits: []u64, start: ObjectId, end: ObjectId) void {
        var id = start;
        while (id < end) : (id += 1) clearSnapshotBit(bits, id);
    }

    /// Constant-time backing-store reservation counts for interactive
    /// inspection. Unlike `stats`, this does not walk object/value slots.
    pub fn counts(self: *const ObjectHeap) Counts {
        return .{
            .objects = self.objects.count(),
            .values = self.values.count(),
            .attrs = self.attrs.count(),
            .attr_positions = self.attr_positions.count(),
            .bytes = self.bytes.count(),
        };
    }

    /// Direct access to a store slot by id, for the VM explorer's per-record
    /// browsing. Ids below `count()` sit in allocated segments (dense append),
    /// so a slot may hold current or GC-stale data — the explorer labels it as a
    /// raw store slot rather than claiming reachability.
    pub fn valueAt(self: *const ObjectHeap, id: u32) ?*const Value {
        if (id >= self.values.count()) return null;
        var next: u32 = id + 1;
        return self.values.getIfAllocated(id, &next);
    }

    pub fn attrAt(self: *const ObjectHeap, id: u32) ?AttrEntry {
        if (id >= self.attrs.count()) return null;
        var next: u32 = id + 1;
        const value = self.attrs.getIfAllocated(id, &next) orelse return null;
        const name = self.attrs.getSecondAssume(id);
        return .{ .name = name, .value = value.* };
    }

    pub fn attrPosAt(self: *const ObjectHeap, id: u32) ?*const AttrPosEntry {
        if (id >= self.attr_positions.count()) return null;
        var next: u32 = id + 1;
        return self.attr_positions.getIfAllocated(id, &next);
    }

    /// Aggregate runtime stats. Safe only when there are no concurrent
    /// writers — the inspector calls this once evaluation has finished.
    pub fn stats(self: *const ObjectHeap) Stats {
        return inspection.stats(self);
    }

    // ---- `-Dprof-main` demand-prediction censuses ----
    //
    // Exit-time heap walks report:
    //   - creation census: thunks by creation context (demand chain vs.
    //     speculative work) × final observation state — the selection
    //     precision of creation-context speculation policy.
    //   - sibling census: for attrsets with >= 1 demanded member, what
    //     fraction of their thunk members is ever demanded — the junk
    //     ratio of a "first member access sweeps the siblings" prefetch.
    // Print-only; compiled out unless `-Dprof-main`.

    pub fn profCreationCensus(self: *const ObjectHeap) void {
        inspection.creationCensus(self);
    }

    pub fn profSiblingCensus(self: *const ObjectHeap) void {
        inspection.siblingCensus(self);
    }

    pub const Store = enum { object, value, attr };
    pub const SkipSet = struct {
        starts: [256]u32 = undefined,
        ends: [256]u32 = undefined,
        len: usize = 0,

        /// If `id` falls inside an unfilled range, returns the first
        /// filled id past it; otherwise null. Callers use the returned id
        /// to skip the loop forward (subtract 1 to compensate for the
        /// loop's increment).
        pub fn skipPast(self: SkipSet, id: u32) ?u32 {
            for (self.starts[0..self.len], self.ends[0..self.len]) |s, e| {
                if (id >= s and id < e) return e;
            }
            return null;
        }
    };

    pub fn collectUnfilled(self: *const ObjectHeap, comptime store: Store) SkipSet {
        var set: SkipSet = .{};
        for (self.worker_locals) |local| {
            const chunk = switch (store) {
                .object => local.object,
                .value => local.value,
                .attr => local.attr,
            };
            if (chunk.cursor >= chunk.end) continue;
            if (set.len >= set.starts.len) break;
            const start = switch (store) {
                .object => ObjectStore.globalIdOf(chunk.segment, chunk.cursor),
                .value => ValueStore.globalIdOf(chunk.segment, chunk.cursor),
                .attr => AttrStore.globalIdOf(chunk.segment, chunk.cursor),
            };
            const end = switch (store) {
                .object => ObjectStore.globalIdOf(chunk.segment, chunk.end),
                .value => ValueStore.globalIdOf(chunk.segment, chunk.end),
                .attr => AttrStore.globalIdOf(chunk.segment, chunk.end),
            };
            set.starts[set.len] = start;
            set.ends[set.len] = end;
            set.len += 1;
        }
        return set;
    }

    pub inline fn currentLocal(self: *ObjectHeap) *HeapLocal {
        return &self.worker_locals[worker_id_mod.currentId()];
    }

    /// Turn on incremental-evaluation tracking (footprints and retained
    /// targets; see runtime/incremental.zig). Must precede evaluation.
    pub fn enableIncremental(self: *ObjectHeap) !void {
        if (self.incremental != null) return;
        const tables = try self.allocator.create(incremental.Tables);
        errdefer self.allocator.destroy(tables);
        tables.* = try incremental.Tables.init(object_max_slots);
        self.incremental = tables;
    }

    /// The footprint accumulator of the computation running on this thread.
    pub inline fn incAcc(self: *ObjectHeap) *incremental.Footprint {
        const local = self.currentLocal();
        return local.inc_acc orelse &local.inc_default;
    }

    /// Install the running fiber's accumulator and edge buffer (null: the
    /// thread defaults).
    pub inline fn setIncContext(self: *ObjectHeap, acc: ?*incremental.Footprint, edges: ?*std.ArrayListUnmanaged(incremental.Edge), naming: ?*incremental.Naming) void {
        const local = self.currentLocal();
        local.inc_acc = acc;
        local.inc_edges = edges;
        local.inc_naming = naming;
    }

    /// The running thread's buffer into the incremental edge store.
    pub inline fn incEdgeTlab(self: *ObjectHeap) *incremental.EdgeStore.Tlab {
        return &self.currentLocal().inc_edge_tlab;
    }

    /// The running computation's nominal-reuse naming state.
    pub inline fn incNaming(self: *ObjectHeap) *incremental.Naming {
        const local = self.currentLocal();
        return local.inc_naming orelse &local.inc_naming_default;
    }

    /// Nominal reuse (runtime/incremental.zig `Naming`): name the object
    /// about to be built from `code`, `values` and `extra`, and return the
    /// previous revision's identical object if there is one (still a `tag`).
    inline fn reuseNamed(self: *ObjectHeap, code: u64, values: []const Value, extra: u64, tag: ObjectTag, name_out: *u64, sig_out: *u64) ?ObjectId {
        const inc = self.incremental.?;
        const naming = self.incNaming();
        const name = naming.next(code);
        name_out.* = name;
        if (name == 0) return null;
        const sig = incremental.signature(code, values, extra);
        sig_out.* = sig;
        const id = inc.lookup(name, sig, naming.update) orelse return null;
        if (self.objects.get(id).tag() != tag) return null;
        _ = inc.reused.fetchAdd(1, .monotonic);
        return id;
    }

    /// Nominal reuse of a thunk (see `reuseNamed`): the previous revision's
    /// identical thunk, or one of the same name to update in place (Adapton;
    /// `installUpdate`), or nothing.
    pub const ThunkReuse = union(enum) { fresh, old: ObjectId, update: ObjectId };

    pub inline fn reuseNamedThunk(self: *ObjectHeap, code: u64, values: []const Value, extra: u64, name_out: *u64, sig_out: *u64) ThunkReuse {
        const inc = self.incremental.?;
        const naming = self.incNaming();
        const name = naming.next(code);
        name_out.* = name;
        if (name == 0) return .fresh;
        const sig = incremental.signature(code, values, extra);
        sig_out.* = sig;
        const id = inc.lookupName(name, naming.update) orelse return .fresh;
        if (self.objects.get(id).tag() != .thunk) return .fresh;
        if (inc.sigs[id] == sig) {
            _ = inc.reused.fetchAdd(1, .monotonic);
            return .{ .old = id };
        }
        if (!naming.update or !inc.in_place.load(.acquire)) return .fresh;
        return .{ .update = id };
    }

    /// Install `new`'s target into the previous revision's thunk `id` (same
    /// name, different content), keeping `id`'s identity: everything that
    /// captured the old thunk now sees the new computation. An unevaluated
    /// thunk just takes the target; a settled one keeps its value (for early
    /// cutoff), retains the new target, and is flagged updated: it is red,
    /// and every thunk that read it is dirtied. False when the slot can't be
    /// updated (its readers are untracked, or it is being evaluated): the
    /// caller allocates fresh.
    pub fn installUpdate(self: *ObjectHeap, id: ObjectId, new: Thunk, sig: u64) bool {
        const inc = self.incremental.?;
        const t = &self.objects.getMut(id).thunk;
        if (t.targetKind() != new.targetKind()) return false;
        const raw = t.future.loadRaw(.acquire);
        if (future_mod.isPoisonedRaw(raw)) return false;
        switch (@as(future_mod.FutureState, @fromBackingInt(@intCast(future_mod.stateFieldRaw(raw))))) {
            .unresolved => {
                // Take the slot (a racing force parks until the reset).
                if (!t.future.tryClaimExpected(raw, future_mod.invalid_claimer)) return false;
                self.gcReleaseThunkSpill(t);
                t.payload = new.payload;
                self.gcRecordTargetEdges(id, t.targetKind(), &t.payload.target);
                t.future.reset();
            },
            .resolved, .errored => {
                const saved = &inc.saved[id];
                // Its readers recorded an edge only if it had a footprint (an
                // errored thunk retains its target regardless).
                if (!saved.valid or inc.footprints[id] == 0) return false;
                saved.checkKind(t.targetKind());
                const old_range: ?BytecodeThunk.SpillRange = switch (t.targetKind()) {
                    .bytecode => saved.target.bytecode.spillRange(),
                    .deferred => saved.target.deferred.spillRange(),
                    else => null,
                };
                if (old_range) |r| if (self.collection.rootActive())
                    self.currentLocal().gc_free_values.push(self.allocator, r.segment, r.offset, r.len);
                saved.target = new.payload.target;
                self.gcRecordTargetEdges(id, t.targetKind(), &saved.target);
                inc.sigs[id] = sig;
                self.noteUpdate();
                self.logUpdated(id);
                return true;
            },
            else => return false,
        }
        inc.sigs[id] = sig;
        self.noteUpdate();
        return true;
    }

    /// Old→young GC write barrier for values written into a thunk's target by
    /// `installUpdate`.
    fn gcRecordTargetEdges(self: *ObjectHeap, id: ObjectId, kind: @import("thunk.zig").TargetKind, target: *const @import("thunk.zig").ThunkTarget) void {
        if (!self.collection.collect_enabled or self.gcIsYoung(id)) return;
        switch (kind) {
            .closure => self.gcRecordEdge(id, target.closure),
            .pass_through => self.gcRecordEdge(id, target.pass_through),
            .attr_access => self.gcRecordEdge(id, target.attr_access.base),
            .bytecode => for (target.bytecode.upvalues(&self.values)) |v| self.gcRecordEdge(id, v),
            .deferred => for (target.deferred.env(&self.values)) |v| self.gcRecordEdge(id, v),
            .apply1 => {
                self.gcRecordEdge(id, target.apply1.func);
                self.gcRecordEdge(id, target.apply1.arg);
            },
            .apply2 => {
                self.gcRecordEdge(id, target.apply2.func);
                self.gcRecordEdge(id, target.apply2.arg1);
                self.gcRecordEdge(id, target.apply2.arg2);
            },
        }
    }

    /// An object's meaning changed in place: caches keyed by object identity
    /// (the token-keyed thread caches, lazy derivations) may be stale.
    fn noteUpdate(self: *ObjectHeap) void {
        _ = self.incremental.?.updates.fetchAdd(1, .monotonic);
        self.token = next_heap_token.fetchAdd(1, .monotonic);
    }

    /// Settled thunk `id` was updated in place: it is red (recomputed by the
    /// verification pass, which then pushes any change to its readers), and
    /// suspect until then, so nothing reads its old value meanwhile.
    fn logUpdated(self: *ObjectHeap, id: ObjectId) void {
        const inc = self.incremental.?;
        _ = incremental.Tables.setBit(inc.updated, id);
        inc.clearSettled(id);
        inc.updated_log.append(self.allocator, .{ .id = id, .gen = inc.gens[id] & ((1 << 30) - 1) }) catch @panic("incremental: update log exhausted");
    }

    /// A named thunk with an inline target (closure, pass-through, attribute
    /// access): reused, updated in place, or added.
    pub inline fn addNamedThunk(self: *ObjectHeap, thunk: Thunk, code: u64, values: []const Value, extra: u64) !ObjectId {
        if (self.incremental == null) return self.add(Object.initThunk(thunk));
        return self.addNamedThunkIncremental(thunk, code, values, extra);
    }

    fn addNamedThunkIncremental(self: *ObjectHeap, thunk: Thunk, code: u64, values: []const Value, extra: u64) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        switch (self.reuseNamedThunk(code, values, extra, &name, &sig)) {
            .old => |id| return id,
            .update => |id| if (self.installUpdate(id, thunk, sig)) return id,
            .fresh => {},
        }
        return self.noteNamedThunk(try self.add(Object.initThunk(thunk)), name, sig);
    }

    pub const closure_thunk_code_tag: u64 = 6 << 40;
    pub const pass_through_code_tag: u64 = 7 << 40;
    pub const attr_access_code_tag: u64 = 8 << 40;
    pub const builtin_closure_code_tag: u64 = 9 << 40;
    pub const partial_app_code_tag: u64 = 10 << 40;
    pub const binding_cell_code_tag: u64 = 11 << 40;
    pub const apply1_code_tag: u64 = 17 << 40;
    pub const apply2_code_tag: u64 = 18 << 40;
    pub const arg_or_jump_code_tag: u64 = 21 << 40;

    /// Note a freshly created object's name (public for the VM's binding
    /// cells).
    pub fn noteNamedPublic(self: *ObjectHeap, id: ObjectId, name: u64, sig: u64) ObjectId {
        return self.noteNamedThunk(id, name, sig);
    }

    /// Binding cells (recursive `let`): the cell's identity is chosen at
    /// `cell_init`, before its value exists, so a re-execution takes the
    /// previous revision's cell by name alone and compares at `cell_set`
    /// (`rebindCell`). Returns the claimed old cell, or null.
    pub fn reclaimCell(self: *ObjectHeap, name: u64, claimer: future_mod.ClaimerId) ?ObjectId {
        const inc = self.incremental.?;
        if (!inc.in_place.load(.acquire) or !self.incNaming().update) return null;
        const id = inc.lookupName(name, true) orelse return null;
        const object = self.objects.getMut(id);
        if (object.tag() != .thunk) return null;
        const t = &object.thunk;
        if (t.targetKind() != .pass_through) return null;
        if (incremental.Tables.testBit(inc.updated, id) or inc.reclaimed_unresolved.contains(id)) return null;
        const raw = t.future.loadRaw(.acquire);
        if (future_mod.isPoisonedRaw(raw)) return null;
        switch (@as(future_mod.FutureState, @fromBackingInt(@intCast(future_mod.stateFieldRaw(raw))))) {
            .unresolved => {
                if (!t.future.tryClaimExpected(raw, claimer)) return null;
                inc.reclaimed_unresolved.put(self.allocator, id, {}) catch {};
            },
            .resolved => {
                if (!inc.saved[id].valid) return null;
                // Park the old value in the (unobservable) placeholder target,
                // where the collector traces it, until `rebindCell`.
                const old = t.payload.result;
                if (!t.future.tryClaimExpected(raw, claimer)) return null;
                t.payload = .{ .target = .{ .pass_through = old } };
            },
            else => return null,
        }
        return id;
    }

    /// `cell_set` on a cell taken by `reclaimCell`. If the binding is the
    /// one the cell had, the cell is settled again with its old value;
    /// otherwise it keeps the old value for cutoff, retains the new binding,
    /// and is updated (red; its readers dirtied). False when `id` is an
    /// ordinary cell (publish as usual).
    pub fn rebindCell(self: *ObjectHeap, id: ObjectId, value: Value) bool {
        const inc = self.incremental orelse return false;
        const t = &self.objects.getMut(id).thunk;
        if (!inc.isMemoized(id, self.incNaming().update)) return false;
        if (inc.reclaimed_unresolved.remove(id)) {
            // Taken unevaluated: publish as a fresh binding.
            return false;
        }
        if (t.future.stateField(.acquire) != .evaluating) return false;
        const saved = &inc.saved[id];
        if (!saved.valid) return false;
        const old = t.payload.target.pass_through;
        const same = saved.target.pass_through.bits == value.bits;
        if (!same) {
            saved.target = .{ .pass_through = value };
            self.gcRecordEdge(id, value);
            self.noteUpdate();
            // Suspect before the value is visible again.
            self.logUpdated(id);
        } else _ = inc.reused.fetchAdd(1, .monotonic);
        t.resolve(old);
        return true;
    }

    const deferred_code_tag: u64 = 1 << 40;
    const list_code_tag: u64 = 2 << 40;
    const closure_code_tag: u64 = 3 << 40;
    const attrs_code_tag: u64 = 4 << 40;
    const string_code_tag: u64 = 5 << 40;
    const merge_attrs_code_tag: u64 = 12 << 40;
    const merged_attrs_code_tag: u64 = 13 << 40;
    const concat_list_code_tag: u64 = 14 << 40;
    const context_string_code_tag: u64 = 15 << 40;
    const mapped_attrs_code_tag: u64 = 16 << 40;
    const mapped_list_code_tag: u64 = 19 << 40;
    const gen_list_code_tag: u64 = 20 << 40;

    fn positionsDigest(entries: []const AttrPosEntry) u64 {
        return std.hash.Wyhash.hash(entries.len, std.mem.sliceAsBytes(entries));
    }

    /// `noteNamed` for a fresh thunk, which is also born with its creator's
    /// footprint so far: its target may be built from what the creator read,
    /// so whoever reads it must record the edge (an in-place update of it is
    /// then visible to them; `installUpdate`).
    inline fn noteNamedThunk(self: *ObjectHeap, id: ObjectId, name: u64, sig: u64) ObjectId {
        if (self.incremental) |inc| {
            const birth = self.incAcc().*;
            if (birth != 0) inc.footprints[id] = birth;
        }
        return self.noteNamed(id, name, sig);
    }

    inline fn noteNamed(self: *ObjectHeap, id: ObjectId, name: u64, sig: u64) ObjectId {
        if (name != 0) {
            const inc = self.incremental.?;
            inc.names[id] = name;
            inc.sigs[id] = sig;
            inc.noteRevObject(self.allocator, name, id, self.incNaming().update);
        }
        return id;
    }

    /// The running computation's dependency-edge buffer.
    pub inline fn incEdges(self: *ObjectHeap) *std.ArrayListUnmanaged(incremental.Edge) {
        const local = self.currentLocal();
        return local.inc_edges orelse &local.inc_edges_default;
    }

    /// Record that the running computation read `edge`'s value.
    /// (No deduplication here: the buffer's tail may belong to an enclosing
    /// frame. Frames deduplicate their own slice when they publish.)
    pub inline fn incRecord(self: *ObjectHeap, edge: incremental.Edge) void {
        self.incEdges().append(self.allocator, edge) catch @panic("incremental: dependency buffer exhausted");
    }

    /// Update this worker thread's creation-context flag (see
    /// `HeapLocal.spec_ctx`). One store to the worker's own cache line.
    pub inline fn setSpecCtx(self: *ObjectHeap, spec: bool) void {
        self.currentLocal().spec_ctx = spec;
    }

    /// `sweep_filter` geometry: 2^22 bits (512 KiB) — comfortably above the
    /// count of size-gated sweep candidates in a large eval, so collisions
    /// stay rare. Fibonacci hashing spreads the sequential store ids.
    const sweep_filter_bits_log2 = 22;
    const sweep_filter_words = (1 << sweep_filter_bits_log2) / 64;

    inline fn sweepFilterBit(id: ObjectId) struct { usize, u64 } {
        const h = (@as(u64, id) *% 0x9e37_79b9_7f4a_7c15) >> (64 - sweep_filter_bits_log2);
        return .{ @intCast(h >> 6), @as(u64, 1) << @intCast(h & 63) };
    }

    /// Whether `id`'s sweep-filter bit is set (inspection only).
    pub fn siblingSweepMarked(self: *const ObjectHeap, id: ObjectId) bool {
        const word, const mask = sweepFilterBit(id);
        return self.sweep_filter[word].load(.monotonic) & mask != 0;
    }

    /// Demand-sibling prefetch admission (`FIX_SIBLING`): true iff `id`
    /// is a plain attrset with entry count in `[min, max)` whose filter
    /// bit was not yet set — and claims that bit, so each set's sweep is
    /// submitted once. `attrs_merge` layers are excluded: sweeping them
    /// would force a flatten on the demand path.
    pub fn trySiblingSweep(self: *ObjectHeap, id: ObjectId, min: u32, max: u32) bool {
        const obj = self.get(id);
        const len: u32 = switch (obj.tag()) {
            .attrs => obj.attrs.range_len,
            .shaped_attrs => obj.shaped_attrs.range_len,
            else => return false,
        };
        if (len < min or len >= max) return false;
        const word, const mask = sweepFilterBit(id);
        if (self.sweep_filter[word].load(.monotonic) & mask != 0) return false;
        return self.sweep_filter[word].fetchOr(mask, .monotonic) & mask == 0;
    }

    /// Undo `trySiblingSweep`'s claim when the sweep task could not be
    /// submitted (queue full / no helpers) — otherwise the set becomes
    /// permanently unsweepable on a transient rejection. May clear a
    /// colliding set's bit, which only re-admits an idempotent sweep.
    pub fn clearSiblingSwept(self: *ObjectHeap, id: ObjectId) void {
        const word, const mask = sweepFilterBit(id);
        _ = self.sweep_filter[word].fetchAnd(~mask, .monotonic);
    }

    /// TLAB reserve shared by the three range stores. Callers first try an
    /// exact-size free range when collection is active; fresh reservations use
    /// this per-worker chunk and poll the collection threshold on refill.
    inline fn reserveRangeLocal(
        self: *ObjectHeap,
        comptime StoreT: type,
        store: *StoreT,
        chunk: *LocalChunk,
        free_list: *RangeFreeList,
        store_index: usize,
        chunk_size: u32,
        n: u32,
    ) !StoreT.Range {
        if (chunk.fits(n)) {
            const r = chunk.take(n);
            return .{ .segment = r.segment, .offset = r.offset, .len = r.len };
        }
        // Large-range churn, counted only here (fresh store reservations) so
        // the bump and reuse paths pay nothing for it. Large ranges that still
        // fit the chunk go uncounted; a stream of them exhausts the chunk
        // often enough to be counted all the same.
        const bytes = @as(u64, n) * StoreT.stored_slot_bytes;
        if (bytes >= gc_large_range_bytes) self.gcCheckLargeThreshold(bytes);
        // A variable-size request can leave a tail too small for the next
        // request. It has no owning object, so sweep can never discover it;
        // publish it explicitly before replacing this TLAB once reclaim is
        // active. Constrained mode has rooting active from startup; the roomy
        // lazy path retains its zero-free-list-tax pre-arm phase.
        if (chunk.cursor < chunk.end) {
            if (self.collection.collect_enabled or self.collection.rootActive())
                free_list.push(self.allocator, chunk.segment, chunk.cursor, chunk.end - chunk.cursor);
            chunk.* = .{};
        }
        if (n > chunk_size) {
            const range = try store.reserve(self.allocator, n);
            const local = self.currentLocal();
            local.range_fresh_refills[store_index] += 1;
            local.range_fresh_slots[store_index] += n;
            self.gcCheckThreshold();
            return range;
        }
        const refilled = try store.reserve(self.allocator, chunk_size);
        const local = self.currentLocal();
        local.range_fresh_refills[store_index] += 1;
        local.range_fresh_slots[store_index] += chunk_size;
        self.gcCheckThreshold();
        chunk.segment = refilled.segment;
        chunk.cursor = refilled.offset;
        chunk.end = refilled.offset + refilled.len;
        const r = chunk.take(n);
        return .{ .segment = r.segment, .offset = r.offset, .len = r.len };
    }

    const gc_object_refill_batch: usize = 4096;

    /// Reuse from the worker-owned stack. On empty, refill it from the shared
    /// overflow in one bulk copy. The mutex is therefore cold (roughly once per
    /// 4K successful reuses), and an empty global pool costs one lock per local
    /// batch exhaustion rather than peer probes on every allocation.
    fn gcReuseObject(self: *ObjectHeap, local: *HeapLocal) ?ObjectId {
        if (local.gc_free_objects.pop()) |id| return id;
        // No object ids enter the overflow between collections, so zero is a
        // stable negative hint for the rest of this mutator phase. This keeps
        // bump allocation completely off the mutex once reuse is exhausted.
        if (self.gc_shared_free_count.load(.acquire) == 0) return null;
        self.gc_shared_free_mu.lock();
        defer self.gc_shared_free_mu.unlock();
        const available = self.gc_shared_free_objects.items.len;
        const fair_share = (available + self.worker_locals.len - 1) / self.worker_locals.len;
        const take = @min(gc_object_refill_batch, fair_share);
        if (take == 0) return null;
        // A claimed id must always be abortable without allocation. Refill
        // into the worker-local vector first; popping from it leaves one slot
        // of capacity that PendingObjectSlot can use to return the id.
        local.gc_free_objects.ensureUnusedCapacity(self.allocator, take) catch return null;
        const start = self.gc_shared_free_objects.items.len - take;
        local.gc_free_objects.appendSliceAssumeCapacity(self.gc_shared_free_objects.items[start..]);
        self.gc_shared_free_objects.items.len = start;
        self.gc_shared_free_count.store(start, .release);
        return local.gc_free_objects.pop();
    }

    const gc_range_refill_batch: usize = 256;

    /// Refill from the central range overflow after the caller has checked its
    /// worker-local list. The fast path remains lock-free, while no worker can
    /// strand an entire shard of ranges that another worker needs.
    fn gcReuseSharedRange(self: *ObjectHeap, local: *HeapLocal, comptime si: usize, n: u32) ?RangeFreeList.Loc {
        const store_index = si;
        const field = range_stores[si].free;
        const shared_field = range_stores[si].shared;
        if (n > self.gc_shared_free_range_max[store_index].load(.acquire)) {
            if (n > 0) {
                local.range_reuse_miss[store_index] += 1;
                local.range_reuse_miss_slots[store_index] += n;
            }
            return null;
        }
        self.gc_shared_free_range_mu.lock();
        const shared = &@field(self, shared_field);
        // Claim this request and transfer its surplus fair-share batch as one
        // locked operation. The old refill returned only a boolean, unlocked,
        // then asserted that a second worker-list pop succeeded; repeated
        // parallel collection exposed that handoff as an invalid invariant.
        const hit = shared.moveBestFitBatchAndClaim(
            &@field(local, field),
            self.allocator,
            n,
            gc_range_refill_batch,
            self.worker_locals.len,
        );
        self.gc_shared_free_range_max[store_index].store(shared.maxLen(), .release);
        self.gc_shared_free_range_mu.unlock();
        if (hit) |claimed| {
            if (claimed.split) local.range_reuse_split[store_index] += 1 else local.range_reuse_exact[store_index] += 1;
            return claimed.loc;
        }
        if (n > 0) {
            local.range_reuse_miss[store_index] += 1;
            local.range_reuse_miss_slots[store_index] += n;
        }
        return null;
    }

    pub const RangeReuseCounts = struct {
        exact: u64 = 0,
        split: u64 = 0,
        miss: u64 = 0,
        miss_slots: u64 = 0,
        fresh_refills: u64 = 0,
        fresh_slots: u64 = 0,
    };

    pub const RangeReuseStats = struct {
        values: RangeReuseCounts = .{},
        attrs: RangeReuseCounts = .{},
        attr_pos: RangeReuseCounts = .{},
        bytes: RangeReuseCounts = .{},
    };

    pub const FreeRangeStats = RangeFreeList.Stats;

    pub const FreeRangesStats = struct {
        objects: u64 = 0,
        values: FreeRangeStats = .{},
        attrs: FreeRangeStats = .{},
        attr_pos: FreeRangeStats = .{},
        bytes: FreeRangeStats = .{},
    };

    /// Aggregate diagnostics after evaluation has quiesced.
    pub fn rangeReuseStats(self: *const ObjectHeap) RangeReuseStats {
        var total: RangeReuseStats = .{};
        for (self.worker_locals) |*local| {
            inline for (range_stores, 0..) |row, i| {
                const dst = &@field(total, row.name);
                dst.exact += local.range_reuse_exact[i];
                dst.split += local.range_reuse_split[i];
                dst.miss += local.range_reuse_miss[i];
                dst.miss_slots += local.range_reuse_miss_slots[i];
                dst.fresh_refills += local.range_fresh_refills[i];
                dst.fresh_slots += local.range_fresh_slots[i];
            }
        }
        return total;
    }

    pub const ObjectReuseStats = struct {
        hits: u64 = 0,
        misses: u64 = 0,
        fresh_refills: u64 = 0,
    };

    pub fn objectReuseStats(self: *const ObjectHeap) ObjectReuseStats {
        var total: ObjectReuseStats = .{};
        for (self.worker_locals) |*local| {
            total.hits += local.object_reuse_hits;
            total.misses += local.object_reuse_misses;
            total.fresh_refills += local.object_fresh_refills;
        }
        return total;
    }

    pub fn freeRangesStats(self: *const ObjectHeap) FreeRangesStats {
        var total: FreeRangesStats = .{ .objects = self.gc_shared_free_objects.items.len + self.deferred_free_objects.len };
        inline for (range_stores, 0..) |row, i| {
            @field(total, row.name).add(@field(self, row.shared).stats());
            for (self.deferred_free_ranges[i]) |r| {
                @field(total, row.name).ranges += 1;
                @field(total, row.name).slots += r.len;
            }
        }
        for (self.worker_locals) |*local| {
            total.objects += local.gc_free_objects.items.len;
            inline for (range_stores) |row|
                @field(total, row.name).add(@field(local, row.free).stats());
        }
        return total;
    }

    /// Publish every worker's unused local object-id batch to the shared
    /// overflow while the world is stopped. If growing the shared vector fails,
    /// leave all locals untouched; correctness and reuse remain local.
    fn gcPoolFreeObjects(self: *ObjectHeap) void {
        var publish_count: usize = 0;
        for (self.worker_locals) |*local| publish_count += local.gc_free_objects.items.len;
        self.gc_shared_free_objects.ensureUnusedCapacity(self.allocator, publish_count) catch return;
        for (self.worker_locals) |*local| {
            self.gc_shared_free_objects.appendSliceAssumeCapacity(local.gc_free_objects.items);
            local.gc_free_objects.clearRetainingCapacity();
        }
        self.gc_shared_free_count.store(self.gc_shared_free_objects.items.len, .release);
    }

    /// Detector-only byte-store ownership audit: every live `heap_string`'s
    /// byte range must be (a) disjoint from every other live range and (b)
    /// absent from every free list and TLAB tail. Catches a bad free (or
    /// double free) at the collection that commits it, instead of as silent
    /// text corruption when the range is re-handed to a second owner.
    /// Serial; call at a quiescent point (end of collection).
    pub fn gcVerifyByteRanges(self: *ObjectHeap) void {
        if (comptime !gc_debug) return;
        if (!self.collection.collect_enabled) return;
        const high_water: usize = self.bytes.count();
        if (high_water == 0) return;
        const words = (high_water + 63) >> 6;
        const free_bits = self.allocator.alloc(u64, words) catch return;
        defer self.allocator.free(free_bits);
        @memset(free_bits, 0);
        self.gc_shared_free_bytes.markBitmap(ByteStore, free_bits, @intCast(high_water));
        for (self.worker_locals) |*local| local.gc_free_bytes.markBitmap(ByteStore, free_bits, @intCast(high_water));
        // Unfilled TLAB tails count as free.
        for (self.worker_locals) |*local| {
            const chunk = local.byte;
            if (chunk.cursor >= chunk.end) continue;
            const start: usize = ByteStore.globalIdOf(chunk.segment, chunk.cursor);
            const end: usize = @min(@as(usize, ByteStore.globalIdOf(chunk.segment, chunk.end - 1)) + 1, high_water);
            var i = start;
            while (i < end) : (i += 1) free_bits[i >> 6] |= @as(u64, 1) << @intCast(i & 63);
        }
        const live_bits = self.allocator.alloc(u64, words) catch return;
        defer self.allocator.free(live_bits);
        @memset(live_bits, 0);

        var shown: u32 = 0;
        var id: ObjectId = 0;
        const n = self.objects.count();
        while (id < n and shown < 8) : (id += 1) {
            if (!self.gcAllocBitSet(id)) continue;
            const obj = self.objects.get(id);
            if (obj.tag() != .heap_string) continue;
            const hs = obj.heap_string;
            if (hs.bytes.len == 0) continue;
            const start: usize = ByteStore.globalIdOf(hs.bytes.segment, hs.bytes.offset);
            const end: usize = @min(start + hs.bytes.len, high_water);
            var i = start;
            while (i < end) : (i += 1) {
                const w = i >> 6;
                const bit = @as(u64, 1) << @intCast(i & 63);
                if (free_bits[w] & bit != 0) {
                    std.debug.print("GC BYTE-RANGE AUDIT: live heap_string {d} range seg={d} off={d} len={d} overlaps FREE storage at byte {d}\n", .{ id, hs.bytes.segment, hs.bytes.offset, hs.bytes.len, i });
                    shown += 1;
                    break;
                }
                if (live_bits[w] & bit != 0) {
                    std.debug.print("GC BYTE-RANGE AUDIT: live heap_string {d} range seg={d} off={d} len={d} OVERLAPS another live range at byte {d}\n", .{ id, hs.bytes.segment, hs.bytes.offset, hs.bytes.len, i });
                    shown += 1;
                    break;
                }
                live_bits[w] |= bit;
            }
        }
        if (shown > 0) @panic("gc: byte-range ownership violated (see AUDIT lines)");
    }

    /// Stop-the-world publication for worker-owned free lists. With one worker,
    /// preserve the original local-only path. With multiple workers, unused
    /// local cache contents become central overflow so future demand, rather
    /// than the previous interval's worker assignment, controls distribution.
    pub fn gcRebalanceFreeLists(self: *ObjectHeap) void {
        if (self.worker_locals.len < 2) return;
        gcPoolFreeObjects(self);
        inline for (range_stores, 0..) |row, i| {
            for (self.worker_locals) |*local|
                @field(local, row.free).moveAllTo(&@field(self, row.shared), self.allocator);
            self.gc_shared_free_range_max[i].store(@field(self, row.shared).maxLen(), .release);
        }
    }

    /// At a full-heap stop-the-world boundary, merge adjacent intervals that
    /// accumulated in different collections, worker shards, or size classes.
    ///
    /// This deliberately starts from the existing free lists rather than from
    /// the complement of the live set. Consequently it cannot mistake an
    /// unpublished allocation or an active TLAB tail for free storage. One bit
    /// per reserved slot avoids sorting tens of millions of tiny intervals;
    /// stores are processed sequentially, bounding temporary memory to the
    /// largest store's bitmap.
    pub fn gcCoalesceFreeRanges(self: *ObjectHeap) void {
        self.ensureImageFreeListsLoaded();
        inline for (range_stores, 0..) |row, i|
            self.gcCoalesceRangeStore(row.Store, row.store, row.free, row.shared, i);
    }

    fn gcCoalesceRangeStore(
        self: *ObjectHeap,
        comptime StoreT: type,
        comptime store_field: []const u8,
        comptime local_field: []const u8,
        comptime shared_field: []const u8,
        comptime store_index: usize,
    ) void {
        const slot_count = @field(self, store_field).count();
        if (slot_count == 0) return;
        const word_count = (@as(usize, slot_count) + 63) >> 6;
        const bitmap = self.allocator.alloc(u64, word_count) catch return;
        defer self.allocator.free(bitmap);
        @memset(bitmap, 0);

        @field(self, shared_field).markBitmap(StoreT, bitmap, slot_count);
        for (self.worker_locals) |*local|
            @field(local, local_field).markBitmap(StoreT, bitmap, slot_count);

        // The bitmap is now a complete snapshot of known-free storage. Only
        // after that succeeds do we destructively replace the fragmented form.
        @field(self, shared_field).clearRetainingCapacity();
        for (self.worker_locals) |*local|
            @field(local, local_field).clearRetainingCapacity();

        const dst = if (self.worker_locals.len == 1)
            &@field(self.worker_locals[0], local_field)
        else
            &@field(self, shared_field);
        const last_segment = StoreT.locationOf(slot_count - 1).segment;
        var segment: u32 = 0;
        while (segment <= last_segment) : (segment += 1) {
            const segment_start = StoreT.globalIdOf(segment, 0);
            const segment_end = if (segment == last_segment)
                slot_count
            else
                StoreT.globalIdOf(segment + 1, 0);
            const segment_start_usize: usize = segment_start;
            const segment_end_usize: usize = segment_end;
            var cursor = segment_start_usize;
            while (nextSetBit(bitmap, cursor, segment_end_usize)) |run_start| {
                const run_end = nextClearBit(bitmap, run_start, segment_end_usize);
                dst.push(
                    self.allocator,
                    segment,
                    @intCast(run_start - segment_start_usize),
                    @intCast(run_end - run_start),
                );
                cursor = run_end;
            }
        }
        // Coalescing changes the range-length distribution. Drop the empty
        // vectors for obsolete classes (including emptied worker shards)
        // instead of retaining every distribution's historical peak forever.
        @field(self, shared_field).releaseEmptyCapacity(self.allocator);
        for (self.worker_locals) |*local|
            @field(local, local_field).releaseEmptyCapacity(self.allocator);
        self.gc_shared_free_range_max[store_index].store(@field(self, shared_field).maxLen(), .release);
    }

    /// Reserve `n` slots in the `range_stores[si]` side-store: reuse a swept
    /// dead range first (NON-MOVING — a reused range of at least `n` is
    /// split when larger, never relocated, so returned slices stay stable
    /// across forces), else bump the worker TLAB.
    inline fn reserveStoreLocal(self: *ObjectHeap, comptime si: usize, n: u32) !range_stores[si].Store.Range {
        const row = range_stores[si];
        if (n == 0) return .{ .segment = 0, .offset = 0, .len = 0 };
        const local = self.currentLocal();
        const chunk = &@field(local, row.chunk);
        // Bump the worker chunk first: it may itself be a recycled free range
        // (`reuseFreeRange`), so this is the reuse fast path too.
        if (chunk.fits(n)) {
            if (self.collection.collect_enabled) self.gcNoteAlloc(local, @as(u64, n) * row.Store.stored_slot_bytes);
            const r = chunk.take(n);
            return .{ .segment = r.segment, .offset = r.offset, .len = r.len };
        }
        const free_list = &@field(local, row.free);
        if (self.collection.collect_enabled) {
            self.gcNoteAlloc(local, @as(u64, n) * row.Store.stored_slot_bytes);
            if (self.reuseFreeRange(si, local, free_list.popAtLeast(n), n)) |r| return r;
            if (self.gcReuseSharedRange(local, si, n)) |loc| return .{ .segment = loc.segment, .offset = loc.offset, .len = n };
        } else if (free_list.maxLen() >= n) {
            // Aborted construction ranges can exist before collection is
            // armed. Reuse them locally without entering the GC shared pool.
            if (free_list.pop(self.allocator, n)) |hit|
                return .{ .segment = hit.loc.segment, .offset = hit.loc.offset, .len = n };
        }
        return self.reserveRangeLocal(
            row.Store,
            &@field(self, row.store),
            chunk,
            free_list,
            si,
            row.chunk_size,
            n,
        );
    }

    /// Return every worker's unused range-store chunk tail to its free list
    /// (world stopped, before a sweep). After a collection, allocation then
    /// refills from reclaimed storage — the tails included — before bumping
    /// fresh store, and a major can coalesce the tails with their neighbors.
    pub fn gcRetireRangeChunks(self: *ObjectHeap) void {
        for (self.worker_locals) |*local| {
            inline for (range_stores) |row| {
                const chunk = &@field(local, row.chunk);
                if (chunk.cursor < chunk.end)
                    @field(local, row.free).push(self.allocator, chunk.segment, chunk.cursor, chunk.end - chunk.cursor);
                chunk.* = .{};
            }
        }
    }

    /// Free-range remainders at least this many slots long become the worker
    /// chunk rather than re-entering the length-classed free list, so a large
    /// reclaimed region is consumed by bumping instead of one split (and one
    /// new length class) per allocation.
    const reuse_as_chunk_min: u32 = 64;

    /// Claim `n` slots from a reclaimed range of at least `n`. A large
    /// remainder becomes the worker chunk (its previous tail returns to the
    /// free list); a small one goes back to the free list.
    inline fn reuseFreeRange(
        self: *ObjectHeap,
        comptime si: usize,
        local: *HeapLocal,
        found: ?RangeFreeList.Larger,
        n: u32,
    ) ?range_stores[si].Store.Range {
        const row = range_stores[si];
        const range = found orelse return null;
        const free_list = &@field(local, row.free);
        if (range.len == n) {
            local.range_reuse_exact[si] += 1;
        } else {
            local.range_reuse_split[si] += 1;
            const rest = range.len - n;
            if (rest >= reuse_as_chunk_min) {
                const chunk = &@field(local, row.chunk);
                if (chunk.cursor < chunk.end)
                    free_list.push(self.allocator, chunk.segment, chunk.cursor, chunk.end - chunk.cursor);
                chunk.segment = range.loc.segment;
                chunk.cursor = range.loc.offset + n;
                chunk.end = range.loc.offset + range.len;
            } else {
                free_list.push(self.allocator, range.loc.segment, range.loc.offset + n, rest);
            }
        }
        return .{ .segment = range.loc.segment, .offset = range.loc.offset, .len = n };
    }

    /// Release an unpublished side-store reservation. The worker TLAB is the
    /// common path and rewinds without synchronization. Oversized or reused
    /// ranges first attempt a concurrency-safe global-tail rewind; if another
    /// writer has advanced the store, retain the range in the worker's local
    /// pool so it remains visible to snapshots and reusable before GC.
    inline fn releaseStoreRange(
        self: *ObjectHeap,
        comptime si: usize,
        range: range_stores[si].Store.Range,
    ) void {
        if (range.len == 0) return;
        const row = range_stores[si];
        const local = self.currentLocal();
        const chunk = &@field(local, row.chunk);
        if (chunk.segment == range.segment and chunk.cursor == range.offset + range.len) {
            chunk.cursor = range.offset;
            return;
        }
        if (@field(self, row.store).rollback(range)) return;
        @field(local, row.free).push(self.allocator, range.segment, range.offset, range.len);
    }

    fn releaseValues(self: *ObjectHeap, range: ValueRange) void {
        self.releaseStoreRange(comptime rangeStoreIndex("values"), range);
    }

    fn releaseAttrs(self: *ObjectHeap, range: AttrRange) void {
        self.releaseStoreRange(comptime rangeStoreIndex("attrs"), range);
    }

    fn releaseAttrPositions(self: *ObjectHeap, range: AttrPosRange) void {
        self.releaseStoreRange(comptime rangeStoreIndex("attr_pos"), range);
    }

    fn releaseBytes(self: *ObjectHeap, range: ByteRange) void {
        self.releaseStoreRange(comptime rangeStoreIndex("bytes"), range);
    }

    fn reserveValuesLocal(self: *ObjectHeap, n: u32) !ValueRange {
        return self.reserveStoreLocal(comptime rangeStoreIndex("values"), n);
    }

    /// Reserve `n` slots of attr storage for a merge in progress.
    /// Caller writes into the returned range via `attrsMutSlice` and
    /// publishes the final entry count with `publishMergedAttrs`. Used
    /// by attr-set merge primitives to skip a per-merge ArrayList +
    /// extra copy.
    pub fn reserveAttrsForMerge(self: *ObjectHeap, n: u32) !PendingAttrs {
        return .{ .range = try self.reserveAttrsLocal(n) };
    }

    pub fn reserveValuesForMerge(self: *ObjectHeap, n: u32) !ValueRange {
        return try self.reserveValuesLocal(n);
    }

    pub fn valuesMutSlice(self: *ObjectHeap, range: ValueRange) []Value {
        return self.values.sliceMut(range);
    }

    pub fn abortMergedValues(self: *ObjectHeap, range: ValueRange) void {
        self.releaseValues(range);
    }

    pub fn publishMergedShapedAttrsWithPositions(
        self: *ObjectHeap,
        range: ValueRange,
        shape_id: ShapeId,
        names_segment: u8,
        names_offset: u32,
        positions: AttrPositions,
    ) !ObjectId {
        if (range.len == 0 and positions.len == 0) if (self.empty_attrs_id) |id| {
            return id;
        };
        const object = self.beginObjectSlot() catch |err| {
            if (positions.heapLen() != 0) self.releaseAttrPositions(positions.heapRange());
            return err;
        };
        return self.commitObjectSlot(object, Object.initShapedAttrs(range, shape_id, names_segment, names_offset, positions));
    }

    pub fn attrsMutSlice(self: *ObjectHeap, pending: PendingAttrs) AttrsViewMut {
        return self.attrsViewMutOf(pending.range);
    }

    pub fn abortMergedAttrs(self: *ObjectHeap, pending: PendingAttrs) void {
        self.releaseAttrs(pending.range);
    }

    /// Commit a partially-filled reservation as a new attrs object. Return the
    /// unused suffix immediately: it has no owner for sweep to find later.
    pub fn publishMergedAttrs(self: *ObjectHeap, pending: PendingAttrs, actual: u32) !ObjectId {
        const object = try self.beginObjectSlot();
        self.releaseAttrsTail(pending.range, actual);
        if (actual == 0) if (self.empty_attrs_id) |id| {
            self.abortObjectSlot(object);
            return id;
        };
        const trimmed: AttrRange = .{
            .segment = pending.range.segment,
            .offset = pending.range.offset,
            .len = actual,
        };
        return self.commitObjectSlot(object, Object.initAttrs(trimmed, .none));
    }

    fn reserveAttrsLocal(self: *ObjectHeap, n: u32) !AttrRange {
        return self.reserveStoreLocal(comptime rangeStoreIndex("attrs"), n);
    }

    fn reserveAttrPositionsLocal(self: *ObjectHeap, n: u32) !AttrPosRange {
        return self.reserveStoreLocal(comptime rangeStoreIndex("attr_pos"), n);
    }

    fn releaseAttrsTail(self: *ObjectHeap, range: AttrRange, actual: u32) void {
        std.debug.assert(actual <= range.len);
        if (actual == range.len) return;
        self.releaseAttrs(.{
            .segment = range.segment,
            .offset = range.offset + actual,
            .len = range.len - actual,
        });
    }

    fn releaseAttrPositionsTail(self: *ObjectHeap, range: AttrPosRange, actual: u32) void {
        std.debug.assert(actual <= range.len);
        if (actual == range.len) return;
        self.releaseAttrPositions(.{
            .segment = range.segment,
            .offset = range.offset + actual,
            .len = range.len - actual,
        });
    }

    /// Threshold hook: once reserved bytes cross `collection.threshold_bytes`, request a
    /// (non-moving) collection to run at the next forceThunk safepoint — it marks
    /// live, promotes survivors in place, and frees dead ranges to the free lists.
    inline fn gcCheckThreshold(self: *ObjectHeap) void {
        if (self.totalReservedBytes() >= self.collection.threshold_bytes.load(.monotonic)) self.collection.requestCollect();
    }

    /// Ranges at least this long (in stored bytes) count toward the
    /// pre-arming large-range trigger.
    pub const gc_large_range_bytes: u64 = 8 << 10;

    /// Pre-arming large-range hook (cold: each call reserves at least
    /// `gc_large_range_bytes`). Large ranges are where garbage retained below the arm line
    /// costs the most memory per allocation, and ordinary evaluations reserve
    /// few of them; a stream of them is the signature of repeatedly copying a
    /// growing collection (`foldl' (acc: x: acc ++ [x])`). Their volume
    /// requests arming early, before that churn is pinned under the 1 GiB arm
    /// line. A no-op once armed (`threshold_bytes` is disarmed) or with no
    /// collection policy.
    noinline fn gcCheckLargeThreshold(self: *ObjectHeap, bytes: u64) void {
        @branchHint(.cold);
        if (self.collection.threshold_bytes.load(.monotonic) == std.math.maxInt(u64)) return;
        const total = self.collection.large_reserved_bytes.fetchAdd(bytes, .monotonic) + bytes;
        if (total >= self.collection.pacing.large_arm_bytes) self.collection.requestCollect();
    }

    /// Register the collect callback. Fired at
    /// a safepoint via `gcRunCollect` when a collection has been requested.
    pub fn setGcHook(self: *ObjectHeap, hook: GcHook) void {
        self.collection.hook = hook;
    }

    /// Allocate the shared empty-`[]`/`{}` singletons if not already present.
    /// Call once at bootstrap (see `Engine.ensureBuiltins`), on the main
    /// thread and before GC arming, so both ids fall below
    /// `collection.bootstrap_end` and stay pinned. Idempotent. The `addList`/
    /// `addAttrs` calls below observe `empty_*_id == null` and allocate real
    /// slots, which we then cache; every later empty returns these ids.
    pub fn ensureEmptySingletons(self: *ObjectHeap) !void {
        // Complete either half independently so an allocation failure between
        // the two assignments cannot leave future calls believing bootstrap
        // finished.
        if (self.empty_list_id == null)
            self.empty_list_id = try self.addList(&.{});
        if (self.empty_attrs_id == null)
            self.empty_attrs_id = try self.addAttrs(&.{});
    }

    pub fn add(self: *ObjectHeap, object: Object) !ObjectId {
        const pending = try self.beginObjectSlot();
        return self.commitObjectSlot(pending, object);
    }

    fn noteObjectCreated(self: *ObjectHeap, id: ObjectId, object: Object) void {
        if (object.tag() == .thunk) self.currentLocal().thunks_created += 1;
        // `-Dprof-main` creation-context probe: tag the thunk with whether
        // it was created on the demand chain (vs. inside speculative work).
        // Post-fill, pre-publish — no reader can observe the slot yet.
        if (comptime prof_census_enabled) {
            if (object.tag() == .thunk)
                self.objects.getMut(id).thunk.prof.created_demand = !self.currentLocal().spec_ctx;
        }
    }

    /// Begin an object construction transaction. No other object allocation
    /// may occur on this worker before commit/abort: fresh reservations are
    /// rolled back by rewinding the worker TLAB, and the young-slot record is
    /// the list tail. This deliberately narrow lifetime covers heap
    /// constructors and the single-threaded `builtins.builtins` self-reference.
    pub fn beginObjectSlot(self: *ObjectHeap) !PendingObjectSlot {
        const local = self.currentLocal();
        // Tracking must be infallible after an id has been removed from a free
        // list or a TLAB cursor has advanced.
        if (self.collection.collect_enabled)
            try local.gc_young_slots.ensureUnusedCapacity(self.allocator, 1);

        const pending: PendingObjectSlot = blk: {
            // Reuse a slot freed by a prior collection (own shard, else
            // work-steal from a peer). Detector leaves freed slots unused so
            // use-after-free is caught.
            if (self.collection.collect_enabled and !self.collection.disable_reuse and !gc_debug) {
                if (self.gcReuseObject(local)) |rid| {
                    local.object_reuse_hits += 1;
                    break :blk .{ .id = rid, .reused = true };
                }
                local.object_reuse_misses += 1;
            }
            const chunk = &local.object;
            if (chunk.cursor < chunk.end) {
                const cid = ObjectStore.globalIdOf(chunk.segment, chunk.cursor);
                chunk.cursor += 1;
                break :blk .{ .id = cid, .reused = false };
            }
            const refilled = try self.objects.reserve(self.allocator, object_chunk_size);
            local.object_fresh_refills += 1;
            chunk.segment = refilled.segment;
            chunk.cursor = refilled.offset;
            chunk.end = refilled.offset + refilled.len;
            const cid = ObjectStore.globalIdOf(chunk.segment, chunk.cursor);
            chunk.cursor += 1;
            break :blk .{ .id = cid, .reused = false };
        };
        // Record the id in this worker's young-slot list: the minor iterates
        // exactly these (O(young)), and it's robust to slot reuse and the
        // reserved-vs-filled TLAB tail (both of which broke an id-range frontier).
        if (self.collection.collect_enabled) {
            local.gc_young_slots.appendAssumeCapacity(pending.id);
            self.gcNoteAlloc(local, @sizeOf(Object));
        }
        return pending;
    }

    /// Publish a fully initialized object and consume its reservation.
    pub fn commitObjectSlot(self: *ObjectHeap, pending: PendingObjectSlot, object: Object) ObjectId {
        self.objects.getMut(pending.id).* = object;
        // In the UAF-detector build the alloc bitmap must be live between
        // collections (every heap read asserts the bit), so set it per fill.
        // In release builds the bitmap is reconstructed at collection time
        // (`gcReconstructAllocBits`) from the id range minus the free lists,
        // keeping this hot path free of GC work.
        if (comptime gc_debug) {
            // `collection.rootActive()` (not `collection.collect_enabled`): in constrained mode
            // bits go live from eval start so the pre-arming region [bootstrap_
            // end, track_from) has precise per-object bits for the major sweep +
            // assert. Non-constrained: identical to gating on collect_enabled.
            if (self.collection.rootActive()) self.gcSetAllocBit(pending.id);
        }
        self.noteObjectCreated(pending.id, object);
        return pending.id;
    }

    /// Cancel an unpublished object reservation without allocation.
    pub fn abortObjectSlot(self: *ObjectHeap, pending: PendingObjectSlot) void {
        const local = self.currentLocal();
        if (self.collection.collect_enabled) {
            const young = local.gc_young_slots.pop().?;
            std.debug.assert(young == pending.id);
        }
        if (pending.reused) {
            // gcReuseObject always pops from a worker-local vector (refilling
            // it first when necessary), so the pop left room for this return.
            local.gc_free_objects.appendAssumeCapacity(pending.id);
            return;
        }
        const chunk = &local.object;
        std.debug.assert(chunk.cursor > 0);
        std.debug.assert(ObjectStore.globalIdOf(chunk.segment, chunk.cursor - 1) == pending.id);
        chunk.cursor -= 1;
    }

    // --- GC allocation and reclamation state ---

    /// Per-worker allocation bytes batched before publishing to the shared
    /// pacer counter: one relaxed RMW per this many bytes allocated.
    pub const gc_alloc_flush_bytes: u64 = 256 << 10;

    /// Pacer accounting for an allocation of `bytes` on `local` (armed only).
    /// Hot path: one add and compare; the shared counter is touched once per
    /// `gc_alloc_flush_bytes`.
    inline fn gcNoteAlloc(self: *ObjectHeap, local: *HeapLocal, bytes: u64) void {
        local.gc_alloc_pending += bytes;
        if (local.gc_alloc_pending >= gc_alloc_flush_bytes) self.gcFlushAlloc(local);
    }

    fn gcFlushAlloc(self: *ObjectHeap, local: *HeapLocal) void {
        @branchHint(.cold);
        const n = local.gc_alloc_pending;
        local.gc_alloc_pending = 0;
        const total = self.collection.alloc_since_gc.fetchAdd(n, .monotonic) + n;
        if (total >= self.collection.alloc_trigger.load(.monotonic)) self.collection.requestCollect();
    }

    /// Reset the pacer's allocation counters. World stopped.
    pub fn gcResetAllocCounters(self: *ObjectHeap) void {
        self.collection.alloc_since_gc.store(0, .monotonic);
        for (self.worker_locals) |*local| local.gc_alloc_pending = 0;
    }

    /// A/B knob (`FIX_GC_NOREUSE`): skip free-list reuse on the allocation hot
    /// paths (bump-allocate instead). Measurement only — loses the RSS bound.
    /// Lets us isolate reclaim's reuse cost/benefit. Set from the evaluator.
    pub fn gcSetDisableReuse(self: *ObjectHeap, v: bool) void {
        self.collection.disable_reuse = v;
    }

    /// Is the alloc-bit set for `id`? (Detector helper.) Atomic load — the
    /// bitmap is written concurrently by other workers' fills at --workers>1
    /// (pre-sized in `gcEnableCollect`, so the array never moves).
    fn gcAllocBitSet(self: *const ObjectHeap, id: ObjectId) bool {
        const word = id >> 6;
        if (word >= self.collection.alloc_bits.len) return false;
        const w = @atomicLoad(u64, &self.collection.alloc_bits[word], .monotonic);
        return w & (@as(u64, 1) << @intCast(id & 63)) != 0;
    }

    /// Test-only liveness observation after an explicit collection. The GC
    /// bitmap access is compile-time absent from non-test builds.
    pub fn isObjectAllocatedForTest(self: *const ObjectHeap, id: ObjectId) bool {
        if (comptime !builtin.is_test) return false;
        if (id < self.gcSweepFloor()) return true;
        return self.gcAllocBitSet(id);
    }

    /// Detector: trap if a *tracked* slot is read after being freed.
    inline fn gcAssertLive(self: *const ObjectHeap, id: ObjectId) void {
        if (comptime !gc_debug) return;
        if (self.collection.collect_enabled and id >= self.gcSweepFloor() and !self.gcAllocBitSet(id)) {
            // Reuse is off in the detector, so the slot still holds its real
            // payload — print the kind so we know which root is missing.
            std.debug.print("GC use-after-free: object {d} (kind={s}) read after sweep\n", .{ id, @tagName(self.objects.get(id).tag()) });
            self.gcDumpDeadObjectContext(id);
            @panic("gc use-after-free");
        }
    }

    /// Crash-time forensics for the detector's use-after-free trap: the dead
    /// object's generation boundaries and every LIVE referrer (the parent
    /// whose trace should have marked it — its liveness state tells us which
    /// root/edge went missing). Racy (the world is running), best-effort.
    fn gcDumpDeadObjectContext(self: *const ObjectHeap, dead: ObjectId) void {
        std.debug.print("  boundaries: bootstrap_end={d} track_from={d} count={d} (dead {s} arming)\n", .{
            self.collection.bootstrap_end,
            self.collection.track_from,
            self.objects.count(),
            if (dead < self.collection.track_from) "PRE" else "POST",
        });
        const dead_old = blk: {
            const word = dead >> 6;
            if (word >= self.collection.old_bits.len) break :blk false;
            break :blk self.collection.old_bits[word] & (@as(u64, 1) << @intCast(dead & 63)) != 0;
        };
        std.debug.print("  dead gen: {s}\n", .{if (dead_old) "OLD" else "YOUNG"});
        var shown: u32 = 0;
        var id: ObjectId = 0;
        const n = self.objects.count();
        while (id < n and shown < 12) : (id += 1) {
            if (id >= self.gcSweepFloor() and !self.gcAllocBitSet(id)) continue; // dead parents don't constrain
            const obj = self.objects.get(id);
            const referred = switch (obj.tag()) {
                .list => rangeHasId(self.values.slice(obj.list.range), dead),
                .mapped_list => blk: {
                    const ml = &obj.mapped_list;
                    if (ml.base == dead or (gcHeapId(ml.func) orelse std.math.maxInt(ObjectId)) == dead) break :blk true;
                    const flat = ml.loadFlattened(.monotonic);
                    if (isPublishedFlat(flat) and flat == dead) break :blk true;
                    break :blk false;
                },
                .gen_list => blk: {
                    const gl = &obj.gen_list;
                    if ((gcHeapId(gl.func) orelse std.math.maxInt(ObjectId)) == dead) break :blk true;
                    const flat = gl.loadFlattened(.monotonic);
                    if (isPublishedFlat(flat) and flat == dead) break :blk true;
                    break :blk false;
                },
                .closure => rangeHasId(self.values.slice(obj.closure.upvalues), dead),
                .builtin_closure => rangeHasId(self.values.slice(obj.builtin_closure.args), dead),
                .partial_app => (gcHeapId(obj.partial_app.func) orelse std.math.maxInt(ObjectId)) == dead or
                    rangeHasId(self.values.slice(obj.partial_app.args), dead),
                .attrs => blk: {
                    for (self.attrs.slice(obj.attrs.attrRange())) |v|
                        if ((gcHeapId(v) orelse std.math.maxInt(ObjectId)) == dead) break :blk true;
                    break :blk false;
                },
                .shaped_attrs => rangeHasId(self.values.slice(obj.shaped_attrs.valueRange()), dead),
                .thunk => future_mod.stateFieldRaw(obj.thunk.future.loadRaw(.monotonic)) == 2 and // resolved
                    (gcHeapId(.{ .bits = obj.thunk.payload.result.bits }) orelse std.math.maxInt(ObjectId)) == dead,
                else => false,
            };
            if (referred) {
                const old = blk: {
                    const word = id >> 6;
                    if (word >= self.collection.old_bits.len) break :blk false;
                    break :blk self.collection.old_bits[word] & (@as(u64, 1) << @intCast(id & 63)) != 0;
                };
                std.debug.print("  referrer {d} kind={s} gen={s} {s}-arming\n", .{
                    id,
                    @tagName(obj.tag()),
                    if (old) "OLD" else "YOUNG",
                    if (id < self.collection.track_from) "PRE" else "POST",
                });
                shown += 1;
            }
        }
        if (shown == 0) std.debug.print("  no live heap referrer found (native-only reference)\n", .{});
    }

    fn rangeHasId(values: []const Value, dead: ObjectId) bool {
        for (values) |v| if ((gcHeapId(v) orelse std.math.maxInt(ObjectId)) == dead) return true;
        return false;
    }

    /// Total bytes ever reserved across every backing store — the committed-RSS
    /// proxy. Reuse keeps the cursors (and this) from growing, so it
    /// plateaus near the threshold once collection keeps up.
    pub fn totalReservedBytes(self: *const ObjectHeap) u64 {
        var total = @as(u64, self.objects.count()) * @sizeOf(Object);
        inline for (range_stores) |row|
            total += @as(u64, @field(self, row.store).count()) * row.Store.stored_slot_bytes;
        return total;
    }

    pub fn gcCollectRequested(self: *const ObjectHeap) bool {
        return self.collection.collectRequested();
    }

    /// Rebuild the alloc bitmap (which slots are filled-and-live) from
    /// scratch at a collection safepoint, so the per-alloc fast path needn't
    /// set bits incrementally. Filled = every tracked id `[track_from,
    /// count)` MINUS (a) each worker's reserved-but-unfilled object-chunk
    /// tail and (b) the currently-free slots. Relies on the object id space
    /// being dense with no gaps other than every worker's current-chunk tail.
    /// Release builds only; the detector build keeps the incremental bitmap
    /// (it asserts liveness on every read, between collections).
    /// Lowest ObjectId a major sweep may reclaim: the pre-arming boundary in
    /// constrained mode (`collection.root_always`), else the arming boundary (pre-arming
    /// region pinned). Doubles as the detector's read-after-free assert floor.
    /// Lowest id a sweep may free: everything below it is pinned for the
    /// heap's life and must be treated as a root by a full mark.
    pub inline fn gcSweepFloor(self: *const ObjectHeap) ObjectId {
        return if (self.collection.root_always) self.collection.bootstrap_end else self.collection.track_from;
    }

    /// Detector build: size the alloc bitmap to the whole object id space so
    /// per-fill bit-sets never realloc under a concurrent reader/setter at
    /// --workers>1. Debug only. Called at arming, or earlier at
    /// gcEnableBudget in constrained mode (bits go live from eval start there).
    pub fn gcPresizeAllocBits(self: *ObjectHeap) void {
        if (comptime !gc_debug) return;
        const words = (@as(usize, object_max_slots) + 63) >> 6;
        // Already sized (before any thread could set a bit): keep the bits.
        if (self.collection.alloc_bits.len == words) return;
        self.collection.alloc_bits = self.allocator.realloc(self.collection.alloc_bits, words) catch self.collection.alloc_bits;
        @memset(self.collection.alloc_bits, 0);
    }

    /// Detector build, after a heap image load: every loaded slot at or
    /// above the sweep floor that is not on a free list is allocated.
    pub fn gcMarkLoadedAllocated(self: *ObjectHeap) void {
        if (comptime !gc_debug) return;
        self.ensureImageFreeListsLoaded();
        const n = self.objects.count();
        if ((@as(usize, n) + 63) >> 6 > self.collection.alloc_bits.len) self.gcPresizeAllocBits();
        gcSetBitRange(self.collection.alloc_bits, self.gcSweepFloor(), n);
        for (self.gc_shared_free_objects.items) |id| {
            const word = id >> 6;
            if (word < self.collection.alloc_bits.len) self.collection.alloc_bits[word] &= ~(@as(u64, 1) << @intCast(id & 63));
        }
    }

    pub fn gcReconstructAllocBits(self: *ObjectHeap) void {
        self.ensureImageFreeListsLoaded();
        const n = self.objects.count();
        const words = (@as(usize, n) + 63) >> 6;
        if (self.collection.alloc_bits.len < words) {
            const old_len = self.collection.alloc_bits.len;
            self.collection.alloc_bits = self.allocator.realloc(self.collection.alloc_bits, words) catch return;
            @memset(self.collection.alloc_bits[old_len..words], 0);
        }
        @memset(self.collection.alloc_bits[0..words], 0);
        gcSetBitRange(self.collection.alloc_bits, self.gcSweepFloor(), n);
        // Exclude each worker's reserved-but-unfilled current object chunk.
        for (self.worker_locals) |*wl| {
            const lo = ObjectStore.globalIdOf(wl.object.segment, wl.object.cursor);
            const hi = ObjectStore.globalIdOf(wl.object.segment, wl.object.end);
            if (hi > lo) gcClearBitRange(self.collection.alloc_bits, lo, hi);
        }
        // Exclude TLAB tails discarded at arming: reserved, never filled, and
        // above the sweep floor when every allocation is rooted precisely
        // (`root_always`). Sweeping one would put its ids on a free list that
        // `gcRetireObjectChunks` later extends with the same tail again.
        for (self.discarded_object_tails.items) |r| gcClearBitRange(self.collection.alloc_bits, r[0], r[1]);
        // Exclude slots already on any worker's object free list (freed by a
        // prior collection, not yet reused).
        for (self.worker_locals) |*wl| {
            for (wl.gc_free_objects.items) |id| {
                const word = id >> 6;
                if (word < self.collection.alloc_bits.len) self.collection.alloc_bits[word] &= ~(@as(u64, 1) << @intCast(id & 63));
            }
        }
        for (self.gc_shared_free_objects.items) |id| {
            const word = id >> 6;
            if (word < self.collection.alloc_bits.len) self.collection.alloc_bits[word] &= ~(@as(u64, 1) << @intCast(id & 63));
        }
    }

    /// Set alloc bits for the half-open id range `[lo, hi)`.
    fn gcSetBitRange(bits: []u64, lo: ObjectId, hi: ObjectId) void {
        var id = lo;
        while (id < hi and (id & 63) != 0) : (id += 1) bits[id >> 6] |= @as(u64, 1) << @intCast(id & 63);
        while (id + 64 <= hi) : (id += 64) bits[id >> 6] = ~@as(u64, 0);
        while (id < hi) : (id += 1) bits[id >> 6] |= @as(u64, 1) << @intCast(id & 63);
    }

    /// Clear alloc bits for the half-open id range `[lo, hi)`.
    fn gcClearBitRange(bits: []u64, lo: ObjectId, hi: ObjectId) void {
        var id = lo;
        while (id < hi) : (id += 1) {
            const word = id >> 6;
            if (word < bits.len) bits[word] &= ~(@as(u64, 1) << @intCast(id & 63));
        }
    }

    fn gcSetAllocBit(self: *ObjectHeap, id: ObjectId) void {
        // Detector-only (gc_debug), called per object fill. The bitmap is
        // pre-sized in `gcEnableCollect` so it never reallocs here; concurrent
        // fills from other workers at --workers>1 are handled with atomic-or.
        const word = id >> 6;
        if (word >= self.collection.alloc_bits.len) return;
        _ = @atomicRmw(u64, &self.collection.alloc_bits[word], .Or, @as(u64, 1) << @intCast(id & 63), .monotonic);
    }

    // ===================================================================
    // Generational collection
    // ===================================================================

    /// Is object `id` young? Old ⇒ its bit is set (promoted in a prior minor);
    /// young ⇒ clear or beyond the (STW-grown) bitmap. No allocation barrier.
    pub inline fn gcIsYoung(self: *const ObjectHeap, id: ObjectId) bool {
        // Bootstrap objects are pinned and treated as old so later edges from
        // them to young objects enter the remembered set.
        if (id < self.collection.track_from) return false;
        const word = id >> 6;
        if (word >= self.collection.old_bits.len) return true;
        return self.collection.old_bits[word] & (@as(u64, 1) << @intCast(id & 63)) == 0;
    }

    pub inline fn gcSetOld(self: *ObjectHeap, id: ObjectId) void {
        const word = id >> 6;
        if (word >= self.collection.old_bits.len) return;
        // Parallel minor sweepers may promote ids in the same bitmap word.
        _ = @atomicRmw(u64, &self.collection.old_bits[word], .Or, @as(u64, 1) << @intCast(id & 63), .monotonic);
    }

    /// Grow the generation bitmap to cover `[0, count)` (new words zeroed ⇒
    /// young). STW only, so plain (non-atomic).
    pub fn gcGrowOldBits(self: *ObjectHeap, count: u32) void {
        const words = (@as(usize, count) + 63) >> 6;
        if (self.collection.old_bits.len < words) {
            const old_len = self.collection.old_bits.len;
            self.collection.old_bits = self.allocator.realloc(self.collection.old_bits, words) catch return;
            @memset(self.collection.old_bits[old_len..words], 0);
        }
    }

    /// If a Value carries a heap ObjectId, return it (inlined here to avoid a
    /// gc-module import cycle — mirrors `gc.hasObjectRef`).
    pub inline fn gcHeapId(v: Value) ?ObjectId {
        if (v.isList() or v.isAttrs() or v.isThunk() or v.isClosure() or
            v.isBuiltinClosure() or v.isContextString() or v.isBoxedInt() or
            v.isPartialApp() or v.isHeapString()) return v.asObjectId();
        return null;
    }

    /// Write barrier: `source` (an old object) now references `referent`. Record
    /// the source for the next minor iff this is a genuine old→young edge; every
    /// other case bails cheaply. Fired at the write-once mutation sites (thunk
    /// resolve, merge flatten, cell bind).
    pub inline fn gcRecordEdge(self: *ObjectHeap, source: ObjectId, referent: Value) void {
        if (!self.collection.collect_enabled) return;
        const ref_id = gcHeapId(referent) orelse return;
        if (!self.gcIsYoung(ref_id)) return; // referent already old
        if (self.gcIsYoung(source)) return; // source young → not old→young
        // Dropping an old→young edge permits a live young object to be swept
        // during the next minor collection. The remembered set is therefore
        // correctness metadata, not an optional optimization.
        self.currentLocal().gc_remset.append(self.allocator, source) catch @panic("gc remembered set exhausted");
    }

    /// GC minor-collect statistics; populated by the collector
    /// driver in `heap/collector.zig`.
    pub const MinorStats = struct {
        promoted: u64 = 0,
        freed: u64 = 0,
    };

    /// Grab the next marker slot for this worker (collector or peer). A slot
    /// `>= marker_count` means "don't participate — park idle". Called by both
    /// the collector and the parallel-mark helper hook.
    pub fn gcMarkSlotGrab(self: *ObjectHeap) u32 {
        return self.collection.mark_slot.fetchAdd(1, .acq_rel);
    }

    /// Post-major-sweep reconciliation of the generational state. A full sweep
    /// reclaimed every unmarked object (young AND old), so the surviving set is
    /// exactly `mark_bits`. Tenure all of them (a full collection is a total
    /// tenure) and empty the per-worker young lists, so the young generation
    /// restarts empty: no live young objects, hence no old→young edges, hence
    /// the caller can drop the remembered set. STW-only.
    pub fn gcMajorReconcile(self: *ObjectHeap, mark_bits: []const u64) void {
        const n = self.objects.count();
        self.gcGrowOldBits(n);
        // Clear the whole generation bitmap first, THEN re-tenure survivors: a
        // just-freed OLD slot must lose its old bit, or when the allocator reuses
        // it the object is wrongly seen as old — the write barrier skips its
        // old→young edges and the next minor never scans it (use-after-free).
        // Bootstrap ids below the tracking boundary are old via that check, not
        // the bit, so clearing them here is harmless. STW only.
        const words = (@as(usize, n) + 63) >> 6;
        @memset(self.collection.old_bits[0..@min(words, self.collection.old_bits.len)], 0);
        for (mark_bits, 0..) |word, wi| {
            var w = word;
            while (w != 0) {
                const bit = @ctz(w);
                self.gcSetOld(@intCast(wi * 64 + @as(usize, bit)));
                w &= w - 1;
            }
        }
        for (self.worker_locals) |*wl| wl.gc_young_slots.clearRetainingCapacity();
        // Constrained mode: this major swept the pre-arming region too, so unify
        // the tracked frontier down to the bootstrap boundary. gcIsYoung's hard
        // floor is the tracking boundary; lowering it lets a
        // reused pre-arming slot be correctly young-eligible instead of
        // mis-tagged permanently-old (which would skip its write barrier → UAF).
        if (self.collection.root_always) self.collection.track_from = self.collection.bootstrap_end;
    }

    pub inline fn objectCount(self: *const ObjectHeap) u32 {
        return self.objects.count();
    }

    /// Unchecked slot access for verification, GC, and image persistence code
    /// that guards liveness explicitly via slot generation or `freeObjectBits`.
    pub inline fn rawObject(self: *const ObjectHeap, id: ObjectId) *const Object {
        return self.objects.get(id);
    }

    pub inline fn rawObjectMut(self: *ObjectHeap, id: ObjectId) *Object {
        return self.objects.getMut(id);
    }

    pub inline fn objectsPrefix(self: *const ObjectHeap, n: u32) []const Object {
        return if (n > 0) @as([*]const Object, @ptrCast(self.objects.get(0)))[0..n] else &.{};
    }

    pub fn mapObjectsFromFile(self: *ObjectHeap, fd: std.posix.fd_t, file_offset: u64, file_len: usize, n: u32) !void {
        try self.objects.mapFromFile(fd, file_offset, file_len, n);
    }

    pub fn objectsRawBytesMut(self: *ObjectHeap, byte_len: usize) []align(std.heap.page_size_min) u8 {
        return self.objects.rawBytesMut(byte_len);
    }

    pub fn setObjectCountForDelta(self: *ObjectHeap, n: u32) !void {
        try self.objects.setLoadedCount(n);
    }

    pub fn zeroObjectSlot(self: *ObjectHeap, id: ObjectId) void {
        @memset(std.mem.asBytes(self.objects.getMut(id)), 0);
    }

    pub inline fn valueSlice(self: *const ObjectHeap, range: ValueRange) []const Value {
        return self.values.slice(range);
    }

    pub inline fn contextNames(self: *const ObjectHeap, range: AttrRange) []const InternId {
        return self.attrs.sliceSecond(range);
    }

    pub inline fn bytecodeUpvalues(self: *const ObjectHeap, b: *const BytecodeThunk) []const Value {
        return b.upvalues(&self.values);
    }

    pub inline fn deferredEnv(self: *const ObjectHeap, d: *const DeferredThunk) []const Value {
        return d.env(&self.values);
    }

    pub fn getMut(self: *ObjectHeap, id: ObjectId) *Object {
        self.gcAssertLive(id);
        return self.objects.getMut(id);
    }

    pub fn get(self: *const ObjectHeap, id: ObjectId) *const Object {
        self.gcAssertLive(id);
        return self.objects.get(id);
    }

    pub inline fn isVirtualList(self: *const ObjectHeap, id: ObjectId) bool {
        const t = self.get(id).tag();
        return t == .mapped_list or t == .gen_list;
    }

    /// Return a read-only flat slice if `id` is already `.list` or a flattened
    /// virtual list, or `null` if `id` is an unflattened virtual list.
    pub fn peekFlatList(self: *const ObjectHeap, id: ObjectId) !?[]const Value {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .list => self.values.slice(obj.list.range),
            .mapped_list => blk: {
                const flat = obj.mapped_list.loadFlattened(.acquire);
                if (!isPublishedFlat(flat)) break :blk null;
                break :blk self.values.slice(self.get(flat).list.range);
            },
            .gen_list => blk: {
                const flat = obj.gen_list.loadFlattened(.acquire);
                if (!isPublishedFlat(flat)) break :blk null;
                break :blk self.values.slice(self.get(flat).list.range);
            },
            else => error.InvalidObjectType,
        };
    }

    /// Read-only element lookup for non-strict renderers (`print`, lazy XML,
    /// `effect_message`): returns `null` when an index in a virtual list has
    /// never been projected (so the caller renders `<CODE>` / `<unevaluated />`
    /// without allocating a thunk).
    pub fn peekListItem(self: *const ObjectHeap, id: ObjectId, index: usize) !?Value {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .list => blk: {
                const items = self.values.slice(obj.list.range);
                if (index >= items.len) return error.IndexOutOfBounds;
                break :blk items[index];
            },
            .mapped_list => blk: {
                const ml = &obj.mapped_list;
                if (index >= ml.len) return error.IndexOutOfBounds;
                const flat = ml.loadFlattened(.acquire);
                if (isPublishedFlat(flat)) {
                    break :blk self.values.slice(self.get(flat).list.range)[index];
                }
                break :blk self.peekSparseSlot(ml.loadSlotsState(.acquire), @intCast(index));
            },
            .gen_list => blk: {
                const gl = &obj.gen_list;
                if (index >= gl.len) return error.IndexOutOfBounds;
                const flat = gl.loadFlattened(.acquire);
                if (isPublishedFlat(flat)) {
                    break :blk self.values.slice(self.get(flat).list.range)[index];
                }
                break :blk self.peekSparseSlot(gl.loadSlotsState(.acquire), @intCast(index));
            },
            else => error.InvalidObjectType,
        };
    }

    fn peekSparseSlot(self: *const ObjectHeap, state: MappedAttrsObject.SlotsState, key: u32) ?Value {
        return switch (state) {
            .empty => null,
            .persisted => |r| if (r.len != 0) binarySearchAttr(self.attrsViewOf(r), key) else null,
            .live => |slots| blk: {
                if (slots.persisted.len != 0) {
                    if (binarySearchAttr(self.attrsViewOf(slots.persisted), key)) |v| break :blk v;
                }
                slots.mu.lock();
                defer slots.mu.unlock();
                break :blk slots.entries.get(key);
            },
        };
    }

    pub fn getList(self: *ObjectHeap, id: ObjectId) ![]const Value {
        const obj = self.get(id);
        if (obj.tag() == .list) return self.values.slice(obj.list.range);
        return self.getListSlow(id);
    }

    noinline fn getListSlow(self: *ObjectHeap, id: ObjectId) ![]const Value {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .mapped_list, .gen_list => self.values.slice(self.get(try self.flattenList(id)).list.range),
            else => error.InvalidObjectType,
        };
    }

    pub fn getListLen(self: *const ObjectHeap, id: ObjectId) !usize {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .list => obj.list.range.len,
            .mapped_list => obj.mapped_list.len,
            .gen_list => obj.gen_list.len,
            else => error.InvalidObjectType,
        };
    }

    pub fn getListItem(self: *ObjectHeap, id: ObjectId, index: usize) anyerror!Value {
        const obj = self.get(id);
        if (obj.tag() == .list) {
            const items = self.values.slice(obj.list.range);
            if (index >= items.len) return error.IndexOutOfBounds;
            return items[index];
        }
        return self.getListItemSlow(id, index);
    }

    noinline fn getListItemSlow(self: *ObjectHeap, id: ObjectId, index: usize) anyerror!Value {
        const obj = self.get(id);
        switch (obj.tag()) {
            .mapped_list => {
                const ml = &obj.mapped_list;
                if (index >= ml.len) return error.IndexOutOfBounds;
                const flat = ml.loadFlattened(.acquire);
                if (isPublishedFlat(flat)) {
                    return self.values.slice(self.get(flat).list.range)[index];
                }
                if (flat == flattening_list) {
                    const done = try self.flattenList(id);
                    return self.values.slice(self.get(done).list.range)[index];
                }
                return self.getOrCreateMappedListSlot(id, @intCast(index));
            },
            .gen_list => {
                const gl = &obj.gen_list;
                if (index >= gl.len) return error.IndexOutOfBounds;
                const flat = gl.loadFlattened(.acquire);
                if (isPublishedFlat(flat)) {
                    return self.values.slice(self.get(flat).list.range)[index];
                }
                if (flat == flattening_list) {
                    const done = try self.flattenList(id);
                    return self.values.slice(self.get(done).list.range)[index];
                }
                return self.getOrCreateGenListSlot(id, @intCast(index));
            },
            else => return error.InvalidObjectType,
        }
    }

    pub fn addMappedList(self: *ObjectHeap, base: ObjectId, len: u32, func: Value) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = (@as(u64, base) << 32) | len;
            if (self.reuseNamed(mapped_list_code_tag, &.{func}, extra, .mapped_list, &name, &sig)) |old| return old;
        }
        const id = try self.add(Object.initMappedList(base, len, func));
        return self.noteNamed(id, name, sig);
    }

    pub fn addGenList(self: *ObjectHeap, len: u32, func: Value) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            if (self.reuseNamed(gen_list_code_tag, &.{func}, len, .gen_list, &name, &sig)) |old| return old;
        }
        const id = try self.add(Object.initGenList(len, func));
        return self.noteNamed(id, name, sig);
    }

    fn addVirtualListElementThunk(self: *ObjectHeap, list_id: ObjectId, func: Value, arg: Value, index: u32) !ObjectId {
        if (self.incremental) |inc| {
            const local = self.currentLocal();
            const saved_naming = local.inc_naming;
            const cur_update = (saved_naming orelse &local.inc_naming_default).update;
            var scoped = incremental.Naming.scoped(inc.names[list_id], cur_update);
            local.inc_naming = &scoped;
            defer local.inc_naming = saved_naming;
            return self.addApply1ThunkKeyed(func, arg, @as(u64, index) + 1);
        }
        return self.addApply1Thunk(func, arg);
    }

    fn getOrCreateMappedListSlot(self: *ObjectHeap, id: ObjectId, index: u32) anyerror!Value {
        const slots = try self.ensureSparseSlots(&self.getMut(id).mapped_list.slots_raw);
        if (slots.persisted.len != 0) {
            if (binarySearchAttr(self.attrsViewOf(slots.persisted), index)) |v| return v;
        }
        {
            slots.mu.lock();
            const flat = self.get(id).mapped_list.loadFlattened(.seq_cst);
            if (isPublishedFlat(flat)) {
                slots.mu.unlock();
                return self.values.slice(self.get(flat).list.range)[index];
            }
            if (flat == flattening_list) {
                slots.mu.unlock();
                const done = try self.flattenList(id);
                return self.values.slice(self.get(done).list.range)[index];
            }
            if (slots.entries.get(index)) |cached| {
                slots.mu.unlock();
                return cached;
            }
            slots.mu.unlock();
        }
        const ml = self.get(id).mapped_list;
        const base_item = try self.getListItem(ml.base, index);
        const tid = try self.addVirtualListElementThunk(id, ml.func, base_item, index);
        const val = Value.thunk(tid);
        slots.mu.lock();
        const flat = self.get(id).mapped_list.loadFlattened(.seq_cst);
        if (isPublishedFlat(flat)) {
            slots.mu.unlock();
            return self.values.slice(self.get(flat).list.range)[index];
        }
        if (flat == flattening_list) {
            slots.mu.unlock();
            const done = try self.flattenList(id);
            return self.values.slice(self.get(done).list.range)[index];
        }
        const gop = slots.entries.getOrPut(self.allocator, index) catch |err| {
            slots.mu.unlock();
            return err;
        };
        if (gop.found_existing) {
            const existing = gop.value_ptr.*;
            slots.mu.unlock();
            return existing;
        }
        gop.value_ptr.* = val;
        slots.mu.unlock();
        self.gcRecordEdge(id, val);
        return val;
    }

    fn getOrCreateGenListSlot(self: *ObjectHeap, id: ObjectId, index: u32) anyerror!Value {
        const slots = try self.ensureSparseSlots(&self.getMut(id).gen_list.slots_raw);
        if (slots.persisted.len != 0) {
            if (binarySearchAttr(self.attrsViewOf(slots.persisted), index)) |v| return v;
        }
        {
            slots.mu.lock();
            const flat = self.get(id).gen_list.loadFlattened(.seq_cst);
            if (isPublishedFlat(flat)) {
                slots.mu.unlock();
                return self.values.slice(self.get(flat).list.range)[index];
            }
            if (flat == flattening_list) {
                slots.mu.unlock();
                const done = try self.flattenList(id);
                return self.values.slice(self.get(done).list.range)[index];
            }
            if (slots.entries.get(index)) |cached| {
                slots.mu.unlock();
                return cached;
            }
            slots.mu.unlock();
        }
        const gl = self.get(id).gen_list;
        const tid = try self.addVirtualListElementThunk(id, gl.func, Value.int(@intCast(index)), index);
        const val = Value.thunk(tid);
        slots.mu.lock();
        const flat = self.get(id).gen_list.loadFlattened(.seq_cst);
        if (isPublishedFlat(flat)) {
            slots.mu.unlock();
            return self.values.slice(self.get(flat).list.range)[index];
        }
        if (flat == flattening_list) {
            slots.mu.unlock();
            const done = try self.flattenList(id);
            return self.values.slice(self.get(done).list.range)[index];
        }
        const gop = slots.entries.getOrPut(self.allocator, index) catch |err| {
            slots.mu.unlock();
            return err;
        };
        if (gop.found_existing) {
            const existing = gop.value_ptr.*;
            slots.mu.unlock();
            return existing;
        }
        gop.value_ptr.* = val;
        slots.mu.unlock();
        self.gcRecordEdge(id, val);
        return val;
    }

    pub fn flattenList(self: *ObjectHeap, id: ObjectId) anyerror!ObjectId {
        const obj = self.get(id);
        switch (obj.tag()) {
            .list => return id,
            .mapped_list => {
                while (true) {
                    const cached = self.get(id).mapped_list.loadFlattened(.acquire);
                    if (isPublishedFlat(cached)) return cached;
                    if (cached == flattening_list) {
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    if (@cmpxchgWeak(
                        ObjectId,
                        &self.getMut(id).mapped_list.flattened_raw,
                        no_flattened_attrs,
                        flattening_list,
                        .seq_cst,
                        .acquire,
                    ) != null) continue;
                    break;
                }
                errdefer self.getMut(id).mapped_list.storeFlattened(no_flattened_attrs, .release);

                const ml = self.get(id).mapped_list;
                const base_items = try self.getList(ml.base);
                const out = try self.allocator.alloc(Value, base_items.len);
                defer self.allocator.free(out);
                for (base_items, out, 0..) |base_item, *dst, idx| {
                    const tid = try self.addVirtualListElementThunk(id, ml.func, base_item, @intCast(idx));
                    dst.* = Value.thunk(tid);
                }
                switch (self.get(id).mapped_list.loadSlotsState(.seq_cst)) {
                    .empty => {
                        const flat = try self.addList(out);
                        self.getMut(id).mapped_list.storeFlattened(flat, .release);
                        self.gcRecordEdge(id, Value.list(flat));
                        return flat;
                    },
                    .persisted => |pr| {
                        if (pr.len != 0) {
                            const pv = self.attrsViewOf(pr);
                            for (pv.names, pv.values) |idx, prev_val| {
                                if (idx < out.len) out[idx] = prev_val;
                            }
                        }
                        const flat = try self.addList(out);
                        self.getMut(id).mapped_list.storeFlattened(flat, .release);
                        self.gcRecordEdge(id, Value.list(flat));
                        return flat;
                    },
                    .live => |slots| {
                        slots.mu.lock();
                        defer slots.mu.unlock();
                        if (slots.persisted.len != 0) {
                            const pv = self.attrsViewOf(slots.persisted);
                            for (pv.names, pv.values) |idx, prev_val| {
                                if (idx < out.len) out[idx] = prev_val;
                            }
                        }
                        if (slots.entries.count() != 0) {
                            var it = slots.entries.iterator();
                            while (it.next()) |kv| {
                                const idx = kv.key_ptr.*;
                                if (idx < out.len) out[idx] = kv.value_ptr.*;
                            }
                        }
                        const flat = try self.addList(out);
                        self.getMut(id).mapped_list.storeFlattened(flat, .release);
                        self.gcRecordEdge(id, Value.list(flat));
                        slots.entries.clearAndFree(self.allocator);
                        return flat;
                    },
                }
            },
            .gen_list => {
                while (true) {
                    const cached = self.get(id).gen_list.loadFlattened(.acquire);
                    if (isPublishedFlat(cached)) return cached;
                    if (cached == flattening_list) {
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    if (@cmpxchgWeak(
                        ObjectId,
                        &self.getMut(id).gen_list.flattened_raw,
                        no_flattened_attrs,
                        flattening_list,
                        .seq_cst,
                        .acquire,
                    ) != null) continue;
                    break;
                }
                errdefer self.getMut(id).gen_list.storeFlattened(no_flattened_attrs, .release);

                const gl = self.get(id).gen_list;
                const out = try self.allocator.alloc(Value, gl.len);
                defer self.allocator.free(out);
                for (out, 0..) |*dst, idx| {
                    const tid = try self.addVirtualListElementThunk(id, gl.func, Value.int(@intCast(idx)), @intCast(idx));
                    dst.* = Value.thunk(tid);
                }
                switch (self.get(id).gen_list.loadSlotsState(.seq_cst)) {
                    .empty => {
                        const flat = try self.addList(out);
                        self.getMut(id).gen_list.storeFlattened(flat, .release);
                        self.gcRecordEdge(id, Value.list(flat));
                        return flat;
                    },
                    .persisted => |pr| {
                        if (pr.len != 0) {
                            const pv = self.attrsViewOf(pr);
                            for (pv.names, pv.values) |idx, prev_val| {
                                if (idx < out.len) out[idx] = prev_val;
                            }
                        }
                        const flat = try self.addList(out);
                        self.getMut(id).gen_list.storeFlattened(flat, .release);
                        self.gcRecordEdge(id, Value.list(flat));
                        return flat;
                    },
                    .live => |slots| {
                        slots.mu.lock();
                        defer slots.mu.unlock();
                        if (slots.persisted.len != 0) {
                            const pv = self.attrsViewOf(slots.persisted);
                            for (pv.names, pv.values) |idx, prev_val| {
                                if (idx < out.len) out[idx] = prev_val;
                            }
                        }
                        if (slots.entries.count() != 0) {
                            var it = slots.entries.iterator();
                            while (it.next()) |kv| {
                                const idx = kv.key_ptr.*;
                                if (idx < out.len) out[idx] = kv.value_ptr.*;
                            }
                        }
                        const flat = try self.addList(out);
                        self.getMut(id).gen_list.storeFlattened(flat, .release);
                        self.gcRecordEdge(id, Value.list(flat));
                        slots.entries.clearAndFree(self.allocator);
                        return flat;
                    },
                }
            },
            else => return error.InvalidObjectType,
        }
    }

    pub inline fn isFlatAttrs(obj: *const Object) bool {
        const t = obj.tag();
        return t == .attrs or t == .shaped_attrs;
    }

    pub inline fn flatAttrsLen(obj: *const Object) u32 {
        return switch (obj.tag()) {
            .attrs => obj.attrs.range_len,
            .shaped_attrs => obj.shaped_attrs.range_len,
            else => unreachable,
        };
    }

    pub inline fn flatAttrsView(self: *const ObjectHeap, obj: *const Object) AttrsView {
        return switch (obj.tag()) {
            .attrs => self.attrsViewOf(obj.attrs.attrRange()),
            .shaped_attrs => self.shapedAttrsViewOf(&obj.shaped_attrs),
            else => unreachable,
        };
    }

    pub inline fn flatAttrsNames(self: *const ObjectHeap, obj: *const Object) []const InternId {
        return switch (obj.tag()) {
            .attrs => self.attrs.sliceSecond(obj.attrs.attrRange()),
            .shaped_attrs => self.shapes.names.slice(obj.shaped_attrs.nameRange()),
            else => unreachable,
        };
    }

    pub inline fn flatAttrsPositions(obj: *const Object) AttrPositions {
        return switch (obj.tag()) {
            .attrs => obj.attrs.attrPositions(),
            .shaped_attrs => obj.shaped_attrs.attrPositions(),
            else => .none,
        };
    }

    pub inline fn flatAttrsShapeId(self: *const ObjectHeap, id: ObjectId) ?ShapeId {
        var cur = id;
        while (true) {
            const obj = self.get(cur);
            switch (obj.tag()) {
                .shaped_attrs => return obj.shaped_attrs.shape_id,
                .merge_attrs => {
                    const flat = obj.merge_attrs.loadFlattened(.acquire);
                    if (flat == no_flattened_attrs) return null;
                    cur = flat;
                },
                .mapped_attrs => {
                    const flat = obj.mapped_attrs.loadFlattened(.acquire);
                    cur = if (flat != no_flattened_attrs) flat else obj.mapped_attrs.base;
                },
                else => return null,
            }
        }
    }

    /// Return a flat, sorted attr slice, materializing a layered `//` merge
    /// when necessary. Materialization allocates and atomically publishes a
    /// memoized heap object; callers that only need one name should use
    /// `getAttrValueOpt` to keep the operation read-only.
    pub fn materializeAttrs(self: *ObjectHeap, id: ObjectId) !AttrsView {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .attrs => self.attrsViewOf(obj.attrs.attrRange()),
            .shaped_attrs => self.shapedAttrsViewOf(&obj.shaped_attrs),
            .merge_attrs => self.flatAttrsView(self.get(try self.flattenMerge(id))),
            .mapped_attrs => self.flatAttrsView(self.get(try self.flattenMappedAttrs(id))),
            else => error.InvalidObjectType,
        };
    }

    pub fn attrsViewOf(self: *const ObjectHeap, range: AttrRange) AttrsView {
        return .{ .names = self.attrs.sliceSecond(range), .values = self.attrs.slice(range) };
    }

    pub inline fn shapedAttrsViewOf(self: *const ObjectHeap, shaped: *const ShapedAttrsObject) AttrsView {
        return .{
            .names = self.shapes.names.slice(shaped.nameRange()),
            .values = self.values.slice(shaped.valueRange()),
        };
    }

    fn attrsViewMutOf(self: *ObjectHeap, range: AttrRange) AttrsViewMut {
        return .{ .names = self.attrs.sliceSecondMut(range), .values = self.attrs.sliceMut(range) };
    }

    pub fn getAttrValue(self: *ObjectHeap, id: ObjectId, name: InternId) !Value {
        return (try self.getAttrValueOpt(id, name)) orelse error.MissingAttribute;
    }

    /// Right-biased attr lookup returning null for a missing key. Walks a
    /// `merge_attrs` chain overlay-first without flattening and materializes
    /// only the requested key on a lazy `mapped_attrs` view.
    pub fn getAttrValueOpt(self: *ObjectHeap, id: ObjectId, name: InternId) anyerror!?Value {
        var cur = id;
        while (true) {
            const obj = self.get(cur);
            switch (obj.tag()) {
                .attrs => return binarySearchAttr(self.attrsViewOf(obj.attrs.attrRange()), name),
                .shaped_attrs => return binarySearchAttr(self.shapedAttrsViewOf(&obj.shaped_attrs), name),
                .merge_attrs => {
                    const m = &obj.merge_attrs;
                    const flat = m.loadFlattened(.acquire);
                    if (flat != no_flattened_attrs) {
                        return binarySearchAttr(self.flatAttrsView(self.get(flat)), name);
                    }
                    const ov_obj = self.get(m.overlay);
                    if (isFlatAttrs(ov_obj)) {
                        if (binarySearchAttr(self.flatAttrsView(ov_obj), name)) |v| return v;
                    } else if (try self.getAttrValueOpt(m.overlay, name)) |v| {
                        return v;
                    }
                    cur = m.base;
                },
                .mapped_attrs => {
                    const m = &obj.mapped_attrs;
                    const flat = m.loadFlattened(.acquire);
                    if (flat != no_flattened_attrs) {
                        return binarySearchAttr(self.flatAttrsView(self.get(flat)), name);
                    }
                    // Lock-free read-only fast path for persisted sparse slots:
                    // hits on reloaded incremental keys allocate nothing and dirty
                    // zero CoW image pages.
                    switch (m.loadSlotsState(.acquire)) {
                        .persisted => |range| if (binarySearchAttr(self.attrsViewOf(range), name)) |v| return v,
                        .live => |slots| if (slots.persisted.len != 0) {
                            if (binarySearchAttr(self.attrsViewOf(slots.persisted), name)) |v| return v;
                        },
                        .empty => {},
                    }
                    const base_val = (try self.getAttrValueOpt(m.base, name)) orelse return null;
                    return try self.getOrCreateMappedSlot(cur, name, base_val);
                },
                else => return error.InvalidObjectType,
            }
        }
    }

    /// The position entries an `AttrPositions` names — an immutable borrowed
    /// view owned above the runtime layer or a heap-store slice.
    pub fn attrPositionsEntries(self: *const ObjectHeap, p: AttrPositions) []const AttrPosEntry {
        return switch (p.kind) {
            .none => &.{},
            .heap => self.attr_positions.slice(p.heapRange()),
            .borrowed => p.storage.borrowed[0..p.len],
        };
    }

    pub fn attrHasPositions(self: *const ObjectHeap, id: ObjectId) bool {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .attrs => obj.attrs.pos_len != 0,
            .shaped_attrs => obj.shaped_attrs.pos_len != 0,
            .merge_attrs => self.attrHasPositions(obj.merge_attrs.overlay) or self.attrHasPositions(obj.merge_attrs.base),
            .mapped_attrs => false,
            else => false,
        };
    }

    pub fn getAttrPos(self: *const ObjectHeap, id: ObjectId, name: InternId) ?SourcePos {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .attrs => if (obj.attrs.pos_len == 0) null else findAttrPos(self.attrPositionsEntries(obj.attrs.attrPositions()), name),
            .shaped_attrs => if (obj.shaped_attrs.pos_len == 0) null else findAttrPos(self.attrPositionsEntries(obj.shaped_attrs.attrPositions()), name),
            .merge_attrs => if (self.attrContains(obj.merge_attrs.overlay, name))
                self.getAttrPos(obj.merge_attrs.overlay, name)
            else
                self.getAttrPos(obj.merge_attrs.base, name),
            .mapped_attrs => null,
            else => null,
        };
    }

    pub fn attrContains(self: *const ObjectHeap, id: ObjectId, name: InternId) bool {
        var cur = id;
        while (true) {
            const obj = self.get(cur);
            switch (obj.tag()) {
                .attrs => return binarySearchAttrIndex(self.attrs.sliceSecond(obj.attrs.attrRange()), name) != null,
                .shaped_attrs => return binarySearchAttrIndex(self.shapes.names.slice(obj.shaped_attrs.nameRange()), name) != null,
                .merge_attrs => {
                    const m = &obj.merge_attrs;
                    const flat = m.loadFlattened(.acquire);
                    if (flat != no_flattened_attrs)
                        return binarySearchAttrIndex(self.flatAttrsNames(self.get(flat)), name) != null;
                    const ov_obj = self.get(m.overlay);
                    if (isFlatAttrs(ov_obj)) {
                        if (binarySearchAttrIndex(self.flatAttrsNames(ov_obj), name) != null) return true;
                    } else if (self.attrContains(m.overlay, name)) {
                        return true;
                    }
                    cur = m.base;
                },
                .mapped_attrs => {
                    const flat = obj.mapped_attrs.loadFlattened(.acquire);
                    if (flat != no_flattened_attrs)
                        return binarySearchAttrIndex(self.flatAttrsNames(self.get(flat)), name) != null;
                    cur = obj.mapped_attrs.base;
                },
                else => return false,
            }
        }
    }

    pub fn isMappedAttrs(self: *const ObjectHeap, id: ObjectId) bool {
        return self.get(id).tag() == .mapped_attrs;
    }

    /// Lower bound on an attrset's domain size without flattening lazy wrappers.
    pub fn attrDomainMinLen(self: *const ObjectHeap, id: ObjectId) u32 {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .attrs => obj.attrs.range_len,
            .shaped_attrs => obj.shaped_attrs.range_len,
            .merge_attrs => blk: {
                const flat = obj.merge_attrs.loadFlattened(.acquire);
                if (flat != no_flattened_attrs) break :blk flatAttrsLen(self.get(flat));
                break :blk @max(self.attrDomainMinLen(obj.merge_attrs.base), self.attrDomainMinLen(obj.merge_attrs.overlay));
            },
            .mapped_attrs => blk: {
                const flat = obj.mapped_attrs.loadFlattened(.acquire);
                if (flat != no_flattened_attrs) break :blk flatAttrsLen(self.get(flat));
                break :blk self.attrDomainMinLen(obj.mapped_attrs.base);
            },
            else => 0,
        };
    }

    /// Unwrap `.mapped_attrs` layers to obtain an object with the identical key
    /// domain (`dom(mapAttrs f A) == dom(A)`), letting domain-only queries such
    /// as `builtins.attrNames` avoid allocating any mapped thunks.
    pub fn unwrapMappedDomain(self: *const ObjectHeap, id: ObjectId) ObjectId {
        var cur = id;
        while (true) {
            const obj = self.get(cur);
            if (obj.tag() != .mapped_attrs) return cur;
            const flat = obj.mapped_attrs.loadFlattened(.acquire);
            if (flat != no_flattened_attrs) return flat;
            cur = obj.mapped_attrs.base;
        }
    }

    pub fn addMappedAttrs(self: *ObjectHeap, base: ObjectId, func: Value, apply_chunk_id: ChunkId) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = (@as(u64, base) << 32) | apply_chunk_id;
            if (self.reuseNamed(mapped_attrs_code_tag, &.{func}, extra, .mapped_attrs, &name, &sig)) |old| return old;
        }
        const id = try self.add(Object.initMappedAttrs(base, func, apply_chunk_id));
        return self.noteNamed(id, name, sig);
    }

    fn ensureSparseSlots(self: *ObjectHeap, slots_raw: *usize) !*MappedAttrsSlots {
        while (true) {
            const raw = @atomicLoad(usize, slots_raw, .acquire);
            if (raw != 0 and (raw & MappedAttrsObject.persisted_slots_tag) == 0) {
                return @ptrFromInt(raw);
            }
            const fresh = try self.allocator.create(MappedAttrsSlots);
            fresh.* = .{
                .persisted = if (raw != 0) MappedAttrsObject.unpackSlotsRange(raw) else .{ .segment = 0, .offset = 0, .len = 0 },
            };
            if (@cmpxchgStrong(usize, slots_raw, raw, @intFromPtr(fresh), .acq_rel, .acquire)) |winner| {
                self.allocator.destroy(fresh);
                if (winner != 0 and (winner & MappedAttrsObject.persisted_slots_tag) == 0) {
                    return @ptrFromInt(winner);
                }
                continue;
            }
            self.mapped_slots_mu.lock();
            defer self.mapped_slots_mu.unlock();
            fresh.next = self.mapped_slots_head;
            if (self.mapped_slots_head) |head| head.prev = fresh;
            self.mapped_slots_head = fresh;
            return fresh;
        }
    }

    fn ensureMappedSlots(self: *ObjectHeap, id: ObjectId) !*MappedAttrsSlots {
        return self.ensureSparseSlots(&self.getMut(id).mapped_attrs.slots_raw);
    }

    pub fn freeMappedSlots(self: *ObjectHeap, slots: *MappedAttrsSlots) void {
        {
            self.mapped_slots_mu.lock();
            defer self.mapped_slots_mu.unlock();
            if (slots.prev) |p| p.next = slots.next else self.mapped_slots_head = slots.next;
            if (slots.next) |n| n.prev = slots.prev;
        }
        slots.entries.deinit(self.allocator);
        self.allocator.destroy(slots);
    }

    /// Allocate a `mapAttrs` element thunk for key `name`. In incremental mode,
    /// derives the thunk's nominal name from `inc.names[mapped_id]` (the
    /// producer's `mapAttrs` callsite identity) rather than the consumer's
    /// naming state, so projections remain order- and consumer-independent
    /// across revisions and key-projected cutoffs match.
    fn addMappedElementThunk(
        self: *ObjectHeap,
        mapped_id: ObjectId,
        apply_chunk_id: ChunkId,
        func: Value,
        name: InternId,
        base_val: Value,
    ) !ObjectId {
        _ = apply_chunk_id;
        if (self.incremental) |inc| {
            const local = self.currentLocal();
            const saved_naming = local.inc_naming;
            const cur_update = (saved_naming orelse &local.inc_naming_default).update;
            var scoped = incremental.Naming.scoped(inc.names[mapped_id], cur_update);
            local.inc_naming = &scoped;
            defer local.inc_naming = saved_naming;
            return self.addApply2ThunkKeyed(func, Value.string(name), base_val, name);
        }
        return self.addApply2ThunkKeyed(func, Value.string(name), base_val, name);
    }

    fn getOrCreateMappedSlot(self: *ObjectHeap, id: ObjectId, name: InternId, base_val: Value) !Value {
        const slots = try self.ensureMappedSlots(id);
        if (slots.persisted.len != 0) {
            if (binarySearchAttr(self.attrsViewOf(slots.persisted), name)) |v| return v;
        }
        {
            slots.mu.lock();
            defer slots.mu.unlock();
            const flat = self.get(id).mapped_attrs.loadFlattened(.acquire);
            if (flat != no_flattened_attrs) {
                return binarySearchAttr(self.flatAttrsView(self.get(flat)), name) orelse return error.MissingAttribute;
            }
            if (slots.entries.get(name)) |cached| return cached;
        }
        // Allocate the thunk outside `slots.mu`, then linearize under the lock.
        const m = self.get(id).mapped_attrs;
        const tid = try self.addMappedElementThunk(id, m.apply_chunk_id, m.func, name, base_val);
        const val = Value.thunk(tid);
        slots.mu.lock();
        defer slots.mu.unlock();
        const flat = self.get(id).mapped_attrs.loadFlattened(.acquire);
        if (flat != no_flattened_attrs) {
            return binarySearchAttr(self.flatAttrsView(self.get(flat)), name) orelse return error.MissingAttribute;
        }
        const gop = try slots.entries.getOrPut(self.allocator, name);
        if (gop.found_existing) return gop.value_ptr.*;
        gop.value_ptr.* = val;
        self.gcRecordEdge(id, val);
        return val;
    }

    pub fn flattenMappedAttrs(self: *ObjectHeap, id: ObjectId) anyerror!ObjectId {
        const cached = self.get(id).mapped_attrs.loadFlattened(.acquire);
        if (cached != no_flattened_attrs) return cached;

        const m = self.get(id).mapped_attrs;
        const slots = try self.ensureMappedSlots(id);
        const base_view = try self.materializeAttrs(m.base);
        const entries = try self.allocator.alloc(AttrEntry, base_view.len());
        defer self.allocator.free(entries);
        for (base_view.names, base_view.values, entries) |entry_name, entry_value, *dst| {
            const tid = try self.addMappedElementThunk(id, m.apply_chunk_id, m.func, entry_name, entry_value);
            dst.* = .{ .name = entry_name, .value = Value.thunk(tid) };
        }

        slots.mu.lock();
        defer slots.mu.unlock();
        const existing_flat = self.get(id).mapped_attrs.loadFlattened(.acquire);
        if (existing_flat != no_flattened_attrs) return existing_flat;
        // Preserve exact call-by-need sharing for any keys already projected
        // lazily (either persisted from a previous image or newly materialized).
        if (slots.persisted.len != 0) {
            const pv = self.attrsViewOf(slots.persisted);
            for (entries) |*dst| {
                if (binarySearchAttr(pv, dst.name)) |prev_val| dst.value = prev_val;
            }
        }
        if (slots.entries.count() != 0) {
            for (entries) |*dst| {
                if (slots.entries.get(dst.name)) |prev_val| dst.value = prev_val;
            }
        }
        const base_shape = self.flatAttrsShapeId(m.base);
        const flat: ObjectId = if (entries.len == 0)
            (self.empty_attrs_id orelse try self.add(Object.initAttrs(.{ .segment = 0, .offset = 0, .len = 0 }, .none)))
        else if (base_shape) |shape_id| blk: {
            const range = try self.reserveValuesLocal(@intCast(entries.len));
            const dst_vals = self.values.sliceMut(range);
            for (entries, dst_vals) |e, *v| v.* = e.value;
            const se = self.shapes.entry(shape_id);
            break :blk try self.add(Object.initShapedAttrs(range, shape_id, se.names_segment, se.names_offset, .none));
        } else blk: {
            const range = try self.reserveAttrsLocal(@intCast(entries.len));
            const dst_view = self.attrsViewMutOf(range);
            for (entries, dst_view.names, dst_view.values) |e, *n, *v| {
                n.* = e.name;
                v.* = e.value;
            }
            break :blk try self.add(Object.initAttrs(range, .none));
        };
        self.getMut(id).mapped_attrs.storeFlattened(flat, .release);
        self.gcRecordEdge(id, Value.attrs(flat));
        slots.entries.clearAndFree(self.allocator);
        return flat;
    }

    /// `left // right` as a (possibly layered) attrset. Large left
    /// operands are wrapped in a `merge_attrs` node instead of copied;
    /// small ones and over-deep chains fall back to the eager flat merge.
    pub fn mergeAttrsLayered(self: *ObjectHeap, left_id: ObjectId, right_id: ObjectId) !ObjectId {
        const l = self.get(left_id);
        if (isFlatAttrs(l) and flatAttrsLen(l) == 0) return right_id;
        const r = self.get(right_id);
        if (isFlatAttrs(r) and flatAttrsLen(r) == 0) return left_id;

        const l_depth: u16 = switch (l.tag()) {
            .attrs, .shaped_attrs => 0,
            .merge_attrs => l.merge_attrs.depth,
            .mapped_attrs => 1,
            else => 0,
        };
        const r_depth: u16 = switch (r.tag()) {
            .attrs, .shaped_attrs => 0,
            .merge_attrs => r.merge_attrs.depth,
            .mapped_attrs => 1,
            else => 0,
        };
        const worth_layering = !isFlatAttrs(l) or !isFlatAttrs(r) or
            flatAttrsLen(l) >= merge_layer_min_size or flatAttrsLen(r) >= merge_layer_min_size;
        const next_depth: u16 = if (worth_layering and @max(l_depth, r_depth) < merge_flatten_depth)
            @max(l_depth, r_depth) + 1
        else
            0;
        if (next_depth == 0) {
            if (l.tag() == .shaped_attrs and r.tag() == .shaped_attrs) {
                if (try self.shapes.getOrBuildMergePlan(self.allocator, l.shaped_attrs.shape_id, r.shaped_attrs.shape_id)) |plan_id| {
                    return self.addMergedShapedAttrs(left_id, right_id, plan_id);
                }
            }
            return self.addMergedAttrs(left_id, right_id);
        }
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = (@as(u64, left_id) << 32) | right_id;
            if (self.reuseNamed(merge_attrs_code_tag, &.{}, extra, .merge_attrs, &name, &sig)) |old| return old;
        }
        const id = try self.add(Object.initMergeAttrs(left_id, right_id, next_depth));
        return self.noteNamed(id, name, sig);
    }

    /// Materialize (memoized) a `merge_attrs` chain into a flat attrs
    /// object and return its id.
    fn flattenMerge(self: *ObjectHeap, id: ObjectId) anyerror!ObjectId {
        const cached = self.getMut(id).merge_attrs.loadFlattened(.acquire);
        if (cached != no_flattened_attrs) return cached;

        var leaves: std.ArrayListUnmanaged(ObjectId) = .empty;
        defer leaves.deinit(self.allocator);
        try self.collectMergeLeaves(id, &leaves);
        const flat = try self.kwayMergeLeaves(leaves.items);

        const prev = self.getMut(id).merge_attrs.cmpxchgFlattened(no_flattened_attrs, flat);
        if (prev == null) self.gcRecordEdge(id, Value.attrs(flat));
        return prev orelse flat;
    }

    fn collectMergeLeaves(self: *ObjectHeap, id: ObjectId, out: *std.ArrayListUnmanaged(ObjectId)) anyerror!void {
        const obj = self.get(id);
        switch (obj.tag()) {
            .attrs, .shaped_attrs => try out.append(self.allocator, id),
            .mapped_attrs => try out.append(self.allocator, try self.flattenMappedAttrs(id)),
            .merge_attrs => {
                const m = &obj.merge_attrs;
                const f = m.loadFlattened(.acquire);
                if (f != no_flattened_attrs) {
                    try out.append(self.allocator, f);
                    return;
                }
                try self.collectMergeLeaves(m.base, out);
                try self.collectMergeLeaves(m.overlay, out);
            },
            else => return error.InvalidObjectType,
        }
    }

    /// One-pass k-way merge of sorted plain-attrs `leaves`, right-biased:
    /// on a name shared by several leaves the highest-indexed (newest)
    /// wins. Positions are dropped (getAttrPos walks the merge chain, not
    /// the flattened object).
    fn kwayMergeLeaves(self: *ObjectHeap, leaves: []const ObjectId) !ObjectId {
        if (leaves.len == 1) return leaves[0];
        if (leaves.len > @bitSizeOf(usize)) {
            // Leaf sets wider than the cursor bitmask reduce in machine-word
            // chunks through the fast path below, then k-way the
            // intermediates (recursing until they fit). Chunks are
            // contiguous in precedence order and the outer merge is
            // right-biased across chunks, so the result is identical to
            // the flat one-pass merge. Cost is O(N·k/64 + N·chunks).
            var reduced: std.ArrayListUnmanaged(ObjectId) = .empty;
            defer reduced.deinit(self.allocator);
            var start: usize = 0;
            while (start < leaves.len) : (start += @bitSizeOf(usize)) {
                const end = @min(leaves.len, start + @bitSizeOf(usize));
                try reduced.append(self.allocator, try self.kwayMergeLeaves(leaves[start..end]));
            }
            return self.kwayMergeLeaves(reduced.items);
        }
        const n = leaves.len;
        const name_slices = try self.allocator.alloc([]const InternId, n);
        defer self.allocator.free(name_slices);
        const value_slices = try self.allocator.alloc([]const Value, n);
        defer self.allocator.free(value_slices);
        const cursors = try self.allocator.alloc(usize, n);
        defer self.allocator.free(cursors);

        var cap: u32 = 0;
        for (leaves, 0..) |leaf, i| {
            const view = self.flatAttrsView(self.get(leaf));
            name_slices[i] = view.names;
            value_slices[i] = view.values;
            cursors[i] = 0;
            cap += @intCast(view.names.len);
        }

        const reserved = try self.reserveAttrsLocal(cap);
        const dst = self.attrsViewMutOf(reserved);
        var out: usize = 0;
        while (true) {
            // One scan: the smallest name across all cursors, the set of
            // leaves sitting on it (bitmask — depth is bounded, so k is
            // small), and the smallest name any OTHER leaf is at (`next`).
            // Every remaining name < `next` lives only in min-name leaves
            // (a leaf's cursor is its minimum remaining name).
            var min_name: InternId = undefined;
            var mask: usize = 0;
            var next: InternId = std.math.maxInt(InternId);
            for (name_slices, cursors, 0..) |s, c, i| {
                if (c >= s.len) continue;
                const nm = s[c];
                if (mask == 0 or nm < min_name) {
                    if (mask != 0 and min_name < next) next = min_name;
                    min_name = nm;
                    mask = @as(usize, 1) << @intCast(i);
                } else if (nm == min_name) {
                    mask |= @as(usize, 1) << @intCast(i);
                } else if (nm < next) {
                    next = nm;
                }
            }
            if (mask == 0) break;
            // Highest-indexed (newest) leaf at `min_name` wins its entry.
            const winner: usize = @bitSizeOf(usize) - 1 - @clz(mask);
            if (mask & (mask - 1) == 0) {
                // `min_name` is unique to one leaf: every entry with a name
                // < `next` is too. Bulk-copy that whole run instead of
                // re-scanning all cursors per entry — overlay leaves are
                // typically tiny next to the accumulated base, so runs are
                // long and this skips almost all per-entry scans.
                const s = name_slices[winner];
                var end = cursors[winner] + 1;
                // Gallop: exponential probe, then binary search for the
                // first entry >= `next` — touches ONLY the name plane.
                var step: usize = 1;
                while (end + step <= s.len and s[end + step - 1] < next) {
                    end += step;
                    step *= 2;
                }
                var hi = @min(end + step - 1, s.len);
                while (end < hi) {
                    const mid = end + (hi - end) / 2;
                    if (s[mid] < next) end = mid + 1 else hi = mid;
                }
                const run_len = end - cursors[winner];
                @memcpy(dst.names[out..][0..run_len], s[cursors[winner]..end]);
                @memcpy(dst.values[out..][0..run_len], value_slices[winner][cursors[winner]..end]);
                out += run_len;
                cursors[winner] = end;
            } else {
                dst.names[out] = name_slices[winner][cursors[winner]];
                dst.values[out] = value_slices[winner][cursors[winner]];
                out += 1;
                var rest = mask;
                while (rest != 0) {
                    const i = @ctz(rest);
                    cursors[i] += 1;
                    rest &= rest - 1;
                }
            }
        }

        self.releaseAttrsTail(reserved, @intCast(out));
        if (out == 0) if (self.empty_attrs_id) |id| return id;
        const range: AttrRange = .{ .segment = reserved.segment, .offset = reserved.offset, .len = @intCast(out) };
        return self.add(Object.initAttrs(range, .none));
    }

    pub fn getClosure(self: *const ObjectHeap, id: ObjectId) !Closure {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .closure => .{
                .chunk_id = obj.closure.chunk_id,
                .upvalues = self.values.slice(obj.closure.upvalues),
            },
            else => error.InvalidObjectType,
        };
    }

    pub fn getBuiltinClosure(self: *const ObjectHeap, id: ObjectId) !BuiltinClosure {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .builtin_closure => .{
                .builtin_id = obj.builtin_closure.builtin_id,
                .args = self.values.slice(obj.builtin_closure.args),
            },
            else => error.InvalidObjectType,
        };
    }

    pub fn getPartialApp(self: *const ObjectHeap, id: ObjectId) !PartialApp {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .partial_app => .{
                .func = obj.partial_app.func,
                .args = self.values.slice(obj.partial_app.args),
            },
            else => error.InvalidObjectType,
        };
    }

    pub fn getContextString(self: *const ObjectHeap, id: ObjectId) !ContextString {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .context_string => .{
                .text = obj.context_string.text,
                .context = self.attrsViewOf(obj.context_string.context),
            },
            else => error.InvalidObjectType,
        };
    }

    pub fn getThunk(self: *ObjectHeap, id: ObjectId) !*Thunk {
        const obj = self.getMut(id);
        return switch (obj.tag()) {
            .thunk => &obj.thunk,
            else => error.InvalidObjectType,
        };
    }

    /// Skip the tag check when the caller has already observed `Value.isThunk()`
    /// and can therefore prove the object slot is a thunk. `Object.thunk` lives
    /// at offset 0 of the 32-byte `extern union`.
    pub fn getThunkAssumeValid(self: *ObjectHeap, id: ObjectId) *Thunk {
        return &self.getMut(id).thunk;
    }

    pub fn addList(self: *ObjectHeap, items: []const Value) !ObjectId {
        if (items.len == 0) if (self.empty_list_id) |id| return id;
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) if (self.reuseNamed(list_code_tag, items, 0, .list, &name, &sig)) |old| return old;
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(items.len));
        @memcpy(self.values.sliceMut(range), items);
        return self.noteNamed(self.commitObjectSlot(pending, Object.initList(range)), name, sig);
    }

    pub fn addConcatenatedLists(self: *ObjectHeap, left_id: ObjectId, right_id: ObjectId) !ObjectId {
        const left = try self.getList(left_id);
        if (left.len == 0) return right_id;
        const right = try self.getList(right_id);
        if (right.len == 0) return left_id;

        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = (@as(u64, left_id) << 32) | right_id;
            if (self.reuseNamed(concat_list_code_tag, &.{}, extra, .list, &name, &sig)) |old| return old;
        }

        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(left.len + right.len));
        const dst = self.values.sliceMut(range);
        @memcpy(dst[0..left.len], left);
        @memcpy(dst[left.len..], right);
        return self.noteNamed(self.commitObjectSlot(pending, Object.initList(range)), name, sig);
    }

    pub fn addConcatenatedListValues(self: *ObjectHeap, lists: []const Value) !ObjectId {
        if (lists.len == 0) return self.addList(&.{});

        var total: usize = 0;
        var non_empty: usize = 0;
        var sole_non_empty: ObjectId = undefined;
        for (lists) |list| {
            std.debug.assert(list.isList());
            const id = list.asObjectId();
            const items = try self.getList(id);
            total = try std.math.add(usize, total, items.len);
            if (items.len != 0) {
                non_empty += 1;
                sole_non_empty = id;
            }
        }
        if (non_empty == 0) return lists[lists.len - 1].asObjectId();
        if (non_empty == 1) return sole_non_empty;

        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            if (self.reuseNamed(concat_list_code_tag | 1, lists, 0, .list, &name, &sig)) |old| return old;
        }

        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(total));
        errdefer self.releaseValues(range);
        const dst = self.values.sliceMut(range);
        var out: usize = 0;
        for (lists) |list| {
            const items = try self.getList(list.asObjectId());
            @memcpy(dst[out..][0..items.len], items);
            out += items.len;
        }
        return self.noteNamed(self.commitObjectSlot(pending, Object.initList(range)), name, sig);
    }

    fn attrEntriesDigest(entries: []const AttrEntry) u64 {
        var h: u64 = incremental.mix(0x9e3779b97f4a7c15, entries.len);
        for (entries) |e| {
            h = incremental.mix(h, (@as(u64, e.name) << 32) ^ e.value.bits);
        }
        return h;
    }

    pub fn addAttrs(self: *ObjectHeap, entries: []const AttrEntry) !ObjectId {
        if (entries.len == 0) if (self.empty_attrs_id) |id| return id;
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            if (self.reuseNamed(attrs_code_tag | 2, &.{}, attrEntriesDigest(entries), .attrs, &name, &sig)) |old| return old;
        }
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.prepareAttrsRange(entries);
        return self.noteNamed(self.commitObjectSlot(pending, Object.initAttrs(range, .none)), name, sig);
    }

    pub fn addAttrsSorted(self: *ObjectHeap, entries: []const AttrEntry) !ObjectId {
        if (entries.len == 0) if (self.empty_attrs_id) |id| return id;
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            if (self.reuseNamed(attrs_code_tag | 3, &.{}, attrEntriesDigest(entries), .attrs, &name, &sig)) |old| return old;
        }
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.appendAttrEntries(entries);
        return self.noteNamed(self.commitObjectSlot(pending, Object.initAttrs(range, .none)), name, sig);
    }

    /// Allocate + sort + dedup an AttrRange without wrapping it in an
    /// object slot. Used by reserve+fill flows where the caller wants
    /// to compute the final attrs payload before publishing the
    /// containing slot's id.
    pub fn prepareAttrsRange(self: *ObjectHeap, entries: []const AttrEntry) !AttrRange {
        const range = try self.appendAttrEntries(entries);
        errdefer self.releaseAttrs(range);
        try self.sortAndDedupAttrs(range);
        return range;
    }

    pub fn addAttrsWithPositions(
        self: *ObjectHeap,
        entries: []const AttrEntry,
        positions: []const AttrPosEntry,
    ) !ObjectId {
        if (positions.len == 0) return self.addAttrs(entries);
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = incremental.mix(attrEntriesDigest(entries), positionsDigest(positions));
            if (self.reuseNamed(attrs_code_tag | 4, &.{}, extra, .attrs, &name, &sig)) |old| return old;
        }

        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.appendAttrEntries(entries);
        errdefer self.releaseAttrs(range);
        try self.sortAndDedupAttrs(range);

        const pos_range = try self.appendAttrPositions(positions);
        errdefer self.releaseAttrPositions(pos_range);
        if (!attrPositionsSorted(positions)) self.sortAttrPositions(pos_range);
        return self.noteNamed(self.commitObjectSlot(pending, Object.initAttrs(range, AttrPositions.fromRange(pos_range))), name, sig);
    }

    /// AoS-input convenience for builders that accumulate temporary
    /// `AttrEntry` lists; splits into the planes at publish.
    pub fn addContextStringEntries(self: *ObjectHeap, text: InternId, context: []const AttrEntry) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = incremental.mix(text, attrEntriesDigest(context));
            if (self.reuseNamed(context_string_code_tag, &.{}, extra, .context_string, &name, &sig)) |old| return old;
        }
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.appendAttrEntries(context);
        errdefer self.releaseAttrs(range);
        try self.sortAndDedupAttrs(range);
        return self.noteNamed(self.commitObjectSlot(pending, Object.initContextString(text, range)), name, sig);
    }

    /// Publish a copy of an existing sorted view as a fresh attrset.
    pub fn addAttrsView(self: *ObjectHeap, view: AttrsView) !ObjectId {
        return self.addAttrsFromValuesSorted(view.names, view.values, AttrPositions.borrowed(&.{}));
    }

    pub fn addContextString(self: *ObjectHeap, text: InternId, context: AttrsView) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = incremental.mix(text, std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(context.names)));
            if (self.reuseNamed(context_string_code_tag | 1, context.values, extra, .context_string, &name, &sig)) |old| return old;
        }
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveAttrsLocal(@intCast(context.len()));
        {
            const dst = self.attrsViewMutOf(range);
            @memcpy(dst.names, context.names);
            @memcpy(dst.values, context.values);
        }
        errdefer self.releaseAttrs(range);
        try self.sortAndDedupAttrs(range);
        return self.noteNamed(self.commitObjectSlot(pending, Object.initContextString(text, range)), name, sig);
    }

    /// Execute a cached `(shape_L, shape_R) -> MergePlan` for right-biased `//`.
    /// Allocates exact `plan.out_len` slots in `values` with zero `names`
    /// copying and zero key comparisons.
    pub fn addMergedShapedAttrs(self: *ObjectHeap, left_id: ObjectId, right_id: ObjectId, plan_id: u32) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = (@as(u64, left_id) << 32) | right_id;
            if (self.reuseNamed(merged_attrs_code_tag, &.{}, extra, .shaped_attrs, &name, &sig)) |old| return old;
        }
        const plan = self.shapes.mergePlan(plan_id);
        const steps = self.shapes.mergeSteps(plan);
        const left_obj = &self.get(left_id).shaped_attrs;
        const right_obj = &self.get(right_id).shaped_attrs;
        const left_vals = self.values.slice(left_obj.valueRange());
        const right_vals = self.values.slice(right_obj.valueRange());

        if (plan.out_len == 0 and left_obj.pos_len == 0 and right_obj.pos_len == 0) {
            if (self.empty_attrs_id) |id| return id;
        }

        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);

        const range = try self.reserveValuesLocal(plan.out_len);
        errdefer self.releaseValues(range);
        const dst = self.values.sliceMut(range);
        for (steps, dst) |step, *slot| {
            slot.* = switch (step.src) {
                .left => left_vals[step.left_idx],
                .right, .both => right_vals[step.right_idx],
            };
        }

        const positions: AttrPosRange = if (left_obj.pos_len == 0 and right_obj.pos_len == 0)
            empty_attr_positions
        else
            try self.mergeAttrPositions(left_id, right_id, self.shapedAttrsViewOf(right_obj));
        errdefer if (positions.len != 0) self.releaseAttrPositions(positions);

        return self.noteNamed(
            self.commitObjectSlot(pending, Object.initShapedAttrs(range, plan.out_shape, plan.out_names_segment, plan.out_names_offset, AttrPositions.fromRange(positions))),
            name,
            sig,
        );
    }

    pub inline fn lookupSiteL1(self: *ObjectHeap, chunk_id: ChunkId, ip: u32) ?*const shapes_mod.LocalSiteEntry {
        const table = self.currentLocal().shape_site_l1 orelse return null;
        const entry = &table[shapes_mod.siteL1Index(chunk_id, ip)];
        if (entry.key == shapes_mod.siteCacheKey(chunk_id, ip)) return entry;
        return null;
    }

    pub noinline fn storeSiteL1(
        self: *ObjectHeap,
        chunk_id: ChunkId,
        ip: u32,
        shape_id: ShapeId,
        names_segment: u8,
        names_offset: u32,
        kind: shapes_mod.SiteCacheResult.Kind,
        payload: u32,
    ) void {
        const local = self.currentLocal();
        const table = local.shape_site_l1 orelse blk: {
            const alloc = self.allocator.create([shapes_mod.site_l1_len]shapes_mod.LocalSiteEntry) catch return;
            for (alloc) |*s| s.* = .{};
            local.shape_site_l1 = alloc;
            break :blk alloc;
        };
        table[shapes_mod.siteL1Index(chunk_id, ip)] = .{
            .key = shapes_mod.siteCacheKey(chunk_id, ip),
            .shape_id = shape_id,
            .names_offset = names_offset,
            .payload = payload,
            .names_segment = names_segment,
            .kind = kind,
        };
    }

    pub inline fn lookupMergePlanL1(self: *ObjectHeap, left_shape: ShapeId, right_shape: ShapeId) ?u32 {
        const table = self.currentLocal().merge_plan_l1 orelse return null;
        const entry = &table[shapes_mod.planL1Index(left_shape, right_shape)];
        if (entry.key == shapes_mod.planCacheKey(left_shape, right_shape)) return entry.plan_id;
        return null;
    }

    pub noinline fn storeMergePlanL1(self: *ObjectHeap, left_shape: ShapeId, right_shape: ShapeId, plan_id: u32) void {
        const local = self.currentLocal();
        const table = local.merge_plan_l1 orelse blk: {
            const alloc = self.allocator.create([shapes_mod.plan_l1_len]shapes_mod.LocalPlanEntry) catch return;
            for (alloc) |*s| s.* = .{};
            local.merge_plan_l1 = alloc;
            break :blk alloc;
        };
        table[shapes_mod.planL1Index(left_shape, right_shape)] = .{
            .key = shapes_mod.planCacheKey(left_shape, right_shape),
            .plan_id = plan_id,
        };
    }

    /// Build a `.shaped_attrs` object using pre-resolved `(names_segment,
    /// names_offset)` from the per-worker L1 site cache (zero `ShapeTable.entries`
    /// chase on the hot path).
    pub fn addShapedAttrsDirect(
        self: *ObjectHeap,
        shape_id: ShapeId,
        names_segment: u8,
        names_offset: u32,
        values: []const Value,
        positions: AttrPositions,
    ) !ObjectId {
        if (values.len == 0) if (self.empty_attrs_id) |id| return id;
        if (self.incremental != null) return self.addShapedAttrs(shape_id, values, positions);
        std.debug.assert(positionsSortedByName(self.attrPositionsEntries(positions)));
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(values.len));
        @memcpy(self.values.sliceMut(range), values);
        return self.commitObjectSlot(pending, Object.initShapedAttrs(range, shape_id, names_segment, names_offset, positions));
    }

    pub fn addShapedAttrsInlinePermDirect(
        self: *ObjectHeap,
        shape_id: ShapeId,
        names_segment: u8,
        names_offset: u32,
        values: []const Value,
        packed_perm: u32,
        positions: AttrPositions,
    ) !ObjectId {
        std.debug.assert(values.len <= 8);
        if (values.len == 0) if (self.empty_attrs_id) |id| return id;
        if (self.incremental != null) return self.addShapedAttrsInlinePerm(shape_id, values, packed_perm, positions);
        std.debug.assert(positionsSortedByName(self.attrPositionsEntries(positions)));
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(values.len));
        const dst = self.values.sliceMut(range);
        var bits = packed_perm;
        for (dst) |*slot| {
            slot.* = values[bits & 7];
            bits >>= 3;
        }
        return self.commitObjectSlot(pending, Object.initShapedAttrs(range, shape_id, names_segment, names_offset, positions));
    }

    pub fn addShapedAttrsPermutedDirect(
        self: *ObjectHeap,
        shape_id: ShapeId,
        names_segment: u8,
        names_offset: u32,
        values: []const Value,
        perm: []const u16,
        positions: AttrPositions,
    ) !ObjectId {
        std.debug.assert(values.len == perm.len);
        if (values.len == 0) if (self.empty_attrs_id) |id| return id;
        if (self.incremental != null) return self.addShapedAttrsPermuted(shape_id, values, perm, positions);
        std.debug.assert(positionsSortedByName(self.attrPositionsEntries(positions)));
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(values.len));
        const dst = self.values.sliceMut(range);
        for (perm, dst) |src_idx, *slot| slot.* = values[src_idx];
        return self.commitObjectSlot(pending, Object.initShapedAttrs(range, shape_id, names_segment, names_offset, positions));
    }

    /// Build a `.shaped_attrs` object whose values are already in canonical
    /// `shape_id` order (used by `attrs_new_named_srt`, eager `mapAttrs`, and
    /// `functionArgs`).
    pub fn addShapedAttrs(
        self: *ObjectHeap,
        shape_id: ShapeId,
        values: []const Value,
        positions: AttrPositions,
    ) !ObjectId {
        if (values.len == 0) if (self.empty_attrs_id) |id| return id;
        if (self.incremental == null) return self.addShapedAttrsImpl(shape_id, values, positions);
        var name: u64 = 0;
        var sig: u64 = 0;
        const pos_digest: u64 = if (positions.kind == .borrowed) positionsDigest(positions.storage.borrowed[0..positions.len]) else positions.len;
        const extra = incremental.mix(self.shapes.hashOf(shape_id), pos_digest);
        if (self.reuseNamed(attrs_code_tag, values, extra, .shaped_attrs, &name, &sig)) |old| return old;
        return self.noteNamed(try self.addShapedAttrsImpl(shape_id, values, positions), name, sig);
    }

    fn addShapedAttrsImpl(
        self: *ObjectHeap,
        shape_id: ShapeId,
        values: []const Value,
        positions: AttrPositions,
    ) !ObjectId {
        const se = self.shapes.entry(shape_id);
        std.debug.assert(se.len == values.len);
        std.debug.assert(positionsSortedByName(self.attrPositionsEntries(positions)));
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(values.len));
        @memcpy(self.values.sliceMut(range), values);
        return self.commitObjectSlot(pending, Object.initShapedAttrs(range, shape_id, se.names_segment, se.names_offset, positions));
    }

    /// Build a `.shaped_attrs` object scattering `values` through a 3-bit-packed
    /// inline permutation (`values.len <= 8`, zero `site_perms` touch).
    pub fn addShapedAttrsInlinePerm(
        self: *ObjectHeap,
        shape_id: ShapeId,
        values: []const Value,
        packed_perm: u32,
        positions: AttrPositions,
    ) !ObjectId {
        std.debug.assert(values.len <= 8);
        if (values.len == 0) if (self.empty_attrs_id) |id| return id;
        if (self.incremental != null) {
            var tmp: [8]Value = undefined;
            var bits = packed_perm;
            for (0..values.len) |i| {
                tmp[i] = values[bits & 7];
                bits >>= 3;
            }
            return self.addShapedAttrs(shape_id, tmp[0..values.len], positions);
        }
        const se = self.shapes.entry(shape_id);
        std.debug.assert(se.len == values.len);
        std.debug.assert(positionsSortedByName(self.attrPositionsEntries(positions)));
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(values.len));
        const dst = self.values.sliceMut(range);
        var bits = packed_perm;
        for (dst) |*slot| {
            slot.* = values[bits & 7];
            bits >>= 3;
        }
        return self.commitObjectSlot(pending, Object.initShapedAttrs(range, shape_id, se.names_segment, se.names_offset, positions));
    }

    /// Build a `.shaped_attrs` object scattering `values` through `perm`
    /// (`dst[i] = values[perm[i]]`, for warm chunk-cache `attrs_new_named`
    /// sites whose intern order changed).
    pub fn addShapedAttrsPermuted(
        self: *ObjectHeap,
        shape_id: ShapeId,
        values: []const Value,
        perm: []const u16,
        positions: AttrPositions,
    ) !ObjectId {
        std.debug.assert(values.len == perm.len);
        if (values.len == 0) if (self.empty_attrs_id) |id| return id;
        if (self.incremental != null) {
            var stack_tmp: [64]Value = undefined;
            const tmp = if (values.len <= stack_tmp.len)
                stack_tmp[0..values.len]
            else
                try self.allocator.alloc(Value, values.len);
            defer if (values.len > stack_tmp.len) self.allocator.free(tmp);
            for (perm, tmp) |src_idx, *slot| slot.* = values[src_idx];
            return self.addShapedAttrs(shape_id, tmp, positions);
        }
        const se = self.shapes.entry(shape_id);
        std.debug.assert(se.len == values.len);
        std.debug.assert(positionsSortedByName(self.attrPositionsEntries(positions)));
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveValuesLocal(@intCast(values.len));
        const dst = self.values.sliceMut(range);
        for (perm, dst) |src_idx, *slot| slot.* = values[src_idx];
        return self.commitObjectSlot(pending, Object.initShapedAttrs(range, shape_id, se.names_segment, se.names_offset, positions));
    }

    pub fn addMergedAttrs(self: *ObjectHeap, left_id: ObjectId, right_id: ObjectId) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) {
            const extra = (@as(u64, left_id) << 32) | right_id;
            if (self.reuseNamed(merged_attrs_code_tag, &.{}, extra, .attrs, &name, &sig)) |old| return old;
        }
        const left = try self.materializeAttrs(left_id);
        const right = try self.materializeAttrs(right_id);
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);

        // Reserve worst-case capacity and write the merge directly into heap
        // storage. Inputs are both sorted and deduplicated, so
        // the in-order walk produces sorted+unique output by
        // construction.
        //
        // Reserve the no-overlap upper bound. Any suffix made unnecessary by
        // duplicate names is returned to the range free list below.
        const cap: u32 = @intCast(left.len() + right.len());
        const reserved = try self.reserveAttrsLocal(cap);
        errdefer self.releaseAttrs(reserved);
        const dst = self.attrsViewMutOf(reserved);

        var out: usize = 0;
        var left_i: usize = 0;
        var right_i: usize = 0;
        while (left_i < left.len() and right_i < right.len()) {
            const ln = left.names[left_i];
            const rn = right.names[right_i];
            if (ln < rn) {
                dst.names[out] = ln;
                dst.values[out] = left.values[left_i];
                out += 1;
                left_i += 1;
            } else if (ln > rn) {
                dst.names[out] = rn;
                dst.values[out] = right.values[right_i];
                out += 1;
                right_i += 1;
            } else {
                dst.names[out] = rn;
                dst.values[out] = right.values[right_i];
                out += 1;
                left_i += 1;
                right_i += 1;
            }
        }
        if (left_i < left.len()) {
            const n = left.len() - left_i;
            @memcpy(dst.names[out..][0..n], left.names[left_i..]);
            @memcpy(dst.values[out..][0..n], left.values[left_i..]);
            out += n;
        }
        if (right_i < right.len()) {
            const n = right.len() - right_i;
            @memcpy(dst.names[out..][0..n], right.names[right_i..]);
            @memcpy(dst.values[out..][0..n], right.values[right_i..]);
            out += n;
        }

        const positions = try self.mergeAttrPositions(left_id, right_id, right);
        errdefer self.releaseAttrPositions(positions);

        const range: AttrRange = .{
            .segment = reserved.segment,
            .offset = reserved.offset,
            .len = @intCast(out),
        };
        self.releaseAttrsTail(reserved, range.len);
        // Both operands empty (`{} // {}` strict): the tail release above
        // already returned the reserved storage; hand back the shared `{ }`.
        if (range.len == 0 and positions.len == 0) if (self.empty_attrs_id) |id| {
            self.abortObjectSlot(pending);
            return id;
        };
        return self.noteNamed(self.commitObjectSlot(pending, Object.initAttrs(range, AttrPositions.fromRange(positions))), name, sig);
    }

    pub fn addAttrsFromStackPairs(self: *ObjectHeap, pairs: []const Value) !ObjectId {
        if (self.incremental == null) return self.addAttrsFromStackPairsImpl(pairs, &.{}, false);
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.reuseNamed(attrs_code_tag | 5, pairs, 0, .attrs, &name, &sig)) |old| return old;
        return self.noteNamed(try self.addAttrsFromStackPairsImpl(pairs, &.{}, false), name, sig);
    }

    const AttrOrdering = enum { presorted_unique, unordered };

    /// Build an attrset from parallel compile-time names and stack values.
    /// The opcode selects the ordering contract explicitly; positions are an
    /// already-sorted immutable view.
    fn addAttrsFromValuesImpl(
        self: *ObjectHeap,
        names: []const InternId,
        values: []const Value,
        positions: AttrPositions,
        ordering: AttrOrdering,
    ) !ObjectId {
        std.debug.assert(names.len == values.len);
        if (names.len == 0) if (self.empty_attrs_id) |id| return id;
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveAttrsLocal(@intCast(names.len));
        const v = self.attrsViewMutOf(range);
        @memcpy(v.names, names);
        @memcpy(v.values, values);
        switch (ordering) {
            .presorted_unique => std.debug.assert(attrNamesSortedUnique(v.names)),
            .unordered => try self.sortAndDedupAttrs(range),
        }
        std.debug.assert(positionsSortedByName(self.attrPositionsEntries(positions)));
        return self.commitObjectSlot(pending, Object.initAttrs(range, positions));
    }

    /// `attrs_new_named_srt`: names are in ascending order with no duplicates.
    pub fn addAttrsFromValuesSorted(
        self: *ObjectHeap,
        names: []const InternId,
        values: []const Value,
        positions: AttrPositions,
    ) !ObjectId {
        return self.addAttrsFromValuesNominal(names, values, positions, .presorted_unique);
    }

    fn addAttrsFromValuesNominal(self: *ObjectHeap, names: []const InternId, values: []const Value, positions: AttrPositions, ordering: AttrOrdering) !ObjectId {
        if (self.incremental == null) return self.addAttrsFromValuesImpl(names, values, positions, ordering);
        var name: u64 = 0;
        var sig: u64 = 0;
        const pos_digest: u64 = if (positions.kind == .borrowed) positionsDigest(positions.storage.borrowed[0..positions.len]) else positions.len;
        const extra = incremental.mix(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(names)), pos_digest);
        if (self.reuseNamed(attrs_code_tag, values, extra, .attrs, &name, &sig)) |old| return old;
        return self.noteNamed(try self.addAttrsFromValuesImpl(names, values, positions, ordering), name, sig);
    }

    /// `attrs_new_named`: names carry no ordering guarantee.
    pub fn addAttrsFromValues(
        self: *ObjectHeap,
        names: []const InternId,
        values: []const Value,
        positions: AttrPositions,
    ) !ObjectId {
        return self.addAttrsFromValuesNominal(names, values, positions, .unordered);
    }

    /// `attrs_new_srt` fast path: the compiler guarantees the pairs
    /// are already in ascending interned-name order with no duplicates
    /// (static attrset literals are grouped — duplicates rejected — and
    /// emitted name-sorted at compile time), so the per-construction
    /// sort + duplicate scan is skipped. Debug builds re-verify.
    pub fn addAttrsFromStackPairsSorted(
        self: *ObjectHeap,
        pairs: []const Value,
        positions: []const AttrPosEntry,
    ) !ObjectId {
        if (self.incremental == null) return self.addAttrsFromStackPairsImpl(pairs, positions, true);
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.reuseNamed(attrs_code_tag | 1, pairs, positionsDigest(positions), .attrs, &name, &sig)) |old| return old;
        return self.noteNamed(try self.addAttrsFromStackPairsImpl(pairs, positions, true), name, sig);
    }

    fn addAttrsFromStackPairsImpl(
        self: *ObjectHeap,
        pairs: []const Value,
        positions: []const AttrPosEntry,
        comptime presorted: bool,
    ) !ObjectId {
        std.debug.assert(pairs.len % 2 == 0);

        var count: u32 = 0;
        var pair_i: usize = 0;
        while (pair_i < pairs.len) : (pair_i += 2) {
            switch (pairs[pair_i].kind()) {
                .null => {},
                .string => count += 1,
                else => return error.TypeError,
            }
        }
        // Every key was a dynamic `null` (or there were no pairs): `{ }`.
        if (count == 0) if (self.empty_attrs_id) |id| return id;

        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveAttrsLocal(count);
        errdefer self.releaseAttrs(range);
        const v = self.attrsViewMutOf(range);

        var i: usize = 0;
        var entry_i: usize = 0;
        while (i < pairs.len) : (i += 2) {
            if (pairs[i].isNull()) continue;
            v.names[entry_i] = pairs[i].asInternId();
            v.values[entry_i] = pairs[i + 1];
            entry_i += 1;
        }

        if (comptime presorted) {
            std.debug.assert(attrNamesSortedUnique(v.names));
        } else {
            try self.sortAndDedupAttrs(range);
        }

        if (positions.len == 0) return self.commitObjectSlot(pending, Object.initAttrs(range, .none));

        // Positions arrive pre-sorted by name: the only producer is the
        // compiler's `emitBuildAttrs`, which bakes them sorted. No
        // runtime sort needed (findAttrPos binary-searches by name).
        std.debug.assert(positionsSortedByName(positions));
        const pos_range = try self.appendAttrPositions(positions);
        errdefer self.releaseAttrPositions(pos_range);
        return self.commitObjectSlot(pending, Object.initAttrs(range, AttrPositions.fromRange(pos_range)));
    }

    fn attrNamesSortedUnique(names: []const InternId) bool {
        if (names.len < 2) return true;
        for (names[1..], 1..) |name, i| {
            if (name <= names[i - 1]) return false;
        }
        return true;
    }

    fn positionsSortedByName(positions: []const AttrPosEntry) bool {
        if (positions.len < 2) return true;
        for (positions[1..], positions[0 .. positions.len - 1]) |cur, prev| {
            if (cur.name < prev.name) return false;
        }
        return true;
    }

    pub fn addClosure(self: *ObjectHeap, chunk_id: ChunkId, upvalues: []const Value) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) if (self.reuseNamed(closure_code_tag | chunk_id, upvalues, 0, .closure, &name, &sig)) |old| return old;
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.appendValues(upvalues);
        return self.noteNamed(self.commitObjectSlot(pending, Object.initClosure(chunk_id, range)), name, sig);
    }

    pub fn beginClosure(self: *ObjectHeap, chunk_id: ChunkId, upvalue_count: usize) !PendingClosure {
        const object = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(object);
        const range = try self.reserveValuesLocal(@intCast(upvalue_count));
        return .{ .chunk_id = chunk_id, .object = object, .range = range };
    }

    pub inline fn pendingClosureUpvalues(self: *ObjectHeap, pending: PendingClosure) []Value {
        return self.values.sliceMut(pending.range);
    }

    pub inline fn commitClosure(self: *ObjectHeap, pending: PendingClosure) ObjectId {
        return self.commitObjectSlot(pending.object, Object.initClosure(pending.chunk_id, pending.range));
    }

    pub fn rollbackClosure(self: *ObjectHeap, pending: PendingClosure) void {
        self.releaseValues(pending.range);
        self.abortObjectSlot(pending.object);
    }

    pub inline fn addBuiltinClosure(self: *ObjectHeap, builtin_id: u16, args: []const Value) !ObjectId {
        if (self.incremental == null) return self.addBuiltinClosureFresh(builtin_id, args);
        return self.addBuiltinClosureNamed(builtin_id, args);
    }

    fn addBuiltinClosureNamed(self: *ObjectHeap, builtin_id: u16, args: []const Value) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) if (self.reuseNamed(builtin_closure_code_tag | builtin_id, args, 0, .builtin_closure, &name, &sig)) |old| return old;
        return self.noteNamed(try self.addBuiltinClosureFresh(builtin_id, args), name, sig);
    }

    fn addBuiltinClosureFresh(self: *ObjectHeap, builtin_id: u16, args: []const Value) !ObjectId {
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.appendValues(args);
        return self.commitObjectSlot(pending, Object.initBuiltinClosure(builtin_id, range));
    }

    pub fn addThunk(self: *ObjectHeap, thunk: Thunk) !ObjectId {
        return self.add(Object.initThunk(thunk));
    }

    /// Build a partial-application object from `func` (an arity>1 closure
    /// or another PAP's underlying closure) and the args supplied so far.
    pub inline fn addPartialApp(self: *ObjectHeap, func: Value, args: []const Value) !ObjectId {
        if (self.incremental == null) return self.addPartialAppFresh(func, args);
        return self.addPartialAppNamed(func, args);
    }

    fn addPartialAppNamed(self: *ObjectHeap, func: Value, args: []const Value) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        if (self.incremental != null) if (self.reuseNamed(partial_app_code_tag, args, func.bits, .partial_app, &name, &sig)) |old| return old;
        return self.noteNamed(try self.addPartialAppFresh(func, args), name, sig);
    }

    fn addPartialAppFresh(self: *ObjectHeap, func: Value, args: []const Value) !ObjectId {
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.appendValues(args);
        return self.commitObjectSlot(pending, Object.initPartialApp(func, range));
    }

    pub fn addBoxedInt(self: *ObjectHeap, v: i64) !ObjectId {
        return self.add(Object.initBoxedInt(v));
    }

    /// Copy `text` into the GC-able byte store and wrap it in a
    /// `heap_string` object. The caller keeps the returned Value rooted for
    /// as long as it borrows slices of the text (`getHeapString`).
    pub fn addHeapString(self: *ObjectHeap, text: []const u8) !ObjectId {
        return self.addHeapStringParts(&.{text}, @intCast(text.len));
    }

    /// `addHeapString` over pre-sliced parts (concat results), copied
    /// directly into the byte store — no temp assembly buffer.
    pub fn addHeapStringParts(self: *ObjectHeap, parts: []const []const u8, total: u32) !ObjectId {
        var sig: u64 = 0;
        if (self.incremental) |inc| {
            var h = std.hash.Wyhash.init(string_code_tag);
            for (parts) |s| h.update(s);
            sig = h.final() | 1;
            if (inc.lookupString(sig, self.incNaming().update)) |id| {
                const want: ObjectTag = if (total <= InlineStringObject.capacity) .heap_string_inline else .heap_string;
                if (self.objects.get(id).tag() == want) {
                    _ = inc.reused.fetchAdd(1, .monotonic);
                    return id;
                }
            }
        }
        const id = try self.addHeapStringPartsFresh(parts, total);
        if (self.incremental) |inc| {
            inc.sigs[id] = sig; // unnamed: content-addressed
            inc.noteRevString(self.allocator, sig, id, self.incNaming().update);
        }
        return id;
    }

    fn addHeapStringPartsFresh(self: *ObjectHeap, parts: []const []const u8, total: u32) !ObjectId {
        // Short text lives inline in the slot: one allocation, no range.
        if (total <= InlineStringObject.capacity) {
            var obj: InlineStringObject = .{ .len = @intCast(total), .text = @splat(0) };
            var off: usize = 0;
            for (parts) |s| {
                @memcpy(obj.text[off..][0..s.len], s);
                off += s.len;
            }
            return self.add(Object.initInlineString(obj));
        }
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.reserveStoreLocal(comptime rangeStoreIndex("bytes"), byteAllocSize(total));
        const dst = self.bytes.sliceMut(range);
        var off: usize = 0;
        for (parts) |s| {
            @memcpy(dst[off..][0..s.len], s);
            off += s.len;
        }
        return self.commitObjectSlot(pending, Object.initHeapString(range, total));
    }

    pub fn getHeapString(self: *const ObjectHeap, id: ObjectId) ![]const u8 {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .heap_string => self.bytes.slice(obj.heap_string.bytes)[0..obj.heap_string.text_len],
            .heap_string_inline => obj.heap_string_inline.slice(),
            else => error.InvalidObjectType,
        };
    }

    pub fn getBoxedInt(self: *const ObjectHeap, id: ObjectId) !i64 {
        const obj = self.get(id);
        return switch (obj.tag()) {
            .boxed_int => obj.boxed_int.value,
            else => error.InvalidObjectType,
        };
    }

    pub fn addBytecodeThunk(self: *ObjectHeap, chunk_id: ChunkId, upvalues: []const Value) !ObjectId {
        return self.addBytecodeThunkKeyed(chunk_id, upvalues, 0);
    }

    pub inline fn addApply1Thunk(self: *ObjectHeap, func: Value, arg: Value) !ObjectId {
        return self.addNamedThunk(Thunk.initApply1(func, arg), apply1_code_tag, &.{ func, arg }, 0);
    }

    pub inline fn addApply1ThunkKeyed(self: *ObjectHeap, func: Value, arg: Value, name_key: u64) !ObjectId {
        const code: u64 = if (name_key == 0) apply1_code_tag else incremental.mix(apply1_code_tag, name_key);
        return self.addNamedThunk(Thunk.initApply1(func, arg), code, &.{ func, arg }, 0);
    }

    pub inline fn addApply2ThunkKeyed(self: *ObjectHeap, func: Value, arg1: Value, arg2: Value, name_key: u64) !ObjectId {
        const code: u64 = if (name_key == 0) apply2_code_tag else incremental.mix(apply2_code_tag, name_key);
        return self.addNamedThunk(Thunk.initApply2(func, arg1, arg2), code, &.{ func, arg1, arg2 }, 0);
    }

    pub fn addBytecodeThunkKeyed(self: *ObjectHeap, chunk_id: ChunkId, upvalues: []const Value, name_key: u64) !ObjectId {
        if (self.incremental != null) return self.addBytecodeThunkNamed(chunk_id, upvalues, name_key);
        if (upvalues.len <= BytecodeThunk.inline_capacity)
            return self.add(Object.initThunk(Thunk.initBytecode(chunk_id, upvalues)));
        const pending = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(pending);
        const range = try self.appendValues(upvalues);
        return self.commitObjectSlot(pending, Object.initThunk(Thunk.initBytecodeSpilled(chunk_id, @intCast(upvalues.len), range.segment, range.offset)));
    }

    fn addBytecodeThunkNamed(self: *ObjectHeap, chunk_id: ChunkId, upvalues: []const Value, name_key: u64) !ObjectId {
        var name: u64 = 0;
        var sig: u64 = 0;
        var update: ?ObjectId = null;
        const code: u64 = if (name_key == 0) chunk_id else incremental.mix(chunk_id, name_key);
        switch (self.reuseNamedThunk(code, upvalues, chunk_id, &name, &sig)) {
            .old => |id| return id,
            .update => |id| update = id,
            .fresh => {},
        }
        if (upvalues.len <= BytecodeThunk.inline_capacity) {
            const t = Thunk.initBytecode(chunk_id, upvalues);
            if (update) |id| if (self.installUpdate(id, t, sig)) return id;
            return self.noteNamedThunk(try self.add(Object.initThunk(t)), name, sig);
        }
        const range = try self.appendValues(upvalues);
        const t = Thunk.initBytecodeSpilled(chunk_id, @intCast(upvalues.len), range.segment, range.offset);
        if (update) |id| if (self.installUpdate(id, t, sig)) return id;
        const pending = try self.beginObjectSlot();
        return self.noteNamedThunk(self.commitObjectSlot(pending, Object.initThunk(t)), name, sig);
    }

    pub fn addDeferredThunk(self: *ObjectHeap, deferred_id: u32, env: []const Value) !ObjectId {
        if (self.incremental == null) {
            if (env.len <= DeferredThunk.inline_capacity)
                return self.add(Object.initThunk(Thunk.initDeferred(deferred_id, env)));
            const pending = try self.beginObjectSlot();
            errdefer self.abortObjectSlot(pending);
            const range = try self.appendValues(env);
            return self.commitObjectSlot(pending, Object.initThunk(Thunk.initDeferredSpilled(deferred_id, @intCast(env.len), range.segment, range.offset)));
        }
        var name: u64 = 0;
        var sig: u64 = 0;
        var update: ?ObjectId = null;
        switch (self.reuseNamedThunk(deferred_code_tag | deferred_id, env, 0, &name, &sig)) {
            .old => |id| return id,
            .update => |id| update = id,
            .fresh => {},
        }
        if (env.len <= DeferredThunk.inline_capacity) {
            const t = Thunk.initDeferred(deferred_id, env);
            if (update) |id| if (self.installUpdate(id, t, sig)) return id;
            return self.noteNamedThunk(try self.add(Object.initThunk(t)), name, sig);
        }
        const range = try self.appendValues(env);
        const t = Thunk.initDeferredSpilled(deferred_id, @intCast(env.len), range.segment, range.offset);
        if (update) |id| if (self.installUpdate(id, t, sig)) return id;
        const pending = try self.beginObjectSlot();
        return self.noteNamedThunk(self.commitObjectSlot(pending, Object.initThunk(t)), name, sig);
    }

    pub fn addLazyShell(self: *ObjectHeap, value: Value) !ObjectId {
        return self.add(Object.initThunk(Thunk.initLazyShell(value)));
    }

    pub fn beginBytecodeThunk(self: *ObjectHeap, chunk_id: ChunkId, upvalue_count: usize) !PendingBytecodeThunk {
        const object = try self.beginObjectSlot();
        errdefer self.abortObjectSlot(object);
        const range = try self.reserveValuesLocal(@intCast(upvalue_count));
        return .{
            .chunk_id = chunk_id,
            .object = object,
            .range = range,
        };
    }

    pub fn pendingBytecodeThunkUpvalues(self: *ObjectHeap, pending: PendingBytecodeThunk) []Value {
        return self.values.sliceMut(pending.range);
    }

    pub fn commitBytecodeThunk(self: *ObjectHeap, pending: PendingBytecodeThunk) !ObjectId {
        const upvalues = self.values.slice(pending.range);
        if (self.incremental == null) {
            if (upvalues.len <= BytecodeThunk.inline_capacity)
                return self.commitObjectSlot(pending.object, Object.initThunk(Thunk.initBytecode(pending.chunk_id, upvalues)));
            return self.commitObjectSlot(pending.object, Object.initThunk(Thunk.initBytecodeSpilled(pending.chunk_id, @intCast(upvalues.len), pending.range.segment, pending.range.offset)));
        }
        var name: u64 = 0;
        var sig: u64 = 0;
        var update: ?ObjectId = null;
        switch (self.reuseNamedThunk(pending.chunk_id, upvalues, 0, &name, &sig)) {
            .old => |old| {
                self.rollbackBytecodeThunk(pending);
                return old;
            },
            .update => |id| update = id,
            .fresh => {},
        }
        const t = if (upvalues.len <= BytecodeThunk.inline_capacity)
            Thunk.initBytecode(pending.chunk_id, upvalues)
        else
            Thunk.initBytecodeSpilled(pending.chunk_id, @intCast(upvalues.len), pending.range.segment, pending.range.offset);
        if (update) |id| if (self.installUpdate(id, t, sig)) {
            self.abortObjectSlot(pending.object);
            return id;
        };
        return self.noteNamedThunk(self.commitObjectSlot(pending.object, Object.initThunk(t)), name, sig);
    }

    /// Return a thunk target's spilled captures once evaluation has unwound
    /// and the caller is about to overwrite the target with a result/error.
    /// The running worker owns this shard; collections only touch it while all
    /// mutators are stopped, so publication needs no synchronization here.
    pub fn gcReleaseThunkSpill(self: *ObjectHeap, thunk: *const Thunk) void {
        if (!self.collection.rootActive()) return;
        const range = thunk.targetSpillRange() orelse return;
        const local = self.currentLocal();
        local.gc_free_values.push(self.allocator, range.segment, range.offset, range.len);
    }

    pub fn rollbackBytecodeThunk(self: *ObjectHeap, pending: PendingBytecodeThunk) void {
        self.releaseValues(pending.range);
        self.abortObjectSlot(pending.object);
    }

    fn appendValues(self: *ObjectHeap, items: []const Value) !ValueRange {
        const range = try self.reserveValuesLocal(@intCast(items.len));
        @memcpy(self.values.sliceMut(range), items);
        return range;
    }

    fn appendAttrEntries(self: *ObjectHeap, entries: []const AttrEntry) !AttrRange {
        const range = try self.reserveAttrsLocal(@intCast(entries.len));
        const v = self.attrsViewMutOf(range);
        for (entries, v.names, v.values) |e, *n, *val| {
            n.* = e.name;
            val.* = e.value;
        }
        return range;
    }

    fn appendAttrPositions(self: *ObjectHeap, positions: []const AttrPosEntry) !AttrPosRange {
        const range = try self.reserveAttrPositionsLocal(@intCast(positions.len));
        @memcpy(self.attr_positions.sliceMut(range), positions);
        return range;
    }

    fn sortAttrs(self: *ObjectHeap, range: AttrRange) void {
        const v = self.attrsViewMutOf(range);
        const len = v.names.len;
        if (len <= 16) {
            insertionCoSort(v.names, v.values);
            return;
        }
        if (len < 128) {
            var stack_buf: [128]AttrEntry = undefined;
            const entries = stack_buf[0..len];
            for (entries, v.names, v.values) |*e, n, val| e.* = .{ .name = n, .value = val };
            std.mem.sort(AttrEntry, entries, {}, attrEntryLessThan);
            for (entries, v.names, v.values) |e, *n, *val| {
                n.* = e.name;
                val.* = e.value;
            }
            return;
        }
        // Large attrsets: branchless O(N) 8-bit LSD radix sort on `u32`
        // `InternId` keys over SoA planes (skips zero/constant high bytes,
        // avoiding O(N log N) comparison sort and 16B AoS copy overhead).
        var max_name: InternId = 0;
        for (v.names) |n| {
            if (n > max_name) max_name = n;
        }
        const vals_bytes = len * @sizeOf(Value);
        const total_bytes = vals_bytes + len * @sizeOf(InternId);
        const raw = self.allocator.alignedAlloc(u8, .@"8", total_bytes) catch {
            insertionCoSort(v.names, v.values);
            return;
        };
        defer self.allocator.free(raw);
        const tmp_values: []Value = @as([*]Value, @ptrCast(@alignCast(raw.ptr)))[0..len];
        const tmp_names: []InternId = @as([*]InternId, @ptrCast(@alignCast(raw.ptr + vals_bytes)))[0..len];

        var in_orig = true;
        inline for (.{ 0, 8, 16, 24 }) |shift| {
            if (shift > 0 and (max_name >> shift) == 0) break;
            const src_names = if (in_orig) v.names else tmp_names;
            const src_values = if (in_orig) v.values else tmp_values;
            const dst_names = if (in_orig) tmp_names else v.names;
            const dst_values = if (in_orig) tmp_values else v.values;

            var buckets: [256]u32 = @splat(0);
            for (src_names) |n| buckets[(n >> shift) & 0xFF] += 1;
            var all_same = false;
            for (buckets) |c| {
                if (c == len) {
                    all_same = true;
                    break;
                }
                if (c != 0) break;
            }
            if (!all_same) {
                var sum: u32 = 0;
                for (&buckets) |*c| {
                    const prev = c.*;
                    c.* = sum;
                    sum += prev;
                }
                for (src_names, src_values) |n, val| {
                    const bucket = (n >> shift) & 0xFF;
                    const idx = buckets[bucket];
                    buckets[bucket] = idx + 1;
                    dst_names[idx] = n;
                    dst_values[idx] = val;
                }
                in_orig = !in_orig;
            }
        }
        if (!in_orig) {
            @memcpy(v.names, tmp_names);
            @memcpy(v.values, tmp_values);
        }
    }

    fn insertionCoSort(names: []InternId, values: []Value) void {
        var i: usize = 1;
        while (i < names.len) : (i += 1) {
            var j = i;
            while (j > 0 and names[j] < names[j - 1]) : (j -= 1) {
                std.mem.swap(InternId, &names[j], &names[j - 1]);
                std.mem.swap(Value, &values[j], &values[j - 1]);
            }
        }
    }

    fn sortAttrPositions(self: *ObjectHeap, range: AttrPosRange) void {
        std.mem.sort(AttrPosEntry, self.attr_positions.sliceMut(range), {}, attrPosEntryLessThan);
    }

    /// Sort + duplicate-reject an unsorted attr range, with a linear
    /// pre-check that skips both when the input is already strictly
    /// ascending (sorted-unique implies duplicate-free). Runtime builders
    /// frequently produce sorted input — e.g. `listToAttrs` over a
    /// generated list interns names in id order — and the check reads
    /// exactly the memory the sort was about to touch.
    fn sortAndDedupAttrs(self: *ObjectHeap, range: AttrRange) !void {
        if (attrNamesSortedUnique(self.attrs.sliceSecond(range))) return;
        self.sortAttrs(range);
        try self.rejectDuplicateAttrs(range);
    }

    fn rejectDuplicateAttrs(self: *const ObjectHeap, range: AttrRange) !void {
        const names = self.attrs.sliceSecond(range);
        if (names.len < 2) return;

        for (names[1..], 1..) |name, i| {
            if (name == names[i - 1]) {
                return error.DuplicateAttribute;
            }
        }
    }

    fn findAttrPos(entries: []const AttrPosEntry, name: InternId) ?SourcePos {
        var lo: usize = 0;
        var hi: usize = entries.len;

        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const entry = entries[mid];
            if (entry.name == name) return entry.pos;
            if (entry.name < name) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }

        return null;
    }

    /// Merge the source positions of two attrsets being `//`-combined.
    /// Returns an `AttrPosRange` (empty — `len == 0` — when neither side
    /// carries positions, which is the common case for builtin-built
    /// attrsets).
    fn mergeAttrPositions(
        self: *ObjectHeap,
        left_id: ObjectId,
        right_id: ObjectId,
        right_attrs: AttrsView,
    ) !AttrPosRange {
        const left_positions = self.attrPositionsSlice(left_id);
        const right_positions = self.attrPositionsSlice(right_id);
        if (left_positions.len == 0 and right_positions.len == 0) return empty_attr_positions;

        const reserved = try self.reserveAttrPositionsLocal(@intCast(left_positions.len + right_positions.len));
        errdefer self.releaseAttrPositions(reserved);
        const dst = self.attr_positions.sliceMut(reserved);

        const rnames = right_attrs.names;
        const use_bsearch_l = left_positions.len * 8 < rnames.len;
        const use_bsearch_r = right_positions.len * 8 < rnames.len;
        var li: usize = 0;
        var ri: usize = 0;
        var rai_l: usize = 0;
        var rai_r: usize = 0;
        var out: usize = 0;

        while (li < left_positions.len and attrNameInSorted(rnames, &rai_l, left_positions[li].name, use_bsearch_l)) : (li += 1) {}
        while (ri < right_positions.len and !attrNameInSorted(rnames, &rai_r, right_positions[ri].name, use_bsearch_r)) : (ri += 1) {}

        while (li < left_positions.len and ri < right_positions.len) {
            std.debug.assert(left_positions[li].name != right_positions[ri].name);
            if (left_positions[li].name < right_positions[ri].name) {
                dst[out] = left_positions[li];
                out += 1;
                li += 1;
                while (li < left_positions.len and attrNameInSorted(rnames, &rai_l, left_positions[li].name, use_bsearch_l)) : (li += 1) {}
            } else {
                dst[out] = right_positions[ri];
                out += 1;
                ri += 1;
                while (ri < right_positions.len and !attrNameInSorted(rnames, &rai_r, right_positions[ri].name, use_bsearch_r)) : (ri += 1) {}
            }
        }
        while (li < left_positions.len) : (li += 1) {
            if (!attrNameInSorted(rnames, &rai_l, left_positions[li].name, use_bsearch_l)) {
                dst[out] = left_positions[li];
                out += 1;
            }
        }
        while (ri < right_positions.len) : (ri += 1) {
            if (attrNameInSorted(rnames, &rai_r, right_positions[ri].name, use_bsearch_r)) {
                dst[out] = right_positions[ri];
                out += 1;
            }
        }

        if (out == 0) {
            self.releaseAttrPositions(reserved);
            return empty_attr_positions;
        }
        self.releaseAttrPositionsTail(reserved, @intCast(out));
        return .{
            .segment = reserved.segment,
            .offset = reserved.offset,
            .len = @intCast(out),
        };
    }

    /// Positions counterpart of the strict literal merge (`attrs_merge_strict`,
    /// used when an attrset literal mixes static and dynamic entries): union of
    /// both sides' tables by name, left winning duplicates (the merged attr's
    /// first definition site). Static literal positions live in the immutable
    /// chunk table, so the overwhelmingly common `baked static + unpositioned
    /// dynamic` case can share that reference instead of copying the same table
    /// once per dynamic key. Heap ranges retain single-owner semantics and are
    /// materialized below.
    pub fn mergeAttrPositionsStrict(self: *ObjectHeap, left_id: ObjectId, right_id: ObjectId) !AttrPositions {
        const left_positions = flatAttrsPositions(self.get(left_id));
        const right_positions = flatAttrsPositions(self.get(right_id));
        if (right_positions.len == 0 and left_positions.isBorrowed()) return left_positions;
        if (left_positions.len == 0 and right_positions.isBorrowed()) return right_positions;

        const l = self.attrPositionsEntries(left_positions);
        const r = self.attrPositionsEntries(right_positions);
        if (l.len == 0 and r.len == 0) return .none;

        const reserved = try self.reserveAttrPositionsLocal(@intCast(l.len + r.len));
        errdefer self.releaseAttrPositions(reserved);
        const merged = self.attr_positions.sliceMut(reserved);
        var out: usize = 0;
        var li: usize = 0;
        var ri: usize = 0;
        while (li < l.len and ri < r.len) {
            if (l[li].name < r[ri].name) {
                merged[out] = l[li];
                out += 1;
                li += 1;
            } else if (l[li].name > r[ri].name) {
                merged[out] = r[ri];
                out += 1;
                ri += 1;
            } else {
                merged[out] = l[li];
                out += 1;
                li += 1;
                ri += 1;
            }
        }
        if (li < l.len) {
            @memcpy(merged[out..][0 .. l.len - li], l[li..]);
            out += l.len - li;
        }
        if (ri < r.len) {
            @memcpy(merged[out..][0 .. r.len - ri], r[ri..]);
            out += r.len - ri;
        }
        self.releaseAttrPositionsTail(reserved, @intCast(out));
        return .fromRange(.{
            .segment = reserved.segment,
            .offset = reserved.offset,
            .len = @intCast(out),
        });
    }

    /// `publishMergedAttrs` with a position table attached.
    pub fn publishMergedAttrsWithPositions(self: *ObjectHeap, pending: PendingAttrs, actual: u32, positions: AttrPositions) !ObjectId {
        const object = self.beginObjectSlot() catch |err| {
            if (positions.heapLen() != 0) self.releaseAttrPositions(positions.heapRange());
            return err;
        };
        self.releaseAttrsTail(pending.range, actual);
        if (actual == 0 and positions.len == 0) if (self.empty_attrs_id) |id| {
            self.abortObjectSlot(object);
            return id;
        };
        const trimmed: AttrRange = .{
            .segment = pending.range.segment,
            .offset = pending.range.offset,
            .len = actual,
        };
        return self.commitObjectSlot(object, Object.initAttrs(trimmed, positions));
    }

    fn attrPositionsSlice(self: *const ObjectHeap, id: ObjectId) []const AttrPosEntry {
        const pos = flatAttrsPositions(self.get(id));
        return if (pos.len == 0) &.{} else self.attrPositionsEntries(pos);
    }
};

fn binarySearchAttr(view: AttrsView, name: InternId) ?Value {
    const idx = binarySearchAttrIndex(view.names, name) orelse return null;
    return view.values[idx];
}

fn attrEntryLessThan(_: void, lhs: AttrEntry, rhs: AttrEntry) bool {
    return lhs.name < rhs.name;
}

/// Detector sentinel: `poisonYoung` stamps freed young attr entries with this
/// name. Any name scan that observes it is reading a dangling attr slice held
/// across a collection — the panic's stack trace names the buggy caller.
pub const gc_poison_name: InternId = std.math.maxInt(InternId) - 7;

inline fn gcAssertNotPoisonName(name: InternId) void {
    if (comptime !gc_debug) return;
    if (name == gc_poison_name) @panic("gc: read poisoned attr name — dangling attr slice held across a collection");
}

pub fn binarySearchAttrIndex(names: []const InternId, name: InternId) ?usize {
    // Branchless lower-bound binary search (Khuong & Morin, JEA 2017):
    // deterministic iteration count `ceil(log2(len))` with a single `cmp`+`cmov`
    // per step eliminates data-dependent branch mispredictions on sorted
    // `InternId` name planes (16 keys per cache line).
    switch (names.len) {
        0 => return null,
        1 => {
            const n0 = names[0];
            gcAssertNotPoisonName(n0);
            return if (n0 == name) 0 else null;
        },
        2 => {
            const n1 = names[1];
            gcAssertNotPoisonName(n1);
            const idx: usize = @intFromBool(n1 <= name);
            const candidate = names[idx];
            gcAssertNotPoisonName(candidate);
            return if (candidate == name) idx else null;
        },
        else => {},
    }

    var base: usize = 0;
    var len: usize = names.len;
    while (len > 1) {
        const half = len >> 1;
        const entry_name = names[base + half];
        gcAssertNotPoisonName(entry_name);
        // Bitmask update guarantees branchless codegen (LLVM may lower ternary
        // `if (entry_name <= name)` into a mispredicting conditional jump).
        const mask = @as(usize, 0) -% @as(usize, @intFromBool(entry_name <= name));
        base += half & mask;
        len -= half;
    }
    const found = names[base];
    gcAssertNotPoisonName(found);
    return if (found == name) base else null;
}

fn attrPosEntryLessThan(_: void, lhs: AttrPosEntry, rhs: AttrPosEntry) bool {
    return lhs.name < rhs.name;
}

fn attrPositionsSorted(positions: []const AttrPosEntry) bool {
    if (positions.len < 2) return true;
    for (positions[1..], positions[0 .. positions.len - 1]) |cur, prev| {
        if (cur.name < prev.name) return false;
    }
    return true;
}

inline fn attrNameInSorted(names: []const InternId, cursor: *usize, key: InternId, use_bsearch: bool) bool {
    if (use_bsearch) return binarySearchAttrIndex(names, key) != null;
    var i = cursor.*;
    while (i < names.len and names[i] < key) : (i += 1) {}
    cursor.* = i;
    return i < names.len and names[i] == key;
}

fn attrEntriesContainName(entries: []const AttrEntry, name: InternId) bool {
    var lo: usize = 0;
    var hi: usize = entries.len;

    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const entry = entries[mid];
        if (entry.name == name) return true;
        if (entry.name < name) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }

    return false;
}

test "binary attr search covers unrolled tiny sets and larger ranges" {
    var names_buf: [65]InternId = undefined;
    for (&names_buf, 0..) |*slot, i| slot.* = @intCast((i + 1) * 2);
    for (0..names_buf.len + 1) |len| {
        const slice = names_buf[0..len];
        for (slice, 0..) |entry_name, index| {
            try std.testing.expectEqual(index, binarySearchAttrIndex(slice, entry_name).?);
            try std.testing.expectEqual(@as(?usize, null), binarySearchAttrIndex(slice, entry_name - 1));
        }
        try std.testing.expectEqual(@as(?usize, null), binarySearchAttrIndex(slice, @intCast(len * 2 + 1)));
    }
}

test "sortAttrs covers insertion, stack sort, and multi-byte LSD radix sort" {
    var heap = try ObjectHeap.init(std.testing.allocator, 1);
    defer heap.deinit();

    var prng = std.Random.DefaultPrng.init(0x5047_A778);
    const rng = prng.random();
    const masks = [_]u32{ 0xFF, 0xFFFF, 0x00FF_FFFF, 0x7FFF_FFFF };
    const counts = [_]usize{ 12, 64, 150, 400 };
    for (counts, masks) |n, mask| {
        const entries = try std.testing.allocator.alloc(AttrEntry, n);
        defer std.testing.allocator.free(entries);
        const stride: u32 = @max(1, mask / @as(u32, @intCast(n + 1)));
        for (entries, 0..) |*e, i| {
            e.* = .{
                .name = @intCast(@as(u32, @intCast(i + 1)) * stride),
                .value = Value.int(@intCast(i)),
            };
        }
        rng.shuffle(AttrEntry, entries);
        const obj_id = try heap.addAttrs(entries);
        const view = try heap.materializeAttrs(obj_id);
        try std.testing.expectEqual(n, view.names.len);
        for (view.names[1..], view.names[0 .. n - 1]) |cur, prev| {
            try std.testing.expect(prev < cur);
        }
        for (entries) |e| {
            const found = (try heap.getAttrValueOpt(obj_id, e.name)).?;
            try std.testing.expectEqual(e.value.bits, found.bits);
        }
    }
}

test {
    _ = @import("heap/tests.zig");
}
