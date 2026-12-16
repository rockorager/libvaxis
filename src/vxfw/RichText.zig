const std = @import("std");
const vaxis = @import("../main.zig");

const vxfw = @import("vxfw.zig");

const Allocator = std.mem.Allocator;

const RichText = @This();

pub const TextSpan = vaxis.Segment;

text: []const TextSpan,
text_align: enum { left, center, right } = .left,
base_style: vaxis.Style = .{},
softwrap: bool = true,
overflow: enum { ellipsis, clip } = .ellipsis,
/// `parent` takes the maximum width, or the longest line's width when there is no maximum.
width_basis: enum { parent, longest_line } = .longest_line,

pub fn widget(self: *const RichText) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
        .measureFn = typeErasedMeasureFn,
    };
}

fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    const self: *const RichText = @ptrCast(@alignCast(ptr));
    return self.measure(ctx);
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const RichText = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

/// The size `draw` returns. It wraps all the text as `draw` does, but builds no surface.
pub fn measure(self: *const RichText, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    if (ctx.max.width != null and ctx.max.width.? == 0) return ctx.min;
    var iter = try SoftwrapIterator.init(self.text, ctx);
    defer iter.deinit();
    return (try self.layout(ctx, &iter)).size;
}

const Layout = struct {
    items: []const SoftwrapIterator.Line,
    size: vxfw.Size,
};

/// Wraps the text into the lines that fit the constraints, and finds the size of the surface.
fn layout(self: *const RichText, ctx: vxfw.DrawContext, iter: *SoftwrapIterator) Allocator.Error!Layout {
    var lines: std.ArrayList(SoftwrapIterator.Line) = .empty;
    var max_line_width: u16 = ctx.min.width;
    while (!ctx.max.outsideHeight(@intCast(lines.items.len))) {
        const line: SoftwrapIterator.Line = if (self.softwrap)
            iter.next() orelse break
        else line: {
            const cells = iter.nextHardBreak() orelse break;
            var w: u16 = 0;
            for (cells) |unit| w +|= unit.width;
            break :line .{ .width = w, .cells = cells };
        };
        try lines.append(ctx.arena, line);
        max_line_width = @max(max_line_width, line.width);
    }
    return .{
        .items = lines.items,
        .size = .{
            .width = switch (self.width_basis) {
                .longest_line => if (ctx.max.width) |max| @min(max, max_line_width) else max_line_width,
                .parent => ctx.max.width orelse max_line_width,
            },
            .height = @max(@as(u16, @intCast(lines.items.len)), ctx.min.height),
        },
    };
}

pub fn draw(self: *const RichText, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    if (ctx.max.width != null and ctx.max.width.? == 0) {
        return .{
            .size = ctx.min,
            .widget = self.widget(),
            .buffer = &.{},
            .children = &.{},
        };
    }
    var iter = try SoftwrapIterator.init(self.text, ctx);
    const lines = try self.layout(ctx, &iter);
    const container_size = lines.size;

    const surface: vxfw.Surface = .{
        .size = container_size,
        .widget = self.widget(),
        .buffer = try ctx.arena.alloc(vaxis.Cell, @as(usize, container_size.width) * container_size.height),
        .children = &.{},
    };
    const base: vaxis.Cell = .{ .style = self.base_style };
    @memset(surface.buffer[@as(usize, container_size.width) * lines.items.len ..], base);

    for (lines.items, 0..) |line, i| {
        const row: u16 = @intCast(i);
        @memset(surface.buffer[i * container_size.width ..][0..container_size.width], base);
        var col: u16 = switch (self.text_align) {
            .left => 0,
            .center => (container_size.width -| line.width) / 2,
            .right => container_size.width -| line.width,
        };
        for (line.cells) |unit| {
            const cell = iter.cell(unit);
            if (!self.softwrap and
                col + cell.char.width >= container_size.width and
                line.width > container_size.width and
                self.overflow == .ellipsis)
            {
                surface.writeCell(col, row, .{
                    .char = .{ .grapheme = "…", .width = 1 },
                    .style = cell.style,
                });
                break;
            }
            surface.writeCell(col, row, cell);
            col += cell.char.width;
        }
    }
    return surface;
}

