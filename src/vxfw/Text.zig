const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const Text = @This();

text: []const u8,
style: vaxis.Style = .{},
text_align: enum { left, center, right } = .left,
softwrap: bool = true,
overflow: enum { ellipsis, clip } = .ellipsis,
/// `parent` takes the maximum width, or the longest line's width when there is no maximum.
width_basis: enum { parent, longest_line } = .longest_line,

pub fn widget(self: *const Text) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
        .measureFn = typeErasedMeasureFn,
    };
}

fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    const self: *const Text = @ptrCast(@alignCast(ptr));
    return self.measure(ctx);
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const Text = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

pub fn draw(self: *const Text, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    if (ctx.max.width != null and ctx.max.width.? == 0) {
        return .{
            .size = ctx.min,
            .widget = self.widget(),
            .buffer = &.{},
            .children = &.{},
        };
    }
    const lines = try self.layout(ctx);
    const container_size = lines.size;

    const surface: vxfw.Surface = .{
        .size = container_size,
        .widget = self.widget(),
        .buffer = try ctx.arena.alloc(vaxis.Cell, @as(usize, container_size.width) * container_size.height),
        .children = &.{},
    };
    const base_style: vaxis.Style = .{
        .fg = self.style.fg,
        .bg = self.style.bg,
        .reverse = self.style.reverse,
    };
    const base: vaxis.Cell = .{ .style = base_style };
    @memset(surface.buffer[@as(usize, container_size.width) * lines.items.len ..], base);

    for (lines.items, 0..) |line, index| {
        const row: u16 = @intCast(index);
        @memset(surface.buffer[index * container_size.width ..][0..container_size.width], base);
        if (self.softwrap) {
            var col: u16 = switch (self.text_align) {
                .left => 0,
                .center => (container_size.width -| line.width) / 2,
                .right => container_size.width -| line.width,
            };
            if (printable(line.bytes)) {
                for (0..line.bytes.len) |i| {
                    surface.writeCell(col, row, .{
                        .char = .{ .grapheme = line.bytes[i..][0..1], .width = 1 },
                        .style = self.style,
                    });
                    col += 1;
                }
                continue;
            }
            var char_iter = ctx.graphemeIterator(line.bytes);
            while (char_iter.next()) |char| {
                const grapheme = char.bytes(line.bytes);
                if (std.mem.eql(u8, grapheme, "\t")) {
                    for (0..8) |i| {
                        surface.writeCell(@intCast(col + i), row, .{
                            .char = .{ .grapheme = " ", .width = 1 },
                            .style = self.style,
                        });
                    }
                    col += 8;
                    continue;
                }
                const grapheme_width: u8 = @intCast(ctx.stringWidth(grapheme));
                surface.writeCell(col, row, .{
                    .char = .{ .grapheme = grapheme, .width = grapheme_width },
                    .style = self.style,
                });
                col += grapheme_width;
            }
        } else {
            // \t is default 1 wide. We add 7x the count of tab characters to get the full width
            const line_width = ctx.stringWidth(line.bytes) + 7 * std.mem.count(u8, line.bytes, "\t");
            const resolved_line_width = @min(container_size.width, line_width);
            var col: u16 = switch (self.text_align) {
                .left => 0,
                .center => (container_size.width - resolved_line_width) / 2,
                .right => container_size.width - resolved_line_width,
            };
            var char_iter = ctx.graphemeIterator(line.bytes);
            while (char_iter.next()) |char| {
                if (col >= container_size.width) break;
                const grapheme = char.bytes(line.bytes);
                const grapheme_width: u8 = @intCast(ctx.stringWidth(grapheme));

                if (col + grapheme_width >= container_size.width and
                    line_width > container_size.width and
                    self.overflow == .ellipsis)
                {
                    surface.writeCell(col, row, .{
                        .char = .{ .grapheme = "…", .width = 1 },
                        .style = self.style,
                    });
                    col = container_size.width;
                } else {
                    surface.writeCell(col, row, .{
                        .char = .{ .grapheme = grapheme, .width = grapheme_width },
                        .style = self.style,
                    });
                    col += @intCast(grapheme_width);
                }
            }
        }
    }
    return surface;
}

