//! Atomic lazy thunk built on the generic `future.zig` claim/wait protocol.
//!
//! `Thunk` layers a `ThunkTarget` (what to evaluate) and a
//! `demanded` flag (was this resolution observed by a real caller?)
//! on top of `Future`.
//!
//! Scheduling rules:
//!   - Claimer identity (`ClaimerId`) is a globally-allocated fiber id
//!     (`Scheduler.allocFiberId`). It does NOT encode which OS thread
//!     the fiber runs on, so a fiber that migrates across workers
//!     keeps the same identity.
//!   - Wakes are routed to the scheduler's ready queue keyed by the
//!     fiber's allocator-worker (`Fiber.worker`), but ready fibers
//!     are stealable across workers — any worker may resume a waiter
//!     once it's queued.
//!   - All workers (including worker 0 / main) participate
//!     symmetrically in `tryForce`, waiter enrollment, and resolution.
//!     There is no special "main" path through this module.
//!
//! Memory model:
//!   - `Future.state` transitions follow release-acquire pairs.
//!   - `Thunk.payload.result` is written before the `state → resolved`
//!     store-release; readers observe it after acquire-loading
//!     state == resolved.
//!   - `Thunk.target` is set at construction and never mutated
//!     (except by `publishCellBinding` under EVALUATING claim).
//!   - Waiter list manipulation is protected by the tagged waiters word (`Future.waiters`). Resolvers
//!     re-acquire the lock after the state store so any concurrent
//!     `enrollWaiter` either sees the new state (and refuses) or its
//!     waiter is drained.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const timebase = @import("base").timebase;
const types = @import("types.zig");
const Value = @import("value.zig").Value;
const ChunkId = types.ChunkId;
const future = @import("future.zig");
const failure = @import("failure.zig");

const Future = future.Future;
const FutureState = future.FutureState;
const Waiter = future.Waiter;
const ClaimerId = future.ClaimerId;
const makeClaimer = future.makeClaimer;
pub const FailureRef = failure.FailureRef;

/// `-Dprof-main` age-at-force probe support. These fields belong to thunks,
/// not to the generic synchronization primitive used by imports and I/O.
pub const created_tsc_enabled: bool = build_options.prof_main and timebase.supported;
const CreatedTsc = if (created_tsc_enabled) u64 else void;
pub const CreatedDemand = if (created_tsc_enabled) bool else void;
const SpecDisp = if (created_tsc_enabled) u8 else void;

pub inline fn initCreatedDemand() CreatedDemand {
    return if (comptime created_tsc_enabled) false else {};
}

inline fn initSpecDisp() SpecDisp {
    return if (comptime created_tsc_enabled) @as(u8, 0) else {};
}

inline fn nowCreatedTsc() CreatedTsc {
    if (comptime !created_tsc_enabled) return {};
    return timebase.read();
}

pub const BytecodeThunk = extern struct {
    chunk_id: ChunkId,
    upvalue_count: u32,
    storage: Storage,

    /// Up to `inline_capacity` upvalues live *inline* in the thunk — one
    /// allocation and no separate `values`-store range. Wider captures spill
    /// to the heap's `values` store. `upvalue_count` is the discriminant, so
    /// inline storage needs no tag word.
    pub const inline_capacity: u32 = 2;

    pub const SpillRange = struct {
        segment: u32,
        offset: u32,
        len: u32,
    };

    const Spilled = extern struct {
        segment: u32,
        offset: u32,
    };

    const Storage = extern union {
        inline_vals: [inline_capacity]Value,
        spilled: Spilled,
    };

    comptime {
        std.debug.assert(@offsetOf(BytecodeThunk, "chunk_id") == 0);
        std.debug.assert(@sizeOf(BytecodeThunk) == 24);
    }

    /// The captured upvalues. For inline storage the returned slice
    /// points into `self`, so this MUST be called through a stable
    /// pointer to the thunk (the heap's append-only store gives stable
    /// addresses) — never on a by-value copy of the thunk.
    pub inline fn upvalues(self: *const BytecodeThunk, values: anytype) []const Value {
        if (self.upvalue_count <= inline_capacity) return self.storage.inline_vals[0..self.upvalue_count];
        return values.slice(.{
            .segment = self.storage.spilled.segment,
            .offset = self.storage.spilled.offset,
            .len = self.upvalue_count,
        });
    }

    /// Inline-only capture slice (null when spilled).
    pub inline fn inlineUpvalues(self: *const BytecodeThunk) ?[]const Value {
        if (self.upvalue_count > inline_capacity) return null;
        return self.storage.inline_vals[0..self.upvalue_count];
    }

    pub fn spillRange(self: *const BytecodeThunk) ?SpillRange {
        if (self.upvalue_count <= inline_capacity) return null;
        return .{
            .segment = self.storage.spilled.segment,
            .offset = self.storage.spilled.offset,
            .len = self.upvalue_count,
        };
    }
};

