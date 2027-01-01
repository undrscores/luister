//! What is drawn in the window: first a list of rectangles, triangles and texts, and only if that is different from what
//! is there, the pixels.

const std = @import("std");
const c = @import("c");

pub const Style = struct { size: i32, bold: bool = false, color: u32 };

const Op = union(enum) {
    rect: struct { x: i32, y: i32, w: i32, h: i32, color: u32 },
    /// Points to the right, or to the left.
    triangle: struct { x: i32, y: i32, w: i32, h: i32, left: bool, color: u32 },
    /// `id` is the same for the same picture.
    image: struct { x: i32, y: i32, w: i32, h: i32, id: u64, pixels: [*]const u32 },
    /// `y` is the line that the letters stand on.
    text: struct { x: i32, y: i32, size: i32, bold: bool, color: u32, s: []const u8 },
};

pub const Canvas = struct {
    gpa: std.mem.Allocator,
    ops: std.ArrayList(Op) = .empty,
    fonts: Fonts,

    pub fn init(gpa: std.mem.Allocator) Canvas {
        return .{ .gpa = gpa, .fonts = .init(gpa) };
    }

    pub fn deinit(self: *Canvas) void {
        self.ops.deinit(self.gpa);
        self.fonts.deinit();
    }

    pub fn clear(self: *Canvas) void {
        self.ops.clearRetainingCapacity();
        self.fonts.trim();
    }

    pub fn rect(self: *Canvas, x: i32, y: i32, w: i32, h: i32, color: u32) !void {
        if (w > 0 and h > 0) try self.ops.append(self.gpa, .{ .rect = .{ .x = x, .y = y, .w = w, .h = h, .color = color } });
    }

    pub fn triangle(self: *Canvas, x: i32, y: i32, w: i32, h: i32, left: bool, color: u32) !void {
        try self.ops.append(self.gpa, .{ .triangle = .{ .x = x, .y = y, .w = w, .h = h, .left = left, .color = color } });
    }

    /// `pixels` are as many as the size says, and have to stay until it is drawn.
    pub fn image(self: *Canvas, x: i32, y: i32, w: i32, h: i32, id: u64, pixels: []const u32) !void {
        std.debug.assert(pixels.len >= @as(usize, @intCast(w)) * @as(usize, @intCast(h)));
        try self.ops.append(self.gpa, .{ .image = .{ .x = x, .y = y, .w = w, .h = h, .id = id, .pixels = pixels.ptr } });
    }

    /// In the middle of `h`, and at most `width` wide, with … where something is left out. Returns how wide it is.
    /// `s` has to stay until it is drawn.
    pub fn text(self: *Canvas, x: i32, y: i32, h: i32, width: i32, style: Style, s: []const u8) !i32 {
        // (Letters without a tail are about 0.72 of the size high.)
        const line = y + @divTrunc(h * 100 + style.size * 72, 200);
        const all = self.fonts.measure(s, style, std.math.maxInt(i32));
        if (all.width <= width) {
            try self.letters(x, line, style, s);
            return all.width;
        }
        const dots = self.fonts.measure("…", style, std.math.maxInt(i32)).width;
        if (dots > width) return 0;
        const part = self.fonts.measure(s, style, width - dots);
        try self.letters(x, line, style, s[0..part.bytes]);
        try self.letters(x + part.width, line, style, "…");
        return part.width + dots;
    }

    fn letters(self: *Canvas, x: i32, y: i32, style: Style, s: []const u8) !void {
        try self.ops.append(self.gpa, .{ .text = .{
            .x = x,
            .y = y,
            .size = style.size,
            .bold = style.bold,
            .color = style.color,
            .s = s,
        } });
    }

    pub fn widthOf(self: *Canvas, style: Style, s: []const u8) i32 {
        return self.fonts.measure(s, style, std.math.maxInt(i32)).width;
    }

    /// The same for what looks the same.
    pub fn hash(self: *const Canvas) u64 {
        var h = std.hash.Wyhash.init(0);
        for (self.ops.items) |op| switch (op) {
            // (Not where its pixels are.)
            .image => |p| std.hash.autoHash(&h, .{ p.x, p.y, p.w, p.h, p.id }),
            inline else => |what, tag| {
                std.hash.autoHash(&h, tag);
                std.hash.autoHashStrat(&h, what, .Deep);
            },
        };
        return h.final();
    }

    pub fn draw(self: *Canvas, pixels: []u32, width: usize, height: usize, background: u32) void {
        @memset(pixels, background);
        const target: Target = .{ .pixels = pixels, .w = @intCast(width), .h = @intCast(height) };
        for (self.ops.items) |op| switch (op) {
            .rect => |r| target.rect(r.x, r.y, r.w, r.h, r.color),
            .triangle => |t| target.triangle(t.x, t.y, t.w, t.h, t.left, t.color),
            .image => |p| target.image(p.x, p.y, p.w, p.h, p.pixels),
            .text => |t| {
                var pen: f32 = @floatFromInt(t.x);
                var chars: Chars = .{ .s = t.s };
                while (chars.next()) |char| {
                    const g = self.fonts.glyph(char, t.size, t.bold);
                    target.glyph(g, @as(i32, @round(pen)) + g.left, t.y - g.top, t.color);
                    pen += g.advance;
                }
            },
        };
    }
};

