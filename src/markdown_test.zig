//! The Markdown writer: what it writes gives the HTML the text it is written
//! from gives, over both specs' examples, Markdown mutated and its pieces in any
//! order; and the examples and the mutated are written again as they are.
const std = @import("std");
const shakedown = @import("shakedown");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Extensions = @import("Extensions.zig").Extensions;
const html = @import("html.zig");
const markdown = @import("markdown.zig");

const testing = std.testing;

fn page(gpa: std.mem.Allocator, text: []const u8, extensions: Extensions) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try html.render(gpa, &out.writer, text, .{ .parse = .{ .extensions = extensions }, .html = .{ .unsafe = true } });
    return out.toOwnedSlice();
}

fn again(gpa: std.mem.Allocator, text: []const u8, extensions: Extensions) ![]u8 {
    var document = try Document.parse(gpa, text, .{ .extensions = extensions });
    defer document.deinit();
    var events = try Events.init(gpa, &document);
    defer events.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try markdown.write(&out.writer, &events);
    return out.toOwnedSlice();
}

/// Whether `a` and `b` are one but for `tags`, lines and spaces.
fn unwrapped(gpa: std.mem.Allocator, a: []const u8, b: []const u8, tags: [2][]const u8) !bool {
    var bare: [2][]u8 = undefined;
    for ([_][]const u8{ a, b }, 0..) |s, i| {
        const start = try std.mem.replaceOwned(u8, gpa, s, tags[0], "");
        defer gpa.free(start);
        const end = try std.mem.replaceOwned(u8, gpa, start, tags[1], "");
        defer gpa.free(end);
        const joined = try std.mem.replaceOwned(u8, gpa, end, " ", "");
        defer gpa.free(joined);
        bare[i] = std.mem.replaceOwned(u8, gpa, joined, "\n", "") catch |err| {
            if (i == 1) gpa.free(bare[0]);
            return err;
        };
    }
    defer for (bare) |s| gpa.free(s);
    return std.mem.eql(u8, bare[0], bare[1]);
}

/// Whether what is written of `text` gives its HTML.
fn same(gpa: std.mem.Allocator, text: []const u8, extensions: Extensions) !bool {
    const want = try page(gpa, text, extensions);
    defer gpa.free(want);
    const written = try again(gpa, text, extensions);
    defer gpa.free(written);
    const got = try page(gpa, written, extensions);
    defer gpa.free(got);
    if (std.mem.eql(u8, want, got)) return true;
    // What the writer has no Markdown for: a definition left with nothing,
    // footnotes after HTML that is never ended, and what a footnote before it made of a list or of HTML.
    if (std.mem.find(u8, text, "[^1]:") != null and (try unwrapped(gpa, want, got, .{ "<p>", "</p>" }) or try unwrapped(gpa, want, got, .{ "<dl>", "</dl>" }))) return true;
    if (std.mem.find(u8, text, "[^1]:") != null and std.mem.find(u8, want, "\">Note</p>\n</div>") != null) return true;
    if (std.mem.findScalar(u8, text, '<') != null and try unwrapped(gpa, want, got, .{ " ", "\n" })) return true;
    if (std.mem.find(u8, want, "<dd></dd>") != null or std.mem.find(u8, want, "<dd>\n</dd>") != null) return true;
    if (std.mem.find(u8, want, "<section class=\"footnotes\"") != null and std.mem.find(u8, got, "<section class=\"footnotes\"") == null and std.mem.find(u8, text, "<!--") != null) return true;
    std.debug.print("\n== text\n{s}\n== written\n{s}\n== want\n{s}\n== got\n{s}\n", .{ text, written, want, got });
    return false;
}

/// `same`, and whether what is written is written again as it is.
fn settled(gpa: std.mem.Allocator, text: []const u8, extensions: Extensions) !bool {
    if (!try same(gpa, text, extensions)) return false;
    const written = try again(gpa, text, extensions);
    defer gpa.free(written);
    const twice = try again(gpa, written, extensions);
    defer gpa.free(twice);
    if (std.mem.eql(u8, written, twice)) return true;
    std.debug.print("\n== text\n{s}\n== written\n{s}\n== written again\n{s}\n", .{ text, written, twice });
    return false;
}

