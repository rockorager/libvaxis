const std = @import("std");
const testing = std.testing;

const uucode = @import("uucode");

const Color = @import("Cell.zig").Color;
const clipboard = @import("clipboard.zig");
const ctlseqs = @import("ctlseqs.zig");
const Event = @import("event.zig").Event;
const kitty = @import("graphics/kitty.zig");
const Key = @import("Key.zig");
const Winsize = @import("main.zig").Winsize;
const Mouse = @import("Mouse.zig");

const log = std.log.scoped(.vaxis_parser);

const Parser = @This();

/// The return type of our parse method. Contains an Event and the number of
/// bytes read from the buffer.
pub const Result = struct {
    event: ?Event,
    n: usize,
};

/// Shared cursor query state. The count and idle deadline are updated together
/// because requests and responses are handled on different threads.
///
/// It also owns the capability probe window. The two capability probes are
/// answered with cursor position reports, so while the window is open the
/// oldest requests are the probes, and every report is classified here, under
/// the same lock that the window is opened and closed with.
///
/// Invariant at every unlock: `count >= probes_owed`.
pub const CursorPositionRequests = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    count: usize = 0,
    last_request_at: std.Io.Timestamp = .zero,
    /// Open from openProbes until closeProbes.
    probe_window: bool = false,
    /// Probe reports still expected in this window.
    probes_owed: u2 = 0,
    /// The 0-based column each probe reported, in the order the probes were
    /// written; null when no report arrived.
    probe_cols: [probe_count]?u16 = @splat(null),

    /// Number of capability probes answered with a cursor position report.
    pub const probe_count = 2;

    /// What a cursor position report answers.
    pub const Claim = enum {
        /// Nothing was outstanding: the sequence is not a report.
        none,
        /// An application query.
        application,
        /// A capability probe; its column has been recorded.
        probe,
    };

    pub fn request(self: *CursorPositionRequests) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const now: std.Io.Timestamp = .now(self.io, .awake);
        self.expire(now);
        self.count += 1;
        self.last_request_at = now;
    }

    /// Register one application request. Refused while the probe window is
    /// open, so an application request is never registered ahead of the
    /// probes.
    pub fn requestApplication(self: *CursorPositionRequests) error{TerminalQueriesPending}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.probe_window) return error.TerminalQueriesPending;
        const now: std.Io.Timestamp = .now(self.io, .awake);
        self.expire(now);
        self.count += 1;
        self.last_request_at = now;
    }

    /// Cancel an application request whose write failed. A probe request is
    /// never taken: it is only answered by claim or cancelled by closeProbes.
    pub fn consume(self: *CursorPositionRequests) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.expire(std.Io.Timestamp.now(self.io, .awake));
        if (self.count <= self.probes_owed) return false;
        self.count -= 1;
        return true;
    }

    pub fn pending(self: *CursorPositionRequests) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.expire(std.Io.Timestamp.now(self.io, .awake));
        return self.count;
    }

    /// Open the capability probe window with every probe report owed.
    pub fn openProbes(self: *CursorPositionRequests) error{
        TerminalQueriesPending,
        CursorPositionQueriesPending,
    }!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const now: std.Io.Timestamp = .now(self.io, .awake);
        self.expire(now);
        // Once every probe has answered the count is zero, but the recorded
        // columns are not applied until the window closes.
        if (self.probe_window) return error.TerminalQueriesPending;
        if (self.count != 0) return error.CursorPositionQueriesPending;
        self.count = probe_count;
        self.probes_owed = probe_count;
        self.probe_cols = @splat(null);
        self.probe_window = true;
        self.last_request_at = now;
    }

    /// Classify a well-formed report and consume the request it answers.
    /// Terminals answer in the order the requests were written, and the probes
    /// are the oldest requests while the window is open, so the first reports
    /// are the probes.
    pub fn claim(self: *CursorPositionRequests, col: u16) Claim {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.expire(std.Io.Timestamp.now(self.io, .awake));
        if (self.count == 0) return .none;
        self.count -= 1;
        if (self.probes_owed == 0) return .application;
        self.probe_cols[probe_count - self.probes_owed] = col;
        self.probes_owed -= 1;
        return .probe;
    }

    /// Close the probe window, cancelling the probe reports still owed. Only
    /// the first call after openProbes returns the recorded columns; later
    /// calls return null.
    pub fn closeProbes(self: *CursorPositionRequests) ?[probe_count]?u16 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.probe_window) return null;
        std.debug.assert(self.count >= self.probes_owed);
        self.count -= self.probes_owed;
        self.probes_owed = 0;
        self.probe_window = false;
        return self.probe_cols;
    }

    fn expire(self: *CursorPositionRequests, now: std.Io.Timestamp) void {
        // The probe window has its own end (DA1, the query timeout, or
        // finishQueries), so a slow terminal's answer is still claimed.
        if (self.probe_window) return;
        if (self.last_request_at.durationTo(now).toNanoseconds() >= std.time.ns_per_s)
            self.count = 0;
    }
};

const mouse_bits = struct {
    const motion: u8 = 0b00100000;
    const buttons: u8 = 0b11000011;
    const shift: u8 = 0b00000100;
    const alt: u8 = 0b00001000;
    const ctrl: u8 = 0b00010000;
    const leave: u16 = 0b100000000;
};

// a buffer to temporarily store text in. We need this to encode
// text-as-codepoints
buf: [128]u8 = undefined,

/// Share Vaxis.cursor_position_requests when using a custom event loop. It is
/// needed both for cursor position reports and for the explicit width and
/// scaled text capability probes, whose answers are consumed here.
/// Without pending requests, CSI R sequences retain their F3 key meaning.
cursor_position_requests: ?*CursorPositionRequests = null,

/// The bracketed paste being collected between its start and end markers. Its
/// text is delivered as one event, which the application frees.
paste: ?Paste = null,

/// A paste is delivered in pieces of at least this many bytes, so a paste that
/// never ends cannot exhaust memory.
paste_limit: usize = 16 << 20,

/// An OSC sequence still arriving. It is collected so that a sequence longer
/// than the caller's read buffer does not fill it.
osc: ?Osc = null,

/// A clipboard read reply still arriving (OSC 5522)
clipboard_read: ?ClipboardRead = null,

const Paste = struct {
    text: std.ArrayList(u8),
    alloc: std.mem.Allocator,
};

const ClipboardRead = struct {
    alloc: std.mem.Allocator,
    location: clipboard.Location,
    password: ?[]u8 = null,
    items: std.ArrayList(Item) = .empty,
    size: usize = 0,

    const Item = struct {
        mime: []u8,
        data: std.ArrayList(u8) = .empty,
    };

    fn deinit(self: *ClipboardRead) void {
        if (self.password) |password| self.alloc.free(password);
        for (self.items.items) |*item| {
            self.alloc.free(item.mime);
            item.data.deinit(self.alloc);
        }
        self.items.deinit(self.alloc);
        self.* = undefined;
    }
};

const Osc = struct {
    bytes: std.ArrayList(u8),
    alloc: std.mem.Allocator,
    /// Set when the sequence grew past `paste_limit`. Its bytes are consumed
    /// but not kept.
    dropped: bool = false,
};

/// Releases a paste or OSC sequence that was still being collected when
/// parsing stopped.
pub fn deinit(self: *Parser) void {
    if (self.paste) |*paste| paste.text.deinit(paste.alloc);
    self.paste = null;
    if (self.osc) |*osc| osc.bytes.deinit(osc.alloc);
    self.osc = null;
    if (self.clipboard_read) |*read| read.deinit();
    self.clipboard_read = null;
    self.* = undefined;
}

/// Parse the first event from the input buffer. If a completion event is not
/// present, Result.event will be null and Result.n will be 0
///
/// If an unknown event is found, Result.event will be null and Result.n will be
/// greater than 0
pub fn parse(self: *Parser, input: []const u8, paste_allocator: ?std.mem.Allocator) !Result {
    std.debug.assert(input.len > 0);

    if (self.paste != null) return self.parsePaste(input);
    if (self.osc != null) {
        const result = try self.parseOscRest(input);
        // An ESC that is not ST ends the OSC; the sequence it begins is
        // parsed below.
        if (result.n != 0 or self.osc != null) return result;
    }

    // We gate this for len > 1 so we can detect singular escape key presses
    if (input[0] == 0x1b and input.len > 1) {
        // A marker split across reads falls through to the incomplete-sequence
        // path below, which asks for more input.
        if (input.len >= ctlseqs.bp_start.len and
            std.mem.eql(u8, input[0..ctlseqs.bp_start.len], ctlseqs.bp_start))
        {
            // A caller that parses without an allocator cannot collect the
            // text, so the markers are ignored and it arrives as key events.
            if (paste_allocator) |alloc| self.paste = .{ .text = .empty, .alloc = alloc };
            return .{ .event = null, .n = ctlseqs.bp_start.len };
        }
        switch (input[1]) {
            0x1B => if (input.len > 2 and (input[2] == '[' or input[2] == 'O')) {
                // ESC before a CSI or SS3 sequence is its alt prefix (rxvt
                // sends Alt-Left as ESC ESC [ D). A sequence that is not a
                // key keeps its meaning.
                var inner = try self.parse(input[1..], paste_allocator);
                if (inner.n == 0) return inner;
                inner.n += 1;
                if (inner.event) |*event| switch (event.*) {
                    .key_press, .key_release => |*key| key.mods.alt = true,
                    else => {},
                };
                return inner;
            } else return .{
                .event = .{ .key_press = .{ .codepoint = Key.escape, .mods = .{ .alt = true } } },
                .n = 2,
            },
            0x4F => return parseSs3(input),
            0x50 => return parseDcs(input), // DCS
            0x58 => return skipUntilSt(input), // SOS
            0x5B => return parseCsi(input, &self.buf, self.cursor_position_requests), // CSI
            0x5D => return self.parseOscStart(input, paste_allocator),
            0x5E => return skipUntilSt(input), // PM
            0x5F => return parseApc(input),
            // Alt with a multi-byte character is the whole character, once
            // it has all arrived, not its lead byte.
            0x80...0xFF => switch (utf8Start(input[1..])) {
                .whole => |len| return .{
                    .event = .{
                        .key_press = .{
                            // ziglint-ignore: Z011 -- std has no replacement
                            .codepoint = std.unicode.utf8Decode(input[1..][0..len]) catch unreachable,
                            .mods = .{ .alt = true },
                        },
                    },
                    .n = 1 + len,
                },
                .partial => return .{ .event = null, .n = 0 },
                // A malformed one is Alt with a replacement character, as
                // in ground state; the byte that broke it is read on its own.
                .malformed => |len| return .{
                    .event = .{ .key_press = .{ .codepoint = 0xFFFD, .mods = .{ .alt = true } } },
                    .n = 1 + len,
                },
            },
            else => {
                // Anything else is an "alt + <char>" keypress
                const key: Key = .{
                    .codepoint = input[1],
                    .mods = .{ .alt = true },
                };
                return .{
                    .event = .{ .key_press = key },
                    .n = 2,
                };
            },
        }
    } else return parseGround(input);
}

/// Collect the text of a bracketed paste as it arrives. Everything up to an
/// escape byte is text. An escape byte may start the end marker, so it is left
/// for the next call, and the read loop holds it until the marker is complete.
fn parsePaste(self: *Parser, input: []const u8) !Result {
    std.debug.assert(input.len > 0);
    const paste = &self.paste.?;

    const esc = std.mem.findScalar(u8, input, 0x1b) orelse input.len;
    const rest = input[esc..];
    const len = @min(rest.len, ctlseqs.bp_end.len);
    const is_marker = rest.len > 0 and std.mem.eql(u8, rest[0..len], ctlseqs.bp_end[0..len]);

    if (is_marker and rest.len >= ctlseqs.bp_end.len) {
        // A paste that arrives whole needs only an exact copy.
        const text = if (paste.text.items.len == 0)
            try paste.alloc.dupe(u8, input[0..esc])
        else blk: {
            try paste.text.appendSlice(paste.alloc, input[0..esc]);
            break :blk try paste.text.toOwnedSlice(paste.alloc);
        };
        self.paste = null;
        return .{
            .event = .{ .paste = text },
            .n = esc + ctlseqs.bp_end.len,
        };
    }
    if (is_marker and esc == 0) return .{ .event = null, .n = 0 };

    const n = if (is_marker or rest.len == 0) esc else esc + 1;
    try paste.text.appendSlice(paste.alloc, input[0..n]);
    if (paste.text.items.len < self.paste_limit) return .{ .event = null, .n = n };
    return .{
        .event = .{ .paste = try paste.text.toOwnedSlice(paste.alloc) },
        .n = n,
    };
}

/// Parses an OSC sequence. An incomplete one is collected when there is an
/// allocator, and the rest is read by parseOscRest.
fn parseOscStart(self: *Parser, input: []const u8, alloc: ?std.mem.Allocator) !Result {
    const result = try self.parseOsc(input, alloc);
    if (result.n != 0) return result;
    const a = alloc orelse return result;
    // A trailing ESC may begin the ST, so it waits for the next call.
    const n = if (input[input.len - 1] == 0x1b) input.len - 1 else input.len;
    if (n < 3) return result;
    self.osc = .{ .bytes = .empty, .alloc = a };
    try self.collectOsc(input[0..n]);
    return .{ .event = null, .n = n };
}

const OscTerminator = union(enum) {
    /// BEL at this index; the sequence is consumed through `i + 1`.
    bel: usize,
    /// ESC at this index followed by `\\`; consumed through `i + 2`.
    st: usize,
    /// Bare ESC not followed by `\\`: the malformed OSC ends before it.
    bare_esc: usize,
    /// ESC at this index at the end of the input: wait for the next byte.
    trailing_esc: usize,
    /// No BEL or ESC in the input.
    none,
};

/// Locates the first BEL or ESC from `start` in a single forward pass, so the
/// cost is bounded by this sequence, not by what follows it in the buffer. It
/// checks 16 bytes at a time because a large OSC 52 reply has a long body.
fn findOscTerminator(input: []const u8, start: usize) OscTerminator {
    const Chunk = @Vector(16, u8);
    var i = start;
    const found: usize = found: {
        while (i + 16 <= input.len) : (i += 16) {
            const chunk: Chunk = input[i..][0..16].*;
            const hits = (chunk == @as(Chunk, @splat(0x07))) | (chunk == @as(Chunk, @splat(0x1b)));
            if (std.simd.firstTrue(hits)) |offset| break :found i + offset;
        }
        while (i < input.len) : (i += 1) {
            if (input[i] == 0x07 or input[i] == 0x1b) break :found i;
        }
        return .none;
    };
    if (input[found] == 0x07) return .{ .bel = found };
    if (found + 1 == input.len) return .{ .trailing_esc = found };
    if (input[found + 1] == '\\') return .{ .st = found };
    return .{ .bare_esc = found };
}

