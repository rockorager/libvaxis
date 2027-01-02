//! Cycles through frames for as long as it is drawn. Spinners with the same
//! frames and interval turn together.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const Spinner = @This();

/// Draws a blank cell when false
active: bool = true,
style: vaxis.Style = .{},
/// The graphemes to cycle through, one column each
frames: []const []const u8 = &.{ "⣶", "⣧", "⣏", "⡟", "⠿", "⢻", "⣹", "⣼" },
/// Milliseconds between frames
interval_ms: u32 = std.time.ms_per_s / 12,

pub fn widget(self: *const Spinner) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *const Spinner = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

/// The grapheme at a time on the awake clock, or "" if frames is empty
pub fn grapheme(self: *const Spinner, now: std.Io.Timestamp) []const u8 {
    if (self.frames.len == 0) return "";
    return self.frames[self.timing().index(milliseconds(now))];
}

/// Time until `grapheme` returns another frame, or null if it doesn't change
pub fn nextStep(self: *const Spinner, now: std.Io.Timestamp) ?u32 {
    return self.timing().nextStep(milliseconds(now));
}

pub fn draw(self: *const Spinner, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const size: vxfw.Size = .{
        .width = @max(1, ctx.min.width),
        .height = @max(1, ctx.min.height),
    };

    var surface: vxfw.Surface = .{
        .size = size,
        .widget = self.widget(),
        .buffer = try ctx.arena.alloc(vaxis.Cell, @as(usize, size.width) * size.height),
        .children = &.{},
    };
    @memset(surface.buffer, .{ .style = self.style });

    if (!self.active or self.frames.len == 0) return surface;

    surface.writeCell(0, 0, .{
        .char = .{
            .grapheme = self.grapheme(ctx.now),
            .width = 1,
        },
        .style = self.style,
    });
    surface.redrawAfter(self.nextStep(ctx.now));
    return surface;
}

fn timing(self: *const Spinner) vaxis.animation.Frames {
    return .{ .count = self.frames.len, .interval_ms = self.interval_ms };
}

fn milliseconds(now: std.Io.Timestamp) u64 {
    return @intCast(@max(now.toMilliseconds(), 0));
}

test Spinner {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{},
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    const default: Spinner = .{};
    const dots: Spinner = .{ .frames = &.{ "◐", "◓", "◑", "◒" }, .interval_ms = 1000 };
    const stopped: Spinner = .{ .active = false };
    for ([_]struct { Spinner, i64, []const u8, ?u32 }{
        .{ default, 0, "⣶", 83 },
        .{ default, 100, "⣧", 66 },
        .{ dots, 999, "◐", 1 },
        .{ dots, 1000, "◓", 1000 },
        .{ dots, 4000, "◐", 1000 },
        .{ .{ .frames = &.{"-"} }, 100, "-", null },
        .{ .{ .frames = &.{} }, 100, " ", null },
        .{ stopped, 100, " ", null },
    }) |case| {
        const spinner, const now_ms, const grapheme_want, const delay = case;
        ctx.now = .fromNanoseconds(@as(i96, now_ms) * std.time.ns_per_ms);
        const surface = try spinner.widget().draw(ctx);
        try std.testing.expectEqual(vxfw.Size{ .width = 1, .height = 1 }, surface.size);
        try std.testing.expectEqualStrings(grapheme_want, surface.readCell(0, 0).char.grapheme);
        try std.testing.expectEqual(delay, surface.nextRedraw());
    }
    try std.testing.expectEqualStrings("◓", dots.grapheme(.fromNanoseconds(std.time.ns_per_s)));
    try std.testing.expectEqual(1000, dots.nextStep(.fromNanoseconds(std.time.ns_per_s)));

    // The whole surface has the spinner style, including cells after the grapheme.
    const style: vaxis.Style = .{ .fg = .{ .index = 2 }, .bold = true };
    const styled: Spinner = .{ .style = style };
    ctx.min = .{ .width = 3, .height = 2 };
    const surface = try styled.widget().draw(ctx);
    try std.testing.expectEqual(vxfw.Size{ .width = 3, .height = 2 }, surface.size);
    for (surface.buffer, 0..) |cell, i| {
        if (i == 0) {
            try std.testing.expectEqualStrings(styled.grapheme(ctx.now), cell.char.grapheme);
            try std.testing.expectEqualDeep(style, cell.style);
        } else {
            try std.testing.expectEqualDeep(vaxis.Cell{ .style = style }, cell);
        }
    }
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
