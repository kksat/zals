//! Encode LSP result types into JSON-RPC values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const json_util = @import("json_util.zig");
const types = @import("types.zig");

pub fn hover(a: Allocator, item: ?types.Hover) !Value {
    const h = item orelse return Value.null;
    var contents = json_util.obj(a);
    try contents.put("kind", json_util.str(markupKind(h.contents.kind)));
    try contents.put("value", json_util.str(h.contents.value));
    var result = json_util.obj(a);
    try result.put("contents", .{ .object = contents.map });
    if (h.range) |r| try result.put("range", .{ .object = try rangeObject(a, r) });
    return .{ .object = result.map };
}

pub fn completionList(a: Allocator, list: types.CompletionList) !Value {
    var items = try std.json.Array.initCapacity(a, list.items.len);
    for (list.items) |item| items.appendAssumeCapacity(try completionItem(a, item));
    var obj = json_util.obj(a);
    try obj.put("isIncomplete", json_util.booleanValue(list.isIncomplete));
    try obj.put("items", .{ .array = items });
    return .{ .object = obj.map };
}

pub fn completionItem(a: Allocator, item: types.CompletionItem) !Value {
    var obj = json_util.obj(a);
    try obj.put("label", json_util.str(item.label));
    if (item.kind) |k| try obj.put("kind", json_util.num(@backingInt(k)));
    if (item.detail) |d| try obj.put("detail", json_util.str(d));
    if (item.documentation) |doc| try obj.put("documentation", try markup(a, doc));
    if (item.insertText) |t| try obj.put("insertText", json_util.str(t));
    if (item.insertTextFormat) |f| try obj.put("insertTextFormat", json_util.num(@backingInt(f)));
    if (item.sortText) |t| try obj.put("sortText", json_util.str(t));
    if (item.filterText) |t| try obj.put("filterText", json_util.str(t));
    if (item.data) |d| try obj.put("data", d);
    return .{ .object = obj.map };
}

pub fn markup(a: Allocator, doc: types.MarkupContent) !Value {
    var obj = json_util.obj(a);
    try obj.put("kind", json_util.str(markupKind(doc.kind)));
    try obj.put("value", json_util.str(doc.value));
    return .{ .object = obj.map };
}

pub fn semanticTokens(a: Allocator, tokens: []const types.AbsoluteToken) !Value {
    var data = try std.json.Array.initCapacity(a, tokens.len * 5);
    var prev_line: u32 = 0;
    var prev_start: u32 = 0;
    for (tokens) |t| {
        const dline = t.line - prev_line;
        const dstart: u32 = if (t.line == prev_line) t.start - prev_start else t.start;
        data.appendAssumeCapacity(json_util.num(dline));
        data.appendAssumeCapacity(json_util.num(dstart));
        data.appendAssumeCapacity(json_util.num(t.length));
        data.appendAssumeCapacity(json_util.num(t.kind));
        data.appendAssumeCapacity(json_util.num(t.mods));
        prev_line = t.line;
        prev_start = t.start;
    }
    var obj = json_util.obj(a);
    try obj.put("data", .{ .array = data });
    return .{ .object = obj.map };
}

pub fn location(a: Allocator, loc: types.Location) !Value {
    var obj = json_util.obj(a);
    try obj.put("uri", json_util.str(loc.uri));
    try obj.put("range", .{ .object = try rangeObject(a, loc.range) });
    return .{ .object = obj.map };
}

pub fn optionalLocation(a: Allocator, loc: ?types.Location) !Value {
    const l = loc orelse return Value.null;
    return location(a, l);
}

pub fn locations(a: Allocator, locs: []const types.Location) !Value {
    var arr = try std.json.Array.initCapacity(a, locs.len);
    for (locs) |loc| arr.appendAssumeCapacity(try location(a, loc));
    return .{ .array = arr };
}

pub fn writeLocations(s: *std.json.Stringify, locs: []const types.Location) !void {
    try s.beginArray();
    for (locs) |loc| {
        try s.beginObject();
        try s.objectField("uri");
        try s.write(loc.uri);
        try s.objectField("range");
        try s.beginObject();
        try s.objectField("start");
        try writePosition(s, loc.range.start);
        try s.objectField("end");
        try writePosition(s, loc.range.end);
        try s.endObject();
        try s.endObject();
    }
    try s.endArray();
}

fn writePosition(s: *std.json.Stringify, p: types.Position) !void {
    try s.beginObject();
    try s.objectField("line");
    try s.write(p.line);
    try s.objectField("character");
    try s.write(p.character);
    try s.endObject();
}

pub fn prepareRename(a: Allocator, item: ?types.PrepareRename) !Value {
    const p = item orelse return Value.null;
    var obj = json_util.obj(a);
    try obj.put("range", .{ .object = try rangeObject(a, p.range) });
    try obj.put("placeholder", json_util.str(p.placeholder));
    return .{ .object = obj.map };
}

pub fn workspaceEditChanges(a: Allocator, locs: ?[]const types.Location, new_text: []const u8) !Value {
    const items = locs orelse return Value.null;
    var changes = json_util.obj(a);
    for (items) |loc| {
        var edit = json_util.obj(a);
        try edit.put("range", .{ .object = try rangeObject(a, loc.range) });
        try edit.put("newText", json_util.str(new_text));
        const gop = try changes.getOrPut(loc.uri);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .array = std.json.Array.init(a) };
        }
        try gop.value_ptr.array.append(.{ .object = edit.map });
    }
    var result = json_util.obj(a);
    try result.put("changes", .{ .object = changes.map });
    return .{ .object = result.map };
}

fn markupKind(kind: types.MarkupKind) []const u8 {
    return switch (kind) {
        .markdown => "markdown",
        .plaintext => "plaintext",
    };
}

fn rangeObject(a: Allocator, r: types.Range) !std.json.ObjectMap {
    var obj = json_util.obj(a);
    try obj.put("start", try positionValue(a, r.start));
    try obj.put("end", try positionValue(a, r.end));
    return obj.map;
}

fn positionValue(a: Allocator, p: types.Position) !Value {
    var obj = json_util.obj(a);
    try obj.put("line", json_util.num(p.line));
    try obj.put("character", json_util.num(p.character));
    return .{ .object = obj.map };
}
