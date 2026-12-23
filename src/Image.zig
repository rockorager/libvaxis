const std = @import("std");
const math = std.math;

const Cell = @import("Cell.zig");
const kitty = @import("graphics/kitty.zig");
const ImageList = @import("ImageList.zig");
const Window = @import("Window.zig");

const Image = @This();

pub const Source = union(enum) {
    path: []const u8,
    mem: []const u8,
};

pub const TransmitFormat = enum {
    rgb,
    rgba,
    png,
};

pub const TransmitMedium = enum {
    file,
    temp_file,
    shared_mem,
};

pub const CellSize = struct {
    rows: u16,
    cols: u16,
};

pub const DrawOptions = struct {
    /// an offset into the top left cell, in pixels, with where to place the
    /// origin of the image. These must be less than the pixel size of a single
    /// cell
    pixel_offset: ?struct {
        x: u16,
        y: u16,
    } = null,
    /// the vertical stacking order. Images with the same z-index are drawn in
    /// the order of the calls.
    /// < 0: Drawn beneath text
    /// < -1_073_741_824: Drawn beneath "default" background cells
    z_index: ?i32 = null,
    /// A clip region of the source image to draw.
    clip_region: ?struct {
        x: ?u16 = null,
        y: ?u16 = null,
        width: ?u16 = null,
        height: ?u16 = null,
    } = null,
    /// Draw with Unicode placeholders: text cells the terminal shows as the
    /// image, which scroll and clip with the text and pass through programs
    /// such as tmux. Check caps.kitty_graphics_features.placeholders first.
    /// The cells hold the image id in a truecolor fg color, so the terminal
    /// needs truecolor. The cells get the default background.
    /// pixel_offset, z_index and clip_region do not apply. Inside tmux,
    /// images always draw this way.
    placeholder: bool = false,
    /// Scaling to apply to the Image
    scale: enum {
        /// no scaling applied. the image may extend beyond the window
        none,
        /// Stretch / shrink the image to fill the window
        fill,
        /// Scale the image to fit the window, maintaining aspect ratio
        fit,
        /// Scale the image to fit the window, only if needed.
        contain,
    } = .none,
    /// the size to render the image. Generally you will not need to use this
    /// field, and should prefer to use scale. `draw` will fill in this field with
    /// the correct values if a scale method is applied.
    size: ?struct {
        rows: ?u16 = null,
        cols: ?u16 = null,
    } = null,
};

/// unique identifier for this image. This will be managed by the screen.
/// 0 while the terminal has not yet replied with the id for `number`.
id: u32,
/// The image number (I) sent with the image, or 0 for none
number: u32 = 0,

/// width in pixels
width: u16,
/// height in pixels
height: u16,

/// Construct an image placement value for an image id already known to the
/// terminal (used by stable foreign-function interfaces and custom transports).
pub fn init(id: u32, width: u16, height: u16) Image {
    return .{ .id = id, .width = width, .height = height };
}

pub fn imageId(self: Image) u32 {
    return self.id;
}

/// Takes the image's id from the terminal's reply to its number. Returns
/// whether the reply was that reply.
pub fn resolve(self: *Image, reply: kitty.Status) bool {
    if (self.id != 0 or self.number == 0) return false;
    if (reply.image_number != self.number or reply.err != null) return false;
    self.id = reply.image_id;
    return true;
}

