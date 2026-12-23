//! Kitty graphics protocol checks
//! (https://sw.kovidgoyal.net/kitty/graphics-protocol/)

const std = @import("std");

const vaxis = @import("vaxis");
const kitty = vaxis.graphics.kitty;

const harness = @import("harness.zig");
const Harness = harness.Harness;
const Result = harness.Result;

pub fn main(init: std.process.Init) !u8 {
    return harness.run(init, &checks);
}

const checks = [_]harness.Check{
    .{ .name = "detect", .run = detect },
    .{ .name = "feature_query", .run = featureQuery },
    .{ .name = "reply_ok", .run = replyOk },
    .{ .name = "quiet_levels", .run = quietLevels },
    .{ .name = "transmit_rgb", .run = transmitRgb },
    .{ .name = "transmit_rgba", .run = transmitRgba },
    .{ .name = "transmit_png", .run = transmitPng },
    .{ .name = "transmit_chunked", .run = transmitChunked },
    .{ .name = "transmit_file", .run = transmitFile },
    .{ .name = "transmit_temp_file", .run = transmitTempFile },
    .{ .name = "transmit_corrupt_png", .run = transmitCorruptPng },
    .{ .name = "transmit_compressed", .run = transmitCompressed },
    .{ .name = "transmit_compressed_png", .run = transmitCompressedPng },
    .{ .name = "transmit_region", .run = transmitRegion },
    .{ .name = "transmit_transient", .run = transmitTransient },
    .{ .name = "transmit_number", .run = transmitNumber },
    .{ .name = "free", .run = free },
    .{ .name = "render_is_quiet", .run = renderIsQuiet },
    .{ .name = "render_reports_missing_image", .run = renderReportsMissingImage },
    .{ .name = "tracking_resends_missing_image", .run = trackingResendsMissingImage },
    .{ .name = "render_shows_image", .run = renderShowsImage },
    .{ .name = "render_moves_image", .run = renderMovesImage },
    .{ .name = "placeholder_shows_image", .run = placeholderShowsImage },
    .{ .name = "placeholder_clips_image", .run = placeholderClipsImage },
    .{ .name = "placeholder_deletes_unused", .run = placeholderDeletesUnused },
    .{ .name = "frame_add", .run = frameAdd },
    .{ .name = "frame_missing_base", .run = frameMissingBase },
    .{ .name = "frame_too_large", .run = frameTooLarge },
    .{ .name = "animate_missing_image", .run = animateMissingImage },
    .{ .name = "compose_missing_frame", .run = composeMissingFrame },
    .{ .name = "compose_out_of_bounds", .run = composeOutOfBounds },
    .{ .name = "animation_plays", .run = animationPlays },
    .{ .name = "animation_stops", .run = animationStops },
    .{ .name = "animated_image_replies", .run = animatedImageReplies },
    .{ .name = "animated_image_stops_on_last", .run = animatedImageStopsOnLast },
    .{ .name = "animated_image_restarts", .run = animatedImageRestarts },
    .{ .name = "animated_image_placements", .run = animatedImagePlacements },
    .{ .name = "animated_image_placeholder", .run = animatedImagePlaceholder },
    .{ .name = "compose_shows_rect", .run = composeShowsRect },
    .{ .name = "relative_no_parent", .run = relativeNoParent },
    .{ .name = "relative_cycle", .run = relativeCycle },
    .{ .name = "relative_depth", .run = relativeDepth },
    .{ .name = "relative_virtual_child", .run = relativeVirtualChild },
    .{ .name = "relative_follows_placeholder", .run = relativeFollowsPlaceholder },
    .{ .name = "delete_keeps_data", .run = deleteKeepsData },
    .{ .name = "delete_range", .run = deleteRange },
    .{ .name = "delete_selectors", .run = deleteSelectors },
};

const no_graphics: Result = .{ .skip = "no kitty graphics" };

/// Ids the checks use in raw commands, far from the ones vaxis hands out
const raw_id = 0x4000_0000;

const png = @embedFile("vaxis.png");

fn detect(h: *Harness) !Result {
    return if (h.vx.caps.kitty_graphics) .pass else no_graphics;
}

fn featureQuery(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    if (h.vx.caps.kitty_graphics_features_guessed)
        return .{ .skip = "no feature query replies, so vaxis assumes kitty 0.28's features" };
    var names: std.ArrayList(u8) = .empty;
    inline for (@typeInfo(kitty.Features).@"struct".field_names) |name| {
        if (@field(h.vx.caps.kitty_graphics_features, name)) {
            if (names.items.len > 0) try names.append(h.arena, ' ');
            try names.appendSlice(h.arena, name);
        }
    }
    return .{ .note = if (names.items.len > 0) names.items else "none" };
}

