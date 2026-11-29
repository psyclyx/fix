//! Serializes a Drv to Nix's ATerm text form (the `Derive(...)` string) that
//! is SHA-256'd to produce store paths and hash-modulo digests. Emits fields
//! in canonical sorted order, escapes strings, and can mask output paths.

const std = @import("std");
const Sha256 = @import("base").sha256.Sha256;
const sort = @import("sort.zig");
const types = @import("types.zig");

const DrvInput = types.DrvInput;
const DrvOutput = types.DrvOutput;
const EnvVar = types.EnvVar;

pub const DrvView = struct {
    outputs: []const DrvOutput,
    input_drvs: []const DrvInput,
    input_srcs: []const []const u8,
    system: []const u8,
    builder: []const u8,
    args: []const []const u8,
    env: []const EnvVar,
};

/// Single-escape prepared ATerm representation for input-addressed derivation
/// finalization (`Drv.computePathsWithPayloadAllocator`). Escapes `builder`,
/// `args`, and every non-output `env` entry ONCE and reuses the resulting
/// bytes across all three ATerm passes (masked hash-modulo, final `.drv`, and
/// unmasked dependency hash-modulo), streaming both hash-modulo digests
/// directly into `Sha256` without allocating temporary multi-MB buffers.
pub const Prepared = struct {
    allocator: std.mem.Allocator,
    sorted_output_indices: []usize,
    inputs_bytes: []u8,
    actual_inputs_bytes: []u8,
    /// `],[<srcs>],"<system>","<builder>",[<args>],[<env>])` with output-
    /// matching env value quotes omitted at `output_env_slots` offsets.
    body: []u8,
    output_env_slots: []OutputEnvSlot,

    pub const OutputEnvSlot = struct {
        offset: usize,
        output_index: usize,
    };

    pub const FinalATerm = struct {
        text: []u8,
        /// Byte offset in `text` of `],[<srcs>...` (everything after the
        /// `outputs` and `inputs` lists — byte-identical in the unmasked
        /// dependency hash-modulo pass).
        tail_offset: usize,
    };

    pub fn init(drv: DrvView, actual_inputs: []const DrvInput, allocator: std.mem.Allocator) !Prepared {
        const sorted_output_indices = try allocator.alloc(usize, drv.outputs.len);
        errdefer allocator.free(sorted_output_indices);
        for (sorted_output_indices, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, sorted_output_indices, drv.outputs, struct {
            fn lessThan(outputs: []const DrvOutput, a: usize, b: usize) bool {
                return std.mem.lessThan(u8, outputs[a].name, outputs[b].name);
            }
        }.lessThan);

        const inputs_bytes = try encodeInputs(allocator, drv.input_drvs);
        errdefer allocator.free(inputs_bytes);
        const actual_inputs_bytes = try encodeInputs(allocator, actual_inputs);
        errdefer allocator.free(actual_inputs_bytes);

        var body_buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer body_buf.deinit(allocator);
        var estimate: usize = 256;
        for (drv.env) |e| estimate += e.name.len + e.value.len + 16;
        try body_buf.ensureTotalCapacity(allocator, estimate);

        try body_buf.appendSlice(allocator, "],");
        if (drv.input_srcs.len <= 1) {
            try appendUnquotedStringList(allocator, &body_buf, drv.input_srcs);
        } else {
            const sorted_srcs = try sort.sortedStrings(allocator, drv.input_srcs);
            defer allocator.free(sorted_srcs);
            try appendUnquotedStringList(allocator, &body_buf, sorted_srcs);
        }
        try body_buf.append(allocator, ',');
        try appendUnquotedString(allocator, &body_buf, drv.system);
        try body_buf.append(allocator, ',');
        try appendString(allocator, &body_buf, drv.builder);
        try body_buf.append(allocator, ',');
        try appendStringList(allocator, &body_buf, drv.args);
        try body_buf.appendSlice(allocator, ",[");

        const sorted_env = try sort.sortedEnv(allocator, drv.env);
        defer allocator.free(sorted_env);
        var slots: std.ArrayListUnmanaged(OutputEnvSlot) = .empty;
        errdefer slots.deinit(allocator);
        for (sorted_env, 0..) |env, index| {
            if (index != 0) try body_buf.append(allocator, ',');
            try body_buf.append(allocator, '(');
            try appendString(allocator, &body_buf, env.name);
            try body_buf.append(allocator, ',');
            if (findOutputIndex(drv.outputs, env.name)) |out_idx| {
                try slots.append(allocator, .{ .offset = body_buf.items.len, .output_index = out_idx });
            } else {
                try appendString(allocator, &body_buf, env.value);
            }
            try body_buf.append(allocator, ')');
        }
        try body_buf.appendSlice(allocator, "])");

        const body = try body_buf.toOwnedSlice(allocator);
        errdefer allocator.free(body);
        const output_env_slots = try slots.toOwnedSlice(allocator);
        return .{
            .allocator = allocator,
            .sorted_output_indices = sorted_output_indices,
            .inputs_bytes = inputs_bytes,
            .actual_inputs_bytes = actual_inputs_bytes,
            .body = body,
            .output_env_slots = output_env_slots,
        };
    }

    pub fn deinit(self: *const Prepared) void {
        self.allocator.free(self.sorted_output_indices);
        self.allocator.free(self.inputs_bytes);
        self.allocator.free(self.actual_inputs_bytes);
        self.allocator.free(self.body);
        self.allocator.free(self.output_env_slots);
    }

    /// Pass 1: SHA-256 hex of the masked hash-modulo ATerm, streamed straight
    /// into `Sha256` with zero multi-MB temporary allocation.
    pub fn hashMaskedHex(self: *const Prepared, allocator: std.mem.Allocator, outputs: []const DrvOutput) ![]u8 {
        var prefix: std.ArrayListUnmanaged(u8) = .empty;
        defer prefix.deinit(allocator);
        try appendPrefix(allocator, &prefix, outputs, self.sorted_output_indices, true, self.actual_inputs_bytes);

        var hasher = Sha256.init(.{});
        hasher.update(prefix.items);
        var cursor: usize = 0;
        for (self.output_env_slots) |slot| {
            if (slot.offset > cursor) hasher.update(self.body[cursor..slot.offset]);
            hasher.update("\"\"");
            cursor = slot.offset;
        }
        if (cursor < self.body.len) hasher.update(self.body[cursor..]);
        var digest: [Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        const encoded = std.fmt.bytesToHex(digest, .lower);
        return allocator.dupe(u8, &encoded);
    }

    /// Pass 2: assemble the final `.drv` ATerm directly in `payload_allocator`
    /// with one exact-sized allocation (zero slack, zero re-escaping).
    pub fn buildFinal(
        self: *const Prepared,
        scratch_allocator: std.mem.Allocator,
        payload_allocator: std.mem.Allocator,
        outputs: []const DrvOutput,
    ) !FinalATerm {
        var prefix: std.ArrayListUnmanaged(u8) = .empty;
        defer prefix.deinit(scratch_allocator);
        try appendPrefix(scratch_allocator, &prefix, outputs, self.sorted_output_indices, false, self.inputs_bytes);

        // Pre-escape the 1..N output path values (usually 1 store path) so we
        // know the exact final length and allocate `payload_allocator` once.
        const escaped_paths = try scratch_allocator.alloc([]u8, self.output_env_slots.len);
        var escaped_count: usize = 0;
        defer {
            for (escaped_paths[0..escaped_count]) |p| scratch_allocator.free(p);
            scratch_allocator.free(escaped_paths);
        }
        var extra_len: usize = 0;
        for (self.output_env_slots, 0..) |slot, i| {
            var tmp: std.ArrayListUnmanaged(u8) = .empty;
            errdefer tmp.deinit(scratch_allocator);
            try appendString(scratch_allocator, &tmp, outputs[slot.output_index].path);
            escaped_paths[i] = try tmp.toOwnedSlice(scratch_allocator);
            escaped_count += 1;
            extra_len += escaped_paths[i].len;
        }

        const total_len = prefix.items.len + self.body.len + extra_len;
        const text = try payload_allocator.alloc(u8, total_len);
        var pos: usize = 0;
        @memcpy(text[pos .. pos + prefix.items.len], prefix.items);
        pos += prefix.items.len;
        const tail_offset = pos;
        var cursor: usize = 0;
        for (self.output_env_slots, escaped_paths) |slot, esc_path| {
            const chunk_len = slot.offset - cursor;
            if (chunk_len > 0) {
                @memcpy(text[pos .. pos + chunk_len], self.body[cursor..slot.offset]);
                pos += chunk_len;
            }
            @memcpy(text[pos .. pos + esc_path.len], esc_path);
            pos += esc_path.len;
            cursor = slot.offset;
        }
        const rem = self.body.len - cursor;
        if (rem > 0) {
            @memcpy(text[pos .. pos + rem], self.body[cursor..]);
            pos += rem;
        }
        std.debug.assert(pos == total_len);
        return .{ .text = text, .tail_offset = tail_offset };
    }

    /// Pass 3: SHA-256 hex of the unmasked dependency hash-modulo ATerm,
    /// streaming the already-assembled `final_tail` (`text[tail_offset..]`)
    /// directly into `Sha256` with zero re-escaping or extra copies.
    pub fn hashUnmaskedHex(
        self: *const Prepared,
        allocator: std.mem.Allocator,
        outputs: []const DrvOutput,
        final_tail: []const u8,
    ) ![]u8 {
        var prefix: std.ArrayListUnmanaged(u8) = .empty;
        defer prefix.deinit(allocator);
        try appendPrefix(allocator, &prefix, outputs, self.sorted_output_indices, false, self.actual_inputs_bytes);

        var hasher = Sha256.init(.{});
        hasher.update(prefix.items);
        hasher.update(final_tail);
        var digest: [Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        const encoded = std.fmt.bytesToHex(digest, .lower);
        return allocator.dupe(u8, &encoded);
    }
};

fn appendPrefix(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    outputs: []const DrvOutput,
    sorted_output_indices: []const usize,
    mask_outputs: bool,
    inputs_bytes: []const u8,
) !void {
    try out.ensureTotalCapacity(allocator, 32 + inputs_bytes.len + sorted_output_indices.len * 96);
    try out.appendSlice(allocator, "Derive([");
    for (sorted_output_indices, 0..) |out_idx, index| {
        const output = outputs[out_idx];
        if (index != 0) try out.append(allocator, ',');
        try out.append(allocator, '(');
        try appendUnquotedString(allocator, out, output.name);
        try out.append(allocator, ',');
        try appendUnquotedString(allocator, out, if (mask_outputs) "" else output.path);
        try out.append(allocator, ',');
        try appendUnquotedString(allocator, out, output.hash_algo);
        try out.append(allocator, ',');
        try appendUnquotedString(allocator, out, output.hash);
        try out.append(allocator, ')');
    }
    try out.appendSlice(allocator, "],[");
    try out.appendSlice(allocator, inputs_bytes);
}

fn encodeInputs(allocator: std.mem.Allocator, inputs: []const DrvInput) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var est: usize = 0;
    for (inputs) |i| est += i.path.len + 16;
    try out.ensureTotalCapacity(allocator, est);

    const sorted_inputs = if (inputs.len <= 1) inputs else try sort.sortedInputs(allocator, inputs);
    defer if (inputs.len > 1) allocator.free(sorted_inputs);
    for (sorted_inputs, 0..) |input, index| {
        if (index != 0) try out.append(allocator, ',');
        try out.append(allocator, '(');
        try appendUnquotedString(allocator, &out, input.path);
        try out.append(allocator, ',');
        if (input.outputs.len <= 1) {
            try appendUnquotedStringList(allocator, &out, input.outputs);
        } else {
            const sorted_names = try sort.sortedStrings(allocator, input.outputs);
            defer allocator.free(sorted_names);
            try appendUnquotedStringList(allocator, &out, sorted_names);
        }
        try out.append(allocator, ')');
    }
    return out.toOwnedSlice(allocator);
}

fn findOutputIndex(outputs: []const DrvOutput, name: []const u8) ?usize {
    for (outputs, 0..) |output, idx| {
        if (std.mem.eql(u8, output.name, name)) return idx;
    }
    return null;
}

// SIMD find-first escape byte: derivation env values (build scripts, PATH
// lists, dependency closures) are long runs of escape-free bytes, so jump
// straight to the next char that needs escaping instead of testing every
// byte with a switch. Same shape as the string-literal scanner's skipToAnyOf.
const vec_len: comptime_int = std.simd.suggestVectorLength(u8) orelse 0;
const EscVec = @Vector(vec_len, u8);
const EscMask = std.meta.Int(.unsigned, if (vec_len == 0) 1 else vec_len);

inline fn escMaskEq(v: EscVec, comptime c: u8) EscMask {
    return @bitCast(v == @as(EscVec, @splat(c)));
}

/// Index of the first escape-needing byte (`"`, `\`, `\n`, `\r`, `\t`) at or
/// after `start`, or `string.len` if the SIMD-reachable prefix has none (the
/// scalar tail loop finishes the rest).
inline fn nextEscape(string: []const u8, start: usize) usize {
    var i = start;
    if (comptime vec_len > 0) {
        while (i + vec_len <= string.len) {
            const v: EscVec = string[i..][0..vec_len].*;
            var m: EscMask = 0;
            m |= escMaskEq(v, '"');
            m |= escMaskEq(v, '\\');
            m |= escMaskEq(v, '\n');
            m |= escMaskEq(v, '\r');
            m |= escMaskEq(v, '\t');
            if (m != 0) return i + @ctz(m);
            i += vec_len;
        }
    }
    return i;
}

pub fn toATerm(drv: DrvView, allocator: std.mem.Allocator, mask_outputs: bool, actual_inputs: ?[]const DrvInput) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    // Pre-size from the dominant content (env values + input paths) so the
    // build doesn't repeatedly realloc-and-copy a growing buffer.
    var estimate: usize = 256;
    for (drv.env) |e| estimate += e.name.len + e.value.len + 8;
    const est_inputs = actual_inputs orelse drv.input_drvs;
    for (est_inputs) |i| estimate += i.path.len + 16;
    try out.ensureTotalCapacity(allocator, estimate);

    try out.appendSlice(allocator, "Derive([");
    const sorted_outputs = try sort.sortedOutputs(allocator, drv.outputs);
    defer allocator.free(sorted_outputs);
    for (sorted_outputs, 0..) |output, index| {
        if (index != 0) try out.append(allocator, ',');
        try out.append(allocator, '(');
        try appendUnquotedString(allocator, &out, output.name);
        try out.append(allocator, ',');
        try appendUnquotedString(allocator, &out, if (mask_outputs) "" else output.path);
        try out.append(allocator, ',');
        try appendUnquotedString(allocator, &out, output.hash_algo);
        try out.append(allocator, ',');
        try appendUnquotedString(allocator, &out, output.hash);
        try out.append(allocator, ')');
    }
    try out.appendSlice(allocator, "],[");
    const inputs = actual_inputs orelse drv.input_drvs;
    const sorted_inputs = try sort.sortedInputs(allocator, inputs);
    defer allocator.free(sorted_inputs);
    for (sorted_inputs, 0..) |input, index| {
        if (index != 0) try out.append(allocator, ',');
        try out.append(allocator, '(');
        try appendUnquotedString(allocator, &out, input.path);
        try out.append(allocator, ',');
        const sorted_names = try sort.sortedStrings(allocator, input.outputs);
        defer allocator.free(sorted_names);
        try appendUnquotedStringList(allocator, &out, sorted_names);
        try out.append(allocator, ')');
    }
    try out.appendSlice(allocator, "],");
    const sorted_srcs = try sort.sortedStrings(allocator, drv.input_srcs);
    defer allocator.free(sorted_srcs);
    try appendUnquotedStringList(allocator, &out, sorted_srcs);
    try out.append(allocator, ',');
    try appendUnquotedString(allocator, &out, drv.system);
    try out.append(allocator, ',');
    try appendString(allocator, &out, drv.builder);
    try out.append(allocator, ',');
    try appendStringList(allocator, &out, drv.args);
    try out.appendSlice(allocator, ",[");
    const sorted_env = try sort.sortedEnv(allocator, drv.env);
    defer allocator.free(sorted_env);
    for (sorted_env, 0..) |env, index| {
        if (index != 0) try out.append(allocator, ',');
        try out.append(allocator, '(');
        try appendString(allocator, &out, env.name);
        try out.append(allocator, ',');
        const value = if (mask_outputs and hasOutput(drv.outputs, env.name)) "" else env.value;
        try appendString(allocator, &out, value);
        try out.append(allocator, ')');
    }
    try out.appendSlice(allocator, "])");
    return out.toOwnedSlice(allocator);
}

