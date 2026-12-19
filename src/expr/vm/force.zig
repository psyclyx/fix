//! The thunk force protocol: the claim/busy/resolved/errored state machine that
//! drives lazy evaluation, plus speculative (demand-invisible) forcing,
//! collection fan-out, and the GC safepoints — the VM's hot serial path.
//! Concurrency: a demander CAS-claims a thunk and spins then enrolls as a waiter
//! on a peer-owned `.busy` one; each evaluator OS thread owns a lazily allocated
//! thunk-result memo, published for the STW collector to mark.
const std = @import("std");
const builtin = @import("builtin");
const vm_mod = @import("context.zig");
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const ObjectHeap = @import("runtime").heap.ObjectHeap;
const ObjectId = types.ObjectId;
const thunk_mod = @import("runtime").thunk;
const future_mod = @import("runtime").future;
const Thunk = thunk_mod.Thunk;
const ThunkTarget = thunk_mod.ThunkTarget;
const clock = @import("base").clock;
const observ = @import("base").observ;
const sched_mod = @import("../eval/workers/scheduler.zig");

const access = @import("access.zig");
const closures = @import("closures.zig");
const vm_trace = @import("trace.zig");
const trace_log = @import("trace_log.zig");
const BuiltinId = @import("runtime").builtins.BuiltinId;
const prof = @import("../probe.zig").prof;
const prof_census = @import("../probe.zig").prof_census;
const vm_errors = @import("errors.zig");
const prof_path = @import("../probe.zig").prof_path;
const prof_dup = @import("../probe.zig").prof_dup;
const Chunk = @import("../bytecode.zig").chunk.Chunk;
const heap_mod = @import("runtime").heap;
const gc = @import("runtime").gc;
const thunk_trace = @import("../probe.zig").thunk_trace;
const ChunkId = types.ChunkId;
const deferred_compile = @import("../compiler/deferred.zig");
const force_label = @import("force_label.zig");
const speculate = @import("force_speculate.zig");
const thread_caches = @import("thread_caches.zig");

const critical_wait_observation: observ.SpanSpec = .{
    .category = "scheduler",
    .name = "wait",
    .begin_verb = "waiting",
    .finish_verb = "waited",
    .begin_level = std.math.maxInt(u8),
    .finish_level = std.math.maxInt(u8),
};

/// Source labels for thunks live in `force_label.zig`; re-exported for worker
/// run-quantum observations.
pub const thunkLabel = force_label.thunkLabel;

/// Bounded spin a demanded fiber does on a `.busy` (helper-owned) thunk
/// before enrolling as a waiter and suspending. Short waits avoid a context
/// switch; longer waits yield the worker. See the `.busy` arm.
const busy_spin_before_enroll: u32 = 24;

/// Map a thunk body to a `prof_path` key: the body's `ChunkId` (≈ a Nix
/// source location) for bytecode/closure thunks, a per-builtin key for
/// builtin closures, a synthetic key for pass-through cells. Only
/// evaluated in `-Dprof-path` builds.
inline fn pathKey(self: *VM, target: *const ThunkTarget, kind: thunk_mod.TargetKind) u32 {
    return switch (kind) {
        .bytecode => target.bytecode.chunk_id,
        .closure => switch (target.closure.kind()) {
            .closure => if (target.closure.isFunction()) target.closure.asFunctionChunkId() else if (self.heap.getClosure(target.closure.asObjectId())) |cl| cl.chunk_id else |_| prof_path.other_key,
            .builtin_closure => if (self.heap.getBuiltinClosure(target.closure.asObjectId())) |bc| prof_path.builtin_key_base + @as(u32, bc.builtin_id) else |_| prof_path.other_key,
            .builtin => prof_path.builtin_key_base + @as(u32, target.closure.asBuiltinId()),
            else => prof_path.other_key,
        },
        .pass_through => prof_path.pass_through_key,
        .attr_access => prof_path.other_key,
        .deferred => prof_path.other_key,
        .apply1 => blk: {
            const f = target.apply1.func;
            break :blk if (f.isFunction()) f.asFunctionChunkId() else if (f.isClosure()) if (self.heap.getClosure(f.asObjectId())) |cl| cl.chunk_id else |_| prof_path.other_key else prof_path.other_key;
        },
        .apply2 => blk: {
            const f = target.apply2.func;
            break :blk if (f.isFunction()) f.asFunctionChunkId() else if (f.isClosure()) if (self.heap.getClosure(f.asObjectId())) |cl| cl.chunk_id else |_| prof_path.other_key else prof_path.other_key;
        },
    };
}

const VM = vm_mod.VM;

// ---- thunk-result memo ----
//
// This is a bounded, per-worker-thread (zero-contention) cache
// mapping (heap_token, chunk_id, ≤2 upvalues) → resolved Value. Before
// computing a freshly-claimed bytecode thunk we check it; a hit resolves
// the thunk to the cached value and skips re-running the body. Pure
// functions, so reuse is sound; the `heap_token` guard invalidates stale
// entries across Engine instances (same trick as the attr inline
// cache). The ≤2-upvalue limit keeps comparison exact and allocation-free.
const memo_size = thread_caches.memo_size;

/// GC: the thunk-result memo holds Values keyed by heap token. An
/// entry can be the momentary sole reference to a shared result, so valid
/// entries (token match) are roots. Each worker publishes its lazy cache bundle
/// into a registry the stop-the-world collector walks.
/// Register this worker's thread-local GC caches (thunk memo + attr cache)
/// so the collector can mark them. Called once per worker before it runs.
pub fn gcRegisterWorkerCaches(gpa: std.mem.Allocator, worker_id: u8) void {
    thread_caches.register(gpa, worker_id);
}

/// Remove cache pointers before a helper thread exits; its TLS storage becomes
/// invalid immediately afterward and must not remain visible to a later GC.
pub fn gcUnregisterWorkerCaches(worker_id: u8) void {
    thread_caches.unregister(worker_id);
}

/// Mark every registered worker's live memo entries. STW-only (peers parked).
pub fn gcMarkThunkMemo(tr: *gc.Tracer, heap: *const heap_mod.ObjectHeap) void {
    const Ctx = struct {
        tr: *gc.Tracer,
        heap: *const heap_mod.ObjectHeap,
        fn visit(ctx: @This(), caches: *thread_caches.Caches) void {
            if (caches.heap_token != ctx.heap.token) return;
            for (&caches.thunk_memo) |*slot| {
                if (slot.count_plus1 != 0) ctx.tr.markValue(ctx.heap, slot.value);
            }
        }
    };
    thread_caches.forEachRegistered(Ctx{ .tr = tr, .heap = heap }, Ctx.visit);
}

inline fn memoSlotIndex(chunk: u32, up0: u64, up1: u64) usize {
    var h: u64 = @as(u64, chunk) *% 0x9E3779B97F4A7C15;
    h ^= up0 *% 0xC2B2AE3D27D4EB4F;
    h ^= up1 *% 0x165667B19E3779F9;
    return @intCast((h ^ (h >> 29)) & (memo_size - 1));
}

const MemoKey = struct { chunk: u32, count: u8, up0: u64, up1: u64, idx: usize };

/// Follow already-resolved, effect-free thunks (read-only, never forces) so
/// distinct thunks that resolved to the same WHNF value share one `thunk_memo`
/// key (bisimulation-style deduplication on ≤2 upvalues).
inline fn canonicalMemoUpvalue(self: *const VM, v: Value) u64 {
    var cur = v;
    var hops: u3 = 0;
    while (cur.isThunk() and hops < 4) : (hops += 1) {
        const t = self.heap.getThunkAssumeValid(cur.asObjectId());
        cur = t.peekResolvedEffectFree() orelse break;
    }
    return cur.bits;
}

/// Build the memo key for a bytecode thunk if it's memoizable (≤2
/// upvalues), else null.
inline fn memoKeyForBytecode(self: *const VM, b: *const thunk_mod.BytecodeThunk) ?MemoKey {
    const ups = b.inlineUpvalues() orelse return null;
    const a0: u64 = if (ups.len >= 1) canonicalMemoUpvalue(self, ups[0]) else 0;
    const a1: u64 = if (ups.len >= 2) canonicalMemoUpvalue(self, ups[1]) else 0;
    return .{ .chunk = b.chunk_id, .count = @intCast(ups.len), .up0 = a0, .up1 = a1, .idx = memoSlotIndex(b.chunk_id, a0, a1) };
}

// ---- thunk management ----

// ---- GC roots for native code ----
//
// The precise collector does not scan native stacks or registers. At a
// collection safepoint every live heap value must be reachable from:
//   - the VM operand stack + frames + upvalues (bytecode ops — kept precise by
//     forcing operands *in place*; see `forceAt`/`forceTop`, never pop-then-force);
//   - the in-flight thunk force chain (`forceThunkImpl` pushes each claimed
//     thunk — roots its target closure / upvalues / attr-access base);
//   - call helpers, which root the callee and arguments for the call;
//   - `gc_roots.temporary` for native-held values not covered above.
//
// Builtin arguments and values passed directly to forcing/call helpers are
// already rooted. Use a temporary root scope only for a newly produced heap
// value held by native code across a later safepoint:
//
//        const scope = force.rootsBegin(self);
//        defer force.rootsEnd(self, scope);
//        force.rootKeep(self, produced);
//
pub const RootScope = usize;

pub inline fn rootsBegin(self: *VM) RootScope {
    return self.gc_roots.temporary.items.len;
}
pub inline fn rootsEnd(self: *VM, scope: RootScope) void {
    self.gc_roots.temporary.items.len = scope;
}
pub inline fn rootKeep(self: *VM, v: Value) void {
    // DORMANT GATE (the temp-root flavor of forceThunkImpl's force-chain
    // gate — see the soundness argument there): while collection is
    // unarmed these roots cannot be observed, so skip the append. Once
    // armed (or constrained from eval start), root the value normally.
    if (!self.heap.collection.rootActive()) return;
    const roots = &self.gc_roots.temporary;
    if (roots.items.len < roots.capacity) return roots.appendAssumeCapacity(v);
    rootKeepGrow(self, v);
}

fn forceChainGrow(self: *VM, thunk_id: ObjectId) void {
    @branchHint(.cold);
    self.gc_roots.force_chain.append(self.allocator, thunk_id) catch @panic("gc force chain oom");
}

fn rootKeepGrow(self: *VM, v: Value) void {
    @branchHint(.cold);
    self.gc_roots.temporary.append(self.allocator, v) catch @panic("gc temp root oom");
}

/// Retain a value owned by native code across a boundary that may outlive the
/// collector's dormant phase. Debugger sessions use this for values handed to
/// the UI: they can be produced before root tracking arms, then survive across
/// later console evaluations that do arm and run a collection.
pub inline fn rootKeepAcrossArming(self: *VM, v: Value) void {
    // A debugger may render or pass the same value through several facade
    // methods. Keep the session root set bounded by distinct Value handles.
    for (self.gc_roots.temporary.items) |root| {
        if (root.bits == v.bits) return;
    }
    self.gc_roots.temporary.append(self.allocator, v) catch @panic("gc persistent temp root oom");
}

