const std = @import("std");

const uucode = @import("uucode");

const vaxis = @import("../main.zig");
const ScrollView = vaxis.widgets.ScrollView;

const TextView = @This();

/// Simple grapheme representation to replace Graphemes.Grapheme
const Grapheme = struct {
    len: u16,
    offset: u32,
};

pub const BufferWriter = struct {
    pub const Writer = std.Io.Writer;
    pub const Error = Writer.Error;

    const vtable: Writer.VTable = .{
        .drain = drain,
        .sendFile = std.Io.Writer.unimplementedSendFile,
        .flush = std.Io.Writer.noopFlush,
    };

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Error!usize {
        const bw: *BufferWriter = @fieldParentPtr("writer", w);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            bw.buffer.append(bw.gpa, .{ .bytes = bytes }) catch return error.WriteFailed;
            n += bytes.len;
        }

        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            bw.buffer.append(bw.gpa, .{ .bytes = pattern }) catch return error.WriteFailed;
            n += pattern.len;
        }

        return n;
    }

    gpa: std.mem.Allocator,
    buffer: *Buffer,
    writer: Writer,

    pub fn init(gpa: std.mem.Allocator, buffer: *Buffer) BufferWriter {
        return .{
            .gpa = gpa,
            .buffer = buffer,
            .writer = .{
                .buffer = &.{},
                .vtable = &vtable,
            },
        };
    }
};

pub const Buffer = struct {
    const StyleList = std.ArrayList(vaxis.Style);
    const StyleMap = std.HashMapUnmanaged(
        usize,
        usize,
        std.hash_map.AutoContext(usize),
        std.hash_map.default_max_load_percentage,
    );

    pub const Content = struct {
        bytes: []const u8,
    };

    pub const Style = struct {
        begin: usize,
        end: usize,
        style: vaxis.Style,
    };

    pub const Error = error{OutOfMemory};

    grapheme: std.MultiArrayList(Grapheme) = .empty,
    content: std.ArrayList(u8) = .empty,
    style_list: StyleList = .empty,
    style_map: StyleMap = .empty,
    /// Grapheme index where each line starts. Line 0 always starts at index 0.
    /// A trailing newline records the (possibly one-past-the-end) start of the next line.
    line_starts: std.ArrayList(u32) = .empty,
    rows: usize = 0,
    cols: usize = 0,
    // used when appending to a buffer
    last_cols: usize = 0,

    pub fn deinit(self: *Buffer, allocator: std.mem.Allocator) void {
        self.style_map.deinit(allocator);
        self.style_list.deinit(allocator);
        self.grapheme.deinit(allocator);
        self.content.deinit(allocator);
        self.line_starts.deinit(allocator);
        self.* = undefined;
    }

    /// Clears all buffer data.
    pub fn clear(self: *Buffer, allocator: std.mem.Allocator) void {
        self.deinit(allocator);
        self.* = .{};
    }

    /// Replaces contents of the buffer, all previous buffer data is lost.
    pub fn update(self: *Buffer, allocator: std.mem.Allocator, content: Content) Error!void {
        self.clear(allocator);
        errdefer self.clear(allocator);
        try self.append(allocator, content);
    }

    /// Appends content to the buffer.
    pub fn append(self: *Buffer, allocator: std.mem.Allocator, content: Content) Error!void {
        var cols: usize = self.last_cols;
        var iter = uucode.grapheme.utf8Iterator(content.bytes);

        while (iter.nextGrapheme()) |g| {
            const grapheme_index = self.grapheme.len;
            try self.grapheme.append(allocator, .{
                .len = @intCast(g.end - g.start),
                .offset = @intCast(self.content.items.len + g.start),
            });
            if (grapheme_index == 0) try self.line_starts.append(allocator, 0);

            const cluster = content.bytes[g.start..g.end];
            if (std.mem.eql(u8, cluster, "\n")) {
                try self.line_starts.append(allocator, @intCast(self.grapheme.len));
                self.cols = @max(self.cols, cols);
                cols = 0;
            } else {
                // Calculate width using gwidth
                const w = vaxis.gwidth.gwidth(cluster, .unicode);
                cols +|= w;
            }
        }

        try self.content.appendSlice(allocator, content.bytes);
        self.last_cols = cols;
        self.cols = @max(self.cols, cols);
        self.rows +|= std.mem.count(u8, content.bytes, "\n");
    }

    /// Clears all styling data.
    pub fn clearStyle(self: *Buffer, allocator: std.mem.Allocator) void {
        self.style_list.deinit(allocator);
        self.style_map.deinit(allocator);
    }

    /// Update style for range of the buffer contents.
    pub fn updateStyle(self: *Buffer, allocator: std.mem.Allocator, style: Style) Error!void {
        const style_index = blk: {
            for (self.style_list.items, 0..) |s, i| {
                if (std.meta.eql(s, style.style)) {
                    break :blk i;
                }
            }
            try self.style_list.append(allocator, style.style);
            break :blk self.style_list.items.len - 1;
        };
        for (style.begin..style.end) |i| {
            try self.style_map.put(allocator, i, style_index);
        }
    }

    pub fn writer(self: *Buffer, gpa: std.mem.Allocator) BufferWriter {
        return .init(gpa, self);
    }
};

