//! Images drawn over cells that show another image

const std = @import("std");

const Image = @import("Image.zig");

const StackedImages = @This();

const capacity = 32;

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

pub const Entry = struct {
    /// The first covered cell in the screen
    row: u16,
    col: u16,
    placement: Image.Placement,

    /// The cells covered by the image
    pub fn area(self: Entry) Area {
        const size = self.placement.options.size;
        return .{
            .row = self.row,
            .col = self.col,
            .rows = @max(1, if (size) |s| s.rows orelse 1 else 1),
            .cols = @max(1, if (size) |s| s.cols orelse 1 else 1),
        };
    }
};

buf: [capacity]Entry = undefined,
len: u8 = 0,

pub fn items(self: *const StackedImages) []const Entry {
    return self.buf[0..self.len];
}

/// Returns false when there is no room, or when an image already starts at the cell.
pub fn add(self: *StackedImages, row: usize, col: usize, placement: Image.Placement) bool {
    if (self.len == capacity or self.get(row, col) != null) return false;
    self.buf[self.len] = .{ .row = @intCast(row), .col = @intCast(col), .placement = placement };
    self.len += 1;
    return true;
}

/// The image that starts at a cell
pub fn get(self: *const StackedImages, row: usize, col: usize) ?Image.Placement {
    for (self.items()) |entry| {
        if (entry.row == row and entry.col == col) return entry.placement;
    }
    return null;
}

/// Removes the parts of images over `area`.
pub fn remove(self: *StackedImages, area: Area) void {
    var i: usize = 0;
    var count: usize = self.len;
    while (i < count) {
        const entry = self.buf[i];
        const all = entry.area();
        const covered = all.overlap(area) orelse {
            i += 1;
            continue;
        };
        // Keep the added parts after the entries that are still to be checked
        count -= 1;
        self.len -= 1;
        self.buf[i] = self.buf[count];
        self.buf[count] = self.buf[self.len];

        const end_row = covered.row + covered.rows;
        const end_col = covered.col + covered.cols;
        const parts = [_]Area{
            .{ .row = all.row, .col = all.col, .rows = covered.row - all.row, .cols = all.cols },
            .{ .row = covered.row, .col = all.col, .rows = covered.rows, .cols = covered.col - all.col },
            .{ .row = covered.row, .col = end_col, .rows = covered.rows, .cols = all.col + all.cols - end_col },
            .{ .row = end_row, .col = all.col, .rows = all.row + all.rows - end_row, .cols = all.cols },
        };
        for (parts) |part| {
            if (part.rows > 0 and part.cols > 0) self.addPart(entry, part, part.row, part.col);
        }
    }
}

/// Replaces the images over an area the size of `from`, starting at `row` and `col`, with the ones
/// `source` has over `from`.
pub fn copy(self: *StackedImages, row: usize, col: usize, source: StackedImages, from: Area) void {
    self.remove(.{ .row = row, .col = col, .rows = from.rows, .cols = from.cols });
    for (source.items()) |entry| {
        const part = entry.area().overlap(from) orelse continue;
        self.addPart(entry, part, row + part.row - from.row, col + part.col - from.col);
    }
}

/// Adds the part of an entry over `part`, at `row` and `col`.
fn addPart(self: *StackedImages, entry: Entry, part: Area, row: usize, col: usize) void {
    const all = entry.area();
    const placement = if (std.meta.eql(part, all))
        entry.placement
    else
        entry.placement.crop(part.row - all.row, part.col - all.col, part.rows, part.cols) orelse return;
    _ = self.add(row, col, placement);
}

fn testImage(id: u32, rows: u16, cols: u16) Image.Placement {
    return .{ .img_id = id, .options = .{ .scale = .fill, .size = .{ .rows = rows, .cols = cols } } };
}