/// A thunk whose body has NOT been compiled to bytecode yet — its value
/// is the result of compiling an AST node (named by `deferred_id` into
/// the evaluator's `DeferredTable`) against the captured environment
/// `env`, then running it. Used by lazy per-attr compilation: a large
/// generated attrset can defer its value bodies. On first force the body is compiled, the resulting
/// ChunkId is cached on the `DeferredTable` entry (shared across
/// instantiations), and execution falls into the same path as a
/// `.bytecode` thunk with `env` as its upvalues.
///
/// Mirrors `BytecodeThunk`'s inline/spilled storage to keep both target arms
/// the same size.
pub const DeferredThunk = extern struct {
    deferred_id: u32,
    env_count: u32,
    storage: Storage,

    pub const inline_capacity: u32 = BytecodeThunk.inline_capacity;

    const Spilled = extern struct {
        segment: u32,
        offset: u32,
    };

    const Storage = extern union {
        inline_vals: [inline_capacity]Value,
        spilled: Spilled,
    };

    comptime {
        std.debug.assert(@offsetOf(DeferredThunk, "deferred_id") == 0);
        std.debug.assert(@sizeOf(DeferredThunk) == 24);
    }

    /// The captured environment (the enclosing-scope snapshot). Same
    /// stable-pointer contract as `BytecodeThunk.upvalues`.
    pub inline fn env(self: *const DeferredThunk, values: anytype) []const Value {
        if (self.env_count <= inline_capacity) return self.storage.inline_vals[0..self.env_count];
        return values.slice(.{
            .segment = self.storage.spilled.segment,
            .offset = self.storage.spilled.offset,
            .len = self.env_count,
        });
    }

    pub fn spillRange(self: *const DeferredThunk) ?BytecodeThunk.SpillRange {
        if (self.env_count <= inline_capacity) return null;
        return .{
            .segment = self.storage.spilled.segment,
            .offset = self.storage.spilled.offset,
            .len = self.env_count,
        };
    }
};

/// What a thunk evaluates when forced.
///
///   - `.closure` and `.bytecode` are computed targets: forcing invokes
///     bytecode or a builtin and the result is stored.
///   - `.pass_through` is a memoization wrapper: the underlying Value is
///     forced and the result becomes the thunk's resolved value. This is
///     how the compiler models recursive let-binding cells.
/// Frameless lazy attr access. Forcing selects `name` from `base` directly.
pub const AttrAccess = extern struct {
    base: Value,
    name: types.InternId,
    _pad: u32 = 0,
};

/// Frameless inline 1-arg application (`func arg`). Fits inside the 24-byte
/// `ThunkTarget` with zero `values`-store spill and zero `BuiltinClosure`
/// allocation. Used by `map`, `genList`, `concatMap`, and `filter`.
pub const Apply1 = extern struct {
    func: Value,
    arg: Value,
    _pad: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(Apply1) == 24);
    }
};

/// Frameless inline 2-arg application (`func arg1 arg2`). Fits inside the
/// 24-byte `ThunkTarget` with zero `values`-store spill and zero
/// `BuiltinClosure` allocation. Used by `mapAttrs` (eager & lazy) and
/// `zipAttrsWith`.
pub const Apply2 = extern struct {
    func: Value,
    arg1: Value,
    arg2: Value,

    comptime {
        std.debug.assert(@sizeOf(Apply2) == 24);
    }
};

/// Discriminant for `ThunkTarget`. Stored beside the generic future rather
/// than in the bare target union, avoiding the union's alignment padding.
pub const TargetKind = enum(u8) { closure, bytecode, pass_through, attr_access, deferred, apply1, apply2 };

