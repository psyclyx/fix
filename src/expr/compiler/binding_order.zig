//! Dependency-first topological ordering and minimal feedback-cell detection
//! for mutually-recursive binding groups (`let … in` and `rec { … }`).
//!
//! Given a directed dependency graph where edge `(from, to)` means binding
//! `from`'s RHS references binding `to`, iterative Tarjan SCC yields:
//!   - `order`: all node indices in dependency-first SCC order (every acyclic
//!     dependency appears strictly BEFORE every node that depends on it, and
//!     within each nontrivial SCC high-out-degree / self-looping hubs are
//!     placed last so their outgoing edges go right-to-left without cells);
//!   - `needs_cell`: true iff node `v` has at least one incoming edge `u -> v`
//!     with `order_pos[u] <= order_pos[v]` (including self-loops).
//!
//! Theorem: emitting `cell_init` only for `needs_cell` nodes (Pass 1) and
//! initializing all nodes in `order` (Pass 2, using `loc_set` for cell-free
//! nodes and `cell_set` for cell-backed nodes) guarantees every capture sees
//! an already-initialized slot while minimizing `pass_through` binding cells
//! (0 cells for acyclic graphs; strictly <= |SCC|-1 cells per non-self-looping
//! cycle, and 1 cell for a hub-and-spoke cycle).

const std = @import("std");

pub const Edge = struct { from: u32, to: u32 };

pub const Result = struct {
    /// Node indices `0..node_count-1` in dependency-first SCC order.
    order: []u32,
    /// True iff node `v` has at least one incoming dependency edge `u -> v`
    /// where `u` is emitted at-or-before `v` in `order` (including self-loops).
    needs_cell: []bool,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.order);
        allocator.free(self.needs_cell);
    }
};

