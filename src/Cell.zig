const std = @import("std");

char: Character = .{},
style: Style = .{},
link: Hyperlink = .{},
/// Draws nothing, so the text and images below stay visible. In a vxfw surface, this needs
/// `Surface.transparent`.
transparent: bool = false,
default: bool = false,
/// Set to true if this cell is the last cell printed in a row before wrap. Vaxis will determine if
/// it should rely on the terminal's autowrap feature which can help with primary screen resizes
wrapped: bool = false,
scale: Scale = .{},

/// Segment is a contiguous run of text that has a constant style
pub const Segment = struct {
    text: []const u8,
    style: Style = .{},
    link: Hyperlink = .{},
};

pub const Character = struct {
    grapheme: []const u8 = " ",
    /// width should only be provided when the application is sure the terminal
    /// will measure the same width. This can be ensure by using the gwidth method
    /// included in libvaxis. If width is 0, libvaxis will measure the glyph at
    /// render time
    width: u8 = 1,
};

pub const CursorShape = enum {
    default,
    block_blink,
    block,
    underline_blink,
    underline,
    beam_blink,
    beam,
};

pub const Hyperlink = struct {
    uri: []const u8 = "",
    /// ie "id=app-1234"
    params: []const u8 = "",
};

pub const Scale = packed struct {
    scale: u3 = 1,
    // The spec allows up to 15, but we limit to 7
    numerator: u4 = 1,
    // The spec allows up to 15, but we limit to 7
    denominator: u4 = 1,
    vertical_alignment: enum(u2) {
        top = 0,
        bottom = 1,
        center = 2,
    } = .top,
    horizontal_alignment: enum(u2) {
        left = 0,
        right = 1,
        center = 2,
    } = .left,

    pub fn eql(self: Scale, other: Scale) bool {
        const a_scale: u15 = @bitCast(self);
        const b_scale: u15 = @bitCast(other);
        return a_scale == b_scale;
    }
};

pub const Style = struct {
    pub const Underline = enum {
        off,
        single,
        double,
        curly,
        dotted,
        dashed,
    };

    fg: Color = .default,
    bg: Color = .default,
    ul: Color = .default,
    ul_style: Underline = .off,

    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    blink: bool = false,
    reverse: bool = false,
    invisible: bool = false,
    strikethrough: bool = false,

    pub fn eql(a: Style, b: Style) bool {
        // ziglint-ignore: Z032 -- public name
        const SGRBits = packed struct {
            bold: bool,
            dim: bool,
            italic: bool,
            blink: bool,
            reverse: bool,
            invisible: bool,
            strikethrough: bool,
        };
        const a_sgr: SGRBits = .{
            .bold = a.bold,
            .dim = a.dim,
            .italic = a.italic,
            .blink = a.blink,
            .reverse = a.reverse,
            .invisible = a.invisible,
            .strikethrough = a.strikethrough,
        };
        const b_sgr: SGRBits = .{
            .bold = b.bold,
            .dim = b.dim,
            .italic = b.italic,
            .blink = b.blink,
            .reverse = b.reverse,
            .invisible = b.invisible,
            .strikethrough = b.strikethrough,
        };
        return a_sgr == b_sgr and
            Color.eql(a.fg, b.fg) and
            Color.eql(a.bg, b.bg) and
            Color.eql(a.ul, b.ul) and
            a.ul_style == b.ul_style;
    }
};

pub const Color = union(enum) {
    default,
    index: u8,
    rgb: [3]u8,

    pub const Kind = union(enum) {
        fg,
        bg,
        cursor,
        index: u8,
    };

    /// Returned when querying a color from the terminal
    pub const Report = struct {
        kind: Kind,
        value: [3]u8,
    };

    pub const Scheme = enum {
        dark,
        light,
    };

    pub fn eql(a: Color, b: Color) bool {
        switch (a) {
            .default => return b == .default,
            .index => |a_idx| {
                switch (b) {
                    .index => |b_idx| return a_idx == b_idx,
                    else => return false,
                }
            },
            .rgb => |a_rgb| {
                switch (b) {
                    .rgb => |b_rgb| return a_rgb[0] == b_rgb[0] and
                        a_rgb[1] == b_rgb[1] and
                        a_rgb[2] == b_rgb[2],
                    else => return false,
                }
            },
        }
    }

    pub fn rgbFromUint(val: u24) Color {
        const r_bits = val & 0b11111111_00000000_00000000;
        const g_bits = val & 0b00000000_11111111_00000000;
        const b_bits = val & 0b00000000_00000000_11111111;
        const rgb = [_]u8{
            @truncate(r_bits >> 16),
            @truncate(g_bits >> 8),
            @truncate(b_bits),
        };
        return .{ .rgb = rgb };
    }

    /// parse an XParseColor-style rgb specification into an rgb Color. The spec
    /// is of the form: rgb:rrrr/gggg/bbbb. Generally, the high two bits will always
    /// be the same as the low two bits.
    pub fn rgbFromSpec(spec: []const u8) !Color {
        var iter = std.mem.splitScalar(u8, spec, ':');
        const prefix = iter.next() orelse return error.InvalidColorSpec;
        if (!std.mem.eql(u8, "rgb", prefix)) return error.InvalidColorSpec;

        const spec_str = iter.next() orelse return error.InvalidColorSpec;

        var spec_iter = std.mem.splitScalar(u8, spec_str, '/');

        const r = try channelFromSpec(spec_iter.next() orelse return error.InvalidColorSpec);
        const g = try channelFromSpec(spec_iter.next() orelse return error.InvalidColorSpec);
        const b = try channelFromSpec(spec_iter.next() orelse return error.InvalidColorSpec);

        return .{
            .rgb = [_]u8{ r, g, b },
        };
    }

    /// Returns the top 8 bits of a channel of 1 to 4 hex digits
    fn channelFromSpec(raw: []const u8) !u8 {
        if (raw.len == 0 or raw.len > 4) return error.InvalidColorSpec;
        const value = std.fmt.parseUnsigned(u16, raw, 16) catch return error.InvalidColorSpec;
        return switch (raw.len) {
            1 => @intCast(value * 0x11),
            2 => @intCast(value),
            3 => @intCast(value >> 4),
            4 => @intCast(value >> 8),
            else => unreachable,
        };
    }

    test "rgbFromSpec" {
        for ([_]struct { []const u8, [3]u8 }{
            .{ "rgb:aaaa/bbbb/cccc", .{ 0xaa, 0xbb, 0xcc } },
            .{ "rgb:8000/4000/ff00", .{ 0x80, 0x40, 0xff } },
            .{ "rgb:fff/800/000", .{ 0xff, 0x80, 0x00 } },
            .{ "rgb:ff/80/00", .{ 0xff, 0x80, 0x00 } },
            .{ "rgb:f/8/0", .{ 0xff, 0x88, 0x00 } },
        }) |case| {
            try std.testing.expectEqual(Color{ .rgb = case[1] }, try rgbFromSpec(case[0]));
        }
        for ([_][]const u8{ "rgb:12345/0/0", "rgb:/0/0", "rgb:0/0", "rgb:g/0/0" }) |spec| {
            try std.testing.expectError(error.InvalidColorSpec, rgbFromSpec(spec));
        }
    }
};

test {
    std.testing.refAllDecls(@This());
}
