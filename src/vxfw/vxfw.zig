const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const vaxis = @import("../main.zig");
const StackedImages = @import("../StackedImages.zig");

pub const App = @import("App.zig");
pub const MouseHandler = @import("MouseHandler.zig");

// Widgets
pub const Border = @import("Border.zig");
pub const Button = @import("Button.zig");
pub const Center = @import("Center.zig");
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
    app: UserEvent, // A custom event from the app
    tick, // An event from a Tick command
    init, // sent when the application starts
    mouse_leave, // The mouse has left the widget
    mouse_enter, // The mouse has entered the widget
    clipboard_write: vaxis.clipboard.WriteStatus, // the terminal's reply to a clipboard write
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
    /// Callback the event with a tick event at the specified deadlline
    tick: Tick,
    /// Change the mouse shape. This also has an implicit redraw. `Widget.mouse_shape` takes
    /// precedence, unless the handler also consumes a mouse event, as during a drag
    set_mouse_shape: vaxis.Mouse.Shape,
    /// Request that this widget receives focus
    request_focus: Widget,

    /// Copy to the host clipboard with Vaxis.copyToSystemClipboard. App frees
    /// the content with freeClipboardCopy, so build it with copyToClipboard
    /// or copyItems.
    copy_to_clipboard: vaxis.clipboard.Copy,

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

    /// Set window title.
    /// title is duplicated using self.alloc.
    /// Caller retains ownership of their copy of title.
    pub fn setTitle(self: *EventContext, title: []const u8) Allocator.Error!void {
        try self.addCmd(.{ .set_title = try self.alloc.dupe(u8, title) });
    }

    pub fn queueRefresh(self: *EventContext) Allocator.Error!void {
        try self.addCmd(.queue_refresh);
    }

    /// Send a system notification. This function dupes title and body using it's own allocator.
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
    // Allocator backed by an arena. Widgets do not need to free their own resources, they will be
    // freed after rendering
    arena: Allocator,
    // Constraints
    min: Size,
    max: MaxSize,

    // Size of a single cell, in pixels
    cell_size: Size,

    // Draw images with Unicode placeholders
    image_placeholders: bool = false,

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

    children: []SubSurface,

    pub fn empty(widget: Widget) Surface {
        return .{
            .size = .{},
            .widget = widget,
            .buffer = &.{},
            .children = &.{},
        };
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
    /// yields an empty window. Cursor changes stay on the scratch screen.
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

    /// Copies all cells from Surface to Window. Image placements one row high, such as the slices
    /// from `Image`, are clipped to the window and to the surfaces above them. Without a clip region,
    /// a partly hidden placement is resized if its scale is `.fill`, and otherwise not drawn. Taller
    /// placements are not drawn if a surface above covers any part of them, unless their z-index puts
    /// them beneath text. They need a size in rows and columns, or they can draw over that surface.
    /// An image with a z-index above 0 and a size in rows and columns is drawn on top of images with a
    /// lower z-index that are one row high or use placeholders. The cells with both keep showing the
    /// lower one. Inside tmux, it replaces the lower image.
    pub fn render(self: Surface, win: vaxis.Window, focused: Widget) void {
        var images: ImageRows = .{};
        self.renderClipped(win, focused, &images);
    }

    const RowSet = std.bit_set.Static(256);

    /// The screen rows with images drawn so far. Rows wrap at the capacity of RowSet, so a set bit
    /// means that the row may have images.
    const ImageRows = struct {
        slices: RowSet = .empty,
        any: RowSet = .empty,
        /// Rows where an image taller than one row starts
        tall: RowSet = .empty,
        /// The size of the largest tall image in each direction
        tall_size: Size = .{},

        fn anyIn(self: *const ImageRows, start: usize, end: usize) bool {
            for (start..end) |row| if (self.any.isSet(row % RowSet.bit_length)) return true;
            return false;
        }
    };

    fn renderClipped(self: Surface, win: vaxis.Window, focused: Widget, images: *ImageRows) void {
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
                if (first_row < end_row and images.tall_size.height > 0) {
                    const top: usize = @intCast(first_row + y_off);
                    hideTallImages(screen, images, top, @intCast(end_row + y_off), @intCast(first_col + x_off), cols);
                }
                var stacks = false;
                if (first_row < end_row) {
                    const area: StackedImages.Area = .{
                        .row = @intCast(first_row + y_off),
                        .col = @intCast(first_col + x_off),
                        .rows = @intCast(end_row - first_row),
                        .cols = cols,
                    };
                    screen.stacked.remove(area);
                    if (!screen.image_placeholders and images.anyIn(area.row, area.row + area.rows))
                        stacks = self.stackImages(screen, area, @intCast(first_row), @intCast(first_col));
                }
                var row = first_row;
                while (row < end_row) : (row += 1) {
                    const from = self.buffer[@as(usize, @intCast(row)) * self.size.width ..][0..self.size.width];
                    const to_row: usize = @intCast(row + y_off);
                    const to = screen.buf[to_row * screen.width ..][0..screen.width];
                    const from_col: usize = @intCast(first_col);
                    const to_col: usize = @intCast(first_col + x_off);
                    const visible = from[from_col..][0..cols];
                    if (stacks)
                        copyCellsUnder(screen, to_row, to_col, visible, from[0..from_col], images)
                    else
                        copyCells(to, to_row, to_col, visible, from[0..from_col], images);
                }
            }
        }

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
            child.surface.renderClipped(child.window(win), focused, images);
    }

    /// Copies `from` to a row of the screen. `hidden` holds the cells left of `from`.
    fn copyCells(
        to: []vaxis.Cell,
        row: usize,
        col: usize,
        from: []const vaxis.Cell,
        hidden: []const vaxis.Cell,
        images: *ImageRows,
    ) void {
        if (from.len == 0) return;
        const image_row = row % RowSet.bit_length;
        if (images.slices.isSet(image_row)) {
            // A wide character in the last column also covers the next one
            const overflow = from[from.len - 1].char.width -| 1;
            coverSlices(to, col, @min(col + from.len + overflow, to.len));
        }
        @memcpy(to[col..][0..from.len], from);
        const found = clipSlices(to[col..][0..from.len], hidden);
        if (found.any) images.any.set(image_row);
        if (found.slices) images.slices.set(image_row);
        if (found.tall.height > 0) {
            images.tall.set(image_row);
            images.tall_size.width = @max(images.tall_size.width, found.tall.width);
            images.tall_size.height = @max(images.tall_size.height, found.tall.height);
        }
    }

    /// Adds the surface's images over an image with a lower z-index to the screen's stacked images.
    /// Returns whether it added any.
    /// The surface's cell at `first_row` and `first_col` is the first one in `area` of the screen.
    fn stackImages(
        self: Surface,
        screen: *vaxis.Screen,
        area: StackedImages.Area,
        first_row: usize,
        first_col: usize,
    ) bool {
        var added = false;
        const visible: StackedImages.Area = .{
            .row = first_row,
            .col = first_col,
            .rows = area.rows,
            .cols = area.cols,
        };
        for (0..first_row + area.rows) |row| {
            const cells = self.buffer[row * self.size.width ..][0 .. first_col + area.cols];
            for (cells, 0..) |cell, col| {
                const placement = cell.image orelse continue;
                const z = zIndex(placement);
                const size = placement.options.size orelse continue;
                if (z <= 0) continue;
                const all: StackedImages.Area = .{
                    .row = row,
                    .col = col,
                    .rows = size.rows orelse continue,
                    .cols = size.cols orelse continue,
                };
                const part = all.overlap(visible) orelse continue;
                const to_row = area.row + part.row - first_row;
                const to_col = area.col + part.col - first_col;
                const below = rows: for (to_row..to_row + part.rows) |r| {
                    const to = screen.buf[r * screen.width ..][0..screen.width];
                    for (to_col..to_col + part.cols) |c| {
                        if (showsImageBelow(to, c, z)) break :rows true;
                    }
                } else false;
                if (!below) continue;
                const shown = placement.crop(part.row - row, part.col - col, part.rows, part.cols) orelse continue;
                if (screen.stacked.add(to_row, to_col, shown)) added = true;
            }
        }
        return added;
    }

    /// Copies `from` like copyCells, but keeps the cells that show an image under a stacked one.
    /// `from` must be from the surface with the stacked images over those cells.
    fn copyCellsUnder(
        screen: *vaxis.Screen,
        row: usize,
        col: usize,
        from: []const vaxis.Cell,
        hidden: []const vaxis.Cell,
        images: *ImageRows,
    ) void {
        const to = screen.buf[row * screen.width ..][0..screen.width];
        var start: usize = 0;
        for (0..from.len + 1) |i| {
            if (i < from.len and !isUnderStacked(screen, to, row, col + i)) continue;
            copyCells(to, row, col + start, from[start..i], if (start == 0) hidden else &.{}, images);
            start = i + 1;
        }
        for (screen.stacked.items()) |entry| {
            if (entry.row != row or entry.col < col or entry.col >= col + from.len) continue;
            const image = to[entry.col].image orelse continue;
            const same = image.img_id == entry.placement.img_id and zIndex(image) == zIndex(entry.placement);
            if (same) to[entry.col].image = null;
        }
    }

    /// Whether a cell shows an image with a stacked image over it
    fn isUnderStacked(screen: *const vaxis.Screen, cells: []const vaxis.Cell, row: usize, col: usize) bool {
        for (screen.stacked.items()) |entry| {
            const area = entry.area();
            if (row < area.row or row >= area.row + area.rows) continue;
            if (col < area.col or col >= area.col + area.cols) continue;
            if (showsImageBelow(cells, col, zIndex(entry.placement))) return true;
        }
        return false;
    }

    /// Whether a cell in a row of the screen shows an image with a z-index below `z`
    fn showsImageBelow(row: []const vaxis.Cell, col: usize, z: i32) bool {
        if (row[col].image) |placement| return zIndex(placement) < z;
        for (row[0..col], 0..) |cell, start| {
            const placement = cell.image orelse continue;
            const cols = sliceCols(placement) orelse continue;
            if (start + cols > col and zIndex(placement) < z) return true;
        }
        return false;
    }

    /// Placeholder cells ignore the z-index.
    fn zIndex(placement: vaxis.Image.Placement) i32 {
        if (placement.placeholder != null) return 0;
        return placement.options.z_index orelse 0;
    }

    /// Clips the slices in a row of the screen that is about to be covered from `start` to `end`
    fn coverSlices(row: []vaxis.Cell, start: usize, end: usize) void {
        const end_free = end < row.len and row[end].image == null;
        for (row[0..end], 0..) |*cell, col| {
            const placement = cell.image orelse continue;
            const cols = sliceCols(placement) orelse continue;
            if (col + cols > end and end_free)
                row[end].image = placement.columns(end - col, cols);
            if (col < start and col + cols > start) cell.image = placement.columns(0, start - col);
        }
    }

    /// Hides the images taller than one row that are about to be covered
    fn hideTallImages(
        screen: *vaxis.Screen,
        images: *const ImageRows,
        top: usize,
        bottom: usize,
        left: usize,
        cols: usize,
    ) void {
        for (top -| (images.tall_size.height - 1)..bottom) |row| {
            if (!images.tall.isSet(row % RowSet.bit_length)) continue;
            const cells = screen.buf[row * screen.width ..][0 .. left + cols];
            for (cells[left -| (images.tall_size.width - 1)..], left -| (images.tall_size.width - 1)..) |*cell, col| {
                const size = tallSize(cell.image orelse continue) orelse continue;
                if (row + size.height > top and col + size.width > left) cell.image = null;
            }
        }
    }

    /// Clips the slices in `visible` to its width. `hidden` holds the cells left of it. Returns
    /// whether `visible` has images and slices, and the size of its largest image taller than one row.
    fn clipSlices(visible: []vaxis.Cell, hidden: []const vaxis.Cell) struct { any: bool, slices: bool, tall: Size } {
        const first_free = visible[0].image == null;
        for (hidden, 0..) |*cell, col| {
            const placement = cell.image orelse continue;
            const cols = sliceCols(placement) orelse continue;
            if (col + cols > hidden.len and first_free)
                visible[0].image = placement.columns(hidden.len - col, cols);
        }
        var any = false;
        var slices = false;
        var tall: Size = .{};
        for (visible, 0..) |*cell, col| {
            const placement = cell.image orelse continue;
            any = true;
            if (tallSize(placement)) |size| {
                tall.width = @max(tall.width, size.width);
                tall.height = @max(tall.height, size.height);
            }
            const cols = sliceCols(placement) orelse continue;
            slices = true;
            if (col + cols > visible.len) cell.image = placement.columns(0, visible.len - col);
        }
        return .{ .any = any, .slices = slices, .tall = tall };
    }

    /// The size of a placement taller than one row and not beneath text, or null for others
    fn tallSize(placement: vaxis.Image.Placement) ?Size {
        const size = placement.options.size orelse return null;
        const rows = size.rows orelse return null;
        if (placement.placeholder != null or rows <= 1 or (placement.options.z_index orelse 0) < 0) return null;
        return .{ .width = @max(1, size.cols orelse 1), .height = rows };
    }

    /// The width of a placement one row high, or null for others
    fn sliceCols(placement: vaxis.Image.Placement) ?u16 {
        const size = placement.options.size orelse return null;
        if (placement.placeholder != null or size.rows != 1) return null;
        return size.cols;
    }

    /// Adds the secondary cursors of this surface and its children to the window's screen.
    /// `alloc` must be the allocator passed to `Vaxis.resize`.
    pub fn renderSecondaryCursors(self: Surface, alloc: Allocator, win: vaxis.Window) Allocator.Error!void {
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
                .cell_size = .{ .width = 10, .height = 20 },
            });
        }
        for ([_]Widget{ text.widget(), rich.widget(), sized.widget(), framed.widget(), image.widget() }) |widget| {
            try widget.expectMeasureMatchesDraw(.{
                .arena = arena.allocator(),
                .min = .{ .width = 2, .height = 2 },
                .max = .{ .width = width, .height = null },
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

    const ctx: DrawContext = .{ .arena = testing.allocator, .min = .{}, .max = .{}, .cell_size = .{} };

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

const ImageSlice = struct { u16, u16, u16, u16 };

/// The column, width, first pixel and pixel width of each image slice in a row
fn imageSlices(arena: Allocator, screen: vaxis.Screen, row: u16) ![]const ImageSlice {
    var list: std.ArrayList(ImageSlice) = .empty;
    for (screen.buf[@as(usize, row) * screen.width ..][0..screen.width], 0..) |cell, col| {
        const placement = cell.image orelse continue;
        const clip = placement.options.clip_region.?;
        try testing.expectEqual(18, clip.height.?);
        try list.append(arena, .{ @intCast(col), placement.options.size.?.cols.?, clip.x.?, clip.width.? });
    }
    return list.items;
}

test "Surface: render clips image slices" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const image: Image = .{ .image = .init(4, 100, 18) };
    const ctx: DrawContext = .{ .arena = arena, .min = .{}, .max = .{}, .cell_size = .{ .width = 10, .height = 20 } };
    const picture = try image.widget().draw(ctx);
    try testing.expectEqual(Size{ .width = 10, .height = 1 }, picture.size);

    const Child = struct { i17, u16 };
    const cases = [_]struct { col: i17 = 0, width: u16 = 20, covers: []const Child = &.{}, want: []const ImageSlice }{
        .{ .want = &.{.{ 0, 10, 0, 100 }} },
        .{ .col = -3, .want = &.{.{ 0, 7, 30, 70 }} },
        .{ .col = 15, .want = &.{.{ 15, 5, 0, 50 }} },
        .{ .col = -3, .width = 4, .want = &.{.{ 0, 4, 30, 40 }} },
        .{ .col = -10, .want = &.{} },
        .{ .covers = &.{.{ 0, 4 }}, .want = &.{.{ 4, 6, 40, 60 }} },
        .{ .covers = &.{.{ 7, 5 }}, .want = &.{.{ 0, 7, 0, 70 }} },
        .{ .covers = &.{.{ 3, 2 }}, .want = &.{ .{ 0, 3, 0, 30 }, .{ 5, 5, 50, 50 } } },
        .{ .covers = &.{ .{ 3, 2 }, .{ 6, 1 } }, .want = &.{ .{ 0, 3, 0, 30 }, .{ 5, 1, 50, 10 }, .{ 7, 3, 70, 30 } } },
        .{ .covers = &.{.{ 0, 10 }}, .want = &.{} },
        .{ .covers = &.{.{ 10, 4 }}, .want = &.{.{ 0, 10, 0, 100 }} },
    };
    for (cases) |case| {
        var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 1, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        const root: vaxis.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = case.width,
            .height = 1,
            .screen = &screen,
        };
        var children: std.ArrayList(SubSurface) = .empty;
        try children.append(arena, .{ .origin = .{ .row = 0, .col = case.col }, .surface = picture });
        for (case.covers) |cover| try children.append(arena, .{
            .origin = .{ .row = 0, .col = cover[0] },
            .surface = try .init(arena, picture.widget, .{ .width = cover[1], .height = 1 }),
        });
        const surface: Surface = .{
            .size = .{ .width = 20, .height = 1 },
            .widget = picture.widget,
            .buffer = &.{},
            .children = children.items,
        };
        surface.render(root, picture.widget);
        try testing.expectEqualDeep(case.want, try imageSlices(arena, screen, 0));
    }
}

test "Surface: render clips slices without a pixel size, thin slices, and overlapping slices" {
    const Slice = struct { u16, ?u16, ?u16 };
    const Placed = struct { col: usize, options: vaxis.Image.DrawOptions };
    const fill: vaxis.Image.DrawOptions = .{ .scale = .fill, .size = .{ .rows = 1, .cols = 6 } };
    const thin: vaxis.Image.DrawOptions = .{
        .clip_region = .{ .x = 0, .y = 0, .width = 2, .height = 18 },
        .size = .{ .rows = 1, .cols = 6 },
    };
    const wide: vaxis.Image.DrawOptions = .{
        .clip_region = .{ .x = 0, .y = 0, .width = 60, .height = 18 },
        .size = .{ .rows = 1, .cols = 6 },
    };
    const cases = [_]struct { placed: []const Placed, cover: struct { i17, u16 }, want: [10]?Slice }{
        .{
            .placed = &.{.{ .col = 0, .options = fill }},
            .cover = .{ 2, 1 },
            .want = .{ .{ 2, null, null }, null, null, .{ 3, null, null } } ++ @as([6]?Slice, @splat(null)),
        },
        .{
            .placed = &.{.{ .col = 0, .options = thin }},
            .cover = .{ 1, 2 },
            .want = .{ null, null, null, .{ 3, 1, 1 } } ++ @as([6]?Slice, @splat(null)),
        },
        .{
            .placed = &.{ .{ .col = 0, .options = wide }, .{ .col = 3, .options = wide } },
            .cover = .{ 2, 3 },
            .want = .{ .{ 2, 0, 20 }, null, null, null, null, .{ 4, 20, 40 } } ++ @as([4]?Slice, @splat(null)),
        },
    };
    for (cases) |case| {
        // Two rows: only the second has images
        var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 2, .cols = 10, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        const win: vaxis.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = 10,
            .height = 2,
            .screen = &screen,
        };
        var under: [10]vaxis.Cell = @splat(.{});
        for (case.placed) |placed| under[placed.col].image = .{ .img_id = 4, .options = placed.options };
        var over: [6]vaxis.Cell = @splat(.{});
        var children = [_]SubSurface{
            .{
                .origin = .{ .row = 1, .col = 0 },
                .surface = .{
                    .size = .{ .width = 10, .height = 1 },
                    .widget = undefined,
                    .buffer = &under,
                    .children = &.{},
                },
            },
            .{
                .origin = .{ .row = 0, .col = case.cover[0] },
                .surface = .{
                    .size = .{ .width = case.cover[1], .height = 2 },
                    .widget = undefined,
                    .buffer = over[0 .. case.cover[1] * 2],
                    .children = &.{},
                },
            },
        };
        const root: Surface = .{
            .size = .{ .width = 10, .height = 2 },
            .widget = undefined,
            .buffer = &.{},
            .children = &children,
        };
        root.render(win, .{ .userdata = undefined, .drawFn = undefined });
        for (case.want, screen.buf[10..]) |want, cell| {
            const got: ?Slice = if (cell.image) |placement| .{
                placement.options.size.?.cols.?,
                if (placement.options.clip_region) |clip| clip.x else null,
                if (placement.options.clip_region) |clip| clip.width else null,
            } else null;
            try testing.expectEqual(want, got);
        }
    }
}

