# datapad

datapad is a CommonMark and GitHub Flavored Markdown parser for Zig: a pull parser whose every event, and every part
of one (a link's destination, title and label, a code block's info string, a table cell), carries its exact byte span,
an HTML writer that gives CommonMark's reference output, safe by default, and a Markdown writer.

## Install

Requires Zig 0.17.1. Fetch with `zig fetch --save "git+https://github.com/pedronaugusto/datapad#v0.3.0"`, then
obtain the `datapad` module through `b.dependency` and add it to your executable's imports. datapad depends on
aegis and xenoglyph, and does no I/O: it parses bytes it is given.

## Usage

`Document.parse` reads a text's blocks once; `Events` gives the document as a stream of events, each with its span in
the text. A document borrows its text until `deinit`.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const datapad = @import("datapad");

// A page with front matter, a wikilink and a link.
const page = "---\ntitle: Notes\n---\n# Notes\n\nSee [[ideas]] and [the spec](https://spec.commonmark.org/).\n";
var document = try datapad.Document.parse(gpa, page, .{ .extensions = .{ .wikilinks = true, .front_matter = true } });
defer document.deinit();
const front = document.frontMatter().?;
std.debug.assert(front.format == .yaml);
std.debug.assert(std.mem.eql(u8, front.body.of(page), "title: Notes"));
var events = try datapad.Events.init(gpa, &document);
defer events.deinit();
var targets: [2][]const u8 = undefined;
var found: usize = 0;
while (try events.next()) |event| switch (event.kind) {
    .enter => |node| if (node == .link) {
        // Every event carries its span: here the line a link is on.
        std.debug.assert(document.lineOf(event.span.start).line == 6);
        targets[found] = node.link.destination.of(page);
        found += 1;
    },
    else => {},
};
std.debug.assert(found == 2);
std.debug.assert(std.mem.eql(u8, targets[0], "ideas"));
std.debug.assert(std.mem.eql(u8, targets[1], "https://spec.commonmark.org/"));
```
<!-- END GENERATED -->

`html.render` writes a text as HTML in one call:

<!-- BEGIN GENERATED zig build docs -- html -->
```zig
const datapad = @import("datapad");

const text = "*Hello* <b>world</b>, [click](javascript:alert(1))\n";
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
// Safe by default: raw HTML left out, a destination that runs script emptied.
try datapad.html.render(gpa, &out.writer, text, .{});
std.debug.assert(std.mem.eql(u8, out.written(), "<p><em>Hello</em> <!-- raw HTML omitted -->world<!-- raw HTML omitted -->, <a href=\"\">click</a></p>\n"));

// An event at a time, to change what is written: here each link is marked, a script's still emptied.
out.clearRetainingCapacity();
var document = try datapad.Document.parse(gpa, text, .{});
defer document.deinit();
var events = try datapad.Events.init(gpa, &document);
defer events.deinit();
var page: datapad.html.Page = .init(&out.writer, &events, .{});
while (try events.next()) |event| {
    if (event.kind == .enter and event.kind.enter == .link) {
        try page.enter(event, .{ .attributes = &.{.{ .name = "rel", .value = "nofollow" }} });
    } else if (event.kind != .html) try page.event(event);
}
try page.finish();
std.debug.assert(std.mem.eql(u8, out.written(), "<p><em>Hello</em> world, <a href=\"\" rel=\"nofollow\">click</a></p>\n"));
```
<!-- END GENERATED -->

`markdown.write` writes a document as Markdown again, laid out one way:

<!-- BEGIN GENERATED zig build docs -- markdown -->
```zig
const datapad = @import("datapad");

