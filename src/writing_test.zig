//! The syntaxes neither CommonMark nor GitHub has: smart punctuation against
//! cmark's own cases, and each other in its events, its HTML, and the shapes
//! that are not it; the caller's resolver; and what the HTML writer can say
//! beside the text.
const std = @import("std");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Extensions = @import("Extensions.zig").Extensions;
const Resolver = @import("Resolver.zig");
const html = @import("html.zig");
const blocks = @import("testing/dump.zig");

const testing = std.testing;

const all: Extensions = .{ .tables = true, .strikethrough = true, .heading_ids = true, .heading_attributes = true, .smart_punctuation = true, .superscript = true, .subscript = true, .highlight = true, .insert = true, .emoji = true, .definition_lists = true, .fenced_divs = true, .footnotes = true };

fn expectHtml(want: []const u8, text: []const u8, options: html.RenderOptions) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try html.render(testing.allocator, &out.writer, text, options);
    try testing.expectEqualStrings(want, out.written());
}

fn expectAll(want: []const u8, text: []const u8) !void {
    try expectHtml(want, text, .{ .parse = .{ .extensions = all }, .html = .{ .id_prefix = "", .class_prefix = "" } });
}

test "cmark's smart punctuation cases give cmark's HTML" {
    const fence = "````````````````````````````````";
    var ran: usize = 0;
    var rest: []const u8 = @embedFile("smart_punct");
    while (std.mem.find(u8, rest, fence ++ " example\n")) |at| {
        const from = rest[at + fence.len + " example\n".len ..];
        const middle = std.mem.find(u8, from, "\n.\n").?;
        const end = std.mem.find(u8, from, fence).?;
        try expectHtml(from[middle + 3 .. end], from[0 .. middle + 1], .{ .parse = .{ .extensions = .{ .smart_punctuation = true } } });
        rest = from[end + fence.len ..];
        ran += 1;
    }
    try testing.expectEqual(16, ran);
}

test "superscript, subscript, highlight and insert, each a run of its own length" {
    try expectAll("<p>2<sup>10</sup> H<sub>2</sub>O <del>gone</del> <mark>a <em>b</em></mark> <ins>new</ins></p>\n", "2^10^ H~2~O ~~gone~~ ==a *b*== ++new++\n");
    try expectAll("<p>^^a^^ =a= +a+ ===a=== ^ a ^ c++ x==1 \\^</p>\n", "^^a^^ =a= +a+ ===a=== ^ a ^ c++ x==1 \\\\\\^\n");
    // One tilde is strikethrough where it is no subscript.
    try expectHtml("<p><del>a</del> ^a^</p>\n", "~a~ ^a^\n", .{});
    try expectHtml("<p><sub>a</sub> ~~a~~</p>\n", "~a~ ~~a~~\n", .{ .parse = .{ .extensions = .{ .subscript = true } } });
}

test "an emoji is a name GitHub knows between colons" {
    try expectAll("<p>\u{1F389} \u{1F44D} :nosuch: 10:30:45 :tada <code>:tada:</code> :\u{1F389}</p>\n", ":tada: :+1: :nosuch: 10:30:45 :tada `:tada:` ::tada:\n");
    try expectHtml("<p>:tada:</p>\n", ":tada:\n", .{});
}

test "a heading's attributes are its id and classes, and no part of its text" {
    try expectAll("<h1 id=\"top\" class=\"a b\">Title</h1>\n<h2 id=\"top-1\">Again</h2>\n<h2 id=\"plain\">Plain</h2>\n", "# Title {#top .a .b} ##\n\nAgain {#top}\n---\n## Plain ##\n");
    try expectAll("<h1 id=\"the-set-x\">the set {x}</h1>\n", "the set {x}\n===\n");
    // A name the text chooses is kept from the page's own, and a pair may run script.
    const text = "# T {#x .y onclick=\"alert(1)\"}\n\n[to](#x)\n";
    const parse: Document.Options = .{ .extensions = .{ .heading_attributes = true } };
    try expectHtml("<h1 id=\"user-content-x\" class=\"user-content-y\">T</h1>\n<p><a href=\"#user-content-x\">to</a></p>\n", text, .{ .parse = parse });
    try expectHtml("<h1 id=\"user-content-x\" class=\"user-content-y\" onclick=\"alert(1)\">T</h1>\n<p><a href=\"#user-content-x\">to</a></p>\n", text, .{ .parse = parse, .html = .{ .unsafe = true } });
}

