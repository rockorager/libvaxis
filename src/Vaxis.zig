const std = @import("std");
const atomic = std.atomic;
const base64Encoder = std.base64.standard.Encoder;
const assert = std.debug.assert;
const builtin = @import("builtin");

const Cell = @import("Cell.zig");
const Hyperlink = Cell.Hyperlink;
const Style = Cell.Style;
const clipboard = @import("clipboard.zig");
const ctlseqs = @import("ctlseqs.zig");
const kitty = @import("graphics/kitty.zig");
const gwidth = @import("gwidth.zig");
const Image = @import("Image.zig");
const ImageList = @import("ImageList.zig");
const ImageTracker = @import("ImageTracker.zig");
const InternalScreen = @import("InternalScreen.zig");
const Key = @import("Key.zig");
const KittyFlags = Key.KittyFlags;
const Winsize = @import("main.zig").Winsize;
const Mouse = @import("Mouse.zig");
const Shape = Mouse.Shape;
const CursorPositionRequests = @import("Parser.zig").CursorPositionRequests;
const Screen = @import("Screen.zig");
const Cursor = Screen.Cursor;
const unicode = @import("unicode.zig");
const Window = @import("Window.zig");

const Vaxis = @This();

const log = std.log.scoped(.vaxis);

pub const Capabilities = struct {
    kitty_keyboard: bool = false,
    kitty_graphics: bool = false,
    /// Graphics features beyond the basics
    kitty_graphics_features: kitty.Features = .{},
    /// The terminal answered no feature query, so the features are those of
    /// kitty 0.28, assumed and not confirmed. enableDetectedFeatures then
    /// probes animation and placeholders, and their replies replace the
    /// guess.
    kitty_graphics_features_guessed: bool = false,
    no_color: bool = false,
    rgb: bool = false,
    unicode: gwidth.Method = .wcwidth,
    sgr_pixels: bool = false,
    color_scheme_updates: bool = false,
    explicit_width: bool = false,
    scaled_text: bool = false,
    multi_cursor: bool = false,
    /// The terminal answered the Program Status Protocol (OSC 7501) query
    program_status: bool = false,
    /// The terminal supports the kitty clipboard protocol and its paste
    /// events (OSC 5522 and mode 5522)
    clipboard: bool = false,
    /// The terminal's self-reported identification from the XTVERSION reply,
    /// stored inline. vaxis reads XTVERSION but had nowhere to keep the answer.
    terminal_version_len: u8 = 0,
    terminal_version_buf: [128]u8 = undefined,
};

pub const Options = struct {
    kitty_keyboard_flags: KittyFlags = .{},
};

io: std.Io,
env_map: *std.process.Environ.Map,

/// The allocator for the text of a paste, set when the application enables
/// bracketed paste or requests the clipboard. The input thread reads it.
paste: struct {
    mutex: std.Io.Mutex = .init,
    allocator: ?std.mem.Allocator = null,
} = .{},

/// The plain text of the last copy over OSC 5522, kept until the terminal
/// replies, to send over OSC 52 if the terminal refuses the write
pending_copy: ?struct {
    alloc: std.mem.Allocator,
    text: []u8,
    location: clipboard.Location,
} = null,

/// the screen we write to
screen: Screen,
/// The last screen we drew. We keep this so we can efficiently update on
/// the next render
screen_last: InternalScreen,

caps: Capabilities = .{},

opts: Options = .{},

/// if we should redraw the entire screen on the next render
refresh: bool = false,
/// caps.kitty_graphics as of the last render. Placeholder cells draw
/// differently once graphics turn up, so render redraws everything then.
rendered_graphics: bool = false,

/// blocks the main thread until a DA1 query has been received, or the
/// futex times out
query_futex: atomic.Value(u32) = atomic.Value(u32).init(0),

/// Serialises opening the capability query window (queryTerminalSend) and
/// closing it (finishQueries), which run on different threads: the reader
/// thread closes it on DA1, the queryTerminal caller on timeout.
query_mutex: std.Io.Mutex = .init,

/// If Queries were sent, we set this to false. We reset to true when all queries are complete, by
/// calling finishQueries.
queries_done: atomic.Value(bool) = atomic.Value(bool).init(true),

/// Outstanding application cursor position queries and their idle deadline.
/// Shared with the input parser.
cursor_position_requests: CursorPositionRequests,

// images
/// Starts at random, so programs that share a terminal rarely pick the
/// same ids. Like kitty's icat, vaxis uses only ids with a nonzero top byte
/// and nonzero middle bytes. That leaves 8-bit and 24-bit ids to programs
/// that cannot write all of an id in a Unicode placeholder.
next_img_id: u32 = 1,
image_tracker: ImageTracker = .{},

/// Running inside tmux, from $TMUX. Set it before the first resize.
/// Graphics commands go through tmux's passthrough, and images draw with
/// Unicode placeholders, since placements would land in the wrong spot.
/// Passthrough needs `set -g allow-passthrough all`: with `on`, tmux drops
/// commands sent while it redraws the window, such as right after
/// enterAltScreen. tmux inside tmux gets no graphics.
///
/// queryTerminal also sends a DA1 to the outer terminal, so its graphics
/// replies, and then a second DA1 reply, arrive after queryTerminal
/// returns. The Loop posts cap_kitty_graphics when graphics turn up then,
/// if the app's Event has that field. The next render shows the images.
tmux: bool = false,

sgr: enum {
    standard,
    legacy,
} = .standard,

/// Enable workarounds for escape sequence handling issues/bugs in terminals
/// So far this just enables a UL escape sequence workaround for conpty
enable_workarounds: bool = true,

state: struct {
    /// if we are in the alt screen
    alt_screen: bool = false,
    /// if we have entered kitty keyboard
    kitty_keyboard: bool = false,
    bracketed_paste: bool = false,
    clipboard_paste_events: bool = false,
    mouse: bool = false,
    pixel_mouse: bool = false,
    color_scheme_updates: bool = false,
    in_band_resize: bool = false,
    changed_default_fg: bool = false,
    changed_default_bg: bool = false,
    changed_cursor_color: bool = false,
    changed_secondary_cursor_color: bool = false,
    /// Titles pushed with pushTitle and not yet popped.
    title_depth: u8 = 0,
    cursor: Cursor = .{},
    /// Hash of the secondary cursors on the terminal, or 0 for none.
    cursor_secondary_hash: u64 = 0,
    /// A kitty graphics feature query was answered
    graphics_features_answered: bool = false,
    /// A synchronized update is open. The next render ends it.
    sync_open: bool = false,
    /// enableDetectedFeatures sent the graphics probes
    graphics_probes_sent: bool = false,
} = .{},

/// Initialize Vaxis with runtime options
// ziglint-ignore: Z023 -- public parameter order
pub fn init(io: std.Io, alloc: std.mem.Allocator, env_map: *std.process.Environ.Map, opts: Options) !Vaxis {
    return .{
        .io = io,
        .env_map = env_map,
        .opts = opts,
        .screen = .{},
        .screen_last = try .init(alloc, 0, 0),
        .cursor_position_requests = .{ .io = io },
        .next_img_id = randomImageId(io),
        .tmux = env_map.get("TMUX") != null,
    };
}

/// Resets the terminal to it's original state. If an allocator is
/// passed, this will free resources associated with Vaxis. This is left as an
/// optional so applications can choose to not free resources when the
/// application will be exiting anyways
pub fn deinit(self: *Vaxis, alloc: ?std.mem.Allocator, tty: *std.Io.Writer) void {
    // ziglint-ignore: Z026 -- best effort while the app exits
    self.freeReleasedImages(tty) catch {};
    // ziglint-ignore: Z026 -- best effort while the app exits
    self.resetState(tty) catch {};
    self.clearPendingCopy();

    if (alloc) |a| {
        self.screen.deinit(a);
        self.screen_last.deinit(a);
        self.image_tracker.deinit(a);
    }
    self.* = undefined;
}

/// resets enabled features, sends cursor to home and clears below cursor
pub fn resetState(self: *Vaxis, tty: *std.Io.Writer) !void {
    // always show the cursor on state reset
    // ziglint-ignore: Z026 -- best effort while the app exits
    tty.writeAll(ctlseqs.show_cursor) catch {};
    if (self.state.sync_open) {
        try tty.writeAll(ctlseqs.sync_reset);
        self.state.sync_open = false;
    }
    // ziglint-ignore: Z026 -- best effort while the app exits
    tty.writeAll(ctlseqs.sgr_reset) catch {};
    if (self.screen.cursor_shape != .default) {
        // In many terminals, `.default` will set to the configured cursor shape. Others, it will
        // change to a blinking block.
        // ziglint-ignore: Z026 -- best effort while the app exits
        tty.print(ctlseqs.cursor_shape, .{@backingInt(Cell.CursorShape.default)}) catch {};
    }
    if (self.state.kitty_keyboard) {
        try tty.writeAll(ctlseqs.csi_u_pop);
        self.state.kitty_keyboard = false;
    }
    if (self.state.mouse) {
        try self.setMouseMode(tty, false);
    }
    if (self.state.bracketed_paste) {
        try self.setBracketedPaste(tty, false);
    }
    if (self.state.clipboard_paste_events) {
        try self.setClipboardPasteEvents(tty, false);
    }
    if (self.state.cursor_secondary_hash != 0) {
        try tty.writeAll(ctlseqs.reset_secondary_cursors);
        self.state.cursor_secondary_hash = 0;
    }
    if (self.state.changed_secondary_cursor_color) {
        try tty.writeAll(ctlseqs.secondary_cursors_color_reset);
        self.state.changed_secondary_cursor_color = false;
    }
    if (self.state.alt_screen) {
        try tty.writeAll(ctlseqs.home);
        try tty.writeAll(ctlseqs.erase_below_cursor);
        try self.exitAltScreen(tty);
    } else {
        try tty.writeByte('\r');
        var i: u16 = 0;
        while (i < self.state.cursor.row) : (i += 1) {
            try tty.writeAll(ctlseqs.ri);
        }
        try tty.writeAll(ctlseqs.erase_below_cursor);
    }
    if (self.state.color_scheme_updates) {
        try tty.writeAll(ctlseqs.color_scheme_reset);
        self.state.color_scheme_updates = false;
    }
    if (self.state.in_band_resize) {
        try tty.writeAll(ctlseqs.in_band_resize_reset);
        self.state.in_band_resize = false;
    }
    if (self.state.changed_default_fg) {
        try tty.writeAll(ctlseqs.osc10_reset);
        self.state.changed_default_fg = false;
    }
    if (self.state.changed_default_bg) {
        try tty.writeAll(ctlseqs.osc11_reset);
        self.state.changed_default_bg = false;
    }
    if (self.state.changed_cursor_color) {
        try tty.writeAll(ctlseqs.osc12_reset);
        self.state.changed_cursor_color = false;
    }
    while (self.state.title_depth > 0) : (self.state.title_depth -= 1) {
        try tty.writeAll(ctlseqs.title_pop);
    }

    try tty.flush();
}

/// resize allocates a slice of cells equal to the number of cells
/// required to display the screen (ie width x height). Any previous screen is
/// freed when resizing. The cursor will be sent to it's home position, a
/// hardware clear-below-cursor will be sent, and the cursor will be hidden.
/// The clear starts a synchronized update that the next render or resetState
/// ends, so the terminal never shows the empty screen. A resize to the current
/// size does nothing.
pub fn resize(
    self: *Vaxis,
    alloc: std.mem.Allocator,
    tty: *std.Io.Writer,
    winsize: Winsize,
) !void {
    self.screen.width_method = self.caps.unicode;
    self.screen.image_placeholders = self.tmux;
    if (winsize.cols == self.screen.width and
        winsize.rows == self.screen.height and
        winsize.x_pixel == self.screen.width_pix and
        winsize.y_pixel == self.screen.height_pix) return;
    log.debug("resizing screen: width={d} height={d}", .{ winsize.cols, winsize.rows });
    try self.beginSync(tty);
    // Set first, so the next render ends the update even if this fails
    self.refresh = true;
    for (self.screen_last.placements.items) |placed|
        try deletePlacement(tty, placed.piece.img_id, placed.placement_id, self.tmux);
    const replacements = blk: {
        var screen: Screen = try .init(alloc, winsize);
        errdefer screen.deinit(alloc);
        screen.width_method = self.caps.unicode;
        screen.image_placeholders = self.tmux;
        screen.palette = self.screen.palette;
        var screen_last: InternalScreen = try .init(alloc, winsize.cols, winsize.rows);
        errdefer screen_last.deinit(alloc);
        try screen_last.virtuals.appendSlice(screen_last.arena.allocator(), self.screen_last.virtuals.items);
        break :blk .{ .screen = screen, .screen_last = screen_last };
    };

    self.screen.deinit(alloc);
    self.screen_last.deinit(alloc);
    self.screen = replacements.screen;
    self.screen_last = replacements.screen_last;
    // try self.screen.int(alloc, winsize.cols, winsize.rows);
    // we only init our current screen. This has the effect of redrawing
    // every cell
    if (self.state.alt_screen)
        try tty.writeAll(ctlseqs.home)
    else {
        for (0..self.state.cursor.row) |_| {
            try tty.writeAll(ctlseqs.ri);
        }
        try tty.writeByte('\r');
    }
    self.state.cursor.row = 0;
    self.state.cursor.col = 0;
    try tty.writeAll(ctlseqs.sgr_reset ++ ctlseqs.erase_below_cursor ++ ctlseqs.hide_cursor);
    try tty.flush();
}

/// returns a Window comprising of the entire terminal screen
pub fn window(self: *Vaxis) Window {
    return .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = self.screen.width,
        .height = self.screen.height,
        .screen = &self.screen,
    };
}

/// enter the alternate screen. The alternate screen will automatically
/// be exited if calling deinit while in the alt screen.
pub fn enterAltScreen(self: *Vaxis, tty: *std.Io.Writer) !void {
    try tty.writeAll(ctlseqs.smcup);
    try tty.flush();
    self.state.alt_screen = true;
    self.refresh = true;
    self.state.cursor_secondary_hash = 0;
}

/// exit the alternate screen. Does not flush the writer.
pub fn exitAltScreen(self: *Vaxis, tty: *std.Io.Writer) !void {
    try self.deleteVirtuals(tty, 0);
    try tty.writeAll(ctlseqs.rmcup);
    try tty.flush();
    self.state.alt_screen = false;
    self.refresh = true;
    self.state.cursor_secondary_hash = 0;
}

/// write queries to the terminal to determine capabilities. Individual
/// capabilities will be delivered to the client and possibly intercepted by
/// Vaxis to enable features.
///
/// This call will block until Vaxis.query_futex is woken up, or the timeout.
/// Event loops can wake up this futex when cap_da1 is received
pub fn queryTerminal(self: *Vaxis, tty: *std.Io.Writer, timeout: std.Io.Duration) !void {
    try self.queryTerminalSend(tty);
    const waited = std.Io.futexWaitTimeout(
        self.io,
        u32,
        &self.query_futex.raw,
        0,
        .{
            .duration = .{
                .clock = .real,
                .raw = timeout,
            },
        },
    );
    // Close the window whatever the wait returned, so a cancelled or failed
    // wait cannot leave the probe requests outstanding.
    self.finishQueries();
    try waited;
    try self.enableDetectedFeatures(tty);
}

/// Close the capability query window and apply what the capability probes
/// reported. Probe reports that have not arrived by now are cancelled, so they
/// cannot block the next queryTerminalSend or be taken for a later
/// application query. Event loops, including custom ones, must call this when
/// cap_da1 is received; queryTerminal calls it when its wait ends. Calling it
/// again, or with no queries sent, does nothing.
pub fn finishQueries(vx: *Vaxis) void {
    // Held across the capability writes, so a concurrent caller (DA1 on the
    // reader thread racing the queryTerminal timeout) cannot return, and go
    // on to enableDetectedFeatures, before they are done.
    vx.query_mutex.lockUncancelable(vx.io);
    defer vx.query_mutex.unlock(vx.io);
    if (vx.cursor_position_requests.closeProbes()) |cols| vx.applyProbeColumns(cols);
    if (vx.caps.kitty_graphics and !vx.state.graphics_features_answered) {
        vx.caps.kitty_graphics_features = .{ .placeholders = true, .animation = true, .compose = true };
        vx.caps.kitty_graphics_features_guessed = true;
    }
    vx.queries_done.store(true, .unordered);
}

/// Adds features from a kitty graphics feature query reply. A reply that
/// arrives after DA1 replaces the guessed features.
pub fn addGraphicsFeatures(vx: *Vaxis, features: kitty.Features) void {
    vx.query_mutex.lockUncancelable(vx.io);
    defer vx.query_mutex.unlock(vx.io);
    if (vx.caps.kitty_graphics_features_guessed) {
        vx.caps.kitty_graphics_features = .{};
        vx.caps.kitty_graphics_features_guessed = false;
    }
    const bits: u8 = @bitCast(vx.caps.kitty_graphics_features);
    vx.caps.kitty_graphics_features = @bitCast(bits | @as(u8, @bitCast(features)));
    vx.state.graphics_features_answered = true;
}

/// Whether the terminal replied that it plays animations. False if vaxis only
/// guessed it.
pub fn animationConfirmed(vx: *Vaxis) bool {
    vx.query_mutex.lockUncancelable(vx.io);
    defer vx.query_mutex.unlock(vx.io);
    return vx.caps.kitty_graphics_features.animation and !vx.caps.kitty_graphics_features_guessed;
}

/// Both probes move the cursor home first, so only the reported column
/// matters. A terminal without OSC 66 swallows the payload and reports
/// column 0.
fn applyProbeColumns(vx: *Vaxis, cols: [CursorPositionRequests.probe_count]?u16) void {
    // Explicit width 1 leaves the cursor on the second column.
    if (cols[0] == 1) {
        log.info("explicit width capability detected", .{});
        vx.caps.explicit_width = true;
        vx.caps.unicode = .unicode;
        vx.screen.width_method = .unicode;
    }
    // Scaled text at scale 2 leaves it on the third.
    if (cols[1] == 2) {
        log.info("scaled text capability detected", .{});
        vx.caps.scaled_text = true;
    }
}

/// write queries to the terminal to determine capabilities. This function
/// is only for use with a custom main loop. Call queryTerminal if you use
/// vaxis.Loop
pub fn queryTerminalSend(vx: *Vaxis, tty: *std.Io.Writer) !void {
    // Register the two probe reports as cursor position requests, so the parser
    // claims them as probe answers rather than delivering them as reports or
    // legacy F3 keypresses. Capability probes use CPR too, so this fails while
    // application queries are outstanding. Opening under query_mutex keeps a
    // concurrent finishQueries (a duplicate DA1) entirely before or after it.
    {
        vx.query_mutex.lockUncancelable(vx.io);
        defer vx.query_mutex.unlock(vx.io);
        try vx.cursor_position_requests.openProbes();
        vx.queries_done.store(false, .unordered);
    }
    errdefer vx.finishQueries();

    // TODO: XTGETTCAP queries ("RGB", "Smulx")
    // TODO: decide if we actually want to query for focus and sync. It
    // doesn't hurt to blindly use them
    // _ = try tty.write(ctlseqs.decrqm_focus);
    // _ = try tty.write(ctlseqs.decrqm_sync);
    try tty.writeAll(ctlseqs.decrqm_sgr_pixels ++
        ctlseqs.decrqm_unicode ++
        ctlseqs.decrqm_color_scheme ++
        ctlseqs.decrqm_clipboard ++
        ctlseqs.in_band_resize_set ++

        // Explicit width probe. Go home, set the width of a space to 1 column,
        // then ask where the cursor ended up. The text lives inside the OSC 66
        // string, so a terminal that does not implement it swallows the whole
        // sequence and the cursor stays on column 1; a terminal that does
        // renders the space and reports column 2.
        ctlseqs.home ++
        ctlseqs.explicit_width_query ++
        ctlseqs.cursor_position_request ++
        // Scaled text probe, same shape: a supported terminal draws the space
        // two columns wide and reports column 3.
        ctlseqs.home ++
        ctlseqs.scaled_text_query ++
        ctlseqs.multi_cursor_query ++
        ctlseqs.cursor_position_request ++
        ctlseqs.xtversion ++
        ctlseqs.csi_u_query);
    if (vx.tmux)
        try kitty.writePassthrough(tty, ctlseqs.kitty_graphics_query)
    else
        try tty.writeAll(ctlseqs.kitty_graphics_query);
    try writeGraphicsFeatureQueries(tty, vx.tmux);
    // Must precede DA1: a DA1 reply arriving first means no support
    try tty.writeAll(ctlseqs.program_status_query ++ ctlseqs.primary_device_attrs);
    // tmux answers DA1 itself. The outer terminal's DA1 arrives after its
    // graphics replies, and finishes the graphics queries.
    if (vx.tmux) try kitty.writePassthrough(tty, ctlseqs.primary_device_attrs);

    try tty.flush();
}

/// Asks which graphics features the terminal has, one action at a time. Each
/// query names the keys to check, and the reply echoes those it supports.
fn writeGraphicsFeatureQueries(tty: *std.Io.Writer, tmux: bool) std.Io.Writer.Error!void {
    const queries = [_]kitty.Query{
        .{ .feature = .transmit_and_place, .placement = .{ .virtual = true } },
        .{ .feature = .place, .placement = .{ .parent = .{ .image_id = 1 } } },
        .{ .feature = .frame },
        .{ .feature = .compose },
        .{ .feature = .delete, .delete = .{ .target = .{ .id_range = .{ .first = 1, .last = 1 } } } },
        .{
            .feature = .transmit,
            .transmission = .{ .format = .indexed, .compression = .zlib, .hints = .{ .transient = true } },
        },
    };
    for (queries) |query| {
        const cmd: kitty.Command = .{
            .op = .{ .query = query },
            .image_id = ctlseqs.kitty_graphics_feature_query_id,
            .tmux = tmux,
        };
        try cmd.write(tty, null);
    }
}

/// Enable features detected by responses to queryTerminal. This function
/// is only for use with a custom main loop. Call queryTerminal if you use
/// vaxis.Loop
pub fn enableDetectedFeatures(self: *Vaxis, tty: *std.Io.Writer) !void {
    // Apply NO_COLOR before OS-specific feature handling so it works on Windows too.
    if (self.env_map.get("NO_COLOR")) |nc| {
        if (nc.len != 0)
            self.caps.no_color = true;
    }
    if (self.env_map.get("COLORTERM")) |ct| {
        if (std.mem.eql(u8, ct, "truecolor") or std.mem.eql(u8, ct, "24bit"))
            self.caps.rgb = true;
    }

    switch (builtin.os.tag) {
        .windows => {
            // No feature detection on windows. We just hard enable some knowns for ConPTY
            self.sgr = .legacy;
        },
        else => {
            // Apply any environment variables
            if (self.env_map.get("TERMUX_VERSION")) |_|
                self.sgr = .legacy;
            if (self.env_map.get("VHS_RECORD")) |_| {
                self.caps.unicode = .wcwidth;
                self.caps.kitty_keyboard = false;
                self.sgr = .legacy;
            }
            if (self.env_map.get("TERM_PROGRAM")) |prg| {
                if (std.mem.eql(u8, prg, "vscode"))
                    self.sgr = .legacy;
            }
            if (self.env_map.get("VAXIS_FORCE_LEGACY_SGR")) |_|
                self.sgr = .legacy;
            if (self.env_map.get("VAXIS_FORCE_WCWIDTH")) |_|
                self.caps.unicode = .wcwidth;
            if (self.env_map.get("VAXIS_FORCE_UNICODE")) |_|
                self.caps.unicode = .unicode;

            // enable detected features
            if (self.caps.kitty_keyboard) {
                try self.enableKittyKeyboard(tty, self.opts.kitty_keyboard_flags);
            }
            // Only enable mode 2027 if we don't have explicit width
            if (self.caps.unicode == .unicode and !self.caps.explicit_width) {
                try tty.writeAll(ctlseqs.unicode_set);
            }
        },
    }

    // The replies arrive as cap_kitty_graphics_features events and
    // replace the guess.
    if (self.caps.kitty_graphics and self.caps.kitty_graphics_features_guessed and
        !self.state.graphics_probes_sent)
    {
        self.state.graphics_probes_sent = true;
        for (ctlseqs.kitty_graphics_probes) |probe| {
            if (self.tmux) try kitty.writePassthrough(tty, probe) else try tty.writeAll(probe);
        }
    }

    try tty.flush();
}

// the next render call will refresh the entire screen
pub fn queueRefresh(self: *Vaxis) void {
    self.refresh = true;
}

/// The terminal's self-reported identification from the XTVERSION reply, or an
/// empty slice when the terminal did not answer.
pub fn terminalVersion(self: *const Vaxis) []const u8 {
    return self.caps.terminal_version_buf[0..self.caps.terminal_version_len];
}

/// Record an XTVERSION reply. Identifications longer than the inline buffer are
/// truncated rather than rejected; they are only ever used for diagnostics and
/// for working around a terminal's known quirks.
pub fn setTerminalVersion(self: *Vaxis, identity: []const u8) void {
    const n = @min(identity.len, self.caps.terminal_version_buf.len);
    @memcpy(self.caps.terminal_version_buf[0..n], identity[0..n]);
    self.caps.terminal_version_len = @intCast(n);
}

/// Opens a synchronized update, which the next render closes
fn beginSync(self: *Vaxis, tty: *std.Io.Writer) std.Io.Writer.Error!void {
    if (self.state.sync_open) return;
    try tty.writeAll(ctlseqs.sync_set);
    self.state.sync_open = true;
}

fn cellWidth(self: *const Vaxis, cell: *const Cell) u16 {
    if (cell.char.width != 0) return cell.char.width;
    return @max(1, @as(u16, @intCast(gwidth.gwidth(cell.char.grapheme, self.caps.unicode))));
}

/// Whether the terminal draws a cell as scaled text. Text that doesn't fit is drawn plainly.
fn isScaled(self: *const Vaxis, cell: *const Cell, row: usize, col: usize, width: u16) bool {
    return self.caps.scaled_text and !cell.scale.eql(.{}) and
        col + @as(usize, cell.scale.scale) * width <= self.screen.width and
        row + cell.scale.scale <= self.screen.height;
}

/// Hides the images that were below scaled text when it was written, in all cells it covers
fn hideUnderScaledText(self: *Vaxis) void {
    const images = &self.screen.images;
    if (!self.caps.scaled_text or images.entries.items.len == 0) return;
    const columns: usize = self.screen.width;
    for (self.screen.buf, 0..) |*cell, i| {
        if (cell.scale.scale <= 1) continue;
        const width = self.cellWidth(cell);
        if (!self.isScaled(cell, i / columns, i % columns, width)) continue;
        const count = images.hidden[i];
        for (0..cell.scale.scale) |row| {
            const covered = images.hidden[i + row * columns ..][0 .. @as(usize, cell.scale.scale) * width];
            for (covered) |*hidden| hidden.* = @max(hidden.*, count);
        }
    }
}

