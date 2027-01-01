//! The terminal: what is on the screen, and which keys are pressed.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const Repeat = @import("playlist.zig").Repeat;

const black = "0;0;0"; // #000000
const white = "212;212;212"; // #d4d4d4
const dim = "115;115;115"; // #737373
const accent = "217;119;87"; // #d97757
const line = "43;43;43"; // #2b2b2b

/// What there is to show. All text is clean (see tags.zig).
pub const View = struct {
    title: []const u8,
    artist: []const u8,
    album: []const u8,
    status: []const u8,
    playing: bool,
    /// Something went wrong.
    message: []const u8,
    position: f64,
    duration: ?f64,
    volume: u8,
    muted: bool,
    shuffled: bool,
    repeat: Repeat,
    /// The names in the order of playing, and which of them plays.
    queue: []const []const u8,
    order: []const u32,
    at: usize,
};

pub const Key = enum { toggle, back, forward, next, previous, louder, softer, mute, shuffle, repeat, quit };

extern fn setlocale(category: c_int, locale: [*:0]const u8) ?[*:0]const u8;
extern fn wcwidth(char: c_int) c_int;

pub const Terminal = struct {
    io: Io,
    gpa: std.mem.Allocator,
    before: posix.termios,
    frame: std.ArrayList(u8) = .empty,
    shown: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io) !Terminal {
        _ = setlocale(0, "C.UTF-8"); // LC_CTYPE, for wcwidth
        const before = try posix.tcgetattr(posix.STDIN_FILENO);
        var raw = before;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        try posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, raw);
        const self: Terminal = .{ .io = io, .gpa = gpa, .before = before };
        // Another screen, no cursor, and lines that do not wrap.
        try Io.File.stdout().writeStreamingAll(io, "\x1b[?1049h\x1b[?25l\x1b[?7l");
        return self;
    }

    pub fn deinit(self: *Terminal) void {
        Io.File.stdout().writeStreamingAll(self.io, leave) catch {};
        posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, self.before) catch {};
        self.frame.deinit(self.gpa);
        self.shown.deinit(self.gpa);
    }

    pub const leave = "\x1b[0m\x1b[?7h\x1b[?25h\x1b[?1049l";

    /// Writes nothing if it would look the same.
    pub fn show(self: *Terminal, view: View) !void {
        var size: posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        _ = std.os.linux.ioctl(posix.STDOUT_FILENO, std.os.linux.T.IOCGWINSZ, @intFromPtr(&size));
        self.frame.clearRetainingCapacity();
        try render(self.gpa, &self.frame, view, size.col, size.row);
        if (std.mem.eql(u8, self.frame.items, self.shown.items)) return;
        try Io.File.stdout().writeStreamingAll(self.io, self.frame.items);
        std.mem.swap(std.ArrayList(u8), &self.frame, &self.shown);
    }

    /// Something else was on the screen, or its size is different.
    pub fn forget(self: *Terminal) void {
        self.shown.clearRetainingCapacity();
    }

    /// What is typed, up to now. Null if the terminal is gone.
    pub fn keys(_: *Terminal, buffer: *[256]Key) ?[]Key {
        var bytes: [256]u8 = undefined;
        var n = posix.read(posix.STDIN_FILENO, &bytes) catch return null;
        if (n == 0) return null;
        // Esc, or the begin of an arrow that comes in two pieces?
        if (n == 1 and bytes[0] == 0x1b) {
            var fds = [_]posix.pollfd{.{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 }};
            if ((posix.poll(&fds, 25) catch 0) > 0) n += posix.read(posix.STDIN_FILENO, bytes[1..]) catch 0;
        }
        return parse(bytes[0..n], buffer);
    }
};

/// There are never more keys than bytes.
fn parse(bytes: []const u8, out: []Key) []Key {
    var n: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const key: ?Key = key: switch (bytes[i]) {
            0x1b => {
                i += 1;
                if (i == bytes.len or bytes[i] == 0x1b) break :key .quit;
                if (bytes[i] != '[' and bytes[i] != 'O') {
                    i += 1; // Alt and a key
                    break :key null;
                }
                i += 1;
                const begin = i;
                while (i < bytes.len and (bytes[i] < 0x40 or bytes[i] > 0x7e)) i += 1;
                if (i == bytes.len) break :key null;
                i += 1;
                // With Ctrl, Shift or others there are numbers before the letter.
                if (i - 1 != begin) break :key null;
                break :key switch (bytes[begin]) {
                    'A' => .previous,
                    'B' => .next,
                    'C' => .forward,
                    'D' => .back,
                    else => null,
                };
            },
            else => |b| {
                i += 1;
                break :key switch (b) {
                    ' ' => .toggle,
                    'h' => .back,
                    'l' => .forward,
                    'j' => .next,
                    'k' => .previous,
                    '+', '=' => .louder,
                    '-' => .softer,
                    'm' => .mute,
                    's' => .shuffle,
                    'r' => .repeat,
                    'q', 3 => .quit, // 3 is Ctrl+C
                    else => null,
                };
            },
        };
        if (key) |k| {
            out[n] = k;
            n += 1;
        }
    }
    return out[0..n];
}

