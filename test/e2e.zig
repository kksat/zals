//! End-to-end semantic navigation contract. A single zals stdio process sees
//! the checked-in, unmodified Ansible Workspace. Expected results come solely
//! from named cases; marker helpers compute positions, not answers.

const std = @import("std");
const m = @import("e2e/model.zig");
const cases = @import("e2e/cases.zig");
const anchor = @import("e2e/anchor.zig");
const lsp = @import("e2e/client.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

test "navigation contracts across a static Ansible Workspace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/fixtures/e2e-workspace", a);
    const deps = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "test/dependencies", a);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "zig-out/bin/zals", a);
    var temp_home = std.testing.tmpDir(.{});
    defer temp_home.cleanup();
    const home = try temp_home.dir.realPathFileAlloc(std.testing.io, ".", a);

    var client = try lsp.Client.start(a, binary, fixture, deps, home);
    defer client.deinit();
    const root_uri = try std.fmt.allocPrint(a, "file://{s}", .{fixture});
    const init_result = try client.request("initialize", .{
        .processId = @as(?i64, null),
        .rootUri = root_uri,
        .capabilities = .{}, // No position encodings advertised: default UTF-16.
        .initializationOptions = .{ .ansible = .{
            .workspace = .{ .rootMarker = "fixture-workspace-root" },
            .python = .{ .venvPath = "" },
            .validation = .{ .enabled = false, .lint = .{ .enabled = false } },
        } },
    });
    try assertCapabilities(init_result);
    try client.notify("initialized", .{});
    try client.waitForIndex();

    const resolver: anchor.Resolver = .{ .allocator = a, .fixture = fixture, .deps = deps };
    var opened = std.StringHashMap(void).init(a);
    var failed: usize = 0;
    for (cases.all) |case| {
        const passed = runCase(a, &client, resolver, &opened, case) catch |err| {
            std.debug.print("FAIL {s}: {s}\n", .{ case.name, @errorName(err) });
            failed += 1;
            continue;
        };
        if (!passed) failed += 1;
    }
    std.debug.print("Navigation E2E: {d} cases, {d} failures\n", .{ cases.all.len, failed });
    try std.testing.expectEqual(@as(usize, 0), failed);
}

fn assertCapabilities(result: Value) !void {
    const caps = lsp.field(result, "capabilities") orelse return error.MissingCapabilities;
    const provider_caps = [_][]const u8{
        "definitionProvider",
        "implementationProvider",
        "referencesProvider",
        "hoverProvider",
    };
    for (provider_caps) |name| {
        const value = lsp.field(caps, name) orelse {
            std.debug.print("Missing navigation capability: {s}\n", .{name});
            return error.MissingCapability;
        };
        if (value != .bool or !value.bool) return error.DisabledNavigationCapability;
    }
    const rename = lsp.field(caps, "renameProvider") orelse return error.MissingRenameCapability;
    const prepare = lsp.field(rename, "prepareProvider") orelse return error.MissingPrepareRenameCapability;
    if (prepare != .bool or !prepare.bool) return error.DisabledPrepareRenameCapability;
    // An absent positionEncoding also means UTF-16 by the LSP protocol.
    if (lsp.field(caps, "positionEncoding")) |encoding| {
        if (encoding != .string or !std.mem.eql(u8, encoding.string, "utf-16")) {
            return error.UnexpectedPositionEncoding;
        }
    }
}

