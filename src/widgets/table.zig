const std = @import("std");
const fmt = std.fmt;
const heap = std.heap;
const mem = std.mem;

const vaxis = @import("../main.zig");

/// Table Context for maintaining state and drawing Tables with `drawTable()`.
pub const TableContext = struct {
    /// Current active Row of the Table.
    row: u16 = 0,
    /// Current active Column of the Table.
    col: u16 = 0,
    /// Starting point within the Data List.
    start: u16 = 0,
    /// Selected Rows.
    sel_rows: ?[]u16 = null,

    /// Active status of the Table.
    active: bool = false,
    /// Active Content Callback Function.
    /// If available, this will be called to vertically expand the active row with additional info.
    active_content_fn: ?*const fn (*vaxis.Window, *const anyopaque) anyerror!u16 = null,
    /// Active Content Context
    /// This will be provided to the `active_content` callback when called.
    active_ctx: *const anyopaque = &{},
    /// Y Offset for rows beyond the Active Content.
    /// (This will be calculated automatically)
    active_y_off: u16 = 0,

    /// The Background Color for Selected Rows.
    selected_bg: vaxis.Cell.Color,
    /// The Foreground Color for Selected Rows.
    selected_fg: vaxis.Cell.Color = .default,
    /// The Background Color for the Active Row and Column Header.
    active_bg: vaxis.Cell.Color,
    /// The Foreground Color for the Active Row and Column Header.
    active_fg: vaxis.Cell.Color = .default,
    /// First Column Header Background Color
    hdr_bg_1: vaxis.Cell.Color = .{ .rgb = [_]u8{ 64, 64, 64 } },
    /// Second Column Header Background Color
    hdr_bg_2: vaxis.Cell.Color = .{ .rgb = [_]u8{ 8, 8, 24 } },
    /// First Row Background Color
    row_bg_1: vaxis.Cell.Color = .{ .rgb = [_]u8{ 32, 32, 32 } },
    /// Second Row Background Color
    row_bg_2: vaxis.Cell.Color = .{ .rgb = [_]u8{ 8, 8, 8 } },

    /// Y Offset for drawing to the parent Window.
    y_off: u16 = 0,
    /// X Offset for printing each Cell/Item.
    cell_x_off: u16 = 1,

    /// Column Width
    /// Note, if this is left `null` the Column Width will be dynamically calculated during `drawTable()`.
    //col_width: ?usize = null,
    col_width: WidthStyle = .dynamic_fill,

    // Header Names
    header_names: HeaderNames = .field_names,
    // Column Indexes
    col_indexes: ColumnIndexes = .all,
    // Header Alignment
    header_align: HorizontalAlignment = .center,
    // Column Alignment
    col_align: ColumnAlignment = .{ .all = .left },

    // Header Borders
    header_borders: bool = false,
    // Row Borders
    //row_borders: bool = false,
    // Col Borders
    col_borders: bool = false,
};

/// Width Styles for `col_width`.
pub const WidthStyle = union(enum) {
    /// Dynamically calculate Column Widths such that the entire (or most) of the screen is filled horizontally.
    dynamic_fill,
    /// Dynamically calculate the Column Width for each Column based on its Header Length and the
    /// provided Padding length.
    dynamic_header_len: u16,
    /// Statically set all Column Widths to the same value.
    static_all: u16,
    /// Statically set individual Column Widths to specific values.
    static_individual: []const u16,
};

/// Column Indexes
pub const ColumnIndexes = union(enum) {
    /// Use all of the Columns.
    all,
    /// Use Columns from the specified indexes.
    by_idx: []const usize,
};

/// Header Names
pub const HeaderNames = union(enum) {
    /// Use Field Names as Headers
    field_names,
    /// Custom
    custom: []const []const u8,
};

/// Horizontal Alignment
pub const HorizontalAlignment = enum {
    left,
    center,
};
/// Column Alignment
pub const ColumnAlignment = union(enum) {
    all: HorizontalAlignment,
    by_idx: []const HorizontalAlignment,
};

fn SliceTableView(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Value = T;

        items: []const T,
        len: usize,

        pub inline fn get(self: Self, index: usize) T {
            return self.items[index];
        }
    };
}

