//! Other programs see what plays and give orders, over D-Bus: MPRIS, which the bar of oblong and the media keys use.
//! https://specifications.freedesktop.org/mpris-spec/latest/

const std = @import("std");
const c = @import("c");
const Player = @import("player.zig").Player;
const Status = @import("player.zig").Status;
const Repeat = @import("playlist.zig").Repeat;

const path = "/org/mpris/MediaPlayer2";
const name = "org.mpris.MediaPlayer2.luister";
const root_interface = "org.mpris.MediaPlayer2";
const player_interface = "org.mpris.MediaPlayer2.Player";
/// Who has this name has the window: see `handOver`.
const window_name = "io.github.undrscores.luister";
const window_path = "/io/github/undrscores/luister";
const properties_interface = "org.freedesktop.DBus.Properties";

const Iter = c.DBusMessageIter;
const Error = error{OutOfMemory};

/// What others are told about when it changes.
const Snapshot = struct {
    status: Status,
    repeat: Repeat,
    shuffled: bool,
    volume: u8,
    serial: u32,
    next: bool,
    previous: bool,

    fn of(p: *const Player) Snapshot {
        return .{
            .status = p.status,
            .repeat = p.list.repeat,
            .shuffled = p.list.shuffled,
            .volume = if (p.muted) 0 else p.volume,
            .serial = p.serial,
            .next = p.list.hasNext(),
            .previous = p.list.hasPrevious(),
        };
    }
};

/// Something else has to be played, or with no paths only the window shown.
pub const Request = struct {
    memory: std.heap.ArenaAllocator,
    paths: []const [:0]const u8,
    /// Of xdg-activation: who asks may take the keyboard.
    token: ?[:0]const u8,
};

/// Gives these to a luister that has a window already. False if there is none.
pub fn handOver(paths: []const [:0]const u8, token: ?[]const u8) bool {
    const bus = c.dbus_bus_get_private(c.DBUS_BUS_SESSION, null) orelse return false;
    defer {
        c.dbus_connection_close(bus);
        c.dbus_connection_unref(bus);
    }
    c.dbus_connection_set_exit_on_disconnect(bus, 0);
    if (c.dbus_bus_name_has_owner(bus, window_name, null) == 0) return false;
    const message = c.dbus_message_new_method_call(window_name, window_path, window_name, "Open") orelse return false;
    defer c.dbus_message_unref(message);
    fill(message, paths, token orelse "") catch return false;
    const answer = c.dbus_connection_send_with_reply_and_block(bus, message, 5000, null) orelse return false;
    c.dbus_message_unref(answer);
    return true;
}

fn fill(message: *c.DBusMessage, paths: []const [:0]const u8, token: []const u8) Error!void {
    var it: Iter = undefined;
    c.dbus_message_iter_init_append(message, &it);
    // (As bytes: the name of a file may be no UTF-8.)
    var all: Iter = undefined;
    try open(&it, 'a', "ay", &all);
    for (paths) |p| {
        var one: Iter = undefined;
        try open(&all, 'a', "y", &one);
        for (p) |b| try basic(&one, 'y', b);
        try close(&all, &one);
    }
    try close(&it, &all);
    try string(&it, if (std.unicode.utf8ValidateSlice(token)) token else "");
}

