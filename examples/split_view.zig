const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const Model = struct {
    outer: vxfw.SplitView,
    inner: vxfw.SplitView,
    left: vxfw.Text,
    top: vxfw.Text,
    bottom: vxfw.Text,
    children: [1]vxfw.SubSurface = undefined,

    pub fn widget(self: *Model) vxfw.Widget {
        return .{
            .userdata = self,
            .eventHandler = Model.typeErasedEventHandler,
            .drawFn = Model.typeErasedDrawFn,
        };
    }

    fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        switch (event) {
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) {
                    ctx.quit = true;
                    return;
                }
                if (key.matches('z', .{})) {
                    self.outer.zoomed = if (self.outer.zoomed == null) .second else null;
                    ctx.redraw = true;
                }
            },
            else => {},
        }
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        const surf = try self.outer.widget().draw(ctx);
        self.children[0] = .{
            .surface = surf,
            .origin = .{ .row = 0, .col = 0 },
        };
        return .{
            .size = ctx.max.size(),
            .widget = self.widget(),
            .buffer = &.{},
            .children = &self.children,
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    var buffer: [1024]u8 = undefined;
    var app: vxfw.App = try .init(io, alloc, init.environ_map, &buffer);
    defer app.deinit();

    const model = try alloc.create(Model);
    defer alloc.destroy(model);
    model.* = .{
        .left = .{ .text = "Drag the separators to resize" },
        .top = .{ .text = "Press z to zoom the right side" },
        .bottom = .{ .text = "Press ctrl+c to quit" },
        .inner = .{
            .first = model.top.widget(),
            .second = model.bottom.widget(),
            .direction = .column,
            .active_style = .{ .fg = .{ .index = 4 } },
        },
        .outer = .{
            .first = model.left.widget(),
            .second = model.inner.widget(),
            .size = .{ .first = 32 },
            .active_style = .{ .fg = .{ .index = 4 } },
        },
    };

    try app.run(model.widget(), .{});
}

test {
    std.testing.refAllDecls(@This());
}
