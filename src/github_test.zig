//! What GitHub reads past GFM's spec: heading ids and alerts. The events, the HTML, and
//! what a stranger's text may not do with them: name an element of the page
//! around it, or give two elements one name.
const std = @import("std");
const shakedown = @import("shakedown");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Extensions = @import("Extensions.zig").Extensions;
const html = @import("html.zig");
const dump = @import("testing/events.zig");
const blocks = @import("testing/dump.zig");

const testing = std.testing;

fn expectHtml(markdown: []const u8, options: html.RenderOptions, want: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try html.render(testing.allocator, &out.writer, markdown, options);
    try testing.expectEqualStrings(want, out.written());
}

fn renderInto(gpa: std.mem.Allocator, buffer: []u8, text: []const u8, extensions: Extensions) !void {
    var w: std.Io.Writer = .fixed(buffer);
    try html.render(gpa, &w, text, .{ .parse = .{ .extensions = extensions } });
}

/// `text` rendered under each allocation that fails in turn.
fn expectFreed(text: []const u8, extensions: Extensions) !void {
    var buffer: [4096]u8 = undefined;
    var backing: shakedown.alloc.NoResize = .init(testing.allocator); // a growth in place would move the count
    try testing.checkAllAllocationFailures(backing.allocator(), renderInto, .{ &buffer, text, extensions });
}

const ids: Document.Options = .{ .extensions = .{ .heading_ids = true } };

test "a heading's id is what it reads as: escapes, references, code and links, not an image, HTML or markup" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "# Getting *started*, now", "getting-started-now" },
        .{ "## a\\*b &amp; &eacute; `C d`", "ab--\u{e9}-c-d" },
        .{ "# [the docs](/u 't') ![logo](/i) <b>x</b>", "the-docs--x" },
        .{ "a `b\nc`\nd\n===", "a-b-cd" },
        .{ "# ![only](/i)", null },
        .{ "#", null },
        .{ "a paragraph", null },
    };
    for (cases) |c| {
        var document = try Document.parse(testing.allocator, c[0], ids);
        defer document.deinit();
        var events = try Events.init(testing.allocator, &document);
        defer events.deinit();
        var got: ?[]const u8 = null;
        while (try events.next()) |e| switch (e.kind) {
            .enter => |n| if (n == .heading) {
                got = events.headingId();
            },
            // The same from the heading's enter to its exit.
            else => try testing.expectEqual(got, events.headingId()),
        };
        try testing.expectEqual(null, events.headingId());
        if (c[1]) |want| try testing.expectEqualStrings(want, got orelse return error.TestNoId) else try testing.expectEqual(null, got);
    }
}

test "headings have no id where none is asked for" {
    try expectHtml("# a\n\n[x](#a)\n", .{}, "<h1>a</h1>\n<p><a href=\"#a\">x</a></p>\n");
}

test "an id is every heading's own: repeated, and spelled as a number would make it" {
    try expectHtml("# a\n\n# a\n\n# a-1\n\n> # A!\n", .{ .parse = ids, .html = .{ .id_prefix = "" } },
        \\<h1 id="a">a</h1>
        \\<h1 id="a-1">a</h1>
        \\<h1 id="a-1-1">a-1</h1>
        \\<blockquote>
        \\<h1 id="a-2">A!</h1>
        \\</blockquote>
        \\
    );
}

test "an id starts with the page's prefix, and a link to a heading leads to it however its `#` is spelled" {
    const text = "# location\n\n[a](#location) [b](\\#location) [c](&num;x&amp;y) [d](/p#location) [e](#) ![f](#g) [h]\n\n[h]: <#location> 't'\n";
    try expectHtml(text, .{ .parse = ids },
        \\<h1 id="user-content-location">location</h1>
        \\<p><a href="#user-content-location">a</a> <a href="#user-content-location">b</a> <a href="#user-content-x&amp;y">c</a> <a href="/p#location">d</a> <a href="#">e</a> <img src="#g" alt="f" /> <a href="#user-content-location" title="t">h</a></p>
        \\
    );
    try expectHtml("# a\n\n[a](#a)\n", .{ .parse = ids, .html = .{ .id_prefix = "\"><b" } }, "<h1 id=\"&quot;&gt;&lt;ba\">a</h1>\n<p><a href=\"#%22%3E%3Cba\">a</a></p>\n");
}

