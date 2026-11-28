//! Concurrent chunk registry, deduplication, sidecars, and registry tests.

const std = @import("std");
const types = @import("runtime").types;
const OpCode = @import("../opcode.zig").OpCode;
const Value = @import("runtime").value.Value;
const segments = @import("base").segments;
const sync = @import("base").sync;
const arena_mod = @import("base").arena;
const name_tree_mod = @import("../name_tree.zig");
const model = @import("model.zig");
const builder_mod = @import("builder.zig");
const Chunk = model.Chunk;
const LambdaPattern = model.LambdaPattern;
const TrivialBody = model.TrivialBody;
const ChunkBuilder = builder_mod.ChunkBuilder;
const ChunkId = types.ChunkId;
const ConstIdx = types.ConstIdx;
const readU16Inline = builder_mod.readU16Inline;
const readU32Inline = builder_mod.readU32Inline;

/// Well-known chunk ids registered eagerly at `ChunkRegistry.init`. These
/// are tiny stub chunks that builtins use to materialise lazy values
/// without allocating a per-element `builtin_closure` object — see
/// `genlist_apply` for the canonical example.
pub const WellKnownChunks = struct {
    /// Stub chunk for `builtins.genList` element thunks. Body:
    ///   `up_get 0; up_get 1; call_tail; ret; halt`
    /// Upvalues are `[func, index]`. Forcing the thunk calls
    /// `func index` and returns the result with one thunk object per element.
    /// Reused by `builtins.map` since the body is the same single-arg
    /// application regardless of whether arg 1 is an index or a list
    /// item.
    genlist_apply: ChunkId,
    /// Stub chunk for `builtins.mapAttrs` element thunks. Body:
    ///   `up_get 0; up_get 1; call; up_get 2; call_tail;
    ///    ret; halt`
    /// Upvalues are `[func, name, value]`. Forcing the thunk calls
    /// `(func name) value` (partial application then tail call) with one thunk
    /// object per attribute.
    mapattrs_apply: ChunkId,
};