test "Surface: render clips slices around a wide character that overflows its surface" {
    var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 1, .cols = 6, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 6,
        .height = 1,
        .screen = &screen,
    };
    var under: [6]vaxis.Cell = @splat(.{});
    under[0].image = .{ .img_id = 4, .options = .{ .scale = .fill, .size = .{ .rows = 1, .cols = 6 } } };
    var over = [_]vaxis.Cell{.{ .char = .{ .grapheme = "界", .width = 2 } }};
    var children = [_]SubSurface{
        .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = .{
                .size = .{ .width = 6, .height = 1 },
                .widget = undefined,
                .buffer = &under,
                .children = &.{},
            },
        },
        .{
            .origin = .{ .row = 0, .col = 2 },
            .surface = .{
                .size = .{ .width = 1, .height = 1 },
                .widget = undefined,
                .buffer = &over,
                .children = &.{},
            },
        },
    };
    const root: Surface = .{
        .size = .{ .width = 6, .height = 1 },
        .widget = undefined,
        .buffer = &.{},
        .children = &children,
    };
    root.render(win, .{ .userdata = undefined, .drawFn = undefined });
    try testing.expectEqual(2, screen.buf[0].image.?.options.size.?.cols);
    try testing.expectEqual(null, screen.buf[3].image);
    try testing.expectEqual(2, screen.buf[4].image.?.options.size.?.cols);
}