/// The size `draw` returns. It wraps all the text as `draw` does, but builds no surface.
pub fn measure(self: *const Text, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    if (ctx.max.width != null and ctx.max.width.? == 0) return ctx.min;
    return (try self.layout(ctx)).size;
}

fn printable(bytes: []const u8) bool {
    for (bytes) |byte| if (byte < 0x20 or byte >= 0x7f) return false;
    return true;
}

const Layout = struct {
    items: []const SoftwrapIterator.Line,
    size: vxfw.Size,
};

/// Wraps the text into the lines that fit the constraints, and finds the size of the widest one.
fn layout(self: Text, ctx: vxfw.DrawContext) Allocator.Error!Layout {
    var lines: std.ArrayList(SoftwrapIterator.Line) = .empty;
    var max_width: u16 = ctx.min.width;
    if (self.softwrap) {
        var iter: SoftwrapIterator = .init(self.text, ctx);
        while (!ctx.max.outsideHeight(@intCast(lines.items.len))) {
            const line = iter.next() orelse break;
            try lines.append(ctx.arena, line);
            max_width = @max(max_width, line.width);
        }
    } else {
        var line_iter: LineIterator = .{ .buf = self.text };
        while (!ctx.max.outsideHeight(@intCast(lines.items.len))) {
            const line = line_iter.next() orelse break;
            const line_width: u16 = @truncate(ctx.stringWidth(line));
            try lines.append(ctx.arena, .{ .width = line_width, .bytes = line });
            const resolved_line_width = if (ctx.max.width) |max|
                @min(max, line_width)
            else
                line_width;
            max_width = @max(max_width, resolved_line_width);
        }
    }
    const result_width = switch (self.width_basis) {
        .longest_line => blk: {
            if (ctx.max.width) |max|
                break :blk @min(max, max_width)
            else
                break :blk max_width;
        },
        .parent => ctx.max.width orelse max_width,
    };
    const rows: u16 = @intCast(lines.items.len);
    return .{ .items = lines.items, .size = .{ .width = result_width, .height = @max(rows, ctx.min.height) } };
}

/// Iterates a slice of bytes by linebreaks. Lines are split by '\r', '\n', or '\r\n'
pub const LineIterator = struct {
    buf: []const u8,
    index: usize = 0,

    fn next(self: *LineIterator) ?[]const u8 {
        if (self.index >= self.buf.len) return null;

        const start = self.index;
        const end = std.mem.findAnyPos(u8, self.buf, self.index, "\r\n") orelse {
            self.index = self.buf.len;
            return self.buf[start..];
        };

        self.index = end;
        self.consumeCr();
        self.consumeLf();
        return self.buf[start..end];
    }

    // consumes a \n byte
    fn consumeLf(self: *LineIterator) void {
        if (self.index >= self.buf.len) return;
        if (self.buf[self.index] == '\n') self.index += 1;
    }

    // consumes a \r byte
    fn consumeCr(self: *LineIterator) void {
        if (self.index >= self.buf.len) return;
        if (self.buf[self.index] == '\r') self.index += 1;
    }
};

