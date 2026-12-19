const std = @import("std");
const runtime = @import("runtime");
const types = runtime.types;
const AttrPosEntry = runtime.heap.AttrPosEntry;

const opcode_mod = @import("../../opcode.zig");
const encoding = @import("../../encoding.zig");
const common = @import("wire.zig");

const Error = common.Error;
const corruptAt = common.corruptAt;
const readW = common.readWidth;
const writeW = common.writeWidth;

/// Flat patch lists collected lock-free during `validateAndRemapInterns`.
/// Inside `CommitContext.prepare` (which holds `ChunkRegistry`'s write lock),
/// remapping chunk/deferred operands and trivial closure ids walks ONLY these
/// recorded pointers instead of re-decoding bytecode or re-classifying chunks.
pub const PatchList = struct {
    chunk_b4: std.ArrayListUnmanaged([*]u8) = .empty,
    chunk_b2: std.ArrayListUnmanaged([*]u8) = .empty,
    deferred_b4: std.ArrayListUnmanaged([*]u8) = .empty,
    trivial_closure_chunks: std.ArrayListUnmanaged(u32) = .empty,
    has_narrow_chunk_id: bool = false,
    max_narrow_chunk_ordinal: u32 = 0,
};

fn boundedRange(start: u32, count: u32, limit: usize, debug: bool) Error!void {
    const end = std.math.add(u32, start, count) catch return corruptAt(@src(), debug);
    if (@as(usize, end) > limit) return corruptAt(@src(), debug);
}

fn fixedFieldBytes(f: opcode_mod.Operand) ?usize {
    return switch (f) {
        .skip, .deferred_id, .chunk_id, .intern => |w| w.bytes(),
        .const_idx => 2,
        .slot => |s| s.w.bytes(),
        .cap1 => 3,
        .count => |c| c.w.bytes(),
        .jump => 4,
        .captures, .captures_slot, .attr_path, .bind, .mix => null,
    };
}

fn fixedInstructionBytes(comptime op: opcode_mod.OpCode) ?usize {
    const fields = opcode_mod.layout(op);
    var total: usize = 1;
    for (fields) |f| {
        total += fixedFieldBytes(f) orelse return null;
    }
    return total;
}

