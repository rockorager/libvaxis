const std = @import("std");
const Allocator = std.mem.Allocator;

const vaxis = @import("../main.zig");
const ScrollView = @import("ScrollView.zig");
const vxfw = @import("vxfw.zig");

const ScrollBars = @This();

/// The ScrollBars widget must contain a ScrollView widget. The scroll bars drawn will be for the
/// scroll view contained in the ScrollBars widget.
scroll_view: vxfw.ScrollView,
/// If `true` a horizontal scroll bar will be drawn. Set to `false` to hide the horizontal scroll
/// bar. Defaults to `true`.
draw_horizontal_scrollbar: bool = true,
/// If `true` a vertical scroll bar will be drawn. Set to `false` to hide the vertical scroll bar.
/// Defaults to `true`.
draw_vertical_scrollbar: bool = true,
/// The rows to reserve above and below the scroll view, such as for a header or a footer that the
/// parent draws there. The scroll bars do not move: the vertical bar uses the last column of these
/// rows, and the horizontal bar stays in the last row of the widget, below the bottom inset.
inset: Inset = .{},
/// The estimated height of all the content in the ScrollView. When provided this height will be
/// used to calculate the size of the scrollbar's thumb. If this is not provided the widget will
/// make a best effort estimate of the size of the thumb using the number of elements rendered at
/// any given time. This will cause inconsistent thumb sizes - and possibly inconsistent
/// positioning - if different elements in the ScrollView have different heights. For the best user
/// experience, providing this estimate is strongly recommended.
///
/// Note that this doesn't necessarily have to be an accurate estimate and the tolerance for larger
/// views is quite forgiving, especially if you overshoot the estimate.
estimated_content_height: ?u32 = null,
/// The estimated width of all the content in the ScrollView. When provided this width will be  used
/// to calculate the size of the scrollbar's thumb. If this is not provided the widget will  make a
/// best effort estimate of the size of the thumb using the width of  the elements rendered at  any
/// given time. This will cause inconsistent thumb sizes - and possibly inconsistent  positioning -
/// if different elements in the ScrollView have different widths. For the best user  experience,
/// providing this estimate is strongly recommended.
///
/// Note that this doesn't necessarily have to be
/// an accurate estimate and the tolerance for larger  views is quite forgiving, especially if you
/// overshoot the estimate.
estimated_content_width: ?u32 = null,
/// The cell drawn for the vertical scroll thumb. Replace this to customize the scroll thumb. Must
/// have a 1 column width.
vertical_scrollbar_thumb: vaxis.Cell = .{ .char = .{ .grapheme = "▐", .width = 1 } },
/// The cell drawn for the vertical scroll thumb while it's being hovered. Replace this to customize
/// the scroll thumb. Must have a 1 column width.
vertical_scrollbar_hover_thumb: vaxis.Cell = .{ .char = .{ .grapheme = "█", .width = 1 } },
/// The cell drawn for the vertical scroll thumb while it's being dragged by the mouse. Replace this
/// to customize the scroll thumb. Must have a 1 column width.
vertical_scrollbar_drag_thumb: vaxis.Cell = .{
    .char = .{ .grapheme = "█", .width = 1 },
    .style = .{ .fg = .{ .index = 4 } },
},
/// Positions to mark on the vertical track, such as search results. A left click on a mark scrolls
/// its position to the top of the view, or as near as the end of the content allows. For a position
/// in content that is not loaded, the view shows the nearest loaded rows, unless `onMarkClick` is
/// set.
///
/// Each mark is drawn where the top of the thumb is when the view starts at its position. When marks
/// share a row, the last one in the slice is drawn and clicked. The thumb covers the marks beneath
/// it, and a press there drags the thumb.
///
/// Marks need a scroll view with `heights` or a `row_cache`. With a `lazy` cache, their positions
/// are estimates until the items are drawn.
///
/// The slice must outlive the widget's use of it. The app updates the item indices when it inserts
/// or removes items, also after `ScrollView.insertedBefore` and `ScrollView.removedBefore`. It
/// updates the `before` and `after` fractions when it changes the pending rows.
marks: []const Mark = &.{},
/// Called for each left click on a visible mark. `index` is the mark's index in `marks`. For a
/// loaded item, the view has already scrolled to it. For a position in content that is not loaded,
/// the view does not move: the app loads the content, then scrolls to it.
onMarkClick: ?*const fn (userdata: ?*anyopaque, ctx: *vxfw.EventContext, index: usize) anyerror!void = null,
/// Passed to `onMarkClick`.
userdata: ?*anyopaque = null,
/// The cell drawn for the vertical scroll thumb. Replace this to customize the scroll thumb. Must
/// have a 1 column width.
horizontal_scrollbar_thumb: vaxis.Cell = .{ .char = .{ .grapheme = "▃", .width = 1 } },
/// The cell drawn for the horizontal scroll thumb while it's being hovered. Replace this to
/// customize the scroll thumb. Must have a 1 column width.
horizontal_scrollbar_hover_thumb: vaxis.Cell = .{ .char = .{ .grapheme = "█", .width = 1 } },
/// The cell drawn for the horizontal scroll thumb while it's being dragged by the mouse. Replace
/// this to customize the scroll thumb. Must have a 1 column width.
horizontal_scrollbar_drag_thumb: vaxis.Cell = .{
    .char = .{ .grapheme = "█", .width = 1 },
    .style = .{ .fg = .{ .index = 4 } },
},

/// You should not change this variable, treat it as private to the implementation. Used to track
/// the size of the widget so we can locate scroll bars for mouse interaction.
last_frame_size: vxfw.Size = .{ .width = 0, .height = 0 },
/// You should not change this variable, treat it as private to the implementation. Used to track
/// the width of the content so we map horizontal scroll thumb position to view position.
last_frame_max_content_width: u32 = 0,
/// You should not change this variable, treat it as private to the implementation. Used to track
/// the position of the mouse relative to the scroll thumb for mouse interaction.
mouse_offset_into_thumb: u8 = 0,

/// You should not change this variable, treat it as private to the implementation. Used to track
/// the position of the scroll thumb for mouse interaction.
vertical_thumb_top_row: u32 = 0,
/// You should not change this variable, treat it as private to the implementation. Used to track
/// the position of the scroll thumb for mouse interaction.
vertical_thumb_bottom_row: u32 = 0,
/// You should not change this variable, treat it as private to the implementation. Used to track
/// whether the scroll thumb is hovered or not so we can set the right hover style for the thumb.
is_hovering_vertical_thumb: bool = false,
/// You should not change this variable, treat it as private to the implementation. Used to track
/// whether the thumb is currently being dragged, which is important to allowing the mouse to leave
/// the scroll thumb while it's being dragged.
is_dragging_vertical_thumb: bool = false,
/// You should not change this variable, treat it as private to the implementation. The row of the
/// thumb's top while a drag holds it, when the scroll view has `heights`.
vertical_drag_thumb_top: ?u32 = null,
/// You should not change this variable, treat it as private to the implementation. The size of the
/// scroll view in the last frame.
last_view_size: vxfw.Size = .{ .width = 0, .height = 0 },

/// You should not change this variable, treat it as private to the implementation. Used to track
/// the position of the scroll thumb for mouse interaction.
horizontal_thumb_start_col: u32 = 0,
/// You should not change this variable, treat it as private to the implementation. Used to track
/// the position of the scroll thumb for mouse interaction.
horizontal_thumb_end_col: u32 = 0,
/// You should not change this variable, treat it as private to the implementation. Used to track
/// whether the scroll thumb is hovered or not so we can set the right hover style for the thumb.
is_hovering_horizontal_thumb: bool = false,
/// You should not change this variable, treat it as private to the implementation. Used to track
/// whether the thumb is currently being dragged, which is important to allowing the mouse to leave
/// the scroll thumb while it's being dragged.
is_dragging_horizontal_thumb: bool = false,

