const std = @import("std");
const assert = std.debug.assert;

const vaxis = @import("../../main.zig");
const ansi = @import("ansi.zig");

const log = std.log.scoped(.vaxis_terminal);

const Screen = @This();

/// The maximum number of grapheme bytes stored inline in a Cell. Longer
/// graphemes live in the owning Screen's `overflow` table.
pub const max_short_len: usize = 15;

pub const Cell = struct {
    /// Inline grapheme storage. When `short_len == overflow_marker`, the first
    /// four bytes hold the little-endian index of the grapheme in the owning
    /// Screen's `overflow` table instead.
    short: [max_short_len]u8 = @splat(' '),
    short_len: u8 = 1,
    style: vaxis.Style = .{},
    width: u8 = 1,

    wrapped: bool = false,
    dirty: bool = true,

    const overflow_marker: u8 = std.math.maxInt(u8);

    pub fn erase(self: *Cell, allocator: std.mem.Allocator, bg: vaxis.Color) void {
        _ = allocator;
        self.short[0] = ' ';
        self.short_len = 1;
        self.style = .{};
        self.style.bg = bg;
        self.width = 1;
        self.wrapped = false;
        self.dirty = true;
    }

    /// Copies cell state between cells of the same Screen. A grapheme stored
    /// in the Screen's overflow table is copied by index; use Screen.copyTo to
    /// copy between different screens.
    pub fn copyFrom(self: *Cell, allocator: std.mem.Allocator, src: Cell) !void {
        _ = allocator;
        self.* = src;
        self.dirty = true;
    }

    inline fn isOverflow(self: *const Cell) bool {
        return self.short_len == overflow_marker;
    }

    inline fn overflowIndex(self: *const Cell) usize {
        return std.mem.readInt(u32, self.short[0..4], .little);
    }

    inline fn setShort(self: *Cell, bytes: []const u8) void {
        if (bytes.len > 0) @memcpy(self.short[0..bytes.len], bytes);
        self.short_len = @intCast(bytes.len);
    }

    inline fn setOverflowIndex(self: *Cell, overflow_idx: usize) void {
        assert(overflow_idx <= std.math.maxInt(u32));
        std.mem.writeInt(u32, self.short[0..4], @intCast(overflow_idx), .little);
        self.short_len = overflow_marker;
    }
};

pub const Cursor = struct {
    style: vaxis.Style = .{},
    uri: std.ArrayList(u8) = .empty,
    uri_id: std.ArrayList(u8) = .empty,
    col: u16 = 0,
    row: u16 = 0,
    pending_wrap: bool = false,
    shape: vaxis.Cell.CursorShape = .default,
    visible: bool = true,

    pub fn isOutsideScrollingRegion(self: Cursor, sr: ScrollingRegion) bool {
        return self.row < sr.top or
            self.row > sr.bottom or
            self.col < sr.left or
            self.col > sr.right;
    }

    pub fn isInsideScrollingRegion(self: Cursor, sr: ScrollingRegion) bool {
        return !self.isOutsideScrollingRegion(sr);
    }
};

pub const ScrollingRegion = struct {
    top: u16,
    bottom: u16,
    left: u16,
    right: u16,

    pub fn contains(self: ScrollingRegion, col: usize, row: usize) bool {
        return col >= self.left and
            col <= self.right and
            row >= self.top and
            row <= self.bottom;
    }
};

allocator: std.mem.Allocator,

width: u16 = 0,
height: u16 = 0,

scrolling_region: ScrollingRegion,

buf: []Cell = undefined,

/// Sparse storage for graphemes longer than `max_short_len`. Cells refer to
/// entries by index. Entries are immutable; ones no cell refers to anymore are
/// reclaimed by `compactOverflow`.
overflow: std.ArrayList([]u8) = .empty,
/// The `overflow` length which triggers the next compaction
overflow_limit: usize = 0,

cursor: Cursor = .{},

csi_u_flags: vaxis.Key.KittyFlags = @bitCast(@as(u5, 0)),

/// sets each cell to the default cell
pub fn init(alloc: std.mem.Allocator, w: u16, h: u16) !Screen {
    const screen: Screen = .{
        .allocator = alloc,
        .buf = try alloc.alloc(Cell, @as(usize, @intCast(w)) * h),
        .scrolling_region = .{
            .top = 0,
            .bottom = h - 1,
            .left = 0,
            .right = w - 1,
        },
        .width = w,
        .height = h,
    };
    @memset(screen.buf, .{});
    return screen;
}

pub fn deinit(self: *Screen, alloc: std.mem.Allocator) void {
    for (self.overflow.items) |bytes| alloc.free(bytes);
    self.overflow.deinit(alloc);
    alloc.free(self.buf);
    self.* = undefined;
}

/// copies the visible area to the destination screen
pub fn copyTo(self: *Screen, allocator: std.mem.Allocator, dst: *Screen) !void {
    // `dst` owns its overflow graphemes, so they come from its own allocator
    _ = allocator;
    dst.cursor = self.cursor;
    const rows = @min(self.height, dst.height);
    const cols = @min(self.width, dst.width);
    var row: usize = 0;
    while (row < rows) : (row += 1) {
        const self_row = row * self.width;
        const dst_row = row * dst.width;
        var col: usize = 0;
        while (col < cols) : (col += 1) {
            const i = self_row + col;
            if (!self.buf[i].dirty) continue;
            const cell = &self.buf[i];
            const dst_cell = &dst.buf[dst_row + col];
            try dst.writeGrapheme(dst_cell, self.cellGrapheme(cell));
            dst_cell.width = cell.width;
            dst_cell.style = cell.style;
            cell.dirty = false;
        }
    }
}