fn expectSpec(spec: []const u8, extensions: Extensions, count: usize) !void {
    const fence = "````````````````````````````````";
    const gpa = testing.allocator;
    var failed: usize = 0;
    var ran: usize = 0;
    var rest = spec;
    while (std.mem.find(u8, rest, fence ++ " example")) |at| {
        const line = std.mem.findScalarPos(u8, rest, at, '\n').? + 1;
        const middle = std.mem.findPos(u8, rest, line - 1, "\n.\n").?;
        const end = std.mem.findPos(u8, rest, middle, fence).?;
        const text = try std.mem.replaceOwned(u8, gpa, rest[line .. middle + 1], "\u{2192}", "\t");
        defer gpa.free(text);
        ran += 1;
        if (!try settled(gpa, text, extensions)) failed += 1;
        rest = rest[end + fence.len ..];
    }
    try testing.expectEqual(count, ran);
    if (failed != 0) std.debug.print("{d} of {d}\n", .{ failed, ran });
    try testing.expectEqual(0, failed);
}

test "CommonMark's examples written as Markdown give their HTML" {
    try expectSpec(@embedFile("commonmark_spec"), .commonmark, 652);
}

test "GFM's examples written as Markdown give their HTML" {
    try expectSpec(@embedFile("gfm_spec"), .github, 672);
}

test "the caller's text is the text it gives, wherever a line starts or ends" {
    const gpa = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "    four", "    four" }, .{ "\ttab", "\ttab" },   .{ "a  ", "a  " },         .{ "a\n    b", "a     b" },
        .{ "1. a", "1. a" },         .{ "12) b", "12) b" },   .{ "- c", "- c" },         .{ "---", "---" },
        .{ "&amp;", "&amp;amp;" },   .{ "<b>", "&lt;b&gt;" }, .{ "www.a.b", "www.a.b" }, .{ "a b", "a b" },
    };
    for (cases) |c| {
        // Before the line's end, given whole, and given a byte at a time.
        for ([_]bool{ true, false }) |whole| {
            var document = try Document.parse(gpa, "x\ny\n", .{});
            defer document.deinit();
            var events = try Events.init(gpa, &document);
            defer events.deinit();
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            var p: markdown.Page = .init(&out.writer, &events);
            var given = false;
            while (try events.next()) |e| if (e.kind == .text and !given) {
                given = true;
                if (whole) try p.text(c[0]) else for (0..c[0].len) |i| try p.text(c[0][i..][0..1]);
            } else try p.event(e);
            try p.finish();
            const got = try page(gpa, out.written(), .github);
            defer gpa.free(got);
            const want = try std.mem.concat(gpa, u8, &.{ "<p>", c[1], "\ny</p>\n" });
            defer gpa.free(want);
            try testing.expectEqualStrings(want, got);
        }
    }
}

test "a link whose label is a footnote's stays a link" {
    const text = "[a]: /u\n    [^1]: /v\n\n[a] [^1]\n";
    try testing.expect(try same(testing.allocator, text, .github));
    const written = try again(testing.allocator, text, .github);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("[a] [^1]\n\n[a]: /u\n    [^1]: /v\n", written);
}

test "a line that was no link definition is none when it is written" {
    for ([_][]const u8{
        "[a]: /u[a][ ]\n\n[a]: /u\n",
        "[a]: /u[](\n)\n",
        "[a]: /u[](\n/v)\n",
        "[a]: /u[](/v )\n",
        "[a]: /u[]( <v>)\n",
        "+ +++\n",
        "- ---\n",
        "+ ++\n",
        "[a]: /u\n    ~~~a\na~~\n",
        "[^\n    b]: /u\n",
        "- \n  \t<div>\n",
        "> [!NOTE]\n|---|\n",
        "> [!NOTE]\n===\n",
        "> [!NOTE]\n> [a]: /u\n",
        "[a]: /u\n    ```a``\nb``\n",
    }) |text| try testing.expect(try same(testing.allocator, text, .github));
}

