//! The Markdown writer over events: a document's events as CommonMark that
//! reads as they do, under the extensions the document was parsed with. What
//! the text writes is kept as it writes it (a link's kind, an emphasis's
//! character, an escape); how the blocks are laid out is the writer's: a blank
//! line between two blocks, a space after a marker, `===` or `---` under a
//! heading that was underlined, code between fences, the link definitions at
//! the end. What the events leave out is not written: a footnote nothing names.
//!
//! HTML the text never ends (`<!--` and no `-->`) takes in all that is written
//! after it. The link definitions are before it then; footnotes, whose events
//! come last, are lost to it. A definition list's definition that held nothing
//! but link definitions has no Markdown without them: it is written as text. A
//! list that only a footnote in its one item made loose is written tight, and
//! two definition lists that only a footnote was between are one; an alert that
//! held nothing but a footnote nothing names is a quote. HTML after a list, and
//! first in a definition a footnote was in, loses the spaces before its first
//! line.
//!
//! Each line says again what it is nested in: a text nested deep grows by as
//! much a line, which `Limits.depth` bounds.
//!
//! `write` is a document's events, and `Page` an event at a time, so that a
//! caller changes what is written on the way.
const std = @import("std");
const aegis = @import("aegis");
const Document = @import("Document.zig");
const Events = @import("Events.zig");
const Span = @import("Span.zig");
const blocks = @import("block.zig");
const leaves = blocks.leaves;
const chars = @import("scan/chars.zig");

const Writer = std.Io.Writer;

pub const Error = Writer.Error || error{ExpansionTooLarge};

/// Writes `events` as Markdown: each given to a `Page` as it is.
pub fn write(w: *Writer, events: *Events) Error!void {
    var page: Page = .init(w, events);
    while (try events.next()) |e| try page.event(e);
    try page.finish();
}

/// How deep the writer tracks containers: the deepest nesting a document's
/// limits allow, and the document.
const most_depth = 1024 + 1;

/// What is open, and what of it the next block and the next line need.
const Container = struct {
    kind: Kind,
    /// The columns its content's later lines are indented by.
    width: u32 = 0,
    /// No blank line goes between its blocks.
    tight: bool = false,
    /// Its marker is written, or it has none.
    opened: bool = true,
    /// A block in it was begun.
    begun: bool = false,
    /// A list: how its items are marked, an ordered one's next number.
    ordered: bool = false,
    marker: u8 = 0,
    number: u32 = 0,
    /// The marker of the list that is its last block: one after it takes
    /// another, or the two would be one.
    last_list: u8 = 0,
    /// A footnote's label.
    label: Span = .init(0, 0),
    /// A list: a blank line that makes it loose is written.
    spaced: bool = false,
    /// Its last block is a list, of items or of definitions: what is indented
    /// after it is in it.
    lists: bool = false,
    /// Its last block is a paragraph.
    paragraph: bool = false,
    /// An alert: the block written in it is its first, on the line under its
    /// marker, which without it would be a heading's text or a table's head.
    marked: bool = false,
    /// A list right after a paragraph, no item of it written yet.
    hugs: bool = false,
    /// Its last block is HTML that nothing but its own end ends: a blank line
    /// would be the HTML's.
    unended: bool = false,

    const Kind = enum { document, quote, list, item, footnote, definition_list, definition, div };
};