fn cellGrapheme(self: *const Screen, cell: *const Cell) []const u8 {
    if (cell.isOverflow()) {
        const overflow_idx = cell.overflowIndex();
        assert(overflow_idx < self.overflow.items.len);
        return self.overflow.items[overflow_idx];
    }
    return cell.short[0..cell.short_len];
}

fn writeGrapheme(self: *Screen, cell: *Cell, grapheme_bytes: []const u8) !void {
    if (grapheme_bytes.len <= max_short_len) {
        cell.setShort(grapheme_bytes);
        return;
    }
    // Redraws usually rewrite what the cell already holds
    if (cell.isOverflow() and std.mem.eql(u8, self.cellGrapheme(cell), grapheme_bytes)) return;

    const bytes = try self.allocator.dupe(u8, grapheme_bytes);
    errdefer self.allocator.free(bytes);
    // Release the cell's old entry so that compaction can reclaim it
    cell.setShort("");
    // The floor keeps the cost of scanning `buf` amortized for large screens
    const floor = @max(64, self.buf.len / 64);
    if (self.overflow.items.len >= @max(floor, self.overflow_limit))
        try self.compactOverflow();
    const overflow_idx = self.overflow.items.len;
    try self.overflow.append(self.allocator, bytes);
    cell.setOverflowIndex(overflow_idx);
}

/// Frees the overflow entries no cell refers to and renumbers the rest. The
/// next compaction happens once the table doubles, which bounds its length to
/// about twice the number of cells.
fn compactOverflow(self: *Screen) !void {
    const unused = std.math.maxInt(u32);
    const remap = try self.allocator.alloc(u32, self.overflow.items.len);
    defer self.allocator.free(remap);
    @memset(remap, unused);
    for (self.buf) |*cell| {
        if (cell.isOverflow()) remap[cell.overflowIndex()] = 0;
    }

    var live: u32 = 0;
    for (self.overflow.items, remap) |bytes, *new_index| {
        if (new_index.* == unused) {
            self.allocator.free(bytes);
            continue;
        }
        new_index.* = live;
        self.overflow.items[live] = bytes;
        live += 1;
    }
    self.overflow.shrinkRetainingCapacity(live);

    for (self.buf) |*cell| {
        if (cell.isOverflow()) cell.setOverflowIndex(remap[cell.overflowIndex()]);
    }
    self.overflow_limit = 2 * @as(usize, live);
}

pub fn readCell(self: *Screen, col: usize, row: usize) ?vaxis.Cell {
    if (col >= self.width or row >= self.height) return null;
    const i = (row * self.width) + col;
    assert(i < self.buf.len);
    const cell = &self.buf[i];
    return .{
        .char = .{ .grapheme = self.cellGrapheme(cell), .width = cell.width },
        .style = cell.style,
    };
}

/// returns true if the current cursor position is within the scrolling region
pub fn withinScrollingRegion(self: Screen) bool {
    return self.scrolling_region.contains(self.cursor.col, self.cursor.row);
}

/// writes a cell to a location. 0 indexed
pub fn print(
    self: *Screen,
    grapheme: []const u8,
    width: u8,
    wrap: bool,
) !void {
    if (self.cursor.pending_wrap) {
        try self.index();
        self.cursor.col = self.scrolling_region.left;
    }
    if (self.cursor.col >= self.width) return;
    if (self.cursor.row >= self.height) return;
    const col = self.cursor.col;
    const row = self.cursor.row;

    const i = (row * self.width) + col;
    assert(i < self.buf.len);
    const cell = &self.buf[i];
    if (grapheme.len == 1) {
        cell.short[0] = grapheme[0];
        cell.short_len = 1;
    } else {
        self.writeGrapheme(cell, grapheme) catch {
            log.warn("couldn't write grapheme", .{});
            cell.setShort("");
        };
    }
    cell.style = self.cursor.style;
    cell.width = width;
    cell.dirty = true;

    if (wrap and @as(u32, self.cursor.col) + width >= self.width)
        self.cursor.pending_wrap = true;
    self.cursor.col +|= width;
}

/// Writes a run of printable ASCII bytes, equivalent to calling `print` for
/// each byte with width 1.
pub fn printAscii(self: *Screen, bytes: []const u8, wrap: bool) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        if (self.cursor.pending_wrap) {
            try self.index();
            self.cursor.col = self.scrolling_region.left;
        }
        if (self.cursor.col >= self.width) return;
        if (self.cursor.row >= self.height) return;

        const row: usize = self.cursor.row;
        const row_start = row * self.width;
        var col: usize = self.cursor.col;
        while (i < bytes.len) {
            const cell = &self.buf[row_start + col];
            cell.short[0] = bytes[i];
            cell.short_len = 1;
            cell.style = self.cursor.style;
            cell.width = 1;
            cell.dirty = true;
            i += 1;
            col += 1;
            if (wrap and col >= self.width) {
                self.cursor.pending_wrap = true;
                break;
            }
            if (col >= self.width) break;
        }
        self.cursor.col = @intCast(col);
    }
}

