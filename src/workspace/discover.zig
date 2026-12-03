//! Discover the Ansible files of a Workspace (ADR-0031).
//!
//! The walk starts at the Workspace root and keeps `.yml`, `.yaml`, and `.j2`
//! files, plus `.py`/`.ps1` source candidates below `plugins/` (ADR-0038).
//! It skips hidden directories, package and virtual-environment
//! directories, and nested Workspaces (directories holding the root marker).
//! It also records every `roles/` directory and every directory that contains
//! `ansible_collections/`, for role and collection resolution.

const std = @import("std");
const fsio = @import("../fsio.zig");
const Allocator = std.mem.Allocator;
const roots = @import("roots.zig");

pub const Discovery = struct {
    /// Absolute paths of navigation files and collection-source candidates.
    files: []const []const u8,
    /// Absolute paths of directories named `roles`.
    roles_dirs: []const []const u8,
    /// Absolute paths of directories that contain `ansible_collections/`.
    collection_paths: []const []const u8,
};

/// Walk `root`. `marker` is the Workspace root marker; a subdirectory holding
/// it is a nested Workspace and is skipped. Everything is allocated with
/// `allocator`, which is expected to be an arena.
pub fn discover(allocator: Allocator, root: []const u8, marker: []const u8) !Discovery {
    var w = Walker{
        .allocator = allocator,
        .marker = roots.effectiveMarker(marker),
        .files = std.array_list.Managed([]const u8).init(allocator),
        .roles_dirs = std.array_list.Managed([]const u8).init(allocator),
        .collection_paths = std.array_list.Managed([]const u8).init(allocator),
    };
    try w.walk(root, true);
    return .{
        .files = try w.files.toOwnedSlice(),
        .roles_dirs = try w.roles_dirs.toOwnedSlice(),
        .collection_paths = try w.collection_paths.toOwnedSlice(),
    };
}

/// Whether a directory named `name` is never walked.
pub fn isExcludedDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    const skipped = [_][]const u8{ "node_modules", "venv", "__pycache__" };
    for (skipped) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

/// Whether `name` is an Ansible file by extension.
pub fn isAnsibleFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".yml") or
        std.mem.endsWith(u8, name, ".yaml") or
        std.mem.endsWith(u8, name, ".j2");
}

/// Apply the same walk boundaries to open documents and watched/saved files.
/// Their paths may not be on disk yet, but excluded ancestor names still count.
pub fn belongsToWorkspace(root: []const u8, path: []const u8, marker: []const u8) bool {
    if (path.len <= root.len or !std.mem.startsWith(u8, path, root) or path[root.len] != std.fs.path.sep) return false;
    var dir_path = std.fs.path.dirname(path) orelse return false;
    while (!std.mem.eql(u8, dir_path, root)) {
        if (isExcludedDir(std.fs.path.basename(dir_path))) return false;
        if (fsio.openDir(dir_path, .{})) |opened| {
            var dir = opened;
            defer dir.close(fsio.get());
            if (exists(dir, roots.effectiveMarker(marker)) or exists(dir, "pyvenv.cfg")) return false;
        } else |_| {}
        dir_path = std.fs.path.dirname(dir_path) orelse return false;
    }
    return true;
}

/// Whether `path` lies inside an Installed collection: an
/// `ansible_collections/<namespace>/<collection>/` directory that ships
/// `MANIFEST.json`, as `ansible-galaxy collection install` writes it.
/// Installed content belongs to its publisher, even inside a Workspace.
pub fn isInstalledCollectionFile(path: []const u8) bool {
    const marker = std.fs.path.sep_str ++ "ansible_collections" ++ std.fs.path.sep_str;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, path, from, marker)) |at| {
        from = at + 1;
        var parts = std.mem.splitScalar(u8, path[at + marker.len ..], std.fs.path.sep);
        const namespace = parts.next() orelse continue;
        const collection = parts.next() orelse continue;
        if (namespace.len == 0 or collection.len == 0 or parts.peek() == null) continue;
        const root_len = at + marker.len + namespace.len + 1 + collection.len;
        var dir = fsio.openDir(path[0..root_len], .{}) catch continue;
        defer dir.close(fsio.get());
        if (exists(dir, "MANIFEST.json")) return true;
    }
    return false;
}

