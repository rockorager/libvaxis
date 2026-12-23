const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const size = 64;
const steps = 8;

const Model = struct {
    app: *vxfw.App,
    bar: Bar = .{},
    image: ?vaxis.AnimatedImage = null,
    spinner: vxfw.Spinner = .{},
    help: vxfw.Text = .{ .text = "space: show or hide the box, r: restart the image, ctrl+c: quit" },
    box_text: vxfw.Text = .{ .text = "This box fades" },
    box: vxfw.Border = undefined,
    fade: vxfw.Fade = undefined,
    dot: vxfw.Text = .{ .text = "●" },
    pulse: vxfw.Animated = undefined,

    fn widget(self: *Model) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = handleEvent, .drawFn = draw };
    }

    fn handleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        const tty = self.app.tty.writer();
        switch (event) {
            .init => {
                try self.pulse.start(ctx);
                self.image = vaxis.AnimatedImage.load(&self.app.vx, self.app.allocator, tty, &self.bar.frames, .{
                    .format = .rgba,
                    .width = size,
                    .height = size,
                }) catch |err| switch (err) {
                    error.NoGraphicsCapability => null,
                    else => return err,
                };
                ctx.redraw = true;
            },
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) ctx.quit = true;
                if (key.matches(' ', .{}))
                    try if (self.fade.isShown()) self.fade.hide(ctx) else self.fade.show(ctx);
                if (key.matches('r', .{})) if (self.image) |*image| {
                    try image.restart(&self.app.vx, tty, .{});
                    ctx.redraw = true;
                };
            },
            else => {},
        }
    }

    fn sendImage(ptr: *anyopaque, vx: *vaxis.Vaxis, tty: *std.Io.Writer, id: u32) anyerror!void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        const image = if (self.image) |*image| image else return;
        if (image.owns(id)) try image.send(vx, self.app.allocator, tty, &self.bar.frames, .{ .batch = true });
    }

    fn drawPulse(ptr: *anyopaque, ctx: vxfw.DrawContext, value: f32) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        var surface = try self.dot.widget().draw(ctx);
        surface.opacity = std.math.lerp(0.3, 1, value);
        return surface;
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        const image = try ctx.arena.create(vxfw.AnimatedImage);
        image.* = .{
            .image = if (self.image) |*image_ptr| image_ptr else null,
            .fallback = self.spinner.widget(),
        };
        const child_ctx = ctx.withConstraints(.{}, ctx.max);
        const children = try ctx.arena.dupe(vxfw.SubSurface, &.{
            .{ .origin = .{ .row = 0, .col = 0 }, .surface = try self.help.widget().draw(child_ctx) },
            .{ .origin = .{ .row = 2, .col = 0 }, .surface = try image.widget().draw(child_ctx) },
            .{ .origin = .{ .row = 2, .col = 40 }, .surface = try self.pulse.widget().draw(child_ctx) },
            .{ .origin = .{ .row = 0, .col = 10 }, .surface = try self.fade.widget().draw(child_ctx) },
        });
        return .{ .size = ctx.max.size(), .widget = self.widget(), .buffer = &.{}, .children = children };
    }
};

/// A bar that sweeps across the image, one frame for each step
const Bar = struct {
    pixels: [steps][size * size * 4]u8 = undefined,
    frames: [steps]vaxis.AnimatedImage.Frame = undefined,

    fn init(self: *Bar) void {
        for (&self.pixels, &self.frames, 0..) |*pixels, *frame, step| {
            for (0..size * size) |i| {
                const on = (i % size) / (size / steps) == step;
                pixels[i * 4 ..][0..4].* = if (on) .{ 0xff, 0xc0, 0, 0xff } else .{ 0x20, 0x20, 0x40, 0xff };
            }
            frame.* = .{ .bytes = pixels, .gap_ms = 80 };
        }
    }
};

pub fn main(init: std.process.Init) !void {
    var buffer: [1024]u8 = undefined;
    var app: vxfw.App = try .init(init.io, init.gpa, init.environ_map, &buffer);
    defer app.deinit();

    var model: Model = .{ .app = &app };
    model.bar.init();
    model.box = .{ .child = model.box_text.widget() };
    model.fade = .{ .child = model.box.widget() };
    model.pulse = .{
        .timing = .{ .duration_ms = 800, .repeat = .alternate, .easing = .ease_in_out },
        .drawFn = Model.drawPulse,
        .userdata = &model,
    };
    defer if (model.image) |*image| image.deinit(&app.vx, init.gpa);
    try app.run(model.widget(), .{ .image_loader = .{ .userdata = &model, .sendFn = Model.sendImage } });
}
