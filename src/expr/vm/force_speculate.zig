//! Speculation-eligibility policy and online adaptive demand-feedback state
//! machine (`FIX_ADAPTIVE_SPEC`, inspired by Ennals & Peyton Jones ICFP 2003):
//!
//!   - **Creation-time eligibility:** decides which freshly created bytecode,
//!     closure, and map-style thunks are worth submitting ahead of demand, and
//!     (for `FIX_SPEC_NOVEL`) whether a closure is the first speculative
//!     instance of its chunk.
//!   - **Online cold demotion:** substantial chunks begin in probation; after
//!     `probation_window` speculative/lost-race trials with fewer than
//!     `hot_hit_threshold` real demand hits, they latch `.cold` so worker 0
//!     stops paying `SpecQueue` mutex + `pending_tasks` RMW overhead and helpers
//!     stop churning undemanded allocations. Delayed hits on a false-cold burst
//!     allow one bounded recovery retry before locking `vetoed = true`.
//!   - **Bounded small-chunk promotion:** small bytecode/closure chunks
//!     (`!body_is_substantial and spec_band_small`) that repeatedly perform
//!     substantial work on real demand (`>= promote_work_thunks` child thunks
//!     created across `promote_claim_threshold` demand claims) promote into
//!     probation under `spec_band_budget` (512 creations) and immediately veto
//!     on creation-budget exhaustion (`SpeculativeBail`).
//!   - **Zero steady-state MESI thrash:** creation sites are 100% read-only
//!     (`.monotonic` load on the already-fetched `ChunkSlot` line). Once a chunk
//!     latches `.hot` or `.cold`, both creation and helper paths perform zero
//!     atomic writes to `ChunkSlot` or the probation probe table.

const std = @import("std");
const vm_mod = @import("context.zig");
const VM = vm_mod.VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const BuiltinId = @import("runtime").builtins.BuiltinId;
const Thunk = @import("runtime").thunk.Thunk;
const ChunkId = types.ChunkId;
const ObjectId = types.ObjectId;
const ChunkRegistry = @import("../bytecode.zig").chunk.ChunkRegistry;
const ChunkSlot = ChunkRegistry.ChunkSlot;
const AdaptiveMode = ChunkRegistry.AdaptiveSpecMode;
const AdaptiveState = ChunkRegistry.AdaptiveSpecState;

/// Speculative/lost-race trials in probation before an unproven chunk latches
/// `.cold`. Bounded at 32 so cold chunks pay at most 32 probation samples over
/// an entire evaluation (64 if a false-cold burst triggers its single recovery).
pub const probation_window: u6 = 32;

/// Real demand hits on speculatively-resolved thunks required during probation
/// to latch `.hot` (3 / 32 = 9.4% hit rate; helpers are mostly idle so even
/// modest hit rates on substantial bodies pay off on critical-path wall).
pub const hot_hit_threshold: u6 = 3;

/// Delayed hits on previously spec-resolved thunks required to revive a
/// non-vetoed `.cold` substantial chunk for its single recovery probation
/// window. Protects against burst lag where all 32 probation thunks resolve
/// before worker 0 begins demanding the batch, without reviving ~1% waste sites.
pub const cold_recover_hits: u6 = 2;

/// Minimum child thunks created during a single real-demand evaluation of a
/// small chunk (`!body_is_substantial and spec_band_small`) for that claim to
/// count as heavy work worth offloading. Filters out cheap leaf expressions.
pub const promote_work_thunks: u64 = 16;

/// Consecutive/cumulative heavy real-demand claims required before a small
/// chunk promotes into `.probation` (running under `spec_band_budget`).
pub const promote_claim_threshold: u6 = 4;

/// `FIX_SPEC_NOVEL` selector for `makeThunk`: is this closure the first
/// speculative instance of its chunk? (Test-and-set — call at most once
/// per submission, only when the knob is on.)
pub fn isNovelClosureChunk(self: *VM, closure: Value) bool {
    if (!closure.isNixClosure()) return false;
    const c = @import("closures.zig").closureRef(self, closure) catch return false;
    return self.registry.markSpecSubmitted(c.chunk_id);
}