/// YAML/Jinja navigation files and Python/PowerShell source candidates.
/// Providers decide which candidates are public members of a metadata root.
pub fn isWorkspaceFile(path: []const u8) bool {
    if (isAnsibleFile(std.fs.path.basename(path))) return true;
    return (std.mem.endsWith(u8, path, ".py") or std.mem.endsWith(u8, path, ".ps1")) and
        std.mem.indexOf(u8, path, "/plugins/") != null;
}

const Walker = struct {
    allocator: Allocator,
    marker: []const u8,
    files: std.array_list.Managed([]const u8),
    roles_dirs: std.array_list.Managed([]const u8),
    collection_paths: std.array_list.Managed([]const u8),

    fn walk(self: *Walker, path: []const u8, is_root: bool) !void {
        var dir = fsio.openDir(path, .{ .iterate = true }) catch return;
        defer dir.close(fsio.get());

        if (!is_root) {
            if (exists(dir, self.marker)) return;
            // A virtual environment of any name.
            if (exists(dir, "pyvenv.cfg")) return;
        }
        if (existsDir(dir, "ansible_collections")) try self.collection_paths.append(try self.allocator.dupe(u8, path));
        if (std.mem.eql(u8, std.fs.path.basename(path), "roles") and !is_root) {
            try self.roles_dirs.append(try self.allocator.dupe(u8, path));
        }

        var subdirs = std.array_list.Managed([]const u8).init(self.allocator);
        defer subdirs.deinit();
        var it = dir.iterate();
        while (it.next(fsio.get()) catch null) |entry| {
            switch (entry.kind) {
                .directory => {
                    if (isExcludedDir(entry.name)) continue;
                    try subdirs.append(try std.fs.path.join(self.allocator, &.{ path, entry.name }));
                },
                .file => {
                    const file_path = try std.fs.path.join(self.allocator, &.{ path, entry.name });
                    if (isWorkspaceFile(file_path)) try self.files.append(file_path);
                },
                .sym_link => {
                    // Follow symlinked files; symlinked directories could loop.
                    const file_path = try std.fs.path.join(self.allocator, &.{ path, entry.name });
                    if (!isWorkspaceFile(file_path)) continue;
                    const st = dir.statFile(fsio.get(), entry.name, .{}) catch continue;
                    if (st.kind == .file) try self.files.append(file_path);
                },
                else => {},
            }
        }
        // Deterministic order regardless of directory iteration order.
        std.mem.sort([]const u8, subdirs.items, {}, lessString);
        for (subdirs.items) |sub| try self.walk(sub, false);
    }
};

fn exists(dir: std.Io.Dir, name: []const u8) bool {
    dir.access(fsio.get(), name, .{}) catch return false;
    return true;
}

fn existsDir(dir: std.Io.Dir, name: []const u8) bool {
    var sub = dir.openDir(fsio.get(), name, .{}) catch return false;
    sub.close(fsio.get());
    return true;
}

fn lessString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const testing = std.testing;

const Tree = struct {
    root: []u8,

    fn init() !Tree {
        var n: u64 = 0;
        fsio.randomBytes(std.mem.asBytes(&n));
        const root = try std.fmt.allocPrint(testing.allocator, "/tmp/zals-discover-{x}", .{n});
        try fsio.makePath(root);
        return .{ .root = root };
    }

    fn deinit(self: *Tree) void {
        fsio.deleteTree(self.root) catch {};
        testing.allocator.free(self.root);
    }

    fn touch(self: Tree, rel: []const u8) !void {
        var dir = try fsio.openDir(self.root, .{});
        defer dir.close(fsio.get());
        if (std.fs.path.dirname(rel)) |parent| try dir.createDirPath(fsio.get(), parent);
        try dir.writeFile(fsio.get(), .{ .sub_path = rel, .data = "" });
    }

    fn mkdir(self: Tree, rel: []const u8) !void {
        var dir = try fsio.openDir(self.root, .{});
        defer dir.close(fsio.get());
        try dir.createDirPath(fsio.get(), rel);
    }
};