/// Collects the rest of an OSC sequence, and parses it once its terminator
/// arrives.
fn parseOscRest(self: *Parser, input: []const u8) !Result {
    std.debug.assert(input.len > 0);
    const osc = &self.osc.?;
    const end: usize, const bel_terminated: bool = switch (findOscTerminator(input, 0)) {
        .bel => |i| .{ i + 1, true },
        .st => |i| .{ i + 2, false },
        .bare_esc => |i| {
            // ESC not followed by \ ends the malformed OSC and begins a new
            // sequence.
            osc.bytes.deinit(osc.alloc);
            self.osc = null;
            return .{ .event = null, .n = i };
        },
        .trailing_esc => |i| {
            try self.collectOsc(input[0..i]);
            return .{ .event = null, .n = i };
        },
        .none => {
            try self.collectOsc(input);
            return .{ .event = null, .n = input.len };
        },
    };

    defer {
        osc.bytes.deinit(osc.alloc);
        self.osc = null;
    }
    try self.collectOsc(input[0..end]);
    if (osc.dropped) return .{ .event = null, .n = end };
    const result = try self.parseOscComplete(osc.bytes.items, bel_terminated, osc.alloc);
    return .{ .event = result.event, .n = end };
}

fn collectOsc(self: *Parser, bytes: []const u8) !void {
    const osc = &self.osc.?;
    if (osc.dropped) return;
    if (osc.bytes.items.len + bytes.len > self.paste_limit) {
        osc.dropped = true;
        osc.bytes.clearAndFree(osc.alloc);
        return;
    }
    try osc.bytes.appendSlice(osc.alloc, bytes);
}

/// Reads one OSC 5522 packet: `key=value:key=value;payload`, where the
/// payload, mime and pw values are base64. Parses the metadata once for
/// write replies, read replies and their DATA packets, and decodes DATA
/// payloads straight into their destination item without a temporary copy.
fn parseClipboard5522(self: *Parser, body: []const u8, paste_allocator: ?std.mem.Allocator) !?Event {
    const meta_end = std.mem.findScalar(u8, body, ';') orelse body.len;
    const payload = if (meta_end < body.len) body[meta_end + 1 ..] else "";
    var kind: []const u8 = "";
    var status: []const u8 = "";
    var mime: ?[]const u8 = null;
    var password: ?[]const u8 = null;
    var location: clipboard.Location = .clipboard;
    var pairs = std.mem.splitScalar(u8, body[0..meta_end], ':');
    while (pairs.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        const key = pair[0..eq];
        const value = pair[eq + 1 ..];
        if (std.mem.eql(u8, key, "type")) kind = value;
        if (std.mem.eql(u8, key, "status")) status = value;
        if (std.mem.eql(u8, key, "mime")) mime = value;
        if (std.mem.eql(u8, key, "pw")) password = value;
        if (std.mem.eql(u8, key, "loc") and std.mem.eql(u8, value, "primary")) location = .primary;
    }

    if (std.mem.eql(u8, kind, "write")) {
        const statuses = [_]struct { []const u8, clipboard.WriteStatus }{
            .{ "DONE", .done },
            .{ "EPERM", .denied },
            .{ "EBUSY", .busy },
            .{ "ENOSYS", .unavailable },
            .{ "EIO", .io },
            .{ "EINVAL", .invalid },
            .{ "EFBIG", .too_large },
        };
        for (statuses) |entry| {
            if (std.mem.eql(u8, status, entry[0])) return .{ .clipboard_write = entry[1] };
        }
        return .{ .clipboard_write = .unknown };
    }
    if (!std.mem.eql(u8, kind, "read")) return null;
    const alloc = paste_allocator orelse return null;

    if (std.mem.eql(u8, status, "OK")) {
        self.endClipboardRead();
        self.clipboard_read = .{ .alloc = alloc, .location = location };
        if (password) |pw| self.clipboard_read.?.password = decodeBase64(alloc, pw) catch null;
        return null;
    }
    if (std.mem.eql(u8, status, "DATA")) {
        const read = &(self.clipboard_read orelse return null);
        if (read.password == null) {
            if (password) |pw| read.password = decodeBase64(alloc, pw) catch null;
        }
        const decoder = &std.base64.standard.Decoder;
        // Check the decoded size before allocating. A malformed payload length
        // abandons the read just as a failed decode does.
        const data_len = decoder.calcSizeForSlice(payload) catch {
            self.endClipboardRead();
            return null;
        };
        if (read.size > self.paste_limit or data_len > self.paste_limit - read.size) {
            const loc = read.location;
            self.endClipboardRead();
            return .{ .clipboard_error = .{ .location = loc, .status = .too_large } };
        }

        // Small MIME names decode on the stack so repeating the same MIME
        // across DATA packets stays allocation-free.
        const mime_text = mime orelse "";
        const mime_len = decoder.calcSizeForSlice(mime_text) catch {
            self.endClipboardRead();
            return null;
        };
        var stack_mime: [128]u8 = undefined;
        var heap_mime: ?[]u8 = null;
        defer if (heap_mime) |m| alloc.free(m);
        const mime_slice: []const u8 = blk: {
            if (mime_len <= stack_mime.len) {
                const buf = stack_mime[0..mime_len];
                decoder.decode(buf, mime_text) catch {
                    self.endClipboardRead();
                    return null;
                };
                break :blk buf;
            }
            const buf = try alloc.alloc(u8, mime_len);
            heap_mime = buf;
            decoder.decode(buf, mime_text) catch {
                self.endClipboardRead();
                return null;
            };
            break :blk buf;
        };
        const items = read.items.items;
        const append_item = items.len == 0 or !std.mem.eql(u8, items[items.len - 1].mime, mime_slice);
        if (append_item) {
            const owned = heap_mime orelse try alloc.dupe(u8, mime_slice);
            heap_mime = null;
            read.items.append(alloc, .{ .mime = owned }) catch |err| {
                alloc.free(owned);
                return err;
            };
        }

        // Decode directly into the item's buffer, growing it once.
        const item = &read.items.items[read.items.items.len - 1];
        const start = item.data.items.len;
        try item.data.resize(alloc, start + data_len);
        decoder.decode(item.data.items[start..][0..data_len], payload) catch {
            item.data.items.len = start;
            self.endClipboardRead();
            return null;
        };
        read.size += data_len;
        return null;
    }
    if (std.mem.eql(u8, status, "DONE")) {
        var read = self.clipboard_read orelse return null;
        self.clipboard_read = null;
        defer read.deinit();
        const items = read.items.items;
        if (items.len == 1 and std.mem.eql(u8, items[0].mime, ".")) {
            const types: clipboard.Types = .{
                .location = read.location,
                .password = read.password,
                .list = try items[0].data.toOwnedSlice(alloc),
            };
            read.password = null;
            return .{ .clipboard_types = types };
        }
        const out = try alloc.alloc(clipboard.Item, items.len);
        errdefer alloc.free(out);
        for (items, out) |*item, *o| {
            o.* = .{ .mime = item.mime, .data = try item.data.toOwnedSlice(alloc) };
            item.mime = &.{};
        }
        return .{ .clipboard = .{ .location = read.location, .items = out } };
    }

    self.endClipboardRead();
    const status_kind: clipboard.Error.Status = if (std.mem.eql(u8, status, "ENOSYS"))
        .unavailable
    else if (std.mem.eql(u8, status, "EPERM"))
        .denied
    else if (std.mem.eql(u8, status, "EBUSY"))
        .busy
    else
        .unknown;
    return .{ .clipboard_error = .{ .location = location, .status = status_kind } };
}

fn endClipboardRead(self: *Parser) void {
    if (self.clipboard_read) |*read| read.deinit();
    self.clipboard_read = null;
}

fn hasKey(keys: []const u8, key: u8) bool {
    var it = std.mem.splitScalar(u8, keys, ',');
    while (it.next()) |pair| {
        if (pair.len > 1 and pair[0] == key and pair[1] == '=') return true;
    }
    return false;
}

fn decodeBase64(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer alloc.free(out);
    try decoder.decode(out, text);
    return out;
}

/// How the UTF-8 character at the start of the input reads.
const Utf8Start = union(enum) {
    /// A whole character of this many bytes.
    whole: usize,
    /// The valid start of a character the input ends inside: the rest is
    /// still arriving.
    partial,
    /// A malformed character of this many bytes, Unicode's maximal subpart:
    /// the lead byte and the bytes after it that could still continue it. The
    /// byte that broke the character, such as Enter, is not part of it.
    malformed: usize,
};

fn utf8Start(input: []const u8) Utf8Start {
    const lead = input[0];
    const len: usize = switch (lead) {
        0x00...0x7F => return .{ .whole = 1 },
        0xC2...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF4 => 4,
        // A continuation byte, an overlong two-byte lead (C0, C1), or a lead
        // past U+10FFFF.
        else => return .{ .malformed = 1 },
    };
    for (1..len) |i| {
        if (i == input.len) return .partial;
        // The second byte's range depends on the lead: no overlong forms,
        // surrogates or scalars past U+10FFFF.
        const low: u8, const high: u8 = if (i > 1) .{ 0x80, 0xBF } else switch (lead) {
            0xE0 => .{ 0xA0, 0xBF },
            0xED => .{ 0x80, 0x9F },
            0xF0 => .{ 0x90, 0xBF },
            0xF4 => .{ 0x80, 0x8F },
            else => .{ 0x80, 0xBF },
        };
        if (input[i] < low or input[i] > high) return .{ .malformed = i };
    }
    return .{ .whole = len };
}

/// Parse ground state
inline fn parseGround(input: []const u8) !Result {
    std.debug.assert(input.len > 0);

    const b = input[0];
    // Printable ASCII is its own grapheme unless the next byte is non-ASCII:
    // a combining mark, ZWJ or prepend character can still join it, so every
    // other case keeps the UTF-8 and grapheme iterators.
    if (b >= 0x20 and b <= 0x7e and (input.len == 1 or input[1] < 0x80)) {
        return .{
            .event = .{ .key_press = .{ .codepoint = b, .text = input[0..1] } },
            .n = 1,
        };
    }
    var n: usize = 1;
    // ground state generates keypresses when parsing input. We
    // generally get ascii characters, but anything less than
    // 0x20 is a Ctrl+<c> keypress. We map these to lowercase
    // ascii characters when we can
    const key: Key = switch (b) {
        0x00 => .{ .codepoint = '@', .mods = .{ .ctrl = true } },
        0x08 => .{ .codepoint = Key.backspace },
        0x09 => .{ .codepoint = Key.tab },
        0x0A => .{ .codepoint = 'j', .mods = .{ .ctrl = true } },
        0x0D => .{ .codepoint = Key.enter },
        0x01...0x07,
        0x0B...0x0C,
        0x0E...0x1A,
        => .{ .codepoint = b + 0x60, .mods = .{ .ctrl = true } },
        0x1B => escape: {
            std.debug.assert(input.len == 1); // parseGround expects len == 1 with 0x1b
            break :escape .{
                .codepoint = Key.escape,
            };
        },
        0x7F => .{ .codepoint = Key.backspace },
        else => blk: {
            switch (utf8Start(input)) {
                .whole => |len| {
                    // A single whole codepoint cannot combine with another:
                    // skip the iterators when the input ends with it.
                    if (input.len == len) {
                        return .{
                            .event = .{
                                .key_press = .{
                                    // ziglint-ignore: Z011 -- std has no replacement
                                    .codepoint = std.unicode.utf8Decode(input[0..len]) catch unreachable,
                                    .text = input[0..len],
                                },
                            },
                            .n = len,
                        };
                    }
                },
                // Wait for the rest rather than emit a part of a character.
                .partial => return .{ .event = null, .n = 0 },
                .malformed => |len| {
                    n = len;
                    break :blk .{ .codepoint = 0xFFFD, .text = input[0..n] };
                },
            }
            var iter = uucode.utf8.Iterator.init(input);
            // return null if we don't have a valid codepoint
            const first_cp = iter.next() orelse return error.InvalidUTF8;

            n = std.unicode.utf8CodepointSequenceLength(first_cp) catch return error.InvalidUTF8;

            // Check if we have a multi-codepoint grapheme
            var code = first_cp;
            var grapheme_iter = uucode.grapheme.Iterator(uucode.utf8.Iterator).init(.init(input));
            var grapheme_len: usize = 0;
            var cp_count: usize = 0;

            while (grapheme_iter.nextCodePoint()) |result| {
                cp_count += 1;
                if (result.is_break) {
                    // Found the first grapheme boundary
                    grapheme_len = grapheme_iter.i;
                    break;
                }
            }

            if (grapheme_len > 0) {
                n = grapheme_len;
                if (cp_count > 1) {
                    code = Key.multicodepoint;
                }
            }

            break :blk .{ .codepoint = code, .text = input[0..n] };
        },
    };

    return .{
        .event = .{ .key_press = key },
        .n = n,
    };
}

inline fn parseSs3(input: []const u8) Result {
    if (input.len < 3) {
        return .{
            .event = null,
            .n = 0,
        };
    }
    const key: Key = switch (input[2]) {
        0x1B => return .{
            .event = null,
            .n = 2,
        },
        'A' => .{ .codepoint = Key.up },
        'B' => .{ .codepoint = Key.down },
        'C' => .{ .codepoint = Key.right },
        'D' => .{ .codepoint = Key.left },
        'E' => .{ .codepoint = Key.kp_begin },
        'F' => .{ .codepoint = Key.end },
        'H' => .{ .codepoint = Key.home },
        'P' => .{ .codepoint = Key.f1 },
        'Q' => .{ .codepoint = Key.f2 },
        'R' => .{ .codepoint = Key.f3 },
        'S' => .{ .codepoint = Key.f4 },
        else => {
            log.warn("unhandled ss3: {x}", .{input[2]});
            return .{
                .event = null,
                .n = 3,
            };
        },
    };
    return .{
        .event = .{ .key_press = key },
        .n = 3,
    };
}

inline fn parseApc(input: []const u8) Result {
    if (input.len < 3) {
        return .{
            .event = null,
            .n = 0,
        };
    }
    const end = std.mem.findScalarPos(u8, input, 2, 0x1b) orelse return .{
        .event = null,
        .n = 0,
    };
    if (input.len < end + 1 + 1) {
        return .{
            .event = null,
            .n = 0,
        };
    }
    const sequence = input[0 .. end + 1 + 1];

    switch (input[2]) {
        'G' => {
            const reply = kitty.Reply.parse(input[3..end]) catch return .{ .event = null, .n = sequence.len };
            // An image number marks the reply to a transmit, even when the
            // terminal picked a reserved id
            const query = reply.image_number == null;
            if (query and reply.image_id == ctlseqs.kitty_graphics_query_id) return .{
                .event = if (reply.result == .ok) .cap_kitty_graphics else null,
                .n = sequence.len,
            };
            if (query and reply.image_id == ctlseqs.kitty_graphics_feature_query_id) {
                const features = kitty.Features.fromReply(reply.keys) orelse return .{
                    .event = null,
                    .n = sequence.len,
                };
                return .{ .event = .{ .cap_kitty_graphics_features = features }, .n = sequence.len };
            }
            if (query and reply.image_id == ctlseqs.kitty_graphics_probe_id) {
                if (reply.result != .ok) return .{ .event = null, .n = sequence.len };
                // The frame's reply carries its number in r
                const features: kitty.Features = if (reply.placement_id != null)
                    .{ .placeholders = true }
                else if (hasKey(reply.keys, 'r'))
                    .{ .animation = true }
                else
                    return .{ .event = null, .n = sequence.len };
                return .{ .event = .{ .cap_kitty_graphics_features = features }, .n = sequence.len };
            }
            return .{ .event = .{ .graphics_reply = reply.status() }, .n = sequence.len };
        },
        else => return .{
            .event = null,
            .n = sequence.len,
        },
    }
}