/// Read-only check: has `slot` latched `.cold`? Used by the helper pre-claim
/// gate in `Worker.runForceThunkTask` to drop queued bursts of cold tasks
/// before claiming or allocating anything.
pub inline fn isSlotCold(slot: *const ChunkSlot) bool {
    const state: AdaptiveState = @bitCast(slot.spec_adaptive.load(.monotonic));
    return state.mode == .cold;
}

/// Creation-time eligibility for bytecode thunks (`makeBytecodeThunkFromCaptures`).
/// Zero-cost off-path when `FIX_ADAPTIVE_SPEC` is disabled; strictly read-only
/// on `ChunkSlot` when enabled (stays in MESI Shared state across all workers).
pub inline fn shouldSpeculateBytecodeSlot(self: *VM, slot: *const ChunkSlot) bool {
    if (!self.workers.adaptiveSpeculationEnabled()) return slot.body_is_substantial;
    const state: AdaptiveState = @bitCast(slot.spec_adaptive.load(.monotonic));
    return switch (state.mode) {
        .initial => slot.body_is_substantial,
        .probation, .hot => blk: {
            // Promoted small chunks (`!body_is_substantial`) are only submitted
            // from demand fibers (or rescued fibers) so they close worker 0's
            // targeting gap without cascading inside speculative helpers.
            if (!slot.body_is_substantial and self.speculation.active and
                self.speculation.demand_rescue.load(.monotonic) == 0)
            {
                break :blk false;
            }
            if (!slot.body_is_substantial) self.workers.noteAdaptivePromoted(self.workerId());
            break :blk true;
        },
        .cold => blk: {
            if (slot.body_is_substantial) self.workers.noteAdaptiveSkipped(self.workerId());
            break :blk false;
        },
    };
}

/// Creation-time eligibility for closure-backed thunks (`makeThunk`, `map`,
/// `genList`, `mapAttrs`, `zipAttrsWith`).
pub inline fn shouldSpeculateClosureSlot(self: *VM, slot: *const ChunkSlot) bool {
    if (!self.workers.adaptiveSpeculationEnabled()) return slot.body_is_substantial;
    const state: AdaptiveState = @bitCast(slot.spec_adaptive.load(.monotonic));
    return switch (state.mode) {
        .initial => slot.body_is_substantial,
        .probation, .hot => blk: {
            if (!slot.body_is_substantial and self.speculation.active and
                self.speculation.demand_rescue.load(.monotonic) == 0)
            {
                break :blk false;
            }
            if (!slot.body_is_substantial) self.workers.noteAdaptivePromoted(self.workerId());
            break :blk true;
        },
        .cold => blk: {
            if (slot.body_is_substantial) self.workers.noteAdaptiveSkipped(self.workerId());
            break :blk false;
        },
    };
}

pub inline fn shouldSpeculateClosure(self: *VM, closure: Value) bool {
    // Bound the cascade: if we got here because a helper is *itself*
    // running speculative work, don't submit further speculation. The
    // helper's result may or may not be observed; chaining more
    // speculation off it would just multiply uncertain work.
    if (self.speculation.active) return false;
    return switch (closure.kind()) {
        .closure => isSpeculatableClosureChunk(self, closure),
        // map / mapAttrs / genList / zipAttrsWith produce builtin-closure
        // thunks around a user function. Speculate them at creation when the
        // inner function is substantial; `speculation.active` bounds chaining.
        .builtin_closure => isSpeculatableBuiltinClosure(self, closure),
        else => false,
    };
}

