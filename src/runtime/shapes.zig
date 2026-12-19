//! Interned attribute-set shapes (hidden classes), cached `(shape_L, shape_R)`
//! merge plans, and lazy cached lexical key permutations.
//!
//! A `ShapeId` identifies a canonical strictly-ascending sequence of `InternId`
//! keys stored once in an append-only `StableSegments(InternId)`. All
//! `.shaped_attrs` heap objects sharing the same key domain reference the same
//! `ShapeId` and store only their 8-byte `Value` payload in `ObjectHeap.values`
//! (eliminating per-instance `names` allocation and copying).
//!
//! Concurrency & persistence invariants:
//! - `entries` and `names` are strictly append-only and immortal for the
//!   lifetime of an `ObjectHeap` (never freed or recycled by GC).
//! - Readers (`namesOf`, `entry`, `mergePlan`, `mergeSteps`, `lexOrderSlice`)
//!   are completely lock-free.
//! - Writers serialize per-shard via 64-way `SpinMutex` tables so concurrent
//!   interning / plan creation scales linearly across 16+ workers.
//! - `token` is immutable per `ShapeTable` instance (never bumped on GC or
//!   incremental updates), allowing per-thread shape caches to stay hot across
//!   collections with zero GC root scanning.
//! - `entries` and `names` contain zero process-local pointers and are
//!   persisted directly in incremental heap images (`eval/image.zig`);
//!   `merge_plans` and `lex_cache` are pure derived caches rebuilt lazily.

const std = @import("std");
const base = @import("base");
const sync = base.sync;
const StableSegments = base.segments.StableSegments;
const types = @import("types.zig");
const mem_tag = @import("mem_tag.zig");
const InternTable = @import("intern.zig").InternTable;

const InternId = types.InternId;
const ShapeId = types.ShapeId;

/// Maximum combined key count (`left.len + right.len`) for caching a
/// `(shape_L, shape_R) -> MergePlan`. Also comfortably below `u15` max (32767)
/// for step indices and keeps one-off giant merges from bloating `merge_steps`.
pub const max_merge_plan_len: u32 = 256;

/// Sentinel for an absent or uncached merge plan.
pub const no_merge_plan: u32 = std.math.maxInt(u32);

/// Sentinel for an uncached lexical permutation.
pub const no_lex_order: u32 = std.math.maxInt(u32);

/// Immutable shape descriptor stored in `ShapeTable.entries`.
/// Zero process-local pointers so it can be zero-copy mmap'd from heap images
/// without CoW dirtying.
pub const ShapeEntry = extern struct {
    names_segment: u8,
    _pad: [3]u8 = @splat(0),
    names_offset: u32,
    len: u32,
    _pad2: u32 = 0,
    /// Deterministic `Wyhash(0, sliceAsBytes(canonical_names))` computed once
    /// at intern time; reused by dedup and incremental attrset signatures.
    names_hash: u64,

    comptime {
        std.debug.assert(@sizeOf(ShapeEntry) == 24);
    }

    pub inline fn nameRange(self: *const ShapeEntry) NameStore.Range {
        return .{ .segment = self.names_segment, .offset = self.names_offset, .len = self.len };
    }
};

/// One output slot of a cached `(shape_L, shape_R)` merge plan.
pub const MergeStep = packed struct(u32) {
    src: Source,
    left_idx: u15,
    right_idx: u15,

    pub const Source = enum(u2) {
        left = 0,
        right = 1,
        both = 2,
    };

    comptime {
        std.debug.assert(@sizeOf(MergeStep) == 4);
    }
};

/// Precomputed merge schedule for `(shape_L, shape_R)` serving both `//`
/// (right-biased) and `attrs_merge_strict` (recursive on `.both` collisions).
/// Embeds `out_names_segment`/`out_names_offset` so merges never chase
/// `ShapeTable.entries` on every merged attrset allocation.
pub const MergePlan = extern struct {
    out_shape: ShapeId,
    out_len: u32,
    steps_offset: u32,
    out_names_offset: u32,
    steps_segment: u8,
    out_names_segment: u8,
    has_collisions: bool,
    _pad: u8 = 0,

    comptime {
        std.debug.assert(@sizeOf(MergePlan) == 20);
    }

    pub inline fn stepsRange(self: *const MergePlan) StepStore.Range {
        return .{ .segment = self.steps_segment, .offset = self.steps_offset, .len = self.out_len };
    }
};

