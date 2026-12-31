//! The pull iterator: a document's blocks in order, each container entered
//! and exited around what it holds, each leaf's content between its enter
//! and exit (a paragraph's and a heading's inlines, a code block's, an HTML
//! block's and front matter's lines). Footnotes come after everything else, in
//! the order the text first names them, and not where they are written.
//!
//! It runs in memory sized once from the document (`memory`): the stack of
//! containers open, a table's alignments, and one leaf's inline pass sized
//! for the longest paragraph, heading or table row and the most marks in one,
//! and the headings' ids where they have them.
//! `next` never allocates, and returns after every event, so a caller on
//! an `Io` cancels between events.
const Events = @This();
const std = @import("std");
const aegis = @import("aegis");
const Span = @import("Span.zig");
const Limits = @import("Limits.zig");
const Document = @import("Document.zig");
const Block = @import("block/Block.zig");
const event = @import("event.zig");
const Leaf = @import("inline.zig").Leaf;
const Ids = @import("Ids.zig");
const Footnotes = @import("Footnotes.zig");
const leaves = @import("block.zig").leaves;
const resolve = @import("resolve.zig");
const Attributes = @import("Attributes.zig");
const Resolver = @import("Resolver.zig");

pub const Event = event.Event;
pub const Node = event.Node;
pub const Link = event.Link;
pub const Emoji = event.Emoji;

document: *const Document,
/// Set when `init` allocated the memory, which `deinit` frees.
gpa: ?std.mem.Allocator,
buffer: []u8,
/// The containers open, by block index.
stack: []u32,
/// An open table's alignments, one for each of its columns.
alignments: []event.Alignment,
depth: u32 = 0,
/// The next block of the table.
block: u32 = 0,
/// The leaf being given out, by block index.
current: u32 = 0,
state: State = .blocks,
/// A code or HTML block's next line, and whether its tab's columns were
/// given yet.
line: u32 = 0,
spaced: bool = false,
/// In a table: the row being given out (a line index), what of it, the
/// column, the row's cells, and the cell open.
row: u32 = 0,
part: TablePart = .head_enter,
column: u32 = 0,
cells: leaves.Cells = undefined,
cell: Node = .{ .table_cell = .none },
cell_span: Span = .init(0, 0),
/// The memory each leaf is read in, one at a time.
inlines: Leaf.Memory,
leaf: Leaf = .empty,
expansion: Leaf.Expansion,
/// The ids given to the headings so far, and the one of the heading `next`
/// is in.
ids: Ids,
heading: ?[]const u8 = null,
/// The footnotes named so far, and whether the text is given and they are
/// being.
footnotes: Footnotes,
in_footnotes: bool = false,
/// Where the expansion limit was met, once it was.
refused: ?Limits.Diagnostics = null,
/// The steps the inline pass has taken so far.
inline_work: u64 = 0,

/// What `next` gives out next: blocks, a leaf's inlines, a code or HTML
/// block's lines, or the leaf's exit.
pub const State = enum { blocks, inlines, lines, exit_leaf, table };

/// Where in a table `next` is.
pub const TablePart = enum { head_enter, row_enter, cell_enter, cell_inlines, cell_exit, row_exit, head_exit, table_exit };

/// What is open at once: the containers, by block index, as deep as the
/// document nests, and a table's alignments, as many as the widest has
/// columns. With them, what is kept of the whole stream: the headings' ids and
/// the footnotes' numbers.
const Open = aegis.parts.Block(struct { stack: []u32, alignments: []event.Alignment, ids: Ids.Parts, footnotes: Footnotes.Parts });