/// Global chunk registry. Chunks are stored here and referenced by ChunkId.
/// This is the "program" that the VM executes.
///
/// Thread safety:
///   - `get(id)` is lock-free.
///   - `register(chunk)` serializes on the underlying segments' writer mutex.
pub const ChunkRegistry = struct {
    /// Runtime-only adaptive speculation mode (`FIX_ADAPTIVE_SPEC`).
    pub const AdaptiveSpecMode = enum(u2) {
        /// Follow static `body_is_substantial`: substantial chunks speculate in
        /// probation; small chunks stay lazy while counting heavy demand claims.
        initial = 0,
        /// Actively speculating in probation (either a promoted small chunk or
        /// a cold substantial chunk taking its single recovery retry).
        probation = 1,
        /// Confirmed useful: speculate without further feedback writes.
        hot = 2,
        /// Latched cold: suppress speculation without further creation writes.
        cold = 3,
    };

    /// Compact 16-bit atomic adaptive state carried in `ChunkSlot`'s trailing
    /// padding (zero size growth on `ChunkSlot`).
    pub const AdaptiveSpecState = packed struct(u16) {
        mode: AdaptiveSpecMode = .initial,
        /// Permanently suppressed (hit budget bail or failed recovery retry).
        vetoed: bool = false,
        /// Probation trials completed, or heavy demand claims on a small chunk.
        trials: u6 = 0,
        /// Real demand hits on speculatively-resolved thunks.
        hits: u6 = 0,
        /// True once a cold substantial chunk has used its one recovery retry.
        recovered: bool = false,

        comptime {
            std.debug.assert(@sizeOf(AdaptiveSpecState) == 2);
            std.debug.assert(@as(u16, @bitCast(AdaptiveSpecState{})) == 0);
        }
    };

    /// Dense per-chunk slot: the Chunk pointer plus scheduling metadata used
    /// without dereferencing the chunk. Code and constant consumers use `ptr`.
    pub const ChunkSlot = struct {
        ptr: *Chunk,
        /// Qualified-name node in `name_tree` (0 = anonymous). Always populated
        /// (not gated), cheap, thread-safe — this is what traces/errors/disasm
        /// read for a chunk's `pkgs.hello`-style name.
        name: name_tree_mod.NameId = name_tree_mod.root_name_id,
        trivial: TrivialBody,
        body_is_substantial: bool,
        /// Untrusted-band bit (see `SchedulingHints.spec_band_small`):
        /// speculative tasks rooted at this chunk run under the hard
        /// creation budget.
        spec_band_small: bool = false,
        strict_param: bool,
        /// True when `ptr` and every slice inside `ptr.*` live in an arena
        /// owned by `ChunkRegistry.owned_arenas` (batch-loaded cached units),
        /// so teardown skips per-chunk frees and frees the unit arena wholesale.
        arena_owned: bool = false,
        strict_via_upvalue: ?u16,
        /// Novelty gate (`FIX_SPEC_NOVEL`): set by the FIRST creation-time
        /// speculative submission of any thunk of this chunk (see
        /// `markSpecSubmitted`). A never-before-submitted chunk is a new
        /// code region — a potential subsystem/chain root worth running
        /// ahead of the repeat-instance churn; later instances of the same
        /// chunk are the bulk speculation stream.
        spec_submitted: std.atomic.Value(u8) = .init(0),
        /// Runtime-only adaptive demand feedback state (`FIX_ADAPTIVE_SPEC`).
        /// Packed `AdaptiveSpecState` in existing trailing padding so
        /// `ChunkSlot` remains 40 bytes.
        spec_adaptive: std.atomic.Value(u16) = .init(0),

        comptime {
            std.debug.assert(@sizeOf(ChunkSlot) == 40);
        }
    };

    const Store = segments.StableSegments(ChunkSlot, .{ .first_segment_size = 64 }, @import("runtime").mem_tag.vma);
    /// Single exact-sized backing slab for a cached compile unit (avoids
    /// `ArenaAllocator`'s 1.5x growth slack while keeping allocation lock-free).
    pub const OwnedSlab = struct {
        allocator: std.mem.Allocator,
        bytes: []align(8) u8,
    };
    pub const cache_str_l2_size: usize = 65536;
    pub const cache_str_l2_mask: usize = cache_str_l2_size - 1;

    const dedup_shard_count = 64;
    /// Immutable collision-chain entry. Nodes are only prepended while the
    /// shard is locked and live until registry teardown, so readers may walk a
    /// snapshotted head without holding the lock.
    const DedupCandidate = struct {
        id: ChunkId,
        next: ?*DedupCandidate,
    };

    /// One shard of the content-addressed dedup map. `align(cache_line)` on
    /// the shard lock keeps neighboring shards out of each other's cache
    /// lines (each shard is padded to a full line).
    const DedupShard = struct {
        mu: sync.SpinMutex align(std.atomic.cache_line) = .{},
        map: std.AutoHashMapUnmanaged(u64, ?*DedupCandidate) = .empty,
    };

    /// Flat read-only open-addressing slot for deduplicating chunks loaded
    /// from a `MAP_PRIVATE` heap image without eagerly indexing 100K+ chunks.
    pub const BaseDedupSlot = extern struct {
        hash32: u32 = 0,
        id_plus1: ChunkId = 0,
    };

    /// Fixed-size ABI-pinned chunk record stored in a heap image so chunks can
    /// be inspected (`chunkView`) and lazily materialized (`get`/`slot`) with
    /// zero-copy slices directly into `image_blob`.
    pub const ChunkRecord = extern struct {
        name: name_tree_mod.NameId,
        local_count: u16,
        arity: u16,
        strict_params: u8,
        flags: u8,
        strict_via_upvalue: u16,
        trivial_kind: u8,
        lambda_kind: u8,
        trivial_u16_a: u16,
        trivial_u16_b: u16,
        trivial_u32: u32,
        trivial_u64: u64,
        strict_forced_upvalues: u64,
        strict_deep_upvalues: u64,
        body_span_file: types.InternId,
        body_span_offset: u32,
        body_span_len: u32,
        body_span_line: u32,
        body_span_column: u32,
        lambda_bind_name: types.InternId,
        code_off: u64,
        code_len: u32,
        constants_len: u32,
        constants_off: u64,
        function_args_off: u64,
        function_args_len: u32,
        function_arg_pos_len: u32,
        function_arg_pos_off: u64,
        attr_pos_off: u64,
        attr_pos_len: u32,
        attr_names_len: u32,
        attr_names_off: u64,
        capture_bytes_off: u64,
        capture_bytes_len: u32,
        source_map_len: u32,
        source_map_off: u64,

        pub const flag_body_is_substantial: u8 = 1 << 0;
        pub const flag_spec_band_small: u8 = 1 << 1;
        pub const flag_strict_param: u8 = 1 << 2;
        pub const flag_has_strict_via_upvalue: u8 = 1 << 3;
        pub const flag_has_body_span: u8 = 1 << 4;
        pub const flag_body_span_has_file: u8 = 1 << 5;
        pub const flag_lambda_has_bind: u8 = 1 << 6;
        pub const flag_lambda_ellipsis: u8 = 1 << 7;
    };

    const ImageChunkPair = struct {
        slot: ChunkSlot,
        chunk: Chunk,
    };

    allocator: std.mem.Allocator,
    chunks: Store,
    well_known: WellKnownChunks,
    /// Chunks `[0, image_chunk_count)` are served lazily from the retained
    /// `MAP_PRIVATE` heap image (`image_records` + `image_blob`); `chunks`
    /// holds ids starting at `image_chunk_count` (0 on plain eval).
    image_chunk_count: ChunkId = 0,
    image_records: []const ChunkRecord = &.{},
    image_blob: []const u8 = &.{},
    image_slots: []std.atomic.Value(?*ChunkSlot) = &.{},
    image_dedup: []const BaseDedupSlot = &.{},
    image_dedup_mask: usize = 0,
    /// Subset of image chunks `[0, image_chunk_count)` whose `constants` contain
    /// at least one heap reference, so major GC skips untouched pure chunks.
    image_heap_const_chunks: []const ChunkId = &.{},
    /// Always-on qualified-name tree (see `name_tree.zig`). The compiler
    /// populates it; each `ChunkSlot.name` indexes into it. Unlike the
    /// `capture_names` sidecar below, this is cheap and thread-safe, so names
    /// are available in every run for traces/errors — not just under disasm.
    name_tree: name_tree_mod.NameTree = .{},
    /// Best-effort debugger/disasm sidecars. Populated only while
    /// `capture_names` is set — off by default so ordinary compiles pay nothing
    /// and the hot `Chunk` layout is untouched. The REPL enables these while
    /// retaining parallel import compilation, so map access is synchronized.
    capture_names: bool = false,
    /// An interactive debugger is installed: the compiler keeps every source
    /// binding materialized in its written shape (`let_float` rewrites stand
    /// down) so breakpoint scopes resolve locals by name. Sticky for the
    /// engine's lifetime; disasm/name capture deliberately does NOT set this
    /// — it must show production codegen.
    preserve_bindings: bool = false,
    /// Single-threaded mode: when the owner guarantees exactly one thread
    /// ever registers chunks (a `--workers=1` evaluator; set before anything
    /// runs), `registerDeduped` skips the dedup shard mutexes and `register`
    /// takes the serial slot-append path. Reads remain lock-free. Default off.
    solo: bool = false,
    /// Persistent and debugging evaluators canonicalize structurally equal
    /// compiler output so repeated evaluations retain stable ChunkIds. A
    /// one-shot CLI eval may disable this: its chunks cannot be observed by a
    /// later evaluation, and almost every registration is unique.
    dedup_compiler_chunks: bool = true,
    // Isolate mutable registration/sidecar locks from the read-mostly lookup
    // fields above (`image_chunk_count`, `chunks`) read on every thunk create.
    sidecar_mu: sync.BlockingMutex align(std.atomic.cache_line) = .{},
    /// The source file each chunk was compiled from (interned path id), so even
    /// chunks with no per-op source map get a file. Populated under name capture.
    files: std.AutoHashMapUnmanaged(ChunkId, types.InternId) = .empty,
    /// Per-chunk upvalue binding names (slot order), from the compiler's capture
    /// list. Slices owned by `allocator`. Chunk *names* live in `name_tree`.
    upvalue_names: std.AutoHashMapUnmanaged(ChunkId, []types.InternId) = .empty,
    /// Per-chunk LOCAL binding names indexed by stack slot (let bindings + lambda
    /// params). Slots are monotonic per chunk, so this is a flat slot→name array.
    /// Used by the debugger to resolve breakpoint-scope identifiers.
    local_names: std.AutoHashMapUnmanaged(ChunkId, []types.InternId) = .empty,
    /// Per-unit arenas backing batch-loaded cached chunks (`ChunkSlot.arena_owned`).
    /// Guarded by `sidecar_mu`; freed wholesale in `deinit`.
    owned_arenas: std.ArrayListUnmanaged(arena_mod.ArenaAllocator) = .empty,
    /// Exact-sized single-slab backing buffers for cached compile units.
    /// Guarded by `sidecar_mu`; freed wholesale in `deinit`.
    owned_slabs: std.ArrayListUnmanaged(OwnedSlab) = .empty,
    /// Lazily allocated lock-free shared strtab lookup cache for multi-worker
    /// chunk-cache loads (`!intern.solo`). Each slot packs `(tag32 << 32) | id`
    /// (`0` = empty; tag 0 is folded to 1). Bound to the first `InternTable.token`
    /// that initializes it so ids can never cross tables.
    cache_str_l2_token: std.atomic.Value(u64) = .init(0),
    cache_str_l2: std.atomic.Value(?[*]std.atomic.Value(u64)) = .init(null),
    /// Content-addressed dedup of chunk registrations: structurally identical
    /// chunks are semantically interchangeable, so re-registrations reuse the
    /// first id. Hash shards let compiling workers register concurrently.
    /// Existing candidates are compared outside the shard lock; candidates
    /// added by a racer are rechecked while locked.
    dedup_shards: [dedup_shard_count]DedupShard = [_]DedupShard{.{}} ** dedup_shard_count,
    /// Loaded chunks not yet in `dedup_shards` (`deferDedupIndex`).
    unindexed_start: ChunkId align(std.atomic.cache_line) = 0,
    unindexed_end: std.atomic.Value(ChunkId) = .init(0),
    unindexed_mu: sync.BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) !ChunkRegistry {
        var self: ChunkRegistry = .{
            .allocator = allocator,
            .chunks = .empty,
            .well_known = .{ .genlist_apply = 0, .mapattrs_apply = 0 },
        };
        errdefer self.deinit();
        self.well_known.genlist_apply = try self.registerGenListApplyChunk();
        self.well_known.mapattrs_apply = try self.registerMapAttrsApplyChunk();
        return self;
    }

    fn registerGenListApplyChunk(self: *ChunkRegistry) !ChunkId {
        var builder = try ChunkBuilder.init(self.allocator);
        defer builder.deinit(self.allocator);

        // up_grab 0 — push func, unforced. builtinMap/builtinGenList
        // force fn_arg before storing it as upvalue 0, so it's already
        // callable.
        try builder.writeOp(self.allocator, .up_grab);
        try builder.writeU16(self.allocator, 0);
        // up_grab 1 — push index or item, *unforced*. Passing
        // unforced lets the user fn decide laziness — same reasoning as
        // the mapattrs_apply value upvalue (see registerMapAttrsApplyChunk).
        try builder.writeOp(self.allocator, .up_grab);
        try builder.writeU16(self.allocator, 1);
        // call_tail      — call func with index/item
        try builder.writeOp(self.allocator, .call_tail);
        // ret            — return result (call_tail to a closure transfers
        //                  control; ret only runs when callee was a builtin)
        try builder.writeOp(self.allocator, .ret);
        // halt           — sentinel
        try builder.writeOp(self.allocator, .halt);

        const chunk = try builder.finish(self.allocator, 0);
        return self.register(chunk);
    }

    fn registerMapAttrsApplyChunk(self: *ChunkRegistry) !ChunkId {
        var builder = try ChunkBuilder.init(self.allocator);
        defer builder.deinit(self.allocator);

        // up_grab 0 — push func, unforced. mapAttrs only takes
        // this path when fn_arg is already callable; no force needed.
        try builder.writeOp(self.allocator, .up_grab);
        try builder.writeU16(self.allocator, 0);
        // up_grab 1 — push name. mapAttrs stores `Value.string`
        // here, so force would be a no-op anyway.
        try builder.writeOp(self.allocator, .up_grab);
        try builder.writeU16(self.allocator, 1);
        // up_grab 2 — preserve the source attrset's laziness. The user lambda
        // decides whether to force the value; eager forcing can blackhole when
        // it captures the parent recursive attrset.
        try builder.writeOp(self.allocator, .up_grab);
        try builder.writeU16(self.allocator, 2);
        // call_tail_n 2 — saturated 2-arg lambdas (`n: v: …`) execute directly
        // via tail frame reuse with zero PartialApp allocation; curried arity-1
        // lambdas, builtins, and functors fall back to exact 2-step folding.
        try builder.writeOp(self.allocator, .call_tail_n);
        try builder.writeByte(self.allocator, 2);
        try builder.writeOp(self.allocator, .ret);
        try builder.writeOp(self.allocator, .halt);

        const chunk = try builder.finish(self.allocator, 0);
        return self.register(chunk);
    }

    pub fn deinit(self: *ChunkRegistry) void {
        if (self.image_slots.len != 0) {
            for (self.image_slots) |*atom| {
                if (atom.load(.monotonic)) |slot_ptr| {
                    const pair: *ImageChunkPair = @fieldParentPtr("slot", slot_ptr);
                    // Slices borrow `image_blob`; only destroy the materialized pair.
                    self.allocator.destroy(pair);
                }
            }
            const bytes = std.mem.alignForward(usize, self.image_slots.len * @sizeOf(std.atomic.Value(?*ChunkSlot)), std.heap.page_size_min);
            const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(self.image_slots.ptr));
            std.posix.munmap(ptr[0..bytes]);
            self.image_slots = &.{};
        }
        var id: u32 = 0;
        const total = self.chunks.count();
        while (id < total) : (id += 1) {
            const slot_ref = self.chunks.get(id);
            if (slot_ref.arena_owned) continue;
            const chunk = slot_ref.ptr;
            chunk.deinit(self.allocator);
            self.allocator.destroy(chunk);
        }
        for (self.owned_arenas.items) |*unit_arena| unit_arena.deinit();
        self.owned_arenas.deinit(self.allocator);
        for (self.owned_slabs.items) |slab| slab.allocator.free(slab.bytes);
        self.owned_slabs.deinit(self.allocator);
        if (self.cache_str_l2.swap(null, .acq_rel)) |ptr| {
            const slice: []std.atomic.Value(u64) = ptr[0..cache_str_l2_size];
            self.allocator.free(slice);
        }
        self.cache_str_l2_token.store(0, .monotonic);
        self.chunks.deinit(self.allocator);
        self.files.deinit(self.allocator);
        var it = self.upvalue_names.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.upvalue_names.deinit(self.allocator);
        var lit = self.local_names.valueIterator();
        while (lit.next()) |v| self.allocator.free(v.*);
        self.local_names.deinit(self.allocator);
        self.name_tree.deinit(self.allocator);
        for (&self.dedup_shards) |*shard| {
            var heads = shard.map.valueIterator();
            while (heads.next()) |head| {
                var candidate = head.*;
                while (candidate) |entry| {
                    candidate = entry.next;
                    self.allocator.destroy(entry);
                }
            }
            shard.map.deinit(self.allocator);
        }
    }

    /// Record the source file a chunk was compiled from. No-op unless
    /// `capture_names` is on.
    pub fn recordFile(self: *ChunkRegistry, id: ChunkId, file: types.InternId) !void {
        if (!self.capture_names) return;
        self.sidecar_mu.lock();
        defer self.sidecar_mu.unlock();
        try self.files.put(self.allocator, id, file);
    }

    /// Record the chunk's upvalue binding names (slot order). No-op unless
    /// `capture_names` is on; the slice is duped into the registry.
    pub fn recordUpvalueNames(self: *ChunkRegistry, id: ChunkId, names_in: []const types.InternId) !void {
        if (!self.capture_names or names_in.len == 0) return;
        const copy = try self.allocator.dupe(types.InternId, names_in);
        errdefer self.allocator.free(copy);
        self.sidecar_mu.lock();
        defer self.sidecar_mu.unlock();
        const gop = try self.upvalue_names.getOrPut(self.allocator, id);
        // Deduped chunks keep the first registration's diagnostic sidecar.
        // Never replace/free it: readers may hold this append-stable slice
        // after dropping the map lock.
        if (gop.found_existing) {
            self.allocator.free(copy);
            return;
        }
        gop.value_ptr.* = copy;
    }

    /// The chunk's recorded upvalue names (slot order), if any.
    pub fn upvalueNamesOf(self: *const ChunkRegistry, id: ChunkId) ?[]const types.InternId {
        if (!self.capture_names) return null;
        const mutable = @constCast(self);
        mutable.sidecar_mu.lock();
        defer mutable.sidecar_mu.unlock();
        return self.upvalue_names.get(id);
    }

    /// Record the chunk's local binding names indexed by stack slot. No-op
    /// unless `capture_names` is on; the slice is duped into the registry.
    pub fn recordLocalNames(self: *ChunkRegistry, id: ChunkId, names_in: []const types.InternId) !void {
        if (!self.capture_names or names_in.len == 0) return;
        const copy = try self.allocator.dupe(types.InternId, names_in);
        errdefer self.allocator.free(copy);
        self.sidecar_mu.lock();
        defer self.sidecar_mu.unlock();
        const gop = try self.local_names.getOrPut(self.allocator, id);
        if (gop.found_existing) {
            self.allocator.free(copy);
            return;
        }
        gop.value_ptr.* = copy;
    }

    /// The chunk's recorded local names (slot order), if any.
    pub fn localNamesOf(self: *const ChunkRegistry, id: ChunkId) ?[]const types.InternId {
        if (!self.capture_names) return null;
        const mutable = @constCast(self);
        mutable.sidecar_mu.lock();
        defer mutable.sidecar_mu.unlock();
        return self.local_names.get(id);
    }

    /// Write `id`'s always-on qualified name (`pkgs.hello`) into `w`, or nothing
    /// if the chunk is anonymous. Reads the `name_tree`; no allocation, no flag.
    pub fn writeQualifiedName(self: *const ChunkRegistry, w: *std.Io.Writer, id: ChunkId, intern: *const @import("runtime").intern.InternTable) !void {
        const s = self.slot(id) orelse return;
        try self.name_tree.writeQualified(w, s.name, intern);
    }

    /// Whether `id` has an always-on qualified name.
    pub fn hasQualifiedName(self: *const ChunkRegistry, id: ChunkId) bool {
        const s = self.slot(id) orelse return false;
        return self.name_tree.isNamed(s.name);
    }

    /// The qualified-name node attached to a chunk. Anonymous chunks attach to
    /// the implicit root. Used by cold inspection indexes; hot VM paths should
    /// continue reading their purpose-specific fields from `ChunkSlot`.
    pub fn nameOf(self: *const ChunkRegistry, id: ChunkId) ?name_tree_mod.NameId {
        const s = self.slot(id) orelse return null;
        return s.name;
    }

    /// Read-only access to the append-only naming hierarchy for tooling.
    pub fn nameCount(self: *const ChunkRegistry) u32 {
        return self.name_tree.count();
    }

    pub fn nameNode(self: *const ChunkRegistry, id: name_tree_mod.NameId) ?name_tree_mod.NameTree.NodeView {
        return self.name_tree.node(id);
    }

    /// Intern a child name under `parent` for `segment` (compiler use, during
    /// its top-down descent). `synthetic` selects the `·` joiner.
    pub fn childName(self: *ChunkRegistry, parent: name_tree_mod.NameId, segment: types.InternId, synthetic: bool) !name_tree_mod.NameId {
        return self.name_tree.child(self.allocator, parent, segment, synthetic);
    }

    /// Lazily allocate and return the lock-free shared strtab cache bound to
    /// `intern_token`, or null if allocation fails or a different table owns it.
    pub fn cacheStrL2(self: *ChunkRegistry, intern_token: u64) ?[*]std.atomic.Value(u64) {
        if (self.cache_str_l2.load(.acquire)) |ptr| {
            return if (self.cache_str_l2_token.load(.monotonic) == intern_token) ptr else null;
        }
        self.sidecar_mu.lock();
        defer self.sidecar_mu.unlock();
        if (self.cache_str_l2.load(.monotonic)) |ptr| {
            return if (self.cache_str_l2_token.load(.monotonic) == intern_token) ptr else null;
        }
        const buf = self.allocator.alloc(std.atomic.Value(u64), cache_str_l2_size) catch return null;
        @memset(buf, .init(0));
        self.cache_str_l2_token.store(intern_token, .monotonic);
        self.cache_str_l2.store(buf.ptr, .release);
        return buf.ptr;
    }

    /// Append a topologically ordered batch of unit-local name-tree nodes in
    /// one `write_mu` acquisition. Each input node's `parent` is unit-local
    /// biased (`0` = root, else `1 + parent_ordinal`). Returns the 0-based
    /// `first_idx` in `name_tree.nodes`; a non-zero unit-local biased id `b`
    /// maps to global `NameId` `first_idx + b`.
    pub fn registerNameBatch(
        self: *ChunkRegistry,
        nodes: []const name_tree_mod.NameTree.Node,
    ) !u32 {
        if (nodes.len == 0) return 0;
        const BatchNames = struct {
            store: *name_tree_mod.NameTree.Store,
            nodes: []const name_tree_mod.NameTree.Node,

            fn run(raw: *anyopaque, first_id: u32, len: u32) anyerror!void {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                std.debug.assert(len == ctx.nodes.len);
                var done: u32 = 0;
                while (done < len) {
                    const loc = name_tree_mod.NameTree.Store.locationOf(first_id + done);
                    const seg_cap = name_tree_mod.NameTree.Store.segmentCap(loc.segment);
                    const take = @min(len - done, seg_cap - loc.offset);
                    const dst = ctx.store.sliceMut(.{ .segment = loc.segment, .offset = loc.offset, .len = take });
                    for (dst, ctx.nodes[done .. done + take]) |*out, in| {
                        out.* = .{
                            .parent = if (in.parent == name_tree_mod.root_name_id)
                                name_tree_mod.root_name_id
                            else
                                first_id + in.parent,
                            .segment = in.segment,
                            .synthetic = in.synthetic,
                        };
                    }
                    done += take;
                }
            }
        };
        var batch: BatchNames = .{ .store = &self.name_tree.nodes, .nodes = nodes };
        return self.name_tree.nodes.appendDenseInitialized(
            self.allocator,
            @intCast(nodes.len),
            &batch,
            BatchNames.run,
        );
    }

    /// The source file recorded for `id`, if any.
    pub fn fileOf(self: *const ChunkRegistry, id: ChunkId) ?types.InternId {
        if (!self.capture_names) return null;
        const mutable = @constCast(self);
        mutable.sidecar_mu.lock();
        defer mutable.sidecar_mu.unlock();
        return self.files.get(id);
    }

    // Every field of `Chunk` must either be covered by `contentHash` AND
    // `contentEql` or be derived from covered fields (`scheduling` is derived):
    // a semantic field missing from both silently
    // merges chunks that differ in it. If you add a field, teach BOTH
    // functions about it, then bump this count. Diagnostic-only metadata
    // (names, files, upvalue names, ...) belongs in the registry sidecar
    // maps instead — those are keyed by id after registration and never
    // perturb dedup.
    comptime {
        const chunk_field_count = 14;
        if (std.meta.fields(Chunk).len != chunk_field_count)
            @compileError("Chunk changed shape: update contentHash + contentEql (or route diagnostic-only metadata through the registry sidecar), then adjust chunk_field_count.");
    }

    /// Deterministic content hash over everything that makes a chunk what it
    /// is. Optionals/structs are fed field-by-field (never as raw bytes) so
    /// undefined padding can't perturb the hash.
    fn contentHash(chunk: *const Chunk) u64 {
        // The hash is only a bucket key — collisions fall through to
        // `contentEql`, which stays complete. Mix a cheap positional
        // fingerprint instead of walking every source-map entry. Clones that
        // collide are still distinguished by `contentEql`.
        var h = std.hash.Wyhash.init(0);
        h.update(chunk.code);
        h.update(std.mem.sliceAsBytes(chunk.constants));
        h.update(std.mem.sliceAsBytes(chunk.attr_names));
        h.update(chunk.capture_bytes);
        h.update(std.mem.sliceAsBytes(chunk.function_args));
        h.update(std.mem.sliceAsBytes(chunk.function_arg_pos));
        var fp: [4]u32 = .{ @intCast(chunk.attr_pos.len), @intCast(chunk.source_map.len), 0, 0 };
        if (chunk.source_map.len > 0) {
            fp[2] = chunk.source_map[0].span.line;
            fp[3] = chunk.source_map[chunk.source_map.len - 1].span.line;
        }
        h.update(std.mem.sliceAsBytes(&fp));
        if (chunk.body_span) |bs| hashSpan(&h, bs);
        h.update(std.mem.asBytes(&chunk.local_count));
        h.update(std.mem.asBytes(&chunk.arity));
        h.update(std.mem.asBytes(&chunk.strict_params));
        switch (chunk.lambda_pattern) {
            .none => h.update(&.{0}),
            .var_pat => |id| {
                h.update(&.{1});
                h.update(std.mem.asBytes(&id));
            },
            .attrs_pat => |ap| {
                h.update(&.{2});
                h.update(std.mem.asBytes(&ap.bind_name));
                h.update(std.mem.asBytes(&ap.has_bind));
                h.update(std.mem.asBytes(&ap.ellipsis));
            },
        }
        return h.final();
    }

    fn hashSpan(h: *std.hash.Wyhash, span: Chunk.SourceSpan) void {
        const file: types.InternId = span.file orelse 0xFFFF_FFFF;
        h.update(std.mem.asBytes(&file));
        h.update(std.mem.asBytes(&span.offset));
        h.update(std.mem.asBytes(&span.len));
        h.update(std.mem.asBytes(&span.line));
        h.update(std.mem.asBytes(&span.column));
    }

    fn spanEql(a: Chunk.SourceSpan, b: Chunk.SourceSpan) bool {
        return std.meta.eql(a.file, b.file) and a.offset == b.offset and a.len == b.len and a.line == b.line and a.column == b.column;
    }

    /// Full structural equality — byte/field-equal chunks are indistinguishable
    /// (identical semantics AND identical diagnostics/positions), so sharing
    /// one registration is observation-free.
    fn contentEql(a: *const Chunk, b: *const Chunk) bool {
        if (a.local_count != b.local_count or a.arity != b.arity or a.strict_params != b.strict_params) return false;
        if (!std.mem.eql(u8, a.code, b.code)) return false;
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(a.constants), std.mem.sliceAsBytes(b.constants))) return false;
        if (!std.mem.eql(types.InternId, a.attr_names, b.attr_names)) return false;
        if (a.attr_pos.len != b.attr_pos.len) return false;
        for (a.attr_pos, b.attr_pos) |x, y| {
            if (x.name != y.name or x.pos.file != y.pos.file or x.pos.line != y.pos.line or x.pos.column != y.pos.column) return false;
        }
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(a.function_args), std.mem.sliceAsBytes(b.function_args))) return false;
        if (a.function_arg_pos.len != b.function_arg_pos.len) return false;
        for (a.function_arg_pos, b.function_arg_pos) |x, y| {
            if (x.name != y.name or x.pos.file != y.pos.file or x.pos.line != y.pos.line or x.pos.column != y.pos.column) return false;
        }
        if (!std.mem.eql(u8, a.capture_bytes, b.capture_bytes)) return false;
        if (a.source_map.len != b.source_map.len) return false;
        for (a.source_map, b.source_map) |x, y| {
            if (x.start != y.start or x.end != y.end or !spanEql(x.span, y.span)) return false;
        }
        if ((a.body_span == null) != (b.body_span == null)) return false;
        if (a.body_span) |ba| if (!spanEql(ba, b.body_span.?)) return false;
        if (!lambdaPatternEql(a.lambda_pattern, b.lambda_pattern)) return false;
        return true;
    }

    /// Tooling-visible form of the registry's exact deduplication predicate.
    pub fn structurallyEqual(a: *const Chunk, b: *const Chunk) bool {
        return contentEql(a, b);
    }

    /// Bucket hash paired with `structurallyEqual`; collisions are expected.
    pub fn structuralHash(chunk: *const Chunk) u64 {
        return contentHash(chunk);
    }

    fn lambdaPatternEql(a: LambdaPattern, b: LambdaPattern) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .none => true,
            .var_pat => |id| id == b.var_pat,
            .attrs_pat => |ap| ap.bind_name == b.attrs_pat.bind_name and
                ap.has_bind == b.attrs_pat.has_bind and ap.ellipsis == b.attrs_pat.ellipsis,
        };
    }

    /// Register `chunk`, reusing an existing structurally identical
    /// registration when possible (see `dedup_shards`). Returns the id and
    /// whether it was reused — reused=true means the caller still owns (and
    /// must deinit) its own copy of `chunk`.
    pub const RegisterResult = struct {
        id: ChunkId,
        reused: bool,
        /// Slot published by this call, or null when an existing slot won.
        new_id: ?ChunkId,
    };

    pub fn registerDeduped(self: *ChunkRegistry, chunk: Chunk, name: name_tree_mod.NameId) !RegisterResult {
        if (self.unindexed_end.load(.acquire) != 0) try self.indexLoaded();
        const h = contentHash(&chunk);
        if (self.baseDedupLookup(h, &chunk)) |existing_id| {
            return .{ .id = existing_id, .reused = true, .new_id = null };
        }
        const shard = &self.dedup_shards[@as(usize, @intCast(h >> 58))];

        // Snapshot the immutable candidate chain under the shard lock, then do
        // the potentially large structural comparisons outside it.
        if (!self.solo) shard.mu.lock();
        const snapshot = shard.map.get(h) orelse null;
        if (!self.solo) shard.mu.unlock();

        var candidate = snapshot;
        while (candidate) |entry| : (candidate = entry.next) {
            if (contentEql(self.get(entry.id).?, &chunk)) {
                return .{ .id = entry.id, .reused = true, .new_id = null };
            }
        }

        // Allocate the chain node before taking the lock again. No chunk slot
        // is published until we know this registration won, so an equal racer
        // cannot leave an unreferenced loser in the dense registry.
        const new_candidate = try self.allocator.create(DedupCandidate);
        errdefer self.allocator.destroy(new_candidate);

        if (!self.solo) shard.mu.lock();
        errdefer if (!self.solo) shard.mu.unlock();
        const gop = try shard.map.getOrPut(self.allocator, h);
        if (!gop.found_existing) gop.value_ptr.* = null;

        // The old snapshot is still in this prepend-only chain. Recheck just
        // the nodes which raced us; the common path compares nothing here.
        candidate = gop.value_ptr.*;
        while (candidate != snapshot) {
            const entry = candidate.?;
            if (contentEql(self.get(entry.id).?, &chunk)) {
                if (!self.solo) shard.mu.unlock();
                self.allocator.destroy(new_candidate);
                return .{ .id = entry.id, .reused = true, .new_id = null };
            }
            candidate = entry.next;
        }

        const id = try self.registerNamed(chunk, name);
        new_candidate.* = .{ .id = id, .next = gop.value_ptr.* };
        gop.value_ptr.* = new_candidate;
        if (!self.solo) shard.mu.unlock();
        return .{ .id = id, .reused = false, .new_id = id };
    }

    fn baseDedupLookup(self: *const ChunkRegistry, h: u64, chunk: *const Chunk) ?ChunkId {
        if (self.image_dedup.len == 0) return null;
        const tag: u32 = @truncate(h >> 32);
        var pos: usize = @truncate(h & self.image_dedup_mask);
        while (true) : (pos = (pos + 1) & self.image_dedup_mask) {
            const entry = self.image_dedup[pos];
            if (entry.id_plus1 == 0) return null;
            if (entry.hash32 != tag) continue;
            const id = entry.id_plus1 - 1;
            if (id < self.image_chunk_count) {
                const view = self.chunkView(id) orelse continue;
                if (contentEql(&view, chunk)) return id;
            }
        }
    }

    fn sliceFromBlob(comptime T: type, blob: []const u8, off: u64, len: u32) error{ImageCorrupt}![]T {
        if (len == 0) return &.{};
        const byte_len = @as(usize, len) * @sizeOf(T);
        if (off % @alignOf(T) != 0 or off > blob.len or byte_len > blob.len - @as(usize, @intCast(off)))
            return error.ImageCorrupt;
        const ptr: [*]T = @ptrCast(@alignCast(@constCast(blob[@intCast(off)..].ptr)));
        return ptr[0..len];
    }

    /// Decode a persisted `ChunkRecord` into a stack-local `Chunk` whose slices
    /// borrow directly from `blob` (zero heap allocation, zero copy).
    pub fn decodeRecord(rec: *const ChunkRecord, blob: []const u8) error{ImageCorrupt}!Chunk {
        const trivial: TrivialBody = switch (rec.trivial_kind) {
            0 => .none,
            1 => .{ .identity_upvalue = rec.trivial_u16_a },
            2 => .{ .closure_zero = rec.trivial_u32 },
            3 => .{ .closure_captures = .{
                .closure_chunk_id = rec.trivial_u32,
                .inner_descriptors_offset = rec.trivial_u16_a,
                .inner_descriptors_len = rec.trivial_u16_b,
            } },
            4 => .builtins,
            5 => .{ .literal = .{ .bits = rec.trivial_u64 } },
            6 => .{ .attr_access = .{ .upvalue_index = rec.trivial_u16_a, .name = rec.trivial_u32 } },
            else => return error.ImageCorrupt,
        };
        const lambda_pattern: LambdaPattern = switch (rec.lambda_kind) {
            0 => .none,
            1 => .{ .var_pat = rec.lambda_bind_name },
            2 => .{ .attrs_pat = .{
                .bind_name = rec.lambda_bind_name,
                .has_bind = (rec.flags & ChunkRecord.flag_lambda_has_bind) != 0,
                .ellipsis = (rec.flags & ChunkRecord.flag_lambda_ellipsis) != 0,
            } },
            else => return error.ImageCorrupt,
        };
        const body_span: ?Chunk.SourceSpan = if ((rec.flags & ChunkRecord.flag_has_body_span) != 0) .{
            .file = if ((rec.flags & ChunkRecord.flag_body_span_has_file) != 0) rec.body_span_file else null,
            .offset = rec.body_span_offset,
            .len = rec.body_span_len,
            .line = rec.body_span_line,
            .column = rec.body_span_column,
        } else null;
        return .{
            .code = try sliceFromBlob(u8, blob, rec.code_off, rec.code_len),
            .constants = try sliceFromBlob(Value, blob, rec.constants_off, rec.constants_len),
            .local_count = rec.local_count,
            .arity = rec.arity,
            .strict_params = rec.strict_params,
            .scheduling = .{
                .body_is_substantial = (rec.flags & ChunkRecord.flag_body_is_substantial) != 0,
                .spec_band_small = (rec.flags & ChunkRecord.flag_spec_band_small) != 0,
                .strictness = .{
                    .forced_upvalues = rec.strict_forced_upvalues,
                    .deep_upvalues = rec.strict_deep_upvalues,
                },
                .trivial = trivial,
                .strict_param = (rec.flags & ChunkRecord.flag_strict_param) != 0,
                .strict_via_upvalue = if ((rec.flags & ChunkRecord.flag_has_strict_via_upvalue) != 0) rec.strict_via_upvalue else null,
            },
            .function_args = try sliceFromBlob(@import("runtime").heap.AttrEntry, blob, rec.function_args_off, rec.function_args_len),
            .function_arg_pos = try sliceFromBlob(@import("runtime").heap.AttrPosEntry, blob, rec.function_arg_pos_off, rec.function_arg_pos_len),
            .attr_pos = try sliceFromBlob(@import("runtime").heap.AttrPosEntry, blob, rec.attr_pos_off, rec.attr_pos_len),
            .attr_names = try sliceFromBlob(types.InternId, blob, rec.attr_names_off, rec.attr_names_len),
            .capture_bytes = try sliceFromBlob(u8, blob, rec.capture_bytes_off, rec.capture_bytes_len),
            .source_map = try sliceFromBlob(Chunk.SourceMapEntry, blob, rec.source_map_off, rec.source_map_len),
            .body_span = body_span,
            .lambda_pattern = lambda_pattern,
        };
    }

    /// Decode a persisted `ChunkRecord` into an owned `Chunk` whose non-empty
    /// slices are freshly allocated in `allocator` (matching `Chunk.deinit`).
    pub fn decodeRecordOwned(allocator: std.mem.Allocator, rec: *const ChunkRecord, blob: []const u8) !Chunk {
        const view = try decodeRecord(rec, blob);
        const dupSlice = struct {
            fn f(comptime T: type, a: std.mem.Allocator, src: []const T) ![]T {
                return if (src.len == 0) &.{} else try a.dupe(T, src);
            }
        }.f;
        const code = try dupSlice(u8, allocator, view.code);
        errdefer allocator.free(code);
        const constants = try dupSlice(Value, allocator, view.constants);
        errdefer allocator.free(constants);
        const function_args = try dupSlice(@import("runtime").heap.AttrEntry, allocator, view.function_args);
        errdefer allocator.free(function_args);
        const function_arg_pos = try dupSlice(@import("runtime").heap.AttrPosEntry, allocator, view.function_arg_pos);
        errdefer allocator.free(function_arg_pos);
        const attr_pos = try dupSlice(@import("runtime").heap.AttrPosEntry, allocator, view.attr_pos);
        errdefer allocator.free(attr_pos);
        const attr_names = try dupSlice(types.InternId, allocator, view.attr_names);
        errdefer allocator.free(attr_names);
        const capture_bytes = try dupSlice(u8, allocator, view.capture_bytes);
        errdefer allocator.free(capture_bytes);
        const source_map = try dupSlice(Chunk.SourceMapEntry, allocator, view.source_map);
        return .{
            .code = code,
            .constants = constants,
            .local_count = view.local_count,
            .arity = view.arity,
            .strict_params = view.strict_params,
            .scheduling = view.scheduling,
            .function_args = function_args,
            .function_arg_pos = function_arg_pos,
            .attr_pos = attr_pos,
            .attr_names = attr_names,
            .capture_bytes = capture_bytes,
            .source_map = source_map,
            .body_span = view.body_span,
            .lambda_pattern = view.lambda_pattern,
        };
    }

    /// Append a delta-loaded owned chunk at the exact next `ChunkId` and index
    /// it in `dedup_shards` so subsequent compilations deduplicate against it.
    pub fn registerDeltaChunk(self: *ChunkRegistry, chunk: Chunk, name: name_tree_mod.NameId) !ChunkId {
        const h = contentHash(&chunk);
        const new_candidate = try self.allocator.create(DedupCandidate);
        errdefer self.allocator.destroy(new_candidate);
        const id = try self.registerNamed(chunk, name);
        const shard = &self.dedup_shards[@as(usize, @intCast(h >> 58))];
        if (!self.solo) shard.mu.lock();
        defer if (!self.solo) shard.mu.unlock();
        const gop = try shard.map.getOrPut(self.allocator, h);
        if (!gop.found_existing) gop.value_ptr.* = null;
        new_candidate.* = .{ .id = id, .next = gop.value_ptr.* };
        gop.value_ptr.* = new_candidate;
        return id;
    }

    /// Encode `chunk` and its `name` into a `ChunkRecord` whose slice offsets
    /// have already been placed in `blob`.
    pub fn encodeRecord(
        chunk: *const Chunk,
        name: name_tree_mod.NameId,
        code_off: u64,
        constants_off: u64,
        function_args_off: u64,
        function_arg_pos_off: u64,
        attr_pos_off: u64,
        attr_names_off: u64,
        capture_bytes_off: u64,
        source_map_off: u64,
    ) ChunkRecord {
        var flags: u8 = 0;
        if (chunk.scheduling.body_is_substantial) flags |= ChunkRecord.flag_body_is_substantial;
        if (chunk.scheduling.spec_band_small) flags |= ChunkRecord.flag_spec_band_small;
        if (chunk.scheduling.strict_param) flags |= ChunkRecord.flag_strict_param;
        if (chunk.scheduling.strict_via_upvalue != null) flags |= ChunkRecord.flag_has_strict_via_upvalue;
        if (chunk.body_span != null) flags |= ChunkRecord.flag_has_body_span;
        if (chunk.body_span) |bs| if (bs.file != null) {
            flags |= ChunkRecord.flag_body_span_has_file;
        };
        var trivial_kind: u8 = 0;
        var trivial_u16_a: u16 = 0;
        var trivial_u16_b: u16 = 0;
        var trivial_u32: u32 = 0;
        var trivial_u64: u64 = 0;
        switch (chunk.scheduling.trivial) {
            .none => trivial_kind = 0,
            .identity_upvalue => |idx| {
                trivial_kind = 1;
                trivial_u16_a = idx;
            },
            .closure_zero => |cid| {
                trivial_kind = 2;
                trivial_u32 = cid;
            },
            .closure_captures => |cc| {
                trivial_kind = 3;
                trivial_u32 = cc.closure_chunk_id;
                trivial_u16_a = cc.inner_descriptors_offset;
                trivial_u16_b = cc.inner_descriptors_len;
            },
            .builtins => trivial_kind = 4,
            .literal => |v| {
                trivial_kind = 5;
                trivial_u64 = v.bits;
            },
            .attr_access => |aa| {
                trivial_kind = 6;
                trivial_u16_a = aa.upvalue_index;
                trivial_u32 = aa.name;
            },
        }
        var lambda_kind: u8 = 0;
        var lambda_bind_name: types.InternId = 0;
        switch (chunk.lambda_pattern) {
            .none => lambda_kind = 0,
            .var_pat => |id| {
                lambda_kind = 1;
                lambda_bind_name = id;
            },
            .attrs_pat => |ap| {
                lambda_kind = 2;
                lambda_bind_name = ap.bind_name;
                if (ap.has_bind) flags |= ChunkRecord.flag_lambda_has_bind;
                if (ap.ellipsis) flags |= ChunkRecord.flag_lambda_ellipsis;
            },
        }
        return .{
            .name = name,
            .local_count = chunk.local_count,
            .arity = chunk.arity,
            .strict_params = chunk.strict_params,
            .flags = flags,
            .strict_via_upvalue = chunk.scheduling.strict_via_upvalue orelse 0,
            .trivial_kind = trivial_kind,
            .lambda_kind = lambda_kind,
            .trivial_u16_a = trivial_u16_a,
            .trivial_u16_b = trivial_u16_b,
            .trivial_u32 = trivial_u32,
            .trivial_u64 = trivial_u64,
            .strict_forced_upvalues = chunk.scheduling.strictness.forced_upvalues,
            .strict_deep_upvalues = chunk.scheduling.strictness.deep_upvalues,
            .body_span_file = if (chunk.body_span) |bs| (bs.file orelse 0) else 0,
            .body_span_offset = if (chunk.body_span) |bs| bs.offset else 0,
            .body_span_len = if (chunk.body_span) |bs| bs.len else 0,
            .body_span_line = if (chunk.body_span) |bs| bs.line else 0,
            .body_span_column = if (chunk.body_span) |bs| bs.column else 0,
            .lambda_bind_name = lambda_bind_name,
            .code_off = code_off,
            .code_len = @intCast(chunk.code.len),
            .constants_len = @intCast(chunk.constants.len),
            .constants_off = constants_off,
            .function_args_off = function_args_off,
            .function_args_len = @intCast(chunk.function_args.len),
            .function_arg_pos_len = @intCast(chunk.function_arg_pos.len),
            .function_arg_pos_off = function_arg_pos_off,
            .attr_pos_off = attr_pos_off,
            .attr_pos_len = @intCast(chunk.attr_pos.len),
            .attr_names_len = @intCast(chunk.attr_names.len),
            .attr_names_off = attr_names_off,
            .capture_bytes_off = capture_bytes_off,
            .capture_bytes_len = @intCast(chunk.capture_bytes.len),
            .source_map_len = @intCast(chunk.source_map.len),
            .source_map_off = source_map_off,
        };
    }

    /// Stack-local view of chunk `id` without materializing a heap `ChunkSlot`
    /// for untouched image chunks (used by save, stats, and `baseDedupLookup`).
    pub fn chunkView(self: *const ChunkRegistry, id: ChunkId) ?Chunk {
        if (id < self.image_chunk_count) {
            return decodeRecord(&self.image_records[id], self.image_blob) catch null;
        }
        const local_id = id - self.image_chunk_count;
        if (local_id >= self.chunks.count()) return null;
        return self.chunks.get(local_id).ptr.*;
    }

    pub fn nameOfFast(self: *const ChunkRegistry, id: ChunkId) ?name_tree_mod.NameId {
        if (id < self.image_chunk_count) return self.image_records[id].name;
        const local_id = id - self.image_chunk_count;
        if (local_id >= self.chunks.count()) return null;
        return self.chunks.get(local_id).name;
    }

    pub fn imageChunkCount(self: *const ChunkRegistry) ChunkId {
        return self.image_chunk_count;
    }

    pub fn imageHeapConstChunks(self: *const ChunkRegistry) []const ChunkId {
        return self.image_heap_const_chunks;
    }

    /// Install lazily-materialized image chunks `[0, records.len)` backed by
    /// the retained `MAP_PRIVATE` image mapping. Verifies every startup chunk
    /// (`0..startup`) agrees structurally before replacing `self.chunks`.
    pub fn restoreMapped(
        self: *ChunkRegistry,
        records: []const ChunkRecord,
        blob: []const u8,
        dedup: []const BaseDedupSlot,
        heap_const_chunks: []const ChunkId,
    ) !void {
        if (self.image_chunk_count != 0) return error.ImageMismatch;
        const startup = self.chunks.count();
        if (records.len < startup) return error.ImageMismatch;
        if (dedup.len != 0 and (dedup.len < 64 or (dedup.len & (dedup.len - 1)) != 0)) return error.ImageCorrupt;

        var id: ChunkId = 0;
        while (id < startup) : (id += 1) {
            const view = try decodeRecord(&records[id], blob);
            const existing = self.chunks.get(id).ptr;
            if (!contentEql(existing, &view)) return error.ImageMismatch;
        }
        for (heap_const_chunks) |cid| if (cid >= records.len) return error.ImageCorrupt;

        const map_bytes = std.mem.alignForward(usize, records.len * @sizeOf(std.atomic.Value(?*ChunkSlot)), std.heap.page_size_min);
        const mem = std.posix.mmap(
            null,
            map_bytes,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
            -1,
            0,
        ) catch return error.OutOfMemory;
        const slot_ptr: [*]std.atomic.Value(?*ChunkSlot) = @ptrCast(@alignCast(mem.ptr));

        // Release the eager startup chunks: `0..records.len` now serve uniformly
        // through `image_slots` / `image_records`, and newly compiled chunks
        // append into `self.chunks` starting at `id = records.len`.
        id = 0;
        while (id < startup) : (id += 1) {
            const slot_ref = self.chunks.get(id);
            if (slot_ref.arena_owned) continue;
            const chunk = slot_ref.ptr;
            chunk.deinit(self.allocator);
            self.allocator.destroy(chunk);
        }
        for (self.owned_arenas.items) |*unit_arena| unit_arena.deinit();
        self.owned_arenas.deinit(self.allocator);
        self.owned_arenas = .empty;
        for (self.owned_slabs.items) |slab| slab.allocator.free(slab.bytes);
        self.owned_slabs.deinit(self.allocator);
        self.owned_slabs = .empty;
        if (self.cache_str_l2.swap(null, .acq_rel)) |ptr| {
            const slice: []std.atomic.Value(u64) = ptr[0..cache_str_l2_size];
            self.allocator.free(slice);
        }
        self.cache_str_l2_token.store(0, .monotonic);
        self.chunks.deinit(self.allocator);
        self.chunks = .empty;

        self.image_chunk_count = @intCast(records.len);
        self.image_records = records;
        self.image_blob = blob;
        self.image_slots = slot_ptr[0..records.len];
        self.image_dedup = dedup;
        self.image_dedup_mask = if (dedup.len != 0) dedup.len - 1 else 0;
        self.image_heap_const_chunks = heap_const_chunks;
    }

    fn materializeImageSlot(self: *const ChunkRegistry, id: ChunkId) *ChunkSlot {
        const mutable = @constCast(self);
        const pair = mutable.allocator.create(ImageChunkPair) catch @panic("image chunk materialize OOM");
        const rec = &self.image_records[id];
        pair.chunk = decodeRecord(rec, self.image_blob) catch @panic("corrupt image chunk record");
        pair.slot = .{
            .ptr = &pair.chunk,
            .name = rec.name,
            .trivial = pair.chunk.scheduling.trivial,
            .body_is_substantial = pair.chunk.scheduling.body_is_substantial,
            .spec_band_small = pair.chunk.scheduling.spec_band_small,
            .strict_param = pair.chunk.scheduling.strict_param,
            .strict_via_upvalue = pair.chunk.scheduling.strict_via_upvalue,
        };
        if (mutable.image_slots[id].cmpxchgStrong(null, &pair.slot, .acq_rel, .acquire)) |existing| {
            mutable.allocator.destroy(pair);
            return existing.?;
        }
        return &pair.slot;
    }

    inline fn getImageSlotMut(self: *const ChunkRegistry, id: ChunkId) *ChunkSlot {
        return self.image_slots[id].load(.acquire) orelse self.materializeImageSlot(id);
    }

    /// Chunks `[unindexed_start, unindexed_end)` were registered without
    /// dedup candidates (loaded from a heap image); they are indexed on the
    /// first deduplicated registration, since recompiling their source must
    /// find them again (nominal reuse names objects after their code).
    pub fn deferDedupIndex(self: *ChunkRegistry, start: ChunkId, end: ChunkId) void {
        if (start >= end) return;
        self.unindexed_mu.lock();
        defer self.unindexed_mu.unlock();
        const prev_end = self.unindexed_end.load(.monotonic);
        if (prev_end == 0) {
            self.unindexed_start = start;
            self.unindexed_end.store(end, .release);
        } else {
            self.unindexed_start = @min(self.unindexed_start, start);
            self.unindexed_end.store(@max(prev_end, end), .release);
        }
    }

    fn indexLoaded(self: *ChunkRegistry) !void {
        self.unindexed_mu.lock();
        defer self.unindexed_mu.unlock();
        const end = self.unindexed_end.load(.acquire);
        if (end == 0) return;
        var id = self.unindexed_start;
        while (id < end) : (id += 1) try self.indexForDedup(id);
        self.unindexed_end.store(0, .release);
    }

    /// Make already-registered chunk `id` a dedup candidate (idempotent).
    fn indexForDedup(self: *ChunkRegistry, id: ChunkId) !void {
        const ch = self.get(id) orelse return;
        const h = contentHash(ch);
        const shard = &self.dedup_shards[@as(usize, @intCast(h >> 58))];
        if (!self.solo) shard.mu.lock();
        defer if (!self.solo) shard.mu.unlock();
        const gop = try shard.map.getOrPut(self.allocator, h);
        if (!gop.found_existing) {
            gop.value_ptr.* = null;
        } else {
            var cur = gop.value_ptr.*;
            while (cur) |c| : (cur = c.next) if (c.id == id) return;
        }
        const node = try self.allocator.create(DedupCandidate);
        node.* = .{ .id = id, .next = gop.value_ptr.* };
        gop.value_ptr.* = node;
    }

    pub fn register(self: *ChunkRegistry, chunk: Chunk) !ChunkId {
        return self.registerNamed(chunk, name_tree_mod.root_name_id);
    }

    /// `register`, tagging the chunk with its qualified-name node (see
    /// `name_tree`). The compiler passes the name it built while descending.
    pub fn registerNamed(self: *ChunkRegistry, chunk: Chunk, name: name_tree_mod.NameId) !ChunkId {
        const stored = try self.allocator.create(Chunk);
        errdefer {
            stored.deinit(self.allocator);
            self.allocator.destroy(stored);
        }
        stored.* = chunk;
        // Initialize the complete slot before the registry count exposes it.
        // `chunks.append` and `chunks.appendDenseInitialized` serialize on the
        // store's own writer mutex; in solo mode the append omits the lock.
        const new_slot: ChunkSlot = .{
            .ptr = stored,
            .name = name,
            .trivial = stored.scheduling.trivial,
            .body_is_substantial = stored.scheduling.body_is_substantial,
            .spec_band_small = stored.scheduling.spec_band_small,
            .strict_param = stored.scheduling.strict_param,
            .strict_via_upvalue = stored.scheduling.strict_via_upvalue,
        };
        const local_id = if (self.solo)
            try self.chunks.appendSerial(self.allocator, new_slot)
        else
            try self.chunks.append(self.allocator, new_slot);
        return self.image_chunk_count + local_id;
    }

    pub const BatchPrepareFn = *const fn (context: *anyopaque, ids: []const ChunkId) anyerror!void;

    const BatchInitialize = struct {
        store: *Store,
        base_id: ChunkId,
        chunks: []const Chunk,
        names: []const name_tree_mod.NameId,
        ids: []ChunkId,
        stored: []*Chunk,
        prepare_context: *anyopaque,
        prepare: BatchPrepareFn,

        fn run(raw: *anyopaque, first_id: u32, len: u32) anyerror!void {
            const self: *BatchInitialize = @ptrCast(@alignCast(raw));
            std.debug.assert(len == self.chunks.len);
            for (self.ids, 0..) |*id, i|
                id.* = self.base_id + first_id + @as(u32, @intCast(i));
            try self.prepare(self.prepare_context, self.ids);
            for (self.chunks, self.names, self.stored, 0..) |chunk, name, ptr, i| {
                ptr.* = chunk;
                self.store.getMut(first_id + @as(u32, @intCast(i))).* = .{
                    .ptr = ptr,
                    .name = name,
                    .trivial = chunk.scheduling.trivial,
                    .body_is_substantial = chunk.scheduling.body_is_substantial,
                    .spec_band_small = chunk.scheduling.spec_band_small,
                    .strict_param = chunk.scheduling.strict_param,
                    .strict_via_upvalue = chunk.scheduling.strict_via_upvalue,
                };
            }
        }
    };

    /// Publish an owned compile unit as one registry operation. `chunks`,
    /// `names`, and `out_ids` are parallel. `prepare` runs while registration
    /// is excluded and after the exact ids are known, but before any slot is
    /// initialized; an error rolls the reservation back and leaves every
    /// chunk owned by the caller. Success transfers every chunk at once.
    pub fn registerNamedBatch(
        self: *ChunkRegistry,
        chunks: []const Chunk,
        names: []const name_tree_mod.NameId,
        out_ids: []ChunkId,
        context: *anyopaque,
        prepare: BatchPrepareFn,
    ) !void {
        if (chunks.len == 0 or names.len != chunks.len or out_ids.len != chunks.len)
            return error.InvalidBatch;

        const stored = try self.allocator.alloc(*Chunk, chunks.len);
        defer self.allocator.free(stored);
        var allocated: usize = 0;
        errdefer for (stored[0..allocated]) |ptr| self.allocator.destroy(ptr);
        for (stored) |*stored_ptr| {
            stored_ptr.* = try self.allocator.create(Chunk);
            allocated += 1;
        }

        var initialize: BatchInitialize = .{
            .store = &self.chunks,
            .base_id = self.image_chunk_count,
            .chunks = chunks,
            .names = names,
            .ids = out_ids,
            .stored = stored,
            .prepare_context = context,
            .prepare = prepare,
        };
        _ = try self.chunks.appendDenseInitialized(
            self.allocator,
            @intCast(chunks.len),
            &initialize,
            BatchInitialize.run,
        );
        // Stored pointers and chunk fields are registry-owned from here.
        allocated = 0;
    }

    const BatchInitializeArena = struct {
        registry: *ChunkRegistry,
        base_id: ChunkId,
        chunks: []Chunk,
        names: []const name_tree_mod.NameId,
        ids: []ChunkId,
        unit_arena: arena_mod.ArenaAllocator,
        prepare_context: *anyopaque,
        prepare: BatchPrepareFn,

        fn run(raw: *anyopaque, first_id: u32, len: u32) anyerror!void {
            const self: *BatchInitializeArena = @ptrCast(@alignCast(raw));
            std.debug.assert(len == self.chunks.len);
            for (self.ids, 0..) |*id, i|
                id.* = self.base_id + first_id + @as(u32, @intCast(i));
            try self.prepare(self.prepare_context, self.ids);
            {
                self.registry.sidecar_mu.lock();
                defer self.registry.sidecar_mu.unlock();
                try self.registry.owned_arenas.append(self.registry.allocator, self.unit_arena);
            }
            var done: u32 = 0;
            while (done < len) {
                const loc = Store.locationOf(first_id + done);
                const seg_cap = Store.segmentCap(loc.segment);
                const take = @min(len - done, seg_cap - loc.offset);
                const dst = self.registry.chunks.sliceMut(.{ .segment = loc.segment, .offset = loc.offset, .len = take });
                for (dst, self.chunks[done .. done + take], self.names[done .. done + take]) |*slot_out, *chunk, name| {
                    slot_out.* = .{
                        .ptr = chunk,
                        .name = name,
                        .trivial = chunk.scheduling.trivial,
                        .body_is_substantial = chunk.scheduling.body_is_substantial,
                        .spec_band_small = chunk.scheduling.spec_band_small,
                        .strict_param = chunk.scheduling.strict_param,
                        .arena_owned = true,
                        .strict_via_upvalue = chunk.scheduling.strict_via_upvalue,
                    };
                }
                done += take;
            }
        }
    };

    /// Publish an arena-backed compile unit in one contiguous batch without
    /// per-chunk heap allocations. On success, `unit_arena` transfers to the
    /// registry; on error, the caller retains ownership of `unit_arena`.
    pub fn registerNamedBatchArena(
        self: *ChunkRegistry,
        chunks: []Chunk,
        names: []const name_tree_mod.NameId,
        out_ids: []ChunkId,
        unit_arena: arena_mod.ArenaAllocator,
        context: *anyopaque,
        prepare: BatchPrepareFn,
    ) !void {
        if (chunks.len == 0 or names.len != chunks.len or out_ids.len != chunks.len)
            return error.InvalidBatch;

        var initialize: BatchInitializeArena = .{
            .registry = self,
            .base_id = self.image_chunk_count,
            .chunks = chunks,
            .names = names,
            .ids = out_ids,
            .unit_arena = unit_arena,
            .prepare_context = context,
            .prepare = prepare,
        };
        _ = try self.chunks.appendDenseInitialized(
            self.allocator,
            @intCast(chunks.len),
            &initialize,
            BatchInitializeArena.run,
        );
    }

    const BatchInitializeSlab = struct {
        registry: *ChunkRegistry,
        base_id: ChunkId,
        chunks: []Chunk,
        names: []const name_tree_mod.NameId,
        ids: []ChunkId,
        slab: OwnedSlab,
        prepare_context: *anyopaque,
        prepare: BatchPrepareFn,

        fn run(raw: *anyopaque, first_id: u32, len: u32) anyerror!void {
            const self: *BatchInitializeSlab = @ptrCast(@alignCast(raw));
            std.debug.assert(len == self.chunks.len);
            for (self.ids, 0..) |*id, i|
                id.* = self.base_id + first_id + @as(u32, @intCast(i));
            try self.prepare(self.prepare_context, self.ids);
            {
                self.registry.sidecar_mu.lock();
                defer self.registry.sidecar_mu.unlock();
                try self.registry.owned_slabs.append(self.registry.allocator, self.slab);
            }
            var done: u32 = 0;
            while (done < len) {
                const loc = Store.locationOf(first_id + done);
                const seg_cap = Store.segmentCap(loc.segment);
                const take = @min(len - done, seg_cap - loc.offset);
                const dst = self.registry.chunks.sliceMut(.{ .segment = loc.segment, .offset = loc.offset, .len = take });
                for (dst, self.chunks[done .. done + take], self.names[done .. done + take]) |*slot_out, *chunk, name| {
                    slot_out.* = .{
                        .ptr = chunk,
                        .name = name,
                        .trivial = chunk.scheduling.trivial,
                        .body_is_substantial = chunk.scheduling.body_is_substantial,
                        .spec_band_small = chunk.scheduling.spec_band_small,
                        .strict_param = chunk.scheduling.strict_param,
                        .arena_owned = true,
                        .strict_via_upvalue = chunk.scheduling.strict_via_upvalue,
                    };
                }
                done += take;
            }
        }
    };

    /// Publish a single-slab-backed compile unit in one contiguous batch. On
    /// success, `slab` transfers to `owned_slabs`; on error, caller still owns it.
    pub fn registerNamedBatchSlab(
        self: *ChunkRegistry,
        chunks: []Chunk,
        names: []const name_tree_mod.NameId,
        out_ids: []ChunkId,
        slab: OwnedSlab,
        context: *anyopaque,
        prepare: BatchPrepareFn,
    ) !void {
        if (chunks.len == 0 or names.len != chunks.len or out_ids.len != chunks.len)
            return error.InvalidBatch;

        var initialize: BatchInitializeSlab = .{
            .registry = self,
            .base_id = self.image_chunk_count,
            .chunks = chunks,
            .names = names,
            .ids = out_ids,
            .slab = slab,
            .prepare_context = context,
            .prepare = prepare,
        };
        _ = try self.chunks.appendDenseInitialized(
            self.allocator,
            @intCast(chunks.len),
            &initialize,
            BatchInitializeSlab.run,
        );
    }

    pub inline fn get(self: *const ChunkRegistry, id: ChunkId) ?*const Chunk {
        if (id < self.image_chunk_count) return self.getImageSlotMut(id).ptr;
        const local_id = id - self.image_chunk_count;
        if (local_id >= self.chunks.count()) return null;
        return self.chunks.get(local_id).ptr;
    }

    /// Dense-slot accessor for the hot metadata paths (see `ChunkSlot`).
    pub fn slot(self: *const ChunkRegistry, id: ChunkId) ?*const ChunkSlot {
        if (id < self.image_chunk_count) return self.getImageSlotMut(id);
        const local_id = id - self.image_chunk_count;
        if (local_id >= self.chunks.count()) return null;
        return self.chunks.get(local_id);
    }

    /// Mutable dense-slot accessor for runtime-only atomic scheduling fields
    /// (`spec_submitted`, `spec_adaptive`).
    pub fn slotMut(self: *ChunkRegistry, id: ChunkId) ?*ChunkSlot {
        if (id < self.image_chunk_count) return self.getImageSlotMut(id);
        const local_id = id - self.image_chunk_count;
        if (local_id >= self.chunks.count()) return null;
        return self.chunks.getMut(local_id);
    }

    /// Novelty test-and-set (`FIX_SPEC_NOVEL`): returns true exactly once
    /// per chunk — for the first caller ever to submit a creation-time
    /// speculation of this chunk. Test-before-swap keeps already-submitted
    /// `ChunkSlot` lines in shared MESI state across workers instead of
    /// bouncing the line with an unconditional `xchg` on every thunk creation.
    pub fn markSpecSubmitted(self: *ChunkRegistry, id: ChunkId) bool {
        const slot_ptr = self.slotMut(id) orelse return false;
        if (slot_ptr.spec_submitted.load(.monotonic) != 0) return false;
        return slot_ptr.spec_submitted.swap(1, .monotonic) == 0;
    }

    pub fn count(self: *const ChunkRegistry) u32 {
        return self.image_chunk_count + self.chunks.count();
    }

    pub const Stats = struct {
        chunks: u32,
        code_bytes: u64,
        const_count: u64,
        source_map_entries: u64,
        size_buckets: [6]u32, // <16, <64, <256, <1024, <4096, >=4096
        max_code_bytes: u32,
        /// Chunks with a non-empty strictness signature.
        with_strictness: u32,
        /// Chunks marked `speculatable` by the size heuristic.
        speculatable: u32,
        /// Chunks that are both speculatable AND have a non-empty
        /// strictness signature — the intersection that Phase B/C will
        /// be able to schedule deterministically instead of speculating.
        speculatable_with_strictness: u32,

        pub fn bucketLabel(index: usize) []const u8 {
            return switch (index) {
                0 => "<16",
                1 => "16-63",
                2 => "64-255",
                3 => "256-1023",
                4 => "1024-4095",
                5 => ">=4096",
                else => "?",
            };
        }
    };

    pub fn stats(self: *const ChunkRegistry) Stats {
        var result: Stats = .{
            .chunks = self.count(),
            .code_bytes = 0,
            .const_count = 0,
            .source_map_entries = 0,
            .size_buckets = [_]u32{0} ** 6,
            .max_code_bytes = 0,
            .with_strictness = 0,
            .speculatable = 0,
            .speculatable_with_strictness = 0,
        };
        var id: u32 = 0;
        while (id < result.chunks) : (id += 1) {
            const ch = self.chunkView(id) orelse continue;
            const len: u32 = @intCast(ch.code.len);
            result.code_bytes += len;
            result.const_count += ch.constants.len;
            result.source_map_entries += ch.source_map.len;
            if (len > result.max_code_bytes) result.max_code_bytes = len;
            const bucket: usize = if (len < 16) 0 else if (len < 64) 1 else if (len < 256) 2 else if (len < 1024) 3 else if (len < 4096) 4 else 5;
            result.size_buckets[bucket] += 1;
            const strict = ch.scheduling.strictness;
            const has_strict = (strict.forced_upvalues | strict.deep_upvalues) != 0;
            if (has_strict) result.with_strictness += 1;
            if (ch.scheduling.body_is_substantial) result.speculatable += 1;
            if (ch.scheduling.body_is_substantial and has_strict) result.speculatable_with_strictness += 1;
        }
        return result;
    }
};

