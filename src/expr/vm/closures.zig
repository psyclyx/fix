//! Closure creation and upvalue capture, bytecode/deferred thunk materialisation
//! from capture descriptors (with trivial-body short-circuits), and function calls
//! (doCall / callValue / doCallN, tail calls, partial applications).
const std = @import("std");
const vm_mod = @import("context.zig");
const rt_builtins = @import("runtime").builtins;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const ObjectHeap = @import("runtime").heap.ObjectHeap;
const ChunkId = types.ChunkId;
const ObjectId = types.ObjectId;
const chunk = @import("../bytecode.zig").chunk;
const Chunk = chunk.Chunk;
const heap_mod = @import("runtime").heap;
const Closure = heap_mod.Closure;
const BytecodeThunk = @import("runtime").thunk.BytecodeThunk;
const Thunk = @import("runtime").thunk.Thunk;
const deferred_mod = @import("../compiler/deferred_table.zig");

const access = @import("access.zig");
const debug = @import("debug.zig");
const errors = @import("errors.zig");
const stack = @import("stack.zig");
const trace = @import("trace.zig");
const force = @import("force.zig");
const force_speculate = @import("force_speculate.zig");
const trace_log = @import("trace_log.zig");
const prof = @import("../probe.zig").prof;
const prof_census = @import("../probe.zig").prof_census;
const run_mod = @import("run.zig");

const VM = vm_mod.VM;
const Frame = vm_mod.Frame;
const readU16 = vm_mod.readU16;

// ---- closures ----

pub inline fn getClosureById(self: *VM, closure_id: ObjectId) !Closure {
    return self.heap.getClosure(closure_id);
}

pub fn makeClosure(self: *VM, chunk_id: ChunkId, upvalue_count: u16) !void {
    if (upvalue_count == 0) return stack.push(self, Value.function(chunk_id));
    const start = self.sp - upvalue_count;
    const id = try self.heap.addClosure(chunk_id, self.stack[start..self.sp]);
    self.sp = start;
    try stack.push(self, Value.closure(id));
}

pub const ClosureRef = struct {
    chunk_id: ChunkId,
    upvalues: []const Value,
    owner: ?ObjectId,
};

pub inline fn closureRef(self: *VM, value: Value) !ClosureRef {
    if (value.isFunction()) return .{ .chunk_id = value.asFunctionChunkId(), .upvalues = &.{}, .owner = null };
    if (!value.isClosure()) return error.NotCallable;
    const owner = value.asObjectId();
    const closure = try getClosureById(self, owner);
    return .{ .chunk_id = closure.chunk_id, .upvalues = closure.upvalues, .owner = owner };
}

pub fn stageCaptureDescriptors(self: *VM, descriptors: []const u8, frame: *const Frame) !u16 {
    const upvalue_count = descriptors.len / 3;
    const stack_cap: u32 = @intCast(types.vm_stack_capacity);
    if (upvalue_count > @as(usize, stack_cap - self.sp)) return error.StackOverflow;

    const current_upvalues = frame.upvalues;
    var out_index = self.sp;
    var i: usize = 0;
    while (i < descriptors.len) : (i += 3) {
        const capture_index = readU16(descriptors, i + 1);
        const captured = switch (descriptors[i]) {
            0 => self.stack[frame.frame_base + capture_index],
            1 => (current_upvalues orelse return error.MissingClosure)[capture_index],
            else => return error.InvalidBytecode,
        };
        self.stack[out_index] = captured;
        out_index += 1;
    }

    self.sp = out_index;
    return @intCast(upvalue_count);
}

pub fn fillCaptureValues(self: *VM, descriptors: []const u8, frame: *const Frame, out: []Value) !void {
    std.debug.assert(out.len == descriptors.len / 3);

    const current_upvalues = frame.upvalues;
    var out_index: usize = 0;
    var i: usize = 0;
    while (i < descriptors.len) : (i += 3) {
        const capture_index = readU16(descriptors, i + 1);
        out[out_index] = switch (descriptors[i]) {
            0 => self.stack[frame.frame_base + capture_index],
            1 => (current_upvalues orelse return error.MissingClosure)[capture_index],
            else => return error.InvalidBytecode,
        };
        out_index += 1;
    }
}

pub fn makeClosureFromCaptures(self: *VM, chunk_id: ChunkId, descriptors: []const u8, frame: *const Frame) !void {
    if (descriptors.len == 0) return stack.push(self, Value.function(chunk_id));
    if (self.incremental == null) {
        const pending = try self.heap.beginClosure(chunk_id, descriptors.len / 3);
        errdefer self.heap.rollbackClosure(pending);
        try fillCaptureValues(self, descriptors, frame, self.heap.pendingClosureUpvalues(pending));
        return stack.push(self, Value.closure(self.heap.commitClosure(pending)));
    }
    const upvalue_count = try stageCaptureDescriptors(self, descriptors, frame);
    try makeClosure(self, chunk_id, upvalue_count);
}

