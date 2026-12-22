//! Clipboard contents and replies for OSC 52 and the kitty clipboard protocol
//! (OSC 5522)

const std = @import("std");

/// The selection a reply is for
pub const Location = enum { clipboard, primary };

/// The clipboard's data for one MIME type
pub const Item = struct {
    mime: []const u8,
    data: []const u8,
    /// More MIME types for the same data. Only writes send them.
    aliases: []const []const u8 = &.{},
};

/// Reports whether `mime` is text/plain, with or without parameters such as
/// a charset. The match ignores case.
pub fn isPlainText(mime: []const u8) bool {
    const prefix = "text/plain";
    if (!std.ascii.startsWithIgnoreCase(mime, prefix)) return false;
    return mime.len == prefix.len or mime[prefix.len] == ';';
}

/// What to put on the clipboard
pub const Copy = union(enum) {
    /// Text, written to the clipboard with OSC 52
    text: []const u8,
    /// One item for each MIME type, written with OSC 5522 when the terminal
    /// supports it
    mime: struct {
        items: []const Item,
        location: Location = .clipboard,
    },
};

/// What to read from the clipboard. The reply arrives as a clipboard event.
pub const Request = union(enum) {
    /// Text from the clipboard, read with OSC 52
    text,
    /// The data in each of `types` that the selection has, read with OSC 5522
    /// when the terminal supports it
    mime: struct {
        /// MIME types, separated by spaces
        types: []const u8,
        location: Location = .clipboard,
        /// The password from a clipboard_types event, which reads a paste
        /// without a permission prompt. OSC 52 has no password.
        password: ?[]const u8 = null,
    },
};

/// The reply to a clipboard read. An OSC 52 reply has one text/plain item.
/// Free it with deinit, using the paste allocator.
pub const Contents = struct {
    location: Location = .clipboard,
    items: []const Item,

    /// Returns the data for `mime`, or null when the reply does not have it
    pub fn get(self: Contents, mime: []const u8) ?[]const u8 {
        for (self.items) |item| {
            if (std.mem.eql(u8, item.mime, mime)) return item.data;
        }
        return null;
    }

    pub fn deinit(self: Contents, alloc: std.mem.Allocator) void {
        for (self.items) |item| {
            alloc.free(item.mime);
            alloc.free(item.data);
        }
        alloc.free(self.items);
    }
};

/// The MIME types on the clipboard. The terminal sends them when the user
/// pastes while paste events (mode 5522) are on, and in reply to a read of
/// the "." type. Free them with deinit, using the paste allocator.
pub const Types = struct {
    location: Location = .clipboard,
    /// A one-time password. A read that sends it gets the pasted data without
    /// a permission prompt.
    password: ?[]const u8 = null,
    /// The MIME types, separated by whitespace
    list: []const u8,

    pub fn iterator(self: Types) std.mem.TokenIterator(u8, .any) {
        return std.mem.tokenizeAny(u8, self.list, " \t\r\n");
    }

    pub fn deinit(self: Types, alloc: std.mem.Allocator) void {
        if (self.password) |password| alloc.free(password);
        alloc.free(self.list);
    }
};

/// A clipboard read that failed
pub const Error = struct {
    location: Location = .clipboard,
    status: Status,

    pub const Status = enum {
        /// None of the requested types is available, or the selection is not
        /// (ENOSYS)
        unavailable,
        /// The system or the user refused the read (EPERM)
        denied,
        /// The terminal can not read now (EBUSY)
        busy,
        /// The reply grew past the parser's paste limit
        too_large,
        /// Any other status
        unknown,
    };
};

/// The terminal's reply to a clipboard write
pub const WriteStatus = enum {
    /// The clipboard holds the data (DONE)
    done,
    /// The system or the user refused the write (EPERM)
    denied,
    /// The terminal can not write now (EBUSY)
    busy,
    /// The selection is not available (ENOSYS)
    unavailable,
    /// The terminal failed to store the data (EIO)
    io,
    /// The terminal could not read a packet (EINVAL)
    invalid,
    /// The data is larger than the terminal accepts (EFBIG)
    too_large,
    /// Any other status
    unknown,
};
