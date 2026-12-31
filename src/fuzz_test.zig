//! The fuzz targets: any bytes, or Markdown mutated, under any set of
//! extensions and any expansion limit, parsed, drained and written as HTML,
//! and every guarantee of the stream held: spans inside the text, nodes
//! entered and exited in order, siblings in order and apart, text never
//! crossing a line, a link's title and label inside its span (a reference
//! link's title is its definition's), the work bound, and the expansion
//! limit refusing exactly when the bytes reference links reproduce pass it,
//! against a recount over the stream run without the limit. `bay dev test`
//! runs a few cases of each; the fuzz job runs them for its minutes.
const std = @import("std");
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Span = @import("Span.zig");
const Limits = @import("Limits.zig");
const Extensions = @import("Extensions.zig").Extensions;
const html = @import("html.zig");

const testing = std.testing;
const gen = shakedown.gen;

/// Markdown for the mutations to start from: a piece of every construct.
const examples = [_][]const u8{
    "# h\n\npara *em* **strong** `code` [l](/u \"t\") ![i](/i) <a@b.c> <http://x>\n",
    "> quote\n> - item\n>   1. nested\n\n    code\n\n```zig\nfenced\n```\n",
    "[x]: /u 't'\n[x] [x][] [y][x] &amp; &#35; \\* <b>html</b> <!-- c -->\n",
    "| a | b |\n|:-|-:|\n| c | d |\n\n- [ ] task\n- [x] done\n\n~~gone~~ www.a.b https://c.d e@f.g\n",
    "---\ntitle: x\n---\n[[Home]] [[t|*l*]] ![[i.png]]\n",
    "+++\na = 1\n+++\n<div>\n*x*\n</div>\n\nsetext\n===\n***\n",
    "[a](JavaScript:x) [b](<vb&#115;cript\\:x>) ![c](dat&#x61;&colon;,x) [d][e] <file:x> [[File:x|y]]\n\n[e]: java&Tab;script:x\n",
    "| <http://x/a\\|b> www.a.b/c\\|d <b t=\"\\|\"> `\\|` [l\\|m] [n](\\| \"\\\\|\") [[t\\|l]] |\n|---|\n\n[l|m]: /u\n",
    "*a **a b a** a* _a_ __b__ a_b_ [ (]( [a](<b ![[]() [a](b ```",
    "> [!NOTE]\n> text\n> - item\n\n> [!tip]\n\n>  [!CAUTION] \n>\n> # h\n",
    "$a$ $5 $$\nb *c*\n$$ $`d`$ [$e](f)$ \\$ ![$g$](h)\n\n# $i$\n\n| $a \\| b$ |\n|---|\n",
    "a[^1] ![b[^1]](c) # [^x]\n\n[^1]: d[^x]\n\n    - e[^1]\n[^x]:\n[^1]: again\n> [^y]: f[^y]\n\n# fn:1\n",
    "'a' \"b\" c--d --- ... ^e^ ~f~ ==g== ++h++ :tada: :+1: '*\"i'*\"\n",
    "# a {#b .c d=e}\n\nf {#b}\n===\n\n# g ## {.h}\n[x](#b)\n",
    "a\nb\n: c\n: d\n\n    e\n\nf\n\n:   - g\n\n> h\n> : i\n: j\n",
    ":::: a\nb\n::: {.c}\n- ::: d\n  e\n  :::\n```\n:::\n```\n:::\n> ::: f\n::::\n",
    "# a\n# a\n# a-1\n# `a` ![b](c)\n[x](#a)\n",
};

fn extensionsFrom(s: *shakedown.Source) Extensions {
    return .{
        .tables = gen.boolean(s),
        .task_lists = gen.boolean(s),
        .strikethrough = gen.boolean(s),
        .autolinks = gen.boolean(s),
        .tagfilter = gen.boolean(s),
        .wikilinks = gen.boolean(s),
        .front_matter = gen.boolean(s),
        .heading_ids = gen.boolean(s),
        .alerts = gen.boolean(s),
        .footnotes = gen.boolean(s),
        .math = gen.boolean(s),
        .heading_attributes = gen.boolean(s),
        .smart_punctuation = gen.boolean(s),
        .superscript = gen.boolean(s),
        .subscript = gen.boolean(s),
        .highlight = gen.boolean(s),
        .insert = gen.boolean(s),
        .emoji = gen.boolean(s),
        .definition_lists = gen.boolean(s),
        .fenced_divs = gen.boolean(s),
    };
}

