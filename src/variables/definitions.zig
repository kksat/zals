//! Variable definition-site detection over the YAML DOM.
//!
//! Recognises the in-scope sites from ADR-0024: `vars:` maps, `set_fact`,
//! `register`, `loop_control.loop_var`, `vars_prompt`, role invocation params,
//! role `defaults/`/`vars/` top-level keys, and `meta/main.yml`
//! `argument_specs` options.

const std = @import("std");
const plays = @import("../yaml/plays.zig");
const Allocator = std.mem.Allocator;
const dom = @import("../yaml/dom.zig");
const Node = dom.Node;
const keywords = @import("../yaml/keywords.zig");

pub const Site = enum {
    role_defaults,
    role_vars,
    argument_specs,
    play_vars,
    block_vars,
    task_vars,
    set_fact,
    register,
    vars_files,
    include_vars,
    loop_var,
    vars_prompt,
    role_param,

    /// Precedence rank for go-to-definition, highest first (ADR-0024).
    pub fn rank(self: Site) u8 {
        return switch (self) {
            .loop_var => 1,
            .role_param => 2,
            .set_fact, .register => 3,
            .include_vars => 4,
            .task_vars => 5,
            .block_vars => 6,
            .role_vars => 7,
            .vars_files => 8,
            .vars_prompt => 9,
            .play_vars => 10,
            .role_defaults => 11,
            .argument_specs => 12,
        };
    }
};

pub const Definition = struct {
    name: []const u8,
    start: usize,
    end: usize,
    site: Site,
};

/// What a file's documents can bind (ADR-0045). `vars_file` and a loaded
/// `general` file bind their map-rooted documents' top-level keys; an unloaded
/// `general` file binds only the sites inside its plays and tasks.
pub const FileKind = enum {
    role_defaults,
    role_vars,
    role_meta,
    role_tasks,
    role_handlers,
    vars_file,
    general,

    pub fn structure(self: FileKind) plays.File {
        return .{ .role_tasks = self == .role_tasks or self == .role_handlers, .handlers = self == .role_handlers };
    }
};

/// Collect every definition in `forest`. `text` is the source the offsets refer
/// to (usually `forest.text`).
pub fn collect(
    allocator: Allocator,
    forest: *const dom.Forest,
    kind: FileKind,
    out: *std.array_list.Managed(Definition),
) !void {
    const text = forest.text;
    for (forest.roots) |root| {
        switch (kind) {
            .role_defaults => try topLevelKeys(root, text, .role_defaults, out),
            .role_vars => try topLevelKeys(root, text, .role_vars, out),
            .role_meta => try argumentSpecs(root, text, out),
            // Playbooks and task files are seq-rooted. A map-rooted document
            // is variable data only in a Variable file; elsewhere it is
            // package, tool, or inventory configuration until a load targets
            // the file (see `collectLoaded`).
            .role_tasks, .role_handlers, .vars_file, .general => if (root.isMap()) {
                if (kind == .vars_file) try topLevelKeys(root, text, .vars_files, out);
            } else {
                try walk(allocator, root, text, kind.structure(), out);
            },
        }
    }
}

/// The bindings a `.general` file adds when a `vars_files`/`include_vars`
/// load targets it: the top-level keys of its map-rooted documents. A loaded
/// `.general` file binds exactly what a `.vars_file` binds.
pub fn collectLoaded(forest: *const dom.Forest, out: *std.array_list.Managed(Definition)) !void {
    for (forest.roots) |root| try topLevelKeys(root, forest.text, .vars_files, out);
}

fn topLevelKeys(
    root: *const Node,
    text: []const u8,
    site: Site,
    out: *std.array_list.Managed(Definition),
) !void {
    if (!root.isMap()) return;
    for (root.items) |pair| {
        const key = pair.key orelse continue;
        const name = key.stringValue() orelse continue;
        const range = scalarRange(key, text, name);
        try out.append(.{ .name = name, .start = range.start, .end = range.end, .site = site });
    }
}

fn argumentSpecs(
    root: *const Node,
    text: []const u8,
    out: *std.array_list.Managed(Definition),
) !void {
    const specs = dom.findPair(root, "argument_specs") orelse return;
    const specs_map = specs.val orelse return;
    if (!specs_map.isMap()) return;
    for (specs_map.items) |entry| {
        const entry_map = entry.val orelse continue;
        if (!entry_map.isMap()) continue;
        const options = dom.findPair(entry_map, "options") orelse continue;
        const options_map = options.val orelse continue;
        if (!options_map.isMap()) continue;
        try addMapKeys(options_map, text, .argument_specs, out);
    }
}

