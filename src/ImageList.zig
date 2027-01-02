//! The images of a frame, in the order they are drawn.
//!
//! Cells drawn after an image hide the parts of it below them. Images do not hide each other: the
//! terminal blends them. An image is drawn over the ones added before it, unless its z-index is
//! lower.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Cell = @import("Cell.zig");

const ImageList = @This();

pub const Area = struct {
    row: usize,
    col: usize,
    rows: usize,
    cols: usize,

    pub fn overlap(self: Area, other: Area) ?Area {
        const row = @max(self.row, other.row);
        const col = @max(self.col, other.col);
        const end_row = @min(self.row + self.rows, other.row + other.rows);
        const end_col = @min(self.col + self.cols, other.col + other.cols);
        if (row >= end_row or col >= end_col) return null;
        return .{ .row = row, .col = col, .rows = end_row - row, .cols = end_col - col };
    }
};

pub const Pixels = struct {
    width: u16 = 0,
    height: u16 = 0,
};

/// A part of an image, in pixels. A width or height of 0 is the rest of the image.
pub const Source = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,
};

/// How the terminal determines the size of an image on screen
pub const Sizing = enum {
    /// Stretched to the rows and columns
    cells,
    /// Scaled to the rows
    rows,
    /// Scaled to the columns
    cols,
    /// One image pixel per screen pixel
    natural,
};

pub const Entry = struct {
    img_id: u32,
    /// The top left cell. It can be outside the screen.
    row: i32 = 0,
    col: i32 = 0,
    /// The cells covered by the whole image
    rows: u16 = 1,
    cols: u16 = 1,
    /// Needed to show a part of the image when the rest is hidden
    source: Source = .{},
    /// Whether `source` is the entire image
    whole: bool = false,
    sizing: Sizing = .cells,
    /// The size of a cell. Needed to show a part of an image that is not sized in `cells`.
    cell_size: Pixels = .{},
    /// Pixels between the top left of the cell and of the image
    offset: struct { x: u16 = 0, y: u16 = 0 } = .{},
    /// Below 0, the image is beneath text, and cells with the default background do not hide it
    z_index: i32 = 0,
    /// Draw with Unicode placeholders
    placeholder: bool = false,
    /// The only cells of the screen to draw on
    clip: ?Area = null,
    /// The z-index sent to the terminal. `frame` sets it.
    drawn_z: i32 = 0,

    /// The cells of the screen covered by the image
    fn area(self: *const Entry) ?Area {
        const end_row = @as(i64, self.row) + self.rows;
        const end_col = @as(i64, self.col) + self.cols;
        if (end_row <= 0 or end_col <= 0) return null;
        const row: usize = @intCast(@max(0, self.row));
        const col: usize = @intCast(@max(0, self.col));
        const all: Area = .{
            .row = row,
            .col = col,
            .rows = @as(usize, @intCast(end_row)) - row,
            .cols = @as(usize, @intCast(end_col)) - col,
        };
        return if (self.clip) |clip| all.overlap(clip) else all;
    }

    /// The part of the image over `part` of the screen, or null when it can't be drawn alone
    fn crop(self: *const Entry, part: Area) ?Piece {
        const top: usize = @intCast(@as(i64, @intCast(part.row)) - self.row);
        const left: usize = @intCast(@as(i64, @intCast(part.col)) - self.col);
        var piece: Piece = .{
            .img_id = self.img_id,
            .row = @intCast(part.row),
            .col = @intCast(part.col),
            .rows = @intCast(part.rows),
            .cols = @intCast(part.cols),
            .source = self.source,
            .sizing = self.sizing,
            .offset_x = if (left == 0) self.offset.x else 0,
            .offset_y = if (top == 0) self.offset.y else 0,
            .z_index = self.drawn_z,
        };
        if (part.rows != self.rows) {
            const span = self.pixelSpan(.vertical, top, top + part.rows) orelse return null;
            piece.source.y = self.source.y + span[0];
            piece.source.height = span[1];
        }
        if (part.cols != self.cols) {
            const span = self.pixelSpan(.horizontal, left, left + part.cols) orelse return null;
            piece.source.x = self.source.x + span[0];
            piece.source.width = span[1];
        }
        if (self.whole and part.rows == self.rows and part.cols == self.cols) piece.source = .{};
        return piece;
    }

    /// The first pixel and the pixel count of the source over the cells from `start` to `end`
    fn pixelSpan(self: *const Entry, comptime axis: enum { vertical, horizontal }, start: usize, end: usize) ?[2]u16 {
        const vertical = axis == .vertical;
        const size: u64 = if (vertical) self.source.height else self.source.width;
        const cells: u64 = if (vertical) self.rows else self.cols;
        const cell: u64 = if (vertical) self.cell_size.height else self.cell_size.width;
        const other_cell: u64 = if (vertical) self.cell_size.width else self.cell_size.height;
        const offset: u64 = if (vertical) self.offset.y else self.offset.x;
        if (size == 0) return null;
        // Source pixels per cell, as a fraction
        const num: u64, const den: u64 = switch (self.sizing) {
            .cells => .{ size, cells },
            .natural => .{ cell, 1 },
            .rows => if (vertical) .{ size, cells } else .{
                @as(u64, self.source.height) * cell,
                @as(u64, self.rows) * other_cell,
            },
            .cols => if (!vertical) .{ size, cells } else .{
                @as(u64, self.source.width) * cell,
                @as(u64, self.cols) * other_cell,
            },
        };
        if (num == 0 or den == 0) return null;
        const shift = if (self.sizing == .natural) offset else 0;
        const first = @min(size - 1, start * num / den -| shift);
        const last = std.math.clamp(end * num / den -| shift, first + 1, size);
        return .{ @intCast(first), @intCast(last - first) };
    }
};

