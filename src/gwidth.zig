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

fn wideWidth(str: []const u8, method: Method) usize {
    // Each printable ASCII byte is its own grapheme, one column wide, under every method.
    for (str) |byte| {
        if (byte < 0x20 or byte >= 0x7f) break;
    } else return str.len;

    switch (method) {
        .unicode => {
            var total: usize = 0;
            var grapheme_iter = uucode.grapheme.utf8Iterator(str);

            while (grapheme_iter.nextGrapheme()) |g| {
                const grapheme_bytes = str[g.start..g.end];

                // Calculate grapheme width
                var g_iter = uucode.utf8.Iterator.init(grapheme_bytes);
                var width: i16 = 0;
                var has_emoji_vs: bool = false;
                var has_text_vs: bool = false;
                var has_emoji_presentation: bool = false;
                var ri_count: u8 = 0;

                while (g_iter.next()) |cp| {
                    // Check for emoji variation selector (U+FE0F)
                    if (cp == 0xfe0f) {
                        has_emoji_vs = true;
                        continue;
                    }

                    // Check for text variation selector (U+FE0E)
                    if (cp == 0xfe0e) {
                        has_text_vs = true;
                        continue;
                    }

                    // Check if this codepoint has emoji presentation
                    if (uucode.get(.is_emoji_presentation, cp)) {
                        has_emoji_presentation = true;
                    }

                    // Count regional indicators (for flag emojis)
                    if (cp >= 0x1F1E6 and cp <= 0x1F1FF) {
                        ri_count += 1;
                    }

                    const eaw = uucode.get(.east_asian_width, cp);
                    const w = eawToWidth(cp, eaw);
                    // Take max of non-zero widths
                    if (w > 0 and w > width) width = w;
                }

                // Handle variation selectors and emoji presentation
                if (has_text_vs) {
                    // Text presentation explicit - keep width as-is (usually 1)
                    width = @max(1, width);
                } else if (has_emoji_vs or has_emoji_presentation or ri_count == 2) {
                    // Emoji presentation or flag pair - force width 2
                    width = @max(2, width);
                }

                total +|= @intCast(@max(0, width));
            }

            return total;
        },
        .wcwidth => {
            var total: usize = 0;
            var iter = uucode.utf8.Iterator.init(str);
            while (iter.next()) |cp| {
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
        },
        .no_zwj => {
            var iter = std.mem.splitSequence(u8, str, "\u{200D}");
            var result: usize = 0;
            while (iter.next()) |s| {
                result +|= wideWidth(s, .unicode);
            }
            return result;
        },
    }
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
    std.testing.refAllDecls(@This());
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
