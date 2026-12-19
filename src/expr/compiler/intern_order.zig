//! Intern a compile unit's names in source order before compiling it.
//!
//! Nix's symbol table numbers names in the order its parser meets them, and
//! attribute sets keep their attributes in symbol order, so that order is
//! observable: `==` on two sets compares attribute values in it, and stops at
//! the first unequal pair or error. fix orders attributes by intern id, and
//! its compiler interns out of source order (a `let` declares every binding
//! name before compiling any value; deferred bodies compile at first force).
//! Interning the unit's names up front, in source order, gives intern ids the
//! order Nix's symbols have for every name the unit introduces. Names that are
//! already interned keep their ids, as Nix's symbols do.
//!
//! Not covered, to keep cold compiles cheap: elided bodies (never parsed
//! here; their names are interned when they are materialized, which is later
//! than Nix would; token-scanning them up front cost ~3% of a cold NixOS
//! evaluation) and string interpolations.

const std = @import("std");
const compiler_mod = @import("context.zig");
const attr_names = @import("attr_names.zig");

const Compiler = compiler_mod.Compiler;
const Node = compiler_mod.Node;

pub fn internNames(self: *Compiler, node: *const Node) anyerror!void {
    switch (node.tag) {
        .integer, .float_val, .uri, .string, .path, .search_path, .elided => {},
        .identifier => try name(self, node.data.atom),
        .unary_op => try internNames(self, node.data.unary.expr),
        .binary_op => {
            try internNames(self, node.data.binary.left);
            try internNames(self, node.data.binary.right);
        },
        .apply => {
            const ap = node.data.apply;
            // `x |> f` stores func = f, arg = x; the source reads `x` first.
            if (ap.pipe == .forward) {
                try internNames(self, ap.arg);
                try internNames(self, ap.func);
            } else {
                try internNames(self, ap.func);
                try internNames(self, ap.arg);
            }
        },
        .lambda => {
            const l = node.data.lambda;
            try name(self, .{ .offset = l.param_offset, .len = l.param_len });
            try internNames(self, l.body);
        },
        .lambda_attrs => {
            const la = node.data.lambda_attrs;
            // `args @ { ... }` and `{ ... } @ args` both put the name in
            // `bind_name`; their relative order matters little.
            if (la.bind_name) |b| try name(self, b);
            for (la.params) |param| {
                try name(self, param.name);
                if (param.default) |default| try internNames(self, default);
            }
            try internNames(self, la.body);
        },
        .let_in => {
            const li = node.data.let_in;
            for (li.bindings) |b| {
                if (b.inherit_group != 0) {
                    // `inherit (src) a`: the source expression comes first.
                    try internNames(self, b.expr);
                    for (b.path) |seg| try name(self, seg);
                } else {
                    for (b.path) |seg| try name(self, seg);
                    try internNames(self, b.expr);
                }
            }
            try internNames(self, li.body);
        },
        .if_else => {
            const ie = node.data.if_else;
            try internNames(self, ie.cond);
            try internNames(self, ie.then_branch);
            try internNames(self, ie.else_branch);
        },
        .assert => {
            try internNames(self, node.data.assert.cond);
            try internNames(self, node.data.assert.body);
        },
        .with_expr => {
            try internNames(self, node.data.with_expr.attr_set);
            try internNames(self, node.data.with_expr.body);
        },
        .attr_set => for (node.data.attr_set.entries) |entry| {
            if (entry.inherit_group != 0) {
                try internNames(self, entry.expr);
                for (entry.path) |seg| try name(self, seg);
                continue;
            }
            for (entry.path) |seg| try name(self, seg);
            if (entry.dynamic_name) |dn| try internNames(self, dn);
            try internNames(self, entry.expr);
        },
        .attr_path => {
            try internNames(self, node.data.attr_path.root);
            for (node.data.attr_path.segments) |seg| try name(self, seg);
        },
        .attr_dynamic => {
            try internNames(self, node.data.attr_dynamic.root);
            try internNames(self, node.data.attr_dynamic.name);
        },
        .attr_or => {
            try internNames(self, node.data.attr_or.attr_path);
            try internNames(self, node.data.attr_or.default);
        },
        .has_attr => {
            try internNames(self, node.data.has_attr.root);
            for (node.data.has_attr.segments) |seg| try name(self, seg);
        },
        .has_attr_mixed => {
            const ham = node.data.has_attr_mixed;
            try internNames(self, ham.root);
            for (ham.segments) |seg| switch (seg) {
                .static => |a| try name(self, a),
                .dynamic => |n| try internNames(self, n),
            };
        },
        .list => for (node.data.list.items) |item| try internNames(self, item),
        .parens => try internNames(self, node.data.parens),
    }
}

fn name(self: *Compiler, atom: Node.Atom) !void {
    // Synthetic atoms (`len == 0`) are interned already; an interpolated
    // name (`"${x}"`) is only known at run time.
    if (atom.len == 0 or attr_names.hasInterpolation(self, atom)) return;
    _ = try attr_names.intern(self, atom);
}