/// draws the screen to the terminal
pub fn render(self: *Vaxis, tty: *std.Io.Writer) !void {
    defer self.refresh = false;
    errdefer self.screen_last.row_hashes_known = false;
    if (self.caps.kitty_graphics != self.rendered_graphics) {
        self.rendered_graphics = self.caps.kitty_graphics;
        self.refresh = true;
    }
    assert(self.screen.buf.len == @as(usize, @intCast(self.screen.width)) * self.screen.height); // correct size
    assert(self.screen.buf.len == self.screen_last.buf.len); // same size
    try self.freeReleasedImages(tty);

    var started: bool = false;
    var sync_active: bool = false;
    errdefer if (sync_active) {
        tty.writeAll(ctlseqs.sync_reset) catch {};
        self.state.sync_open = false;
    };

    const cursor_vis_changed = self.screen.cursor_vis != self.screen_last.cursor_vis;
    const cursor_shape_changed = self.screen.cursor_shape != self.screen_last.cursor_shape;
    const mouse_shape_changed = self.screen.mouse_shape != self.screen_last.mouse_shape;
    const cursor_pos_changed = self.screen.cursor_vis and
        (self.screen.cursor.row != self.state.cursor.row or
            self.screen.cursor.col != self.state.cursor.col);
    const cursor_secondary_hash = secondaryCursorHash(self.screen.cursor_secondary.items);
    const cursor_secondary_changed = self.caps.multi_cursor and
        cursor_secondary_hash != self.state.cursor_secondary_hash;
    const needs_render = self.refresh or
        self.state.sync_open or
        cursor_vis_changed or
        cursor_shape_changed or
        mouse_shape_changed or
        cursor_pos_changed or
        cursor_secondary_changed;

    self.hideUnderScaledText();
    const frame = try self.screen.images.frame(
        self.screen.buf,
        self.screen.width,
        self.screen.image_placeholders,
    );

    // initialize some variables
    var reposition: bool = false;
    var row: u16 = 0;
    var col: u16 = 0;
    var cursor: Style = .{};
    var link: Hyperlink = .{};
    const CursorPos = struct {
        row: u16 = 0,
        col: u16 = 0,
    };
    var cursor_pos: CursorPos = .{};
    var sent: SentGraphics = .{};
    var prev_virtual = false;

    const startRender = struct {
        fn run(
            vx: *Vaxis,
            io: *std.Io.Writer,
            cursor_pos_ptr: *CursorPos,
            reposition_ptr: *bool,
            started_ptr: *bool,
            sync_active_ptr: *bool,
        ) !void {
            if (started_ptr.*) return;
            started_ptr.* = true;
            sync_active_ptr.* = true;
            // Set up sync before we write anything, unless it is open already
            try vx.beginSync(io);
            // Send the cursor to 0,0
            try io.writeAll(ctlseqs.hide_cursor);
            if (vx.state.alt_screen)
                try io.writeAll(ctlseqs.home)
            else {
                try io.writeByte('\r');
                for (0..vx.state.cursor.row) |_| {
                    try io.writeAll(ctlseqs.ri);
                }
            }
            try io.writeAll(ctlseqs.sgr_reset);
            cursor_pos_ptr.* = .{};
            reposition_ptr.* = true;
        }
    };

    if (self.screen_last.has_skips) {
        for (self.screen_last.buf) |*last_cell| {
            last_cell.skip = false;
        }
        self.screen_last.has_skips = false;
    }

    if (self.refresh or !self.state.alt_screen) {
        self.screen_last.row_hashes_known = false;
    } else {
        if (self.findScroll(frame)) |shift| {
            try startRender.run(self, tty, &cursor_pos, &reposition, &started, &sync_active);
            try tty.print(ctlseqs.scroll_region, .{ shift.top + 1, shift.bottom + 1 });
            if (shift.rows > 0)
                try tty.print(ctlseqs.scroll_up, .{shift.rows})
            else
                try tty.print(ctlseqs.scroll_down, .{-shift.rows});
            try tty.writeAll(ctlseqs.scroll_region_reset);
            cursor_pos = .{};
            reposition = true;
            self.screen_last.scrollRows(shift.top, shift.bottom, shift.rows);
        }
    }

    if (needs_render) {
        try startRender.run(self, tty, &cursor_pos, &reposition, &started, &sync_active);
    }

    const can_skip = !self.refresh;
    // The first placeholder cell at or after `i`. Those are left to the loop below.
    var next_placeholder: usize = 0;
    var i: usize = 0;
    while (i < self.screen.buf.len) {
        if (can_skip) {
            var skip_end = self.screen.buf.len;
            if (frame.placeholders.len > 0) {
                if (next_placeholder <= i)
                    next_placeholder = std.mem.findNonePos(u32, frame.placeholders, i, &.{0}) orelse skip_end;
                skip_end = next_placeholder;
            }
            const unchanged = unchangedCells(
                self.screen_last.buf[i..],
                self.screen.buf[i..],
                skip_end - i,
                if (col < self.screen.width) col else 0,
                self.screen.width,
            );
            if (unchanged > 0) {
                i += unchanged;
                // `col` can be past the end of the row
                if (col >= self.screen.width) {
                    row += 1;
                    col = 0;
                }
                const end = col + unchanged;
                row += @intCast(end / self.screen.width);
                col = @intCast(end % self.screen.width);
                reposition = true;
                if (link.uri.len > 0) {
                    try tty.writeAll(ctlseqs.osc8_clear);
                    link = .{};
                }
                continue;
            }
        }
        var placeholder: PlaceholderCell = undefined;
        const shown = placeholder.at(self, frame, i);
        const cell = if (shown != null) &placeholder.cell else &self.screen.buf[i];
        const w = self.cellWidth(cell);
        defer {
            // advance by the width of this char mod 1
            assert(w > 0);
            var j = i + 1;
            while (j < i + w) : (j += 1) {
                if (j >= self.screen_last.buf.len) break;
                self.screen_last.buf[j].skipped = true;
            }
            col += w;
            i += w;
        }
        if (col >= self.screen.width) {
            row += 1;
            col = 0;
            // Rely on terminal wrapping to reposition into next row instead of forcing it
            if (!cell.wrapped)
                reposition = true;
        }
        const last = &self.screen_last.buf[i];
        // The terminal wraps scaled text that doesn't fit on the line, so
        // draw it plainly instead
        const scaled = self.isScaled(cell, row, col, w);
        // Scaled text covers the cells below and right of it. Mark them
        // every frame, also when this cell is unchanged.
        if (scaled and cell.scale.scale > 1 and !last.skip) {
            for (0..cell.scale.scale) |covered_row| {
                for (0..cell.scale.scale * w) |covered_col| {
                    if (covered_row == 0 and covered_col == 0) continue;
                    const covered_index = (row + covered_row) * self.screen_last.width + col + covered_col;
                    const covered = &self.screen_last.buf[covered_index];
                    covered.skip = true;
                    self.screen_last.has_skips = true;
                    // Draw the cell again once nothing covers it
                    covered.skipped = true;
                }
            }
        }
        // If cell is the same as our last frame, we don't need to do
        // anything
        const virtual_key = if (shown) |entry| virtualKey(entry) else 0;
        if ((!self.refresh and
            last.virtualKey() == virtual_key and
            !last.image_stale and
            last.eql(cell) and
            !last.skipped) or
            last.skip)
        {
            reposition = true;
            // Close any osc8 sequence we might be in before
            // repositioning
            if (link.uri.len > 0) {
                try tty.writeAll(ctlseqs.osc8_clear);
                link = .{};
            }
            continue;
        }
        if (!started) {
            try startRender.run(self, tty, &cursor_pos, &reposition, &started, &sync_active);
        }
        self.screen_last.buf[i].skipped = false;
        defer {
            cursor = cell.style;
            link = cell.link;
        }
        // Set this cell in the last frame
        self.screen_last.writeCell(col, row, cell.*);
        if (shown) |entry| {
            self.screen_last.buf[i].image_id = entry.img_id;
            self.screen_last.buf[i].virtual_id = Image.placeholderId(entry.rows, entry.cols);
        }

        // reposition the cursor, if needed
        if (reposition) {
            reposition = false;
            if (link.uri.len > 0) try tty.writeAll(ctlseqs.osc8_clear);
            link = .{};
            if (self.state.alt_screen)
                try tty.print(ctlseqs.cup, .{ row + 1, col + 1 })
            else {
                if (cursor_pos.row == row) {
                    const n = col - cursor_pos.col;
                    if (n > 0)
                        try tty.print(ctlseqs.cuf, .{n});
                } else {
                    const n = row - cursor_pos.row;
                    for (0..n) |_| {
                        try tty.writeByte('\n');
                    }
                    try tty.writeByte('\r');
                    if (col > 0)
                        try tty.print(ctlseqs.cuf, .{col});
                }
            }
        }

        const virtual = shown != null;
        if (shown) |entry| {
            if (self.caps.kitty_graphics and sent.add(virtual_key)) {
                try writeVirtualPlacement(tty, entry, sent.quiet(entry.img_id), self.tmux);
                // Scrollback can still show placements from the primary screen
                if (self.state.alt_screen) self.screen_last.addVirtual(virtual_key);
            }
        }

        // something is different, so let's loop through everything and
        // find out what

        // Placeholder colors hold image ids, so they are sent even with
        // NO_COLOR, and reset before the next cell
        if (self.caps.no_color and prev_virtual and !virtual)
            try tty.writeAll(ctlseqs.fg_reset ++ ctlseqs.ul_reset);
        prev_virtual = virtual;
        // Most cells have the style of the cell before them. With NO_COLOR, placeholder
        // colors are sent even then.
        if (self.caps.no_color and virtual or !Style.eql(cursor, cell.style)) {
            // foreground
            if (self.caps.no_color and virtual or !self.caps.no_color and !Cell.Color.eql(cursor.fg, cell.style.fg)) {
                switch (cell.style.fg) {
                    .default => try tty.writeAll(ctlseqs.fg_reset),
                    .index => |idx| {
                        switch (idx) {
                            0...7 => try tty.print(ctlseqs.fg_base, .{idx}),
                            8...15 => try tty.print(ctlseqs.fg_bright, .{idx - 8}),
                            else => {
                                switch (self.sgr) {
                                    .standard => try tty.print(ctlseqs.fg_indexed, .{idx}),
                                    .legacy => try tty.print(ctlseqs.fg_indexed_legacy, .{idx}),
                                }
                            },
                        }
                    },
                    .rgb => |rgb| {
                        switch (self.sgr) {
                            .standard => try tty.print(ctlseqs.fg_rgb, .{ rgb[0], rgb[1], rgb[2] }),
                            .legacy => try tty.print(ctlseqs.fg_rgb_legacy, .{ rgb[0], rgb[1], rgb[2] }),
                        }
                    },
                }
            }
            // background
            if (!self.caps.no_color and !Cell.Color.eql(cursor.bg, cell.style.bg)) {
                switch (cell.style.bg) {
                    .default => try tty.writeAll(ctlseqs.bg_reset),
                    .index => |idx| {
                        switch (idx) {
                            0...7 => try tty.print(ctlseqs.bg_base, .{idx}),
                            8...15 => try tty.print(ctlseqs.bg_bright, .{idx - 8}),
                            else => {
                                switch (self.sgr) {
                                    .standard => try tty.print(ctlseqs.bg_indexed, .{idx}),
                                    .legacy => try tty.print(ctlseqs.bg_indexed_legacy, .{idx}),
                                }
                            },
                        }
                    },
                    .rgb => |rgb| {
                        switch (self.sgr) {
                            .standard => try tty.print(ctlseqs.bg_rgb, .{ rgb[0], rgb[1], rgb[2] }),
                            .legacy => try tty.print(ctlseqs.bg_rgb_legacy, .{ rgb[0], rgb[1], rgb[2] }),
                        }
                    },
                }
            }
            // underline color
            if (self.caps.no_color and virtual or !self.caps.no_color and !Cell.Color.eql(cursor.ul, cell.style.ul)) {
                switch (cell.style.ul) {
                    .default => try tty.writeAll(ctlseqs.ul_reset),
                    .index => |idx| {
                        switch (self.sgr) {
                            .standard => try tty.print(ctlseqs.ul_indexed, .{idx}),
                            .legacy => try tty.print(ctlseqs.ul_indexed_legacy, .{idx}),
                        }
                    },
                    .rgb => |rgb| {
                        if (self.enable_workarounds)
                            try tty.print(ctlseqs.ul_rgb_conpty, .{ rgb[0], rgb[1], rgb[2] })
                        else switch (self.sgr) {
                            .standard => try tty.print(ctlseqs.ul_rgb, .{ rgb[0], rgb[1], rgb[2] }),
                            .legacy => try tty.print(ctlseqs.ul_rgb_legacy, .{ rgb[0], rgb[1], rgb[2] }),
                        }
                    },
                }
            }
            // underline style
            if (cursor.ul_style != cell.style.ul_style) {
                const seq = switch (cell.style.ul_style) {
                    .off => ctlseqs.ul_off,
                    .single => ctlseqs.ul_single,
                    .double => ctlseqs.ul_double,
                    .curly => ctlseqs.ul_curly,
                    .dotted => ctlseqs.ul_dotted,
                    .dashed => ctlseqs.ul_dashed,
                };
                try tty.writeAll(seq);
            }
            // bold
            if (cursor.bold != cell.style.bold) {
                const seq = switch (cell.style.bold) {
                    true => ctlseqs.bold_set,
                    false => ctlseqs.bold_dim_reset,
                };
                try tty.writeAll(seq);
                if (cell.style.dim) {
                    try tty.writeAll(ctlseqs.dim_set);
                }
            }
            // dim
            if (cursor.dim != cell.style.dim) {
                const seq = switch (cell.style.dim) {
                    true => ctlseqs.dim_set,
                    false => ctlseqs.bold_dim_reset,
                };
                try tty.writeAll(seq);
                if (cell.style.bold) {
                    try tty.writeAll(ctlseqs.bold_set);
                }
            }
            // dim
            if (cursor.italic != cell.style.italic) {
                const seq = switch (cell.style.italic) {
                    true => ctlseqs.italic_set,
                    false => ctlseqs.italic_reset,
                };
                try tty.writeAll(seq);
            }
            // dim
            if (cursor.blink != cell.style.blink) {
                const seq = switch (cell.style.blink) {
                    true => ctlseqs.blink_set,
                    false => ctlseqs.blink_reset,
                };
                try tty.writeAll(seq);
            }
            // reverse
            if (cursor.reverse != cell.style.reverse) {
                const seq = switch (cell.style.reverse) {
                    true => ctlseqs.reverse_set,
                    false => ctlseqs.reverse_reset,
                };
                try tty.writeAll(seq);
            }
            // invisible
            if (cursor.invisible != cell.style.invisible) {
                const seq = switch (cell.style.invisible) {
                    true => ctlseqs.invisible_set,
                    false => ctlseqs.invisible_reset,
                };
                try tty.writeAll(seq);
            }
            // strikethrough
            if (cursor.strikethrough != cell.style.strikethrough) {
                const seq = switch (cell.style.strikethrough) {
                    true => ctlseqs.strikethrough_set,
                    false => ctlseqs.strikethrough_reset,
                };
                try tty.writeAll(seq);
            }
        }

        // url
        if ((link.uri.len > 0 or cell.link.uri.len > 0) and !std.mem.eql(u8, link.uri, cell.link.uri)) {
            var ps = cell.link.params;
            if (cell.link.uri.len == 0) {
                // Empty out the params no matter what if we don't have
                // a url
                ps = "";
            }
            try tty.print(ctlseqs.osc8, .{ ps, cell.link.uri });
        }

        // scale
        if (scaled) {
            const scale = cell.scale;
            // We have a scaled cell.
            switch (cell.scale.denominator) {
                // Denominator cannot be 0
                0 => unreachable,
                1 => {
                    // no fractional scaling, just a straight scale factor
                    try tty.print(
                        ctlseqs.scaled_text,
                        .{ scale.scale, w, cell.char.grapheme },
                    );
                },
                else => {
                    // fractional scaling
                    // no fractional scaling, just a straight scale factor
                    try tty.print(
                        ctlseqs.scaled_text_with_fractions,
                        .{
                            scale.scale,
                            w,
                            scale.numerator,
                            scale.denominator,
                            @backingInt(scale.vertical_alignment),
                            @backingInt(scale.horizontal_alignment),
                            cell.char.grapheme,
                        },
                    );
                },
            }
            cursor_pos.col = col + (w * scale.scale);
            cursor_pos.row = row;
            continue;
        }

        // If we have explicit width and our width is greater than 1, let's use it
        if (self.caps.explicit_width and w > 1) {
            try tty.print(ctlseqs.explicit_width, .{ w, cell.char.grapheme });
        } else {
            try writeGrapheme(tty, cell, virtual and !self.caps.kitty_graphics);
        }
        cursor_pos.col = col + w;
        cursor_pos.row = row;
    }
    if (link.uri.len > 0) try tty.writeAll(ctlseqs.osc8_clear);

    try self.assignPlacements(frame.pieces);
    for (self.screen_last.next_placements.items) |*placed| {
        if (!self.refresh and !placed.stale) continue;
        placed.stale = false;
        try startRender.run(self, tty, &cursor_pos, &reposition, &started, &sync_active);
        try self.moveCursor(tty, &cursor_pos.row, placed.piece.row, placed.piece.col);
        cursor_pos.col = placed.piece.col;
        try writePlacement(tty, placed.piece, placed.placement_id, sent.quiet(placed.piece.img_id), self.tmux);
    }
    // New placements are drawn first, so that no part of an image is missing in between
    for (self.screen_last.placements.items) |placed| {
        if (placed.kept) continue;
        try startRender.run(self, tty, &cursor_pos, &reposition, &started, &sync_active);
        try deletePlacement(tty, placed.piece.img_id, placed.placement_id, self.tmux);
    }
    std.mem.swap(
        @TypeOf(self.screen_last.placements),
        &self.screen_last.placements,
        &self.screen_last.next_placements,
    );
    if (!started) return;
    try self.deleteUnusedVirtuals(tty);
    if (self.screen.cursor_vis) {
        if (self.state.alt_screen) {
            try tty.print(
                ctlseqs.cup,
                .{
                    self.screen.cursor.row + 1,
                    self.screen.cursor.col + 1,
                },
            );
        } else {
            // TODO: position cursor relative to current location
            try tty.writeByte('\r');
            if (self.screen.cursor.row >= cursor_pos.row) {
                for (0..(self.screen.cursor.row - cursor_pos.row)) |_| {
                    try tty.writeByte('\n');
                }
            } else {
                for (0..(cursor_pos.row - self.screen.cursor.row)) |_| {
                    try tty.writeAll(ctlseqs.ri);
                }
            }
            if (self.screen.cursor.col > 0)
                try tty.print(ctlseqs.cuf, .{self.screen.cursor.col});
        }
        self.state.cursor.row = self.screen.cursor.row;
        self.state.cursor.col = self.screen.cursor.col;
        try tty.writeAll(ctlseqs.show_cursor);
    } else {
        self.state.cursor.row = cursor_pos.row;
        self.state.cursor.col = cursor_pos.col;
    }
    if (cursor_secondary_changed) {
        try tty.writeAll(ctlseqs.reset_secondary_cursors);
        for (self.screen.cursor_secondary.items) |cur|
            try tty.print(ctlseqs.show_secondary_cursor, .{ @backingInt(cur.shape), cur.row + 1, cur.col + 1 });
        self.state.cursor_secondary_hash = cursor_secondary_hash;
    }
    self.screen_last.cursor_vis = self.screen.cursor_vis;
    if (self.screen.mouse_shape != self.screen_last.mouse_shape) {
        try tty.print(
            ctlseqs.osc22_mouse_shape,
            .{@tagName(self.screen.mouse_shape)},
        );
        self.screen_last.mouse_shape = self.screen.mouse_shape;
    }
    if (self.screen.cursor_shape != self.screen_last.cursor_shape) {
        try tty.print(
            ctlseqs.cursor_shape,
            .{@backingInt(self.screen.cursor_shape)},
        );
        self.screen_last.cursor_shape = self.screen.cursor_shape;
    }

    try tty.writeAll(ctlseqs.sync_reset);
    self.state.sync_open = false;
    try tty.flush();
}

fn enableKittyKeyboard(self: *Vaxis, tty: *std.Io.Writer, flags: KittyFlags) !void {
    const flag_int: u5 = @bitCast(flags);
    try tty.print(ctlseqs.csi_u_push, .{flag_int});
    try tty.flush();
    self.state.kitty_keyboard = true;
}

/// send a system notification
pub fn notify(_: *Vaxis, tty: *std.Io.Writer, title: ?[]const u8, body: []const u8) !void {
    if (title) |t|
        try tty.print(ctlseqs.osc777_notify, .{ t, body })
    else
        try tty.print(ctlseqs.osc9_notify, .{body});

    try tty.flush();
}

/// Saves the window title on the terminal's title stack. resetState pops every title still
/// pushed.
pub fn pushTitle(self: *Vaxis, tty: *std.Io.Writer) !void {
    try tty.writeAll(ctlseqs.title_push);
    try tty.flush();
    self.state.title_depth +|= 1;
}

/// Restores the window title that pushTitle saved. With nothing pushed, it does nothing, so it
/// never pops a title that another program saved.
pub fn popTitle(self: *Vaxis, tty: *std.Io.Writer) !void {
    if (self.state.title_depth == 0) return;
    try tty.writeAll(ctlseqs.title_pop);
    try tty.flush();
    self.state.title_depth -|= 1;
}

/// sets the window title
pub fn setTitle(_: *Vaxis, tty: *std.Io.Writer, title: []const u8) !void {
    try tty.print(ctlseqs.osc2_set_title, .{title});
    try tty.flush();
}

/// A Program Status Protocol (OSC 7501) report, telling the terminal what
/// the program is doing. Each report replaces its record completely, so send
/// every field the record should keep (such as `app` and `title`) each time.
/// See https://www.superlogical.com/rex/docs/build/program-status
pub const ProgramStatus = struct {
    pub const State = enum { idle, working, done, blocked, @"error" };
    pub const Kind = enum { permission, question, auth };

    state: State,
    /// Record id: `/`-separated segments of `[A-Za-z0-9_.+-]{1,32}`, at most
    /// 8 levels deep and 128 bytes long. Null addresses the root record.
    id: ?[]const u8 = null,
    /// What the user must do. Only sent with `.blocked`.
    kind: ?Kind = null,
    /// Percent complete, clamped to 100. Only sent with `.working` and
    /// `.blocked`. Null means unknown.
    progress: ?u8 = null,
    /// Stable machine-readable program name, `[A-Za-z0-9_.+-]{1,32}`.
    app: ?[]const u8 = null,
    /// Short human-readable label. Control characters are removed and the
    /// text is truncated to 192 bytes.
    title: ?[]const u8 = null,
    /// One human-readable line. Control characters are removed and the text
    /// is truncated to 2048 bytes.
    msg: ?[]const u8 = null,

    const max_id_len = 128;
    const max_id_depth = 8;
    const max_name_len = 32;
    const max_title_len = 192;
    const max_msg_len = 2048;

    /// Matches `[A-Za-z0-9_.+-]{1,32}`, the grammar of id segments and app
    fn isName(name: []const u8) bool {
        if (name.len == 0 or name.len > max_name_len) return false;
        for (name) |b| switch (b) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '.', '+', '-' => {},
            else => return false,
        };
        return true;
    }

    fn validateId(id: []const u8) error{InvalidProgramStatusId}!void {
        if (id.len > max_id_len) return error.InvalidProgramStatusId;
        var depth: usize = 0;
        var segments = std.mem.splitScalar(u8, id, '/');
        while (segments.next()) |segment| {
            depth += 1;
            if (depth > max_id_depth or !isName(segment)) return error.InvalidProgramStatusId;
        }
    }

    /// Copies text into buf as valid UTF-8 without control characters,
    /// stopping at the last whole codepoint that fits. Invalid UTF-8 becomes
    /// U+FFFD.
    fn sanitizeText(buf: []u8, text: []const u8) []const u8 {
        const replacement = &std.unicode.replacement_character_utf8;
        var n: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            var bytes: []const u8 = replacement;
            var cp_len: usize = 1;
            if (std.unicode.utf8ByteSequenceLength(text[i])) |len| {
                if (i + len <= text.len) {
                    // ziglint-ignore: Z011 -- std has no replacement
                    if (std.unicode.utf8Decode(text[i..][0..len])) |cp| {
                        cp_len = len;
                        bytes = text[i..][0..len];
                        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) bytes = "";
                    } else |_| {}
                }
            } else |_| {}
            i += cp_len;
            if (n + bytes.len > buf.len) break;
            @memcpy(buf[n..][0..bytes.len], bytes);
            n += bytes.len;
        }
        return buf[0..n];
    }

    fn writeText(tty: *std.Io.Writer, comptime key: []const u8, comptime max_len: usize, text: []const u8) !void {
        var buf: [max_len]u8 = undefined;
        const clean = sanitizeText(&buf, text);
        if (clean.len == 0) return;
        try tty.writeAll(":" ++ key ++ "=");
        try base64Encoder.encodeWriter(tty, clean);
    }
};

/// Sends a Program Status Protocol (OSC 7501) report. Terminals that support
/// the protocol set caps.program_status in response to queryTerminal.
/// Returns an error, without writing anything, if `id` or `app` is invalid.
pub fn reportProgramStatus(_: *Vaxis, tty: *std.Io.Writer, status: ProgramStatus) !void {
    if (status.id) |id| try ProgramStatus.validateId(id);
    if (status.app) |app| if (!ProgramStatus.isName(app)) return error.InvalidProgramStatusApp;

    try tty.print(ctlseqs.osc7501_program_status, .{@tagName(status.state)});
    if (status.id) |id| try tty.print(":id={s}", .{id});
    if (status.state == .blocked) if (status.kind) |kind| try tty.print(":kind={s}", .{@tagName(kind)});
    if (status.state == .working or status.state == .blocked) if (status.progress) |progress|
        try tty.print(":progress={d}", .{@min(progress, 100)});
    if (status.app) |app| try tty.print(":app={s}", .{app});
    if (status.title) |title| try ProgramStatus.writeText(tty, "title", ProgramStatus.max_title_len, title);
    if (status.msg) |msg| try ProgramStatus.writeText(tty, "msg", ProgramStatus.max_msg_len, msg);
    try tty.writeAll("\x1b\\");
    try tty.flush();
}

/// Removes a Program Status Protocol (OSC 7501) record and every record
/// beneath it. A null id removes every record on the terminal.
pub fn clearProgramStatus(_: *Vaxis, tty: *std.Io.Writer, id: ?[]const u8) !void {
    if (id) |i| try ProgramStatus.validateId(i);
    try tty.print(ctlseqs.osc7501_program_status, .{"clear"});
    if (id) |i| try tty.print(":id={s}", .{i});
    try tty.writeAll("\x1b\\");
    try tty.flush();
}

/// Turn bracketed paste on or off. A paste arrives as one event carrying its
/// text, so escape sequences and newlines inside it are text. Enabling it needs an allocator for that
/// text, from setPasteAllocator.
pub fn setBracketedPaste(self: *Vaxis, tty: *std.Io.Writer, enable: bool) !void {
    if (enable and self.pasteAllocator() == null) {
        return error.NoPasteAllocator;
    }

    try tty.writeAll(if (enable) ctlseqs.bp_set else ctlseqs.bp_reset);
    try tty.flush();
    self.state.bracketed_paste = enable;
}

/// Provides the allocator that holds the text of a paste, from bracketed paste
/// or a clipboard reply. Both return NoPasteAllocator until one is set.
pub fn setPasteAllocator(self: *Vaxis, allocator: std.mem.Allocator) void {
    self.paste.mutex.lockUncancelable(self.io);
    defer self.paste.mutex.unlock(self.io);
    self.paste.allocator = allocator;
}

/// The allocator for the text of a paste, or null when the application has not
/// provided one.
pub fn pasteAllocator(self: *Vaxis) ?std.mem.Allocator {
    self.paste.mutex.lockUncancelable(self.io);
    defer self.paste.mutex.unlock(self.io);
    return self.paste.allocator;
}

/// set the mouse shape
pub fn setMouseShape(self: *Vaxis, shape: Shape) void {
    self.screen.mouse_shape = shape;
}

/// Change the mouse reporting mode
pub fn setMouseMode(self: *Vaxis, tty: *std.Io.Writer, enable: bool) !void {
    if (enable) {
        self.state.mouse = true;
        if (self.caps.sgr_pixels) {
            log.debug("enabling mouse mode: pixel coordinates", .{});
            self.state.pixel_mouse = true;
            try tty.writeAll(ctlseqs.mouse_set_pixels);
        } else {
            log.debug("enabling mouse mode: cell coordinates", .{});
            try tty.writeAll(ctlseqs.mouse_set);
        }
    } else {
        try tty.writeAll(ctlseqs.mouse_reset);
    }

    try tty.flush();
}

/// Translate pixel mouse coordinates to cell + offset
pub fn translateMouse(self: *const Vaxis, mouse: Mouse) Mouse {
    if (self.screen.width == 0 or self.screen.height == 0) return mouse;
    var result = mouse;
    if (self.state.pixel_mouse) {
        assert(mouse.xoffset == 0);
        assert(mouse.yoffset == 0);
        const xpos = mouse.col;
        const ypos = mouse.row;
        const xextra = self.screen.width_pix % self.screen.width;
        const yextra = self.screen.height_pix % self.screen.height;
        const xcell: i16 = @intCast((self.screen.width_pix - xextra) / self.screen.width);
        const ycell: i16 = @intCast((self.screen.height_pix - yextra) / self.screen.height);
        if (xcell == 0 or ycell == 0) return mouse;
        result.col = @divFloor(xpos, xcell);
        result.row = @divFloor(ypos, ycell);
        result.xoffset = @intCast(@mod(xpos, xcell));
        result.yoffset = @intCast(@mod(ypos, ycell));
    }
    return result;
}

