//! The `derivation`/`derivationStrict` builtins: normalize the input attrs
//! into a Drv, compute its store paths, and build the lazy or strict
//! derivation value (including structured-attrs JSON and input drv/src
//! collection).
//! Fans per-attr forcing out to helper fibers and caches lazy-derivation
//! values keyed by attrs id + heap GC token (guards against id reuse).

const std = @import("std");
const observ = @import("base").observ;
const VM = @import("../context.zig").VM;
const types = @import("runtime").types;
const Value = @import("runtime").value.Value;
const InternId = types.InternId;
const ObjectId = types.ObjectId;
const heap_mod = @import("runtime").heap;
const derivation = @import("store").derivation;
const nix_hash = @import("runtime").hash;
const source_paths = @import("store").realization.source_path;
const attrsets = @import("attrsets.zig");
const errors = @import("errors.zig");
const serial = @import("serial.zig");
const shared = @import("shared.zig");
const strings = @import("strings.zig");
const string_context = @import("string_context.zig");
const vm_force = @import("../force.zig");
const vm_strings = @import("../strings.zig");
const vm_equality = @import("../equality.zig");
const vm_closures = @import("../closures.zig");
const vm_trace = @import("../trace.zig");
const prof = @import("../../probe.zig").prof;

const compute_derivation_observation: observ.SpanSpec = .{
    .category = "eval",
    .name = "derivation",
    .begin_verb = "computing derivation",
    .finish_verb = "computed derivation",
    .begin_level = 3,
    .finish_level = 2,
};

const allOutputsContextValue = string_context.allOutputsContextValue;
const appendContextEntry = string_context.appendContextEntry;
const coerceDerivationStringValue = strings.coerceDerivationStringValue;
const contextEntriesForValue = string_context.contextEntriesForValue;
const makeBuiltinThunk = shared.makeBuiltinThunk;
const peelToStringOutPath = serial.peelToStringOutPath;
const isPlainString = strings.isPlainString;
const isStringLike = strings.isStringLike;
const sourcePathStringValue = strings.sourcePathStringValue;
const stringTextInternId = strings.stringTextInternId;
const sortedAttrEntries = attrsets.sortedAttrEntries;

const SeenJsonObject = shared.SeenJsonObject;

pub const DerivationMode = enum { lazy, strict };

pub fn builtinDerivation(self: *VM, arg: Value, mode: DerivationMode) !Value {
    const attrs = try vm_force.forceValue(self, arg);
    if (!attrs.isAttrs()) return error.TypeError;

    if (mode == .lazy) return buildLazyDerivationValue(self, attrs.asObjectId());
    return buildForcedDerivationValue(self, attrs.asObjectId(), .strict);
}

/// Internal thunk-name prefix: `<prefix><output>` requests the outPath of
/// one named output (used by lazy per-output values, see
/// `buildLazyValueForOutput`). `\x00` keeps it out of the user-visible
/// attr namespace.
const lazy_output_path_prefix = "\x00derivationOutputPath:";
/// Internal thunk-name prefix: `<prefix><output>` is the `outPath` of a
/// declared output the `.drv` doesn't have, which fails when forced.
const missing_output_prefix = "\x00derivationMissingOutput:";
/// Internal thunk-name prefix: `<prefix><output>` builds the value of a
/// non-default output. Its attrs argument is the `OutputShare` attrset, not
/// the derivation attrs (see `buildLazyDerivationValue`).
const lazy_output_value_prefix = "\x00derivationOutputValue:";

pub fn builtinDerivationLazyAttr(self: *VM, attrs_arg: Value, name_arg: Value) !Value {
    const attrs = try vm_force.forceValue(self, attrs_arg);
    const name = try vm_force.forceValue(self, name_arg);
    if (!attrs.isAttrs() or !isPlainString(name)) return error.TypeError;

    const name_id = try strings.stringNameId(self, name);
    const attrs_id = attrs.asObjectId();
    const name_text = self.intern.get(name_id);

    if (std.mem.startsWith(u8, name_text, missing_output_prefix)) {
        const message = try std.fmt.allocPrint(self.allocator, "attribute '{s}' missing", .{name_text[missing_output_prefix.len..]});
        defer self.allocator.free(message);
        try vm_trace.setErrorMessage(self, message);
        return error.MissingAttribute;
    }

    if (std.mem.startsWith(u8, name_text, lazy_output_value_prefix)) {
        const output_id = try self.intern.intern(name_text[lazy_output_value_prefix.len..]);
        return buildSharedOutputValue(self, attrs_id, output_id);
    }

    if (std.mem.startsWith(u8, name_text, lazy_output_path_prefix)) {
        const output_id = try self.intern.intern(name_text[lazy_output_path_prefix.len..]);
        const forced = try forcedDerivationValueCached(self, attrs_id);
        const output_value = try self.heap.getAttrValue(forced.asObjectId(), output_id);
        if (!output_value.isAttrs()) return error.InvalidDerivationOutput;
        return self.heap.getAttrValue(output_value.asObjectId(), try self.intern.wellKnown(.out_path));
    }

    const value = try forcedDerivationValueCached(self, attrs_id);
    return self.heap.getAttrValue(value.asObjectId(), name_id);
}

/// Force-and-cache the fully-computed derivation value for `attrs_id`. The
/// naïve path rebuilt the whole derivation per per-attr access (drvPath,
/// outPath, ...) — `buildForcedDerivationValue` is the bulk of
/// `derivationLazyAttr`'s wall time on workloads like the NixOS toplevel
/// where one derivation is touched for several of its lazy attrs.
fn forcedDerivationValueCached(self: *VM, attrs_id: ObjectId) !Value {
    const cached_bits = self.realization.lookupLazyDerivation(attrs_id, self.heap.token);
    if (cached_bits) |bits| return .{ .bits = bits };
    const built = try buildForcedDerivationValue(self, attrs_id, .lazy);
    // Best-effort cache; if the put fails (OOM) we still
    // proceed — correctness doesn't depend on caching. Token-guarded so a
    // GC that reuses `attrs_id` for a different attrs can't hit a stale entry.
    self.realization.cacheLazyDerivation(attrs_id, self.heap.token, built.bits) catch {};
    return built;
}

/// The lazy `derivation` value, shaped like Nix's corelib `derivation.nix`:
/// one attrset per declared output (`commonAttrs // { outPath; outputName; … }`)
/// where every output's attribute (`drv.out`, `drv.dev`, …) and `all` refer
/// to those same per-output values. So `drv.out` IS `drv` for the default
/// output, `drv.dev.out` is `drv` again, and the structure is a genuine cycle
/// that deep forcing (`deepSeq`, `--strict`) recognises as already visited —
/// rather than a fresh attrset per selection, an endless chain of new objects.
///
/// Recursion goes through binding cells, as a recursive `let` does: the
/// per-output cells exist before the values that mention them, then each is
/// published. The default output's value is built here; the others, and
/// every `outPath`/`drvPath`, stay lazy, so selecting an output computes
/// nothing. (Real-world dependence: lib.extendDerivation inherits
/// type/outputName through `drv.${outputName}`, so an eager compute there
/// would make a mere `.type` check evaluate the full env — observably strict
/// when an env attr throws, e.g. python packages disabled for the
/// interpreter.)
fn buildLazyDerivationValue(self: *VM, attrs_id: ObjectId) !Value {
    const output_names = try derivationOutputNames(self, attrs_id);
    defer output_names.deinit(self.allocator);
    const names = output_names.names;

    const cells = try self.allocator.alloc(Value, names.len);
    defer self.allocator.free(cells);
    for (cells) |*cell| cell.* = try vm_force.makeBindingCell(self);

    // `all` lists the outputs as declared (Nix maps over `outputs`).
    const all_items = try self.allocator.alloc(Value, output_names.all.len);
    defer self.allocator.free(all_items);
    for (output_names.all, all_items) |declared, *item| {
        item.* = cells[std.mem.indexOfScalar(InternId, names, declared).?];
    }
    const all = Value.list(try self.heap.addList(all_items));

    const root = try buildLazyValueForOutput(self, attrs_id, 0, names, cells, all);
    publishOutputCell(self, cells[0], root);
    if (names.len > 1) {
        const share = try OutputShare.make(self, attrs_id, cells, all);
        for (names[1..], cells[1..]) |name, cell| {
            const mangled = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ lazy_output_value_prefix, self.intern.get(name) });
            defer self.allocator.free(mangled);
            const args = [_]Value{ share, Value.string(try self.intern.intern(mangled)) };
            publishOutputCell(self, cell, try makeBuiltinThunk(self, .derivationLazyAttr, &args));
        }
    }
    return root;
}

