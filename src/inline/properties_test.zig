//! The events' guarantees over generated text: Markdown drawn from the
//! pieces of every inline construct and the block markers around them,
//! under any set of extensions, parsed, and every event held to what the
//! stream promises its readers.
const std = @import("std");
const shakedown = @import("shakedown");
const Document = @import("../Document.zig");
const Events = @import("../Events.zig");
const Span = @import("../Span.zig");
const html = @import("../html.zig");
const Extensions = @import("../Extensions.zig").Extensions;

const testing = std.testing;
const gen = shakedown.gen;

const prefixes = [_][]const u8{ "", "", "", "", "> ", "- ", "1. ", "    ", "# ", "\t", "> [!NOTE]\n> ", "[^a]: ", "    [^b]: " };
const pieces = [_][]const u8{
    "a",     "b c",   " ",         "  ",     "\t",    "*",        "**",        "***",          "_",       "__",
    "`",     "``",    "[",         "]",      "](/u)", "](<a b>)", "](/u 't')", "[x]",          "[x][]",   "[y][x]",
    "![",    "<",     ">",         "<a>",    "</a>",  "<a b='",   "<!--",      "-->",          "<?",      "?>",
    "&amp;", "&#35;", "&#x;",      "&ngE;",  "\\",    "\\*",      "\\[",       "<http://a.b>", "<a@b.c>", "(",
    ")",     "\"t\"", "'",         "\u{e9}", "\xff",  "\x00",     "x*y",       "_a_",          "!",       "&",
    "[[",    "]]",    "|",         "[[a]]",  "[[a|",  "![[",      "~",         "~~",           "| b |",   "www.a.b",
    "\\|",   "\\\\|", "| b\\|c |", "[^a]",   "[^",    "![^b]",    "$",         "$$",           "$x$",     "$`",
};
/// What a text may start with: front matter, closed or not.
const heads = [_][]const u8{ "", "", "---\nk: v\n---\n", "+++\nk = 1\n+++\n", "---\n", "---\n...\n" };
const definitions = [_][]const u8{ "[x]: /u 't'\n", "[y]: <v w>\n", "" };

fn draw(s: *shakedown.Source, buffer: []u8) []const u8 {
    var len: usize = 0;
    len += put(buffer[len..], heads[gen.intRange(s, usize, 0, heads.len - 1)]);
    len += put(buffer[len..], definitions[gen.intRange(s, usize, 0, definitions.len - 1)]);
    const lines = gen.intRange(s, usize, 1, 6);
    for (0..lines) |_| {
        len += put(buffer[len..], prefixes[gen.intRange(s, usize, 0, prefixes.len - 1)]);
        const count = gen.intRange(s, usize, 0, 10);
        for (0..count) |_| len += put(buffer[len..], pieces[gen.intRange(s, usize, 0, pieces.len - 1)]);
        len += put(buffer[len..], if (gen.intRange(s, u8, 0, 5) == 0) "\n\n" else "\n");
    }
    return buffer[0..len];
}

fn put(to: []u8, bytes: []const u8) usize {
    const n = @min(to.len, bytes.len);
    @memcpy(to[0..n], bytes[0..n]);
    return n;
}

fn inside(inner: Span, outer: Span) bool {
    return outer.start.compare(inner.start) != .gt and inner.end.compare(outer.end) != .gt;
}

/// Every guarantee of the events over `text`.
fn check(text: []const u8, extensions: Extensions) !void {
    var document = try Document.parse(testing.allocator, text, .{ .extensions = extensions });
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    // The nodes open: their events.
    var open: [64]Events.Event = undefined;
    var depth: usize = 0;
    var last_start: Span.Offset = .fromRaw(0);
    var in_cell = false;
    const length: Span.Offset = .fromRaw(@intCast(text.len));
    while (try events.next()) |e| {
        try testing.expect(e.span.start.compare(e.span.end) != .gt);
        try testing.expect(e.span.end.compare(length) != .gt);
        if (depth > 0) try testing.expect(inside(e.span, open[depth - 1].span));
        switch (e.kind) {
            .enter => |n| {
                // The footnotes come after the text, each where it is written.
                if (n == .footnote) {
                    try testing.expectEqual(0, depth);
                    last_start = .fromRaw(0);
                }
                try testing.expect(e.span.start.compare(last_start) != .lt);
                last_start = e.span.start;
                switch (n) {
                    .link, .image => |l| {
                        if (l.kind != .reference and l.kind != .collapsed and l.kind != .shortcut) try testing.expect(inside(l.destination, e.span));
                        if (events.title(l)) |t| try testing.expect(t.end.compare(length) != .gt);
                        if (events.label(l)) |t| try testing.expect(inside(t, e.span));
                    },
                    .table_cell => in_cell = true,
                    else => {},
                }
                open[depth] = e;
                depth += 1;
            },
            .exit => |n| {
                // An exit closes the last node entered, with its span.
                try testing.expect(depth > 0);
                depth -= 1;
                if (n == .table_cell) in_cell = false;
                const entered = open[depth];
                try testing.expectEqual(std.meta.activeTag(entered.kind.enter), std.meta.activeTag(n));
                try testing.expect(std.meta.eql(entered.span, e.span));
                try testing.expect(std.meta.eql(entered.kind.enter, n));
            },
            else => {
                try testing.expect(e.span.start.compare(last_start) != .lt);
                last_start = e.span.start;
                const bytes = e.span.of(text);
                switch (e.kind) {
                    // Text never crosses a line, and a cell's pipe is an escape.
                    .text => for (bytes) |c| try testing.expect(c != '\n' and c != '\r' and !(in_cell and c == '|')),
                    .escape => try testing.expect(bytes.len == 2 and bytes[0] == '\\'),
                    .footnote_reference => |f| {
                        try testing.expect(std.mem.startsWith(u8, bytes, "[^") and bytes[bytes.len - 1] == ']');
                        try testing.expect(inside(f.label, e.span));
                        try testing.expect(f.number != 0 and f.use <= events.footnoteUses(f.number));
                    },
                    .reference => try testing.expect(bytes[0] == '&' and bytes[bytes.len - 1] == ';'),
                    .code => |piece| {
                        try testing.expect(bytes[0] == '`' and bytes[bytes.len - 1] == '`');
                        try testing.expect(inside(piece, e.span));
                        for (piece.of(text)) |c| try testing.expect(c != '\n' and c != '\r');
                    },
                    .math => |m| {
                        try testing.expect(bytes[0] == '$' and bytes[bytes.len - 1] == '$');
                        try testing.expect(inside(m.content, e.span));
                        for (m.content.of(text)) |c| try testing.expect(c != '\n' and c != '\r');
                    },
                    .html => |piece| {
                        try testing.expect(inside(piece, e.span));
                        for (piece.of(text)) |c| try testing.expect(c != '\n' and c != '\r');
                    },
                    else => {},
                }
            },
        }
    }
    try testing.expectEqual(0, depth);
}