fn counts(document: *const Document) Open.Counts {
    var depth: usize = 0;
    var columns: usize = 0;
    var ids: usize = 0;
    var id_bytes: usize = 0;
    for (document.blocks()) |b| {
        depth = @max(depth, b.depth);
        if (b.kind == .table) columns = @max(columns, b.data.table);
        if (b.kind == .heading) if (givenId(document, b)) |id| {
            ids += 1;
            id_bytes +|= Ids.givenRoom(id.len);
        } else if (document.extensions.heading_ids) {
            var written: usize = 0;
            for (document.lines(b)) |l| written += l.end - l.start;
            if (written == 0) continue;
            ids += 1;
            id_bytes +|= Ids.room(written);
        };
    }
    const definitions = document.footnotes().len;
    return .{
        .stack = depth + 1,
        .alignments = columns,
        .ids = .{ .bytes = id_bytes, .entries = ids, .branches = ids },
        .footnotes = .{ .numbers = definitions, .named = definitions },
    };
}

/// The id the heading `b` gives itself in its attributes: the last there.
fn givenId(document: *const Document, b: Block) ?[]const u8 {
    var attributes: Attributes = .of(switch (b.data) {
        .heading => |h| h.attributes.of(document.text()),
        else => aegis.assert.never("a heading's record holds its level"),
    });
    var id: ?[]const u8 = null;
    while (attributes.next()) |a| switch (a) {
        .id => |given| id = given,
        .class, .pair => {},
    };
    return id;
}

/// The bytes `initBuffer` needs for `document`: the container stack, the
/// widest table's alignments, the headings' ids where they have them (three times
/// their text at most and under 64 bytes for each), 12 bytes for each footnote and a
/// leaf's inline pass. That is some KiB, a byte for each of the longest paragraph's, heading's or table row's, and
/// what the marks of the one with the most of each can make (`*`, `[`, a
/// backtick and the like, counted by the block pass): near the text's length
/// for prose, and past the few KiB never over 128 bytes for each byte of the
/// text. `maxInt(usize)` when they pass the address space.
pub fn memory(document: *const Document) usize {
    const plan = Leaf.Memory.plan(Leaf.counts(document.tables.marks, document.resolver != null));
    const leaf = plan.size() catch return std.math.maxInt(usize);
    const open = Open.plan(counts(document)).size() catch return std.math.maxInt(usize);
    // Room to align each part where the buffer does not.
    const padding: aegis.units.Bytes(usize) = .fromRaw(Open.alignment - 1 + Leaf.Memory.alignment - 1);
    const both = leaf.add(open) catch return std.math.maxInt(usize);
    return (both.add(padding) catch return std.math.maxInt(usize)).raw();
}

/// The events of `document`, in memory from `gpa`.
pub fn init(gpa: std.mem.Allocator, document: *const Document) error{OutOfMemory}!Events {
    const buffer = try gpa.alloc(u8, memory(document));
    var e = initBuffer(document, buffer);
    e.gpa = gpa;
    return e;
}

/// The events of `document`, in the caller's memory: `buffer.len >=
/// memory(document)`, checked in every build.
pub fn initBuffer(document: *const Document, buffer: []u8) Events {
    aegis.assert.invariant(buffer.len >= memory(document), "the buffer holds memory(document) bytes");
    const words = std.mem.alignInSlice(buffer, Open.alignment) orelse aegis.assert.never("memory(document) leaves room to align");
    const plan = Open.plan(counts(document));
    const open_bytes = (plan.size() catch aegis.assert.never("memory(document) measured what is open")).raw();
    const open = (plan.fit(words) catch aegis.assert.never("memory(document) holds what is open")).parts();
    const rest = std.mem.alignInSlice(words[open_bytes..], Leaf.Memory.alignment) orelse aegis.assert.never("memory(document) leaves room to align");
    return .{
        .document = document,
        .gpa = null,
        .buffer = buffer,
        .stack = open.stack,
        .alignments = open.alignments,
        .inlines = Leaf.Memory.plan(Leaf.counts(document.tables.marks, document.resolver != null)).fit(rest) catch aegis.assert.never("memory(document) holds the leaves"),
        .expansion = .{ .limit = document.limits.expansion.raw() },
        .ids = .{ .parts = open.ids },
        .footnotes = .init(open.footnotes),
    };
}

