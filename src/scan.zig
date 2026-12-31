//! Reading the text a character at a time: CommonMark's character classes,
//! columns with tab stops, the HTML5 named character references, and the
//! count of a leaf's marks.
pub const chars = @import("scan/chars.zig");
pub const line = @import("scan/line.zig");
pub const entities = @import("scan/entities.zig");
pub const Marks = @import("scan/Marks.zig");
pub const Emoji = @import("scan/Emoji.zig");

test {
    _ = chars;
    _ = line;
    _ = entities;
    _ = Marks;
    _ = Emoji;
}