/// Pixels are 0x00RRGGBB. What is outside is left out.
const Target = struct {
    pixels: []u32,
    w: i32,
    h: i32,

    fn rect(self: Target, x: i32, y: i32, w: i32, h: i32, color: u32) void {
        const left = @max(x, 0);
        const right = @min(x + w, self.w);
        if (left >= right) return;
        var row = @max(y, 0);
        while (row < @min(y + h, self.h)) : (row += 1) {
            const begin: usize = @intCast(row * self.w + left);
            @memset(self.pixels[begin..][0..@intCast(right - left)], color);
        }
    }

    fn image(self: Target, x: i32, y: i32, w: i32, h: i32, pixels: [*]const u32) void {
        const left = @max(x, 0);
        const right = @min(x + w, self.w);
        if (left >= right) return;
        const len: usize = @intCast(right - left);
        var row = @max(y, 0);
        while (row < @min(y + h, self.h)) : (row += 1) {
            const from: usize = @intCast((row - y) * w + left - x);
            @memcpy(self.pixels[@intCast(row * self.w + left)..][0..len], pixels[from..][0..len]);
        }
    }

    fn blend(self: Target, x: i32, y: i32, color: u32, cover: u32) void {
        if (x < 0 or y < 0 or x >= self.w or y >= self.h or cover == 0) return;
        const p = &self.pixels[@intCast(y * self.w + x)];
        var out: u32 = 0;
        for ([_]u5{ 0, 8, 16 }) |shift| {
            const old = p.* >> shift & 0xff;
            const new = color >> shift & 0xff;
            out |= (old * (255 - cover) + new * cover + 127) / 255 << shift;
        }
        p.* = out;
    }

    fn triangle(self: Target, x: i32, y: i32, w: i32, h: i32, left: bool, color: u32) void {
        const parts = 4; // of a pixel, in both directions
        var row: i32 = 0;
        while (row < h) : (row += 1) {
            var col: i32 = 0;
            while (col < w) : (col += 1) {
                var hits: u32 = 0;
                for (0..parts) |i| for (0..parts) |j| {
                    const px = @as(f32, @floatFromInt(col)) + (@as(f32, @floatFromInt(i)) + 0.5) / parts;
                    const py = @as(f32, @floatFromInt(row)) + (@as(f32, @floatFromInt(j)) + 0.5) / parts;
                    const along = px / @as(f32, @floatFromInt(w));
                    const off = @abs(py / @as(f32, @floatFromInt(h)) * 2 - 1);
                    if (off <= if (left) along else 1 - along) hits += 1;
                };
                self.blend(x + col, y + row, color, hits * 255 / (parts * parts));
            }
        }
    }

    fn glyph(self: Target, g: Glyph, x: i32, y: i32, color: u32) void {
        for (0..g.h) |row| for (0..g.w) |col| {
            self.blend(x + @as(i32, @intCast(col)), y + @as(i32, @intCast(row)), color, g.cover[row * g.w + col]);
        };
    }
};