pub const Mpris = struct {
    bus: *c.DBusConnection,
    told: Snapshot,
    seeks: u32,
    quit: bool = false,
    request: ?Request = null,
    window: bool,

    /// Null without a D-Bus session: it plays all the same.
    pub fn init(player: *const Player, window: bool) ?Mpris {
        const bus = c.dbus_bus_get_private(c.DBUS_BUS_SESSION, null) orelse return null;
        c.dbus_connection_set_exit_on_disconnect(bus, 0);
        const alone = c.DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER;
        if (c.dbus_bus_request_name(bus, name, c.DBUS_NAME_FLAG_DO_NOT_QUEUE, null) != alone) {
            // There is another luister.
            var buffer: [80]u8 = undefined;
            const other = std.fmt.bufPrintSentinel(&buffer, name ++ ".instance{d}", .{std.os.linux.getpid()}, 0) catch unreachable;
            _ = c.dbus_bus_request_name(bus, other, c.DBUS_NAME_FLAG_DO_NOT_QUEUE, null);
        }
        if (window) _ = c.dbus_bus_request_name(bus, window_name, c.DBUS_NAME_FLAG_DO_NOT_QUEUE, null);
        if (player.status == .playing) hush(bus);
        return .{ .bus = bus, .told = .of(player), .seeks = player.seeks, .window = window };
    }

    /// Any other luister is quiet now: one plays at a time.
    fn hush(bus: *c.DBusConnection) void {
        const names = c.dbus_message_new_method_call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames") orelse return;
        defer c.dbus_message_unref(names);
        const answer = c.dbus_connection_send_with_reply_and_block(bus, names, 2000, null) orelse return;
        defer c.dbus_message_unref(answer);
        var it: Iter = undefined;
        if (c.dbus_message_iter_init(answer, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != 'a') return;
        var all: Iter = undefined;
        c.dbus_message_iter_recurse(&it, &all);
        while (readString(&all)) |other| {
            if (!std.mem.startsWith(u8, other, name)) continue;
            // (The one that is not ours: a message to oneself comes back.)
            const pause = c.dbus_message_new_method_call(other.ptr, path, player_interface, "Pause") orelse continue;
            defer c.dbus_message_unref(pause);
            const owner = c.dbus_message_new_method_call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner") orelse continue;
            defer c.dbus_message_unref(owner);
            var args: Iter = undefined;
            c.dbus_message_iter_init_append(owner, &args);
            string(&args, other) catch continue;
            const who = c.dbus_connection_send_with_reply_and_block(bus, owner, 2000, null) orelse continue;
            defer c.dbus_message_unref(who);
            var from: Iter = undefined;
            _ = c.dbus_message_iter_init(who, &from);
            if (std.mem.eql(u8, readString(&from) orelse continue, span(c.dbus_bus_get_unique_name(bus)))) continue;
            c.dbus_message_set_no_reply(pause, 1);
            _ = c.dbus_connection_send(bus, pause, null);
        }
    }

    pub fn deinit(self: *Mpris) void {
        if (self.request) |*q| q.memory.deinit();
        c.dbus_connection_close(self.bus);
        c.dbus_connection_unref(self.bus);
    }

    pub fn fd(self: *Mpris) c_int {
        var result: c_int = -1;
        _ = c.dbus_connection_get_unix_fd(self.bus, &result);
        return result;
    }

    /// Does what was asked. False when the bus is gone.
    pub fn serve(self: *Mpris, player: *Player) bool {
        _ = c.dbus_connection_read_write(self.bus, 0);
        while (c.dbus_connection_pop_message(self.bus)) |message| {
            defer c.dbus_message_unref(message);
            if (c.dbus_message_get_type(message) != c.DBUS_MESSAGE_TYPE_METHOD_CALL) continue;
            const answer = self.call(player, message) catch null;
            if (answer) |a| {
                defer c.dbus_message_unref(a);
                if (c.dbus_message_get_no_reply(message) == 0) _ = c.dbus_connection_send(self.bus, a, null);
            }
        }
        return c.dbus_connection_get_is_connected(self.bus) != 0;
    }

    /// Tells what is different since the last time.
    pub fn tell(self: *Mpris, player: *Player) void {
        const now: Snapshot = .of(player);
        if (!std.meta.eql(now, self.told)) {
            self.changed(player, now) catch {};
            self.told = now;
        }
        if (player.seeks != self.seeks) {
            self.seeks = player.seeks;
            const signal = c.dbus_message_new_signal(path, player_interface, "Seeked") orelse return;
            defer c.dbus_message_unref(signal);
            var it: Iter = undefined;
            c.dbus_message_iter_init_append(signal, &it);
            basic(&it, 'x', microseconds(player.position())) catch return;
            _ = c.dbus_connection_send(self.bus, signal, null);
        }
        c.dbus_connection_flush(self.bus);
    }

    fn changed(self: *Mpris, player: *Player, now: Snapshot) Error!void {
        const was = self.told;
        const signal = c.dbus_message_new_signal(path, properties_interface, "PropertiesChanged") orelse return;
        defer c.dbus_message_unref(signal);
        var it: Iter = undefined;
        c.dbus_message_iter_init_append(signal, &it);
        try string(&it, player_interface);
        var all: Iter = undefined;
        try open(&it, 'a', "{sv}", &all);
        if (now.status != was.status) try entry(&all, player, .PlaybackStatus);
        if (now.repeat != was.repeat) try entry(&all, player, .LoopStatus);
        if (now.shuffled != was.shuffled) try entry(&all, player, .Shuffle);
        if (now.volume != was.volume) try entry(&all, player, .Volume);
        if (now.serial != was.serial) try entry(&all, player, .Metadata);
        if (now.next != was.next) try entry(&all, player, .CanGoNext);
        if (now.previous != was.previous) try entry(&all, player, .CanGoPrevious);
        try close(&it, &all);
        var none: Iter = undefined;
        try open(&it, 'a', "s", &none);
        try close(&it, &none);
        _ = c.dbus_connection_send(self.bus, signal, null);
    }

    fn call(self: *Mpris, player: *Player, message: *c.DBusMessage) Error!?*c.DBusMessage {
        const method = span(c.dbus_message_get_member(message));
        const interface = span(c.dbus_message_get_interface(message));
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;

        if (is(interface, "org.freedesktop.DBus.Peer") and is(method, "Ping")) return reply(message);
        if (is(interface, "org.freedesktop.DBus.Introspectable") and is(method, "Introspect")) {
            const answer = try reply(message);
            var it: Iter = undefined;
            c.dbus_message_iter_init_append(answer, &it);
            try string(&it, if (is(span(c.dbus_message_get_path(message)), path)) introspection else "<node/>");
            return answer;
        }
        if (self.window and is(interface, window_name) and is(method, "Open")) {
            var it: Iter = undefined;
            if (!is(span(c.dbus_message_get_signature(message)), "aays")) return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
            _ = c.dbus_message_iter_init(message, &it);
            try self.asked(&it);
            return reply(message);
        }
        if (!is(span(c.dbus_message_get_path(message)), path)) return wrong(message, c.DBUS_ERROR_UNKNOWN_OBJECT);

        var args: Iter = undefined;
        _ = c.dbus_message_iter_init(message, &args);
        if (is(interface, properties_interface)) {
            const of = readString(&args) orelse return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
            if (is(method, "GetAll")) {
                const answer = try reply(message);
                var it: Iter = undefined;
                c.dbus_message_iter_init_append(answer, &it);
                var all: Iter = undefined;
                try open(&it, 'a', "{sv}", &all);
                inline for (comptime std.enums.values(Property)) |p| {
                    if (is(of, p.interface())) try entry(&all, player, p);
                }
                try close(&it, &all);
                return answer;
            }
            const which = readString(&args) orelse return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
            const p = std.meta.stringToEnum(Property, which) orelse return wrong(message, c.DBUS_ERROR_UNKNOWN_PROPERTY);
            if (!is(of, p.interface())) return wrong(message, c.DBUS_ERROR_UNKNOWN_PROPERTY);
            if (is(method, "Get")) {
                const answer = try reply(message);
                var it: Iter = undefined;
                c.dbus_message_iter_init_append(answer, &it);
                try value(&it, player, p);
                return answer;
            }
            if (is(method, "Set")) {
                if (c.dbus_message_iter_get_arg_type(&args) != 'v') return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
                var to: Iter = undefined;
                c.dbus_message_iter_recurse(&args, &to);
                const kind: u8 = @intCast(c.dbus_message_iter_get_arg_type(&to));
                switch (p) {
                    .LoopStatus => {
                        const s = readString(&to) orelse return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
                        player.setRepeat(for (std.enums.values(Repeat)) |r| {
                            if (is(s, loop(r))) break r;
                        } else return wrong(message, c.DBUS_ERROR_INVALID_ARGS));
                    },
                    .Shuffle => {
                        if (kind != 'b') return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
                        var on: c.dbus_bool_t = 0;
                        c.dbus_message_iter_get_basic(&to, &on);
                        player.setShuffled(on != 0);
                    },
                    .Volume => {
                        if (kind != 'd') return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
                        var volume: f64 = 0;
                        c.dbus_message_iter_get_basic(&to, &volume);
                        if (std.math.isNan(volume)) return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
                        player.setVolume(@round(std.math.clamp(volume, 0, 1) * 100));
                    },
                    .Rate => {}, // It has only one.
                    else => return wrong(message, c.DBUS_ERROR_PROPERTY_READ_ONLY),
                }
                return reply(message);
            }
            return wrong(message, c.DBUS_ERROR_UNKNOWN_METHOD);
        }

        if (is(interface, root_interface)) {
            if (is(method, "Quit")) self.quit = true else if (!is(method, "Raise")) return wrong(message, c.DBUS_ERROR_UNKNOWN_METHOD);
            return reply(message);
        }
        if (!is(interface, player_interface) and interface.len > 0) return wrong(message, c.DBUS_ERROR_UNKNOWN_INTERFACE);

        if (is(method, "PlayPause")) {
            player.toggle();
        } else if (is(method, "Play")) {
            player.play();
        } else if (is(method, "Pause")) {
            player.pause();
        } else if (is(method, "Stop")) {
            player.stop();
        } else if (is(method, "Next")) {
            // (What is paused stays so.)
            player.next(player.status);
        } else if (is(method, "Previous")) {
            player.previous(player.status);
        } else if (is(method, "Seek")) {
            const by = readInt(&args) orelse return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
            player.seek(player.position() + @as(f64, @floatFromInt(by)) / 1e6);
        } else if (is(method, "SetPosition")) {
            if (c.dbus_message_iter_get_arg_type(&args) != 'o') return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
            var id: [*:0]const u8 = undefined;
            c.dbus_message_iter_get_basic(&args, @ptrCast(&id));
            _ = c.dbus_message_iter_next(&args);
            const to = readInt(&args) orelse return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
            var buffer: [48]u8 = undefined;
            const seconds = @as(f64, @floatFromInt(to)) / 1e6;
            // (By the book: not for another song, nor outside of this one.)
            if (is(std.mem.span(id), trackId(&buffer, player)) and seconds >= 0 and
                seconds <= player.audio.duration() orelse 0) player.seek(seconds);
        } else if (is(method, "OpenUri")) {
            const uri = readString(&args) orelse return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
            var memory: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
            errdefer memory.deinit();
            const file = try unescape(memory.allocator(), uri) orelse {
                memory.deinit();
                return wrong(message, c.DBUS_ERROR_NOT_SUPPORTED);
            };
            const paths = try memory.allocator().alloc([:0]const u8, 1);
            paths[0] = file;
            self.ask(.{ .memory = memory, .paths = paths, .token = null });
        } else return wrong(message, c.DBUS_ERROR_UNKNOWN_METHOD);
        return reply(message);
    }

    fn ask(self: *Mpris, request: Request) void {
        if (self.request) |*old| old.memory.deinit();
        self.request = request;
    }

    fn asked(self: *Mpris, it: *Iter) Error!void {
        var memory: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        errdefer memory.deinit();
        const arena = memory.allocator();
        var paths: std.ArrayList([:0]const u8) = .empty;
        var all: Iter = undefined;
        c.dbus_message_iter_recurse(it, &all);
        while (c.dbus_message_iter_get_arg_type(&all) == 'a') : (_ = c.dbus_message_iter_next(&all)) {
            var one: Iter = undefined;
            c.dbus_message_iter_recurse(&all, &one);
            var bytes: [*]const u8 = undefined;
            var n: c_int = 0;
            if (c.dbus_message_iter_get_arg_type(&one) == 'y') c.dbus_message_iter_get_fixed_array(&one, @ptrCast(&bytes), &n);
            const p = if (n > 0) bytes[0..@intCast(n)] else continue;
            if (p[0] == '/' and std.mem.findScalar(u8, p, 0) == null) try paths.append(arena, try arena.dupeSentinel(u8, p, 0));
        }
        _ = c.dbus_message_iter_next(it);
        const token = readString(it) orelse "";
        self.ask(.{
            .paths = paths.items,
            .token = if (token.len > 0) try arena.dupeSentinel(u8, token, 0) else null,
            .memory = memory,
        });
    }
};

/// The path of a file://, or null if it is something else.
fn unescape(arena: std.mem.Allocator, uri: []const u8) Error!?[:0]const u8 {
    const start = "file://";
    if (!std.ascii.startsWithIgnoreCase(uri, start)) return null;
    const rest = uri[std.mem.findScalarPos(u8, uri, start.len, '/') orelse return null ..];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%') {
            if (i + 2 >= rest.len) return null;
            const b = std.fmt.parseInt(u8, rest[i + 1 ..][0..2], 16) catch return null;
            if (b == 0) return null;
            try out.append(arena, b);
            i += 2;
        } else try out.append(arena, rest[i]);
    }
    return try arena.dupeSentinel(u8, out.items, 0);
}