pub const LexOrderRange = extern struct {
    segment: u8,
    _pad: [3]u8 = @splat(0),
    offset: u32,
    len: u32,

    pub inline fn range(self: LexOrderRange) LexStore.Range {
        return .{ .segment = self.segment, .offset = self.offset, .len = self.len };
    }
};

/// Cached permutation (`dst[i] = src[perm[i]]`) for an unsorted warm chunk-cache
/// `attrs_new_named*` site whose intern order changed across processes.
pub const SitePerm = extern struct {
    segment: u8,
    _pad: [3]u8 = @splat(0),
    offset: u32,
    len: u32,

    pub inline fn range(self: SitePerm) PermDataStore.Range {
        return .{ .segment = self.segment, .offset = self.offset, .len = self.len };
    }
};

pub const PermStore = StableSegments(SitePerm, .{
    .first_segment_size = 256,
    .vma_tag = .attrs,
}, mem_tag.vma);

pub const PermDataStore = StableSegments(u16, .{
    .first_segment_size = 1024,
    .vma_tag = .attrs,
}, mem_tag.vma);

// Segment 0 sizes are chosen so `canMapSegment(0)` is true on 4 KiB pages:
//   entries: 512 * 24 B = 12 KiB (3 pages)
//   names:  1024 *  4 B =  4 KiB (1 page)
pub const EntryStore = StableSegments(ShapeEntry, .{
    .first_segment_size = 512,
    .vma_tag = .attrs,
}, mem_tag.vma);

pub const NameStore = StableSegments(InternId, .{
    .first_segment_size = 1024,
    .vma_tag = .attrs,
}, mem_tag.vma);

pub const PlanStore = StableSegments(MergePlan, .{
    .first_segment_size = 256,
    .vma_tag = .attrs,
}, mem_tag.vma);

pub const StepStore = StableSegments(MergeStep, .{
    .first_segment_size = 1024,
    .vma_tag = .attrs,
}, mem_tag.vma);

pub const LexStore = StableSegments(u32, .{
    .first_segment_size = 1024,
    .vma_tag = .attrs,
}, mem_tag.vma);

comptime {
    std.debug.assert(NameStore.segment_count <= 255);
    std.debug.assert(StepStore.segment_count <= 255);
    std.debug.assert(LexStore.segment_count <= 255);
}

const shard_count: usize = 64;
const shard_mask: usize = shard_count - 1;

/// Per-worker direct-mapped L1 caches (allocated lazily on first use in
/// `HeapLocal`). Zero atomics on hit and inline `names_segment`/`names_offset`
/// so hot attrset-literal construction never touches the shared table or
/// `ShapeTable.entries`.
pub const site_l1_len: usize = 512; // 512 × 32B = 16 KiB per worker (fits in L1d/L2)
pub const plan_l1_len: usize = 256; // 256 × 16B = 4 KiB per worker (1 page)

/// Shared write-once L2 backing caches allocated lazily ONLY once a heap has
/// enough distinct shapes/plans to outgrow the per-worker L1 cache (so small
/// evaluations pay 0 bytes and 0 page faults).
pub const site_cache_len: usize = 32_768; // 32K × 16B = 512 KiB shared
pub const plan_cache_len: usize = 2048; // 2K × 16B = 32 KiB shared
const site_backing_min_shapes: u32 = 128;
const plan_backing_min_plans: u32 = 64;
const cache_max_probes: usize = 16;

pub const LocalSiteEntry = struct {
    key: u64 = 0,
    shape_id: ShapeId = 0,
    names_offset: u32 = 0,
    payload: u32 = 0,
    names_segment: u8 = 0,
    kind: SiteCacheResult.Kind = .identity,
    _pad: [10]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(LocalSiteEntry) == 32);
    }
};

pub const LocalPlanEntry = struct {
    key: u64 = 0,
    plan_id: u32 = 0,
    _pad: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(LocalPlanEntry) == 16);
    }
};

const WriteOnceSlot = struct {
    key: std.atomic.Value(u64) = .init(0),
    val: std.atomic.Value(u64) = .init(0),
};

