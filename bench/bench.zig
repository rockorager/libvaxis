const std = @import("std");

const vaxis = @import("vaxis");

/// Draws its child at the minimum width, as an item in a scroll view should be.
const Bounded = struct {
    child: vaxis.vxfw.Widget,

    fn widget(self: *const Bounded) vaxis.vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vaxis.vxfw.DrawContext) std.mem.Allocator.Error!vaxis.vxfw.Surface {
        const self: *const Bounded = @ptrCast(@alignCast(ptr));
        var bounded = ctx;
        bounded.max.width = ctx.min.width;
        return self.child.draw(bounded);
    }
};

fn parseIterations(allocator: std.mem.Allocator, args: std.process.Args) !usize {
    var it = try args.iterateAllocator(allocator);
    defer it.deinit();
    _ = it.next();
    if (it.next()) |val| {
        return std.fmt.parseUnsigned(usize, val, 10);
    }
    return 200;
}

fn printResults(
    writer: *std.Io.Writer,
    label: []const u8,
    iterations: usize,
    elapsed: std.Io.Duration,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const ns_per_frame = @divTrunc(elapsed.toNanoseconds(), iterations);
    try writer.print("{s}: frames={d} total_time={f} ns/frame={d} ", .{ label, iterations, elapsed, ns_per_frame });
    try writer.print(fmt ++ "\n", args);
}