/// IND
pub fn index(self: *Screen) !void {
    self.cursor.pending_wrap = false;

    if (self.cursor.isOutsideScrollingRegion(self.scrolling_region)) {
        // Outside, we just move cursor down one
        self.cursor.row = @min(self.height - 1, self.cursor.row + 1);
        return;
    }
    // We are inside the scrolling region
    if (self.cursor.row == self.scrolling_region.bottom) {
        // Inside scrolling region *and* at bottom of screen, we scroll contents up and insert a
        // blank line
        // TODO: scrollback if scrolling region is entire visible screen
        try self.deleteLine(1);
        return;
    }
    self.cursor.row += 1;
}

pub fn sgr(self: *Screen, seq: ansi.Csi) void {
    if (seq.params.len == 0) {
        self.cursor.style = .{};
        return;
    }

    var iter = seq.iterator(u8);
    while (iter.next()) |ps| {
        switch (ps) {
            0 => self.cursor.style = .{},
            1 => self.cursor.style.bold = true,
            2 => self.cursor.style.dim = true,
            3 => self.cursor.style.italic = true,
            4 => {
                const kind: vaxis.Style.Underline = if (iter.next_is_sub)
                    @fromBackingInt(@intCast(iter.next() orelse 1))
                else
                    .single;
                self.cursor.style.ul_style = kind;
            },
            5 => self.cursor.style.blink = true,
            7 => self.cursor.style.reverse = true,
            8 => self.cursor.style.invisible = true,
            9 => self.cursor.style.strikethrough = true,
            21 => self.cursor.style.ul_style = .double,
            22 => {
                self.cursor.style.bold = false;
                self.cursor.style.dim = false;
            },
            23 => self.cursor.style.italic = false,
            24 => self.cursor.style.ul_style = .off,
            25 => self.cursor.style.blink = false,
            27 => self.cursor.style.reverse = false,
            28 => self.cursor.style.invisible = false,
            29 => self.cursor.style.strikethrough = false,
            30...37 => self.cursor.style.fg = .{ .index = ps - 30 },
            38 => {
                // must have another parameter
                const kind = iter.next() orelse return;
                switch (kind) {
                    2 => { // rgb
                        const r = r: {
                            // First param can be empty
                            var ps_r = iter.next() orelse return;
                            if (iter.is_empty)
                                ps_r = iter.next() orelse return;
                            break :r ps_r;
                        };
                        const g = iter.next() orelse return;
                        const b = iter.next() orelse return;
                        self.cursor.style.fg = .{ .rgb = .{ r, g, b } };
                    },
                    5 => {
                        const idx = iter.next() orelse return;
                        self.cursor.style.fg = .{ .index = idx };
                    }, // index
                    else => return,
                }
            },
            39 => self.cursor.style.fg = .default,
            40...47 => self.cursor.style.bg = .{ .index = ps - 40 },
            48 => {
                // must have another parameter
                const kind = iter.next() orelse return;
                switch (kind) {
                    2 => { // rgb
                        const r = r: {
                            // First param can be empty
                            var ps_r = iter.next() orelse return;
                            if (iter.is_empty)
                                ps_r = iter.next() orelse return;
                            break :r ps_r;
                        };
                        const g = iter.next() orelse return;
                        const b = iter.next() orelse return;
                        self.cursor.style.bg = .{ .rgb = .{ r, g, b } };
                    },
                    5 => {
                        const idx = iter.next() orelse return;
                        self.cursor.style.bg = .{ .index = idx };
                    }, // index
                    else => return,
                }
            },
            49 => self.cursor.style.bg = .default,
            90...97 => self.cursor.style.fg = .{ .index = ps - 90 + 8 },
            100...107 => self.cursor.style.bg = .{ .index = ps - 100 + 8 },
            else => continue,
        }
    }
}

pub fn cursorUp(self: *Screen, n: u16) void {
    self.cursor.pending_wrap = false;
    if (self.withinScrollingRegion())
        self.cursor.row = @max(
            self.cursor.row -| n,
            self.scrolling_region.top,
        )
    else
        self.cursor.row -|= n;
}

pub fn cursorLeft(self: *Screen, n: u16) void {
    self.cursor.pending_wrap = false;
    if (self.withinScrollingRegion())
        self.cursor.col = @max(
            self.cursor.col -| n,
            self.scrolling_region.left,
        )
    else
        self.cursor.col = self.cursor.col -| n;
}

pub fn cursorRight(self: *Screen, n: u16) void {
    self.cursor.pending_wrap = false;
    if (self.withinScrollingRegion())
        self.cursor.col = @min(
            self.cursor.col +| n,
            self.scrolling_region.right,
        )
    else
        self.cursor.col = @min(
            self.cursor.col +| n,
            self.width - 1,
        );
}

