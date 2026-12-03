//! End-to-end stdio tests for `textDocument/prepareRename` and `textDocument/rename`
//! on root Ansible variables: quoted/escaped bindings, unsaved buffer overlays,
//! invalid identifier rejection, and non-root-variable exclusions.

const std = @import("std");
const lsp = @import("e2e/client.zig");
const anchor = @import("e2e/anchor.zig");
const m = @import("e2e/model.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const rollout = "playbooks/rollout.yml";
const release = "playbooks/vars/release.yml";
const common = "playbooks/tasks/common.yml";
const preflight = "ansible_collections/example/rollout/roles/preflight/";
const pf_tasks = preflight ++ "tasks/main.yml";
const pf_defaults = preflight ++ "defaults/main.yml";
const pf_vars = preflight ++ "vars/main.yml";
const pf_specs = preflight ++ "meta/argument_specs.yml";

test "quoted and escaped root variable definitions preserve quotes on rename" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/e2e-workspace", a);
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();
    const home = try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a);

    var client = try lsp.Client.start(a, binary, fixture, deps, home);
    defer client.deinit();
    const init_res = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{fixture}),
        .capabilities = .{},
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "fixture-workspace-root" },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    const caps = lsp.field(init_res, "capabilities") orelse return error.MissingCapabilities;
    const rename_cap = lsp.field(caps, "renameProvider") orelse return error.MissingRenameCapability;
    const prep_cap = lsp.field(rename_cap, "prepareProvider") orelse return error.MissingPrepareCapability;
    try std.testing.expect(prep_cap == .bool and prep_cap.bool);

    try client.notify("initialized", .{});
    try client.waitForIndex();

    const defaults_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fixture, pf_defaults });
    const vars_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fixture, pf_vars });
    const specs_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fixture, pf_specs });
    const tasks_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fixture, pf_tasks });
    const rollout_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fixture, rollout });

    const unsaved_defaults =
        \\---
        \\"quoted_port": 8080
        \\
    ;
    const unsaved_vars =
        \\---
        \\'quoted_port': 9090
        \\"\u0071uoted_port": 9091
        \\
    ;
    const unsaved_specs =
        \\---
        \\argument_specs:
        \\  main:
        \\    options:
        \\      "quoted_port":
        \\        type: int
        \\
    ;
    const unsaved_tasks =
        \\---
        \\- name: Check port
        \\  ansible.builtin.debug:
        \\    msg: "Listening on {{ quoted_port }}"
        \\  register: "quoted_port"
        \\  when: quoted_port > 0
        \\
    ;
    const unsaved_rollout =
        \\---
        \\- name: Rollout
        \\  hosts: all
        \\  vars:
        \\    "quoted_port": 7070
        \\  roles:
        \\    - role: example.rollout.preflight
        \\      "quoted_port": 6060
        \\
    ;

    try open(&client, defaults_uri, unsaved_defaults);
    try open(&client, vars_uri, unsaved_vars);
    try open(&client, specs_uri, unsaved_specs);
    try open(&client, tasks_uri, unsaved_tasks);
    try open(&client, rollout_uri, unsaved_rollout);

    const expected_edits = [_]anchor.Location{
        .{ .uri = defaults_uri, .range = range(1, 1, 1, 12) },
        .{ .uri = vars_uri, .range = range(1, 1, 1, 12) },
        .{ .uri = vars_uri, .range = range(2, 1, 2, 17) },
        .{ .uri = specs_uri, .range = range(4, 7, 4, 18) },
        .{ .uri = tasks_uri, .range = range(3, 26, 3, 37) },
        .{ .uri = tasks_uri, .range = range(4, 13, 4, 24) },
        .{ .uri = tasks_uri, .range = range(5, 8, 5, 19) },
        .{ .uri = rollout_uri, .range = range(4, 5, 4, 16) },
        .{ .uri = rollout_uri, .range = range(7, 7, 7, 18) },
    };

    const sorted_expected = try a.dupe(anchor.Location, &expected_edits);
    std.mem.sort(anchor.Location, sorted_expected, {}, lessLocation);

    const cursors = [_]struct { uri: []const u8, pos: anchor.Position, expected_range: anchor.Range }{
        .{ .uri = defaults_uri, .pos = .{ .line = 1, .character = 5 }, .expected_range = range(1, 1, 1, 12) },
        .{ .uri = vars_uri, .pos = .{ .line = 1, .character = 5 }, .expected_range = range(1, 1, 1, 12) },
        .{ .uri = vars_uri, .pos = .{ .line = 2, .character = 8 }, .expected_range = range(2, 1, 2, 17) },
        .{ .uri = specs_uri, .pos = .{ .line = 4, .character = 10 }, .expected_range = range(4, 7, 4, 18) },
        .{ .uri = tasks_uri, .pos = .{ .line = 3, .character = 30 }, .expected_range = range(3, 26, 3, 37) },
        .{ .uri = tasks_uri, .pos = .{ .line = 4, .character = 16 }, .expected_range = range(4, 13, 4, 24) },
        .{ .uri = tasks_uri, .pos = .{ .line = 5, .character = 12 }, .expected_range = range(5, 8, 5, 19) },
        .{ .uri = rollout_uri, .pos = .{ .line = 4, .character = 9 }, .expected_range = range(4, 5, 4, 16) },
        .{ .uri = rollout_uri, .pos = .{ .line = 7, .character = 11 }, .expected_range = range(7, 7, 7, 18) },
    };

    for (cursors) |c| {
        const prep = try client.request("textDocument/prepareRename", .{
            .textDocument = .{ .uri = c.uri },
            .position = c.pos,
        });
        const prep_range = try std.json.parseFromValueLeaky(
            anchor.Range,
            a,
            lsp.field(prep, "range") orelse return error.MissingRange,
            .{},
        );
        try std.testing.expectEqualDeep(c.expected_range, prep_range);
        const placeholder = lsp.field(prep, "placeholder") orelse return error.MissingPlaceholder;
        try std.testing.expectEqualStrings("quoted_port", placeholder.string);

        const edit_res = try client.request("textDocument/rename", .{
            .textDocument = .{ .uri = c.uri },
            .position = c.pos,
            .newName = "backend_port",
        });
        const actual = try parseWorkspaceEdit(a, edit_res, "backend_port");
        std.mem.sort(anchor.Location, actual, {}, lessLocation);
        try expectLocations(sorted_expected, actual);
    }

    const final_edit = try client.request("textDocument/rename", .{
        .textDocument = .{ .uri = defaults_uri },
        .position = .{ .line = 1, .character = 5 },
        .newName = "backend_port",
    });
    const changes = (lsp.field(final_edit, "changes") orelse return error.MissingChanges).object;
    try std.testing.expectEqualStrings(
        "---\n\"backend_port\": 8080\n",
        try applyTextEdits(a, unsaved_defaults, changes.get(defaults_uri).?.array.items),
    );
    try std.testing.expectEqualStrings(
        "---\n'backend_port': 9090\n\"backend_port\": 9091\n",
        try applyTextEdits(a, unsaved_vars, changes.get(vars_uri).?.array.items),
    );
    try std.testing.expectEqualStrings(
        \\---
        \\- name: Check port
        \\  ansible.builtin.debug:
        \\    msg: "Listening on {{ backend_port }}"
        \\  register: "backend_port"
        \\  when: backend_port > 0
        \\
    ,
        try applyTextEdits(a, unsaved_tasks, changes.get(tasks_uri).?.array.items),
    );
}

