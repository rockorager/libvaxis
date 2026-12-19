/// A mouse event
pub const Mouse = @This();

pub const Shape = enum {
    default,
    text,
    pointer,
    help,
    progress,
    wait,
    @"ew-resize",
    @"ns-resize",
    cell,
    grab,
    grabbing,
    move,
};

pub const Button = enum(u8) {
    left,
    middle,
    right,
    none,
    wheel_up = 64,
    wheel_down = 65,
    wheel_right = 66,
    wheel_left = 67,
    button_8 = 128,
    button_9 = 129,
    button_10 = 130,
    button_11 = 131,
};

pub const Modifiers = packed struct(u3) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
};

pub const Type = enum {
    press,
    release,
    motion,
    drag,
};

col: i16,
row: i16,
xoffset: u16 = 0,
yoffset: u16 = 0,
button: Button,
mods: Modifiers,
type: Type,

/// Legacy release reports omit the button. Match them to the held button.
pub fn releases(self: Mouse, held: Button) bool {
    return self.type == .release and (self.button == held or self.button == .none);
}

test "releases matches an explicit or unspecified release only" {
    const std = @import("std");
    var mouse: Mouse = .{ .type = .release, .button = .none, .mods = .{}, .col = 0, .row = 0 };
    try std.testing.expect(mouse.releases(.left));
    mouse.button = .right;
    try std.testing.expect(!mouse.releases(.left));
    try std.testing.expect(mouse.releases(.right));
    mouse.type = .drag;
    try std.testing.expect(!mouse.releases(.right));
}

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
}
