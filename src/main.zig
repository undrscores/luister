const std = @import("std");
const build_options = @import("build_options");
const posix = std.posix;
const linux = std.os.linux;
const Audio = @import("audio.zig").Audio;
const Gui = @import("gui.zig").Gui;
const Library = @import("library.zig").Library;
const Mpris = @import("mpris.zig").Mpris;
const Player = @import("player.zig").Player;
const playlist = @import("playlist.zig");
const Search = @import("search.zig").Search;
const State = @import("state.zig").State;
const cover = @import("cover.zig");
const bus = @import("mpris.zig");
const state = @import("state.zig");
const tags = @import("tags.zig");
const theme = @import("theme.zig");
const ui = @import("ui.zig");

const usage =
    \\usage: luister [--window] [FILE or FOLDER...]
    \\
    \\A file plays, and then the others in its folder. A folder plays all that is in it. With more than one, only those.
    \\Without any, it waits where you were the last time, or else with your folder for music.
    \\It plays .flac, .mp3, .wav, .ogg, .opus and .m4a.
    \\--window shows it in a window instead of the terminal. If there is one already, it plays there.
    \\
    \\  space        play or pause
    \\  h l  ← →     5 seconds back or forward
    \\  j k  ↓ ↑     next or previous
    \\  + -          volume
    \\  m            mute
    \\  s            shuffle
    \\  r            repeat: off, all, one
    \\  /            search: type, Enter plays, Esc goes back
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
    for (args[1..]) |arg| if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
        return std.Io.File.stdout().writeStreamingAll(io, usage);
    } else if (std.mem.eql(u8, arg, "--version")) {
        const commit = if (build_options.commit) |commit| " (" ++ commit ++ ")" else "";
        return std.Io.File.stdout().writeStreamingAll(io, "luister " ++ build_options.version ++ commit ++ "\n");
    };
    const windowed = args.len > 1 and std.mem.eql(u8, args[1], "--window");
    const asked = args[if (windowed) 2 else 1..];
    const on_terminal = !windowed and try std.Io.File.stdin().isTty(io) and try std.Io.File.stdout().isTty(io);
    if (asked.len == 0 and !windowed and !on_terminal) fail("{s}", .{usage});

    const env = init.environ_map;
    try theme.load(arena, io, env);
    if (windowed) {
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
        const all = try arena.alloc([:0]const u8, asked.len);
        for (all, asked) |*path, arg| path.* = try arena.dupeSentinel(u8, try std.fs.path.resolve(arena, &.{ cwd, arg }), 0);
        if (bus.handOver(all, env.get("XDG_ACTIVATION_TOKEN"))) return;
        const window = try arena.create(Gui);
        window.init(gpa) catch |e| fail("luister: cannot open a window ({t})\n", .{e});
        gui = window;
    }
    defer if (gui) |g| g.deinit();

    const event: isize = @bitCast(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK));
    if (event < 0) fail("luister: no eventfd\n", .{});
    wake = @intCast(event);

    const state_file = state.file(arena, env);
    const before: State = if (state_file) |file| state.load(arena, io, file) else .{};
    // Started without a file, it goes on where it was, but does not begin to play by itself.
    var library: *Library = undefined;
    var resumed: ?u32 = null;
    if (asked.len == 0) {
        if (resume_(arena, gpa, io, before)) |found| {
            library, resumed = found;
        } else library = openLibrary(gpa, io, &.{try playlist.musicFolder(arena, io, env)}) catch |e| fail("luister: {s}\n", .{explain(e)});
    } else library = openLibrary(gpa, io, asked) catch |e| fail("luister: {s}\n", .{explain(e)});
    defer library.destroy();

    const audio = try arena.create(Audio);
    audio.init(wake) catch fail("luister: no sound device. Is PipeWire running?\n", .{});
    defer audio.deinit();

    var seed: u64 = undefined;
    io.random(std.mem.asBytes(&seed));
    var random: std.Random.DefaultPrng = .init(seed);
    const share: ?[]const u8 = if (env.get("XDG_RUNTIME_DIR")) |dir| try std.fs.path.join(arena, &.{ dir, "luister" }) else null;
    defer if (share) |folder| cover.clear(io, folder);
    var player: Player = .{
        .io = io,
        .audio = audio,
        .list = try order(library, before.shuffle, before.repeat, resumed, &random),
        .memory = .init(gpa),
        .share = share,
    };
    defer player.deinit();
    player.setVolume(before.volume);
    player.start(true, if (asked.len == 0) .paused else .playing, false);
    if (!player.loaded) fail("luister: {s}\n", .{player.message});
    if (resumed != null and player.list.order[player.list.at] == resumed.?) {
        // (Not at its very end.)
        if (before.position < (player.audio.duration() orelse 0) - 1) player.seek(before.position);
    }
    library.learn(wake);

    for ([_]posix.SIG{ .WINCH, .INT, .TERM, .HUP }) |signal| {
        posix.sigaction(signal, &.{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART }, null);
    }

    var mpris = Mpris.init(&player, windowed);
    defer if (mpris) |*m| m.deinit();

    if (on_terminal) terminal = try .init(gpa, io);
    defer if (terminal) |*t| t.deinit();

    // (In a script nothing is remembered: nobody is listening there.)
    const remembers = state_file != null and (gui != null or terminal != null);
    var saved = player.serial;
    defer if (remembers) remember(gpa, io, state_file.?, library, &player);

    var search: ?Search = null;
    defer if (search) |*q| q.deinit();

    while (true) {
        player.tick();
        if (mpris) |*m| {
            const there = m.serve(&player);
            if (m.quit) return;
            if (m.request) |*request| {
                defer {
                    request.memory.deinit();
                    m.request = null;
                }
                if (request.paths.len > 0) if (openLibrary(gpa, io, request.paths)) |new| {
                    if (search) |*q| q.deinit();
                    search = null;
                    player.open(try order(new, player.list.shuffled, player.list.repeat, null, &random));
                    library.destroy();
                    library = new;
                    library.learn(wake);
                } else |e| {
                    player.message = explain(e);
                };
                if (gui) |g| if (request.token) |token| g.window.activate(token);
            }
            if (there) m.tell(&player) else {
                m.deinit();
                mpris = null;
            }
        }
        if (remembers and saved != player.serial) {
            saved = player.serial;
            remember(gpa, io, state_file.?, library, &player);
        }
        if (search) |*q| if (q.known != library.known()) q.look(library, player.list.order);
        const now = view(&player, library, if (search) |*q| q else null);
        if (gui) |g| {
            // (An error is a desktop that is gone.)
            g.show(now) catch return;
        } else if (terminal) |*t| {
            if (resized.swap(false, .acquire)) t.forget();
            // (An error is a terminal that was closed.)
            t.show(now) catch return;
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
        if (fds[1].revents != 0 and !terminal.?.read()) return;
        while (if (gui) |g| g.next(search != null) else if (terminal) |*t| t.next(search != null) else null) |what| {
            if (obey(gpa, &player, library, &search, what)) return;
        }
    }
}

