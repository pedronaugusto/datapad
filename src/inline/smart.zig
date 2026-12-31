//! The dashes a run of hyphens is written as, as cmark's smart punctuation
//! divides it: em dashes of three, en dashes of two, all alike where the run
//! can be, else as few en dashes as leave the rest em dashes, those first.

const Dash = struct { character: u21, hyphens: usize };

/// What is left of a run to give out.
pub const Dashes = struct {
    em: usize,
    en: usize,

    /// The dashes of `hyphens`: none for one, a hyphen.
    pub fn of(hyphens: usize) Dashes {
        if (hyphens < 2) return .{ .em = 0, .en = 0 };
        if (hyphens % 3 == 0) return .{ .em = hyphens / 3, .en = 0 };
        if (hyphens % 2 == 0) return .{ .em = 0, .en = hyphens / 2 };
        if (hyphens % 3 == 2) return .{ .em = (hyphens - 2) / 3, .en = 1 };
        return .{ .em = (hyphens - 4) / 3, .en = 2 };
    }

    pub fn next(d: *Dashes) ?Dash {
        if (d.em != 0) {
            d.em -= 1;
            return .{ .character = 0x2014, .hyphens = 3 };
        }
        if (d.en != 0) {
            d.en -= 1;
            return .{ .character = 0x2013, .hyphens = 2 };
        }
        return null;
    }
};

test "a run of hyphens is dashes that take all of it" {
    const testing = @import("std").testing;
    for (2..40) |n| {
        var dashes: Dashes = .of(n);
        try testing.expect(dashes.en <= 2 or dashes.em == 0);
        var taken: usize = 0;
        while (dashes.next()) |d| taken += d.hyphens;
        try testing.expectEqual(n, taken);
    }
    var one: Dashes = .of(1);
    try testing.expectEqual(null, one.next());
}
