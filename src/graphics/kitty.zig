//! Commands and replies of the kitty graphics protocol
//! (https://sw.kovidgoyal.net/kitty/graphics-protocol/). Each field's doc
//! comment starts with the protocol key it sets.

const std = @import("std");
const base64Encoder = std.base64.standard.Encoder;
const Writer = std.Io.Writer;

/// The most payload bytes one escape sequence carries
pub const max_chunk_len = 4096;

/// The most raw bytes whose base64 encoding fits in one chunk
const raw_chunk_len = max_chunk_len / 4 * 3;

/// a: what a command does
pub const Action = enum(u8) {
    transmit = 't',
    transmit_and_place = 'T',
    query = 'q',
    place = 'p',
    delete = 'd',
    frame = 'f',
    animate = 'a',
    compose = 'c',
};

/// q: which replies the terminal leaves out
pub const Quiet = enum(u2) {
    none = 0,
    ok = 1,
    all = 2,
};

/// f
pub const Format = enum(u8) {
    indexed = 8,
    indexed_alpha = 16,
    rgb = 24,
    rgba = 32,
    png = 100,
};

/// t
pub const Medium = enum(u8) {
    direct = 'd',
    file = 'f',
    temp_file = 't',
    shared_memory = 's',
};

/// o
pub const Compression = enum(u8) {
    zlib = 'z',
};

/// Image data, for transmit, transmit_and_place, query and frame commands
pub const Transmission = struct {
    /// f
    format: ?Format = null,
    /// t
    medium: ?Medium = null,
    /// s: width in pixels
    width: ?u32 = null,
    /// v: height in pixels
    height: ?u32 = null,
    /// S: bytes to read from a file or shared memory, or the size of PNG
    /// data before compression
    size: ?u32 = null,
    /// O: where to start reading a file or shared memory
    offset: ?u32 = null,
    /// o
    compression: ?Compression = null,
    /// N
    hints: Hints = .{},

    pub const Hints = packed struct(u32) {
        /// The image is shown briefly
        transient: bool = false,
        _: u31 = 0,
    };

    /// Writes f, s, v, S, O and o, the keys that come before the ids
    fn writeKeysBeforeIds(self: Transmission, k: *Keys) Writer.Error!void {
        if (self.format) |f| try k.int('f', @backingInt(f));
        try k.optInt('s', self.width);
        try k.optInt('v', self.height);
        try k.optInt('S', self.size);
        try k.optInt('O', self.offset);
        if (self.compression) |o| try k.char('o', @backingInt(o));
    }

    /// Writes t and N, the keys that come after the ids
    fn writeKeysAfterIds(self: Transmission, k: *Keys) Writer.Error!void {
        if (self.medium) |t| try k.char('t', @backingInt(t));
        const hints: u32 = @bitCast(self.hints);
        if (hints != 0) try k.int('N', hints);
    }
};

/// Where and how to show an image
pub const Placement = struct {
    /// X: pixel offset into the first cell, less than a cell's width
    offset_x: ?u32 = null,
    /// Y: pixel offset into the first cell, less than a cell's height
    offset_y: ?u32 = null,
    /// x: left edge of the part of the image to show, in pixels
    source_x: ?u32 = null,
    /// y: top edge of the part of the image to show, in pixels
    source_y: ?u32 = null,
    /// w: width of the part of the image to show, in pixels
    source_width: ?u32 = null,
    /// h: height of the part of the image to show, in pixels
    source_height: ?u32 = null,
    /// r: rows to scale the image to
    rows: ?u32 = null,
    /// c: columns to scale the image to
    columns: ?u32 = null,
    /// z: stacking order. Below zero draws under text, and below
    /// -1_073_741_824 under cells with a background color.
    z_index: ?i32 = null,
    /// C
    cursor: ?Cursor = null,
    /// U=1: a virtual placement, shown through Unicode placeholders
    virtual: bool = false,
    /// P, Q, H, V: place relative to another placement
    parent: ?Parent = null,

    pub const Cursor = enum(u1) { move = 0, stay = 1 };

    pub const Parent = struct {
        /// P
        image_id: u32,
        /// Q
        placement_id: ?u32 = null,
        /// H: columns right of the parent's top-left cell
        columns: i32 = 0,
        /// V: rows below the parent's top-left cell
        rows: i32 = 0,
    };

    fn write(self: Placement, k: *Keys) Writer.Error!void {
        try k.optInt('X', self.offset_x);
        try k.optInt('Y', self.offset_y);
        try k.optInt('x', self.source_x);
        try k.optInt('y', self.source_y);
        try k.optInt('w', self.source_width);
        try k.optInt('h', self.source_height);
        try k.optInt('r', self.rows);
        try k.optInt('c', self.columns);
        try k.optInt('z', self.z_index);
        if (self.cursor) |c| try k.int('C', @backingInt(c));
        if (self.virtual) try k.int('U', 1);
        if (self.parent) |parent| {
            try k.int('P', parent.image_id);
            try k.optInt('Q', parent.placement_id);
            if (parent.columns != 0) try k.int('H', parent.columns);
            if (parent.rows != 0) try k.int('V', parent.rows);
        }
    }
};

