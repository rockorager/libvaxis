const std = @import("std");

// Queries
pub const primary_device_attrs = "\x1b[c";
pub const tertiary_device_attrs = "\x1b[=c";
pub const device_status_report = "\x1b[5n";
pub const xtversion = "\x1b[>0q";
pub const decrqm_focus = "\x1b[?1004$p";
pub const decrqm_sgr_pixels = "\x1b[?1016$p";
pub const decrqm_sync = "\x1b[?2026$p";
pub const decrqm_unicode = "\x1b[?2027$p";
pub const decrqm_color_scheme = "\x1b[?2031$p";
pub const decrqm_clipboard = "\x1b[?5522$p";
pub const csi_u_query = "\x1b[?u";
/// The capability query's image id. Its reply is not a graphics_reply
/// event, so apps must not use this id.
pub const kitty_graphics_query_id: u32 = std.math.maxInt(u32);
/// The image id of every kitty graphics feature query. Apps must not use it.
pub const kitty_graphics_feature_query_id: u32 = kitty_graphics_query_id - 1;
/// The image id of the graphics probes. Apps must not use it.
pub const kitty_graphics_probe_id: u32 = kitty_graphics_query_id - 2;
/// Probes for terminals that answer no feature query. Each one uses a
/// feature on a 1x1 image and replies OK when the feature works: the frame
/// (a=f) for animation, and the virtual placement (U=1, reply with p=1) for
/// placeholders. The first and last commands store and delete the image
/// without a reply.
pub const kitty_graphics_probes = [_][]const u8{
    std.fmt.comptimePrint("\x1b_Ga=t,i={d},s=1,v=1,f=24,q=2;AAAA\x1b\\", .{kitty_graphics_probe_id}),
    std.fmt.comptimePrint("\x1b_Ga=f,i={d},s=1,v=1,f=24;AAAA\x1b\\", .{kitty_graphics_probe_id}),
    std.fmt.comptimePrint("\x1b_Ga=p,i={d},p=1,U=1,c=1,r=1,C=1\x1b\\", .{kitty_graphics_probe_id}),
    std.fmt.comptimePrint("\x1b_Ga=d,d=I,i={d},q=2\x1b\\", .{kitty_graphics_probe_id}),
};
/// The spec's query: a 1x1 RGB image. A query with no image data gets
/// EINVAL.
pub const kitty_graphics_query = std.fmt.comptimePrint(
    "\x1b_Gi={d},s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\",
    .{kitty_graphics_query_id},
);
pub const sixel_geometry_query = "\x1b[?2;1;0S";
pub const cursor_position_request = "\x1b[6n";
pub const explicit_width_query = "\x1b]66;w=1; \x1b\\";
pub const scaled_text_query = "\x1b]66;s=2; \x1b\\";
pub const multi_cursor_query = "\x1b[> q";
pub const program_status_query = "\x1b]7501;?\x1b\\";

// mouse. We try for button motion and any motion. terminals will enable the
// last one we tried (any motion). This was added because zellij doesn't
// support any motion currently
// See: https://github.com/zellij-org/zellij/issues/1679
pub const mouse_set = "\x1b[?1002;1003;1004;1006h";
pub const mouse_set_pixels = "\x1b[?1002;1003;1004;1016h";
pub const mouse_reset = "\x1b[?1002;1003;1004;1006;1016l";

// in-band window size reports
pub const in_band_resize_set = "\x1b[?2048h";
pub const in_band_resize_reset = "\x1b[?2048l";

// sync
pub const sync_set = "\x1b[?2026h";
pub const sync_reset = "\x1b[?2026l";

// unicode
pub const unicode_set = "\x1b[?2027h";
pub const unicode_reset = "\x1b[?2027l";
pub const explicit_width = "\x1b]66;w={d};{s}\x1b\\";

// text sizing
pub const scaled_text = "\x1b]66;s={d}:w={d};{s}\x1b\\";
pub const scaled_text_with_fractions = "\x1b]66;s={d}:w={d}:n={d}:d={d}:v={d}:h={d};{s}\x1b\\";

// bracketed paste
pub const bp_set = "\x1b[?2004h";
pub const bp_reset = "\x1b[?2004l";
pub const bp_start = "\x1b[200~";
pub const bp_end = "\x1b[201~";

// color scheme updates
pub const color_scheme_request = "\x1b[?996n";
pub const color_scheme_set = "\x1b[?2031h";
pub const color_scheme_reset = "\x1b[?2031l";

// Key encoding
pub const csi_u_push = "\x1b[>{d}u";
pub const csi_u_pop = "\x1b[<u";

// Cursor
pub const home = "\x1b[H";
pub const cup = "\x1b[{d};{d}H";
pub const scroll_region = "\x1b[{d};{d}r";
pub const scroll_region_reset = "\x1b[r";
pub const scroll_up = "\x1b[{d}S";
pub const scroll_down = "\x1b[{d}T";
pub const hide_cursor = "\x1b[?25l";
pub const show_cursor = "\x1b[?25h";
pub const cursor_shape = "\x1b[{d} q";
pub const ri = "\x1bM";
pub const ind = "\n";
pub const cuf = "\x1b[{d}C";
pub const cub = "\x1b[{d}D";