/// Markdown being written, an event at a time. The caller's loop stands
/// between the events and the page: an event left out is not written, one
/// changed (a heading's level, a list's start) is written as changed, its enter
/// and its exit alike, and `text` writes what the caller made. A node's enter
/// and exit are both given or both left out. An event is given before `next`
/// leaves the leaf it is in.
pub const Page = struct {
    w: *Writer,
    /// The stream the events come from: it holds what they do not.
    events: *const Events,
    containers: [most_depth]Container = undefined,
    depth: usize = 1,
    /// Where the line being written is: its start, before what its containers
    /// put there, or in it.
    line: enum { block, continued, within } = .block,
    /// A code span, math or raw HTML of several pieces, written whole with the
    /// first: its span.
    whole: ?Span = null,
    leaf: Leaf = .inlines,
    /// Something is written: the first line may start front matter.
    started: bool = false,
    /// The spaces the HTML's first line starts with are left out.
    trimmed: bool = false,
    /// The heading open is written on one line.
    one_line: bool = false,
    /// The fence of the code block open.
    fence: u8 = 0,
    fence_len: usize = 0,
    /// The link definitions are still to be written, and go first.
    definitions: enum { first, last, written } = .last,
    /// A link definition that can stand before any text, or null.
    spare: ?Document.Reference = null,
    /// `spare` is written: another of its label is none, whatever it says.
    spared: bool = false,
    /// The bytes of the text read ahead of what is written.
    work: u64 = 0,

    /// What the open leaf's events are.
    const Leaf = enum { inlines, code, html, front_matter };

    /// A page of `events`, written to `w`. Nothing is written yet.
    pub fn init(w: *Writer, events: *const Events) Page {
        var page: Page = .{ .w = w, .events = events };
        page.containers[0] = .{ .kind = .document };
        for (events.document.definitions()) |d| if (!page.isNote(d)) {
            page.spare = d;
            break;
        };
        const all = events.document.blocks();
        if (all.len != 0 and all[all.len - 1].kind == .html_block and unendedHtml(events.document, all[all.len - 1])) page.definitions = .first;
        return page;
    }

    /// Writes `bytes` as text of the paragraph, heading or cell the page is in,
    /// every character a construct could start with escaped, and a line ending
    /// a space. A space that a line would lose, or a block start with, is
    /// written as a reference.
    pub fn text(page: *Page, bytes: []const u8) Writer.Error!void {
        if (bytes.len == 0) return;
        // One before the first byte: the line's start, or spaces this may be more of.
        var blank_before = page.line != .within or std.mem.findNone(u8, bytes, " \t\r\n") == null;
        try page.lead("");
        for (bytes, 0..) |c, i| {
            switch (c) {
                ' ', '\t', '\n', '\r' => {
                    if (blank_before) try page.w.writeAll(if (c == '\t') "&#9;" else "&#32;") else try page.w.writeByte(if (c == '\t') '\t' else ' ');
                    blank_before = true;
                    continue;
                },
                '.' => {
                    if (i == 0 or std.ascii.isDigit(bytes[i - 1]) or bytes[i - 1] == 'w' or bytes[i - 1] == '.') try page.w.writeByte('\\');
                    try page.w.writeByte('.');
                },
                '\\', '`', '*', '_', '[', ']', '<', '>', '&', '!', '#', '+', '-', '=', '|', '~', '^', '$', ':', '"', '\'', '@', '{', ')' => try page.w.writeAll(&.{ '\\', c }),
                else => try page.w.writeByte(c),
            }
            blank_before = false;
        }
    }

    /// Ends the page, once every event is given: the link definitions follow.
    /// It does not flush `w`.
    pub fn finish(page: *Page) Writer.Error!void {
        aegis.assert.invariant(page.depth == 1, "a page ends once every container's exit is given");
        if (page.definitions != .written) try page.define();
    }

    /// Writes the link definitions: of each label the first, which is the one
    /// links lead by.
    fn define(page: *Page) Writer.Error!void {
        page.definitions = .written;
        const document = page.events.document;
        const all = document.definitions();
        if (all.len == 0) return;
        try page.begin();
        for ([_]bool{ false, true }) |notes| for (all) |d| {
            const named = document.find(document.keyOf(d)).?; // its own label is defined
            if (named.key.start == d.key.start and page.isNote(d) == notes) try page.definition(d, true);
        };
    }

    /// Whether `d` would be a footnote's definition at the start of a line. It
    /// was indented under another then, and is again.
    fn isNote(page: *const Page, d: Document.Reference) bool {
        if (!page.events.document.extensions.footnotes) return false;
        var steps: u64 = 0;
        const bracket = d.label.start.sub(.fromRaw(1)) catch aegis.assert.never("a label is after its bracket");
        return blocks.references.footnoteLabel(page.restOf(bracket), &steps) != null;
    }

    /// Writes `d`, the page's spare definition, where a definition has to be.
    /// Links lead by the first of a label, so it is written whole once.
    fn defineAgain(page: *Page, d: Document.Reference) Writer.Error!void {
        const whole = !page.spared and page.definitions != .written;
        page.spared = true;
        try page.definition(d, whole);
    }

    /// Writes `d`, with an empty destination where it is not `whole`.
    fn definition(page: *Page, d: Document.Reference, whole: bool) Writer.Error!void {
        page.line = .block;
        try page.lead("");
        if (page.isNote(d)) try page.w.splatByteAll(' ', 4);
        try page.w.writeByte('[');
        try page.copy(d.label);
        try page.w.writeAll("]: ");
        if (whole) try page.target(d.destination, d.title) else try page.w.writeAll("<>");
        try page.end();
    }

    fn top(page: *Page) *Container {
        return &page.containers[page.depth - 1];
    }

    fn push(page: *Page, c: Container) void {
        aegis.assert.invariant(page.depth < most_depth, "containers nest no deeper than the depth limit allows");
        page.containers[page.depth] = c;
        page.depth += 1;
    }

    /// Leaves the container on top. One that held nothing is its marker alone.
    fn pop(page: *Page) Writer.Error!void {
        aegis.assert.invariant(page.depth > 1, "a container's exit is given after its enter");
        if (!page.top().opened) try page.empty();
        // Any line without its `>` ends a quote, and what is in it.
        const unended = page.top().unended and page.top().kind != .quote;
        page.depth -= 1;
        page.top().unended = unended;
    }

    /// Writes the container on top, which held nothing: its marker alone. An
    /// item so written right after a paragraph would be the paragraph's: it
    /// held a link definition and has one again, or a blank line is before it.
    fn empty(page: *Page) Writer.Error!void {
        if (page.top().kind == .item and page.containers[page.depth - 2].hugs) {
            if (page.spare) |d| return page.defineAgain(d);
            page.depth -= 1;
            try page.blank();
            page.depth += 1;
        }
        try page.blank();
    }

    /// Begins a block: a blank line after the one before it, but in what is
    /// tight.
    fn begin(page: *Page) Writer.Error!void {
        if (page.definitions == .first) try page.define();
        const parent = page.top();
        if (parent.begun and !parent.tight and !parent.unended) {
            const list = if (parent.kind == .item) &page.containers[page.depth - 2] else parent;
            list.spaced = true;
            try page.blank();
        }
        if (parent.begun) parent.marked = false;
        parent.begun = true;
        parent.last_list = 0;
        parent.unended = false;
        parent.paragraph = false;
        parent.lists = false;
        page.line = .block;
    }

    /// Ends the line being written.
    fn end(page: *Page) Writer.Error!void {
        try page.w.writeByte('\n');
        page.line = .block;
    }

    /// A line of nothing but what the open containers put on it.
    fn blank(page: *Page) Writer.Error!void {
        _ = try page.prefix();
        try page.end();
    }

    /// Writes what the open containers put at a line's start: the markers of
    /// those it is the first line of, and the indentation or the `>` of the
    /// others. The spaces after the last marker are given back, not written.
    fn prefix(page: *Page) Writer.Error!usize {
        var spaces: usize = 0;
        for (page.containers[0..page.depth]) |*c| {
            if (c.opened and c.kind != .quote) {
                spaces += c.width;
                continue;
            }
            try page.w.splatByteAll(' ', spaces);
            spaces = 1;
            c.opened = true;
            switch (c.kind) {
                .quote => try page.w.writeByte('>'),
                .item => if (c.ordered) try page.w.print("{d}{c}", .{ c.number, c.marker }) else try page.w.writeByte(c.marker),
                .definition => try page.w.writeByte(':'),
                .footnote => {
                    try page.w.writeAll("[^");
                    try page.w.writeAll(c.label.of(page.events.document.text()));
                    try page.w.writeAll("]:");
                },
                .document, .list, .definition_list, .div => aegis.assert.never("only what has a marker is opened by it"),
            }
        }
        return spaces;
    }

    /// Before `rest`, the text's line from what is written next: starts the
    /// line where it has not started. One that would start a block starts none:
    /// a paragraph's later line is indented; its first is that where a link
    /// definition is before it, which is how the text had it; and where `plain`,
    /// what is next being text, the caller escapes it, which is what is returned.
    fn leads(page: *Page, rest: []const u8, plain: bool) Writer.Error!bool {
        const at = page.line;
        if (at == .within) return false;
        page.work += rest.len;
        // Its marker and this would be a rule: it goes under the marker.
        if (at == .block and page.isRule(rest)) try page.blank();
        const front = !page.started and page.depth == 1 and page.events.document.extensions.front_matter and std.mem.eql(u8, std.mem.trimEnd(u8, rest, " \t"), "+++");
        page.started = true;
        const starts = rest.len != 0 and (page.startsBlock(rest, at == .block) or (page.top().marked and page.startsBlock(rest, false)) or (at == .block and page.isBox(rest)) or front);
        const escapes = starts and at == .block and (plain or page.spare == null);
        if (starts and at == .block and !escapes) try page.defineAgain(page.spare.?); // one is there, or it is escaped
        page.line = .within;
        try page.w.splatByteAll(' ', try page.prefix());
        if (starts and !escapes) try page.w.splatByteAll(' ', 4);
        return escapes;
    }

    fn lead(page: *Page, rest: []const u8) Writer.Error!void {
        _ = try page.leads(rest, false);
    }

    /// `leads` before what the text has at `at`. In a line that is started
    /// nothing of it is read, or each of its events would read it to its end.
    fn leadsAt(page: *Page, at: Span.Offset, plain: bool) Writer.Error!bool {
        return page.line != .within and try page.leads(page.restOf(at), plain);
    }

    /// Whether `rest`, the first thing in an item, is all of its marker's
    /// character, one a rule is of.
    fn isRule(page: *const Page, rest: []const u8) bool {
        const c = page.containers[page.depth - 1];
        if (c.kind != .item or c.opened or c.ordered or c.marker == '+' or rest.len == 0) return false;
        for (rest) |b| if (b != c.marker and !chars.isSpaceOrTab(b)) return false;
        return true;
    }

    /// Whether `rest` would be an item's box: the first thing in it.
    fn isBox(page: *const Page, rest: []const u8) bool {
        const c = page.containers[page.depth - 1];
        if (c.kind != .item or c.opened or !page.events.document.extensions.task_lists or rest.len < 3) return false;
        return rest[0] == '[' and std.mem.findScalar(u8, " xX", rest[1]) != null and rest[2] == ']' and (rest.len == 3 or chars.isSpaceOrTab(rest[3]));
    }

    /// Whether a line of `rest` starts a block, or ends one, where a paragraph
    /// may be: its `first` line, or a later one.
    fn startsBlock(page: *const Page, rest: []const u8, first: bool) bool {
        const e = page.events.document.extensions;
        var steps: u64 = 0;
        return rest[0] == '>' or leaves.atx(rest) != null or leaves.fenceOpen(rest) != null or leaves.htmlStart(rest, !first) != null or
            leaves.thematicBreak(rest) == .rule or leaves.listMarker(rest) != null or
            (!first and leaves.setextUnderline(rest) != null) or
            (!first and e.tables and leaves.delimiterRow(rest) != null) or
            (first and e.alerts and leaves.alert(rest) != null) or
            (e.fenced_divs and (leaves.divOpen(rest) != null or leaves.divClose(rest) != null)) or
            (e.definition_lists and leaves.isDefinition(rest)) or
            (e.footnotes and blocks.references.footnoteLabel(rest, &steps) != null);
    }

    /// The text's line from `at` to its end.
    fn restOf(page: *const Page, at: Span.Offset) []const u8 {
        const source = page.events.document.text()[at.raw()..];
        return source[0 .. std.mem.findAny(u8, source, "\r\n") orelse source.len];
    }

    /// Writes what `span` covers, as the text has it: over lines, each without
    /// what its containers put before it there, and with what they do here.
    fn copy(page: *Page, span: Span) Writer.Error!void {
        const document = page.events.document;
        const source = document.text();
        const bytes = span.of(source);
        if (std.mem.findAny(u8, bytes, "\r\n") == null) return page.w.writeAll(bytes);
        const lines = document.tables.lines;
        // Content lines lie in the text's order: the first of these is the last
        // that starts at or before it.
        var low: usize = 0;
        var high: usize = lines.len;
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            if (Span.Offset.fromRaw(lines[mid].start).compare(span.start) != .gt) low = mid else high = mid;
        }
        const from = span.start.raw();
        const to = span.end.raw();
        for (lines[low..], 0..) |l, i| {
            if (i != 0) {
                if (Span.Offset.fromRaw(l.start).compare(span.end) == .gt) break;
                try page.w.writeByte('\n');
                page.line = .continued;
                try page.lead(source[l.start..l.end]);
            }
            try page.w.writeAll(source[@max(l.start, from)..@max(@min(l.end, to), @max(l.start, from))]);
        }
    }

    /// Writes a destination as the text has it, and a title.
    fn target(page: *Page, destination: Span, title: ?Span) Writer.Error!void {
        const source = page.events.document.text();
        const bracketed = isEmpty(destination) or std.mem.endsWith(u8, textBefore(source, destination), "<");
        if (bracketed) try page.w.writeByte('<');
        const written = destination.of(source);
        try page.w.writeAll(written);
        // A backslash last in it is itself, whatever is after it here.
        if ((written.len - std.mem.trimEnd(u8, written, "\\").len) % 2 == 1) try page.w.writeByte('\\');
        if (bracketed) try page.w.writeByte('>');
        const t = title orelse return;
        const opened = textBefore(source, t);
        const quote = opened[opened.len - 1];
        try page.w.writeAll(&.{ ' ', quote });
        try page.copy(t);
        try page.w.writeByte(if (quote == '(') ')' else quote);
    }

    /// Writes `e`.
    pub fn event(page: *Page, e: Events.Event) Writer.Error!void {
        const source = page.events.document.text();
        switch (e.kind) {
            .enter => |n| return page.open(e.span, n),
            .exit => |n| return page.close(e.span, n),
            .rule => {
                // Not `---`, which would underline a paragraph; and `* ***` is one rule.
                const c = page.top();
                const starred = !c.opened and c.kind == .item and c.marker == '*';
                try page.begin();
                try page.lead("");
                try page.w.writeAll(if (starred) "___" else "***");
                return page.end();
            },
            .spaces => |n| {
                if (page.trimmed) return;
                try page.lead("");
                return page.w.splatByteAll(' ', n);
            },
            .soft_break, .hard_break => {
                if (page.one_line) return page.w.writeByte(' ');
                try page.lead("");
                // A backslash is punctuation, and could close or open what is beside it.
                if (e.kind == .hard_break) try page.w.writeAll(if (std.mem.startsWith(u8, e.span.of(source), "\\")) "\\" else "  ");
                // One at the line's end that is itself, for the spaces after it, stays so.
                if (e.kind == .soft_break and endsInBackslash(source, e.span)) try page.w.writeByte(' ');
                try page.w.writeByte('\n');
                page.line = .continued;
                return;
            },
            .task => {
                try page.lead("");
                try page.w.writeAll(e.span.of(source));
                return page.w.writeByte(' ');
            },
            .text, .html => if (page.leaf != .inlines) {
                const bytes = if (page.trimmed) std.mem.trimStart(u8, e.span.of(source), " \t") else e.span.of(source);
                page.trimmed = false;
                // A line of nothing is without the spaces that would lead to it.
                if (bytes.len == 0 and page.line != .within) return page.blank();
                try page.lead("");
                try page.w.writeAll(bytes);
                return page.end();
            },
            else => {},
        }
        switch (e.kind) {
            .code, .math, .html => {
                if (page.whole != null and std.meta.eql(page.whole.?, e.span)) return;
                page.whole = e.span;
            },
            else => page.whole = null,
        }
        if (!try page.leadsAt(e.span.start, e.kind == .text) or e.kind != .text) return page.copy(e.span);
        // The text starts its paragraph with what would start another block.
        const bytes = e.span.of(source);
        var at: usize = 0;
        while (at < bytes.len and std.ascii.isDigit(bytes[at])) at += 1;
        try page.w.writeAll(bytes[0..at]);
        const c = bytes[at];
        // What a fence of code would be escaped by one is a delimiter of what is left.
        const run = if (c == '~' or c == '`') bytes.len - at - std.mem.trimStart(u8, bytes[at..], &.{c}).len else 1;
        for (0..run) |_| try page.w.writeAll(&.{ '\\', c });
        try page.w.writeAll(bytes[at + run ..]);
    }

    fn open(page: *Page, span: Span, n: Events.Node) Writer.Error!void {
        const document = page.events.document;
        const source = document.text();
        page.whole = null;
        switch (n) {
            .paragraph => {
                try page.begin();
                page.top().paragraph = true;
            },
            .heading => |h| {
                try page.begin();
                page.one_line = !h.setext or h.level.widen(u8) > 2;
                if (!page.one_line) return;
                try page.lead("");
                try page.w.splatByteAll('#', h.level.widen(u8));
                try page.w.writeByte(' ');
            },
            .block_quote => {
                try page.begin();
                page.push(.{ .kind = .quote, .opened = false });
            },
            .alert => |a| {
                try page.begin();
                page.push(.{ .kind = .quote, .opened = false, .marked = true });
                try page.lead("");
                try page.w.writeAll(a.marker.of(source));
                try page.end();
            },
            .list => |l| try page.openList(l),
            .item => {
                if (page.top().begun) page.top().hugs = false;
                try page.begin();
                const list = page.top();
                var buffer: [16]u8 = undefined;
                const digits = std.mem.print(&buffer, "{d}", .{list.number}) catch aegis.assert.never("a number of u32 has ten digits at most");
                const width: u32 = if (list.ordered) @intCast(digits.len + 2) else 2;
                page.push(.{ .kind = .item, .opened = false, .width = width, .tight = list.tight, .ordered = list.ordered, .marker = list.marker, .number = list.number });
                // A marker has nine digits at most.
                list.number = @min(list.number + 1, 999_999_999);
            },
            .footnote => |f| {
                try page.begin();
                page.push(.{ .kind = .footnote, .opened = false, .width = 4, .label = document.footnotes()[f.definition].label });
            },
            .definition_list => {
                try page.begin();
                page.top().lists = true;
                page.push(.{ .kind = .definition_list });
            },
            .definition_term => {
                const list = page.top();
                // A term after a definition starts a paragraph; one after a term goes on in it.
                if (list.begun and list.marker == ':') try page.blank();
                page.line = if (list.begun and list.marker != ':') .continued else .block;
                list.begun = true;
                list.marker = 0;
            },
            .definition => |d| {
                const list = page.top();
                if (!d.tight) try page.blank();
                list.marker = ':';
                page.push(.{ .kind = .definition, .opened = false, .width = 2, .tight = d.tight });
            },
            .div => |d| {
                try page.begin();
                try page.lead("");
                try page.w.print("::: {s}", .{d.info.of(source)});
                try page.end();
                page.push(.{ .kind = .div });
            },
            .code_block => |c| {
                try page.begin();
                const info = c.info.of(source);
                page.fence = if (std.mem.findScalar(u8, info, '`') == null) '`' else '~';
                page.fence_len = @max(3, longestRun(document, document.blocks()[page.events.current], page.fence) + 1);
                try page.lead("");
                try page.w.splatByteAll(page.fence, page.fence_len);
                if (info.len != 0 and info[0] == page.fence) try page.w.writeByte(' ');
                try page.w.writeAll(info);
                try page.end();
                page.leaf = .code;
            },
            .html_block => try page.openHtml(),
            .front_matter => {
                page.top().begun = true;
                try page.fences();
                page.leaf = .front_matter;
            },
            .table => try page.begin(),
            .table_head => {},
            .table_row => {
                page.line = .block;
                try page.lead("");
                try page.w.writeByte('|');
            },
            .table_cell => try page.w.writeByte(' '),
            .emphasis, .strong, .strikethrough, .superscript, .subscript, .highlight, .insert => {
                _ = try page.leadsAt(span.start, false);
                try page.w.writeAll(span.of(source)[0..delimiter(source, span, n)]);
            },
            .link, .image => |l| {
                _ = try page.leadsAt(span.start, false);
                const s = span.of(source);
                if (n == .image) try page.w.writeByte('!');
                switch (l.kind) {
                    .inline_, .reference, .collapsed, .shortcut => try page.w.writeByte('['),
                    .autolink => try page.w.writeByte('<'),
                    .email => if (s[0] == '<') try page.w.writeByte('<'),
                    .extended => {},
                    .wiki => {
                        try page.w.writeAll("[[");
                        // With a label its target is no text of its own.
                        const after = source[l.destination.end.raw()..];
                        if (after[0] == ']') return;
                        try page.w.writeAll(l.destination.of(source));
                        try page.w.writeAll(if (after[0] == '|') "|" else "\\|");
                    },
                }
            },
        }
    }

    /// Starts a list, under a marker that keeps it apart from the one before it.
    fn openList(page: *Page, l: @FieldType(Events.Node, "list")) Writer.Error!void {
        const before = page.top().last_list;
        const hugs = page.top().paragraph and page.top().tight;
        try page.begin();
        var marker = l.marker;
        // Three of one on a line would be a rule.
        const two = page.depth >= 5 and !page.top().opened and !page.containers[page.depth - 3].opened and page.containers[page.depth - 3].kind == .item;
        if (marker == before or (two and marker == page.top().marker and marker == page.containers[page.depth - 3].marker)) marker = switch (marker) {
            '-' => '*',
            '*' => '+',
            '+' => '-',
            '.' => ')',
            else => '.',
        };
        page.top().last_list = marker;
        page.top().lists = true;
        page.push(.{ .kind = .list, .tight = l.tight, .ordered = l.ordered, .marker = marker, .number = l.start, .hugs = hugs });
    }

    /// Starts HTML, whose lines are then given as they are.
    fn openHtml(page: *Page) Writer.Error!void {
        const document = page.events.document;
        const source = document.text();
        page.trimmed = page.top().lists;
        try page.begin();
        // Spaces before its first line would be those after a marker.
        const b = document.blocks()[page.events.current];
        const lines = document.lines(b);
        const c = page.top();
        if (!c.opened and lines.len != 0 and (lines[0].spaces != 0 or std.mem.findAny(u8, lines[0].of(source), " \t") == @as(?usize, 0))) switch (c.kind) {
            .item, .footnote => try page.blank(),
            // Its line has text, so a link definition is there first.
            .definition => if (page.spare) |d| {
                try page.defineAgain(d);
                if (htmlKind(b).widen(u8) == 7) try page.blank();
            },
            .document, .quote, .list, .definition_list, .div => {},
        };
        page.leaf = .html;
    }

    fn close(page: *Page, span: Span, n: Events.Node) Writer.Error!void {
        const document = page.events.document;
        const source = document.text();
        page.whole = null;
        switch (n) {
            .paragraph, .definition_term => try page.end(),
            .heading => |h| {
                const attributes = h.attributes.of(source);
                const lines = document.lines(document.blocks()[page.events.current]);
                // A last word of `#` would be the closing sequence, and no text.
                if (page.one_line and lines.len != 0 and closes(lines[lines.len - 1].of(source))) try page.w.writeAll(" #");
                if (attributes.len != 0) try page.w.print(" {s}", .{attributes});
                try page.end();
                if (page.one_line) {
                    page.one_line = false;
                    return;
                }
                try page.lead("");
                try page.w.writeAll(if (h.level.widen(u8) == 1) "===" else "---");
                try page.end();
            },
            .list => {
                const list = page.top();
                if (!list.tight and !list.spaced and !list.unended and list.begun) if (page.spare) |d| {
                    // One item of one block: what made it loose is a definition in it, so it has one again.
                    page.depth += 1;
                    try page.blank();
                    try page.defineAgain(d);
                    page.depth -= 1;
                };
                try page.pop();
            },
            .alert => {
                // With nothing under its marker it would be no alert: what it held is a definition, and it has one again.
                if (!page.top().begun) if (page.spare) |d| try page.defineAgain(d);
                try page.pop();
            },
            .block_quote, .item, .footnote, .definition_list, .definition => try page.pop(),
            .div => {
                // What HTML never ended takes in would take the fence too.
                const unended = page.top().unended;
                try page.pop();
                if (unended) return;
                try page.lead("");
                try page.w.writeAll(":::");
                try page.end();
            },
            .code_block => {
                page.leaf = .inlines;
                try page.lead("");
                try page.w.splatByteAll(page.fence, page.fence_len);
                try page.end();
            },
            .html_block => {
                page.leaf = .inlines;
                const b = document.blocks()[page.events.current];
                const c = page.top();
                if (unendedHtml(document, b)) {
                    c.unended = true;
                } else if (c.kind == .div and htmlKind(b).widen(u8) > 5) {
                    // A blank line ends it, and not the div's fence.
                    try page.blank();
                }
            },
            .front_matter => {
                page.leaf = .inlines;
                try page.fences();
            },
            .table => {},
            .table_head => {
                try page.lead("");
                try page.w.writeByte('|');
                for (page.events.alignments[0..document.blocks()[page.events.current].data.table]) |a| try page.w.writeAll(switch (a) {
                    .none => " --- |",
                    .left => " :-- |",
                    .center => " :-: |",
                    .right => " --: |",
                });
                try page.end();
            },
            .table_row => try page.end(),
            .table_cell => try page.w.writeAll(" |"),
            .emphasis, .strong, .strikethrough, .superscript, .subscript, .highlight, .insert => {
                const s = span.of(source);
                try page.w.writeAll(s[s.len - delimiter(source, span, n) ..]);
            },
            .link, .image => |l| try page.closeLink(span, l),
        }
    }

    /// Ends a link or an image: its destination, its title or its label.
    fn closeLink(page: *Page, span: Span, l: Events.Link) Writer.Error!void {
        const source = page.events.document.text();
        // Its text may end with its line.
        try page.lead("");
        switch (l.kind) {
            .inline_ => {
                try page.w.writeAll("](");
                const title = page.events.title(l);
                const s = span.of(source);
                const bare = title == null and isEmpty(l.destination);
                const opened = textBefore(source, l.destination);
                const outside = std.mem.cutSuffix(u8, opened, "<") orelse opened;
                // Spaces beside the brackets can be all that keeps a line from being a link
                // definition; and after a bracket a dollar could end math that is before the link.
                const spaced = !bare and isBlank(outside[outside.len - 1]);
                if (spaced or std.mem.startsWith(u8, l.destination.of(source), "$")) try page.w.writeByte(' ');
                if (!bare) try page.target(l.destination, title);
                if (isBlank(s[s.len - 2])) try page.w.writeByte(' ');
                try page.w.writeByte(')');
            },
            .reference => {
                try page.w.writeAll("][");
                if (page.events.label(l)) |label| try page.copy(label);
                try page.w.writeByte(']');
            },
            // A space in it can be all that keeps a line from being a link definition.
            .collapsed => try page.w.writeAll(if (std.mem.endsWith(u8, span.of(source), "[]")) "][]" else "][ ]"),
            .shortcut => try page.w.writeByte(']'),
            .autolink => try page.w.writeByte('>'),
            .email => if (span.of(source)[0] == '<') try page.w.writeByte('>'),
            .extended => {},
            .wiki => try page.w.writeAll("]]"),
        }
    }

    /// Writes a line of front matter's fence.
    fn fences(page: *Page) Writer.Error!void {
        const front = page.events.document.frontMatter() orelse aegis.assert.never("front matter's events come from it");
        try page.w.writeAll(switch (front.format) {
            .yaml => "---",
            .toml => "+++",
        });
        try page.end();
    }
};