const Framed = struct {
    /// Exclusive end of what the caller should consume, including the terminator.
    consumed: usize,
    /// Exclusive end of the string body, i.e. the index of the terminator.
    body_end: usize,
    /// False when the string ran into a bare ESC instead of a real terminator.
    terminated: bool,
};

/// Find the terminator of a string sequence. Returns null only when the bytes
/// so far could still become a terminated string, so the caller waits for more
/// input. A bare ESC that does not begin an ST ends the string without
/// terminating it: we consume up to that ESC and report it unterminated, rather
/// than swallowing the sequence that really starts there or waiting for bytes
/// that will never arrive.
///
/// `allow_bel` is true for OSC, which xterm permits to end with BEL, and false
/// for DCS, which ECMA-48 terminates with ST only.
fn frameString(input: []const u8, start: usize, allow_bel: bool) ?Framed {
    var i = start;
    while (i < input.len) : (i += 1) {
        if (allow_bel and input[i] == 0x07)
            return .{ .consumed = i + 1, .body_end = i, .terminated = true };
        if (input[i] == 0x1b) {
            // We need the byte after ESC to know whether this is an ST.
            if (i + 1 >= input.len) return null;
            if (input[i + 1] == '\\')
                return .{ .consumed = i + 2, .body_end = i, .terminated = true };
            return .{ .consumed = i, .body_end = i, .terminated = false };
        }
    }
    return null;
}

/// Parse a DCS (Device Control String). Terminals send the replies we actually
/// want here: XTVERSION is `ESC P > | <identity> ST`. Anything else is consumed
/// without an event so the reader stays in sync with the byte stream.
inline fn parseDcs(input: []const u8) Result {
    if (input.len < 3) return .{ .event = null, .n = 0 };
    const framed = frameString(input, 2, false) orelse return .{ .event = null, .n = 0 };
    const consumed = framed.consumed;
    if (!framed.terminated) return .{ .event = null, .n = consumed };
    const body = input[2..framed.body_end];

    // XTVERSION reply: DCS > | <terminal identity> ST. The identity borrows the
    // caller's input: it is short, it arrives once at startup, and requiring an
    // allocator here meant the reply was dropped whenever the application did not
    // enable the optional clipboard allocator. Consumers must copy it.
    if (body.len >= 3 and body[0] == '>' and body[1] == '|')
        return .{ .event = .{ .terminal_version = body[2..] }, .n = consumed };

    return .{ .event = null, .n = consumed };
}

/// Skips sequences until we see an ST (String Terminator, ESC \)
inline fn skipUntilSt(input: []const u8) Result {
    if (input.len < 3) {
        return .{
            .event = null,
            .n = 0,
        };
    }
    const end = std.mem.findScalarPos(u8, input, 2, 0x1b) orelse return .{
        .event = null,
        .n = 0,
    };
    if (input.len < end + 1 + 1) {
        return .{
            .event = null,
            .n = 0,
        };
    }
    const sequence = input[0 .. end + 1 + 1];
    return .{
        .event = null,
        .n = sequence.len,
    };
}

/// Parses an OSC sequence
fn parseOsc(self: *Parser, input: []const u8, paste_allocator: ?std.mem.Allocator) !Result {
    if (input.len < 3) {
        return .{
            .event = null,
            .n = 0,
        };
    }
    switch (findOscTerminator(input, 2)) {
        .bel => |i| return self.parseOscComplete(input[0 .. i + 1], true, paste_allocator),
        .st => |i| return self.parseOscComplete(input[0 .. i + 2], false, paste_allocator),
        // ESC not followed by \: the OSC was never terminated and a new
        // escape sequence has begun. Consume the malformed OSC prefix and
        // leave the ESC for the next parse call.
        .bare_esc => |i| return .{ .event = null, .n = i },
        // No terminator yet, or a trailing ESC that may still become ST.
        .trailing_esc, .none => return .{ .event = null, .n = 0 },
    }
}

/// Parses a complete OSC sequence whose terminator is already known:
/// `sequence` includes the BEL or ESC \ terminator.
fn parseOscComplete(
    self: *Parser,
    sequence: []const u8,
    bel_terminated: bool,
    paste_allocator: ?std.mem.Allocator,
) !Result {
    if (sequence.len < 3) return .{ .event = null, .n = sequence.len };
    const null_event: Result = .{ .event = null, .n = sequence.len };

    // the end of the payload, exclusive of the terminator. Searches and
    // slices must never go past this
    const payload_end = if (bel_terminated) sequence.len - 1 else sequence.len - 2;

    const semicolon_idx = std.mem.findScalarPos(u8, sequence[0..payload_end], 2, ';') orelse return null_event;
    const ps = std.fmt.parseUnsigned(u16, sequence[2..semicolon_idx], 10) catch return null_event;

    switch (ps) {
        4 => {
            const color_idx_delim = std.mem.findScalarPos(
                u8,
                sequence[0..payload_end],
                semicolon_idx + 1,
                ';',
            ) orelse return null_event;
            const ps_idx = std.fmt.parseUnsigned(
                u8,
                sequence[semicolon_idx + 1 .. color_idx_delim],
                10,
            ) catch return null_event;
            const color_spec = sequence[color_idx_delim + 1 .. payload_end];

            const color = Color.rgbFromSpec(color_spec) catch return null_event;
            const event: Color.Report = .{
                .kind = .{ .index = ps_idx },
                .value = color.rgb,
            };
            return .{
                .event = .{ .color_report = event },
                .n = sequence.len,
            };
        },
        10,
        11,
        12,
        => {
            const color_spec = sequence[semicolon_idx + 1 .. payload_end];

            const color = Color.rgbFromSpec(color_spec) catch return null_event;
            const event: Color.Report = .{
                .kind = switch (ps) {
                    10 => .fg,
                    11 => .bg,
                    12 => .cursor,
                    else => unreachable,
                },
                .value = color.rgb,
            };
            return .{
                .event = .{ .color_report = event },
                .n = sequence.len,
            };
        },
        52 => {
            const alloc = paste_allocator orelse return null_event;
            // OSC 52 ; c|p ; <base64 payload>
            if (semicolon_idx + 3 > payload_end or sequence[semicolon_idx + 2] != ';') return null_event;
            const location: clipboard.Location = switch (sequence[semicolon_idx + 1]) {
                'c' => .clipboard,
                'p' => .primary,
                else => return null_event,
            };
            const text = decodeBase64(alloc, sequence[semicolon_idx + 3 .. payload_end]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null_event,
            };
            errdefer alloc.free(text);
            const mime = try alloc.dupe(u8, "text/plain");
            errdefer alloc.free(mime);
            const items = try alloc.alloc(clipboard.Item, 1);
            items[0] = .{ .mime = mime, .data = text };
            return .{
                .event = .{ .clipboard = .{ .location = location, .items = items } },
                .n = sequence.len,
            };
        },
        5522 => {
            const body = sequence[semicolon_idx + 1 .. payload_end];
            return .{
                .event = try self.parseClipboard5522(body, paste_allocator),
                .n = sequence.len,
            };
        },
        7501 => {
            // Program status feature detection reply: OSC 7501 ; ? ST. Later
            // revisions may append pairs after the '?', which we ignore.
            const body = sequence[semicolon_idx + 1 .. payload_end];
            if (!std.mem.startsWith(u8, body, "?")) return null_event;
            return .{
                .event = .cap_program_status,
                .n = sequence.len,
            };
        },
        else => return null_event,
    }
}

inline fn parseCsi(input: []const u8, text_buf: []u8, cursor_position_requests: ?*CursorPositionRequests) Result {
    if (input.len < 3) {
        return .{
            .event = null,
            .n = 0,
        };
    }
    // We start iterating at index 2 to get past the '['
    const sequence = for (input[2..], 2..) |b, i| {
        switch (b) {
            0x40...0xFF => break input[0 .. i + 1],
            else => continue,
        }
    } else return .{ .event = null, .n = 0 };
    const null_event: Result = .{ .event = null, .n = sequence.len };

    const final = sequence[sequence.len - 1];
    if (final == 'R') report: {
        const pending = cursor_position_requests orelse break :report;
        var fields = std.mem.splitScalar(u8, sequence[2 .. sequence.len - 1], ';');
        const row_buf = fields.next().?;
        const col_buf = fields.next() orelse break :report;
        if (fields.next() != null) break :report;
        // Only a complete pair of positive decimal coordinates is a report.
        // Otherwise, preserve ordinary key parsing (e.g. CSI R or CSI 1;2:3R).
        for (row_buf) |b| if (!std.ascii.isDigit(b)) break :report;
        for (col_buf) |b| if (!std.ascii.isDigit(b)) break :report;
        const row = std.fmt.parseInt(u16, row_buf, 10) catch break :report;
        const col = std.fmt.parseInt(u16, col_buf, 10) catch break :report;
        if (row == 0 or col == 0) break :report;
        switch (pending.claim(col - 1)) {
            .none => break :report,
            // Recorded for Vaxis.finishQueries; the application never sees it.
            .probe => return null_event,
            .application => return .{
                .event = .{ .cursor_position = .{ .row = row - 1, .col = col - 1 } },
                .n = sequence.len,
            },
        }
    }
    switch (final) {
        'A', 'B', 'C', 'D', 'E', 'F', 'H', 'P', 'Q', 'R', 'S' => {
            // Legacy keys
            // CSI {ABCDEFHPQS}
            // CSI 1 ; modifier:event_type {ABCDEFHPQS}

            // Split first into fields delimited by ';'
            var field_iter = std.mem.splitScalar(u8, sequence[2 .. sequence.len - 1], ';');

            // skip the first field
            _ = field_iter.next(); //

            var key: Key = .{
                .codepoint = switch (final) {
                    'A' => Key.up,
                    'B' => Key.down,
                    'C' => Key.right,
                    'D' => Key.left,
                    'E' => Key.kp_begin,
                    'F' => Key.end,
                    'H' => Key.home,
                    'P' => Key.f1,
                    'Q' => Key.f2,
                    'R' => Key.f3,
                    'S' => Key.f4,
                    else => return null_event,
                },
            };

            const is_release = parseKeyFields(&field_iter, &key, text_buf) orelse return null_event;

            const event: Event = if (is_release) .{ .key_release = key } else .{ .key_press = key };
            return .{
                .event = event,
                .n = sequence.len,
            };
        },
        'Z' => {
            // Legacy keys
            // CSI Z
            return .{
                .event = .{ .key_press = .{
                    .codepoint = Key.tab,
                    .mods = .{ .shift = true },
                } },
                .n = sequence.len,
            };
        },
        '~' => {
            // Legacy keys
            // CSI number ~
            // CSI number ; modifier ~
            // CSI number ; modifier:event_type ; text_as_codepoint ~
            var field_iter = std.mem.splitScalar(u8, sequence[2 .. sequence.len - 1], ';');
            const number_buf = field_iter.next() orelse unreachable; // always will have one field
            const number = parseParam(u16, number_buf, null) orelse return null_event;

            var key: Key = .{
                .codepoint = switch (number) {
                    1, 7 => Key.home,
                    2 => Key.insert,
                    3 => Key.delete,
                    4, 8 => Key.end,
                    5 => Key.page_up,
                    6 => Key.page_down,
                    11 => Key.f1,
                    12 => Key.f2,
                    13 => Key.f3,
                    14 => Key.f4,
                    15 => Key.f5,
                    17 => Key.f6,
                    18 => Key.f7,
                    19 => Key.f8,
                    20 => Key.f9,
                    21 => Key.f10,
                    23 => Key.f11,
                    24 => Key.f12,
                    27 => return parseModifiedKey(&field_iter, sequence.len),
                    57427 => Key.kp_begin,
                    else => return null_event,
                },
            };

            const is_release = parseKeyFields(&field_iter, &key, text_buf) orelse return null_event;

            const event: Event = if (is_release) .{ .key_release = key } else .{ .key_press = key };
            return .{
                .event = event,
                .n = sequence.len,
            };
        },

        'I' => return .{ .event = .focus_in, .n = sequence.len },
        'O' => return .{ .event = .focus_out, .n = sequence.len },
        'M', 'm' => return parseMouse(sequence, input),
        'c' => {
            // Primary DA (CSI ? Pm c)
            std.debug.assert(sequence.len >= 4); // ESC [ ? c == 4 bytes
            switch (input[2]) {
                '?' => return .{ .event = .cap_da1, .n = sequence.len },
                else => return null_event,
            }
        },
        'n' => {
            // Device Status Report
            // CSI Ps n
            // CSI ? Ps n
            std.debug.assert(sequence.len >= 3);
            switch (sequence[2]) {
                '?' => {
                    const delim_idx = std.mem.findScalarPos(u8, input, 3, ';') orelse return null_event;
                    const ps = std.fmt.parseUnsigned(u16, input[3..delim_idx], 10) catch return null_event;
                    switch (ps) {
                        997 => {
                            // Color scheme update (CSI 997 ; Ps n)
                            // ziglint-ignore: Z024 -- URL
                            // See https://github.com/contour-terminal/contour/blob/master/docs/vt-extensions/color-palette-update-notifications.md
                            switch (sequence[delim_idx + 1]) {
                                '1' => return .{
                                    .event = .{ .color_scheme = .dark },
                                    .n = sequence.len,
                                },
                                '2' => return .{
                                    .event = .{ .color_scheme = .light },
                                    .n = sequence.len,
                                },
                                else => return null_event,
                            }
                        },
                        else => return null_event,
                    }
                },
                else => return null_event,
            }
        },
        't' => {
            // XTWINOPS
            // Split first into fields delimited by ';'
            var iter = std.mem.splitScalar(u8, sequence[2 .. sequence.len - 1], ';');
            const ps = iter.first();
            if (std.mem.eql(u8, "48", ps)) {
                // in band window resize
                // CSI 48 ; height ; width ; height_pix ; width_pix t
                const height_char = iter.next() orelse return null_event;
                const width_char = iter.next() orelse return null_event;
                const height_pix = iter.next() orelse "0";
                const width_pix = iter.next() orelse "0";

                const winsize: Winsize = .{
                    .rows = std.fmt.parseUnsigned(u16, height_char, 10) catch return null_event,
                    .cols = std.fmt.parseUnsigned(u16, width_char, 10) catch return null_event,
                    .x_pixel = std.fmt.parseUnsigned(u16, width_pix, 10) catch return null_event,
                    .y_pixel = std.fmt.parseUnsigned(u16, height_pix, 10) catch return null_event,
                };
                return .{
                    .event = .{ .winsize = winsize },
                    .n = sequence.len,
                };
            }
            return null_event;
        },
        'u' => {
            // Kitty keyboard
            // CSI unicode-key-code:alternate-key-codes ; modifiers:event-type ; text-as-codepoints u
            // Not all fields will be present. Only unicode-key-code is
            // mandatory

            if (sequence.len > 2 and sequence[2] == '?') return .{
                .event = .cap_kitty_keyboard,
                .n = sequence.len,
            };

            var key: Key = .{
                .codepoint = undefined,
            };
            // Split first into fields delimited by ';'
            var field_iter = std.mem.splitScalar(u8, sequence[2 .. sequence.len - 1], ';');

            { // field 1
                // unicode-key-code:shifted_codepoint:base_layout_codepoint
                const field_buf = field_iter.next() orelse unreachable; // There will always be at least one field
                var param_iter = std.mem.splitScalar(u8, field_buf, ':');
                const codepoint_buf = param_iter.next() orelse unreachable;
                key.codepoint = parseScalar(codepoint_buf) orelse return null_event;

                if (param_iter.next()) |shifted_cp_buf| {
                    key.shifted_codepoint = parseScalar(shifted_cp_buf);
                }
                if (param_iter.next()) |base_layout_buf| {
                    key.base_layout_codepoint = parseScalar(base_layout_buf);
                }
            }

            const is_release = parseKeyFields(&field_iter, &key, text_buf) orelse return null_event;

            {
                // We check if we have *only* shift, no text, and a printable character. This can
                // happen when we have disambiguate on and a key is pressed and encoded as CSI u,
                // for example shift + space can produce CSI 32 ; 2 u
                const mod_test: Key.Modifiers = .{
                    .shift = true,
                    .caps_lock = key.mods.caps_lock,
                    .num_lock = key.mods.num_lock,
                };
                if (key.text == null and
                    key.mods.eql(mod_test) and
                    key.codepoint <= std.math.maxInt(u8) and
                    std.ascii.isPrint(@intCast(key.codepoint)))
                {
                    // Encode the codepoint as upper
                    const upper = std.ascii.toUpper(@intCast(key.codepoint));
                    const n = std.unicode.utf8Encode(upper, text_buf) catch unreachable;
                    key.text = text_buf[0..n];
                    key.shifted_codepoint = upper;
                }
            }

            const event: Event = if (is_release)
                .{ .key_release = key }
            else
                .{ .key_press = key };

            return .{ .event = event, .n = sequence.len };
        },
        'y' => {
            // DECRPM (CSI ? Ps ; Pm $ y)
            const delim_idx = std.mem.findScalarPos(u8, input, 3, ';') orelse return null_event;
            const ps = std.fmt.parseUnsigned(u16, input[3..delim_idx], 10) catch return null_event;
            const pm = std.fmt.parseUnsigned(u8, input[delim_idx + 1 .. sequence.len - 2], 10) catch return null_event;
            switch (ps) {
                // Mouse Pixel reporting
                1016 => switch (pm) {
                    0, 4 => return null_event,
                    else => return .{ .event = .cap_sgr_pixels, .n = sequence.len },
                },
                // Unicode Core, see https://github.com/contour-terminal/terminal-unicode-core
                2027 => switch (pm) {
                    0, 4 => return null_event,
                    else => return .{ .event = .cap_unicode, .n = sequence.len },
                },
                // Color scheme reporting
                // ziglint-ignore: Z024 -- URL
                // See https://github.com/contour-terminal/contour/blob/master/docs/vt-extensions/color-palette-update-notifications.md
                2031 => switch (pm) {
                    0, 4 => return null_event,
                    else => return .{ .event = .cap_color_scheme_updates, .n = sequence.len },
                },
                // Kitty clipboard paste events, see https://rockorager.dev/misc/bracketed-paste-mime/
                5522 => switch (pm) {
                    0, 4 => return null_event,
                    else => return .{ .event = .cap_clipboard, .n = sequence.len },
                },
                else => return null_event,
            }
        },
        'q' => {
            // kitty multi cursor cap (CSI > 1;2;3;29;30;40;100;101 TRAILER) (TRAILER is " q")
            const second_final = sequence[sequence.len - 2];
            if (second_final != ' ') return null_event;
            // check for any digits. we're not too picky about checking the supported cursor types here
            for (sequence[0 .. sequence.len - 2]) |c| switch (c) {
                '0'...'9' => return .{ .event = .cap_multi_cursor, .n = sequence.len },
                else => continue,
            };
            return null_event;
        },
        else => return null_event,
    }
}

