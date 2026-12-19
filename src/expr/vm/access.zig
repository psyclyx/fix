//! Attribute-set and list access: getAttr / getAttrPath / hasAttrPath, functor
//! (`__functor`) calls, and `with`-scope lookup, fronted by a per-worker inline
//! attr cache. Also the demand-sibling-sweep trigger — a cache miss speculatively
//! prefetches the set's other members.
//! Concurrency: the attr cache is private to an evaluator OS thread and its
//! lazily allocated bundle is registered so the STW collector marks live entries.
const std = @import("std");
const vm_mod = @import("context.zig");
const types = @import("runtime").types;
const thunk_mod = @import("runtime").thunk;
const future_mod = @import("runtime").future;
const Value = @import("runtime").value.Value;
const InternId = types.InternId;
const bytecode_mod = @import("../bytecode.zig");

const closures = @import("closures.zig");
const force = @import("force.zig");
const vm_strings = @import("strings.zig");
const stack = @import("stack.zig");
const trace = @import("trace.zig");
const vm_builtins = @import("builtins.zig");
const prof = @import("../probe.zig").prof;
const prof_census = @import("../probe.zig").prof_census;
const gc = @import("runtime").gc;
const heap_mod = @import("runtime").heap;
const thread_caches = @import("thread_caches.zig");

const VM = vm_mod.VM;
const readU32 = vm_mod.readU32;
const readInternId = vm_mod.readInternId;

pub fn callAttrFunctor(self: *VM, callee: Value) !Value {
    // GC: `callee` (the functor attrset) is held in a Zig local across
    // `forceValue(functor)` — and callers reach here off the operand stack
    // (e.g. doTailCall's `current`) — so root it. Compiles away w/o GC.
    const gc_roots = force.rootsBegin(self);
    defer force.rootsEnd(self, gc_roots);
    force.rootKeep(self, callee);
    const functor_id = try self.intern.intern("__functor");
    const functor = self.heap.getAttrValue(callee.asObjectId(), functor_id) catch |err| switch (err) {
        error.MissingAttribute => return error.NotCallable,
        else => return err,
    };
    return closures.callValue(self, try force.forceValue(self, functor), callee);
}

pub fn applyBuiltin(self: *VM, builtin_id: u16, args: []const Value) !Value {
    // GC: raise the per-thread native depth for the duration of the
    // builtin. This gates only the PEER stop-the-world park (`force.zig`,
    // `native_depth == 0`), NOT collection initiation: a demand `forceValue`
    // that resolves a thunk runs mark+sweep at ANY native depth (the RSS
    // lever, `force.zig` self-collect). So a builtin's own Zig-local heap refs
    // CAN be observed mid-builtin. Args are safe (they stay rooted for the
    // call — on the operand stack / in the in-flight `builtin_closure`), and a
    // value reachable through a rooted arg is fine. But a builtin (or VM op)
    // that produces a FRESH heap value, holds it only in a Zig local / slice /
    // ArrayList, and then FORCES (a thunk) or `callValue`s while it's still
    // needed MUST `force.rootKeep` it first — else the collection sweeps it
    // (w>1 UAF). See concatMap/foldl'/mergeAttrLiteralObjects for the pattern.
    // `import`/`scopedImport` drop back to the caller's depth for the imported
    // eval (see `Engine.evaluateSource`).
    self.native_depth += 1;
    defer {
        self.native_depth -= 1;
    }
    return vm_builtins.applyBuiltin(self, builtin_id, args);
}

pub fn applyBuiltinClosure(self: *VM, callee: Value, arg: Value) !Value {
    const closure = try self.heap.getBuiltinClosure(callee.asObjectId());
    var args: [8]Value = undefined;
    if (closure.args.len + 1 > args.len) return error.TooManyArguments;
    @memcpy(args[0..closure.args.len], closure.args);
    args[closure.args.len] = arg;
    return applyBuiltin(self, closure.builtin_id, args[0 .. closure.args.len + 1]);
}

/// Force `attrs_val` when the caller only projects attribute `name_id` from
/// the resulting attrset. In non-incremental mode this is a single null check
/// falling straight through to `force.forceValue` (zero extra work).
inline fn forceForAttrProj(self: *VM, attrs_val: Value, name_id: InternId) !Value {
    if (self.incremental == null) return force.forceValue(self, attrs_val);
    return forceForAttrProjIncremental(self, attrs_val, name_id);
}

