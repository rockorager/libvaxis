//! An image already sent to the terminal, sized to fit its constraints.
//! Check caps.kitty_graphics first: without it the widget is blank.
//!
//! The image is stretched to whole cells. It draws with Unicode placeholders
//! if DrawContext.image_placeholders is set.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const Image = @This();

image: vaxis.Image,
/// Limits the image further than the constraints do
max_size: vxfw.MaxSize = .{},
/// Terminal pixels per image pixel, before the image shrinks to fit. By
/// default this is 1, or more when cells are over 20 pixels tall, so images
/// keep their apparent size on HiDPI displays.
scale: ?f32 = null,
/// Below 0, the image shows beneath text drawn after it, through cells with the
/// default background. The image still covers text drawn before it. With
/// Unicode placeholders, text drawn after the image hides it.
z_index: i32 = 0,

/// The cell size when the terminal doesn't report one
const default_cell: vxfw.Size = .{ .width = 10, .height = 20 };

pub fn widget(self: *const Image) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
        .measureFn = typeErasedMeasureFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const Image = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    const self: *const Image = @ptrCast(@alignCast(ptr));
    return surfaceSize(self.fit(ctx), ctx);
}

pub fn draw(self: *const Image, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const size = self.fit(ctx);
    var surface: vxfw.Surface = try .init(ctx.arena, self.widget(), surfaceSize(size, ctx));
    if (self.image.id == 0 or size.width == 0 or size.height == 0) return surface;

    var entry = self.image.entry(0, 0, size.width, size.height);
    entry.placeholder = ctx.image_placeholders;
    entry.z_index = self.z_index;
    try surface.addImage(ctx.arena, entry);
    return surface;
}

/// The cells the image covers, rounded up to whole cells
fn fit(self: *const Image, ctx: vxfw.DrawContext) vxfw.Size {
    const no_limit = std.math.maxInt(u16);
    const side_limit: u16 = if (ctx.image_placeholders) vaxis.graphics.kitty.placeholder_diacritics.len else no_limit;
    const max_cols: u64 = @min(ctx.max.width orelse no_limit, self.max_size.width orelse no_limit, side_limit);
    const max_rows: u64 = @min(ctx.max.height orelse no_limit, self.max_size.height orelse no_limit, side_limit);
    const width: u64 = self.image.width;
    const height: u64 = self.image.height;
    if (width == 0 or height == 0 or max_cols == 0 or max_rows == 0) return .{};

    const cell = if (ctx.cell_size.width == 0 or ctx.cell_size.height == 0) default_cell else ctx.cell_size;
    const scale: f64 = self.scale orelse @max(1, @as(f64, @floatFromInt(cell.height)) / default_cell.height);
    const cols = cellsFor(width, scale, cell.width);
    const rows = cellsFor(height, scale, cell.height);
    if (cols <= max_cols and rows <= max_rows) return .{ .width = @intCast(cols), .height = @intCast(rows) };

    const full_width = max_cols * cell.width * height;
    const full_height = max_rows * cell.height * width;
    if (full_width <= full_height) return .{
        .width = @intCast(max_cols),
        .height = @intCast(std.math.divCeil(u64, full_width, width * cell.height) catch unreachable),
    };
    return .{
        .width = @intCast(std.math.divCeil(u64, full_height, height * cell.width) catch unreachable),
        .height = @intCast(max_rows),
    };
}

fn cellsFor(pixels: u64, scale: f64, cell_pixels: u16) u32 {
    const cells = @ceil(@as(f64, @floatFromInt(pixels)) * scale / @as(f64, @floatFromInt(cell_pixels)));
    return @intFromFloat(std.math.clamp(cells, 1, std.math.maxInt(u32)));
}

fn surfaceSize(size: vxfw.Size, ctx: vxfw.DrawContext) vxfw.Size {
    return .{
        .width = @max(size.width, ctx.min.width),
        .height = @max(size.height, ctx.min.height),
    };
}

const testing = std.testing;

fn testContext(arena: Allocator, max: vxfw.MaxSize) vxfw.DrawContext {
    return .{ .arena = arena, .min = .{}, .max = max, .now = .zero, .cell_size = .{ .width = 10, .height = 20 } };
}