const Pen = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    cols: usize,

    fn print(self: Pen, comptime format: []const u8, args: anytype) !void {
        try self.out.print(self.gpa, format, args);
    }

    /// Both from 0.
    fn at(self: Pen, row: usize, col: usize, color: []const u8) !void {
        try self.print("\x1b[{d};{d}H\x1b[38;2;{s}m", .{ row + 1, col + 1, color });
    }

    /// Returns how wide it was: at most `width`, with … where something is left out.
    fn text(self: Pen, s: []const u8, width: usize) !usize {
        const all = measure(s, std.math.maxInt(usize));
        if (all.width <= width) {
            try self.out.appendSlice(self.gpa, s);
            return all.width;
        }
        if (width == 0) return 0;
        const part = measure(s, width - 1);
        try self.out.appendSlice(self.gpa, s[0..part.bytes]);
        try self.out.appendSlice(self.gpa, "…");
        return part.width + 1;
    }

    fn repeat(self: Pen, s: []const u8, n: usize) !void {
        for (0..n) |_| try self.out.appendSlice(self.gpa, s);
    }

    /// A line from one side to the other.
    fn rule(self: Pen, row: usize, left: []const u8, right: []const u8) !void {
        try self.at(row, 0, line);
        try self.out.appendSlice(self.gpa, left);
        try self.repeat("─", self.cols - 2);
        try self.out.appendSlice(self.gpa, right);
    }
};

/// How much of it fits in `width`.
fn measure(s: []const u8, width: usize) struct { bytes: usize, width: usize } {
    var used: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const char = std.unicode.utf8Decode(s[i..@min(i + n, s.len)]) catch 0xfffd;
        const w = wcwidth(char);
        const wide: usize = if (w < 0) 1 else @intCast(w);
        if (used + wide > width) break;
        used += wide;
        i += n;
    }
    return .{ .bytes = @min(i, s.len), .width = used };
}

pub fn time(buffer: *[24]u8, seconds: f64) []const u8 {
    const s: u64 = @trunc(std.math.clamp(seconds, 0, 1e9));
    const result = if (s >= 3600)
        std.fmt.bufPrint(buffer, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 })
    else
        std.fmt.bufPrint(buffer, "{d}:{d:0>2}", .{ s / 60, s % 60 });
    return result catch unreachable;
}

const hints = "space play  h/l seek  j/k track  +/- volume  m mute  s shuffle  r repeat  q quit";

fn render(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: View, cols: usize, rows: usize) !void {
    const pen: Pen = .{ .gpa = gpa, .out = out, .cols = cols };
    // The terminal shows it in one go, if it can.
    try pen.print("\x1b[?2026h\x1b[0m\x1b[48;2;{s}m", .{black});
    for (0..rows) |row| {
        try pen.print("\x1b[{d};1H", .{row + 1});
        try pen.repeat(" ", cols);
    }
    const framed = cols >= 30 and rows >= 8;
    if (framed) try frame(pen, v, rows);
    const x: usize = if (framed) 2 else 0;
    const y: usize = if (framed) 1 else 0;
    const width = cols -| 2 * x;
    const end = if (framed) rows - 1 else rows;
    if (width > 0 and y < end) {
        try pen.at(y, x, white);
        try pen.print("\x1b[1m", .{});
        _ = try pen.text(v.title, width);
        try pen.print("\x1b[22m", .{});
    }
    // Without much room: the bar comes before who it is by.
    const spare = framed and rows >= 9;
    if (framed) {
        try pen.at(y + 1, x, dim);
        const used = try pen.text(v.artist, width);
        if (v.album.len > 0 and used + 4 < width) {
            if (used > 0) try pen.print(" · ", .{});
            _ = try pen.text(v.album, width - used - 3);
        }
    }
    const bar_row = if (!framed) y + 1 else if (spare) y + 3 else y + 2;
    if (bar_row < end) try bar(pen, v, bar_row, x, width);
    if (bar_row + 1 < end) try state(pen, v, bar_row + 1, x, width);
    if (framed) try queue(pen, v, bar_row + 2, rows, x, width);
    try pen.print("\x1b[0m\x1b[?2026l", .{});
}

fn frame(pen: Pen, v: View, rows: usize) !void {
    try pen.rule(0, "┌", "┐");
    for (1..rows - 1) |row| {
        try pen.at(row, 0, line);
        try pen.print("│", .{});
        try pen.at(row, pen.cols - 1, line);
        try pen.print("│", .{});
    }
    try pen.rule(rows - 1, "└", "┘");
    try pen.at(0, 2, accent);
    try pen.print(" luister ", .{});
    var buffer: [48]u8 = undefined;
    const count = std.fmt.bufPrint(&buffer, " {d}/{d} ", .{ v.at + 1, v.order.len }) catch unreachable;
    if (count.len + 14 < pen.cols) {
        try pen.at(0, pen.cols - 2 - count.len, dim);
        try pen.print("{s}", .{count});
    }
}

