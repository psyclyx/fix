//! Qualified chunk names as a persistent tree, not strings.
//!
//! A chunk's name is its path through the binding hierarchy — `pkgs.hello`, not
//! the ambiguous leaf `hello`. Each name is a `{ parent, segment }` node: the segment
//! is the leaf binding's interned id, the parent points at the enclosing name.
//! Siblings share the parent, so the whole naming hierarchy costs one small
//! node per *bound* chunk and no string is materialised until something renders
//! it (`writeQualified`, cold).
//!
//! The naming hierarchy is built top-down as the compiler descends (a parent's
//! node exists before its children), so — unlike the chunk registration graph,
//! which is bottom-up — a child can point at its parent node at creation. Nodes
//! are append-only and never mutated. Writers serialize the short append so a
//! node is initialized before its id becomes visible to concurrent readers.

const std = @import("std");
const types = @import("runtime").types;
const InternTable = @import("runtime").intern.InternTable;
const segments = @import("base").segments;

/// A name is an index into the node store, biased by 1 so `0` means "no name"
/// (the root) without storing a sentinel node.
pub const NameId = u32;
pub const root_name_id: NameId = 0;

pub const NameTree = struct {
    pub const Node = extern struct {
        parent: NameId,
        segment: types.InternId,
        /// A synthetic segment (λ, `(apply)`, node-tag) joins with `·` so the
        /// path never reads as a false attr path; a real binding joins with `.`.
        synthetic: bool,
    };

    /// Read-only node shape exposed to inspection tools. The compiler keeps
    /// the store itself private: callers may snapshot this append-only data,
    /// but cannot mutate the naming hierarchy used by traces and diagnostics.
    pub const NodeView = struct {
        parent: NameId,
        segment: types.InternId,
        synthetic: bool,
    };
    pub const Store = segments.StableSegments(Node, .{ .first_segment_size = 64 }, @import("runtime").mem_tag.vma);

    nodes: Store = .empty,

    pub fn deinit(self: *NameTree, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
    }

    pub fn restoreMapped(
        self: *NameTree,
        allocator: std.mem.Allocator,
        n: u32,
        fd: std.posix.fd_t,
        mapped_file: []const u8,
        segs: []const Store.SegmentMapInfo,
    ) !void {
        if (self.nodes.count() != 0) return error.InvalidMapping;
        for (segs) |info| try self.nodes.mapSegmentFromFile(allocator, fd, mapped_file, info);
        self.nodes.setLoadedCount(n);
    }

    pub fn appendDeltaNodes(self: *NameTree, allocator: std.mem.Allocator, delta_nodes: []const Node) !void {
        for (delta_nodes) |n| _ = try self.nodes.append(allocator, n);
    }

    /// Intern a child name `parent`/`segment`. Returns its `NameId`.
    pub fn child(self: *NameTree, allocator: std.mem.Allocator, parent: NameId, segment: types.InternId, synthetic: bool) !NameId {
        const idx = try self.nodes.append(allocator, .{ .parent = parent, .segment = segment, .synthetic = synthetic });
        return idx + 1; // bias: index 0 → NameId 1, keeping NameId 0 = root
    }

    pub fn isRoot(id: NameId) bool {
        return id == root_name_id;
    }

    /// Number of stored (non-root) nodes. Valid NameIds are `1...count()`;
    /// zero is the implicit root.
    pub fn count(self: *const NameTree) u32 {
        return self.nodes.count();
    }

    /// Inspect one node by its biased NameId.
    pub fn node(self: *const NameTree, id: NameId) ?NodeView {
        if (id == root_name_id or id - 1 >= self.nodes.count()) return null;
        const n = self.nodes.get(id - 1).*;
        return .{ .parent = n.parent, .segment = n.segment, .synthetic = n.synthetic };
    }

    /// Write the fully-qualified path for `id` (nothing for the root). Segments
    /// join with `.` for real bindings or `·` for synthetic ones.
    pub fn writeQualified(self: *const NameTree, w: *std.Io.Writer, id: NameId, intern: *const InternTable) !void {
        try self.writeNode(w, id, intern);
    }

    fn writeNode(self: *const NameTree, w: *std.Io.Writer, id: NameId, intern: *const InternTable) !void {
        if (id == root_name_id) return;
        if (id - 1 >= self.nodes.count()) return;
        const entry = self.nodes.get(id - 1).*;
        try self.writeNode(w, entry.parent, intern); // ancestors first
        // A leading separator before every segment except the root-most one.
        if (entry.parent != root_name_id) try w.writeAll(if (entry.synthetic) "·" else ".");
        try w.writeAll(intern.get(entry.segment));
    }

    /// Whether `id` names anything (has at least one segment).
    pub fn isNamed(self: *const NameTree, id: NameId) bool {
        return id != root_name_id and id - 1 < self.nodes.count();
    }
};

test "name tree renders qualified paths and shares prefixes" {
    const testing = std.testing;
    var intern = try InternTable.init(testing.allocator);
    defer intern.deinit();
    var tree: NameTree = .{};
    defer tree.deinit(testing.allocator);

    const pkgs = try tree.child(testing.allocator, root_name_id, try intern.intern("pkgs"), false);
    const hello = try tree.child(testing.allocator, pkgs, try intern.intern("hello"), false);
    const world = try tree.child(testing.allocator, pkgs, try intern.intern("world"), false);
    const over = try tree.child(testing.allocator, hello, try intern.intern("override"), false);

    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try tree.writeQualified(&w, over, &intern);
    try testing.expectEqualStrings("pkgs.hello.override", buf[0..w.end]);

    w = .fixed(&buf);
    try tree.writeQualified(&w, world, &intern);
    try testing.expectEqualStrings("pkgs.world", buf[0..w.end]);

    w = .fixed(&buf);
    try tree.writeQualified(&w, root_name_id, &intern);
    try testing.expectEqual(@as(usize, 0), w.end);
}