/// A visible rectangle of an image, drawn as one placement
pub const Piece = struct {
    img_id: u32,
    row: u16,
    col: u16,
    rows: u16,
    cols: u16,
    source: Source,
    sizing: Sizing,
    offset_x: u16,
    offset_y: u16,
    z_index: i32,
};

/// The frame to draw. Valid until the list or the screen changes.
pub const Frame = struct {
    pieces: []const Piece,
    /// For each cell, 1 more than the index of the entry with a placeholder there, or 0 for none.
    /// Empty without placeholders.
    placeholders: []const u32,
};

/// The allocator of the screen. The default can't allocate.
alloc: Allocator = .failing,
entries: std.ArrayList(Entry) = .empty,
/// For each cell, how many of the first entries it hides. All 0 while there are no entries, and
/// empty until the first one.
hidden: []u32 = &.{},
/// For each cell, how many of the first entries are removed from it, also the ones beneath text.
/// Allocated with `hidden`.
erased: []u32 = &.{},

pieces: std.ArrayList(Piece) = .empty,
placeholders: []u32 = &.{},
/// The pieces that can still grow down, one per run of visible cells in the last row
open: std.ArrayList(Area) = .empty,
/// Scratch for `visibleParts`: the indexes in `open` of the runs of the previous and current row,
/// by column
above: std.ArrayList(usize) = .empty,
below: std.ArrayList(usize) = .empty,
/// Scratch for `separate`
ranked: std.ArrayList(Ranked) = .empty,
/// Scratch for `prune`: how many of the entries before each index are kept
kept_before: std.ArrayList(u32) = .empty,

/// An entry on screen, to be ordered by z-index
const Ranked = struct {
    z_index: i32,
    index: usize,
    area: Area,

    fn lessThan(_: void, a: Ranked, b: Ranked) bool {
        return a.z_index < b.z_index or (a.z_index == b.z_index and a.index < b.index);
    }
};

pub fn deinit(self: *ImageList) void {
    self.entries.deinit(self.alloc);
    self.pieces.deinit(self.alloc);
    self.open.deinit(self.alloc);
    self.above.deinit(self.alloc);
    self.below.deinit(self.alloc);
    self.ranked.deinit(self.alloc);
    self.kept_before.deinit(self.alloc);
    self.alloc.free(self.hidden);
    self.alloc.free(self.erased);
    self.alloc.free(self.placeholders);
    self.* = undefined;
}

