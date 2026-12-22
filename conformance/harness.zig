//! Runs a suite of checks against the terminal it runs in, and prints PASS,
//! FAIL or SKIP for each one.
//!
//! Options:
//!   --only NAME    run only the check NAME
//!   --no-visual    skip checks that need a person to look at the screen
//!   --report PATH  also write the results to PATH
//!
//! The exit code is 1 when a check fails, 2 for a bad argument, and 0
//! otherwise.

const std = @import("std");
const vaxis = @import("vaxis");

comptime {
    if (@import("builtin").os.tag == .windows) @compileError("conformance suites need a POSIX terminal");
}

pub const Result = union(enum) {
    pass,
    /// A pass with something to report
    note: []const u8,
    fail: []const u8,
    skip: []const u8,
};

pub const Check = struct {
    name: []const u8,
    run: *const fn (*Harness) anyerror!Result,
};

pub const Harness = struct {
    /// Freed after each check
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    tty: *vaxis.Tty,
    vx: *vaxis.Vaxis,
    visual: bool,
    parser: vaxis.Parser = .{},
    buf: [8192]u8 = undefined,
    len: usize = 0,

    pub fn writer(h: *Harness) *std.Io.Writer {
        return h.tty.writer();
    }

    /// Flushes, then sends DA1 and returns the events that arrive before
    /// its reply. Every terminal answers DA1, so an event that has not
    /// arrived by then will not arrive. In tmux the DA1 goes to the outer
    /// terminal, since tmux answers its own at once.
    pub fn sync(h: *Harness) ![]const vaxis.Event {
        if (h.vx.tmux)
            try vaxis.graphics.kitty.writePassthrough(h.writer(), vaxis.ctlseqs.primary_device_attrs)
        else
            try h.writer().writeAll(vaxis.ctlseqs.primary_device_attrs);
        try h.writer().flush();
        return h.waitDeviceAttributes();
    }

    /// Returns the events that arrive before a DA1 reply
    fn waitDeviceAttributes(h: *Harness) ![]const vaxis.Event {
        var events: std.ArrayList(vaxis.Event) = .empty;
        while (true) {
            const event = try h.nextEvent(2000) orelse return error.NoDeviceAttributes;
            if (event == .cap_da1) return events.items;
            try events.append(h.arena, event);
        }
    }

    /// Returns the terminal's cursor position, or null when it doesn't
    /// answer
    pub fn cursorPosition(h: *Harness) !?vaxis.Screen.Cursor {
        try h.vx.queryCursorPosition(h.writer());
        for (try h.sync()) |event| switch (event) {
            .cursor_position => |pos| return pos,
            else => {},
        };
        return null;
    }

    /// Shows `question` on the bottom row and waits for y or n. Returns
    /// error.NotInteractive with --no-visual.
    pub fn confirm(h: *Harness, question: []const u8) !bool {
        if (!h.visual) return error.NotInteractive;
        const win = h.vx.window();
        _ = win.printSegment(
            .{ .text = question, .style = .{ .reverse = true } },
            .{ .row_offset = win.height -| 1 },
        );
        try h.vx.render(h.writer());
        try h.writer().flush();
        while (try h.nextEvent(-1)) |event| switch (event) {
            .key_press => |key| {
                if (key.matches('y', .{})) return true;
                if (key.matches('n', .{})) return false;
            },
            else => {},
        };
        unreachable;
    }

    /// Returns the next event, or null when none arrives in `timeout_ms`
    /// (-1 waits forever). Text in the event is valid until the next call.
    fn nextEvent(h: *Harness, timeout_ms: i32) !?vaxis.Event {
        var waited: i32 = 0;
        while (true) {
            if (h.len > 0) {
                const result = try h.parser.parse(h.buf[0..h.len], h.arena);
                if (result.n > 0) {
                    std.mem.copyForwards(u8, h.buf[0 .. h.len - result.n], h.buf[result.n..h.len]);
                    h.len -= result.n;
                    if (result.event) |event| return event;
                    continue;
                }
            }
            if (h.len == h.buf.len) return error.InputTooLong;
            // A read returns nothing after 0.1 s (see readTimeout)
            const n = h.tty.read(h.buf[h.len..]) catch |err| switch (err) {
                error.EndOfStream => 0,
                else => return err,
            };
            if (n == 0) {
                if (timeout_ms >= 0) {
                    waited += 100;
                    if (waited >= timeout_ms) return null;
                }
                continue;
            }
            h.len += n;
        }
    }
};

/// Makes reads return nothing after 0.1 s without input. macOS poll
/// doesn't support terminals, so it can't time out reads.
fn readTimeout(tty: *vaxis.Tty) !void {
    var term = try std.posix.tcgetattr(tty.fd.handle);
    term.cc[@backingInt(std.posix.V.MIN)] = 0;
    term.cc[@backingInt(std.posix.V.TIME)] = 1;
    try std.posix.tcsetattr(tty.fd.handle, .NOW, term);
}

const Options = struct {
    only: ?[]const u8 = null,
    visual: bool = true,
    report: ?[]const u8 = null,
};

