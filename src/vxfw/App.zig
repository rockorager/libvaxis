const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const EventLoop = vaxis.Loop(vxfw.Event);
const Widget = vxfw.Widget;

/// How much of the frame arena to keep allocated between frames. Reusing the
/// blocks avoids returning them to the OS and faulting them back in on every
/// layout, while keeping an oversized frame from staying resident. A 160x48
/// ScrollView of RichText reaches about 3.3 MiB, so 8 MiB leaves headroom for
/// larger terminals; a smaller screen retains only its own high water mark.
const frame_arena_retain_limit: usize = 8 * 1024 * 1024;

const App = @This();

io: std.Io,
allocator: Allocator,
tty: vaxis.Tty,
vx: vaxis.Vaxis,
timers: std.ArrayList(vxfw.Tick),
wants_focus: ?Widget,
/// When the last layout next changes without an event
redraw_at: ?std.Io.Timestamp = null,

/// Runtime options
pub const Options = struct {
    /// Frames per second
    framerate: u8 = 60,
    /// Sends images that the terminal doesn't have. Without it, an image the terminal evicts stays
    /// blank. The terminal reports an eviction only when a frame places the image again, so an image
    /// that stays in place needs `EventContext.queueRefresh`.
    image_loader: ?ImageLoader = null,
};

pub const ImageLoader = struct {
    userdata: *anyopaque,
    /// Called before a frame is sent, with an id from `Vaxis.reserveImageId`. Its image is on screen
    /// and missing from the terminal. Send it with `batch`, so that it shows in the same frame. An
    /// image that isn't sent is asked for again when the next frame is drawn.
    sendFn: *const fn (userdata: *anyopaque, vx: *vaxis.Vaxis, tty: *std.Io.Writer, id: u32) anyerror!void,
};

/// Create an application. `buffer` holds terminal output and must outlive the App. Call `deinit` to
/// reset the terminal and release resources
// ziglint-ignore: Z023 -- public parameter order
pub fn init(io: std.Io, allocator: Allocator, env_map: *std.process.Environ.Map, buffer: []u8) !App {
    var tty = try vaxis.Tty.init(io, buffer);
    errdefer tty.deinit();
    return .{
        .io = io,
        .allocator = allocator,
        .tty = tty,
        .vx = try vaxis.init(io, allocator, env_map, .{
            .kitty_keyboard_flags = .{
                .report_events = true,
            },
        }),
        .timers = .empty,
        .wants_focus = null,
    };
}

pub fn deinit(self: *App) void {
    self.timers.deinit(self.allocator);
    self.vx.deinit(self.allocator, self.tty.writer());
    self.tty.deinit();
    self.* = undefined;
}