test "rename rejects invalid variable names and returns null on non-root-variables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/e2e-workspace", a);
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();
    const home = try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a);

    var client = try lsp.Client.start(a, binary, fixture, deps, home);
    defer client.deinit();
    _ = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{fixture}),
        .capabilities = .{},
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "fixture-workspace-root" },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    try client.notify("initialized", .{});
    try client.waitForIndex();

    const resolver = anchor.Resolver{ .allocator = a, .fixture = fixture, .deps = deps };
    const valid_source = try resolver.cursor(m.cursor(pf_defaults, "<app_port>: 8080"));
    try open(&client, valid_source.uri, try resolver.readText(pf_defaults));

    const invalid_names = [_][]const u8{
        "",
        "123port",
        "app-port",
        "app.port",
        "app port",
        "$app_port",
        "true",
        "false",
        "none",
        "True",
        "False",
        "None",
        "and",
        "or",
        "not",
        "in",
        "is",
        "if",
        "for",
    };
    for (invalid_names) |bad_name| {
        const err_obj = try client.requestError("textDocument/rename", .{
            .textDocument = .{ .uri = valid_source.uri },
            .position = valid_source.position,
            .newName = bad_name,
        });
        const code = lsp.field(err_obj, "code") orelse return error.MissingErrorCode;
        try std.testing.expectEqual(@as(i64, -32602), code.integer);
    }

    const non_root_anchors = [_]m.Anchor{
        m.cursor("roles/field_nav/tasks/main.yml", "🛰 {{ field_item.<resourcegroup_name> }} /"),
        m.cursor("roles/field_nav/tasks/main.yml", "🛰 {{ static_item['<resourcegroup_name>'] }} /"),
        m.cursor("roles/field_nav/tasks/main.yml", "/ {{ static_backup[\"<resourcegroup_name>\"] }}"),
        m.cursor("roles/field_nav/defaults/main.yml", "  - <resourcegroup_name>: default-group"),
        m.cursor("roles/field_nav/vars/main.yml", "  \"<resourcegroup_name>\": vars-group"),
        m.cursor("roles/field_nav/meta/argument_specs.yml", "          <resourcegroup_name>:"),
        m.cursor("playbooks/field-inputs.yml", "            <region_name>: passed-main-region"),
        m.cursor(rollout, "- role: <example.rollout.preflight>"),
        m.cursor(pf_tasks, "include_tasks: <steps.yml>"),
        m.cursor(pf_tasks, "<ansible.builtin.debug>:"),
        m.cursor(pf_tasks, "<when>: deployment_enabled | bool"),
    };
    var opened = std.StringHashMap(void).init(a);
    try opened.put(pf_defaults, {});
    for (non_root_anchors) |origin| {
        const cur = try resolver.cursor(origin);
        if (!opened.contains(origin.path)) {
            try open(&client, cur.uri, try resolver.readText(origin.path));
            try opened.put(origin.path, {});
        }
        const prep = try client.request("textDocument/prepareRename", .{
            .textDocument = .{ .uri = cur.uri },
            .position = cur.position,
        });
        try std.testing.expect(prep == .null);

        const ren = try client.request("textDocument/rename", .{
            .textDocument = .{ .uri = cur.uri },
            .position = cur.position,
            .newName = "valid_new_name",
        });
        try std.testing.expect(ren == .null);
    }
}

