const std = @import("std");
const fmt = std.fmt;
const math = std.math;

const Cell = @import("Cell.zig");
const kitty = @import("graphics/kitty.zig");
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

pub const Placement = struct {
    img_id: u32,
    options: Image.DrawOptions,
    /// Set in each cell of an image drawn with Unicode placeholders
    placeholder: ?struct { row: u16, col: u16 } = null,

    /// The placement id of the virtual placement behind placeholder cells
    pub fn virtualId(self: Placement) u32 {
        const size = self.options.size orelse return placeholderId(0, 0);
        return placeholderId(size.rows orelse 0, size.cols orelse 0);
    }

    /// The columns from `start` to `end` of a placement with a size, or null if they can't be drawn
    /// alone
    pub fn columns(self: Placement, start: usize, end: usize) ?Placement {
        var out = self;
        if (out.options.clip_region) |*clip| {
            const cols: usize = out.options.size.?.cols.?;
            const width: usize = clip.width orelse return null;
            const left = start * width / cols;
            const right = end * width / cols;
            if (left == right) return null;
            clip.x = @intCast((clip.x orelse 0) + left);
            clip.width = @intCast(right - left);
        } else if (out.options.scale != .fill) return null;
        out.options.size.?.cols = @intCast(end - start);
        return out;
    }

    /// The rows from `start` to `end` of a placement with a size, or null if they can't be drawn alone
    fn rowRange(self: Placement, start: usize, end: usize) ?Placement {
        var out = self;
        if (out.options.clip_region) |*clip| {
            const rows: usize = out.options.size.?.rows.?;
            const height: usize = clip.height orelse return null;
            const top = start * height / rows;
            const bottom = end * height / rows;
            if (top == bottom) return null;
            clip.y = @intCast((clip.y orelse 0) + top);
            clip.height = @intCast(bottom - top);
        } else if (out.options.scale != .fill) return null;
        out.options.size.?.rows = @intCast(end - start);
        return out;
    }

    /// The part of a placement with a size that covers `rows` rows and `cols` columns, starting
    /// `row` and `col` cells from its top left. Returns null if the part can't be drawn alone.
    pub fn crop(self: Placement, row: usize, col: usize, rows: usize, cols: usize) ?Placement {
        const size = self.options.size orelse return null;
        var out = self;
        if (rows != size.rows orelse 1) out = out.rowRange(row, row + rows) orelse return null;
        if (cols != size.cols orelse 1) out = out.columns(col, col + cols) orelse return null;
        return out;
    }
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
    /// the vertical stacking order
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
    if (opts.placeholder or win.screen.image_placeholders) return self.drawPlaceholder(win, p_opts);
    const p: Placement = .{
        .img_id = self.id,
        .options = p_opts,
    };
    win.writeCell(0, 0, .{ .image = p });
}

fn drawPlaceholder(self: Image, win: Window, opts: DrawOptions) !void {
    const size = try self.placeholderSize(win, opts);
    var p_opts = opts;
    p_opts.size = .{ .rows = size.rows, .cols = size.cols };
    const anchor: Placement = .{ .img_id = self.id, .options = p_opts };
    const style: Cell.Style = .{
        .fg = rgb(self.id),
        .ul = rgb(anchor.virtualId()),
    };
    for (0..size.rows) |row| {
        for (0..size.cols) |col| {
            var p = anchor;
            p.placeholder = .{ .row = @intCast(row), .col = @intCast(col) };
            win.writeCell(@intCast(col), @intCast(row), .{
                .char = .{ .grapheme = placeholder_char, .width = 1 },
                .style = style,
                .image = p,
            });
        }
    }
}

/// The placement id of an image drawn with Unicode placeholders at this
/// size. Each size gets its own, so one image can show at several sizes. Bit
/// 23 keeps these ids apart from the renderer's per-cell placement ids, and
/// the id still fits in the 24-bit underline color.
pub fn placeholderId(rows: u16, cols: u16) u32 {
    return 1 << 23 | (@as(u32, rows) & 0x3fff) << 9 | (cols & 0x1ff);
}

const placeholder_char = fmt.comptimePrint("{u}", .{kitty.placeholder});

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