fn ensureCells(self: *ImageList, cells: usize) Allocator.Error!void {
    if (self.hidden.len == 0) {
        self.hidden = try self.alloc.alloc(u32, cells);
        @memset(self.hidden, 0);
    }
    if (self.erased.len == 0) {
        self.erased = try self.alloc.alloc(u32, cells);
        @memset(self.erased, 0);
    }
    assert(self.hidden.len == cells);
    assert(self.erased.len == cells);
}

/// Adds an image over the current cells and images of a screen with `cells` cells. It replaces the
/// same image in the same place.
pub fn add(self: *ImageList, cells: usize, entry: Entry) Allocator.Error!void {
    if (entry.img_id == 0 or entry.rows == 0 or entry.cols == 0) return;
    try self.ensureCells(cells);
    try self.entries.ensureUnusedCapacity(self.alloc, 1);
    for (self.entries.items, 0..) |*old, i| {
        if (old.img_id != entry.img_id or old.row != entry.row or old.col != entry.col or
            old.rows != entry.rows or old.cols != entry.cols or !std.meta.eql(old.clip, entry.clip)) continue;
        self.remove(i);
        break;
    }
    self.entries.appendAssumeCapacity(entry);
}

/// Removes the entry at an index
pub fn remove(self: *ImageList, index: usize) void {
    _ = self.entries.orderedRemove(index);
    for (self.hidden) |*count| count.* -= @intFromBool(count.* > index);
    for (self.erased) |*count| count.* -= @intFromBool(count.* > index);
}

pub fn clear(self: *ImageList) void {
    if (self.entries.items.len == 0) return;
    self.entries.clearRetainingCapacity();
    @memset(self.hidden, 0);
    @memset(self.erased, 0);
}

/// Hides the images below the cells from `start` to `end`. Images beneath text stay visible through
/// cells with the default background.
pub inline fn hide(self: *ImageList, start: usize, end: usize) void {
    if (self.entries.items.len == 0) return;
    @memset(self.hidden[start..end], @intCast(self.entries.items.len));
}

/// Removes all images from the cells from `start` to `end`
pub fn erase(self: *ImageList, start: usize, end: usize) void {
    if (self.entries.items.len == 0) return;
    if (end - start == self.hidden.len) return self.clear();
    self.hide(start, end);
    @memset(self.erased[start..end], @intCast(self.entries.items.len));
}

/// Copies the images over the area `from` of a screen `source_width` wide to a screen of
/// `cells` cells, `width` wide, at `row` and `col`. Removes the ones already there. `source` can be
/// this list when `row` is not below the source.
pub fn copy(
    self: *ImageList,
    cells: usize,
    width: usize,
    row: usize,
    col: usize,
    source: *const ImageList,
    source_width: usize,
    from: Area,
) Allocator.Error!void {
    if (self != source) for (0..from.rows) |i| {
        const start = (row + i) * width + col;
        self.erase(start, start + from.cols);
    };
    const count = source.entries.items.len;
    if (count == 0) return;
    try self.entries.ensureUnusedCapacity(self.alloc, count);
    try self.ensureCells(cells);
    const base = self.entries.items.len;
    // Every entry is copied, so that the indexes stay the same
    for (0..count) |i| {
        var entry = source.entries.items[i];
        const shown: Area = if (entry.area()) |area|
            area.overlap(from) orelse .{ .row = from.row, .col = from.col, .rows = 0, .cols = 0 }
        else
            .{ .row = from.row, .col = from.col, .rows = 0, .cols = 0 };
        entry.clip = .{
            .row = row + shown.row - from.row,
            .col = col + shown.col - from.col,
            .rows = shown.rows,
            .cols = shown.cols,
        };
        entry.row += @as(i32, @intCast(row)) - @as(i32, @intCast(from.row));
        entry.col += @as(i32, @intCast(col)) - @as(i32, @intCast(from.col));
        self.entries.appendAssumeCapacity(entry);
    }
    for (0..from.rows) |i| {
        const to = (row + i) * width + col;
        const old = (from.row + i) * source_width + from.col;
        for (0..from.cols) |c| {
            self.hidden[to + c] = @intCast(base + source.hidden[old + c]);
            self.erased[to + c] = @intCast(base + source.erased[old + c]);
        }
    }
}