/// The other way around.
fn escape(gpa: std.mem.Allocator, url: *std.ArrayList(u8), file: []const u8) Error!void {
    try url.appendSlice(gpa, "file://");
    for (file) |b| {
        if (std.ascii.isAlphanumeric(b) or std.mem.findScalar(u8, "/-_.~", b) != null) {
            try url.append(gpa, b);
        } else try url.print(gpa, "%{X:0>2}", .{b});
    }
}

test "file://" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var url: std.ArrayList(u8) = .empty;
    try escape(a, &url, "/a b/é%.mp3");
    try std.testing.expectEqualStrings("file:///a%20b/%C3%A9%25.mp3", url.items);
    try std.testing.expectEqualStrings("/a b/é%.mp3", (try unescape(a, url.items)).?);
    for ([_][]const u8{ "http://x/a.mp3", "file:///a%0", "file:///a%00b", "file:///%zz", "file://" }) |bad| {
        try std.testing.expectEqual(null, try unescape(a, bad));
    }
}

/// Their names are those of MPRIS.
const Property = enum {
    CanQuit,
    CanRaise,
    HasTrackList,
    Identity,
    SupportedUriSchemes,
    SupportedMimeTypes,
    PlaybackStatus,
    LoopStatus,
    Rate,
    Shuffle,
    Metadata,
    Volume,
    Position,
    MinimumRate,
    MaximumRate,
    CanGoNext,
    CanGoPrevious,
    CanPlay,
    CanPause,
    CanSeek,
    CanControl,

    fn interface(self: Property) []const u8 {
        return if (@backingInt(self) <= @backingInt(Property.SupportedMimeTypes)) root_interface else player_interface;
    }
};

