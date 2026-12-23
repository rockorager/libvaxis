//! The terminal's colors, learned from color reports

const std = @import("std");

const Cell = @import("Cell.zig");
const Color = Cell.Color;
const Style = Cell.Style;

const Palette = @This();

fg: ?[3]u8 = null,
bg: ?[3]u8 = null,
ansi: [16]?[3]u8 = @splat(null),

/// Where a color is used, which selects the terminal's default
pub const Role = enum { fg, bg };

/// Keeps a reported color. Ignores the cursor's color and indexes above 15.
pub fn record(self: *Palette, report: Color.Report) void {
    switch (report.kind) {
        .fg => self.fg = report.value,
        .bg => self.bg = report.value,
        .cursor => {},
        .index => |index| if (index < self.ansi.len) {
            self.ansi[index] = report.value;
        },
    }
}

/// Whether the default colors are known
pub fn canBlend(self: *const Palette) bool {
    return self.fg != null and self.bg != null;
}

/// The RGB value of a color, or null if the terminal hasn't reported it.
/// Indexes above 15 have their standard xterm colors.
pub fn resolve(self: *const Palette, color: Color, role: Role) ?[3]u8 {
    return switch (color) {
        .rgb => |rgb| rgb,
        .default => switch (role) {
            .fg => self.fg,
            .bg => self.bg,
        },
        .index => |index| if (index < self.ansi.len) self.ansi[index] else xtermColor(index),
    };
}

fn xtermColor(index: u8) [3]u8 {
    if (index >= 232) return @splat(8 + (index - 232) * 10);
    const levels = [_]u8{ 0, 95, 135, 175, 215, 255 };
    const cube = index - 16;
    return .{ levels[cube / 36], levels[cube / 6 % 6], levels[cube % 6] };
}

/// The color between two others. `amount` goes from 0, for `from`, to 1, for `to`.
pub fn blend(from: [3]u8, to: [3]u8, amount: f32) [3]u8 {
    var out: [3]u8 = undefined;
    for (&out, from, to) |*channel, a, b| {
        const start: f32 = @floatFromInt(a);
        const end: f32 = @floatFromInt(b);
        channel.* = @intFromFloat(@round(std.math.lerp(start, end, std.math.clamp(amount, 0, 1))));
    }
    return out;
}

/// The style with `reverse` and `dim` applied to its colors, or null if it needs an unknown color
pub fn flatten(self: *const Palette, style: Style) ?Style {
    var flat = style;
    flat.reverse = false;
    flat.dim = false;
    if (style.reverse) {
        flat.fg = .{ .rgb = self.resolve(style.bg, .bg) orelse return null };
        flat.bg = .{ .rgb = self.resolve(style.fg, .fg) orelse return null };
    }
    if (style.dim) {
        const fg = self.resolve(flat.fg, .fg) orelse return null;
        const bg = self.resolve(flat.bg, .bg) orelse return null;
        flat.fg = .{ .rgb = blend(bg, fg, 0.5) };
    }
    return flat;
}

/// Blends a style's colors with a background color. `opacity` goes from 0 to 1. Returns null if a
/// color is unknown.
pub fn fade(self: *const Palette, style: Style, base: Color, opacity: f32) ?Style {
    var faded = self.flatten(style) orelse return null;
    faded.fg = self.mix(base, .bg, faded.fg, .fg, opacity) orelse return null;
    faded.bg = self.mix(base, .bg, faded.bg, .bg, opacity) orelse return null;
    if (faded.ul != .default) faded.ul = self.mix(base, .bg, faded.ul, .fg, opacity) orelse return null;
    return faded;
}

/// Like `blend`, but keeps a color blended with itself, so a default background stays default
pub fn mix(self: *const Palette, from: Color, from_role: Role, to: Color, to_role: Role, amount: f32) ?Color {
    if (from_role == to_role and from.eql(to)) return to;
    const a = self.resolve(from, from_role) orelse return null;
    const b = self.resolve(to, to_role) orelse return null;
    return .{ .rgb = blend(a, b, amount) };
}

