//! What is played, and in which order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Repeat = enum { off, all, one };

pub const Track = struct {
    /// Absolute.
    path: [:0]const u8,
    /// How much of the path is the same for all: the list leaves it out.
    root: usize,

    /// For the list: without the folder and the extension.
    pub fn name(self: Track) []const u8 {
        const rest = self.path[self.root..];
        return rest[0 .. rest.len - std.fs.path.extension(rest).len];
    }

    pub fn stem(self: Track) []const u8 {
        return std.fs.path.stem(self.path);
    }
};

pub const Playlist = struct {
    tracks: []const Track,
    /// Places in `tracks`, in the order of playing.
    order: []u32,
    /// The one that plays: a place in `order`.
    at: usize = 0,
    shuffled: bool = false,
    repeat: Repeat = .off,
    random: std.Random.DefaultPrng,

    pub fn init(arena: Allocator, tracks: []const Track, first: usize, seed: u64) !Playlist {
        const order = try arena.alloc(u32, tracks.len);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        return .{ .tracks = tracks, .order = order, .at = first, .random = .init(seed) };
    }

    pub fn current(self: *const Playlist) Track {
        return self.tracks[self.order[self.at]];
    }

    pub fn hasNext(self: *const Playlist) bool {
        return self.at + 1 < self.order.len or self.repeat == .all;
    }

    pub fn hasPrevious(self: *const Playlist) bool {
        return self.at > 0 or self.repeat == .all;
    }

    /// The track that comes after this one, if that is known already.
    pub fn upcoming(self: *const Playlist) ?u32 {
        if (self.repeat == .one) return self.order[self.at];
        if (self.at + 1 < self.order.len) return self.order[self.at + 1];
        if (self.repeat != .all or (self.shuffled and self.order.len > 1)) return null;
        return self.order[0];
    }

    pub fn goTo(self: *Playlist, track: u32) void {
        self.at = std.mem.findScalar(u32, self.order, track) orelse self.at;
    }

    /// Goes to the next one; false if there is none.
    pub fn next(self: *Playlist) bool {
        if (!self.hasNext()) return false;
        if (self.at + 1 < self.order.len) {
            self.at += 1;
            return true;
        }
        if (self.shuffled and self.order.len > 1) {
            // Another order for the next round, that does not begin with what was just heard.
            const last = self.order[self.at];
            self.random.random().shuffle(u32, self.order);
            if (self.order[0] == last) std.mem.swap(u32, &self.order[0], &self.order[self.order.len - 1]);
        }
        self.at = 0;
        return true;
    }

    /// Goes to the one before; false if there is none.
    pub fn previous(self: *Playlist) bool {
        if (!self.hasPrevious()) return false;
        self.at = if (self.at > 0) self.at - 1 else self.order.len - 1;
        return true;
    }

    /// What plays goes on. With shuffle all others come after it; without, it is at its own place again.
    pub fn setShuffled(self: *Playlist, on: bool) void {
        if (self.shuffled == on) return;
        self.shuffled = on;
        const now = self.order[self.at];
        if (on) {
            std.mem.swap(u32, &self.order[0], &self.order[self.at]);
            self.random.random().shuffle(u32, self.order[1..]);
            self.at = 0;
        } else {
            for (self.order, 0..) |*o, i| o.* = @intCast(i);
            self.at = now;
        }
    }
};

pub const Found = struct {
    tracks: []const Track,
    first: usize,
    /// One file was asked for: that comes first, also with shuffle.
    one: bool,
    /// What was asked for, absolute.
    paths: []const [:0]const u8,
};

