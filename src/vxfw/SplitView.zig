//! Divides its space between two widgets, side by side or stacked. Nest SplitViews to make a tree.
//!
//! Drag the separator to resize. Needs a finite maximum size, and fills it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const SplitView = @This();

pub const Direction = enum {
    /// Side by side
    row,
    /// Stacked
    column,
};

pub const Side = enum { first, second };

pub const Size = union(enum) {
    /// The first side's share, from 0 to 1. Both sides scale with the available space
    ratio: f32,
    /// Columns or rows of the first side. The second side gets the rest
    first: u16,
    /// Columns or rows of the second side. The first side gets the rest
    second: u16,
};

/// Columns or rows
pub const MinSize = struct {
    first: u16 = 0,
    second: u16 = 0,
};

/// Left or top
first: vxfw.Widget,
/// Right or bottom
second: vxfw.Widget,
direction: Direction = .row,
/// Dragging the separator updates the value and keeps the tag
size: Size = .{ .ratio = 0.5 },
/// Wins over `size`. Without space for both minimums, the sides share the space in proportion to them
min_size: MinSize = .{},
/// Whether the user can drag the separator
resizable: bool = true,
/// Gives one side all the space and hides the other. Does not change `size`
zoomed: ?Side = null,
/// Whether to draw a separator line. Without one, drag the first column or row of the second side,
/// which still gets the press but not the drag
separator: bool = true,
style: vaxis.Style = .{},
/// Separator style under the mouse and during a drag. Null uses `style`
active_style: ?vaxis.Style = null,

// State
drag: enum { none, pressed, moved } = .none,
hovered: bool = false,
/// The last drawn layout, or null when zoomed
layout: ?Layout = null,

const Layout = struct {
    /// Available space without the separator
    total: u16,
    first: u16,
};

pub fn widget(self: *const SplitView) vxfw.Widget {
    return .{
        .userdata = @constCast(self),
        .captureHandler = typeErasedCaptureHandler,
        .eventHandler = typeErasedEventHandler,
        .drawFn = typeErasedDrawFn,
    };
}

/// Handles drags before the children, which may be under the mouse by then
fn typeErasedCaptureHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *SplitView = @ptrCast(@alignCast(ptr));
    if (event == .mouse) try self.handleMouse(ctx, event.mouse);
}

fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *SplitView = @ptrCast(@alignCast(ptr));
    switch (event) {
        .mouse => |mouse| if (ctx.phase == .at_target) try self.handleMouse(ctx, mouse),
        .mouse_leave => {
            try self.cancelDrag(ctx);
            self.setHovered(ctx, false);
        },
        else => {},
    }
}

fn handleMouse(self: *SplitView, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) Allocator.Error!void {
    const layout = self.layout orelse return self.cancelDrag(ctx);
    if (!self.resizable) return self.cancelDrag(ctx);
    const position: u16 = @intCast(@max(0, switch (self.direction) {
        .row => mouse.col,
        .column => mouse.row,
    }));
    const on_separator = position == layout.first;

    switch (mouse.type) {
        .press => {
            self.drag = if (on_separator and mouse.button == .left) .pressed else .none;
            self.setHovered(ctx, on_separator);
        },
        .drag => if (self.drag != .none) {
            self.drag = .moved;
            self.resize(position);
            try ctx.setMouseShape(self.resizeShape());
            return ctx.consumeAndRedraw();
        },
        .release => {
            const moved = self.drag == .moved;
            self.drag = .none;
            self.setHovered(ctx, on_separator);
            if (!moved) return;
            try ctx.setMouseShape(if (on_separator) self.resizeShape() else .default);
            ctx.consumeAndRedraw();
        },
        .motion => {
            self.drag = .none;
            self.setHovered(ctx, on_separator);
        },
    }
}

fn cancelDrag(self: *SplitView, ctx: *vxfw.EventContext) Allocator.Error!void {
    const moved = self.drag == .moved;
    self.drag = .none;
    if (moved) try ctx.setMouseShape(.default);
}

fn setHovered(self: *SplitView, ctx: *vxfw.EventContext, hovered: bool) void {
    if (self.hovered == hovered) return;
    self.hovered = hovered;
    if (self.active_style != null) ctx.redraw = true;
}

fn resizeShape(self: *const SplitView) vaxis.Mouse.Shape {
    return switch (self.direction) {
        .row => .@"ew-resize",
        .column => .@"ns-resize",
    };
}