/// Bare (untagged) extern union — the active arm is named by `Thunk.targetKind()`,
/// set at construction and immutable thereafter (a target is never mutated after
/// creation except by `publishCellBinding`, which keeps the same `pass_through`
/// kind). `extern union` pins the exact 24-byte layout across every build mode.
pub const ThunkTarget = extern union {
    closure: Value,
    bytecode: BytecodeThunk,
    pass_through: Value,
    attr_access: AttrAccess,
    deferred: DeferredThunk,
    apply1: Apply1,
    apply2: Apply2,
};

pub const ForceOutcome = union(enum) {
    already_resolved: Value,
    claimed,
    blackhole,
    busy,
    /// Borrowed immutable record handle, or an inline degraded error code.
    /// Both representations fit in the existing Value-sized result word.
    errored: FailureRef,
};

/// Atomic lazy thunk: a `Future` (claim/wait state machine) plus a
/// `result`/`target` union. `target` (what to evaluate) is the live
/// union arm while the thunk is unresolved/evaluating; `result` (the
/// resolved Value, or a `FailureRef`'s bits when errored) is live once
/// the thunk reaches a terminal state. The two are never live at the
/// same instant — a thunk reads `target` to compute its value, then
/// overwrites the same bytes with `result` at resolution — so they
/// share storage, keeping each thunk compact.
/// `future.state` is the discriminant. `demanded` (on this thunk)
/// distinguishes a real observation from speculative pre-forcing so
/// lazy renderers can keep speculation invisible.
const ThunkProf = if (created_tsc_enabled) extern struct {
    created_tsc: u64 = 0,
    created_demand: bool = false,
    demanded_old: bool = false,
    spec_disp: u8 = 0,
    _pad: [5]u8 = @splat(0),
} else extern struct {};

/// Bare (untagged) extern union: `future.stateField()` is the only discriminant.
/// `.resolved`/`.errored` → read `result`; any other state → `target`.
pub const ThunkPayload = extern union {
    /// Resolved Value, or (when `.errored`) the `FailureRef` bits
    /// reinterpreted through `Value.bits`.
    result: Value,
    target: ThunkTarget,
};