pub fn run(self: *App, widget: Widget, opts: Options) anyerror!void {
    const tty = &self.tty;
    const vx = &self.vx;

    var loop: EventLoop = .init(self.io, tty, vx);
    try loop.start();
    defer loop.stop();

    // Send the init event
    try loop.postEvent(.init);
    // Also always initialize the app with a focus event
    try loop.postEvent(.focus_in);

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    try self.queryPalette(tty.writer());
    vx.setPasteAllocator(self.allocator);
    try vx.setBracketedPaste(tty.writer(), true);
    try vx.subscribeToColorSchemeUpdates(tty.writer());

    // This part deserves a comment. loop.installResizeHandler installs
    // a signal handler for the tty. We wait to installResizeHandler the
    // loop until we know if we need this handler. We don't need it if the
    // terminal supports in-band-resize.
    const use_signal_resize = !vx.state.in_band_resize;
    if (use_signal_resize) try loop.installResizeHandler();
    defer if (use_signal_resize) loop.uninstallResizeHandler();

    // NOTE: We don't use pixel mouse anywhere
    vx.caps.sgr_pixels = false;
    try vx.setMouseMode(tty.writer(), true);

    vxfw.DrawContext.init(vx.screen.width_method);

    // Calculate tick rate
    const framerate: u64 = if (opts.framerate > 0) opts.framerate else 60;
    const tick: std.Io.Duration = .fromNanoseconds(@divFloor(std.time.ns_per_s, framerate));

    // Set up arena and context
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();

    var mouse_handler: vxfw.MouseHandler = .init(widget);
    defer mouse_handler.deinit(self.allocator);
    var focus_handler: FocusHandler = .init(self.allocator, widget);
    try focus_handler.path_to_focused.append(self.allocator, widget);
    defer focus_handler.deinit(self.allocator);

    // Timestamp of our next frame
    var next_frame: std.Io.Timestamp = .now(self.io, .awake);

    // Create our event context
    var ctx: vxfw.EventContext = .{
        .io = self.io,
        .alloc = self.allocator,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer ctx.cmds.deinit(self.allocator);

    while (true) {
        const now: std.Io.Timestamp = .now(self.io, .awake);
        const duration = now.durationTo(next_frame);
        if (duration.nanoseconds <= 0) {
            // Deadline exceeded. Schedule the next frame
            next_frame = now.addDuration(tick);
        } else {
            // Sleep until the deadline
            try self.io.sleep(duration, .awake);
            next_frame = next_frame.addDuration(tick);
        }

        try self.checkTimers(&ctx);
        try self.dispatchEvents(&loop, &ctx, &mouse_handler, &focus_handler);

        // If we have a focus change, handle that event before we layout
        try self.updateFocus(&ctx, &focus_handler);

        // Check if we should quit
        if (ctx.quit) return;

        // Check if we need a redraw
        if (!ctx.redraw) continue;
        ctx.redraw = false;
        // Reuse the arena blocks between frames.
        _ = arena.reset(.{ .retain_with_limit = frame_arena_retain_limit });
        // Assert that we have handled all commands
        assert(ctx.cmds.items.len == 0);

        const surface: vxfw.Surface = blk: {
            // Draw the root widget
            const surface = try self.doLayout(widget, &arena);

            // Check if any hover or mouse effects changed
            try mouse_handler.update(&ctx, surface);
            try self.handleCommand(&ctx.cmds);
            // Our focus may have changed. Handle that here
            try self.updateFocus(&ctx, &focus_handler);

            assert(ctx.cmds.items.len == 0);
            if (!ctx.redraw) break :blk surface;
            // If updating the mouse required a redraw, we do the layout again
            break :blk try self.doLayout(widget, &arena);
        };

        // Store the last frame
        mouse_handler.last_frame = surface;
        // Update the focus handler list
        try focus_handler.update(self.allocator, surface);
        try self.render(surface, focus_handler.focused_widget, opts.image_loader);
    }
}

/// Asks for the default and ANSI colors, which arrive as color reports
fn queryPalette(self: *const App, writer: *std.Io.Writer) !void {
    if (!self.vx.canShowRgb()) return;
    var kinds: [18]vaxis.Color.Kind = undefined;
    kinds[0] = .fg;
    kinds[1] = .bg;
    for (kinds[2..], 0..) |*kind, index| kind.* = .{ .index = @intCast(index) };
    try self.vx.queryColors(writer, &kinds);
}

fn updateFocus(self: *App, ctx: *vxfw.EventContext, handler: *FocusHandler) anyerror!void {
    while (self.wants_focus) |widget| {
        self.wants_focus = null;
        try handler.focusWidget(ctx, widget);
        try self.handleCommand(&ctx.cmds);
    }
}

fn dispatchEvents(
    self: *App,
    loop: *EventLoop,
    ctx: *vxfw.EventContext,
    mouse_handler: *vxfw.MouseHandler,
    focus_handler: *FocusHandler,
) !void {
    // Bound the batch so continuously arriving input cannot starve frames
    // or timers. tryEvent releases the queue mutex before handlers run.
    for (0..loop.queue.buf.len) |_| {
        const event = (loop.tryEvent() catch |err| switch (err) {
            error.EndOfStream => {
                ctx.quit = true;
                return;
            },
            else => return err,
        }) orelse break;
        defer resetEventState(ctx);
        switch (event) {
            .key_press => {
                try focus_handler.handleEvent(ctx, event);
                try self.handleCommand(&ctx.cmds);
            },
            .focus_out => {
                try mouse_handler.exit(ctx);
                try focus_handler.handleEvent(ctx, .focus_out);
                try self.handleCommand(&ctx.cmds);
            },
            .focus_in => {
                try focus_handler.handleEvent(ctx, .focus_in);
                try self.handleCommand(&ctx.cmds);
            },
            .mouse => |mouse| try self.handleMouse(ctx, mouse_handler, mouse),
            .paste => |text| {
                // The text is freed here, so a widget that keeps it must copy it.
                defer self.allocator.free(text);
                try focus_handler.handleEvent(ctx, event);
                try self.handleCommand(&ctx.cmds);
            },
            .clipboard => |contents| {
                // The contents are freed here, so a widget that keeps them must copy them.
                defer contents.deinit(self.allocator);
                try focus_handler.handleEvent(ctx, event);
                try self.handleCommand(&ctx.cmds);
            },
            .winsize => |ws| {
                try self.vx.resize(self.allocator, self.tty.writer(), ws);
                ctx.redraw = true;
            },
            .color_report => |report| {
                if (self.vx.recordColor(report)) ctx.redraw = true;
                try focus_handler.handleEvent(ctx, event);
                try self.handleCommand(&ctx.cmds);
            },
            .color_scheme => {
                try self.queryPalette(self.tty.writer());
                try focus_handler.handleEvent(ctx, event);
                try self.handleCommand(&ctx.cmds);
            },
            .graphics_reply => |reply| {
                if (self.vx.handleGraphicsReply(reply)) ctx.redraw = true;
                try focus_handler.handleEvent(ctx, event);
                try self.handleCommand(&ctx.cmds);
            },
            .clipboard_write => |status| {
                self.vx.handleClipboardWrite(self.tty.writer(), status) catch |err| {
                    std.log.err("copy error: {}", .{err});
                };
                try focus_handler.handleEvent(ctx, event);
                try self.handleCommand(&ctx.cmds);
            },
            else => {
                try focus_handler.handleEvent(ctx, event);
                try self.handleCommand(&ctx.cmds);
            },
        }
        if (ctx.quit) return;
    }
}

fn handleMouse(
    self: *App,
    ctx: *vxfw.EventContext,
    handler: *vxfw.MouseHandler,
    mouse: vaxis.Mouse,
) anyerror!void {
    const before = self.vx.screen.mouse_shape;
    try handler.handleMouse(ctx, mouse);
    try self.handleCommand(&ctx.cmds);
    if (self.vx.screen.mouse_shape != before) ctx.redraw = true;
}

fn doLayout(
    self: *App,
    widget: Widget,
    arena: *std.heap.ArenaAllocator,
) !vxfw.Surface {
    const vx = &self.vx;

    const now: std.Io.Timestamp = .now(self.io, .awake);
    const draw_context: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{ .width = 0, .height = 0 },
        .max = .{
            .width = @intCast(vx.screen.width),
            .height = @intCast(vx.screen.height),
        },
        .cell_size = .{
            .width = if (vx.screen.width == 0) 0 else vx.screen.width_pix / vx.screen.width,
            .height = if (vx.screen.height == 0) 0 else vx.screen.height_pix / vx.screen.height,
        },
        .image_placeholders = vx.screen.image_placeholders,
        .now = now,
        .palette = &vx.screen.palette,
    };
    const surface = try widget.draw(draw_context);
    self.redraw_at = if (surface.nextRedraw()) |ms| now.addDuration(.fromMilliseconds(ms)) else null;
    return surface;
}

fn render(
    self: *App,
    surface: vxfw.Surface,
    focused_widget: Widget,
    image_loader: ?ImageLoader,
) !void {
    const vx = &self.vx;
    const tty = &self.tty;

    const win = vx.window();
    win.clear();
    win.hideCursor();
    win.setCursorShape(.default);
    vx.resetAllTerminalSecondaryCursors();

    const root_win = win.child(.{
        .width = surface.size.width,
        .height = surface.size.height,
    });
    surface.render(root_win, focused_widget);
    try surface.renderSecondaryCursors(self.allocator, root_win);

    if (image_loader) |loader| {
        // The loader can change the list
        const missing = try self.allocator.dupe(u32, vx.missingImages());
        defer self.allocator.free(missing);
        for (missing) |id| {
            if (!vx.hasImage(id)) try loader.sendFn(loader.userdata, vx, tty.writer(), id);
        }
    }

    try vx.render(tty.writer());
}

