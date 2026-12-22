//! Main file for the C API for libvaxis.
//! The interface is documented in include/vaxis.h
//! Events are opaque handles read through accessor
//! functions so payloads can grow without breaking the ABI.
//!
//! Functions are plain callconv(.c) fns so they can be called from tests;
//! the comptime block below exports each one with a vaxis_ prefix.
const std = @import("std");
const build_options = @import("build_options");
const builtin = @import("builtin");
const root = @import("root");
const vaxis = @import("vaxis");

const Color = vaxis.Color;
const Key = vaxis.Key;
const Mouse = vaxis.Mouse;
const Parser = vaxis.Parser;
const Winsize = vaxis.Winsize;
const Cell = vaxis.Cell;
const Screen = vaxis.Screen;
const Window = vaxis.Window;
const TextInput = vaxis.widgets.TextInput;
const Image = vaxis.Image;
const kitty = vaxis.graphics.kitty;
const Terminal = vaxis.widgets.Terminal;
const Tty = vaxis.Tty;
const Vaxis = vaxis.Vaxis;

const default_allocator = std.heap.c_allocator;

pub const CAllocatorVTable = extern struct {
    alloc: *const fn (?*anyopaque, usize, u8, usize) callconv(.c) ?*anyopaque,
    resize: *const fn (?*anyopaque, ?*anyopaque, usize, u8, usize, usize) callconv(.c) bool,
    remap: *const fn (?*anyopaque, ?*anyopaque, usize, u8, usize, usize) callconv(.c) ?*anyopaque,
    free: *const fn (?*anyopaque, ?*anyopaque, usize, u8, usize) callconv(.c) void,
};
pub const CAllocator = extern struct { ctx: ?*anyopaque, vtable: *const CAllocatorVTable };

fn customAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const a: *const CAllocator = @ptrCast(@alignCast(ctx));
    const p = a.vtable.alloc(a.ctx, len, @intCast(alignment.toByteUnits()), ret_addr) orelse return null;
    return @ptrCast(p);
}
fn customResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    const a: *const CAllocator = @ptrCast(@alignCast(ctx));
    return a.vtable.resize(a.ctx, memory.ptr, memory.len, @intCast(alignment.toByteUnits()), new_len, ret_addr);
}
fn customRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const a: *const CAllocator = @ptrCast(@alignCast(ctx));
    const p = a.vtable.remap(
        a.ctx,
        memory.ptr,
        memory.len,
        @intCast(alignment.toByteUnits()),
        new_len,
        ret_addr,
    ) orelse return null;
    return @ptrCast(p);
}
fn customFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const a: *const CAllocator = @ptrCast(@alignCast(ctx));
    a.vtable.free(a.ctx, memory.ptr, memory.len, @intCast(alignment.toByteUnits()), ret_addr);
}
const custom_allocator_vtable: std.mem.Allocator.VTable = .{
    .alloc = customAlloc,
    .resize = customResize,
    .remap = customRemap,
    .free = customFree,
};

fn allocatorFrom(custom: ?*const CAllocator) std.mem.Allocator {
    return if (custom) |a| .{ .ptr = @constCast(a), .vtable = &custom_allocator_vtable } else default_allocator;
}

const AllocatorState = struct {
    custom: ?CAllocator,

    fn init(custom: ?*const CAllocator) AllocatorState {
        return .{ .custom = if (custom) |a| a.* else null };
    }
    fn get(self: *AllocatorState) std.mem.Allocator {
        return allocatorFrom(if (self.custom) |*a| a else null);
    }
};

// ziglint-ignore-start: Z001 Z012 -- exported C names and opaque handles
pub fn alloc(custom: ?*const CAllocator, len: usize) callconv(.c) ?[*]u8 {
    if (len == 0) return null;
    const memory = allocatorFrom(custom).alloc(u8, len) catch return null;
    return memory.ptr;
}
pub fn free(custom: ?*const CAllocator, ptr: ?[*]u8, len: usize) callconv(.c) void {
    if (ptr == null or len == 0) return;
    allocatorFrom(custom).free(ptr.?[0..len]);
}

comptime {
    // Export every public function as vaxis_<name>, but only when building
    // the C library, not when imported as a Zig module.
    const CApi = @This();
    if (root == CApi) {
        for (@typeInfo(CApi).@"struct".decl_names) |name| {
            const field = @field(CApi, name);
            if (@typeInfo(@TypeOf(field)) == .@"fn") {
                @export(&field, .{ .name = "vaxis_" ++ name });
            }
        }
    }
}

/// C: vaxis_result
pub const Result = enum(c_int) {
    ok = 0,
    err_invalid = -1,
    err_oom = -2,
    err_invalid_utf8 = -3,
    err_io = -4,
    err_unsupported = -5,
    err_range = -6,
    err_state = -7,
};

/// C: vaxis_event_type. Values are ABI: append only, never reorder.
pub const EventType = enum(c_int) {
    none = 0,
    key_press = 1,
    key_release = 2,
    mouse = 3,
    mouse_leave = 4,
    focus_in = 5,
    focus_out = 6,
    paste = 9,
    color_report = 10,
    color_scheme = 11,
    winsize = 12,
    cap_kitty_keyboard = 13,
    cap_kitty_graphics = 14,
    cap_rgb = 15,
    cap_sgr_pixels = 16,
    cap_unicode = 17,
    cap_da1 = 18,
    cap_color_scheme_updates = 19,
    cap_multi_cursor = 20,
    cursor_position = 21,
    cap_program_status = 22,
    terminal_version = 23,
    clipboard = 24,
    clipboard_types = 25,
    clipboard_error = 26,
    cap_clipboard = 27,
    graphics_reply = 28,
    cap_kitty_graphics_features = 29,
    clipboard_write = 30,
};

/// C: vaxis_graphics_error. Values are ABI: append only, never reorder.
pub const GraphicsError = enum(u8) {
    ok = 0,
    not_found = 1,
    invalid = 2,
    bad_file = 3,
    cycle = 4,
    no_parent = 5,
    too_deep = 6,
    no_space = 7,
    unknown = 8,
};

comptime {
    // EventType and vaxis.Event must stay in sync in both directions
    for (@typeInfo(vaxis.Event).@"union".field_names) |name| {
        if (!@hasField(EventType, name))
            @compileError("vaxis.Event variant missing from EventType: " ++ name);
    }
    for (@typeInfo(EventType).@"enum".field_names) |name| {
        if (std.mem.eql(u8, name, "none")) continue;
        if (!@hasField(vaxis.Event, name))
            @compileError("EventType tag is not a vaxis.Event variant: " ++ name);
    }
}

/// C: vaxis_string. A borrowed byte slice
pub const CString = extern struct {
    ptr: ?[*]const u8,
    len: usize,

    const empty: CString = .{ .ptr = null, .len = 0 };

    fn init(bytes: []const u8) CString {
        if (bytes.len == 0) return .empty;
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }
};

/// C: vaxis_rgb
pub const CRgb = extern struct {
    r: u8,
    g: u8,
    b: u8,
};

pub const CWinsize = extern struct { rows: u16, cols: u16, x_pixel: u16, y_pixel: u16 };
pub const CColor = extern struct { type: c_int, index: u8, r: u8, g: u8, b: u8 };
pub const CStyle = extern struct { fg: CColor, bg: CColor, ul: CColor, underline: u8, attrs: u8 };
pub const CCell = extern struct { grapheme: CString, width: u8, style: CStyle };
pub const CSegment = extern struct { text: CString, style: CStyle };
pub const CPrintResult = extern struct { col: u16, row: u16, overflow: bool };
pub const CPrintOptions = extern struct { row_offset: u16, col_offset: u16, wrap: c_int, commit: bool };
pub const CWindowOptions = extern struct { x: i32, y: i32, width: u16, height: u16, border: u8, border_style: CStyle };
pub const CCapabilities = extern struct {
    kitty_keyboard: bool,
    kitty_graphics: bool,
    no_color: bool,
    rgb: bool,
    sgr_pixels: bool,
    color_scheme_updates: bool,
    explicit_width: bool,
    scaled_text: bool,
    multi_cursor: bool,
    unicode_width: u8,
    program_status: bool,
    kitty_graphics_features: u8,
    kitty_graphics_features_guessed: bool,
};

const GraphemeStore = struct {
    arena: std.heap.ArenaAllocator,
    allocated_bytes: usize = 0,

    fn init(allocator: std.mem.Allocator) GraphemeStore {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *GraphemeStore) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn reset(self: *GraphemeStore, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        self.* = .init(allocator);
    }

    fn dupe(self: *GraphemeStore, text: []const u8) error{OutOfMemory}![]const u8 {
        if (text.len == 0) return "";
        const copy = try self.arena.allocator().dupe(u8, text);
        self.allocated_bytes += copy.len;
        return copy;
    }

    /// Rebuild ownership from the live screen. This is required after an
    /// upstream widget writes borrowed slices directly into cells, and is also
    /// used periodically to bound garbage from overwritten cells.
    fn compact(self: *GraphemeStore, screen: *Screen) error{OutOfMemory}!void {
        const allocator = self.arena.child_allocator;
        var next: GraphemeStore = .init(allocator);
        errdefer next.deinit();
        const copies = try allocator.alloc([]const u8, screen.buf.len);
        defer allocator.free(copies);
        for (screen.buf, copies) |cell, *copy| {
            copy.* = try next.dupe(cell.char.grapheme);
        }
        for (screen.buf, copies) |*cell, copy| {
            cell.char.grapheme = copy;
        }
        self.deinit();
        self.* = next;
    }

    fn compactIfNeeded(self: *GraphemeStore, screen: *Screen) error{OutOfMemory}!void {
        const live_budget = @max(screen.buf.len * 32, 64 * 1024);
        if (self.allocated_bytes > live_budget) try self.compact(screen);
    }
};

const CScreen = struct { allocator: AllocatorState, screen: Screen, strings: GraphemeStore };
const CWindow = struct { allocator: *AllocatorState, window: Window, strings: *GraphemeStore };
const CTextInput = struct { allocator: AllocatorState, input: TextInput, snapshot: ?[]u8 = null };
const CImage = struct { allocator: AllocatorState, image: Image };
pub const CImageDrawOptions = extern struct { scale: c_int, z_index: i32, has_z_index: bool, placeholder: bool };
pub const CTransmit = extern struct {
    source: i32,
    data: ?[*]const u8,
    length: usize,
    size: u32,
    offset: u32,
    format: i32,
    width: u16,
    height: u16,
    compress: bool,
    transient: bool,
    quiet: u8,
    number: u32,
    id: u32,
    batch: bool,
};
pub const CFrame = extern struct {
    source: i32,
    data: ?[*]const u8,
    length: usize,
    size: u32,
    offset: u32,
    format: i32,
    width: u16,
    height: u16,
    x: u32,
    y: u32,
    base_frame: u32,
    frame: u32,
    background: u32,
    gap: i32,
    has_background: bool,
    overwrite: bool,
    compress: bool,
    batch: bool,
};
pub const CAnimation = extern struct {
    state: i32,
    loops: u32,
    current_frame: u32,
    frame: u32,
    gap: i32,
    batch: bool,
};
pub const CComposition = extern struct {
    source_frame: u32,
    dest_frame: u32,
    dest_x: u32,
    dest_y: u32,
    source_x: u32,
    source_y: u32,
    width: u32,
    height: u32,
    overwrite: bool,
    batch: bool,
};
pub const CImageDelete = extern struct {
    target: i32,
    id: u32,
    last_id: u32,
    placement_id: u32,
    col: u16,
    row: u16,
    z: i32,
    free_data: bool,
    batch: bool,
};
pub const CPlaceRelative = extern struct {
    parent_id: u32,
    parent_placement_id: u32,
    placement_id: u32,
    col_offset: i32,
    row_offset: i32,
    rows: u16,
    cols: u16,
    z_index: i32,
};
pub const CEnvVar = extern struct { key: CString, value: CString };
pub const CTerminalOptions = extern struct {
    scrollback_size: u16,
    size: CWinsize,
    working_directory: CString,
    environment: ?[*]const CEnvVar,
    environment_count: usize,
};
pub const CRuntimeOptions = extern struct { environment: ?[*]const CEnvVar, environment_count: usize };
pub const CTerminalEvent = extern struct { type: c_int, text: CString };
/// C: vaxis_program_status. Strings with a NULL ptr are absent.
pub const CProgramStatus = extern struct {
    state: c_int,
    kind: c_int,
    id: CString,
    app: CString,
    title: CString,
    msg: CString,
    progress: u8,
    has_progress: bool,
};
const CTerminal = if (builtin.os.tag == .linux) struct {
    allocator: AllocatorState,
    threaded: std.Io.Threaded,
    env: std.process.Environ.Map,
    argv: [][]const u8,
    cwd: ?[]u8,
    write_buf: [4096]u8,
    terminal: ?Terminal,
} else opaque {};
const CWinsizeCallback = *const fn (?*anyopaque) callconv(.c) void;
const CWinsizeHandler = struct {
    callback: CWinsizeCallback,
    context: ?*anyopaque,

    fn notify(context: *anyopaque) void {
        const self: *const CWinsizeHandler = @ptrCast(@alignCast(context));
        self.callback(self.context);
    }
};
const CTty = struct {
    allocator: AllocatorState,
    threaded: std.Io.Threaded,
    buffer: [4096]u8,
    tty: ?Tty,
    winsize_handlers: [8]?CWinsizeHandler,
};
const CRuntime = struct {
    allocator: AllocatorState,
    tty: *CTty,
    env: std.process.Environ.Map,
    strings: GraphemeStore,
    vx: ?Vaxis,
};

