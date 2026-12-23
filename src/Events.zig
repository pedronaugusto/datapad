//! The pull iterator: a document's blocks in order, each container entered
//! and exited around what it holds, each leaf's content between its enter
//! and exit (a paragraph's and a heading's inlines, a code block's, an HTML
//! block's and front matter's lines).
//!
//! It runs in memory sized once from the document (`memory`): the stack of
//! containers open, a table's alignments, and one leaf's inline pass sized
//! for the longest paragraph, heading or table row.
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
const leaves = @import("block.zig").leaves;
const resolve = @import("resolve.zig");

pub const Event = event.Event;
pub const Node = event.Node;
pub const Link = event.Link;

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
scratch: []align(Leaf.Memory.alignment) u8,
leaf: Leaf = .empty,
expansion: Leaf.Expansion,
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
/// columns.
const Open = aegis.parts.Block(struct { stack: []u32, alignments: []event.Alignment });

fn counts(document: *const Document) Open.Counts {
    var depth: usize = 0;
    var columns: usize = 0;
    for (document.blocks()) |b| {
        depth = @max(depth, b.depth);
        if (b.kind == .table) columns = @max(columns, b.data.table);
    }
    return .{ .stack = depth + 1, .alignments = columns };
}

/// The bytes `initBuffer` needs for `document`: the container stack, the
/// widest table's alignments and a leaf's inline pass, sized by the most
/// bytes it reads at once, which the block pass measured. `maxInt(usize)`
/// when they pass the address space.
pub fn memory(document: *const Document) usize {
    const plan = Leaf.Memory.plan(Leaf.counts(document.stats().largest_leaf));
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
    const scratch = std.mem.alignInSlice(words[open_bytes..], Leaf.Memory.alignment) orelse aegis.assert.never("memory(document) leaves room to align");
    return .{
        .document = document,
        .gpa = null,
        .buffer = buffer,
        .stack = open.stack,
        .alignments = open.alignments,
        .scratch = scratch,
        .expansion = .{ .limit = document.limits.expansion.raw() },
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
    const written = e.title(link) orelse return;
    try resolve.title(w, e.document, written, resolve.plain);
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
/// page. For a terminal's link, a program's lookup, a log.
pub fn writeDestination(e: *const Events, w: *std.Io.Writer, link: Link) std.Io.Writer.Error!void {
    try resolve.destination(w, e.document.text(), link, resolve.plain);
}

fn nodeOf(b: Block) Node {
    return switch (b.kind) {
        .block_quote => .block_quote,
        .list => switch (b.data) {
            .list => |l| .{ .list = .{ .ordered = l.ordered, .start = l.start, .tight = l.tight, .marker = l.marker } },
            else => aegis.assert.never("a list's record holds its list"),
        },
        .item => .item,
        .paragraph => .paragraph,
        .heading => switch (b.data) {
            .heading => |h| .{ .heading = .{ .level = h.level, .setext = h.setext } },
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
                const block = Leaf.Memory.plan(Leaf.counts(c.end - c.start + 1)).fit(e.scratch) catch aegis.assert.never("the scratch is sized for the largest leaf");
                e.leaf = Leaf.read(block, e.document, &line, &e.expansion, .cell, &e.inline_work);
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
            if (try e.leaf.next()) |ev| return ev;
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
            if (try e.leaf.next()) |ev| return ev;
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
            return .{ .span = b.span, .kind = .{ .exit = nodeOf(b) } };
        },
        .blocks => {
            if (e.depth > 0) {
                const open = blocks[e.stack[e.depth - 1]];
                if (e.block >= blocks.len or open.depth >= blocks[e.block].depth) {
                    e.depth -= 1;
                    return .{ .span = open.span, .kind = .{ .exit = nodeOf(open) } };
                }
            }
            if (e.block >= blocks.len) return null;
            const at = e.block;
            e.block += 1;
            const b = blocks[at];
            switch (b.kind) {
                .block_quote, .list, .item => {
                    e.stack[e.depth] = at;
                    e.depth += 1;
                },
                .thematic_break => return .{ .span = b.span, .kind = .rule },
                .paragraph, .heading => {
                    e.current = at;
                    const lines = e.document.lines(b);
                    var bytes: usize = 0;
                    for (lines) |l| bytes += l.end - l.start + 1;
                    const block = Leaf.Memory.plan(Leaf.counts(bytes)).fit(e.scratch) catch aegis.assert.never("the scratch is sized for the largest leaf");
                    // A paragraph that is a list item's first block, where GFM reads a task marker.
                    const item_start = b.kind == .paragraph and at > 0 and blocks[at - 1].kind == .item and b.depth == blocks[at - 1].depth + 1;
                    e.leaf = Leaf.read(block, e.document, lines, &e.expansion, if (item_start) .item_start else .other, &e.inline_work);
                    e.state = .inlines;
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
            return .{ .span = b.span, .kind = .{ .enter = nodeOf(b) } };
        },
    };
}

test {
    _ = event;
    _ = @import("inline.zig");
}
