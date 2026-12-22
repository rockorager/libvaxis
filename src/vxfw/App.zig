const std = @import("std");
const vaxis = @import("../main.zig");
const vxfw = @import("vxfw.zig");

const assert = std.debug.assert;

const Allocator = std.mem.Allocator;

const EventLoop = vaxis.Loop(vxfw.Event);
const Widget = vxfw.Widget;

const App = @This();

io: std.Io,
allocator: Allocator,
tty: vaxis.Tty,
vx: vaxis.Vaxis,
timers: std.ArrayList(vxfw.Tick),
wants_focus: ?vxfw.Widget,

/// Runtime options
pub const Options = struct {
    /// Frames per second
    framerate: u8 = 60,
};

/// Create an application. We require stable pointers to do the set up, so this will create an App
/// object on the heap. Call destroy when the app is complete to reset terminal state and release
/// resources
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
}

pub fn run(self: *App, widget: vxfw.Widget, opts: Options) anyerror!void {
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
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();

    var mouse_handler = MouseHandler.init(widget);
    defer mouse_handler.deinit(self.allocator);
    var focus_handler = FocusHandler.init(self.allocator, widget);
    try focus_handler.path_to_focused.append(self.allocator, widget);
    defer focus_handler.deinit(self.allocator);

    // Timestamp of our next frame
    var next_frame = std.Io.Timestamp.now(self.io, .awake);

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
        const now = std.Io.Timestamp.now(self.io, .awake);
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
        // Clear the arena.
        _ = arena.reset(.free_all);
        // Assert that we have handled all commands
        assert(ctx.cmds.items.len == 0);

        const surface: vxfw.Surface = blk: {
            // Draw the root widget
            const surface = try self.doLayout(widget, &arena);

            // Check if any hover or mouse effects changed
            try mouse_handler.updateMouse(self, surface, &ctx);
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
        try self.render(surface, focus_handler.focused_widget);
    }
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
    mouse_handler: *MouseHandler,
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
                try mouse_handler.mouseExit(self, ctx);
                try focus_handler.handleEvent(ctx, .focus_out);
                try self.handleCommand(&ctx.cmds);
            },
            .focus_in => {
                try focus_handler.handleEvent(ctx, .focus_in);
                try self.handleCommand(&ctx.cmds);
            },
            .mouse => |mouse| try mouse_handler.handleMouse(self, ctx, mouse),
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

fn doLayout(
    self: *App,
    widget: vxfw.Widget,
    arena: *std.heap.ArenaAllocator,
) !vxfw.Surface {
    const vx = &self.vx;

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
        .image_placeholders = vx.screen.image_placeholders or
            (vx.caps.kitty_graphics_features.placeholders and !vx.caps.kitty_graphics_features_guessed and vx.caps.rgb),
    };
    return widget.draw(draw_context);
}

fn render(
    self: *App,
    surface: vxfw.Surface,
    focused_widget: vxfw.Widget,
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

    try vx.render(tty.writer());
}

fn addTick(self: *App, tick: vxfw.Tick) Allocator.Error!void {
    try self.timers.append(self.allocator, tick);
    std.sort.insertion(vxfw.Tick, self.timers.items, {}, vxfw.Tick.lessThan);
}

