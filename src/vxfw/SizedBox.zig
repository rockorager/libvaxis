//! Draws its child at a fixed size, limited to the space available.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vxfw = @import("vxfw.zig");

const SizedBox = @This();

child: vxfw.Widget,
/// Width and height. A null side is left to the child.
size: vxfw.MaxSize,

pub fn widget(self: *const SizedBox) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
        .measureFn = typeErasedMeasureFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const SizedBox = @ptrCast(@alignCast(ptr));
    return self.child.draw(self.childContext(ctx));
}

fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    const self: *const SizedBox = @ptrCast(@alignCast(ptr));
    return self.child.measure(self.childContext(ctx));
}

fn childContext(self: *const SizedBox, ctx: vxfw.DrawContext) vxfw.DrawContext {
    var min = ctx.min;
    var max = ctx.max;
    if (self.size.width) |width| {
        min.width = @min(@max(width, ctx.min.width), ctx.max.width orelse std.math.maxInt(u16));
        max.width = min.width;
    }
    if (self.size.height) |height| {
        min.height = @min(@max(height, ctx.min.height), ctx.max.height orelse std.math.maxInt(u16));
        max.height = min.height;
    }
    return ctx.withConstraints(min, max);
}

test SizedBox {
    // Create a test widget that saves the constraints it was given
    const TestWidget = struct {
        const Self = @This();

        min: vxfw.Size,
        max: vxfw.MaxSize,

        pub fn widget(self: *Self) vxfw.Widget {
            return .{
                .userdata = self,
                .drawFn = Self.typeErasedDrawFn,
            };
        }

        fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.min = ctx.min;
            self.max = ctx.max;
            return .{
                .size = ctx.min,
                .widget = self.widget(),
                .buffer = &.{},
                .children = &.{},
            };
        }
    };

    // Boiler plate draw context
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    var draw_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 16, .height = 16 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    var test_widget: TestWidget = .{ .min = .{}, .max = .{} };

    // SizedBox tries to draw the child widget at the specified size. It will shrink to fit within
    // constraints
    const sized_box: SizedBox = .{
        .child = test_widget.widget(),
        .size = .{ .width = 10, .height = 10 },
    };

    const box_widget = sized_box.widget();
    {
        const result = try box_widget.draw(draw_ctx);
        // The sized box is smaller than the constraints, so we should be the desired size
        try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 10, .height = 10 }), result.size);
        // The child can't grow past the box
        try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 10, .height = 10 }), test_widget.max.size());
    }

    {
        draw_ctx.max.height = 8;
        const result = try box_widget.draw(draw_ctx);
        // The sized box is smaller than the constraints, so we should be that size
        try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 10, .height = 8 }), result.size);
    }

    draw_ctx.max.width = 8;
    _ = try box_widget.draw(draw_ctx);
    // The sized box is smaller than the constraints, so we should be that size
    try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 8, .height = 8 }), test_widget.min);
    try std.testing.expectEqual(@as(vxfw.Size, .{ .width = 8, .height = 8 }), test_widget.max.size());
}

test "SizedBox: constraints from the parent" {
    const Probe = struct {
        fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const seen: *vxfw.DrawContext = @ptrCast(@alignCast(ptr));
            seen.* = ctx;
            return .empty(.{ .userdata = ptr, .drawFn = draw });
        }
    };
    const Case = struct {
        size: vxfw.MaxSize,
        min: vxfw.Size = .{},
        max: vxfw.MaxSize = .{ .width = 16, .height = 16 },
        child_min: vxfw.Size,
        child_max: vxfw.MaxSize,
    };
    const cases = [_]Case{
        // A null side keeps the parent's constraints
        .{
            .size = .{ .height = 3 },
            .min = .{ .width = 2 },
            .child_min = .{ .width = 2, .height = 3 },
            .child_max = .{ .width = 16, .height = 3 },
        },
        // No maximum from the parent
        .{
            .size = .{ .width = 10, .height = 3 },
            .max = .{},
            .child_min = .{ .width = 10, .height = 3 },
            .child_max = .{ .width = 10, .height = 3 },
        },
        // The parent's minimum is larger than the box
        .{
            .size = .{ .width = 10, .height = 3 },
            .min = .{ .width = 12 },
            .child_min = .{ .width = 12, .height = 3 },
            .child_max = .{ .width = 12, .height = 3 },
        },
        // No space
        .{
            .size = .{ .width = 10, .height = 3 },
            .max = .{ .width = 0, .height = 0 },
            .child_min = .{},
            .child_max = .{ .width = 0, .height = 0 },
        },
    };
    for (cases) |case| {
        const ctx: vxfw.DrawContext = .{
            .arena = std.testing.allocator,
            .min = case.min,
            .max = case.max,
            .now = .zero,
            .cell_size = .{ .width = 10, .height = 20 },
        };
        var seen: vxfw.DrawContext = ctx;
        const box: SizedBox = .{
            .child = .{ .userdata = &seen, .drawFn = Probe.draw },
            .size = case.size,
        };
        _ = try box.widget().draw(ctx);
        try std.testing.expectEqual(case.child_min, seen.min);
        try std.testing.expectEqual(case.child_max, seen.max);
    }
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
