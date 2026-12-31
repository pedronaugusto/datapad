//! One leaf's inlines (CommonMark 0.31.2 §6): a paragraph's or a heading's
//! lines joined by line feeds, read once from left to right into a list of
//! items, emphasis matched at each link's end and at the leaf's end, then
//! given out as events with spans in the document's text.
//!
//! Everything the leaf needs lies in one block sized by its length and its
//! marks (`counts`), which `Events` sizes once for every leaf: reading one
//! allocates nothing.
const Leaf = @This();
const std = @import("std");
const aegis = @import("aegis");
const Span = @import("../Span.zig");
const Block = @import("../block/Block.zig");
const Document = @import("../Document.zig");
const Resolver = @import("../Resolver.zig");
const event = @import("../event.zig");
const chars = @import("../scan/chars.zig");
const Marks = @import("../scan/Marks.zig");
const items = @import("items.zig");
const delimiters = @import("delimiters.zig");
const links = @import("links.zig");
const references = @import("../block/references.zig");
const code = @import("code.zig");
const math = @import("math.zig");
const html = @import("html.zig");
const autolink = @import("autolink.zig");
const reference = @import("reference.zig");
const extended = @import("extended.zig");
const smart = @import("smart.zig");
const emojis = @import("../scan/Emoji.zig");

const none = items.none;

/// A link or an image the leaf holds.
pub const Record = struct {
    link: event.Link,
    image: bool,
    /// From its `[`, `![` or `<` to its last byte.
    span: Span,
    /// Its reference passed the expansion limit.
    over: bool = false,
};

/// A link's title and label, which `Events.title` and `Events.label` give,
/// with the destination the link carries, which a lookup checks.
pub const Part = struct {
    destination: Span,
    title: ?Span,
    label: ?Span,
};

/// The bytes reference links have reproduced so far, against the limit.
pub const Expansion = struct {
    used: u64 = 0,
    limit: u64,
};

pub const Memory = aegis.parts.Block(struct {
    joined: []u8,
    line_joined: []u32,
    line_source: []u32,
    items: []items.Item,
    delimiters: []delimiters.Delimiter,
    brackets: []links.Bracket,
    records: []Record,
    parts: []Part,
    /// Where the caller's resolver leads the link of each part, where there is
    /// a resolver.
    targets: []?Resolver.Target,
    runs: []code.Run,
    run_next: []u32,
    run_heads: []u32,
    collapsed: []u8,
    folded: []u8,
});

/// What a leaf of `marks` needs, or of fewer of each. Text alone takes a byte
/// for each of its own; a mark, what it can make:
///
/// - An item and the text before it for each mark read, or an item for each
///   byte where that is fewer; two of no bytes around each bare URL. Then two
///   items for each match of two delimiters or more, and four for each bare
///   address.
/// - A link for each pair of brackets, pair of angle brackets, bare URL and
///   bare address, and a title or a label for a pair of brackets alone.
/// - With a resolver, a place for where it leads each pair of brackets.
pub fn counts(marks: Marks, resolved: bool) Memory.Counts {
    const bytes: usize = marks.bytes;
    const pieces = @as(usize, marks.lines) +| marks.pipes;
    const met = pieces +| marks.delimiters +| marks.backticks +| marks.dollars +| marks.opening +| marks.closing +|
        marks.less +| marks.greater +| marks.escapes +| marks.replaced +| 2 *| @as(usize, marks.urls);
    const listed = @min(2 *| met, bytes +| 2 *| @as(usize, marks.urls));
    const pairs: usize = @min(marks.opening, marks.closing);
    const angles: usize = @min(marks.less, marks.greater);
    return .{
        .joined = bytes,
        .line_joined = pieces,
        .line_source = pieces,
        // One more: the text after the last mark.
        .items = listed +| marks.delimiters +| 4 *| @as(usize, marks.addresses) +| 1,
        .delimiters = marks.delimiters,
        .brackets = marks.opening,
        .records = pairs +| angles +| marks.urls +| marks.addresses,
        .parts = pairs,
        .targets = if (resolved) pairs else 0,
        .runs = marks.backticks,
        .run_next = marks.backticks,
        .run_heads = @as(usize, marks.backticks) +| 1,
        .collapsed = links.Scratch.collapsed_len,
        .folded = links.Scratch.folded_len,
    };
}

/// The joined text. A table cell's is without the backslash before each
/// `|`, as cmark-gfm reads a cell: every construct in it sees the pipe alone.
s: []const u8,
/// Where each line starts in the joined text and in the document's. A
/// cell's line is in pieces, a new one after each `|`: a pipe's own place in
/// the document's text is its backslash's.
line_joined: []const u32,
line_source: []const u32,
list: items.List,
records: []Record,
parts: []Part,
targets: []?Resolver.Target = &.{},
part_count: u32 = 0,
/// The next item to give out.
cursor: u32,
/// In a code span, math or raw HTML over lines: where its next piece starts.
piece: u32 = none,
/// The images `next` is in: a footnote named in one's text is not in the
/// page's.
images: u32 = 0,
/// A task list item's marker (GFM) this leaf begins with, given before its
/// content: whether it is checked, and its `[` to `]` in the joined text.
task: ?Task = null,

