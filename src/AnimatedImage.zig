//! An image with frames. The terminal plays it if it confirmed that it can.
//! Otherwise, vaxis sends each frame as an image, and the app draws the one
//! for the current time.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Image = @import("Image.zig");
const Vaxis = @import("Vaxis.zig");

const AnimatedImage = @This();

pub const Frame = struct {
    /// Pixels, or a PNG file's contents
    bytes: []const u8,
    /// Milliseconds to show the frame, at least 1
    gap_ms: u32,
};

pub const Options = struct {
    format: Image.TransmitFormat,
    /// Every frame's size in pixels
    width: u16,
    height: u16,
    /// How often to play the frames before stopping on the last one, or null to loop forever. 0 plays
    /// them once.
    plays: ?u32 = null,
};

pub const SendOptions = struct {
    /// Compress the frames with zlib before sending
    compress: bool = false,
    /// Send in the next render's synchronized update instead of flushing now
    batch: bool = false,
};

format: Image.TransmitFormat,
width: u16,
height: u16,
plays: ?u32,
/// The terminal plays the frames
native: bool,
/// One reserved id if the terminal plays the frames, and one for each frame otherwise
ids: []u32,
/// Milliseconds to show each frame
gaps: []u32,
/// When playback started, on the awake clock
started: std.Io.Timestamp,

/// Sends the frames and starts to play them. `frames` isn't used after that,
/// but another `send` needs the same frames. See `init`.
pub fn load(
    vx: *Vaxis,
    alloc: Allocator,
    tty: *std.Io.Writer,
    frames: []const Frame,
    opts: Options,
) !AnimatedImage {
    const gaps = try alloc.alloc(u32, frames.len);
    defer alloc.free(gaps);
    for (gaps, frames) |*gap, frame| gap.* = frame.gap_ms;
    var self: AnimatedImage = try .init(vx, alloc, gaps, opts);
    errdefer self.deinit(vx, alloc);
    try self.send(vx, alloc, tty, frames, .{});
    self.started = .now(vx.io, .awake);
    return self;
}

/// Creates an image without sending it, such as during a draw. `gaps` has the
/// milliseconds to show each frame. When the image is drawn, `Vaxis.missingImages`
/// lists an id that it `owns`. Then call `send`.
/// Playback starts now, even if the image is sent later.
///
/// `alloc` must be the allocator passed to `Vaxis.deinit` and `deinit`. Playback doesn't
/// change if the terminal confirms animations later. Every place that draws the
/// image shows the same frame. Create another for separate playback.
pub fn init(vx: *Vaxis, alloc: Allocator, gaps: []const u32, opts: Options) !AnimatedImage {
    if (!vx.caps.kitty_graphics) return error.NoGraphicsCapability;
    if (gaps.len == 0) return error.NoFrames;
    const native = gaps.len > 1 and vx.animationConfirmed();

    const own_gaps = try alloc.alloc(u32, gaps.len);
    errdefer alloc.free(own_gaps);
    for (own_gaps, gaps) |*own, gap| own.* = std.math.clamp(gap, 1, std.math.maxInt(i32));

    const ids = try alloc.alloc(u32, if (native) 1 else gaps.len);
    errdefer alloc.free(ids);
    var reserved: usize = 0;
    errdefer for (ids[0..reserved]) |id| vx.releaseImageId(id);
    for (ids) |*id| {
        id.* = try vx.reserveImageId(alloc);
        reserved += 1;
    }
    return .{
        .format = opts.format,
        .width = opts.width,
        .height = opts.height,
        .plays = opts.plays,
        .native = native,
        .ids = ids,
        .gaps = own_gaps,
        .started = .now(vx.io, .awake),
    };
}

/// Writes nothing. The next render frees the image in the terminal.
pub fn deinit(self: *AnimatedImage, vx: *Vaxis, alloc: Allocator) void {
    for (self.ids) |id| vx.releaseImageId(id);
    alloc.free(self.ids);
    alloc.free(self.gaps);
    self.* = undefined;
}