test "remove: keeps the parts over other cells" {
    var stacked: StackedImages = .{};
    for ([_]usize{ 0, 4, 8 }) |col| try std.testing.expect(stacked.add(0, col, testImage(1, 1, 4)));
    stacked.remove(.{ .row = 0, .col = 5, .rows = 1, .cols = 4 });
    try std.testing.expectEqual(3, stacked.items().len);
    try std.testing.expectEqual(4, stacked.get(0, 0).?.options.size.?.cols);
    try std.testing.expectEqual(1, stacked.get(0, 4).?.options.size.?.cols);
    try std.testing.expectEqual(3, stacked.get(0, 9).?.options.size.?.cols);
    stacked.remove(.{ .row = 0, .col = 0, .rows = 1, .cols = 12 });
    try std.testing.expectEqual(0, stacked.items().len);
}

test "remove: keeps part of an image without a row count" {
    var stacked: StackedImages = .{};
    const image: Image.Placement = .{ .img_id = 1, .options = .{ .scale = .fill, .size = .{ .cols = 4 } } };
    try std.testing.expect(stacked.add(0, 0, image));
    stacked.remove(.{ .row = 0, .col = 0, .rows = 1, .cols = 1 });
    try std.testing.expectEqual(3, stacked.get(0, 1).?.options.size.?.cols);
}

test "remove: covers the same cells as removing them one at a time" {
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    for (0..200) |_| {
        var stacked: StackedImages = .{};
        var want: [8][8]u32 = @splat(@splat(0));
        for (0..3) |i| {
            // One image in each third of the screen, so that no two overlap
            const row = random.uintLessThan(u16, 5);
            const rows = random.intRangeAtMost(u16, 1, 8 - row);
            const col: u16 = @intCast(i * 2);
            try std.testing.expect(stacked.add(row, col, testImage(@intCast(i + 1), rows, 2)));
            for (want[row..][0..rows]) |*cells| @memset(cells[col..][0..2], @intCast(i + 1));
        }
        for (0..2) |_| {
            const row = random.uintLessThan(usize, 8);
            const col = random.uintLessThan(usize, 8);
            const area: Area = .{
                .row = row,
                .col = col,
                .rows = random.intRangeAtMost(usize, 1, 8 - row),
                .cols = random.intRangeAtMost(usize, 1, 8 - col),
            };
            stacked.remove(area);
            for (want[row..][0..area.rows]) |*cells| @memset(cells[col..][0..area.cols], 0);
        }
        var got: [8][8]u32 = @splat(@splat(0));
        for (stacked.items()) |entry| {
            const area = entry.area();
            for (got[area.row..][0..area.rows]) |*cells| for (cells[area.col..][0..area.cols]) |*cell| {
                try std.testing.expectEqual(0, cell.*);
                cell.* = entry.placement.img_id;
            };
        }
        try std.testing.expectEqual(want, got);
    }
}

test "copy: moves the part of a tall image inside the area" {
    var source: StackedImages = .{};
    try std.testing.expect(source.add(1, 1, testImage(1, 6, 2)));
    var stacked: StackedImages = .{};
    try std.testing.expect(stacked.add(0, 0, testImage(2, 8, 1)));
    stacked.copy(2, 0, source, .{ .row = 3, .col = 0, .rows = 3, .cols = 2 });
    try std.testing.expectEqual(3, stacked.items().len);
    try std.testing.expectEqual(2, stacked.get(0, 0).?.options.size.?.rows);
    try std.testing.expectEqual(3, stacked.get(5, 0).?.options.size.?.rows);
    const part = stacked.get(2, 1).?;
    try std.testing.expectEqual(1, part.img_id);
    try std.testing.expectEqual(3, part.options.size.?.rows);
    try std.testing.expectEqual(1, part.options.size.?.cols);
}

test "add: returns false when full or when the cell is taken" {
    var stacked: StackedImages = .{};
    for (0..capacity) |col| {
        try std.testing.expect(stacked.add(0, col, testImage(1, 1, 1)));
        try std.testing.expect(!stacked.add(0, col, testImage(2, 1, 1)));
    }
    try std.testing.expect(!stacked.add(1, 0, testImage(1, 1, 1)));
}