/// Draws nothing while the id is 0, as for an image waiting for its id
pub fn draw(self: Image, win: Window, opts: DrawOptions) !void {
    if (self.id == 0) return;
    var p_opts = opts;
    switch (opts.scale) {
        .none => {},
        .fill => {
            p_opts.size = .{
                .rows = win.height,
                .cols = win.width,
            };
        },
        .fit,
        .contain,
        => contain: {
            // cell geometry
            const x_pix = win.screen.width_pix;
            const y_pix = win.screen.height_pix;
            const w = win.screen.width;
            const h = win.screen.height;

            const pix_per_col = try math.divCeil(usize, x_pix, w);
            const pix_per_row = try math.divCeil(usize, y_pix, h);

            const win_width_pix = pix_per_col * win.width;
            const win_height_pix = pix_per_row * win.height;

            const fit_x: bool = if (win_width_pix >= self.width) true else false;
            const fit_y: bool = if (win_height_pix >= self.height) true else false;

            // Does the image fit with no scaling?
            if (opts.scale == .contain and fit_x and fit_y) break :contain;

            // Does the image require vertical scaling?
            if (fit_x and !fit_y)
                p_opts.size = .{
                    .rows = win.height,
                }

                    // Does the image require horizontal scaling?
            else if (!fit_x and fit_y)
                p_opts.size = .{
                    .cols = win.width,
                }
            else if (!fit_x and !fit_y) {
                const diff_x = self.width - win_width_pix;
                const diff_y = self.height - win_height_pix;
                // The width difference is larger than the height difference.
                // Scale by width
                if (diff_x > diff_y)
                    p_opts.size = .{
                        .cols = win.width,
                    }
                else
                    // The height difference is larger than the width difference.
                    // Scale by height
                    p_opts.size = .{
                        .rows = win.height,
                    };
            } else {
                std.debug.assert(opts.scale == .fit);
                std.debug.assert(win_width_pix >= self.width);
                std.debug.assert(win_height_pix >= self.height);

                // Fits in both directions. Find the closer direction
                const diff_x = win_width_pix - self.width;
                const diff_y = win_height_pix - self.height;
                // The width is closer in dimension. Scale by that
                if (diff_x < diff_y)
                    p_opts.size = .{
                        .cols = win.width,
                    }
                else
                    p_opts.size = .{
                        .rows = win.height,
                    };
            }
        },
    }
    const placeholder = opts.placeholder or win.screen.image_placeholders;
    const size: CellSize = if (placeholder)
        try self.placeholderSize(win, p_opts)
    else
        self.drawnSize(win, p_opts);
    const want = p_opts.size orelse @as(@TypeOf(p_opts.size.?), .{});
    const clip = p_opts.clip_region orelse @as(@TypeOf(p_opts.clip_region.?), .{});
    const x = clip.x orelse 0;
    const y = clip.y orelse 0;
    try win.addImage(.{
        .img_id = self.id,
        .rows = size.rows,
        .cols = size.cols,
        .source = .{
            .x = x,
            .y = y,
            .width = clip.width orelse self.width -| x,
            .height = clip.height orelse self.height -| y,
        },
        .whole = p_opts.clip_region == null,
        .sizing = if (placeholder or want.rows != null and want.cols != null)
            .cells
        else if (want.rows != null)
            .rows
        else if (want.cols != null)
            .cols
        else
            .natural,
        .cell_size = .{
            .width = if (win.screen.width == 0) 0 else win.screen.width_pix / win.screen.width,
            .height = if (win.screen.height == 0) 0 else win.screen.height_pix / win.screen.height,
        },
        .offset = if (p_opts.pixel_offset) |o| .{ .x = o.x, .y = o.y } else .{},
        .z_index = p_opts.z_index orelse 0,
        .placeholder = placeholder,
    });
}

/// An entry that stretches the whole image over `cols` columns and `rows` rows
pub fn entry(self: Image, col: i32, row: i32, cols: u16, rows: u16) ImageList.Entry {
    return .{
        .img_id = self.id,
        .row = row,
        .col = col,
        .rows = rows,
        .cols = cols,
        .source = .{ .width = self.width, .height = self.height },
        .whole = true,
    };
}

/// The cells covered by the image. Without the terminal's size in pixels, a side that `opts.size`
/// leaves out is one cell.
fn drawnSize(self: Image, win: Window, opts: DrawOptions) CellSize {
    const want = opts.size orelse @as(@TypeOf(opts.size.?), .{});
    if (want.rows != null and want.cols != null) return .{ .rows = want.rows.?, .cols = want.cols.? };
    const unknown: CellSize = .{ .rows = want.rows orelse 1, .cols = want.cols orelse 1 };
    if (win.screen.width == 0 or win.screen.height == 0) return unknown;
    const cell_width: u64 = win.screen.width_pix / win.screen.width;
    const cell_height: u64 = win.screen.height_pix / win.screen.height;
    const clip = opts.clip_region orelse @as(@TypeOf(opts.clip_region.?), .{});
    const width: u64 = clip.width orelse self.width -| (clip.x orelse 0);
    const height: u64 = clip.height orelse self.height -| (clip.y orelse 0);
    if (cell_width == 0 or cell_height == 0 or width == 0 or height == 0) return unknown;
    const offset = opts.pixel_offset orelse @as(@TypeOf(opts.pixel_offset.?), .{ .x = 0, .y = 0 });
    if (want.rows) |rows| return .{ .rows = rows, .cols = cellsFor(width * rows * cell_height, height * cell_width) };
    if (want.cols) |cols| return .{ .rows = cellsFor(height * cols * cell_width, width * cell_height), .cols = cols };
    return .{
        .rows = cellsFor(height + offset.y, cell_height),
        .cols = cellsFor(width + offset.x, cell_width),
    };
}

