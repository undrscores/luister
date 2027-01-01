//! The colors, for the window and the terminal: those of oblong, unless `luister/config` in ~/.config or else /etc/xdg
//! has others:
//!
//!     accent = #d97757

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

// Pixels are 0x00RRGGBB. They change only at the start.
pub var background: u32 = 0x000000;
pub var text: u32 = 0xd4d4d4;
pub var dim: u32 = 0x737373;
pub var accent: u32 = 0xd97757;
pub var line: u32 = 0x2b2b2b;

/// The first file found counts: your own goes over the system's.
pub fn load(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !void {
    if (env.get("XDG_CONFIG_HOME")) |dir| {
        if (try read(arena, io, dir)) return;
    } else if (env.get("HOME")) |home| {
        if (try read(arena, io, try std.fs.path.join(arena, &.{ home, ".config" }))) return;
    }
    var dirs = std.mem.tokenizeScalar(u8, env.get("XDG_CONFIG_DIRS") orelse "/etc/xdg", ':');
    while (dirs.next()) |dir| if (try read(arena, io, dir)) return;
}

fn read(arena: Allocator, io: Io, dir: []const u8) !bool {
    const path = try std.fs.path.join(arena, &.{ dir, "luister", "config" });
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch return false;
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    while (lines.next()) |all| if (!set(all)) {
        std.debug.print("luister: config: do not understand \"{s}\"\n", .{all});
    };
    return true;
}

/// One line of the file. False: it is not understood.
fn set(all: []const u8) bool {
    const s = std.mem.trim(u8, all, " \t");
    if (s.len == 0 or s[0] == '#') return true;
    const middle = std.mem.indexOfScalar(u8, s, '=') orelse return false;
    const key = std.mem.trim(u8, s[0..middle], " \t");
    var words = std.mem.tokenizeAny(u8, s[middle + 1 ..], " \t");
    const color = parse(words.next() orelse return false) orelse return false;
    // (After it only a remark.)
    if (words.next()) |more| if (more[0] != '#') return false;
    inline for (.{ "background", "text", "dim", "accent", "line" }) |name| {
        if (std.mem.eql(u8, key, name)) {
            @field(@This(), name) = color;
            return true;
        }
    }
    return false;
}

/// `#d97757`, or without the #.
fn parse(s: []const u8) ?u32 {
    const digits = if (s[0] == '#') s[1..] else s;
    if (digits.len != 6) return null;
    for (digits) |digit| if (!std.ascii.isHex(digit)) return null;
    return std.fmt.parseInt(u32, digits, 16) catch null;
}

test "config" {
    const before = accent;
    defer accent = before;
    for ([_][]const u8{ "", "# mine", "accent = #010203", "  accent=0A0b0C # no" }) |s| try std.testing.expect(set(s));
    try std.testing.expectEqual(0x0a0b0c, accent);
    for ([_][]const u8{ "accent", "accent =", "accent = #12345", "accent = +12345", "accent = #123456 7", "acent = #123456" }) |s| {
        try std.testing.expect(!set(s));
    }
    try std.testing.expectEqual(0x0a0b0c, accent);
}
