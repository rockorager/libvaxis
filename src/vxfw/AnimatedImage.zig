//! An animated image, sized like `Image`. It redraws only if the terminal
//! can't play the image itself.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const AnimatedImage = @This();

/// Null draws the fallback
image: ?*const vaxis.AnimatedImage,
/// Shown without an image, such as when the terminal has no graphics
fallback: ?vxfw.Widget = null,
/// Limits the image further than the constraints do
max_size: vxfw.MaxSize = .{},
/// Terminal pixels per image pixel. See `Image.scale`.
scale: ?f32 = null,
/// See `Image.z_index`.
z_index: i32 = 0,

pub fn widget(self: *const AnimatedImage) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
        .measureFn = typeErasedMeasureFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const AnimatedImage = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    const self: *const AnimatedImage = @ptrCast(@alignCast(ptr));
    if (self.image) |image| return self.still(image, ctx).widget().measure(ctx);
    return if (self.fallback) |fallback| fallback.measure(ctx) else ctx.min;
}

pub fn draw(self: *const AnimatedImage, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const image = self.image orelse {
        if (self.fallback) |fallback| return fallback.draw(ctx);
        return .init(ctx.arena, self.widget(), ctx.min);
    };
    var surface = try self.still(image, ctx).draw(ctx);
    surface.widget = self.widget();
    surface.redrawAfter(image.nextStep(ctx.now));
    return surface;
}

fn still(self: *const AnimatedImage, image: *const vaxis.AnimatedImage, ctx: vxfw.DrawContext) vxfw.Image {
    return .{
        .image = image.imageAt(ctx.now),
        .max_size = self.max_size,
        .scale = self.scale,
        .z_index = self.z_index,
    };
}

const testing = std.testing;

test AnimatedImage {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ids = [_]u32{ 7, 8 };
    var gaps = [_]u32{ 100, 50 };
    var image: vaxis.AnimatedImage = .{
        .format = .rgba,
        .width = 40,
        .height = 40,
        .plays = null,
        .native = false,
        .ids = &ids,
        .gaps = &gaps,
        .started = .zero,
    };
    var ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20, .height = 10 },
        .cell_size = .{ .width = 10, .height = 20 },
        .now = .fromNanoseconds(110 * std.time.ns_per_ms),
    };
    const spinner: vxfw.Spinner = .{ .interval_ms = 1000 };
    var animated: AnimatedImage = .{ .image = &image, .fallback = spinner.widget(), .z_index = -1 };

    var surface = try animated.widget().draw(ctx);
    try testing.expectEqual(vxfw.Size{ .width = 4, .height = 2 }, surface.size);
    try testing.expectEqual(8, surface.imageAt(0, 0).?.img_id);
    try testing.expectEqual(-1, surface.imageAt(0, 0).?.z_index);
    try testing.expectEqual(40, surface.nextRedraw());
    try testing.expect(surface.widget.eql(animated.widget()));
    try animated.widget().expectMeasureMatchesDraw(ctx);

    image.native = true;
    ctx.image_placeholders = true;
    surface = try animated.widget().draw(ctx);
    try testing.expectEqual(7, surface.imageAt(0, 0).?.img_id);
    try testing.expect(surface.imageAt(0, 0).?.placeholder);
    try testing.expectEqual(null, surface.nextRedraw());

    animated.image = null;
    surface = try animated.widget().draw(ctx);
    try testing.expect(surface.widget.eql(spinner.widget()));
    try testing.expectEqual(890, surface.nextRedraw());
    try animated.widget().expectMeasureMatchesDraw(ctx);

    animated.fallback = null;
    surface = try animated.widget().draw(ctx);
    try testing.expectEqual(vxfw.Size{}, surface.size);
    try animated.widget().expectMeasureMatchesDraw(ctx);
}

test "refAllDecls" {
    testing.refAllDecls(@This());
}
