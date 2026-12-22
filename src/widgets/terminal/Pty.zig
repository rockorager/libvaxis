//! A PTY pair

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const builtin = @import("builtin");

const Winsize = @import("../../main.zig").Winsize;

const Pty = @This();

pty: std.Io.File,
tty: std.Io.File,

/// ioctl requests for terminals
pub const T = switch (builtin.os.tag) {
    .macos => struct {
        pub const IOCSCTTY = 0x20007461;
        pub const IOCSWINSZ = 0x80087467;
    },
    else => posix.T,
};

/// opens a new tty/pty pair
pub fn init(io: std.Io) !Pty {
    switch (builtin.os.tag) {
        .linux => return openPtyLinux(io),
        .macos => return openPtyDarwin(io),
        else => @compileError("unsupported os"),
    }
}

/// closes the tty and pty
pub fn deinit(self: Pty, io: std.Io) void {
    self.pty.close(io);
    self.tty.close(io);
}

/// sets the size of the pty
pub fn setSize(self: Pty, ws: Winsize) !void {
    const winsize: posix.winsize = .{
        .row = @truncate(ws.rows),
        .col = @truncate(ws.cols),
        .xpixel = @truncate(ws.x_pixel),
        .ypixel = @truncate(ws.y_pixel),
    };
    if (!control(self.pty.handle, T.IOCSWINSZ, @intFromPtr(&winsize))) return error.SetWinsizeError;
}

fn openPtyLinux(io: std.Io) !Pty {
    const pty = try std.Io.Dir.openFileAbsolute(io, "/dev/ptmx", .{
        .mode = .read_write,
        .allow_ctty = false,
    });
    errdefer pty.close(io);

    // unlockpt
    var n: c_uint = 0;
    if (posix.system.ioctl(pty.handle, posix.T.IOCSPTLCK, @intFromPtr(&n)) != 0) return error.IoctlError;

    // ptsname
    if (posix.system.ioctl(
        pty.handle,
        @bitCast(@as(c_uint, posix.T.IOCGPTN)),
        @intFromPtr(&n),
    ) != 0) return error.IoctlError;
    var buf: [16]u8 = undefined;
    const sname = try std.mem.print(&buf, "/dev/pts/{d}", .{n});
    std.log.debug("pts: {s}", .{sname});

    const tty = try std.Io.Dir.openFileAbsolute(io, sname, .{
        .mode = .read_write,
        .allow_ctty = false,
    });

    return .{
        .pty = pty,
        .tty = tty,
    };
}

// std.system.ioctl defines `request` as c_int, which doesn't match Darwin, so we have to declare
// the function explicitly.
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

/// runs an ioctl request and returns whether it succeeded
pub fn control(fd: posix.fd_t, comptime request: u32, arg: usize) bool {
    return switch (builtin.os.tag) {
        .macos => ioctl(fd, request, arg) == 0,
        else => posix.system.ioctl(fd, request, arg) == 0,
    };
}

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname_r(fd: c_int, buf: [*]u8, len: usize) c_int;

fn openPtyDarwin(io: std.Io) !Pty {
    const flags: posix.O = .{ .ACCMODE = .RDWR, .NOCTTY = true };
    const fd = posix_openpt(@bitCast(flags));
    if (fd < 0) return error.OpenPtyFailed;

    switch (posix.errno(posix.system.fcntl(fd, posix.system.F.SETFD, @as(u32, posix.system.FD_CLOEXEC)))) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }

    const pty: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer pty.close(io);

    if (grantpt(fd) != 0) return error.IoctlError;
    if (unlockpt(fd) != 0) return error.IoctlError;
    var name: [128:0]u8 = @splat(0);
    if (ptsname_r(fd, &name, name.len) != 0) return error.IoctlError;

    const tty = try std.Io.Dir.openFileAbsolute(io, std.mem.sliceTo(&name, 0), .{
        .mode = .read_write,
        .allow_ctty = false,
    });

    return .{
        .pty = pty,
        .tty = tty,
    };
}