fn sliceFrom(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return "";
    return (ptr orelse return null)[0..len];
}

fn populateEnv(
    map: *std.process.Environ.Map,
    entries: ?[*]const CEnvVar,
    count: usize,
) error{ Invalid, OutOfMemory }!void {
    if (count == 0) return;
    const vars = entries orelse return error.Invalid;
    for (vars[0..count]) |entry| {
        const key = sliceFrom(entry.key.ptr, entry.key.len) orelse return error.Invalid;
        const value = sliceFrom(entry.value.ptr, entry.value.len) orelse return error.Invalid;
        if (!std.process.Environ.Map.validateKeyForPut(key) or
            std.mem.findScalar(u8, value, 0) != null)
            return error.Invalid;
        map.put(key, value) catch return error.OutOfMemory;
    }
}

fn zigWinsize(ws: CWinsize) Winsize {
    return .{ .rows = ws.rows, .cols = ws.cols, .x_pixel = ws.x_pixel, .y_pixel = ws.y_pixel };
}

fn zigColor(color: CColor) ?Color {
    return switch (color.type) {
        0 => .default,
        1 => .{ .index = color.index },
        2 => .{ .rgb = .{ color.r, color.g, color.b } },
        else => null,
    };
}

fn cColor(color: Color) CColor {
    return switch (color) {
        .default => .{ .type = 0, .index = 0, .r = 0, .g = 0, .b = 0 },
        .index => |i| .{ .type = 1, .index = i, .r = 0, .g = 0, .b = 0 },
        .rgb => |rgb| .{ .type = 2, .index = 0, .r = rgb[0], .g = rgb[1], .b = rgb[2] },
    };
}

fn zigStyle(style: CStyle) ?Cell.Style {
    if (style.underline > 5) return null;
    return .{
        .fg = zigColor(style.fg) orelse return null,
        .bg = zigColor(style.bg) orelse return null,
        .ul = zigColor(style.ul) orelse return null,
        .ul_style = @fromBackingInt(@intCast(style.underline)),
        .bold = style.attrs & 1 != 0,
        .dim = style.attrs & 2 != 0,
        .italic = style.attrs & 4 != 0,
        .blink = style.attrs & 8 != 0,
        .reverse = style.attrs & 16 != 0,
        .invisible = style.attrs & 32 != 0,
        .strikethrough = style.attrs & 64 != 0,
    };
}

fn cStyle(style: Cell.Style) CStyle {
    var attrs: u8 = 0;
    if (style.bold) attrs |= 1;
    if (style.dim) attrs |= 2;
    if (style.italic) attrs |= 4;
    if (style.blink) attrs |= 8;
    if (style.reverse) attrs |= 16;
    if (style.invisible) attrs |= 32;
    if (style.strikethrough) attrs |= 64;
    return .{
        .fg = cColor(style.fg),
        .bg = cColor(style.bg),
        .ul = cColor(style.ul),
        .underline = @backingInt(style.ul_style),
        .attrs = attrs,
    };
}

fn copyCell(strings: *GraphemeStore, cell: CCell) error{ Invalid, OutOfMemory }!Cell {
    const text = sliceFrom(cell.grapheme.ptr, cell.grapheme.len) orelse return error.Invalid;
    const grapheme = strings.dupe(text) catch return error.OutOfMemory;
    return .{
        .char = .{ .grapheme = grapheme, .width = cell.width },
        .style = zigStyle(cell.style) orelse return error.Invalid,
    };
}

fn exportCell(cell: Cell) CCell {
    return .{ .grapheme = .init(cell.char.grapheme), .width = cell.char.width, .style = cStyle(cell.style) };
}

pub fn screen_new(size: CWinsize, out: ?*?*CScreen) callconv(.c) Result {
    return screen_new_with_allocator(null, size, out);
}
pub fn screen_new_with_allocator(custom: ?*const CAllocator, size: CWinsize, out: ?*?*CScreen) callconv(.c) Result {
    const result = out orelse return .err_invalid;
    result.* = null;
    const allocator = allocatorFrom(custom);
    const handle = allocator.create(CScreen) catch return .err_oom;
    handle.allocator = .init(custom);
    const owned_allocator = handle.allocator.get();
    handle.screen = Screen.init(owned_allocator, zigWinsize(size)) catch {
        allocator.destroy(handle);
        return .err_oom;
    };
    handle.strings = .init(owned_allocator);
    result.* = handle;
    return .ok;
}

pub fn screen_free(screen: ?*CScreen) callconv(.c) void {
    const s = screen orelse return;
    const allocator = s.allocator.get();
    s.screen.deinit(allocator);
    s.strings.deinit();
    allocator.destroy(s);
}

pub fn screen_resize(screen: ?*CScreen, size: CWinsize) callconv(.c) Result {
    const s = screen orelse return .err_invalid;
    const allocator = s.allocator.get();
    const replacement = Screen.init(allocator, zigWinsize(size)) catch return .err_oom;
    s.screen.deinit(allocator);
    s.screen = replacement;
    s.strings.reset(allocator);
    return .ok;
}

pub fn screen_window(screen: ?*CScreen) callconv(.c) ?*CWindow {
    const s = screen orelse return null;
    const allocator = s.allocator.get();
    const out = allocator.create(CWindow) catch return null;
    out.* = .{
        .allocator = &s.allocator,
        .window = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = s.screen.width,
            .height = s.screen.height,
            .screen = &s.screen,
        },
        .strings = &s.strings,
    };
    return out;
}
pub fn window_free(window: ?*CWindow) callconv(.c) void {
    if (window) |w| w.allocator.get().destroy(w);
}
pub fn window_width(window: ?*const CWindow) callconv(.c) u16 {
    return if (window) |w| w.window.width else 0;
}
pub fn window_height(window: ?*const CWindow) callconv(.c) u16 {
    return if (window) |w| w.window.height else 0;
}
pub fn window_clear(window: ?*CWindow) callconv(.c) void {
    if (window) |w| w.window.clear();
}
pub fn window_child(parent: ?*const CWindow, opts: CWindowOptions) callconv(.c) ?*CWindow {
    const p = parent orelse return null;
    if (opts.x < -65536 or opts.x > 65535 or opts.y < -65536 or opts.y > 65535) return null;
    const style = zigStyle(opts.border_style) orelse return null;
    const child = p.window.child(.{
        .x_off = @intCast(opts.x),
        .y_off = @intCast(opts.y),
        .width = if (opts.width == 0) null else opts.width,
        .height = if (opts.height == 0) null else opts.height,
        .border = .{
            .style = style,
            .where = .{ .other = .{
                .top = opts.border & 1 != 0,
                .right = opts.border & 2 != 0,
                .bottom = opts.border & 4 != 0,
                .left = opts.border & 8 != 0,
            } },
        },
    });
    const out = p.allocator.get().create(CWindow) catch return null;
    out.* = .{ .allocator = p.allocator, .window = child, .strings = p.strings };
    return out;
}
pub fn window_fill(window: ?*CWindow, cell: ?*const CCell) callconv(.c) Result {
    const w = window orelse return .err_invalid;
    const c = cell orelse return .err_invalid;
    w.window.fill(copyCell(w.strings, c.*) catch |e| return if (e == error.OutOfMemory) .err_oom else .err_invalid);
    w.strings.compactIfNeeded(w.window.screen) catch return .err_oom;
    return .ok;
}
pub fn window_write_cell(window: ?*CWindow, col: u16, row: u16, cell: ?*const CCell) callconv(.c) Result {
    const w = window orelse return .err_invalid;
    const c = cell orelse return .err_invalid;
    w.window.writeCell(
        col,
        row,
        copyCell(w.strings, c.*) catch |e| return if (e == error.OutOfMemory) .err_oom else .err_invalid,
    );
    w.strings.compactIfNeeded(w.window.screen) catch return .err_oom;
    return .ok;
}
pub fn window_read_cell(window: ?*const CWindow, col: u16, row: u16, out: ?*CCell) callconv(.c) Result {
    const w = window orelse return .err_invalid;
    const o = out orelse return .err_invalid;
    const c = w.window.readCell(col, row) orelse return .err_range;
    o.* = exportCell(c);
    return .ok;
}
pub fn screen_read_cell(screen: ?*const CScreen, col: u16, row: u16, out: ?*CCell) callconv(.c) Result {
    const s = screen orelse return .err_invalid;
    const o = out orelse return .err_invalid;
    const c = s.screen.readCell(col, row) orelse return .err_range;
    o.* = exportCell(c);
    return .ok;
}
pub fn window_grapheme_width(window: ?*const CWindow, text: ?[*]const u8, len: usize) callconv(.c) u16 {
    const w = window orelse return 0;
    return w.window.gwidth(sliceFrom(text, len) orelse return 0);
}
pub fn window_hide_cursor(window: ?*CWindow) callconv(.c) void {
    if (window) |w| w.window.hideCursor();
}
pub fn window_show_cursor(window: ?*CWindow, col: u16, row: u16) callconv(.c) void {
    if (window) |w| w.window.showCursor(col, row);
}
pub fn window_set_cursor_shape(window: ?*CWindow, shape: u8) callconv(.c) void {
    if (window) |w| if (shape <= 6) w.window.setCursorShape(@fromBackingInt(@intCast(shape)));
}
pub fn window_scroll(window: ?*CWindow, rows: u16) callconv(.c) void {
    if (window) |w| w.window.scroll(rows);
}

pub fn capabilities_default() callconv(.c) CCapabilities {
    return .{
        .kitty_keyboard = false,
        .kitty_graphics = false,
        .no_color = false,
        .rgb = false,
        .sgr_pixels = false,
        .color_scheme_updates = false,
        .explicit_width = false,
        .scaled_text = false,
        .multi_cursor = false,
        .unicode_width = 0,
        .program_status = false,
        .kitty_graphics_features = 0,
        .kitty_graphics_features_guessed = false,
    };
}

pub fn window_print(
    window: ?*CWindow,
    segments: ?[*]const CSegment,
    count: usize,
    opts: CPrintOptions,
    out: ?*CPrintResult,
) callconv(.c) Result {
    const w = window orelse return .err_invalid;
    const result = out orelse return .err_invalid;
    if (count > 0 and segments == null) return .err_invalid;
    if (opts.wrap < 0 or opts.wrap > 2) return .err_invalid;
    const allocator = w.allocator.get();
    const zs = allocator.alloc(Cell.Segment, count) catch return .err_oom;
    defer allocator.free(zs);
    for (0..count) |i| {
        const cs = segments.?[i];
        const text = sliceFrom(cs.text.ptr, cs.text.len) orelse return .err_invalid;
        const owned = w.strings.dupe(text) catch return .err_oom;
        zs[i] = .{ .text = owned, .style = zigStyle(cs.style) orelse return .err_invalid };
    }
    const r = w.window.print(
        zs,
        .{
            .row_offset = opts.row_offset,
            .col_offset = opts.col_offset,
            .wrap = @fromBackingInt(@intCast(opts.wrap)),
            .commit = opts.commit,
        },
    );
    w.strings.compactIfNeeded(w.window.screen) catch return .err_oom;
    result.* = .{ .col = r.col, .row = r.row, .overflow = r.overflow };
    return .ok;
}

pub fn text_input_new(out: ?*?*CTextInput) callconv(.c) Result {
    return text_input_new_with_allocator(null, out);
}
pub fn text_input_new_with_allocator(custom: ?*const CAllocator, out: ?*?*CTextInput) callconv(.c) Result {
    const result = out orelse return .err_invalid;
    result.* = null;
    const allocator = allocatorFrom(custom);
    const handle = allocator.create(CTextInput) catch return .err_oom;
    handle.allocator = .init(custom);
    handle.input = TextInput.init(handle.allocator.get());
    handle.snapshot = null;
    result.* = handle;
    return .ok;
}
pub fn text_input_free(input: ?*CTextInput) callconv(.c) void {
    const i = input orelse return;
    const allocator = i.allocator.get();
    if (i.snapshot) |s| allocator.free(s);
    i.input.deinit();
    allocator.destroy(i);
}
fn invalidateInput(i: *CTextInput) void {
    if (i.snapshot) |s| i.allocator.get().free(s);
    i.snapshot = null;
}
pub fn text_input_insert(input: ?*CTextInput, text: ?[*]const u8, len: usize) callconv(.c) Result {
    const i = input orelse return .err_invalid;
    const b = sliceFrom(text, len) orelse return .err_invalid;
    invalidateInput(i);
    i.input.insertSliceAtCursor(b) catch return .err_oom;
    return .ok;
}
pub fn text_input_update_key(input: ?*CTextInput, event: ?*const CEvent) callconv(.c) Result {
    const i = input orelse return .err_invalid;
    const key = keyOf(event) orelse return .err_invalid;
    invalidateInput(i);
    i.input.update(.{ .key_press = key.* }) catch return .err_oom;
    return .ok;
}
pub fn text_input_get_text(input: ?*CTextInput, out: ?*CString) callconv(.c) Result {
    const i = input orelse return .err_invalid;
    const result = out orelse return .err_invalid;
    result.* = .empty;
    invalidateInput(i);
    i.snapshot = i.input.toOwnedContents(i.allocator.get()) catch return .err_oom;
    result.* = .init(i.snapshot.?);
    return .ok;
}
pub fn text_input_reset(input: ?*CTextInput) callconv(.c) void {
    if (input) |i| {
        invalidateInput(i);
        i.input.reset();
    }
}
pub fn text_input_cursor_left(input: ?*CTextInput) callconv(.c) void {
    if (input) |i| {
        invalidateInput(i);
        i.input.cursorLeft();
    }
}
pub fn text_input_cursor_right(input: ?*CTextInput) callconv(.c) void {
    if (input) |i| {
        invalidateInput(i);
        i.input.cursorRight();
    }
}
pub fn text_input_draw(input: ?*CTextInput, window: ?*CWindow, style: ?*const CStyle) callconv(.c) Result {
    const i = input orelse return .err_invalid;
    const w = window orelse return .err_invalid;
    const s = if (style) |x| zigStyle(x.*) orelse return .err_invalid else Cell.Style{};
    i.input.drawWithStyle(w.window, s);
    w.strings.compact(w.window.screen) catch {
        w.window.clear();
        return .err_oom;
    };
    return .ok;
}

