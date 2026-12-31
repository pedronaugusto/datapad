//! The block pass (CommonMark 0.31.2, appendix A's phase 1): the text read
//! once, a line at a time, into the block table. Each line first continues
//! the open containers it can (a block quote's `>`, an item's indentation),
//! then opens the blocks it starts, then goes to the open leaf, a lazy
//! paragraph, or a new paragraph. A paragraph's link reference definitions
//! go to the label table when it closes. The open blocks are an explicit
//! stack: nothing recurses.
const std = @import("std");
const aegis = @import("aegis");
const Span = @import("../Span.zig");
const Limits = @import("../Limits.zig");
const Extensions = @import("../Extensions.zig").Extensions;
const chars = @import("../scan/chars.zig");
const Cursor = @import("../scan/line.zig").Cursor;
const Marks = @import("../scan/Marks.zig");
const Block = @import("Block.zig");
const leaves = @import("leaves.zig");
const Attributes = @import("../Attributes.zig");
const references = @import("references.zig");
const front_matter = @import("front_matter.zig");

const Allocator = std.mem.Allocator;
const Reference = references.Reference;
const Footnote = references.Footnote;

/// `parse`'s refusals, each a limit (`Limits`).
pub const Error = error{ OutOfMemory, InputTooLong, TooDeep, TooManyBlocks, TooManyReferences, TooManyCells };

/// What the pass made, each slice the caller's to free with `deinit`.
pub const Tables = struct {
    blocks: []Block,
    lines: []Block.Line,
    /// Where each line of the text starts.
    line_starts: []u32,
    /// The definitions in document order, every one, a label given twice
    /// included.
    references: []Reference,
    /// The normalized labels, which `Reference.key` indexes.
    keys: []u8,
    /// The definitions links resolve to, ordered by key: the first of each
    /// label.
    labels: []u32,
    /// The footnotes' definitions, and those references name, as the links'
    /// are kept.
    footnotes: []Footnote,
    footnote_labels: []u32,
    /// The most of each mark, and of bytes, the inline pass reads at once
    /// (`Pass.measure`).
    marks: Marks,
    /// The steps the pass took: bytes read and blocks continued, opened and
    /// closed. Linear in the text, which the work-bound tests hold it to.
    work: u64,

    pub fn deinit(t: *Tables, gpa: Allocator) void {
        gpa.free(t.blocks);
        gpa.free(t.lines);
        gpa.free(t.line_starts);
        gpa.free(t.references);
        gpa.free(t.keys);
        gpa.free(t.labels);
        gpa.free(t.footnotes);
        gpa.free(t.footnote_labels);
        t.* = undefined;
    }
};

pub fn run(gpa: Allocator, text: []const u8, extensions: Extensions, limits: Limits, diagnostics: ?*Limits.Diagnostics) Error!Tables {
    const len = std.math.cast(u32, text.len);
    if (len == null or Span.Offset.fromRaw(len orelse 0).compare(limits.input) == .gt) {
        if (diagnostics) |d| d.* = .{ .offset = limits.input, .limit = .input };
        return error.InputTooLong;
    }
    var p: Pass = .{ .gpa = gpa, .text = text, .extensions = extensions, .limits = limits, .diagnostics = diagnostics };
    defer p.deinit();
    try p.stack.append(gpa, .{ .kind = .document, .block = std.math.maxInt(u32), .end_line = 0 });
    var start: usize = 0;
    if (extensions.front_matter) if (front_matter.find(text)) |f| {
        try p.frontMatter(f);
        start = f.next;
    };
    while (start < text.len) {
        var end = start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r') end += 1;
        try p.line_starts.append(gpa, @intCast(start));
        p.work += end - start + 1;
        try p.incorporate(@intCast(start), text[start..end]);
        p.line_number += 1;
        start = end;
        if (start < text.len) start += if (text[start] == '\r' and start + 1 < text.len and text[start + 1] == '\n') 2 else 1;
    }
    // An empty last line, where an offset at the text's end lies.
    if (text.len == 0 or text[text.len - 1] == '\n' or text[text.len - 1] == '\r') try p.line_starts.append(gpa, @intCast(text.len));
    while (p.stack.items.len > 1) try p.closeTip();
    return p.finish();
}

/// An open block's kind: a block table kind, or the document.
const Kind = enum {
    document,
    block_quote,
    list,
    item,
    footnote,
    paragraph,
    heading,
    thematic_break,
    code_block,
    html_block,
    table,
    definition_list,
    definition,
    div,

    fn record(k: Kind) Block.Kind {
        return switch (k) {
            .document => aegis.assert.never("the document has no record"),
            inline else => |tag| @field(Block.Kind, @tagName(tag)),
        };
    }

    fn container(k: Kind) bool {
        return switch (k) {
            .block_quote, .list, .item, .footnote, .definition_list, .definition, .div => true,
            else => false,
        };
    }

    /// Whether a block of kind `k` may hold one of `child`.
    fn holds(k: Kind, child: Kind) bool {
        return switch (k) {
            .document, .block_quote, .item, .footnote, .definition, .div => child != .item and child != .definition,
            .list => child == .item,
            .definition_list => child == .definition,
            else => false,
        };
    }
};

/// A block still open: on the stack from the document down to the tip.
const Open = struct {
    kind: Kind,
    /// Its record in the block table.
    block: u32,
    /// The last line any of it is on, passed to its parent when it closes.
    end_line: u32,
    /// The last line of its last closed child: a blank line after it, before
    /// the next child, makes a list loose (§5.3).
    last_child_end: ?u32 = null,
    /// The records of its last child and of the one before it, as far as they
    /// are known.
    last_child: ?u32 = null,
    before_last: ?u32 = null,
    has_children: bool = false,
    /// An alert: its marker's line, in the line table.
    marker_line: u32 = 0,
    /// A list item: the columns past its container's content its own
    /// content starts at (the marker's indentation, its width and the
    /// spaces after it), and a definition's as an item's. A footnote: the four its content is indented by.
    content: u32 = 0,
    /// A list: whether ordered, and its delimiter or bullet.
    ordered: bool = false,
    marker: u8 = 0,
    /// A fenced code block: its fence, and the indentation its lines lose.
    fenced: bool = false,
    fence_char: u8 = 0,
    fence_len: usize = 0,
    fence_indent: u32 = 0,
    html: Block.HtmlKind = .literal(1),
    /// A div: its colons are `fence_len`. Divs open right inside one another
    /// are a run, which a line goes on in whatever is on it, so a line passes
    /// it in one step: where it starts and, in the first of it, where it ends,
    /// and the shortest fence from its start to this one.
    run_start: usize = 0,
    run_end: usize = 0,
    shortest: usize = 0,
};