fn printRenderResults(
    writer: *std.Io.Writer,
    label: []const u8,
    iterations: usize,
    elapsed: std.Io.Duration,
    total_bytes: u64,
) !void {
    try printResults(
        writer,
        label,
        iterations,
        elapsed,
        "bytes={d} bytes/frame={d}",
        .{ total_bytes, total_bytes / iterations },
    );
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    const iterations = try parseIterations(allocator, init.minimal.args);

    var vx = try vaxis.init(io, allocator, init.environ_map, .{});
    var init_writer: std.Io.Writer.Allocating = .init(allocator);
    defer init_writer.deinit();
    defer vx.deinit(allocator, &init_writer.writer);

    const winsize: vaxis.Winsize = .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 };
    try vx.resize(allocator, &init_writer.writer, winsize);

    const stdout_file: std.Io.File = .stdout();
    var stdout_buf: [1024]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    {
        var buf: [1024]u8 = undefined;
        var idle_writer: std.Io.Writer.Discarding = .init(&buf);
        var timer: std.Io.Timestamp = .now(io, .real);
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            try vx.render(&idle_writer.writer);
        }
        const idle_ns = timer.untilNow(io, .real);
        const idle_bytes = idle_writer.fullCount();
        try printRenderResults(stdout, "idle", iterations, idle_ns, idle_bytes);
    }

    {
        var buf: [1024]u8 = undefined;
        var dirty_writer: std.Io.Writer.Discarding = .init(&buf);
        var timer: std.Io.Timestamp = .now(io, .real);
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            vx.queueRefresh();
            try vx.render(&dirty_writer.writer);
        }
        const dirty_ns = timer.untilNow(io, .real);
        const dirty_bytes = dirty_writer.fullCount();
        try printRenderResults(stdout, "dirty", iterations, dirty_ns, dirty_bytes);
    }

    {
        // A full screen of styled text that does not change, so each frame compares every cell.
        const win = vx.window();
        const text = "The quick brown fox jumps over the lazy dog. ";
        var row: u16 = 0;
        while (row < win.height) : (row += 1) {
            var col: u16 = 0;
            while (col < win.width) : (col += 1) {
                const i = (@as(usize, row) * win.width + col) % text.len;
                win.writeCell(col, row, .{
                    .char = .{ .grapheme = text[i .. i + 1], .width = 1 },
                    .style = .{
                        .fg = .{ .rgb = .{ 0xc0, 0xc0, @intCast(row * 8) } },
                        .bg = .{ .index = @intCast(col % 16) },
                        .bold = col % 7 == 0,
                    },
                });
            }
        }
        var buf: [1024]u8 = undefined;
        var styled_writer: std.Io.Writer.Discarding = .init(&buf);
        try vx.render(&styled_writer.writer);
        styled_writer.count = 0;
        var timer: std.Io.Timestamp = .now(io, .real);
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            try vx.render(&styled_writer.writer);
        }
        const styled_ns = timer.untilNow(io, .real);
        try printRenderResults(stdout, "styled idle", iterations, styled_ns, styled_writer.fullCount());
    }

    {
        // A blank screen with themed colors that does not change
        const win = vx.window();
        win.clear();
        win.replaceDefaultColors(.{ .rgb = .{ 0xcd, 0xd6, 0xf4 } }, .{ .rgb = .{ 0x1e, 0x1e, 0x2e } });
        var buf: [1024]u8 = undefined;
        var themed_writer: std.Io.Writer.Discarding = .init(&buf);
        try vx.render(&themed_writer.writer);
        themed_writer.count = 0;
        var timer: std.Io.Timestamp = .now(io, .real);
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            try vx.render(&themed_writer.writer);
        }
        const themed_ns = timer.untilNow(io, .real);
        try printRenderResults(stdout, "themed idle", iterations, themed_ns, themed_writer.fullCount());
    }

    {
        // Wrap and draw a long text, as a scrolling transcript does for each visible item.
        vaxis.vxfw.DrawContext.init(.unicode);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        for (0..200) |line| {
            try text.print(
                allocator,
                "{d}: The quick brown fox jumps over the lazy dog, " ++
                    "then naïve café owners say “héllo” to the fox. ",
                .{line},
            );
            if (line % 3 == 0) try text.appendSlice(allocator, "\n");
        }
        const spans = [_]vaxis.Segment{
            .{ .text = text.items },
            .{ .text = "and some bold text at the end", .style = .{ .bold = true } },
        };
        const rich: vaxis.vxfw.RichText = .{ .text = &spans };
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var rows: usize = 0;
        var timer: std.Io.Timestamp = .now(io, .real);
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            _ = arena.reset(.retain_capacity);
            const surface = try rich.draw(.{
                .arena = arena.allocator(),
                .min = .{},
                .max = .{ .width = 80, .height = null },
                .now = .zero,
                .cell_size = .{ .width = 10, .height = 20 },
            });
            rows += surface.size.height;
        }
        const rich_ns = timer.untilNow(io, .real);
        try printResults(
            stdout,
            "rich text",
            iterations,
            rich_ns,
            "text_bytes={d} rows/frame={d}",
            .{ text.items.len, rows / iterations },
        );

        // Wrap and draw the same text with vxfw.Text.
        const plain: vaxis.vxfw.Text = .{ .text = text.items };
        rows = 0;
        timer = .now(io, .real);
        i = 0;
        while (i < iterations) : (i += 1) {
            _ = arena.reset(.retain_capacity);
            const surface = try plain.draw(.{
                .arena = arena.allocator(),
                .min = .{},
                .max = .{ .width = 80, .height = null },
                .now = .zero,
                .cell_size = .{ .width = 10, .height = 20 },
            });
            rows += surface.size.height;
        }
        const text_ns = timer.untilNow(io, .real);
        try printResults(
            stdout,
            "text",
            iterations,
            text_ns,
            "text_bytes={d} rows/frame={d}",
            .{ text.items.len, rows / iterations },
        );

        // Print a screen of the text with Window.print, wrapping at words.
        const win = vx.window();
        timer = .now(io, .real);
        i = 0;
        while (i < iterations) : (i += 1) {
            win.clear();
            _ = win.print(&spans, .{ .wrap = .word });
        }
        const print_ns = timer.untilNow(io, .real);
        try printResults(
            stdout,
            "print",
            iterations,
            print_ns,
            "text_bytes={d} rows/frame={d}",
            .{ text.items.len, win.height },
        );
    }

    {
        // Scroll a list of wrapped text items one row per frame at 160x48: draw, clear, compose
        // and render, as a chat or log view does.
        vaxis.vxfw.DrawContext.init(.unicode);
        try vx.enterAltScreen(&init_writer.writer);
        try vx.resize(allocator, &init_writer.writer, .{ .rows = 48, .cols = 160, .x_pixel = 0, .y_pixel = 0 });
        var texts: [200]std.ArrayList(u8) = @splat(.empty);
        defer for (&texts) |*text| text.deinit(allocator);
        var spans: [200][1]vaxis.Segment = undefined;
        var items: [200]vaxis.vxfw.RichText = undefined;
        var bounded: [200]Bounded = undefined;
        var widgets: [200]vaxis.vxfw.Widget = undefined;
        for (&texts, &spans, &items, &bounded, &widgets, 0..) |*text, *span, *item, *bound, *child, n| {
            for (0..(n * 7) % 40 + 1) |line| {
                try text.print(
                    allocator,
                    "{d}.{d}: The quick brown fox jumps over the lazy dog, then naïve café owners say “héllo”. ",
                    .{ n, line },
                );
                if (line % 2 == 0) try text.appendSlice(allocator, "\n");
            }
            span.* = .{.{ .text = text.items, .style = .{ .fg = .{ .index = @intCast(n % 8) } } }};
            item.* = .{ .text = span, .width_basis = .parent };
            bound.* = .{ .child = item.widget() };
            child.* = bound.widget();
        }
        var view: vaxis.vxfw.ScrollView = .{ .children = .{ .slice = &widgets } };
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var buf: [4096]u8 = undefined;
        var frame_writer: std.Io.Writer.Discarding = .init(&buf);
        const win = vx.window();
        var draw_ns: i96 = 0;
        var clear_ns: i96 = 0;
        var compose_ns: i96 = 0;
        var render_ns: i96 = 0;
        var timer: std.Io.Timestamp = .now(io, .real);
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            _ = arena.reset(.retain_capacity);
            if (!view.scroll.linesDown(1)) view.scroll = .{};
            var step: std.Io.Timestamp = .now(io, .real);
            const surface = try view.draw(.{
                .arena = arena.allocator(),
                .min = .{ .width = 160, .height = 48 },
                .max = .{ .width = 160, .height = 48 },
                .now = .zero,
                .cell_size = .{ .width = 10, .height = 20 },
            });
            draw_ns += step.untilNow(io, .real).toNanoseconds();
            step = .now(io, .real);
            win.clear();
            clear_ns += step.untilNow(io, .real).toNanoseconds();
            step = .now(io, .real);
            surface.render(win, view.widget());
            compose_ns += step.untilNow(io, .real).toNanoseconds();
            step = .now(io, .real);
            try vx.render(&frame_writer.writer);
            render_ns += step.untilNow(io, .real).toNanoseconds();
        }
        const frame_ns = timer.untilNow(io, .real);
        const format = "draw_ns/frame={d} clear_ns/frame={d} compose_ns/frame={d} render_ns/frame={d} bytes/frame={d}";
        try printResults(stdout, "scroll frame", iterations, frame_ns, format, .{
            @divTrunc(draw_ns, iterations),
            @divTrunc(clear_ns, iterations),
            @divTrunc(compose_ns, iterations),
            @divTrunc(render_ns, iterations),
            frame_writer.fullCount() / iterations,
        });
    }

    {
        // Three tall images under text and overlapping boxes that move each frame, so most images are
        // split and many of the pieces change.
        vx.caps.kitty_graphics = true;
        const win = vx.window();
        var buf: [4096]u8 = undefined;
        var image_writer: std.Io.Writer.Discarding = .init(&buf);
        var placed: usize = 0;
        var timer: std.Io.Timestamp = .now(io, .real);
        var i: usize = 0;
        while (i < iterations) : (i += 1) {
            win.clear();
            for (0..3) |n| {
                const image: vaxis.Image = .init(@intCast(n + 1), 500, 800);
                try win.addImage(image.entry(@intCast(n * 52), 2, 50, 40));
            }
            for (0..40) |n| {
                const box = win.child(.{
                    .x_off = @intCast(n % 10 * 15 + i % 8),
                    .y_off = @intCast(n / 10 * 11),
                    .width = 8,
                    .height = 3,
                });
                box.clear();
                const icon: vaxis.Image = .init(@intCast(n + 10), 20, 20);
                try box.addImage(icon.entry(1, 1, 2, 1));
            }
            try vx.render(&image_writer.writer);
            placed += vx.screen_last.placements.items.len;
        }
        const image_ns = timer.untilNow(io, .real);
        const format = "placements/frame={d} bytes/frame={d}";
        const counts = .{ placed / iterations, image_writer.fullCount() / iterations };
        try printResults(stdout, "image frame", iterations, image_ns, format, counts);

        // The same images on each frame
        image_writer.count = 0;
        timer = .now(io, .real);
        i = 0;
        while (i < iterations) : (i += 1) try vx.render(&image_writer.writer);
        const idle_ns = timer.untilNow(io, .real);
        try printRenderResults(stdout, "image idle", iterations, idle_ns, image_writer.fullCount());
    }

    try stdout.flush();
}

test {
    std.testing.refAllDecls(@This());
}