pub const Thunk = extern struct {
    future: Future,
    payload: Payload,
    prof: ThunkProf = .{},

    pub const Payload = ThunkPayload;

    fn initWithFuture(future_cell: Future, kind: TargetKind, payload: Payload) Thunk {
        // Stamp both the immutable ObjectTag.thunk byte (bits 0..7) and
        // target kind bits at birth (pre-publication, race-free).
        var f = future_cell;
        const raw = f.loadRaw(.monotonic);
        f.raw = (raw & ~future.tag_mask) |
            @as(u64, @backingInt(types.ObjectTag.thunk)) |
            (@as(u64, @backingInt(kind)) << future.flag_kind_shift);
        return .{
            .future = f,
            .payload = payload,
            .prof = if (comptime created_tsc_enabled) .{ .created_tsc = nowCreatedTsc() } else .{},
        };
    }

    pub fn init(closure: Value) Thunk {
        var p = std.mem.zeroes(Payload);
        p.target = .{ .closure = closure };
        return initWithFuture(Future.init(), .closure, p);
    }

    /// Inline bytecode thunk. Wider captures use `initBytecodeSpilled` so the
    /// owning heap can reclaim their stable value-store range on resolution.
    pub fn initBytecode(chunk_id: ChunkId, upvalues: []const Value) Thunk {
        std.debug.assert(upvalues.len <= BytecodeThunk.inline_capacity);
        var arr: [BytecodeThunk.inline_capacity]Value = @splat(Value.null_val);
        @memcpy(arr[0..upvalues.len], upvalues);
        return initWithFuture(Future.init(), .bytecode, .{ .target = .{ .bytecode = .{
            .chunk_id = chunk_id,
            .upvalue_count = @intCast(upvalues.len),
            .storage = .{ .inline_vals = arr },
        } } });
    }

    pub fn initBytecodeSpilled(chunk_id: ChunkId, upvalue_count: u32, segment: u32, offset: u32) Thunk {
        std.debug.assert(upvalue_count > BytecodeThunk.inline_capacity);
        var p = std.mem.zeroes(Payload);
        p.target = .{ .bytecode = .{
            .chunk_id = chunk_id,
            .upvalue_count = upvalue_count,
            .storage = .{ .spilled = .{ .segment = segment, .offset = offset } },
        } };
        return initWithFuture(Future.init(), .bytecode, p);
    }

    /// Inline deferred-compile thunk (see `DeferredThunk`). Wider
    /// environments use `initDeferredSpilled`.
    pub fn initDeferred(deferred_id: u32, env: []const Value) Thunk {
        std.debug.assert(env.len <= DeferredThunk.inline_capacity);
        var arr: [DeferredThunk.inline_capacity]Value = @splat(Value.null_val);
        @memcpy(arr[0..env.len], env);
        return initWithFuture(Future.init(), .deferred, .{ .target = .{ .deferred = .{
            .deferred_id = deferred_id,
            .env_count = @intCast(env.len),
            .storage = .{ .inline_vals = arr },
        } } });
    }

    pub fn initDeferredSpilled(deferred_id: u32, env_count: u32, segment: u32, offset: u32) Thunk {
        std.debug.assert(env_count > DeferredThunk.inline_capacity);
        var p = std.mem.zeroes(Payload);
        p.target = .{ .deferred = .{
            .deferred_id = deferred_id,
            .env_count = env_count,
            .storage = .{ .spilled = .{ .segment = segment, .offset = offset } },
        } };
        return initWithFuture(Future.init(), .deferred, p);
    }

    /// Value-store range owned by the still-live target arm. Resolved/errored
    /// thunks have overwritten that arm and therefore own no capture range.
    pub fn targetSpillRange(self: *const Thunk) ?BytecodeThunk.SpillRange {
        const state: FutureState = self.future.stateField(.acquire);
        if (state == .resolved or state == .errored) return null;
        return switch (self.targetKind()) {
            .bytecode => self.payload.target.bytecode.spillRange(),
            .deferred => self.payload.target.deferred.spillRange(),
            else => null,
        };
    }

    /// A frameless attr-access thunk (see `AttrAccess`).
    pub fn initAttrAccess(base: Value, name: types.InternId) Thunk {
        var p = std.mem.zeroes(Payload);
        p.target = .{ .attr_access = .{ .base = base, .name = name } };
        return initWithFuture(Future.init(), .attr_access, p);
    }

    /// A frameless inline 1-arg application thunk (`func arg`).
    pub fn initApply1(func: Value, arg: Value) Thunk {
        return initWithFuture(Future.init(), .apply1, .{ .target = .{ .apply1 = .{ .func = func, .arg = arg } } });
    }

    /// A frameless inline 2-arg application thunk (`func arg1 arg2`).
    pub fn initApply2(func: Value, arg1: Value, arg2: Value) Thunk {
        return initWithFuture(Future.init(), .apply2, .{ .target = .{ .apply2 = .{ .func = func, .arg1 = arg1, .arg2 = arg2 } } });
    }

    /// A "cell" thunk: holds a Value to be forced lazily.
    pub fn initPassThrough(value: Value) Thunk {
        var p = std.mem.zeroes(Payload);
        p.target = .{ .pass_through = value };
        return initWithFuture(Future.init(), .pass_through, p);
    }

    /// Pre-resolved "lazy shell" thunk.
    pub fn initLazyShell(value: Value) Thunk {
        var p = std.mem.zeroes(Payload);
        p.result = value;
        return initWithFuture(Future.initResolved(), .closure, p);
    }

    /// A "binding cell" thunk for recursive let bindings.
    pub fn initBindingCell(claimer: ClaimerId) Thunk {
        var p = std.mem.zeroes(Payload);
        p.target = .{ .pass_through = Value.null_val };
        return initWithFuture(
            Future.initClaimed(claimer),
            .pass_through,
            p,
        );
    }

    pub inline fn markDemanded(self: *Thunk) void {
        const raw = self.future.loadRaw(.monotonic);
        if (comptime future.protocol_checks) {
            if (future.isPoisonedRaw(raw))
                @panic("markDemanded on a GC-swept thunk — stale reference held across a collection");
        }
        if (raw & future.flag_demanded == 0) {
            if (comptime created_tsc_enabled) {
                self.prof.demanded_old = (nowCreatedTsc() -| self.prof.created_tsc) >= (1 << 21);
            }
            _ = self.future.fetchOrFlags(future.flag_demanded, .release);
        }
    }

    pub inline fn markDemandedSolo(self: *Thunk) void {
        const raw = self.future.loadRaw(.monotonic);
        if (comptime future.protocol_checks) {
            if (future.isPoisonedRaw(raw))
                @panic("markDemandedSolo on a GC-swept thunk — stale reference held across a collection");
        }
        if (raw & future.flag_demanded == 0) {
            if (comptime created_tsc_enabled) {
                self.prof.demanded_old = (nowCreatedTsc() -| self.prof.created_tsc) >= (1 << 21);
            }
            self.future.setFlagsSolo(future.flag_demanded);
        }
    }

    pub inline fn isDemanded(self: *const Thunk) bool {
        return self.future.loadRaw(.acquire) & future.flag_demanded != 0;
    }

    pub inline fn markHasEffects(self: *Thunk) void {
        _ = self.future.fetchOrFlags(future.flag_has_effects, .release);
    }

    pub inline fn clearHasEffects(self: *Thunk) void {
        self.future.clearHasEffects();
    }

    pub inline fn markHasFootprint(self: *Thunk) void {
        _ = self.future.fetchOrFlags(future.flag_footprint, .release);
    }

    pub inline fn hasFootprint(self: *const Thunk) bool {
        return self.future.loadRaw(.acquire) & future.flag_footprint != 0;
    }

    pub inline fn hasEffects(self: *const Thunk) bool {
        return self.future.loadRaw(.acquire) & future.flag_has_effects != 0;
    }

    /// Read-only peek of a resolved thunk's WHNF result when it carries neither
    /// deferred effects nor an incremental footprint. The acquire load orders
    /// `payload.result` after publication across worker threads.
    pub inline fn peekResolvedEffectFree(self: *const Thunk) ?Value {
        const raw = self.future.loadRaw(.acquire);
        if (future.stateFieldRaw(raw) != @backingInt(FutureState.resolved)) return null;
        if ((raw & (future.flag_has_effects | future.flag_footprint)) != 0) return null;
        return self.payload.result;
    }

    pub inline fn isEvaluating(self: *const Thunk) bool {
        return self.future.isEvaluating();
    }

    pub inline fn targetKind(self: *const Thunk) TargetKind {
        return @fromBackingInt(@intCast((self.future.loadRaw(.monotonic) & future.flag_kind_mask) >> future.flag_kind_shift));
    }

    pub inline fn noteSpecSubmitted(self: *Thunk, admitted: bool) void {
        if (comptime created_tsc_enabled) self.prof.spec_disp = if (admitted) 1 else 2;
    }

    pub inline fn specDispValue(self: *const Thunk) u8 {
        return if (comptime created_tsc_enabled) self.prof.spec_disp else 0;
    }

    /// Racy-benign read of the target arm's leading bytes (see `test/tsan.supp`).
    /// Deliberately NOT inline, so the suppression stays scoped to this read.
    pub fn targetLeadingRacy(self: *const Thunk, comptime T: type) T {
        comptime std.debug.assert(@sizeOf(T) <= @sizeOf(u64));
        comptime std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
        const word_ptr: *const u64 = @ptrCast(@alignCast(&self.payload));
        const word = @atomicLoad(u64, word_ptr, .monotonic);
        const bytes: *const [@sizeOf(u64)]u8 = @ptrCast(&word);
        const leading: *const T = @ptrCast(@alignCast(bytes));
        return leading.*;
    }

    pub fn publishCellBinding(self: *Thunk, value: Value) void {
        self.payload = .{ .target = .{ .pass_through = value } };
        self.future.reset();
    }

    pub fn publishCellBindingSolo(self: *Thunk, value: Value) void {
        self.payload = .{ .target = .{ .pass_through = value } };
        self.future.resetSolo();
    }

    pub inline fn tryForce(self: *Thunk, claimer: ClaimerId) ForceOutcome {
        return switch (self.future.tryClaim(claimer)) {
            .already_resolved => .{ .already_resolved = self.payload.result },
            .errored => .{ .errored = self.cachedFailure() },
            .claimed => .claimed,
            .busy => .busy,
            .blackhole => .blackhole,
        };
    }

    pub inline fn tryForceSolo(self: *Thunk, claimer: ClaimerId) ForceOutcome {
        return switch (self.future.tryClaimSolo(claimer)) {
            .already_resolved => .{ .already_resolved = self.payload.result },
            .errored => .{ .errored = self.cachedFailure() },
            .claimed => .claimed,
            .busy => .busy,
            .blackhole => .blackhole,
        };
    }

    pub inline fn enrollWaiter(self: *Thunk, waiter: *Waiter) bool {
        return self.future.enrollWaiter(waiter);
    }

    pub inline fn resolve(self: *Thunk, value: Value) void {
        self.resolveDemanded(value, false);
    }

    pub inline fn resolveDemanded(self: *Thunk, value: Value, demanded: bool) void {
        self.payload = .{ .result = value };
        if (demanded) {
            if (comptime created_tsc_enabled) {
                self.prof.demanded_old = (nowCreatedTsc() -| self.prof.created_tsc) >= (1 << 21);
            }
            self.future.publishWithFlags(future.flag_demanded);
        } else {
            self.future.publish();
        }
    }

    pub inline fn resolveSolo(self: *Thunk, value: Value) void {
        self.resolveSoloDemanded(value, false);
    }

    pub inline fn resolveSoloDemanded(self: *Thunk, value: Value, demanded: bool) void {
        self.payload = .{ .result = value };
        if (demanded) {
            if (comptime created_tsc_enabled) {
                self.prof.demanded_old = (nowCreatedTsc() -| self.prof.created_tsc) >= (1 << 21);
            }
            self.future.publishSoloWithFlags(future.flag_demanded);
        } else {
            self.future.publishSolo();
        }
    }

    pub fn rearmQuiescent(self: *Thunk, target: ThunkTarget) void {
        self.payload = .{ .target = target };
        self.future.rearmQuiescent();
    }

    pub fn reset(self: *Thunk) void {
        self.future.reset();
    }

    pub fn markErrored(self: *Thunk, failure_ref: FailureRef) void {
        self.payload = .{ .result = .{ .bits = failure_ref.rawBits() } };
        self.future.publishErrored();
    }

    pub inline fn cachedFailure(self: *const Thunk) FailureRef {
        return FailureRef.fromRawBits(self.payload.result.bits);
    }

    pub fn blackhole(self: *Thunk) void {
        self.future.blackhole();
    }

    pub fn idEq(self: *const Thunk, other: *const Thunk) bool {
        return self == other;
    }
};

