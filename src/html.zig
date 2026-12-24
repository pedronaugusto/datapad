//! The HTML writer over events: CommonMark's reference output, as cmark
//! writes it. Safe by default: raw HTML is written as a comment saying it
//! was left out, and a link or image whose destination runs script
//! (`javascript:`, `vbscript:`, `file:`, or `data:` other than an image
//! type) gets an empty one. `unsafe` writes both as they are.
const std = @import("std");
const aegis = @import("aegis");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Span = @import("Span.zig");
const Limits = @import("Limits.zig");
const resolve = @import("resolve.zig");
const chars = @import("scan/chars.zig");

const Writer = std.Io.Writer;

pub const Options = struct {
    unsafe: bool = false,
    /// How a soft line break is written.
    soft_break: enum { newline, space, br } = .newline,
};

pub const Error = Writer.Error || error{ExpansionTooLarge};

/// What `render` takes: how the text is parsed, and how its HTML is written.
pub const RenderOptions = struct {
    /// `render` fills its `diagnostics` where any limit is met, `expansion`
    /// too.
    parse: Document.Options = .{},
    html: Options = .{},
};

pub const RenderError = Document.ParseError || Error;

/// How deep the writer tracks containers: the deepest nesting a
/// document's limits allow.
const most_depth = 1024;

const Container = enum(u8) { quote, list, tight_list, item };

const State = struct {
    w: *Writer,
    document: *const Document,
    events: *const Events,
    options: Options,
    /// Whether anything was written, and whether it ended a line.
    started: bool = false,
    at_line_start: bool = true,
    containers: [most_depth]Container = undefined,
    depth: usize = 0,
    /// Inside an image: its alt text is plain, and nested images count.
    plain: usize = 0,
    /// A code span or raw HTML whose pieces are being joined: its span.
    joining: ?Span = null,
    joining_code: bool = false,
    in_code_block: bool = false,
    in_html_block: bool = false,
    in_front_matter: bool = false,
    /// In a GFM table: its head, whether its body was opened, a cell.
    in_head: bool = false,
    in_body: bool = false,
    in_cell: bool = false,

    fn put(s: *State, bytes: []const u8) Writer.Error!void {
        if (bytes.len == 0) return;
        try s.w.writeAll(bytes);
        s.started = true;
        s.at_line_start = bytes[bytes.len - 1] == '\n';
    }

    /// A line ending unless one was just written.
    fn cr(s: *State) Writer.Error!void {
        if (s.started and !s.at_line_start) try s.put("\n");
    }

    /// Raw HTML as it is, U+0000 and ill-formed UTF-8 as U+FFFD, but with
    /// GFM's tagfilter the `<` of a disallowed tag written as `&lt;`.
    fn raw(s: *State, bytes: []const u8) Writer.Error!void {
        if (bytes.len == 0) return;
        var run: usize = 0;
        if (s.document.extensions.tagfilter) for (bytes, 0..) |c, at| {
            if (c != '<' or !disallowed(bytes[at..])) continue;
            try s.rawRun(bytes[run..at]);
            try s.w.writeAll("&lt;");
            run = at + 1;
        };
        try s.rawRun(bytes[run..]);
        s.started = true;
        s.at_line_start = bytes[bytes.len - 1] == '\n';
    }

    fn rawRun(s: *State, bytes: []const u8) Writer.Error!void {
        if (s.in_cell) try resolve.pipes(s.w, bytes, resolve.plain) else try resolve.plain(s.w, bytes);
    }

    /// A code span's or raw HTML's bytes as text: in a table's cell, each
    /// `\|` a pipe.
    fn piece(s: *State, bytes: []const u8) Writer.Error!void {
        if (!s.in_cell) return s.text(bytes);
        try resolve.pipes(s.w, bytes, escape);
        s.started = true;
        s.at_line_start = false;
    }

    fn text(s: *State, bytes: []const u8) Writer.Error!void {
        try escape(s.w, bytes);
        if (bytes.len != 0) {
            s.started = true;
            s.at_line_start = false;
        }
    }

    fn endJoin(s: *State) Writer.Error!void {
        if (s.joining == null) return;
        if (s.joining_code and s.plain == 0) try s.put("</code>");
        s.joining = null;
    }
};

