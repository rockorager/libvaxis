//! Animation timing. An animation's state depends only on the time since it started.

const std = @import("std");

/// A change from 0 to 1 over time, which can drive a position, size, color, or opacity
pub const Timing = struct {
    /// The length of one run from 0 to 1
    duration_ms: u32,
    /// The longest time between redraws
    step_ms: u32 = 40,
    repeat: Repeat = .once,
    easing: Easing = .linear,

    pub const Repeat = enum {
        once,
        /// Start again from 0
        loop,
        /// Run from 0 to 1, then back to 0
        alternate,
    };

    /// The value at a time, from 0 to 1
    pub fn progress(self: Timing, elapsed_ms: u64) f32 {
        if (self.duration_ms == 0 or self.ended(elapsed_ms)) return 1;
        const duration: f32 = @floatFromInt(self.duration_ms);
        const part = @as(f32, @floatFromInt(elapsed_ms % self.duration_ms)) / duration;
        const backward = self.repeat == .alternate and elapsed_ms / self.duration_ms % 2 == 1;
        return self.easing.apply(if (backward) 1 - part else part);
    }

    /// Time until the value next needs a redraw, or null if it no longer changes
    pub fn nextStep(self: Timing, elapsed_ms: u64) ?u32 {
        if (self.duration_ms == 0 or self.ended(elapsed_ms)) return null;
        const in_run: u32 = @intCast(elapsed_ms % self.duration_ms);
        const step = @max(self.step_ms, 1);
        return @min(step - in_run % step, self.duration_ms - in_run);
    }

    /// Whether an animation that runs once has reached its end
    pub fn ended(self: Timing, elapsed_ms: u64) bool {
        return self.repeat == .once and elapsed_ms >= self.duration_ms;
    }
};

pub const Easing = enum {
    linear,
    ease_in,
    ease_out,
    ease_in_out,

    /// Maps linear progress from 0 to 1 onto the curve
    pub fn apply(self: Easing, t: f32) f32 {
        const rest = 1 - t;
        return switch (self) {
            .linear => t,
            .ease_in => t * t,
            .ease_out => 1 - rest * rest,
            .ease_in_out => if (t < 0.5) 2 * t * t else 1 - 2 * rest * rest,
        };
    }
};

/// A value that moves to each new target, such as a progress bar's length
pub const Transition = struct {
    /// How long each move takes
    duration_ms: u32,
    /// The longest time between redraws
    step_ms: u32 = 40,
    easing: Easing = .linear,

    // State
    from: f32 = 0,
    to: f32 = 0,
    started: std.Io.Timestamp = .zero,

    /// Moves to a target from the current value. Does nothing if it is the target already.
    pub fn set(self: *Transition, target: f32, now: std.Io.Timestamp) void {
        if (target == self.to) return;
        self.from = self.value(now);
        self.to = target;
        self.started = now;
    }

    /// Changes the value at once
    pub fn jump(self: *Transition, target: f32) void {
        self.from = target;
        self.to = target;
    }

    /// The value at a time on the awake clock
    pub fn value(self: Transition, now: std.Io.Timestamp) f32 {
        const elapsed_ms = self.elapsed(now);
        const run = self.timing();
        if (self.from == self.to or run.ended(elapsed_ms)) return self.to;
        return std.math.lerp(self.from, self.to, run.progress(elapsed_ms));
    }

    /// Time until the value next needs a redraw, or null at the target
    pub fn nextStep(self: Transition, now: std.Io.Timestamp) ?u32 {
        return if (self.from == self.to) null else self.timing().nextStep(self.elapsed(now));
    }

    fn timing(self: Transition) Timing {
        return .{ .duration_ms = self.duration_ms, .step_ms = self.step_ms, .easing = self.easing };
    }

    fn elapsed(self: Transition, now: std.Io.Timestamp) u64 {
        return @intCast(@max(self.started.durationTo(now).toMilliseconds(), 0));
    }
};

/// Frames shown in turn, each for the same time
pub const Frames = struct {
    count: usize,
    interval_ms: u32,

    pub fn index(self: Frames, elapsed_ms: u64) usize {
        if (self.count == 0) return 0;
        return @intCast(elapsed_ms / @max(self.interval_ms, 1) % self.count);
    }

    /// Time until the next frame, or null if there is only one
    pub fn nextStep(self: Frames, elapsed_ms: u64) ?u32 {
        if (self.count < 2) return null;
        const interval = @max(self.interval_ms, 1);
        return interval - @as(u32, @intCast(elapsed_ms % interval));
    }
};