fn bar(pen: Pen, v: View, row: usize, x: usize, width: usize) !void {
    var one: [24]u8 = undefined;
    var two: [24]u8 = undefined;
    const now = time(&one, v.position);
    const all = if (v.duration) |d| time(&two, d) else "?:??";
    try pen.at(row, x, white);
    _ = try pen.text(now, width);
    if (width < now.len + all.len + 6) return;
    const long = width - now.len - all.len - 2;
    const part = if (v.duration) |d| std.math.clamp(v.position / d, 0, 1) else 0;
    const done: usize = @round(part * @as(f64, @floatFromInt(long)));
    try pen.at(row, x + now.len + 1, accent);
    try pen.repeat("━", done);
    try pen.print("\x1b[38;2;{s}m", .{line});
    try pen.repeat("━", long - done);
    try pen.at(row, x + width - all.len, dim);
    try pen.print("{s}", .{all});
}

fn state(pen: Pen, v: View, row: usize, x: usize, width: usize) !void {
    var buffer: [16]u8 = undefined;
    const volume = if (v.muted) "muted" else std.fmt.bufPrint(&buffer, "vol {d}%", .{v.volume}) catch unreachable;
    const repeat = switch (v.repeat) {
        .off => "repeat off",
        .all => "repeat all",
        .one => "repeat one",
    };
    const parts = [_]struct { []const u8, []const u8 }{
        .{ "shuffle", if (v.shuffled) accent else dim },
        .{ repeat, if (v.repeat != .off) accent else dim },
        .{ volume, if (v.muted) accent else white },
    };
    // From the right, as far as there is room.
    var right = width;
    var i = parts.len;
    while (i > 0) {
        i -= 1;
        const s, const color = parts[i];
        if (right < s.len + 2 + v.status.len) break;
        right -= s.len;
        try pen.at(row, x + right, color);
        try pen.print("{s}", .{s});
        right -|= 2;
    }
    const wrong = v.message.len > 0;
    try pen.at(row, x, if (wrong or v.playing) accent else dim);
    _ = try pen.text(if (wrong) v.message else v.status, right);
}

fn queue(pen: Pen, v: View, top: usize, rows: usize, x: usize, width: usize) !void {
    if (top + 2 >= rows) return;
    try pen.rule(top, "├", "┤");
    var end = rows - 1;
    if (end - top > 7 and measure(hints, 1000).width <= width) {
        end -= 2;
        try pen.rule(end, "├", "┤");
        try pen.at(end + 1, x, dim);
        try pen.print(hints, .{});
    }
    const room = end - top - 1;
    // What plays is in the middle, except at the ends.
    const first = @min(v.at -| room / 2, v.order.len -| room);
    const digits = std.fmt.count("{d}", .{v.order.len});
    for (v.order[first..], first.., 0..) |track, place, i| {
        if (i == room) break;
        const now = place == v.at;
        try pen.at(top + 1 + i, x, if (now) accent else dim);
        var buffer: [24]u8 = undefined;
        const number = std.fmt.bufPrint(&buffer, "{d}", .{place + 1}) catch unreachable;
        try pen.repeat(" ", digits - number.len);
        try pen.print("{s}  ", .{number});
        if (!now) try pen.print("\x1b[38;2;{s}m", .{white});
        _ = try pen.text(v.queue[track], width -| (digits + 2));
    }
}

test "keys" {
    var out: [256]Key = undefined;
    try std.testing.expectEqualSlices(Key, &.{ .toggle, .previous, .next, .quit }, parse(" \x1b[A\x1bOBxq", &out));
    try std.testing.expectEqualSlices(Key, &.{.quit}, parse("\x1b", &out));
    // Nothing that is not meant: Ctrl+Right, Delete, Alt+q, and half of something.
    try std.testing.expectEqualSlices(Key, &.{}, parse("\x1b[1;5C\x1b[3~\x1bq\x1b[", &out));
}

test "any size of window" {
    const gpa = std.testing.allocator;
    _ = setlocale(0, "C.UTF-8");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var view: View = .{
        .title = "日本語 title that is rather long",
        .artist = "Artist",
        .album = "Album",
        .status = "playing",
        .playing = true,
        .message = "",
        .position = 3700,
        .duration = 7300,
        .volume = 100,
        .muted = false,
        .shuffled = true,
        .repeat = .all,
        .queue = &.{ "one", "two 日本", "three" },
        .order = &.{ 2, 0, 1 },
        .at = 1,
    };
    for (0..40) |rows| for (0..120) |cols| {
        out.clearRetainingCapacity();
        try render(gpa, &out, view, cols, rows);
    };
    view.duration = null;
    view.message = "cannot play something";
    try render(gpa, &out, view, 31, 9);
}
