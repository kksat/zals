const std = @import("std");
const Allocator = std.mem.Allocator;
const cel = @import("cel");
const ast = @import("../ast/root.zig");
const lsp_types = @import("../lsp/types.zig");
const doc_mod = @import("../workspace/document.zig");
const env = @import("env.zig");
const limits = @import("limits.zig");
const rule_mod = @import("rule.zig");
const registry = @import("registry.zig");
const schema = @import("schema.zig");

const CtxKey = struct {
    play_index: usize,
    present: bool,
    nesting_depth: usize,
    section: []const u8,
    has_become: bool,
    has_become_user: bool,
    has_no_log: bool,
    has_ignore_errors: bool,
    when_ptr: usize,
    when_len: usize,

    const Context = struct {
        pub fn hash(_: Context, key: CtxKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(std.mem.asBytes(&key.play_index));
            h.update(std.mem.asBytes(&key.nesting_depth));
            h.update(std.mem.asBytes(&key.when_ptr));
            h.update(std.mem.asBytes(&key.when_len));
            h.update(std.mem.asBytes(&flagsWord(key)));
            h.update(key.section);
            return h.final();
        }

        pub fn eql(_: Context, a: CtxKey, b: CtxKey) bool {
            return a.play_index == b.play_index and
                a.present == b.present and
                a.nesting_depth == b.nesting_depth and
                std.mem.eql(u8, a.section, b.section) and
                a.has_become == b.has_become and
                a.has_become_user == b.has_become_user and
                a.has_no_log == b.has_no_log and
                a.has_ignore_errors == b.has_ignore_errors and
                a.when_ptr == b.when_ptr and
                a.when_len == b.when_len;
        }

        fn flagsWord(key: CtxKey) u64 {
            var word: u64 = 0;
            word |= @as(u64, @intFromBool(key.present));
            word |= @as(u64, @intFromBool(key.has_become)) << 1;
            word |= @as(u64, @intFromBool(key.has_become_user)) << 2;
            word |= @as(u64, @intFromBool(key.has_no_log)) << 3;
            word |= @as(u64, @intFromBool(key.has_ignore_errors)) << 4;
            return word;
        }
    };
};

const CtxMemo = std.HashMap(CtxKey, env.Value, CtxKey.Context, 80);

pub const RuntimeError = struct {
    rule_id: []const u8,
    message: []const u8,
};

pub const EvalResult = struct {
    diagnostics: []const lsp_types.Diagnostic,
    runtime_errors: []const RuntimeError,
    cancelled: bool = false,
};