pub const SoftwrapIterator = struct {
    ctx: vxfw.DrawContext,
    line: []const u8 = "",
    index: usize = 0,
    hard_iter: LineIterator,

    pub const Line = struct {
        width: u16,
        bytes: []const u8,
    };

    const soft_breaks = " \t";

    fn init(buf: []const u8, ctx: vxfw.DrawContext) SoftwrapIterator {
        return .{
            .ctx = ctx,
            .hard_iter = .{ .buf = buf },
        };
    }

    fn next(self: *SoftwrapIterator) ?Line {
        // Advance the hard iterator
        if (self.index == self.line.len) {
            self.line = self.hard_iter.next() orelse return null;
            self.line = std.mem.trimEnd(u8, self.line, " \t");
            self.index = 0;
        }

        const start = self.index;
        var cur_width: u16 = 0;
        while (self.index < self.line.len) {
            const idx = self.nextWrap();
            const word = self.line[self.index..idx];
            const next_width = self.ctx.stringWidth(word);

            if (self.ctx.max.width) |max| {
                if (cur_width + next_width > max) {
                    // Trim the word to see if it can fit on a line by itself
                    const trimmed = std.mem.trimStart(u8, word, soft_breaks);
                    const trimmed_width = self.ctx.stringWidth(trimmed);
                    if (trimmed_width > max) {
                        // Won't fit on line by itself, so fit as much on this line as we can
                        var iter = self.ctx.graphemeIterator(word);
                        while (iter.next()) |item| {
                            const grapheme = item.bytes(word);
                            const w = self.ctx.stringWidth(grapheme);
                            if (cur_width + w > max and self.index > start) {
                                const end = self.index;
                                return .{ .width = cur_width, .bytes = self.line[start..end] };
                            }
                            cur_width += @intCast(w);
                            self.index += grapheme.len;
                        }
                    }
                    // We are softwrapping, advance index to the start of the next word
                    const end = self.index;
                    self.index = std.mem.findNonePos(u8, self.line, self.index, soft_breaks) orelse self.line.len;
                    return .{ .width = cur_width, .bytes = self.line[start..end] };
                }
            }

            self.index = idx;
            cur_width += @intCast(next_width);
        }
        return .{ .width = cur_width, .bytes = self.line[start..] };
    }

    /// Determines the index of the end of the next word
    fn nextWrap(self: *SoftwrapIterator) usize {
        // Find the first linear whitespace char
        const start_pos = std.mem.findNonePos(u8, self.line, self.index, soft_breaks) orelse
            return self.line.len;
        if (std.mem.findAnyPos(u8, self.line, start_pos, soft_breaks)) |idx| {
            return idx;
        }
        return self.line.len;
    }

    // consumes a \n byte
    fn consumeLf(self: *SoftwrapIterator) void {
        if (self.index >= self.buf.len) return;
        if (self.buf[self.index] == '\n') self.index += 1;
    }

    // consumes a \r byte
    fn consumeCr(self: *SoftwrapIterator) void {
        if (self.index >= self.buf.len) return;
        if (self.buf[self.index] == '\r') self.index += 1;
    }
};