/// Materialise a `.deferred` thunk (lazy per-attr compilation): gather
/// the enclosing-scope snapshot into the thunk's `env` from the capture
/// descriptors (exactly as a bytecode thunk gathers upvalues), tagged
/// with `deferred_id`. The body is compiled on first force. Not
/// speculatively submitted — deferred thunks are pull-only.
pub fn makeDeferredThunkFromCaptures(self: *VM, deferred_id: u32, descriptors: []const u8, frame: *const Frame) !void {
    const count = descriptors.len / 3;
    if (count > deferred_mod.max_scope_size) return error.InvalidBytecode;
    var buf: [deferred_mod.max_scope_size]Value = undefined;
    try fillCaptureValues(self, descriptors, frame, buf[0..count]);
    const id = try self.heap.addDeferredThunk(deferred_id, buf[0..count]);
    try stack.push(self, Value.thunk(id));
}

pub fn makeBytecodeThunkFromCaptures(self: *VM, chunk_id: ChunkId, descriptors: []const u8, frame: *const Frame) !void {
    const t = prof.start(.make_bytecode_thunk);
    defer prof.end(.make_bytecode_thunk, t);
    // Read the trivial classification + `body_is_substantial` from the
    // registry's dense slot — the Chunk itself is only dereferenced by
    // the one arm that needs its code (`closure_cap`).
    const slot = self.registry.slot(chunk_id) orelse return error.InvalidChunk;

    // Trivial-body short-circuit: fast single-byte tag check skips the payload
    // load and 7-way jump table on the common `.none` path.
    if (slot.trivial_tag != .none) {
        return switch (slot.trivial_tag) {
            .identity_upvalue => shortCircuitIdentityUpvalue(self, descriptors, frame, slot.trivial_payload.identity_upvalue),
            .closure_zero => makeClosure(self, slot.trivial_payload.closure_zero, 0),
            .closure_captures => blk: {
                const info = slot.trivial_payload.closure_captures;
                const inner = slot.ptr.code[info.inner_descriptors_offset..][0..info.inner_descriptors_len];
                break :blk shortCircuitClosureCaptures(self, info.closure_chunk_id, inner, descriptors, frame);
            },
            .builtins => stack.push(self, self.builtins),
            .literal => stack.push(self, slot.trivial_payload.literal),
            .attr_access => shortCircuitAttrAccess(self, descriptors, frame, slot.trivial_payload.attr_access, chunk_id),
            .none => unreachable,
        };
    }

    const id = try captureBytecodeThunk(self, chunk_id, descriptors, frame);
    recordBytecodeThunkCreate(self, id, frame, chunk_id);
    if (!self.solo and force_speculate.shouldSpeculateBytecodeSlot(self, slot)) {
        // Priority inheritance (`FIX_RESCUE`): a speculative fiber that a
        // demand fiber actually parked on routes its substantial sub-work to
        // the URGENT lane so idle workers help clear the critical subtree
        // instead of queuing behind speculative junk. Helpers already running
        // demand urgent fan-outs stay out of this path so they don't flood the
        // urgent queue with speculative creations.
        const ok = if (self.speculation.demand_rescue.load(.monotonic) != 0 and !self.speculation.in_urgent_task)
            self.workers.submitUrgentThunk(id, self.workerId())
            // Novelty routing (`FIX_SPEC_NOVEL`): the first-ever speculative
            // instance of this chunk goes to the high-priority novel lane.
        else if (self.workers.novelSpeculationEnabled() and self.registry.markSpecSubmitted(chunk_id))
            self.workers.submitNovelThunk(id, self.workerId())
        else
            self.workers.submitSpeculativeThunk(id, self.workerId());
        // Coverage census (`-Dprof-main`): this bytecode-thunk submit path is
        // ON (gated on body_is_substantial, not eager) — stamp it so the
        // `claimed_by_main` disposition split isn't mis-attributed as
        // never-submitted.
        if (comptime prof.enabled) self.heap.getThunkAssumeValid(id).noteSpecSubmitted(ok);
    }
    try stack.push(self, Value.thunk(id));
}

/// Does `callee` unconditionally force its next argument to WHNF before any
/// other error or effect? True for strict closures, strict arity-1 builtins,
/// saturated strict builtin-closures / partial applications whose earlier
/// arguments are already WHNF, and 1-level forwarding closures (`x: f x`).
pub fn calleeForcesArg(self: *VM, callee: Value) bool {
    if (callee.isNixClosure()) {
        const cl = closureRef(self, callee) catch return false;
        const slot = self.registry.slot(cl.chunk_id) orelse return false;
        if (slot.strict_param) return true;
        // Forwarding `x: f x`: forces x iff the captured `f` (an upvalue we
        // hold here) forces its own argument. One level — enough to catch
        // wrappers around directly-strict functions and arity-1 builtins.
        if (slot.strictViaUpvalue()) |idx| {
            if (idx < cl.upvalues.len) {
                const f = cl.upvalues[idx];
                if (f.isNixClosure()) {
                    const fcl = closureRef(self, f) catch return false;
                    const fslot = self.registry.slot(fcl.chunk_id) orelse return false;
                    return fslot.strict_param;
                }
                if (f.isBuiltin()) return rt_builtins.strictArity1(@fromBackingInt(@intCast(f.asBuiltinId())));
            }
        }
        return false;
    }
    if (callee.isBuiltin()) {
        return rt_builtins.strictArity1(@fromBackingInt(@intCast(callee.asBuiltinId())));
    }
    if (callee.isBuiltinClosure()) {
        const bc = self.heap.getBuiltinClosure(callee.asObjectId()) catch return false;
        const bid: rt_builtins.BuiltinId = @fromBackingInt(@intCast(bc.builtin_id));
        if (bc.args.len + 1 != rt_builtins.arity(bid)) return false;
        if (!rt_builtins.strictLastArg(bid)) return false;
        for (bc.args) |a| {
            if (a.isThunk()) return false;
        }
        // These check their arg 0 before forcing the last one, so that check
        // must be known to pass. (A `__functor` set is conservatively
        // rejected.)
        switch (bid) {
            .all, .any, .concatMap, .partition, .groupBy, .foldlStrict => switch (bc.args[0].kind()) {
                .closure, .builtin, .builtin_closure, .partial_app => {},
                else => return false,
            },
            // These check arg 0 is a string without context first.
            .catAttrs, .unsafeGetAttrPos, .hashString => if (!bc.args[0].isString() and !bc.args[0].isHeapString()) return false,
            else => {},
        }
        return true;
    }
    if (callee.isPartialApp()) {
        const pa = self.heap.getPartialApp(callee.asObjectId()) catch return false;
        if (!pa.func.isNixClosure()) return false;
        const cl = closureRef(self, pa.func) catch return false;
        const ch = self.registry.get(cl.chunk_id) orelse return false;
        if (pa.args.len + 1 != ch.arity or pa.args.len >= 8) return false;
        if ((ch.strict_params & (@as(u8, 1) << @as(u3, @intCast(pa.args.len)))) == 0) return false;
        for (pa.args) |a| {
            if (a.isThunk()) return false;
        }
        return true;
    }
    return false;
}