test "chunk builder emits opcodes and operands into the code stream" {
    const allocator = std.testing.allocator;
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);

    try builder.writeOp(allocator, .loc_get);
    try builder.writeByte(allocator, 3);
    try builder.writeOp(allocator, .jump);
    try builder.writeU32(allocator, 10);

    var chunk = try builder.finish(allocator, 1);
    defer chunk.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 7), chunk.code.len);
    try std.testing.expectEqual(@intFromEnum(OpCode.loc_get), chunk.code[0]);
    try std.testing.expectEqual(@as(u8, 3), chunk.code[1]);
    try std.testing.expectEqual(@intFromEnum(OpCode.jump), chunk.code[2]);
    try std.testing.expectEqual(@as(u32, 10), readU32Inline(chunk.code, 3));
}

test "chunk builder patches a forward jump offset after emission" {
    const allocator = std.testing.allocator;
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);

    try builder.writeOp(allocator, .jump_false);
    const patch_at = builder.code.items.len;
    try builder.writeU32(allocator, 0); // placeholder, patched below
    try builder.writeOp(allocator, .push_null);
    try builder.writeOp(allocator, .ret);

    // Patch the placeholder now that we know how far to jump.
    const target = builder.code.items.len;
    const offset: u32 = @intCast(target - (patch_at + 4));
    std.mem.writeInt(u32, builder.code.items[patch_at..][0..4], offset, .little);

    var chunk = try builder.finish(allocator, 0);
    defer chunk.deinit(allocator);

    const decoded = readU32Inline(chunk.code, patch_at);
    try std.testing.expectEqual(offset, decoded);
    // The patched jump should land exactly at the end of the code.
    try std.testing.expectEqual(chunk.code.len, patch_at + 4 + decoded);
}