fn entry(all: *Iter, player: *Player, p: Property) Error!void {
    var it: Iter = undefined;
    try open(all, 'e', null, &it);
    try string(&it, @tagName(p));
    try value(&it, player, p);
    try close(all, &it);
}

fn value(it: *Iter, player: *Player, p: Property) Error!void {
    const signature: [*:0]const u8 = switch (p) {
        .Identity, .PlaybackStatus, .LoopStatus => "s",
        .SupportedUriSchemes, .SupportedMimeTypes => "as",
        .Rate, .Volume, .MinimumRate, .MaximumRate => "d",
        .Metadata => "a{sv}",
        .Position => "x",
        else => "b",
    };
    var v: Iter = undefined;
    try open(it, 'v', signature, &v);
    switch (p) {
        .Identity => try string(&v, "luister"),
        .PlaybackStatus => try string(&v, switch (player.status) {
            .playing => "Playing",
            .paused => "Paused",
            .stopped => "Stopped",
        }),
        .LoopStatus => try string(&v, loop(player.list.repeat)),
        .SupportedUriSchemes, .SupportedMimeTypes => {
            const all: []const []const u8 = if (p == .SupportedUriSchemes) &.{"file"} else &.{
                "audio/flac", "audio/mpeg", "audio/ogg", "audio/wav", "audio/mp4", "audio/opus",
            };
            var list: Iter = undefined;
            try open(&v, 'a', "s", &list);
            for (all) |one| try string(&list, one);
            try close(&v, &list);
        },
        .Rate, .MinimumRate, .MaximumRate => try basic(&v, 'd', @as(f64, 1)),
        .Volume => try basic(&v, 'd', @as(f64, @floatFromInt(if (player.muted) 0 else player.volume)) / 100),
        .Position => try basic(&v, 'x', microseconds(player.position())),
        .Metadata => try metadata(&v, player),
        .Shuffle => try boolean(&v, player.list.shuffled),
        .CanGoNext => try boolean(&v, player.list.hasNext()),
        .CanGoPrevious => try boolean(&v, player.list.hasPrevious()),
        .CanRaise, .HasTrackList => try boolean(&v, false),
        .CanQuit, .CanPlay, .CanPause, .CanSeek, .CanControl => try boolean(&v, true),
    }
    try close(it, &v);
}

