//! Columns in a line as CommonMark 0.31.2 §2.2 counts them: a tab moves to
//! the next multiple of 4, and a block structure that takes part of a tab
//! leaves the rest of it as spaces for what follows.
const std = @import("std");

/// A place in a line: the byte it is at and the column it stands at.
pub const Cursor = struct {
    offset: u32 = 0,
    column: u32 = 0,
    /// The tab at `offset` is taken in part: `rest` of it is left, as spaces.
    partial_tab: bool = false,

    /// How many columns the byte at the cursor still spans: a tab up to its
    /// stop, any other byte one.
    fn width(c: Cursor, line: []const u8) u32 {
        return if (line[c.offset] == '\t') c.toStop() else 1;
    }

    fn toStop(c: Cursor) u32 {
        return 4 - c.column % 4;
    }

    /// Past `n` columns of the line, or to its end. A tab taken in part
    /// leaves the cursor on it.
    pub fn take(c: *Cursor, line: []const u8, n: u32) void {
        var left = n;
        while (left > 0 and c.offset < line.len) {
            const wide = c.width(line);
            const step = @min(wide, left);
            c.column += step;
            left -= step;
            c.partial_tab = step < wide;
            if (!c.partial_tab) c.offset += 1;
        }
    }

    /// Where the spaces and tabs at the cursor end.
    pub fn nonspace(c: Cursor, line: []const u8) Cursor {
        var end = c;
        while (end.offset < line.len and (line[end.offset] == ' ' or line[end.offset] == '\t')) end.take(line, end.width(line));
        return end;
    }

    /// The columns left of the tab at the cursor, taken in part: at most 3.
    pub fn rest(c: Cursor) u8 {
        return @intCast(c.toStop());
    }
};

const testing = std.testing;

test "a tab stops at the next multiple of four, and a part taken leaves the rest" {
    const start: Cursor = .{};
    try testing.expectEqual(Cursor{ .offset = 1, .column = 4 }, start.nonspace("\tx"));
    try testing.expectEqual(Cursor{ .offset = 5, .column = 6 }, start.nonspace("  \t  x"));
    // A tab after a column not on a stop.
    try testing.expectEqual(Cursor{ .offset = 2, .column = 4 }, start.nonspace(" \t"));
    // `>` then a tab: one column taken for the marker's space, two left.
    var c: Cursor = .{};
    c.take(">\tfoo", 2);
    try testing.expectEqual(Cursor{ .offset = 1, .column = 2, .partial_tab = true }, c);
    try testing.expectEqual(2, c.rest());
    try testing.expectEqual(Cursor{ .offset = 2, .column = 4 }, c.nonspace(">\tfoo"));
    c.take(">\tfoo", 2);
    try testing.expectEqual(Cursor{ .offset = 2, .column = 4 }, c);
}
