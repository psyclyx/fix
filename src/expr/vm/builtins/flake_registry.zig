//! Flake registry resolution — a Nix semantic (part of flake-ref resolution),
//! not a CLI concern, so it lives here next to the flake builtins.
//!
//! Maps an indirect flakeref id (`nixpkgs`, `nixpkgs/nixos-24.05`) to a concrete
//! ref via `registry.json`. Precedence: user (`$XDG_CONFIG_HOME/nix`), system
//! (`/etc/nix`), then the configured global registry refreshed through the
//! shared fetch cache, with `$XDG_CACHE_HOME/nix/flake-registry.json` as a
//! legacy fallback. Missing/unparseable local registries are skipped.
//!
//! Uses the VM's own primitives (`self.files`, `self.import_host.get_env`) so it
//! works wherever a flake builtin runs, independent of the CLI.

const std = @import("std");
const VM = @import("../context.zig").VM;
const FetchService = @import("fetchers").FetchService;
const Value = @import("runtime").value.Value;
const fetch = @import("fetch.zig");
const flake_ref = @import("flake_ref.zig");

/// Resolve indirect flake id `id` to its registry target's input attributes
/// (`{ type = "github"; owner = ...; }`), or null when no registry knows it.
/// The caller applies the indirect reference's own `ref`/`rev`/`dir`.
pub fn resolve(self: *VM, id: []const u8) !?Value {
    if (id.len == 0) return null;
    return lookupId(self, id);
}

fn envVar(self: *VM, name: []const u8) !?[]const u8 {
    const host = self.import_host orelse return null;
    const v = try host.get_env(host.context, name);
    return if (v.len == 0) null else v;
}

/// `$<xdg>/<tail>`, else `$HOME/<home_prefix>/<tail>`. Owned; null if neither.
fn xdgPath(self: *VM, xdg: []const u8, home_prefix: []const u8, tail: []const u8) !?[]u8 {
    if (try envVar(self, xdg)) |dir| {
        return try std.fs.path.join(self.allocator, &.{ dir, tail });
    }
    const home = (try envVar(self, "HOME")) orelse return null;
    return try std.fs.path.join(self.allocator, &.{ home, home_prefix, tail });
}

fn lookupId(self: *VM, id: []const u8) !?Value {
    if (try xdgPath(self, "XDG_CONFIG_HOME", ".config", "nix/registry.json")) |path| {
        defer self.allocator.free(path);
        if (try lookupIn(self, path, id)) |r| return r;
    }
    if (try lookupIn(self, "/etc/nix/registry.json", id)) |r| return r;
    if (self.fetchers.globalRegistrySpec()) |spec| {
        const result = try fetch.offloadFetch(self, .url, spec);
        defer result.deinit(self.fetchers.allocator);
        if (try lookupIn(self, result.path, id)) |r| return r;
    } else if (self.fetchers.globalRegistryPath()) |path| {
        if (try lookupIn(self, path, id)) |r| return r;
    }
    if (try xdgPath(self, "XDG_CACHE_HOME", ".cache", "nix/flake-registry.json")) |path| {
        defer self.allocator.free(path);
        if (try lookupIn(self, path, id)) |r| return r;
    }
    return null;
}

fn lookupIn(self: *VM, path: []const u8, id: []const u8) !?Value {
    const data = self.files.readFile(path) catch return null;
    var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const flakes = parsed.value.object.get("flakes") orelse return null;
    if (flakes != .array) return null;
    for (flakes.array.items) |entry| {
        if (entry != .object) continue;
        const from = entry.object.get("from") orelse continue;
        if (from != .object) continue;
        const from_id = from.object.get("id") orelse continue;
        if (from_id != .string or !std.mem.eql(u8, from_id.string, id)) continue;
        const to = entry.object.get("to") orelse continue;
        if (to != .object) continue;
        // The target is an input's attributes, used as they are (Nix's
        // `Input::fromAttrs`): every pin it carries (`rev`, `narHash`,
        // `lastModified`, ...) reaches the fetch, whatever its type.
        return try flake_ref.fromJson(self, to.object);
    }
    return null;
}
