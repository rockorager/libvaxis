const std = @import("std");
const assert = std.debug.assert;

const Cell = @import("Cell.zig");
const CursorShape = Cell.CursorShape;
const Style = @import("Cell.zig").Style;
const Image = @import("Image.zig");
const MouseShape = @import("Mouse.zig").Shape;
const StackedImages = @import("StackedImages.zig");

const log = std.log.scoped(.vaxis);

const InternalScreen = @This();

pub const InternalCell = struct {
    char: std.ArrayList(u8) = .empty,
    style: Style = .{},
    uri: std.ArrayList(u8) = .empty,
    uri_id: std.ArrayList(u8) = .empty,
    // if we got skipped because of a wide character
    skipped: bool = false,
    default: bool = true,

    // If we should skip rendering *this* round due to being printed over previously (from a scaled
    // cell, for example)
    skip: bool = false,

    scale: Cell.Scale = .{},

    /// The placed image's id, or 0 for none
    image_id: u32 = 0,
    image_options: u64 = 0,
    /// The terminal may have deleted this cell's placement
    image_stale: bool = false,
    /// The virtual placement behind a Unicode placeholder cell, or 0 for none
    virtual_id: u32 = 0,

    /// The image id and virtual placement id, or 0 for none
    pub fn virtualKey(self: *const InternalCell) u64 {
        if (self.image_id == 0 or self.virtual_id == 0) return 0;
        return @as(u64, self.image_id) << 32 | self.virtual_id;
    }

    pub fn eql(self: *const InternalCell, cell: *const Cell) bool {
        const image_id = if (cell.image) |img| img.img_id else 0;
        if (self.image_id != image_id or self.image_stale) return false;
        if (image_id != 0 and self.image_options != optionsHash(cell.image.?)) return false;

        // fastpath when both cells are default
        if (self.default and cell.default) return true;

        return eqlBytes(self.char.items, cell.char.grapheme) and
            Style.eql(self.style, cell.style) and
            eqlBytes(self.uri.items, cell.link.uri) and
            eqlBytes(self.uri_id.items, cell.link.params);
    }
};

fn optionsHash(img: Image.Placement) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&hasher, img.options);
    std.hash.autoHash(&hasher, img.placeholder);
    return hasher.final();
}

/// Render compares every cell on every frame. Most graphemes are one byte, and most cells have no
/// link, so those cases skip the call to `std.mem.eql`.
inline fn eqlBytes(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    return switch (a.len) {
        0 => true,
        1 => a[0] == b[0],
        else => std.mem.eql(u8, a, b),
    };
}

arena: *std.heap.ArenaAllocator,
width: u16 = 0,
height: u16 = 0,

buf: []InternalCell,
/// One row of scratch cells for `scrollRows`.
spare_row: []InternalCell,
/// Hashes of the text of each row of `buf`, when `row_hashes_known`, and scratch for the hashes of
/// the next frame. Render uses them only to choose rows to scroll, so a stale hash costs only extra
/// drawing.
row_hashes: []u64,
next_row_hashes: []u64,
row_hashes_known: bool = false,

/// The images last drawn over other images
stacked: StackedImages = .{},

/// Whether a cell can have `skip` set
has_skips: bool = false,

/// Keys of the virtual placements sent on the alternate screen
virtuals: std.ArrayList(u64) = .empty,

cursor_vis: bool = false,
cursor_shape: CursorShape = .default,

mouse_shape: MouseShape = .default,

/// sets each cell to the default cell
pub fn init(gpa: std.mem.Allocator, w: u16, h: u16) !InternalScreen {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = .init(gpa);
    errdefer arena.deinit();
    var screen: InternalScreen = .{
        .arena = arena,
        .buf = try arena.allocator().alloc(InternalCell, @as(usize, @intCast(w)) * h),
        .spare_row = try arena.allocator().alloc(InternalCell, w),
        .row_hashes = try arena.allocator().alloc(u64, h),
        .next_row_hashes = try arena.allocator().alloc(u64, h),
    };
    for (screen.buf, 0..) |_, i| {
        screen.buf[i] = .{
            .char = try .initCapacity(arena.allocator(), 1),
            .uri = .empty,
            .uri_id = .empty,
        };
        screen.buf[i].char.appendAssumeCapacity(' ');
    }
    screen.width = w;
    screen.height = h;
    return screen;
}

pub fn deinit(self: *InternalScreen, alloc: std.mem.Allocator) void {
    self.arena.deinit();
    alloc.destroy(self.arena);
    self.* = undefined;
}