test "addConstant deduplicates exact values and reset clears its index" {
    const allocator = std.testing.allocator;
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);

    const first = try builder.addConstant(allocator, Value.int(7));
    const second = try builder.addConstant(allocator, Value.int(7));
    const distinct = try builder.addConstant(allocator, Value.int(8));

    try std.testing.expectEqual(@as(ConstIdx, 0), first);
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(@as(ConstIdx, 1), distinct);
    try std.testing.expectEqual(@as(usize, 2), builder.constants.items.len);

    builder.reset();
    const after_reset = try builder.addConstant(allocator, Value.int(7));
    try std.testing.expectEqual(@as(ConstIdx, 0), after_reset);
    try std.testing.expectEqual(@as(usize, 1), builder.constants.items.len);
}

test "emitConstant writes a constant op referencing the new pool index" {
    const allocator = std.testing.allocator;
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);

    try builder.emitConstant(allocator, Value.int(99));
    var chunk = try builder.finish(allocator, 0);
    defer chunk.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), chunk.constants.len);
    try std.testing.expectEqual(@as(i64, 99), chunk.constants[0].asInt());
    try std.testing.expectEqual(@intFromEnum(OpCode.push_const), chunk.code[0]);
    try std.testing.expectEqual(@as(u16, 0), readU16Inline(chunk.code, 1));
}