fn replyOk(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const cmd: kitty.Command = .{
        .tmux = h.vx.tmux,
        .op = .{ .transmit = .{ .format = .rgb, .width = 1, .height = 1 } },
        .image_id = raw_id,
    };
    try cmd.write(h.writer(), "AAAA");
    defer h.vx.freeImage(h.writer(), raw_id);
    return expectReplies(h, &.{.{ .image_id = raw_id }});
}

fn quietLevels(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const missing: kitty.Status = .{ .image_id = raw_id + 1, .err = .not_found };
    for ([_]kitty.Quiet{ .none, .ok, .all }) |quiet| {
        const cmd: kitty.Command = .{
            .tmux = h.vx.tmux,
            .op = .{ .place = .{} },
            .image_id = missing.image_id,
            .quiet = quiet,
        };
        try cmd.write(h.writer(), null);
        const result = try expectReplies(h, if (quiet == .all) &.{} else &.{missing});
        if (result != .pass) return .{ .fail = try h.arena.print(
            "q={d}: {s}",
            .{ @backingInt(quiet), result.fail },
        ) };
    }
    return .pass;
}

fn transmitRgb(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const pixels: [4 * 4 * 3]u8 = @splat(0x80);
    const img = try h.vx.transmitImage(h.arena, h.writer(), &pixels, 4, 4, .rgb);
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

fn transmitRgba(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const pixels: [4 * 4 * 4]u8 = @splat(0x80);
    const img = try h.vx.transmitImage(h.arena, h.writer(), &pixels, 4, 4, .rgba);
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

fn transmitPng(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try h.vx.loadImage(h.arena, h.writer(), .{ .mem = png });
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

fn transmitChunked(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    // 16384 bytes, which is 21848 bytes of base64 in 6 chunks
    const pixels: [64 * 64 * 4]u8 = @splat(0x80);
    const img = try h.vx.transmitImage(h.arena, h.writer(), &pixels, 64, 64, .rgba);
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

fn transmitFile(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const path = "/tmp/vaxis-conformance.rgba";
    const pixels: [4 * 4 * 4]u8 = @splat(0x80);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = &pixels });
    defer std.Io.Dir.deleteFileAbsolute(h.io, path) catch {};
    const img = try h.vx.transmitLocalImagePath(h.arena, h.writer(), path, 4, 4, .file, .rgba);
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

fn transmitTempFile(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    // The terminal deletes a temporary file only when its name has this
    const path = "/tmp/vaxis-conformance-tty-graphics-protocol.rgba";
    const pixels: [4 * 4 * 4]u8 = @splat(0x80);
    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = &pixels });
    const img = try h.vx.transmitLocalImagePath(h.arena, h.writer(), path, 4, 4, .temp_file, .rgba);
    defer h.vx.freeImage(h.writer(), img.id);
    const result = try expectReplies(h, &.{});
    if (result != .pass) return result;
    std.Io.Dir.cwd().access(h.io, path, .{}) catch return .pass;
    // ziglint-ignore: Z026 -- the terminal may have deleted the file
    std.Io.Dir.deleteFileAbsolute(h.io, path) catch {};
    return .{ .fail = "the terminal did not delete the file" };
}

fn transmitCorruptPng(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try h.vx.transmitImage(h.arena, h.writer(), "\x89PNG\r\n\x1a\nnot really", 1, 1, .png);
    defer h.vx.freeImage(h.writer(), img.id);
    const replies = try graphicsReplies(h);
    if (replies.len == 1 and replies[0].image_id == img.id and replies[0].err != null) return .pass;
    return .{ .fail = try h.arena.print(
        "want one error for i={d}, got {f}",
        .{ img.id, fmtReplies(replies) },
    ) };
}

fn transmitCompressed(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const pixels: [64 * 64 * 4]u8 = @splat(0x80);
    const img = try h.vx.transmit(
        h.arena,
        h.writer(),
        .{ .bytes = &pixels },
        .{ .format = .rgba, .width = 64, .height = 64, .compress = true },
    );
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

fn transmitCompressedPng(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try h.vx.transmit(
        h.arena,
        h.writer(),
        .{ .bytes = png },
        .{ .format = .png, .width = 0, .height = 0, .compress = true },
    );
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

/// Sends the pixels from the middle of a file, then asks for 4 bytes too few
fn transmitRegion(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    // A temporary file, since some terminals refuse plain files
    const path = "/tmp/vaxis-conformance-region-tty-graphics-protocol.bin";
    const padding: [16]u8 = @splat(0xff);
    const pixels: [4 * 4 * 4]u8 = @splat(0x80);
    const data = padding ++ pixels ++ padding;
    defer std.Io.Dir.deleteFileAbsolute(h.io, path) catch {};
    const opts: vaxis.Vaxis.TransmitOptions = .{ .format = .rgba, .width = 4, .height = 4 };

    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = &data });
    const whole = try h.vx.transmit(
        h.arena,
        h.writer(),
        .{ .temp_file = .{ .path = path, .size = pixels.len, .offset = padding.len } },
        opts,
    );
    defer h.vx.freeImage(h.writer(), whole.id);
    const result = try expectReplies(h, &.{});
    if (result != .pass) return result;

    try std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = &data });
    const short = try h.vx.transmit(
        h.arena,
        h.writer(),
        .{ .temp_file = .{ .path = path, .size = pixels.len - 4, .offset = padding.len } },
        opts,
    );
    defer h.vx.freeImage(h.writer(), short.id);
    const replies = try graphicsReplies(h);
    if (replies.len == 1 and replies[0].image_id == short.id and replies[0].err != null) return .pass;
    return .{ .fail = try h.arena.print(
        "want one error for a short read of i={d}, got {f}",
        .{ short.id, fmtReplies(replies) },
    ) };
}