pub fn forceThunk(self: *VM, thunk_val: Value) !Value {
    return forceThunkImpl(self, thunk_val, true);
}

/// Probe-only (`-Dprof-main`): is `v` a thunk that is ALREADY resolved?
/// Used by the repeat-force census to size resolved-value writeback.
pub inline fn profIsResolvedThunk(self: *VM, v: Value) bool {
    if (!v.isThunk()) return false;
    const thunk = self.heap.getThunkAssumeValid(v.asObjectId());
    return @backingInt(thunk.future.stateField(.monotonic)) == @backingInt(future_mod.FutureState.resolved);
}

pub inline fn forceValue(self: *VM, value: Value) anyerror!Value {
    const t = prof.start(.force_value);
    defer prof.end(.force_value, t);
    return forceValueImpl(self, value, true);
}

/// Speculative force: evaluate the value (resolving thunks) without
/// marking them as demanded. Used by scheduler helpers — if no real
/// caller later observes the thunk, lazy renderers will still treat it
/// as unevaluated.
pub fn forceValueSpeculative(self: *VM, value: Value) anyerror!Value {
    // Mark this VM as running speculative work for the duration of the
    // force. `makeThunk` keys off this to decide whether new thunks
    // created during evaluation should themselves be submitted for
    // speculation — they shouldn't, otherwise a single speculative task
    // can cascade into the rest of the dependency graph.
    const saved = self.speculation.active;
    const journal_start = self.effect_journal.items.len;
    const owns_journal = !saved;
    self.speculation.active = true;
    // Mirror the fiber-state flag into the per-worker-thread creation-
    // context flag so thunks created inside this speculative force (incl.
    // by nested import VMs, which never toggle `speculation.active`) are
    // tagged as spec-context. `Worker.runFiber` re-syncs it whenever a
    // different fiber resumes on this thread.
    self.heap.setSpecCtx(true);
    defer {
        if (owns_journal) self.effect_journal.shrinkRetainingCapacity(journal_start);
        self.speculation.active = saved;
        self.heap.setSpecCtx(saved);
    }
    return forceValueImpl(self, value, false);
}

pub inline fn forceValueImpl(self: *VM, value: Value, demand: bool) anyerror!Value {
    // Bounded speculation (`FIX_SIBLING` / band budget): a
    // speculative task's cascade is abandoned once it has created more
    // thunks than its budget. Checked here (not just at claimed forces)
    // because creation-heavy builtins force sub-values far more often
    // than they claim thunks. One predictable `speculation.active` branch on
    // the demand path.
    if (self.speculation.active and self.speculation.create_left != vm_mod.no_spec_budget) {
        if (specCreateExhausted(self)) return error.SpeculativeBail;
    }
    if (!value.isThunk()) {
        if (comptime prof.enabled) {
            if (demand and self.workerId() == 0) prof_census.fv_plain += 1;
        }
        return value;
    }
    // Inline the resolved-thunk fast path. The vast majority of forces
    // hit an already-resolved thunk in steady state (workers and
    // demand-driven fan-out tend to resolve hot thunks early); folding
    // the resolved-check into the caller's bytecode dispatch saves the
    // forceThunkImpl call frame on the hottest path. Everything else
    // (claimed/busy/blackhole/errored) goes through the full function.
    // `getThunkAssumeValid` skips the tagged-union dispatch — we just
    // matched on `discriminant == .thunk`, so the object slot must be
    // a `Thunk`.
    const thunk = self.heap.getThunkAssumeValid(value.asObjectId());
    const raw_state = thunk.future.loadRaw(.acquire);
    if (future_mod.stateFieldRaw(raw_state) == @backingInt(future_mod.FutureState.resolved)) {
        const real_demand = demand and !self.speculation.active;
        // One mask covers every outcome annotation a reader must honor.
        if (raw_state & (future_mod.flag_has_effects | future_mod.flag_footprint) != 0) {
            if (raw_state & future_mod.flag_footprint != 0) {
                if (self.incremental) |inc| if (inc.isSuspect(value.asObjectId()))
                    return verifyThenForce(self, value, demand);
            }
            try observeOutcomeFlags(self, value.asObjectId(), raw_state, real_demand);
        }
        if (real_demand) {
            // Discovery probe: main is the first real demander of an
            // already-resolved thunk ⇒ a helper resolved it ahead of demand.
            if (comptime prof.enabled) {
                if (self.workerId() == 0) {
                    prof_census.fv_resolved += 1;
                    if (raw_state & future_mod.flag_demanded == 0) prof_census.disc.resolved_ahead += 1;
                }
            }
            if (raw_state & future_mod.flag_demanded == 0) {
                markDemandedDispatch(self, thunk);
                if (!self.solo and self.workers.adaptiveSpeculationEnabled())
                    speculate.noteDemandedResolved(self, value.asObjectId());
            }
        }
        const r = thunk.payload.result;
        // A resolved thunk should hold WHNF, but a tail `call`/functor/builtin
        // can publish a *forwarding* thunk as its result — e.g. returning a
        // value read straight from an attr binding cell — so no caller must
        // observe a thunk where it expects WHNF (the "got thunk" bug). The
        // guard is one predictable branch, almost always not taken; the cold
        // helper follows the chain (non-inline, so this stays `inline`-safe).
        if (r.isThunk()) return try derefForwarder(self, r, real_demand);
        return r;
    }
    return forceThunkImpl(self, value, demand);
}

/// A suspect outcome (incremental revision) is verified — kept, or recomputed
/// in place — before it is read; then the force starts over.
noinline fn verifyThenForce(self: *VM, value: Value, demand: bool) anyerror!Value {
    if (try verifySuspect(self, value.asObjectId())) return forceValueImpl(self, value, demand);
    // Under verification further down this pass: read it as it stands.
    return forceThunkImpl(self, value, demand);
}

/// True when the thunk was settled (look again); false to read it as is.
pub fn verifySuspect(self: *VM, thunk_id: types.ObjectId) !bool {
    const hook = self.suspect_hook orelse @panic("incremental: suspect outcome outside a verification pass");
    return hook.verify(hook.context, self, thunk_id);
}

/// Cold half of the resolved fast path: charge the outcome's footprint
/// (incremental evaluation) and commit or propagate its effect group.
noinline fn observeOutcomeFlags(self: *VM, thunk_id: types.ObjectId, raw_state: u64, demand: bool) !void {
    if (raw_state & future_mod.flag_footprint != 0)
        incObserveResult(self, thunk_id, self.heap.getThunkAssumeValid(thunk_id).payload.result);
    if (raw_state & future_mod.flag_has_effects != 0)
        try observeEffectGroup(self, self.heap.effect_groups.of(thunk_id), demand);
}

/// Follow a chain of forwarding thunks to the WHNF at its end. Resolved links
/// can be read directly behind their state acquire; an unresolved or busy link
/// goes through the normal force protocol. In particular, a helper that reaches
/// a not-yet-published recursive binding cell parks until the constructing
/// fiber installs the binding instead of leaking that cell as a result.
/// Cold: reached only when a thunk evaluation returns another thunk.
fn derefForwarder(self: *VM, start: Value, demand: bool) anyerror!Value {
    var r = start;
    while (r.isThunk()) {
        const t = self.heap.getThunkAssumeValid(r.asObjectId());
        const raw = t.future.loadRaw(.acquire);
        if (future_mod.stateFieldRaw(raw) != @backingInt(future_mod.FutureState.resolved))
            return forceValueImpl(self, r, demand);
        if (self.incremental) |inc| if (inc.isSuspect(r.asObjectId())) return forceValueImpl(self, r, demand);
        incObserve(self, r.asObjectId());
        if (raw & future_mod.flag_has_effects != 0) try observeEffectGroup(self, self.heap.effect_groups.of(r.asObjectId()), demand and !self.speculation.active);
        if (demand and (raw & future_mod.flag_demanded == 0)) {
            markDemandedDispatch(self, t);
            if (!self.solo and self.workers.adaptiveSpeculationEnabled())
                speculate.noteDemandedResolved(self, r.asObjectId());
        }
        r = t.payload.result;
    }
    return r;
}

/// Commit or propagate a previously published effect group. Public for the
/// import-future path, which uses the same groups but is not a runtime Thunk.
pub fn observeEffectGroup(self: *VM, group_id: u32, demand: bool) !void {
    const effects = self.effects orelse return;
    if (try effects.observe(
        group_id,
        demand and !self.speculation.active,
        &self.effect_journal,
        self.allocator,
    )) self.effect_epoch +%= 1;
}

fn attachSpeculativeEffects(self: *VM, thunk: *Thunk, thunk_id: types.ObjectId, checkpoint: usize) !void {
    const effects = self.effects orelse return;
    std.debug.assert(!thunk.hasEffects());
    const group = try effects.makeGroup(self.effect_journal.items[checkpoint..]);
    if (group != 0) {
        try self.heap.effect_groups.set(self.heap.allocator, thunk_id, group);
        thunk.markHasEffects();
    }
}

pub fn forceDeep(self: *VM, value: Value) !void {
    var seen: SeenDeepSet = .empty;
    defer seen.deinit(self.allocator);
    try forceDeepInner(self, value, &seen);
}

pub const SeenDeepKind = enum { list, attrs };
pub const SeenDeepSet = std.AutoHashMapUnmanaged(u64, void);

/// Like `forceDeep`, but reports `[i/N]` over the TOP-LEVEL members (a list's
/// elements / an attrset's entries) on the active render node. Used only by the
/// strict top-level render (`Engine.forceDeep`) — plain `forceDeep` stays
/// count-free so builtin deep-forces (seq/deepSeq) don't hijack the counter.
/// The count is on the outermost fan-out only; nested forces recurse via the
/// uncounted `forceDeepInner`.
pub fn forceDeepCounted(self: *VM, value: Value) !void {
    var seen: SeenDeepSet = .empty;
    defer seen.deinit(self.allocator);
    const forced = try forceValue(self, value);
    switch (forced.kind()) {
        .list, .attrs => {},
        else => return, // scalar result: nothing to fan out / count
    }
    const gc_roots = rootsBegin(self);
    defer rootsEnd(self, gc_roots);
    rootKeep(self, forced);
    const id = forced.asObjectId();
    if (forced.kind() == .list) {
        if (!try enterDeep(self, .list, id, &seen)) return;
        const items = try self.heap.getList(id);
        forceListAccelerate(self, id, items);
        for (items) |item| {
            try forceDeepInner(self, item, &seen);
        }
    } else {
        if (!try enterDeep(self, .attrs, id, &seen)) return;
        const entries = try self.heap.materializeAttrs(id);
        forceAttrsAccelerate(self, id, entries.values);
        for (entries.values) |entry_value| {
            try forceDeepInner(self, entry_value, &seen);
        }
    }
}

