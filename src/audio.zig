//! Sound, through miniaudio: one file at a time.

const std = @import("std");
const c = @import("c");

pub const Error = error{ NoDevice, NotFound, NotAudio };

/// miniaudio keeps pointers into it: it must stay where it is after `init`.
pub const Audio = struct {
    files: c.ma_resource_manager,
    engine: c.ma_engine,
    sound: c.ma_sound,
    has_engine: bool,
    has_sound: bool,
    /// Of the file, in seconds; null if it does not say.
    length: ?f64 = null,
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

    fn openSound(self: *Audio, path: [:0]const u8) Error!void {
        // Streaming reads a file bit by bit. But for .ogg miniaudio cannot tell the length that way, nor seek quickly: it
        // reads those, which are small, into memory first.
        const ogg = std.ascii.endsWithIgnoreCase(path, ".ogg") or std.ascii.endsWithIgnoreCase(path, ".oga");
        const how = if (ogg) 0 else c.MA_SOUND_FLAG_STREAM;
        const flags = how | c.MA_SOUND_FLAG_NO_SPATIALIZATION | c.MA_SOUND_FLAG_NO_PITCH;
        switch (c.ma_sound_init_from_file(&self.engine, path, @intCast(flags), null, null, &self.sound)) {
            c.MA_SUCCESS => {},
            c.MA_DOES_NOT_EXIST => return error.NotFound,
            else => return error.NotAudio,
        }
        self.has_sound = true;
        _ = c.ma_sound_set_end_callback(&self.sound, onEnd, self);
        // Only now, while nothing reads the file: for .ogg miniaudio goes to its end and back to find this. While it
        // plays, the thread of the sound would read there, and take it for the end.
        var frames: u64 = 0;
        const known = c.ma_sound_get_length_in_pcm_frames(&self.sound, &frames) == c.MA_SUCCESS and frames > 0;
        self.length = if (known) self.toSeconds(frames) else null;
    }

    fn closeSound(self: *Audio) void {
        if (self.has_sound) c.ma_sound_uninit(&self.sound);
        self.has_sound = false;
    }

    /// Forgets the device too: `load` looks for one again.
    pub fn reset(self: *Audio) void {
        self.closeSound();
        self.closeEngine();
    }

    /// Gets a file ready; `play` starts it. `drain`: the file before it was played to its end, and may not lose the last
    /// of it.
    pub fn load(self: *Audio, io: std.Io, path: [:0]const u8, drain: bool) Error!void {
        self.closeSound();
        if (!self.has_engine) try self.openEngine(0);
        try self.openSound(path);

        // The device gets the sample rate of the file: PipeWire is a lot better than miniaudio at changing it.
        var rate: u32 = 0;
        _ = c.ma_sound_get_data_format(&self.sound, null, null, &rate, null, 0);
        if (rate == 0 or rate == c.ma_engine_get_sample_rate(&self.engine)) return;
        self.closeSound();
        if (drain and self.running) io.sleep(.fromMilliseconds(self.buffered()), .awake) catch {};
        self.closeEngine();
        self.openEngine(rate) catch try self.openEngine(0);
        try self.openSound(path);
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
        return if (self.has_sound) self.length else null;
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

    fn soundRate(self: *Audio) u32 {
        var rate: u32 = 0;
        _ = c.ma_sound_get_data_format(&self.sound, null, null, &rate, null, 0);
        return @max(rate, 1);
    }

    fn toSeconds(self: *Audio, frames: u64) f64 {
        return @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(self.soundRate()));
    }

    /// Runs in the thread of the sound device: it may only give a sign.
    fn onEnd(data: ?*anyopaque, _: ?*c.ma_sound) callconv(.c) void {
        const self: *Audio = @ptrCast(@alignCast(data.?));
        const one: u64 = 1;
        _ = std.os.linux.write(self.wake, @ptrCast(&one), 8);
    }
};
