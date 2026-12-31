//! The events against CommonMark 0.31.2's inlines (§6): every construct,
//! its precedence, the spans the events carry, and the tables a leaf's
//! links read.
const dump = @import("../testing/events.zig");
const html = @import("../html.zig");
const Extensions = @import("../Extensions.zig").Extensions;

const expect = dump.expect;

test "blocks enter and exit around what they hold" {
    try expect("> a\n> b\n\n- c\n- d\n\n---\n", .{},
        \\<quote
        \\  <para
        \\    "a"
        \\    soft_break
        \\    "b"
        \\  >para
        \\>quote
        \\<list -
        \\  <item
        \\    <para
        \\      "c"
        \\    >para
        \\  >item
        \\  <item
        \\    <para
        \\      "d"
        \\    >para
        \\  >item
        \\>list -
        \\rule
        \\
    );
    try expect("# A *b*\n\n```zig\nx\n\n  y\n```\n", .{},
        \\<h1
        \\  "A "
        \\  <em
        \\    "b"
        \\  >em
        \\>h1
        \\<code `zig`
        \\  "x"
        \\  ""
        \\  "  y"
        \\>code `zig`
        \\
    );
}

test "emphasis as §6.2 matches it" {
    try expect("*foo bar*", .{},
        \\<para
        \\  <em
        \\    "foo bar"
        \\  >em
        \\>para
        \\
    );
    try expect("a * foo bar*", .{},
        \\<para
        \\  "a * foo bar*"
        \\>para
        \\
    );
    try expect("foo*bar*", .{},
        \\<para
        \\  "foo"
        \\  <em
        \\    "bar"
        \\  >em
        \\>para
        \\
    );
    try expect("foo_bar_", .{},
        \\<para
        \\  "foo_bar_"
        \\>para
        \\
    );
    try expect("***strong emph***", .{},
        \\<para
        \\  <em
        \\    <strong
        \\      "strong emph"
        \\    >strong
        \\  >em
        \\>para
        \\
    );
    // The rule of 3.
    try expect("*foo**bar**baz*", .{},
        \\<para
        \\  <em
        \\    "foo"
        \\    <strong
        \\      "bar"
        \\    >strong
        \\    "baz"
        \\  >em
        \\>para
        \\
    );
    try expect("*foo**bar*", .{},
        \\<para
        \\  <em
        \\    "foo**bar"
        \\  >em
        \\>para
        \\
    );
    try expect("**foo*", .{},
        \\<para
        \\  "*"
        \\  <em
        \\    "foo"
        \\  >em
        \\>para
        \\
    );
}

test "code spans, escapes, references, breaks" {
    try expect("`` foo ` bar ``", .{},
        \\<para
        \\  code "foo ` bar"
        \\>para
        \\
    );
    try expect("`foo\nbar  \nbaz`", .{},
        \\<para
        \\  code "foo"
        \\  code "bar  "
        \\  code "baz"
        \\>para
        \\
    );
    try expect("```foo``", .{},
        \\<para
        \\  "```foo``"
        \\>para
        \\
    );
    try expect("\\*not emphasized* &amp; &#35; \\a", .{},
        \\<para
        \\  \*
        \\  "not emphasized* "
        \\  &U+0026
        \\  " "
        \\  &U+0023
        \\  " \a"
        \\>para
        \\
    );
    try expect("foo  \n   bar\\\nbaz \nqux", .{},
        \\<para
        \\  "foo"
        \\  hard_break
        \\  "bar"
        \\  hard_break
        \\  "baz"
        \\  soft_break
        \\  "qux"
        \\>para
        \\
    );
}

