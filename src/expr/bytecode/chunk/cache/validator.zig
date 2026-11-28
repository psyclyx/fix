const std = @import("std");
const types = @import("runtime").types;

const opcode_mod = @import("../../opcode.zig");
const encoding = @import("../../encoding.zig");
const common = @import("wire.zig");

const Error = common.Error;
const corruptAt = common.corruptAt;
const readW = common.readWidth;
const writeW = common.writeWidth;

pub const CodeMeta = struct {
    has_narrow_chunk_id: bool = false,
    has_chunk_or_deferred: bool = false,
};

fn validateIndex(index: u32, count: u32, debug: bool) Error!void {
    if (index >= count) return corruptAt(@src(), debug);
}

fn boundedRange(start: u32, count: u32, limit: usize, debug: bool) Error!void {
    const end = std.math.add(u32, start, count) catch return corruptAt(@src(), debug);
    if (@as(usize, end) > limit) return corruptAt(@src(), debug);
}

/// Validate one decoded chunk's bytecode, check intern/side-table bounds, and
/// remap all intern-id operands in place — all lock-free before acquiring the
/// global ChunkRegistry mutex. Returns whether the chunk carries any chunk or
/// deferred references (or narrow 2-byte chunk ids) that still need patching
/// once the registry batch assigns real ids.
pub fn validateAndRemapInterns(
    code: []u8,
    chunk_ordinal: u32,
    deferred_count: u32,
    strtab: []const types.InternId,
    const_count: u32,
    attr_names: []const types.InternId,
    attr_pos: []@import("runtime").heap.AttrPosEntry,
    capture_bytes_len: u32,
    debug: bool,
) Error!CodeMeta {
    const str_count: u32 = @intCast(strtab.len);
    var meta: CodeMeta = .{};
    var cursor: opcode_mod.InstructionCursor = .{ .code = code };
    while (cursor.next() catch return corruptAt(@src(), debug)) |insn| {
        var off = insn.ip + 1;
        for (opcode_mod.layout(insn.op)) |field| {
            const len = opcode_mod.checkedFieldLen(field, code, off) catch return corruptAt(@src(), debug);
            switch (field) {
                .deferred_id => |w| {
                    try validateIndex(readW(code, off, w), deferred_count, debug);
                    meta.has_chunk_or_deferred = true;
                },
                .chunk_id => |w| {
                    const ordinal = readW(code, off, w);
                    try validateIndex(ordinal, chunk_ordinal, debug);
                    meta.has_chunk_or_deferred = true;
                    if (w == .b2) meta.has_narrow_chunk_id = true;
                },
                .intern => |w| {
                    const idx = readW(code, off, w);
                    try validateIndex(idx, str_count, debug);
                    const new_id = strtab[idx];
                    if (w == .b2 and new_id > 0xFFFF) return error.Unfit;
                    writeW(code, off, w, new_id);
                },
                .const_idx => try validateIndex(encoding.readU16(code, off), const_count, debug),
                .attr_path => |w| {
                    const count = code[off];
                    var p = off + 1;
                    var i: usize = 0;
                    while (i < count) : (i += 1) {
                        const idx = readW(code, p, w);
                        try validateIndex(idx, str_count, debug);
                        const new_id = strtab[idx];
                        if (w == .b2 and new_id > 0xFFFF) return error.Unfit;
                        writeW(code, p, w, new_id);
                        p += w.bytes();
                    }
                },
                .bind => |w| {
                    const count = encoding.readU16(code, off + 2);
                    var p = off + 4;
                    var i: usize = 0;
                    while (i < count) : (i += 1) {
                        const idx = readW(code, p, w);
                        try validateIndex(idx, str_count, debug);
                        const new_id = strtab[idx];
                        if (w == .b2 and new_id > 0xFFFF) return error.Unfit;
                        writeW(code, p, w, new_id);
                        p += w.bytes() + 2;
                    }
                },
                .mix => {
                    const count = code[off];
                    var p = off + 2;
                    var i: usize = 0;
                    while (i < count) : (i += 1) {
                        const tag = code[p];
                        p += 1;
                        if (tag == 0) {
                            const idx = encoding.readU32(code, p);
                            try validateIndex(idx, str_count, debug);
                            writeW(code, p, .b4, strtab[idx]);
                            p += 4;
                        }
                    }
                },
                .skip, .slot, .cap1, .count, .jump, .captures, .captures_slot => {},
            }
            off += len;
        }
        std.debug.assert(off == insn.end);

        switch (insn.op) {
            .attrs_new_named_srt, .attrs_new_named => {
                const count = encoding.readU16(code, insn.ip + 1);
                const names_start = encoding.readU32(code, insn.ip + 3);
                try boundedRange(names_start, count, attr_names.len, debug);
                if (insn.op == .attrs_new_named_srt) fixNamedSortedOrder(code, insn.ip, .attrs_new_named, attr_names[names_start .. names_start + count]);
            },
            .attrs_new_named_pos_srt, .attrs_new_named_pos => {
                const count = encoding.readU16(code, insn.ip + 1);
                const names_start = encoding.readU32(code, insn.ip + 3);
                const pos_count = encoding.readU16(code, insn.ip + 7);
                const pos_start = encoding.readU32(code, insn.ip + 9);
                try boundedRange(names_start, count, attr_names.len, debug);
                try boundedRange(pos_start, pos_count, attr_pos.len, debug);
                if (insn.op == .attrs_new_named_pos_srt) {
                    fixNamedSortedOrder(code, insn.ip, .attrs_new_named_pos, attr_names[names_start .. names_start + count]);
                    std.mem.sort(@import("runtime").heap.AttrPosEntry, attr_pos[pos_start .. pos_start + pos_count], {}, struct {
                        fn lessThan(_: void, a: @import("runtime").heap.AttrPosEntry, b: @import("runtime").heap.AttrPosEntry) bool {
                            return a.name < b.name;
                        }
                    }.lessThan);
                }
            },
            .attr_bind, .attr_bind_w => {
                const wide = insn.op == .attr_bind_w;
                const pair_bytes: usize = (if (wide) @as(usize, 4) else 2) + 2;
                const count = encoding.readU16(code, insn.ip + 3);
                const pairs_at = insn.ip + 5;
                var i: usize = 1;
                while (i < count) : (i += 1) {
                    var j = i;
                    while (j > 0) : (j -= 1) {
                        const a_at = pairs_at + (j - 1) * pair_bytes;
                        const b_at = pairs_at + j * pair_bytes;
                        const a_id = if (wide) encoding.readU32(code, a_at) else encoding.readU16(code, a_at);
                        const b_id = if (wide) encoding.readU32(code, b_at) else encoding.readU16(code, b_at);
                        if (a_id <= b_id) break;
                        var tmp: [6]u8 = undefined;
                        @memcpy(tmp[0..pair_bytes], code[a_at .. a_at + pair_bytes]);
                        std.mem.copyForwards(u8, code[a_at .. a_at + pair_bytes], code[b_at .. b_at + pair_bytes]);
                        @memcpy(code[b_at .. b_at + pair_bytes], tmp[0..pair_bytes]);
                    }
                }
            },
            .thunk_defer => {
                const capture_count: u32 = encoding.readU16(code, insn.ip + 9);
                const capture_start = encoding.readU32(code, insn.ip + 5);
                const byte_len = std.math.mul(u32, capture_count, 3) catch return corruptAt(@src(), debug);
                try boundedRange(capture_start, byte_len, capture_bytes_len, debug);
            },
            else => {},
        }
    }
    return meta;
}