pub fn cursorDown(self: *Screen, n: usize) void {
    self.cursor.pending_wrap = false;
    if (self.withinScrollingRegion())
        self.cursor.row = @min(
            self.scrolling_region.bottom,
            self.cursor.row + n,
        )
    else
        self.cursor.row = @min(
            self.height -| 1,
            self.cursor.row + n,
        );
}

pub fn eraseRight(self: *Screen) void {
    self.cursor.pending_wrap = false;
    const end = (self.cursor.row * self.width) + (self.width);
    var i = (self.cursor.row * self.width) + self.cursor.col;
    while (i < end) : (i += 1) {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn eraseLeft(self: *Screen) void {
    self.cursor.pending_wrap = false;
    const start = self.cursor.row * self.width;
    const end = start + self.cursor.col + 1;
    var i = start;
    while (i < end) : (i += 1) {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn eraseLine(self: *Screen) void {
    self.cursor.pending_wrap = false;
    const start = self.cursor.row * self.width;
    const end = start + self.width;
    var i = start;
    while (i < end) : (i += 1) {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

/// delete n lines from the bottom of the scrolling region
pub fn deleteLine(self: *Screen, n: usize) !void {
    if (n == 0) return;

    // Don't delete if outside scroll region
    if (!self.withinScrollingRegion()) return;

    self.cursor.pending_wrap = false;

    const top: usize = self.scrolling_region.top;
    const bottom: usize = self.scrolling_region.bottom;
    const left: usize = self.scrolling_region.left;
    const right: usize = self.scrolling_region.right;
    const width: usize = self.width;
    const rows = bottom - top + 1;
    const cols = right - left + 1;

    // Number of rows from here to bottom of scroll region or n
    const cnt = @min(bottom - @as(usize, self.cursor.row) + 1, n);
    const bg = self.cursor.style.bg;
    const full_rows = left == 0 and right + 1 == width;

    if (cnt >= rows) {
        self.eraseRegionRows(top, bottom, left, cols, full_rows, bg);
        return;
    }

    const moved_rows = rows - cnt;
    if (full_rows) {
        const dst_start = top * width;
        const src_start = (top + cnt) * width;
        const len = moved_rows * width;
        @memmove(self.buf[dst_start..][0..len], self.buf[src_start..][0..len]);
        for (self.buf[dst_start..][0..len]) |*cell| cell.dirty = true;
        self.eraseRegionRows(top + moved_rows, bottom, left, cols, true, bg);
    } else {
        var row: usize = 0;
        while (row < moved_rows) : (row += 1) {
            const dst_start = (top + row) * width + left;
            const src_start = (top + row + cnt) * width + left;
            @memmove(self.buf[dst_start..][0..cols], self.buf[src_start..][0..cols]);
            for (self.buf[dst_start..][0..cols]) |*cell| cell.dirty = true;
        }
        self.eraseRegionRows(top + moved_rows, bottom, left, cols, false, bg);
    }
}

/// insert n lines at the top of the scrolling region
pub fn insertLine(self: *Screen, n: usize) !void {
    if (n == 0) return;

    self.cursor.pending_wrap = false;
    // Don't insert if outside scroll region
    if (!self.withinScrollingRegion()) return;

    const top: usize = self.scrolling_region.top;
    const bottom: usize = self.scrolling_region.bottom;
    const left: usize = self.scrolling_region.left;
    const right: usize = self.scrolling_region.right;
    const width: usize = self.width;
    const rows = bottom - top + 1;
    const cols = right - left + 1;
    const adjusted_n = @min(bottom - @as(usize, self.cursor.row), n);
    const bg = self.cursor.style.bg;
    const full_rows = left == 0 and right + 1 == width;

    if (adjusted_n == 0) {
        // The cell-by-cell path copied each cell onto itself, marking the
        // region dirty without changing its contents.
        if (full_rows) {
            const start = top * width;
            const end = (bottom + 1) * width;
            for (self.buf[start..end]) |*cell| cell.dirty = true;
        } else {
            self.markRegionRowsDirty(top, bottom, left, cols);
        }
        return;
    }

    const shifted_rows = rows - adjusted_n;
    if (full_rows) {
        const dst_start = (top + adjusted_n) * width;
        const src_start = top * width;
        const len = shifted_rows * width;
        @memmove(self.buf[dst_start..][0..len], self.buf[src_start..][0..len]);
        for (self.buf[dst_start..][0..len]) |*cell| cell.dirty = true;
        self.eraseRegionRows(top, top + adjusted_n - 1, left, cols, true, bg);
    } else {
        var row: usize = shifted_rows;
        while (row > 0) {
            row -= 1;
            const dst_start = (top + adjusted_n + row) * width + left;
            const src_start = (top + row) * width + left;
            @memmove(self.buf[dst_start..][0..cols], self.buf[src_start..][0..cols]);
            for (self.buf[dst_start..][0..cols]) |*cell| cell.dirty = true;
        }
        self.eraseRegionRows(top, top + adjusted_n - 1, left, cols, false, bg);
    }
}

fn eraseRegionRows(
    self: *Screen,
    first_row: usize,
    last_row: usize,
    left: usize,
    cols: usize,
    full_rows: bool,
    bg: vaxis.Color,
) void {
    const width: usize = self.width;
    if (full_rows) {
        const start = first_row * width;
        const end = (last_row + 1) * width;
        for (self.buf[start..end]) |*cell| cell.erase(self.allocator, bg);
        return;
    }
    var row = first_row;
    while (row <= last_row) : (row += 1) {
        const start = row * width + left;
        for (self.buf[start..][0..cols]) |*cell| cell.erase(self.allocator, bg);
    }
}

fn markRegionRowsDirty(self: *Screen, first_row: usize, last_row: usize, left: usize, cols: usize) void {
    const width: usize = self.width;
    var row = first_row;
    while (row <= last_row) : (row += 1) {
        const start = row * width + left;
        for (self.buf[start..][0..cols]) |*cell| cell.dirty = true;
    }
}

pub fn eraseBelow(self: *Screen) void {
    self.eraseRight();
    // start is the first column of the row below us
    const start = (self.cursor.row * self.width) + (self.width);
    var i = start;
    while (i < self.buf.len) : (i += 1) {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn eraseAbove(self: *Screen) void {
    self.eraseLeft();
    // start is the first column of the row below us
    const start: usize = 0;
    const end = self.cursor.row * self.width;
    var i = start;
    while (i < end) : (i += 1) {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn eraseAll(self: *Screen) void {
    var i: usize = 0;
    while (i < self.buf.len) : (i += 1) {
        self.buf[i].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn deleteCharacters(self: *Screen, n: usize) !void {
    if (!self.withinScrollingRegion()) return;

    self.cursor.pending_wrap = false;
    var col = self.cursor.col;
    while (col <= self.scrolling_region.right) : (col += 1) {
        if (col + n <= self.scrolling_region.right)
            try self.buf[col].copyFrom(self.allocator, self.buf[col + n])
        else
            self.buf[col].erase(self.allocator, self.cursor.style.bg);
    }
}

pub fn reverseIndex(self: *Screen) !void {
    if (self.cursor.row != self.scrolling_region.top or
        self.cursor.col < self.scrolling_region.left or
        self.cursor.col > self.scrolling_region.right)
        self.cursorUp(1)
    else
        try self.scrollDown(1);
}

pub fn scrollDown(self: *Screen, n: usize) !void {
    const cur_row = self.cursor.row;
    const cur_col = self.cursor.col;
    const wrap = self.cursor.pending_wrap;
    defer {
        self.cursor.row = cur_row;
        self.cursor.col = cur_col;
        self.cursor.pending_wrap = wrap;
    }
    self.cursor.col = self.scrolling_region.left;
    self.cursor.row = self.scrolling_region.top;
    try self.insertLine(n);
}

fn testInitAllocationFailures(allocator: std.mem.Allocator) !void {
    var screen: Screen = try .init(allocator, 3, 2);
    defer screen.deinit(allocator);
}

test "init cleans up allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testInitAllocationFailures,
        .{},
    );
}

test "cursorRight saturates instead of overflowing" {
    var screen: Screen = try .init(std.testing.allocator, 80, 24);
    defer screen.deinit(std.testing.allocator);

    screen.cursor.col = 1;
    screen.cursorRight(std.math.maxInt(u16));
    try std.testing.expectEqual(@as(u16, 79), screen.cursor.col);
}

test "sgr saturates parameters that do not fit in a u8" {
    var screen: Screen = try .init(std.testing.allocator, 3, 2);
    defer screen.deinit(std.testing.allocator);

    // 300 does not fit in a u8, and the parameters after it are still applied
    screen.sgr(.{ .final = 'm', .params = "300;1" });
    try std.testing.expect(screen.cursor.style.bold);
}

fn fillTestScreen(screen: *Screen) void {
    for (screen.buf, 0..) |*cell, i| {
        cell.short[0] = 'a' + @as(u8, @intCast(i));
        cell.short_len = 1;
        cell.style = .{};
        cell.width = 1;
        cell.dirty = false;
    }
}

fn expectCellGrapheme(screen: *Screen, col: usize, row: usize, expected: []const u8) !void {
    const cell = screen.readCell(col, row) orelse return error.TestExpectedCell;
    try std.testing.expectEqualStrings(expected, cell.char.grapheme);
}

test "Screen.init does zero per-cell allocations" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const alloc = failing.allocator();

    var small: Screen = try .init(alloc, 80, 24);
    defer small.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), failing.allocations);
    try std.testing.expectEqual(@as(usize, 80 * 24 * @sizeOf(Cell)), failing.allocated_bytes);

    var scrolling: Screen = try .init(alloc, 80, 24 + 500);
    defer scrolling.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), failing.allocations);
    try std.testing.expectEqual(
        @as(usize, (80 * 24 + 80 * (24 + 500)) * @sizeOf(Cell)),
        failing.allocated_bytes,
    );
}

test "Screen erase and copy do zero per-cell allocations" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const alloc = failing.allocator();

    var screen: Screen = try .init(alloc, 80, 24);
    defer screen.deinit(alloc);
    const init_allocations = failing.allocations;
    screen.cursor.style.bg = .{ .index = 4 };
    screen.eraseAll();
    screen.eraseLine();
    screen.eraseRight();
    screen.eraseLeft();
    screen.eraseAbove();
    screen.eraseBelow();
    try screen.deleteLine(1);
    try screen.insertLine(2);
    try std.testing.expectEqual(init_allocations, failing.allocations);

    var dst: Screen = try .init(alloc, 80, 24);
    defer dst.deinit(alloc);
    try screen.print("x", 1, true);
    try screen.copyTo(alloc, &dst);
    try screen.buf[0].copyFrom(alloc, screen.buf[1]);
    try std.testing.expectEqual(init_allocations + 1, failing.allocations);
}

test "copyTo clamps to destination bounds with scrollback" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const alloc = failing.allocator();

    var back: Screen = try .init(alloc, 80, 24 + 500);
    defer back.deinit(alloc);
    var front: Screen = try .init(alloc, 80, 24);
    defer front.deinit(alloc);
    var tiny: Screen = try .init(alloc, 10, 2);
    defer tiny.deinit(alloc);

    // Leave every cell, including the scrollback rows, dirty.
    back.cursor.style = .{ .fg = .{ .index = 2 }, .bg = .{ .index = 4 }, .bold = true };
    try back.printAscii("hello", true);

    const before = failing.allocations;
    try back.copyTo(alloc, &tiny);
    for (back.buf[0 .. 80 * 24]) |*cell| cell.dirty = true;
    try back.copyTo(alloc, &front);
    try std.testing.expectEqual(before, failing.allocations);

    const cell = front.readCell(0, 0).?;
    try std.testing.expectEqualStrings("h", cell.char.grapheme);
    try std.testing.expect(cell.style.fg.eql(.{ .index = 2 }));
    try std.testing.expect(cell.style.bg.eql(.{ .index = 4 }));
    try std.testing.expect(cell.style.bold);
    try std.testing.expectEqual(@as(u16, 5), front.cursor.col);

    try expectCellGrapheme(&tiny, 0, 0, "h");
    try expectCellGrapheme(&tiny, 0, 1, " ");
    try std.testing.expect(tiny.readCell(10, 0) == null);
    try std.testing.expect(tiny.readCell(0, 2) == null);

    // A smaller source copies only the rows and columns it has.
    var small_src: Screen = try .init(alloc, 10, 2);
    defer small_src.deinit(alloc);
    try small_src.printAscii("abc", true);
    try small_src.copyTo(alloc, &front);
    try expectCellGrapheme(&front, 0, 0, "a");
    try expectCellGrapheme(&front, 9, 0, " ");
}

test "long grapheme survives copyFrom, deleteLine, insertLine, copyTo and readCell" {
    const long_emoji = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}";
    try std.testing.expect(long_emoji.len > max_short_len);

    var screen: Screen = try .init(std.testing.allocator, 6, 4);
    defer screen.deinit(std.testing.allocator);
    var front: Screen = try .init(std.testing.allocator, 6, 4);
    defer front.deinit(std.testing.allocator);

    try screen.print(long_emoji, 2, false);
    const printed = screen.readCell(0, 0).?;
    try std.testing.expectEqualStrings(long_emoji, printed.char.grapheme);
    try std.testing.expectEqual(@as(u8, 2), printed.char.width);

    try screen.buf[6].copyFrom(std.testing.allocator, screen.buf[0]);
    try expectCellGrapheme(&screen, 0, 1, long_emoji);

    try screen.copyTo(std.testing.allocator, &front);
    try expectCellGrapheme(&front, 0, 0, long_emoji);
    try expectCellGrapheme(&front, 0, 1, long_emoji);

    // Overwriting the original does not disturb the copied cell.
    screen.cursor.col = 0;
    try screen.print("Z", 1, false);
    try expectCellGrapheme(&screen, 0, 0, "Z");
    try expectCellGrapheme(&screen, 0, 1, long_emoji);

    // Scrolling the emoji row up keeps it intact.
    screen.cursor.row = 3;
    screen.cursor.col = 0;
    try screen.deleteLine(1);
    try expectCellGrapheme(&screen, 0, 0, long_emoji);
    try screen.copyTo(std.testing.allocator, &front);
    try expectCellGrapheme(&front, 0, 0, long_emoji);

    // Scrolling it back down keeps it intact too.
    screen.cursor.row = 0;
    screen.cursor.col = 0;
    try screen.insertLine(1);
    try expectCellGrapheme(&screen, 0, 1, long_emoji);
    try screen.copyTo(std.testing.allocator, &front);
    try expectCellGrapheme(&front, 0, 1, long_emoji);
}

fn liveBytes(failing: *const std.testing.FailingAllocator) usize {
    return failing.allocated_bytes - failing.freed_bytes;
}

test "overwriting a long grapheme keeps overflow storage bounded" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const alloc = failing.allocator();

    var back: Screen = try .init(alloc, 80, 24);
    defer back.deinit(alloc);
    var front: Screen = try .init(alloc, 80, 24);
    defer front.deinit(alloc);
    const init_bytes = liveBytes(&failing);

    // A long grapheme which stays live must survive every compaction
    const kept = "a grapheme which stays on screen";
    back.cursor.col = 1;
    try back.print(kept, 1, false);

    var buf: [32]u8 = undefined;
    for (0..20_000) |i| {
        const grapheme = try std.mem.print(&buf, "long-grapheme-{d:0>8}", .{i});
        back.cursor.col = 0;
        try back.print(grapheme, 1, false);
        try back.copyTo(alloc, &front);
        try expectCellGrapheme(&front, 0, 0, grapheme);
        try std.testing.expect(back.overflow.items.len <= 64);
        try std.testing.expect(front.overflow.items.len <= 64);
    }
    try expectCellGrapheme(&back, 1, 0, kept);
    try expectCellGrapheme(&front, 1, 0, kept);
    try std.testing.expect(liveBytes(&failing) - init_bytes < 16 * 1024);
}

test "redrawing a screen of long graphemes keeps overflow storage bounded" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    const alloc = failing.allocator();
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}";

    var back: Screen = try .init(alloc, 80, 24);
    defer back.deinit(alloc);
    var front: Screen = try .init(alloc, 80, 24);
    defer front.deinit(alloc);
    const init_bytes = liveBytes(&failing);

    for (0..500) |i| {
        // Alternate between clearing first and redrawing in place
        if (i % 2 == 0) back.eraseAll();
        for (0..24) |row| {
            back.cursor = .{ .row = @intCast(row) };
            for (0..40) |_| try back.print(family, 2, false);
        }
        try back.copyTo(alloc, &front);
        try std.testing.expect(back.overflow.items.len <= 2 * back.buf.len);
        // The front screen already holds these bytes, so nothing is appended
        try std.testing.expectEqual(@as(usize, 960), front.overflow.items.len);
    }
    try expectCellGrapheme(&front, 78, 23, family);
    try std.testing.expect(liveBytes(&failing) - init_bytes < 256 * 1024);
}

