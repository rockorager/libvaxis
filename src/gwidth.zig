const std = @import("std");
const testing = std.testing;
const unicode = std.unicode;

const uucode = @import("uucode");

/// the method to use when calculating the width of a grapheme
pub const Method = enum {
    unicode,
    wcwidth,
    no_zwj,
};

/// Return the longest whole-grapheme prefix that fits on one line and its
/// width in cells. The slice borrows from text. See ClipIterator for the
/// handling of zero-width graphemes, line breaks and invalid UTF-8.
pub fn truncate(text: []const u8, limit: usize, method: Method) ClipIterator.Item {
    var iter: ClipIterator = .init(text, limit, method);
    var end: usize = 0;
    while (iter.next()) |part| end += part.text.len;
    return .{ .text = text[0..end], .width = limit - iter.remaining };
}

/// Traverses the longest single-line prefix that fits in a cell budget.
/// Zero-width graphemes are included, even when the budget is exhausted.
/// Invalid UTF-8 follows the same replacement and byte-consumption rules as
/// the Unicode grapheme iterator; returned slices borrow the original bytes.
/// A cluster containing a raw CR or LF is excluded, even in malformed input.
pub const ClipIterator = struct {
    text: []const u8,
    method: Method,
    remaining: usize,
    inner: uucode.grapheme.Iterator(uucode.utf8.Iterator),
    stopped: bool = false,

    pub const Item = struct { text: []const u8, width: usize };

    pub fn init(text: []const u8, limit: usize, method: Method) ClipIterator {
        return .{ .text = text, .method = method, .remaining = limit, .inner = uucode.grapheme.utf8Iterator(text) };
    }

    pub fn next(self: *ClipIterator) ?Item {
        if (self.stopped) return null;
        const cluster = self.inner.nextGrapheme() orelse return null;
        const text = self.text[cluster.start..cluster.end];
        if (std.mem.findAny(u8, text, "\r\n") != null) {
            self.stopped = true;
            return null;
        }
        const width = wideWidth(text, self.method);
        if (width > self.remaining) {
            self.stopped = true;
            return null;
        }
        self.remaining -= width;
        return .{ .text = text, .width = width };
    }
};

/// Calculate width from east asian width property and Unicode properties
fn eawToWidth(cp: u21, eaw: uucode.types.EastAsianWidth) i16 {
    // Based on wcwidth implementation
    // Control characters
    if (cp == 0) return 0;
    if (cp < 32 or (cp >= 0x7f and cp < 0xa0)) return -1;

    // Use general category for comprehensive zero-width detection
    const gc = uucode.get(.general_category, cp);
    switch (gc) {
        .mark_nonspacing, .mark_enclosing => return 0,
        else => {},
    }

    // Additional zero-width characters not covered by general category
    if (cp == 0x00ad) return 0; // soft hyphen
    if (cp == 0x200b) return 0; // zero-width space
    if (cp == 0x200c) return 0; // zero-width non-joiner
    if (cp == 0x200d) return 0; // zero-width joiner
    if (cp == 0x2060) return 0; // word joiner
    if (cp == 0x034f) return 0; // combining grapheme joiner
    if (cp == 0xfeff) return 0; // zero-width no-break space (BOM)
    if (cp >= 0x180b and cp <= 0x180d) return 0; // Mongolian variation selectors
    if (cp >= 0xfe00 and cp <= 0xfe0f) return 0; // variation selectors
    if (cp >= 0xe0100 and cp <= 0xe01ef) return 0; // Plane-14 variation selectors

    // East Asian Width: fullwidth or wide = 2
    // ambiguous, halfwidth, narrow, or neutral = 1
    // Ambiguous is 1 in every locale, as glibc's wcwidth also gives it. A
    // terminal can be configured to draw ambiguous characters two columns
    // wide, but nothing in the environment reports that setting.
    return switch (eaw) {
        .fullwidth, .wide => 2,
        else => 1,
    };
}

/// returns the width of the provided string, as measured by the method chosen
pub fn gwidth(str: []const u8, method: Method) u16 {
    return @intCast(@min(wideWidth(str, method), std.math.maxInt(u16)));
}

inline fn isPrintableAscii(byte: u8) bool {
    return byte >= 0x20 and byte <= 0x7e;
}