fn addTick(self: *App, tick: vxfw.Tick) Allocator.Error!void {
    try self.timers.append(self.allocator, tick);
    std.sort.insertion(vxfw.Tick, self.timers.items, {}, vxfw.Tick.lessThan);
}

fn cancelTicks(self: *App, widget: Widget) void {
    var kept: usize = 0;
    for (self.timers.items) |tick| {
        if (tick.widget.eql(widget)) continue;
        self.timers.items[kept] = tick;
        kept += 1;
    }
    self.timers.shrinkRetainingCapacity(kept);
}

fn handleCommand(self: *App, cmds: *vxfw.CommandList) Allocator.Error!void {
    defer cmds.clearRetainingCapacity();
    for (cmds.items) |cmd| {
        switch (cmd) {
            .tick => |tick| try self.addTick(tick),
            .cancel_ticks => |widget| self.cancelTicks(widget),
            .set_mouse_shape => |shape| self.vx.setMouseShape(shape),
            .request_focus => |widget| self.wants_focus = widget,
            .copy_to_clipboard => |content| {
                defer vxfw.freeClipboardCopy(self.allocator, content);
                self.vx.copyToSystemClipboard(self.tty.writer(), content, self.allocator) catch |err| switch (err) {
                    error.OutOfMemory => return Allocator.Error.OutOfMemory,
                    else => std.log.err("copy error: {}", .{err}),
                };
            },
            .request_clipboard => |request| {
                defer vxfw.freeClipboardRequest(self.allocator, request);
                self.vx.requestSystemClipboard(self.tty.writer(), request) catch |err| {
                    std.log.err("clipboard request error: {}", .{err});
                };
            },
            .set_title => |title| {
                defer self.allocator.free(title);
                self.vx.setTitle(self.tty.writer(), title) catch |err| {
                    std.log.err("set_title error: {}", .{err});
                };
            },
            .queue_refresh => self.vx.queueRefresh(),
            .notify => |notification| {
                self.vx.notify(self.tty.writer(), notification.title, notification.body) catch |err| {
                    std.log.err("notify error: {}", .{err});
                };
                const alloc = self.allocator;
                if (notification.title) |title| {
                    alloc.free(title);
                }
                alloc.free(notification.body);
            },
            .query_color => |kind| {
                self.vx.queryColor(self.tty.writer(), kind) catch |err| {
                    std.log.err("queryColor error: {}", .{err});
                };
            },
        }
    }
}

fn resetEventState(ctx: *vxfw.EventContext) void {
    ctx.consume_event = false;
    ctx.phase = .capturing;
}

fn checkTimers(self: *App, ctx: *vxfw.EventContext) anyerror!void {
    const now: std.Io.Timestamp = .now(self.io, .awake);

    if (self.redraw_at) |at| if (now.nanoseconds >= at.nanoseconds) {
        self.redraw_at = null;
        ctx.redraw = true;
    };

    // timers are always sorted descending
    while (self.timers.pop()) |tick| {
        const duration = now.durationTo(tick.deadline);
        if (duration.nanoseconds > 0) {
            // re-add the timer as no more timers will trigger now
            try self.timers.append(self.allocator, tick);
            break;
        }
        resetEventState(ctx);
        ctx.phase = .at_target;
        try tick.widget.handleEvent(ctx, .tick);
        resetEventState(ctx);
        // The next tick may be for a widget that this one freed
        for (ctx.cmds.items) |cmd| if (cmd == .cancel_ticks) self.cancelTicks(cmd.cancel_ticks);
    }
    try self.handleCommand(&ctx.cmds);
}

/// Maintains a tree of focusable nodes. Delivers events to the currently focused node, walking up
/// the tree until the event is handled
const FocusHandler = struct {
    root: Widget,
    focused_widget: Widget,
    path_to_focused: std.ArrayList(Widget),

    fn init(_: Allocator, root: Widget) FocusHandler {
        return .{
            .root = root,
            .focused_widget = root,
            .path_to_focused = .empty,
        };
    }

    fn deinit(self: *FocusHandler, allocator: Allocator) void {
        self.path_to_focused.deinit(allocator);
        self.* = undefined;
    }

    /// Update the focus list
    fn update(self: *FocusHandler, allocator: Allocator, surface: vxfw.Surface) Allocator.Error!void {
        // Clear the path, keeping its capacity for the next frame.
        self.path_to_focused.clearRetainingCapacity();

        // Find the path to the focused widget. This builds a list that has the first element as the
        // focused widget, and walks backward to the root.
        if (!try self.childHasFocus(allocator, surface)) {
            // Silently fall back to the root. The missing widget may already be destroyed, so
            // do not send it focus_out or retain it as the focused widget.
            try self.path_to_focused.append(allocator, self.root);
            self.focused_widget = self.root;
            return;
        }

        if (!self.root.eql(surface.widget)) {
            // If the root of surface is not the initial widget, we append the initial widget
            try self.path_to_focused.append(allocator, self.root);
        }

        // reverse path_to_focused so that it is root first
        std.mem.reverse(Widget, self.path_to_focused.items);
    }

    /// Returns true if a child of surface is the focused widget
    fn childHasFocus(
        self: *FocusHandler,
        allocator: Allocator,
        surface: vxfw.Surface,
    ) Allocator.Error!bool {
        // Check if we are the focused widget
        if (self.focused_widget.eql(surface.widget)) {
            try self.path_to_focused.append(allocator, surface.widget);
            return true;
        }
        for (surface.children) |child| {
            // Add child to list if it is the focused widget or one of its own children is
            if (try self.childHasFocus(allocator, child.surface)) {
                try self.path_to_focused.append(allocator, surface.widget);
                return true;
            }
        }
        return false;
    }

    fn focusWidget(self: *FocusHandler, ctx: *vxfw.EventContext, widget: Widget) anyerror!void {
        // Focusing a widget requires it to have an event handler
        assert(widget.eventHandler != null);
        if (self.focused_widget.eql(widget)) return;

        defer resetEventState(ctx);
        ctx.phase = .at_target;
        ctx.consume_event = false;
        try self.focused_widget.handleEvent(ctx, .focus_out);
        self.focused_widget = widget;
        ctx.phase = .at_target;
        ctx.consume_event = false;
        try self.focused_widget.handleEvent(ctx, .focus_in);
        ctx.redraw = true;
    }

    fn handleEvent(self: *FocusHandler, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const path = self.path_to_focused.items;
        assert(path.len > 0);

        // Capturing phase. We send capture events from the root to the target (inclusive of target)
        ctx.phase = .capturing;
        for (path) |widget| {
            try widget.captureEvent(ctx, event);
            if (ctx.consume_event) return;
        }

        // Target phase. This is only sent to the target
        ctx.phase = .at_target;
        const target = self.path_to_focused.last().?;
        try target.handleEvent(ctx, event);
        if (ctx.consume_event) return;

        // Bubbling phase. Bubbling phase moves from target (exclusive) to the root
        ctx.phase = .bubbling;
        const target_idx = path.len - 1;
        var iter = std.mem.reverseIterator(path[0..target_idx]);
        while (iter.next()) |widget| {
            try widget.handleEvent(ctx, event);
            if (ctx.consume_event) return;
        }
    }
};