fn publishOutputCell(self: *VM, cell: Value, value: Value) void {
    const thunk = self.heap.getThunkAssumeValid(cell.asObjectId());
    if (self.solo) thunk.publishCellBindingSolo(value) else thunk.publishCellBinding(value);
    self.heap.gcRecordEdge(cell.asObjectId(), value);
}

/// What a non-default output's value is built from, carried as the attrs
/// argument of its `derivationLazyAttr` thunk (never user-visible): the
/// derivation attrs, the per-output cells (in `derivationOutputNames.names`
/// order) and the `all` list.
const OutputShare = struct {
    fn make(self: *VM, attrs_id: ObjectId, cells: []const Value, all: Value) !Value {
        const entries = [_]heap_mod.AttrEntry{
            .{ .name = try self.intern.wellKnown(.drv_attrs), .value = Value.attrs(attrs_id) },
            .{ .name = try self.intern.wellKnown(.outputs), .value = Value.list(try self.heap.addList(cells)) },
            .{ .name = try self.intern.wellKnown(.all), .value = all },
        };
        return Value.attrs(try self.heap.addAttrs(&entries));
    }
};

/// Value of non-default output `output`, from its `OutputShare`.
fn buildSharedOutputValue(self: *VM, share_id: ObjectId, output: InternId) !Value {
    const attrs = try self.heap.getAttrValue(share_id, try self.intern.wellKnown(.drv_attrs));
    const cells_list = try self.heap.getAttrValue(share_id, try self.intern.wellKnown(.outputs));
    const all = try self.heap.getAttrValue(share_id, try self.intern.wellKnown(.all));
    const attrs_id = attrs.asObjectId();

    const output_names = try derivationOutputNames(self, attrs_id);
    defer output_names.deinit(self.allocator);
    const names = output_names.names;
    const index = std.mem.indexOfScalar(InternId, names, output) orelse return error.InvalidDerivationOutput;

    const cells = try self.allocator.alloc(Value, names.len);
    defer self.allocator.free(cells);
    const list_id = cells_list.asObjectId();
    for (cells, 0..) |*cell, i| cell.* = try self.heap.getListItem(list_id, i);
    return buildLazyValueForOutput(self, attrs_id, index, names, cells, all);
}

/// One output's lazy value: the derivation attrs (minus the synthetic
/// names), `type`/`outputName`/`drvAttrs`, lazy `drvPath`/`outPath`, every
/// output name bound to its shared cell, and the shared `all`.
fn buildLazyValueForOutput(
    self: *VM,
    attrs_id: ObjectId,
    selected_index: usize,
    names: []const InternId,
    cells: []const Value,
    all: Value,
) !Value {
    const selected = names[selected_index];
    const outputs = try self.allocator.alloc(derivation.ValueOutput, names.len);
    defer self.allocator.free(outputs);
    for (names, outputs) |output_name, *output| {
        output.* = .{ .name = output_name, .out_path = output_name };
    }

    const original_attrs = try self.heap.materializeAttrs(attrs_id);
    var entries: std.ArrayListUnmanaged(heap_mod.AttrEntry) = .empty;
    defer entries.deinit(self.allocator);
    // The attributes `derivation` adds carry CppNix's positions (see
    // `InternalPos`). The caller's own attributes do not keep theirs here:
    // resolving them through a layered argument set costs more than the
    // rare `unsafeGetAttrPos` on a derivation is worth.
    var positions: std.ArrayListUnmanaged(heap_mod.AttrPosEntry) = .empty;
    defer positions.deinit(self.allocator);

    for (original_attrs.names, original_attrs.values) |entry_name, entry_value| {
        if (derivation.isSyntheticName(self.intern, self.intern.get(entry_name), outputs)) continue;
        try entries.append(self.allocator, .{ .name = entry_name, .value = entry_value });
    }
    const internal = try InternalPos.init(self);

    try entries.append(self.allocator, .{
        .name = try self.intern.wellKnown(.type_),
        .value = Value.string(try self.intern.wellKnown(.derivation)),
    });
    try entries.append(self.allocator, .{
        .name = try self.intern.wellKnown(.output_name),
        .value = Value.string(selected),
    });
    try entries.append(self.allocator, .{
        .name = try self.intern.wellKnown(.drv_attrs),
        .value = Value.attrs(try self.heap.addAttrsView(original_attrs)),
    });
    try positions.appendSlice(self.allocator, &.{
        internal.at(try self.intern.wellKnown(.type_), .type_),
        internal.at(try self.intern.wellKnown(.output_name), .output_name),
        internal.at(try self.intern.wellKnown(.drv_attrs), .drv_attrs),
        internal.at(try self.intern.wellKnown(.drv_path), .drv_path),
        internal.at(try self.intern.wellKnown(.out_path), .out_path),
        internal.at(try self.intern.wellKnown(.all), .all),
    });
    for (names) |output_name| try positions.append(self.allocator, internal.at(output_name, .output));

    try appendLazyDerivationAttrId(self, &entries, attrs_id, try self.intern.wellKnown(.drv_path));
    if (selected_index != 0) {
        // Non-default output: `outPath` must resolve to the SELECTED output's
        // path. Route through the internal `\x00`-prefixed thunk name.
        const mangled = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{
            lazy_output_path_prefix, self.intern.get(selected),
        });
        defer self.allocator.free(mangled);
        const outpath_id = try self.intern.wellKnown(.out_path);
        const args = [_]Value{ Value.attrs(attrs_id), Value.string(try self.intern.intern(mangled)) };
        try entries.append(self.allocator, .{
            .name = outpath_id,
            .value = try makeBuiltinThunk(self, .derivationLazyAttr, &args),
        });
    } else {
        try appendLazyDerivationAttrId(self, &entries, attrs_id, try self.intern.wellKnown(.out_path));
    }
    for (names, cells) |output_name, cell| {
        try entries.append(self.allocator, .{ .name = output_name, .value = cell });
    }
    try entries.append(self.allocator, .{ .name = try self.intern.wellKnown(.all), .value = all });

    return Value.attrs(try self.heap.addAttrsWithPositions(entries.items, positions.items));
}

