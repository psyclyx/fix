//! Import registry and shared import-entry state.
//!
//! Each `ImportEntry` wraps a `runtime.future.Future` — the same
//! claim+wait state machine `Thunk` uses. The first fiber to claim
//! runs the evaluator-owned import orchestration inline; concurrent fibers enroll on the
//! future's waiter list and yield. Same protocol, same primitive: a
//! Future is a Future whether it backs a thunk or a path.

const std = @import("std");
const Value = @import("runtime").value.Value;
const FailureRef = @import("runtime").failure.FailureRef;
const future_mod = @import("runtime").future;
const SpinMutex = @import("base").sync.SpinMutex;

/// Path → in-flight `ImportEntry`. The mutex is held only briefly
/// during lookup/insert; the entry's own `Future` coordinates the
/// actual evaluation.
pub const Registry = struct {
    entries: std.StringHashMapUnmanaged(*ImportEntry) = .empty,
    /// Paths in first-demand order (borrowing the map's keys). The
    /// chunk-cache import manifest replays in this order so the next run's
    /// preload tracks this run's compile/load order — narrow-operand cached
    /// units then decode while the id spaces are still small.
    order: std.ArrayListUnmanaged([]const u8) = .empty,
    /// A separate memo table for the current debugger replay. Keeping it
    /// distinct lets old normal-evaluation helpers finish against `entries`
    /// while a serial debug run starts from a clean import graph.
    replay_entries: std.StringHashMapUnmanaged(*ImportEntry) = .empty,
    /// Ordinary entries by `ImportEntry.index` (dependency edges name them).
    by_index: std.ArrayListUnmanaged(*ImportEntry) = .empty,
    mu: SpinMutex = .{},

    pub fn deinit(self: *Registry, allocator: std.mem.Allocator) void {
        self.order.deinit(allocator);
        self.by_index.deinit(allocator);
        clearEntries(&self.entries, allocator);
        clearEntries(&self.replay_entries, allocator);
    }

    /// Start a fresh serial debugger replay while keeping the compiled chunk
    /// registry and ordinary import memo table warm.
    pub fn beginReplayQuiescent(self: *Registry, allocator: std.mem.Allocator) void {
        clearEntries(&self.replay_entries, allocator);
    }

    fn clearEntries(entries: *std.StringHashMapUnmanaged(*ImportEntry), allocator: std.mem.Allocator) void {
        var it = entries.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr.*;
            allocator.free(kv.key_ptr.*);
            allocator.free(entry.edges);
            allocator.destroy(entry);
        }
        entries.clearAndFree(allocator);
    }

    /// Incremental revision (world stopped): reset every settled entry whose
    /// evaluation read a changed input, so the next import re-evaluates the
    /// file. Returns how many were reset.
    pub fn markSuspects(self: *Registry, changed: u64) u32 {
        self.mu.lock();
        defer self.mu.unlock();
        var count: u32 = 0;
        for (self.by_index.items) |entry| {
            entry.changed = false;
            if (entry.footprint & changed == 0) continue;
            const state = entry.future.stateField(.monotonic);
            if (state != .resolved and state != .errored) continue;
            entry.suspect = true;
            count += 1;
        }
        return count;
    }

    pub fn suspectCount(self: *Registry) u32 {
        self.mu.lock();
        defer self.mu.unlock();
        var count: u32 = 0;
        for (self.by_index.items) |entry| count += @intFromBool(entry.suspect);
        return count;
    }

    /// Return a settled entry to unevaluated (world quiescent), keeping its
    /// identity (index, path) for the dependency edges that name it.
    pub fn resetEntry(self: *Registry, allocator: std.mem.Allocator, entry: *ImportEntry) void {
        _ = self;
        allocator.free(entry.edges);
        entry.* = .{
            .future = future_mod.Future.init(),
            .index = entry.index,
            .path = entry.path,
            .changed = entry.changed,
            .edges_dirty = true,
        };
    }

    pub fn entryAt(self: *Registry, index: u32) ?*ImportEntry {
        return if (index < self.by_index.items.len) self.by_index.items[index] else null;
    }

    pub fn pathOf(self: *Registry, index: u32) ?[]const u8 {
        const entry = self.entryAt(index) orelse return null;
        return if (entry.path.len == 0) null else entry.path;
    }

    pub fn lookupOrCreate(
        self: *Registry,
        allocator: std.mem.Allocator,
        path: []const u8,
        replay: bool,
    ) !*ImportEntry {
        self.mu.lock();
        defer self.mu.unlock();

        const entries = if (replay) &self.replay_entries else &self.entries;
        if (entries.get(path)) |entry| return entry;

        const key = try allocator.dupe(u8, path);
        errdefer allocator.free(key);
        const entry = try allocator.create(ImportEntry);
        errdefer allocator.destroy(entry);
        entry.* = .{ .future = future_mod.Future.init(), .index = @intCast(self.by_index.items.len), .path = key };
        if (!replay) try self.by_index.append(allocator, entry);
        errdefer if (!replay) {
            _ = self.by_index.pop();
        };
        try entries.put(allocator, key, entry);
        // Best-effort: the manifest just loses one entry on OOM.
        if (!replay) self.order.append(allocator, key) catch {};
        return entry;
    }
};

pub const ImportEntry = struct {
    future: future_mod.Future,
    /// The resolved import value. `Future` is value-less, so the entry
    /// owns its own result slot, written before `future.publish()`.
    result: Value = Value.null_val,
    /// Demand-effect group discovered while a speculative import evaluated.
    /// Published before `future` reaches a terminal state, like `result`.
    effect_group: u32 = 0,
    /// Borrowed immutable failure owned by the engine's failure store.
    failure: ?FailureRef = null,
    /// Incremental evaluation: the mutable inputs this import's evaluation
    /// read (runtime/incremental.zig). Published with `result`.
    footprint: u64 = 0,
    /// Position in `Registry.by_index` (dependency edges name entries by it).
    index: u32 = 0,
    /// The registry key (borrowed from the map).
    path: []const u8 = "",
    /// Dependency edges of the evaluation that produced `result` (owned).
    edges: []u64 = &.{},
    /// True when `edges` changed since the incremental reverse graph was last
    /// refreshed (used to maintain `Tables.delta_readers` incrementally).
    edges_dirty: bool = false,
    /// Verification-pass state (eval/verify.zig): pending verification, and
    /// whether this revision's re-evaluation changed the result.
    suspect: bool = false,
    changed: bool = false,
    /// Whether a real (non-speculative) caller observed this import.
    demanded: bool = false,
    /// Whether any non-prefetch evaluation path (`import` builtin or flake
    /// load) observed this import. Gates `writeChunkCacheManifest` so
    /// unreferenced speculative prefetches are not persisted and replayed.
    imported: std.atomic.Value(bool) = .init(false),
};