test "the events' guarantees hold on generated text" {
    try shakedown.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown.Case) anyerror!void {
            var buffer: [1024]u8 = undefined;
            const s = case.source;
            // Each extension on or off, so every syntax meets every other.
            const extensions: Extensions = .{
                .tables = gen.intRange(s, u8, 0, 1) == 1,
                .task_lists = gen.intRange(s, u8, 0, 1) == 1,
                .strikethrough = gen.intRange(s, u8, 0, 1) == 1,
                .autolinks = gen.intRange(s, u8, 0, 1) == 1,
                .tagfilter = gen.intRange(s, u8, 0, 1) == 1,
                .wikilinks = gen.intRange(s, u8, 0, 1) == 1,
                .front_matter = gen.intRange(s, u8, 0, 1) == 1,
                .heading_ids = gen.intRange(s, u8, 0, 1) == 1,
                .alerts = gen.intRange(s, u8, 0, 1) == 1,
                .footnotes = gen.intRange(s, u8, 0, 1) == 1,
                .math = gen.intRange(s, u8, 0, 1) == 1,
            };
            try check(draw(s, &buffer), extensions);
        }
    }.one, .{ .cases = 3000 });
}

fn render(w: *std.Io.Writer, text: []const u8, extensions: Extensions) !void {
    try html.render(testing.allocator, w, text, .{ .parse = .{ .extensions = extensions }, .html = .{ .unsafe = true } });
}

test "a table's cell reads as a paragraph of its text does, each `|` written `\\|`" {
    try shakedown.check(testing.allocator, {}, struct {
        fn one(_: void, case: *shakedown.Case) anyerror!void {
            const s = case.source;
            // The text starts and ends with a letter, so it is a paragraph whatever is between.
            var buffer: [256]u8 = undefined;
            var len = put(&buffer, "a ");
            for (0..gen.intRange(s, usize, 1, 12)) |_| len += put(buffer[len .. buffer.len - 2], pieces[gen.intRange(s, usize, 0, pieces.len - 1)]);
            len += put(buffer[len..], " z");
            const text = buffer[0..len];
            const definition = "\n\n[x]: /u 't'\n[|]: /bar\n";
            const others: Extensions = .{
                .tables = false,
                .strikethrough = gen.boolean(s),
                .autolinks = gen.boolean(s),
                .tagfilter = gen.boolean(s),
                .wikilinks = gen.boolean(s),
                .math = gen.boolean(s),
            };
            var tables = others;
            tables.tables = true;

            var plain: std.Io.Writer.Allocating = .init(testing.allocator);
            defer plain.deinit();
            try plain.writer.print("{s}{s}", .{ text, definition });
            var cell: std.Io.Writer.Allocating = .init(testing.allocator);
            defer cell.deinit();
            try cell.writer.writeAll("| ");
            for (text) |c| {
                if (c == '|') try cell.writer.writeByte('\\');
                try cell.writer.writeByte(c);
            }
            try cell.writer.print(" |\n|---|{s}", .{definition});

            var want: std.Io.Writer.Allocating = .init(testing.allocator);
            defer want.deinit();
            try render(&want.writer, plain.written(), others);
            var got: std.Io.Writer.Allocating = .init(testing.allocator);
            defer got.deinit();
            try render(&got.writer, cell.written(), tables);
            try testing.expectEqualStrings(try between(want.written(), "<p>", "</p>\n"), try between(got.written(), "<table>\n<thead>\n<tr>\n<th>", "</th>\n</tr>\n</thead>\n</table>\n"));
        }
    }.one, .{ .cases = 2000 });
}

/// `page` without `head` before it and `tail` after it.
fn between(page: []const u8, head: []const u8, tail: []const u8) error{TestUnexpectedResult}![]const u8 {
    try testing.expect(std.mem.startsWith(u8, page, head) and std.mem.endsWith(u8, page, tail));
    return page[head.len .. page.len - tail.len];
}