fn walk(
    allocator: Allocator,
    node: *const Node,
    text: []const u8,
    file: plays.File,
    out: *std.array_list.Managed(Definition),
) !void {
    switch (node.kind) {
        .map => {
            var lists = plays.taskLists(node, plays.classify(node, file));
            var next = lists.next();
            for (node.items) |pair| {
                const key_node = pair.key orelse continue;
                const key = key_node.stringValue() orelse continue;
                const val = pair.val orelse continue;

                if (std.mem.eql(u8, key, "vars") and val.isMap()) {
                    if (varsSite(node, file)) |site| try addMapKeys(val, text, site, out);
                    // Structured variable values are data, not nested Ansible
                    // directives that introduce another `vars:` binding map.
                    continue;
                } else if (plays.isAction(key, "set_fact") and val.isMap()) {
                    try addMapKeys(val, text, .set_fact, out);
                    continue;
                } else if (std.mem.eql(u8, key, "register") and val.isScalar()) {
                    try addScalar(val, text, .register, out);
                } else if (std.mem.eql(u8, key, "loop_control") and val.isMap()) {
                    if (dom.findPair(val, "loop_var")) |p| {
                        if (p.val) |v| try addScalar(v, text, .loop_var, out);
                    }
                } else if (std.mem.eql(u8, key, "vars_prompt") and val.isSeq()) {
                    for (val.items) |item| {
                        if (!item.isMap()) continue;
                        if (dom.findPair(item, "name")) |p| {
                            if (p.val) |v| try addScalar(v, text, .vars_prompt, out);
                        }
                    }
                } else if (std.mem.eql(u8, key, "roles") and val.isSeq()) {
                    try roleParams(val, text, out);
                    continue;
                }
                // Recurse only through Ansible play/task containers. Module
                // arguments and other keyword values are data, not directives.
                if (next) |list| {
                    if (val == list.seq) {
                        try walk(allocator, val, text, file, out);
                        next = lists.next();
                    }
                }
            }
        },
        .seq => for (node.items) |item| try walk(allocator, item, text, file, out),
        else => {},
    }
}

fn roleParams(
    seq: *const Node,
    text: []const u8,
    out: *std.array_list.Managed(Definition),
) !void {
    for (seq.items) |item| {
        if (!item.isMap()) continue;
        for (item.items) |pair| {
            const key_node = pair.key orelse continue;
            const name = key_node.stringValue() orelse continue;
            if (std.mem.eql(u8, name, "vars")) {
                if (pair.val) |value| if (value.isMap()) {
                    if (varsSite(item, .{})) |site| try addMapKeys(value, text, site, out);
                };
                continue;
            }
            if (std.mem.eql(u8, name, "role")) continue;
            if (keywords.isRoleKeyword(name)) continue;
            const range = scalarRange(key_node, text, name);
            try out.append(.{ .name = name, .start = range.start, .end = range.end, .site = .role_param });
        }
    }
}

fn varsSite(map: *const Node, file: plays.File) ?Site {
    return switch (plays.classify(map, file).kind) {
        .play => .play_vars,
        .block => .block_vars,
        // These vars belong to the imported Plays, not sibling Plays here.
        // Import-to-playbook reachability is not modeled yet.
        .playbook_import => null,
        .task, .role_invocation, .none => .task_vars,
    };
}

fn addMapKeys(
    map: *const Node,
    text: []const u8,
    site: Site,
    out: *std.array_list.Managed(Definition),
) !void {
    for (map.items) |pair| {
        const key = pair.key orelse continue;
        const name = key.stringValue() orelse continue;
        const range = scalarRange(key, text, name);
        try out.append(.{ .name = name, .start = range.start, .end = range.end, .site = site });
    }
}

fn addScalar(
    node: *const Node,
    text: []const u8,
    site: Site,
    out: *std.array_list.Managed(Definition),
) !void {
    const name = node.stringValue() orelse return;
    const range = scalarRange(node, text, name);
    try out.append(.{ .name = name, .start = range.start, .end = range.end, .site = site });
}

/// Range of `name` within a scalar node's raw source, so quoted values report
/// the identifier without the quotes.
pub fn scalarRange(node: *const Node, text: []const u8, name: []const u8) struct { start: usize, end: usize } {
    if (node.end <= text.len and node.start <= node.end) {
        const raw = text[node.start..node.end];
        if (std.mem.indexOf(u8, raw, name)) |off| {
            return .{ .start = node.start + off, .end = node.start + off + name.len };
        }
        // Escaped spellings need not contain the decoded name verbatim. Their
        // source span still selects the key contents, never its YAML quotes.
        if (raw.len >= 2 and (raw[0] == '\'' or raw[0] == '"') and raw[raw.len - 1] == raw[0]) {
            return .{ .start = node.start + 1, .end = node.end - 1 };
        }
    }
    return .{ .start = node.start, .end = node.end };
}

const testing = std.testing;
const yaml = @import("../yaml/root.zig");