/// Whether any cell shows the entry at an index
pub fn isVisible(self: *const ImageList, index: usize, cells: []const Cell, width: usize) bool {
    const entry = &self.entries.items[index];
    const area = visibleArea(entry, cells.len, width) orelse return false;
    for (area.row..area.row + area.rows) |row| {
        for (area.col..area.col + area.cols) |col| {
            if (self.shows(entry, index, cells, row * width + col)) return true;
        }
    }
    return false;
}

fn visibleArea(entry: *const Entry, cells: usize, width: usize) ?Area {
    if (width == 0) return null;
    const area = entry.area() orelse return null;
    return area.overlap(.{ .row = 0, .col = 0, .rows = cells / width, .cols = width });
}

inline fn shows(self: *const ImageList, entry: *const Entry, index: usize, cells: []const Cell, cell: usize) bool {
    if (self.hidden[cell] <= index) return true;
    return entry.z_index < 0 and !entry.placeholder and cells[cell].style.bg == .default and
        self.erased[cell] <= index;
}

/// Splits the images into the rectangles that `cells` leave visible. Removes entries that are not
/// visible. With `all_placeholders`, every image uses Unicode placeholders.
pub fn frame(
    self: *ImageList,
    cells: []const Cell,
    width: usize,
    all_placeholders: bool,
) Allocator.Error!Frame {
    self.pieces.clearRetainingCapacity();
    if (self.entries.items.len == 0) return .{ .pieces = &.{}, .placeholders = &.{} };
    assert(self.hidden.len == cells.len);

    var any_placeholder = false;
    for (self.entries.items) |*entry| {
        if (all_placeholders) entry.placeholder = true;
        any_placeholder = any_placeholder or entry.placeholder;
    }
    self.prune(cells, width);
    try self.separate();

    if (any_placeholder) {
        if (self.placeholders.len == 0) self.placeholders = try self.alloc.alloc(u32, cells.len);
        @memset(self.placeholders, 0);
    }
    for (self.entries.items, 0..) |*entry, i| {
        if (entry.placeholder) {
            const area = visibleArea(entry, cells.len, width) orelse continue;
            self.placePlaceholders(entry, i, cells, width, area);
        } else for (try self.visibleParts(i, cells, width)) |part| {
            const piece = entry.crop(part) orelse continue;
            try self.pieces.append(self.alloc, piece);
        }
    }
    return .{
        .pieces = self.pieces.items,
        .placeholders = if (any_placeholder) self.placeholders else &.{},
    };
}

/// Removes the entries that no cell shows
pub fn prune(self: *ImageList, cells: []const Cell, width: usize) void {
    const len = self.entries.items.len;
    if (len == 0) return;
    // Without memory for the scratch, remove one entry at a time
    self.kept_before.resize(self.alloc, len + 1) catch {
        var i = len;
        while (i > 0) {
            i -= 1;
            if (!self.isVisible(i, cells, width)) self.remove(i);
        }
        return;
    };
    // Removing later entries does not change what shows an earlier one, so every entry can be
    // checked before any is removed
    const kept_before = self.kept_before.items;
    var kept: u32 = 0;
    for (kept_before[0..len], 0..) |*before, i| {
        before.* = kept;
        kept += @intFromBool(self.isVisible(i, cells, width));
    }
    kept_before[len] = kept;
    if (kept == len) return;

    for (0..len) |i| {
        if (kept_before[i + 1] != kept_before[i]) self.entries.items[kept_before[i]] = self.entries.items[i];
    }
    self.entries.shrinkRetainingCapacity(kept);
    for (self.hidden) |*count| count.* = kept_before[count.*];
    for (self.erased) |*count| count.* = kept_before[count.*];
}

