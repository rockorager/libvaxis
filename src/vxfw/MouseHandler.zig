//! Sends mouse events to the widgets of a frame. `App` uses one. An app with a custom event loop can
//! use one too:
//!
//! 1. Call `update` with each new frame.
//! 2. Call `handleMouse` for each mouse event, and `exit` when the terminal loses focus.
//! 3. After each call, run the commands in `ctx.cmds` in order. Draw a frame if the mouse shape
//!    changed.
//! 4. Reset `ctx.consume_event` before the next event.
//!
//! The handler keeps the last frame and its widgets, and sends them `mouse_leave` during the next
//! `update`. Both must stay valid until then. Use `dispatch` alone for widgets with a shorter life.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const MouseHandler = @This();

last_frame: vxfw.Surface,
last_hits: []vxfw.HitResult = &.{},
mouse: ?vaxis.Mouse = null,
/// Whether a widget under the mouse declared the current mouse shape
shape_declared: bool = false,
/// Whether the last mouse event was consumed with a set_mouse_shape command. Its shape stays until
/// the next mouse event
shape_commanded: bool = false,

pub fn init(root: vxfw.Widget) MouseHandler {
    return .{ .last_frame = .{
        .size = .{ .width = 0, .height = 0 },
        .widget = root,
        .buffer = &.{},
        .children = &.{},
    } };
}

/// `gpa` must be the allocator in the `EventContext` of the other calls
pub fn deinit(self: *MouseHandler, gpa: Allocator) void {
    gpa.free(self.last_hits);
    self.* = undefined;
}

/// Stores `frame` for later mouse events. Sends `mouse_enter` and `mouse_leave` for widgets that
/// moved under or away from the mouse
pub fn update(self: *MouseHandler, ctx: *vxfw.EventContext, frame: vxfw.Surface) anyerror!void {
    self.last_frame = frame;
    const mouse = self.mouse orelse return;
    if (self.shape_commanded) return self.updateHits(ctx, mouse);
    const shape = self.declaredShape(mouse);
    try self.resetShape(ctx, shape);
    try self.updateHits(ctx, mouse);
    try applyShape(ctx, shape);
}

/// Sends `mouse_enter` and `mouse_leave`, then sends `mouse` to the widgets under it
pub fn handleMouse(self: *MouseHandler, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) anyerror!void {
    self.mouse = mouse;
    const shape = self.declaredShape(mouse);
    try self.resetShape(ctx, shape);
    try self.updateHits(ctx, mouse);
    const start = ctx.cmds.items.len;
    try dispatch(ctx, self.last_hits, mouse);
    self.shape_commanded = ctx.consume_event and for (ctx.cmds.items[start..]) |cmd| {
        if (cmd == .set_mouse_shape) break true;
    } else false;
    if (!self.shape_commanded) try applyShape(ctx, shape);
}

/// Sends `mouse_leave` to the widgets under the mouse and resets the mouse shape. The mouse has no
/// position until the next mouse event, and the widgets under it then get `mouse_enter` again
pub fn exit(self: *MouseHandler, ctx: *vxfw.EventContext) anyerror!void {
    if (self.shape_declared or self.shape_commanded) try ctx.setMouseShape(.default);
    self.shape_declared = false;
    self.shape_commanded = false;
    for (self.last_hits) |hit| try hit.widget.handleEvent(ctx, .mouse_leave);
    ctx.consume_event = false;
    ctx.alloc.free(self.last_hits);
    self.last_hits = &.{};
    self.mouse = null;
}

/// Sends `mouse` to `hits`, as listed by `Surface.hitTest`, until a widget consumes it: first the
/// capture handlers from the outside in, then the innermost widget, then the others from the inside
/// out
pub fn dispatch(ctx: *vxfw.EventContext, hits: []const vxfw.HitResult, mouse: vaxis.Mouse) anyerror!void {
    if (hits.len == 0) return;
    const target = hits[hits.len - 1];
    const ancestors = hits[0 .. hits.len - 1];

    ctx.phase = .capturing;
    for (ancestors) |hit| {
        try hit.widget.captureEvent(ctx, .{ .mouse = localMouse(mouse, hit) });
        if (ctx.consume_event) return;
    }

    ctx.phase = .at_target;
    try target.widget.handleEvent(ctx, .{ .mouse = localMouse(mouse, target) });
    if (ctx.consume_event) return;

    ctx.phase = .bubbling;
    var i = ancestors.len;
    while (i > 0) {
        i -= 1;
        try ancestors[i].widget.handleEvent(ctx, .{ .mouse = localMouse(mouse, ancestors[i]) });
        if (ctx.consume_event) return;
    }
}

fn localMouse(mouse: vaxis.Mouse, hit: vxfw.HitResult) vaxis.Mouse {
    var local = mouse;
    local.col = @intCast(hit.local.col);
    local.row = @intCast(hit.local.row);
    return local;
}

