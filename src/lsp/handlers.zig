//! Request and notification handlers.

const std = @import("std");
const fsio = @import("../fsio.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json_util = @import("json_util.zig");
const encode = @import("encode.zig");
const capabilities = @import("capabilities.zig");
const sync = @import("sync.zig");
const navigation = @import("navigation.zig");
const Server = @import("server.zig").Server;
const Document = @import("../workspace/document.zig").Document;
const providers = @import("../providers/root.zig");
const cursor = @import("../cursor.zig");
const Context = @import("../queries/context.zig").Context;
const SessionConfig = @import("../workspace/session.zig").Config;
const variables = @import("../variables/root.zig");

pub fn handleRequest(self: *Server, a: Allocator, id: Value, method: []const u8, params: Value) !void {
    if (std.mem.eql(u8, method, "initialize")) return onInitialize(self, a, id, params);
    if (std.mem.eql(u8, method, "shutdown")) {
        self.shutdown_requested = true;
        return self.sendResult(a, id, Value.null);
    }

    // Lifecycle requests above are writers. Remaining requests
    // share a lazy lease through response encoding and enqueueing; nested
    // Workspace/role/collection reads borrow one revision. Notifications
    // run separately, so documents, roots, settings and the selected venv also
    // remain stable without copying them into a second snapshot.
    var lease = self.index.acquireQuery(!self.watching_files);
    defer lease.release();
    // Holding the navigation context is holding the lease.
    var context = try self.navigationContext(a, &lease);

    if (std.mem.eql(u8, method, "textDocument/completion"))
        return self.sendResult(a, id, try completionResult(&context, params));
    if (std.mem.eql(u8, method, "completionItem/resolve"))
        return self.sendResult(a, id, try resolveResult(self, &context, params));
    if (std.mem.eql(u8, method, "textDocument/hover"))
        return self.sendResult(a, id, try navigation.result(&context, .hover, params));
    if (std.mem.eql(u8, method, "textDocument/definition"))
        return self.sendResult(a, id, try navigation.result(&context, .definition, params));
    if (std.mem.eql(u8, method, "textDocument/implementation"))
        return self.sendResult(a, id, try navigation.result(&context, .implementation, params));
    if (std.mem.eql(u8, method, "textDocument/references")) {
        const locs = try navigation.referencesLocations(&context, params);
        if (locs) |items| return self.sendResultLocations(id, items);
        return self.sendResult(a, id, Value.null);
    }
    if (std.mem.eql(u8, method, "textDocument/prepareRename")) {
        if (self.index.isScanning()) return sendIndexScanning(self, a, id);
        const result = navigation.result(&context, .prepare_rename, params) catch |err|
            return self.sendError(a, id, -32803, renameRefusal(err) orelse return err);
        return self.sendResult(a, id, result);
    }
    if (std.mem.eql(u8, method, "textDocument/rename")) {
        const new_name = json_util.string(params, "newName") orelse
            return self.sendError(a, id, -32602, "invalid variable name");
        if (!variables.jinja.isValidIdentifier(new_name) or variables.supplied.isSupplied(new_name))
            return self.sendError(a, id, -32602, "invalid variable name");
        if (self.index.isScanning()) return sendIndexScanning(self, a, id);
        const edit = navigation.result(&context, .rename, params) catch |err|
            return self.sendError(a, id, -32803, renameRefusal(err) orelse return err);
        return self.sendResult(a, id, edit);
    }
    if (std.mem.eql(u8, method, "textDocument/semanticTokens/full"))
        return self.sendResult(a, id, try semanticResult(&context, params));
    if (std.mem.eql(u8, method, "textDocument/documentSymbol"))
        return self.sendResult(a, id, try providers.document_symbols.documentSymbol(self, a, params));
    if (std.mem.eql(u8, method, "workspace/symbol"))
        return self.sendResult(a, id, try providers.workspace_symbols.workspaceSymbol(&context, params));
    if (std.mem.eql(u8, method, "textDocument/codeAction"))
        return self.sendResult(a, id, try providers.code_actions.codeActions(self, a, params));
    return self.sendError(a, id, -32601, "method not found");
}

pub fn handleNotification(self: *Server, a: Allocator, method: []const u8, params: Value) !void {
    if (std.mem.eql(u8, method, "initialized")) {
        self.initialized = true;
        self.contextual_docs.base = &self.docs;
        self.docs_service.start(&self.docs, self.pool);
        try self.registerFileWatchers(a);
        try self.applySession(a, .ready);
        return;
    }
    if (std.mem.eql(u8, method, "exit")) {
        self.running = false;
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didOpen")) return sync.didOpen(self, a, params);
    if (std.mem.eql(u8, method, "textDocument/didChange")) return sync.didChange(self, a, params);
    if (std.mem.eql(u8, method, "textDocument/didClose")) return sync.didClose(self, a, params);
    if (std.mem.eql(u8, method, "textDocument/didSave")) return sync.didSave(self, a, params);
    if (std.mem.eql(u8, method, "workspace/didChangeConfiguration")) {
        try self.settings.update(params);
        try self.applySession(a, .{ .config_changed = SessionConfig.from(&self.settings) });
        providers.validation.reloadAndRevalidateAll(self, a) catch {};
        return;
    }
    if (std.mem.eql(u8, method, "workspace/didChangeWorkspaceFolders")) {
        return sync.didChangeWorkspaceFolders(self, a, params);
    }
    if (std.mem.eql(u8, method, "workspace/didChangeWatchedFiles")) {
        return sync.didChangeWatchedFiles(self, a, params);
    }
    // Unknown notifications are ignored, per the LSP spec.
}

/// Partial Workspace results are acceptable for navigation, not for rename:
/// an edit that misses unindexed reads breaks them (LSP RequestFailed).
fn sendIndexScanning(self: *Server, a: Allocator, id: Value) !void {
    return self.sendError(a, id, -32803, "Workspace index is still loading; retry rename when it is ready");
}

/// Rename refusals the user can act on, reported as LSP RequestFailed.
fn renameRefusal(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.RenameNeedsWorkspace =>
        \\cannot rename: this file has no Workspace (no root marker such as .git above it), so callers
        \\outside its Role or Playbook would be missed
        ,
        error.VariableAlreadyExists => "cannot rename: a variable with this name already exists in the Workspace",
        else => null,
    };
}

fn documentByUri(context: *const Context, params: Value) ?*Document {
    const td = json_util.field(params, "textDocument") orelse return null;
    const uri = json_util.string(td, "uri") orelse return null;
    return context.document(uri);
}

fn emptyCompletion(a: Allocator) !Value {
    return encode.completionList(a, .{ .items = &.{} });
}

fn completionResult(context: *Context, params: Value) !Value {
    const a = context.allocator;
    const loc = navigation.cursorAt(context.session.documents, params) orelse return emptyCompletion(a);
    if (try providers.collections.completion(context, loc.doc, loc.offset)) |items| {
        return encode.completionList(a, .{ .items = items });
    }
    var opened = cursor.Doc.open(a, loc.doc.bytes()) catch return emptyCompletion(a);
    defer opened.deinit();
    const lib = try context.docsFor(loc.doc.uri);
    const lookup = cursor.fromLibrary(lib);
    const cur = try opened.at(loc.doc.uri, loc.offset, lookup);
    var result = try encode.completionList(a, try providers.completion.list(a, cur, lookup));
    // LSP returns this opaque data unchanged to completionItem/resolve.
    // Preserve document context instead of resolving against a global library.
    var data = json_util.obj(a);
    try data.put("uri", json_util.str(loc.doc.uri));
    if (result.object.getPtr("items")) |items| {
        for (items.array.items) |*item| try item.object.put(a, "data", data.value());
    }
    return result;
}

fn resolveResult(self: *Server, context: *Context, params: Value) !Value {
    const a = context.allocator;
    const label = json_util.string(params, "label") orelse return params;
    const data = json_util.field(params, "data") orelse Value.null;
    const lib = if (json_util.string(data, "uri")) |uri| try context.docsFor(uri) else &self.docs;
    const extra = providers.completion.resolve(a, label, cursor.fromLibrary(lib));
    var obj = switch (params) {
        .object => |o| o,
        else => return params,
    };
    if (extra.detail) |d| try obj.put(a, "detail", json_util.str(d));
    if (extra.documentation) |doc| try obj.put(a, "documentation", try encode.markup(a, doc));
    return .{ .object = obj };
}

fn semanticResult(context: *Context, params: Value) !Value {
    const a = context.allocator;
    const doc = documentByUri(context, params) orelse return encode.semanticTokens(a, &.{});
    const names = documentTaskKeys(a, doc);
    if (names.len == 0) {
        const tokens = try providers.semantic_tokens.collect(a, doc, cursor.emptyDocs());
        return encode.semanticTokens(a, tokens);
    }
    const lib = try context.docsFor(doc.uri);
    lib.prefetchCandidates(a, names);
    const tokens = try providers.semantic_tokens.collect(a, doc, cursor.fromLibrary(lib));
    return encode.semanticTokens(a, tokens);
}

fn documentTaskKeys(a: Allocator, doc: *const Document) []const []const u8 {
    const yaml = @import("../yaml/root.zig");
    var forest = yaml.parse(a, doc.bytes()) catch return &.{};
    defer forest.deinit();
    var names = std.array_list.Managed([]const u8).init(a);
    for (forest.roots) |root| {
        if (!root.isSeq()) continue;
        collectTaskKeys(root, &names);
    }
    if (names.items.len == 0) return &.{};
    var out = std.array_list.Managed([]const u8).init(a);
    for (names.items) |name| {
        if (a.dupe(u8, name)) |copy| out.append(copy) catch {} else |_| {}
    }
    return out.items;
}

fn collectTaskKeys(node: *const @import("../yaml/root.zig").Node, out: *std.array_list.Managed([]const u8)) void {
    const keywords = @import("../yaml/keywords.zig");
    switch (node.kind) {
        .seq => for (node.items) |item| collectTaskKeys(item, out),
        .map => for (node.items) |pair| {
            const key = (pair.key orelse continue).stringValue() orelse continue;
            const structural = keywords.isPlayKeyword(key) or keywords.isBlockKeyword(key);
            const role_or_task = keywords.isRoleKeyword(key) or keywords.isTaskKeyword(key);
            if (!structural and !role_or_task) {
                out.append(key) catch {};
            }
            if (pair.val) |v| {
                if (std.mem.eql(u8, key, "tasks") or std.mem.eql(u8, key, "pre_tasks") or
                    std.mem.eql(u8, key, "post_tasks") or std.mem.eql(u8, key, "handlers") or
                    std.mem.eql(u8, key, "block") or std.mem.eql(u8, key, "rescue") or
                    std.mem.eql(u8, key, "always"))
                {
                    collectTaskKeys(v, out);
                }
            }
        },
        else => {},
    }
}

fn onInitialize(self: *Server, a: Allocator, id: Value, params: Value) !void {
    var encoding_name: []const u8 = "utf-16";
    if (json_util.field(params, "capabilities")) |caps| {
        if (json_util.field(caps, "general")) |general| {
            if (json_util.array(general, "positionEncodings")) |encodings| {
                for (encodings.items) |e| {
                    if (e == .string and std.mem.eql(u8, e.string, "utf-8")) {
                        self.encoding = .utf8;
                        encoding_name = "utf-8";
                        break;
                    }
                }
            }
        }
        // Resource operations the client can apply in a `WorkspaceEdit`.
        if (json_util.field(caps, "workspace")) |workspace| {
            if (json_util.field(workspace, "didChangeWatchedFiles")) |w| {
                self.can_watch_files = json_util.boolean(w, "dynamicRegistration") orelse false;
            }
            if (json_util.field(workspace, "workspaceEdit")) |we| {
                if (json_util.array(we, "resourceOperations")) |ops| {
                    for (ops.items) |op| {
                        if (op == .string and std.mem.eql(u8, op.string, "create")) {
                            self.supports_create_file = true;
                            break;
                        }
                    }
                }
            }
        }
    }
    self.documents.encoding = self.encoding;

    // Initialization options may carry settings. Apply them before resolving
    // Workspaces so a disabled missing-git warning is already in effect.
    if (json_util.field(params, "initializationOptions")) |opts| {
        self.settings.update(opts) catch {};
    }

    var opened = std.array_list.Managed([]const u8).init(a);
    if (json_util.array(params, "workspaceFolders")) |folders| {
        for (folders.items) |f| {
            if (json_util.string(f, "uri")) |uri| try opened.append(uri);
        }
    } else if (json_util.string(params, "rootUri")) |uri| {
        try opened.append(uri);
    }
    const has_folders = opened.items.len > 0;
    try self.applySession(
        a,
        .{ .initialize = .{ .folders = opened.items, .config = SessionConfig.from(&self.settings) } },
    );

    var result = json_util.obj(a);
    try result.put("capabilities", try capabilities.build(a, encoding_name, has_folders));
    var info = json_util.obj(a);
    try info.put("name", json_util.str("zals"));
    try info.put("version", json_util.str("0.0.0"));
    try result.put("serverInfo", .{ .object = info.map });

    try self.sendResult(a, id, .{ .object = result.map });
}

test "removed refresh leaves settings and Workspaces unchanged (ADR-0043)" {
    const testing = std.testing;
    const Transport = @import("transport.zig").Transport;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(std.testing.io, "workspace-marker", .{})).close(fsio.get());
    const output = try tmp.dir.createFile(std.testing.io, "messages", .{ .read = true });
    defer output.close(fsio.get());
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const root_uri = try @import("../paths.zig").pathToUri(a, root_path);
    const ids = [_]Value{ .{ .integer = 0 }, json_util.str("refresh") };
    {
        var server = try Server.init(testing.allocator, Transport.init(std.testing.io, output, output), null);
        defer server.deinit(); // Flush the writer before inspecting the wire output.
        var params = try std.json.parseFromSliceLeaky(Value, a,
            \\{"initializationOptions":{"ansible":{"workspace":{"rootMarker":"workspace-marker"},
            \\"python":{"venvPath":"custom-venv"},"validation":{"enabled":false}}}}
        , .{});
        try params.object.put(a, "rootUri", json_util.str(root_uri));
        try handleRequest(&server, a, .{ .integer = 1 }, "initialize", params);
        // Requests are rejected and notifications ignored (ADR-0043).
        for ([_]?Value{ ids[0], ids[1], null }) |maybe_id| {
            if (maybe_id) |id| {
                try handleRequest(&server, a, id, "ansible/refreshConfiguration", .null);
            } else {
                try handleNotification(&server, a, "ansible/refreshConfiguration", .null);
            }
            const snapshot = server.session.snapshot();
            try testing.expectEqualStrings("workspace-marker", server.settings.root_marker);
            try testing.expectEqualStrings("custom-venv", server.settings.venv_path);
            try testing.expect(!server.settings.validation_enabled);
            try testing.expectEqualStrings("workspace-marker", snapshot.marker);
            try testing.expectEqualStrings("custom-venv", snapshot.venv);
            try testing.expectEqual(@as(usize, 1), snapshot.roots.len);
            try testing.expectEqualStrings(root_path, snapshot.roots[0]);
        }
    }

    const input = try tmp.dir.openFile(std.testing.io, "messages", .{});
    defer input.close(std.testing.io);
    var transport = Transport.init(std.testing.io, input, input);
    const initialized = try std.json.parseFromSliceLeaky(Value, a, (try transport.readMessage(a)).?, .{});
    try testing.expectEqual(@as(i64, 1), json_util.field(initialized, "id").?.integer);
    try testing.expect(json_util.field(initialized, "result") != null);
    for (ids) |id| {
        const response = try std.json.parseFromSliceLeaky(Value, a, (try transport.readMessage(a)).?, .{});
        const response_id = json_util.field(response, "id").?;
        switch (id) {
            .integer => |n| try testing.expectEqual(n, response_id.integer),
            .string => |s| try testing.expectEqualStrings(s, response_id.string),
            else => unreachable,
        }
        try testing.expect(json_util.field(response, "result") == null);
        const err = json_util.field(response, "error").?;
        try testing.expectEqual(@as(i64, -32601), json_util.field(err, "code").?.integer);
        try testing.expectEqualStrings("method not found", json_util.string(err, "message").?);
    }
    try testing.expectEqual(@as(?[]u8, null), try transport.readMessage(a));
}
