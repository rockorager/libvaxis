//! Draws with a value that changes over time, and redraws as often as the
//! timing needs

const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const Animated = @This();

// User supplied values
timing: vaxis.animation.Timing,
/// Draws the content at a value from 0 to 1. The value is 0 before `start`.
drawFn: *const fn (userdata: *anyopaque, ctx: vxfw.DrawContext, value: f32) Allocator.Error!vxfw.Surface,
/// Called once when the animation ends, even if it isn't on screen. A
/// repeating animation has no end.
onEnd: ?*const fn (userdata: *anyopaque, ctx: *vxfw.EventContext) anyerror!void = null,
userdata: *anyopaque,

// State
started: ?std.Io.Timestamp = null,
/// The value while the animation isn't running
held: f32 = 0,
end_pending: bool = false,

pub fn widget(self: *Animated) vxfw.Widget {
    return .{
        .userdata = self,
        .eventHandler = typeErasedEventHandler,
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *Animated = @ptrCast(@alignCast(ptr));
    if (event == .tick) try self.handleTick(ctx);
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *Animated = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

/// Starts the animation, or starts it again from 0
pub fn start(self: *Animated, ctx: *vxfw.EventContext) Allocator.Error!void {
    const now = ctx.now();
    try ctx.cancelTicks(self.widget());
    self.end_pending = self.timing.repeat == .once;
    if (self.end_pending) {
        const deadline = now.addDuration(.fromMilliseconds(self.timing.duration_ms));
        try ctx.addCmd(.{ .tick = .{ .deadline = deadline, .widget = self.widget() } });
    }
    self.started = now;
    ctx.redraw = true;
}

/// Stops at the current value without calling `onEnd`. Call it before freeing a
/// running animation.
pub fn stop(self: *Animated, ctx: *vxfw.EventContext) Allocator.Error!void {
    try ctx.cancelTicks(self.widget());
    self.held = self.valueAt(ctx.now());
    self.started = null;
    self.end_pending = false;
    ctx.redraw = true;
}

fn handleTick(self: *Animated, ctx: *vxfw.EventContext) anyerror!void {
    if (!self.end_pending or !self.timing.ended(self.elapsed(ctx.now()))) return;
    self.end_pending = false;
    ctx.redraw = true;
    if (self.onEnd) |onEnd| try onEnd(self.userdata, ctx);
}

/// The value at a time on the awake clock
pub fn valueAt(self: *const Animated, now: std.Io.Timestamp) f32 {
    return if (self.started == null) self.held else self.timing.progress(self.elapsed(now));
}

pub fn draw(self: *const Animated, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    var surface = try self.drawFn(self.userdata, ctx, self.valueAt(ctx.now));
    if (self.started != null) surface.redrawAfter(self.timing.nextStep(self.elapsed(ctx.now)));
    return surface;
}

fn elapsed(self: *const Animated, now: std.Io.Timestamp) u64 {
    const started = self.started orelse return 0;
    return @intCast(@max(started.durationTo(now).toMilliseconds(), 0));
}

const testing = std.testing;

const Probe = struct {
    value: f32 = -1,
    ends: usize = 0,
    redraw_after_ms: ?u32 = null,

    fn draw(ptr: *anyopaque, _: vxfw.DrawContext, value: f32) Allocator.Error!vxfw.Surface {
        const self: *Probe = @ptrCast(@alignCast(ptr));
        self.value = value;
        var surface: vxfw.Surface = .empty(undefined);
        surface.redraw_after_ms = self.redraw_after_ms;
        return surface;
    }

    fn end(ptr: *anyopaque, _: *vxfw.EventContext) anyerror!void {
        const self: *Probe = @ptrCast(@alignCast(ptr));
        self.ends += 1;
    }
};

test Animated {
    var probe: Probe = .{};
    var animated: Animated = .{
        .timing = .{ .duration_ms = 100, .step_ms = 40 },
        .drawFn = Probe.draw,
        .userdata = &probe,
    };
    var ctx: vxfw.DrawContext = .{ .arena = testing.allocator, .min = .{}, .max = .{}, .now = .zero, .cell_size = .{} };
    try testing.expectEqual(null, (try animated.widget().draw(ctx)).nextRedraw());
    try testing.expectEqual(0, probe.value);

    animated.started = .fromNanoseconds(5 * std.time.ns_per_ms);
    // The time, the content's own delay, the value, and the delay
    for ([_]struct { i96, ?u32, f32, ?u32 }{
        // Started after the frame's time was taken
        .{ 0, null, 0, 40 },
        .{ 30, null, 0.25, 15 },
        .{ 30, 7, 0.25, 7 },
        .{ 30, 70, 0.25, 15 },
        .{ 105, null, 1, null },
        .{ 105, 70, 1, 70 },
    }) |case| {
        const now_ms, const own_delay, const value, const delay = case;
        ctx.now = .fromNanoseconds(now_ms * std.time.ns_per_ms);
        probe.redraw_after_ms = own_delay;
        const surface = try animated.widget().draw(ctx);
        try testing.expectEqual(value, probe.value);
        try testing.expectEqual(delay, surface.nextRedraw());
    }
}

test "Animated: the end is reported once, and not for a replaced run" {
    var probe: Probe = .{};
    var animated: Animated = .{
        .timing = .{ .duration_ms = 60_000 },
        .drawFn = Probe.draw,
        .onEnd = Probe.end,
        .userdata = &probe,
    };
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty, .redraw = false };
    defer ctx.cmds.deinit(testing.allocator);

    try animated.start(&ctx);
    try testing.expect(ctx.redraw);
    try testing.expectEqual(2, ctx.cmds.items.len);
    try testing.expect(ctx.cmds.items[0].cancel_ticks.eql(animated.widget()));
    const tick = ctx.cmds.items[1].tick;
    try testing.expect(tick.widget.eql(animated.widget()));
    try testing.expectEqual(60_000, animated.started.?.durationTo(tick.deadline).toMilliseconds());

    ctx.redraw = false;
    try tick.widget.handleEvent(&ctx, .tick);
    try testing.expectEqual(0, probe.ends);
    try testing.expect(!ctx.redraw);

    animated.started = animated.started.?.subDuration(.fromMilliseconds(60_000));
    for (0..2) |_| try tick.widget.handleEvent(&ctx, .tick);
    try testing.expectEqual(1, probe.ends);
    try testing.expect(ctx.redraw);

    ctx.cmds.clearRetainingCapacity();
    animated.timing.repeat = .loop;
    try animated.start(&ctx);
    try testing.expectEqual(1, ctx.cmds.items.len);
}

test "Animated: stop keeps the value and drops the end" {
    var probe: Probe = .{};
    var animated: Animated = .{
        .timing = .{ .duration_ms = 100_000 },
        .drawFn = Probe.draw,
        .onEnd = Probe.end,
        .userdata = &probe,
    };
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    try animated.start(&ctx);
    animated.started = animated.started.?.subDuration(.fromMilliseconds(50_000));
    try animated.stop(&ctx);
    try testing.expect(ctx.cmds.items[2].cancel_ticks.eql(animated.widget()));
    try testing.expectApproxEqAbs(0.5, animated.valueAt(.zero), 0.01);
    try animated.widget().handleEvent(&ctx, .tick);
    try testing.expectEqual(0, probe.ends);
}

test "refAllDecls" {
    testing.refAllDecls(@This());
}