/// Check whether an already-WHNF `attrs_val` came directly from the most recent
/// thunk force in the active bytecode frame, with no intervening edges and no
/// duplicate/local alias on the frame stack. If so, consume `last_forced_attrs`
/// and return the `(thunk_id, edge_pos)` whose edge can be refined to a
/// key-projected edge.
const PendingAttrEdge = struct { thunk_id: types.ObjectId, edge_pos: usize };

noinline fn claimLastForcedAttrs(self: *VM, attrs_val: Value) ?PendingAttrEdge {
    @branchHint(.cold);
    if (!attrs_val.isAttrs() or self.frames_len == 0) return null;
    const naming = self.heap.incNaming();
    const rec = naming.last_forced_attrs;
    const attrs_id = attrs_val.asObjectId();
    if (rec.attrs_id != attrs_id) return null;
    if (rec.frame_depth != self.frames_len or rec.native_depth != self.native_depth) return null;
    const f = &self.frames[self.frames_len - 1];
    if (rec.call_depth != f.call_depth or rec.chunk_id != f.chunk_id) return null;
    const edges = self.heap.incEdges();
    const pos: usize = rec.edge_pos;
    if (edges.items.len != pos + 1) return null;
    const inc_rt = @import("runtime").incremental;
    switch (inc_rt.decodeEdge(edges.items[pos])) {
        .thunk => |dep| if (dep.id != rec.thunk_id) return null,
        else => return null,
    }
    // Soundness: ensure `attrs_val` is NOT aliased in any local slot or
    // duplicated elsewhere on this frame's operand stack (otherwise a later
    // whole-value operation on that alias would lose its whole-thunk edge).
    var copies: usize = 0;
    for (self.stack[f.frame_base..self.sp]) |slot_v| {
        if (slot_v.bits == attrs_val.bits) {
            copies += 1;
            if (copies > 1) return null;
        }
    }
    if (copies != 1) return null;
    naming.last_forced_attrs.attrs_id = std.math.maxInt(types.ObjectId);
    return .{ .thunk_id = rec.thunk_id, .edge_pos = pos };
}

noinline fn forceForAttrProjIncremental(self: *VM, attrs_val: Value, name_id: InternId) !Value {
    @branchHint(.cold);
    const inc_rt = @import("runtime").incremental;
    if (!attrs_val.isThunk()) {
        if (name_id != inc_rt.whole_edge_name) {
            if (claimLastForcedAttrs(self, attrs_val)) |_| {
                self.heap.incRecord(inc_rt.attrProjEdge(name_id));
            }
        }
        return force.forceValue(self, attrs_val);
    }
    const thunk_id = attrs_val.asObjectId();
    const before = self.heap.incEdges().items.len;
    const attrs = try force.forceValue(self, attrs_val);
    if (attrs.isAttrs() and name_id != inc_rt.whole_edge_name) {
        const edges = self.heap.incEdges();
        if (edges.items.len == before + 1) {
            switch (inc_rt.decodeEdge(edges.items[before])) {
                .thunk => |dep| if (dep.id == thunk_id) {
                    self.heap.incNaming().last_forced_attrs.attrs_id = std.math.maxInt(types.ObjectId);
                    self.heap.incRecord(inc_rt.attrProjEdge(name_id));
                },
                else => {},
            }
        }
    }
    return attrs;
}

/// Tag a previously-forced thunk edge at `edge_pos` with `name_id` after a
/// dynamic attribute name has been evaluated. Safe even when evaluating the
/// dynamic name appended its own edges (inserts the modifier right after
/// `edge_pos`).
noinline fn attachAttrProjAt(self: *VM, thunk_id: types.ObjectId, edge_pos: usize, name_id: InternId) void {
    const inc_rt = @import("runtime").incremental;
    if (name_id == inc_rt.whole_edge_name) return;
    const edges = self.heap.incEdges();
    if (edge_pos >= edges.items.len) return;
    switch (inc_rt.decodeEdge(edges.items[edge_pos])) {
        .thunk => |dep| if (dep.id != thunk_id) return,
        else => return,
    }
    if (edge_pos + 1 < edges.items.len and inc_rt.decodeEdge(edges.items[edge_pos + 1]) == .attr_proj) return;
    edges.insert(self.heap.allocator, edge_pos + 1, inc_rt.attrProjEdge(name_id)) catch @panic("incremental: dependency buffer exhausted");
}

