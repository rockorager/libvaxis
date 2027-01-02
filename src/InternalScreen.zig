const std = @import("std");
const assert = std.debug.assert;

const Cell = @import("Cell.zig");
const CursorShape = Cell.CursorShape;
const Style = @import("Cell.zig").Style;
const ImageList = @import("ImageList.zig");
const MouseShape = @import("Mouse.zig").Shape;

const log = std.log.scoped(.vaxis);

const InternalScreen = @This();

pub const InternalCell = struct {
    /// The grapheme when `short_len` is not `long`
    short: [15]u8 = @splat(' '),
    short_len: u8 = 1,
    /// Strings that few cells have. Kept for reuse once allocated.
    extra: ?*Extra = null,
    style: Style = .{},
    // if we got skipped because of a wide character
    skipped: bool = false,
    default: bool = true,

    // If we should skip rendering *this* round due to being printed over previously (from a scaled
    // cell, for example)
    skip: bool = false,

    scale: Cell.Scale = .{},

    /// The id of the image shown by a Unicode placeholder cell, or 0 for none
    image_id: u32 = 0,
    /// The terminal may have deleted this cell's virtual placement
    image_stale: bool = false,
    /// The virtual placement behind a Unicode placeholder cell, or 0 for none
    virtual_id: u32 = 0,

    const long = std.math.maxInt(u8);

    const Extra = struct {
        /// The grapheme when `short_len` is `long`
        grapheme: std.ArrayList(u8) = .empty,
        uri: std.ArrayList(u8) = .empty,
        params: std.ArrayList(u8) = .empty,
    };

    pub fn grapheme(self: *const InternalCell) []const u8 {
        return if (self.short_len == long) self.extra.?.grapheme.items else self.short[0..self.short_len];
    }

    inline fn graphemeEql(self: *const InternalCell, bytes: []const u8) bool {
        if (self.short_len == 1) return bytes.len == 1 and bytes[0] == self.short[0];
        return std.mem.eql(u8, self.grapheme(), bytes);
    }

    pub fn link(self: *const InternalCell) Cell.Hyperlink {
        const extra = self.extra orelse return .{};
        return .{ .uri = extra.uri.items, .params = extra.params.items };
    }

    /// On error the grapheme is left empty, which no frame matches, so the cell redraws.
    fn setGrapheme(
        self: *InternalCell,
        arena: std.mem.Allocator,
        bytes: []const u8,
    ) std.mem.Allocator.Error!void {
        self.short_len = 0;
        if (bytes.len <= self.short.len) {
            @memcpy(self.short[0..bytes.len], bytes);
            self.short_len = @intCast(bytes.len);
            return;
        }
        const extra = try self.ensureExtra(arena);
        try setBytes(&extra.grapheme, arena, bytes);
        self.short_len = long;
    }

    fn setLink(
        self: *InternalCell,
        arena: std.mem.Allocator,
        new: Cell.Hyperlink,
    ) std.mem.Allocator.Error!void {
        if (self.extra == null and new.uri.len == 0 and new.params.len == 0) return;
        const extra = try self.ensureExtra(arena);
        extra.uri.clearRetainingCapacity();
        extra.params.clearRetainingCapacity();
        try setBytes(&extra.uri, arena, new.uri);
        try setBytes(&extra.params, arena, new.params);
    }

    fn ensureExtra(self: *InternalCell, arena: std.mem.Allocator) std.mem.Allocator.Error!*Extra {
        if (self.extra) |extra| return extra;
        const extra = try arena.create(Extra);
        extra.* = .{};
        self.extra = extra;
        return extra;
    }

    /// The image id and virtual placement id, or 0 for none
    pub fn virtualKey(self: *const InternalCell) u64 {
        if (self.image_id == 0 or self.virtual_id == 0) return 0;
        return @as(u64, self.image_id) << 32 | self.virtual_id;
    }

    pub fn eql(self: *const InternalCell, cell: *const Cell) bool {
        // fastpath when both cells are default
        if (self.default and cell.default) return true;

        if (!self.graphemeEql(cell.char.grapheme) or
            !Style.eql(self.style, cell.style) or
            !self.scale.eql(cell.scale)) return false;
        const extra = self.extra orelse return cell.link.uri.len == 0 and cell.link.params.len == 0;
        return eqlBytes(extra.uri.items, cell.link.uri) and eqlBytes(extra.params.items, cell.link.params);
    }
};

