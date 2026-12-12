const std = @import("std");
const vaxis = @import("../main.zig");

const Allocator = std.mem.Allocator;

const vxfw = @import("vxfw.zig");

pub const BorderLabel = struct {
    text: []const u8,
    alignment: enum {
        top_left,
        top_center,
        top_right,
        bottom_left,
        bottom_center,
        bottom_right,
    },
};

pub const Sides = packed struct {
    top: bool = true,
    right: bool = true,
    bottom: bool = true,
    left: bool = true,
};

const Border = @This();

child: vxfw.Widget,
style: vaxis.Style = .{},
labels: []const BorderLabel = &[_]BorderLabel{},
/// The sides to draw. A side that is off takes no space. A corner draws only when both of its
/// sides are on. A label draws only when its side is on.
sides: Sides = .{},

pub fn widget(self: *const Border) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const Border = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

/// If Border has a bounded maximum size, it will shrink the maximum size to account for the border
/// before drawing the child. If the size is unbounded, border will draw the child and then itself
/// around the child's size
pub fn draw(self: *const Border, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const sides = self.sides;
    const left: u16 = @intFromBool(sides.left);
    const top: u16 = @intFromBool(sides.top);
    const across: u16 = left + @intFromBool(sides.right);
    const down: u16 = top + @intFromBool(sides.bottom);

    const min_width: u16 = ctx.min.width -| across;
    const min_height: u16 = ctx.min.height -| down;
    const max_width: ?u16 = if (ctx.max.width) |width| width -| across else null;
    const max_height: ?u16 = if (ctx.max.height) |height| height -| down else null;

    const child_ctx = ctx.withConstraints(
        .{ .width = min_width, .height = min_height },
        .{ .width = max_width, .height = max_height },
    );
    const child = try self.child.draw(child_ctx);

    const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
    children[0] = .{
        .origin = .{ .col = left, .row = top },
        .z_index = 0,
        .surface = child,
    };

    const size: vxfw.Size = .{ .width = child.size.width + across, .height = child.size.height + down };

    var surf = try vxfw.Surface.initWithChildren(ctx.arena, self.widget(), size, children);

    // Draw the border
    const right_edge = size.width -| 1;
    const bottom_edge = size.height -| 1;

    var col: u16 = 0;
    while (col < size.width) : (col += 1) {
        if (sides.top) surf.writeCell(col, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = self.style });
        if (sides.bottom) surf.writeCell(col, bottom_edge, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = self.style });
    }

    var row: u16 = 0;
    while (row < size.height) : (row += 1) {
        if (sides.left) surf.writeCell(0, row, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = self.style });
        if (sides.right) surf.writeCell(right_edge, row, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = self.style });
    }

    if (sides.top and sides.left) surf.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = self.style });
    if (sides.top and sides.right) surf.writeCell(right_edge, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = self.style });
    if (sides.bottom and sides.right) surf.writeCell(right_edge, bottom_edge, .{ .char = .{ .grapheme = "╯", .width = 1 }, .style = self.style });
    if (sides.bottom and sides.left) surf.writeCell(0, bottom_edge, .{ .char = .{ .grapheme = "╰", .width = 1 }, .style = self.style });

    // Add border labels
    for (self.labels) |label| {
        const text_len: u16 = @intCast(ctx.stringWidth(label.text));
        if (text_len == 0) continue;

        const text_row: u16 = switch (label.alignment) {
            .top_left, .top_center, .top_right => if (sides.top) 0 else continue,
            .bottom_left, .bottom_center, .bottom_right => if (sides.bottom) bottom_edge else continue,
        };

        var text_col: u16 = switch (label.alignment) {
            .top_left, .bottom_left => 1,
            .top_center, .bottom_center => @max((size.width - text_len) / 2, 1),
            .top_right, .bottom_right => @max(size.width - 1 - text_len, 1),
        };

        var iter = ctx.graphemeIterator(label.text);
        while (iter.next()) |grapheme| {
            const text = grapheme.bytes(label.text);
            const width: u16 = @intCast(ctx.stringWidth(text));
            surf.writeCell(text_col, text_row, .{
                .char = .{ .grapheme = text, .width = @intCast(width) },
                .style = self.style,
            });
            text_col += width;
        }
    }

    return surf;
}

test Border {
    const Text = @import("Text.zig");
    // Will be height=1, width=3
    const text: Text = .{ .text = "abc" };

    const border: Border = .{ .child = text.widget() };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    // Border will draw itself tightly around the child
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 10, .height = 10 },
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const surface = try border.draw(ctx);
    // Border should be the size of Text + 2
    try std.testing.expectEqual(5, surface.size.width);
    try std.testing.expectEqual(3, surface.size.height);
    // Border has 1 child
    try std.testing.expectEqual(1, surface.children.len);
    const child = surface.children[0];
    // The child is 1x3
    try std.testing.expectEqual(3, child.surface.size.width);
    try std.testing.expectEqual(1, child.surface.size.height);

    // With only the left side, the border is one column wide and as tall as the child
    const left: Border = .{ .child = text.widget(), .sides = .{ .top = false, .right = false, .bottom = false } };
    const left_surface = try left.draw(ctx);
    try std.testing.expectEqual(4, left_surface.size.width);
    try std.testing.expectEqual(1, left_surface.size.height);
    try std.testing.expectEqual(vxfw.RelativePoint{ .col = 1, .row = 0 }, left_surface.children[0].origin);
    try std.testing.expectEqualStrings("│", left_surface.readCell(0, 0).char.grapheme);

    // Corners draw only where both of their sides are on
    const top_bottom: Border = .{ .child = text.widget(), .sides = .{ .left = false, .right = false } };
    const top_bottom_surface = try top_bottom.draw(ctx);
    try std.testing.expectEqual(3, top_bottom_surface.size.width);
    try std.testing.expectEqual(3, top_bottom_surface.size.height);
    try std.testing.expectEqual(vxfw.RelativePoint{ .col = 0, .row = 1 }, top_bottom_surface.children[0].origin);
    try std.testing.expectEqualStrings("─", top_bottom_surface.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("─", top_bottom_surface.readCell(2, 2).char.grapheme);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
