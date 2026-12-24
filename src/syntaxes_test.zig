//! The two syntaxes past GFM datapad reads, each off unless asked
//! for: wikilinks (`[[target]]`, `[[target|label]]`) and front matter (a
//! leading `---` YAML or `+++` TOML block). Their events, their spans, what
//! the HTML writer makes of them, and the shapes that are neither.
const std = @import("std");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const html = @import("html.zig");
const dump = @import("testing/events.zig");
const blocks = @import("testing/dump.zig");

const testing = std.testing;
const wiki: Document.Options = .{ .extensions = .{ .wikilinks = true } };
const matter: Document.Options = .{ .extensions = .{ .front_matter = true } };

fn expectHtml(markdown: []const u8, options: Document.Options, want: []const u8) !void {
    const gpa = testing.allocator;
    var document = try Document.parse(gpa, markdown, options);
    defer document.deinit();
    var events = try Events.init(gpa, &document);
    defer events.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try html.write(&out.writer, &events, .{});
    try testing.expectEqualStrings(want, out.written());
}

test "a wikilink's target is its destination and, with no label, its text as written" {
    try dump.expect("See [[Home Page]] and ![[diagram.png]].", wiki,
        \\<para
        \\  "See "
        \\  <link wiki "Home Page"
        \\    "Home Page"
        \\  >link wiki "Home Page"
        \\  " and "
        \\  <image wiki "diagram.png"
        \\    "diagram.png"
        \\  >image wiki "diagram.png"
        \\  "."
        \\>para
        \\
    );
    // The target is not Markdown: no emphasis, no escapes, no references.
    try dump.expect("[[a *b* \\c &amp;]]", wiki,
        \\<para
        \\  <link wiki "a *b* \c &amp;"
        \\    "a *b* \c &amp;"
        \\  >link wiki "a *b* \c &amp;"
        \\>para
        \\
    );
}

test "an autolink's references are read, in its URL and in its text, and its backslashes are its own" {
    try expectHtml("<https://example.com/?a=1&amp;b=2>\n", .{}, "<p><a href=\"https://example.com/?a=1&amp;b=2\">https://example.com/?a=1&amp;b=2</a></p>\n");
    try expectHtml("<http://a/&eacute;&nope;\\&#42;*>\n", .{}, "<p><a href=\"http://a/%C3%A9&amp;nope;%5C**\">http://a/\u{e9}&amp;nope;\\**</a></p>\n");
    try expectHtml("| <http://a/\\|&lt;> |\n|---|\n", .{ .extensions = .{ .tables = true } }, "<table>\n<thead>\n<tr>\n<th><a href=\"http://a/%7C%3C\">http://a/|&lt;</a></th>\n</tr>\n</thead>\n</table>\n");
    // A bare URL is as written, as cmark-gfm has it.
    try expectHtml("http://a.b/?a=1&amp;b=2\n", .{ .extensions = .{ .autolinks = true } }, "<p><a href=\"http://a.b/?a=1&amp;amp;b=2\">http://a.b/?a=1&amp;amp;b=2</a></p>\n");
    try dump.expect("<ab:&amp;>", .{},
        \\<para
        \\  <link autolink "ab:&amp;"
        \\    "ab:"
        \\    &U+0026
        \\  >link autolink "ab:&amp;"
        \\>para
        \\
    );
}

test "a label is read as a link's text, and may run over lines" {
    try dump.expect("[[packages|the *packages* road\nplan]]", wiki,
        \\<para
        \\  <link wiki "packages"
        \\    "the "
        \\    <em
        \\      "packages"
        \\    >em
        \\    " road"
        \\    soft_break
        \\    "plan"
        \\  >link wiki "packages"
        \\>para
        \\
    );
    // The first bar ends the target; later ones are the label's.
    try dump.expect("[[a|b|c]]", wiki,
        \\<para
        \\  <link wiki "a"
        \\    "b|c"
        \\  >link wiki "a"
        \\>para
        \\
    );
}

test "a wikilink's spans: the link from `[[` to `]]`, its target inside" {
    const text = "x [[t|l]] ![[i]]";
    var document = try Document.parse(testing.allocator, text, wiki);
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var links: usize = 0;
    while (try events.next()) |e| switch (e.kind) {
        .enter => |n| switch (n) {
            .link => |l| {
                try testing.expectEqualStrings("[[t|l]]", e.span.of(text));
                try testing.expectEqualStrings("t", l.destination.of(text));
                try testing.expect(events.title(l) == null and events.label(l) == null);
                links += 1;
            },
            .image => |l| {
                try testing.expectEqualStrings("![[i]]", e.span.of(text));
                try testing.expectEqualStrings("i", l.destination.of(text));
                links += 1;
            },
            else => {},
        },
        else => {},
    };
    try testing.expectEqual(2, links);
}