test "a focus request made while handling focus_in is applied" {
    const testing = std.testing;
    const Node = struct {
        const Self = @This();

        child: ?*Self = null,

        fn widget(self: *Self) Widget {
            return .{ .userdata = self, .eventHandler = handle, .drawFn = draw };
        }

        // A container hands the focus it receives to its child.
        fn handle(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(raw));
            try std.testing.expectEqual(vxfw.EventContext.Phase.at_target, ctx.phase);
            try std.testing.expect(!ctx.consume_event);
            ctx.consumeEvent();
            if (event == .focus_in) if (self.child) |child| try ctx.requestFocus(child.widget());
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    var leaf: Node = .{};
    var screen: Node = .{ .child = &leaf };
    var root: Node = .{};
    var focus: FocusHandler = .init(testing.allocator, root.widget());
    defer focus.deinit(testing.allocator);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);

    ctx.redraw = false;
    app.wants_focus = screen.widget();
    try app.updateFocus(&ctx, &focus);
    try testing.expect(ctx.redraw);
    try testing.expect(!ctx.consume_event);
    try testing.expect(focus.focused_widget.eql(leaf.widget()));
    ctx.redraw = false;
    app.wants_focus = leaf.widget();
    try app.updateFocus(&ctx, &focus);
    try testing.expect(!ctx.redraw);
    try testing.expectEqual(@as(?Widget, null), app.wants_focus);
}

test "the frame arena keeps capacity between frames and stays bounded" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    _ = try alloc.alloc(u8, 1024);
    const capacity = arena.queryCapacity();
    try std.testing.expect(capacity >= 1024);
    try std.testing.expect(arena.reset(.{ .retain_with_limit = frame_arena_retain_limit }));
    try std.testing.expectEqual(capacity, arena.queryCapacity());

    _ = try alloc.alloc(u8, frame_arena_retain_limit + 4096);
    try std.testing.expect(arena.reset(.{ .retain_with_limit = frame_arena_retain_limit }));
    try std.testing.expect(arena.queryCapacity() <= frame_arena_retain_limit);
}

test "FocusHandler update reuses its path capacity" {
    const Node = struct {
        const Self = @This();

        marker: u8 = 0,

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }

        fn widget(self: *Self) Widget {
            return .{ .userdata = self, .drawFn = draw };
        }
    };
    var root: Node = .{ .marker = 1 };
    var leaf: Node = .{ .marker = 2 };
    var children = [_]vxfw.SubSurface{.{
        .origin = .{ .row = 0, .col = 0 },
        .surface = vxfw.Surface.empty(leaf.widget()),
    }};
    var surface: vxfw.Surface = .empty(root.widget());
    surface.children = &children;

    var handler: FocusHandler = .init(std.testing.allocator, root.widget());
    defer handler.deinit(std.testing.allocator);
    handler.focused_widget = leaf.widget();
    try handler.update(std.testing.allocator, surface);
    try std.testing.expectEqual(2, handler.path_to_focused.items.len);
    const capacity = handler.path_to_focused.capacity;
    try std.testing.expect(capacity >= 2);

    // The next frame fits in the retained path, so it must not allocate.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try handler.update(failing.allocator(), surface);
    try std.testing.expectEqual(2, handler.path_to_focused.items.len);
    try std.testing.expectEqual(capacity, handler.path_to_focused.capacity);
}

test "FocusHandler: a FlexColumn child below the last row keeps focus" {
    const top: vxfw.Text = .{ .text = "top" };
    const inner: vxfw.Text = .{ .text = "inner" };
    const border: vxfw.Border = .{ .child = inner.widget() };
    const column: vxfw.FlexColumn = .{ .children = &.{
        .{ .widget = top.widget(), .flex = 0 },
        .{ .widget = border.widget(), .flex = 0 },
    } };

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    const surface = try column.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 10, .height = 1 },
        .now = .zero,
        .cell_size = .{},
    });

    var handler: FocusHandler = .init(std.testing.allocator, column.widget());
    defer handler.deinit(std.testing.allocator);
    handler.focused_widget = inner.widget();
    try handler.update(std.testing.allocator, surface);
    try std.testing.expect(handler.focused_widget.eql(inner.widget()));
}