/// Evaluate an `thunk_arg` argument eagerly to a value (used when the
/// callee forces it). Stages the captured upvalues onto the stack below
/// a fresh frame, runs the argument chunk, then replaces the staged
/// upvalues with the resulting value. No thunk is allocated.
pub fn evalArgEager(self: *VM, chunk_id: ChunkId, descriptors: []const u8, frame: *const Frame) !void {
    const ch = self.registry.get(chunk_id) orelse return error.InvalidChunk;
    const base = self.sp;
    const upvalue_count = try stageCaptureDescriptors(self, descriptors, frame);
    const upvalues = self.stack[base .. base + upvalue_count];
    // Counts as a call level: fix evaluates a strict argument eagerly here,
    // *before* the callee's frame is pushed, whereas Nix (lazy) forces the
    // argument thunk from inside the callee's body — one call-depth deeper.
    // Marking this eager evaluation `is_call` restores that level so the
    // logical call depth matches Nix's `max-call-depth` accounting (e.g.
    // `f (f 0)` reaches depth 2). It pushes-and-pops within this call, so
    // sequential eager arguments do not accumulate depth.
    const result = try runIsolatedFrame(self, ch, chunk_id, 0, upvalues, null, true);
    self.sp = base; // drop the staged upvalues
    try stack.push(self, result);
}

/// Materialise a bytecode thunk from capture descriptors. Small captures
/// (<= inline_capacity) are filled into a stack buffer and stored inline in
/// the thunk (no `values`-store range); wider captures fill the heap's
/// reserved range directly.
fn captureBytecodeThunk(self: *VM, chunk_id: ChunkId, descriptors: []const u8, frame: *const Frame) !types.ObjectId {
    const count = descriptors.len / 3;
    if (comptime prof.enabled) {
        if (self.workerId() == 0) switch (count) {
            0 => prof_census.thunk_ups0 += 1,
            1 => prof_census.thunk_ups1 += 1,
            2 => prof_census.thunk_ups2 += 1,
            else => prof_census.thunk_ups3plus += 1,
        };
    }
    if (count <= BytecodeThunk.inline_capacity) {
        var buf: [BytecodeThunk.inline_capacity]Value = undefined;
        try fillCaptureValues(self, descriptors, frame, buf[0..count]);
        return self.heap.addBytecodeThunk(chunk_id, buf[0..count]);
    }
    const pending = try self.heap.beginBytecodeThunk(chunk_id, count);
    errdefer self.heap.rollbackBytecodeThunk(pending);
    try fillCaptureValues(self, descriptors, frame, self.heap.pendingBytecodeThunkUpvalues(pending));
    return self.heap.commitBytecodeThunk(pending);
}

/// Resolve capture descriptor `idx` to its Value against the current
/// frame. Descriptors are (kind:1, index:2) triples — same resolution
/// `fillCaptureValues` does.
inline fn resolveDescriptorValue(self: *VM, descriptors: []const u8, frame: *const Frame, idx: u16) !Value {
    const offset: usize = @as(usize, idx) * 3;
    if (offset + 3 > descriptors.len) return error.InvalidBytecode;
    const capture_index = readU16(descriptors, offset + 1);
    return switch (descriptors[offset]) {
        0 => self.stack[frame.frame_base + capture_index],
        1 => blk: {
            const upvalues = frame.upvalues orelse return error.MissingClosure;
            break :blk upvalues[capture_index];
        },
        else => error.InvalidBytecode,
    };
}

/// Push the value of capture descriptor `idx` directly without
/// constructing a thunk (`x: x`-shaped trivial bodies).
inline fn shortCircuitIdentityUpvalue(self: *VM, descriptors: []const u8, frame: *const Frame, idx: u16) !void {
    return stack.push(self, try resolveDescriptorValue(self, descriptors, frame, idx));
}