/// Where CppNix's `derivation` (its corelib `derivation-internal.nix`)
/// defines the attributes it adds, which `unsafeGetAttrPos` reports.
/// Lix answers null for these; fix follows CppNix.
const InternalPos = struct {
    file: InternId,

    const Attr = enum { all, drv_attrs, output, out_path, drv_path, type_, output_name };

    fn init(self: *VM) !InternalPos {
        return .{ .file = try self.intern.intern("/derivation-internal.nix") };
    }

    fn at(self: InternalPos, name: InternId, attr: Attr) heap_mod.AttrPosEntry {
        const line_col: [2]u32 = switch (attr) {
            .all => .{ 43, 7 }, // `all = map (x: x.value) outputsList;`
            .drv_attrs => .{ 44, 15 }, // `inherit drvAttrs;`
            .output => .{ 49, 5 }, // `value = commonAttrs // { ... };` (via listToAttrs)
            .out_path => .{ 50, 7 },
            .drv_path => .{ 51, 7 },
            .type_ => .{ 52, 7 },
            .output_name => .{ 53, 15 }, // `inherit outputName;`
        };
        return .{ .name = name, .pos = .{ .file = self.file, .line = line_col[0], .column = line_col[1] } };
    }
};

fn appendLazyDerivationAttrId(
    self: *VM,
    entries: *std.ArrayListUnmanaged(heap_mod.AttrEntry),
    attrs_id: ObjectId,
    name: InternId,
) !void {
    const args = [_]Value{ Value.attrs(attrs_id), Value.string(name) };
    try entries.append(self.allocator, .{
        .name = name,
        .value = try makeBuiltinThunk(self, .derivationLazyAttr, &args),
    });
}

fn derivationStructuredAttrs(self: *VM, attrs_id: ObjectId) !bool {
    const name = try self.intern.wellKnown(.structured_attrs);
    const value = self.heap.getAttrValue(attrs_id, name) catch |err| switch (err) {
        error.MissingAttribute => return false,
        else => return err,
    };
    const forced = try vm_force.forceValue(self, value);
    if (!forced.isBool()) return error.TypeError;
    return forced.asBool();
}

/// Validate a derivation `name` as a Nix store-path name: non-empty, at most
/// 211 chars, not `.`/`..`, and only `[A-Za-z0-9+._?=-]`.
/// The name must be valid in the store, and so must its `.drv` file's
/// (`<name>.drv`, so at most 207 bytes). Nix only lets text-hashed
/// derivations, which fix doesn't support, have a name ending in `.drv`.
fn validateDerivationName(self: *VM, name: []const u8) !void {
    var drv_name_buf: [256]u8 = undefined;
    const drv_name = std.fmt.bufPrint(&drv_name_buf, "{s}.drv", .{name}) catch "";
    const message = if (!derivation.store_name.isValid(name) or !derivation.store_name.isValid(drv_name))
        try std.fmt.allocPrint(self.allocator, "invalid derivation name '{s}'", .{name})
    else if (std.mem.endsWith(u8, name, ".drv"))
        try std.fmt.allocPrint(self.allocator, "derivation names are allowed to end in '.drv' only if they produce a single derivation file", .{})
    else
        return;
    defer self.allocator.free(message);
    try vm_trace.setErrorMessage(self, message);
    return error.InvalidDerivationName;
}

fn buildForcedDerivationValue(self: *VM, attrs_id: ObjectId, mode: DerivationMode) !Value {
    // GC: `attrs_id` is a bare id held across the whole (force-heavy) build.
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, Value.attrs(attrs_id));

    var header = try readDerivationHeader(self, attrs_id);
    defer header.deinit(self.allocator);

    var observation = self.observer.begin(&compute_derivation_observation, .{
        .subject = .{ .text = header.name },
    });
    defer observation.cancel();

    var artifact = try computeDerivationArtifact(self, attrs_id, header);
    defer artifact.deinit(self);
    try recordDerivationArtifact(self, &artifact);
    const value = try buildDerivationResult(self, attrs_id, mode, header, &artifact.normalized, artifact.computed.drv_path);

    observation.finish(.{
        .details = .{
            .subject = .{ .text = header.name },
            .destination = .{ .path = artifact.computed.drv_path },
        },
        .metrics = &.{.{
            .name = "outputs",
            .value = .{ .unsigned = header.outputs.names.len },
            .unit = .items,
        }},
    });
    return value;
}

const DerivationHeader = struct {
    name: []const u8,
    /// The outputs as declared, which name the derivation value's
    /// attributes.
    outputs: DerivationOutputNames,
    /// The `.drv`'s outputs (see `drvOutputNames`).
    drv_outputs: []InternId,

    fn deinit(self: *DerivationHeader, allocator: std.mem.Allocator) void {
        self.outputs.deinit(allocator);
        allocator.free(self.drv_outputs);
    }
};

fn readDerivationHeader(self: *VM, attrs_id: ObjectId) !DerivationHeader {
    const name_id = try self.intern.wellKnown(.name);
    const name_value = try vm_force.forceValue(self, try self.heap.getAttrValue(attrs_id, name_id));
    if (!isPlainString(name_value)) return error.TypeError;
    try vm_strings.rejectContext(self, name_value);
    const drv_name_id = try strings.stringNameId(self, name_value);
    const drv_name = self.intern.get(drv_name_id);
    try validateDerivationName(self, drv_name);

    const outputs = try derivationOutputNames(self, attrs_id);
    errdefer outputs.deinit(self.allocator);
    return .{
        .name = drv_name,
        .outputs = outputs,
        .drv_outputs = try drvOutputNames(self, attrs_id, drv_name, outputs),
    };
}

const DerivationArtifact = struct {
    normalized: NormalizedDerivation,
    computed: derivation.ComputedPaths,
    aterm_owned: bool = true,

    fn deinit(self: *DerivationArtifact, vm: *VM) void {
        self.normalized.deinit(vm.allocator);
        vm.allocator.free(self.computed.drv_path);
        self.computed.hash_modulo.deinit(vm.allocator);
        vm.allocator.free(self.computed.drv_text_references);
        if (self.aterm_owned) vm.realization.allocator.free(self.computed.drv_aterm);
    }
};

fn computeDerivationArtifact(self: *VM, attrs_id: ObjectId, header: DerivationHeader) !DerivationArtifact {
    const t_norm = prof.start(.drv_normalize);
    var normalized = normalizeDerivation(self, attrs_id, header.name, header.outputs, header.drv_outputs) catch |err| {
        prof.end(.drv_normalize, t_norm);
        return err;
    };
    prof.end(.drv_normalize, t_norm);
    errdefer normalized.deinit(self.allocator);

    const t_comp = prof.start(.drv_compute);
    const computed = normalized.drv.computePathsWithPayloadAllocator(
        self.allocator,
        self.realization.allocator,
        self.realization.resolver(),
    ) catch |err| {
        prof.end(.drv_compute, t_comp);
        return err;
    };
    prof.end(.drv_compute, t_comp);
    return .{ .normalized = normalized, .computed = computed };
}

