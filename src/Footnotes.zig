//! The footnotes a stream has named: each numbered as it is first named, how
//! often, and which are still to be given once the text is.
//!
//! The memory is the caller's, an entry of each for a definition.
const Footnotes = @This();
const std = @import("std");
const aegis = @import("aegis");

/// The memory a document's footnotes are counted in, in a block with others.
pub const Parts = struct {
    /// Each definition's number, 0 until it is named.
    numbers: []u32,
    /// The ones named, by number less one.
    named: []Named,
};

/// A footnote named: its definition, and how many references to it were given.
pub const Named = struct { definition: u32, uses: u32 };

parts: Parts,
/// How many were named, and how many of those `next` gave.
count: u32 = 0,
given: u32 = 0,

pub fn init(parts: Parts) Footnotes {
    @memset(parts.numbers, 0);
    return .{ .parts = parts };
}

/// A reference's place: its footnote's number, and which of the references
/// to it this is, 0 for one that is not counted.
pub const Place = struct { number: u32, use: u32 };

/// Names `definition`: numbers it, the first time, and counts the reference
/// where it is `counted`.
pub fn name(f: *Footnotes, definition: u32, counted: bool) Place {
    if (f.parts.numbers[definition] == 0) {
        f.parts.named[f.count] = .{ .definition = definition, .uses = 0 };
        f.count += 1;
        f.parts.numbers[definition] = f.count;
    }
    const number = f.parts.numbers[definition];
    if (!counted) return .{ .number = number, .use = 0 };
    const named = &f.parts.named[number - 1];
    named.uses += 1;
    return .{ .number = number, .use = named.uses };
}

/// The definition of the next footnote to give, in the order of their
/// numbers, each once. One that names more adds them after the last.
pub fn next(f: *Footnotes) ?u32 {
    if (f.given == f.count) return null;
    f.given += 1;
    return f.parts.named[f.given - 1].definition;
}

/// The number of `definition`, which was named.
pub fn numberOf(f: *const Footnotes, definition: u32) u32 {
    const number = f.parts.numbers[definition];
    aegis.assert.invariant(number != 0, "a footnote is given once it is named");
    return number;
}

/// How many references to footnote `number` were counted so far: 0 for a
/// number no footnote has.
pub fn uses(f: *const Footnotes, number: u32) u32 {
    return if (number == 0 or number > f.count) 0 else f.parts.named[number - 1].uses;
}

test "footnotes are numbered as they are named, and each is given once, those named meanwhile after" {
    const testing = std.testing;
    var numbers: [3]u32 = undefined;
    var named: [3]Named = undefined;
    var f: Footnotes = .init(.{ .numbers = &numbers, .named = &named });
    try testing.expectEqual(null, f.next());
    try testing.expectEqual(Place{ .number = 1, .use = 1 }, f.name(2, true));
    try testing.expectEqual(Place{ .number = 1, .use = 0 }, f.name(2, false));
    try testing.expectEqual(Place{ .number = 1, .use = 2 }, f.name(2, true));
    try testing.expectEqual(2, f.next().?);
    try testing.expectEqual(null, f.next());
    try testing.expectEqual(Place{ .number = 2, .use = 0 }, f.name(0, false));
    try testing.expectEqual(0, f.next().?);
    try testing.expectEqual(null, f.next());
    try testing.expectEqual(2, f.numberOf(0));
    for ([_]u32{ 0, 2, 0, 0 }, 0..) |want, number| try testing.expectEqual(want, f.uses(@intCast(number)));
}
