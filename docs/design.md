# Design

datapad reads CommonMark 0.31.2 and GitHub Flavored Markdown into a stream of
events, each with its exact span in the text, and writes them as HTML or as
Markdown again. It depends on aegis and xenoglyph, does no I/O, and parses
bytes it is given.

This describes the implementation in this repository. Change it with the code
whenever an owner, invariant or decision changes.

## Scope

In: CommonMark 0.31.2 whole; GFM's tables, task list items, strikethrough,
extended autolinks and tagfilter, each a flag (`.gfm` sets all); two opt-in
syntaxes, wikilinks (`[[target]]`, `[[target|label]]`) and front matter (a
leading `---` or `+++` block given as the first block, its lines as text;
datapad reads neither the YAML nor the TOML); what GitHub reads past GFM's spec, each a flag
(`.github` sets them with GFM's): heading ids, alerts, footnotes and math; what other parsers
read and neither spec has, each a flag no set holds: heading attributes, smart punctuation,
superscript, subscript, highlight, insert, emoji by name, definition lists and fenced divs;
the HTML writer, CommonMark's reference HTML byte for byte, safe by default (raw
HTML omitted, `javascript:`, `vbscript:`, `file:` and non-image `data:` destinations blanked), `unsafe` to
write both as they are; and the Markdown writer.

Out, by decision:

- A tree: events are the API. A consumer that wants a tree builds one from
  events with a stack, as every renderer does anyway, and one that wants other
  output changes the events on their way to the writer.
- Other writers (man, LaTeX, a terminal), syntax highlighting of code
  blocks (datapad gives the info string).
- Reading files: datapad parses bytes it is given.

## Layers

[ci/layers.zig](../ci/layers.zig) checks the production import graph: imports
stay in their layer or go down.