fn recordDerivationArtifact(self: *VM, artifact: *DerivationArtifact) !void {
    const computed = artifact.computed;
    try self.realization.record(computed.drv_path, computed.hash_modulo.view(), artifact.normalized.drv.outputs);
    try self.realization.recordDebug(&artifact.normalized.drv, computed);
    // Render the ATerm exactly once and transfer that allocation to the store's
    // recipe graph. `recordOwnedTextRecipe` only records an in-memory recipe;
    // the `.drv` is written to the store on demand (see `ensureClosure`), and
    // the `.store` progress span is reported there, at the actual write — not
    // here, where every instantiated derivation (demanded or not) passes.
    // recordOwnedTextRecipe consumes drv_aterm on success and error.
    artifact.aterm_owned = false;
    try self.realization.recordOwnedTextRecipe(
        computed.drv_path,
        computed.drv_aterm,
        computed.drv_text_references,
    );

    // Read-write eval is the one eager mode: legacy nix-instantiate promises
    // that every derivation demanded during evaluation is instantiated even
    // though the command still prints the evaluated value. Normal
    // instantiate/build stay terminal-closure-driven to avoid materializing
    // speculative or unrelated derivations.
    if (self.realization.eagerEvaluationWritesEnabled())
        try self.realization.ensureClosure(computed.drv_path);
}

fn buildDerivationResult(
    self: *VM,
    attrs_id: ObjectId,
    mode: DerivationMode,
    header: DerivationHeader,
    normalized: *const NormalizedDerivation,
    drv_path: []const u8,
) !Value {
    // Instantiation deliberately does NOT build the derivation. Instantiating
    // a derivation only means it was evaluated — not that its output is needed.
    // Building is reserved for
    // exactly what a stock `nix build` realizes: the requested output's closure
    // (the final authoritative `buildPaths`) plus any output demanded mid-eval via
    // IFD (`demandPathArg`). Eagerly building every instantiated `.drv` here also
    // built derivations OUTSIDE the output closure, and nondeterministically so —
    // which instantiation won the demand-vs-speculation race decided the set —
    // burning builder time for no output.

    // `derivationStrict` has the `.drv`'s outputs; `derivation` the declared
    // ones, each of which must be one of those.
    const names = switch (mode) {
        .lazy => header.outputs.names,
        .strict => header.drv_outputs,
    };
    const outputs = try self.allocator.alloc(derivation.ValueOutput, names.len);
    defer self.allocator.free(outputs);
    for (names, outputs) |output_name, *output| {
        const path = normalized.outputPath(self.intern.get(output_name)) orelse {
            // Nix's `derivation.nix` gives it an attribute anyway, whose
            // `outPath` (`getAttr name strict`) fails when it's used.
            const thunk_name = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ missing_output_prefix, self.intern.get(output_name) });
            defer self.allocator.free(thunk_name);
            const args = [_]Value{ Value.attrs(attrs_id), Value.string(try self.intern.intern(thunk_name)) };
            const missing = try makeBuiltinThunk(self, .derivationLazyAttr, &args);
            vm_force.rootKeep(self, missing);
            output.* = .{ .name = output_name, .out_path = output_name, .missing = missing };
            continue;
        };
        output.* = .{
            .name = output_name,
            .out_path = try self.intern.intern(path),
        };
    }

    const spec: derivation.ValueSpec = .{
        .drv_path = try self.intern.intern(drv_path),
        .default_output = names[0],
        .outputs = outputs,
        .original_attrs = try self.heap.materializeAttrs(attrs_id),
        .declared = if (mode == .lazy) header.outputs.all else &.{},
    };
    const t_bv = prof.start(.drv_build_value);
    defer prof.end(.drv_build_value, t_bv);
    const value = try switch (mode) {
        .lazy => derivation.buildValue(self.allocator, self.intern, self.heap, spec),
        .strict => derivation.buildStrictValue(self.allocator, self.intern, self.heap, spec),
    };
    return value;
}

const NormalizedDerivation = struct {
    drv: derivation.Drv,
    owned_strings: std.ArrayListUnmanaged([]u8),
    owned_output_lists: std.ArrayListUnmanaged([]const []const u8),

    fn deinit(self: *NormalizedDerivation, allocator: std.mem.Allocator) void {
        for (self.drv.outputs) |output| {
            if (output.path.len != 0) allocator.free(output.path);
        }
        allocator.free(self.drv.outputs);
        allocator.free(self.drv.args);
        allocator.free(self.drv.env);
        allocator.free(self.drv.input_drvs);
        allocator.free(self.drv.input_srcs);
        for (self.owned_output_lists.items) |list| allocator.free(list);
        self.owned_output_lists.deinit(allocator);
        for (self.owned_strings.items) |string| allocator.free(string);
        self.owned_strings.deinit(allocator);
    }

    fn outputPath(self: *const NormalizedDerivation, name: []const u8) ?[]const u8 {
        for (self.drv.outputs) |output| {
            if (std.mem.eql(u8, output.name, name)) return output.path;
        }
        return null;
    }
};

fn normalizeDerivation(self: *VM, attrs_id: ObjectId, drv_name: []const u8, output_names: DerivationOutputNames, drv_outputs: []const InternId) !NormalizedDerivation {
    var owned_strings: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (owned_strings.items) |string| self.allocator.free(string);
        owned_strings.deinit(self.allocator);
    }
    var owned_output_lists: std.ArrayListUnmanaged([]const []const u8) = .empty;
    errdefer {
        for (owned_output_lists.items) |list| self.allocator.free(list);
        owned_output_lists.deinit(self.allocator);
    }
    // Interned text (`intern.get`) is stable for the evaluator's lifetime
    // (append-only StableSegments), and everything downstream that needs a
    // build's strings beyond the build itself (`RealizationStore.record`,
    // `recordDebug`) clones its own copies. So strings that are already
    // interned — the name, output/attr names, whole env values with no
    // rewritten context — are used as-is instead of being duped into
    // `owned_strings`; the dupes were pure alloc+memcpy waste on the
    // (serial) normalize path. Only freshly-assembled strings are owned.
    const drv_name_owned = drv_name;

    const outputs = try self.allocator.alloc(derivation.DrvOutput, drv_outputs.len);
    errdefer self.allocator.free(outputs);
    for (drv_outputs, outputs) |name, *output| {
        output.* = .{ .name = self.intern.get(name) };
    }

    try applyFixedOutputAttrs(self, attrs_id, outputs, &owned_strings);

    var inputs = DerivationInputs{};
    defer inputs.deinit(self.allocator);

    const args = try derivationArgs(self, attrs_id, &inputs, &owned_strings);
    errdefer self.allocator.free(args);
    const system = try requiredDerivationStringId(self, attrs_id, try self.intern.wellKnown(.system), &inputs, &owned_strings);
    const builder = try requiredDerivationStringId(self, attrs_id, try self.intern.wellKnown(.builder), &inputs, &owned_strings);
    const structured = try derivationStructuredAttrs(self, attrs_id);
    const ignore_nulls = try derivationIgnoreNulls(self, attrs_id);

    var env: std.ArrayListUnmanaged(derivation.EnvVar) = .empty;
    errdefer env.deinit(self.allocator);
    const original_attrs = try self.heap.materializeAttrs(attrs_id);
    if (structured) {
        // Nix reserves `__json` for the serialized structured attrs, so a
        // user-supplied one would be silently overwritten; reject it instead.
        if (try self.heap.getAttrValueOpt(attrs_id, try self.intern.intern("__json")) != null) {
            try vm_trace.setErrorMessage(self, "a `__json` attribute cannot be passed to builtins.derivationStrict when structured attributes are enabled");
            return error.InvalidDerivation;
        }
        const json = try structuredAttrsJson(self, attrs_id, original_attrs.values, output_names.explicit, ignore_nulls, &inputs, &owned_strings);
        try owned_strings.append(self.allocator, json);
        try env.append(self.allocator, .{ .name = "__json", .value = json });
    } else {
        // Coercion-shaped fan-out before the sequential walk: evaluates both
        // top-level env thunks AND nested derivation lists (buildInputs,
        // nativeBuildInputs, etc.) in parallel across workers.
        vm_force.forceAttrsCoerceAccelerate(self, attrs_id, original_attrs.values);
        const args_id = try self.intern.wellKnown(.args);
        const ignore_nulls_id = try self.intern.wellKnown(.ignore_nulls);
        const outputs_id = try self.intern.wellKnown(.outputs);
        const json_id = try self.intern.wellKnown(.json);
        for (original_attrs.names, original_attrs.values) |entry_name_id, entry_value| {
            if (entry_name_id == args_id or entry_name_id == ignore_nulls_id) continue;
            if (ignore_nulls and (try vm_force.forceValue(self, entry_value)).isNull()) continue;
            if (std.mem.indexOfScalar(InternId, drv_outputs, entry_name_id) != null) continue;
            if (entry_name_id == outputs_id) {
                if (output_names.explicit) {
                    const joined = try joinedOutputNames(self, output_names.all);
                    try owned_strings.append(self.allocator, joined);
                    try env.append(self.allocator, .{ .name = "outputs", .value = joined });
                }
                continue;
            }
            const text = try derivationAttrString(self, entry_value, &inputs, &owned_strings);
            // A user-provided `__json` is the pre-serialized structured-attrs
            // payload — it must be valid JSON, else the derivation is rejected.
            if (entry_name_id == json_id and !(std.json.validate(self.allocator, text) catch false)) {
                try vm_trace.setErrorMessage(self, "cannot process __json: not valid JSON");
                return error.InvalidDerivation;
            }
            try env.append(self.allocator, .{ .name = self.intern.get(entry_name_id), .value = text });
        }
    }
    for (outputs) |output| {
        try env.append(self.allocator, .{ .name = output.name, .value = "" });
    }

    const input_drvs = try inputs.input_drvs.toOwnedSlice(self.allocator);
    errdefer self.allocator.free(input_drvs);
    const input_srcs = try inputs.input_srcs.toOwnedSlice(self.allocator);
    errdefer self.allocator.free(input_srcs);
    owned_output_lists = inputs.owned_output_lists;
    inputs.owned_output_lists = .empty;

    return .{
        .drv = .{
            .name = drv_name_owned,
            .outputs = outputs,
            .input_drvs = input_drvs,
            .input_srcs = input_srcs,
            .system = system,
            .builder = builder,
            .args = args,
            .env = try env.toOwnedSlice(self.allocator),
        },
        .owned_strings = owned_strings,
        .owned_output_lists = owned_output_lists,
    };
}