test "rename reflects unsaved didChange edits across open buffers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/e2e-workspace", a);
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();
    const home = try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a);

    var client = try lsp.Client.start(a, binary, fixture, deps, home);
    defer client.deinit();
    _ = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{fixture}),
        .capabilities = .{},
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "fixture-workspace-root" },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    try client.notify("initialized", .{});
    try client.waitForIndex();

    const resolver = anchor.Resolver{ .allocator = a, .fixture = fixture, .deps = deps };
    const common_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fixture, common });
    const defaults_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fixture, pf_defaults });
    try open(&client, common_uri, try resolver.readText(common));
    try open(&client, defaults_uri, try resolver.readText(pf_defaults));

    const edited_defaults =
        \\# Unsaved comment shifting lines
        \\# Second comment line
        \\release_tag: candidate
        \\app_port: 8080
        \\deployment_enabled: true
        \\
    ;
    const edited_common =
        \\---
        \\- name: Shared task
        \\  ansible.builtin.debug:
        \\    msg: "{{ release_tag }} on {{ app_port }} and {{ app_port }}"
        \\
    ;
    try change(&client, defaults_uri, edited_defaults);
    try change(&client, common_uri, edited_common);

    const expected = [_]anchor.Location{
        try resolver.location(m.span(pf_tasks, "port {{ <app_port> }}")),
        try resolver.location(m.span(pf_specs, "      <app_port>:")),
        .{ .uri = defaults_uri, .range = range(3, 0, 3, 8) },
        .{ .uri = common_uri, .range = range(3, 34, 3, 42) },
        .{ .uri = common_uri, .range = range(3, 53, 3, 61) },
    };
    const sorted_expected = try a.dupe(anchor.Location, &expected);
    std.mem.sort(anchor.Location, sorted_expected, {}, lessLocation);

    const res = try client.request("textDocument/rename", .{
        .textDocument = .{ .uri = defaults_uri },
        .position = .{ .line = 3, .character = 4 },
        .newName = "http_listen_port",
    });
    const actual = try parseWorkspaceEdit(a, res, "http_listen_port");
    std.mem.sort(anchor.Location, actual, {}, lessLocation);
    try expectLocations(sorted_expected, actual);
}

