//! Who and what, as it is written in a file: ID3 in .mp3, Vorbis comments in .flac and .ogg. miniaudio does not tell.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Tags = struct {
    title: []const u8 = "",
    artist: []const u8 = "",
    album: []const u8 = "",
};

/// Pictures are in there too, but more than this is not normal.
const most = 32 << 20;

/// What cannot be read is empty. The text is safe to show.
pub fn read(arena: Allocator, io: Io, path: []const u8) Tags {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return .{};
    defer file.close(io);
    const source: Source = .{ .arena = arena, .io = io, .file = file };
    var tags = source.tags() catch return .{};
    tags.title = clean(arena, tags.title) catch "";
    tags.artist = clean(arena, tags.artist) catch "";
    tags.album = clean(arena, tags.album) catch "";
    return tags;
}

const Source = struct {
    arena: Allocator,
    io: Io,
    file: Io.File,

    /// Less, if the file ends before that.
    fn get(self: Source, at: u64, len: usize) ![]u8 {
        const size = try self.file.length(self.io);
        const buffer = try self.arena.alloc(u8, @min(len, most, size -| at));
        return buffer[0..try self.file.readPositionalAll(self.io, buffer, at)];
    }

    fn tags(self: Source) !Tags {
        var at: u64 = 0;
        var found: Tags = .{};
        const head = try self.get(0, 10);
        if (head.len == 10 and std.mem.eql(u8, head[0..3], "ID3")) {
            const size = syncsafe(head[6..10]);
            found = try id3(self.arena, head[3], head[5], try self.get(10, size));
            at = 10 + @as(u64, size);
        }
        const kind = try self.get(at, 4);
        if (std.mem.eql(u8, kind, "fLaC")) return self.flac(at + 4);
        if (std.mem.eql(u8, kind, "OggS")) return self.ogg(at);
        if (found.title.len == 0) {
            const size = try self.file.length(self.io);
            const end = try self.get(size -| 128, 128);
            if (end.len == 128 and std.mem.eql(u8, end[0..3], "TAG")) return .{
                .title = try latin1(self.arena, end[3..33]),
                .artist = try latin1(self.arena, end[33..63]),
                .album = try latin1(self.arena, end[63..93]),
            };
        }
        return found;
    }

    fn flac(self: Source, begin: u64) !Tags {
        var at = begin;
        while (true) {
            const head = try self.get(at, 4);
            if (head.len < 4) return .{};
            const size = std.mem.readInt(u24, head[1..4], .big);
            if (head[0] & 0x7f == 4) return comments(try self.get(at + 4, size));
            if (head[0] & 0x80 != 0) return .{};
            at += 4 + @as(u64, size);
        }
    }

    /// The comments are the second packet, in pieces of at most 255 bytes on pages.
    fn ogg(self: Source, begin: u64) !Tags {
        var at = begin;
        var packet: std.ArrayList(u8) = .empty;
        var number: usize = 0;
        while (packet.items.len < most) {
            const head = try self.get(at, 27);
            if (head.len < 27 or !std.mem.eql(u8, head[0..4], "OggS")) return .{};
            const sizes = try self.get(at + 27, head[26]);
            var total: usize = 0;
            for (sizes) |s| total += s;
            const body = try self.get(at + 27 + sizes.len, total);
            if (body.len < total) return .{};
            at += 27 + sizes.len + total;
            var i: usize = 0;
            for (sizes) |s| {
                if (number == 1) try packet.appendSlice(self.arena, body[i..][0..s]);
                i += s;
                if (s == 255) continue;
                if (number == 1) {
                    const p = packet.items;
                    return if (std.mem.startsWith(u8, p, "\x03vorbis")) comments(p[7..]) else .{};
                }
                number += 1;
            }
        }
        return .{};
    }
};

/// Lines like ARTIST=Somebody, each after its length.
fn comments(block: []const u8) Tags {
    var tags: Tags = .{};
    var rest = block;
    _ = piece(&rest) orelse return tags; // the program that wrote it
    if (rest.len < 4) return tags;
    var count = std.mem.readInt(u32, rest[0..4], .little);
    rest = rest[4..];
    while (count > 0) : (count -= 1) {
        const line = piece(&rest) orelse break;
        const is = std.mem.findScalar(u8, line, '=') orelse continue;
        const to = if (std.ascii.eqlIgnoreCase(line[0..is], "title"))
            &tags.title
        else if (std.ascii.eqlIgnoreCase(line[0..is], "artist"))
            &tags.artist
        else if (std.ascii.eqlIgnoreCase(line[0..is], "album"))
            &tags.album
        else
            continue;
        if (to.len == 0) to.* = line[is + 1 ..];
    }
    return tags;
}

fn piece(rest: *[]const u8) ?[]const u8 {
    if (rest.len < 4) return null;
    const size = std.mem.readInt(u32, rest.*[0..4], .little);
    if (size > rest.len - 4) return null;
    defer rest.* = rest.*[4 + size ..];
    return rest.*[4..][0..size];
}