fn transmitTransient(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    if (!h.vx.caps.kitty_graphics_features.transient_hint) return .{ .skip = "transient_hint is disabled" };
    const pixels: [4 * 4 * 4]u8 = @splat(0x80);
    const img = try h.vx.transmit(
        h.arena,
        h.writer(),
        .{ .bytes = &pixels },
        .{ .format = .rgba, .width = 4, .height = 4, .transient = true },
    );
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

fn transmitNumber(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const pixels: [4 * 4 * 4]u8 = @splat(0x80);
    var img = try h.vx.transmit(
        h.arena,
        h.writer(),
        .{ .bytes = &pixels },
        .{ .format = .rgba, .width = 4, .height = 4, .number = 13 },
    );
    const replies = try graphicsReplies(h);
    for (replies) |reply| _ = img.resolve(reply);
    if (img.id == 0) return .{ .fail = try h.arena.print(
        "want a reply with I=13, got {f}",
        .{fmtReplies(replies)},
    ) };
    h.vx.freeImage(h.writer(), img.id);
    if (replies.len != 1) return .{ .fail = try h.arena.print(
        "want one reply, got {f}",
        .{fmtReplies(replies)},
    ) };
    return .pass;
}

fn free(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const pixels: [4 * 4 * 4]u8 = @splat(0x80);
    const img = try h.vx.transmitImage(h.arena, h.writer(), &pixels, 4, 4, .rgba);
    h.vx.freeImage(h.writer(), img.id);
    const cmd: kitty.Command = .{ .tmux = h.vx.tmux, .op = .{ .place = .{} }, .image_id = img.id };
    try cmd.write(h.writer(), null);
    return expectReplies(h, &.{.{ .image_id = img.id, .err = .not_found }});
}

fn renderIsQuiet(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    _ = try h.sync();
    const win = h.vx.window();
    for (0..3) |i| try img.draw(win.child(.{ .x_off = @intCast(i * 4), .width = 4, .height = 2 }), .{});
    try h.vx.render(h.writer());
    return expectReplies(h, &.{});
}

/// A terminal can evict an image that vaxis still draws
fn renderReportsMissingImage(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try transmitSquare(h);
    h.vx.freeImage(h.writer(), img.id);
    _ = try h.sync();
    const win = h.vx.window();
    for (0..3) |i| try img.draw(win.child(.{ .x_off = @intCast(i * 4), .width = 4, .height = 2 }), .{});
    try h.vx.render(h.writer());
    const replies = try graphicsReplies(h);
    if (replies.len != 1 or replies[0].image_id != img.id or replies[0].err != .not_found)
        return .{ .fail = try h.arena.print("want one ENOENT, got {f}", .{fmtReplies(replies)}) };
    return .pass;
}

fn trackingResendsMissingImage(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const id = try h.vx.reserveImageId(h.gpa);
    defer h.vx.releaseImageId(id);
    defer h.vx.freeImage(h.writer(), id);
    const opts: vaxis.Vaxis.TransmitOptions = .{ .format = .rgb, .width = 1, .height = 1, .id = id, .batch = true };
    const img = try h.vx.transmit(h.arena, h.writer(), .{ .base64 = "AAAA" }, opts);

    // A raw delete stands in for an eviction, which vaxis can't see either
    const evict: kitty.Command = .{
        .tmux = h.vx.tmux,
        .op = .{ .delete = .{ .target = .image, .free = true } },
        .image_id = id,
        .quiet = .all,
    };
    try evict.write(h.writer(), null);
    try img.draw(h.vx.window().child(.{ .width = 4, .height = 2 }), .{});
    if (h.vx.missingImages().len != 0) return .{ .fail = "listed a sent image" };
    try h.vx.render(h.writer());

    const replies = try graphicsReplies(h);
    if (replies.len != 1 or !h.vx.handleGraphicsReply(replies[0]))
        return .{ .fail = try h.arena.print("want one ENOENT, got {f}", .{fmtReplies(replies)}) };
    if (!std.mem.eql(u32, h.vx.missingImages(), &.{id})) return .{ .fail = "didn't list the missing image" };
    _ = try h.vx.transmit(h.arena, h.writer(), .{ .base64 = "AAAA" }, opts);
    try h.vx.render(h.writer());
    return expectReplies(h, &.{});
}

fn renderShowsImage(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    try img.draw(h.vx.window().child(.{ .width = 8, .height = 4 }), .{});
    const seen = try h.confirm("Is there a red square in the top-left corner? [y/n]");
    return if (seen) .pass else .{ .fail = "no red square" };
}

fn placeholderShowsImage(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.placeholders) return .{ .skip = "no placeholders" };
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    try img.draw(h.vx.window(), .{ .placeholder = true, .size = .{ .rows = 4, .cols = 8 } });
    const seen = try h.confirm("Is there a red square in the top-left corner? [y/n]");
    return if (seen) .pass else .{ .fail = "no red square" };
}