/// d: which placements to delete. Cells are 1-based, as in the protocol.
pub const Delete = struct {
    target: Target = .visible,
    /// Use the uppercase selector, which also frees image data that no
    /// placement uses any more
    free: bool = false,

    pub const Target = union(enum) {
        /// a: every placement on screen
        visible,
        /// i: the command's image id, and its placement id if it has one
        image,
        /// n: the newest image with the command's image number, and its
        /// placement id if it has one
        number,
        /// c: placements under the cursor
        cursor,
        /// f: animation frames
        frames,
        /// p: placements over a cell
        cell: Cell,
        /// q: placements over a cell with a z-index
        cell_z: CellZ,
        /// r: images with ids from first to last
        id_range: IdRange,
        /// x: placements over a column
        column: u32,
        /// y: placements over a row
        row: u32,
        /// z: placements with a z-index
        z_index: i32,
    };

    pub const Cell = struct { x: u32, y: u32 };
    pub const CellZ = struct { x: u32, y: u32, z: i32 };
    pub const IdRange = struct { first: u32, last: u32 };

    fn writeSelector(self: Delete, k: *Keys) Writer.Error!void {
        // d=a is the default
        if (self.target == .visible and !self.free) return;
        const c: u8 = switch (self.target) {
            .visible => 'a',
            .image => 'i',
            .number => 'n',
            .cursor => 'c',
            .frames => 'f',
            .cell => 'p',
            .cell_z => 'q',
            .id_range => 'r',
            .column => 'x',
            .row => 'y',
            .z_index => 'z',
        };
        try k.char('d', if (self.free) std.ascii.toUpper(c) else c);
    }

    fn writeTarget(self: Delete, k: *Keys) Writer.Error!void {
        switch (self.target) {
            .cell => |c| {
                try k.int('x', c.x);
                try k.int('y', c.y);
            },
            .cell_z => |c| {
                try k.int('x', c.x);
                try k.int('y', c.y);
                try k.int('z', c.z);
            },
            .id_range => |r| {
                try k.int('x', r.first);
                try k.int('y', r.last);
            },
            .column => |x| try k.int('x', x),
            .row => |y| try k.int('y', y),
            .z_index => |z| try k.int('z', z),
            .visible, .image, .number, .cursor, .frames => {},
        }
    }
};

/// The character a Unicode placeholder cell holds
pub const placeholder = 0x10eeee;

/// The diacritics for the numbers 0 to 296 in placeholder cells, from
/// kitty's rowcolumn-diacritics.txt
pub const placeholder_diacritics = [_]u21{
    0x0305,  0x030d,  0x030e,  0x0310,  0x0312,  0x033d,  0x033e,  0x033f,
    0x0346,  0x034a,  0x034b,  0x034c,  0x0350,  0x0351,  0x0352,  0x0357,
    0x035b,  0x0363,  0x0364,  0x0365,  0x0366,  0x0367,  0x0368,  0x0369,
    0x036a,  0x036b,  0x036c,  0x036d,  0x036e,  0x036f,  0x0483,  0x0484,
    0x0485,  0x0486,  0x0487,  0x0592,  0x0593,  0x0594,  0x0595,  0x0597,
    0x0598,  0x0599,  0x059c,  0x059d,  0x059e,  0x059f,  0x05a0,  0x05a1,
    0x05a8,  0x05a9,  0x05ab,  0x05ac,  0x05af,  0x05c4,  0x0610,  0x0611,
    0x0612,  0x0613,  0x0614,  0x0615,  0x0616,  0x0617,  0x0657,  0x0658,
    0x0659,  0x065a,  0x065b,  0x065d,  0x065e,  0x06d6,  0x06d7,  0x06d8,
    0x06d9,  0x06da,  0x06db,  0x06dc,  0x06df,  0x06e0,  0x06e1,  0x06e2,
    0x06e4,  0x06e7,  0x06e8,  0x06eb,  0x06ec,  0x0730,  0x0732,  0x0733,
    0x0735,  0x0736,  0x073a,  0x073d,  0x073f,  0x0740,  0x0741,  0x0743,
    0x0745,  0x0747,  0x0749,  0x074a,  0x07eb,  0x07ec,  0x07ed,  0x07ee,
    0x07ef,  0x07f0,  0x07f1,  0x07f3,  0x0816,  0x0817,  0x0818,  0x0819,
    0x081b,  0x081c,  0x081d,  0x081e,  0x081f,  0x0820,  0x0821,  0x0822,
    0x0823,  0x0825,  0x0826,  0x0827,  0x0829,  0x082a,  0x082b,  0x082c,
    0x082d,  0x0951,  0x0953,  0x0954,  0x0f82,  0x0f83,  0x0f86,  0x0f87,
    0x135d,  0x135e,  0x135f,  0x17dd,  0x193a,  0x1a17,  0x1a75,  0x1a76,
    0x1a77,  0x1a78,  0x1a79,  0x1a7a,  0x1a7b,  0x1a7c,  0x1b6b,  0x1b6d,
    0x1b6e,  0x1b6f,  0x1b70,  0x1b71,  0x1b72,  0x1b73,  0x1cd0,  0x1cd1,
    0x1cd2,  0x1cda,  0x1cdb,  0x1ce0,  0x1dc0,  0x1dc1,  0x1dc3,  0x1dc4,
    0x1dc5,  0x1dc6,  0x1dc7,  0x1dc8,  0x1dc9,  0x1dcb,  0x1dcc,  0x1dd1,
    0x1dd2,  0x1dd3,  0x1dd4,  0x1dd5,  0x1dd6,  0x1dd7,  0x1dd8,  0x1dd9,
    0x1dda,  0x1ddb,  0x1ddc,  0x1ddd,  0x1dde,  0x1ddf,  0x1de0,  0x1de1,
    0x1de2,  0x1de3,  0x1de4,  0x1de5,  0x1de6,  0x1dfe,  0x20d0,  0x20d1,
    0x20d4,  0x20d5,  0x20d6,  0x20d7,  0x20db,  0x20dc,  0x20e1,  0x20e7,
    0x20e9,  0x20f0,  0x2cef,  0x2cf0,  0x2cf1,  0x2de0,  0x2de1,  0x2de2,
    0x2de3,  0x2de4,  0x2de5,  0x2de6,  0x2de7,  0x2de8,  0x2de9,  0x2dea,
    0x2deb,  0x2dec,  0x2ded,  0x2dee,  0x2def,  0x2df0,  0x2df1,  0x2df2,
    0x2df3,  0x2df4,  0x2df5,  0x2df6,  0x2df7,  0x2df8,  0x2df9,  0x2dfa,
    0x2dfb,  0x2dfc,  0x2dfd,  0x2dfe,  0x2dff,  0xa66f,  0xa67c,  0xa67d,
    0xa6f0,  0xa6f1,  0xa8e0,  0xa8e1,  0xa8e2,  0xa8e3,  0xa8e4,  0xa8e5,
    0xa8e6,  0xa8e7,  0xa8e8,  0xa8e9,  0xa8ea,  0xa8eb,  0xa8ec,  0xa8ed,
    0xa8ee,  0xa8ef,  0xa8f0,  0xa8f1,  0xaab0,  0xaab2,  0xaab3,  0xaab7,
    0xaab8,  0xaabe,  0xaabf,  0xaac1,  0xfe20,  0xfe21,  0xfe22,  0xfe23,
    0xfe24,  0xfe25,  0xfe26,  0x10a0f, 0x10a38, 0x1d185, 0x1d186, 0x1d187,
    0x1d188, 0x1d189, 0x1d1aa, 0x1d1ab, 0x1d1ac, 0x1d1ad, 0x1d242, 0x1d243,
    0x1d244,
};

