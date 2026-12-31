//! Indent-based YAML subset parser for Ansible playbooks.
//!
//! Sits behind the `YamlParser` seam. Handles block maps/seqs, plain and quoted
//! scalars, comments, `---` markers, and `|` / `>` block scalars. Flow
//! collections (`{}` / `[]`) are kept as scalar text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const Node = dom.Node;

pub const Forest = dom.Forest;

pub const UnsupportedYaml = error.UnsupportedYaml;

const Line = struct {
    /// Indent of the first non-space character (the `-` if this is a seq item).
    indent: usize,
    has_dash: bool,
    /// Byte offset of the first non-space character.
    start: usize,
    /// Byte offset past the last non-newline character.
    end: usize,
    trivia_end: usize,
    /// Text after indent and optional `- `.
    body: []const u8,
    /// Byte offset of `body`.
    body_start: usize,
    marker: enum { none, start, end } = .none,
};

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    lines: []const Line,
    i: usize,
    audit: bool = false,
    unsupported: bool = false,

    fn peek(self: *Parser) ?Line {
        if (self.i >= self.lines.len or self.lines[self.i].marker != .none) return null;
        return self.lines[self.i];
    }

    fn bump(self: *Parser) void {
        if (self.i < self.lines.len) self.i += 1;
    }

    fn failIfUnsupported(self: *Parser) error{UnsupportedYaml}!void {
        if (self.audit and self.unsupported) return error.UnsupportedYaml;
    }

    fn allocNode(self: *Parser, kind: dom.Kind, start: usize, end: usize) !*Node {
        const n = try self.arena.create(Node);
        n.* = .{ .kind = kind, .start = start, .end = end };
        return n;
    }
};

pub fn parse(allocator: Allocator, text: []const u8) !Forest {
    return parseImpl(allocator, text, false);
}

/// Parse, rejecting constructs tree-sitter lowers differently.
pub fn parseChecked(allocator: Allocator, text: []const u8) !Forest {
    return parseImpl(allocator, text, true);
}

fn parseImpl(allocator: Allocator, text: []const u8, audit: bool) !Forest {
    var forest = Forest{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .text = text,
        .roots = &.{},
        .document_starts = &.{},
    };
    errdefer forest.deinit();
    const arena = forest.arena.allocator();

    const lines = try collectLines(arena, text);
    var p = Parser{ .arena = arena, .text = text, .lines = lines, .i = 0, .audit = audit };

    var roots = std.array_list.Managed(*Node).init(arena);
    var document_starts = std.array_list.Managed(usize).init(arena);
    while (p.i < lines.len) {
        const line = lines[p.i];
        if (line.marker == .end) {
            p.bump();
            continue;
        }
        if (line.marker == .start) p.bump();
        if (p.audit and line.marker == .none and roots.items.len > 0) p.unsupported = true;
        if (p.audit and line.marker == .none and !line.has_dash and line.indent == 0 and
            line.body.len > 0 and (line.body[0] == '%' or
            std.mem.startsWith(u8, line.body, "---") or
            std.mem.startsWith(u8, line.body, "..."))) p.unsupported = true;
        try p.failIfUnsupported();
        // Markers stop recursive parsing, so maps and sequences cannot consume
        // another document. Retain an empty root for an explicit empty document.
        const root = try parseNode(&p, 0) orelse blk: {
            const empty = try emptyScalar(&p, line.start);
            empty.end = line.end;
            break :blk empty;
        };
        try roots.append(root);
        try document_starts.append(if (line.marker == .start) line.start else root.start);
    }
    if (p.unsupported) return error.UnsupportedYaml;
    forest.roots = try roots.toOwnedSlice();
    forest.document_starts = try document_starts.toOwnedSlice();
    return forest;
}

