//! Sound, through miniaudio: one file at a time, and the one after it without a gap.

const std = @import("std");
const c = @import("c");

pub const Error = error{ NoDevice, NotFound, NotAudio };

const gpa = std.heap.c_allocator;

/// An open file.
const Source = struct {
    data: c.ma_resource_manager_data_source,
    channels: u32,
    rate: u32,
    /// Null if it does not say.
    frames: ?u64,
    /// How much louder or softer: see `tags.Gain`.
    gain: f32,
    /// How often the tape went on to another file when this one began.
    turn: u32 = 0,
};

/// What miniaudio plays: a file, and then the next, in the middle of whatever the device asks for. Only the thread of the
/// sound reads and seeks.
const Tape = extern struct {
    base: c.ma_data_source_base, // must be first
    now: *Source,
    /// Put there by us, taken by the thread of the sound.
    next: ?*Source = null,
    /// Counts when it goes on to the next one. What it played before that is not touched any more.
    turns: u32 = 0,
    cursor: u64 = 0,
    wake: c_int,

    const vtable: c.ma_data_source_vtable = .{
        .onRead = onRead,
        .onSeek = onSeek,
        .onGetDataFormat = onFormat,
        .onGetCursor = onCursor,
        .onGetLength = null,
        .onSetLooping = null,
        .flags = 0,
    };

    fn of(data: ?*anyopaque) *Tape {
        return @ptrCast(@alignCast(data.?));
    }

    fn onRead(data: ?*anyopaque, out: ?*anyopaque, count: u64, done: [*c]u64) callconv(.c) c.ma_result {
        const self = of(data);
        const to: [*]f32 = @ptrCast(@alignCast(out orelse return c.MA_INVALID_ARGS));
        var n: u64 = 0;
        var result: c.ma_result = c.MA_SUCCESS;
        while (n < count) {
            const source = self.now;
            var got: u64 = 0;
            const part = to[n * source.channels ..];
            result = c.ma_resource_manager_data_source_read_pcm_frames(&source.data, part, count - n, &got);
            if (source.gain != 1) for (part[0 .. got * source.channels]) |*x| {
                x.* *= source.gain;
            };
            n += got;
            _ = @atomicRmw(u64, &self.cursor, .Add, got, .monotonic);
            if (result == c.MA_AT_END) {
                self.now = @atomicRmw(?*Source, &self.next, .Xchg, null, .acq_rel) orelse break;
                @atomicStore(u64, &self.cursor, 0, .monotonic);
                _ = @atomicRmw(u32, &self.turns, .Add, 1, .release);
                ring(self.wake);
            } else if (result != c.MA_SUCCESS or got == 0) break;
        }
        done.* = n;
        return if (n > 0) c.MA_SUCCESS else result;
    }

    fn onSeek(data: ?*anyopaque, frame: u64) callconv(.c) c.ma_result {
        const self = of(data);
        const result = c.ma_resource_manager_data_source_seek_to_pcm_frame(&self.now.data, frame);
        if (result == c.MA_SUCCESS) @atomicStore(u64, &self.cursor, frame, .monotonic);
        return result;
    }

    fn onFormat(data: ?*anyopaque, format: [*c]c.ma_format, channels: [*c]u32, rate: [*c]u32, map: [*c]c.ma_channel, cap: usize) callconv(.c) c.ma_result {
        return c.ma_resource_manager_data_source_get_data_format(&of(data).now.data, format, channels, rate, map, cap);
    }

    fn onCursor(data: ?*anyopaque, cursor: [*c]u64) callconv(.c) c.ma_result {
        cursor.* = @atomicLoad(u64, &of(data).cursor, .monotonic);
        return c.MA_SUCCESS;
    }
};

/// Ends the waiting of the event loop.
fn ring(wake: std.posix.fd_t) void {
    const one: u64 = 1;
    _ = std.os.linux.write(wake, @ptrCast(&one), 8);
}