fn runCase(
    a: Allocator,
    client: *lsp.Client,
    resolver: anchor.Resolver,
    opened: *std.StringHashMap(void),
    case: m.Case,
) !bool {
    const source = try resolver.cursor(case.from);
    // LSP navigation is requested from an open document. Each source is
    // opened once with its unchanged on-disk contents; there are no edits or
    // file-watcher events in this suite.
    if (!opened.contains(case.from.path)) {
        try client.notify("textDocument/didOpen", .{ .textDocument = .{
            .uri = source.uri,
            .languageId = if (std.mem.endsWith(u8, case.from.path, ".j2")) "jinja2" else "yaml",
            .version = @as(u32, 1),
            .text = try resolver.readText(case.from.path),
        } });
        try opened.put(case.from.path, {});
    }
    const document = .{ .uri = source.uri };
    const result = switch (case.method) {
        .references => try client.request("textDocument/references", .{
            .textDocument = document,
            .position = source.position,
            .context = .{ .includeDeclaration = case.include_declaration },
        }),
        .definition => try client.request("textDocument/definition", .{
            .textDocument = document,
            .position = source.position,
        }),
        .implementation => try client.request("textDocument/implementation", .{
            .textDocument = document,
            .position = source.position,
        }),
        .hover => try client.request("textDocument/hover", .{
            .textDocument = document,
            .position = source.position,
        }),
        .prepare_rename => try client.request("textDocument/prepareRename", .{
            .textDocument = document,
            .position = source.position,
        }),
        .rename => try client.request("textDocument/rename", .{
            .textDocument = document,
            .position = source.position,
            .newName = case.new_name,
        }),
    };
    const actual = switch (case.method) {
        .hover, .prepare_rename => try parseHoverLocations(a, result, source.uri),
        .rename => try parseRenameLocations(a, result, case.new_name),
        else => try parseLocations(a, result),
    };
    const extra_matches = switch (case.method) {
        .hover => try hoverMatches(result, case),
        .prepare_rename => try prepareRenameMatches(result, case),
        else => true,
    };
    const expected = try a.alloc(anchor.Location, case.expected.len);
    for (case.expected, 0..) |location, i| expected[i] = try resolver.location(location);
    if (case.method == .references or case.method == .rename) {
        std.mem.sort(anchor.Location, actual, {}, locationLessThan);
        std.mem.sort(anchor.Location, expected, {}, locationLessThan);
    }
    if (locationsEqual(actual, expected) and extra_matches) return true;

    std.debug.print("FAIL {s} ({s}, includeDeclaration={}):\n", .{
        case.name, @tagName(case.method), case.include_declaration,
    });
    std.debug.print("  expected ({d}):\n", .{expected.len});
    for (expected) |location| printLocation(resolver, location);
    std.debug.print("  actual ({d}):\n", .{actual.len});
    for (actual) |location| printLocation(resolver, location);
    return false;
}

fn parseHoverLocations(a: Allocator, result: Value, uri: []const u8) ![]anchor.Location {
    if (result == .null) return &.{};
    const range = lsp.field(result, "range") orelse return error.MissingHoverRange;
    const locations = try a.alloc(anchor.Location, 1);
    locations[0] = .{ .uri = uri, .range = .{
        .start = try parsePosition(lsp.field(range, "start") orelse return error.MissingRangeStart),
        .end = try parsePosition(lsp.field(range, "end") orelse return error.MissingRangeEnd),
    } };
    return locations;
}

fn hoverMatches(result: Value, case: m.Case) !bool {
    if (result == .null) return case.expected.len == 0;
    const contents = lsp.field(result, "contents") orelse return error.MissingHoverContents;
    const kind = lsp.field(contents, "kind") orelse return error.MissingMarkupKind;
    if (kind != .string or !std.mem.eql(u8, kind.string, "markdown")) return error.InvalidMarkupKind;
    const value = lsp.field(contents, "value") orelse return error.MissingMarkupValue;
    if (value != .string) return error.InvalidMarkupValue;
    for (case.markdown_contains) |excerpt| {
        if (std.mem.indexOf(u8, value.string, excerpt) == null) {
            std.debug.print("  missing hover excerpt: {s}\n  actual hover: {s}\n", .{ excerpt, value.string });
            return false;
        }
    }
    for (case.markdown_excludes) |excerpt| {
        if (std.mem.indexOf(u8, value.string, excerpt) != null) {
            std.debug.print("  unexpected hover excerpt: {s}\n  actual hover: {s}\n", .{ excerpt, value.string });
            return false;
        }
    }
    return true;
}

fn prepareRenameMatches(result: Value, case: m.Case) !bool {
    if (result == .null) return case.expected.len == 0;
    const placeholder = lsp.field(result, "placeholder") orelse return error.MissingPrepareRenamePlaceholder;
    if (placeholder != .string) return error.InvalidPrepareRenamePlaceholder;
    if (!std.mem.eql(u8, placeholder.string, case.placeholder)) {
        std.debug.print(
            "  expected placeholder: {s}\n  actual placeholder: {s}\n",
            .{ case.placeholder, placeholder.string },
        );
        return false;
    }
    return true;
}