pub fn deinit(e: *Events) void {
    if (e.gpa) |gpa| gpa.free(e.buffer);
    e.* = undefined;
}

/// The next event, or null after the last. Fails only on
/// `Limits.expansion`: the bytes resolved reference links reproduce (each
/// one's definition's destination and title) passed it, which the block
/// pass cannot know. `refusal` then says where, and every later call fails
/// too.
pub fn next(e: *Events) error{ExpansionTooLarge}!?Event {
    if (e.refused != null) return error.ExpansionTooLarge;
    return e.step() catch |err| {
        e.refused = .{ .offset = e.leaf.refused().start, .limit = .expansion };
        return err;
    };
}

/// Where `next` met `Limits.expansion`, once it has: the start of the link
/// or image it refused to give. Null before.
pub fn refusal(e: *const Events) ?Limits.Diagnostics {
    return e.refused;
}

/// The steps the inline pass has taken over the leaves given out so far:
/// every byte and item it read, each scan's bytes and each empty cell a
/// table's row was given included. With the block
/// pass's (`Document.stats`), what the pathological tests hold to a bound
/// per input byte, so a construct that rescans fails them where a timing
/// would vary.
pub fn work(e: *const Events) u64 {
    return e.inline_work;
}

/// A link's title as written (an inline link's, or its definition's), from
/// its first byte to its last, while `next` is in the leaf that holds the
/// link. Over lines in a container, the container's markers lie in it:
/// `writeTitle` gives what it means.
pub fn title(e: *const Events, link: Link) ?Span {
    const p = e.leaf.part(link) orelse return null;
    return p.title;
}

/// `link`'s title as CommonMark reads it, while `next` is in the leaf that
/// holds the link: its lines without their containers' markers and
/// indentation, a line feed between two, its backslash escapes and
/// character references resolved, U+0000 and ill-formed UTF-8 as U+FFFD.
/// Nothing is escaped for HTML. A link with no title writes nothing.
pub fn writeTitle(e: *const Events, w: *std.Io.Writer, link: Link) std.Io.Writer.Error!void {
    if (e.target(link)) |t| return resolve.plain(w, t.title);
    const written = e.title(link) orelse return;
    try resolve.title(w, e.document, written, resolve.plain);
}

/// Where the caller's `Resolver` leads `link`, while `next` is in the leaf that
/// holds the link. Null for one the text gives a destination.
pub fn target(e: *const Events, link: Link) ?Resolver.Target {
    return e.leaf.target(link);
}

/// A reference link's label as written, while `next` is in the leaf that
/// holds the link.
pub fn label(e: *const Events, link: Link) ?Span {
    const p = e.leaf.part(link) orelse return null;
    return p.label;
}

/// `link`'s destination as CommonMark reads it, the URL it means: its
/// backslash escapes and character references resolved, U+0000 and
/// ill-formed UTF-8 as U+FFFD, `mailto:` before an e-mail address and
/// `http://` before a bare `www.` one. Nothing is
/// escaped for HTML or for a URL: `html.writeDestination` is that, for a
/// page. For a terminal's link, a program's lookup, a log. The caller's, where
/// its `Resolver` gave it, is read while `next` is in the leaf that holds the
/// link.
pub fn writeDestination(e: *const Events, w: *std.Io.Writer, link: Link) std.Io.Writer.Error!void {
    if (link.kind.labelled()) if (e.target(link)) |t| return resolve.plain(w, t.destination);
    try resolve.destination(w, e.document, link, resolve.plain);
}

/// The id of the heading `next` is in, from its enter to its exit, where
/// `Extensions.heading_ids` asks for them: its text as GitHub makes an id of
/// it, no two headings' the same. Null for a heading whose text leaves
/// nothing, and outside one. It stays as it is until `deinit`, for a table of
/// contents. Where `Extensions.heading_attributes` read one the heading gives
/// itself, it is that, as written, with a number after it where another
/// heading has it.
///
/// It is made of the text alone, so it is one a stranger chose:
/// `html.Options.id_prefix` keeps it apart from the ids of the page around it.
pub fn headingId(e: *const Events) ?[]const u8 {
    return e.heading;
}