fn MultiArrayListView(comptime SliceT: type) type {
    const DataT = blk: {
        const fn_info = @typeInfo(@TypeOf(@field(SliceT, "get")));
        break :blk fn_info.@"fn".return_type orelse @panic("No Child Type");
    };
    return struct {
        const Self = @This();

        pub const Value = DataT;

        slice: SliceT,
        len: usize,

        pub inline fn get(self: Self, index: usize) DataT {
            return self.slice.get(index);
        }
    };
}

/// Draw a Table for the TUI.
pub fn drawTable(
    /// This should be an ArenaAllocator that can be deinitialized after each event call.
    /// The Allocator is only used in two cases:
    /// 1. If a cell is a non-String. (If the Allocator is not provided, those cells will show
    ///    "[unsupported (TypeName)]".)
    /// 2. To show that a value is too large to fit into a cell using '...'. (If the Allocator is not
    ///    provided, they'll just be cutoff.)
    alloc: ?mem.Allocator,
    /// The parent Window to draw to.
    win: vaxis.Window,
    /// This must be a Slice, ArrayList, or MultiArrayList.
    data_list: anytype,
    // The Table Context for this Table.
    table_ctx: *TableContext,
) !void {
    const DataListT = @TypeOf(data_list);
    switch (@typeInfo(DataListT)) {
        .pointer => |ptr| {
            if (ptr.size != .slice) return error.UnsupportedTableDataType;
            const DataT = ptr.child;
            return drawTableTyped(alloc, win, SliceTableView(DataT){
                .items = data_list,
                .len = data_list.len,
            }, table_ctx);
        },
        .@"struct" => {
            const di_fields = @typeInfo(DataListT).@"struct".field_names;
            const al_fields = @typeInfo(std.ArrayList([]const u8)).@"struct".field_names;
            const mal_fields = @typeInfo(std.MultiArrayList(struct {
                a: u8 = 0,
                b: u32 = 0,
            })).@"struct".field_names;
            // Probably an ArrayList
            const is_al = comptime if (al_fields.len == di_fields.len) isAL: {
                var is = true;
                for (al_fields, di_fields) |al_field, di_field|
                    is = is and mem.eql(u8, al_field, di_field);
                break :isAL is;
            } else false;
            if (is_al) {
                const Items = @TypeOf(data_list.items);
                const DataT = @typeInfo(Items).pointer.child;
                return drawTableTyped(alloc, win, SliceTableView(DataT){
                    .items = data_list.items,
                    .len = data_list.items.len,
                }, table_ctx);
            }

            // Probably a MultiArrayList
            const is_mal = comptime if (mem.find(u8, @typeName(DataListT), "MultiArrayList") != null and
                mal_fields.len == di_fields.len)
            isMAL: {
                var is = true;
                for (mal_fields, di_fields) |mal_field, di_field|
                    is = is and mem.eql(u8, mal_field, di_field);
                break :isMAL is;
            } else false;
            if (is_mal) {
                const mal_slice = data_list.slice();
                return drawTableTyped(alloc, win, MultiArrayListView(@TypeOf(mal_slice)){
                    .slice = mal_slice,
                    .len = mal_slice.len,
                }, table_ctx);
            }

            return error.UnsupportedTableDataType;
        },
        else => return error.UnsupportedTableDataType,
    }
}

