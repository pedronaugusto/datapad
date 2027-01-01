//! What a heading's or a fenced div's braces say: `{#id .class key=value}`,
//! an id, classes and pairs in any order with spaces or tabs between them. A
//! value may be quoted, `key="two words"`; nothing in it is an escape.
const Attributes = @This();
const std = @import("std");
const chars = @import("scan/chars.zig");

/// What is between the braces and not read yet.
rest: []const u8,

pub const Attribute = union(enum) {
    /// `#id`, its `#` left out.
    id: []const u8,
    /// `.class`, its `.` left out.
    class: []const u8,
    /// `name=value`: the name is letters, digits, `-` and `_`.
    pair: struct { name: []const u8, value: []const u8 },
};

/// The attributes in `text`, from its `{` to its `}`; none for an empty text.
/// `find` found them.
pub fn of(text: []const u8) Attributes {
    return .{ .rest = if (text.len < 2) "" else text[1 .. text.len - 1] };
}

pub fn next(a: *Attributes) ?Attribute {
    const s = std.mem.trimStart(u8, a.rest, " \t");
    a.rest = "";
    if (s.len == 0) return null;
    const read = one(s) orelse return null;
    a.rest = s[read.end..];
    return read.attribute;
}

const Read = struct { attribute: Attribute, end: usize };

/// The attribute `s` starts with, a space or its end after it.
fn one(s: []const u8) ?Read {
    var end: usize = 0;
    while (end < s.len and !chars.isSpaceOrTab(s[end]) and s[end] != '=' and s[end] != '"') end += 1;
    // HTML ends a class at a form feed too, and what is after it would be another.
    if (std.mem.findAny(u8, s[0..end], "\x0b\x0c") != null) return null;
    switch (s[0]) {
        '#', '.' => {
            if (end < s.len and !chars.isSpaceOrTab(s[end])) return null;
            const name = s[1..end];
            if (name.len == 0) return null;
            if (s[0] == '.') return .{ .attribute = .{ .class = name }, .end = end };
            // A footnote's, which no text spells.
            if (std.mem.startsWith(u8, name, "fn:") or std.mem.startsWith(u8, name, "fnref:")) return null;
            return .{ .attribute = .{ .id = name }, .end = end };
        },
        else => {},
    }
    const name = s[0..end];
    if (name.len == 0 or end >= s.len or s[end] != '=') return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    const start = end + 1;
    if (start < s.len and s[start] == '"') {
        const quote = std.mem.findScalarPos(u8, s, start + 1, '"') orelse return null;
        if (quote + 1 < s.len and !chars.isSpaceOrTab(s[quote + 1])) return null;
        return .{ .attribute = .{ .pair = .{ .name = name, .value = s[start + 1 .. quote] } }, .end = quote + 1 };
    }
    end = start;
    while (end < s.len and !chars.isSpaceOrTab(s[end])) : (end += 1) if (s[end] == '"' or s[end] == '=') return null;
    if (end == start) return null;
    return .{ .attribute = .{ .pair = .{ .name = name, .value = s[start..end] } }, .end = end };
}

/// Where the attributes `line` ends with start: its last `{`, at its start or
/// after a space, with a `}` last and every word between them an attribute.
/// Null where it ends with none.
pub fn find(line: []const u8) ?usize {
    if (line.len < 2 or line[line.len - 1] != '}') return null;
    const start = std.mem.findScalarLast(u8, line, '{') orelse return null;
    if (start != 0 and !chars.isSpaceOrTab(line[start - 1])) return null;
    var s = std.mem.trim(u8, line[start + 1 .. line.len - 1], " \t");
    if (s.len == 0) return null;
    while (s.len != 0) {
        const read = one(s) orelse return null;
        s = std.mem.trimStart(u8, s[read.end..], " \t");
    }
    return start;
}

const testing = std.testing;

test "attributes end a line, every word between the braces one" {
    const line = "Title {#top .a\t.b lang=pt title=\"two words\"}";
    const start = find(line).?;
    try testing.expectEqual(6, start);
    var a: Attributes = .of(line[start..]);
    try testing.expectEqualStrings("top", a.next().?.id);
    try testing.expectEqualStrings("a", a.next().?.class);
    try testing.expectEqualStrings("b", a.next().?.class);
    try testing.expectEqualDeep(Attribute{ .pair = .{ .name = "lang", .value = "pt" } }, a.next().?);
    try testing.expectEqualDeep(Attribute{ .pair = .{ .name = "title", .value = "two words" } }, a.next().?);
    try testing.expectEqual(null, a.next());
    try testing.expectEqual(0, find("{.a}"));
    for ([_][]const u8{
        "",            "}",           "{}",         "{ }",          "the set {x}", "a{.b}",       "a {.b} c",
        "a \\{.b}",    "a {.b c}",    "a {#}",      "a {.}",        "a {k=}",      "a {k=\"v}",   "a {k=\"v\"w}",
        "a {=v}",      "a {k=a=b}",   "a {#fn:1}",  "a {#fnref:1}", "a {<k>=v}",   "a {.b\"c\"}", "{.a",
        "a {.b\x0cc}", "a {#b\x0cc}", "a {.b\x0b}",
    }) |text| try testing.expectEqual(null, find(text));
    var none: Attributes = .of("");
    try testing.expectEqual(null, none.next());
}