/// Returns the length of the leading run of printable ASCII bytes.
inline fn printableAsciiPrefix(str: []const u8) usize {
    if (str.len == 0 or !isPrintableAscii(str[0])) return 0;
    const lanes = 16;
    const Chunk = @Vector(lanes, u8);
    var i: usize = 0;
    while (i + lanes <= str.len) : (i += lanes) {
        const chunk: Chunk = str[i..][0..lanes].*;
        const outside = (chunk < @as(Chunk, @splat(0x20))) | (chunk > @as(Chunk, @splat(0x7e)));
        const mask: u16 = @bitCast(outside);
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < str.len and isPrintableAscii(str[i])) : (i += 1) {}
    return i;
}

fn wideWidth(str: []const u8, method: Method) usize {
    // Printable ASCII is one column per byte under every method.
    if (str.len == 1 and str[0] < 0x80) return @intFromBool(isPrintableAscii(str[0]));
    if (printableAsciiPrefix(str) == str.len) return str.len;

    return switch (method) {
        .unicode => unicodeWidth(str),
        .wcwidth => wcwidthWidth(str),
        .no_zwj => noZwjWidth(str),
    };
}

fn unicodeWidth(str: []const u8) usize {
    var total: usize = 0;
    var pos: usize = 0;
    var grapheme_iter = uucode.grapheme.utf8Iterator(str);
    var iter_base: usize = 0;
    var iter_stale = false;

    while (pos < str.len) {
        const byte = str[pos];
        if (isPrintableAscii(byte)) {
            const run = printableAsciiPrefix(str[pos..]);
            // A printable ASCII byte immediately followed by a non-ASCII byte
            // may join that character into one grapheme, so leave it to uucode.
            const leaves_cluster = pos + run < str.len and str[pos + run] >= 0x80;
            const safe = run - @intFromBool(leaves_cluster);
            if (safe > 0) {
                total +|= safe;
                pos += safe;
                iter_stale = true;
                continue;
            }
        } else if (byte < 0x80) {
            // ASCII controls, DEL, and friends are always zero width.
            pos += 1;
            iter_stale = true;
            continue;
        }

        // Consume one grapheme cluster, decoding each code point once through
        // nextCodePoint instead of decoding the cluster again afterwards.
        if (iter_stale) {
            grapheme_iter = uucode.grapheme.utf8Iterator(str[pos..]);
            iter_base = pos;
            iter_stale = false;
        }
        var width: i16 = 0;
        var has_emoji_vs = false;
        var has_text_vs = false;
        var has_emoji_presentation = false;
        var ri_count: u8 = 0;
        while (grapheme_iter.nextCodePoint()) |result| {
            const cp = result.code_point;
            if (cp == 0xfe0f) {
                has_emoji_vs = true;
            } else if (cp == 0xfe0e) {
                has_text_vs = true;
            } else {
                if (uucode.get(.is_emoji_presentation, cp)) has_emoji_presentation = true;
                if (cp >= 0x1F1E6 and cp <= 0x1F1FF) ri_count += 1;
                const eaw = uucode.get(.east_asian_width, cp);
                const w = eawToWidth(cp, eaw);
                if (w > 0 and w > width) width = w;
            }
            if (result.is_break) break;
        }
        pos = iter_base + grapheme_iter.i;

        if (has_text_vs) {
            width = @max(1, width);
        } else if (has_emoji_vs or has_emoji_presentation or ri_count == 2) {
            width = @max(2, width);
        }
        total +|= @intCast(@max(0, width));
    }

    return total;
}

fn wcwidthWidth(str: []const u8) usize {
    var total: usize = 0;
    var iter = uucode.utf8.Iterator.init(str);
    while (iter.i < str.len) {
        const byte = str[iter.i];
        if (byte < 0x80) {
            if (isPrintableAscii(byte)) {
                const run = printableAsciiPrefix(str[iter.i..]);
                total +|= run;
                iter.i += run;
            } else {
                // ASCII controls and DEL are zero width.
                iter.i += 1;
            }
            continue;
        }

        const cp = iter.next() orelse break;
        const w: i16 = switch (cp) {
            // undo an override in zg for emoji skintone selectors
            0x1f3fb...0x1f3ff => 2,
            else => blk: {
                const eaw = uucode.get(.east_asian_width, cp);
                break :blk eawToWidth(cp, eaw);
            },
        };
        total +|= @intCast(@max(0, w));
    }
    return total;
}

fn noZwjWidth(str: []const u8) usize {
    if (std.mem.find(u8, str, "\u{200D}") == null) return unicodeWidth(str);
    var iter = std.mem.splitSequence(u8, str, "\u{200D}");
    var result: usize = 0;
    while (iter.next()) |s| {
        result +|= wideWidth(s, .unicode);
    }
    return result;
}