comptime {
    if (!created_tsc_enabled) {
        std.debug.assert(@sizeOf(Thunk) == 32);
        std.debug.assert(@alignOf(Thunk) == 8);
        std.debug.assert(@offsetOf(Thunk, "future") == 0);
        std.debug.assert(@offsetOf(Thunk, "payload") == 8);
    }
}

test "thunk layout stays compact" {
    if (created_tsc_enabled) return;
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(Thunk));
}

test "thunk: cross-worker enroll + resolve signals waiter" {
    var thunk = Thunk.init(Value.null_val);

    const Forcer = struct {
        fn run(th: *Thunk, value: i64, ready: *std.atomic.Value(u8), release_now: *std.atomic.Value(u8)) void {
            switch (th.tryForce(makeClaimer(0))) {
                .claimed => {},
                else => return,
            }
            ready.store(1, .release);
            while (release_now.load(.acquire) == 0) std.atomic.spinLoopHint();
            th.resolve(Value.int(value));
        }
    };

    var ready: std.atomic.Value(u8) = .init(0);
    var release_now: std.atomic.Value(u8) = .init(0);
    var t = try std.Thread.spawn(.{}, Forcer.run, .{ &thunk, @as(i64, 99), &ready, &release_now });

    while (ready.load(.acquire) == 0) std.atomic.spinLoopHint();

    // Worker 1 sees .busy, enrolls a waiter that flips an atomic flag
    // when the resolver fires.
    switch (thunk.tryForce(makeClaimer(0x10000000))) {
        .busy => {},
        else => unreachable,
    }
    var signaled: std.atomic.Value(u8) = .init(0);
    const WaiterHarness = struct {
        waiter: Waiter,
        signaled: *std.atomic.Value(u8),
        fn wake(w: *Waiter) void {
            const self: *@This() = @fieldParentPtr("waiter", w);
            self.signaled.store(1, .release);
        }
    };
    var w: WaiterHarness = .{ .waiter = .{ .wake_fn = WaiterHarness.wake }, .signaled = &signaled };
    try std.testing.expect(thunk.enrollWaiter(&w.waiter));

    release_now.store(1, .release);
    while (signaled.load(.acquire) == 0) std.atomic.spinLoopHint();
    t.join();

    switch (thunk.tryForce(makeClaimer(0x10000000))) {
        .already_resolved => |v| try std.testing.expectEqual(@as(i64, 99), v.asInt()),
        else => return error.UnexpectedOutcome,
    }
}