fn handleCommand(self: *App, cmds: *vxfw.CommandList) Allocator.Error!void {
    defer cmds.clearRetainingCapacity();
    for (cmds.items) |cmd| {
        switch (cmd) {
            .tick => |tick| try self.addTick(tick),
            .set_mouse_shape => |shape| self.vx.setMouseShape(shape),
            .request_focus => |widget| self.wants_focus = widget,
            .copy_to_clipboard => |content| {
                defer vxfw.freeClipboardCopy(self.allocator, content);
                self.vx.copyToSystemClipboard(self.tty.writer(), self.allocator, content) catch |err| switch (err) {
                    error.OutOfMemory => return Allocator.Error.OutOfMemory,
                    else => std.log.err("copy error: {}", .{err}),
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
    }
    try self.handleCommand(&ctx.cmds);
}

const MouseHandler = struct {
    last_frame: vxfw.Surface,
    last_hit_list: []vxfw.HitResult,
    mouse: ?vaxis.Mouse,
    /// Whether a widget under the mouse declared the current mouse shape
    shape_declared: bool = false,
    /// Whether the last mouse event was consumed with a set_mouse_shape command. Its shape stays
    /// until the next mouse event
    shape_commanded: bool = false,

    fn init(root: Widget) MouseHandler {
        return .{
            .last_frame = .{
                .size = .{ .width = 0, .height = 0 },
                .widget = root,
                .buffer = &.{},
                .children = &.{},
            },
            .last_hit_list = &.{},
            .mouse = null,
        };
    }

    fn deinit(self: MouseHandler, gpa: Allocator) void {
        gpa.free(self.last_hit_list);
    }

    fn updateMouse(
        self: *MouseHandler,
        app: *App,
        surface: vxfw.Surface,
        ctx: *vxfw.EventContext,
    ) anyerror!void {
        const mouse = self.mouse orelse return;
        const shape = declaredShape(surface, mouse);
        if (!self.shape_commanded) self.resetShape(app, shape);
        defer if (!self.shape_commanded) applyShape(app, shape);

        // For mouse events we store the last frame and use that for hit testing
        const last_frame = surface;

        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(app.allocator);
        if (mouse.row >= 0 and mouse.col >= 0) {
            const sub: vxfw.SubSurface = .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = last_frame,
                .z_index = 0,
            };
            const mouse_point: vxfw.Point = .{
                .row = @intCast(mouse.row),
                .col = @intCast(mouse.col),
            };
            if (sub.containsPoint(mouse_point)) {
                try last_frame.hitTest(app.allocator, &hits, mouse_point);
            }
        }

        // We store the hit list from the last mouse event to determine mouse_enter and mouse_leave
        // events. If list a is the previous hit list, and list b is the current hit list:
        // - Widgets in a but not in b get a mouse_leave event
        // - Widgets in b but not in a get a mouse_enter event
        // - Widgets in both receive nothing
        const a = self.last_hit_list;
        const b = hits.items;

        // Find widgets in a but not b
        for (a) |a_item| {
            const a_widget = a_item.widget;
            for (b) |b_item| {
                const b_widget = b_item.widget;
                if (a_widget.eql(b_widget)) break;
            } else {
                // a_item is not in b
                try a_widget.handleEvent(ctx, .mouse_leave);
                try app.handleCommand(&ctx.cmds);
            }
        }

        // Widgets in b but not in a
        for (b) |b_item| {
            const b_widget = b_item.widget;
            for (a) |a_item| {
                const a_widget = a_item.widget;
                if (b_widget.eql(a_widget)) break;
            } else {
                // b_item is not in a.
                try b_widget.handleEvent(ctx, .mouse_enter);
                try app.handleCommand(&ctx.cmds);
            }
        }

        // Store a copy of this hit list for next frame
        app.allocator.free(self.last_hit_list);
        self.last_hit_list = try app.allocator.dupe(vxfw.HitResult, hits.items);
    }

    fn handleMouse(self: *MouseHandler, app: *App, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) anyerror!void {
        const before = app.vx.screen.mouse_shape;
        const shape = declaredShape(self.last_frame, mouse);
        self.shape_commanded = false;
        self.resetShape(app, shape);
        try self.dispatchMouse(app, ctx, mouse);
        self.shape_commanded = self.shape_commanded and ctx.consume_event;
        if (!self.shape_commanded) applyShape(app, shape);
        if (app.vx.screen.mouse_shape != before) ctx.redraw = true;
    }

    /// The declared mouse shape at `mouse`
    fn declaredShape(surface: vxfw.Surface, mouse: vaxis.Mouse) ?vaxis.Mouse.Shape {
        if (mouse.row < 0 or mouse.col < 0) return null;
        if (mouse.row >= surface.size.height or mouse.col >= surface.size.width) return null;
        return surface.mouseShape(.{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) });
    }

    /// Drops the last declared shape when `shape` is null. Call it before the event handlers, so that
    /// their set_mouse_shape commands stay
    fn resetShape(self: *MouseHandler, app: *App, shape: ?vaxis.Mouse.Shape) void {
        if (self.shape_declared and shape == null) app.vx.setMouseShape(.default);
        self.shape_declared = shape != null;
    }

    fn applyShape(app: *App, shape: ?vaxis.Mouse.Shape) void {
        if (shape) |declared| app.vx.setMouseShape(declared);
    }

    fn runCommands(self: *MouseHandler, app: *App, ctx: *vxfw.EventContext) Allocator.Error!void {
        for (ctx.cmds.items) |cmd| {
            if (cmd == .set_mouse_shape) self.shape_commanded = true;
        }
        try app.handleCommand(&ctx.cmds);
    }

    fn dispatchMouse(self: *MouseHandler, app: *App, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) anyerror!void {
        // For mouse events we store the last frame and use that for hit testing
        const last_frame = self.last_frame;
        self.mouse = mouse;

        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(app.allocator);
        if (mouse.row >= 0 and mouse.col >= 0) {
            const sub: vxfw.SubSurface = .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = last_frame,
                .z_index = 0,
            };
            const mouse_point: vxfw.Point = .{
                .row = @intCast(mouse.row),
                .col = @intCast(mouse.col),
            };
            if (sub.containsPoint(mouse_point)) {
                try last_frame.hitTest(app.allocator, &hits, mouse_point);
            }
        }

        // Handle mouse_enter and mouse_leave events
        {
            // We store the hit list from the last mouse event to determine mouse_enter and mouse_leave
            // events. If list a is the previous hit list, and list b is the current hit list:
            // - Widgets in a but not in b get a mouse_leave event
            // - Widgets in b but not in a get a mouse_enter event
            // - Widgets in both receive nothing
            const a = self.last_hit_list;
            const b = hits.items;

            // Find widgets in a but not b
            for (a) |a_item| {
                const a_widget = a_item.widget;
                for (b) |b_item| {
                    const b_widget = b_item.widget;
                    if (a_widget.eql(b_widget)) break;
                } else {
                    // a_item is not in b
                    try a_widget.handleEvent(ctx, .mouse_leave);
                    try app.handleCommand(&ctx.cmds);
                }
            }

            // Widgets in b but not in a
            for (b) |b_item| {
                const b_widget = b_item.widget;
                for (a) |a_item| {
                    const a_widget = a_item.widget;
                    if (b_widget.eql(a_widget)) break;
                } else {
                    // b_item is not in a.
                    try b_widget.handleEvent(ctx, .mouse_enter);
                    try app.handleCommand(&ctx.cmds);
                }
            }

            // Store a copy of this hit list for next frame
            app.allocator.free(self.last_hit_list);
            self.last_hit_list = try app.allocator.dupe(vxfw.HitResult, hits.items);
        }

        const target = hits.pop() orelse return;

        // capturing phase
        ctx.phase = .capturing;
        for (hits.items) |item| {
            var m_local = mouse;
            m_local.col = @intCast(item.local.col);
            m_local.row = @intCast(item.local.row);
            try item.widget.captureEvent(ctx, .{ .mouse = m_local });
            try self.runCommands(app, ctx);

            if (ctx.consume_event) return;
        }

        // target phase
        ctx.phase = .at_target;
        {
            var m_local = mouse;
            m_local.col = @intCast(target.local.col);
            m_local.row = @intCast(target.local.row);
            try target.widget.handleEvent(ctx, .{ .mouse = m_local });
            try self.runCommands(app, ctx);

            if (ctx.consume_event) return;
        }

        // Bubbling phase
        ctx.phase = .bubbling;
        while (hits.pop()) |item| {
            var m_local = mouse;
            m_local.col = @intCast(item.local.col);
            m_local.row = @intCast(item.local.row);
            try item.widget.handleEvent(ctx, .{ .mouse = m_local });
            try self.runCommands(app, ctx);

            if (ctx.consume_event) return;
        }
    }

    /// Sends .mouse_leave to the widgets in last_hit_list and resets the mouse shape. The mouse has
    /// no position until the next mouse event
    fn mouseExit(self: *MouseHandler, app: *App, ctx: *vxfw.EventContext) anyerror!void {
        if (self.shape_declared or self.shape_commanded) try ctx.setMouseShape(.default);
        self.shape_declared = false;
        self.shape_commanded = false;
        try app.handleCommand(&ctx.cmds);
        for (self.last_hit_list) |item| {
            try item.widget.handleEvent(ctx, .mouse_leave);
            try app.handleCommand(&ctx.cmds);
        }
        app.allocator.free(self.last_hit_list);
        self.last_hit_list = &.{};
        self.mouse = null;
    }
};