fn inside(inner: Span, outer: Span) bool {
    return outer.start.compare(inner.start) != .gt and inner.end.compare(outer.end) != .gt;
}

/// What a drain saw: the bytes reference links reproduced, and the work.
const Drained = struct { reproduced: aegis.units.Bytes(u64), work: u64, refusal: ?Limits.Diagnostics };

/// Drains `document`'s events through every check, writing them as HTML
/// on the way: the writer reads the same stream.
fn drain(document: *const Document, text: []const u8) !Drained {
    const gpa = testing.allocator;
    var events = try Events.init(gpa, document);
    defer events.deinit();
    var open: [2048]Events.Event = undefined;
    // The end of the last node closed at each depth: its next sibling starts at or after it.
    var sibling_end: [2049]Span.Offset = @splat(.fromRaw(0));
    var depth: usize = 0;
    var last_start: Span.Offset = .fromRaw(0);
    var reproduced: aegis.units.Bytes(u64) = .fromRaw(0);
    const length: Span.Offset = .fromRaw(@intCast(text.len));
    while (true) {
        try testing.expectEqual(null, events.refusal());
        const next = events.next() catch |err| switch (err) {
            error.ExpansionTooLarge => {
                const refusal = events.refusal() orelse return error.TestExpectedRefusal;
                try testing.expectEqual(Limits.Limit.expansion, refusal.limit);
                try testing.expect(refusal.offset.compare(length) == .lt);
                // Every later call refuses too, at the same place.
                try testing.expectError(error.ExpansionTooLarge, events.next());
                try testing.expectEqual(refusal, events.refusal());
                break;
            },
        };
        const e = next orelse break;
        try testing.expect(e.span.start.compare(e.span.end) != .gt);
        try testing.expect(e.span.end.compare(length) != .gt);
        if (depth > 0) try testing.expect(inside(e.span, open[depth - 1].span));
        switch (e.kind) {
            .enter => |n| {
                // The footnotes come after the text, each where it is written.
                if (n == .footnote) {
                    try testing.expectEqual(0, depth);
                    last_start = .fromRaw(0);
                    sibling_end[0] = .fromRaw(0);
                }
                try testing.expect(e.span.start.compare(last_start) != .lt);
                try testing.expect(e.span.start.compare(sibling_end[depth]) != .lt);
                last_start = e.span.start;
                switch (n) {
                    .link, .image => |l| {
                        const by_reference = l.kind == .reference or l.kind == .collapsed or l.kind == .shortcut;
                        if (!by_reference) try testing.expect(inside(l.destination, e.span));
                        if (events.label(l)) |t| try testing.expect(inside(t, e.span));
                        if (events.title(l)) |t| {
                            try testing.expect(t.end.compare(length) != .gt);
                            if (!by_reference) try testing.expect(inside(t, e.span));
                        }
                        if (by_reference) {
                            reproduced = try reproduced.add(l.destination.len().convert(u64));
                            if (events.title(l)) |t| reproduced = try reproduced.add(t.len().convert(u64));
                        }
                    },
                    else => {},
                }
                open[depth] = e;
                depth += 1;
                sibling_end[depth] = e.span.start;
            },
            .exit => |n| {
                try testing.expect(depth > 0);
                depth -= 1;
                const entered = open[depth];
                try testing.expect(std.meta.eql(entered.span, e.span));
                try testing.expect(std.meta.eql(entered.kind.enter, n));
                sibling_end[depth] = e.span.end;
            },
            else => {
                try testing.expect(e.span.start.compare(last_start) != .lt);
                last_start = e.span.start;
                if (e.kind == .footnote_reference) try testing.expect(inside(e.kind.footnote_reference.label, e.span));
                if (e.kind == .math) try testing.expect(inside(e.kind.math.content, e.span));
                if (e.kind == .text) for (e.span.of(text)) |c| try testing.expect(c != '\n' and c != '\r');
            },
        }
    }
    if (events.refusal() == null) try testing.expectEqual(0, depth);
    return .{ .reproduced = reproduced, .work = events.work(), .refusal = events.refusal() };
}