pub fn getAttrValue(self: *VM, attrs_val: Value, name_id: InternId) !Value {
    const t = prof.start(.get_attr_value);
    defer prof.end(.get_attr_value, t);
    const attrs = try forceForAttrProj(self, attrs_val, name_id);
    if (!attrs.isAttrs()) return trace.typeErrorExpected(self, "attrs", attrs);
    const obj_id = attrs.asObjectId();
    // Only the lookup's miss is this selection's "attribute missing"; a miss
    // raised while forcing the found value belongs to another selection.
    const raw = cachedAttrLookup(self, obj_id, name_id) catch |err| switch (err) {
        error.MissingAttribute => return trace.missingAttribute(self, name_id),
        else => return err,
    };
    return forceCachedAttr(self, obj_id, name_id, raw);
}

/// Look up `(obj_id, name_id)` via the per-worker attr cache and force it to
/// WHNF. When non-incremental and no GC occurred during forcing, writes the
/// WHNF back into the thread-local cache slot so subsequent hits skip
/// `forceValue` and thunk dereferencing completely.
inline fn cachedAttrLookupForced(self: *VM, obj_id: types.ObjectId, name_id: InternId) !Value {
    return forceCachedAttr(self, obj_id, name_id, try cachedAttrLookup(self, obj_id, name_id));
}

inline fn forceCachedAttr(self: *VM, obj_id: types.ObjectId, name_id: InternId, raw: Value) !Value {
    if (!raw.isThunk()) return raw;
    const token = self.heap.token;
    const forced = try force.forceValue(self, raw);
    if (self.incremental == null and self.heap.token == token) {
        const slot = &thread_caches.getForToken(self.allocator, token).attr_cache[attrCacheIndex(obj_id, name_id)];
        slot.obj_id_plus1 = obj_id + 1;
        slot.name_id = name_id;
        slot.value = forced;
    }
    return forced;
}

/// Fast non-forcing attr lookup (uses 1-hop `shapedAttrsViewOf` for
/// `.shaped_attrs` with L2/L3-hot shared `ShapeTable.names`).
pub inline fn lookupAttrOpt(self: *VM, obj_id: types.ObjectId, name_id: InternId) !?Value {
    return self.heap.getAttrValueOpt(obj_id, name_id);
}

/// Per-worker-thread inline cache: (heap_token, obj_id, name_id) → raw
/// attr value. Hits skip the binary search inside
/// `heap.getAttrValue`. The cached value is pre-force; callers force
/// the result if they need a resolved value.
inline fn cachedAttrLookup(self: *VM, obj_id: types.ObjectId, name_id: InternId) !Value {
    const slot_idx = attrCacheIndex(obj_id, name_id);
    const caches = thread_caches.getForToken(self.allocator, self.heap.token);
    const slot = &caches.attr_cache[slot_idx];
    const want_id = obj_id + 1;
    if (slot.obj_id_plus1 == want_id and slot.name_id == name_id) {
        if (comptime prof.enabled) {
            if (self.workerId() == 0) {
                prof_census.attr_cache_hits += 1;
                if (force.profIsResolvedThunk(self, slot.value)) prof_census.rf_attr_hit += 1;
            }
        }
        return slot.value;
    }
    if (comptime prof.enabled) {
        if (self.workerId() == 0) {
            prof_census.attr_cache_misses += 1;
            // Attr-lookup size census: bucket this compulsory lookup
            // by the set's entry count.
            const obj = self.heap.get(obj_id);
            switch (obj.tag()) {
                .attrs, .shaped_attrs => {
                    const view = self.heap.flatAttrsView(obj);
                    const n: u64 = view.names.len;
                    const k: usize = @min(prof_census.allocation_buckets - 1, std.math.log2_int(u64, @max(2, n) - 1));
                    prof_census.al_size[k] += 1;
                    prof_census.al_probes[k] += if (n <= 1) 1 else std.math.log2_int(u64, n) + 1;
                    const prof_math = @import("../probe.zig").prof_math;
                    if (self.frames_len > 0) {
                        const fr = self.frames[self.frames_len - 1];
                        prof_math.recordAttrMissShape(fr.chunk_id, @intCast(fr.ip), true, view.names);
                    } else {
                        prof_math.recordAttrMissShape(0, 0, false, view.names);
                    }
                },
                else => prof_census.al_merge += 1,
            }
        }
    }

    const raw = try self.heap.getAttrValue(obj_id, name_id);
    slot.obj_id_plus1 = want_id;
    slot.name_id = name_id;
    slot.value = raw;
    // Demand-sibling prefetch (`FIX_SIBLING`): a cache MISS on an attr
    // member is the first touch of this (obj, name) on this worker —
    // the trigger point for sweeping the member's siblings. One dead
    // branch here when the flag is off; everything else lives in the
    // cold helper.
    if (self.workers.siblingPrefetchEnabled()) maybeSiblingSweep(self, obj_id, raw);
    return raw;
}