test "Surface: render hides partly covered images without a clip region" {
    var icon = [_]vaxis.Cell{ .{ .image = .{ .img_id = 4, .options = .{ .size = .{ .rows = 1, .cols = 2 } } } }, .{} };
    var cover = [_]vaxis.Cell{.{ .char = .{ .grapheme = "x" } }};
    for ([_]struct { i17, bool }{ .{ 1, false }, .{ 2, true } }) |case| {
        var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 1, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        const win: vaxis.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = 4,
            .height = 1,
            .screen = &screen,
        };
        var children = [_]SubSurface{
            .{
                .origin = .{ .row = 0, .col = 0 },
                .surface = .{
                    .size = .{ .width = 2, .height = 1 },
                    .widget = undefined,
                    .buffer = &icon,
                    .children = &.{},
                },
            },
            .{
                .origin = .{ .row = 0, .col = case[0] },
                .surface = .{
                    .size = .{ .width = 1, .height = 1 },
                    .widget = undefined,
                    .buffer = &cover,
                    .children = &.{},
                },
            },
        };
        const root: Surface = .{
            .size = .{ .width = 4, .height = 1 },
            .widget = undefined,
            .buffer = &.{},
            .children = &children,
        };
        root.render(win, .{ .userdata = undefined, .drawFn = undefined });
        try testing.expectEqual(case[1], screen.buf[0].image != null);
    }
}

