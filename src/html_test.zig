//! Rendering to HTML under an allocator that fails, and pages whose events
//! the caller changes on the way.
const std = @import("std");
const shakedown = @import("shakedown");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const html = @import("html.zig");

const testing = std.testing;

fn renderInto(gpa: std.mem.Allocator, buffer: []u8, text: []const u8) !void {
    var w: std.Io.Writer = .fixed(buffer);
    try html.render(gpa, &w, text, .{});
}

test "render frees everything at every failing allocation" {
    var buffer: [512]u8 = undefined;
    const text = "[a]: /a 't'\n[b]: /b\n\n# h\n\n> - [a] *x*\n>\n>   [b]\n\n| c |\n|---|\n| d |\n\n```zig\ncode\n```\n";
    var backing: shakedown.alloc.NoResize = .init(testing.allocator); // a growth in place would move the count
    try testing.checkAllAllocationFailures(backing.allocator(), renderInto, .{ &buffer, text });
}

/// `text`'s page, each event given to it by `change`.
fn expectChanged(want: []const u8, text: []const u8, options: html.RenderOptions, change: *const fn (*html.Page, Events.Event) anyerror!void) !void {
    var document = try Document.parse(testing.allocator, text, options.parse);
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var page: html.Page = .init(&out.writer, &events, options.html);
    while (try events.next()) |e| try change(&page, e);
    try page.finish();
    try testing.expectEqualStrings(want, out.written());
}

test "a page's events: one changed, one left out, one replaced" {
    // Each heading a level down, its enter and its exit.
    try expectChanged("<h2>a</h2>\n<h3>b</h3>\n", "# a\n\n## b\n", .{}, struct {
        fn change(page: *html.Page, e: Events.Event) anyerror!void {
            var changed = e;
            switch (changed.kind) {
                .enter, .exit => |*n| if (n.* == .heading) {
                    n.heading.level = try .init(n.heading.level.widen(u8) + 1);
                },
                else => {},
            }
            try page.event(changed);
        }
    }.change);
    // Links left out, what they hold kept.
    try expectChanged("<p>a <em>b</em> c</p>\n", "[a *b*](/u) c\n", .{}, struct {
        fn change(page: *html.Page, e: Events.Event) anyerror!void {
            switch (e.kind) {
                .enter, .exit => |n| if (n == .link) return,
                else => {},
            }
            try page.event(e);
        }
    }.change);
    // A code block's lines highlighted: the caller's HTML in place of each, and text of its own.
    try expectChanged("<pre><code class=\"language-zig\"><b>a</b>&lt;\n<b>b</b>&lt;\n</code></pre>\n", "```zig\na\nb\n```\n", .{}, struct {
        fn change(page: *html.Page, e: Events.Event) anyerror!void {
            if (e.kind != .text) return page.event(e);
            try page.html("<b>");
            try page.text(e.span.of(page.events.document.text()));
            try page.html("</b>");
            try page.text("<\n");
        }
    }.change);
}

test "a page's tags: a destination, a title, an id and attributes of the caller's" {
    const link = struct {
        fn change(page: *html.Page, e: Events.Event) anyerror!void {
            switch (e.kind) {
                .enter => |n| switch (n) {
                    .link => return page.enter(e, .{ .destination = "/go?to=\"x\"&y", .title = "", .attributes = &.{ .{ .name = "rel", .value = "nofollow" }, .{ .name = "data-x", .value = "\"><script>" } } }),
                    .image => return page.enter(e, .{ .title = "\"T\"", .id = "i", .attributes = &.{.{ .name = "loading", .value = "lazy" }} }),
                    .paragraph => return page.enter(e, .{ .id = "p" }),
                    else => {},
                },
                else => {},
            }
            try page.event(e);
        }
    }.change;
    try expectChanged(
        "<p id=\"p\"><a href=\"/go?to=%22x%22&amp;y\" rel=\"nofollow\" data-x=\"&quot;&gt;&lt;script&gt;\">a</a></p>\n",
        "[a](/u 't')\n",
        .{},
        link,
    );
    // An image's tag ends after its alternative text; a paragraph with no tag takes nothing.
    try expectChanged(
        "<ul>\n<li><img src=\"/i\" alt=\"a b\" title=\"&quot;T&quot;\" id=\"i\" loading=\"lazy\" /></li>\n</ul>\n",
        "- ![a ![b](/j)](/i 't')\n",
        .{},
        link,
    );
}

