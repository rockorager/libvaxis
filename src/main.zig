const std = @import("std");
const builtin = @import("builtin");

pub const AnimatedImage = @import("AnimatedImage.zig");
pub const animation = @import("animation.zig");
pub const Cell = @import("Cell.zig");
pub const Color = Cell.Color;
pub const Segment = Cell.Segment;
pub const Style = Cell.Style;
pub const clipboard = @import("clipboard.zig");
pub const ctlseqs = @import("ctlseqs.zig");
pub const Event = @import("event.zig").Event;
pub const GraphemeCache = @import("GraphemeCache.zig");
pub const graphics = @import("graphics.zig");
pub const gwidth = @import("gwidth.zig");
pub const Image = @import("Image.zig");
pub const ImageList = @import("ImageList.zig");
pub const AllocatingScreen = @import("InternalScreen.zig");
pub const Key = @import("Key.zig");
pub const loop = @import("loop.zig");
pub const Loop = loop.Loop;
pub const Mouse = @import("Mouse.zig");
pub const Palette = @import("Palette.zig");
pub const Parser = @import("Parser.zig");
pub const Queue = @import("queue.zig").Queue;
pub const Screen = @import("Screen.zig");
pub const tty = @import("tty.zig");
pub const Tty = tty.Tty;
pub const unicode = @import("unicode.zig");
pub const Vaxis = @import("Vaxis.zig");
pub const vxfw = @import("vxfw/vxfw.zig");
pub const widgets = @import("widgets.zig");
pub const Window = @import("Window.zig");
pub const PrintOptions = Window.PrintOptions;

/// The size of the terminal screen
pub const Winsize = struct {
    rows: u16,
    cols: u16,
    x_pixel: u16,
    y_pixel: u16,
};

/// Initialize a Vaxis application.
// ziglint-ignore: Z023 -- public parameter order
pub fn init(io: std.Io, alloc: std.mem.Allocator, env_map: *std.process.Environ.Map, opts: Vaxis.Options) !Vaxis {
    return Vaxis.init(io, alloc, env_map, opts);
}

/// A panic namespace that restores the terminal before the default handler
/// runs. Install it with `pub const panic = vaxis.Panic;` in the root file.
pub const Panic = std.debug.FullPanic(recoverThenPanic);

/// Resets terminal state on a panic, then calls the default zig panic handler
// ziglint-ignore: Z001 -- public name
pub fn panic_handler(msg: []const u8, _: ?*std.builtin.StackTrace, ret_addr: ?usize) noreturn {
    recoverThenPanic(msg, ret_addr);
}

fn recoverThenPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    recover();
    std.debug.defaultPanic(msg, first_trace_addr);
}

/// Resets the terminal state using the global tty instance. Use this only to recover during a panic
pub fn recover() void {
    if (tty.global_tty) |*gty| {
        const reset: []const u8 = ctlseqs.csi_u_pop ++
            ctlseqs.mouse_reset ++
            ctlseqs.bp_reset ++
            ctlseqs.rmcup;

        // ziglint-ignore: Z026 -- best effort before a crash
        gty.writer().writeAll(reset) catch {};
        // ziglint-ignore: Z026 -- best effort before a crash
        gty.writer().flush() catch {};
        gty.deinit();
    }
}

pub const log_scopes = enum {
    vaxis,
};

/// the vaxis logo. In PixelCode
pub const logo =
    \\▄   ▄  ▄▄▄  ▄   ▄ ▄▄▄  ▄▄▄
    \\█   █ █▄▄▄█ ▀▄ ▄▀  █  █   ▀
    \\▀▄ ▄▀ █   █  ▄▀▄   █   ▀▀▀▄
    \\ ▀▄▀  █   █ █   █ ▄█▄ ▀▄▄▄▀
;

test "refAllDecls" {
    std.testing.refAllDecls(@This());
    // Panic is only analysed when an application installs it, so reference its
    // members here to catch a mismatch with the std.debug panic interface.
    std.testing.refAllDecls(Panic);
}