fn placeholderClipsImage(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.placeholders) return .{ .skip = "no placeholders" };
    var pixels: [32 * 32 * 4]u8 = undefined;
    // Red only in the left quarter, so scaling blurs the red edge inside
    // the hidden half
    for (0..32 * 32) |i| pixels[i * 4 ..][0..4].* = if (i % 32 < 8) .{ 0xff, 0, 0, 0xff } else .{ 0, 0, 0xff, 0xff };
    const img = try h.vx.transmitImage(h.arena, h.writer(), &pixels, 32, 32, .rgba);
    defer h.vx.freeImage(h.writer(), img.id);
    try img.draw(h.vx.window().child(.{ .x_off = -4 }), .{ .placeholder = true, .size = .{ .rows = 4, .cols = 8 } });
    const seen = try h.confirm("Is there a blue rectangle in the top-left corner, with no red? [y/n]");
    return if (seen) .pass else .{ .fail = "the left half was not hidden" };
}

/// A child can't be placed once the parent's virtual placement is gone
fn placeholderDeletesUnused(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.relative) return no_relative;
    if (!h.vx.caps.kitty_graphics_features.placeholders) return .{ .skip = "no placeholders" };
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    const parent: @FieldType(vaxis.Vaxis.RelativeOptions, "parent") = .{
        .image_id = img.id,
        .placement_id = vaxis.Image.placeholderId(4, 8),
    };
    const win = h.vx.window();
    try img.draw(win, .{ .placeholder = true, .size = .{ .rows = 4, .cols = 8 } });
    try h.vx.render(h.writer());
    _ = try h.sync();
    try h.vx.placeRelative(h.writer(), img, .{ .parent = parent, .placement_id = 1 });
    const shown = try expectReplies(h, &.{});
    if (shown != .pass) return shown;
    win.clear();
    try h.vx.render(h.writer());
    try h.vx.placeRelative(h.writer(), img, .{ .parent = parent, .placement_id = 1 });
    return expectReplies(h, &.{.{ .image_id = img.id, .placement_id = 1, .err = .no_parent }});
}

fn renderMovesImage(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    const win = h.vx.window();
    const square: vaxis.Window.ChildOptions = .{ .width = 8, .height = 4 };
    var right = square;
    right.x_off = 20;
    var below = square;
    below.y_off = 6;

    try img.draw(win.child(square), .{});
    try img.draw(win.child(right), .{});
    try h.vx.render(h.writer());
    win.clear();
    try img.draw(win.child(square), .{});
    try img.draw(win.child(below), .{});
    const seen = try h.confirm(
        "Two red squares, one at the top left and one a few rows below it, " ++
            "and none to their right? [y/n]",
    );
    return if (seen) .pass else .{ .fail = "wrong squares after a move" };
}

