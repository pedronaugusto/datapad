//! Character classes as CommonMark 0.31.2 §2.1 defines them, the Unicode
//! ones through xenoglyph's General_Category, the characters that read as
//! U+FFFD, and the code points either side of an offset, which emphasis's
//! flanking rules read.
const std = @import("std");
const xenoglyph = @import("xenoglyph");

/// `!"#$%&'()*+,-./:;<=>?@[\]^_`{|}~`.
pub fn isAsciiPunctuation(c: u8) bool {
    return switch (c) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}

/// A Unicode punctuation character: General_Category P (punctuation) or S
/// (symbol), ASCII punctuation among them.
pub fn isUnicodePunctuation(cp: u21) bool {
    if (cp < 0x80) return isAsciiPunctuation(@intCast(cp));
    return switch (xenoglyph.properties.generalCategory(cp)) {
        .connector_punctuation, .dash_punctuation, .open_punctuation, .close_punctuation, .initial_punctuation, .final_punctuation, .other_punctuation => true,
        .math_symbol, .currency_symbol, .modifier_symbol, .other_symbol => true,
        else => false,
    };
}

/// A Unicode whitespace character: General_Category Zs, or tab, line
/// feed, form feed or carriage return.
pub fn isUnicodeWhitespace(cp: u21) bool {
    return switch (cp) {
        '\t', '\n', 0x0C, '\r', ' ' => true,
        else => cp >= 0x80 and xenoglyph.properties.generalCategory(cp) == .space_separator,
    };
}

/// A word's character (UTS #18, annex C, joiners aside): Alphabetic, a
/// mark, a decimal digit or connector punctuation, `_` among them.
pub fn isWord(cp: u21) bool {
    if (cp < 0x80) return cp == '_' or std.ascii.isAlphanumeric(@intCast(cp));
    if (xenoglyph.properties.core(cp).alphabetic) return true;
    const category = xenoglyph.properties.generalCategory(cp);
    return category.isMark() or category == .decimal_number or category == .connector_punctuation;
}

pub fn isSpaceOrTab(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// The character a text starts with: the bytes it takes, and whether it
/// reads as U+FFFD in place of them, as U+0000 does (§2.3) and an ill-formed
/// part of UTF-8.
pub const Character = struct { len: usize, replaced: bool };

/// The character `text`, which must not be empty, starts with.
pub fn character(text: []const u8) Character {
    const d = xenoglyph.utf8.decode(text);
    const ill_formed = d.code_point == xenoglyph.utf8.replacement and !std.mem.startsWith(u8, text, "\u{FFFD}");
    return .{ .len = d.len, .replaced = d.code_point == 0 or ill_formed };
}

/// What the code point `cp` of the text reads as: U+FFFD for U+0000.
fn readAs(cp: u21) u21 {
    return if (cp == 0) xenoglyph.utf8.replacement else cp;
}

/// The code point that ends just before `offset`; a line end for the
/// text's start (the flanking rules read the start as whitespace). U+0000
/// and an ill-formed sequence read as U+FFFD.
pub fn before(text: []const u8, offset: usize) u21 {
    if (offset == 0) return '\n';
    var start = offset - 1;
    // Back over at most three continuation bytes to a lead.
    var back: usize = 0;
    while (back < 3 and start > 0 and text[start] & 0xC0 == 0x80) : (back += 1) start -= 1;
    const d = xenoglyph.utf8.decode(text[start..offset]);
    return if (start + d.len == offset) readAs(d.code_point) else xenoglyph.utf8.replacement;
}

/// The code point that starts at `offset`, read as `before` reads it; a
/// line end past the text's end.
pub fn after(text: []const u8, offset: usize) u21 {
    if (offset >= text.len) return '\n';
    return readAs(xenoglyph.utf8.decode(text[offset..]).code_point);
}

const testing = std.testing;

test "CommonMark's character classes" {
    for ("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~") |c| try testing.expect(isAsciiPunctuation(c));
    for ("az09 \t") |c| try testing.expect(!isAsciiPunctuation(c));
    try testing.expect(isUnicodePunctuation(0x00A1)); // ¡ Po
    try testing.expect(isUnicodePunctuation(0x20AC)); // € Sc
    try testing.expect(isUnicodePunctuation(0x2014)); // — Pd
    try testing.expect(!isUnicodePunctuation(0x00E9)); // é Ll
    try testing.expect(isUnicodeWhitespace(0x00A0)); // no-break space, Zs
    try testing.expect(isUnicodeWhitespace(0x3000)); // ideographic space, Zs
    try testing.expect(!isUnicodeWhitespace(0x200B)); // zero width space, Cf
    try testing.expect(!isUnicodeWhitespace(0x2028)); // line separator, Zl
}

test "a word's characters" {
    for ("az_AZ09") |c| try testing.expect(isWord(c));
    for (" -.\n\x00") |c| try testing.expect(!isWord(c));
    for ([_]u21{ 0xE9, 0x4F60, 0x301, 0x0661, 0x203F, 0x2167 }) |cp| try testing.expect(isWord(cp)); // Ll, Lo, Mn, Nd, Pc, Nl
    for ([_]u21{ 0x2014, 0x1F680, 0xB2, 0xA0, 0xFFFD }) |cp| try testing.expect(!isWord(cp)); // Pd, So, No, Zs, So
}

test "the code points either side of an offset" {
    const text = "a\u{e9}\u{20ac}b";
    try testing.expectEqual('\n', before(text, 0));
    try testing.expectEqual('a', before(text, 1));
    try testing.expectEqual(0xE9, before(text, 3));
    try testing.expectEqual(0x20AC, before(text, 6));
    try testing.expectEqual(0x20AC, after(text, 3));
    try testing.expectEqual('\n', after(text, text.len));
    // A continuation byte with no lead reads as U+FFFD.
    try testing.expectEqual(xenoglyph.utf8.replacement, before("a\x80", 2));
    // So does U+0000.
    try testing.expectEqual(xenoglyph.utf8.replacement, before("a\x00", 2));
    try testing.expectEqual(xenoglyph.utf8.replacement, after("a\x00", 1));
}

test "the characters that read as U+FFFD, and the bytes each takes" {
    try testing.expectEqual(Character{ .len = 1, .replaced = false }, character("ab"));
    try testing.expectEqual(Character{ .len = 3, .replaced = false }, character("\u{20ac}b"));
    try testing.expectEqual(Character{ .len = 3, .replaced = false }, character("\u{FFFD}"));
    try testing.expectEqual(Character{ .len = 1, .replaced = true }, character("\x00a"));
    try testing.expectEqual(Character{ .len = 2, .replaced = true }, character("\xe2\x82a"));
}