/// Returns whether that was all.
fn obey(gpa: std.mem.Allocator, player: *Player, library: *const Library, search: *?Search, what: ui.Order) bool {
    switch (what) {
        .key => |key| if (key == .search) {
            if (search.* == null) {
                search.* = .{ .gpa = gpa };
                search.*.?.look(library, player.list.order);
                search.*.?.at = player.list.at;
            }
        } else {
            if (press(player, key)) return true;
            // (What was found are places in the order, and that is another one now.)
            if (key == .shuffle) if (search.*) |*q| q.look(library, player.list.order);
        },
        .seek => |to| player.seek(to),
        .volume => |volume| player.setVolume(volume),
        .song => |place| {
            player.go(place);
            close(search);
        },
        .letter, .erase => if (search.*) |*q| {
            if (what == .letter) q.add(what.letter) else if (!q.erase()) {
                close(search);
                return false;
            }
            q.look(library, player.list.order);
        },
        .up, .down => if (search.*) |*q| q.move(what == .down),
        .play => if (search.*) |*q| if (q.hits.items.len > 0) {
            player.go(q.hits.items[q.at]);
            close(search);
        },
        .cancel => close(search),
    }
    return false;
}

fn close(search: *?Search) void {
    if (search.*) |*q| q.deinit();
    search.* = null;
}