/// Cold path of the demand-sibling prefetch trigger. Submits ONE
/// speculative whole-set sweep task when:
///   - we're on a demand fiber (speculative work must not cascade),
///   - the just-looked-up member is itself a still-unresolved thunk
///     (if creation-time speculation already resolved it, its siblings
///     are likely resolved too — nothing to prefetch), and
///   - the attrset passes the size gate + once-per-set dedup
///     (`ObjectHeap.trySiblingSweep`).
/// The sweep task forces members via `forceValueSpeculative`, so it is
/// demand-invisible (no `demanded` marks, sticky-error rules unchanged).
fn maybeSiblingSweep(self: *VM, obj_id: types.ObjectId, member: Value) void {
    if (self.speculation.active) return;
    if (!member.isThunk()) return;
    const th = self.heap.getThunkAssumeValid(member.asObjectId());
    if (@backingInt(th.future.stateField(.monotonic)) != @backingInt(future_mod.FutureState.unresolved)) return;
    const workers = self.workers;
    if (!self.heap.trySiblingSweep(obj_id, workers.siblingMin(), workers.siblingMax())) return;
    const ok = workers.submitSiblingSweep(obj_id, workers.siblingUrgent(), self.workerId());
    if (ok)
        workers.noteSiblingSweep(self.workerId())
    else
        // Rejected (queue full / no helpers): unmark so a later miss can
        // retry — a set must not become permanently unsweepable because
        // one submit lost a race to a full queue.
        self.heap.clearSiblingSwept(obj_id);
    if (workers.siblingLog()) {
        // Diagnostics only: submit timestamp + submitter, so a run log
        // shows per-sweep submit->run latency and lost submits.
        std.debug.print("sweep-submit attrs={d} t_us={d} worker={d} ok={}\n", .{
            obj_id,
            force.diagNowUs(),
            self.workerId(),
            ok,
        });
    }
}

/// GC: the attr cache holds attr Values keyed by heap token. Its
/// entries can be the momentary sole reference to a shared attr value, so valid
/// entries (token match) are roots. Mark every registered worker's entries at
/// the stop-the-world point.
pub fn gcMarkAttrCache(tr: *gc.Tracer, heap: *const heap_mod.ObjectHeap) void {
    const Ctx = struct {
        tr: *gc.Tracer,
        heap: *const heap_mod.ObjectHeap,
        fn visit(ctx: @This(), caches: *thread_caches.Caches) void {
            if (caches.heap_token != ctx.heap.token) return;
            for (&caches.attr_cache) |*slot| {
                if (slot.obj_id_plus1 != 0) ctx.tr.markValue(ctx.heap, slot.value);
            }
        }
    };
    thread_caches.forEachRegistered(Ctx{ .tr = tr, .heap = heap }, Ctx.visit);
}

inline fn attrCacheIndex(obj_id: types.ObjectId, name_id: InternId) usize {
    // Mix obj_id and name_id — same lookup site on the same object
    // hits the same slot, but different lookups on the same object
    // (e.g. `.x` and `.y`) land in different slots.
    const mixed: u64 = (@as(u64, obj_id) *% 0x9E3779B97F4A7C15) ^ @as(u64, name_id);
    return @intCast(mixed % thread_caches.attr_cache_size);
}

pub fn getAttrPathOrValue(self: *VM, attrs_val: Value, default_val: Value, encoded_names: []const u8, wide: bool) !Value {
    // GC: no explicit roots — the op keeps `attrs_val` (and `default_val`) on the
    // operand stack across this whole helper, so every `current` path node is
    // transitively reachable from it (attr thunks resolve in place).
    var current = attrs_val;
    var offset: usize = 0;
    const stride: usize = if (wide) 4 else 2;
    while (offset < encoded_names.len) : (offset += stride) {
        const name_id = readInternId(encoded_names, offset, wide);
        current = try forceForAttrProj(self, current, name_id);
        if (!current.isAttrs()) return force.forceValue(self, default_val);
        current = cachedAttrLookup(self, current.asObjectId(), name_id) catch |err| switch (err) {
            error.MissingAttribute => return force.forceValue(self, default_val),
            else => return err,
        };
    }
    return force.forceValue(self, current);
}