test "print and printAscii wrap ASCII at the same boundaries" {
    var a: Screen = try .init(std.testing.allocator, 5, 4);
    defer a.deinit(std.testing.allocator);
    var b: Screen = try .init(std.testing.allocator, 5, 4);
    defer b.deinit(std.testing.allocator);

    a.cursor.style = .{ .fg = .{ .index = 3 }, .italic = true };
    b.cursor.style = a.cursor.style;

    const input = "abcdefghij";
    for (input) |ch| try a.print(&.{ch}, 1, true);
    try b.printAscii(input, true);

    try std.testing.expectEqual(a.cursor.row, b.cursor.row);
    try std.testing.expectEqual(a.cursor.col, b.cursor.col);
    try std.testing.expectEqual(a.cursor.pending_wrap, b.cursor.pending_wrap);
    try std.testing.expect(a.cursor.pending_wrap);
    for (0..4) |row| {
        for (0..5) |col| {
            const ca = a.readCell(col, row).?;
            const cb = b.readCell(col, row).?;
            try std.testing.expectEqualStrings(ca.char.grapheme, cb.char.grapheme);
            try std.testing.expect(ca.style.eql(cb.style));
        }
    }

    // Without autowrap, text past the right edge is dropped by both paths.
    var no_wrap_print: Screen = try .init(std.testing.allocator, 5, 2);
    defer no_wrap_print.deinit(std.testing.allocator);
    var no_wrap_ascii: Screen = try .init(std.testing.allocator, 5, 2);
    defer no_wrap_ascii.deinit(std.testing.allocator);
    for ("abcdefg") |ch| try no_wrap_print.print(&.{ch}, 1, false);
    try no_wrap_ascii.printAscii("abcdefg", false);
    try std.testing.expectEqual(no_wrap_print.cursor.col, no_wrap_ascii.cursor.col);
    try std.testing.expectEqual(no_wrap_print.cursor.row, no_wrap_ascii.cursor.row);
    try std.testing.expect(!no_wrap_ascii.cursor.pending_wrap);
    for (0..5) |col| {
        try expectCellGrapheme(&no_wrap_ascii, col, 0, no_wrap_print.readCell(col, 0).?.char.grapheme);
    }
}