test "links and images in all four forms" {
    try expect("[link](/uri \"title\")", .{},
        \\<para
        \\  <link inline_ "/uri" title "title"
        \\    "link"
        \\  >link inline_ "/uri" title "title"
        \\>para
        \\
    );
    try expect("[foo][bar] [bar][] [bar] ![bar]\n\n[bar]: /url 't'\n", .{},
        \\<para
        \\  <link reference "/url" title "t" label "bar"
        \\    "foo"
        \\  >link reference "/url" title "t" label "bar"
        \\  " "
        \\  <link collapsed "/url" title "t" label "bar"
        \\    "bar"
        \\  >link collapsed "/url" title "t" label "bar"
        \\  " "
        \\  <link shortcut "/url" title "t" label "bar"
        \\    "bar"
        \\  >link shortcut "/url" title "t" label "bar"
        \\  " "
        \\  <image shortcut "/url" title "t" label "bar"
        \\    "bar"
        \\  >image shortcut "/url" title "t" label "bar"
        \\>para
        \\
    );
    // No link holds another.
    try expect("[foo [bar](/uri)](/uri)", .{},
        \\<para
        \\  "[foo "
        \\  <link inline_ "/uri"
        \\    "bar"
        \\  >link inline_ "/uri"
        \\  "](/uri)"
        \\>para
        \\
    );
    try expect("*[foo*](/uri)", .{},
        \\<para
        \\  "*"
        \\  <link inline_ "/uri"
        \\    "foo*"
        \\  >link inline_ "/uri"
        \\>para
        \\
    );
}

test "autolinks and raw HTML" {
    try expect("<http://a.b/c> <a@b.c> <span a=\"x\">x</span>", .{},
        \\<para
        \\  <link autolink "http://a.b/c"
        \\    "http://a.b/c"
        \\  >link autolink "http://a.b/c"
        \\  " "
        \\  <link email "a@b.c"
        \\    "a@b.c"
        \\  >link email "a@b.c"
        \\  " "
        \\  raw "<span a=\"x\">"
        \\  "x"
        \\  raw "</span>"
        \\>para
        \\
    );
    try expect("<a\nb=\"c\">", .{},
        \\<para
        \\  raw "<a"
        \\  raw "b=\"c\">"
        \\>para
        \\
    );
}

test "a bare URL is a link only where no open bracket can make one of the text it is in" {
    try expect("[see http://a.b](x) http://c.d", .{},
        \\<para
        \\  <link inline_ "x"
        \\    "see http://a.b"
        \\  >link inline_ "x"
        \\  " "
        \\  <link extended "http://c.d"
        \\    "http://c.d"
        \\  >link extended "http://c.d"
        \\>para
        \\
    );
    try expect("![shot of https://a.b](i.png)", .{},
        \\<para
        \\  <image inline_ "i.png"
        \\    "shot of https://a.b"
        \\  >image inline_ "i.png"
        \\>para
        \\
    );
    // A bracket never closed may make a link to the leaf's end; one that closed, or that holds a link, makes none.
    try expect("[x www.a.b", .{},
        \\<para
        \\  "[x www.a.b"
        \\>para
        \\
    );
    try expect("[x] www.a.b", .{},
        \\<para
        \\  "[x] "
        \\  <link extended "www.a.b"
        \\    "www.a.b"
        \\  >link extended "www.a.b"
        \\>para
        \\
    );
    try expect("[a [b](u) www.a.b", .{},
        \\<para
        \\  "[a "
        \\  <link inline_ "u"
        \\    "b"
        \\  >link inline_ "u"
        \\  " "
        \\  <link extended "www.a.b"
        \\    "www.a.b"
        \\  >link extended "www.a.b"
        \\>para
        \\
    );
}

const std = @import("std");
const Document = @import("../Document.zig");
const Events = @import("../Events.zig");
const Limits = @import("../Limits.zig");

test "a definition reproduced past the expansion limit stops the events, there and after" {
    const text = "[a] [a] [a]\n\n[a]: /0123456789 't'\n";
    var document = try Document.parse(std.testing.allocator, text, .{ .limits = .{ .expansion = .fromRaw(25) } });
    defer document.deinit();
    var events = try Events.init(std.testing.allocator, &document);
    defer events.deinit();
    var links: usize = 0;
    while (events.next()) |maybe| {
        const e = maybe orelse return error.TestExpectedRefusal;
        if (e.kind == .enter and e.kind.enter == .link) links += 1;
    } else |err| try std.testing.expectEqual(error.ExpansionTooLarge, err);
    // Each use reproduces 12 bytes: the third passes 25.
    try std.testing.expectEqual(2, links);
    try std.testing.expectError(error.ExpansionTooLarge, events.next());
}

/// Two uses of a definition of 12 bytes, the second past `one_use`: at byte 4.
const two_uses = "[a] [a]\n\n[a]: /0123456789 't'\n";
const one_use: Limits = .{ .expansion = .fromRaw(12) };
const second_use: Limits.Diagnostics = .{ .offset = .fromRaw(4), .limit = .expansion };