/// Where `transmit` reads image data from
pub const TransmitSource = union(enum) {
    /// Pixels or a PNG file, sent in the escape codes
    bytes: []const u8,
    /// Pixels or a PNG file, already base64-encoded
    base64: []const u8,
    /// A file the terminal reads
    file: Region,
    /// A file the terminal reads and then deletes. Its path must contain
    /// "tty-graphics-protocol".
    temp_file: Region,
    /// A POSIX shared memory object the terminal reads and then unlinks
    shared_memory: Region,

    pub const Region = struct {
        path: []const u8,
        /// Bytes to read, or all of it
        size: ?u32 = null,
        /// Where to start reading
        offset: ?u32 = null,
    };
};

pub const TransmitOptions = struct {
    format: Image.TransmitFormat,
    /// Pixel size. The terminal reads a PNG's size from its header.
    width: u16,
    height: u16,
    /// Compress `bytes` with zlib before sending
    compress: bool = false,
    /// Tell the terminal the image is shown briefly
    transient: bool = false,
    /// Which replies the terminal sends. Errors arrive as `graphics_reply`
    /// events.
    quiet: kitty.Quiet = .ok,
    /// An image number (I). The terminal picks a free id and replies with
    /// it, so `quiet` is ignored. The image has no id until
    /// `Image.resolve` reads that reply. Images waiting for their id need
    /// distinct numbers, since a reply names only the number.
    number: ?u32 = null,
    /// The image id, from `reserveImageId` or picked by the app. By default,
    /// vaxis picks one and doesn't track the image. Sending an id again
    /// replaces the image, and the next render places it again.
    /// Do this after the terminal evicts an image. The next render that
    /// places the evicted image causes a `graphics_reply` event with the
    /// error `not_found`. A render places only images in changed cells, or
    /// all images after `queueRefresh`. An id the app picks itself can
    /// collide with one vaxis hands out later. It can't be 0, vaxis's query
    /// ids or used with `number`.
    id: ?u32 = null,
    /// Send the image in the next render's synchronized update instead of
    /// flushing now. The terminal shows no changes until that render.
    batch: bool = false,
};

/// Returns an image id for a later `transmit`, without writing anything.
/// Cells can then refer to the image before it is sent. `missingImages` lists
/// the id while it is on screen and missing from the terminal. `alloc` must be
/// the allocator passed to `deinit`.
pub fn reserveImageId(self: *Vaxis, alloc: std.mem.Allocator) std.mem.Allocator.Error!u32 {
    try self.image_tracker.ensureUnusedCapacity(alloc);
    const id = self.takeImageId();
    self.image_tracker.add(id);
    return id;
}

/// Gives up an id from `reserveImageId` without writing anything. The next
/// render frees the image in the terminal.
pub fn releaseImageId(self: *Vaxis, id: u32) void {
    self.image_tracker.release(id);
}

fn freeReleasedImages(self: *Vaxis, tty: *std.Io.Writer) std.Io.Writer.Error!void {
    while (self.image_tracker.nextReleased()) |id| {
        try self.deleteImages(tty, .{ .image = .{ .id = id } }, .{ .free = true, .batch = true });
        self.image_tracker.remove(id);
    }
}

/// Reserved ids on screen with images missing from the terminal, each once.
/// Call it after drawing. Then `transmit` each image with its id and `batch`
/// before `render`. Skipped ids are listed again by the next call. After
/// several resends, an evicted image is left out until it goes off screen.
/// The result is valid until the next call to this or `reserveImageId`. It is
/// empty without kitty graphics.
///
/// Vaxis doesn't see images sent or freed without its functions.
pub fn missingImages(self: *Vaxis) []const u32 {
    if (!self.caps.kitty_graphics) return &.{};
    self.hideUnderScaledText();
    return self.image_tracker.missing(&self.screen.images, self.screen.buf, self.screen.width);
}

/// Whether the image with this reserved id was sent and is not known to be
/// freed or evicted since
pub fn hasImage(self: *const Vaxis, id: u32) bool {
    return self.image_tracker.has(id);
}

/// Pass each `graphics_reply` event to this. The terminal reports an eviction
/// only when a render places the image: in changed cells, or anywhere after
/// `queueRefresh`. Returns true when the terminal evicted a reserved image: draw
/// a new frame, and `missingImages` lists the image again. Returns false after
/// several resends while the image stayed on screen, since the terminal can't
/// keep it.
pub fn handleGraphicsReply(self: *Vaxis, reply: kitty.Status) bool {
    return self.image_tracker.handleReply(reply);
}

/// Treats every reserved image as missing. Call it when the terminal may have
/// lost its images, such as after the program was suspended.
pub fn markImagesMissing(self: *Vaxis) void {
    self.image_tracker.markAllMissing();
}

fn takeImageId(self: *Vaxis) u32 {
    const id = self.next_img_id;
    assert(validImageId(id));
    self.next_img_id = nextImageId(id);
    return id;
}

/// Transmit an image. For `.rgb` and `.rgba`, the data is `width` by `height`
/// pixels with no padding between rows. The terminal decodes the image; vaxis
/// does not. Allocates for base64 encoding and compression.
pub fn transmit(
    self: *Vaxis,
    alloc: std.mem.Allocator,
    tty: *std.Io.Writer,
    source: TransmitSource,
    opts: TransmitOptions,
) !Image {
    if (!self.caps.kitty_graphics) return error.NoGraphicsCapability;
    if (opts.number == 0) return error.InvalidImageNumber;
    if (opts.id) |id| if (id == 0 or id >= ctlseqs.kitty_graphics_feature_query_id or opts.number != null)
        return error.InvalidImageId;

    var t = self.transmission(opts);
    const payload = try encodePayload(alloc, source, &t, opts.format, opts.width, opts.height, opts.compress);
    defer payload.deinit(alloc);
    return self.sendTransmission(tty, t, payload.encoded, opts);
}

const Payload = struct {
    encoded: []const u8,
    owned: bool,

    fn deinit(self: Payload, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.encoded);
    }
};

/// Checks the data's size, sets the transmission's medium and compression
/// keys, and returns the data as base64
fn encodePayload(
    alloc: std.mem.Allocator,
    source: TransmitSource,
    t: *kitty.Transmission,
    format: Image.TransmitFormat,
    width: u16,
    height: u16,
    compress: bool,
) !Payload {
    if (compress and source != .bytes) return error.CompressionNeedsBytes;
    const raw: []const u8 = switch (source) {
        .base64 => |encoded| return .{ .encoded = encoded, .owned = false },
        .bytes => |bytes| blk: {
            if (format != .png) {
                const bytes_per_pixel: usize = if (format == .rgb) 3 else 4;
                if (bytes.len != @as(usize, width) * height * bytes_per_pixel) return error.InvalidImageSize;
            }
            break :blk bytes;
        },
        .file, .temp_file, .shared_memory => |region| blk: {
            t.medium = switch (source) {
                .file => .file,
                .temp_file => .temp_file,
                .shared_memory => .shared_memory,
                .bytes, .base64 => unreachable,
            };
            t.size = region.size;
            t.offset = region.offset;
            break :blk region.path;
        },
    };

    var compressed: std.Io.Writer.Allocating = .init(alloc);
    defer compressed.deinit();
    const data = if (compress) blk: {
        t.compression = .zlib;
        if (format == .png) t.size = std.math.cast(u32, raw.len) orelse return error.ImageTooLarge;
        const history = try alloc.alloc(u8, std.compress.flate.max_window_len);
        defer alloc.free(history);
        // The compressor writes its header before the writer can grow
        try compressed.ensureUnusedCapacity(64);
        // Too large for the stack
        const zlib = try alloc.create(std.compress.flate.Compress);
        defer alloc.destroy(zlib);
        zlib.* = try .init(&compressed.writer, history, .zlib, .default);
        try zlib.writer.writeAll(raw);
        try zlib.finish();
        break :blk compressed.written();
    } else raw;

    const encoded = try alloc.alloc(u8, base64Encoder.calcSize(data.len));
    _ = base64Encoder.encode(encoded, data);
    return .{ .encoded = encoded, .owned = true };
}

pub const FrameOptions = struct {
    format: Image.TransmitFormat,
    /// Pixel size of the rectangle the data covers. The terminal reads a
    /// PNG's size from its header.
    width: u16,
    height: u16,
    /// Left edge of the rectangle in the frame, in pixels
    x: ?u32 = null,
    /// Top edge of the rectangle in the frame, in pixels
    y: ?u32 = null,
    /// 1-based frame to start from. Without it the frame starts
    /// transparent, or filled with `background`.
    base_frame: ?u32 = null,
    /// 1-based frame to change. Without it a new frame is added.
    frame: ?u32 = null,
    /// Replace pixels instead of blending them
    overwrite: bool = false,
    /// Background color as 0xRRGGBBAA
    background: ?u32 = null,
    /// Milliseconds to show the frame. Negative skips the frame.
    gap: ?i32 = null,
    /// Compress `bytes` with zlib before sending
    compress: bool = false,
    /// Send the frame in the next render's synchronized update instead of
    /// flushing now. The terminal shows no changes until that render.
    batch: bool = false,
};

/// Adds an animation frame to an image, or changes one. Errors arrive as
/// `graphics_reply` events. Check caps.kitty_graphics_features.animation
/// first. Allocates for base64 encoding and compression.
pub fn addFrame(
    self: *Vaxis,
    alloc: std.mem.Allocator,
    tty: *std.Io.Writer,
    img: Image,
    source: TransmitSource,
    opts: FrameOptions,
) !void {
    if (!self.caps.kitty_graphics) return error.NoGraphicsCapability;
    if (img.id == 0) return error.NoImageId;
    var frame: kitty.Frame = .{
        .transmission = .{
            .format = graphicsFormat(opts.format),
            .width = if (opts.format == .png) null else opts.width,
            .height = if (opts.format == .png) null else opts.height,
        },
        .x = opts.x,
        .y = opts.y,
        .base_frame = opts.base_frame,
        .edit_frame = opts.frame,
        .overwrite = opts.overwrite,
        .background = opts.background,
        .gap = opts.gap,
    };
    const payload = try encodePayload(
        alloc,
        source,
        &frame.transmission,
        opts.format,
        opts.width,
        opts.height,
        opts.compress,
    );
    defer payload.deinit(alloc);
    const cmd: kitty.Command = .{ .op = .{ .frame = frame }, .image_id = img.id, .quiet = .ok, .tmux = self.tmux };
    if (opts.batch) try self.beginSync(tty);
    try cmd.writeChunked(tty, payload.encoded);
    if (!opts.batch) try tty.flush();
}

pub const AnimationOptions = struct {
    /// Send the command in the next render's synchronized update instead of
    /// flushing now. The terminal shows no changes until that render.
    batch: bool = false,
};

/// Controls an image's animation. The terminal runs it. Errors arrive as
/// `graphics_reply` events. Check caps.kitty_graphics_features.animation
/// first.
pub fn animate(
    self: *Vaxis,
    tty: *std.Io.Writer,
    img: Image,
    animation: kitty.Animation,
    opts: AnimationOptions,
) !void {
    if (!self.caps.kitty_graphics) return error.NoGraphicsCapability;
    if (img.id == 0) return error.NoImageId;
    const cmd: kitty.Command = .{
        .op = .{ .animate = animation },
        .image_id = img.id,
        .quiet = .ok,
        .tmux = self.tmux,
    };
    if (opts.batch) try self.beginSync(tty);
    try cmd.write(tty, null);
    if (!opts.batch) try tty.flush();
}

/// Copies a rectangle from one of an image's frames onto another. Errors
/// arrive as `graphics_reply` events. Check
/// caps.kitty_graphics_features.compose first.
pub fn composeFrames(
    self: *Vaxis,
    tty: *std.Io.Writer,
    img: Image,
    composition: kitty.Composition,
    opts: AnimationOptions,
) !void {
    if (!self.caps.kitty_graphics) return error.NoGraphicsCapability;
    if (img.id == 0) return error.NoImageId;
    const cmd: kitty.Command = .{
        .op = .{ .compose = composition },
        .image_id = img.id,
        .quiet = .ok,
        .tmux = self.tmux,
    };
    if (opts.batch) try self.beginSync(tty);
    try cmd.write(tty, null);
    if (!opts.batch) try tty.flush();
}

fn transmission(self: *const Vaxis, opts: TransmitOptions) kitty.Transmission {
    return .{
        .format = graphicsFormat(opts.format),
        // A PNG's size comes from its header
        .width = if (opts.format == .png) null else opts.width,
        .height = if (opts.format == .png) null else opts.height,
        .hints = .{
            .transient = opts.transient and self.caps.kitty_graphics_features.transient_hint,
        },
    };
}

fn sendTransmission(
    self: *Vaxis,
    tty: *std.Io.Writer,
    t: kitty.Transmission,
    encoded: []const u8,
    opts: TransmitOptions,
) !Image {
    if (opts.batch) try self.beginSync(tty);
    if (opts.number) |number| {
        const cmd: kitty.Command = .{ .op = .{ .transmit = t }, .image_number = number, .tmux = self.tmux };
        try cmd.writeChunked(tty, encoded);
        if (!opts.batch) try tty.flush();
        return .{ .id = 0, .number = number, .width = opts.width, .height = opts.height };
    }
    const id = opts.id orelse self.takeImageId();
    const cmd: kitty.Command = .{
        .tmux = self.tmux,
        .op = .{ .transmit = t },
        .image_id = id,
        .quiet = opts.quiet,
    };
    try cmd.writeChunked(tty, encoded);
    if (!opts.batch) try tty.flush();
    // The terminal deletes the placements of an image that is sent again
    if (opts.id != null) self.invalidateImage(id);
    self.image_tracker.markSent(id);
    return .{ .id = id, .width = opts.width, .height = opts.height };
}

fn validImageId(id: u32) bool {
    return id & 0xff00_0000 != 0 and id & 0x00ff_ff00 != 0 and
        id < ctlseqs.kitty_graphics_feature_query_id;
}

fn nextImageId(id: u32) u32 {
    const next = id +% 1;
    if (next >= ctlseqs.kitty_graphics_feature_query_id) return 0x0100_0100;
    if (next & 0x00ff_ff00 == 0) return next & 0xff00_0000 | 0x100;
    return next;
}

fn randomImageId(io: std.Io) u32 {
    while (true) {
        var bytes: [4]u8 = undefined;
        io.random(&bytes);
        const id = std.mem.readInt(u32, &bytes, .little);
        if (validImageId(id)) return id;
    }
}

/// Transmit an image using the local filesystem. Deprecated: use `transmit`.
pub fn transmitLocalImagePath(
    self: *Vaxis,
    allocator: std.mem.Allocator,
    tty: *std.Io.Writer,
    payload: []const u8,
    width: u16,
    height: u16,
    medium: Image.TransmitMedium,
    format: Image.TransmitFormat,
) !Image {
    const region: TransmitSource.Region = .{ .path = payload };
    const source: TransmitSource = switch (medium) {
        .file => .{ .file = region },
        .temp_file => .{ .temp_file = region },
        .shared_mem => .{ .shared_memory = region },
    };
    return self.transmit(allocator, tty, source, .{ .format = format, .width = width, .height = height });
}

/// Transmit an image which has been pre-base64 encoded. Deprecated: use
/// `transmit`.
pub fn transmitPreEncodedImage(
    self: *Vaxis,
    tty: *std.Io.Writer,
    bytes: []const u8,
    width: u16,
    height: u16,
    format: Image.TransmitFormat,
) !Image {
    if (!self.caps.kitty_graphics) return error.NoGraphicsCapability;
    const opts: TransmitOptions = .{ .format = format, .width = width, .height = height };
    return self.sendTransmission(tty, self.transmission(opts), bytes, opts);
}

/// Transmit an image: for `.png`, `bytes` is a PNG file, and for `.rgb` and
/// `.rgba` it is `width` by `height` pixels with no padding between rows.
/// Deprecated: use `transmit`.
pub fn transmitImage(
    self: *Vaxis,
    alloc: std.mem.Allocator,
    tty: *std.Io.Writer,
    bytes: []const u8,
    width: u16,
    height: u16,
    format: Image.TransmitFormat,
) !Image {
    return self.transmit(alloc, tty, .{ .bytes = bytes }, .{ .format = format, .width = width, .height = height });
}

/// Transmit a PNG file. The terminal decodes it; vaxis reads only its size
/// from the header. Other formats are `error.UnsupportedImageFormat`: decode
/// them with an image library and transmit the pixels with `transmit`.
pub fn loadImage(
    self: *Vaxis,
    alloc: std.mem.Allocator,
    tty: *std.Io.Writer,
    src: Image.Source,
) !Image {
    if (!self.caps.kitty_graphics) return error.NoGraphicsCapability;

    const bytes = switch (src) {
        .path => |path| try std.Io.Dir.cwd().readFileAlloc(self.io, path, alloc, .unlimited),
        .mem => |bytes| bytes,
    };
    defer if (src == .path) alloc.free(bytes);

    // A PNG starts with its signature and then the IHDR chunk, whose data
    // begins with the width and height as big-endian u32s.
    if (bytes.len < 24 or
        !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n") or
        !std.mem.eql(u8, bytes[12..16], "IHDR"))
        return error.UnsupportedImageFormat;
    const width = std.mem.readInt(u32, bytes[16..20], .big);
    const height = std.mem.readInt(u32, bytes[20..24], .big);
    if (width > std.math.maxInt(u16) or height > std.math.maxInt(u16)) return error.ImageTooLarge;

    return self.transmit(
        alloc,
        tty,
        .{ .bytes = bytes },
        .{ .format = .png, .width = @intCast(width), .height = @intCast(height) },
    );
}

fn graphicsFormat(format: Image.TransmitFormat) kitty.Format {
    return switch (format) {
        .rgb => .rgb,
        .rgba => .rgba,
        .png => .png,
    };
}

/// Gives each piece a placement id in `next_placements`. A piece keeps the id of its image on screen,
/// so that the terminal moves or changes the placement instead of drawing a new one.
fn assignPlacements(self: *Vaxis, pieces: []const ImageList.Piece) std.mem.Allocator.Error!void {
    const last = self.screen_last.placements.items;
    const next = &self.screen_last.next_placements;
    next.clearRetainingCapacity();
    try next.ensureTotalCapacity(self.screen_last.arena.allocator(), pieces.len);
    for (pieces, 0..) |piece, i| {
        const found = if (i < last.len and !last[i].kept and std.meta.eql(last[i].piece, piece))
            i
        else for (last, 0..) |placed, n| {
            if (!placed.kept and std.meta.eql(placed.piece, piece)) break n;
        } else null;
        if (found) |n| {
            last[n].kept = true;
            next.appendAssumeCapacity(.{
                .piece = piece,
                .placement_id = last[n].placement_id,
                .stale = last[n].stale,
            });
        } else next.appendAssumeCapacity(.{ .piece = piece, .placement_id = 0, .stale = true });
    }
    for (next.items) |*placed| {
        if (placed.placement_id != 0) continue;
        placed.placement_id = for (last) |*old| {
            if (old.kept or old.piece.img_id != placed.piece.img_id) continue;
            old.kept = true;
            break old.placement_id;
        } else self.screen_last.nextPlacementId();
    }
}

/// Moves the cursor. `from` is its row, and is updated.
fn moveCursor(self: *const Vaxis, tty: *std.Io.Writer, from: *u16, row: u16, col: u16) std.Io.Writer.Error!void {
    defer from.* = row;
    if (self.state.alt_screen) return tty.print(ctlseqs.cup, .{ row + 1, col + 1 });
    try tty.writeByte('\r');
    for (from.*..@max(from.*, row)) |_| try tty.writeByte('\n');
    for (row..@max(from.*, row)) |_| try tty.writeAll(ctlseqs.ri);
    if (col > 0) try tty.print(ctlseqs.cuf, .{col});
}

fn writePlacement(
    tty: *std.Io.Writer,
    piece: ImageList.Piece,
    placement_id: ?u32,
    quiet: kitty.Quiet,
    tmux: bool,
) std.Io.Writer.Error!void {
    const source = piece.source;
    const cmd: kitty.Command = .{
        .tmux = tmux,
        .op = .{ .place = .{
            .offset_x = nonZero(piece.offset_x),
            .offset_y = nonZero(piece.offset_y),
            .source_x = nonZero(source.x),
            .source_y = nonZero(source.y),
            .source_width = nonZero(source.width),
            .source_height = nonZero(source.height),
            .rows = if (piece.sizing == .cells or piece.sizing == .rows) piece.rows else null,
            .columns = if (piece.sizing == .cells or piece.sizing == .cols) piece.cols else null,
            .z_index = if (piece.z_index == 0) null else piece.z_index,
            .cursor = .stay,
        } },
        .image_id = piece.img_id,
        .placement_id = placement_id,
        .quiet = quiet,
    };
    try cmd.write(tty, null);
}

fn nonZero(value: u16) ?u32 {
    return if (value == 0) null else value;
}

/// The image ids and virtual placements one frame has sent. Once the table is
/// full, new keys count as unsent every time.
const SentGraphics = struct {
    keys: [256]u64 = @splat(0),

    /// Adds a nonzero key. Returns false if the frame already has it.
    fn add(self: *SentGraphics, key: u64) bool {
        const start = std.hash.int(key) % self.keys.len;
        for (0..self.keys.len) |n| {
            const slot = &self.keys[(start + n) % self.keys.len];
            if (slot.* == key) return false;
            if (slot.* == 0) {
                slot.* = key;
                break;
            }
        }
        return true;
    }

    /// Asks for errors once per image and frame. A reply per placement would
    /// flood the input.
    fn quiet(self: *SentGraphics, img_id: u32) kitty.Quiet {
        return if (self.add(img_id)) .ok else .all;
    }
};

/// A cell that shows an image with a Unicode placeholder
const PlaceholderCell = struct {
    text: [16]u8,
    cell: Cell,

    /// Fills in the cell at an index of the screen. Returns the image there, or null when the
    /// screen's own cell is visible.
    fn at(self: *PlaceholderCell, vx: *const Vaxis, frame: ImageList.Frame, index: usize) ?*const ImageList.Entry {
        if (frame.placeholders.len == 0 or frame.placeholders[index] == 0) return null;
        const entry = &vx.screen.images.entries.items[frame.placeholders[index] - 1];
        const row = @as(i64, @intCast(index / vx.screen.width)) - entry.row;
        const col = @as(i64, @intCast(index % vx.screen.width)) - entry.col;
        const max = kitty.placeholder_diacritics.len;
        if (row >= max or col >= max) return null;
        self.cell = Image.placeholderCell(entry, @intCast(row), @intCast(col), &self.text);
        self.cell.style.bg = vx.screen.buf[index].style.bg;
        return entry;
    }
};

/// Deletes the virtual placements that no cell shows.
fn deleteUnusedVirtuals(self: *Vaxis, tty: *std.Io.Writer) !void {
    const virtuals = &self.screen_last.virtuals;
    // Keys before `shown` are in use
    var shown: usize = 0;
    for (self.screen_last.buf) |*cell| {
        if (shown == virtuals.items.len) return;
        // Wide or scaled text covers skipped cells
        const key = cell.virtualKey();
        if (key == 0 or cell.skipped) continue;
        const n = std.mem.findScalarPos(u64, virtuals.items, shown, key) orelse continue;
        std.mem.swap(u64, &virtuals.items[shown], &virtuals.items[n]);
        shown += 1;
    }
    try self.deleteVirtuals(tty, shown);
}

fn deleteVirtuals(self: *Vaxis, tty: *std.Io.Writer, start: usize) !void {
    const virtuals = &self.screen_last.virtuals;
    for (virtuals.items[start..]) |key|
        try deletePlacement(tty, @intCast(key >> 32), @truncate(key), self.tmux);
    virtuals.shrinkRetainingCapacity(start);
}

fn virtualKey(entry: *const ImageList.Entry) u64 {
    return @as(u64, entry.img_id) << 32 | Image.placeholderId(entry.rows, entry.cols);
}

fn writeVirtualPlacement(
    tty: *std.Io.Writer,
    entry: *const ImageList.Entry,
    quiet: kitty.Quiet,
    tmux: bool,
) std.Io.Writer.Error!void {
    const cmd: kitty.Command = .{
        .tmux = tmux,
        .op = .{ .place = .{
            .rows = entry.rows,
            .columns = entry.cols,
            .virtual = true,
        } },
        .image_id = entry.img_id,
        .placement_id = Image.placeholderId(entry.rows, entry.cols),
        .quiet = quiet,
    };
    try cmd.write(tty, null);
}

const Shift = struct {
    top: u16,
    bottom: u16,
    /// Positive to move rows up.
    rows: i32,
};

/// Whether the last frame already shows `cell`, and it affects no other cell
inline fn isUnchanged(last: *const InternalScreen.InternalCell, cell: *const Cell) bool {
    const unscaled: u15 = @bitCast(Cell.Scale{});
    // An image cell is drawn again, since its placement can change
    return @as(u15, @bitCast(cell.scale)) == unscaled and
        !last.skipped and
        !last.skip and
        last.image_id == 0 and
        !last.image_stale and
        // Render compares every cell on every frame, and a call here costs more than the compare
        @call(.always_inline, InternalScreen.InternalCell.eql, .{ last, cell });
}

/// Counts the cells at the start of `new` that need no drawing, looking at the first `limit`. `col`
/// is the column of the first one. Stops at scaled cells, which affect the cells around them. The
/// count includes the cells a wide character covers, so it can be more than `limit`.
fn unchangedCells(
    last: []const InternalScreen.InternalCell,
    new: []const Cell,
    limit: usize,
    col: usize,
    columns: usize,
) usize {
    var i: usize = 0;
    while (i < limit) {
        // Most cells are one column wide. A loop of their own keeps its stride constant.
        i += for (last[i..limit], new[i..limit], 0..) |*last_cell, *cell, n| {
            if (cell.char.width != 1 or !isUnchanged(last_cell, cell)) break n;
        } else return limit;
        const width = new[i].char.width;
        // A width of 0 has to be measured, which the caller does
        if (width < 2 or !isUnchanged(&last[i], &new[i])) break;
        // A wide character that crosses the end of a row moves the cells after it
        if ((col + i) % columns + width > columns) break;
        // Covered cells must already be marked, as drawing this cell would mark them
        for (last[i + 1 .. @min(i + width, last.len)]) |*covered| {
            if (!covered.skipped) return i;
        }
        i += width;
    }
    return i;
}

/// Finds rows of the last frame that the new frame shows moved up or down, when scrolling the
/// terminal would save redrawing at least a few rows.
fn findScroll(self: *Vaxis, frame: ImageList.Frame) ?Shift {
    const height = self.screen.height;
    const width = self.screen.width;
    const last_screen = &self.screen_last;
    const known = last_screen.row_hashes_known;
    last_screen.row_hashes_known = false;
    if (height < 4 or width == 0) return null;
    // The terminal scrolls images too
    if (frame.pieces.len > 0 or frame.placeholders.len > 0 or last_screen.placements.items.len > 0) return null;
    assert(last_screen.width == width);
    assert(last_screen.height == height);
    // A row that moved shows text that another row of the last frame showed. Check a few rows for
    // that first, to keep other frames cheap.
    const probes = [_]u16{ 1, height / 4, height / 2, height - height / 4 - 1, height - 2 };
    search: for (probes) |probe| {
        const new_row = self.screen.buf[probe * width ..][0..width];
        if (rowTextEql(last_screen.buf[probe * width ..][0..width], new_row)) continue;
        for (0..height) |row| {
            if (row != probe and rowTextEql(last_screen.buf[row * width ..][0..width], new_row)) break :search;
        }
    } else return null;

    const new_rows = last_screen.next_row_hashes;
    for (new_rows, 0..) |*hash, row| {
        hash.* = rowHash(self.screen.buf[row * width ..][0..width]) orelse return null;
    }
    const last_rows = last_screen.row_hashes;
    if (!known) for (last_rows, 0..) |*hash, row| {
        hash.* = lastRowHash(last_screen.buf[row * width ..][0..width]) orelse return null;
    };
    // The cell diff gives the last frame the text of this one.
    std.mem.swap([]u64, &last_screen.row_hashes, &last_screen.next_row_hashes);
    last_screen.row_hashes_known = true;

    var unmoved: u32 = 0;
    for (new_rows, last_rows) |a, b| unmoved += @intFromBool(a == b);
    var best: i32 = 0;
    var best_count: u32 = unmoved;
    // A shift by `distance` rows matches at most `height - distance` rows.
    var distance: u16 = 1;
    while (distance < height and height - distance > best_count) : (distance += 1) {
        for ([_]i32{ distance, -@as(i32, distance) }) |k| {
            var count: u32 = 0;
            for (0..height) |row| {
                const from = @as(i32, @intCast(row)) + k;
                if (from < 0 or from >= height) continue;
                count += @intFromBool(new_rows[row] == last_rows[@intCast(from)]);
            }
            if (count > best_count) {
                best = k;
                best_count = count;
            }
        }
    }
    if (best == 0 or best_count < unmoved + 3) return null;

    var first: u16 = height;
    var last: u16 = 0;
    for (0..height) |row| {
        const from = @as(i32, @intCast(row)) + best;
        if (from < 0 or from >= height or new_rows[row] != last_rows[@intCast(from)]) continue;
        first = @min(first, @as(u16, @intCast(row)));
        last = @max(last, @as(u16, @intCast(row)));
    }
    return if (best > 0)
        .{ .top = first, .bottom = @intCast(@min(height - 1, last + best)), .rows = best }
    else
        .{ .top = @intCast(first + best), .bottom = last, .rows = best };
}