fn deleteKeepsData(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    try h.vx.deleteImages(h.writer(), .{ .image = .{ .id = img.id } }, .{});
    const cmd: kitty.Command = .{
        .tmux = h.vx.tmux,
        .op = .{ .place = .{ .cursor = .stay } },
        .image_id = img.id,
        .placement_id = 1,
    };
    try cmd.write(h.writer(), null);
    const result = try expectReplies(h, &.{.{ .image_id = img.id, .placement_id = 1 }});
    try h.vx.deleteImages(h.writer(), .{ .image = .{ .id = img.id, .placement_id = 1 } }, .{});
    return result;
}

fn deleteRange(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const first = try transmitSquare(h);
    const last = try transmitSquare(h);
    const after = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), after.id);
    try h.vx.deleteImages(h.writer(), .{ .id_range = .{ .first = first.id, .last = last.id } }, .{ .free = true });
    for ([_]u32{ first.id, last.id, after.id }) |id| {
        const cmd: kitty.Command = .{ .tmux = h.vx.tmux, .op = .{ .place = .{ .cursor = .stay } }, .image_id = id };
        try cmd.write(h.writer(), null);
    }
    return expectReplies(h, &.{
        .{ .image_id = first.id, .err = .not_found },
        .{ .image_id = last.id, .err = .not_found },
        .{ .image_id = after.id },
    });
}

/// Places squares at the top left, two more to its right, and one below it,
/// then deletes all but the first by cell, column and row
fn deleteSelectors(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics) return no_graphics;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    const spots = [_][2]u16{ .{ 0, 0 }, .{ 20, 0 }, .{ 40, 0 }, .{ 0, 6 } };
    try h.writer().writeAll("\x1b7");
    for (spots, 1..) |spot, p| {
        try h.writer().print("\x1b[{d};{d}H", .{ spot[1] + 1, spot[0] + 1 });
        const cmd: kitty.Command = .{
            .tmux = h.vx.tmux,
            .op = .{ .place = .{ .cursor = .stay } },
            .image_id = img.id,
            .placement_id = @intCast(p),
            .quiet = .all,
        };
        try cmd.write(h.writer(), null);
    }
    try h.writer().writeAll("\x1b8");
    try h.vx.deleteImages(h.writer(), .{ .cell = .{ .col = 20, .row = 0 } }, .{});
    try h.vx.deleteImages(h.writer(), .{ .column = 40 }, .{});
    try h.vx.deleteImages(h.writer(), .{ .row = 6 }, .{});
    const seen = try h.confirm("Exactly one red square, at the top left? [y/n]");
    return if (seen) .pass else .{ .fail = "wrong squares after the deletes" };
}

const no_animation: Result = .{ .skip = "no animation" };
const red = [4]u8{ 0xff, 0, 0, 0xff };
const blue = [4]u8{ 0, 0, 0xff, 0xff };

fn solid(h: *Harness, color: [4]u8, side: u16) ![]const u8 {
    const pixels = try h.arena.alloc(u8, @as(usize, side) * side * 4);
    for (0..@as(usize, side) * side) |i| pixels[i * 4 ..][0..4].* = color;
    return pixels;
}

/// A red image with a blue second frame
fn twoFrames(h: *Harness, side: u16) !vaxis.Image {
    const img = try h.vx.transmitImage(h.arena, h.writer(), try solid(h, red, side), side, side, .rgba);
    try h.vx.addFrame(
        h.arena,
        h.writer(),
        img,
        .{ .bytes = try solid(h, blue, side) },
        .{ .format = .rgba, .width = side, .height = side },
    );
    return img;
}

/// Expects a single error reply. Unless `strict`, a different code is only
/// noted, for errors whose code the spec doesn't name.
fn expectError(h: *Harness, want: kitty.Reply.Code, strict: bool) !Result {
    const replies = try graphicsReplies(h);
    if (replies.len != 1 or replies[0].err == null)
        return .{ .fail = try h.arena.print("want one error, got {f}", .{fmtReplies(replies)}) };
    const got = replies[0].err.?;
    if (got != want) {
        const msg = try h.arena.print("replied {t}, not {t}", .{ got, want });
        return if (strict) .{ .fail = msg } else .{ .note = msg };
    }
    return .pass;
}

fn frameAdd(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.animation) return no_animation;
    const img = try twoFrames(h, 4);
    defer h.vx.freeImage(h.writer(), img.id);
    return expectReplies(h, &.{});
}

fn frameMissingBase(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.animation) return no_animation;
    const img = try twoFrames(h, 4);
    defer h.vx.freeImage(h.writer(), img.id);
    _ = try h.sync();
    try h.vx.addFrame(
        h.arena,
        h.writer(),
        img,
        .{ .bytes = try solid(h, red, 4) },
        .{ .format = .rgba, .width = 4, .height = 4, .base_frame = 9 },
    );
    return expectError(h, .invalid, false);
}

