//! Ceiling censuses for structural math tracks (`-Dprof-main` only):
//! 1. Row polymorphism / interned Shapes (Hidden Classes) + per-site Shape IC
//! 2. Functorial / virtual `MappedAttrs` (size & forced/demanded ratio + fusion)
//! 3. Shortcut list deforestation / stream fusion (`map`/`genList` -> consumers)
//!
//! Zero-cost when `!prof.enabled`.

const std = @import("std");
const prof = @import("prof.zig");
const prof_census = @import("prof_census.zig");
const pct = prof.pct;
const inc = prof_census.ctxInc;
const types = @import("runtime").types;

// ---- 1. Row Shapes (Hidden Classes) ----

pub const ShapeCensus = struct {
    created_static_named: u64 = 0,
    entries_static_named: u64 = 0,
    created_dynamic_lit: u64 = 0,
    entries_dynamic_lit: u64 = 0,
    created_mapattrs: u64 = 0,
    entries_mapattrs: u64 = 0,
    created_strict_merge: u64 = 0,
    entries_strict_merge: u64 = 0,
    created_other: u64 = 0,
    entries_other: u64 = 0,

    // Worker-0 attr_cache-miss Shape-IC simulation (`(chunk_id, ip) -> shape_hash`).
    miss_attrs: u64 = 0,
    miss_no_frame: u64 = 0,
    ic1_hits: u64 = 0,
    ic2_hits: u64 = 0,
    unique_shapes_seen: u64 = 0,

    // Worker-0 repeated `(shape_L, shape_R)` pair simulation on strict/lazy merges.
    merge_pair_total: u64 = 0,
    merge_pair_repeat: u64 = 0,
};

pub var shapes: ShapeCensus = .{};

const ic_table_size: usize = 8192;
const SiteIC = struct {
    site_key: u64 = 0,
    shape0: u64 = 0,
    shape1: u64 = 0,
};
var site_ic: [ic_table_size]SiteIC = @splat(.{});
var seen_shapes: [16384]u64 = @splat(0);
var merge_pairs: [8192]u64 = @splat(0);

pub fn hashNames(names: []const types.InternId) u64 {
    const h = std.hash.Wyhash.hash(0x5A9E_C1A5, std.mem.sliceAsBytes(names));
    return if (h == 0) 1 else h;
}

/// Worker-0-only simulation of monomorphic (1-entry) and polymorphic (2-entry)
/// per-bytecode-site Shape ICs on `attr_cache` misses.
pub fn recordAttrMissShape(chunk_id: u32, ip: u32, has_frame: bool, names: []const types.InternId) void {
    if (comptime !prof.enabled) return;
    shapes.miss_attrs += 1;
    const sh = hashNames(names);
    const sidx: usize = @intCast(sh & (seen_shapes.len - 1));
    if (seen_shapes[sidx] == 0) {
        seen_shapes[sidx] = sh;
        shapes.unique_shapes_seen += 1;
    }
    if (!has_frame) {
        shapes.miss_no_frame += 1;
        return;
    }
    const site_key: u64 = ((@as(u64, chunk_id) << 32) | @as(u64, ip)) | 1;
    const h = std.hash.Wyhash.hash(0x1C51_7E01, std.mem.asBytes(&site_key));
    const slot = &site_ic[@intCast(h & (ic_table_size - 1))];
    if (slot.site_key == site_key) {
        if (slot.shape0 == sh) {
            shapes.ic1_hits += 1;
            shapes.ic2_hits += 1;
            return;
        }
        if (slot.shape1 == sh) {
            shapes.ic2_hits += 1;
            // LRU swap into shape0 for realistic 2-entry IC hit accounting
            slot.shape1 = slot.shape0;
            slot.shape0 = sh;
            return;
        }
        slot.shape1 = slot.shape0;
        slot.shape0 = sh;
    } else {
        slot.* = .{ .site_key = site_key, .shape0 = sh, .shape1 = 0 };
    }
}

