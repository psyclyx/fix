//! Lazily allocated caches owned by an evaluator OS thread.
//!
//! TLS holds one lazy pointer; the cache bundle is allocated only for threads
//! that execute evaluator code. The bundle comes from the caller's allocator,
//! which is the process allocator `main` gives the Engine, so these caches sit
//! in the same accounted memory as the rest of the evaluator.

const std = @import("std");
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const Chunk = @import("../bytecode.zig").chunk.Chunk;

pub const memo_size: usize = 1 << 13; // 8192 × 32B = 256 KiB
pub const attr_cache_size: usize = 8192; // 8192 × 16B = 128 KiB
pub const call_ic_size: usize = 256;

/// 32-byte thunk-memo slot (2 per 64-byte cache line, zero splits).
/// `count_plus1 == 0` is the empty sentinel (1..3 = 0..2 upvalues).
pub const MemoSlot = extern struct {
    chunk: u32,
    count_plus1: u8,
    _pad: [3]u8 = @splat(0),
    up0: u64,
    up1: u64,
    value: Value,

    comptime {
        std.debug.assert(@sizeOf(MemoSlot) == 32);
    }
};

/// 16-byte attr inline-cache slot (4 per 64-byte cache line, zero splits).
/// `obj_id_plus1 == 0` is the empty sentinel (`ObjectId < 2^30`).
pub const AttrCacheSlot = extern struct {
    obj_id_plus1: u32,
    name_id: types.InternId,
    value: Value,

    comptime {
        std.debug.assert(@sizeOf(AttrCacheSlot) == 16);
    }
};

pub const CallICSlot = struct {
    caller_chunk_id: types.ChunkId,
    caller_ip: u32,
    callee_chunk_id: types.ChunkId,
    callee_ch_ptr: ?*const Chunk,
};

pub const Caches = struct {
    heap_token: u64,
    thunk_memo: [memo_size]MemoSlot,
    attr_cache: [attr_cache_size]AttrCacheSlot,
    call_ic: [call_ic_size]CallICSlot,

    noinline fn resetForToken(self: *Caches, token: u64) void {
        @memset(std.mem.asBytes(&self.thunk_memo), 0);
        @memset(std.mem.asBytes(&self.attr_cache), 0);
        @memset(std.mem.asBytes(&self.call_ic), 0);
        self.heap_token = token;
    }
};

threadlocal var local: ?*Caches = null;
/// The allocator that made `local`. Teardown returns the bundle to the
/// allocator that supplied it, not to whichever one reaches `unregister`.
threadlocal var local_owner: std.mem.Allocator = undefined;

/// Every registered thread's bundle, process-wide. Slots are per thread, not
/// per worker id: several engines (each with its own worker 0, 1, ...) may
/// run in one process. A collector marks only entries whose token is its
/// heap's (tokens are process-unique), so other engines' entries are inert.
/// Guarded by `registry_mu`: one engine's collection can walk it while
/// another engine's workers start or stop.
const max_registered = 1024;
var registry: [max_registered]?*Caches = @splat(null);
var registry_mu: @import("base").sync.SpinMutex = .{};

/// Return this OS thread's cache bundle, allocating it from `gpa` on first VM
/// use. The bundle is near one megabyte and lives for the life of the thread.
/// Zero is the empty sentinel for every cache's heap token, so byte-zeroing is
/// sufficient. Individual tagged values need not be initialized.
/// Resolve the cache pointer on the OS thread active at this call. Keeping
/// this out of migratable fiber frames prevents LLVM from retaining the old
/// thread's TLS base across a yield.
pub noinline fn get(gpa: std.mem.Allocator) *Caches {
    if (local) |caches| return caches;
    const caches = gpa.create(Caches) catch @panic("VM thread cache allocation failed");
    @memset(std.mem.asBytes(caches), 0);
    local = caches;
    local_owner = gpa;
    return caches;
}

/// Resolve this OS thread's cache bundle synchronized to `token`, wiping stale
/// entries once on the cold GC/engine-transition path instead of tagging every
/// individual slot with an 8-byte token.
pub noinline fn getForToken(gpa: std.mem.Allocator, token: u64) *Caches {
    const caches = local orelse allocateLocal(gpa);
    if (caches.heap_token != token) {
        @branchHint(.unlikely);
        caches.resetForToken(token);
    }
    return caches;
}

noinline fn allocateLocal(gpa: std.mem.Allocator) *Caches {
    const caches = gpa.create(Caches) catch @panic("VM thread cache allocation failed");
    @memset(std.mem.asBytes(caches), 0);
    local = caches;
    local_owner = gpa;
    return caches;
}

/// Publish this thread's cache roots for the stop-the-world collector.
pub fn register(gpa: std.mem.Allocator, worker_id: u8) void {
    _ = worker_id;
    const caches = get(gpa);
    registry_mu.lock();
    defer registry_mu.unlock();
    var free: ?usize = null;
    for (&registry, 0..) |slot, i| {
        if (slot == caches) return;
        if (slot == null and free == null) free = i;
    }
    registry[free orelse @panic("VM thread cache registry full")] = caches;
}

/// Remove the collector-visible pointer and release this OS thread's bundle.
/// Idempotent so worker teardown can be structural even when its run loop
/// already unregistered on exit.
pub fn unregister(worker_id: u8) void {
    _ = worker_id;
    const caches = local orelse return;
    {
        registry_mu.lock();
        defer registry_mu.unlock();
        for (&registry) |*slot| if (slot.* == caches) {
            slot.* = null;
        };
    }
    local_owner.destroy(caches);
    local = null;
}

/// Call `visit(context, caches)` for every registered bundle (under the
/// registry lock).
pub fn forEachRegistered(context: anytype, comptime visit: fn (@TypeOf(context), *Caches) void) void {
    registry_mu.lock();
    defer registry_mu.unlock();
    for (&registry) |slot| if (slot) |caches| visit(context, caches);
}