test "UTF-8 print wrap boundaries" {
    var screen: Screen = try .init(std.testing.allocator, 4, 4);
    defer screen.deinit(std.testing.allocator);

    // A two-byte, width-1 grapheme at the right edge sets pending wrap.
    screen.cursor.col = 3;
    try screen.print("\u{00E9}", 1, true);
    try std.testing.expect(screen.cursor.pending_wrap);
    try std.testing.expectEqual(@as(u16, 4), screen.cursor.col);
    try screen.print("x", 1, true);
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.col);
    try expectCellGrapheme(&screen, 3, 0, "\u{00E9}");
    try expectCellGrapheme(&screen, 0, 1, "x");

    // A width-2 grapheme ending at the right edge sets pending wrap too.
    var wide: Screen = try .init(std.testing.allocator, 4, 2);
    defer wide.deinit(std.testing.allocator);
    try wide.print("\u{4E2D}", 2, true);
    try std.testing.expect(!wide.cursor.pending_wrap);
    try wide.print("\u{6587}", 2, true);
    try std.testing.expect(wide.cursor.pending_wrap);
    try std.testing.expectEqual(@as(u16, 4), wide.cursor.col);
    try wide.print("a", 1, true);
    try std.testing.expectEqual(@as(u16, 1), wide.cursor.row);
    try std.testing.expectEqual(@as(u16, 1), wide.cursor.col);
}

