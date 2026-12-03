//! Collection completion (ADR-0032): every Workspace and Installed
//! collection at a site that lists collections.

const std = @import("std");
const fsio = @import("../fsio.zig");
const types = @import("../lsp/types.zig");
const Document = @import("../workspace/document.zig").Document;
const yaml = @import("../yaml/root.zig");
const Context = @import("../queries/context.zig").Context;

/// Completion at a site that lists collections: every Workspace and
/// Installed collection. Null when the cursor is not at such a site.
pub fn completion(context: *Context, doc: *const Document, offset: usize) !?[]const types.CompletionItem {
    const a = context.allocator;
    var forest = yaml.parse(a, doc.bytes()) catch return null;
    defer forest.deinit();
    const cursor_path: []*yaml.Node = (forest.pathAt(offset, true) catch null) orelse &.{};
    const path = try context.pathOf(doc.uri);
    if (!isListingSite(cursor_path, path)) return null;

    var seen = std.StringHashMap(void).init(a);
    var items = std.array_list.Managed(types.CompletionItem).init(a);
    for (try context.collectionsPaths(path)) |cp| {
        const base = try std.fs.path.join(a, &.{ cp, "ansible_collections" });
        var nsdir = fsio.openDir(base, .{ .iterate = true }) catch continue;
        defer nsdir.close(fsio.get());
        var it = nsdir.iterate();
        while (it.next(fsio.get()) catch null) |ns| {
            if (ns.kind != .directory or ns.name[0] == '.') continue;
            var colldir = nsdir.openDir(fsio.get(), ns.name, .{ .iterate = true }) catch continue;
            defer colldir.close(fsio.get());
            var cit = colldir.iterate();
            while (cit.next(fsio.get()) catch null) |coll| {
                if (coll.kind != .directory or coll.name[0] == '.') continue;
                const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ ns.name, coll.name });
                if (seen.contains(name)) continue;
                try seen.put(name, {});
                try items.append(.{
                    .label = name,
                    .kind = .module,
                    .detail = try std.fs.path.join(a, &.{ base, ns.name, coll.name }),
                });
            }
        }
    }
    if (context.workspaceRoot(path)) |root| {
        for (try context.workspaceCollections(try context.files(.{ .workspace = root }))) |c| {
            if (seen.contains(c.name)) continue;
            try seen.put(c.name, {});
            try items.append(.{ .label = c.name, .kind = .module, .detail = c.dir });
        }
    }
    std.mem.sort(types.CompletionItem, items.items, {}, lessItem);
    return try items.toOwnedSlice();
}

/// Whether the cursor path is a `collections:` entry (string or `name:`), or
/// a `galaxy.yml` `dependencies:` key.
pub fn isListingSite(path: []*yaml.Node, file_path: []const u8) bool {
    const n = path.len;
    if (n < 3) return false;
    if (path[n - 2].isSeq() and keyIs(path[n - 3], "collections")) return true;
    if (n >= 5 and keyIs(path[n - 2], "name") and path[n - 2].val == path[n - 1] and
        path[n - 3].isMap() and path[n - 4].isSeq() and keyIs(path[n - 5], "collections")) return true;
    const base = std.fs.path.basename(file_path);
    if (!std.mem.eql(u8, base, "galaxy.yml") and !std.mem.eql(u8, base, "galaxy.yaml")) return false;
    return n >= 4 and path[n - 2].isPair() and path[n - 2].key == path[n - 1] and
        path[n - 3].isMap() and keyIs(path[n - 4], "dependencies");
}

fn keyIs(node: *yaml.Node, key: []const u8) bool {
    if (!node.isPair()) return false;
    const k = node.key orelse return false;
    return std.mem.eql(u8, k.stringValue() orelse "", key);
}

fn lessItem(_: void, x: types.CompletionItem, y: types.CompletionItem) bool {
    return std.mem.order(u8, x.label, y.label) == .lt;
}

const testing = std.testing;

fn siteAt(src: []const u8, needle: []const u8, file: []const u8) !bool {
    var forest = try yaml.parse(testing.allocator, src);
    defer forest.deinit();
    const off = std.mem.indexOf(u8, src, needle).?;
    const p = (try yaml.getPathAt(forest.allocator(), forest.roots[0], off, true)).?;
    return isListingSite(p, file);
}

test "listing sites" {
    try testing.expect(try siteAt("- hosts: all\n  collections:\n    - comm\n", "comm", "/w/site.yml"));
    try testing.expect(try siteAt("collections:\n  - name: comm\n", "comm", "/w/requirements.yml"));
    try testing.expect(try siteAt("dependencies:\n  comm: '1'\n", "comm", "/w/galaxy.yml"));
    try testing.expect(!try siteAt("dependencies:\n  - comm\n", "comm", "/w/roles/r/meta/main.yml"));
    try testing.expect(!try siteAt("- hosts: all\n  tasks:\n    - debug: msg=comm\n", "comm", "/w/site.yml"));
}
