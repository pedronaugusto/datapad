//! The bounds on every dimension a document controls. `parse` checks each
//! as the block pass meets it, with a named error; `Events.next` checks
//! `expansion`, which only resolving inlines can know.
const aegis = @import("aegis");
const Span = @import("Span.zig");

/// The domains a count of blocks, of references and of cells belongs to.
pub const Block = struct {};
pub const Reference = struct {};
pub const Cell = struct {};

/// Which limit a refusal met.
pub const Limit = enum { input, depth, blocks, references, cells, expansion };

/// Where a refusal met its limit: the offset in the text (for `input`, the
/// limit itself), and which.
pub const Diagnostics = struct {
    offset: Span.Offset = .fromRaw(0),
    limit: Limit = .input,
};

/// The longest text accepted.
input: Span.Offset = .literal("16MiB"),
/// How deep containers (block quotes, alerts, lists, list items, footnotes,
/// definition lists, definitions, fenced divs) may nest.
depth: aegis.int.Ranged(u16, 1, 1024) = .literal(128),
/// Blocks one document may hold.
blocks: aegis.units.Count(Block, u32) = .fromRaw(1 << 20),
/// Link reference definitions one document may hold.
references: aegis.units.Count(Reference, u32) = .fromRaw(1 << 16),
/// Empty cells one document's tables may give the rows that lack them: a
/// row has as many cells as its table's header (GFM), however few it
/// writes, so a short row's events are as many as the header is wide.
cells: aegis.units.Count(Cell, u32) = .fromRaw(1 << 19),
/// Bytes reference links may reproduce in the output (a definition's
/// destination and title, counted at each use): a small definition used a
/// million times is Markdown's billion laughs.
expansion: Span.Offset = .literal("64MiB"),
