//! The bytes a destination, title or info string means: its backslash escapes and character
//! references resolved. Each run of what it means goes to the caller's `emit`, which writes it as
//! its output needs: as it is for a terminal, escaped for HTML or for a URL.
//!
//! This file is internal. `datapad.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const Span = @import("Span.zig");
const Document = @import("Document.zig");
const event = @import("event.zig");
const Link = event.Link;
const chars = @import("scan/chars.zig");
const inline_pass = @import("inline.zig");

const Writer = std.Io.Writer;

/// How a run of resolved bytes is written.
pub const Emit = fn (w: *Writer, bytes: []const u8) Writer.Error!void;

/// Where the bytes resolved are. In a table's `cell` the backslash before a `|` is the pipe's,
/// taken off before anything else is read, as cmark-gfm reads a cell.
pub const Place = enum { cell, other };

/// Where the text at `at` in `document` is: in a table, or not. A reference link in a cell has its
/// destination and title in a definition, which no table holds.
fn placeOf(document: *const Document, at: Span.Offset) Place {
    // The blocks lie in the order they start in, and a table holds none: the one `at` is in
    // is the last that starts at or before it.
    const blocks = document.blocks();
    var low: usize = 0;
    var high: usize = blocks.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (blocks[mid].span.start.compare(at) == .gt) high = mid else low = mid + 1;
    }
    if (low == 0) return .other;
    const b = blocks[low - 1];
    return if (b.kind == .table and b.span.end.compare(at) == .gt) .cell else .other;
}

/// A cell's `text` with no escape or reference to resolve: each `\|` in it a pipe.
pub fn pipes(w: *Writer, text: []const u8, comptime emit: Emit) Writer.Error!void {
    var run: usize = 0;
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, "\\|")) |backslash| {
        try emit(w, text[run..backslash]);
        run = backslash + 1;
        at = backslash + 2;
    }
    try emit(w, text[run..]);
}

/// An autolink's `text` resolved: each reference's code points in place of what spells them
/// (§2.5), and a cell's `\|` a pipe. No other backslash escapes anything in one (§2.4).
fn autolink(w: *Writer, text: []const u8, place: Place, comptime emit: Emit) Writer.Error!void {
    var at: usize = 0;
    var run: usize = 0;
    while (at < text.len) {
        if (place == .cell and std.mem.startsWith(u8, text[at..], "\\|")) {
            try emit(w, text[run..at]);
            run = at + 1;
            at += 2;
        } else if (try reference(w, text, run, at, emit)) |end| {
            at = end;
            run = end;
        } else at += 1;
    }
    try emit(w, text[run..]);
}

/// Where `text[at]` starts a reference, writes `text[run..at]` and the reference's code points,
/// and gives where it ends; null where none does.
fn reference(w: *Writer, text: []const u8, run: usize, at: usize, comptime emit: Emit) Writer.Error!?usize {
    if (text[at] != '&') return null;
    // The writer's reading is not the parse's: its steps are not counted.
    var steps: u64 = 0;
    const r = inline_pass.reference.at(text, at, &steps) orelse return null;
    try emit(w, text[run..at]);
    var buffer: [8]u8 = undefined;
    try emit(w, referred(.{ .first = r.first, .second = r.second }, &buffer));
    return r.end;
}

/// The bytes a reference stands for, its code points in UTF-8.
pub fn referred(r: event.Reference, buffer: *[8]u8) []const u8 {
    var len: usize = std.unicode.utf8Encode(r.first, buffer) catch aegis.assert.never("a reference's code point is a scalar value");
    if (r.second != 0) len += std.unicode.utf8Encode(r.second, buffer[len..]) catch aegis.assert.never("a reference's code point is a scalar value");
    return buffer[0..len];
}

/// `text` resolved: each escape's character and each reference's code points in place of
/// what spells them.
pub fn bytes(w: *Writer, text: []const u8, place: Place, comptime emit: Emit) Writer.Error!void {
    var at: usize = 0;
    var run: usize = 0;
    while (at < text.len) {
        const c = text[at];
        if (place == .cell and c == '\\') {
            // The pipe's own backslash, or an escape of the pipe: `\\|`.
            const pipe = if (std.mem.startsWith(u8, text[at + 1 ..], "|")) at + 1 else if (std.mem.startsWith(u8, text[at + 1 ..], "\\|")) at + 2 else 0;
            if (pipe != 0) {
                try emit(w, text[run..at]);
                run = pipe;
                at = pipe + 1;
                continue;
            }
        }
        if (c == '\\' and at + 1 < text.len and chars.isAsciiPunctuation(text[at + 1])) {
            try emit(w, text[run..at]);
            try emit(w, text[at + 1 .. at + 2]);
            at += 2;
            run = at;
            continue;
        }
        if (try reference(w, text, run, at, emit)) |end| {
            at = end;
            run = end;
        } else at += 1;
    }
    try emit(w, text[run..]);
}