pub fn image_new(id: u32, width: u16, height: u16, out: ?*?*CImage) callconv(.c) Result {
    return image_new_with_allocator(null, id, width, height, out);
}
pub fn image_new_with_allocator(
    custom: ?*const CAllocator,
    id: u32,
    width: u16,
    height: u16,
    out: ?*?*CImage,
) callconv(.c) Result {
    const result = out orelse return .err_invalid;
    result.* = null;
    if (id == 0 or width == 0 or height == 0) return .err_invalid;
    const allocator = allocatorFrom(custom);
    const handle = allocator.create(CImage) catch return .err_oom;
    handle.* = .{ .allocator = .init(custom), .image = Image.init(id, width, height) };
    result.* = handle;
    return .ok;
}
pub fn image_placeholder_id(rows: u16, cols: u16) callconv(.c) u32 {
    return Image.placeholderId(rows, cols);
}
pub fn image_free(image: ?*CImage) callconv(.c) void {
    if (image) |i| i.allocator.get().destroy(i);
}
pub fn image_id(image: ?*const CImage) callconv(.c) u32 {
    return if (image) |i| i.image.imageId() else 0;
}
pub fn image_resolve(image: ?*CImage, event: ?*const CEvent) callconv(.c) bool {
    const i = image orelse return false;
    const reply = graphicsReplyOf(event) orelse return false;
    return i.image.resolve(reply.*);
}
pub fn image_draw(image: ?*const CImage, window: ?*CWindow, opts: CImageDrawOptions) callconv(.c) Result {
    const i = image orelse return .err_invalid;
    const w = window orelse return .err_invalid;
    if (opts.scale < 0 or opts.scale > 3) return .err_invalid;
    i.image.draw(w.window, .{
        .scale = @fromBackingInt(@intCast(opts.scale)),
        .z_index = if (opts.has_z_index) opts.z_index else null,
        .placeholder = opts.placeholder,
    }) catch return .err_range;
    return .ok;
}
pub fn image_cell_size(image: ?*const CImage, window: ?*const CWindow, cols: ?*u16, rows: ?*u16) callconv(.c) Result {
    const i = image orelse return .err_invalid;
    const w = window orelse return .err_invalid;
    const c = cols orelse return .err_invalid;
    const r = rows orelse return .err_invalid;
    const size = i.image.cellSize(w.window) catch return .err_range;
    c.* = size.cols;
    r.* = size.rows;
    return .ok;
}

fn terminalCleanup(t: *CTerminal, initialized: bool) void {
    const allocator = t.allocator.get();
    if (initialized) t.terminal.?.deinit();
    for (t.argv) |arg| allocator.free(arg);
    allocator.free(t.argv);
    if (t.cwd) |cwd| allocator.free(cwd);
    t.env.deinit();
    t.threaded.deinit();
    allocator.destroy(t);
}
fn terminalCreate(
    custom: ?*const CAllocator,
    cargv: [*]const CString,
    argc: usize,
    opts: CTerminalOptions,
) !*CTerminal {
    const cwd_src = sliceFrom(opts.working_directory.ptr, opts.working_directory.len) orelse
        return error.InvalidArgument;
    const initial_allocator = allocatorFrom(custom);
    const t = try initial_allocator.create(CTerminal);
    errdefer initial_allocator.destroy(t);
    t.allocator = .init(custom);
    const allocator = t.allocator.get();

    t.threaded = std.Io.Threaded.init(allocator, .{});
    errdefer t.threaded.deinit();
    t.env = .init(allocator);
    errdefer t.env.deinit();
    try populateEnv(&t.env, opts.environment, opts.environment_count);
    t.cwd = null;
    t.terminal = null;

    t.argv = try allocator.alloc([]const u8, argc);
    var made: usize = 0;
    errdefer {
        for (t.argv[0..made]) |arg| allocator.free(arg);
        allocator.free(t.argv);
    }
    for (0..argc) |i| {
        const arg = sliceFrom(cargv[i].ptr, cargv[i].len) orelse
            return error.InvalidArgument;
        t.argv[i] = try allocator.dupe(u8, arg);
        made += 1;
    }
    if (cwd_src.len > 0) t.cwd = try allocator.dupe(u8, cwd_src);
    errdefer if (t.cwd) |cwd| allocator.free(cwd);

    t.terminal = try Terminal.init(
        t.threaded.io(),
        allocator,
        t.argv,
        &t.env,
        .{
            .scrollback_size = opts.scrollback_size,
            .winsize = zigWinsize(opts.size),
            .initial_working_directory = t.cwd,
        },
        &t.write_buf,
    );
    return t;
}

fn validTerminalSize(size: CWinsize, scrollback_size: u16) bool {
    return size.rows > 0 and size.cols > 0 and
        scrollback_size <= std.math.maxInt(u16) - size.rows;
}

pub fn terminal_new(
    cargv: ?[*]const CString,
    argc: usize,
    opts: ?*const CTerminalOptions,
    out: ?*?*CTerminal,
) callconv(.c) Result {
    return terminal_new_with_allocator(null, cargv, argc, opts, out);
}
pub fn terminal_new_with_allocator(
    custom: ?*const CAllocator,
    cargv: ?[*]const CString,
    argc: usize,
    opts: ?*const CTerminalOptions,
    out: ?*?*CTerminal,
) callconv(.c) Result {
    const result = out orelse return .err_invalid;
    result.* = null;
    if (builtin.os.tag != .linux) return .err_unsupported;
    if (argc == 0) return .err_invalid;
    const options = opts orelse return .err_invalid;
    if (!validTerminalSize(options.size, options.scrollback_size)) return .err_range;
    const handle = terminalCreate(
        custom,
        cargv orelse return .err_invalid,
        argc,
        options.*,
    ) catch |err| return switch (err) {
        error.InvalidArgument, error.Invalid => .err_invalid,
        error.OutOfMemory => .err_oom,
        else => .err_io,
    };
    result.* = handle;
    return .ok;
}
pub fn terminal_free(terminal: ?*CTerminal) callconv(.c) void {
    if (comptime builtin.os.tag != .linux) {
        return;
    }
    if (terminal) |t| terminalCleanup(t, t.terminal != null);
}
pub fn terminal_spawn(terminal: ?*CTerminal) callconv(.c) Result {
    if (comptime builtin.os.tag != .linux) {
        return .err_unsupported;
    }
    const t = terminal orelse return .err_invalid;
    t.terminal.?.spawn() catch return .err_io;
    return .ok;
}
pub fn terminal_resize(terminal: ?*CTerminal, size: CWinsize) callconv(.c) Result {
    if (comptime builtin.os.tag != .linux) {
        return .err_unsupported;
    }
    const t = terminal orelse return .err_invalid;
    if (!validTerminalSize(size, t.terminal.?.scrollback_size)) return .err_range;
    t.terminal.?.resize(zigWinsize(size)) catch return .err_io;
    return .ok;
}
pub fn terminal_draw(terminal: ?*CTerminal, window: ?*CWindow) callconv(.c) Result {
    if (comptime builtin.os.tag != .linux) {
        return .err_unsupported;
    }
    const t = terminal orelse return .err_invalid;
    const w = window orelse return .err_invalid;
    t.terminal.?.draw(t.allocator.get(), w.window) catch return .err_oom;
    w.strings.compact(w.window.screen) catch {
        w.window.clear();
        return .err_oom;
    };
    return .ok;
}
pub fn terminal_update_key(terminal: ?*CTerminal, event: ?*const CEvent) callconv(.c) Result {
    if (comptime builtin.os.tag != .linux) {
        return .err_unsupported;
    }
    const t = terminal orelse return .err_invalid;
    const key = keyOf(event) orelse return .err_invalid;
    t.terminal.?.update(.{ .key_press = key.* }) catch return .err_io;
    return .ok;
}
pub fn terminal_try_event(terminal: ?*CTerminal, out: ?*CTerminalEvent, available: ?*bool) callconv(.c) Result {
    if (comptime builtin.os.tag != .linux) {
        return .err_unsupported;
    }
    const t = terminal orelse return .err_invalid;
    const o = out orelse return .err_invalid;
    const a = available orelse return .err_invalid;
    a.* = false;
    o.* = .{ .type = 0, .text = .empty };
    const maybe_ev = (t.terminal.?.tryEvent() catch return .err_io);
    const ev = maybe_ev orelse return .ok;
    a.* = true;
    switch (ev) {
        .exited => o.type = 1,
        .redraw => o.type = 2,
        .bell => o.type = 3,
        .title_change => |s| {
            o.type = 4;
            o.text = .init(s);
        },
        .pwd_change => |s| {
            o.type = 5;
            o.text = .init(s);
        },
    }
    return .ok;
}

