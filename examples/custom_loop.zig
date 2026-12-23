//! An event loop without `vaxis.Loop`, on one thread. Replace `poll` with an event library's wait
//! function to use that library.

const std = @import("std");
const builtin = @import("builtin");

const vaxis = @import("vaxis");

pub const Event = union(enum) {
    key_press: vaxis.Key,
    paste: []const u8,
    winsize: vaxis.Winsize,
};

const App = struct {
    alloc: std.mem.Allocator,
    tty: *vaxis.Tty,
    vx: *vaxis.Vaxis,
    /// Holds partial sequences, so it must live as long as the loop
    parser: vaxis.Parser,
    /// Holds the text of key events
    cache: vaxis.GraphemeCache = .{},
    buf: [1024]u8 = undefined,
    buf_len: usize = 0,
    resized: std.atomic.Value(bool) = .init(true),
    quit: bool = false,
    message: [64]u8 = undefined,
    message_len: usize = 0,

    fn run(self: *App) !void {
        const handler: vaxis.Tty.SignalHandler = .{ .context = self, .callback = onResize };
        try vaxis.Tty.notifyWinsize(handler);
        defer vaxis.Tty.removeWinsize(handler);

        self.vx.setPasteAllocator(self.alloc);
        // The replies arrive as events. `cap_da1` is the last one.
        try self.vx.queryTerminalSend(self.tty.writer());

        while (!self.quit) {
            if (self.resized.swap(false, .acq_rel))
                try self.postEvent(.{ .winsize = try self.tty.getWinsize() });

            // The timeout limits the wait for `resized`. An event library can wake its loop instead.
            if (try waitForInput(50)) try self.readInput();
        }
    }

    fn waitForInput(timeout_ms: i32) !bool {
        // macOS can't poll /dev/tty, which `Tty` opens. Stdin is the same terminal here.
        var fds = [_]std.posix.pollfd{.{
            .fd = std.Io.File.stdin().handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        return try std.posix.poll(&fds, timeout_ms) > 0;
    }

    /// Runs on another thread.
    fn onResize(ptr: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(ptr));
        self.resized.store(true, .release);
    }

    fn readInput(self: *App) !void {
        const n = try self.tty.read(self.buf[self.buf_len..]);
        if (n == 0) return error.EndOfStream;
        self.buf_len += n;

        var start: usize = 0;
        while (start < self.buf_len) {
            const input = self.buf[start..self.buf_len];
            // An ESC with more input behind it starts a sequence. Alone, it is the Escape key.
            if (input.len == 1 and input[0] == 0x1b and try waitForInput(0)) break;

            const paste_alloc = self.vx.pasteAllocator();
            const result = self.parser.parse(input, paste_alloc) catch |err| switch (err) {
                error.OutOfMemory => return err,
                // Skip malformed input.
                else => {
                    self.buf_len = 0;
                    return;
                },
            };
            // The sequence is incomplete. Keep it for the next read.
            if (result.n == 0) break;
            start += result.n;

            const event = result.event orelse continue;
            // Records the terminal's features, and calls `postEvent` for the tags in `Event`
            try vaxis.loop.handleEventGeneric(self, self.vx, &self.cache, Event, event, paste_alloc);
            if (event == .cap_da1) {
                const writer = self.tty.writer();
                try self.vx.enableDetectedFeatures(writer);
                try self.vx.setBracketedPaste(writer, true);
            }
        }
        @memmove(self.buf[0 .. self.buf_len - start], self.buf[start..self.buf_len]);
        self.buf_len -= start;
    }

    pub fn postEvent(self: *App, event: Event) !void {
        const writer = self.tty.writer();
        switch (event) {
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) self.quit = true;
                self.setMessage("key: {s}", .{key.text orelse "(no text)"});
            },
            .paste => |text| {
                defer self.alloc.free(text);
                self.setMessage("paste: {d} bytes", .{text.len});
            },
            .winsize => |ws| {
                try self.vx.resize(self.alloc, writer, ws);
                self.setMessage("size: {d}x{d}", .{ ws.cols, ws.rows });
            },
        }

        const win = self.vx.window();
        win.clear();
        _ = win.printSegment(.{ .text = self.message[0..self.message_len] }, .{});
        try self.vx.render(writer);
    }

    fn setMessage(self: *App, comptime fmt: []const u8, args: anytype) void {
        const message = std.mem.print(&self.message, fmt, args) catch return;
        self.message_len = message.len;
    }
};

pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag == .windows) return error.UnsupportedPlatform;

    var buffer: [1024]u8 = undefined;
    var tty: vaxis.Tty = try .init(init.io, &buffer);
    defer tty.deinit();

    var vx = try vaxis.init(init.io, init.gpa, init.environ_map, .{});
    defer vx.deinit(init.gpa, tty.writer());
    try vx.enterAltScreen(tty.writer());

    var app: App = .{
        .alloc = init.gpa,
        .tty = &tty,
        .vx = &vx,
        .parser = .{ .cursor_position_requests = &vx.cursor_position_requests },
    };
    defer app.parser.deinit();
    try app.run();
}