pub fn forceDeepInner(self: *VM, value: Value, seen: *SeenDeepSet) anyerror!void {
    const forced = try forceValue(self, value);
    switch (forced.kind()) {
        .list, .attrs => {
            // GC: root the container across the recursive element forces — we
            // hold it only as a Zig local (`forced`) + a raw store slice, which
            // no precise root covers, and the deep recursion forces mid-walk.
            const gc_roots = rootsBegin(self);
            defer rootsEnd(self, gc_roots);
            rootKeep(self, forced);
            const id = forced.asObjectId();
            if (forced.kind() == .list) {
                if (!try enterDeep(self, .list, id, seen)) return;
                // NON-MOVING GC: `rootKeep` keeps the list live, and ranges
                // remain stable while their owner is rooted.
                const items = try self.heap.getList(id);
                forceListAccelerate(self, id, items);
                for (items) |item| try forceDeepInner(self, item, seen);
            } else {
                if (!try enterDeep(self, .attrs, id, seen)) return;
                const entries = try self.heap.materializeAttrs(id);
                forceAttrsAccelerate(self, id, entries.values);
                for (entries.values) |entry_value| try forceDeepInner(self, entry_value, seen);
            }
        },
        else => {},
    }
}

/// Demand-driven fan-out: urgently queue each thunk-typed item from a
/// list (or attrset) for forcing by helpers. The caller is about to
/// walk every item itself, so this is guaranteed work, not speculation
/// — whoever loses the race sees `.already_resolved` and proceeds.
///
/// Public because builtins that strictly walk a list (concatStringsSep,
/// concatLists, foldl', concatMap, filter, sort, etc.) get the same
/// benefit as forceDeep — main is about to touch every item, so getting
/// helpers started early is free.
/// Avoid scheduling very small walks.
const fan_out_min_items: usize = 4;

/// Items-per-batch when submitting `force_list_range` /
/// `force_attrs_range` tasks. The scheduler queue is sized in tasks,
/// not items, so batching also lets a fixed-cap queue describe much
/// more pending work.
///
/// Keep tasks coarse enough to limit queue traffic while retaining fan-out.
const fan_out_batch_items: u8 = 16;

/// Adaptive batch size for shallow demand-driven fan-out: aim for at least
/// `2 * worker_count` tasks so medium collections of heavy thunks (e.g. 16-40
/// NixOS system evaluations or top-level hydra jobs) spread across every
/// worker instead of serializing up to 16 heavy items inside one fiber, while
/// clamping large collections to `fan_out_batch_items` to bound queue traffic.
fn fanOutBatchCap(len: usize, worker_count: u8) usize {
    const target_batches = @as(usize, @max(worker_count, 1)) * 2;
    return @min(@as(usize, fan_out_batch_items), @max(@as(usize, 1), len / target_batches));
}

/// True when handing `value` to a helper can do any work: a thunk still
/// unresolved. Racy-benign monotonic read — a resolve racing the check at
/// worst skips a batch the caller's own walk resolves anyway, or submits
/// a batch that no-ops.
inline fn fanOutWorthy(self: *VM, value: Value) bool {
    if (!value.isThunk()) return false;
    return self.heap.getThunkAssumeValid(value.asObjectId()).future.stateField(.monotonic) == .unresolved;
}

pub fn fanOutListShallow(self: *VM, list_id: ObjectId, items: []const Value) void {
    // Allow helpers running speculative tasks to fan out further list
    // work too. Module-import trees in lib.evalModules are recursive
    // (`collectStructuredModules` walks `module.imports` for each
    // imported module), and the only way helpers can get at the
    // second-level imports is if the first-level helper queues them.
    // The cascade is naturally bounded by list sizes and the
    // scheduler's urgent-queue cap.
    if (items.len < fan_out_min_items) return;
    const demand = self.allowDemandFanout();
    const wid = self.workerId();
    const batch_cap = fanOutBatchCap(items.len, self.workers.workerCount());
    var offset: u32 = 0;
    while (offset < items.len) {
        const remaining = items.len - offset;
        const this_len: u8 = @intCast(@min(batch_cap, remaining));
        // A batch with nothing to force (plain values, or thunks already
        // resolved) is pure queue/wake/steal freight — skip it. The scan
        // touches memory the caller's own strict walk is about to read.
        const batch = items[offset..][0..this_len];
        const live = for (batch) |item| {
            if (fanOutWorthy(self, item)) break true;
        } else false;
        if (!live) {
            offset += this_len;
            continue;
        }
        if (!self.workers.submitUrgentListRange(list_id, offset, this_len, wid, demand)) break;
        offset += this_len;
    }
}

/// Adaptive-batch shallow fan-out for newly constructed work-thunk lists
/// (`concatMap`, `filter`). Smaller batches on medium lists (2..16 items)
/// saturate all cores across recursive tree walks without waiting for huge
/// slices.
pub fn forceListWorkAccelerate(self: *VM, list_id: ObjectId, items: []const Value) void {
    if (self.solo or items.len < fan_out_min_items) return;
    const demand = self.allowDemandFanout();
    const wid = self.workerId();
    const batch_cap = fanOutBatchCap(items.len, self.workers.workerCount());
    var offset: u32 = 0;
    while (offset < items.len) {
        const remaining = items.len - offset;
        const this_len: u8 = @intCast(@min(batch_cap, remaining));
        if (!self.workers.submitUrgentListRange(list_id, offset, this_len, wid, demand)) break;
        offset += this_len;
    }
}

pub fn fanOutAttrsShallow(self: *VM, attrs_id: ObjectId, entries: []const Value) void {
    // Symmetric with `fanOutListShallow`: speculative helpers may
    // cascade attr traversal further. NixOS module evaluation walks
    // attrsets at every level (option merging via `mapAttrs`, the
    // module config tree itself) and the cascade is what lets
    // independent contributions parallelise.
    if (entries.len < fan_out_min_items) return;
    const demand = self.allowDemandFanout();
    const wid = self.workerId();
    // Attrs are positional heap slices, so the list range task shape also
    // amortizes queue and wake overhead here.
    const batch_cap = fanOutBatchCap(entries.len, self.workers.workerCount());
    var offset: u32 = 0;
    while (offset < entries.len) {
        const remaining = entries.len - offset;
        const this_len: u8 = @intCast(@min(batch_cap, remaining));
        // Same zero-work batch gate as `fanOutListShallow`.
        const batch = entries[offset..][0..this_len];
        const live = for (batch) |entry_value| {
            if (fanOutWorthy(self, entry_value)) break true;
        } else false;
        if (!live) {
            offset += this_len;
            continue;
        }
        if (!self.workers.submitUrgentAttrsRange(attrs_id, offset, this_len, wid, demand)) break;
        offset += this_len;
    }
}

// ---- Strict-collection-force acceleration (eager fan-out) ----

/// Accelerate a strict list walk by eagerly fanning the elements out to idle
/// helpers (`fanOutListShallow`). Drop-in at demand-safe strict sites — the
/// caller's own loop stays the authoritative demand walk, so this only
/// pre-forces; a helper that loses the race sees `.already_resolved`.
pub inline fn forceListAccelerate(self: *VM, list_id: ObjectId, items: []const Value) void {
    if (comptime prof.enabled) {
        if (self.executionContextConst().is_demand and self.workerId() == 0)
            prof_census.recordStrictWalk(&prof_census.list_walks, items.len, fan_out_min_items);
    }
    // Solo: no helper can ever drain the fan-out; every submit would be
    // rejected per batch. One predictable branch spares the whole loop.
    if (self.solo) return;
    fanOutListShallow(self, list_id, items);
}

/// Attrset analogue of `forceListAccelerate` — the strict attrset walks
/// (`attrValues`/`filter`/`mapAttrsToList`/forceDeep-attrs) are where the
/// module-system option-merge work lives, so this exposes independent entries
/// to idle workers.
pub inline fn forceAttrsAccelerate(self: *VM, attrs_id: ObjectId, entries: []const Value) void {
    if (comptime prof.enabled) {
        if (self.executionContextConst().is_demand and self.workerId() == 0)
            prof_census.recordStrictWalk(&prof_census.attrs_walks, entries.len, fan_out_min_items);
    }
    if (self.solo) return; // see forceListAccelerate
    fanOutAttrsShallow(self, attrs_id, entries);
}

const coerce_min_items: usize = 2;
const coerce_batch_items: u8 = 8;

/// True when a coercion walk (`builtins.toJSON`, `derivationStrict`) can do
/// real work on `value`: an unresolved thunk, a resolved thunk pointing at a
/// container/forwarder, or an already-WHNF list/attrset whose children may
/// still hold thunks. Plain scalars (strings, ints, bools, nulls) are skipped
/// so scalar lists/attrsets submit zero tasks.
inline fn coerceWorthy(self: *VM, value: Value) bool {
    if (value.isList() or value.isAttrs()) return true;
    if (!value.isThunk()) return false;
    if (self.incremental != null) return true;
    const th = self.heap.getThunkAssumeValid(value.asObjectId());
    const st = th.future.stateField(.acquire);
    if (st == .unresolved) return true;
    if (st == .resolved) {
        const r = th.payload.result;
        return r.isList() or r.isAttrs() or r.isThunk();
    }
    return false;
}

pub fn fanOutListCoerce(self: *VM, list_id: ObjectId, items: []const Value) void {
    if (items.len < coerce_min_items) return;
    const demand = self.allowDemandFanout();
    const wid = self.workerId();
    const batch_cap: usize = @min(@as(usize, 255), @max(@as(usize, coerce_batch_items), items.len / 512));
    var offset: u32 = 0;
    while (offset < items.len) {
        const remaining = items.len - offset;
        const this_len: u8 = @intCast(@min(batch_cap, remaining));
        const batch = items[offset..][0..this_len];
        const live = for (batch) |item| {
            if (coerceWorthy(self, item)) break true;
        } else false;
        if (!live) {
            offset += this_len;
            continue;
        }
        if (!self.workers.submitUrgentListCoerce(list_id, offset, this_len, wid, demand)) break;
        offset += this_len;
    }
}

pub fn fanOutAttrsCoerce(self: *VM, attrs_id: ObjectId, entries: []const Value) void {
    if (entries.len < coerce_min_items) return;
    const demand = self.allowDemandFanout();
    const wid = self.workerId();
    const batch_cap: usize = @min(@as(usize, 255), @max(@as(usize, coerce_batch_items), entries.len / 512));
    var offset: u32 = 0;
    while (offset < entries.len) {
        const remaining = entries.len - offset;
        const this_len: u8 = @intCast(@min(batch_cap, remaining));
        const batch = entries[offset..][0..this_len];
        const live = for (batch) |entry_value| {
            if (coerceWorthy(self, entry_value)) break true;
        } else false;
        if (!live) {
            offset += this_len;
            continue;
        }
        if (!self.workers.submitUrgentAttrsCoerce(attrs_id, offset, this_len, wid, demand)) break;
        offset += this_len;
    }
}

/// True when `listToAttrs` can still do work on `value`: an unresolved item
/// thunk, a resolved item thunk holding an attrset with an unresolved `.name`,
/// or a WHNF attrset whose `.name` field is an unresolved thunk.
inline fn attrsNameWorthy(self: *VM, value: Value, name_id: types.InternId) bool {
    var cur = value;
    if (cur.isThunk()) {
        if (self.incremental != null) return true;
        const th = self.heap.getThunkAssumeValid(cur.asObjectId());
        const st = th.future.stateField(.acquire);
        if (st == .unresolved) return true;
        if (st != .resolved) return false;
        cur = th.payload.result;
        if (cur.isThunk()) return true;
    }
    if (!cur.isAttrs()) return false;
    const name_val = (self.heap.getAttrValueOpt(cur.asObjectId(), name_id) catch null) orelse return false;
    return fanOutWorthy(self, name_val);
}