test "classifyTrivialBody recognizes a up_get_ret-only thunk body" {
    const allocator = std.testing.allocator;
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);

    try builder.writeOp(allocator, .up_get_ret);
    try builder.writeU16(allocator, 4);
    try builder.writeOp(allocator, .halt);

    // Thunk bodies have local_count == 0.
    var chunk = try builder.finish(allocator, 0);
    defer chunk.deinit(allocator);

    switch (chunk.scheduling.trivial) {
        .identity_upvalue => |idx| try std.testing.expectEqual(@as(u16, 4), idx),
        else => return error.TestUnexpectedResult,
    }
}

test "classifyTrivialBody recognizes a push_const_ret-only thunk body" {
    const allocator = std.testing.allocator;
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);

    try builder.emitConstant(allocator, Value.int(5));
    // emitConstant writes a plain `push_const` op; fuse it into
    // `push_const_ret` by hand the way the compiler's emit.zig would,
    // then append halt so the shape matches the classifier's expectation.
    builder.code.items[0] = @intFromEnum(OpCode.push_const_ret);
    try builder.writeOp(allocator, .halt);

    var chunk = try builder.finish(allocator, 0);
    defer chunk.deinit(allocator);

    switch (chunk.scheduling.trivial) {
        .literal => |v| try std.testing.expectEqual(@as(i64, 5), v.asInt()),
        else => return error.TestUnexpectedResult,
    }
}