test "not a wikilink: the extension off, an empty or blank target, a target over lines, another bracket, no `]]`" {
    // Off, `[[x]]` is brackets around a shortcut reference that resolves to nothing.
    try dump.expect("[[x]]", .{},
        \\<para
        \\  "[[x]]"
        \\>para
        \\
    );
    for ([_][]const u8{ "[[]]", "[[ ]]", "[[a\nb]]", "[[a|]]", "[[a[b]]", "[[a]b]]", "[[a", "[[a] ]" }) |text| {
        var document = try Document.parse(testing.allocator, text, wiki);
        defer document.deinit();
        var events = try Events.init(testing.allocator, &document);
        defer events.deinit();
        while (try events.next()) |e| switch (e.kind) {
            .enter => |n| if (n == .link or n == .image) {
                std.log.err("{s}: read as a link", .{text});
                return error.TestUnexpectedResult;
            },
            else => {},
        };
    }
}

test "precedence: a code span or raw HTML in a label that runs past its `]]` leaves it text; no link holds a wikilink" {
    try dump.expect("[[a|`b]]`", wiki,
        \\<para
        \\  "[[a|"
        \\  code "b]]"
        \\>para
        \\
    );
    try dump.expect("[x [[y]] z](/u)", wiki,
        \\<para
        \\  "[x "
        \\  <link wiki "y"
        \\    "y"
        \\  >link wiki "y"
        \\  " z](/u)"
        \\>para
        \\
    );
    // A wikilink wins over a reference definition of the same label.
    try dump.expect("[[x]]\n\n[x]: /defined\n", wiki,
        \\<para
        \\  <link wiki "x"
        \\    "x"
        \\  >link wiki "x"
        \\>para
        \\
    );
}

test "the HTML writer: a wikilink is a link to its target, percent-encoded, a script target emptied" {
    try expectHtml("[[Home Page]] [[p|*the* page]] ![[a b.png|A]]", wiki,
        \\<p><a href="Home%20Page">Home Page</a> <a href="p"><em>the</em> page</a> <img src="a%20b.png" alt="A" /></p>
        \\
    );
    try expectHtml("[[javascript:alert(1)|x]]", wiki, "<p><a href=\"\">x</a></p>\n");
    // A URL in a label is the label's text.
    try expectHtml("[[t|see www.a.b]]", .{ .extensions = .{ .wikilinks = true, .autolinks = true } }, "<p><a href=\"t\">see www.a.b</a></p>\n");
}

test "in a table's cell the bar is written `\\|`, and its backslash is not the target's" {
    const both: Document.Options = .{ .extensions = .{ .tables = true, .wikilinks = true } };
    try expectHtml("| a |\n|---|\n| [[ideas\\|see]] ![[i.png\\|b\\|c]] [[t]] |\n", both,
        \\<table>
        \\<thead>
        \\<tr>
        \\<th>a</th>
        \\</tr>
        \\</thead>
        \\<tbody>
        \\<tr>
        \\<td><a href="ideas">see</a> <img src="i.png" alt="b|c" /> <a href="t">t</a></td>
        \\</tr>
        \\</tbody>
        \\</table>
        \\
    );
    // An empty target is none, and outside a table the backslash is the target's.
    try expectHtml("| [[\\|x]] |\n|---|\n", both, "<table>\n<thead>\n<tr>\n<th>[[|x]]</th>\n</tr>\n</thead>\n</table>\n");
    try expectHtml("[[a\\|b]]\n", both, "<p><a href=\"a%5C\">b</a></p>\n");
}

test "front matter: one block, its body's lines its content, the rest Markdown" {
    try blocks.expect("---\ntitle: x\ntags: [a]\n---\n# Page\n", matter,
        \\front matter yaml
        \\  |title: x
        \\  |tags: [a]
        \\h1
        \\  |Page
        \\
    );
    try dump.expect("+++\na = 1\n+++\ntext\n", matter,
        \\<front_matter
        \\  "a = 1"
        \\>front_matter
        \\<para
        \\  "text"
        \\>para
        \\
    );
}