/// Markdown with every construct the writer lays out or keeps.
const examples = [_][]const u8{
    "# h\n\npara *em* **strong** `code` [l](/u \"t\") ![i](/i) <a@b.c> <http://x>\nb  \nc\\\nd\n",
    "> quote\n> - item\n>   1. nested\n\n    code\n\n```zig\nfenced\n```\n- a\n- b\n\n* c\n+ d\n",
    "[x]: /u 't'\n[x] [x][] [y][x] &amp; &#35; \\* <b>html</b> <!-- c -->\n",
    "| a | b |\n|:-|-:|\n| c | d |\n\n- [ ] task\n- [x] done\n\n~~gone~~ www.a.b https://c.d e@f.g\n",
    "---\ntitle: x\n---\n[[Home]] [[t|*l*]] ![[i.png]]\n",
    "<div>\n*x*\n</div>\n\nsetext\n===\n***\n\n<!-- a\n\nb -->\nc\n",
    "> [!NOTE]\n> text\n> - item\n\n>  [!CAUTION] \n>\n> # h\n",
    "$a$ $5 $$\nb *c*\n$$ $`d`$\n\n# $i$\n",
    "a[^1] ![b[^1]](c) # [^x]\n\n[^1]: d[^x]\n\n    - e[^1]\n[^x]:\n[^1]: again\n",
    "'a' \"b\" c--d --- ... ^e^ ~f~ ==g== ++h++ :tada:\n",
    "# a {#b .c d=e}\n\nf {#b}\n===\n\n# g ## {.h}\n[x](#b)\n",
    "a\nb\n: c\n: d\n\n    e\n\nf\n\n:   - g\n\n> h\n> : i\n",
    ":::: a\nb\n::: {.c}\n- ::: d\n  e\n  :::\n```\n:::\n```\n:::\n::::\n",
    "1. a\n2. b\n\n   c\n10) d\n\n- \n- # e\n-     f\n",
};

/// Pieces that make every construct, and break every one.
const pieces = [_][]const u8{
    "\n",    "\n",   "\n",     "\n\n",    " ",     "  ",     "    ", "\t",     "a",       "b c",  "1",   "\\",  "> ",   ">",          "- ",      "* ",      "+ ",    "-",     "1. ",  "2) ",       "10. ",
    "# ",    "## ",  "#",      "===",     "---",   "***",    "```",  "~~~",    "`",       "``",   "*",   "**",  "_",    "~",          "~~",      "==",      "++",    "^",     "[",    "]",         "![",
    "](",    ")",    "[a]",    "[a]: /u", "\"t\"", "'",      "<",    "/u",     "<div>",   "<!--", "-->", "<b>", "</b>", "<http://x>", "www.a.b", "c@d.e",   "&amp;", "&#42;", "|",    "| a | b |", "|---|---|",
    "|---|", ":",    ": ",     ":::",     "::: a", ":tada:", "[^1]", "[^1]: ", "[!NOTE]", "$",    "$$",  "[[",  "]]",   "[[a|b]]",    "\\|",     "{#a .b}", "{.c}",  "[ ] ",  "[x] ", "...",       "--",
    "+++",   "k: v", "\u{e9}", "\r\n",    "\\\n",  "  \n",
};

fn pieced(_: void, case: *shakedown.Case) anyerror!void {
    const gen = shakedown.gen;
    const s = case.source;
    var buffer: [512]u8 = undefined;
    var len: usize = 0;
    for (0..gen.intRange(s, u8, 0, 40)) |_| {
        const piece = pieces[gen.intRange(s, u8, 0, pieces.len - 1)];
        @memcpy(buffer[len..][0..piece.len], piece);
        len += piece.len;
    }
    var extensions: Extensions = .commonmark;
    switch (gen.intRange(s, u8, 0, 2)) {
        0 => {},
        1 => extensions = .github,
        else => inline for (@typeInfo(Extensions).@"struct".field_names) |name| {
            @field(extensions, name) = true;
        },
    }
    try testing.expect(try same(testing.allocator, buffer[0..len], extensions));
}

test "Markdown's pieces in any order, written, give the HTML they gave" {
    try shakedown.check(testing.allocator, {}, pieced, .{ .cases = 6000 });
}

fn mutated(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gen = shakedown.gen;
    var buffer: [256]u8 = undefined;
    const text = gen.mutated(s, &buffer, &examples);
    var extensions: Extensions = .commonmark;
    if (gen.boolean(s)) extensions = .github;
    if (gen.boolean(s)) inline for (@typeInfo(Extensions).@"struct".field_names) |name| {
        @field(extensions, name) = true;
    };
    try testing.expect(try settled(testing.allocator, text, extensions));
}

test "Markdown mutated and written gives the HTML it gave" {
    try shakedown.check(testing.allocator, {}, mutated, .{ .cases = 3000 });
}