test "FocusHandler: removed focus falls back to root without calling the removed widget" {
    const testing = std.testing;
    const Record = struct {
        id: u8,
        phase: vxfw.EventContext.Phase,
        event: std.meta.Tag(vxfw.Event),
    };
    const TestWidget = struct {
        const Self = @This();

        id: u8,
        events: *std.ArrayList(Record),

        fn widget(self: *Self) Widget {
            return .{
                .userdata = self,
                .captureHandler = handle,
                .eventHandler = handle,
                .drawFn = draw,
            };
        }

        fn handle(userdata: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(userdata));
            try self.events.append(ctx.alloc, .{
                .id = self.id,
                .phase = ctx.phase,
                .event = std.meta.activeTag(event),
            });
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };

    for ([_]bool{ false, true }) |different_surface_root| {
        var events: std.ArrayList(Record) = .empty;
        defer events.deinit(testing.allocator);
        var root: TestWidget = .{ .id = 0, .events = &events };
        var branch: TestWidget = .{ .id = 1, .events = &events };
        var leaf: TestWidget = .{ .id = 2, .events = &events };
        var sibling: TestWidget = .{ .id = 3, .events = &events };
        var children = [_]vxfw.SubSurface{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = .empty(sibling.widget()) },
            .{ .origin = .{ .row = 1, .col = 0 }, .surface = .empty(leaf.widget()) },
        };
        var surface: vxfw.Surface = .empty(if (different_surface_root) branch.widget() else root.widget());
        surface.children = &children;
        var handler: FocusHandler = .init(testing.allocator, root.widget());
        defer handler.deinit(testing.allocator);
        var ctx: vxfw.EventContext = .{
            .io = testing.io,
            .alloc = testing.allocator,
            .phase = .capturing,
            .cmds = .empty,
            .consume_event = false,
            .redraw = false,
            .quit = false,
        };
        defer ctx.cmds.deinit(testing.allocator);

        try handler.focusWidget(&ctx, leaf.widget());
        events.clearRetainingCapacity();
        try handler.update(testing.allocator, surface);
        try testing.expectEqual(0, events.items.len);
        try testing.expect(handler.focused_widget.eql(leaf.widget()));

        // A present target retains capture/target/bubble order, including an implicit root.
        const key: vxfw.Event = .{ .key_press = .{ .codepoint = 'x' } };
        try handler.handleEvent(&ctx, key);
        const expected: []const Record = if (different_surface_root) &.{
            .{ .id = 0, .phase = .capturing, .event = .key_press },
            .{ .id = 1, .phase = .capturing, .event = .key_press },
            .{ .id = 2, .phase = .capturing, .event = .key_press },
            .{ .id = 2, .phase = .at_target, .event = .key_press },
            .{ .id = 1, .phase = .bubbling, .event = .key_press },
            .{ .id = 0, .phase = .bubbling, .event = .key_press },
        } else &.{
            .{ .id = 0, .phase = .capturing, .event = .key_press },
            .{ .id = 2, .phase = .capturing, .event = .key_press },
            .{ .id = 2, .phase = .at_target, .event = .key_press },
            .{ .id = 0, .phase = .bubbling, .event = .key_press },
        };
        try testing.expectEqualDeep(expected, @as([]const Record, events.items));
        events.clearRetainingCapacity();

        // Remove the focused leaf but keep its sibling. Reconciliation must be silent.
        surface.children = children[0..1];
        try handler.update(testing.allocator, surface);
        try testing.expectEqual(0, events.items.len);
        try testing.expectEqual(1, handler.path_to_focused.items.len);
        try testing.expect(handler.path_to_focused.items[0].eql(root.widget()));
        try testing.expect(handler.focused_widget.eql(root.widget()));

        try handler.handleEvent(&ctx, key);
        try testing.expectEqualDeep(@as([]const Record, &.{
            .{ .id = 0, .phase = .capturing, .event = .key_press },
            .{ .id = 0, .phase = .at_target, .event = .key_press },
        }), @as([]const Record, events.items));
        events.clearRetainingCapacity();

        // A later focus request must not send focus_out to the removed leaf.
        try handler.focusWidget(&ctx, sibling.widget());
        try testing.expect(handler.focused_widget.eql(sibling.widget()));
        try testing.expectEqualDeep(@as([]const Record, &.{
            .{ .id = 0, .phase = .at_target, .event = .focus_out },
            .{ .id = 3, .phase = .at_target, .event = .focus_in },
        }), @as([]const Record, events.items));
    }
}

