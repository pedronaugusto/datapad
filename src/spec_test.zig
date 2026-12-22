//! CommonMark 0.31.2's examples and GFM 0.29's extension examples, read
//! from the specs as they are published (testdata/commonmark,
//! testdata/gfm): each one's Markdown parsed, its events written as HTML
//! with raw HTML allowed, and compared with the spec's HTML byte for byte.
const std = @import("std");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Extensions = @import("Extensions.zig").Extensions;
const html = @import("html.zig");

const spec = @embedFile("commonmark_spec");
const gfm_spec = @embedFile("gfm_spec");

const fence = "````````````````````````````````";

const Example = struct { number: usize, markdown: []const u8, html: []const u8 };

/// A spec's examples whose tag is one of `tags` (`""` for an untagged
/// one), in order, numbered among all of the spec's examples, with each
/// `→` a tab, as the specs write tabs.
fn examples(gpa: std.mem.Allocator, text: []const u8, tags: []const []const u8) !std.ArrayList(Example) {
    var list: std.ArrayList(Example) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, fence ++ " example")) continue;
        number += 1;
        const tag = std.mem.trim(u8, line[fence.len + " example".len ..], " ");
        const wanted = for (tags) |t| {
            if (std.mem.eql(u8, t, tag)) break true;
        } else false;
        if (!wanted) continue;
        var markdown: std.ArrayList(u8) = .empty;
        var out: std.ArrayList(u8) = .empty;
        var into = &markdown;
        while (lines.next()) |l| {
            if (std.mem.eql(u8, l, fence)) break;
            if (std.mem.eql(u8, l, ".")) {
                into = &out;
                continue;
            }
            try appendTabs(gpa, into, l);
            try into.append(gpa, '\n');
        }
        try list.append(gpa, .{ .number = number, .markdown = try markdown.toOwnedSlice(gpa), .html = try out.toOwnedSlice(gpa) });
    }
    return list;
}

fn appendTabs(gpa: std.mem.Allocator, to: *std.ArrayList(u8), line: []const u8) !void {
    var it = std.mem.splitSequence(u8, line, "\u{2192}");
    var first = true;
    while (it.next()) |part| {
        if (!first) try to.append(gpa, '\t');
        first = false;
        try to.appendSlice(gpa, part);
    }
}

/// `markdown` as HTML by `parse`, the events and `write`, each called here.
fn written(gpa: std.mem.Allocator, markdown: []const u8, extensions: Extensions, options: html.Options) ![]u8 {
    var document = try Document.parse(gpa, markdown, .{ .extensions = extensions });
    defer document.deinit();
    var events = try Events.init(gpa, &document);
    defer events.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try html.write(&out.writer, &events, options);
    return out.toOwnedSlice();
}

fn render(gpa: std.mem.Allocator, markdown: []const u8, extensions: Extensions) ![]u8 {
    return written(gpa, markdown, extensions, .{ .unsafe = true });
}

fn renderSafe(gpa: std.mem.Allocator, markdown: []const u8, extensions: Extensions) ![]u8 {
    return written(gpa, markdown, extensions, .{});
}

test "every CommonMark 0.31.2 example gives the spec's HTML" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try examples(a, spec, &.{""});
    try std.testing.expectEqual(652, all.items.len);
    try expectAll(a, all.items, .commonmark);
}

test "every GFM 0.29 extension example gives the spec's HTML" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Task list items' examples are tagged `disabled`, as cmark-gfm's runner skips them.
    const all = try examples(a, gfm_spec, &.{ "table", "disabled", "strikethrough", "autolink", "tagfilter" });
    try std.testing.expectEqual(24, all.items.len);
    try expectAll(a, all.items, .gfm);
}