/// Sends the frames that the terminal doesn't have, such as after it evicted
/// them. Call it when `Vaxis.missingImages` lists an id that the image `owns`.
/// `frames` must have the sizes and gaps that the image was created with.
///
/// The terminal reports an eviction only when a render places the image. While
/// it plays an image that stays in place, call `Vaxis.queueRefresh` to find out.
pub fn send(
    self: *const AnimatedImage,
    vx: *Vaxis,
    alloc: Allocator,
    tty: *std.Io.Writer,
    frames: []const Frame,
    opts: SendOptions,
) !void {
    std.debug.assert(frames.len == self.gaps.len);
    for (self.ids, frames[0..self.ids.len]) |id, frame| {
        if (vx.hasImage(id)) continue;
        _ = try vx.transmit(alloc, tty, .{ .bytes = frame.bytes }, .{
            .format = self.format,
            .width = self.width,
            .height = self.height,
            .compress = opts.compress,
            .id = id,
            .batch = opts.batch,
        });
        if (!self.native) continue;
        // Without all frames, the image counts as missing
        errdefer vx.freeImage(tty, id);
        for (frames[1..], self.gaps[1..]) |next, gap| {
            try vx.addFrame(alloc, tty, self.image(0), .{ .bytes = next.bytes }, .{
                .format = self.format,
                .width = self.width,
                .height = self.height,
                .gap = @intCast(gap),
                .compress = opts.compress,
                .batch = opts.batch,
            });
        }
        const ended = self.position(.now(vx.io, .awake)).next_ms == null;
        if (ended) {
            try vx.animate(tty, self.image(0), .{
                .state = .stop,
                .current_frame = @intCast(self.gaps.len),
            }, .{ .batch = opts.batch });
        } else try self.play(vx, tty, .{ .batch = opts.batch });
    }
}

/// Whether an id from `Vaxis.missingImages` belongs to this image
pub fn owns(self: *const AnimatedImage, id: u32) bool {
    return std.mem.findScalar(u32, self.ids, id) != null;
}

/// Plays from the first frame again
pub fn restart(self: *AnimatedImage, vx: *Vaxis, tty: *std.Io.Writer, opts: Vaxis.AnimationOptions) !void {
    self.started = .now(vx.io, .awake);
    if (!self.native) return;
    // Only a stop resets the terminal's count of plays
    try vx.animate(tty, self.image(0), .{ .state = .stop }, opts);
    try self.play(vx, tty, opts);
}

fn play(self: *const AnimatedImage, vx: *Vaxis, tty: *std.Io.Writer, opts: Vaxis.AnimationOptions) !void {
    try vx.animate(tty, self.image(0), .{
        .state = .loop,
        // 1 loops forever, and n plays n - 1 times
        .loops = if (self.plays) |plays| @max(plays, 1) +| 1 else 1,
        .current_frame = 1,
        // The first frame has no gap until it is set
        .frame = 1,
        .gap = @intCast(self.gaps[0]),
    }, opts);
}

/// The image to draw at a time on the awake clock
pub fn imageAt(self: *const AnimatedImage, now: std.Io.Timestamp) Image {
    return self.image(if (self.native) 0 else self.position(now).index);
}

/// Time until `imageAt` returns another image, or null if it doesn't change
pub fn nextStep(self: *const AnimatedImage, now: std.Io.Timestamp) ?u32 {
    return if (self.native) null else self.position(now).next_ms;
}

fn image(self: *const AnimatedImage, index: usize) Image {
    return .init(self.ids[index], self.width, self.height);
}

const Position = struct { index: usize, next_ms: ?u32 };

