//! Jinja expression scanner.
//!
//! Extracts root identifiers and, through separate entry points, field names
//! from Jinja expressions (`{{ … }}`, `{% … %}`) and bare-expression bodies
//! (the value of `when`, `loop`, and friends). Dot reads and static quoted
//! subscripts are fields, not root variables. Filter/test names, called methods,
//! Jinja keywords, and ordinary string literals are not field reads. After a
//! member dot, keyword spellings are ordinary field names.
//!
//! Offsets are absolute byte offsets into the document, so callers can map them
//! back to LSP positions without re-scanning.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Ident = struct {
    name: []const u8,
    /// Absolute byte offset of the identifier's first byte.
    start: usize,
    /// Absolute byte offset one past the identifier's last byte.
    end: usize,
};

const keywords = [_][]const u8{
    "and",      "or",        "not",      "in",       "is",
    "if",       "else",      "elif",     "endif",    "for",
    "endfor",   "set",       "endset",   "with",     "without",
    "context",  "import",    "from",     "as",       "macro",
    "endmacro", "block",     "endblock", "extends",  "include",
    "filter",   "endfilter", "raw",      "endraw",   "call",
    "endcall",  "do",        "trans",    "endtrans", "pluralize",
    "true",     "false",     "none",     "True",     "False",
    "None",
};

const python_keywords = [_][]const u8{
    "as",       "assert",   "async",  "await",  "break",
    "class",    "continue", "def",    "del",    "except",
    "finally",  "from",     "global", "import", "lambda",
    "nonlocal", "pass",     "raise",  "return", "try",
    "while",    "with",     "yield",
};

fn isKeyword(word: []const u8) bool {
    for (keywords) |k| if (std.mem.eql(u8, k, word)) return true;
    return false;
}