/// Writes one placeholder cell for `image_id` at `row` and `col` of its
/// placement. All three diacritics are written, so the cell decodes alone.
pub fn writePlaceholder(w: *Writer, row: u16, col: u16, image_id: u32) Writer.Error!void {
    for ([_]u21{
        placeholder,
        placeholder_diacritics[row],
        placeholder_diacritics[col],
        placeholder_diacritics[image_id >> 24],
    }) |cp| {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try w.writeAll(buf[0..len]);
    }
}

/// Protocol features a terminal may lack, learned from feature query replies.
/// Features from before kitty 0.28 (p, q, I and C=1) have no flag: vaxis
/// relies on them whenever the terminal has graphics.
pub const Features = packed struct(u8) {
    /// U=1: virtual placements shown through Unicode placeholders
    placeholders: bool = false,
    /// P: placements relative to another placement
    relative: bool = false,
    /// a=f and a=a
    animation: bool = false,
    /// a=c
    compose: bool = false,
    /// d=r and d=R
    delete_range: bool = false,
    /// o=z
    compression: bool = false,
    /// f=8, and in kitty f=16 with it
    indexed: bool = false,
    /// N=1
    transient_hint: bool = false,

    /// Reads the features a feature query reply confirms from its keys, or
    /// null when the reply has no e key and so answers no feature query
    pub fn fromReply(keys: []const u8) ?Features {
        var action: ?u8 = null;
        var features: Features = .{};
        var it = std.mem.splitScalar(u8, keys, ',');
        while (it.next()) |pair| {
            if (pair.len < 3 or pair[1] != '=') continue;
            const value = pair[2..];
            switch (pair[0]) {
                'e' => action = value[0],
                'U' => features.placeholders = true,
                'P' => features.relative = true,
                'd' => features.delete_range = std.mem.eql(u8, value, "r"),
                'o' => features.compression = true,
                'f' => features.indexed = std.mem.eql(u8, value, "8"),
                'N' => features.transient_hint = true,
                else => {},
            }
        }
        switch (action orelse return null) {
            'f' => features.animation = true,
            'c' => features.compose = true,
            else => {},
        }
        return features;
    }
};

/// a=q: checks support without storing anything. With `feature` set, the
/// terminal replies with the keys it supports for that action.
pub const Query = struct {
    /// e
    feature: ?Action = null,
    transmission: Transmission = .{},
    placement: Placement = .{},
    delete: ?Delete = null,
};

/// a=f: image data for an animation frame. The transmission's width and
/// height are the size of the rectangle the data covers.
pub const Frame = struct {
    transmission: Transmission = .{},
    /// x: left edge of the rectangle in the frame, in pixels
    x: ?u32 = null,
    /// y: top edge of the rectangle in the frame, in pixels
    y: ?u32 = null,
    /// c: 1-based frame to start from. Without it the frame starts
    /// transparent, or filled with `background`.
    base_frame: ?u32 = null,
    /// r: 1-based frame to change. Without it a new frame is added.
    edit_frame: ?u32 = null,
    /// X=1: replace pixels instead of blending them
    overwrite: bool = false,
    /// Y: background color as 0xRRGGBBAA
    background: ?u32 = null,
    /// z: milliseconds to show the frame. Negative skips the frame.
    gap: ?i32 = null,

    fn write(self: Frame, k: *Keys) Writer.Error!void {
        try k.optInt('x', self.x);
        try k.optInt('y', self.y);
        try k.optInt('c', self.base_frame);
        try k.optInt('r', self.edit_frame);
        if (self.overwrite) try k.int('X', 1);
        try k.optInt('Y', self.background);
        try k.optInt('z', self.gap);
    }
};

/// a=a: controls an animation
pub const Animation = struct {
    /// s
    state: ?State = null,
    /// v: 1 loops forever, and n loops n-1 times
    loops: ?u32 = null,
    /// c: 1-based frame to show now
    current_frame: ?u32 = null,
    /// r: 1-based frame whose gap to set
    frame: ?u32 = null,
    /// z: milliseconds to show `frame`
    gap: ?i32 = null,

    pub const State = enum(u2) {
        stop = 1,
        /// Run, and wait at the last frame for more frames
        wait = 2,
        /// Run, and loop
        loop = 3,
    };

    fn write(self: Animation, k: *Keys) Writer.Error!void {
        if (self.state) |s| try k.int('s', @backingInt(s));
        try k.optInt('v', self.loops);
        try k.optInt('c', self.current_frame);
        try k.optInt('r', self.frame);
        try k.optInt('z', self.gap);
    }
};

/// a=c: copies a rectangle from one frame onto another
pub const Composition = struct {
    /// r: 1-based frame to copy from
    source_frame: u32,
    /// c: 1-based frame to copy onto
    dest_frame: u32,
    /// x
    dest_x: ?u32 = null,
    /// y
    dest_y: ?u32 = null,
    /// X
    source_x: ?u32 = null,
    /// Y
    source_y: ?u32 = null,
    /// w: width in pixels. Default: the whole image.
    width: ?u32 = null,
    /// h: height in pixels. Default: the whole image.
    height: ?u32 = null,
    /// C=1: replace pixels instead of blending them
    overwrite: bool = false,

    fn write(self: Composition, k: *Keys) Writer.Error!void {
        try k.int('r', self.source_frame);
        try k.int('c', self.dest_frame);
        try k.optInt('x', self.dest_x);
        try k.optInt('y', self.dest_y);
        try k.optInt('X', self.source_x);
        try k.optInt('Y', self.source_y);
        try k.optInt('w', self.width);
        try k.optInt('h', self.height);
        if (self.overwrite) try k.int('C', 1);
    }
};

