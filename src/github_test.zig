//! What GitHub reads past GFM's spec: heading ids, alerts, footnotes and
//! math. The events, the HTML, and what a stranger's text may not do with them:
//! name an element of the page around it, or give two elements one name.
const std = @import("std");
const shakedown = @import("shakedown");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Extensions = @import("Extensions.zig").Extensions;
const Limits = @import("Limits.zig");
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
    // An address may start with a `#`, and is a place in no page.
    try expectHtml("<#a@b.c>\n", .{ .parse = ids }, "<p><a href=\"mailto:#a@b.c\">#a@b.c</a></p>\n");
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

const notes: Document.Options = .{ .extensions = .{ .footnotes = true } };

test "a footnote's definition: what follows it, lazy or four columns in, ended by what is neither" {
    try blocks.expect("[^a]: b\nlazy\n\n    c\n\nd\n", notes,
        \\footnote `a`
        \\  para
        \\    |b
        \\    |lazy
        \\  para
        \\    |c
        \\para
        \\  |d
        \\
    );
    // It ends a paragraph, holds any block and a footnote too, and its first line is never indented code.
    try blocks.expect("a\n[^b]: - c\n\n    [^d]:      e\n[^f]:\n", notes,
        \\para
        \\  |a
        \\footnote `b`
        \\  list - tight
        \\    item
        \\      para
        \\        |c
        \\  footnote `d`
        \\    para
        \\      |e
        \\footnote `f`
        \\
    );
    // One in a quote ends with it.
    try blocks.expect("> [^a]: b\n\nc\n", notes,
        \\quote
        \\  footnote `a`
        \\    para
        \\      |b
        \\para
        \\  |c
        \\
    );
    // No label, and one with a space or a bracket in it, define none: the second is a link's definition.
    try blocks.expect("[^]: a b\n\n[^b c]: /u\n\n[^d[]: e\n\n[^f] : g\n", notes,
        \\para
        \\  |[^]: a b
        \\para
        \\  |[^d[]: e
        \\para
        \\  |[^f] : g
        \\
    );
    // Off, it is a link's definition as any other.
    try blocks.expect("[^a]: /u\n", .{}, "");
}

test "footnotes come after the text, in the order they are named, one named by another after it, one unnamed never" {
    try dump.expect("[^b] [^A]\n\n[^a]: x [^c]\n[^b]: y\n[^c]: z [^a] [^c]\n[^d]: never\n[^a]: again\n\nend\n", notes,
        \\<para
        \\  footnote 1 use 1 "b"
        \\  " "
        \\  footnote 2 use 1 "A"
        \\>para
        \\<para
        \\  "end"
        \\>para
        \\<footnote 1
        \\  <para
        \\    "y"
        \\  >para
        \\>footnote 1
        \\<footnote 2
        \\  <para
        \\    "x "
        \\    footnote 3 use 1 "c"
        \\  >para
        \\>footnote 2
        \\<footnote 3
        \\  <para
        \\    "z "
        \\    footnote 2 use 2 "a"
        \\    " "
        \\    footnote 3 use 2 "c"
        \\  >para
        \\>footnote 3
        \\
    );
}

test "a footnote's reference: a label some footnote has, after links, in no link's text" {
    const definition = "\n\n[^a*b*]: x\n";
    const cases = [_]struct { []const u8, []const u8 }{
        // What the label would read as is its letters; an exclamation mark before it is text.
        .{ "*c* [^a*b*] d*", "<p><em>c</em> 1 d*</p>\n" },
        .{ "wow![^a*b*]", "<p>wow!1</p>\n" },
        .{ "[^a*b*][^a*b*]", "<p>11</p>\n" },
        .{ "[^no] [^] [^ a*b*] \\[^a*b*]", "<p>[^no] [^] [^ a<em>b</em>] [^a<em>b</em>]</p>\n" },
        .{ "`[^a*b*]`", "<p><code>[^a*b*]</code></p>\n" },
        // A link's text first, as cmark-gfm has it; none holds a footnote's reference.
        .{ "[^a*b*](/u)", "<p><a href=\"/u\">^a<em>b</em></a></p>\n" },
        .{ "[c [^a*b*]](/u)", "<p>[c 1](/u)</p>\n" },
        .{ "![c [^a*b*]](/u)", "<p><img src=\"/u\" alt=\"c \" /></p>\n" },
    };
    for (cases) |c| {
        const text = try std.mem.concat(testing.allocator, u8, &.{ c[0], definition });
        defer testing.allocator.free(text);
        var document = try Document.parse(testing.allocator, text, notes);
        defer document.deinit();
        var events = try Events.init(testing.allocator, &document);
        defer events.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var page: html.Page = .init(&out.writer, &events, .{});
        // The text alone, each reference its number.
        while (try events.next()) |e| switch (e.kind) {
            .footnote_reference => |f| {
                try testing.expectEqualStrings("a*b*", f.label.of(text));
                try testing.expectEqual(page.plain != 0, f.use == 0);
                if (page.plain == 0) try out.writer.print("{d}", .{f.number});
            },
            .enter => |n| if (n == .footnote) break else try page.event(e),
            else => try page.event(e),
        };
        try testing.expectEqualStrings(c[1], out.written());
    }
}

test "footnotes in HTML: a section after the text, each linked both ways" {
    try expectHtml("Here[^1] and [^note].\n\n[^note]: *Second*.\n\n    More.\n[^1]: First.\n", .{ .parse = notes },
        \\<p>Here<sup class="footnote-ref"><a href="#user-content-fn:1" id="user-content-fnref:1" data-footnote-ref>1</a></sup> and <sup class="footnote-ref"><a href="#user-content-fn:2" id="user-content-fnref:2" data-footnote-ref>2</a></sup>.</p>
        \\<section class="footnotes" data-footnotes>
        \\<ol>
        \\<li id="user-content-fn:1">
        \\<p>First. <a href="#user-content-fnref:1" class="footnote-backref" data-footnote-backref data-footnote-backref-idx="1" aria-label="Back to reference 1">↩</a></p>
        \\</li>
        \\<li id="user-content-fn:2">
        \\<p><em>Second</em>.</p>
        \\<p>More. <a href="#user-content-fnref:2" class="footnote-backref" data-footnote-backref data-footnote-backref-idx="2" aria-label="Back to reference 2">↩</a></p>
        \\</li>
        \\</ol>
        \\</section>
        \\
    );
    // Named twice, ending in no paragraph; and named only in an image's text, with nothing to lead back to.
    try expectHtml("a[^a][^a] ![b[^b]](/u)\n\n[^a]:\n    # h\n[^b]: c\n", .{ .parse = notes, .html = .{ .id_prefix = "" } },
        \\<p>a<sup class="footnote-ref"><a href="#fn:1" id="fnref:1" data-footnote-ref>1</a></sup><sup class="footnote-ref"><a href="#fn:1" id="fnref:1:2" data-footnote-ref>1</a></sup> <img src="/u" alt="b" /></p>
        \\<section class="footnotes" data-footnotes>
        \\<ol>
        \\<li id="fn:1">
        \\<h1>h</h1>
        \\<a href="#fnref:1" class="footnote-backref" data-footnote-backref data-footnote-backref-idx="1" aria-label="Back to reference 1">↩</a> <a href="#fnref:1:2" class="footnote-backref" data-footnote-backref data-footnote-backref-idx="1-2" aria-label="Back to reference 1-2">↩<sup class="footnote-ref">2</sup></a>
        \\</li>
        \\<li id="fn:2">
        \\<p>c</p>
        \\</li>
        \\</ol>
        \\</section>
        \\
    );
}

test "no heading takes a footnote's id, and no label reaches one" {
    const both: Document.Options = .{ .extensions = .{ .footnotes = true, .heading_ids = true } };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try html.render(testing.allocator, &out.writer, "# fn:1\n\n# fnref:1 [^\"><b>]\n\n[^\"><b>]: a\n", .{ .parse = both, .html = .{ .id_prefix = "" } });
    const page = out.written();
    for ([_][]const u8{ "id=\"fn1\"", "id=\"fnref1-\"", "id=\"fn:1\"", "id=\"fnref:1\"" }) |id| try testing.expectEqual(1, std.mem.count(u8, page, id));
    try testing.expect(std.mem.find(u8, page, "<b>") == null);
}

test "a document's footnotes: each definition with its place, whether it is named or not" {
    const text = "[^a]: b\n\n    c\n\n[^A]: d\n";
    var document = try Document.parse(testing.allocator, text, notes);
    defer document.deinit();
    const all = document.footnotes();
    try testing.expectEqual(2, all.len);
    try testing.expectEqualStrings("a", all[0].label.of(text));
    try testing.expectEqualStrings("A", all[1].label.of(text));
    try testing.expectEqualStrings("[^a]: b\n\n    c", document.blocks()[all[0].block].span.of(text));
    try testing.expectEqual(3, all[0].end);
    try testing.expectEqual(0, document.findFootnote("a").?);
    try testing.expectEqual(null, document.findFootnote("A"));
}

test "a footnote is a container: one nested past the depth limit is refused where it starts" {
    var diagnostics: Limits.Diagnostics = .{};
    try testing.expectError(error.TooDeep, Document.parse(testing.allocator, "[^a]:[^b]: c\n", .{ .extensions = notes.extensions, .limits = .{ .depth = .literal(1) }, .diagnostics = &diagnostics }));
    try testing.expectEqual(Limits.Diagnostics{ .offset = .fromRaw(5), .limit = .depth }, diagnostics);
}

const math: Document.Options = .{ .extensions = .{ .math = true } };

test "math is TeX: no Markdown is read in it, and it is given a line at a time" {
    try dump.expect("$a_1*b*$ and $`c$ d`$ *e*\n", math,
        \\<para
        \\  math "a_1*b*"
        \\  " and "
        \\  math "c$ d"
        \\  " "
        \\  <em
        \\    "e"
        \\  >em
        \\>para
        \\
    );
    // Over lines in a container, without its markers.
    try dump.expect("> $$\n> \\frac{a}{b}\n> [c](d)\n> $$\n", math,
        \\<quote
        \\  <para
        \\    display "\frac{a}{b}"
        \\    display "[c](d)"
        \\  >para
        \\>quote
        \\
    );
    // Whichever starts first, math or a code span, is read; a link's text ends in neither.
    try dump.expect("`$a` b$ [$c](d)$\n", math,
        \\<para
        \\  code "$a"
        \\  " b$ ["
        \\  math "c](d)"
        \\>para
        \\
    );
}

test "no math: money, a shell's variables, an escaped dollar, a dollar in code, one never closed, the flag off" {
    for ([_][]const u8{ "It is $5, not $6.\n", "US$5, CA$6, 7$ and 8$\n", "$HOME/$USER, $PATH:$HOME\n", "\\$a$\n", "$a\\$\n", "from $HOME to `$HOME`\n", "$$a\n\nb$$\n", "$$$a$$$\n" }) |text| {
        var document = try Document.parse(testing.allocator, text, math);
        defer document.deinit();
        var events = try Events.init(testing.allocator, &document);
        defer events.deinit();
        while (try events.next()) |e| if (e.kind == .math) {
            std.log.err("{s}: read as math", .{text});
            return error.TestUnexpectedResult;
        };
    }
    try expectHtml("$a$\n", .{}, "<p>$a$</p>\n");
}

test "math in HTML is escaped, whatever is in it" {
    try expectHtml("$a<b$ $$\n</span><script>\n\"&amp;\"\n$$\n", .{ .parse = math, .html = .{ .unsafe = true } }, "<p><span class=\"math math-inline\">a&lt;b</span> <span class=\"math math-display\">&lt;/span&gt;&lt;script&gt;\n&quot;&amp;amp;&quot;</span></p>\n");
    // In an image's text it is its letters; in a table's cell a pipe is written `\|`.
    try expectHtml("![$a$](/u)\n", .{ .parse = math }, "<p><img src=\"/u\" alt=\"a\" /></p>\n");
    try expectHtml("| $a\\|b$ |\n|---|\n", .{ .parse = .{ .extensions = .{ .math = true, .tables = true } } },
        \\<table>
        \\<thead>
        \\<tr>
        \\<th><span class="math math-inline">a|b</span></th>
        \\</tr>
        \\</thead>
        \\</table>
        \\
    );
    // A heading's id has it, as it has a code span's.
    try expectHtml("# The $x$ axis\n", .{ .parse = .{ .extensions = .{ .math = true, .heading_ids = true } }, .html = .{ .id_prefix = "" } }, "<h1 id=\"the-x-axis\">The <span class=\"math math-inline\">x</span> axis</h1>\n");
}

test "rendering frees everything at every failing allocation" {
    try expectFreed("# a\n\n# a\n\n[x](#a)[^1]\n\n> [!NOTE]\n> b\n\n> [!NOTE]\n\n[^1]: c [^2] $d$\n[^2]: d\n", .github);
}
