const std = @import("std");
const vaxis = @import("../main.zig");

const Allocator = std.mem.Allocator;

const vxfw = @import("vxfw.zig");

/// Draws the cells of a child widget at a larger scale. The child lays out at the available size
/// divided by the scale. A terminal without scaled text draws the child unscaled. The child's
/// subsurfaces are not drawn.
const ScaledText = @This();

child: vxfw.Widget,
scale: vaxis.Cell.Scale = .{ .scale = 2 },

pub fn widget(self: *const ScaledText) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const ScaledText = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

pub fn draw(self: *const ScaledText, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    if (!ctx.scaled_text) return self.child.draw(ctx);

    const scale: u16 = @max(1, self.scale.scale);
    const child = try self.child.draw(ctx.withConstraints(
        .{ .width = ctx.min.width / scale, .height = ctx.min.height / scale },
        .{
            .width = if (ctx.max.width) |width| width / scale else null,
            .height = if (ctx.max.height) |height| height / scale else null,
        },
    ));
    const surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{
        .width = @max(ctx.min.width, child.size.width * scale),
        .height = @max(ctx.min.height, child.size.height * scale),
    });
    if (child.buffer.len == 0) return surface;

    for (0..child.size.height) |row| {
        var col: u16 = 0;
        while (col < child.size.width) {
            var cell = child.readCell(col, row);
            cell.char.width = @max(1, cell.char.width);
            defer col += cell.char.width;
            if (cell.default) continue;
            cell.scale = self.scale;
            surface.writeCell(col * scale, @intCast(row * scale), cell);
        }
    }
    return surface;
}

fn testContext(arena: Allocator, scaled_text: bool, max: vxfw.MaxSize) vxfw.DrawContext {
    vxfw.DrawContext.init(.unicode);
    return .{
        .arena = arena,
        .min = .{},
        .max = max,
        .cell_size = .{ .width = 10, .height = 20 },
        .scaled_text = scaled_text,
    };
}

test ScaledText {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testContext(arena.allocator(), true, .{ .width = 10, .height = 10 });

    const text: vxfw.Text = .{ .text = "a界" };
    const scaled: ScaledText = .{ .child = text.widget() };
    const surface = try scaled.draw(ctx);

    try std.testing.expectEqual(vxfw.Size{ .width = 6, .height = 2 }, surface.size);
    const a = surface.readCell(0, 0);
    try std.testing.expectEqualStrings("a", a.char.grapheme);
    try std.testing.expectEqual(2, a.scale.scale);
    const wide = surface.readCell(2, 0);
    try std.testing.expectEqualStrings("界", wide.char.grapheme);
    try std.testing.expectEqual(2, wide.char.width);
    try std.testing.expectEqual(2, wide.scale.scale);
    try std.testing.expect(surface.readCell(1, 0).default);
    try std.testing.expect(surface.readCell(0, 1).default);
}

test "ScaledText: wraps the child at the scaled width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testContext(arena.allocator(), true, .{ .width = 7, .height = null });

    const text: vxfw.Text = .{ .text = "ab cd" };
    const scaled: ScaledText = .{ .child = text.widget(), .scale = .{ .scale = 2 } };
    const surface = try scaled.draw(ctx);

    try std.testing.expectEqual(vxfw.Size{ .width = 4, .height = 4 }, surface.size);
    try std.testing.expectEqualStrings("c", surface.readCell(0, 2).char.grapheme);
    try std.testing.expectEqualStrings("d", surface.readCell(2, 2).char.grapheme);
}

test "ScaledText: unscaled without terminal support" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx = testContext(arena.allocator(), false, .{ .width = 10, .height = 10 });

    const text: vxfw.Text = .{ .text = "ab" };
    const scaled: ScaledText = .{ .child = text.widget() };
    const surface = try scaled.draw(ctx);

    try std.testing.expectEqual(vxfw.Size{ .width = 2, .height = 1 }, surface.size);
    try std.testing.expectEqual(1, surface.readCell(0, 0).scale.scale);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