test "resolve" {
    var palette: Palette = .{};
    try std.testing.expectEqual(null, palette.resolve(.default, .fg));
    try std.testing.expectEqual(null, palette.resolve(.{ .index = 1 }, .fg));
    try std.testing.expect(!palette.canBlend());
    palette.record(.{ .kind = .fg, .value = .{ 200, 200, 200 } });
    try std.testing.expect(!palette.canBlend());
    palette.record(.{ .kind = .bg, .value = .{ 10, 10, 10 } });
    palette.record(.{ .kind = .{ .index = 1 }, .value = .{ 255, 0, 0 } });
    palette.record(.{ .kind = .{ .index = 20 }, .value = .{ 1, 2, 3 } });
    palette.record(.{ .kind = .cursor, .value = .{ 1, 2, 3 } });
    try std.testing.expect(palette.canBlend());
    for ([_]struct { Color, Role, [3]u8 }{
        .{ .default, .fg, .{ 200, 200, 200 } },
        .{ .default, .bg, .{ 10, 10, 10 } },
        .{ .{ .rgb = .{ 1, 2, 3 } }, .fg, .{ 1, 2, 3 } },
        .{ .{ .index = 1 }, .bg, .{ 255, 0, 0 } },
        .{ .{ .index = 16 }, .fg, .{ 0, 0, 0 } },
        .{ .{ .index = 110 }, .fg, .{ 135, 175, 215 } },
        .{ .{ .index = 231 }, .fg, .{ 255, 255, 255 } },
        .{ .{ .index = 232 }, .fg, .{ 8, 8, 8 } },
        .{ .{ .index = 255 }, .fg, .{ 238, 238, 238 } },
    }) |case| try std.testing.expectEqual(case[2], palette.resolve(case[0], case[1]).?);
}

test "flatten: reverse and dim become colors" {
    const palette: Palette = .{ .fg = .{ 200, 200, 200 }, .bg = .{ 0, 0, 0 } };
    const red: Color = .{ .rgb = .{ 200, 0, 0 } };
    for ([_]struct { Style, Style }{
        // Default colors stay default, as a terminal can draw them translucent
        .{ .{ .bold = true }, .{ .bold = true } },
        .{ .{ .fg = red, .reverse = true }, .{ .fg = .{ .rgb = .{ 0, 0, 0 } }, .bg = red } },
        .{ .{ .dim = true }, .{ .fg = .{ .rgb = .{ 100, 100, 100 } } } },
    }) |case| try std.testing.expectEqualDeep(case[1], palette.flatten(case[0]).?);
    try std.testing.expectEqual(null, (Palette{}).flatten(.{ .reverse = true }));
}

test "fade: blends a style with a color" {
    const palette: Palette = .{ .fg = .{ 200, 200, 200 }, .bg = .{ 0, 0, 0 } };
    const style: Style = .{ .fg = .{ .rgb = .{ 100, 200, 0 } }, .ul = .{ .rgb = .{ 40, 0, 0 } }, .italic = true };
    for ([_]struct { f32, [3]u8, [3]u8 }{
        .{ 0, .{ 0, 0, 0 }, .{ 0, 0, 0 } },
        .{ 0.25, .{ 25, 50, 0 }, .{ 10, 0, 0 } },
        .{ 1, .{ 100, 200, 0 }, .{ 40, 0, 0 } },
        .{ 1.5, .{ 100, 200, 0 }, .{ 40, 0, 0 } },
        .{ -1, .{ 0, 0, 0 }, .{ 0, 0, 0 } },
    }) |case| {
        const faded = palette.fade(style, .default, case[0]).?;
        try std.testing.expectEqual(Color{ .rgb = case[1] }, faded.fg);
        try std.testing.expectEqual(Color{ .rgb = case[2] }, faded.ul);
        try std.testing.expectEqual(Color.default, faded.bg);
        try std.testing.expect(faded.italic);
    }
    try std.testing.expectEqual(null, palette.fade(.{ .fg = .{ .index = 1 } }, .default, 0.5));
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