pub const SoftwrapIterator = struct {
    arena: std.heap.ArenaAllocator,
    ctx: vxfw.DrawContext,
    spans: []const TextSpan,
    text: []const Unit,
    line: []const Unit,
    index: usize = 0,
    // Index of the hard iterator
    hard_index: usize = 0,

    /// One unit of laid-out text: a grapheme of a span, one of the eight spaces of a tab, or a
    /// zero-width CR or LF.
    pub const Unit = struct {
        start: u32,
        span: u32,
        /// Zero for a space from an expanded tab.
        len: u32,
        width: u8,
        kind: enum(u8) { other, blank, cr, lf },
    };

    pub const Line = struct {
        width: u16,
        cells: []const Unit,
    };

    fn init(spans: []const TextSpan, ctx: vxfw.DrawContext) Allocator.Error!SoftwrapIterator {
        // Estimate the number of cells we need
        var len: usize = 0;
        for (spans) |span| {
            len += span.text.len;
        }
        var arena = std.heap.ArenaAllocator.init(ctx.arena);
        const alloc = arena.allocator();
        var list: std.ArrayList(Unit) = try .initCapacity(alloc, len);

        for (spans, 0..) |span, span_index| {
            if (ascii(span.text)) {
                try appendAscii(&list, alloc, span.text, @intCast(span_index), ctx);
                continue;
            }
            var iter = ctx.graphemeIterator(span.text);
            while (iter.next()) |grapheme| {
                const char = grapheme.bytes(span.text);
                const unit: Unit = .{
                    .start = @intCast(grapheme.start),
                    .span = @intCast(span_index),
                    .len = @intCast(char.len),
                    .width = 1,
                    .kind = .other,
                };
                if (char.len == 1) switch (char[0]) {
                    '\t' => {
                        try list.appendNTimes(alloc, .{
                            .start = unit.start,
                            .span = unit.span,
                            .len = 0,
                            .width = 1,
                            .kind = .blank,
                        }, 8);
                        continue;
                    },
                    ' ' => {
                        try list.append(alloc, .{ .start = unit.start, .span = unit.span, .len = 1, .width = 1, .kind = .blank });
                        continue;
                    },
                    '\r' => {
                        try list.append(alloc, .{ .start = unit.start, .span = unit.span, .len = 1, .width = 0, .kind = .cr });
                        continue;
                    },
                    '\n' => {
                        try list.append(alloc, .{ .start = unit.start, .span = unit.span, .len = 1, .width = 0, .kind = .lf });
                        continue;
                    },
                    else => if (char[0] >= 0x20 and char[0] < 0x7f) {
                        try list.append(alloc, unit);
                        continue;
                    },
                };
                if (std.mem.eql(u8, char, "\r\n")) {
                    try list.append(alloc, .{ .start = unit.start, .span = unit.span, .len = 2, .width = 0, .kind = .lf });
                    continue;
                }
                var wide = unit;
                wide.width = @intCast(ctx.stringWidth(char));
                try list.append(alloc, wide);
            }
        }
        return .{
            .arena = arena,
            .ctx = ctx,
            .spans = spans,
            .text = list.items,
            .line = &.{},
        };
    }

    fn ascii(bytes: []const u8) bool {
        for (bytes) |byte| if (byte >= 0x80) return false;
        return true;
    }

    /// Appends the units of ASCII text, where each byte is a grapheme except CR LF.
    fn appendAscii(
        list: *std.ArrayList(Unit),
        alloc: Allocator,
        text: []const u8,
        span: u32,
        ctx: vxfw.DrawContext,
    ) Allocator.Error!void {
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const start: u32 = @intCast(i);
            switch (text[i]) {
                0x20 => try list.append(alloc, .{ .start = start, .span = span, .len = 1, .width = 1, .kind = .blank }),
                0x21...0x7e => try list.append(alloc, .{ .start = start, .span = span, .len = 1, .width = 1, .kind = .other }),
                '\t' => try list.appendNTimes(alloc, .{ .start = start, .span = span, .len = 0, .width = 1, .kind = .blank }, 8),
                '\n' => try list.append(alloc, .{ .start = start, .span = span, .len = 1, .width = 0, .kind = .lf }),
                '\r' => if (i + 1 < text.len and text[i + 1] == '\n') {
                    try list.append(alloc, .{ .start = start, .span = span, .len = 2, .width = 0, .kind = .lf });
                    i += 1;
                } else {
                    try list.append(alloc, .{ .start = start, .span = span, .len = 1, .width = 0, .kind = .cr });
                },
                else => try list.append(alloc, .{
                    .start = start,
                    .span = span,
                    .len = 1,
                    .width = @intCast(ctx.stringWidth(text[i..][0..1])),
                    .kind = .other,
                }),
            }
        }
    }

    fn deinit(self: *SoftwrapIterator) void {
        self.arena.deinit();
    }

    fn cell(self: *const SoftwrapIterator, unit: Unit) vaxis.Cell {
        const span = self.spans[unit.span];
        return .{
            .char = .{
                .grapheme = if (unit.len == 0) " " else span.text[unit.start..][0..unit.len],
                .width = unit.width,
            },
            .style = span.style,
            .link = span.link,
        };
    }

    fn nextHardBreak(self: *SoftwrapIterator) ?[]const Unit {
        if (self.hard_index >= self.text.len) return null;
        const start = self.hard_index;
        while (self.hard_index < self.text.len) : (self.hard_index += 1) {
            const kind = self.text[self.hard_index].kind;
            if (kind != .cr and kind != .lf) continue;
            const end = self.hard_index;
            self.hard_index += 1;
            // A CR and LF in separate spans end one line, as a CRLF grapheme does.
            if (kind == .cr and self.hard_index < self.text.len and self.text[self.hard_index].kind == .lf) {
                self.hard_index += 1;
            }
            return self.text[start..end];
        }
        return self.text[start..];
    }

    fn trimWSPRight(text: []const Unit) []const Unit {
        var i: usize = text.len;
        while (i > 0 and text[i - 1].kind == .blank) i -= 1;
        return text[0..i];
    }

    fn trimWSPLeft(text: []const Unit) []const Unit {
        var i: usize = 0;
        while (i < text.len and text[i].kind == .blank) i += 1;
        return text[i..];
    }

    fn next(self: *SoftwrapIterator) ?Line {
        // Advance the hard iterator
        if (self.index == self.line.len) {
            self.line = self.nextHardBreak() orelse return null;
            // trim linear whitespace
            self.line = trimWSPRight(self.line);
            self.index = 0;
        }

        const max_width = self.ctx.max.width orelse {
            var width: u16 = 0;
            for (self.line) |unit| {
                width += unit.width;
            }
            self.index = self.line.len;
            return .{
                .width = width,
                .cells = self.line,
            };
        };

        const start = self.index;
        var cur_width: u16 = 0;
        while (self.index < self.line.len) {
            // Find the width from current position to next word break
            const idx = self.nextWrap();
            const word = self.line[self.index..idx];
            const next_width = blk: {
                var w: usize = 0;
                for (word) |unit| {
                    w += unit.width;
                }
                break :blk w;
            };

            if (cur_width + next_width > max_width) {
                // Trim the word to see if it can fit on a line by itself
                const trimmed = trimWSPLeft(word);
                // New width is the previous width minus the number of cells we trimmed because we
                // are only trimming cells that would have been 1 wide (' ' and '\t' both measure as
                // 1 wide)
                const trimmed_width = next_width -| (word.len - trimmed.len);
                if (trimmed_width > max_width) {
                    // Won't fit on line by itself, so fit as much on this line as we can
                    for (word) |unit| {
                        if (cur_width + unit.width > max_width and self.index > start) {
                            const end = self.index;
                            return .{ .width = cur_width, .cells = self.line[start..end] };
                        }
                        cur_width += unit.width;
                        self.index += 1;
                    }
                }
                const end = self.index;
                // We are softwrapping, advance index to the start of the next word. This is equal
                // to the difference in our word length and trimmed word length
                self.index += (word.len - trimmed.len);
                return .{ .width = cur_width, .cells = self.line[start..end] };
            }

            self.index = idx;
            cur_width += @intCast(next_width);
        }
        return .{ .width = cur_width, .cells = self.line[start..] };
    }

    fn nextWrap(self: *SoftwrapIterator) usize {
        var i: usize = self.index;
        while (i < self.line.len and self.line[i].kind == .blank) i += 1;
        while (i < self.line.len and self.line[i].kind != .blank) i += 1;
        return i;
    }
};

