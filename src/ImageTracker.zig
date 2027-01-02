//! Tracks images owned by the terminal, by their reserved ids

const std = @import("std");
const Allocator = std.mem.Allocator;

const Cell = @import("Cell.zig");
const kitty = @import("graphics/kitty.zig");
const ImageList = @import("ImageList.zig");

const ImageTracker = @This();

/// Limits resends of an evicted image, in case it doesn't fit in the terminal's
/// storage
const max_resends = 3;

const Entry = struct {
    sent: bool = false,
    /// The terminal may have the image, even if it counts as missing
    in_terminal: bool = false,
    /// Kept only to free the image
    released: bool = false,
    /// Resends since a frame last left the image out
    resends: u8 = 0,
    /// Evicted after the last allowed resend
    gave_up: bool = false,
    shown: bool = false,
};

entries: std.array_hash_map.Auto(u32, Entry) = .empty,
/// The last result of `missing`, with room for every entry
missing_ids: std.ArrayList(u32) = .empty,
/// How many entries are released
released_count: usize = 0,

pub fn deinit(self: *ImageTracker, alloc: Allocator) void {
    self.entries.deinit(alloc);
    self.missing_ids.deinit(alloc);
    self.* = undefined;
}

/// Stops listing an image. `nextReleased` returns it if the terminal may have it.
pub fn release(self: *ImageTracker, id: u32) void {
    const entry = self.entries.getPtr(id) orelse return;
    if (!entry.in_terminal) return self.remove(id);
    if (!entry.released) self.released_count += 1;
    entry.released = true;
}

/// A released image to free and `remove`
pub fn nextReleased(self: *const ImageTracker) ?u32 {
    if (self.released_count == 0) return null;
    for (self.entries.keys(), self.entries.values()) |id, entry| if (entry.released) return id;
    return null;
}

/// Makes room for one `add`
pub fn ensureUnusedCapacity(self: *ImageTracker, alloc: Allocator) Allocator.Error!void {
    try self.entries.ensureUnusedCapacity(alloc, 1);
    try self.missing_ids.ensureTotalCapacity(alloc, self.entries.count() + 1);
}

pub fn add(self: *ImageTracker, id: u32) void {
    const slot = self.entries.getOrPutAssumeCapacity(id);
    if (slot.found_existing) self.released_count -= @intFromBool(slot.value_ptr.released);
    slot.value_ptr.* = .{};
}

pub fn remove(self: *ImageTracker, id: u32) void {
    const removed = self.entries.fetchSwapRemove(id) orelse return;
    self.released_count -= @intFromBool(removed.value.released);
}

pub fn has(self: *const ImageTracker, id: u32) bool {
    const entry = self.entries.get(id) orelse return false;
    return entry.sent;
}

pub fn markSent(self: *ImageTracker, id: u32) void {
    if (self.entries.getPtr(id)) |entry| {
        entry.sent = true;
        entry.in_terminal = true;
        entry.gave_up = false;
    }
}

pub fn markFreed(self: *ImageTracker, first: u32, last: u32) void {
    for (self.entries.keys(), self.entries.values()) |id, *entry| {
        if (id < first or id > last) continue;
        entry.sent = false;
        entry.in_terminal = false;
        entry.gave_up = false;
    }
}

pub fn markAllMissing(self: *ImageTracker) void {
    for (self.entries.values()) |*entry| entry.* = .{
        .in_terminal = entry.in_terminal,
        .released = entry.released,
    };
}

/// Tracked images visible on a screen with `cells` and missing from the terminal, each once
pub fn missing(self: *ImageTracker, images: *const ImageList, cells: []const Cell, width: usize) []const u32 {
    self.missing_ids.clearRetainingCapacity();
    if (self.entries.count() == 0) return &.{};
    for (self.entries.values()) |*entry| entry.shown = false;
    for (images.entries.items, 0..) |entry, i| {
        const tracked = self.entries.getPtr(entry.img_id) orelse continue;
        if (tracked.shown or tracked.released or !images.isVisible(i, cells, width)) continue;
        tracked.shown = true;
        if (!tracked.sent and !tracked.gave_up) self.missing_ids.appendAssumeCapacity(entry.img_id);
    }
    for (self.entries.values()) |*entry| {
        if (entry.shown) continue;
        entry.resends = 0;
        entry.gave_up = false;
    }
    return self.missing_ids.items;
}

/// Returns whether the reply reports an evicted image to send again
pub fn handleReply(self: *ImageTracker, reply: kitty.Status) bool {
    if (reply.err != .not_found) return false;
    const entry = self.entries.getPtr(reply.image_id) orelse return false;
    if (!entry.sent or entry.released) return false;
    entry.sent = false;
    entry.gave_up = entry.resends == max_resends;
    if (!entry.gave_up) entry.resends += 1;
    return !entry.gave_up;
}

const testing = std.testing;

/// The missing images of a screen that shows `ids`
fn missingOf(tracker: *ImageTracker, ids: []const u32) ![]const u32 {
    const cells: [4]Cell = @splat(.{});
    var images: ImageList = .{ .alloc = testing.allocator };
    defer images.deinit();
    for (ids, 0..) |id, col| try images.add(cells.len, .{ .img_id = id, .col = @intCast(col) });
    return tracker.missing(&images, &cells, cells.len);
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

    for (0..2) |_| {
        tracker.markSent(1);
        for (0..max_resends) |_| {
            try testing.expect(tracker.handleReply(evicted));
            try testing.expectEqualSlices(u32, &.{1}, try missingOf(&tracker, &.{1}));
            tracker.markSent(1);
        }
        try testing.expect(!tracker.handleReply(evicted));
        try testing.expect(!tracker.has(1));
        try testing.expectEqualSlices(u32, &.{}, try missingOf(&tracker, &.{1}));
        tracker.markFreed(1, 1);
        try testing.expectEqualSlices(u32, &.{1}, try missingOf(&tracker, &.{1}));
        try testing.expectEqualSlices(u32, &.{}, try missingOf(&tracker, &.{}));
        try testing.expectEqualSlices(u32, &.{1}, try missingOf(&tracker, &.{1}));
    }
}

test "markAllMissing: every image is missing again" {
    var tracker: ImageTracker = .{};
    defer tracker.deinit(testing.allocator);
    for (1..3) |id| {
        try tracker.ensureUnusedCapacity(testing.allocator);
        tracker.add(@intCast(id));
        tracker.markSent(@intCast(id));
    }
    try testing.expectEqualSlices(u32, &.{}, try missingOf(&tracker, &.{ 1, 2 }));
    tracker.markAllMissing();
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, try missingOf(&tracker, &.{ 1, 2 }));
}

test "nextReleased: counts each released image once" {
    var tracker: ImageTracker = .{};
    defer tracker.deinit(testing.allocator);
    for (1..4) |id| {
        try tracker.ensureUnusedCapacity(testing.allocator);
        tracker.add(@intCast(id));
        tracker.markSent(@intCast(id));
    }
    try testing.expectEqual(null, tracker.nextReleased());
    tracker.release(2);
    tracker.release(2);
    tracker.release(3);
    try testing.expectEqual(2, tracker.released_count);
    // A freed image is removed when released again
    tracker.markFreed(3, 3);
    tracker.release(3);
    try testing.expectEqual(2, tracker.nextReleased());
    tracker.remove(2);
    tracker.remove(2);
    try testing.expectEqual(null, tracker.nextReleased());
    try testing.expectEqual(0, tracker.released_count);
}