fn drawTableTyped(
    alloc: ?mem.Allocator,
    win: vaxis.Window,
    view: anytype,
    table_ctx: *TableContext,
) !void {
    const View = @TypeOf(view);
    const DataT = View.Value;
    const data_len = view.len;
    const fields = @typeInfo(DataT).@"struct".field_names;
    const field_indexes = switch (table_ctx.col_indexes) {
        .all => comptime allIdx: {
            var indexes_buf: [fields.len]usize = undefined;
            for (0..fields.len) |idx| indexes_buf[idx] = idx;
            const indexes = indexes_buf;
            break :allIdx indexes[0..];
        },
        .by_idx => |by_idx| by_idx,
    };

    // Headers for the Table
    var hdrs_buf: [fields.len][]const u8 = undefined;
    const headers = hdrs: {
        switch (table_ctx.header_names) {
            .field_names => {
                for (field_indexes) |f_idx| {
                    inline for (fields, 0..) |field, idx| {
                        if (f_idx == idx)
                            hdrs_buf[idx] = field;
                    }
                }
                break :hdrs hdrs_buf[0..];
            },
            .custom => |hdrs| break :hdrs hdrs,
        }
    };

    const table_win = win.child(.{
        .y_off = table_ctx.y_off,
        .width = win.width,
        .height = win.height,
    });

    // Column widths only depend on the table layout, so compute them once per
    // draw rather than once per cell. Empty tables only draw headers, so guard
    // this against header-dependent width errors.
    var col_widths: [fields.len]u16 = undefined;
    if (data_len > 0) {
        var used_fields: [fields.len]bool = @splat(true);
        switch (table_ctx.col_indexes) {
            .all => {},
            .by_idx => |by_idx| {
                used_fields = @splat(false);
                for (by_idx) |f_idx| {
                    if (f_idx < fields.len) used_fields[f_idx] = true;
                }
            },
        }
        for (0..fields.len) |item_idx| {
            if (used_fields[item_idx]) {
                col_widths[item_idx] = try calcColWidth(
                    @intCast(item_idx),
                    headers,
                    table_ctx.col_width,
                    table_win,
                );
            }
        }
    }

    // Headers
    if (table_ctx.col > headers.len - 1) table_ctx.col = @intCast(headers.len - 1);
    var col_start: u16 = 0;
    for (headers[0..], 0..) |hdr_txt, idx| {
        const col_width = try calcColWidth(
            @intCast(idx),
            headers,
            table_ctx.col_width,
            table_win,
        );
        defer col_start += col_width;
        const hdr_fg, const hdr_bg = hdrColors: {
            if (table_ctx.active and idx == table_ctx.col)
                break :hdrColors .{ table_ctx.active_fg, table_ctx.active_bg }
            else if (idx % 2 == 0)
                break :hdrColors .{ .default, table_ctx.hdr_bg_1 }
            else
                break :hdrColors .{ .default, table_ctx.hdr_bg_2 };
        };
        const hdr_win = table_win.child(.{
            .x_off = col_start,
            .y_off = 0,
            .width = col_width,
            .height = 1,
            .border = .{ .where = if (table_ctx.header_borders and idx > 0) .left else .none },
        });
        var hdr = switch (table_ctx.header_align) {
            .left => hdr_win,
            .center => vaxis.widgets.alignment.center(hdr_win, @min(col_width -| 1, hdr_txt.len +| 1), 1),
        };
        hdr_win.fill(.{ .style = .{ .bg = hdr_bg } });
        var seg = [_]vaxis.Cell.Segment{.{
            .text = if (hdr_txt.len > col_width and alloc != null) try alloc.?.print(
                "{s}...",
                .{hdr_txt[0..(col_width -| 4)]},
            ) else hdr_txt,
            .style = .{
                .fg = hdr_fg,
                .bg = hdr_bg,
                .bold = true,
                .ul_style = if (idx == table_ctx.col) .single else .dotted,
            },
        }};
        _ = hdr.print(seg[0..], .{ .wrap = .word });
    }

    // Rows
    if (table_ctx.active_content_fn == null) table_ctx.active_y_off = 0;
    const max_items: u16 =
        if (data_len > table_win.height -| 1) table_win.height -| 1 else @intCast(data_len);
    var end = table_ctx.start + max_items;
    if (table_ctx.row + table_ctx.active_y_off >= win.height -| 2)
        end -|= table_ctx.active_y_off;
    if (end > data_len) end = @intCast(data_len);
    table_ctx.start = tableStart: {
        if (table_ctx.row == 0)
            break :tableStart 0;
        if (table_ctx.row < table_ctx.start)
            break :tableStart table_ctx.start - (table_ctx.start - table_ctx.row);
        if (table_ctx.row >= data_len - 1)
            table_ctx.row = @intCast(data_len - 1);
        if (table_ctx.row >= end)
            break :tableStart table_ctx.start + (table_ctx.row - end + 1);
        break :tableStart table_ctx.start;
    };
    end = table_ctx.start + max_items;
    if (table_ctx.row + table_ctx.active_y_off >= win.height -| 2)
        end -|= table_ctx.active_y_off;
    if (end > data_len) end = @intCast(data_len);
    table_ctx.start = @min(table_ctx.start, end);
    table_ctx.active_y_off = 0;
    for (table_ctx.start..end, 0..) |data_idx, row| {
        const data = view.get(data_idx);
        const row_fg, const row_bg = rowColors: {
            if (table_ctx.active and table_ctx.start + row == table_ctx.row)
                break :rowColors .{ table_ctx.active_fg, table_ctx.active_bg };
            if (table_ctx.sel_rows) |rows| {
                if (mem.findScalar(u16, rows, @intCast(table_ctx.start + row)) != null)
                    break :rowColors .{ table_ctx.selected_fg, table_ctx.selected_bg };
            }
            if (row % 2 == 0) break :rowColors .{ .default, table_ctx.row_bg_1 };
            break :rowColors .{ .default, table_ctx.row_bg_2 };
        };
        var row_win = table_win.child(.{
            .x_off = 0,
            .y_off = @intCast(1 + row + table_ctx.active_y_off),
            .width = table_win.width,
            .height = 1,
            //.border = .{ .where = if (table_ctx.row_borders) .top else .none },
        });
        if (table_ctx.start + row == table_ctx.row) {
            table_ctx.active_y_off = if (table_ctx.active_content_fn) |content| try content(
                &row_win,
                table_ctx.active_ctx,
            ) else 0;
        }
        col_start = 0;
        const item_fields = @typeInfo(DataT).@"struct".field_names;
        var col_idx: usize = 0;
        for (field_indexes) |f_idx| {
            inline for (item_fields[0..], 0..) |item_field, item_idx| contFields: {
                switch (table_ctx.col_indexes) {
                    .all => {},
                    .by_idx => {
                        if (item_idx != f_idx) break :contFields;
                    },
                }
                defer col_idx += 1;
                const col_width = col_widths[item_idx];
                defer col_start += col_width;
                const item = @field(data, item_field);
                const ItemT = @TypeOf(item);
                const item_win = row_win.child(.{
                    .x_off = col_start,
                    .y_off = 0,
                    .width = col_width,
                    .height = 1,
                    .border = .{ .where = if (table_ctx.col_borders and col_idx > 0) .left else .none },
                });
                const item_txt = switch (ItemT) {
                    []const u8 => item,
                    [][]const u8, []const []const u8 => strSlice: {
                        if (alloc) |_alloc| break :strSlice try _alloc.print("{s}", .{item});
                        break :strSlice item;
                    },
                    else => nonStr: {
                        switch (@typeInfo(ItemT)) {
                            .@"enum" => break :nonStr @tagName(item),
                            .optional => {
                                const opt_item = item orelse break :nonStr "-";
                                switch (@typeInfo(ItemT).optional.child) {
                                    []const u8 => break :nonStr opt_item,
                                    [][]const u8, []const []const u8 => {
                                        break :nonStr if (alloc) |_alloc| try _alloc.print(
                                            "{s}",
                                            .{opt_item},
                                        ) else fmt.comptimePrint("[unsupported ({s})]", .{@typeName(DataT)});
                                    },
                                    else => {
                                        break :nonStr try formatCellValue(alloc, opt_item, DataT);
                                    },
                                }
                            },
                            else => {
                                break :nonStr try formatCellValue(alloc, item, DataT);
                            },
                        }
                    },
                };
                item_win.fill(.{ .style = .{ .bg = row_bg } });
                const item_align_win = itemAlignWin: {
                    const col_align = switch (table_ctx.col_align) {
                        .all => |all| all,
                        .by_idx => |aligns| aligns[col_idx],
                    };
                    break :itemAlignWin switch (col_align) {
                        .left => item_win,
                        .center => center: {
                            const center = vaxis.widgets.alignment.center(
                                item_win,
                                @min(col_width -| 1, item_txt.len +| 1),
                                1,
                            );
                            center.fill(.{ .style = .{ .bg = row_bg } });
                            break :center center;
                        },
                    };
                };
                var seg = [_]vaxis.Cell.Segment{.{
                    .text = if (item_txt.len > col_width and alloc != null) try alloc.?.print(
                        "{s}...",
                        .{item_txt[0..(col_width -| 4)]},
                    ) else item_txt,
                    .style = .{ .fg = row_fg, .bg = row_bg },
                }};
                _ = item_align_win.print(seg[0..], .{ .wrap = .word, .col_offset = table_ctx.cell_x_off });
            }
        }
    }
}

