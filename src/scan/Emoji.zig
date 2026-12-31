//! An emoji by the name GitHub gives it, `:tada:`: two bytes, its name and its
//! text in tables made from `emojis.zig`.
const std = @import("std");
const aegis = @import("aegis");
const all = @import("emojis.zig").all;

/// One of the names, by its place among them.
pub const Emoji = enum(u16) {
    _,

    /// The emoji named `given`, or null: `tada`, its colons left out.
    pub fn named(given: []const u8) ?Emoji {
        var low: usize = 0;
        var high: usize = all.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const at: Emoji = @fromBackingInt(@intCast(mid));
            switch (std.mem.order(u8, at.name(), given)) {
                .lt => low = mid + 1,
                .gt => high = mid,
                .eq => return at,
            }
        }
        return null;
    }

    /// Its name, its colons left out. It may have others.
    pub fn name(e: Emoji) []const u8 {
        return names.of(@backingInt(e));
    }

    /// The emoji itself, in UTF-8: one code point or several.
    pub fn text(e: Emoji) []const u8 {
        return texts.of(@backingInt(e));
    }
};

/// The longest name's length.
pub const longest = blk: {
    @setEvalBranchQuota(all.len * 4);
    var most: usize = 0;
    for (all) |e| most = @max(most, e[0].len);
    break :blk most;
};

/// Whether `c` may be in a name.
pub fn inName(c: u8) bool {
    return switch (c) {
        'a'...'z', '0'...'9', '_', '-', '+' => true,
        else => false,
    };
}

const names: Packed(0) = .{};
const texts: Packed(1) = .{};

/// The names, or the emoji, one after another, and where each starts.
fn Packed(comptime which: usize) type {
    return struct {
        const bytes = blk: {
            @setEvalBranchQuota(all.len * 64);
            var len: usize = 0;
            for (all) |e| len += e[which].len;
            var out: [len]u8 = undefined;
            var at: usize = 0;
            for (all) |e| {
                @memcpy(out[at..][0..e[which].len], e[which]);
                at += e[which].len;
            }
            break :blk out;
        };
        const starts = blk: {
            @setEvalBranchQuota(all.len * 4);
            var out: [all.len + 1]u16 = undefined;
            var at: u16 = 0;
            for (all, out[0..all.len]) |e, *start| {
                start.* = at;
                at += e[which].len;
            }
            out[all.len] = at;
            break :blk out;
        };

        fn of(_: @This(), i: usize) []const u8 {
            aegis.assert.invariant(i < all.len, "an emoji is one of those named");
            return bytes[starts[i]..starts[i + 1]];
        }
    };
}

const testing = std.testing;

test "every name is found, with its emoji, and no other is" {
    for (all) |e| {
        const found = Emoji.named(e[0]).?;
        try testing.expectEqualStrings(e[0], found.name());
        try testing.expectEqualStrings(e[1], found.text());
        try testing.expect(e[0].len <= longest);
        for (e[0]) |c| try testing.expect(inName(c));
    }
    try testing.expectEqualStrings("\u{1F389}", Emoji.named("tada").?.text());
    try testing.expectEqual(Emoji.named("+1").?.text().ptr[0..4].*, Emoji.named("thumbsup").?.text().ptr[0..4].*);
    for ([_][]const u8{ "", "tad", "tadaa", "TADA", "zzzz" }) |text| try testing.expectEqual(null, Emoji.named(text));
}