pub fn isSpeculatableClosureChunk(self: *VM, closure: Value) bool {
    // The eligibility bit is pre-computed at chunk registration time
    // (see Chunk.speculatable); read it from the registry's dense slot
    // rather than dereferencing the heap-scattered Chunk.
    const c = @import("closures.zig").closureRef(self, closure) catch return false;
    const slot = self.registry.slot(c.chunk_id) orelse return false;
    return shouldSpeculateClosureSlot(self, slot);
}

pub fn isSpeculatableBuiltinClosure(self: *VM, closure: Value) bool {
    const bc = self.heap.getBuiltinClosure(closure.asObjectId()) catch return false;
    return switch (@as(BuiltinId, @enumFromInt(bc.builtin_id))) {
        // Map-style fan-out: args[0] is the user function in each.
        // Speculate when it's either a user closure with a substantial
        // body (the chunk-size threshold filters trivial cases like
        // `x: x + 1`) or a builtin known to be expensive enough to
        // earn the scheduler hop — most importantly `import`, which
        // is how the NixOS module system parallelises file
        // resolution.
        .mapValue, .mapAttrValue, .zipAttrsValue => bc.args.len > 0 and
            isSpeculatableMapFunc(self, bc.args[0]),
        // A single lazy derivation attr is not trivial, but forcing it can
        // recursively evaluate arbitrary package inputs. Keep these
        // demand-driven so speculation does not wander into unobserved
        // package graphs (for example pandoc -> luaPackages on the NixOS
        // toplevel).
        .derivationLazyAttr => false,
        else => false,
    };
}

pub inline fn isSpeculatableMapFunc(self: *VM, func: Value) bool {
    if (func.isNixClosure()) return isSpeculatableClosureChunk(self, func);
    if (func.isBuiltin()) return isExpensiveBuiltin(@enumFromInt(func.asBuiltinId()));
    return false;
}

/// Builtins whose body is heavy enough that submitting a speculative
/// force task pays for itself: file I/O, network fetches, or full
/// nested evaluation. Lightweight ones (head, length, isList, ...)
/// stay off this list so `map builtins.head xs` doesn't burn helper
/// fibers on trivially-cheap work.
pub fn isExpensiveBuiltin(id: BuiltinId) bool {
    return switch (id) {
        .import,
        .scopedImport,
        .fetchurl,
        .fetchTarball,
        .fetchGit,
        .fetchTree,
        .readFile,
        .readFileType,
        .readDir,
        .derivation,
        => true,
        else => false,
    };
}

/// Extract the scheduling chunk id for an exclusively-claimed thunk while its
/// target arm is still live (before `resolve` overwrites `payload` with
/// `.result`). Unwraps `genlist_apply` / `mapattrs_apply` and map-style
/// `builtin_closure` wrappers to the underlying user closure's chunk id so
/// independent `map`/`genList`/`mapAttrs`/`zipAttrsWith` sites adapt
/// independently instead of aliasing on one shared stub chunk.
pub fn effectiveChunkId(self: *VM, thunk: *const Thunk) ?ChunkId {
    return switch (thunk.targetKind()) {
        .bytecode => blk: {
            const b = &thunk.payload.target.bytecode;
            const cid = b.chunk_id;
            if (cid == self.registry.well_known.genlist_apply or
                cid == self.registry.well_known.mapattrs_apply)
            {
                const ups = self.heap.bytecodeUpvalues(b);
                if (ups.len == 0 or !ups[0].isNixClosure()) break :blk null;
                const cl = @import("closures.zig").closureRef(self, ups[0]) catch break :blk null;
                break :blk cl.chunk_id;
            }
            break :blk cid;
        },
        .closure => blk: {
            const cv = thunk.payload.target.closure;
            if (cv.isNixClosure()) {
                const cl = @import("closures.zig").closureRef(self, cv) catch break :blk null;
                break :blk cl.chunk_id;
            }
            if (cv.isBuiltinClosure()) {
                const bc = self.heap.getBuiltinClosure(cv.asObjectId()) catch break :blk null;
                switch (@as(BuiltinId, @enumFromInt(bc.builtin_id))) {
                    .mapValue, .mapAttrValue, .zipAttrsValue => {
                        if (bc.args.len == 0 or !bc.args[0].isNixClosure()) break :blk null;
                        const cl = @import("closures.zig").closureRef(self, bc.args[0]) catch break :blk null;
                        break :blk cl.chunk_id;
                    },
                    else => break :blk null,
                }
            }
            break :blk null;
        },
        .apply1 => blk: {
            const f = thunk.payload.target.apply1.func;
            if (!f.isNixClosure()) break :blk null;
            const cl = @import("closures.zig").closureRef(self, f) catch break :blk null;
            break :blk cl.chunk_id;
        },
        .apply2 => blk: {
            const f = thunk.payload.target.apply2.func;
            if (!f.isNixClosure()) break :blk null;
            const cl = @import("closures.zig").closureRef(self, f) catch break :blk null;
            break :blk cl.chunk_id;
        },
        .pass_through, .attr_access, .deferred => null,
    };
}