test "gwidth: a" {
    try testing.expectEqual(1, gwidth("a", .unicode));
    try testing.expectEqual(1, gwidth("a", .wcwidth));
    try testing.expectEqual(1, gwidth("a", .no_zwj));
}

test "gwidth: emoji with ZWJ" {
    try testing.expectEqual(2, gwidth("👩‍🚀", .unicode));
    try testing.expectEqual(4, gwidth("👩‍🚀", .wcwidth));
    try testing.expectEqual(4, gwidth("👩‍🚀", .no_zwj));
}

test "gwidth: emoji with VS16 selector" {
    try testing.expectEqual(2, gwidth("\xE2\x9D\xA4\xEF\xB8\x8F", .unicode));
    try testing.expectEqual(1, gwidth("\xE2\x9D\xA4\xEF\xB8\x8F", .wcwidth));
    try testing.expectEqual(2, gwidth("\xE2\x9D\xA4\xEF\xB8\x8F", .no_zwj));
}

test "gwidth: emoji with skin tone selector" {
    try testing.expectEqual(2, gwidth("👋🏿", .unicode));
    try testing.expectEqual(4, gwidth("👋🏿", .wcwidth));
    try testing.expectEqual(2, gwidth("👋🏿", .no_zwj));
}

test "gwidth: zero-width space" {
    try testing.expectEqual(0, gwidth("\u{200B}", .unicode));
    try testing.expectEqual(0, gwidth("\u{200B}", .wcwidth));
}

test "gwidth: zero-width non-joiner" {
    try testing.expectEqual(0, gwidth("\u{200C}", .unicode));
    try testing.expectEqual(0, gwidth("\u{200C}", .wcwidth));
}

test "gwidth: combining marks" {
    // Hebrew combining mark
    try testing.expectEqual(0, gwidth("\u{05B0}", .unicode));
    // Devanagari combining mark
    try testing.expectEqual(0, gwidth("\u{093C}", .unicode));
}

test "gwidth: flag emoji (regional indicators)" {
    // US flag 🇺🇸
    try testing.expectEqual(2, gwidth("🇺🇸", .unicode));
    // UK flag 🇬🇧
    try testing.expectEqual(2, gwidth("🇬🇧", .unicode));
}

test "gwidth: text variation selector" {
    // U+2764 (heavy black heart) + U+FE0E (text variation selector)
    // Should be width 1 with text presentation
    try testing.expectEqual(1, gwidth("❤︎", .unicode));
}

test "gwidth: keycap sequence" {
    // Digit 1 + U+FE0F + U+20E3 (combining enclosing keycap)
    // Should be width 2
    try testing.expectEqual(2, gwidth("1️⃣", .unicode));
}

test "gwidth: base letter with combining mark" {
    // 'a' + combining acute accent (NFD form)
    // Should be width 1 (combining mark is zero-width)
    try testing.expectEqual(1, gwidth("á", .unicode));
}

test "gwidth: printable ASCII" {
    for ([_]Method{ .unicode, .wcwidth, .no_zwj }) |method| {
        try testing.expectEqual(0, gwidth("", method));
        try testing.expectEqual(11, gwidth("hello world", method));
        try testing.expectEqual(2, gwidth("a\tb", method));
        try testing.expectEqual(2, gwidth("a\x7fb", method));
    }
}

test "gwidth: long strings saturate without wrapping" {
    const ascii = try testing.allocator.alloc(u8, 65_537);
    defer testing.allocator.free(ascii);
    @memset(ascii, 'a');
    for ([_]Method{ .unicode, .wcwidth, .no_zwj }) |method| {
        try testing.expectEqual(@as(u16, 65_534), gwidth(ascii[0..65_534], method));
        try testing.expectEqual(@as(u16, 65_535), gwidth(ascii[0..65_535], method));
        try testing.expectEqual(@as(u16, 65_535), gwidth(ascii, method));
    }
    const joined = try testing.allocator.alloc(u8, 4 * 65_536);
    defer testing.allocator.free(joined);
    for (0..65_536) |i| @memcpy(joined[i * 4 ..][0..4], "a\u{200D}");
    try testing.expectEqual(@as(u16, 65_535), gwidth(joined, .no_zwj));
}

test {
    testing.refAllDecls(@This());
}

