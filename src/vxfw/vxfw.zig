const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const vaxis = @import("../main.zig");

pub const App = @import("App.zig");
pub const MouseHandler = @import("MouseHandler.zig");

// Widgets
pub const Animated = @import("Animated.zig");
pub const AnimatedImage = @import("AnimatedImage.zig");
pub const Border = @import("Border.zig");
pub const Button = @import("Button.zig");
pub const Center = @import("Center.zig");
pub const Fade = @import("Fade.zig");
pub const FlexColumn = @import("FlexColumn.zig");
pub const FlexRow = @import("FlexRow.zig");
pub const Image = @import("Image.zig");
pub const ListView = @import("ListView.zig");
pub const Padding = @import("Padding.zig");
pub const RichText = @import("RichText.zig");
pub const ScrollView = @import("ScrollView.zig");
pub const ScrollBars = @import("ScrollBars.zig");
pub const SizedBox = @import("SizedBox.zig");
pub const SplitView = @import("SplitView.zig");
pub const Spinner = @import("Spinner.zig");
pub const Text = @import("Text.zig");
pub const TextField = @import("TextField.zig");
pub const WheelScroll = @import("WheelScroll.zig");

pub const CommandList = std.ArrayList(Command);

pub const UserEvent = struct {
    name: []const u8,
    data: ?*const anyopaque = null,
};

pub const Event = union(enum) {
    key_press: vaxis.Key,
    key_release: vaxis.Key,
    mouse: vaxis.Mouse,
    focus_in, // window has gained focus
    focus_out, // window has lost focus
    paste: []const u8, // bracketed paste, valid only while the event is handled
    clipboard: vaxis.clipboard.Contents, // the reply to a clipboard read, valid only while the event is handled
    color_report: vaxis.Color.Report, // osc 4, 10, 11, 12 response
    color_scheme: vaxis.Color.Scheme, // light / dark OS theme changes
    winsize: vaxis.Winsize, // the window size has changed. This event is always sent when the loop is started
    clipboard_error: vaxis.clipboard.Error, // a clipboard read failed
    app: UserEvent, // A custom event from the app
    tick, // An event from a Tick command
    init, // sent when the application starts
    mouse_leave, // The mouse has left the widget
    mouse_enter, // The mouse has entered the widget
    clipboard_write: vaxis.clipboard.WriteStatus, // the terminal's reply to a clipboard write
    graphics_reply: vaxis.graphics.kitty.Status, // the terminal's reply to a graphics command
};

fn dupeClipboardItem(alloc: Allocator, item: vaxis.clipboard.Item) Allocator.Error!vaxis.clipboard.Item {
    const mime = try alloc.dupe(u8, item.mime);
    errdefer alloc.free(mime);
    const data = try alloc.dupe(u8, item.data);
    errdefer alloc.free(data);
    const aliases = try alloc.alloc([]const u8, item.aliases.len);
    var len: usize = 0;
    errdefer {
        for (aliases[0..len]) |alias| alloc.free(alias);
        alloc.free(aliases);
    }
    for (item.aliases) |alias| {
        aliases[len] = try alloc.dupe(u8, alias);
        len += 1;
    }
    return .{ .mime = mime, .data = data, .aliases = aliases };
}

/// Frees the content of a copy_to_clipboard command
pub fn freeClipboardCopy(alloc: Allocator, content: vaxis.clipboard.Copy) void {
    switch (content) {
        .text => |text| alloc.free(text),
        .mime => |copy| {
            for (copy.items) |item| freeClipboardItem(alloc, item);
            alloc.free(copy.items);
        },
    }
}

fn freeClipboardItem(alloc: Allocator, item: vaxis.clipboard.Item) void {
    alloc.free(item.mime);
    alloc.free(item.data);
    for (item.aliases) |alias| alloc.free(alias);
    alloc.free(item.aliases);
}

/// Frees the content of a request_clipboard command
pub fn freeClipboardRequest(alloc: Allocator, request: vaxis.clipboard.Request) void {
    switch (request) {
        .text => {},
        .mime => |read| {
            alloc.free(read.types);
            if (read.password) |password| alloc.free(password);
        },
    }
}

pub const Tick = struct {
    deadline: std.Io.Timestamp,
    widget: Widget,

    pub fn lessThan(_: void, lhs: Tick, rhs: Tick) bool {
        return lhs.deadline.nanoseconds > rhs.deadline.nanoseconds;
    }

    pub fn in(io: std.Io, ms: u32, widget: Widget) Command {
        const now: std.Io.Timestamp = .now(io, .awake);
        const deadline = now.addDuration(.fromMilliseconds(ms));
        return .{
            .tick = .{
                .deadline = deadline,
                .widget = widget,
            },
        };
    }
};

pub const Command = union(enum) {
    /// Callback the event with a tick event at the specified deadline
    tick: Tick,
    /// Drop a widget's pending ticks
    cancel_ticks: Widget,
    /// Change the mouse shape. This also has an implicit redraw. `Widget.mouse_shape` takes
    /// precedence, unless the handler also consumes a mouse event, as during a drag
    set_mouse_shape: vaxis.Mouse.Shape,
    /// Request that this widget receives focus
    request_focus: Widget,

    /// Copy to the host clipboard with Vaxis.copyToSystemClipboard. App frees
    /// the content with freeClipboardCopy, so build it with copyToClipboard
    /// or copyItems.
    copy_to_clipboard: vaxis.clipboard.Copy,

    /// Read the host clipboard with Vaxis.requestSystemClipboard. App frees
    /// the request with freeClipboardRequest, so build it with
    /// requestClipboard.
    request_clipboard: vaxis.clipboard.Request,

    /// Set the title of the terminal
    set_title: []const u8,

    /// Queue a refresh of the entire screen. Implicitly sets redraw
    queue_refresh,

    /// Send a system notification
    notify: struct {
        title: ?[]const u8,
        body: []const u8,
    },

    query_color: vaxis.Cell.Color.Kind,
};

pub const EventContext = struct {
    phase: Phase = .at_target,
    io: std.Io,
    alloc: Allocator,
    cmds: CommandList,

    /// The event was handled, do not pass it on
    consume_event: bool = false,
    /// Tells the event loop to redraw the UI
    redraw: bool = true,
    /// Quit the application
    quit: bool = false,

    pub const Phase = enum {
        capturing,
        at_target,
        bubbling,
    };

    pub fn addCmd(self: *EventContext, cmd: Command) Allocator.Error!void {
        try self.cmds.append(self.alloc, cmd);
        switch (cmd) {
            .set_mouse_shape, .queue_refresh => self.redraw = true,
            else => {},
        }
    }

    pub fn tick(self: *EventContext, ms: u32, widget: Widget) Allocator.Error!void {
        try self.addCmd(Tick.in(self.io, ms, widget));
    }

    /// Drops the widget's pending ticks. A widget must do this before it is freed.
    pub fn cancelTicks(self: *EventContext, widget: Widget) Allocator.Error!void {
        try self.addCmd(.{ .cancel_ticks = widget });
    }

    /// The time on the awake clock, like `DrawContext.now`
    pub fn now(self: *const EventContext) std.Io.Timestamp {
        return .now(self.io, .awake);
    }

    pub fn consumeAndRedraw(self: *EventContext) void {
        self.consume_event = true;
        self.redraw = true;
    }

    pub fn consumeEvent(self: *EventContext) void {
        self.consume_event = true;
    }

    pub fn setMouseShape(self: *EventContext, shape: vaxis.Mouse.Shape) Allocator.Error!void {
        try self.addCmd(.{ .set_mouse_shape = shape });
    }

    pub fn requestFocus(self: *EventContext, widget: Widget) Allocator.Error!void {
        try self.addCmd(.{ .request_focus = widget });
    }

    /// Copy content to clipboard as plain text, with OSC 52.
    /// content is duplicated using self.alloc.
    /// Caller retains ownership of their copy of content.
    pub fn copyToClipboard(self: *EventContext, content: []const u8) Allocator.Error!void {
        const text = try self.alloc.dupe(u8, content);
        errdefer self.alloc.free(text);
        try self.addCmd(.{ .copy_to_clipboard = .{ .text = text } });
    }

    /// Copy items to the clipboard, one for each MIME type. The terminal
    /// gets all of them when it supports the kitty clipboard protocol, and
    /// the text/plain item otherwise.
    /// items are duplicated using self.alloc.
    /// Caller retains ownership of their copy of items.
    pub fn copyItems(self: *EventContext, items: []const vaxis.clipboard.Item) Allocator.Error!void {
        const owned = try self.alloc.alloc(vaxis.clipboard.Item, items.len);
        var len: usize = 0;
        errdefer {
            for (owned[0..len]) |item| freeClipboardItem(self.alloc, item);
            self.alloc.free(owned);
        }
        for (items) |item| {
            owned[len] = try dupeClipboardItem(self.alloc, item);
            len += 1;
        }
        try self.addCmd(.{ .copy_to_clipboard = .{ .mime = .{ .items = owned } } });
    }

    /// Read the clipboard. The reply is a clipboard or clipboard_error event for
    /// the focused widget. A refused OSC 52 read gets no reply. Without the kitty
    /// clipboard protocol, a request that doesn't include text/plain gets no reply.
    /// request is duplicated using self.alloc.
    /// Caller retains ownership of their copy of request.
    pub fn requestClipboard(self: *EventContext, request: vaxis.clipboard.Request) Allocator.Error!void {
        var owned = request;
        switch (owned) {
            .text => {},
            .mime => |*read| {
                read.types = try self.alloc.dupe(u8, read.types);
                errdefer self.alloc.free(read.types);
                if (read.password) |password| read.password = try self.alloc.dupe(u8, password);
            },
        }
        errdefer freeClipboardRequest(self.alloc, owned);
        try self.addCmd(.{ .request_clipboard = owned });
    }

    /// Set window title.
    /// title is duplicated using self.alloc.
    /// Caller retains ownership of their copy of title.
    pub fn setTitle(self: *EventContext, title: []const u8) Allocator.Error!void {
        try self.addCmd(.{ .set_title = try self.alloc.dupe(u8, title) });
    }

    pub fn queueRefresh(self: *EventContext) Allocator.Error!void {
        try self.addCmd(.queue_refresh);
    }

    /// Send a system notification. This function dupes title and body using self.alloc.
    /// They will be freed once the notification has been sent
    pub fn sendNotification(
        self: *EventContext,
        maybe_title: ?[]const u8,
        body: []const u8,
    ) Allocator.Error!void {
        const alloc = self.alloc;
        if (maybe_title) |title| {
            return self.addCmd(.{ .notify = .{
                .title = try alloc.dupe(u8, title),
                .body = try alloc.dupe(u8, body),
            } });
        }
        return self.addCmd(.{ .notify = .{
            .title = null,
            .body = try alloc.dupe(u8, body),
        } });
    }

    pub fn queryColor(self: *EventContext, kind: vaxis.Cell.Color.Kind) Allocator.Error!void {
        try self.addCmd(.{ .query_color = kind });
    }
};