test "front matter's spans, its body and its language through Document.frontMatter" {
    const text = "---\r\nat: 2026-11-16\r\nabout: [x]\r\n...\r\nBody\r\n";
    var document = try Document.parse(testing.allocator, text, matter);
    defer document.deinit();
    const f = document.frontMatter().?;
    try testing.expectEqual(.yaml, f.format);
    try testing.expectEqualStrings("---\r\nat: 2026-11-16\r\nabout: [x]\r\n...", f.span.of(text));
    try testing.expectEqualStrings("at: 2026-11-16\r\nabout: [x]", f.body.of(text));
    // Lines are counted through it: the paragraph is on line 5.
    try testing.expectEqual(Document.Position{ .line = 5, .column = 1 }, document.lineOf(document.blocks()[1].span.start));

    var empty = try Document.parse(testing.allocator, "---\n---\nx\n", matter);
    defer empty.deinit();
    const e = empty.frontMatter().?;
    try testing.expectEqual(@as(u32, 4), e.body.start.raw());
    try testing.expectEqual(@as(u32, 4), e.body.end.raw());
}

test "no front matter: the extension off, unclosed, or not at the start" {
    // Off, the fences are a thematic break and a setext heading's underline.
    try blocks.expect("---\ntitle: x\n---\n", .{},
        \\rule
        \\h2 setext
        \\  |title: x
        \\
    );
    try blocks.expect("---\ntitle: x\n", matter,
        \\rule
        \\para
        \\  |title: x
        \\
    );
    try blocks.expect("\n---\na\n---\n", matter,
        \\rule
        \\h2 setext
        \\  |a
        \\
    );
    var document = try Document.parse(testing.allocator, "# x\n", matter);
    defer document.deinit();
    try testing.expect(document.frontMatter() == null);
}

test "the HTML writer leaves front matter out" {
    try expectHtml("---\ntitle: <b>x</b>\n---\n*Page*\n", matter, "<p><em>Page</em></p>\n");
}

test "a title is written as it is read: its lines without their containers' markers, escapes and references resolved" {
    const text = "> [a](/u \"x &amp;\n> \\*y\") [b] [c](/w)\n\n[b]: /v (z)\n";
    var document = try Document.parse(testing.allocator, text, .{});
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var titles: std.Io.Writer.Allocating = .init(testing.allocator);
    defer titles.deinit();
    while (try events.next()) |event| switch (event.kind) {
        .enter => |node| if (node == .link) {
            try events.writeTitle(&titles.writer, node.link);
            try titles.writer.writeByte('|');
        },
        else => {},
    };
    try testing.expectEqualStrings("x &\n*y|z||", titles.written());
}

test "a destination and a title are written with U+0000 and ill-formed UTF-8 as U+FFFD" {
    var document = try Document.parse(testing.allocator, "[a](/u\x00x\xff 't\x00')\n", .{});
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    while (try events.next()) |event| switch (event.kind) {
        .enter => |node| if (node == .link) {
            try events.writeDestination(&out.writer, node.link);
            try out.writer.writeByte(' ');
            try events.writeTitle(&out.writer, node.link);
        },
        else => {},
    };
    try testing.expectEqualStrings("/u\u{FFFD}x\u{FFFD} t\u{FFFD}", out.written());
}

test "a destination is written as the URL it means: escapes and references resolved, nothing escaped for HTML" {
    const text = "[a](/q?x=1&amp;y=\\*2) <me@example.com> www.example.com/p <http://e.com/\"&> [[a\"<b>]]\n";
    var document = try Document.parse(testing.allocator, text, .{ .extensions = .{ .autolinks = true, .wikilinks = true } });
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var plain: std.Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var page: std.Io.Writer.Allocating = .init(testing.allocator);
    defer page.deinit();
    while (try events.next()) |event| switch (event.kind) {
        .enter => |node| if (node == .link) {
            try events.writeDestination(&plain.writer, node.link);
            try plain.writer.writeByte(' ');
            try html.writeDestination(&page.writer, &document, node.link);
            try page.writer.writeByte(' ');
        },
        else => {},
    };
    try testing.expectEqualStrings("/q?x=1&y=*2 mailto:me@example.com http://www.example.com/p http://e.com/\"& a\"<b> ", plain.written());
    try testing.expectEqualStrings("/q?x=1&amp;y=*2 mailto:me@example.com http://www.example.com/p http://e.com/&quot;&amp; a&quot;&lt;b&gt; ", page.written());
}