/// Parse a param buffer, returning a default value if the param was empty
inline fn parseParam(comptime T: type, buf: []const u8, default: ?T) ?T {
    if (buf.len == 0) return default;
    return std.fmt.parseInt(T, buf, 10) catch return null;
}

/// Reads the modifier_mask:event_type and text_as_codepoint[:text_as_codepoint]
/// fields that follow a key's number into `key`, as the CSI u, CSI ~ and CSI 1
/// letter keys share them. Returns whether the event is a release, or null
/// when a field cannot be parsed.
fn parseKeyFields(fields: *std.mem.SplitIterator(u8, .scalar), key: *Key, text_buf: []u8) ?bool {
    var is_release = false;
    if (fields.next()) |field_buf| {
        var param_iter = std.mem.splitScalar(u8, field_buf, ':');
        const modifier_buf = param_iter.next() orelse unreachable;
        const modifier_mask = parseParam(u8, modifier_buf, 1) orelse return null;
        key.mods = @bitCast(modifier_mask -| 1);
        if (param_iter.next()) |event_type_buf| {
            is_release = std.mem.eql(u8, event_type_buf, "3");
        }
    }
    if (fields.next()) |field_buf| {
        var param_iter = std.mem.splitScalar(u8, field_buf, ':');
        var total: usize = 0;
        while (param_iter.next()) |cp_buf| {
            const cp = parseParam(u21, cp_buf, null) orelse return null;
            const len = std.unicode.utf8CodepointSequenceLength(cp) catch return null;
            if (total + len > text_buf.len) return null;
            total += std.unicode.utf8Encode(cp, text_buf[total..]) catch return null;
        }
        key.text = text_buf[0..total];
    }
    return is_release;
}

/// A decimal Unicode scalar value: no surrogate, nothing past U+10FFFF.
fn parseScalar(buf: []const u8) ?u21 {
    const cp = parseParam(u21, buf, null) orelse return null;
    return if (std.unicode.utf8ValidCodepoint(cp)) cp else null;
}

/// xterm modifyOtherKeys, CSI 27 ; modifier ; code ~, which tmux (extended
/// keys in its default xterm format), xterm and Ghostty's legacy tables send.
/// The modifier is 1 + (Shift 1 | Alt 2 | Ctrl 4 | Super 8), the low bits of
/// Kitty's mask, and the code is the key's codepoint. It is a press with no
/// associated text. A malformed sequence is ignored, as other unknown keys.
fn parseModifiedKey(fields: *std.mem.SplitIterator(u8, .scalar), n: usize) Result {
    const null_event: Result = .{ .event = null, .n = n };
    const modifier_buf = fields.next() orelse return null_event;
    const code_buf = fields.next() orelse return null_event;
    if (fields.next() != null) return null_event;
    const modifier = parseParam(u8, modifier_buf, null) orelse return null_event;
    if (modifier < 1 or modifier > 16) return null_event;
    const code = parseScalar(code_buf) orelse return null_event;
    return .{
        .event = .{ .key_press = .{
            .codepoint = code,
            .mods = @bitCast(@as(u8, modifier - 1)),
        } },
        .n = n,
    };
}

/// Parse a mouse event
inline fn parseMouse(input: []const u8, full_input: []const u8) Result {
    const null_event: Result = .{ .event = null, .n = input.len };

    var button_mask: u16 = undefined;
    var px: i16 = undefined;
    var py: i16 = undefined;
    var xterm: bool = undefined;
    if (input.len == 3 and (input[2] == 'M') and full_input.len >= 6) {
        xterm = true;
        button_mask = full_input[3] - 32;
        px = full_input[4] - 32;
        py = full_input[5] - 32;
    } else if (input.len >= 4 and input[2] == '<') {
        xterm = false;
        const delim1 = std.mem.findScalarPos(u8, input, 3, ';') orelse return null_event;
        button_mask = parseParam(u16, input[3..delim1], null) orelse return null_event;
        const delim2 = std.mem.findScalarPos(u8, input, delim1 + 1, ';') orelse return null_event;
        px = parseParam(i16, input[delim1 + 1 .. delim2], 1) orelse return null_event;
        py = parseParam(i16, input[delim2 + 1 .. input.len - 1], 1) orelse return null_event;
    } else {
        return null_event;
    }

    if (button_mask & mouse_bits.leave > 0)
        return .{ .event = .mouse_leave, .n = if (xterm) 6 else input.len };

    const button: Mouse.Button = @fromBackingInt(@intCast(button_mask & mouse_bits.buttons));
    const motion = button_mask & mouse_bits.motion > 0;
    const shift = button_mask & mouse_bits.shift > 0;
    const alt = button_mask & mouse_bits.alt > 0;
    const ctrl = button_mask & mouse_bits.ctrl > 0;

    const mouse: Mouse = .{
        .button = button,
        .mods = .{
            .shift = shift,
            .alt = alt,
            .ctrl = ctrl,
        },
        .col = px -| 1,
        .row = py -| 1,
        .type = blk: {
            if (motion and button != Mouse.Button.none) {
                break :blk .drag;
            }
            if (motion and button == Mouse.Button.none) {
                break :blk .motion;
            }
            if (xterm) {
                if (button == Mouse.Button.none) {
                    break :blk .release;
                }
                break :blk .press;
            }
            if (input[input.len - 1] == 'm') break :blk .release;
            break :blk .press;
        },
    };
    return .{ .event = .{ .mouse = mouse }, .n = if (xterm) 6 else input.len };
}