pub const DrawContext = struct {
    /// Allocator backed by an arena. Widgets do not need to free their own resources, they will be
    /// freed after rendering
    arena: Allocator,
    /// Constraints
    min: Size,
    max: MaxSize,

    /// Size of a single cell, in pixels
    cell_size: Size,

    /// Draw images with Unicode placeholders
    image_placeholders: bool = false,

    /// The frame's time on the awake clock, the same for every widget
    now: std.Io.Timestamp,

    /// The terminal's colors, empty if it can't show RGB colors
    palette: *const vaxis.Palette = &.{},

    // Unicode stuff
    var width_method: vaxis.gwidth.Method = .unicode;

    pub fn init(method: vaxis.gwidth.Method) void {
        DrawContext.width_method = method;
    }

    /// The terminal width method used by stringWidth.
    pub fn widthMethod(_: DrawContext) vaxis.gwidth.Method {
        return DrawContext.width_method;
    }

    pub fn stringWidth(self: DrawContext, str: []const u8) usize {
        return vaxis.gwidth.gwidth(str, self.widthMethod());
    }

    pub fn graphemeIterator(_: DrawContext, str: []const u8) vaxis.unicode.GraphemeIterator {
        return vaxis.unicode.graphemeIterator(str);
    }

    pub fn withConstraints(self: DrawContext, min: Size, max: MaxSize) DrawContext {
        return .{
            .arena = self.arena,
            .min = min,
            .max = max,
            .cell_size = self.cell_size,
            .image_placeholders = self.image_placeholders,
            .now = self.now,
            .palette = self.palette,
        };
    }
};

pub const Size = struct {
    width: u16 = 0,
    height: u16 = 0,
};

pub const MaxSize = struct {
    width: ?u16 = null,
    height: ?u16 = null,

    /// Returns true if the row would fall outside of this height. A null height value is infinite
    /// and always returns false
    pub fn outsideHeight(self: MaxSize, row: u16) bool {
        const max = self.height orelse return false;
        return row >= max;
    }

    /// Returns true if the col would fall outside of this width. A null width value is infinite
    /// and always returns false
    pub fn outsideWidth(self: MaxSize, col: u16) bool {
        const max = self.width orelse return false;
        return col >= max;
    }

    /// Asserts that neither height nor width are null
    pub fn size(self: MaxSize) Size {
        assert(self.width != null);
        assert(self.height != null);
        return .{
            .width = self.width.?,
            .height = self.height.?,
        };
    }

    pub fn fromSize(other: Size) MaxSize {
        return .{
            .width = other.width,
            .height = other.height,
        };
    }
};

/// The Widget interface
pub const Widget = struct {
    userdata: *anyopaque,
    captureHandler: ?*const fn (userdata: *anyopaque, ctx: *EventContext, event: Event) anyerror!void = null,
    eventHandler: ?*const fn (userdata: *anyopaque, ctx: *EventContext, event: Event) anyerror!void = null,
    drawFn: *const fn (userdata: *anyopaque, ctx: DrawContext) Allocator.Error!Surface,
    /// Returns the size `drawFn` would return. Null means `measure` draws to find the size.
    measureFn: ?*const fn (userdata: *anyopaque, ctx: DrawContext) Allocator.Error!Size = null,
    /// The shape of the mouse over this widget and its children. A child can declare its own shape.
    /// Null uses the shape of the parent.
    mouse_shape: ?vaxis.Mouse.Shape = null,

    pub fn captureEvent(self: Widget, ctx: *EventContext, event: Event) anyerror!void {
        if (self.captureHandler) |handle| {
            return handle(self.userdata, ctx, event);
        }
    }

    pub fn handleEvent(self: Widget, ctx: *EventContext, event: Event) anyerror!void {
        if (self.eventHandler) |handle| {
            return handle(self.userdata, ctx, event);
        }
    }

    pub fn draw(self: Widget, ctx: DrawContext) Allocator.Error!Surface {
        return self.drawFn(self.userdata, ctx);
    }

    /// The size `draw` returns for `ctx`.
    pub fn measure(self: Widget, ctx: DrawContext) Allocator.Error!Size {
        if (self.measureFn) |measure_fn| return measure_fn(self.userdata, ctx);
        return (try self.draw(ctx)).size;
    }

    /// Fails unless `measure` returns the size of the surface `draw` returns for `ctx`.
    pub fn expectMeasureMatchesDraw(self: Widget, ctx: DrawContext) !void {
        const drawn = try self.draw(ctx);
        try testing.expectEqual(drawn.size, try self.measure(ctx));
    }

    /// Returns true if the Widgets point to the same widget instance. To be considered the same,
    /// the userdata and drawFn fields must point to the same values in both widgets
    pub fn eql(self: Widget, other: Widget) bool {
        return @intFromPtr(self.userdata) == @intFromPtr(other.userdata) and
            @intFromPtr(self.drawFn) == @intFromPtr(other.drawFn);
    }
};

pub const FlexItem = struct {
    widget: Widget,
    /// A value of zero means the child will have it's inherent size. Any value greater than zero
    /// and the remaining space will be proportioned to each item
    flex: u8 = 1,

    pub fn init(child: Widget, flex: u8) FlexItem {
        return .{ .widget = child, .flex = flex };
    }
};

const log = std.log.scoped(.vaxis);

pub const Point = struct {
    row: u16,
    col: u16,
};

pub const RelativePoint = struct {
    row: i17,
    col: i17,
};

/// Result of a hit test
pub const HitResult = struct {
    local: Point,
    widget: Widget,
};

pub const CursorState = struct {
    /// Local coordinates
    row: u16,
    /// Local coordinates
    col: u16,
    shape: vaxis.Cell.CursorShape = .default,
};