pub const SiteCacheResult = struct {
    shape_id: ShapeId,
    kind: Kind,
    /// When `kind == .inline_perm`, bits `0..23` hold `8 × 3-bit` scatter indices;
    /// when `kind == .external_perm`, holds the `site_perms` index.
    payload: u32,

    pub const Kind = enum(u2) {
        identity = 0,
        inline_perm = 1,
        external_perm = 2,
    };
};

pub inline fn packInlinePerm(perm: []const u16) u32 {
    std.debug.assert(perm.len <= 8);
    var bits: u32 = 0;
    for (perm, 0..) |idx, i| {
        std.debug.assert(idx < 8);
        bits |= @as(u32, @intCast(idx)) << @intCast(i * 3);
    }
    return bits;
}

pub inline fn siteCacheKey(chunk_id: types.ChunkId, ip: u32) u64 {
    return ((@as(u64, chunk_id) << 32) | @as(u64, ip)) | (@as(u64, 1) << 63);
}

inline fn siteCacheHash(chunk_id: types.ChunkId, ip: u32) u64 {
    return (@as(u64, chunk_id) *% 0x9E3779B97F4A7C15) ^ (@as(u64, ip) *% 0xBF58476D1CE4E5B9);
}

pub inline fn siteL1Index(chunk_id: types.ChunkId, ip: u32) usize {
    return @intCast((siteCacheHash(chunk_id, ip) >> 32) & (site_l1_len - 1));
}

inline fn siteCacheIndex(chunk_id: types.ChunkId, ip: u32) usize {
    return @intCast((siteCacheHash(chunk_id, ip) >> 32) & (site_cache_len - 1));
}

pub inline fn planCacheKey(left_shape: ShapeId, right_shape: ShapeId) u64 {
    return ((@as(u64, left_shape) << 32) | @as(u64, right_shape)) | (@as(u64, 1) << 63);
}

pub inline fn planL1Index(left_shape: ShapeId, right_shape: ShapeId) usize {
    const shift: u5 = comptime @intCast(32 - @as(u6, std.math.log2_int(u32, plan_l1_len)));
    const mixed: u32 = (left_shape ^ (right_shape *% 0x9E3779B9)) *% 0x85EBCA6B;
    return @intCast((mixed >> shift) & (plan_l1_len - 1));
}

inline fn planCacheIndex(left_shape: ShapeId, right_shape: ShapeId) usize {
    const shift: u5 = comptime @intCast(32 - @as(u6, std.math.log2_int(u32, plan_cache_len)));
    const mixed: u32 = (left_shape ^ (right_shape *% 0x9E3779B9)) *% 0x85EBCA6B;
    return @intCast((mixed >> shift) & (plan_cache_len - 1));
}

var next_shape_token: std.atomic.Value(u64) = .init(1);

const DedupShard = struct {
    mu: sync.SpinMutex = .{},
    map: std.HashMapUnmanaged(ShapeId, void, DedupContext, std.hash_map.default_max_load_percentage) = .empty,
};

const DedupContext = struct {
    table: *const ShapeTable,

    pub fn hash(ctx: DedupContext, id: ShapeId) u64 {
        return ctx.table.entries.get(id).names_hash;
    }

    pub fn eql(ctx: DedupContext, a: ShapeId, b: ShapeId) bool {
        if (a == b) return true;
        return std.mem.eql(InternId, ctx.table.namesOf(a), ctx.table.namesOf(b));
    }
};

const AdaptedDedupContext = struct {
    table: *const ShapeTable,
    key_hash: u64,

    pub fn hash(ctx: AdaptedDedupContext, _: []const InternId) u64 {
        return ctx.key_hash;
    }

    pub fn eql(ctx: AdaptedDedupContext, key: []const InternId, existing: ShapeId) bool {
        const e = ctx.table.entries.get(existing);
        if (e.names_hash != ctx.key_hash or e.len != key.len) return false;
        return std.mem.eql(InternId, key, ctx.table.names.slice(e.nameRange()));
    }
};

const MergeKey = u64;

inline fn makeMergeKey(left: ShapeId, right: ShapeId) MergeKey {
    return (@as(u64, left) << 32) | right;
}

const PlanShard = struct {
    mu: sync.SpinMutex = .{},
    map: std.AutoHashMapUnmanaged(MergeKey, u32) = .empty,
};

const LexShard = struct {
    mu: sync.SpinMutex = .{},
    map: std.AutoHashMapUnmanaged(ShapeId, LexOrderRange) = .empty,
};

