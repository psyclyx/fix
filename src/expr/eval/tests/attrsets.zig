const std = @import("std");
const std_testing = std.testing;
const renderForTest = @import("../test_helpers.zig").renderForTest;
const renderPathForTest = @import("../test_helpers.zig").renderPathForTest;
const renderStrictForTest = @import("../test_helpers.zig").renderStrictForTest;

test "hasAttr and getAttr reject non-attrs and non-string names" {
    try std_testing.expectError(error.TypeError, renderForTest("builtins.hasAttr \"a\" 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.hasAttr 1 { a = 1; }"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.getAttr \"a\" 1"));
}

test "getAttr on a missing name raises rather than returning null" {
    try std_testing.expectError(error.MissingAttribute, renderForTest("builtins.getAttr \"missing\" { a = 1; }"));
}

test "zipAttrsWith unions keys across mismatched attribute sets" {
    const names = try renderForTest("builtins.attrNames (builtins.zipAttrsWith (name: values: values) [ { a = 1; } { b = 2; } { a = 3; c = 4; } ])");
    defer std_testing.allocator.free(names);
    try std_testing.expectEqualStrings("[ \"a\" \"b\" \"c\" ]", names);

    const a_values = try renderForTest("builtins.length ((builtins.zipAttrsWith (name: values: values) [ { a = 1; } { b = 2; } { a = 3; c = 4; } ]).a)");
    defer std_testing.allocator.free(a_values);
    try std_testing.expectEqualStrings("2", a_values);

    const c_values = try renderForTest("builtins.length ((builtins.zipAttrsWith (name: values: values) [ { a = 1; } { b = 2; } { a = 3; c = 4; } ]).c)");
    defer std_testing.allocator.free(c_values);
    try std_testing.expectEqualStrings("1", c_values);
}

test "zipAttrsWith and catAttrs reject non-attrs list elements" {
    try std_testing.expectError(error.TypeError, renderForTest("builtins.zipAttrsWith (name: values: values) [ 1 ]"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.catAttrs \"a\" [ 1 ]"));
}

test "attrNames and attrValues on an empty attrset" {
    const names = try renderForTest("builtins.attrNames { }");
    defer std_testing.allocator.free(names);
    try std_testing.expectEqualStrings("[ ]", names);

    const values = try renderForTest("builtins.attrValues { }");
    defer std_testing.allocator.free(values);
    try std_testing.expectEqualStrings("[ ]", values);
}

test "functionArgs rejects non-function values" {
    try std_testing.expectError(error.TypeError, renderForTest("builtins.functionArgs 1"));
}

test "functionArgs on builtins and partial applications reports no formal args" {
    const builtin_args = try renderForTest("builtins.functionArgs builtins.head");
    defer std_testing.allocator.free(builtin_args);
    try std_testing.expectEqualStrings("{ }", builtin_args);

    const partial_args = try renderForTest("builtins.functionArgs (builtins.elemAt [ 1 ])");
    defer std_testing.allocator.free(partial_args);
    try std_testing.expectEqualStrings("{ }", partial_args);
}

test "unsafeGetAttrPos returns null for a missing attribute" {
    const result = try renderForTest("builtins.unsafeGetAttrPos \"missing\" { a = 1; }");
    defer std_testing.allocator.free(result);
    try std_testing.expectEqualStrings("null", result);
}

test "removeAttrs and intersectAttrs reject non-attrs and non-list arguments" {
    try std_testing.expectError(error.TypeError, renderForTest("builtins.removeAttrs 1 [ \"a\" ]"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.removeAttrs { a = 1; } 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.intersectAttrs 1 { a = 1; }"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.intersectAttrs { a = 1; } 1"));
}

test "removeAttrs and intersectAttrs on empty attrsets" {
    const removed = try renderForTest("builtins.removeAttrs { } [ \"a\" ]");
    defer std_testing.allocator.free(removed);
    try std_testing.expectEqualStrings("{ }", removed);

    const intersected = try renderForTest("builtins.intersectAttrs { } { a = 1; }");
    defer std_testing.allocator.free(intersected);
    try std_testing.expectEqualStrings("{ }", intersected);
}

