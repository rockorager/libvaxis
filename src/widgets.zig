//! Specialized TUI Widgets

const std = @import("std");

pub const alignment = @import("widgets/alignment.zig");
pub const CodeView = @import("widgets/CodeView.zig");
pub const LineNumbers = @import("widgets/LineNumbers.zig");
pub const Scrollbar = @import("widgets/Scrollbar.zig");
pub const ScrollView = @import("widgets/ScrollView.zig");
pub const Table = @import("widgets/table.zig");
pub const Terminal = @import("widgets/terminal/Terminal.zig");
pub const TextInput = @import("widgets/TextInput.zig");
pub const TextView = @import("widgets/TextView.zig");
pub const View = @import("widgets/View.zig");

test {
    std.testing.refAllDecls(@This());
}