pub fn evaluateDocument(
    out_alloc: Allocator,
    doc: *const ast.DocumentAst,
    ruleset: *registry.WorkerRuleSet,
    metadata: ast.MetadataSnapshot,
    doc_ctx: ast.DocumentContext,
    encoding: doc_mod.PositionEncoding,
    cancel: ?*cel.vm.Cancel,
) !EvalResult {
    var line_index = try doc_mod.LineIndex.init(out_alloc, doc.source, encoding);
    defer line_index.deinit(out_alloc);

    var diags = std.ArrayList(lsp_types.Diagnostic).empty;
    var runtime_errors = std.ArrayList(RuntimeError).empty;

    var scratch_arena = std.heap.ArenaAllocator.init(out_alloc);
    defer scratch_arena.deinit();
    const sa = scratch_arena.allocator();

    const doc_cel = try doc.documentToCel(sa);
    const meta_cel = try metadata.toCel(sa);
    const role_cel = try doc_ctx.role.toCel(sa);
    const collection_cel = try doc_ctx.collection.toCel(sa);
    const base_ctx_cel = try ast.DocumentContext.makeTargetContextCel(sa, role_cel, collection_cel, null, .{});

    var context_memo = CtxMemo.init(sa);
    var play_cels: ?[]env.Value = null;
    var task_cels: ?[]env.Value = null;
    var task_ctxs: ?[]env.Value = null;
    var role_ref_cels: ?[]env.Value = null;
    var role_ref_ctxs: ?[]env.Value = null;
    var var_def_cels: ?[]env.Value = null;
    var var_def_ctxs: ?[]env.Value = null;
    var role_meta_cel: ?env.Value = null;
    var galaxy_meta_cel: ?env.Value = null;
    var spec_entry_cels: ?[]env.Value = null;
    var spec_cels: ?[]env.Value = null;
    var parse_issue_cels: ?[]env.Value = null;

    for (ruleset.rules) |*entry| {
        if (isCancelled(cancel)) {
            return .{
                .diagnostics = &.{},
                .runtime_errors = &.{},
                .cancelled = true,
            };
        }
        if (diags.items.len >= limits.max_diagnostics_per_document) break;

        var eval_arena = std.heap.ArenaAllocator.init(out_alloc);
        defer eval_arena.deinit();
        const ea = eval_arena.allocator();
        const opts_cel = try entry.optionsToCel(ea);
        var per_rule_count: usize = 0;

        const targets = entry.rule.meta.targets;
        if (targets.contains(.document)) {
            const sp = ast.Span{ .start = 0, .end = @min(doc.source.len, 1) };
            const cancelled = try evalSingleTarget(
                out_alloc,
                ea,
                doc,
                line_index,
                entry,
                doc_cel,
                doc_cel,
                base_ctx_cel,
                meta_cel,
                opts_cel,
                sp,
                &.{},
                &diags,
                &runtime_errors,
                &per_rule_count,
                cancel,
            );
            if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
        }

        if (targets.contains(.play)) {
            if (play_cels == null) play_cels = try precomputeValues(sa, doc.plays);
            const cels = play_cels.?;
            for (doc.plays, 0..) |*play, i| {
                const node_cel = cels[i];
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    base_ctx_cel,
                    meta_cel,
                    opts_cel,
                    play.span,
                    play.field_spans,
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }

        if (targets.contains(.task)) {
            if (task_cels == null) {
                task_cels = try precomputeValues(sa, doc.tasks);
                task_ctxs = try precomputeContexts(
                    sa,
                    &context_memo,
                    doc,
                    role_cel,
                    collection_cel,
                    base_ctx_cel,
                    doc.tasks,
                );
            }
            const cels = task_cels.?;
            const ctxs = task_ctxs.?;
            for (doc.tasks, 0..) |*task, i| {
                const node_cel = cels[i];
                const ctx_cel = ctxs[i];
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    ctx_cel,
                    meta_cel,
                    opts_cel,
                    task.span,
                    task.field_spans,
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }

        if (targets.contains(.role_ref)) {
            if (role_ref_cels == null) {
                role_ref_cels = try precomputeValues(sa, doc.role_refs);
                role_ref_ctxs = try precomputeContexts(
                    sa,
                    &context_memo,
                    doc,
                    role_cel,
                    collection_cel,
                    base_ctx_cel,
                    doc.role_refs,
                );
            }
            const cels = role_ref_cels.?;
            const ctxs = role_ref_ctxs.?;
            for (doc.role_refs, 0..) |*rr, i| {
                const node_cel = cels[i];
                const ctx_cel = ctxs[i];
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    ctx_cel,
                    meta_cel,
                    opts_cel,
                    rr.span,
                    rr.field_spans,
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }

        if (targets.contains(.var_def)) {
            if (var_def_cels == null) {
                var_def_cels = try precomputeValues(sa, doc.var_defs);
                var_def_ctxs = try precomputeContexts(
                    sa,
                    &context_memo,
                    doc,
                    role_cel,
                    collection_cel,
                    base_ctx_cel,
                    doc.var_defs,
                );
            }
            const cels = var_def_cels.?;
            const ctxs = var_def_ctxs.?;
            for (doc.var_defs, 0..) |*vd, i| {
                const node_cel = cels[i];
                const ctx_cel = ctxs[i];
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    ctx_cel,
                    meta_cel,
                    opts_cel,
                    vd.span,
                    vd.field_spans,
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }

        if (targets.contains(.role_meta)) {
            if (doc.role_meta) |*rm| {
                if (role_meta_cel == null) role_meta_cel = try rm.toCel(sa);
                const node_cel = role_meta_cel.?;
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    base_ctx_cel,
                    meta_cel,
                    opts_cel,
                    rm.span,
                    rm.field_spans,
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }

        if (targets.contains(.galaxy_meta)) {
            if (doc.galaxy_meta) |*gm| {
                if (galaxy_meta_cel == null) galaxy_meta_cel = try gm.toCel(sa);
                const node_cel = galaxy_meta_cel.?;
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    base_ctx_cel,
                    meta_cel,
                    opts_cel,
                    gm.span,
                    gm.field_spans,
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }

        if (targets.contains(.argument_spec_entry)) {
            if (spec_entry_cels == null) spec_entry_cels = try precomputeValues(sa, doc.argument_spec_entries);
            const cels = spec_entry_cels.?;
            for (doc.argument_spec_entries, 0..) |*spec_entry, i| {
                const node_cel = cels[i];
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    base_ctx_cel,
                    meta_cel,
                    opts_cel,
                    spec_entry.span,
                    spec_entry.field_spans,
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }

        if (targets.contains(.argument_spec)) {
            if (spec_cels == null) spec_cels = try precomputeValues(sa, doc.argument_specs);
            const cels = spec_cels.?;
            for (doc.argument_specs, 0..) |*spec, i| {
                const node_cel = cels[i];
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    base_ctx_cel,
                    meta_cel,
                    opts_cel,
                    spec.span,
                    spec.field_spans,
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }

        if (targets.contains(.parse_issue)) {
            if (parse_issue_cels == null) parse_issue_cels = try precomputeValues(sa, doc.parse_issues);
            const cels = parse_issue_cels.?;
            for (doc.parse_issues, 0..) |*iss, i| {
                const node_cel = cels[i];
                const cancelled = try evalSingleTarget(
                    out_alloc,
                    ea,
                    doc,
                    line_index,
                    entry,
                    node_cel,
                    doc_cel,
                    base_ctx_cel,
                    meta_cel,
                    opts_cel,
                    iss.span,
                    &.{},
                    &diags,
                    &runtime_errors,
                    &per_rule_count,
                    cancel,
                );
                if (cancelled) return .{ .diagnostics = &.{}, .runtime_errors = &.{}, .cancelled = true };
            }
        }
    }

    return .{
        .diagnostics = try diags.toOwnedSlice(out_alloc),
        .runtime_errors = try runtime_errors.toOwnedSlice(out_alloc),
        .cancelled = false,
    };
}

fn precomputeValues(alloc: Allocator, items: anytype) ![]env.Value {
    const arr = try alloc.alloc(env.Value, items.len);
    for (items, 0..) |*item, i| arr[i] = try item.toCel(alloc);
    return arr;
}

fn precomputeContexts(
    alloc: Allocator,
    memo: *CtxMemo,
    doc: *const ast.DocumentAst,
    role_cel: env.Value,
    collection_cel: env.Value,
    base_ctx_cel: env.Value,
    items: anytype,
) ![]env.Value {
    const arr = try alloc.alloc(env.Value, items.len);
    for (items, 0..) |*item, i| {
        arr[i] = try targetContextCel(
            alloc,
            memo,
            doc,
            role_cel,
            collection_cel,
            base_ctx_cel,
            item.play_index,
            item.block_ctx,
        );
    }
    return arr;
}

fn targetContextCel(
    alloc: Allocator,
    memo: *CtxMemo,
    doc: *const ast.DocumentAst,
    role_cel: env.Value,
    collection_cel: env.Value,
    base_ctx_cel: env.Value,
    play_index: ?usize,
    block_ctx: ast.BlockContextData,
) !env.Value {
    if (play_index == null and !block_ctx.present) return base_ctx_cel;
    const key: CtxKey = .{
        .play_index = play_index orelse std.math.maxInt(usize),
        .present = block_ctx.present,
        .nesting_depth = block_ctx.nesting_depth,
        .section = block_ctx.section,
        .has_become = block_ctx.has_become,
        .has_become_user = block_ctx.has_become_user,
        .has_no_log = block_ctx.has_no_log,
        .has_ignore_errors = block_ctx.has_ignore_errors,
        .when_ptr = if (block_ctx.when_list.len == 0) 0 else @intFromPtr(block_ctx.when_list.ptr),
        .when_len = block_ctx.when_list.len,
    };
    const gop = try memo.getOrPut(key);
    if (!gop.found_existing) {
        const play_ptr: ?*const ast.Play = if (play_index) |idx|
            (if (idx < doc.plays.len) &doc.plays[idx] else null)
        else
            null;
        gop.value_ptr.* = try ast.DocumentContext.makeTargetContextCel(
            alloc,
            role_cel,
            collection_cel,
            play_ptr,
            block_ctx,
        );
    }
    return gop.value_ptr.*;
}

fn evalSingleTarget(
    out_alloc: Allocator,
    eval_alloc: Allocator,
    doc: *const ast.DocumentAst,
    line_index: doc_mod.LineIndex,
    entry: *registry.WorkerRuleEntry,
    node_cel: env.Value,
    doc_cel: env.Value,
    ctx_cel: env.Value,
    meta_cel: env.Value,
    opts_cel: env.Value,
    node_span: ast.Span,
    field_spans: []const ast.span.FieldSpan,
    diags: *std.ArrayList(lsp_types.Diagnostic),
    runtime_errors: *std.ArrayList(RuntimeError),
    per_rule_count: *usize,
    cancel: ?*cel.vm.Cancel,
) !bool {
    if (isCancelled(cancel)) return true;
    if (diags.items.len >= limits.max_diagnostics_per_document) return false;
    if (per_rule_count.* >= limits.max_diagnostics_per_rule_per_document) return false;

    const resolved_span = resolveSpan(node_span, field_spans, entry.rule.meta.field).clamp(doc.source.len);
    const field_lc = ast.span.lineColAtLineStarts(line_index.line_starts, resolved_span.start);
    const node_lc = ast.span.lineColAtLineStarts(line_index.line_starts, @min(node_span.start, doc.source.len));

    const loc_cel = try (env.LocationValue{
        .path = doc.display_path,
        .line = @intCast(field_lc.line),
        .column = @intCast(field_lc.column),
    }).toCel(eval_alloc);

    const bindings = env.makeBindings(node_cel, loc_cel, doc_cel, ctx_cel, meta_cel, opts_cel);
    const outcome = try entry.rule.evaluate(eval_alloc, &bindings, cancel);
    switch (outcome) {
        .no_match => {},
        .cancelled => return true,
        .match => |msg| {
            if (ast.noqa.isSuppressed(doc.noqa_directives, entry.rule.meta.id, node_lc.line, field_lc.line)) {
                return false;
            }
            const range = line_index.rangeFromOffsets(resolved_span.start, resolved_span.end);
            try diags.append(out_alloc, .{
                .range = range,
                .severity = toLspSeverity(entry.effective_severity),
                .code = try out_alloc.dupe(u8, entry.rule.meta.id),
                .source = "zals-cel",
                .message = try out_alloc.dupe(u8, msg),
            });
            per_rule_count.* += 1;
        },
        .condition_error, .condition_type_error, .message_error, .message_type_error, .limit_error => |err_msg| {
            if (runtime_errors.items.len < 32) {
                try runtime_errors.append(out_alloc, .{
                    .rule_id = try out_alloc.dupe(u8, entry.rule.meta.id),
                    .message = try out_alloc.dupe(u8, err_msg),
                });
            }
        },
    }
    return false;
}

fn resolveSpan(node_span: ast.Span, field_spans: []const ast.span.FieldSpan, selector: ?[]const u8) ast.Span {
    const sel = selector orelse return node_span;
    if (std.mem.eql(u8, sel, "self") or std.mem.eql(u8, sel, "root")) return node_span;
    return ast.span.lookupFieldSpan(field_spans, sel) orelse node_span;
}

fn toLspSeverity(sev: schema.Severity) lsp_types.DiagnosticSeverity {
    return switch (sev) {
        .@"error" => .err,
        .warning => .warning,
        .info => .information,
        .hint => .hint,
    };
}

fn isCancelled(cancel: ?*cel.vm.Cancel) bool {
    const flag = cancel orelse return false;
    return flag.isCanceled();
}

test "vertical slice evaluates parse issues, tasks, plays, field selectors, and noqa" {
    const src =
        \\- hosts: all
        \\  tasks:
        \\    - ansible.builtin.shell: echo hi
        \\      become_user: root
        \\    - name: suppressed shell # noqa: no-changed-when
        \\      ansible.builtin.shell: echo ok
        \\    - name: tag does not suppress
        \\      ansible.builtin.shell: echo tag
        \\      tags:
        \\        - skip_ansible_lint
        \\    - name: only name task
        \\
    ;
    var doc = try ast.build(std.testing.allocator, "/ws/site.yml", "site.yml", src);
    defer doc.deinit();

    var rs = try registry.buildRuleSet(std.testing.allocator, 1, .{});
    defer rs.deinit();
    var worker_rs = try rs.cloneForWorker(std.testing.allocator);
    defer worker_rs.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const res = try evaluateDocument(arena.allocator(), &doc, &worker_rs, .{}, .{}, .utf16, null);

    var saw_play_name = false;
    var saw_task_missing = false;
    var saw_partial_become = false;
    var saw_parse_issue = false;
    var no_changed_when_count: usize = 0;

    for (res.diagnostics) |d| {
        try std.testing.expectEqualStrings("zals-cel", d.source.?);
        const code = d.code.?;
        if (std.mem.eql(u8, code, "name[play]")) saw_play_name = true;
        if (std.mem.eql(u8, code, "name[missing]")) saw_task_missing = true;
        if (std.mem.eql(u8, code, "partial-become[task]")) saw_partial_become = true;
        if (std.mem.eql(u8, code, "zals/parse-issue")) saw_parse_issue = true;
        if (std.mem.eql(u8, code, "no-changed-when")) no_changed_when_count += 1;
    }

    try std.testing.expect(saw_play_name);
    try std.testing.expect(saw_task_missing);
    try std.testing.expect(saw_partial_become);
    try std.testing.expect(saw_parse_issue);
    try std.testing.expectEqual(@as(usize, 2), no_changed_when_count);
}

test "evaluator populates namespaced role, collection, play, and block context" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "ws/roles/demo/tasks");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ws/galaxy.yml", .data = "namespace: acme\nname: web\n" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "ws/rule.cel",
        .data =
        \\zals.Rule{
        \\  id: "custom/context-check",
        \\  target: "task",
        \\  severity: "info",
        \\  condition: context.collection.present &&
        \\    context.collection.fqcn == "acme.web" &&
        \\    context.play.present &&
        \\    context.play.name == "web play" &&
        \\    "restart web" in context.play.handler_names &&
        \\    "community.general" in context.play.collections &&
        \\    context.block.present &&
        \\    context.block.has_become &&
        \\    !context.role.present,
        \\  message: "matched all context namespaces"
        \\}
        ,
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ws_root = try tmp.dir.realPathFileAlloc(std.testing.io, "ws", a);
    const rule_path = try std.fs.path.join(a, &.{ ws_root, "rule.cel" });
    const site_path = try std.fs.path.join(a, &.{ ws_root, "site.yml" });

    const src =
        \\- name: web play
        \\  hosts: web
        \\  collections:
        \\    - community.general
        \\  handlers:
        \\    - name: restart web
        \\      ansible.builtin.debug:
        \\        msg: reload
        \\  tasks:
        \\    - name: outer
        \\      become: true
        \\      block:
        \\        - name: inner
        \\          ansible.builtin.ping:
        \\
    ;
    var doc = try ast.build(std.testing.allocator, site_path, "site.yml", src);
    defer doc.deinit();

    const doc_ctx = try ast.context.build(a, site_path, ws_root, &.{});
    var rs = try registry.buildRuleSet(std.testing.allocator, 1, .{
        .include_builtins = false,
        .global_rule_files = &.{rule_path},
    });
    defer rs.deinit();
    try std.testing.expectEqual(@as(usize, 0), rs.errors.len);

    var wrs = try rs.cloneForWorker(std.testing.allocator);
    defer wrs.deinit();

    const res = try evaluateDocument(a, &doc, &wrs, .{}, doc_ctx, .utf16, null);
    try std.testing.expectEqual(@as(usize, 0), res.runtime_errors.len);
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.len);
    try std.testing.expectEqualStrings("custom/context-check", res.diagnostics[0].code.?);
}