pub const Op = union(Action) {
    transmit: Transmission,
    transmit_and_place: struct {
        transmission: Transmission = .{},
        placement: Placement = .{},
    },
    query: Query,
    place: Placement,
    delete: Delete,
    frame: Frame,
    animate: Animation,
    compose: Composition,
};

const tmux_start = "\x1bPtmux;";
const tmux_end = "\x1b\\";

/// Writes an escape sequence wrapped for tmux's passthrough, which sends it
/// on to the outer terminal
pub fn writePassthrough(w: *Writer, seq: []const u8) Writer.Error!void {
    try w.writeAll(tmux_start);
    var rest = seq;
    while (std.mem.findScalar(u8, rest, 0x1b)) |i| {
        try w.writeAll(rest[0 .. i + 1]);
        try w.writeByte(0x1b);
        rest = rest[i + 1 ..];
    }
    try w.writeAll(rest);
    try w.writeAll(tmux_end);
}

pub const Command = struct {
    op: Op,
    /// i
    image_id: ?u32 = null,
    /// I: the terminal picks a free image id and replies with it
    image_number: ?u32 = null,
    /// p
    placement_id: ?u32 = null,
    /// q
    quiet: ?Quiet = null,
    /// Wrap each escape sequence for tmux's passthrough
    tmux: bool = false,

    /// Writes the command as one escape sequence. A payload, even an empty
    /// one, follows a semicolon. Keys are written in a fixed order, which
    /// the tests below pin byte for byte.
    pub fn write(self: Command, w: *Writer, payload: ?[]const u8) Writer.Error!void {
        try self.writeSequence(w, null, payload);
    }

    /// Writes the command with `payload` split into chunks of at most
    /// max_chunk_len bytes. A payload that fits in one chunk is written
    /// whole, with no m key.
    pub fn writeChunked(self: Command, w: *Writer, payload: []const u8) Writer.Error!void {
        if (payload.len <= max_chunk_len) return self.write(w, payload);

        try self.writeSequence(w, true, payload[0..max_chunk_len]);
        // Later chunks carry only m and q, and a=f for frame data
        const rest = self.continuation();
        var i: usize = max_chunk_len;
        while (i < payload.len) : (i += max_chunk_len) {
            const end = @min(i + max_chunk_len, payload.len);
            try rest.writeSequence(w, end < payload.len, payload[i..end]);
        }
    }

    /// Writes the command with `data` base64-encoded while it is written,
    /// split into chunks of at most max_chunk_len bytes. The output is the
    /// same as `writeChunked` with the base64 encoding of `data`, without
    /// encoding or copying the whole payload first.
    pub fn writeBase64Chunked(self: Command, w: *Writer, data: []const u8) Writer.Error!void {
        var stream: Base64ChunkWriter = .init(self, w);
        try stream.write(data);
        try stream.finish();
    }

    fn continuation(self: Command) Command {
        return .{
            .op = if (self.op == .frame) .{ .frame = .{} } else .{ .transmit = .{} },
            .quiet = self.quiet,
            .tmux = self.tmux,
        };
    }

    fn writeSequence(self: Command, w: *Writer, more: ?bool, payload: ?[]const u8) Writer.Error!void {
        // Keys and base64 payloads hold no ESC, so only the APC's own ESCs
        // need doubling
        try w.writeAll(if (self.tmux) tmux_start ++ "\x1b\x1b_G" else "\x1b_G");
        try self.writeKeys(w, more);
        if (payload) |p| {
            try w.writeByte(';');
            try w.writeAll(p);
        }
        try w.writeAll(if (self.tmux) "\x1b\x1b\\" ++ tmux_end else "\x1b\\");
    }

    fn writeKeys(self: Command, w: *Writer, more: ?bool) Writer.Error!void {
        var k: Keys = .{ .w = w };
        const action: Action = self.op;
        if (action != .transmit) try k.char('a', @backingInt(action));
        switch (self.op) {
            .delete => |d| try d.writeSelector(&k),
            .query => |q| {
                if (q.delete) |d| try d.writeSelector(&k);
                if (q.feature) |e| try k.char('e', @backingInt(e));
            },
            else => {},
        }

        const transmission: ?Transmission = switch (self.op) {
            .transmit => |t| t,
            .transmit_and_place => |tp| tp.transmission,
            .query => |q| q.transmission,
            .frame => |f| f.transmission,
            .place, .delete, .animate, .compose => null,
        };
        if (transmission) |t| try t.writeKeysBeforeIds(&k);
        try k.optInt('i', self.image_id);
        try k.optInt('I', self.image_number);
        try k.optInt('p', self.placement_id);
        if (transmission) |t| try t.writeKeysAfterIds(&k);

        switch (self.op) {
            .transmit => {},
            .transmit_and_place => |tp| try tp.placement.write(&k),
            .query => |q| {
                try q.placement.write(&k);
                if (q.delete) |d| try d.writeTarget(&k);
            },
            .place => |p| try p.write(&k),
            .delete => |d| try d.writeTarget(&k),
            .frame => |f| try f.write(&k),
            .animate => |a| try a.write(&k),
            .compose => |c| try c.write(&k),
        }

        if (self.quiet) |q| try k.int('q', @backingInt(q));
        if (more) |m| try k.int('m', @intFromBool(m));
    }
};

/// Streams raw bytes as a command's base64 payload chunks through a stack
/// buffer. Call `write` for each piece of raw data, then `finish` once.
pub const Base64ChunkWriter = struct {
    cmd: Command,
    w: *Writer,
    /// Raw bytes not written yet. A full chunk waits for the next byte, so
    /// the last chunk knows whether it sets m.
    buf: [raw_chunk_len]u8 = undefined,
    len: usize = 0,
    /// Whether the first chunk, which carries the command's keys, was written
    started: bool = false,

    pub fn init(cmd: Command, w: *Writer) Base64ChunkWriter {
        return .{ .cmd = cmd, .w = w };
    }

    /// Writes raw bytes that extend the payload
    pub fn write(self: *Base64ChunkWriter, data: []const u8) Writer.Error!void {
        var rest = data;
        while (rest.len > 0) {
            if (self.len == raw_chunk_len) {
                // Another byte follows, so the full chunk is not the last
                try self.emit(true);
                self.started = true;
                self.len = 0;
            }
            const n = @min(raw_chunk_len - self.len, rest.len);
            @memcpy(self.buf[self.len..][0..n], rest[0..n]);
            self.len += n;
            rest = rest[n..];
        }
    }

    /// Writes the remaining bytes as the last chunk
    pub fn finish(self: *Base64ChunkWriter) Writer.Error!void {
        try self.emit(if (self.started) false else null);
    }

    fn emit(self: *Base64ChunkWriter, more: ?bool) Writer.Error!void {
        var encoded_buf: [max_chunk_len]u8 = undefined;
        const encoded = base64Encoder.encode(&encoded_buf, self.buf[0..self.len]);
        if (!self.started) {
            try self.cmd.writeSequence(self.w, more, encoded);
            return;
        }
        try self.cmd.continuation().writeSequence(self.w, more, encoded);
    }
};