fn metadata(v: *Iter, player: *Player) Error!void {
    var all: Iter = undefined;
    try open(v, 'a', "{sv}", &all);
    var buffer: [48]u8 = undefined;
    const id: [*:0]const u8 = trackId(&buffer, player).ptr;
    try fact(&all, "mpris:trackid", "o", id);
    if (player.audio.duration()) |d| try fact(&all, "mpris:length", "x", microseconds(d));
    try fact(&all, "xesam:title", "s", player.about.title);
    if (player.about.artist.len > 0) try fact(&all, "xesam:artist", "as", player.about.artist);
    if (player.about.album.len > 0) try fact(&all, "xesam:album", "s", player.about.album);

    var url: std.ArrayList(u8) = .empty;
    const gpa = std.heap.c_allocator;
    defer url.deinit(gpa);
    try escape(gpa, &url, player.list.current().path);
    try fact(&all, "xesam:url", "s", url.items);
    if (player.cover.path.len > 0) {
        url.clearRetainingCapacity();
        try escape(gpa, &url, player.cover.path);
        try fact(&all, "mpris:artUrl", "s", url.items);
    }
    try close(v, &all);
}

fn fact(all: *Iter, key: []const u8, comptime signature: [:0]const u8, what: anytype) Error!void {
    var it: Iter = undefined;
    try open(all, 'e', null, &it);
    try string(&it, key);
    var v: Iter = undefined;
    try open(&it, 'v', signature, &v);
    if (comptime std.mem.eql(u8, signature, "s")) {
        try string(&v, what);
    } else if (comptime std.mem.eql(u8, signature, "as")) {
        var list: Iter = undefined;
        try open(&v, 'a', "s", &list);
        try string(&list, what);
        try close(&v, &list);
    } else try basic(&v, signature[0], what);
    try close(&it, &v);
    try close(all, &it);
}