/// Compute dependency-first SCC order and minimal cell membership in O(V + E)
/// time using iterative Tarjan's algorithm (safe for arbitrarily large
/// generated `let`/`rec` blocks without native stack recursion).
pub fn analyze(allocator: std.mem.Allocator, node_count: usize, edges: []const Edge) !Result {
    const order = try allocator.alloc(u32, node_count);
    errdefer allocator.free(order);
    const needs_cell = try allocator.alloc(bool, node_count);
    errdefer allocator.free(needs_cell);
    @memset(needs_cell, false);

    if (node_count == 0) {
        return .{ .order = order, .needs_cell = needs_cell };
    }
    if (edges.len == 0) {
        for (order, 0..) |*slot, i| slot.* = @intCast(i);
        return .{ .order = order, .needs_cell = needs_cell };
    }

    const stack_cap = 64;
    const use_stack = node_count <= stack_cap;

    var self_loop_buf: [stack_cap]bool = undefined;
    const self_loop = if (use_stack) self_loop_buf[0..node_count] else try allocator.alloc(bool, node_count);
    defer if (!use_stack) allocator.free(self_loop);
    @memset(self_loop, false);

    // Build CSR adjacency list from edges (skipping out-of-range / self loops).
    var offsets_buf: [stack_cap + 1]u32 = undefined;
    const offsets = if (use_stack) offsets_buf[0 .. node_count + 1] else try allocator.alloc(u32, node_count + 1);
    defer if (!use_stack) allocator.free(offsets);
    @memset(offsets, 0);
    var non_self_edges: usize = 0;
    for (edges) |e| {
        if (e.from >= node_count or e.to >= node_count) continue;
        if (e.from == e.to) {
            self_loop[e.from] = true;
            continue;
        }
        offsets[e.from + 1] += 1;
        non_self_edges += 1;
    }
    for (1..node_count + 1) |i| offsets[i] += offsets[i - 1];

    const edge_stack_cap = 256;
    const use_edge_stack = non_self_edges <= edge_stack_cap;
    var targets_buf: [edge_stack_cap]u32 = undefined;
    const targets = if (use_edge_stack) targets_buf[0..non_self_edges] else try allocator.alloc(u32, non_self_edges);
    defer if (!use_edge_stack) allocator.free(targets);
    {
        var cursor_buf: [stack_cap]u32 = undefined;
        const cursor = if (use_stack) cursor_buf[0..node_count] else try allocator.alloc(u32, node_count);
        defer if (!use_stack) allocator.free(cursor);
        @memcpy(cursor, offsets[0..node_count]);
        for (edges) |e| {
            if (e.from >= node_count or e.to >= node_count or e.from == e.to) continue;
            targets[cursor[e.from]] = e.to;
            cursor[e.from] += 1;
        }
    }

    const unvisited = std.math.maxInt(u32);
    var disc_buf: [stack_cap]u32 = undefined;
    const disc = if (use_stack) disc_buf[0..node_count] else try allocator.alloc(u32, node_count);
    defer if (!use_stack) allocator.free(disc);
    @memset(disc, unvisited);
    var low_buf: [stack_cap]u32 = undefined;
    const low = if (use_stack) low_buf[0..node_count] else try allocator.alloc(u32, node_count);
    defer if (!use_stack) allocator.free(low);
    var on_stack_buf: [stack_cap]bool = undefined;
    const on_stack = if (use_stack) on_stack_buf[0..node_count] else try allocator.alloc(bool, node_count);
    defer if (!use_stack) allocator.free(on_stack);
    @memset(on_stack, false);
    var scc_id_buf: [stack_cap]u32 = undefined;
    const scc_id = if (use_stack) scc_id_buf[0..node_count] else try allocator.alloc(u32, node_count);
    defer if (!use_stack) allocator.free(scc_id);
    @memset(scc_id, unvisited);

    const Frame = struct { u: u32, edge_idx: u32 };
    var dfs_buf: [stack_cap]Frame = undefined;
    var dfs_stack: std.ArrayListUnmanaged(Frame) = if (use_stack)
        std.ArrayListUnmanaged(Frame).initBuffer(&dfs_buf)
    else
        .empty;
    defer if (!use_stack) dfs_stack.deinit(allocator);
    if (!use_stack) try dfs_stack.ensureTotalCapacity(allocator, @min(node_count, 64));

    var tarjan_buf: [stack_cap]u32 = undefined;
    var tarjan_stack: std.ArrayListUnmanaged(u32) = if (use_stack)
        std.ArrayListUnmanaged(u32).initBuffer(&tarjan_buf)
    else
        .empty;
    defer if (!use_stack) tarjan_stack.deinit(allocator);
    if (!use_stack) try tarjan_stack.ensureTotalCapacity(allocator, @min(node_count, 64));

    var timer: u32 = 0;
    var out_len: usize = 0;
    var next_scc: u32 = 0;

    for (0..node_count) |start_usize| {
        const start: u32 = @intCast(start_usize);
        if (disc[start] != unvisited) continue;

        disc[start] = timer;
        low[start] = timer;
        timer += 1;
        if (use_stack) tarjan_stack.appendAssumeCapacity(start) else try tarjan_stack.append(allocator, start);
        on_stack[start] = true;
        if (use_stack) dfs_stack.appendAssumeCapacity(.{ .u = start, .edge_idx = offsets[start] }) else try dfs_stack.append(allocator, .{ .u = start, .edge_idx = offsets[start] });

        while (dfs_stack.items.len > 0) {
            const top = &dfs_stack.items[dfs_stack.items.len - 1];
            const u = top.u;
            if (top.edge_idx < offsets[u + 1]) {
                const v = targets[top.edge_idx];
                top.edge_idx += 1;
                if (disc[v] == unvisited) {
                    disc[v] = timer;
                    low[v] = timer;
                    timer += 1;
                    if (use_stack) tarjan_stack.appendAssumeCapacity(v) else try tarjan_stack.append(allocator, v);
                    on_stack[v] = true;
                    if (use_stack) dfs_stack.appendAssumeCapacity(.{ .u = v, .edge_idx = offsets[v] }) else try dfs_stack.append(allocator, .{ .u = v, .edge_idx = offsets[v] });
                } else if (on_stack[v]) {
                    if (disc[v] < low[u]) low[u] = disc[v];
                }
            } else {
                _ = dfs_stack.pop();
                if (dfs_stack.items.len > 0) {
                    const parent = dfs_stack.items[dfs_stack.items.len - 1].u;
                    if (low[u] < low[parent]) low[parent] = low[u];
                }
                if (low[u] == disc[u]) {
                    const scc_start = out_len;
                    const cid = next_scc;
                    next_scc += 1;
                    while (true) {
                        const w = tarjan_stack.pop().?;
                        on_stack[w] = false;
                        scc_id[w] = cid;
                        order[out_len] = w;
                        out_len += 1;
                        if (w == u) break;
                    }
                    const scc_slice = order[scc_start..out_len];
                    if (scc_slice.len > 1) {
                        // Place non-self-looping, lower intra-SCC out-degree
                        // nodes first and self-loop / high-out-degree hubs
                        // last: outgoing edges from later nodes go
                        // right-to-left (target already filled -> no cell),
                        // while a hub pays at most 1 cell regardless of its
                        // incoming degree.
                        var intra_buf: [stack_cap]u32 = undefined;
                        const scc_stack = scc_slice.len <= stack_cap;
                        const intra_out = if (scc_stack) intra_buf[0..scc_slice.len] else try allocator.alloc(u32, scc_slice.len);
                        defer if (!scc_stack) allocator.free(intra_out);
                        for (scc_slice, intra_out) |w, *deg| {
                            var d: u32 = 0;
                            for (targets[offsets[w]..offsets[w + 1]]) |t| {
                                if (scc_id[t] == cid) d += 1;
                            }
                            deg.* = d;
                        }
                        for (1..scc_slice.len) |k| {
                            const key_w = scc_slice[k];
                            const key_deg = intra_out[k];
                            const key_self = self_loop[key_w];
                            var j = k;
                            while (j > 0) : (j -= 1) {
                                const prev_w = scc_slice[j - 1];
                                const prev_self = self_loop[prev_w];
                                const less = if (key_self != prev_self)
                                    !key_self
                                else if (key_deg != intra_out[j - 1])
                                    key_deg < intra_out[j - 1]
                                else
                                    key_w < prev_w;
                                if (!less) break;
                                scc_slice[j] = prev_w;
                                intra_out[j] = intra_out[j - 1];
                            }
                            scc_slice[j] = key_w;
                            intra_out[j] = key_deg;
                        }
                    }
                }
            }
        }
    }

    std.debug.assert(out_len == node_count);

    // Exact cell condition for `order`: node `v` needs a mutable binding cell
    // iff some edge `u -> v` has `u` emitted at-or-before `v` (including
    // self-loops). Every other edge goes right-to-left (target already filled).
    var order_pos_buf: [stack_cap]u32 = undefined;
    const order_pos = if (use_stack) order_pos_buf[0..node_count] else try allocator.alloc(u32, node_count);
    defer if (!use_stack) allocator.free(order_pos);
    for (order, 0..) |w, p| order_pos[w] = @intCast(p);
    for (edges) |e| {
        if (e.from >= node_count or e.to >= node_count) continue;
        if (order_pos[e.from] <= order_pos[e.to]) needs_cell[e.to] = true;
    }
    return .{ .order = order, .needs_cell = needs_cell };
}