fn applyFixedOutputAttrs(
    self: *VM,
    attrs_id: ObjectId,
    outputs: []derivation.DrvOutput,
    owned_strings: *std.ArrayListUnmanaged([]u8),
) !void {
    // Nix checks `outputHashMode` even without an `outputHash`.
    const recursive = try fixedOutputRecursive(self, attrs_id);
    const hash_value = self.heap.getAttrValue(attrs_id, try self.intern.wellKnown(.output_hash)) catch |err| switch (err) {
        error.MissingAttribute => return,
        else => return err,
    };
    if (outputs.len != 1 or !std.mem.eql(u8, outputs[0].name, "out")) {
        try vm_trace.setErrorMessage(self, "multiple outputs are not supported in fixed-output derivations");
        return error.InvalidDerivationOutput;
    }
    const hash_forced = try vm_force.forceValue(self, hash_value);
    if (!isPlainString(hash_forced)) return error.TypeError;
    const hash_text = try vm_strings.stringBytes(self, hash_forced);
    const digest = try fixedOutputHash(self, hash_text, try fixedOutputHashAlgorithm(self, attrs_id));
    const hash_hex = try nix_hash.format(self.allocator, digest, .base16);
    errdefer self.allocator.free(hash_hex);
    try owned_strings.append(self.allocator, hash_hex);
    const algo = @tagName(digest.algorithm);
    const hash_algo = if (recursive) blk: {
        const text = try std.fmt.allocPrint(self.allocator, "r:{s}", .{algo});
        errdefer self.allocator.free(text);
        try owned_strings.append(self.allocator, text);
        break :blk text;
    } else algo;
    outputs[0].hash_algo = hash_algo;
    outputs[0].hash = hash_hex;
}

/// Whether `outputHashMode` asks for a NAR hash. Nix's names: `recursive`
/// is the old name of `nar`.
fn fixedOutputRecursive(self: *VM, attrs_id: ObjectId) !bool {
    const mode_value = (try self.heap.getAttrValueOpt(attrs_id, try self.intern.wellKnown(.output_hash_mode))) orelse return false;
    const forced = try vm_force.forceValue(self, mode_value);
    if (!isPlainString(forced)) return error.TypeError;
    const mode = try vm_strings.stringBytes(self, forced);
    if (std.mem.eql(u8, mode, "flat")) return false;
    if (std.mem.eql(u8, mode, "recursive") or std.mem.eql(u8, mode, "nar")) return true;
    const message = try std.fmt.allocPrint(self.allocator, "invalid value '{s}' for 'outputHashMode' attribute", .{mode});
    defer self.allocator.free(message);
    try vm_trace.setErrorMessage(self, message);
    return error.InvalidHashMode;
}

/// Nix's `newHashAllowEmpty`: an empty hash is all zeros, with a warning.
fn fixedOutputHash(self: *VM, text: []const u8, algorithm: ?nix_hash.Algorithm) !nix_hash.Digest {
    if (text.len == 0) {
        const algo = algorithm orelse return hashError(self, "empty hash requires explicit hash algorithm", .{});
        const digest: nix_hash.Digest = .{ .algorithm = algo, .bytes = @splat(0) };
        const sri = try nix_hash.format(self.allocator, digest, .sri);
        defer self.allocator.free(sri);
        const message = try std.fmt.allocPrint(self.allocator, "found empty hash, assuming '{s}'", .{sri});
        defer self.allocator.free(message);
        try errors.emitLanguageEffect(self, .warning, message);
        return digest;
    }
    return nix_hash.parseAny(text, algorithm) catch |err| switch (err) {
        error.UnknownHashAlgorithm => hashError(self, "unknown hash algorithm in '{s}', expect 'blake3', 'md5', 'sha1', 'sha256', or 'sha512'", .{text}),
        error.HashAlgorithmMismatch => hashError(self, "hash '{s}' should have type '{s}'", .{ text, @tagName(algorithm.?) }),
        error.MissingHashAlgorithm => hashError(self, "hash '{s}' does not include a type, nor is the type otherwise known from context", .{text}),
        error.InvalidHash => hashError(self, "invalid hash '{s}'", .{text}),
    };
}

fn hashError(self: *VM, comptime fmt: []const u8, args: anytype) anyerror {
    const message = try std.fmt.allocPrint(self.allocator, fmt, args);
    defer self.allocator.free(message);
    try vm_trace.setErrorMessage(self, message);
    return error.InvalidHash;
}

/// `outputHashAlgo`, which Nix reads with `parseHashAlgoOpt`: a name it
/// doesn't know counts as no algorithm at all.
fn fixedOutputHashAlgorithm(self: *VM, attrs_id: ObjectId) !?nix_hash.Algorithm {
    const algo_value = (try self.heap.getAttrValueOpt(attrs_id, try self.intern.wellKnown(.output_hash_algo))) orelse return null;
    const forced_algo = try vm_force.forceValue(self, algo_value);
    if (forced_algo.isNull()) return null;
    if (!isPlainString(forced_algo)) return error.TypeError;
    const name = try vm_strings.stringBytes(self, forced_algo);
    if (std.mem.eql(u8, name, "blake3")) return hashError(self, "experimental Nix feature 'blake3-hashes' is disabled", .{});
    return std.meta.stringToEnum(nix_hash.Algorithm, name);
}