/// `text` as HTML: `Document.parse`, `Events.init` and `write` in one call.
/// Everything it allocates is freed before it returns; what was written
/// before an error stays written.
pub fn render(gpa: std.mem.Allocator, w: *Writer, text: []const u8, options: RenderOptions) RenderError!void {
    var document = try Document.parse(gpa, text, options.parse);
    defer document.deinit();
    var events = try Events.init(gpa, &document);
    defer events.deinit();
    write(w, &events, options.html) catch |err| {
        if (options.parse.diagnostics) |d| if (events.refusal()) |met| {
            d.* = met;
        };
        return err;
    };
}

/// Writes `events` as HTML.
pub fn write(w: *Writer, events: *Events, options: Options) Error!void {
    var s: State = .{ .w = w, .document = events.document, .events = events, .options = options };
    const text = events.document.text();
    while (try events.next()) |e| {
        // Front matter is the page's data, not its text: the writer leaves it out.
        if (s.in_front_matter or (e.kind == .enter and e.kind.enter == .front_matter)) {
            s.in_front_matter = !(e.kind == .exit and e.kind.exit == .front_matter);
            continue;
        }
        const piece_of_joined = switch (e.kind) {
            .code, .html => s.joining != null and std.meta.eql(s.joining.?, e.span),
            else => false,
        };
        if (!piece_of_joined) try s.endJoin();
        switch (e.kind) {
            .enter => |n| try enter(&s, e, n),
            .exit => |n| try exit(&s, n),
            .text => {
                try s.text(e.span.of(text));
                if (s.in_code_block) try s.put("\n");
            },
            .spaces => |n| {
                if (s.in_html_block and !s.options.unsafe) continue;
                try s.w.splatByteAll(' ', n);
                s.started = true;
                s.at_line_start = false;
            },
            .escape => try s.text(e.span.of(text)[1..2]),
            .reference => |r| {
                var buffer: [8]u8 = undefined;
                var len = std.unicode.utf8Encode(r.first, &buffer) catch aegis.assert.never("a reference's code point is a scalar value");
                if (r.second != 0) len += std.unicode.utf8Encode(r.second, buffer[len..]) catch aegis.assert.never("a reference's code point is a scalar value");
                try s.text(buffer[0..len]);
            },
            .code => |piece| {
                if (piece_of_joined) {
                    try s.text(" ");
                } else {
                    if (s.plain == 0) try s.put("<code>");
                    s.joining = e.span;
                    s.joining_code = true;
                }
                try s.piece(piece.of(text));
            },
            .html => |piece| {
                if (s.in_html_block) {
                    if (s.options.unsafe) {
                        try s.raw(piece.of(text));
                        try s.put("\n");
                    }
                    continue;
                }
                if (s.plain != 0) {
                    if (piece_of_joined) try s.text("\n");
                    try s.piece(piece.of(text));
                } else if (s.options.unsafe) {
                    if (piece_of_joined) try s.put("\n");
                    try s.raw(piece.of(text));
                } else if (!piece_of_joined) try s.put("<!-- raw HTML omitted -->");
                s.joining = e.span;
                s.joining_code = false;
            },
            .soft_break => if (s.plain != 0) try s.text(" ") else switch (s.options.soft_break) {
                .newline => try s.put("\n"),
                .space => try s.put(" "),
                .br => try s.put("<br />\n"),
            },
            .hard_break => if (s.plain != 0) try s.text(" ") else try s.put("<br />\n"),
            .rule => {
                try s.cr();
                try s.put("<hr />\n");
            },
            // A task list item's marker, as GFM's spec writes it.
            .task => |done| if (s.plain == 0) try s.put(if (done) "<input checked=\"\" disabled=\"\" type=\"checkbox\"> " else "<input disabled=\"\" type=\"checkbox\"> "),
        }
    }
    try s.endJoin();
}

fn push(s: *State, c: Container) void {
    aegis.assert.invariant(s.depth < most_depth, "containers nest no deeper than the depth limit allows");
    s.containers[s.depth] = c;
    s.depth += 1;
}

/// Whether a paragraph here is in an item of a tight list.
fn inTightItem(s: *const State) bool {
    return s.depth >= 2 and s.containers[s.depth - 1] == .item and s.containers[s.depth - 2] == .tight_list;
}