test "thunk: same claimer recursive force returns blackhole" {
    var thunk = Thunk.init(Value.null_val);
    const me = makeClaimer(0);

    switch (thunk.tryForce(me)) {
        .claimed => {},
        else => return error.UnexpectedOutcome,
    }
    // Re-forcing from the same claimer → blackhole.
    switch (thunk.tryForce(me)) {
        .blackhole => {},
        else => return error.ExpectedBlackhole,
    }
}

test "thunk: enrollWaiter adds to list and resolve drains it" {
    var thunk = Thunk.init(Value.null_val);

    const me = makeClaimer(0);
    const other = makeClaimer(1);

    // Claim as slot 0.
    switch (thunk.tryForce(me)) {
        .claimed => {},
        else => return error.UnexpectedOutcome,
    }
    // Slot 1 hits .busy and enrolls.
    switch (thunk.tryForce(other)) {
        .busy => {},
        else => return error.UnexpectedOutcome,
    }

    var woken: std.atomic.Value(u32) = .init(0);
    const WaiterHarness = struct {
        waiter: Waiter,
        woken: *std.atomic.Value(u32),
        fn wake(w: *Waiter) void {
            const self: *@This() = @fieldParentPtr("waiter", w);
            _ = self.woken.fetchAdd(1, .acq_rel);
        }
    };
    var ws: [3]WaiterHarness = .{
        .{ .waiter = .{ .wake_fn = WaiterHarness.wake }, .woken = &woken },
        .{ .waiter = .{ .wake_fn = WaiterHarness.wake }, .woken = &woken },
        .{ .waiter = .{ .wake_fn = WaiterHarness.wake }, .woken = &woken },
    };
    try std.testing.expect(thunk.enrollWaiter(&ws[0].waiter));
    try std.testing.expect(thunk.enrollWaiter(&ws[1].waiter));
    try std.testing.expect(thunk.enrollWaiter(&ws[2].waiter));

    thunk.resolve(Value.int(42));
    try std.testing.expectEqual(@as(u32, 3), woken.load(.acquire));
}

