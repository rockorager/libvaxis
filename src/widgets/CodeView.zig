const std = @import("std");

const vaxis = @import("../main.zig");
const LineNumbers = vaxis.widgets.LineNumbers;
const ScrollView = vaxis.widgets.ScrollView;

const CodeView = @This();

pub const DrawOptions = struct {
    highlighted_line: u16 = 0,
    draw_line_numbers: bool = true,
    indentation: u16 = 0,
};

pub const Buffer = vaxis.widgets.TextView.Buffer;

scroll_view: ScrollView = .{ .vertical_scrollbar = null },
highlighted_style: vaxis.Style = .{ .bg = .{ .index = 0 } },
indentation_cell: vaxis.Cell = .{
    .char = .{
        .grapheme = "┆",
        .width = 1,
    },
    .style = .{ .dim = true },
},

pub fn input(self: *CodeView, key: vaxis.Key) void {
    self.scroll_view.input(key);
}

pub fn draw(self: *CodeView, win: vaxis.Window, buffer: Buffer, opts: DrawOptions) void {
    const pad_left: u16 = if (opts.draw_line_numbers) LineNumbers.numDigits(buffer.rows) +| 1 else 0;
    self.scroll_view.draw(win, .{
        .cols = buffer.cols + pad_left,
        .rows = buffer.rows,
    });
    if (opts.draw_line_numbers) {
        var nl: LineNumbers = .{
            .highlighted_line = opts.highlighted_line,
            .num_lines = buffer.rows +| 1,
        };
        nl.draw(win.child(.{
            .x_off = 0,
            .y_off = 0,
            .width = pad_left,
            .height = win.height,
        }), self.scroll_view.scroll.y);
    }
    self.drawCode(win.child(.{ .x_off = pad_left }), buffer, opts);
}

fn drawCode(self: *CodeView, win: vaxis.Window, buffer: Buffer, opts: DrawOptions) void {
    const Pos = struct { x: usize = 0, y: usize = 0 };
    const bounds = self.scroll_view.bounds(win);
    const start_index: usize = if (bounds.y1 == 0) 0 else blk: {
        if (bounds.y1 >= buffer.line_starts.items.len) return;
        break :blk buffer.line_starts.items[bounds.y1];
    };
    if (start_index >= buffer.grapheme.len) return;
    var pos: Pos = .{ .y = bounds.y1 };
    var byte_index: usize = buffer.grapheme.items(.offset)[start_index];
    var is_indentation = true;
    // Fill a highlighted line's trailing background once, when the line ends,
    // instead of after every grapheme. The last visible grapheme determines
    // both the start column and the style of that fill.
    var line_fill_start: usize = 0;
    var line_fill_style: vaxis.Style = .{};
    var has_line_fill = false;
    // A wide grapheme does not write its continuation cells, so the old
    // per-grapheme fill left the previous grapheme's style there. Reproduce
    // that when the line is highlighted.
    var prev_visible_style: ?vaxis.Style = null;
    for (
        buffer.grapheme.items(.len)[start_index..],
        buffer.grapheme.items(.offset)[start_index..],
        start_index..,
    ) |g_len, g_offset, index| {
        if (bounds.above(pos.y)) {
            break;
        }

        const cluster = buffer.content.items[g_offset..][0..g_len];
        defer byte_index += cluster.len;

        if (std.mem.eql(u8, cluster, "\n")) {
            if (has_line_fill) {
                if (line_fill_start < bounds.x2) {
                    for (line_fill_start..bounds.x2) |x| {
                        self.scroll_view.writeCell(win, x, pos.y, .{ .style = line_fill_style });
                    }
                }
                has_line_fill = false;
            }
            prev_visible_style = null;
            if (index == buffer.grapheme.len - 1) {
                break;
            }
            pos.y += 1;
            pos.x = 0;
            is_indentation = true;
            continue;
        } else if (bounds.below(pos.y)) {
            continue;
        }

        const highlighted_line = pos.y +| 1 == opts.highlighted_line;
        var style: vaxis.Style = if (highlighted_line) self.highlighted_style else .{};

        if (buffer.style_map.get(byte_index)) |meta| {
            const tmp = style.bg;
            style = buffer.style_list.items[meta];
            style.bg = tmp;
        }

        const width = win.gwidth(cluster);
        defer pos.x +|= width;

        if (!bounds.colInside(pos.x)) {
            continue;
        }

        if (opts.indentation > 0 and !std.mem.eql(u8, cluster, " ")) {
            is_indentation = false;
        }

        if (is_indentation and opts.indentation > 0 and pos.x % opts.indentation == 0) {
            var cell = self.indentation_cell;
            cell.style.bg = style.bg;
            self.scroll_view.writeCell(win, pos.x, pos.y, cell);
        } else {
            self.scroll_view.writeCell(win, pos.x, pos.y, .{
                .char = .{ .grapheme = cluster, .width = @intCast(width) },
                .style = style,
            });
        }

        if (highlighted_line) {
            if (width > 1) {
                if (prev_visible_style) |prev_style| {
                    const hole_end = @min(pos.x +| width, bounds.x2);
                    for (pos.x + 1..hole_end) |x| {
                        self.scroll_view.writeCell(win, x, pos.y, .{ .style = prev_style });
                    }
                }
            }
            line_fill_start = pos.x +| width;
            line_fill_style = style;
            has_line_fill = true;
            prev_visible_style = style;
        }
    }
    if (has_line_fill) {
        if (line_fill_start < bounds.x2) {
            for (line_fill_start..bounds.x2) |x| {
                self.scroll_view.writeCell(win, x, pos.y, .{ .style = line_fill_style });
            }
        }
    }
}

const testing = std.testing;

