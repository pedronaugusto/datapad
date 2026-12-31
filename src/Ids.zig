//! The ids of a document's headings, as GitHub makes them: a heading's text
//! in lower case, each space a hyphen and every other character that is no
//! word's left out, then a number after it where an earlier heading has it.
//!
//! No two are the same, whatever the text says: a number is taken only where
//! what it makes was not given, a heading spelled like one included. The ids
//! given are kept in a tree that branches on the first bit two of them differ
//! in, so finding one costs its own length at most, where a table of hashes
//! costs what the text's author makes it cost.
//!
//! The memory is the caller's, sized by `room` for each heading.
const Ids = @This();
const std = @import("std");
const aegis = @import("aegis");
const xenoglyph = @import("xenoglyph");
const chars = @import("scan/chars.zig");

/// The memory the ids of a document lie in, in a block with others.
pub const Parts = struct {
    /// The ids, one after another.
    bytes: []u8,
    entries: []Entry,
    /// One fewer than the ids.
    branches: []Branch,
};

/// An id given, by where it lies in `bytes`.
pub const Entry = struct {
    start: usize,
    len: usize,
    /// The last number tried after it.
    last: u32 = 0,
};

/// What a branch leads to: another, or an id.
pub const Child = packed struct(u32) { index: u31, entry: bool };

/// Where the ids below part: a byte, and the one bit of it they differ in,
/// the first they do. An id reads as zeros past its end, and holds none.
pub const Branch = struct {
    byte: usize,
    bit: u8,
    children: [2]Child,

    fn side(b: Branch, id: []const u8) u1 {
        return @intFromBool(byteAt(id, b.byte) & b.bit != 0);
    }
};

parts: Parts,
/// The bytes of the ids given.
used: usize = 0,
/// The bytes of the one being made, after them.
len: usize = 0,
count: u31 = 0,
root: Child = .{ .index = 0, .entry = true },

/// A hyphen and a `u32`.
const most_number = "-4294967295".len;

/// The bytes the id of a heading of `written` bytes may take. A character's
/// lower case is at most half as long again as it is, and a reference stands
/// for at most six bytes for five of its own (`&nGt;`).
pub fn room(written: usize) usize {
    return 2 *| written +| most_number;
}

/// The bytes the id a heading gives itself, of `written`, may take: a U+FFFD
/// for each.
pub fn givenRoom(written: usize) usize {
    return 3 *| written +| most_number;
}

/// Makes the id being made `id`, which its heading gives itself: as it is
/// written, U+0000 and ill-formed UTF-8 as U+FFFD.
pub fn given(ids: *Ids, id: []const u8, work: *u64) void {
    work.* += id.len;
    var at: usize = 0;
    while (at < id.len) {
        const read = chars.character(id[at..]);
        ids.put(if (read.replaced) "\u{FFFD}" else id[at..][0..read.len]);
        at += read.len;
    }
}

/// Adds `text`, a part of a heading's text, to the id being made.
pub fn take(ids: *Ids, text: []const u8, work: *u64) void {
    work.* += text.len;
    var at: usize = 0;
    while (at < text.len) {
        const c = text[at];
        if (c < 0x80) {
            at += 1;
            if (c == ' ') ids.put("-") else if (c == '-' or chars.isWord(c)) ids.put(&.{std.ascii.toLower(c)});
            continue;
        }
        const read = chars.character(text[at..]);
        const character = text[at..][0..read.len];
        at += read.len;
        if (read.replaced) continue;
        // Each by itself: a sigma that ends a word is as any other.
        var lower: xenoglyph.case.Iterator(.lower) = .init(character, .{});
        while (lower.next()) |cp| {
            if (!chars.isWord(cp)) continue;
            var buffer: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buffer) catch aegis.assert.never("a lower case is of scalar values");
            ids.put(buffer[0..len]);
        }
    }
}

fn put(ids: *Ids, bytes: []const u8) void {
    const rest = ids.parts.bytes[ids.used + ids.len ..];
    aegis.assert.invariant(bytes.len <= rest.len, "an id fits the room of its heading");
    @memcpy(rest[0..bytes.len], bytes);
    ids.len += bytes.len;
}

/// Ends the id being made and gives it: what was taken, with the first number
/// from 1 after it that makes an id no heading has where one has it already.
/// Null where nothing was: no element has an empty id.
pub fn end(ids: *Ids, work: *u64) ?[]const u8 {
    const base = ids.len;
    ids.len = 0;
    if (base == 0) return null;
    const bytes = ids.parts.bytes[ids.used..];
    const first = ids.seek(bytes[0..base], work);
    if (!first.found) return ids.add(bytes[0..base], first.nearest, work);
    // Each number tried and taken is taken once for this text: the next
    // heading of it goes on from there.
    const last = &ids.parts.entries[first.nearest].last;
    while (true) {
        last.* += 1;
        const number = std.mem.print(bytes[base..], "-{d}", .{last.*}) catch aegis.assert.never("an id's room holds its number");
        const id = bytes[0 .. base + number.len];
        const place = ids.seek(id, work);
        if (!place.found) return ids.add(id, place.nearest, work);
    }
}

fn of(ids: *const Ids, entry: u31) []const u8 {
    const e = ids.parts.entries[entry];
    return ids.parts.bytes[e.start..][0..e.len];
}

fn byteAt(id: []const u8, at: usize) u8 {
    return if (at < id.len) id[at] else 0;
}

/// The id given that shares the longest start with one sought, and whether
/// it is that one.
const Place = struct { nearest: u31, found: bool };