test "a caller's destination that runs script is left out as the text's is, but where the page is unsafe" {
    const change = struct {
        fn change(page: *html.Page, e: Events.Event) anyerror!void {
            if (e.kind == .enter and e.kind.enter == .link) return page.enter(e, .{ .destination = "JavaScript:x" });
            try page.event(e);
        }
    }.change;
    try expectChanged("<p><a href=\"\">a</a></p>\n", "[a](/u)\n", .{}, change);
    try expectChanged("<p><a href=\"JavaScript:x\">a</a></p>\n", "[a](/u)\n", .{ .html = .{ .unsafe = true } }, change);
}

test "a caller's HTML ends the code span before it, and in an alternative text is text" {
    const change = struct {
        fn change(page: *html.Page, e: Events.Event) anyerror!void {
            try page.event(e);
            if (e.kind == .code) try page.html("<br>");
        }
    }.change;
    try expectChanged("<p><code>a</code><br>b</p>\n", "`a`b\n", .{}, change);
    try expectChanged("<p><img src=\"/u\" alt=\"a&lt;br&gt;b\" /></p>\n", "![`a`b](/u)\n", .{}, change);
}

test "a footnote whose node is left out is written where it comes, and what follows its last paragraph parts it from its links" {
    const text = "a[^a]\n\n[^a]: b\n";
    const notes: html.RenderOptions = .{ .parse = .{ .extensions = .{ .footnotes = true } }, .html = .{ .id_prefix = "" } };
    const reference = "<p>a<sup class=\"footnote-ref\"><a href=\"#fn:1\" id=\"fnref:1\" data-footnote-ref>1</a></sup></p>\n";
    try expectChanged(reference ++ "<p>b</p>\n", text, notes, struct {
        fn change(page: *html.Page, e: Events.Event) anyerror!void {
            switch (e.kind) {
                .enter, .exit => |n| if (n == .footnote) return,
                else => {},
            }
            try page.event(e);
        }
    }.change);
    try expectChanged(
        reference ++ "<hr>\n<section class=\"footnotes\" data-footnotes>\n<ol>\n<li id=\"fn:1\">\n<p>b</p>\n<hr>\n" ++
            "<a href=\"#fnref:1\" class=\"footnote-backref\" data-footnote-backref data-footnote-backref-idx=\"1\" aria-label=\"Back to reference 1\">\u{21A9}</a>\n</li>\n</ol>\n</section>\n",
        text,
        notes,
        struct {
            fn change(page: *html.Page, e: Events.Event) anyerror!void {
                try page.event(e);
                if (e.kind == .exit and e.kind.exit == .paragraph) try page.html("<hr>\n");
            }
        }.change,
    );
}

fn failing(page: *html.Page, events: *Events) !void {
    while (try events.next()) |e| try page.event(e);
    try page.finish();
}

test "a page given every event is what write writes, and stops where its writer does" {
    const text = "# a\n\n> - b `c\n>   d` ![e](/f \"g\")\n\n| h |\n|:-:|\n| <i> |\n\n```j\nk\n```\n";
    var document = try Document.parse(testing.allocator, text, .{});
    defer document.deinit();
    var whole: std.Io.Writer.Allocating = .init(testing.allocator);
    defer whole.deinit();
    try html.render(testing.allocator, &whole.writer, text, .{});
    var buffer: [512]u8 = undefined;
    for (0..whole.written().len + 1) |room| {
        var events = try Events.init(testing.allocator, &document);
        defer events.deinit();
        var w: std.Io.Writer = .fixed(buffer[0..room]);
        var page: html.Page = .init(&w, &events, .{});
        if (room == whole.written().len) try failing(&page, &events) else try testing.expectError(error.WriteFailed, failing(&page, &events));
        try testing.expect(std.mem.startsWith(u8, whole.written(), w.buffered()));
    }
}