/// Record that a helper is about to publish a speculative resolution of a root
/// task for `cid`. Must run BEFORE `resolveDispatch` publishes `.resolved` so
/// the thunk's release-acquire pair orders the probation probe write before any
/// subsequent demander's `noteDemandedResolved` read.
///
/// Zero writes once `cid` has latched `.hot` or `.cold` (or for small `.initial`
/// chunks that are not in probation).
pub noinline fn noteSpecResolved(self: *VM, thunk_id: ObjectId, cid: ChunkId) void {
    const slot = self.registry.slotMut(cid) orelse return;
    const state: AdaptiveState = @bitCast(slot.spec_adaptive.load(.monotonic));
    const in_probation = (state.mode == .probation) or
        (state.mode == .initial and slot.body_is_substantial and self.workers.adaptiveDemotionEnabled());
    if (!in_probation) return;
    self.workers.recordSpecProbe(thunk_id, cid);
    recordProbationTrialOnSlot(slot);
}

/// Record that real demand just observed an already-resolved, previously
/// undemanded thunk (`flag_demanded` 0 -> 1). Checks the probation probe table
/// with a read-first lookup (zero writes on miss).
pub noinline fn noteDemandedResolved(self: *VM, thunk_id: ObjectId) void {
    const cid = self.workers.takeSpecProbe(thunk_id) orelse return;
    self.workers.noteAdaptiveHit(self.workerId());
    if (self.registry.slotMut(cid)) |slot| recordDemandHitOnSlot(slot);
}

/// Record that real demand claimed and resolved a thunk itself (helpers did not
/// resolve it ahead of demand).
///
/// - For a chunk currently speculating in probation: counts as a lost-race
///   trial so just-in-time serial-spine chunks stop burning `SpecQueue` push +
///   steal traffic on worker 0.
/// - For a small unspeculated chunk (`!body_is_substantial and spec_band_small`)
///   that created at least `promote_work_thunks` child thunks: advances its
///   heavy-demand counter toward promotion under `spec_band_budget`.
///   Compiler-suppressed chunks (`!body_is_substantial and !spec_band_small`,
///   such as `rec { __overrides }`) and runs with `allow_rec_set_overrides`
///   never promote.
pub noinline fn noteDemandClaimed(self: *VM, cid: ChunkId, created_delta: u64) void {
    // Incremental verification pauses speculation (`no_fanout`); do not charge
    // lost-race trials while speculation is temporarily suppressed.
    if (self.workers.noFanout()) return;
    const slot = self.registry.slotMut(cid) orelse return;
    const state: AdaptiveState = @bitCast(slot.spec_adaptive.load(.monotonic));
    switch (state.mode) {
        .hot, .cold => return, // Steady state — zero writes.
        .initial => {
            if (slot.body_is_substantial) {
                if (self.workers.adaptiveDemotionEnabled()) recordProbationTrialOnSlot(slot);
            } else if (self.workers.adaptivePromotionEnabled() and
                !self.policy.allow_rec_set_overrides and
                slot.spec_band_small and
                !state.vetoed and
                created_delta >= promote_work_thunks)
            {
                recordSmallHeavyDemandOnSlot(slot);
            }
        },
        .probation => recordProbationTrialOnSlot(slot),
    }
}

