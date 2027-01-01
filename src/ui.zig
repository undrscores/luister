//! The terminal: what is on the screen, and which keys are pressed.

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const Cover = @import("cover.zig").Cover;
const Library = @import("library.zig").Library;
const Repeat = @import("playlist.zig").Repeat;
const Search = @import("search.zig").Search;
const Song = @import("library.zig").Song;
const theme = @import("theme.zig");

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
    /// The order of playing, and which of them plays.
    library: *const Library,
    order: []const u32,
    at: usize,
    /// While something is being searched for, the list has only what was found.
    search: ?*const Search = null,
    cover: Cover = .{},

    pub fn rows(self: View) usize {
        return if (self.search) |s| s.hits.items.len else self.order.len;
    }

    /// What is in a row: a place in the order of playing.
    pub fn place(self: View, row: usize) usize {
        return if (self.search) |s| s.hits.items[row] else row;
    }

    /// The row that has to be on the screen.
    pub fn focus(self: View) usize {
        return if (self.search) |s| s.at else self.at;
    }

    pub fn song(self: View, at_place: usize) Song {
        return self.library.song(self.order[at_place]);
    }
};

pub const Key = enum { toggle, back, forward, next, previous, louder, softer, mute, shuffle, repeat, search, quit };

pub const Order = union(enum) {
    key: Key,
    /// In seconds.
    seek: f64,
    volume: i32,
    /// A place in the order of playing.
    song: usize,
    // While searching:
    letter: u21,
    erase,
    up,
    down,
    play,
    cancel,
};

extern fn setlocale(category: c_int, locale: [*:0]const u8) ?[*:0]const u8;
extern fn wcwidth(char: c_int) c_int;

pub const Terminal = struct {
    io: Io,
    gpa: std.mem.Allocator,
    before: posix.termios,
    frame: std.ArrayList(u8) = .empty,
    shown: std.ArrayList(u8) = .empty,
    typed: [256]u8 = undefined,
    typed_len: usize = 0,
    typed_at: usize = 0,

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

    /// Reads what is typed, up to now. False if the terminal is gone.
    pub fn read(self: *Terminal) bool {
        self.typed_at = 0;
        self.typed_len = posix.read(posix.STDIN_FILENO, &self.typed) catch 0;
        if (self.typed_len == 0) return false;
        // Esc, or the begin of an arrow that comes in two pieces?
        if (self.typed_len == 1 and self.typed[0] == 0x1b) {
            var fds = [_]posix.pollfd{.{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 }};
            if ((posix.poll(&fds, 25) catch 0) > 0) self.typed_len += posix.read(posix.STDIN_FILENO, self.typed[1..]) catch 0;
        }
        return true;
    }

    pub fn next(self: *Terminal, searching: bool) ?Order {
        return parse(self.typed[0..self.typed_len], &self.typed_at, searching);
    }
};

/// The first order from `at` on, which then is after it.
fn parse(bytes: []const u8, at: *usize, searching: bool) ?Order {
    while (at.* < bytes.len) {
        const b = bytes[at.*];
        at.* += 1;
        if (b == 0x1b) {
            if (at.* == bytes.len or bytes[at.*] == 0x1b) return if (searching) .cancel else .{ .key = .quit };
            const arrow = escape(bytes, at) orelse continue;
            return switch (arrow) {
                'A' => if (searching) .up else .{ .key = .previous },
                'B' => if (searching) .down else .{ .key = .next },
                'C' => .{ .key = .forward },
                'D' => .{ .key = .back },
                else => continue,
            };
        }
        if (b == 3) return .{ .key = .quit }; // Ctrl+C
        if (!searching) return .{ .key = keyOf(b) orelse continue };
        switch (b) {
            '\r', '\n' => return .play,
            0x7f, 0x08 => return .erase,
            0...0x07, 0x09, 0x0b, 0x0c, 0x0e...0x1a, 0x1c...0x1f => {},
            else => {
                const n = std.unicode.utf8ByteSequenceLength(b) catch continue;
                const begin = at.* - 1;
                if (begin + n > bytes.len) continue;
                at.* = begin + n;
                return .{ .letter = std.unicode.utf8Decode(bytes[begin..][0..n]) catch continue };
            },
        }
    }
    return null;
}

/// After an Esc: the letter of an arrow, or null for anything else.
fn escape(bytes: []const u8, at: *usize) ?u8 {
    const kind = bytes[at.*];
    at.* += 1;
    if (kind != '[' and kind != 'O') return null; // Alt and a key
    const begin = at.*;
    while (at.* < bytes.len and (bytes[at.*] < 0x40 or bytes[at.*] > 0x7e)) at.* += 1;
    if (at.* == bytes.len) return null;
    at.* += 1;
    // With Ctrl, Shift or others there are numbers before the letter.
    return if (at.* - 1 == begin) bytes[begin] else null;
}