/// Build a frameless `attr_access` thunk for a `someUpvalue.attr` body:
/// resolve the base attrset from the descriptor and bake (base, name).
/// Forcing it later runs `getAttrValue` with no frame/dispatch.
inline fn shortCircuitAttrAccess(self: *VM, descriptors: []const u8, frame: *const Frame, aa: chunk.AttrAccessShape, chunk_id: ChunkId) !void {
    const base = try resolveDescriptorValue(self, descriptors, frame, aa.upvalue_index);
    const id = try self.heap.addNamedThunk(Thunk.initAttrAccess(base, aa.name), ObjectHeap.attr_access_code_tag | aa.name, &.{base}, 0);
    recordBytecodeThunkCreate(self, id, frame, chunk_id);
    return stack.push(self, Value.thunk(id));
}

/// `thunk_attr`: the compile-time-elided form of the attr_access shape — one
/// descriptor resolves the base, the thunk is frameless attr access over it.
pub fn makeAttrAccessThunk(self: *VM, descriptors: []const u8, name: types.InternId, frame: *const Frame) !void {
    const base = try resolveDescriptorValue(self, descriptors, frame, 0);
    const id = try self.heap.addNamedThunk(Thunk.initAttrAccess(base, name), ObjectHeap.attr_access_code_tag | name, &.{base}, 0);
    recordBytecodeThunkCreate(self, id, frame, frame.chunk_id);
    return stack.push(self, Value.thunk(id));
}

/// Compose outer + inner descriptors and build the closure directly,
/// skipping the wrapping bytecode thunk. Inner descriptors are all
/// kind=upvalue (classifier guarantee), so each inner upvalue resolves
/// to `outer_descriptors[inner_idx]` evaluated against the outer frame.
inline fn shortCircuitClosureCaptures(
    self: *VM,
    cl_chunk_id: ChunkId,
    inner_descriptors: []const u8,
    outer_descriptors: []const u8,
    frame: *const Frame,
) !void {
    const k = inner_descriptors.len / 3;
    if (k == 0) return stack.push(self, Value.function(cl_chunk_id));
    const current_upvalues = frame.upvalues;
    if (self.incremental == null) {
        const pending = try self.heap.beginClosure(cl_chunk_id, k);
        errdefer self.heap.rollbackClosure(pending);
        const out = self.heap.pendingClosureUpvalues(pending);
        var out_idx: usize = 0;
        var i: usize = 0;
        while (i < inner_descriptors.len) : (i += 3) {
            const inner_idx = readU16(inner_descriptors, i + 1);
            const outer_off: usize = @as(usize, inner_idx) * 3;
            if (outer_off + 3 > outer_descriptors.len) return error.InvalidBytecode;
            const outer_kind = outer_descriptors[outer_off];
            const outer_idx = readU16(outer_descriptors, outer_off + 1);
            out[out_idx] = switch (outer_kind) {
                0 => self.stack[frame.frame_base + outer_idx],
                1 => (current_upvalues orelse return error.MissingClosure)[outer_idx],
                else => return error.InvalidBytecode,
            };
            out_idx += 1;
        }
        return stack.push(self, Value.closure(self.heap.commitClosure(pending)));
    }
    const stack_cap: u32 = @intCast(types.vm_stack_capacity);
    if (k > @as(usize, stack_cap - self.sp)) return error.StackOverflow;

    var out_index = self.sp;
    var i: usize = 0;
    while (i < inner_descriptors.len) : (i += 3) {
        // Classifier guarantees inner kind == 1 (upvalue); the
        // descriptor's index field selects which outer descriptor to
        // re-evaluate.
        const inner_idx = readU16(inner_descriptors, i + 1);
        const outer_off: usize = @as(usize, inner_idx) * 3;
        if (outer_off + 3 > outer_descriptors.len) return error.InvalidBytecode;
        const outer_kind = outer_descriptors[outer_off];
        const outer_idx = readU16(outer_descriptors, outer_off + 1);
        const value: Value = switch (outer_kind) {
            0 => self.stack[frame.frame_base + outer_idx],
            1 => (current_upvalues orelse return error.MissingClosure)[outer_idx],
            else => return error.InvalidBytecode,
        };
        self.stack[out_index] = value;
        out_index += 1;
    }
    self.sp = out_index;
    return makeClosure(self, cl_chunk_id, @intCast(k));
}

inline fn recordBytecodeThunkCreate(self: *VM, id: types.ObjectId, frame: *const Frame, chunk_id: ChunkId) void {
    if (comptime !vm_mod.thunks_log_enabled) return;
    if (self.thunk_trace) |tt| {
        const fiber_id = self.executionContextConst().claimer_id & 0x00FFFFFF;
        const substantial = if (self.registry.slot(chunk_id)) |slot| slot.body_is_substantial else false;
        tt.recordCreate(id, self.workerId(), fiber_id, frame.chunk_id, @intCast(frame.ip), .bytecode, chunk_id, substantial);
    }
}

// ---- calls ----

/// Hard cap on merged-chain arity; see `types.max_uncurry_arity`. Used
/// to size the on-stack arg buffers in the PAP machinery below.
const max_uncurry_arity: u16 = types.max_uncurry_arity;