pub fn fanOutListAttrsName(self: *VM, list_id: ObjectId, items: []const Value) void {
    if (items.len < fan_out_min_items) return;
    const name_id = self.intern.wellKnown(.name) catch return;
    const demand = self.allowDemandFanout();
    const wid = self.workerId();
    const batch_cap: usize = @min(@as(usize, fan_out_batch_items), @max(@as(usize, 4), items.len / 64));
    var offset: u32 = 0;
    while (offset < items.len) {
        const remaining = items.len - offset;
        const this_len: u8 = @intCast(@min(batch_cap, remaining));
        const batch = items[offset..][0..this_len];
        const live = for (batch) |item| {
            if (attrsNameWorthy(self, item, name_id)) break true;
        } else false;
        if (!live) {
            offset += this_len;
            continue;
        }
        if (!self.workers.submitUrgentListAttrsName(list_id, offset, this_len, wid, demand)) break;
        offset += this_len;
    }
}

/// Demand-driven fan-out for `builtins.listToAttrs`: forces each list element
/// and its `.name` attribute in parallel while leaving `.value` strictly lazy.
pub inline fn forceListAttrsNameAccelerate(self: *VM, list_id: ObjectId, items: []const Value) void {
    if (self.solo) return;
    fanOutListAttrsName(self, list_id, items);
}

/// Deep coercion-shaped fan-out for `builtins.toJSON` and `derivationStrict`:
/// helpers force each element and recurse into nested lists and plain
/// attrsets (coercing derivation attrsets via `outPath` only, never walking
/// `all`/`out` cycles).
pub inline fn forceListCoerceAccelerate(self: *VM, list_id: ObjectId, items: []const Value) void {
    if (self.solo) return;
    fanOutListCoerce(self, list_id, items);
}

pub inline fn forceAttrsCoerceAccelerate(self: *VM, attrs_id: ObjectId, entries: []const Value) void {
    if (self.solo) return;
    fanOutAttrsCoerce(self, attrs_id, entries);
}

pub fn enterDeep(self: *VM, kind: SeenDeepKind, id: ObjectId, seen: *SeenDeepSet) !bool {
    const key = (@as(u64, @backingInt(kind)) << 32) | @as(u64, id);
    return !(try seen.getOrPut(self.allocator, key)).found_existing;
}

pub fn forceThunkFallible(self: *VM, thunk_val: Value) anyerror!Value {
    return forceThunkImpl(self, thunk_val, true);
}

/// True when an in-flight speculative computation should abandon itself:
/// we're on the speculative path and the demanded result is already in
/// hand. Builtins with large internal loops (genList/map/...) poll this
/// periodically and `return error.SpeculativeBail` so a single huge,
/// never-demanded body can't run an allocation loop to completion. Off the
/// demand path entirely (`speculation.active` short-circuits).
pub inline fn specBailRequested(self: *VM) bool {
    if (!self.speculation.active or self.speculation.allow_verify) return false;
    if (self.workers.backgroundSuppressed() or self.workers.noFanout() or self.speculation.claim_budget == 0) return true;
    return self.speculation.create_left != vm_mod.no_spec_budget and specCreateExhausted(self);
}

/// Settle the fiber-accurate creation budget and report exhaustion. Only
/// call with a bounded `speculation.create_left`. Meters creations as
/// deltas of the per-worker `thunks_created` counter since the last
/// settle/re-base on the SAME worker; a check that observes a worker
/// change before `Worker.runFiber`'s resume re-base ran (defensive — the
/// re-base runs before the fiber body resumes) re-bases instead of
/// bailing, so neither migration nor unrelated fibers interleaving on
/// this worker can burn the task's budget (see `VM.speculation.create_left`).
pub inline fn specCreateExhausted(self: *VM) bool {
    const wid = self.workerId();
    const now = self.heap.currentLocal().thunks_created;
    if (wid != self.speculation.create_worker) {
        self.speculation.create_worker = wid;
        self.speculation.create_snapshot = now;
        return self.speculation.create_left == 0;
    }
    const delta = now - self.speculation.create_snapshot;
    self.speculation.create_snapshot = now;
    if (delta >= self.speculation.create_left) {
        self.speculation.create_left = 0;
        return true;
    }
    self.speculation.create_left -= delta;
    return false;
}

/// Arm the creation budget on `vm` for a speculative task starting now:
/// Sets `speculation.create_left` and rebases to the current worker's
/// creation counter.
pub inline fn specCreateArm(self: *VM, budget: u64) void {
    self.speculation.create_left = budget;
    self.speculation.create_snapshot = self.heap.currentLocal().thunks_created;
    self.speculation.create_worker = self.workerId();
}

/// Force the operand at stack depth `depth` (0 = top) IN PLACE: force it
/// while it stays in its stack slot, write the forced value back, and
/// return it. This is the GC-safe replacement for `forceValue(pop())` —
/// the value never leaves the operand stack, so it (and everything it
/// reaches) is a precise root across the force, and remains rooted for the
/// rest of the op. Callers pop only once they're done with all operands.
/// Use this instead of pop-then-force anywhere an op forces a stack operand.
pub inline fn forceAt(self: *VM, depth: u32) anyerror!Value {
    const idx = self.sp - 1 - depth;
    const v = try forceValue(self, self.stack[idx]);
    self.stack[idx] = v;
    return v;
}

/// Force the top operand in place (see `forceAt`).
pub inline fn forceTop(self: *VM) anyerror!Value {
    return forceAt(self, 0);
}

// GC native-builtin call depth now lives on the VM (`VM.native_depth`), NOT a
// threadlocal: a fiber can yield mid-builtin and resume on a DIFFERENT OS
// thread, which would drift a per-thread counter (a builtin's `+1` and its
// `defer -1` landing on different threads). The VM travels with the fiber, so
// `self.native_depth` is fiber-local by construction. Imports evaluate on a
// fresh nested VM that inherits the caller's depth (depth-transparency — see
// `Engine.evaluateSource`), so a top-level import still collects (depth 0)
// while an import nested inside a builtin stays gated at that builtin's depth.

/// Demand-sibling prefetch (`FIX_SIBLING`) member admission: skip
/// members whose speculative force is known to wander into unbounded
/// package evaluation. The sweep-log diagnosis showed the RSS blowups
/// come from sweeping DERIVATION attrsets — their members are
/// `derivationLazyAttr` builtin closures, the one builtin the creation-
/// time speculation policy also refuses (forcing one recursively
/// evaluates arbitrary package inputs). Racy-benign union read, same as
/// the thunk may resolve concurrently; a torn read at
/// worst misclassifies, the claim CAS inside the force is authoritative.
pub fn sweepMemberAdmissible(self: *VM, thunk_id: ObjectId) bool {
    const th = self.heap.getThunkAssumeValid(thunk_id);
    if (@backingInt(th.future.stateField(.monotonic)) != @backingInt(future_mod.FutureState.unresolved)) return false;
    switch (th.targetKind()) {
        .closure => {
            // Racy union read (see `Thunk.targetLeadingRacy`): a concurrent
            // resolve can flip the payload to `.result` after the state load
            // above. Reinterpret the raw storage so safe builds don't panic on
            // the torn arm; a torn Value is bounds-guarded by
            // `getBuiltinClosure` below.
            const cv = th.targetLeadingRacy(Value);
            if (cv.isBuiltinClosure()) {
                const bc = self.heap.getBuiltinClosure(cv.asObjectId()) catch return false;
                if (@as(BuiltinId, @fromBackingInt(@intCast(bc.builtin_id))) == .derivationLazyAttr) return false;
            }
            return true;
        },
        else => return true,
    }
}

/// Monotonic microseconds for diagnosis log lines (same clock domain as
/// `probe/timeline.zig`); 0 off-linux.
pub fn diagNowUs() u64 {
    return clock.monotonicUs();
}

/// Claim dispatch: the solo (plain load/store) protocol at `--workers=1`,
/// the atomic CAS one otherwise. `VM.solo` is fixed at construction, so
/// this is a single predictable branch on the claim path at w>1.
inline fn tryForceDispatch(self: *VM, thunk: *Thunk) thunk_mod.ForceOutcome {
    return if (self.solo)
        thunk.tryForceSolo(self.executionContextConst().claimer_id)
    else
        thunk.tryForce(self.executionContextConst().claimer_id);
}

/// Resolve dispatch, symmetric with `tryForceDispatch` (the solo publish
/// skips atomic RMWs, and both fold `flag_demanded` into the same word write).
/// Failure paths (`reset`/`markErrored`) stay on the atomic variants — cold,
/// and plain + atomic accesses on one thread are ordered by program order.
inline fn resolveDispatch(self: *VM, thunk: *Thunk, value: Value, demanded: bool) void {
    if (self.solo) thunk.resolveSoloDemanded(value, demanded) else thunk.resolveDemanded(value, demanded);
}

inline fn markDemandedDispatch(self: *VM, thunk: *Thunk) void {
    if (self.solo) thunk.markDemandedSolo() else thunk.markDemanded();
}

// --- incremental evaluation (runtime/incremental.zig) ----------------------

/// Reading a resolved (or errored) thunk's outcome makes the current
/// computation depend on everything that thunk read.
pub inline fn incObserve(self: *VM, thunk_id: types.ObjectId) void {
    const inc = self.incremental orelse return;
    const fp = inc.footprint(thunk_id);
    if (fp == 0) return;
    self.heap.incAcc().* |= fp;
    // Only outcomes that read a mutable input can ever change: edges to
    // anything else would never be red.
    self.heap.incRecord(incremental_rt.thunkEdge(thunk_id, inc.gens[thunk_id]));
}

inline fn incNoteLastForcedAttrs(self: *VM, attrs_id: types.ObjectId, thunk_id: types.ObjectId, edge_pos: usize) void {
    if (self.frames_len == 0) return;
    const f = &self.frames[self.frames_len - 1];
    self.heap.incNaming().last_forced_attrs = .{
        .attrs_id = attrs_id,
        .thunk_id = thunk_id,
        .edge_pos = @intCast(edge_pos),
        .frame_depth = @intCast(self.frames_len),
        .call_depth = f.call_depth,
        .chunk_id = f.chunk_id,
        .native_depth = self.native_depth,
    };
}

/// Like `incObserve`, also noting when the observed thunk resolved directly to
/// an attrset so an immediately-following `hasAttr`/`or`/`getAttr` op can
/// refine the recorded edge into a key-projected dependency.
inline fn incObserveResult(self: *VM, thunk_id: types.ObjectId, result: Value) void {
    const inc = self.incremental orelse return;
    const fp = inc.footprint(thunk_id);
    if (fp == 0) return;
    self.heap.incAcc().* |= fp;
    const edges = self.heap.incEdges();
    const edge = incremental_rt.thunkEdge(thunk_id, inc.gens[thunk_id]);
    const naming = self.heap.incNaming();
    if (!result.isAttrs()) {
        if (naming.last_dedup_edge) |prev| {
            if (prev == edge and edges.items.len > 0 and edges.items[edges.items.len - 1] == edge) return;
        }
        naming.last_dedup_edge = edge;
    } else {
        naming.last_dedup_edge = null;
    }
    const edge_pos = edges.items.len;
    edges.append(self.heap.allocator, edge) catch @panic("incremental: dependency buffer exhausted");
    if (result.isAttrs()) incNoteLastForcedAttrs(self, result.asObjectId(), thunk_id, edge_pos);
}