fn position(self: *const AnimatedImage, now: std.Io.Timestamp) Position {
    const last = self.gaps.len - 1;
    if (last == 0) return .{ .index = 0, .next_ms = null };
    var length: u64 = 0;
    for (self.gaps) |gap| length += gap;
    const elapsed: u64 = @intCast(@max(self.started.durationTo(now).toMilliseconds(), 0));
    const final_run: u64 = if (self.plays) |plays| @max(plays, 1) - 1 else std.math.maxInt(u64);
    if (elapsed / length > final_run) return .{ .index = last, .next_ms = null };

    var rest = elapsed % length;
    for (self.gaps, 0..) |gap, index| {
        if (rest >= gap) {
            rest -= gap;
            continue;
        }
        if (index == last and elapsed / length == final_run) break;
        return .{ .index = index, .next_ms = @intCast(gap - rest) };
    }
    return .{ .index = last, .next_ms = null };
}

const testing = std.testing;

const TestTerminal = struct {
    env: std.process.Environ.Map,
    vx: Vaxis,
    out: std.Io.Writer.Allocating,

    fn init(self: *TestTerminal) !void {
        self.env = try testing.environ.createMap(testing.allocator);
        errdefer self.env.deinit();
        self.vx = try .init(testing.io, testing.allocator, &self.env, .{});
        self.out = .init(testing.allocator);
        self.vx.caps.kitty_graphics = true;
    }

    fn deinit(self: *TestTerminal) void {
        self.vx.deinit(testing.allocator, &self.out.writer);
        self.out.deinit();
        self.env.deinit();
        self.* = undefined;
    }

    /// The commands since the last call with the image ids replaced by their order in `ids`
    fn expect(self: *TestTerminal, ids: []const u32, want: []const []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var all: []const u8 = try std.mem.join(arena.allocator(), "", want);
        for (ids, 0..) |id, i| {
            const name = try arena.allocator().print("<{d}>", .{i});
            const digits = try arena.allocator().print("{d}", .{id});
            all = try std.mem.replaceOwned(u8, arena.allocator(), all, name, digits);
        }
        try testing.expectEqualStrings(all, self.out.written());
        self.out.clearRetainingCapacity();
    }
};

const test_frames = [_]Frame{
    .{ .bytes = &.{ 1, 2, 3 }, .gap_ms = 100 },
    .{ .bytes = &.{ 4, 5, 6 }, .gap_ms = 50 },
    .{ .bytes = &.{ 7, 8, 9 }, .gap_ms = 0 },
};

test "the terminal plays the frames if it confirmed support" {
    var term: TestTerminal = undefined;
    try term.init();
    defer term.deinit();
    term.vx.caps.kitty_graphics_features.animation = true;
    const tty = &term.out.writer;

    // The loop count, and the count in the protocol, where 1 is forever and n plays n - 1 times
    for ([_]struct { ?u32, []const u8 }{ .{ null, "v=1" }, .{ 1, "v=2" }, .{ 3, "v=4" } }) |case| {
        const plays, const loops = case;
        var anim: AnimatedImage = try .load(&term.vx, testing.allocator, tty, &test_frames, .{
            .format = .rgb,
            .width = 1,
            .height = 1,
            .plays = plays,
        });
        const id = anim.imageAt(.zero).id;
        const id_text = try testing.allocator.print("{d}", .{id});
        defer testing.allocator.free(id_text);
        const run = try std.mem.concat(testing.allocator, u8, &.{ ",", loops, ",c=1,r=1,z=100,q=1\x1b\\" });
        defer testing.allocator.free(run);
        try term.expect(&.{id}, &.{
            "\x1b_Gf=24,s=1,v=1,i=<0>,q=1;AQID\x1b\\",
            "\x1b_Ga=f,f=24,s=1,v=1,i=<0>,z=50,q=1;BAUG\x1b\\",
            "\x1b_Ga=f,f=24,s=1,v=1,i=<0>,z=1,q=1;BwgJ\x1b\\",
            "\x1b_Ga=a,i=<0>,s=3",
            run,
        });

        const later = anim.started.addDuration(.fromMilliseconds(120));
        try testing.expectEqual(id, anim.imageAt(later).id);
        try testing.expectEqual(null, anim.nextStep(later));

        // Only a stop resets the terminal's count of plays
        try anim.restart(&term.vx, tty, .{});
        try term.expect(&.{id}, &.{ "\x1b_Ga=a,i=<0>,s=1,q=1\x1b\\", "\x1b_Ga=a,i=<0>,s=3", run });

        anim.started = anim.started.subDuration(.fromMilliseconds(60_000));
        term.vx.markImagesMissing();
        try anim.send(&term.vx, testing.allocator, tty, &test_frames, .{});
        const stopped = try std.mem.concat(testing.allocator, u8, &.{ "a=a,i=", id_text, ",s=1,c=3,q=1" });
        defer testing.allocator.free(stopped);
        try testing.expectEqual(plays != null, std.mem.find(u8, term.out.written(), stopped) != null);
        term.out.clearRetainingCapacity();

        anim.deinit(&term.vx, testing.allocator);
        try testing.expectEqualStrings("", term.out.written());
        try term.vx.render(tty);
        try testing.expect(!term.vx.hasImage(id));
        try testing.expect(std.mem.find(u8, term.out.written(), "a=d,d=I") != null);
        term.out.clearRetainingCapacity();
    }
}