/// Eagerly force the must-force arg positions (`ch.strict_params`) of a
/// saturated uncurried call, in place on the stack at `args_base..+n`.
/// The body forces these regardless (sound must-force analysis), so this
/// is value-preserving; doing it before the body runs recovers the
/// single-param eager-arg optimization for the multi-param case and stops
/// lazy-thunk chains from accumulating in accumulator-style recursion.
pub inline fn forceStrictArgs(self: *VM, ch: *const Chunk, args_base: u32, n: u16) !void {
    var mask = ch.strict_params;
    while (mask != 0) {
        const i = @ctz(mask);
        mask &= mask - 1;
        if (i >= n) break;
        const idx = args_base + i;
        self.stack[idx] = try force.forceValue(self, self.stack[idx]);
    }
}

pub inline fn doCall(self: *VM, callee: Value, arg: Value) !void {
    const t = prof.start(.do_call);
    defer prof.end(.do_call, t);
    // Fast path: 1-arg Nix closure pushes the argument and frame directly with
    // no forcing and no heap allocation (cannot trigger GC), inlined right into
    // `opCall`. All other callees stay out-of-line in `doCallSlow`.
    if (callee.isNixClosure()) {
        const closure = try closureRef(self, callee);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 1) {
            try stack.push(self, arg); // arg is first local
            return stack.pushFrame(self, ch, closure.chunk_id, 1, closure.upvalues, closure.owner, true);
        }
        const id = try self.heap.addPartialApp(callee, &.{arg});
        return stack.push(self, Value.partialApp(id));
    }
    return doCallSlow(self, callee, arg);
}

noinline fn doCallSlow(self: *VM, callee: Value, arg: Value) anyerror!void {
    // GC: root callee+arg for the call — they were popped off the
    // operand stack into Zig locals, so a force inside the call must not sweep
    // them. See callValue / force.RootScope. Compiles away w/o GC.
    const gc_roots = force.rootsBegin(self);
    defer force.rootsEnd(self, gc_roots);
    force.rootKeep(self, callee);
    force.rootKeep(self, arg);
    if (callee.isPartialApp()) {
        try applyToPartial(self, callee, arg);
    } else if (callee.isBuiltin()) {
        try stack.push(self, try access.applyBuiltin(self, callee.asBuiltinId(), &.{arg}));
    } else if (callee.isBuiltinClosure()) {
        try stack.push(self, try access.applyBuiltinClosure(self, callee, arg));
    } else if (callee.isAttrs()) {
        const callable = try access.callAttrFunctor(self, callee);
        try doCall(self, callable, arg);
    } else return trace.notCallableError(self, callee);
}

/// Apply one argument to a partial-application value (control-transfer
/// flavor, used by `doCall`/`call_n` fold). Extends the PAP if still
/// under-applied, otherwise stages all args and pushes a frame so the
/// underlying body runs (its result lands on the caller's stack exactly
/// as a normal `call` would).
fn applyToPartial(self: *VM, pap: Value, arg: Value) !void {
    const pa = try self.heap.getPartialApp(pap.asObjectId());
    const closure = try closureRef(self, pa.func);
    const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
    const have: u16 = @intCast(pa.args.len);
    if (have + 1 < ch.arity) {
        var buf: [max_uncurry_arity]Value = undefined;
        @memcpy(buf[0..pa.args.len], pa.args);
        buf[pa.args.len] = arg;
        const id = try self.heap.addPartialApp(pa.func, buf[0 .. pa.args.len + 1]);
        return stack.push(self, Value.partialApp(id));
    }
    // Saturated: stage args + the final one, run the body in a fresh frame.
    const args_base = self.sp;
    for (pa.args) |a| try stack.push(self, a);
    try stack.push(self, arg);
    try forceStrictArgs(self, ch, args_base, ch.arity);
    try stack.pushFrame(self, ch, closure.chunk_id, ch.arity, closure.upvalues, closure.owner, true);
}

pub inline fn doTailCall(self: *VM, callee: Value, arg: Value) !void {
    const t = prof.start(.do_tail_call);
    defer prof.end(.do_tail_call, t);
    // Fast path: 1-arg Nix closure replaces the current frame with no forcing
    // or heap allocation (cannot trigger GC).
    if (callee.isNixClosure()) {
        const closure = try closureRef(self, callee);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 1) {
            return replaceCurrentFrame(self, ch, closure.chunk_id, arg, closure.upvalues, closure.owner);
        }
        const id = try self.heap.addPartialApp(callee, &.{arg});
        return stack.push(self, Value.partialApp(id));
    }
    return doTailCallSlow(self, callee, arg);
}

noinline fn doTailCallSlow(self: *VM, callee: Value, arg: Value) anyerror!void {
    // GC: `arg` and the walked `current` are held in Zig locals across
    // forcing calls (applyToPartial/applyBuiltin*/callAttrFunctor) — none are on
    // the operand stack here — so root them. `current` is re-rooted after each
    // functor hop. Compiles away w/o GC.
    const gc_roots = force.rootsBegin(self);
    defer force.rootsEnd(self, gc_roots);
    force.rootKeep(self, arg);
    var current = callee;
    force.rootKeep(self, current);
    while (true) {
        switch (current.kind()) {
            .closure => {
                const closure = try closureRef(self, current);
                const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
                if (ch.arity != 1) {
                    const id = try self.heap.addPartialApp(current, &.{arg});
                    return stack.push(self, Value.partialApp(id));
                }
                try replaceCurrentFrame(self, ch, closure.chunk_id, arg, closure.upvalues, closure.owner);
                return;
            },
            .partial_app => {
                try applyToPartial(self, current, arg);
                return;
            },
            .builtin => {
                try stack.push(self, try access.applyBuiltin(self, current.asBuiltinId(), &.{arg}));
                return;
            },
            .builtin_closure => {
                try stack.push(self, try access.applyBuiltinClosure(self, current, arg));
                return;
            },
            .attrs => {
                current = try access.callAttrFunctor(self, current);
                force.rootKeep(self, current);
            },
            else => return trace.notCallableError(self, current),
        }
    }
}