pub const Placed = struct {
    piece: ImageList.Piece,
    placement_id: u32,
    /// The terminal may have deleted it
    stale: bool = false,
    /// Whether the next frame keeps it
    kept: bool = false,
};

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

/// The image placements on screen
placements: std.ArrayList(Placed) = .empty,
/// Scratch for the placements of the next frame
next_placements: std.ArrayList(Placed) = .empty,
/// Scratch to match the placements of the next frame with those on screen: the first index in
/// `placements` of each piece and of each image, and for each index the next one like it
piece_heads: std.AutoHashMapUnmanaged(ImageList.Piece, usize) = .empty,
image_heads: std.AutoHashMapUnmanaged(u32, usize) = .empty,
placement_links: std.ArrayList(usize) = .empty,
last_placement_id: u32 = 0,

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
    @memset(screen.buf, .{});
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
        const extra = cell.extra;
        cell.* = .{ .extra = extra };
        if (extra) |strings| {
            strings.uri.clearRetainingCapacity();
            strings.params.clearRetainingCapacity();
        }
    }
}

/// Returns an id for a new placement. It stays below the ids of virtual placements.
pub fn nextPlacementId(self: *InternalScreen) u32 {
    self.last_placement_id = self.last_placement_id % ((1 << 23) - 1) + 1;
    return self.last_placement_id;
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
    self.buf[i].setGrapheme(self.arena.allocator(), cell.char.grapheme) catch |err| {
        log.warn("couldn't write grapheme: {t}", .{err});
    };
    self.buf[i].setLink(self.arena.allocator(), cell.link) catch |err| {
        log.warn("couldn't write link: {t}", .{err});
    };
    self.buf[i].style = cell.style;
    self.buf[i].default = cell.default;
    self.buf[i].scale = cell.scale;
    self.buf[i].image_id = 0;
    self.buf[i].image_stale = false;
    self.buf[i].virtual_id = 0;
}

/// Replaces a cached cell string. The list grows to a power of two, not by
/// ArrayList's policy, which adds a cache line: the arena never frees the old
/// block. On error the string is left empty, which no frame matches, so the cell redraws.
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
    const cell = &self.buf[i];
    return .{
        .char = .{ .grapheme = cell.grapheme() },
        .style = cell.style,
        .link = cell.link(),
        .default = cell.default,
    };
}

test "InternalScreen: cells keep long graphemes and links" {
    var screen: InternalScreen = try .init(std.testing.allocator, 1, 2);
    defer screen.deinit(std.testing.allocator);

    const family = "👨‍👩‍👧‍👦";
    const link: Cell.Hyperlink = .{ .uri = "https://example.com", .params = "id=1" };
    const cells = [_]Cell{
        .{ .char = .{ .grapheme = family, .width = 2 }, .link = link },
        .{ .char = .{ .grapheme = family, .width = 2 } },
        .{ .char = .{ .grapheme = "e\u{301}" }, .link = link },
        .{ .char = .{ .grapheme = "aaaaaaaaaaaaaaa" } },
        .{ .char = .{ .grapheme = "aaaaaaaaaaaaaaaa" } },
        .{},
    };
    for (cells, 0..) |cell, i| {
        screen.writeCell(0, 0, cell);
        for (cells, 0..) |other, j| try std.testing.expectEqual(i == j, screen.buf[0].eql(&other));
        const read = screen.readCell(0, 0).?;
        try std.testing.expectEqualStrings(cell.char.grapheme, read.char.grapheme);
        try std.testing.expectEqualStrings(cell.link.uri, read.link.uri);
        try std.testing.expectEqualStrings(cell.link.params, read.link.params);
    }

    screen.writeCell(0, 0, cells[0]);
    screen.scrollRows(0, 1, 1);
    try std.testing.expect(screen.buf[0].eql(&.{}));
    try std.testing.expect(screen.buf[1].eql(&.{}));
    screen.writeCell(0, 1, cells[0]);
    try std.testing.expect(screen.buf[1].eql(&cells[0]));
    try std.testing.expect(screen.buf[0].eql(&.{}));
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