/// Separates the z-indexes of overlapping images, since terminals order images with equal z-indexes
/// by id. Negative z-indexes go down, so that the images stay beneath text.
fn separate(self: *ImageList) Allocator.Error!void {
    const entries = self.entries.items;
    self.ranked.clearRetainingCapacity();
    try self.ranked.ensureTotalCapacity(self.alloc, entries.len);
    for (entries, 0..) |*entry, i| {
        entry.drawn_z = entry.z_index;
        const area = entry.area() orelse continue;
        self.ranked.appendAssumeCapacity(.{ .z_index = entry.z_index, .index = i, .area = area });
    }
    // From bottom to top: by z-index, then in the order added
    const ranked = self.ranked.items;
    std.mem.sortUnstable(Ranked, ranked, {}, Ranked.lessThan);
    var negative: usize = 0;
    while (negative < ranked.len and ranked[negative].z_index < 0) negative += 1;

    // Each image above 0 goes over the ones below it, whose z-indexes are final by then
    for (negative..ranked.len) |i| {
        const above = &entries[ranked[i].index];
        for (ranked[negative..i]) |other| {
            const below = &entries[other.index];
            if (below.placeholder != above.placeholder) continue;
            if (ranked[i].area.overlap(other.area) == null) continue;
            above.drawn_z = @max(above.drawn_z, below.drawn_z +| 1);
        }
    }
    // Each image beneath text goes under the ones above it, from the top down
    var i = negative;
    while (i > 0) {
        i -= 1;
        const below = &entries[ranked[i].index];
        for (ranked[i + 1 .. negative]) |other| {
            const above = &entries[other.index];
            if (below.placeholder != above.placeholder) continue;
            if (ranked[i].area.overlap(other.area) == null) continue;
            below.drawn_z = @min(below.drawn_z, above.drawn_z -| 1);
        }
    }
}

fn placePlaceholders(
    self: *ImageList,
    entry: *const Entry,
    index: usize,
    cells: []const Cell,
    width: usize,
    area: Area,
) void {
    for (area.row..area.row + area.rows) |row| {
        for (area.col..area.col + area.cols) |col| {
            const cell = row * width + col;
            if (!self.shows(entry, index, cells, cell)) continue;
            const top = self.placeholders[cell];
            if (top != 0 and self.entries.items[top - 1].drawn_z > entry.drawn_z) continue;
            self.placeholders[cell] = @intCast(index + 1);
        }
    }
}

/// The rectangles of the cells that show the entry at an index. Runs of visible cells with the same
/// columns in consecutive rows are one rectangle. Valid until the next call.
pub fn visibleParts(self: *ImageList, index: usize, cells: []const Cell, width: usize) Allocator.Error![]const Area {
    self.open.clearRetainingCapacity();
    self.above.clearRetainingCapacity();
    const entry = &self.entries.items[index];
    const area = visibleArea(entry, cells.len, width) orelse return &.{};
    const end = area.col + area.cols;
    for (area.row..area.row + area.rows) |row| {
        self.below.clearRetainingCapacity();
        // The next run of `above` that can grow into this row
        var next: usize = 0;
        // Above text, only `hidden` matters, and most rows have nothing over them
        if (entry.z_index >= 0 and allShown(self.hidden[row * width + area.col ..][0..area.cols], index)) {
            try self.addRun(row, area.col, area.cols, &next);
        } else {
            var col = area.col;
            // The cell that ends a run is hidden, so the increment skips it
            while (col < end) : (col += 1) {
                if (!self.shows(entry, index, cells, row * width + col)) continue;
                const start = col;
                col += 1;
                while (col < end and self.shows(entry, index, cells, row * width + col)) col += 1;
                try self.addRun(row, start, col - start, &next);
            }
        }
        std.mem.swap(std.ArrayList(usize), &self.above, &self.below);
    }
    return self.open.items;
}

fn allShown(hidden: []const u32, index: usize) bool {
    var most: u32 = 0;
    for (hidden) |count| most = @max(most, count);
    return most <= index;
}

