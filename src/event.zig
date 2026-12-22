const kitty = @import("graphics/kitty.zig");
const Screen = @import("Screen.zig");

pub const Color = @import("Cell.zig").Color;
pub const clipboard = @import("clipboard.zig");
pub const Key = @import("Key.zig");
pub const Winsize = @import("main.zig").Winsize;
pub const Mouse = @import("Mouse.zig");

/// The events that Vaxis emits internally
pub const Event = union(enum) {
    key_press: Key,
    key_release: Key,
    mouse: Mouse,
    mouse_leave,
    focus_in,
    focus_out,
    paste: []const u8, // bracketed paste, caller must free
    color_report: Color.Report, // osc 4, 10, 11, 12 response
    color_scheme: Color.Scheme,
    winsize: Winsize,
    /// Cursor position report, with zero-based row and column.
    cursor_position: Screen.Cursor,
    /// The terminal's identification from the XTVERSION reply. Borrows the
    /// parser's input and is valid only until the next parse, so consumers must
    /// copy it. vaxis handles this event internally and never posts it.
    terminal_version: []const u8,
    /// The reply to a clipboard read (OSC 5522 or OSC 52). The caller frees it.
    clipboard: clipboard.Contents,
    /// The MIME types on the clipboard (OSC 5522). The caller frees them.
    clipboard_types: clipboard.Types,
    /// A clipboard read failed (OSC 5522)
    clipboard_error: clipboard.Error,
    /// The terminal's reply to a clipboard write (OSC 5522)
    clipboard_write: clipboard.WriteStatus,
    /// A terminal's reply to a kitty graphics command
    graphics_reply: kitty.Status,

    // these are delivered as discovered terminal capabilities
    cap_kitty_keyboard,
    cap_kitty_graphics,
    /// Features confirmed by one kitty graphics feature query reply
    cap_kitty_graphics_features: kitty.Features,
    cap_rgb,
    cap_sgr_pixels,
    cap_unicode,
    cap_da1,
    cap_color_scheme_updates,
    cap_multi_cursor,
    cap_program_status,
    cap_clipboard,
};

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
}