test "classifyTrivialBody classifies a multi-instruction body as non-trivial" {
    const allocator = std.testing.allocator;
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);

    try builder.writeOp(allocator, .up_get);
    try builder.writeU16(allocator, 0);
    try builder.writeOp(allocator, .up_get);
    try builder.writeU16(allocator, 1);
    try builder.writeOp(allocator, .int_add);
    try builder.writeOp(allocator, .ret);
    try builder.writeOp(allocator, .halt);

    var chunk = try builder.finish(allocator, 0);
    defer chunk.deinit(allocator);

    try std.testing.expectEqual(TrivialBody.none, chunk.scheduling.trivial);
}

test "classifyTrivialBody never fires for chunks with locals (lambda bodies)" {
    const allocator = std.testing.allocator;
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);

    try builder.writeOp(allocator, .up_get_ret);
    try builder.writeU16(allocator, 0);
    try builder.writeOp(allocator, .halt);

    // local_count == 1 means this is a lambda body, not a thunk body,
    // so the short-circuit must not apply even though the bytes match
    // the up_get_ret shape exactly.
    var chunk = try builder.finish(allocator, 1);
    defer chunk.deinit(allocator);

    try std.testing.expectEqual(TrivialBody.none, chunk.scheduling.trivial);
}

test "chunk registry registers well-known chunks retrievable by id" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();

    const genlist_chunk = registry.get(registry.well_known.genlist_apply);
    try std.testing.expect(genlist_chunk != null);
    const mapattrs_chunk = registry.get(registry.well_known.mapattrs_apply);
    try std.testing.expect(mapattrs_chunk != null);

    // Two distinct well-known chunks must have distinct ids.
    try std.testing.expect(registry.well_known.genlist_apply != registry.well_known.mapattrs_apply);
}