/// Moves the separator to `position`
fn resize(self: *SplitView, position: u16) void {
    const layout = &self.layout.?;
    const first = self.limit(position, layout.total);
    if (first == layout.first) return;
    layout.first = first;
    switch (self.size) {
        .ratio => |*ratio| ratio.* = @as(f32, @floatFromInt(first)) / @as(f32, @floatFromInt(layout.total)),
        .first => |*size| size.* = first,
        .second => |*size| size.* = layout.total - first,
    }
}

/// The first side's size, given `total` for both sides
fn firstSize(self: *const SplitView, total: u16) u16 {
    return self.limit(switch (self.size) {
        .ratio => |ratio| @round(std.math.clamp(ratio, 0, 1) * @as(f32, @floatFromInt(total))),
        .first => |size| size,
        .second => |size| total -| size,
    }, total);
}

fn limit(self: *const SplitView, size: u16, total: u16) u16 {
    const min = self.min_size;
    const min_total = @as(u32, min.first) + min.second;
    if (min_total > total) return @intCast((@as(u32, total) * min.first + min_total / 2) / min_total);
    return std.math.clamp(size, min.first, total - min.second);
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *SplitView = @ptrCast(@alignCast(ptr));
    const max = ctx.max.size();
    var children: std.ArrayList(vxfw.SubSurface) = try .initCapacity(ctx.arena, 3);

    if (self.zoomed) |side| {
        self.layout = null;
        self.hovered = false;
        try drawSide(ctx, &children, switch (side) {
            .first => self.first,
            .second => self.second,
        }, .{ .row = 0, .col = 0 }, max);
    } else {
        const length = switch (self.direction) {
            .row => max.width,
            .column => max.height,
        };
        const total = length -| @intFromBool(self.separator);
        const first = self.firstSize(total);
        self.layout = .{ .total = total, .first = first };

        try drawSide(ctx, &children, self.first, .{ .row = 0, .col = 0 }, self.sideSize(max, first));
        const second_origin = self.originAt(first + @intFromBool(self.separator));
        try drawSide(ctx, &children, self.second, second_origin, self.sideSize(max, total - first));
        if (first < length) children.appendAssumeCapacity(.{
            .origin = self.originAt(first),
            .surface = try self.drawSeparator(ctx.arena, self.sideSize(max, 1)),
        });
    }

    return .{
        .size = max,
        .widget = self.widget(),
        .buffer = &.{},
        .children = children.items,
    };
}

fn drawSide(
    ctx: vxfw.DrawContext,
    children: *std.ArrayList(vxfw.SubSurface),
    side: vxfw.Widget,
    origin: vxfw.RelativePoint,
    size: vxfw.Size,
) Allocator.Error!void {
    if (size.width == 0 or size.height == 0) return;
    children.appendAssumeCapacity(.{
        .origin = origin,
        .surface = try side.draw(ctx.withConstraints(size, .fromSize(size))),
    });
}

fn sideSize(self: *const SplitView, max: vxfw.Size, length: u16) vxfw.Size {
    return switch (self.direction) {
        .row => .{ .width = length, .height = max.height },
        .column => .{ .width = max.width, .height = length },
    };
}

fn originAt(self: *const SplitView, offset: u16) vxfw.RelativePoint {
    return switch (self.direction) {
        .row => .{ .row = 0, .col = @intCast(offset) },
        .column => .{ .row = @intCast(offset), .col = 0 },
    };
}

/// Has no event handlers, so without a separator line, clicks reach the second side below it
fn drawSeparator(self: *SplitView, arena: Allocator, size: vxfw.Size) Allocator.Error!vxfw.Surface {
    const separator_widget: vxfw.Widget = .{
        .userdata = self,
        .drawFn = typeErasedDrawFn,
        .mouse_shape = if (self.resizable) self.resizeShape() else null,
    };
    if (!self.separator) return .{
        .size = size,
        .widget = separator_widget,
        .buffer = &.{},
        .children = &.{},
    };
    const surface: vxfw.Surface = try .init(arena, separator_widget, size);
    const active = self.resizable and (self.hovered or self.drag != .none);
    @memset(surface.buffer, .{
        .char = .{ .grapheme = switch (self.direction) {
            .row => "│",
            .column => "─",
        }, .width = 1 },
        .style = if (active) self.active_style orelse self.style else self.style,
    });
    return surface;
}

/// Records its last size and the mouse events it gets
const TestPane = struct {
    size: ?vxfw.Size = null,
    events: usize = 0,

    fn widget(self: *TestPane) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw, .eventHandler = handle };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *TestPane = @ptrCast(@alignCast(ptr));
        self.size = ctx.max.size();
        return .init(ctx.arena, self.widget(), ctx.max.size());
    }

    fn handle(ptr: *anyopaque, _: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *TestPane = @ptrCast(@alignCast(ptr));
        if (event == .mouse) self.events += 1;
    }
};