fn rowTextEql(last: []const InternalScreen.InternalCell, new: []const Cell) bool {
    for (last, new) |*last_cell, *cell| {
        if (!std.mem.eql(u8, last_cell.grapheme(), cell.char.grapheme)) return false;
    }
    return true;
}

fn mix(hash: u64, word: u64) u64 {
    return std.math.rotl(u64, (hash ^ word) *% 0x9e3779b97f4a7c15, 29);
}

fn bytesWord(bytes: []const u8) u64 {
    if (bytes.len == 1) return 1 | @as(u64, bytes[0]) << 8;
    var word: u64 = bytes.len;
    for (bytes[0..@min(bytes.len, 7)], 1..) |byte, i| word |= @as(u64, byte) << @intCast(8 * i);
    return word;
}

/// A hash of the text of a row of the new frame, or null when it holds cells that a scroll can't
/// move. Rows that differ only in style can hash the same, so a scroll can choose rows that need
/// their styles drawn again.
fn rowHash(cells: []const Cell) ?u64 {
    var hash: u64 = 0;
    for (cells) |*cell| {
        if (!cell.scale.eql(.{})) return null;
        hash = mix(hash, bytesWord(cell.char.grapheme));
    }
    return hash;
}

/// A hash of a row of the last frame, equal to `rowHash` of the same cells.
fn lastRowHash(cells: []const InternalScreen.InternalCell) ?u64 {
    var hash: u64 = 0;
    for (cells) |*cell| {
        if (cell.image_id != 0 or !cell.scale.eql(.{})) return null;
        hash = mix(hash, bytesWord(cell.grapheme()));
    }
    return hash;
}

/// Without graphics, placeholder cells are spaces, since the terminal would
/// show U+10EEEE as a missing glyph
fn writeGrapheme(tty: *std.Io.Writer, cell: *const Cell, blank: bool) std.Io.Writer.Error!void {
    const text = if (blank) " " else cell.char.grapheme;
    // Most graphemes are one byte, which `writeByte` copies without a call
    if (text.len == 1) try tty.writeByte(text[0]) else try tty.writeAll(text);
}

fn deletePlacement(tty: *std.Io.Writer, image_id: u32, placement_id: u32, tmux: bool) std.Io.Writer.Error!void {
    const cmd: kitty.Command = .{
        .tmux = tmux,
        .op = .{ .delete = .{ .target = .image } },
        .image_id = image_id,
        .placement_id = placement_id,
        .quiet = .all,
    };
    try cmd.write(tty, null);
}

fn widen(value: ?u16) ?u32 {
    return if (value) |v| v else null;
}

pub const RelativeOptions = struct {
    /// The placement to place relative to. Use `Image.placeholderId` for a
    /// placement drawn with Unicode placeholders.
    parent: struct { image_id: u32, placement_id: ?u32 = null },
    /// The new placement's id, to delete it on its own later
    placement_id: ?u32 = null,
    /// Cells right of the parent's top-left cell. Negative moves left.
    col_offset: i32 = 0,
    /// Cells below the parent's top-left cell. Negative moves up.
    row_offset: i32 = 0,
    size: ?struct { rows: ?u16 = null, cols: ?u16 = null } = null,
    z_index: ?i32 = null,
};

/// Places an image relative to another placement. The terminal moves it with
/// its parent and deletes it with its parent, so the renderer doesn't track
/// it. A parent drawn without placeholders is deleted when it moves, on a
/// refresh or resize, and by deleteImages. On the alternate screen, a parent
/// drawn with placeholders is deleted once no cell shows it, and by
/// exitAltScreen. Place this one again after that. Errors such as ENOPARENT
/// come back as graphics replies. Places nothing while the image's id is 0.
/// Check caps.kitty_graphics_features.relative first.
pub fn placeRelative(self: *Vaxis, tty: *std.Io.Writer, img: Image, opts: RelativeOptions) std.Io.Writer.Error!void {
    if (img.id == 0) return;
    const size = opts.size orelse @as(@TypeOf(opts.size.?), .{});
    const cmd: kitty.Command = .{
        .tmux = self.tmux,
        .op = .{ .place = .{
            .rows = widen(size.rows),
            .columns = widen(size.cols),
            .z_index = opts.z_index,
            .parent = .{
                .image_id = opts.parent.image_id,
                .placement_id = opts.parent.placement_id,
                .columns = opts.col_offset,
                .rows = opts.row_offset,
            },
        } },
        .image_id = img.id,
        .placement_id = opts.placement_id,
        .quiet = .ok,
    };
    try cmd.write(tty, null);
    try tty.flush();
}

/// Placements to delete with `deleteImages`. Cells are 0-based.
pub const DeleteTarget = union(enum) {
    /// Every placement on screen
    visible,
    /// An image's placements, or one placement
    image: struct { id: u32, placement_id: ?u32 = null },
    /// The placements of the newest image with this image number, or one
    /// placement
    number: struct { number: u32, placement_id: ?u32 = null },
    /// Placements under the cursor
    cursor,
    /// An image's animation frames
    frames: u32,
    /// Placements over a cell
    cell: struct { col: u16, row: u16 },
    /// Placements over a cell with a z-index
    cell_z: struct { col: u16, row: u16, z: i32 },
    /// Images with ids from first to last
    id_range: struct { first: u32, last: u32 },
    /// Placements over a column
    column: u16,
    /// Placements over a row
    row: u16,
    /// Placements with a z-index
    z_index: i32,
};

pub const DeleteOptions = struct {
    /// Also free the image data that no placement uses any more
    free: bool = false,
    /// Delete in the next render's synchronized update instead of flushing
    /// now. The terminal shows no changes until that render.
    batch: bool = false,
};

/// Deletes placements. The next render places the app's images again where
/// the delete may have removed them. Terminals don't reply to deletes, even
/// ones they don't support.
pub fn deleteImages(
    self: *Vaxis,
    tty: *std.Io.Writer,
    target: DeleteTarget,
    opts: DeleteOptions,
) std.Io.Writer.Error!void {
    var cmd: kitty.Command = .{
        .tmux = self.tmux,
        .op = .{ .delete = .{ .free = opts.free } },
        .quiet = .ok,
    };
    cmd.op.delete.target = switch (target) {
        .visible => .visible,
        .image => |t| blk: {
            cmd.image_id = t.id;
            cmd.placement_id = t.placement_id;
            break :blk .image;
        },
        .number => |t| blk: {
            cmd.image_number = t.number;
            cmd.placement_id = t.placement_id;
            break :blk .number;
        },
        .cursor => .cursor,
        .frames => |id| blk: {
            cmd.image_id = id;
            break :blk .frames;
        },
        .cell => |c| .{ .cell = .{ .x = @as(u32, c.col) + 1, .y = @as(u32, c.row) + 1 } },
        .cell_z => |c| .{ .cell_z = .{ .x = @as(u32, c.col) + 1, .y = @as(u32, c.row) + 1, .z = c.z } },
        .id_range => |r| .{ .id_range = .{ .first = r.first, .last = r.last } },
        .column => |x| .{ .column = @as(u32, x) + 1 },
        .row => |y| .{ .row = @as(u32, y) + 1 },
        .z_index => |z| .{ .z_index = z },
    };
    if (opts.batch) try self.beginSync(tty);
    try cmd.write(tty, null);
    if (!opts.batch) try tty.flush();
    // Freeing the frames of an image with one frame frees the image
    const ids: [2]u32 = switch (target) {
        .image => |t| .{ t.id, t.id },
        .frames => |id| if (opts.free) .{ id, id } else return,
        .id_range => |r| .{ r.first, r.last },
        else => .{ 1, std.math.maxInt(u32) },
    };
    self.invalidateImages(ids[0], ids[1]);
    // Other deletes may free images too. Placing one then gets a not_found reply.
    const frees_images = opts.free and switch (target) {
        .image => |t| t.placement_id == null,
        .id_range => true,
        else => false,
    };
    if (frees_images) self.image_tracker.markFreed(ids[0], ids[1]);
}

/// Makes the next render place an image again wherever it is on screen. Call
/// it after sending an image again without `transmit`.
pub fn invalidateImage(self: *Vaxis, id: u32) void {
    if (id != 0) self.invalidateImages(id, id);
}

fn invalidateImages(self: *Vaxis, first: u32, last: u32) void {
    for (self.screen_last.buf) |*cell| {
        if (cell.image_id >= first and cell.image_id <= last) cell.image_stale = true;
    }
    for (self.screen_last.placements.items) |*placed| {
        if (placed.piece.img_id >= first and placed.piece.img_id <= last) placed.stale = true;
    }
}

/// deletes an image from the terminal's memory
pub fn freeImage(self: *Vaxis, tty: *std.Io.Writer, id: u32) void {
    self.deleteImages(tty, .{ .image = .{ .id = id } }, .{ .free = true }) catch |err| {
        log.err("couldn't delete image {d}: {}", .{ id, err });
    };
}

/// Put `content` on the clipboard. Plain text goes over OSC 52. Items go over
/// the kitty clipboard protocol (OSC 5522) when the terminal supports it.
/// Otherwise the first item with a text/plain type or alias goes over OSC 52,
/// and the others are dropped.
///
/// A terminal can refuse an OSC 5522 write. When `alloc` is set, it keeps the
/// plain text until the reply, and handleClipboardWrite sends the text over
/// OSC 52 if the write failed. Pass each clipboard_write event to
/// handleClipboardWrite. Only items use `alloc`, and it must outlive the
/// reply. Each call drops the text that an earlier call kept.
pub fn copyToSystemClipboard(
    self: *Vaxis,
    tty: *std.Io.Writer,
    content: clipboard.Copy,
    alloc: ?std.mem.Allocator,
) !void {
    self.clearPendingCopy();
    const copy = switch (content) {
        .text => |text| return writeOsc52(tty, .clipboard, text),
        .mime => |copy| copy,
    };
    const plain = plainText(copy.items);
    if (!self.caps.clipboard) {
        if (plain) |text| try writeOsc52(tty, copy.location, text);
        return;
    }
    if (alloc) |a| if (plain) |text| {
        self.pending_copy = .{ .alloc = a, .text = try a.dupe(u8, text), .location = copy.location };
    };
    errdefer self.clearPendingCopy();
    try self.writeClipboard(tty, copy.location, copy.items);
}

/// Handles the terminal's reply to a write from copyToSystemClipboard. When
/// the terminal refused the write, sends the plain text over OSC 52.
pub fn handleClipboardWrite(self: *Vaxis, tty: *std.Io.Writer, status: clipboard.WriteStatus) !void {
    const pending = self.pending_copy orelse return;
    self.pending_copy = null;
    defer pending.alloc.free(pending.text);
    if (status != .done) try writeOsc52(tty, pending.location, pending.text);
}

fn clearPendingCopy(self: *Vaxis) void {
    const pending = self.pending_copy orelse return;
    pending.alloc.free(pending.text);
    self.pending_copy = null;
}

/// Returns the data of the first item with a text/plain type or alias
fn plainText(items: []const clipboard.Item) ?[]const u8 {
    for (items) |item| {
        if (clipboard.isPlainText(item.mime)) return item.data;
        for (item.aliases) |alias| {
            if (clipboard.isPlainText(alias)) return item.data;
        }
    }
    return null;
}

fn writeOsc52(tty: *std.Io.Writer, location: clipboard.Location, text: []const u8) !void {
    try tty.print(ctlseqs.osc52_clipboard_copy, .{osc52Selection(location)});
    try base64Encoder.encodeWriter(tty, text);
    try tty.writeAll("\x1b\\");
    try tty.flush();
}

fn osc52Selection(location: clipboard.Location) u8 {
    return switch (location) {
        .clipboard => 'c',
        .primary => 'p',
    };
}

/// Ask the terminal for the clipboard's data. Plain text is read with OSC 52.
/// MIME types are read with the kitty clipboard protocol (OSC 5522) when the
/// terminal supports it. Otherwise they are read with OSC 52 when they include
/// text/plain, and the request fails with error.Unsupported when they do not.
///
/// The reply arrives as a clipboard event, so it needs an allocator from
/// setPasteAllocator. An OSC 5522 read can also fail with a clipboard_error
/// event. A refused OSC 52 read gets no reply.
pub fn requestSystemClipboard(self: *Vaxis, tty: *std.Io.Writer, request: clipboard.Request) !void {
    if (self.pasteAllocator() == null) {
        return error.NoPasteAllocator;
    }
    const read = switch (request) {
        .text => return requestOsc52(tty, .clipboard),
        .mime => |read| read,
    };
    if (self.caps.clipboard) return requestClipboard(tty, read.location, read.types, read.password);
    var types = std.mem.tokenizeAny(u8, read.types, " \t\r\n");
    while (types.next()) |mime| {
        if (clipboard.isPlainText(mime)) return requestOsc52(tty, read.location);
    }
    return error.Unsupported;
}

fn requestOsc52(tty: *std.Io.Writer, location: clipboard.Location) !void {
    try tty.print(ctlseqs.osc52_clipboard_request, .{osc52Selection(location)});
    try tty.flush();
}

/// Turn kitty clipboard paste events (mode 5522) on or off. While they are on,
/// a paste sends a clipboard_types event in place of a bracketed paste, and
/// the application reads the types it wants with requestSystemClipboard. The
/// events need an allocator from setPasteAllocator.
pub fn setClipboardPasteEvents(self: *Vaxis, tty: *std.Io.Writer, enable: bool) !void {
    if (enable and self.pasteAllocator() == null) {
        return error.NoPasteAllocator;
    }
    try tty.writeAll(if (enable) ctlseqs.clipboard_paste_events_set else ctlseqs.clipboard_paste_events_reset);
    try tty.flush();
    self.state.clipboard_paste_events = enable;
}

fn requestClipboard(
    tty: *std.Io.Writer,
    location: clipboard.Location,
    mime_types: []const u8,
    password: ?[]const u8,
) !void {
    try tty.writeAll("\x1b]5522;type=read");
    if (location == .primary) try tty.writeAll(":loc=primary");
    if (password) |pw| {
        try tty.writeAll(":pw=");
        try base64Encoder.encodeWriter(tty, pw);
        // The spec's name for a password from a paste event
        try tty.writeAll(":name=UGFzdGUgZXZlbnQ=");
    }
    try tty.writeByte(';');
    try base64Encoder.encodeWriter(tty, mime_types);
    try tty.writeAll("\x1b\\");
    try tty.flush();
}

/// Put `items` on the clipboard, one for each MIME type, with the kitty
/// clipboard protocol (OSC 5522). An item's aliases offer its data under more
/// types without sending it again.
fn writeClipboard(
    _: *const Vaxis,
    tty: *std.Io.Writer,
    location: clipboard.Location,
    items: []const clipboard.Item,
) !void {
    const chunk_size = 4096;
    try tty.writeAll(if (location == .primary)
        "\x1b]5522;type=write:loc=primary\x1b\\"
    else
        "\x1b]5522;type=write\x1b\\");
    for (items) |item| {
        var rest = item.data;
        while (true) {
            const chunk = rest[0..@min(rest.len, chunk_size)];
            rest = rest[chunk.len..];
            try tty.writeAll("\x1b]5522;type=wdata:mime=");
            try base64Encoder.encodeWriter(tty, item.mime);
            try tty.writeByte(';');
            try base64Encoder.encodeWriter(tty, chunk);
            try tty.writeAll("\x1b\\");
            if (rest.len == 0) break;
        }
        if (item.aliases.len > 0) {
            try tty.writeAll("\x1b]5522;type=walias:mime=");
            try base64Encoder.encodeWriter(tty, item.mime);
            try tty.writeByte(';');
            try encodeBase64Words(tty, item.aliases);
            try tty.writeAll("\x1b\\");
        }
    }
    try tty.writeAll("\x1b]5522;type=wdata\x1b\\");
    try tty.flush();
}

/// Writes `words`, separated by spaces, as one base64 string
fn encodeBase64Words(tty: *std.Io.Writer, words: []const []const u8) !void {
    // Each encodeWriter call pads its own output, so only the last call may
    // see a length that is not a multiple of 3.
    var buf: [96]u8 = undefined;
    comptime assert(buf.len % 3 == 0);
    var len: usize = 0;
    for (words, 0..) |word, i| {
        const parts = [_][]const u8{ if (i > 0) " " else "", word };
        for (parts) |part| for (part) |byte| {
            buf[len] = byte;
            len += 1;
            if (len == buf.len) {
                try base64Encoder.encodeWriter(tty, &buf);
                len = 0;
            }
        };
    }
    try base64Encoder.encodeWriter(tty, buf[0..len]);
}

/// Set the default terminal foreground color
pub fn setTerminalForegroundColor(self: *Vaxis, tty: *std.Io.Writer, rgb: [3]u8) !void {
    try tty.print(ctlseqs.osc10_set, .{ rgb[0], rgb[0], rgb[1], rgb[1], rgb[2], rgb[2] });
    try tty.flush();
    self.state.changed_default_fg = true;
}

/// Set the default terminal background color
pub fn setTerminalBackgroundColor(self: *Vaxis, tty: *std.Io.Writer, rgb: [3]u8) !void {
    try tty.print(ctlseqs.osc11_set, .{ rgb[0], rgb[0], rgb[1], rgb[1], rgb[2], rgb[2] });
    try tty.flush();
    self.state.changed_default_bg = true;
}

/// Set the terminal cursor color
pub fn setTerminalCursorColor(self: *Vaxis, tty: *std.Io.Writer, rgb: [3]u8) !void {
    try tty.print(ctlseqs.osc12_set, .{ rgb[0], rgb[0], rgb[1], rgb[1], rgb[2], rgb[2] });
    try tty.flush();
    self.state.changed_cursor_color = true;
}

/// Set the terminal secondary cursor color
pub fn setTerminalCursorSecondaryColor(self: *Vaxis, tty: *std.Io.Writer, rgb: [3]u8) error{WriteFailed}!void {
    if (self.caps.multi_cursor) {
        try tty.print(ctlseqs.secondary_cursors_rgb, .{ rgb[0], rgb[1], rgb[2] });
        try tty.flush();
        self.state.changed_secondary_cursor_color = true;
    }
}

/// Removes every secondary cursor from the next frame
pub fn resetAllTerminalSecondaryCursors(self: *Vaxis) void {
    self.screen.cursor_secondary.clearRetainingCapacity();
}

/// Adds a secondary cursor to the next frame. `alloc` must be the allocator passed to `resize`.
pub fn addTerminalSecondaryCursor(
    self: *Vaxis,
    alloc: std.mem.Allocator,
    cursor: Screen.SecondaryCursor,
) error{OutOfMemory}!void {
    try self.screen.cursor_secondary.append(alloc, cursor);
}

fn secondaryCursorHash(cursors: []const Screen.SecondaryCursor) u64 {
    if (cursors.len == 0) return 0;
    var hasher: std.hash.Wyhash = .init(0);
    for (cursors) |cursor| std.hash.autoHash(&hasher, cursor);
    return hasher.final() | 1;
}

/// Request the terminal cursor position. Add `cursor_position: vaxis.Screen.Cursor`
/// to your Event union to receive the zero-based row and column asynchronously.
/// Multiple requests may be outstanding. Complete terminal capability queries first.
/// Pending requests expire lazily one second after the last request. No timer is
/// started. While a request is pending, legacy F3 sequences that look like reports
/// are ambiguous; late replies cannot be distinguished from keys or newer replies.
pub fn queryCursorPosition(self: *Vaxis, tty: *std.Io.Writer) !void {
    try self.cursor_position_requests.requestApplication();
    tty.writeAll(ctlseqs.cursor_position_request) catch |err| {
        _ = self.cursor_position_requests.consume();
        return err;
    };
    // Once buffered, the request may reach the terminal even if flushing fails.
    try tty.flush();
}

/// Request a color report from the terminal. Note: not all terminals support
/// reporting colors. It is always safe to try, but you may not receive a
/// response.
pub fn queryColor(_: *const Vaxis, tty: *std.Io.Writer, kind: Cell.Color.Kind) !void {
    try writeColorQuery(tty, kind);
    try tty.flush();
}

/// Requests a color report for each of `kinds`, with one flush. See queryColor.
pub fn queryColors(_: *const Vaxis, tty: *std.Io.Writer, kinds: []const Cell.Color.Kind) !void {
    for (kinds) |kind| try writeColorQuery(tty, kind);
    try tty.flush();
}

/// Whether cells can have blended colors
pub fn canShowRgb(self: *const Vaxis) bool {
    return self.caps.rgb and !self.caps.no_color;
}

/// Keeps a reported color in the screen's palette. Call it on the thread that
/// draws. Does nothing if the terminal can't show RGB colors. Returns whether
/// the palette changed.
pub fn recordColor(self: *Vaxis, report: Cell.Color.Report) bool {
    if (!self.canShowRgb()) return false;
    const before = self.screen.palette;
    self.screen.palette.record(report);
    return !std.meta.eql(before, self.screen.palette);
}

fn writeColorQuery(tty: *std.Io.Writer, kind: Cell.Color.Kind) !void {
    switch (kind) {
        .fg => try tty.writeAll(ctlseqs.osc10_query),
        .bg => try tty.writeAll(ctlseqs.osc11_query),
        .cursor => try tty.writeAll(ctlseqs.osc12_query),
        .index => |idx| try tty.print(ctlseqs.osc4_query, .{idx}),
    }
}

/// Subscribe to color theme updates. A `color_scheme: Color.Scheme` tag must
/// exist on your Event type to receive the response. This is a queried
/// capability. Support can be detected by checking the value of
/// vaxis.caps.color_scheme_updates. The initial scheme will be reported when
/// subscribing.
pub fn subscribeToColorSchemeUpdates(self: *Vaxis, tty: *std.Io.Writer) !void {
    try tty.writeAll(ctlseqs.color_scheme_request);
    try tty.writeAll(ctlseqs.color_scheme_set);
    try tty.flush();
    self.state.color_scheme_updates = true;
}

pub fn deviceStatusReport(_: *const Vaxis, tty: *std.Io.Writer) !void {
    try tty.writeAll(ctlseqs.device_status_report);
    try tty.flush();
}

/// prettyPrint is used to print the contents of the Screen to the tty. The state is not stored, and
/// the cursor will be put on the next line after the last line is printed. This is useful to
/// sequentially print data in a styled format to eg. stdout. This function returns an error if you
/// are not in the alt screen. The cursor is always hidden, and mouse shapes are not available
pub fn prettyPrint(self: *Vaxis, tty: *std.Io.Writer) !void {
    if (self.state.alt_screen) return error.NotInPrimaryScreen;

    try tty.writeAll(ctlseqs.hide_cursor);
    try self.beginSync(tty);
    errdefer {
        tty.writeAll(ctlseqs.sgr_reset ++ ctlseqs.sync_reset) catch {};
        self.state.sync_open = false;
    }
    try tty.writeAll(ctlseqs.sgr_reset);

    var reposition: bool = false;
    var row: u16 = 0;
    var col: u16 = 0;
    var cursor: Style = .{};
    var sent: SentGraphics = .{};
    var prev_virtual = false;
    var link: Hyperlink = .{};
    var cursor_pos: struct {
        row: u16 = 0,
        col: u16 = 0,
    } = .{};

    const frame = try self.screen.images.frame(
        self.screen.buf,
        self.screen.width,
        self.screen.image_placeholders,
    );
    var i: u16 = 0;
    while (i < self.screen.buf.len) {
        var placeholder: PlaceholderCell = undefined;
        const shown = placeholder.at(self, frame, i);
        const cell = if (shown != null) &placeholder.cell else &self.screen.buf[i];
        const w = blk: {
            if (cell.char.width != 0) break :blk cell.char.width;

            const method: gwidth.Method = self.caps.unicode;
            const width = gwidth.gwidth(cell.char.grapheme, method);
            break :blk @max(1, width);
        };
        defer {
            // advance by the width of this char mod 1
            assert(w > 0);
            var j = i + 1;
            while (j < i + w) : (j += 1) {
                if (j >= self.screen_last.buf.len) break;
                self.screen_last.buf[j].skipped = true;
            }
            col += w;
            i += w;
        }
        if (col >= self.screen.width) {
            row += 1;
            col = 0;
            // Rely on terminal wrapping to reposition into next row instead of forcing it
            if (!cell.wrapped)
                reposition = true;
        }
        if (cell.default) {
            reposition = true;
            continue;
        }
        defer {
            cursor = cell.style;
            link = cell.link;
        }

        // reposition the cursor, if needed
        if (reposition) {
            reposition = false;
            if (link.uri.len > 0) try tty.writeAll(ctlseqs.osc8_clear);
            link = .{};
            if (cursor_pos.row == row) {
                const n = col - cursor_pos.col;
                if (n > 0)
                    try tty.print(ctlseqs.cuf, .{n});
            } else {
                const n = row - cursor_pos.row;
                for (0..n) |_| {
                    try tty.writeByte('\n');
                }
                try tty.writeByte('\r');
                if (col > 0)
                    try tty.print(ctlseqs.cuf, .{col});
            }
        }

        if (shown) |entry| {
            // The app may exit before a reply arrives
            if (self.caps.kitty_graphics and sent.add(virtualKey(entry)))
                try writeVirtualPlacement(tty, entry, .all, self.tmux);
        }

        // something is different, so let's loop through everything and
        // find out what

        // foreground
        const virtual = shown != null;
        // Placeholder colors hold image ids, so they are sent even with
        // NO_COLOR, and reset before the next cell
        if (self.caps.no_color and prev_virtual and !virtual)
            try tty.writeAll(ctlseqs.fg_reset ++ ctlseqs.ul_reset);
        prev_virtual = virtual;
        if (self.caps.no_color and virtual or !self.caps.no_color and !Cell.Color.eql(cursor.fg, cell.style.fg)) {
            switch (cell.style.fg) {
                .default => try tty.writeAll(ctlseqs.fg_reset),
                .index => |idx| {
                    switch (idx) {
                        0...7 => try tty.print(ctlseqs.fg_base, .{idx}),
                        8...15 => try tty.print(ctlseqs.fg_bright, .{idx - 8}),
                        else => {
                            switch (self.sgr) {
                                .standard => try tty.print(ctlseqs.fg_indexed, .{idx}),
                                .legacy => try tty.print(ctlseqs.fg_indexed_legacy, .{idx}),
                            }
                        },
                    }
                },
                .rgb => |rgb| {
                    switch (self.sgr) {
                        .standard => try tty.print(ctlseqs.fg_rgb, .{ rgb[0], rgb[1], rgb[2] }),
                        .legacy => try tty.print(ctlseqs.fg_rgb_legacy, .{ rgb[0], rgb[1], rgb[2] }),
                    }
                },
            }
        }
        // background
        if (!self.caps.no_color and !Cell.Color.eql(cursor.bg, cell.style.bg)) {
            switch (cell.style.bg) {
                .default => try tty.writeAll(ctlseqs.bg_reset),
                .index => |idx| {
                    switch (idx) {
                        0...7 => try tty.print(ctlseqs.bg_base, .{idx}),
                        8...15 => try tty.print(ctlseqs.bg_bright, .{idx - 8}),
                        else => {
                            switch (self.sgr) {
                                .standard => try tty.print(ctlseqs.bg_indexed, .{idx}),
                                .legacy => try tty.print(ctlseqs.bg_indexed_legacy, .{idx}),
                            }
                        },
                    }
                },
                .rgb => |rgb| {
                    switch (self.sgr) {
                        .standard => try tty.print(ctlseqs.bg_rgb, .{ rgb[0], rgb[1], rgb[2] }),
                        .legacy => try tty.print(ctlseqs.bg_rgb_legacy, .{ rgb[0], rgb[1], rgb[2] }),
                    }
                },
            }
        }
        // underline color
        if (self.caps.no_color and virtual or !self.caps.no_color and !Cell.Color.eql(cursor.ul, cell.style.ul)) {
            switch (cell.style.ul) {
                .default => try tty.writeAll(ctlseqs.ul_reset),
                .index => |idx| {
                    switch (self.sgr) {
                        .standard => try tty.print(ctlseqs.ul_indexed, .{idx}),
                        .legacy => try tty.print(ctlseqs.ul_indexed_legacy, .{idx}),
                    }
                },
                .rgb => |rgb| {
                    if (self.enable_workarounds)
                        try tty.print(ctlseqs.ul_rgb_conpty, .{ rgb[0], rgb[1], rgb[2] })
                    else switch (self.sgr) {
                        .standard => try tty.print(ctlseqs.ul_rgb, .{ rgb[0], rgb[1], rgb[2] }),
                        .legacy => {
                            try tty.print(ctlseqs.ul_rgb_legacy, .{ rgb[0], rgb[1], rgb[2] });
                        },
                    }
                },
            }
        }
        // underline style
        if (cursor.ul_style != cell.style.ul_style) {
            const seq = switch (cell.style.ul_style) {
                .off => ctlseqs.ul_off,
                .single => ctlseqs.ul_single,
                .double => ctlseqs.ul_double,
                .curly => ctlseqs.ul_curly,
                .dotted => ctlseqs.ul_dotted,
                .dashed => ctlseqs.ul_dashed,
            };
            try tty.writeAll(seq);
        }
        // bold
        if (cursor.bold != cell.style.bold) {
            const seq = switch (cell.style.bold) {
                true => ctlseqs.bold_set,
                false => ctlseqs.bold_dim_reset,
            };
            try tty.writeAll(seq);
            if (cell.style.dim) {
                try tty.writeAll(ctlseqs.dim_set);
            }
        }
        // dim
        if (cursor.dim != cell.style.dim) {
            const seq = switch (cell.style.dim) {
                true => ctlseqs.dim_set,
                false => ctlseqs.bold_dim_reset,
            };
            try tty.writeAll(seq);
            if (cell.style.bold) {
                try tty.writeAll(ctlseqs.bold_set);
            }
        }
        // dim
        if (cursor.italic != cell.style.italic) {
            const seq = switch (cell.style.italic) {
                true => ctlseqs.italic_set,
                false => ctlseqs.italic_reset,
            };
            try tty.writeAll(seq);
        }
        // dim
        if (cursor.blink != cell.style.blink) {
            const seq = switch (cell.style.blink) {
                true => ctlseqs.blink_set,
                false => ctlseqs.blink_reset,
            };
            try tty.writeAll(seq);
        }
        // reverse
        if (cursor.reverse != cell.style.reverse) {
            const seq = switch (cell.style.reverse) {
                true => ctlseqs.reverse_set,
                false => ctlseqs.reverse_reset,
            };
            try tty.writeAll(seq);
        }
        // invisible
        if (cursor.invisible != cell.style.invisible) {
            const seq = switch (cell.style.invisible) {
                true => ctlseqs.invisible_set,
                false => ctlseqs.invisible_reset,
            };
            try tty.writeAll(seq);
        }
        // strikethrough
        if (cursor.strikethrough != cell.style.strikethrough) {
            const seq = switch (cell.style.strikethrough) {
                true => ctlseqs.strikethrough_set,
                false => ctlseqs.strikethrough_reset,
            };
            try tty.writeAll(seq);
        }

        // url
        if (!std.mem.eql(u8, link.uri, cell.link.uri)) {
            var ps = cell.link.params;
            if (cell.link.uri.len == 0) {
                // Empty out the params no matter what if we don't have
                // a url
                ps = "";
            }
            try tty.print(ctlseqs.osc8, .{ ps, cell.link.uri });
        }
        try writeGrapheme(tty, cell, virtual and !self.caps.kitty_graphics);
        cursor_pos.col = col + w;
        cursor_pos.row = row;
    }
    if (link.uri.len > 0) try tty.writeAll(ctlseqs.osc8_clear);
    var last_row = cursor_pos.row;
    for (frame.pieces) |piece| {
        last_row = @max(last_row, piece.row + piece.rows - 1);
        try self.moveCursor(tty, &cursor_pos.row, piece.row, piece.col);
        try writePlacement(tty, piece, null, .all, self.tmux);
    }
    if (frame.pieces.len > 0) try self.moveCursor(tty, &cursor_pos.row, last_row, 0);
    try tty.writeAll("\r\n" ++ ctlseqs.sgr_reset ++ ctlseqs.sync_reset);
    self.state.sync_open = false;
    try tty.flush();
}

