//! Hover on a variable: its active definition, the shadowed reachable ones,
//! and the other definitions in the Workspace (ADR-0032).

const std = @import("std");
const Allocator = std.mem.Allocator;
const yaml = @import("../yaml/root.zig");
const variables = @import("../variables/root.zig");
const paths = @import("../paths.zig");
const view = @import("../workspace/view.zig");
const descriptions = @import("binding_descriptions.zig");
const Facts = @import("../workspace/facts.zig").Facts;

const max_listed = 20;
const max_value_lines = 12;

pub const Entry = struct {
    uri: []const u8,
    line: usize,
    site: ?variables.Site,
    value: ?[]const u8,
    reachable: bool,
};

const Candidate = struct {
    uri: []const u8,
    start: usize,
    site: ?variables.Site,
    reachable: bool,
    facts: *const Facts,
};

/// Presentation selects candidates before any source reads or descriptions.
/// Keep all metadata entries so render's totals and truncation remain exact.
pub fn bindingEntries(
    a: Allocator,
    cache: *descriptions.Cache,
    defs: []const view.Occurrence,
    files: []const view.File,
) ![]const Entry {
    const candidates = try a.alloc(Candidate, defs.len);
    const by_path: ?std.StringHashMap(*const view.File) = if (defs.len >= 8) blk: {
        var map = std.StringHashMap(*const view.File).init(a);
        for (files) |*f| try map.put(f.path, f);
        break :blk map;
    } else null;
    for (defs, 0..) |def, i| {
        const file = if (by_path) |map|
            map.get(def.path) orelse unreachable
        else
            view.find(files, def.path) orelse unreachable;
        candidates[i] = .{
            .uri = def.uri,
            .start = def.start,
            .site = def.site,
            .reachable = def.reachable,
            .facts = &file.facts,
        };
    }
    return listedEntries(a, cache, candidates);
}

fn listedEntries(a: Allocator, cache: *descriptions.Cache, candidates: []const Candidate) ![]const Entry {
    var reachable: usize = 0;
    for (candidates) |candidate| if (candidate.reachable) {
        reachable += 1;
    };
    const entries = try a.alloc(Entry, candidates.len);
    for (candidates, 0..) |candidate, i| {
        entries[i] = .{
            .uri = candidate.uri,
            .line = 1,
            .site = candidate.site,
            .value = null,
            .reachable = candidate.reachable,
        };
        // Active + twenty shadowed, and twenty elsewhere. Hidden entries are
        // count-only placeholders and are never passed to line().
        const listed = if (i < reachable) i == 0 or i - 1 < max_listed else i - reachable < max_listed;
        if (!listed) continue;
        const binding = descriptions.Binding.indexed(candidate.uri, candidate.start, candidate.facts.*);
        const description = try cache.describe(binding);
        entries[i].line = description.line;
        if (description.value) |raw| entries[i].value = dedentValue(a, raw, 0, raw.len) catch null;
    }
    return entries;
}

/// Markdown for the definitions of `name`, reachable ones first.
pub fn render(a: Allocator, name: []const u8, entries: []const Entry, root: ?[]const u8) ![]const u8 {
    return renderNamed(a, "Variable", name, entries, root);
}

pub fn renderField(a: Allocator, name: []const u8, entries: []const Entry, root: ?[]const u8) ![]const u8 {
    return renderNamed(a, "Variable field", name, entries, root);
}

fn renderNamed(
    a: Allocator,
    label: []const u8,
    name: []const u8,
    entries: []const Entry,
    root: ?[]const u8,
) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(a);
    const out = &aw.writer;
    try out.print("**{s}** `{s}`\n", .{ label, name });
    var reachable: usize = 0;
    for (entries) |e| if (e.reachable) {
        reachable += 1;
    };
    if (reachable > 0) {
        try out.writeAll("\n**Active:** ");
        try line(a, out, entries[0], root);
    }
    if (reachable > 1) {
        try out.writeAll("\n**Shadowed:**\n");
        for (entries[1..reachable], 0..) |e, i| {
            if (i >= max_listed) break;
            try out.writeAll("- ");
            try line(a, out, e, root);
        }
    }
    if (entries.len > reachable) {
        try out.writeAll("\n**Elsewhere in the Workspace:**\n");
        for (entries[reachable..], 0..) |e, i| {
            if (i >= max_listed) {
                try out.print("- … and {d} more\n", .{entries.len - reachable - max_listed});
                break;
            }
            try out.writeAll("- ");
            try line(a, out, e, root);
        }
    }
    return aw.written();
}