test "parse: single xterm keypress" {
    const alloc = testing.allocator_instance.allocator();
    const input = "a";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = 'a',
        .text = "a",
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(1, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: single xterm keypress backspace" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x08";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = Key.backspace,
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(1, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: single xterm keypress with more buffer" {
    const alloc = testing.allocator_instance.allocator();
    const input = "ab";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = 'a',
        .text = "a",
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(1, result.n);
    try testing.expectEqualStrings(expected_key.text.?, result.event.?.key_press.text.?);
    try testing.expectEqualDeep(expected_event, result.event);
}

test "parse: xterm escape keypress" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{ .codepoint = Key.escape };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(1, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: xterm ctrl+a" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x01";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{ .codepoint = 'a', .mods = .{ .ctrl = true } };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(1, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: xterm alt+a" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1ba";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{ .codepoint = 'a', .mods = .{ .alt = true } };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(2, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: alt with a multi-byte character" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    // Option as Meta: ESC, then the whole character, not its lead byte.
    const result = try parser.parse("\x1b\xc3\xa9", alloc);
    const expected_key: Key = .{ .codepoint = 0xe9, .mods = .{ .alt = true } };
    try testing.expectEqual(3, result.n);
    try testing.expectEqual(@as(?Event, .{ .key_press = expected_key }), result.event);
    // The rest of the character has not arrived yet: wait for it.
    const partial = try parser.parse("\x1b\xc3", alloc);
    try testing.expectEqual(0, partial.n);
    try testing.expectEqual(@as(?Event, null), partial.event);
    // A byte that cannot start a character is Alt with a replacement.
    const replacement: ?Event = .{ .key_press = .{ .codepoint = 0xFFFD, .mods = .{ .alt = true } } };
    const invalid = try parser.parse("\x1b\xa9", alloc);
    try testing.expectEqual(2, invalid.n);
    try testing.expectEqual(replacement, invalid.event);
    // So is a broken character; the byte that broke it is read on its own.
    const broken = try parser.parse("\x1b\xc3\r", alloc);
    try testing.expectEqual(2, broken.n);
    try testing.expectEqual(replacement, broken.event);
}

test "parse: xterm key up" {
    const alloc = testing.allocator_instance.allocator();
    {
        // normal version
        const input = "\x1b[A";
        var parser: Parser = .{};
        const result = try parser.parse(input, alloc);
        const expected_key: Key = .{ .codepoint = Key.up };
        const expected_event: Event = .{ .key_press = expected_key };

        try testing.expectEqual(3, result.n);
        try testing.expectEqual(expected_event, result.event);
    }

    {
        // application keys version
        const input = "\x1bOA";
        var parser: Parser = .{};
        const result = try parser.parse(input, alloc);
        const expected_key: Key = .{ .codepoint = Key.up };
        const expected_event: Event = .{ .key_press = expected_key };

        try testing.expectEqual(3, result.n);
        try testing.expectEqual(expected_event, result.event);
    }
}

test "parse: xterm modifyOtherKeys" {
    var parser: Parser = .{};
    // Shift-Enter and Ctrl-Alt-c, as tmux and xterm send them.
    const shift_enter = try parser.parse("\x1b[27;2;13~", null);
    try testing.expectEqual(10, shift_enter.n);
    try testing.expectEqual(
        @as(?Event, .{ .key_press = .{ .codepoint = Key.enter, .mods = .{ .shift = true } } }),
        shift_enter.event,
    );
    const ctrl_alt_c = try parser.parse("\x1b[27;7;99~", null);
    try testing.expectEqual(
        @as(?Event, .{ .key_press = .{ .codepoint = 'c', .mods = .{ .alt = true, .ctrl = true } } }),
        ctrl_alt_c.event,
    );
    const super_tab = try parser.parse("\x1b[27;9;9~", null);
    try testing.expectEqual(
        @as(?Event, .{ .key_press = .{ .codepoint = Key.tab, .mods = .{ .super = true } } }),
        super_tab.event,
    );
    // CSI 27 ~ alone and malformed fields are consumed as unknown, never a key.
    for ([_][]const u8{
        "\x1b[27~",        "\x1b[27;0;13~",    "\x1b[27;17;13~",
        "\x1b[27;1~",      "\x1b[27;1;55296~", "\x1b[27;1;1114112~",
        "\x1b[27;1;13;1~", "\x1b[27;;13~",     "\x1b[27;2;~",
    }) |bytes| {
        const result = try parser.parse(bytes, null);
        try testing.expectEqual(@as(?Event, null), result.event);
        try testing.expectEqual(bytes.len, result.n);
    }
}

test "parse: kitty key codepoints must be Unicode scalars" {
    var parser: Parser = .{};
    // A surrogate or a value past U+10FFFF is no key: consume it as unknown.
    for ([_][]const u8{ "\x1b[55296u", "\x1b[1114112u", "\x1b[57343;2u" }) |bytes| {
        const result = try parser.parse(bytes, null);
        try testing.expectEqual(@as(?Event, null), result.event);
        try testing.expectEqual(bytes.len, result.n);
    }
    // Shifted and base layout codepoints that are not scalars are absent.
    const result = try parser.parse("\x1b[97:55296:1114112u", null);
    try testing.expectEqual(@as(?Event, .{ .key_press = .{ .codepoint = 'a' } }), result.event);
}

test "parse: xterm shift+up" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[1;2A";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{ .codepoint = Key.up, .mods = .{ .shift = true } };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(6, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: escape before a sequence is its alt prefix" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    // rxvt sends Alt-Left as ESC, then the Left sequence.
    const left = try parser.parse("\x1b\x1b[Db", alloc);
    try testing.expectEqual(4, left.n);
    try testing.expectEqual(
        @as(?Event, .{ .key_press = .{ .codepoint = Key.left, .mods = .{ .alt = true } } }),
        left.event,
    );
    const ss3 = try parser.parse("\x1b\x1bOA", alloc);
    try testing.expectEqual(4, ss3.n);
    try testing.expectEqual(
        @as(?Event, .{ .key_press = .{ .codepoint = Key.up, .mods = .{ .alt = true } } }),
        ss3.event,
    );
    // A sequence that is not a key keeps its meaning: the marker is consumed
    // and the parser starts collecting the paste.
    var paste_parser: Parser = .{};
    defer paste_parser.deinit();
    const paste = try paste_parser.parse("\x1b\x1b[200~b", alloc);
    try testing.expectEqual(7, paste.n);
    try testing.expectEqual(@as(?Event, null), paste.event);
    // The rest of the sequence has not arrived yet: wait for it.
    const partial = try parser.parse("\x1b\x1b[", alloc);
    try testing.expectEqual(0, partial.n);
    try testing.expectEqual(@as(?Event, null), partial.event);
    // ESC ESC alone is still Alt-Escape.
    const alt_escape = try parser.parse("\x1b\x1b", alloc);
    try testing.expectEqual(2, alt_escape.n);
    try testing.expectEqual(
        @as(?Event, .{ .key_press = .{ .codepoint = Key.escape, .mods = .{ .alt = true } } }),
        alt_escape.event,
    );
}

test "parse: xterm shift+tab" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[Z";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{ .codepoint = Key.tab, .mods = .{ .shift = true } };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(3, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: xterm insert" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[2~";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{ .codepoint = Key.insert, .mods = .{} };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: VT220 home and end" {
    const alloc = testing.allocator_instance.allocator();
    const cases = [_]struct { input: []const u8, codepoint: u21 }{
        .{ .input = "\x1b[1~", .codepoint = Key.home },
        .{ .input = "\x1b[4~", .codepoint = Key.end },
    };

    for (cases) |case| {
        var parser: Parser = .{};
        const result = try parser.parse(case.input, alloc);
        const expected_event: Event = .{ .key_press = .{ .codepoint = case.codepoint } };

        try testing.expectEqual(case.input.len, result.n);
        try testing.expectEqual(expected_event, result.event);
    }
}

/// Feeds input to the parser as the read loop does, and returns the events it
/// produced. Fails when the parser wants more input and none is left.
fn parseAll(parser: *Parser, input: []const u8, alloc: ?std.mem.Allocator, events: []Event) !usize {
    var count: usize = 0;
    var rest = input;
    while (rest.len > 0) {
        const result = try parser.parse(rest, alloc);
        if (result.n == 0) return error.NeedsMoreInput;
        rest = rest[result.n..];
        if (result.event) |event| {
            if (count == events.len) return error.TooManyEvents;
            events[count] = event;
            count += 1;
        }
    }
    return count;
}

fn expectPaste(event: Event, expected: []const u8) !void {
    const text = switch (event) {
        .paste => |text| text,
        else => return error.NotAPaste,
    };
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "parse: bracketed paste is one event" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [4]Event = undefined;

    const count = try parseAll(&parser, "\x1b[200~bracketed paste\x1b[201~", alloc, &events);
    try testing.expectEqual(1, count);
    try expectPaste(events[0], "bracketed paste");
    try testing.expect(parser.paste == null);
}

test "parse: paste text keeps escape sequences" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [4]Event = undefined;

    // In ground state ESC [ 3 1 m would be an SGR sequence.
    const count = try parseAll(&parser, "\x1b[200~a\x1b[31m\rb\x1b[201~", alloc, &events);
    try testing.expectEqual(1, count);
    try expectPaste(events[0], "a\x1b[31m\rb");
}

test "parse: paste waits for an end marker split across reads" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [4]Event = undefined;

    const count = try parseAll(&parser, "\x1b[200~text", alloc, &events);
    try testing.expectEqual(0, count);

    // The end marker arrives a piece at a time: none of it becomes text.
    for ([_][]const u8{ "\x1b", "\x1b[", "\x1b[2", "\x1b[20", "\x1b[201" }) |piece| {
        const result = try parser.parse(piece, alloc);
        try testing.expectEqual(0, result.n);
        try testing.expectEqual(@as(?Event, null), result.event);
    }

    const done = try parser.parse("\x1b[201~", alloc);
    try testing.expectEqual(6, done.n);
    try expectPaste(done.event.?, "text");
}

test "parse: a start marker inside a paste is text" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [4]Event = undefined;

    const count = try parseAll(&parser, "\x1b[200~a\x1b[200~b\x1b[201~", alloc, &events);
    try testing.expectEqual(1, count);
    try expectPaste(events[0], "a\x1b[200~b");
}

test "parse: a paste longer than the limit arrives in pieces" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{ .paste_limit = 4 };
    defer parser.deinit();
    var events: [4]Event = undefined;

    try testing.expectEqual(0, try parseAll(&parser, "\x1b[200~abc", alloc, &events));
    try testing.expectEqual(1, try parseAll(&parser, "de", alloc, &events));
    try expectPaste(events[0], "abcde");
    try testing.expectEqual(1, try parseAll(&parser, "f\x1b[201~", alloc, &events));
    try expectPaste(events[0], "f");
    try testing.expect(parser.paste == null);
}

test "parse: bracketed paste without an allocator arrives as keys" {
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [4]Event = undefined;

    const count = try parseAll(&parser, "\x1b[200~ab\x1b[201~", null, &events);
    try testing.expectEqual(2, count);
    try testing.expectEqual('a', events[0].key_press.codepoint);
    try testing.expectEqual('b', events[1].key_press.codepoint);
    try testing.expect(parser.paste == null);
}

test "parse: osc 52 reply is a clipboard event" {
    const alloc = testing.allocator;
    const input = "\x1b]52;c;b3NjNTIgcGFzdGU=\x1b\\";
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [1]Event = undefined;

    try testing.expectEqual(1, try parseAll(&parser, input, alloc, &events));
    try expectClipboardText(events[0], .clipboard, "osc52 paste");

    // A reply longer than the read buffer arrives in pieces. Each piece is
    // consumed, so the buffer never fills with one sequence.
    try testing.expectEqual(0, try parseAll(&parser, input[0..10], alloc, &events));
    try testing.expectEqual(0, try parseAll(&parser, input[10..23], alloc, &events));
    try testing.expectEqual(1, try parseAll(&parser, input[23..], alloc, &events));
    try expectClipboardText(events[0], .clipboard, "osc52 paste");
    try testing.expect(parser.osc == null);

    // The primary selection
    try testing.expectEqual(1, try parseAll(&parser, "\x1b]52;p;aGk=\x1b\\", alloc, &events));
    try expectClipboardText(events[0], .primary, "hi");
}

fn expectClipboardText(event: Event, location: clipboard.Location, expected: []const u8) !void {
    const contents = switch (event) {
        .clipboard => |contents| contents,
        else => return error.NotAClipboardReply,
    };
    defer contents.deinit(testing.allocator);
    try testing.expectEqual(location, contents.location);
    try testing.expectEqual(1, contents.items.len);
    try testing.expectEqualStrings(expected, contents.get("text/plain").?);
}

test "parse: an osc spanning reads ends at a new escape or the limit" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{ .paste_limit = 16 };
    defer parser.deinit();
    var events: [1]Event = undefined;

    // An ESC that does not start ST ends the OSC and begins a key.
    try testing.expectEqual(0, try parseAll(&parser, "\x1b]52;c;b3Nj", alloc, &events));
    try testing.expectEqual(1, try parseAll(&parser, "NTI\x1bx", alloc, &events));
    try testing.expectEqual('x', events[0].key_press.codepoint);
    try testing.expect(events[0].key_press.mods.alt);
    try testing.expect(parser.osc == null);

    // So does one that starts the next read.
    try testing.expectEqual(0, try parseAll(&parser, "\x1b]52;c;b3Nj", alloc, &events));
    try testing.expectEqual(1, try parseAll(&parser, "\x1b[A", alloc, &events));
    try testing.expectEqual(Key.up, events[0].key_press.codepoint);
    try testing.expect(parser.osc == null);

    // A sequence past the limit is consumed without an event, including when
    // its last piece crosses it.
    try testing.expectEqual(0, try parseAll(&parser, "\x1b]52;c;b3NjNTIgcGFzdGU=", alloc, &events));
    try testing.expectEqual(0, try parseAll(&parser, "\x1b\\", alloc, &events));
    try testing.expect(parser.osc == null);
    try testing.expectEqual(0, try parseAll(&parser, "\x1b]52;c;b3Nj", alloc, &events));
    try testing.expectEqual(0, try parseAll(&parser, "NTIg\x1b\\", alloc, &events));
    try testing.expect(parser.osc == null);
}

test "parse: osc 5522 paste event lists the clipboard types" {
    const alloc = testing.allocator;
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [1]Event = undefined;

    const count = try parseAll(&parser, "\x1b]5522;type=read:status=OK:pw=c2VjcmV0MTIz\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=Lg==:pw=c2VjcmV0MTIz;dGV4dC9wbGFpbgo=\x1b\\" ++
        "\x1b]5522;type=read:status=DONE:pw=c2VjcmV0MTIz\x1b\\", alloc, &events);
    try testing.expectEqual(1, count);
    const types = events[0].clipboard_types;
    defer types.deinit(alloc);
    try testing.expectEqual(.clipboard, types.location);
    try testing.expectEqualStrings("secret123", types.password.?);
    var iter = types.iterator();
    try testing.expectEqualStrings("text/plain", iter.next().?);
    try testing.expectEqual(null, iter.next());
    try testing.expect(parser.clipboard_read == null);
}

test "parse: osc 5522 read reply joins its chunks" {
    const alloc = testing.allocator;
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [1]Event = undefined;

    const count = try parseAll(&parser, "\x1b]5522;type=read:status=OK:loc=primary\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;SGVsbG8s\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;IHdvcmxkIQ==\x07" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9odG1s;PGI+Qm9sZCB0ZXh0PC9iPg==\x1b\\" ++
        "\x1b]5522;type=read:status=DONE\x1b\\", alloc, &events);
    try testing.expectEqual(1, count);
    const contents = events[0].clipboard;
    defer contents.deinit(alloc);
    try testing.expectEqual(.primary, contents.location);
    try testing.expectEqual(2, contents.items.len);
    try testing.expectEqualStrings("Hello, world!", contents.get("text/plain").?);
    try testing.expectEqualStrings("<b>Bold text</b>", contents.get("text/html").?);
    try testing.expectEqual(null, contents.get("image/png"));
}

test "parse: osc 5522 failed and malformed reads" {
    const alloc = testing.allocator;
    var parser: Parser = .{ .paste_limit = 4 };
    defer parser.deinit();
    var events: [2]Event = undefined;

    // An error status replaces the OK packet.
    try testing.expectEqual(1, try parseAll(&parser, "\x1b]5522;type=read:status=EPERM\x1b\\", alloc, &events));
    try testing.expectEqual(.denied, events[0].clipboard_error.status);

    // Data that is not base64 abandons the read.
    try testing.expectEqual(0, try parseAll(&parser, "\x1b]5522;type=read:status=OK\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;!!!!\x1b\\" ++
        "\x1b]5522;type=read:status=DONE\x1b\\", alloc, &events));
    try testing.expect(parser.clipboard_read == null);

    // A reply past the paste limit is an error, and the rest of it is dropped.
    try testing.expectEqual(1, try parseAll(&parser, "\x1b]5522;type=read:status=OK\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;SGVsbG8s\x1b\\" ++
        "\x1b]5522;type=read:status=DONE\x1b\\", alloc, &events));
    try testing.expectEqual(.too_large, events[0].clipboard_error.status);
}

test "parse: osc 5522 write replies" {
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [8]Event = undefined;

    // Write replies need no allocator.
    const count = try parseAll(&parser, "\x1b]5522;type=write:status=DONE\x1b\\" ++
        "\x1b]5522;type=write:status=EPERM\x1b\\" ++
        "\x1b]5522;type=write:status=EBUSY\x1b\\" ++
        "\x1b]5522;type=write:status=ENOSYS\x1b\\" ++
        "\x1b]5522;type=write:status=EIO\x1b\\" ++
        "\x1b]5522;type=write:status=EINVAL\x1b\\" ++
        "\x1b]5522;type=write:status=EFBIG\x1b\\" ++
        "\x1b]5522;id=a1:type=write:status=EWHAT\x1b\\", null, &events);
    try testing.expectEqual(8, count);
    const want = [_]clipboard.WriteStatus{ .done, .denied, .busy, .unavailable, .io, .invalid, .too_large, .unknown };
    for (want, events) |status, event| try testing.expectEqual(status, event.clipboard_write);
}

test "parse: focus_in" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[I";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_event: Event = .focus_in;

    try testing.expectEqual(3, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: focus_out" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[O";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_event: Event = .focus_out;

    try testing.expectEqual(3, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: kitty: shift+a without text reporting" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[97:65;2u";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = 'a',
        .shifted_codepoint = 'A',
        .mods = .{ .shift = true },
        .text = "A",
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(10, result.n);
    try testing.expectEqualDeep(expected_event, result.event);
}

test "parse: kitty: alt+shift+a without text reporting" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[97:65;4u";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = 'a',
        .shifted_codepoint = 'A',
        .mods = .{ .shift = true, .alt = true },
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(10, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: kitty: a without text reporting" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[97u";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = 'a',
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(5, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: kitty: release event" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[97;1:3u";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = 'a',
    };
    const expected_event: Event = .{ .key_release = expected_key };

    try testing.expectEqual(9, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: single codepoint" {
    const alloc = testing.allocator_instance.allocator();
    const input = "🙂";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = 0x1F642,
        .text = input,
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(4, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: single codepoint with more in buffer" {
    const alloc = testing.allocator_instance.allocator();
    const input = "🙂a";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = 0x1F642,
        .text = "🙂",
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(4, result.n);
    try testing.expectEqualDeep(expected_event, result.event);
}

test "parse: a malformed character covers only its maximal subpart" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    // A lead byte whose character the next byte breaks is one replacement
    // key; the byte that broke it, here Enter, is read on its own.
    const broken = try parser.parse("\xc3\r", alloc);
    try testing.expectEqual(1, broken.n);
    try testing.expectEqual(0xFFFD, broken.event.?.key_press.codepoint);
    try testing.expectEqualStrings("\xc3", broken.event.?.key_press.text.?);
    const enter = try parser.parse("\r", alloc);
    try testing.expectEqual(@as(?Event, .{ .key_press = .{ .codepoint = Key.enter } }), enter.event);
    // The valid prefix of a three-byte character stays in the replacement.
    const prefix = try parser.parse("\xe2\x82(", alloc);
    try testing.expectEqual(2, prefix.n);
    // A second byte outside its lead's range ends the subpart at the lead.
    const surrogate = try parser.parse("\xed\xa0\x80", alloc);
    try testing.expectEqual(1, surrogate.n);
}

test "parse: a character split across reads waits for the rest" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    // A valid prefix at the end of the input is a character still arriving,
    // never a key: emitting it would cut the character in two.
    for ([_][]const u8{ "\xe4", "\xe4\xb8", "\xf0\x9f", "\xf0\x9f\x98" }) |prefix| {
        const waiting = try parser.parse(prefix, alloc);
        try testing.expectEqual(0, waiting.n);
        try testing.expectEqual(@as(?Event, null), waiting.event);
    }
    const whole = try parser.parse("\xe4\xb8\xadZ", alloc);
    try testing.expectEqual(3, whole.n);
    try testing.expectEqual(0x4E2D, whole.event.?.key_press.codepoint);
    try testing.expectEqualStrings("\xe4\xb8\xad", whole.event.?.key_press.text.?);
}

test "utf8Start: whole exactly when the standard library decodes the character" {
    // Every lead and second byte, with valid continuation bytes after them.
    for (0..256) |lead| for (0..256) |second| {
        const bytes = [4]u8{ @intCast(lead), @intCast(second), 0x80, 0x80 };
        const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch 1;
        const valid = std.unicode.utf8ValidateSlice(bytes[0..len]);
        switch (utf8Start(&bytes)) {
            .whole => |n| {
                try testing.expect(valid);
                try testing.expectEqual(len, n);
            },
            .malformed => |n| {
                try testing.expect(!valid);
                try testing.expectEqual(1, n);
            },
            .partial => return error.TestUnexpectedResult,
        }
    };
}

test "parse: multiple codepoint grapheme" {
    const alloc = testing.allocator_instance.allocator();
    const input = "👩‍🚀";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = Key.multicodepoint,
        .text = input,
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: multiple codepoint grapheme with more after" {
    const alloc = testing.allocator_instance.allocator();
    const input = "👩‍🚀abc";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = Key.multicodepoint,
        .text = "👩‍🚀",
    };

    try testing.expectEqual(expected_key.text.?.len, result.n);
    const actual = result.event.?.key_press;
    try testing.expectEqualStrings(expected_key.text.?, actual.text.?);
    try testing.expectEqual(expected_key.codepoint, actual.codepoint);
}

test "parse: flag emoji" {
    const alloc = testing.allocator_instance.allocator();
    const input = "🇺🇸";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = Key.multicodepoint,
        .text = input,
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: combining mark" {
    const alloc = testing.allocator_instance.allocator();
    // a with combining acute accent (NFD form)
    const input = "a\u{0301}";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = Key.multicodepoint,
        .text = input,
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: skin tone emoji" {
    const alloc = testing.allocator_instance.allocator();
    const input = "👋🏿";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = Key.multicodepoint,
        .text = input,
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: text variation selector" {
    const alloc = testing.allocator_instance.allocator();
    // Heavy black heart with text variation selector
    const input = "❤︎";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = Key.multicodepoint,
        .text = input,
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: keycap sequence" {
    const alloc = testing.allocator_instance.allocator();
    const input = "1️⃣";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = Key.multicodepoint,
        .text = input,
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(expected_event, result.event);
}

test "parse: cursor position requests are counted" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    pending.request();
    pending.request();
    var parser: Parser = .{ .cursor_position_requests = &pending };
    const input = "\x1b[12;300R";

    // Every incomplete prefix leaves the request outstanding.
    for (2..input.len) |len| {
        const result = try parser.parse(input[0..len], null);
        try testing.expectEqual(@as(usize, 0), result.n);
        try testing.expectEqual(@as(?Event, null), result.event);
        try testing.expectEqual(@as(usize, 2), pending.pending());
    }

    const first = try parser.parse(input ++ "x", null);
    try testing.expectEqual(input.len, first.n);
    try testing.expectEqual(@as(u16, 11), first.event.?.cursor_position.row);
    try testing.expectEqual(@as(u16, 299), first.event.?.cursor_position.col);
    try testing.expectEqual(@as(usize, 1), pending.pending());

    const key = try parser.parse("x", null);
    try testing.expectEqual(@as(u21, 'x'), key.event.?.key_press.codepoint);
    try testing.expectEqual(@as(usize, 1), pending.pending());

    const plain_f3 = try parser.parse("\x1b[R", null);
    try testing.expectEqual(Key.f3, plain_f3.event.?.key_press.codepoint);
    const release = try parser.parse("\x1b[1;2:3R", null);
    try testing.expectEqual(Key.f3, release.event.?.key_release.codepoint);
    try testing.expect(release.event.?.key_release.mods.shift);
    try testing.expectEqual(@as(usize, 1), pending.pending());

    const second = try parser.parse("\x1b[1;1R", null);
    try testing.expectEqual(@as(u16, 0), second.event.?.cursor_position.row);
    try testing.expectEqual(@as(u16, 0), second.event.?.cursor_position.col);
    try testing.expectEqual(@as(usize, 0), pending.pending());

    // With no outstanding query, the same bytes are once again a legacy key.
    const f3 = try parser.parse("\x1b[1;2R", null);
    try testing.expectEqual(Key.f3, f3.event.?.key_press.codepoint);
    try testing.expect(f3.event.?.key_press.mods.shift);
    try testing.expectEqual(@as(usize, 0), pending.pending());
}

test "parse: invalid cursor position reports do not consume requests" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    pending.request();
    var parser: Parser = .{ .cursor_position_requests = &pending };
    const invalid = [_][]const u8{
        "\x1b[0;1R",   "\x1b[1;0R",     "\x1b[;1R",      "\x1b[1;R",
        "\x1b[1R",     "\x1b[1;2;3R",   "\x1b[-1;1R",    "\x1b[+1;1R",
        "\x1b[1;2:3R", "\x1b[65536;1R", "\x1b[1;65536R", "\x1b[?1;1R",
    };
    for (invalid) |input| {
        const result = try parser.parse(input, null);
        try testing.expectEqual(input.len, result.n);
        if (result.event) |event| try testing.expect(event != .cursor_position);
        try testing.expectEqual(@as(usize, 1), pending.pending());
    }
    const result = try parser.parse("\x1b[65535;65535R", null);
    try testing.expectEqual(@as(u16, 65534), result.event.?.cursor_position.row);
    try testing.expectEqual(@as(u16, 65534), result.event.?.cursor_position.col);
    try testing.expectEqual(@as(usize, 0), pending.pending());
}

test "cursor requests: idle deadline follows the last request, not reports" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    pending.request();
    pending.last_request_at = pending.last_request_at.subDuration(.fromMilliseconds(500));
    const previous = pending.last_request_at;
    pending.request();
    try testing.expectEqual(@as(usize, 2), pending.pending());
    try testing.expect(pending.last_request_at.nanoseconds > previous.nanoseconds);

    const last_request = pending.last_request_at;
    try testing.expect(pending.consume());
    try testing.expectEqual(last_request, pending.last_request_at);
    pending.expire(last_request.addDuration(.fromNanoseconds(std.time.ns_per_s - 1)));
    try testing.expectEqual(@as(usize, 1), pending.count);
    pending.expire(last_request.addDuration(.fromSeconds(1)));
    try testing.expectEqual(@as(usize, 0), pending.count);
}