test "Surface: render hides covered images taller than one row" {
    const Rect = struct { col: i17, row: i17, width: u16, height: u16 };
    const cases = [_]struct { cover: Rect, z_index: ?i32 = null, shown: bool }{
        .{ .cover = .{ .col = 2, .row = 0, .width = 2, .height = 1 }, .shown = false },
        .{ .cover = .{ .col = 0, .row = 1, .width = 4, .height = 1 }, .shown = false },
        .{ .cover = .{ .col = 2, .row = 1, .width = 1, .height = 1 }, .shown = false },
        .{ .cover = .{ .col = 3, .row = 0, .width = 1, .height = 3 }, .shown = true },
        .{ .cover = .{ .col = 0, .row = 2, .width = 4, .height = 1 }, .shown = true },
        .{ .cover = .{ .col = 0, .row = 0, .width = 1, .height = 3 }, .shown = true },
        .{ .cover = .{ .col = 0, .row = -3, .width = 4, .height = 1 }, .shown = true },
        .{ .cover = .{ .col = 0, .row = 1, .width = 4, .height = 1 }, .z_index = -1, .shown = true },
    };
    for (cases) |case| {
        var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 3, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        const win: vaxis.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = 4,
            .height = 3,
            .screen = &screen,
        };
        // The image starts at column 1 of a surface as wide as the screen
        var under: [8]vaxis.Cell = @splat(.{});
        under[1].image = .{ .img_id = 4, .options = .{ .z_index = case.z_index, .size = .{ .rows = 2, .cols = 2 } } };
        var over: [12]vaxis.Cell = @splat(.{});
        const cover = case.cover;
        var children = [_]SubSurface{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = .{
                .size = .{ .width = 4, .height = 2 },
                .widget = undefined,
                .buffer = &under,
                .children = &.{},
            } },
            .{ .origin = .{ .row = cover.row, .col = cover.col }, .surface = .{
                .size = .{ .width = cover.width, .height = cover.height },
                .widget = undefined,
                .buffer = over[0 .. cover.width * cover.height],
                .children = &.{},
            } },
        };
        const size: Size = .{ .width = 4, .height = 3 };
        const root: Surface = .{ .size = size, .widget = undefined, .buffer = &.{}, .children = &children };
        root.render(win, .{ .userdata = undefined, .drawFn = undefined });
        try testing.expectEqual(case.shown, screen.buf[1].image != null);
    }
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
    const ctx: DrawContext = .{ .arena = testing.allocator, .min = .{}, .max = .{}, .cell_size = .{} };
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