test "runtime-supplied names and filter keyword arguments are not renamable, but unbound user variables rename" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/e2e-workspace", a);
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();
    var client = try startIndexed(a, fixture, try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a));
    defer client.deinit();

    const common_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ fixture, common });
    const text =
        \\---
        \\- name: Report the chosen release
        \\  vars:
        \\    ansible_user: deploy
        \\  ansible.builtin.debug:
        \\    msg: "{{ item }} {{ lookup('env', 'HOME') }} {{ hostvars[inventory_hostname] }} {{ hana_version | map(attribute='name') }} {{ ansible_user }} {{ range(3) }}"
        \\  loop: [1]
        \\- name: Validate hana_version
        \\  ansible.builtin.assert:
        \\    that:
        \\      - >-
        \\        hana_version is ansible.builtin.regex("^SPS\d{2}$")
        \\        or
        \\        hana_version is ansible.builtin.regex("^\d\.\d{2}$")
        \\
    ;
    try open(&client, common_uri, text);
    // Rewriting these reads would detach them from Ansible's loop item, its
    // lookup/range globals, magic and connection variables, or a filter keyword
    // argument.
    const names = [_][]const u8{
        "item",
        "lookup",
        "hostvars",
        "inventory_hostname",
        "attribute",
        "ansible_user",
        "range",
    };
    const line = 5;
    var source_lines = std.mem.splitScalar(u8, text, '\n');
    for (0..line) |_| _ = source_lines.next();
    const source_line = source_lines.next().?;
    for (names) |name| {
        const column: u32 = @intCast(std.mem.indexOf(u8, source_line, name).? + 1);
        const position = anchor.Position{ .line = line, .character = column };
        const prep = try client.request(
            "textDocument/prepareRename",
            .{ .textDocument = .{ .uri = common_uri }, .position = position },
        );
        if (prep != .null) {
            std.debug.print("prepareRename accepted {s}\n", .{name});
            return error.RuntimeNameRenamable;
        }
        const ren = try client.request(
            "textDocument/rename",
            .{ .textDocument = .{ .uri = common_uri }, .position = position, .newName = "renamed_name" },
        );
        if (ren != .null) {
            std.debug.print("rename rewrote {s}\n", .{name});
            return error.RuntimeNameRenamable;
        }
    }
    const key = try client.request(
        "textDocument/prepareRename",
        .{ .textDocument = .{ .uri = common_uri }, .position = anchor.Position{ .line = 3, .character = 6 } },
    );
    try std.testing.expect(key == .null);

    const hana_pos = anchor.Position{ .line = 11, .character = 10 };
    const prep_hana = try client.request(
        "textDocument/prepareRename",
        .{ .textDocument = .{ .uri = common_uri }, .position = hana_pos },
    );
    try std.testing.expectEqualStrings(
        "hana_version",
        (lsp.field(prep_hana, "placeholder") orelse return error.MissingPlaceholder).string,
    );
    const hana_edits = try parseWorkspaceEdit(a, try client.request("textDocument/rename", .{
        .textDocument = .{ .uri = common_uri },
        .position = hana_pos,
        .newName = "sap_hana_version",
    }), "sap_hana_version");
    std.mem.sort(anchor.Location, hana_edits, {}, lessLocation);
    try expectLocations(&.{
        .{ .uri = common_uri, .range = range(5, 87, 5, 99) },
        .{ .uri = common_uri, .range = range(11, 8, 11, 20) },
        .{ .uri = common_uri, .range = range(13, 8, 13, 20) },
    }, hana_edits);
}