/// How many references to footnote `number` were given so far, those in an
/// image's text left out: at the footnote's exit, how many places before its
/// end lead to it. 0 for a number no footnote has.
pub fn footnoteUses(e: *const Events, number: u32) u32 {
    return e.footnotes.uses(number);
}

/// The next event of the leaf being read, a footnote's reference numbered.
fn nextInline(e: *Events) error{ExpansionTooLarge}!?Event {
    var ev = (try e.leaf.next()) orelse return null;
    switch (ev.kind) {
        .footnote_reference => |*r| {
            const place = e.footnotes.name(r.definition, r.use != 0);
            r.number = place.number;
            r.use = place.use;
        },
        else => {},
    }
    return ev;
}

/// The id of the heading whose leaf was just read, made of its events, read
/// ahead in a copy: `next` gives them again.
fn makeId(e: *Events) ?[]const u8 {
    const text = e.document.text();
    const ids = &e.ids;
    var ahead = e.leaf;
    // An image's text is no text of the page.
    var images: usize = 0;
    var joined: ?Span = null;
    // Where a link passes the expansion limit, the events end: `next` refuses there.
    while (ahead.next() catch null) |ev| {
        e.inline_work += 1;
        switch (ev.kind) {
            .enter => |n| images += @intFromBool(n == .image),
            .exit => |n| images -= @intFromBool(n == .image),
            else => if (images == 0) switch (ev.kind) {
                .text => ids.take(ev.span.of(text), &e.inline_work),
                .escape => ids.take(ev.span.of(text)[1..], &e.inline_work),
                .reference => |r| {
                    var buffer: [8]u8 = undefined;
                    ids.take(resolve.referred(r, &buffer), &e.inline_work);
                },
                .code, .math => {
                    // A line ending in a code span or math is a space.
                    if (joined != null and std.meta.eql(joined.?, ev.span)) ids.take(" ", &e.inline_work);
                    joined = ev.span;
                    const piece = if (ev.kind == .math) ev.kind.math.content else ev.kind.code;
                    ids.take(piece.of(text), &e.inline_work);
                },
                else => {},
            },
        }
    }
    return ids.end(&e.inline_work);
}

fn nodeOf(e: *const Events, b: Block) Node {
    return switch (b.kind) {
        .block_quote => .block_quote,
        .alert => switch (b.data) {
            .alert => |a| .{ .alert = .{ .kind = a.kind, .marker = a.marker } },
            else => aegis.assert.never("an alert's record holds its kind"),
        },
        .list => switch (b.data) {
            .list => |l| .{ .list = .{ .ordered = l.ordered, .start = l.start, .tight = l.tight, .marker = l.marker } },
            else => aegis.assert.never("a list's record holds its list"),
        },
        .item => .item,
        .footnote => switch (b.data) {
            .footnote => |definition| .{ .footnote = .{ .number = e.footnotes.numberOf(definition), .definition = definition } },
            else => aegis.assert.never("a footnote's record holds its definition"),
        },
        .paragraph => .paragraph,
        .heading => switch (b.data) {
            .heading => |h| .{ .heading = .{ .level = h.level, .setext = h.setext, .attributes = h.attributes } },
            else => aegis.assert.never("a heading's record holds its level"),
        },
        .code_block => switch (b.data) {
            .code => |c| .{ .code_block = .{ .fenced = c.fenced, .info = c.info } },
            else => aegis.assert.never("a code block's record holds its fence"),
        },
        .html_block => .html_block,
        .thematic_break => aegis.assert.never("a thematic break is one event"),
        .table => .table,
        .front_matter => .front_matter,
        .definition_list => .definition_list,
        .definition_term => .definition_term,
        .definition => switch (b.data) {
            .definition => |d| .{ .definition = .{ .tight = d.tight } },
            else => aegis.assert.never("a definition's record says whether it is tight"),
        },
        .div => switch (b.data) {
            .div => |d| .{ .div = .{ .info = d.info } },
            else => aegis.assert.never("a div's record holds its info"),
        },
    };
}