fn testWindow(screen: *vaxis.Screen) vaxis.Window {
    return .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = screen,
    };
}

fn expectCell(
    screen: *const vaxis.Screen,
    x: u16,
    y: u16,
    grapheme: []const u8,
    width: u8,
    style: vaxis.Style,
) !void {
    const cell = screen.readCell(x, y).?;
    try testing.expectEqualStrings(grapheme, cell.char.grapheme);
    try testing.expectEqual(width, cell.char.width);
    try testing.expect(cell.style.eql(style));
}

test "drawCode highlights a line with its style bg override and wide chars" {
    const alloc = testing.allocator;
    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 4, .cols = 12, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const win = testWindow(&screen);

    var buffer: Buffer = .{};
    defer buffer.deinit(alloc);
    try buffer.append(alloc, .{ .bytes = "ab中cd\nsecond\n" });
    try buffer.updateStyle(alloc, .{
        .begin = 2,
        .end = 5,
        .style = .{ .fg = .{ .index = 3 }, .bg = .{ .index = 4 }, .italic = true },
    });

    const highlighted: vaxis.Style = .{ .fg = .{ .index = 1 }, .bg = .{ .index = 2 }, .bold = true };
    const wide_style: vaxis.Style = .{ .fg = .{ .index = 3 }, .bg = .{ .index = 2 }, .italic = true };
    var code_view: CodeView = .{ .highlighted_style = highlighted };
    code_view.draw(win, buffer, .{ .highlighted_line = 1, .draw_line_numbers = false });

    try expectCell(&screen, 0, 0, "a", 1, highlighted);
    try expectCell(&screen, 1, 0, "b", 1, highlighted);
    try expectCell(&screen, 2, 0, "中", 2, wide_style);
    try expectCell(&screen, 3, 0, " ", 1, highlighted);
    try expectCell(&screen, 4, 0, "c", 1, highlighted);
    try expectCell(&screen, 5, 0, "d", 1, highlighted);
    for (6..12) |x| try expectCell(&screen, @intCast(x), 0, " ", 1, highlighted);

    for ("second", 0..) |ch, x| {
        try expectCell(&screen, @intCast(x), 1, &[_]u8{ch}, 1, .{});
    }
    for (6..12) |x| try expectCell(&screen, @intCast(x), 1, " ", 1, .{});
    for (2..4) |y| {
        for (0..12) |x| try expectCell(&screen, @intCast(x), @intCast(y), " ", 1, .{});
    }
}

test "drawCode scrolls horizontally with wide chars and highlight" {
    const alloc = testing.allocator;
    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 3, .cols = 5, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const win = testWindow(&screen);

    var buffer: Buffer = .{};
    defer buffer.deinit(alloc);
    try buffer.append(alloc, .{ .bytes = "x中y\nabcdef\n" });

    const highlighted: vaxis.Style = .{ .bg = .{ .index = 4 } };
    var code_view: CodeView = .{ .highlighted_style = highlighted };
    code_view.scroll_view.scroll.x = 1;
    code_view.draw(win, buffer, .{ .highlighted_line = 1, .draw_line_numbers = false });

    try expectCell(&screen, 0, 0, "中", 2, highlighted);
    try expectCell(&screen, 1, 0, " ", 1, .{});
    try expectCell(&screen, 2, 0, "y", 1, highlighted);
    try expectCell(&screen, 3, 0, " ", 1, highlighted);
    try expectCell(&screen, 4, 0, " ", 1, highlighted);

    for ("bcdef", 0..) |ch, x| {
        try expectCell(&screen, @intCast(x), 1, &[_]u8{ch}, 1, .{});
    }
    for (0..5) |x| try expectCell(&screen, @intCast(x), 2, " ", 1, .{});
}

test "drawCode handles a wide char at the right edge" {
    const alloc = testing.allocator;
    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const win = testWindow(&screen);

    var buffer: Buffer = .{};
    defer buffer.deinit(alloc);
    try buffer.append(alloc, .{ .bytes = "abc中\n" });

    const highlighted: vaxis.Style = .{ .bg = .{ .index = 2 } };
    var code_view: CodeView = .{ .highlighted_style = highlighted };
    code_view.draw(win, buffer, .{ .highlighted_line = 1, .draw_line_numbers = false });

    try expectCell(&screen, 0, 0, "a", 1, highlighted);
    try expectCell(&screen, 1, 0, "b", 1, highlighted);
    try expectCell(&screen, 2, 0, "c", 1, highlighted);
    try expectCell(&screen, 3, 0, "中", 2, highlighted);
    for (0..4) |x| try expectCell(&screen, @intCast(x), 1, " ", 1, .{});
}

test "drawCode fills a highlighted line before a trailing newline break" {
    const alloc = testing.allocator;
    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 2, .cols = 6, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    for (0..6) |x| {
        screen.writeCell(@intCast(x), 1, .{ .char = .{ .grapheme = "Z", .width = 1 } });
    }
    const win = testWindow(&screen);

    var buffer: Buffer = .{};
    defer buffer.deinit(alloc);
    try buffer.append(alloc, .{ .bytes = "only\n" });

    const highlighted: vaxis.Style = .{ .bg = .{ .index = 2 } };
    var code_view: CodeView = .{ .highlighted_style = highlighted };
    code_view.draw(win, buffer, .{ .highlighted_line = 1, .draw_line_numbers = false });

    for ("only", 0..) |ch, x| {
        try expectCell(&screen, @intCast(x), 0, &[_]u8{ch}, 1, highlighted);
    }
    for (4..6) |x| try expectCell(&screen, @intCast(x), 0, " ", 1, highlighted);
    for (0..6) |x| try expectCell(&screen, @intCast(x), 1, "Z", 1, .{});
}