pub inline fn replaceCurrentFrame(self: *VM, ch: *const Chunk, chunk_id: types.ChunkId, arg: Value, upvalues: []const Value, upvalue_owner: ?ObjectId) !void {
    if (ch.local_count == 0) return error.InvalidCallFrame;

    const stack_cap: u32 = @intCast(types.vm_stack_capacity);
    const frame = stack.currentFrame(self);
    // Tail call: the frame is reused rather than unwound, so the logical
    // call chain deepens by one without growing the physical frame stack.
    // Bump-and-check keeps otherwise-unbounded tail recursion (and
    // self-application like `(x: x x)(x: x x)`) bounded, exactly as Nix's
    // `max-call-depth` does.
    const new_depth = frame.call_depth + 1;
    if (new_depth > self.policy.max_call_depth) return trace.callDepthExceeded(self);
    const frame_base = frame.frame_base;
    const arg_end = frame_base + 1;
    if (arg_end > stack_cap) return error.StackOverflow;
    self.stack[frame_base] = arg;

    const reserved = @as(u32, ch.local_count) - 1;
    if (reserved != 0) {
        if (reserved > stack_cap - arg_end) return error.StackOverflow;
        const new_sp = arg_end + reserved;
        @memset(self.stack[@intCast(arg_end)..@intCast(new_sp)], Value.null_val);
        self.sp = new_sp;
    } else {
        self.sp = arg_end;
    }

    frame.* = .{
        .chunk_ptr = ch,
        .chunk_id = chunk_id,
        .ip = 0,
        .frame_base = frame_base,
        .local_count = ch.local_count,
        .upvalues = upvalues,
        .upvalue_owner = upvalue_owner,
        .call_depth = new_depth,
    };
    debug.checkFrameSync(self, frame, self.executableCode(chunk_id, ch), "replaceCurrentFrame");
    trace_log.framePush(self.vm_trace, self.workerId(), self.frames_len, chunk_id, frame_base);
}

/// Like `replaceCurrentFrame` but for an uncurried (arity>1) callee:
/// `args` (length == ch.arity) are the new frame's first locals. The
/// args currently live at the top of the stack at `args_base..args_base+n`
/// (the caller has already removed the callee). They're copied down to the
/// reused frame's base and the frame is re-pointed at `ch` with ip=0.
fn replaceCurrentFrameMulti(self: *VM, ch: *const Chunk, chunk_id: types.ChunkId, args_base: u32, n: u16, upvalues: []const Value, upvalue_owner: ?ObjectId) !void {
    if (ch.local_count < n) return error.InvalidCallFrame;
    const stack_cap: u32 = @intCast(types.vm_stack_capacity);
    const frame = stack.currentFrame(self);
    // Tail call — see `replaceCurrentFrame`: reused frame, logical depth +1.
    const new_depth = frame.call_depth + 1;
    if (new_depth > self.policy.max_call_depth) return trace.callDepthExceeded(self);
    const frame_base = frame.frame_base;
    // Copy the n args down to the frame base. dst (frame_base) <= src
    // (args_base) and we copy ascending, so any overlap is safe.
    var j: u32 = 0;
    while (j < n) : (j += 1) self.stack[frame_base + j] = self.stack[args_base + j];

    const arg_end = frame_base + n;
    const reserved = @as(u32, ch.local_count) - n;
    if (reserved > stack_cap - arg_end) return error.StackOverflow;
    const new_sp = arg_end + reserved;
    @memset(self.stack[@intCast(arg_end)..@intCast(new_sp)], Value.null_val);
    self.sp = new_sp;

    frame.* = .{
        .chunk_ptr = ch,
        .chunk_id = chunk_id,
        .ip = 0,
        .frame_base = frame_base,
        .local_count = ch.local_count,
        .upvalues = upvalues,
        .upvalue_owner = upvalue_owner,
        .call_depth = new_depth,
    };
    debug.checkFrameSync(self, frame, self.executableCode(chunk_id, ch), "replaceCurrentFrameMulti");
    trace_log.framePush(self.vm_trace, self.workerId(), self.frames_len, chunk_id, frame_base);
}

/// Tail self-recursion frame reuse: `chunk_ptr`, `chunk_id`, `local_count`,
/// `upvalues`, and `upvalue_owner` are unchanged. Moves `n` arguments from
/// `args_base..args_base+n` down to `frame.frame_base`, clears any remaining
/// local slots, increments `call_depth`, and resets `ip = 0`.
pub inline fn replaceCurrentFrameSelf(self: *VM, frame: *Frame, args_base: u32, n: u32) !void {
    const new_depth = frame.call_depth + 1;
    if (new_depth > self.policy.max_call_depth) return trace.callDepthExceeded(self);
    const frame_base = frame.frame_base;
    if (n == 1) {
        self.stack[frame_base] = self.stack[args_base];
    } else {
        var j: u32 = 0;
        while (j < n) : (j += 1) self.stack[frame_base + j] = self.stack[args_base + j];
    }
    const arg_end = frame_base + n;
    const reserved = frame.local_count - n;
    if (reserved != 0) {
        const new_sp = arg_end + reserved;
        @memset(self.stack[@intCast(arg_end)..@intCast(new_sp)], Value.null_val);
        self.sp = new_sp;
    } else {
        self.sp = arg_end;
    }
    frame.ip = 0;
    frame.call_depth = new_depth;
    trace_log.framePush(self.vm_trace, self.workerId(), self.frames_len, frame.chunk_id, frame_base);
}