fn collectLines(arena: Allocator, text: []const u8) ![]Line {
    var lines = std.array_list.Managed(Line).init(arena);
    var i: usize = 0;
    while (i < text.len) {
        const line_start = i;
        while (i < text.len and text[i] != '\n') : (i += 1) {}
        var line_end = i;
        if (line_end > line_start and text[line_end - 1] == '\r') line_end -= 1;
        if (i < text.len and text[i] == '\n') i += 1;

        const raw = text[line_start..line_end];
        var indent: usize = 0;
        while (indent < raw.len and (raw[indent] == ' ' or raw[indent] == '\t')) : (indent += 1) {}
        const rest = raw[indent..];
        const trimmed = std.mem.trimEnd(u8, rest, " \t");
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '#') {
            if (lines.items.len > 0) {
                const last = &lines.items[lines.items.len - 1];
                last.trivia_end = line_start + indent + trimmed.len;
            }
            continue;
        }
        // Only column-zero, standalone markers (optionally commented) delimit
        // documents. Indented marker-looking text can be scalar content.
        if (indent == 0 and trimmed.len >= 3) {
            const tail = std.mem.trimStart(u8, trimmed[3..], " \t");
            if (tail.len == 0 or (trimmed.len > 3 and (trimmed[3] == ' ' or trimmed[3] == '\t') and tail[0] == '#')) {
                const opening = std.mem.eql(u8, trimmed[0..3], "---");
                const closing = std.mem.eql(u8, trimmed[0..3], "...");
                if (opening or closing) {
                    try lines.append(.{
                        .indent = 0,
                        .has_dash = false,
                        .start = line_start,
                        .end = line_start + 3,
                        .trivia_end = line_start + 3,
                        .body = trimmed[0..3],
                        .body_start = line_start,
                        .marker = if (opening) .start else .end,
                    });
                    continue;
                }
            }
        }

        var has_dash = false;
        var body = trimmed;
        var body_off: usize = indent;
        if (trimmed[0] == '-' and (trimmed.len == 1 or trimmed[1] == ' ' or trimmed[1] == '\t')) {
            has_dash = true;
            if (trimmed.len == 1) {
                body = &.{};
                body_off = indent + 1;
            } else {
                const after = trimmed[2..];
                const stripped = std.mem.trimStart(u8, after, " \t");
                body = stripped;
                body_off = indent + 2 + (after.len - stripped.len);
            }
        }
        try lines.append(.{
            .indent = indent,
            .has_dash = has_dash,
            .start = line_start + indent,
            .end = line_start + indent + trimmed.len,
            .trivia_end = line_start + indent + trimmed.len,
            .body = body,
            .body_start = line_start + body_off,
        });
    }
    return try lines.toOwnedSlice();
}

fn parseNode(p: *Parser, min_indent: usize) anyerror!?*Node {
    try p.failIfUnsupported();
    const line = p.peek() orelse return null;
    if (line.indent < min_indent) return null;
    if (line.has_dash) return try parseSeq(p, line.indent);
    if (keyColonPos(line.body) != null) return try parseMap(p, line.indent);
    p.bump();
    return try parseScalarItem(p, line);
}

/// Node end matching tree-sitter's range rule.
fn contentEnd(p: *Parser) usize {
    if (p.i == 0) return 0;
    const last_index = p.i - 1;
    if (last_index == p.lines.len - 1) return p.text.len;
    return p.lines[last_index].trivia_end;
}

fn parseSeq(p: *Parser, indent: usize) anyerror!*Node {
    const first = p.peek() orelse return error.UnexpectedEof;
    const seq = try p.allocNode(.seq, first.start, first.end);
    var items = std.array_list.Managed(*Node).init(p.arena);
    while (p.peek()) |line| {
        if (line.indent != indent or !line.has_dash) break;
        const item = try parseSeqItem(p);
        item.parent = seq;
        try items.append(item);
    }
    seq.items = try items.toOwnedSlice();
    seq.end = contentEnd(p);
    return seq;
}

fn parseSeqItem(p: *Parser) anyerror!*Node {
    const line = p.peek() orelse return error.UnexpectedEof;
    p.bump();
    if (line.body.len == 0) {
        const child = try parseNode(p, line.indent + 1) orelse blk: {
            const empty = try emptyScalar(p, line.start);
            empty.end = line.end;
            break :blk empty;
        };
        return child;
    }
    if (keyColonPos(line.body) != null) {
        return parseMapStartingAt(p, line, contentIndent(line));
    }
    if (line.body.len > 0 and (line.body[0] == '|' or line.body[0] == '>')) {
        if (p.audit) auditBlockScalarHeader(line.body, p);
        try p.failIfUnsupported();
        return try parseBlockScalar(p, line.body_start, line.body, line.indent);
    }
    return try parseScalarItem(p, line);
}

fn parseScalarItem(p: *Parser, line: Line) anyerror!*Node {
    const body = line.body;
    const comment = unquotedHash(body);
    const scalar_text = if (comment) |c| std.mem.trimEnd(u8, body[0..c], " \t") else body;
    return try parseScalarFrom(p, scalar_text, line.body_start, line.body_start + scalar_text.len);
}

fn contentIndent(line: Line) usize {
    return line.body_start - (line.start - line.indent);
}

fn parseMap(p: *Parser, indent: usize) anyerror!*Node {
    const first = p.peek() orelse return error.UnexpectedEof;
    return parseMapStartingAt(p, first, indent);
}