/// Record that a root speculative task for `cid` exhausted its creation budget
/// (`SpeculativeBail` without `backgroundSuppressed`).
///
/// Promoted small chunks (`!body_is_substantial`) immediately lock permanently
/// cold (`vetoed = true`) to prevent runaway combinator cascades; substantial
/// chunks (e.g. wrapped by `genlist_apply` / `mapattrs_apply`, which inherit
/// `spec_band_small`) record a single wasted probation trial.
pub noinline fn noteSpecBudgetBail(self: *VM, cid: ChunkId) void {
    const slot = self.registry.slotMut(cid) orelse return;
    recordBudgetBailOnSlot(slot);
}

// ---- pure per-slot atomic state transitions (directly unit-testable) ----

pub fn recordProbationTrialOnSlot(slot: *ChunkSlot) void {
    var raw = slot.spec_adaptive.load(.monotonic);
    while (true) {
        var state: AdaptiveState = @bitCast(raw);
        const in_probation = (state.mode == .probation) or
            (state.mode == .initial and slot.body_is_substantial);
        if (!in_probation) return;
        const next_trials = state.trials +| 1;
        state.trials = next_trials;
        if (next_trials >= probation_window) {
            if (state.hits >= hot_hit_threshold) {
                state.mode = .hot;
            } else {
                state.mode = .cold;
                // Small chunks and already-recovered substantial chunks lock
                // permanently cold to eliminate oscillation.
                if (!slot.body_is_substantial or state.recovered) state.vetoed = true;
                state.trials = 0;
                state.hits = 0;
            }
        }
        const next: u16 = @bitCast(state);
        if (next == raw) return;
        raw = slot.spec_adaptive.cmpxchgWeak(raw, next, .monotonic, .monotonic) orelse return;
    }
}

pub fn recordDemandHitOnSlot(slot: *ChunkSlot) void {
    var raw = slot.spec_adaptive.load(.monotonic);
    while (true) {
        var state: AdaptiveState = @bitCast(raw);
        switch (state.mode) {
            .hot => return, // Already confirmed hot — zero writes.
            .initial => {
                if (!slot.body_is_substantial) return;
                state.hits = state.hits +| 1;
                if (state.hits >= hot_hit_threshold) state.mode = .hot;
            },
            .probation => {
                state.hits = state.hits +| 1;
                if (state.hits >= hot_hit_threshold) state.mode = .hot;
            },
            .cold => {
                // Delayed hit on a previously spec-resolved thunk: allow one
                // recovery retry for non-vetoed substantial chunks in case a
                // burst resolved all 32 probation thunks before worker 0 began
                // demanding them.
                if (state.vetoed or state.recovered or !slot.body_is_substantial) return;
                state.hits = state.hits +| 1;
                if (state.hits >= cold_recover_hits) {
                    state.mode = .probation;
                    state.recovered = true;
                    state.trials = 0;
                    state.hits = 0;
                }
            },
        }
        const next: u16 = @bitCast(state);
        if (next == raw) return;
        raw = slot.spec_adaptive.cmpxchgWeak(raw, next, .monotonic, .monotonic) orelse return;
    }
}

pub fn recordSmallHeavyDemandOnSlot(slot: *ChunkSlot) void {
    var raw = slot.spec_adaptive.load(.monotonic);
    while (true) {
        var state: AdaptiveState = @bitCast(raw);
        if (state.mode != .initial or state.vetoed or slot.body_is_substantial or !slot.spec_band_small) return;
        const next_trials = state.trials +| 1;
        if (next_trials >= promote_claim_threshold) {
            state.mode = .probation;
            state.trials = 0;
            state.hits = 0;
        } else {
            state.trials = next_trials;
        }
        const next: u16 = @bitCast(state);
        if (next == raw) return;
        raw = slot.spec_adaptive.cmpxchgWeak(raw, next, .monotonic, .monotonic) orelse return;
    }
}