fn derivationIgnoreNulls(self: *VM, attrs_id: ObjectId) !bool {
    const value = self.heap.getAttrValue(attrs_id, try self.intern.wellKnown(.ignore_nulls)) catch |err| switch (err) {
        error.MissingAttribute => return false,
        else => return err,
    };
    const forced = try vm_force.forceValue(self, value);
    if (!forced.isBool()) return error.TypeError;
    return forced.asBool();
}

fn derivationArgs(
    self: *VM,
    attrs_id: ObjectId,
    inputs: *DerivationInputs,
    owned_strings: *std.ArrayListUnmanaged([]u8),
) ![]const []const u8 {
    const args_value = self.heap.getAttrValue(attrs_id, try self.intern.wellKnown(.args)) catch |err| switch (err) {
        error.MissingAttribute => return self.allocator.alloc([]const u8, 0),
        else => return err,
    };
    const list = try vm_force.forceValue(self, args_value);
    if (!list.isList()) return error.TypeError;
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, list);
    const list_id = list.asObjectId();
    const items = try self.heap.getList(list_id);
    vm_force.forceListCoerceAccelerate(self, list_id, items);
    const args = try self.allocator.alloc([]const u8, items.len);
    errdefer self.allocator.free(args);
    for (args, items) |*arg, item| arg.* = try derivationAttrString(self, item, inputs, owned_strings);
    return args;
}

/// `builder` or `system`: missing and empty are the same to Nix.
fn requiredDerivationStringId(
    self: *VM,
    attrs_id: ObjectId,
    name_id: InternId,
    inputs: *DerivationInputs,
    owned_strings: *std.ArrayListUnmanaged([]u8),
) ![]const u8 {
    const text = if (try self.heap.getAttrValueOpt(attrs_id, name_id)) |value|
        try derivationAttrString(self, value, inputs, owned_strings)
    else
        "";
    if (text.len != 0) return text;
    const message = try std.fmt.allocPrint(self.allocator, "required attribute '{s}' missing", .{self.intern.get(name_id)});
    defer self.allocator.free(message);
    try vm_trace.setErrorMessage(self, message);
    return error.MissingAttribute;
}

fn derivationAttrString(
    self: *VM,
    value: Value,
    inputs: *DerivationInputs,
    owned_strings: *std.ArrayListUnmanaged([]u8),
) ![]const u8 {
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, value);
    const string_value = try coerceDerivationStringValue(self, value);
    vm_force.rootKeep(self, string_value);
    return normalizeDerivationString(self, string_value, inputs, owned_strings);
}

fn joinedOutputNames(self: *VM, names: []const InternId) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(self.allocator);
    for (names, 0..) |name, index| {
        if (index != 0) try out.append(self.allocator, ' ');
        try out.appendSlice(self.allocator, self.intern.get(name));
    }
    return out.toOwnedSlice(self.allocator);
}

fn structuredAttrsJson(
    self: *VM,
    attrs_id: ObjectId,
    raw_values: []const Value,
    explicit_outputs: bool,
    ignore_nulls: bool,
    inputs: *DerivationInputs,
    owned_strings: *std.ArrayListUnmanaged([]u8),
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(self.allocator);
    var seen: std.ArrayListUnmanaged(SeenJsonObject) = .empty;
    defer seen.deinit(self.allocator);

    vm_force.forceAttrsCoerceAccelerate(self, attrs_id, raw_values);
    const structured_id = try self.intern.wellKnown(.structured_attrs);
    const ignore_nulls_id = try self.intern.wellKnown(.ignore_nulls);
    const args_id = try self.intern.wellKnown(.args);
    const outputs_id = try self.intern.wellKnown(.outputs);

    var first = true;
    try out.append(self.allocator, '{');
    const entries = try sortedAttrEntries(self, Value.attrs(attrs_id));
    defer self.allocator.free(entries);
    for (entries) |entry| {
        if (entry.name == structured_id or entry.name == ignore_nulls_id or entry.name == args_id) continue;
        if (entry.name == outputs_id and !explicit_outputs) continue;
        if (ignore_nulls and (try vm_force.forceValue(self, entry.value)).isNull()) continue;
        if (!first) try out.append(self.allocator, ',');
        first = false;
        try shared.appendJsonString(self.allocator, &out, self.intern.get(entry.name));
        try out.append(self.allocator, ':');
        try appendStructuredJsonValue(self, &out, entry.value, inputs, owned_strings, &seen);
    }
    try out.append(self.allocator, '}');
    return out.toOwnedSlice(self.allocator);
}

fn appendStructuredJsonValue(
    self: *VM,
    out: *std.ArrayListUnmanaged(u8),
    value: Value,
    inputs: *DerivationInputs,
    owned_strings: *std.ArrayListUnmanaged([]u8),
    seen: *std.ArrayListUnmanaged(SeenJsonObject),
) !void {
    const forced = try vm_force.forceValue(self, value);
    switch (forced.kind()) {
        .null => try out.appendSlice(self.allocator, "null"),
        .bool_false => try out.appendSlice(self.allocator, "false"),
        .bool_true => try out.appendSlice(self.allocator, "true"),
        .int => {
            var ibuf: [24]u8 = undefined;
            try out.appendSlice(self.allocator, std.fmt.bufPrint(&ibuf, "{}", .{forced.asInt()}) catch unreachable);
        },
        .boxed_int => {
            var ibuf: [24]u8 = undefined;
            try out.appendSlice(self.allocator, std.fmt.bufPrint(&ibuf, "{}", .{try self.heap.getBoxedInt(forced.asObjectId())}) catch unreachable);
        },
        .float => {
            var fbuf: [shared.json_float_buffer_size]u8 = undefined;
            try out.appendSlice(self.allocator, shared.jsonFloatText(&fbuf, forced.asFloat()));
        },
        .string, .path, .string_context, .heap_string => {
            try appendStructuredJsonStringValue(self, out, forced, inputs, owned_strings);
        },
        .list => {
            const list_id = forced.asObjectId();
            if (!try shared.enterJsonObject(self, .list, list_id, seen)) return error.RecursiveThunk;
            defer _ = seen.pop();

            const gc_roots = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, gc_roots);
            vm_force.rootKeep(self, forced);

            const items = try self.heap.getList(list_id);
            vm_force.forceListCoerceAccelerate(self, list_id, items);
            try out.append(self.allocator, '[');
            for (items, 0..) |item, index| {
                if (index != 0) try out.append(self.allocator, ',');
                try appendStructuredJsonValue(self, out, item, inputs, owned_strings, seen);
            }
            try out.append(self.allocator, ']');
        },
        .attrs => {
            const peeled = try peelToStringOutPath(self, forced);
            const gc_roots = vm_force.rootsBegin(self);
            defer vm_force.rootsEnd(self, gc_roots);
            vm_force.rootKeep(self, peeled.value);
            if (!peeled.value.isAttrs()) {
                // A path from `__toString` stays a plain path string, not a
                // store path (Nix's quirk).
                if (peeled.through_to_string and peeled.value.isPath()) {
                    return shared.appendJsonString(self.allocator, out, self.intern.get(peeled.value.asInternId()));
                }
                return appendStructuredJsonValue(self, out, peeled.value, inputs, owned_strings, seen);
            }

            const attrs_id = peeled.value.asObjectId();
            if (!try shared.enterJsonObject(self, .attrs, attrs_id, seen)) return error.RecursiveThunk;
            defer _ = seen.pop();

            const view = try self.heap.materializeAttrs(attrs_id);
            vm_force.forceAttrsCoerceAccelerate(self, attrs_id, view.values);

            try out.append(self.allocator, '{');
            const entries = try sortedAttrEntries(self, peeled.value);
            defer self.allocator.free(entries);
            for (entries, 0..) |entry, index| {
                if (index != 0) try out.append(self.allocator, ',');
                try shared.appendJsonString(self.allocator, out, self.intern.get(entry.name));
                try out.append(self.allocator, ':');
                try appendStructuredJsonValue(self, out, entry.value, inputs, owned_strings, seen);
            }
            try out.append(self.allocator, '}');
        },
        .closure, .builtin, .builtin_closure, .partial_app => return error.TypeError,
        .thunk => unreachable,
    }
}