fn isPythonKeyword(word: []const u8) bool {
    for (python_keywords) |k| if (std.mem.eql(u8, k, word)) return true;
    return false;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn isValidIdentifier(word: []const u8) bool {
    if (word.len == 0 or !isIdentStart(word[0]) or isKeyword(word) or isPythonKeyword(word)) return false;
    for (word[1..]) |c| if (!isIdentChar(c)) return false;
    return true;
}

/// Scan a scalar's raw source text for Jinja expressions and append every root
/// identifier to `out`. `base` is the absolute offset of `raw` in the document.
pub fn scanScalar(
    allocator: Allocator,
    raw: []const u8,
    base: usize,
    out: *std.array_list.Managed(Ident),
) !void {
    return scanScalarNames(allocator, raw, base, .roots, out);
}

/// Field names read through dot access or static quoted subscripts, separately
/// from root identifiers. Quotes and brackets are not part of the emitted span.
pub fn scanScalarFields(allocator: Allocator, raw: []const u8, base: usize, out: *std.array_list.Managed(Ident)) !void {
    return scanScalarNames(allocator, raw, base, .fields, out);
}

const Names = enum { roots, fields };

fn scanScalarNames(
    allocator: Allocator,
    raw: []const u8,
    base: usize,
    names: Names,
    out: *std.array_list.Managed(Ident),
) !void {
    var i: usize = 0;
    while (i < raw.len) {
        if (i + 1 < raw.len and raw[i] == '{' and raw[i + 1] == '{') {
            const body_start = i + 2;
            const rel = closingDelimiter(raw[body_start..], "}}") orelse {
                try scanExpressionNames(allocator, raw[body_start..], base + body_start, names, false, out);
                return;
            };
            try scanExpressionNames(
                allocator,
                raw[body_start .. body_start + rel],
                base + body_start,
                names,
                false,
                out,
            );
            i = body_start + rel + 2;
        } else if (i + 1 < raw.len and raw[i] == '{' and raw[i + 1] == '%') {
            const body_start = i + 2;
            const rel = closingDelimiter(raw[body_start..], "%}") orelse {
                try scanExpressionNames(allocator, raw[body_start..], base + body_start, names, true, out);
                return;
            };
            if (tagIs(raw[body_start .. body_start + rel], "raw")) {
                // Raw contents are literal, including quotes, comments and
                // template-looking text. Resume only after a real endraw tag.
                i = rawBlockEnd(raw, body_start + rel + 2) orelse return;
                continue;
            }
            try scanExpressionNames(
                allocator,
                raw[body_start .. body_start + rel],
                base + body_start,
                names,
                true,
                out,
            );
            i = body_start + rel + 2;
        } else if (i + 1 < raw.len and raw[i] == '{' and raw[i + 1] == '#') {
            const rel = std.mem.indexOf(u8, raw[i + 2 ..], "#}") orelse return;
            i = i + 2 + rel + 2;
        } else {
            i += 1;
        }
    }
}

fn tagIs(body: []const u8, name: []const u8) bool {
    const start: usize = if (body.len > 0 and (body[0] == '-' or body[0] == '+')) 1 else 0;
    // Jinja accepts preservation at endraw's closing edge, but not raw's.
    const preserve_end = std.mem.eql(u8, name, "endraw");
    const ends_with_trim = body.len > 0 and body[body.len - 1] == '-';
    const ends_with_preserve = preserve_end and body.len > 0 and body[body.len - 1] == '+';
    const end = if (ends_with_trim or ends_with_preserve) body.len - 1 else body.len;
    if (end < start) return false;
    return std.mem.eql(u8, std.mem.trim(u8, body[start..end], " \t\r\n"), name);
}

fn rawBlockEnd(raw: []const u8, start: usize) ?usize {
    var i = start;
    while (std.mem.indexOfPos(u8, raw, i, "{%")) |open| {
        const body_start = open + 2;
        const rel = std.mem.indexOf(u8, raw[body_start..], "%}") orelse return null;
        if (tagIs(raw[body_start .. body_start + rel], "endraw")) return body_start + rel + 2;
        i = body_start;
    }
    return null;
}

/// Scan a bare expression body (no `{{ }}` delimiters) for root identifiers.
pub fn scanExpression(
    allocator: Allocator,
    text: []const u8,
    base: usize,
    out: *std.array_list.Managed(Ident),
) !void {
    return scanExpressionNames(allocator, text, base, .roots, false, out);
}

pub fn scanExpressionFields(
    allocator: Allocator,
    text: []const u8,
    base: usize,
    out: *std.array_list.Managed(Ident),
) !void {
    return scanExpressionNames(allocator, text, base, .fields, false, out);
}

fn scanExpressionNames(
    allocator: Allocator,
    text: []const u8,
    base: usize,
    names: Names,
    is_statement: bool,
    out: *std.array_list.Managed(Ident),
) !void {
    _ = allocator;
    // Only the tag's first word introduces a filter block or set target.
    // '-' trims whitespace and '+' preserves it at the tag's opening edge.
    const statement_start = skipWhitespace(text, if (text.len > 0 and (text[0] == '-' or text[0] == '+')) 1 else 0);
    const Prev = enum { other, dot, pipe, is_test, plugin_name, plugin_dot };
    var prev: Prev = .other;
    var can_subscript = false;
    // A set statement's namespace field target is a write. Only its RHS
    // (or capture-filter arguments) contributes field reads; root scanning
    // deliberately retains its existing behavior, without binding-flow inference.
    var assignment_target = false;
    var call_depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            i += 1;
            continue;
        }
        if (c == '[' and can_subscript and names == .fields) {
            const start = skipWhitespace(text, i + 1);
            if (start < text.len and (text[start] == '\'' or text[start] == '"')) {
                const end = skipString(text, start);
                const close = skipWhitespace(text, end);
                if (end > start + 1 and text[end - 1] == text[start] and close < text.len and text[close] == ']') {
                    // Names preserve raw literal contents; escapes are not decoded.
                    if (!assignment_target and !followedByCall(text, close + 1)) {
                        try out.append(.{
                            .name = text[start + 1 .. end - 1],
                            .start = base + start + 1,
                            .end = base + end - 1,
                        });
                    }
                    i = close + 1;
                    prev = .other;
                    continue;
                }
            }
        }
        if (c == '\'' or c == '"') {
            i = skipString(text, i);
            prev = .other;
            can_subscript = true;
            continue;
        }
        if (c == '.') {
            i += 1;
            prev = if (prev == .plugin_name) .plugin_dot else .dot;
            continue;
        }
        if (c == '|') {
            i += 1;
            assignment_target = false;
            prev = .pipe;
            continue;
        }
        if (isIdentStart(c)) {
            var j = i;
            while (j < text.len and isIdentChar(text[j])) j += 1;
            const word = text[i..j];
            const ordinary_name = !isKeyword(word) and prev != .pipe and prev != .is_test and prev != .plugin_dot;
            can_subscript = prev == .dot or ordinary_name;
            // Member/plugin context wins over keyword spelling: data.is is a
            // field, while acme.is.filter after a pipe is a qualified filter.
            if (prev == .dot) {
                if (names == .fields and !assignment_target and !followedByCall(text, j)) {
                    try out.append(.{ .name = word, .start = base + i, .end = base + j });
                }
                prev = .other;
            } else if (prev == .is_test and std.mem.eql(u8, word, "not")) {
                prev = .is_test;
            } else if (prev == .pipe or prev == .is_test or prev == .plugin_dot) {
                prev = .plugin_name;
            } else if (std.mem.eql(u8, word, "is")) {
                prev = .is_test;
            } else if (is_statement and i == statement_start and std.mem.eql(u8, word, "filter")) {
                prev = .pipe;
            } else if (is_statement and i == statement_start and std.mem.eql(u8, word, "set")) {
                assignment_target = names == .fields;
                prev = .other;
            } else if (isKeyword(word)) {
                prev = .other;
            } else {
                if (names == .roots and !(call_depth > 0 and followedByKeywordArgEquals(text, j))) {
                    try out.append(.{ .name = word, .start = base + i, .end = base + j });
                }
                prev = .other;
            }
            i = j;
            continue;
        }
        i += 1;
        if (c == '(') {
            call_depth += 1;
        } else if (c == ')' and call_depth > 0) {
            call_depth -= 1;
        } else if (c == '=') {
            assignment_target = false;
        }
        prev = .other;
        can_subscript = c == ']' or c == ')' or c == '}';
    }
}

