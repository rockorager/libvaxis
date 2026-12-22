const std = @import("std");

const vaxis = @import("vaxis");

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    var buffer: [1024]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, alloc, init.environ_map, .{});
    defer vx.deinit(alloc, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));

    // A bar that sweeps across the image, one frame per step. The terminal
    // plays the frames, so the app only sends them once.
    const size = 64;
    const steps = 8;
    var pixels: [size * size * 4]u8 = undefined;
    var img: vaxis.Image = undefined;
    for (0..steps) |step| {
        for (0..size * size) |i| {
            const on = (i % size) / (size / steps) == step;
            pixels[i * 4 ..][0..4].* = if (on) .{ 0xff, 0xc0, 0, 0xff } else .{ 0x20, 0x20, 0x40, 0xff };
        }
        if (step == 0)
            img = try vx.transmitImage(alloc, tty.writer(), &pixels, size, size, .rgba)
        else
            try vx.addFrame(
                alloc,
                tty.writer(),
                img,
                .{ .bytes = &pixels },
                .{ .format = .rgba, .width = size, .height = size, .gap = 80 },
            );
    }
    defer vx.freeImage(tty.writer(), img.id);
    try vx.animate(tty.writer(), img, .{ .frame = 1, .gap = 80 }, .{});
    try vx.animate(tty.writer(), img, .{ .state = .loop }, .{});

    var running = true;
    while (true) {
        const win = vx.window();
        win.clear();
        const text = if (vx.caps.kitty_graphics_features.animation)
            "space: stop or play, ctrl+c: quit"
        else
            "This terminal may not play animations. ctrl+c: quit";
        _ = win.printSegment(.{ .text = text }, .{});
        try img.draw(win.child(.{ .y_off = 2, .width = 16, .height = 8 }), .{ .scale = .contain });
        try vx.render(tty.writer());

        switch (try loop.nextEvent()) {
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) return;
                if (key.matches(' ', .{})) {
                    running = !running;
                    try vx.animate(tty.writer(), img, .{ .state = if (running) .loop else .stop }, .{});
                }
            },
            .winsize => |ws| try vx.resize(alloc, tty.writer(), ws),
        }
    }
}