test "rename never returns a partial edit while the Workspace index is scanning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var workspace_dir = std.testing.tmpDir(.{});
    defer workspace_dir.cleanup();
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();

    // Enough Role files that the initial scan is still running when the first
    // request arrives; every Role reads the one binding being renamed.
    const roles = 2000;
    try workspace_dir.dir.writeFile(std.testing.io, .{ .sub_path = "rename-scan-root", .data = "" });
    try workspace_dir.dir.createDirPath(std.testing.io, "roles/r0/defaults");
    const defaults_text = "---\nscan_var: 1\n";
    try workspace_dir.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "roles/r0/defaults/main.yml", .data = defaults_text },
    );
    for (0..roles) |i| {
        const dir = try std.fmt.allocPrint(a, "roles/r{d}/tasks", .{i});
        try workspace_dir.dir.createDirPath(std.testing.io, dir);
        try workspace_dir.dir.writeFile(std.testing.io, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/main.yml", .{dir}),
            .data = "---\n- ansible.builtin.debug:\n    msg: \"{{ scan_var }}\"\n",
        });
    }
    const root = try workspace_dir.dir.realPathFileAlloc(std.testing.io, ".", a);
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var client = try lsp.Client.startWithOptions(
        a,
        binary,
        root,
        deps,
        try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a),
        .{ .collections_path = "", .use_fixture_config = false },
    );
    defer client.deinit();
    _ = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{root}),
        .capabilities = .{},
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "rename-scan-root" },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    try client.notify("initialized", .{});
    const defaults_uri = try std.fmt.allocPrint(a, "file://{s}/roles/r0/defaults/main.yml", .{root});
    try open(&client, defaults_uri, defaults_text);
    const params = .{
        .textDocument = .{ .uri = defaults_uri },
        .position = anchor.Position{ .line = 1, .character = 2 },
        .newName = "renamed_scan_var",
    };

    // Before the index is ready: refuse, or answer completely. Never partially.
    const early_prep = try client.response(
        "textDocument/prepareRename",
        .{ .textDocument = params.textDocument, .position = params.position },
    );
    if (lsp.field(early_prep, "error")) |failure| {
        const code = lsp.field(failure, "code") orelse return error.MissingErrorCode;
        try std.testing.expectEqual(@as(i64, -32803), code.integer);
    }
    const early = try client.response("textDocument/rename", params);
    if (lsp.field(early, "error")) |failure| {
        const code = lsp.field(failure, "code") orelse return error.MissingErrorCode;
        try std.testing.expectEqual(@as(i64, -32803), code.integer);
    } else {
        const edits = try parseWorkspaceEdit(
            a,
            lsp.field(early, "result") orelse return error.MissingResult,
            "renamed_scan_var",
        );
        try std.testing.expectEqual(@as(usize, roles + 1), edits.len);
    }

    try client.waitForIndex();
    const complete = try parseWorkspaceEdit(a, try client.request("textDocument/rename", params), "renamed_scan_var");
    try std.testing.expectEqual(@as(usize, roles + 1), complete.len);
}

test "rename leaves Installed collections untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var workspace_dir = std.testing.tmpDir(.{});
    defer workspace_dir.cleanup();
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();

    const installed = "collections/ansible_collections/acme/installed/";
    const files = [_]struct { path: []const u8, text: []const u8 }{
        .{ .path = "rename-installed-root", .text = "" },
        .{ .path = "roles/web/defaults/main.yml", .text = "---\nshared_port: 80\nweb_only_port: 81\n" },
        .{ .path = "roles/web/tasks/main.yml", .text =
        \\---
        \\- ansible.builtin.debug:
        \\    msg: "{{ shared_port }} {{ web_only_port }} {{ installed_only_port }}"
        \\
        },
        .{ .path = installed ++ "MANIFEST.json", .text = "{}\n" },
        .{ .path = installed ++ "roles/r/defaults/main.yml", .text =
        \\---
        \\shared_port: 22
        \\installed_only_port: 2222
        \\
        },
        .{ .path = installed ++ "roles/r/tasks/main.yml", .text =
        \\---
        \\- ansible.builtin.debug:
        \\    msg: "{{ shared_port }}"
        \\
        },
    };
    for (files) |file| {
        if (std.fs.path.dirname(file.path)) |dir| try workspace_dir.dir.createDirPath(std.testing.io, dir);
        try workspace_dir.dir.writeFile(std.testing.io, .{ .sub_path = file.path, .data = file.text });
    }
    const root = try workspace_dir.dir.realPathFileAlloc(std.testing.io, ".", a);
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var client = try lsp.Client.startWithOptions(
        a,
        binary,
        root,
        deps,
        try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a),
        .{ .collections_path = "", .use_fixture_config = false },
    );
    defer client.deinit();
    _ = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{root}),
        .capabilities = .{},
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "rename-installed-root" },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    try client.notify("initialized", .{});
    try client.waitForIndex();

    const defaults_uri = try std.fmt.allocPrint(a, "file://{s}/roles/web/defaults/main.yml", .{root});
    const tasks_uri = try std.fmt.allocPrint(a, "file://{s}/roles/web/tasks/main.yml", .{root});
    const installed_defaults_uri = try std.fmt.allocPrint(
        a,
        "file://{s}/{s}roles/r/defaults/main.yml",
        .{ root, installed },
    );
    try open(&client, defaults_uri, files[1].text);
    try open(&client, tasks_uri, files[2].text);
    try open(&client, installed_defaults_uri, files[4].text);

    // Renaming a variable in the Workspace edits only the Workspace files,
    // even when an Installed collection uses the same variable name.
    const shared = try parseWorkspaceEdit(
        a,
        try client.request("textDocument/rename", .{
            .textDocument = .{ .uri = defaults_uri },
            .position = anchor.Position{ .line = 1, .character = 2 },
            .newName = "http_port",
        }),
        "http_port",
    );
    std.mem.sort(anchor.Location, shared, {}, lessLocation);
    try expectLocations(&.{
        .{ .uri = defaults_uri, .range = range(1, 0, 1, 11) },
        .{ .uri = tasks_uri, .range = range(2, 13, 2, 24) },
    }, shared);

    // Cursors inside an Installed collection, and variables bound only in an
    // Installed collection, are not renamable.
    const installed_pos = anchor.Position{ .line = 1, .character = 2 };
    try std.testing.expect(try client.request("textDocument/prepareRename", .{
        .textDocument = .{ .uri = installed_defaults_uri },
        .position = installed_pos,
    }) == .null);
    try std.testing.expect(try client.request("textDocument/rename", .{
        .textDocument = .{ .uri = installed_defaults_uri },
        .position = installed_pos,
        .newName = "http_port",
    }) == .null);
    const installed_only_read = anchor.Position{ .line = 2, .character = 52 };
    try std.testing.expect(try client.request("textDocument/prepareRename", .{
        .textDocument = .{ .uri = tasks_uri },
        .position = installed_only_read,
    }) == .null);
    try std.testing.expect(try client.request("textDocument/rename", .{
        .textDocument = .{ .uri = tasks_uri },
        .position = installed_only_read,
        .newName = "ssh_port",
    }) == .null);
}