fn keyOf(b: u8) ?Key {
    return switch (b) {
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
        '/' => .search,
        'q' => .quit,
        else => null,
    };
}

const Pen = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    cols: usize,

    fn print(self: Pen, comptime format: []const u8, args: anytype) !void {
        try self.out.print(self.gpa, format, args);
    }

    /// Both from 0.
    fn at(self: Pen, row: usize, col: usize, color: u32) !void {
        try self.print("\x1b[{d};{d}H", .{ row + 1, col + 1 });
        try self.paint(.letters, color);
    }

    fn paint(self: Pen, what: enum(u8) { letters = 38, behind = 48 }, color: u32) !void {
        try self.print("\x1b[{d};2;{d};{d};{d}m", .{ @backingInt(what), color >> 16 & 0xff, color >> 8 & 0xff, color & 0xff });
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
        try self.at(row, 0, theme.line);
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

const hints_searching = "enter play  ↓/↑ choose  esc back";
const hints = "space play  h/l seek  j/k track  +/- volume  / search  s shuffle  r repeat  q quit";

fn render(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: View, cols: usize, rows: usize) !void {
    const pen: Pen = .{ .gpa = gpa, .out = out, .cols = cols };
    // The terminal shows it in one go, if it can.
    try pen.print("\x1b[?2026h\x1b[0m", .{});
    try pen.paint(.behind, theme.background);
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
        try pen.at(y, x, theme.text);
        try pen.print("\x1b[1m", .{});
        _ = try pen.text(v.title, width);
        try pen.print("\x1b[22m", .{});
    }
    // Without much room: the bar comes before who it is by.
    const spare = framed and rows >= 9;
    if (framed) {
        try pen.at(y + 1, x, theme.dim);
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
        try pen.at(row, 0, theme.line);
        try pen.print("│", .{});
        try pen.at(row, pen.cols - 1, theme.line);
        try pen.print("│", .{});
    }
    try pen.rule(rows - 1, "└", "┘");
    try pen.at(0, 2, theme.accent);
    try pen.print(" luister ", .{});
    var buffer: [48]u8 = undefined;
    const count = std.fmt.bufPrint(&buffer, " {d}/{d} ", .{ v.at + 1, v.order.len }) catch unreachable;
    if (count.len + 14 < pen.cols) {
        try pen.at(0, pen.cols - 2 - count.len, theme.dim);
        try pen.print("{s}", .{count});
    }
}