fn seek(ids: *const Ids, id: []const u8, work: *u64) Place {
    if (ids.count == 0) return .{ .nearest = 0, .found = false };
    var at = ids.root;
    while (!at.entry) {
        work.* += 1;
        const b = ids.parts.branches[at.index];
        at = b.children[b.side(id)];
    }
    work.* += id.len;
    return .{ .nearest = at.index, .found = std.mem.eql(u8, ids.of(at.index), id) };
}

/// Gives `id`, which lies right after those given and is none of them;
/// `nearest` is what `seek` found for it.
fn add(ids: *Ids, id: []const u8, nearest: u31, work: *u64) []const u8 {
    aegis.assert.invariant(ids.count < ids.parts.entries.len, "a document's ids fit the memory sized for it");
    const new: Child = .{ .index = ids.count, .entry = true };
    if (ids.count == 0) {
        ids.root = new;
    } else {
        const near = ids.of(nearest);
        const byte = std.mem.findDiff(u8, near, id) orelse aegis.assert.never("an id added is none given before");
        const bit = @as(u8, 0x80) >> @intCast(@clz(byteAt(near, byte) ^ byteAt(id, byte))); // safe: the two bytes differ, so under 8
        // Above the first branch on a later bit.
        var place = &ids.root;
        while (!place.entry) {
            work.* += 1;
            const b = &ids.parts.branches[place.index];
            if (b.byte > byte or (b.byte == byte and b.bit < bit)) break;
            place = &b.children[b.side(id)];
        }
        const branch = &ids.parts.branches[ids.count - 1];
        branch.* = .{ .byte = byte, .bit = bit, .children = @splat(place.*) };
        branch.children[branch.side(id)] = new;
        place.* = .{ .index = ids.count - 1, .entry = false };
    }
    ids.parts.entries[ids.count] = .{ .start = ids.used, .len = id.len };
    ids.count += 1;
    ids.used += id.len;
    return id;
}

const testing = std.testing;

/// Memory for the ids of a test.
const Room = struct { bytes: [4096]u8, entries: [256]Entry, branches: [256]Branch };

test "an id is the text in lower case, its spaces hyphens, its punctuation left out" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "Getting Started", "getting-started" },
        .{ "What's new in 1.2?", "whats-new-in-12" },
        .{ "a - b", "a---b" },
        .{ "snake_case & more", "snake_case--more" },
        .{ "\u{1F680} Launch", "-launch" },
        .{ "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442} \u{4F60}\u{597D}", "\u{43F}\u{440}\u{438}\u{432}\u{435}\u{442}-\u{4F60}\u{597D}" },
        // A mark is a word's; no context changes a sigma; one letter's lower case is two.
        .{ "e\u{301}", "e\u{301}" },
        .{ "\u{39F}\u{3A3}", "\u{3BF}\u{3C3}" },
        .{ "\u{130}", "i\u{307}" },
        // Ill-formed UTF-8, controls and a line ending are no word's.
        .{ "a\xff\x00\tb\nc", "abc" },
        .{ "!?", null },
        .{ "", null },
    };
    for (cases) |c| {
        var memory: Room = undefined;
        var ids: Ids = .{ .parts = .{ .bytes = memory.bytes[0..room(c[0].len)], .entries = memory.entries[0..1], .branches = memory.branches[0..1] } };
        var work: u64 = 0;
        ids.take(c[0], &work);
        const got = ids.end(&work);
        if (c[1]) |want| try testing.expectEqualStrings(want, got.?) else try testing.expectEqual(null, got);
    }
}

test "an id given before takes the first number that makes a new one" {
    var memory: Room = undefined;
    var ids: Ids = .{ .parts = .{ .bytes = &memory.bytes, .entries = &memory.entries, .branches = &memory.branches } };
    var work: u64 = 0;
    const cases = [_][2][]const u8{
        .{ "a", "a" },       .{ "a", "a-1" },         .{ "a-2", "a-2" }, .{ "a", "a-3" }, .{ "a-1", "a-1-1" },
        .{ "a-1", "a-1-2" }, .{ "a-1-1", "a-1-1-1" }, .{ "ab", "ab" },   .{ "", "" },     .{ "a", "a-4" },
    };
    for (cases) |c| {
        ids.take(c[0], &work);
        const got = ids.end(&work);
        try testing.expectEqualStrings(c[1], got orelse "");
    }
}

test "an id a heading gives itself is as it is written, but for a number after one given before" {
    var memory: Room = undefined;
    var ids: Ids = .{ .parts = .{ .bytes = &memory.bytes, .entries = &memory.entries, .branches = &memory.branches } };
    var work: u64 = 0;
    for ([_][2][]const u8{ .{ "Set.Up", "Set.Up" }, .{ "Set.Up", "Set.Up-1" }, .{ "a\x00\xff", "a\u{FFFD}\u{FFFD}" } }) |c| {
        ids.given(c[0], &work);
        try testing.expectEqualStrings(c[1], ids.end(&work).?);
    }
    // One made of a text is none of those.
    ids.take("Set.Up-1", &work);
    try testing.expectEqualStrings("setup-1", ids.end(&work).?);
}

test "the ids given are found, and no other is" {
    var memory: Room = undefined;
    var ids: Ids = .{ .parts = .{ .bytes = &memory.bytes, .entries = &memory.entries, .branches = &memory.branches } };
    var work: u64 = 0;
    // Each number under 512 in base 2, the odd ones left out: starts of one another, and one bit apart.
    var buffer: [16]u8 = undefined;
    for (1..512) |n| if (n % 2 == 0) {
        ids.take(try std.mem.print(&buffer, "{b}", .{n}), &work);
        _ = ids.end(&work);
    };
    try testing.expectEqual(255, ids.count);
    for (1..512) |n| try testing.expectEqual(n % 2 == 0, ids.seek(try std.mem.print(&buffer, "{b}", .{n}), &work).found);
}
