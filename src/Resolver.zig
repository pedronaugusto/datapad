//! What a reference that no definition of the text defines names, said by the
//! caller: `[Allocator]` in a program's documentation leads to its page.
const Resolver = @This();

/// Given to `resolve` as it is.
context: ?*anyopaque = null,
/// Where `reference` leads, or null: it is then the text it is written as. It
/// is asked once for each reference each time the events are read, after the
/// text's definitions and footnotes.
resolve: *const fn (context: ?*anyopaque, reference: Reference) ?Target,

/// A reference as the text writes it: `[label]`, `[label][]` or
/// `[text][label]`.
pub const Reference = struct {
    /// The label, its lines joined by a line feed. It is read while `resolve`
    /// runs alone.
    label: []const u8,
    /// The label as CommonMark matches it: `Document.normalizeLabel` makes it
    /// of a name of the caller's. It is read while `resolve` runs alone.
    key: []const u8,
    /// An image, `![label]`.
    image: bool,
};

/// Where a link leads. Both stay as they are while the events are read.
pub const Target = struct {
    /// The URL it means: nothing in it is an escape or a reference.
    destination: []const u8,
    /// Empty for none.
    title: []const u8 = "",
};
