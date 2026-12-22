//! Tracks images owned by the terminal, by their reserved ids

const std = @import("std");
const Allocator = std.mem.Allocator;

const Cell = @import("Cell.zig");
const kitty = @import("graphics/kitty.zig");
const StackedImages = @import("StackedImages.zig");

const ImageTracker = @This();

/// Limits resends of an evicted image, in case it doesn't fit in the terminal's
/// storage
const max_resends = 3;

const Entry = struct {
    sent: bool = false,
    /// Resends since a frame last left the image out
    resends: u8 = 0,
    /// Evicted after the last allowed resend
    gave_up: bool = false,
    shown: bool = false,
};

entries: std.array_hash_map.Auto(u32, Entry) = .empty,
/// The last result of `missing`, with room for every entry
missing_ids: std.ArrayList(u32) = .empty,

pub fn deinit(self: *ImageTracker, alloc: Allocator) void {
    self.entries.deinit(alloc);
    self.missing_ids.deinit(alloc);
    self.* = undefined;
}

/// Makes room for one `add`
pub fn ensureUnusedCapacity(self: *ImageTracker, alloc: Allocator) Allocator.Error!void {
    try self.entries.ensureUnusedCapacity(alloc, 1);
    try self.missing_ids.ensureTotalCapacity(alloc, self.entries.count() + 1);
}

pub fn add(self: *ImageTracker, id: u32) void {
    self.entries.putAssumeCapacity(id, .{});
}

pub fn remove(self: *ImageTracker, id: u32) void {
    _ = self.entries.swapRemove(id);
}

pub fn has(self: *const ImageTracker, id: u32) bool {
    const entry = self.entries.get(id) orelse return false;
    return entry.sent;
}

pub fn markSent(self: *ImageTracker, id: u32) void {
    if (self.entries.getPtr(id)) |entry| {
        entry.sent = true;
        entry.gave_up = false;
    }
}

pub fn markFreed(self: *ImageTracker, first: u32, last: u32) void {
    for (self.entries.keys(), self.entries.values()) |id, *entry| {
        if (id < first or id > last) continue;
        entry.sent = false;
        entry.gave_up = false;
    }
}

pub fn markAllMissing(self: *ImageTracker) void {
    for (self.entries.values()) |*entry| entry.* = .{};
}

/// Tracked images in `cells` and `stacked` missing from the terminal, each once
pub fn missing(self: *ImageTracker, cells: []const Cell, stacked: []const StackedImages.Entry) []const u32 {
    self.missing_ids.clearRetainingCapacity();
    if (self.entries.count() == 0) return &.{};
    for (self.entries.values()) |*entry| entry.shown = false;
    for (cells) |cell| {
        const placement = cell.image orelse continue;
        self.show(placement.img_id);
    }
    for (stacked) |entry| self.show(entry.placement.img_id);
    for (self.entries.values()) |*entry| {
        if (entry.shown) continue;
        entry.resends = 0;
        entry.gave_up = false;
    }
    return self.missing_ids.items;
}

fn show(self: *ImageTracker, id: u32) void {
    const entry = self.entries.getPtr(id) orelse return;
    if (entry.shown) return;
    entry.shown = true;
    if (!entry.sent and !entry.gave_up) self.missing_ids.appendAssumeCapacity(id);
}

/// Returns whether the reply reports an evicted image to send again
pub fn handleReply(self: *ImageTracker, reply: kitty.Status) bool {
    if (reply.err != .not_found) return false;
    const entry = self.entries.getPtr(reply.image_id) orelse return false;
    if (!entry.sent) return false;
    entry.sent = false;
    entry.gave_up = entry.resends == max_resends;
    if (!entry.gave_up) entry.resends += 1;
    return !entry.gave_up;
}

const testing = std.testing;

fn imageCell(id: u32) Cell {
    return .{ .image = .{ .img_id = id, .options = .{} } };
}

const evicted: kitty.Status = .{ .image_id = 1, .err = .not_found };

test "evictions: only a missing sent image needs a new frame" {
    var tracker: ImageTracker = .{};
    defer tracker.deinit(testing.allocator);
    try tracker.ensureUnusedCapacity(testing.allocator);
    tracker.add(1);

    try testing.expect(!tracker.handleReply(evicted));
    tracker.markSent(1);
    try testing.expect(!tracker.handleReply(.{ .image_id = 1 }));
    try testing.expect(!tracker.handleReply(.{ .image_id = 1, .err = .invalid }));
    try testing.expect(!tracker.handleReply(.{ .image_id = 2, .err = .not_found }));
    try testing.expect(tracker.has(1));

    try testing.expect(tracker.handleReply(evicted));
    try testing.expect(!tracker.has(1));
    try testing.expect(!tracker.handleReply(evicted));
}

test "evictions: resends stop until a frame leaves the image out" {
    var tracker: ImageTracker = .{};
    defer tracker.deinit(testing.allocator);
    try tracker.ensureUnusedCapacity(testing.allocator);
    tracker.add(1);
    const cells = [_]Cell{ imageCell(1), .{} };

    for (0..2) |_| {
        tracker.markSent(1);
        for (0..max_resends) |_| {
            try testing.expect(tracker.handleReply(evicted));
            try testing.expectEqualSlices(u32, &.{1}, tracker.missing(&cells, &.{}));
            tracker.markSent(1);
        }
        try testing.expect(!tracker.handleReply(evicted));
        try testing.expect(!tracker.has(1));
        try testing.expectEqualSlices(u32, &.{}, tracker.missing(&cells, &.{}));
        tracker.markFreed(1, 1);
        try testing.expectEqualSlices(u32, &.{1}, tracker.missing(&cells, &.{}));
        try testing.expectEqualSlices(u32, &.{}, tracker.missing(cells[1..], &.{}));
        try testing.expectEqualSlices(u32, &.{1}, tracker.missing(&cells, &.{}));
    }
}

test "markAllMissing: every image is missing again" {
    var tracker: ImageTracker = .{};
    defer tracker.deinit(testing.allocator);
    const cells = [_]Cell{ imageCell(1), imageCell(2) };
    for (1..3) |id| {
        try tracker.ensureUnusedCapacity(testing.allocator);
        tracker.add(@intCast(id));
        tracker.markSent(@intCast(id));
    }
    try testing.expectEqualSlices(u32, &.{}, tracker.missing(&cells, &.{}));
    tracker.markAllMissing();
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, tracker.missing(&cells, &.{}));
}