test "shaped attrsets preserve Shape IC positive/negative hits, MergePlans, lex order, equality, and positions" {
    // Exercise repeated shaped literals, Shape IC hits & negative hits (`?`, `or`, `hasAttr`),
    // cached MergePlans for both `//` and strict nested-literal merges, cached lex order (`toJSON`,
    // `attrNames`, `attrValues`), `mapAttrs` + `intersectAttrs` shape inheritance, and `==`.
    const expr =
        \\let
        \\  mk = i: { z = i; a = i * 2; m = { k = i; }; };
        \\  xs = builtins.genList mk 20;
        \\  merged = builtins.map (r: (r // { a = r.a + 1; b = 7; })) xs;
        \\  strictMerged = builtins.map (i: { a = i; sub.x = i; sub.${"y"} = i + 1; }) (builtins.genList (i: i) 8);
        \\  f = { z, a, ... }: z + a;
        \\  fa = builtins.functionArgs f;
        \\  inter = builtins.intersectAttrs fa (builtins.head xs);
        \\  mapped = builtins.mapAttrs (_: v: v) (builtins.head xs);
        \\in builtins.toJSON {
        \\  ic_pos = builtins.foldl' (acc: r: acc + r.a + r.z) 0 xs;
        \\  ic_neg = builtins.all (r: !(r ? missing) && (r.missing or 99) == 99 && !(builtins.hasAttr "nope" r)) xs;
        \\  merge_sum = builtins.foldl' (acc: r: acc + r.a + r.b + r.z) 0 merged;
        \\  strict_sum = builtins.foldl' (acc: r: acc + r.sub.x + r.sub.y) 0 strictMerged;
        \\  eq_same = (mk 3) == (mk 3);
        \\  eq_diff_val = (mk 3) == (mk 4);
        \\  eq_diff_shape = (mk 3) == { z = 3; a = 6; };
        \\  names_lex = builtins.attrNames (builtins.head merged);
        \\  vals_lex = builtins.attrValues { z = 3; a = 1; m = 2; };
        \\  json = builtins.toJSON { z = 3; a = 1; m = { d = 4; c = 2; }; };
        \\  inter_ok = inter == { a = 0; z = 0; };
        \\  mapped_ok = mapped == (builtins.head xs);
        \\  pos_ok = (builtins.unsafeGetAttrPos "a" (builtins.head strictMerged)).line != 0;
        \\}
    ;
    const out = try renderPathForTest(expr, "/test/shaped.nix");
    defer std_testing.allocator.free(out);
    try std_testing.expectEqualStrings(
        "\"{\\\"eq_diff_shape\\\":false,\\\"eq_diff_val\\\":false,\\\"eq_same\\\":true,\\\"ic_neg\\\":true,\\\"ic_pos\\\":570,\\\"inter_ok\\\":true,\\\"json\\\":\\\"{\\\\\\\"a\\\\\\\":1,\\\\\\\"m\\\\\\\":{\\\\\\\"c\\\\\\\":2,\\\\\\\"d\\\\\\\":4},\\\\\\\"z\\\\\\\":3}\\\",\\\"mapped_ok\\\":true,\\\"merge_sum\\\":730,\\\"names_lex\\\":[\\\"a\\\",\\\"b\\\",\\\"m\\\",\\\"z\\\"],\\\"pos_ok\\\":true,\\\"strict_sum\\\":64,\\\"vals_lex\\\":[1,2,3]}\"",
        out,
    );
}

test "shaped strict merge still reports duplicate attribute error on colliding non-attrs" {
    try std_testing.expectError(
        error.DuplicateAttribute,
        renderForTest("let k = \"a\"; in { a = 1; ${k} = 2; }"),
    );
}

fn expectRender(expected: []const u8, source: []const u8) !void {
    const out = try renderForTest(source);
    defer std_testing.allocator.free(out);
    try std_testing.expectEqualStrings(expected, out);
}

fn expectStrictRender(expected: []const u8, source: []const u8) !void {
    const out = try renderStrictForTest(source);
    defer std_testing.allocator.free(out);
    try std_testing.expectEqualStrings(expected, out);
}

test "a parenthesized set value still merges with nested attrpaths" {
    try expectStrictRender("{ a = { b = 1; c = 2; }; }", "{ a = ({ b = 1; }); a.c = 2; }");
    try expectStrictRender("{ a = { b = 1; c = 2; }; }", "{ a.c = 2; a = (({ b = 1; })); }");
    try expectStrictRender("2", "let a = ({ b = 1; }); a.c = 2; in a.c");
}

test "a constant dynamic attribute name is static" {
    // Nix folds `${"a"}` to the name `a` while parsing, so it merges...
    try expectStrictRender("{ a = { b = 1; c = 2; }; }", "{ ${\"a\"}.b = 1; a.c = 2; }");
    try expectStrictRender("{ a = { b = 1; c = 2; }; }", "{ a.${(\"b\")} = 1; a.c = 2; }");
    // ...and conflicts at parse time.
    try std_testing.expectError(error.ParseError, renderForTest("{ ${\"a\"} = 1; a = 2; }"));
}

test "inherit accepts constant string names" {
    try expectStrictRender("{ a = 1; }", "let a = 1; in { inherit \"a\"; }");
    try expectStrictRender("{ a = 1; }", "let a = 1; in { inherit ${\"a\"}; }");
    try expectStrictRender("{ a = 1; }", "let a = 1; in { inherit ${(\"a\")}; }");
    try expectStrictRender("{ x = 1; }", "let s = { x = 1; }; in { inherit (s) ${\"x\"}; }");
    try expectStrictRender("1", "let s = { a = 1; }; inherit (s) ${\"a\"}; in a");
    // Anything that is not a constant string is a dynamic attribute.
    try std_testing.expectError(error.ParseError, renderForTest("let a = 1; in { inherit ${\"a\" + \"\"}; }"));
    try std_testing.expectError(error.ParseError, renderForTest("let a = 1; b = \"\"; in { inherit \"a${b}\"; }"));
}

test "an absent formal's computed fallback stays an unforced thunk" {
    // Nix thunks a computed fallback, so the
    // non-strict print shows `<CODE>`; `foo ? bar` shares `bar`'s thunk.
    try expectRender("[ <CODE> ]", "({ foo ? bar, bar ? 12 + 1 }: [ foo ]) { }");
    try expectRender("[ <CODE> <CODE> [ ] ]", "({ a ? -1, b ? \"a\" + \"b\", c ? [ ] }: [ a b c ]) { }");
    try expectRender("[ 12 1 ]", "let x = 1; in ({ a ? 12, b ? x }: [ a b ]) { }");
    try expectRender("[ 3 ]", "({ foo ? bar, bar ? 12 + 1 }: [ foo ]) { bar = 3; }");
}

test "the attributes derivation adds have CppNix's positions" {
    const src =
        \\let d = derivation {
        \\  name = "foo";
        \\  builder = "/bin/sh";
        \\  system = "x86_64-linux";
        \\}; in map (n: builtins.unsafeGetAttrPos n d) [ "drvPath" "outPath" "out" "type" ]
    ;
    const out = try renderPathForTest(src, "/test/drv.nix");
    defer std_testing.allocator.free(out);
    try std_testing.expectEqualStrings(
        "[ { column = 7; file = \"/derivation-internal.nix\"; line = 51; } " ++
            "{ column = 7; file = \"/derivation-internal.nix\"; line = 50; } " ++
            "{ column = 5; file = \"/derivation-internal.nix\"; line = 49; } " ++
            "{ column = 7; file = \"/derivation-internal.nix\"; line = 52; } ]",
        out,
    );
}

test "set equality compares attributes in the order Nix's parser met their names" {
    // `a` is parsed before the binding name `z`, so `a` is compared first.
    try expectRender("false", "let e1 = { a = false; z = throw \"x\"; }; e2 = { a = true; z = throw \"y\"; }; z = 1; in e1 == e2");
    // `b` is parsed before `a` here, so Nix forces `b` first and throws.
    try std_testing.expectError(error.NixThrow, renderForTest("{ b = throw \"x\"; a = false; } == { b = throw \"y\"; a = true; }"));
    // Interpolated names are only known at run time and are left alone.
    try expectStrictRender("{ a = { q = 1; }; }", "let x = \"q\"; in { a.\"${x}\" = 1; }");
}