test "render writes what parse, events and write do" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try examples(a, spec, &.{""});
    try std.testing.expectEqual(652, all.items.len);
    for (all.items) |e| for ([_]Extensions{ .commonmark, .gfm }) |extensions| for ([_]html.Options{ .{}, .{ .unsafe = true, .soft_break = .br } }) |options| {
        // What `render` itself allocates is freed: the arena holds only the outputs.
        var out: std.Io.Writer.Allocating = .init(a);
        try html.render(std.testing.allocator, &out.writer, e.markdown, .{ .parse = .{ .extensions = extensions }, .html = options });
        try std.testing.expectEqualStrings(try written(a, e.markdown, extensions, options), out.written());
    };
}

fn expectAll(a: std.mem.Allocator, all: []const Example, extensions: Extensions) !void {
    var failed: usize = 0;
    for (all) |e| {
        const got = try render(a, e.markdown, extensions);
        if (std.mem.eql(u8, got, e.html)) continue;
        failed += 1;
        if (failed <= 30) std.log.err("example {d}:\n{s}--- want\n{s}--- got\n{s}", .{ e.number, e.markdown, e.html, got });
    }
    if (failed != 0) std.log.err("{d} of {d} examples differ", .{ failed, all.len });
    try std.testing.expectEqual(0, failed);
}

test "safe by default: raw HTML is left out, and a destination that runs script is emptied" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "<div>\n*x*\n</div>\n", "<!-- raw HTML omitted -->\n" },
        .{ "a <b>c</b>\n", "<p>a <!-- raw HTML omitted -->c<!-- raw HTML omitted --></p>\n" },
        .{ "[a](javascript:alert(1))\n", "<p><a href=\"\">a</a></p>\n" },
        .{ "[a](JAVASCRIPT:x) [b](vbscript:x) [c](file:///etc) [d](data:text/html,x)\n", "<p><a href=\"\">a</a> <a href=\"\">b</a> <a href=\"\">c</a> <a href=\"\">d</a></p>\n" },
        .{ "![a](data:image/png;base64,AA==)\n", "<p><img src=\"data:image/png;base64,AA==\" alt=\"a\" /></p>\n" },
        .{ "<javascript:x>\n", "<p><a href=\"\">javascript:x</a></p>\n" },
        .{ "a\x00b &#0;\n", "<p>a\u{FFFD}b \u{FFFD}</p>\n" },
    };
    for (cases) |c| {
        const got = try renderSafe(gpa, c[0], .commonmark);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

/// How a test spells a scheme: each of its characters by `spell`.
const Spelling = enum {
    written,
    upper,
    mixed,
    decimal,
    hex,
    named_colon,
    escaped_colon,
    all_references,

    fn write(s: Spelling, w: *std.Io.Writer, scheme: []const u8) !void {
        for (scheme, 0..) |c, i| switch (s) {
            .written => try w.writeByte(c),
            .upper => try w.writeByte(std.ascii.toUpper(c)),
            .mixed => try w.writeByte(if (i % 2 == 0) std.ascii.toUpper(c) else c),
            .decimal => if (i == 2) try w.print("&#{d};", .{c}) else try w.writeByte(c),
            .hex => if (i == 0) try w.print("&#x{X};", .{c}) else try w.writeByte(c),
            .named_colon => if (c == ':') try w.writeAll("&colon;") else try w.writeByte(c),
            .escaped_colon => if (c == ':') try w.writeAll("\\:") else try w.writeByte(c),
            .all_references => try w.print("&#{d};", .{if (i % 2 == 0) std.ascii.toUpper(c) else c}),
        };
    }
};

test "safe by default: a destination is judged by the URL it means, however it is spelled and wherever it is written" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const forms = [_]struct { before: []const u8, after: []const u8, want: []const u8 }{
        .{ .before = "[a](", .after = "x)\n", .want = "<p><a href=\"\">a</a></p>\n" },
        .{ .before = "[a](<", .after = "x y> \"t\")\n", .want = "<p><a href=\"\" title=\"t\">a</a></p>\n" },
        .{ .before = "[a][r] [r][] [r]\n\n[r]: ", .after = "x\n", .want = "<p><a href=\"\">a</a> <a href=\"\">r</a> <a href=\"\">r</a></p>\n" },
        .{ .before = "![a](", .after = "x)\n", .want = "<p><img src=\"\" alt=\"a\" /></p>\n" },
        .{ .before = "![a][r]\n\n[r]: <", .after = "x>\n", .want = "<p><img src=\"\" alt=\"a\" /></p>\n" },
    };
    for ([_][]const u8{ "javascript:", "vbscript:", "file:", "data:" }) |scheme| for (std.enums.values(Spelling)) |spelling| for (forms) |form| {
        var markdown: std.Io.Writer.Allocating = .init(a);
        try markdown.writer.writeAll(form.before);
        try spelling.write(&markdown.writer, scheme);
        try markdown.writer.writeAll(form.after);
        try std.testing.expectEqualStrings(form.want, try renderSafe(a, markdown.written(), .commonmark));
    };
}