fn formatCellValue(
    alloc: ?mem.Allocator,
    item: anytype,
    comptime DataT: type,
) ![]const u8 {
    if (alloc) |_alloc| {
        if (comptime std.meta.hasFn(@TypeOf(item), "format")) {
            return _alloc.print("{f}", .{item});
        }
        return _alloc.print("{any}", .{item});
    }
    return fmt.comptimePrint("[unsupported ({s})]", .{@typeName(DataT)});
}

/// Calculate the Column Width of `col` using the provided Number of Headers (`num_hdrs`), Width Style
/// (`style`), and Table Window (`table_win`).
pub fn calcColWidth(
    col: u16,
    headers: []const []const u8,
    style: WidthStyle,
    table_win: vaxis.Window,
) !u16 {
    return switch (style) {
        .dynamic_fill => dynFill: {
            var cw: u16 = table_win.width / @as(u16, @intCast(headers.len));
            if (cw % 2 != 0) cw +|= 1;
            while (cw * headers.len < table_win.width - 1) cw +|= 1;
            break :dynFill cw;
        },
        .dynamic_header_len => dynHdrs: {
            if (col >= headers.len) break :dynHdrs error.NotEnoughStaticWidthsProvided;
            break :dynHdrs @as(u16, @intCast(headers[col].len)) + (style.dynamic_header_len * 2);
        },
        .static_all => style.static_all,
        .static_individual => statInd: {
            if (col >= headers.len) break :statInd error.NotEnoughStaticWidthsProvided;
            break :statInd style.static_individual[col];
        },
    };
}