/// Moves rows `top` to `bottom` up by `n` rows, or down when `n` is negative, as a terminal scrolls
/// a region. Rows moved in from outside the region are blank. `n` must be smaller than the region.
pub fn scrollRows(self: *InternalScreen, top: u16, bottom: u16, n: i32) void {
    const width: usize = self.width;
    const region = self.buf[top * width .. (@as(usize, bottom) + 1) * width];
    const rows = @as(usize, bottom) - top + 1;
    assert(n != 0);
    assert(@abs(n) < rows);
    const shift: usize = if (n > 0) @intCast(n) else rows - @abs(n);
    // Each cycle moves rows to the row `shift` above them, wrapping around.
    const spare = self.spare_row;
    const cycles = std.math.gcd(rows, shift);
    for (0..cycles) |start| {
        @memcpy(spare, region[start * width ..][0..width]);
        var row = start;
        while (true) {
            const from = (row + shift) % rows;
            if (from == start) break;
            @memcpy(region[row * width ..][0..width], region[from * width ..][0..width]);
            row = from;
        }
        @memcpy(region[row * width ..][0..width], spare);
    }
    const moved = @abs(n) * width;
    const blank = if (n > 0) region[region.len - moved ..] else region[0..moved];
    for (blank) |*cell| {
        cell.char.clearRetainingCapacity();
        cell.char.appendAssumeCapacity(' ');
        cell.uri.clearRetainingCapacity();
        cell.uri_id.clearRetainingCapacity();
        cell.style = .{};
        cell.default = true;
        cell.skipped = false;
        cell.skip = false;
        cell.scale = .{};
        cell.image_id = 0;
        cell.image_options = 0;
        cell.image_stale = false;
        cell.virtual_id = 0;
    }
}

/// Adds a virtual placement's key, unless `virtuals` has it already.
pub fn addVirtual(self: *InternalScreen, key: u64) void {
    if (std.mem.findScalar(u64, self.virtuals.items, key) != null) return;
    self.virtuals.append(self.arena.allocator(), key) catch |err| {
        log.warn("couldn't track virtual placement: {t}", .{err});
    };
}

/// writes a cell to a location. 0 indexed
pub fn writeCell(
    self: *InternalScreen,
    col: u16,
    row: u16,
    cell: Cell,
) void {
    if (self.width <= col) {
        // column out of bounds
        return;
    }
    if (self.height <= row) {
        // height out of bounds
        return;
    }
    const i = (@as(usize, @intCast(row)) * self.width) + col;
    assert(i < self.buf.len);
    setBytes(&self.buf[i].char, self.arena.allocator(), cell.char.grapheme) catch |err| {
        log.warn("couldn't write grapheme: {t}", .{err});
    };
    setBytes(&self.buf[i].uri, self.arena.allocator(), cell.link.uri) catch |err| {
        log.warn("couldn't write uri: {t}", .{err});
    };
    setBytes(&self.buf[i].uri_id, self.arena.allocator(), cell.link.params) catch |err| {
        log.warn("couldn't write uri_id: {t}", .{err});
    };
    self.buf[i].style = cell.style;
    self.buf[i].default = cell.default;
    self.buf[i].image_id = if (cell.image) |img| img.img_id else 0;
    self.buf[i].image_options = if (cell.image) |img| optionsHash(img) else 0;
    self.buf[i].image_stale = false;
    self.buf[i].virtual_id = if (cell.image) |img|
        if (img.placeholder != null) img.virtualId() else 0
    else
        0;
}

/// Replaces a cached cell string. The list grows to a power of two, not by
/// ArrayList's policy, which adds a cache line: the arena never frees the old
/// block, so each cell that outgrew its first byte held ~64 unused bytes. On
/// error the string is left empty, which no frame matches, so the cell redraws.
fn setBytes(list: *std.ArrayList(u8), arena: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!void {
    list.clearRetainingCapacity();
    if (bytes.len > list.capacity) {
        try list.ensureTotalCapacityPrecise(arena, std.math.ceilPowerOfTwo(usize, bytes.len) catch bytes.len);
    }
    list.appendSliceAssumeCapacity(bytes);
}

pub fn readCell(self: *InternalScreen, col: u16, row: u16) ?Cell {
    if (self.width <= col) {
        // column out of bounds
        return null;
    }
    if (self.height <= row) {
        // height out of bounds
        return null;
    }
    const i = (row * self.width) + col;
    assert(i < self.buf.len);
    const cell = self.buf[i];
    return .{
        .char = .{ .grapheme = cell.char.items },
        .style = cell.style,
        .link = .{
            .uri = cell.uri.items,
            .params = cell.uri_id.items,
        },
        .default = cell.default,
    };
}

test "InternalScreen: out-of-bounds read/write are ignored" {
    var screen: InternalScreen = try .init(std.testing.allocator, 2, 2);
    defer screen.deinit(std.testing.allocator);

    const sentinel: Cell = .{ .char = .{ .grapheme = "A", .width = 1 } };
    screen.writeCell(0, 1, sentinel);

    const oob_cell: Cell = .{ .char = .{ .grapheme = "X", .width = 1 } };
    screen.writeCell(2, 0, oob_cell);
    const read_back = screen.readCell(0, 1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("A", read_back.char.grapheme);
    try std.testing.expect(screen.readCell(2, 0) == null);
}

test {
    std.testing.refAllDecls(@This());
}