/// Worker-0-only repeated `(shape_L, shape_R)` pair check for merge plans.
pub fn recordMergeShapePair(left_names: []const types.InternId, right_names: []const types.InternId) void {
    if (comptime !prof.enabled) return;
    shapes.merge_pair_total += 1;
    const sl = hashNames(left_names);
    const sr = hashNames(right_names);
    const pair = sl *% 0x9E37_79B9_7F4A_7C15 ^ sr;
    const nonzero = if (pair == 0) 1 else pair;
    const idx: usize = @intCast((nonzero ^ (nonzero >> 17)) & (merge_pairs.len - 1));
    if (merge_pairs[idx] == nonzero) {
        shapes.merge_pair_repeat += 1;
    } else {
        merge_pairs[idx] = nonzero;
    }
}

// ---- 2. Functorial MappedAttrs ----

pub const MapAttrsCensus = struct {
    calls: u64 = 0,
    entries_total: u64 = 0,
    // buckets: [0]<=4, [1]=5..16, [2]=17..64, [3]=65..256, [4]=257+
    bucket_calls: [5]u64 = @splat(0),
    bucket_entries: [5]u64 = @splat(0),
    chained_mapattrs_calls: u64 = 0,
    chained_mapattrs_entries: u64 = 0,
    intersect_on_mapattrs: u64 = 0,
    thunks_claimed: u64 = 0,
    thunks_demanded: u64 = 0,
};

pub var mapattrs: MapAttrsCensus = .{};

pub inline fn recordMapAttrsCall(len: usize, input_is_mapped: bool) void {
    if (comptime !prof.enabled) return;
    inc(&mapattrs.calls, 1);
    inc(&mapattrs.entries_total, len);
    const b: usize = if (len <= 4) 0 else if (len <= 16) 1 else if (len <= 64) 2 else if (len <= 256) 3 else 4;
    inc(&mapattrs.bucket_calls[b], 1);
    inc(&mapattrs.bucket_entries[b], len);
    if (input_is_mapped) {
        inc(&mapattrs.chained_mapattrs_calls, 1);
        inc(&mapattrs.chained_mapattrs_entries, len);
    }
}

// ---- 3. Shortcut List Deforestation / Stream Fusion ----

pub const ListFusionCensus = struct {
    map_calls: u64 = 0,
    map_items: u64 = 0,
    genlist_calls: u64 = 0,
    genlist_items: u64 = 0,
    // Consumers receiving a list whose first item is a `genlist_apply` thunk
    // (produced by `map` or `genList`):
    cons_concat_calls: u64 = 0,
    cons_concat_items: u64 = 0,
    cons_foldl_calls: u64 = 0,
    cons_foldl_items: u64 = 0,
    cons_filter_calls: u64 = 0,
    cons_filter_items: u64 = 0,
    cons_any_all_calls: u64 = 0,
    cons_any_all_items: u64 = 0,
    cons_catattrs_calls: u64 = 0,
    cons_catattrs_items: u64 = 0,
    cons_listtoattrs_calls: u64 = 0,
    cons_listtoattrs_items: u64 = 0,
    cons_map_calls: u64 = 0,
    cons_map_items: u64 = 0,
    cons_length_calls: u64 = 0,
    cons_length_items: u64 = 0,
};

pub var fusion: ListFusionCensus = .{};