/// A cell's alignment, from its column's cell in the delimiter row.
fn alignment(cell: []const u8) event.Alignment {
    const left = cell.len != 0 and cell[0] == ':';
    const right = cell.len != 0 and cell[cell.len - 1] == ':';
    if (left and right) return .center;
    if (left) return .left;
    if (right) return .right;
    return .none;
}

/// The next event of a GFM table: its head row, then its body rows, each a
/// row of exactly as many cells as the table has columns (an empty one for
/// each the row lacks, none for those past them); the delimiter row gives
/// the alignments and no row.
fn tableStep(e: *Events) error{ExpansionTooLarge}!Event {
    const text = e.document.text();
    const b = e.document.blocks()[e.current];
    const lines = e.document.lines(b);
    const columns = b.data.table;
    while (true) switch (e.part) {
        .head_enter => {
            const delimiter_row = lines[1].of(text);
            var delimiters: leaves.Cells = .init(delimiter_row);
            for (e.alignments[0..columns]) |*a| {
                const c = delimiters.next() orelse aegis.assert.never("the delimiter row has a cell for each column");
                a.* = alignment(delimiter_row[c.start..c.end]);
            }
            e.inline_work += delimiter_row.len;
            e.part = .row_enter;
            return .{ .span = .init(lines[0].start, lines[0].end), .kind = .{ .enter = .table_head } };
        },
        .row_enter => {
            if (e.row >= lines.len) {
                e.part = .table_exit;
                continue;
            }
            const l = lines[e.row];
            e.cells = .init(l.of(text));
            e.inline_work += l.end - l.start;
            e.column = 0;
            e.part = .cell_enter;
            return .{ .span = .init(l.start, l.end), .kind = .{ .enter = .table_row } };
        },
        .cell_enter => {
            if (e.column >= columns) {
                e.part = .row_exit;
                continue;
            }
            const l = lines[e.row];
            e.cell = .{ .table_cell = e.alignments[e.column] };
            if (e.cells.next()) |c| {
                const line: [1]Block.Line = .{.{ .start = l.start + @as(u32, @intCast(c.start)), .end = l.start + @as(u32, @intCast(c.end)) }};
                e.leaf = Leaf.read(e.inlines, e.document, &line, &e.expansion, .cell, &e.inline_work);
                e.cell_span = .init(line[0].start, line[0].end);
            } else {
                // A cell the row lacks: empty, at the row's end. `Limits.cells` bounds them.
                e.inline_work += 1;
                e.leaf = .empty;
                e.cell_span = .init(l.end, l.end);
            }
            e.part = .cell_inlines;
            return .{ .span = e.cell_span, .kind = .{ .enter = e.cell } };
        },
        .cell_inlines => {
            if (try e.nextInline()) |ev| return ev;
            e.leaf.part_count = 0;
            e.part = .cell_exit;
        },
        .cell_exit => {
            e.column += 1;
            e.part = .cell_enter;
            return .{ .span = e.cell_span, .kind = .{ .exit = e.cell } };
        },
        .row_exit => {
            const l = lines[e.row];
            const head = e.row == 0;
            // The delimiter row, line 1, is no row.
            e.row += if (head) 2 else 1;
            e.part = if (head) .head_exit else .row_enter;
            return .{ .span = .init(l.start, l.end), .kind = .{ .exit = .table_row } };
        },
        .head_exit => {
            e.part = .row_enter;
            return .{ .span = .init(lines[0].start, lines[0].end), .kind = .{ .exit = .table_head } };
        },
        .table_exit => {
            e.state = .blocks;
            return .{ .span = b.span, .kind = .{ .exit = .table } };
        },
    };
}