fn enter(s: *State, e: Events.Event, n: Events.Node) Error!void {
    const text = s.document.text();
    if (s.plain != 0) {
        // Inside an image's alt text only text counts.
        if (n == .image) s.plain += 1;
        return;
    }
    switch (n) {
        .block_quote => {
            try s.cr();
            try s.put("<blockquote>\n");
            push(s, .quote);
        },
        .list => |l| {
            try s.cr();
            if (!l.ordered) {
                try s.put("<ul>\n");
            } else if (l.start == 1) {
                try s.put("<ol>\n");
            } else try s.w.print("<ol start=\"{d}\">\n", .{l.start});
            s.at_line_start = true;
            s.started = true;
            push(s, if (l.tight) .tight_list else .list);
        },
        .item => {
            try s.cr();
            try s.put("<li>");
            push(s, .item);
        },
        .paragraph => if (!inTightItem(s)) {
            try s.cr();
            try s.put("<p>");
        },
        .heading => |h| {
            try s.cr();
            try s.w.print("<h{d}>", .{h.level.widen(u8)});
            s.started = true;
            s.at_line_start = false;
        },
        .code_block => |c| {
            try s.cr();
            try s.put("<pre><code");
            const language = resolve.firstWord(c.info.of(text));
            if (language.len != 0) {
                try s.put(" class=\"language-");
                try unescaped(s.w, language);
                try s.put("\"");
            }
            try s.put(">");
            s.in_code_block = true;
        },
        .html_block => {
            try s.cr();
            if (!s.options.unsafe) try s.put("<!-- raw HTML omitted -->");
            s.in_html_block = true;
        },
        .emphasis => try s.put("<em>"),
        .strong => try s.put("<strong>"),
        .strikethrough => try s.put("<del>"),
        .table => {
            try s.cr();
            try s.put("<table>\n");
            s.in_body = false;
        },
        .table_head => {
            try s.put("<thead>\n");
            s.in_head = true;
        },
        .table_row => {
            if (!s.in_head and !s.in_body) {
                try s.put("<tbody>\n");
                s.in_body = true;
            }
            try s.put("<tr>\n");
        },
        .table_cell => |a| {
            try s.put(if (s.in_head) "<th" else "<td");
            try s.put(switch (a) {
                .none => "",
                .left => " align=\"left\"",
                .center => " align=\"center\"",
                .right => " align=\"right\"",
            });
            try s.put(">");
            s.in_cell = true;
        },
        .link => |l| {
            try s.put("<a href=\"");
            try destination(s, l);
            try s.put("\"");
            try title(s, l);
            try s.put(">");
        },
        .image => |l| {
            try s.put("<img src=\"");
            try destination(s, l);
            try s.put("\" alt=\"");
            s.plain = 1;
        },
        else => {},
    }
    _ = e;
}

fn exit(s: *State, n: Events.Node) Error!void {
    if (s.plain != 0) {
        if (n != .image) return;
        s.plain -= 1;
        if (s.plain != 0) return;
        try s.put("\"");
        try title(s, n.image);
        try s.put(" />");
        return;
    }
    switch (n) {
        .block_quote => {
            s.depth -= 1;
            try s.cr();
            try s.put("</blockquote>\n");
        },
        .list => |l| {
            s.depth -= 1;
            try s.cr();
            try s.put(if (l.ordered) "</ol>\n" else "</ul>\n");
        },
        .item => {
            s.depth -= 1;
            try s.put("</li>\n");
        },
        .paragraph => if (!inTightItem(s)) try s.put("</p>\n"),
        .heading => |h| {
            try s.w.print("</h{d}>\n", .{h.level.widen(u8)});
            s.at_line_start = true;
        },
        .code_block => {
            s.in_code_block = false;
            try s.put("</code></pre>\n");
        },
        .html_block => {
            s.in_html_block = false;
            try s.cr();
        },
        .emphasis => try s.put("</em>"),
        .strong => try s.put("</strong>"),
        .strikethrough => try s.put("</del>"),
        .table => {
            if (s.in_body) try s.put("</tbody>\n");
            try s.put("</table>\n");
        },
        .table_head => {
            try s.put("</thead>\n");
            s.in_head = false;
        },
        .table_row => try s.put("</tr>\n"),
        .table_cell => {
            try s.put(if (s.in_head) "</th>\n" else "</td>\n");
            s.in_cell = false;
        },
        .link => try s.put("</a>"),
        else => {},
    }
}

/// The tags GFM's tagfilter writes as text: they change how HTML around
/// them is read.
const disallowed_tags = [_][]const u8{ "title", "textarea", "style", "xmp", "iframe", "noembed", "noframes", "script", "plaintext" };