pub fn recordBudgetBailOnSlot(slot: *ChunkSlot) void {
    if (!slot.body_is_substantial) {
        var raw = slot.spec_adaptive.load(.monotonic);
        while (true) {
            var state: AdaptiveState = @bitCast(raw);
            if (state.mode == .cold and state.vetoed) return;
            state.mode = .cold;
            state.vetoed = true;
            state.trials = 0;
            state.hits = 0;
            const next: u16 = @bitCast(state);
            raw = slot.spec_adaptive.cmpxchgWeak(raw, next, .monotonic, .monotonic) orelse return;
        }
    }
    recordProbationTrialOnSlot(slot);
}

// ---- unit tests ----

const testing = std.testing;

fn makeTestSlot(substantial: bool, band_small: bool) ChunkSlot {
    return .{
        .ptr = undefined,
        .trivial = .none,
        .body_is_substantial = substantial,
        .spec_band_small = band_small,
        .strict_param = false,
        .strict_via_upvalue = null,
    };
}

fn loadState(slot: *const ChunkSlot) AdaptiveState {
    return @bitCast(slot.spec_adaptive.load(.monotonic));
}

test "adaptive: substantial chunk latches cold after probation window with zero hits" {
    var slot = makeTestSlot(true, false);
    for (0..probation_window - 1) |_| {
        recordProbationTrialOnSlot(&slot);
        try testing.expectEqual(AdaptiveMode.initial, loadState(&slot).mode);
    }
    recordProbationTrialOnSlot(&slot);
    const st = loadState(&slot);
    try testing.expectEqual(AdaptiveMode.cold, st.mode);
    try testing.expect(!st.vetoed);
    try testing.expect(!st.recovered);
    try testing.expect(isSlotCold(&slot));
}

test "adaptive: substantial chunk latches hot on demand hits and ignores further trials" {
    var slot = makeTestSlot(true, false);
    for (0..10) |_| recordProbationTrialOnSlot(&slot);
    for (0..hot_hit_threshold) |_| recordDemandHitOnSlot(&slot);

    try testing.expectEqual(AdaptiveMode.hot, loadState(&slot).mode);
    const before = slot.spec_adaptive.load(.monotonic);
    // Further trials and hits must leave the packed word completely untouched
    // (steady-state zero-write guarantee).
    for (0..64) |_| {
        recordProbationTrialOnSlot(&slot);
        recordDemandHitOnSlot(&slot);
    }
    try testing.expectEqual(before, slot.spec_adaptive.load(.monotonic));
}

test "adaptive: false-cold substantial burst recovers once then vetoes if still cold" {
    var slot = makeTestSlot(true, false);
    for (0..probation_window) |_| recordProbationTrialOnSlot(&slot);
    try testing.expectEqual(AdaptiveMode.cold, loadState(&slot).mode);

    // One stray delayed hit is not enough to revive a cold chunk.
    recordDemandHitOnSlot(&slot);
    try testing.expectEqual(AdaptiveMode.cold, loadState(&slot).mode);

    // Second delayed hit revives into a single recovery probation window.
    recordDemandHitOnSlot(&slot);
    const revived = loadState(&slot);
    try testing.expectEqual(AdaptiveMode.probation, revived.mode);
    try testing.expect(revived.recovered);
    try testing.expect(!revived.vetoed);

    // Failing the recovery window permanently vetoes the chunk (anti-oscillation).
    for (0..probation_window) |_| recordProbationTrialOnSlot(&slot);
    const vetoed = loadState(&slot);
    try testing.expectEqual(AdaptiveMode.cold, vetoed.mode);
    try testing.expect(vetoed.vetoed);

    // Further delayed hits cannot re-open a vetoed chunk.
    const frozen = slot.spec_adaptive.load(.monotonic);
    for (0..10) |_| recordDemandHitOnSlot(&slot);
    try testing.expectEqual(frozen, slot.spec_adaptive.load(.monotonic));
}