fn trackId(buffer: *[48]u8, player: *const Player) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, "/org/luister/track/{d}", .{player.serial}, 0) catch unreachable;
}

fn loop(r: Repeat) []const u8 {
    return switch (r) {
        .off => "None",
        .all => "Playlist",
        .one => "Track",
    };
}

fn microseconds(seconds: f64) i64 {
    return @round(seconds * 1e6);
}

// The rest puts libdbus into words that are easier to read.

fn open(it: *Iter, kind: u8, signature: ?[*:0]const u8, sub: *Iter) Error!void {
    if (c.dbus_message_iter_open_container(it, kind, signature, sub) == 0) return error.OutOfMemory;
}

fn close(it: *Iter, sub: *Iter) Error!void {
    if (c.dbus_message_iter_close_container(it, sub) == 0) return error.OutOfMemory;
}

fn basic(it: *Iter, kind: u8, what: anytype) Error!void {
    if (c.dbus_message_iter_append_basic(it, kind, @ptrCast(&what)) == 0) return error.OutOfMemory;
}

fn boolean(it: *Iter, on: bool) Error!void {
    try basic(it, 'b', @as(c.dbus_bool_t, @intFromBool(on)));
}

/// It must be UTF-8: libdbus stops the program if it is not.
fn string(it: *Iter, s: []const u8) Error!void {
    const gpa = std.heap.c_allocator;
    const copy = try gpa.dupeSentinel(u8, s, 0);
    defer gpa.free(copy);
    try basic(it, 's', @as([*:0]const u8, copy.ptr));
}