pub const ShapeTable = struct {
    /// Immutable process-unique token for thread-local shape caches.
    token: u64,
    /// Persistent append-only stores (saved in incremental heap images).
    entries: EntryStore = .empty,
    names: NameStore = .empty,
    /// Lazy dedup synchronization watermark for image-loaded shapes so
    /// pure-hit incremental reloads pay zero startup cost.
    loaded_count: u32 = 0,
    dedup_synced: std.atomic.Value(u32) = .init(0),
    dedup_sync_mu: sync.SpinMutex = .{},
    /// Sharded dedup index for canonical sorted `[]const InternId`.
    dedup_shards: [shard_count]DedupShard = @splat(.{}),
    /// Ephemeral cached `(shape_L, shape_R) -> MergePlan` tables.
    merge_plans: PlanStore = .empty,
    merge_steps: StepStore = .empty,
    plan_shards: [shard_count]PlanShard = @splat(.{}),
    /// Ephemeral cached `ShapeId -> lex-sorted slot indices` for `toJSON`,
    /// `attrNames`, `attrValues`, and `toXML`.
    lex_indices: LexStore = .empty,
    lex_shards: [shard_count]LexShard = @splat(.{}),
    /// Ephemeral cached scatter permutations for unsorted warm chunk-cache
    /// `attrs_new_named*` sites (indexed lock-free by `perm_id - 1`).
    site_perms: PermStore = .empty,
    site_perm_data: PermDataStore = .empty,
    /// Shared write-once lock-free caches for `(chunk_id, ip) -> (shape, perm)`
    /// and `(left_shape, right_shape) -> plan_id`. Allocated lazily so tiny
    /// test heaps pay zero memory; published slots stay MESI Shared across cores.
    site_cache: std.atomic.Value(?[*]WriteOnceSlot) = .init(null),
    plan_cache: std.atomic.Value(?[*]WriteOnceSlot) = .init(null),
    cache_alloc_mu: sync.SpinMutex = .{},

    pub fn init() ShapeTable {
        return .{
            .token = next_shape_token.fetchAdd(1, .monotonic),
        };
    }

    pub fn deinit(self: *ShapeTable, allocator: std.mem.Allocator) void {
        if (self.site_cache.load(.monotonic)) |ptr| allocator.free(@as([]WriteOnceSlot, ptr[0..site_cache_len]));
        if (self.plan_cache.load(.monotonic)) |ptr| allocator.free(@as([]WriteOnceSlot, ptr[0..plan_cache_len]));
        for (&self.dedup_shards) |*s| s.map.deinit(allocator);
        for (&self.plan_shards) |*s| s.map.deinit(allocator);
        for (&self.lex_shards) |*s| s.map.deinit(allocator);
        self.site_perm_data.deinit(allocator);
        self.site_perms.deinit(allocator);
        self.lex_indices.deinit(allocator);
        self.merge_steps.deinit(allocator);
        self.merge_plans.deinit(allocator);
        self.names.deinit(allocator);
        self.entries.deinit(allocator);
    }

    /// Notify the table after loading (or delta-applying) `entries` and `names`
    /// from an incremental heap image. Dedup insertion is deferred until the
    /// first `intern()` call.
    pub fn noteImageLoaded(self: *ShapeTable) void {
        self.loaded_count = self.entries.count();
        self.dedup_synced.store(0, .release);
    }

    pub inline fn count(self: *const ShapeTable) u32 {
        return self.entries.count();
    }

    pub inline fn nameCount(self: *const ShapeTable) u32 {
        return self.names.count();
    }

    pub inline fn entry(self: *const ShapeTable, id: ShapeId) *const ShapeEntry {
        return self.entries.get(id);
    }

    pub inline fn namesOf(self: *const ShapeTable, id: ShapeId) []const InternId {
        return self.names.slice(self.entries.get(id).nameRange());
    }

    pub inline fn hashOf(self: *const ShapeTable, id: ShapeId) u64 {
        return self.entries.get(id).names_hash;
    }

    pub inline fn mergePlan(self: *const ShapeTable, plan_id: u32) *const MergePlan {
        return self.merge_plans.get(plan_id);
    }

    pub inline fn mergeSteps(self: *const ShapeTable, plan: *const MergePlan) []const MergeStep {
        return self.merge_steps.slice(plan.stepsRange());
    }

    pub fn addSitePerm(self: *ShapeTable, allocator: std.mem.Allocator, perm: []const u16) !u32 {
        const range = try self.site_perm_data.reserve(allocator, @intCast(perm.len));
        @memcpy(self.site_perm_data.sliceMut(range), perm);
        return try self.site_perms.append(allocator, .{
            .segment = @intCast(range.segment),
            .offset = range.offset,
            .len = range.len,
        });
    }

    pub inline fn sitePermSlice(self: *const ShapeTable, perm_idx: u32) []const u16 {
        return self.site_perm_data.slice(self.site_perms.get(perm_idx).range());
    }

    /// Lock-free lookup of a cached static literal site `(chunk_id, ip)`.
    pub inline fn lookupSite(self: *const ShapeTable, chunk_id: types.ChunkId, ip: u32) ?SiteCacheResult {
        const ptr = self.site_cache.load(.acquire) orelse return null;
        const key = siteCacheKey(chunk_id, ip);
        const start = siteCacheIndex(chunk_id, ip);
        var p: usize = 0;
        while (p < cache_max_probes) : (p += 1) {
            const slot = &ptr[(start + p) & (site_cache_len - 1)];
            const k = slot.key.load(.acquire);
            if (k == key) {
                const v = slot.val.load(.monotonic);
                return .{
                    .shape_id = @intCast(v & 0xFF_FFFF),
                    .kind = @fromBackingInt(@intCast(@as(u2, @truncate(v >> 24)))),
                    .payload = @truncate(v >> 26),
                };
            }
            if (k == 0) return null;
        }
        return null;
    }

    /// Publish `(chunk_id, ip) -> (shape_id, kind, payload)` into the shared
    /// write-once site cache (no-op if `shape_id >= 2^24` or probe neighborhood is full).
    pub noinline fn insertSite(
        self: *ShapeTable,
        allocator: std.mem.Allocator,
        chunk_id: types.ChunkId,
        ip: u32,
        shape_id: ShapeId,
        kind: SiteCacheResult.Kind,
        payload: u32,
    ) !void {
        if (shape_id >= 0x100_0000) return;
        const ptr = self.site_cache.load(.acquire) orelse blk: {
            if (self.entries.count() < site_backing_min_shapes) return;
            break :blk try self.ensureCache(allocator, &self.site_cache, site_cache_len);
        };
        const key = siteCacheKey(chunk_id, ip);
        const val = (@as(u64, payload) << 26) | (@as(u64, @backingInt(kind)) << 24) | @as(u64, shape_id);
        const start = siteCacheIndex(chunk_id, ip);
        var p: usize = 0;
        while (p < cache_max_probes) : (p += 1) {
            const slot = &ptr[(start + p) & (site_cache_len - 1)];
            const k = slot.key.load(.acquire);
            if (k == key) return;
            if (k == 0) {
                if (slot.key.cmpxchgStrong(0, 1, .acq_rel, .monotonic) == null) {
                    slot.val.store(val, .monotonic);
                    slot.key.store(key, .release);
                    return;
                }
            }
        }
    }

    /// Fast lock-free lookup + lazy populate of `(left_shape, right_shape) -> plan_id`.
    pub inline fn lookupMergePlanFast(self: *const ShapeTable, left_shape: ShapeId, right_shape: ShapeId) ?u32 {
        const ptr = self.plan_cache.load(.acquire) orelse return null;
        const key = planCacheKey(left_shape, right_shape);
        const start = planCacheIndex(left_shape, right_shape);
        var p: usize = 0;
        while (p < cache_max_probes) : (p += 1) {
            const slot = &ptr[(start + p) & (plan_cache_len - 1)];
            const k = slot.key.load(.acquire);
            if (k == key) return @truncate(slot.val.load(.monotonic));
            if (k == 0) return null;
        }
        return null;
    }

    noinline fn insertMergePlanFast(
        self: *ShapeTable,
        allocator: std.mem.Allocator,
        left_shape: ShapeId,
        right_shape: ShapeId,
        plan_id: u32,
    ) void {
        const ptr = self.plan_cache.load(.acquire) orelse blk: {
            if (self.merge_plans.count() < plan_backing_min_plans) return;
            break :blk self.ensureCache(allocator, &self.plan_cache, plan_cache_len) catch return;
        };
        const key = planCacheKey(left_shape, right_shape);
        const start = planCacheIndex(left_shape, right_shape);
        var p: usize = 0;
        while (p < cache_max_probes) : (p += 1) {
            const slot = &ptr[(start + p) & (plan_cache_len - 1)];
            const k = slot.key.load(.acquire);
            if (k == key) return;
            if (k == 0) {
                if (slot.key.cmpxchgStrong(0, 1, .acq_rel, .monotonic) == null) {
                    slot.val.store(plan_id, .monotonic);
                    slot.key.store(key, .release);
                    return;
                }
            }
        }
    }

    noinline fn ensureCache(
        self: *ShapeTable,
        allocator: std.mem.Allocator,
        field: *std.atomic.Value(?[*]WriteOnceSlot),
        len: usize,
    ) !([*]WriteOnceSlot) {
        self.cache_alloc_mu.lock();
        defer self.cache_alloc_mu.unlock();
        if (field.load(.monotonic)) |existing| return existing;
        const slice = try allocator.alloc(WriteOnceSlot, len);
        for (slice) |*s| s.* = .{};
        field.store(slice.ptr, .release);
        return slice.ptr;
    }

    pub inline fn hashNames(names: []const InternId) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(names));
    }

    /// Intern a strictly ascending, duplicate-free `names` slice and return its
    /// canonical `ShapeId`.
    pub fn intern(self: *ShapeTable, allocator: std.mem.Allocator, sorted_names: []const InternId) !ShapeId {
        std.debug.assert(isStrictlyAscending(sorted_names));
        if (self.dedup_synced.load(.acquire) < self.loaded_count) {
            @branchHint(.cold);
            try self.syncLoadedDedup(allocator);
        }

        const key_hash = hashNames(sorted_names);
        const shard = &self.dedup_shards[@intCast(key_hash & shard_mask)];
        const adapted = AdaptedDedupContext{ .table = self, .key_hash = key_hash };
        const ctx = DedupContext{ .table = self };

        shard.mu.lock();
        defer shard.mu.unlock();

        if (shard.map.getKeyAdapted(sorted_names, adapted)) |existing| {
            return existing;
        }

        const range = try self.names.reserve(allocator, @intCast(sorted_names.len));
        @memcpy(self.names.sliceMut(range), sorted_names);
        const id = try self.entries.append(allocator, .{
            .names_segment = @intCast(range.segment),
            .names_offset = range.offset,
            .len = range.len,
            .names_hash = key_hash,
        });
        try shard.map.putContext(allocator, id, {}, ctx);
        return id;
    }

    noinline fn syncLoadedDedup(self: *ShapeTable, allocator: std.mem.Allocator) !void {
        self.dedup_sync_mu.lock();
        defer self.dedup_sync_mu.unlock();

        var synced = self.dedup_synced.load(.monotonic);
        const target = self.loaded_count;
        if (synced >= target) return;

        const ctx = DedupContext{ .table = self };
        while (synced < target) : (synced += 1) {
            const h = self.entries.get(synced).names_hash;
            const shard = &self.dedup_shards[@intCast(h & shard_mask)];
            shard.mu.lock();
            defer shard.mu.unlock();
            try shard.map.putContext(allocator, synced, {}, ctx);
        }
        self.dedup_synced.store(target, .release);
    }

    /// Look up or build the cached merge plan for `(left_shape, right_shape)`.
    /// Returns `null` if `left.len + right.len > max_merge_plan_len`.
    pub fn getOrBuildMergePlan(
        self: *ShapeTable,
        allocator: std.mem.Allocator,
        left_shape: ShapeId,
        right_shape: ShapeId,
    ) !?u32 {
        if (self.lookupMergePlanFast(left_shape, right_shape)) |plan_id| return plan_id;
        const ln = self.namesOf(left_shape);
        const rn = self.namesOf(right_shape);
        if (ln.len + rn.len > max_merge_plan_len) return null;

        const key = makeMergeKey(left_shape, right_shape);
        const shard_idx: usize = @intCast((std.hash.Wyhash.hash(0, std.mem.asBytes(&key))) & shard_mask);
        const shard = &self.plan_shards[shard_idx];

        {
            shard.mu.lock();
            defer shard.mu.unlock();
            if (shard.map.get(key)) |plan_id| {
                self.insertMergePlanFast(allocator, left_shape, right_shape, plan_id);
                return plan_id;
            }
        }

        // Compute the merge steps and intern the resulting output shape outside
        // `plan_shard.mu` so there is never a lock ordering cycle with `dedup_shards`.
        var out_names_buf: [max_merge_plan_len]InternId = undefined;
        var steps_buf: [max_merge_plan_len]MergeStep = undefined;
        var out: usize = 0;
        var li: usize = 0;
        var ri: usize = 0;
        var has_collisions = false;

        while (li < ln.len and ri < rn.len) {
            const a = ln[li];
            const b = rn[ri];
            if (a < b) {
                out_names_buf[out] = a;
                steps_buf[out] = .{ .src = .left, .left_idx = @intCast(li), .right_idx = 0 };
                out += 1;
                li += 1;
            } else if (a > b) {
                out_names_buf[out] = b;
                steps_buf[out] = .{ .src = .right, .left_idx = 0, .right_idx = @intCast(ri) };
                out += 1;
                ri += 1;
            } else {
                has_collisions = true;
                out_names_buf[out] = b;
                steps_buf[out] = .{ .src = .both, .left_idx = @intCast(li), .right_idx = @intCast(ri) };
                out += 1;
                li += 1;
                ri += 1;
            }
        }
        while (li < ln.len) : (li += 1) {
            out_names_buf[out] = ln[li];
            steps_buf[out] = .{ .src = .left, .left_idx = @intCast(li), .right_idx = 0 };
            out += 1;
        }
        while (ri < rn.len) : (ri += 1) {
            out_names_buf[out] = rn[ri];
            steps_buf[out] = .{ .src = .right, .left_idx = 0, .right_idx = @intCast(ri) };
            out += 1;
        }

        const out_shape: ShapeId = if (out == ln.len and std.mem.eql(InternId, out_names_buf[0..out], ln))
            left_shape
        else if (out == rn.len and std.mem.eql(InternId, out_names_buf[0..out], rn))
            right_shape
        else
            try self.intern(allocator, out_names_buf[0..out]);

        shard.mu.lock();
        defer shard.mu.unlock();
        if (shard.map.get(key)) |existing| return existing;

        const steps_range = try self.merge_steps.reserve(allocator, @intCast(out));
        @memcpy(self.merge_steps.sliceMut(steps_range), steps_buf[0..out]);
        const out_entry = self.entry(out_shape);
        const plan_id = try self.merge_plans.append(allocator, .{
            .out_shape = out_shape,
            .out_len = @intCast(out),
            .steps_offset = steps_range.offset,
            .out_names_offset = out_entry.names_offset,
            .steps_segment = @intCast(steps_range.segment),
            .out_names_segment = out_entry.names_segment,
            .has_collisions = has_collisions,
        });
        try shard.map.put(allocator, key, plan_id);
        self.insertMergePlanFast(allocator, left_shape, right_shape, plan_id);
        return plan_id;
    }

    /// Return the cached lexicographical slot-index permutation for `shape_id`:
    /// iterating `for (order) |idx| names[idx]` yields keys in ascending
    /// byte-lexicographical order as required by `toJSON`, `attrNames`,
    /// `attrValues`, and `toXML`.
    pub fn getOrBuildLexOrder(
        self: *ShapeTable,
        allocator: std.mem.Allocator,
        intern_table: *const InternTable,
        shape_id: ShapeId,
    ) ![]const u32 {
        const shard = &self.lex_shards[@intCast(shape_id & shard_mask)];
        {
            shard.mu.lock();
            defer shard.mu.unlock();
            if (shard.map.get(shape_id)) |r| return self.lex_indices.slice(r.range());
        }

        const shape_names = self.namesOf(shape_id);
        const n = shape_names.len;
        const SortEntry = struct {
            name: InternId,
            idx: u32,
        };
        var stack_buf: [64]SortEntry = undefined;
        const buf = if (n <= stack_buf.len)
            stack_buf[0..n]
        else
            try allocator.alloc(SortEntry, n);
        defer if (n > stack_buf.len) allocator.free(buf);

        for (shape_names, 0..) |nm, i| {
            buf[i] = .{ .name = nm, .idx = @intCast(i) };
        }
        try intern_table.sortByNameLex(allocator, SortEntry, buf);

        shard.mu.lock();
        defer shard.mu.unlock();
        if (shard.map.get(shape_id)) |existing| return self.lex_indices.slice(existing.range());

        const range = try self.lex_indices.reserve(allocator, @intCast(n));
        const dst = self.lex_indices.sliceMut(range);
        for (buf, dst) |e, *slot| slot.* = e.idx;
        const stored: LexOrderRange = .{
            .segment = @intCast(range.segment),
            .offset = range.offset,
            .len = range.len,
        };
        try shard.map.put(allocator, shape_id, stored);
        return self.lex_indices.slice(stored.range());
    }

    pub fn stats(self: *const ShapeTable) struct {
        shapes: u32,
        names: u32,
        merge_plans: u32,
        merge_steps: u32,
        lex_indices: u32,
        bytes: u64,
    } {
        const s = self.entries.count();
        const n = self.names.count();
        const mp = self.merge_plans.count();
        const ms = self.merge_steps.count();
        const li = self.lex_indices.count();
        const sp = self.site_perms.count();
        const spd = self.site_perm_data.count();
        return .{
            .shapes = s,
            .names = n,
            .merge_plans = mp,
            .merge_steps = ms,
            .lex_indices = li,
            .bytes = @as(u64, s) * @sizeOf(ShapeEntry) +
                @as(u64, n) * @sizeOf(InternId) +
                @as(u64, mp) * @sizeOf(MergePlan) +
                @as(u64, ms) * @sizeOf(MergeStep) +
                @as(u64, li) * @sizeOf(u32) +
                @as(u64, sp) * @sizeOf(SitePerm) +
                @as(u64, spd) * @sizeOf(u16),
        };
    }
};