pub fn tty_new(out: ?*?*CTty) callconv(.c) Result {
    return tty_new_with_allocator(null, out);
}
pub fn tty_new_with_allocator(custom: ?*const CAllocator, out: ?*?*CTty) callconv(.c) Result {
    const result = out orelse return .err_invalid;
    result.* = null;
    const initial_allocator = allocatorFrom(custom);
    const t = initial_allocator.create(CTty) catch return .err_oom;
    t.allocator = .init(custom);
    const allocator = t.allocator.get();
    t.threaded = std.Io.Threaded.init(allocator, .{});
    t.tty = null;
    t.winsize_handlers = @splat(null);
    t.tty = Tty.init(t.threaded.io(), &t.buffer) catch {
        t.threaded.deinit();
        allocator.destroy(t);
        return .err_io;
    };
    result.* = t;
    return .ok;
}
pub fn tty_free(tty: ?*CTty) callconv(.c) void {
    const t = tty orelse return;
    const allocator = t.allocator.get();
    if (t.tty) |x| x.deinit();
    t.threaded.deinit();
    allocator.destroy(t);
}
pub fn tty_winsize(tty: ?*CTty, out: ?*CWinsize) callconv(.c) Result {
    const t = tty orelse return .err_invalid;
    const o = out orelse return .err_invalid;
    const ws = t.tty.?.getWinsize() catch return .err_io;
    o.* = .{ .rows = ws.rows, .cols = ws.cols, .x_pixel = ws.x_pixel, .y_pixel = ws.y_pixel };
    return .ok;
}
pub fn tty_notify_winsize(tty: ?*CTty, callback: ?CWinsizeCallback, context: ?*anyopaque) callconv(.c) Result {
    if (comptime builtin.os.tag == .windows) return .err_unsupported;
    const t = tty orelse return .err_invalid;
    const cb = callback orelse return .err_invalid;
    for (&t.winsize_handlers) |*slot| {
        if (slot.* != null) continue;
        slot.* = .{ .callback = cb, .context = context };
        vaxis.tty.PosixTty.notifyWinsize(.{ .context = &slot.*.?, .callback = CWinsizeHandler.notify }) catch |err| {
            slot.* = null;
            return if (err == error.OutOfMemory) .err_oom else .err_io;
        };
        return .ok;
    }
    return .err_oom;
}
pub fn tty_remove_winsize_notify(tty: ?*CTty, callback: ?CWinsizeCallback, context: ?*anyopaque) callconv(.c) Result {
    if (comptime builtin.os.tag == .windows) return .err_unsupported;
    const t = tty orelse return .err_invalid;
    const cb = callback orelse return .err_invalid;
    for (&t.winsize_handlers) |*slot| {
        if (slot.*) |*handler| {
            if (handler.callback != cb or handler.context != context) continue;
            vaxis.tty.PosixTty.removeWinsize(.{ .context = handler, .callback = CWinsizeHandler.notify });
            slot.* = null;
            return .ok;
        }
    }
    return .ok;
}
pub fn tty_read(tty: ?*CTty, buf: ?[*]u8, capacity: usize, length: ?*usize) callconv(.c) Result {
    if (comptime builtin.os.tag == .windows) return .err_unsupported;
    const t = tty orelse return .err_invalid;
    const l = length orelse return .err_invalid;
    l.* = 0;
    if (capacity == 0) return .ok;
    const b = buf orelse return .err_invalid;
    l.* = t.tty.?.read(b[0..capacity]) catch return .err_io;
    return .ok;
}
pub fn tty_next_event(tty: ?*CTty, parser: ?*CParser, event: ?*?*const CEvent) callconv(.c) Result {
    if (comptime builtin.os.tag != .windows) return .err_unsupported;
    const t = tty orelse return .err_invalid;
    const p = parser orelse return .err_invalid;
    const out = event orelse return .err_invalid;
    out.* = null;
    clearParserEvent(p);
    const parsed = t.tty.?.nextEvent(&p.parser, p.allocator.get()) catch return .err_io;
    convertEvent(p, parsed);
    out.* = &p.event;
    return .ok;
}
pub fn runtime_new(tty: ?*CTty, opts: ?*const CRuntimeOptions, out: ?*?*CRuntime) callconv(.c) Result {
    return runtime_new_with_allocator(null, tty, opts, out);
}
pub fn runtime_new_with_allocator(
    custom: ?*const CAllocator,
    tty: ?*CTty,
    opts: ?*const CRuntimeOptions,
    out: ?*?*CRuntime,
) callconv(.c) Result {
    const result = out orelse return .err_invalid;
    result.* = null;
    const t = tty orelse return .err_invalid;
    const options = opts orelse return .err_invalid;
    const initial_allocator = allocatorFrom(custom);
    const r = initial_allocator.create(CRuntime) catch return .err_oom;
    r.allocator = .init(custom);
    const allocator = r.allocator.get();
    r.tty = t;
    r.env = .init(allocator);
    populateEnv(&r.env, options.environment, options.environment_count) catch |err| {
        r.env.deinit();
        allocator.destroy(r);
        return if (err == error.OutOfMemory) .err_oom else .err_invalid;
    };
    r.strings = .init(allocator);
    r.vx = Vaxis.init(t.threaded.io(), allocator, &r.env, .{}) catch {
        r.strings.deinit();
        r.env.deinit();
        allocator.destroy(r);
        return .err_oom;
    };
    // A paste is always collected in the C API, so it always has an allocator.
    r.vx.?.setPasteAllocator(allocator);
    result.* = r;
    return .ok;
}
pub fn runtime_free(runtime: ?*CRuntime) callconv(.c) void {
    const r = runtime orelse return;
    const allocator = r.allocator.get();
    if (r.vx) |*vx| vx.deinit(allocator, r.tty.tty.?.writer());
    r.strings.deinit();
    r.env.deinit();
    allocator.destroy(r);
}
pub fn runtime_resize(runtime: ?*CRuntime, size: CWinsize) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const allocator = r.allocator.get();
    r.vx.?.resize(
        allocator,
        r.tty.tty.?.writer(),
        zigWinsize(size),
    ) catch |err| return if (err == error.OutOfMemory) .err_oom else .err_io;
    r.strings.reset(allocator);
    return .ok;
}
pub fn runtime_window(runtime: ?*CRuntime) callconv(.c) ?*CWindow {
    const r = runtime orelse return null;
    const allocator = r.allocator.get();
    const out = allocator.create(CWindow) catch return null;
    out.* = .{ .allocator = &r.allocator, .window = r.vx.?.window(), .strings = &r.strings };
    return out;
}
pub fn runtime_render(runtime: ?*CRuntime) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    r.vx.?.render(r.tty.tty.?.writer()) catch return .err_io;
    return .ok;
}
pub fn runtime_enter_alt_screen(runtime: ?*CRuntime) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    r.vx.?.enterAltScreen(r.tty.tty.?.writer()) catch return .err_io;
    return .ok;
}
pub fn runtime_exit_alt_screen(runtime: ?*CRuntime) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    r.vx.?.exitAltScreen(r.tty.tty.?.writer()) catch return .err_io;
    return .ok;
}
pub fn runtime_query_terminal(runtime: ?*CRuntime, timeout_ns: u64) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    r.vx.?.queryTerminal(r.tty.tty.?.writer(), .fromNanoseconds(timeout_ns)) catch return .err_io;
    return .ok;
}
pub fn runtime_query_terminal_send(runtime: ?*CRuntime) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    r.vx.?.queryTerminalSend(r.tty.tty.?.writer()) catch return .err_io;
    return .ok;
}
pub fn runtime_query_terminal_finish(runtime: ?*CRuntime) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    r.vx.?.finishQueries();
    r.vx.?.enableDetectedFeatures(r.tty.tty.?.writer()) catch return .err_io;
    return .ok;
}
fn applyRuntimeEvent(vx: *Vaxis, e: *const CEvent) void {
    switch (e.type) {
        .key_press => {
            if (e.key.codepoint == Key.f3 and !vx.queries_done.load(.unordered)) {
                if (e.key.mods.shift) {
                    vx.caps.explicit_width = true;
                    vx.caps.unicode = .unicode;
                    vx.screen.width_method = .unicode;
                }
                if (e.key.mods.alt) vx.caps.scaled_text = true;
            }
        },
        .cap_kitty_keyboard => vx.caps.kitty_keyboard = true,
        .cap_kitty_graphics => vx.caps.kitty_graphics = true,
        .cap_kitty_graphics_features => vx.addGraphicsFeatures(e.graphics_features),
        .cap_rgb => vx.caps.rgb = true,
        .cap_sgr_pixels => vx.caps.sgr_pixels = true,
        .cap_unicode => {
            vx.caps.unicode = .unicode;
            vx.screen.width_method = .unicode;
        },
        .cap_color_scheme_updates => vx.caps.color_scheme_updates = true,
        .cap_multi_cursor => vx.caps.multi_cursor = true,
        .cap_program_status => vx.caps.program_status = true,
        .cap_clipboard => vx.caps.clipboard = true,
        .terminal_version => vx.setTerminalVersion(e.terminal_version),
        .cap_da1 => {
            vx.finishQueries();
            std.Io.futexWake(vx.io, std.atomic.Value(u32), &vx.query_futex, 10);
        },
        .winsize => {
            vx.state.in_band_resize = true;
            if (comptime builtin.os.tag != .windows) Tty.resetSignalHandler();
        },
        else => {},
    }
}

pub fn runtime_handle_event(runtime: ?*CRuntime, event: ?*const CEvent) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const e = event orelse return .err_invalid;
    if (r.vx) |*vx| {
        applyRuntimeEvent(vx, e);
    } else return .err_state;
    return .ok;
}
pub fn runtime_queue_refresh(runtime: ?*CRuntime) callconv(.c) void {
    if (runtime) |r| r.vx.?.queueRefresh();
}
fn caps(c: Vaxis.Capabilities) CCapabilities {
    return .{
        .kitty_keyboard = c.kitty_keyboard,
        .kitty_graphics = c.kitty_graphics,
        .no_color = c.no_color,
        .rgb = c.rgb,
        .sgr_pixels = c.sgr_pixels,
        .color_scheme_updates = c.color_scheme_updates,
        .explicit_width = c.explicit_width,
        .scaled_text = c.scaled_text,
        .multi_cursor = c.multi_cursor,
        .unicode_width = switch (c.unicode) {
            .wcwidth => 0,
            .unicode => 1,
            .no_zwj => 2,
        },
        .program_status = c.program_status,
        .kitty_graphics_features = @bitCast(c.kitty_graphics_features),
        .kitty_graphics_features_guessed = c.kitty_graphics_features_guessed,
    };
}
pub fn runtime_capabilities(runtime: ?*const CRuntime) callconv(.c) CCapabilities {
    return if (runtime) |r| caps(r.vx.?.caps) else capabilities_default();
}
pub fn runtime_set_mouse_mode(runtime: ?*CRuntime, enabled: bool) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    r.vx.?.setMouseMode(r.tty.tty.?.writer(), enabled) catch return .err_io;
    return .ok;
}
pub fn runtime_set_bracketed_paste(runtime: ?*CRuntime, enabled: bool) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    r.vx.?.setBracketedPaste(r.tty.tty.?.writer(), enabled) catch |err| return switch (err) {
        error.NoPasteAllocator => .err_state,
        else => .err_io,
    };
    return .ok;
}
pub fn runtime_set_title(runtime: ?*CRuntime, title: ?[*]const u8, len: usize) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const s = sliceFrom(title, len) orelse return .err_invalid;
    r.vx.?.setTitle(r.tty.tty.?.writer(), s) catch return .err_io;
    return .ok;
}
/// A NULL ptr means absent; a non-NULL ptr is a string, even when empty
fn optionalSlice(s: CString) error{Invalid}!?[]const u8 {
    const ptr = s.ptr orelse return if (s.len == 0) null else error.Invalid;
    return ptr[0..s.len];
}
fn programStatusFrom(c: CProgramStatus) error{Invalid}!Vaxis.ProgramStatus {
    const ProgramStatus = Vaxis.ProgramStatus;
    return .{
        .state = std.enums.fromInt(ProgramStatus.State, c.state) orelse return error.Invalid,
        // VAXIS_PROGRAM_STATUS_KIND_NONE is 0; the kinds follow in order
        .kind = if (c.kind == 0) null else std.enums.fromInt(
            ProgramStatus.Kind,
            c.kind - 1,
        ) orelse return error.Invalid,
        .id = try optionalSlice(c.id),
        .app = try optionalSlice(c.app),
        .title = try optionalSlice(c.title),
        .msg = try optionalSlice(c.msg),
        .progress = if (c.has_progress) c.progress else null,
    };
}
fn reportProgramStatus(vx: *Vaxis, writer: *std.Io.Writer, status: ?*const CProgramStatus) Result {
    const s = status orelse return .err_invalid;
    const report = programStatusFrom(s.*) catch return .err_invalid;
    vx.reportProgramStatus(writer, report) catch |err| return switch (err) {
        error.InvalidProgramStatusId, error.InvalidProgramStatusApp => .err_invalid,
        else => .err_io,
    };
    return .ok;
}
fn clearProgramStatus(vx: *Vaxis, writer: *std.Io.Writer, id: ?[*]const u8, len: usize) Result {
    const record = optionalSlice(.{ .ptr = id, .len = len }) catch return .err_invalid;
    vx.clearProgramStatus(writer, record) catch |err| return switch (err) {
        error.InvalidProgramStatusId => .err_invalid,
        else => .err_io,
    };
    return .ok;
}
pub fn runtime_report_program_status(runtime: ?*CRuntime, status: ?*const CProgramStatus) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    return reportProgramStatus(&r.vx.?, r.tty.tty.?.writer(), status);
}
pub fn runtime_clear_program_status(runtime: ?*CRuntime, id: ?[*]const u8, len: usize) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    return clearProgramStatus(&r.vx.?, r.tty.tty.?.writer(), id, len);
}
fn prepareImage(r: *CRuntime, out: ?*?*CImage) error{ Invalid, OutOfMemory }!*CImage {
    const o = out orelse return error.Invalid;
    o.* = null;
    return r.allocator.get().create(CImage) catch error.OutOfMemory;
}
pub fn runtime_load_image_memory(
    runtime: ?*CRuntime,
    data: ?[*]const u8,
    len: usize,
    out: ?*?*CImage,
) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const b = sliceFrom(data, len) orelse return .err_invalid;
    const allocator = r.allocator.get();
    const handle = prepareImage(r, out) catch |err| return if (err == error.OutOfMemory) .err_oom else .err_invalid;
    const img = r.vx.?.loadImage(allocator, r.tty.tty.?.writer(), .{ .mem = b }) catch |e| {
        allocator.destroy(handle);
        return switch (e) {
            error.OutOfMemory => .err_oom,
            error.UnsupportedImageFormat, error.ImageTooLarge => .err_invalid,
            else => .err_io,
        };
    };
    handle.* = .{ .allocator = r.allocator, .image = img };
    out.?.* = handle;
    return .ok;
}
pub fn runtime_transmit_image_path(
    runtime: ?*CRuntime,
    path: ?[*]const u8,
    len: usize,
    width: u16,
    height: u16,
    medium: c_int,
    format: c_int,
    out: ?*?*CImage,
) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const p = sliceFrom(path, len) orelse return .err_invalid;
    if (medium < 0 or medium > 2 or format < 0 or format > 2) return .err_invalid;
    const allocator = r.allocator.get();
    const handle = prepareImage(r, out) catch |err| return if (err == error.OutOfMemory) .err_oom else .err_invalid;
    const img = r.vx.?.transmitLocalImagePath(
        allocator,
        r.tty.tty.?.writer(),
        p,
        width,
        height,
        @fromBackingInt(@intCast(medium)),
        @fromBackingInt(@intCast(format)),
    ) catch {
        allocator.destroy(handle);
        return .err_io;
    };
    handle.* = .{ .allocator = r.allocator, .image = img };
    out.?.* = handle;
    return .ok;
}
pub fn runtime_transmit_image_base64(
    runtime: ?*CRuntime,
    data: ?[*]const u8,
    len: usize,
    width: u16,
    height: u16,
    format: c_int,
    out: ?*?*CImage,
) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const b = sliceFrom(data, len) orelse return .err_invalid;
    if (format < 0 or format > 2) return .err_invalid;
    const allocator = r.allocator.get();
    const handle = prepareImage(r, out) catch |err| return if (err == error.OutOfMemory) .err_oom else .err_invalid;
    const img = r.vx.?.transmitPreEncodedImage(
        r.tty.tty.?.writer(),
        b,
        width,
        height,
        @fromBackingInt(@intCast(format)),
    ) catch {
        allocator.destroy(handle);
        return .err_io;
    };
    handle.* = .{ .allocator = r.allocator, .image = img };
    out.?.* = handle;
    return .ok;
}
pub fn runtime_reserve_image_id(runtime: ?*CRuntime) callconv(.c) u32 {
    const r = runtime orelse return 0;
    return r.vx.?.reserveImageId(r.allocator.get()) catch 0;
}
pub fn runtime_release_image_id(runtime: ?*CRuntime, id: u32) callconv(.c) void {
    if (runtime) |r| r.vx.?.releaseImageId(id);
}
pub fn runtime_missing_images(runtime: ?*CRuntime, out: ?*?[*]const u32) callconv(.c) usize {
    const o = out orelse return 0;
    o.* = null;
    const r = runtime orelse return 0;
    const ids = r.vx.?.missingImages();
    o.* = ids.ptr;
    return ids.len;
}
pub fn runtime_has_image(runtime: ?*const CRuntime, id: u32) callconv(.c) bool {
    const r = runtime orelse return false;
    return r.vx.?.hasImage(id);
}
pub fn runtime_handle_graphics_reply(runtime: ?*CRuntime, event: ?*const CEvent) callconv(.c) bool {
    const r = runtime orelse return false;
    const reply = graphicsReplyOf(event) orelse return false;
    return r.vx.?.handleGraphicsReply(reply.*);
}
pub fn runtime_mark_images_missing(runtime: ?*CRuntime) callconv(.c) void {
    if (runtime) |r| r.vx.?.markImagesMissing();
}
pub fn runtime_transmit(runtime: ?*CRuntime, transmit: ?*const CTransmit, out: ?*?*CImage) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const t = transmit orelse return .err_invalid;
    const args = transmitArgs(t.*) orelse return .err_invalid;
    const allocator = r.allocator.get();
    const handle = prepareImage(r, out) catch |err| return if (err == error.OutOfMemory) .err_oom else .err_invalid;
    const img = r.vx.?.transmit(allocator, r.tty.tty.?.writer(), args.source, args.opts) catch |err| {
        allocator.destroy(handle);
        return switch (err) {
            error.OutOfMemory => .err_oom,
            error.InvalidImageSize,
            error.CompressionNeedsBytes,
            error.ImageTooLarge,
            error.InvalidImageId,
            => .err_invalid,
            error.NoGraphicsCapability => .err_state,
            else => .err_io,
        };
    };
    handle.* = .{ .allocator = r.allocator, .image = img };
    out.?.* = handle;
    return .ok;
}