test "SoftwrapIterator: LF breaks" {
    vxfw.DrawContext.init(.unicode);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const ctx: vxfw.DrawContext = .{
        .min = .{ .width = 0, .height = 0 },
        .max = .{ .width = 20, .height = 10 },
        .arena = arena.allocator(),
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var iter: SoftwrapIterator = .init("Hello, \n world", ctx);
    const first = iter.next();
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("Hello,", first.?.bytes);
    try std.testing.expectEqual(6, first.?.width);

    const second = iter.next();
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings(" world", second.?.bytes);
    try std.testing.expectEqual(6, second.?.width);

    const end = iter.next();
    try std.testing.expect(end == null);
}

test "SoftwrapIterator: soft breaks that fit" {
    vxfw.DrawContext.init(.unicode);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const ctx: vxfw.DrawContext = .{
        .min = .{ .width = 0, .height = 0 },
        .max = .{ .width = 6, .height = 10 },
        .arena = arena.allocator(),
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var iter: SoftwrapIterator = .init("Hello, \nworld", ctx);
    const first = iter.next();
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("Hello,", first.?.bytes);
    try std.testing.expectEqual(6, first.?.width);

    const second = iter.next();
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings("world", second.?.bytes);
    try std.testing.expectEqual(5, second.?.width);

    const end = iter.next();
    try std.testing.expect(end == null);
}

test "SoftwrapIterator: a word that fills the width" {
    vxfw.DrawContext.init(.unicode);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const ctx: vxfw.DrawContext = .{
        .min = .{ .width = 0, .height = 0 },
        .max = .{ .width = 2, .height = 10 },
        .arena = arena.allocator(),
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var iter: SoftwrapIterator = .init("ab cd", ctx);
    try std.testing.expectEqualStrings("ab", iter.next().?.bytes);
    try std.testing.expectEqualStrings("cd", iter.next().?.bytes);
    try std.testing.expect(iter.next() == null);

    var tabs: SoftwrapIterator = .init("x\t\t\ta", ctx.withConstraints(ctx.min, .{ .width = 1, .height = 10 }));
    try std.testing.expectEqualStrings("x", tabs.next().?.bytes);
    try std.testing.expectEqualStrings("a", tabs.next().?.bytes);
    try std.testing.expect(tabs.next() == null);
}

test "SoftwrapIterator: soft breaks that are longer than width" {
    vxfw.DrawContext.init(.unicode);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const ctx: vxfw.DrawContext = .{
        .min = .{ .width = 0, .height = 0 },
        .max = .{ .width = 6, .height = 10 },
        .arena = arena.allocator(),
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var iter: SoftwrapIterator = .init("very-long-word \nworld", ctx);
    const first = iter.next();
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("very-l", first.?.bytes);
    try std.testing.expectEqual(6, first.?.width);

    const second = iter.next();
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings("ong-wo", second.?.bytes);
    try std.testing.expectEqual(6, second.?.width);

    const third = iter.next();
    try std.testing.expect(third != null);
    try std.testing.expectEqualStrings("rd", third.?.bytes);
    try std.testing.expectEqual(2, third.?.width);

    const fourth = iter.next();
    try std.testing.expect(fourth != null);
    try std.testing.expectEqualStrings("world", fourth.?.bytes);
    try std.testing.expectEqual(5, fourth.?.width);

    const end = iter.next();
    try std.testing.expect(end == null);
}

test "SoftwrapIterator: soft breaks with leading spaces" {
    vxfw.DrawContext.init(.unicode);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const ctx: vxfw.DrawContext = .{
        .min = .{ .width = 0, .height = 0 },
        .max = .{ .width = 6, .height = 10 },
        .arena = arena.allocator(),
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var iter: SoftwrapIterator = .init("Hello,        \n world", ctx);
    const first = iter.next();
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("Hello,", first.?.bytes);
    try std.testing.expectEqual(6, first.?.width);

    const second = iter.next();
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings(" world", second.?.bytes);
    try std.testing.expectEqual(6, second.?.width);

    const end = iter.next();
    try std.testing.expect(end == null);
}

test "LineIterator: LF breaks" {
    const input = "Hello, \n world";
    var iter: LineIterator = .{ .buf = input };
    const first = iter.next();
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("Hello, ", first.?);

    const second = iter.next();
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings(" world", second.?);

    const end = iter.next();
    try std.testing.expect(end == null);
}

test "LineIterator: CR breaks" {
    const input = "Hello, \r world";
    var iter: LineIterator = .{ .buf = input };
    const first = iter.next();
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("Hello, ", first.?);

    const second = iter.next();
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings(" world", second.?);

    const end = iter.next();
    try std.testing.expect(end == null);
}

test "LineIterator: CRLF breaks" {
    const input = "Hello, \r\n world";
    var iter: LineIterator = .{ .buf = input };
    const first = iter.next();
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("Hello, ", first.?);

    const second = iter.next();
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings(" world", second.?);

    const end = iter.next();
    try std.testing.expect(end == null);
}

test "LineIterator: CRLF breaks with empty line" {
    const input = "Hello, \r\n\r\n world";
    var iter: LineIterator = .{ .buf = input };
    const first = iter.next();
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("Hello, ", first.?);

    const second = iter.next();
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings("", second.?);

    const third = iter.next();
    try std.testing.expect(third != null);
    try std.testing.expectEqualStrings(" world", third.?);

    const end = iter.next();
    try std.testing.expect(end == null);
}

test "draw writes every cell" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = 6, .height = 4 },
        .max = .{ .width = 6, .height = 6 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const style: vaxis.Style = .{ .fg = .{ .index = 3 }, .bold = true };
    const text: Text = .{ .text = "ab cd\nné\n", .style = style, .text_align = .right };
    const surface = try text.draw(ctx);
    try std.testing.expectEqual(vxfw.Size{ .width = 6, .height = 4 }, surface.size);
    const rows = [_][]const u8{ "_ab cd", "____né", "______", "______" };
    for (rows, 0..) |want, row| {
        var col: u16 = 0;
        var iter = vaxis.unicode.graphemeIterator(want);
        while (iter.next()) |grapheme| : (col += 1) {
            const bytes = grapheme.bytes(want);
            const expected: vaxis.Cell = if (std.mem.eql(u8, bytes, "_"))
                .{ .style = .{ .fg = style.fg } }
            else
                .{ .char = .{ .grapheme = bytes, .width = 1 }, .style = style };
            try std.testing.expectEqualDeep(expected, surface.readCell(col, @intCast(row)));
        }
    }
}

test Text {
    var text: Text = .{ .text = "Hello, world" };
    const text_widget = text.widget();

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    // Center expands to the max size. It must therefore have non-null max width and max height.
    // These values are asserted in draw
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 7, .height = 2 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    {
        // Text softwraps by default
        const surface = try text_widget.draw(ctx);
        try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 6, .height = 2 }), surface.size);
    }

    {
        text.softwrap = false;
        text.overflow = .ellipsis;
        const surface = try text_widget.draw(ctx);
        try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 7, .height = 1 }), surface.size);
        // The last character will be an ellipsis
        try std.testing.expectEqualStrings("…", surface.buffer[surface.buffer.len - 1].char.grapheme);
    }
}

