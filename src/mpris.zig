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

pub const Mpris = struct {
    bus: *c.DBusConnection,
    told: Snapshot,
    seeks: u32,
    quit: bool = false,

    /// Null without a D-Bus session: it plays all the same.
    pub fn init(player: *const Player) ?Mpris {
        const bus = c.dbus_bus_get_private(c.DBUS_BUS_SESSION, null) orelse return null;
        c.dbus_connection_set_exit_on_disconnect(bus, 0);
        const alone = c.DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER;
        if (c.dbus_bus_request_name(bus, name, c.DBUS_NAME_FLAG_DO_NOT_QUEUE, null) != alone) {
            // There is another luister.
            var buffer: [80]u8 = undefined;
            const other = std.fmt.bufPrintSentinel(&buffer, name ++ ".instance{d}", .{std.os.linux.getpid()}, 0) catch unreachable;
            _ = c.dbus_bus_request_name(bus, other, c.DBUS_NAME_FLAG_DO_NOT_QUEUE, null);
        }
        return .{ .bus = bus, .told = .of(player), .seeks = player.seeks };
    }

    pub fn deinit(self: *Mpris) void {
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
                        player.list.repeat = for (std.enums.values(Repeat)) |r| {
                            if (is(s, loop(r))) break r;
                        } else return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
                    },
                    .Shuffle => {
                        if (kind != 'b') return wrong(message, c.DBUS_ERROR_INVALID_ARGS);
                        var on: c.dbus_bool_t = 0;
                        c.dbus_message_iter_get_basic(&to, &on);
                        player.list.setShuffled(on != 0);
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
            return wrong(message, c.DBUS_ERROR_NOT_SUPPORTED);
        } else return wrong(message, c.DBUS_ERROR_UNKNOWN_METHOD);
        return reply(message);
    }
};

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
            var none: Iter = undefined;
            try open(&v, 'a', "s", &none);
            try close(&v, &none);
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
    try url.appendSlice(gpa, "file://");
    for (player.list.current().path) |b| {
        if (std.ascii.isAlphanumeric(b) or std.mem.findScalar(u8, "/-_.~", b) != null) {
            try url.append(gpa, b);
        } else try url.print(gpa, "%{X:0>2}", .{b});
    }
    try fact(&all, "xesam:url", "s", url.items);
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

fn readString(it: *Iter) ?[]const u8 {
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