fn appendStructuredJsonStringValue(
    self: *VM,
    out: *std.ArrayListUnmanaged(u8),
    value: Value,
    inputs: *DerivationInputs,
    owned_strings: *std.ArrayListUnmanaged([]u8),
) !void {
    const string_value = try coerceDerivationStringValue(self, value);
    const text = try normalizeDerivationString(self, string_value, inputs, owned_strings);
    try shared.appendJsonString(self.allocator, out, text);
}

const DerivationInputs = struct {
    input_drvs: std.ArrayListUnmanaged(derivation.DrvInput) = .empty,
    input_srcs: std.ArrayListUnmanaged([]const u8) = .empty,
    owned_output_lists: std.ArrayListUnmanaged([]const []const u8) = .empty,

    fn deinit(self: *DerivationInputs, allocator: std.mem.Allocator) void {
        self.input_drvs.deinit(allocator);
        self.input_srcs.deinit(allocator);
        for (self.owned_output_lists.items) |list| allocator.free(list);
        self.owned_output_lists.deinit(allocator);
    }
};

fn normalizeDerivationString(
    self: *VM,
    value: Value,
    inputs: *DerivationInputs,
    owned_strings: *std.ArrayListUnmanaged([]u8),
) ![]const u8 {
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, value); // held across contextOutputs forces (below)
    const text = try vm_strings.stringBytes(self, value);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(self.allocator);
    var cursor: usize = 0;

    const ctx_view = try contextEntriesForValue(self, value);
    for (ctx_view.names, ctx_view.values) |entry_name, entry_value| {
        const path = self.intern.get(entry_name);
        if (std.mem.endsWith(u8, path, ".drv")) {
            // Marker-aware: `unsafeDiscardOutputDependency` leaves a plain
            // `path` marker on a `.drv`-named entry — that contributes the
            // drv FILE as an input source only, NOT an output dependency
            // (Nix parity; nixpkgs' cabalSdist tests grep drvPaths for
            // exactly this). Any output/allOutputs marker — or an unknown
            // marker shape, conservatively — keeps the input-drv edge.
            const marker = try vm_force.forceValue(self, entry_value);
            if (!marker.isAttrs()) return error.TypeError;
            const marker_id = marker.asObjectId();
            const has_path_marker = try contextMarkerHasAttr(self, marker_id, "path");
            const pure_path_marker = has_path_marker and
                !(try contextMarkerHasAttr(self, marker_id, "allOutputs")) and
                !(try contextMarkerHasAttr(self, marker_id, "outputs"));
            if (!pure_path_marker) {
                // `path` is interned — stable, no dupe (see normalizeDerivation).
                const outputs = try contextOutputs(self, path, entry_value);
                errdefer self.allocator.free(outputs);
                try inputs.owned_output_lists.append(self.allocator, outputs);
                try appendInputDrv(self, inputs, path, outputs);
            }
            if (has_path_marker or std.mem.indexOf(u8, text, path) != null)
                try appendInputSrc(self, inputs, path);
        } else {
            const store_path = try sourceStorePathForContext(self, path, owned_strings);
            try appendInputSrc(self, inputs, store_path);
            while (std.mem.indexOf(u8, text[cursor..], path)) |relative_index| {
                const index = cursor + relative_index;
                try out.appendSlice(self.allocator, text[cursor..index]);
                try out.appendSlice(self.allocator, store_path);
                cursor = index + path.len;
            }
        }
    }
    // No source-path rewrites — the text itself is the normalized string.
    // INTERNED text (plain strings, paths, context-string text) is stable
    // for the evaluator's lifetime, so skipping the dupe is safe and avoids
    // an alloc+memcpy per env value (build scripts run to KBs). A HEAP
    // string's bytes live only as long as the owning object — and here the
    // owner is often a fresh, otherwise-unreachable coercion result that
    // the caller unroots on return while the env walk keeps forcing (GC
    // safepoints): returning the borrow made later collections free and
    // re-hand the bytes under the slice, silently corrupting drv env text
    // (wrong drvPaths under tight budgets / FIX_GC_STEP_MB). Dupe those.
    if (out.items.len == 0) {
        if (!value.isHeapString()) return text;
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        try owned_strings.append(self.allocator, copy);
        return copy;
    }
    try out.appendSlice(self.allocator, text[cursor..]);
    const normalized = try out.toOwnedSlice(self.allocator);
    errdefer self.allocator.free(normalized);
    try owned_strings.append(self.allocator, normalized);
    return normalized;
}

fn sourceStorePathForContext(self: *VM, path: []const u8, owned_strings: *std.ArrayListUnmanaged([]u8)) ![]const u8 {
    const store_path = try source_paths.storePathForSource(self.allocator, self.realization, self.files, path);
    errdefer self.allocator.free(store_path);
    try owned_strings.append(self.allocator, store_path);
    return store_path;
}

fn contextMarkerHasAttr(self: *VM, marker_id: ObjectId, name: []const u8) !bool {
    _ = self.heap.getAttrValue(marker_id, try self.intern.intern(name)) catch |err| switch (err) {
        error.MissingAttribute => return false,
        else => return err,
    };
    return true;
}

fn contextOutputs(
    self: *VM,
    path: []const u8,
    value: Value,
) ![]const []const u8 {
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    const attrs = try vm_force.forceValue(self, value);
    if (!attrs.isAttrs()) return error.TypeError;
    vm_force.rootKeep(self, attrs); // held across the outputs forces
    if (self.heap.getAttrValue(attrs.asObjectId(), try self.intern.intern("allOutputs"))) |all_outputs_value| {
        const all_outputs = try vm_force.forceValue(self, all_outputs_value);
        if (!all_outputs.isBool()) return error.TypeError;
        if (all_outputs.asBool()) {
            const known = self.realization.outputNames(path) orelse return error.UnknownInputDerivation;
            const outputs = try self.allocator.alloc([]const u8, known.len);
            errdefer self.allocator.free(outputs);
            // `RealizationStore.record` clones output names into store-owned
            // storage that outlives the build — no per-name dupe needed.
            @memcpy(outputs, known);
            return outputs;
        }
    } else |err| switch (err) {
        error.MissingAttribute => {},
        else => return err,
    }
    if (self.heap.getAttrValue(attrs.asObjectId(), try self.intern.intern("outputs"))) |outputs_value| {
        const list = try vm_force.forceValue(self, outputs_value);
        if (!list.isList()) return error.TypeError;
        const list_id = list.asObjectId();
        const items = try self.heap.getList(list_id);
        const outputs = try self.allocator.alloc([]const u8, items.len);
        errdefer self.allocator.free(outputs);
        for (outputs, 0..) |*output, i| {
            const item_value = try vm_force.forceValue(self, try self.heap.getListItem(list_id, i));
            if (!isPlainString(item_value)) return error.TypeError;
            // Interned — stable, no dupe (see normalizeDerivation).
            output.* = try vm_strings.stringBytes(self, item_value);
        }
        return outputs;
    } else |err| switch (err) {
        error.MissingAttribute => {},
        else => return err,
    }
    const fallback = try self.allocator.alloc([]const u8, 1);
    fallback[0] = "out"; // static literal — no dupe
    return fallback;
}