/// Writes `document` as HTML, safe and unsafe: neither may fail but at
/// the expansion limit.
fn write(document: *const Document) !void {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |unsafe| {
        var events = try Events.init(gpa, document);
        defer events.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        html.write(&out.writer, &events, .{ .unsafe = unsafe, .raw_html = .escaped, .source_positions = true }) catch |err| switch (err) {
            error.ExpansionTooLarge => {},
            else => |e| return e,
        };
        if (!unsafe) {
            try expectNoScript(out.written());
            try expectOwnIds(out.written());
        }
    }
}

/// Holds `page`, written safe, to its guarantee: read as a browser reads it, no `href` or `src`
/// has a scheme the writer refuses. It shares nothing with the writer that judged them.
fn expectNoScript(page: []const u8) !void {
    for ([_][]const u8{ " href=\"", " src=\"" }) |attribute| {
        var at: usize = 0;
        // A quote in text is written as a reference, so each match is an attribute.
        while (std.mem.findPos(u8, page, at, attribute)) |found| {
            const start = found + attribute.len;
            const end = std.mem.findScalarPos(u8, page, start, '"') orelse return error.TestAttributeNotClosed;
            at = end;
            var buffer: [32]u8 = undefined;
            const url = browserStart(page[start..end], &buffer);
            for ([_][]const u8{ "javascript:", "vbscript:", "file:" }) |scheme| if (std.mem.startsWith(u8, url, scheme)) {
                std.log.err("{s} is written", .{page[start..end]});
                return error.TestSchemeWritten;
            };
            if (std.mem.startsWith(u8, url, "data:")) for ([_][]const u8{ "png", "gif", "jpeg", "webp" }) |image| {
                const rest = url["data:".len..];
                if (std.mem.startsWith(u8, rest, "image/") and std.mem.startsWith(u8, rest["image/".len..], image)) break;
            } else return error.TestSchemeWritten;
        }
    }
}

/// Holds `page`, written safe, to its other guarantee: each id has the page's prefix, and no two
/// are the same.
fn expectOwnIds(page: []const u8) !void {
    const attribute = " id=\"";
    var at: usize = 0;
    // A quote in text is written as a reference, so each match is an attribute.
    while (std.mem.findPos(u8, page, at, attribute)) |found| {
        const start = found + attribute.len;
        const end = std.mem.findScalarPos(u8, page, start, '"') orelse return error.TestAttributeNotClosed;
        try testing.expect(std.mem.startsWith(u8, page[start..end], "user-content-"));
        // From this id's quote to the next's: the same id again is another's.
        if (std.mem.findPos(u8, page, end, page[found .. end + 1]) != null) {
            std.log.err("{s} is written twice", .{page[start..end]});
            return error.TestIdRepeated;
        }
        at = end;
    }
}

/// The start of the URL a browser reads in the attribute value `value`, in lower case: its
/// character references resolved as HTML does, then, as the URL standard says, the control
/// characters and spaces before it and every tab and line ending in it dropped.
fn browserStart(value: []const u8, buffer: *[32]u8) []const u8 {
    var len: usize = 0;
    var at: usize = 0;
    while (at < value.len and len < buffer.len) {
        var c: u21 = value[at];
        at += 1;
        if (c == '&') if (std.mem.findScalarPos(u8, value, at, ';')) |semicolon| {
            const name = value[at..semicolon];
            const named: ?u21 = if (std.mem.startsWith(u8, name, "#x") or std.mem.startsWith(u8, name, "#X"))
                std.fmt.parseInt(u21, name[2..], 16) catch null
            else if (std.mem.startsWith(u8, name, "#"))
                std.fmt.parseInt(u21, name[1..], 10) catch null
            else for ([_]struct { []const u8, u21 }{ .{ "amp", '&' }, .{ "colon", ':' }, .{ "Tab", '\t' }, .{ "NewLine", '\n' }, .{ "quot", '"' }, .{ "lt", '<' }, .{ "gt", '>' } }) |known| {
                if (std.mem.eql(u8, name, known[0])) break known[1];
            } else null;
            if (named) |one_of| {
                c = one_of;
                at = semicolon + 1;
            }
        };
        if (c == '\t' or c == '\n' or c == '\r' or (len == 0 and c <= ' ')) continue;
        // Any character past ASCII ends a scheme, as this one does.
        buffer[len] = if (c < 0x80) std.ascii.toLower(@intCast(c)) else 0xFF; // safe: under 0x80
        len += 1;
    }
    return buffer[0..len];
}