const Keys = struct {
    w: *Writer,
    n: usize = 0,

    fn sep(self: *Keys) Writer.Error!void {
        if (self.n > 0) try self.w.writeByte(',');
        self.n += 1;
    }

    fn int(self: *Keys, key: u8, value: anytype) Writer.Error!void {
        try self.sep();
        try self.w.print("{c}={d}", .{ key, value });
    }

    fn optInt(self: *Keys, key: u8, value: anytype) Writer.Error!void {
        if (value) |v| try self.int(key, v);
    }

    fn char(self: *Keys, key: u8, value: u8) Writer.Error!void {
        try self.sep();
        try self.w.print("{c}={c}", .{ key, value });
    }
};

/// A reply's ids and error code. An id the reply left out is 0, which is
/// never a valid id.
pub const Status = struct {
    image_id: u32 = 0,
    image_number: u32 = 0,
    placement_id: u32 = 0,
    /// null when the command succeeded
    err: ?Reply.Code = null,
};

/// A reply from the terminal: the text between "ESC _ G" and "ESC \"
pub const Reply = struct {
    /// i
    image_id: ?u32 = null,
    /// I
    image_number: ?u32 = null,
    /// p
    placement_id: ?u32 = null,
    /// The keys before the message, as sent. A reply to a feature query lists
    /// the supported keys here.
    keys: []const u8 = "",
    result: Result,

    pub const Result = union(enum) {
        ok,
        err: Error,
    };

    pub const Error = struct {
        code: Code,
        /// The error's name as sent, such as "ENOENT"
        name: []const u8,
        /// The text after the name's colon
        detail: []const u8 = "",
    };

    pub const Code = enum {
        /// ENOENT
        not_found,
        /// EINVAL
        invalid,
        /// EBADF
        bad_file,
        /// ECYCLE
        cycle,
        /// ENOPARENT
        no_parent,
        /// ETOODEEP
        too_deep,
        /// ENOSPC
        no_space,
        unknown,
    };

    /// The reply's slices point into `body`, so it must outlive the reply
    pub fn parse(body: []const u8) error{InvalidReply}!Reply {
        const semi = std.mem.findScalar(u8, body, ';') orelse return error.InvalidReply;
        const message = body[semi + 1 ..];
        if (message.len == 0) return error.InvalidReply;

        var reply: Reply = .{ .keys = body[0..semi], .result = .ok };
        var it = reply.iterator();
        while (it.next()) |kv| {
            const field: *?u32 = switch (kv.key) {
                'i' => &reply.image_id,
                'I' => &reply.image_number,
                'p' => &reply.placement_id,
                else => continue,
            };
            field.* = std.fmt.parseUnsigned(u32, kv.value, 10) catch return error.InvalidReply;
        }
        if (it.invalid) return error.InvalidReply;

        if (!std.mem.eql(u8, message, "OK")) {
            const colon = std.mem.findScalar(u8, message, ':');
            const name = message[0 .. colon orelse message.len];
            reply.result = .{ .err = .{
                .code = code_names.get(name) orelse .unknown,
                .name = name,
                .detail = if (colon) |c| message[c + 1 ..] else "",
            } };
        }
        return reply;
    }

    /// Returns the reply's ids and error code, which outlive `body`
    pub fn status(self: Reply) Status {
        return .{
            .image_id = self.image_id orelse 0,
            .image_number = self.image_number orelse 0,
            .placement_id = self.placement_id orelse 0,
            .err = switch (self.result) {
                .ok => null,
                .err => |e| e.code,
            },
        };
    }

    /// Returns the value of `key`, or null when the reply does not have it
    pub fn get(self: Reply, key: u8) ?[]const u8 {
        var it = self.iterator();
        while (it.next()) |kv| {
            if (kv.key == key) return kv.value;
        }
        return null;
    }

    fn iterator(self: Reply) KeyIterator {
        return .{ .inner = std.mem.tokenizeScalar(u8, self.keys, ',') };
    }

    const KeyIterator = struct {
        inner: std.mem.TokenIterator(u8, .scalar),
        invalid: bool = false,

        const KeyValue = struct { key: u8, value: []const u8 };

        fn next(self: *KeyIterator) ?KeyValue {
            const pair = self.inner.next() orelse return null;
            if (pair.len < 2 or pair[1] != '=') {
                self.invalid = true;
                return null;
            }
            return .{ .key = pair[0], .value = pair[2..] };
        }
    };

    const code_names: std.StaticStringMap(Code) = .initComptime(.{
        .{ "ENOENT", .not_found },
        .{ "EINVAL", .invalid },
        .{ "EBADF", .bad_file },
        .{ "ECYCLE", .cycle },
        .{ "ENOPARENT", .no_parent },
        .{ "ETOODEEP", .too_deep },
        .{ "ENOSPC", .no_space },
    });
};

const testing = std.testing;