/// Set the terminal's current working directory
pub fn setTerminalWorkingDirectory(
    self: *Vaxis,
    tty: *std.Io.Writer,
    path: []const u8,
    hostname_: ?[]const u8,
) !void {
    if (path.len == 0 or path[0] != '/')
        return error.InvalidAbsolutePath;
    const hostname = hostname_ orelse self.env_map.get("HOSTNAME") orelse "localhost";

    const uri: std.Uri = .{
        .scheme = "file",
        .host = .{ .raw = hostname },
        .path = .{ .raw = path },
    };
    try tty.print(ctlseqs.osc7, .{uri.fmt(.{ .scheme = true, .authority = true, .path = true })});
    try tty.flush();
}

test "queryCursorPosition: failed write does not leave a pending request" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    var failing: std.Io.Writer = .failing;
    try std.testing.expectError(error.WriteFailed, vx.queryCursorPosition(&failing));
    try std.testing.expectEqual(@as(usize, 0), vx.cursor_position_requests.pending());

    try vx.queryCursorPosition(&writer.writer);
    try std.testing.expectError(error.WriteFailed, vx.queryCursorPosition(&failing));
    try std.testing.expectEqual(@as(usize, 1), vx.cursor_position_requests.pending());
}

test "paste features need an allocator, which they never set themselves" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    try std.testing.expectEqual(@as(?std.mem.Allocator, null), vx.pasteAllocator());

    // Each feature needs the allocator before it can be turned on.
    try std.testing.expectError(error.NoPasteAllocator, vx.setBracketedPaste(&writer.writer, true));
    try std.testing.expectError(error.NoPasteAllocator, vx.requestSystemClipboard(&writer.writer, .text));
    try std.testing.expectError(error.NoPasteAllocator, vx.setClipboardPasteEvents(&writer.writer, true));
    try std.testing.expectError(
        error.NoPasteAllocator,
        vx.requestSystemClipboard(&writer.writer, .{ .mime = .{ .types = "text/plain" } }),
    );

    // The allocator is provided once, and neither feature replaces it.
    vx.setPasteAllocator(std.testing.allocator);
    try std.testing.expectEqual(std.testing.allocator, vx.pasteAllocator().?);

    try vx.requestSystemClipboard(&writer.writer, .text);
    try std.testing.expect(!vx.state.bracketed_paste);
    try std.testing.expectEqual(std.testing.allocator, vx.pasteAllocator().?);

    try vx.setBracketedPaste(&writer.writer, true);
    try std.testing.expect(vx.state.bracketed_paste);
    try vx.setBracketedPaste(&writer.writer, false);
    try std.testing.expect(!vx.state.bracketed_paste);
    try std.testing.expectEqual(std.testing.allocator, vx.pasteAllocator().?);

    try vx.setClipboardPasteEvents(&writer.writer, true);
    try std.testing.expect(vx.state.clipboard_paste_events);
    try std.testing.expectEqual(std.testing.allocator, vx.pasteAllocator().?);
}

test "clipboard: paste events, reads and writes" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);
    vx.setPasteAllocator(std.testing.allocator);

    try vx.setClipboardPasteEvents(&writer.writer, true);
    try std.testing.expectEqualStrings("\x1b[?5522h", writer.written());
    writer.clearRetainingCapacity();
    try vx.resetState(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b[?5522l") != null);
    try std.testing.expect(!vx.state.clipboard_paste_events);
    writer.clearRetainingCapacity();

    // Without OSC 5522, plain text is read with OSC 52, and other types fail.
    try vx.requestSystemClipboard(&writer.writer, .text);
    try vx.requestSystemClipboard(&writer.writer, .{ .mime = .{ .types = "text/html text/plain" } });
    try vx.requestSystemClipboard(&writer.writer, .{ .mime = .{ .types = "TEXT/PLAIN", .location = .primary } });
    try std.testing.expectEqualStrings("\x1b]52;c;?\x1b\\\x1b]52;c;?\x1b\\\x1b]52;p;?\x1b\\", writer.written());
    try std.testing.expectError(
        error.Unsupported,
        vx.requestSystemClipboard(&writer.writer, .{ .mime = .{ .types = "image/png" } }),
    );
    writer.clearRetainingCapacity();

    // With OSC 5522, types are read with it. A read with the password from a
    // paste event, as in the spec
    vx.caps.clipboard = true;
    try vx.requestSystemClipboard(&writer.writer, .{ .mime = .{ .types = "text/plain", .password = "secret123" } });
    try vx.requestSystemClipboard(
        &writer.writer,
        .{ .mime = .{ .types = "text/html text/plain", .location = .primary } },
    );
    try vx.requestSystemClipboard(&writer.writer, .text);
    try std.testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\" ++
            "\x1b]5522;type=read:loc=primary;dGV4dC9odG1sIHRleHQvcGxhaW4=\x1b\\" ++
            "\x1b]52;c;?\x1b\\",
        writer.written(),
    );
    writer.clearRetainingCapacity();

    // Data is sent in chunks of at most 4096 bytes, one type after another.
    const png: [5000]u8 = @splat('x');
    try vx.writeClipboard(&writer.writer, .clipboard, &.{
        .{ .mime = "text/plain", .data = "hi" },
        .{ .mime = "image/png", .data = &png },
    });
    const written = writer.written();
    try std.testing.expectStringStartsWith(written, "\x1b]5522;type=write\x1b\\" ++
        "\x1b]5522;type=wdata:mime=dGV4dC9wbGFpbg==;aGk=\x1b\\" ++
        "\x1b]5522;type=wdata:mime=aW1hZ2UvcG5n;");
    try std.testing.expectStringEndsWith(written, "\x1b]5522;type=wdata\x1b\\");
    try std.testing.expectEqual(5, std.mem.count(u8, written, "\x1b]5522;"));
    try std.testing.expectEqual(2, std.mem.count(u8, written, "mime=aW1hZ2UvcG5n;"));
    writer.clearRetainingCapacity();

    try vx.copyToSystemClipboard(&writer.writer, .{ .text = "hello" }, null);
    try std.testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    // An alias offers an item's data under more types.
    try vx.writeClipboard(&writer.writer, .clipboard, &.{
        .{ .mime = "text/markdown", .data = "hi", .aliases = &.{ "text/plain", "text/x-markdown" } },
    });
    try std.testing.expectEqualStrings("\x1b]5522;type=write\x1b\\" ++
        "\x1b]5522;type=wdata:mime=dGV4dC9tYXJrZG93bg==;aGk=\x1b\\" ++
        "\x1b]5522;type=walias:mime=dGV4dC9tYXJrZG93bg==;dGV4dC9wbGFpbiB0ZXh0L3gtbWFya2Rvd24=\x1b\\" ++
        "\x1b]5522;type=wdata\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    // A list longer than the encoder's buffer is still one base64 string.
    const words: [40][]const u8 = @splat("text/plain");
    try encodeBase64Words(&writer.writer, &words);
    const joined = try std.mem.join(std.testing.allocator, " ", &words);
    defer std.testing.allocator.free(joined);
    const want = try std.testing.allocator.alloc(u8, base64Encoder.calcSize(joined.len));
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(base64Encoder.encode(want, joined), writer.written());
}

test "clipboard: copyToSystemClipboard picks OSC 5522 or OSC 52" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);
    const alloc = std.testing.allocator;

    const items: []const clipboard.Item = &.{
        .{ .mime = "text/html", .data = "<b>hi</b>" },
        .{ .mime = "text/markdown", .data = "**hi**", .aliases = &.{"text/plain;charset=utf-8"} },
    };

    // Without OSC 5522, the plain text goes over OSC 52.
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items } }, alloc);
    try std.testing.expectEqualStrings("\x1b]52;c;KipoaSoq\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    // With no plain text, nothing is written.
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items[0..1] } }, alloc);
    try std.testing.expectEqualStrings("", writer.written());

    // With OSC 5522, every item goes over it. A refused write falls back
    // to OSC 52 once.
    vx.caps.clipboard = true;
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items } }, alloc);
    try std.testing.expectStringStartsWith(writer.written(), "\x1b]5522;type=write\x1b\\");
    writer.clearRetainingCapacity();
    try vx.handleClipboardWrite(&writer.writer, .denied);
    try std.testing.expectEqualStrings("\x1b]52;c;KipoaSoq\x1b\\", writer.written());
    writer.clearRetainingCapacity();
    try vx.handleClipboardWrite(&writer.writer, .denied);
    try std.testing.expectEqualStrings("", writer.written());

    // A write that succeeds needs no fallback.
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items } }, alloc);
    writer.clearRetainingCapacity();
    try vx.handleClipboardWrite(&writer.writer, .done);
    try vx.handleClipboardWrite(&writer.writer, .denied);
    try std.testing.expectEqualStrings("", writer.written());

    // Plain text goes over OSC 52 and replaces a copy waiting for its reply.
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items } }, alloc);
    writer.clearRetainingCapacity();
    try vx.copyToSystemClipboard(&writer.writer, .{ .text = "new" }, alloc);
    try vx.handleClipboardWrite(&writer.writer, .denied);
    try std.testing.expectEqualStrings("\x1b]52;c;bmV3\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    // Without an allocator, a refused write has no fallback.
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items } }, null);
    writer.clearRetainingCapacity();
    try vx.handleClipboardWrite(&writer.writer, .denied);
    try std.testing.expectEqualStrings("", writer.written());

    // A write that fails leaves no fallback behind.
    var small: [8]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&small);
    try std.testing.expectError(
        error.WriteFailed,
        vx.copyToSystemClipboard(&fixed, .{ .mime = .{ .items = items } }, alloc),
    );
    try std.testing.expect(vx.pending_copy == null);

    // MIME types match without regard to case.
    vx.caps.clipboard = false;
    try vx.copyToSystemClipboard(
        &writer.writer,
        .{ .mime = .{ .items = &.{.{ .mime = "Text/Plain", .data = "hi" }} } },
        alloc,
    );
    try vx.copyToSystemClipboard(
        &writer.writer,
        .{ .mime = .{ .items = &.{.{ .mime = "text/plainx", .data = "no" }} } },
        alloc,
    );
    try std.testing.expectEqualStrings("\x1b]52;c;aGk=\x1b\\", writer.written());
    vx.caps.clipboard = true;

    writer.clearRetainingCapacity();

    // The primary selection, with and without OSC 5522
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items, .location = .primary } }, alloc);
    try std.testing.expectStringStartsWith(writer.written(), "\x1b]5522;type=write:loc=primary\x1b\\");
    writer.clearRetainingCapacity();
    try vx.handleClipboardWrite(&writer.writer, .denied);
    vx.caps.clipboard = false;
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items, .location = .primary } }, alloc);
    try std.testing.expectEqualStrings("\x1b]52;p;KipoaSoq\x1b\\\x1b]52;p;KipoaSoq\x1b\\", writer.written());
    vx.caps.clipboard = true;

    // deinit frees a copy still waiting for its reply.
    try vx.copyToSystemClipboard(&writer.writer, .{ .mime = .{ .items = items } }, alloc);
}

/// A terminal that applies the subset of sequences `render` writes for ASCII text in the alternate
/// screen, to check that the screen shows what was drawn.
const TestTerminal = struct {
    cols: u16,
    rows: u16,
    cells: [16][16]u8 = @splat(@splat(' ')),
    row: u16 = 0,
    col: u16 = 0,
    top: u16 = 0,
    bottom: u16 = 0,

    fn init(cols: u16, rows: u16) TestTerminal {
        return .{ .cols = cols, .rows = rows, .bottom = rows - 1 };
    }

    fn apply(self: *TestTerminal, bytes: []const u8) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            const byte = bytes[i];
            i += 1;
            switch (byte) {
                '\r' => self.col = 0,
                '\n' => self.row = @min(self.row + 1, self.rows - 1),
                0x1b => {
                    if (i >= bytes.len) return error.TestUnexpectedResult;
                    const kind = bytes[i];
                    i += 1;
                    if (kind == ']' or kind == 'P' or kind == '_') {
                        while (i < bytes.len and bytes[i] != 0x07 and
                            !(bytes[i] == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\')) i += 1;
                        i += if (i < bytes.len and bytes[i] == 0x07) 1 else 2;
                        continue;
                    }
                    if (kind != '[') continue;
                    var params: [16]u16 = @splat(0);
                    var count: usize = 0;
                    var private = false;
                    while (i < bytes.len) : (i += 1) {
                        const c = bytes[i];
                        switch (c) {
                            '0'...'9' => {
                                if (count == 0) count = 1;
                                if (count <= params.len) params[count - 1] = params[count - 1] *| 10 +| (c - '0');
                            },
                            ';', ':' => count += 1,
                            '?', '>', '<', '=', ' ' => private = true,
                            else => break,
                        }
                    }
                    const final = bytes[i];
                    i += 1;
                    if (private) continue;
                    const n = @max(params[0], 1);
                    switch (final) {
                        'H' => {
                            self.row = @max(params[0], 1) - 1;
                            self.col = @max(params[1], 1) - 1;
                        },
                        'C' => self.col += n,
                        'r' => {
                            self.top = if (params[0] == 0) 0 else params[0] - 1;
                            self.bottom = if (params[1] == 0) self.rows - 1 else params[1] - 1;
                            self.row = 0;
                            self.col = 0;
                        },
                        'S' => self.scroll(@intCast(n)),
                        'T' => self.scroll(-@as(i32, n)),
                        'J' => self.cells = @splat(@splat(' ')),
                        'm' => {},
                        else => return error.TestUnexpectedResult,
                    }
                },
                else => {
                    if (byte < 0x20 or byte >= 0x7f) return error.TestUnexpectedResult;
                    if (self.col >= self.cols) {
                        self.col = 0;
                        self.row = @min(self.row + 1, self.rows - 1);
                    }
                    self.cells[self.row][self.col] = byte;
                    self.col += 1;
                },
            }
        }
    }

    fn scroll(self: *TestTerminal, n: i32) void {
        const height: i32 = @as(i32, self.bottom) - self.top + 1;
        const moved = self.cells;
        var row: i32 = self.top;
        while (row <= self.bottom) : (row += 1) {
            const from = row + n;
            self.cells[@intCast(row)] = if (from >= self.top and from <= self.bottom and @abs(n) < height)
                moved[@intCast(from)]
            else
                @splat(' ');
        }
    }

    fn expectRows(self: *const TestTerminal, rows: []const []const u8) !void {
        for (rows, 0..) |want, row| {
            const got = std.mem.trimEnd(u8, self.cells[row][0..self.cols], " ");
            std.testing.expectEqualStrings(want, got) catch |err| {
                std.debug.print("row {d}\n", .{row});
                return err;
            };
        }
    }
};

fn writeRows(vx: *Vaxis, rows: []const []const u8) void {
    const win = vx.window();
    win.clear();
    for (rows, 0..) |text, row| {
        for (text, 0..) |*byte, col| {
            win.writeCell(@intCast(col), @intCast(row), .{ .char = .{ .grapheme = byte[0..1], .width = 1 } });
        }
    }
}

test "render: closes a link once before unchanged cells" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();

    const link: Hyperlink = .{ .uri = "https://example.com" };
    vx.window().writeCell(0, 0, .{ .char = .{ .grapheme = "a" }, .link = link });
    vx.window().writeCell(7, 1, .{ .char = .{ .grapheme = "b" }, .link = link });
    try vx.render(&writer.writer);
    try std.testing.expectEqual(2, std.mem.count(u8, writer.written(), link.uri));
    try std.testing.expectEqual(2, std.mem.count(u8, writer.written(), ctlseqs.osc8_clear));
}

test "render and prettyPrint: close a link at the end of a row and frame" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    const Draw = enum { alt_screen, primary_screen, pretty_print };
    for (std.enums.values(Draw)) |draw| for ([_]u16{ 0, 1 }) |row| {
        var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
        var writer: std.Io.Writer.Allocating = .init(alloc);
        defer writer.deinit();
        defer vx.deinit(alloc, &writer.writer);
        vx.state.alt_screen = draw == .alt_screen;
        try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 3, .x_pixel = 0, .y_pixel = 0 });
        writer.clearRetainingCapacity();

        const win = vx.window();
        win.fill(.{ .char = .{ .grapheme = "z" } });
        win.writeCell(2, row, .{ .char = .{ .grapheme = "L" }, .link = .{ .uri = "https://example.com" } });
        if (draw == .pretty_print) try vx.prettyPrint(&writer.writer) else try vx.render(&writer.writer);
        const after = std.mem.cutPrefix(
            u8,
            writer.written()[std.mem.findScalar(u8, writer.written(), 'L').?..],
            "L",
        ).?;
        try std.testing.expectStringStartsWith(after, ctlseqs.osc8_clear);
        try std.testing.expectEqual(1, std.mem.count(u8, writer.written(), ctlseqs.osc8_clear));
    };
}

test "render: scrolls rows that moved instead of drawing them again" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 8, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    var term: TestTerminal = .init(8, 8);

    const first = [_][]const u8{ "head", "alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "foot" };
    writeRows(&vx, &first);
    try vx.render(&writer.writer);
    try term.apply(writer.written());
    try term.expectRows(&first);
    writer.clearRetainingCapacity();

    const second = [_][]const u8{ "head", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "foot" };
    writeRows(&vx, &second);
    try vx.render(&writer.writer);
    try term.apply(writer.written());
    try term.expectRows(&second);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b[2;7r\x1b[1S") != null);
    try std.testing.expect(std.mem.find(u8, writer.written(), "delta") == null);
}

test "render: the screen matches after rows move by any amount" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 12, .cols = 10, .x_pixel = 0, .y_pixel = 0 });
    var term: TestTerminal = .init(10, 12);
    try term.apply(writer.written());
    writer.clearRetainingCapacity();

    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var names: [40][10]u8 = undefined;
    var lines: [40][]const u8 = undefined;
    for (&names, &lines, 0..) |*name, *line, n| line.* = try std.mem.print(name, "item {d}", .{n});
    var top: usize = 0;
    var rows: [12][]const u8 = undefined;
    var scrolls: usize = 0;
    for (0..200) |_| {
        const step = random.intRangeAtMost(i32, -5, 5);
        top = @intCast(std.math.clamp(@as(i32, @intCast(top)) + step, 0, @as(i32, lines.len - 10)));
        rows[0] = "header";
        for (rows[1..11], lines[top..][0..10]) |*row, line| row.* = line;
        rows[11] = if (random.boolean()) "footer" else "status";
        if (random.intRangeLessThan(u8, 0, 4) == 0) rows[random.intRangeLessThan(usize, 1, 11)] = "changed";
        writeRows(&vx, &rows);
        try vx.render(&writer.writer);
        if (std.mem.find(u8, writer.written(), "\x1b[r") != null) scrolls += 1;
        try term.apply(writer.written());
        try term.expectRows(&rows);
        writer.clearRetainingCapacity();
    }
    try std.testing.expect(scrolls > 50);
}

test "render: scrolls by more than half the screen, and past restyled rows" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 12, .cols = 10, .x_pixel = 0, .y_pixel = 0 });
    var term: TestTerminal = .init(10, 12);

    var names: [40][10]u8 = undefined;
    var lines: [40][]const u8 = undefined;
    for (&names, &lines, 0..) |*name, *line, n| line.* = try std.mem.print(name, "item {d}", .{n});
    for ([_]usize{ 0, 8, 2, 5 }, [_]bool{ false, false, false, true }) |top, restyle| {
        const rows = lines[top..][0..12];
        writeRows(&vx, rows);
        if (restyle) for (vx.screen.buf) |*cell| {
            cell.style = .{ .reverse = true };
        };
        writer.clearRetainingCapacity();
        try vx.render(&writer.writer);
        try term.apply(writer.written());
        try term.expectRows(rows);
        if (top != 0) try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b[r") != null);
    }
}

test "render: moves no rows outside the alternate screen, or with scaled text" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    try vx.resize(alloc, &writer.writer, .{ .rows = 8, .cols = 8, .x_pixel = 0, .y_pixel = 0 });

    const first = [_][]const u8{ "head", "alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "foot" };
    const second = [_][]const u8{ "head", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "foot" };
    for ([_]bool{ false, true }) |alt_screen| {
        vx.state.alt_screen = alt_screen;
        for ([_][]const []const u8{ &first, &second }) |rows| {
            writeRows(&vx, rows);
            if (alt_screen) vx.window().writeCell(6, 0, .{
                .char = .{ .grapheme = "x", .width = 1 },
                .scale = .{ .scale = 2 },
            });
            writer.clearRetainingCapacity();
            try vx.render(&writer.writer);
            try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b[r") == null);
        }
    }
}

test "render: the screen matches when rows move after a resize" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 8, .cols = 8, .x_pixel = 0, .y_pixel = 0 });

    const before = [_][]const u8{ "head", "alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "foot" };
    writeRows(&vx, &before);
    try vx.render(&writer.writer);
    try vx.resize(alloc, &writer.writer, .{ .rows = 10, .cols = 8, .x_pixel = 0, .y_pixel = 0 });
    var term: TestTerminal = .init(8, 10);
    writer.clearRetainingCapacity();

    const frames = [_][10][]const u8{
        .{ "head", "alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "foot" },
        .{ "head", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "foot" },
        .{ "head", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet", "foot" },
    };
    for (&frames) |*rows| {
        writeRows(&vx, rows);
        try vx.render(&writer.writer);
        try term.apply(writer.written());
        try term.expectRows(rows);
        writer.clearRetainingCapacity();
    }
}

test "render: no output when no changes" {
    const io = std.testing.io;
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(io, std.testing.allocator, &env_map, .{});
    var deinit_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer deinit_writer.deinit();
    defer vx.deinit(std.testing.allocator, &deinit_writer.writer);

    var render_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer render_writer.deinit();
    try vx.render(&render_writer.writer);
    const output = try render_writer.toOwnedSlice();
    defer std.testing.allocator.free(output);
    try std.testing.expectEqual(@as(usize, 0), output.len);
}

test "render: skips unchanged cells after a wide character that crosses the end of a row" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 8, .x_pixel = 0, .y_pixel = 0 });

    const win = vx.window();
    win.writeCell(7, 0, .{ .char = .{ .grapheme = "中", .width = 2 } });
    for (1..8) |col| win.writeCell(@intCast(col), 1, .{ .char = .{ .grapheme = "y" } });
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();

    // The character covers the first cell of the second row, so the row is drawn one column to the left
    win.writeCell(6, 1, .{ .char = .{ .grapheme = "Q" } });
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b[2;6HQ") != null);
}

/// Renders a frame and checks every byte of it
fn expectFrame(vx: *Vaxis, writer: *std.Io.Writer.Allocating, expected: []const u8) !void {
    writer.clearRetainingCapacity();
    try vx.render(&writer.writer);
    try std.testing.expectEqualStrings(expected, writer.written());
}