pub const Surface = struct {
    /// Size of this surface
    size: Size,
    /// The widget this surface belongs to
    widget: Widget,

    /// Cursor state
    cursor: ?CursorState = null,

    /// Secondary cursors in local coordinates
    secondary_cursors: []const vaxis.Screen.SecondaryCursor = &.{},

    /// Contents of this surface. Must be len == 0 or  len == size.width * size.height
    buffer: []vaxis.Cell,
    /// Whether some cells have `transparent` set
    transparent: bool = false,
    /// Images over the cells and below the children, in local coordinates
    images: std.ArrayList(vaxis.ImageList.Entry) = .empty,
    /// Time until this surface changes without an event. The app draws a new frame then.
    redraw_after_ms: ?u32 = null,
    /// How much this surface and its children cover the cells below, from 0 to 1. Images can't blend.
    /// Above 0, the ones in this surface show in full, and its cells hide the ones below.
    opacity: f32 = 1,

    children: []SubSurface,

    pub fn empty(widget: Widget) Surface {
        return .{
            .size = .{},
            .widget = widget,
            .buffer = &.{},
            .children = &.{},
        };
    }

    /// Asks for a new frame after a delay, unless an earlier one is due. Null changes nothing.
    pub fn redrawAfter(self: *Surface, delay_ms: ?u32) void {
        const delay = delay_ms orelse return;
        self.redraw_after_ms = @min(delay, self.redraw_after_ms orelse delay);
    }

    /// Creates a slice of vaxis.Cell's equal to size.width * size.height
    pub fn createBuffer(allocator: Allocator, size: Size) Allocator.Error![]vaxis.Cell {
        const buffer = try allocator.alloc(vaxis.Cell, @as(usize, size.width) * size.height);
        @memset(buffer, .{ .default = true });
        return buffer;
    }

    pub fn init(allocator: Allocator, widget: Widget, size: Size) Allocator.Error!Surface {
        return .{
            .size = size,
            .widget = widget,
            .buffer = try Surface.createBuffer(allocator, size),
            .children = &.{},
        };
    }

    pub fn initWithChildren(
        allocator: Allocator,
        widget: Widget,
        size: Size,
        children: []SubSurface,
    ) Allocator.Error!Surface {
        return .{
            .size = size,
            .widget = widget,
            .buffer = try Surface.createBuffer(allocator, size),
            .children = children,
        };
    }

    /// Draw directly into this surface's cells. A container without cells
    /// yields an empty window. Cursor changes stay on the scratch screen, and
    /// so do images until `takeImages`.
    /// To show secondary cursors, set `secondary_cursors` instead.
    /// Keep the buffer and scratch screen alive while using the window or
    /// its children. Do not deinit the scratch screen or free its buffer.
    pub fn window(self: Surface, ctx: DrawContext, screen: *vaxis.Screen) vaxis.Window {
        const count = @as(usize, self.size.width) * self.size.height;
        assert(self.buffer.len == 0 or self.buffer.len == count);
        const size: Size = if (self.buffer.len == count) self.size else .{};
        screen.* = .{
            .width = size.width,
            .height = size.height,
            .width_method = ctx.widthMethod(),
            .buf = self.buffer,
            .images = .{ .alloc = ctx.arena },
        };
        return .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = size.width,
            .height = size.height,
            .screen = screen,
        };
    }

    /// Adds the images drawn in a window from `window`
    pub fn takeImages(self: *Surface, arena: Allocator, screen: *vaxis.Screen) Allocator.Error!void {
        for (screen.images.entries.items, 0..) |entry, i| {
            for (try screen.images.visibleParts(i, self.buffer, self.size.width)) |part| {
                var shown = entry;
                shown.clip = part;
                try self.addImage(arena, shown);
            }
        }
    }

    /// Draws an image over the surface's cells and earlier images. Images outside the surface are
    /// clipped.
    pub fn addImage(self: *Surface, arena: Allocator, entry: vaxis.ImageList.Entry) Allocator.Error!void {
        try self.images.append(arena, entry);
    }

    /// The last image whose top left is at a cell
    pub fn imageAt(self: Surface, col: usize, row: usize) ?vaxis.ImageList.Entry {
        var i = self.images.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.images.items[i];
            if (entry.col == col and entry.row == row) return entry;
        }
        return null;
    }

    pub fn writeCell(self: Surface, col: u16, row: u16, cell: vaxis.Cell) void {
        if (self.size.width <= col) return;
        if (self.size.height <= row) return;
        const i = (@as(usize, row) * self.size.width) + col;
        assert(i < self.buffer.len);
        self.buffer[i] = cell;
    }

    pub fn readCell(self: Surface, col: usize, row: usize) vaxis.Cell {
        assert(col < self.size.width);
        assert(row < self.size.height);
        const i = (row * self.size.width) + col;
        assert(i < self.buffer.len);
        return self.buffer[i];
    }

    /// Creates a new surface of the same width, with the buffer trimmed to a given height
    pub fn trimHeight(self: Surface, height: u16) Surface {
        assert(height <= self.size.height);
        var trimmed = self;
        trimmed.size.height = height;
        if (self.buffer.len != 0)
            trimmed.buffer = self.buffer[0 .. @as(usize, self.size.width) * height];
        if (self.cursor) |cursor| {
            if (cursor.row >= height) trimmed.cursor = null;
        }
        return trimmed;
    }

    /// Walks the Surface tree to produce a list of all widgets that intersect Point. Point will
    /// always be translated to local Surface coordinates. Asserts that this Surface does contain Point
    pub fn hitTest(
        self: Surface,
        allocator: Allocator,
        list: *std.ArrayList(HitResult),
        point: Point,
    ) Allocator.Error!void {
        assert(point.col < self.size.width);
        assert(point.row < self.size.height);
        if (self.opacity <= 0) return;
        // Add this widget to the hit list if it has an event or capture handler
        if (self.widget.eventHandler != null or self.widget.captureHandler != null)
            try list.append(allocator, .{ .local = point, .widget = self.widget });
        for (self.children) |child| {
            if (!child.containsPoint(point)) continue;
            const child_point: Point = .{
                .row = @intCast(point.row - child.origin.row),
                .col = @intCast(point.col - child.origin.col),
            };
            try child.surface.hitTest(allocator, list, child_point);
        }
    }

    /// The declared mouse shape of the innermost widget at Point. Skips widgets with a null shape,
    /// so an overlay must declare `.default` to hide the shapes below it. Where siblings overlap, the
    /// last one in `children` wins. Asserts that this Surface does contain Point
    pub fn mouseShape(self: Surface, point: Point) ?vaxis.Mouse.Shape {
        assert(point.col < self.size.width);
        assert(point.row < self.size.height);
        if (self.opacity <= 0) return null;
        var i = self.children.len;
        while (i > 0) {
            i -= 1;
            const child = self.children[i];
            if (!child.containsPoint(point)) continue;
            const child_point: Point = .{
                .row = @intCast(point.row - child.origin.row),
                .col = @intCast(point.col - child.origin.col),
            };
            if (child.surface.mouseShape(child_point)) |shape| return shape;
        }
        return self.widget.mouse_shape;
    }

    /// Time until the earliest `redraw_after_ms` in the visible part of this surface and its
    /// children, or null if nothing changes without an event
    pub fn nextRedraw(self: Surface) ?u32 {
        return self.nextRedrawIn(0, 0, .{ .right = @max(self.size.width, 1), .bottom = @max(self.size.height, 1) });
    }

    const Bounds = struct { left: i32 = 0, top: i32 = 0, right: i32, bottom: i32 };

    fn nextRedrawIn(self: Surface, col: i32, row: i32, parent: Bounds) ?u32 {
        // An empty surface counts as one cell, so it can still grow
        const visible: Bounds = .{
            .left = @max(parent.left, col),
            .top = @max(parent.top, row),
            .right = @min(parent.right, col + @max(self.size.width, 1)),
            .bottom = @min(parent.bottom, row + @max(self.size.height, 1)),
        };
        if (visible.left >= visible.right or visible.top >= visible.bottom) return null;
        var earliest = self.redraw_after_ms;
        if (self.opacity <= 0) return earliest;
        for (self.children) |child| {
            const origin = child.origin;
            const next = child.surface.nextRedrawIn(col + origin.col, row + origin.row, visible) orelse continue;
            earliest = @min(next, earliest orelse next);
        }
        return earliest;
    }

    /// Copies the cells and images of the surface and its children to a window. Later surfaces hide
    /// the parts of images below their cells, except their transparent ones.
    pub fn render(self: Surface, win: vaxis.Window, focused: Widget) void {
        self.renderClipped(win, focused, 1);
    }

    fn renderClipped(self: Surface, win: vaxis.Window, focused: Widget, parent_opacity: f32) void {
        const opacity = parent_opacity * std.math.clamp(self.opacity, 0, 1);
        if (opacity == 0) return;
        if (@max(
            0,
            -@as(i32, win.x_off),
            -@as(i32, win.parent_x_off),
        ) >= @min(win.width, @as(i32, win.screen.width) - win.x_off) or
            @max(
                0,
                -@as(i32, win.y_off),
                -@as(i32, win.parent_y_off),
            ) >= @min(win.height, @as(i32, win.screen.height) - win.y_off))
            return;

        // render self first
        if (self.buffer.len > 0) {
            assert(self.buffer.len == @as(usize, self.size.width) * self.size.height);
            // Copy the rows and columns that Window.writeCell would keep, a row at a time.
            const screen = win.screen;
            const x_off: i32 = win.x_off;
            const y_off: i32 = win.y_off;
            const first_row: i32 = @max(0, -y_off, -@as(i32, win.parent_y_off));
            const end_row: i32 = @min(self.size.height, win.height, @as(i32, screen.height) - y_off);
            const first_col: i32 = @max(0, -x_off, -@as(i32, win.parent_x_off));
            const end_col: i32 = @min(self.size.width, win.width, @as(i32, screen.width) - x_off);
            if (first_col < end_col) {
                const cols: usize = @intCast(end_col - first_col);
                var row = first_row;
                while (row < end_row) : (row += 1) {
                    const from = self.buffer[@as(usize, @intCast(row)) * self.size.width ..][0..self.size.width];
                    const to_row: usize = @intCast(row + y_off);
                    const to = screen.buf[to_row * screen.width ..][0..screen.width];
                    const from_col: usize = @intCast(first_col);
                    const to_col: usize = @intCast(first_col + x_off);
                    const visible = from[from_col..][0..cols];
                    if (opacity < 1 and screen.palette.canBlend()) {
                        for (visible, to_col..) |cell, col| {
                            if (cell.transparent) continue;
                            const under = to[col];
                            const rest = visible[col - to_col ..];
                            const keep = showsThrough(under, rest, screen.width_method);
                            const blended = blendCell(&screen.palette, cell, under, opacity, keep);
                            screen.writeCell(@intCast(col), @intCast(to_row), blended);
                        }
                    } else if (!self.transparent) {
                        @memcpy(to[to_col..][0..cols], visible);
                        const start = to_row * screen.width + to_col;
                        // A wide character in the last column also covers the next one
                        const overflow = visible[cols - 1].char.width -| 1;
                        screen.images.hide(start, start + @min(cols + overflow, screen.width - to_col));
                    } else for (visible, to_col..) |cell, col| {
                        screen.writeCell(@intCast(col), @intCast(to_row), cell);
                    }
                }
            }
        }

        for (self.images.items) |entry|
            win.addImage(entry) catch |err| log.warn("couldn't draw image {d}: {t}", .{ entry.img_id, err });

        if (self.cursor) |cursor| {
            if (self.widget.eql(focused)) {
                win.showCursor(cursor.col, cursor.row);
                win.setCursorShape(cursor.shape);
            }
        }

        // Sort children by z-index. Insertion sort needs no buffer and makes one pass over children
        // that are already in order.
        if (self.children.len > 1)
            std.sort.insertion(SubSurface, self.children, {}, SubSurface.lessThan);

        for (self.children) |child|
            child.surface.renderClipped(child.window(win), focused, opacity);
    }

    /// Whether the character of a cell shows below the start of `over`: blank cells must cover all
    /// of it
    fn showsThrough(under: vaxis.Cell, over: []const vaxis.Cell, method: vaxis.gwidth.Method) bool {
        if (isBlank(under) or under.scale.scale > 1) return false;
        const char = under.char;
        const width = if (char.width > 0) char.width else vaxis.gwidth.gwidth(char.grapheme, method);
        if (width > over.len) return false;
        for (over[0..@max(width, 1)]) |cell| if (cell.transparent or !isBlank(cell)) return false;
        return true;
    }

    fn isBlank(cell: vaxis.Cell) bool {
        return std.mem.trim(u8, cell.char.grapheme, " ").len == 0 and
            cell.style.ul_style == .off and !cell.style.strikethrough;
    }

    /// Blends a cell with the one below it. With `keep`, the character below shows. A cell with an
    /// unknown color covers the one below it.
    fn blendCell(
        palette: *const vaxis.Palette,
        over: vaxis.Cell,
        under: vaxis.Cell,
        opacity: f32,
        keep: bool,
    ) vaxis.Cell {
        const top = palette.flatten(over.style) orelse return over;
        const bottom = palette.flatten(under.style) orelse return over;
        var out = if (keep) under else over;
        out.default = false;
        out.style = if (keep) bottom else top;
        out.style.bg = palette.mix(bottom.bg, .bg, top.bg, .bg, opacity) orelse return over;
        if (isBlank(out)) {
            out.style.fg = .default;
            return out;
        }
        for ([_]*vaxis.Color{ &out.style.fg, &out.style.ul }) |color| {
            // A default underline follows the foreground
            if (color == &out.style.ul and color.* == .default) continue;
            color.* = (if (keep)
                palette.mix(color.*, .fg, top.bg, .bg, opacity)
            else
                palette.mix(bottom.bg, .bg, color.*, .fg, opacity)) orelse return over;
        }
        return out;
    }

    /// Adds the secondary cursors of this surface and its children to the window's screen.
    /// `alloc` must be the allocator passed to `Vaxis.resize`.
    pub fn renderSecondaryCursors(self: Surface, alloc: Allocator, win: vaxis.Window) Allocator.Error!void {
        if (self.opacity <= 0) return;
        for (self.secondary_cursors) |cursor|
            try win.showSecondaryCursor(alloc, cursor.col, cursor.row, cursor.shape);
        for (self.children) |child|
            try child.surface.renderSecondaryCursors(alloc, child.window(win));
    }

    /// Returns true if the surface satisfies a set of constraints
    pub fn satisfiesConstraints(self: Surface, min: Size, max: Size) bool {
        return self.size.width < max.width and
            self.size.width > min.width and
            self.size.height < max.height and
            self.size.height > min.height;
    }
};

