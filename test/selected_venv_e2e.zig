//! Black-box selected-venv contracts. Ordinary static fixtures, explicit
//! expected files, and stdio LSP only: no service imports or fixture edits.
const std = @import("std");
const lsp = @import("e2e/client.zig");
const anchor = @import("e2e/anchor.zig");
const model = @import("e2e/model.zig");
const ansible_doc = @import("e2e/ansible_doc.zig");
const Value = std.json.Value;

const Session = struct {
    arena: *std.heap.ArenaAllocator,
    home: std.testing.TmpDir,
    client: lsp.Client,
    resolver: anchor.Resolver,
    method_token: i64,

    fn start(venv: []const u8, options: lsp.Client.StartOptions) !Session {
        const arena = try std.testing.allocator.create(std.heap.ArenaAllocator);
        errdefer std.testing.allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const fixture = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/selected-venv", a);
        const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
        var home = std.testing.tmpDir(.{});
        errdefer home.cleanup();
        var client = try lsp.Client.startWithOptions(
            a,
            binary,
            fixture,
            fixture,
            try home.dir.realPathFileAlloc(std.testing.io, ".", a),
            options,
        );
        errdefer client.deinit();
        const initialized = try client.request("initialize", .{
            .processId = @as(?i64, null),
            .rootUri = try std.fmt.allocPrint(a, "file://{s}", .{fixture}),
            .capabilities = .{},
            .initializationOptions = .{ .ansible = .{
                .workspace = .{ .rootMarker = "fixture-workspace-root" },
                .python = .{ .venvPath = venv },
                .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
            } },
        });
        try client.notify("initialized", .{});
        try client.waitForIndex();
        const caps = lsp.field(initialized, "capabilities") orelse return error.MissingCapabilities;
        const semantic = lsp.field(caps, "semanticTokensProvider") orelse return error.MissingSemanticTokens;
        const legend = lsp.field(semantic, "legend") orelse return error.MissingLegend;
        const token_types = lsp.field(legend, "tokenTypes") orelse return error.MissingTokenTypes;
        var method_token: ?i64 = null;
        for (token_types.array.items, 0..) |token, i| {
            if (std.mem.eql(u8, token.string, "method")) method_token = @intCast(i);
        }
        return .{
            .arena = arena,
            .home = home,
            .client = client,
            .resolver = .{ .allocator = a, .fixture = fixture, .deps = fixture },
            .method_token = method_token orelse return error.MissingMethodToken,
        };
    }

    fn deinit(self: *Session) void {
        self.client.deinit();
        self.home.cleanup();
        self.arena.deinit();
        std.testing.allocator.destroy(self.arena);
    }

    fn selectVenv(self: *Session, venv: []const u8) !void {
        try self.client.notify("workspace/didChangeConfiguration", .{ .settings = .{ .ansible = .{
            .workspace = .{ .rootMarker = "fixture-workspace-root" },
            .python = .{ .venvPath = venv },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } } });
    }

    fn at(self: *Session, method: []const u8, from: model.Anchor) !Value {
        const source = try self.resolver.cursor(from);
        try self.client.notify("textDocument/didOpen", .{ .textDocument = .{
            .uri = source.uri,
            .languageId = "ansible",
            .version = @as(u32, 1),
            .text = try self.resolver.readText(from.path),
        } });
        return self.client.request(method, .{ .textDocument = .{ .uri = source.uri }, .position = source.position });
    }

    fn definition(self: *Session, from: model.Anchor, expected_file: []const u8) !void {
        const result = try self.at("textDocument/definition", from);
        const expected = try self.resolver.location(model.fileStart(expected_file));
        const actual = if (result == .array and result.array.items.len == 1) result.array.items[0] else result;
        const uri = lsp.field(actual, "uri") orelse {
            std.debug.print("Expected definition {s}, got {s}\n", .{ expected_file, @tagName(result) });
            return error.MissingDefinition;
        };
        try std.testing.expectEqualStrings(expected.uri, uri.string);
        const range = lsp.field(actual, "range") orelse return error.MissingRange;
        for ([_][]const u8{ "start", "end" }) |edge| {
            const pos = lsp.field(range, edge) orelse return error.MissingPosition;
            try std.testing.expectEqual(@as(i64, 0), (lsp.field(pos, "line") orelse return error.MissingLine).integer);
            try std.testing.expectEqual(
                @as(i64, 0),
                (lsp.field(pos, "character") orelse return error.MissingCharacter).integer,
            );
        }
    }

    fn missing(self: *Session, from: model.Anchor) !void {
        const result = try self.at("textDocument/definition", from);
        try std.testing.expect(result == .null or (result == .array and result.array.items.len == 0));
    }

    fn hoverExact(self: *Session, from: model.Anchor, expected: []const u8) !void {
        const result = try self.at("textDocument/hover", from);
        const contents = lsp.field(result, "contents") orelse return error.MissingHover;
        const value = lsp.field(contents, "value") orelse return error.MissingHoverText;
        try std.testing.expectEqualStrings(expected, value.string);
    }

    fn hover(self: *Session, from: model.Anchor, expected: []const u8) !void {
        const result = try self.at("textDocument/hover", from);
        const contents = lsp.field(result, "contents") orelse return error.MissingHover;
        const value = lsp.field(contents, "value") orelse return error.MissingHoverText;
        if (std.mem.indexOf(u8, value.string, expected) == null) {
            std.debug.print("Expected hover containing {s}, got {s}\n", .{ expected, value.string });
            return error.WrongHover;
        }
    }
};