test "a caller's id takes a heading's place, with no prefix, and its own link is as given" {
    var document = try Document.parse(testing.allocator, "# a [b](#c)\n", ids);
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var page: html.Page = .init(&out.writer, &events, .{});
    while (try events.next()) |e| {
        if (e.kind == .enter) switch (e.kind.enter) {
            .heading => try page.enter(e, .{ .id = "top" }),
            .link => try page.enter(e, .{ .destination = "#top" }),
            else => try page.event(e),
        } else try page.event(e);
    }
    try page.finish();
    try testing.expectEqualStrings("<h1 id=\"top\">a <a href=\"#top\">b</a></h1>\n", out.written());
}

test "ids stay as they are until the stream ends, for a table of contents" {
    var document = try Document.parse(testing.allocator, "# b\n\n## a\n\n## a\n\ntext\n", ids);
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var contents: [3][]const u8 = undefined;
    var n: usize = 0;
    while (try events.next()) |e| if (e.kind == .enter and e.kind.enter == .heading) {
        contents[n] = events.headingId() orelse return error.TestNoId;
        n += 1;
    };
    for ([_][]const u8{ "b", "a", "a-1" }, contents) |want, got| try testing.expectEqualStrings(want, got);
}

const alerts: Document.Options = .{ .extensions = .{ .alerts = true } };

test "a quote whose first line is an alert's marker is an alert, and the line no part of what it holds" {
    try blocks.expect("> [!NOTE]\n> Useful *information*.\n>\n> - a\n", alerts,
        \\alert note
        \\  para
        \\    |Useful *information*.
        \\  list - tight
        \\    item
        \\      para
        \\        |a
        \\
    );
    // In any case, indented, with spaces after it; what follows may be lazy, or any other block.
    try blocks.expect("  >  [!Tip]  \nlazy\n\n> [!WARNING]\n>\n> # h\n\n>[!caution]\n> ```\n> c\n", alerts,
        \\alert tip
        \\  para
        \\    |lazy
        \\alert warning
        \\  h1
        \\    |h
        \\alert caution
        \\  code ``
        \\    |c
        \\
    );
    // The paragraph left is read as one is: its definitions are taken.
    try blocks.expect("> [!IMPORTANT]\n> [a]: /u\n> b\n", alerts,
        \\alert important
        \\  para
        \\    |b
        \\
    );
}

test "no alert: the flag off, no kind, more on the line, not the first line, held by another block, holding nothing" {
    const quote =
        \\quote
        \\  para
        \\    |[!NOTE]
        \\
    ;
    try blocks.expect("> [!NOTE]\n", alerts, quote);
    try blocks.expect("> [!NOTE]\n>\n\n", alerts, quote);
    try blocks.expect(">\n> [!NOTE]\n", alerts, quote);
    for ([_][]const u8{ "> [!NOTE] a\n> b\n", "> [!OTHER]\n> b\n", "> a\n> [!NOTE]\n> b\n", ">\n> [!NOTE]\n> b\n", "> [a]: /u\n> [!NOTE]\n> b\n", "- > [!NOTE]\n  > b\n", "> > [!NOTE]\n> > b\n", "> [!NOTE]\n> ===\n", "[!NOTE]\nb\n" }) |text| {
        var document = try Document.parse(testing.allocator, text, alerts);
        defer document.deinit();
        for (document.blocks()) |b| if (b.kind == .alert) {
            std.log.err("{s}: read as an alert", .{text});
            return error.TestUnexpectedResult;
        };
    }
    var document = try Document.parse(testing.allocator, "> [!NOTE]\n> b\n", .{});
    defer document.deinit();
    try testing.expectEqual(.block_quote, document.blocks()[0].kind);
}

test "an alert's events say its kind and where its marker is" {
    const text = "a\n\n>  [!Note]\t\n> b\n";
    var document = try Document.parse(testing.allocator, text, alerts);
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var seen: usize = 0;
    while (try events.next()) |e| switch (e.kind) {
        .enter, .exit => |n| if (n == .alert) {
            seen += 1;
            try testing.expectEqual(.note, n.alert.kind);
            try testing.expectEqualStrings("[!Note]", n.alert.marker.of(text));
            try testing.expectEqualStrings(">  [!Note]\t\n> b", e.span.of(text));
        },
        else => {},
    };
    try testing.expectEqual(2, seen);
}

test "an alert's HTML is GitHub's, but its icon" {
    try expectHtml("> [!WARNING]\n> a\n", .{ .parse = alerts },
        \\<div class="markdown-alert markdown-alert-warning">
        \\<p class="markdown-alert-title">Warning</p>
        \\<p>a</p>
        \\</div>
        \\
    );
}

test "rendering frees everything at every failing allocation" {
    try expectFreed("# a\n\n# a\n\n[x](#a)\n\n> [!NOTE]\n> b\n\n> [!NOTE]\n", .github);
}
