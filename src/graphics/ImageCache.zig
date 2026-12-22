//! An LRU cache of image ids with a byte limit. Terminals have limited image
//! storage. When it is full, they evict images, sometimes ones on screen.
//! This cache frees off-screen images first.
//!
//! For each frame:
//!
//! 1. Draw the images with ids from `Vaxis.reserveImageId`.
//! 2. Call `update`.
//! 3. For each drawn image missing from the cache, call `add`. Then call
//!    `Vaxis.transmit` with the same id and `batch` set.
//! 4. Render.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Screen = @import("../Screen.zig");
const Vaxis = @import("../Vaxis.zig");

const ImageCache = @This();

const Entry = struct {
    bytes: u64,
    /// Last shown or added in this frame
    frame: u64,
};

/// The limit. Images on screen can exceed it.
max_bytes: u64,
bytes: u64 = 0,
images: std.array_hash_map.Auto(u32, Entry) = .empty,
frame: u64 = 0,

pub fn deinit(self: *ImageCache, alloc: Allocator) void {
    self.images.deinit(alloc);
}

pub fn contains(self: *const ImageCache, id: u32) bool {
    return self.images.contains(id);
}

/// Starts a frame and marks the images on `screen` as in use. `add` doesn't
/// free images in use.
pub fn update(self: *ImageCache, screen: *const Screen) void {
    self.frame += 1;
    for (screen.buf) |cell| {
        const img = cell.image orelse continue;
        if (self.images.getPtr(img.img_id)) |entry| entry.frame = self.frame;
    }
}

/// Records an image before its upload. Frees the least recently shown images
/// to make room. If `bytes` is over the limit, this frees every image not in
/// use. The new image counts as in use, so add only images drawn in this
/// frame.
///
/// `bytes` is the decoded size: 4 per pixel, for each animation frame. The
/// next render sends the deletes.
pub fn add(self: *ImageCache, alloc: Allocator, vx: *Vaxis, tty: *std.Io.Writer, id: u32, bytes: u64) (Allocator.Error || std.Io.Writer.Error)!void {
    try self.images.ensureUnusedCapacity(alloc, 1);
    self.remove(id);
    while (self.bytes + bytes > self.max_bytes) {
        const oldest = self.leastRecent() orelse break;
        try vx.deleteImages(tty, .{ .image = .{ .id = oldest } }, .{ .free = true, .batch = true });
        self.remove(oldest);
    }
    self.images.putAssumeCapacity(id, .{ .bytes = bytes, .frame = self.frame });
    self.bytes += bytes;
}

/// Forgets an image without deleting it from the terminal. Call this after a
/// `graphics_reply` event with the error `not_found`.
pub fn remove(self: *ImageCache, id: u32) void {
    const removed = self.images.fetchSwapRemove(id) orelse return;
    self.bytes -= removed.value.bytes;
}

/// The least recently shown image not in use
fn leastRecent(self: *const ImageCache) ?u32 {
    var oldest: ?u32 = null;
    var oldest_frame = self.frame;
    for (self.images.keys(), self.images.values()) |id, entry| {
        if (entry.frame >= oldest_frame) continue;
        oldest = id;
        oldest_frame = entry.frame;
    }
    return oldest;
}

test "add frees the least recently shown images, but none on screen" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx = try Vaxis.init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    try vx.resize(alloc, &writer.writer, .{ .rows = 1, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(&writer.writer);
    const win = vx.window();

    var cache: ImageCache = .{ .max_bytes = 100 };
    defer cache.deinit(alloc);
    // Image 2 leaves the screen before image 1, and image 3 stays
    for ([_]u32{ 1, 2, 3 }) |id| try cache.add(alloc, &vx, &writer.writer, id, 30);
    win.writeCell(1, 0, .{ .image = .{ .img_id = 3, .options = .{} } });
    win.writeCell(0, 0, .{ .image = .{ .img_id = 2, .options = .{} } });
    cache.update(&vx.screen);
    win.writeCell(0, 0, .{ .image = .{ .img_id = 1, .options = .{} } });
    cache.update(&vx.screen);
    win.writeCell(0, 0, .{});
    cache.update(&vx.screen);
    writer.clearRetainingCapacity();

    try cache.add(alloc, &vx, &writer.writer, 4, 10);
    try std.testing.expectEqualStrings("", writer.written());
    try std.testing.expectEqual(100, cache.bytes);

    try cache.add(alloc, &vx, &writer.writer, 5, 20);
    try std.testing.expect(std.mem.endsWith(u8, writer.written(), "\x1b_Ga=d,d=I,i=2,q=1\x1b\\"));
    try std.testing.expectEqual(90, cache.bytes);
    try std.testing.expect(!cache.contains(2));

    // Images on screen stay, even over the limit
    try cache.add(alloc, &vx, &writer.writer, 6, 500);
    try std.testing.expect(std.mem.endsWith(u8, writer.written(), "\x1b_Ga=d,d=I,i=1,q=1\x1b\\"));
    for ([_]u32{ 3, 4, 5, 6 }) |id| try std.testing.expect(cache.contains(id));

    // Adding an image again replaces its size
    try cache.add(alloc, &vx, &writer.writer, 6, 10);
    try std.testing.expectEqual(70, cache.bytes);
    cache.remove(6);
    cache.remove(6);
    try std.testing.expectEqual(60, cache.bytes);
}

test "add frees several images to fit one" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx = try Vaxis.init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);

    var cache: ImageCache = .{ .max_bytes = 100 };
    defer cache.deinit(alloc);
    for ([_]u32{ 1, 2, 3, 4 }) |id| {
        try cache.add(alloc, &vx, &writer.writer, id, 25);
        cache.update(&vx.screen);
    }

    try cache.add(alloc, &vx, &writer.writer, 5, 70);
    try std.testing.expect(std.mem.endsWith(
        u8,
        writer.written(),
        "\x1b_Ga=d,d=I,i=1,q=1\x1b\\\x1b_Ga=d,d=I,i=2,q=1\x1b\\\x1b_Ga=d,d=I,i=3,q=1\x1b\\",
    ));
    try std.testing.expectEqual(95, cache.bytes);
    try std.testing.expect(cache.contains(4));
}