/// Whether `at` (from a `<`) opens or closes a disallowed tag: its name,
/// in any case, then whitespace, `>` or `/>`. Raw HTML comes a line at a
/// time, so where `at` ends its line does, which is whitespace.
fn disallowed(at: []const u8) bool {
    var i: usize = 1;
    if (i < at.len and at[i] == '/') i += 1;
    for (disallowed_tags) |name| {
        if (at.len < i + name.len or !std.ascii.eqlIgnoreCase(at[i..][0..name.len], name)) continue;
        const rest = at[i + name.len ..];
        if (rest.len == 0) return true;
        return switch (rest[0]) {
            ' ', '\t', '\n', '\r', 0x0C, '>' => true,
            '/' => rest.len > 1 and rest[1] == '>',
            else => false,
        };
    }
    return false;
}

/// Text escaped for HTML: `&`, `<`, `>` and `"` as references, U+0000 and
/// ill-formed UTF-8 as U+FFFD.
pub fn escape(w: *Writer, bytes: []const u8) Writer.Error!void {
    var at: usize = 0;
    var run: usize = 0;
    while (at < bytes.len) {
        const c = bytes[at];
        const replacement: ?[]const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => null,
        };
        if (replacement) |r| {
            try w.writeAll(bytes[run..at]);
            try w.writeAll(r);
            at += 1;
            run = at;
            continue;
        }
        if (c != 0 and c < 0x80) {
            at += 1;
            continue;
        }
        const read = chars.character(bytes[at..]);
        if (read.replaced) {
            try w.writeAll(bytes[run..at]);
            try w.writeAll("\u{FFFD}");
            run = at + read.len;
        }
        at += read.len;
    }
    try w.writeAll(bytes[run..]);
}

/// Writes `link`'s title attribute, where it has a title: the title it means, escaped for HTML.
fn title(s: *State, link: Events.Link) Writer.Error!void {
    const written = s.events.title(link) orelse return;
    try s.put(" title=\"");
    try resolve.title(s.w, s.document, written, escape);
    try s.put("\"");
}

/// The bytes an info string means, its backslash escapes and character references resolved,
/// escaped for HTML.
fn unescaped(w: *Writer, bytes: []const u8) Writer.Error!void {
    try resolve.bytes(w, bytes, .other, escape);
}

/// A destination as `Events.writeDestination` writes it (unescaped, its references decoded:
/// the URL it means), escaped for HTML. Any URL is written, one `write` leaves out by default
/// too: a page of text it does not trust judges the URL of `Events.writeDestination` first.
pub fn writeDestination(w: *Writer, document: *const Document, link: Events.Link) Writer.Error!void {
    try resolve.destination(w, document, link, escape);
}

/// The bytes a URL keeps as they are; every other is percent-encoded, but
/// `&` and `'`, which HTML escapes.
fn hrefSafe(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '#', '$', '%', '(', ')', '*', '+', ',', '-', '.', '/', ':', ';', '=', '?', '@', '_', '~' => true,
        else => false,
    };
}

/// U+0000 and ill-formed UTF-8 are U+FFFD's bytes, percent-encoded.
fn escapeHref(w: *Writer, bytes: []const u8) Writer.Error!void {
    var at: usize = 0;
    var run: usize = 0;
    while (at < bytes.len) {
        const c = bytes[at];
        if (hrefSafe(c)) {
            at += 1;
            continue;
        }
        try w.writeAll(bytes[run..at]);
        const read = chars.character(bytes[at..]);
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '\'' => try w.writeAll("&#x27;"),
            else => for (if (read.replaced) "\u{FFFD}" else bytes[at..][0..read.len]) |b| try w.print("%{X:0>2}", .{b}),
        }
        at += read.len;
        run = at;
    }
    try w.writeAll(bytes[run..]);
}

/// The `data:` types the safe writer lets through: images, which run nothing.
const data_images = [_][]const u8{ "data:image/png", "data:image/gif", "data:image/jpeg", "data:image/webp" };

/// The bytes of a URL `dangerous` reads: its longest prefix, and the byte that ends a type.
const judged = "data:image/jpeg".len + 1;

/// Whether `url`, the start of what a destination means, runs script: the safe writer leaves it
/// out.
fn dangerous(url: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(url, "data:")) {
        for (data_images) |image| {
            if (!std.ascii.startsWithIgnoreCase(url, image)) continue;
            // The type ends here: `image/png+xml` is another.
            if (url.len == image.len or url[image.len] == ';' or url[image.len] == ',') return false;
        }
        return true;
    }
    for ([_][]const u8{ "javascript:", "vbscript:", "file:" }) |scheme| if (std.ascii.startsWithIgnoreCase(url, scheme)) return true;
    return false;
}

