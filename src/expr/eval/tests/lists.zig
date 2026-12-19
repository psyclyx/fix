const std = @import("std");
const std_testing = std.testing;
const test_helpers = @import("../test_helpers.zig");
const renderForTest = test_helpers.renderForTest;
const renderStrictForTest = test_helpers.renderStrictForTest;
const renderPathForTest = test_helpers.renderPathForTest;
const renderXmlForTest = test_helpers.renderXmlForTest;

test "length head and tail reject non-list arguments" {
    try std_testing.expectError(error.TypeError, renderForTest("builtins.length 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.head 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.tail 1"));
}

test "head and tail on an empty list raise index out of bounds" {
    try std_testing.expectError(error.IndexOutOfBounds, renderForTest("builtins.head [ ]"));
    try std_testing.expectError(error.IndexOutOfBounds, renderForTest("builtins.tail [ ]"));
}

test "tail on a single-element list returns the empty list" {
    const result = try renderForTest("builtins.tail [ 1 ]");
    defer std_testing.allocator.free(result);
    try std_testing.expectEqualStrings("[ ]", result);
}

test "concatLists on an empty list and rejects non-list elements" {
    const empty = try renderForTest("builtins.concatLists [ ]");
    defer std_testing.allocator.free(empty);
    try std_testing.expectEqualStrings("[ ]", empty);

    try std_testing.expectError(error.TypeError, renderForTest("builtins.concatLists 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.concatLists [ 1 ]"));
}

test "right-associated list concatenation preserves lazy elements" {
    const result = try renderForTest("[ 1 ] ++ [ (builtins.throw \"unused\") ] ++ [ 3 ]");
    defer std_testing.allocator.free(result);
    try std_testing.expectEqualStrings("[ 1 <CODE> 3 ]", result);
}