const incremental_rt = @import("runtime").incremental;

/// One claimed thunk body's footprint scope. The accumulator lives in the
/// running fiber (installed by `Worker.runFiber`), so the pointer stays valid
/// across a park and a migration to another worker.
const IncFrame = struct {
    acc: *@import("runtime").incremental.Footprint,
    outer: @import("runtime").incremental.Footprint,
    revision: u64,
    edges: *std.ArrayListUnmanaged(incremental_rt.Edge),
    edges_start: usize,
    thunk_id: types.ObjectId,
    inc: *incremental_rt.Tables,
    allocator: std.mem.Allocator,
    /// The thunk's footprint before the body ran (its birth, or its last).
    birth: @import("runtime").incremental.Footprint,
    /// The body names what it creates after the thunk (nominal reuse).
    naming: *incremental_rt.Naming,
    outer_naming: incremental_rt.Naming,

    inline fn enter(self: *VM, thunk: *const Thunk, thunk_id: types.ObjectId) ?IncFrame {
        const inc = self.incremental orelse return null;
        const acc = self.heap.incAcc();
        const edges = self.heap.incEdges();
        const naming = self.heap.incNaming();
        const outer_naming = naming.*;
        naming.* = incremental_rt.Naming.scoped(inc.names[thunk_id], !self.speculation.active or self.speculation.allow_verify);
        const frame: IncFrame = .{
            .birth = inc.footprints[thunk_id],
            .naming = naming,
            .outer_naming = outer_naming,
            .acc = acc,
            .outer = acc.*,
            .revision = inc.revision.load(.acquire),
            .edges = edges,
            .edges_start = edges.items.len,
            .thunk_id = thunk_id,
            .inc = inc,
            .allocator = self.heap.allocator,
        };
        // A body's footprint is what *it* reads, plus what its creator had
        // read when it created the thunk (`ObjectHeap.noteNamedThunk`), so
        // that its readers record an edge to it and see an in-place update;
        // a re-armed thunk keeps its last footprint (docs/incremental.md).
        // The accumulator starts empty, though: what the body creates is born
        // with what the body read, not with its own birth (that would charge
        // every descendant with the first creator's reads).
        acc.* = 0;
        // Copy the target before the payload union flips to the result, in
        // case the outcome must stay re-armable (`incPublish`).
        inc.saved[thunk_id] = .{ .target = thunk.payload.target };
        return frame;
    }

    /// Pop this body's edges and charge the enclosing computation with
    /// having read this thunk (only an outcome that read a mutable input can
    /// change, so only then is the edge worth keeping).
    inline fn leave(frame: IncFrame, self: *VM, result: ?Value) void {
        frame.naming.* = frame.outer_naming;
        frame.naming.last_forced_attrs.attrs_id = std.math.maxInt(ObjectId);
        const own = frame.acc.* | frame.birth;
        frame.acc.* = own | frame.outer;
        frame.edges.items.len = frame.edges_start;
        if (own != 0) {
            const edge_pos = frame.edges.items.len;
            const edge = incremental_rt.thunkEdge(frame.thunk_id, frame.inc.gens[frame.thunk_id]);
            frame.edges.append(frame.allocator, edge) catch @panic("incremental: dependency buffer exhausted");
            if (result) |r| if (r.isAttrs()) incNoteLastForcedAttrs(self, r.asObjectId(), frame.thunk_id, edge_pos);
        }
    }
};

const IncPublish = enum {
    /// Publish and release the target's captures as usual.
    release,
    /// Publish, keeping the target (and the capture range it owns) so a
    /// revision can re-arm it.
    retain,
    /// The body was claimed before a revision that ran while it was parked;
    /// it may have read pre-revision state. Do not publish: reset it.
    straddled,
};

/// At publication of a claimed body's outcome: record its footprint and
/// decide what publication keeps (see `IncPublish`).
/// A deterministic failure always keeps its target: its failure record lives
/// outside the heap, so a heap image re-arms errored thunks instead of
/// carrying the record (image.zig).
inline fn incPublish(self: *VM, frame: ?IncFrame, thunk: *Thunk, thunk_id: types.ObjectId, errored: bool) IncPublish {
    const f = frame orelse return .release;
    const inc = self.incremental.?;
    if (inc.revision.load(.acquire) != f.revision) return .straddled;
    const fp = f.acc.* | f.birth;
    inc.setFootprint(thunk_id, fp);
    inc.levels[thunk_id] = inc.levelOf(f.edges.items[f.edges_start..]);
    inc.setEdges(self.heap.allocator, thunk_id, f.edges.items[f.edges_start..], self.heap.incEdgeTlab()) catch @panic("incremental: edge store exhausted");
    if (inc.suspect_mask.load(.monotonic) != 0) inc.markSettled(self.heap.allocator, thunk_id);
    if (fp == 0 and !errored and !thunk.hasEffects()) return .release;
    inc.saved[thunk_id].checkKind(thunk.targetKind());
    inc.saved[thunk_id].valid = true;
    if (fp != 0) thunk.markHasFootprint();
    return .retain;
}

pub fn forceThunkImpl(self: *VM, thunk_val: Value, demand: bool) anyerror!Value {
    pollForCollection(self, thunk_val, demand);
    const t = prof.start(.force_thunk_slow);
    defer prof.end(.force_thunk_slow, t);
    const thunk_id = thunk_val.asObjectId();
    const thunk = self.heap.getThunkAssumeValid(thunk_id);
    const real_demand = demand and !self.speculation.active;

    while (true) {
        switch (tryForceDispatch(self, thunk)) {
            .already_resolved => |v| {
                if (self.incremental) |inc| {
                    if (inc.isSuspect(thunk_id)) if (try verifySuspect(self, thunk_id)) continue;
                    incObserveResult(self, thunk_id, v);
                }
                if (thunk.hasEffects()) try observeEffectGroup(self, self.heap.effect_groups.of(thunk_id), real_demand);
                if (real_demand) {
                    const was_undemanded = !self.solo and self.workers.adaptiveSpeculationEnabled() and !thunk.isDemanded();
                    markDemandedDispatch(self, thunk);
                    if (was_undemanded) speculate.noteDemandedResolved(self, thunk_id);
                }
                return if (v.isThunk()) try derefForwarder(self, v, real_demand) else v;
            },
            .blackhole => {
                recordBlackhole(self, thunk_id);
                return error.RecursiveThunk;
            },
            .errored => |failure| {
                if (self.incremental) |inc| if (inc.isSuspect(thunk_id)) {
                    if (try verifySuspect(self, thunk_id)) continue;
                };
                incObserve(self, thunk_id);
                if (thunk.hasEffects()) try observeEffectGroup(self, self.heap.effect_groups.of(thunk_id), real_demand);
                if (real_demand) markDemandedDispatch(self, thunk);
                self.executionContext().install(failure);
                if (real_demand)
                    vm_errors.captureDemandErrorTrace(self, failure.err()) catch {};
                return failure.err();
            },
            .claimed => return forceClaimedThunk(self, thunk, thunk_id, real_demand),
            .busy => switch (waitForBusyThunk(self, thunk, thunk_id, real_demand)) {
                .retry => continue,
                // The wait closed a cross-fiber dependency cycle: the same
                // infinite recursion `.blackhole` reports within one fiber.
                .cycle => {
                    recordBlackhole(self, thunk_id);
                    return error.RecursiveThunk;
                },
            },
        }
    }
}

/// Evaluate and publish a thunk after this fiber has won its claim. Keeping the
/// claimed lifecycle in one cold helper leaves outcome dispatch auditable and
/// adds no allocation, synchronization, or atomic operation to the force path.
fn forceClaimedThunk(self: *VM, thunk: *Thunk, thunk_id: types.ObjectId, real_demand: bool) anyerror!Value {
    // Incremental tracking is per-engine and fixed before any VM exists, so
    // specialize the claimed body: the untracked copy is the plain protocol.
    if (self.incremental != null) return forceClaimedThunkAs(true, self, thunk, thunk_id, real_demand);
    return forceClaimedThunkAs(false, self, thunk, thunk_id, real_demand);
}