test "chunk registry register/get round-trips a custom chunk" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();

    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);
    try builder.emitConstant(allocator, Value.int(123));
    try builder.writeOp(allocator, .ret);
    try builder.writeOp(allocator, .halt);
    const built = try builder.finish(allocator, 0);

    const id = try registry.register(built);
    const fetched = registry.get(id) orelse return error.TestUnexpectedResult;

    try std.testing.expectEqual(@as(usize, 1), fetched.constants.len);
    try std.testing.expectEqual(@as(i64, 123), fetched.constants[0].asInt());
}

test "chunk registry get returns null for an out-of-range id" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();

    try std.testing.expect(registry.get(std.math.maxInt(ChunkId)) == null);
}

test "chunk registry batch prepare failure publishes nothing and preserves caller ownership" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();
    const before = registry.count();
    var chunk = try buildDedupTestChunk(allocator, 17, 1);
    defer chunk.deinit(allocator);
    const chunks = [_]Chunk{chunk};
    const names = [_]name_tree_mod.NameId{name_tree_mod.root_name_id};
    var ids: [1]ChunkId = undefined;
    const Failure = struct {
        fn prepare(_: *anyopaque, _: []const ChunkId) anyerror!void {
            return error.InjectedPrepareFailure;
        }
    };
    var context: u8 = 0;
    try std.testing.expectError(
        error.InjectedPrepareFailure,
        registry.registerNamedBatch(&chunks, &names, &ids, &context, Failure.prepare),
    );
    try std.testing.expectEqual(before, registry.count());
}