fn line(a: Allocator, out: *std.Io.Writer, e: Entry, root: ?[]const u8) !void {
    const where = try display(a, e.uri, root);
    const site = if (e.site) |s| @tagName(s) else "definition";
    const value = e.value orelse "";
    if (value.len == 0) {
        try out.print("`{s}:{d}` ({s})\n", .{ where, e.line, site });
    } else if (std.mem.indexOfScalar(u8, value, '\n') == null) {
        try out.print("`{s}` — `{s}:{d}` ({s})\n", .{ value, where, e.line, site });
    } else {
        try out.print("`{s}:{d}` ({s})\n\n```yaml\n{s}\n```\n", .{ where, e.line, site, value });
    }
}

fn display(a: Allocator, uri: []const u8, root: ?[]const u8) ![]const u8 {
    const p = try paths.uriToPath(a, uri);
    const r = root orelse return p;
    if (p.len > r.len + 1 and std.mem.startsWith(u8, p, r) and p[r.len] == '/') return stripRootPrefix(p, r);
    return p;
}

fn stripRootPrefix(path: []const u8, root: []const u8) []const u8 {
    return path[root.len + 1 ..];
}

/// The unrendered value bound at the definition key starting at `start`, or
/// null when the site has no value (`register`, `loop_var`, ...).
pub fn valueAt(a: Allocator, text: []const u8, start: usize) ?[]const u8 {
    var forest = yaml.parse(a, text) catch return null;
    defer forest.deinit();
    for (forest.roots) |root| {
        const pair = pairWithKeyAt(root, start) orelse continue;
        const val = pair.val orelse return null;
        if (val.end > text.len or val.start >= val.end) return null;
        return dedentValue(a, text, val.start, val.end) catch null;
    }
    return null;
}

fn pairWithKeyAt(node: *yaml.Node, start: usize) ?*yaml.Node {
    switch (node.kind) {
        .map => for (node.items) |pair| {
            // Definition ranges exclude key quotes. Accept their inner start
            // as well as the raw YAML scalar start.
            if (pair.key) |k| if (k.start <= start and start < k.end) return pair;
            if (pair.val) |v| if (pairWithKeyAt(v, start)) |p| return p;
        },
        .seq => for (node.items) |item| {
            if (pairWithKeyAt(item, start)) |p| return p;
        },
        else => {},
    }
    return null;
}

fn dedentValue(a: Allocator, text: []const u8, start: usize, end: usize) ![]const u8 {
    const raw = std.mem.trimEnd(u8, text[start..end], " \t\r\n");
    if (std.mem.indexOfScalar(u8, raw, '\n') == null) return a.dupe(u8, raw);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var min_indent: usize = std.math.maxInt(usize);
    _ = lines.next();
    while (lines.next()) |l| {
        if (std.mem.trim(u8, l, " \t\r").len == 0) continue;
        var i: usize = 0;
        while (i < l.len and l[i] == ' ') : (i += 1) {}
        min_indent = @min(min_indent, i);
    }
    if (min_indent == std.math.maxInt(usize)) min_indent = 0;
    var out = std.array_list.Managed(u8).init(a);
    var it = std.mem.splitScalar(u8, raw, '\n');
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) {
        if (n >= max_value_lines) {
            try out.appendSlice("\n# …");
            break;
        }
        if (n > 0) try out.append('\n');
        try out.appendSlice(if (n == 0) l else l[@min(min_indent, l.len)..]);
    }
    return out.toOwnedSlice();
}

const testing = std.testing;

test "value of a scalar and a block definition" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "port: 5432\nusers:\n  - alice\n  - bob\n";
    try testing.expectEqualStrings("5432", valueAt(a, text, 0).?);
    const users = std.mem.indexOf(u8, text, "users").?;
    try testing.expectEqualStrings("- alice\n- bob", valueAt(a, text, users).?);
}

test "render lists active, shadowed, and elsewhere" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]Entry{
        .{
            .uri = "file:///w/playbooks/vars/prod.yml",
            .line = 1,
            .site = .vars_files,
            .value = "5433",
            .reachable = true,
        },
        .{
            .uri = "file:///w/roles/db/defaults/main.yml",
            .line = 1,
            .site = .role_defaults,
            .value = "5432",
            .reachable = true,
        },
        .{
            .uri = "file:///w/roles/web/defaults/main.yml",
            .line = 1,
            .site = .role_defaults,
            .value = "80",
            .reachable = false,
        },
    };
    const md = try render(a, "db_port", &entries, "/w");
    try testing.expect(std.mem.indexOf(u8, md,
        \\**Active:** `5433` — `playbooks/vars/prod.yml:1` (vars_files)
    ) != null);
    try testing.expect(std.mem.indexOf(u8, md, "**Shadowed:**\n- `5432` — `roles/db/defaults/main.yml:1`") != null);
    try testing.expect(std.mem.indexOf(u8, md,
        \\**Elsewhere in the Workspace:**
        \\- `80` — `roles/web/defaults/main.yml:1`
    ) != null);
}