fn collectGeneral(src: []const u8) ![]Definition {
    var forest = try yaml.parse(testing.allocator, src);
    defer forest.deinit();
    var list = std.array_list.Managed(Definition).init(testing.allocator);
    errdefer list.deinit();
    try collect(testing.allocator, &forest, .general, &list);
    return list.toOwnedSlice();
}

test "playbook import vars do not bind in the importing file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "import_playbook",
        "ansible.builtin.import_playbook",
        "ansible.legacy.import_playbook",
    }) |name| {
        const src = try std.fmt.allocPrint(
            a,
            "- {s}: other.yml\n  vars: {{x: 1, config: {{port: 80}}}}\n" ++
                "- hosts: all\n  vars: {{x: 2}}\n  tasks:\n    - debug: {{msg: \"{{{{ x }}}}\"}}\n",
            .{name},
        );
        var forest = try yaml.parse(a, src);
        defer forest.deinit();
        var defs = std.array_list.Managed(Definition).init(a);
        try collect(a, &forest, .general, &defs);
        try testing.expectEqual(@as(usize, 1), defs.items.len);
        try testing.expectEqualStrings("x", defs.items[0].name);
        try testing.expectEqual(Site.play_vars, defs.items[0].site);
        try testing.expectEqual(std.mem.indexOf(u8, src, "x: 2").?, defs.items[0].start);
        var fields = std.array_list.Managed(@import("fields.zig").Definition).init(a);
        try @import("fields.zig").below(a, &forest, defs.items, &fields);
        try testing.expectEqual(@as(usize, 0), fields.items.len);
    }
}

test "vars, set_fact, register, loop_var" {
    const src =
        \\- hosts: all
        \\  vars:
        \\    play_var: 1
        \\  tasks:
        \\    - name: t
        \\      vars:
        \\        task_var: 2
        \\      set_fact:
        \\        fact_var: 3
        \\      register: reg_var
        \\      loop: [1, 2]
        \\      loop_control:
        \\        loop_var: item_var
        \\
    ;
    const defs = try collectGeneral(src);
    defer testing.allocator.free(defs);
    try testing.expectEqual(@as(usize, 5), defs.len);
    try testing.expectEqualStrings("play_var", defs[0].name);
    try testing.expectEqual(Site.play_vars, defs[0].site);
    try testing.expectEqualStrings("task_var", defs[1].name);
    try testing.expectEqual(Site.task_vars, defs[1].site);
    try testing.expectEqualStrings("fact_var", defs[2].name);
    try testing.expectEqual(Site.set_fact, defs[2].site);
    try testing.expectEqualStrings("reg_var", defs[3].name);
    try testing.expectEqual(Site.register, defs[3].site);
    try testing.expectEqualStrings("item_var", defs[4].name);
    try testing.expectEqual(Site.loop_var, defs[4].site);
}

test "role defaults top-level keys" {
    const src =
        \\foo: 1
        \\bar:
        \\  nested: 2
        \\
    ;
    var forest = try yaml.parse(testing.allocator, src);
    defer forest.deinit();
    var list = std.array_list.Managed(Definition).init(testing.allocator);
    defer list.deinit();
    try collect(testing.allocator, &forest, .role_defaults, &list);
    try testing.expectEqual(@as(usize, 2), list.items.len);
    try testing.expectEqualStrings("foo", list.items[0].name);
    try testing.expectEqualStrings("bar", list.items[1].name);
}

test "argument_specs options" {
    const src =
        \\argument_specs:
        \\  main:
        \\    options:
        \\      foo:
        \\        type: str
        \\      bar:
        \\        type: int
        \\
    ;
    var forest = try yaml.parse(testing.allocator, src);
    defer forest.deinit();
    var list = std.array_list.Managed(Definition).init(testing.allocator);
    defer list.deinit();
    try collect(testing.allocator, &forest, .role_meta, &list);
    try testing.expectEqual(@as(usize, 2), list.items.len);
    try testing.expectEqualStrings("foo", list.items[0].name);
    try testing.expectEqualStrings("bar", list.items[1].name);
}

test "role invocation params" {
    const src =
        \\- hosts: all
        \\  roles:
        \\    - role: myrole
        \\      foo: bar
        \\      become: true
        \\
    ;
    const defs = try collectGeneral(src);
    defer testing.allocator.free(defs);
    try testing.expectEqual(@as(usize, 1), defs.len);
    try testing.expectEqualStrings("foo", defs[0].name);
    try testing.expectEqual(Site.role_param, defs[0].site);
}

test "vars_prompt names" {
    const src =
        \\- hosts: all
        \\  vars_prompt:
        \\    - name: username
        \\      prompt: "Enter"
        \\
    ;
    const defs = try collectGeneral(src);
    defer testing.allocator.free(defs);
    try testing.expectEqual(@as(usize, 1), defs.len);
    try testing.expectEqualStrings("username", defs[0].name);
    try testing.expectEqual(Site.vars_prompt, defs[0].site);
}