test "printAscii resets to the scrolling region left on pending wrap" {
    var screen: Screen = try .init(std.testing.allocator, 6, 4);
    defer screen.deinit(std.testing.allocator);
    screen.scrolling_region = .{ .top = 0, .bottom = 2, .left = 1, .right = 4 };
    screen.cursor = .{ .row = 0, .col = 4, .pending_wrap = true };
    try screen.printAscii("X", true);
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
    try expectCellGrapheme(&screen, 1, 1, "X");
}

test "DECSTBM deleteLine shifts and erases inside the scrolling region" {
    var screen: Screen = try .init(std.testing.allocator, 4, 5);
    defer screen.deinit(std.testing.allocator);
    fillTestScreen(&screen);
    screen.scrolling_region = .{ .top = 1, .bottom = 3, .left = 0, .right = 3 };
    screen.cursor = .{ .row = 3, .col = 0, .style = .{ .bg = .{ .index = 4 } } };

    try screen.deleteLine(1);

    for (0..4) |col| {
        try expectCellGrapheme(&screen, col, 0, &[_]u8{'a' + @as(u8, @intCast(col))});
        try expectCellGrapheme(&screen, col, 1, &[_]u8{'i' + @as(u8, @intCast(col))});
        try expectCellGrapheme(&screen, col, 2, &[_]u8{'m' + @as(u8, @intCast(col))});
        try expectCellGrapheme(&screen, col, 3, " ");
        try expectCellGrapheme(&screen, col, 4, &[_]u8{'q' + @as(u8, @intCast(col))});
    }
    const erased = screen.readCell(2, 3).?;
    try std.testing.expect(erased.style.bg.eql(.{ .index = 4 }));
    try std.testing.expect(!erased.style.bold);
    try std.testing.expect(!screen.cursor.pending_wrap);
}