fn forceClaimedThunkAs(comptime tracked: bool, self: *VM, thunk: *Thunk, thunk_id: types.ObjectId, real_demand: bool) anyerror!Value {
    // Discovery probe: main out-ran the helpers — this thunk was not resolved
    // ahead of demand, so main must compute it itself.
    var age_t: u64 = std.math.maxInt(u64);
    if (comptime prof.enabled) {
        if (thunk.targetKind() == .apply2 or (thunk.targetKind() == .bytecode and thunk.payload.target.bytecode.chunk_id == self.registry.well_known.mapattrs_apply)) {
            const prof_math = @import("../probe.zig").prof_math;
            prof_census.ctxInc(&prof_math.mapattrs.thunks_claimed, 1);
            if (real_demand) prof_census.ctxInc(&prof_math.mapattrs.thunks_demanded, 1);
        }
        if (real_demand and self.workerId() == 0) {
            prof_census.disc.claimed_by_main += 1;
            prof_census.recordCoverage(
                thunk.specDispValue(),
                thunk.prof.created_tsc,
                @backingInt(thunk.targetKind()),
            );
            age_t = prof.ageForceBegin(
                thunk.prof.created_tsc,
                @backingInt(thunk.targetKind()),
                pathKey(self, &thunk.payload.target, thunk.targetKind()),
            );
        }
    }
    defer if (comptime prof.enabled) prof.ageForceEnd(age_t);

    try enforceSpeculationBudget(self, thunk, thunk_id);
    // Adaptive speculation feedback (`FIX_ADAPTIVE_SPEC`): extract the
    // effective chunk id while `thunk.payload.target` is exclusively owned and
    // still live (resolution overwrites the union arm with `.result`).
    const adaptive_on = !self.solo and self.workers.adaptiveSpeculationEnabled();
    const adaptive_chunk: ?ChunkId = if (adaptive_on)
        speculate.effectiveChunkId(self, thunk)
    else
        null;
    const adaptive_is_root = self.frames_len == 0;
    // The cross-thunk result memo would hand this thunk another thunk's value
    // without its footprint; incremental evaluation always runs the body.
    const memo_token = self.heap.token;
    const memo_key = if (!tracked) claimedMemoKey(self, thunk) else null;
    if (memo_key) |key|
        if (reuseMemoizedThunk(self, thunk, thunk_id, key, real_demand, adaptive_chunk, adaptive_is_root)) |value| return value;
    const adaptive_track_work = adaptive_chunk != null and real_demand and
        self.workers.adaptivePromotionEnabled() and !self.policy.allow_rec_set_overrides;
    const adaptive_start_wid: u8 = if (adaptive_track_work) self.workerId() else 0;
    const adaptive_created_before: u64 = if (adaptive_track_work) self.heap.currentLocal().thunks_created else 0;

    // Duplicate-resolve census (full-laziness payoff probe): key this
    // evaluation by chunk + ALL upvalue bits BEFORE the body runs (the
    // payload union flips to the result at resolve), and charge its
    // inclusive cycles at publish below.
    var dup_hash: u64 = 0;
    var dup_shash: u64 = 0;
    var dup_chunk: u32 = 0;
    var dup_memo_eligible = false;
    var dup_t0: u64 = 0;
    var dup_armed = false;
    if (comptime prof.enabled) {
        // The dup census (and especially its structural-hash variant) costs
        // real cycles per resolve INSIDE spans other counters attribute —
        // opt-in per run so plain prof profiles stay clean.
        if (self.dup_census and self.workerId() == 0 and thunk.targetKind() == .bytecode) {
            const b = &thunk.payload.target.bytecode;
            const ups = self.heap.bytecodeUpvalues(b);
            var h = std.hash.Wyhash.init(0x1e35_a7bd);
            for (ups) |v| h.update(std.mem.asBytes(&v.bits));
            dup_hash = h.final();
            var sh = std.hash.Wyhash.init(0x1e35_a7bd);
            for (ups) |v| structuralHashInto(self, &sh, v, 2);
            dup_shash = sh.final();
            dup_chunk = b.chunk_id;
            dup_memo_eligible = b.upvalue_count <= 2;
            dup_t0 = prof.rdtsc();
            dup_armed = true;
        }
    }

    // Incremental evaluation: this body accumulates its own footprint, which
    // the forcer inherits.
    var inc_frame: ?IncFrame = if (tracked) IncFrame.enter(self, thunk, thunk_id) else null;
    defer if (tracked) if (inc_frame) |frame| frame.leave(self, null);

    const effect_checkpoint = self.effect_journal.items.len;
    const effect_epoch = self.effect_epoch;
    const pp = if (comptime prof_path.enabled) prof_path.enter(pathKey(self, &thunk.payload.target, thunk.targetKind())) else @as(usize, 0);
    defer prof_path.exit(pp);
    trace_log.forceEnter(self.vm_trace, self.workerId(), thunk_id);

    // An evaluating thunk is off the operand stack. Once transient rooting is
    // active, the force chain keeps its target reachable across collections.
    const gc_root_chain = self.heap.collection.rootActive();
    if (gc_root_chain) {
        const chain = &self.gc_roots.force_chain;
        if (chain.items.len < chain.capacity) chain.appendAssumeCapacity(thunk_id) else forceChainGrow(self, thunk_id);
    }
    defer {
        if (gc_root_chain) _ = self.gc_roots.force_chain.pop();
    }

    // Checked at the recursion point so resolved/busy/memo paths stay lean.
    if (@frameAddress() < self.executionContextConst().stack_limit)
        return finishClaimedThunkFailure(
            self,
            inc_frame,
            thunk,
            thunk_id,
            effect_checkpoint,
            vm_trace.stackOverflow(self),
            null,
            false,
        );
    // Inlined as it was before the claimed body gained a tracked twin.
    const result = @call(.always_inline, evalThunkTarget, .{ self, &thunk.payload.target, thunk.targetKind() }) catch |err|
        return finishClaimedThunkFailure(self, inc_frame, thunk, thunk_id, effect_checkpoint, err, adaptive_chunk, adaptive_is_root);

    // A tail call may leave a forwarding thunk. Force through it before
    // publishing. The outer thunk still contains its evaluation target, so the
    // returned value needs an explicit native root across the nested force.
    const result_roots = rootsBegin(self);
    defer rootsEnd(self, result_roots);
    rootKeep(self, result);
    const whnf = if (result.isThunk())
        derefForwarder(self, result, real_demand) catch |err|
            return finishClaimedThunkFailure(self, inc_frame, thunk, thunk_id, effect_checkpoint, err, adaptive_chunk, adaptive_is_root)
    else
        result;
    rootKeep(self, whnf);
    if (self.speculation.active) attachSpeculativeEffects(self, thunk, thunk_id, effect_checkpoint) catch |err| {
        publishThunkFailureIn(self, inc_frame, thunk, thunk_id, err);
        trace_log.forceExit(self.vm_trace, self.workerId(), thunk_id, false);
        return err;
    };

    if (comptime prof.enabled) {
        if (dup_armed) {
            const cy = prof.rdtsc() - dup_t0;
            prof_dup.record(dup_chunk, dup_hash, dup_memo_eligible, cy);
            prof_dup.recordStructural(dup_chunk, dup_shash, cy);
        }
    }
    switch (incPublish(self, inc_frame, thunk, thunk_id, false)) {
        .release => self.heap.gcReleaseThunkSpill(thunk),
        .retain => {},
        .straddled => {
            thunk.reset();
            trace_log.forceExit(self.vm_trace, self.workerId(), thunk_id, false);
            return whnf;
        },
    }
    if (adaptive_chunk) |cid| {
        if (!real_demand) {
            if (adaptive_is_root and self.speculation.claim_budget == vm_mod.no_spec_budget)
                speculate.noteSpecResolved(self, thunk_id, cid);
        } else {
            const created_delta: u64 = if (adaptive_track_work and self.workerId() == adaptive_start_wid)
                self.heap.currentLocal().thunks_created -| adaptive_created_before
            else
                0;
            speculate.noteDemandClaimed(self, cid, created_delta);
        }
    }
    resolveDispatch(self, thunk, whnf, real_demand);
    self.heap.gcRecordEdge(thunk_id, whnf);
    if (memo_key) |key| {
        if (comptime prof.enabled) {
            if (self.workerId() == 0) {
                if (self.effect_epoch == effect_epoch) prof_census.memo_write_ok += 1 else prof_census.memo_write_effect_blocked += 1;
            }
        }
        if (self.effect_epoch == effect_epoch and self.heap.token == memo_token) {
            // If an upvalue was an unresolved thunk at entry and got forced
            // during the body, re-canonicalize so subsequent thunks capturing
            // another resolved thunk (or literal) with the same value hit.
            const up0 = if (key.count >= 1) canonicalMemoUpvalue(self, .{ .bits = key.up0 }) else 0;
            const up1 = if (key.count >= 2) canonicalMemoUpvalue(self, .{ .bits = key.up1 }) else 0;
            const idx = if (up0 == key.up0 and up1 == key.up1) key.idx else memoSlotIndex(key.chunk, up0, up1);
            thread_caches.getForToken(self.allocator, self.heap.token).thunk_memo[idx] = .{
                .chunk = key.chunk,
                .count_plus1 = key.count + 1,
                .up0 = up0,
                .up1 = up1,
                .value = whnf,
            };
        }
    }
    recordResolve(self, thunk_id, whnf);
    trace_log.forceExit(self.vm_trace, self.workerId(), thunk_id, true);
    if (tracked) if (inc_frame) |frame| {
        frame.leave(self, whnf);
        inc_frame = null;
    };
    return whnf;
}

/// Finish a claimed thunk whose body or forwarded result failed. Speculative
/// effects and the terminal/reset transition must be identical for both paths.
fn finishClaimedThunkFailure(
    self: *VM,
    inc_frame: ?IncFrame,
    thunk: *Thunk,
    thunk_id: types.ObjectId,
    effect_checkpoint: usize,
    err: anyerror,
    adaptive_chunk: ?ChunkId,
    adaptive_is_root: bool,
) anyerror {
    if (err == error.SpeculativeBail and self.speculation.active and adaptive_is_root) {
        if (adaptive_chunk) |cid| {
            if (!self.workers.backgroundSuppressed() and
                self.speculation.create_left == 0 and
                self.speculation.claim_budget == vm_mod.no_spec_budget)
            {
                speculate.noteSpecBudgetBail(self, cid);
            }
        }
    }
    if (self.speculation.active and !isTransientThunkError(err)) {
        attachSpeculativeEffects(self, thunk, thunk_id, effect_checkpoint) catch |effect_err| {
            self.executionContext().clearFailure();
            publishThunkFailureIn(self, inc_frame, thunk, thunk_id, effect_err);
            trace_log.forceExit(self.vm_trace, self.workerId(), thunk_id, false);
            return effect_err;
        };
    }
    publishThunkFailureIn(self, inc_frame, thunk, thunk_id, err);
    trace_log.forceExit(self.vm_trace, self.workerId(), thunk_id, false);
    return err;
}

fn enforceSpeculationBudget(self: *VM, thunk: *Thunk, thunk_id: types.ObjectId) !void {
    if (!self.speculation.active or self.speculation.allow_verify) return;
    if (self.workers.noFanout()) {
        publishThunkFailure(self, thunk, thunk_id, error.SpeculativeBail);
        return error.SpeculativeBail;
    }
    if (self.speculation.demand_rescue.load(.monotonic) != 0) return;
    if (self.workers.backgroundSuppressed()) {
        publishThunkFailure(self, thunk, thunk_id, error.SpeculativeBail);
        return error.SpeculativeBail;
    }
    if (self.speculation.claim_budget == vm_mod.no_spec_budget) return;
    if (self.speculation.claim_budget == 0) {
        publishThunkFailure(self, thunk, thunk_id, error.SpeculativeBail);
        return error.SpeculativeBail;
    }
    self.speculation.claim_budget -= 1;
}

fn claimedMemoKey(self: *VM, thunk: *Thunk) ?MemoKey {
    const key: ?MemoKey = switch (thunk.targetKind()) {
        .bytecode => memoKeyForBytecode(self, &thunk.payload.target.bytecode),
        else => null,
    };
    if (comptime prof.enabled) {
        if (self.workerId() == 0 and key == null and thunk.targetKind() == .bytecode) {
            switch (thunk.payload.target.bytecode.upvalue_count) {
                3 => prof_census.memo_inel_3 += 1,
                4 => prof_census.memo_inel_4 += 1,
                else => prof_census.memo_inel_ge5 += 1,
            }
        }
    }
    return key;
}

fn reuseMemoizedThunk(
    self: *VM,
    thunk: *Thunk,
    thunk_id: types.ObjectId,
    key: MemoKey,
    demand: bool,
    adaptive_chunk: ?ChunkId,
    adaptive_is_root: bool,
) ?Value {
    const slot = &thread_caches.getForToken(self.allocator, self.heap.token).thunk_memo[key.idx];
    if (comptime prof.enabled) {
        if (self.workerId() == 0) prof_census.memo_probes += 1;
    }
    if (slot.count_plus1 != key.count + 1 or slot.chunk != key.chunk or
        slot.up0 != key.up0 or slot.up1 != key.up1)
        return null;

    if (comptime prof.enabled) {
        if (self.workerId() == 0) prof_census.memo_hits += 1;
    }
    if (adaptive_chunk) |cid| {
        if (!demand) {
            if (adaptive_is_root and self.speculation.claim_budget == vm_mod.no_spec_budget)
                speculate.noteSpecResolved(self, thunk_id, cid);
        } else {
            speculate.noteDemandClaimed(self, cid, 0);
        }
    }
    resolveDispatch(self, thunk, slot.value, demand);
    self.heap.gcRecordEdge(thunk_id, slot.value);
    recordResolve(self, thunk_id, slot.value);
    return slot.value;
}