fn step(e: *Events) error{ExpansionTooLarge}!?Event {
    const blocks = e.document.blocks();
    while (true) switch (e.state) {
        .inlines => {
            if (try e.nextInline()) |ev| return ev;
            e.state = .exit_leaf;
        },
        .lines => {
            const b = blocks[e.current];
            const lines = e.document.lines(b);
            if (e.line >= lines.len) {
                e.state = .exit_leaf;
                continue;
            }
            const l = lines[e.line];
            if (l.spaces != 0 and !e.spaced) {
                e.spaced = true;
                return .{ .span = .init(l.start - 1, l.start), .kind = .{ .spaces = l.spaces } };
            }
            e.spaced = false;
            e.line += 1;
            const span: Span = .init(l.start, l.end);
            return .{ .span = span, .kind = if (b.kind == .html_block) .{ .html = span } else .text };
        },
        .table => return try e.tableStep(),
        .exit_leaf => {
            e.state = .blocks;
            // A leaf's links are refused once it is left.
            e.leaf.part_count = 0;
            const b = blocks[e.current];
            return .{ .span = b.span, .kind = .{ .exit = e.nodeOf(b) } };
        },
        .blocks => {
            e.heading = null;
            if (e.depth > 0) {
                const open = blocks[e.stack[e.depth - 1]];
                if (e.block >= blocks.len or open.depth >= blocks[e.block].depth) {
                    e.depth -= 1;
                    return .{ .span = open.span, .kind = .{ .exit = e.nodeOf(open) } };
                }
            }
            if (e.depth == 0 and (e.in_footnotes or e.block >= blocks.len)) {
                // The text is given: the footnotes it named, and those they name.
                e.in_footnotes = true;
                const definition = e.footnotes.next() orelse return null;
                const at = e.document.footnotes()[definition].block;
                e.stack[0] = at;
                e.depth = 1;
                e.block = at + 1;
                return .{ .span = blocks[at].span, .kind = .{ .enter = e.nodeOf(blocks[at]) } };
            }
            const at = e.block;
            e.block += 1;
            const b = blocks[at];
            switch (b.kind) {
                .block_quote, .alert, .list, .item, .definition_list, .definition, .div => {
                    e.stack[e.depth] = at;
                    e.depth += 1;
                },
                .footnote => {
                    // Given after the text, if it is named.
                    e.block = e.document.footnotes()[b.data.footnote].end;
                    continue;
                },
                .thematic_break => return .{ .span = b.span, .kind = .rule },
                .paragraph, .heading, .definition_term => {
                    e.current = at;
                    const lines = e.document.lines(b);
                    // A paragraph that is a list item's first block, where GFM reads a task marker.
                    const item_start = b.kind == .paragraph and at > 0 and blocks[at - 1].kind == .item and b.depth == blocks[at - 1].depth + 1;
                    e.leaf = Leaf.read(e.inlines, e.document, lines, &e.expansion, if (item_start) .item_start else .other, &e.inline_work);
                    e.state = .inlines;
                    if (b.kind == .heading) if (givenId(e.document, b)) |id| {
                        e.ids.given(id, &e.inline_work);
                        e.heading = e.ids.end(&e.inline_work);
                    } else if (e.document.extensions.heading_ids) {
                        e.heading = e.makeId();
                    };
                },
                .table => {
                    e.current = at;
                    e.row = 0;
                    e.part = .head_enter;
                    e.state = .table;
                },
                .code_block, .html_block, .front_matter => {
                    e.current = at;
                    e.line = 0;
                    e.spaced = false;
                    e.state = .lines;
                },
            }
            return .{ .span = b.span, .kind = .{ .enter = e.nodeOf(b) } };
        },
    };
}

test {
    _ = event;
    _ = Ids;
    _ = Footnotes;
    _ = @import("inline.zig");
}
