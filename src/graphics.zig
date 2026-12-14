//! Image protocols

const std = @import("std");

pub const kitty = @import("graphics/kitty.zig");

test {
    std.testing.refAllDecls(@This());
}