/// Maintains a tree of focusable nodes. Delivers events to the currently focused node, walking up
/// the tree until the event is handled
const FocusHandler = struct {
    root: Widget,
    focused_widget: vxfw.Widget,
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
    }

    /// Update the focus list
    fn update(self: *FocusHandler, allocator: Allocator, surface: vxfw.Surface) Allocator.Error!void {
        // clear path
        self.path_to_focused.clearAndFree(allocator);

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
            // Add child to list if it is the focused widget or one of it's own children is
            if (try self.childHasFocus(allocator, child.surface)) {
                try self.path_to_focused.append(allocator, surface.widget);
                return true;
            }
        }
        return false;
    }

    fn focusWidget(self: *FocusHandler, ctx: *vxfw.EventContext, widget: vxfw.Widget) anyerror!void {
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
        child: ?*@This() = null,

        fn widget(self: *@This()) Widget {
            return .{ .userdata = self, .eventHandler = handle, .drawFn = draw };
        }

        // A container hands the focus it receives to its child.
        fn handle(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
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
    var focus = FocusHandler.init(testing.allocator, root.widget());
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

test "FocusHandler: a FlexColumn child below the last row keeps focus" {
    const top: vxfw.Text = .{ .text = "top" };
    const inner: vxfw.Text = .{ .text = "inner" };
    const border: vxfw.Border = .{ .child = inner.widget() };
    const column: vxfw.FlexColumn = .{ .children = &.{
        .{ .widget = top.widget(), .flex = 0 },
        .{ .widget = border.widget(), .flex = 0 },
    } };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    const surface = try column.draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 10, .height = 1 },
        .cell_size = .{},
    });

    var handler = FocusHandler.init(std.testing.allocator, column.widget());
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
        id: u8,
        events: *std.ArrayList(Record),

        fn widget(self: *@This()) Widget {
            return .{
                .userdata = self,
                .captureHandler = handle,
                .eventHandler = handle,
                .drawFn = draw,
            };
        }

        fn handle(userdata: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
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
        var handler = FocusHandler.init(testing.allocator, root.widget());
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
        loop: *EventLoop,
        keys: usize = 0,
        ticks: usize = 0,

        fn handle(userdata: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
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
    var mouse = MouseHandler.init(widget);
    defer mouse.deinit(testing.allocator);
    var focus = FocusHandler.init(testing.allocator, widget);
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
    var mouse = MouseHandler.init(widget);
    defer mouse.deinit(testing.allocator);
    var focus = FocusHandler.init(testing.allocator, widget);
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
    const widget: vxfw.Widget = .{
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
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    // The test terminal allocates from the testing allocator, which reports
    // it as a leak if init fails without releasing it.
    try std.testing.expectError(error.OutOfMemory, App.init(std.testing.io, failing.allocator(), &env, &.{}));
}

test "MouseHandler: negative coordinates leave the hovered widget" {
    const testing = std.testing;

    const TestWidget = struct {
        mouse_events: usize = 0,
        mouse_enters: usize = 0,
        mouse_leaves: usize = 0,

        fn handle(userdata: *anyopaque, _: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            switch (event) {
                .mouse => self.mouse_events += 1,
                .mouse_enter => self.mouse_enters += 1,
                .mouse_leave => self.mouse_leaves += 1,
                else => {},
            }
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var test_widget: TestWidget = .{};
    const widget: Widget = .{
        .userdata = &test_widget,
        .eventHandler = TestWidget.handle,
        .drawFn = TestWidget.draw,
    };
    const surface: vxfw.Surface = .{
        .size = .{ .width = 1, .height = 1 },
        .widget = widget,
        .buffer = &.{},
        .children = &.{},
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
    var handler = MouseHandler.init(widget);
    handler.last_frame = surface;
    defer handler.deinit(testing.allocator);

    const on_screen_mouse: vaxis.Mouse = .{
        .row = 0,
        .col = 0,
        .button = .none,
        .mods = .{},
        .type = .motion,
    };
    try handler.handleMouse(&app, &ctx, on_screen_mouse);
    try testing.expectEqual(1, test_widget.mouse_events);
    try testing.expectEqual(1, test_widget.mouse_enters);
    try testing.expectEqual(0, test_widget.mouse_leaves);

    var negative_mouse = on_screen_mouse;
    negative_mouse.col = -1;
    handler.mouse = negative_mouse;
    try handler.updateMouse(&app, surface, &ctx);
    try testing.expectEqual(1, test_widget.mouse_events);
    try testing.expectEqual(1, test_widget.mouse_enters);
    try testing.expectEqual(1, test_widget.mouse_leaves);

    try handler.handleMouse(&app, &ctx, on_screen_mouse);
    negative_mouse.row = -1;
    negative_mouse.col = 0;
    try handler.handleMouse(&app, &ctx, negative_mouse);
    try testing.expectEqual(2, test_widget.mouse_events);
    try testing.expectEqual(2, test_widget.mouse_enters);
    try testing.expectEqual(2, test_widget.mouse_leaves);
}

test "MouseHandler: the mouse has the declared shape of the widget under it" {
    const testing = std.testing;
    const Child = struct {
        /// The shape to ask for with a command on each mouse event
        command: ?vaxis.Mouse.Shape = null,
        consume: bool = false,

        fn handleEvent(raw: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event != .mouse) return;
            if (self.command) |shape| try ctx.setMouseShape(shape);
            if (self.consume) ctx.consumeEvent();
        }

        fn draw(_: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            unreachable;
        }

        fn at(self: *@This(), col: i17, shape: ?vaxis.Mouse.Shape) vxfw.SubSurface {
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
    var handler: MouseHandler = .init(root);
    handler.last_frame = surface;
    defer handler.deinit(testing.allocator);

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
        try handler.handleMouse(&app, &ctx, .{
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
    try handler.updateMouse(&app, surface, &ctx);
    try testing.expectEqual(.pointer, app.vx.screen.mouse_shape);
    var moved = surface;
    moved.children = children[1..];
    try handler.updateMouse(&app, moved, &ctx);
    try testing.expectEqual(.default, app.vx.screen.mouse_shape);

    // A consumed event keeps the commanded shape until the next mouse event, as in a drag
    const over_declared: vaxis.Mouse = .{ .row = 0, .col = 0, .button = .left, .mods = .{}, .type = .drag };
    declares.command = .@"ew-resize";
    declares.consume = true;
    try handler.handleMouse(&app, &ctx, over_declared);
    try testing.expectEqual(.@"ew-resize", app.vx.screen.mouse_shape);
    try handler.updateMouse(&app, surface, &ctx);
    try testing.expectEqual(.@"ew-resize", app.vx.screen.mouse_shape);
    try handler.updateMouse(&app, moved, &ctx);
    try testing.expectEqual(.@"ew-resize", app.vx.screen.mouse_shape);
    declares = .{};
    ctx.consume_event = false;
    handler.last_frame = surface;
    try handler.handleMouse(&app, &ctx, over_declared);
    try testing.expectEqual(.pointer, app.vx.screen.mouse_shape);

    // The shape stays default after focus loss until the next mouse event
    ctx.redraw = false;
    try handler.mouseExit(&app, &ctx);
    try testing.expectEqual(.default, app.vx.screen.mouse_shape);
    try testing.expect(ctx.redraw);
    try handler.updateMouse(&app, surface, &ctx);
    try testing.expectEqual(.default, app.vx.screen.mouse_shape);
    try handler.handleMouse(&app, &ctx, over_declared);
    try testing.expectEqual(.pointer, app.vx.screen.mouse_shape);

    // Focus loss also ends a drag over a widget with no declared shape
    commands.consume = true;
    try handler.handleMouse(&app, &ctx, .{ .row = 0, .col = 1, .button = .left, .mods = .{}, .type = .drag });
    try testing.expectEqual(.@"ew-resize", app.vx.screen.mouse_shape);
    try handler.mouseExit(&app, &ctx);
    try testing.expectEqual(.default, app.vx.screen.mouse_shape);
}

test "App layout returns from zero width and zero height" {
    const Probe = struct {
        cells: vxfw.Size = .{},
        placeholders: bool = false,

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.cells = ctx.cell_size;
            self.placeholders = ctx.image_placeholders;
            return vxfw.Surface.init(ctx.arena, .{ .userdata = self, .drawFn = draw }, ctx.max.size());
        }
    };
    var app: App = undefined;
    // Layout reads only the screen and capabilities; this test needs no terminal custody.
    app.vx.screen = .{ .width_pix = 800, .height_pix = 240 };
    app.vx.caps = .{};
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

    // Placeholders need truecolor and confirmed support, or a screen that always uses them
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { supported: bool, guessed: bool = false, rgb: bool = true, forced: bool = false, want: bool }{
        .{ .supported = true, .want = true },
        .{ .supported = false, .want = false },
        .{ .supported = true, .guessed = true, .want = false },
        .{ .supported = true, .rgb = false, .want = false },
        .{ .supported = false, .rgb = false, .forced = true, .want = true },
    }) |case| {
        app.vx.caps.kitty_graphics_features.placeholders = case.supported;
        app.vx.caps.kitty_graphics_features_guessed = case.guessed;
        app.vx.caps.rgb = case.rgb;
        app.vx.screen.image_placeholders = case.forced;
        _ = try app.doLayout(widget, &arena);
        try std.testing.expectEqual(case.want, probe.placeholders);
    }
}

test {
    std.testing.refAllDecls(@This());
}