test RichText {
    var rich_text: RichText = .{
        .text = &.{
            .{ .text = "Hello, " },
            .{ .text = "World", .style = .{ .bold = true } },
        },
    };

    const rich_widget = rich_text.widget();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    vxfw.DrawContext.init(.unicode);

    // Center expands to the max size. It must therefore have non-null max width and max height.
    // These values are asserted in draw
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 7, .height = 2 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    {
        // RichText softwraps by default
        const surface = try rich_widget.draw(ctx);
        try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 6, .height = 2 }), surface.size);
    }

    {
        rich_text.softwrap = false;
        rich_text.overflow = .ellipsis;
        const surface = try rich_widget.draw(ctx);
        try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 7, .height = 1 }), surface.size);
        // The last character will be an ellipsis
        try std.testing.expectEqualStrings("…", surface.buffer[surface.buffer.len - 1].char.grapheme);
    }
}

test "long word wrapping" {
    var rich_text: RichText = .{
        .text = &.{
            .{ .text = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
        },
    };

    const rich_widget = rich_text.widget();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    vxfw.DrawContext.init(.unicode);

    const len = rich_text.text[0].text.len;
    const width: u16 = 8;

    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = width, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try rich_widget.draw(ctx);
    // Height should be length / width
    try std.testing.expectEqual(len / width, surface.size.height);
}

test "a grapheme longer than 65535 bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    var bytes: std.ArrayList(u8) = .empty;
    try bytes.append(arena.allocator(), 'e');
    for (0..33000) |_| try bytes.appendSlice(arena.allocator(), "\u{301}");
    const text: RichText = .{ .text = &.{.{ .text = bytes.items }} };
    const surface = try text.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 4, .height = 2 },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqualStrings(bytes.items, surface.buffer[0].char.grapheme);
}