fn updateHits(self: *MouseHandler, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) anyerror!void {
    var list: std.ArrayList(vxfw.HitResult) = .empty;
    defer list.deinit(ctx.alloc);
    if (self.framePoint(mouse)) |point| try self.last_frame.hitTest(ctx.alloc, &list, point);
    const hits = try list.toOwnedSlice(ctx.alloc);
    errdefer ctx.alloc.free(hits);

    for (self.last_hits) |hit| {
        if (!contains(hits, hit.widget)) try hit.widget.handleEvent(ctx, .mouse_leave);
    }
    for (hits) |hit| {
        if (!contains(self.last_hits, hit.widget)) try hit.widget.handleEvent(ctx, .mouse_enter);
    }
    ctx.consume_event = false;

    ctx.alloc.free(self.last_hits);
    self.last_hits = hits;
}

fn contains(hits: []const vxfw.HitResult, widget: vxfw.Widget) bool {
    for (hits) |hit| if (hit.widget.eql(widget)) return true;
    return false;
}

/// The mouse position in the last frame, or null outside it
fn framePoint(self: *const MouseHandler, mouse: vaxis.Mouse) ?vxfw.Point {
    const size = self.last_frame.size;
    if (mouse.row < 0 or mouse.col < 0) return null;
    if (mouse.row >= size.height or mouse.col >= size.width) return null;
    return .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) };
}

fn declaredShape(self: *const MouseHandler, mouse: vaxis.Mouse) ?vaxis.Mouse.Shape {
    return self.last_frame.mouseShape(self.framePoint(mouse) orelse return null);
}

/// Drops the last declared shape when `shape` is null. Call it before the event handlers, so that
/// their set_mouse_shape commands stay
fn resetShape(self: *MouseHandler, ctx: *vxfw.EventContext, shape: ?vaxis.Mouse.Shape) Allocator.Error!void {
    if (self.shape_declared and shape == null) try applyShape(ctx, .default);
    self.shape_declared = shape != null;
}

/// Unlike `EventContext.setMouseShape`, does not ask for a redraw
fn applyShape(ctx: *vxfw.EventContext, shape: ?vaxis.Mouse.Shape) Allocator.Error!void {
    if (shape) |declared| try ctx.cmds.append(ctx.alloc, .{ .set_mouse_shape = declared });
}

const TestWidget = struct {
    name: u8,
    log: *std.ArrayList(u8),
    consume_in: ?vxfw.EventContext.Phase = null,

    fn widget(self: *TestWidget) vxfw.Widget {
        return .{ .userdata = self, .captureHandler = handle, .eventHandler = handle, .drawFn = draw };
    }

    fn surface(self: *TestWidget, width: u16, children: []vxfw.SubSurface) vxfw.Surface {
        return .{
            .size = .{ .width = width, .height = 1 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }

    fn handle(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *TestWidget = @ptrCast(@alignCast(ptr));
        switch (event) {
            .mouse_enter => try self.log.print(std.testing.allocator, "{c}:enter ", .{self.name}),
            .mouse_leave => try self.log.print(std.testing.allocator, "{c}:leave ", .{self.name}),
            .mouse => |mouse| {
                try self.log.print(std.testing.allocator, "{c}:{t}@{d} ", .{ self.name, ctx.phase, mouse.col });
                if (self.consume_in == ctx.phase) ctx.consumeEvent();
            },
            else => {},
        }
    }

    fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        unreachable;
    }
};

fn testMotion(col: i16, row: i16) vaxis.Mouse {
    return .{ .col = col, .row = row, .button = .none, .mods = .{}, .type = .motion };
}

test MouseHandler {
    const gpa = std.testing.allocator;
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(gpa);
    var parent: TestWidget = .{ .name = 'p', .log = &log };
    var child: TestWidget = .{ .name = 'c', .log = &log };
    var children = [_]vxfw.SubSurface{.{ .origin = .{ .row = 0, .col = 2 }, .surface = child.surface(2, &.{}) }};
    const frame = parent.surface(4, &children);

    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    var handler: MouseHandler = .init(parent.widget());
    defer handler.deinit(gpa);

    try handler.update(&ctx, frame);
    try std.testing.expectEqualStrings("", log.items);

    try handler.handleMouse(&ctx, testMotion(3, 0));
    try std.testing.expectEqualStrings(
        "p:enter c:enter p:capturing@3 c:at_target@1 p:bubbling@3 ",
        log.items,
    );

    log.clearRetainingCapacity();
    try handler.update(&ctx, parent.surface(4, &.{}));
    try std.testing.expectEqualStrings("c:leave ", log.items);

    log.clearRetainingCapacity();
    try handler.exit(&ctx);
    try std.testing.expectEqualStrings("p:leave ", log.items);

    log.clearRetainingCapacity();
    try handler.update(&ctx, frame);
    try std.testing.expectEqualStrings("", log.items);
    try handler.handleMouse(&ctx, testMotion(0, 0));
    try std.testing.expectEqualStrings("p:enter p:at_target@0 ", log.items);
}

test "dispatch stops when a widget consumes the event" {
    const gpa = std.testing.allocator;
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(gpa);
    var parent: TestWidget = .{ .name = 'p', .log = &log };
    var child: TestWidget = .{ .name = 'c', .log = &log };
    const hits = [_]vxfw.HitResult{
        .{ .local = .{ .row = 0, .col = 3 }, .widget = parent.widget() },
        .{ .local = .{ .row = 0, .col = 1 }, .widget = child.widget() },
    };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };

    child.consume_in = .at_target;
    try dispatch(&ctx, &hits, testMotion(3, 0));
    try std.testing.expectEqualStrings("p:capturing@3 c:at_target@1 ", log.items);

    log.clearRetainingCapacity();
    ctx.consume_event = false;
    parent.consume_in = .capturing;
    try dispatch(&ctx, &hits, testMotion(3, 0));
    try std.testing.expectEqualStrings("p:capturing@3 ", log.items);

    log.clearRetainingCapacity();
    ctx.consume_event = false;
    child.consume_in = null;
    parent.consume_in = .bubbling;
    var root: TestWidget = .{ .name = 'r', .log = &log };
    const nested = [_]vxfw.HitResult{.{ .local = .{ .row = 0, .col = 5 }, .widget = root.widget() }} ++ hits;
    try dispatch(&ctx, &nested, testMotion(5, 0));
    try std.testing.expectEqualStrings(
        "r:capturing@5 p:capturing@3 c:at_target@1 p:bubbling@3 ",
        log.items,
    );
}