pub fn report() void {
    if (comptime !prof.enabled) return;
    const total_created = shapes.created_static_named + shapes.created_dynamic_lit +
        shapes.created_mapattrs + shapes.created_strict_merge + shapes.created_other;
    const total_entries = shapes.entries_static_named + shapes.entries_dynamic_lit +
        shapes.entries_mapattrs + shapes.entries_strict_merge + shapes.entries_other;
    if (total_created != 0 or shapes.miss_attrs != 0) {
        std.debug.print(
            "prof math-shapes created (all workers): total={d} ({d} entries) | static_named={d} ({d:.1}%, {d} entries {d:.1}%) mapattrs={d} ({d} entries {d:.1}%) strict_merge={d} ({d} entries) dyn={d} other={d}\n",
            .{
                total_created,
                total_entries,
                shapes.created_static_named,
                pct(shapes.created_static_named, total_created),
                shapes.entries_static_named,
                pct(shapes.entries_static_named, total_entries),
                shapes.created_mapattrs,
                shapes.entries_mapattrs,
                pct(shapes.entries_mapattrs, total_entries),
                shapes.created_strict_merge,
                shapes.entries_strict_merge,
                shapes.created_dynamic_lit,
                shapes.created_other,
            },
        );
        std.debug.print(
            "prof math-shapes lookup IC (w0 attr-cache misses): miss_attrs={d} (no_frame={d}) | mono-IC1={d} ({d:.1}%) poly-IC2={d} ({d:.1}%) unique_shapes~={d} | merge_shape_pairs={d} repeat={d} ({d:.1}%)\n",
            .{
                shapes.miss_attrs,
                shapes.miss_no_frame,
                shapes.ic1_hits,
                pct(shapes.ic1_hits, shapes.miss_attrs),
                shapes.ic2_hits,
                pct(shapes.ic2_hits, shapes.miss_attrs),
                shapes.unique_shapes_seen,
                shapes.merge_pair_total,
                shapes.merge_pair_repeat,
                pct(shapes.merge_pair_repeat, shapes.merge_pair_total),
            },
        );
    }
    if (mapattrs.calls != 0) {
        std.debug.print(
            "prof math-mapattrs (all workers): calls={d} entries={d} | claimed={d} ({d:.1}%) demanded={d} ({d:.1}%) | chained={d} ({d} entries) intersect_on_mapped={d}\n",
            .{
                mapattrs.calls,
                mapattrs.entries_total,
                mapattrs.thunks_claimed,
                pct(mapattrs.thunks_claimed, mapattrs.entries_total),
                mapattrs.thunks_demanded,
                pct(mapattrs.thunks_demanded, mapattrs.entries_total),
                mapattrs.chained_mapattrs_calls,
                mapattrs.chained_mapattrs_entries,
                mapattrs.intersect_on_mapattrs,
            },
        );
        std.debug.print(
            "prof math-mapattrs sizes (calls/entries): <=4={d}/{d} 5..16={d}/{d} 17..64={d}/{d} 65..256={d}/{d} 257+={d}/{d}\n",
            .{
                mapattrs.bucket_calls[0], mapattrs.bucket_entries[0],
                mapattrs.bucket_calls[1], mapattrs.bucket_entries[1],
                mapattrs.bucket_calls[2], mapattrs.bucket_entries[2],
                mapattrs.bucket_calls[3], mapattrs.bucket_entries[3],
                mapattrs.bucket_calls[4], mapattrs.bucket_entries[4],
            },
        );
    }
    if (fusion.map_calls != 0 or fusion.genlist_calls != 0) {
        const prod_items = fusion.map_items + fusion.genlist_items;
        const fused_items = fusion.cons_concat_items + fusion.cons_foldl_items + fusion.cons_filter_items +
            fusion.cons_any_all_items + fusion.cons_catattrs_items + fusion.cons_listtoattrs_items +
            fusion.cons_map_items + fusion.cons_length_items;
        std.debug.print(
            "prof math-fusion (all workers): map={d}/{d} genList={d}/{d} | fusible-consumer items={d} ({d:.1}% of produced): concat={d}/{d} foldl'={d}/{d} filter={d}/{d} any/all={d}/{d} catAttrs={d}/{d} listToAttrs={d}/{d} map={d}/{d} length={d}/{d}\n",
            .{
                fusion.map_calls,              fusion.map_items,
                fusion.genlist_calls,          fusion.genlist_items,
                fused_items,                   pct(fused_items, prod_items),
                fusion.cons_concat_calls,      fusion.cons_concat_items,
                fusion.cons_foldl_calls,       fusion.cons_foldl_items,
                fusion.cons_filter_calls,      fusion.cons_filter_items,
                fusion.cons_any_all_calls,     fusion.cons_any_all_items,
                fusion.cons_catattrs_calls,    fusion.cons_catattrs_items,
                fusion.cons_listtoattrs_calls, fusion.cons_listtoattrs_items,
                fusion.cons_map_calls,         fusion.cons_map_items,
                fusion.cons_length_calls,      fusion.cons_length_items,
            },
        );
    }
}