| Layer | Files and what they hold |
|---|---|
| Vocabulary | `Span.zig` (`u32` offsets), `Limits.zig` (the limits, and where a refusal met one), `Extensions.zig` (`Extensions`), `Resolver.zig` (what the caller says of a reference with no definition). |
| Scan | `scan/chars.zig` (CommonMark's ASCII and Unicode classes, the Unicode ones through xenoglyph's General_Category), `scan/line.zig` (columns with tab stops of 4), `scan/entities.zig` (the 2125 HTML5 references, generated), `scan/Marks.zig` (a leaf's bytes that inline constructs start or end at, counted), `scan/Emoji.zig` (an emoji by its name, from `scan/emojis.zig`, generated). |
| Blocks | `Attributes.zig` (a heading's and a div's braces), `block/front_matter.zig`, `block/Block.zig` (the block table's record), `block/leaves.zig` (what a line starts), `block/references.zig` (definitions and the link scanners both passes share), `block/containers.zig` (the pass). |
| Document | `Document.zig`: the text it borrows and the block pass's tables. |
| Event vocabulary | `event.zig`: `Event`, `Node`, `Link`, checked at 32 bytes at compile time. |
| Inline parts | `inline/items.zig` (the leaf's item list), `inline/code.zig`, `inline/math.zig`, `inline/html.zig`, `inline/autolink.zig`, `inline/reference.zig`, `inline/extended.zig`, `inline/smart.zig` (a run of hyphens as dashes). |
| Inline rules | `inline/delimiters.zig` (emphasis), `inline/links.zig` (brackets, tails, labels, wikilinks). |
| Inlines | `inline/Leaf.zig`: one leaf's inline pass and its events. |
| Ids | `Ids.zig`: the headings' ids given so far, each made of its text and no other's. |
| Footnotes | `Footnotes.zig`: the footnotes named so far, their numbers, and which are still to be given. |
| Resolution | `resolve.zig`: what a destination, a title or an info string means, its escapes and references resolved. |
| Events | `Events.zig`: the pull iterator over blocks and leaves. |
| Writers | `html.zig`, `markdown.zig`. |
| Public | `datapad.zig`. |

`tools/generate.zig` writes `scan/entities.zig` from WHATWG's entities.json; the
tests write it again and compare it byte for byte. `tools/emoji.zig` writes
`scan/emojis.zig` from gemoji's emoji.json the same way.

## Two passes

The block pass (`Document.parse`) reads the text once, a line at a time, as
CommonMark's appendix A does: each line continues the open containers it can,
opens the blocks it starts, and goes to the open leaf, a lazy paragraph or a new
one. The open blocks are an explicit stack. It writes the block table (every
block in document order with its depth, span and content lines), the line table
and the label table of definitions, normalized by Unicode case folding and
sorted, the first of each label resolving. Front matter, where the extension is
on, is read before the first line as the table's first block.

The inline pass runs lazily, one leaf at a time, as `Events.next` reaches it: the
leaf's lines are joined into the iterator's memory and read once into an item
list (text, delimiter runs, brackets, code, HTML, references, breaks, links).
Emphasis is matched by the spec's delimiter algorithm and links by its bracket
stack. Then the items are given out as events.

Nothing recurses. `Events` allocates once, sized by the block pass from the
longest run of inlines (a paragraph, a heading or a table's row), the most marks
in one, the deepest container and the widest table, or takes the caller's buffer;
`next` and the writer allocate nothing. The marks are the bytes a construct starts
or ends at: text costs a byte for a byte, and a mark what it can make, so a
16 MiB line of letters takes 16 MiB and not what as many brackets would.
`html.render` is both passes and the writer in one call, and frees what they
allocated before it returns.

## Changing what is written

The writer is `html.Page`: a value given one event at a time, by a loop that is the caller's. Whatever stands between
`Events.next` and `Page.event` changes the output, so there is no hook, no callback to be called back from and no list
of events to edit: a caller leaves an event out, gives one changed, or writes its own text or HTML there, one event
becoming none or many. `html.write` is that loop with nothing in it.

An event is spans of the text, so what the caller made cannot be one. It goes to the page beside the events: `text`,
escaped, and `html`, as it is. What an opening tag says beside its event (another destination or title, an id,
attributes) is a `Tag` given with the enter event, because the page must write it inside the tag. The safe page judges a
destination given there as it judges the text's: the caller may have made it from the text. `html` alone is trusted, by
its name.

The page keeps what depends on nesting (tight lists, an image's alternative text, a table's head) and checks that a
container's exit follows its enter, in every build.

## Writing Markdown

`markdown.write` gives a document's events back as Markdown that reads as they do, under the
extensions it was parsed with: rendered, it gives the HTML the text gives. It is the text laid
out one way, not the text again. What an inline is stays as it was written, copied by its span:
a link's kind, an emphasis's character, an escape, a reference. How blocks stand is the
writer's: a blank line between two, `===` or `---` under a heading that was underlined, code
between fences longer than any in it, a list's own marker, the link definitions at the end.
What is written of both specs' examples and of Markdown mutated is the same when it is written again.

A character is escaped only in text of the caller's (`Page.text`). In the document's own, a line
that would start a block is instead placed as the text had to place it: indented under the
paragraph's first line, or under a link definition, where an indented line is a paragraph's. HTML that never
ends takes in all after it, so the definitions stand before it. The few documents that have no Markdown but
their own text are listed at the head of `markdown.zig`.

## Alerts

GitHub's alert is a block quote that says how it is meant: `> [!NOTE]`, or `TIP`, `IMPORTANT`, `WARNING` or `CAUTION`,
alone on its first line. The block pass reads it, when the quote's first paragraph closes: the quote's record becomes an
alert's and the line leaves the paragraph, as a definition does, so what is left is read as any paragraph is. It is a
node of its own and not a flag of the quote, so a reader that knows no alerts is told by its `switch`. The marker is in no
event, and the node has its span.

GitHub publishes no grammar for it, only that an alert is no part of another block, so the reading is the narrow one:
the quote is held by nothing, the marker is on its own first line, whatever case it is in, with only spaces after it,
and an alert that would hold nothing is the quote it is written as.

## Footnotes

`[^label]: text` defines a footnote and `[^label]` names it, as cmark-gfm reads them. A definition is a container of the
block pass: it ends a paragraph, holds any block, a definition too, and goes on over blank lines and lines four columns
in. Its label is normalized as a link's is and kept in a table of its own, the first of a label the one named. A
reference is read where a bracket made no link, so `[^a](/u)` is a link; what was read in the label is taken off the item
list, its letters being the label. No link holds a reference, as none holds a link, since the page makes it one.

A footnote is read after the text, and only if it is named, wherever it is written. So the stream gives it there: the
text, then each footnote in the order they are first named, those a footnote names after the ones the text does. It is
the stream and not the writer that knows this, or each writer would hold the footnotes back for itself. The walk is over
the block table, which has where each definition starts and ends: the text's skips them in a step, and each is given
once however they name each other. The spans go back where a footnote starts, the one place they do. A footnote no
reference reaches from the text is not given, one named only by itself included; `Document.footnotes` has them all.

The number is given when the reference is, so it needs no pass before. What cannot be known then is how often a footnote
will be named later: a reference in a footnote after it is in no link back at its end.

Three things are not as cmark-gfm has them. It numbers the references in the order they are written, one in a definition
in its place, so it gives a footnote that only one never named names; here the text's come first and lead to all that is
given. It writes a `[^label]` that no footnote has as it is, where here that is no
construct and what is in the brackets is read as any text is. And a link whose text holds a reference stays a link there,
one inside the other.

The HTML is cmark-gfm's, but for its ids: `fn:1`, `fnref:1`, `fnref:1:2`. They are of numbers, so no label is in one, and
of a colon, which a heading's id never has, so none of the text's elements has another's.

## Math

`$…$`, `$$…$$` and `` $`…`$ `` are math: TeX, which datapad does not read. It is an inline as a code span is, found where
it starts, its content literal and given a line at a time, with whether it is displayed. A ```` ```math ```` block is
the code block it is, its info string `math`.

GitHub publishes no grammar for it. Dollars are mostly money or a shell's variables, so a single one is read by the rule
pandoc publishes, no whitespace right inside either and no digit right after the second, and by what others saw GitHub's
pages do: no letter right after the second, no letter or digit right before the first. So `$5 or $6`, `US$5` and
`$HOME/$USER` are text. The letters are ASCII's alone: a script written without spaces has its math between its own. A
backtick before the closing dollars leaves them text, since a code span may start there and the `$HOME` in one is no
math; `` $`…`$ `` is for TeX where the rule would not take it, as in `` $`n`$th ``. What is left is `$5 or 6$`, and `${a}/${b}`
outside a code span: a backslash before a dollar keeps it text.
Displayed math is no block: a line in it that starts a list or underlines a heading does so, as in a code span over
lines, and the fenced block is there for that.

The HTML writer writes the TeX escaped in a `span` with a class, and sets none of it.

## Heading ids

`Extensions.heading_ids` is a flag of the parse and not of the writer, so the stream has the id where the page does: at
the heading's enter, for a table of contents or a link checker (`Events.headingId`). It is GitHub's rule: the heading's
text in lower case, each space a hyphen, every character left out that is no word's, no hyphen and no space. The text is
what the heading reads as, so it is made of the leaf's own events: the leaf is one value over memory that reading does
not write, and a copy of it read ahead leaves the stream where it was. Each character is put in lower case by itself, so
a sigma that ends a word is as any other.

An id is one element's. Where a heading's was given before, the first number from 1 that makes a new one follows it, and
"new" is asked of every id given, so a heading that spells another's numbered id takes neither's. Each heading of one
text goes on from the number the last one took, and a number is passed over only where a heading spelled it, once for
each. A heading whose text leaves nothing has no id, since HTML has no empty one.

The ids are in a tree that branches on the first bit two of them differ in. A table of hashes is quadratic for whoever
picks the headings to collide in it, and a library with no source of chance cannot hide its hash.

The text's author chooses the ids, and an id is a name in the page: a script reads `window.name`, a style and a link
find it. So every one starts with `html.Options.id_prefix`, `user-content-` as GitHub has it, and a link the text makes
to `#name` is written with it, so that it leads where its author meant with no script's help.

A heading that gives itself an id (`{#id}`) has that one as it is written, and is among the ids given: another heading
of it takes a number. One that starts as a footnote's does (`fn:`, `fnref:`) is no attribute, so a footnote's stays its own.

## Past both specs

No spec has these, so each is read as the parsers that have it do, narrowly where they differ: what is not clearly one
is text.

- Attributes are the last thing on a heading's line, after a space, and every word in the braces is one: `{x}` is text.
  They leave the line in the block pass, so no inline is read in them and the heading's node has their span.
- `^`, `=`, `+` and `~` are matched by the delimiter algorithm, a run of its own length only (`^a^`, `==a==`, `++a++`,
  `~a~`), so what is linear for emphasis is for them. With `subscript` one tilde is no longer GFM's strikethrough.
- Smart punctuation is cmark's, held to cmark's own cases. A quote, a dash and an ellipsis are `reference` events: the
  span is what is written, and the payload what it reads as, which is all a reader needs to know of one.
- An emoji is one of the names GitHub gives, in the event as a number of two bytes. Its text and names are kept packed.
- A definition list is made of the paragraph before the first `: `, each of its lines a term, as PHP Markdown Extra has
  it. The paragraph's record is replaced by the list's and the terms', while it is still the table's last, so nothing
  moves. A paragraph goes on lazily, so a new term needs a blank line before it. A definition is loose by itself.
- A fenced div is a container that takes nothing from a line, so a line under a thousand of them would cost a thousand
  steps for a byte. Divs open right inside one another are a run, passed in one step, and the shortest fence in it says
  whether a closing one closes any.

A class is a name in the page as an id is, so the text's start with `html.Options.class_prefix`; an attribute's name is
not the text's to choose (`onclick`), so only `unsafe` writes pairs.

## A reference with no definition

`Document.Options.resolver` is asked in the inline pass, after the definitions and the footnotes, once for each place.
What it gives is the caller's bytes, which no span holds, so the link's destination is empty and `Events.target` has the
caller's; the writers and `Events.writeDestination` read it first. The page judges it as it does any destination, and its
bytes count against `Limits.expansion`. Without a resolver a leaf's memory has no room for it.

## Positions

Every event's span is exact, and parts of an event carry spans of their own:
a link's destination and a code block's info string in the event, a link's title
and label in the leaf's side table, which `Events.title` and `Events.label` read
while the iterator is in that leaf. A link kept past its leaf is refused by a
check, never read against another link's parts. Text the spec rewrites (escapes,
references, a code span's stripped spaces) is given as its source span and its
meaning. A title is one span however many lines it is on, so between them it
holds their containers' markers and indentation: `Events.writeTitle` and the
HTML writer read it through the content lines, a definition's kept as any
other's, and leave those out.

## Linear work

Every scan is bounded or remembers what it found, and the work is counted: the
block pass's steps (`Document.stats().work`) and the inline pass's
(`Events.work`), each scanner adding a step per byte or item it reads. The
pathological tests hold the sum to 48 steps per input byte. What keeps each
construct linear:

- Emphasis: the look back for an opener stops at `openers_bottom`, per character,
  can-open and length mod 3, compared by position on the stack, so a floor that a
  later match took off the stack still holds (cmark's issue #389).
- Links: once a link closes, every `[` below is out of play, kept as one floor
  index on the bracket stack, not by walking down to it. Closing a link or an
  image reads none of the items in its text: no bare URL is read there that
  would have to be taken back. A destination's
  parentheses nest at most 32 deep, as cmark cuts them (the spec asks for 3).
- Code spans: the leaf's backtick runs are listed once, by length, and each
  opener finds its closer from where the last search of its length stopped.
- Raw HTML: a search for a comment's, a declaration's, a processing
  instruction's, CDATA's or an attribute value's end that missed is not made
  again in the leaf.
- Extended autolinks: a scan stops at the first byte the link cannot hold, a
  domain ruled out by an underscore rules out every one that starts before that
  underscore, and a link's parentheses are counted once while its trailing ones
  are trimmed.
- Wikilinks: the scan for `]]` stops at the first bracket, so each byte is read
  for one `[[` at most.
- Math: a search stops where the next of its kind would start, at any dollar for `$`
  and at the next `$$` for `$$`, so a byte is read for one of each at most.
- Footnotes: each definition's end is in its record, so passing over one costs a step
  whatever it holds, and one inside others is read once. A label is read for one
  bracket alone.
- Heading ids: a heading's leaf is read twice. An id is found in a step for each bit
  it has at most, and the numbers tried after one are the headings that spelled them.
- Tables: the delimiter row is read once, into the iterator's memory, and a row
  no further than its table's columns. The empty cells a short row is given
  (GFM) are bytes of no text, so they are not linear in it: `Limits.cells`
  bounds them.
- Blank lines: a line whose rest is blank walks the open lists and items the same
  way whatever its bytes, so the walk is taken in one step while the open blocks
  are unchanged (a generation count says so); runs of blank lines under deep
  lists cost their length, not their length times the depth, a code or HTML block
  open inside them or not.
- A line under or opening many containers: a run of indentation is read once,
  each container taking its columns of it, and so is what rules a thematic break
  out, though each item the line opens asks whether its rest is one.

## Limits

The text is any bytes, and every limit is checked by the block pass with a named
error and its offset: input length, container depth (the stack is memory a
document controls), blocks, definitions and the empty cells tables give their
short rows (cmark-gfm's bound, 512Ki by default). The bytes reference links reproduce
in output cannot be known before the inline pass, so `Events.next` counts them as
each link resolves and refuses past `Limits.expansion`, then on every later call.

A refusal is told by what refused. `parse` fills the diagnostics its options point
at before it returns, and the document keeps no pointer to them; a stream keeps
its own (`Events.refusal`), so two over one document do not share one. `html.render`
owns the whole operation, so its diagnostics get either.

`parse` takes no `Io`: its pass is linear and bounded by `Limits.input`.

## Readings where the specs leave room

- GFM tables: a delimiter row needs no pipe, as cmark-gfm reads it, since a row
  of hyphens alone under a paragraph is a setext underline, which is read first;
  a delimiter cell may have a line tabulation or form feed around it, CommonMark
  0.29's whitespace, which GFM's spec builds on.
- In a GFM table's row a pipe after a backslash ends no cell, whatever comes
  before the backslash (`\\|` too), and the backslash is the pipe's alone: a cell's
  inlines are read as if it were not there, as cmark-gfm reads them. So an autolink,
  a bare URL, a destination, a title, raw HTML, a code span and a label each hold
  the pipe. The leaf's joined text leaves those backslashes out; spans still cover
  them, a destination's and a title's are as written, and the writers take them out.
- An autolink's URL and text have their character references read, as CommonMark
  asks of everything but code (§2.5) and cmark does; commonmark.js leaves them as
  written, and no example of the spec has one. Its backslashes are its own (§6.5).
  A bare URL is as written, as cmark-gfm has it.
- A bare URL (`www.`, `http://`) is no link while a bracket still open can make a
  link or an image, as cmark-gfm reads it: `[see http://a.b](x)` is a link to `x`.
  So one after a `[` never closed is text.
- Wikilinks follow no spec: the target is literal and on one line, a label is a
  link's text, the first `]]` closes it, and no other bracket may come before it.
  In a table's cell the bar between them is written `\|`, as every pipe is.
- U+0000 reads as U+FFFD, as CommonMark asks (§2.3), and so does each ill-formed
  part of UTF-8, which it does not speak of. The text is never rewritten, so a
  span holds the bytes as they are: the scanners take U+0000 for no control
  character, labels are matched with it replaced, and every writer replaces it.
- Front matter must be closed to be front matter, and only at the text's start.
- The HTML writer leaves front matter out and writes a wikilink as a link to its
  target, percent-encoded.

## Proof

- Conformance: every example of the CommonMark 0.31.2 spec and every extension
  example of the GFM spec, read from the specs as published, byte for byte.
- The Markdown writer: every example of both specs, and Markdown made of every
  construct's pieces under every set of extensions, written and read again,
  gives the HTML it gave.
- Pathological inputs: cmark's and cmark-gfm's, held to the work bound and to the
  HTML cmark's test expects, and datapad's own, held to the bound.
- Properties: the block table's guarantees over generated Markdown; the stream's
  under every set of extensions; and a fuzz target over any bytes or mutated
  Markdown with the expansion limit checked against a recount. Each was checked
  against a planted fault. The nightly tier runs every property under Zig's
  fuzzer.
- Benchmarks: `bench/main.zig`, rows of parsing and writing over the spec, the
  spec at 16 MiB, any corpus given, and the pathological shapes at three sizes.