fn id3(arena: Allocator, version: u8, flags: u8, whole: []u8) !Tags {
    var tags: Tags = .{};
    if (version < 2 or version > 4) return tags;
    var rest: []const u8 = if (flags & 0x80 != 0 and version < 4) synced(whole) else whole;
    if (flags & 0x40 != 0 and version > 2 and rest.len >= 4) {
        const size = if (version == 4) syncsafe(rest[0..4]) else @as(u64, std.mem.readInt(u32, rest[0..4], .big)) + 4;
        rest = rest[@intCast(@min(size, rest.len))..];
    }
    const head: usize = if (version == 2) 6 else 10;
    while (rest.len > head and rest[0] != 0) {
        const size: usize = switch (version) {
            2 => std.mem.readInt(u24, rest[3..6], .big),
            3 => std.mem.readInt(u32, rest[4..8], .big),
            else => syncsafe(rest[4..8]),
        };
        if (size > rest.len - head) break;
        const name = rest[0..if (version == 2) 3 else 4];
        var body = rest[head..][0..size];
        const marks = if (version == 4) rest[9] else 0;
        rest = rest[head + size ..];
        const to = if (std.mem.eql(u8, name, "TIT2") or std.mem.eql(u8, name, "TT2"))
            &tags.title
        else if (std.mem.eql(u8, name, "TPE1") or std.mem.eql(u8, name, "TP1"))
            &tags.artist
        else if (std.mem.eql(u8, name, "TALB") or std.mem.eql(u8, name, "TAL"))
            &tags.album
        else
            continue;
        if (marks & 0x0c != 0) continue; // compressed or encrypted
        if (marks & 0x02 != 0) body = synced(try arena.dupe(u8, body));
        if (marks & 0x01 != 0) body = body[@min(4, body.len)..];
        to.* = try text(arena, body);
    }
    return tags;
}

/// The first byte says how the rest is written.
fn text(arena: Allocator, body: []const u8) ![]const u8 {
    if (body.len == 0) return "";
    const rest = body[1..];
    return switch (body[0]) {
        0 => latin1(arena, rest),
        1, 2 => utf16(arena, rest),
        else => rest[0 .. std.mem.findScalar(u8, rest, 0) orelse rest.len],
    };
}

fn latin1(arena: Allocator, bytes: []const u8) ![]const u8 {
    const all = bytes[0 .. std.mem.findScalar(u8, bytes, 0) orelse bytes.len];
    // Not by the book, but common.
    if (std.unicode.utf8ValidateSlice(all)) return all;
    var out: std.ArrayList(u8) = .empty;
    for (all) |b| try put(arena, &out, b);
    return out.items;
}

fn utf16(arena: Allocator, bytes: []const u8) ![]const u8 {
    var order: std.lang.Endian = .big;
    var at: usize = 0;
    if (bytes.len >= 2 and bytes[0] == 0xff and bytes[1] == 0xfe) {
        order = .little;
        at = 2;
    } else if (bytes.len >= 2 and bytes[0] == 0xfe and bytes[1] == 0xff) at = 2;
    var out: std.ArrayList(u8) = .empty;
    while (at + 2 <= bytes.len) {
        const unit = std.mem.readInt(u16, bytes[at..][0..2], order);
        at += 2;
        if (unit == 0) break;
        if (unit & 0xf800 != 0xd800) {
            try put(arena, &out, unit);
            continue;
        }
        const low = if (at + 2 <= bytes.len) std.mem.readInt(u16, bytes[at..][0..2], order) else 0;
        if (unit & 0xfc00 == 0xd800 and low & 0xfc00 == 0xdc00) {
            at += 2;
            try put(arena, &out, 0x10000 + (@as(u21, unit & 0x3ff) << 10) + (low & 0x3ff));
        } else try put(arena, &out, 0xfffd);
    }
    return out.items;
}

fn put(arena: Allocator, out: *std.ArrayList(u8), char: u21) !void {
    var buffer: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(char, &buffer) catch return;
    try out.appendSlice(arena, buffer[0..n]);
}

/// 7 bits in every byte.
fn syncsafe(b: *const [4]u8) u32 {
    return @as(u32, b[0] & 0x7f) << 21 | @as(u32, b[1] & 0x7f) << 14 | @as(u32, b[2] & 0x7f) << 7 | (b[3] & 0x7f);
}

/// Takes out the zeros that were put after every 0xff.
fn synced(bytes: []u8) []u8 {
    var n: usize = 0;
    for (bytes, 0..) |b, i| {
        if (b == 0 and i > 0 and bytes[i - 1] == 0xff) {
            // (What is at i - 1 may be overwritten, but only with what was there: n <= i.)
            if (n > 0 and bytes[n - 1] == 0xff) continue;
        }
        bytes[n] = b;
        n += 1;
    }
    return bytes[0..n];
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

test "ID3 with UTF-16, and damaged" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var frames = ("TIT2\x00\x00\x00\x07\x00\x00\x01\xff\xfeA\x00\xe9\x00" ++ "TPE1\x00\x00\x00\x03\x00\x00\x00\xe9x").*;
    const tags = try id3(a, 3, 0, &frames);
    try std.testing.expectEqualStrings("Aé", tags.title);
    try std.testing.expectEqualStrings("éx", tags.artist);
    // Anything may be in a file: no crash.
    var random: std.Random.DefaultPrng = .init(1);
    for (0..20000) |_| {
        var bad = frames;
        for (0..3) |_| bad[random.random().uintLessThan(usize, bad.len)] = random.random().int(u8);
        const len = random.random().uintAtMost(usize, bad.len);
        _ = try id3(a, 2 + random.random().uintAtMost(u8, 2), random.random().int(u8), bad[0..len]);
        _ = comments(bad[0..len]);
    }
}