/// One file: it and the others in its folder. One folder: all in it, and in the folders in that. More than one of them:
/// those.
pub fn find(arena: Allocator, io: Io, args: []const [:0]const u8) !Found {
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    var tracks: std.ArrayList(Track) = .empty;
    var first: usize = 0;
    var one = false;
    const paths = try arena.alloc([:0]const u8, args.len);
    for (args, paths) |arg, *path_out| {
        const path = try std.fs.path.resolve(arena, &.{ cwd, arg });
        path_out.* = try arena.dupeSentinel(u8, path, 0);
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        if (stat.kind == .directory) {
            try scan(arena, io, path, true, &tracks);
        } else if (args.len > 1) {
            try add(arena, &tracks, path, folder(path));
        } else {
            one = true;
            scan(arena, io, std.fs.path.dirname(path) orelse "/", false, &tracks) catch |e| switch (e) {
                error.OutOfMemory => return e,
                // The file itself can be played all the same.
                else => tracks.clearRetainingCapacity(),
            };
            first = for (tracks.items, 0..) |t, i| {
                if (std.mem.eql(u8, t.path, path)) break i;
            } else place: {
                // With an unknown extension, or hidden.
                try tracks.insert(arena, 0, .{ .path = try arena.dupeSentinel(u8, path, 0), .root = folder(path) });
                break :place 0;
            };
        }
    }
    return .{ .tracks = tracks.items, .first = first, .one = one, .paths = paths };
}

/// How long the part of the path before the name is.
fn folder(path: []const u8) usize {
    return path.len - std.fs.path.basename(path).len;
}

fn add(arena: Allocator, tracks: *std.ArrayList(Track), path: []const u8, root: usize) !void {
    try tracks.append(arena, .{ .path = try arena.dupeSentinel(u8, path, 0), .root = root });
}

fn scan(arena: Allocator, io: Io, path: []const u8, deep: bool, tracks: *std.ArrayList(Track)) !void {
    const begin = tracks.items.len;
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    const root = if (std.mem.endsWith(u8, path, "/")) path.len else path.len + 1;
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    while (true) {
        // A folder that cannot be read is left out.
        const entry = (walker.next(io) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => continue,
        }) orelse break;
        if (entry.basename[0] == '.') continue;
        if (entry.kind == .directory) {
            if (deep) walker.enter(io, entry) catch |e| if (e == error.OutOfMemory) return e;
        } else if (isAudio(entry.basename)) {
            try add(arena, tracks, try std.fs.path.join(arena, &.{ path, entry.path }), root);
        }
    }
    std.mem.sort(Track, tracks.items[begin..], {}, struct {
        fn less(_: void, a: Track, b: Track) bool {
            return natural(a.path, b.path) == .lt;
        }
    }.less);
}

/// The folder for music, as xdg-user-dirs has it, or else ~/Music.
pub fn musicFolder(arena: Allocator, io: Io, env: *const std.process.Environ.Map) ![:0]const u8 {
    const home = env.get("HOME") orelse "/";
    const config = env.get("XDG_CONFIG_HOME") orelse try std.fs.path.join(arena, &.{ home, ".config" });
    const path = try std.fs.path.join(arena, &.{ config, "user-dirs.dirs" });
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 16)) catch "";
    const named = musicIn(text) orelse "$HOME/Music";
    const rest = if (std.mem.startsWith(u8, named, "$HOME")) named[5..] else return arena.dupeSentinel(u8, named, 0);
    return std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ home, rest }, 0);
}

fn musicIn(text: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const start = "XDG_MUSIC_DIR=\"";
        if (!std.mem.startsWith(u8, line, start)) continue;
        const end = std.mem.lastIndexOfScalar(u8, line, '"').?;
        return if (end > start.len) line[start.len..end] else null;
    }
    return null;
}

test "folder for music" {
    try std.testing.expectEqualStrings("$HOME/Muziek", musicIn("# x\nXDG_MUSIC_DIR=\"$HOME/Muziek\"\n").?);
    try std.testing.expectEqual(null, musicIn("XDG_MUSIC_DIR=\"\nXDG_VIDEOS_DIR=\"$HOME/Videos\""));
}

