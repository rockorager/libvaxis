//! Fades a child in and out over the cells below it. Without known terminal
//! colors, the child shows and hides at once. Images in the child don't fade.
//! `opacity` lets an app recolor them. A hidden child keeps its size in the
//! layout, and it hides images below it for the whole fade.

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const Fade = @This();

// User supplied values
child: vxfw.Widget,
/// How long a full fade takes. A partial fade runs at the same speed.
duration_ms: u32 = 160,
/// The longest time between redraws
step_ms: u32 = 40,
easing: vaxis.animation.Easing = .linear,
/// Shows the child before the first `show` or `hide`
initially_shown: bool = false,
/// Called after a fade out, once a frame without the child is drawn. It is
/// called even if the child wasn't on screen. The fade and its child can be
/// freed here. Cancel the pending ticks of widgets in the child first.
onHidden: ?*const fn (userdata: ?*anyopaque, ctx: *vxfw.EventContext) anyerror!void = null,
userdata: ?*anyopaque = null,

// State
current: ?vaxis.animation.Transition = null,
end_pending: bool = false,
last_frame_due: bool = false,

pub fn widget(self: *Fade) vxfw.Widget {
    return .{
        .userdata = self,
        .eventHandler = typeErasedEventHandler,
        .drawFn = typeErasedDrawFn,
        .measureFn = typeErasedMeasureFn,
    };
}

fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *Fade = @ptrCast(@alignCast(ptr));
    if (event == .tick) try self.handleTick(ctx);
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *Fade = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

fn typeErasedMeasureFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Size {
    const self: *Fade = @ptrCast(@alignCast(ptr));
    return self.child.measure(ctx);
}

/// Fades the child in from its current opacity
pub fn show(self: *Fade, ctx: *vxfw.EventContext) Allocator.Error!void {
    try self.fadeTo(1, ctx);
}

/// Fades the child out from its current opacity
pub fn hide(self: *Fade, ctx: *vxfw.EventContext) Allocator.Error!void {
    try self.fadeTo(0, ctx);
}

/// Whether the child is shown or fading in
pub fn isShown(self: *const Fade) bool {
    return self.transition().to > 0;
}

/// Stops at the current opacity without calling `onHidden`. Call it before
/// freeing a fade that may be running.
pub fn stop(self: *Fade, ctx: *vxfw.EventContext) Allocator.Error!void {
    try ctx.cancelTicks(self.widget());
    self.end_pending = false;
    var stopped = self.transition();
    stopped.jump(stopped.value(ctx.now()));
    self.current = stopped;
    ctx.redraw = true;
}

fn fadeTo(self: *Fade, to: f32, ctx: *vxfw.EventContext) Allocator.Error!void {
    var next = self.transition();
    if (next.to == to) return;
    const now = ctx.now();
    next.set(to, now);
    next.duration_ms = @intFromFloat(@as(f64, @floatFromInt(self.duration_ms)) * @abs(next.to - next.from));

    try ctx.cancelTicks(self.widget());
    self.end_pending = to == 0;
    self.last_frame_due = self.end_pending;
    if (self.end_pending) {
        const deadline = now.addDuration(.fromMilliseconds(next.duration_ms));
        try ctx.addCmd(.{ .tick = .{ .deadline = deadline, .widget = self.widget() } });
    }
    self.current = next;
    ctx.redraw = true;
}

fn handleTick(self: *Fade, ctx: *vxfw.EventContext) anyerror!void {
    if (!self.end_pending or self.transition().nextStep(ctx.now()) != null) return;
    ctx.redraw = true;
    if (self.last_frame_due) {
        // The app's mouse and focus handling still refer to the child until it draws a frame
        self.last_frame_due = false;
        return ctx.tick(0, self.widget());
    }
    self.end_pending = false;
    if (self.onHidden) |onHidden| try onHidden(self.userdata, ctx);
}

fn transition(self: *const Fade) vaxis.animation.Transition {
    if (self.current) |current| return current;
    const initial: f32 = if (self.initially_shown) 1 else 0;
    return .{
        .duration_ms = self.duration_ms,
        .step_ms = self.step_ms,
        .easing = self.easing,
        .from = initial,
        .to = initial,
    };
}

/// The child's opacity in this frame, for content that a surface can't fade, such as images
pub fn opacity(self: *const Fade, ctx: vxfw.DrawContext) f32 {
    const now = self.transition();
    return if (ctx.palette.canBlend()) now.value(ctx.now) else now.to;
}

pub fn draw(self: *Fade, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const current_opacity = self.opacity(ctx);
    if (current_opacity == 0 and !self.isShown()) return .{
        .size = try self.child.measure(ctx),
        .widget = self.widget(),
        .buffer = &.{},
        .children = &.{},
        .opacity = 0,
    };
    var surface = try self.child.draw(ctx);
    surface.opacity *= current_opacity;
    if (surface.opacity == 0) surface.redraw_after_ms = null;
    if (ctx.palette.canBlend()) surface.redrawAfter(self.transition().nextStep(ctx.now));
    return surface;
}

const testing = std.testing;