test "truncate and ClipIterator preserve whole graphemes and stop at a line end" {
    for ([_]Method{ .unicode, .wcwidth, .no_zwj }) |method| {
        const cases = [_]struct { text: []const u8, limit: usize, want: []const u8 }{
            .{ .text = "", .limit = 0, .want = "" },
            .{ .text = "abc", .limit = 0, .want = "" },
            .{ .text = "abc", .limit = 10, .want = "abc" },
            .{ .text = "a界b", .limit = 2, .want = "a" },
            .{ .text = "a界b", .limit = 3, .want = "a界" },
            .{ .text = "\u{200b}a", .limit = 0, .want = "\u{200b}" },
            .{ .text = "a\u{200b}b", .limit = 1, .want = "a\u{200b}" },
            .{ .text = "a\r\nb", .limit = 20, .want = "a" },
            .{ .text = "a\nb", .limit = 20, .want = "a" },
            .{ .text = "a\xc2\nb", .limit = 20, .want = "a" },
            .{ .text = "a\xc2", .limit = 2, .want = "a\xc2" },
            .{ .text = "\xff\xcc\x81x", .limit = 1, .want = "\xff\xcc\x81" },
        };
        for (cases) |case| {
            var iter: ClipIterator = .init(case.text, case.limit, method);
            var len: usize = 0;
            var cells: usize = 0;
            while (iter.next()) |part| {
                len += part.text.len;
                cells += part.width;
            }
            const clipped = truncate(case.text, case.limit, method);
            try testing.expectEqualStrings(case.want, clipped.text);
            try testing.expectEqualStrings(clipped.text, case.text[0..len]);
            try testing.expectEqual(cells, clipped.width);
            if (len != 0) try testing.expect(clipped.text.ptr == case.text.ptr);
            try testing.expect(cells <= case.limit);
            try testing.expectEqual(@as(?ClipIterator.Item, null), iter.next());
        }
        const emoji = "👩‍🚀";
        const width = gwidth(emoji, method);
        try testing.expectEqualStrings("", truncate(emoji ++ "x", width - 1, method).text);
        const clipped = truncate(emoji ++ "x", width, method);
        try testing.expectEqualStrings(emoji, clipped.text);
        try testing.expectEqual(@as(usize, width), clipped.width);
        var too_small: ClipIterator = .init(emoji ++ "x", width - 1, method);
        try testing.expectEqual(@as(?ClipIterator.Item, null), too_small.next());
        var exact: ClipIterator = .init(emoji ++ "x", width, method);
        const item = exact.next().?;
        try testing.expectEqualStrings(emoji, item.text);
        try testing.expectEqual(@as(usize, width), item.width);
        try testing.expectEqual(@as(?ClipIterator.Item, null), exact.next());
    }
}

test "truncate and ClipIterator count a single cluster beyond the public width saturation" {
    const repeat = 32_768;
    const piece = "👩‍";
    const text = try testing.allocator.alloc(u8, repeat * piece.len + "👩".len);
    defer testing.allocator.free(text);
    for (0..repeat) |i| @memcpy(text[i * piece.len ..][0..piece.len], piece);
    @memcpy(text[repeat * piece.len ..], "👩");
    for ([_]Method{ .wcwidth, .no_zwj }) |method| {
        try testing.expectEqualStrings("", truncate(text, 65_535, method).text);
        try testing.expectEqual(@as(usize, 65_538), truncate(text, 65_538, method).width);
        var short: ClipIterator = .init(text, 65_535, method);
        try testing.expectEqual(@as(?ClipIterator.Item, null), short.next());
        var exact: ClipIterator = .init(text, 65_538, method);
        try testing.expectEqual(@as(usize, 65_538), exact.next().?.width);
        try testing.expectEqual(@as(?ClipIterator.Item, null), exact.next());
        try testing.expectEqual(@as(u16, 65_535), gwidth(text, method));
    }
}

const WidthCase = struct { text: []const u8, unicode: u16, wcwidth: u16, no_zwj: u16 };

fn widthCase(text: []const u8, unicode_width: u16, wcwidth_width: u16, no_zwj_width: u16) WidthCase {
    return .{ .text = text, .unicode = unicode_width, .wcwidth = wcwidth_width, .no_zwj = no_zwj_width };
}