test "rename from documents outside the Workspace files returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var workspace_dir = std.testing.tmpDir(.{});
    defer workspace_dir.cleanup();
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();

    const hidden = ".venv/lib/ansible_collections/acme/env/roles/probe/tasks/main.yml";
    const files = [_]struct { path: []const u8, text: []const u8 }{
        .{ .path = "rename-undiscovered-root", .text = "" },
        .{ .path = "roles/web/defaults/main.yml", .text = "---\nweb_only_port: 81\n" },
        .{ .path = "roles/web/tasks/main.yml", .text =
        \\---
        \\- ansible.builtin.debug:
        \\    msg: "{{ web_only_port }}"
        \\
        },
        .{ .path = hidden, .text = "---\n- ansible.builtin.debug:\n    msg: \"{{ web_only_port }}\"\n" },
    };
    for (files) |file| {
        if (std.fs.path.dirname(file.path)) |dir| try workspace_dir.dir.createDirPath(std.testing.io, dir);
        try workspace_dir.dir.writeFile(std.testing.io, .{ .sub_path = file.path, .data = file.text });
    }
    const root = try workspace_dir.dir.realPathFileAlloc(std.testing.io, ".", a);
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var client = try lsp.Client.startWithOptions(
        a,
        binary,
        root,
        deps,
        try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a),
        .{ .collections_path = "", .use_fixture_config = false },
    );
    defer client.deinit();
    _ = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{root}),
        .capabilities = .{},
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "rename-undiscovered-root" },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    try client.notify("initialized", .{});
    try client.waitForIndex();

    // A hidden or virtual-environment document under the root is outside the
    // discovered edit set, so a rename from it could never rewrite its own read.
    const hidden_uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ root, hidden });
    try open(&client, hidden_uri, files[3].text);
    const hidden_position = anchor.Position{ .line = 2, .character = 14 };
    try std.testing.expect(try client.request("textDocument/prepareRename", .{
        .textDocument = .{ .uri = hidden_uri },
        .position = hidden_position,
    }) == .null);
    try std.testing.expect(try client.request("textDocument/rename", .{
        .textDocument = .{ .uri = hidden_uri },
        .position = hidden_position,
        .newName = "web_port",
    }) == .null);
}

