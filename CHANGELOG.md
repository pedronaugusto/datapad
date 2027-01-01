# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and versions
follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.4.0] - 2027-01-01

### Breaking

- `Node` (also `Events.Node`) and `Document.Block.Kind` have new members: `definition_list`, `definition_term`,
  `definition` and `div`, in `Node` also `superscript`, `subscript`, `highlight` and `insert`. `Document.Block.Data` has
  `definition` and `div`, and `Event.Kind` (also `Events.Event.Kind`) has `emoji`. None is given unless its extension is
  set. Migration: an exhaustive `switch` over one of them names the new ones.
- The payload of a heading, `Node.heading`, `Events.Node.heading` and `Document.Block.Data.heading`, has `attributes`.
- `html.Page.Container` has new members: `definition`, `tight_definition` and `div`.
- `Extensions` is 20 bits wide where it was 11. Private state is new in `Events.inlines`.

### Added

- `Extensions.heading_attributes`: `# Title {#id .class key=value}` gives a heading its id and classes; `Attributes` reads
  them.
- `Extensions.smart_punctuation`: curly quotes, dashes and ellipses, as cmark writes them.
- `Extensions.superscript`, `Extensions.subscript`, `Extensions.highlight` and `Extensions.insert`: `^a^`, `~a~`, `==a==` and
  `++a++`.
- `Extensions.emoji`: `:tada:`, by the names GitHub gives them, as an `Emoji`.
- `Extensions.definition_lists`: terms with `: text` under them.
- `Extensions.fenced_divs`: `::: name` to `:::`, a container with a name of its author's.
- `Document.Options.resolver`: a `Resolver` says where a reference with no definition leads; `Events.target` gives it.
- `markdown.write` and `markdown.Page`: a document's events written as Markdown that gives the same HTML.
- `html.Options.raw_html`: the safe page writes raw HTML as text. `html.Options.source_positions`: each block's tag says where
  it is in the text. `html.Options.class_prefix` starts every class the text chooses.

### Changed

- Developed on preflight 0.28.0.

## [0.3.0] - 2026-12-29

### Breaking

- `Events.Node`, `Events.Event.Kind`, `Document.Block.Kind` and `Document.Block.Data` have new members:
  `alert` and `footnote`, and in `Events.Event.Kind` `footnote_reference` and `math`. `datapad.Node` is `Events.Node`, and
  `datapad.Event.Kind` is `Events.Event.Kind`. None is given unless `Extensions.alerts`, `Extensions.footnotes` or `Extensions.math`
  is set. Migration: an exhaustive `switch` over one of them names the new ones. The integers of `Document.Block.Kind`
  after `block_quote` are others, and `Extensions` is 11 bits wide where it was 7.
- `Events` has new fields. Migration: none where `Events.init` makes it; one written out field by field is made by
  `Events.init`.

### Added

- `html.Page`: the HTML writer an event at a time, so a caller's loop changes what is written: an event left out,
  changed, or replaced by text (`html.Page.text`, escaped) or HTML (`html.Page.html`) of its own. `html.Page.enter`
  writes a tag with what a `html.Tag` says: an id, another destination or title, attributes. A destination given there
  is judged as the text's is. `html.write` writes what it did.
- `Extensions.heading_ids`: each heading has an id as GitHub makes it, no two the same: `Events.headingId`, and the
  HTML writer's `id`. `html.Options.id_prefix` starts each, and a link to `#name` is written to it.
- `Extensions.alerts`: a block quote that starts with `[!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]` or
  `[!CAUTION]` on a line of its own is an `alert`, with its kind and its marker's span, written as GitHub writes it.
- `Extensions.footnotes`: `[^label]` names what `[^label]: text` defines. The references are numbered as they are
  given and the footnotes come after the text in that order, each once; `Document.footnotes` has every definition, and
  `Events.footnoteUses` how often one was named. The HTML writer puts them in a section, linked both ways.
- `Extensions.math`: `$…$`, `$$…$$` and `` $`…`$ `` are math, given as `math` events with the TeX as written, and written
  escaped in a `<span>` with a class.