/// Validate one decoded chunk's bytecode in a single comptime-specialized pass,
/// check intern/side-table bounds, remap all intern-id operands in place, and
/// record chunk/deferred operand pointers in `patches` — all lock-free before
/// acquiring the global ChunkRegistry mutex.
pub fn validateAndRemapInterns(
    code: []u8,
    chunk_ordinal: u32,
    deferred_count: u32,
    strtab: []const types.InternId,
    const_count: u32,
    attr_names: []const types.InternId,
    attr_pos: []AttrPosEntry,
    capture_bytes_len: u32,
    patches: *PatchList,
    scratch: std.mem.Allocator,
    debug: bool,
) Error!void {
    const str_count: u32 = @intCast(strtab.len);
    var ip: usize = 0;
    while (ip < code.len) {
        const op_byte = code[ip];
        if (op_byte >= opcode_mod.count) return corruptAt(@src(), debug);
        const op: opcode_mod.OpCode = @fromBackingInt(@intCast(op_byte));
        switch (op) {
            inline else => |comptime_op| {
                @setEvalBranchQuota(20_000);
                const fields = comptime opcode_mod.layout(comptime_op);
                if (comptime fixedInstructionBytes(comptime_op)) |fixed_len| {
                    if (code.len - ip < fixed_len) return corruptAt(@src(), debug);
                    comptime var field_off: usize = 1;
                    inline for (fields) |field| {
                        switch (field) {
                            .deferred_id => |w| {
                                comptime std.debug.assert(w == .b4);
                                const ordinal = encoding.readU32(code, ip + field_off);
                                if (ordinal >= deferred_count) return corruptAt(@src(), debug);
                                patches.deferred_b4.append(scratch, code.ptr + ip + field_off) catch return error.OutOfMemory;
                            },
                            .chunk_id => |w| {
                                const ordinal = readW(code, ip + field_off, w);
                                if (ordinal >= chunk_ordinal) return corruptAt(@src(), debug);
                                if (comptime w == .b2) {
                                    patches.chunk_b2.append(scratch, code.ptr + ip + field_off) catch return error.OutOfMemory;
                                    if (!patches.has_narrow_chunk_id or ordinal > patches.max_narrow_chunk_ordinal) {
                                        patches.has_narrow_chunk_id = true;
                                        patches.max_narrow_chunk_ordinal = ordinal;
                                    }
                                } else {
                                    comptime std.debug.assert(w == .b4);
                                    patches.chunk_b4.append(scratch, code.ptr + ip + field_off) catch return error.OutOfMemory;
                                }
                            },
                            .intern => |w| {
                                const idx = readW(code, ip + field_off, w);
                                if (idx >= str_count) return corruptAt(@src(), debug);
                                const new_id = strtab[idx];
                                if (comptime w == .b2) {
                                    if (new_id > 0xFFFF) return error.Unfit;
                                }
                                writeW(code, ip + field_off, w, new_id);
                            },
                            .const_idx => {
                                if (encoding.readU16(code, ip + field_off) >= const_count) return corruptAt(@src(), debug);
                            },
                            .cap1 => {
                                if (code[ip + field_off] > 1) return corruptAt(@src(), debug);
                            },
                            .skip, .slot, .count, .jump => {},
                            .captures, .captures_slot, .attr_path, .bind, .mix => comptime unreachable,
                        }
                        field_off += comptime fixedFieldBytes(field).?;
                    }
                    comptime std.debug.assert(field_off == fixed_len);

                    switch (comptime_op) {
                        .attrs_new_named_srt, .attrs_new_named => {
                            const count = encoding.readU16(code, ip + 1);
                            const names_start = encoding.readU32(code, ip + 3);
                            try boundedRange(names_start, count, attr_names.len, debug);
                            if (comptime comptime_op == .attrs_new_named_srt) {
                                fixNamedSortedOrder(code, ip, .attrs_new_named, attr_names[names_start .. names_start + count]);
                            }
                        },
                        .attrs_new_named_pos_srt, .attrs_new_named_pos => {
                            const count = encoding.readU16(code, ip + 1);
                            const names_start = encoding.readU32(code, ip + 3);
                            const pos_count = encoding.readU16(code, ip + 7);
                            const pos_start = encoding.readU32(code, ip + 9);
                            try boundedRange(names_start, count, attr_names.len, debug);
                            try boundedRange(pos_start, pos_count, attr_pos.len, debug);
                            if (comptime comptime_op == .attrs_new_named_pos_srt) {
                                fixNamedSortedOrder(code, ip, .attrs_new_named_pos, attr_names[names_start .. names_start + count]);
                                sortAttrPos(attr_pos[pos_start .. pos_start + pos_count]);
                            }
                        },
                        .attrs_new_dyn_pos => try boundedRange(encoding.readU32(code, ip + 1), 1, attr_pos.len, debug),
                        .thunk_defer => {
                            const capture_count: u32 = encoding.readU16(code, ip + 9);
                            const capture_start = encoding.readU32(code, ip + 5);
                            const byte_len = std.math.mul(u32, capture_count, 3) catch return corruptAt(@src(), debug);
                            try boundedRange(capture_start, byte_len, capture_bytes_len, debug);
                        },
                        else => {},
                    }
                    ip += fixed_len;
                } else {
                    comptime {
                        std.debug.assert(comptime_op != .attrs_new_named_srt and
                            comptime_op != .attrs_new_named and
                            comptime_op != .attrs_new_named_pos_srt and
                            comptime_op != .attrs_new_named_pos and
                            comptime_op != .attrs_new_dyn_pos and
                            comptime_op != .thunk_defer);
                    }
                    var off = ip + 1;
                    inline for (fields) |field| {
                        switch (field) {
                            .chunk_id => |w| {
                                const w_bytes = comptime w.bytes();
                                if (code.len - off < w_bytes) return corruptAt(@src(), debug);
                                const ordinal = readW(code, off, w);
                                if (ordinal >= chunk_ordinal) return corruptAt(@src(), debug);
                                if (comptime w == .b2) {
                                    patches.chunk_b2.append(scratch, code.ptr + off) catch return error.OutOfMemory;
                                    if (!patches.has_narrow_chunk_id or ordinal > patches.max_narrow_chunk_ordinal) {
                                        patches.has_narrow_chunk_id = true;
                                        patches.max_narrow_chunk_ordinal = ordinal;
                                    }
                                } else {
                                    comptime std.debug.assert(w == .b4);
                                    patches.chunk_b4.append(scratch, code.ptr + off) catch return error.OutOfMemory;
                                }
                                off += w_bytes;
                            },
                            .captures, .captures_slot => {
                                if (code.len - off < 2) return corruptAt(@src(), debug);
                                const desc_count: usize = encoding.readU16(code, off);
                                const extra: usize = if (comptime field == .captures_slot) 1 else 0;
                                const total_len = 2 + desc_count * 3 + extra;
                                if (code.len - off < total_len) return corruptAt(@src(), debug);
                                var p = off + 2;
                                var ci: usize = 0;
                                while (ci < desc_count) : (ci += 1) {
                                    if (code[p] > 1) return corruptAt(@src(), debug);
                                    p += 3;
                                }
                                off += total_len;
                            },
                            .attr_path => |w| {
                                if (code.len - off < 1) return corruptAt(@src(), debug);
                                const seg_count: usize = code[off];
                                const w_bytes = comptime w.bytes();
                                const total_len = 1 + seg_count * w_bytes;
                                if (code.len - off < total_len) return corruptAt(@src(), debug);
                                var p = off + 1;
                                var si: usize = 0;
                                while (si < seg_count) : (si += 1) {
                                    const idx = readW(code, p, w);
                                    if (idx >= str_count) return corruptAt(@src(), debug);
                                    const new_id = strtab[idx];
                                    if (comptime w == .b2) {
                                        if (new_id > 0xFFFF) return error.Unfit;
                                    }
                                    writeW(code, p, w, new_id);
                                    p += w_bytes;
                                }
                                off += total_len;
                            },
                            .bind => |w| {
                                if (code.len - off < 4) return corruptAt(@src(), debug);
                                if (code[off] > 1 or code[off + 1] > 1) return corruptAt(@src(), debug);
                                const bind_count: usize = encoding.readU16(code, off + 2);
                                const pair_bytes: usize = comptime (w.bytes() + 2);
                                const total_len = 4 + bind_count * pair_bytes;
                                if (code.len - off < total_len) return corruptAt(@src(), debug);
                                var p = off + 4;
                                var bi: usize = 0;
                                var sorted = true;
                                var prev_id: u32 = 0;
                                while (bi < bind_count) : (bi += 1) {
                                    const idx = readW(code, p, w);
                                    if (idx >= str_count) return corruptAt(@src(), debug);
                                    const new_id = strtab[idx];
                                    if (comptime w == .b2) {
                                        if (new_id > 0xFFFF) return error.Unfit;
                                    }
                                    writeW(code, p, w, new_id);
                                    if (bi > 0 and prev_id > new_id) sorted = false;
                                    prev_id = new_id;
                                    p += pair_bytes;
                                }
                                if (!sorted) sortBindPairs(w, code[off + 4 .. off + total_len], bind_count);
                                off += total_len;
                            },
                            .mix => {
                                if (code.len - off < 2) return corruptAt(@src(), debug);
                                const seg_count: usize = code[off];
                                const expected_dynamic = code[off + 1];
                                var dynamic: u8 = 0;
                                var p = off + 2;
                                var mi: usize = 0;
                                while (mi < seg_count) : (mi += 1) {
                                    if (p >= code.len) return corruptAt(@src(), debug);
                                    const tag = code[p];
                                    p += 1;
                                    switch (tag) {
                                        0 => {
                                            if (code.len - p < 4) return corruptAt(@src(), debug);
                                            const idx = encoding.readU32(code, p);
                                            if (idx >= str_count) return corruptAt(@src(), debug);
                                            writeW(code, p, .b4, strtab[idx]);
                                            p += 4;
                                        },
                                        1 => dynamic +|= 1,
                                        else => return corruptAt(@src(), debug),
                                    }
                                }
                                if (dynamic != expected_dynamic) return corruptAt(@src(), debug);
                                off = p;
                            },
                            .deferred_id, .intern, .const_idx, .cap1, .skip, .slot, .count, .jump => {
                                // Future-proof fallback if any variable-length op adds a fixed scalar field.
                                const len = opcode_mod.checkedFieldLen(field, code, off) catch return corruptAt(@src(), debug);
                                switch (field) {
                                    .deferred_id => |w| {
                                        comptime std.debug.assert(w == .b4);
                                        const ordinal = encoding.readU32(code, off);
                                        if (ordinal >= deferred_count) return corruptAt(@src(), debug);
                                        patches.deferred_b4.append(scratch, code.ptr + off) catch return error.OutOfMemory;
                                    },
                                    .intern => |w| {
                                        const idx = readW(code, off, w);
                                        if (idx >= str_count) return corruptAt(@src(), debug);
                                        const new_id = strtab[idx];
                                        if (comptime w == .b2) {
                                            if (new_id > 0xFFFF) return error.Unfit;
                                        }
                                        writeW(code, off, w, new_id);
                                    },
                                    .const_idx => {
                                        if (encoding.readU16(code, off) >= const_count) return corruptAt(@src(), debug);
                                    },
                                    .cap1, .skip, .slot, .count, .jump => {},
                                    else => comptime unreachable,
                                }
                                off += len;
                            },
                        }
                    }
                    ip = off;
                }
            },
        }
    }
}