pub const SubSurface = struct {
    /// Origin relative to parent
    origin: RelativePoint,
    /// This surface
    surface: Surface,
    /// z-index relative to siblings
    z_index: u8 = 0,

    pub fn lessThan(_: void, lhs: SubSurface, rhs: SubSurface) bool {
        return lhs.z_index < rhs.z_index;
    }

    /// Returns true if this SubSurface contains Point. Point must be in parent local units
    pub fn containsPoint(self: SubSurface, point: Point) bool {
        return point.col >= self.origin.col and
            point.row >= self.origin.row and
            point.col < (self.origin.col + self.surface.size.width) and
            point.row < (self.origin.row + self.surface.size.height);
    }

    fn window(self: SubSurface, parent: vaxis.Window) vaxis.Window {
        return parent.child(.{
            .x_off = @intCast(self.origin.col),
            .y_off = @intCast(self.origin.row),
            .width = @intCast(self.surface.size.width),
            .height = @intCast(self.surface.size.height),
        });
    }
};

test {
    testing.refAllDecls(@This());
}

test "SubSurface: containsPoint" {
    const surf: SubSurface = .{
        .origin = .{ .row = 2, .col = 2 },
        .surface = .{
            .size = .{ .width = 10, .height = 10 },
            .widget = undefined,
            .children = &.{},
            .buffer = &.{},
        },
        .z_index = 0,
    };

    try testing.expect(surf.containsPoint(.{ .row = 2, .col = 2 }));
    try testing.expect(surf.containsPoint(.{ .row = 3, .col = 3 }));
    try testing.expect(surf.containsPoint(.{ .row = 11, .col = 11 }));

    try testing.expect(!surf.containsPoint(.{ .row = 1, .col = 1 }));
    try testing.expect(!surf.containsPoint(.{ .row = 12, .col = 12 }));
    try testing.expect(!surf.containsPoint(.{ .row = 2, .col = 12 }));
    try testing.expect(!surf.containsPoint(.{ .row = 12, .col = 2 }));
}