fn cellsFor(pixels: u64, cell: u64) u16 {
    return @intCast(@min(math.maxInt(u16), math.divCeil(u64, pixels, cell) catch unreachable));
}

/// The cell for a Unicode placeholder at `row` and `col` of an image. The text is in `buf`.
pub fn placeholderCell(shown: *const ImageList.Entry, row: u16, col: u16, buf: *[16]u8) Cell {
    var w: std.Io.Writer = .fixed(buf);
    kitty.writePlaceholder(&w, row, col, shown.img_id) catch unreachable;
    return .{
        .char = .{ .grapheme = w.buffered(), .width = 1 },
        .style = .{ .fg = rgb(shown.img_id), .ul = rgb(placeholderId(shown.rows, shown.cols)) },
    };
}

/// The placement id of an image drawn with Unicode placeholders at this
/// size. Each size gets its own, so one image can show at several sizes. Bit
/// 23 keeps these ids apart from the renderer's per-cell placement ids, and
/// the id still fits in the 24-bit underline color.
pub fn placeholderId(rows: u16, cols: u16) u32 {
    return 1 << 23 | (@as(u32, rows) & 0x3fff) << 9 | (cols & 0x1ff);
}

fn rgb(value: u32) Cell.Color {
    return .{ .rgb = .{ @truncate(value >> 16), @truncate(value >> 8), @truncate(value) } };
}

/// Fills in the rows or columns that `opts.size` leaves out, keeping the
/// image's shape. The diacritics give each side at most 297 cells.
fn placeholderSize(self: Image, win: Window, opts: DrawOptions) !CellSize {
    const want = opts.size orelse @as(@TypeOf(opts.size.?), .{});
    if (want.rows != null and want.cols != null) return checkPlaceholderSize(want.rows.?, want.cols.?);
    const natural = try self.cellSize(win);
    if (natural.rows == 0 or natural.cols == 0) return error.InvalidPlaceholderSize;
    if (want.rows) |rows| return checkPlaceholderSize(rows, scaleSide(natural.cols, rows, natural.rows));
    if (want.cols) |cols| return checkPlaceholderSize(scaleSide(natural.rows, cols, natural.cols), cols);
    return checkPlaceholderSize(natural.rows, natural.cols);
}

fn scaleSide(side: u16, num: u16, den: u16) u16 {
    const scaled = math.divCeil(u32, @as(u32, side) * num, den) catch unreachable;
    return @intCast(@min(scaled, math.maxInt(u16)));
}

fn checkPlaceholderSize(rows: u16, cols: u16) !CellSize {
    const max = kitty.placeholder_diacritics.len;
    if (rows == 0 or cols == 0 or rows > max or cols > max) return error.InvalidPlaceholderSize;
    return .{ .rows = rows, .cols = cols };
}

/// the size of the image, in cells
pub fn cellSize(self: Image, win: Window) !CellSize {
    // cell geometry
    const x_pix = win.screen.width_pix;
    const y_pix = win.screen.height_pix;
    const w = win.screen.width;
    const h = win.screen.height;

    const pix_per_col = try math.divCeil(u16, x_pix, w);
    const pix_per_row = try math.divCeil(u16, y_pix, h);

    const cell_width = math.divCeil(u16, self.width, pix_per_col) catch 0;
    const cell_height = math.divCeil(u16, self.height, pix_per_row) catch 0;
    return .{
        .rows = cell_height,
        .cols = cell_width,
    };
}

test {
    std.testing.refAllDecls(@This());
}

test "resolve takes the id from the reply to its number" {
    var img: Image = .{ .id = 0, .number = 7, .width = 1, .height = 1 };
    try std.testing.expect(!img.resolve(.{ .image_id = 99, .image_number = 8 }));
    try std.testing.expect(!img.resolve(.{ .image_id = 99, .image_number = 7, .err = .invalid }));
    try std.testing.expectEqual(0, img.id);
    try std.testing.expect(img.resolve(.{ .image_id = 99, .image_number = 7 }));
    try std.testing.expectEqual(99, img.id);
    try std.testing.expect(!img.resolve(.{ .image_id = 100, .image_number = 7 }));
    try std.testing.expectEqual(99, img.id);
}