test "event dispatch unlocks before handlers and yields a continuously replenished queue" {
    const testing = std.testing;
    const TestWidget = struct {
        const Self = @This();

        loop: *EventLoop,
        keys: usize = 0,
        ticks: usize = 0,

        fn handle(userdata: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(userdata));
            switch (event) {
                .key_press => {
                    // Fail rather than deadlock if dispatch still holds the lock.
                    try testing.expect(self.loop.queue.mutex.tryLock());
                    self.loop.queue.mutex.unlock(testing.io);
                    self.keys += 1;
                    if (self.keys > 512) return error.UnboundedBatch;
                    try self.loop.postEvent(event);
                    ctx.redraw = true;
                },
                .tick => self.ticks += 1,
                else => {},
            }
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    defer app.timers.deinit(testing.allocator);
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    var test_widget: TestWidget = .{ .loop = &loop };
    const widget: Widget = .{
        .userdata = &test_widget,
        .eventHandler = TestWidget.handle,
        .drawFn = TestWidget.draw,
    };
    var mouse: vxfw.MouseHandler = .init(widget);
    defer mouse.deinit(testing.allocator);
    var focus: FocusHandler = .init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    try focus.path_to_focused.append(testing.allocator, widget);
    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer ctx.cmds.deinit(testing.allocator);
    try loop.postEvent(.{ .key_press = .{ .codepoint = 'x' } });
    try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
    try testing.expectEqual(512, test_widget.keys);
    try testing.expect(ctx.redraw);
    try testing.expectEqual('x', (try loop.tryEvent()).?.key_press.codepoint);
    try app.timers.append(testing.allocator, .{
        .deadline = std.Io.Timestamp.now(testing.io, .awake).addDuration(.fromMilliseconds(-1)),
        .widget = widget,
    });
    try app.checkTimers(&ctx);
    try testing.expectEqual(1, test_widget.ticks);
}

test "terminal EOF quits but other input errors and callback EOF propagate" {
    const testing = std.testing;
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    defer app.timers.deinit(testing.allocator);
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    const text: vxfw.Text = .{ .text = "" };
    var widget = text.widget();
    widget.eventHandler = struct {
        fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {
            return error.EndOfStream;
        }
    }.event;
    var mouse: vxfw.MouseHandler = .init(widget);
    defer mouse.deinit(testing.allocator);
    var focus: FocusHandler = .init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    try focus.path_to_focused.append(testing.allocator, widget);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    loop.queue.close(error.EndOfStream);
    try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
    try testing.expect(ctx.quit);
    ctx.quit = false;
    loop.queue.reopen();
    loop.queue.close(error.InputOutput);
    try testing.expectError(error.InputOutput, app.dispatchEvents(&loop, &ctx, &mouse, &focus));
    try testing.expect(!ctx.quit);
    loop.queue.reopen();
    try loop.postEvent(.{ .key_press = .{ .codepoint = 'x' } });
    try testing.expectError(error.EndOfStream, app.dispatchEvents(&loop, &ctx, &mouse, &focus));
    try testing.expect(!ctx.quit);
}

test "a tick handler can free a widget with a due tick" {
    const testing = std.testing;
    const Node = struct {
        const Self = @This();

        other: ?*Self = null,
        ticks: usize = 0,

        fn widget(self: *Self) Widget {
            return .{ .userdata = self, .eventHandler = handle, .drawFn = draw };
        }

        fn handle(ptr: *anyopaque, ctx: *vxfw.EventContext, _: vxfw.Event) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.ticks += 1;
            const other = self.other orelse return;
            try ctx.cancelTicks(other.widget());
            try ctx.tick(60_000, other.widget());
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    defer app.timers.deinit(testing.allocator);
    var second: Node = .{};
    var first: Node = .{ .other = &second };
    const now: std.Io.Timestamp = .now(testing.io, .awake);
    try app.addTick(.{ .deadline = now.subDuration(.fromMilliseconds(2)), .widget = first.widget() });
    try app.addTick(.{ .deadline = now.subDuration(.fromMilliseconds(1)), .widget = second.widget() });

    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    try app.checkTimers(&ctx);
    try testing.expectEqual(1, first.ticks);
    try testing.expectEqual(0, second.ticks);
    try testing.expectEqual(1, app.timers.items.len);
}

test "timer consume does not leak to the next event" {
    const testing = std.testing;

    const TestWidget = struct {
        fn handle(_: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            if (event == .tick) ctx.consumeAndRedraw();
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };

    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    defer app.timers.deinit(testing.allocator);

    var userdata: u8 = 0;
    const widget: Widget = .{
        .userdata = &userdata,
        .eventHandler = TestWidget.handle,
        .drawFn = TestWidget.draw,
    };

    const now: std.Io.Timestamp = .now(testing.io, .awake);
    try app.timers.append(testing.allocator, .{
        .deadline = now.addDuration(.fromMilliseconds(-1)),
        .widget = widget,
    });

    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer ctx.cmds.deinit(testing.allocator);

    try app.checkTimers(&ctx);

    try testing.expect(ctx.redraw);
    try testing.expect(!ctx.consume_event);
    try testing.expectEqual(vxfw.EventContext.Phase.capturing, ctx.phase);
}

test "init releases the terminal when Vaxis fails to initialize" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    // The test terminal allocates from the testing allocator, which reports
    // it as a leak if init fails without releasing it.
    try std.testing.expectError(error.OutOfMemory, App.init(std.testing.io, failing.allocator(), &env, &.{}));
}

test "App: the mouse has the declared shape of the widget under it" {
    const testing = std.testing;
    const Child = struct {
        const Self = @This();

        /// The shape to ask for with a command on each mouse event
        command: ?vaxis.Mouse.Shape = null,
        consume: bool = false,

        fn handleEvent(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(raw));
            if (event != .mouse) return;
            if (self.command) |shape| try ctx.setMouseShape(shape);
            if (self.consume) ctx.consumeEvent();
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }

        fn at(self: *Self, col: i17, shape: ?vaxis.Mouse.Shape) vxfw.SubSurface {
            return .{ .origin = .{ .row = 0, .col = col }, .surface = .{
                .size = .{ .width = 1, .height = 1 },
                .widget = .{
                    .userdata = self,
                    .eventHandler = handleEvent,
                    .drawFn = draw,
                    .mouse_shape = shape,
                },
                .buffer = &.{},
                .children = &.{},
            } };
        }
    };
    var declares: Child = .{};
    var commands: Child = .{ .command = .@"ew-resize" };
    var plain: Child = .{};
    var children = [_]vxfw.SubSurface{ declares.at(0, .pointer), commands.at(1, null), plain.at(2, null) };
    const root: Widget = .{ .userdata = &plain, .drawFn = Child.draw };
    const surface: vxfw.Surface = .{
        .size = .{ .width = 3, .height = 1 },
        .widget = root,
        .buffer = &.{},
        .children = &children,
    };

    var app: App = undefined;
    app.allocator = testing.allocator;
    app.vx.screen = .{};
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty, .redraw = false };
    defer ctx.cmds.deinit(testing.allocator);
    var handler: vxfw.MouseHandler = .init(root);
    defer handler.deinit(testing.allocator);
    try handler.update(&ctx, surface);

    // The column, the shape there, and whether the change needs a frame
    for ([_]struct { i16, vaxis.Mouse.Shape, bool }{
        .{ 0, .pointer, true },
        .{ 0, .pointer, false },
        .{ 2, .default, true },
        .{ 2, .default, false },
        .{ 0, .pointer, true },
        .{ 1, .@"ew-resize", true },
        .{ 0, .pointer, true },
        .{ -1, .default, true },
    }) |case| {
        ctx.redraw = false;
        try app.handleMouse(&ctx, &handler, .{
            .row = 0,
            .col = case[0],
            .button = .none,
            .mods = .{},
            .type = .motion,
        });
        try testing.expectEqual(case[1], app.vx.screen.mouse_shape);
        try testing.expectEqual(case[2], ctx.redraw);
    }

    // A new layout can move another widget under a mouse that does not move
    handler.mouse.?.col = 0;
    try handler.update(&ctx, surface);
    try app.handleCommand(&ctx.cmds);
    try testing.expectEqual(.pointer, app.vx.screen.mouse_shape);
    var moved = surface;
    moved.children = children[1..];
    try handler.update(&ctx, moved);
    try app.handleCommand(&ctx.cmds);
    try testing.expectEqual(.default, app.vx.screen.mouse_shape);

    // A consumed event keeps the commanded shape until the next mouse event, as in a drag
    const over_declared: vaxis.Mouse = .{ .row = 0, .col = 0, .button = .left, .mods = .{}, .type = .drag };
    declares.command = .@"ew-resize";
    declares.consume = true;
    handler.last_frame = surface;
    try app.handleMouse(&ctx, &handler, over_declared);
    try testing.expectEqual(.@"ew-resize", app.vx.screen.mouse_shape);
    try handler.update(&ctx, surface);
    try app.handleCommand(&ctx.cmds);
    try testing.expectEqual(.@"ew-resize", app.vx.screen.mouse_shape);
    try handler.update(&ctx, moved);
    try app.handleCommand(&ctx.cmds);
    try testing.expectEqual(.@"ew-resize", app.vx.screen.mouse_shape);
    declares = .{};
    ctx.consume_event = false;
    handler.last_frame = surface;
    try app.handleMouse(&ctx, &handler, over_declared);
    try testing.expectEqual(.pointer, app.vx.screen.mouse_shape);

    // The shape stays default after focus loss until the next mouse event
    ctx.redraw = false;
    try handler.exit(&ctx);
    try app.handleCommand(&ctx.cmds);
    try testing.expectEqual(.default, app.vx.screen.mouse_shape);
    try testing.expect(ctx.redraw);
    try handler.update(&ctx, surface);
    try app.handleCommand(&ctx.cmds);
    try testing.expectEqual(.default, app.vx.screen.mouse_shape);
    try app.handleMouse(&ctx, &handler, over_declared);
    try testing.expectEqual(.pointer, app.vx.screen.mouse_shape);

    // Focus loss also ends a drag over a widget with no declared shape
    commands.consume = true;
    try app.handleMouse(&ctx, &handler, .{ .row = 0, .col = 1, .button = .left, .mods = .{}, .type = .drag });
    try testing.expectEqual(.@"ew-resize", app.vx.screen.mouse_shape);
    try handler.exit(&ctx);
    try app.handleCommand(&ctx.cmds);
    try testing.expectEqual(.default, app.vx.screen.mouse_shape);
}