pub const Inset = struct {
    top: u16 = 0,
    bottom: u16 = 0,
};

pub const Mark = struct {
    /// The marked place in the content.
    position: Position,
    /// The cell drawn for the mark. Must have a 1 column width.
    cell: vaxis.Cell,

    pub const Position = union(enum) {
        /// The index of a loaded item in the scroll view. A mark past the last item is ignored.
        item: u32,
        /// A fraction of the rows in `ScrollView.pending_before`, from 0 (its start) to 1 (its
        /// end). Values outside this range are clamped. Ignored when `pending_before` is 0.
        before: f32,
        /// A fraction of the rows in `ScrollView.pending_after`, from 0 (its start) to 1 (its end).
        /// Values outside this range are clamped. Ignored when `pending_after` is 0.
        after: f32,
    };
};

pub fn widget(self: *ScrollBars) vxfw.Widget {
    return .{
        .userdata = self,
        .eventHandler = typeErasedEventHandler,
        .captureHandler = typeErasedCaptureHandler,
        .drawFn = typeErasedDrawFn,
    };
}

fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *ScrollBars = @ptrCast(@alignCast(ptr));
    return self.handleEvent(ctx, event);
}
fn typeErasedCaptureHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *ScrollBars = @ptrCast(@alignCast(ptr));
    return self.handleCapture(ctx, event);
}

fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *ScrollBars = @ptrCast(@alignCast(ptr));
    return self.draw(ctx);
}

pub fn handleCapture(self: *ScrollBars, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    switch (event) {
        .mouse => |mouse| {
            if (self.is_dragging_vertical_thumb) {
                // Stop dragging the thumb when the mouse is released.
                if (mouse.type == .release and
                    mouse.button == .left and
                    self.is_dragging_vertical_thumb)
                {
                    // If we just let the scroll thumb go after dragging we need to make sure we
                    // redraw so the right style is immediately applied to the thumb.
                    if (self.is_dragging_vertical_thumb) {
                        self.endVerticalDrag();
                        ctx.redraw = true;
                    }

                    const is_mouse_over_vertical_thumb =
                        mouse.col == self.last_frame_size.width -| 1 and
                        mouse.row >= self.vertical_thumb_top_row and
                        mouse.row < self.vertical_thumb_bottom_row;

                    // If we're not hovering the scroll bar after letting it go, we should trigger a
                    // redraw so it goes back to its narrow, non-active, state immediately.
                    if (!is_mouse_over_vertical_thumb) {
                        self.is_hovering_vertical_thumb = false;
                        ctx.redraw = true;
                    }

                    // No need to redraw yet, but we must consume the event so ending the drag
                    // action doesn't trigger some other event handler.
                    return ctx.consumeEvent();
                }

                // Process dragging the vertical thumb.
                if (mouse.type == .drag) {
                    // Make sure we consume the event if we're currently dragging the mouse so other
                    // events aren't sent in the mean time.
                    ctx.consumeEvent();

                    // New scroll thumb position.
                    const new_thumb_top = mouse.row -| self.mouse_offset_into_thumb;

                    if (self.scroll_view.knowsRows()) {
                        self.dragByRows(@intCast(@max(new_thumb_top, 0)));
                        return ctx.consumeAndRedraw();
                    }

                    // The view starts at the top of the new top item.
                    self.scroll_view.scroll.vertical_offset = 0;
                    self.scroll_view.scroll.pending_lines = 0;

                    // If the new thumb position is at the top we know we've scrolled to the top of
                    // the scroll view.
                    if (new_thumb_top <= 0) {
                        self.scroll_view.scroll.top = 0;
                        return ctx.consumeAndRedraw();
                    }

                    const new_thumb_top_f: f32 = @floatFromInt(new_thumb_top);
                    const track_height_f: f32 = @floatFromInt(self.trackHeight());
                    const total_num_children_f: f32 = count: {
                        if (self.scroll_view.item_count) |c| break :count @floatFromInt(c);

                        switch (self.scroll_view.children) {
                            .slice => |slice| break :count @floatFromInt(slice.len),
                            .builder => |builder| {
                                var counter: usize = 0;
                                while (builder.itemAtIdx(counter, self.scroll_view.cursor)) |_|
                                    counter += 1;

                                break :count @floatFromInt(counter);
                            },
                        }
                    };

                    const new_top_child_idx_f =
                        new_thumb_top_f *
                        total_num_children_f / track_height_f;
                    self.scroll_view.scroll.top = @intFromFloat(new_top_child_idx_f);

                    // The view can be shorter than the track, so the bottom of the track selects
                    // the last item. The scroll view then fills the rows above it.
                    const thumb_height = self.vertical_thumb_bottom_row - self.vertical_thumb_top_row;
                    if (new_thumb_top >= self.trackHeight() -| thumb_height)
                        self.scroll_view.scroll.top = @intFromFloat(@max(total_num_children_f - 1, 0));

                    return ctx.consumeAndRedraw();
                }
            }

            if (self.is_dragging_horizontal_thumb) {
                // Stop dragging the thumb when the mouse is released.
                if (mouse.type == .release and
                    mouse.button == .left and
                    self.is_dragging_horizontal_thumb)
                {
                    // If we just let the scroll thumb go after dragging we need to make sure we
                    // redraw so the right style is immediately applied to the thumb.
                    if (self.is_dragging_horizontal_thumb) {
                        self.is_dragging_horizontal_thumb = false;
                        ctx.redraw = true;
                    }

                    const is_mouse_over_horizontal_thumb =
                        mouse.row == self.last_frame_size.height -| 1 and
                        mouse.col >= self.horizontal_thumb_start_col and
                        mouse.col < self.horizontal_thumb_end_col;

                    // If we're not hovering the scroll bar after letting it go, we should trigger a
                    // redraw so it goes back to its narrow, non-active, state immediately.
                    if (!is_mouse_over_horizontal_thumb) {
                        self.is_hovering_horizontal_thumb = false;
                        ctx.redraw = true;
                    }

                    // No need to redraw yet, but we must consume the event so ending the drag
                    // action doesn't trigger some other event handler.
                    return ctx.consumeEvent();
                }

                // Process dragging the horizontal thumb.
                if (mouse.type == .drag) {
                    // Make sure we consume the event if we're currently dragging the mouse so other
                    // events aren't sent in the mean time.
                    ctx.consumeEvent();

                    // New scroll thumb position.
                    const new_thumb_col_start = mouse.col -| self.mouse_offset_into_thumb;

                    // If the new thumb position is at the horizontal beginning of the current view
                    // we know we've scrolled to the  beginning of the scroll view.
                    if (new_thumb_col_start <= 0) {
                        self.scroll_view.scroll.left = 0;
                        return ctx.consumeAndRedraw();
                    }

                    const new_thumb_col_start_f: f32 = @floatFromInt(new_thumb_col_start);
                    const widget_width_f: f32 = @floatFromInt(self.last_frame_size.width);

                    const max_content_width_f: f32 =
                        @floatFromInt(self.last_frame_max_content_width);

                    const new_view_col_start_f =
                        new_thumb_col_start_f * max_content_width_f / widget_width_f;
                    const new_view_col_start: u32 = @intFromFloat(@ceil(new_view_col_start_f));

                    self.scroll_view.scroll.left =
                        @min(new_view_col_start, self.last_frame_max_content_width);

                    return ctx.consumeAndRedraw();
                }
            }
        },
        else => {},
    }
}