test "Widget: measure matches draw" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    DrawContext.init(.unicode);

    const text: Text = .{ .text = "a few words\tto wrap, with 世界" };
    const rich: RichText = .{ .text = &.{ .{ .text = "rich text " }, .{ .text = "in two spans" } } };
    const padding: Padding = .{ .child = text.widget(), .padding = .{ .left = 1, .right = 2, .top = 1, .bottom = 1 } };
    const sized: SizedBox = .{ .child = rich.widget(), .size = .{ .width = 6, .height = 3 } };
    const center: Center = .{ .child = text.widget() };
    const border: Border = .{ .child = padding.widget() };
    const framed: Border = .{ .child = rich.widget() };
    const column: FlexColumn = .{ .children = &.{
        .{ .widget = text.widget() },
        .{ .widget = framed.widget(), .flex = 1 },
    } };
    const row: FlexRow = .{ .children = &.{ .{ .widget = text.widget() }, .{ .widget = rich.widget(), .flex = 1 } } };
    var drawn_only = padding.widget();
    drawn_only.measureFn = null;

    const image: Image = .{ .image = .init(1, 200, 100) };
    const bounded = [_]Widget{
        text.widget(),
        rich.widget(),
        padding.widget(),
        sized.widget(),
        center.widget(),
        border.widget(),
        column.widget(),
        row.widget(),
        image.widget(),
        drawn_only,
    };
    for ([_]u16{ 1, 5, 12, 40 }) |width| {
        for ([_]u16{ 1, 4, 20 }) |height| {
            for (bounded) |widget| try widget.expectMeasureMatchesDraw(.{
                .arena = arena.allocator(),
                .min = .{},
                .max = .{ .width = width, .height = height },
                .now = .zero,
                .cell_size = .{ .width = 10, .height = 20 },
            });
        }
        for ([_]Widget{ text.widget(), rich.widget(), sized.widget(), framed.widget(), image.widget() }) |widget| {
            try widget.expectMeasureMatchesDraw(.{
                .arena = arena.allocator(),
                .min = .{ .width = 2, .height = 2 },
                .max = .{ .width = width, .height = null },
                .now = .zero,
                .cell_size = .{ .width = 10, .height = 20 },
            });
        }
    }
}

test "refAllDecls" {
    testing.refAllDecls(@This());
}

test "trimHeight keeps visible cursors and supports surfaces without cells" {
    var surface: Surface = .empty(undefined);
    surface.size = .{ .width = 2, .height = 3 };
    surface.cursor = .{ .row = 1, .col = 0 };
    try testing.expectEqual(surface.cursor, surface.trimHeight(2).cursor);
    try testing.expectEqual(null, surface.trimHeight(1).cursor);
    try testing.expectEqual(0, surface.trimHeight(1).buffer.len);
}

test "Surface.window borrows cells and clips child writes" {
    var cells: [6]vaxis.Cell = @splat(.{});
    var surface: Surface = .{
        .size = .{ .width = 3, .height = 2 },
        .widget = undefined,
        .buffer = &cells,
        .children = &.{},
    };
    surface.writeCell(0, 0, .{ .char = .{ .grapheme = "a" } });
    var screen: vaxis.Screen = undefined;

    const ctx: DrawContext = .{ .arena = testing.allocator, .min = .{}, .max = .{}, .now = .zero, .cell_size = .{} };

    const previous = ctx.widthMethod();
    defer DrawContext.init(previous);

    DrawContext.init(.unicode);
    const win = surface.window(ctx, &screen);
    try testing.expectEqualStrings("a", win.readCell(0, 0).?.char.grapheme);
    try testing.expectEqual(vaxis.gwidth.Method.unicode, win.screen.width_method);
    const child = win.child(.{ .x_off = 1, .y_off = 1, .width = 1 });
    child.writeCell(0, 0, .{ .char = .{ .grapheme = "b" } });
    child.writeCell(1, 0, .{ .char = .{ .grapheme = "c" } });
    try testing.expectEqualStrings("b", surface.readCell(1, 1).char.grapheme);
    try testing.expectEqualDeep(vaxis.Cell{}, surface.readCell(2, 1));

    surface.buffer = &.{};

    DrawContext.init(.wcwidth);
    const empty = surface.window(ctx, &screen);
    empty.writeCell(0, 0, .{});
    try testing.expect(empty.readCell(0, 0) == null);

    surface.size.height = 0;
    DrawContext.init(.unicode);
    const flat = surface.window(ctx, &screen);
    try testing.expectEqual(surface.size.width, flat.width);
    try testing.expectEqual(0, flat.height);
}

test "Surface: satisfiesConstraints" {
    const surf: Surface = .{
        .size = .{ .width = 10, .height = 10 },
        .widget = undefined,
        .children = &.{},
        .buffer = &.{},
    };

    try testing.expect(surf.satisfiesConstraints(.{ .width = 1, .height = 1 }, .{ .width = 20, .height = 20 }));
    try testing.expect(!surf.satisfiesConstraints(.{ .width = 10, .height = 10 }, .{ .width = 20, .height = 20 }));
    try testing.expect(!surf.satisfiesConstraints(.{ .width = 1, .height = 1 }, .{ .width = 10, .height = 10 }));
}

test "All widgets have a doctest and refAllDecls test" {
    const io = std.testing.io;
    // This test goes through every file in src/ and checks that it has a doctest (the filename
    // stripped of ".zig" matches a test name) and a test called "refAllDecls". It makes no
    // guarantees about the quality of the test, but it does ensure it exists which at least makes
    // it easy to fail CI early, or spot bad tests vs non-existant tests
    const excludes = &[_][]const u8{ "vxfw.zig", "App.zig" };

    var cwd = try std.Io.Dir.cwd().openDir(io, "./src/vxfw", .{ .iterate = true });
    var iter = cwd.iterate();
    defer cwd.close(io);
    outer: while (try iter.next(io)) |file| {
        if (file.kind != .file) continue;
        for (excludes) |ex| if (std.mem.eql(u8, ex, file.name)) continue :outer;

        const container_name = if (std.mem.findLast(u8, file.name, ".zig")) |idx|
            file.name[0..idx]
        else
            continue;
        const data = try cwd.readFileAllocOptions(
            io,
            file.name,
            testing.allocator,
            .limited(10_000_000),
            .of(u8),
            0x00,
        );
        defer testing.allocator.free(data);
        var ast: std.zig.Ast = try .parse(testing.allocator, data, .{});
        defer ast.deinit(testing.allocator);

        var has_doctest: bool = false;
        var has_refAllDecls: bool = false;
        for (ast.rootDecls()) |root_decl| {
            const decl = ast.nodes.get(@backingInt(root_decl));
            switch (decl.tag) {
                .test_decl => {
                    const test_name = ast.tokenSlice(decl.main_token + 1);
                    if (std.mem.eql(u8, "\"refAllDecls\"", test_name))
                        has_refAllDecls = true
                    else if (std.mem.eql(u8, container_name, test_name))
                        has_doctest = true;
                },
                else => continue,
            }
        }
        if (!has_doctest) {
            std.log.err("file {s} has no doctest", .{file.name});
            return error.TestExpectedDoctest;
        }
        if (!has_refAllDecls) {
            std.log.err("file {s} has no 'refAllDecls' test", .{file.name});
            return error.TestExpectedRefAllDecls;
        }
    }
}

test "Surface: mouseShape returns the innermost declared shape" {
    const Shaped = struct {
        fn draw(_: *anyopaque, _: DrawContext) Allocator.Error!Surface {
            unreachable;
        }

        fn surface(size: Size, shape: ?vaxis.Mouse.Shape, children: []SubSurface) Surface {
            return .{
                .size = size,
                .widget = .{ .userdata = undefined, .drawFn = draw, .mouse_shape = shape },
                .buffer = &.{},
                .children = children,
            };
        }
    };
    const one: Size = .{ .width = 1, .height = 1 };
    var inner = [_]SubSurface{
        .{ .origin = .{ .row = 0, .col = 0 }, .surface = Shaped.surface(one, .pointer, &.{}) },
        .{ .origin = .{ .row = 0, .col = 1 }, .surface = Shaped.surface(one, null, &.{}) },
        // Two siblings at one place: the last one is on top
        .{ .origin = .{ .row = 0, .col = 2 }, .surface = Shaped.surface(one, .pointer, &.{}) },
        .{ .origin = .{ .row = 0, .col = 2 }, .surface = Shaped.surface(one, .default, &.{}) },
    };
    var outer = [_]SubSurface{
        .{ .origin = .{ .row = 1, .col = 1 }, .surface = Shaped.surface(.{ .width = 4, .height = 1 }, .text, &inner) },
    };
    const root = Shaped.surface(.{ .width = 6, .height = 2 }, null, &outer);

    try testing.expectEqual(null, root.mouseShape(.{ .row = 0, .col = 0 }));
    try testing.expectEqual(.pointer, root.mouseShape(.{ .row = 1, .col = 1 }));
    try testing.expectEqual(.text, root.mouseShape(.{ .row = 1, .col = 2 }));
    try testing.expectEqual(.default, root.mouseShape(.{ .row = 1, .col = 3 }));
    try testing.expectEqual(.text, root.mouseShape(.{ .row = 1, .col = 4 }));
}