fn parseMapStartingAt(p: *Parser, first: Line, indent: usize) anyerror!*Node {
    const map = try p.allocNode(.map, first.body_start, first.end);
    var pairs = std.array_list.Managed(*Node).init(p.arena);

    if (p.peek()) |cur| {
        if (cur.start == first.start) p.bump();
    }

    var line = first;
    while (true) {
        const pair = try parsePair(p, line, indent) orelse break;
        pair.parent = map;
        try pairs.append(pair);

        const next = p.peek() orelse break;
        if (next.indent != indent or next.has_dash) break;
        line = next;
        p.bump();
    }
    map.items = try pairs.toOwnedSlice();
    map.end = contentEnd(p);
    return map;
}

fn parsePair(p: *Parser, line: Line, indent: usize) anyerror!?*Node {
    const colon = keyColonPos(line.body) orelse {
        // A colon-less line at map indent joins the previous value in tree-sitter.
        if (p.audit) p.unsupported = true;
        try p.failIfUnsupported();
        if (line.body.len == 0 or line.body[0] == '#') return null;
        const key_node = try parseScalarFrom(p, line.body, line.body_start, line.end);
        const pair = try p.allocNode(.pair, key_node.start, key_node.end);
        pair.key = key_node;
        key_node.parent = pair;
        const empty = try emptyScalar(p, line.end);
        empty.parent = pair;
        pair.val = empty;
        return pair;
    };
    const key_raw = std.mem.trimEnd(u8, line.body[0..colon], " \t");
    const key_node = try parseScalarFrom(p, key_raw, line.body_start, line.body_start + key_raw.len);
    const colon_end = line.body_start + colon + 1;

    const pair = try p.allocNode(.pair, key_node.start, colon_end);
    pair.key = key_node;
    key_node.parent = pair;

    const after = std.mem.trimStart(u8, line.body[colon + 1 ..], " \t");
    const after_off = line.body_start + colon + 1 + (line.body[colon + 1 ..].len - after.len);

    var value: *Node = undefined;
    if (after.len == 0 or after[0] == '#') {
        if (p.peek()) |next| {
            if (next.indent > indent) {
                value = try parseNode(p, next.indent) orelse
                    try emptyScalar(p, colon_end);
            } else {
                value = try emptyScalar(p, colon_end);
            }
        } else {
            value = try emptyScalar(p, colon_end);
        }
    } else if (after[0] == '|' or after[0] == '>') {
        if (p.audit) auditBlockScalarHeader(after, p);
        try p.failIfUnsupported();
        value = try parseBlockScalar(p, after_off, after, indent);
    } else {
        const comment = unquotedHash(after);
        const scalar_text = if (comment) |c| std.mem.trimEnd(u8, after[0..c], " \t") else after;
        value = try parseScalarFrom(p, scalar_text, after_off, after_off + scalar_text.len);
    }
    value.parent = pair;
    pair.val = value;
    pair.end = value.end;
    return pair;
}

fn emptyScalar(p: *Parser, at: usize) !*Node {
    const n = try p.allocNode(.scalar, at, at);
    n.value = "";
    return n;
}

fn parseBlockScalar(p: *Parser, start: usize, header: []const u8, parent_indent: usize) !*Node {
    _ = header;
    const rendered = try @import("block_scalar.zig").render(p.arena, p.text, start, parent_indent);
    while (p.i < p.lines.len and p.lines[p.i].start < rendered.content_end) p.i += 1;
    const n = try p.allocNode(.scalar, start, contentEnd(p));
    n.value = rendered.value;
    n.style = .block;
    return n;
}

fn parseScalarFrom(p: *Parser, raw: []const u8, start: usize, end: usize) !*Node {
    if (p.audit) auditScalar(raw, p);
    try p.failIfUnsupported();
    const n = try p.allocNode(.scalar, start, end);
    n.value = unquote(raw);
    n.style = if (n.value.?.len != raw.len) .quoted else .plain;
    return n;
}

fn auditScalar(raw: []const u8, p: *Parser) void {
    if (raw.len == 0) return;
    switch (raw[0]) {
        '-' => {
            if (raw.len == 1 or raw[1] == ' ' or raw[1] == '\t') p.unsupported = true;
        },
        '{', '[', '&', '*', '!' => p.unsupported = true,
        '"', '\'' => {
            if (raw.len < 2 or raw[raw.len - 1] != raw[0]) {
                p.unsupported = true;
            } else if (raw[0] == '"') {
                if (std.mem.indexOfScalar(u8, raw, '\\') != null) p.unsupported = true;
            } else if (std.mem.indexOf(u8, raw[1 .. raw.len - 1], "''") != null) {
                p.unsupported = true;
            }
        },
        else => {},
    }
}

fn auditBlockScalarHeader(header: []const u8, p: *Parser) void {
    for (header[1..]) |c| {
        if (c == ' ' or c == '\t' or c == '#') break;
        if (c != '-' and c != '+') p.unsupported = true;
    }
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2) {
        if ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\'')) {
            return s[1 .. s.len - 1];
        }
    }
    return s;
}