/// Reads `events` to the refusal it must meet, `refusal` null until then.
fn readToRefusal(events: *Events) !void {
    while (events.next()) |maybe| {
        if (maybe == null) return error.TestExpectedRefusal;
        try std.testing.expectEqual(null, events.refusal());
    } else |err| try std.testing.expectEqual(error.ExpansionTooLarge, err);
}

test "refusal is null until next refuses, and stays" {
    var document = try Document.parse(std.testing.allocator, two_uses, .{ .limits = one_use });
    defer document.deinit();
    var events = try Events.init(std.testing.allocator, &document);
    defer events.deinit();
    try std.testing.expectEqual(null, events.refusal());
    try readToRefusal(&events);
    try std.testing.expectEqual(second_use, events.refusal());
    try std.testing.expectError(error.ExpansionTooLarge, events.next());
    try std.testing.expectEqual(second_use, events.refusal());
}

test "two streams over one document each keep their own refusal" {
    var document = try Document.parse(std.testing.allocator, two_uses, .{ .limits = one_use });
    defer document.deinit();
    var first = try Events.init(std.testing.allocator, &document);
    defer first.deinit();
    var second = try Events.init(std.testing.allocator, &document);
    defer second.deinit();
    try readToRefusal(&first);
    try std.testing.expectEqual(second_use, first.refusal());
    try std.testing.expectEqual(null, second.refusal());
    try readToRefusal(&second);
    try std.testing.expectEqual(second_use, second.refusal());
}

test "a document keeps nothing of its options' pointers" {
    var memory: Limits.Diagnostics = .{};
    var document = parsed: {
        const options: Document.Options = .{ .limits = one_use, .diagnostics = &memory };
        break :parsed try Document.parse(std.testing.allocator, two_uses, options);
    };
    defer document.deinit();
    // `parse` returned: the memory is its owner's, who puts something else there.
    const reused: Limits.Diagnostics = .{ .offset = .fromRaw(77), .limit = .blocks };
    memory = reused;
    var events = try Events.init(std.testing.allocator, &document);
    defer events.deinit();
    try readToRefusal(&events);
    try std.testing.expectEqual(reused, memory);
}

/// Every construct there is: the most a leaf can hold.
const every: Extensions = .{ .smart_punctuation = true, .superscript = true, .subscript = true, .highlight = true, .insert = true, .emoji = true, .tables = true, .task_lists = true, .strikethrough = true, .autolinks = true, .tagfilter = true, .wikilinks = true, .heading_ids = true, .alerts = true, .footnotes = true, .math = true };

/// `text`'s events, counted, in memory exactly `Events.memory` bytes, which
/// is held to what it says at most.
fn countEvents(text: []const u8) !usize {
    var document = try Document.parse(std.testing.allocator, text, .{ .extensions = every });
    defer document.deinit();
    const memory = Events.memory(&document);
    try std.testing.expect(memory <= 128 * text.len + (8 << 10));
    const buffer = try std.testing.allocator.alloc(u8, memory);
    defer std.testing.allocator.free(buffer);
    var events = Events.initBuffer(&document, buffer);
    var n: usize = 0;
    while (try events.next()) |_| n += 1;
    return n;
}

test "events take memory for the longest run of inlines, not for code, HTML, front matter or a table's other rows" {
    const gpa = std.testing.allocator;
    const line = "cccccccccccccccccccccccccccccccc\n";
    const heads = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "x\n\n```\n", line, "```\n" },
        .{ "x\n\n    a\n", "    " ++ line, "" },
        .{ "x\n\n<!--\n", line, "-->\n" },
        .{ "---\n", line, "---\nx\n" },
        .{ "| a |\n|---|\n", "| b |\n", "" },
    };
    for (heads) |h| {
        var memories: [2]usize = undefined;
        for (&memories, [_]usize{ 1, 1000 }) |*memory, n| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            try text.appendSlice(gpa, h[0]);
            for (0..n) |_| try text.appendSlice(gpa, h[1]);
            try text.appendSlice(gpa, h[2]);
            var document = try Document.parse(gpa, text.items, .{ .extensions = .{ .tables = true, .front_matter = true } });
            defer document.deinit();
            memory.* = Events.memory(&document);
            // What it asks for is enough.
            const buffer = try gpa.alloc(u8, memory.*);
            defer gpa.free(buffer);
            var events = Events.initBuffer(&document, buffer);
            while (try events.next()) |_| {}
        }
        try std.testing.expectEqual(memories[0], memories[1]);
    }
}