test "Surface: render draws children in z-index order" {
    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    var vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer writer.deinit();
    defer vx.deinit(testing.allocator, &writer.writer);
    try vx.resize(testing.allocator, &writer.writer, .{ .rows = 1, .cols = 1, .x_pixel = 0, .y_pixel = 0 });

    var top = [_]vaxis.Cell{.{ .char = .{ .grapheme = "a", .width = 1 } }};
    var bottom = [_]vaxis.Cell{.{ .char = .{ .grapheme = "b", .width = 1 } }};
    const size: Size = .{ .width = 1, .height = 1 };
    var children = [_]SubSurface{
        .{
            .origin = .{ .row = 0, .col = 0 },
            .z_index = 1,
            .surface = .{ .size = size, .widget = undefined, .buffer = &top, .children = &.{} },
        },
        .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = .{ .size = size, .widget = undefined, .buffer = &bottom, .children = &.{} },
        },
    };
    const root: Surface = .{ .size = size, .widget = undefined, .buffer = &.{}, .children = &children };
    root.render(vx.window(), .{ .userdata = undefined, .drawFn = undefined });
    try testing.expectEqualStrings("a", vx.window().readCell(0, 0).?.char.grapheme);
}

test "Surface: render clips to the window like writeCell" {
    const graphemes = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l" };
    var cells: [12]vaxis.Cell = undefined;
    for (&cells, graphemes, 0..) |*cell, grapheme, i| cell.* = .{
        .char = .{ .grapheme = grapheme, .width = 1 },
        .style = .{ .fg = .{ .index = @intCast(i) }, .bold = i % 2 == 0 },
        .link = .{ .uri = if (i % 3 == 0) "https://example.com" else "" },
    };
    const surface: Surface = .{
        .size = .{ .width = 4, .height = 3 },
        .widget = undefined,
        .buffer = &cells,
        .children = &.{},
    };
    const winsize: vaxis.Winsize = .{ .rows = 5, .cols = 6, .x_pixel = 0, .y_pixel = 0 };
    var screen: vaxis.Screen = try .init(testing.allocator, winsize);
    defer screen.deinit(testing.allocator);
    var want: vaxis.Screen = try .init(testing.allocator, winsize);
    defer want.deinit(testing.allocator);
    const root: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 6,
        .height = 5,
        .screen = &screen,
    };

    var wins: std.ArrayList(vaxis.Window) = .empty;
    defer wins.deinit(testing.allocator);
    var parent_off: i17 = -3;
    while (parent_off <= 3) : (parent_off += 1) {
        var x_off: i17 = -5;
        while (x_off <= 7) : (x_off += 1) {
            var y_off: i17 = -4;
            while (y_off <= 6) : (y_off += 1) {
                for ([_]?u16{ null, 2 }) |size| {
                    const parent = root.child(.{ .x_off = parent_off, .y_off = -parent_off });
                    try wins.append(
                        testing.allocator,
                        parent.child(.{ .x_off = x_off, .y_off = y_off, .width = size, .height = size }),
                    );
                }
            }
        }
    }
    for ([_]i17{ std.math.minInt(i17), std.math.maxInt(i17) - 8 }) |far| {
        var win = root;
        win.x_off = far;
        win.y_off = far;
        win.parent_x_off = @min(far, 0);
        win.parent_y_off = @min(far, 0);
        try wins.append(testing.allocator, win);
    }

    for (wins.items) |win| {
        screen.clear();
        want.clear();
        surface.render(win, .{ .userdata = undefined, .drawFn = undefined });
        var want_win = win;
        want_win.screen = &want;
        for (cells, 0..) |cell, i| want_win.writeCell(@intCast(i % 4), @intCast(i / 4), cell);
        try testing.expectEqualDeep(want.buf, screen.buf);
    }
}

/// Images and covers to draw over each other in a screen of 6 rows and 8 columns
const Layer = struct {
    row: i17 = 0,
    col: i17 = 0,
    size: Size,
    /// Null for a surface with cells only
    img_id: ?u32 = null,
    transparent: bool = false,
};

const Shown = struct { u32, u16, u16, u16, u16 };

/// The image id, row, column, rows and columns of each visible piece
fn shownImages(arena: Allocator, layers: []const Layer, placeholders: bool) ![]const Shown {
    var screen: vaxis.Screen = try .init(arena, .{ .rows = 6, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    const win: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 8,
        .height = 6,
        .screen = &screen,
    };
    const widget: Widget = .{ .userdata = undefined, .drawFn = undefined };
    const children = try arena.alloc(SubSurface, layers.len);
    for (children, layers) |*child, layer| {
        var surface: Surface = try .init(arena, widget, layer.size);
        if (layer.img_id) |id| {
            var entry = vaxis.Image.init(id, 80, 120).entry(0, 0, layer.size.width, layer.size.height);
            entry.placeholder = placeholders;
            try surface.addImage(arena, entry);
        }
        if (layer.transparent) {
            for (surface.buffer) |*cell| cell.transparent = true;
            surface.transparent = true;
        }
        child.* = .{ .origin = .{ .row = layer.row, .col = layer.col }, .surface = surface };
    }
    const root: Surface = .{
        .size = .{ .width = 8, .height = 6 },
        .widget = widget,
        .buffer = &.{},
        .children = children,
    };
    root.render(win, widget);
    const frame = try screen.images.frame(screen.buf, screen.width, false);
    var list: std.ArrayList(Shown) = .empty;
    for (frame.pieces) |p| try list.append(arena, .{ p.img_id, p.row, p.col, p.rows, p.cols });
    for (frame.placeholders, 0..) |index, cell| {
        if (index == 0) continue;
        const id = screen.images.entries.items[index - 1].img_id;
        try list.append(arena, .{ id, @intCast(cell / 8), @intCast(cell % 8), 1, 1 });
    }
    return list.items;
}

test "Surface: render clips images to the window and the surfaces above" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const size: Size = .{ .width = 4, .height = 4 };
    const cases = [_]struct { layers: []const Layer, want: []const Shown }{
        .{ .layers = &.{.{ .size = size, .img_id = 1 }}, .want = &.{.{ 1, 0, 0, 4, 4 }} },
        .{ .layers = &.{.{ .row = -1, .col = -2, .size = size, .img_id = 1 }}, .want = &.{.{ 1, 0, 0, 3, 2 }} },
        .{ .layers = &.{.{ .row = 4, .col = 6, .size = size, .img_id = 1 }}, .want = &.{.{ 1, 4, 6, 2, 2 }} },
        .{ .layers = &.{.{ .row = -4, .size = size, .img_id = 1 }}, .want = &.{} },
        .{
            .layers = &.{
                .{ .size = size, .img_id = 1 },
                .{ .row = 3, .size = .{ .width = 8, .height = 2 } },
            },
            .want = &.{.{ 1, 0, 0, 3, 4 }},
        },
        .{
            .layers = &.{
                .{ .size = size, .img_id = 1 },
                .{ .row = 1, .col = 1, .size = .{ .width = 2, .height = 1 } },
            },
            .want = &.{ .{ 1, 0, 0, 1, 4 }, .{ 1, 1, 0, 1, 1 }, .{ 1, 1, 3, 1, 1 }, .{ 1, 2, 0, 2, 4 } },
        },
        .{ .layers = &.{ .{ .size = size, .img_id = 1 }, .{ .size = size } }, .want = &.{} },
    };
    for (cases) |case| try testing.expectEqualDeep(case.want, try shownImages(arena.allocator(), case.layers, false));
}

test "Surface: transparent cells keep the images below them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const size: Size = .{ .width = 2, .height = 1 };
    for ([_]bool{ false, true }) |transparent| {
        const layers = [_]Layer{
            .{ .size = size, .img_id = 1 },
            .{ .size = .{ .width = 1, .height = 1 }, .img_id = 2, .transparent = transparent },
        };
        const want: []const Shown = if (transparent)
            &.{ .{ 1, 0, 0, 1, 2 }, .{ 2, 0, 0, 1, 1 } }
        else
            &.{ .{ 1, 0, 1, 1, 1 }, .{ 2, 0, 0, 1, 1 } };
        try testing.expectEqualDeep(want, try shownImages(arena.allocator(), &layers, false));

        // Only one image can use placeholders in a cell
        const top: []const Shown = &.{ .{ 2, 0, 0, 1, 1 }, .{ 1, 0, 1, 1, 1 } };
        try testing.expectEqualDeep(top, try shownImages(arena.allocator(), &layers, true));
    }
}

test "Surface: transparent cells keep the text below them" {
    var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 1, .cols = 2, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    screen.buf[0].char.grapheme = "a";
    screen.buf[1].char.grapheme = "b";
    var cells = [_]vaxis.Cell{ .{ .transparent = true }, .{ .char = .{ .grapheme = "c" } } };
    const surface: Surface = .{
        .size = .{ .width = 2, .height = 1 },
        .widget = undefined,
        .buffer = &cells,
        .transparent = true,
        .children = &.{},
    };
    surface.render(.{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 2,
        .height = 1,
        .screen = &screen,
    }, .{ .userdata = undefined, .drawFn = undefined });
    try testing.expectEqualStrings("a", screen.buf[0].char.grapheme);
    try testing.expectEqualStrings("c", screen.buf[1].char.grapheme);
}

