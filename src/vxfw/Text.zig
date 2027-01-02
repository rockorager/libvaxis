const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const Runs = @import("Runs.zig");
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
    const width: usize = container_size.width;
    @memset(surface.buffer[width * lines.items.len ..], base);

    var cell: vaxis.Cell = .{ .style = self.style };
    for (lines.items, 0..) |line, index| {
        var row: Runs.Row = .{ .cells = surface.buffer[index * width ..][0..width], .base = base };
        defer row.finish();
        var runs: Runs = .{ .text = line.bytes };
        if (self.softwrap) {
            var col: u16 = switch (self.text_align) {
                .left => 0,
                .center => (container_size.width -| line.width) / 2,
                .right => container_size.width -| line.width,
            };
            while (runs.next()) |part| {
                if (part.run) {
                    for (0..part.bytes.len) |i| {
                        cell.char = .{ .grapheme = part.bytes[i..][0..1], .width = 1 };
                        row.write(col, cell);
                        col += 1;
                    }
                } else if (std.mem.eql(u8, part.bytes, "\t")) {
                    cell.char = .{ .grapheme = " ", .width = 1 };
                    for (0..8) |i| row.write(col + i, cell);
                    col += 8;
                } else {
                    cell.char = .{ .grapheme = part.bytes, .width = @intCast(ctx.stringWidth(part.bytes)) };
                    row.write(col, cell);
                    col += cell.char.width;
                }
            }
        } else {
            // \t is default 1 wide. We add 7x the count of tab characters to get the full width
            const line_width = line.width + 7 * std.mem.count(u8, line.bytes, "\t");
            const resolved_line_width: u16 = @intCast(@min(container_size.width, line_width));
            var col: u16 = switch (self.text_align) {
                .left => 0,
                .center => (container_size.width - resolved_line_width) / 2,
                .right => container_size.width - resolved_line_width,
            };
            while (runs.next()) |part| {
                var i: usize = 0;
                while (i < part.bytes.len and col < container_size.width) {
                    const grapheme = if (part.run) part.bytes[i..][0..1] else part.bytes;
                    i += grapheme.len;
                    const grapheme_width: u8 = if (part.run) 1 else @intCast(ctx.stringWidth(grapheme));

                    if (col + grapheme_width >= container_size.width and
                        line_width > container_size.width and
                        self.overflow == .ellipsis)
                    {
                        cell.char = .{ .grapheme = "…", .width = 1 };
                        row.write(col, cell);
                        col = container_size.width;
                    } else {
                        cell.char = .{ .grapheme = grapheme, .width = grapheme_width };
                        row.write(col, cell);
                        col += grapheme_width;
                    }
                }
                if (col >= container_size.width) break;
            }
        }
    }
    return surface;
}

/// The size `draw` returns. It wraps all the text as `draw` does, but keeps no lines and builds
/// no surface.
pub fn measure(self: *const Text, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    if (ctx.max.width != null and ctx.max.width.? == 0) return ctx.min;
    var iter: SoftwrapIterator = .init(self.text, ctx);
    var rows: u16 = 0;
    var widest: u16 = ctx.min.width;
    while (!ctx.max.outsideHeight(rows)) {
        const line = self.nextLine(&iter) orelse break;
        rows += 1;
        widest = @max(widest, line.width);
    }
    return self.sizeFor(ctx, rows, widest);
}

/// The next row of the text, wrapped or not.
fn nextLine(self: Text, iter: *SoftwrapIterator) ?SoftwrapIterator.Line {
    if (self.softwrap) return iter.next();
    const bytes = iter.hard_iter.next() orelse return null;
    return .{ .width = @truncate(iter.ctx.stringWidth(bytes)), .bytes = bytes };
}

fn sizeFor(self: Text, ctx: vxfw.DrawContext, rows: u16, widest: u16) vxfw.Size {
    return .{
        .width = switch (self.width_basis) {
            .longest_line => if (ctx.max.width) |max| @min(max, widest) else widest,
            .parent => ctx.max.width orelse widest,
        },
        .height = @max(rows, ctx.min.height),
    };
}

const Layout = struct {
    items: []const SoftwrapIterator.Line,
    size: vxfw.Size,
};