pub fn getAttrPathDynamicOrValue(self: *VM, attrs_val: Value, dynamic_name: Value, default_val: Value, encoded_names: []const u8, wide: bool) !Value {
    // GC: no explicit roots — the op keeps [attrs, name, default] on the operand
    // stack across this helper, so every `current` is transitively reachable.
    var current = attrs_val;
    var offset: usize = 0;
    const stride: usize = if (wide) 4 else 2;
    while (offset < encoded_names.len) : (offset += stride) {
        const name_id = readInternId(encoded_names, offset, wide);
        current = try forceForAttrProj(self, current, name_id);
        if (!current.isAttrs()) return force.forceValue(self, default_val);
        current = cachedAttrLookup(self, current.asObjectId(), name_id) catch |err| switch (err) {
            error.MissingAttribute => return force.forceValue(self, default_val),
            else => return err,
        };
    }
    const dyn_pending: ?PendingAttrEdge = if (self.incremental != null) blk: {
        if (current.isThunk()) {
            const tid = current.asObjectId();
            const pos = self.heap.incEdges().items.len;
            current = try force.forceValue(self, current);
            if (current.isAttrs() and self.heap.incEdges().items.len == pos + 1) {
                self.heap.incNaming().last_forced_attrs.attrs_id = std.math.maxInt(types.ObjectId);
                break :blk .{ .thunk_id = tid, .edge_pos = pos };
            }
            break :blk null;
        }
        const claimed = claimLastForcedAttrs(self, current);
        current = try force.forceValue(self, current);
        break :blk claimed;
    } else blk: {
        current = try force.forceValue(self, current);
        break :blk null;
    };
    const name_val = try force.forceValue(self, dynamic_name);
    if (!current.isAttrs()) {
        _ = vm_strings.selectNameId(self, name_val) catch |err| switch (err) {
            error.MissingAttribute => {},
            else => return err,
        };
        return force.forceValue(self, default_val);
    }
    const name_id = vm_strings.selectNameId(self, name_val) catch |err| switch (err) {
        error.MissingAttribute => return force.forceValue(self, default_val),
        else => return err,
    };
    if (dyn_pending) |p| attachAttrProjAt(self, p.thunk_id, p.edge_pos, name_id);
    const result = cachedAttrLookup(self, current.asObjectId(), name_id) catch |err| switch (err) {
        error.MissingAttribute => return force.forceValue(self, default_val),
        else => return err,
    };
    return force.forceValue(self, result);
}

pub fn getAttrPathMixedOrValue(self: *VM, attrs_val: Value, dynamic_names: []const Value, default_val: Value, encoded_segments: []const u8, segment_count: usize) !Value {
    // GC: no explicit roots — the op keeps [attrs, dyn-names…, default] on the
    // operand stack across this helper, so every `current` is transitively reachable.
    var current = attrs_val;
    var offset: usize = 0;
    var dynamic_i: usize = 0;
    for (0..segment_count) |_| {
        const tag = encoded_segments[offset];
        offset += 1;
        const name_id: InternId = switch (tag) {
            @backingInt(bytecode_mod.MixedAttrSegmentTag.static) => name: {
                const id = readU32(encoded_segments, offset);
                offset += 4;
                current = try forceForAttrProj(self, current, id);
                if (!current.isAttrs()) return force.forceValue(self, default_val);
                break :name id;
            },
            @backingInt(bytecode_mod.MixedAttrSegmentTag.dynamic) => name: {
                const dyn_pending: ?PendingAttrEdge = if (self.incremental != null) blk: {
                    if (current.isThunk()) {
                        const tid = current.asObjectId();
                        const pos = self.heap.incEdges().items.len;
                        current = try force.forceValue(self, current);
                        if (current.isAttrs() and self.heap.incEdges().items.len == pos + 1) {
                            self.heap.incNaming().last_forced_attrs.attrs_id = std.math.maxInt(types.ObjectId);
                            break :blk .{ .thunk_id = tid, .edge_pos = pos };
                        }
                        break :blk null;
                    }
                    const claimed = claimLastForcedAttrs(self, current);
                    current = try force.forceValue(self, current);
                    break :blk claimed;
                } else blk: {
                    current = try force.forceValue(self, current);
                    break :blk null;
                };
                const name_val = try force.forceValue(self, dynamic_names[dynamic_i]);
                dynamic_i += 1;
                if (!current.isAttrs()) return force.forceValue(self, default_val);
                const id = vm_strings.selectNameId(self, name_val) catch |err| switch (err) {
                    error.MissingAttribute => return force.forceValue(self, default_val),
                    else => return err,
                };
                if (dyn_pending) |p| attachAttrProjAt(self, p.thunk_id, p.edge_pos, id);
                break :name id;
            },
            else => return error.InvalidBytecode,
        };
        current = cachedAttrLookup(self, current.asObjectId(), name_id) catch |err| switch (err) {
            error.MissingAttribute => return force.forceValue(self, default_val),
            else => return err,
        };
    }
    return force.forceValue(self, current);
}

