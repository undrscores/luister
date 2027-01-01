//! The state: what plays, and what every order does to it. The keys and D-Bus both give their orders here.

const std = @import("std");
const Io = std.Io;
const Audio = @import("audio.zig").Audio;
const playlist = @import("playlist.zig");
const tags = @import("tags.zig");

/// How far a key goes, in seconds.
const step = 5;

pub const Status = enum { playing, paused, stopped };

pub const Player = struct {
    io: Io,
    audio: *Audio,
    list: playlist.Playlist,
    status: Status = .stopped,
    /// From 0 to 100.
    volume: u8 = 100,
    muted: bool = false,
    /// Of the file that is loaded.
    about: tags.Tags = .{},
    memory: std.heap.ArenaAllocator,
    message: []const u8 = "",
    message_memory: [256]u8 = undefined,
    /// Different for every file that was loaded.
    serial: u32 = 0,
    /// Goes up when it plays from somewhere else than one would expect.
    seeks: u32 = 0,
    loaded: bool = false,
    /// There is no device; it goes on here when there is one again.
    place: ?f64 = null,
    /// The list is at its end: next comes its begin.
    finished: bool = false,
    /// When the last sound was heard and the device can stop.
    stop_at: ?i64 = null,

    pub fn deinit(self: *Player) void {
        self.memory.deinit();
    }

    /// Plays what the list is at, or if that cannot be, the first after it that can (or before it).
    pub fn start(self: *Player, onward: bool, status: Status, drain: bool) void {
        self.finished = false;
        self.stop_at = null;
        self.message = "";
        self.place = null;
        var tries = self.list.tracks.len;
        while (tries > 0) : (tries -= 1) {
            if (self.load(drain)) {
                if (self.place != null) return;
                self.status = status;
                if (status == .playing) self.sound() else self.audio.pause();
                return;
            }
            if (!(if (onward) self.list.next() else self.list.previous())) break;
        }
        self.audio.pause();
        self.status = .stopped;
        self.finished = true;
    }

    fn load(self: *Player, drain: bool) bool {
        const track = self.list.current();
        self.serial +%= 1;
        _ = self.memory.reset(.retain_capacity);
        const arena = self.memory.allocator();
        self.about = tags.read(arena, self.io, track.path);
        if (self.about.title.len == 0) self.about.title = tags.clean(arena, track.stem()) catch "";
        self.loaded = true;
        self.audio.load(self.io, track.path, drain) catch |e| switch (e) {
            error.NoDevice => self.silent(0), // No reason to skip it.
            error.NotFound => {
                self.loaded = false;
                self.say("it is gone: {s}", .{self.about.title});
            },
            error.NotAudio => {
                self.loaded = false;
                self.say("cannot play {s}", .{self.about.title});
            },
        };
        return self.loaded;
    }

    fn silent(self: *Player, place: f64) void {
        self.audio.reset();
        self.place = place;
        self.status = .paused;
        self.say("no sound device; space tries again", .{});
    }

    fn say(self: *Player, comptime format: []const u8, args: anytype) void {
        self.message = std.fmt.bufPrint(&self.message_memory, format, args) catch "cannot play a file with a long name";
    }

    fn sound(self: *Player) void {
        self.audio.play() catch self.reconnect();
    }

    /// Looks for a device again, and goes on at the same place.
    fn reconnect(self: *Player) void {
        const place = self.position();
        self.audio.reset();
        self.place = null;
        if (self.audio.load(self.io, self.list.current().path, false)) {
            self.audio.seek(place);
            if (self.audio.play()) return else |_| {}
        } else |_| {}
        self.silent(place);
    }

    pub fn position(self: *Player) f64 {
        return self.place orelse self.audio.position();
    }

    pub fn play(self: *Player) void {
        if (self.status == .playing) return;
        if (self.finished) {
            self.finished = false;
            if (self.list.tracks.len > 1) {
                self.list.at = 0;
                return self.start(true, .playing, false);
            }
        }
        if (!self.loaded) return self.start(true, .playing, false);
        self.stop_at = null;
        self.status = .playing;
        if (self.place != null) self.reconnect() else self.sound();
    }

    pub fn pause(self: *Player) void {
        if (self.status != .playing) return;
        self.audio.pause();
        self.status = .paused;
    }

    pub fn toggle(self: *Player) void {
        if (self.status == .playing) self.pause() else self.play();
    }

    pub fn stop(self: *Player) void {
        self.audio.pause();
        self.audio.seek(0);
        if (self.place != null) self.place = 0;
        self.status = .stopped;
        self.finished = false;
        self.stop_at = null;
    }

    /// To a place in the list.
    pub fn go(self: *Player, place: usize) void {
        self.list.at = place;
        self.start(true, .playing, false);
    }

    pub fn next(self: *Player, status: Status) void {
        if (self.list.next()) self.start(true, status, false);
    }

    pub fn previous(self: *Player, status: Status) void {
        if (self.list.previous()) self.start(false, status, false);
    }

    /// To a place in the file, in seconds.
    pub fn seek(self: *Player, to: f64) void {
        if (!self.loaded or self.place != null) return;
        var place = @max(to, 0);
        if (self.audio.duration()) |all| if (place >= all) {
            if (self.status == .playing) return self.ended(false);
            place = @max(all - 1, 0);
        };
        self.audio.seek(place);
        self.seeks +%= 1;
        self.stop_at = null;
        if (self.finished) {
            self.finished = false;
            self.audio.pause();
            self.status = .paused;
        }
    }

    pub fn forward(self: *Player) void {
        self.seek(self.position() + step);
    }

    pub fn back(self: *Player) void {
        self.seek(self.position() - step);
    }

    pub fn setVolume(self: *Player, volume: i32) void {
        self.volume = @intCast(std.math.clamp(volume, 0, 100));
        self.muted = false;
        self.hear();
    }

    pub fn mute(self: *Player) void {
        self.muted = !self.muted;
        self.hear();
    }

    fn hear(self: *Player) void {
        self.audio.setVolume(if (self.muted) 0 else @as(f32, @floatFromInt(self.volume)) / 100);
    }

    /// After something happened, and now and then while it plays.
    pub fn tick(self: *Player) void {
        if (self.stop_at) |at| if (self.now() >= at) {
            self.audio.pause();
            self.stop_at = null;
        };
        if (self.status != .playing) return;
        if (self.audio.atEnd()) {
            self.ended(true);
        } else if (self.audio.lost(self.now())) self.reconnect();
    }

    /// `heard`: to the end, and not skipped.
    fn ended(self: *Player, heard: bool) void {
        if (self.list.repeat == .one) {
            if (heard) self.sound() else self.audio.seek(0);
            self.seeks +%= 1;
        } else if (self.list.next()) {
            self.start(true, .playing, heard);
        } else {
            if (heard) {
                self.stop_at = self.now() + self.audio.buffered();
            } else {
                self.audio.pause();
                self.audio.seek(self.audio.duration() orelse 0);
            }
            self.status = .stopped;
            self.finished = true;
        }
    }

    /// How long nothing has to be done, in milliseconds; -1 is until something happens.
    pub fn wait(self: *Player) i32 {
        if (self.stop_at) |at| return @intCast(std.math.clamp(at - self.now(), 0, 5000));
        return if (self.status == .playing) 200 else -1;
    }

    fn now(self: *Player) i64 {
        return Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }
};