const text = "Notes\n=====\n* one\n* *two* <!-- draft -->, [three][x]\n\n[x]: /three\nThe end\n";
var document = try datapad.Document.parse(gpa, text, .{});
defer document.deinit();
var events = try datapad.Events.init(gpa, &document);
defer events.deinit();
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
// An event at a time, to change what is written: here the comment is left out.
var page: datapad.markdown.Page = .init(&out.writer, &events);
while (try events.next()) |event| if (event.kind != .html) try page.event(event);
try page.finish();
std.debug.assert(std.mem.eql(u8, out.written(), "Notes\n===\n\n* one\n* *two* , [three][x]\n\nThe end\n\n[x]: /three\n"));
```
<!-- END GENERATED -->

## Events

An `Event` is 32 bytes: a `Span` (two `u32` offsets, `span.of(text)` its bytes) and what it is. Containers and leaves
are entered and exited around what they hold (`enter` and `exit` with a `Node`: paragraph, block quote, heading, list,
item, code block, HTML block, front matter, table, table head, row and cell, emphasis, strong, strikethrough, link,
image, alert, footnote). Between them come `text` (never across a line: a paragraph's lines arrive as text, break,
text), `escape`, `reference` (an entity's or a numeric reference's code points), `code` (a code span's content after the
spec's stripping), `math`, `html`, `spaces` (the columns left of a tab a container took part of, before a code or HTML
block's line), `soft_break`, `hard_break`, `rule`, `task` and `footnote_reference`. Text the spec rewrites is given as
its source span and its meaning, never as a copy, so every event maps back to the source.

A `Link` says how it was written (inline, reference, collapsed, shortcut, autolink, email, extended, wiki) and gives
its destination's span as written; `writeDestination` unescapes it, a table cell's `\|` too, and decodes its
references. Its title and label are `Events.title` and `Events.label`, read while the iterator is in the leaf that holds
the link; a title over lines in a container has the container's markers in its span, and `Events.writeTitle` writes what
it means. A link kept past its leaf is refused, never read against another's spans.

`Events.init` allocates once, the memory `Events.memory` gives: some KiB, the longest paragraph's length, and more for
its Markdown, up to 128 bytes for each byte of a text of brackets or stars alone; where headings have ids, twice their
text and under 64 bytes for each. `Events.initBuffer` takes the caller's. `next` never allocates, and returns after every event, so a caller on an `std.Io` cancels between events.
`Document.lineOf` gives an offset's line and column.

## Syntax

`Extensions.commonmark` reads CommonMark 0.31.2 alone; `Extensions.gfm`, the default, adds GitHub Flavored Markdown's
tables, task list items, strikethrough, extended autolinks and the tagfilter, each a field of its own.
`Extensions.github` adds what GitHub reads past that spec:

- `heading_ids`: each heading has an id, `Events.headingId` while the iterator is in it, made as GitHub makes it: its
  text in lower case, spaces as hyphens, punctuation left out, and a number after it where another heading has it
  (`setup`, `setup-1`). No two are the same, whatever the headings say.
- `alerts`: a block quote whose first line is `[!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]` or `[!CAUTION]` alone, in
  any case, is an `alert` node with its kind and its marker's span; the marker is no part of what it holds. One inside
  another block, or with nothing in it, is a quote. The HTML writer gives it GitHub's classes and title, without the icon.
- `footnotes`: `[^label]` names a footnote that `[^label]: text` defines, going on over the lines after it that are
  indented by four columns. A `footnote_reference` has the footnote's number, and the `footnote` nodes come after
  everything else, in the order they are first named, wherever they are written; one nothing names is not given, and
  `Document.footnotes` lists them all. The HTML writer puts them in a section at the end, linked both ways.
- `math`: `$x$`, `` $`x`$ `` and, displayed, `$$x$$` are `math` events with the TeX as written. `$5 and $6` is money and
  `$HOME/$USER` a path: a single `$` has no space right inside it, and no letter or digit right before the first or after
  the second; `` $`n`$th `` is math where that rule is in the way. The HTML writer puts the TeX, escaped, in a
  `<span class="math math-inline">` or `math-display`, for a script of the page's to set; it is a stranger's TeX there, so
  set it with that library's own safe mode.

The rest are off unless asked for:

- `wikilinks`: `[[target]]` and `[[target|label]]` (and `![[...]]` for an image) are links of kind `wiki` whose
  destination is the target as written. A target alone is the link's text, not read as Markdown; a label is read
  as a link's text is, over lines if it runs on. A wikilink runs to its first `]]` with no other bracket before it,
  its target on one line and not blank, its label not empty. In a table's cell, where a bare `|` ends the cell, it is
  `[[target\|label]]`. It is read before the brackets around it, so no link holds one.
- `front_matter`: a text that starts with a `---` line closed by a `---` or `...` line (YAML), or a `+++` line
  closed by a `+++` line (TOML), has that block as its first, a `front_matter` node whose events are its body's
  lines. `Document.frontMatter` gives its format, its span and its body's. datapad reads neither language. An
  opening line never closed is Markdown.
- `heading_attributes`: `# Title {#id .class key=value}` gives the heading its id and classes. `Attributes` reads them from
  the node's `attributes`. The page writes the pairs only with `unsafe`.