test "parse: expired cursor requests restore F3 and new requests start fresh" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    var parser: Parser = .{ .cursor_position_requests = &pending };
    pending.request();
    pending.request();
    pending.last_request_at = pending.last_request_at.subDuration(.fromSeconds(2));

    const f3 = try parser.parse("\x1b[1;2R", null);
    try testing.expectEqual(Key.f3, f3.event.?.key_press.codepoint);
    try testing.expect(f3.event.?.key_press.mods.shift);
    try testing.expectEqual(@as(usize, 0), pending.count);

    pending.request();
    pending.request();
    pending.last_request_at = pending.last_request_at.subDuration(.fromSeconds(2));
    pending.request();
    try testing.expectEqual(@as(usize, 1), pending.pending());
    const report = try parser.parse("\x1b[1;2R", null);
    try testing.expectEqual(@as(u16, 1), report.event.?.cursor_position.col);
    try testing.expectEqual(@as(usize, 0), pending.pending());
}

test "cursor requests: openProbes refuses an open window or outstanding requests" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    pending.request();
    try testing.expectError(error.CursorPositionQueriesPending, pending.openProbes());
    try testing.expect(pending.consume());

    try pending.openProbes();
    try testing.expectEqual(@as(usize, 2), pending.pending());
    // Both probes answered: nothing is outstanding, but the columns are not
    // applied yet, so a second window must not replace them.
    try testing.expectEqual(CursorPositionRequests.Claim.probe, pending.claim(1));
    try testing.expectEqual(CursorPositionRequests.Claim.probe, pending.claim(2));
    try testing.expectEqual(@as(usize, 0), pending.pending());
    try testing.expectError(error.TerminalQueriesPending, pending.openProbes());
    try testing.expectEqual([2]?u16{ 1, 2 }, pending.closeProbes().?);
    try pending.openProbes();
}

test "cursor requests: requestApplication refuses while probes are open" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    try pending.openProbes();
    try testing.expectError(error.TerminalQueriesPending, pending.requestApplication());
    try testing.expectEqual(@as(usize, 2), pending.pending());
    _ = pending.closeProbes();
    try pending.requestApplication();
    try testing.expectEqual(@as(usize, 1), pending.pending());
}

test "cursor requests: probe reports are recorded in wire order, then application reports" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    try pending.openProbes();
    // A request registered behind the probes, as only request() can do.
    pending.request();
    try testing.expectEqual(CursorPositionRequests.Claim.probe, pending.claim(0));
    try testing.expectEqual(CursorPositionRequests.Claim.probe, pending.claim(2));
    try testing.expectEqual(CursorPositionRequests.Claim.application, pending.claim(9));
    try testing.expectEqual(CursorPositionRequests.Claim.none, pending.claim(9));
    try testing.expectEqual([2]?u16{ 0, 2 }, pending.closeProbes().?);
}

test "cursor requests: probe requests do not expire while the window is open" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    try pending.openProbes();
    pending.last_request_at = pending.last_request_at.subDuration(.fromSeconds(5));
    try testing.expectEqual(@as(usize, 2), pending.pending());
    try testing.expectEqual(CursorPositionRequests.Claim.probe, pending.claim(1));
    // Once the window closes, the usual expiry applies again.
    try testing.expectEqual([2]?u16{ 1, null }, pending.closeProbes().?);
    pending.request();
    pending.last_request_at = pending.last_request_at.subDuration(.fromSeconds(2));
    try testing.expectEqual(@as(usize, 0), pending.pending());
}

test "cursor requests: closeProbes cancels owed probes once" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    try testing.expectEqual(@as(?[2]?u16, null), pending.closeProbes());
    try pending.openProbes();
    try testing.expectEqual(CursorPositionRequests.Claim.probe, pending.claim(1));
    try testing.expectEqual([2]?u16{ 1, null }, pending.closeProbes().?);
    try testing.expectEqual(@as(usize, 0), pending.pending());
    try testing.expectEqual(@as(?[2]?u16, null), pending.closeProbes());
    try testing.expectEqual(@as(usize, 0), pending.pending());
}

test "cursor requests: a report after the window closes is not claimed" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    var parser: Parser = .{ .cursor_position_requests = &pending };
    try pending.openProbes();
    _ = pending.closeProbes();
    // The answer to a cancelled probe is an ordinary legacy key again.
    const late = try parser.parse("\x1b[1;2R", null);
    try testing.expectEqual(Key.f3, late.event.?.key_press.codepoint);
    try testing.expectEqual(@as(usize, 0), pending.count);
}

test "cursor requests: consume never takes a probe request" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    try pending.openProbes();
    try testing.expect(!pending.consume());
    try testing.expectEqual(@as(usize, 2), pending.pending());
    pending.request();
    try testing.expect(pending.consume());
    try testing.expect(!pending.consume());
    try testing.expectEqual(@as(usize, 2), pending.pending());
    try testing.expectEqual([2]?u16{ null, null }, pending.closeProbes().?);
    try testing.expectEqual(@as(usize, 0), pending.pending());
}

test "parse: a probe report is consumed without an event" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    var parser: Parser = .{ .cursor_position_requests = &pending };
    try pending.openProbes();
    const input = "\x1b[1;2R";
    const result = try parser.parse(input ++ "x", null);
    try testing.expectEqual(@as(?Event, null), result.event);
    try testing.expectEqual(input.len, result.n);
    // A real F3 is not a report and is left alone.
    const f3 = try parser.parse("\x1bOR", null);
    try testing.expectEqual(Key.f3, f3.event.?.key_press.codepoint);
    try testing.expectEqual(@as(usize, 1), pending.pending());
    try testing.expectEqual([2]?u16{ 1, null }, pending.closeProbes().?);
}

test "cursor requests: concurrent claims and close never underflow" {
    var pending: CursorPositionRequests = .{ .io = testing.io };
    var stop: std.atomic.Value(bool) = .init(false);
    const Claimer = struct {
        fn run(requests: *CursorPositionRequests, done: *std.atomic.Value(bool)) void {
            while (!done.load(.acquire)) _ = requests.claim(1);
        }
    };
    const thread: std.Thread = try .spawn(.{}, Claimer.run, .{ &pending, &stop });
    for (0..5000) |_| {
        try pending.openProbes();
        _ = pending.closeProbes();
    }
    stop.store(true, .release);
    thread.join();
    try testing.expectEqual(@as(usize, 0), pending.pending());
    try testing.expect(!pending.probe_window);
    try testing.expectEqual(@as(u2, 0), pending.probes_owed);
}

test "parse(csi): kitty multi cursor" {
    var buf: [1]u8 = undefined;
    {
        const input = "\x1b[>1;2;3;29;30;40;100;101 q";
        const result = parseCsi(input, &buf, null);
        const expected: Result = .{
            .event = .cap_multi_cursor,
            .n = input.len,
        };

        try testing.expectEqual(expected.n, result.n);
        try testing.expectEqual(expected.event, result.event);
    }
    {
        const input = "\x1b[> q";
        const result = parseCsi(input, &buf, null);
        const expected: Result = .{
            .event = null,
            .n = input.len,
        };

        try testing.expectEqual(expected.n, result.n);
        try testing.expectEqual(expected.event, result.event);
    }
}

test "parse(csi): decrpm" {
    var buf: [1]u8 = undefined;
    {
        const input = "\x1b[?1016;1$y";
        const result = parseCsi(input, &buf, null);
        const expected: Result = .{
            .event = .cap_sgr_pixels,
            .n = input.len,
        };

        try testing.expectEqual(expected.n, result.n);
        try testing.expectEqual(expected.event, result.event);
    }
    {
        const input = "\x1b[?5522;2$y";
        const result = parseCsi(input, &buf, null);
        try testing.expectEqual(input.len, result.n);
        try testing.expectEqual(@as(?Event, .cap_clipboard), result.event);
    }
    {
        const input = "\x1b[?1016;0$y";
        const result = parseCsi(input, &buf, null);
        const expected: Result = .{
            .event = null,
            .n = input.len,
        };

        try testing.expectEqual(expected.n, result.n);
        try testing.expectEqual(expected.event, result.event);
    }
}

