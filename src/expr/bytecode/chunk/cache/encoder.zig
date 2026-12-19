//! Compile-unit encoder: normalize process-local ids and emit the v8 sectioned wire format.

const std = @import("std");
const runtime = @import("runtime");
const types = runtime.types;
const Value = runtime.value.Value;
const InternTable = runtime.intern.InternTable;
const ObjectHeap = runtime.heap.ObjectHeap;
const AttrEntry = runtime.heap.AttrEntry;
const AttrPosEntry = runtime.heap.AttrPosEntry;
const rt_int = runtime.int;
const ast = @import("syntax").ast;
const arena_mod = @import("base").arena;
const opcode_mod = @import("../../opcode.zig");
const OpCode = opcode_mod.OpCode;
const Operand = opcode_mod.Operand;
const encoding = @import("../../encoding.zig");
const name_tree_mod = @import("../../name_tree.zig");
const NameId = name_tree_mod.NameId;
const root_name_id = name_tree_mod.root_name_id;
const model = @import("../model.zig");
const Chunk = model.Chunk;
const registry_mod = @import("../registry.zig");
const Capture = @import("../../../compiler/types.zig").Capture;
const deferred_table = @import("../../../compiler/deferred_table.zig");
const common = @import("wire.zig");
const Error = common.Error;
const UnitRecord = common.UnitRecord;
const readW = common.readWidth;
const writeW = common.writeWidth;
const wrapErr = common.wrapErr;
const format_version = common.format_version;
const checksum_start = common.checksum_start;
const checksum_end = common.checksum_end;
const checksum_seed = common.checksum_seed;

const NameNodeRec = struct { parent: u32, segment: u32, synthetic: u8 };
const ScopeKey = struct { ptr: usize, len: usize };

fn appendCompactU32(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, v: u32) Error!void {
    if (v < 0xFF) {
        try out.append(allocator, @intCast(v));
    } else {
        try out.append(allocator, 0xFF);
        try encoding.writeU32(out, allocator, v);
    }
}

fn appendU64(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, v: u64) Error!void {
    try encoding.writeU32(out, allocator, @truncate(v));
    try encoding.writeU32(out, allocator, @truncate(v >> 32));
}

const UnitTotals = struct {
    default_file: ?types.InternId = null,
    smap_compact: bool = true,
    attr_pos_default_file: bool = true,
    code_bytes: u32 = 0,
    const_count: u32 = 0,
    attr_names: u32 = 0,
    attr_pos: u32 = 0,
    fargs: u32 = 0,
    farg_pos: u32 = 0,
    capture_bytes: u32 = 0,
    source_map: u32 = 0,
};

