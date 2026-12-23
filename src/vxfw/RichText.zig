const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

pub const TextSpan = vaxis.Segment;

const RichText = @This();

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

/// The size `draw` returns. It wraps all the text as `draw` does, but builds no surface. Each
/// hard line becomes a list of widths and kinds, without the span and byte offsets that `draw`
/// needs.
pub fn measure(self: *const RichText, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    if (ctx.max.width != null and ctx.max.width.? == 0) return ctx.min;
    var count: LineCount = .{ .rich = self, .ctx = ctx, .widest = ctx.min.width };
    defer count.line.deinit(ctx.arena);
    defer count.printable.deinit(ctx.arena);
    spans: for (self.text) |span| {
        const text = span.text;
        var i: usize = 0;
        while (i < text.len) {
            const start = i;
            i = printableEnd(text, i);
            // The byte before a non-ASCII byte can start a longer grapheme.
            if (i < text.len and text[i] >= 0x80 and i > start) i -= 1;
            if (i > start) try count.addPrintable(text[start..i]);
            if (i == text.len) break;
            if (text[i] < 0x80 and (i + 1 == text.len or text[i + 1] < 0x80)) {
                const crlf = text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n';
                const control = i;
                i += if (crlf) 2 else 1;
                if (try count.add(text[control..i])) break :spans;
                continue;
            }
            // Take graphemes until one is a single printable byte, which no later byte can join.
            const rest = text[i..];
            var iter = ctx.graphemeIterator(rest);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(rest);
                i += bytes.len;
                if (try count.add(bytes)) break :spans;
                if (bytes.len == 1 and bytes[0] >= 0x20 and bytes[0] < 0x7f) break;
            }
        }
    } else if (count.pending) _ = try count.end();
    return .{
        .width = switch (self.width_basis) {
            .longest_line => if (ctx.max.width) |max| @min(max, count.widest) else count.widest,
            .parent => ctx.max.width orelse count.widest,
        },
        .height = @max(count.lines, ctx.min.height),
    };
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

/// Counts the rows and the widest row of text, a run of printable ASCII or a grapheme at a time.
const LineCount = struct {
    rich: *const RichText,
    ctx: vxfw.DrawContext,
    line: std.ArrayList(Extent) = .empty,
    /// Runs of printable ASCII after `line`, which become extents only when the line wraps.
    printable: std.ArrayList([]const u8) = .empty,
    lines: u16 = 0,
    widest: u16,
    /// The width of the current hard line.
    width: u32 = 0,
    pending: bool = false,
    after_cr: bool = false,

    /// Adds a grapheme. Returns true once the rows reach the maximum height.
    fn add(self: *LineCount, char: []const u8) Allocator.Error!bool {
        const kind: Kind = if (char.len == 1) switch (char[0]) {
            '\r' => .cr,
            '\n' => .lf,
            ' ', '\t' => .blank,
            else => .other,
        } else if (std.mem.eql(u8, char, "\r\n")) .lf else .other;
        switch (kind) {
            .cr, .lf => {
                // A CR ends a line together with an lf unit after it.
                if (kind == .lf and self.after_cr) {
                    self.after_cr = false;
                    return false;
                }
                self.after_cr = kind == .cr;
                return try self.end();
            },
            .blank => {
                try self.flush();
                const n: u8 = if (char[0] == '\t') 8 else 1;
                try self.line.appendNTimes(self.ctx.arena, .{ .width = 1, .kind = .blank }, n);
                self.width += n;
            },
            .other => {
                try self.flush();
                const width: u8 = if (char.len == 1 and char[0] >= 0x21 and char[0] < 0x7f)
                    1
                else
                    @intCast(self.ctx.stringWidth(char));
                try self.line.append(self.ctx.arena, .{ .width = width, .kind = .other });
                self.width += width;
            },
        }
        self.after_cr = false;
        self.pending = true;
        return false;
    }

    fn addPrintable(self: *LineCount, text: []const u8) Allocator.Error!void {
        try self.printable.append(self.ctx.arena, text);
        self.width += @intCast(text.len);
        self.after_cr = false;
        self.pending = true;
    }

    /// Turns the printable runs into extents.
    fn flush(self: *LineCount) Allocator.Error!void {
        for (self.printable.items) |text| {
            var i: usize = 0;
            while (i < text.len) {
                const start = i;
                const kind: Kind = if (text[i] == ' ') .blank else .other;
                while (i < text.len and (text[i] == ' ') == (kind == .blank)) i += 1;
                try self.line.appendNTimes(self.ctx.arena, .{ .width = 1, .kind = kind }, i - start);
            }
        }
        self.printable.clearRetainingCapacity();
    }

    /// The number of blanks at the end of the line, each one cell wide.
    fn trailingBlanks(self: *const LineCount) usize {
        var count: usize = 0;
        var index = self.printable.items.len;
        while (index > 0) {
            index -= 1;
            const text = self.printable.items[index];
            const kept = std.mem.trimEnd(u8, text, " ").len;
            count += text.len - kept;
            if (kept > 0) return count;
        }
        return count + self.line.items.len - trimRight(Extent, self.line.items).len;
    }

    /// Ends a hard line. Returns true once the rows reach the maximum height.
    fn end(self: *LineCount) Allocator.Error!bool {
        defer {
            self.line.clearRetainingCapacity();
            self.printable.clearRetainingCapacity();
            self.width = 0;
        }
        self.pending = false;
        const ctx = self.ctx;
        if (ctx.max.outsideHeight(self.lines)) return true;
        const softwrap = self.rich.softwrap;
        const width = if (softwrap) self.width - self.trailingBlanks() else self.width;
        if (!softwrap or ctx.max.width == null or width <= ctx.max.width.?) {
            self.lines += 1;
            self.widest = @max(self.widest, std.math.lossyCast(u16, width));
            return false;
        }
        try self.flush();
        return countLines(ctx, self.line.items, &self.lines, &self.widest);
    }
};