/// `call_n`: apply `callee` to `n` args, all already on the stack as
/// `[callee, arg1, ..., argN]` (sp just past argN). Semantically identical
/// to `n` sequential `call`s; the win is the saturated fast path
/// (closure arity == n) which runs the body in ONE frame with no
/// intermediate closure/PAP allocation. Either pushes a frame (control
/// transfer) or pushes a result value — the caller (`opCallN`) dispatches
/// `currentFrame` afterward, which handles both, exactly like `opCall`.
pub fn doCallN(self: *VM, n: u16) !void {
    const base = self.sp - n;
    const callee = self.stack[base - 1];
    if (callee.isNixClosure()) {
        const closure = try closureRef(self, callee);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == n) {
            // Saturated: drop the callee from below the args (shift the
            // args down one slot), then push one frame over the n args.
            // GC: the shift overwrites the callee's stack slot at
            // `base-1`, so once `sp` drops it is no longer a stack root — yet
            // `closure.upvalues` (a raw slice owned by that closure object) is
            // read by `pushFrame` AFTER `forceStrictArgs` forces. Root the
            // callee across the force so the closure (and its upvalue range)
            // survives. Compiles away w/o GC.
            const gc_roots = force.rootsBegin(self);
            defer force.rootsEnd(self, gc_roots);
            force.rootKeep(self, callee);
            var j: u32 = 0;
            while (j < n) : (j += 1) self.stack[base - 1 + j] = self.stack[base + j];
            self.sp -= 1;
            try forceStrictArgs(self, ch, base - 1, n);
            return stack.pushFrame(self, ch, closure.chunk_id, n, closure.upvalues, closure.owner, true);
        }
    }
    // Saturated (or under-applied) builtin: hand all n args to applyBuiltin
    // in one shot instead of folding one at a time — the fold allocates n-1
    // throwaway partial builtin-closures (e.g. `builtins.bitAnd x 3` per
    // filter element). applyBuiltin computes directly when n == arity and
    // makes a single partial when n < arity. The args stay on the operand
    // stack at [base, base+n) — precise GC roots — for the call's duration.
    if (callee.isBuiltin()) {
        const builtin_id = callee.asBuiltinId();
        if (n <= rt_builtins.arity(@fromBackingInt(@intCast(builtin_id)))) {
            const result = try access.applyBuiltin(self, builtin_id, self.stack[base .. base + n]);
            self.sp = base - 1;
            try stack.push(self, result);
            return;
        }
    }
    // General fold: reduce one arg at a time to a value (run-to-completion),
    // then replace [callee, args] with the result. `callValue` is
    // stack-neutral, so the not-yet-consumed args stay put at `base+i`.
    // Keep `acc` on the stack (the consumed-callee slot at base-1) so it is
    // a precise GC root across each `callValue` (which forces).
    var acc = callee;
    var i: u16 = 0;
    while (i < n) : (i += 1) {
        acc = try callValue(self, acc, self.stack[base + i]);
        self.stack[base - 1] = acc;
    }
    self.sp = base - 1;
    try stack.push(self, acc);
}

/// `call_tail_n`: tail-position `call_n`. The saturated closure case
/// reuses the current frame (so deep multi-arg tail recursion doesn't
/// grow the stack); everything else folds to a value (the following
/// `ret` returns it).
pub fn doTailCallN(self: *VM, n: u16) !void {
    const base = self.sp - n;
    const callee = self.stack[base - 1];
    if (callee.isNixClosure()) {
        const closure = try closureRef(self, callee);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == n) {
            try forceStrictArgs(self, ch, base, n);
            return replaceCurrentFrameMulti(self, ch, closure.chunk_id, base, n, closure.upvalues, closure.owner);
        }
    }
    // Same saturated/under-applied builtin shortcut as doCallN — skip the
    // one-arg-at-a-time fold and its throwaway partials.
    if (callee.isBuiltin()) {
        const builtin_id = callee.asBuiltinId();
        if (n <= rt_builtins.arity(@fromBackingInt(@intCast(builtin_id)))) {
            const result = try access.applyBuiltin(self, builtin_id, self.stack[base .. base + n]);
            self.sp = base - 1;
            try stack.push(self, result);
            return;
        }
    }
    var acc = callee;
    var i: u16 = 0;
    while (i < n) : (i += 1) {
        acc = try callValue(self, acc, self.stack[base + i]);
        self.stack[base - 1] = acc;
    }
    self.sp = base - 1;
    try stack.push(self, acc);
}