fn repeat(buffer: []u8, piece: []const u8) []const u8 {
    var len: usize = 0;
    while (len + piece.len <= buffer.len) : (len += piece.len) @memcpy(buffer[len..][0..piece.len], piece);
    return buffer[0..len];
}

test "a leaf's memory follows its marks: a long one of text alone takes little more than its length" {
    const gpa = std.testing.allocator;
    const length = 1 << 20;
    const text = try gpa.alloc(u8, length);
    defer gpa.free(text);
    @memset(text, 'a');
    var plain = try Document.parse(gpa, text, .{ .extensions = every });
    defer plain.deinit();
    try std.testing.expect(Events.memory(&plain) <= length + (8 << 10));
    // Prose, a line of it at a time.
    const line = "The *quick* brown fox, [seen](http://a.b/c) at 10:30, jumps over `the` lazy dog & rests a while.\n";
    var prose = try Document.parse(gpa, repeat(text, line), .{ .extensions = every });
    defer prose.deinit();
    try std.testing.expect(Events.memory(&prose) <= 12 * length);
}

test "the shapes that fill a leaf's memory, and those that make inline parsers quadratic, fit and finish" {
    const buffer = try std.testing.allocator.alloc(u8, 60_000);
    defer std.testing.allocator.free(buffer);
    // Each read once, in the memory sized for the leaf: emphasis on every
    // other byte, a link per four bytes, a bracket per byte, and the
    // openers that find no closer (backticks, comments, quotes, brackets).
    const shapes = [_][]const u8{ "*a", "a*", "*", "_a_", "[]()", "[a]", "[", "![", "]", "`", "` ``", "<!--", "<a b='", "<?", "<![CDATA[", "*a **a ", "'a", "\"", "--", "...", "^a", "^a^", "~a~", "==a", "++a++", ":a:", "a_ ", "&#", "\\", "<a@", "a@b.c ", "*@", "]@[@", "a@", "www.a.b ", "(http://a.b", "ab://", "<ab:>", "<ab:&lt;>", "[[a]]", "[[a|b]]", "[[a|", "~a~", "a\n", "a\\\n", "$", "$a$ ", "$$a$$", "$`a`$", "$*" };
    for (shapes) |shape| _ = try countEvents(repeat(buffer, shape));
    // A footnote's references, what is read in each label taken off again.
    for ([_][]const u8{ "[^*]", "![^*]", "[^<a@b.c>]", "[^`*`]" }) |shape| {
        const references = repeat(buffer[0..50_000], shape);
        const tail = "\n\n[^*]: a\n[^<a@b.c>]: b\n[^`*`]: c\n";
        @memcpy(buffer[references.len..][0..tail.len], tail);
        const events = try countEvents(buffer[0 .. references.len + tail.len]);
        try std.testing.expect(events > references.len / shape.len);
    }
    // The same in a table's cell, each `|` escaped.
    for ([_][]const u8{ "\\|", "*\\|", "<ab:\\|>", "http://a.b\\| ", "[[a\\|b]]", "a@b.c\\|" }) |shape| {
        const row = repeat(buffer[2..50_000], shape);
        buffer[0..2].* = "| ".*;
        const tail = "\n|---|\n";
        @memcpy(buffer[2 + row.len ..][0..tail.len], tail);
        _ = try countEvents(buffer[0 .. 2 + row.len + tail.len]);
    }
    // Nested brackets and emphasis.
    var len: usize = 0;
    while (len < 20_000) : (len += 1) buffer[len] = '[';
    buffer[len] = 'a';
    len += 1;
    while (len < 40_001) : (len += 1) buffer[len] = ']';
    _ = try countEvents(buffer[0..len]);
}