test "chunk registry batch ids stay invisible until every slot is initialized" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();
    const before = registry.count();

    const chunks = [_]Chunk{try buildDedupTestChunk(allocator, 23, 1)};
    const names = [_]name_tree_mod.NameId{name_tree_mod.root_name_id};
    var ids: [1]ChunkId = undefined;
    const Gate = struct {
        entered: std.atomic.Value(u8) = .init(0),
        release: std.atomic.Value(u8) = .init(0),

        fn prepare(raw: *anyopaque, _: []const ChunkId) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.store(1, .release);
            while (self.release.load(.acquire) == 0) std.atomic.spinLoopHint();
        }
    };
    var gate: Gate = .{};
    const Batch = struct {
        registry: *ChunkRegistry,
        chunks: []const Chunk,
        names: []const name_tree_mod.NameId,
        ids: []ChunkId,
        gate: *Gate,

        fn run(self: *@This()) void {
            self.registry.registerNamedBatch(
                self.chunks,
                self.names,
                self.ids,
                self.gate,
                Gate.prepare,
            ) catch @panic("batch registration failed");
        }
    };
    var batch: Batch = .{
        .registry = &registry,
        .chunks = &chunks,
        .names = &names,
        .ids = &ids,
        .gate = &gate,
    };
    const thread = try std.Thread.spawn(.{}, Batch.run, .{&batch});
    var joined = false;
    defer if (!joined) {
        gate.release.store(1, .release);
        thread.join();
    };
    while (gate.entered.load(.acquire) == 0) std.atomic.spinLoopHint();

    try std.testing.expectEqual(before, registry.count());
    try std.testing.expect(registry.get(before) == null);

    gate.release.store(1, .release);
    thread.join();
    joined = true;
    try std.testing.expectEqual(before + 1, registry.count());
    try std.testing.expectEqual(ids[0], before);
    try std.testing.expect(registry.get(ids[0]) != null);
}

/// Small chunk for the dedup tests: `push_const <const_val>; ret; halt` with
/// a body span on `line`, so a test can vary exactly one semantic ingredient
/// (constant bits / span) at a time.
fn buildDedupTestChunk(allocator: std.mem.Allocator, const_val: i64, line: u32) !Chunk {
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);
    try builder.emitConstant(allocator, Value.int(const_val));
    try builder.writeOp(allocator, .ret);
    try builder.writeOp(allocator, .halt);
    builder.body_span = .{ .file = null, .offset = 0, .len = 5, .line = line, .column = 1 };
    return builder.finish(allocator, 0);
}

/// Same content hash for every `middle_line`, but different full structure:
/// the cheap source-map fingerprint deliberately covers only the first and
/// last lines. This exercises collision buckets without relying on a random
/// hash collision.
fn buildDedupCollisionChunk(allocator: std.mem.Allocator, middle_line: u32) !Chunk {
    var builder = try ChunkBuilder.init(allocator);
    defer builder.deinit(allocator);
    try builder.writeOp(allocator, .push_null);
    try builder.writeOp(allocator, .ret);
    try builder.writeOp(allocator, .halt);
    try builder.addSourceMapEntry(allocator, 0, 1, .{ .file = null, .offset = 0, .len = 1, .line = 1, .column = 1 });
    try builder.addSourceMapEntry(allocator, 1, 2, .{ .file = null, .offset = 1, .len = 1, .line = middle_line, .column = 1 });
    try builder.addSourceMapEntry(allocator, 2, 3, .{ .file = null, .offset = 2, .len = 1, .line = 3, .column = 1 });
    return builder.finish(allocator, 0);
}

test "chunk dedup: structurally identical registrations share one id" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();

    const first = try registry.registerDeduped(try buildDedupTestChunk(allocator, 7, 1), name_tree_mod.root_name_id);
    try std.testing.expect(!first.reused);
    try std.testing.expectEqual(first.id, first.new_id.?);

    var copy = try buildDedupTestChunk(allocator, 7, 1);
    const second = try registry.registerDeduped(copy, name_tree_mod.root_name_id);
    try std.testing.expect(second.reused);
    try std.testing.expectEqual(@as(?ChunkId, null), second.new_id);
    try std.testing.expectEqual(first.id, second.id);
    // reused=true ⇒ the registry kept the first registration; the caller
    // still owns (and must free) its own copy.
    copy.deinit(allocator);
}

test "chunk dedup: a differing constant or span is a distinct registration" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();

    const base = try registry.registerDeduped(try buildDedupTestChunk(allocator, 7, 1), name_tree_mod.root_name_id);
    const other_const = try registry.registerDeduped(try buildDedupTestChunk(allocator, 8, 1), name_tree_mod.root_name_id);
    const other_span = try registry.registerDeduped(try buildDedupTestChunk(allocator, 7, 2), name_tree_mod.root_name_id);

    try std.testing.expect(!other_const.reused);
    try std.testing.expect(!other_span.reused);
    try std.testing.expect(base.id != other_const.id);
    try std.testing.expect(base.id != other_span.id);
    try std.testing.expect(other_const.id != other_span.id);
}

test "chunk dedup: every structural variant in a hash bucket is reusable" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();
    const initial_count = registry.count();

    const first = try registry.registerDeduped(try buildDedupCollisionChunk(allocator, 10), name_tree_mod.root_name_id);
    const second = try registry.registerDeduped(try buildDedupCollisionChunk(allocator, 20), name_tree_mod.root_name_id);
    var second_copy = try buildDedupCollisionChunk(allocator, 20);
    const reused = try registry.registerDeduped(second_copy, name_tree_mod.root_name_id);
    if (reused.reused) second_copy.deinit(allocator);

    try std.testing.expect(first.id != second.id);
    try std.testing.expect(reused.reused);
    try std.testing.expectEqual(second.id, reused.id);
    try std.testing.expectEqual(initial_count + 2, registry.count());
}

test "chunk dedup: concurrent registrations converge (equal) and stay distinct (unique)" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();
    const initial_count = registry.count();

    const thread_count = 8;
    const iterations = 64;

    var equal_ids: [thread_count][iterations]ChunkId = undefined;
    var distinct_ids: [thread_count][iterations]ChunkId = undefined;

    const Worker = struct {
        fn run(reg: *ChunkRegistry, alloc: std.mem.Allocator, t_idx: usize, equal_out: []ChunkId, distinct_out: []ChunkId) void {
            for (equal_out, distinct_out, 0..) |*e, *d, i| {
                // Same content on every thread and iteration: every
                // registration must resolve to ONE converged id, whichever
                // thread's shard-map insert won the race (`registerDeduped`
                // returns the winner even for the losing racer).
                var equal = buildDedupTestChunk(alloc, 4242, 1) catch @panic("chunk build failed");
                const re = reg.registerDeduped(equal, name_tree_mod.root_name_id) catch @panic("registerDeduped failed");
                if (re.reused) equal.deinit(alloc);
                e.* = re.id;

                // Per-(thread, iteration) unique constant: never merged.
                var distinct = buildDedupTestChunk(alloc, @intCast(t_idx * 100_000 + i), 1) catch @panic("chunk build failed");
                const rd = reg.registerDeduped(distinct, name_tree_mod.root_name_id) catch @panic("registerDeduped failed");
                if (rd.reused) distinct.deinit(alloc);
                d.* = rd.id;
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ &registry, allocator, i, &equal_ids[i], &distinct_ids[i] });
    }
    for (&threads) |t| t.join();

    const converged = equal_ids[0][0];
    for (equal_ids) |row| {
        for (row) |id| try std.testing.expectEqual(converged, id);
    }

    var seen: std.AutoHashMapUnmanaged(ChunkId, void) = .empty;
    defer seen.deinit(allocator);
    for (distinct_ids) |row| {
        for (row) |id| {
            try std.testing.expect(id != converged);
            const gop = try seen.getOrPut(allocator, id);
            try std.testing.expect(!gop.found_existing);
        }
    }
    // The converged body owns one slot, not one slot plus unreferenced race
    // losers. Every other registration above is intentionally unique.
    try std.testing.expectEqual(initial_count + 1 + thread_count * iterations, registry.count());
}

test "chunk sidecars support concurrent compiler writers" {
    const allocator = std.testing.allocator;
    var registry = try ChunkRegistry.init(allocator);
    defer registry.deinit();
    registry.capture_names = true;

    const thread_count = 8;
    const iterations = 512;
    const Worker = struct {
        fn run(reg: *ChunkRegistry, t_idx: usize) void {
            for (0..iterations) |i| {
                const id: ChunkId = @intCast(t_idx * iterations + i);
                const file: types.InternId = @intCast(10_000 + id);
                const names = [_]types.InternId{ @intCast(t_idx), @intCast(i) };
                reg.recordFile(id, file) catch @panic("recordFile failed");
                reg.recordUpvalueNames(id, &names) catch @panic("recordUpvalueNames failed");
                reg.recordLocalNames(id, &names) catch @panic("recordLocalNames failed");
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &registry, i });
    }
    for (&threads) |thread| thread.join();

    for (0..thread_count) |t_idx| {
        for (0..iterations) |i| {
            const id: ChunkId = @intCast(t_idx * iterations + i);
            try std.testing.expectEqual(@as(types.InternId, @intCast(10_000 + id)), registry.fileOf(id).?);
            try std.testing.expectEqualSlices(types.InternId, &.{ @intCast(t_idx), @intCast(i) }, registry.upvalueNamesOf(id).?);
            try std.testing.expectEqualSlices(types.InternId, &.{ @intCast(t_idx), @intCast(i) }, registry.localNamesOf(id).?);
        }
    }

    // A deduped registration never invalidates a slice a reader may already
    // hold; the first diagnostic sidecar remains canonical.
    const replacement = [_]types.InternId{999};
    try registry.recordLocalNames(0, &replacement);
    try std.testing.expectEqualSlices(types.InternId, &.{ 0, 0 }, registry.localNamesOf(0).?);
}