pub fn runtime_add_frame(runtime: ?*CRuntime, image: ?*const CImage, frame: ?*const CFrame) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const i = image orelse return .err_invalid;
    const f = frame orelse return .err_invalid;
    const args = transmitArgs(.{
        .source = f.source,
        .data = f.data,
        .length = f.length,
        .size = f.size,
        .offset = f.offset,
        .format = f.format,
        .width = f.width,
        .height = f.height,
        .compress = f.compress,
        .transient = false,
        .quiet = 1,
        .number = 0,
        .id = 0,
        .batch = f.batch,
    }) orelse return .err_invalid;
    r.vx.?.addFrame(r.allocator.get(), r.tty.tty.?.writer(), i.image, args.source, .{
        .format = args.opts.format,
        .width = f.width,
        .height = f.height,
        .x = nonZero(f.x),
        .y = nonZero(f.y),
        .base_frame = nonZero(f.base_frame),
        .frame = nonZero(f.frame),
        .overwrite = f.overwrite,
        .background = if (f.has_background) f.background else null,
        .gap = nonZero(f.gap),
        .compress = f.compress,
        .batch = f.batch,
    }) catch |err| return animationError(err);
    return .ok;
}

pub fn runtime_animate(runtime: ?*CRuntime, image: ?*const CImage, animation: ?*const CAnimation) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const i = image orelse return .err_invalid;
    const a = animation orelse return .err_invalid;
    if (a.state < 0 or a.state > 3) return .err_invalid;
    r.vx.?.animate(r.tty.tty.?.writer(), i.image, .{
        .state = if (a.state == 0) null else @fromBackingInt(@intCast(a.state)),
        .loops = nonZero(a.loops),
        .current_frame = nonZero(a.current_frame),
        .frame = nonZero(a.frame),
        .gap = nonZero(a.gap),
    }, .{ .batch = a.batch }) catch |err| return animationError(err);
    return .ok;
}

pub fn runtime_compose_frames(
    runtime: ?*CRuntime,
    image: ?*const CImage,
    composition: ?*const CComposition,
) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const i = image orelse return .err_invalid;
    const c = composition orelse return .err_invalid;
    if (c.source_frame == 0 or c.dest_frame == 0) return .err_invalid;
    r.vx.?.composeFrames(r.tty.tty.?.writer(), i.image, .{
        .source_frame = c.source_frame,
        .dest_frame = c.dest_frame,
        .dest_x = nonZero(c.dest_x),
        .dest_y = nonZero(c.dest_y),
        .source_x = nonZero(c.source_x),
        .source_y = nonZero(c.source_y),
        .width = nonZero(c.width),
        .height = nonZero(c.height),
        .overwrite = c.overwrite,
    }, .{ .batch = c.batch }) catch |err| return animationError(err);
    return .ok;
}

fn animationError(err: anyerror) Result {
    return switch (err) {
        error.OutOfMemory => .err_oom,
        error.InvalidImageSize, error.CompressionNeedsBytes, error.ImageTooLarge => .err_invalid,
        error.NoGraphicsCapability, error.NoImageId => .err_state,
        else => .err_io,
    };
}

fn nonZero(value: anytype) ?@TypeOf(value) {
    return if (value == 0) null else value;
}

fn transmitArgs(t: CTransmit) ?struct { source: Vaxis.TransmitSource, opts: Vaxis.TransmitOptions } {
    const data = sliceFrom(t.data, t.length) orelse return null;
    if (t.format < 0 or t.format > 2 or t.quiet > 2) return null;
    const region: Vaxis.TransmitSource.Region = .{
        .path = data,
        .size = if (t.size == 0) null else t.size,
        .offset = if (t.offset == 0) null else t.offset,
    };
    const Tag = std.meta.Tag(Vaxis.TransmitSource);
    if (t.source < 0 or t.source > @backingInt(Tag.shared_memory)) return null;
    return .{
        .source = switch (@as(Tag, @fromBackingInt(@intCast(t.source)))) {
            .bytes => .{ .bytes = data },
            .base64 => .{ .base64 = data },
            .file => .{ .file = region },
            .temp_file => .{ .temp_file = region },
            .shared_memory => .{ .shared_memory = region },
        },
        .opts = .{
            .format = @fromBackingInt(@intCast(t.format)),
            .width = t.width,
            .height = t.height,
            .compress = t.compress,
            .transient = t.transient,
            .quiet = @fromBackingInt(@intCast(t.quiet)),
            .number = if (t.number == 0) null else t.number,
            .id = if (t.id == 0) null else t.id,
            .batch = t.batch,
        },
    };
}

test "transmitArgs" {
    const path = "/tmp/x";
    const base: CTransmit = .{
        .source = 2,
        .data = path,
        .length = path.len,
        .size = 10,
        .offset = 0,
        .format = 1,
        .width = 3,
        .height = 2,
        .compress = false,
        .transient = true,
        .quiet = 1,
        .number = 0,
        .id = 0,
        .batch = true,
    };
    const args = transmitArgs(base).?;
    try testing.expectEqualDeep(Vaxis.TransmitSource{ .file = .{ .path = path, .size = 10 } }, args.source);
    try testing.expectEqualDeep(
        Vaxis.TransmitOptions{ .format = .rgba, .width = 3, .height = 2, .transient = true, .batch = true },
        args.opts,
    );
    var t = base;
    t.source = 0;
    try testing.expectEqualDeep(Vaxis.TransmitSource{ .bytes = path }, transmitArgs(t).?.source);
    t.source = 5;
    try testing.expectEqual(null, transmitArgs(t));
    t = base;
    t.format = 3;
    try testing.expectEqual(null, transmitArgs(t));
    t = base;
    t.quiet = 2;
    try testing.expectEqual(kitty.Quiet.all, transmitArgs(t).?.opts.quiet);
    t.quiet = 3;
    try testing.expectEqual(null, transmitArgs(t));
    t = base;
    t.id = 0x0100_0101;
    try testing.expectEqual(0x0100_0101, transmitArgs(t).?.opts.id);
    t = base;
    try testing.expectEqual(null, transmitArgs(t).?.opts.number);
    t.number = 7;
    try testing.expectEqual(7, transmitArgs(t).?.opts.number);
}

test "image_resolve" {
    var image: CImage = .{ .allocator = undefined, .image = .{ .id = 0, .number = 7, .width = 1, .height = 1 } };
    var event: CEvent = .{ .type = .graphics_reply, .graphics_reply = .{ .image_id = 9, .image_number = 8 } };
    try testing.expect(!image_resolve(&image, &event));
    event.graphics_reply.image_number = 7;
    try testing.expect(image_resolve(&image, &event));
    try testing.expectEqual(9, image_id(&image));
    try testing.expect(!image_resolve(&image, null));
}

pub fn runtime_invalidate_image(runtime: ?*CRuntime, id: u32) callconv(.c) void {
    if (runtime) |r| r.vx.?.invalidateImage(id);
}
pub fn runtime_free_transmitted_image(runtime: ?*CRuntime, id: u32) callconv(.c) void {
    if (runtime) |r| r.vx.?.freeImage(r.tty.tty.?.writer(), id);
}
pub fn runtime_delete_images(runtime: ?*CRuntime, del: ?*const CImageDelete) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const d = del orelse return .err_invalid;
    const target = deleteTarget(d.*) orelse return .err_invalid;
    r.vx.?.deleteImages(r.tty.tty.?.writer(), target, .{ .free = d.free_data, .batch = d.batch }) catch return .err_io;
    return .ok;
}

pub fn runtime_place_relative(
    runtime: ?*CRuntime,
    image: ?*const CImage,
    opts: ?*const CPlaceRelative,
) callconv(.c) Result {
    const r = runtime orelse return .err_invalid;
    const i = image orelse return .err_invalid;
    const o = opts orelse return .err_invalid;
    r.vx.?.placeRelative(r.tty.tty.?.writer(), i.image, .{
        .parent = .{ .image_id = o.parent_id, .placement_id = nonZero(o.parent_placement_id) },
        .placement_id = nonZero(o.placement_id),
        .col_offset = o.col_offset,
        .row_offset = o.row_offset,
        .size = .{ .rows = nonZero(o.rows), .cols = nonZero(o.cols) },
        .z_index = if (o.z_index == 0) null else o.z_index,
    }) catch return .err_io;
    return .ok;
}

fn deleteTarget(d: CImageDelete) ?Vaxis.DeleteTarget {
    const Tag = std.meta.Tag(Vaxis.DeleteTarget);
    if (d.target < 0 or d.target > @backingInt(Tag.z_index)) return null;
    const placement_id: ?u32 = if (d.placement_id == 0) null else d.placement_id;
    return switch (@as(Tag, @fromBackingInt(@intCast(d.target)))) {
        .visible => .visible,
        .image => .{ .image = .{ .id = d.id, .placement_id = placement_id } },
        .number => .{ .number = .{ .number = d.id, .placement_id = placement_id } },
        .cursor => .cursor,
        .frames => .{ .frames = d.id },
        .cell => .{ .cell = .{ .col = d.col, .row = d.row } },
        .cell_z => .{ .cell_z = .{ .col = d.col, .row = d.row, .z = d.z } },
        .id_range => .{ .id_range = .{ .first = d.id, .last = d.last_id } },
        .column => .{ .column = d.col },
        .row => .{ .row = d.row },
        .z_index => .{ .z_index = d.z },
    };
}

test "deleteTarget" {
    const base: CImageDelete = .{
        .target = 0,
        .id = 5,
        .last_id = 9,
        .placement_id = 0,
        .col = 1,
        .row = 2,
        .z = -3,
        .free_data = false,
        .batch = false,
    };
    var d = base;
    d.target = 1;
    try testing.expectEqualDeep(Vaxis.DeleteTarget{ .image = .{ .id = 5 } }, deleteTarget(d).?);
    d.placement_id = 6;
    try testing.expectEqualDeep(Vaxis.DeleteTarget{ .image = .{ .id = 5, .placement_id = 6 } }, deleteTarget(d).?);
    d = base;
    d.target = 6;
    try testing.expectEqualDeep(Vaxis.DeleteTarget{ .cell_z = .{ .col = 1, .row = 2, .z = -3 } }, deleteTarget(d).?);
    d.target = 7;
    try testing.expectEqualDeep(Vaxis.DeleteTarget{ .id_range = .{ .first = 5, .last = 9 } }, deleteTarget(d).?);
    d.target = 11;
    try testing.expectEqual(null, deleteTarget(d));
    d.target = -1;
    try testing.expectEqual(null, deleteTarget(d));
}

/// The storage behind the opaque vaxis_event handle. Payloads are the
/// native vaxis types; accessors convert at the boundary
const CEvent = struct {
    type: EventType = .none,
    key: Key = .{ .codepoint = 0 },
    mouse: Mouse = .{ .col = 0, .row = 0, .button = .none, .mods = .{}, .type = .press },
    paste: []const u8 = "",
    clipboard_text: []const u8 = "",
    color_report: Color.Report = .{ .kind = .fg, .value = .{ 0, 0, 0 } },
    color_scheme: Color.Scheme = .dark,
    winsize: Winsize = .{ .rows = 0, .cols = 0, .x_pixel = 0, .y_pixel = 0 },
    cursor_position: Screen.Cursor = .{},
    terminal_version: []const u8 = "",
    graphics_reply: kitty.Status = .{},
    graphics_features: kitty.Features = .{},
};

