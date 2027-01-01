//! The songs that were asked for, and what is known of each. That is read while it plays already, by a thread of its own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const playlist = @import("playlist.zig");
const tags = @import("tags.zig");
const fold = @import("search.zig").fold;

pub const Song = struct {
    /// The name of the file, as long as the title is not known.
    title: []const u8,
    artist: []const u8 = "",
    seconds: ?f64 = null,
};

const Fact = struct {
    song: Song,
    /// To search in.
    words: []const u8,
};

/// Must stay where it is: the thread has a pointer to it.
pub const Library = struct {
    gpa: Allocator,
    /// Ours, and that of the thread.
    arena: std.heap.ArenaAllocator,
    its: std.heap.ArenaAllocator,
    io: Io,
    tracks: []const playlist.Track = &.{},
    first: usize = 0,
    one: bool = false,
    paths: []const [:0]const u8 = &.{},
    names: []Fact = &.{},
    facts: []Fact = &.{},
    /// Which of `facts` are there.
    there: []bool = &.{},
    count: u32 = 0,
    stop: bool = false,
    thread: ?std.Thread = null,

    pub fn create(gpa: Allocator, io: Io, paths: []const [:0]const u8) !*Library {
        const self = try gpa.create(Library);
        self.* = .{ .gpa = gpa, .arena = .init(gpa), .its = .init(gpa), .io = io };
        errdefer self.destroy();
        const arena = self.arena.allocator();
        const found = try playlist.find(arena, io, paths);
        self.tracks = found.tracks;
        self.first = found.first;
        self.one = found.one;
        self.paths = found.paths;
        self.names = try arena.alloc(Fact, self.tracks.len);
        self.facts = try arena.alloc(Fact, self.tracks.len);
        self.there = try arena.alloc(bool, self.tracks.len);
        @memset(self.there, false);
        for (self.names, self.tracks) |*name, track| {
            const title = try tags.clean(arena, track.name());
            name.* = .{ .song = .{ .title = title }, .words = fold(try arena.alloc(u8, title.len * 2), title) };
        }
        return self;
    }

    pub fn destroy(self: *Library) void {
        @atomicStore(bool, &self.stop, true, .monotonic);
        if (self.thread) |t| t.join();
        self.its.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    /// Begins to read. `wake` is an eventfd that is written to when more is known.
    pub fn learn(self: *Library, wake: std.posix.fd_t) void {
        self.thread = std.Thread.spawn(.{}, work, .{ self, wake }) catch null;
    }

    fn work(self: *Library, wake: std.posix.fd_t) void {
        var memory: std.heap.ArenaAllocator = .init(self.gpa);
        defer memory.deinit();
        var told = Io.Timestamp.now(self.io, .awake).toMilliseconds();
        // From the one that plays first: what is on the screen.
        for (0..self.tracks.len) |i| {
            if (@atomicLoad(bool, &self.stop, .monotonic)) return;
            const track = (self.first -| 20 + i) % self.tracks.len;
            _ = memory.reset(.retain_capacity);
            self.facts[track] = self.fact(memory.allocator(), track) catch continue;
            @atomicStore(bool, &self.there[track], true, .release);
            const now = Io.Timestamp.now(self.io, .awake).toMilliseconds();
            if (now - told < 150 and i + 1 < self.tracks.len) continue;
            told = now;
            @atomicStore(u32, &self.count, @intCast(i + 1), .release);
            const one: u64 = 1;
            _ = std.os.linux.write(wake, @ptrCast(&one), 8);
        }
    }

    fn fact(self: *Library, memory: Allocator, track: usize) !Fact {
        const its = self.its.allocator();
        const read = tags.read(memory, self.tracks[track].path, false);
        const name = self.names[track];
        const all = try std.mem.concat(memory, u8, &.{ read.title, " ", read.artist, " ", read.album, " " });
        const folded = fold(try memory.alloc(u8, all.len * 2), all);
        return .{
            .song = .{
                .title = if (read.title.len > 0) try its.dupe(u8, read.title) else name.song.title,
                .artist = try its.dupe(u8, read.artist),
                .seconds = read.seconds,
            },
            .words = try std.mem.concat(its, u8, &.{ folded, name.words }),
        };
    }

    fn get(self: *const Library, track: usize) Fact {
        return if (@atomicLoad(bool, &self.there[track], .acquire)) self.facts[track] else self.names[track];
    }

    pub fn song(self: *const Library, track: usize) Song {
        return self.get(track).song;
    }

    pub fn words(self: *const Library, track: usize) []const u8 {
        return self.get(track).words;
    }

    /// Goes up as more is known.
    pub fn known(self: *const Library) u32 {
        return @atomicLoad(u32, &self.count, .acquire);
    }
};