/// Every check over `text` under `extensions`, with the expansion limit
/// off and at `limit`.
fn check(text: []const u8, extensions: Extensions, limit: u32) !void {
    const gpa = testing.allocator;
    const open_limits: Limits = .{ .depth = .literal(1024), .expansion = .fromRaw(std.math.maxInt(u32)) };
    var document = Document.parse(gpa, text, .{ .extensions = extensions, .limits = open_limits }) catch |err| switch (err) {
        // Only a limit refuses, and these inputs pass none but depth.
        error.TooDeep => return,
        else => |e| return e,
    };
    defer document.deinit();
    const free = try drain(&document, text);
    try testing.expectEqual(null, free.refusal);
    const work = document.stats().work + free.work;
    if (work > 48 * text.len + 1024) {
        std.log.err("{d} steps over {d} bytes", .{ work, text.len });
        return error.TestWorkNotLinear;
    }
    try write(&document);

    var limits = open_limits;
    limits.expansion = .fromRaw(limit);
    var limited = try Document.parse(gpa, text, .{ .extensions = extensions, .limits = limits });
    defer limited.deinit();
    const bounded = try drain(&limited, text);
    try testing.expectEqual(free.reproduced.compare(.fromRaw(limit)) == .gt, bounded.refusal != null);
}

fn one(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var buffer: [512]u8 = undefined;
    const text = if (gen.boolean(s)) gen.bytesInto(s, &buffer) else gen.mutated(s, &buffer, &examples);
    try check(text, extensionsFrom(s), gen.intRange(s, u32, 0, 64));
}

/// A link or an image whose destination spells a scheme a character at a time: as it is, in upper
/// case, escaped, or as a reference, with what a browser drops around it.
fn schemes(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const opening, const closing = gen.oneOf(s, struct { []const u8, []const u8 }, &.{
        .{ "[a](", ")" },        .{ "[a](<", ">)" },        .{ "![a](", ")" }, .{ "![a](<", "> 't')" },
        .{ "[a]\n\n[a]: ", "" }, .{ "[a]\n\n[a]: <", ">" }, .{ "<", ">" },     .{ "[[", "|a]]" },
        .{ "![[", "]]" },
    });
    try w.writeAll(opening);
    const scheme = gen.oneOf(s, []const u8, &.{ "javascript:", "vbscript:", "file:", "data:", "data:image/png,", "http:" });
    for (scheme) |c| {
        if (gen.intRange(s, u8, 0, 15) == 0) try w.writeAll(gen.oneOf(s, []const u8, &.{ "&Tab;", "&NewLine;", "&#13;", "&#32;", "&#1;", "\t", "\x01", "&amp;", "\\" }));
        switch (gen.intRange(s, u8, 0, 7)) {
            0 => try w.print("&#{d};", .{c}),
            1 => try w.print("&#x{x};", .{std.ascii.toUpper(c)}),
            2 => try w.writeByte(std.ascii.toUpper(c)),
            3 => if (c == ':') try w.writeAll("&colon;") else try w.writeByte(c),
            4 => if (std.ascii.isAlphabetic(c)) try w.writeByte(c) else try w.print("\\{c}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.print("x{s}\n", .{closing});
    var document = try Document.parse(testing.allocator, w.buffered(), .{ .extensions = extensionsFrom(s) });
    defer document.deinit();
    try write(&document);
}

test "fuzz: however a destination spells its scheme, the safe page has none that is refused" {
    try shakedown.check(testing.allocator, {}, schemes, .{ .cases = 4000 });
}

test "fuzz: any bytes, or Markdown mutated, parse, drain and write with every guarantee held" {
    try shakedown.check(testing.allocator, {}, one, .{ .cases = 2000 });
}