fn parseRenameLocations(a: Allocator, result: Value, expected_text: []const u8) ![]anchor.Location {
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
            if (new_text != .string or !std.mem.eql(u8, new_text.string, expected_text)) {
                return error.UnexpectedTextEditNewText;
            }
            const range = lsp.field(edit, "range") orelse return error.MissingTextEditRange;
            try locations.append(.{ .uri = uri, .range = .{
                .start = try parsePosition(lsp.field(range, "start") orelse return error.MissingRangeStart),
                .end = try parsePosition(lsp.field(range, "end") orelse return error.MissingRangeEnd),
            } });
        }
    }
    return locations.toOwnedSlice();
}

fn parseLocations(a: Allocator, result: Value) ![]anchor.Location {
    switch (result) {
        .null => return &.{},
        .array => |items| {
            const locations = try a.alloc(anchor.Location, items.items.len);
            for (items.items, 0..) |item, i| locations[i] = try parseLocation(item);
            return locations;
        },
        .object => {
            const locations = try a.alloc(anchor.Location, 1);
            locations[0] = try parseLocation(result);
            return locations;
        },
        else => return error.InvalidLocationResult,
    }
}

fn parseLocation(value: Value) !anchor.Location {
    const uri = lsp.field(value, "uri") orelse return error.MissingLocationUri;
    if (uri != .string) return error.InvalidLocationUri;
    const range = lsp.field(value, "range") orelse return error.MissingLocationRange;
    return .{ .uri = uri.string, .range = .{
        .start = try parsePosition(lsp.field(range, "start") orelse return error.MissingRangeStart),
        .end = try parsePosition(lsp.field(range, "end") orelse return error.MissingRangeEnd),
    } };
}

fn parsePosition(value: Value) !anchor.Position {
    const line = lsp.field(value, "line") orelse return error.MissingLine;
    const character = lsp.field(value, "character") orelse return error.MissingCharacter;
    if (line != .integer or character != .integer) return error.InvalidPosition;
    return .{
        .line = std.math.cast(u32, line.integer) orelse return error.InvalidPosition,
        .character = std.math.cast(u32, character.integer) orelse return error.InvalidPosition,
    };
}

fn locationsEqual(left: []const anchor.Location, right: []const anchor.Location) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        if (!std.mem.eql(u8, a.uri, b.uri) or
            a.range.start.line != b.range.start.line or
            a.range.start.character != b.range.start.character or
            a.range.end.line != b.range.end.line or
            a.range.end.character != b.range.end.character) return false;
    }
    return true;
}

fn locationLessThan(_: void, a: anchor.Location, b: anchor.Location) bool {
    const order = std.mem.order(u8, a.uri, b.uri);
    if (order != .eq) return order == .lt;
    if (a.range.start.line != b.range.start.line) return a.range.start.line < b.range.start.line;
    if (a.range.start.character != b.range.start.character) return a.range.start.character < b.range.start.character;
    if (a.range.end.line != b.range.end.line) return a.range.end.line < b.range.end.line;
    return a.range.end.character < b.range.end.character;
}

fn printLocation(resolver: anchor.Resolver, location: anchor.Location) void {
    const uri = location.uri;
    const fixture_prefix = std.fmt.allocPrint(resolver.allocator, "file://{s}/", .{resolver.fixture}) catch unreachable;
    const deps_prefix = std.fmt.allocPrint(resolver.allocator, "file://{s}/", .{resolver.deps}) catch unreachable;
    var display = uri;
    if (std.mem.startsWith(u8, uri, fixture_prefix)) {
        display = uri[fixture_prefix.len..];
    } else if (std.mem.startsWith(u8, uri, deps_prefix)) {
        display = uri[deps_prefix.len..];
    }
    std.debug.print("    {s} {d}:{d}–{d}:{d}\n", .{
        display,                 location.range.start.line,    location.range.start.character,
        location.range.end.line, location.range.end.character,
    });
}
