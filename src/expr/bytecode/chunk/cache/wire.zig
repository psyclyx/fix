//! Shared wire types and byte-level primitives for the chunk-cache codec.

const std = @import("std");
const runtime = @import("runtime");
const ast = @import("syntax").ast;
const opcode = @import("../../opcode.zig");
const encoding = @import("../../encoding.zig");
const model = @import("../model.zig");
const registry = @import("../registry.zig");
const deferred_table = @import("../../../compiler/deferred_table.zig");
const LanguagePolicy = @import("../../../policy.zig").LanguagePolicy;

pub const format_version: u32 = 14;
pub const checksum_start = 8;
pub const checksum_end = 16;
pub const header_size = 80;
pub const checksum_seed: u64 = 0xF17C_CACE_B10B;

pub const unit_flag_smap_compact: u32 = 1 << 0;
pub const unit_flag_attr_pos_default_file: u32 = 1 << 1;
pub const unit_flag_has_default_file: u32 = 1 << 2;
pub const unit_flags_valid_mask: u32 =
    unit_flag_smap_compact | unit_flag_attr_pos_default_file | unit_flag_has_default_file;

pub const chunk_flag_body_is_substantial: u32 = 1 << 0;
pub const chunk_flag_spec_band_small: u32 = 1 << 1;
pub const chunk_flag_strict_param: u32 = 1 << 2;
pub const chunk_flag_has_strict_via_upvalue: u32 = 1 << 3;
pub const chunk_flag_has_forced_upvalues: u32 = 1 << 4;
pub const chunk_flag_deep_differs: u32 = 1 << 5;
pub const chunk_flag_lp_shift: u4 = 6;
pub const chunk_flag_lp_mask: u32 = 0b11 << 6;
pub const chunk_flag_has_body_span: u32 = 1 << 8;
pub const chunk_flag_body_span_compact: u32 = 1 << 9;
pub const chunk_flag_non_default_arity: u32 = 1 << 10;
pub const chunk_flag_has_consts: u32 = 1 << 11;
pub const chunk_flag_has_attrs: u32 = 1 << 12;
pub const chunk_flag_has_fargs: u32 = 1 << 13;
pub const chunk_flag_has_caps: u32 = 1 << 14;
pub const chunk_flag_has_smap: u32 = 1 << 15;
/// The compiler pinned this chunk as a genuine thunk (`SchedulingHints.pinned_thunk`):
/// the decoder must not reclassify its body as trivial.
pub const chunk_flag_pinned_thunk: u32 = 1 << 16;
pub const chunk_flags_valid_mask: u32 = (1 << 17) - 1;

pub const Error = error{ Uncacheable, Corrupt, Stale, Unfit, OutOfMemory };

/// Reject a blob as corrupt. `debug` comes from `FIX_CC_DEBUG` and prints the
/// rejection site, which names the check that failed. Decode paths that hold a
/// `Reader` call `Reader.corrupt` instead of passing the flag by hand.
pub fn corruptAt(src: std.builtin.SourceLocation, debug: bool) Error {
    if (debug)
        std.debug.print("cache corrupt at {s}:{d}\n", .{ src.fn_name, src.line });
    return error.Corrupt;
}

pub fn wrapErr(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Uncacheable,
    };
}

pub fn readWidth(code: []const u8, at: usize, width: opcode.Width) u32 {
    return switch (width) {
        .b1 => code[at],
        .b2 => encoding.readU16(code, at),
        .b4 => encoding.readU32(code, at),
    };
}

pub fn writeWidth(code: []u8, at: usize, width: opcode.Width, value: u32) void {
    switch (width) {
        .b1 => code[at] = @intCast(value),
        .b2 => {
            code[at] = @truncate(value);
            code[at + 1] = @truncate(value >> 8);
        },
        .b4 => {
            code[at] = @truncate(value);
            code[at + 1] = @truncate(value >> 8);
            code[at + 2] = @truncate(value >> 16);
            code[at + 3] = @truncate(value >> 24);
        },
    }
}

pub const UnitRecord = struct {
    source_path: []const u8,
    chunk_ids: []const runtime.types.ChunkId,
    deferred_ids: []const u32,
};

pub const LoadDeps = struct {
    allocator: std.mem.Allocator,
    registry: *registry.ChunkRegistry,
    intern: *runtime.intern.InternTable,
    heap: *runtime.heap.ObjectHeap,
    deferred: *deferred_table.Table,
    ast_arena: *ast.AstArena,
    source: []const u8,
    base_path: ?[]const u8,
    source_path: ?[]const u8,
    policy: LanguagePolicy,
    /// `FIX_CC_DEBUG`: print the site of every corrupt-blob rejection.
    debug: bool = false,
};

pub const LoadResult = struct {
    top: runtime.types.ChunkId,
    chunk_count: u32,
    deferred_count: u32,
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,
    /// `FIX_CC_DEBUG`: print the site of every corrupt-blob rejection.
    debug: bool = false,

    /// Reject the blob and report this site. See `corruptAt`.
    pub fn corrupt(self: *const Reader, src: std.builtin.SourceLocation) Error {
        return corruptAt(src, self.debug);
    }

    pub fn need(self: *const Reader, n: usize) Error!void {
        if (self.pos > self.bytes.len or n > self.bytes.len - self.pos) return self.corrupt(@src());
    }

    pub fn u8_(self: *Reader) Error!u8 {
        try self.need(1);
        const value = self.bytes[self.pos];
        self.pos += 1;
        return value;
    }

    pub fn u16_(self: *Reader) Error!u16 {
        try self.need(2);
        const value = encoding.readU16(self.bytes, self.pos);
        self.pos += 2;
        return value;
    }

    pub fn u32_(self: *Reader) Error!u32 {
        try self.need(4);
        const value = encoding.readU32(self.bytes, self.pos);
        self.pos += 4;
        return value;
    }

    pub fn u64_(self: *Reader) Error!u64 {
        try self.need(8);
        const lo = encoding.readU32(self.bytes, self.pos);
        const hi = encoding.readU32(self.bytes, self.pos + 4);
        self.pos += 8;
        return @as(u64, lo) | (@as(u64, hi) << 32);
    }

    pub fn i64_(self: *Reader) Error!i64 {
        return @bitCast(try self.u64_());
    }

    pub fn bytesN(self: *Reader, n: usize) Error![]const u8 {
        try self.need(n);
        const slice = self.bytes[self.pos .. self.pos + n];
        self.pos += n;
        return slice;
    }

    pub fn compactU32(self: *Reader) Error!u32 {
        const b = try self.u8_();
        if (b < 0xFF) return b;
        return self.u32_();
    }
};

comptime {
    if (@typeInfo(model.Chunk).@"struct".field_names.len != 14)
        @compileError("Chunk changed shape: update the cache codec and its field guard.");
    if (@typeInfo(model.SchedulingHints).@"struct".field_names.len != 7)
        @compileError("SchedulingHints changed shape: update the cache codec and its field guard.");
    if (@typeInfo(model.ChunkStrictness).@"struct".field_names.len != 2)
        @compileError("ChunkStrictness changed shape: update the cache codec and its field guard.");
    if (@typeInfo(deferred_table.Entry).@"struct".field_names.len != 10)
        @compileError("deferred_table.Entry changed shape: update the cache codec and its field guard.");
}