/// Writes `link`'s destination for an `href` or a `src`: the one way there, for every kind of link
/// and image. The safe writer judges the URL as it is written, resolved by the same `resolve`,
/// never the text that spells it. What a browser drops from a URL before it reads the scheme
/// (controls and spaces before it, tabs and line endings in it) is percent-encoded, so it stays,
/// and the URL has no scheme.
fn destination(s: *State, link: Events.Link) Writer.Error!void {
    if (!s.options.unsafe) {
        var buffer: [judged]u8 = undefined;
        var start: Writer = .fixed(&buffer);
        // glint-ignore: Z026 -- the buffer is full, and holds all that is judged
        resolve.destination(&start, s.document, link, resolve.plain) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        if (dangerous(start.buffered())) return;
    }
    try resolve.destination(s.w, s.document, link, escapeHref);
}

const testing = std.testing;

fn renderInto(gpa: std.mem.Allocator, buffer: []u8, text: []const u8) !void {
    var w: Writer = .fixed(buffer);
    try render(gpa, &w, text, .{});
}

test "render frees everything at every failing allocation" {
    var buffer: [512]u8 = undefined;
    const text = "[a]: /a 't'\n[b]: /b\n\n# h\n\n> - [a] *x*\n>\n>   [b]\n\n| c |\n|---|\n| d |\n\n```zig\ncode\n```\n";
    try testing.checkAllAllocationFailures(testing.allocator, renderInto, .{ &buffer, text });
}

test "render says where either refusal met its limit, and what it wrote before one stays" {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var diagnostics: Limits.Diagnostics = .{};
    // The block pass's: nothing is written yet.
    try testing.expectError(error.TooDeep, render(testing.allocator, &w, "a\n>> b\n", .{ .parse = .{ .limits = .{ .depth = .literal(1) }, .diagnostics = &diagnostics } }));
    try testing.expectEqual(Limits.Diagnostics{ .offset = .fromRaw(3), .limit = .depth }, diagnostics);
    try testing.expectEqualStrings("", w.buffered());
    // The stream's: the second use of a definition of 2 bytes passes 3.
    try testing.expectError(error.ExpansionTooLarge, render(testing.allocator, &w, "[a] [a]\n\n[a]: /u\n", .{ .parse = .{ .limits = .{ .expansion = .fromRaw(3) }, .diagnostics = &diagnostics } }));
    try testing.expectEqual(Limits.Diagnostics{ .offset = .fromRaw(4), .limit = .expansion }, diagnostics);
    try testing.expectEqualStrings("<p><a href=\"/u\">a</a> ", w.buffered());
}

test "render's diagnostics are untouched where no limit is met, a write that fails included" {
    const before: Limits.Diagnostics = .{ .offset = .fromRaw(77), .limit = .blocks };
    var diagnostics = before;
    var buffer: [4]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try testing.expectError(error.WriteFailed, render(testing.allocator, &w, "abc\n", .{ .parse = .{ .diagnostics = &diagnostics } }));
    try testing.expectEqual(before, diagnostics);
}

fn expectRendered(want: []const u8, text: []const u8, options: RenderOptions) !void {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try render(testing.allocator, &out.writer, text, options);
    try testing.expectEqualStrings(want, out.written());
}

test "the tagfilter writes a disallowed tag as text where its name ends its line" {
    const unsafe: RenderOptions = .{ .html = .{ .unsafe = true } };
    try expectRendered("&lt;script\nsrc=\"x\">\n&lt;/script>\n", "<script\nsrc=\"x\">\n</script>\n", unsafe);
    try expectRendered("<p>a &lt;STYLE\nid=\"x\">b&lt;/style></p>\n", "a <STYLE\nid=\"x\">b</style>\n", unsafe);
    // A longer name is another tag.
    try expectRendered("<p>a <scripts\nid=\"x\"></p>\n", "a <scripts\nid=\"x\">\n", unsafe);
}

test "a task list item starts with a paragraph: a heading's brackets are its text" {
    try expectRendered("<ul>\n<li>\n<h1>[ ] plan</h1>\n</li>\n</ul>\n", "- # [ ] plan\n", .{});
    try expectRendered("<ul>\n<li><input disabled=\"\" type=\"checkbox\"> plan</li>\n</ul>\n", "- [ ] plan\n", .{});
}