/// Draws a widget and sends it mouse events, as `App` does
const TestScreen = struct {
    arena: std.heap.ArenaAllocator,
    ctx: vxfw.EventContext,
    mouse: vxfw.MouseHandler,
    root: vxfw.Widget,
    size: vxfw.Size,
    shape: vaxis.Mouse.Shape = .default,

    fn init(root: vxfw.Widget, size: vxfw.Size) TestScreen {
        vxfw.DrawContext.init(.unicode);
        return .{
            .arena = .init(std.testing.allocator),
            .ctx = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty },
            .mouse = .init(root),
            .root = root,
            .size = size,
        };
    }

    fn deinit(self: *TestScreen) void {
        self.mouse.deinit(std.testing.allocator);
        self.ctx.cmds.deinit(std.testing.allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    fn draw(self: *TestScreen) !vxfw.Surface {
        const surface = try self.root.draw(.{
            .arena = self.arena.allocator(),
            .min = .{},
            .max = .fromSize(self.size),
            .now = .zero,
            .cell_size = .{ .width = 10, .height = 20 },
        });
        try self.mouse.update(&self.ctx, surface);
        self.runCommands();
        return surface;
    }

    fn send(self: *TestScreen, kind: vaxis.Mouse.Type, col: i16, row: i16) !void {
        self.ctx.consume_event = false;
        try self.mouse.handleMouse(&self.ctx, .{
            .col = col,
            .row = row,
            .type = kind,
            .button = if (kind == .motion) .none else .left,
            .mods = .{},
        });
        self.runCommands();
        _ = try self.draw();
    }

    fn runCommands(self: *TestScreen) void {
        for (self.ctx.cmds.items) |cmd| {
            if (cmd == .set_mouse_shape) self.shape = cmd.set_mouse_shape;
        }
        self.ctx.cmds.clearRetainingCapacity();
    }
};

test "size and min_size divide the space in both directions" {
    const Case = struct { size: Size = .{ .ratio = 0.5 }, min: MinSize = .{}, expected: [2]u16 };
    const cases = [_]Case{
        .{ .expected = .{ 10, 10 } },
        .{ .size = .{ .ratio = 0.25 }, .expected = .{ 5, 15 } },
        .{ .size = .{ .ratio = 1.5 }, .expected = .{ 20, 0 } },
        .{ .size = .{ .first = 6 }, .expected = .{ 6, 14 } },
        .{ .size = .{ .second = 6 }, .expected = .{ 14, 6 } },
        .{ .size = .{ .first = 90 }, .expected = .{ 20, 0 } },
        .{ .size = .{ .first = 6 }, .min = .{ .first = 8 }, .expected = .{ 8, 12 } },
        .{ .size = .{ .first = 18 }, .min = .{ .second = 5 }, .expected = .{ 15, 5 } },
        .{ .size = .{ .second = 18 }, .min = .{ .first = 5, .second = 15 }, .expected = .{ 5, 15 } },
        .{ .min = .{ .first = 15, .second = 15 }, .expected = .{ 10, 10 } },
        .{ .size = .{ .first = 18 }, .min = .{ .first = 10, .second = 30 }, .expected = .{ 5, 15 } },
        .{ .min = .{ .first = 65535, .second = 65535 }, .expected = .{ 10, 10 } },
    };
    for (cases) |case| for ([_]Direction{ .row, .column }) |direction| {
        var panes: [2]TestPane = .{ .{}, .{} };
        const split: SplitView = .{
            .first = panes[0].widget(),
            .second = panes[1].widget(),
            .direction = direction,
            .size = case.size,
            .min_size = case.min,
        };
        var screen: TestScreen = .init(split.widget(), switch (direction) {
            .row => .{ .width = 21, .height = 4 },
            .column => .{ .width = 4, .height = 21 },
        });
        defer screen.deinit();
        const surface = try screen.draw();
        try std.testing.expectEqual(screen.size, surface.size);
        for (panes, case.expected) |pane, expected| {
            const size: vxfw.Size = switch (direction) {
                .row => .{ .width = expected, .height = 4 },
                .column => .{ .width = 4, .height = expected },
            };
            try std.testing.expectEqual(if (expected == 0) null else size, pane.size);
        }
    };
}

test "a fixed size survives a smaller window" {
    var panes: [2]TestPane = .{ .{}, .{} };
    var split: SplitView = .{ .first = panes[0].widget(), .second = panes[1].widget(), .size = .{ .first = 12 } };
    var screen: TestScreen = .init(split.widget(), .{ .width = 8, .height = 2 });
    defer screen.deinit();
    _ = try screen.draw();
    try std.testing.expectEqual(7, panes[0].size.?.width);
    screen.size.width = 30;
    _ = try screen.draw();
    try std.testing.expectEqual(12, panes[0].size.?.width);
}

test "dragging the separator resizes and keeps the kind of size" {
    const cases = [_]struct { Size, Size }{
        .{ .{ .ratio = 0.5 }, .{ .ratio = 0.2 } },
        .{ .{ .first = 10 }, .{ .first = 4 } },
        .{ .{ .second = 10 }, .{ .second = 16 } },
    };
    for (cases) |case| {
        var panes: [2]TestPane = .{ .{}, .{} };
        var split: SplitView = .{
            .first = panes[0].widget(),
            .second = panes[1].widget(),
            .size = case[0],
            .min_size = .{ .first = 2 },
        };
        var screen: TestScreen = .init(split.widget(), .{ .width = 21, .height = 4 });
        defer screen.deinit();
        _ = try screen.draw();

        try screen.send(.motion, 10, 1);
        try std.testing.expectEqual(.@"ew-resize", screen.shape);
        try screen.send(.press, 10, 1);
        try screen.send(.drag, 4, 1);
        try std.testing.expectEqual(case[1], split.size);
        try std.testing.expectEqual(4, panes[0].size.?.width);

        try screen.send(.drag, 0, 1);
        try std.testing.expectEqual(2, panes[0].size.?.width);
        try std.testing.expectEqual(.@"ew-resize", screen.shape);
        try screen.send(.release, 0, 1);
        try std.testing.expectEqual(.default, screen.shape);
        try screen.send(.drag, 8, 1);
        try std.testing.expectEqual(2, panes[0].size.?.width);
        try std.testing.expectEqual(1, panes[0].events + panes[1].events);
    }
}

test "a drag stops at the other side's minimum, and keeps the size without space for both" {
    var panes: [2]TestPane = .{ .{}, .{} };
    var split: SplitView = .{
        .first = panes[0].widget(),
        .second = panes[1].widget(),
        .size = .{ .first = 10 },
        .min_size = .{ .first = 5, .second = 5 },
    };
    var screen: TestScreen = .init(split.widget(), .{ .width = 21, .height = 4 });
    defer screen.deinit();
    _ = try screen.draw();
    try screen.send(.press, 10, 1);
    try screen.send(.drag, 19, 1);
    try std.testing.expectEqual(Size{ .first = 15 }, split.size);
    try screen.send(.release, 19, 1);

    screen.size.width = 9;
    _ = try screen.draw();
    try std.testing.expectEqual(4, panes[0].size.?.width);
    try screen.send(.press, 4, 1);
    try screen.send(.drag, 1, 1);
    try std.testing.expectEqual(4, panes[0].size.?.width);
    try std.testing.expectEqual(Size{ .first = 15 }, split.size);
}

test "a split that is not resizable ignores the mouse" {
    var panes: [2]TestPane = .{ .{}, .{} };
    var split: SplitView = .{ .first = panes[0].widget(), .second = panes[1].widget(), .resizable = false };
    var screen: TestScreen = .init(split.widget(), .{ .width = 21, .height = 4 });
    defer screen.deinit();
    _ = try screen.draw();
    try screen.send(.press, 10, 1);
    try std.testing.expectEqual(.default, screen.shape);
    try screen.send(.drag, 4, 1);
    try std.testing.expectEqual(10, panes[0].size.?.width);
}

test SplitView {
    var panes: [3]TestPane = .{ .{}, .{}, .{} };
    var inner: SplitView = .{
        .first = panes[1].widget(),
        .second = panes[2].widget(),
        .direction = .column,
    };
    var outer: SplitView = .{ .first = panes[0].widget(), .second = inner.widget() };
    var screen: TestScreen = .init(outer.widget(), .{ .width = 21, .height = 11 });
    defer screen.deinit();
    _ = try screen.draw();

    try screen.send(.press, 15, 5);
    try std.testing.expectEqual(.@"ns-resize", screen.shape);
    try screen.send(.drag, 15, 2);
    try screen.send(.release, 15, 2);
    try std.testing.expectEqual(vxfw.Size{ .width = 10, .height = 2 }, panes[1].size.?);
    try std.testing.expectEqual(vxfw.Size{ .width = 10, .height = 8 }, panes[2].size.?);
    try std.testing.expectEqual(10, panes[0].size.?.width);

    try screen.send(.press, 10, 1);
    try screen.send(.drag, 14, 1);
    try std.testing.expectEqual(.@"ew-resize", screen.shape);
    try std.testing.expectEqual(14, panes[0].size.?.width);
    try std.testing.expectEqual(vxfw.Size{ .width = 6, .height = 2 }, panes[1].size.?);
}

test "zoom gives one side all the space and restores the layout after" {
    var panes: [3]TestPane = .{ .{}, .{}, .{} };
    var inner: SplitView = .{ .first = panes[1].widget(), .second = panes[2].widget(), .direction = .column };
    var outer: SplitView = .{ .first = panes[0].widget(), .second = inner.widget() };
    var screen: TestScreen = .init(outer.widget(), .{ .width = 21, .height = 11 });
    defer screen.deinit();

    outer.zoomed = .second;
    inner.zoomed = .first;
    _ = try screen.draw();
    try std.testing.expectEqual(null, panes[0].size);
    try std.testing.expectEqual(screen.size, panes[1].size.?);
    try std.testing.expectEqual(null, panes[2].size);
    try screen.send(.motion, 10, 5);
    try std.testing.expectEqual(.default, screen.shape);

    outer.zoomed = null;
    inner.zoomed = null;
    _ = try screen.draw();
    try std.testing.expectEqual(vxfw.Size{ .width = 10, .height = 11 }, panes[0].size.?);
    try std.testing.expectEqual(vxfw.Size{ .width = 10, .height = 5 }, panes[1].size.?);
}

test "the mouse shape resets when a drag is cut short" {
    for ([_]bool{ true, false }) |zoom| {
        var panes: [3]TestPane = .{ .{}, .{}, .{} };
        var inner: SplitView = .{ .first = panes[1].widget(), .second = panes[2].widget() };
        var outer: SplitView = .{ .first = panes[0].widget(), .second = inner.widget() };
        var screen: TestScreen = .init(outer.widget(), .{ .width = 43, .height = 4 });
        defer screen.deinit();
        _ = try screen.draw();

        try screen.send(.press, 32, 1);
        try screen.send(.drag, 28, 1);
        try std.testing.expectEqual(.@"ew-resize", screen.shape);
        if (zoom) inner.zoomed = .first;
        _ = try screen.draw();
        try screen.send(.drag, if (zoom) 30 else 5, 1);
        try std.testing.expectEqual(.default, screen.shape);

        inner.zoomed = null;
        _ = try screen.draw();
        try screen.send(.drag, 35, 1);
        try std.testing.expectEqual(6, panes[1].size.?.width);
    }
}

test "without a separator the second side's edge resizes and still gets clicks" {
    var panes: [2]TestPane = .{ .{}, .{} };
    var split: SplitView = .{
        .first = panes[0].widget(),
        .second = panes[1].widget(),
        .direction = .column,
        .separator = false,
    };
    var screen: TestScreen = .init(split.widget(), .{ .width = 8, .height = 10 });
    defer screen.deinit();
    _ = try screen.draw();
    try std.testing.expectEqual(5, panes[1].size.?.height);

    try screen.send(.press, 3, 5);
    try std.testing.expectEqual(.@"ns-resize", screen.shape);
    try screen.send(.release, 3, 5);
    try std.testing.expectEqual(2, panes[1].events);

    try screen.send(.press, 3, 5);
    try screen.send(.drag, 3, 7);
    try screen.send(.release, 3, 7);
    try std.testing.expectEqual(3, panes[1].size.?.height);
    try std.testing.expectEqual(3, panes[1].events);
}

test "the separator uses active_style under the mouse" {
    var panes: [2]TestPane = .{ .{}, .{} };
    const active: vaxis.Style = .{ .bold = true };
    var split: SplitView = .{ .first = panes[0].widget(), .second = panes[1].widget(), .active_style = active };
    var screen: TestScreen = .init(split.widget(), .{ .width = 21, .height = 4 });
    defer screen.deinit();
    for ([_]struct { i16, bool }{ .{ 10, true }, .{ 3, false } }) |case| {
        _ = try screen.draw();
        screen.ctx.redraw = false;
        try screen.send(.motion, case[0], 1);
        try std.testing.expect(screen.ctx.redraw);
        const surface = try screen.draw();
        const cell = surface.children[2].surface.readCell(0, 0);
        try std.testing.expectEqualStrings("│", cell.char.grapheme);
        try std.testing.expectEqual(case[1], cell.style.bold);
    }
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