test Image {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const retina: vxfw.Size = .{ .width = 18, .height = 40 };
    const Case = struct {
        image: [2]u16,
        cell: vxfw.Size = cell,
        max: vxfw.MaxSize = .{},
        scale: ?f32 = null,
        want: vxfw.Size,
    };
    for ([_]Case{
        .{ .image = .{ 200, 100 }, .want = .{ .width = 20, .height = 5 } },
        .{ .image = .{ 201, 101 }, .want = .{ .width = 21, .height = 6 } },
        .{ .image = .{ 1000, 100 }, .max = .{ .width = 40 }, .want = .{ .width = 40, .height = 2 } },
        .{ .image = .{ 100, 2000 }, .max = .{ .width = 40, .height = 36 }, .want = .{ .width = 4, .height = 36 } },
        .{ .image = .{ 2, 3 }, .want = .{ .width = 1, .height = 1 } },
        // Without a cell size from the terminal
        .{ .image = .{ 200, 100 }, .cell = .{}, .want = .{ .width = 20, .height = 5 } },
        // HiDPI cells
        .{ .image = .{ 1080, 600 }, .cell = retina, .want = .{ .width = 120, .height = 30 } },
        .{ .image = .{ 1080, 600 }, .cell = retina, .max = .{ .width = 80 }, .want = .{ .width = 80, .height = 20 } },
        .{ .image = .{ 1080, 600 }, .cell = retina, .scale = 1, .want = .{ .width = 60, .height = 15 } },
        .{ .image = .{ 65535, 65535 }, .scale = 100, .want = .{ .width = 65535, .height = 32768 } },
        .{ .image = .{ 200, 100 }, .max = .{ .width = 0 }, .want = .{} },
        .{ .image = .{ 0, 0 }, .want = .{} },
    }) |case| {
        const image: Image = .{ .image = .init(1, case.image[0], case.image[1]), .scale = case.scale };
        var ctx = testContext(arena.allocator(), case.max);
        ctx.cell_size = case.cell;
        try testing.expectEqual(case.want, try image.widget().measure(ctx));
    }

    const limited: Image = .{ .image = .init(1, 200, 100), .max_size = .{ .height = 2 } };
    try testing.expectEqual(
        vxfw.Size{ .width = 8, .height = 2 },
        try limited.widget().measure(testContext(arena.allocator(), .{ .width = 40 })),
    );

    // A minimum adds empty cells around the image
    var ctx = testContext(arena.allocator(), .{ .width = 40, .height = 40 });
    ctx.min = .{ .width = 30, .height = 3 };
    const wide: Image = .{ .image = .init(1, 200, 100) };
    const surface = try wide.widget().draw(ctx);
    try testing.expectEqual(vxfw.Size{ .width = 30, .height = 5 }, surface.size);
    try testing.expectEqual(20, surface.imageAt(0, 0).?.cols);
}

test "Image: covers its cells with the whole image" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const image: Image = .{ .image = .init(4, 200, 90) };
    const surface = try image.widget().draw(testContext(arena.allocator(), .{ .width = 40 }));
    try testing.expectEqual(vxfw.Size{ .width = 20, .height = 5 }, surface.size);
    try testing.expectEqual(1, surface.images.items.len);
    try testing.expectEqual(vaxis.Image.init(4, 200, 90).entry(0, 0, 20, 5), surface.images.items[0]);
}

test "Image: draws at its z-index" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const image: Image = .{ .image = .init(1, 40, 40), .z_index = -1 };
    const surface = try image.widget().draw(testContext(arena.allocator(), .{}));
    try testing.expectEqual(-1, surface.imageAt(0, 0).?.z_index);
}

test "Image: draws placeholders" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator(), .{ .width = 40 });
    ctx.image_placeholders = true;
    const image: Image = .{ .image = .init(0x0100_0101, 40, 40) };
    // Containers pass the setting on
    const surface = try image.widget().draw(ctx.withConstraints(ctx.min, ctx.max));
    try testing.expectEqual(vxfw.Size{ .width = 4, .height = 2 }, surface.size);
    try testing.expect(surface.imageAt(0, 0).?.placeholder);

    // Placeholders can address 297 cells on each side
    const huge: Image = .{ .image = .init(1, 4000, 100) };
    ctx.max = .{};
    try testing.expectEqual(vxfw.Size{ .width = 297, .height = 4 }, try huge.widget().measure(ctx));
    ctx.max = .{ .width = 500, .height = 10 };
    const row: vxfw.FlexRow = .{ .children = &.{.{ .widget = huge.widget(), .flex = 0 }} };
    const row_surface = try row.widget().draw(ctx);
    try testing.expectEqual(297, row_surface.children[0].surface.size.width);
}

test "Image: keeps its space while the image has no id" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const image: Image = .{ .image = .{ .id = 0, .number = 7, .width = 40, .height = 40 } };
    const surface = try image.widget().draw(testContext(arena.allocator(), .{}));
    try testing.expectEqual(vxfw.Size{ .width = 4, .height = 2 }, surface.size);
    try testing.expectEqual(0, surface.images.items.len);
}

test "refAllDecls" {
    testing.refAllDecls(@This());
}