test "a code block's language is one word, whatever spells the whitespace after it" {
    const zig = "<pre><code class=\"language-zig\">x\n</code></pre>\n";
    for ([_][]const u8{ "zig", "zig x", "zig&#32;x", "zig&Tab;x", "zig&NewLine;x", "zig&#xC;x", "zig\x0cx", "zig\x0bx", "&#32;zig x", "&#122;ig x" }) |info| {
        var text: [32]u8 = undefined;
        try expectRendered(zig, try std.mem.print(&text, "```{s}\nx\n```\n", .{info}), .{});
    }
    // An escape and any other reference are the word's.
    try expectRendered("<pre><code class=\"language-a\\&amp;*\u{a0}b\">x\n</code></pre>\n", "~~~ a\\\\&amp;\\*&nbsp;b c\nx\n~~~\n", .{});
    // One of whitespace alone names none.
    try expectRendered("<pre><code>x\n</code></pre>\n", "```&#32;&Tab;\nx\n```\n", .{});
}

test "a title over lines is its lines, without what their containers put before them" {
    try expectRendered("<blockquote>\n<p><a href=\"/u\" title=\"x\ny\">a</a></p>\n</blockquote>\n", "> [a](/u \"x\n> y\")\n", .{});
    try expectRendered("<ul>\n<li><img src=\"/u\" alt=\"a\" title=\"x\ny\" /></li>\n</ul>\n", "- ![a](/u \"x\n  y\")\n", .{});
    // A definition's, its escapes resolved.
    try expectRendered("<blockquote>\n<p><a href=\"/u\" title=\"x\n*y\">a</a></p>\n</blockquote>\n", "> [a]: /u 'x\n>   \\*y'\n>\n> [a]\n", .{});
    // Its last line empty, and in no container.
    try expectRendered("<blockquote>\n<p><a href=\"/u\" title=\"x\n\">a</a></p>\n</blockquote>\n", "> [a](/u \"x\n> \")\n", .{});
    try expectRendered("<p><a href=\"/u\" title=\"x\ny\">a</a></p>\n", "[a](/u \"x\r\n   y\")\r\n", .{});
}

test "text escapes as HTML's, a NUL and ill-formed UTF-8 as U+FFFD" {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try escape(&w, "a<b>&\"c\"\x00\xff\u{e9}");
    try testing.expectEqualStrings("a&lt;b&gt;&amp;&quot;c&quot;\u{FFFD}\u{FFFD}\u{e9}", w.buffered());
}

test "a URL percent-encodes what it may not hold" {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try escapeHref(&w, "foo%20b\u{e4} [x]&'");
    try testing.expectEqualStrings("foo%20b%C3%A4%20%5Bx%5D&amp;&#x27;", w.buffered());
    w = .fixed(&buffer);
    try escapeHref(&w, "\x00a\xe2\x82b\u{FFFD}\x01");
    try testing.expectEqualStrings("%EF%BF%BDa%EF%BF%BDb%EF%BF%BD%01", w.buffered());
}

test "U+0000 reads as U+FFFD wherever it is, as ill-formed UTF-8 does" {
    const replaced = "<p><a href=\"/u%EF%BF%BDx\">a</a></p>\n";
    // It ends no destination.
    try expectRendered(replaced, "[a](/u\x00x)\n", .{});
    try expectRendered(replaced, "[a](</u\x00x>)\n", .{});
    try expectRendered(replaced, "[a](/u\xffx)\n", .{});
    try expectRendered(replaced, "[a]\n\n[a]: /u\x00x\n", .{});
    try expectRendered("<p><a href=\"http://a/%EF%BF%BD\">http://a/\u{FFFD}</a></p>\n", "<http://a/\x00>\n", .{});
    // A label with one is the label with the other.
    try expectRendered("<p><a href=\"/u\">a\u{FFFD}</a></p>\n", "[a\x00]\n\n[A\u{FFFD}]: /u\n", .{});
    // Punctuation beside a delimiter, as U+FFFD is: this `*` opens nothing.
    try expectRendered("<p>a*\u{FFFD}b*</p>\n", "a*\x00b*\n", .{});
    // Raw HTML too.
    try expectRendered("<p><b title=\"\u{FFFD}\">\u{FFFD}</b></p>\n", "<b title=\"\x00\">\xff</b>\n", .{ .html = .{ .unsafe = true } });
    try expectRendered("<div>\u{FFFD}\n", "<div>\x00\n", .{ .parse = .{ .extensions = .commonmark }, .html = .{ .unsafe = true } });
}