fn appendInputDrv(self: *VM, inputs: *DerivationInputs, path: []const u8, outputs: []const []const u8) !void {
    for (inputs.input_drvs.items) |*input| {
        if (std.mem.eql(u8, input.path, path)) {
            input.outputs = try unionOutputNames(self, inputs, input.outputs, outputs);
            return;
        }
    }
    try inputs.input_drvs.append(self.allocator, .{ .path = path, .outputs = outputs });
}

fn unionOutputNames(self: *VM, inputs: *DerivationInputs, a: []const []const u8, b: []const []const u8) ![]const []const u8 {
    var merged: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer merged.deinit(self.allocator);
    for (a) |name| try appendUniqueOutputName(self, &merged, name);
    for (b) |name| try appendUniqueOutputName(self, &merged, name);
    const list = try merged.toOwnedSlice(self.allocator);
    errdefer self.allocator.free(list);
    try inputs.owned_output_lists.append(self.allocator, list);
    return list;
}

fn appendUniqueOutputName(self: *VM, outputs: *std.ArrayListUnmanaged([]const u8), name: []const u8) !void {
    for (outputs.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    try outputs.append(self.allocator, name);
}

fn appendInputSrc(self: *VM, inputs: *DerivationInputs, path: []const u8) !void {
    for (inputs.input_srcs.items) |src| {
        if (std.mem.eql(u8, src, path)) return;
    }
    try inputs.input_srcs.append(self.allocator, path);
}

const DerivationOutputNames = struct {
    /// The declared outputs without duplicates: the derivation value's
    /// attributes (`derivation.nix` makes them with `listToAttrs`, where the
    /// first of two equal names wins).
    names: []InternId,
    /// The declared outputs as given, which the `.drv` has (see
    /// `drvOutputNames`).
    all: []InternId,
    explicit: bool,
    buffer: []InternId,

    fn deinit(self: DerivationOutputNames, allocator: std.mem.Allocator) void {
        allocator.free(self.buffer);
    }
};

fn derivationOutputNames(self: *VM, attrs_id: ObjectId) !DerivationOutputNames {
    const outputs_id = try self.intern.intern("outputs");
    const outputs_value = self.heap.getAttrValue(attrs_id, outputs_id) catch |err| switch (err) {
        error.MissingAttribute => {
            const names = try self.allocator.alloc(InternId, 1);
            names[0] = try self.intern.intern("out");
            return .{ .names = names, .all = names, .explicit = false, .buffer = names };
        },
        else => return err,
    };

    const outputs_list = try vm_force.forceValue(self, outputs_value);
    if (!outputs_list.isList()) return error.TypeError;
    // GC: `items` is a raw store slice held across the per-item forces below;
    // its owning list isn't otherwise rooted (this runs under the lazy path
    // where `attrs_id` isn't rooted by the caller).
    const gc_roots = vm_force.rootsBegin(self);
    defer vm_force.rootsEnd(self, gc_roots);
    vm_force.rootKeep(self, outputs_list);
    const list_id = outputs_list.asObjectId();
    const items = try self.heap.getList(list_id);
    if (items.len == 0) return error.InvalidDerivationOutput;

    const buffer = try self.allocator.alloc(InternId, 2 * items.len);
    errdefer self.allocator.free(buffer);
    const all = buffer[0..items.len];
    var unique: usize = 0;
    for (all, 0..) |*name, i| {
        const value = try vm_force.forceValue(self, try self.heap.getListItem(list_id, i));
        if (!isPlainString(value)) return error.TypeError;
        // Nix's `derivation` makes them attribute names.
        try vm_strings.rejectContext(self, value);
        name.* = try strings.stringNameId(self, value);
        if (std.mem.indexOfScalar(InternId, buffer[items.len..][0..unique], name.*) == null) {
            buffer[items.len + unique] = name.*;
            unique += 1;
        }
    }
    const names = buffer[items.len..][0..unique];
    for (names) |name| {
        if (std.mem.eql(u8, self.intern.get(name), "drvPath")) return invalidDrvPathOutput(self);
    }
    return .{ .names = names, .all = all, .explicit = true, .buffer = buffer };
}

fn invalidDrvPathOutput(self: *VM) anyerror {
    try vm_trace.setErrorMessage(self, "invalid derivation output name 'drvPath'");
    return error.InvalidDerivationOutput;
}

/// The `.drv`'s outputs. With structured attrs these are the declared
/// ones; otherwise Nix coerces `outputs` to a string, as for the
/// environment, and splits it at whitespace. The paths they name must be
/// valid store paths.
fn drvOutputNames(self: *VM, attrs_id: ObjectId, drv_name: []const u8, declared: DerivationOutputNames) ![]InternId {
    var names: std.ArrayListUnmanaged(InternId) = .empty;
    errdefer names.deinit(self.allocator);
    const structured = try derivationStructuredAttrs(self, attrs_id);
    for (declared.all) |name| {
        if (structured) {
            try names.append(self.allocator, name);
            continue;
        }
        var tokens = std.mem.tokenizeAny(u8, self.intern.get(name), " \t\n\r");
        while (tokens.next()) |token| try names.append(self.allocator, try self.intern.intern(token));
    }
    try rejectDuplicateOutputs(self, names.items);
    for (names.items) |name| {
        const output = self.intern.get(name);
        if (std.mem.eql(u8, output, "drvPath")) return invalidDrvPathOutput(self);
        const path_name = try derivation.outputPathName(self.allocator, drv_name, output);
        defer self.allocator.free(path_name);
        if (derivation.store_name.isValid(path_name)) continue;
        const message = try std.fmt.allocPrint(self.allocator, "derivation output '{s}' gives the invalid store path name '{s}'", .{ output, path_name });
        defer self.allocator.free(message);
        try vm_trace.setErrorMessage(self, message);
        return error.InvalidDerivationOutput;
    }
    if (names.items.len == 0) {
        try vm_trace.setErrorMessage(self, "derivation cannot have an empty set of outputs");
        return error.InvalidDerivationOutput;
    }
    return names.toOwnedSlice(self.allocator);
}

fn rejectDuplicateOutputs(self: *VM, names: []const InternId) !void {
    for (names, 0..) |n, i| {
        if (std.mem.indexOfScalar(InternId, names[0..i], n) == null) continue;
        const msg = try std.fmt.allocPrint(self.allocator, "duplicate derivation output '{s}'", .{self.intern.get(n)});
        defer self.allocator.free(msg);
        try vm_trace.setErrorMessage(self, msg);
        return error.InvalidDerivationOutput;
    }
}