pub fn handleEvent(self: *ScrollBars, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    switch (event) {
        .mouse => |mouse| {
            // 1. Process vertical scroll thumb hover.
            const mouse_col: u16 = if (mouse.col < 0) 0 else @intCast(mouse.col);
            const mouse_row: u16 = if (mouse.row < 0) 0 else @intCast(mouse.row);
            const is_mouse_over_vertical_thumb =
                mouse_col == self.last_frame_size.width -| 1 and
                mouse_row >= self.vertical_thumb_top_row and
                mouse_row < self.vertical_thumb_bottom_row;

            // Make sure we only update the state and redraw when it's necessary.
            if (!self.is_hovering_vertical_thumb and is_mouse_over_vertical_thumb) {
                self.is_hovering_vertical_thumb = true;
                ctx.redraw = true;
            } else if (self.is_hovering_vertical_thumb and !is_mouse_over_vertical_thumb) {
                self.is_hovering_vertical_thumb = false;
                ctx.redraw = true;
            }

            const did_start_dragging_vertical_thumb = is_mouse_over_vertical_thumb and
                mouse.type == .press and mouse.button == .left;

            if (did_start_dragging_vertical_thumb) {
                self.is_dragging_vertical_thumb = true;
                self.mouse_offset_into_thumb = @intCast(mouse_row -| self.vertical_thumb_top_row);

                // No need to redraw yet, but we must consume the event.
                return ctx.consumeEvent();
            }

            // 2. Process horizontal scroll thumb hover.

            const is_mouse_over_horizontal_thumb =
                mouse_row == self.last_frame_size.height -| 1 and
                mouse_col >= self.horizontal_thumb_start_col and
                mouse_col < self.horizontal_thumb_end_col;

            // Make sure we only update the state and redraw when it's necessary.
            if (!self.is_hovering_horizontal_thumb and is_mouse_over_horizontal_thumb) {
                self.is_hovering_horizontal_thumb = true;
                ctx.redraw = true;
            } else if (self.is_hovering_horizontal_thumb and !is_mouse_over_horizontal_thumb) {
                self.is_hovering_horizontal_thumb = false;
                ctx.redraw = true;
            }

            const did_start_dragging_horizontal_thumb = is_mouse_over_horizontal_thumb and
                mouse.type == .press and mouse.button == .left;

            if (did_start_dragging_horizontal_thumb) {
                self.is_dragging_horizontal_thumb = true;
                self.mouse_offset_into_thumb = @intCast(
                    mouse_col -| self.horizontal_thumb_start_col,
                );

                // No need to redraw yet, but we must consume the event.
                return ctx.consumeEvent();
            }

            // 3. A click on a track outside the thumb moves one page toward the click, when the
            // view can move that way.
            if (mouse.type != .press or mouse.button != .left) return;
            const scroll = &self.scroll_view.scroll;
            // The view is one column narrower than the horizontal bar when the vertical bar is
            // drawn.
            const page_rows = self.last_view_size.height;
            const page_cols = self.last_frame_size.width -| @intFromBool(self.draw_vertical_scrollbar);

            if (self.vertical_thumb_bottom_row > 0 and
                mouse_col == self.last_frame_size.width -| 1 and
                mouse_row < self.trackHeight())
            {
                ctx.consumeEvent();
                if (self.markAt(mouse_row)) |index| {
                    const position = self.marks[index].position;
                    if (position == .item or self.onMarkClick == null) self.scrollToMark(position);
                    ctx.redraw = true;
                    if (self.onMarkClick) |onMarkClick| try onMarkClick(self.userdata, ctx, index);
                    return;
                }
                if (mouse_row < self.vertical_thumb_top_row) {
                    if (scroll.top == 0 and scroll.vertical_offset == 0) return;
                    scroll.pending_lines -|= @intCast(page_rows);
                } else {
                    if (!scroll.has_more_vertical) return;
                    scroll.pending_lines +|= @intCast(page_rows);
                }
                ctx.redraw = true;
                return;
            }

            if (self.horizontal_thumb_end_col > 0 and
                mouse_row == self.last_frame_size.height -| 1)
            {
                ctx.consumeEvent();
                const max_left = self.last_frame_max_content_width -| page_cols;
                const new_left = if (mouse_col < self.horizontal_thumb_start_col)
                    scroll.left -| page_cols
                else
                    @min(scroll.left +| page_cols, @max(max_left, scroll.left));
                if (new_left == scroll.left) return;
                scroll.left = new_left;
                ctx.redraw = true;
                return;
            }
        },
        .mouse_leave => self.endVerticalDrag(),
        else => {},
    }
}

fn endVerticalDrag(self: *ScrollBars) void {
    self.is_dragging_vertical_thumb = false;
    self.vertical_drag_thumb_top = null;
    self.scroll_view.demand.seek = null;
}

fn trackHeight(self: *const ScrollBars) u16 {
    return self.last_frame_size.height -| @intFromBool(self.draw_horizontal_scrollbar);
}

const Rows = struct {
    item_count: u32,
    track: u32,
    view: u32,
    before: u32,
    loaded: u32,
    after: u32,
    total: u32,
    thumb_height: u32,

    fn init(view: *const vxfw.ScrollView, size: vxfw.Size, track: u32) Rows {
        const item_count = view.itemCount();
        const loaded = view.rowsBefore(item_count, size.width);
        const total = view.pending_before + loaded + view.pending_after;
        const thumb_height: u32 = if (total == 0)
            track
        else
            @intCast(@max(1, @as(u64, size.height) * track / total));
        return .{
            .item_count = item_count,
            .track = track,
            .view = size.height,
            .before = view.pending_before,
            .loaded = loaded,
            .after = view.pending_after,
            .total = total,
            .thumb_height = @min(thumb_height, track),
        };
    }

    fn travel(self: Rows) u32 {
        return self.track - self.thumb_height;
    }

    fn thumbTop(self: Rows, above: u32) u32 {
        if (self.travel() == 0) return 0;
        const top = @as(u64, above) * self.travel() / (self.total - self.view);
        return @intCast(@min(top, self.travel()));
    }

    fn contentRow(self: Rows, thumb_top: u32) u32 {
        if (self.travel() == 0) return 0;
        return @intCast(@as(u64, thumb_top) * (self.total - self.view) / self.travel());
    }
};

/// The track row of a mark: the top of the thumb when the view starts at the mark's position.
fn markRow(self: *const ScrollBars, mark: Mark, rows: Rows) ?u32 {
    const above = switch (mark.position) {
        .item => |item| above: {
            if (item >= rows.item_count) return null;
            break :above rows.before + self.scroll_view.rowsBefore(item, self.last_view_size.width);
        },
        .before => |fraction| above: {
            if (rows.before == 0) return null;
            break :above fractionOf(rows.before, fraction);
        },
        .after => |fraction| above: {
            if (rows.after == 0) return null;
            break :above rows.before + rows.loaded + fractionOf(rows.after, fraction);
        },
    };
    return rows.thumbTop(above);
}

fn fractionOf(rows: u32, fraction: f32) u32 {
    return @intFromFloat(@as(f64, @floatFromInt(rows)) * std.math.clamp(fraction, 0, 1));
}

/// The index in `marks` of the mark drawn at a track row.
fn markAt(self: *const ScrollBars, track_row: u32) ?usize {
    if (self.marks.len == 0 or !self.scroll_view.knowsRows()) return null;
    const rows: Rows = .init(&self.scroll_view, self.last_view_size, self.trackHeight());
    if (rows.view == 0 or rows.total <= rows.view) return null;
    var i = self.marks.len;
    while (i > 0) {
        i -= 1;
        if (self.markRow(self.marks[i], rows) == track_row) return i;
    }
    return null;
}

/// Moves the view to the content at a dragged thumb position. Inside a pending extent, the view
/// shows the nearest loaded rows and `demand.seek` holds the target.
fn dragByRows(self: *ScrollBars, thumb_row: u32) void {
    const view = &self.scroll_view;
    const size = self.last_view_size;
    const rows: Rows = .init(view, size, self.trackHeight());
    if (rows.view == 0 or rows.total <= rows.view) return;

    const thumb_top = @min(thumb_row, rows.travel());
    self.vertical_drag_thumb_top = thumb_top;
    const target = rows.contentRow(thumb_top);

    view.scroll.pending_lines = 0;
    view.demand.seek = null;
    var row: u32 = undefined;
    if (target < rows.before) {
        row = 0;
        view.demand.seek = .{ .before = @as(f32, @floatFromInt(target)) / @as(f32, @floatFromInt(rows.before)) };
    } else if (view.pending_after > 0 and target + rows.view >= rows.before + rows.loaded) {
        row = rows.loaded -| rows.view;
        const past: f32 = @floatFromInt(target + rows.view - rows.before - rows.loaded);
        view.demand.seek = .{ .after = @min(1, past / @as(f32, @floatFromInt(view.pending_after))) };
    } else {
        row = target - rows.before;
    }
    self.scrollToRow(row);
}