fn hasSuffix(list: []const []const u8, suffix: []const u8) bool {
    for (list) |p| if (std.mem.endsWith(u8, p, suffix)) return true;
    return false;
}

test "discovers Ansible files and skips excluded directories" {
    var tree = try Tree.init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tree.mkdir(".git");
    try tree.touch("playbooks/site.yml");
    try tree.touch("roles/web/tasks/main.yaml");
    try tree.touch("roles/web/templates/app.conf.j2");
    try tree.touch("README.md");
    try tree.touch(".github/workflows/ci.yml");
    try tree.touch(".venv/lib/python3.12/site-packages/x/conf.yml");
    try tree.touch("node_modules/pkg/conf.yml");
    try tree.touch("venv/conf.yml");
    try tree.touch("env-custom/pyvenv.cfg");
    try tree.touch("env-custom/lib/conf.yml");
    try tree.touch("vendor/lib/.git");
    try tree.touch("vendor/lib/tasks/main.yml");

    const d = try discover(a, tree.root, ".git");
    try testing.expectEqual(@as(usize, 3), d.files.len);
    try testing.expect(hasSuffix(d.files, "/playbooks/site.yml"));
    try testing.expect(hasSuffix(d.files, "/roles/web/tasks/main.yaml"));
    try testing.expect(hasSuffix(d.files, "/roles/web/templates/app.conf.j2"));
    try testing.expectEqual(@as(usize, 1), d.roles_dirs.len);
    try testing.expect(std.mem.endsWith(u8, d.roles_dirs[0], "/roles"));
}

test "records collection paths and nested roles directories" {
    var tree = try Tree.init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tree.touch("collections/ansible_collections/acme/web/galaxy.yml");
    try tree.touch("collections/ansible_collections/acme/web/roles/nginx/tasks/main.yml");
    try tree.touch("infra/roles/db/tasks/main.yml");

    const d = try discover(a, tree.root, ".git");
    try testing.expectEqual(@as(usize, 1), d.collection_paths.len);
    try testing.expect(std.mem.endsWith(u8, d.collection_paths[0], "/collections"));
    try testing.expectEqual(@as(usize, 2), d.roles_dirs.len);
    try testing.expect(hasSuffix(d.roles_dirs, "/acme/web/roles"));
    try testing.expect(hasSuffix(d.roles_dirs, "/infra/roles"));
    try testing.expect(hasSuffix(d.files, "/acme/web/galaxy.yml"));
}

test "a custom root marker also bounds nested workspaces" {
    var tree = try Tree.init();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tree.touch("ansible.cfg");
    try tree.touch("site.yml");
    try tree.touch("sub/ansible.cfg");
    try tree.touch("sub/play.yml");

    const d = try discover(a, tree.root, "ansible.cfg");
    try testing.expectEqual(@as(usize, 1), d.files.len);
    try testing.expect(hasSuffix(d.files, "/site.yml"));
}

test "installed collection files are recognized by their manifest" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "collections/ansible_collections/acme/installed/roles/r/tasks");
    try tmp.dir.createDirPath(std.testing.io, "collections/ansible_collections/acme/source/roles/r/tasks");
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "collections/ansible_collections/acme/installed/MANIFEST.json", .data = "{}" },
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena.allocator());
    const installed = try std.fs.path.join(arena.allocator(), &.{
        root,
        \\collections/ansible_collections/acme/installed/roles/r/tasks/main.yml
    });
    const source = try std.fs.path.join(arena.allocator(), &.{
        root,
        \\collections/ansible_collections/acme/source/roles/r/tasks/main.yml
    });
    try testing.expect(isInstalledCollectionFile(installed));
    try testing.expect(!isInstalledCollectionFile(source));
    const role_task = try std.fs.path.join(arena.allocator(), &.{ root, "roles/r/tasks/main.yml" });
    try testing.expect(!isInstalledCollectionFile(role_task));
}

test "excluded directory names" {
    try testing.expect(isExcludedDir(".venv"));
    try testing.expect(isExcludedDir(".git"));
    try testing.expect(isExcludedDir("node_modules"));
    try testing.expect(isExcludedDir("venv"));
    try testing.expect(!isExcludedDir("roles"));
    try testing.expect(!isExcludedDir("ansible_collections"));
}
