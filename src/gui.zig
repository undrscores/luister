//! The window: what is in it, and what the mouse and the keys do.

const std = @import("std");
const c = @import("c");
const Canvas = @import("canvas.zig").Canvas;
const Style = @import("canvas.zig").Style;
const ui = @import("ui.zig");
const wayland = @import("wayland.zig");
const View = ui.View;

// Those of oblong.
const black = 0x000000;
const white = 0xd4d4d4;
const dim = 0x737373;
const accent = 0xd97757;
const line = 0x2b2b2b;

// In pixels of a monitor at 100%.
const margin = 16;
const row_height = 28;

pub const Order = union(enum) {
    key: ui.Key,
    /// In seconds.
    seek: f64,
    volume: i32,
    /// A place in the list.
    song: usize,
};

const What = union(enum) { key: ui.Key, seek, volume, scroll, song: usize };

const Box = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    fn has(self: Box, x: f32, y: f32) bool {
        const left: f32 = @floatFromInt(self.x);
        const top: f32 = @floatFromInt(self.y);
        return x >= left and y >= top and x < left + @as(f32, @floatFromInt(self.w)) and y < top + @as(f32, @floatFromInt(self.h));
    }

    /// Where along it, from 0 to 1.
    fn part(self: Box, x: f32) f64 {
        return std.math.clamp((x - @as(f32, @floatFromInt(self.x))) / @as(f32, @floatFromInt(@max(self.w, 1))), 0, 1);
    }
};

/// What the mouse holds.
const Drag = union(enum) {
    /// It goes there when it is let go.
    seek: struct { part: f64, at: usize },
    volume,
    /// How far from the top of the handle.
    scroll: f32,
};