/// vaxis_parser. Owns the current event and everything it points at
const CParser = struct {
    allocator: AllocatorState,
    parser: Parser,
    event: CEvent,
    text_buf: [256]u8,
    version_buf: [128]u8 = undefined,
    paste: ?[]const u8,
    clipboard: ?vaxis.clipboard.Contents = null,
};

pub fn parser_new() callconv(.c) ?*CParser {
    return parser_new_with_allocator(null);
}
pub fn parser_new_with_allocator(custom: ?*const CAllocator) callconv(.c) ?*CParser {
    const allocator = allocatorFrom(custom);
    const parser = allocator.create(CParser) catch return null;
    parser.* = .{
        .allocator = .init(custom),
        .parser = .{},
        .event = .{},
        .text_buf = undefined,
        .paste = null,
    };
    return parser;
}

pub fn parser_free(parser: ?*CParser) callconv(.c) void {
    const p = parser orelse return;
    const allocator = p.allocator.get();
    if (p.paste) |paste| allocator.free(paste);
    if (p.clipboard) |contents| contents.deinit(allocator);
    p.parser.deinit();
    allocator.destroy(p);
}

fn clearParserEvent(p: *CParser) void {
    p.event = .{};
    if (p.paste) |paste| {
        p.allocator.get().free(paste);
        p.paste = null;
    }
    if (p.clipboard) |contents| {
        contents.deinit(p.allocator.get());
        p.clipboard = null;
    }
}

pub fn parser_parse(
    parser: ?*CParser,
    input: ?[*]const u8,
    input_len: usize,
    event: ?*?*const CEvent,
    consumed: ?*usize,
) callconv(.c) Result {
    const p = parser orelse return .err_invalid;
    const out_event = event orelse return .err_invalid;
    const out_consumed = consumed orelse return .err_invalid;

    out_event.* = null;
    out_consumed.* = 0;

    // the previous event is only valid until this call
    clearParserEvent(p);

    if (input_len == 0) return .ok;
    const in = input orelse return .err_invalid;

    const result = p.parser.parse(in[0..input_len], p.allocator.get()) catch |err| {
        return switch (err) {
            error.OutOfMemory => .err_oom,
            error.InvalidUTF8 => .err_invalid_utf8,
        };
    };
    out_consumed.* = result.n;
    if (result.event) |ev| {
        convertEvent(p, ev);
        out_event.* = &p.event;
    }
    return .ok;
}

// Event accessors are NULL-safe and return zero values when the event is
// not of the matching type

pub fn event_get_type(event: ?*const CEvent) callconv(.c) EventType {
    const e = event orelse return .none;
    return e.type;
}

fn keyOf(event: ?*const CEvent) ?*const Key {
    const e = event orelse return null;
    return switch (e.type) {
        .key_press, .key_release => &e.key,
        else => null,
    };
}

pub fn event_key_codepoint(event: ?*const CEvent) callconv(.c) u32 {
    const key = keyOf(event) orelse return 0;
    return key.codepoint;
}

pub fn event_key_shifted_codepoint(event: ?*const CEvent) callconv(.c) u32 {
    const key = keyOf(event) orelse return 0;
    return key.shifted_codepoint orelse 0;
}

pub fn event_key_base_layout_codepoint(event: ?*const CEvent) callconv(.c) u32 {
    const key = keyOf(event) orelse return 0;
    return key.base_layout_codepoint orelse 0;
}

pub fn event_key_mods(event: ?*const CEvent) callconv(.c) u8 {
    const key = keyOf(event) orelse return 0;
    return @bitCast(key.mods);
}

pub fn event_key_text(event: ?*const CEvent) callconv(.c) CString {
    const key = keyOf(event) orelse return .empty;
    return .init(key.text orelse "");
}

pub fn event_key_matches(event: ?*const CEvent, codepoint: u32, mods: u8) callconv(.c) bool {
    const key = keyOf(event) orelse return false;
    if (codepoint > std.math.maxInt(u21)) return false;
    return key.matches(@intCast(codepoint), @bitCast(mods));
}

fn mouseOf(event: ?*const CEvent) ?*const Mouse {
    const e = event orelse return null;
    return if (e.type == .mouse) &e.mouse else null;
}

pub fn event_mouse_col(event: ?*const CEvent) callconv(.c) i16 {
    const mouse = mouseOf(event) orelse return 0;
    return mouse.col;
}

pub fn event_mouse_row(event: ?*const CEvent) callconv(.c) i16 {
    const mouse = mouseOf(event) orelse return 0;
    return mouse.row;
}

pub fn event_mouse_button(event: ?*const CEvent) callconv(.c) u8 {
    const mouse = mouseOf(event) orelse return 0;
    return @backingInt(mouse.button);
}

pub fn event_mouse_mods(event: ?*const CEvent) callconv(.c) u8 {
    const mouse = mouseOf(event) orelse return 0;
    return @as(u3, @bitCast(mouse.mods));
}

pub fn event_mouse_type(event: ?*const CEvent) callconv(.c) u8 {
    const mouse = mouseOf(event) orelse return 0;
    return @backingInt(mouse.type);
}

pub fn event_paste_text(event: ?*const CEvent) callconv(.c) CString {
    const e = event orelse return .empty;
    if (e.type != .paste) return .empty;
    return .init(e.paste);
}

pub fn event_clipboard_text(event: ?*const CEvent) callconv(.c) CString {
    const e = event orelse return .empty;
    if (e.type != .clipboard) return .empty;
    return .init(e.clipboard_text);
}

pub fn event_terminal_version(event: ?*const CEvent) callconv(.c) CString {
    const e = event orelse return .empty;
    if (e.type != .terminal_version) return .empty;
    return .init(e.terminal_version);
}

pub fn event_color_report_kind(event: ?*const CEvent) callconv(.c) u8 {
    const e = event orelse return 0;
    if (e.type != .color_report) return 0;
    return @backingInt(std.meta.activeTag(e.color_report.kind));
}

pub fn event_color_report_index(event: ?*const CEvent) callconv(.c) u8 {
    const e = event orelse return 0;
    if (e.type != .color_report) return 0;
    return switch (e.color_report.kind) {
        .index => |idx| idx,
        else => 0,
    };
}

pub fn event_color_report_rgb(event: ?*const CEvent) callconv(.c) CRgb {
    const zero: CRgb = .{ .r = 0, .g = 0, .b = 0 };
    const e = event orelse return zero;
    if (e.type != .color_report) return zero;
    const value = e.color_report.value;
    return .{ .r = value[0], .g = value[1], .b = value[2] };
}

pub fn event_color_scheme(event: ?*const CEvent) callconv(.c) u8 {
    const e = event orelse return 0;
    if (e.type != .color_scheme) return 0;
    return @backingInt(e.color_scheme);
}

pub fn event_winsize_rows(event: ?*const CEvent) callconv(.c) u16 {
    const e = event orelse return 0;
    if (e.type != .winsize) return 0;
    return e.winsize.rows;
}

pub fn event_winsize_cols(event: ?*const CEvent) callconv(.c) u16 {
    const e = event orelse return 0;
    if (e.type != .winsize) return 0;
    return e.winsize.cols;
}

pub fn event_winsize_x_pixel(event: ?*const CEvent) callconv(.c) u16 {
    const e = event orelse return 0;
    if (e.type != .winsize) return 0;
    return e.winsize.x_pixel;
}

pub fn event_winsize_y_pixel(event: ?*const CEvent) callconv(.c) u16 {
    const e = event orelse return 0;
    if (e.type != .winsize) return 0;
    return e.winsize.y_pixel;
}

pub fn event_cursor_position_row(event: ?*const CEvent) callconv(.c) u16 {
    const e = event orelse return 0;
    if (e.type != .cursor_position) return 0;
    return e.cursor_position.row;
}

pub fn event_cursor_position_col(event: ?*const CEvent) callconv(.c) u16 {
    const e = event orelse return 0;
    if (e.type != .cursor_position) return 0;
    return e.cursor_position.col;
}

fn graphicsReplyOf(event: ?*const CEvent) ?*const kitty.Status {
    const e = event orelse return null;
    return if (e.type == .graphics_reply) &e.graphics_reply else null;
}

pub fn event_graphics_features(event: ?*const CEvent) callconv(.c) u8 {
    const e = event orelse return 0;
    if (e.type != .cap_kitty_graphics_features) return 0;
    return @bitCast(e.graphics_features);
}
pub fn event_graphics_image_id(event: ?*const CEvent) callconv(.c) u32 {
    const reply = graphicsReplyOf(event) orelse return 0;
    return reply.image_id;
}

pub fn event_graphics_image_number(event: ?*const CEvent) callconv(.c) u32 {
    const reply = graphicsReplyOf(event) orelse return 0;
    return reply.image_number;
}

pub fn event_graphics_placement_id(event: ?*const CEvent) callconv(.c) u32 {
    const reply = graphicsReplyOf(event) orelse return 0;
    return reply.placement_id;
}

pub fn event_graphics_error(event: ?*const CEvent) callconv(.c) GraphicsError {
    const reply = graphicsReplyOf(event) orelse return .ok;
    const code = reply.err orelse return .ok;
    return switch (code) {
        inline else => |tag| @field(GraphicsError, @tagName(tag)),
    };
}

pub fn key_from_name(name: ?[*]const u8, name_len: usize) callconv(.c) u32 {
    const n = name orelse return 0;
    return Key.name_map.get(n[0..name_len]) orelse 0;
}

pub fn version() callconv(.c) [*:0]const u8 {
    // single-sourced from build.zig.zon
    return std.fmt.comptimePrint("{s}", .{build_options.version});
}
// ziglint-ignore-end: Z001 Z012