fn readString(it: *Iter) ?[:0]const u8 {
    if (c.dbus_message_iter_get_arg_type(it) != 's') return null;
    var s: [*:0]const u8 = undefined;
    c.dbus_message_iter_get_basic(it, @ptrCast(&s));
    _ = c.dbus_message_iter_next(it);
    return std.mem.span(s);
}

fn readInt(it: *Iter) ?i64 {
    if (c.dbus_message_iter_get_arg_type(it) != 'x') return null;
    var n: i64 = 0;
    c.dbus_message_iter_get_basic(it, &n);
    return n;
}

fn span(s: ?[*:0]const u8) []const u8 {
    return if (s) |p| std.mem.span(p) else "";
}

fn reply(message: *c.DBusMessage) Error!*c.DBusMessage {
    return c.dbus_message_new_method_return(message) orelse error.OutOfMemory;
}

fn wrong(message: *c.DBusMessage, what: [*:0]const u8) Error!*c.DBusMessage {
    return c.dbus_message_new_error(message, what, null) orelse error.OutOfMemory;
}

const introspection =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\ <interface name="org.freedesktop.DBus.Properties">
    \\  <method name="Get"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
    \\  <method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method>
    \\  <method name="Set"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/></method>
    \\  <signal name="PropertiesChanged"><arg type="s"/><arg type="a{sv}"/><arg type="as"/></signal>
    \\ </interface>
    \\ <interface name="org.mpris.MediaPlayer2">
    \\  <method name="Raise"/><method name="Quit"/>
    \\  <property name="CanQuit" type="b" access="read"/>
    \\  <property name="CanRaise" type="b" access="read"/>
    \\  <property name="HasTrackList" type="b" access="read"/>
    \\  <property name="Identity" type="s" access="read"/>
    \\  <property name="SupportedUriSchemes" type="as" access="read"/>
    \\  <property name="SupportedMimeTypes" type="as" access="read"/>
    \\ </interface>
    \\ <interface name="org.mpris.MediaPlayer2.Player">
    \\  <method name="Next"/><method name="Previous"/><method name="Pause"/><method name="PlayPause"/>
    \\  <method name="Stop"/><method name="Play"/>
    \\  <method name="Seek"><arg name="Offset" type="x" direction="in"/></method>
    \\  <method name="SetPosition"><arg name="TrackId" type="o" direction="in"/><arg name="Position" type="x" direction="in"/></method>
    \\  <method name="OpenUri"><arg name="Uri" type="s" direction="in"/></method>
    \\  <signal name="Seeked"><arg name="Position" type="x"/></signal>
    \\  <property name="PlaybackStatus" type="s" access="read"/>
    \\  <property name="LoopStatus" type="s" access="readwrite"/>
    \\  <property name="Rate" type="d" access="readwrite"/>
    \\  <property name="Shuffle" type="b" access="readwrite"/>
    \\  <property name="Metadata" type="a{sv}" access="read"/>
    \\  <property name="Volume" type="d" access="readwrite"/>
    \\  <property name="Position" type="x" access="read"><annotation name="org.freedesktop.DBus.Property.EmitsChangedSignal" value="false"/></property>
    \\  <property name="MinimumRate" type="d" access="read"/>
    \\  <property name="MaximumRate" type="d" access="read"/>
    \\  <property name="CanGoNext" type="b" access="read"/>
    \\  <property name="CanGoPrevious" type="b" access="read"/>
    \\  <property name="CanPlay" type="b" access="read"/>
    \\  <property name="CanPause" type="b" access="read"/>
    \\  <property name="CanSeek" type="b" access="read"/>
    \\  <property name="CanControl" type="b" access="read"><annotation name="org.freedesktop.DBus.Property.EmitsChangedSignal" value="false"/></property>
    \\ </interface>
    \\</node>
;