/// Census-only (`-Dprof-main`): depth-limited structural hash of a value.
/// Attrs/lists recurse (first 8 entries + length); everything else — and
/// every object at the depth floor — hashes by raw bits. Distinct-object
/// equal-content strings and deeper structure still differ, so the
/// structural census remains a FLOOR on true cross-instantiation
/// redundancy, just a far tighter one than bit equality.
fn structuralHashInto(self: *VM, h: *std.hash.Wyhash, v: Value, depth: u8) void {
    if (comptime !prof.enabled) return;
    if (depth > 0 and v.isAttrs()) {
        const entries = self.heap.materializeAttrs(v.asObjectId()) catch {
            h.update(std.mem.asBytes(&v.bits));
            return;
        };
        h.update("A");
        var len: u32 = @intCast(entries.len());
        h.update(std.mem.asBytes(&len));
        const k = @min(entries.len(), 8);
        for (entries.names[0..k], entries.values[0..k]) |e_name, e_value| {
            h.update(std.mem.asBytes(&e_name));
            structuralHashInto(self, h, e_value, depth - 1);
        }
        return;
    }
    if (depth > 0 and v.isList()) {
        const items = self.heap.getList(v.asObjectId()) catch {
            h.update(std.mem.asBytes(&v.bits));
            return;
        };
        h.update("L");
        var len: u32 = @intCast(items.len);
        h.update(std.mem.asBytes(&len));
        const k = @min(items.len, 8);
        for (items[0..k]) |item| structuralHashInto(self, h, item, depth - 1);
        return;
    }
    h.update(std.mem.asBytes(&v.bits));
}

const BusyWait = enum { retry, cycle };

fn waitForBusyThunk(self: *VM, thunk: *Thunk, thunk_id: types.ObjectId, demand: bool) BusyWait {
    var wait_start: u64 = 0;
    var speculative_owner = false;
    if (comptime prof.enabled) {
        if (demand and self.workerId() == 0 and self.executionContextConst().is_demand) {
            speculative_owner = !thunk.isDemanded();
            prof_census.disc.busy_wait += 1;
            if (speculative_owner) prof_census.disc.busy_spec_owned += 1;
            wait_start = prof.tscMainOnly();
        }
    }
    defer if (comptime prof.enabled) {
        // A yielded top fiber can resume off worker 0, where `tscMainOnly`
        // returns zero. Only record a complete same-clock interval.
        const wait_end = prof.tscMainOnly();
        if (wait_start != 0 and wait_end > wait_start) {
            const elapsed = wait_end - wait_start;
            prof_census.disc.busy_cycles += elapsed;
            if (speculative_owner) prof_census.disc.busy_spec_cycles += elapsed;
        }
    };

    var spins: u32 = 0;
    while (spins < busy_spin_before_enroll and thunk.isEvaluating()) : (spins += 1)
        std.atomic.spinLoopHint();
    if (!thunk.isEvaluating()) return .retry;

    const ctx = self.executionContextConst();
    const park = ctx.park orelse
        @panic("forceThunkImpl hit .busy outside a worker fiber");
    const claimer = thunk.future.claimerId();
    if (!thunk.future.enrollClaimWaiter(park.waiter)) return .retry;
    if (thunk.future.closesWaitCycle(park.waiter, ctx.claimer_id, park.claimers)) return .cycle;

    // Demand priority propagates only once a demand/urgent/rescued fiber
    // actually parks on a speculatively owned thunk (skipping brief races
    // resolved during the spin above). Only mark the thunk demanded when
    // we are on the real demand path so speculation stays invisible.
    if (self.workers.rescueSpeculationEnabled() and self.allowDemandFanout()) {
        if (!self.speculation.active and !thunk.isDemanded()) thunk.markDemanded();
        self.workers.promoteFiber(claimer);
    }

    var label_buf: [128]u8 = undefined;
    var wait_span = if (self.executionContextConst().is_demand and self.observer.profiling())
        self.observer.beginOn(
            &critical_wait_observation,
            .{ .subject = force_label.critWaitLabel(self, thunk_id, &label_buf) },
            .critical,
        )
    else
        observ.Span{};
    defer wait_span.cancel();
    const timer = prof.start(.wait_busy_thunk);
    park.yield();
    prof.end(.wait_busy_thunk, timer);
    wait_span.finish(.{});
    return .retry;
}

/// Respond to or lead a collection at the force boundary. `thunk_val` may be
/// off the VM stack, so `gc_roots.extra` keeps it visible while the world stops.
fn pollForCollection(self: *VM, thunk_val: Value, demand: bool) void {
    if (self.native_depth == 0 and self.workers.gcStopRequested()) {
        self.gc_roots.extra = thunk_val;
        self.workers.gcSafepointPark(self.workerId());
        self.gc_roots.extra = Value.null_val;
    }
    if (!demand or !self.heap.gcCollectRequested()) return;

    self.gc_roots.extra = thunk_val;
    defer self.gc_roots.extra = Value.null_val;
    leadOrJoinCollection(self);
}

/// GC safepoint for long-running native loops (strict folds, deforested
/// stream loops). Such a loop can allocate heavily without ever claiming a
/// thunk, so the force boundary would never see the pacer's request. Each step
/// already drops the previous step's root and roots its new accumulator or
/// element; this does that (`rootsEnd` + `rootKeep`) and polls in the same
/// step. The rooting flag and the collection request share the heap's poll
/// byte, which the allocator raises itself (the arm line or large-range churn
/// before arming, the pacer after). Below the arm line, with nothing
/// requested, the step costs the one compare `rootKeep` alone did.
///
/// Call it only where `v` and the loop's earlier roots (its arguments, the VM
/// stack, `gc_roots.temporary`) are everything the loop still needs. That is
/// the same discipline that lets a demand force lead a collection at any
/// native depth, and it also makes this a safe place for a peer to park, so
/// unlike the force boundary it parks at any `native_depth`. A collection
/// stop always coincides with a raised request (the leader clears it only
/// while the world is stopped), so peers see it too.
pub inline fn rootReplaceAtSafepoint(self: *VM, scope: RootScope, v: Value) void {
    self.gc_roots.temporary.items.len = scope;
    // Only test the byte here (it folds into one compare); the slow path
    // reloads it.
    if (self.heap.collection.pollBits() != 0) rootReplaceAtSafepointSlow(self, v.bits);
}

// `v` travels as its bits so the caller can keep it in a register (a by-value
// struct parameter is passed by reference, forcing a stack spill per step).
noinline fn rootReplaceAtSafepointSlow(self: *VM, v_bits: u64) void {
    const v: Value = .{ .bits = v_bits };
    const bits = self.heap.collection.pollBits();
    const C = @TypeOf(self.heap.collection);
    // Root first: the collection below must see `v`. When this very
    // safepoint arms tracking, `v` predates arming and is pinned.
    if (bits >= C.poll_root_active) rootKeep(self, v);
    if (bits & C.poll_collect != 0) gcSafepointSlow(self);
}

noinline fn gcSafepointSlow(self: *VM) void {
    @branchHint(.cold);
    if (self.workers.gcStopRequested()) {
        self.workers.gcSafepointPark(self.workerId());
        return;
    }
    leadOrJoinCollection(self);
}

/// Become this cycle's collector (stop the world, collect, release) or, if
/// another worker won the race, park as its peer. Caller is at a safepoint.
fn leadOrJoinCollection(self: *VM) void {
    if (!self.heap.gcCollectRequested()) return;
    if (!self.workers.gcTryBeginCollection()) {
        self.workers.gcSafepointPark(self.workerId());
        return;
    }

    const barrier_start = gc.nowNs();
    self.workers.gcWaitAllParked(self.workerId());
    const collection_start = gc.nowNs();
    @import("runtime").heap_collector.runCollect(self.heap, self.workerId());
    const collection_end = gc.nowNs();
    self.workers.gcEndCollection(self.workerId());
    gc.recordBarrier(
        &self.heap.collection.report,
        (collection_start - barrier_start) + (gc.nowNs() - collection_end),
    );
}

pub fn evalThunkTarget(self: *VM, target: *const ThunkTarget, kind: thunk_mod.TargetKind) anyerror!Value {
    return switch (kind) {
        .closure => evalThunkClosure(self, target.closure),
        // Capture by pointer: `upvalues()` may return a slice into the
        // thunk's own inline storage, which would dangle off a by-value
        // copy. `target` points into the heap's stable thunk store.
        .bytecode => blk: {
            const bytecode = &target.bytecode;
            const ch = self.registry.get(bytecode.chunk_id) orelse return error.InvalidChunk;
            break :blk runBytecodeChunk(self, ch, bytecode.chunk_id, self.heap.bytecodeUpvalues(bytecode));
        },
        .apply1 => blk: {
            const a = &target.apply1;
            const f = if (a.func.isThunk()) try forceValueImpl(self, a.func, true) else a.func;
            break :blk closures.callValue(self, f, a.arg);
        },
        .apply2 => blk: {
            const a = &target.apply2;
            const f = if (a.func.isThunk()) try forceValueImpl(self, a.func, true) else a.func;
            break :blk closures.callValue2(self, f, a.arg1, a.arg2);
        },
        .pass_through => forceValueImpl(self, target.pass_through, true),
        // Frameless `someUpvalue.attr`: skip the isolated frame +
        // bytecode dispatch and go straight to the attr lookup, exactly
        // as the `up_get_attr; ret` body would (getAttrValue forces
        // the attrs operand and the result).
        .attr_access => access.getAttrValue(self, target.attr_access.base, target.attr_access.name),
        // Lazy per-attr compilation: compile the body now (or reuse the
        // cached ChunkId), then run it exactly like a `.bytecode` thunk
        // with the captured snapshot as upvalues.
        .deferred => blk: {
            const d = &target.deferred;
            const table = self.deferred_table orelse return error.InvalidChunk;
            const entry = table.get(d.deferred_id);
            var slot = entry.compiled.load(.acquire);
            if (slot == 0) {
                const line_index = try table.lineIndexFor(entry.source);
                const new_id = try deferred_compile.compile(table.allocator, self.registry, self.intern, self.heap, self.registration_sink, table.let_float, entry, line_index);
                // Publish once; a concurrent racer may have won — then our
                // registration is either the same deduplicated chunk or an
                // unreferenced valid chunk, and `slot` is the selected id.
                if (entry.compiled.cmpxchgStrong(0, new_id + 1, .acq_rel, .acquire)) |winner| {
                    slot = winner;
                } else {
                    slot = new_id + 1;
                }
            }
            const chunk_id = slot - 1;
            const ch = self.registry.get(chunk_id) orelse return error.InvalidChunk;
            break :blk runBytecodeChunk(self, ch, chunk_id, self.heap.deferredEnv(d));
        },
    };
}