- `Extensions.github`: GFM's extensions, heading ids, alerts, footnotes and math.
- `Span.past`: what is left of a span past its first bytes.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`).
- Every name a module exports has a doc comment.
- Pins aegis 0.7.0 and xenoglyph 0.8.0.

## [0.2.0] - 2026-12-25

### Breaking

- `Document.parse` takes `[]const u8`: `Document.parse(gpa, text, options)` where it was
  `Document.parse(gpa, .init(text), options)`. The text is borrowed until `deinit`, as before.
- `Document.diagnostics` is gone; an expansion refusal is `Events.refusal()`, and `Document.Options.diagnostics` is
  filled by `parse` alone.
- `Limits.Diagnostic` is `Limits.Diagnostics`, with the same fields (`Limits.Diagnostic.offset`,
  `Limits.Diagnostic.limit`).
- `Limits.cells` bounds the empty cells a document's tables give the rows that lack them, 524,288 by default: past it
  `Document.parse` refuses with `error.TooManyCells`, a new member of `Document.ParseError`, and `Limits.Limit` has
  `cells`. A `switch` over either names the new one; raise the limit to parse a wider table of short rows.
- `datapad.Options`, a second options type beside `Document.Options` that no function takes, is gone;
  `datapad.Extensions` stays, and is the name to use for the type under it (`Options.extensions`, `Options.Extensions`,
  `Options.Extensions.tables`, `Options.Extensions.task_lists`, `Options.Extensions.strikethrough`,
  `Options.Extensions.autolinks`, `Options.Extensions.tagfilter`, `Options.Extensions.wikilinks`,
  `Options.Extensions.front_matter`, `Options.Extensions.commonmark`, `Options.Extensions.gfm`).
- `Events.scratch`, the iterator's own memory, is `Events.inlines`, and `Document.tables.largest_leaf` is
  `Document.tables.marks.bytes`. `Events.memory` and `Document.Stats.largest_leaf` stay.
- `Events` has two other fields changed: `Events.failed` is `Events.refusal() != null`, and `Events.aligns`,
  the cells of an open table's delimiter row, is `Events.alignments`, an `Alignment` for each of its columns.

### Added

- `html.render`: a text as HTML in one call. `html.RenderOptions` holds how it is parsed and how it is written;
  everything it allocates is freed before it returns, and what was written before an error stays written. Its
  `parse.diagnostics` also gets an expansion refusal. Raw HTML stays off by default.
- `Events.refusal`: where `next` met `Limits.expansion`, once it has; null before. Two streams over one document each
  keep their own.
- `Events.writeTitle`: a link's title as CommonMark reads it, its lines without their containers' markers and its escapes
  and references resolved, with nothing escaped for HTML. `Events.title` is its span as written.

### Changed

- Pins aegis 0.6.0 and xenoglyph 0.7.0.

### Fixed

- datapad compiles for 32-bit systems, where the lookup of a named character reference did not.
- A line of `>` alone between the items of a list in a block quote makes the list loose, as a blank line does outside
  one: `> - a`, `>`, `> - b` has its items in paragraphs. The item before such a line, and a list that ends before
  one, end on their own last line.
- A line of spaces in a code block or an HTML block inside a list item keeps those past the item's indentation: they are
  the block's text, and were lost.
- An indented line after a table in a block quote or a list item, outside it, is indented code, where it was a
  paragraph.
- A table's span starts at its header row where link reference definitions stood right before it.
- A code block's `language-` class is one word: a reference to whitespace in its info string ends the word, as a space
  does. ` ```zig&#32;x ` has the class `language-zig`, where it had `x` as a second.
- An autolink's character references are read, in its destination and in its text, where they are `reference` events:
  `<https://a.b/?c&amp;d>` links to `https://a.b/?c&d`.
- `Events.memory` follows the Markdown in the longest paragraph and not its length alone: a long line of text takes a
  byte for each of its own, where it took about 207, over 3 GB for a text of `Limits.input`'s 16 MiB. A text of nothing
  but brackets or stars takes at most 128 for each.
- A link's, an image's or a definition's title over lines is written as its lines, a line feed between two, without the
  `>` of a block quote, the indentation of a list item or the spaces that start a line.
