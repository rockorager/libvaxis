const std = @import("std");
const vxfw = @import("vaxis").vxfw;

const Model = struct {
    input: *std.Io.Reader,
    output: *std.Io.Writer,
    check_termios: bool = false,

    fn widget(self: *Model) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = handleEvent, .drawFn = draw };
    }

    fn handleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) !void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        switch (event) {
            .init => std.debug.print("fixture:ready\n", .{}),
            .key_press => |key| {
                if (key.matches('q', .{})) {
                    self.check_termios = true;
                    ctx.quit = true;
                }
                if (key.matches('w', .{}) or key.matches('e', .{}) or key.matches('d', .{}) or key.matches('i', .{}) or key.matches('o', .{}) or key.matches('x', .{})) {
                    std.debug.print("fixture:in-handler\n", .{});
                    // The driver closes the master before releasing this callback.
                    if (try self.input.takeByte() != 'g') return error.BadTestHandshake;
                    if (key.matches('e', .{})) {
                        self.output.writeAll("x") catch return error.WriteFailed;
                        self.output.flush() catch return error.WriteFailed;
                        return error.ExpectedWriteFailure;
                    }
                    if (key.matches('d', .{})) return error.TerminalDisconnected;
                    if (key.matches('i', .{})) return error.InputOutput;
                    if (key.matches('o', .{})) return error.EndOfStream;
                    if (key.matches('x', .{})) {
                        ctx.quit = true;
                        return;
                    }
                    try ctx.setTitle("test");
                }
            },
            else => {},
        }
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        return .{ .size = ctx.max.size(), .widget = self.widget(), .buffer = &.{}, .children = &.{} };
    }
};

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer if (gpa.deinit() == .leak) @panic("App leaked memory");
    var tty_buffer: [1024]u8 = undefined;
    var app: vxfw.App = try .init(init.io, gpa.allocator(), init.environ_map, &tty_buffer);
    var pipe_buffer: [16]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &pipe_buffer);
    var model: Model = .{ .input = &input.interface, .output = app.tty.writer() };

    const result = app.run(model.widget(), .{});
    app.deinit();
    std.debug.print("fixture:deinit-complete\n", .{});
    if (result) |_| {
        std.debug.print("fixture:result:ok\n", .{});
    } else |err| {
        std.debug.print("fixture:result:{s}\n", .{@errorName(err)});
    }
    // macOS revokes the slave when the session leader exits.
    if (model.check_termios and try input.interface.takeByte() != 'g')
        return error.BadTestHandshake;
}
