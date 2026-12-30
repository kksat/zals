//! The LSP server: message loop, lifecycle, and dispatch.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json_util = @import("json_util.zig");
const memory = @import("../memory.zig");
const out = @import("outgoing.zig");
const types = @import("types.zig");
const Transport = @import("transport.zig").Transport;
const DocumentStore = @import("../workspace/store.zig").DocumentStore;
const PositionEncoding = @import("../workspace/document.zig").PositionEncoding;
const Settings = @import("../workspace/settings.zig").Settings;
const workspace_session = @import("../workspace/session.zig");
const workspace_index = @import("../workspace/index.zig");
const WorkspaceIndex = workspace_index.WorkspaceIndex;
const handlers = @import("handlers.zig");
const exec = @import("../exec/root.zig");
const DocsLibrary = @import("../services/docs.zig").DocsLibrary;
const SchemaCatalog = @import("../services/schema_service.zig").Catalog;
const AnsibleConfig = @import("../services/ansible_config.zig").AnsibleConfig;
const concurrency = @import("../concurrency/root.zig");
const docs_service = @import("../services/docs_service.zig");
const DocsService = docs_service.DocsService;
const Writer = @import("writer.zig").Writer;
const navigation_context = @import("../queries/context.zig");
const navigation_cache = @import("../queries/cache.zig");
const validation_provider = @import("../providers/validation.zig");

