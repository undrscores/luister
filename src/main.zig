const std = @import("std");
const build_options = @import("build_options");
const posix = std.posix;
const linux = std.os.linux;
const Audio = @import("audio.zig").Audio;
const Gui = @import("gui.zig").Gui;
const Mpris = @import("mpris.zig").Mpris;
const Player = @import("player.zig").Player;
const playlist = @import("playlist.zig");
const tags = @import("tags.zig");
const ui = @import("ui.zig");

const usage =
    \\usage: luister FILE or FOLDER...
    \\       luister --window [FILE or FOLDER...]
    \\
    \\A file plays, and then the others in its folder. A folder plays all that is in it. With more than one, only those.
    \\It plays .flac, .mp3, .wav and .ogg.
    \\--window shows it in a window instead of the terminal; without a file, with your folder for music.
    \\
    \\  space        play or pause
    \\  h l  ← →     5 seconds back or forward
    \\  j k  ↓ ↑     next or previous
    \\  + -          volume
    \\  m            mute
    \\  s            shuffle
    \\  r            repeat: off, all, one
    \\  q  esc       quit
    \\
;

/// Shows what is wrong on the normal screen.
pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, address: ?usize) noreturn {
        if (terminal) |t| {
            _ = linux.write(posix.STDOUT_FILENO, ui.Terminal.leave, ui.Terminal.leave.len);
            posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, t.before) catch {};
        }
        std.debug.defaultPanic(message, address);
    }
}.panic);

/// Without one (in a script, for example) it only plays, until the end.
var terminal: ?ui.Terminal = null;
/// With --window.
var gui: ?*Gui = null;
/// An eventfd: the thread of the sound and signals end the waiting with it.
var wake: posix.fd_t = -1;
var resized: std.atomic.Value(bool) = .init(false);
var killed: std.atomic.Value(bool) = .init(false);