/// Scrolls to a mark's position, or to the nearest loaded rows when it is not loaded.
fn scrollToMark(self: *ScrollBars, position: Mark.Position) void {
    const view = &self.scroll_view;
    view.scroll.vertical_offset = 0;
    view.scroll.pending_lines = 0;
    switch (position) {
        .item => |item| view.scroll.top = item,
        .before => view.scroll.top = 0,
        .after => {
            const loaded = view.rowsBefore(view.itemCount(), self.last_view_size.width);
            self.scrollToRow(loaded -| self.last_view_size.height);
        },
    }
}

/// Puts a row of the loaded items at the top of the view.
fn scrollToRow(self: *ScrollBars, row: u32) void {
    const view = &self.scroll_view;
    const width = self.last_view_size.width;

    // Find the last item that starts at or above the row.
    var lo: u32 = 0;
    var hi: u32 = view.itemCount();
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (view.rowsBefore(mid, width) <= row) lo = mid else hi = mid;
    }
    view.scroll.top = lo;
    view.scroll.vertical_offset = @intCast(row - view.rowsBefore(lo, width));
}

const Thumb = struct { top: u32, height: u32 };

/// The vertical thumb by item position, for a scroll view without `heights`.
fn itemThumb(self: *const ScrollBars, view_surface: vxfw.Surface) ?Thumb {
    if (view_surface.size.height == 0) return null;

    // If we can't scroll, then there's no need to draw the scroll bar.
    if (self.scroll_view.scroll.top == 0 and !self.scroll_view.scroll.has_more_vertical)
        return null;

    // To draw the vertical scrollbar we need to know how big the scroll bar thumb should be.
    // If we've been provided with an estimated height we use that to figure out how big the
    // thumb should be, otherwise we estimate the size based on how many of the children were
    // actually drawn in the ScrollView.

    const track_height = self.trackHeight();
    const track_height_f: f32 = @floatFromInt(track_height);
    const view_height_f: f32 = @floatFromInt(view_surface.size.height);
    const total_num_children_f: f32 = @floatFromInt(self.scroll_view.itemCount());

    const thumb_height: u16 = height: {
        // If we know the height, we can use the height of the current view to determine the
        // size of the thumb.
        if (self.estimated_content_height) |h| {
            const content_height_f: f32 = @floatFromInt(h);

            const thumb_height_f = view_height_f * track_height_f / content_height_f;
            break :height @intFromFloat(@max(thumb_height_f, 1));
        }

        // Otherwise we estimate the size of the thumb based on the number of child elements
        // drawn in the scroll view, and the number of total child elements.

        const num_children_rendered_f: f32 = @floatFromInt(view_surface.children.len);

        const thumb_height_f = track_height_f * num_children_rendered_f / total_num_children_f;
        break :height @intFromFloat(@max(thumb_height_f, 1));
    };

    // We also need to know the position of the thumb in the scroll bar. To find that we use the
    // index of the top-most child widget rendered in the ScrollView.

    const thumb_top: u32 = if (self.scroll_view.scroll.top == 0)
        0
    else if (self.scroll_view.scroll.has_more_vertical) pos: {
        const top_child_idx_f: f32 = @floatFromInt(self.scroll_view.scroll.top);
        const thumb_top_f = track_height_f * top_child_idx_f / total_num_children_f;

        break :pos @intFromFloat(thumb_top_f);
    } else track_height -| thumb_height;

    return .{ .top = thumb_top, .height = thumb_height };
}

pub fn draw(self: *ScrollBars, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    var children: std.ArrayList(vxfw.SubSurface) = .empty;

    // A scroll bar that is not drawn this frame has no thumb to hit.
    self.vertical_thumb_top_row = 0;
    self.vertical_thumb_bottom_row = 0;
    self.horizontal_thumb_start_col = 0;
    self.horizontal_thumb_end_col = 0;

    // 1. If we're not drawing the scrollbars we can just draw the ScrollView directly.

    const max = ctx.max.size();
    const inset_height = self.inset.top +| self.inset.bottom;

    if (!self.draw_vertical_scrollbar and !self.draw_horizontal_scrollbar) {
        try children.append(ctx.arena, .{
            .origin = .{ .row = self.inset.top, .col = 0 },
            .surface = try self.scroll_view.draw(ctx.withConstraints(
                ctx.min,
                .{ .width = max.width, .height = max.height -| inset_height },
            )),
        });

        return .{
            .size = ctx.max.size(),
            .widget = self.widget(),
            .buffer = &.{},
            .children = children.items,
        };
    }

    // 2. Otherwise we can draw the scrollbars.

    self.last_frame_size = max;

    // 3. Draw the scroll view itself.

    const scroll_view_surface = try self.scroll_view.draw(ctx.withConstraints(
        ctx.min,
        .{
            // We make sure to make room for the scrollbars if required.
            .width = max.width -| @intFromBool(self.draw_vertical_scrollbar),
            .height = self.trackHeight() -| inset_height,
        },
    ));

    try children.append(ctx.arena, .{
        .origin = .{ .row = self.inset.top, .col = 0 },
        .surface = scroll_view_surface,
    });
    self.last_view_size = scroll_view_surface.size;

    // 4. Draw the vertical scroll bar.

    if (self.draw_vertical_scrollbar) vertical: {
        const known_rows: ?Rows = if (self.scroll_view.knowsRows())
            .init(&self.scroll_view, scroll_view_surface.size, self.trackHeight())
        else
            null;
        const thumb: Thumb = if (known_rows) |rows| rows: {
            const view = &self.scroll_view;
            if (rows.view == 0 or rows.total <= rows.view) break :vertical;
            const offset: u32 = @intCast(@max(view.scroll.vertical_offset, 0));
            const above = rows.before + view.rowsBefore(view.scroll.top, scroll_view_surface.size.width) + offset;
            break :rows .{
                .top = @min(self.vertical_drag_thumb_top orelse rows.thumbTop(above), rows.travel()),
                .height = rows.thumb_height,
            };
        } else self.itemThumb(scroll_view_surface) orelse break :vertical;
        const thumb_top = thumb.top;
        const thumb_height = thumb.height;

        // Once we know the thumb height and its position we can draw the scroll bar.

        const scroll_bar: vxfw.Surface = try .init(
            ctx.arena,
            self.widget(),
            .{
                .width = 1,
                // We make sure to make room for the horizontal scroll bar if it's being drawn.
                .height = self.trackHeight(),
            },
        );

        if (known_rows) |rows| {
            for (self.marks) |mark| {
                const row = self.markRow(mark, rows) orelse continue;
                scroll_bar.writeCell(0, @intCast(row), mark.cell);
            }
        }

        const thumb_end_row = thumb_top + thumb_height;
        for (thumb_top..thumb_end_row) |row| {
            scroll_bar.writeCell(
                0,
                @intCast(row),
                if (self.is_dragging_vertical_thumb)
                    self.vertical_scrollbar_drag_thumb
                else if (self.is_hovering_vertical_thumb)
                    self.vertical_scrollbar_hover_thumb
                else
                    self.vertical_scrollbar_thumb,
            );
        }

        self.vertical_thumb_top_row = thumb_top;
        self.vertical_thumb_bottom_row = thumb_end_row;

        try children.append(ctx.arena, .{
            .origin = .{ .row = 0, .col = max.width -| 1 },
            .surface = scroll_bar,
        });
    }
    // 5. Draw the horizontal scroll bar.

    const is_horizontally_scrolled = self.scroll_view.scroll.left > 0;
    const has_more_horizontal_content = self.scroll_view.scroll.has_more_horizontal;

    const should_draw_scrollbar = is_horizontally_scrolled or has_more_horizontal_content;

    if (self.draw_horizontal_scrollbar and should_draw_scrollbar) {
        const scroll_bar: vxfw.Surface = try .init(
            ctx.arena,
            self.widget(),
            .{ .width = max.width, .height = 1 },
        );

        const widget_width_f: f32 = @floatFromInt(max.width);

        const max_content_width: u32 = width: {
            if (self.estimated_content_width) |w| break :width w;

            var max_content_width: u32 = 0;
            for (scroll_view_surface.children) |child| {
                max_content_width = @max(max_content_width, child.surface.size.width);
            }
            break :width max_content_width;
        };
        const max_content_width_f: f32 =
            if (self.scroll_view.scroll.left + max.width > max_content_width)
                // If we've managed to overscroll horizontally for whatever reason - for example if the
                // content changes - we make sure the scroll thumb doesn't disappear by increasing the
                // max content width to match the current overscrolled position.
                @floatFromInt(self.scroll_view.scroll.left + max.width)
            else
                @floatFromInt(max_content_width);

        self.last_frame_max_content_width = max_content_width;

        const thumb_width_f: f32 = widget_width_f * widget_width_f / max_content_width_f;
        const thumb_width: u32 = @intFromFloat(@max(thumb_width_f, 1));

        const view_start_col_f: f32 = @floatFromInt(self.scroll_view.scroll.left);
        const thumb_start_f = view_start_col_f * widget_width_f / max_content_width_f;

        const thumb_start: u32 = @intFromFloat(thumb_start_f);
        const thumb_end = thumb_start + thumb_width;
        for (thumb_start..thumb_end) |col| {
            scroll_bar.writeCell(
                @intCast(col),
                0,
                if (self.is_dragging_horizontal_thumb)
                    self.horizontal_scrollbar_drag_thumb
                else if (self.is_hovering_horizontal_thumb)
                    self.horizontal_scrollbar_hover_thumb
                else
                    self.horizontal_scrollbar_thumb,
            );
        }
        self.horizontal_thumb_start_col = thumb_start;
        self.horizontal_thumb_end_col = thumb_end;
        try children.append(ctx.arena, .{
            .origin = .{ .row = max.height -| 1, .col = 0 },
            .surface = scroll_bar,
        });
    }

    return .{
        .size = ctx.max.size(),
        .widget = self.widget(),
        .buffer = &.{},
        .children = children.items,
    };
}