fn expectWrite(expected: []const u8, cmd: Command, payload: ?[]const u8) !void {
    var buf: [512]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try cmd.write(&w, payload);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "write: transmit" {
    try expectWrite("\x1b_Gf=24,s=3,v=2,i=7,t=f;cGF0aA==\x1b\\", .{
        .op = .{ .transmit = .{ .format = .rgb, .width = 3, .height = 2, .medium = .file } },
        .image_id = 7,
    }, "cGF0aA==");
    try expectWrite("\x1b_Gf=100,i=7,t=t;cA==\x1b\\", .{
        .op = .{ .transmit = .{ .format = .png, .medium = .temp_file } },
        .image_id = 7,
    }, "cA==");
    try expectWrite(
        "\x1b_Gf=8,s=1,v=1,S=10,O=20,o=z,I=4,p=5,t=s,N=1,q=2;AA==\x1b\\",
        .{
            .op = .{ .transmit = .{
                .format = .indexed,
                .medium = .shared_memory,
                .width = 1,
                .height = 1,
                .size = 10,
                .offset = 20,
                .compression = .zlib,
                .hints = .{ .transient = true },
            } },
            .image_number = 4,
            .placement_id = 5,
            .quiet = .all,
        },
        "AA==",
    );
    try expectWrite(
        "\x1b_Gf=16,t=d\x1b\\",
        .{ .op = .{ .transmit = .{ .format = .indexed_alpha, .medium = .direct } } },
        null,
    );
    try expectWrite("\x1b_Gf=32\x1b\\", .{ .op = .{ .transmit = .{ .format = .rgba } } }, null);
}

test "write: place" {
    try expectWrite("\x1b_Ga=p,i=1,X=2,Y=3,x=4,y=5,w=6,h=7,r=8,c=9,z=-10,C=1\x1b\\", .{
        .op = .{ .place = .{
            .offset_x = 2,
            .offset_y = 3,
            .source_x = 4,
            .source_y = 5,
            .source_width = 6,
            .source_height = 7,
            .rows = 8,
            .columns = 9,
            .z_index = -10,
            .cursor = .stay,
        } },
        .image_id = 1,
    }, null);
    try expectWrite("\x1b_Ga=p,i=1,p=2,C=0,U=1,P=3,Q=4,H=-5,V=6\x1b\\", .{
        .op = .{ .place = .{
            .cursor = .move,
            .virtual = true,
            .parent = .{ .image_id = 3, .placement_id = 4, .columns = -5, .rows = 6 },
        } },
        .image_id = 1,
        .placement_id = 2,
    }, null);
    try expectWrite("\x1b_Ga=p,i=4294967295,P=3\x1b\\", .{
        .op = .{ .place = .{ .parent = .{ .image_id = 3 } } },
        .image_id = std.math.maxInt(u32),
    }, null);
}

test "write: transmit and place" {
    try expectWrite("\x1b_Ga=T,f=100,i=1,t=d,c=2,U=1,q=1;AA==\x1b\\", .{
        .op = .{ .transmit_and_place = .{
            .transmission = .{ .format = .png, .medium = .direct },
            .placement = .{ .columns = 2, .virtual = true },
        } },
        .image_id = 1,
        .quiet = .ok,
    }, "AA==");
}

test "placeholder diacritics" {
    try testing.expectEqual(297, placeholder_diacritics.len);
    try testing.expectEqual(0x0305, placeholder_diacritics[0]);
    try testing.expectEqual(0x030d, placeholder_diacritics[1]);
    try testing.expectEqual(0x1d244, placeholder_diacritics[296]);

    var buf: [32]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writePlaceholder(&w, 0, 1, 0x0200_0000);
    try testing.expectEqualStrings("\u{10EEEE}\u{0305}\u{030D}\u{030E}", w.buffered());
}

test "Features.fromReply" {
    const cases = [_]struct { []const u8, ?Features }{
        .{ "i=31,e=T,C=1,U=1", .{ .placeholders = true } },
        .{ "i=31,e=T,C=1", .{} },
        .{ "i=31,e=p,P=1", .{ .relative = true } },
        .{ "i=31,e=f", .{ .animation = true } },
        .{ "i=31,e=c", .{ .compose = true } },
        .{ "i=31,e=d,d=r", .{ .delete_range = true } },
        .{ "i=31,e=t,o=z,f=8,N=1", .{ .compression = true, .indexed = true, .transient_hint = true } },
        .{ "i=31,e=t,f=16", .{} },
        .{ "i=31", null },
    };
    for (cases) |case| {
        const keys, const expected = case;
        try testing.expectEqual(expected, Features.fromReply(keys));
    }
}

test "write: query" {
    try expectWrite("\x1b_Ga=q,f=24,s=1,v=1,i=31,t=d;AAAA\x1b\\", .{
        .op = .{ .query = .{ .transmission = .{ .format = .rgb, .width = 1, .height = 1, .medium = .direct } } },
        .image_id = 31,
    }, "AAAA");
    try expectWrite("\x1b_Ga=q,e=T,i=31,C=1,U=1\x1b\\", .{
        .op = .{ .query = .{ .feature = .transmit_and_place, .placement = .{ .cursor = .stay, .virtual = true } } },
        .image_id = 31,
    }, null);
    try expectWrite("\x1b_Ga=q,d=r,e=d,i=32,x=1,y=2\x1b\\", .{
        .op = .{ .query = .{
            .feature = .delete,
            .delete = .{ .target = .{ .id_range = .{ .first = 1, .last = 2 } } },
        } },
        .image_id = 32,
    }, null);
}

test "write: delete" {
    const Case = struct { target: Delete.Target, keys: []const u8 };
    const cases = [_]Case{
        .{ .target = .image, .keys = "i,i=5,p=6" },
        .{ .target = .number, .keys = "n,I=7,p=6" },
        .{ .target = .cursor, .keys = "c" },
        .{ .target = .frames, .keys = "f" },
        .{ .target = .{ .cell = .{ .x = 1, .y = 2 } }, .keys = "p,x=1,y=2" },
        .{ .target = .{ .cell_z = .{ .x = 1, .y = 2, .z = -3 } }, .keys = "q,x=1,y=2,z=-3" },
        .{
            .target = .{ .id_range = .{ .first = 1073741825, .last = 4294967295 } },
            .keys = "r,x=1073741825,y=4294967295",
        },
        .{ .target = .{ .column = 4 }, .keys = "x,x=4" },
        .{ .target = .{ .row = 5 }, .keys = "y,y=5" },
        .{ .target = .{ .z_index = -6 }, .keys = "z,z=-6" },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |free| {
            const ids: struct { i: ?u32 = null, I: ?u32 = null, p: ?u32 = null } = switch (case.target) {
                .image => .{ .i = 5, .p = 6 },
                .number => .{ .I = 7, .p = 6 },
                else => .{},
            };
            var keys_buf: [64]u8 = undefined;
            var keys = try std.mem.print(&keys_buf, "{s}", .{case.keys});
            if (free) keys[0] = std.ascii.toUpper(keys[0]);
            var expected_buf: [128]u8 = undefined;
            const expected = try std.mem.print(&expected_buf, "\x1b_Ga=d,d={s}\x1b\\", .{keys});
            try expectWrite(expected, .{
                .op = .{ .delete = .{ .target = case.target, .free = free } },
                .image_id = ids.i,
                .image_number = ids.I,
                .placement_id = ids.p,
            }, null);
        }
    }
    try expectWrite("\x1b_Ga=d\x1b\\", .{ .op = .{ .delete = .{} } }, null);
    try expectWrite("\x1b_Ga=d,d=A,q=2\x1b\\", .{ .op = .{ .delete = .{ .free = true } }, .quiet = .all }, null);
    try expectWrite(
        "\x1b_Ga=d,d=I,i=9;\x1b\\",
        .{ .op = .{ .delete = .{ .target = .image, .free = true } }, .image_id = 9 },
        "",
    );
}

test "write: animation" {
    try expectWrite("\x1b_Ga=f,f=32,s=10,v=20,i=1,x=3,y=4,c=1,r=2,X=1,Y=4278190335,z=-1;AA==\x1b\\", .{
        .op = .{ .frame = .{
            .transmission = .{ .format = .rgba, .width = 10, .height = 20 },
            .x = 3,
            .y = 4,
            .base_frame = 1,
            .edit_frame = 2,
            .overwrite = true,
            .background = 0xff0000ff,
            .gap = -1,
        } },
        .image_id = 1,
    }, "AA==");
    try expectWrite("\x1b_Ga=a,i=1,s=3,v=1,c=7,r=3,z=48\x1b\\", .{
        .op = .{ .animate = .{ .state = .loop, .loops = 1, .current_frame = 7, .frame = 3, .gap = 48 } },
        .image_id = 1,
    }, null);
    try expectWrite("\x1b_Ga=c,i=1,r=7,c=9,x=1,y=3,X=4,Y=8,w=23,h=27,C=1\x1b\\", .{
        .op = .{ .compose = .{
            .source_frame = 7,
            .dest_frame = 9,
            .dest_x = 1,
            .dest_y = 3,
            .source_x = 4,
            .source_y = 8,
            .width = 23,
            .height = 27,
            .overwrite = true,
        } },
        .image_id = 1,
    }, null);
}

/// Splits chunked output into its escape sequences
fn expectChunks(
    cmd: Command,
    payload: []const u8,
    expected_keys: []const []const u8,
    expected_lens: []const usize,
) !void {
    var w: Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try cmd.writeChunked(&w.writer, payload);
    var it = std.mem.splitSequence(u8, w.written(), "\x1b\\");
    var n: usize = 0;
    var offset: usize = 0;
    while (it.next()) |seq| {
        if (seq.len == 0) break;
        try testing.expect(n < expected_keys.len);
        try testing.expectStringStartsWith(seq, "\x1b_G");
        const body = seq[3..];
        const semi = std.mem.findScalar(u8, body, ';');
        const keys = if (semi) |s| body[0..s] else body;
        const data = if (semi) |s| body[s + 1 ..] else "";
        try testing.expectEqualStrings(expected_keys[n], keys);
        try testing.expectEqual(expected_lens[n], data.len);
        try testing.expectEqualStrings(payload[offset..][0..data.len], data);
        if (n + 1 < expected_keys.len) try testing.expect(data.len % 4 == 0);
        offset += data.len;
        n += 1;
    }
    try testing.expectEqual(expected_keys.len, n);
    try testing.expectEqual(payload.len, offset);
}

test "tmux passthrough" {
    var w: Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    const cmd: Command = .{ .op = .{ .place = .{} }, .image_id = 3, .tmux = true };
    try cmd.write(&w.writer, null);
    try testing.expectEqualStrings("\x1bPtmux;\x1b\x1b_Ga=p,i=3\x1b\x1b\\\x1b\\", w.written());

    w.clearRetainingCapacity();
    const payload: [4096 + 1]u8 = @splat('A');
    const t: Command = .{ .op = .{ .transmit = .{} }, .image_id = 3, .tmux = true };
    try t.writeChunked(&w.writer, &payload);
    const head = "\x1bPtmux;\x1b\x1b_Gi=3,m=1;";
    try testing.expectStringStartsWith(w.written(), head);
    try testing.expectEqualStrings(
        "\x1b\x1b\\\x1b\\\x1bPtmux;\x1b\x1b_Gm=0;A\x1b\x1b\\\x1b\\",
        w.written()[head.len + 4096 ..],
    );

    w.clearRetainingCapacity();
    try writePassthrough(&w.writer, "\x1b[c");
    try testing.expectEqualStrings("\x1bPtmux;\x1b\x1b[c\x1b\\", w.written());
}

test "writeChunked" {
    const payload: [3 * 4096 + 8]u8 = @splat('A');
    const cmd: Command = .{ .op = .{ .transmit = .{ .format = .rgba, .width = 1, .height = 2 } }, .image_id = 3 };

    try expectChunks(cmd, payload[0..0], &.{"f=32,s=1,v=2,i=3"}, &.{0});
    try expectChunks(cmd, payload[0..1], &.{"f=32,s=1,v=2,i=3"}, &.{1});
    try expectChunks(cmd, payload[0..4096], &.{"f=32,s=1,v=2,i=3"}, &.{4096});
    try expectChunks(cmd, payload[0..4097], &.{ "f=32,s=1,v=2,i=3,m=1", "m=0" }, &.{ 4096, 1 });
    try expectChunks(
        cmd,
        payload[0 .. 3 * 4096 + 5],
        &.{ "f=32,s=1,v=2,i=3,m=1", "m=1", "m=1", "m=0" },
        &.{ 4096, 4096, 4096, 5 },
    );

    var quiet = cmd;
    quiet.quiet = .all;
    try expectChunks(quiet, payload[0..4097], &.{ "f=32,s=1,v=2,i=3,q=2,m=1", "q=2,m=0" }, &.{ 4096, 1 });

    const frame: Command = .{
        .op = .{ .frame = .{ .transmission = .{ .format = .rgba }, .gap = 40 } },
        .image_id = 3,
        .quiet = .ok,
    };
    try expectChunks(
        frame,
        payload[0..8193],
        &.{ "a=f,f=32,i=3,z=40,q=1,m=1", "a=f,q=1,m=1", "a=f,q=1,m=0" },
        &.{ 4096, 4096, 1 },
    );
}

test "writeBase64Chunked: byte-identical to writeChunked" {
    const sizes = [_]usize{ 0, 1, 2, 3, 3071, 3072, 3073, 6144, 6145 };
    var raw: [6145]u8 = undefined;
    for (&raw, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);

    const commands = [_]Command{
        .{ .op = .{ .transmit = .{ .format = .png } }, .image_id = 3, .quiet = .ok },
        .{ .op = .{ .frame = .{ .transmission = .{ .format = .png }, .gap = 40 } }, .image_id = 3, .quiet = .ok },
    };
    for (commands) |base_cmd| {
        for ([_]bool{ false, true }) |tmux| {
            var cmd = base_cmd;
            cmd.tmux = tmux;
            for (sizes) |size| {
                const data = raw[0..size];
                var encoded_buf: [8196]u8 = undefined;
                const encoded = encoded_buf[0..base64Encoder.calcSize(data.len)];
                _ = base64Encoder.encode(encoded, data);

                var expected_buf: [16 * 1024]u8 = undefined;
                var expected: Writer = .fixed(&expected_buf);
                try cmd.writeChunked(&expected, encoded);

                var got_buf: [16 * 1024]u8 = undefined;
                var got: Writer = .fixed(&got_buf);
                try cmd.writeBase64Chunked(&got, data);

                try testing.expectEqualStrings(expected.buffered(), got.buffered());
            }
        }
    }
}

test "Base64ChunkWriter: incremental writes split at any point" {
    const sizes = [_]usize{ 0, 1, 2, 3, 3071, 3072, 3073, 6144, 6145 };
    const steps = [_]usize{ 1, 2, 7, 3065, 3071, 1, 3072, 3, 4096 };
    var raw: [6145]u8 = undefined;
    for (&raw, 0..) |*byte, i| byte.* = @truncate(i *% 29 +% 11);

    const cmd: Command = .{
        .op = .{ .frame = .{ .transmission = .{ .format = .rgba }, .gap = 20 } },
        .image_id = 4,
        .quiet = .all,
        .tmux = true,
    };
    for (sizes) |size| {
        const data = raw[0..size];
        var expected_buf: [16 * 1024]u8 = undefined;
        var expected: Writer = .fixed(&expected_buf);
        try cmd.writeBase64Chunked(&expected, data);

        var got_buf: [16 * 1024]u8 = undefined;
        var got: Writer = .fixed(&got_buf);
        var stream: Base64ChunkWriter = .init(cmd, &got);
        var pos: usize = 0;
        var step: usize = 0;
        while (pos < data.len) : (step += 1) {
            const n = @min(steps[step % steps.len], data.len - pos);
            try stream.write(data[pos..][0..n]);
            pos += n;
        }
        try stream.finish();

        try testing.expectEqualStrings(expected.buffered(), got.buffered());
    }
}

test "Reply.parse" {
    {
        const r: Reply = try .parse("i=31;OK");
        try testing.expectEqual(@as(?u32, 31), r.image_id);
        try testing.expectEqual(@as(?u32, null), r.placement_id);
        try testing.expect(r.result == .ok);
    }
    {
        const r: Reply = try .parse("i=31,p=4;OK");
        try testing.expectEqual(@as(?u32, 31), r.image_id);
        try testing.expectEqual(@as(?u32, 4), r.placement_id);
    }
    {
        const r: Reply = try .parse("i=99,I=13;OK");
        try testing.expectEqual(@as(?u32, 99), r.image_id);
        try testing.expectEqual(@as(?u32, 13), r.image_number);
    }
    {
        const r: Reply = try .parse("i=31,e=T,C=1,U=1;OK");
        try testing.expectEqualStrings("i=31,e=T,C=1,U=1", r.keys);
        try testing.expectEqualStrings("T", r.get('e').?);
        try testing.expectEqualStrings("1", r.get('U').?);
        try testing.expectEqual(@as(?[]const u8, null), r.get('P'));
    }
    const codes = [_]struct { []const u8, Reply.Code }{
        .{ "ENOENT", .not_found },
        .{ "EINVAL", .invalid },
        .{ "EBADF", .bad_file },
        .{ "ECYCLE", .cycle },
        .{ "ENOPARENT", .no_parent },
        .{ "ETOODEEP", .too_deep },
        .{ "ENOSPC", .no_space },
        .{ "EBADPNG", .unknown },
    };
    for (codes) |c| {
        var buf: [64]u8 = undefined;
        const body = try std.mem.print(&buf, "i=2;{s}:some detail", .{c[0]});
        const r: Reply = try .parse(body);
        try testing.expectEqual(c[1], r.result.err.code);
        try testing.expectEqualStrings(c[0], r.result.err.name);
        try testing.expectEqualStrings("some detail", r.result.err.detail);
    }
    {
        const r: Reply = try .parse("i=2;EBADF:Failed to read image file");
        try testing.expectEqualStrings("Failed to read image file", r.result.err.detail);
    }
    {
        const r: Reply = try .parse("i=2;ENOENT");
        try testing.expectEqual(Reply.Code.not_found, r.result.err.code);
        try testing.expectEqualStrings("", r.result.err.detail);
    }
    {
        const r: Reply = try .parse(";OK");
        try testing.expectEqual(@as(?u32, null), r.image_id);
        try testing.expect(r.result == .ok);
    }
    try testing.expectError(error.InvalidReply, Reply.parse("i=31"));
    try testing.expectError(error.InvalidReply, Reply.parse("i=31;"));
    try testing.expectError(error.InvalidReply, Reply.parse("i=x;OK"));
    try testing.expectError(error.InvalidReply, Reply.parse("i=31,junk;OK"));
}