test "render: exact bytes for styled, wide, linked and refreshed cells with ConPTY" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    vx.enable_workarounds = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 3, .cols = 6, .x_pixel = 0, .y_pixel = 0 });

    const win = vx.window();
    const style: Style = .{ .fg = .{ .index = 1 }, .ul = .{ .rgb = .{ 1, 2, 3 } }, .ul_style = .curly, .bold = true };
    win.writeCell(0, 0, .{ .char = .{ .grapheme = "a" }, .style = style });
    win.writeCell(1, 0, .{ .char = .{ .grapheme = "b" }, .style = style });
    win.writeCell(2, 0, .{ .char = .{ .grapheme = "中", .width = 2 } });
    win.writeCell(4, 0, .{ .char = .{ .grapheme = "é" }, .link = .{ .uri = "https://example.com" } });
    // Crosses the end of the row, so the next row is drawn one column to the left
    win.writeCell(5, 1, .{ .char = .{ .grapheme = "界", .width = 2 } });
    win.writeCell(3, 2, .{ .char = .{ .grapheme = "y" } });
    try expectFrame(&vx, &writer, "\x1b[?25l\x1b[H\x1b[m\x1b[1;1H" ++
        "\x1b[31m\x1b[58:2::1:2:3m\x1b[4:3m\x1b[1mab\x1b[39m\x1b[59m" ++
        "\x1b[24m\x1b[22m中\x1b]8;;https://example.com\x1b\\é\x1b]8;;\x1b\\ \x1b[2;1H     界" ++
        "\x1b[3;1H  y  \x1b[?2026l");
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[3;2H y\x1b[?2026l");

    win.writeCell(5, 2, .{ .char = .{ .grapheme = "Q" }, .style = .{ .reverse = true } });
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[3;2H y\x1b[3;5H\x1b[7mQ\x1b[?2026l");

    vx.queueRefresh();
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[1;1H" ++
        "\x1b[31m\x1b[58:2::1:2:3m\x1b[4:3m\x1b[1mab" ++
        "\x1b[39m\x1b[59m\x1b[24m\x1b[22m中\x1b]8;;https://example.com\x1b\\é\x1b]8;;\x1b\\ " ++
        "\x1b[2;1H     界\x1b[3;1H  y \x1b[7mQ\x1b[?2026l");
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[3;2H y \x1b[7mQ\x1b[?2026l");

    // A refresh keeps the last frame up to date
    win.writeCell(1, 0, .{ .char = .{ .grapheme = "c" }, .style = style });
    vx.queueRefresh();
    try vx.render(&writer.writer);
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[3;2H y \x1b[7mQ\x1b[?2026l");
    win.writeCell(1, 0, .{ .char = .{ .grapheme = "b" }, .style = style });
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[1;2H" ++
        "\x1b[31m\x1b[58:2::1:2:3m\x1b[4:3m\x1b[1mb" ++
        "\x1b[3;2H\x1b[39m\x1b[59m\x1b[24m\x1b[22m y \x1b[7mQ\x1b[?2026l");
}

test "render: exact bytes around placeholders in tmux with NO_COLOR" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    vx.caps.kitty_graphics = true;
    vx.caps.no_color = true;
    vx.tmux = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 6, .x_pixel = 60, .y_pixel = 40 });

    const win = vx.window();
    win.fill(.{ .char = .{ .grapheme = "z" } });
    const img: Image = .init(0x0102_0304, 10, 10);
    try img.draw(win.child(.{ .x_off = 2 }), .{ .size = .{ .rows = 1, .cols = 2 } });
    try expectFrame(&vx, &writer, "\x1b[?25l\x1b[H\x1b[m\x1b[1;1Hzz\x1bPtmux;\x1b" ++
        "\x1b_Ga=p,i=16909060,p=8389122,r=1,c=2,U=1,q=1\x1b\x1b\\\x1b\\\x1b[38:2:2:3:4m" ++
        "\x1b[58:2::128:2:2m\u{10eeee}\u{305}\u{305}\u{30d}\x1b[38:2:2:3:4m" ++
        "\x1b[58:2::128:2:2m\u{10eeee}\u{305}\u{30d}\u{30d}\x1b[39m\x1b[59mzz\x1b[2;1Hzzzzzz" ++
        "\x1b[?2026l");
    try expectFrame(&vx, &writer, "");

    // Unchanged cells on both sides of the image are skipped
    win.writeCell(0, 0, .{ .char = .{ .grapheme = "A" } });
    win.writeCell(5, 0, .{ .char = .{ .grapheme = "B" } });
    try img.draw(win.child(.{ .x_off = 2 }), .{ .size = .{ .rows = 1, .cols = 2 } });
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[1;1HA\x1b[1;6HB\x1b[?2026l");

    // The image is gone
    win.writeCell(2, 0, .{ .char = .{ .grapheme = "C" } });
    win.writeCell(3, 0, .{ .char = .{ .grapheme = "D" } });
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[1;3HCD\x1bPtmux;\x1b" ++
        "\x1b_Ga=d,d=i,i=16909060,p=8389122,q=2\x1b\x1b\\\x1b\\\x1b[?2026l");
}

test "render: exact bytes for a scrolled frame" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 6, .cols = 5, .x_pixel = 0, .y_pixel = 0 });

    writeRows(&vx, &.{ "head", "one", "two", "three", "four", "five" });
    try vx.render(&writer.writer);
    writeRows(&vx, &.{ "head", "two", "three", "four", "five", "six" });
    try expectFrame(&vx, &writer, "\x1b[?2026h\x1b[?25l\x1b[H\x1b[m\x1b[2;6r\x1b[1S\x1b[r\x1b[6;1Hsix\x1b[?2026l");
    try expectFrame(&vx, &writer, "");
}

test "render: a refresh after a row-end wide character writes image cells again" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.state.alt_screen = true;
    vx.caps.kitty_graphics = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 3, .cols = 4, .x_pixel = 40, .y_pixel = 60 });

    // The wide character shifts the rows after it, so the last frame is stored one cell back
    const win = vx.window();
    win.writeCell(3, 0, .{ .char = .{ .grapheme = "中", .width = 2 } });
    const img: Image = .init(0x0102_0304, 10, 10);
    try img.draw(win.child(.{ .x_off = 1, .y_off = 1 }), .{
        .placeholder = true,
        .size = .{ .rows = 1, .cols = 2 },
    });
    // A second refresh has to leave the same last frame as the first, with the same image cells
    var ids: [2][12]u32 = undefined;
    for (&ids) |*frame_ids| {
        vx.queueRefresh();
        try vx.render(&writer.writer);
        for (frame_ids, vx.screen_last.buf) |*id, *cell| id.* = cell.image_id;
    }
    try std.testing.expectEqualSlices(u32, &ids[0], &ids[1]);
}

test "render: sends the mouse shape by name" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);

    vx.setMouseShape(.grabbing);
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b]22;grabbing\x1b\\") != null);
}

fn scaledTextTest(vx: *Vaxis, alloc: std.mem.Allocator, writer: *std.Io.Writer.Allocating, cols: u16, rows: u16) !void {
    vx.caps.scaled_text = true;
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();
}

test "render: scaled text that doesn't fit is drawn plainly" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    try scaledTextTest(&vx, alloc, &writer, 4, 2);

    const win = vx.window();
    // Too wide for the line, and too tall for the screen
    win.writeCell(3, 0, .{ .char = .{ .grapheme = "A", .width = 1 }, .scale = .{ .scale = 2 } });
    win.writeCell(0, 1, .{ .char = .{ .grapheme = "B", .width = 1 }, .scale = .{ .scale = 2 } });
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "]66;") == null);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b[1;4HA") != null);
    try std.testing.expect(std.mem.find(u8, writer.written(), "B") != null);
}

test "render: wide scaled text covers twice its width" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    try scaledTextTest(&vx, alloc, &writer, 5, 2);

    const win = vx.window();
    win.writeCell(0, 0, .{ .char = .{ .grapheme = "中", .width = 2 }, .scale = .{ .scale = 2 } });
    win.writeCell(3, 1, .{ .char = .{ .grapheme = "x", .width = 1 } });
    win.writeCell(4, 1, .{ .char = .{ .grapheme = "y", .width = 1 } });
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b]66;s=2:w=2;中\x1b\\") != null);
    // The fourth column is covered, the fifth is not
    try std.testing.expect(std.mem.find(u8, writer.written(), "x") == null);
    try std.testing.expect(std.mem.find(u8, writer.written(), "y") != null);
}

test "render: scaled text hides the images below it" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    for ([_]bool{ true, false }) |scaled_text| {
        var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
        var writer: std.Io.Writer.Allocating = .init(alloc);
        defer writer.deinit();
        defer vx.deinit(alloc, &writer.writer);
        try scaledTextTest(&vx, alloc, &writer, 4, 2);
        vx.caps.scaled_text = scaled_text;
        vx.caps.kitty_graphics = true;

        const win = vx.window();
        const below: Image = .init(1, 40, 40);
        try win.addImage(below.entry(0, 0, 4, 2));
        win.writeCell(0, 0, .{ .char = .{ .grapheme = "A", .width = 1 }, .scale = .{ .scale = 2 } });
        const over: Image = .init(2, 10, 10);
        try win.addImage(over.entry(1, 1, 1, 1));
        try vx.render(&writer.writer);

        var covered: usize = 0;
        var over_count: usize = 0;
        for (vx.screen_last.placements.items) |placement| {
            if (placement.piece.img_id == 1) covered += @as(usize, placement.piece.rows) * placement.piece.cols;
            if (placement.piece.img_id == 2) over_count += 1;
        }
        try std.testing.expectEqual(@as(usize, if (scaled_text) 4 else 7), covered);
        try std.testing.expectEqual(1, over_count);
    }
}

test "render: cells under unchanged scaled text stay hidden" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    try scaledTextTest(&vx, alloc, &writer, 4, 2);

    const win = vx.window();
    win.writeCell(0, 0, .{ .char = .{ .grapheme = "A", .width = 1 }, .scale = .{ .scale = 2 } });
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();

    win.writeCell(1, 0, .{ .char = .{ .grapheme = "x", .width = 1 } });
    win.writeCell(1, 1, .{ .char = .{ .grapheme = "y", .width = 1 } });
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.findAny(u8, writer.written(), "xy") == null);
}

test "render: replacing scaled text redraws the cells it covered" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    try scaledTextTest(&vx, alloc, &writer, 4, 2);

    const win = vx.window();
    win.writeCell(0, 0, .{ .char = .{ .grapheme = "A", .width = 1 }, .scale = .{ .scale = 2 } });
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();

    win.clear();
    try vx.render(&writer.writer);
    // The second row's covered cells are written again
    try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b[2;1H") != null);
}

test "render: draws a cell again when only its scale changes" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    try scaledTextTest(&vx, alloc, &writer, 4, 2);

    const win = vx.window();
    const scales = [_]Cell.Scale{ .{}, .{ .scale = 2 }, .{} };
    const drawn = [_][]const u8{ "A", "\x1b]66;s=2:w=1;A\x1b\\", "A" };
    for (scales, drawn) |scale, want| {
        writer.clearRetainingCapacity();
        win.writeCell(0, 0, .{ .char = .{ .grapheme = "A", .width = 1 }, .scale = scale });
        try vx.render(&writer.writer);
        try std.testing.expect(std.mem.find(u8, writer.written(), want) != null);
    }

    writer.clearRetainingCapacity();
    try vx.render(&writer.writer);
    try std.testing.expectEqualStrings("", writer.written());
}

test "render: scaled text with horizontal alignment" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    try scaledTextTest(&vx, alloc, &writer, 4, 2);

    vx.window().writeCell(0, 0, .{
        .char = .{ .grapheme = "A", .width = 1 },
        .scale = .{ .denominator = 2, .vertical_alignment = .center, .horizontal_alignment = .center },
    });
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\x1b]66;s=1:w=1:n=1:d=2:v=2:h=2;A\x1b\\") != null);
}

test "render: no output when nothing changed and the cursor is visible" {
    const io = std.testing.io;
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(io, std.testing.allocator, &env_map, .{});
    var deinit_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer deinit_writer.deinit();
    defer vx.deinit(std.testing.allocator, &deinit_writer.writer);

    var setup_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer setup_writer.deinit();
    try vx.enterAltScreen(&setup_writer.writer);
    try vx.resize(
        std.testing.allocator,
        &setup_writer.writer,
        .{ .rows = 3, .cols = 3, .x_pixel = 0, .y_pixel = 0 },
    );

    // First frame: real content, so we expect output.
    const win = vx.window();
    win.clear();
    win.showCursor(0, 0);
    var first_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer first_writer.deinit();
    try vx.render(&first_writer.writer);
    try std.testing.expect(first_writer.written().len > 0);

    // Second frame: identical content, cursor still visible at the same spot.
    var second_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer second_writer.deinit();
    try vx.render(&second_writer.writer);
    const output = second_writer.written();
    if (output.len != 0)
        std.debug.print("idle frame emitted {d} bytes: {s}\n", .{ output.len, output });
    try std.testing.expectEqual(@as(usize, 0), output.len);
}

test "resize: hides the cursor when the frame is left empty" {
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    try vx.enterAltScreen(&writer.writer);
    try vx.resize(std.testing.allocator, &writer.writer, .{ .rows = 3, .cols = 3, .x_pixel = 0, .y_pixel = 0 });
    const win = vx.window();
    win.clear();
    win.hideCursor();
    try vx.render(&writer.writer);

    const output = writer.written();
    const hide = std.mem.findLast(u8, output, ctlseqs.hide_cursor) orelse return error.TestUnexpectedResult;
    if (std.mem.findLast(u8, output, ctlseqs.show_cursor)) |show|
        try std.testing.expect(show < hide);
}

test "resize: an unchanged size writes nothing" {
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    const size: Winsize = .{ .rows = 3, .cols = 3, .x_pixel = 30, .y_pixel = 60 };
    try vx.enterAltScreen(&writer.writer);
    try vx.resize(std.testing.allocator, &writer.writer, size);
    vx.window().writeCell(0, 0, .{ .char = .{ .grapheme = "a" } });
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();

    try vx.resize(std.testing.allocator, &writer.writer, size);
    try std.testing.expectEqualStrings("", writer.written());
    try vx.render(&writer.writer);
    try std.testing.expectEqualStrings("", writer.written());

    // A change in pixel size alone is a resize.
    try vx.resize(std.testing.allocator, &writer.writer, .{ .rows = 3, .cols = 3, .x_pixel = 60, .y_pixel = 120 });
    try std.testing.expect(writer.written().len > 0);
}

test "resize: the screen is cleared inside the next frame" {
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    try vx.enterAltScreen(&writer.writer);
    writer.clearRetainingCapacity();
    try vx.resize(std.testing.allocator, &writer.writer, .{ .rows = 3, .cols = 3, .x_pixel = 0, .y_pixel = 0 });
    const resized = writer.written();
    try std.testing.expectStringStartsWith(resized, ctlseqs.sync_set);
    try std.testing.expect(std.mem.find(u8, resized, ctlseqs.erase_below_cursor) != null);
    try std.testing.expect(std.mem.find(u8, resized, ctlseqs.sync_reset) == null);

    // An empty frame still ends the synchronized update, without starting
    // another.
    writer.clearRetainingCapacity();
    try vx.render(&writer.writer);
    try std.testing.expectStringEndsWith(writer.written(), ctlseqs.sync_reset);
    try std.testing.expect(std.mem.find(u8, writer.written(), ctlseqs.sync_set) == null);

    // A resize that fails partway still leaves the next render to end it.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        vx.resize(failing.allocator(), &writer.writer, .{ .rows = 5, .cols = 5, .x_pixel = 0, .y_pixel = 0 }),
    );
    writer.clearRetainingCapacity();
    try vx.render(&writer.writer);
    try std.testing.expectStringEndsWith(writer.written(), ctlseqs.sync_reset);

    // Without a render, resetState ends it.
    try vx.resize(std.testing.allocator, &writer.writer, .{ .rows = 4, .cols = 3, .x_pixel = 0, .y_pixel = 0 });
    writer.clearRetainingCapacity();
    try vx.resetState(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), ctlseqs.sync_reset) != null);
}

test "loadImage: sends a PNG as it is, sized from its header" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.next_img_id = 0x0100_0101;

    // A 3 by 2 RGBA PNG.
    const png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x03\x00\x00\x00\x02" ++
        "\x08\x06\x00\x00\x00\x9d\x74\x66\x1a\x00\x00\x00\x22\x49\x44\x41\x54\x78\x9c\x63\x60\x60\x64\x62\x66" ++
        "\x61\x65\x63\xe7\xe0\xe4\xe2\x66\xe0\xe1\xe5\xe3\x17\x10\x14\x12\x16\x11\x15\x13\x07\x00\x09\x58\x01" ++
        "\x15\x31\xeb\x63\x99\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    const img = try vx.loadImage(alloc, &writer.writer, .{ .mem = png });
    try std.testing.expectEqual(3, img.width);
    try std.testing.expectEqual(2, img.height);

    const expected = comptime blk: {
        var b64: [base64Encoder.calcSize(png.len)]u8 = undefined;
        _ = base64Encoder.encode(&b64, png);
        const encoded = b64;
        break :blk "\x1b_Gf=100,i=16777473,q=1;" ++ encoded ++ "\x1b\\";
    };
    try std.testing.expectEqualStrings(expected, writer.written());

    try std.testing.expectError(
        error.UnsupportedImageFormat,
        vx.loadImage(alloc, &writer.writer, .{ .mem = "GIF89a" ++ @as([18]u8, @splat(0)) }),
    );
}

test "image ids follow kitty's rules for random ids" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    var starts: [8]u32 = undefined;
    for (&starts) |*start| {
        var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
        defer vx.deinit(alloc, &writer.writer);
        start.* = vx.next_img_id;
        try std.testing.expect(start.* & 0xff00_0000 != 0);
        try std.testing.expect(start.* & 0x00ff_ff00 != 0);
        try std.testing.expect(start.* < ctlseqs.kitty_graphics_feature_query_id);
    }
    try std.testing.expect(std.mem.findNone(u32, &starts, starts[0..1]) != null);

    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    const cases = [_][2]u32{
        .{ 0x0100_0101, 0x0100_0102 },
        .{ 0x01ff_ffff, 0x0200_0100 },
        .{ ctlseqs.kitty_graphics_feature_query_id - 1, 0x0100_0100 },
    };
    for (cases) |case| {
        vx.next_img_id = case[0];
        const img = try vx.transmit(
            alloc,
            &writer.writer,
            .{ .base64 = "AAAA" },
            .{ .format = .rgb, .width = 1, .height = 1 },
        );
        try std.testing.expectEqual(case[0], img.id);
        try std.testing.expectEqual(case[1], vx.next_img_id);
    }
}

test "transmit: sources and options" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.next_img_id = 0x0100_0101;

    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .file = .{ .path = "/tmp/x.png", .size = 10, .offset = 20 } },
        .{ .format = .rgb, .width = 3, .height = 2 },
    );
    try std.testing.expectEqualStrings(
        "\x1b_Gf=24,s=3,v=2,S=10,O=20,i=16777473,t=f,q=1;L3RtcC94LnBuZw==\x1b\\",
        writer.written(),
    );
    writer.clearRetainingCapacity();

    // N=1 goes only to a terminal that advertises the transient hint
    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .transient = true },
    );
    try std.testing.expectEqualStrings("\x1b_Gf=24,s=1,v=1,i=16777474,q=1;AAAA\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    vx.caps.kitty_graphics_features.transient_hint = true;
    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .transient = true },
    );
    try std.testing.expectEqualStrings("\x1b_Gf=24,s=1,v=1,i=16777475,N=1,q=1;AAAA\x1b\\", writer.written());
    writer.clearRetainingCapacity();
    vx.caps.kitty_graphics_features.transient_hint = false;

    const numbered = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .number = 7 },
    );
    try std.testing.expectEqualStrings("\x1b_Gf=24,s=1,v=1,I=7;AAAA\x1b\\", writer.written());
    try std.testing.expectEqual(0, numbered.id);
    try std.testing.expectEqual(7, numbered.number);
    writer.clearRetainingCapacity();

    const long: [6000]u8 = @splat('A');
    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .base64 = &long },
        .{ .format = .rgb, .width = 50, .height = 30, .number = 7 },
    );
    try std.testing.expectStringStartsWith(writer.written(), "\x1b_Gf=24,s=50,v=30,I=7,m=1;");
    try std.testing.expectEqual(1, std.mem.count(u8, writer.written(), "I=7"));
    try std.testing.expectError(
        error.InvalidImageNumber,
        vx.transmit(
            alloc,
            &writer.writer,
            .{ .base64 = "AAAA" },
            .{ .format = .rgb, .width = 1, .height = 1, .number = 0 },
        ),
    );
    writer.clearRetainingCapacity();

    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .temp_file = .{ .path = "/tmp/x.png" } },
        .{ .format = .png, .width = 1, .height = 1, .quiet = .all },
    );
    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .shared_memory = .{ .path = "/tmp/x.png", .offset = 4 } },
        .{ .format = .rgba, .width = 1, .height = 1, .quiet = .none },
    );
    _ = try vx.transmit(alloc, &writer.writer, .{ .base64 = "AAAA" }, .{ .format = .png, .width = 1, .height = 1 });
    try std.testing.expectEqualStrings(
        "\x1b_Gf=100,i=16777476,t=t,q=2;L3RtcC94LnBuZw==\x1b\\" ++
            "\x1b_Gf=32,s=1,v=1,O=4,i=16777477,t=s,q=0;L3RtcC94LnBuZw==\x1b\\" ++
            "\x1b_Gf=100,i=16777478,q=1;AAAA\x1b\\",
        writer.written(),
    );
    writer.clearRetainingCapacity();

    try std.testing.expectError(
        error.CompressionNeedsBytes,
        vx.transmit(
            alloc,
            &writer.writer,
            .{ .file = .{ .path = "/tmp/x" } },
            .{ .format = .rgb, .width = 1, .height = 1, .compress = true },
        ),
    );
    try std.testing.expectError(
        error.InvalidImageSize,
        vx.transmit(alloc, &writer.writer, .{ .bytes = "abc" }, .{ .format = .rgba, .width = 1, .height = 1 }),
    );
    try std.testing.expectError(
        error.CompressionNeedsBytes,
        vx.transmit(
            alloc,
            &writer.writer,
            .{ .base64 = "AAAA" },
            .{ .format = .rgb, .width = 1, .height = 1, .compress = true },
        ),
    );

    const pixels: [64 * 64 * 4]u8 = @splat(0x7f);
    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .bytes = &pixels },
        .{ .format = .rgba, .width = 64, .height = 64, .compress = true },
    );
    try expectCompressed(alloc, writer.written(), "f=32,s=64,v=64,o=z,i=16777479,q=1", &pixels);
    writer.clearRetainingCapacity();

    const png = "\x89PNG\r\n\x1a\n" ++ "not really a png";
    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .bytes = png },
        .{ .format = .png, .width = 1, .height = 1, .compress = true },
    );
    try expectCompressed(
        alloc,
        writer.written(),
        std.fmt.comptimePrint("f=100,S={d},o=z,i=16777480,q=1", .{png.len}),
        png,
    );
}

/// Checks that `written` is one transmit command with `keys`, whose payload
/// decompresses to `want`
fn expectCompressed(alloc: std.mem.Allocator, written: []const u8, keys: []const u8, want: []const u8) !void {
    const header_end = std.mem.findScalar(u8, written, ';').?;
    try std.testing.expectEqualStrings(keys, written[3..header_end]);
    try std.testing.expectStringEndsWith(written, "\x1b\\");
    const encoded = written[header_end + 1 .. written.len - 2];
    const compressed = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
    defer alloc.free(compressed);
    try std.base64.standard.Decoder.decode(compressed, encoded);
    var input: std.Io.Reader = .fixed(compressed);
    var history: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress: std.compress.flate.Decompress = .init(&input, .zlib, &history);
    const got = try decompress.reader.allocRemaining(alloc, .unlimited);
    defer alloc.free(got);
    try std.testing.expectEqualSlices(u8, want, got);
}

test "reserveImageId: transmit sends a reserved id" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.next_img_id = 0x0100_0101;

    const first = try vx.reserveImageId(alloc);
    const second = try vx.reserveImageId(alloc);
    try std.testing.expectEqual(0x0100_0101, first);
    try std.testing.expectEqual(0x0100_0102, second);
    try std.testing.expectEqualStrings("", writer.written());

    const img = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .id = first },
    );
    try std.testing.expectEqual(first, img.id);
    try std.testing.expectEqualStrings("\x1b_Gf=24,s=1,v=1,i=16777473,q=1;AAAA\x1b\\", writer.written());

    // Transmitting without an id doesn't hand out a reserved one
    const next = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1 },
    );
    try std.testing.expectEqual(0x0100_0103, next.id);

    try std.testing.expectError(
        error.InvalidImageId,
        vx.transmit(
            alloc,
            &writer.writer,
            .{ .base64 = "AAAA" },
            .{ .format = .rgb, .width = 1, .height = 1, .id = 0 },
        ),
    );
    try std.testing.expectError(
        error.InvalidImageId,
        vx.transmit(
            alloc,
            &writer.writer,
            .{ .base64 = "AAAA" },
            .{ .format = .rgb, .width = 1, .height = 1, .id = ctlseqs.kitty_graphics_feature_query_id },
        ),
    );
    try std.testing.expectError(
        error.InvalidImageId,
        vx.transmit(
            alloc,
            &writer.writer,
            .{ .base64 = "AAAA" },
            .{ .format = .rgb, .width = 1, .height = 1, .id = first, .number = 7 },
        ),
    );
}

test "transmitPreEncodedImage: a payload of exactly one chunk ends the transfer" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.next_img_id = 0x0100_0101;

    const payload: [4096]u8 = @splat('A');
    _ = try vx.transmitPreEncodedImage(&writer.writer, &payload, 32, 24, .rgba);
    try std.testing.expectEqualStrings("\x1b_Gf=32,s=32,v=24,i=16777473,q=1;" ++ payload ++ "\x1b\\", writer.written());
}

test "image commands: transmit, place and free" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.next_img_id = 0x0100_0101;

    _ = try vx.transmitLocalImagePath(alloc, &writer.writer, "/tmp/x.png", 3, 2, .file, .rgb);
    _ = try vx.transmitLocalImagePath(alloc, &writer.writer, "/tmp/x.png", 3, 2, .temp_file, .rgba);
    _ = try vx.transmitLocalImagePath(alloc, &writer.writer, "/tmp/x.png", 3, 2, .shared_mem, .png);
    try std.testing.expectEqualStrings(
        "\x1b_Gf=24,s=3,v=2,i=16777473,t=f,q=1;L3RtcC94LnBuZw==\x1b\\" ++
            "\x1b_Gf=32,s=3,v=2,i=16777474,t=t,q=1;L3RtcC94LnBuZw==\x1b\\" ++
            "\x1b_Gf=100,i=16777475,t=s,q=1;L3RtcC94LnBuZw==\x1b\\",
        writer.written(),
    );
    writer.clearRetainingCapacity();

    const payload: [5000]u8 = @splat('A');
    _ = try vx.transmitPreEncodedImage(&writer.writer, &payload, 1, 1, .rgba);
    try std.testing.expectEqualStrings(
        "\x1b_Gf=32,s=1,v=1,i=16777476,q=1,m=1;" ++ payload[0..4096] ++ "\x1b\\" ++
            "\x1b_Gq=1,m=0;" ++ payload[4096..] ++ "\x1b\\",
        writer.written(),
    );
    writer.clearRetainingCapacity();

    vx.freeImage(&writer.writer, 9);
    try std.testing.expectEqualStrings("\x1b_Ga=d,d=I,i=9,q=1\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    writer.clearRetainingCapacity();
    try Image.init(5, 100, 100).draw(vx.window().child(.{ .x_off = 1 }), .{
        .pixel_offset = .{ .x = 1, .y = 2 },
        .clip_region = .{ .x = 3, .y = 4, .width = 5, .height = 6 },
        .size = .{ .rows = 1, .cols = 2 },
        .z_index = -1,
    });
    const keys = "X=1,Y=2,x=3,y=4,w=5,h=6,r=1,c=2,z=-1,C=1,q=";

    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=5,p=1," ++ keys ++ "1"});

    try vx.prettyPrint(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=5," ++ keys ++ "2"});
}

test "render: an image waiting for its id is not placed" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    var img: Image = .{ .id = 0, .number = 7, .width = 1, .height = 1 };
    try img.draw(vx.window(), .{});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{});

    _ = img.resolve(.{ .image_id = 9, .image_number = 7 });
    try img.draw(vx.window(), .{});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=9,p=1,C=1,q=1"});
}