test ScrollBars {
    // Create child widgets
    const Text = @import("Text.zig");
    const abc: Text = .{ .text = "abc\n  def\n  ghi" };
    const def: Text = .{ .text = "def" };
    const ghi: Text = .{ .text = "ghi" };
    const jklmno: Text = .{ .text = "jkl\n mno" };
    //
    // 0 |abc|
    // 1 |  d|ef
    // 2 |  g|hi
    // 3 |def|
    // 4  ghi
    // 5  jkl
    // 6    mno

    // Create the scroll view
    const scroll_view: ScrollView = .{
        .wheel_scroll = .{ .amount = 1 }, // Set wheel scroll to one
        .children = .{ .slice = &.{
            abc.widget(),
            def.widget(),
            ghi.widget(),
            jklmno.widget(),
        } },
    };

    // Create the scroll bars.
    var scroll_bars: ScrollBars = .{
        .scroll_view = scroll_view,
        .estimated_content_height = 7,
        .estimated_content_width = 5,
    };

    // Boiler plate draw context
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);

    const scroll_widget = scroll_bars.widget();
    const draw_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 3, .height = 4 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    var surface = try scroll_widget.draw(draw_ctx);
    // Scroll bars should have 3 children: both scrollbars and the scroll view.
    try std.testing.expectEqual(3, surface.children.len);

    // Hide only the horizontal scroll bar.
    scroll_bars.draw_horizontal_scrollbar = false;
    surface = try scroll_widget.draw(draw_ctx);
    // Scroll bars should have 2 children: vertical scroll bar and the scroll view.
    try std.testing.expectEqual(2, surface.children.len);

    // Hide only the vertical scroll bar.
    scroll_bars.draw_horizontal_scrollbar = true;
    scroll_bars.draw_vertical_scrollbar = false;
    surface = try scroll_widget.draw(draw_ctx);
    // Scroll bars should have 2 children: vertical scroll bar and the scroll view.
    try std.testing.expectEqual(2, surface.children.len);

    // Hide both scroll bars.
    scroll_bars.draw_horizontal_scrollbar = false;
    surface = try scroll_widget.draw(draw_ctx);
    // Scroll bars should have 1 child: the scroll view.
    try std.testing.expectEqual(1, surface.children.len);

    // Re-enable scroll bars.
    scroll_bars.draw_horizontal_scrollbar = true;
    scroll_bars.draw_vertical_scrollbar = true;

    // Even though the estimated size is smaller than the draw area, we still render the scroll
    // bars if the scroll view knows we haven't rendered everything.
    scroll_bars.estimated_content_height = 2;
    scroll_bars.estimated_content_width = 1;
    surface = try scroll_widget.draw(draw_ctx);
    // Scroll bars should have 3 children: both scrollbars and the scroll view.
    try std.testing.expectEqual(3, surface.children.len);

    // The scroll view should be able to tell whether the scroll bars need to be rendered or not
    // even if estimated content sizes aren't provided.
    scroll_bars.estimated_content_height = null;
    scroll_bars.estimated_content_width = null;
    surface = try scroll_widget.draw(draw_ctx);
    // Scroll bars should have 3 children: both scrollbars and the scroll view.
    try std.testing.expectEqual(3, surface.children.len);

    // Scroll one row into the first item, then drag the thumb down one row. The new top item
    // starts at the top of the view.
    _ = scroll_bars.scroll_view.scroll.linesDown(1);
    _ = try scroll_widget.draw(draw_ctx);
    try std.testing.expectEqual(1, scroll_bars.scroll_view.scroll.vertical_offset);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    scroll_bars.is_dragging_vertical_thumb = true;
    scroll_bars.mouse_offset_into_thumb = 0;
    try scroll_bars.handleCapture(&ctx, .{ .mouse = .{
        .col = 2,
        .row = 1,
        .button = .left,
        .type = .drag,
        .mods = .{},
    } });
    try std.testing.expectEqual(1, scroll_bars.scroll_view.scroll.top);
    surface = try scroll_widget.draw(draw_ctx);
    const view = surface.children[0].surface;
    try std.testing.expectEqual(0, view.children[0].origin.row);
    scroll_bars.is_dragging_vertical_thumb = false;

    // A click on the track below the thumb moves one page down. The view is 3 rows tall, and the
    // first item is 3 rows, so the next item is at the top.
    scroll_bars.scroll_view.scroll = .{};
    _ = try scroll_widget.draw(draw_ctx);
    try std.testing.expectEqual(0, scroll_bars.vertical_thumb_top_row);
    try std.testing.expectEqual(1, scroll_bars.vertical_thumb_bottom_row);
    ctx.redraw = false;
    try scroll_bars.handleEvent(&ctx, .{ .mouse = .{
        .col = 2,
        .row = 2,
        .button = .left,
        .type = .press,
        .mods = .{},
    } });
    try std.testing.expect(ctx.redraw);
    _ = try scroll_widget.draw(draw_ctx);
    try std.testing.expectEqual(1, scroll_bars.scroll_view.scroll.top);
    try std.testing.expectEqual(0, scroll_bars.scroll_view.scroll.vertical_offset);

    // A click on the track above the thumb moves one page up.
    scroll_bars.scroll_view.scroll = .{ .top = 3 };
    _ = try scroll_widget.draw(draw_ctx);
    const top_before = scroll_bars.scroll_view.scroll.top;
    try std.testing.expect(scroll_bars.vertical_thumb_top_row > 0);
    try scroll_bars.handleEvent(&ctx, .{ .mouse = .{
        .col = 2,
        .row = 0,
        .button = .left,
        .type = .press,
        .mods = .{},
    } });
    _ = try scroll_widget.draw(draw_ctx);
    try std.testing.expect(scroll_bars.scroll_view.scroll.top < top_before);

    // A click on the horizontal track right of the thumb moves one page right.
    scroll_bars.scroll_view.scroll = .{};
    scroll_bars.estimated_content_width = 9;
    _ = try scroll_widget.draw(draw_ctx);
    try std.testing.expectEqual(0, scroll_bars.horizontal_thumb_start_col);
    try std.testing.expect(scroll_bars.horizontal_thumb_end_col < 2);
    try scroll_bars.handleEvent(&ctx, .{ .mouse = .{
        .col = 2,
        .row = 3,
        .button = .left,
        .type = .press,
        .mods = .{},
    } });
    try std.testing.expectEqual(2, scroll_bars.scroll_view.scroll.left);

    // A click left of the thumb moves one page back.
    scroll_bars.scroll_view.scroll.left = 6;
    _ = try scroll_widget.draw(draw_ctx);
    try std.testing.expectEqual(2, scroll_bars.horizontal_thumb_start_col);
    try scroll_bars.handleEvent(&ctx, .{ .mouse = .{
        .col = 0,
        .row = 3,
        .button = .left,
        .type = .press,
        .mods = .{},
    } });
    try std.testing.expectEqual(4, scroll_bars.scroll_view.scroll.left);

    // A bar that is not drawn takes no clicks, even where the last frame drew it.
    scroll_bars.scroll_view.scroll = .{};
    _ = try scroll_widget.draw(draw_ctx);
    try std.testing.expect(scroll_bars.vertical_thumb_bottom_row > 0);
    scroll_bars.draw_vertical_scrollbar = false;
    _ = try scroll_widget.draw(draw_ctx);
    ctx.redraw = false;
    try scroll_bars.handleEvent(&ctx, .{ .mouse = .{
        .col = 2,
        .row = 2,
        .button = .left,
        .type = .press,
        .mods = .{},
    } });
    try std.testing.expect(!ctx.redraw);
    try std.testing.expectEqual(0, scroll_bars.scroll_view.scroll.pending_lines);
}