pub const Gui = struct {
    window: wayland.Window = .{},
    page: Page,
    /// What is on the screen.
    shown: ?u64 = null,
    title: [256]u8 = undefined,
    title_len: usize = 0,

    /// `self` must not move after this.
    pub fn init(self: *Gui, gpa: std.mem.Allocator) !void {
        self.* = .{ .page = .{ .canvas = .init(gpa) } };
        errdefer self.page.deinit();
        try self.window.init(560, 640);
    }

    pub fn deinit(self: *Gui) void {
        self.page.deinit();
        self.window.deinit();
    }

    pub fn show(self: *Gui, view: View) !void {
        var buffer: [200]u8 = undefined;
        self.rename(if (view.artist.len > 0)
            std.fmt.bufPrint(&buffer, "{s} - {s}", .{ view.artist, view.title }) catch view.title
        else
            view.title);
        self.resize();
        try self.page.layout(view);
        try self.draw();
    }

    fn resize(self: *Gui) void {
        self.page.w = @intCast(self.window.bufferWidth());
        self.page.h = @intCast(self.window.bufferHeight());
        self.page.scale = self.window.scale();
    }

    fn rename(self: *Gui, title: []const u8) void {
        if (title.len >= self.title.len or title.len == 0) return;
        if (std.mem.eql(u8, title, self.title[0..self.title_len])) return;
        @memcpy(self.title[0..title.len], title);
        self.title[title.len] = 0;
        self.title_len = title.len;
        self.window.setTitle(self.title[0..title.len :0]);
    }

    /// Only if it looks different, and the screen is done with the one before.
    fn draw(self: *Gui) !void {
        if (self.window.frame_pending) return;
        var h = std.hash.Wyhash.init(self.page.canvas.hash());
        std.hash.autoHash(&h, [_]i32{ self.page.w, self.page.h, self.window.width, self.window.height });
        const hash = h.final();
        if (hash == self.shown) return;
        const buffer = try self.window.acquireBuffer() orelse return;
        self.page.canvas.draw(buffer.pixels, buffer.width, buffer.height, black);
        self.window.present(buffer);
        self.shown = hash;
    }

    pub fn next(self: *Gui) ?Order {
        while (self.window.nextEvent()) |event| if (self.page.handle(event)) |order| return order;
        return null;
    }

    /// Only says something, until the window is closed.
    pub fn notice(self: *Gui, text: []const u8) !void {
        while (true) {
            self.resize();
            try self.page.say(text);
            try self.draw();
            const timeout = try self.window.prepare(-1);
            var fds = [_]std.posix.pollfd{.{ .fd = self.window.fd(), .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.posix.poll(&fds, timeout) catch {};
            try self.window.finish(fds[0].revents != 0);
            while (self.next()) |order| if (order == .key and order.key == .quit) return;
        }
    }
};

const Page = struct {
    canvas: Canvas,
    w: i32 = 0,
    h: i32 = 0,
    scale: f32 = 1,
    /// Where the mouse is.
    x: f32 = -1,
    y: f32 = -1,
    drag: ?Drag = null,
    targets: [128]struct { box: Box, what: What } = undefined,
    target_count: usize = 0,

    /// How far down the list is, in pixels of a monitor at 100%.
    scroll: f32 = 0,
    /// The song that it last went to.
    followed: ?usize = null,
    // From the last layout.
    list: Box = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    songs: usize = 0,
    at: usize = 0,
    duration: ?f64 = null,
    volume: f32 = 0,
    /// Less than a step of the wheel.
    turned: f32 = 0,
    buffers: [3][24]u8 = undefined,
    numbers: [96][24]u8 = undefined,

    fn deinit(self: *Page) void {
        self.canvas.deinit();
    }

    fn u(self: *const Page, n: f32) i32 {
        return @round(n * self.scale);
    }

    fn style(self: *const Page, color: u32) Style {
        return .{ .size = @max(self.u(14), 1), .color = color };
    }

    fn thin(self: *const Page) i32 {
        return @max(self.u(1), 1);
    }

    fn target(self: *Page, box: Box, what: What) void {
        if (self.target_count == self.targets.len) return;
        self.targets[self.target_count] = .{ .box = box, .what = what };
        self.target_count += 1;
    }

    /// Under the mouse.
    fn hot(self: *const Page, box: Box) bool {
        return self.drag == null and box.has(self.x, self.y);
    }

    fn begin(self: *Page) void {
        self.canvas.clear();
        self.target_count = 0;
    }

    fn say(self: *Page, text: []const u8) !void {
        self.begin();
        const width = self.w - 2 * self.u(margin);
        const s = std.mem.trim(u8, text, " \n");
        const used = @min(self.canvas.widthOf(self.style(dim), s), width);
        _ = try self.canvas.text(@divTrunc(self.w - used, 2), 0, self.h, width, self.style(dim), s);
    }

    fn layout(self: *Page, v: View) !void {
        self.begin();
        self.songs = v.order.len;
        self.at = v.at;
        self.duration = v.duration;
        self.volume = @floatFromInt(v.volume);
        if (self.drag) |d| if (d == .seek and (d.seek.at != v.at or v.duration == null)) {
            self.drag = null; // another song meanwhile
        };
        const x = self.u(margin);
        const width = self.w - 2 * x;
        if (width <= 0) return;
        const top = self.u(154);
        try self.queue(v, top);

        // (The list goes under this.)
        try self.canvas.rect(0, 0, self.w, top, black);
        try self.canvas.rect(0, top - self.thin(), self.w, self.thin(), line);
        _ = try self.canvas.text(x, self.u(12), self.u(28), width, .{ .size = @max(self.u(20), 1), .bold = true, .color = white }, v.title);
        const second = self.u(42);
        if (v.message.len > 0) {
            _ = try self.canvas.text(x, second, self.u(22), width, self.style(accent), v.message);
        } else {
            var used = try self.canvas.text(x, second, self.u(22), width, self.style(dim), v.artist);
            if (v.album.len > 0) {
                if (used > 0) used += try self.canvas.text(x + used, second, self.u(22), width - used, self.style(dim), " · ");
                _ = try self.canvas.text(x + used, second, self.u(22), width - used, self.style(dim), v.album);
            }
        }
        try self.progress(v, x, self.u(74), width);
        try self.buttons(v, x, self.u(106), width);
    }

    fn progress(self: *Page, v: View, x: i32, y: i32, width: i32) !void {
        const h = self.u(24);
        const place = if (self.drag) |d| (if (d == .seek) d.seek.part * v.duration.? else v.position) else v.position;
        const now = ui.time(&self.buffers[0], place);
        const all = if (v.duration) |d| ui.time(&self.buffers[1], d) else "?:??";
        const now_width = self.canvas.widthOf(self.style(white), now);
        const all_width = self.canvas.widthOf(self.style(dim), all);
        // The same room on both sides, so that the bar stays where it is.
        const side = @max(now_width, all_width) + self.u(12);
        _ = try self.canvas.text(x, y, h, width, self.style(white), now);
        if (width < 2 * side + self.u(24)) return;
        _ = try self.canvas.text(x + width - all_width, y, h, width, self.style(dim), all);
        const box: Box = .{ .x = x + side, .y = y, .w = width - 2 * side, .h = h };
        const held = if (self.drag) |d| d == .seek else false;
        if (v.duration) |d| {
            self.target(box, .seek);
            try self.slider(box, std.math.clamp(place / d, 0, 1), accent, held or self.hot(box));
        } else try self.slider(box, 0, accent, false);
    }

    fn slider(self: *Page, box: Box, part: f64, color: u32, lit: bool) !void {
        const thick = @max(self.u(3), 1);
        const y = box.y + @divTrunc(box.h - thick, 2);
        const done: i32 = @round(part * @as(f64, @floatFromInt(box.w)));
        try self.canvas.rect(box.x, y, box.w, thick, line);
        try self.canvas.rect(box.x, y, done, thick, color);
        const knob = @max(self.u(4), 1);
        const tall = self.u(14);
        try self.canvas.rect(
            std.math.clamp(box.x + done - @divTrunc(knob, 2), box.x, @max(box.x + box.w - knob, box.x)),
            box.y + @divTrunc(box.h - tall, 2),
            knob,
            tall,
            if (lit) white else color,
        );
    }

    fn buttons(self: *Page, v: View, x: i32, y: i32, width: i32) !void {
        const size = self.u(32);
        const gap = self.u(6);
        for ([_]ui.Key{ .previous, .toggle, .next }, 0..) |key, i| {
            const box: Box = .{ .x = x + @as(i32, @intCast(i)) * (size + gap), .y = y, .w = size, .h = size };
            self.target(box, .{ .key = key });
            const t = self.thin();
            try self.canvas.rect(box.x, box.y, size, size, line);
            if (!self.hot(box)) try self.canvas.rect(box.x + t, box.y + t, size - 2 * t, size - 2 * t, black);
            try self.icon(box, key, v.playing);
        }

        // From the right, as far as there is room.
        const least = x + 3 * (size + gap) + self.u(8);
        var right = x + width;
        const percent = if (v.muted) "muted" else std.fmt.bufPrint(&self.buffers[2], "{d}%", .{v.volume}) catch unreachable;
        const room = self.widest(&.{ "100%", "muted" });
        if (right - room < least) return;
        const label: Box = .{ .x = right - room, .y = y, .w = room, .h = size };
        self.target(label, .{ .key = .mute });
        const wide = self.canvas.widthOf(self.style(white), percent);
        _ = try self.canvas.text(right - wide, y, size, room, self.style(if (v.muted) accent else if (self.hot(label)) white else dim), percent);
        right = label.x - self.u(10);
        const bar: Box = .{ .x = right - self.u(80), .y = y, .w = self.u(80), .h = size };
        if (bar.x < least) return;
        self.target(bar, .volume);
        const held = if (self.drag) |d| d == .volume else false;
        try self.slider(bar, if (v.muted) 0 else @as(f64, @floatFromInt(v.volume)) / 100, dim, held or self.hot(bar));
        right = bar.x - self.u(18);

        const repeats = [_][]const u8{ "repeat off", "repeat all", "repeat one" };
        for ([_]struct { ui.Key, []const u8, i32, bool }{
            .{ .repeat, repeats[@backingInt(v.repeat)], self.widest(&repeats), v.repeat != .off },
            .{ .shuffle, "shuffle", self.widest(&.{"shuffle"}), v.shuffled },
        }) |item| {
            const key, const text, const w, const on = item;
            const box: Box = .{ .x = right - w, .y = y, .w = w, .h = size };
            if (box.x < least) return;
            self.target(box, .{ .key = key });
            _ = try self.canvas.text(box.x, y, size, w, self.style(if (on) accent else if (self.hot(box)) white else dim), text);
            right = box.x - self.u(18);
        }
    }

    fn widest(self: *Page, texts: []const []const u8) i32 {
        var width: i32 = 0;
        for (texts) |text| width = @max(width, self.canvas.widthOf(self.style(white), text));
        return width;
    }

    fn icon(self: *Page, box: Box, key: ui.Key, playing: bool) !void {
        const tall = self.u(12);
        const x = box.x + @divTrunc(box.w - tall, 2);
        const y = box.y + @divTrunc(box.h - tall, 2);
        const post = @max(self.u(2), 1);
        switch (key) {
            .previous => {
                try self.canvas.rect(x, y, post, tall, white);
                try self.canvas.triangle(x + post, y, tall - post, tall, true, white);
            },
            .next => {
                try self.canvas.triangle(x, y, tall - post, tall, false, white);
                try self.canvas.rect(x + tall - post, y, post, tall, white);
            },
            else => if (playing) {
                const thick = @max(self.u(4), 1);
                try self.canvas.rect(x, y, thick, tall, white);
                try self.canvas.rect(x + tall - thick, y, thick, tall, white);
            } else try self.canvas.triangle(x + self.u(1), y, tall, tall, false, white),
        }
    }

    /// How far it can go down.
    fn most(self: *const Page) f32 {
        const all = @as(f32, @floatFromInt(self.songs)) * row_height;
        return @max(all - @as(f32, @floatFromInt(self.list.h)) / self.scale, 0);
    }

    fn queue(self: *Page, v: View, top: i32) !void {
        self.list = .{ .x = 0, .y = top, .w = self.w, .h = @max(self.h - top, 0) };
        if (self.list.h == 0) return;
        const view_height = @as(f32, @floatFromInt(self.list.h)) / self.scale;
        if (self.followed != v.at) {
            const y = @as(f32, @floatFromInt(v.at)) * row_height;
            if (y < self.scroll or y + row_height > self.scroll + view_height) self.scroll = y - (view_height - row_height) / 2;
            self.followed = v.at;
        }
        self.scroll = std.math.clamp(self.scroll, 0, self.most());

        // The handle at the side. Its target comes first: it is over the songs.
        var side = self.u(margin);
        if (self.most() > 0) {
            const knob = self.scrollHandle();
            const box: Box = .{ .x = self.w - self.u(14), .y = top, .w = self.u(14), .h = self.list.h };
            self.target(box, .scroll);
            const held = if (self.drag) |d| d == .scroll else false;
            try self.canvas.rect(self.w - self.u(9), knob.y, self.u(4), knob.h, if (held or self.hot(box)) dim else line);
            side = self.u(20);
        }

        const x = self.u(margin);
        const first: usize = @trunc(self.scroll / row_height);
        var digits: [24]u8 = undefined;
        const last = std.fmt.bufPrint(&digits, "{d}", .{v.order.len}) catch unreachable;
        const column = self.canvas.widthOf(self.style(dim), last);
        for (v.order[first..], first.., 0..) |track, place, i| {
            if (i == self.numbers.len) break;
            const y = top + self.u(@as(f32, @floatFromInt(place)) * row_height - self.scroll);
            const end = top + self.u(@as(f32, @floatFromInt(place + 1)) * row_height - self.scroll);
            if (y >= self.h) break;
            const box: Box = .{ .x = 0, .y = @max(y, top), .w = self.w - (if (self.most() > 0) self.u(14) else 0), .h = end - @max(y, top) };
            self.target(box, .{ .song = place });
            if (self.hot(box)) try self.canvas.rect(0, y, box.w, end - y, line);
            const now = place == v.at;
            const number = std.fmt.bufPrint(&self.numbers[i], "{d}", .{place + 1}) catch unreachable;
            const used = self.canvas.widthOf(self.style(dim), number);
            _ = try self.canvas.text(x + column - used, y, end - y, column, self.style(if (now) accent else dim), number);
            const name = x + column + self.u(12);
            _ = try self.canvas.text(name, y, end - y, self.w - side - name, self.style(if (now) accent else white), v.queue[track]);
        }
    }

    fn scrollHandle(self: *const Page) struct { y: i32, h: i32 } {
        const room: f32 = @floatFromInt(self.list.h);
        const all = @as(f32, @floatFromInt(self.songs)) * row_height * self.scale;
        const h = std.math.clamp(room * room / all, @min(24 * self.scale, room), room);
        const part = if (self.most() > 0) self.scroll / self.most() else 0;
        return .{ .y = self.list.y + @as(i32, @round((room - h) * part)), .h = @round(h) };
    }

    fn under(self: *const Page) ?What {
        return if (self.find()) |t| t.what else null;
    }

    fn find(self: *const Page) ?struct { box: Box, what: What } {
        for (self.targets[0..self.target_count]) |t| if (t.box.has(self.x, self.y)) return .{ .box = t.box, .what = t.what };
        return null;
    }

    fn boxOf(self: *const Page, what: std.meta.Tag(What)) ?Box {
        for (self.targets[0..self.target_count]) |t| if (t.what == what) return t.box;
        return null;
    }

    fn handle(self: *Page, event: wayland.Event) ?Order {
        switch (event) {
            .close => return .{ .key = .quit },
            .resize => {},
            .key => |k| {
                const key = keyOf(k.sym) orelse return null;
                // Held down, these would only go on and off.
                if (k.repeated) switch (key) {
                    .toggle, .mute, .shuffle, .repeat, .quit => return null,
                    else => {},
                };
                return .{ .key = key };
            },
            .motion => |m| {
                self.x = m.x;
                self.y = m.y;
                return self.pull();
            },
            .leave => {
                self.x = -1;
                self.y = -1;
            },
            .button => |b| {
                if (!b.pressed) {
                    const held = self.drag orelse return null;
                    self.drag = null;
                    if (held != .seek) return null;
                    // (To the very end would be the next song.)
                    const all = self.duration orelse return null;
                    return .{ .seek = @min(held.seek.part * all, @max(all - 1, 0)) };
                }
                const hit = self.find() orelse return null;
                switch (hit.what) {
                    .key => |key| return .{ .key = key },
                    .song => |place| return .{ .song = place },
                    .seek => self.drag = .{ .seek = .{ .part = 0, .at = self.at } },
                    .volume => self.drag = .volume,
                    .scroll => {
                        const now = self.scrollHandle();
                        const from = self.y - @as(f32, @floatFromInt(now.y));
                        const h: f32 = @floatFromInt(now.h);
                        // Beside the handle: its middle comes there.
                        self.drag = .{ .scroll = if (from >= 0 and from < h) from else h / 2 };
                    },
                }
                return self.pull();
            },
            .scroll => |s| {
                const what = self.under() orelse return null;
                switch (what) {
                    .song, .scroll => {
                        self.scroll += if (s.finger) s.dy / self.scale else s.steps * 3 * row_height;
                        self.scroll = std.math.clamp(self.scroll, 0, self.most());
                    },
                    .volume => return self.turn(s),
                    .key => |key| if (key == .mute) return self.turn(s),
                    .seek => {},
                }
            },
        }
        return null;
    }

    fn turn(self: *Page, s: @FieldType(wayland.Event, "scroll")) ?Order {
        self.turned -= if (s.finger) s.dy / self.scale / 3 else s.steps * 5;
        const whole = @trunc(self.turned);
        if (whole == 0) return null;
        self.turned -= whole;
        self.volume = std.math.clamp(self.volume + whole, 0, 100);
        return .{ .volume = @round(self.volume) };
    }

    /// The mouse moved with something in its hand.
    fn pull(self: *Page) ?Order {
        if (self.drag) |*held| switch (held.*) {
            .seek => |*s| if (self.boxOf(.seek)) |box| {
                s.part = box.part(self.x);
            },
            .volume => if (self.boxOf(.volume)) |box| return .{ .volume = @round(box.part(self.x) * 100) },
            .scroll => |from| {
                const room: f32 = @floatFromInt(self.list.h - self.scrollHandle().h);
                if (room <= 0) return null;
                const y = self.y - from - @as(f32, @floatFromInt(self.list.y));
                self.scroll = std.math.clamp(y / room, 0, 1) * self.most();
            },
        };
        return null;
    }
};

fn keyOf(sym: u32) ?ui.Key {
    return switch (sym) {
        c.XKB_KEY_space => .toggle,
        c.XKB_KEY_h, c.XKB_KEY_Left => .back,
        c.XKB_KEY_l, c.XKB_KEY_Right => .forward,
        c.XKB_KEY_j, c.XKB_KEY_Down => .next,
        c.XKB_KEY_k, c.XKB_KEY_Up => .previous,
        c.XKB_KEY_plus, c.XKB_KEY_equal, c.XKB_KEY_KP_Add => .louder,
        c.XKB_KEY_minus, c.XKB_KEY_KP_Subtract => .softer,
        c.XKB_KEY_m => .mute,
        c.XKB_KEY_s => .shuffle,
        c.XKB_KEY_r => .repeat,
        c.XKB_KEY_q, c.XKB_KEY_Escape => .quit,
        else => null,
    };
}

const sample: View = .{
    .title = "日本語 title that is rather long",
    .artist = "Artist",
    .album = "Album",
    .status = "playing",
    .playing = true,
    .message = "",
    .position = 50,
    .duration = 200,
    .volume = 50,
    .muted = false,
    .shuffled = true,
    .repeat = .all,
    .queue = &@as([100][]const u8, @splat("song")),
    .order = &order: {
        var order: [100]u32 = undefined;
        for (&order, 0..) |*o, i| o.* = i;
        const done = order;
        break :order done;
    },
    .at = 50,
};

fn click(page: *Page, x: f32, y: f32) ?Order {
    _ = page.handle(.{ .motion = .{ .x = x, .y = y } });
    return page.handle(.{ .button = .{ .pressed = true } });
}

test "the mouse" {
    var page: Page = .{ .canvas = .init(std.testing.allocator), .w = 560, .h = 640 };
    defer page.deinit();
    try page.layout(sample);
    try std.testing.expectEqual(Order{ .key = .toggle }, click(&page, 70, 120));
    // The song that plays is in the middle of the list.
    try std.testing.expectEqual(Order{ .song = 50 }, click(&page, 100, 154 + 486 / 2));

    // It seeks when the button is let go.
    const bar = page.boxOf(.seek).?;
    try std.testing.expectEqual(null, click(&page, @floatFromInt(bar.x + @divExact(bar.w, 2)), 86));
    try std.testing.expectEqual(Order{ .seek = 100 }, page.handle(.{ .button = .{ .pressed = false } }));
    // Not when another song began meanwhile.
    _ = click(&page, @floatFromInt(bar.x), 86);
    var other = sample;
    other.at = 51;
    try page.layout(other);
    try std.testing.expectEqual(null, page.handle(.{ .button = .{ .pressed = false } }));

    // The side of the list: down to its end.
    _ = click(&page, 555, 639);
    _ = page.handle(.{ .motion = .{ .x = 555, .y = 2000 } });
    try std.testing.expectEqual(page.most(), page.scroll);
    _ = page.handle(.{ .button = .{ .pressed = false } });
    try page.layout(other);
    try std.testing.expectEqual(Order{ .song = 99 }, click(&page, 100, 630));

    const volume = page.boxOf(.volume).?;
    _ = page.handle(.{ .motion = .{ .x = @floatFromInt(volume.x + 1), .y = 120 } });
    try std.testing.expectEqual(Order{ .volume = 45 }, page.handle(.{ .scroll = .{ .dy = 15, .steps = 1, .finger = false } }));
}

test "any size of window" {
    var page: Page = .{ .canvas = .init(std.testing.allocator) };
    defer page.deinit();
    var view = sample;
    for ([_]f32{ 0.3, 1, 1.25, 3 }) |scale| for (0..40) |w| for (0..40) |h| {
        page.scale = scale;
        page.w = @intCast(w * 23 + 1);
        page.h = @intCast(h * 31 + 1);
        view.duration = if (w % 2 == 0) 200 else null;
        view.at = h;
        try page.layout(view);
        try page.say("there is nothing");
    };
}