test "render: draws images with Unicode placeholders" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    writer.clearRetainingCapacity();
    const img: Image = .init(0x0102_0304, 10, 10);
    const opts: Image.DrawOptions = .{ .placeholder = true, .size = .{ .rows = 2, .cols = 2 } };
    try img.draw(vx.window(), opts);
    try vx.render(&writer.writer);
    const out = try alloc.dupe(u8, writer.written());
    defer alloc.free(out);
    try expectGraphics(&writer, &.{"a=p,i=16909060,p=8389634,r=2,c=2,U=1,q=1"});
    try std.testing.expect(std.mem.find(u8, out, "\x1b[38:2:2:3:4m") != null);
    try std.testing.expect(std.mem.find(u8, out, "\x1b[58:2::128:4:2m") != null);
    for ([_][]const u8{
        "\u{10EEEE}\u{0305}\u{0305}\u{030D}\u{10EEEE}\u{0305}\u{030D}\u{030D}",
        "\u{10EEEE}\u{030D}\u{0305}\u{030D}\u{10EEEE}\u{030D}\u{030D}\u{030D}",
    }) |row| try std.testing.expect(std.mem.find(u8, out, row) != null);

    // Nothing changed, so nothing is sent
    try img.draw(vx.window(), opts);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{});

    // A window that hides the first column shows the second one there
    vx.window().clear();
    try img.draw(vx.window().child(.{ .x_off = -1 }), opts);
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\u{10EEEE}\u{0305}\u{030D}\u{030D}") != null);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\u{10EEEE}\u{0305}\u{0305}\u{030D}") == null);
    writer.clearRetainingCapacity();

    // The next render deletes virtual placements, not the resize
    try vx.resize(alloc, &writer.writer, .{ .rows = 3, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    try expectGraphics(&writer, &.{});
}

test "render: sends each virtual placement once a frame" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 4, .cols = 30, .x_pixel = 0, .y_pixel = 0 });
    writer.clearRetainingCapacity();
    const win = vx.window();
    for (0..20) |i| {
        const img: Image = .init(0x0100_0100 + @as(u32, @intCast(i)), 10, 10);
        try img.draw(
            win.child(.{ .x_off = @intCast(i), .y_off = 0 }),
            .{ .placeholder = true, .size = .{ .rows = 1, .cols = 1 } },
        );
    }
    const big: Image = .init(0x0200_0100, 10, 10);
    try big.draw(win.child(.{ .y_off = 1 }), .{ .placeholder = true, .size = .{ .rows = 3, .cols = 3 } });
    try vx.render(&writer.writer);
    const sent = std.mem.count(u8, writer.written(), "U=1");
    writer.clearRetainingCapacity();
    try std.testing.expectEqual(21, sent);
}

test "render: deletes a virtual placement once no cell shows it" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.state.alt_screen = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 4, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    writer.clearRetainingCapacity();
    const win = vx.window();
    const img: Image = .init(5, 10, 10);
    const small: Image.DrawOptions = .{ .placeholder = true, .size = .{ .rows = 1, .cols = 1 } };
    const wide: Image.DrawOptions = .{ .placeholder = true, .size = .{ .rows = 1, .cols = 2 } };
    try img.draw(win, small);
    try img.draw(win.child(.{ .x_off = 4 }), small);
    try img.draw(win.child(.{ .y_off = 1 }), wide);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=p,i=5,p=8389121,r=1,c=1,U=1,q=1", "a=p,i=5,p=8389122,r=1,c=2,U=1,q=2" });

    // Another cell still shows the small size
    win.clear();
    try img.draw(win.child(.{ .x_off = 4 }), small);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=d,d=i,i=5,p=8389122,q=2"});

    // Moving the image keeps its placement
    win.clear();
    try img.draw(win.child(.{ .x_off = 8 }), small);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=5,p=8389121,r=1,c=1,U=1,q=1"});

    win.clear();
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=d,d=i,i=5,p=8389121,q=2"});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{});

    for (0..100) |i| {
        const icon: Image = .init(@intCast(10 + i), 10, 10);
        try icon.draw(win.child(.{ .x_off = @intCast(i) }), small);
    }
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();
    win.clear();
    try vx.render(&writer.writer);
    try std.testing.expectEqual(100, std.mem.count(u8, writer.written(), "a=d,d=i"));
    writer.clearRetainingCapacity();

    // A resize deletes only the placements the next frame doesn't show
    try img.draw(win, small);
    try img.draw(win.child(.{ .y_off = 1 }), wide);
    try vx.render(&writer.writer);
    try vx.resize(alloc, &writer.writer, .{ .rows = 5, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    try vx.resize(alloc, &writer.writer, .{ .rows = 6, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    writer.clearRetainingCapacity();
    try img.draw(vx.window(), small);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=p,i=5,p=8389121,r=1,c=1,U=1,q=1", "a=d,d=i,i=5,p=8389122,q=2" });

    // Wide and scaled text cover the cell to their right
    vx.caps.scaled_text = true;
    for ([_]Cell{
        .{ .char = .{ .grapheme = "一", .width = 2 } },
        .{ .char = .{ .grapheme = "x", .width = 1 }, .scale = .{ .scale = 2 } },
    }) |cover| {
        vx.window().clear();
        try img.draw(vx.window().child(.{ .x_off = 1 }), small);
        try vx.render(&writer.writer);
        writer.clearRetainingCapacity();
        vx.window().writeCell(0, 0, cover);
        try vx.render(&writer.writer);
        try expectGraphics(&writer, &.{"a=d,d=i,i=5,p=8389121,q=2"});
        vx.window().writeCell(0, 0, .{});
        try img.draw(vx.window().child(.{ .x_off = 1 }), small);
        try vx.render(&writer.writer);
        try expectGraphics(&writer, &.{"a=p,i=5,p=8389121,r=1,c=1,U=1,q=1"});
    }

    try vx.exitAltScreen(&writer.writer);
    try expectGraphics(&writer, &.{"a=d,d=i,i=5,p=8389121,q=2"});

    // On the primary screen, scrollback can still show the placement
    vx.window().clear();
    try img.draw(vx.window(), small);
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();
    vx.window().clear();
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{});
}

test "render: a placeholder keeps the background of its cell" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 1, .cols = 1, .x_pixel = 0, .y_pixel = 0 });
    vx.window().fill(.{ .style = .{ .bg = .{ .index = 4 } } });
    const img: Image = .init(5, 10, 10);
    try img.draw(vx.window(), .{ .placeholder = true, .size = .{ .rows = 1, .cols = 1 } });
    try vx.render(&writer.writer);
    const at = std.mem.find(u8, writer.written(), "\u{10EEEE}").?;
    try std.testing.expect(std.mem.find(u8, writer.written()[0..at], "\x1b[44m") != null);
}

test "render: placeholder colors survive NO_COLOR" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.caps.no_color = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 1, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    writer.clearRetainingCapacity();
    const win = vx.window();
    const img: Image = .init(0x0102_0304, 10, 10);
    try img.draw(win, .{ .placeholder = true, .size = .{ .rows = 1, .cols = 1 } });
    win.writeCell(1, 0, .{ .char = .{ .grapheme = "x", .width = 1 }, .style = .{ .fg = .{ .index = 1 } } });
    try vx.render(&writer.writer);
    const out = writer.written();
    const x = std.mem.findScalar(u8, out, 'x').?;
    try std.testing.expect(std.mem.find(u8, out[0..x], "\x1b[38:2:2:3:4m") != null);
    try std.testing.expect(std.mem.find(u8, out[0..x], "\x1b[58:2::128:2:1m") != null);
    // The next cell gets no color: the placeholder's colors are reset
    try std.testing.expect(std.mem.find(u8, out[0..x], ctlseqs.fg_reset) != null);
    try std.testing.expect(std.mem.find(u8, out[0..x], ctlseqs.ul_reset) != null);
    try std.testing.expect(std.mem.find(u8, out[x..], "\x1b[3") == null);
}

test "render: a placeholder replaces a placed image" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    writer.clearRetainingCapacity();
    const img: Image = .init(0x0102_0304, 10, 10);
    try img.draw(vx.window(), .{ .size = .{ .rows = 1, .cols = 1 } });
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=16909060,p=1,r=1,c=1,C=1,q=1"});

    try img.draw(vx.window(), .{ .placeholder = true, .size = .{ .rows = 1, .cols = 1 } });
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=p,i=16909060,p=8389121,r=1,c=1,U=1,q=1", "a=d,d=i,i=16909060,p=1,q=2" });
}

/// The entry of a one-cell image
fn testImage(id: u32, col: i32, row: i32) ImageList.Entry {
    return .{ .img_id = id, .col = col, .row = row, .sizing = .natural };
}

test "render: places images incrementally" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    try expectGraphics(&writer, &.{});

    const win = vx.window();
    try win.addImage(testImage(5, 1, 0));
    try win.addImage(testImage(5, 2, 1));
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=p,i=5,p=1,C=1,q=1", "a=p,i=5,p=2,C=1,q=2" });

    win.writeCell(0, 0, .{ .char = .{ .grapheme = "x", .width = 1 } });
    win.writeCell(1, 0, .{ .style = .{ .bold = true } });
    try win.addImage(testImage(5, 1, 0));
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{});

    var raised = testImage(5, 1, 0);
    raised.z_index = 1;
    try win.addImage(raised);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=5,p=1,z=1,C=1,q=1"});

    // A moved image keeps its placement
    win.writeCell(1, 0, .{});
    try win.addImage(testImage(5, 3, 0));
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=5,p=1,C=1,q=1"});

    win.writeCell(2, 1, .{});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=d,d=i,i=5,p=2,q=2"});

    vx.queueRefresh();
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=5,p=1,C=1,q=1"});

    try vx.enterAltScreen(&writer.writer);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=5,p=1,C=1,q=1"});

    try vx.resize(alloc, &writer.writer, .{ .rows = 3, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    try expectGraphics(&writer, &.{"a=d,d=i,i=5,p=1,q=2"});
}

test "render: moves the cursor to each image" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    try vx.resize(alloc, &writer.writer, .{ .rows = 4, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(&writer.writer);

    for ([_]bool{ false, true }) |alt_screen| {
        vx.state.alt_screen = alt_screen;
        vx.window().clear();
        try vx.render(&writer.writer);
        writer.clearRetainingCapacity();
        try vx.window().addImage(testImage(5, 2, 3));
        try vx.window().addImage(testImage(6, 0, 1));
        try vx.render(&writer.writer);
        const want: [2][]const u8 = if (alt_screen)
            .{ "\x1b[4;3H\x1b_Ga=p,i=5", "\x1b[2;1H\x1b_Ga=p,i=6" }
        else
            .{ "\r\n\n\n\x1b[2C\x1b_Ga=p,i=5", "\r\x1bM\x1bM\x1b_Ga=p,i=6" };
        for (want) |text| try std.testing.expect(std.mem.find(u8, writer.written(), text) != null);
    }
}

test "render: draws an image again only when it changes" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 3, .cols = 4, .x_pixel = 40, .y_pixel = 60 });
    const win = vx.window();
    const picture: Image = .init(5, 40, 60);
    try picture.draw(win, .{ .scale = .fill });
    try win.addImage(testImage(6, 1, 1));
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=p,i=5,p=1,r=3,c=4,C=1,q=1", "a=p,i=6,p=2,z=1,C=1,q=1" });

    vx.invalidateImage(6);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=6,p=2,z=1,C=1,q=1"});

    // Text in the middle row splits the picture and hides the icon
    for (0..4) |col| win.writeCell(@intCast(col), 1, .{ .char = .{ .grapheme = "x" } });
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{
        "a=p,i=5,p=1,w=40,h=20,r=1,c=4,C=1,q=1",
        "a=p,i=5,p=3,y=40,w=40,h=20,r=1,c=4,C=1,q=2",
        "a=d,d=i,i=6,p=2,q=2",
    });

    try picture.draw(win, .{ .scale = .fill });
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=p,i=5,p=1,r=3,c=4,C=1,q=1", "a=d,d=i,i=5,p=3,q=2" });
}

test "addFrame, animate and composeFrames: send animation commands" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    const img: Image = .init(5, 4, 4);
    const pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    try vx.addFrame(alloc, &writer.writer, img, .{ .bytes = &pixels }, .{ .format = .rgba, .width = 2, .height = 1 });
    try std.testing.expectEqualStrings("\x1b_Ga=f,f=32,s=2,v=1,i=5,q=1;AQIDBAUGBwg=\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    try vx.addFrame(alloc, &writer.writer, img, .{ .bytes = &pixels }, .{
        .format = .rgba,
        .width = 2,
        .height = 1,
        .x = 1,
        .y = 2,
        .base_frame = 1,
        .frame = 3,
        .overwrite = true,
        .background = 0xff0000ff,
        .gap = -1,
    });
    try std.testing.expectEqualStrings(
        "\x1b_Ga=f,f=32,s=2,v=1,i=5,x=1,y=2,c=1,r=3,X=1,Y=4278190335,z=-1,q=1;AQIDBAUGBwg=\x1b\\",
        writer.written(),
    );
    writer.clearRetainingCapacity();

    try std.testing.expectError(
        error.InvalidImageSize,
        vx.addFrame(alloc, &writer.writer, img, .{ .bytes = &pixels }, .{ .format = .rgba, .width = 2, .height = 2 }),
    );
    const unresolved: Image = .{ .id = 0, .number = 3, .width = 4, .height = 4 };
    try std.testing.expectError(
        error.NoImageId,
        vx.addFrame(
            alloc,
            &writer.writer,
            unresolved,
            .{ .bytes = &pixels },
            .{ .format = .rgba, .width = 2, .height = 1 },
        ),
    );
    try std.testing.expectError(error.NoImageId, vx.animate(&writer.writer, unresolved, .{ .state = .loop }, .{}));
    try std.testing.expectError(
        error.NoImageId,
        vx.composeFrames(&writer.writer, unresolved, .{ .source_frame = 1, .dest_frame = 2 }, .{}),
    );
    try std.testing.expectEqualStrings("", writer.written());

    try vx.animate(
        &writer.writer,
        img,
        .{ .state = .loop, .loops = 2, .current_frame = 1, .frame = 3, .gap = 40 },
        .{},
    );
    try std.testing.expectEqualStrings("\x1b_Ga=a,i=5,s=3,v=2,c=1,r=3,z=40,q=1\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    try vx.animate(&writer.writer, img, .{ .state = .wait }, .{});
    try std.testing.expectEqualStrings("\x1b_Ga=a,i=5,s=2,q=1\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    try vx.composeFrames(
        &writer.writer,
        img,
        .{ .source_frame = 1, .dest_frame = 2, .dest_x = 3, .width = 2, .height = 2, .overwrite = true },
        .{},
    );
    try std.testing.expectEqualStrings("\x1b_Ga=c,i=5,r=1,c=2,x=3,w=2,h=2,C=1,q=1\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    vx.caps.kitty_graphics = false;
    try std.testing.expectError(error.NoGraphicsCapability, vx.animate(&writer.writer, img, .{ .state = .stop }, .{}));
}

test "placeRelative: places an image relative to another placement" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);

    const img: Image = .init(5, 10, 10);
    try vx.placeRelative(&writer.writer, img, .{ .parent = .{ .image_id = 7, .placement_id = 8 } });
    try std.testing.expectEqualStrings("\x1b_Ga=p,i=5,P=7,Q=8,q=1\x1b\\", writer.written());
    writer.clearRetainingCapacity();

    try vx.placeRelative(&writer.writer, img, .{
        .parent = .{ .image_id = 7, .placement_id = Image.placeholderId(2, 3) },
        .placement_id = 9,
        .col_offset = -1,
        .row_offset = 2,
        .size = .{ .rows = 1, .cols = 1 },
        .z_index = 4,
    });
    try std.testing.expectEqualStrings(
        "\x1b_Ga=p,i=5,p=9,r=1,c=1,z=4,P=7,Q=8389635,H=-1,V=2,q=1\x1b\\",
        writer.written(),
    );
    writer.clearRetainingCapacity();

    try vx.placeRelative(
        &writer.writer,
        .{ .id = 0, .number = 3, .width = 1, .height = 1 },
        .{ .parent = .{ .image_id = 7 } },
    );
    try std.testing.expectEqualStrings("", writer.written());
}

test "deleteImages: sends cells 1-based" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);

    const Case = struct { target: DeleteTarget, keys: []const u8 };
    const cases = [_]Case{
        .{ .target = .visible, .keys = "a" },
        .{ .target = .{ .image = .{ .id = 5 } }, .keys = "i,i=5" },
        .{ .target = .{ .image = .{ .id = 5, .placement_id = 6 } }, .keys = "i,i=5,p=6" },
        .{ .target = .{ .number = .{ .number = 7 } }, .keys = "n,I=7" },
        .{ .target = .cursor, .keys = "c" },
        .{ .target = .{ .frames = 5 }, .keys = "f,i=5" },
        .{ .target = .{ .cell = .{ .col = 0, .row = 1 } }, .keys = "p,x=1,y=2" },
        .{ .target = .{ .cell_z = .{ .col = 0, .row = 1, .z = -3 } }, .keys = "q,x=1,y=2,z=-3" },
        .{ .target = .{ .id_range = .{ .first = 2, .last = 9 } }, .keys = "r,x=2,y=9" },
        .{ .target = .{ .column = 3 }, .keys = "x,x=4" },
        .{ .target = .{ .row = 4 }, .keys = "y,y=5" },
        .{ .target = .{ .z_index = -6 }, .keys = "z,z=-6" },
        .{ .target = .{ .cell = .{ .col = 65535, .row = 65535 } }, .keys = "p,x=65536,y=65536" },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |free| {
            try vx.deleteImages(&writer.writer, case.target, .{ .free = free });
            var want: std.ArrayList(u8) = .empty;
            defer want.deinit(alloc);
            if (case.target == .visible and !free)
                try want.appendSlice(alloc, "a=d,q=1")
            else {
                const selector = if (free) std.ascii.toUpper(case.keys[0]) else case.keys[0];
                try want.print(alloc, "a=d,d={c}{s},q=1", .{ selector, case.keys[1..] });
            }
            try expectGraphics(&writer, &.{want.items});
        }
    }
}

test "deleteImages: the next render places the deleted images again" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    const win = vx.window();
    try win.addImage(testImage(5, 1, 0));
    try win.addImage(testImage(6, 2, 1));
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();

    try vx.deleteImages(&writer.writer, .{ .image = .{ .id = 5 } }, .{});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=d,d=i,i=5,q=1", "a=p,i=5,p=1,C=1,q=1" });

    try vx.deleteImages(&writer.writer, .{ .row = 1 }, .{});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=d,d=y,y=2,q=1", "a=p,i=5,p=1,C=1,q=1", "a=p,i=6,p=2,C=1,q=1" });

    try vx.deleteImages(&writer.writer, .{ .row = 0 }, .{});
    win.writeCell(2, 1, .{});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=d,d=y,y=1,q=1", "a=p,i=5,p=1,C=1,q=1", "a=d,d=i,i=6,p=2,q=2" });

    try vx.deleteImages(&writer.writer, .{ .frames = 5 }, .{});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=d,d=f,i=5,q=1"});

    try vx.deleteImages(&writer.writer, .{ .frames = 5 }, .{ .free = true });
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=d,d=F,i=5,q=1", "a=p,i=5,p=1,C=1,q=1" });

    vx.freeImage(&writer.writer, 5);
    win.writeCell(1, 0, .{});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{ "a=d,d=I,i=5,q=1", "a=d,d=i,i=5,p=1,q=2" });
}

test "render: one placement per image and frame reports errors" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    const win = vx.window();
    try win.addImage(testImage(5, 0, 0));
    try win.addImage(testImage(6, 1, 0));
    try win.addImage(testImage(5, 2, 0));
    for (0..2) |_| {
        vx.queueRefresh();
        try vx.render(&writer.writer);
        try expectGraphics(&writer, &.{ "a=p,i=5,p=1,C=1,q=1", "a=p,i=6,p=2,C=1,q=1", "a=p,i=5,p=3,C=1,q=2" });
    }
}

test "transmit: sending an image again places its cells again" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    const win = vx.window();
    try win.addImage(testImage(5, 0, 0));
    try win.addImage(testImage(6, 1, 0));
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();

    _ = try vx.transmit(
        alloc,
        &writer.writer,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .id = 5 },
    );
    writer.clearRetainingCapacity();
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=5,p=1,C=1,q=1"});

    vx.invalidateImage(6);
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=6,p=2,C=1,q=1"});
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{});

    const img: Image = .init(0x0102_0304, 10, 10);
    try img.draw(win.child(.{ .x_off = 2 }), .{ .placeholder = true, .size = .{ .rows = 2, .cols = 2 } });
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();
    vx.invalidateImage(img.id);
    try vx.render(&writer.writer);
    try std.testing.expectEqual(4, std.mem.count(u8, writer.written(), "\u{10EEEE}"));
    try expectGraphics(&writer, &.{"a=p,i=16909060,p=8389634,r=2,c=2,U=1,q=1"});
}

test "missingImages: lists tracked images on screen until they are sent" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    const shown = try vx.reserveImageId(alloc);
    const early = try vx.reserveImageId(alloc);
    const hidden = try vx.reserveImageId(alloc);
    const untracked = 5;
    const win = vx.window();
    for ([_]u32{ shown, early, untracked, shown }, 0..) |id, col| {
        try win.addImage(testImage(id, @intCast(col), 0));
    }

    const opts: TransmitOptions = .{ .format = .rgb, .width = 1, .height = 1 };
    var early_opts = opts;
    early_opts.id = early;
    _ = try vx.transmit(alloc, &writer.writer, .{ .base64 = "AAAA" }, early_opts);
    try std.testing.expectEqualSlices(u32, &.{shown}, vx.missingImages());
    try std.testing.expectEqualSlices(u32, &.{shown}, vx.missingImages());
    vx.caps.kitty_graphics = false;
    try std.testing.expectEqualSlices(u32, &.{}, vx.missingImages());
    vx.caps.kitty_graphics = true;

    for (vx.missingImages()) |id| {
        var send = opts;
        send.id = id;
        _ = try vx.transmit(alloc, &writer.writer, .{ .base64 = "AAAA" }, send);
    }
    try std.testing.expectEqualSlices(u32, &.{}, vx.missingImages());
    try std.testing.expect(vx.hasImage(shown));
    try std.testing.expect(!vx.hasImage(hidden));
    try std.testing.expect(!vx.hasImage(untracked));

    // Deleting placements keeps the image data
    try vx.deleteImages(&writer.writer, .{ .image = .{ .id = shown } }, .{});
    try vx.deleteImages(&writer.writer, .{ .image = .{ .id = shown, .placement_id = 1 } }, .{ .free = true });
    try std.testing.expect(vx.hasImage(shown));
    vx.freeImage(&writer.writer, shown);
    try std.testing.expectEqualSlices(u32, &.{shown}, vx.missingImages());

    try vx.deleteImages(&writer.writer, .{ .id_range = .{ .first = early, .last = early } }, .{ .free = true });
    try std.testing.expectEqualSlices(u32, &.{ shown, early }, vx.missingImages());

    vx.releaseImageId(shown);
    try std.testing.expectEqualSlices(u32, &.{early}, vx.missingImages());
}

test "handleGraphicsReply: an evicted image is sent and placed again" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.next_img_id = 0x0100_0101;

    try vx.resize(alloc, &writer.writer, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    const id = try vx.reserveImageId(alloc);
    const opts: TransmitOptions = .{ .format = .rgb, .width = 1, .height = 1, .id = id, .batch = true };
    try vx.window().addImage(testImage(id, 0, 0));
    _ = try vx.transmit(alloc, &writer.writer, .{ .base64 = "AAAA" }, opts);
    try vx.render(&writer.writer);
    writer.clearRetainingCapacity();

    try std.testing.expect(vx.handleGraphicsReply(.{ .image_id = id, .err = .not_found }));
    try std.testing.expectEqualSlices(u32, &.{id}, vx.missingImages());
    _ = try vx.transmit(alloc, &writer.writer, .{ .base64 = "AAAA" }, opts);
    writer.clearRetainingCapacity();
    try vx.render(&writer.writer);
    try expectGraphics(&writer, &.{"a=p,i=16777473,p=1,C=1,q=1"});
}

test "releaseImageId: the next render frees the image" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const tty = &out.writer;
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var open = true;
    defer if (open) vx.deinit(alloc, tty);
    vx.caps.kitty_graphics = true;
    try vx.resize(alloc, tty, .{ .rows = 1, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(tty);

    const opts: TransmitOptions = .{ .format = .rgb, .width = 1, .height = 1 };
    var ids: [5]u32 = undefined;
    for (&ids) |*id| id.* = try vx.reserveImageId(alloc);
    const sent, const evicted, const freed, const unsent, const last = ids;
    for ([_]u32{ sent, evicted, freed, last }) |id| {
        var with_id = opts;
        with_id.id = id;
        _ = try vx.transmit(alloc, tty, .{ .bytes = &.{ 1, 2, 3 } }, with_id);
    }
    vx.markImagesMissing();
    vx.freeImage(tty, freed);
    out.clearRetainingCapacity();
    for ([_]u32{ sent, evicted, freed, unsent }) |id| vx.releaseImageId(id);
    try std.testing.expectEqualStrings("", out.written());
    try vx.screen.addImage(.{ .img_id = sent, .col = 0 });
    try std.testing.expectEqual(0, vx.missingImages().len);
    vx.screen.clear();

    try vx.render(tty);
    try std.testing.expectStringStartsWith(out.written(), ctlseqs.sync_set);
    for (ids, [_]usize{ 1, 1, 0, 0, 0 }) |id, count| {
        const command = try alloc.print("a=d,d=I,i={d},", .{id});
        defer alloc.free(command);
        try std.testing.expectEqual(count, std.mem.count(u8, out.written(), command));
    }
    out.clearRetainingCapacity();
    try vx.render(tty);
    try std.testing.expectEqualStrings("", out.written());

    vx.releaseImageId(last);
    open = false;
    vx.deinit(alloc, tty);
    try std.testing.expect(std.mem.find(u8, out.written(), "a=d,d=I") != null);
}

test "batch: images change inside the next render's synchronized update" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: FlushCounter = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.interface);
    vx.caps.kitty_graphics = true;
    vx.next_img_id = 0x0100_0101;
    vx.state.alt_screen = true;
    try vx.resize(alloc, &writer.interface, .{ .rows = 2, .cols = 4, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(&writer.interface);
    writer.clear();

    try vx.deleteImages(&writer.interface, .{ .image = .{ .id = 5 } }, .{ .free = true, .batch = true });
    _ = try vx.transmit(
        alloc,
        &writer.interface,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .batch = true },
    );
    try std.testing.expectEqual(0, writer.flushes);
    try std.testing.expectEqualStrings(
        ctlseqs.sync_set ++ "\x1b_Ga=d,d=I,i=5,q=1\x1b\\" ++ "\x1b_Gf=24,s=1,v=1,i=16777473,q=1;AAAA\x1b\\",
        writer.written(),
    );
    writer.clear();

    const img: Image = .init(5, 1, 1);
    try vx.addFrame(
        alloc,
        &writer.interface,
        img,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .batch = true },
    );
    try vx.animate(&writer.interface, img, .{ .state = .loop }, .{ .batch = true });
    try vx.composeFrames(&writer.interface, img, .{ .source_frame = 1, .dest_frame = 2 }, .{ .batch = true });
    try std.testing.expectEqual(0, writer.flushes);
    // The update is already open
    try std.testing.expectEqualStrings(
        "\x1b_Ga=f,f=24,s=1,v=1,i=5,q=1;AAAA\x1b\\" ++
            "\x1b_Ga=a,i=5,s=3,q=1\x1b\\" ++
            "\x1b_Ga=c,i=5,r=1,c=2,q=1\x1b\\",
        writer.written(),
    );

    // The render ends the update even when no cell changed
    try vx.render(&writer.interface);
    try std.testing.expectEqual(1, writer.flushes);
    try std.testing.expectEqual(0, std.mem.count(u8, writer.written(), ctlseqs.sync_set));
    try std.testing.expectStringEndsWith(writer.written(), ctlseqs.sync_reset);
    writer.clear();
    try vx.render(&writer.interface);
    try std.testing.expectEqualStrings("", writer.written());

    // A rejected call doesn't open an update
    const unresolved: Image = .{ .id = 0, .number = 7, .width = 1, .height = 1 };
    try std.testing.expectError(
        error.NoImageId,
        vx.animate(&writer.interface, unresolved, .{ .state = .loop }, .{ .batch = true }),
    );
    try std.testing.expectError(
        error.NoImageId,
        vx.composeFrames(&writer.interface, unresolved, .{ .source_frame = 1, .dest_frame = 2 }, .{ .batch = true }),
    );
    try std.testing.expectError(
        error.InvalidImageSize,
        vx.addFrame(
            alloc,
            &writer.interface,
            img,
            .{ .bytes = "abc" },
            .{ .format = .rgb, .width = 2, .height = 1, .batch = true },
        ),
    );
    try std.testing.expectEqualStrings("", writer.written());

    // Each call opens the update by itself
    try vx.animate(&writer.interface, img, .{ .state = .loop }, .{ .batch = true });
    try std.testing.expectStringStartsWith(writer.written(), ctlseqs.sync_set);
    try vx.render(&writer.interface);
    writer.clear();
    try vx.composeFrames(&writer.interface, img, .{ .source_frame = 1, .dest_frame = 2 }, .{ .batch = true });
    try std.testing.expectStringStartsWith(writer.written(), ctlseqs.sync_set);
    try vx.render(&writer.interface);
    writer.clear();
    try vx.addFrame(
        alloc,
        &writer.interface,
        img,
        .{ .base64 = "AAAA" },
        .{ .format = .rgb, .width = 1, .height = 1, .batch = true },
    );
    try std.testing.expectStringStartsWith(writer.written(), ctlseqs.sync_set);
}