pub const Task = struct { done: bool, start: u32, end: u32 };

/// No leaf: nothing to give out, and no link's parts.
pub const empty: Leaf = .{
    .s = "",
    .line_joined = &.{},
    .line_source = &.{},
    .list = .{ .items = &.{} },
    .records = &.{},
    .parts = &.{},
    .cursor = none,
};

/// Where a leaf is, where what it reads as depends on it.
pub const Place = enum {
    /// A paragraph, the first block of a list item: GFM reads a task list
    /// item's marker at its start.
    item_start,
    /// A GFM table's cell: one line, each `|` in it after a backslash, which
    /// is the pipe's and no part of what the cell reads as.
    cell,
    other,
};

/// Reads the leaf at `place` whose content lines are `lines` into `memory`,
/// laid out by `counts` of at least its marks.
pub fn read(memory: Memory, document: *const Document, lines: []const Block.Line, expansion: *Expansion, place: Place, work: *u64) Leaf {
    const m = memory.parts();
    const text = document.text();
    var n: usize = 0;
    // Where the last line starts, and how many pieces the lines are in.
    var last: usize = 0;
    var pieces: usize = 0;
    for (lines, 0..) |l, i| {
        if (i != 0) {
            m.joined[n] = '\n';
            n += 1;
        }
        last = n;
        m.line_joined[pieces] = @intCast(n);
        m.line_source[pieces] = l.start;
        pieces += 1;
        const bytes = l.of(text);
        var from: usize = 0;
        if (place == .cell) while (std.mem.findScalarPos(u8, bytes, from, '|')) |bar| {
            aegis.assert.invariant(bar > from and bytes[bar - 1] == '\\', "a cell's pipe follows a backslash");
            const before = bytes[from .. bar - 1];
            @memcpy(m.joined[n..][0..before.len], before);
            n += before.len;
            m.joined[n] = '|';
            n += 1;
            from = bar + 1;
            m.line_joined[pieces] = @intCast(n);
            m.line_source[pieces] = l.start + @as(u32, @intCast(from));
            pieces += 1;
        };
        const rest = bytes[from..];
        @memcpy(m.joined[n..][0..rest.len], rest);
        n += rest.len;
    }
    // Joining reads each byte, a cell's backslashes left out too, and listing
    // the code spans' backtick runs reads each joined one.
    work.* += 2 * n + (pieces - lines.len);
    // A paragraph's final spaces and tabs are not its content.
    while (n > last and chars.isSpaceOrTab(m.joined[n - 1])) n -= 1;
    var leaf: Leaf = .{
        .s = m.joined[0..n],
        .line_joined = m.line_joined[0..pieces],
        .line_source = m.line_source[0..pieces],
        .list = .{ .items = m.items },
        .records = m.records[0..0],
        .parts = m.parts,
        .targets = m.targets,
        .cursor = none,
    };
    var p: Parser = .{
        .leaf = &leaf,
        .document = document,
        .place = place,
        .s = leaf.s,
        .delimiters = .{ .entries = m.delimiters },
        .brackets = .{ .entries = m.brackets },
        .runs = .build(leaf.s, m.runs, m.run_next, m.run_heads),
        .scratch = .{ .collapsed = m.collapsed, .folded = m.folded },
        .records = m.records,
        .expansion = expansion,
        .work = work,
    };
    if (place == .item_start and document.extensions.task_lists) leaf.task = taskMarker(leaf.s);
    if (leaf.task) |t| p.pos = t.end;
    p.run();
    leaf.records = m.records[0..p.record_count];
    leaf.cursor = leaf.list.head;
    return leaf;
}

/// A task list item's marker at the start of `s` (GFM): spaces, `[`, a
/// space, a tab or an `x` in either case, `]`, then whitespace before
/// anything else.
fn taskMarker(s: []const u8) ?Task {
    var i: usize = 0;
    while (i < s.len and s[i] == ' ') i += 1;
    if (s.len < i + 4 or s[i] != '[' or s[i + 2] != ']') return null;
    const done = switch (s[i + 1]) {
        ' ', '\t' => false,
        'x', 'X' => true,
        else => return null,
    };
    switch (s[i + 3]) {
        ' ', '\t', '\n' => {},
        else => return null,
    }
    return .{ .done = done, .start = @intCast(i), .end = @intCast(i + 3) };
}

/// Where the joined text's offset `j` lies in the document's text; at a
/// cell's `|`, before the backslash that is the pipe's.
pub fn source(leaf: *const Leaf, j: usize) u32 {
    var low: usize = 0;
    var high: usize = leaf.line_joined.len;
    while (high - low > 1) {
        const mid = low + (high - low) / 2;
        if (leaf.line_joined[mid] <= j) low = mid else high = mid;
    }
    return leaf.line_source[low] + @as(u32, @intCast(j - leaf.line_joined[low]));
}

