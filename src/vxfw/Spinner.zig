const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const Spinner = @This();

io: std.Io,
count: std.atomic.Value(u16) = .{ .raw = 0 },
style: vaxis.Style = .{},
/// The graphemes to cycle through, one column each
frames: []const []const u8 = &.{ "⣶", "⣧", "⣏", "⡟", "⠿", "⢻", "⣹", "⣼" },
/// Milliseconds between frames
interval_ms: u32 = std.time.ms_per_s / 12,
/// The frame index
frame: usize = 0,

/// Turns true when we start the spinner. Only turns false during a draw if the count == 0. This
/// ensures we draw one more time past the spinner stopping to clear the state
was_spinning: std.atomic.Value(bool) = .{ .raw = false },

/// Start, or add one, to the spinner counter. Thread safe.
pub fn start(self: *Spinner) ?vxfw.Command {
    self.was_spinning.store(true, .unordered);
    const count = self.count.fetchAdd(1, .monotonic);
    if (count == 0) {
        return vxfw.Tick.in(self.io, self.interval_ms, self.widget());
    }
    return null;
}

/// Reduce one from the spinner counter. The spinner will stop when it reaches 0. Thread safe
pub fn stop(self: *Spinner) void {
    var count = self.count.load(.monotonic);
    while (count > 0) {
        count = self.count.cmpxchgWeak(count, count - 1, .monotonic, .monotonic) orelse return;
    }
}

pub fn wasSpinning(self: *Spinner) bool {
    return self.was_spinning.load(.unordered);
}

/// The grapheme of the current frame, or "" if frames is empty
pub fn grapheme(self: *const Spinner) []const u8 {
    if (self.frames.len == 0) return "";
    return self.frames[self.frame % self.frames.len];
}

pub fn widget(self: *Spinner) vxfw.Widget {
    return .{
        .userdata = self,
        .eventHandler = typeErasedEventHandler,
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *Spinner = @ptrCast(@alignCast(ptr));
    return self.handleEvent(ctx, event);
}

pub fn handleEvent(self: *Spinner, ctx: *vxfw.EventContext, event: vxfw.Event) Allocator.Error!void {
    switch (event) {
        .tick => {
            const count = self.count.load(.unordered);

            if (count == 0) {
                if (self.wasSpinning()) {
                    ctx.redraw = true;
                    self.was_spinning.store(false, .unordered);
                }
                return;
            }
            // Update frame
            self.frame = if (self.frames.len == 0) 0 else (self.frame + 1) % self.frames.len;
            ctx.redraw = true;

            // Update rearm
            try ctx.tick(self.interval_ms, self.widget());
        },
        else => {},
    }
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *Spinner = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

pub fn draw(self: *Spinner, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const size: vxfw.Size = .{
        .width = @max(1, ctx.min.width),
        .height = @max(1, ctx.min.height),
    };

    const surface: vxfw.Surface = try .init(ctx.arena, self.widget(), size);
    @memset(surface.buffer, .{ .style = self.style });

    if (self.count.load(.unordered) == 0 or self.frames.len == 0) return surface;

    surface.writeCell(0, 0, .{
        .char = .{
            .grapheme = self.grapheme(),
            .width = 1,
        },
        .style = self.style,
    });
    return surface;
}

test Spinner {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Create a spinner
    var spinner: Spinner = .{ .io = std.testing.io };
    // Get our widget interface
    const spinner_widget = spinner.widget();

    // Start the spinner. This (maybe) returns a Tick command to schedule the next frame. If the
    // spinner is already running, no command is returned. Calling start is thread safe. The
    // returned command can be added to an EventContext to schedule the frame
    const maybe_cmd = spinner.start();
    try std.testing.expect(maybe_cmd != null);
    try std.testing.expect(maybe_cmd.? == .tick);
    try std.testing.expectEqual(1, spinner.count.load(.unordered));

    // If we call start again, we won't get another command but our counter will go up
    const maybe_cmd2 = spinner.start();
    try std.testing.expect(maybe_cmd2 == null);
    try std.testing.expectEqual(2, spinner.count.load(.unordered));

    // We are about to deliver the tick to the widget. We need an EventContext (the engine will
    // provide this)
    var ctx: vxfw.EventContext = .{
        .io = std.testing.io,
        .alloc = arena.allocator(),
        .cmds = .empty,
        .redraw = false,
    };

    // The event loop handles the tick event and calls us back with a .tick event. If we should keep
    // running, we will add a new tick event
    try spinner_widget.handleEvent(&ctx, .tick);

    // Receiving a .tick advances the frame and asks for a redraw to show it
    try std.testing.expectEqual(1, spinner.frame);
    try std.testing.expect(ctx.redraw);

    // Simulate a draw
    const surface = try spinner_widget.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{},
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    });

    // Spinner will try to be 1x1
    try std.testing.expectEqual(1, surface.size.width);
    try std.testing.expectEqual(1, surface.size.height);

    // Stopping the spinner decrements our counter
    spinner.stop();
    try std.testing.expectEqual(1, spinner.count.load(.unordered));
    spinner.stop();
    try std.testing.expectEqual(0, spinner.count.load(.unordered));

    // Stops from many threads at once are all counted. The threads wait for go so they all
    // stop at the same time instead of one after another as they are spawned.
    const stops_per_thread = 8000;
    var threads: [8]std.Thread = undefined;
    var go: std.atomic.Value(bool) = .init(false);
    spinner.count.store(threads.len * stops_per_thread, .unordered);
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, struct {
        fn run(sp: *Spinner, go_flag: *std.atomic.Value(bool)) void {
            while (!go_flag.load(.acquire)) std.atomic.spinLoopHint();
            for (0..stops_per_thread) |_| sp.stop();
        }
    }.run, .{ &spinner, &go });
    go.store(true, .release);
    for (threads) |t| t.join();
    try std.testing.expectEqual(0, spinner.count.load(.unordered));

    // A spinner can have its own frames and interval
    var dots: Spinner = .{ .io = std.testing.io, .frames = &.{ "◐", "◓", "◑", "◒" }, .interval_ms = 1000 };
    const start_cmd = dots.start().?;
    const now: std.Io.Timestamp = .now(std.testing.io, .awake);
    try std.testing.expect(now.durationTo(start_cmd.tick.deadline).toMilliseconds() > 500);
    try std.testing.expectEqualStrings("◐", dots.grapheme());
    for (0..4) |_| try dots.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqualStrings("◐", dots.grapheme());

    // Switching to a shorter or empty frame slice mid-spin does not read out of bounds
    for (0..3) |_| try dots.widget().handleEvent(&ctx, .tick);
    dots.frames = &.{ "-", "|" };
    try std.testing.expectEqualStrings("|", dots.grapheme());
    const short_surface = try dots.widget().draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{},
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqualStrings("|", short_surface.readCell(0, 0).char.grapheme);
    try dots.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqualStrings("-", dots.grapheme());

    dots.frames = &.{};
    try std.testing.expectEqualStrings("", dots.grapheme());
    const empty_surface = try dots.widget().draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{},
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqualStrings(" ", empty_surface.readCell(0, 0).char.grapheme);
    try dots.widget().handleEvent(&ctx, .tick);
    try std.testing.expectEqual(0, dots.frame);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