test "listToAttrs on an empty list and rejects non-attrs elements" {
    const empty = try renderForTest("builtins.listToAttrs [ ]");
    defer std_testing.allocator.free(empty);
    try std_testing.expectEqualStrings("{ }", empty);

    try std_testing.expectError(error.TypeError, renderForTest("builtins.listToAttrs 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.listToAttrs [ 1 ]"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.listToAttrs [ { name = 1; value = 2; } ]"));
}

test "map filter all any concatMap and mapAttrs on empty inputs" {
    const mapped = try renderForTest("builtins.map (x: x + 1) [ ]");
    defer std_testing.allocator.free(mapped);
    try std_testing.expectEqualStrings("[ ]", mapped);

    const filtered = try renderForTest("builtins.filter (x: x) [ ]");
    defer std_testing.allocator.free(filtered);
    try std_testing.expectEqualStrings("[ ]", filtered);

    const all_empty = try renderForTest("builtins.all (x: x) [ ]");
    defer std_testing.allocator.free(all_empty);
    try std_testing.expectEqualStrings("true", all_empty);

    const any_empty = try renderForTest("builtins.any (x: x) [ ]");
    defer std_testing.allocator.free(any_empty);
    try std_testing.expectEqualStrings("false", any_empty);

    const concat_mapped = try renderForTest("builtins.concatMap (x: [ x ]) [ ]");
    defer std_testing.allocator.free(concat_mapped);
    try std_testing.expectEqualStrings("[ ]", concat_mapped);

    const mapped_attrs = try renderForTest("builtins.mapAttrs (name: value: value) { }");
    defer std_testing.allocator.free(mapped_attrs);
    try std_testing.expectEqualStrings("{ }", mapped_attrs);
}

test "map rejects a non-callable function argument" {
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.map 1 [ 1 ]"));
}

test "concatMap rejects a function whose result is not a list" {
    try std_testing.expectError(error.TypeError, renderForTest("builtins.concatMap (x: x) [ 1 ]"));
}

test "elemAt reports out-of-bounds and negative indices" {
    try std_testing.expectError(error.IndexOutOfBounds, renderForTest("builtins.elemAt [ 1 2 ] 2"));
    try std_testing.expectError(error.IndexOutOfBounds, renderForTest("builtins.elemAt [ 1 2 ] (-1)"));
    try std_testing.expectError(error.IndexOutOfBounds, renderForTest("builtins.elemAt [ ] 0"));
}

test "elem on an empty list is false without forcing the needle" {
    const result = try renderForTest("builtins.elem 1 [ ]");
    defer std_testing.allocator.free(result);
    try std_testing.expectEqualStrings("false", result);
}

test "seq and deepSeq force their first argument's effects before returning the second" {
    try std_testing.expectError(error.NixThrow, renderForTest("builtins.seq (builtins.throw \"boom\") 1"));
    try std_testing.expectError(error.NixThrow, renderForTest("builtins.deepSeq (builtins.throw \"boom\") 1"));

    // deepSeq forces nested structure (seq only forces WHNF).
    try std_testing.expectError(error.NixThrow, renderForTest("builtins.deepSeq { a = builtins.throw \"boom\"; } 1"));
    const seq_shallow = try renderForTest("builtins.seq { a = builtins.throw \"boom\"; } 1");
    defer std_testing.allocator.free(seq_shallow);
    try std_testing.expectEqualStrings("1", seq_shallow);
}

test "sort partition groupBy and genericClosure on empty inputs" {
    const sorted = try renderForTest("builtins.sort (a: b: a < b) [ ]");
    defer std_testing.allocator.free(sorted);
    try std_testing.expectEqualStrings("[ ]", sorted);

    const partitioned = try renderForTest("builtins.toJSON (builtins.partition (x: x) [ ])");
    defer std_testing.allocator.free(partitioned);
    try std_testing.expectEqualStrings("\"{\\\"right\\\":[],\\\"wrong\\\":[]}\"", partitioned);

    const grouped = try renderForTest("builtins.groupBy (x: \"k\") [ ]");
    defer std_testing.allocator.free(grouped);
    try std_testing.expectEqualStrings("{ }", grouped);

    const closure_empty = try renderForTest("builtins.genericClosure { startSet = [ ]; operator = item: [ ]; }");
    defer std_testing.allocator.free(closure_empty);
    try std_testing.expectEqualStrings("[ ]", closure_empty);
}

test "sort is stable, orders past the insertion-sort cutoff, and rethrows comparator errors" {
    const stable = try renderForTest(
        \\builtins.sort (a: b: a.k < b.k) [ { k = 1; v = 1; } { k = 0; v = 2; } { k = 1; v = 3; } { k = 0; v = 4; } ]
        \\  == [ { k = 0; v = 2; } { k = 0; v = 4; } { k = 1; v = 1; } { k = 1; v = 3; } ]
    );
    defer std_testing.allocator.free(stable);
    try std_testing.expectEqualStrings("true", stable);

    const big = try renderForTest(
        "builtins.sort (a: b: a < b) (builtins.genList (i: 63 - i) 64) == builtins.genList (i: i) 64",
    );
    defer std_testing.allocator.free(big);
    try std_testing.expectEqualStrings("true", big);

    try std_testing.expectError(error.NixThrow, renderForTest("builtins.sort (a: b: builtins.throw \"boom\") [ 3 1 2 ]"));
}

test "sort partition and groupBy reject non-list arguments" {
    try std_testing.expectError(error.TypeError, renderForTest("builtins.sort (a: b: a < b) 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.partition (x: x) 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.groupBy (x: \"k\") 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.genericClosure { startSet = 1; operator = item: [ ]; }"));
}

test "foldl' forces its seed to WHNF when returning on an empty list" {
    // Callers like `//` expect evaluated expressions to be WHNF. Returning an
    // unforced seed thunk on an empty list (or a filter that drops all items)
    // crashed with `expected attrs, got thunk` (e.g. pyproject.nix pep621.nix).
    const plain = try renderStrictForTest(
        \\let x = { a = 1; };
        \\in (builtins.foldl' (a: b: a // b) (if true then x else { }) [ ]) // { b = 2; }
    );
    defer std_testing.allocator.free(plain);
    try std_testing.expectEqualStrings("{ a = 1; b = 2; }", plain);

    const fused = try renderStrictForTest(
        \\let x = { a = 1; };
        \\in {
        \\  mapped = (builtins.foldl' (a: b: a // b) (if true then x else { }) (builtins.map (v: v) [ ])) // { b = 2; };
        \\  gen = (builtins.foldl' (a: b: a // b) (if true then x else { }) (builtins.genList (i: { }) 0)) // { b = 2; };
        \\  filtered_empty = (builtins.foldl' (a: b: a // b) (if true then x else { }) (builtins.filter (_: true) [ ])) // { b = 2; };
        \\  filtered_none = (builtins.foldl' (a: b: a // b) (if true then x else { }) (builtins.filter (_: false) [ { c = 3; } ])) // { b = 2; };
        \\  unforced_let = let unused = builtins.foldl' (_: y: y) (builtins.throw "seed") [ ]; in 1;
        \\  ignored_seed = builtins.foldl' (_: y: y) (builtins.throw "seed") [ 42 ];
        \\  seq_throws = (builtins.tryEval (builtins.seq (builtins.foldl' (_: y: y) (builtins.throw "seed") [ ]) 1)).success;
        \\}
    );
    defer std_testing.allocator.free(fused);
    try std_testing.expectEqualStrings(
        "{ filtered_empty = { a = 1; b = 2; }; filtered_none = { a = 1; b = 2; }; gen = { a = 1; b = 2; }; ignored_seed = 42; mapped = { a = 1; b = 2; }; seq_throws = false; unforced_let = 1; }",
        fused,
    );
}

test "foldl' on an empty list returns the seed without calling the operator" {
    const result = try renderForTest("builtins.foldl' (a: b: builtins.throw \"boom\") 5 [ ]");
    defer std_testing.allocator.free(result);
    try std_testing.expectEqualStrings("5", result);
}

test "genList identity/constant fast paths and foldl'/callValue2 callable forms" {
    const id_list = try renderForTest("builtins.genList (i: i) 5");
    defer std_testing.allocator.free(id_list);
    try std_testing.expectEqualStrings("[ 0 1 2 3 4 ]", id_list);

    const const_list = try renderForTest("builtins.genList (_: 7) 4");
    defer std_testing.allocator.free(const_list);
    try std_testing.expectEqualStrings("[ 7 7 7 7 ]", const_list);

    // Arity-1 foldl' callback returning a thunk that resolves to a function.
    const thunk_partial = try renderForTest(
        "builtins.foldl' (acc: let step = x: acc + x; in step) 0 [ 1 2 3 4 ]",
    );
    defer std_testing.allocator.free(thunk_partial);
    try std_testing.expectEqualStrings("10", thunk_partial);

    // Builtin and functor callees through callValue2 (sort / zipAttrsWith / foldl').
    const builtin_fold = try renderForTest("builtins.foldl' builtins.add 0 [ 10 20 30 ]");
    defer std_testing.allocator.free(builtin_fold);
    try std_testing.expectEqualStrings("60", builtin_fold);

    const functor_fold = try renderForTest(
        "builtins.foldl' { __functor = self: a: b: a + b; } 1 [ 2 3 4 ]",
    );
    defer std_testing.allocator.free(functor_fold);
    try std_testing.expectEqualStrings("10", functor_fold);

    // Strict arg error order on arity-2 foldl' preserves lazy seed when unused.
    const lazy_seed = try renderForTest("builtins.foldl' (_: x: x) (builtins.throw \"seed\") [ 42 ]");
    defer std_testing.allocator.free(lazy_seed);
    try std_testing.expectEqualStrings("42", lazy_seed);
}

test "sort fast paths preserve stability, ordering, and error propagation across comparator forms" {
    // Direct `<` (`builtins.lessThan` and `a: b: a < b`), `>`, reversed & presorted runs.
    const lt_builtin = try renderForTest(
        "builtins.sort builtins.lessThan (builtins.genList (i: 127 - i) 128) == builtins.genList (i: i) 128",
    );
    defer std_testing.allocator.free(lt_builtin);
    try std_testing.expectEqualStrings("true", lt_builtin);

    const gt_swap = try renderForTest(
        "builtins.sort (a: b: b < a) (builtins.genList (i: i) 128) == builtins.genList (i: 127 - i) 128",
    );
    defer std_testing.allocator.free(gt_swap);
    try std_testing.expectEqualStrings("true", gt_swap);

    const gt_op = try renderForTest(
        "builtins.sort (a: b: a > b) (builtins.genList (i: i) 128) == builtins.genList (i: 127 - i) 128",
    );
    defer std_testing.allocator.free(gt_op);
    try std_testing.expectEqualStrings("true", gt_op);

    // Stability on `a: b: a.k < b.k` (Schwartzian transform path) over >min_run items with ties.
    const attr_stable = try renderForTest(
        \\let
        \\  xs = builtins.genList (i: { k = 5 - (i - (i / 6) * 6); idx = i; }) 120;
        \\  ys = builtins.sort (a: b: a.k < b.k) xs;
        \\  ok = builtins.foldl' (acc: x: {
        \\    ok = acc.ok && (acc.k < x.k || (acc.k == x.k && acc.idx < x.idx));
        \\    k = x.k;
        \\    idx = x.idx;
        \\  }) { ok = true; k = -1; idx = -1; } ys;
        \\in ok.ok
    );
    defer std_testing.allocator.free(attr_stable);
    try std_testing.expectEqualStrings("true", attr_stable);

    // As in Nix, even a lone element that is never compared is forced.
    try std_testing.expectError(error.NixThrow, renderForTest("builtins.length (builtins.sort (a: b: a < b) [ (builtins.throw \"lazy\") ])"));

    const strs = try renderForTest("builtins.sort (a: b: a < b) [ \"c\" \"a\" \"b\" \"a\" ]");
    defer std_testing.allocator.free(strs);
    try std_testing.expectEqualStrings("[ \"a\" \"a\" \"b\" \"c\" ]", strs);

    // Custom hoisted closure with upvalue capture + arity-1 curried comparator.
    const hoisted = try renderForTest("let bias = 10; in builtins.sort (a: b: (a + bias) < (b + bias)) [ 3 1 2 ]");
    defer std_testing.allocator.free(hoisted);
    try std_testing.expectEqualStrings("[ 1 2 3 ]", hoisted);

    const curried = try renderForTest("builtins.sort (a: let f = b: a < b; in f) [ 4 2 3 1 ]");
    defer std_testing.allocator.free(curried);
    try std_testing.expectEqualStrings("[ 1 2 3 4 ]", curried);

    // Error propagation on attr_less_than path.
    try std_testing.expectError(
        error.NixThrow,
        renderForTest("builtins.sort (a: b: a.k < b.k) [ { k = 1; } { k = builtins.throw \"bad\"; } ]"),
    );
}

test "shortcut deforestation preserves semantics, laziness, error order, and shadowing" {
    // Algebraic rewrites: length/map, length/genList, concatLists/map,
    // map/genList-id, attrNames/mapAttrs, hasAttr/mapAttrs.
    const alg = try renderStrictForTest(
        \\let
        \\  xs = [ 1 2 3 4 ];
        \\  s = { a = builtins.throw "lazyA"; b = builtins.throw "lazyB"; };
        \\in {
        \\  l1 = builtins.length (builtins.map (x: x + 1) (builtins.map (x: x * 2) xs));
        \\  l2 = builtins.length (builtins.genList (i: i * i) 7);
        \\  l3 = builtins.length (builtins.filter (x: x > 2) xs);
        \\  c1 = builtins.concatLists (builtins.map (x: [ x (x * 10) ]) [ 1 2 3 ]);
        \\  g1 = builtins.map (i: i * 3 + 1) (builtins.genList (i: i) 4);
        \\  an = builtins.attrNames (builtins.mapAttrs (n: v: v) (builtins.mapAttrs (n: v: v) s));
        \\  ha1 = builtins.hasAttr "a" (builtins.mapAttrs (n: v: v) s);
        \\  ha2 = builtins.hasAttr "z" (builtins.mapAttrs (n: v: v) s);
        \\}
    );
    defer std_testing.allocator.free(alg);
    try std_testing.expectEqualStrings(
        "{ an = [ \"a\" \"b\" ]; c1 = [ 1 10 2 20 3 30 ]; g1 = [ 1 4 7 10 ]; ha1 = true; ha2 = false; l1 = 4; l2 = 7; l3 = 2; }",
        alg,
    );

    // Discarded `f` must STILL report compile-time UndefinedVariable.
    try std_testing.expectError(
        error.UndefinedVariable,
        renderForTest("builtins.length (builtins.map (x: noSuchVar) [ 1 2 ])"),
    );
    try std_testing.expectError(
        error.UndefinedVariable,
        renderForTest("builtins.attrNames (builtins.mapAttrs (n: v: noSuchVar) { a = 1; })"),
    );

    // Non-strict `<CODE>` rendering of `map (i: i) (genList (i: i) 3)` must stay lazy.
    const non_strict_map_gen = try renderForTest("builtins.map (i: i) (builtins.genList (i: i) 3)");
    defer std_testing.allocator.free(non_strict_map_gen);
    try std_testing.expectEqualStrings("[ <CODE> <CODE> <CODE> ]", non_strict_map_gen);

    // Fused builtins: foldl' (map/genList/filter + builtins.add + PAP),
    // concatStringsSep (map/genList/filter), listToAttrs (map/genList),
    // catAttrs (map), filter/any/all (map).
    const fused = try renderStrictForTest(
        \\let
        \\  addK = k: x: k + x;
        \\  xs = [ 1 2 3 4 5 ];
        \\in {
        \\  fm1 = builtins.foldl' (a: b: a + b) 0 (builtins.map (x: x * 2) xs);
        \\  fm2 = builtins.foldl' builtins.add 0 (builtins.map (addK 10) xs);
        \\  fg1 = builtins.foldl' (a: b: a + b) 0 (builtins.genList (i: i + 1) 5);
        \\  fg2 = builtins.foldl' builtins.add 0 (builtins.map (i: i * i) (builtins.genList (i: i) 5));
        \\  ff1 = builtins.foldl' (a: b: a + b) 0 (builtins.filter (x: x > 2) xs);
        \\  sm1 = builtins.concatStringsSep "," (builtins.map builtins.toString xs);
        \\  sg1 = builtins.concatStringsSep "-" (builtins.genList (i: "n${builtins.toString i}") 3);
        \\  sg2 = builtins.concatStringsSep ":" (builtins.map (i: "k${builtins.toString i}") (builtins.genList (i: i) 3));
        \\  sf1 = builtins.concatStringsSep "/" (builtins.filter builtins.isString [ "a" 1 "b" null "c" ]);
        \\  sf2 = builtins.concatStringsSep "/" (builtins.filter (s: s != "") [ "a" "" "b" ]);
        \\  la1 = builtins.listToAttrs (builtins.map (x: { name = "k${builtins.toString x}"; value = x * 10; }) [ 1 2 1 ]);
        \\  la2 = builtins.listToAttrs (builtins.genList (i: { name = "g${builtins.toString i}"; value = i; }) 3);
        \\  ca1 = builtins.catAttrs "v" (builtins.map (x: if x > 2 then { v = x; } else {}) xs);
        \\  fl1 = builtins.filter (x: x > 4) (builtins.map (x: x * 2) xs);
        \\  an1 = builtins.any (x: x == 6) (builtins.map (x: x * 2) xs);
        \\  an2 = builtins.any (x: x == 7) (builtins.map (x: x * 2) xs);
        \\  al1 = builtins.all (x: x > 0) (builtins.map (x: x * 2) xs);
        \\  al2 = builtins.all (x: x < 8) (builtins.map (x: x * 2) xs);
        \\}
    );
    defer std_testing.allocator.free(fused);
    try std_testing.expectEqualStrings(
        "{ al1 = true; al2 = false; an1 = true; an2 = false; ca1 = [ 3 4 5 ]; ff1 = 12; fg1 = 15; fg2 = 30; fl1 = [ 6 8 10 ]; fm1 = 30; fm2 = 65; la1 = { k1 = 10; k2 = 20; }; la2 = { g0 = 0; g1 = 1; g2 = 2; }; sf1 = \"a/b/c\"; sf2 = \"a/b\"; sg1 = \"n0-n1-n2\"; sg2 = \"k0:k1:k2\"; sm1 = \"1,2,3,4,5\"; }",
        fused,
    );

    // Laziness preservation:
    // - `foldl'` seed stays lazy on empty list and when op ignores acc
    // - `foldl'` elem stays lazy when op ignores elem
    // - `filter`/`any`/`all` with lazy pred never force mapped throws
    // - `any`/`all` short-circuit before later throwing items
    // - `foldl'` forces strict acc BEFORE strict elem (error order)
    const lazy = try renderStrictForTest(
        \\{
        \\  seed_empty = (builtins.tryEval (builtins.seq (builtins.foldl' (a: b: a + b) (builtins.throw "seed") (builtins.map (x: x) [])) 1)).success;
        \\  seed_ignored = builtins.foldl' (_: x: x) (builtins.throw "seed") (builtins.map (x: x + 1) [ 41 ]);
        \\  elem_ignored = builtins.foldl' (acc: _: acc + 1) 0 (builtins.map (x: builtins.throw "elem") [ 1 2 3 ]);
        \\  gen_elem_ignored = builtins.foldl' (acc: _: acc + 1) 0 (builtins.genList (i: builtins.throw "elem") 3);
        \\  filt_lazy = builtins.length (builtins.filter (_: true) (builtins.map (x: builtins.throw "filt") [ 1 2 ]));
        \\  any_lazy = builtins.any (_: true) (builtins.map (x: builtins.throw "any") [ 1 2 ]);
        \\  any_short = builtins.any (x: x == 1) (builtins.map (x: if x == 2 then builtins.throw "late" else x) [ 1 2 ]);
        \\  all_short = builtins.all (x: x == 1) (builtins.map (x: if x == 3 then builtins.throw "late" else x) [ 1 2 3 ]);
        \\}
    );
    defer std_testing.allocator.free(lazy);
    try std_testing.expectEqualStrings(
        "{ all_short = false; any_lazy = true; any_short = true; elem_ignored = 3; filt_lazy = 2; gen_elem_ignored = 3; seed_empty = false; seed_ignored = 42; }",
        lazy,
    );

    // As in Nix, `map` never forces `f` on `[]`, while `genList` checks
    // `f` is callable even for a count of 0; the fused `foldl'` /
    // `concatStringsSep` / `listToAttrs` preserve both.
    {
        const empty_map = try renderStrictForTest(
            \\{
            \\  fold = builtins.foldl' (a: b: a + b) 0 (builtins.map 42 []);
            \\  attrs = builtins.listToAttrs (builtins.map 42 []);
            \\}
        );
        defer std_testing.allocator.free(empty_map);
        try std_testing.expectEqualStrings("{ attrs = { }; fold = 0; }", empty_map);
    }
    try std_testing.expectError(
        error.TypeError,
        renderForTest("builtins.concatStringsSep 1 (builtins.map 42 [])"),
    );
    try std_testing.expectError(
        error.NotCallable,
        renderForTest("builtins.foldl' (a: b: a + b) 99 (builtins.genList 42 0)"),
    );

    // Lexical shadowing disables deforestation cleanly.
    const shadowed = try renderStrictForTest(
        \\let
        \\  map = f: xs: [ 99 ];
        \\in builtins.length (map (x: x) [ 1 2 3 ])
    );
    defer std_testing.allocator.free(shadowed);
    try std_testing.expectEqualStrings("1", shadowed);

    // `listToAttrs (map ...)` preserves `.value` source positions for `unsafeGetAttrPos`.
    const pos = try renderPathForTest(
        "(builtins.unsafeGetAttrPos \"a\" (builtins.listToAttrs (builtins.map (x: { name = x; value = 1; }) [ \"a\" ]))).file",
        "/test/deforest.nix",
    );
    defer std_testing.allocator.free(pos);
    try std_testing.expectEqualStrings("\"/test/deforest.nix\"", pos);

    // Trivial identity/constant generator fast paths (`i: i`, `_: C`, `_: cap`)
    // preserve exact foldl' semantics including lazy seed handling.
    const trivial_gen = try renderStrictForTest(
        \\let
        \\  cap = 7;
        \\in {
        \\  id_sum = builtins.foldl' (acc: i: acc + i) 0 (builtins.genList (i: i) 10);
        \\  const_lit = builtins.foldl' (acc: x: acc + x) 0 (builtins.genList (_: 3) 5);
        \\  const_cap = builtins.foldl' (acc: x: acc + x) 0 (builtins.genList (_: cap) 4);
        \\  const_null = builtins.foldl' (acc: x: if x == null then acc + 1 else acc) 0 (builtins.genList (_: null) 3);
        \\  lazy_seed = builtins.foldl' (_: x: x) (builtins.throw "lazy") (builtins.genList (i: i) 4);
        \\  lazy_elem = builtins.foldl' (acc: i: if acc < 3 then acc + 1 else acc) 0 (builtins.genList (x: x) 10);
        \\  substr_step = builtins.foldl' (acc: i: builtins.substring 0 8 "u${toString i}-${acc}") "s" (builtins.genList (x: x) 3);
        \\  map_id = builtins.foldl' (acc: x: acc + x) 0 (builtins.map (x: x) [ 1 2 3 4 ]);
        \\}
    );
    defer std_testing.allocator.free(trivial_gen);
    try std_testing.expectEqualStrings(
        "{ const_cap = 28; const_lit = 15; const_null = 3; id_sum = 45; lazy_elem = 3; lazy_seed = 3; map_id = 10; substr_step = \"u2-u1-u0\"; }",
        trivial_gen,
    );
}

test "virtual MappedList and GenList preserve laziness, sharing, recursion, XML/print, and streaming" {
    // 1. O(1) length and sparse head/elemAt over large virtual GenList/MappedList
    //    never force untouched throwing elements.
    const sparse = try renderStrictForTest(
        \\let
        \\  g = builtins.genList (i: if i == 5 then 50 else builtins.throw "untouched") 512;
        \\  m = builtins.map (x: x + 7) g;
        \\  m2 = builtins.map (x: x * 2) m;
        \\in {
        \\  len_g = builtins.length g;
        \\  len_m = builtins.length m2;
        \\  e5 = builtins.elemAt m2 5;
        \\}
    );
    defer std_testing.allocator.free(sparse);
    try std_testing.expectEqualStrings("{ e5 = 114; len_g = 512; len_m = 512; }", sparse);

    // 2. Self-referential `rec` over a large virtual GenList works and blackholes on self-cycle.
    const rec_ok = try renderStrictForTest(
        \\let
        \\  r = rec {
        \\    xs = builtins.genList (i: if i == 0 then 1 else builtins.elemAt xs (i - 1) + i) 512;
        \\  };
        \\in builtins.elemAt r.xs 10
    );
    defer std_testing.allocator.free(rec_ok);
    try std_testing.expectEqualStrings("56", rec_ok);

    try std_testing.expectError(
        error.RecursiveThunk,
        renderForTest("let r = rec { xs = builtins.genList (i: builtins.elemAt xs i) 512; }; in builtins.elemAt r.xs 5"),
    );

    // 3. Multi-stage PureStream chains across let bindings (bypassing Layer A)
    //    produce exact results and respect non-strict outer stage laziness.
    const streamed = try renderStrictForTest(
        \\let
        \\  seed = 3;
        \\  g = builtins.genList (i: i * 2 + seed) 40;
        \\  m1 = builtins.map (x: x + 1) g;
        \\  m2 = builtins.map (x: x * 3) m1;
        \\  # Outer stage ignores argument — must NOT evaluate throwing inner genList.
        \\  lazy_outer = builtins.map (_: 7) (builtins.genList (i: builtins.throw "inner") 40);
        \\in {
        \\  sum = builtins.foldl' (a: b: a + b) 0 m2;
        \\  sum_add = builtins.foldl' builtins.add 0 m2;
        \\  filt = builtins.length (builtins.filter (x: x > 100) m2);
        \\  any_hit = builtins.any (x: x == 18) m2;
        \\  any_miss = builtins.any (x: x == 19) m2;
        \\  all_ok = builtins.all (x: x > 0) m2;
        \\  all_no = builtins.all (x: x < 50) m2;
        \\  lazy_sum = builtins.foldl' (a: b: a + b) 0 lazy_outer;
        \\}
    );
    defer std_testing.allocator.free(streamed);
    try std_testing.expectEqualStrings(
        "{ all_no = false; all_ok = true; any_hit = true; any_miss = false; filt = 25; lazy_sum = 280; sum = 5160; sum_add = 5160; }",
        streamed,
    );

    // 4. Non-strict `<CODE>` and lazy `--xml` rendering of virtual lists keep
    //    unprojected elements unevaluated while showing projected elements.
    const non_strict = try renderForTest(
        \\let xs = builtins.genList (i: i + 1) 4;
        \\in builtins.seq (builtins.elemAt xs 1) xs
    );
    defer std_testing.allocator.free(non_strict);
    try std_testing.expectEqualStrings("[ <CODE> 2 <CODE> <CODE> ]", non_strict);

    const xml = try renderXmlForTest(
        \\let xs = builtins.map (x: x + 10) (builtins.genList (i: i + 1) 4);
        \\in builtins.seq (builtins.elemAt xs 2) xs
    );
    defer std_testing.allocator.free(xml);
    try std_testing.expect(std.mem.indexOf(u8, xml, "<unevaluated />") != null);
    try std_testing.expect(std.mem.indexOf(u8, xml, "<int value=\"13\" />") != null);
}

test "map, filter and sort return an empty list without forcing the function" {
    const cases = [_][]const u8{
        "builtins.map (throw \"f\") [ ]",
        "builtins.filter (throw \"f\") [ ]",
        "builtins.sort (throw \"f\") [ ]",
        "builtins.map 1 [ ]",
    };
    for (cases) |case| {
        const result = try renderForTest(case);
        defer std_testing.allocator.free(result);
        try std_testing.expectEqualStrings("[ ]", result);
    }
}

test "list builtins force what Nix forces" {
    // sort forces every element, even one it never compares.
    try std_testing.expectError(error.NixThrow, renderForTest("builtins.seq (builtins.sort builtins.lessThan [ (throw \"x\") ]) 1"));
    // partition forces each element before the predicate sees it.
    try std_testing.expectError(error.NixThrow, renderForTest("builtins.seq (builtins.partition (x: true) [ (throw \"x\") ]) 1"));
    // removeAttrs forces every name, even with nothing to remove.
    try std_testing.expectError(error.NixThrow, renderForTest("builtins.removeAttrs { } [ (throw \"t\") ]"));
    try std_testing.expectError(error.NixThrow, renderForTest("builtins.removeAttrs { a = 1; } [ \"a\" (throw \"t\") ]"));
    // The function argument must be a function even when it's never called.
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.all 1 [ ]"));
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.any 1 [ ]"));
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.foldl' 1 0 [ ]"));
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.concatMap 1 [ ]"));
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.genList 1 0"));
}

test "fused and eagerly-lowered list pipelines force what Nix forces" {
    // The compiler's strictness table and fused deforestation builtins must
    // not force a function that the unfused builtins leave alone.
    const empty_ok = [_][]const u8{
        "builtins.foldl' (a: b: a) 0 (builtins.map (throw \"f\") [ ])",
        "builtins.foldl' (a: b: a) 0 (builtins.filter (throw \"p\") [ ])",
        "builtins.concatStringsSep \",\" (builtins.map (throw \"f\") [ ])",
        "builtins.concatStringsSep \",\" (builtins.filter (throw \"p\") [ ])",
        "builtins.listToAttrs (builtins.map (throw \"f\") [ ])",
        "builtins.catAttrs \"a\" (builtins.map (throw \"f\") [ ])",
        "builtins.filter (throw \"p\") (builtins.map (throw \"f\") [ ])",
        "builtins.any (x: x) (builtins.map (throw \"f\") [ ])",
        "builtins.all (x: x) (builtins.map (throw \"f\") [ ])",
        "builtins.length (builtins.filter (throw \"p\") [ ])",
        "let f = throw \"f\"; xs = [ ]; in builtins.map f xs",
        "let f = throw \"f\"; in builtins.sort f [ ]",
        "(x: builtins.filter x [ ]) (throw \"p\")",
    };
    for (empty_ok) |case| {
        const result = try renderStrictForTest(case);
        defer std_testing.allocator.free(result);
        try std_testing.expect(result.len > 0);
    }
    // genList forces its function after the count, even for a count of 0.
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.foldl' (a: b: a) 0 (builtins.genList 1 0)"));
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.listToAttrs (builtins.genList 1 0)"));
    try std_testing.expectError(error.NotCallable, renderForTest("builtins.concatStringsSep \",\" (builtins.genList 1 0)"));
    // The list is forced before the function: the list's error wins.
    try std_testing.expectError(error.TypeError, renderForTest("builtins.map (throw \"f\") 1"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.foldl' (a: b: a) 0 (builtins.map (throw \"f\") 1)"));
    try std_testing.expectError(error.TypeError, renderForTest("builtins.genList (throw \"f\") (-1)"));
}

// Regression (#23): a strict fold whose operator runs entirely in bytecode
// (`a ++ b` on values already in WHNF) never claims a thunk, so before loop
// safepoints no collection could start inside it and every intermediate list
// stayed resident. Each step here copies the accumulator; only the latest copy
// is live. The fold must collect, and the store must stay far below the total
// copy volume.
fn expectFoldCollects(expr: []const u8, expected_len: i64) !void {
    const Engine = @import("../../evaluator.zig").Engine;
    var env = std.process.Environ.Map.init(std_testing.allocator);
    defer env.deinit();
    try env.put("FIX_GC_ARM_MB", "2");
    try env.put("FIX_GC_NURSERY_MB", "2");
    var ev = try Engine.init(std_testing.allocator, .{ .worker_count = 0, .environment = &env });
    defer ev.deinit();

    const result = try ev.evaluate(expr);
    try std_testing.expectEqual(expected_len, result.asInt());

    const n: u64 = @intCast(expected_len);
    const copied_bytes = n * n / 2 * 8;
    const report = &ev.heap.collection.report;
    try std_testing.expect(report.minor_collections.load(.monotonic) + report.major_collections.load(.monotonic) >= 4);
    try std_testing.expect(ev.heap.totalReservedBytes() < copied_bytes / 2);
}

test "foldl' over ++ collects its dead intermediates (fused genList)" {
    try expectFoldCollects("builtins.length (builtins.foldl' (a: b: a ++ b) [ ] (builtins.genList (i: [ i ]) 2500))", 2500);
}

test "foldl' over ++ collects its dead intermediates (mapped list stream)" {
    try expectFoldCollects(
        \\let xs = map (x: [ x ]) (builtins.genList (i: i) 2500);
        \\in builtins.length (builtins.foldl' (a: b: a ++ b) [ ] xs)
    , 2500);
}