pub fn callValue(self: *VM, callee: Value, arg: Value) !Value {
    const t = prof.start(.call_value);
    defer prof.end(.call_value, t);
    // GC: root callee+arg for the call's duration — they arrive in Zig
    // locals, so a force inside the call would otherwise sweep them. This is
    // what lets a builtin pass a freshly-produced value (e.g. a partial
    // application, or a user-fn result) into callValue without rooting it
    // itself. Precise.
    const gc_roots = force.rootsBegin(self);
    defer force.rootsEnd(self, gc_roots);
    force.rootKeep(self, callee);
    force.rootKeep(self, arg);
    if (callee.isNixClosure()) {
        const closure = try closureRef(self, callee);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity != 1) {
            // Uncurried closure, one arg → under-applied PAP value.
            const id = try self.heap.addPartialApp(callee, &.{arg});
            return Value.partialApp(id);
        }
        try stack.push(self, arg);
        return runIsolatedFrame(self, ch, closure.chunk_id, 1, closure.upvalues, closure.owner, true);
    }
    if (callee.isPartialApp()) {
        return callValuePartial(self, callee, arg);
    }
    if (callee.isBuiltin()) {
        return access.applyBuiltin(self, callee.asBuiltinId(), &.{arg});
    }
    if (callee.isBuiltinClosure()) {
        return access.applyBuiltinClosure(self, callee, arg);
    }
    if (callee.isAttrs()) {
        const callable = try access.callAttrFunctor(self, callee);
        return callValue(self, callable, arg);
    }
    return trace.notCallableError(self, callee);
}

/// Apply `callee` to two arguments in one step. When `callee` is an uncurried
/// 2-arg Nix closure or a >=2-arg builtin, bypasses the throwaway intermediate
/// `PartialApp` / `BuiltinClosure` allocation that two sequential `callValue`
/// calls would incur (hot in `foldl'`, `sort`, `zipAttrsWith`, `filterSource`).
pub fn callValue2(self: *VM, callee: Value, arg0: Value, arg1: Value) !Value {
    const t = prof.start(.call_value);
    defer prof.end(.call_value, t);
    const gc_roots = force.rootsBegin(self);
    defer force.rootsEnd(self, gc_roots);
    force.rootKeep(self, callee);
    force.rootKeep(self, arg0);
    force.rootKeep(self, arg1);
    if (callee.isNixClosure()) {
        const closure = try closureRef(self, callee);
        const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
        if (ch.arity == 2) {
            const args_base = self.sp;
            try stack.push(self, arg0);
            try stack.push(self, arg1);
            forceStrictArgs(self, ch, args_base, 2) catch |err| {
                self.sp = args_base;
                return err;
            };
            return runIsolatedFrame(self, ch, closure.chunk_id, 2, closure.upvalues, closure.owner, true);
        }
        if (ch.arity == 1) {
            try stack.push(self, arg0);
            const partial = try force.forceValue(self, try runIsolatedFrame(self, ch, closure.chunk_id, 1, closure.upvalues, closure.owner, true));
            return callValue(self, partial, arg1);
        }
        const id = try self.heap.addPartialApp(callee, &.{ arg0, arg1 });
        return Value.partialApp(id);
    } else if (callee.isBuiltin()) {
        const builtin_id = callee.asBuiltinId();
        if (rt_builtins.arity(@fromBackingInt(@intCast(builtin_id))) >= 2) {
            return access.applyBuiltin(self, builtin_id, &.{ arg0, arg1 });
        }
    }
    const partial = try callValue(self, callee, arg0);
    return callValue(self, partial, arg1);
}

/// `callValue` for a partial-application callee: extend if still
/// under-applied, else run the underlying body to completion with all
/// args and return its value.
fn callValuePartial(self: *VM, pap: Value, arg: Value) anyerror!Value {
    const pa = try self.heap.getPartialApp(pap.asObjectId());
    const closure = try closureRef(self, pa.func);
    const ch = self.registry.get(closure.chunk_id) orelse return error.InvalidChunk;
    var buf: [max_uncurry_arity]Value = undefined;
    @memcpy(buf[0..pa.args.len], pa.args);
    buf[pa.args.len] = arg;
    const total: u16 = @intCast(pa.args.len + 1);
    if (total < ch.arity) {
        const id = try self.heap.addPartialApp(pa.func, buf[0..total]);
        return Value.partialApp(id);
    }
    const args_base = self.sp;
    for (buf[0..total]) |a| try stack.push(self, a);
    try forceStrictArgs(self, ch, args_base, ch.arity);
    return runIsolatedFrame(self, ch, closure.chunk_id, ch.arity, closure.upvalues, closure.owner, true);
}

/// `is_call` marks a real function application (a saturated `callValue`),
/// vs. a passthrough thunk-force / argument evaluation. See
/// `stack.pushFrame` — only calls advance the logical call depth.
pub fn runIsolatedFrame(self: *VM, ch: *const Chunk, chunk_id: types.ChunkId, arg_count: u32, upvalues: ?[]const Value, upvalue_owner: ?ObjectId, is_call: bool) anyerror!Value {
    const t = prof.start(.run_isolated_frame);
    defer prof.end(.run_isolated_frame, t);
    const stop_depth = self.frames_len;
    const base_sp = self.sp - arg_count;
    stack.pushFrame(self, ch, chunk_id, arg_count, upvalues, upvalue_owner, is_call) catch |err| {
        self.sp = base_sp;
        return err;
    };
    return run_mod.runUntil(self, stop_depth) catch |err| {
        errors.captureErrorTrace(self, err) catch {};
        self.frames_len = stop_depth;
        self.sp = base_sp;
        return err;
    };
}