test "adaptive: recovered substantial burst latches hot when demanded" {
    var slot = makeTestSlot(true, false);
    for (0..probation_window) |_| recordProbationTrialOnSlot(&slot);
    try testing.expectEqual(AdaptiveMode.cold, loadState(&slot).mode);

    for (0..cold_recover_hits) |_| recordDemandHitOnSlot(&slot);
    try testing.expectEqual(AdaptiveMode.probation, loadState(&slot).mode);

    for (0..hot_hit_threshold) |_| recordDemandHitOnSlot(&slot);
    try testing.expectEqual(AdaptiveMode.hot, loadState(&slot).mode);
}

test "adaptive: small heavy chunk promotes into probation and latches hot on hits" {
    var slot = makeTestSlot(false, true);
    for (0..promote_claim_threshold - 1) |_| {
        recordSmallHeavyDemandOnSlot(&slot);
        try testing.expectEqual(AdaptiveMode.initial, loadState(&slot).mode);
    }
    recordSmallHeavyDemandOnSlot(&slot);
    try testing.expectEqual(AdaptiveMode.probation, loadState(&slot).mode);

    for (0..hot_hit_threshold) |_| recordDemandHitOnSlot(&slot);
    try testing.expectEqual(AdaptiveMode.hot, loadState(&slot).mode);
}

test "adaptive: promoted small chunk vetoes permanently on probation miss or budget bail" {
    // Path 1: probation window expires without enough hits.
    var miss_slot = makeTestSlot(false, true);
    for (0..promote_claim_threshold) |_| recordSmallHeavyDemandOnSlot(&miss_slot);
    try testing.expectEqual(AdaptiveMode.probation, loadState(&miss_slot).mode);
    for (0..probation_window) |_| recordProbationTrialOnSlot(&miss_slot);
    try testing.expectEqual(AdaptiveMode.cold, loadState(&miss_slot).mode);
    try testing.expect(loadState(&miss_slot).vetoed);
    // Cannot be re-promoted or recovered.
    const miss_frozen = miss_slot.spec_adaptive.load(.monotonic);
    for (0..10) |_| {
        recordSmallHeavyDemandOnSlot(&miss_slot);
        recordDemandHitOnSlot(&miss_slot);
    }
    try testing.expectEqual(miss_frozen, miss_slot.spec_adaptive.load(.monotonic));

    // Path 2: immediate veto on creation-budget bail (`SpeculativeBail`).
    var bail_slot = makeTestSlot(false, true);
    for (0..promote_claim_threshold) |_| recordSmallHeavyDemandOnSlot(&bail_slot);
    try testing.expectEqual(AdaptiveMode.probation, loadState(&bail_slot).mode);
    recordBudgetBailOnSlot(&bail_slot);
    try testing.expectEqual(AdaptiveMode.cold, loadState(&bail_slot).mode);
    try testing.expect(loadState(&bail_slot).vetoed);
}

test "adaptive: compiler-suppressed chunk (!substantial and !band_small) never promotes" {
    // Matches `suppress_child_speculation` (commit 70b3b89b) for rec __overrides.
    var slot = makeTestSlot(false, false);
    for (0..promote_claim_threshold * 2) |_| recordSmallHeavyDemandOnSlot(&slot);
    try testing.expectEqual(AdaptiveMode.initial, loadState(&slot).mode);
}

test "adaptive: substantial chunk budget bail counts as one trial without immediate veto" {
    var slot = makeTestSlot(true, false);
    recordBudgetBailOnSlot(&slot);
    const st = loadState(&slot);
    try testing.expectEqual(AdaptiveMode.initial, st.mode);
    try testing.expectEqual(@as(u6, 1), st.trials);
    try testing.expect(!st.vetoed);
}
