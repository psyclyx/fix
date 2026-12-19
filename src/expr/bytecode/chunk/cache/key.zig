//! Cache generation identity and deterministic compile-unit keys.

const std = @import("std");
const base_mod = @import("base");
const common = @import("wire.zig");

/// The running binary's GNU build-id as lowercase hex, read from the
/// already-mapped program headers (no file IO; `-fbuild-id=sha1` is set in
/// build.zig). Null when the platform provides no phdr walk or the binary
/// carries no note — callers fall back to a weaker exe fingerprint.
pub fn selfBuildId(buf: []u8) ?[]const u8 {
    // Comptime OS gate, not @hasDecl: `dl_iterate_phdr` is a @compileError
    // stub on non-ELF targets (macOS), so its call must never be ANALYZED
    // there — only a comptime-false branch guarantees that. Callers fall
    // back to the exe-stat fingerprint on null (see resolveChunkCache).
    if (comptime @import("builtin").os.tag != .linux) return null;
    const max_desc = 32;
    const Ctx = struct {
        buf: []u8,
        out: ?[]const u8 = null,
        first: bool = true,

        fn callback(info: *std.posix.dl_phdr_info, size: usize, ctx: *@This()) error{Found}!void {
            _ = size;
            // The main executable is the first entry. Its name is not a
            // reliable marker: glibc reports it as "", but Zig's own walk of a
            // static executable (no libc) names it after AT_EXECFN.
            if (!ctx.first) return;
            ctx.first = false;
            const phdrs = info.phdr[0..info.phnum];
            for (phdrs) |phdr| {
                if (phdr.type != .NOTE) continue;
                const base: usize = @intCast(info.addr);
                var at: usize = base + @as(usize, @intCast(phdr.vaddr));
                const end = at + @as(usize, @intCast(phdr.memsz));
                while (at + @sizeOf(std.elf.Elf64_Nhdr) <= end) {
                    const nhdr: *const std.elf.Elf64_Nhdr = @ptrFromInt(at);
                    const name_at = at + @sizeOf(std.elf.Elf64_Nhdr);
                    const desc_at = name_at + std.mem.alignForward(usize, nhdr.n_namesz, 4);
                    const next = desc_at + std.mem.alignForward(usize, nhdr.n_descsz, 4);
                    if (next > end) break;
                    if (nhdr.n_type == std.elf.NT_GNU_BUILD_ID and nhdr.n_namesz == 4) {
                        const name: [*]const u8 = @ptrFromInt(name_at);
                        if (std.mem.eql(u8, name[0..4], "GNU\x00")) {
                            const desc: [*]const u8 = @ptrFromInt(desc_at);
                            const n = @min(nhdr.n_descsz, max_desc);
                            if (ctx.buf.len < n * 2) return;
                            const hex = "0123456789abcdef";
                            for (desc[0..n], 0..) |b, i| {
                                ctx.buf[i * 2] = hex[b >> 4];
                                ctx.buf[i * 2 + 1] = hex[b & 0xF];
                            }
                            ctx.out = ctx.buf[0 .. n * 2];
                            return error.Found;
                        }
                    }
                    at = next;
                }
            }
        }
    };
    var ctx: Ctx = .{ .buf = buf };
    std.posix.dl_iterate_phdr(&ctx, error{Found}, Ctx.callback) catch {};
    return ctx.out;
}

/// Everything identity-relevant. Two runs with equal KeyContext + equal
/// source bytes + equal source path may share cached units. The BINARY's
/// identity is deliberately absent: the cache directory layout carries it
/// (one retained subdirectory per build id), so a rebuilt compiler
/// auto-invalidates without destructive sibling cleanup.
pub const KeyContext = struct {
    policy_fp: u64,
    let_float_enabled: bool,
    full_lazy_enabled: bool,
    mfe_min_applies: u16,
    named_floats: bool,
    chain_split: bool,
    /// `$HOME` affects `~/…` path-literal resolution.
    home: ?[]const u8,
};
pub const Key = [32]u8;

/// 256-bit non-cryptographic compile-unit key over `common.format_version`,
/// every `KeyContext` field, `source_path`, and `source` (all variable-length
/// fields length-delimited). Uses two independent fast hash families
/// (`XxHash3` + `Wyhash`) seeded by the context/path digest so local compile
/// cache lookups avoid SHA-256 over source bytes.
pub fn computeKey(source: []const u8, source_path: []const u8, ctx: KeyContext) Key {
    const flags: u64 =
        (@as(u64, common.format_version) << 32) |
        (@as(u64, ctx.mfe_min_applies) << 8) |
        (@as(u64, @intFromBool(ctx.let_float_enabled)) << 0) |
        (@as(u64, @intFromBool(ctx.full_lazy_enabled)) << 1) |
        (@as(u64, @intFromBool(ctx.named_floats)) << 2) |
        (@as(u64, @intFromBool(ctx.chain_split)) << 3) |
        (@as(u64, @intFromBool(ctx.home != null)) << 4);
    const fixed = [_]u64{
        flags,
        ctx.policy_fp,
        if (ctx.home) |h| h.len else 0,
        source_path.len,
        source.len,
    };

    var meta_xx = base_mod.XxHash3.init(0x9E37_79B9_7F4A_7C15);
    meta_xx.update(std.mem.sliceAsBytes(&fixed));
    if (ctx.home) |h| meta_xx.update(h);
    meta_xx.update(source_path);
    const meta0 = meta_xx.final();

    var meta_wy = std.hash.Wyhash.init(0xBF58_476D_1CE4_E5B9);
    meta_wy.update(std.mem.sliceAsBytes(&fixed));
    if (ctx.home) |h| meta_wy.update(h);
    meta_wy.update(source_path);
    const meta1 = meta_wy.final();

    const src0 = base_mod.XxHash3.hash(meta0, source);
    const src1 = std.hash.Wyhash.hash(meta1, source);

    var out: Key = undefined;
    std.mem.writeInt(u64, out[0..8], src0, .little);
    std.mem.writeInt(u64, out[8..16], src1, .little);
    std.mem.writeInt(u64, out[16..24], meta0 ^ std.math.rotl(u64, src1, 29), .little);
    std.mem.writeInt(u64, out[24..32], meta1 ^ std.math.rotl(u64, src0, 37), .little);
    return out;
}