fn convertEvent(p: *CParser, event: vaxis.Event) void {
    // the tag mapping is comptime-checked: a vaxis.Event variant without a
    // matching EventType tag fails to compile
    p.event.type = switch (event) {
        inline else => |_, tag| @field(EventType, @tagName(tag)),
    };
    switch (event) {
        .key_press, .key_release => |key| p.event.key = copyKey(p, key),
        .mouse => |mouse| p.event.mouse = mouse,
        .paste => |text| {
            p.paste = text;
            p.event.paste = text;
        },
        .color_report => |report| p.event.color_report = report,
        .color_scheme => |scheme| p.event.color_scheme = scheme,
        .winsize => |winsize| p.event.winsize = winsize,
        .cursor_position => |position| p.event.cursor_position = position,
        .graphics_reply => |reply| p.event.graphics_reply = reply,
        .cap_kitty_graphics_features => |features| p.event.graphics_features = features,
        .terminal_version => |text| {
            // The parser's slice borrows its input buffer, which the caller may
            // reuse as soon as parse returns, so copy it like key text.
            var n = @min(text.len, p.version_buf.len);
            while (n < text.len and n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
            @memcpy(p.version_buf[0..n], text[0..n]);
            p.event.terminal_version = p.version_buf[0..n];
        },
        .clipboard => |contents| {
            p.clipboard = contents;
            for (contents.items) |item| {
                if (vaxis.clipboard.isPlainText(item.mime)) {
                    p.event.clipboard_text = item.data;
                    break;
                }
            }
        },
        // The C API reports the type of a clipboard types reply but has no
        // accessor for its data yet.
        .clipboard_types => |types| types.deinit(p.allocator.get()),
        else => {},
    }
}

fn copyKey(p: *CParser, key: Key) Key {
    var out = key;
    out.text = null;
    if (key.text) |text| {
        // Copy the text so it stays valid until the next parse call.
        // Oversized text is truncated at a codepoint boundary
        var n = @min(text.len, p.text_buf.len);
        while (n < text.len and n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(p.text_buf[0..n], text[0..n]);
        out.text = p.text_buf[0..n];
    }
    return out;
}

const testing = std.testing;

fn parseBytes(p: *CParser, input: []const u8, event: *?*const CEvent, n: *usize) Result {
    return parser_parse(p, input.ptr, input.len, event, n);
}

fn comptimeUpper(comptime name: []const u8) []const u8 {
    comptime {
        var out: [name.len]u8 = undefined;
        for (name, 0..) |char, i| out[i] = std.ascii.toUpper(char);
        const final = out;
        return &final;
    }
}

fn asInt(value: anytype) c_int {
    return switch (@typeInfo(@TypeOf(value))) {
        .@"enum" => @backingInt(value),
        else => @intCast(value),
    };
}

test "c api: conformance with vaxis.h" {
    @setEvalBranchQuota(100_000);
    const c = @import("vaxis_h");

    // the only transparent structs in the ABI
    try testing.expectEqual(@sizeOf(c.vaxis_string), @sizeOf(CString));
    try testing.expectEqual(@alignOf(c.vaxis_string), @alignOf(CString));
    try testing.expectEqual(@offsetOf(c.vaxis_string, "ptr"), @offsetOf(CString, "ptr"));
    try testing.expectEqual(@offsetOf(c.vaxis_string, "len"), @offsetOf(CString, "len"));
    try testing.expectEqual(@sizeOf(c.vaxis_rgb), @sizeOf(CRgb));
    inline for (.{ "r", "g", "b" }) |field| {
        try testing.expectEqual(@offsetOf(c.vaxis_rgb, field), @offsetOf(CRgb, field));
    }
    inline for (.{
        .{ c.vaxis_allocator_vtable, CAllocatorVTable }, .{ c.vaxis_allocator, CAllocator },
        .{ c.vaxis_winsize, CWinsize },                  .{ c.vaxis_color, CColor },
        .{ c.vaxis_style, CStyle },                      .{ c.vaxis_cell, CCell },
        .{ c.vaxis_segment, CSegment },                  .{ c.vaxis_print_result, CPrintResult },
        .{ c.vaxis_print_options, CPrintOptions },       .{ c.vaxis_window_options, CWindowOptions },
        .{ c.vaxis_capabilities, CCapabilities },        .{ c.vaxis_image_draw_options, CImageDrawOptions },
        .{ c.vaxis_env_var, CEnvVar },                   .{ c.vaxis_runtime_options, CRuntimeOptions },
        .{ c.vaxis_terminal_options, CTerminalOptions }, .{ c.vaxis_terminal_event, CTerminalEvent },
        .{ c.vaxis_program_status, CProgramStatus },
    }) |pair| {
        try testing.expectEqual(@sizeOf(pair[0]), @sizeOf(pair[1]));
        try testing.expectEqual(@alignOf(pair[0]), @alignOf(pair[1]));
    }

    // every event type has a matching VAXIS_EVENT_* value
    inline for (@typeInfo(EventType).@"enum".field_names, @typeInfo(EventType).@"enum".field_values) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_EVENT_" ++ comptimeUpper(name))),
            value,
        );
    }

    // result codes: ok is VAXIS_OK, errors are VAXIS_ERR_*
    inline for (@typeInfo(Result).@"enum".field_names, @typeInfo(Result).@"enum".field_values) |name, value| {
        const c_name = comptime if (std.mem.eql(u8, name, "ok"))
            "VAXIS_OK"
        else
            "VAXIS_" ++ comptimeUpper(name);
        try testing.expectEqual(asInt(@field(c, c_name)), value);
    }

    // every u21 key constant has a matching VAXIS_KEY_* define
    inline for (@typeInfo(Key).@"struct".decl_names) |name| {
        if (@TypeOf(@field(Key, name)) == u21) {
            try testing.expectEqual(
                asInt(@field(c, "VAXIS_KEY_" ++ comptimeUpper(name))),
                @field(Key, name),
            );
        }
    }

    // modifier bits are the packed struct bit positions
    inline for (@typeInfo(Key.Modifiers).@"struct".field_names, 0..) |name, i| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_MOD_" ++ comptimeUpper(name))),
            @as(u8, 1) << i,
        );
    }
    inline for (@typeInfo(Mouse.Modifiers).@"struct".field_names, 0..) |name, i| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_MOUSE_MOD_" ++ comptimeUpper(name))),
            @as(u8, 1) << i,
        );
    }

    // mouse buttons, mouse event types, color kinds, and color schemes
    inline for (
        @typeInfo(Mouse.Button).@"enum".field_names,
        @typeInfo(Mouse.Button).@"enum".field_values,
    ) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_MOUSE_" ++ comptimeUpper(name))),
            value,
        );
    }
    inline for (@typeInfo(Mouse.Type).@"enum".field_names, @typeInfo(Mouse.Type).@"enum".field_values) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_MOUSE_" ++ comptimeUpper(name))),
            value,
        );
    }
    inline for (
        @typeInfo(std.meta.Tag(Color.Kind)).@"enum".field_names,
        @typeInfo(std.meta.Tag(Color.Kind)).@"enum".field_values,
    ) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_COLOR_" ++ comptimeUpper(name))),
            value,
        );
    }
    inline for (
        @typeInfo(Color.Scheme).@"enum".field_names,
        @typeInfo(Color.Scheme).@"enum".field_values,
    ) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_COLOR_SCHEME_" ++ comptimeUpper(name))),
            value,
        );
    }

    inline for (
        @typeInfo(GraphicsError).@"enum".field_names,
        @typeInfo(GraphicsError).@"enum".field_values,
    ) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_GRAPHICS_" ++ comptimeUpper(name))),
            value,
        );
    }

    inline for (
        @typeInfo(vaxis.Image.TransmitFormat).@"enum".field_names,
        @typeInfo(vaxis.Image.TransmitFormat).@"enum".field_values,
    ) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_IMAGE_" ++ comptimeUpper(name))),
            value,
        );
    }

    inline for (@typeInfo(kitty.Features).@"struct".field_names, 0..) |name, bit| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_GRAPHICS_FEATURE_" ++ comptimeUpper(name))),
            1 << bit,
        );
    }

    const SourceTag = std.meta.Tag(Vaxis.TransmitSource);
    inline for (@typeInfo(SourceTag).@"enum".field_names, @typeInfo(SourceTag).@"enum".field_values) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_TRANSMIT_" ++ comptimeUpper(name))),
            value,
        );
    }
    try testing.expectEqual(@sizeOf(c.vaxis_transmit), @sizeOf(CTransmit));
    inline for (@typeInfo(CTransmit).@"struct".field_names) |name| {
        try testing.expectEqual(@offsetOf(c.vaxis_transmit, name), @offsetOf(CTransmit, name));
    }

    const DeleteTag = std.meta.Tag(Vaxis.DeleteTarget);
    inline for (@typeInfo(DeleteTag).@"enum".field_names, @typeInfo(DeleteTag).@"enum".field_values) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_DELETE_" ++ comptimeUpper(name))),
            value,
        );
    }
    try testing.expectEqual(@sizeOf(c.vaxis_image_delete), @sizeOf(CImageDelete));
    inline for (@typeInfo(CImageDelete).@"struct".field_names) |name| {
        try testing.expectEqual(@offsetOf(c.vaxis_image_delete, name), @offsetOf(CImageDelete, name));
    }

    inline for (.{
        .{ c.vaxis_frame, CFrame },
        .{ c.vaxis_animation, CAnimation },
        .{ c.vaxis_composition, CComposition },
    }) |pair| {
        try testing.expectEqual(@sizeOf(pair[0]), @sizeOf(pair[1]));
        inline for (@typeInfo(pair[1]).@"struct".field_names) |name| {
            try testing.expectEqual(@offsetOf(pair[0], name), @offsetOf(pair[1], name));
        }
    }
    try testing.expectEqual(1, c.VAXIS_ANIMATION_STOP);
    try testing.expectEqual(2, c.VAXIS_ANIMATION_WAIT);
    try testing.expectEqual(3, c.VAXIS_ANIMATION_LOOP);

    try testing.expectEqual(@sizeOf(c.vaxis_place_relative), @sizeOf(CPlaceRelative));
    inline for (@typeInfo(CPlaceRelative).@"struct".field_names) |name| {
        try testing.expectEqual(@offsetOf(c.vaxis_place_relative, name), @offsetOf(CPlaceRelative, name));
    }

    // program status fields, states, and kinds (offset by KIND_NONE = 0)
    inline for (@typeInfo(CProgramStatus).@"struct".field_names) |name| {
        try testing.expectEqual(@offsetOf(c.vaxis_program_status, name), @offsetOf(CProgramStatus, name));
    }
    inline for (
        @typeInfo(Vaxis.ProgramStatus.State).@"enum".field_names,
        @typeInfo(Vaxis.ProgramStatus.State).@"enum".field_values,
    ) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_PROGRAM_STATUS_" ++ comptimeUpper(name))),
            value,
        );
    }
    try testing.expectEqual(0, asInt(c.VAXIS_PROGRAM_STATUS_KIND_NONE));
    inline for (
        @typeInfo(Vaxis.ProgramStatus.Kind).@"enum".field_names,
        @typeInfo(Vaxis.ProgramStatus.Kind).@"enum".field_values,
    ) |name, value| {
        try testing.expectEqual(
            asInt(@field(c, "VAXIS_PROGRAM_STATUS_KIND_" ++ comptimeUpper(name))),
            value + 1,
        );
    }
}

test "c api: screen owns input strings and bounds overwritten storage" {
    var screen: ?*CScreen = null;
    try testing.expectEqual(.ok, screen_new(.{ .rows = 2, .cols = 8, .x_pixel = 80, .y_pixel = 160 }, &screen));
    defer screen_free(screen);
    const window = screen_window(screen) orelse return error.OutOfMemory;
    defer window_free(window);

    var input = [_]u8{'a'};
    const cell: CCell = .{
        .grapheme = .init(&input),
        .width = 1,
        .style = cStyle(.{}),
    };
    try testing.expectEqual(.ok, window_write_cell(window, 7, 1, &cell));
    input[0] = 'z';
    var actual: CCell = undefined;
    try testing.expectEqual(.ok, window_read_cell(window, 7, 1, &actual));
    try testing.expectEqualStrings("a", actual.grapheme.ptr.?[0..actual.grapheme.len]);

    for (0..70_000) |i| {
        input[0] = @intCast('a' + i % 26);
        try testing.expectEqual(.ok, window_write_cell(window, 7, 1, &cell));
    }
    try testing.expect(screen.?.strings.allocated_bytes <= 64 * 1024);
}

test "c api: environment entries are parsed and copied" {
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    const valid = [_]CEnvVar{.{ .key = .init("NO_COLOR"), .value = .init("1") }};
    try populateEnv(&map, &valid, valid.len);
    try testing.expectEqualStrings("1", map.get("NO_COLOR").?);

    const invalid = [_]CEnvVar{.{ .key = .init("BAD=KEY"), .value = .init("x") }};
    try testing.expectError(error.Invalid, populateEnv(&map, &invalid, invalid.len));
}

test "c api: runtime capability events update Vaxis state" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var vx = try Vaxis.init(std.testing.io, testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer writer.deinit();
    defer vx.deinit(testing.allocator, &writer.writer);

    var event: CEvent = .{ .type = .cap_kitty_graphics };
    applyRuntimeEvent(&vx, &event);
    try testing.expect(vx.caps.kitty_graphics);
    event.type = .cap_unicode;
    applyRuntimeEvent(&vx, &event);
    try testing.expectEqual(vaxis.gwidth.Method.unicode, vx.caps.unicode);
    event.type = .cap_program_status;
    applyRuntimeEvent(&vx, &event);
    try testing.expect(vx.caps.program_status);
    try testing.expect(caps(vx.caps).program_status);
    try testing.expect(!capabilities_default().program_status);
    event = .{ .type = .cap_kitty_graphics_features, .graphics_features = .{ .relative = true } };
    applyRuntimeEvent(&vx, &event);
    try testing.expectEqual(@as(u8, 0x02), event_graphics_features(&event));
    try testing.expectEqual(@as(u8, 0x02), caps(vx.caps).kitty_graphics_features);
    event.type = .winsize;
    applyRuntimeEvent(&vx, &event);
    try testing.expect(vx.state.in_band_resize);
}

test "c api: program status reports and clears" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var vx = try Vaxis.init(std.testing.io, testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer writer.deinit();
    defer vx.deinit(testing.allocator, &writer.writer);

    const blocked: CProgramStatus = .{
        .state = 3,
        .kind = 1,
        .id = .init("deploy/eu-west"),
        .app = .init("deploy"),
        .title = .init("EU West"),
        .msg = .init("Approve?\n"),
        .progress = 150,
        .has_progress = true,
    };
    try testing.expectEqual(.ok, reportProgramStatus(&vx, &writer.writer, &blocked));
    try testing.expectEqualStrings(
        "\x1b]7501;state=blocked:id=deploy/eu-west:kind=permission:progress=100:" ++
            "app=deploy:title=RVUgV2VzdA==:msg=QXBwcm92ZT8=\x1b\\",
        writer.written(),
    );

    // NULL strings, KIND_NONE, and has_progress = false are absent
    var status: CProgramStatus = .{
        .state = 1,
        .kind = 0,
        .id = .empty,
        .app = .empty,
        .title = .empty,
        .msg = .empty,
        .progress = 50,
        .has_progress = false,
    };
    writer.clearRetainingCapacity();
    try testing.expectEqual(.ok, reportProgramStatus(&vx, &writer.writer, &status));
    try testing.expectEqualStrings("\x1b]7501;state=working\x1b\\", writer.written());
    // a non-NULL empty title or msg is accepted and omitted
    status.title = .{ .ptr = "x", .len = 0 };
    status.msg = .{ .ptr = "x", .len = 0 };
    writer.clearRetainingCapacity();
    try testing.expectEqual(.ok, reportProgramStatus(&vx, &writer.writer, &status));
    try testing.expectEqualStrings("\x1b]7501;state=working\x1b\\", writer.written());

    // invalid input is rejected without writing anything
    writer.clearRetainingCapacity();
    const empty: CString = .{ .ptr = "x", .len = 0 };
    const dangling: CString = .{ .ptr = null, .len = 1 };
    const invalid = [_]CProgramStatus{
        .{
            .state = 5,
            .kind = 0,
            .id = .empty,
            .app = .empty,
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = -1,
            .kind = 0,
            .id = .empty,
            .app = .empty,
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = 3,
            .kind = 4,
            .id = .empty,
            .app = .empty,
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = 3,
            .kind = -1,
            .id = .empty,
            .app = .empty,
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = 0,
            .kind = 0,
            .id = empty,
            .app = .empty,
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = 0,
            .kind = 0,
            .id = .init("a//b"),
            .app = .empty,
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = 0,
            .kind = 0,
            .id = .empty,
            .app = empty,
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = 0,
            .kind = 0,
            .id = .empty,
            .app = .init("a b"),
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = 0,
            .kind = 0,
            .id = dangling,
            .app = .empty,
            .title = .empty,
            .msg = .empty,
            .progress = 0,
            .has_progress = false,
        },
        .{
            .state = 0,
            .kind = 0,
            .id = .empty,
            .app = .empty,
            .title = .empty,
            .msg = dangling,
            .progress = 0,
            .has_progress = false,
        },
    };
    for (&invalid) |*bad| try testing.expectEqual(.err_invalid, reportProgramStatus(&vx, &writer.writer, bad));
    try testing.expectEqual(.err_invalid, reportProgramStatus(&vx, &writer.writer, null));
    try testing.expectEqual(.err_invalid, clearProgramStatus(&vx, &writer.writer, "x", 0));
    try testing.expectEqual(.err_invalid, clearProgramStatus(&vx, &writer.writer, null, 1));
    try testing.expectEqual(.err_invalid, clearProgramStatus(&vx, &writer.writer, "a/", 2));
    try testing.expectEqual(@as(usize, 0), writer.written().len);
    try testing.expectEqual(.err_invalid, runtime_report_program_status(null, &blocked));
    try testing.expectEqual(.err_invalid, runtime_clear_program_status(null, null, 0));

    try testing.expectEqual(.ok, clearProgramStatus(&vx, &writer.writer, null, 0));
    try testing.expectEqual(.ok, clearProgramStatus(&vx, &writer.writer, "deploy", 6));
    try testing.expectEqualStrings(
        "\x1b]7501;state=clear\x1b\\\x1b]7501;state=clear:id=deploy\x1b\\",
        writer.written(),
    );

    var failing: std.Io.Writer = .failing;
    try testing.expectEqual(.err_io, reportProgramStatus(&vx, &failing, &blocked));
    try testing.expectEqual(.err_io, clearProgramStatus(&vx, &failing, null, 0));
}