fn isStrictlyAscending(names: []const InternId) bool {
    var i: usize = 1;
    while (i < names.len) : (i += 1) {
        if (names[i - 1] >= names[i]) return false;
    }
    return true;
}

test "ShapeTable intern deduplicates, builds merge plans, and caches lex order" {
    const allocator = std.testing.allocator;
    var intern_table = try InternTable.init(allocator);
    defer intern_table.deinit();

    const z = try intern_table.intern("z");
    const a = try intern_table.intern("a");
    const m = try intern_table.intern("m");
    const b = try intern_table.intern("b");

    var table = ShapeTable.init();
    defer table.deinit(allocator);

    // InternIds are ascending by insertion order: z < a < m < b.
    const s1 = try table.intern(allocator, &.{ z, m });
    const s1_dup = try table.intern(allocator, &.{ z, m });
    try std.testing.expectEqual(s1, s1_dup);

    const s2 = try table.intern(allocator, &.{ a, m, b });
    try std.testing.expect(s1 != s2);

    const plan_id = (try table.getOrBuildMergePlan(allocator, s1, s2)).?;
    const plan_id2 = (try table.getOrBuildMergePlan(allocator, s1, s2)).?;
    try std.testing.expectEqual(plan_id, plan_id2);

    const plan = table.mergePlan(plan_id);
    try std.testing.expect(plan.has_collisions);
    try std.testing.expectEqual(@as(u32, 4), plan.out_len);
    try std.testing.expectEqualSlices(InternId, &.{ z, a, m, b }, table.namesOf(plan.out_shape));

    const steps = table.mergeSteps(plan);
    try std.testing.expectEqual(MergeStep.Source.left, steps[0].src);
    try std.testing.expectEqual(@as(u15, 0), steps[0].left_idx);
    try std.testing.expectEqual(MergeStep.Source.right, steps[1].src);
    try std.testing.expectEqual(@as(u15, 0), steps[1].right_idx);
    try std.testing.expectEqual(MergeStep.Source.both, steps[2].src);
    try std.testing.expectEqual(@as(u15, 1), steps[2].left_idx);
    try std.testing.expectEqual(@as(u15, 1), steps[2].right_idx);
    try std.testing.expectEqual(MergeStep.Source.right, steps[3].src);
    try std.testing.expectEqual(@as(u15, 2), steps[3].right_idx);

    const lex = try table.getOrBuildLexOrder(allocator, &intern_table, plan.out_shape);
    const out_names = table.namesOf(plan.out_shape);
    try std.testing.expectEqualStrings("a", intern_table.get(out_names[lex[0]]));
    try std.testing.expectEqualStrings("b", intern_table.get(out_names[lex[1]]));
    try std.testing.expectEqualStrings("m", intern_table.get(out_names[lex[2]]));
    try std.testing.expectEqualStrings("z", intern_table.get(out_names[lex[3]]));
}