test "thunk: enrollWaiter refuses to enroll on already-resolved thunk" {
    var thunk = Thunk.init(Value.null_val);
    const me = makeClaimer(0);

    switch (thunk.tryForce(me)) {
        .claimed => {},
        else => return error.UnexpectedOutcome,
    }
    thunk.resolve(Value.int(7));

    const WaiterHarness = struct {
        waiter: Waiter,
        fn wake(_: *Waiter) void {}
    };
    var w: WaiterHarness = .{ .waiter = .{ .wake_fn = WaiterHarness.wake } };
    try std.testing.expect(!thunk.enrollWaiter(&w.waiter));
}

test "thunk: different fibers see .busy, not blackhole" {
    // Distinct claimers (different fiber ids) must not falsely report
    // recursion when one touches a thunk the other claimed.
    var thunk = Thunk.init(Value.null_val);
    const slot_a = makeClaimer(0);
    const slot_b = makeClaimer(1);

    switch (thunk.tryForce(slot_a)) {
        .claimed => {},
        else => return error.UnexpectedOutcome,
    }
    switch (thunk.tryForce(slot_b)) {
        .busy => {},
        .blackhole => return error.UnexpectedBlackhole,
        else => return error.UnexpectedOutcome,
    }
}

test "thunk: errored caches error and replays on next force" {
    const allocator = std.testing.allocator;
    var failure_store = failure.FailureStore.init(allocator);
    defer failure_store.deinit();
    var thunk = Thunk.init(Value.null_val);
    const me = makeClaimer(0);

    switch (thunk.tryForce(me)) {
        .claimed => {},
        else => return error.UnexpectedOutcome,
    }
    const failure_ref = failure_store.captureOrigin(error.NixThrow, "bad value", &.{});
    thunk.markErrored(failure_ref);

    switch (thunk.tryForce(makeClaimer(1))) {
        .errored => |got| {
            try std.testing.expectEqual(@as(anyerror, error.NixThrow), got.err());
            switch (got.record().?.*) {
                .origin => |origin| try std.testing.expectEqualStrings("bad value", origin.message),
                .context => return error.ExpectedOrigin,
            }
        },
        else => return error.ExpectedErroredOutcome,
    }
    // Replay is idempotent.
    switch (thunk.tryForce(makeClaimer(2))) {
        .errored => |got| try std.testing.expectEqual(@as(anyerror, error.NixThrow), got.err()),
        else => return error.ExpectedErroredOutcome,
    }
}

