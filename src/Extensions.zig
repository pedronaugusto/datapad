//! What a parse reads: CommonMark alone, or with GFM's extensions, what
//! GitHub reads past GFM's spec, and the syntaxes neither has, each a flag.

/// The constructs past CommonMark a parse reads.
pub const Extensions = packed struct {
    /// GFM: pipe tables.
    tables: bool = false,
    /// GFM: `[ ]` and `[x]` at a list item's start.
    task_lists: bool = false,
    /// GFM: `~text~` and `~~text~~`.
    strikethrough: bool = false,
    /// GFM: `www.`, `http://`, `https://` and `ftp://` links and e-mail
    /// addresses, linked bare.
    autolinks: bool = false,
    /// GFM: raw HTML's disallowed tags filtered by the HTML writer.
    tagfilter: bool = false,
    /// `[[target]]` and `[[target|label]]`.
    wikilinks: bool = false,
    /// A leading `---` YAML or `+++` TOML block, given as the first block.
    front_matter: bool = false,
    /// GitHub: each heading an id, made of its text (`Events.headingId`).
    heading_ids: bool = false,
    /// GitHub: a block quote that starts with `[!NOTE]`, or another of its
    /// kinds, on a line of its own is an alert.
    alerts: bool = false,
    /// GitHub: `[^label]` names a footnote, which `[^label]: text` defines.
    footnotes: bool = false,
    /// GitHub: `$…$`, `$$…$$` and `` $`…`$ `` are math, TeX that is not read as
    /// Markdown.
    math: bool = false,
    /// `# Title {#id .class key=value}`: what a heading ends with in braces is
    /// its id, its classes and more, and no part of its text.
    heading_attributes: bool = false,
    /// Straight quotes as curly ones, `--` and `---` as dashes and `...` as an
    /// ellipsis.
    smart_punctuation: bool = false,
    /// `^text^`.
    superscript: bool = false,
    /// `~text~`; strikethrough is then `~~text~~` alone.
    subscript: bool = false,
    /// `==text==`.
    highlight: bool = false,
    /// `++text++`.
    insert: bool = false,
    /// `:tada:`: an emoji by the name GitHub gives it.
    emoji: bool = false,
    /// A line of a paragraph as a term, and under it `: text` as its
    /// definition.
    definition_lists: bool = false,
    /// `::: name` to a `:::`: a container with a name of the caller's.
    fenced_divs: bool = false,

    /// Whether an inline mark past GitHub's is read.
    pub fn marked(e: Extensions) bool {
        return e.smart_punctuation or e.superscript or e.subscript or e.highlight or e.insert or e.emoji;
    }

    /// CommonMark, and nothing past it.
    pub const commonmark: Extensions = .{};
    /// What GFM's spec adds to CommonMark's.
    pub const gfm: Extensions = .{ .tables = true, .task_lists = true, .strikethrough = true, .autolinks = true, .tagfilter = true };
    /// `gfm`, and what GitHub reads past its spec: heading ids,
    /// alerts, footnotes and math.
    pub const github: Extensions = .{ .tables = true, .task_lists = true, .strikethrough = true, .autolinks = true, .tagfilter = true, .heading_ids = true, .alerts = true, .footnotes = true, .math = true };
};