/// Closing tag text inside a Jinja string is literal content, not a boundary.
/// An incomplete body still returns null so the caller scans its remainder.
fn closingDelimiter(text: []const u8, delimiter: []const u8) ?usize {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\'' or text[i] == '"') {
            i = skipString(text, i);
            continue;
        }
        if (std.mem.startsWith(u8, text[i..], delimiter)) return i;
        i += 1;
    }
    return null;
}

fn followedByCall(text: []const u8, start: usize) bool {
    const next = skipWhitespace(text, start);
    return next < text.len and text[next] == '(';
}

fn followedByKeywordArgEquals(text: []const u8, start: usize) bool {
    const next = skipWhitespace(text, start);
    if (next >= text.len or text[next] != '=') return false;
    return next + 1 >= text.len or text[next + 1] != '=';
}

fn skipWhitespace(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len and std.ascii.isWhitespace(text[i])) : (i += 1) {}
    return i;
}

fn skipString(text: []const u8, start: usize) usize {
    const quote = text[start];
    var i = start + 1;
    while (i < text.len) {
        if (text[i] == '\\') {
            i = @min(i + 2, text.len);
            continue;
        }
        if (text[i] == quote) return i + 1;
        i += 1;
    }
    return text.len;
}

const testing = std.testing;

fn collect(raw: []const u8) ![]Ident {
    var list = std.array_list.Managed(Ident).init(testing.allocator);
    errdefer list.deinit();
    try scanScalar(testing.allocator, raw, 0, &list);
    return list.toOwnedSlice();
}

fn collectExpr(raw: []const u8) ![]Ident {
    var list = std.array_list.Managed(Ident).init(testing.allocator);
    errdefer list.deinit();
    try scanExpression(testing.allocator, raw, 0, &list);
    return list.toOwnedSlice();
}

test "simple interpolation" {
    const ids = try collect("{{ foo }}");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 1), ids.len);
    try testing.expectEqualStrings("foo", ids[0].name);
    try testing.expectEqual(@as(usize, 3), ids[0].start);
    try testing.expectEqual(@as(usize, 6), ids[0].end);
}

test "attribute and filter and test names are skipped" {
    const ids = try collect("{{ user.name | default('x') is defined }}");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 1), ids.len);
    try testing.expectEqualStrings("user", ids[0].name);
}

test "subscript identifiers are references" {
    const ids = try collect("{{ foo[bar] }}");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 2), ids.len);
    try testing.expectEqualStrings("foo", ids[0].name);
    try testing.expectEqualStrings("bar", ids[1].name);
}

test "is not skips the test name" {
    const ids = try collect("{{ x is not defined }}");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 1), ids.len);
    try testing.expectEqualStrings("x", ids[0].name);
}

test "statement blocks" {
    const ids = try collect("{% for item in items %}{{ item }}{% endfor %}");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 3), ids.len);
    try testing.expectEqualStrings("item", ids[0].name);
    try testing.expectEqualStrings("items", ids[1].name);
    try testing.expectEqualStrings("item", ids[2].name);
}

test "comments are ignored" {
    const ids = try collect("{# {{ foo }} #}bar");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 0), ids.len);
}

test "bare expression" {
    const ids = try collectExpr("foo == bar and baz");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 3), ids.len);
    try testing.expectEqualStrings("foo", ids[0].name);
    try testing.expectEqualStrings("bar", ids[1].name);
    try testing.expectEqualStrings("baz", ids[2].name);
}

test "string literals are skipped" {
    const ids = try collectExpr("foo == 'bar' or baz == \"qux\"");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 2), ids.len);
    try testing.expectEqualStrings("foo", ids[0].name);
    try testing.expectEqualStrings("baz", ids[1].name);
}

test "offsets are absolute" {
    const ids = try collect("xx {{ foo }}");
    defer testing.allocator.free(ids);
    try testing.expectEqual(@as(usize, 1), ids.len);
    try testing.expectEqual(@as(usize, 6), ids[0].start);
    try testing.expectEqual(@as(usize, 9), ids[0].end);
}

test "isValidIdentifier rejects Jinja and Python keywords" {
    for ([_][]const u8{ "app_port", "_private", "var2" }) |valid| {
        try testing.expect(isValidIdentifier(valid));
    }
    for ([_][]const u8{
        "",
        "1port",
        "a-b",
        "true",
        "None",
        "class",
        "def",
        "lambda",
        "return",
        "pass",
        "yield",
        "async",
        "await",
    }) |invalid| {
        try testing.expect(!isValidIdentifier(invalid));
    }
}