- `smart_punctuation`: straight quotes as curly ones, `--` and `---` as dashes, `...` as an ellipsis, as cmark's: each a
  `reference` event.
- `superscript` `^a^`, `subscript` `~a~` (strikethrough is then `~~a~~` alone), `highlight` `==a==` and `insert` `++a++`.
- `emoji`: `:tada:`, by the names GitHub gives them, an `emoji` event.
- `definition_lists`: each line of a paragraph is a term where `: text` comes under it, or after a blank line.
- `fenced_divs`: `::: name` to a line of at least as many colons is a `div` with its `info`, a `<div class="name">` in the
  page. `::: {.a .b}` gives classes alone.

`Document.Options.resolver` is asked where a reference has no definition: it gives a destination and a title, or leaves
it text. `Events.target` has what it gave.

## Limits

Markdown has no invalid document, so `parse` refuses only on a limit, each named: the text's length (`input`, 16 MiB
by default), container nesting (`depth`, 128, at most 1024), blocks, reference definitions and the empty cells tables
give the rows that lack them (`cells`, 524,288: a row is as wide as its header, however little it writes). Given
`Document.Options.diagnostics`, it says which and at what offset, and keeps no pointer to it. One limit the block pass
cannot decide: the bytes reference links reproduce in output (`expansion`, 64 MiB), which `next` counts as each
resolves and refuses past with `ExpansionTooLarge`; `Events.refusal` says where.

Nothing recurses, and the work is linear in the text and the empty cells of its tables: the block pass's steps
(`Document.stats`) and the inline pass's (`Events.work`), every scan's bytes counted, stay within a fixed number per
input byte on the inputs that make Markdown parsers slow.

## HTML

`html.render` parses a text and writes its HTML, and frees what it allocated before it returns; what it wrote before
an error stays written. Its `parse` options' diagnostics get an expansion refusal too. `html.write` writes the events
of a document already parsed.

`html.Page` is the writer under both, given an event at a time by the caller's loop, so what stands in the loop changes
the page. An event not given is not written, and one changed is written changed. `Page.enter` writes a node's opening tag
with another destination or title, an id, or attributes; `Page.text` writes text of the caller's, escaped, and
`Page.html` HTML of its own, as it is: a code block's lines highlighted, a link rewritten or marked `nofollow`.

`html.render` and `html.write` give CommonMark's reference HTML byte for byte. All are safe by default: raw HTML is written as `<!-- raw HTML
omitted -->`, and a destination that runs script (`javascript:`, `vbscript:`, `file:`, and `data:` other than a PNG,
GIF, JPEG or WebP image), judged by the URL that would be written, is emptied; `html.Options.unsafe` writes both as
they are, and `html.Options.raw_html` writes the HTML as text instead. `html.Options.source_positions` writes where each
block is in the text, `data-sourcepos="1:1-3:12"`. Ill-formed UTF-8 and U+0000 are written as U+FFFD, in a URL percent-encoded. `html.Options.soft_break` writes
a soft break as a line ending, a space or `<br />`. Front matter is left out.

An id is chosen by whoever wrote the text, so each starts with `html.Options.id_prefix`, `user-content-` unless set: it
names nothing in the page around the text. A link to `#setup` is written `#user-content-setup`, and leads to its
heading. `html.Options.class_prefix` starts the classes a text chooses the same way. Two texts on one page take a prefix
each; a text you trust can take none.