const Writer = struct {
    allocator: std.mem.Allocator,
    intern: *InternTable,
    heap: *ObjectHeap,
    registry: *const registry_mod.ChunkRegistry,
    scopes_buf: std.ArrayListUnmanaged(u8) = .empty,
    deferred_buf: std.ArrayListUnmanaged(u8) = .empty,
    chunks_meta_buf: std.ArrayListUnmanaged(u8) = .empty,
    code_buf: std.ArrayListUnmanaged(u8) = .empty,
    caps_buf: std.ArrayListUnmanaged(u8) = .empty,
    attr_names_buf: std.ArrayListUnmanaged(u8) = .empty,
    attr_pos_buf: std.ArrayListUnmanaged(u8) = .empty,
    fargs_buf: std.ArrayListUnmanaged(u8) = .empty,
    farg_pos_buf: std.ArrayListUnmanaged(u8) = .empty,
    consts_buf: std.ArrayListUnmanaged(u8) = .empty,
    smap_buf: std.ArrayListUnmanaged(u8) = .empty,
    str_map: std.AutoHashMapUnmanaged(types.InternId, u32) = .empty,
    str_order: std.ArrayListUnmanaged(types.InternId) = .empty,
    name_map: std.AutoHashMapUnmanaged(NameId, u32) = .empty,
    name_nodes: std.ArrayListUnmanaged(NameNodeRec) = .empty,
    chunk_ordinal: std.AutoHashMapUnmanaged(types.ChunkId, u32) = .empty,
    chunk_order: std.ArrayListUnmanaged(types.ChunkId) = .empty,
    deferred_ordinal: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    scope_ordinal: std.AutoHashMapUnmanaged(ScopeKey, u32) = .empty,
    scopes: std.ArrayListUnmanaged([]const Capture) = .empty,

    fn deinit(self: *Writer) void {
        self.scopes_buf.deinit(self.allocator);
        self.deferred_buf.deinit(self.allocator);
        self.chunks_meta_buf.deinit(self.allocator);
        self.code_buf.deinit(self.allocator);
        self.caps_buf.deinit(self.allocator);
        self.attr_names_buf.deinit(self.allocator);
        self.attr_pos_buf.deinit(self.allocator);
        self.fargs_buf.deinit(self.allocator);
        self.farg_pos_buf.deinit(self.allocator);
        self.consts_buf.deinit(self.allocator);
        self.smap_buf.deinit(self.allocator);
        self.str_map.deinit(self.allocator);
        self.str_order.deinit(self.allocator);
        self.name_map.deinit(self.allocator);
        self.name_nodes.deinit(self.allocator);
        self.chunk_ordinal.deinit(self.allocator);
        self.chunk_order.deinit(self.allocator);
        self.deferred_ordinal.deinit(self.allocator);
        self.scope_ordinal.deinit(self.allocator);
        self.scopes.deinit(self.allocator);
    }

    /// Unit-local string index for `id`, interning it into the write-time
    /// string table on first use (dedup by InternId).
    fn internStr(self: *Writer, id: types.InternId) Error!u32 {
        const gop = try self.str_map.getOrPut(self.allocator, id);
        if (gop.found_existing) return gop.value_ptr.*;
        const idx: u32 = @intCast(self.str_order.items.len);
        try self.str_order.append(self.allocator, id);
        gop.value_ptr.* = idx;
        return idx;
    }

    /// Unit-local BIASED name-node id for the global `id` (0 = root, else
    /// 1+ordinal into the write-time node list), walking + interning the
    /// node's ancestor chain (parent-before-child) on first use.
    fn internName(self: *Writer, id: NameId) Error!u32 {
        if (id == root_name_id) return 0;
        if (self.name_map.get(id)) |idx| return idx + 1;
        const view = self.registry.nameNode(id) orelse return error.Uncacheable;
        const parent_biased = try self.internName(view.parent);
        const seg_idx = try self.internStr(view.segment);
        const idx: u32 = @intCast(self.name_nodes.items.len);
        try self.name_nodes.append(self.allocator, .{
            .parent = parent_biased,
            .segment = seg_idx,
            .synthetic = if (view.synthetic) 1 else 0,
        });
        try self.name_map.put(self.allocator, id, idx);
        return idx + 1;
    }

    fn writeFullSpan(self: *Writer, out: *std.ArrayListUnmanaged(u8), span: Chunk.SourceSpan) Error!void {
        if (span.file) |f| {
            try out.append(self.allocator, 1);
            try encoding.writeU32(out, self.allocator, try self.internStr(f));
        } else {
            try out.append(self.allocator, 0);
        }
        try encoding.writeU32(out, self.allocator, span.offset);
        try encoding.writeU32(out, self.allocator, span.len);
        try encoding.writeU32(out, self.allocator, span.line);
        try encoding.writeU32(out, self.allocator, span.column);
    }

    fn writeAttrPos(
        self: *Writer,
        out: *std.ArrayListUnmanaged(u8),
        e: AttrPosEntry,
        omit_file: bool,
    ) Error!void {
        try encoding.writeU32(out, self.allocator, try self.internStr(e.name));
        if (!omit_file) try encoding.writeU32(out, self.allocator, try self.internStr(e.pos.file));
        try encoding.writeU32(out, self.allocator, e.pos.line);
        try encoding.writeU32(out, self.allocator, e.pos.column);
    }

    fn writeConstant(self: *Writer, val: Value) Error!void {
        const out = &self.consts_buf;
        if (val.isNull()) return out.append(self.allocator, 0);
        if (val.isBool()) return out.append(self.allocator, if (val.asBool()) 2 else 1);
        if (rt_int.isAnyInt(val)) {
            try out.append(self.allocator, 3);
            return appendU64(out, self.allocator, @bitCast(rt_int.get(val, self.heap)));
        }
        if (val.isFloat()) {
            try out.append(self.allocator, 4);
            return appendU64(out, self.allocator, @bitCast(val.asFloat()));
        }
        if (val.isString()) {
            try out.append(self.allocator, 5);
            return encoding.writeU32(out, self.allocator, try self.internStr(val.asInternId()));
        }
        if (val.isPath()) {
            try out.append(self.allocator, 6);
            return encoding.writeU32(out, self.allocator, try self.internStr(val.asInternId()));
        }
        if (val.isAttrs()) {
            try out.append(self.allocator, 7);
            const object_id = val.asObjectId();
            const entries = self.heap.materializeAttrs(object_id) catch |e| return wrapErr(e);
            try encoding.writeU32(out, self.allocator, @intCast(entries.len()));
            for (entries.names, entries.values) |ent_name, ent_value| {
                try encoding.writeU32(out, self.allocator, try self.internStr(ent_name));
                try self.writeConstant(ent_value);
            }
            var position_count: u32 = 0;
            for (entries.names) |ent_name| if (self.heap.getAttrPos(object_id, ent_name) != null) {
                position_count += 1;
            };
            try encoding.writeU32(out, self.allocator, position_count);
            for (entries.names) |ent_name| if (self.heap.getAttrPos(object_id, ent_name)) |pos| {
                try encoding.writeU32(out, self.allocator, try self.internStr(ent_name));
                try encoding.writeU32(out, self.allocator, try self.internStr(pos.file));
                try encoding.writeU32(out, self.allocator, pos.line);
                try encoding.writeU32(out, self.allocator, pos.column);
            };
            return;
        }
        if (val.isList()) {
            try out.append(self.allocator, 8);
            const items = self.heap.getList(val.asObjectId()) catch |e| return wrapErr(e);
            try encoding.writeU32(out, self.allocator, @intCast(items.len));
            for (items) |item| try self.writeConstant(item);
            return;
        }
        if (val.isBuiltin()) {
            try out.append(self.allocator, 9);
            return encoding.writeU16(out, self.allocator, val.asBuiltinId());
        }
        return error.Uncacheable;
    }

    fn normalizeField(self: *Writer, code: []u8, op: OpCode, f: Operand, at: usize) Error!usize {
        const len = opcode_mod.fieldLen(f, code, at);
        switch (f) {
            .deferred_id => |w| {
                std.debug.assert(op == .thunk_defer);
                const old = readW(code, at, w);
                const ordinal = self.deferred_ordinal.get(old) orelse return error.Uncacheable;
                writeW(code, at, w, ordinal);
            },
            .chunk_id => |w| {
                const old: types.ChunkId = readW(code, at, w);
                const ordinal = self.chunk_ordinal.get(old) orelse return error.Uncacheable;
                if (w == .b2 and ordinal > 0xFFFF) return error.Uncacheable;
                writeW(code, at, w, ordinal);
            },
            .intern => |w| {
                const old: types.InternId = readW(code, at, w);
                const idx = try self.internStr(old);
                if (w == .b2 and idx > 0xFFFF) return error.Uncacheable;
                writeW(code, at, w, idx);
            },
            .attr_path => |w| {
                const count = code[at];
                var p = at + 1;
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    const old: types.InternId = readW(code, p, w);
                    const idx = try self.internStr(old);
                    if (w == .b2 and idx > 0xFFFF) return error.Uncacheable;
                    writeW(code, p, w, idx);
                    p += w.bytes();
                }
            },
            .bind => |w| {
                const count = encoding.readU16(code, at + 2);
                var p = at + 4;
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    const old: types.InternId = readW(code, p, w);
                    const idx = try self.internStr(old);
                    if (w == .b2 and idx > 0xFFFF) return error.Uncacheable;
                    writeW(code, p, w, idx);
                    p += w.bytes() + 2;
                }
            },
            .mix => {
                const seg_count = code[at];
                var p = at + 2;
                var i: usize = 0;
                while (i < seg_count) : (i += 1) {
                    const tag = code[p];
                    p += 1;
                    if (tag == 0) {
                        const old: types.InternId = encoding.readU32(code, p);
                        const idx = try self.internStr(old);
                        writeW(code, p, .b4, idx);
                        p += 4;
                    }
                }
            },
            .skip, .const_idx, .slot, .cap1, .count, .jump, .captures, .captures_slot => {},
        }
        return len;
    }

    fn normalizeCodeInto(self: *Writer, code: []const u8) Error!void {
        const start = self.code_buf.items.len;
        try self.code_buf.appendSlice(self.allocator, code);
        const copy = self.code_buf.items[start..];
        var ip: usize = 0;
        while (ip < copy.len) {
            const op: OpCode = @fromBackingInt(@intCast(copy[ip]));
            var off = ip + 1;
            for (opcode_mod.layout(op)) |f| off += try self.normalizeField(copy, op, f, off);
            ip = off;
        }
    }

    fn writeChunkSections(self: *Writer, ch: *const Chunk, name: NameId, totals: UnitTotals) Error!void {
        const meta = &self.chunks_meta_buf;
        const sched = ch.scheduling;
        var flags: u32 = 0;
        if (sched.body_is_substantial) flags |= common.chunk_flag_body_is_substantial;
        if (sched.spec_band_small) flags |= common.chunk_flag_spec_band_small;
        if (sched.strict_param) flags |= common.chunk_flag_strict_param;
        if (sched.strict_via_upvalue != null) flags |= common.chunk_flag_has_strict_via_upvalue;
        if (sched.strictness.forced_upvalues != 0) flags |= common.chunk_flag_has_forced_upvalues;
        if (sched.strictness.deep_upvalues != sched.strictness.forced_upvalues) flags |= common.chunk_flag_deep_differs;
        if (sched.pinned_thunk) flags |= common.chunk_flag_pinned_thunk;
        const lp_tag: u32 = switch (ch.lambda_pattern) {
            .none => 0,
            .var_pat => 1,
            .attrs_pat => 2,
        };
        flags |= lp_tag << common.chunk_flag_lp_shift;
        var body_span_compact = false;
        if (ch.body_span) |bs| {
            flags |= common.chunk_flag_has_body_span;
            if (bs.file == totals.default_file and bs.len <= 0xFFFF and bs.column <= 0xFFFF) {
                flags |= common.chunk_flag_body_span_compact;
                body_span_compact = true;
            }
        }
        const non_default_arity = ch.arity != 1 or ch.strict_params != 0;
        if (non_default_arity) flags |= common.chunk_flag_non_default_arity;
        if (ch.constants.len > 0) flags |= common.chunk_flag_has_consts;
        if (ch.attr_names.len > 0 or ch.attr_pos.len > 0) flags |= common.chunk_flag_has_attrs;
        if (ch.function_args.len > 0 or ch.function_arg_pos.len > 0) flags |= common.chunk_flag_has_fargs;
        if (ch.capture_bytes.len > 0) flags |= common.chunk_flag_has_caps;
        if (ch.source_map.len > 0) flags |= common.chunk_flag_has_smap;

        // Fixed 12-byte chunk prefix.
        try encoding.writeU32(meta, self.allocator, flags);
        try encoding.writeU32(meta, self.allocator, try self.internName(name));
        try encoding.writeU16(meta, self.allocator, ch.local_count);
        const code_len: u32 = @intCast(ch.code.len);
        if (code_len < 0xFFFF) {
            try encoding.writeU16(meta, self.allocator, @intCast(code_len));
        } else {
            try encoding.writeU16(meta, self.allocator, 0xFFFF);
            try encoding.writeU32(meta, self.allocator, code_len);
        }

        if (non_default_arity) {
            try encoding.writeU16(meta, self.allocator, ch.arity);
            try meta.append(self.allocator, ch.strict_params);
        }
        if (sched.strictness.forced_upvalues != 0) {
            try appendU64(meta, self.allocator, sched.strictness.forced_upvalues);
        }
        if (sched.strictness.deep_upvalues != sched.strictness.forced_upvalues) {
            try appendU64(meta, self.allocator, sched.strictness.deep_upvalues);
        }
        if (sched.strict_via_upvalue) |u| {
            try encoding.writeU16(meta, self.allocator, u);
        }
        switch (ch.lambda_pattern) {
            .none => {},
            .var_pat => |vid| try encoding.writeU32(meta, self.allocator, try self.internStr(vid)),
            .attrs_pat => |ap| {
                try encoding.writeU32(meta, self.allocator, try self.internStr(ap.bind_name));
                const packed_bits: u8 = @as(u8, @intFromBool(ap.has_bind)) | (@as(u8, @intFromBool(ap.ellipsis)) << 1);
                try meta.append(self.allocator, packed_bits);
            },
        }
        if (ch.body_span) |bs| {
            if (body_span_compact) {
                try encoding.writeU32(meta, self.allocator, bs.offset);
                try encoding.writeU16(meta, self.allocator, @intCast(bs.len));
                try encoding.writeU16(meta, self.allocator, @intCast(bs.column));
                try encoding.writeU32(meta, self.allocator, bs.line);
            } else {
                try self.writeFullSpan(meta, bs);
            }
        }
        if (ch.constants.len > 0) try appendCompactU32(meta, self.allocator, @intCast(ch.constants.len));
        if (ch.attr_names.len > 0 or ch.attr_pos.len > 0) {
            try appendCompactU32(meta, self.allocator, @intCast(ch.attr_names.len));
            try appendCompactU32(meta, self.allocator, @intCast(ch.attr_pos.len));
        }
        if (ch.function_args.len > 0 or ch.function_arg_pos.len > 0) {
            try appendCompactU32(meta, self.allocator, @intCast(ch.function_args.len));
            try appendCompactU32(meta, self.allocator, @intCast(ch.function_arg_pos.len));
        }
        if (ch.capture_bytes.len > 0) try appendCompactU32(meta, self.allocator, @intCast(ch.capture_bytes.len));
        if (ch.source_map.len > 0) try appendCompactU32(meta, self.allocator, @intCast(ch.source_map.len));

        // Append bulk section payloads in chunk order.
        try self.normalizeCodeInto(ch.code);
        if (ch.capture_bytes.len > 0) try self.caps_buf.appendSlice(self.allocator, ch.capture_bytes);
        for (ch.attr_names) |aid| try encoding.writeU32(&self.attr_names_buf, self.allocator, try self.internStr(aid));
        for (ch.attr_pos) |e| try self.writeAttrPos(&self.attr_pos_buf, e, totals.attr_pos_default_file);
        for (ch.function_args) |e| {
            if (!e.value.isBool()) return error.Uncacheable;
            try encoding.writeU32(&self.fargs_buf, self.allocator, try self.internStr(e.name));
            try self.fargs_buf.append(self.allocator, if (e.value.asBool()) 1 else 0);
        }
        for (ch.function_arg_pos) |e| try self.writeAttrPos(&self.farg_pos_buf, e, totals.attr_pos_default_file);
        for (ch.constants) |v| try self.writeConstant(v);
        if (totals.smap_compact) {
            for (ch.source_map) |sm| {
                try encoding.writeU16(&self.smap_buf, self.allocator, @intCast(sm.start));
                try encoding.writeU16(&self.smap_buf, self.allocator, @intCast(sm.end));
                try encoding.writeU32(&self.smap_buf, self.allocator, sm.span.offset);
                try encoding.writeU16(&self.smap_buf, self.allocator, @intCast(sm.span.len));
                try encoding.writeU16(&self.smap_buf, self.allocator, @intCast(sm.span.column));
                try encoding.writeU32(&self.smap_buf, self.allocator, sm.span.line);
            }
        } else {
            for (ch.source_map) |sm| {
                try encoding.writeU32(&self.smap_buf, self.allocator, sm.start);
                try encoding.writeU32(&self.smap_buf, self.allocator, sm.end);
                try self.writeFullSpan(&self.smap_buf, sm.span);
            }
        }
    }

    fn internScope(self: *Writer, scope: []const Capture) Error!u32 {
        const key: ScopeKey = .{ .ptr = @intFromPtr(scope.ptr), .len = scope.len };
        const gop = try self.scope_ordinal.getOrPut(self.allocator, key);
        if (gop.found_existing) return gop.value_ptr.*;
        const ordinal: u32 = @intCast(self.scopes.items.len);
        try self.scopes.append(self.allocator, scope);
        gop.value_ptr.* = ordinal;
        return ordinal;
    }

    fn writeScopeRecord(self: *Writer, scope: []const Capture) Error!void {
        try encoding.writeU16(&self.scopes_buf, self.allocator, @intCast(scope.len));
        for (scope) |cap| {
            try self.scopes_buf.append(self.allocator, if (cap.kind == .local) 0 else 1);
            try encoding.writeU16(&self.scopes_buf, self.allocator, cap.index);
            try encoding.writeU32(&self.scopes_buf, self.allocator, try self.internStr(cap.name_id));
        }
    }

    fn writeDeferredRecord(self: *Writer, entry: *const deferred_table.Entry) Error!void {
        const node = entry.node;
        // Only parser-elided bodies are cacheable: their atom is the span
        // `scanElidableBody` chose, guaranteed to re-parse standalone.
        const atom: ast.Node.Atom = if (node.tag == .elided) node.data.atom else return error.Uncacheable;
        try encoding.writeU32(&self.deferred_buf, self.allocator, atom.offset);
        try encoding.writeU32(&self.deferred_buf, self.allocator, atom.len);
        try encoding.writeU32(&self.deferred_buf, self.allocator, try self.internName(entry.name_id));
        try encoding.writeU16(&self.deferred_buf, self.allocator, entry.with_count);
        try encoding.writeU32(&self.deferred_buf, self.allocator, try self.internScope(entry.scope));
    }
};