test "a grapheme wider than the width takes a row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    for ([_]@FieldType(RichText, "text_align"){ .left, .center, .right }) |text_align| {
        const text: RichText = .{ .text = &.{.{ .text = "a👍b" }}, .text_align = text_align };
        const surface = try text.draw(.{
            .arena = arena.allocator(),
            .min = .{},
            .max = .{ .width = 1, .height = null },
            .cell_size = .{ .width = 10, .height = 20 },
        });
        try std.testing.expectEqual(vxfw.Size{ .width = 1, .height = 3 }, surface.size);
        try std.testing.expectEqualStrings("a", surface.readCell(0, 0).char.grapheme);
        try std.testing.expectEqualStrings("👍", surface.readCell(0, 1).char.grapheme);
        try std.testing.expectEqualStrings("b", surface.readCell(0, 2).char.grapheme);
    }
}

test "measure matches the size of the drawn surface" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const spans: []const TextSpan = &.{
        .{ .text = "Hello,\tnaïve café 👍🏼 " },
        .{ .text = "a fairly long styled word\r\nanother line\n\n", .style = .{ .bold = true } },
        .{ .text = "x" },
    };
    for ([_]bool{ true, false }) |softwrap| {
        for ([_]@FieldType(RichText, "width_basis"){ .longest_line, .parent }) |basis| {
            for ([_]?u16{ 1, 2, 3, 7, 12, 40, null }) |width| {
                for ([_]?u16{ 1, 4, null }) |height| {
                    const text: RichText = .{ .text = spans, .softwrap = softwrap, .width_basis = basis };
                    const ctx: vxfw.DrawContext = .{
                        .arena = arena.allocator(),
                        .min = .{ .width = 0, .height = 2 },
                        .max = .{ .width = width, .height = height },
                        .cell_size = .{ .width = 10, .height = 20 },
                    };
                    const surface = try text.draw(ctx);
                    try std.testing.expectEqual(surface.size, try text.measure(ctx));
                }
            }
        }
    }
}