test "a definition list: terms, their definitions, and the blank lines that make one loose" {
    try expectAll("<dl>\n<dt>Apple</dt>\n<dt>Pomme</dt>\n<dd>A fruit\non two lines</dd>\n<dd>A tree</dd>\n<dt>Pear</dt>\n<dd>\n<p>Loose</p>\n<ul>\n<li>x</li>\n</ul>\n</dd>\n</dl>\n<p>after</p>\n", "Apple\nPomme\n: A fruit\non two lines\n: A tree\n\nPear\n\n:   Loose\n    - x\n\nafter\n");
    try blocks.expect("> T\n> : d\n\n: x\n", .{ .extensions = all },
        \\quote
        \\  definitions
        \\    term
        \\      |T
        \\    definition tight
        \\      para
        \\        |d
        \\para
        \\  |: x
        \\
    );
    // No term before it, or no text after it.
    try expectAll("<p>: a</p>\n<p>b\n:\n:c</p>\n", ": a\n\nb\n:\n:c\n");
    // A paragraph of link definitions alone leaves none.
    try expectAll("<p>: c</p>\n", "[a]: /b\n: c\n");
}

test "a fenced div holds blocks to a fence no shorter than its own" {
    try expectAll("<div class=\"warning\">\n<p>a</p>\n<div class=\"x y\">\n<ul>\n<li>b</li>\n</ul>\n</div>\n<p>c</p>\n</div>\n<p>d\n:::</p>\n", ":::: warning Take care\na\n::: {.x .y}\n- b\n:::\nc\n::::\nd\n:::\n");
    // A shorter fence closes the outer where the inner is longer; code keeps its colons.
    try expectAll("<div class=\"a\">\n<div class=\"b\">\n<pre><code>:::\n</code></pre>\n</div>\n</div>\n<p>c</p>\n", "::: a\n:::: b\n```\n:::\n```\n:::\nc\n");
    try blocks.expect("- ::: a\n  x\n  :::\n  y\n", .{ .extensions = all },
        \\list - tight
        \\  item
        \\    div `a`
        \\      para
        \\        |x
        \\    para
        \\      |y
        \\
    );
    try blocks.expect("::: a\n> ::: b\n> :::\n> x\n:::\ny\n", .{ .extensions = all },
        \\div `a`
        \\  quote
        \\    div `b`
        \\    para
        \\      |x
        \\para
        \\  |y
        \\
    );
    try expectHtml("<div class=\"user-content-a&quot;\">\n</div>\n", "::: a\"\n", .{ .parse = .{ .extensions = .{ .fenced_divs = true } } });
}

const Names = struct {
    asked: usize = 0,

    fn resolve(context: ?*anyopaque, reference: Resolver.Reference) ?Resolver.Target {
        const names: *Names = @ptrCast(@alignCast(context.?));
        names.asked += 1;
        if (std.mem.eql(u8, reference.key, "allocator")) return .{ .destination = "/std/a&b", .title = "The \"type\"" };
        if (std.mem.eql(u8, reference.key, "bad")) return .{ .destination = "javascript:x" };
        return null;
    }
};

test "a reference with no definition is what the caller's resolver says, and text where it says nothing" {
    var names: Names = .{};
    var parse: Document.Options = .{ .extensions = all, .resolver = .{ .context = &names, .resolve = Names.resolve } };
    const link = "<a href=\"/std/a&amp;b\" title=\"The &quot;type&quot;\">";
    try expectHtml("<p>" ++ link ++ "Allocator</a> " ++ link ++ "x</a> <a href=\"/d\">d</a> [other] <a href=\"\">bad</a></p>\n", "[Allocator] [x][allocator] [d] [other] [bad]\n\n[d]: /d\n", .{ .parse = parse });
    try testing.expectEqual(4, names.asked);
    // What it gives counts as what a definition does.
    parse.limits.expansion = .fromRaw(20);
    try testing.expectError(error.ExpansionTooLarge, expectHtml("", "[allocator] [allocator]\n", .{ .parse = parse }));

    var document = try Document.parse(testing.allocator, "[Allocator]\n", .{ .resolver = parse.resolver });
    defer document.deinit();
    var events = try Events.init(testing.allocator, &document);
    defer events.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    while (try events.next()) |e| if (e.kind == .enter and e.kind.enter == .link) {
        try events.writeDestination(&out.writer, e.kind.enter.link);
        try out.writer.writeByte(' ');
        try events.writeTitle(&out.writer, e.kind.enter.link);
    };
    try testing.expectEqualStrings("/std/a&b The \"type\"", out.written());
}

test "the safe page writes raw HTML as text where it is asked to" {
    try expectHtml("<p>a &lt;b&gt;c&lt;/b&gt;</p>\n&lt;div&gt;\nx\n", "a <b>c</b>\n\n<div>\nx\n", .{ .html = .{ .raw_html = .escaped } });
}

test "each block says where it is, as cmark says it" {
    try expectHtml("<h1 data-sourcepos=\"1:1-1:3\">a</h1>\n<ul data-sourcepos=\"2:1-3:4\">\n<li data-sourcepos=\"2:1-3:4\">b\n<em>c</em></li>\n</ul>\n<hr data-sourcepos=\"5:1-5:3\" />\n", "# a\n- b\n *c*\n\n---\n", .{ .html = .{ .source_positions = true } });
}