fn frameTooLarge(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.animation) return no_animation;
    const img = try h.vx.transmitImage(h.arena, h.writer(), try solid(h, red, 4), 4, 4, .rgba);
    defer h.vx.freeImage(h.writer(), img.id);
    _ = try h.sync();
    try h.vx.addFrame(
        h.arena,
        h.writer(),
        img,
        .{ .bytes = try solid(h, blue, 8) },
        .{ .format = .rgba, .width = 8, .height = 8 },
    );
    return expectError(h, .invalid, false);
}

fn animateMissingImage(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.animation) return no_animation;
    const img = try h.vx.transmitImage(h.arena, h.writer(), try solid(h, red, 4), 4, 4, .rgba);
    h.vx.freeImage(h.writer(), img.id);
    _ = try h.sync();
    try h.vx.animate(h.writer(), img, .{ .state = .loop }, .{});
    return expectError(h, .not_found, false);
}

fn composeMissingFrame(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.compose) return .{ .skip = "no compose" };
    const img = try twoFrames(h, 4);
    defer h.vx.freeImage(h.writer(), img.id);
    _ = try h.sync();
    try h.vx.composeFrames(h.writer(), img, .{ .source_frame = 9, .dest_frame = 1 }, .{});
    return expectError(h, .not_found, true);
}

fn composeOutOfBounds(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.compose) return .{ .skip = "no compose" };
    const img = try twoFrames(h, 4);
    defer h.vx.freeImage(h.writer(), img.id);
    _ = try h.sync();
    try h.vx.composeFrames(
        h.writer(),
        img,
        .{ .source_frame = 2, .dest_frame = 1, .dest_x = 3, .width = 4, .height = 4 },
        .{},
    );
    return expectError(h, .invalid, true);
}

fn animationPlays(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.animation) return no_animation;
    const img = try twoFrames(h, 32);
    defer h.vx.freeImage(h.writer(), img.id);
    try h.vx.animate(h.writer(), img, .{ .frame = 1, .gap = 500 }, .{});
    try h.vx.animate(h.writer(), img, .{ .frame = 2, .gap = 500 }, .{});
    try h.vx.animate(h.writer(), img, .{ .state = .loop }, .{});
    try img.draw(h.vx.window().child(.{ .width = 8, .height = 4 }), .{});
    const seen = try h.confirm("Does the square switch between red and blue about once a second? [y/n]");
    return if (seen) .pass else .{ .fail = "the animation did not play" };
}

fn animationStops(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.animation) return no_animation;
    const img = try twoFrames(h, 32);
    defer h.vx.freeImage(h.writer(), img.id);
    try h.vx.animate(h.writer(), img, .{ .frame = 1, .gap = 200 }, .{});
    try h.vx.animate(h.writer(), img, .{ .state = .loop }, .{});
    try h.vx.animate(h.writer(), img, .{ .state = .stop, .current_frame = 2 }, .{});
    try img.draw(h.vx.window().child(.{ .width = 8, .height = 4 }), .{});
    const seen = try h.confirm("Is the square blue, and does it stay blue? [y/n]");
    return if (seen) .pass else .{ .fail = "the animation did not stop on frame 2" };
}

/// Red, then blue
fn loadAnimated(h: *Harness, gap_ms: u32, plays: ?u32) !vaxis.AnimatedImage {
    return .load(h.vx, h.gpa, h.writer(), &.{
        .{ .bytes = try solid(h, red, 32), .gap_ms = gap_ms },
        .{ .bytes = try solid(h, blue, 32), .gap_ms = gap_ms },
    }, .{ .format = .rgba, .width = 32, .height = 32, .plays = plays });
}

fn animatedImageReplies(h: *Harness) !Result {
    if (!h.vx.animationConfirmed()) return no_animation;
    var anim = try loadAnimated(h, 500, 1);
    defer anim.deinit(h.vx, h.gpa);
    try anim.restart(h.vx, h.writer(), .{});
    return expectReplies(h, &.{});
}

fn animatedImageStopsOnLast(h: *Harness) !Result {
    if (!h.vx.animationConfirmed()) return no_animation;
    var anim = try loadAnimated(h, 1000, 1);
    defer anim.deinit(h.vx, h.gpa);
    try anim.imageAt(.zero).draw(h.vx.window().child(.{ .width = 8, .height = 4 }), .{});
    const seen = try h.confirm("Does the square turn from red to blue once, and stay blue? [y/n]");
    return if (seen) .pass else .{ .fail = "the image did not play once" };
}

