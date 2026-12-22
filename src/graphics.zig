//! Image protocols

const std = @import("std");

pub const kitty = @import("graphics/kitty.zig");
pub const ImageCache = @import("graphics/ImageCache.zig");

test {
    std.testing.refAllDecls(@This());
}