test "parse(csi): primary da" {
    var buf: [1]u8 = undefined;
    const input = "\x1b[?c";
    const result = parseCsi(input, &buf, null);
    const expected: Result = .{
        .event = .cap_da1,
        .n = input.len,
    };

    try testing.expectEqual(expected.n, result.n);
    try testing.expectEqual(expected.event, result.event);
}

test "parse(csi): dsr" {
    var buf: [1]u8 = undefined;
    {
        const input = "\x1b[?997;1n";
        const result = parseCsi(input, &buf, null);
        const expected: Result = .{
            .event = .{ .color_scheme = .dark },
            .n = input.len,
        };

        try testing.expectEqual(expected.n, result.n);
        try testing.expectEqual(expected.event, result.event);
    }
    {
        const input = "\x1b[?997;2n";
        const result = parseCsi(input, &buf, null);
        const expected: Result = .{
            .event = .{ .color_scheme = .light },
            .n = input.len,
        };

        try testing.expectEqual(expected.n, result.n);
        try testing.expectEqual(expected.event, result.event);
    }
    {
        const input = "\x1b[0n";
        const result = parseCsi(input, &buf, null);
        const expected: Result = .{
            .event = null,
            .n = input.len,
        };

        try testing.expectEqual(expected.n, result.n);
        try testing.expectEqual(expected.event, result.event);
    }
}

test "parse(csi): mouse" {
    var buf: [1]u8 = undefined;
    const input = "\x1b[<35;1;1m";
    const result = parseCsi(input, &buf, null);
    const expected: Result = .{
        .event = .{ .mouse = .{
            .col = 0,
            .row = 0,
            .button = .none,
            .type = .motion,
            .mods = .{},
        } },
        .n = input.len,
    };

    try testing.expectEqual(expected.n, result.n);
    try testing.expectEqual(expected.event, result.event);
}

test "parse(csi): horizontal wheel" {
    var buf: [1]u8 = undefined;
    const left = parseCsi("\x1b[<66;1;1M", &buf, null);
    try testing.expectEqual(.wheel_left, left.event.?.mouse.button);
    const right = parseCsi("\x1b[<67;1;1M", &buf, null);
    try testing.expectEqual(.wheel_right, right.event.?.mouse.button);
}

test "parse(csi): mouse (negative)" {
    var buf: [1]u8 = undefined;
    const input = "\x1b[<35;-50;-100m";
    const result = parseCsi(input, &buf, null);
    const expected: Result = .{
        .event = .{ .mouse = .{
            .col = -51,
            .row = -101,
            .button = .none,
            .type = .motion,
            .mods = .{},
        } },
        .n = input.len,
    };

    try testing.expectEqual(expected.n, result.n);
    try testing.expectEqual(expected.event, result.event);
}

test "parse(csi): xterm mouse" {
    var buf: [1]u8 = undefined;
    const input = "\x1b[M\x20\x21\x21";
    const result = parseCsi(input, &buf, null);
    const expected: Result = .{
        .event = .{ .mouse = .{
            .col = 0,
            .row = 0,
            .button = .left,
            .type = .press,
            .mods = .{},
        } },
        .n = input.len,
    };

    try testing.expectEqual(expected.n, result.n);
    try testing.expectEqual(expected.event, result.event);
}

test "parse: disambiguate shift + space" {
    const alloc = testing.allocator_instance.allocator();
    const input = "\x1b[32;2u";
    var parser: Parser = .{};
    const result = try parser.parse(input, alloc);
    const expected_key: Key = .{
        .codepoint = ' ',
        .shifted_codepoint = ' ',
        .mods = .{ .shift = true },
        .text = " ",
    };
    const expected_event: Event = .{ .key_press = expected_key };

    try testing.expectEqual(7, result.n);
    try testing.expectEqualDeep(expected_event, result.event);
}

test {
    testing.refAllDecls(@This());
}

test "parse: bel-terminated osc color report followed by da1" {
    // A BEL-terminated OSC 11 (background color) reply immediately followed by
    // a DA1 reply, as they can arrive together in one read(). The OSC must stop
    // at the BEL and must not consume into the following sequence.
    var parser: Parser = .{};
    const input = "\x1b]11;rgb:0000/0000/0000\x07\x1b[?1;2c";
    const result = try parser.parse(input, null);
    try testing.expectEqual(24, result.n);
    switch (result.event.?) {
        .color_report => {},
        else => try testing.expect(false),
    }
    // The DA1 that follows must survive intact.
    const rest = try parser.parse(input[result.n..], null);
    switch (rest.event.?) {
        .cap_da1 => {},
        else => try testing.expect(false),
    }
}

test "parse: bel-terminated osc does not consume the following sequence" {
    // An OSC (BEL-terminated) directly followed by a CSI cursor-up. The OSC must
    // stop at the BEL and leave the CSI intact.
    var parser: Parser = .{};
    const input = "\x1b]0;title\x07\x1b[A";
    const result = try parser.parse(input, null);
    try testing.expectEqual(10, result.n);
    const rest = try parser.parse(input[result.n..], null);
    switch (rest.event.?) {
        .key_press => |key| try testing.expectEqual(Key.up, key.codepoint),
        else => try testing.expect(false),
    }
}

test "parse: osc interrupted by escape leaves the next sequence intact" {
    // Per the DEC parser, ESC is an anywhere transition out of OSC. If it is not
    // the ST sequence (ESC \\), the malformed OSC should be discarded up to the
    // ESC and the new escape sequence should be parsed next.
    var parser: Parser = .{};
    const input = "\x1b]0;title\x1b[A";
    const result = try parser.parse(input, null);
    try testing.expectEqual(9, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);

    const rest = try parser.parse(input[result.n..], null);
    switch (rest.event.?) {
        .key_press => |key| try testing.expectEqual(Key.up, key.codepoint),
        else => try testing.expect(false),
    }
}

test "parse: malformed osc color spec is consumed without event" {
    var parser: Parser = .{};
    const input = "\x1b]4;1;rgb:zz/zz/zz\x1b\\";
    const result = try parser.parse(input, null);
    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);
}

test "parse: osc 4 without color spec does not read past the sequence" {
    var parser: Parser = .{};
    const input = "\x1b]4;1\x07\x1b]4;2;rgb:0000/0000/0000\x07";
    const result = try parser.parse(input, null);
    try testing.expectEqual(6, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);

    // The complete OSC 4 that follows must survive intact.
    const rest = try parser.parse(input[result.n..], null);
    switch (rest.event.?) {
        .color_report => |report| try testing.expectEqual(2, report.kind.index),
        else => try testing.expect(false),
    }
}

test "parse: truncated osc 52 is consumed without event" {
    var parser: Parser = .{};
    const input = "\x1b]52;c\x1b\\";
    const result = try parser.parse(input, testing.allocator);
    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);
}

test "parse: osc 52 with invalid base64 is consumed without event" {
    var parser: Parser = .{};
    const input = "\x1b]52;c;!!not base64!!\x1b\\";
    const result = try parser.parse(input, testing.allocator);
    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);
}

test "parse: osc 52 without payload separator is consumed without event" {
    var parser: Parser = .{};
    const input = "\x1b]52;cXb3NjNTIgcGFzdGU=\x1b\\";
    const result = try parser.parse(input, testing.allocator);
    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);
}

test "parse: osc 52 without an allocator is consumed without event" {
    var parser: Parser = .{};
    const input = "\x1b]52;c;b3NjNTIgcGFzdGU=\x1b\\";
    const result = try parser.parse(input, null);
    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);
}

test "parse: osc ending with escape waits for a possible ST" {
    // If the buffer ends at ESC, it may still become an ST when more bytes
    // arrive, so the parser should wait instead of discarding the OSC.
    var parser: Parser = .{};
    const input = "\x1b]0;title\x1b";
    const result = try parser.parse(input, null);
    try testing.expectEqual(0, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);
}

test "parse: osc 7501 program status feature detection reply" {
    var parser: Parser = .{};
    for ([_][]const u8{
        "\x1b]7501;?\x1b\\",
        "\x1b]7501;?\x07",
        // Programs must ignore anything a future revision adds after the '?'
        "\x1b]7501;?v=2:extra=1\x1b\\",
    }) |input| {
        const result = try parser.parse(input, null);
        try testing.expectEqual(input.len, result.n);
        try testing.expectEqual(@as(?Event, .cap_program_status), result.event);
    }

    // Anything that is not a feature detection reply is consumed silently
    for ([_][]const u8{
        "\x1b]7501;state=idle\x1b\\",
        "\x1b]7501;\x1b\\",
        "\x1b]7500;?\x1b\\",
        "\x1b]75011;?\x1b\\",
    }) |input| {
        const result = try parser.parse(input, null);
        try testing.expectEqual(input.len, result.n);
        try testing.expectEqual(@as(?Event, null), result.event);
    }
}

test "parse: osc 7501 reply followed by da1" {
    var parser: Parser = .{};
    const input = "\x1b]7501;?\x1b\\\x1b[?62;22c";
    const result = try parser.parse(input, null);
    try testing.expectEqual(10, result.n);
    try testing.expectEqual(@as(?Event, .cap_program_status), result.event);
    const rest = try parser.parse(input[result.n..], null);
    try testing.expectEqual(@as(?Event, .cap_da1), rest.event);
}

test "parse: apc split before the backslash of the terminator" {
    var parser: Parser = .{};
    const input = "\x1b_Gi=1;OK\x1b\\";
    const partial = try parser.parse(input[0 .. input.len - 1], null);
    try testing.expectEqual(0, partial.n);
    try testing.expectEqual(@as(?Event, null), partial.event);
    const result = try parser.parse(input, null);
    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(@as(?Event, .{ .graphics_reply = .{ .image_id = 1 } }), result.event);
}

test "parse: graphics replies" {
    var parser: Parser = .{};
    const cases = [_]struct { []const u8, ?Event }{
        .{ "\x1b_Gi=7,p=3;OK\x1b\\", .{ .graphics_reply = .{ .image_id = 7, .placement_id = 3 } } },
        .{ "\x1b_Gi=7,I=2;OK\x1b\\", .{ .graphics_reply = .{ .image_id = 7, .image_number = 2 } } },
        .{ "\x1b_Gi=9;ENOENT:No such image\x1b\\", .{ .graphics_reply = .{ .image_id = 9, .err = .not_found } } },
        .{ "\x1b_Gi=9;EBOGUS\x1b\\", .{ .graphics_reply = .{ .image_id = 9, .err = .unknown } } },
        .{ "\x1b_Gi=4294967295;OK\x1b\\", .cap_kitty_graphics },
        .{ "\x1b_Gi=4294967295;EINVAL:bad\x1b\\", null },
        .{ "\x1b_Gi=4294967294,e=T,C=1,U=1;OK\x1b\\", .{ .cap_kitty_graphics_features = .{ .placeholders = true } } },
        .{ "\x1b_Gi=4294967294;EINVAL:bad\x1b\\", null },
        .{ "\x1b_Gi=4294967294;OK\x1b\\", null },
        .{ "\x1b_Gi=4294967293;OK\x1b\\", null },
        .{ "\x1b_Gi=4294967293,r=2;OK\x1b\\", .{ .cap_kitty_graphics_features = .{ .animation = true } } },
        .{ "\x1b_Gi=4294967293,p=1;OK\x1b\\", .{ .cap_kitty_graphics_features = .{ .placeholders = true } } },
        .{ "\x1b_Gi=4294967293;EINVAL:bad\x1b\\", null },
        .{ "\x1b_Gi=4294967293,p=1;ENOENT:gone\x1b\\", null },
        .{ "\x1b_Gi=4294967295,I=3;OK\x1b\\", .{ .graphics_reply = .{ .image_id = 4294967295, .image_number = 3 } } },
        .{ "\x1b_Gi=4294967294,I=3;OK\x1b\\", .{ .graphics_reply = .{ .image_id = 4294967294, .image_number = 3 } } },
        .{ "\x1b_Gi=7\x1b\\", null },
        .{ "\x1b_Gi=x;OK\x1b\\", null },
    };
    for (cases) |case| {
        const input, const expected = case;
        const result = try parser.parse(input, null);
        try testing.expectEqual(input.len, result.n);
        try testing.expectEqualDeep(expected, result.event);
    }
}

test "parse: graphics reply followed by da1" {
    var parser: Parser = .{};
    const input = "\x1b_Gi=7;OK\x1b\\\x1b[?62;22c";
    const result = try parser.parse(input, null);
    try testing.expectEqual(11, result.n);
    try testing.expectEqual(@as(?Event, .{ .graphics_reply = .{ .image_id = 7 } }), result.event);
    const rest = try parser.parse(input[result.n..], null);
    try testing.expectEqual(@as(?Event, .cap_da1), rest.event);
}

fn codepointsInput(comptime count: usize) []const u8 {
    comptime var text: []const u8 = "\x1b[97;1;128512";
    inline for (1..count) |_| text = text ++ ":128512";
    return text ++ "u";
}

test "parse: kitty: text as codepoints that fill the text buffer" {
    var parser: Parser = .{};
    // 32 four-byte codepoints fill the 128-byte text buffer exactly
    const input = codepointsInput(32);
    const result = try parser.parse(input, null);
    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(128, result.event.?.key_press.text.?.len);
}

test "parse: kitty: text as codepoints longer than the text buffer" {
    var parser: Parser = .{};
    // 40 four-byte codepoints do not fit
    const input = codepointsInput(40);
    const result = try parser.parse(input, null);
    try testing.expectEqual(input.len, result.n);
}

test "parse: dcs xtversion reply" {
    const input = "\x1bP>|kitty(v0.42.2)\x1b\\";
    var parser: Parser = .{};
    const result = try parser.parse(input, null);
    try testing.expectEqual(input.len, result.n);
    switch (result.event.?) {
        .terminal_version => |text| try testing.expectEqualStrings("kitty(v0.42.2)", text),
        else => return error.TestUnexpectedResult,
    }
}

test "parse: dcs is not terminated by BEL" {
    // ECMA-48 terminates a DCS with ST only. A BEL is body content, so this
    // sequence is still incomplete and we wait rather than emit a truncated
    // identity. OSC is the sequence family that BEL is allowed to end.
    const input = "\x1bP>|WezTerm\x07";
    var parser: Parser = .{};
    const partial = try parser.parse(input, null);
    try testing.expectEqual(@as(usize, 0), partial.n);
    try testing.expectEqual(@as(?Event, null), partial.event);
}