/// The first word of what `text` means, as `text` spells it: an info string's language. Whitespace
/// ends a word however it is spelled, so a reference to a space or a line ending does, and none is
/// in what `bytes` writes of the word.
pub fn firstWord(text: []const u8) []const u8 {
    var start: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        var first: u21 = text[at];
        var end = at + 1;
        if (text[at] == '\\' and end < text.len and chars.isAsciiPunctuation(text[end])) {
            end += 1;
        } else if (text[at] == '&') {
            // The writer's reading is not the parse's: its steps are not counted.
            var steps: u64 = 0;
            if (inline_pass.reference.at(text, at, &steps)) |r| {
                first = r.first;
                end = r.end;
            }
        }
        switch (first) {
            ' ', '\t'...'\r' => {
                if (at != start) break;
                start = end;
            },
            else => {},
        }
        at = end;
    }
    return text[start..at];
}

/// `link`'s destination as written in `document`'s text, resolved: the URL it means, `mailto:` before an
/// e-mail address and `http://` before a bare `www.` one. An autolink's has references and no
/// escapes; an address's, a bare one's and a wikilink's have neither: it is the URL, which `emit`
/// writes as any.
pub fn destination(w: *Writer, document: *const Document, link: Link, comptime emit: Emit) Writer.Error!void {
    const written = link.destination.of(document.text());
    const place = placeOf(document, link.destination.start);
    if (link.kind == .email) try w.writeAll("mailto:");
    if (link.kind == .extended and std.mem.startsWith(u8, written, "www.")) try w.writeAll("http://");
    switch (link.kind) {
        .autolink => try autolink(w, written, place, emit),
        .email, .extended, .wiki => switch (place) {
            .cell => try pipes(w, written, emit),
            .other => try emit(w, written),
        },
        .inline_, .reference, .collapsed, .shortcut => try bytes(w, written, place, emit),
    }
}

/// `link` from past the `#` that what its destination means starts with, however that is spelled:
/// a link to a place in its own page. Null for any other, an address that starts with `#`
/// included, and for a `#` alone, the page's top.
pub fn fragment(document: *const Document, link: Link) ?Link {
    const written = link.destination.of(document.text());
    if (written.len == 0) return null;
    const hash: usize = switch (written[0]) {
        '#' => if (link.kind == .email) return null else 1,
        '\\', '&' => switch (link.kind) {
            .inline_, .reference, .collapsed, .shortcut => if (written[0] == '\\') escape: {
                if (written.len < 2 or written[1] != '#') return null;
                break :escape 2;
            } else reference: {
                // The writer's reading is not the parse's: its steps are not counted.
                var steps: u64 = 0;
                const r = inline_pass.reference.at(written, 0, &steps) orelse return null;
                if (r.first != '#') return null;
                break :reference r.end;
            },
            .autolink, .email, .extended, .wiki => return null,
        },
        else => return null,
    };
    if (hash == written.len) return null;
    var rest = link;
    rest.destination = .init(link.destination.start.raw() + @as(u32, @intCast(hash)), link.destination.end.raw());
    return rest;
}

/// The title `written` spans in `document`'s text, resolved: its part of each content line it
/// is on, a line feed between two. What lies between them there, a container's markers and
/// indentation, is not the title's.
pub fn title(w: *Writer, document: *const Document, written: Span, comptime emit: Emit) Writer.Error!void {
    const text = document.text();
    const lines = document.tables.lines;
    const place = placeOf(document, written.start);
    // Content lines lie in the text's order, a definition's too: the title's first is the last
    // that starts at or before it.
    var low: usize = 0;
    var high: usize = lines.len;
    while (high - low > 1) {
        const mid = low + (high - low) / 2;
        if (Span.Offset.fromRaw(lines[mid].start).compare(written.start) != .gt) low = mid else high = mid;
    }
    for (lines[low..], 0..) |l, i| {
        const line: Span = .init(l.start, l.end);
        if (i != 0) {
            if (line.start.compare(written.end) == .gt) break;
            try emit(w, "\n");
        }
        // An escape or a reference never crosses a line.
        const part: Span = .{
            .start = if (line.start.compare(written.start) == .gt) line.start else written.start,
            .end = if (line.end.compare(written.end) == .lt) line.end else written.end,
        };
        try bytes(w, part.of(text), place, emit);
    }
}

/// The text as CommonMark reads it, nothing escaped: U+0000 and ill-formed UTF-8 as U+FFFD, every
/// other byte as it is. What a terminal or a program reads.
pub fn plain(w: *Writer, text: []const u8) Writer.Error!void {
    var at: usize = 0;
    var run: usize = 0;
    while (at < text.len) {
        const c = chars.character(text[at..]);
        if (c.replaced) {
            try w.writeAll(text[run..at]);
            try w.writeAll("\u{FFFD}");
            run = at + c.len;
        }
        at += c.len;
    }
    try w.writeAll(text[run..]);
}
