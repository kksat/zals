const std = @import("std");

pub const Span = struct {
    start: usize,
    end: usize,

    pub fn isEmpty(self: Span) bool {
        return self.end <= self.start;
    }

    pub fn clamp(self: Span, len: usize) Span {
        const s = @min(self.start, len);
        const e = @min(@max(self.end, s), len);
        return .{ .start = s, .end = e };
    }
};

pub const FieldSpan = struct {
    name: []const u8,
    span: Span,
};

pub fn lookupFieldSpan(fields: []const FieldSpan, name: []const u8) ?Span {
    for (fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.span;
    }
    return null;
}

pub const LineCol = struct {
    line: u32,
    column: u32,
};

pub fn lineColAt(text: []const u8, offset: usize) LineCol {
    const clamped = @min(offset, text.len);
    var line: u32 = 1;
    var col: u32 = 1;
    var i: usize = 0;
    while (i < clamped) : (i += 1) {
        if (text[i] == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .column = col };
}

pub fn lineColAtLineStarts(line_starts: []const usize, offset: usize) LineCol {
    if (line_starts.len == 0) return .{ .line = 1, .column = 1 };
    var lo: usize = 0;
    var hi: usize = line_starts.len;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        if (line_starts[mid] <= offset) lo = mid else hi = mid;
    }
    return .{ .line = @intCast(lo + 1), .column = @intCast(offset - line_starts[lo] + 1) };
}

test "span clamp and lineColAt" {
    const text = "line1\n  line2\n";
    const lc = lineColAt(text, 8);
    try std.testing.expectEqual(@as(u32, 2), lc.line);
    try std.testing.expectEqual(@as(u32, 3), lc.column);
    const s = (Span{ .start = 100, .end = 50 }).clamp(text.len);
    try std.testing.expectEqual(text.len, s.start);
    try std.testing.expectEqual(text.len, s.end);
}

test "lineColAtLineStarts matches lineColAt" {
    const text = "line1\n  line2\nline3 caf\xc3\xa9\nlast";
    var line_starts: [4]usize = undefined;
    line_starts[0] = 0;
    var idx: usize = 1;
    for (text, 0..) |b, i| {
        if (b == '\n') {
            line_starts[idx] = i + 1;
            idx += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), idx);
    for ([_]usize{ 0, 1, 5, 6, 7, 8, 13, 14, 22, 23, 24, 25, 26, 29, 30 }) |offset| {
        const expected = lineColAt(text, offset);
        const actual = lineColAtLineStarts(line_starts[0..idx], offset);
        try std.testing.expectEqual(expected.line, actual.line);
        try std.testing.expectEqual(expected.column, actual.column);
    }
}