test "c api: terminal dimensions are validated" {
    try testing.expect(!validTerminalSize(.{ .rows = 0, .cols = 80, .x_pixel = 0, .y_pixel = 0 }, 0));
    try testing.expect(!validTerminalSize(.{ .rows = 24, .cols = 0, .x_pixel = 0, .y_pixel = 0 }, 0));
    try testing.expect(!validTerminalSize(.{ .rows = 65_000, .cols = 80, .x_pixel = 0, .y_pixel = 0 }, 1_000));
    try testing.expect(validTerminalSize(.{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 }, 500));
}

test "c api: plain keypress with text" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, "a", &event, &n));
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(EventType.key_press, event_get_type(event));
    try testing.expectEqual(@as(u32, 'a'), event_key_codepoint(event));
    const text = event_key_text(event);
    try testing.expectEqualStrings("a", text.ptr.?[0..text.len]);
    try testing.expect(event_key_matches(event, 'a', 0));
    try testing.expect(!event_key_matches(event, 'b', 0));
}

test "c api: kitty shift+a" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    const input = "\x1b[97:65;2u";
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, input, &event, &n));
    try testing.expectEqual(input.len, n);
    try testing.expectEqual(EventType.key_press, event_get_type(event));
    try testing.expectEqual(@as(u32, 'a'), event_key_codepoint(event));
    try testing.expectEqual(@as(u32, 'A'), event_key_shifted_codepoint(event));
    try testing.expectEqual(@as(u8, 1), event_key_mods(event)); // VAXIS_MOD_SHIFT
    try testing.expect(event_key_matches(event, 'a', 1));
    try testing.expect(event_key_matches(event, 'A', 0));
}

test "c api: sgr mouse motion" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    const input = "\x1b[<35;1;1m";
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, input, &event, &n));
    try testing.expectEqual(EventType.mouse, event_get_type(event));
    try testing.expectEqual(@as(i16, 0), event_mouse_col(event));
    try testing.expectEqual(@as(i16, 0), event_mouse_row(event));
    try testing.expectEqual(@as(u8, 3), event_mouse_button(event)); // VAXIS_MOUSE_NONE
    try testing.expectEqual(@as(u8, 2), event_mouse_type(event)); // VAXIS_MOUSE_MOTION
    // key accessors return zero values for a mouse event
    try testing.expectEqual(@as(u32, 0), event_key_codepoint(event));
    try testing.expectEqual(@as(usize, 0), event_key_text(event).len);
}

test "c api: osc 52 clipboard text is parser-owned" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    const input = "\x1b]52;c;b3NjNTIgcGFzdGU=\x1b\\";
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, input, &event, &n));
    try testing.expectEqual(EventType.clipboard, event_get_type(event));
    const text = event_clipboard_text(event);
    try testing.expectEqualStrings("osc52 paste", text.ptr.?[0..text.len]);
    try testing.expectEqual(@as(usize, 0), event_paste_text(event).len);
    // the next parse releases the reply; free must not double free
    try testing.expectEqual(.ok, parseBytes(parser, "a", &event, &n));
    try testing.expectEqual(EventType.key_press, event_get_type(event));
}

test "c api: incomplete sequence yields null event and zero consumed" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    const input = "\x1b[";
    var event: ?*const CEvent = null;
    var n: usize = 1;
    try testing.expectEqual(.ok, parseBytes(parser, input, &event, &n));
    try testing.expectEqual(@as(?*const CEvent, null), event);
    try testing.expectEqual(EventType.none, event_get_type(event));
    try testing.expectEqual(@as(usize, 0), n);
}

test "c api: in-band resize" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    const input = "\x1b[48;24;80;480;1440t";
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, input, &event, &n));
    try testing.expectEqual(EventType.winsize, event_get_type(event));
    try testing.expectEqual(@as(u16, 24), event_winsize_rows(event));
    try testing.expectEqual(@as(u16, 80), event_winsize_cols(event));
    try testing.expectEqual(@as(u16, 1440), event_winsize_x_pixel(event));
    try testing.expectEqual(@as(u16, 480), event_winsize_y_pixel(event));
}

test "c api: cursor position event accessors" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);
    var pending: Parser.CursorPositionRequests = .{ .io = testing.io };
    pending.request();
    parser.parser.cursor_position_requests = &pending;

    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, "\x1b[12;34R", &event, &n));
    try testing.expectEqual(EventType.cursor_position, event_get_type(event));
    try testing.expectEqual(@as(u16, 11), event_cursor_position_row(event));
    try testing.expectEqual(@as(u16, 33), event_cursor_position_col(event));
    try testing.expectEqual(@as(u16, 0), event_cursor_position_row(null));
    try testing.expectEqual(@as(u16, 0), event_cursor_position_col(null));

    try testing.expectEqual(.ok, parseBytes(parser, "x", &event, &n));
    try testing.expectEqual(@as(u16, 0), event_cursor_position_row(event));
    try testing.expectEqual(@as(u16, 0), event_cursor_position_col(event));
}

test "c api: graphics reply accessors" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);
    var event: ?*const CEvent = null;
    var n: usize = 0;

    try testing.expectEqual(.ok, parseBytes(parser, "\x1b_Gi=7,I=2,p=3;OK\x1b\\", &event, &n));
    try testing.expectEqual(EventType.graphics_reply, event_get_type(event));
    try testing.expectEqual(@as(u32, 7), event_graphics_image_id(event));
    try testing.expectEqual(@as(u32, 2), event_graphics_image_number(event));
    try testing.expectEqual(@as(u32, 3), event_graphics_placement_id(event));
    try testing.expectEqual(GraphicsError.ok, event_graphics_error(event));

    try testing.expectEqual(.ok, parseBytes(parser, "\x1b_Gi=9;ENOENT:gone\x1b\\", &event, &n));
    try testing.expectEqual(@as(u32, 9), event_graphics_image_id(event));
    try testing.expectEqual(@as(u32, 0), event_graphics_placement_id(event));
    try testing.expectEqual(GraphicsError.not_found, event_graphics_error(event));

    try testing.expectEqual(.ok, parseBytes(parser, "x", &event, &n));
    try testing.expectEqual(@as(u32, 0), event_graphics_image_id(event));
    try testing.expectEqual(GraphicsError.ok, event_graphics_error(null));
}

test "c api: color report" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    const input = "\x1b]11;rgb:ffff/8080/0000\x1b\\";
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, input, &event, &n));
    try testing.expectEqual(EventType.color_report, event_get_type(event));
    try testing.expectEqual(@as(u8, 1), event_color_report_kind(event)); // VAXIS_COLOR_BG
    const rgb = event_color_report_rgb(event);
    try testing.expectEqual(@as(u8, 0xff), rgb.r);
    try testing.expectEqual(@as(u8, 0x80), rgb.g);
    try testing.expectEqual(@as(u8, 0x00), rgb.b);
}

test "c api: malformed osc payload is consumed with a null event" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    const input = "\x1b]4;1;rgb:zz/zz/zz\x1b\\";
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, input, &event, &n));
    try testing.expectEqual(@as(?*const CEvent, null), event);
    try testing.expectEqual(input.len, n);
}

test "c api: oversized grapheme text is truncated at a utf8 boundary" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    // one grapheme cluster larger than the 256 byte text buffer
    const repeated: [60][6]u8 = @splat("\xE2\x98\xBA\xE2\x80\x8D".*);
    const input = std.mem.asBytes(&repeated) ++ "\xE2\x98\xBA";
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, input, &event, &n));
    try testing.expectEqual(input.len, n);
    try testing.expectEqual(EventType.key_press, event_get_type(event));
    try testing.expectEqual(@as(u32, Key.multicodepoint), event_key_codepoint(event));

    const text = event_key_text(event);
    try testing.expect(text.len < input.len); // truncated
    try testing.expect(text.len <= 256);
    try testing.expect(std.unicode.utf8ValidateSlice(text.ptr.?[0..text.len])); // but never split
}

test "c api: key name lookup" {
    try testing.expectEqual(@as(u32, Key.enter), key_from_name("enter", 5));
    try testing.expectEqual(@as(u32, Key.f1), key_from_name("f1", 2));
    try testing.expectEqual(@as(u32, 0), key_from_name("not_a_key", 9));
}

test "c api: null arguments" {
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.err_invalid, parser_parse(null, "a", 1, &event, &n));
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);
    try testing.expectEqual(.err_invalid, parser_parse(parser, null, 1, &event, &n));
    try testing.expectEqual(.err_invalid, parser_parse(parser, "a", 1, null, &n));
    try testing.expectEqual(.err_invalid, parser_parse(parser, "a", 1, &event, null));
    // accessors are NULL-safe
    try testing.expectEqual(EventType.none, event_get_type(null));
    try testing.expectEqual(@as(u32, 0), event_key_codepoint(null));
    try testing.expectEqual(@as(?[*]const u8, null), event_key_text(null).ptr);
    try testing.expect(!event_key_matches(null, 'a', 0));
}

test "c api: xtversion event without an allocator" {
    const parser = parser_new() orelse return error.OutOfMemory;
    defer parser_free(parser);

    // The C parser never takes an allocator for parsing, so this is the path a
    // default application uses: the reply must still arrive.
    var event: ?*const CEvent = null;
    var n: usize = 0;
    try testing.expectEqual(.ok, parseBytes(parser, "\x1bP>|kitty(0.42.2)\x1b\\", &event, &n));
    try testing.expectEqual(n, "\x1bP>|kitty(0.42.2)\x1b\\".len);
    try testing.expectEqual(EventType.terminal_version, event_get_type(event));
    // Copied into the parser, because the parsed slice only borrows its input.
    try testing.expectEqualStrings("kitty(0.42.2)", event.?.terminal_version);
}

test "c api: image tracking accepts null arguments" {
    var ids: ?[*]const u32 = &.{1};
    try testing.expectEqual(0, runtime_reserve_image_id(null));
    try testing.expectEqual(0, runtime_missing_images(null, &ids));
    try testing.expectEqual(null, ids);
    try testing.expectEqual(0, runtime_missing_images(null, null));
    try testing.expect(!runtime_has_image(null, 1));
    try testing.expect(!runtime_handle_graphics_reply(null, null));
    runtime_release_image_id(null, 1);
    runtime_mark_images_missing(null);
}

test "c api: image tracking" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var runtime: CRuntime = .{
        .allocator = .init(null),
        .tty = undefined,
        .env = undefined,
        .strings = undefined,
        .vx = null,
    };
    const gpa = runtime.allocator.get();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    runtime.vx = try Vaxis.init(testing.io, gpa, &env, .{});
    const vx = &runtime.vx.?;
    defer vx.deinit(gpa, &discard.writer);
    vx.caps.kitty_graphics = true;
    try vx.resize(gpa, &discard.writer, .{ .rows = 1, .cols = 2, .x_pixel = 0, .y_pixel = 0 });

    const id = runtime_reserve_image_id(&runtime);
    vx.window().writeCell(0, 0, .{ .image = .{ .img_id = id, .options = .{} } });
    var ids: ?[*]const u32 = null;
    try testing.expectEqual(1, runtime_missing_images(&runtime, &ids));
    try testing.expectEqual(id, ids.?[0]);

    _ = try vx.transmit(
        gpa,
        &discard.writer,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .id = id },
    );
    try testing.expect(runtime_has_image(&runtime, id));
    try testing.expectEqual(0, runtime_missing_images(&runtime, &ids));
    runtime_mark_images_missing(&runtime);
    try testing.expectEqual(1, runtime_missing_images(&runtime, &ids));
    vx.image_tracker.markSent(id);

    const evicted: CEvent = .{ .type = .graphics_reply, .graphics_reply = .{ .image_id = id, .err = .not_found } };
    try testing.expect(runtime_handle_graphics_reply(&runtime, &evicted));
    try testing.expect(!runtime_has_image(&runtime, id));
    try testing.expectEqual(1, runtime_missing_images(&runtime, &ids));

    runtime_release_image_id(&runtime, id);
    try testing.expectEqual(0, runtime_missing_images(&runtime, &ids));
}