test "parse: dcs xtversion borrows the input and needs no allocator" {
    const input = "\x1bP>|kitty(v0.42.2)\x1b\\";
    var parser: Parser = .{};
    const result = try parser.parse(input, null);
    const text = result.event.?.terminal_version;
    try testing.expectEqualStrings("kitty(v0.42.2)", text);
    // A view into the caller's buffer, not a copy, so the reply survives an
    // application that never enabled the optional clipboard allocator.
    try testing.expectEqual(@intFromPtr(&input[4]), @intFromPtr(text.ptr));
}

test "parse: unknown dcs is consumed without event" {
    // A DECRQSS reply, which we do not ask for but must not misparse
    const input = "\x1bP1$r0 q\x1b\\";
    var parser: Parser = .{};
    const result = try parser.parse(input, null);
    try testing.expectEqual(input.len, result.n);
    try testing.expectEqual(@as(?Event, null), result.event);
}

test "parse: truncated dcs waits for more input" {
    const input = "\x1bP>|kitty(v0.42.2)\x1b\\";
    var parser: Parser = .{};
    const partial = try parser.parse(input[0 .. input.len - 1], null);
    try testing.expectEqual(@as(usize, 0), partial.n);
    try testing.expectEqual(@as(?Event, null), partial.event);
}

test "parse: unterminated dcs does not swallow the next sequence" {
    var parser: Parser = .{};
    // A DCS abandoned mid-string, followed by a real kitty keyboard reply. We
    // must stop at the bare ESC so the reply that starts there still parses.
    const input = "\x1bP>|oops\x1b[?u";
    const result = try parser.parse(input, null);
    try testing.expectEqual(@as(usize, 8), result.n);
    try testing.expectEqual(@as(?Event, null), result.event);
    const next = try parser.parse(input[8..], null);
    try testing.expectEqual(@as(?Event, .cap_kitty_keyboard), next.event);
}

/// The iterator-based ground path that the fast paths replace, kept in tests
/// to compare their results against it.
fn referenceGround(input: []const u8) !Result {
    const b = input[0];
    var n: usize = 1;
    const key: Key = switch (b) {
        0x00 => .{ .codepoint = '@', .mods = .{ .ctrl = true } },
        0x08 => .{ .codepoint = Key.backspace },
        0x09 => .{ .codepoint = Key.tab },
        0x0A => .{ .codepoint = 'j', .mods = .{ .ctrl = true } },
        0x0D => .{ .codepoint = Key.enter },
        0x01...0x07,
        0x0B...0x0C,
        0x0E...0x1A,
        => .{ .codepoint = b + 0x60, .mods = .{ .ctrl = true } },
        0x1B => .{ .codepoint = Key.escape },
        0x7F => .{ .codepoint = Key.backspace },
        else => blk: {
            switch (utf8Start(input)) {
                .whole => {},
                .partial => return .{ .event = null, .n = 0 },
                .malformed => |len| {
                    n = len;
                    break :blk .{ .codepoint = 0xFFFD, .text = input[0..n] };
                },
            }
            var iter = uucode.utf8.Iterator.init(input);
            const first_cp = iter.next() orelse return error.InvalidUTF8;
            n = std.unicode.utf8CodepointSequenceLength(first_cp) catch return error.InvalidUTF8;
            var code = first_cp;
            var grapheme_iter = uucode.grapheme.Iterator(uucode.utf8.Iterator).init(.init(input));
            var grapheme_len: usize = 0;
            var cp_count: usize = 0;
            while (grapheme_iter.nextCodePoint()) |result| {
                cp_count += 1;
                if (result.is_break) {
                    grapheme_len = grapheme_iter.i;
                    break;
                }
            }
            if (grapheme_len > 0) {
                n = grapheme_len;
                if (cp_count > 1) code = Key.multicodepoint;
            }
            break :blk .{ .codepoint = code, .text = input[0..n] };
        },
    };
    return .{ .event = .{ .key_press = key }, .n = n };
}

fn expectGroundMatchesReference(input: []const u8) !void {
    const got = try parseGround(input);
    const want = try referenceGround(input);
    try testing.expectEqual(want.n, got.n);
    if (want.event == null) {
        try testing.expect(got.event == null);
        return;
    }
    const wk = want.event.?.key_press;
    const gk = got.event.?.key_press;
    try testing.expectEqual(wk.codepoint, gk.codepoint);
    try testing.expectEqual(wk.mods, gk.mods);
    try testing.expectEqual(wk.shifted_codepoint, gk.shifted_codepoint);
    try testing.expectEqual(wk.base_layout_codepoint, gk.base_layout_codepoint);
    if (wk.text) |want_text| {
        try testing.expect(gk.text != null);
        try testing.expectEqualStrings(want_text, gk.text.?);
    } else try testing.expect(gk.text == null);
}

test "parse: ground fast paths agree with the iterator path" {
    // Every single byte.
    for (0..256) |b| {
        const input = [1]u8{@intCast(b)};
        try expectGroundMatchesReference(&input);
    }
    // Every lead byte with representative ASCII, control, continuation,
    // combining and prepend followers covers the ASCII guard and malformed
    // sequences.
    const follow = [_]u8{
        0x00, 0x07, 0x0a, 0x1b, 0x20, 'a',  0x7e, 0x7f, 0x80, 0xbf,
        0xc2, 0xcc, 0xd8, 0xe2, 0xed, 0xf0, 0xff,
    };
    for (0..256) |lead| {
        if (lead == 0x1b) continue;
        for (follow) |second| {
            const input = [2]u8{ @intCast(lead), second };
            try expectGroundMatchesReference(&input);
        }
    }
    // Full sequences: combining marks, prepend characters, emoji graphemes,
    // malformed maximal subparts, partial reads and control keys.
    const corpus = [_][]const u8{
        "a",
        "ab",
        "a\xcc\x81",
        "\xd8\x80a",
        "\xd8\x80",
        "\xd8\x80ab",
        "e\xcc\x81x",
        "\xf0\x9f\x99\x82",
        "\xf0\x9f\x99\x82a",
        "\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x9a\x80",
        "\xf0\x9f\x87\xba\xf0\x9f\x87\xb8",
        "\xf0\x9f\x91\x8b\xf0\x9f\x8f\xbf",
        "\xe2\x9d\xa4\xef\xb8\x8e",
        "1\xef\xb8\x8f\xe2\x83\xa3",
        "\xc3\xa9",
        "\xe4\xb8\xad",
        "\xc3",
        "\xe4",
        "\xe4\xb8",
        "\xf0\x9f",
        "\xf0\x9f\x98",
        "\xc3\r",
        "\xe2\x82(",
        "\xed\xa0\x80",
        "\xff",
        "\x80",
        "a\x80",
        "\x1c",
        "\x1c\x1d",
        "\x1b",
        "\x00",
        "\x01",
        "\x0a",
        "\x7f",
        "\xe4\xb8\xadZ",
        "a\xcc\x81b",
    };
    for (corpus) |input| try expectGroundMatchesReference(input);
}

test "parse: ground fast paths cover ascii, combining, prepend, emoji, malformed and partial" {
    // Printable ASCII does not wait for or join a following ASCII byte.
    for ([_][]const u8{ "a", "ab", " ~" }) |input| {
        const result = try parseGround(input);
        try testing.expectEqual(@as(usize, 1), result.n);
        try testing.expectEqual(@as(u21, input[0]), result.event.?.key_press.codepoint);
        try testing.expectEqualStrings(input[0..1], result.event.?.key_press.text.?);
    }
    // A combining mark joins the ASCII in front of it.
    {
        const result = try parseGround("a\xcc\x81");
        try testing.expectEqual(@as(usize, 3), result.n);
        try testing.expectEqual(Key.multicodepoint, result.event.?.key_press.codepoint);
        try testing.expectEqualStrings("a\xcc\x81", result.event.?.key_press.text.?);
    }
    // A prepend character joins the following ASCII byte; alone it is a
    // single codepoint.
    {
        const joined = try parseGround("\xd8\x80a");
        try testing.expectEqual(@as(usize, 3), joined.n);
        try testing.expectEqual(Key.multicodepoint, joined.event.?.key_press.codepoint);
        try testing.expectEqualStrings("\xd8\x80a", joined.event.?.key_press.text.?);
        const lone = try parseGround("\xd8\x80");
        try testing.expectEqual(@as(usize, 2), lone.n);
        try testing.expectEqual(@as(u21, 0x0600), lone.event.?.key_press.codepoint);
        try testing.expectEqualStrings("\xd8\x80", lone.event.?.key_press.text.?);
    }
    // A single whole UTF-8 codepoint skips the iterators.
    const singles = [_]struct { []const u8, u21 }{
        .{ "\xc3\xa9", 0xe9 },
        .{ "\xe4\xb8\xad", 0x4e2d },
        .{ "\xf0\x9f\x99\x82", 0x1f642 },
    };
    for (singles) |entry| {
        const result = try parseGround(entry[0]);
        try testing.expectEqual(entry[0].len, result.n);
        try testing.expectEqual(entry[1], result.event.?.key_press.codepoint);
        try testing.expectEqualStrings(entry[0], result.event.?.key_press.text.?);
    }
    // Emoji sequences stay multi-codepoint graphemes.
    for ([_][]const u8{ "👩‍🚀", "🇺🇸", "👋🏿", "❤️", "1️⃣" }) |input| {
        const result = try parseGround(input);
        try testing.expectEqual(input.len, result.n);
        try testing.expectEqual(Key.multicodepoint, result.event.?.key_press.codepoint);
        try testing.expectEqualStrings(input, result.event.?.key_press.text.?);
    }
    // Malformed input yields replacement text for its maximal subpart.
    {
        const result = try parseGround("\xc3\r");
        try testing.expectEqual(@as(usize, 1), result.n);
        try testing.expectEqual(@as(u21, 0xFFFD), result.event.?.key_press.codepoint);
        try testing.expectEqualStrings("\xc3", result.event.?.key_press.text.?);
    }
    // A partial UTF-8 read waits for the rest.
    for ([_][]const u8{ "\xe4", "\xe4\xb8", "\xf0\x9f", "\xf0\x9f\x98" }) |prefix| {
        const result = try parseGround(prefix);
        try testing.expectEqual(@as(usize, 0), result.n);
        try testing.expectEqual(@as(?Event, null), result.event);
    }
}

test "parse: osc 5522 data decodes directly into items" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [1]Event = undefined;

    // Packets carry independently padded base64 chunks. Repeated MIME appends
    // to the same item; a new MIME starts a second item.
    const count = try parseAll(&parser, "\x1b]5522;type=read:status=OK:loc=primary\x1b\\" ++
        "\x1b]5522;status=DATA:type=read:mime=dGV4dC9wbGFpbg==;YQ==\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;YWI=\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;YWJj\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;YWJjZA==\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9odG1s;PGI+\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9odG1s;PC9iPg==\x1b\\" ++
        "\x1b]5522;type=read:status=DONE\x1b\\", alloc, &events);
    try testing.expectEqual(1, count);
    const contents = events[0].clipboard;
    defer contents.deinit(alloc);
    try testing.expectEqual(.primary, contents.location);
    try testing.expectEqual(2, contents.items.len);
    try testing.expectEqualStrings("text/plain", contents.items[0].mime);
    try testing.expectEqualStrings("aababcabcd", contents.get("text/plain").?);
    try testing.expectEqualStrings("text/html", contents.items[1].mime);
    try testing.expectEqualStrings("<b></b>", contents.get("text/html").?);
}

test "parse: osc 5522 malformed base64 abandons the read and recovers" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{};
    defer parser.deinit();
    var events: [1]Event = undefined;

    // Invalid characters and invalid padding both abandon the read; the
    // packets after the failure are consumed without an event.
    for ([_][]const u8{ "!!!!", "abc", "YQ=" }) |bad| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        try input.appendSlice(alloc, "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;YQ==\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;");
        try input.appendSlice(alloc, bad);
        try input.appendSlice(alloc, "\x1b\\\x1b]5522;type=read:status=DONE\x1b\\");
        try testing.expectEqual(0, try parseAll(&parser, input.items, alloc, &events));
        try testing.expect(parser.clipboard_read == null);
    }
    // A malformed MIME name abandons the read the same way.
    for ([_][]const u8{ "!!!!", "abc" }) |bad_mime| {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        try input.appendSlice(alloc, "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=");
        try input.appendSlice(alloc, bad_mime);
        try input.appendSlice(alloc, ";YQ==\x1b\\\x1b]5522;type=read:status=DONE\x1b\\");
        try testing.expectEqual(0, try parseAll(&parser, input.items, alloc, &events));
        try testing.expect(parser.clipboard_read == null);
    }
    // A new read parses normally after the failures.
    const count = try parseAll(&parser, "\x1b]5522;type=read:status=OK\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;cmVjb3ZlcmVk\x1b\\" ++
        "\x1b]5522;type=read:status=DONE\x1b\\", alloc, &events);
    try testing.expectEqual(1, count);
    const contents = events[0].clipboard;
    defer contents.deinit(alloc);
    try testing.expectEqualStrings("recovered", contents.get("text/plain").?);
}

test "parse: osc 5522 paste_limit boundary and recovery" {
    const alloc = testing.allocator_instance.allocator();
    var parser: Parser = .{ .paste_limit = 4 };
    defer parser.deinit();
    var events: [1]Event = undefined;

    // Data exactly at the limit is kept.
    try testing.expectEqual(0, try parseAll(&parser, "\x1b]5522;type=read:status=OK\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;YWJjZA==\x1b\\", alloc, &events));
    // One more decoded byte is rejected with too_large before it is decoded.
    const over_limit = "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;ZQ==\x1b\\";
    try testing.expectEqual(1, try parseAll(&parser, over_limit, alloc, &events));
    try testing.expectEqual(clipboard.Error.Status.too_large, events[0].clipboard_error.status);
    try testing.expect(parser.clipboard_read == null);

    // A fresh reply works after the error.
    try testing.expectEqual(1, try parseAll(&parser, "\x1b]5522;type=read:status=OK\x1b\\" ++
        "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;b2s=\x1b\\" ++
        "\x1b]5522;type=read:status=DONE\x1b\\", alloc, &events));
    const contents = events[0].clipboard;
    defer contents.deinit(alloc);
    try testing.expectEqualStrings("ok", contents.get("text/plain").?);
}

test "parse: osc terminator is the first BEL or ESC at any offset" {
    const Tag = std.meta.Tag(OscTerminator);
    const cases = [_]struct { []const u8, Tag }{
        .{ "\x07\x1b\\", .bel },
        .{ "\x1b\\\x07", .st },
        .{ "\x1bx\x07", .bare_esc },
        .{ "\x1b", .trailing_esc },
        .{ "", .none },
    };
    // Offsets on both sides of the 16-byte chunk boundaries.
    var buf: [64]u8 = undefined;
    for (0..48) |offset| {
        for (cases) |case| {
            const tail, const tag = case;
            @memset(buf[0..offset], 'a');
            @memcpy(buf[offset..][0..tail.len], tail);
            const got = findOscTerminator(buf[0 .. offset + tail.len], 0);
            try testing.expectEqual(tag, std.meta.activeTag(got));
            switch (got) {
                .bel, .st, .bare_esc, .trailing_esc => |i| try testing.expectEqual(offset, i),
                .none => {},
            }
        }
    }
}