/// Execute a compiled chunk body with `upvalues`. Shared by the `.bytecode`
/// and `.deferred` thunk arms (a deferred thunk is a bytecode thunk whose
/// ChunkId is computed lazily).
fn runBytecodeChunk(self: *VM, ch: *const Chunk, chunk_id: ChunkId, upvalues: []const Value) anyerror!Value {
    // Passthrough: forcing a thunk body is not a function application.
    return closures.runIsolatedFrame(self, ch, chunk_id, 0, upvalues, null, false);
}

pub fn evalThunkClosure(self: *VM, closure_val: Value) anyerror!Value {
    switch (closure_val.kind()) {
        .closure => {
            const closure = try closures.closureRef(self, closure_val);
            const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
            return closures.runIsolatedFrame(self, ch, closure.chunk_id, 0, closure.upvalues, closure.owner, false);
        },
        .builtin_closure => {
            const closure = try self.heap.getBuiltinClosure(closure_val.asObjectId());
            return access.applyBuiltin(self, closure.builtin_id, closure.args);
        },
        else => return error.NotCallable,
    }
}

pub fn makeThunk(self: *VM, closure: Value) !Value {
    const id = try self.heap.addNamedThunk(Thunk.init(closure), ObjectHeap.closure_thunk_code_tag, &.{closure}, 0);
    recordCreateForClosure(self, id, closure);
    // Solo: nobody could ever run the speculation, and `submit()` would
    // reject it anyway — skip the eligibility predicate (two dependent,
    // often cache-missing loads per closure thunk) outright.
    if (!self.solo and speculate.shouldSpeculateClosure(self, closure)) {
        // Novelty routing (`FIX_SPEC_NOVEL`): the first-ever speculative
        // instance of a chunk goes to the high-priority novel lane.
        // builtin_closure thunks carry no chunk of their own — bulk lane.
        const ok = if (self.workers.novelSpeculationEnabled() and speculate.isNovelClosureChunk(self, closure))
            self.workers.submitNovelThunk(id, self.workerId())
        else
            self.workers.submitSpeculativeThunk(id, self.workerId());
        // Coverage census (`-Dprof-main`): stamp whether this thunk was
        // aimed at by speculation (and admitted), so the `claimed_by_main`
        // site can tell a targeting miss from a lost race.
        if (comptime prof.enabled) self.heap.getThunkAssumeValid(id).noteSpecSubmitted(ok);
    }
    return Value.thunk(id);
}

pub fn makeCell(self: *VM, val: Value) !Value {
    // "Cell" is just a pass-through thunk: the underlying value gets forced
    // and the result memoized in the thunk's resolved slot.
    const id = try self.heap.addNamedThunk(Thunk.initPassThrough(val), ObjectHeap.pass_through_code_tag, &.{val}, 0);
    recordCreatePassThrough(self, id);
    return Value.thunk(id);
}

/// Incremental-only pass-through cell for `arg_or_jump`: keeps a stable
/// in-place-updatable thunk `ObjectId` across revisions when a supplied
/// optional-formal argument (e.g. NixOS's `configuration` attrset) changes,
/// preserving nominal reuse for downstream closures and thunks.
pub noinline fn makeNamedArgCell(self: *VM, val: Value, name_id: types.InternId) !Value {
    const id = try self.heap.addNamedThunk(
        Thunk.initPassThrough(val),
        ObjectHeap.arg_or_jump_code_tag | name_id,
        &.{val},
        0,
    );
    recordCreatePassThrough(self, id);
    return Value.thunk(id);
}

/// Allocate a recursive-let binding cell. The cell is born claimed by
/// the calling fiber so concurrent forces see BUSY and park instead
/// of CAS-claiming the placeholder. The corresponding `cell_set`
/// op publishes the real binding via `thunk.publishCellBinding`, which
/// installs `pass_through(val)`, transitions back to `.unresolved`,
/// and wakes parked waiters.
pub fn makeBindingCell(self: *VM) !Value {
    const id = try self.heap.addThunk(Thunk.initBindingCell(self.executionContextConst().claimer_id));
    recordCreatePassThrough(self, id);
    return Value.thunk(id);
}

/// `makeBindingCell` for a `let` slot (`code` names the binding site):
/// under incremental evaluation the cell is named, and a re-execution takes
/// the previous revision's cell of that name (`ObjectHeap.reclaimCell`).
pub fn makeNamedBindingCell(self: *VM, code: u64) !Value {
    if (self.incremental == null) return makeBindingCell(self);
    const claimer = self.executionContextConst().claimer_id;
    const name = self.heap.incNaming().next(ObjectHeap.binding_cell_code_tag | code);
    if (name != 0) if (self.heap.reclaimCell(name, claimer)) |id| return Value.thunk(id);
    const id = self.heap.noteNamedPublic(try self.heap.addThunk(Thunk.initBindingCell(claimer)), name, 1);
    recordCreatePassThrough(self, id);
    return Value.thunk(id);
}

const CreatorFrame = struct { chunk_id: types.ChunkId, ip: u32 };

fn creatorFrame(self: *VM) CreatorFrame {
    if (self.frames_len == 0) return .{ .chunk_id = 0, .ip = 0 };
    const f = self.frames[self.frames_len - 1];
    return .{ .chunk_id = f.chunk_id, .ip = @intCast(f.ip) };
}

fn claimerFiberId(self: *VM) u32 {
    // claimer_id = (worker_id << 24) | fiber_id_24bits — strip the worker
    // byte to get the local fiber id, which is the more useful field at
    // log-read time.
    return self.executionContextConst().claimer_id & 0x00FFFFFF;
}

// ---- thunk-trace recording helpers ----
//
// All of these are no-ops in default builds because `thunks_log_enabled`
// is false; the compiler folds the whole call away. With
// `-Dthunks-log` the `vm.thunk_trace` field becomes a real pointer and
// these forward to the trace.

inline fn recordResolve(self: *VM, thunk_id: ObjectId, result: Value) void {
    if (comptime !vm_mod.thunks_log_enabled) return;
    if (self.thunk_trace) |tt| tt.recordResolve(thunk_id, self.workerId(), claimerFiberId(self), result);
}

inline fn recordBlackhole(self: *VM, thunk_id: ObjectId) void {
    if (comptime !vm_mod.thunks_log_enabled) return;
    if (self.thunk_trace) |tt| tt.recordBlackhole(thunk_id, self.workerId(), claimerFiberId(self));
}

inline fn recordReset(self: *VM, thunk_id: ObjectId, err: anyerror) void {
    if (comptime !vm_mod.thunks_log_enabled) return;
    if (self.thunk_trace) |tt| tt.recordReset(thunk_id, self.workerId(), claimerFiberId(self), @errorName(err));
}

inline fn recordErrored(self: *VM, thunk_id: ObjectId, err: anyerror, message: ?[]const u8) void {
    if (comptime !vm_mod.thunks_log_enabled) return;
    if (self.thunk_trace) |tt| tt.recordErrored(thunk_id, self.workerId(), claimerFiberId(self), @errorName(err), message);
}

inline fn recordCreateForClosure(self: *VM, id: ObjectId, closure: Value) void {
    if (comptime !vm_mod.thunks_log_enabled) return;
    if (self.thunk_trace) |tt| {
        const target_kind: thunk_trace.TargetKind = switch (closure.kind()) {
            .closure => .closure,
            .builtin_closure => .builtin_closure,
            else => .closure,
        };
        const ckid: ?types.ChunkId = if (closure.isNixClosure()) blk: {
            const c = closures.closureRef(self, closure) catch break :blk null;
            break :blk c.chunk_id;
        } else null;
        const creator = creatorFrame(self);
        const substantial = if (ckid) |chunk_id|
            if (self.registry.slot(chunk_id)) |slot| slot.body_is_substantial else false
        else
            false;
        tt.recordCreate(id, self.workerId(), claimerFiberId(self), creator.chunk_id, creator.ip, target_kind, ckid, substantial);
    }
}

inline fn recordCreatePassThrough(self: *VM, id: ObjectId) void {
    if (comptime !vm_mod.thunks_log_enabled) return;
    if (self.thunk_trace) |tt| {
        const creator = creatorFrame(self);
        tt.recordCreate(id, self.workerId(), claimerFiberId(self), creator.chunk_id, creator.ip, .pass_through, null, false);
    }
}

/// True for errors whose outcome may differ on a future force (resource
/// pressure, scheduler contention, recursive thunk that might be observed
/// from a different fiber identity). For these we discard the thunk back
/// to `.unresolved` so a later call can retry; everything else is
/// considered a deterministic body failure and gets cached on the thunk.
fn isTransientThunkError(err: anyerror) bool {
    return switch (err) {
        error.OutOfMemory,
        error.StackOverflow,
        // A speculative force that bailed because the demanded result is
        // already in hand. Transient: reset to `.unresolved` so a later
        // real demand recomputes the body cleanly. Only ever raised on the
        // speculative path (gated by `speculation.active`), which `slotEntry`
        // swallows, so it never reaches a real caller.
        error.SpeculativeBail,
        => true,
        else => false,
    };
}

fn publishThunkFailure(self: *VM, thunk: *thunk_mod.Thunk, thunk_id: ObjectId, err: anyerror) void {
    publishThunkFailureIn(self, null, thunk, thunk_id, err);
}

/// `publishThunkFailure` from inside a claimed body's incremental frame.
fn publishThunkFailureIn(self: *VM, frame: ?IncFrame, thunk: *thunk_mod.Thunk, thunk_id: ObjectId, err: anyerror) void {
    if (isTransientThunkError(err)) {
        const ctx = self.executionContext();
        if (ctx.pending()) |failure| if (failure.err() != err) ctx.clearFailure();
        recordReset(self, thunk_id, err);
        thunk.reset();
        return;
    }
    const ctx = self.executionContext();
    if (ctx.pending() == null) vm_errors.captureErrorTrace(self, err) catch {};
    const failure = ctx.pending() orelse
        @import("runtime").failure.FailureRef.degraded(err);
    recordErrored(self, thunk_id, err, if (self.trace) |trace| trace.message else null);
    // All fallible sticky-error setup has succeeded and the evaluating frame
    // has unwound. Release spilled captures immediately before overwriting the
    // target arm. Transient/reset paths above deliberately retain them.
    switch (incPublish(self, frame, thunk, thunk_id, true)) {
        .release => self.heap.gcReleaseThunkSpill(thunk),
        .retain => {},
        .straddled => return thunk.reset(),
    }
    if (!self.speculation.active) thunk.markDemanded();
    thunk.markErrored(failure);
}

test "fanOutBatchCap spreads medium collections across workers and caps large ones" {
    try std.testing.expectEqual(@as(usize, 1), fanOutBatchCap(16, 16));
    try std.testing.expectEqual(@as(usize, 1), fanOutBatchCap(40, 16));
    try std.testing.expectEqual(@as(usize, 2), fanOutBatchCap(64, 16));
    try std.testing.expectEqual(@as(usize, 4), fanOutBatchCap(128, 16));
    try std.testing.expectEqual(@as(usize, 16), fanOutBatchCap(1000, 16));
    try std.testing.expectEqual(@as(usize, 1), fanOutBatchCap(8, 8));
    try std.testing.expectEqual(@as(usize, 4), fanOutBatchCap(64, 8));
}