test "batch: prettyPrint ends the open synchronized update" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: FlushCounter = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.interface);
    vx.caps.kitty_graphics = true;
    try vx.resize(alloc, &writer.interface, .{ .rows = 1, .cols = 1, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(&writer.interface);
    writer.clear();

    const img: Image = .init(5, 1, 1);
    try vx.animate(&writer.interface, img, .{ .state = .loop }, .{ .batch = true });
    try vx.prettyPrint(&writer.interface);
    try std.testing.expectEqual(1, std.mem.count(u8, writer.written(), ctlseqs.sync_set));
    try std.testing.expectEqual(1, std.mem.count(u8, writer.written(), ctlseqs.sync_reset));
    try std.testing.expectEqual(writer.written().len, writer.flushed);
    writer.clear();

    try vx.animate(&writer.interface, img, .{ .state = .loop }, .{ .batch = true });
    try std.testing.expectStringStartsWith(writer.written(), ctlseqs.sync_set);
}

/// Collects output and counts flushes
const FlushCounter = struct {
    interface: std.Io.Writer,
    out: std.Io.Writer.Allocating,
    flushes: usize = 0,
    /// Output length at the last flush
    flushed: usize = 0,

    fn init(alloc: std.mem.Allocator) FlushCounter {
        return .{
            .interface = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &.{} },
            .out = .init(alloc),
        };
    }

    fn deinit(self: *FlushCounter) void {
        self.out.deinit();
        self.* = undefined;
    }

    fn written(self: *FlushCounter) []const u8 {
        return self.out.written();
    }

    fn clear(self: *FlushCounter) void {
        self.out.clearRetainingCapacity();
        self.flushes = 0;
        self.flushed = 0;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FlushCounter = @fieldParentPtr("interface", w);
        return self.out.writer.writeSplat(data, splat);
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *FlushCounter = @fieldParentPtr("interface", w);
        self.flushes += 1;
        self.flushed = self.written().len;
    }
};

/// Checks the graphics commands in `writer`, in order, then clears it
fn expectGraphics(writer: *std.Io.Writer.Allocating, expected: []const []const u8) !void {
    defer writer.clearRetainingCapacity();
    var commands: std.ArrayList([]const u8) = .empty;
    defer commands.deinit(std.testing.allocator);
    var rest = writer.written();
    while (std.mem.find(u8, rest, "\x1b_G")) |start| {
        const end = std.mem.findPos(u8, rest, start, "\x1b\\").?;
        try commands.append(std.testing.allocator, rest[start + 3 .. end]);
        rest = rest[end..];
    }
    try std.testing.expectEqualDeep(expected, commands.items);
}

test "transmitLocalImagePath: sends a long path in chunks" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.next_img_id = 0x0100_0101;

    var encoded: [base64Encoder.calcSize(4000)]u8 = undefined;
    const path: [4000]u8 = @splat('a');

    // 3072 bytes encode to exactly one chunk
    const one = base64Encoder.encode(encoded[0..4096], path[0..3072]);
    _ = try vx.transmitLocalImagePath(alloc, &writer.writer, path[0..3072], 1, 1, .file, .rgba);
    const head = "\x1b_Gf=32,s=1,v=1,i=16777473,t=f,q=1;";
    try std.testing.expectEqualStrings(head, writer.written()[0..head.len]);
    try std.testing.expectEqualStrings(one, writer.written()[head.len .. writer.written().len - 2]);
    try std.testing.expectEqualStrings("\x1b\\", writer.written()[writer.written().len - 2 ..]);
    writer.clearRetainingCapacity();

    const two = base64Encoder.encode(&encoded, &path);
    _ = try vx.transmitLocalImagePath(alloc, &writer.writer, &path, 1, 1, .file, .rgba);
    var expected: std.Io.Writer.Allocating = .init(alloc);
    defer expected.deinit();
    try expected.writer.print(
        "\x1b_Gf=32,s=1,v=1,i=16777474,t=f,q=1,m=1;{s}\x1b\\\x1b_Gq=1,m=0;{s}\x1b\\",
        .{ two[0..4096], two[4096..] },
    );
    try std.testing.expectEqualStrings(expected.written(), writer.written());
}

fn testResizeAllocationFailures(allocator: std.mem.Allocator) !void {
    var env_map = try std.testing.environ.createMap(allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, allocator, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(allocator, &writer.writer);

    try vx.resize(allocator, &writer.writer, .{ .rows = 2, .cols = 2, .x_pixel = 0, .y_pixel = 0 });
    try vx.resize(allocator, &writer.writer, .{ .rows = 3, .cols = 3, .x_pixel = 0, .y_pixel = 0 });
}

test "resize preserves valid state on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testResizeAllocationFailures,
        .{},
    );
}

test "enableDetectedFeatures: COLORTERM enables RGB" {
    for ([_]struct { []const u8, bool }{
        .{ "truecolor", true },
        .{ "24bit", true },
        .{ "", false },
        .{ "256", false },
    }) |case| {
        var env = try std.testing.environ.createMap(std.testing.allocator);
        defer env.deinit();
        try env.put("COLORTERM", case[0]);
        var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
        var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer writer.deinit();
        defer vx.deinit(std.testing.allocator, &writer.writer);

        try vx.enableDetectedFeatures(&writer.writer);
        try std.testing.expectEqual(case[1], vx.caps.rgb);
    }
}

test "queryTerminalSend: sends graphics queries through tmux" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    try env.put("TMUX", "/tmp/tmux-501/default,1,0");
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);
    try std.testing.expect(vx.tmux);

    try vx.queryTerminalSend(&writer.writer);
    const out = writer.written();
    try std.testing.expect(std.mem.find(u8, out, ctlseqs.kitty_graphics_query) == null);
    try std.testing.expect(std.mem.find(
        u8,
        out,
        "\x1bPtmux;\x1b\x1b_Gi=4294967295,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\x1b\\\x1b\\",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        out,
        "\x1bPtmux;\x1b\x1b_Ga=q,e=c,i=4294967294\x1b\x1b\\\x1b\\",
    ) != null);
    // The outer terminal's DA1 follows its graphics replies
    try std.testing.expectStringEndsWith(out, ctlseqs.primary_device_attrs ++ "\x1bPtmux;\x1b\x1b[c\x1b\\");
}

test "render: writes spaces for placeholders without graphics" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.tmux = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 1, .cols = 2, .x_pixel = 20, .y_pixel = 20 });
    writer.clearRetainingCapacity();
    const img: Image = .init(0x0102_0304, 10, 10);
    try img.draw(vx.window(), .{ .size = .{ .rows = 1, .cols = 1 } });
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "_G") == null);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\u{10eeee}") == null);

    // Graphics found later show the image on the next render
    vx.caps.kitty_graphics = true;
    writer.clearRetainingCapacity();
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "U=1") != null);
    try std.testing.expect(std.mem.find(u8, writer.written(), "\u{10eeee}") != null);
}

test "render: draws images with placeholders in tmux" {
    const alloc = std.testing.allocator;
    var env_map = try std.testing.environ.createMap(alloc);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, alloc, &env_map, .{});
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    defer vx.deinit(alloc, &writer.writer);
    vx.caps.kitty_graphics = true;
    vx.tmux = true;

    try vx.resize(alloc, &writer.writer, .{ .rows = 1, .cols = 2, .x_pixel = 20, .y_pixel = 20 });
    writer.clearRetainingCapacity();
    const img: Image = .init(0x0102_0304, 10, 10);
    try img.draw(vx.window(), .{ .size = .{ .rows = 1, .cols = 1 } });
    try vx.render(&writer.writer);
    try std.testing.expect(std.mem.find(
        u8,
        writer.written(),
        "\x1bPtmux;\x1b\x1b_Ga=p,i=16909060,p=8389121,r=1,c=1,U=1,q=1\x1b\x1b\\\x1b\\",
    ) != null);
    try std.testing.expect(std.mem.find(u8, writer.written(), "C=1") == null);
}

test "enableDetectedFeatures: probes graphics features only when the queries went unanswered" {
    const probes = "\x1b_Ga=t,i=4294967293,s=1,v=1,f=24,q=2;AAAA\x1b\\" ++
        "\x1b_Ga=f,i=4294967293,s=1,v=1,f=24;AAAA\x1b\\" ++
        "\x1b_Ga=p,i=4294967293,p=1,U=1,c=1,r=1,C=1\x1b\\" ++
        "\x1b_Ga=d,d=I,i=4294967293,q=2\x1b\\";
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    // No graphics
    try vx.queryTerminalSend(&writer.writer);
    vx.finishQueries();
    writer.clearRetainingCapacity();
    try vx.enableDetectedFeatures(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "4294967293") == null);

    // Graphics, and no feature query answered
    try vx.queryTerminalSend(&writer.writer);
    vx.caps.kitty_graphics = true;
    vx.finishQueries();
    writer.clearRetainingCapacity();
    try vx.enableDetectedFeatures(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), probes) != null);

    // Once per session
    writer.clearRetainingCapacity();
    try vx.enableDetectedFeatures(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "4294967293") == null);

    // A probe reply replaces the guess.
    vx.addGraphicsFeatures(.{ .animation = true });
    vx.addGraphicsFeatures(.{ .placeholders = true });
    try std.testing.expectEqual(
        kitty.Features{ .animation = true, .placeholders = true },
        vx.caps.kitty_graphics_features,
    );
    try std.testing.expect(!vx.caps.kitty_graphics_features_guessed);

    // Graphics, and a feature query answered
    writer.clearRetainingCapacity();
    try vx.enableDetectedFeatures(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), "4294967293") == null);

    // Through tmux
    vx.tmux = true;
    vx.caps.kitty_graphics_features_guessed = true;
    vx.state.graphics_probes_sent = false;
    writer.clearRetainingCapacity();
    try vx.enableDetectedFeatures(&writer.writer);
    try std.testing.expect(std.mem.find(
        u8,
        writer.written(),
        "\x1bPtmux;\x1b\x1b_Ga=f,i=4294967293,s=1,v=1,f=24;AAAA\x1b\x1b\\\x1b\\",
    ) != null);
}

test "queryTerminalSend: program status query precedes DA1" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    try vx.queryTerminalSend(&writer.writer);
    try std.testing.expect(std.mem.find(u8, writer.written(), ctlseqs.decrqm_clipboard) != null);
    const graphics = std.mem.find(u8, writer.written(), ctlseqs.kitty_graphics_query ++
        "\x1b_Ga=q,e=T,i=4294967294,U=1\x1b\\" ++
        "\x1b_Ga=q,e=p,i=4294967294,P=1\x1b\\" ++
        "\x1b_Ga=q,e=f,i=4294967294\x1b\\" ++
        "\x1b_Ga=q,e=c,i=4294967294\x1b\\" ++
        "\x1b_Ga=q,d=r,e=d,i=4294967294,x=1,y=1\x1b\\" ++
        "\x1b_Ga=q,e=t,f=8,o=z,i=4294967294,N=1\x1b\\");
    try std.testing.expect(graphics != null);
    try std.testing.expectStringEndsWith(
        writer.written(),
        ctlseqs.program_status_query ++ ctlseqs.primary_device_attrs,
    );
}

/// Decodes the base64 value of `key` from a single OSC 7501 report
fn testProgramStatusText(buf: []u8, report: []const u8, comptime key: []const u8) ![]const u8 {
    const start = (std.mem.find(u8, report, ":" ++ key ++ "=") orelse return error.MissingKey) + key.len + 2;
    const end = std.mem.findAnyPos(u8, report, start, ":\x1b").?;
    const decoder = std.base64.standard.Decoder;
    const len = try decoder.calcSizeForSlice(report[start..end]);
    try decoder.decode(buf[0..len], report[start..end]);
    return buf[0..len];
}

/// `s` repeated `n` times, in place of the `s ** n` removed in zig 0.17
inline fn testRepeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const repeated: [n][s.len]u8 = @splat(s[0..s.len].*);
    return comptime std.mem.asBytes(&repeated);
}

test "reportProgramStatus: writes reports" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    const cases = [_]struct { ProgramStatus, []const u8 }{
        // The example from the specification
        .{
            .{
                .state = .blocked,
                .kind = .permission,
                .app = "terraform",
                .msg = "Apply 3 to add, 1 to change, 0 to destroy?",
            },
            "\x1b]7501;state=blocked:kind=permission:app=terraform:" ++
                "msg=QXBwbHkgMyB0byBhZGQsIDEgdG8gY2hhbmdlLCAwIHRvIGRlc3Ryb3k/\x1b\\",
        },
        .{ .{ .state = .idle }, "\x1b]7501;state=idle\x1b\\" },
        .{ .{ .state = .@"error" }, "\x1b]7501;state=error\x1b\\" },
        .{
            .{ .state = .working, .id = "us-east", .title = "US East", .progress = 40, .msg = "Pushing image" },
            "\x1b]7501;state=working:id=us-east:progress=40:title=VVMgRWFzdA==:msg=UHVzaGluZyBpbWFnZQ==\x1b\\",
        },
        .{
            .{ .state = .blocked, .id = "build/test", .kind = .auth, .progress = 0, .app = "cargo" },
            "\x1b]7501;state=blocked:id=build/test:kind=auth:progress=0:app=cargo\x1b\\",
        },
        // progress is clamped to 100
        .{ .{ .state = .working, .progress = 255 }, "\x1b]7501;state=working:progress=100\x1b\\" },
        // kind is only sent with blocked, progress only with working and blocked
        .{ .{ .state = .working, .kind = .question, .progress = 100 }, "\x1b]7501;state=working:progress=100\x1b\\" },
        .{ .{ .state = .done, .kind = .question, .progress = 50 }, "\x1b]7501;state=done\x1b\\" },
        .{ .{ .state = .idle, .progress = 50 }, "\x1b]7501;state=idle\x1b\\" },
        // empty text, or text that is empty without control characters, is omitted
        .{ .{ .state = .done, .title = "", .msg = "\x1b\r\n\x7f\u{9b}" }, "\x1b]7501;state=done\x1b\\" },
    };
    for (cases) |case| {
        writer.clearRetainingCapacity();
        try vx.reportProgramStatus(&writer.writer, case[0]);
        try std.testing.expectEqualStrings(case[1], writer.written());
    }
}

test "reportProgramStatus: sanitizes and truncates text" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);
    var buf: [4096]u8 = undefined;

    // Control characters (C0, DEL, C1) are removed and invalid UTF-8 is replaced
    try vx.reportProgramStatus(&writer.writer, .{
        .state = .done,
        .title = "a\x00b\tc\x1b[31m\u{85}d",
        .msg = "ok \xff caf\xc3 \u{1F600}\x7f!",
    });
    try std.testing.expectEqualStrings("abc[31md", try testProgramStatusText(&buf, writer.written(), "title"));
    try std.testing.expectEqualStrings(
        "ok \u{FFFD} caf\u{FFFD} \u{1F600}!",
        try testProgramStatusText(&buf, writer.written(), "msg"),
    );

    // Truncation happens on a codepoint boundary: a two byte codepoint that
    // would end at byte 193 of the title, and a four byte codepoint that
    // would end at byte 2050 of the message, are dropped
    const title = testRepeat("a", 191) ++ "\u{e9}";
    const msg = testRepeat("a", 2046) ++ "\u{1F600}";
    writer.clearRetainingCapacity();
    try vx.reportProgramStatus(&writer.writer, .{ .state = .done, .title = title, .msg = msg });
    try std.testing.expectEqualStrings(title[0..191], try testProgramStatusText(&buf, writer.written(), "title"));
    try std.testing.expectEqualStrings(msg[0..2046], try testProgramStatusText(&buf, writer.written(), "msg"));

    // Text that fits exactly is kept whole, and removed control characters
    // do not count against the limit
    const exact_title = testRepeat("\u{e9}", 96);
    const exact_msg = testRepeat("\u{1F600}", 512) ++ "\n";
    writer.clearRetainingCapacity();
    try vx.reportProgramStatus(&writer.writer, .{ .state = .done, .title = exact_title, .msg = exact_msg });
    try std.testing.expectEqualStrings(exact_title, try testProgramStatusText(&buf, writer.written(), "title"));
    try std.testing.expectEqualStrings(
        exact_msg[0 .. exact_msg.len - 1],
        try testProgramStatusText(&buf, writer.written(), "msg"),
    );
}

test "reportProgramStatus: validates id and app" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    const segment32 = testRepeat("A", 32);
    const valid_ids = [_][]const u8{
        "a",
        "Az09_.+-",
        segment32,
        "a/b/c/d/e/f/g/h",
        // 128 bytes
        segment32 ++ "/" ++ segment32 ++ "/" ++ segment32 ++ "/" ++ testRepeat("A", 29),
    };
    for (valid_ids) |id| {
        writer.clearRetainingCapacity();
        try vx.reportProgramStatus(&writer.writer, .{ .state = .idle, .id = id });
        try vx.clearProgramStatus(&writer.writer, id);
    }

    const invalid_ids = [_][]const u8{
        "",
        "/",
        "/a",
        "a/",
        "a//b",
        "a b",
        "a:b",
        "a;b",
        "a=b",
        "caf\u{e9}",
        segment32 ++ "A",
        "a/b/c/d/e/f/g/h/i",
        // 129 bytes
        segment32 ++ "/" ++ segment32 ++ "/" ++ segment32 ++ "/" ++ testRepeat("A", 30),
    };
    for (invalid_ids) |id| {
        writer.clearRetainingCapacity();
        try std.testing.expectError(
            error.InvalidProgramStatusId,
            vx.reportProgramStatus(&writer.writer, .{ .state = .idle, .id = id }),
        );
        try std.testing.expectError(error.InvalidProgramStatusId, vx.clearProgramStatus(&writer.writer, id));
        try std.testing.expectEqual(@as(usize, 0), writer.written().len);
    }

    for ([_][]const u8{ "a", "claude-code", "Az09_.+-", segment32 }) |app| {
        try vx.reportProgramStatus(&writer.writer, .{ .state = .idle, .app = app });
    }
    for ([_][]const u8{ "", "a/b", "a b", "a:b", segment32 ++ "A" }) |app| {
        writer.clearRetainingCapacity();
        try std.testing.expectError(
            error.InvalidProgramStatusApp,
            vx.reportProgramStatus(&writer.writer, .{ .state = .idle, .app = app }),
        );
        try std.testing.expectEqual(@as(usize, 0), writer.written().len);
    }
}

test "clearProgramStatus: clears one record tree or every record" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    try vx.clearProgramStatus(&writer.writer, null);
    try std.testing.expectEqualStrings("\x1b]7501;state=clear\x1b\\", writer.written());
    writer.clearRetainingCapacity();
    try vx.clearProgramStatus(&writer.writer, "deploy/us-east");
    try std.testing.expectEqualStrings("\x1b]7501;state=clear:id=deploy/us-east\x1b\\", writer.written());
}

test "render: an unsupported secondary cursor still lets an idle frame go quiet" {
    const io = std.testing.io;
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(io, std.testing.allocator, &env_map, .{});
    var deinit_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer deinit_writer.deinit();
    defer vx.deinit(std.testing.allocator, &deinit_writer.writer);

    var setup_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer setup_writer.deinit();
    try vx.enterAltScreen(&setup_writer.writer);
    try vx.resize(
        std.testing.allocator,
        &setup_writer.writer,
        .{ .rows = 3, .cols = 3, .x_pixel = 0, .y_pixel = 0 },
    );

    // This terminal does not advertise multi_cursor support, so nothing is
    // drawn for the secondary cursor.
    const win = vx.window();
    win.clear();
    win.showCursor(0, 0);
    try vx.addTerminalSecondaryCursor(std.testing.allocator, .{ .row = 1, .col = 1 });

    var first_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer first_writer.deinit();
    try vx.render(&first_writer.writer);
    try std.testing.expect(first_writer.written().len > 0);

    // The change is recorded even though the terminal cannot draw it, so the
    // next frame has to be silent.
    var second_writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer second_writer.deinit();
    try vx.render(&second_writer.writer);
    try std.testing.expectEqual(@as(usize, 0), second_writer.written().len);
}

test "secondary cursors: resize releases the replaced screen's cursors" {
    // The testing allocator fails this test if a cursor list leaks.
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env_map, .{});
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    defer vx.deinit(std.testing.allocator, &w.writer);

    const size: Winsize = .{ .rows = 3, .cols = 3, .x_pixel = 0, .y_pixel = 0 };
    try vx.resize(std.testing.allocator, &w.writer, size);
    try vx.addTerminalSecondaryCursor(std.testing.allocator, .{ .row = 1, .col = 1 });
    try vx.resize(std.testing.allocator, &w.writer, .{ .rows = 4, .cols = 3, .x_pixel = 0, .y_pixel = 0 });
    try std.testing.expectEqual(0, vx.screen.cursor_secondary.items.len);
    try vx.addTerminalSecondaryCursor(std.testing.allocator, .{ .row = 2, .col = 2 });
}

fn testRenderSetup(vx: *Vaxis, w: *std.Io.Writer.Allocating) !void {
    try vx.enterAltScreen(&w.writer);
    try vx.resize(std.testing.allocator, &w.writer, .{ .rows = 3, .cols = 3, .x_pixel = 0, .y_pixel = 0 });
    try vx.render(&w.writer);
    w.clearRetainingCapacity();
}

test "secondary cursors: drawn and cleared while the main cursor is hidden" {
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env_map, .{});
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    defer vx.deinit(std.testing.allocator, &w.writer);
    vx.caps.multi_cursor = true;
    try testRenderSetup(&vx, &w);

    try vx.addTerminalSecondaryCursor(std.testing.allocator, .{ .row = 1, .col = 2, .shape = .underline });
    try vx.addTerminalSecondaryCursor(std.testing.allocator, .{ .row = 2, .col = 0 });
    try vx.render(&w.writer);
    try std.testing.expect(std.mem.find(u8, w.written(), "\x1b[>0;4 q\x1b[>3;2:2:3 q\x1b[>29;2:3:1 q") != null);
    w.clearRetainingCapacity();

    vx.resetAllTerminalSecondaryCursors();
    try vx.render(&w.writer);
    try std.testing.expect(std.mem.find(u8, w.written(), "\x1b[>0;4 q") != null);
    w.clearRetainingCapacity();

    try vx.render(&w.writer);
    try std.testing.expectEqualStrings("", w.written());
}

test "secondary cursors: the same cursors added again draw nothing" {
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env_map, .{});
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    defer vx.deinit(std.testing.allocator, &w.writer);
    vx.caps.multi_cursor = true;
    try testRenderSetup(&vx, &w);

    for (0..2) |_| {
        vx.resetAllTerminalSecondaryCursors();
        try vx.addTerminalSecondaryCursor(std.testing.allocator, .{ .row = 1, .col = 1 });
        vx.window().showCursor(0, 0);
        try vx.render(&w.writer);
    }
    w.clearRetainingCapacity();
    vx.resetAllTerminalSecondaryCursors();
    try vx.addTerminalSecondaryCursor(std.testing.allocator, .{ .row = 1, .col = 1 });
    try vx.render(&w.writer);
    try std.testing.expectEqualStrings("", w.written());
}

test "resetState: clears secondary cursors and their color" {
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env_map, .{});
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    defer vx.deinit(std.testing.allocator, &w.writer);
    vx.caps.multi_cursor = true;
    try testRenderSetup(&vx, &w);

    try vx.setTerminalCursorSecondaryColor(&w.writer, .{ 1, 2, 3 });
    try vx.addTerminalSecondaryCursor(std.testing.allocator, .{ .row = 1, .col = 1 });
    vx.window().showCursor(0, 0);
    try vx.render(&w.writer);
    w.clearRetainingCapacity();

    try vx.resetState(&w.writer);
    const out = w.written();
    try std.testing.expect(std.mem.find(u8, out, "\x1b[>0;4 q") != null);
    try std.testing.expect(std.mem.find(u8, out, "\x1b[>40;0 q") != null);
    try std.testing.expect(std.mem.find(u8, out, ctlseqs.osc12_reset) == null);
}

test "methods take Vaxis by pointer" {
    // A copy reads query_mutex while other threads lock it.
    inline for (@typeInfo(Vaxis).@"struct".decl_names) |name| {
        const info = @typeInfo(@TypeOf(@field(Vaxis, name)));
        if (info != .@"fn" or info.@"fn".param_types.len == 0) continue;
        std.testing.expect(info.@"fn".param_types[0] != Vaxis) catch |err| {
            std.debug.print("{s} takes Vaxis by value\n", .{name});
            return err;
        };
    }
}

test "queryColors: writes every query and flushes once" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    defer vx.deinit(std.testing.allocator, &sink.writer);

    const Counting = struct {
        const Self = @This();

        drains: usize = 0,
        out: *std.Io.Writer,
        writer: std.Io.Writer,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Self = @fieldParentPtr("writer", w);
            self.drains += 1;
            try self.out.writeAll(w.buffered());
            w.end = 0;
            return self.out.writeSplat(data, splat);
        }
    };
    var buf: [1024]u8 = undefined;
    var counting: Counting = .{
        .out = &sink.writer,
        .writer = .{ .vtable = &.{ .drain = Counting.drain }, .buffer = &buf },
    };

    const kinds = [_]Cell.Color.Kind{ .fg, .bg, .cursor, .{ .index = 1 }, .{ .index = 15 } };
    try vx.queryColors(&counting.writer, &kinds);
    try std.testing.expectEqual(1, counting.drains);
    try std.testing.expectEqualStrings(
        "\x1b]10;?\x1b\\\x1b]11;?\x1b\\\x1b]12;?\x1b\\\x1b]4;1;?\x1b\\\x1b]4;15;?\x1b\\",
        sink.written(),
    );
}

test "pushTitle and popTitle: save and restore the window title" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    var vx: Vaxis = try .init(std.testing.io, std.testing.allocator, &env, .{});
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    defer vx.deinit(std.testing.allocator, &writer.writer);

    // With nothing pushed, popTitle leaves the terminal's stack alone
    try vx.popTitle(&writer.writer);
    try std.testing.expectEqualStrings("", writer.written());

    try vx.pushTitle(&writer.writer);
    try std.testing.expectEqualStrings("\x1b[22;2t", writer.written());
    try vx.popTitle(&writer.writer);
    try std.testing.expectEqualStrings("\x1b[22;2t\x1b[23;2t", writer.written());

    // resetState pops each title that is still pushed, and no more
    writer.clearRetainingCapacity();
    try vx.resetState(&writer.writer);
    try std.testing.expectEqual(0, std.mem.count(u8, writer.written(), "\x1b[23;2t"));
    try vx.pushTitle(&writer.writer);
    try vx.pushTitle(&writer.writer);
    try vx.popTitle(&writer.writer);
    writer.clearRetainingCapacity();
    try vx.resetState(&writer.writer);
    try std.testing.expectEqual(1, std.mem.count(u8, writer.written(), "\x1b[23;2t"));
    writer.clearRetainingCapacity();
    try vx.resetState(&writer.writer);
    try std.testing.expectEqual(0, std.mem.count(u8, writer.written(), "\x1b[23;2t"));

    // resetState writes every pop and flushes once
    const Counting = struct {
        const Self = @This();

        drains: usize = 0,
        out: *std.Io.Writer,
        writer: std.Io.Writer,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Self = @fieldParentPtr("writer", w);
            self.drains += 1;
            try self.out.writeAll(w.buffered());
            w.end = 0;
            return self.out.writeSplat(data, splat);
        }
    };
    var buf: [1024]u8 = undefined;
    var counting: Counting = .{
        .out = &writer.writer,
        .writer = .{ .vtable = &.{ .drain = Counting.drain }, .buffer = &buf },
    };
    for (0..3) |_| try vx.pushTitle(&writer.writer);
    writer.clearRetainingCapacity();
    try vx.resetState(&counting.writer);
    try std.testing.expectEqual(1, counting.drains);
    try std.testing.expectEqual(3, std.mem.count(u8, writer.written(), "\x1b[23;2t"));
}
