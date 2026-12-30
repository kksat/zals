//! Variable occurrences in one YAML document (ADR-0024, ADR-0025, ADR-0041):
//! Jinja root and field reads, and the occurrence under a cursor in an
//! already-parsed forest. Searches over many files run on Workspace facts
//! (`workspace/view.zig`), for a Workspace and for a Role or Playbook scope
//! alike.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../yaml/dom.zig");
const Node = dom.Node;
const jinja = @import("jinja.zig");
const scalar_expression = @import("scalar_expression.zig");
const definitions_mod = @import("definitions.zig");
const scope = @import("scope.zig");
const roles = @import("../roles/resolve.zig");

pub const Definition = definitions_mod.Definition;
pub const Site = definitions_mod.Site;

pub const OccurrenceKind = enum { definition, reference };

pub const Cursor = struct {
    name: []const u8,
    kind: OccurrenceKind,
    /// Byte range of this occurrence. `end` is exclusive. Zero when a caller
    /// only needed the name.
    start: usize = 0,
    end: usize = 0,
    /// A key that binds only if a vars load targets its file (ADR-0045). The
    /// caller decides, because loads live in other files.
    requires_load: bool = false,
};

pub const OccurrenceIndex = struct {
    defs: []Cursor,
    refs: []Cursor,

    pub fn lookup(self: *const OccurrenceIndex, offset: usize) ?Cursor {
        if (findContaining(self.defs, offset)) |found| return found;
        if (findContaining(self.refs, offset)) |found| return found;
        return null;
    }

    pub fn deinit(self: *OccurrenceIndex, a: Allocator) void {
        a.free(self.defs);
        a.free(self.refs);
        self.* = undefined;
    }
};

pub fn buildOccurrenceIndex(a: Allocator, forest: *const dom.Forest, path: []const u8) !OccurrenceIndex {
    var found = std.array_list.Managed(Definition).init(a);
    defer found.deinit();
    try definitions_mod.collect(a, forest, scope.fileKind(path, roles.enclosingRole(path)), &found);
    var defs = std.array_list.Managed(Cursor).init(a);
    errdefer defs.deinit();
    for (found.items) |d| try defs.append(.{
        .name = d.name,
        .kind = .definition,
        .start = d.start,
        .end = d.end,
    });
    var scanned = std.array_list.Managed(jinja.Ident).init(a);
    defer scanned.deinit();
    for (forest.roots) |root| try collectRefs(a, root, forest.text, &scanned);
    var refs = std.array_list.Managed(Cursor).init(a);
    errdefer refs.deinit();
    for (scanned.items) |r| try refs.append(.{
        .name = r.name,
        .kind = .reference,
        .start = r.start,
        .end = r.end,
    });
    const less = struct {
        fn less(_: void, x: Cursor, y: Cursor) bool {
            return x.start < y.start;
        }
    }.less;
    std.mem.sort(Cursor, defs.items, {}, less);
    std.mem.sort(Cursor, refs.items, {}, less);
    return .{ .defs = try defs.toOwnedSlice(), .refs = try refs.toOwnedSlice() };
}

fn findContaining(items: []const Cursor, offset: usize) ?Cursor {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].start <= offset) lo = mid + 1 else hi = mid;
    }
    const prefix = lo;
    lo = 0;
    hi = prefix;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].end >= offset) hi = mid else lo = mid + 1;
    }
    if (lo < prefix) return items[lo];
    return null;
}

/// The variable occurrence under `offset` in an already-parsed `forest`.
///
/// Names borrow `forest` or normalization storage owned by `a`; keep both
/// alive while using the cursor. Used by providers that parse the document
/// once and need both the variable and its YAML context.
pub fn occurrenceInForest(
    a: Allocator,
    forest: *const dom.Forest,
    path: []const u8,
    offset: usize,
) !?Cursor {
    var index = try buildOccurrenceIndex(a, forest, path);
    defer index.deinit(a);
    return index.lookup(offset);
}

fn isBareExprKey(key: []const u8) bool {
    const set = [_][]const u8{ "when", "changed_when", "failed_when", "until", "loop", "that" };
    for (set) |s| if (std.mem.eql(u8, key, s)) return true;
    return std.mem.startsWith(u8, key, "with_");
}

fn collectRefs(
    a: Allocator,
    node: *const Node,
    text: []const u8,
    out: *std.array_list.Managed(jinja.Ident),
) !void {
    try walkRefs(a, node, text, out, false, .roots);
}

/// Every variable reference in `forest`: Jinja root identifiers and names in
/// bare-expression keys.
pub fn collectReferences(a: Allocator, forest: *const dom.Forest, out: *std.array_list.Managed(jinja.Ident)) !void {
    for (forest.roots) |root| try collectRefs(a, root, forest.text, out);
}

pub fn collectFieldReferences(
    a: Allocator,
    forest: *const dom.Forest,
    out: *std.array_list.Managed(jinja.Ident),
) !void {
    for (forest.roots) |root| try walkRefs(a, root, forest.text, out, false, .fields);
}

const RefNames = scalar_expression.Names;

fn walkRefs(
    a: Allocator,
    node: *const Node,
    text: []const u8,
    out: *std.array_list.Managed(jinja.Ident),
    bare: bool,
    names: RefNames,
) !void {
    switch (node.kind) {
        .map => {
            for (node.items) |pair| {
                const key = if (pair.key) |k| k.stringValue() orelse continue else continue;
                const val = pair.val orelse continue;
                const is_bare = isBareExprKey(key);
                if (is_bare) try scanBare(a, val, text, out, names);
                try walkRefs(a, val, text, out, is_bare, names);
            }
        },
        .seq => for (node.items) |item| try walkRefs(a, item, text, out, bare, names),
        .scalar => if (!bare) try scalar_expression.scan(a, node, text, names, false, out),
        else => {},
    }
}

fn scanBare(
    a: Allocator,
    node: *const Node,
    text: []const u8,
    out: *std.array_list.Managed(jinja.Ident),
    names: RefNames,
) !void {
    if (node.isScalar()) {
        try scalar_expression.scan(a, node, text, names, true, out);
    } else if (node.isSeq()) {
        for (node.items) |item| {
            if (!item.isScalar()) continue;
            try scalar_expression.scan(a, item, text, names, true, out);
        }
    }
}