test "App layout returns from zero width and zero height" {
    const Probe = struct {
        const Self = @This();

        cells: vxfw.Size = .{},
        placeholders: bool = false,

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.cells = ctx.cell_size;
            self.placeholders = ctx.image_placeholders;
            return vxfw.Surface.init(ctx.arena, .{ .userdata = self, .drawFn = draw }, ctx.max.size());
        }
    };
    var app: App = undefined;
    // Layout reads only the screen and capabilities; this test needs no terminal custody.
    app.vx.screen = .{ .width_pix = 800, .height_pix = 240 };
    app.vx.caps = .{};
    app.io = std.testing.io;
    var probe: Probe = .{};
    const widget: Widget = .{ .userdata = &probe, .drawFn = Probe.draw };
    for ([_]vxfw.Size{ .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 0 } }) |empty| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        app.vx.screen.width = empty.width;
        app.vx.screen.height = empty.height;
        const hidden = try app.doLayout(widget, &arena);
        try std.testing.expectEqual(empty, hidden.size);
        try std.testing.expectEqual(@as(usize, 0), hidden.buffer.len);
        try std.testing.expectEqual(@as(u16, if (empty.width == 0) 0 else 800), probe.cells.width);
        try std.testing.expectEqual(@as(u16, if (empty.height == 0) 0 else 240), probe.cells.height);
        app.vx.screen.width = 80;
        app.vx.screen.height = 24;
        const visible = try app.doLayout(widget, &arena);
        try std.testing.expectEqual(vxfw.Size{ .width = 80, .height = 24 }, visible.size);
        try std.testing.expectEqual(@as(usize, 1920), visible.buffer.len);
        try std.testing.expectEqual(vxfw.Size{ .width = 10, .height = 10 }, probe.cells);
    }

    // Placeholders follow the screen's setting, not the terminal's support for them
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    app.vx.caps.kitty_graphics_features.placeholders = true;
    app.vx.caps.rgb = true;
    for ([_]bool{ false, true }) |want| {
        app.vx.screen.image_placeholders = want;
        _ = try app.doLayout(widget, &arena);
        try std.testing.expectEqual(want, probe.placeholders);
    }
}

test "App redraws when the last layout next changes" {
    const testing = std.testing;
    const Probe = struct {
        const Self = @This();

        now: std.Io.Timestamp = .zero,
        redraw_after_ms: ?u32,

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.now = ctx.now;
            var surface: vxfw.Surface = .empty(.{ .userdata = self, .drawFn = draw });
            surface.redraw_after_ms = self.redraw_after_ms;
            return surface;
        }
    };
    var app: App = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .tty = undefined,
        .vx = undefined,
        .timers = .empty,
        .wants_focus = null,
    };
    app.vx.screen = .{};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty, .redraw = false };
    // The delay, and whether a frame is due at once
    for ([_]struct { ?u32, bool }{ .{ 60_000, false }, .{ 0, true }, .{ null, false } }) |case| {
        const delay, const due = case;
        var probe: Probe = .{ .redraw_after_ms = delay };
        _ = try app.doLayout(.{ .userdata = &probe, .drawFn = Probe.draw }, &arena);
        try testing.expect(probe.now.nanoseconds > 0);
        ctx.redraw = false;
        try app.checkTimers(&ctx);
        try testing.expectEqual(due, ctx.redraw);
        ctx.redraw = false;
        try app.checkTimers(&ctx);
        try testing.expect(!ctx.redraw);
    }
}

test "App keeps the terminal's colors and asks for them again when the color scheme changes" {
    const testing = std.testing;
    const Probe = struct {
        fn handle(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) anyerror!void {}

        fn draw(_: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            testing.expectEqual([3]u8{ 1, 2, 3 }, ctx.palette.bg.?) catch unreachable;
            return .empty(.{ .userdata = undefined, .drawFn = draw });
        }
    };
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var app: App = try .init(testing.io, testing.allocator, &env, &.{});
    defer app.deinit();
    app.vx.caps.rgb = true;

    var userdata: u8 = 0;
    const widget: Widget = .{ .userdata = &userdata, .eventHandler = Probe.handle, .drawFn = Probe.draw };
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    var mouse: vxfw.MouseHandler = .init(widget);
    defer mouse.deinit(testing.allocator);
    var focus: FocusHandler = .init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    try focus.path_to_focused.append(testing.allocator, widget);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty, .redraw = false };
    defer ctx.cmds.deinit(testing.allocator);

    const report: vxfw.Event = .{ .color_report = .{ .kind = .bg, .value = .{ 1, 2, 3 } } };
    for ([_]bool{ true, false }) |redraw| {
        ctx.redraw = false;
        try loop.postEvent(report);
        try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
        try testing.expectEqual(redraw, ctx.redraw);
    }
    try app.vx.resize(testing.allocator, app.tty.writer(), .{ .cols = 4, .rows = 2, .x_pixel = 0, .y_pixel = 0 });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try app.doLayout(widget, &arena);

    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    try app.queryPalette(&sink.writer);
    try testing.expectEqual(18, std.mem.count(u8, sink.written(), "?"));
    app.vx.caps.no_color = true;
    sink.clearRetainingCapacity();
    try app.queryPalette(&sink.writer);
    try testing.expectEqual(0, sink.written().len);
}