fn hasOutput(outputs: []const DrvOutput, name: []const u8) bool {
    for (outputs) |output| {
        if (std.mem.eql(u8, output.name, name)) return true;
    }
    return false;
}

fn appendStringList(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), strings: []const []const u8) !void {
    try out.append(allocator, '[');
    for (strings, 0..) |string, index| {
        if (index != 0) try out.append(allocator, ',');
        try appendString(allocator, out, string);
    }
    try out.append(allocator, ']');
}

fn appendUnquotedStringList(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), strings: []const []const u8) !void {
    try out.append(allocator, '[');
    for (strings, 0..) |string, index| {
        if (index != 0) try out.append(allocator, ',');
        try appendUnquotedString(allocator, out, string);
    }
    try out.append(allocator, ']');
}

fn appendString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), string: []const u8) !void {
    // Worst-case escaped size is `2 * string.len + 2` (opening/closing quotes
    // plus every byte escaped). Pre-reserve once so the hot loop performs zero
    // capacity checks or reallocations even on multi-MB JSON env values.
    try out.ensureUnusedCapacity(allocator, string.len * 2 + 2);
    var dst = out.items.ptr + out.items.len;
    dst[0] = '"';
    dst += 1;
    var start: usize = 0;
    var i: usize = nextEscape(string, 0);
    while (i < string.len) : (i = nextEscape(string, i)) {
        const esc_ch: u8 = switch (string[i]) {
            '"' => '"',
            '\\' => '\\',
            '\n' => 'n',
            '\r' => 'r',
            '\t' => 't',
            // A non-escape byte only appears here as the SIMD tail's scalar
            // fallthrough handoff; skip it — it stays in the current run.
            else => {
                i += 1;
                continue;
            },
        };
        const run = i - start;
        if (run > 0) {
            @memcpy(dst[0..run], string[start..i]);
            dst += run;
        }
        dst[0] = '\\';
        dst[1] = esc_ch;
        dst += 2;
        start = i + 1;
        i += 1;
    }
    const tail = string.len - start;
    if (tail > 0) {
        @memcpy(dst[0..tail], string[start..]);
        dst += tail;
    }
    dst[0] = '"';
    dst += 1;
    out.items.len = @intFromPtr(dst) - @intFromPtr(out.items.ptr);
}

fn appendUnquotedString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), string: []const u8) !void {
    try out.append(allocator, '"');
    try out.appendSlice(allocator, string);
    try out.append(allocator, '"');
}