/// Grows the piece of the previous row with the same columns, or starts a new one. Runs of a row
/// must be added from left to right.
fn addRun(self: *ImageList, row: usize, col: usize, cols: usize, next: *usize) Allocator.Error!void {
    const above = self.above.items;
    const open = self.open.items;
    while (next.* < above.len and open[above[next.*]].col < col) next.* += 1;
    if (next.* < above.len) {
        const piece = &open[above[next.*]];
        if (piece.col == col and piece.cols == cols) {
            piece.rows += 1;
            return self.below.append(self.alloc, above[next.*]);
        }
    }
    try self.below.append(self.alloc, open.len);
    try self.open.append(self.alloc, .{ .row = row, .col = col, .rows = 1, .cols = cols });
}

const testing = std.testing;

fn testList(cells: usize) !ImageList {
    var list: ImageList = .{ .alloc = testing.allocator };
    errdefer list.deinit();
    try list.ensureCells(cells);
    return list;
}

test "frame: cells hide the part of an image below them" {
    const cells: [80]Cell = @splat(.{});
    var list = try testList(80);
    defer list.deinit();
    try list.add(80, .{
        .img_id = 1,
        .row = 1,
        .col = 1,
        .rows = 6,
        .cols = 8,
        .source = .{ .width = 80, .height = 120 },
    });
    try testing.expectEqual(1, (try list.frame(&cells, 10, false)).pieces.len);

    for (3..5) |row| list.hide(row * 10 + 3, row * 10 + 6);
    const pieces = (try list.frame(&cells, 10, false)).pieces;
    const want = [_][8]u16{
        .{ 1, 1, 2, 8, 0, 0, 80, 40 },
        .{ 3, 1, 2, 2, 0, 40, 20, 40 },
        .{ 3, 6, 2, 3, 50, 40, 30, 40 },
        .{ 5, 1, 2, 8, 0, 80, 80, 40 },
    };
    try testing.expectEqual(want.len, pieces.len);
    for (want, pieces) |w, p| {
        try testing.expectEqual(w, [_]u16{
            p.row, p.col, p.rows, p.cols, p.source.x, p.source.y, p.source.width, p.source.height,
        });
    }
}

test "frame: a hidden image is removed and the others keep their hidden cells" {
    const cells: [4]Cell = @splat(.{});
    var list = try testList(4);
    defer list.deinit();
    try list.add(4, .{ .img_id = 1 });
    list.hide(0, 1);
    try list.add(4, .{ .img_id = 2, .cols = 4, .source = .{ .width = 40, .height = 20 } });
    list.hide(3, 4);
    const pieces = (try list.frame(&cells, 4, false)).pieces;
    try testing.expectEqual(1, list.entries.items.len);
    try testing.expectEqual(1, pieces.len);
    try testing.expectEqual(2, pieces[0].img_id);
    try testing.expectEqual(3, pieces[0].cols);
}

test "frame: a later image is over an earlier one with the same z-index" {
    const cells: [4]Cell = @splat(.{});
    const cases = [_]struct { z: []const i32, want: []const i32 }{
        .{ .z = &.{ 0, 0, 0, -3 }, .want = &.{ 0, 1, 2, -3 } },
        .{ .z = &.{ 1, 0, 0 }, .want = &.{ 2, 0, 1 } },
        .{ .z = &.{ -1, -1, -1 }, .want = &.{ -3, -2, -1 } },
        .{ .z = &.{ -1, -1, -2, 0 }, .want = &.{ -2, -1, -3, 0 } },
    };
    for (cases) |case| {
        var list = try testList(4);
        defer list.deinit();
        for (case.z, 0..) |z, i| try list.add(4, .{ .img_id = @intCast(9 - i), .cols = 4, .z_index = z });
        const pieces = (try list.frame(&cells, 4, false)).pieces;
        try testing.expectEqual(case.want.len, pieces.len);
        for (case.want, pieces) |want, piece| try testing.expectEqual(want, piece.z_index);
    }
}