test "Timing: progress and time to the next step" {
    const once: Timing = .{ .duration_ms = 100, .step_ms = 40 };
    const loop: Timing = .{ .duration_ms = 100, .step_ms = 40, .repeat = .loop };
    const alternate: Timing = .{ .duration_ms = 100, .step_ms = 40, .repeat = .alternate };
    for ([_]struct { Timing, u64, f32, ?u32 }{
        .{ once, 0, 0, 40 },
        .{ once, 30, 0.3, 10 },
        .{ once, 40, 0.4, 40 },
        .{ once, 80, 0.8, 20 },
        .{ once, 100, 1, null },
        .{ once, 1000, 1, null },
        .{ loop, 80, 0.8, 20 },
        .{ loop, 100, 0, 40 },
        .{ loop, 130, 0.3, 10 },
        .{ alternate, 100, 1, 40 },
        .{ alternate, 130, 0.7, 10 },
        .{ alternate, 200, 0, 40 },
        .{ .{ .duration_ms = 0 }, 0, 1, null },
        .{ .{ .duration_ms = 0, .repeat = .loop }, 5, 1, null },
        .{ .{ .duration_ms = 10, .step_ms = 0 }, 0, 0, 1 },
    }) |case| {
        const timing, const elapsed_ms, const progress, const next_step = case;
        try std.testing.expectApproxEqAbs(progress, timing.progress(elapsed_ms), 1e-6);
        try std.testing.expectEqual(next_step, timing.nextStep(elapsed_ms));
    }
}

test "Transition: moves to each target from the current value" {
    const at = struct {
        fn at(ms: i96) std.Io.Timestamp {
            return .fromNanoseconds(ms * std.time.ns_per_ms);
        }
    }.at;
    var bar: Transition = .{ .duration_ms = 100 };
    try std.testing.expectEqual(0, bar.value(at(1000)));
    try std.testing.expectEqual(null, bar.nextStep(at(1000)));

    bar.set(0.5, at(1000));
    try std.testing.expectEqual(0, bar.value(at(900)));
    try std.testing.expectEqual(0.25, bar.value(at(1050)));
    try std.testing.expectEqual(30, bar.nextStep(at(1050)));
    bar.set(0.5, at(1050));
    try std.testing.expectEqual(0.25, bar.value(at(1050)));

    bar.set(1, at(1050));
    try std.testing.expectEqual(0.25, bar.value(at(1050)));
    try std.testing.expectEqual(0.625, bar.value(at(1100)));
    try std.testing.expectEqual(1, bar.value(at(1150)));
    try std.testing.expectEqual(null, bar.nextStep(at(1150)));

    bar.jump(0.2);
    try std.testing.expectEqual(0.2, bar.value(at(1150)));
    try std.testing.expectEqual(null, bar.nextStep(at(1150)));
}

test "Easing: starts at 0, ends at 1, and bends in between" {
    for ([_]struct { Easing, f32 }{
        .{ .linear, 0.25 },
        .{ .ease_in, 0.0625 },
        .{ .ease_out, 0.4375 },
        .{ .ease_in_out, 0.125 },
    }) |case| {
        const easing, const quarter = case;
        try std.testing.expectEqual(0, easing.apply(0));
        try std.testing.expectEqual(quarter, easing.apply(0.25));
        try std.testing.expectEqual(1, easing.apply(1));
        const timing: Timing = .{ .duration_ms = 100, .easing = easing };
        try std.testing.expectEqual(quarter, timing.progress(25));
    }
}

test "Frames: index and time to the next frame" {
    const frames: Frames = .{ .count = 3, .interval_ms = 100 };
    for ([_]struct { Frames, u64, usize, ?u32 }{
        .{ frames, 0, 0, 100 },
        .{ frames, 99, 0, 1 },
        .{ frames, 100, 1, 100 },
        .{ frames, 299, 2, 1 },
        .{ frames, 300, 0, 100 },
        .{ .{ .count = 1, .interval_ms = 100 }, 250, 0, null },
        .{ .{ .count = 0, .interval_ms = 100 }, 250, 0, null },
        .{ .{ .count = 2, .interval_ms = 0 }, 3, 1, 1 },
    }) |case| {
        const f, const elapsed_ms, const index, const next_step = case;
        try std.testing.expectEqual(index, f.index(elapsed_ms));
        try std.testing.expectEqual(next_step, f.nextStep(elapsed_ms));
    }
}