const OpenError = error{ Missing, NoMusic, Unreadable };
/// What `explain` has to say, with a name in it.
var reason: [1024]u8 = undefined;
var reason_len: usize = 0;

fn because(e: OpenError, comptime format: []const u8, args: anytype) OpenError {
    reason_len = if (std.fmt.bufPrint(&reason, format, args)) |text| text.len else |_| 0;
    return e;
}

fn explain(_: OpenError) []const u8 {
    return if (reason_len > 0) reason[0..reason_len] else "cannot open that";
}

/// (In a window there is less room, and what was asked for is absolute.)
fn shown(path: []const u8) []const u8 {
    return if (gui != null) std.fs.path.basename(path) else path;
}

fn openLibrary(gpa: std.mem.Allocator, io: std.Io, paths: []const [:0]const u8) OpenError!*Library {
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    for (paths) |path| _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch |e| {
        const name = tags.clean(memory.allocator(), shown(path)) catch "it";
        return switch (e) {
            error.FileNotFound => because(error.Missing, "there is no {s}", .{name}),
            else => because(error.Unreadable, "cannot open {s}: {t}", .{ name, e }),
        };
    };
    const library = Library.create(gpa, io, paths) catch |e| return because(error.Unreadable, "cannot look in there: {t}", .{e});
    if (library.tracks.len > 0) return library;
    library.destroy();
    const name = tags.clean(memory.allocator(), shown(paths[0])) catch "it";
    return because(error.NoMusic, "there is no music in {s}", .{name});
}

/// What was open the last time, and which track of it. Null if it is not there any more.
fn resume_(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, before: State) ?struct { *Library, u32 } {
    const paths = arena.alloc([:0]const u8, before.paths.len) catch return null;
    for (paths, before.paths) |*to, from| {
        if (!std.fs.path.isAbsolute(from) or std.mem.findScalar(u8, from, 0) != null) return null;
        to.* = arena.dupeSentinel(u8, from, 0) catch return null;
    }
    if (paths.len == 0) return null;
    const library = openLibrary(gpa, io, paths) catch return null;
    for (library.tracks, 0..) |track, i| if (std.mem.eql(u8, track.path, before.song)) {
        library.first = i;
        return .{ library, @intCast(i) };
    };
    library.destroy();
    return null;
}

fn order(library: *Library, shuffled: bool, repeat: playlist.Repeat, resumed: ?u32, random: *std.Random.DefaultPrng) !playlist.Playlist {
    // A folder begins anywhere with shuffle.
    const any = shuffled and !library.one and resumed == null;
    if (any) library.first = random.random().uintLessThan(usize, library.tracks.len);
    var list: playlist.Playlist = try .init(library.arena.allocator(), library.tracks, library.first, random.random().int(u64));
    list.setShuffled(shuffled);
    list.repeat = repeat;
    return list;
}

/// (If it cannot be written, that is no reason to stop.)
fn remember(gpa: std.mem.Allocator, io: std.Io, file: []const u8, library: *const Library, player: *Player) void {
    state.save(gpa, io, file, .{
        .volume = player.volume,
        .shuffle = player.list.shuffled,
        .repeat = player.list.repeat,
        .paths = @ptrCast(library.paths),
        .song = player.list.current().path,
        .position = if (player.finished) 0 else player.position(),
    }) catch {};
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
        .shuffle => player.setShuffled(!player.list.shuffled),
        .repeat => player.setRepeat(switch (player.list.repeat) {
            .off => .all,
            .all => .one,
            .one => .off,
        }),
        .search => {},
        .quit => return true,
    }
    return false;
}

fn view(player: *Player, library: *const Library, search: ?*const Search) ui.View {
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
        .library = library,
        .search = search,
        .cover = player.cover,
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
    _ = theme;
    _ = ui;
    _ = @import("canvas.zig");
    _ = @import("gui.zig");
    _ = Search;
    _ = state;
    _ = bus;
}