test "thunk: errored wakes enrolled waiters" {
    var thunk = Thunk.init(Value.null_val);

    const Failer = struct {
        fn run(th: *Thunk, claimed_signal: *std.atomic.Value(u8), go: *std.atomic.Value(u8)) void {
            switch (th.tryForce(makeClaimer(0))) {
                .claimed => {},
                else => return,
            }
            claimed_signal.store(1, .release);
            while (go.load(.acquire) == 0) std.atomic.spinLoopHint();
            th.markErrored(FailureRef.degraded(error.NixThrow));
        }
    };

    var claimed_signal: std.atomic.Value(u8) = .init(0);
    var go: std.atomic.Value(u8) = .init(0);
    var t = try std.Thread.spawn(.{}, Failer.run, .{ &thunk, &claimed_signal, &go });

    while (claimed_signal.load(.acquire) == 0) std.atomic.spinLoopHint();

    switch (thunk.tryForce(makeClaimer(0x10000000))) {
        .busy => {},
        else => return error.ExpectedBusy,
    }

    var signaled: std.atomic.Value(u8) = .init(0);
    const WaiterHarness = struct {
        waiter: Waiter,
        signaled: *std.atomic.Value(u8),
        fn wake(w: *Waiter) void {
            const self: *@This() = @fieldParentPtr("waiter", w);
            self.signaled.store(1, .release);
        }
    };
    var w: WaiterHarness = .{ .waiter = .{ .wake_fn = WaiterHarness.wake }, .signaled = &signaled };
    try std.testing.expect(thunk.enrollWaiter(&w.waiter));

    go.store(1, .release);
    while (signaled.load(.acquire) == 0) std.atomic.spinLoopHint();
    t.join();

    switch (thunk.tryForce(makeClaimer(0x10000000))) {
        .errored => {},
        else => return error.ExpectedErroredOutcome,
    }
}

test "thunk: reset wakes waiters and lets them retry" {
    var thunk = Thunk.init(Value.null_val);

    const Failer = struct {
        fn run(th: *Thunk, claimed_signal: *std.atomic.Value(u8), go: *std.atomic.Value(u8)) void {
            switch (th.tryForce(makeClaimer(0))) {
                .claimed => {},
                else => return,
            }
            claimed_signal.store(1, .release);
            while (go.load(.acquire) == 0) std.atomic.spinLoopHint();
            th.reset();
        }
    };

    var claimed_signal: std.atomic.Value(u8) = .init(0);
    var go: std.atomic.Value(u8) = .init(0);
    var t = try std.Thread.spawn(.{}, Failer.run, .{ &thunk, &claimed_signal, &go });

    while (claimed_signal.load(.acquire) == 0) std.atomic.spinLoopHint();

    switch (thunk.tryForce(makeClaimer(0x10000000))) {
        .busy => {},
        else => return error.ExpectedBusy,
    }

    var signaled: std.atomic.Value(u8) = .init(0);
    const WaiterHarness = struct {
        waiter: Waiter,
        signaled: *std.atomic.Value(u8),
        fn wake(w: *Waiter) void {
            const self: *@This() = @fieldParentPtr("waiter", w);
            self.signaled.store(1, .release);
        }
    };
    var w: WaiterHarness = .{ .waiter = .{ .wake_fn = WaiterHarness.wake }, .signaled = &signaled };
    try std.testing.expect(thunk.enrollWaiter(&w.waiter));

    go.store(1, .release);
    while (signaled.load(.acquire) == 0) std.atomic.spinLoopHint();
    t.join();

    // After reset, the thunk is back to .unresolved — a fresh tryForce
    // should claim it.
    switch (thunk.tryForce(makeClaimer(0x10000000))) {
        .claimed => {},
        else => return error.ExpectedClaimedAfterReset,
    }
}

test "the created-tsc probe follows the build flag on every supported arch" {
    if (!build_options.prof_main) return error.SkipZigTest;
    if (!timebase.supported) return error.SkipZigTest;
    try std.testing.expect(created_tsc_enabled);
    // `CreatedTsc` is `void` while the gate is off, so the value check must
    // not be analyzed in that state.
    if (comptime created_tsc_enabled) try std.testing.expect(nowCreatedTsc() != 0);
}