test "direct ansible_collections environment path resolves the dependency with venv disabled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const direct = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        "test/fixtures/selected-venv/.venv/ansible_collections",
        arena.allocator(),
    );
    var session = try Session.start("", .{ .collections_path = direct });
    defer session.deinit();
    const from = model.cursor("site.yml", "    - <fixture.root>");
    try session.definition(from, ".venv/ansible_collections/fixture/root/galaxy.yml");
    try session.hoverExact(from,
        \\# Selected root collection
        \\
        \\Collection installed directly into the selected environment root.
        \\
    );
}

test "relative direct collection paths retain server cwd meaning for navigation and modules" {
    try ansible_doc.requireUsable();
    var session = try Session.start(
        "",
        .{ .collections_path = "test/fixtures/selected-venv/.venv/ansible_collections", .use_fixture_config = false },
    );
    defer session.deinit();
    const collection = model.cursor("configs/direct/site.yml", "    - <fixture.root>\n");
    try session.definition(collection, ".venv/ansible_collections/fixture/root/galaxy.yml");
    try session.hoverExact(collection,
        \\# Selected root collection
        \\
        \\Collection installed directly into the selected environment root.
        \\
    );
    try session.definition(model.cursor("configs/direct/site.yml", "    - role: fixture.root.<probe>"),
        \\.venv/ansible_collections/fixture/root/roles/probe/tasks/main.yml
    );
    const module = model.cursor("configs/direct/site.yml", "    - fixture.root.<probe>:");
    try session.definition(module, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(module, "Selected root module documentation");
}

test "nearest config can name ansible_collections directly with venv disabled" {
    try ansible_doc.requireUsable();
    var session = try Session.start("", .{ .collections_path = "", .use_fixture_config = false });
    defer session.deinit();
    const collection = model.cursor("configs/direct/site.yml", "    - <fixture.root>\n");
    try session.definition(collection, ".venv/ansible_collections/fixture/root/galaxy.yml");
    try session.hoverExact(collection,
        \\# Selected root collection
        \\
        \\Collection installed directly into the selected environment root.
        \\
    );
    try session.definition(model.cursor("configs/direct/site.yml", "    - role: fixture.root.<probe>"),
        \\.venv/ansible_collections/fixture/root/roles/probe/tasks/main.yml
    );
    const module = model.cursor("configs/direct/site.yml", "    - fixture.root.<probe>:");
    try session.definition(module, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(module, "Selected root module documentation");
}

test "direct collection aliases preserve path order and do not duplicate module completions" {
    try ansible_doc.requireUsable();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/selected-venv/.venv", a);
    const other = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/selected-venv/other-env", a);
    {
        // The direct entry must remain first when deduplicated with its parent,
        // rather than letting the intervening dependency take precedence.
        const paths = try std.fmt.allocPrint(a, "{s}/ansible_collections{c}{s}{c}{s}{c}{s}/ansible_collections", .{
            root, std.fs.path.delimiter, other, std.fs.path.delimiter, root, std.fs.path.delimiter, root,
        });
        var session = try Session.start("", .{ .collections_path = paths, .use_fixture_config = false });
        defer session.deinit();
        const collection = model.cursor("site.yml", "    - <fixture.root>");
        try session.definition(collection, ".venv/ansible_collections/fixture/root/galaxy.yml");
        try session.hoverExact(collection,
            \\# Selected root collection
            \\
            \\Collection installed directly into the selected environment root.
            \\
        );
        const module = model.cursor("site.yml", "      fixture.root.<probe>:");
        try session.definition(module, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
        try session.hover(module, "Selected root module documentation");
        const result = try session.at(
            "textDocument/completion",
            model.cursor("completion.yml", "      <module_choice>:"),
        );
        const items = lsp.field(result, "items") orelse return error.MissingCompletions;
        // The unresolved redirect is intentionally absent from ansible-doc's
        // catalog: it exercises filesystem module discovery, not just docs.
        for ([_][]const u8{ "fixture.root.probe", "fixture.root.unresolved_probe" }) |expected| {
            var count: usize = 0;
            for (items.array.items) |item| {
                const label = lsp.field(item, "label") orelse return error.MissingCompletionLabel;
                if (std.mem.eql(u8, label.string, expected)) count += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), count);
        }
    }
    {
        const paths = try std.fmt.allocPrint(a, "{s}/ansible_collections/{c}{s}{c}{s}", .{
            other, std.fs.path.delimiter, root, std.fs.path.delimiter, other,
        });
        var session = try Session.start("", .{ .collections_path = paths, .use_fixture_config = false });
        defer session.deinit();
        const collection = model.cursor("configs/direct/site.yml", "    - <fixture.root>\n");
        try session.definition(collection, "other-env/ansible_collections/fixture/root/galaxy.yml");
        try session.hoverExact(collection, "# Other selected root collection\n");
        const module = model.cursor("configs/direct/site.yml", "    - fixture.root.<probe>:");
        try session.definition(module, "other-env/ansible_collections/fixture/root/plugins/modules/probe.py");
        try session.hover(module, "Other environment module documentation");
    }
}

test "selected venv includes every POSIX site-packages alongside its root" {
    var session = try Session.start(".venv", .{});
    defer session.deinit();
    try session.definition(model.cursor("layouts.yml", "    - <fixture.posix>\n"),
        \\.venv/lib/python3.12/site-packages/ansible_collections/fixture/posix/galaxy.yml
    );
    try session.definition(model.cursor("layouts.yml", "    - <fixture.posix_next>"),
        \\.venv/lib/python3.13/site-packages/ansible_collections/fixture/posix_next/galaxy.yml
    );
}

test "selected Windows venv includes root before site-packages" {
    var session = try Session.start("windows-env", .{});
    defer session.deinit();
    try session.definition(model.cursor("layouts.yml", "    - <fixture.windows>"),
        \\windows-env/Lib/site-packages/ansible_collections/fixture/windows/galaxy.yml
    );
    try session.definition(model.cursor("site.yml", "    - <fixture.root>"),
        \\windows-env/ansible_collections/fixture/root/galaxy.yml
    );
}

test "selected venv root collection definition and hover" {
    var session = try Session.start(".venv", .{});
    defer session.deinit();
    const from = model.cursor("site.yml", "    - <fixture.root>");
    try session.definition(from, ".venv/ansible_collections/fixture/root/galaxy.yml");
    try session.hover(from, "# Selected root collection");
    try session.missing(model.cursor("selection.yml", "    - <fixture.unselected>"));
}

test "selected venv root module definition and hover use the file's collections paths" {
    try ansible_doc.requireUsable();
    var session = try Session.start(".venv", .{});
    defer session.deinit();
    const from = model.cursor("site.yml", "      fixture.root.<probe>:");
    try session.definition(from, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(from, "Selected root module documentation");
}

test "module completion discovers modules on the effective selected venv paths" {
    var session = try Session.start(".venv", .{});
    defer session.deinit();
    const result = try session.at("textDocument/completion", model.cursor("completion.yml", "      <module_choice>:"));
    const items = lsp.field(result, "items") orelse return error.MissingCompletions;
    var found = false;
    for (items.array.items) |item| {
        const label = lsp.field(item, "label") orelse return error.MissingCompletionLabel;
        if (std.mem.eql(u8, label.string, "fixture.root.probe")) found = true;
    }
    if (!found) return error.MissingSelectedVenvModuleCompletion;
}

test "completion resolve retains the originating file's selected venv paths" {
    try ansible_doc.requireUsable();
    var session = try Session.start(".venv", .{});
    defer session.deinit();
    const result = try session.at("textDocument/completion", model.cursor("completion.yml", "      <module_choice>:"));
    const items = lsp.field(result, "items") orelse return error.MissingCompletions;
    for (items.array.items) |item| {
        const label = lsp.field(item, "label") orelse return error.MissingCompletionLabel;
        if (!std.mem.eql(u8, label.string, "fixture.root.probe")) continue;
        const resolved = try session.client.request("completionItem/resolve", item);
        const documentation = lsp.field(resolved, "documentation") orelse return error.MissingResolvedDocumentation;
        try std.testing.expectEqualStrings(
            "Selected root module documentation",
            (lsp.field(documentation, "value") orelse return error.MissingResolvedText).string,
        );
        return;
    }
    return error.MissingSelectedVenvModuleCompletion;
}

test "selected venv module options receive schema-aware semantic tokens" {
    try ansible_doc.requireUsable();
    var session = try Session.start(".venv", .{});
    defer session.deinit();
    const option = model.cursor("site.yml", "        <message>: root");
    const expected = try session.resolver.location(model.span(option.path, option.snippet));
    const result = try session.at("textDocument/semanticTokens/full", option);
    const data = lsp.field(result, "data") orelse return error.MissingTokenData;
    var line: i64 = 0;
    var character: i64 = 0;
    var i: usize = 0;
    while (i + 4 < data.array.items.len) : (i += 5) {
        const delta_line = data.array.items[i].integer;
        line += delta_line;
        const delta_character = data.array.items[i + 1].integer;
        character = if (delta_line == 0) character + delta_character else delta_character;
        if (line == expected.range.start.line and character == expected.range.start.character) {
            try std.testing.expectEqual(@as(i64, 7), data.array.items[i + 2].integer);
            try std.testing.expectEqual(session.method_token, data.array.items[i + 3].integer);
            return;
        }
    }
    return error.MissingOptionToken;
}

test "relative environment collections paths keep server cwd meaning in doc subprocesses" {
    try ansible_doc.requireUsable();
    var session = try Session.start(
        "",
        .{ .collections_path = "test/fixtures/selected-venv/.venv", .use_fixture_config = false },
    );
    defer session.deinit();
    const from = model.cursor("configs/b/site.yml", "    - fixture.root.<probe>:");
    try session.definition(from, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(from, "Selected root module documentation");
}

test "module docs stay isolated across Workspaces and changes of selected environment" {
    try ansible_doc.requireUsable();
    var session = try Session.start(".venv", .{});
    defer session.deinit();
    const parent = model.cursor("site.yml", "      fixture.root.<probe>:");
    try session.definition(parent, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(parent, "Selected root module documentation");

    const nested_uri = try std.fmt.allocPrint(
        session.arena.allocator(),
        "file://{s}/nested",
        .{session.resolver.fixture},
    );
    session.client.index_ready = false;
    try session.client.notify("workspace/didChangeWorkspaceFolders", .{ .event = .{
        .added = &.{.{ .uri = nested_uri, .name = "nested" }},
        .removed = &.{},
    } });
    try session.client.waitForIndex();
    const nested = model.cursor("nested/site.yml", "    - fixture.root.<probe>:");
    try session.definition(nested, "nested/.venv/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(nested, "Nested Workspace module documentation");
    try session.definition(parent, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");

    try session.selectVenv("other-env");
    try session.definition(parent, "other-env/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(parent, "Other environment module documentation");
    try session.selectVenv("");
    // Workspace fallback's adjacent collection has no probe module. With the
    // venv disabled the selected dependency must not remain in the docs cache.
    try session.missing(parent);
    try session.selectVenv(".venv");
    try session.definition(parent, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(parent, "Selected root module documentation");
}

test "module docs use nearest per-file ansible.cfg without cross-file cache contamination" {
    try ansible_doc.requireUsable();
    var session = try Session.start("", .{ .collections_path = "", .use_fixture_config = false });
    defer session.deinit();
    const configured = model.cursor("site.yml", "      fixture.root.<probe>:");
    try session.definition(configured, "configured/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(configured, "Configured path module documentation");
    const first = model.cursor("configs/a/site.yml", "    - fixture.root.<probe>:");
    const second = model.cursor("configs/b/site.yml", "    - fixture.root.<probe>:");
    try session.definition(first, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(first, "Selected root module documentation");
    try session.definition(second, "other-env/ansible_collections/fixture/root/plugins/modules/probe.py");
    try session.hover(second, "Other environment module documentation");
    try session.definition(first, ".venv/ansible_collections/fixture/root/plugins/modules/probe.py");
}

// These characterize preserved selection/precedence contracts (already green),
// rather than pretending they reproduce another defect.
test "venv selection, empty disable, CLI override, and path precedence are preserved" {
    const from = model.cursor("selection.yml", "    - <fixture.root>");
    {
        var s = try Session.start("other-env", .{});
        defer s.deinit();
        try s.definition(from, "other-env/ansible_collections/fixture/root/galaxy.yml");
        try s.missing(model.cursor("layouts.yml", "    - <fixture.windows>"));
    }
    {
        var s = try Session.start(".venv", .{ .venv_override = "other-env" });
        defer s.deinit();
        try s.definition(from, "other-env/ansible_collections/fixture/root/galaxy.yml");
    }
    {
        var s = try Session.start("", .{});
        defer s.deinit();
        try s.missing(model.cursor("layouts.yml", "    - <fixture.windows>"));
        try s.missing(model.cursor("selection.yml", "    - <fixture.unselected>"));
    }
    {
        var s = try Session.start(".venv", .{ .collections_path = "", .use_fixture_config = false });
        defer s.deinit();
        try s.definition(from, "configured/ansible_collections/fixture/root/galaxy.yml");
        try s.definition(model.cursor("adjacent/site.yml", "    - <fixture.root>"),
            \\adjacent/collections/ansible_collections/fixture/root/galaxy.yml
        );
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const absolute_venv = try std.Io.Dir.cwd().realPathFileAlloc(
            std.testing.io,
            "test/fixtures/selected-venv/other-env",
            arena.allocator(),
        );
        var s = try Session.start(absolute_venv, .{});
        defer s.deinit();
        try s.definition(from, "other-env/ansible_collections/fixture/root/galaxy.yml");
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const env_path = try std.Io.Dir.cwd().realPathFileAlloc(
            std.testing.io,
            "test/fixtures/selected-venv/adjacent/collections",
            arena.allocator(),
        );
        var s = try Session.start(".venv", .{ .collections_path = env_path });
        defer s.deinit();
        try s.definition(from, "adjacent/collections/ansible_collections/fixture/root/galaxy.yml");
    }
}