test "width_basis parent without a max width takes the longest line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const text: RichText = .{ .text = &.{.{ .text = "abc\nde" }}, .width_basis = .parent };
    const surface = try text.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = null, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqual(vxfw.Size{ .width = 3, .height = 2 }, surface.size);
}

test "CR, LF and CRLF each end a line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const Case = struct { spans: []const TextSpan, rows: []const []const u8 };
    const cases = [_]Case{
        .{ .spans = &.{.{ .text = "ab\rcd" }}, .rows = &.{ "ab", "cd" } },
        .{ .spans = &.{.{ .text = "\rab" }}, .rows = &.{ "", "ab" } },
        .{ .spans = &.{.{ .text = "ab\r\ncd" }}, .rows = &.{ "ab", "cd" } },
        .{ .spans = &.{.{ .text = "\r\nab" }}, .rows = &.{ "", "ab" } },
        .{ .spans = &.{ .{ .text = "ab\r" }, .{ .text = "\ncd" } }, .rows = &.{ "ab", "cd" } },
        .{ .spans = &.{.{ .text = "ab\n\ncd\r\r" }}, .rows = &.{ "ab", "", "cd", "" } },
    };
    for (cases) |case| {
        for ([_]bool{ true, false }) |softwrap| {
            const text: RichText = .{ .text = case.spans, .softwrap = softwrap, .width_basis = .parent };
            const surface = try text.draw(.{
                .arena = arena.allocator(),
                .min = .{},
                .max = .{ .width = 4, .height = null },
                .cell_size = .{ .width = 10, .height = 20 },
            });
            try std.testing.expectEqual(case.rows.len, surface.size.height);
            for (case.rows, 0..) |row, r| {
                for (0..4) |col| {
                    const want = if (col < row.len) row[col..][0..1] else " ";
                    try std.testing.expectEqualStrings(want, surface.readCell(col, r).char.grapheme);
                }
            }
        }
    }
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}

test "graphemes after ASCII text keep their combining marks" {
    var rich_text: RichText = .{
        .text = &.{
            .{ .text = "ae\u{301}b\tc\nd👍🏽e" },
        },
        .softwrap = false,
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const surface = try rich_text.widget().draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 4 },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 12, .height = 2 }), surface.size);
    const first = [_][]const u8{ "a", "e\u{301}", "b", " ", " ", " ", " ", " ", " ", " ", " ", "c" };
    for (first, 0..) |grapheme, col| {
        try std.testing.expectEqualStrings(grapheme, surface.readCell(@intCast(col), 0).char.grapheme);
    }
    try std.testing.expectEqualStrings("d", surface.readCell(0, 1).char.grapheme);
    try std.testing.expectEqualStrings("👍🏽", surface.readCell(1, 1).char.grapheme);
    try std.testing.expectEqual(2, surface.readCell(1, 1).char.width);
    try std.testing.expectEqualStrings("e", surface.readCell(3, 1).char.grapheme);
}
