//! Writes src/scan/emojis.zig from gemoji's emoji.json: each name GitHub gives
//! an emoji, sorted, with the emoji. With `--check` it writes nothing: it
//! compares what it would write with the file, and fails on any difference.
//!
//! emoji <emoji.json> <emojis.zig> [--check]
const std = @import("std");

const Named = struct { name: []const u8, text: []const u8 };

fn byName(_: void, a: Named, b: Named) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    const check = args.len == 4 and std.mem.eql(u8, args[3], "--check");
    if (args.len != 3 and !check) {
        std.log.err("usage: emoji <emoji.json> <emojis.zig> [--check]", .{});
        return error.Usage;
    }
    const cwd = std.Io.Dir.cwd();
    const written = try generate(gpa, try cwd.readFileAlloc(io, args[1], gpa, .limited(1 << 22)));
    if (!check) return cwd.writeFile(io, .{ .sub_path = args[2], .data = written });
    const current = cwd.readFileAlloc(io, args[2], gpa, .limited(1 << 22)) catch |err| {
        std.log.err("{s}: {t}", .{ args[2], err });
        return error.Stale;
    };
    if (!std.mem.eql(u8, current, written)) {
        std.log.err("{s} is not what tools/emoji.zig writes from {s}: run `bay dev emoji`", .{ args[2], args[1] });
        return error.Stale;
    }
}

fn generate(gpa: std.mem.Allocator, source: []const u8) ![]const u8 {
    const Record = struct { emoji: []const u8, aliases: []const []const u8 };
    const records = try std.json.parseFromSliceLeaky([]const Record, gpa, source, .{ .ignore_unknown_fields = true });
    var all: std.ArrayList(Named) = .empty;
    for (records) |r| for (r.aliases) |name| try all.append(gpa, .{ .name = name, .text = r.emoji });
    std.mem.sort(Named, all.items, {}, byName);
    var out: std.Io.Writer.Allocating = .init(gpa);
    const w = &out.writer;
    try w.writeAll(
        \\//! The names GitHub gives emoji (`:tada:`), sorted, each with its emoji.
        \\//! Written by tools/emoji.zig from gemoji's db/emoji.json
        \\//! (testdata/gemoji/emoji.json); `bay dev test` fails unless writing it
        \\//! again gives these bytes. Do not edit.
        \\//!
        \\//! The data is gemoji's: Copyright (c) 2019 GitHub, Inc., under the MIT
        \\//! License (LICENSES/gemoji-MIT.txt).
        \\
        \\/// Read at compile time alone: `Emoji.zig` keeps it packed.
        \\pub const all = [_][2][]const u8{
        \\
    );
    for (all.items) |e| {
        try w.print("    .{{ \"{s}\", \"", .{e.name});
        var points = (try std.unicode.Utf8View.init(e.text)).iterator();
        while (points.nextCodepoint()) |cp| try w.print("\\u{{{X}}}", .{cp});
        try w.writeAll("\" },\n");
    }
    try w.writeAll("};\n");
    return out.written();
}