test "rename without a session Workspace is refused, not partial" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var workspace_dir = std.testing.tmpDir(.{});
    defer workspace_dir.cleanup();
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();

    // No root marker: the Role and the Playbook that passes its parameter are
    // separate fallback file sets, so neither rename could see the other side.
    const files = [_]struct { path: []const u8, text: []const u8 }{
        .{ .path = "roles/web/defaults/main.yml", .text = "---\nweb_port: 80\n" },
        .{ .path = "roles/web/tasks/main.yml", .text = "---\n- ansible.builtin.debug:\n    msg: \"{{ web_port }}\"\n" },
        .{ .path = "site.yml", .text = "---\n- hosts: all\n  roles:\n    - role: web\n      web_port: 8080\n" },
    };
    for (files) |file| {
        if (std.fs.path.dirname(file.path)) |dir| try workspace_dir.dir.createDirPath(std.testing.io, dir);
        try workspace_dir.dir.writeFile(std.testing.io, .{ .sub_path = file.path, .data = file.text });
    }
    const root = try workspace_dir.dir.realPathFileAlloc(std.testing.io, ".", a);
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var client = try lsp.Client.startWithOptions(
        a,
        binary,
        root,
        deps,
        try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a),
        .{ .collections_path = "", .use_fixture_config = false },
    );
    defer client.deinit();
    _ = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{root}),
        .capabilities = .{},
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "absent-rename-root", .missingGitWarning = false },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    try client.notify("initialized", .{});

    const cursors = [_]struct { path: []const u8, at: anchor.Position }{
        .{ .path = files[0].path, .at = .{ .line = 1, .character = 2 } },
        .{ .path = files[2].path, .at = .{ .line = 4, .character = 8 } },
    };
    for (cursors) |c| {
        const uri = try std.fmt.allocPrint(a, "file://{s}/{s}", .{ root, c.path });
        for (files) |file| if (std.mem.eql(u8, file.path, c.path)) try open(&client, uri, file.text);
        const prep = try client.requestError(
            "textDocument/prepareRename",
            .{ .textDocument = .{ .uri = uri }, .position = c.at },
        );
        try std.testing.expectEqual(
            @as(i64, -32803),
            (lsp.field(prep, "code") orelse return error.MissingErrorCode).integer,
        );
        const ren = try client.requestError(
            "textDocument/rename",
            .{ .textDocument = .{ .uri = uri }, .position = c.at, .newName = "http_port" },
        );
        try std.testing.expectEqual(
            @as(i64, -32803),
            (lsp.field(ren, "code") orelse return error.MissingErrorCode).integer,
        );
    }
}

test "rename rejects Python keywords, supplied names, existing variables, and non-identifier keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/e2e-workspace", a);
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();
    var client = try startIndexed(a, fixture, try home_dir.dir.realPathFileAlloc(std.testing.io, ".", a));
    defer client.deinit();

    const resolver = anchor.Resolver{
        .allocator = a,
        .fixture = fixture,
        .deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a),
    };
    const valid_source = try resolver.cursor(m.cursor(pf_defaults, "<app_port>: 8080"));
    try open(&client, valid_source.uri,
        \\---
        \\release_tag: candidate
        \\app_port: 8080
        \\deployment_enabled: true
        \\"my-var": 1
        \\
    );

    const invalid_new_names = [_][]const u8{
        "class",
        "def",
        "lambda",
        "return",
        "pass",
        "yield",
        "async",
        "await",
        "item",
        "hostvars",
        "inventory_hostname",
        "ansible_host",
        "lookup",
    };
    for (invalid_new_names) |bad_name| {
        const err_obj = try client.requestError("textDocument/rename", .{
            .textDocument = .{ .uri = valid_source.uri },
            .position = valid_source.position,
            .newName = bad_name,
        });
        const code = lsp.field(err_obj, "code") orelse return error.MissingErrorCode;
        try std.testing.expectEqual(@as(i64, -32602), code.integer);
    }

    // Renaming onto an existing variable name (or the current name) is refused.
    for ([_][]const u8{ "release_tag", "deployment_enabled", "app_port" }) |existing_name| {
        const err_obj = try client.requestError("textDocument/rename", .{
            .textDocument = .{ .uri = valid_source.uri },
            .position = valid_source.position,
            .newName = existing_name,
        });
        const code = lsp.field(err_obj, "code") orelse return error.MissingErrorCode;
        try std.testing.expectEqual(@as(i64, -32803), code.integer);
    }

    // A non-identifier YAML key ("my-var") in a Variable file is not renamable.
    const hyphen_pos = anchor.Position{ .line = 4, .character = 3 };
    try std.testing.expect(try client.request("textDocument/prepareRename", .{
        .textDocument = .{ .uri = valid_source.uri },
        .position = hyphen_pos,
    }) == .null);
    try std.testing.expect(try client.request("textDocument/rename", .{
        .textDocument = .{ .uri = valid_source.uri },
        .position = hyphen_pos,
        .newName = "valid_var",
    }) == .null);
}

fn startIndexed(a: Allocator, fixture: []const u8, home: []const u8) !lsp.Client {
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var client = try lsp.Client.start(a, binary, fixture, deps, home);
    errdefer client.deinit();
    _ = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{fixture}),
        .capabilities = .{},
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "fixture-workspace-root" },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    try client.notify("initialized", .{});
    try client.waitForIndex();
    return client;
}