test "Surface: render keeps an image under one with a higher z-index" {
    const slice: vaxis.Image.Placement = .{
        .img_id = 4,
        .options = .{ .scale = .fill, .size = .{ .rows = 1, .cols = 6 } },
    };
    const icon: vaxis.Image.DrawOptions = .{ .size = .{ .rows = 1, .cols = 1 } };
    var raised = icon;
    raised.z_index = 1;

    for ([_]bool{ false, true }) |placeholder| {
        for ([_]vaxis.Image.DrawOptions{ icon, raised }) |options| {
            var screen: vaxis.Screen = try .init(
                testing.allocator,
                .{ .rows = 1, .cols = 8, .x_pixel = 0, .y_pixel = 0 },
            );
            defer screen.deinit(testing.allocator);
            const win: vaxis.Window = .{
                .x_off = 0,
                .y_off = 0,
                .parent_x_off = 0,
                .parent_y_off = 0,
                .width = 8,
                .height = 1,
                .screen = &screen,
            };
            var under: [6]vaxis.Cell = @splat(.{});
            under[0].image = slice;
            if (placeholder) for (&under, 0..) |*cell, col| {
                cell.image = slice;
                cell.image.?.placeholder = .{ .row = 0, .col = @intCast(col) };
            };
            // The second icon has no image under it
            var over: [5]vaxis.Cell = @splat(.{ .char = .{ .grapheme = "x", .width = 1 } });
            over[0].image = .{ .img_id = 5, .options = options };
            over[2].image = .{ .img_id = 5, .options = options };
            over[4].image = .{ .img_id = 5, .options = options };
            var children = [_]SubSurface{
                .{ .origin = .{ .row = 0, .col = 0 }, .surface = .{
                    .size = .{ .width = 6, .height = 1 },
                    .widget = undefined,
                    .buffer = &under,
                    .children = &.{},
                } },
                .{ .origin = .{ .row = 0, .col = 2 }, .surface = .{
                    .size = .{ .width = 5, .height = 1 },
                    .widget = undefined,
                    .buffer = &over,
                    .children = &.{},
                } },
            };
            var root: Surface = .{
                .size = .{ .width = 8, .height = 1 },
                .widget = undefined,
                .buffer = &.{},
                .children = &children,
            };
            root.render(win, .{ .userdata = undefined, .drawFn = undefined });

            const keeps = options.z_index != null;
            const stacked = screen.stacked.items();
            try testing.expectEqual(@as(usize, if (keeps) 2 else 0), stacked.len);
            if (keeps) {
                try testing.expectEqual(2, stacked[0].col);
                try testing.expectEqual(4, stacked[1].col);
                try testing.expectEqual(5, stacked[0].placement.img_id);
            }
            try testing.expectEqual(5, screen.buf[6].image.?.img_id);
            try testing.expectEqualStrings("x", screen.buf[3].char.grapheme);
            try testing.expectEqualStrings("x", screen.buf[5].char.grapheme);
            try testing.expectEqual(null, screen.buf[3].image);
            if (placeholder) {
                const want: u32 = if (keeps) 4 else 5;
                try testing.expectEqual(want, screen.buf[2].image.?.img_id);
                try testing.expectEqual(want, screen.buf[4].image.?.img_id);
            } else {
                const cols: u16 = if (keeps) 3 else 2;
                try testing.expectEqual(cols, screen.buf[0].image.?.options.size.?.cols);
            }

            // A surface drawn over the icons removes them
            root.children = children[1..];
            over = @splat(.{});
            root.render(win, .{ .userdata = undefined, .drawFn = undefined });
            try testing.expectEqual(0, screen.stacked.items().len);
        }
    }
}

