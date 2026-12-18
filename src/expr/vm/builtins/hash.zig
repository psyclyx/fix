//! Nix hashing builtins: hashString and hashFile.

const Value = @import("runtime").value.Value;
const VM = @import("../context.zig").VM;
const nix_hash = @import("runtime").hash;
const io = @import("io.zig");
const strings = @import("strings.zig");
const vm_force = @import("../force.zig");
const vm_strings = @import("../strings.zig");

const stringArg = strings.stringArg;
const stringTextInternId = strings.stringTextInternId;
const isPlainString = strings.isPlainString;

pub fn builtinHashString(self: *VM, algorithm_arg: Value, string_arg: Value) !Value {
    const algorithm_value = try vm_force.forceValue(self, algorithm_arg);
    const string_value = try vm_force.forceValue(self, string_arg);
    if (!isPlainString(algorithm_value) or !isPlainString(string_value)) return error.TypeError;
    const algorithm = try vm_strings.stringBytes(self, algorithm_value);
    const string = try vm_strings.stringBytes(self, string_value);
    const digest = try nix_hash.hashBytes(self.allocator, algorithm, string);
    defer self.allocator.free(digest);
    return Value.string(try self.intern.intern(digest));
}

pub fn builtinHashFile(self: *VM, algorithm_arg: Value, path_arg: Value) !Value {
    const algorithm = try stringArg(self, algorithm_arg);
    const contents = try self.files.readFile(try io.demandPathArg(self, path_arg));
    const digest = try nix_hash.hashBytes(self.allocator, algorithm, contents);
    defer self.allocator.free(digest);
    return Value.string(try self.intern.intern(digest));
}