fn open(client: *lsp.Client, uri: []const u8, text: []const u8) !void {
    try client.notify("textDocument/didOpen", .{ .textDocument = .{
        .uri = uri,
        .languageId = "yaml",
        .version = @as(u32, 1),
        .text = text,
    } });
}

fn change(client: *lsp.Client, uri: []const u8, text: []const u8) !void {
    try client.notify("textDocument/didChange", .{
        .textDocument = .{ .uri = uri, .version = @as(u32, 2) },
        .contentChanges = &.{.{ .text = text }},
    });
}

fn range(start_line: u32, start_char: u32, end_line: u32, end_char: u32) anchor.Range {
    return .{
        .start = .{ .line = start_line, .character = start_char },
        .end = .{ .line = end_line, .character = end_char },
    };
}

fn parseWorkspaceEdit(a: Allocator, result: Value, expected_text: []const u8) ![]anchor.Location {
    if (result == .null) return &.{};
    const changes = lsp.field(result, "changes") orelse return error.MissingWorkspaceEditChanges;
    if (changes != .object) return error.InvalidWorkspaceEditChanges;
    var locations = std.array_list.Managed(anchor.Location).init(a);
    var it = changes.object.iterator();
    while (it.next()) |entry| {
        const uri = entry.key_ptr.*;
        if (entry.value_ptr.* != .array) return error.InvalidTextEditArray;
        for (entry.value_ptr.array.items) |edit| {
            const new_text = lsp.field(edit, "newText") orelse return error.MissingTextEditNewText;
            try std.testing.expectEqualStrings(expected_text, new_text.string);
            const r = lsp.field(edit, "range") orelse return error.MissingTextEditRange;
            try locations.append(.{
                .uri = uri,
                .range = try std.json.parseFromValueLeaky(anchor.Range, a, r, .{}),
            });
        }
    }
    return locations.toOwnedSlice();
}

fn applyTextEdits(a: Allocator, text: []const u8, edits: []const Value) ![]const u8 {
    const SpanEdit = struct {
        start: usize,
        end: usize,
        new_text: []const u8,
    };
    var spans = try a.alloc(SpanEdit, edits.len);
    for (edits, 0..) |edit, i| {
        const r = try std.json.parseFromValueLeaky(anchor.Range, a, lsp.field(edit, "range").?, .{});
        const new_text = lsp.field(edit, "newText").?.string;
        spans[i] = .{
            .start = try byteOffsetAt(text, r.start),
            .end = try byteOffsetAt(text, r.end),
            .new_text = new_text,
        };
    }
    std.mem.sort(SpanEdit, spans, {}, struct {
        fn less(_: void, x: SpanEdit, y: SpanEdit) bool {
            return x.start < y.start;
        }
    }.less);
    var out = std.array_list.Managed(u8).init(a);
    var cursor: usize = 0;
    for (spans) |s| {
        try out.appendSlice(text[cursor..s.start]);
        try out.appendSlice(s.new_text);
        cursor = s.end;
    }
    try out.appendSlice(text[cursor..]);
    return out.toOwnedSlice();
}

fn byteOffsetAt(text: []const u8, pos: anchor.Position) !usize {
    var line: u32 = 0;
    var character: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (line == pos.line and character == pos.character) return i;
        const width = try std.unicode.utf8ByteSequenceLength(text[i]);
        const point = try std.unicode.utf8Decode(text[i .. i + width]);
        if (point == '\n') {
            line += 1;
            character = 0;
        } else {
            character += if (point > 0xffff) @as(u32, 2) else 1;
        }
        i += width;
    }
    if (line == pos.line and character == pos.character) return i;
    return error.PositionOutOfBounds;
}

fn expectLocations(expected: []const anchor.Location, actual: []const anchor.Location) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |left, right| {
        try std.testing.expectEqualStrings(left.uri, right.uri);
        try std.testing.expectEqualDeep(left.range, right.range);
    }
}

fn lessLocation(_: void, left: anchor.Location, right: anchor.Location) bool {
    const order = std.mem.order(u8, left.uri, right.uri);
    if (order != .eq) return order == .lt;
    if (left.range.start.line != right.range.start.line) return left.range.start.line < right.range.start.line;
    if (left.range.start.character != right.range.start.character)
        return left.range.start.character < right.range.start.character;
    if (left.range.end.line != right.range.end.line) return left.range.end.line < right.range.end.line;
    return left.range.end.character < right.range.end.character;
}