/// Index of the mapping `:` in `body`, or null.
fn keyColonPos(body: []const u8) ?usize {
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (quote != 0) {
            if (c == quote and (quote != '"' or i == 0 or body[i - 1] != '\\')) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == '#') {
            if (i == 0 or body[i - 1] == ' ' or body[i - 1] == '\t') return null;
            continue;
        }
        if (c == ':') {
            // Mapping key only when `:` ends the token or is followed by space/comment.
            // Bare URLs like `http://example.com` are scalars, not keys.
            if (i + 1 == body.len or body[i + 1] == ' ' or body[i + 1] == '\t' or body[i + 1] == '#')
                return i;
        }
    }
    return null;
}

fn unquotedHash(s: []const u8) ?usize {
    var quote: u8 = 0;
    for (s, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == '#') {
            if (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t') return i;
            continue;
        }
    }
    return null;
}

test "parse simple playbook" {
    const src =
        \\- hosts: all
        \\  tasks:
        \\    - name: ping
        \\      ping:
        \\
    ;
    var forest = try parse(std.testing.allocator, src);
    defer forest.deinit();
    try std.testing.expectEqual(@as(usize, 1), forest.roots.len);
    const root = forest.roots[0];
    try std.testing.expect(root.isSeq());
    try std.testing.expectEqual(@as(usize, 1), root.items.len);
    const play = root.items[0];
    try std.testing.expect(play.isMap());
    const hosts = dom.findPair(play, "hosts") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("all", hosts.val.?.stringValue().?);
    const tasks = dom.findPair(play, "tasks") orelse return error.TestExpectedEqual;
    try std.testing.expect(tasks.val.?.isSeq());
    const task = tasks.val.?.items[0];
    try std.testing.expect(task.isMap());
    try std.testing.expect(dom.findPair(task, "name") != null);
    try std.testing.expect(dom.findPair(task, "ping") != null);
}

test "parse nested maps and quoted keys" {
    const src =
        \\foo:
        \\  bar: "baz"
        \\  qux: 1
        \\
    ;
    var forest = try parse(std.testing.allocator, src);
    defer forest.deinit();
    const root = forest.roots[0];
    try std.testing.expect(root.isMap());
    const foo = dom.findPair(root, "foo").?;
    try std.testing.expect(foo.val.?.isMap());
    const bar_val = dom.findPair(foo.val.?, "bar").?.val.?.stringValue().?;
    try std.testing.expectEqualStrings("baz", bar_val);
    try std.testing.expect(@intFromPtr(bar_val.ptr) >= @intFromPtr(src.ptr) and
        @intFromPtr(bar_val.ptr) + bar_val.len <= @intFromPtr(src.ptr) + src.len);
}

test "URL scalars are not mapping keys" {
    const src =
        \\- http://example.com
        \\- name: ping
        \\
    ;
    var forest = try parse(std.testing.allocator, src);
    defer forest.deinit();
    const root = forest.roots[0];
    try std.testing.expect(root.isSeq());
    try std.testing.expect(root.items[0].isScalar());
    try std.testing.expectEqualStrings("http://example.com", root.items[0].stringValue().?);
    try std.testing.expect(root.items[1].isMap());
}

test "block scalars end at dedented sequence items" {
    const src =
        \\- name: first
        \\  vars:
        \\    msg: |
        \\      text
        \\- name: second
        \\  vars:
        \\    msg: |
        \\      more
        \\
    ;
    var forest = try parse(std.testing.allocator, src);
    defer forest.deinit();
    const root = forest.roots[0];
    try std.testing.expect(root.isSeq());
    try std.testing.expectEqual(@as(usize, 2), root.items.len);
    const first = dom.findPair(root.items[0], "vars").?.val.?;
    try std.testing.expectEqualStrings("text\n", dom.findPair(first, "msg").?.val.?.value.?);
    const second = dom.findPair(root.items[1], "vars").?.val.?;
    try std.testing.expectEqualStrings("more\n", dom.findPair(second, "msg").?.val.?.value.?);
}

test "parseChecked accepts block YAML and rejects unmodeled constructs" {
    const plain =
        \\- hosts: all
        \\  tasks:
        \\    - name: ping
        \\      ansible.builtin.ping:
        \\
    ;
    var ok = try parseChecked(std.testing.allocator, plain);
    defer ok.deinit();
    try std.testing.expectEqual(@as(usize, 1), ok.roots.len);

    const flow =
        \\vars: {port: 80}
        \\
    ;
    try std.testing.expectError(error.UnsupportedYaml, parseChecked(std.testing.allocator, flow));
}