test "DECSTBM insertLine shifts and erases inside the scrolling region" {
    var screen: Screen = try .init(std.testing.allocator, 4, 5);
    defer screen.deinit(std.testing.allocator);
    fillTestScreen(&screen);
    screen.scrolling_region = .{ .top = 1, .bottom = 3, .left = 0, .right = 3 };
    screen.cursor = .{ .row = 1, .col = 0, .style = .{ .bg = .{ .index = 6 } } };

    try screen.insertLine(1);

    for (0..4) |col| {
        try expectCellGrapheme(&screen, col, 0, &[_]u8{'a' + @as(u8, @intCast(col))});
        try expectCellGrapheme(&screen, col, 1, " ");
        try expectCellGrapheme(&screen, col, 2, &[_]u8{'e' + @as(u8, @intCast(col))});
        try expectCellGrapheme(&screen, col, 3, &[_]u8{'i' + @as(u8, @intCast(col))});
        try expectCellGrapheme(&screen, col, 4, &[_]u8{'q' + @as(u8, @intCast(col))});
    }
    try std.testing.expect(screen.readCell(0, 1).?.style.bg.eql(.{ .index = 6 }));

    // Inserting at the bottom of the region is a no-op except for dirtying it.
    fillTestScreen(&screen);
    screen.cursor.row = 3;
    try screen.insertLine(1);
    for (0..4) |col| {
        try expectCellGrapheme(&screen, col, 3, &[_]u8{'m' + @as(u8, @intCast(col))});
    }
    try std.testing.expect(screen.buf[3 * 4].dirty);
}

test "DECSTBM scrollDown preserves cursor and restores region columns" {
    var screen: Screen = try .init(std.testing.allocator, 4, 5);
    defer screen.deinit(std.testing.allocator);
    fillTestScreen(&screen);
    screen.scrolling_region = .{ .top = 1, .bottom = 3, .left = 1, .right = 2 };
    screen.cursor = .{
        .row = 2,
        .col = 2,
        .pending_wrap = true,
        .style = .{ .bg = .{ .index = 5 } },
    };

    try screen.scrollDown(1);

    // Only columns 1 and 2 scroll; column 0 and 3 keep their content.
    for (0..4) |col| {
        try expectCellGrapheme(&screen, col, 0, &[_]u8{'a' + @as(u8, @intCast(col))});
        try expectCellGrapheme(&screen, col, 4, &[_]u8{'q' + @as(u8, @intCast(col))});
    }
    try expectCellGrapheme(&screen, 0, 1, "e");
    try expectCellGrapheme(&screen, 1, 1, " ");
    try expectCellGrapheme(&screen, 2, 1, " ");
    try expectCellGrapheme(&screen, 3, 1, "h");
    try expectCellGrapheme(&screen, 0, 2, "i");
    try expectCellGrapheme(&screen, 1, 2, "f");
    try expectCellGrapheme(&screen, 2, 2, "g");
    try expectCellGrapheme(&screen, 3, 2, "l");
    try expectCellGrapheme(&screen, 0, 3, "m");
    try expectCellGrapheme(&screen, 1, 3, "j");
    try expectCellGrapheme(&screen, 2, 3, "k");
    try expectCellGrapheme(&screen, 3, 3, "p");
    try std.testing.expect(screen.readCell(1, 1).?.style.bg.eql(.{ .index = 5 }));

    try std.testing.expectEqual(@as(u16, 2), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
    try std.testing.expect(screen.cursor.pending_wrap);
}