test "a grapheme wider than the width takes a row" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    for ([_]@FieldType(Text, "text_align"){ .left, .center, .right }) |text_align| {
        const text: Text = .{ .text = "a👍b", .text_align = text_align };
        const surface = try text.draw(.{
            .arena = arena.allocator(),
            .min = .{},
            .max = .{ .width = 1, .height = null },
            .now = .zero,
            .cell_size = .{ .width = 10, .height = 20 },
        });
        try std.testing.expectEqual(vxfw.Size{ .width = 1, .height = 3 }, surface.size);
        try std.testing.expectEqualStrings("a", surface.readCell(0, 0).char.grapheme);
        try std.testing.expectEqualStrings("👍", surface.readCell(0, 1).char.grapheme);
        try std.testing.expectEqualStrings("b", surface.readCell(0, 2).char.grapheme);
    }
}

test "measure matches the size of the drawn surface" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    for ([_]bool{ true, false }) |softwrap| {
        for ([_]@FieldType(Text, "width_basis"){ .longest_line, .parent }) |basis| {
            for ([_]?u16{ 1, 2, 3, 7, 12, 40, null }) |width| {
                for ([_]?u16{ 1, 4, null }) |height| {
                    const text: Text = .{
                        .text = "Hello,\tnaïve café 👍🏼 a fairly long word\r\nanother line\n\nx",
                        .softwrap = softwrap,
                        .width_basis = basis,
                    };
                    const ctx: vxfw.DrawContext = .{
                        .arena = arena.allocator(),
                        .min = .{ .width = 0, .height = 2 },
                        .max = .{ .width = width, .height = height },
                        .now = .zero,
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
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const text: Text = .{ .text = "abc\nde", .width_basis = .parent };
    const surface = try text.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = null, .height = null },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqual(vxfw.Size{ .width = 3, .height = 2 }, surface.size);
}

test "CR, LF and CRLF each end a line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const Case = struct { text: []const u8, rows: []const []const u8 };
    const cases = [_]Case{
        .{ .text = "ab\rcd", .rows = &.{ "ab", "cd" } },
        .{ .text = "\rab", .rows = &.{ "", "ab" } },
        .{ .text = "ab\r\ncd", .rows = &.{ "ab", "cd" } },
        .{ .text = "\r\nab", .rows = &.{ "", "ab" } },
        .{ .text = "ab\n\ncd\r\r", .rows = &.{ "ab", "", "cd", "" } },
    };
    for (cases) |case| {
        for ([_]bool{ true, false }) |softwrap| {
            const text: Text = .{ .text = case.text, .softwrap = softwrap, .width_basis = .parent };
            const surface = try text.draw(.{
                .arena = arena.allocator(),
                .min = .{},
                .max = .{ .width = 4, .height = null },
                .now = .zero,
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