test "ScrollBars with pending rows" {
    const Block = struct {
        const Self = @This();

        rows: u16,
        mark: []const u8,

        fn widget(self: *const Self) vxfw.Widget {
            return .{ .userdata = @constCast(self), .drawFn = drawFn };
        }

        fn drawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *const Self = @ptrCast(@alignCast(ptr));
            const surface: vxfw.Surface = try .init(
                ctx.arena,
                self.widget(),
                .{ .width = ctx.min.width, .height = self.rows },
            );
            surface.writeCell(0, 0, .{ .char = .{ .grapheme = self.mark, .width = 1 } });
            return surface;
        }
    };

    const Blocks = struct {
        const Self = @This();

        items: []const Block,

        fn build(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
            const self: *const Self = @ptrCast(@alignCast(ptr));
            if (idx >= self.items.len) return null;
            return self.items[idx].widget();
        }

        fn rowsBefore(ptr: *const anyopaque, idx: u32, _: u16) u32 {
            const self: *const Self = @ptrCast(@alignCast(ptr));
            var rows: u32 = 0;
            for (self.items[0..idx]) |item| rows += item.rows;
            return rows;
        }

        fn view(self: *const Self) ScrollView {
            return .{
                .children = .{ .builder = .{ .userdata = self, .buildFn = build } },
                .heights = .{ .userdata = self, .rowsBeforeFn = rowsBefore },
                .item_count = @intCast(self.items.len),
            };
        }
    };

    const digits = "0123456789";
    var uniform: [100]Block = undefined;
    for (&uniform, 0..) |*block, i| block.* = .{ .rows = 1, .mark = digits[i % 10 ..][0..1] };

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    const draw_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 5, .height = 10 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);

    // The thumb counts the pending rows. At the end of 1000 rows, it is one row at the bottom.
    const all: Blocks = .{ .items = &uniform };
    var bars: ScrollBars = .{ .scroll_view = all.view(), .draw_horizontal_scrollbar = false };
    bars.scroll_view.pending_before = 900;
    bars.scroll_view.scroll.top = 90;
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(9, bars.vertical_thumb_top_row);
    try std.testing.expectEqual(10, bars.vertical_thumb_bottom_row);

    // Inserting loaded items before the view keeps the same content and thumb in place.
    const last_half: Blocks = .{ .items = uniform[50..] };
    bars = .{ .scroll_view = last_half.view(), .draw_horizontal_scrollbar = false };
    bars.scroll_view.pending_before = 950;
    bars.scroll_view.scroll.top = 10;
    var surface = try bars.draw(draw_ctx);
    const mark = surface.children[0].surface.children[0].surface.readCell(0, 0).char.grapheme;
    const thumb_top = bars.vertical_thumb_top_row;
    bars.scroll_view.children = .{ .builder = .{ .userdata = &all, .buildFn = Blocks.build } };
    bars.scroll_view.heights = .{ .userdata = &all, .rowsBeforeFn = Blocks.rowsBefore };
    bars.scroll_view.item_count = 100;
    bars.scroll_view.pending_before = 900;
    bars.scroll_view.insertedBefore(50);
    surface = try bars.draw(draw_ctx);
    try std.testing.expectEqual(60, bars.scroll_view.scroll.top);
    try std.testing.expectEqualStrings(
        mark,
        surface.children[0].surface.children[0].surface.readCell(0, 0).char.grapheme,
    );
    try std.testing.expectEqual(thumb_top, bars.vertical_thumb_top_row);

    // A drag into the pending rows shows the first loaded row and asks for a seek. The thumb
    // stays at the pointer until the release.
    bars = .{ .scroll_view = all.view(), .draw_horizontal_scrollbar = false };
    bars.scroll_view.pending_before = 900;
    bars.scroll_view.scroll.top = 90;
    _ = try bars.draw(draw_ctx);
    bars.is_dragging_vertical_thumb = true;
    bars.mouse_offset_into_thumb = 0;
    try bars.handleCapture(&ctx, .{ .mouse = .{ .col = 4, .row = 4, .button = .left, .type = .drag, .mods = .{} } });
    try std.testing.expectEqual(0, bars.scroll_view.scroll.top);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.vertical_offset);
    try std.testing.expectApproxEqAbs(440.0 / 900.0, bars.scroll_view.demand.seek.?.before, 0.001);
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(4, bars.vertical_thumb_top_row);
    try std.testing.expect(bars.scroll_view.demand.seek != null);
    try bars.handleCapture(&ctx, .{ .mouse = .{ .col = 4, .row = 4, .button = .left, .type = .release, .mods = .{} } });
    try std.testing.expectEqual(null, bars.scroll_view.demand.seek);
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(8, bars.vertical_thumb_top_row);

    // A drag into the pending rows after the last item shows the last loaded rows.
    bars = .{ .scroll_view = all.view(), .draw_horizontal_scrollbar = false };
    bars.scroll_view.pending_after = 900;
    _ = try bars.draw(draw_ctx);
    bars.is_dragging_vertical_thumb = true;
    bars.mouse_offset_into_thumb = 0;
    try bars.handleCapture(&ctx, .{ .mouse = .{ .col = 4, .row = 5, .button = .left, .type = .drag, .mods = .{} } });
    try std.testing.expectEqual(90, bars.scroll_view.scroll.top);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.vertical_offset);
    try std.testing.expectApproxEqAbs(460.0 / 900.0, bars.scroll_view.demand.seek.?.after, 0.001);
    bars.endVerticalDrag();

    // Content that fits the track has no bar.
    const few: Blocks = .{ .items = uniform[0..5] };
    bars = .{ .scroll_view = few.view(), .draw_horizontal_scrollbar = false };
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(0, bars.vertical_thumb_bottom_row);

    // With items of 1, 50 and 1 rows, the thumb moves by rows, not by items.
    const uneven_items = [_]Block{
        .{ .rows = 1, .mark = "a" },
        .{ .rows = 50, .mark = "b" },
        .{ .rows = 1, .mark = "c" },
    };
    const uneven: Blocks = .{ .items = &uneven_items };
    bars = .{ .scroll_view = uneven.view(), .draw_horizontal_scrollbar = false };
    bars.scroll_view.scroll.top = 1;
    bars.scroll_view.scroll.vertical_offset = 20;
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(1, bars.scroll_view.scroll.top);
    try std.testing.expectEqual(20, bars.scroll_view.scroll.vertical_offset);
    try std.testing.expectEqual(4, bars.vertical_thumb_top_row);

    // A drag to row 3 targets content row 3 * 42 / 9 = 14, which is row 13 of item 1.
    bars.is_dragging_vertical_thumb = true;
    bars.mouse_offset_into_thumb = 0;
    try bars.handleCapture(&ctx, .{ .mouse = .{ .col = 4, .row = 3, .button = .left, .type = .drag, .mods = .{} } });
    try std.testing.expectEqual(1, bars.scroll_view.scroll.top);
    try std.testing.expectEqual(13, bars.scroll_view.scroll.vertical_offset);
    try std.testing.expectEqual(null, bars.scroll_view.demand.seek);

    // An inset shortens the view, but not the track. 5 of 100 rows are in view.
    bars = .{
        .scroll_view = all.view(),
        .draw_horizontal_scrollbar = false,
        .inset = .{ .top = 2, .bottom = 3 },
    };
    surface = try bars.draw(draw_ctx);
    try std.testing.expectEqual(2, surface.children[0].origin.row);
    try std.testing.expectEqual(5, surface.children[0].surface.size.height);
    try std.testing.expectEqual(0, surface.children[1].origin.row);
    try std.testing.expectEqual(10, surface.children[1].surface.size.height);
    try std.testing.expectEqual(0, bars.vertical_thumb_top_row);
    try std.testing.expectEqual(1, bars.vertical_thumb_bottom_row);

    // A click on the track beside the bottom inset moves by the view's height.
    try bars.handleEvent(&ctx, .{ .mouse = .{ .col = 4, .row = 9, .button = .left, .type = .press, .mods = .{} } });
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(5, bars.scroll_view.scroll.top);

    // At the end of the content, the thumb is at the bottom of the track.
    bars.scroll_view.scroll.top = 95;
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(9, bars.vertical_thumb_top_row);
    try std.testing.expectEqual(10, bars.vertical_thumb_bottom_row);

    // A drag to either end of the track shows that end of the content.
    bars.is_dragging_vertical_thumb = true;
    bars.mouse_offset_into_thumb = 0;
    try bars.handleCapture(&ctx, .{ .mouse = .{ .col = 4, .row = 0, .button = .left, .type = .drag, .mods = .{} } });
    try std.testing.expectEqual(0, bars.scroll_view.scroll.top);
    try bars.handleCapture(&ctx, .{ .mouse = .{ .col = 4, .row = 9, .button = .left, .type = .drag, .mods = .{} } });
    try std.testing.expectEqual(95, bars.scroll_view.scroll.top);
    bars.endVerticalDrag();

    // Content that fits the track but not the view has a bar.
    const eight: Blocks = .{ .items = uniform[0..8] };
    bars.scroll_view = eight.view();
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(6, bars.vertical_thumb_bottom_row);

    // Without `heights`, the thumb also uses the full track.
    bars.scroll_view = all.view();
    bars.scroll_view.heights = null;
    bars.estimated_content_height = 100;
    bars.scroll_view.scroll.top = 95;
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(9, bars.vertical_thumb_top_row);
    try std.testing.expectEqual(10, bars.vertical_thumb_bottom_row);

    // A drag to the bottom of the track shows the end of the content.
    bars.scroll_view.scroll.top = 0;
    _ = try bars.draw(draw_ctx);
    bars.is_dragging_vertical_thumb = true;
    bars.mouse_offset_into_thumb = 0;
    try bars.handleCapture(&ctx, .{ .mouse = .{ .col = 4, .row = 9, .button = .left, .type = .drag, .mods = .{} } });
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(95, bars.scroll_view.scroll.top);
    bars.endVerticalDrag();

    // The horizontal bar stays at the bottom, and the vertical track ends above it.
    bars.draw_horizontal_scrollbar = true;
    bars.scroll_view.scroll.left = 1;
    surface = try bars.draw(draw_ctx);
    try std.testing.expectEqual(4, surface.children[0].surface.size.height);
    try std.testing.expectEqual(9, bars.vertical_thumb_bottom_row);
    try std.testing.expectEqual(9, surface.children[2].origin.row);

    // The inset applies without scroll bars.
    bars.draw_horizontal_scrollbar = false;
    bars.draw_vertical_scrollbar = false;
    surface = try bars.draw(draw_ctx);
    try std.testing.expectEqual(2, surface.children[0].origin.row);
    try std.testing.expectEqual(5, surface.children[0].surface.size.height);

    // An inset that leaves no room for the view hides the vertical bar.
    bars = .{
        .scroll_view = all.view(),
        .draw_horizontal_scrollbar = false,
        .inset = .{ .top = 8, .bottom = 8 },
    };
    surface = try bars.draw(draw_ctx);
    try std.testing.expectEqual(0, surface.children[0].surface.size.height);
    try std.testing.expectEqual(0, bars.vertical_thumb_bottom_row);
}