test "gwidth: expected widths across cluster types" {
    const cases = [_]WidthCase{
        // ASCII, controls and DEL
        widthCase("", 0, 0, 0),
        widthCase("a", 1, 1, 1),
        widthCase("hello world", 11, 11, 11),
        widthCase("a b\tc", 4, 4, 4),
        widthCase("\x00\x01\x1f", 0, 0, 0),
        widthCase("\t", 0, 0, 0),
        widthCase("\x7f", 0, 0, 0),
        widthCase("a\x7fb", 2, 2, 2),
        widthCase("a\x00b", 2, 2, 2),
        // CR and LF
        widthCase("\r", 0, 0, 0),
        widthCase("\n", 0, 0, 0),
        widthCase("\r\n", 0, 0, 0),
        widthCase("a\r\nb", 2, 2, 2),
        widthCase("a\rb", 2, 2, 2),
        // Soft hyphen and zero-width characters
        widthCase("\u{00AD}", 0, 0, 0),
        widthCase("a\u{00AD}b", 2, 2, 2),
        widthCase("\u{200B}", 0, 0, 0),
        widthCase("\u{200C}", 0, 0, 0),
        // Combining marks
        widthCase("e\u{0301}", 1, 1, 1),
        widthCase("a\u{0301}\u{0302}b", 2, 2, 2),
        widthCase("a\u{0903}b", 2, 3, 2),
        // Prepend
        widthCase("\u{0600}a", 1, 2, 1),
        widthCase("\u{0600}ab", 2, 3, 2),
        widthCase("x\u{0600}abc", 4, 5, 4),
        widthCase("\u{0600}\r\n", 1, 1, 1),
        // ZWJ
        widthCase("\u{200D}", 0, 0, 0),
        widthCase("a\u{200D}", 1, 1, 1),
        widthCase("\u{200D}a", 1, 1, 1),
        widthCase("a\u{200D}\u{200D}b", 2, 2, 2),
        widthCase("👩‍🚀", 2, 4, 4),
        widthCase("a👩‍🚀b", 4, 6, 6),
        // Skin tones
        widthCase("🏿", 2, 2, 2),
        widthCase("👋🏿", 2, 4, 2),
        widthCase("👩🏽‍🚀", 2, 6, 4),
        // Keycaps and variation selectors
        widthCase("1️⃣", 2, 1, 2),
        widthCase("#️⃣", 2, 1, 2),
        widthCase("❤️", 2, 1, 2),
        widthCase("❤︎", 1, 1, 1),
        // Flags
        widthCase("🇺🇸", 2, 2, 2),
        widthCase("🇦🇧🇨", 4, 3, 4),
        widthCase("a🇺🇸b", 4, 4, 4),
        // Wide and mixed text
        widthCase("abc界def", 8, 8, 8),
        widthCase("naïve", 5, 5, 5),
        // Invalid UTF-8
        widthCase("\xff", 1, 1, 1),
        widthCase("\xff\u{0301}", 1, 1, 1),
        widthCase("ab\xff\xcc\x81", 3, 3, 3),
        widthCase("\xc2", 1, 1, 1),
        widthCase("a\xc2\nb", 3, 3, 3),
        widthCase("\x80abc", 4, 4, 4),
        widthCase("a\x80b", 3, 3, 3),
        widthCase("a\xe2\x80b", 2, 2, 2),
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {any}\n", .{case.text});
        try testing.expectEqual(case.unicode, gwidth(case.text, .unicode));
        try testing.expectEqual(case.wcwidth, gwidth(case.text, .wcwidth));
        try testing.expectEqual(case.no_zwj, gwidth(case.text, .no_zwj));
    }
}

test "gwidth: ASCII runs around vector boundaries" {
    const lengths = [_]usize{ 0, 1, 15, 16, 17, 31, 32, 33 };
    var buf: [128]u8 = undefined;
    for (lengths) |len| {
        errdefer std.debug.print("length: {d}\n", .{len});
        for ([_]Method{ .unicode, .wcwidth, .no_zwj }) |method| {
            @memset(&buf, 'a');
            try testing.expectEqual(len, gwidth(buf[0..len], method));

            // Non-ASCII, control, and combining mark after an ASCII run
            @memcpy(buf[len..][0.."é".len], "é");
            try testing.expectEqual(len * 2 + 1, gwidth(buf[0 .. len * 2 + "é".len], method));

            @memset(&buf, 'a');
            buf[len] = '\t';
            try testing.expectEqual(len * 2, gwidth(buf[0 .. len * 2 + 1], method));

            @memset(&buf, 'a');
            @memcpy(buf[len + 1 ..][0.."\u{0301}".len], "\u{0301}");
            try testing.expectEqual(len + 1, gwidth(buf[0 .. len + 1 + "\u{0301}".len], method));
        }
    }
}