/// Wraps the text into the lines that fit the constraints, and finds the size of the widest one.
fn layout(self: Text, ctx: vxfw.DrawContext) Allocator.Error!Layout {
    var lines: std.ArrayList(SoftwrapIterator.Line) = .empty;
    var widest: u16 = ctx.min.width;
    var iter: SoftwrapIterator = .init(self.text, ctx);
    while (!ctx.max.outsideHeight(@intCast(lines.items.len))) {
        const line = self.nextLine(&iter) orelse break;
        try lines.append(ctx.arena, line);
        widest = @max(widest, line.width);
    }
    return .{ .items = lines.items, .size = self.sizeFor(ctx, @intCast(lines.items.len), widest) };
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
                    const trimmed_width = if (trimmed.len == word.len)
                        next_width
                    else
                        self.ctx.stringWidth(trimmed);
                    if (trimmed_width > max) {
                        // Won't fit on line by itself, so fit as much on this line as we can
                        var runs: Runs = .{ .text = word };
                        while (runs.next()) |part| {
                            var i: usize = 0;
                            while (i < part.bytes.len) {
                                const len = if (part.run) 1 else part.bytes.len;
                                const w = if (part.run) 1 else self.ctx.stringWidth(part.bytes);
                                if (cur_width + w > max and self.index > start) {
                                    const end = self.index;
                                    return .{ .width = cur_width, .bytes = self.line[start..end] };
                                }
                                cur_width += @intCast(w);
                                self.index += len;
                                i += len;
                            }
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

/// Text with every case that `draw` treats on its own, long enough to cross a vector chunk.
const parity_text = "plain ascii words that go past sixteen bytes, naïve e\u{301} 1\u{fe0f}\u{20e3}\t" ++
    "中文 👩\u{200d}🚀 a\u{200b} \u{301}x\r\nbad \xff\xcc\x81 utf8 \xcc\r\n\n  indented   end   \rz\u{200b}";

test "draw and measure match painting one grapheme at a time" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    defer vxfw.DrawContext.init(.unicode);

    const style: vaxis.Style = .{ .fg = .{ .index = 3 }, .bold = true };
    const base: vaxis.Cell = .{ .style = .{ .fg = style.fg } };
    for ([_]vaxis.gwidth.Method{ .unicode, .wcwidth, .no_zwj }) |method| {
        vxfw.DrawContext.init(method);
        for ([_]?u16{ 1, 2, 3, 7, 12, 40, 200, null }) |max_width| {
            const ctx: vxfw.DrawContext = .{
                .arena = arena.allocator(),
                .min = .{},
                .max = .{ .width = max_width, .height = null },
                .now = .zero,
                .cell_size = .{ .width = 10, .height = 20 },
            };
            for ([_]bool{ true, false }) |softwrap| {
                for ([_]@FieldType(Text, "text_align"){ .left, .center, .right }) |text_align| {
                    for ([_]@FieldType(Text, "overflow"){ .ellipsis, .clip }) |overflow| {
                        const text: Text = .{
                            .text = parity_text,
                            .style = style,
                            .softwrap = softwrap,
                            .text_align = text_align,
                            .overflow = overflow,
                        };
                        const surface = try text.draw(ctx);
                        try std.testing.expectEqual(surface.size, try text.measure(ctx));

                        const want = try vxfw.Surface.createBuffer(arena.allocator(), surface.size);
                        @memset(want, base);
                        var painted = surface;
                        painted.buffer = want;
                        try paintByGrapheme(text, ctx, painted);
                        try std.testing.expectEqualDeep(want, surface.buffer);
                    }
                }
            }
        }
    }
}

/// Paints the rows of `text` with `writeCell`, over a surface that holds the base style.
fn paintByGrapheme(text: Text, ctx: vxfw.DrawContext, surface: vxfw.Surface) Allocator.Error!void {
    const width = surface.size.width;
    var iter: SoftwrapIterator = .init(text.text, ctx);
    var row: u16 = 0;
    while (text.nextLine(&iter)) |line| : (row += 1) {
        const tabs = std.mem.count(u8, line.bytes, "\t");
        const line_width = line.width + if (text.softwrap) 0 else 7 * tabs;
        const shown: u16 = @intCast(@min(width, line_width));
        var col: u16 = switch (text.text_align) {
            .left => 0,
            .center => (width -| shown) / 2,
            .right => width -| shown,
        };
        var graphemes = ctx.graphemeIterator(line.bytes);
        while (graphemes.next()) |grapheme| {
            var bytes = grapheme.bytes(line.bytes);
            if (!text.softwrap and col >= width) break;
            if (text.softwrap and std.mem.eql(u8, bytes, "\t")) {
                for (0..8) |_| {
                    surface.writeCell(col, row, .{ .style = text.style });
                    col += 1;
                }
                continue;
            }
            var cell_width: u8 = @intCast(ctx.stringWidth(bytes));
            const ellipsis = !text.softwrap and text.overflow == .ellipsis and
                col + cell_width >= width and line_width > width;
            if (ellipsis) {
                bytes = "…";
                cell_width = 1;
            }
            surface.writeCell(col, row, .{
                .char = .{ .grapheme = bytes, .width = cell_width },
                .style = text.style,
            });
            if (ellipsis) break;
            col += cell_width;
        }
    }
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