/// Counts the rows of one hard line as `layout` does. Returns true once the rows reach the
/// maximum height.
fn countLines(ctx: vxfw.DrawContext, hard: []const Extent, lines: *u16, widest: *u16) bool {
    const line = trimRight(Extent, hard);
    var index: usize = 0;
    while (true) {
        if (ctx.max.outsideHeight(lines.*)) return true;
        const wrapped = nextWrapped(Extent, line, &index, ctx.max.width);
        lines.* += 1;
        widest.* = @max(widest.*, wrapped.width);
        if (index == line.len) return false;
    }
}

const Kind = enum(u8) { other, blank, cr, lf };

/// The width and kind of a unit, which are all that wrapping reads.
const Extent = struct {
    width: u8,
    kind: Kind,
};

fn trimRight(comptime U: type, text: []const U) []const U {
    var i: usize = text.len;
    while (i > 0 and text[i - 1].kind == .blank) i -= 1;
    return text[0..i];
}

fn trimLeft(comptime U: type, text: []const U) []const U {
    var i: usize = 0;
    while (i < text.len and text[i].kind == .blank) i += 1;
    return text[i..];
}

/// The end of the word that starts at `index`, after any blanks before it.
fn wordEnd(comptime U: type, line: []const U, index: usize) usize {
    var i: usize = index;
    while (i < line.len and line[i].kind == .blank) i += 1;
    while (i < line.len and line[i].kind != .blank) i += 1;
    return i;
}

const Wrapped = struct {
    start: usize,
    end: usize,
    width: u16,
};