pub fn spanOf(leaf: *const Leaf, start: usize, end: usize) Span {
    return .init(leaf.source(start), leaf.source(end));
}

/// A link's title and label, checked to be this leaf's.
pub fn part(leaf: *const Leaf, link: event.Link) ?Part {
    if (link.parts == event.Link.none) return null;
    aegis.assert.invariant(link.parts < leaf.part_count and std.meta.eql(leaf.parts[link.parts].destination, link.destination), "a link's title and label are read while its leaf is");
    return leaf.parts[link.parts];
}

/// Where the caller's resolver leads `link`, checked to be this leaf's.
pub fn target(leaf: *const Leaf, link: event.Link) ?Resolver.Target {
    if (leaf.part(link) == null or leaf.targets.len == 0) return null;
    return leaf.targets[link.parts];
}

/// The next event of the leaf's content, or null at its end. A leaf knows no
/// other, so a footnote's reference has its definition and no number yet: its
/// `use` is 1 where it counts, and 0 in an image's text.
pub fn next(leaf: *Leaf) error{ExpansionTooLarge}!?event.Event {
    if (leaf.task) |t| {
        leaf.task = null;
        return .{ .span = leaf.spanOf(t.start, t.end), .kind = .{ .task = t.done } };
    }
    const list = &leaf.list;
    while (leaf.cursor != none) {
        const at = leaf.cursor;
        const it = list.items[at];
        switch (it.kind) {
            .text, .delimiter, .bracket => {
                // A run of text items is one event: they never cross a line.
                var end = it.end;
                var following = it.next;
                while (following != none and list.items[following].textual() and list.items[following].start == end) {
                    end = list.items[following].end;
                    following = list.items[following].next;
                }
                leaf.cursor = following;
                if (end == it.start) continue;
                return .{ .span = leaf.spanOf(it.start, end), .kind = .text };
            },
            .escape => {
                leaf.cursor = it.next;
                // The character and the backslash right before it, which a cell's joined text leaves out.
                const end = leaf.source(it.end);
                return .{ .span = .init(end - 2, end), .kind = .escape };
            },
            .soft_break, .hard_break => {
                leaf.cursor = it.next;
                return .{ .span = leaf.spanOf(it.start, it.end), .kind = if (it.kind == .soft_break) .soft_break else .hard_break };
            },
            .reference => {
                leaf.cursor = it.next;
                return .{ .span = leaf.spanOf(it.start, it.end), .kind = .{ .reference = .{ .first = @intCast(it.a), .second = @intCast(it.b) } } };
            },
            .emoji => {
                leaf.cursor = it.next;
                return .{ .span = leaf.spanOf(it.start, it.end), .kind = .{ .emoji = @fromBackingInt(@intCast(it.a)) } };
            },
            .footnote => {
                leaf.cursor = it.next;
                return .{ .span = leaf.spanOf(it.start, it.end), .kind = .{ .footnote_reference = .{
                    .number = 0,
                    .use = @intFromBool(leaf.images == 0),
                    .definition = it.a,
                    .label = leaf.spanOf(it.start + "[^".len, it.end - "]".len),
                } } };
            },
            .code, .math, .math_display, .html => {
                // One piece per line: a code span's or math's content, raw HTML whole.
                const from: u32 = if (leaf.piece != none) leaf.piece else if (it.kind == .html) it.start else it.a;
                const to: u32 = if (it.kind == .html) it.end else it.b;
                const piece_end = if (std.mem.findScalarPos(u8, leaf.s[0..to], from, '\n')) |nl| nl else to;
                if (piece_end < to) {
                    leaf.piece = @intCast(piece_end + 1);
                } else {
                    leaf.piece = none;
                    leaf.cursor = it.next;
                }
                const piece = leaf.spanOf(from, piece_end);
                const whole = leaf.spanOf(it.start, it.end);
                return .{ .span = whole, .kind = switch (it.kind) {
                    .code => .{ .code = piece },
                    .html => .{ .html = piece },
                    else => .{ .math = .{ .content = piece, .display = it.kind == .math_display } },
                } };
            },
            .emphasis_open, .strong_open, .mark_open => {
                leaf.cursor = it.next;
                const node: event.Node = switch (it.kind) {
                    .strong_open => .strong,
                    .mark_open => marked(it),
                    else => .emphasis,
                };
                return .{ .span = leaf.spanOf(it.start, list.items[it.a].end), .kind = .{ .enter = node } };
            },
            .emphasis_close, .strong_close, .mark_close => {
                leaf.cursor = it.next;
                const node: event.Node = switch (it.kind) {
                    .strong_close => .strong,
                    .mark_close => marked(it),
                    else => .emphasis,
                };
                return .{ .span = leaf.spanOf(list.items[it.a].start, it.end), .kind = .{ .exit = node } };
            },
            .link_open, .link_close => {
                const r = leaf.records[it.a];
                if (it.kind == .link_open and r.over) return error.ExpansionTooLarge;
                leaf.cursor = it.next;
                if (r.image) if (it.kind == .link_open) {
                    leaf.images += 1;
                } else {
                    leaf.images -= 1;
                };
                const node: event.Node = if (r.image) .{ .image = r.link } else .{ .link = r.link };
                return .{ .span = r.span, .kind = if (it.kind == .link_open) .{ .enter = node } else .{ .exit = node } };
            },
        }
    }
    return null;
}