// Multi Cursor
pub const secondary_cursors_rgb = "\x1b[>40;2:{d}:{d}:{d} q";
pub const reset_secondary_cursors = "\x1b[>0;4 q";
pub const show_secondary_cursor = "\x1b[>{d};2:{d}:{d} q";
pub const secondary_cursors_color_reset = "\x1b[>40;0 q";

// Erase
pub const erase_below_cursor = "\x1b[J";

// alt screen
pub const smcup = "\x1b[?1049h";
pub const rmcup = "\x1b[?1049l";

// sgr reset all
pub const sgr_reset = "\x1b[m";

// colors
pub const fg_base = "\x1b[3{d}m";
pub const fg_bright = "\x1b[9{d}m";
pub const bg_base = "\x1b[4{d}m";
pub const bg_bright = "\x1b[10{d}m";

pub const fg_reset = "\x1b[39m";
pub const bg_reset = "\x1b[49m";
pub const ul_reset = "\x1b[59m";
pub const fg_indexed = "\x1b[38:5:{d}m";
pub const bg_indexed = "\x1b[48:5:{d}m";
pub const ul_indexed = "\x1b[58:5:{d}m";
pub const fg_rgb = "\x1b[38:2:{d}:{d}:{d}m";
pub const bg_rgb = "\x1b[48:2:{d}:{d}:{d}m";
pub const ul_rgb = "\x1b[58:2:{d}:{d}:{d}m";
pub const fg_indexed_legacy = "\x1b[38;5;{d}m";
pub const bg_indexed_legacy = "\x1b[48;5;{d}m";
pub const ul_indexed_legacy = "\x1b[58;5;{d}m";
pub const fg_rgb_legacy = "\x1b[38;2;{d};{d};{d}m";
pub const bg_rgb_legacy = "\x1b[48;2;{d};{d};{d}m";
pub const ul_rgb_legacy = "\x1b[58;2;{d};{d};{d}m";
pub const ul_rgb_conpty = "\x1b[58:2::{d}:{d}:{d}m";

// Underlines
pub const ul_off = "\x1b[24m"; // NOTE: this could be \x1b[4:0m but is not as widely supported
pub const ul_single = "\x1b[4m";
pub const ul_double = "\x1b[4:2m";
pub const ul_curly = "\x1b[4:3m";
pub const ul_dotted = "\x1b[4:4m";
pub const ul_dashed = "\x1b[4:5m";

// Attributes
pub const bold_set = "\x1b[1m";
pub const dim_set = "\x1b[2m";
pub const italic_set = "\x1b[3m";
pub const blink_set = "\x1b[5m";
pub const reverse_set = "\x1b[7m";
pub const invisible_set = "\x1b[8m";
pub const strikethrough_set = "\x1b[9m";
pub const bold_dim_reset = "\x1b[22m";
pub const italic_reset = "\x1b[23m";
pub const blink_reset = "\x1b[25m";
pub const reverse_reset = "\x1b[27m";
pub const invisible_reset = "\x1b[28m";
pub const strikethrough_reset = "\x1b[29m";

pub const title_push = "\x1b[22;2t";
pub const title_pop = "\x1b[23;2t";

// OSC sequences
pub const osc2_set_title = "\x1b]2;{s}\x1b\\";
pub const osc7 = "\x1b]7;{f}\x1b\\";
pub const osc8 = "\x1b]8;{s};{s}\x1b\\";
pub const osc8_clear = "\x1b]8;;\x1b\\";
pub const osc9_notify = "\x1b]9;{s}\x1b\\";
pub const osc777_notify = "\x1b]777;notify;{s};{s}\x1b\\";
pub const osc7501_program_status = "\x1b]7501;state={s}"; // followed by :key=value pairs and ST
pub const osc22_mouse_shape = "\x1b]22;{s}\x1b\\";
pub const osc52_clipboard_copy = "\x1b]52;{c};"; // followed by base64 data and ST
pub const osc52_clipboard_request = "\x1b]52;{c};?\x1b\\";

// kitty clipboard protocol
pub const clipboard_paste_events_set = "\x1b[?5522h";
pub const clipboard_paste_events_reset = "\x1b[?5522l";

// Kitty graphics

// Color control sequences
pub const osc4_query = "\x1b]4;{d};?\x1b\\"; // color index {d}
pub const osc4_reset = "\x1b]104\x1b\\"; // this resets _all_ color indexes
pub const osc10_query = "\x1b]10;?\x1b\\"; // fg
pub const osc10_set = "\x1b]10;rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\"; // set default terminal fg
pub const osc10_reset = "\x1b]110\x1b\\"; // reset fg to terminal default
pub const osc11_query = "\x1b]11;?\x1b\\"; // bg
pub const osc11_set = "\x1b]11;rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\"; // set default terminal bg
pub const osc11_reset = "\x1b]111\x1b\\"; // reset bg to terminal default
pub const osc12_query = "\x1b]12;?\x1b\\"; // cursor color
pub const osc12_set = "\x1b]12;rgb:{x:0>2}{x:0>2}/{x:0>2}{x:0>2}/{x:0>2}{x:0>2}\x1b\\"; // set terminal cursor color
pub const osc12_reset = "\x1b]112\x1b\\"; // reset cursor to terminal default

test {
    std.testing.refAllDecls(@This());
}

test "kitty graphics query" {
    try std.testing.expectEqualStrings("\x1b_Gi=4294967295,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\", kitty_graphics_query);
}