const FormatTestValue = struct {
    value: u8,

    pub fn format(self: FormatTestValue, writer: anytype) !void {
        try writer.print("formatted:{d}", .{self.value});
    }
};

test "formatCellValue uses format method" {
    var arena: heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const text = try formatCellValue(
        arena.allocator(),
        FormatTestValue{ .value = 42 },
        struct { value: FormatTestValue },
    );
    try std.testing.expectEqualStrings("formatted:42", text);
}

test "formatCellValue uses format method for optional payloads" {
    var arena: heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const item: ?FormatTestValue = .{ .value = 7 };
    const text = try formatCellValue(arena.allocator(), item.?, struct { value: ?FormatTestValue });
    try std.testing.expectEqualStrings("formatted:7", text);
}

fn testWindow(screen: *vaxis.Screen) vaxis.Window {
    return .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = screen,
    };
}

fn screenRowContains(screen: *const vaxis.Screen, y: u16, needle: []const u8) bool {
    var text: [64]u8 = undefined;
    const cols = @min(screen.width, text.len);
    for (0..cols) |col| {
        const grapheme = screen.readCell(@intCast(col), y).?.char.grapheme;
        text[col] = if (grapheme.len == 1) grapheme[0] else '?';
    }
    return mem.find(u8, text[0..cols], needle) != null;
}

test "drawTable draws list items" {
    const alloc = std.testing.allocator;
    const Row = struct { name: []const u8 };

    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 4, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const win = testWindow(&screen);

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(alloc);
    try rows.append(alloc, .{ .name = "alice" });

    var ctx: TableContext = .{ .selected_bg = .default, .active_bg = .default };
    try drawTable(null, win, rows, &ctx);

    try std.testing.expect(screenRowContains(&screen, 1, "alice"));

    try std.testing.expectError(error.UnsupportedTableDataType, drawTable(null, win, Row{ .name = "bob" }, &ctx));
}