pub fn isAudio(name: []const u8) bool {
    const extension = std.fs.path.extension(name);
    for ([_][]const u8{ ".flac", ".mp3", ".wav", ".ogg", ".oga", ".opus", ".m4a", ".m4b" }) |e| {
        if (std.ascii.eqlIgnoreCase(extension, e)) return true;
    }
    return false;
}

/// As people sort: 2 comes before 10, and capitals do not matter.
fn natural(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            const x = number(a, &i);
            const y = number(b, &j);
            const order = std.math.order(x.len, y.len);
            if (order != .eq) return order;
            const digits = std.mem.order(u8, x, y);
            if (digits != .eq) return digits;
            continue;
        }
        const order = std.math.order(rank(a[i]), rank(b[j]));
        if (order != .eq) return order;
        i += 1;
        j += 1;
    }
    const order = std.math.order(a.len - i, b.len - j);
    // (Never equal when they are not the same: "a" and "A", "1" and "01".)
    return if (order != .eq) order else std.mem.order(u8, a, b);
}

/// What is in a folder stays together.
fn rank(char: u8) u8 {
    return if (char == '/') 0 else std.ascii.toLower(char);
}

/// The digits at `i`, without zeros before them; `i` goes past them.
fn number(s: []const u8, i: *usize) []const u8 {
    while (i.* < s.len and s[i.*] == '0') i.* += 1;
    const begin = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    return s[begin..i.*];
}

test "the order of names" {
    const t = std.testing;
    try t.expectEqual(.lt, natural("2 b", "10 a"));
    try t.expectEqual(.lt, natural("a", "B"));
    try t.expectEqual(.lt, natural("x/1", "x y/1"));
    try t.expectEqual(.lt, natural("track", "track 2"));
    try t.expectEqual(.gt, natural("09", "8"));
    try t.expectEqual(.eq, natural("same", "same"));
    try t.expect(natural("01", "1") != .eq);
}

fn testList(arena: Allocator, n: usize, first: usize) !Playlist {
    const tracks = try arena.alloc(Track, n);
    for (tracks) |*track| track.* = .{ .path = "/x.mp3", .root = 1 };
    return .init(arena, tracks, first, 1);
}

test "the ends of the list, and repeat" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var list = try testList(arena.allocator(), 3, 1);
    try t.expect(list.next());
    try t.expect(!list.next());
    try t.expectEqual(2, list.at);
    list.repeat = .all;
    try t.expect(list.next());
    try t.expectEqual(0, list.at);
    try t.expect(list.previous());
    try t.expectEqual(2, list.at);
    list.repeat = .off;
    try t.expect(list.previous() and list.previous() and !list.previous());
}

test "shuffle plays everything once, and goes back" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var list = try testList(arena.allocator(), 20, 7);
    list.setShuffled(true);
    try t.expectEqual(7, list.order[list.at]);
    for (0..3) |_| {
        var seen: [20]bool = @splat(false);
        for (0..20) |i| {
            try t.expect(!seen[list.order[list.at]]);
            seen[list.order[list.at]] = true;
            if (i < 19) try t.expect(list.next());
        }
        const last = list.order[list.at];
        try t.expect(!list.next());
        list.repeat = .all;
        try t.expect(list.next());
        try t.expect(list.order[list.at] != last);
        list.repeat = .off;
    }
    const now = list.order[list.at];
    list.setShuffled(false);
    try t.expectEqual(now, list.at);
    try t.expectEqual(now, list.order[list.at]);
}

test "what comes next is what is said" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var list = try testList(arena.allocator(), 3, 0);
    for ([_]bool{ false, true }) |shuffled| {
        list.setShuffled(shuffled);
        for ([_]Repeat{ .off, .all }) |repeat| {
            list.repeat = repeat;
            for (0..7) |_| {
                const said = list.upcoming();
                if (!list.next()) try std.testing.expectEqual(null, said) else if (said) |track| {
                    try std.testing.expectEqual(track, list.order[list.at]);
                }
            }
        }
    }
    list.goTo(2);
    list.repeat = .one;
    try std.testing.expectEqual(2, list.upcoming());
}