/// The node a mark's opening or closing item is of.
fn marked(it: items.Item) event.Node {
    return switch (@as(items.Mark, @fromBackingInt(@intCast(it.b)))) {
        .strikethrough => .strikethrough,
        .superscript => .superscript,
        .subscript => .subscript,
        .highlight => .highlight,
        .insert => .insert,
    };
}

/// The record of the link whose enter `next` refused: where the limit was
/// passed.
pub fn refused(leaf: *const Leaf) Span {
    return leaf.records[leaf.list.items[leaf.cursor].a].span;
}

/// The bytes that start an inline construct; every other byte is text.
const special = specials("");

/// Those, and the ones of the syntaxes past GitHub's.
const special_marked = specials("^=+'\"-.:");

fn specials(more: []const u8) [256]bool {
    var t: [256]bool = @splat(false);
    // `w`, `h` and `f` start GFM's extended www and URL autolinks, and a
    // cell's `|` is an escape.
    for ("\n\\`$*_~[!]<&whf|") |c| t[c] = true;
    for (more) |c| t[c] = true;
    return t;
}

const Parser = struct {
    leaf: *Leaf,
    document: *const Document,
    place: Place,
    s: []const u8,
    pos: usize = 0,
    text_start: usize = 0,
    delimiters: delimiters.Stack,
    brackets: links.Stack,
    runs: code.Table,
    html_scan: html.Scan = .{},
    url_scan: extended.Scan = .{},
    scratch: links.Scratch,
    records: []Record,
    record_count: u32 = 0,
    expansion: *Expansion,
    /// The steps the inline pass takes: bytes and items read, every scan's
    /// included. Linear in the leaf, which the pathological tests hold it to.
    work: *u64,

    /// The text read since the last item, up to `end`, as an item.
    fn flush(p: *Parser, end: usize) void {
        if (end > p.text_start) _ = p.leaf.list.append(.{ .start = @intCast(p.text_start), .end = @intCast(end), .kind = .text });
    }

    /// The text before it, then an item from `start` to `end`; reading goes
    /// on after it.
    fn add(p: *Parser, start: usize, end: usize, kind: items.Kind, a: u32, b: u32) u32 {
        p.flush(start);
        const at = p.leaf.list.append(.{ .start = @intCast(start), .end = @intCast(end), .kind = kind, .a = a, .b = b });
        p.pos = end;
        p.text_start = end;
        return at;
    }

    /// A link's text that is its URL, from the end of the item last added to
    /// `end`: no construct is read in it, but in a cell each `|` is an
    /// escape, and with `decoded` a character reference is one.
    fn literal(p: *Parser, end: usize, decoded: bool) void {
        const s = p.s[0..end];
        p.work.* += end - p.pos;
        while (p.pos < end) {
            if (p.place == .cell and s[p.pos] == '|') {
                _ = p.add(p.pos, p.pos + 1, .escape, 0, 0);
            } else if (decoded and s[p.pos] == '&') {
                if (reference.at(s, p.pos, p.work)) |r| {
                    _ = p.add(p.pos, r.end, .reference, r.first, r.second);
                } else p.pos += 1;
            } else p.pos += 1;
        }
    }

    /// Reads from `pos`: the leaf's start, or past a task marker.
    fn run(p: *Parser) void {
        const s = p.s;
        while (p.pos < s.len and chars.isSpaceOrTab(s[p.pos])) p.pos += 1;
        p.text_start = p.pos;
        const extensions = p.document.extensions;
        const starts = if (extensions.marked()) &special_marked else &special;
        while (p.pos < s.len) {
            p.work.* += 1;
            const c = s[p.pos];
            if (!starts[c]) {
                p.pos += 1;
                continue;
            }
            switch (c) {
                '\n' => p.lineEnding(),
                '\\' => p.backslash(),
                '`' => p.backticks(),
                '$' => if (p.document.extensions.math) p.dollars() else {
                    p.pos += 1;
                },
                '*', '_' => p.delimiterRun(c),
                '~' => if (extensions.strikethrough or extensions.subscript) p.delimiterRun(c) else {
                    p.pos += 1;
                },
                '^' => if (extensions.superscript) p.delimiterRun(c) else {
                    p.pos += 1;
                },
                '=' => if (extensions.highlight) p.delimiterRun(c) else {
                    p.pos += 1;
                },
                '+' => if (extensions.insert) p.delimiterRun(c) else {
                    p.pos += 1;
                },
                '\'', '"' => if (extensions.smart_punctuation) p.quote(c) else {
                    p.pos += 1;
                },
                '-' => if (extensions.smart_punctuation) p.hyphens() else {
                    p.pos += 1;
                },
                '.' => if (extensions.smart_punctuation and std.mem.startsWith(u8, s[p.pos..], "...")) {
                    _ = p.add(p.pos, p.pos + 3, .reference, 0x2026, 0);
                } else {
                    p.pos += 1;
                },
                ':' => if (!extensions.emoji or !p.named()) {
                    p.pos += 1;
                },
                '[' => if (!p.wiki(false)) p.openBracket(1, false),
                '!' => if (p.pos + 1 < s.len and s[p.pos + 1] == '[') {
                    if (!p.wiki(true)) p.openBracket(2, true);
                } else {
                    p.pos += 1;
                },
                ']' => p.closeBracket(),
                '<' => p.angle(),
                'w', 'h', 'f' => if (p.document.extensions.autolinks) p.bareUrl() else {
                    p.pos += 1;
                },
                '&' => if (reference.at(s, p.pos, p.work)) |r| {
                    _ = p.add(p.pos, r.end, .reference, r.first, r.second);
                } else {
                    p.pos += 1;
                },
                '|' => if (p.place == .cell) {
                    _ = p.add(p.pos, p.pos + 1, .escape, 0, 0);
                } else {
                    p.pos += 1;
                },
                else => aegis.assert.never("only a special byte stops the text"),
            }
        }
        p.flush(s.len);
        delimiters.process(&p.delimiters, &p.leaf.list, delimiters.none, p.work);
        if (p.document.extensions.autolinks) p.emails();
    }

    /// GFM's extended e-mail autolinks, found as cmark-gfm finds them: in
    /// the text emphasis left, a run of text items outside any link at a
    /// time. A run with an address becomes one text item, split around it.
    fn emails(p: *Parser) void {
        const list = &p.leaf.list;
        var inside: usize = 0;
        var at = list.head;
        while (at != none) {
            p.work.* += 1;
            const it = list.items[at];
            switch (it.kind) {
                .link_open => if (!p.records[it.a].image) {
                    inside += 1;
                },
                .link_close => if (!p.records[it.a].image) {
                    inside -= 1;
                },
                else => {},
            }
            if (!it.textual() or inside != 0) {
                at = it.next;
                continue;
            }
            // The run: text items that touch, on one line.
            var last = at;
            while (list.items[last].next != none and list.items[list.items[last].next].textual() and list.items[list.items[last].next].start == list.items[last].end) : (p.work.* += 1) last = list.items[last].next;
            const start = it.start;
            const end = list.items[last].end;
            const after = list.items[last].next;
            p.work.* += end - start;
            if (std.mem.findScalar(u8, p.s[start..end], '@') != null) {
                // One text item for the run, the others emptied at its end.
                var other = it.next;
                while (other != after) : (other = list.items[other].next) {
                    list.items[other] = .{ .start = @intCast(end), .end = @intCast(end), .prev = list.items[other].prev, .next = list.items[other].next, .kind = .text };
                }
                list.items[at].kind = .text;
                list.items[at].end = @intCast(end);
                p.splitEmails(at, end);
            }
            at = after;
        }
    }

    /// The text item `at`, up to `end`, split around each address in it.
    fn splitEmails(p: *Parser, first: u32, end: u32) void {
        const list = &p.leaf.list;
        var at = first;
        var scan: usize = list.items[at].start;
        while (std.mem.findScalarPos(u8, p.s[0..end], scan, '@')) |sign| {
            p.work.* += sign + 1 - scan;
            const from = list.items[at].start;
            const f = extended.email(p.s[0..end], from, sign, p.work) orelse {
                scan = sign + 1;
                continue;
            };
            const leaf = p.leaf;
            const r = p.record(.{
                .link = .{ .kind = .email, .destination = leaf.spanOf(f.start, f.end) },
                .image = false,
                .span = leaf.spanOf(f.start, f.end),
            }, 0);
            // [from, start) text, the link of [start, end), then [end, ..) text.
            list.items[at].end = @intCast(f.start);
            const open = list.insertAfter(at, .{ .start = @intCast(f.start), .end = @intCast(f.start), .kind = .link_open, .a = r });
            const text = list.insertAfter(open, .{ .start = @intCast(f.start), .end = @intCast(f.end), .kind = .text });
            const close = list.insertAfter(text, .{ .start = @intCast(f.end), .end = @intCast(f.end), .kind = .link_close, .a = r });
            at = list.insertAfter(close, .{ .start = @intCast(f.end), .end = end, .kind = .text });
            scan = f.end;
        }
    }

    /// Past the spaces and tabs that start the next line.
    fn skipIndent(p: *Parser, from: usize) usize {
        var at = from;
        while (at < p.s.len and chars.isSpaceOrTab(p.s[at])) : (p.work.* += 1) at += 1;
        return at;
    }

    /// A line ending: hard after two spaces or more, else soft. The spaces
    /// and tabs either side of it are its, not the text's.
    fn lineEnding(p: *Parser) void {
        const s = p.s;
        var trail = p.pos;
        while (trail > p.text_start and chars.isSpaceOrTab(s[trail - 1])) : (p.work.* += 1) trail -= 1;
        var spaces = p.pos;
        while (spaces > p.text_start and s[spaces - 1] == ' ') : (p.work.* += 1) spaces -= 1;
        const hard = p.pos - spaces >= 2;
        _ = p.add(trail, p.skipIndent(p.pos + 1), if (hard) .hard_break else .soft_break, 0, 0);
    }

    fn backslash(p: *Parser) void {
        const s = p.s;
        const at = p.pos;
        if (at + 1 < s.len and s[at + 1] == '\n') {
            _ = p.add(at, p.skipIndent(at + 2), .hard_break, 0, 0);
        } else if (at + 1 < s.len and chars.isAsciiPunctuation(s[at + 1])) {
            _ = p.add(at, at + 2, .escape, 0, 0);
        } else p.pos += 1;
    }

    fn backticks(p: *Parser) void {
        const s = p.s;
        const start = p.pos;
        var after = start;
        while (after < s.len and s[after] == '`') : (p.work.* += 1) after += 1;
        if (p.runs.closer(after - start, after)) |closer| {
            const content = code.strip(s, after, closer.start);
            _ = p.add(start, closer.end, .code, @intCast(content.start), @intCast(content.end));
        } else {
            // No closer: the whole string is text.
            p.pos = after;
        }
    }

    fn dollars(p: *Parser) void {
        const s = p.s;
        const start = p.pos;
        var after = start;
        while (after < s.len and s[after] == '$') : (p.work.* += 1) after += 1;
        if (math.at(s, start, after, p.work)) |m| {
            _ = p.add(start, m.after, if (after - start == 2) .math_display else .math, @intCast(m.start), @intCast(m.end));
        } else {
            p.pos = after;
        }
    }

    fn delimiterRun(p: *Parser, c: u8) void {
        const s = p.s;
        const start = p.pos;
        var end = start;
        while (end < s.len and s[end] == c) : (p.work.* += 1) end += 1;
        const mark: ?items.Mark = switch (c) {
            '*', '_' => null,
            // A run of another length is text.
            else => p.markOf(c, end - start) orelse {
                p.pos = end;
                return;
            },
        };
        const f = delimiters.classify(s, start, end, c);
        const at = p.add(start, end, .delimiter, c, 0);
        if (f.can_open or f.can_close) p.delimiters.push(.{
            .item = at,
            .prev = undefined,
            .next = undefined,
            .char = c,
            .can_open = f.can_open,
            .can_close = f.can_close,
            .length = @intCast(end - start),
            .marks = mark != null,
            .mark = mark orelse .strikethrough,
        });
    }

    /// What a run of `length` of `c` marks, where it marks anything: GFM's
    /// strikethrough takes one tilde or two, and leaves the one to subscript.
    fn markOf(p: *const Parser, c: u8, length: usize) ?items.Mark {
        const e = p.document.extensions;
        return switch (length) {
            1 => switch (c) {
                '~' => if (e.subscript) .subscript else .strikethrough,
                '^' => .superscript,
                else => null,
            },
            2 => switch (c) {
                '~' => if (e.strikethrough) .strikethrough else null,
                '=' => .highlight,
                '+' => .insert,
                else => null,
            },
            else => null,
        };
    }

    /// A straight quote: an apostrophe, or the one of a pair its match makes
    /// it. A double one that has no match opens.
    fn quote(p: *Parser, c: u8) void {
        const start = p.pos;
        const f = delimiters.classify(p.s, start, start + 1, c);
        const at = p.add(start, start + 1, .reference, if (c == '"') 0x201C else 0x2019, 0);
        if (f.can_open or f.can_close) p.delimiters.push(.{
            .item = at,
            .prev = undefined,
            .next = undefined,
            .char = c,
            .can_open = f.can_open,
            .can_close = f.can_close,
            .length = 1,
        });
    }

    /// A run of hyphens: two or more are dashes.
    fn hyphens(p: *Parser) void {
        const start = p.pos;
        var end = start;
        while (end < p.s.len and p.s[end] == '-') : (p.work.* += 1) end += 1;
        var dashes: smart.Dashes = .of(end - start);
        p.pos = end;
        var at = start;
        while (dashes.next()) |dash| {
            _ = p.add(at, at + dash.hyphens, .reference, dash.character, 0);
            at += dash.hyphens;
        }
    }

    /// The emoji whose name between colons starts at `pos`, if one does.
    fn named(p: *Parser) bool {
        const start = p.pos + 1;
        const most = @min(p.s.len, start + emojis.longest + 1);
        var end = start;
        while (end < most and emojis.inName(p.s[end])) : (p.work.* += 1) end += 1;
        if (end >= most or p.s[end] != ':') return false;
        const e = event.Emoji.named(p.s[start..end]) orelse return false;
        _ = p.add(p.pos, end + 1, .emoji, @backingInt(e), 0);
        return true;
    }

    fn openBracket(p: *Parser, len: usize, image: bool) void {
        const at = p.add(p.pos, p.pos + len, .bracket, 0, 0);
        p.brackets.push(.{ .item = at, .delimiters = p.delimiters.top, .image = image });
    }

    /// A `]`: a link or image if the bracket on top can make one here,
    /// else text.
    fn closeBracket(p: *Parser) void {
        const s = p.s;
        const at = p.pos;
        const top = p.brackets.top() orelse {
            p.pos += 1;
            return;
        };
        const opener = top.*;
        if (!p.brackets.topActive()) {
            p.brackets.pop();
            p.pos += 1;
            return;
        }
        if (opener.wiki) |w| {
            // A wikilink closes at its own `]]`; a code span, math or raw HTML in its label that ran past it leaves it text.
            if (at != w.close) return p.noLink();
            if (opener.bar != none) {
                // The link's bar is no text of its label.
                const bar = &p.leaf.list.items[opener.bar];
                bar.kind = .text;
                bar.start = bar.end;
            }
            const written = p.leaf.spanOf(w.start, w.end);
            return p.link(opener, at, at + 2, .wiki, .{ .destination = written, .title = null, .label = null }, null, 0);
        }
        const after = at + 1;
        if (after < s.len and s[after] == '(') {
            if (links.inlineTail(s, after, p.work)) |t| {
                const title: ?Span = if (t.title) |r| p.leaf.spanOf(r.start, r.end) else null;
                p.link(opener, at, t.end, .inline_, .{ .destination = p.leaf.spanOf(t.destination.start, t.destination.end), .title = title, .label = null }, null, 0);
                return;
            }
        }
        var kind: event.Link.Kind = .shortcut;
        var end = after;
        var label: ?links.Range = null;
        if (after < s.len and s[after] == '[') {
            if (links.labelAt(s, after, p.work)) |l| {
                end = l.end;
                if (l.inner.end > l.inner.start) {
                    kind = .reference;
                    label = l.inner;
                } else kind = .collapsed;
            }
        }
        if (label == null) {
            // A collapsed or shortcut reference's label is its text, which
            // a bracket read inside it rules out.
            if (opener.bracket_after) return p.noLink();
            label = .{ .start = p.leaf.list.items[opener.item].end, .end = at };
        }
        const l = label.?;
        const written = p.leaf.spanOf(l.start, l.end);
        const key = links.normalize(p.scratch, s[l.start..l.end]) orelse return if (!p.footnote(opener)) p.noLink();
        if (p.document.find(key)) |definition| {
            const reproduced = @as(u64, definition.destination.len().raw()) + if (definition.title) |t| t.len().raw() else 0;
            return p.link(opener, at, end, kind, .{ .destination = definition.destination, .title = definition.title, .label = written }, null, reproduced);
        }
        if (p.footnote(opener)) return;
        const resolver = p.document.resolver orelse return p.noLink();
        // A footnote's label was read in the same memory: read this one again.
        const asked = links.normalize(p.scratch, s[l.start..l.end]) orelse aegis.assert.never("the label was normalized before");
        const led = resolver.resolve(resolver.context, .{ .label = s[l.start..l.end], .key = asked, .image = opener.image }) orelse return p.noLink();
        p.link(opener, at, end, kind, .{ .destination = .init(written.start.raw(), written.start.raw()), .title = null, .label = written }, led, @as(u64, led.destination.len) + led.title.len);
    }

    /// A `[[` (or `![[`, `image`) at `pos`: a wikilink where the extension
    /// is on and one starts here. Its target alone is its text, as
    /// written; a label is read as a link's text is, up to the `]]`.
    fn wiki(p: *Parser, image: bool) bool {
        if (!p.document.extensions.wikilinks) return false;
        const s = p.s;
        const start = p.pos;
        const open = start + @as(usize, if (image) 3 else 2);
        if (open > s.len or s[open - 2] != '[' or s[open - 1] != '[') return false;
        const w = links.wikiAt(s, open, p.work) orelse return false;
        if (w.label) |label| {
            const cell = p.place == .cell;
            const at = p.add(start, if (cell) label - 1 else label, .bracket, 0, 0);
            const bar = if (cell) p.add(label - 1, label, .escape, 0, 0) else none;
            p.brackets.push(.{ .item = at, .delimiters = p.delimiters.top, .image = image, .wiki = .{ .start = @intCast(w.target.start), .end = @intCast(w.target.end), .close = @intCast(w.close) }, .bar = bar });
            return true;
        }
        const leaf = p.leaf;
        const r = p.record(.{
            .link = .{ .kind = .wiki, .destination = leaf.spanOf(w.target.start, w.target.end) },
            .image = image,
            .span = leaf.spanOf(start, w.close + 2),
        }, 0);
        _ = p.add(start, open, .link_open, r, 0);
        _ = p.add(open, w.target.end, .text, 0, 0);
        _ = p.add(w.close, w.close + 2, .link_close, r, 0);
        if (!image) p.brackets.deactivate();
        return true;
    }

    /// The bracket `opener` and the `]` at `pos` make no link: a footnote's
    /// reference where they are a `[^label]` that a footnote has, and whether
    /// they are. What was read in the label is its letters. No link holds one, as none
    /// holds a link, and an exclamation mark before it is text.
    fn footnote(p: *Parser, opener: links.Bracket) bool {
        const list = &p.leaf.list;
        const start = list.items[opener.item].end;
        const close = p.pos;
        if (!p.document.extensions.footnotes or opener.bracket_after or p.s[start] != '^') return false;
        const label = p.s[start + 1 .. close];
        p.work.* += @min(label.len, references.most_label);
        if (!references.isFootnoteLabel(label)) return false;
        const key = links.normalize(p.scratch, label) orelse return false;
        const definition = p.document.findFootnote(key) orelse return false;
        list.cut(opener.item);
        p.delimiters.cut(opener.delimiters, p.work);
        list.items[opener.item].kind = .text;
        list.items[opener.item].end = @intCast(start - 1);
        p.text_start = start - 1;
        _ = p.add(start - 1, close + 1, .footnote, definition, 0);
        p.brackets.pop();
        p.brackets.deactivate();
        return true;
    }

    fn noLink(p: *Parser) void {
        p.brackets.pop();
        p.pos += 1;
    }

    /// The bracket `opener` and the `]` at `close` make a link ending at
    /// `end`.
    fn link(p: *Parser, opener: links.Bracket, close: usize, end: usize, kind: event.Link.Kind, of: Part, led: ?Resolver.Target, reproduced: u64) void {
        const leaf = p.leaf;
        var parts: u32 = event.Link.none;
        if (of.title != null or of.label != null) {
            parts = leaf.part_count;
            leaf.parts[parts] = of;
            if (leaf.targets.len != 0) leaf.targets[parts] = led;
            leaf.part_count += 1;
        }
        const r = p.record(.{
            .link = .{ .kind = kind, .destination = of.destination, .parts = parts },
            .image = opener.image,
            .span = leaf.spanOf(leaf.list.items[opener.item].start, end),
        }, reproduced);
        leaf.list.items[opener.item].kind = .link_open;
        leaf.list.items[opener.item].a = r;
        _ = p.add(close, end, .link_close, r, 0);
        delimiters.process(&p.delimiters, &leaf.list, opener.delimiters, p.work);
        p.brackets.pop();
        if (!opener.image) p.brackets.deactivate();
    }

    fn record(p: *Parser, r: Record, reproduced: u64) u32 {
        aegis.assert.invariant(p.record_count < p.records.len, "a leaf's links fit the memory sized for it");
        const at = p.record_count;
        p.records[at] = r;
        p.record_count += 1;
        if (reproduced != 0) {
            p.expansion.used += reproduced;
            if (p.expansion.used > p.expansion.limit) p.records[at].over = true;
        }
        return at;
    }

    /// A GFM extended autolink, or text. No link holds another, and a URL
    /// would read past the `]` that ends a link's text, so none is read
    /// while a bracket still open can make a link or an image, as cmark-gfm
    /// reads none there.
    fn bareUrl(p: *Parser) void {
        const found = if (p.brackets.anyActive()) null else extended.url(&p.url_scan, p.s, p.pos, p.work);
        if (found) |f| p.bare(f) else p.pos += 1;
    }

    /// A GFM extended autolink: its text, between an opening and a closing
    /// item of no bytes.
    fn bare(p: *Parser, f: extended.Found) void {
        const leaf = p.leaf;
        const r = p.record(.{
            .link = .{ .kind = if (f.email) .email else .extended, .destination = leaf.spanOf(f.start, f.end) },
            .image = false,
            .span = leaf.spanOf(f.start, f.end),
        }, 0);
        _ = p.add(f.start, f.start, .link_open, r, 0);
        // As written: cmark-gfm decodes no reference in one.
        p.literal(f.end, false);
        _ = p.add(f.end, f.end, .link_close, r, 0);
    }

    /// A `<`: an autolink, raw HTML, or text.
    fn angle(p: *Parser) void {
        const s = p.s;
        const start = p.pos;
        if (autolink.at(s, start, p.work)) |a| {
            const leaf = p.leaf;
            const r = p.record(.{
                .link = .{ .kind = if (a.kind == .uri) .autolink else .email, .destination = leaf.spanOf(start + 1, a.end - 1) },
                .image = false,
                .span = leaf.spanOf(start, a.end),
            }, 0);
            _ = p.add(start, start + 1, .link_open, r, 0);
            p.literal(a.end - 1, true);
            _ = p.add(a.end - 1, a.end, .link_close, r, 0);
            return;
        }
        if (html.end(&p.html_scan, s, start, p.work)) |e| {
            _ = p.add(start, e, .html, 0, 0);
            return;
        }
        p.pos += 1;
    }
};