test "Surface: a wide character in the last column hides the image next to it" {
    var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 1, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    try screen.addImage(vaxis.Image.init(1, 40, 20).entry(0, 0, 4, 1));
    var cells = [_]vaxis.Cell{.{ .char = .{ .grapheme = "界", .width = 2 } }};
    const surface: Surface = .{
        .size = .{ .width = 1, .height = 1 },
        .widget = undefined,
        .buffer = &cells,
        .children = &.{},
    };
    surface.render(.{
        .x_off = 1,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 1,
        .height = 1,
        .screen = &screen,
    }, .{ .userdata = undefined, .drawFn = undefined });
    const pieces = (try screen.images.frame(screen.buf, 4, false)).pieces;
    try testing.expectEqual(2, pieces.len);
    try testing.expectEqual(3, pieces[1].col);
}

test "Surface: takeImages leaves out the parts below text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const size: Size = .{ .width = 4, .height = 1 };
    const widget: Widget = .{ .userdata = undefined, .drawFn = undefined };
    const ctx: DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{},
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var surface: Surface = try .init(ctx.arena, widget, size);
    var from: vaxis.Screen = undefined;
    const win = surface.window(ctx, &from);
    try win.addImage(vaxis.Image.init(1, 40, 20).entry(0, 0, 4, 1));
    win.writeCell(1, 0, .{ .char = .{ .grapheme = "x" } });
    try surface.takeImages(ctx.arena, &from);

    var screen: vaxis.Screen = try .init(ctx.arena, .{ .rows = 1, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    surface.render(.{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 4,
        .height = 1,
        .screen = &screen,
    }, widget);
    const pieces = (try screen.images.frame(screen.buf, screen.width, false)).pieces;
    try testing.expectEqual(2, pieces.len);
    for (pieces, [_][2]u16{ .{ 0, 1 }, .{ 2, 2 } }) |piece, want|
        try testing.expectEqual(want, [_]u16{ piece.col, piece.cols });
}

test "Surface: takeImages adds the images drawn in its window" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ctx: DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{}, .now = .zero, .cell_size = .{} };
    var surface: Surface = try .init(ctx.arena, undefined, .{ .width = 4, .height = 2 });
    var screen: vaxis.Screen = undefined;
    const win = surface.window(ctx, &screen);
    try vaxis.Image.init(3, 20, 20).draw(win.child(.{ .x_off = 1 }), .{ .size = .{ .rows = 1, .cols = 2 } });
    try surface.takeImages(ctx.arena, &screen);
    try testing.expectEqual(3, surface.imageAt(1, 0).?.img_id);
}

test "Surface: secondary cursors in screen coordinates" {
    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    var vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer writer.deinit();
    defer vx.deinit(testing.allocator, &writer.writer);
    try vx.resize(testing.allocator, &writer.writer, .{ .rows = 4, .cols = 4, .x_pixel = 0, .y_pixel = 0 });

    const cursors = [_]vaxis.Screen.SecondaryCursor{
        .{ .row = 0, .col = 1, .shape = .beam },
        .{ .row = 2, .col = 0 },
    };
    var children = [_]SubSurface{.{
        .origin = .{ .row = 1, .col = 2 },
        .surface = .{
            .size = .{ .width = 2, .height = 2 },
            .widget = undefined,
            .buffer = &.{},
            .children = &.{},
            .secondary_cursors = &cursors,
        },
    }};
    const root: Surface = .{
        .size = .{ .width = 4, .height = 4 },
        .widget = undefined,
        .buffer = &.{},
        .children = &children,
    };
    try root.renderSecondaryCursors(testing.allocator, vx.window());
    try testing.expectEqualSlices(
        vaxis.Screen.SecondaryCursor,
        &.{.{ .row = 1, .col = 3, .shape = .beam }},
        vx.screen.cursor_secondary.items,
    );

    vx.screen.cursor_secondary.clearRetainingCapacity();
    children[0].surface.opacity = 0;
    try root.renderSecondaryCursors(testing.allocator, vx.window());
    try testing.expectEqual(0, vx.screen.cursor_secondary.items.len);
}

test "EventContext: commands with an implicit redraw" {
    var ctx: EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty, .redraw = false };
    defer ctx.cmds.deinit(testing.allocator);
    try ctx.addCmd(.{ .set_mouse_shape = .pointer });
    try testing.expect(ctx.redraw);

    ctx.redraw = false;
    try ctx.addCmd(.queue_refresh);
    try testing.expect(ctx.redraw);

    ctx.redraw = false;
    try ctx.addCmd(.{ .query_color = .fg });
    try testing.expect(!ctx.redraw);
}