test "Surface: render clips an image drawn over another" {
    const under: [8]vaxis.Cell = .{vaxis.Cell{ .image = .{
        .img_id = 4,
        .options = .{ .scale = .fill, .size = .{ .rows = 1, .cols = 8 } },
    } }} ++ @as([7]vaxis.Cell, @splat(.{}));
    const Want = struct { u32, u16 };
    const cases = [_]struct { col: i17, cover: ?i17 = null, want: []const Want }{
        .{ .col = 1, .want = &.{.{ 1, 6 }} },
        .{ .col = -2, .want = &.{.{ 0, 4 }} },
        .{ .col = 5, .want = &.{.{ 5, 3 }} },
        .{ .col = 0, .cover = 3, .want = &.{ .{ 0, 3 }, .{ 4, 2 } } },
        .{ .col = 0, .cover = 0, .want = &.{.{ 1, 5 }} },
        .{ .col = 0, .cover = 5, .want = &.{.{ 0, 5 }} },
    };
    for (cases) |case| {
        var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 1, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        const win: vaxis.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = 8,
            .height = 1,
            .screen = &screen,
        };
        var bottom = under;
        var over: [6]vaxis.Cell = @splat(.{});
        over[0].image = .{
            .img_id = 5,
            .options = .{ .scale = .fill, .z_index = 1, .size = .{ .rows = 1, .cols = 6 } },
        };
        var cover = [_]vaxis.Cell{.{}};
        var children: [3]SubSurface = undefined;
        for (
            &children,
            [_][]vaxis.Cell{ &bottom, &over, &cover },
            [_]i17{ 0, case.col, case.cover orelse 0 },
        ) |*child, buffer, col| child.* = .{
            .origin = .{ .row = 0, .col = col },
            .surface = .{
                .size = .{ .width = @intCast(buffer.len), .height = 1 },
                .widget = undefined,
                .buffer = buffer,
                .children = &.{},
            },
        };
        const root: Surface = .{
            .size = .{ .width = 8, .height = 1 },
            .widget = undefined,
            .buffer = &.{},
            .children = children[0..if (case.cover == null) 2 else 3],
        };
        root.render(win, .{ .userdata = undefined, .drawFn = undefined });
        try testing.expectEqual(case.want.len, screen.stacked.items().len);
        for (case.want) |want| {
            const placement = screen.stacked.get(0, want[0]) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(want[1], placement.options.size.?.cols);
        }
        if (case.cover == null) try testing.expectEqual(4, screen.buf[0].image.?.img_id);
    }
}

