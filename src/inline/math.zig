//! Math as GitHub writes it: `$…$` in a line of text, `$$…$$` displayed, and
//! `` $`…`$ `` where the text itself has what would end or start the first.
//! What is between is TeX, not Markdown, and is not read further.
//!
//! GitHub publishes no grammar. A lone dollar is mostly money or a shell's
//! variable, so `$…$` is read by pandoc's rule (`tex_math_dollars`), no
//! whitespace right inside either dollar and no digit right after the second,
//! and by what GitHub's pages were seen to do beside it: no letter right after
//! the second, and no letter or digit right before the first. They are ASCII's,
//! as prices and variables are, so math in a script without spaces is math.
//!
//! No search passes the place the next one of its kind would start: `$` stops
//! at any dollar, `$$` at the next `$$`, both at a backtick, since a code span
//! may start there (`$HOME` in one is no math). So a leaf of many openers and no closer costs its length.
const std = @import("std");
const chars = @import("../scan/chars.zig");

/// Math found: its content's bounds, and where its closing syntax ends.
pub const Found = struct { start: usize, end: usize, after: usize };

const Run = struct { start: usize, end: usize };

/// The next run of dollars at or after `from` that no backslash comes before,
/// or null where a backtick or the end comes first.
fn nextRun(s: []const u8, from: usize, work: *u64) ?Run {
    var i = from;
    while (i < s.len) switch (s[i]) {
        '\\' => i += 2,
        '`' => break,
        '$' => {
            const start = i;
            while (i < s.len and s[i] == '$') i += 1;
            work.* += i - from;
            return .{ .start = start, .end = i };
        },
        else => i += 1,
    };
    work.* += @min(i, s.len) - from;
    return null;
}

fn isBlank(c: u8) bool {
    return chars.isSpaceOrTab(c) or c == '\n';
}

/// The math the run of dollars `s[start..end]` opens, or null: one dollar or
/// two do, more are text.
pub fn at(s: []const u8, start: usize, end: usize, work: *u64) ?Found {
    return switch (end - start) {
        1 => single(s, start, work),
        2 => display(s, end, work),
        else => null,
    };
}

fn single(s: []const u8, dollar: usize, work: *u64) ?Found {
    const from = dollar + 1;
    if (from == s.len or isBlank(s[from])) return null;
    if (s[from] == '`') return quoted(s, from + 1, work);
    if (dollar != 0 and std.ascii.isAlphanumeric(s[dollar - 1])) return null;
    const run = nextRun(s, from, work) orelse return null;
    if (run.end - run.start != 1 or isBlank(s[run.start - 1])) return null;
    if (run.end < s.len and std.ascii.isAlphanumeric(s[run.end])) return null;
    return .{ .start = from, .end = run.start, .after = run.end };
}

/// `` $`…`$ ``, from past its first backtick: what is between is as it is, a
/// backslash too, up to the next backtick.
fn quoted(s: []const u8, from: usize, work: *u64) ?Found {
    const close = std.mem.findScalarPos(u8, s, from, '`') orelse {
        work.* += s.len - from;
        return null;
    };
    work.* += close - from;
    if (close == from or close + 1 == s.len or s[close + 1] != '$') return null;
    return .{ .start = from, .end = close, .after = close + 2 };
}

/// `$$…$$`: a single dollar is part of it, as TeX's `\text{$x$}` has them, and
/// the whitespace at its ends is not.
fn display(s: []const u8, from: usize, work: *u64) ?Found {
    var i = from;
    while (nextRun(s, i, work)) |run| {
        i = run.end;
        if (run.end - run.start != 2) continue;
        var start = from;
        var end = run.start;
        while (start < end and isBlank(s[start])) start += 1;
        while (end > start and isBlank(s[end - 1])) end -= 1;
        work.* += (start - from) + (run.start - end);
        return if (start == end) null else .{ .start = start, .end = end, .after = run.end };
    }
    return null;
}

test "math ends at its own dollars, and money is none" {
    const testing = std.testing;
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "$x$", "x" },
        .{ "$x$.", "x" },
        .{ "$\\$ \\\\$", "\\$ \\\\" },
        .{ "$a\nb$", "a\nb" },
        .{ "$$ a $b$ $$", "a $b$" },
        .{ "$$\na\n$$ b", "a" },
        .{ "$`a $5 \\`$", "a $5 \\" },
        .{ "$5 and $6", null },
        .{ "$5-$6", null },
        .{ "$ x$", null },
        .{ "$x $", null },
        .{ "$x$$", null },
        .{ "$x\\$", null },
        .{ "$x\\", null },
        .{ "$x `$`", null },
        .{ "$``$", null },
        .{ "$`a`", null },
        .{ "$`a", null },
        .{ "$$ $$", null },
        .{ "$$a$", null },
        .{ "$$a$$$", null },
        .{ "$$$a$$$", null },
        .{ "$", null },
        .{ "$$", null },
    };
    for (cases) |c| {
        const s = c[0];
        var dollars: usize = 0;
        while (dollars < s.len and s[dollars] == '$') dollars += 1;
        var work: u64 = 0;
        const found = at(s, 0, dollars, &work);
        try testing.expect(work <= 2 * s.len);
        const want = c[1] orelse {
            try testing.expectEqual(null, found);
            continue;
        };
        const f = found orelse return error.TestExpectedMath;
        try testing.expectEqualStrings(want, s[f.start..f.end]);
        try testing.expectEqual('$', s[f.after - 1]);
    }
}

test "a dollar beside a letter or a digit starts and ends no math, but where backticks say it does" {
    const testing = std.testing;
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "$HOME/$USER", null },
        .{ "US$5 or CA$", null },
        .{ "5$ or 6$", null },
        .{ "$n$th", null },
        .{ "($x$)", "x" },
        .{ "-$x$-", "x" },
        .{ "_$x$_", "x" },
        .{ "\u{3042}$x$\u{3042}", "x" },
        .{ "a$`x`$b", "x" },
    };
    for (cases) |c| {
        const s = c[0];
        const start = std.mem.findScalar(u8, s, '$') orelse return error.TestExpectedDollar;
        var work: u64 = 0;
        const found = at(s, start, start + 1, &work);
        const want = c[1] orelse {
            try testing.expectEqual(null, found);
            continue;
        };
        const f = found orelse return error.TestExpectedMath;
        try testing.expectEqualStrings(want, s[f.start..f.end]);
    }
}