pub const Server = struct {
    allocator: Allocator,
    transport: Transport,
    writer: *Writer,
    documents: DocumentStore,
    settings: Settings,
    runner: exec.Runner,
    docs: DocsLibrary,
    schemas: SchemaCatalog,
    ansible_config: AnsibleConfig,
    pool: *concurrency.ThreadPool,
    docs_service: DocsService,
    validation: validation_provider.Queue,
    contextual_docs: docs_service.ContextLibraries,
    encoding: PositionEncoding = .utf16,
    initialized: bool = false,
    shutdown_requested: bool = false,
    running: bool = true,
    /// True when the client advertises `workspace.workspaceEdit.resourceOperations`
    /// containing `create` (needed by the extract code actions).
    supports_create_file: bool = false,
    session: workspace_session.Session,
    /// Workspace index (ADR-0031).
    index: *WorkspaceIndex,
    query_cache: *navigation_cache.Cache,
    /// The client supports dynamic registration of watched files.
    can_watch_files: bool = false,
    /// Watched-file events keep the index current; otherwise it re-stats.
    watching_files: bool = false,

    pub fn init(allocator: Allocator, transport: Transport, venv_override: ?[]const u8) !Server {
        const runner = exec.Posix.posixRunner();
        // Leave room for file parsing alongside blocking docs bootstrap, but
        // bound the pool on both large and single-core machines.
        const workers = @min(4, @max(2, std.Thread.getCpuCount() catch 2));
        const pool = try concurrency.ThreadPool.init(allocator, workers);
        errdefer pool.deinit();
        const writer = try Writer.init(allocator, transport.out_file);
        errdefer writer.deinit();
        const index = try WorkspaceIndex.create(allocator);
        errdefer index.destroy();
        const query_cache = try navigation_cache.Cache.create(allocator);
        errdefer query_cache.destroy();

        return Server{
            .allocator = allocator,
            .transport = transport,
            .writer = writer,
            .documents = DocumentStore.init(allocator, .utf16),
            .settings = Settings.init(allocator),
            .runner = runner,
            .docs = DocsLibrary.init(allocator, runner, "ansible-doc"),
            .schemas = SchemaCatalog.init(allocator),
            .ansible_config = AnsibleConfig.init(allocator, runner),
            .pool = pool,
            .docs_service = DocsService.init(allocator),
            .validation = validation_provider.Queue.init(allocator),
            .contextual_docs = docs_service.ContextLibraries.init(allocator, runner),
            .session = try workspace_session.Session.init(allocator, venv_override),
            .index = index,
            .query_cache = query_cache,
        };
    }

    pub fn deinit(self: *Server) void {
        // Ask background work to stop, then join workers so no task touches the
        // docs library afterwards.
        self.docs_service.shutdown.store(true, .release);
        self.index.shutdown.store(true, .release);
        self.validation.shutdown.store(true, .release);
        self.validation.cel_cancel.request();
        self.pool.deinit();
        self.validation.deinit();
        self.index.destroy();
        self.query_cache.destroy();
        self.documents.deinit();
        self.settings.deinit();
        self.contextual_docs.deinit();
        self.docs.deinit();
        self.schemas.deinit();
        self.ansible_config.deinit();
        self.docs_service.deinit();
        self.session.deinit();
        // Flush any queued outgoing messages before tearing down the writer.
        self.writer.deinit();
    }

    pub fn run(self: *Server) !void {
        while (self.running) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            try self.drainBackground(a);
            // While bootstrap/scanning is active, wake periodically to apply
            // results and publish readiness even if the client sends nothing.
            // Once ready, return to a blocking read (no idle polling).
            if (self.index.isScanning() or self.docs_service.hasPendingBootstrap() or self.validation.hasPending()) {
                if (!try self.transport.waitForInput(5)) continue;
            }
            const body = (try self.transport.readMessage(self.allocator)) orelse break;
            defer self.allocator.free(body);

            const msg = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch continue;
            self.dispatch(a, msg) catch |err| {
                std.log.err("dispatch failed: {s}", .{@errorName(err)});
            };
        }
    }

    fn dispatch(self: *Server, a: Allocator, msg: Value) !void {
        const method = json_util.string(msg, "method") orelse return;
        const id = json_util.field(msg, "id");
        const params = json_util.field(msg, "params") orelse Value.null;

        try self.drainBackground(a);

        if (id) |req_id| {
            handlers.handleRequest(self, a, req_id, method, params) catch |err| {
                try self.sendError(a, req_id, -32603, @errorName(err));
            };
        } else {
            try handlers.handleNotification(self, a, method, params);
        }
    }

    fn drainBackground(self: *Server, a: Allocator) !void {
        self.index.drain();
        if (self.index.takeReadyEvent()) {
            var ready = json_util.obj(a);
            try ready.put("filesCount", json_util.num(@as(i64, @intCast(self.index.count()))));
            try self.notify(a, "ansible/workspaceIndexReady", .{ .object = ready.map });
            validation_provider.onWorkspaceIndexReady(self, a) catch {};
            memory.trimReleasedHeap();
        }
        if (self.docs_service.takeReadyEvent()) {
            var ready = json_util.obj(a);
            try ready.put("modulesCount", json_util.num(self.docs.catalogCount()));
            try self.notify(a, "ansible/docsLibraryReady", .{ .object = ready.map });
        }
        try validation_provider.drain(self, a);
    }

    pub fn sendResult(self: *Server, a: Allocator, id: Value, result: Value) !void {
        try out.sendResult(self.writer, a, id, result);
    }

    pub fn sendResultLocations(self: *Server, id: Value, locs: []const types.Location) !void {
        try out.sendResultLocations(self.writer, id, locs);
    }

    pub fn sendError(self: *Server, a: Allocator, id: Value, code: i64, message: []const u8) !void {
        try out.sendError(self.writer, a, id, code, message);
    }

    pub fn notify(self: *Server, a: Allocator, method: []const u8, params: Value) !void {
        try out.sendNotification(self.writer, a, method, params);
    }

    /// Apply session effects on the main thread, index before warning.
    pub fn applySession(self: *Server, a: Allocator, event: workspace_session.Event) !void {
        const effects = try self.session.apply(a, event);
        if (effects.sync) |sync_effect| {
            try self.index.syncRoots(self.pool, sync_effect.roots, sync_effect.marker, sync_effect.rescan);
        }
        if (effects.warning) |message| {
            try out.showMessage(self.writer, a, 2, message);
            try out.logMessage(self.writer, a, 2, message);
        }
    }

    /// Ask the client to watch navigation and collection source files
    /// (ADR-0031, ADR-0038), plus configuration and collection metadata.
    pub fn registerFileWatchers(self: *Server, a: Allocator) !void {
        if (!self.can_watch_files) return;
        var watchers = std.json.Array.init(a);
        for ([_][]const u8{
            "**/*.{yml,yaml,j2}",
            "**/plugins/**/*.{py,ps1}",
            "**/ansible.cfg",
            "**/galaxy.{yml,yaml}",
            "**/*.cel",
        }) |glob| {
            var w = json_util.obj(a);
            try w.put("globPattern", json_util.str(glob));
            try watchers.append(.{ .object = w.map });
        }
        var opts = json_util.obj(a);
        try opts.put("watchers", .{ .array = watchers });
        var reg = json_util.obj(a);
        try reg.put("id", json_util.str("zals-watched-files"));
        try reg.put("method", json_util.str("workspace/didChangeWatchedFiles"));
        try reg.put("registerOptions", .{ .object = opts.map });
        var regs = std.json.Array.init(a);
        try regs.append(.{ .object = reg.map });
        var params = json_util.obj(a);
        try params.put("registrations", .{ .array = regs });
        try out.sendRequest(
            self.writer,
            a,
            "zals-register-watchers",
            "client/registerCapability",
            .{ .object = params.map },
        );
        self.watching_files = true;
    }

    /// Re-index one file on disk if it is a member of a session Workspace.
    pub fn reindexPath(self: *Server, a: Allocator, path: []const u8) void {
        const resolved = workspace_session.resolvedPath(a, path) catch return;
        const root = self.session.snapshot().member(resolved) orelse {
            self.index.remove(resolved);
            return;
        };
        self.index.reindex(root, resolved);
    }

    /// The navigation context for one request, borrowing `lease`. Module
    /// lookup shares navigation's effective per-file collection paths,
    /// without mutating the process environment or sharing FQCN-only caches.
    /// The paths are already absolute (relative entries keep their server-cwd
    /// meaning), and `ansible-doc` runs in the server's working directory.
    pub fn navigationContext(
        self: *Server,
        a: Allocator,
        lease: *const WorkspaceIndex.QueryLease,
    ) !navigation_context.Context {
        if (!self.watching_files) self.index.refreshUnderLease();
        self.query_cache.beginRequest(
            self.index.entriesGeneration(),
            self.documents.generationOf(),
            self.session.generationOf(),
        );
        return navigation_context.Context.init(a, lease, .{
            .documents = &self.documents,
            .workspaces = self.session.snapshot(),
            .ansible_config = &self.ansible_config,
            .docs = navigation_context.Docs.contextual(&self.contextual_docs),
            .encoding = self.encoding,
            .cache = self.query_cache,
        });
    }
};