test "safe by default: what a browser drops before a scheme or inside it is percent-encoded, so the URL has no scheme" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "[a](&#32;javascript:x)\n", "<p><a href=\"%20javascript:x\">a</a></p>\n" },
        .{ "[a](&#1;javascript:x)\n", "<p><a href=\"%01javascript:x\">a</a></p>\n" },
        .{ "[a](\u{1}javascript:x)\n", "<p>[a](\u{1}javascript:x)</p>\n" },
        .{ "[a](<\u{1}javascript:x>)\n", "<p><a href=\"%01javascript:x\">a</a></p>\n" },
        .{ "[a](java&Tab;script:x)\n", "<p><a href=\"java%09script:x\">a</a></p>\n" },
        .{ "[a](<java\tscript:x>)\n", "<p><a href=\"java%09script:x\">a</a></p>\n" },
        .{ "[a](java&NewLine;script&#13;:x)\n", "<p><a href=\"java%0Ascript%0D:x\">a</a></p>\n" },
        // A reference resolves once: what it spells is not one again.
        .{ "[a](java&amp;#115;cript:x)\n", "<p><a href=\"java&amp;#115;cript:x\">a</a></p>\n" },
        .{ "[a](%6Aavascript:x)\n", "<p><a href=\"%6Aavascript:x\">a</a></p>\n" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try renderSafe(a, c[0], .commonmark));
}

test "safe by default: a destination that is let through is written as unsafe writes it, and only the four image types of data: are" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "data:image/png;base64,AA==", "DATA:image/GIF,x", "data:image/jpeg;x", "data:image/webp,", "dat&#97;:image/png,x",
        "http://e.com/?a=1&amp;b=2",  "javascript",       "/javascript:x",     "x?javascript:",    "files:x",
    }) |url| {
        const markdown = try std.mem.concat(a, u8, &.{ "![a](", url, ") [b](", url, ")\n" });
        try std.testing.expectEqualStrings(try render(a, markdown, .commonmark), try renderSafe(a, markdown, .commonmark));
    }
    for ([_][]const u8{ "data:image/png+xml,x", "data:image/pngx,x", "data:image/svg+xml,x", "data:image/,x", "data:,x" }) |url| {
        const markdown = try std.mem.concat(a, u8, &.{ "[a](", url, ")\n" });
        try std.testing.expectEqualStrings("<p><a href=\"\">a</a></p>\n", try renderSafe(a, markdown, .commonmark));
    }
    // A wikilink's target and an autolink's have nothing to resolve: what is written is the URL.
    try std.testing.expectEqualStrings("<p><a href=\"\">x</a> <a href=\"java&amp;#115;cript:x\">y</a> <a href=\"javascript%5C:x\">z</a> <img src=\"\" alt=\"w\" /></p>\n", try renderSafe(a, "[[JavaScript:x|x]] [[java&#115;cript:x|y]] [[javascript\\:x|z]] ![[file:x|w]]\n", .{ .wikilinks = true }));
    try std.testing.expectEqualStrings("<p><a href=\"\">FILE:x</a> <a href=\"mailto:a@b.c\">a@b.c</a></p>\n", try renderSafe(a, "<FILE:x> <a@b.c>\n", .commonmark));
}