fn fixNamedSortedOrder(code: []u8, ip: usize, unsorted_op: opcode_mod.OpCode, names: []const types.InternId) void {
    var i: usize = 1;
    while (i < names.len) : (i += 1) {
        if (names[i - 1] >= names[i]) {
            code[ip] = @backingInt(unsorted_op);
            return;
        }
    }
}

fn sortAttrPos(positions: []AttrPosEntry) void {
    if (positions.len < 2) return;
    var sorted = true;
    for (positions[1..], positions[0 .. positions.len - 1]) |cur, prev| {
        if (prev.name > cur.name) {
            sorted = false;
            break;
        }
    }
    if (sorted) return;
    std.mem.sort(AttrPosEntry, positions, {}, struct {
        fn lessThan(_: void, a: AttrPosEntry, b: AttrPosEntry) bool {
            return a.name < b.name;
        }
    }.lessThan);
}

fn sortBindPairs(comptime w: opcode_mod.Width, pairs: []u8, count: usize) void {
    const pair_bytes: usize = comptime (w.bytes() + 2);
    var i: usize = 1;
    while (i < count) : (i += 1) {
        var j = i;
        while (j > 0) : (j -= 1) {
            const a_at = (j - 1) * pair_bytes;
            const b_at = j * pair_bytes;
            const a_id = readW(pairs, a_at, w);
            const b_id = readW(pairs, b_at, w);
            if (a_id <= b_id) break;
            var tmp: [6]u8 = undefined;
            @memcpy(tmp[0..pair_bytes], pairs[a_at .. a_at + pair_bytes]);
            std.mem.copyForwards(u8, pairs[a_at .. a_at + pair_bytes], pairs[b_at .. b_at + pair_bytes]);
            @memcpy(pairs[b_at .. b_at + pair_bytes], tmp[0..pair_bytes]);
        }
    }
}