test "vaxis selects the frame if the terminal can't play it" {
    for ([_]bool{ false, true }) |guessed| {
        var term: TestTerminal = undefined;
        try term.init();
        defer term.deinit();
        term.vx.caps.kitty_graphics_features.animation = guessed;
        term.vx.caps.kitty_graphics_features_guessed = guessed;
        const tty = &term.out.writer;

        var anim: AnimatedImage = try .load(&term.vx, testing.allocator, tty, &test_frames, .{
            .format = .rgb,
            .width = 1,
            .height = 1,
            .plays = 2,
        });
        defer anim.deinit(&term.vx, testing.allocator);
        const ids = anim.ids;
        try testing.expectEqual(3, ids.len);
        for (ids) |id| try testing.expect(anim.owns(id));
        try testing.expect(!anim.owns(ids[2] + 1));
        try term.expect(ids, &.{
            "\x1b_Gf=24,s=1,v=1,i=<0>,q=1;AQID\x1b\\",
            "\x1b_Gf=24,s=1,v=1,i=<1>,q=1;BAUG\x1b\\",
            "\x1b_Gf=24,s=1,v=1,i=<2>,q=1;BwgJ\x1b\\",
        });

        // A run takes 151 ms. The last run stays on the last frame.
        for ([_]struct { i64, usize, ?u32 }{
            .{ -5, 0, 100 },
            .{ 0, 0, 100 },
            .{ 99, 0, 1 },
            .{ 100, 1, 50 },
            .{ 150, 2, 1 },
            .{ 151, 0, 100 },
            .{ 260, 1, 41 },
            .{ 301, 2, null },
            .{ 302, 2, null },
            .{ 5000, 2, null },
        }) |case| {
            const elapsed_ms, const index, const next = case;
            const now = anim.started.addDuration(.fromMilliseconds(elapsed_ms));
            try testing.expectEqual(ids[index], anim.imageAt(now).id);
            try testing.expectEqual(next, anim.nextStep(now));
        }
        anim.plays = null;
        try testing.expectEqual(ids[0], anim.imageAt(anim.started.addDuration(.fromMilliseconds(151 * 40))).id);

        term.vx.image_tracker.markFreed(ids[1], ids[1]);
        try anim.send(&term.vx, testing.allocator, tty, &test_frames, .{});
        try term.expect(ids, &.{"\x1b_Gf=24,s=1,v=1,i=<1>,q=1;BAUG\x1b\\"});

        const before = anim.started;
        try anim.restart(&term.vx, tty, .{});
        try testing.expect(anim.started.nanoseconds >= before.nanoseconds);
        try term.expect(ids, &.{});
    }
}