/// The length of the delimiter that starts and ends the node `n` at `span`.
fn delimiter(source: []const u8, span: Span, n: Events.Node) usize {
    return switch (n) {
        .strong, .highlight, .insert => 2,
        .strikethrough => if (std.mem.startsWith(u8, span.of(source), "~~")) 2 else 1,
        else => 1,
    };
}

/// Whether `c` is a space, a tab or a line ending.
fn isBlank(c: u8) bool {
    return chars.isSpaceOrTab(c) or c == '\n' or c == '\r';
}

/// Whether the last word of `line` is a run of `#`.
fn closes(line: []const u8) bool {
    const words = std.mem.trimEnd(u8, line, " \t");
    const before = std.mem.trimEnd(u8, words, "#");
    return before.len != words.len and (before.len == 0 or chars.isSpaceOrTab(before[before.len - 1]));
}

/// Whether the line the break at `span` ends has a backslash last, before its
/// spaces.
fn endsInBackslash(source: []const u8, span: Span) bool {
    return std.mem.endsWith(u8, std.mem.trimEnd(u8, textBefore(source, span), " \t"), "\\");
}

/// The text before `span`.
fn textBefore(source: []const u8, span: Span) []const u8 {
    return source[0..span.start.raw()];
}

fn isEmpty(span: Span) bool {
    return span.start.eql(span.end);
}

fn htmlKind(b: Document.Block) Document.Block.HtmlKind {
    return switch (b.data) {
        .html => |kind| kind,
        else => aegis.assert.never("an HTML block's record holds its kind"),
    };
}

/// Whether nothing in the HTML block `b` ends it, and a blank line would not.
fn unendedHtml(document: *const Document, b: Document.Block) bool {
    const lines = document.lines(b);
    return htmlKind(b).widen(u8) <= 5 and (lines.len == 0 or !leaves.htmlEnd(htmlKind(b), lines[lines.len - 1].of(document.text())));
}

/// The longest run of `c` in the lines of `b`.
fn longestRun(document: *const Document, b: Document.Block, c: u8) usize {
    var most: usize = 0;
    for (document.lines(b)) |l| {
        var run: usize = 0;
        for (l.of(document.text())) |byte| {
            run = if (byte == c) run + 1 else 0;
            most = @max(most, run);
        }
    }
    return most;
}