test "frame: only cells with a background hide an image beneath text" {
    var cells: [3]Cell = @splat(.{});
    var list = try testList(3);
    defer list.deinit();
    try list.add(3, .{ .img_id = 1, .cols = 3, .z_index = -1, .source = .{ .width = 30, .height = 20 } });
    list.hide(0, 3);
    cells[2].style.bg = .{ .index = 1 };
    const pieces = (try list.frame(&cells, 3, false)).pieces;
    try testing.expectEqual(1, pieces.len);
    try testing.expectEqual(2, pieces[0].cols);
}

test "crop: keeps the scale of images not stretched to cells" {
    const part: Area = .{ .row = 2, .col = 0, .rows = 2, .cols = 5 };
    const cell_size: Pixels = .{ .width = 10, .height = 20 };
    const cases = [_]struct { entry: Entry, y: u16, height: u16 }{
        .{
            .entry = .{ .img_id = 1, .sizing = .natural, .source = .{ .width = 50, .height = 75 } },
            .y = 40,
            .height = 35,
        },
        .{
            .entry = .{
                .img_id = 1,
                .sizing = .natural,
                .offset = .{ .y = 5 },
                .source = .{ .width = 50, .height = 75 },
            },
            .y = 35,
            .height = 40,
        },
        .{
            .entry = .{ .img_id = 1, .sizing = .cols, .source = .{ .width = 100, .height = 150 } },
            .y = 80,
            .height = 70,
        },
    };
    for (cases) |case| {
        var entry = case.entry;
        entry.rows = 5;
        entry.cols = 5;
        entry.cell_size = cell_size;
        const piece = entry.crop(part).?;
        try testing.expectEqual(case.y, piece.source.y);
        try testing.expectEqual(case.height, piece.source.height);
        try testing.expectEqual(entry.sizing, piece.sizing);
    }
    const unknown: Entry = .{ .img_id = 1, .rows = 5, .cols = 5 };
    try testing.expectEqual(null, unknown.crop(part));
}

test "frame: pieces cover the visible cells once" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    const width = 12;
    const cells: [width * 10]Cell = @splat(.{});
    for (0..200) |_| {
        var list = try testList(cells.len);
        defer list.deinit();
        for (1..5) |id| {
            const row = random.intRangeAtMost(i32, -3, 9);
            const col = random.intRangeAtMost(i32, -3, 11);
            const size: [2]u16 = .{ random.intRangeAtMost(u16, 1, 8), random.intRangeAtMost(u16, 1, 8) };
            try list.add(cells.len, .{
                .img_id = @intCast(id),
                .row = row,
                .col = col,
                .rows = size[0],
                .cols = size[1],
                .source = .{ .width = 100, .height = 100 },
            });
            for (0..random.uintLessThan(usize, 12)) |_| {
                const start = random.uintLessThan(usize, cells.len);
                list.hide(start, @min(cells.len, (start / width + 1) * width, start + 5));
            }
        }
        const pieces = (try list.frame(&cells, width, false)).pieces;
        for (list.entries.items, 0..) |*entry, i| {
            for (0..cells.len) |cell| {
                const row = cell / width;
                const col = cell % width;
                var count: usize = 0;
                for (pieces) |p| {
                    if (p.img_id != entry.img_id) continue;
                    const in_rows = row >= p.row and row < p.row + p.rows;
                    count += @intFromBool(in_rows and col >= p.col and col < p.col + p.cols);
                }
                const inside = if (entry.area()) |a|
                    a.overlap(.{ .row = row, .col = col, .rows = 1, .cols = 1 }) != null
                else
                    false;
                try testing.expectEqual(@intFromBool(inside and list.hidden[cell] <= i), count);
            }
        }
    }
}

