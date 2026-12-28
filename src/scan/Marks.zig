//! What a leaf's inline pass can meet, counted: the bytes its constructs
//! start, end or part at. The block pass counts them as each leaf closes, and
//! `inline/Leaf.zig` sizes its memory by them, so a paragraph of prose takes
//! its length and only one of brackets or stars takes what they can make.
//!
//! Each count is of the bytes as written, and no less than what the inline
//! pass meets, whichever extensions are on.
const Marks = @This();
const std = @import("std");

/// The lines' bytes, a line feed counted after each.
bytes: u32 = 0,
lines: u32 = 0,
/// `*`, `_` and `~`.
delimiters: u32 = 0,
/// `` ` ``.
backticks: u32 = 0,
/// `$`.
dollars: u32 = 0,
/// `[` and `]`.
opening: u32 = 0,
closing: u32 = 0,
/// `<` and `>`.
less: u32 = 0,
greater: u32 = 0,
/// `\` and `&`: an escape, a hard break or a reference each.
escapes: u32 = 0,
/// `|`, in a table's cell an item, and the start of a piece of its line.
pipes: u32 = 0,
/// `www.` and `://`: each bare URL has one of its own.
urls: u32 = 0,
/// `@` between two other bytes of its line: each bare address has one of its
/// own.
addresses: u32 = 0,

/// Counts one more line of the leaf.
pub fn add(m: *Marks, line: []const u8) void {
    m.bytes += @intCast(line.len + 1);
    m.lines += 1;
    for (line, 0..) |c, i| switch (c) {
        '*', '_', '~' => m.delimiters += 1,
        '`' => m.backticks += 1,
        '$' => m.dollars += 1,
        '[' => m.opening += 1,
        ']' => m.closing += 1,
        '<' => m.less += 1,
        '>' => m.greater += 1,
        '\\', '&' => m.escapes += 1,
        '|' => m.pipes += 1,
        '.' => m.urls += @intFromBool(std.mem.endsWith(u8, line[0..i], "www")),
        ':' => m.urls += @intFromBool(std.mem.startsWith(u8, line[i + 1 ..], "//")),
        '@' => m.addresses += @intFromBool(i != 0 and i + 1 < line.len and line[i - 1] != '@'),
        else => {},
    };
}

/// Each count the greater of the two: what memory for either leaf holds.
pub fn widen(m: *Marks, other: Marks) void {
    inline for (@typeInfo(Marks).@"struct".field_names) |name| @field(m, name) = @max(@field(m, name), @field(other, name));
}

const testing = std.testing;

test "a line's marks are counted, a URL and an address where one can be" {
    var m: Marks = .{};
    m.add("*a* _b_ ~c~ `d` [e](f) <g> \\h &i; j|k $l$");
    m.add("www.a.b ww. http://c x:/y d@e @f g@");
    try testing.expectEqual(Marks{
        .bytes = 42 + 36,
        .lines = 2,
        .delimiters = 6,
        .backticks = 2,
        .dollars = 2,
        .opening = 1,
        .closing = 1,
        .less = 1,
        .greater = 1,
        .escapes = 2,
        .pipes = 1,
        .urls = 2,
        .addresses = 2,
    }, m);
    m.widen(.{ .lines = 1, .urls = 5 });
    try testing.expectEqual(2, m.lines);
    try testing.expectEqual(5, m.urls);
}