test "precedence: code spans, raw HTML and autolinks before link brackets; an image holds a link" {
    try expect("[not a `link](/foo`)", .{},
        \\<para
        \\  "[not a "
        \\  code "link](/foo"
        \\  ")"
        \\>para
        \\
    );
    try expect("[foo <bar attr=\"](baz)\">", .{},
        \\<para
        \\  "[foo "
        \\  raw "<bar attr=\"](baz)\">"
        \\>para
        \\
    );
    try expect("[foo<https://example.com/?search=](uri)>", .{},
        \\<para
        \\  "[foo"
        \\  <link autolink "https://example.com/?search=](uri)"
        \\    "https://example.com/?search=](uri)"
        \\  >link autolink "https://example.com/?search=](uri)"
        \\>para
        \\
    );
    try expect("[foo][bar][baz]\n\n[baz]: /url1\n", .{},
        \\<para
        \\  "[foo]"
        \\  <link reference "/url1" label "baz"
        \\    "bar"
        \\  >link reference "/url1" label "baz"
        \\>para
        \\
    );
    try expect("![foo [bar](/u)](/v)", .{},
        \\<para
        \\  <image inline_ "/v"
        \\    "foo "
        \\    <link inline_ "/u"
        \\      "bar"
        \\    >link inline_ "/u"
        \\  >image inline_ "/v"
        \\>para
        \\
    );
}

test "in a table's cell `\\|` is a pipe before anything is read, whatever holds it" {
    // Each cell, and what it is written as: as cmark-gfm reads it, which takes the backslash
    // off every pipe of a cell and then reads its inlines.
    const cases = [_][2][]const u8{
        .{ "<http://a/x\\|y>", "<a href=\"http://a/x%7Cy\">http://a/x|y</a>" },
        .{ "<\\|a@b.c>", "<a href=\"mailto:%7Ca@b.c\">|a@b.c</a>" },
        .{ "http://a.b/x\\|y z", "<a href=\"http://a.b/x%7Cy\">http://a.b/x|y</a> z" },
        .{ "www.a.b/\\|", "<a href=\"http://www.a.b/%7C\">www.a.b/|</a>" },
        .{ "[l](</x\\|y>)", "<a href=\"/x%7Cy\">l</a>" },
        .{ "[l](/x\\|y \"t\\|u\")", "<a href=\"/x%7Cy\" title=\"t|u\">l</a>" },
        .{ "[l](/x\\\\|y \"t\\\\|u\")", "<a href=\"/x%7Cy\" title=\"t|u\">l</a>" },
        .{ "<b title=\"x\\|y\">z</b>", "<b title=\"x|y\">z</b>" },
        .{ "<!-- <script\\| -->", "<!-- <script| -->" },
        .{ "`x\\|y` `x\\\\|y`", "<code>x|y</code> <code>x\\|y</code>" },
        .{ "[a\\|b] [c][a\\|b]", "<a href=\"/u\">a|b</a> <a href=\"/u\">c</a>" },
        .{ "![x\\|`\\|`<b t=\"\\|\">](/i)", "<img src=\"/i\" alt=\"x||&lt;b t=&quot;|&quot;&gt;\" />" },
        .{ "*a\\|b* c\\\\|d e\\\\\\|f", "<em>a|b</em> c|d e\\|f" },
        .{ "[[t\\|l\\|m]] [[t\\|`x]]`", "<a href=\"t\">l|m</a> [[t|<code>x]]</code>" },
    };
    for (cases) |case| {
        const gpa = std.testing.allocator;
        const text = try gpa.print("| {s} |\n|---|\n\n[a|b]: /u\n", .{case[0]});
        defer gpa.free(text);
        const want = try gpa.print("<table>\n<thead>\n<tr>\n<th>{s}</th>\n</tr>\n</thead>\n</table>\n", .{case[1]});
        defer gpa.free(want);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try html.render(gpa, &out.writer, text, .{
            .parse = .{ .extensions = .{ .tables = true, .autolinks = true, .tagfilter = true, .wikilinks = true } },
            .html = .{ .unsafe = true },
        });
        try std.testing.expectEqualStrings(want, out.written());
    }
}

test "a cell's spans are the text's: a destination as written, each pipe an escape" {
    try expect("| x <http://a/b\\|c> \\\\| |\n|---|\n", .{},
        \\<table
        \\  <table_head
        \\    <table_row
        \\      <table_cell
        \\        "x "
        \\        <link autolink "http://a/b\|c"
        \\          "http://a/b"
        \\          \|
        \\          "c"
        \\        >link autolink "http://a/b\|c"
        \\        " "
        \\        \|
        \\      >table_cell
        \\    >table_row
        \\  >table_head
        \\>table
        \\
    );
}