fn scanUnitTotals(registry: *const registry_mod.ChunkRegistry, chunk_order: []const types.ChunkId) Error!UnitTotals {
    var totals: UnitTotals = .{};
    for (chunk_order) |cid| {
        const ch = registry.get(cid) orelse return error.Uncacheable;
        if (totals.default_file == null) {
            if (ch.body_span) |bs| {
                if (bs.file) |f| totals.default_file = f;
            }
            if (totals.default_file == null and ch.source_map.len > 0) {
                for (ch.source_map) |sm| {
                    if (sm.span.file) |f| {
                        totals.default_file = f;
                        break;
                    }
                }
            }
            if (totals.default_file == null and ch.attr_pos.len > 0) {
                totals.default_file = ch.attr_pos[0].pos.file;
            }
            if (totals.default_file == null and ch.function_arg_pos.len > 0) {
                totals.default_file = ch.function_arg_pos[0].pos.file;
            }
        }
        totals.code_bytes = std.math.add(u32, totals.code_bytes, std.math.cast(u32, ch.code.len) orelse return error.Uncacheable) catch return error.Uncacheable;
        totals.const_count = std.math.add(u32, totals.const_count, std.math.cast(u32, ch.constants.len) orelse return error.Uncacheable) catch return error.Uncacheable;
        totals.attr_names = std.math.add(u32, totals.attr_names, std.math.cast(u32, ch.attr_names.len) orelse return error.Uncacheable) catch return error.Uncacheable;
        totals.attr_pos = std.math.add(u32, totals.attr_pos, std.math.cast(u32, ch.attr_pos.len) orelse return error.Uncacheable) catch return error.Uncacheable;
        totals.fargs = std.math.add(u32, totals.fargs, std.math.cast(u32, ch.function_args.len) orelse return error.Uncacheable) catch return error.Uncacheable;
        totals.farg_pos = std.math.add(u32, totals.farg_pos, std.math.cast(u32, ch.function_arg_pos.len) orelse return error.Uncacheable) catch return error.Uncacheable;
        totals.capture_bytes = std.math.add(u32, totals.capture_bytes, std.math.cast(u32, ch.capture_bytes.len) orelse return error.Uncacheable) catch return error.Uncacheable;
        totals.source_map = std.math.add(u32, totals.source_map, std.math.cast(u32, ch.source_map.len) orelse return error.Uncacheable) catch return error.Uncacheable;
    }

    if (totals.default_file == null) totals.attr_pos_default_file = false;

    for (chunk_order) |cid| {
        const ch = registry.get(cid) orelse return error.Uncacheable;
        if (totals.smap_compact) {
            for (ch.source_map) |sm| {
                if (sm.span.file != totals.default_file or
                    sm.start > 0xFFFF or sm.end > 0xFFFF or
                    sm.span.len > 0xFFFF or sm.span.column > 0xFFFF)
                {
                    totals.smap_compact = false;
                    break;
                }
            }
        }
        if (totals.attr_pos_default_file) {
            const df = totals.default_file.?;
            for (ch.attr_pos) |e| {
                if (e.pos.file != df) {
                    totals.attr_pos_default_file = false;
                    break;
                }
            }
            if (totals.attr_pos_default_file) {
                for (ch.function_arg_pos) |e| {
                    if (e.pos.file != df) {
                        totals.attr_pos_default_file = false;
                        break;
                    }
                }
            }
        }
    }
    return totals;
}

