//! Rendering to HTML under an allocator that fails.
const std = @import("std");
const shakedown = @import("shakedown");
const html = @import("html.zig");

const testing = std.testing;

fn renderInto(gpa: std.mem.Allocator, buffer: []u8, text: []const u8) !void {
    var w: std.Io.Writer = .fixed(buffer);
    try html.render(gpa, &w, text, .{});
}

test "render frees everything at every failing allocation" {
    var buffer: [512]u8 = undefined;
    const text = "[a]: /a 't'\n[b]: /b\n\n# h\n\n> - [a] *x*\n>\n>   [b]\n\n| c |\n|---|\n| d |\n\n```zig\ncode\n```\n";
    var backing: shakedown.alloc.NoResize = .init(testing.allocator); // a growth in place would move the count
    try testing.checkAllAllocationFailures(backing.allocator(), renderInto, .{ &buffer, text });
}
