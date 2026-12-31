//! datapad: CommonMark and GitHub Flavored Markdown. A pull parser whose
//! every event, and every part of one, carries its exact byte span, and an
//! HTML writer that gives CommonMark's reference output. See README.md and
//! docs/design.md.
pub const Span = @import("Span.zig");
pub const Limits = @import("Limits.zig");
pub const Extensions = @import("Extensions.zig").Extensions;
pub const Document = @import("Document.zig");
pub const Events = @import("Events.zig");
pub const Event = Events.Event;
pub const Node = Events.Node;
pub const Link = Events.Link;
pub const Emoji = Events.Emoji;
pub const Resolver = @import("Resolver.zig");
pub const Attributes = @import("Attributes.zig");
pub const html = @import("html.zig");
pub const markdown = @import("markdown.zig");

test {
    _ = Span;
    _ = Limits;
    _ = Extensions;
    _ = @import("scan.zig");
    _ = Document;
    _ = Events;
    _ = Resolver;
    _ = Attributes;
    _ = html;
    _ = markdown;
}
