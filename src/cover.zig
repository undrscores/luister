//! The picture of an album: in the file itself, or beside it in the folder.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const names = [_][]const u8{ "cover", "folder", "front", "album" };
const kinds = [_][]const u8{ ".jpg", ".jpeg", ".png", ".webp" };

pub const Cover = struct {
    /// The .jpg, .png or .webp; empty if there is none.
    bytes: []const u8 = "",
    /// Where others can read it. Empty if nowhere.
    path: []const u8 = "",
    /// The same for the same picture.
    id: u64 = 0,
};

/// `own` is what was in the file. For other programs that is put in `folder`, if there is one.
pub fn find(arena: Allocator, io: Io, song: []const u8, own: []const u8, folder: ?[]const u8) Cover {
    if (own.len > 0) {
        const id = std.hash.Wyhash.hash(0, own);
        return .{ .bytes = own, .id = id, .path = if (folder) |f| share(arena, io, f, own, id) catch "" else "" };
    }
    return beside(arena, io, std.fs.path.dirname(song) orelse return .{}) catch .{};
}

fn beside(arena: Allocator, io: Io, path: []const u8) !Cover {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var best: ?[]const u8 = null;
    var rank: usize = names.len;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const end = std.fs.path.extension(entry.name);
        for (kinds) |kind| {
            if (std.ascii.eqlIgnoreCase(end, kind)) break;
        } else continue;
        for (names[0..rank], 0..) |name, i| if (std.ascii.eqlIgnoreCase(std.fs.path.stem(entry.name), name)) {
            best = try arena.dupe(u8, entry.name);
            rank = i;
            break;
        };
    }
    const bytes = try dir.readFileAlloc(io, best orelse return .{}, arena, .limited(64 << 20));
    return .{ .bytes = bytes, .id = std.hash.Wyhash.hash(0, bytes), .path = try std.fs.path.join(arena, &.{ path, best.? }) };
}

/// In a file whose name is that of this luister and this picture.
fn share(arena: Allocator, io: Io, folder: []const u8, bytes: []const u8, id: u64) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const pid = std.os.linux.getpid();
    const path = try std.fmt.allocPrint(arena, "{s}/{d}-{x}", .{ folder, pid, id });
    if (cwd.access(io, path, .{})) |_| return path else |_| {}
    try cwd.createDirPath(io, folder);
    clear(io, folder);
    try cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
    return path;
}

/// Takes away what this luister put there.
pub fn clear(io: Io, folder: []const u8) void {
    var dir = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var buffer: [24]u8 = undefined;
    const mine = std.fmt.bufPrint(&buffer, "{d}-", .{std.os.linux.getpid()}) catch unreachable;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, mine)) dir.deleteFile(io, entry.name) catch {};
    }
}
