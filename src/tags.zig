//! Who and what, as it is written in a file, through FFmpeg.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;

pub const Tags = struct {
    title: []const u8 = "",
    artist: []const u8 = "",
    album: []const u8 = "",
    seconds: ?f64 = null,
    gain: Gain = .{},
    /// A .jpg or .png, as it is in the file.
    picture: []const u8 = "",
};

/// How loud it is, by ReplayGain: programs write that in files, so that all sound as loud.
pub const Gain = struct {
    /// In decibels, and the loudest there is in it.
    track: ?f32 = null,
    track_peak: ?f32 = null,
    album: ?f32 = null,
    album_peak: ?f32 = null,

    /// What to multiply the sound with. An album keeps its softer and louder songs, unless they are `mixed` with others.
    pub fn factor(self: Gain, mixed: bool) f32 {
        const whole = (!mixed and self.album != null) or self.track == null;
        const db = (if (whole) self.album else self.track) orelse return 1;
        const peak = (if (whole) self.album_peak else self.track_peak) orelse 1;
        const by = std.math.pow(f32, 10, std.math.clamp(db, -40, 40) / 20);
        // Not so loud that it distorts.
        return if (by > 1) @min(by, @max(1 / @max(peak, 0.01), 1)) else by;
    }
};

/// What cannot be read is empty. The text is safe to show.
pub fn read(arena: Allocator, path: [:0]const u8, picture: bool) Tags {
    var facts: c.luister_facts = undefined;
    if (c.luister_read(path, @intFromBool(picture), &facts) == 0) return .{};
    defer c.luister_free(&facts);
    return .{
        .title = text(arena, facts.title) catch "",
        .artist = text(arena, facts.artist) catch "",
        .album = text(arena, facts.album) catch "",
        .seconds = if (facts.seconds > 0) facts.seconds else null,
        .gain = .{
            // (Opus has its own, in 1/256 of a decibel, for a level that is 5 lower.)
            .track = number(facts.track_gain) orelse opus(facts.r128_track),
            .track_peak = number(facts.track_peak),
            .album = number(facts.album_gain) orelse opus(facts.r128_album),
            .album_peak = number(facts.album_peak),
        },
        .picture = if (facts.picture) |p| arena.dupe(u8, p[0..facts.picture_len]) catch "" else "",
    };
}

fn text(arena: Allocator, from: ?[*:0]const u8) ![]const u8 {
    const bytes = std.mem.span(from orelse return "");
    if (std.unicode.utf8ValidateSlice(bytes)) return clean(arena, bytes);
    // Old files: Latin-1.
    var out: std.ArrayList(u8) = .empty;
    for (bytes) |b| try put(arena, &out, b);
    return clean(arena, out.items);
}

/// The number at the begin: of "-7.03 dB", for example.
fn number(from: ?[*:0]const u8) ?f32 {
    const s = std.mem.trim(u8, std.mem.span(from orelse return null), " ");
    const end = std.mem.findNone(u8, s, "+-.0123456789") orelse s.len;
    const n = std.fmt.parseFloat(f32, s[0..end]) catch return null;
    return if (std.math.isFinite(n)) n else null;
}

fn opus(from: ?[*:0]const u8) ?f32 {
    return (number(from) orelse return null) / 256 + 5;
}

fn put(arena: Allocator, out: *std.ArrayList(u8), char: u21) !void {
    var buffer: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(char, &buffer) catch return;
    try out.appendSlice(arena, buffer[0..n]);
}

/// Valid UTF-8 in one line, whatever it was. Names of files and tags could hold orders for the terminal.
pub fn clean(arena: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        const good: ?u21 = if (n > 0 and i + n <= bytes.len) std.unicode.utf8Decode(bytes[i..][0..n]) catch null else null;
        const char = good orelse 0xfffd;
        i += if (good == null) 1 else n;
        try put(arena, &out, if (char < 0x20 or (char >= 0x7f and char < 0xa0)) ' ' else char);
    }
    return std.mem.trim(u8, out.items, " ");
}

test "clean" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a [31mb", try clean(a, "a\x1b[31mb\n"));
    try std.testing.expectEqualStrings("é\u{fffd}x", try clean(a, "é\xffx"));
    try std.testing.expectEqualStrings("\u{fffd}", try clean(a, "\xc3"));
}

test "loudness" {
    const near = std.testing.expectApproxEqAbs;
    try near(-7.03, number("-7.03 dB").?, 0.001);
    try std.testing.expectEqual(null, number("loud"));
    try near(5, opus("0").?, 0.001);
    const gain: Gain = .{ .track = -6.0206, .album = 6.0206, .album_peak = 0.8 };
    try near(0.5, gain.factor(true), 0.001);
    try near(1.25, gain.factor(false), 0.001);
    try near(1, (Gain{ .track = 6 }).factor(false), 0.001);
    try near(1, (Gain{}).factor(true), 0.001);
}
