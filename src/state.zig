//! What is remembered for the next time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Repeat = @import("playlist.zig").Repeat;

pub const State = struct {
    volume: u8 = 100,
    shuffle: bool = false,
    repeat: Repeat = .off,
    /// What was opened, and which song of it, and where in that.
    paths: []const []const u8 = &.{},
    song: []const u8 = "",
    position: f64 = 0,
};

/// The file, or null if there is no place for it.
pub fn file(arena: Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("XDG_STATE_HOME")) |dir| if (std.fs.path.isAbsolute(dir)) {
        return std.fs.path.join(arena, &.{ dir, "luister", "state.json" }) catch null;
    };
    const home = env.get("HOME") orelse return null;
    return std.fs.path.join(arena, &.{ home, ".local/state/luister/state.json" }) catch null;
}

/// What is not there, or damaged, is as if it is the first time.
pub fn load(arena: Allocator, io: Io, path: []const u8) State {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch return .{};
    var state = parse(arena, text) orelse return .{};
    state.volume = @min(state.volume, 100);
    if (!std.math.isFinite(state.position) or state.position < 0) state.position = 0;
    return state;
}

fn parse(arena: Allocator, text: []const u8) ?State {
    return std.json.parseFromSliceLeaky(State, arena, text, .{ .ignore_unknown_fields = true }) catch null;
}

/// All of it or nothing: another file, that then takes its place.
pub fn save(gpa: Allocator, io: Io, path: []const u8, state: State) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try std.json.Stringify.valueAlloc(a, state, .{ .whitespace = .indent_1 });
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    const new = try std.fmt.allocPrint(a, "{s}.{d}", .{ path, std.os.linux.getpid() });
    errdefer cwd.deleteFile(io, new) catch {};
    try cwd.writeFile(io, .{ .sub_path = new, .data = text });
    try cwd.rename(new, cwd, path, io);
}

test "state" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Names of files may be any bytes.
    const state: State = .{ .volume = 40, .repeat = .one, .paths = &.{ "/a\xff", "/é" }, .song = "/a\xff/b", .position = 12.5 };
    const text = try std.json.Stringify.valueAlloc(a, state, .{});
    try std.testing.expectEqualDeep(state, parse(a, text).?);
    try std.testing.expectEqual(null, parse(a, text[0 .. text.len / 2]));
    try std.testing.expectEqual(40, parse(a, "{\"volume\":40,\"new\":1}").?.volume);
}
