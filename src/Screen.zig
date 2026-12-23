const std = @import("std");
const assert = std.debug.assert;

const Cell = @import("Cell.zig");
const Method = @import("gwidth.zig").Method;
const ImageList = @import("ImageList.zig");
const Winsize = @import("main.zig").Winsize;
const MouseShape = @import("Mouse.zig").Shape;
const Palette = @import("Palette.zig");

const Screen = @This();
pub const Cursor = struct { row: u16 = 0, col: u16 = 0 };

pub const SecondaryCursor = struct {
    row: u16,
    col: u16,
    shape: Shape = .follow,

    pub const Shape = enum(u8) {
        block = 1,
        beam = 2,
        underline = 3,
        /// The main cursor's shape
        follow = 29,
    };
};

width: u16 = 0,
height: u16 = 0,

width_pix: u16 = 0,
height_pix: u16 = 0,

buf: []Cell = &.{},
/// The images over the cells. Writing a cell hides the part of an image below it. After changing
/// `buf` directly, call `images.hide`.
images: ImageList = .{},

cursor: Cursor = .{},
cursor_vis: bool = false,
cursor_secondary: std.ArrayList(SecondaryCursor) = .empty,

width_method: Method = .wcwidth,

/// Draw every image with Unicode placeholders
image_placeholders: bool = false,

/// The terminal's colors, for blending. Empty if the terminal can't show RGB colors.
palette: Palette = .{},

mouse_shape: MouseShape = .default,
cursor_shape: Cell.CursorShape = .default,

pub fn init(alloc: std.mem.Allocator, winsize: Winsize) std.mem.Allocator.Error!Screen {
    const w = winsize.cols;
    const h = winsize.rows;
    const self: Screen = .{
        .buf = try alloc.alloc(Cell, @as(usize, @intCast(w)) * h),
        .width = w,
        .height = h,
        .width_pix = winsize.x_pixel,
        .height_pix = winsize.y_pixel,
        .images = .{ .alloc = alloc },
    };
    const base_cell: Cell = .{};
    @memset(self.buf, base_cell);
    return self;
}

pub fn deinit(self: *Screen, alloc: std.mem.Allocator) void {
    alloc.free(self.buf);
    self.images.deinit();
    self.cursor_secondary.deinit(alloc);
    self.* = undefined;
}

/// writes a cell to a location. 0 indexed
pub fn writeCell(self: *Screen, col: u16, row: u16, cell: Cell) void {
    if (cell.transparent or
        col >= self.width or
        row >= self.height)
        return;
    const i = (@as(usize, @intCast(row)) * self.width) + col;
    assert(i < self.buf.len);
    self.buf[i] = cell;
    // A wide character also covers the next cell
    self.images.hide(i, @min(i + @max(1, cell.char.width), (@as(usize, row) + 1) * self.width));
}

pub fn readCell(self: *const Screen, col: u16, row: u16) ?Cell {
    if (col >= self.width or
        row >= self.height)
        return null;
    const i = (@as(usize, @intCast(row)) * self.width) + col;
    assert(i < self.buf.len);
    return self.buf[i];
}

/// Draws an image over the current cells and images
pub fn addImage(self: *Screen, entry: ImageList.Entry) std.mem.Allocator.Error!void {
    try self.images.add(self.buf.len, entry);
}

pub fn clear(self: *Screen) void {
    @memset(self.buf, .{});
    self.images.clear();
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}

test {
    std.testing.refAllDecls(@This());
}