fn bar(pen: Pen, v: View, row: usize, x: usize, width: usize) !void {
    var one: [24]u8 = undefined;
    var two: [24]u8 = undefined;
    const now = time(&one, v.position);
    const all = if (v.duration) |d| time(&two, d) else "?:??";
    try pen.at(row, x, theme.text);
    _ = try pen.text(now, width);
    if (width < now.len + all.len + 6) return;
    const long = width - now.len - all.len - 2;
    const part = if (v.duration) |d| std.math.clamp(v.position / d, 0, 1) else 0;
    const done: usize = @round(part * @as(f64, @floatFromInt(long)));
    try pen.at(row, x + now.len + 1, theme.accent);
    try pen.repeat("━", done);
    try pen.paint(.letters, theme.line);
    try pen.repeat("━", long - done);
    try pen.at(row, x + width - all.len, theme.dim);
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
    const parts = [_]struct { []const u8, u32 }{
        .{ "shuffle", if (v.shuffled) theme.accent else theme.dim },
        .{ repeat, if (v.repeat != .off) theme.accent else theme.dim },
        .{ volume, if (v.muted) theme.accent else theme.text },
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
    if (v.search) |search| {
        try pen.at(row, x, theme.accent);
        try pen.print("/", .{});
        const used = 1 + try pen.text(search.text(), right -| 14);
        var count: [32]u8 = undefined;
        const found = std.fmt.bufPrint(&count, "_  {d} found", .{search.hits.items.len}) catch unreachable;
        if (used + found.len <= right) {
            try pen.at(row, x + used, theme.dim);
            try pen.print("{s}", .{found});
        }
        return;
    }
    const wrong = v.message.len > 0;
    try pen.at(row, x, if (wrong or v.playing) theme.accent else theme.dim);
    _ = try pen.text(if (wrong) v.message else v.status, right);
}

fn queue(pen: Pen, v: View, top: usize, rows: usize, x: usize, width: usize) !void {
    if (top + 2 >= rows) return;
    try pen.rule(top, "├", "┤");
    var end = rows - 1;
    if (end - top > 7 and measure(hints, 1000).width <= width) {
        end -= 2;
        try pen.rule(end, "├", "┤");
        try pen.at(end + 1, x, theme.dim);
        try pen.print("{s}", .{if (v.search == null) hints else hints_searching});
    }
    const room = end - top - 1;
    // What matters is in the middle, except at the ends.
    const first = @min(v.focus() -| room / 2, v.rows() -| room);
    const digits = std.fmt.count("{d}", .{v.order.len});
    const left = x + digits + 2;
    // The time at the right, and who it is by before that.
    const all = width -| (digits + 2);
    const roomy = all >= 36;
    const long = if (roomy) (all - 9) * 3 / 5 else all;
    for (first..@min(v.rows(), first + room), top + 1..) |index, row| {
        const place = v.place(index);
        const song = v.song(place);
        const now = place == v.at;
        if (v.search != null and index == v.focus()) {
            try pen.at(row, x, theme.text);
            try pen.paint(.behind, theme.line);
            try pen.repeat(" ", width);
        }
        var buffer: [24]u8 = undefined;
        const number = std.fmt.bufPrint(&buffer, "{d}", .{place + 1}) catch unreachable;
        try pen.at(row, x + digits - number.len, if (now) theme.accent else theme.dim);
        try pen.print("{s}", .{number});
        try pen.at(row, left, if (now) theme.accent else theme.text);
        // (Without an artist there is more room for the name.)
        _ = try pen.text(song.title, if (roomy and song.artist.len == 0) all - 9 else long);
        if (roomy) {
            try pen.at(row, left + long + 2, theme.dim);
            _ = try pen.text(song.artist, all - 9 - long - 2);
            if (song.seconds) |seconds| {
                const length = time(&buffer, seconds);
                try pen.at(row, x + width - length.len, theme.dim);
                try pen.print("{s}", .{length});
            }
        }
        try pen.paint(.behind, theme.background);
    }
}

fn parseAll(bytes: []const u8, searching: bool, out: []Order) []Order {
    var at: usize = 0;
    var n: usize = 0;
    while (parse(bytes, &at, searching)) |order| : (n += 1) out[n] = order;
    return out[0..n];
}

test "keys" {
    var out: [64]Order = undefined;
    const expect = std.testing.expectEqualDeep;
    try expect(@as([]const Order, &.{ .{ .key = .toggle }, .{ .key = .previous }, .{ .key = .next }, .{ .key = .quit } }), @as([]const Order, parseAll(" \x1b[A\x1bOBxq", false, &out)));
    try expect(@as([]const Order, &.{.{ .key = .quit }}), @as([]const Order, parseAll("\x1b", false, &out)));
    // Nothing that is not meant: Ctrl+Right, Delete, Alt+q, and half of something.
    try expect(0, parseAll("\x1b[1;5C\x1b[3~\x1bq\x1b[", false, &out).len);
    try expect(
        @as([]const Order, &.{ .{ .letter = 'q' }, .{ .letter = 'é' }, .erase, .down, .{ .letter = ' ' }, .play, .cancel }),
        @as([]const Order, parseAll("qé\x7f\x1b[B \xff\xc3\x01\r\x1b", true, &out)),
    );
}

/// For tests: songs without files.
pub fn sampleLibrary(arena: std.mem.Allocator, n: usize) !*Library {
    const library = try arena.create(Library);
    library.* = .{ .gpa = arena, .arena = .init(arena), .its = .init(arena), .io = undefined };
    library.names = try arena.alloc(std.meta.Elem(@FieldType(Library, "names")), n);
    library.there = try arena.alloc(bool, n);
    @memset(library.there, false);
    for (library.names, 0..) |*name, i| name.* = .{
        .song = .{ .title = "two 日本", .artist = if (i % 2 == 0) "Somebody" else "", .seconds = if (i % 3 == 0) 4000 else null },
        .words = if (i % 10 == 0) "ten" else "two",
    };
    return library;
}

test "any size of window" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    _ = setlocale(0, "C.UTF-8");
    var out: std.ArrayList(u8) = .empty;
    const library = try sampleLibrary(gpa, 30);
    const order = try gpa.alloc(u32, 30);
    for (order, 0..) |*o, i| o.* = @intCast(29 - i);
    var search: Search = .{ .gpa = gpa };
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
        .library = library,
        .order = order,
        .at = 1,
    };
    for ([_][]const u8{ "", "ten", "nothing" }, 0..) |text, turn| {
        for (text) |char| search.add(char);
        search.look(library, order);
        if (turn > 0) view.search = &search;
        for (0..40) |rows| for (0..120) |cols| {
            out.clearRetainingCapacity();
            try render(gpa, &out, view, cols, rows);
        };
        if (turn == 1) try std.testing.expectEqual(3, view.rows());
        if (turn == 2) try std.testing.expectEqual(0, view.rows());
    }
    view.duration = null;
    view.message = "cannot play something";
    try render(gpa, &out, view, 31, 9);
}