fn onSignal(signal: posix.SIG) callconv(.c) void {
    (if (signal == .WINCH) &resized else &killed).store(true, .release);
    const one: u64 = 1;
    _ = linux.write(wake, @ptrCast(&one), 8);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) fail("{s}", .{usage});
    for (args[1..]) |arg| if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
        return std.Io.File.stdout().writeStreamingAll(io, usage);
    } else if (std.mem.eql(u8, arg, "--version")) {
        const commit = if (build_options.commit) |commit| " (" ++ commit ++ ")" else "";
        return std.Io.File.stdout().writeStreamingAll(io, "luister " ++ build_options.version ++ commit ++ "\n");
    };
    var paths = args[1..];
    const windowed = std.mem.eql(u8, paths[0], "--window");
    // Started without a file, it does not begin to play by itself.
    const empty = windowed and paths.len == 1;
    if (windowed) {
        paths = if (empty) try arena.dupe([:0]const u8, &.{try playlist.musicFolder(arena, io, init.environ_map)}) else paths[1..];
        const window = try arena.create(Gui);
        window.init(gpa) catch |e| fail("luister: cannot open a window ({t})\n", .{e});
        gui = window;
    }
    defer if (gui) |g| g.deinit();

    for (paths) |arg| _ = std.Io.Dir.cwd().statFile(io, arg, .{}) catch |e| switch (e) {
        error.FileNotFound => fail("luister: there is no {s}\n", .{arg}),
        else => fail("luister: cannot open {s}: {t}\n", .{ arg, e }),
    };
    const found = playlist.find(arena, io, paths) catch |e| fail("luister: cannot look in there: {t}\n", .{e});
    if (found.tracks.len == 0) fail("luister: there is no .flac, .mp3, .wav or .ogg file in {s}\n", .{paths[0]});

    const event: isize = @bitCast(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
    if (event < 0) fail("luister: no eventfd\n", .{});
    wake = @intCast(event);

    const audio = try arena.create(Audio);
    audio.init(wake) catch fail("luister: no sound device. Is PipeWire running?\n", .{});
    defer audio.deinit();

    var seed: u64 = undefined;
    io.random(std.mem.asBytes(&seed));
    var player: Player = .{
        .io = io,
        .audio = audio,
        .list = try .init(arena, found.tracks, found.first, seed),
        .memory = .init(gpa),
    };
    defer player.deinit();
    player.start(true, if (empty) .paused else .playing, false);
    if (!player.loaded) fail("luister: {s}\n", .{player.message});

    for ([_]posix.SIG{ .WINCH, .INT, .TERM, .HUP }) |signal| {
        posix.sigaction(signal, &.{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART }, null);
    }

    const names = try arena.alloc([]const u8, found.tracks.len);
    for (names, found.tracks) |*name, track| name.* = try tags.clean(arena, track.name());

    var mpris = Mpris.init(&player);
    defer if (mpris) |*m| m.deinit();

    if (gui == null and try std.Io.File.stdin().isTty(io) and try std.Io.File.stdout().isTty(io)) terminal = try .init(gpa, io);
    defer if (terminal) |*t| t.deinit();

    while (true) {
        player.tick();
        if (mpris) |*m| {
            const there = m.serve(&player);
            if (m.quit) return;
            if (there) m.tell(&player) else {
                m.deinit();
                mpris = null;
            }
        }
        if (gui) |g| {
            // (An error is a desktop that is gone.)
            g.show(view(&player, names)) catch return;
        } else if (terminal) |*t| {
            if (resized.swap(false, .acquire)) t.forget();
            // (An error is a terminal that was closed.)
            t.show(view(&player, names)) catch return;
        } else if (player.place != null) {
            fail("luister: no sound device. Is PipeWire running?\n", .{});
        } else if (player.status == .stopped and player.stop_at == null) return;

        var fds = [_]posix.pollfd{
            .{ .fd = wake, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (terminal != null) posix.STDIN_FILENO else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (mpris) |*m| m.fd() else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (gui) |g| g.window.fd() else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        const timeout = if (gui) |g| g.window.prepare(player.wait()) catch return else player.wait();
        _ = try posix.poll(&fds, timeout);
        if (gui) |g| g.window.finish(fds[3].revents != 0) catch return;
        var count: [8]u8 = undefined;
        _ = linux.read(wake, &count, 8);
        if (killed.load(.acquire)) return;
        if (fds[1].revents != 0) {
            var buffer: [256]ui.Key = undefined;
            for (terminal.?.keys(&buffer) orelse return) |key| if (press(&player, key)) return;
        }
        if (gui) |g| while (g.next()) |order| switch (order) {
            .key => |key| if (press(&player, key)) return,
            .seek => |to| player.seek(to),
            .volume => |volume| player.setVolume(volume),
            .song => |place| player.go(place),
        };
    }
}

/// Returns whether that was all.
fn press(player: *Player, key: ui.Key) bool {
    player.message = "";
    switch (key) {
        .toggle => player.toggle(),
        .back => player.back(),
        .forward => player.forward(),
        .next => player.next(.playing),
        .previous => player.previous(.playing),
        .louder => player.setVolume(@as(i32, player.volume) + 5),
        .softer => player.setVolume(@as(i32, player.volume) - 5),
        .mute => player.mute(),
        .shuffle => player.list.setShuffled(!player.list.shuffled),
        .repeat => player.list.repeat = switch (player.list.repeat) {
            .off => .all,
            .all => .one,
            .one => .off,
        },
        .quit => return true,
    }
    return false;
}

fn view(player: *Player, names: []const []const u8) ui.View {
    return .{
        .title = player.about.title,
        .artist = player.about.artist,
        .album = player.about.album,
        .status = @tagName(player.status),
        .playing = player.status == .playing,
        .message = player.message,
        .position = player.position(),
        .duration = player.audio.duration(),
        .volume = player.volume,
        .muted = player.muted,
        .shuffled = player.list.shuffled,
        .repeat = player.list.repeat,
        .queue = names,
        .order = player.list.order,
        .at = player.list.at,
    };
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    // Started from a menu, nobody sees that.
    if (gui) |g| {
        var buffer: [1024]u8 = undefined;
        g.notice(std.fmt.bufPrint(&buffer, format, args) catch "luister: it did not work") catch {};
    }
    std.process.exit(1);
}

test {
    _ = playlist;
    _ = tags;
    _ = ui;
    _ = @import("canvas.zig");
    _ = @import("gui.zig");
}