test "a failed send sends the whole animation again" {
    var term: TestTerminal = undefined;
    try term.init();
    defer term.deinit();
    term.vx.caps.kitty_graphics_features.animation = true;
    const tty = &term.out.writer;
    var anim: AnimatedImage = try .load(&term.vx, testing.allocator, tty, &test_frames, .{
        .format = .rgb,
        .width = 1,
        .height = 1,
    });
    defer anim.deinit(&term.vx, testing.allocator);

    // Compressed frames allocate, so the failing allocator can interrupt the
    // send part way through
    term.vx.markImagesMissing();
    term.out.clearRetainingCapacity();
    try anim.send(&term.vx, testing.allocator, tty, &test_frames, .{ .compress = true });
    const loaded = try testing.allocator.dupe(u8, term.out.written());
    defer testing.allocator.free(loaded);

    term.vx.markImagesMissing();
    var failures: usize = 0;
    while (true) : (failures += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = failures });
        term.out.clearRetainingCapacity();
        anim.send(&term.vx, failing.allocator(), tty, &test_frames, .{ .compress = true }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(!term.vx.hasImage(anim.ids[0]));
            continue;
        };
        break;
    }
    try testing.expect(failures > 1);
    try testing.expectEqualStrings(loaded, term.out.written());
}

test "init sends nothing until the image is on screen" {
    for ([_]bool{ false, true }) |native| {
        var term: TestTerminal = undefined;
        try term.init();
        defer term.deinit();
        term.vx.caps.kitty_graphics_features.animation = native;
        const tty = &term.out.writer;
        try term.vx.resize(testing.allocator, tty, .{ .cols = 4, .rows = 2, .x_pixel = 40, .y_pixel = 40 });
        term.out.clearRetainingCapacity();
        var anim: AnimatedImage = try .init(&term.vx, testing.allocator, &.{ 100, 50, 0 }, .{
            .format = .rgb,
            .width = 1,
            .height = 1,
        });
        defer anim.deinit(&term.vx, testing.allocator);
        try testing.expectEqual(native, anim.native);
        try testing.expectEqualSlices(u32, &.{ 100, 50, 1 }, anim.gaps);
        try testing.expectEqualStrings("", term.out.written());
        try testing.expectEqual(0, term.vx.missingImages().len);

        const shown = anim.imageAt(anim.started);
        try shown.draw(term.vx.window(), .{});
        try testing.expectEqualSlices(u32, &.{shown.id}, term.vx.missingImages());
        try anim.send(&term.vx, testing.allocator, tty, &test_frames, .{ .batch = true });
        try testing.expectEqual(0, term.vx.missingImages().len);
        for (anim.ids) |id| try testing.expect(term.vx.hasImage(id));
    }
}

test "load fails without graphics or with bad frames, and keeps nothing" {
    var term: TestTerminal = undefined;
    try term.init();
    defer term.deinit();
    const tty = &term.out.writer;
    const opts: Options = .{ .format = .rgb, .width = 1, .height = 1 };
    try testing.expectError(error.NoFrames, load(&term.vx, testing.allocator, tty, &.{}, opts));
    const bad = [_]Frame{ test_frames[0], .{ .bytes = &.{1}, .gap_ms = 10 } };
    try testing.expectError(error.InvalidImageSize, load(&term.vx, testing.allocator, tty, &bad, opts));
    try term.vx.render(tty);
    try testing.expectEqual(0, term.vx.image_tracker.entries.count());
    term.vx.caps.kitty_graphics = false;
    try testing.expectError(
        error.NoGraphicsCapability,
        load(&term.vx, testing.allocator, tty, &test_frames, opts),
    );
}

test "refAllDecls" {
    testing.refAllDecls(@This());
}
