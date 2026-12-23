//! How far a widget scrolls for a mouse wheel event. Set `max_multiplier` above 1 to turn on
//! acceleration: events that arrive faster scroll further, and a slow scroll stays at `amount`.

const std = @import("std");

const vaxis = @import("../main.zig");

const WheelScroll = @This();

/// Rows or columns to scroll for each event
amount: u8 = 3,
/// The largest multiplier for `amount` when events arrive fast. At 1 or below, there is no
/// acceleration.
max_multiplier: f32 = 1,

// State
vertical: Axis = .{},
horizontal: Axis = .{},

/// Events this close together are one burst. Some terminals send several events for a wheel click,
/// and `App` handles all events of a frame together.
const burst_ms = 6;
/// Bursts closer together than this accelerate. A longer pause starts again.
const slow_gap_ms = 100;

const Axis = struct {
    button: vaxis.Mouse.Button = .none,
    burst_start: std.Io.Timestamp = .zero,
    /// Smoothed time between bursts
    gap_ms: f32 = slow_gap_ms,
    /// Part of a row or column not yet scrolled
    remainder: f32 = 0,
};

/// The rows or columns to scroll for a wheel event at `now`, on the awake clock
pub fn step(self: *WheelScroll, button: vaxis.Mouse.Button, now: std.Io.Timestamp) u8 {
    const axis = switch (button) {
        .wheel_up, .wheel_down => &self.vertical,
        .wheel_left, .wheel_right => &self.horizontal,
        else => return self.amount,
    };
    const gap_ms = @as(f32, @floatFromInt(axis.burst_start.durationTo(now).nanoseconds)) / std.time.ns_per_ms;
    if (button != axis.button or gap_ms >= slow_gap_ms) {
        axis.* = .{ .button = button, .burst_start = now };
    } else if (gap_ms >= burst_ms) {
        axis.burst_start = now;
        axis.gap_ms = (axis.gap_ms + gap_ms) / 2;
    }
    const multiplier = std.math.clamp(slow_gap_ms / axis.gap_ms, 1, @max(self.max_multiplier, 1));
    const distance = @as(f32, @floatFromInt(self.amount)) * multiplier + axis.remainder;
    axis.remainder = distance - @trunc(distance);
    return std.math.lossyCast(u8, distance);
}

fn at(ms: i64) std.Io.Timestamp {
    return std.Io.Timestamp.zero.addDuration(.fromMilliseconds(ms));
}

/// Total distance of `count` events, `gap_ms` apart
fn scrollFor(wheel: *WheelScroll, button: vaxis.Mouse.Button, start_ms: i64, gap_ms: i64, count: u8) u32 {
    var total: u32 = 0;
    for (0..count) |i| total += wheel.step(button, at(start_ms + gap_ms * @as(i64, @intCast(i))));
    return total;
}

test WheelScroll {
    var wheel: WheelScroll = .{ .amount = 1, .max_multiplier = 3 };
    try std.testing.expectEqual(10, scrollFor(&wheel, .wheel_down, 1000, 200, 10));
    try std.testing.expectEqual(10, scrollFor(&wheel, .wheel_down, 5000, 100, 10));
}

test "WheelScroll: faster events scroll further, up to the maximum" {
    var medium: WheelScroll = .{ .amount = 1, .max_multiplier = 3 };
    const medium_rows = scrollFor(&medium, .wheel_down, 1000, 50, 20);
    var fast: WheelScroll = .{ .amount = 1, .max_multiplier = 3 };
    const fast_rows = scrollFor(&fast, .wheel_down, 1000, 16, 20);
    try std.testing.expect(medium_rows > 30 and medium_rows < 40);
    try std.testing.expect(fast_rows > medium_rows and fast_rows < 60);
    try std.testing.expectEqual(3, fast.step(.wheel_down, at(1000 + 16 * 20)));

    var off: WheelScroll = .{ .amount = 1, .max_multiplier = 0 };
    try std.testing.expectEqual(20, scrollFor(&off, .wheel_down, 1000, 16, 20));
}

test "WheelScroll: events in a burst share a speed" {
    var wheel: WheelScroll = .{ .amount = 1, .max_multiplier = 3 };
    // One wheel click sent as three events
    try std.testing.expectEqual(3, scrollFor(&wheel, .wheel_down, 1000, 1, 3));

    _ = scrollFor(&wheel, .wheel_down, 2000, 16, 20);
    try std.testing.expectEqual(9, scrollFor(&wheel, .wheel_down, 2000 + 16 * 20, 1, 3));
}

test "WheelScroll: a pause or a new direction starts again" {
    var wheel: WheelScroll = .{ .amount = 1, .max_multiplier = 3 };
    _ = scrollFor(&wheel, .wheel_down, 1000, 16, 20);
    try std.testing.expectEqual(1, wheel.step(.wheel_up, at(1310)));

    _ = scrollFor(&wheel, .wheel_down, 2000, 16, 20);
    wheel.amount = 3;
    try std.testing.expectEqual(3, wheel.step(.wheel_down, at(2404)));
}

test "WheelScroll: the axes are separate" {
    var wheel: WheelScroll = .{ .amount = 1, .max_multiplier = 3 };
    _ = scrollFor(&wheel, .wheel_down, 1000, 16, 20);
    try std.testing.expectEqual(1, wheel.step(.wheel_left, at(1310)));
    try std.testing.expectEqual(3, wheel.step(.wheel_down, at(1320)));
}

test "WheelScroll: large amounts saturate" {
    var wheel: WheelScroll = .{ .amount = 1, .max_multiplier = 3 };
    _ = scrollFor(&wheel, .wheel_down, 1000, 16, 20);
    wheel.amount = 200;
    try std.testing.expectEqual(255, wheel.step(.wheel_down, at(1320)));
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