test "Surface: render clips a tall image drawn over others" {
    const Part = struct { row: usize, col: usize, rows: u16, cols: u16 };
    const cases = [_]struct { row: i17 = 0, col: i17 = 1, cover: ?RelativePoint = null, want: []const Part }{
        .{ .want = &.{.{ .row = 0, .col = 1, .rows = 6, .cols = 3 }} },
        .{ .row = -2, .want = &.{.{ .row = 0, .col = 1, .rows = 4, .cols = 3 }} },
        .{ .row = 2, .want = &.{.{ .row = 2, .col = 1, .rows = 4, .cols = 3 }} },
        .{ .row = -1, .col = -1, .want = &.{.{ .row = 0, .col = 0, .rows = 5, .cols = 2 }} },
        .{ .col = 3, .want = &.{.{ .row = 0, .col = 3, .rows = 6, .cols = 3 }} },
        .{ .cover = .{ .row = 2, .col = 2 }, .want = &.{
            .{ .row = 0, .col = 1, .rows = 2, .cols = 3 },
            .{ .row = 2, .col = 1, .rows = 1, .cols = 1 },
            .{ .row = 2, .col = 3, .rows = 1, .cols = 1 },
            .{ .row = 3, .col = 1, .rows = 3, .cols = 3 },
        } },
        .{ .cover = .{ .row = 0, .col = 1 }, .want = &.{
            .{ .row = 0, .col = 2, .rows = 1, .cols = 2 },
            .{ .row = 1, .col = 1, .rows = 5, .cols = 3 },
        } },
    };
    for ([_]bool{ false, true }) |placeholder| for (cases) |case| {
        var screen: vaxis.Screen = try .init(testing.allocator, .{ .rows = 6, .cols = 6, .x_pixel = 0, .y_pixel = 0 });
        defer screen.deinit(testing.allocator);
        const win: vaxis.Window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = 6,
            .height = 6,
            .screen = &screen,
        };
        // A picture in rows 1 to 4 and columns 0 to 3
        var under: [36]vaxis.Cell = @splat(.{});
        for (1..5) |row| for (0..4) |col| {
            if (!placeholder and col > 0) continue;
            under[row * 6 + col].image = .{
                .img_id = 4,
                .options = .{ .scale = .fill, .size = .{ .rows = 1, .cols = 4 } },
                .placeholder = if (placeholder) .{ .row = @intCast(row - 1), .col = @intCast(col) } else null,
            };
        };
        var over: [18]vaxis.Cell = @splat(.{ .char = .{ .grapheme = "x", .width = 1 } });
        over[0].image = .{
            .img_id = 5,
            .options = .{ .scale = .fill, .z_index = 1, .size = .{ .rows = 6, .cols = 3 } },
        };
        var cover = [_]vaxis.Cell{.{}};
        const cover_at = case.cover orelse RelativePoint{ .row = 0, .col = 0 };
        var children = [_]SubSurface{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = .{
                .size = .{ .width = 6, .height = 6 },
                .widget = undefined,
                .buffer = &under,
                .children = &.{},
            } },
            .{ .origin = .{ .row = case.row, .col = case.col }, .surface = .{
                .size = .{ .width = 3, .height = 6 },
                .widget = undefined,
                .buffer = &over,
                .children = &.{},
            } },
            .{ .origin = cover_at, .surface = .{
                .size = .{ .width = 1, .height = 1 },
                .widget = undefined,
                .buffer = &cover,
                .children = &.{},
            } },
        };
        const root: Surface = .{
            .size = .{ .width = 6, .height = 6 },
            .widget = undefined,
            .buffer = &.{},
            .children = children[0..if (case.cover == null) 2 else 3],
        };
        root.render(win, .{ .userdata = undefined, .drawFn = undefined });

        try testing.expectEqual(case.want.len, screen.stacked.items().len);
        for (case.want) |want| {
            const placement = screen.stacked.get(want.row, want.col) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(want.rows, placement.options.size.?.rows);
            try testing.expectEqual(want.cols, placement.options.size.?.cols);
        }
        for (screen.buf) |cell| if (cell.image) |image| try testing.expectEqual(4, image.img_id);
        if (case.cover != null or case.row != 0) continue;
        // The picture stays in the cells that both images cover. The others show the upper surface.
        const upper: usize = @intCast(case.col);
        for (0..6) |row| for (upper..upper + 3) |col| {
            const shows_picture = row >= 1 and row < 5 and col < 4;
            try testing.expectEqualStrings(
                if (shows_picture) " " else "x",
                screen.buf[row * 6 + col].char.grapheme,
            );
        };
        if (!placeholder) try testing.expectEqual(4, screen.buf[6].image.?.options.size.?.cols);
    };
}