const Chars = struct {
    s: []const u8,
    i: usize = 0,

    fn next(self: *Chars) ?u21 {
        if (self.i >= self.s.len) return null;
        const n = std.unicode.utf8ByteSequenceLength(self.s[self.i]) catch 1;
        const end = @min(self.i + n, self.s.len);
        defer self.i = end;
        return std.unicode.utf8Decode(self.s[self.i..end]) catch 0xfffd;
    }
};

/// A letter as pixels: how much of each it covers.
const Glyph = struct {
    cover: []const u8 = &.{},
    w: usize = 0,
    h: usize = 0,
    left: i32 = 0,
    top: i32 = 0,
    advance: f32,
};

/// The font of the desktop, and for what it does not have, the others. Without any font there is only room for letters.
const Fonts = struct {
    const Key = struct { char: u21, size: i32, bold: bool };
    const Face = struct { face: c.FT_Face, size: i32 = 0 };

    gpa: std.mem.Allocator,
    library: c.FT_Library = null,
    /// Regular and bold: the fonts in the order that they fit, and those of them that were needed.
    sets: [2]?*c.FcFontSet = .{ null, null },
    faces: std.AutoHashMapUnmanaged(struct { bold: bool, index: usize }, ?Face) = .empty,
    glyphs: std.AutoHashMapUnmanaged(Key, Glyph) = .empty,
    memory: std.heap.ArenaAllocator,

    fn init(gpa: std.mem.Allocator) Fonts {
        var self: Fonts = .{ .gpa = gpa, .memory = .init(gpa) };
        if (c.FT_Init_FreeType(&self.library) != 0) {
            self.library = null;
            return self;
        }
        for (&self.sets, [_]c_int{ c.FC_WEIGHT_REGULAR, c.FC_WEIGHT_BOLD }) |*set, weight| {
            const pattern = c.FcPatternCreate() orelse continue;
            defer c.FcPatternDestroy(pattern);
            _ = c.FcPatternAddString(pattern, "family", "IosevkaTerm Nerd Font Propo");
            _ = c.FcPatternAddString(pattern, "family", "sans-serif");
            _ = c.FcPatternAddInteger(pattern, "weight", weight);
            _ = c.FcConfigSubstitute(null, pattern, c.FcMatchPattern);
            c.FcDefaultSubstitute(pattern);
            var result: c.FcResult = undefined;
            set.* = c.FcFontSort(null, pattern, 1, null, &result);
        }
        return self;
    }

    fn deinit(self: *Fonts) void {
        for (self.sets) |set| if (set) |s| c.FcFontSetDestroy(s);
        if (self.library != null) _ = c.FT_Done_FreeType(self.library); // (and its faces)
        self.faces.deinit(self.gpa);
        self.glyphs.deinit(self.gpa);
        self.memory.deinit();
    }

    /// Zooming makes the letters again in every size.
    fn trim(self: *Fonts) void {
        if (self.glyphs.count() < 2000) return;
        self.glyphs.clearRetainingCapacity();
        _ = self.memory.reset(.free_all);
    }

    fn measure(self: *Fonts, s: []const u8, style: Style, width: i32) struct { bytes: usize, width: i32 } {
        const most: f32 = @floatFromInt(width);
        var used: f32 = 0;
        var chars: Chars = .{ .s = s };
        var bytes: usize = 0;
        while (chars.next()) |char| : (bytes = chars.i) {
            const advance = self.glyph(char, style.size, style.bold).advance;
            if (used + advance > most) break;
            used += advance;
        }
        return .{ .bytes = bytes, .width = @ceil(used) };
    }

    fn glyph(self: *Fonts, char: u21, size: i32, bold: bool) Glyph {
        const key: Key = .{ .char = char, .size = size, .bold = bold };
        if (self.glyphs.get(key)) |known| return known;
        const made = self.make(char, size, bold) orelse
            (if (char != 0xfffd) self.make(0xfffd, size, bold) else null) orelse
            Glyph{ .advance = @as(f32, @floatFromInt(size)) / 2 };
        self.glyphs.put(self.gpa, key, made) catch {};
        return made;
    }

    fn make(self: *Fonts, char: u21, size: i32, bold: bool) ?Glyph {
        const set = self.sets[@intFromBool(bold)] orelse return null;
        for (0..@intCast(set.nfont)) |index| {
            const pattern = set.fonts[index];
            var has: ?*c.FcCharSet = null;
            if (c.FcPatternGetCharSet(pattern, "charset", 0, &has) != c.FcResultMatch) continue;
            if (c.FcCharSetHasChar(has, char) == 0) continue;
            // Emoji in color are pictures, of one size.
            var yes: c.FcBool = 0;
            if (c.FcPatternGetBool(pattern, "scalable", 0, &yes) != c.FcResultMatch or yes == 0) continue;
            if (c.FcPatternGetBool(pattern, "color", 0, &yes) == c.FcResultMatch and yes != 0) continue;
            return self.render(self.open(pattern, bold, index) orelse continue, char, size) orelse continue;
        }
        return null;
    }

    fn open(self: *Fonts, pattern: ?*c.FcPattern, bold: bool, index: usize) ?*Face {
        const entry = self.faces.getOrPut(self.gpa, .{ .bold = bold, .index = index }) catch return null;
        if (!entry.found_existing) {
            entry.value_ptr.* = null;
            var file: [*c]c.FcChar8 = null;
            if (c.FcPatternGetString(pattern, "file", 0, &file) != c.FcResultMatch) return null;
            var number: c_int = 0;
            _ = c.FcPatternGetInteger(pattern, "index", 0, &number);
            var face: c.FT_Face = null;
            if (c.FT_New_Face(self.library, file, number, &face) != 0) return null;
            entry.value_ptr.* = .{ .face = face };
        }
        return if (entry.value_ptr.*) |*face| face else null;
    }

    fn render(self: *Fonts, face: *Face, char: u21, size: i32) ?Glyph {
        if (face.size != size) {
            if (c.FT_Set_Pixel_Sizes(face.face, 0, @intCast(size)) != 0) return null;
            face.size = size;
        }
        if (c.FT_Load_Char(face.face, char, c.FT_LOAD_RENDER | c.FT_LOAD_TARGET_LIGHT) != 0) return null;
        const slot = face.face.*.glyph;
        const bitmap = slot.*.bitmap;
        const w: usize = bitmap.width;
        const h: usize = bitmap.rows;
        if (w * h > 0 and (bitmap.pixel_mode != c.FT_PIXEL_MODE_GRAY or bitmap.pitch < 0)) return null;
        const cover = self.memory.allocator().alloc(u8, w * h) catch return null;
        for (0..h) |row| @memcpy(cover[row * w ..][0..w], bitmap.buffer[row * @as(usize, @intCast(bitmap.pitch)) ..][0..w]);
        return .{
            .cover = cover,
            .w = w,
            .h = h,
            .left = slot.*.bitmap_left,
            .top = slot.*.bitmap_top,
            .advance = @as(f32, @floatFromInt(slot.*.linearHoriAdvance)) / 65536,
        };
    }
};

test "nothing is drawn outside" {
    const gpa = std.testing.allocator;
    var canvas: Canvas = .init(gpa);
    defer canvas.deinit();
    try canvas.rect(-5, -5, 10, 10, 1);
    try canvas.rect(8, 8, 100, 100, 2);
    try canvas.triangle(-3, 6, 9, 9, true, 0xffffff);
    _ = try canvas.text(-4, 0, 10, 100, .{ .size = 14, .color = 3 }, "text 日本 \xff");
    try canvas.image(-2, 8, 4, 4, 1, &@as([16]u32, @splat(7)));
    var pixels: [100]u32 = undefined;
    canvas.draw(&pixels, 10, 10, 0);
    try std.testing.expectEqual(1, pixels[44]);
    try std.testing.expectEqual(2, pixels[99]);
    try std.testing.expectEqual(7, pixels[91]);
}