- A bare URL in a link's, an image's or a labelled wikilink's text is that text: `[see http://a.b](x)` is a link to `x`,
  as cmark-gfm reads it. No bare URL is a link while a bracket still open can make a link or an image.
- `Events.memory` is sized by the longest paragraph, heading or table row: a code block, an HTML block or front matter
  adds nothing to it, nor do a table's other rows. `Document.Stats.largest_leaf` is that length.
- A table's delimiter row is read once, not again for each row.
- Images nested in one another are read in time linear in their length, and so are domains that an underscore makes no
  link (`www.a_` repeated).
- The tagfilter writes a disallowed tag as text where a line ending follows its name, as it does before any other
  whitespace.
- Blank lines in a code block or an HTML block inside deeply nested lists cost their length, not their length times the
  depth.
- A line that opens many nested items, or is indented past many, is read in time linear in its length, whatever the
  depth. `Document.Stats.work` counts the indentation read and the bytes read for a thematic break.
- U+0000 reads as U+FFFD everywhere, as CommonMark asks: a link's destination and an autolink go on over it, a label
  with one matches the label with the other, and beside `*`, `_` or `~` it is punctuation, not a letter.
- A URL has U+0000 and ill-formed UTF-8 as U+FFFD, percent-encoded (`%EF%BF%BD`), and so, unencoded, have raw HTML written
  with `html.Options.unsafe`, `Events.writeDestination` and `Events.writeTitle`.
- In a table's cell `\|` is a pipe wherever it is, as cmark-gfm reads it: in an autolink, a bare URL, a link's
  destination or title, raw HTML and a reference's label, as it was in text and code spans. `[a\|b]` there finds the
  definition `[a|b]: /u`. The pipe in an autolink's text is an `escape` event, and `Events.writeDestination` and
  `Events.writeTitle` write it without its backslash.
- A pipe after a backslash ends no table cell, whatever comes before the backslash: `a \\| b` is one cell.
- A wikilink with a label in a table's cell, `[[target\|label]]`, links to `target`: the backslash that escapes the pipe
  is no part of it.
- A list item that starts with a heading is no task list item: `- # [ ] plan` is a heading of the text `[ ] plan`, as
  GFM reads a task marker in a paragraph alone.
- A document keeps no pointer to the diagnostics `parse` was given: reading its events writes nothing to them.
- `Document.parse` frees its label table once when memory runs out as it finishes a text that holds a link reference
  definition: it freed it twice.

## [0.1.2] - 2026-12-21

### Fixed

- `html.write`, safe by default, judges each link's and image's destination by the URL it writes: no `href` or `src` in
  a safe page has a `javascript:`, `vbscript:` or `file:` URL, or a `data:` URL other than a PNG, GIF, JPEG or WebP
  image. Destinations it lets through are written as before.
- Of `data:` URLs, a safe page has those whose type is exactly `image/png`, `image/gif`, `image/jpeg` or `image/webp`: a
  longer name that starts with one of them, as `image/png+xml`, is another type and is left out.
- `html.writeDestination` escapes an autolink's and a wikilink's destination for HTML, as it does every other.

## [0.1.1] - 2026-12-21

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on shakedown 0.8.0, a release, where it pinned shakedown as v0.7.0, a name no tag has: preflight
  0.23.1's release run refuses a pin that is not a tag.
- Development on preflight 0.21.1, the workflow generated for it. The consumer check no longer lists its packages by hand (`.packages`, gone in preflight 0.21): its build reads what a fetch of the package brings from its manifest.
- Pins aegis 0.5.1 and xenoglyph 0.6.3.

## [0.1.0] - 2026-11-27

### Added