const Counter = struct {
    hidden: usize = 0,

    fn onHidden(ptr: ?*anyopaque, _: *vxfw.EventContext) anyerror!void {
        const self: *Counter = @ptrCast(@alignCast(ptr));
        self.hidden += 1;
    }
};

test Fade {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var counter: Counter = .{};
    const spinner: vxfw.Spinner = .{ .interval_ms = 10 };
    var fade: Fade = .{
        .child = spinner.widget(),
        .duration_ms = 100_000,
        .step_ms = 25_000,
        .onHidden = Counter.onHidden,
        .userdata = &counter,
    };
    const palette: vaxis.Palette = .{ .fg = .{ 200, 200, 200 }, .bg = .{ 0, 0, 0 } };
    var draw_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{},
        .now = .zero,
        .cell_size = .{},
        .palette = &palette,
    };
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty, .redraw = false };
    defer ctx.cmds.deinit(testing.allocator);

    var surface = try fade.widget().draw(draw_ctx);
    try testing.expectEqual(0, surface.opacity);
    try testing.expectEqual(null, surface.nextRedraw());
    try fade.hide(&ctx);
    try testing.expectEqual(0, ctx.cmds.items.len);
    try testing.expect(!fade.isShown());

    // A start in the past stands for time that has passed
    try fade.show(&ctx);
    try testing.expect(ctx.redraw);
    try testing.expect(fade.isShown());
    draw_ctx.now = rewind(&fade, 0);
    surface = try fade.widget().draw(draw_ctx);
    try testing.expectEqual(0, surface.opacity);
    try testing.expectEqual(25_000, surface.nextRedraw());
    draw_ctx.now = rewind(&fade, 50_000);
    surface = try fade.widget().draw(draw_ctx);
    try testing.expectEqual(0.5, surface.opacity);
    try testing.expectEqual(0.5, fade.opacity(draw_ctx));
    try testing.expect(surface.nextRedraw().? <= 10);

    ctx.cmds.clearRetainingCapacity();
    try fade.hide(&ctx);
    try testing.expect(!fade.isShown());
    try testing.expectEqual(2, ctx.cmds.items.len);
    try testing.expect(ctx.cmds.items[0].cancel_ticks.eql(fade.widget()));
    const tick = ctx.cmds.items[1].tick;
    try testing.expect(tick.widget.eql(fade.widget()));
    draw_ctx.now = rewind(&fade, 0);
    try testing.expectApproxEqAbs(0.5, fade.opacity(draw_ctx), 0.01);
    draw_ctx.now = rewind(&fade, 25_000);
    try testing.expectApproxEqAbs(0.25, fade.opacity(draw_ctx), 0.01);
    draw_ctx.palette = &.{};
    try testing.expectEqual(0, fade.opacity(draw_ctx));
    try testing.expectEqual(null, (try fade.widget().draw(draw_ctx)).nextRedraw());
    draw_ctx.palette = &palette;
    try tick.widget.handleEvent(&ctx, .tick);
    try testing.expectEqual(0, counter.hidden);
    draw_ctx.now = rewind(&fade, 60_000);
    try testing.expectEqual(0, fade.opacity(draw_ctx));
    ctx.cmds.clearRetainingCapacity();
    ctx.redraw = false;
    try tick.widget.handleEvent(&ctx, .tick);
    try testing.expectEqual(0, counter.hidden);
    try testing.expect(ctx.redraw);
    surface = try fade.widget().draw(draw_ctx);
    try testing.expectEqual(vxfw.Size{ .width = 1, .height = 1 }, surface.size);
    try testing.expect(surface.widget.eql(fade.widget()));
    try testing.expectEqual(0, surface.children.len);
    for (0..2) |_| try ctx.cmds.items[0].tick.widget.handleEvent(&ctx, .tick);
    try testing.expectEqual(1, counter.hidden);
    try testing.expectEqual(1, ctx.cmds.items.len);
}

test "Fade: stop keeps the opacity and drops onHidden" {
    var counter: Counter = .{};
    const spinner: vxfw.Spinner = .{};
    var fade: Fade = .{
        .child = spinner.widget(),
        .duration_ms = 100_000,
        .initially_shown = true,
        .onHidden = Counter.onHidden,
        .userdata = &counter,
    };
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    try testing.expect(fade.isShown());
    try fade.show(&ctx);
    try testing.expectEqual(0, ctx.cmds.items.len);

    try fade.hide(&ctx);
    _ = rewind(&fade, 25_000);
    try fade.stop(&ctx);
    try testing.expect(ctx.cmds.items[2].cancel_ticks.eql(fade.widget()));
    try testing.expectApproxEqAbs(0.75, fade.transition().value(.zero), 0.01);
    try fade.widget().handleEvent(&ctx, .tick);
    try testing.expectEqual(0, counter.hidden);
    try fade.show(&ctx);
    try testing.expect(fade.isShown());
}

/// Moves the start back, and returns the current time
fn rewind(fade: *Fade, ms: i64) std.Io.Timestamp {
    const current = &fade.current.?;
    const now = current.started;
    current.started = now.subDuration(.fromMilliseconds(ms));
    return now;
}

test "refAllDecls" {
    testing.refAllDecls(@This());
}
