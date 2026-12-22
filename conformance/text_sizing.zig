//! Kitty text sizing protocol checks
//! (https://sw.kovidgoyal.net/kitty/text-sizing-protocol/)

const std = @import("std");
const vaxis = @import("vaxis");
const harness = @import("harness.zig");

const Harness = harness.Harness;
const Result = harness.Result;
const Cell = vaxis.Cell;

pub fn main(init: std.process.Init) !u8 {
    return harness.run(init, &checks);
}

const checks = [_]harness.Check{
    .{ .name = "detect_width", .run = detectWidth },
    .{ .name = "detect_scale", .run = detectScale },
    .{ .name = "width_advance", .run = widthAdvance },
    .{ .name = "scale_advance", .run = scaleAdvance },
    .{ .name = "scale_width_advance", .run = scaleWidthAdvance },
    .{ .name = "text_advance", .run = textAdvance },
    .{ .name = "fraction_advance", .run = fractionAdvance },
    .{ .name = "wrap_at_edge", .run = wrapAtEdge },
    .{ .name = "write_lower_row", .run = writeLowerRow },
    .{ .name = "render_shows_scaled", .run = renderShowsScaled },
    .{ .name = "render_hides_covered", .run = renderHidesCovered },
    .{ .name = "render_redraws_uncovered", .run = renderRedrawsUncovered },
    .{ .name = "render_edge_plain", .run = renderEdgePlain },
    .{ .name = "render_alignment", .run = renderAlignment },
};

const no_width: Result = .{ .skip = "no explicit width" };
const no_scale: Result = .{ .skip = "no scaled text" };

fn detectWidth(h: *Harness) !Result {
    return if (h.vx.caps.explicit_width) .pass else no_width;
}

fn detectScale(h: *Harness) !Result {
    return if (h.vx.caps.scaled_text) .pass else no_scale;
}

/// Clears the screen, writes `seq` at the zero-based `row` and `col`, and
/// checks where the cursor ends up
fn expectCursor(h: *Harness, row: u16, col: u16, seq: []const u8, want: vaxis.Screen.Cursor) !Result {
    // vaxis no longer knows what the screen shows
    defer h.vx.queueRefresh();
    const w = h.writer();
    try w.print("\x1b[2J\x1b[{d};{d}H{s}", .{ row + 1, col + 1, seq });
    const got = try h.cursorPosition() orelse return .{ .fail = "no cursor position report" };
    if (got.row == want.row and got.col == want.col) return .pass;
    return .{ .fail = try std.fmt.allocPrint(
        h.arena,
        "want cursor at row {d}, column {d}, got row {d}, column {d}",
        .{ want.row, want.col, got.row, got.col },
    ) };
}

fn widthAdvance(h: *Harness) !Result {
    if (!h.vx.caps.explicit_width) return no_width;
    return expectCursor(h, 0, 0, "\x1b]66;w=3;A\x1b\\", .{ .row = 0, .col = 3 });
}

fn scaleAdvance(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    return expectCursor(h, 0, 0, "\x1b]66;s=2;A\x1b\\", .{ .row = 0, .col = 2 });
}

fn scaleWidthAdvance(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    return expectCursor(h, 0, 0, "\x1b]66;s=2:w=2;A\x1b\\", .{ .row = 0, .col = 4 });
}

/// Without a width, each character takes its own scaled cells
fn textAdvance(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    return expectCursor(h, 0, 0, "\x1b]66;s=2;abc\x1b\\", .{ .row = 0, .col = 6 });
}

/// A fractional scale doesn't change the cells the text takes
fn fractionAdvance(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    return expectCursor(h, 0, 0, "\x1b]66;s=2:w=1:n=1:d=2;A\x1b\\", .{ .row = 0, .col = 2 });
}

/// With autowrap, a block that doesn't fit on the line goes to the start
/// of the next one
fn wrapAtEdge(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    const last = h.vx.screen.width - 1;
    return expectCursor(h, 0, last, "\x1b[?7h\x1b]66;s=2;A\x1b\\", .{ .row = 1, .col = 2 });
}

/// Text written into a block's lower row goes after the block
fn writeLowerRow(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    return expectCursor(h, 0, 0, "\x1b]66;s=2;A\x1b\\\x1b[2;1Hx", .{ .row = 1, .col = 3 });
}

fn scaled(grapheme: []const u8, scale: Cell.Scale) Cell {
    return .{ .char = .{ .grapheme = grapheme, .width = 1 }, .scale = scale };
}

fn plain(grapheme: []const u8) Cell {
    return .{ .char = .{ .grapheme = grapheme, .width = 1 } };
}

fn renderShowsScaled(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    const win = h.vx.window();
    for ("Big", 0..) |_, i| {
        const col: u16 = @intCast(i * 2);
        win.writeCell(col, 0, scaled("Big"[i .. i + 1], .{ .scale = 2 }));
    }
    win.writeCell(6, 1, plain("."));
    const seen = try h.confirm("Is \"Big\" at double size in the top-left corner, followed by a small dot? [y/n]");
    return if (seen) .pass else .{ .fail = "not seen" };
}

/// Cells under scaled text stay hidden on later frames
fn renderHidesCovered(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    const win = h.vx.window();
    win.writeCell(0, 0, scaled("A", .{ .scale = 2 }));
    try h.vx.render(h.writer());
    win.writeCell(1, 0, plain("x"));
    win.writeCell(0, 1, plain("x"));
    win.writeCell(1, 1, plain("x"));
    const seen = try h.confirm("Is there a whole double-size A in the top-left corner, with no x on it? [y/n]");
    return if (seen) .pass else .{ .fail = "not seen" };
}

/// Cells come back once the scaled text over them goes away
fn renderRedrawsUncovered(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    const win = h.vx.window();
    win.writeCell(0, 0, scaled("A", .{ .scale = 2 }));
    win.writeCell(1, 1, plain("x"));
    try h.vx.render(h.writer());
    win.clear();
    win.writeCell(1, 1, plain("x"));
    const seen = try h.confirm("Is there one normal-size x, on the second row and second column, and no A? [y/n]");
    return if (seen) .pass else .{ .fail = "not seen" };
}

/// Scaled text that doesn't fit on the line is drawn plainly
fn renderEdgePlain(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    const win = h.vx.window();
    win.writeCell(win.width - 1, 0, scaled("Z", .{ .scale = 2 }));
    const seen = try h.confirm(
        "Is there a normal-size Z at the right end of the top row, " ++
            "and nothing on the second row? [y/n]",
    );
    return if (seen) .pass else .{ .fail = "not seen" };
}

fn renderAlignment(h: *Harness) !Result {
    if (!h.vx.caps.scaled_text) return no_scale;
    const win = h.vx.window();
    const block: vaxis.Style = .{ .bg = .{ .index = 4 } };
    const aligns = [_]@FieldType(Cell.Scale, "horizontal_alignment"){ .left, .center, .right };
    for (aligns, 0..) |a, i| {
        var cell = scaled(
            "x",
            .{ .scale = 2, .numerator = 1, .denominator = 2, .vertical_alignment = .center, .horizontal_alignment = a },
        );
        cell.style = block;
        win.writeCell(@intCast(i * 3), 0, cell);
    }
    const seen = try h.confirm(
        "Three blue squares with a small x: centered vertically, " ++
            "and at the left, center and right? [y/n]",
    );
    return if (seen) .pass else .{ .fail = "not seen" };
}