fn animatedImageRestarts(h: *Harness) !Result {
    if (!h.vx.animationConfirmed()) return no_animation;
    var anim = try loadAnimated(h, 1000, 1);
    defer anim.deinit(h.vx, h.gpa);
    const win = h.vx.window().child(.{ .width = 8, .height = 4 });
    try anim.imageAt(.zero).draw(win, .{});
    if (!try h.confirm("Press y once the square is blue, or n if it never is. [y/n]"))
        return .{ .fail = "the image did not play once" };
    try anim.restart(h.vx, h.writer(), .{});
    const seen = try h.confirm("Did the square turn red again, and then blue? [y/n]          ");
    return if (seen) .pass else .{ .fail = "the image did not restart" };
}

fn animatedImagePlacements(h: *Harness) !Result {
    if (!h.vx.animationConfirmed()) return no_animation;
    var anim = try loadAnimated(h, 500, null);
    defer anim.deinit(h.vx, h.gpa);
    for ([_]i17{ 0, 12 }) |x|
        try anim.imageAt(.zero).draw(h.vx.window().child(.{ .x_off = x, .width = 8, .height = 4 }), .{});
    const seen = try h.confirm("Do two squares switch between red and blue together? [y/n]");
    return if (seen) .pass else .{ .fail = "the squares did not play together" };
}

fn animatedImagePlaceholder(h: *Harness) !Result {
    if (!h.vx.animationConfirmed()) return no_animation;
    if (!h.vx.caps.kitty_graphics_features.placeholders) return .{ .skip = "no placeholders" };
    var anim = try loadAnimated(h, 500, null);
    defer anim.deinit(h.vx, h.gpa);
    try anim.imageAt(.zero).draw(h.vx.window(), .{ .placeholder = true, .size = .{ .rows = 4, .cols = 8 } });
    const seen = try h.confirm("Does the square switch between red and blue about once a second? [y/n]");
    return if (seen) .pass else .{ .fail = "the placeholder image did not play" };
}

fn composeShowsRect(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.compose) return .{ .skip = "no compose" };
    const img = try twoFrames(h, 32);
    defer h.vx.freeImage(h.writer(), img.id);
    try h.vx.composeFrames(
        h.writer(),
        img,
        .{ .source_frame = 2, .dest_frame = 1, .width = 16, .height = 32, .overwrite = true },
        .{},
    );
    try img.draw(h.vx.window().child(.{ .width = 8, .height = 4 }), .{});
    const seen = try h.confirm("Is the square's left half blue and its right half red? [y/n]");
    return if (seen) .pass else .{ .fail = "the copied rectangle is not shown" };
}

const no_relative: Result = .{ .skip = "no relative placements" };

fn relativeNoParent(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.relative) return no_relative;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    _ = try h.sync();
    try h.vx.placeRelative(
        h.writer(),
        img,
        .{ .parent = .{ .image_id = img.id, .placement_id = 99 }, .placement_id = 1 },
    );
    return expectReplies(h, &.{.{ .image_id = img.id, .placement_id = 1, .err = .no_parent }});
}

/// Places image `img`'s placement 1 at the top-left cell, without moving
/// the cursor
fn placeRoot(h: *Harness, img: vaxis.Image) !void {
    try h.writer().writeAll("\x1b7\x1b[H");
    const cmd: kitty.Command = .{
        .tmux = h.vx.tmux,
        .op = .{ .place = .{ .cursor = .stay, .rows = 1, .columns = 2 } },
        .image_id = img.id,
        .placement_id = 1,
        .quiet = .all,
    };
    try cmd.write(h.writer(), null);
    try h.writer().writeAll("\x1b8");
}

fn relativeCycle(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.relative) return no_relative;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    try placeRoot(h, img);
    _ = try h.sync();
    try h.vx.placeRelative(
        h.writer(),
        img,
        .{ .parent = .{ .image_id = img.id, .placement_id = 1 }, .placement_id = 2 },
    );
    try h.vx.placeRelative(
        h.writer(),
        img,
        .{ .parent = .{ .image_id = img.id, .placement_id = 2 }, .placement_id = 1 },
    );
    return expectReplies(h, &.{.{ .image_id = img.id, .placement_id = 1, .err = .cycle }});
}

