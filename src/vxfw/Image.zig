//! An image already sent to the terminal, sized to fit its constraints.
//! Check caps.kitty_graphics first: without it the widget is blank.
//!
//! If DrawContext.image_placeholders is set, the image draws with Unicode
//! placeholders, which clip and scroll as text does. Otherwise each row shows
//! a slice of the image, stretched to whole cells. Surface.render clips the
//! slices to the window and to the surfaces above them.

const std = @import("std");
const vaxis = @import("../main.zig");

const Allocator = std.mem.Allocator;

const vxfw = @import("vxfw.zig");

const Image = @This();

image: vaxis.Image,
/// Limits the image further than the constraints do
max_size: vxfw.MaxSize = .{},
/// Terminal pixels per image pixel, before the image shrinks to fit. By
/// default this is 1, or more when cells are over 20 pixels tall, so images
/// keep their apparent size on HiDPI displays.
scale: ?f32 = null,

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
    const surface = try vxfw.Surface.init(ctx.arena, self.widget(), surfaceSize(size, ctx));
    if (self.image.id == 0 or size.width == 0 or size.height == 0) return surface;

    if (ctx.image_placeholders) {
        var screen: vaxis.Screen = undefined;
        // fit keeps the size within the limits for placeholders
        self.image.draw(surface.window(ctx, &screen), .{
            .placeholder = true,
            .size = .{ .rows = size.height, .cols = size.width },
        }) catch unreachable;
        return surface;
    }

    for (0..size.height) |row| {
        const top = row * self.image.height / size.height;
        const bottom = (row + 1) * self.image.height / size.height;
        surface.writeCell(0, @intCast(row), .{
            .image = .{
                .img_id = self.image.id,
                .options = .{
                    .clip_region = .{
                        .x = 0,
                        .y = @intCast(top),
                        .width = self.image.width,
                        // 0 would show the rest of the image
                        .height = @intCast(@max(bottom - top, 1)),
                    },
                    .size = .{ .rows = 1, .cols = size.width },
                },
            },
        });
    }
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
    return .{ .arena = arena, .min = .{}, .max = max, .cell_size = .{ .width = 10, .height = 20 } };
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
    try testing.expectEqual(20, surface.readCell(0, 4).image.?.options.size.?.cols);
}

test "Image: each row shows a slice of the image" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const image: Image = .{ .image = .init(4, 200, 90) };
    const surface = try image.widget().draw(testContext(arena.allocator(), .{ .width = 40 }));
    try testing.expectEqual(vxfw.Size{ .width = 20, .height = 5 }, surface.size);
    for (0..5) |row| {
        const placement = surface.readCell(0, row).image.?;
        try testing.expectEqual(4, placement.img_id);
        try testing.expectEqual(row * 18, placement.options.clip_region.?.y.?);
        try testing.expectEqual(18, placement.options.clip_region.?.height.?);
        try testing.expectEqual(1, placement.options.size.?.rows.?);
        try testing.expectEqual(20, placement.options.size.?.cols.?);
        try testing.expectEqual(null, surface.readCell(1, row).image);
    }

    // A slice is never empty, which would show the whole image
    const short: Image = .{ .image = .init(4, 10, 2), .scale = 40 };
    const tall = try short.widget().draw(testContext(arena.allocator(), .{}));
    try testing.expectEqual(4, tall.size.height);
    for (0..4) |row| try testing.expectEqual(1, tall.readCell(0, row).image.?.options.clip_region.?.height.?);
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
    const cell = surface.readCell(3, 1);
    try testing.expectEqual(0x0100_0101, cell.image.?.img_id);
    try testing.expectEqual(1, cell.image.?.placeholder.?.row);
    try testing.expectEqual(3, cell.image.?.placeholder.?.col);
    try testing.expectEqualStrings("\u{10EEEE}", cell.char.grapheme);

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
    for (surface.buffer) |cell| try testing.expectEqual(null, cell.image);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
