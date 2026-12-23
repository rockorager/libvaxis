# libvaxis

```
It begins with them, but ends with me. Their son, Vaxis
```

![vaxis demo gif](vaxis.gif)

Libvaxis _does not use terminfo_. Support for vt features is detected through
terminal queries.

Vaxis uses zig `0.17.1`. Support for zig master (`0.18.0-dev`) is tracked on
the [`zig-0.18`](https://github.com/rockorager/libvaxis/tree/zig-0.18) branch.

## Features

libvaxis supports all major platforms: macOS, Windows, Linux/BSD/and other
Unix-likes.

- RGB
- [Hyperlinks](https://gist.github.com/egmontkob/eb114294efbcd5adb1944c9f3cb5feda) (OSC 8)
- Bracketed Paste
- [Kitty Keyboard Protocol](https://sw.kovidgoyal.net/kitty/keyboard-protocol/)
- [Fancy underlines](https://sw.kovidgoyal.net/kitty/underlines/) (undercurl, etc)
- Mouse Shapes (OSC 22)
- System Clipboard (OSC 52 and the kitty clipboard protocol, OSC 5522)
- System Notifications (OSC 9)
- System Notifications (OSC 777)
- [Program Status](https://www.superlogical.com/rex/docs/build/program-status) (OSC 7501)
- Synchronized Output (Mode 2026)
- [Unicode Core](https://github.com/contour-terminal/terminal-unicode-core) (Mode 2027)
- Color Mode Updates (Mode 2031)
- [In-Band Resize Reports](https://gist.github.com/rockorager/e695fb2924d36b2bcf1fff4a3704bd83) (Mode 2048)
- Images ([kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/))
- [Explicit Width](https://github.com/kovidgoyal/kitty/blob/master/docs/text-sizing-protocol.rst) (width modifiers only)

## Usage

[Documentation](https://rockorager.github.io/libvaxis/#vaxis.Vaxis)

The library provides both a low level API suitable for making applications of
any sort as well as a higher level framework. The low level API is suitable for
making applications of any type, providing your own event loop, and gives you
full control over each cell on the screen.

The high level API, called `vxfw` (Vaxis framework), provides a Flutter-like
style of API. The framework provides an application runtime which handles the
event loop, focus management, mouse handling, and more. Several widgets are
provided, and custom widgets are easy to build. This API is most likely what you
want to use for typical TUI applications.

### Add libvaxis to your project

```console
zig fetch --save git+https://github.com/rockorager/libvaxis.git
```
Add this to your build.zig

```zig
    const vaxis = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
    });

    exe.root_module.addImport("vaxis", vaxis.module("vaxis"));
```

or for ZLS support

```zig
    // create module
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // add vaxis dependency to module
    const vaxis = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("vaxis", vaxis.module("vaxis"));

    //create executable
    const exe = b.addExecutable(.{
        .name = "project_foo",
        .root_module = exe_mod,
    });
    // install exe below
```

#### Sharing `uucode` with your application

By default, libvaxis pulls in
[`uucode`](https://github.com/jacobsandlund/uucode) with a fixed set of fields
it needs (see [build.zig](./build.zig)). If your application also uses
`uucode`, you can build libvaxis against your own `uucode` module so that
everyone shares one table (or set of tables, based on your `uucode`
configuration).

Pass `.external_uucode = true` to the libvaxis dependency and wire your
`uucode` module into the `vaxis` module yourself:

```zig
    const uucode = b.dependency("uucode", .{
        .target = target,
        .optimize = optimize,
        .fields = @as([]const []const u8, &.{
            // Add any fields your application needs, plus the fields libvaxis
            // requires. The compiler will tell you which fields are missing
            // (you only need the libvaxis fields for the parts of libvaxis you
            // actually use). See `build.zig` in libvaxis for the full set it
            // uses internally.
        }),
    });

    const vaxis = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
        .external_uucode = true,
    });
    vaxis.module("vaxis").addImport("uucode", uucode.module("uucode"));

    exe.root_module.addImport("vaxis", vaxis.module("vaxis"));
    exe.root_module.addImport("uucode", uucode.module("uucode"));
```

### vxfw (Vaxis framework)

Let's build a simple button counter application. This example can be run using
the command `zig build example -Dexample=counter`. The below application has
full mouse support: the button *and mouse shape* will change style on hover, on
click, and has enough logic to cancel a press if the release does not occur over
the button. Try it! Click the button, move the mouse off the button and release.
All of this logic is baked into the base `Button` widget.

```zig
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

/// Our main application state
const Model = struct {
    /// State of the counter
    count: u32 = 0,
    /// The button. This widget is stateful and must live between frames
    button: vxfw.Button,

    /// Helper function to return a vxfw.Widget struct
    pub fn widget(self: *Model) vxfw.Widget {
        return .{
            .userdata = self,
            .eventHandler = Model.typeErasedEventHandler,
            .drawFn = Model.typeErasedDrawFn,
        };
    }

    /// This function will be called from the vxfw runtime.
    fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Model = @ptrCast(@alignCast(ptr));
        switch (event) {
            // The root widget is always sent an init event as the first event. Users of the
            // library can also send this event to other widgets they create if they need to do
            // some initialization.
            .init => return ctx.requestFocus(self.button.widget()),
            .key_press => |key| {
                if (key.matches('c', .{ .ctrl = true })) {
                    ctx.quit = true;
                    return;
                }
            },
            // We can request a specific widget gets focus. In this case, we always want to focus
            // our button. Having focus means that key events will be sent up the widget tree to
            // the focused widget, and then bubble back down the tree to the root. Users can tell
            // the runtime the event was handled and the capture or bubble phase will stop
            .focus_in => return ctx.requestFocus(self.button.widget()),
            else => {},
        }
    }

    /// This function is called from the vxfw runtime. It will be called on a regular interval, and
    /// only when any event handler has marked the redraw flag in EventContext as true. By
    /// explicitly requiring setting the redraw flag, vxfw can prevent excessive redraws for events
    /// which don't change state (ie mouse motion, unhandled key events, etc)
    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Model = @ptrCast(@alignCast(ptr));
        // The DrawContext is inspired from Flutter. Each widget will receive a minimum and maximum
        // constraint. The minimum constraint will always be set, even if it is set to 0x0. The
        // maximum constraint can have null width and/or height - meaning there is no constraint in
        // that direction and the widget should take up as much space as it needs. By calling size()
        // on the max, we assert that it has some constrained size. This is *always* the case for
        // the root widget - the maximum size will always be the size of the terminal screen.
        const max_size = ctx.max.size();

        // The DrawContext also contains an arena allocator that can be used for each frame. The
        // lifetime of this allocation is until the next time we draw a frame. This is useful for
        // temporary allocations such as the one below: we have an integer we want to print as text.
        // We can safely allocate this with the ctx arena since we only need it for this frame.
        const count_text = try std.fmt.allocPrint(ctx.arena, "{d}", .{self.count});
        const text: vxfw.Text = .{ .text = count_text };

        // Each widget returns a Surface from its draw function. A Surface contains the rectangular
        // area of the widget, as well as some information about the surface or widget: can we focus
        // it? does it handle the mouse?
        //
        // It DOES NOT contain the location it should be within its parent. Only the parent can set
        // this via a SubSurface. Here, we will return a Surface for the root widget (Model), which
        // has two SubSurfaces: one for the text and one for the button. A SubSurface is a Surface
        // with an offset and a z-index - the offset can be negative. This lets a parent draw a
        // child and place it within itself
        const text_child: vxfw.SubSurface = .{
            .origin = .{ .row = 0, .col = 0 },
            .surface = try text.draw(ctx),
        };

        const button_child: vxfw.SubSurface = .{
            .origin = .{ .row = 2, .col = 0 },
            .surface = try self.button.draw(ctx.withConstraints(
                ctx.min,
                // Here we explicitly set a new maximum size constraint for the Button. A Button will
                // expand to fill its area and must have some hard limit in the maximum constraint
                .{ .width = 16, .height = 3 },
            )),
        };

        // We also can use our arena to allocate the slice for our SubSurfaces. This slice only
        // needs to live until the next frame, making this safe.
        const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
        children[0] = text_child;
        children[1] = button_child;

        return .{
            // A Surface must have a size. Our root widget is the size of the screen
            .size = max_size,
            .widget = self.widget(),
            // We didn't actually need to draw anything for the root. In this case, we can set
            // buffer to a zero length slice. If this slice is *not zero length*, the runtime will
            // assert that its length is equal to the size.width * size.height.
            .buffer = &.{},
            .children = children,
        };
    }

    /// The onClick callback for our button. This is also called if we press enter while the button
    /// has focus
    fn onClick(maybe_ptr: ?*anyopaque, ctx: *vxfw.EventContext) anyerror!void {
        const ptr = maybe_ptr orelse return;
        const self: *Model = @ptrCast(@alignCast(ptr));
        self.count +|= 1;
        return ctx.consumeAndRedraw();
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    var buffer: [1024]u8 = undefined;
    var app: vxfw.App = try .init(io, alloc, init.environ_map, &buffer);
    defer app.deinit();

    // We heap allocate our model because we will require a stable pointer to it in our Button
    // widget
    const model = try alloc.create(Model);
    defer alloc.destroy(model);

    // Set the initial state of our button
    model.* = .{
        .count = 0,
        .button = .{
            .label = "Click me!",
            .onClick = Model.onClick,
            .userdata = model,
        },
    };

    try app.run(model.widget(), .{});
}
```

#### Animations

These widgets redraw themselves for as long as they are on screen:

- `vxfw.Spinner` cycles through frames.
- `vxfw.Fade` fades a child in and out with `show` and `hide`.
- `vxfw.AnimatedImage` plays an image. The terminal plays it if it can.
- `vxfw.Animated` calls your draw function with a value from 0 to 1.

To move a value to a new target, such as a progress bar's length, use
`vaxis.animation.Transition`:

```zig
// In an event handler
self.progress.set(0.6, ctx.now());
ctx.redraw = true;

// In a draw function
const filled = self.progress.value(ctx.now);
surface.redrawAfter(self.progress.nextStep(ctx.now));
```

Without `redrawAfter`, the value changes only when something else causes a
redraw.

Free a widget only after a frame is drawn without it. `Fade` calls `onHidden`
after that frame, so the app can free the fade there. Call `stop` before you
free a `Fade` or `Animated` that may still run.

See [examples/animation.zig](examples/animation.zig).

An app with a custom event loop sets `DrawContext.now` to the awake clock's time
for each frame. It draws the next frame after `Surface.nextRedraw` milliseconds.

### Low level API

Vaxis requires three basic primitives to operate:

1. A TTY instance
2. An instance of Vaxis
3. An event loop

The library provides a general purpose posix TTY implementation, as well as a
multi-threaded event loop implementation. Users of the library are encouraged to
use the event loop of their choice. The event loop is responsible for reading
the TTY, passing the read bytes to the vaxis parser, and handling events.

A core feature of Vaxis is its ability to detect features via terminal queries
instead of relying on a terminfo database. This requires that the event loop
also handle these query responses and update the Vaxis.caps struct accordingly.
See the `Loop` implementation to see how this is done if writing your own event
loop.

```zig
const std = @import("std");
const vaxis = @import("vaxis");
const Cell = vaxis.Cell;
const TextInput = vaxis.widgets.TextInput;
const border = vaxis.widgets.border;

// This can contain internal events as well as Vaxis events.
// Internal events can be posted into the same queue as vaxis events to allow
// for a single event loop with exhaustive switching. Booya
const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    focus_in,
    foo: u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    // Initialize a tty
    var buffer: [1024]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &buffer);
    defer tty.deinit();

    // Initialize Vaxis
    var vx = try vaxis.init(io, alloc, init.environ_map, .{});
    // deinit takes an optional allocator. If your program is exiting, you can
    // choose to pass a null allocator to save some exit time.
    defer vx.deinit(alloc, tty.writer());


    // The event loop requires an intrusive init. We create an instance with
    // stable pointers to Vaxis and our TTY, then init the instance. Doing so
    // installs a signal handler for SIGWINCH on posix TTYs
    //
    // This event loop is thread safe. It reads the tty in a separate thread
    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);

    // Start the read loop. This puts the terminal in raw mode and begins
    // reading user input
    try loop.start();
    defer loop.stop();

    // Optionally enter the alternate screen
    try vx.enterAltScreen(tty.writer());

    // We'll adjust the color index every keypress for the border
    var color_idx: u8 = 0;

    // init our text input widget. The text input widget needs an allocator to
    // store the contents of the input
    var text_input = TextInput.init(alloc);
    defer text_input.deinit();

    // Sends queries to terminal to detect certain features. This should always
    // be called after entering the alt screen, if you are using the alt screen
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));

    while (true) {
        // nextEvent blocks until an event is in the queue
        const event = try loop.nextEvent();
        // exhaustive switching ftw. Vaxis will send events if your Event enum
        // has the fields for those events (ie "key_press", "winsize")
        switch (event) {
            .key_press => |key| {
                color_idx = switch (color_idx) {
                    255 => 0,
                    else => color_idx + 1,
                };
                if (key.matches('c', .{ .ctrl = true })) {
                    break;
                } else if (key.matches('l', .{ .ctrl = true })) {
                    vx.queueRefresh();
                } else {
                    try text_input.update(.{ .key_press = key });
                }
            },

            // winsize events are sent to the application to ensure that all
            // resizes occur in the main thread. This lets us avoid expensive
            // locks on the screen. All applications must handle this event
            // unless they aren't using a screen (IE only detecting features)
            //
            // The allocations are because we keep a copy of each cell to
            // optimize renders. When resize is called, we allocated two slices:
            // one for the screen, and one for our buffered screen. Each cell in
            // the buffered screen contains an ArrayList(u8) to be able to store
            // the grapheme for that cell. Each cell is initialized with a size
            // of 1, which is sufficient for all of ASCII. Anything requiring
            // more than one byte will incur an allocation on the first render
            // after it is drawn. Thereafter, it will not allocate unless the
            // screen is resized
            .winsize => |ws| try vx.resize(alloc, tty.writer(), ws),
            else => {},
        }

        // vx.window() returns the root window. This window is the size of the
        // terminal and can spawn child windows as logical areas. Child windows
        // cannot draw outside of their bounds
        const win = vx.window();

        // Clear the entire space because we are drawing in immediate mode.
        // vaxis double buffers the screen. This new frame will be compared to
        // the old and only updated cells will be drawn
        win.clear();

        // Create a style
        const style: vaxis.Style = .{
            .fg = .{ .index = color_idx },
        };

        // Create a bordered child window
        const child = win.child(.{
            .x_off = win.width / 2 - 20,
            .y_off = win.height / 2 - 3,
            .width = 40 ,
            .height = 3 ,
            .border = .{
                .where = .all,
                .style = style,
            },
        });

        // Draw the text_input in the child window
        text_input.draw(child);

        // Render the screen. Using a buffered writer will offer much better
	// performance, but is not required
        try vx.render(tty.writer());
    }
}
```

### Images

Vaxis does not decode images; the terminal does. `loadImage` sends a PNG as
it is, and `transmitImage` sends raw RGB or RGBA pixels. For any other format,
decode it with an image library and transmit the pixels. We recommend
[baskingspot/image](https://github.com/baskingspot/image): it reads PNG, JPEG,
GIF, WebP, TIFF, JPEG XL, and more, in pure Zig.

```zig
var reader: std.Io.Reader = .fixed(bytes);
var decoder: image.Decoder = try .initDetect(&reader, .{});
const config = try decoder.decodeConfig();
const pixels = try alloc.alloc(u8, image.PixelBuffer.len(.rgba8, config.width, config.height).?);
defer alloc.free(pixels);
const work = try alloc.alloc(u8, config.work_len);
defer alloc.free(work);
const dst = try image.PixelBuffer.init(pixels, .rgba8, config.width, config.height);
_ = try decoder.decodeFrame(dst, work) orelse return error.NoFrames;

const img = try vx.transmitImage(alloc, tty.writer(), pixels, @intCast(config.width), @intCast(config.height), .rgba);
```

Text drawn after an image hides the part below it. Text drawn before it stays
below:

```zig
try img.draw(win, .{ .scale = .contain });
popup.clear(); // Hides the part of the image below the popup
```

A cell with `transparent = true` draws nothing, so the text and images below it
stay visible.

Terminals evict images when their storage is full. To send images when they
first show, and again after an eviction, reserve an id for each one:

```zig
const id = try vx.reserveImageId(alloc);

// After drawing the images
for (vx.missingImages()) |missing| {
    const png = pngs.get(missing) orelse continue;
    _ = try vx.transmit(alloc, tty.writer(), .{ .bytes = png.bytes }, .{
        .format = .png,
        .width = png.width,
        .height = png.height,
        .id = missing,
        .batch = true,
    });
}
try vx.render(tty.writer());

// In the event loop
.graphics_reply => |reply| if (vx.handleGraphicsReply(reply)) {
    // Draw a new frame
},

// Once the app is done with the image. The next render frees it.
vx.releaseImageId(id);
```

The terminal reports an eviction only when a render places the image. Unchanged
images aren't placed again until `queueRefresh`.

A `vxfw.App` handles the replies and draws the new frame. Send the images in its
`image_loader`:

```zig
fn sendImage(ptr: *anyopaque, vx: *vaxis.Vaxis, tty: *std.Io.Writer, id: u32) anyerror!void {
    const model: *Model = @ptrCast(@alignCast(ptr));
    // Transmit the image with this id and `batch`. For a `vaxis.AnimatedImage`:
    if (model.image.owns(id)) try model.image.send(vx, model.alloc, tty, model.frames, .{ .batch = true });
}

try app.run(model.widget(), .{ .image_loader = .{ .userdata = model, .sendFn = sendImage } });
```

## C library

libvaxis can be built as a C library exposing the terminal input parser:
feed it bytes read from a tty and it produces key, mouse, paste, focus, and
terminal-capability events.

```sh
zig build lib
```

This installs `libvaxis.a`, `libvaxis.so`, and the `vaxis.h` header into
`zig-out`. The full interface is documented in
[include/vaxis.h](include/vaxis.h); a complete example lives at
[examples/c/parse.c](examples/c/parse.c).

When only one linkage is needed, use `zig build lib-static` or
`zig build lib-shared`. The combined `lib` step compiles the C API once and
reuses that object code for both library formats.

Events are opaque handles read through accessor functions, so event
payloads can grow without breaking the ABI. Event data is owned by the
parser and valid until the next parse call; nothing is freed by the caller.

```c
#include <vaxis.h>

vaxis_parser *parser = vaxis_parser_new();

const vaxis_event *event;
size_t consumed;
// bytes read from the tty
const uint8_t input[] = "\x1b[97:65;2u";
vaxis_parser_parse(parser, input, sizeof(input) - 1, &event, &consumed);
// vaxis_event_get_type(event) == VAXIS_EVENT_KEY_PRESS
// vaxis_event_key_matches(event, 'a', VAXIS_MOD_SHIFT) == true

vaxis_parser_free(parser);
```

## Contributing

Contributions are welcome. Please submit a PR on Github,
[tangled](https://tangled.sh/@rockorager.dev/libvaxis), or a patch on the
[mailing list](mailto:~rockorager/libvaxis@lists.sr.ht)

## Community

We use [Github Discussions](https://github.com/rockorager/libvaxis/discussions)
as the primary location for community support, showcasing what you are working
on, and discussing library features and usage.

We also have an IRC channel on libera.chat: join us in #vaxis.