/// miniaudio keeps pointers into it: it must stay where it is after `init`.
pub const Audio = struct {
    files: c.ma_resource_manager,
    engine: c.ma_engine,
    sound: c.ma_sound,
    has_engine: bool,
    has_sound: bool,
    tape: Tape = undefined,
    /// The file that plays, and the one that is ready to come after it.
    now: ?*Source = null,
    next: ?*Source = null,
    /// Sound goes to the device.
    running: bool,
    /// From 0 to 1, as the ear hears it.
    volume: f32,
    /// How much went to the device, and when that was last more than before: see `lost`.
    sent: u64 = 0,
    sent_at: i64 = 0,
    /// An eventfd that is written to when a file ends.
    wake: std.posix.fd_t,

    pub fn init(self: *Audio, wake: std.posix.fd_t) Error!void {
        self.* = .{
            .files = undefined,
            .engine = undefined,
            .sound = undefined,
            .has_engine = false,
            .has_sound = false,
            .running = false,
            .volume = 1,
            .wake = wake,
        };
        c.luister_quiet_alsa();
        // The one that an engine makes for itself changes the sample rate of all files to its own.
        var config = c.ma_resource_manager_config_init();
        config.decodedFormat = c.ma_format_f32;
        config.decodedSampleRate = 0;
        var backends = [_][*c]c.ma_decoding_backend_vtable{&c.luister_ffmpeg};
        config.ppCustomDecodingBackendVTables = &backends;
        config.customDecodingBackendCount = backends.len;
        if (c.ma_resource_manager_init(&config, &self.files) != c.MA_SUCCESS) return error.NoDevice;
        errdefer c.ma_resource_manager_uninit(&self.files);
        try self.openEngine(0);
    }

    pub fn deinit(self: *Audio) void {
        self.closeSound();
        self.closeEngine();
        c.ma_resource_manager_uninit(&self.files);
    }

    /// `rate` 0 is whatever the device likes.
    fn openEngine(self: *Audio, rate: u32) Error!void {
        var config = c.ma_engine_config_init();
        config.pResourceManager = &self.files;
        config.sampleRate = rate;
        config.noAutoStart = c.MA_TRUE;
        if (c.ma_engine_init(&config, &self.engine) != c.MA_SUCCESS) return error.NoDevice;
        self.has_engine = true;
        self.running = false;
        self.setVolume(self.volume);
    }

    fn closeEngine(self: *Audio) void {
        // (Without a stop before it, miniaudio waits forever if PipeWire is gone.)
        self.pause();
        if (self.has_engine) c.ma_engine_uninit(&self.engine);
        self.has_engine = false;
    }

    fn openFile(self: *Audio, path: [:0]const u8, gain: f32) Error!*Source {
        // Streaming reads a file bit by bit. But for Vorbis miniaudio cannot tell the length that way, nor seek quickly: it
        // reads those, which are small, into memory first.
        const ogg = std.ascii.endsWithIgnoreCase(path, ".ogg") or std.ascii.endsWithIgnoreCase(path, ".oga");
        const how = if (ogg) 0 else c.MA_RESOURCE_MANAGER_DATA_SOURCE_FLAG_STREAM;
        const flags = how | c.MA_RESOURCE_MANAGER_DATA_SOURCE_FLAG_WAIT_INIT;
        const source = gpa.create(Source) catch return error.NotAudio;
        errdefer gpa.destroy(source);
        source.* = .{ .data = undefined, .channels = 0, .rate = 0, .frames = null, .gain = gain };
        switch (c.ma_resource_manager_data_source_init(&self.files, path, @intCast(flags), null, &source.data)) {
            c.MA_SUCCESS => {},
            c.MA_DOES_NOT_EXIST => return error.NotFound,
            else => return error.NotAudio,
        }
        errdefer _ = c.ma_resource_manager_data_source_uninit(&source.data);
        var format: c.ma_format = c.ma_format_unknown;
        const known = c.ma_resource_manager_data_source_get_data_format(&source.data, &format, &source.channels, &source.rate, null, 0);
        if (known != c.MA_SUCCESS or format != c.ma_format_f32 or source.channels == 0 or source.rate == 0) return error.NotAudio;
        // Only now, while nothing reads the file: for .ogg miniaudio goes to its end and back to find this. While it
        // plays, the thread of the sound would read there, and take it for the end.
        var frames: u64 = 0;
        const told = c.ma_resource_manager_data_source_get_length_in_pcm_frames(&source.data, &frames) == c.MA_SUCCESS;
        if (told and frames > 0) source.frames = frames;
        return source;
    }

    fn closeFile(source: *Source) void {
        _ = c.ma_resource_manager_data_source_uninit(&source.data);
        gpa.destroy(source);
    }

    fn openSound(self: *Audio, source: *Source) Error!void {
        self.tape = .{ .base = undefined, .now = source, .wake = self.wake };
        var config = c.ma_data_source_config_init();
        config.vtable = &Tape.vtable;
        if (c.ma_data_source_init(&config, &self.tape.base) != c.MA_SUCCESS) return error.NotAudio;
        const flags = c.MA_SOUND_FLAG_NO_SPATIALIZATION | c.MA_SOUND_FLAG_NO_PITCH;
        if (c.ma_sound_init_from_data_source(&self.engine, &self.tape, @intCast(flags), null, &self.sound) != c.MA_SUCCESS) {
            return error.NotAudio;
        }
        self.has_sound = true;
        self.now = source;
        _ = c.ma_sound_set_end_callback(&self.sound, onEnd, self);
    }

    fn closeSound(self: *Audio) void {
        if (!self.has_sound) return;
        c.ma_sound_uninit(&self.sound);
        c.ma_data_source_uninit(&self.tape.base);
        self.has_sound = false;
        // (Nothing uses them any more, whichever of them it was at.)
        if (self.now) |source| closeFile(source);
        if (self.next) |source| closeFile(source);
        self.now = null;
        self.next = null;
    }

    /// Gets the file ready that comes after this one. False if there will be a small gap: then the device has to change.
    pub fn prepare(self: *Audio, path: [:0]const u8, gain: f32) bool {
        const now = self.now orelse return false;
        if (self.next != null) return false;
        const source = self.openFile(path, gain) catch return false;
        if (source.rate != now.rate or source.channels != now.channels) {
            closeFile(source);
            return false;
        }
        self.next = source;
        @atomicStore(?*Source, &self.tape.next, source, .release);
        return true;
    }

    /// Something else comes after this one. False if it is too late: it plays already.
    pub fn unprepare(self: *Audio) bool {
        const source = self.next orelse return true;
        if (@atomicRmw(?*Source, &self.tape.next, .Xchg, null, .acq_rel) == null) return false;
        closeFile(source);
        self.next = null;
        return true;
    }

    /// Whether what `prepare` got ready plays now.
    pub fn wentOn(self: *Audio) bool {
        const source = self.next orelse return false;
        const before = self.now.?;
        if (@atomicLoad(u32, &self.tape.turns, .acquire) == before.turn) return false;
        source.turn = before.turn +% 1;
        closeFile(before);
        self.now = source;
        self.next = null;
        return true;
    }

    /// Forgets the device too: `load` looks for one again.
    pub fn reset(self: *Audio) void {
        self.closeSound();
        self.closeEngine();
    }

    /// Gets a file ready; `play` starts it. `drain`: the file before it was played to its end, and may not lose the last
    /// of it.
    pub fn load(self: *Audio, io: std.Io, path: [:0]const u8, gain: f32, drain: bool) Error!void {
        self.closeSound();
        if (!self.has_engine) try self.openEngine(0);
        const source = try self.openFile(path, gain);
        errdefer closeFile(source);

        // The device gets the sample rate of the file: PipeWire is a lot better than miniaudio at changing it.
        if (source.rate != c.ma_engine_get_sample_rate(&self.engine)) {
            if (drain and self.running) io.sleep(.fromMilliseconds(self.buffered()), .awake) catch {};
            self.closeEngine();
            self.openEngine(source.rate) catch try self.openEngine(0);
        }
        try self.openSound(source);
    }

    /// Goes on, or begins again if the file was at its end.
    pub fn play(self: *Audio) Error!void {
        if (!self.has_sound or c.ma_sound_start(&self.sound) != c.MA_SUCCESS) return error.NotAudio;
        if (self.running) return;
        self.sent = std.math.maxInt(u64); // `lost` begins to count
        if (c.ma_engine_start(&self.engine) != c.MA_SUCCESS) return error.NoDevice;
        self.running = true;
    }

    /// Stops the device too: nothing runs while nothing plays.
    pub fn pause(self: *Audio) void {
        if (self.running) _ = c.ma_engine_stop(&self.engine);
        self.running = false;
    }

    pub fn setVolume(self: *Audio, volume: f32) void {
        self.volume = volume;
        // The same curve as PulseAudio: half of it sounds about half as loud.
        if (self.has_engine) _ = c.ma_engine_set_volume(&self.engine, volume * volume * volume);
    }

    /// In seconds.
    pub fn position(self: *Audio) f64 {
        var frames: u64 = 0;
        if (!self.has_sound or c.ma_sound_get_cursor_in_pcm_frames(&self.sound, &frames) != c.MA_SUCCESS) return 0;
        return self.toSeconds(frames);
    }

    /// In seconds, or null if the file does not say.
    pub fn duration(self: *const Audio) ?f64 {
        const source = self.now orelse return null;
        return self.toSeconds(source.frames orelse return null);
    }

    pub fn seek(self: *Audio, to: f64) void {
        if (!self.has_sound) return;
        const frame: u64 = @trunc(@max(to, 0) * @as(f64, @floatFromInt(self.soundRate())));
        _ = c.ma_sound_seek_to_pcm_frame(&self.sound, frame);
    }

    pub fn atEnd(self: *Audio) bool {
        return self.has_sound and c.ma_sound_at_end(&self.sound) != 0 and c.ma_sound_is_playing(&self.sound) == 0;
    }

    /// The device takes nothing any more: PipeWire is gone, for example. miniaudio does not notice that. `now` is in
    /// milliseconds; to be asked again and again.
    pub fn lost(self: *Audio, now: i64) bool {
        const sent = if (self.running) c.ma_engine_get_time_in_pcm_frames(&self.engine) else 0;
        if (!self.running or sent != self.sent) {
            self.sent = sent;
            self.sent_at = now;
            return false;
        }
        return now - self.sent_at > 3000;
    }

    /// How long the last of a file is still on its way to the speakers after it was read, in milliseconds.
    pub fn buffered(self: *Audio) i64 {
        if (!self.has_engine) return 0;
        const out = c.ma_engine_get_device(&self.engine).*.playback;
        if (out.internalSampleRate == 0) return 0;
        const frames = @as(u64, out.internalPeriodSizeInFrames) * out.internalPeriods;
        return @intCast(@min(frames * 1000 / out.internalSampleRate, 2000) + 100);
    }

    fn soundRate(self: *const Audio) u32 {
        return if (self.now) |source| source.rate else 1;
    }

    fn toSeconds(self: *const Audio, frames: u64) f64 {
        return @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(self.soundRate()));
    }

    /// Runs in the thread of the sound device: it may only give a sign.
    fn onEnd(data: ?*anyopaque, _: ?*c.ma_sound) callconv(.c) void {
        const self: *Audio = @ptrCast(@alignCast(data.?));
        ring(self.wake);
    }
};