test "copy: moves images with the cells over them" {
    const cells: [12]Cell = @splat(.{});
    var source = try testList(12);
    defer source.deinit();
    try source.add(12, .{ .img_id = 1, .rows = 3, .cols = 4, .source = .{ .width = 40, .height = 60 } });
    source.hide(5, 6);
    var list = try testList(12);
    defer list.deinit();
    try list.add(12, .{ .img_id = 2, .rows = 3, .cols = 4, .source = .{ .width = 40, .height = 60 } });
    try list.copy(12, 4, 0, 0, &source, 4, .{ .row = 1, .col = 0, .rows = 1, .cols = 4 });
    const pieces = (try list.frame(&cells, 4, false)).pieces;
    try testing.expectEqual(3, pieces.len);
    try testing.expectEqual(2, pieces[0].img_id);
    try testing.expectEqual(1, pieces[0].row);
    for ([_][3]u16{ .{ 0, 1, 20 }, .{ 2, 2, 20 } }, pieces[1..]) |w, p| {
        try testing.expectEqual(1, p.img_id);
        try testing.expectEqual(0, p.row);
        try testing.expectEqual(w[0], p.col);
        try testing.expectEqual(w[1], p.cols);
        try testing.expectEqual(w[2], p.source.y);
    }
}

test "frame: a chain of overlapping images beneath text" {
    const cells: [40]Cell = @splat(.{});
    var list = try testList(40);
    defer list.deinit();
    // Each image overlaps the next, and later ones are above
    for (0..32) |i| try list.add(40, .{ .img_id = @intCast(i + 1), .col = @intCast(i), .cols = 2, .z_index = -1 });
    _ = try list.frame(&cells, 40, false);
    for (list.entries.items, 0..) |entry, i| try testing.expectEqual(@as(i32, @intCast(i)) - 32, entry.drawn_z);
}

test "frame: separated z-indexes saturate" {
    const cells: [4]Cell = @splat(.{});
    const min = std.math.minInt(i32);
    const max = std.math.maxInt(i32);
    const cases = [_]struct { z: []const i32, want: []const i32 }{
        .{ .z = &.{ min, min, min + 1 }, .want = &.{ min, min, min + 1 } },
        .{ .z = &.{ max, max - 1, max }, .want = &.{ max, max - 1, max } },
    };
    for (cases) |case| {
        var list = try testList(4);
        defer list.deinit();
        for (case.z, 0..) |z, i| try list.add(4, .{ .img_id = @intCast(i + 1), .cols = 4, .z_index = z });
        _ = try list.frame(&cells, 4, false);
        for (case.want, list.entries.items) |want, entry| try testing.expectEqual(want, entry.drawn_z);
    }
}

test "prune: removes the same entries and cells as removing one at a time" {
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    const width = 8;
    var cells: [width * 6]Cell = @splat(.{});
    for (&cells) |*cell| {
        if (random.boolean()) cell.style.bg = .{ .index = 1 };
    }
    for (0..200) |_| {
        var lists: [2]ImageList = .{ try testList(cells.len), try testList(cells.len) };
        defer for (&lists) |*list| list.deinit();
        for (1..9) |id| {
            const entry: Entry = .{
                .img_id = @intCast(id),
                .row = random.intRangeAtMost(i32, -2, 6),
                .col = random.intRangeAtMost(i32, -2, 8),
                .cols = random.intRangeAtMost(u16, 1, 3),
                .z_index = random.intRangeAtMost(i32, -1, 0),
            };
            const start = random.uintLessThan(usize, cells.len);
            const end = random.intRangeAtMost(usize, start, cells.len);
            const erase_cells = random.uintLessThan(u8, 4) == 0 and end - start < cells.len;
            for (&lists) |*list| {
                try list.add(cells.len, entry);
                if (erase_cells) list.erase(start, end) else list.hide(start, end);
            }
        }
        lists[0].prune(&cells, width);
        var i = lists[1].entries.items.len;
        while (i > 0) {
            i -= 1;
            if (!lists[1].isVisible(i, &cells, width)) lists[1].remove(i);
        }
        try testing.expectEqualDeep(lists[1].entries.items, lists[0].entries.items);
        try testing.expectEqualSlices(u32, lists[1].hidden, lists[0].hidden);
        try testing.expectEqualSlices(u32, lists[1].erased, lists[0].erased);
    }
}