## Markdown

`markdown.write` writes the events of a document as Markdown that gives the same HTML under the same extensions: a blank
line between blocks, a space after a marker, code between fences, link definitions at the end. What the text writes
within a line (a link's kind, an emphasis's character, an escape) is kept. `markdown.Page` is given an event at a time,
as `html.Page` is; `Page.text` writes text of the caller's, escaped. A footnote nothing names is not written. HTML that
never ends (`<!--` with no `-->`) takes in the footnotes, which come last. The head of `src/markdown.zig` names the few
other texts whose HTML no Markdown laid out this way gives.

## Scope

Out: a tree (events are the API; a tree is a walk with a stack), writers other than HTML and Markdown,
and reading files.

## Testing

`bay test` runs the suite and the usage example. The specs are the reference: every one of CommonMark 0.31.2's 652
examples, and every one of the GFM spec's 24 extension examples, read from the specs as they are published and
compared byte for byte. Each is written as Markdown too, and what is written gives the example's HTML.

cmark's and cmark-gfm's pathological inputs, 26 of them, and 18 shapes of datapad's own are held to a bound of 48
steps per input byte, and each of cmark's to the HTML its test expects. Properties over generated Markdown hold the
block table's and the stream's guarantees under every set of extensions, and a fuzz target over any bytes, or Markdown
mutated, holds every span, nesting, order, the work bound, and the expansion limit refusing exactly when a recount of
the stream passes it. Each property was checked against a planted fault. `bay bench` times parsing and HTML over the
CommonMark spec, the spec repeated to 16 MiB, any corpus given, and the pathological shapes at three sizes.

The design is [docs/design.md](docs/design.md).

## Stability

datapad is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release (0.1 to 0.2), with a
CHANGELOG entry saying what changed and what to write instead; a patch release never breaks.

## Licence

MIT. See [LICENSE](LICENSE).

src/scan/entities.zig is generated from the HTML Standard's table of named character references
(testdata/whatwg/entities.json), Copyright © WHATWG (Apple, Google, Mozilla, Microsoft), under the Creative Commons
Attribution 4.0 International License: see [LICENSES/whatwg-CC-BY-4.0.txt](LICENSES/whatwg-CC-BY-4.0.txt).

The tests read the CommonMark Spec 0.31.2 (testdata/commonmark), Copyright © 2014-16 John MacFarlane, and the GitHub
Flavored Markdown Spec 0.29 (testdata/gfm), as cmark-gfm 0.29.0.gfm.13 publishes it, each unmodified and under the
Creative Commons Attribution-ShareAlike 4.0 International License: see [LICENSES/CC-BY-SA-4.0.txt](LICENSES/CC-BY-SA-4.0.txt).

src/scan/emojis.zig is generated from gemoji's names (testdata/gemoji), Copyright (c) 2019 GitHub, Inc., under the MIT
License: see [LICENSES/gemoji-MIT.txt](LICENSES/gemoji-MIT.txt).

The smart punctuation cases (testdata/commonmark/smart_punct.txt) are cmark's; the pathological tests (src/pathological_test.zig) and benchmark shapes (bench/main.zig) are written from cmark's and
cmark-gfm's test/pathological_tests.py, Copyright © 2014 John MacFarlane, under the BSD 2-Clause License: see
[LICENSES/cmark-BSD-2-Clause.txt](LICENSES/cmark-BSD-2-Clause.txt).