const Outcome = struct { name: []const u8, result: Result };

pub fn run(init: std.process.Init, checks: []const Check) !u8 {
    const persistent = init.arena.allocator();
    const opts = parseArgs(try init.minimal.args.toSlice(persistent)) catch {
        var err_buf: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        try stderr.interface.writeAll("usage: [--only NAME] [--no-visual] [--report PATH]\n");
        try stderr.interface.flush();
        return 2;
    };

    var identity: []const u8 = "";
    const outcomes = try runChecks(init, checks, opts, &identity);

    var report: std.Io.Writer.Allocating = .init(persistent);
    const w = &report.writer;
    const term = init.environ_map.get("TERM_PROGRAM") orelse init.environ_map.get("TERM") orelse "";
    try w.print("terminal: {s} ({s})\n", .{ identity, term });
    var failed: usize = 0;
    var passed: usize = 0;
    for (outcomes) |o| switch (o.result) {
        .pass => {
            passed += 1;
            try w.print("PASS {s}\n", .{o.name});
        },
        .note => |msg| {
            passed += 1;
            try w.print("PASS {s}: {s}\n", .{ o.name, msg });
        },
        .fail => |msg| {
            failed += 1;
            try w.print("FAIL {s}: {s}\n", .{ o.name, msg });
        },
        .skip => |msg| try w.print("SKIP {s}: {s}\n", .{ o.name, msg }),
    };
    try w.print("{d} passed, {d} failed, {d} skipped\n", .{ passed, failed, outcomes.len - passed - failed });

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    try out.interface.writeAll(report.written());
    try out.interface.flush();
    if (opts.report) |path| {
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = report.written() });
    }
    return if (failed > 0) 1 else 0;
}

fn runChecks(init: std.process.Init, checks: []const Check, opts: Options, identity: *[]const u8) ![]const Outcome {
    const io = init.io;
    const gpa = init.gpa;
    const persistent = init.arena.allocator();

    var buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &buffer);
    defer tty.deinit();
    var vx = try vaxis.init(io, gpa, init.environ_map, .{});
    defer vx.deinit(gpa, tty.writer());

    {
        var loop: vaxis.Loop(vaxis.Event) = .init(io, &tty, &vx);
        try loop.start();
        defer loop.stop();
        try vx.enterAltScreen(tty.writer());
        try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    }
    identity.* = try persistent.dupe(u8, vx.terminalVersion());
    try vx.resize(gpa, tty.writer(), try tty.getWinsize());
    try readTimeout(&tty);

    var check_arena: std.heap.ArenaAllocator = .init(gpa);
    defer check_arena.deinit();
    var h: Harness = .{
        .arena = check_arena.allocator(),
        .gpa = gpa,
        .io = io,
        .tty = &tty,
        .vx = &vx,
        .visual = opts.visual,
        .parser = .{ .cursor_position_requests = &vx.cursor_position_requests },
    };

    // The outer terminal's graphics replies arrive after tmux's own DA1,
    // and end with the outer DA1 that queryTerminal sent
    if (vx.tmux) {
        if (h.waitDeviceAttributes()) |events| {
            for (events) |event| switch (event) {
                .cap_kitty_graphics => vx.caps.kitty_graphics = true,
                .cap_kitty_graphics_features => |features| vx.addGraphicsFeatures(features),
                else => {},
            };
            vx.finishQueries();
        } else |err| switch (err) {
            error.NoDeviceAttributes => identity.* = try std.fmt.allocPrint(
                persistent,
                "{s}, passthrough off",
                .{identity.*},
            ),
            else => return err,
        }
    }

    var outcomes: std.ArrayList(Outcome) = .empty;
    for (checks) |check| {
        if (opts.only) |only| if (!std.mem.eql(u8, only, check.name)) continue;
        _ = check_arena.reset(.retain_capacity);
        vx.window().clear();
        const result: Result = check.run(&h) catch |err| switch (err) {
            error.NotInteractive => .{ .skip = "needs a person to look" },
            else => .{ .fail = @errorName(err) },
        };
        try outcomes.append(persistent, .{ .name = check.name, .result = switch (result) {
            .pass => .pass,
            .note => |msg| .{ .note = try persistent.dupe(u8, msg) },
            .fail => |msg| .{ .fail = try persistent.dupe(u8, msg) },
            .skip => |msg| .{ .skip = try persistent.dupe(u8, msg) },
        } });
    }

    vx.window().clear();
    try vx.render(tty.writer());
    try vx.exitAltScreen(tty.writer());
    try tty.writer().flush();
    return outcomes.items;
}

fn parseArgs(args: []const [:0]const u8) !Options {
    var opts: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--no-visual")) {
            opts.visual = false;
        } else if (std.mem.eql(u8, arg, "--only") and i + 1 < args.len) {
            i += 1;
            opts.only = args[i];
        } else if (std.mem.eql(u8, arg, "--report") and i + 1 < args.len) {
            i += 1;
            opts.report = args[i];
        } else {
            return error.InvalidArgument;
        }
    }
    return opts;
}