pub fn serialize(
    allocator: std.mem.Allocator,
    registry: *const registry_mod.ChunkRegistry,
    intern: *InternTable,
    heap: *ObjectHeap,
    deferred: *const deferred_table.Table,
    unit: UnitRecord,
) Error![]u8 {
    if (unit.chunk_ids.len == 0) return error.Uncacheable;

    var base_arena = arena_mod.ArenaAllocator.init(allocator);
    defer base_arena.deinit();
    const scratch = base_arena.allocator();

    var w: Writer = .{ .allocator = scratch, .intern = intern, .heap = heap, .registry = registry };
    defer w.deinit();

    // Persistent/debug compilers can reuse a deduplicated chunk more than
    // once in one unit. Keep the first topological occurrence: references
    // remain backward and the header can point at an earlier top record.
    for (unit.chunk_ids) |cid| {
        if (w.chunk_ordinal.contains(cid)) continue;
        const ordinal: u32 = @intCast(w.chunk_order.items.len);
        try w.chunk_ordinal.put(scratch, cid, ordinal);
        try w.chunk_order.append(scratch, cid);
    }
    const top_ordinal = w.chunk_ordinal.get(unit.chunk_ids[unit.chunk_ids.len - 1]) orelse unreachable;
    for (unit.deferred_ids, 0..) |did, i| try w.deferred_ordinal.put(scratch, did, @intCast(i));

    const totals = try scanUnitTotals(registry, w.chunk_order.items);
    const default_file_stridx: u32 = if (totals.default_file) |df|
        try w.internStr(df)
    else
        std.math.maxInt(u32);

    try w.code_buf.ensureTotalCapacity(scratch, totals.code_bytes);
    try w.caps_buf.ensureTotalCapacity(scratch, totals.capture_bytes);
    try w.attr_names_buf.ensureTotalCapacity(scratch, @as(usize, totals.attr_names) * 4);
    try w.attr_pos_buf.ensureTotalCapacity(scratch, @as(usize, totals.attr_pos) * (if (totals.attr_pos_default_file) @as(usize, 12) else 16));
    try w.fargs_buf.ensureTotalCapacity(scratch, @as(usize, totals.fargs) * 5);
    try w.farg_pos_buf.ensureTotalCapacity(scratch, @as(usize, totals.farg_pos) * (if (totals.attr_pos_default_file) @as(usize, 12) else 16));
    if (totals.smap_compact) try w.smap_buf.ensureTotalCapacity(scratch, @as(usize, totals.source_map) * 16);

    for (unit.deferred_ids) |did| _ = try w.internScope(deferred.get(did).scope);
    for (w.scopes.items) |scope| try w.writeScopeRecord(scope);
    for (unit.deferred_ids) |did| {
        const entry = deferred.get(did);
        try w.writeDeferredRecord(entry);
    }
    for (w.chunk_order.items) |cid| {
        const ch = registry.get(cid) orelse return error.Uncacheable;
        const name = registry.nameOf(cid) orelse root_name_id;
        try w.writeChunkSections(ch, name, totals);
    }

    var unit_flags: u32 = 0;
    if (totals.smap_compact) unit_flags |= common.unit_flag_smap_compact;
    if (totals.attr_pos_default_file) unit_flags |= common.unit_flag_attr_pos_default_file;
    if (totals.default_file != null) unit_flags |= common.unit_flag_has_default_file;

    // Pre-size final output buffer exactly to avoid geometric reallocs.
    var strtab_wire_bytes: usize = 0;
    for (w.str_order.items) |sid| {
        const len = intern.get(sid).len;
        strtab_wire_bytes += (if (len < 0xFF) @as(usize, 1) else 5) + len;
    }
    const final_len = common.header_size +
        strtab_wire_bytes +
        w.name_nodes.items.len * 9 +
        w.scopes_buf.items.len +
        w.deferred_buf.items.len +
        w.chunks_meta_buf.items.len +
        w.code_buf.items.len +
        w.caps_buf.items.len +
        w.attr_names_buf.items.len +
        w.attr_pos_buf.items.len +
        w.fargs_buf.items.len +
        w.farg_pos_buf.items.len +
        w.consts_buf.items.len +
        w.smap_buf.items.len;

    var out = try std.ArrayListUnmanaged(u8).initCapacity(allocator, final_len);
    errdefer out.deinit(allocator);

    out.appendSliceAssumeCapacity("FIXC");
    try encoding.writeU32(&out, allocator, format_version);
    // Payload checksum placeholder, patched below.
    try encoding.writeU32(&out, allocator, 0);
    try encoding.writeU32(&out, allocator, 0);
    try encoding.writeU32(&out, allocator, @intCast(w.chunk_order.items.len));
    try encoding.writeU32(&out, allocator, @intCast(unit.deferred_ids.len));
    try encoding.writeU32(&out, allocator, @intCast(w.scopes.items.len));
    try encoding.writeU32(&out, allocator, @intCast(w.str_order.items.len));
    try encoding.writeU32(&out, allocator, @intCast(w.name_nodes.items.len));
    try encoding.writeU32(&out, allocator, top_ordinal);
    try encoding.writeU32(&out, allocator, unit_flags);
    try encoding.writeU32(&out, allocator, default_file_stridx);
    try encoding.writeU32(&out, allocator, totals.code_bytes);
    try encoding.writeU32(&out, allocator, totals.const_count);
    try encoding.writeU32(&out, allocator, totals.attr_names);
    try encoding.writeU32(&out, allocator, totals.attr_pos);
    try encoding.writeU32(&out, allocator, totals.fargs);
    try encoding.writeU32(&out, allocator, totals.farg_pos);
    try encoding.writeU32(&out, allocator, totals.capture_bytes);
    try encoding.writeU32(&out, allocator, totals.source_map);
    std.debug.assert(out.items.len == common.header_size);

    for (w.str_order.items) |sid| {
        const s = intern.get(sid);
        try appendCompactU32(&out, allocator, @intCast(s.len));
        try out.appendSlice(allocator, s);
    }
    for (w.name_nodes.items) |n| {
        try encoding.writeU32(&out, allocator, n.parent);
        try encoding.writeU32(&out, allocator, n.segment);
        try out.append(allocator, n.synthetic);
    }
    try out.appendSlice(allocator, w.scopes_buf.items);
    try out.appendSlice(allocator, w.deferred_buf.items);
    try out.appendSlice(allocator, w.chunks_meta_buf.items);
    try out.appendSlice(allocator, w.code_buf.items);
    try out.appendSlice(allocator, w.caps_buf.items);
    try out.appendSlice(allocator, w.attr_names_buf.items);
    try out.appendSlice(allocator, w.attr_pos_buf.items);
    try out.appendSlice(allocator, w.fargs_buf.items);
    try out.appendSlice(allocator, w.farg_pos_buf.items);
    try out.appendSlice(allocator, w.consts_buf.items);
    try out.appendSlice(allocator, w.smap_buf.items);
    std.debug.assert(out.items.len == final_len);

    const sum = std.hash.Wyhash.hash(checksum_seed, out.items[checksum_end..]);
    std.mem.writeInt(u64, out.items[checksum_start..][0..8], sum, .little);

    return out.toOwnedSlice(allocator);
}