test "drawTable renders MultiArrayList like a slice without allocating a copy" {
    const alloc = std.testing.allocator;
    const Row = struct { name: []const u8, role: []const u8 };
    const rows = [_]Row{
        .{ .name = "alice", .role = "admin" },
        .{ .name = "bob", .role = "user" },
        .{ .name = "carol", .role = "user" },
    };

    var mal: std.MultiArrayList(Row) = .empty;
    defer mal.deinit(alloc);
    for (rows) |row| try mal.append(alloc, row);

    var slice_screen: vaxis.Screen = try .init(alloc, .{ .rows = 5, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer slice_screen.deinit(alloc);
    var mal_screen: vaxis.Screen = try .init(alloc, .{ .rows = 5, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer mal_screen.deinit(alloc);

    var slice_ctx: TableContext = .{ .selected_bg = .default, .active_bg = .default };
    var mal_ctx: TableContext = .{ .selected_bg = .default, .active_bg = .default };
    const row_slice: []const Row = &rows;
    try drawTable(null, testWindow(&slice_screen), row_slice, &slice_ctx);
    try drawTable(null, testWindow(&mal_screen), mal, &mal_ctx);

    try std.testing.expectEqualDeep(slice_screen.buf, mal_screen.buf);
    try std.testing.expect(screenRowContains(&mal_screen, 1, "alice"));
    try std.testing.expect(screenRowContains(&mal_screen, 1, "admin"));
}

test "drawTable scrolls MultiArrayList rows" {
    const alloc = std.testing.allocator;
    var arena: heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const Row = struct { name: []const u8 };

    var mal: std.MultiArrayList(Row) = .empty;
    defer mal.deinit(alloc);
    for (0..12) |i| {
        const name = try arena.allocator().print("row{d}", .{i});
        try mal.append(alloc, .{ .name = name });
    }

    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 5, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    const win = testWindow(&screen);

    var ctx: TableContext = .{ .selected_bg = .default, .active_bg = .default, .active = true, .row = 8 };
    try drawTable(null, win, mal, &ctx);
    try std.testing.expectEqual(@as(u16, 5), ctx.start);
    try std.testing.expect(screenRowContains(&screen, 1, "row5"));
    try std.testing.expect(screenRowContains(&screen, 2, "row6"));
    try std.testing.expect(screenRowContains(&screen, 3, "row7"));
    try std.testing.expect(screenRowContains(&screen, 4, "row8"));

    screen.clear();
    ctx.row = 11;
    try drawTable(null, win, mal, &ctx);
    try std.testing.expectEqual(@as(u16, 8), ctx.start);
    try std.testing.expect(screenRowContains(&screen, 1, "row8"));
    try std.testing.expect(screenRowContains(&screen, 2, "row9"));
    try std.testing.expect(screenRowContains(&screen, 3, "row10"));
    try std.testing.expect(screenRowContains(&screen, 4, "row11"));

    screen.clear();
    ctx.row = 0;
    try drawTable(null, win, mal, &ctx);
    try std.testing.expectEqual(@as(u16, 0), ctx.start);
    try std.testing.expect(screenRowContains(&screen, 1, "row0"));
}

test "drawTable uses precomputed static column widths" {
    const alloc = std.testing.allocator;
    const Row = struct { first: []const u8, last: []const u8 };
    const rows = [_]Row{
        .{ .first = "ann", .last = "lee" },
        .{ .first = "bob", .last = "doe" },
    };

    var mal: std.MultiArrayList(Row) = .empty;
    defer mal.deinit(alloc);
    for (rows) |row| try mal.append(alloc, row);

    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 4, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    var ctx: TableContext = .{
        .selected_bg = .default,
        .active_bg = .default,
        .col_width = .{ .static_individual = &.{ 5, 6 } },
        .col_indexes = .{ .by_idx = &.{ 0, 1 } },
    };
    try drawTable(null, testWindow(&screen), mal, &ctx);

    try std.testing.expectEqualStrings("a", screen.readCell(1, 1).?.char.grapheme);
    try std.testing.expectEqualStrings("n", screen.readCell(2, 1).?.char.grapheme);
    try std.testing.expectEqualStrings("n", screen.readCell(3, 1).?.char.grapheme);
    try std.testing.expectEqualStrings("l", screen.readCell(6, 1).?.char.grapheme);
    try std.testing.expectEqualStrings("e", screen.readCell(7, 1).?.char.grapheme);
    try std.testing.expectEqualStrings("e", screen.readCell(8, 1).?.char.grapheme);
    try std.testing.expectEqualStrings("b", screen.readCell(1, 2).?.char.grapheme);
    try std.testing.expectEqualStrings("d", screen.readCell(6, 2).?.char.grapheme);
}

test "drawTable draws headers for empty table with custom headers and static widths" {
    const alloc = std.testing.allocator;
    const Row = struct { first: []const u8, last: []const u8 };
    const row_slice: []const Row = &.{};

    var screen: vaxis.Screen = try .init(alloc, .{ .rows = 3, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(alloc);
    var ctx: TableContext = .{
        .selected_bg = .default,
        .active_bg = .default,
        .header_names = .{ .custom = &.{"hdr"} },
        .header_align = .left,
        .col_width = .{ .static_individual = &.{5} },
        .col_indexes = .{ .by_idx = &.{ 0, 1 } },
    };
    try drawTable(null, testWindow(&screen), row_slice, &ctx);

    try std.testing.expect(screenRowContains(&screen, 0, "hdr"));
}
