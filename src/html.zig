//! The HTML writer over events: CommonMark's reference output, as cmark
//! writes it. Safe by default: raw HTML is written as a comment saying it
//! was left out, and a link or image whose destination runs script
//! (`javascript:`, `vbscript:`, `file:`, or `data:` other than an image
//! type) gets an empty one. `unsafe` writes both as they are.
//!
//! What `unsafe` writes as it is can be written as text instead, and each
//! block can say where in the text it is.
//!
//! `render` is a text to its HTML, `write` a document's events to theirs, and
//! `Page` an event at a time, so that a caller changes what is written on the
//! way.
const std = @import("std");
const aegis = @import("aegis");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Span = @import("Span.zig");
const Limits = @import("Limits.zig");
const resolve = @import("resolve.zig");
const Attributes = @import("Attributes.zig");
const chars = @import("scan/chars.zig");

const Writer = std.Io.Writer;

pub const Options = struct {
    unsafe: bool = false,
    /// What the safe page writes for raw HTML: a comment saying it was left
    /// out, or the HTML itself as text, for its reader to see.
    raw_html: enum { omitted, escaped } = .omitted,
    /// Each block's tag says where its text is, as cmark's does:
    /// `data-sourcepos="1:1-3:12"`, its first line and column and its last,
    /// from 1, a column in bytes.
    source_positions: bool = false,
    /// How a soft line break is written.
    soft_break: enum { newline, space, br } = .newline,
    /// What starts every id the page writes for the text's own elements, as
    /// GitHub starts them. The text's author chooses what follows it, so it keeps
    /// those ids apart from the ids and the script names of the page around
    /// them, and two texts on one page apart where each has its own. With
    /// `Extensions.heading_ids` a link to `#name` is written to the id with
    /// it, whatever `name` is: an id in raw HTML, which `unsafe` writes as it is,
    /// is led to only where this is empty. Empty for a text that is trusted,
    /// whose links from elsewhere name its headings as they are.
    id_prefix: []const u8 = "user-content-",
    /// What starts every class the text chooses, a heading's attributes' and a
    /// fenced div's: with it the text takes no style and no script of the page
    /// around it. Empty for a text that is trusted.
    class_prefix: []const u8 = "user-content-",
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

/// Writes `events` as HTML: each given to a `Page` as it is.
pub fn write(w: *Writer, events: *Events, options: Options) Error!void {
    var page: Page = .init(w, events, options);
    while (try events.next()) |e| try page.event(e);
    try page.finish();
}

/// An attribute of a tag. Its value is escaped; its name, the caller's own
/// and never the text's, is letters, digits, `-`, `_` and `:`, checked in
/// every build.
pub const Attribute = struct { name: []const u8, value: []const u8 };

/// What the caller says of a node's opening tag, beside what its event does
/// (`Page.enter`). Every value is escaped as the text's are.
pub const Tag = struct {
    /// The tag's `id`, in place of any the page would write, and with no
    /// `Options.id_prefix` before it.
    id: ?[]const u8 = null,
    /// A link's or an image's destination, in place of its own: the URL it
    /// means. The safe page leaves it out where it runs script, as it does
    /// one the text wrote.
    destination: ?[]const u8 = null,
    /// A link's or an image's title, in place of its own. Empty for none.
    title: ?[]const u8 = null,
    /// More attributes, after those the page writes. Of two with one name a
    /// browser reads the first.
    attributes: []const Attribute = &.{},
};

/// How deep the writer tracks containers: the deepest nesting a
/// document's limits allow.
const most_depth = 1024;

/// A page being written, an event at a time. The caller's loop stands
/// between the events and the page, and what it gives the page is what is
/// written:
///
/// - `event` writes an event as `write` does. One left out is not written; one
///   changed (a heading's level, a list's start) is written as changed, its
///   enter and its exit alike.
/// - `enter` writes an enter event with more on its tag, or with another
///   destination.
/// - `text` and `html` write what the caller made, in place of events or
///   between them.
///
/// ```zig
/// var page: datapad.html.Page = .init(w, &events, .{});
/// while (try events.next()) |e| try page.event(e);
/// try page.finish();
/// ```
///
/// A node's enter and exit are both given or both left out: the page checks
/// it, in every build, where its nesting depends on it. What a container left
/// out held is written as its parent's own. An event is given before `next`
/// leaves the leaf it is in, since a link's title is read there.
pub const Page = struct {
    w: *Writer,
    /// The stream the events come from: it holds what they do not.
    events: *const Events,
    options: Options,
    /// Whether anything was written, and whether it ended a line.
    started: bool = false,
    at_line_start: bool = true,
    containers: [most_depth]Container = undefined,
    depth: usize = 0,
    /// Inside an image: its alt text is plain, and nested images count.
    plain: usize = 0,
    /// The outermost image's tag, which its exit ends.
    image: Tag = .{},
    /// A code span, math or raw HTML whose pieces are being joined: its span.
    joining: ?Span = null,
    joined: Joined = .html,
    in_code_block: bool = false,
    in_html_block: bool = false,
    in_front_matter: bool = false,
    /// The section the footnotes are in was opened.
    in_footnotes: bool = false,
    /// A footnote's paragraph whose `</p>` is held back: the links back to the
    /// text go in it where it is the footnote's last block.
    held: bool = false,
    /// In a GFM table: its head, whether its body was opened, a cell.
    in_head: bool = false,
    in_body: bool = false,
    in_cell: bool = false,

    /// What is open, as far as what it holds is written by it.
    pub const Container = enum(u8) { quote, list, tight_list, item, footnote, definition, tight_definition, div };

    /// What the pieces being joined are of.
    pub const Joined = enum { code, math, html };

    /// A page of `events`, written to `w`. Nothing is written yet.
    pub fn init(w: *Writer, events: *const Events, options: Options) Page {
        return .{ .w = w, .events = events, .options = options };
    }

    /// Writes `e`.
    pub fn event(page: *Page, e: Events.Event) Writer.Error!void {
        return page.give(e, &.{});
    }

    /// Writes `e`, an enter event, its tag as `tag` says. A node written with
    /// no tag takes nothing from it: a tight list item's paragraph, an HTML
    /// block, a node in an image's alternative text. A code block's is its
    /// `<pre>`. An image's `tag` is kept until its exit is written, so what it
    /// points at stays as it is until then.
    pub fn enter(page: *Page, e: Events.Event, tag: Tag) Writer.Error!void {
        aegis.assert.invariant(e.kind == .enter, "a tag is an enter event's");
        return page.give(e, &tag);
    }

    /// Writes `bytes` as text, escaped, where the page is: in a paragraph, a
    /// code block, an image's alternative text.
    pub fn text(page: *Page, bytes: []const u8) Writer.Error!void {
        try page.release();
        try page.endJoin();
        try page.escaped(bytes);
    }

    /// Writes `bytes` as they are, HTML the caller made or trusts: nothing in
    /// it is checked, escaped or left out. In an image's alternative text,
    /// which holds none, it is written as text.
    pub fn html(page: *Page, bytes: []const u8) Writer.Error!void {
        try page.release();
        try page.endJoin();
        if (page.plain != 0) return page.escaped(bytes);
        try page.put(bytes);
    }

    /// Ends the page, once every event is given: the footnotes' section is
    /// closed. It does not flush `w`.
    pub fn finish(page: *Page) Writer.Error!void {
        try page.release();
        try page.endJoin();
        if (!page.in_footnotes) return;
        page.in_footnotes = false;
        try page.cr();
        try page.put("</ol>\n</section>\n");
    }

    /// Writes the end of a footnote's paragraph that is not its last block.
    fn release(page: *Page) Writer.Error!void {
        if (!page.held) return;
        page.held = false;
        try page.put("</p>\n");
    }

    fn put(page: *Page, bytes: []const u8) Writer.Error!void {
        if (bytes.len == 0) return;
        try page.w.writeAll(bytes);
        page.started = true;
        page.at_line_start = bytes[bytes.len - 1] == '\n';
    }

    /// A line ending unless one was just written.
    fn cr(page: *Page) Writer.Error!void {
        if (page.started and !page.at_line_start) try page.put("\n");
    }

    /// Raw HTML as it is, U+0000 and ill-formed UTF-8 as U+FFFD, but with
    /// GFM's tagfilter the `<` of a disallowed tag written as `&lt;`.
    fn raw(page: *Page, bytes: []const u8) Writer.Error!void {
        if (bytes.len == 0) return;
        var run: usize = 0;
        if (page.events.document.extensions.tagfilter) for (bytes, 0..) |c, at| {
            if (c != '<' or !disallowed(bytes[at..])) continue;
            try page.rawRun(bytes[run..at]);
            try page.w.writeAll("&lt;");
            run = at + 1;
        };
        try page.rawRun(bytes[run..]);
        page.started = true;
        page.at_line_start = bytes[bytes.len - 1] == '\n';
    }

    fn rawRun(page: *Page, bytes: []const u8) Writer.Error!void {
        if (page.in_cell) try resolve.pipes(page.w, bytes, resolve.plain) else try resolve.plain(page.w, bytes);
    }

    /// A code span's, math's or raw HTML's bytes as text: in a table's cell, each
    /// `\|` a pipe.
    fn piece(page: *Page, bytes: []const u8) Writer.Error!void {
        if (!page.in_cell) return page.escaped(bytes);
        try resolve.pipes(page.w, bytes, escape);
        page.started = true;
        page.at_line_start = false;
    }

    fn escaped(page: *Page, bytes: []const u8) Writer.Error!void {
        try escape(page.w, bytes);
        if (bytes.len != 0) {
            page.started = true;
            page.at_line_start = false;
        }
    }

    fn endJoin(page: *Page) Writer.Error!void {
        if (page.joining == null) return;
        if (page.plain == 0) switch (page.joined) {
            .code => try page.put("</code>"),
            .math => try page.put("</span>"),
            .html => {},
        };
        page.joining = null;
    }

    fn push(page: *Page, c: Container) void {
        aegis.assert.invariant(page.depth < most_depth, "containers nest no deeper than the depth limit allows");
        page.containers[page.depth] = c;
        page.depth += 1;
    }

    fn pop(page: *Page) void {
        aegis.assert.invariant(page.depth != 0, "a container's exit is given after its enter");
        page.depth -= 1;
    }

    fn inFootnote(page: *const Page) bool {
        return page.depth != 0 and page.containers[page.depth - 1] == .footnote;
    }

    /// Whether a paragraph here is in an item of a tight list, or in a tight
    /// definition.
    fn inTightItem(page: *const Page) bool {
        if (page.depth != 0 and page.containers[page.depth - 1] == .tight_definition) return true;
        return page.depth >= 2 and page.containers[page.depth - 1] == .item and page.containers[page.depth - 2] == .tight_list;
    }

    fn give(page: *Page, e: Events.Event, tag: *const Tag) Writer.Error!void {
        if (e.kind != .exit or e.kind.exit != .footnote) try page.release();
        // Front matter is the page's data, not its text: the writer leaves it out.
        if (page.in_front_matter or (e.kind == .enter and e.kind.enter == .front_matter)) {
            page.in_front_matter = !(e.kind == .exit and e.kind.exit == .front_matter);
            return;
        }
        const source = page.events.document.text();
        const piece_of_joined = switch (e.kind) {
            .code, .math, .html => page.joining != null and std.meta.eql(page.joining.?, e.span),
            else => false,
        };
        if (!piece_of_joined) try page.endJoin();
        switch (e.kind) {
            .enter => |n| try page.open(e.span, n, tag),
            .exit => |n| try page.close(n),
            .text => {
                try page.escaped(e.span.of(source));
                if (page.in_code_block) try page.put("\n");
            },
            .spaces => |n| {
                if (page.in_html_block and !page.options.unsafe and page.options.raw_html == .omitted) return;
                try page.w.splatByteAll(' ', n);
                page.started = true;
                page.at_line_start = false;
            },
            .escape => try page.escaped(e.span.of(source)[1..2]),
            .reference => |r| {
                var buffer: [8]u8 = undefined;
                try page.escaped(resolve.referred(r, &buffer));
            },
            .emoji => |emoji| try page.escaped(emoji.text()),
            .code => |part| {
                if (piece_of_joined) {
                    try page.escaped(" ");
                } else {
                    if (page.plain == 0) try page.put("<code>");
                    page.joining = e.span;
                    page.joined = .code;
                }
                try page.piece(part.of(source));
            },
            // The TeX as it is written, for what the page has to set it.
            .math => |m| {
                if (piece_of_joined) {
                    try page.escaped("\n");
                } else {
                    if (page.plain == 0) try page.put(if (m.display) "<span class=\"math math-display\">" else "<span class=\"math math-inline\">");
                    page.joining = e.span;
                    page.joined = .math;
                }
                try page.piece(m.content.of(source));
            },
            .html => |part| {
                if (page.in_html_block) {
                    if (page.options.unsafe) {
                        try page.raw(part.of(source));
                        try page.put("\n");
                    } else if (page.options.raw_html == .escaped) {
                        try page.escaped(part.of(source));
                        try page.put("\n");
                    }
                    return;
                }
                if (page.plain != 0 or (!page.options.unsafe and page.options.raw_html == .escaped)) {
                    if (piece_of_joined) try page.escaped("\n");
                    try page.piece(part.of(source));
                } else if (page.options.unsafe) {
                    if (piece_of_joined) try page.put("\n");
                    try page.raw(part.of(source));
                } else if (!piece_of_joined) try page.put("<!-- raw HTML omitted -->");
                page.joining = e.span;
                page.joined = .html;
            },
            .footnote_reference => |f| if (page.plain == 0) {
                var buffer: [name_room]u8 = undefined;
                try page.put("<sup class=\"footnote-ref\"><a");
                try page.fragment(footnoteName(&buffer, f.number, 0));
                if (f.use != 0) try page.ownId(footnoteName(&buffer, f.number, f.use));
                try page.put(" data-footnote-ref>");
                try page.w.print("{d}", .{f.number});
                try page.put("</a></sup>");
            },
            .soft_break => if (page.plain != 0) try page.escaped(" ") else switch (page.options.soft_break) {
                .newline => try page.put("\n"),
                .space => try page.put(" "),
                .br => try page.put("<br />\n"),
            },
            .hard_break => if (page.plain != 0) try page.escaped(" ") else try page.put("<br />\n"),
            .rule => {
                try page.cr();
                try page.put("<hr");
                try page.position(e.span);
                try page.put(" />\n");
            },
            // A task list item's marker, as GFM's spec writes it.
            .task => |done| if (page.plain == 0) try page.put(if (done) "<input checked=\"\" disabled=\"\" type=\"checkbox\"> " else "<input disabled=\"\" type=\"checkbox\"> "),
        }
    }

    /// Writes where a block of `span` is, in its tag, where the options ask.
    fn position(page: *Page, span: Span) Writer.Error!void {
        if (!page.options.source_positions) return;
        const document = page.events.document;
        const from = document.lineOf(span.start);
        // The last byte, not the one past it: before the start where it has none.
        const to = document.lineOf(span.end);
        try page.w.print(" data-sourcepos=\"{d}:{d}-{d}:{d}\"", .{ from.line, from.column, to.line, to.column - 1 });
    }

    /// Writes the classes and the pairs of `attributes_text`, attributes in
    /// braces, each class with the page's prefix. A pair's name is the text's
    /// to choose, `onclick` or `style`, so the safe page leaves the pairs out.
    /// `name` is a class before them.
    fn own(page: *Page, name: []const u8, attributes_text: []const u8) Writer.Error!void {
        var any = false;
        if (name.len != 0) {
            try page.put(" class=\"");
            try escape(page.w, page.options.class_prefix);
            try unescaped(page.w, name);
            any = true;
        }
        var list: Attributes = .of(attributes_text);
        while (list.next()) |a| switch (a) {
            .class => |class| {
                try page.put(if (any) " " else " class=\"");
                try escape(page.w, page.options.class_prefix);
                try escape(page.w, class);
                any = true;
            },
            .id, .pair => {},
        };
        if (any) try page.put("\"");
        if (!page.options.unsafe) return;
        list = .of(attributes_text);
        while (list.next()) |a| switch (a) {
            .pair => |pair| try page.attribute(pair.name, pair.value),
            .id, .class => {},
        };
    }

    /// Writes the `id` of one of the text's elements: the page's prefix, then
    /// `name`.
    fn ownId(page: *Page, name: []const u8) Writer.Error!void {
        try page.put(" id=\"");
        try escape(page.w, page.options.id_prefix);
        try escape(page.w, name);
        try page.put("\"");
    }

    /// Writes the `href` that leads to the element `ownId` names `name`.
    fn fragment(page: *Page, name: []const u8) Writer.Error!void {
        try page.put(" href=\"#");
        try escapeHref(page.w, page.options.id_prefix);
        try escapeHref(page.w, name);
        try page.put("\"");
    }

    /// Writes a link from footnote `number` to each place that named it, as
    /// cmark-gfm does. Whether there is one.
    fn backReferences(page: *Page, number: u32) Writer.Error!bool {
        const uses = page.events.footnoteUses(number);
        var use: u32 = 0;
        while (use < uses) {
            use += 1;
            var buffer: [name_room]u8 = undefined;
            var place: [name_room]u8 = undefined;
            const at = (if (use == 1) std.mem.print(&place, "{d}", .{number}) else std.mem.print(&place, "{d}-{d}", .{ number, use })) catch aegis.assert.never("two numbers fit a name's room");
            try page.put(if (use == 1) "<a" else " <a");
            try page.fragment(footnoteName(&buffer, number, use));
            try page.w.print(" class=\"footnote-backref\" data-footnote-backref data-footnote-backref-idx=\"{s}\" aria-label=\"Back to reference {s}\">\u{21A9}", .{ at, at });
            if (use != 1) try page.w.print("<sup class=\"footnote-ref\">{d}</sup>", .{use});
            try page.put("</a>");
        }
        return uses != 0;
    }

    /// Writes the caller's `id` and attributes, in a tag not ended yet.
    fn attributes(page: *Page, tag: *const Tag) Writer.Error!void {
        if (tag.id) |id| try page.attribute("id", id);
        for (tag.attributes) |a| {
            aegis.assert.invariant(isAttributeName(a.name), "an attribute's name is letters, digits, `-`, `_` and `:`");
            try page.attribute(a.name, a.value);
        }
    }

    fn attribute(page: *Page, name: []const u8, value: []const u8) Writer.Error!void {
        try page.put(" ");
        try page.put(name);
        try page.put("=\"");
        try escape(page.w, value);
        try page.put("\"");
    }

    /// Writes an opening tag that says nothing of its own: `start`, up to its
    /// name, then what `tag` says, then `end`, from its `>`.
    fn openTag(page: *Page, start: []const u8, tag: *const Tag, end: []const u8) Writer.Error!void {
        try page.put(start);
        try page.attributes(tag);
        try page.put(end);
    }

    /// `openTag` for a block, which says where it is.
    fn openBlock(page: *Page, start: []const u8, span: Span, tag: *const Tag, end: []const u8) Writer.Error!void {
        try page.put(start);
        try page.position(span);
        try page.openTag("", tag, end);
    }

    fn open(page: *Page, span: Span, n: Events.Node, tag: *const Tag) Writer.Error!void {
        if (page.plain != 0) {
            // Inside an image's alt text only text counts.
            if (n == .image) page.plain += 1;
            return;
        }
        switch (n) {
            .block_quote => {
                try page.cr();
                try page.openBlock("<blockquote", span, tag, ">\n");
                page.push(.quote);
            },
            .alert => |a| {
                try page.cr();
                try page.put("<div class=\"markdown-alert markdown-alert-");
                try page.put(@tagName(a.kind));
                try page.openBlock("\"", span, tag, ">\n<p class=\"markdown-alert-title\">");
                try page.put(switch (a.kind) {
                    .note => "Note",
                    .tip => "Tip",
                    .important => "Important",
                    .warning => "Warning",
                    .caution => "Caution",
                });
                try page.put("</p>\n");
                page.push(.quote);
            },
            .list => |l| {
                try page.cr();
                try page.put(if (l.ordered) "<ol" else "<ul");
                if (l.ordered and l.start != 1) try page.w.print(" start=\"{d}\"", .{l.start});
                try page.openBlock("", span, tag, ">\n");
                page.push(if (l.tight) .tight_list else .list);
            },
            .item => {
                try page.cr();
                try page.openBlock("<li", span, tag, ">");
                page.push(.item);
            },
            .footnote => |f| {
                try page.cr();
                if (!page.in_footnotes) try page.put("<section class=\"footnotes\" data-footnotes>\n<ol>\n");
                page.in_footnotes = true;
                var buffer: [name_room]u8 = undefined;
                try page.put("<li");
                if (tag.id == null) try page.ownId(footnoteName(&buffer, f.number, 0));
                try page.openBlock("", span, tag, ">\n");
                page.push(.footnote);
            },
            .paragraph => if (!page.inTightItem()) {
                try page.cr();
                try page.openBlock("<p", span, tag, ">");
            },
            .definition_list => {
                try page.cr();
                try page.openBlock("<dl", span, tag, ">\n");
            },
            .definition_term => try page.openBlock("<dt", span, tag, ">"),
            .definition => |d| {
                try page.openBlock("<dd", span, tag, ">");
                page.push(if (d.tight) .tight_definition else .definition);
            },
            .div => |d| {
                try page.cr();
                try page.put("<div");
                const info = d.info.of(page.events.document.text());
                const braced = if (Attributes.find(info)) |at| at == 0 else false;
                try page.own(if (braced) "" else resolve.firstWord(info), if (braced) info else "");
                try page.openBlock("", span, tag, ">\n");
                page.push(.div);
            },
            .heading => |h| {
                try page.cr();
                try page.w.print("<h{d}", .{h.level.widen(u8)});
                if (tag.id == null) if (page.events.headingId()) |id| try page.ownId(id);
                try page.own("", h.attributes.of(page.events.document.text()));
                try page.openBlock("", span, tag, ">");
            },
            .code_block => |c| {
                try page.cr();
                try page.openBlock("<pre", span, tag, "><code");
                const language = resolve.firstWord(c.info.of(page.events.document.text()));
                if (language.len != 0) {
                    try page.put(" class=\"language-");
                    try unescaped(page.w, language);
                    try page.put("\"");
                }
                try page.put(">");
                page.in_code_block = true;
            },
            .html_block => {
                try page.cr();
                if (!page.options.unsafe and page.options.raw_html == .omitted) try page.put("<!-- raw HTML omitted -->");
                page.in_html_block = true;
            },
            .front_matter => {},
            .emphasis => try page.openTag("<em", tag, ">"),
            .strong => try page.openTag("<strong", tag, ">"),
            .strikethrough => try page.openTag("<del", tag, ">"),
            .superscript => try page.openTag("<sup", tag, ">"),
            .subscript => try page.openTag("<sub", tag, ">"),
            .highlight => try page.openTag("<mark", tag, ">"),
            .insert => try page.openTag("<ins", tag, ">"),
            .table, .table_head, .table_row, .table_cell => try page.openTable(span, n, tag),
            .link => |l| {
                try page.put("<a href=\"");
                const extensions = page.events.document.extensions;
                const own_place = if (tag.destination == null and (extensions.heading_ids or extensions.heading_attributes)) resolve.fragment(page.events.document, l) else null;
                if (own_place) |rest| {
                    try page.put("#");
                    try escapeHref(page.w, page.options.id_prefix);
                    try resolve.destination(page.w, page.events.document, rest, escapeHref);
                } else try page.destination(l, tag);
                try page.put("\"");
                try page.title(l, tag);
                try page.openTag("", tag, ">");
            },
            .image => |l| {
                try page.put("<img src=\"");
                try page.destination(l, tag);
                try page.put("\" alt=\"");
                page.image = tag.*;
                page.plain = 1;
            },
        }
    }

    /// Opens a table or a part of one.
    fn openTable(page: *Page, span: Span, n: Events.Node, tag: *const Tag) Writer.Error!void {
        switch (n) {
            .table => {
                try page.cr();
                try page.openBlock("<table", span, tag, ">\n");
                page.in_body = false;
            },
            .table_head => {
                try page.openBlock("<thead", span, tag, ">\n");
                page.in_head = true;
            },
            .table_row => {
                if (!page.in_head and !page.in_body) {
                    try page.put("<tbody>\n");
                    page.in_body = true;
                }
                try page.openBlock("<tr", span, tag, ">\n");
            },
            .table_cell => |a| {
                try page.put(if (page.in_head) "<th" else "<td");
                try page.put(switch (a) {
                    .none => "",
                    .left => " align=\"left\"",
                    .center => " align=\"center\"",
                    .right => " align=\"right\"",
                });
                try page.openBlock("", span, tag, ">");
                page.in_cell = true;
            },
            else => aegis.assert.never("a table's part is one of these"),
        }
    }

    fn close(page: *Page, n: Events.Node) Writer.Error!void {
        if (page.plain != 0) {
            if (n != .image) return;
            page.plain -= 1;
            if (page.plain != 0) return;
            try page.put("\"");
            try page.title(n.image, &page.image);
            try page.openTag("", &page.image, " />");
            page.image = .{};
            return;
        }
        switch (n) {
            .block_quote => {
                page.pop();
                try page.cr();
                try page.put("</blockquote>\n");
            },
            .alert => {
                page.pop();
                try page.cr();
                try page.put("</div>\n");
            },
            .list => |l| {
                page.pop();
                try page.cr();
                try page.put(if (l.ordered) "</ol>\n" else "</ul>\n");
            },
            .item => {
                page.pop();
                try page.put("</li>\n");
            },
            .footnote => |f| {
                page.pop();
                if (page.held) {
                    if (page.events.footnoteUses(f.number) != 0) try page.put(" ");
                    _ = try page.backReferences(f.number);
                    try page.release();
                } else {
                    try page.cr();
                    if (try page.backReferences(f.number)) try page.put("\n");
                }
                try page.put("</li>\n");
            },
            .paragraph => if (page.inFootnote()) {
                page.held = true;
            } else if (!page.inTightItem()) try page.put("</p>\n"),
            .heading => |h| {
                try page.w.print("</h{d}", .{h.level.widen(u8)});
                try page.put(">\n");
            },
            .code_block => {
                page.in_code_block = false;
                try page.put("</code></pre>\n");
            },
            .html_block => {
                page.in_html_block = false;
                try page.cr();
            },
            .front_matter => {},
            .emphasis => try page.put("</em>"),
            .strong => try page.put("</strong>"),
            .strikethrough => try page.put("</del>"),
            .superscript => try page.put("</sup>"),
            .subscript => try page.put("</sub>"),
            .highlight => try page.put("</mark>"),
            .insert => try page.put("</ins>"),
            .definition_list => try page.put("</dl>\n"),
            .definition_term => try page.put("</dt>\n"),
            .definition => {
                page.pop();
                try page.put("</dd>\n");
            },
            .div => {
                page.pop();
                try page.cr();
                try page.put("</div>\n");
            },
            .table => {
                if (page.in_body) try page.put("</tbody>\n");
                try page.put("</table>\n");
            },
            .table_head => {
                try page.put("</thead>\n");
                page.in_head = false;
            },
            .table_row => try page.put("</tr>\n"),
            .table_cell => {
                try page.put(if (page.in_head) "</th>\n" else "</td>\n");
                page.in_cell = false;
            },
            .link => try page.put("</a>"),
            .image => aegis.assert.never("an image's exit is given after its enter"),
        }
    }

    /// Writes the title attribute of `link`, where it has a title: the title it means, escaped for
    /// HTML, or the caller's.
    fn title(page: *Page, link: Events.Link, tag: *const Tag) Writer.Error!void {
        if (tag.title) |given| {
            if (given.len != 0) try page.attribute("title", given);
            return;
        }
        if (page.events.target(link)) |target| {
            if (target.title.len != 0) try page.attribute("title", target.title);
            return;
        }
        const written = page.events.title(link) orelse return;
        try page.put(" title=\"");
        try resolve.title(page.w, page.events.document, written, escape);
        try page.put("\"");
    }

    /// Writes `link`'s destination for an `href` or a `src`: the one way there, for every kind of
    /// link and image but a link to a `#` of the page itself, and for the caller's in its place. The safe page judges the URL as it is
    /// written, resolved by the same `resolve`, never the text that spells it. What a browser
    /// drops from a URL before it reads the scheme (controls and spaces before it, tabs and line
    /// endings in it) is percent-encoded, so it stays, and the URL has no scheme.
    fn destination(page: *Page, link: Events.Link, tag: *const Tag) Writer.Error!void {
        const document = page.events.document;
        const resolved = if (page.events.target(link)) |target| target.destination else null;
        if (tag.destination orelse resolved) |given| {
            if (page.options.unsafe or !dangerous(given)) try escapeHref(page.w, given);
            return;
        }
        if (!page.options.unsafe) {
            var buffer: [judged]u8 = undefined;
            var start: Writer = .fixed(&buffer);
            const is_whole = if (resolve.destination(&start, document, link, resolve.plain)) |_| true else |err| switch (err) {
                error.WriteFailed => false,
            };
            aegis.assert.invariant(is_whole or start.buffered().len == judged, "a destination is cut only past what is judged");
            if (dangerous(start.buffered())) return;
        }
        try resolve.destination(page.w, document, link, escapeHref);
    }
};

/// The bytes `footnoteName` writes at most.
const name_room = "fnref:4294967295:4294967295".len;

/// The name of footnote `number`, or of its reference `use` where that is not
/// 0. It is made of numbers, never of the label, and has a colon, which no
/// heading's id does: no text spells one.
fn footnoteName(buffer: *[name_room]u8, number: u32, use: u32) []const u8 {
    return switch (use) {
        0 => std.mem.print(buffer, "fn:{d}", .{number}),
        1 => std.mem.print(buffer, "fnref:{d}", .{number}),
        else => std.mem.print(buffer, "fnref:{d}:{d}", .{ number, use }),
    } catch aegis.assert.never("a name's room holds two numbers");
}

fn isAttributeName(name: []const u8) bool {
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', ':' => {},
        else => return false,
    };
    return name.len != 0;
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

/// The bytes an info string means, its backslash escapes and character references resolved,
/// escaped for HTML.
fn unescaped(w: *Writer, bytes: []const u8) Writer.Error!void {
    try resolve.bytes(w, bytes, .other, escape);
}

/// A destination as `Events.writeDestination` writes it (unescaped, its references decoded:
/// the URL it means), escaped for HTML. Any URL is written, one `write` leaves out by default
/// too: a page of text it does not trust judges the URL of `Events.writeDestination` first. A
/// link the caller's `Resolver` resolved has none here: `Events.target` has it.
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

const testing = std.testing;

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