fn relativeDepth(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.relative) return no_relative;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    try placeRoot(h, img);
    _ = try h.sync();
    // The spec requires chains of at least 8
    const max = 64;
    for (2..max + 2) |p| {
        try h.vx.placeRelative(h.writer(), img, .{
            .parent = .{ .image_id = img.id, .placement_id = @intCast(p - 1) },
            .placement_id = @intCast(p),
            .size = .{ .rows = 1, .cols = 2 },
        });
    }
    const replies = try graphicsReplies(h);
    if (replies.len == 0) return .{ .note = "no limit up to 64" };
    const first = replies[0];
    if (first.err != .too_deep) return .{ .fail = try h.arena.print(
        "want ETOODEEP, got {f}",
        .{fmtReplies(replies)},
    ) };
    const depth = first.placement_id -| 2;
    if (depth < 8) return .{ .fail = try h.arena.print("ETOODEEP at depth {d}, below 8", .{depth}) };
    return .{ .note = try h.arena.print("chains stop at depth {d}", .{depth}) };
}

fn relativeVirtualChild(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.relative) return no_relative;
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    try placeRoot(h, img);
    _ = try h.sync();
    const cmd: kitty.Command = .{
        .tmux = h.vx.tmux,
        .op = .{ .place = .{
            .virtual = true,
            .rows = 1,
            .columns = 1,
            .parent = .{ .image_id = img.id, .placement_id = 1 },
        } },
        .image_id = img.id,
        .placement_id = 2,
        .quiet = .ok,
    };
    try cmd.write(h.writer(), null);
    return expectReplies(h, &.{.{ .image_id = img.id, .placement_id = 2, .err = .invalid }});
}

fn relativeFollowsPlaceholder(h: *Harness) !Result {
    if (!h.vx.caps.kitty_graphics_features.relative) return no_relative;
    if (!h.vx.caps.kitty_graphics_features.placeholders) return .{ .skip = "no placeholders" };
    const img = try transmitSquare(h);
    defer h.vx.freeImage(h.writer(), img.id);
    const badge = try h.vx.transmitImage(h.arena, h.writer(), try solid(h, blue, 4), 4, 4, .rgba);
    defer h.vx.freeImage(h.writer(), badge.id);

    const win = h.vx.window();
    const rows = 4;
    const cols = 8;
    try img.draw(win, .{ .placeholder = true, .size = .{ .rows = rows, .cols = cols } });
    try h.vx.render(h.writer());
    try h.vx.placeRelative(h.writer(), badge, .{
        .parent = .{ .image_id = img.id, .placement_id = vaxis.Image.placeholderId(rows, cols) },
        .col_offset = 6,
        .size = .{ .rows = 1, .cols = 2 },
    });
    win.clear();
    try img.draw(
        win.child(.{ .x_off = 20, .y_off = 6 }),
        .{ .placeholder = true, .size = .{ .rows = rows, .cols = cols } },
    );
    const seen = try h.confirm(
        "Is there one red square, away from the top-left corner, " ++
            "with a blue mark on its top-right corner? [y/n]",
    );
    return if (seen) .pass else .{ .fail = "the mark did not follow the square" };
}

fn transmitSquare(h: *Harness) !vaxis.Image {
    var pixels: [32 * 32 * 4]u8 = undefined;
    for (0..32 * 32) |i| pixels[i * 4 ..][0..4].* = .{ 0xff, 0, 0, 0xff };
    return h.vx.transmitImage(h.arena, h.writer(), &pixels, 32, 32, .rgba);
}

fn graphicsReplies(h: *Harness) ![]const kitty.Status {
    var replies: std.ArrayList(kitty.Status) = .empty;
    for (try h.sync()) |event| switch (event) {
        .graphics_reply => |reply| try replies.append(h.arena, reply),
        else => {},
    };
    return replies.items;
}

fn expectReplies(h: *Harness, expected: []const kitty.Status) !Result {
    const replies = try graphicsReplies(h);
    if (replies.len == expected.len) {
        for (replies, expected) |got, want| {
            if (!std.meta.eql(got, want)) break;
        } else return .pass;
    }
    return .{ .fail = try h.arena.print(
        "want {f}, got {f}",
        .{ fmtReplies(expected), fmtReplies(replies) },
    ) };
}

fn fmtReplies(replies: []const kitty.Status) std.fmt.Alt([]const kitty.Status, formatReplies) {
    return .{ .data = replies };
}

fn formatReplies(replies: []const kitty.Status, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (replies.len == 0) return w.writeAll("no replies");
    for (replies, 0..) |r, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("i={d}", .{r.image_id});
        if (r.placement_id != 0) try w.print(",p={d}", .{r.placement_id});
        if (r.err) |err| try w.print(" {t}", .{err}) else try w.writeAll(" OK");
    }
}