/// Finds the row that starts at `index.*` in a hard line, and moves `index.*` to the start of
/// the next row. A word that does not fit moves to the next row, and a word wider than
/// `max_width` breaks between units.
fn nextWrapped(comptime U: type, line: []const U, index: *usize, max_width: ?u16) Wrapped {
    const start = index.*;
    const max = max_width orelse {
        var width: u16 = 0;
        for (line[start..]) |unit| width += unit.width;
        index.* = line.len;
        return .{ .start = start, .end = line.len, .width = width };
    };
    var cur_width: u16 = 0;
    while (index.* < line.len) {
        const idx = wordEnd(U, line, index.*);
        const word = line[index.*..idx];
        var next_width: usize = 0;
        for (word) |unit| next_width += unit.width;

        if (cur_width + next_width > max) {
            const trimmed = trimLeft(U, word);
            // Only blanks are trimmed, and each blank is one cell wide.
            const trimmed_width = next_width -| (word.len - trimmed.len);
            if (trimmed_width > max) {
                for (word) |unit| {
                    if (cur_width + unit.width > max and index.* > start) {
                        return .{ .start = start, .end = index.*, .width = cur_width };
                    }
                    cur_width += unit.width;
                    index.* += 1;
                }
            }
            const end = index.*;
            index.* += word.len - trimmed.len;
            return .{ .start = start, .end = end, .width = cur_width };
        }

        index.* = idx;
        cur_width += @intCast(next_width);
    }
    return .{ .start = start, .end = line.len, .width = cur_width };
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
    var iter: SoftwrapIterator = try .init(self.text, ctx);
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
        kind: Kind,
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
        var arena: std.heap.ArenaAllocator = .init(ctx.arena);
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
                        try list.append(
                            alloc,
                            .{ .start = unit.start, .span = unit.span, .len = 1, .width = 1, .kind = .blank },
                        );
                        continue;
                    },
                    '\r' => {
                        try list.append(
                            alloc,
                            .{ .start = unit.start, .span = unit.span, .len = 1, .width = 0, .kind = .cr },
                        );
                        continue;
                    },
                    '\n' => {
                        try list.append(
                            alloc,
                            .{ .start = unit.start, .span = unit.span, .len = 1, .width = 0, .kind = .lf },
                        );
                        continue;
                    },
                    else => if (char[0] >= 0x20 and char[0] < 0x7f) {
                        try list.append(alloc, unit);
                        continue;
                    },
                };
                if (std.mem.eql(u8, char, "\r\n")) {
                    try list.append(
                        alloc,
                        .{ .start = unit.start, .span = unit.span, .len = 2, .width = 0, .kind = .lf },
                    );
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
        const lanes = 16;
        var i: usize = 0;
        while (i + lanes <= bytes.len) : (i += lanes) {
            const chunk: @Vector(lanes, u8) = bytes[i..][0..lanes].*;
            if (@reduce(.Or, chunk) >= 0x80) return false;
        }
        for (bytes[i..]) |byte| if (byte >= 0x80) return false;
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
                0x21...0x7e => try list.append(
                    alloc,
                    .{ .start = start, .span = span, .len = 1, .width = 1, .kind = .other },
                ),
                '\t' => try list.appendNTimes(
                    alloc,
                    .{ .start = start, .span = span, .len = 0, .width = 1, .kind = .blank },
                    8,
                ),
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
        self.* = undefined;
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

    fn next(self: *SoftwrapIterator) ?Line {
        if (self.index == self.line.len) {
            self.line = trimRight(Unit, self.nextHardBreak() orelse return null);
            self.index = 0;
        }
        const wrapped = nextWrapped(Unit, self.line, &self.index, self.ctx.max.width);
        return .{ .width = wrapped.width, .cells = self.line[wrapped.start..wrapped.end] };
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

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    vxfw.DrawContext.init(.unicode);

    const len = rich_text.text[0].text.len;
    const width: u16 = 8;

    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = width, .height = null },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try rich_widget.draw(ctx);
    // Height should be length / width
    try std.testing.expectEqual(len / width, surface.size.height);
}

test "a grapheme longer than 65535 bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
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
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqualStrings(bytes.items, surface.buffer[0].char.grapheme);
}

test "a grapheme wider than the width takes a row" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    for ([_]@FieldType(RichText, "text_align"){ .left, .center, .right }) |text_align| {
        const text: RichText = .{ .text = &.{.{ .text = "a👍b" }}, .text_align = text_align };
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
                        .now = .zero,
                        .cell_size = .{ .width = 10, .height = 20 },
                    };
                    const surface = try text.draw(ctx);
                    try std.testing.expectEqual(surface.size, try text.measure(ctx));
                }
            }
        }
    }

    const pieces = [_][]const u8{
        "a",        "bc", "word", "longerword", " ", "  ", "\t", "\r", "\n", "\r\n", "\x01", "-",
        "é",
        "e\u{301}",
        "中文",
        "👍🏼",
    };
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..400) |_| {
        var text: [3]std.ArrayList(u8) = @splat(.empty);
        for (0..random.intRangeAtMost(usize, 0, 24)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            try text[random.uintLessThan(usize, text.len)].appendSlice(arena.allocator(), piece);
        }
        const generated: []const TextSpan = &.{
            .{ .text = text[0].items },
            .{ .text = text[1].items },
            .{ .text = text[2].items },
        };
        const widths = [_]?u16{ 1, 2, 3, 5, 8, 13, null };
        const heights = [_]?u16{ 1, 3, null };
        const rich: RichText = .{
            .text = generated,
            .softwrap = random.boolean(),
            .width_basis = if (random.boolean()) .longest_line else .parent,
        };
        const ctx: vxfw.DrawContext = .{
            .arena = arena.allocator(),
            .min = .{ .width = random.uintLessThan(u16, 3), .height = random.uintLessThan(u16, 3) },
            .max = .{
                .width = widths[random.uintLessThan(usize, widths.len)],
                .height = heights[random.uintLessThan(usize, heights.len)],
            },
            .now = .zero,
            .cell_size = .{ .width = 10, .height = 20 },
        };
        try std.testing.expectEqual((try rich.draw(ctx)).size, try rich.measure(ctx));
    }
}

test "width_basis parent without a max width takes the longest line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const text: RichText = .{ .text = &.{.{ .text = "abc\nde" }}, .width_basis = .parent };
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

test "graphemes after ASCII text keep their combining marks" {
    var rich_text: RichText = .{
        .text = &.{
            .{ .text = "ae\u{301}b\tc\nd👍🏽e" },
        },
        .softwrap = false,
    };

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const surface = try rich_text.widget().draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 4 },
        .now = .zero,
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