fn fixNamedSortedOrder(code: []u8, ip: usize, unsorted_op: opcode_mod.OpCode, names: []const types.InternId) void {
    var i: usize = 1;
    while (i < names.len) : (i += 1) {
        if (names[i - 1] >= names[i]) {
            code[ip] = @intFromEnum(unsorted_op);
            return;
        }
    }
}

/// Verify narrow 2-byte chunk_id operands fit the assigned ChunkIds (cold path:
/// wide-id cached units never carry narrow chunk_ids and skip this in O(1)).
pub fn checkNarrowChunkIds(code: []const u8, chunk_ids: []const types.ChunkId) Error!void {
    var ip: usize = 0;
    while (ip < code.len) {
        const op: opcode_mod.OpCode = @enumFromInt(code[ip]);
        var off = ip + 1;
        for (opcode_mod.layout(op)) |field| {
            if (field == .chunk_id and field.chunk_id == .b2) {
                if (chunk_ids[readW(code, off, .b2)] > 0xFFFF) return error.Unfit;
            }
            off += opcode_mod.fieldLen(field, code, off);
        }
        ip = off;
    }
}

/// Patch validated `.chunk_id` and `.deferred_id` operands in place once the
/// registry/deferred batches have assigned real ids.
pub fn remapChunkAndDeferredIds(
    code: []u8,
    chunk_ids: []const types.ChunkId,
    deferred_ids: []const u32,
) void {
    var ip: usize = 0;
    while (ip < code.len) {
        const op: opcode_mod.OpCode = @enumFromInt(code[ip]);
        var off = ip + 1;
        for (opcode_mod.layout(op)) |field| {
            switch (field) {
                .chunk_id => |w| writeW(code, off, w, chunk_ids[readW(code, off, w)]),
                .deferred_id => |w| writeW(code, off, w, deferred_ids[readW(code, off, w)]),
                else => {},
            }
            off += opcode_mod.fieldLen(field, code, off);
        }
        ip = off;
    }
}