test "binding_order places acyclic forward dependencies before dependents with no cells" {
    const allocator = std.testing.allocator;
    // 0 -> 1 -> 2 (forward references in source order)
    var res = try analyze(allocator, 3, &.{
        .{ .from = 0, .to = 1 },
        .{ .from = 1, .to = 2 },
    });
    defer res.deinit(allocator);
    try std.testing.expectEqualSlices(u32, &.{ 2, 1, 0 }, res.order);
    try std.testing.expectEqualSlices(bool, &.{ false, false, false }, res.needs_cell);
}

test "binding_order assigns minimal feedback cells for cycles while keeping acyclic nodes cell-free" {
    const allocator = std.testing.allocator;
    // 0 -> 1, 1 -> 0 (2-cycle), 1 -> 2 (acyclic dep), 3 -> 0 (acyclic dependent), 4 -> 4 (self-loop)
    var res = try analyze(allocator, 5, &.{
        .{ .from = 0, .to = 1 },
        .{ .from = 1, .to = 0 },
        .{ .from = 1, .to = 2 },
        .{ .from = 3, .to = 0 },
        .{ .from = 4, .to = 4 },
    });
    defer res.deinit(allocator);
    // Within {0, 1}, node 0 is emitted before node 1 so only 1 needs a cell;
    // node 4 self-loops; acyclic nodes 2 and 3 need no cells.
    try std.testing.expectEqualSlices(bool, &.{ false, true, false, false, true }, res.needs_cell);
    var pos: [5]usize = undefined;
    for (res.order, 0..) |node, idx| pos[node] = idx;
    try std.testing.expect(pos[2] < pos[0]);
    try std.testing.expect(pos[2] < pos[1]);
    try std.testing.expect(pos[0] < pos[1]);
    try std.testing.expect(pos[1] < pos[3]);
}

test "binding_order pays only one cell on a hub-and-spoke mutual cycle" {
    const allocator = std.testing.allocator;
    // Hub 0 <-> leaves 1, 2, 3: placing hub last leaves 1, 2, 3 cell-free.
    var res = try analyze(allocator, 4, &.{
        .{ .from = 0, .to = 1 },
        .{ .from = 1, .to = 0 },
        .{ .from = 0, .to = 2 },
        .{ .from = 2, .to = 0 },
        .{ .from = 0, .to = 3 },
        .{ .from = 3, .to = 0 },
    });
    defer res.deinit(allocator);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 0 }, res.order);
    try std.testing.expectEqualSlices(bool, &.{ true, false, false, false }, res.needs_cell);
}
