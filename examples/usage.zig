const std = @import("std");
const datapad = @import("datapad");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // --- README:usage ---
    // A page with front matter, a wikilink and a link.
    const page = "---\ntitle: Notes\n---\n# Notes\n\nSee [[ideas]] and [the spec](https://spec.commonmark.org/).\n";
    var document = try datapad.Document.parse(gpa, page, .{ .extensions = .{ .wikilinks = true, .front_matter = true } });
    defer document.deinit();
    const front = document.frontMatter().?;
    std.debug.assert(front.format == .yaml);
    std.debug.assert(std.mem.eql(u8, front.body.of(page), "title: Notes"));
    var events = try datapad.Events.init(gpa, &document);
    defer events.deinit();
    var targets: [2][]const u8 = undefined;
    var found: usize = 0;
    while (try events.next()) |event| switch (event.kind) {
        .enter => |node| if (node == .link) {
            // Every event carries its span: here the line a link is on.
            std.debug.assert(document.lineOf(event.span.start).line == 6);
            targets[found] = node.link.destination.of(page);
            found += 1;
        },
        else => {},
    };
    std.debug.assert(found == 2);
    std.debug.assert(std.mem.eql(u8, targets[0], "ideas"));
    std.debug.assert(std.mem.eql(u8, targets[1], "https://spec.commonmark.org/"));
    // --- README:usage ---
    try writing(gpa);
}

fn writing(gpa: std.mem.Allocator) !void {
    // --- README:html ---
    const text = "*Hello* <b>world</b>, [click](javascript:alert(1))\n";
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    // Safe by default: raw HTML left out, a destination that runs script emptied.
    try datapad.html.render(gpa, &out.writer, text, .{});
    std.debug.assert(std.mem.eql(u8, out.written(), "<p><em>Hello</em> <!-- raw HTML omitted -->world<!-- raw HTML omitted -->, <a href=\"\">click</a></p>\n"));

    // An event at a time, to change what is written: here each link is marked, a script's still emptied.
    out.clearRetainingCapacity();
    var document = try datapad.Document.parse(gpa, text, .{});
    defer document.deinit();
    var events = try datapad.Events.init(gpa, &document);
    defer events.deinit();
    var page: datapad.html.Page = .init(&out.writer, &events, .{});
    while (try events.next()) |event| {
        if (event.kind == .enter and event.kind.enter == .link) {
            try page.enter(event, .{ .attributes = &.{.{ .name = "rel", .value = "nofollow" }} });
        } else if (event.kind != .html) try page.event(event);
    }
    try page.finish();
    std.debug.assert(std.mem.eql(u8, out.written(), "<p><em>Hello</em> world, <a href=\"\" rel=\"nofollow\">click</a></p>\n"));
    // --- README:html ---
    try writingMarkdown(gpa);
}

fn writingMarkdown(gpa: std.mem.Allocator) !void {
    // --- README:markdown ---
    const text = "Notes\n=====\n* one\n* *two* <!-- draft -->, [three][x]\n\n[x]: /three\nThe end\n";
    var document = try datapad.Document.parse(gpa, text, .{});
    defer document.deinit();
    var events = try datapad.Events.init(gpa, &document);
    defer events.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    // An event at a time, to change what is written: here the comment is left out.
    var page: datapad.markdown.Page = .init(&out.writer, &events);
    while (try events.next()) |event| if (event.kind != .html) try page.event(event);
    try page.finish();
    std.debug.assert(std.mem.eql(u8, out.written(), "Notes\n===\n\n* one\n* *two* , [three][x]\n\nThe end\n\n[x]: /three\n"));
    // --- README:markdown ---
}