scroll_view: ScrollView = .{},

pub fn input(self: *TextView, key: vaxis.Key) void {
    self.scroll_view.input(key);
}

pub fn draw(self: *TextView, win: vaxis.Window, buffer: Buffer) void {
    self.scroll_view.draw(win, .{ .cols = buffer.cols, .rows = buffer.rows });
    const bounds = self.scroll_view.bounds(win);
    const start_index: usize = if (bounds.y1 == 0) 0 else blk: {
        if (bounds.y1 >= buffer.line_starts.items.len) return;
        break :blk buffer.line_starts.items[bounds.y1];
    };
    if (start_index >= buffer.grapheme.len) return;
    const Pos = struct { x: usize = 0, y: usize = 0 };
    var pos: Pos = .{ .y = bounds.y1 };
    var byte_index: usize = buffer.grapheme.items(.offset)[start_index];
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
            if (index == buffer.grapheme.len - 1) {
                break;
            }
            pos.y +|= 1;
            pos.x = 0;
            continue;
        } else if (bounds.below(pos.y)) {
            continue;
        }

        const width = win.gwidth(cluster);
        defer pos.x +|= width;

        if (!bounds.colInside(pos.x)) {
            continue;
        }

        const style: vaxis.Style = blk: {
            if (buffer.style_map.get(byte_index)) |style_index| {
                break :blk buffer.style_list.items[style_index];
            }
            break :blk .{};
        };

        self.scroll_view.writeCell(win, pos.x, pos.y, .{
            .char = .{ .grapheme = cluster, .width = @intCast(width) },
            .style = style,
        });
    }
}

const testing = std.testing;

test BufferWriter {
    const gpa = testing.allocator;

    var buffer: Buffer = .{};
    defer buffer.deinit(gpa);

    var buffer_writer: BufferWriter = buffer.writer(gpa);
    const writer = &buffer_writer.writer;

    try writer.print("hello\n", .{});
    try writer.print("world!\n", .{});
    try writer.print("{d}\n", .{42});
    try writer.print("{d:>5}\n", .{42});

    try testing.expectEqualStrings("hello\nworld!\n42\n   42\n", buffer.content.items);
    try testing.expectEqual(4, buffer.rows);
    try testing.expectEqual(6, buffer.cols);
}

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
    style: vaxis.Style,
) !void {
    const cell = screen.readCell(x, y).?;
    try testing.expectEqualStrings(grapheme, cell.char.grapheme);
    try testing.expectEqual(@as(u8, 1), cell.char.width);
    try testing.expect(cell.style.eql(style));
}

test "draw jumps to the scrolled line after multi-chunk appends" {
    const alloc = testing.allocator;
    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 3, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const win = testWindow(&screen);

    var buffer: Buffer = .{};
    defer buffer.deinit(alloc);
    try buffer.append(alloc, .{ .bytes = "line0\nline1\nli" });
    try buffer.append(alloc, .{ .bytes = "ne2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\n" });
    const styled: vaxis.Style = .{ .fg = .{ .index = 5 }, .italic = true };
    try buffer.updateStyle(alloc, .{ .begin = 48, .end = 53, .style = styled });

    var text_view: TextView = .{ .scroll_view = .{ .vertical_scrollbar = null } };
    text_view.scroll_view.scroll.y = 7;
    text_view.draw(win, buffer);

    const expected = [_][]const u8{ "line7", "line8", "line9" };
    for (expected, 0..) |line, row| {
        for (line, 0..) |ch, x| {
            const style: vaxis.Style = if (row == 1) styled else .{};
            try expectCell(&screen, @intCast(x), @intCast(row), &[_]u8{ch}, style);
        }
        for (line.len..8) |x| try expectCell(&screen, @intCast(x), @intCast(row), " ", .{});
    }
}

test "draw preserves the trailing newline edge case" {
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

    var text_view: TextView = .{ .scroll_view = .{ .vertical_scrollbar = null } };
    text_view.draw(win, buffer);

    for ("only", 0..) |ch, x| {
        try expectCell(&screen, @intCast(x), 0, &[_]u8{ch}, .{});
    }
    for (4..6) |x| try expectCell(&screen, @intCast(x), 0, " ", .{});
    for (0..6) |x| try expectCell(&screen, @intCast(x), 1, "Z", .{});
}