test "ScrollBars marks" {
    const TwoRows = struct {
        fn rowsBefore(_: *const anyopaque, idx: u32, _: u16) u32 {
            return idx * 2;
        }

        fn mark(item: u32, grapheme: []const u8) Mark {
            return markPosition(.{ .item = item }, grapheme);
        }

        fn markPosition(position: Mark.Position, grapheme: []const u8) Mark {
            return .{ .position = position, .cell = .{ .char = .{ .grapheme = grapheme, .width = 1 } } };
        }

        fn expectTrack(expected: *const [10]u8, surface: vxfw.Surface) !void {
            try std.testing.expectEqual(2, surface.children.len);
            var actual: [10]u8 = undefined;
            for (&actual, 0..) |*char, row| {
                const grapheme = surface.children[1].surface.readCell(0, row).char.grapheme;
                char.* = if (std.mem.eql(u8, grapheme, " ")) '.' else grapheme[0];
            }
            try std.testing.expectEqualStrings(expected, &actual);
        }

        fn press(bars: *ScrollBars, row: i16) !void {
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
            defer ctx.cmds.deinit(std.testing.allocator);
            try bars.handleEvent(&ctx, .{ .mouse = .{
                .col = 4,
                .row = row,
                .button = .left,
                .type = .press,
                .mods = .{},
            } });
            try std.testing.expect(ctx.consume_event);
        }
    };
    const mark = TwoRows.mark;
    const markPosition = TwoRows.markPosition;
    const expectTrack = TwoRows.expectTrack;
    const press = TwoRows.press;

    const text: vxfw.Text = .{ .text = "a\nb" };
    const items: [100]vxfw.Widget = @splat(text.widget());

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    vxfw.DrawContext.init(.unicode);
    const draw_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 5, .height = 10 },
        .now = .zero,
        .cell_size = .{ .width = 10, .height = 20 },
    };

    // The thumb is one row high and moves over 9 rows as the content moves over 190. Item 100 is
    // past the end.
    const marks = [_]Mark{ mark(0, "a"), mark(48, "b"), mark(50, "c"), mark(70, "d"), mark(99, "e"), mark(100, "f") };
    var bars: ScrollBars = .{
        .scroll_view = .{
            .children = .{ .slice = &items },
            .heights = .{ .userdata = &items, .rowsBeforeFn = TwoRows.rowsBefore },
        },
        .draw_horizontal_scrollbar = false,
        .vertical_scrollbar_thumb = .{ .char = .{ .grapheme = "#", .width = 1 } },
        .marks = &marks,
    };
    try expectTrack("#...c.d..e", try bars.draw(draw_ctx));

    // A click on a shared row scrolls to the last mark's item. The thumb moves onto the mark.
    bars.scroll_view.scroll.vertical_offset = 1;
    bars.scroll_view.scroll.pending_lines = 3;
    try press(&bars, 4);
    try std.testing.expectEqual(50, bars.scroll_view.scroll.top);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.vertical_offset);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.pending_lines);
    try expectTrack("a...#.d..e", try bars.draw(draw_ctx));
    try std.testing.expectEqual(50, bars.scroll_view.scroll.top);

    // A press on the thumb starts a drag, also above a mark.
    try press(&bars, 4);
    try std.testing.expect(bars.is_dragging_vertical_thumb);
    try std.testing.expectEqual(50, bars.scroll_view.scroll.top);
    bars.endVerticalDrag();
    bars.is_hovering_vertical_thumb = false;

    // A click beside the marks moves one page.
    try press(&bars, 5);
    try std.testing.expectEqual(10, bars.scroll_view.scroll.pending_lines);
    _ = try bars.draw(draw_ctx);
    try std.testing.expectEqual(55, bars.scroll_view.scroll.top);

    // A click on a mark in the last page shows the end of the content.
    try press(&bars, 9);
    try expectTrack("a...c.d..#", try bars.draw(draw_ctx));
    try std.testing.expectEqual(95, bars.scroll_view.scroll.top);

    // A click on a mark above the thumb also scrolls to its item.
    try press(&bars, 4);
    try std.testing.expectEqual(50, bars.scroll_view.scroll.top);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.pending_lines);

    // The track ends above the horizontal bar.
    bars.draw_horizontal_scrollbar = true;
    const short_track = (try bars.draw(draw_ctx)).children[1].surface;
    try std.testing.expectEqual(9, short_track.size.height);
    try std.testing.expectEqualStrings("e", short_track.readCell(0, 8).char.grapheme);
    try press(&bars, 8);
    try std.testing.expectEqual(99, bars.scroll_view.scroll.top);
    bars.draw_horizontal_scrollbar = false;

    // Pending rows move the marks.
    bars.scroll_view.scroll = .{ .top = 95 };
    bars.scroll_view.pending_before = 200;
    try expectTrack("....a.cd.#", try bars.draw(draw_ctx));
    bars.scroll_view.pending_before = 0;

    // Marks in the pending rows. The thumb moves over 9 rows as the content moves over 790.
    const MarkClicks = struct {
        bars: *ScrollBars,
        last: ?usize = null,
        top: u32 = 0,

        const Self = @This();

        fn onMarkClick(userdata: ?*anyopaque, _: *vxfw.EventContext, index: usize) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(userdata));
            self.last = index;
            self.top = self.bars.scroll_view.scroll.top;
        }
    };
    var clicks: MarkClicks = .{ .bars = &bars };
    const pending_marks = [_]Mark{
        markPosition(.{ .before = -1 }, "a"),
        markPosition(.{ .before = 0.5 }, "b"),
        mark(0, "c"),
        markPosition(.{ .after = 0.5 }, "d"),
        markPosition(.{ .after = 2 }, "e"),
    };
    bars.marks = &pending_marks;
    bars.scroll_view.pending_before = 200;
    bars.scroll_view.pending_after = 400;
    bars.scroll_view.scroll = .{ .top = 60, .vertical_offset = 1 };
    try expectTrack("abc#..d..e", try bars.draw(draw_ctx));

    // Without a callback, a click on a pending mark shows the nearest loaded rows.
    try press(&bars, 1);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.top);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.vertical_offset);
    try press(&bars, 6);
    try std.testing.expectEqual(95, bars.scroll_view.scroll.top);

    // With a callback, a click on a pending mark leaves the view in place.
    bars.onMarkClick = MarkClicks.onMarkClick;
    bars.userdata = &clicks;
    bars.scroll_view.scroll = .{ .top = 60, .vertical_offset = 1 };
    _ = try bars.draw(draw_ctx);
    for ([_]usize{ 1, 3 }, [_]i16{ 1, 6 }) |index, row| {
        try press(&bars, row);
        try std.testing.expectEqual(index, clicks.last);
        try std.testing.expectEqual(60, bars.scroll_view.scroll.top);
        try std.testing.expectEqual(1, bars.scroll_view.scroll.vertical_offset);
    }

    // A click on a loaded mark scrolls before the callback.
    try press(&bars, 2);
    try std.testing.expectEqual(2, clicks.last);
    try std.testing.expectEqual(0, clicks.top);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.top);

    // A click beside the marks does not call the callback.
    clicks.last = null;
    try press(&bars, 8);
    try std.testing.expectEqual(null, clicks.last);

    // A pending mark needs pending rows on its side.
    bars.scroll_view.pending_after = 0;
    bars.scroll_view.scroll = .{ .top = 95 };
    try expectTrack("a.b.c....#", try bars.draw(draw_ctx));
    bars.scroll_view.pending_before = 0;
    try expectTrack("c........#", try bars.draw(draw_ctx));
    bars.marks = &marks;
    bars.onMarkClick = null;
    bars.userdata = null;

    // Without row positions, there are no marks to draw or click.
    bars.scroll_view.scroll = .{};
    bars.scroll_view.heights = null;
    bars.estimated_content_height = 200;
    try expectTrack("#.........", try bars.draw(draw_ctx));
    try press(&bars, 4);
    try std.testing.expectEqual(0, bars.scroll_view.scroll.top);
    try std.testing.expectEqual(10, bars.scroll_view.scroll.pending_lines);

    var cache: ScrollView.RowCache = .init(std.testing.allocator);
    defer cache.deinit();
    cache.mode = .eager;
    bars.scroll_view.scroll = .{};
    bars.scroll_view.row_cache = &cache;
    try expectTrack("#...c.d..e", try bars.draw(draw_ctx));

    // A click on a mark after a last item taller than the view shows the item's last rows.
    const TallItem = struct {
        fn rowsBefore(_: *const anyopaque, idx: u32, _: u16) u32 {
            return idx * 100;
        }
    };
    const after_mark = [_]Mark{markPosition(.{ .after = 1 }, "a")};
    var one_item_bars: ScrollBars = .{
        .scroll_view = .{
            .children = .{ .slice = items[0..1] },
            .heights = .{ .userdata = &items, .rowsBeforeFn = TallItem.rowsBefore },
            .pending_after = 100,
        },
        .draw_horizontal_scrollbar = false,
        .marks = &after_mark,
    };
    _ = try one_item_bars.draw(draw_ctx);
    try press(&one_item_bars, 9);
    try std.testing.expectEqual(0, one_item_bars.scroll_view.scroll.top);
    try std.testing.expectEqual(90, one_item_bars.scroll_view.scroll.vertical_offset);

    // Loaded rows that do not fill the view stay at its top.
    one_item_bars.scroll_view.heights.?.rowsBeforeFn = TwoRows.rowsBefore;
    one_item_bars.scroll_view.scroll = .{};
    _ = try one_item_bars.draw(draw_ctx);
    try press(&one_item_bars, 9);
    try std.testing.expectEqual(0, one_item_bars.scroll_view.scroll.top);
    try std.testing.expectEqual(0, one_item_bars.scroll_view.scroll.vertical_offset);

    // Content that fits the view has no track.
    bars.scroll_view.children = .{ .slice = items[0..5] };
    const surface = try bars.draw(draw_ctx);
    try std.testing.expectEqual(1, surface.children.len);
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