const Continued = enum { matched, failed, line_done };
const Started = enum { none, container, leaf };

const Pass = struct {
    gpa: Allocator,
    text: []const u8,
    /// Which blocks to read past CommonMark's: tables, alerts and
    /// footnotes.
    extensions: Extensions,
    limits: Limits,
    diagnostics: ?*Limits.Diagnostics,
    blocks: std.ArrayList(Block) = .empty,
    lines: std.ArrayList(Block.Line) = .empty,
    line_starts: std.ArrayList(u32) = .empty,
    references: std.ArrayList(Reference) = .empty,
    footnotes: std.ArrayList(Footnote) = .empty,
    keys: std.ArrayList(u8) = .empty,
    stack: std.ArrayList(Open) = .empty,
    /// A paragraph's lines joined by line feeds, and where each starts in it.
    joined: std.ArrayList(u8) = .empty,
    joined_lines: std.ArrayList(usize) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    /// The lines of the paragraph whose definitions are being read.
    paragraph: []const Block.Line = &.{},
    marks: Marks = .{},
    /// The empty cells the tables' rows so far were given, against the limit.
    filled: aegis.units.Count(Limits.Cell, u32) = .fromRaw(0),
    work: u64 = 0,

    // The line being read: where it starts in the text, its bytes without
    // the line ending, and the place reached in it (§2.2's columns).
    line_number: u32 = 0,
    line_start: u32 = 0,
    line: []const u8 = "",
    place: Cursor = .{},
    next_nonspace: u32 = 0,
    next_nonspace_column: u32 = 0,
    indent: u32 = 0,
    blank: bool = false,
    /// The line was read for a fence that closes a div, up to the next quote's
    /// marker, and closes none.
    closes_none: bool = false,
    /// No thematic break starts before this byte of the line: what rules
    /// one out was read up to here.
    no_break_before: u32 = 0,
    /// The deepest open block this line continued, an index in `stack`.
    matched: usize = 0,
    /// Every block open when the line began continued or was closed.
    all_closed: bool = true,
    /// The line has nothing left for a leaf: a fence's opening line.
    consumed: bool = false,
    /// Counts every change to the open blocks: one opened, closed, or
    /// turned into another kind.
    generation: u64 = 0,
    /// The last walk down the open lists, items and footnotes from where a
    /// line's rest went blank (`from`): a blank rest over the same blocks walks the
    /// same, whatever its bytes, so it is taken in one step, where walking
    /// every open container again for each line of a run of blank ones cost
    /// the run's length times the depth (cmark's "empty lines in deeply
    /// nested lists"). Nothing but a leaf continues below them on a blank
    /// rest, and it reads each line for itself.
    blank_walk: ?BlankWalk = null,

    /// `columns` are those the items and footnotes walked take of the rest, together.
    const BlankWalk = struct { generation: u64, from: usize, container: usize, columns: u32 };

    fn deinit(p: *Pass) void {
        const gpa = p.gpa;
        p.blocks.deinit(gpa);
        p.lines.deinit(gpa);
        p.line_starts.deinit(gpa);
        p.references.deinit(gpa);
        p.footnotes.deinit(gpa);
        p.keys.deinit(gpa);
        p.stack.deinit(gpa);
        p.joined.deinit(gpa);
        p.joined_lines.deinit(gpa);
        p.scratch.deinit(gpa);
    }

    fn finish(p: *Pass) Error!Tables {
        const gpa = p.gpa;
        const labels = try p.firsts(Reference, p.references.items);
        errdefer gpa.free(labels);
        const footnote_labels = try p.firsts(Footnote, p.footnotes.items);
        errdefer gpa.free(footnote_labels);
        const blocks = try p.blocks.toOwnedSlice(gpa);
        errdefer gpa.free(blocks);
        const lines = try p.lines.toOwnedSlice(gpa);
        errdefer gpa.free(lines);
        const line_starts = try p.line_starts.toOwnedSlice(gpa);
        errdefer gpa.free(line_starts);
        const refs = try p.references.toOwnedSlice(gpa);
        errdefer gpa.free(refs);
        const footnotes = try p.footnotes.toOwnedSlice(gpa);
        errdefer gpa.free(footnotes);
        const keys = try p.keys.toOwnedSlice(gpa);
        return .{ .blocks = blocks, .lines = lines, .line_starts = line_starts, .references = refs, .keys = keys, .labels = labels, .footnotes = footnotes, .footnote_labels = footnote_labels, .marks = p.marks, .work = p.work };
    }

    /// The indices of `records` ordered by their keys, of each key only its
    /// first record's. The caller frees them.
    fn firsts(p: *Pass, comptime T: type, records: []const T) Error![]u32 {
        const By = struct {
            keys: []const u8,
            records: []const T,

            fn keyOf(by: @This(), i: u32) []const u8 {
                const k = by.records[i].key;
                return by.keys[k.start..][0..k.len];
            }

            fn before(by: @This(), a: u32, b: u32) bool {
                return switch (std.mem.order(u8, by.keyOf(a), by.keyOf(b))) {
                    .lt => true,
                    .gt => false,
                    .eq => a < b,
                };
            }
        };
        const by: By = .{ .keys = p.keys.items, .records = records };
        var sorted: std.ArrayList(u32) = .empty;
        defer sorted.deinit(p.gpa);
        try sorted.resize(p.gpa, records.len);
        for (sorted.items, 0..) |*l, i| l.* = @intCast(i);
        std.sort.block(u32, sorted.items, by, By.before);
        var kept: usize = 0;
        for (sorted.items) |l| {
            if (kept != 0 and std.mem.eql(u8, by.keyOf(sorted.items[kept - 1]), by.keyOf(l))) continue;
            sorted.items[kept] = l;
            kept += 1;
        }
        sorted.shrinkRetainingCapacity(kept);
        return sorted.toOwnedSlice(p.gpa);
    }

    fn fail(p: *Pass, limit: Limits.Limit, at: u32, err: Error) Error {
        if (p.diagnostics) |d| d.* = .{ .offset = .fromRaw(at), .limit = limit };
        return err;
    }

    // Reading a line, as commonmark.js's parser does.

    /// Where the spaces and tabs at the place reached end, and how many
    /// columns they span. A run of them is read once: a place inside the
    /// one last read has the same end, however many open containers each
    /// took their columns of it.
    fn findNextNonspace(p: *Pass) void {
        if (p.next_nonspace <= p.place.offset) {
            const end = p.place.nonspace(p.line);
            p.work += end.offset - p.place.offset;
            p.blank = end.offset == p.line.len;
            p.next_nonspace = end.offset;
            p.next_nonspace_column = end.column;
        }
        p.indent = p.next_nonspace_column - p.place.column;
    }

    /// Whether the line's rest from `at` is a thematic break. Each item a
    /// line opens asks it of the rest after its marker (`* * * a`), and all
    /// of them read the line for it once.
    fn thematicBreak(p: *Pass, at: u32) bool {
        if (at < p.no_break_before) return false;
        switch (leaves.thematicBreak(p.line[at..])) {
            .rule => return true,
            .none => |before| {
                p.work += before;
                p.no_break_before = at + @as(u32, @intCast(before));
                return false;
            },
        }
    }

    fn advanceNextNonspace(p: *Pass) void {
        p.place = .{ .offset = p.next_nonspace, .column = p.next_nonspace_column };
    }

    /// Past `columns` columns of a rest that is blank, or all it has: what is
    /// left past an item's own is the content of a code or HTML block in it.
    fn advanceBlank(p: *Pass, columns: u32) void {
        if (p.indent > columns) p.advance(columns) else p.advanceNextNonspace();
    }

    /// Past `columns` columns of the line, or all it has: any byte but a tab
    /// is one.
    fn advance(p: *Pass, columns: u32) void {
        p.place.take(p.line, columns);
    }

    fn toLineEnd(p: *Pass) void {
        p.place.offset = @intCast(p.line.len);
        p.place.partial_tab = false;
    }

    fn tip(p: *Pass) *Open {
        return &p.stack.items[p.stack.items.len - 1];
    }

    fn incorporate(p: *Pass, start: u32, line: []const u8) Error!void {
        p.line_start = start;
        p.line = line;
        p.place = .{};
        p.next_nonspace = 0;
        p.no_break_before = 0;
        p.closes_none = false;
        p.consumed = false;
        const old_tip = p.stack.items.len - 1;

        // The open blocks this line continues, and the deepest quote of them.
        var container: usize = 0;
        var quote: ?usize = null;
        // Once the rest of the line is blank: the lists, items and footnotes continued since.
        var walk: ?BlankWalk = null;
        while (container < old_tip) {
            p.findNextNonspace();
            p.work += 1;
            if (p.blank and walk == null) {
                if (p.blank_walk) |w| if (w.generation == p.generation and w.from == container) {
                    walk = w;
                    p.advanceBlank(w.columns);
                    container = w.container;
                    continue;
                };
                walk = .{ .generation = p.generation, .from = container, .container = container, .columns = 0 };
            }
            const kind = p.stack.items[container + 1].kind;
            const content = p.stack.items[container + 1].content;
            switch (try p.continues(container + 1)) {
                .matched => {
                    container = if (kind == .div) p.stack.items[container + 1].run_end else container + 1;
                    if (kind == .block_quote) quote = container;
                    if (walk) |*w| switch (kind) {
                        .list, .item, .footnote, .definition_list, .definition, .div => {
                            w.container = container;
                            w.columns +|= content; // a list's and a div's are zero
                        },
                        else => {},
                    };
                },
                .failed => break,
                .line_done => return,
            }
        }
        if (walk) |w| p.blank_walk = w;
        p.all_closed = container == old_tip;
        p.matched = container;

        // The blocks it starts.
        var leaf = switch (p.stack.items[container].kind) {
            .code_block, .html_block => true,
            else => false,
        };
        var opened = false;
        while (!leaf) {
            p.findNextNonspace();
            switch (try p.starts(container)) {
                .container => {
                    container = p.stack.items.len - 1;
                    opened = true;
                },
                .leaf => {
                    container = p.stack.items.len - 1;
                    leaf = true;
                },
                .none => {
                    p.advanceNextNonspace();
                    break;
                },
            }
        }

        // What is left of it.
        if (!p.all_closed and !p.blank and p.tip().kind == .paragraph) {
            try p.addLine();
        } else {
            try p.closeUnmatched();
            const kind = p.stack.items[container].kind;
            switch (kind) {
                .paragraph, .code_block, .html_block, .table => if (!p.consumed) {
                    if (kind == .table) try p.fillRow();
                    try p.addLine();
                    if (kind == .code_block and p.tip().fenced) p.touch();
                    if (kind == .html_block and p.tip().html.widen(u8) <= 5 and leaves.htmlEnd(p.tip().html, p.line[p.place.offset..])) {
                        p.touch();
                        try p.closeTip();
                    }
                },
                else => if (p.place.offset < p.line.len and !p.blank) {
                    try p.addChild(.paragraph, p.next_nonspace);
                    p.advanceNextNonspace();
                    try p.addLine();
                },
            }
        }
        // A line of no more than the markers of quotes it continues is a blank
        // line inside the deepest: that quote's own, and no part of a list in
        // it, which it makes loose as a blank line does outside a quote.
        if (!p.blank or opened) p.touch() else if (quote) |i| p.extend(&p.stack.items[i]);
    }

    /// The line ends the open block at `i` or goes on in it.
    fn continues(p: *Pass, i: usize) Error!Continued {
        const open = &p.stack.items[i];
        switch (open.kind) {
            .document => aegis.assert.never("the document is never continued"),
            .block_quote => {
                if (p.indent >= 4 or p.next_nonspace >= p.line.len or p.line[p.next_nonspace] != '>') return .failed;
                // What follows the marker is not read for a fence yet.
                p.closes_none = false;
                p.advanceNextNonspace();
                p.advance(1);
                if (p.place.offset < p.line.len and chars.isSpaceOrTab(p.line[p.place.offset])) p.advance(1);
                return .matched;
            },
            .list, .definition_list => return .matched,
            .div => {
                const closed = p.divClosed(i) orelse return .matched;
                p.extend(&p.stack.items[closed]);
                while (p.stack.items.len > closed) try p.closeTip();
                return .line_done;
            },
            .item, .footnote, .definition => {
                if (p.blank) {
                    // An item may begin with one blank line, not two.
                    if (open.kind == .item and !open.has_children) return .failed;
                    p.advanceBlank(open.content);
                    return .matched;
                }
                if (p.indent < open.content) return .failed;
                p.advance(open.content);
                return .matched;
            },
            .paragraph, .table => return if (p.blank) .failed else .matched,
            .heading, .thematic_break => return .failed,
            .html_block => return if (p.blank and open.html.widen(u8) >= 6) .failed else .matched,
            .code_block => {
                if (open.fenced) {
                    if (p.indent < 4 and p.next_nonspace < p.line.len and p.line[p.next_nonspace] == open.fence_char and
                        leaves.fenceClose(p.line[p.next_nonspace..], open.fence_char, open.fence_len))
                    {
                        p.touch();
                        try p.closeTip();
                        return .line_done;
                    }
                    var n = open.fence_indent;
                    while (n > 0 and p.place.offset < p.line.len and chars.isSpaceOrTab(p.line[p.place.offset])) : (n -= 1) p.advance(1);
                    return .matched;
                }
                if (p.indent >= 4) {
                    p.advance(4);
                    return .matched;
                }
                if (p.blank) {
                    p.advanceNextNonspace();
                    return .matched;
                }
                return .failed;
            },
        }
    }

    /// The open div the line closes, `first` the outermost it reached: the
    /// innermost it goes on in whose fence is no longer than it. A code or HTML
    /// block it goes on in takes it, and none closes.
    fn divClosed(p: *Pass, first: usize) ?usize {
        if (p.closes_none or p.blank or p.indent >= 4) return null;
        p.closes_none = true;
        const len = leaves.divClose(p.line[p.next_nonspace..]) orelse return null;
        const stack = p.stack.items;
        var found: ?usize = null;
        var indent = p.indent;
        var i = first;
        while (i < stack.len) {
            p.work += 1;
            const open = stack[i];
            switch (open.kind) {
                .div => {
                    if (indent < 4 and stack[open.run_end].shortest <= len) {
                        var at = open.run_end;
                        while (stack[at].fence_len > len) : (at -= 1) p.work += 1;
                        found = at;
                    }
                    i = open.run_end + 1;
                },
                .list, .definition_list => i += 1,
                .item, .footnote, .definition => {
                    if (indent < open.content) break;
                    indent -= open.content;
                    i += 1;
                },
                .code_block => if (open.fenced or indent >= 4) return null else break,
                .html_block => return null,
                else => break,
            }
        }
        return found;
    }

    /// The block the line starts at the place reached, inside the block at
    /// `container`, opened; in CommonMark's order of precedence.
    fn starts(p: *Pass, container: usize) Error!Started {
        const kind = p.stack.items[container].kind;
        const indented = p.indent >= 4;
        const at = p.next_nonspace;
        const rest = p.line[at..];
        if (!indented and rest.len > 0) {
            if (rest[0] == '>') {
                p.advanceNextNonspace();
                p.advance(1);
                if (p.place.offset < p.line.len and chars.isSpaceOrTab(p.line[p.place.offset])) p.advance(1);
                try p.closeUnmatched();
                try p.addChild(.block_quote, at);
                return .container;
            }
            if (leaves.atx(rest)) |all| {
                try p.closeUnmatched();
                try p.addChild(.heading, at);
                const b = p.record();
                var h = all;
                var attributes: Span = .init(0, 0);
                if (p.attributesAt(rest[h.start..h.end])) |before| {
                    const from = p.line_start + at;
                    attributes = .init(from + @as(u32, @intCast(h.start + before)), from + @as(u32, @intCast(h.end)));
                    // The closing sequence may be before them.
                    h = leaves.atx(rest[0 .. h.start + before]) orelse aegis.assert.never("a heading less what it ends with is one");
                }
                b.data = .{ .heading = .{ .level = h.level, .setext = false, .attributes = attributes } };
                try p.lines.append(p.gpa, .{ .start = p.line_start + at + @as(u32, @intCast(h.start)), .end = p.line_start + at + @as(u32, @intCast(h.end)) });
                b.line_count = 1;
                p.toLineEnd();
                return .leaf;
            }
            if (leaves.fenceOpen(rest)) |f| {
                try p.closeUnmatched();
                try p.addChild(.code_block, at);
                const o = p.tip();
                o.fenced = true;
                o.fence_char = f.char;
                o.fence_len = f.len;
                o.fence_indent = p.indent;
                p.record().data = .{ .code = .{ .fenced = true, .info = .init(p.line_start + at + @as(u32, @intCast(f.info_start)), p.line_start + at + @as(u32, @intCast(f.info_end))) } };
                p.toLineEnd();
                p.consumed = true;
                return .leaf;
            }
            if (p.extensions.fenced_divs) if (leaves.divOpen(rest)) |d| {
                try p.closeUnmatched();
                try p.addChild(.div, at);
                const here = p.stack.items.len - 1;
                const o = p.tip();
                const outer = p.stack.items[here - 1];
                const inside = outer.kind == .div;
                o.fence_len = d.len;
                o.run_start = if (inside) outer.run_start else here;
                o.shortest = if (inside) @min(outer.shortest, d.len) else d.len;
                p.stack.items[o.run_start].run_end = here;
                const from = p.line_start + at;
                p.record().data = .{ .div = .{ .info = .init(from + @as(u32, @intCast(d.info_start)), from + @as(u32, @intCast(d.info_end))) } };
                p.toLineEnd();
                return .container;
            };
            if (rest[0] == '<') {
                const interrupting = kind == .paragraph or (!p.all_closed and !p.blank and p.tip().kind == .paragraph);
                if (leaves.htmlStart(rest, interrupting)) |html| {
                    try p.closeUnmatched();
                    try p.addChild(.html_block, p.place.offset);
                    p.tip().html = html;
                    p.record().data = .{ .html = html };
                    return .leaf;
                }
            }
            if (kind == .paragraph) if (leaves.setextUnderline(rest)) |level| {
                try p.closeUnmatched();
                try p.takeDefinitions(p.tip().block);
                const b = p.record();
                if (b.line_count != 0) {
                    b.span.start = .fromRaw(p.lines.items[b.first_line].start);
                    b.kind = .heading;
                    b.data = .{ .heading = .{ .level = level, .setext = true, .attributes = p.underlined(b.*) } };
                    p.tip().kind = .heading;
                    p.toLineEnd();
                    return .leaf;
                }
            };
            if (kind == .paragraph and p.extensions.tables) if (try p.table(rest)) return .leaf;
            if (p.thematicBreak(at)) {
                try p.closeUnmatched();
                try p.addChild(.thematic_break, at);
                p.toLineEnd();
                return .leaf;
            }
        }
        if (!indented and p.extensions.footnotes) if (references.footnoteLabel(rest, &p.work)) |label_end| {
            try p.footnote(at, rest[0..label_end]);
            return .container;
        };
        if (!indented and p.extensions.definition_lists and leaves.isDefinition(rest)) if (try p.definition(container, at)) return .container;
        if (!indented or kind == .list) if (p.listMarker(kind)) |m| {
            try p.closeUnmatched();
            const t = p.tip();
            if (t.kind != .list or t.ordered != m.ordered or t.marker != m.char) {
                try p.addChild(.list, at);
                const o = p.tip();
                o.ordered = m.ordered;
                o.marker = m.char;
                p.record().data = .{ .list = .{ .ordered = m.ordered, .start = m.start, .tight = true, .marker = m.char } };
            }
            try p.addChild(.item, at);
            p.tip().content = m.content;
            return .container;
        };
        // Indented code interrupts no paragraph, one the line would go on
        // lazily included, and no table; one in a container the line left has
        // ended.
        if (indented and p.tip().kind != .paragraph and kind != .table and !p.blank) {
            p.advance(4);
            try p.closeUnmatched();
            try p.addChild(.code_block, p.place.offset);
            p.record().data = .{ .code = .{ .fenced = false, .info = .init(p.line_start + p.place.offset, p.line_start + p.place.offset) } };
            return .leaf;
        }
        return .none;
    }

    /// Where the attributes a heading's text ends with start in it.
    fn attributesAt(p: *Pass, text: []const u8) ?usize {
        if (!p.extensions.heading_attributes) return null;
        p.work += text.len;
        return Attributes.find(text);
    }

    /// The attributes the setext heading `b` ends with, taken off its last
    /// line: a line of them alone is its text.
    fn underlined(p: *Pass, b: Block) Span {
        const none: Span = .init(0, 0);
        const last = &p.lines.items[b.first_line + b.line_count - 1];
        var end = last.end;
        while (end > last.start and chars.isSpaceOrTab(p.text[end - 1])) end -= 1;
        const text = p.text[last.start..end];
        const before = p.attributesAt(text) orelse return none;
        if (leaves.isBlank(text[0..before])) return none;
        const start = last.start + @as(u32, @intCast(before));
        last.end = start;
        return .init(start, end);
    }

    /// Opens a definition at byte `at` of the line, where it is one: in a
    /// definition list, or after a paragraph, whose lines are then terms of a
    /// new list, or of the one right before it. Also where what was open
    /// changed and the line is to be read again.
    fn definition(p: *Pass, container: usize, at: u32) Error!bool {
        const kind = p.stack.items[container].kind;
        if (kind == .paragraph) {
            // Its definitions and an alert's marker leave it as it closes, all of it maybe.
            try p.closeUnmatched();
            try p.closeTip();
            _ = try p.terms(at);
            if (p.tip().kind != .definition_list) return true;
        } else if (kind == .definition_list) {
            try p.closeUnmatched();
        } else if (container + 1 != p.stack.items.len or !try p.terms(at)) return false;
        // The line right before it is its term's, or another definition's.
        const list = p.tip();
        const tight = if (list.last_child_end) |end| end + 1 >= p.line_number else true;
        const width = ":".len;
        const offset = p.indent;
        p.advanceNextNonspace();
        p.advance(width);
        const content = offset + p.contentAfter(width);
        try p.addChild(.definition, at);
        p.tip().content = content;
        p.record().data = .{ .definition = .{ .tight = tight } };
        return true;
    }

    /// Makes the paragraph that is the tip's last child, closed, terms, and
    /// opens their list. Whether it was one.
    fn terms(p: *Pass, at: u32) Error!bool {
        const parent = p.tip();
        const block = parent.last_child orelse return false;
        if (block + 1 != p.blocks.items.len or p.blocks.items[block].kind != .paragraph) return false;
        const paragraph = p.blocks.items[block];
        const offset = p.line_start + at;
        if (p.stack.items.len + 1 > p.limits.depth.widen(usize)) return p.fail(.depth, offset, error.TooDeep);
        const joined: ?u32 = if (parent.before_last) |b| if (p.blocks.items[b].kind == .definition_list) b else null else null;
        const list = joined orelse block;
        p.blocks.shrinkRetainingCapacity(block);
        if (joined == null) try p.addRecord(offset, .{ .kind = .definition_list, .depth = paragraph.depth, .span = paragraph.span, .first_line = paragraph.first_line });
        for (0..paragraph.line_count) |i| {
            const first_line = paragraph.first_line + @as(u32, @intCast(i));
            const l = p.lines.items[first_line];
            try p.addRecord(offset, .{ .kind = .definition_term, .depth = paragraph.depth + 1, .span = .init(l.start - @intFromBool(l.spaces != 0), l.end), .first_line = first_line, .line_count = 1 });
        }
        const end = parent.last_child_end;
        parent.last_child = list;
        parent.before_last = null;
        try p.stack.append(p.gpa, .{ .kind = .definition_list, .block = list, .end_line = end orelse p.line_number, .last_child_end = end, .has_children = true });
        p.generation += 1;
        return true;
    }

    /// Adds `b` to the block table; a refusal is at `offset`.
    fn addRecord(p: *Pass, offset: u32, b: Block) Error!void {
        const count = aegis.units.Count(Limits.Block, u32).fromRaw(@intCast(p.blocks.items.len));
        if (count.compare(p.limits.blocks) != .lt) return p.fail(.blocks, offset, error.TooManyBlocks);
        p.work += 1;
        try p.blocks.append(p.gpa, b);
    }

    /// Opens a footnote's definition at the place reached, `[^label` its start:
    /// past its `]:` and the spaces after, what is on the line is its first
    /// block's, never indented code.
    fn footnote(p: *Pass, at: u32, start: []const u8) Error!void {
        p.advanceNextNonspace();
        p.advance(@intCast(start.len + "]:".len));
        try p.closeUnmatched();
        try p.addChild(.footnote, at);
        p.tip().content = 4;
        p.record().data = .{ .footnote = @intCast(p.footnotes.items.len) };
        const from = p.line_start + at;
        const block = p.tip().block;
        try p.footnotes.append(p.gpa, .{
            .label = .init(from + @as(u32, "[^".len), from + @as(u32, @intCast(start.len))),
            .block = block,
            .end = block + 1,
            .key = try p.keyed(start["[^".len..]),
        });
        p.findNextNonspace();
        p.advanceNextNonspace();
    }

    /// GFM's table: a delimiter row under a paragraph's last line with as
    /// many cells. That line becomes the table's header row; the lines
    /// before it stay a paragraph.
    fn table(p: *Pass, rest: []const u8) Error!bool {
        const columns = leaves.delimiterRow(rest) orelse return false;
        const b = p.record();
        if (b.line_count == 0) return false;
        const header = p.lines.items[b.first_line + b.line_count - 1];
        if (header.spaces != 0 or leaves.Cells.count(header.of(p.text)) != columns) return false;
        try p.closeUnmatched();
        p.generation += 1;
        if (b.line_count == 1) {
            b.kind = .table;
            // A setext underline of definitions alone took them from the
            // paragraph's start.
            b.span.start = .fromRaw(header.start);
            p.tip().kind = .table;
        } else {
            // The paragraph ends a line sooner; the table starts there.
            const paragraph = p.record();
            paragraph.line_count -= 1;
            p.lines.shrinkRetainingCapacity(p.lines.items.len - 1);
            paragraph.span.end = .fromRaw(p.lines.items[paragraph.first_line + paragraph.line_count - 1].end);
            try p.closeTip();
            try p.addChild(.table, 0);
            const t = p.record();
            t.span = .init(header.start, header.start);
            t.first_line = @intCast(p.lines.items.len);
            try p.lines.append(p.gpa, header);
            t.line_count = 1;
        }
        p.record().data = .{ .table = @intCast(columns) };
        try p.addLine();
        p.toLineEnd();
        p.consumed = true;
        return true;
    }

    /// Counts the empty cells the table's row at the place reached is given,
    /// one for each column it lacks.
    fn fillRow(p: *Pass) Error!void {
        const at = p.line_start + p.place.offset;
        const row = p.line[p.place.offset..];
        p.work += row.len;
        const columns: usize = p.record().data.table;
        p.filled = p.filled.add(.fromRaw(@intCast(columns -| leaves.Cells.count(row)))) catch return p.fail(.cells, at, error.TooManyCells);
        if (p.filled.compare(p.limits.cells) == .gt) return p.fail(.cells, at, error.TooManyCells);
    }

    const ListMarker = struct { ordered: bool, start: u32, char: u8, content: u32 };

    /// A list item's marker at the place reached (§5.2), read and passed
    /// with the spaces after it that its content's indentation takes.
    fn listMarker(p: *Pass, container: Kind) ?ListMarker {
        if (p.indent >= 4) return null;
        const rest = p.line[p.next_nonspace..];
        const m = leaves.listMarker(rest) orelse return null;
        // An item interrupting a paragraph starts at 1 and holds something.
        if (container == .paragraph and ((m.ordered and m.start != 1) or leaves.isBlank(rest[m.width..]))) return null;
        const marker_offset = p.indent;
        p.advanceNextNonspace();
        p.advance(@intCast(m.width));
        return .{ .ordered = m.ordered, .start = m.start, .char = m.char, .content = marker_offset + p.contentAfter(@intCast(m.width)) };
    }

    /// The columns from the start of a marker `width` wide, which the place
    /// reached is after, to what follows it: past the spaces its content's
    /// indentation takes.
    fn contentAfter(p: *Pass, width: u32) u32 {
        const spaces = p.place;
        while (true) {
            p.advance(1);
            if (p.place.column - spaces.column >= 5 or p.place.offset >= p.line.len or !chars.isSpaceOrTab(p.line[p.place.offset])) break;
        }
        const blank_item = p.place.offset >= p.line.len;
        const spaces_after = p.place.column - spaces.column;
        var padding = width + spaces_after;
        if (spaces_after >= 5 or spaces_after < 1 or blank_item) {
            // Content indented five columns or more is indented code
            // inside the item: the item's content starts one space after
            // the marker.
            padding = width + 1;
            p.place = spaces;
            if (p.place.offset < p.line.len and chars.isSpaceOrTab(p.line[p.place.offset])) p.advance(1);
        }
        return padding;
    }

    /// The record of the block at the tip.
    fn record(p: *Pass) *Block {
        return &p.blocks.items[p.tip().block];
    }

    /// Opens a block of `kind` at byte `at` of the line, closing the tip
    /// until it can hold one.
    fn addChild(p: *Pass, kind: Kind, at: u32) Error!void {
        while (!p.tip().kind.holds(kind)) try p.closeTip();
        const parent_index = p.stack.items.len - 1;
        const offset = p.line_start + at;
        const depth = parent_index;
        if (kind.container() and depth + 1 > p.limits.depth.widen(usize)) return p.fail(.depth, offset, error.TooDeep);
        const parent = &p.stack.items[parent_index];
        // A blank line between two of a list's items, or between two
        // blocks an item holds, makes the list loose.
        if (parent.last_child_end) |end| if (end + 1 < p.line_number) switch (parent.kind) {
            .list => p.blocks.items[parent.block].data.list.tight = false,
            .item => p.blocks.items[p.stack.items[parent_index - 1].block].data.list.tight = false,
            .definition => p.blocks.items[parent.block].data.definition.tight = false,
            else => {},
        };
        parent.has_children = true;
        parent.before_last = parent.last_child;
        parent.last_child = @intCast(p.blocks.items.len);
        try p.addRecord(offset, .{
            .kind = kind.record(),
            .depth = @intCast(depth),
            .span = .init(offset, offset),
            .first_line = @intCast(p.lines.items.len),
        });
        try p.stack.append(p.gpa, .{ .kind = kind, .block = @intCast(p.blocks.items.len - 1), .end_line = p.line_number });
        p.generation += 1;
    }

    /// The rest of the line, from the place reached, to the leaf at the
    /// tip; a tab taken in part gives its rest as spaces.
    fn addLine(p: *Pass) Error!void {
        var start = p.place.offset;
        var spaces: u8 = 0;
        if (p.place.partial_tab) {
            start += 1;
            spaces = p.place.rest();
        }
        try p.lines.append(p.gpa, .{ .start = p.line_start + start, .end = p.line_start + @as(u32, @intCast(p.line.len)), .spaces = spaces });
        p.record().line_count += 1;
    }

    /// The line belongs to the tip, and so to every block open: its end is
    /// theirs, passed down to each as its child closes.
    fn touch(p: *Pass) void {
        const t = p.tip();
        if (t.kind != .document) p.extend(t);
    }

    /// The line's end is the end of the open block `o`.
    fn extend(p: *Pass, o: *Open) void {
        o.end_line = p.line_number;
        p.blocks.items[o.block].span.end = .fromRaw(p.line_start + @as(u32, @intCast(p.line.len)));
    }

    fn closeUnmatched(p: *Pass) Error!void {
        if (p.all_closed) return;
        while (p.stack.items.len - 1 > p.matched) try p.closeTip();
        p.all_closed = true;
    }

    /// Closes the block at the tip: its last steps, then its end given to
    /// its parent.
    fn closeTip(p: *Pass) Error!void {
        const open = p.stack.pop() orelse aegis.assert.never("the document stays open");
        p.work += 1;
        p.generation += 1;
        var end = p.blocks.items[open.block].span.end;
        if (open.kind == .div and open.run_start != p.stack.items.len) p.stack.items[open.run_start].run_end = p.stack.items.len - 1;
        switch (open.kind) {
            .document => aegis.assert.never("the document stays open"),
            .paragraph => try p.closeParagraph(open),
            .block_quote => try p.closeQuote(open),
            .footnote => p.footnotes.items[p.blocks.items[open.block].data.footnote].end = @intCast(p.blocks.items.len),
            .code_block => if (!open.fenced) p.trimIndented(open),
            else => {},
        }
        // A paragraph of definitions alone has left the table; any other
        // leaf's span holds its lines, blank ones at its end included.
        if (open.block < p.blocks.items.len) {
            const b = &p.blocks.items[open.block];
            if (b.line_count != 0) {
                const last: Span.Offset = .fromRaw(p.lines.items[b.first_line + b.line_count - 1].end);
                if (last.compare(b.span.end) == .gt) b.span.end = last;
            }
            end = b.span.end;
            p.measure(b.*);
        }
        const parent = p.tip();
        parent.last_child_end = open.end_line;
        if (parent.kind == .document) return;
        parent.end_line = @max(parent.end_line, open.end_line);
        const own = &p.blocks.items[parent.block].span.end;
        if (end.compare(own.*) == .gt) own.* = end;
    }

    /// Front matter found at the text's start, as its first block: its
    /// lines into the line table, its body's into the block's.
    fn frontMatter(p: *Pass, f: front_matter.Found) Error!void {
        const count = aegis.units.Count(Limits.Block, u32).fromRaw(0);
        if (count.compare(p.limits.blocks) != .lt) return p.fail(.blocks, 0, error.TooManyBlocks);
        const first_line: u32 = @intCast(p.lines.items.len);
        var at: u32 = 0;
        while (at < f.next) {
            var end = at;
            while (end < f.next and p.text[end] != '\n' and p.text[end] != '\r') end += 1;
            try p.line_starts.append(p.gpa, at);
            p.work += end - at + 1;
            p.line_number += 1;
            if (at >= f.body_start and at < f.close_start) try p.lines.append(p.gpa, .{ .start = at, .end = end });
            at = end;
            if (at < f.next) at += if (p.text[at] == '\r' and at + 1 < p.text.len and p.text[at + 1] == '\n') 2 else 1;
        }
        const b: Block = .{
            .kind = .front_matter,
            .depth = 0,
            .span = .init(0, f.close_end),
            .first_line = first_line,
            .line_count = @as(u32, @intCast(p.lines.items.len)) - first_line,
            .data = .{ .front_matter = f.format },
        };
        try p.blocks.append(p.gpa, b);
        p.stack.items[0].last_child_end = p.line_number - 1;
    }

    /// Counts what of `b` the inline pass reads at once: a paragraph's or a
    /// heading's lines together, a table's cells a row at most. No other
    /// block has inlines.
    fn measure(p: *Pass, b: Block) void {
        const lines = p.lines.items[b.first_line..][0..b.line_count];
        var marks: Marks = .{};
        switch (b.kind) {
            .paragraph, .heading => for (lines) |l| marks.add(l.of(p.text), p.extensions),
            .table => for (lines) |l| {
                var row: Marks = .{};
                row.add(l.of(p.text), p.extensions);
                p.work += row.bytes;
                marks.widen(row);
            },
            else => return,
        }
        if (b.kind != .table) p.work += marks.bytes;
        p.marks.widen(marks);
    }

    /// The first paragraph of a quote that no other block holds makes it an
    /// alert where its first line, the quote's own, is an alert's marker. The
    /// line is taken from the paragraph.
    fn takeAlert(p: *Pass, block: u32) void {
        if (!p.extensions.alerts or p.stack.items.len != 2 or p.tip().kind != .block_quote) return;
        const quote = p.tip();
        const b = &p.blocks.items[block];
        if (block != quote.block + 1 or b.line_count == 0) return;
        const q = &p.blocks.items[quote.block];
        const line = p.lines.items[b.first_line];
        const before: Span = .init(q.span.start.raw(), line.start);
        for (before.past(">".len).of(p.text)) |c| {
            p.work += 1;
            if (!chars.isSpaceOrTab(c)) return;
        }
        const marker = leaves.alert(line.of(p.text)) orelse return;
        q.kind = .alert;
        q.data = .{ .alert = .{ .kind = marker.kind, .marker = .init(line.start, line.start + @as(u32, @intCast(marker.len))) } };
        quote.marker_line = b.first_line;
        b.first_line += 1;
        b.line_count -= 1;
    }

    /// An alert that holds nothing is a quote of what would have been its
    /// marker.
    fn closeQuote(p: *Pass, open: Open) Error!void {
        const q = &p.blocks.items[open.block];
        if (q.kind != .alert or open.block != p.blocks.items.len - 1) return;
        q.kind = .block_quote;
        q.data = .none;
        const line = p.lines.items[open.marker_line];
        const b: Block = .{ .kind = .paragraph, .depth = q.depth + 1, .span = .init(line.start, line.end), .first_line = open.marker_line, .line_count = 1 };
        try p.blocks.append(p.gpa, b);
        p.measure(b);
    }

    /// A paragraph's alert marker and definitions taken; a paragraph of
    /// nothing else is no block of the table, though a list's looseness
    /// counted it as one.
    fn closeParagraph(p: *Pass, open: Open) Error!void {
        p.takeAlert(open.block);
        try p.takeDefinitions(open.block);
        const b = &p.blocks.items[open.block];
        if (b.line_count == 0) {
            aegis.assert.invariant(open.block == p.blocks.items.len - 1, "a paragraph closes as the last block opened");
            p.lines.shrinkRetainingCapacity(b.first_line);
            p.blocks.shrinkRetainingCapacity(open.block);
            const parent = p.tip();
            parent.last_child = parent.before_last;
            parent.before_last = null;
            return;
        }
        const first = p.lines.items[b.first_line];
        b.span.start = .fromRaw(first.start - @intFromBool(first.spaces != 0));
    }

    /// Indented code's trailing blank lines are not its own (§4.4).
    fn trimIndented(p: *Pass, open: Open) void {
        const b = &p.blocks.items[open.block];
        while (b.line_count > 0 and leaves.isBlank(p.lines.items[b.first_line + b.line_count - 1].of(p.text))) b.line_count -= 1;
        aegis.assert.invariant(b.line_count > 0, "indented code begins with a line that is not blank");
        const first = p.lines.items[b.first_line];
        const last = p.lines.items[b.first_line + b.line_count - 1];
        b.span = .init(first.start - @intFromBool(first.spaces != 0), last.end);
    }

    /// The link reference definitions a paragraph begins with, into the
    /// label table, their lines taken from it.
    fn takeDefinitions(p: *Pass, block: u32) Error!void {
        const b = &p.blocks.items[block];
        if (b.line_count == 0) return;
        const lines = p.lines.items[b.first_line..][0..b.line_count];
        p.paragraph = lines;
        if (lines[0].spaces != 0 or lines[0].start >= p.text.len or p.text[lines[0].start] != '[') return;
        p.joined.clearRetainingCapacity();
        p.joined_lines.clearRetainingCapacity();
        for (lines, 0..) |l, i| {
            if (i != 0) try p.joined.append(p.gpa, '\n');
            try p.joined_lines.append(p.gpa, p.joined.items.len);
            try p.joined.appendNTimes(p.gpa, ' ', l.spaces);
            try p.joined.appendSlice(p.gpa, l.of(p.text));
        }
        p.work += p.joined.items.len;
        var at: usize = 0;
        var cursor: usize = 0;
        while (at < p.joined.items.len and p.joined.items[at] == '[') {
            const d = references.parse(p.joined.items[at..], &p.work) orelse break;
            if (!try p.define(d, at, &cursor)) break;
            at += d.len;
        }
        // `define` added references and keys, never lines: `b` still holds.
        if (at == 0) return;
        var taken: u32 = 0;
        while (taken < lines.len and p.joined_lines.items[taken] < at) taken += 1;
        b.first_line += taken;
        b.line_count -= taken;
    }

    /// A definition read at `at` in the joined lines, into the label
    /// table; false where its label normalizes to nothing.
    fn define(p: *Pass, d: references.Definition, at: usize, cursor: *usize) Error!bool {
        const key = try p.keyed(p.joined.items[at + d.label.start .. at + d.label.end]);
        if (key.len == 0) return false;
        p.work += d.len;
        const where = p.source(at, cursor);
        const count = aegis.units.Count(Limits.Reference, u32).fromRaw(@intCast(p.references.items.len));
        if (count.compare(p.limits.references) != .lt) return p.fail(.references, where, error.TooManyReferences);
        // In the text's order: the cursor only moves forward.
        const label_span = p.span(at, d.label, cursor);
        const destination = p.span(at, d.destination, cursor);
        const title: ?Span = if (d.title) |t| p.span(at, t, cursor) else null;
        try p.references.append(p.gpa, .{
            .label = label_span,
            .destination = destination,
            .title = title,
            .key = key,
        });
        return true;
    }

    /// `label` normalized, after the keys there are.
    fn keyed(p: *Pass, label: []const u8) Error!Reference.Key {
        const start = p.keys.items.len;
        var keys: std.Io.Writer.Allocating = .fromArrayList(p.gpa, &p.keys);
        defer p.keys = keys.toArrayList();
        references.normalize(label, &keys.writer, &p.scratch, p.gpa) catch return error.OutOfMemory;
        return .{ .start = @intCast(start), .len = @intCast(keys.writer.end - start) };
    }

    fn span(p: *Pass, at: usize, r: references.Range, cursor: *usize) Span {
        const start = p.source(at + r.start, cursor);
        return .init(start, @max(start, p.source(at + r.end, cursor)));
    }

    /// The text's offset of joined offset `j`; `cursor`, the line last
    /// mapped, only moves forward.
    fn source(p: *Pass, j: usize, cursor: *usize) u32 {
        const begins = p.joined_lines.items;
        while (cursor.* + 1 < begins.len and begins[cursor.* + 1] <= j) cursor.* += 1;
        const l = p.paragraph[cursor.*];
        const into = j - begins[cursor.*];
        if (into < l.spaces) return l.start - 1;
        return l.start + @as(u32, @intCast(into - l.spaces));
    }
};
