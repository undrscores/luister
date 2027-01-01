//! Finding songs while you type.

const std = @import("std");
const Library = @import("library.zig").Library;

pub const Search = struct {
    gpa: std.mem.Allocator,
    bytes: [96]u8 = undefined,
    len: usize = 0,
    /// Places in the order of playing.
    hits: std.ArrayList(u32) = .empty,
    /// The one that Enter plays.
    at: usize = 0,
    /// How much of the library was known, and its order, when it looked.
    known: u32 = 0,

    pub fn deinit(self: *Search) void {
        self.hits.deinit(self.gpa);
    }

    pub fn text(self: *const Search) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn add(self: *Search, char: u21) void {
        if (char < 0x20 or (char >= 0x7f and char < 0xa0)) return;
        var buffer: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(char, &buffer) catch return;
        if (self.len + n > self.bytes.len) return;
        @memcpy(self.bytes[self.len..][0..n], buffer[0..n]);
        self.len += n;
        self.at = 0;
    }

    /// False if there was nothing any more.
    pub fn erase(self: *Search) bool {
        if (self.len == 0) return false;
        self.len -= 1;
        while (self.len > 0 and self.bytes[self.len] & 0xc0 == 0x80) self.len -= 1;
        self.at = 0;
        return true;
    }

    pub fn move(self: *Search, down: bool) void {
        if (down) self.at = @min(self.at + 1, self.hits.items.len -| 1) else self.at -|= 1;
    }

    /// The songs that have all the words, in their title, artist, album or name.
    pub fn look(self: *Search, library: *const Library, order: []const u32) void {
        self.known = library.known();
        self.hits.clearRetainingCapacity();
        var buffer: [self.bytes.len * 2]u8 = undefined;
        const wanted = fold(&buffer, self.text());
        for (order, 0..) |track, place| {
            const in = library.words(track);
            var words = std.mem.tokenizeScalar(u8, wanted, ' ');
            const all = while (words.next()) |word| {
                if (std.mem.find(u8, in, word) == null) break false;
            } else true;
            if (all) self.hits.append(self.gpa, @intCast(place)) catch return;
        }
        self.at = @min(self.at, self.hits.items.len -| 1);
    }
};

/// In lower case and without accents: what one types for it. `out` has to be twice as long as `s`.
pub fn fold(out: []u8, s: []const u8) []u8 {
    // From À to ž. (A space: it stays what it is.)
    const plain = "aaaaaa ceeeeiiii nooooo ouuuuy  aaaaaa ceeeeiiii nooooo ouuuuy y" ++
        "aaaaaaccccccccddddeeeeeeeeeegggggggghhhhiiiiiiiiii  jjkk llllllllllnnnnnn   oooooo  rrrrrrssssssssttttttuuuuuuuuuuuuwwyyyzzzzzz ";
    comptime std.debug.assert(plain.len == 0x180 - 0xc0);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = @min(std.unicode.utf8ByteSequenceLength(s[i]) catch 1, s.len - i);
        const char = std.unicode.utf8Decode(s[i..][0..len]) catch 0xfffd;
        const to: u8 = if (char < 0x80) std.ascii.toLower(@intCast(char)) else if (char >= 0xc0 and char < 0x180) plain[char - 0xc0] else ' ';
        if (char >= 0x80 and to == ' ') {
            // Greek and Cyrillic have capitals too.
            const small: u21 = switch (char) {
                0x391...0x3a9, 0x410...0x42f => char + 0x20,
                0x400...0x40f => char + 0x50,
                0xc6 => 0xe6,
                0xde => 0xfe,
                0x152 => 0x153,
                else => char,
            };
            n += std.unicode.utf8Encode(small, out[n..]) catch 0;
        } else {
            out[n] = to;
            n += 1;
        }
        i += len;
    }
    return out[0..n];
}

test "fold" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("beyonce sigur ros 日本 æ", fold(&out, "Beyoncé SIGUR Rós 日本 Æ"));
    try std.testing.expectEqualStrings("zazolc gesla jazn", fold(&out, "Zażółć gęślą jaźń"));
    try std.testing.expectEqualStrings("мир", fold(&out, "МИР"));
    try std.testing.expectEqualStrings("dvorak naive", fold(&out, "Dvořák naïve"));
}

test "typing" {
    var search: Search = .{ .gpa = std.testing.allocator };
    defer search.deinit();
    for ("aé") |_| search.add('é');
    search.add(0x1b);
    try std.testing.expectEqualStrings("ééé", search.text());
    _ = search.erase();
    try std.testing.expectEqualStrings("éé", search.text());
    for (0..200) |_| search.add('日');
    while (search.erase()) {}
    try std.testing.expectEqual(0, search.len);
}