pub fn hasAttrPath(self: *VM, attrs_val: Value, encoded_names: []const u8, wide: bool) !bool {
    if (encoded_names.len == 0) {
        _ = try force.forceValue(self, attrs_val);
        return false;
    }
    var current = attrs_val;
    var offset: usize = 0;
    const stride: usize = if (wide) 4 else 2;
    while (offset < encoded_names.len) : (offset += stride) {
        const name_id = readInternId(encoded_names, offset, wide);
        current = try forceForAttrProj(self, current, name_id);
        if (!current.isAttrs()) return false;
        const attr = cachedAttrLookup(self, current.asObjectId(), name_id) catch |err| switch (err) {
            error.MissingAttribute => return false,
            else => return err,
        };
        if (offset + stride >= encoded_names.len) return true;
        current = attr;
    }
    return false;
}

pub fn hasAttrPathMixed(self: *VM, attrs_val: Value, dynamic_names: []const Value, encoded_segments: []const u8, segment_count: usize) !bool {
    if (segment_count == 0) {
        _ = try force.forceValue(self, attrs_val);
        return false;
    }
    var current = attrs_val;
    var offset: usize = 0;
    var dynamic_i: usize = 0;
    for (0..segment_count) |segment_index| {
        const tag = encoded_segments[offset];
        offset += 1;
        const name_id: InternId = switch (tag) {
            @backingInt(bytecode_mod.MixedAttrSegmentTag.static) => name: {
                const id = readU32(encoded_segments, offset);
                offset += 4;
                current = try forceForAttrProj(self, current, id);
                if (!current.isAttrs()) return false;
                break :name id;
            },
            @backingInt(bytecode_mod.MixedAttrSegmentTag.dynamic) => name: {
                const dyn_pending: ?PendingAttrEdge = if (self.incremental != null) blk: {
                    if (current.isThunk()) {
                        const tid = current.asObjectId();
                        const pos = self.heap.incEdges().items.len;
                        current = try force.forceValue(self, current);
                        if (current.isAttrs() and self.heap.incEdges().items.len == pos + 1) {
                            self.heap.incNaming().last_forced_attrs.attrs_id = std.math.maxInt(types.ObjectId);
                            break :blk .{ .thunk_id = tid, .edge_pos = pos };
                        }
                        break :blk null;
                    }
                    const claimed = claimLastForcedAttrs(self, current);
                    current = try force.forceValue(self, current);
                    break :blk claimed;
                } else blk: {
                    current = try force.forceValue(self, current);
                    break :blk null;
                };
                const name_val = try force.forceValue(self, dynamic_names[dynamic_i]);
                dynamic_i += 1;
                if (!current.isAttrs()) return false;
                const id = vm_strings.selectNameId(self, name_val) catch |err| switch (err) {
                    error.MissingAttribute => return false,
                    else => return err,
                };
                if (dyn_pending) |p| attachAttrProjAt(self, p.thunk_id, p.edge_pos, id);
                break :name id;
            },
            else => return error.InvalidBytecode,
        };
        const attr = cachedAttrLookup(self, current.asObjectId(), name_id) catch |err| switch (err) {
            error.MissingAttribute => return false,
            else => return err,
        };
        if (segment_index + 1 == segment_count) return true;
        current = attr;
    }
    return false;
}

pub fn lookupWith(self: *VM, name_id: InternId, scope_count: u8) !void {
    const start = self.sp - scope_count;
    const scopes = self.stack[start..self.sp];

    for (scopes) |scope| {
        const attrs_val = try forceForAttrProj(self, scope, name_id);
        if (!attrs_val.isAttrs()) return error.TypeError;

        const result = cachedAttrLookupForced(self, attrs_val.asObjectId(), name_id) catch |err| switch (err) {
            error.MissingAttribute => continue,
            else => return err,
        };
        self.sp = start;
        try stack.push(self, result);
        return;
    }

    self.sp = start;
    return error.UndefinedVariable;
}