- `Events.writeDestination`: a link's destination as CommonMark reads it, the URL it means (escapes and references resolved, `mailto:` and `http://` supplied as the HTML writer supplies them), with nothing escaped for HTML: for a terminal's link or a program's lookup. `html.writeDestination` is it escaped for HTML.
- `Events.work`: the steps the inline pass has taken, every byte and item it read, each scan's bytes included; with the block pass's (`Document.stats`), what the pathological tests hold to 48 steps per input byte. cmark's and cmark-gfm's pathological inputs, 26 of them, and 10 shapes of datapad's own extensions are tests, each held to that bound and to the HTML cmark's test expects (their BSD 2-Clause notice in LICENSES/cmark-BSD-2-Clause.txt). A fuzz target over any bytes, or Markdown mutated, under any extensions and expansion limit: every span, nesting and order, the work bound, and `ExpansionTooLarge` exactly when a recount of the stream passes the limit, checked against a planted fault. `bay bench` rows (`bench/main.zig`): parsing and HTML over the CommonMark spec, the spec at 16 MiB, any corpus given (`--corpus name=file`), and the pathological shapes at three sizes; CI compiles them. The README's usage (`examples/usage.zig`, run with the tests), and docs/design.md.
- The package: its build, the `datapad` module on aegis and xenoglyph, and its development under preflight's gate.
- Its vocabulary: `Span` (`u32` offsets, `of` its text), `Limits` (input, depth, blocks, references, expansion) and `Options` with `Extensions` (`commonmark`, `gfm`, wikilinks, front matter).
- The block pass: `Document.parse` reads a text (an `aegis.input.Untrusted` borrowed until `deinit`) once, a line at a time, into the block table, CommonMark 0.31.2's block structure: block quotes, lists and their items (bullets, ordered starts, the rules for interrupting a paragraph, tight or loose), paragraphs with lazy continuation, ATX and setext headings, thematic breaks, indented and fenced code (info strings), the seven kinds of HTML block, and tabs taken in part as §2.2 counts them. Each block's record gives its kind, depth, span from its first marker to its last byte and, for a leaf, its content lines. Link reference definitions go to the label table, matched by labels collapsed and Unicode case folded (`find`, `normalizeLabel`), the first of each label resolving. `lineOf` gives an offset's line and column. Every refusal is a limit, named (`InputTooLong`, `TooDeep`, `TooManyBlocks`, `TooManyReferences`) with its offset in a `Limits.Diagnostic`; nothing recurses, and the pass's work is linear in the text, which tests hold it to on the shapes that make block parsers quadratic. A property over generated text holds the table's guarantees (spans nested and in order, lines inside their blocks, legal nesting, the label table's first definitions, linear work), checked against planted faults.
- The HTML writer: `html.write(writer, &events, options)` writes a document's events as CommonMark's reference HTML, as cmark writes it: the spec's HTML for each of CommonMark 0.31.2's 652 examples, which the tests read from the spec as it is published (testdata/commonmark, CC BY-SA 4.0) and compare byte for byte. Safe by default: raw HTML is written as `<!-- raw HTML omitted -->`, and a link or image whose destination runs script (`javascript:`, `vbscript:`, `file:`, `data:` other than a PNG, GIF, JPEG or WebP image) gets an empty one; `Options.unsafe` writes both as they are. Destinations are percent-encoded after their escapes and references are resolved (`html.writeDestination` gives the URL a destination means), text is escaped, and U+0000 and ill-formed UTF-8 are written as U+FFFD. `Options.soft_break` writes a soft break as a line ending, a space or `<br />`.
- The events: `Events.init(gpa, &document)`, or `Events.initBuffer(&document, buffer)` in the caller's memory of `Events.memory(&document)` bytes, gives a document as a stream of `Event`s, each 32 bytes (`Node`, `Link`; the layout checked at compile time) with its exact span: each container entered and exited around what it holds, a code block's and an HTML block's lines (`spaces` before a line a tab was taken from), and a paragraph's and a heading's inlines, CommonMark 0.31.2's §6: code spans, backslash escapes, entity and numeric references (their code points), autolinks and email autolinks, raw HTML (a piece per line, sharing the tag's span), hard and soft breaks, emphasis and strong emphasis by the spec's delimiter algorithm (`openers_bottom`, the rule of 3), and links and images in all four forms (inline, full, collapsed, shortcut), no link holding another. A link's title and label are `Events.title` and `Events.label`, read while its leaf is. `next` never allocates: one leaf's inline pass runs in memory the block pass sized from the largest leaf, its labels normalized in fixed memory. It fails only past `Limits.expansion`, the bytes reference links reproduce, with the offset in the diagnostics, and every later call fails too. Each construct's scan is bounded or remembers what it found, so a leaf of openers with no closer (backticks, comments, quotes, brackets) costs its length. A property over generated text holds the stream's guarantees (nodes balanced, spans in bounds, nested and in order, text never crossing a line), checked against a planted fault.
- GitHub Flavored Markdown's extensions, each on by its `Extensions` field: `tables` (pipe tables as `table`, `table_head`, `table_row` and `table_cell` events, each cell with its column's alignment, `\|` a pipe in a cell, code spans included), `strikethrough` (one or two tildes, by the delimiter algorithm), `task_lists` (`[ ]` and `[x]` at a list item's start, a `task` event), `autolinks` (`www.`, `http://`, `https://` and `ftp://` links and e-mail addresses linked bare, trimmed as cmark-gfm trims them) and `tagfilter` (the HTML writer writes the `<` of GFM's disallowed tags as `&lt;`). `Document.extensions` holds the syntax a document was parsed with. The writer gives the GFM spec's HTML for each of its 24 extension examples, which the tests read from the spec as cmark-gfm 0.29.0.gfm.13 publishes it (testdata/gfm, CC BY-SA 4.0), and CommonMark's 652 as before.
- Wikilinks and front matter, each on by its `Extensions` field. `wikilinks`: `[[target]]` and `[[target|label]]` (and `![[...]]` for an image) are links of kind `wiki`, the target their destination as written; a target alone is the link's text, not read as Markdown, and a label is read as a link's text is, over lines if it runs on. A wikilink is one up to its first `]]` with no other bracket before it, its target on one line and not blank, its label not empty; it is read before the brackets around it, so no link holds one, and a code span or raw HTML in its label that runs past the `]]` leaves it text. The HTML writer makes it a link to its target, percent-encoded. `front_matter`: a text that starts with a `---` line closed by a `---` or `...` line (YAML), or a `+++` line closed by a `+++` line (TOML), has that block as its first, a `front_matter` node whose events are its body's lines; `Document.frontMatter` gives its `Format`, its span and its body's. datapad reads neither language. An opening line never closed is Markdown. The HTML writer leaves front matter out. The events property draws every set of extensions, wikilink pieces and front matter heads, checked against a planted fault.
- Character scanning (`scan`): CommonMark's ASCII and Unicode punctuation and whitespace, the Unicode classes by xenoglyph's General_Category; the code points either side of an offset; columns with tab stops of 4, a tab taken in part leaving the rest; and the 2125 HTML5 named character references CommonMark reads, a table `tools/generate.zig` writes from WHATWG's entities.json behind a minimal perfect hash, which the tests write again and compare byte for byte.