test "a mouse outside the frame leaves the hovered widget" {
    const gpa = std.testing.allocator;
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(gpa);
    var widget: TestWidget = .{ .name = 'w', .log = &log };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    var handler: MouseHandler = .init(widget.widget());
    defer handler.deinit(gpa);
    try handler.update(&ctx, widget.surface(1, &.{}));

    for ([_]vaxis.Mouse{ testMotion(-1, 0), testMotion(0, -1), testMotion(1, 0), testMotion(0, 1) }) |outside| {
        log.clearRetainingCapacity();
        try handler.handleMouse(&ctx, testMotion(0, 0));
        try handler.handleMouse(&ctx, outside);
        try std.testing.expectEqualStrings("w:enter w:at_target@0 w:leave ", log.items);
    }

    log.clearRetainingCapacity();
    try handler.handleMouse(&ctx, testMotion(0, 0));
    handler.mouse = testMotion(-1, 0);
    try handler.update(&ctx, widget.surface(1, &.{}));
    try std.testing.expectEqualStrings("w:enter w:at_target@0 w:leave ", log.items);
}

test "the declared mouse shape becomes a command" {
    const gpa = std.testing.allocator;
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(gpa);
    var widget: TestWidget = .{ .name = 'w', .log = &log };
    var frame = widget.surface(1, &.{});
    frame.widget.mouse_shape = .pointer;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    var handler: MouseHandler = .init(widget.widget());
    defer handler.deinit(gpa);
    try handler.update(&ctx, frame);
    try std.testing.expectEqual(0, ctx.cmds.items.len);

    for ([_]struct { i16, vaxis.Mouse.Shape }{ .{ 0, .pointer }, .{ 1, .default } }) |case| {
        ctx.cmds.clearRetainingCapacity();
        try handler.handleMouse(&ctx, testMotion(case[0], 0));
        try std.testing.expectEqual(1, ctx.cmds.items.len);
        try std.testing.expectEqual(case[1], ctx.cmds.items[0].set_mouse_shape);
    }
}

test "a consumed mouse_enter or mouse_leave does not stop the next mouse event" {
    const gpa = std.testing.allocator;
    const Probe = struct {
        const Self = @This();

        presses: usize = 0,

        fn widget(self: *Self) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = handle, .drawFn = TestWidget.draw };
        }

        fn handle(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            switch (event) {
                .mouse_enter, .mouse_leave => ctx.consumeEvent(),
                .mouse => self.presses += 1,
                else => {},
            }
        }
    };
    var parent: Probe = .{};
    var child: Probe = .{};
    var children = [_]vxfw.SubSurface{.{ .origin = .{ .row = 0, .col = 0 }, .surface = .{
        .size = .{ .width = 1, .height = 1 },
        .widget = child.widget(),
        .buffer = &.{},
        .children = &.{},
    } }};
    const frame: vxfw.Surface = .{
        .size = .{ .width = 1, .height = 1 },
        .widget = parent.widget(),
        .buffer = &.{},
        .children = &children,
    };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = gpa, .cmds = .empty };
    defer ctx.cmds.deinit(gpa);
    var handler: MouseHandler = .init(parent.widget());
    defer handler.deinit(gpa);
    try handler.update(&ctx, frame);

    const press: vaxis.Mouse = .{ .col = 0, .row = 0, .button = .left, .mods = .{}, .type = .press };
    try handler.handleMouse(&ctx, press);
    try std.testing.expectEqual(1, child.presses);
    try std.testing.expectEqual(1, parent.presses);

    var without_child = frame;
    without_child.children = &.{};
    try handler.update(&ctx, without_child);
    try std.testing.expect(!ctx.consume_event);
    try handler.exit(&ctx);
    try std.testing.expect(!ctx.consume_event);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
