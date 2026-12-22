//! Images one row high, drawn over cells that show another image

const std = @import("std");

const Image = @import("Image.zig");

const StackedImages = @This();

const capacity = 32;

pub const Entry = struct {
    /// The index of the first covered cell in the screen
    index: u32,
    placement: Image.Placement,

    fn cols(self: Entry) usize {
        const size = self.placement.options.size orelse return 1;
        return @max(1, size.cols orelse 1);
    }
};

buf: [capacity]Entry = undefined,
len: u8 = 0,

pub fn items(self: *const StackedImages) []const Entry {
    return self.buf[0..self.len];
}

/// Returns false when there is no room.
pub fn add(self: *StackedImages, index: usize, placement: Image.Placement) bool {
    if (self.len == capacity) return false;
    self.buf[self.len] = .{ .index = @intCast(index), .placement = placement };
    self.len += 1;
    return true;
}

pub fn get(self: *const StackedImages, index: usize) ?Image.Placement {
    for (self.items()) |entry| {
        if (entry.index == index) return entry.placement;
    }
    return null;
}

/// Removes the parts of images over the cells from `start` to `end`.
pub fn remove(self: *StackedImages, start: usize, end: usize) void {
    var i: usize = 0;
    var count: usize = self.len;
    while (i < count) {
        const entry = self.buf[i];
        const entry_end = entry.index + entry.cols();
        if (entry.index >= end or entry_end <= start) {
            i += 1;
            continue;
        }
        // Keep the added parts after the entries that are still to be checked
        count -= 1;
        self.len -= 1;
        self.buf[i] = self.buf[count];
        self.buf[count] = self.buf[self.len];
        if (entry.index < start) self.addPart(entry, entry.index, start, entry.index);
        if (entry_end > end) self.addPart(entry, end, entry_end, end);
    }
}

/// Replaces the images over `count` cells from `to` with the ones `source` has over the cells from
/// `from`.
pub fn copy(self: *StackedImages, to: usize, source: StackedImages, from: usize, count: usize) void {
    self.remove(to, to + count);
    for (source.items()) |entry| {
        const start = @max(entry.index, from);
        const end = @min(entry.index + entry.cols(), from + count);
        if (start < end) self.addPart(entry, start, end, to + start - from);
    }
}

/// Adds the part of an entry over the cells from `start` to `end`, at `index`.
fn addPart(self: *StackedImages, entry: Entry, start: usize, end: usize, index: usize) void {
    const placement = if (end - start == entry.cols())
        entry.placement
    else
        entry.placement.columns(start - entry.index, end - entry.index) orelse return;
    _ = self.add(index, placement);
}

test "remove: keeps the parts over other cells" {
    const wide: Image.Placement = .{
        .img_id = 1,
        .options = .{ .scale = .fill, .size = .{ .rows = 1, .cols = 4 } },
    };
    var stacked: StackedImages = .{};
    for ([_]usize{ 0, 4, 8 }) |index| try std.testing.expect(stacked.add(index, wide));
    stacked.remove(5, 9);
    try std.testing.expectEqual(3, stacked.items().len);
    try std.testing.expectEqual(4, stacked.get(0).?.options.size.?.cols);
    try std.testing.expectEqual(1, stacked.get(4).?.options.size.?.cols);
    try std.testing.expectEqual(3, stacked.get(9).?.options.size.?.cols);
    stacked.remove(0, 12);
    try std.testing.expectEqual(0, stacked.items().len);
}

test "add: returns false when full" {
    var stacked: StackedImages = .{};
    for (0..capacity) |index| try std.testing.expect(stacked.add(index, .{ .img_id = 1, .options = .{} }));
    try std.testing.expect(!stacked.add(capacity, .{ .img_id = 1, .options = .{} }));
}