test "EventContext: copy commands own their content" {
    var ctx: EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    var data = "md".*;
    try ctx.copyItems(&.{
        .{ .mime = "text/html", .data = "<b>md</b>" },
        .{ .mime = "text/markdown", .data = &data, .aliases = &.{"text/plain"} },
    });
    try ctx.copyToClipboard("plain");
    defer for (ctx.cmds.items) |cmd| freeClipboardCopy(testing.allocator, cmd.copy_to_clipboard);
    data[0] = 'x';

    const items = ctx.cmds.items[0].copy_to_clipboard.mime.items;
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("text/markdown", items[1].mime);
    try testing.expectEqualStrings("md", items[1].data);
    try testing.expectEqualStrings("text/plain", items[1].aliases[0]);

    try testing.expectEqualStrings("plain", ctx.cmds.items[1].copy_to_clipboard.text);

    // A failed allocation frees what was copied so far.
    const Copy = struct {
        fn run(alloc: Allocator) !void {
            var c: EventContext = .{ .io = testing.io, .alloc = alloc, .cmds = .empty };
            defer c.cmds.deinit(alloc);
            defer for (c.cmds.items) |cmd| freeClipboardCopy(alloc, cmd.copy_to_clipboard);
            try c.copyToClipboard("text");
            try c.copyItems(&.{
                .{ .mime = "text/html", .data = "<b>md</b>" },
                .{ .mime = "text/markdown", .data = "md", .aliases = &.{ "text/plain", "text/x-markdown" } },
            });
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Copy.run, .{});
}

test "EventContext: clipboard requests own their content" {
    var ctx: EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);
    defer for (ctx.cmds.items) |cmd| freeClipboardRequest(testing.allocator, cmd.request_clipboard);
    var types = "text/html".*;
    try ctx.requestClipboard(.text);
    try ctx.requestClipboard(.{ .mime = .{ .types = &types, .location = .primary, .password = "secret" } });
    types[0] = 'x';

    try testing.expectEqual(.text, ctx.cmds.items[0].request_clipboard);
    const request = ctx.cmds.items[1].request_clipboard.mime;
    try testing.expectEqualStrings("text/html", request.types);
    try testing.expectEqual(.primary, request.location);
    try testing.expectEqualStrings("secret", request.password.?);

    const Request = struct {
        fn run(alloc: Allocator) !void {
            var c: EventContext = .{ .io = testing.io, .alloc = alloc, .cmds = .empty };
            defer c.cmds.deinit(alloc);
            defer for (c.cmds.items) |cmd| freeClipboardRequest(alloc, cmd.request_clipboard);
            try c.requestClipboard(.{ .mime = .{ .types = "text/html", .password = "secret" } });
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Request.run, .{});
}

test "Surface: buffer over 65535 cells" {
    const surf: Surface = try .init(testing.allocator, undefined, .{ .width = 2, .height = 40000 });
    defer testing.allocator.free(surf.buffer);
    try testing.expectEqual(80000, surf.buffer.len);

    const cell: vaxis.Cell = .{ .char = .{ .grapheme = "x", .width = 1 } };
    surf.writeCell(1, 39999, cell);
    try testing.expectEqualStrings("x", surf.readCell(1, 39999).char.grapheme);
    try testing.expectEqual(79998, surf.trimHeight(39999).buffer.len);
}

test "DrawContext keeps the terminal width method under child constraints" {
    const ctx: DrawContext = .{ .arena = testing.allocator, .min = .{}, .max = .{}, .now = .zero, .cell_size = .{} };
    const previous = ctx.widthMethod();
    defer DrawContext.init(previous);
    for (std.enums.values(vaxis.gwidth.Method)) |method| {
        DrawContext.init(method);
        const child = ctx.withConstraints(.{}, .{ .width = 10 });
        try testing.expectEqual(method, child.widthMethod());
        try testing.expectEqual(
            @as(usize, vaxis.gwidth.gwidth("👩‍🚀", method)),
            child.stringWidth("👩‍🚀"),
        );
    }
}

test "Surface: nextRedraw finds the earliest visible change" {
    const text: Text = .{ .text = "" };
    const Case = struct {
        origin: RelativePoint,
        size: Size = .{ .width = 2, .height = 1 },
        want: ?u32,
    };
    for ([_]Case{
        .{ .origin = .{ .col = 0, .row = 0 }, .want = 10 },
        .{ .origin = .{ .col = -1, .row = 0 }, .want = 10 },
        .{ .origin = .{ .col = 3, .row = 1 }, .want = 10 },
        .{ .origin = .{ .col = 1, .row = 1 }, .size = .{}, .want = 10 },
        .{ .origin = .{ .col = -2, .row = 0 }, .want = 50 },
        .{ .origin = .{ .col = 4, .row = 0 }, .want = 50 },
        .{ .origin = .{ .col = 0, .row = -1 }, .want = 50 },
        .{ .origin = .{ .col = 0, .row = 2 }, .want = 50 },
        .{ .origin = .{ .col = 0, .row = 3 }, .want = 50 },
    }) |case| {
        var leaf: Surface = .empty(text.widget());
        leaf.size = case.size;
        leaf.redraw_after_ms = 10;
        var inner = [_]SubSurface{.{ .origin = case.origin, .surface = leaf }};
        var middle: Surface = .empty(text.widget());
        middle.size = .{ .width = 4, .height = 4 };
        middle.children = &inner;
        var outer = [_]SubSurface{.{ .origin = .{ .col = 0, .row = 0 }, .surface = middle }};
        var root: Surface = .empty(text.widget());
        root.size = .{ .width = 4, .height = 2 };
        root.children = &outer;
        try testing.expectEqual(if (case.want == 10) @as(?u32, 10) else null, root.nextRedraw());
        root.redraw_after_ms = 50;
        try testing.expectEqual(case.want, root.nextRedraw());
    }
}

test "Surface: opacity blends cells with the cells below" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text: Text = .{ .text = "" };
    const palette: vaxis.Palette = .{ .fg = .{ 200, 200, 200 }, .bg = .{ 0, 0, 0 } };
    const Color = vaxis.Color;
    const rgb = struct {
        fn rgb(r: u8, g: u8, b: u8) Color {
            return .{ .rgb = .{ r, g, b } };
        }

        fn cell(grapheme: []const u8, style: vaxis.Style) vaxis.Cell {
            return .{ .char = .{ .grapheme = grapheme }, .style = style };
        }
    };
    const below = comptime rgb.cell("b", .{ .fg = rgb.rgb(100, 0, 0), .bg = rgb.rgb(0, 100, 0), .bold = true });
    const blank_blue = rgb.cell(" ", .{ .bg = rgb.rgb(0, 0, 200) });
    const unknown = rgb.cell("t", .{ .fg = .{ .index = 1 } });
    const Case = struct {
        top: vaxis.Cell,
        below: vaxis.Cell = below,
        opacity: f32 = 0.5,
        palette: vaxis.Palette = palette,
        want: vaxis.Cell,
    };
    for ([_]Case{
        .{
            .top = rgb.cell("t", .{ .fg = rgb.rgb(200, 0, 0), .bg = rgb.rgb(0, 0, 200) }),
            .want = rgb.cell("t", .{ .fg = rgb.rgb(100, 50, 0), .bg = rgb.rgb(0, 50, 100) }),
        },
        .{
            .top = blank_blue,
            .want = rgb.cell("b", .{ .fg = rgb.rgb(50, 0, 100), .bg = rgb.rgb(0, 50, 100), .bold = true }),
        },
        .{
            .top = rgb.cell("t", .{ .reverse = true }),
            .below = .{},
            .want = rgb.cell("t", .{ .fg = rgb.rgb(0, 0, 0), .bg = rgb.rgb(100, 100, 100) }),
        },
        .{ .top = .{}, .below = .{}, .want = .{} },
        .{
            .top = rgb.cell(" ", .{ .ul_style = .single }),
            .below = .{},
            .want = rgb.cell(" ", .{ .ul_style = .single, .fg = rgb.rgb(100, 100, 100) }),
        },
        .{ .top = .{ .transparent = true }, .want = below },
        .{ .top = unknown, .want = unknown },
        .{ .top = blank_blue, .palette = .{}, .want = blank_blue },
        .{ .top = blank_blue, .opacity = 0, .want = below },
        .{ .top = blank_blue, .opacity = 1, .want = blank_blue },
        .{ .top = blank_blue, .opacity = 2, .want = blank_blue },
    }) |case| {
        var screen: vaxis.Screen = try .init(testing.allocator, .{ .cols = 1, .rows = 1, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        screen.palette = case.palette;
        const win: vaxis.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = 1,
            .height = 1,
            .screen = &screen,
        };
        var child: Surface = try .init(arena.allocator(), text.widget(), .{ .width = 1, .height = 1 });
        child.buffer[0] = case.top;
        child.transparent = case.top.transparent;
        for ([_]bool{ false, true }) |nested| {
            screen.writeCell(0, 0, case.below);
            var children = [_]SubSurface{.{ .origin = .{ .row = 0, .col = 0 }, .surface = child }};
            var root: Surface = child;
            if (nested) {
                root.buffer = &.{};
                root.children = &children;
            }
            root.opacity = case.opacity;
            root.render(win, text.widget());
            try testing.expectEqualDeep(case.want, screen.readCell(0, 0).?);
        }
    }
}

test "Surface: opacity keeps wide characters below whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text: Text = .{ .text = "" };
    // The surface over "世", and whether the character still shows
    for ([_]struct { []const u8, bool }{ .{ "  ", true }, .{ " ", false }, .{ " x", false } }) |case| {
        const over, const shows = case;
        var screen: vaxis.Screen = try .init(testing.allocator, .{ .cols = 3, .rows = 1, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        screen.palette = .{ .fg = .{ 200, 200, 200 }, .bg = .{ 0, 0, 0 } };
        screen.writeCell(0, 0, .{ .char = .{ .grapheme = "世", .width = 2 } });
        const size: Size = .{ .width = @intCast(over.len), .height = 1 };
        var surface: Surface = try .init(arena.allocator(), text.widget(), size);
        for (surface.buffer, 0..) |*cell, i| cell.* = .{ .char = .{ .grapheme = over[i..][0..1] } };
        surface.opacity = 0.5;
        surface.render(.{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = 3,
            .height = 1,
            .screen = &screen,
        }, text.widget());
        try testing.expectEqualStrings(if (shows) "世" else " ", screen.readCell(0, 0).?.char.grapheme);
    }
}

test "Surface: a surface with no opacity takes no mouse events and causes no redraws below it" {
    var userdata: u8 = 0;
    const handler: Widget = .{ .userdata = &userdata, .eventHandler = struct {
        fn handle(_: *anyopaque, _: *EventContext, _: Event) anyerror!void {}
    }.handle, .drawFn = undefined, .mouse_shape = .pointer };
    var leaf: Surface = .empty(handler);
    leaf.size = .{ .width = 1, .height = 1 };
    leaf.redraw_after_ms = 10;
    var inner = [_]SubSurface{.{ .origin = .{ .row = 0, .col = 0 }, .surface = leaf }};
    var faded = leaf;
    faded.children = &inner;
    faded.redraw_after_ms = 40;
    var outer = [_]SubSurface{.{ .origin = .{ .row = 0, .col = 0 }, .surface = faded }};
    var root: Surface = .empty(.{ .userdata = &userdata, .drawFn = undefined });
    root.size = leaf.size;
    root.children = &outer;
    var list: std.ArrayList(HitResult) = .empty;
    defer list.deinit(testing.allocator);
    for ([_]struct { f32, usize, ?vaxis.Mouse.Shape, ?u32 }{
        .{ 0, 0, null, 40 },
        .{ 0.1, 2, .pointer, 10 },
    }) |case| {
        const opacity, const hits, const shape, const delay = case;
        outer[0].surface.opacity = opacity;
        list.clearRetainingCapacity();
        try root.hitTest(testing.allocator, &list, .{ .row = 0, .col = 0 });
        try testing.expectEqual(hits, list.items.len);
        try testing.expectEqual(shape, root.mouseShape(.{ .row = 0, .col = 0 }));
        try testing.expectEqual(delay, root.nextRedraw());
    }

    list.clearRetainingCapacity();
    outer[0].surface.opacity = 0;
    try outer[0].surface.hitTest(testing.allocator, &list, .{ .row = 0, .col = 0 });
    try testing.expectEqual(0, list.items.len);
    try testing.expectEqual(null, outer[0].surface.mouseShape(.{ .row = 0, .col = 0 }));
}
