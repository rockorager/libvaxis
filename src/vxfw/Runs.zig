//! Splits text into runs of printable ASCII and the graphemes between them, so that `Text` and
//! `RichText` only segment the bytes around non-ASCII and control bytes.

const std = @import("std");

const vaxis = @import("../main.zig");

const Runs = @This();

text: []const u8,
/// The end of the last part
index: usize = 0,
/// Set while taking graphemes one at a time, from `graphemes_start`
graphemes: ?vaxis.unicode.GraphemeIterator = null,
graphemes_start: usize = 0,

pub const Part = struct {
    bytes: []const u8,
    /// `bytes` are printable ASCII, each a grapheme one cell wide. Otherwise `bytes` are one
    /// grapheme, which is never a single printable byte.
    run: bool,
};

pub fn next(self: *Runs) ?Part {
    const text = self.text;
    const start = self.index;
    if (start >= text.len) return null;
    if (self.graphemes) |*iter| {
        const bytes = iter.next().?.bytes(text[self.graphemes_start..]);
        self.index += bytes.len;
        // No later byte can join a single printable byte, so a run can follow it.
        const run = bytes.len == 1 and bytes[0] >= 0x20 and bytes[0] < 0x7f;
        if (run) self.graphemes = null;
        return .{ .bytes = bytes, .run = run };
    }

    var end = printableEnd(text, start);
    // The byte before a non-ASCII byte can start a longer grapheme.
    if (end < text.len and text[end] >= 0x80 and end > start) end -= 1;
    if (end > start) {
        self.index = end;
        return .{ .bytes = text[start..end], .run = true };
    }
    // A control byte before ASCII is a grapheme of its own, except CR LF.
    if (text[start] < 0x80 and (start + 1 == text.len or text[start + 1] < 0x80)) {
        const crlf = text[start] == '\r' and start + 1 < text.len and text[start + 1] == '\n';
        self.index += if (crlf) 2 else 1;
        return .{ .bytes = text[start..self.index], .run = false };
    }
    self.graphemes = vaxis.unicode.graphemeIterator(text[start..]);
    self.graphemes_start = start;
    return self.next();
}

/// The end of the run of printable ASCII, spaces included, that starts at `start`.
fn printableEnd(text: []const u8, start: usize) usize {
    const lanes = 16;
    const Chunk = @Vector(lanes, u8);
    var i = start;
    while (i + lanes <= text.len) : (i += lanes) {
        const chunk: Chunk = text[i..][0..lanes].*;
        const outside = (chunk < @as(Chunk, @splat(0x20))) | (chunk > @as(Chunk, @splat(0x7e)));
        const mask: u16 = @bitCast(outside);
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < text.len and text[i] >= 0x20 and text[i] < 0x7f) i += 1;
    return i;
}

/// Writes one row of a surface from left to right, so that each cell is written once. The
/// columns that get no cell take `base`.
pub const Row = struct {
    cells: []vaxis.Cell,
    base: vaxis.Cell,
    /// The columns before this one are written
    filled: usize = 0,

    /// `col` must not be before the column of the last write. Columns past the row are dropped.
    pub fn write(self: *Row, col: usize, cell: vaxis.Cell) void {
        if (col >= self.cells.len) return;
        if (col > self.filled) @memset(self.cells[self.filled..col], self.base);
        self.cells[col] = cell;
        self.filled = col + 1;
    }

    pub fn finish(self: *Row) void {
        @memset(self.cells[self.filled..], self.base);
    }
};

test Runs {
    // The parts are the graphemes of the whole text, with printable ASCII ones joined into runs.
    const pieces = [_][]const u8{
        "a",         "bc",        "0123456789abcdef", " ",        "\t",      "\r", "\n",
        "\x01",      "\x7f",
        "é",
        "\u{301}",   "\u{20e3}",  "\u{fe0f}",         "\u{200d}", "\u{600}",
        "中",
        "👩",
        "\u{1f3fd}", "\u{1f1fa}", "\xff",             "\xcc",
        "क",
        "\u{94d}",
    };
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    for (0..2000) |_| {
        text.clearRetainingCapacity();
        for (0..random.intRangeAtMost(usize, 0, 16)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            try text.appendSlice(std.testing.allocator, piece);
        }
        var runs: Runs = .{ .text = text.items };
        var graphemes = vaxis.unicode.graphemeIterator(text.items);
        var index: usize = 0;
        while (runs.next()) |part| {
            var i: usize = 0;
            while (i < part.bytes.len) {
                const grapheme = graphemes.next().?;
                try std.testing.expectEqual(index + i, grapheme.start);
                try std.testing.expectEqual(if (part.run) 1 else part.bytes.len, grapheme.len);
                i += grapheme.len;
            }
            index += part.bytes.len;
        }
        try std.testing.expectEqual(null, graphemes.next());
    }
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