### Changed

- Pins aegis f52eabe, still 0.2.4, and xenoglyph ab4d381 on it, the one aegis the family builds on; development on preflight's ci-standard 158c176 and shakedown 327bc61.
- datapad's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json already declares; the hardened and hardened-tsan legs pass. `zig build check-consumer` builds ci/consumer.zig as a project that depends on datapad alone would, and runs among the gate's extra checks. .github/workflows/ci.yml, generated (`bay dev generate`), runs that gate on GitHub: datapad had none. .gitattributes keeps every file LF on every platform: a Windows checkout wrote the spec texts with CRLF, and the spec tests found none of their examples.
- Pins aegis 0.5.0 and xenoglyph 0.6.2.

### Fixed

- Inputs that took time growing with the square of their length now take time linear in it: a run of images (`![[]()` repeated) walked the bracket stack down to the last link for each link; an unclosed run of `(` in destinations (`[a](b` repeated) was read to the leaf's end for each link, and a destination's parentheses now nest at most 32 deep, as cmark's; an emphasis closer that found no opener left a floor a later match could take off the stack, after which each look back ran to the bottom (cmark's issue #389); a URL's trailing parentheses were counted again for each one trimmed; and each blank line under deeply nested lists walked every open list again.
- A GFM table's delimiter row needs no pipe, and may have a line tabulation or form feed around its hyphens, as cmark-gfm reads it: `bbb` over `-` and a line tabulation is a table of one column. A row of hyphens alone under a paragraph is still a setext heading's underline.
