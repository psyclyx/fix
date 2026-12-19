//! Process-environment lookups for the diagnostic and tuning toggles read
//! deep inside subsystems (`FIX_INC_PROFILE`, `FIX_FUZZ_SEEDS`, ...).
//!
//! Zig 0.16 has no process-global `environ` unless libc is linked: when Zig
//! owns `_start`, `std.start` hands the environment block to `main` only.
//! Each entry point therefore seeds this module once, before spawning threads,
//! and lookups read that snapshot without threading an environment parameter
//! through hot paths. Unit tests fall back to `std.testing.environ`, which the
//! test runner sets. An unseeded process sees every variable as unset.

const std = @import("std");
const builtin = @import("builtin");

var environ: std.process.Environ = .empty;
var seeded = false;

/// Record the process environment. Call once from `main`, before any thread
/// can call `get`.
pub fn seed(process_environ: std.process.Environ) void {
    environ = process_environ;
    seeded = true;
}

/// Value of the environment variable `key`, or null if unset.
pub fn get(key: []const u8) ?[:0]const u8 {
    if (builtin.is_test and !seeded) return std.testing.environ.getPosix(key);
    return environ.getPosix(key);
}

test "env: seeded lookups" {
    const saved = environ;
    const saved_seeded = seeded;
    defer {
        environ = saved;
        seeded = saved_seeded;
    }
    const block = [_:null]?[*:0]const u8{ "FIX_A=1", "FIX_AB=", "FIX_B=two" };
    seed(.{ .block = .{ .slice = &block } });
    try std.testing.expectEqualStrings("1", get("FIX_A").?);
    try std.testing.expectEqualStrings("", get("FIX_AB").?);
    try std.testing.expectEqualStrings("two", get("FIX_B").?);
    try std.testing.expect(get("FIX_C") == null);
    try std.testing.expect(get("FIX") == null);
}