test "App: widgets can request the clipboard and see a failed read" {
    const testing = std.testing;
    const Probe = struct {
        const Self = @This();

        status: ?vaxis.clipboard.Error.Status = null,

        fn handle(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(raw));
            switch (event) {
                .focus_in => try ctx.requestClipboard(.{ .mime = .{ .types = "text/plain" } }),
                .clipboard_error => |err| self.status = err.status,
                else => {},
            }
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            return .empty(.{ .userdata = undefined, .drawFn = draw });
        }
    };
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var app: App = try .init(testing.io, testing.allocator, &env, &.{});
    defer app.deinit();
    app.vx.setPasteAllocator(testing.allocator);

    var probe: Probe = .{};
    const widget: Widget = .{ .userdata = &probe, .eventHandler = Probe.handle, .drawFn = Probe.draw };
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    var mouse: vxfw.MouseHandler = .init(widget);
    defer mouse.deinit(testing.allocator);
    var focus: FocusHandler = .init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    try focus.path_to_focused.append(testing.allocator, widget);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);

    try loop.postEvent(.focus_in);
    try loop.postEvent(.{ .clipboard_error = .{ .status = .denied } });
    try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
    try testing.expectEqual(0, ctx.cmds.items.len);
    try testing.expectEqual(.denied, probe.status.?);
    // Only the Linux test TTY keeps its output.
    if (builtin.os.tag == .linux)
        try testing.expect(std.mem.find(u8, app.tty.tty_writer.written(), "\x1b]52;c;?\x1b\\") != null);
}

test "App: the image loader sends images on screen that the terminal lost" {
    const testing = std.testing;
    const Probe = struct {
        const Self = @This();

        ids: [2]u32,
        shown: usize = 1,
        sent: std.ArrayList(u32) = .empty,
        send_all: bool = true,

        fn widget(self: *Self) Widget {
            return .{ .userdata = self, .eventHandler = handle, .drawFn = draw };
        }

        fn handle(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) anyerror!void {}

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *Self = @ptrCast(@alignCast(raw));
            var surface: vxfw.Surface = try .init(ctx.arena, self.widget(), .{ .width = 4, .height = 2 });
            for (self.ids[0..self.shown], 0..) |id, row|
                try surface.addImage(ctx.arena, .{
                    .img_id = id,
                    .row = @intCast(row),
                });
            return surface;
        }

        fn send(raw: *anyopaque, vx: *vaxis.Vaxis, tty: *std.Io.Writer, id: u32) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(raw));
            try self.sent.append(testing.allocator, id);
            for (self.ids) |each| {
                if (!self.send_all and each != id) continue;
                _ = try vx.transmit(testing.allocator, tty, .{ .bytes = &.{ 1, 2, 3 } }, .{
                    .format = .rgb,
                    .width = 1,
                    .height = 1,
                    .id = each,
                    .batch = true,
                });
            }
            _ = vx.missingImages();
        }
    };
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var app: App = try .init(testing.io, testing.allocator, &env, &.{});
    defer app.deinit();
    app.vx.caps.kitty_graphics = true;
    try app.vx.resize(testing.allocator, app.tty.writer(), .{ .cols = 4, .rows = 2, .x_pixel = 40, .y_pixel = 40 });

    var probe: Probe = .{ .ids = .{
        try app.vx.reserveImageId(testing.allocator),
        try app.vx.reserveImageId(testing.allocator),
    } };
    defer probe.sent.deinit(testing.allocator);
    const widget = probe.widget();
    const loader: ImageLoader = .{ .userdata = &probe, .sendFn = Probe.send };
    var loop: EventLoop = .init(testing.io, &app.tty, &app.vx);
    var mouse: vxfw.MouseHandler = .init(widget);
    defer mouse.deinit(testing.allocator);
    var focus: FocusHandler = .init(testing.allocator, widget);
    defer focus.deinit(testing.allocator);
    try focus.path_to_focused.append(testing.allocator, widget);
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty, .redraw = false };
    defer ctx.cmds.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try app.render(try app.doLayout(widget, &arena), widget, loader);
    try testing.expectEqualSlices(u32, probe.ids[0..1], probe.sent.items);
    try app.render(try app.doLayout(widget, &arena), widget, loader);
    try testing.expectEqual(1, probe.sent.items.len);

    for ([_]struct { u32, bool }{ .{ probe.ids[0], true }, .{ probe.ids[0], false }, .{ 999, false } }) |case| {
        const id, const redraw = case;
        ctx.redraw = false;
        try loop.postEvent(.{ .graphics_reply = .{ .image_id = id, .err = .not_found } });
        try app.dispatchEvents(&loop, &ctx, &mouse, &focus);
        try testing.expectEqual(redraw, ctx.redraw);
    }
    app.vx.markImagesMissing();
    probe.shown = 2;
    probe.sent.clearRetainingCapacity();
    try app.render(try app.doLayout(widget, &arena), widget, loader);
    // The first call sent both images
    try testing.expectEqualSlices(u32, probe.ids[0..1], probe.sent.items);

    app.vx.markImagesMissing();
    probe.send_all = false;
    probe.sent.clearRetainingCapacity();
    try app.render(try app.doLayout(widget, &arena), widget, loader);
    try testing.expectEqualSlices(u32, &probe.ids, probe.sent.items);

    app.vx.markImagesMissing();
    try app.render(try app.doLayout(widget, &arena), widget, null);
    try testing.expectEqual(2, probe.sent.items.len);
}

test {
    std.testing.refAllDecls(@This());
}
