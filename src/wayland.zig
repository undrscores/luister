//! Wayland connection, window, shared-memory buffers and input.
//! (From kijk.) Everything the app needs to know arrives as an `Event`.
//! Coordinates in events are physical (buffer) pixels.
const std = @import("std");
const c = @import("c");

pub const Event = union(enum) {
    close,
    /// Window size or display scale changed.
    resize,
    /// `repeated`: it is held down.
    key: struct { sym: u32, repeated: bool },
    motion: struct { x: f32, y: f32 },
    leave,
    button: struct { pressed: bool },
    /// `steps` of a wheel, or `dy` of fingers.
    scroll: struct { dy: f32, steps: f32, finger: bool },
};

pub const Buffer = struct {
    handle: ?*c.wl_buffer = null,
    pixels: []u32 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    busy: bool = false,
};

const btn_left = 0x110;

pub const Window = struct {
    display: *c.wl_display = undefined,
    registry: *c.wl_registry = undefined,
    compositor: ?*c.wl_compositor = null,
    shm: ?*c.wl_shm = null,
    wm_base: ?*c.xdg_wm_base = null,
    seat: ?*c.wl_seat = null,
    viewporter: ?*c.wp_viewporter = null,
    fractional_manager: ?*c.wp_fractional_scale_manager_v1 = null,
    cursor_shape_manager: ?*c.wp_cursor_shape_manager_v1 = null,
    activation: ?*c.xdg_activation_v1 = null,
    decoration_manager: ?*c.zxdg_decoration_manager_v1 = null,

    surface: *c.wl_surface = undefined,
    xdg_surface: *c.xdg_surface = undefined,
    toplevel: *c.xdg_toplevel = undefined,
    viewport: ?*c.wp_viewport = null,

    keyboard: ?*c.wl_keyboard = null,
    pointer: ?*c.wl_pointer = null,
    cursor_device: ?*c.wp_cursor_shape_device_v1 = null,
    xkb_context: ?*c.xkb_context = null,
    keymap: ?*c.xkb_keymap = null,
    xkb_state: ?*c.xkb_state = null,

    // Logical size, and scale in 120ths (120 = 100%).
    width: i32 = 0,
    height: i32 = 0,
    pending_width: i32 = 0,
    pending_height: i32 = 0,
    default_width: i32 = 1280,
    default_height: i32 = 800,
    scale120: u32 = 120,
    configured: bool = false,
    frame_pending: bool = false,

    buffers: [3]Buffer = .{ .{}, .{}, .{} },

    // Scroll values collected until the pointer "frame" event.
    axis_y: f32 = 0,
    axis_steps: f32 = 0,
    axis_source: ?u32 = null,

    repeat_rate: i32 = 25,
    repeat_delay: i32 = 400,
    repeat_key: u32 = 0,
    repeat_sym: u32 = 0,
    repeat_at: i64 = 0,

    queue: [256]Event = undefined,
    head: usize = 0,
    tail: usize = 0,

    pub const Error = error{ NoDisplay, MissingGlobals, ConnectionLost, OutOfBuffers };

    /// `self` must not move after this call: Wayland keeps a pointer to it.
    pub fn init(self: *Window, default_width: i32, default_height: i32) Error!void {
        self.default_width = default_width;
        self.default_height = default_height;
        self.display = c.wl_display_connect(null) orelse return error.NoDisplay;
        self.xkb_context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
        self.registry = c.wl_display_get_registry(self.display) orelse return error.ConnectionLost;
        _ = c.wl_registry_add_listener(self.registry, &registry_listener, self);
        if (c.wl_display_roundtrip(self.display) < 0) return error.ConnectionLost;
        if (self.compositor == null or self.shm == null or self.wm_base == null) return error.MissingGlobals;

        self.surface = c.wl_compositor_create_surface(self.compositor) orelse return error.ConnectionLost;
        _ = c.wl_surface_add_listener(self.surface, &surface_listener, self);
        if (self.viewporter != null and self.fractional_manager != null) {
            self.viewport = c.wp_viewporter_get_viewport(self.viewporter, self.surface);
            const fs = c.wp_fractional_scale_manager_v1_get_fractional_scale(self.fractional_manager, self.surface);
            _ = c.wp_fractional_scale_v1_add_listener(fs, &fractional_listener, self);
        }
        self.xdg_surface = c.xdg_wm_base_get_xdg_surface(self.wm_base, self.surface) orelse return error.ConnectionLost;
        _ = c.xdg_surface_add_listener(self.xdg_surface, &xdg_surface_listener, self);
        self.toplevel = c.xdg_surface_get_toplevel(self.xdg_surface) orelse return error.ConnectionLost;
        _ = c.xdg_toplevel_add_listener(self.toplevel, &toplevel_listener, self);
        c.xdg_toplevel_set_app_id(self.toplevel, "luister");
        c.xdg_toplevel_set_title(self.toplevel, "luister");
        c.xdg_toplevel_set_min_size(self.toplevel, 240, 120);
        if (self.decoration_manager) |m| {
            const d = c.zxdg_decoration_manager_v1_get_toplevel_decoration(m, self.toplevel);
            c.zxdg_toplevel_decoration_v1_set_mode(d, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
        }
        c.wl_surface_commit(self.surface);
        while (!self.configured) {
            if (c.wl_display_dispatch(self.display) < 0) return error.ConnectionLost;
        }
    }

    pub fn deinit(self: *Window) void {
        c.wl_display_disconnect(self.display);
    }

    pub fn setTitle(self: *Window, title: [*:0]const u8) void {
        c.xdg_toplevel_set_title(self.toplevel, title);
    }

    /// Asks for the keyboard. `token` says who wants that.
    pub fn activate(self: *Window, token: [*:0]const u8) void {
        if (self.activation) |a| c.xdg_activation_v1_activate(a, token, self.surface);
    }

    pub fn scale(self: *const Window) f32 {
        return @as(f32, @floatFromInt(self.scale120)) / 120.0;
    }

    pub fn bufferWidth(self: *const Window) u32 {
        return @intCast(@max(1, @divTrunc(self.width * @as(i32, @intCast(self.scale120)) + 60, 120)));
    }

    pub fn bufferHeight(self: *const Window) u32 {
        return @intCast(@max(1, @divTrunc(self.height * @as(i32, @intCast(self.scale120)) + 60, 120)));
    }

    /// A buffer the compositor is not reading, sized to the window.
    pub fn acquireBuffer(self: *Window) Error!?*Buffer {
        const w = self.bufferWidth();
        const h = self.bufferHeight();
        for (&self.buffers) |*buf| {
            if (buf.busy) continue;
            if (buf.width != w or buf.height != h) try self.createBuffer(buf, w, h);
            return buf;
        }
        return null;
    }

    fn createBuffer(self: *Window, buf: *Buffer, w: u32, h: u32) Error!void {
        if (buf.handle) |old| {
            c.wl_buffer_destroy(old);
            _ = c.munmap(buf.pixels.ptr, buf.pixels.len * 4);
            buf.* = .{};
        }
        const size: usize = @as(usize, w) * h * 4;
        const file = c.memfd_create("luister", c.MFD_CLOEXEC);
        if (file < 0) return error.OutOfBuffers;
        defer _ = c.close(file);
        if (c.ftruncate(file, @intCast(size)) != 0) return error.OutOfBuffers;
        const map = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, file, 0);
        if (@intFromPtr(map) == std.math.maxInt(usize)) return error.OutOfBuffers;
        const pool = c.wl_shm_create_pool(self.shm, file, @intCast(size)) orelse return error.OutOfBuffers;
        defer c.wl_shm_pool_destroy(pool);
        buf.handle = c.wl_shm_pool_create_buffer(pool, 0, @intCast(w), @intCast(h), @intCast(w * 4), c.WL_SHM_FORMAT_XRGB8888);
        _ = c.wl_buffer_add_listener(buf.handle, &buffer_listener, buf);
        buf.pixels = @as([*]u32, @ptrCast(@alignCast(map.?)))[0 .. @as(usize, w) * h];
        buf.width = w;
        buf.height = h;
    }

    pub fn present(self: *Window, buf: *Buffer) void {
        if (self.viewport) |v| {
            c.wp_viewport_set_destination(v, self.width, self.height);
        } else {
            c.wl_surface_set_buffer_scale(self.surface, @intCast(self.scale120 / 120));
        }
        c.wl_surface_attach(self.surface, buf.handle, 0, 0);
        c.wl_surface_damage_buffer(self.surface, 0, 0, @intCast(buf.width), @intCast(buf.height));
        const cb = c.wl_surface_frame(self.surface);
        _ = c.wl_callback_add_listener(cb, &frame_listener, self);
        c.wl_surface_commit(self.surface);
        buf.busy = true;
        self.frame_pending = true;
    }

    fn push(self: *Window, ev: Event) void {
        const next = (self.tail + 1) % self.queue.len;
        if (next == self.head) return;
        self.queue[self.tail] = ev;
        self.tail = next;
    }

    pub fn nextEvent(self: *Window) ?Event {
        if (self.head == self.tail) return null;
        const ev = self.queue[self.head];
        self.head = (self.head + 1) % self.queue.len;
        return ev;
    }

    /// Before waiting for `fd`. Returns how long that may take at most, in milliseconds (-1 is no limit). `finish` has to
    /// follow.
    pub fn prepare(self: *Window, timeout_ms: i32) Error!i32 {
        while (c.wl_display_prepare_read(self.display) != 0) {
            if (c.wl_display_dispatch_pending(self.display) < 0) return error.ConnectionLost;
        }
        _ = c.wl_display_flush(self.display);
        if (self.head != self.tail) return 0;
        if (self.repeat_key == 0) return timeout_ms;
        const until: i32 = @intCast(std.math.clamp(self.repeat_at - now(), 0, 10_000));
        return if (timeout_ms < 0) until else @min(timeout_ms, until);
    }

    pub fn fd(self: *Window) c_int {
        return c.wl_display_get_fd(self.display);
    }

    /// After waiting. `ready`: there is something to read.
    pub fn finish(self: *Window, ready: bool) Error!void {
        if (ready) {
            if (c.wl_display_read_events(self.display) < 0) return error.ConnectionLost;
        } else c.wl_display_cancel_read(self.display);
        if (c.wl_display_dispatch_pending(self.display) < 0) return error.ConnectionLost;

        if (self.repeat_key != 0 and now() >= self.repeat_at) {
            self.push(.{ .key = .{ .sym = self.repeat_sym, .repeated = true } });
            self.repeat_at = now() + @divTrunc(1000, self.repeat_rate);
        }
    }

    /// Ctrl, Alt or Super: then it is not for us.
    fn modified(self: *Window) bool {
        const state = self.xkb_state orelse return false;
        for ([_][*:0]const u8{ c.XKB_MOD_NAME_CTRL, c.XKB_MOD_NAME_ALT, c.XKB_MOD_NAME_LOGO }) |name| {
            if (c.xkb_state_mod_name_is_active(state, name, c.XKB_STATE_MODS_EFFECTIVE) > 0) return true;
        }
        return false;
    }
};

pub fn now() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
}

fn cast(data: ?*anyopaque) *Window {
    return @ptrCast(@alignCast(data.?));
}

fn fixed(v: c.wl_fixed_t) f32 {
    return @as(f32, @floatFromInt(v)) / 256.0;
}

// ---- registry ---------------------------------------------------------------

const registry_listener = c.wl_registry_listener{ .global = onGlobal, .global_remove = onGlobalRemove };

fn bind(comptime T: type, reg: ?*c.wl_registry, name: u32, iface: *const c.wl_interface, version: u32) ?*T {
    return @ptrCast(c.wl_registry_bind(reg, name, iface, version));
}

fn onGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
    const self = cast(data);
    const is = struct {
        fn f(a: [*c]const u8, b: *const c.wl_interface) bool {
            return c.strcmp(a, b.name) == 0;
        }
    }.f;
    if (is(interface, &c.wl_compositor_interface)) {
        self.compositor = bind(c.wl_compositor, reg, name, &c.wl_compositor_interface, @min(version, 6));
    } else if (is(interface, &c.wl_shm_interface)) {
        self.shm = bind(c.wl_shm, reg, name, &c.wl_shm_interface, 1);
    } else if (is(interface, &c.xdg_wm_base_interface)) {
        self.wm_base = bind(c.xdg_wm_base, reg, name, &c.xdg_wm_base_interface, @min(version, 2));
        _ = c.xdg_wm_base_add_listener(self.wm_base, &wm_base_listener, self);
    } else if (is(interface, &c.wl_seat_interface) and self.seat == null) {
        self.seat = bind(c.wl_seat, reg, name, &c.wl_seat_interface, @min(version, 8));
        _ = c.wl_seat_add_listener(self.seat, &seat_listener, self);
    } else if (is(interface, &c.wp_viewporter_interface)) {
        self.viewporter = bind(c.wp_viewporter, reg, name, &c.wp_viewporter_interface, 1);
    } else if (is(interface, &c.wp_fractional_scale_manager_v1_interface)) {
        self.fractional_manager = bind(c.wp_fractional_scale_manager_v1, reg, name, &c.wp_fractional_scale_manager_v1_interface, 1);
    } else if (is(interface, &c.wp_cursor_shape_manager_v1_interface)) {
        self.cursor_shape_manager = bind(c.wp_cursor_shape_manager_v1, reg, name, &c.wp_cursor_shape_manager_v1_interface, 1);
    } else if (is(interface, &c.xdg_activation_v1_interface)) {
        self.activation = bind(c.xdg_activation_v1, reg, name, &c.xdg_activation_v1_interface, 1);
    } else if (is(interface, &c.zxdg_decoration_manager_v1_interface)) {
        self.decoration_manager = bind(c.zxdg_decoration_manager_v1, reg, name, &c.zxdg_decoration_manager_v1_interface, 1);
    }
}

fn onGlobalRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}

// ---- window -----------------------------------------------------------------

const wm_base_listener = c.xdg_wm_base_listener{ .ping = onPing };

fn onPing(_: ?*anyopaque, base: ?*c.xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(base, serial);
}

const xdg_surface_listener = c.xdg_surface_listener{ .configure = onSurfaceConfigure };

fn onSurfaceConfigure(data: ?*anyopaque, surface: ?*c.xdg_surface, serial: u32) callconv(.c) void {
    const self = cast(data);
    c.xdg_surface_ack_configure(surface, serial);
    // A size of 0 means "you choose".
    self.width = if (self.pending_width > 0) self.pending_width else if (self.width > 0) self.width else self.default_width;
    self.height = if (self.pending_height > 0) self.pending_height else if (self.height > 0) self.height else self.default_height;
    self.configured = true;
    self.push(.resize);
}

const toplevel_listener = c.xdg_toplevel_listener{
    .configure = onToplevelConfigure,
    .close = onClose,
};

fn onToplevelConfigure(data: ?*anyopaque, _: ?*c.xdg_toplevel, w: i32, h: i32, _: [*c]c.wl_array) callconv(.c) void {
    const self = cast(data);
    self.pending_width = w;
    self.pending_height = h;
}

fn onClose(data: ?*anyopaque, _: ?*c.xdg_toplevel) callconv(.c) void {
    cast(data).push(.close);
}

const surface_listener = c.wl_surface_listener{
    .enter = onOutputEnter,
    .leave = onOutputLeave,
    .preferred_buffer_scale = onBufferScale,
    .preferred_buffer_transform = onBufferTransform,
};

fn onOutputEnter(_: ?*anyopaque, _: ?*c.wl_surface, _: ?*c.wl_output) callconv(.c) void {}
fn onOutputLeave(_: ?*anyopaque, _: ?*c.wl_surface, _: ?*c.wl_output) callconv(.c) void {}
fn onBufferTransform(_: ?*anyopaque, _: ?*c.wl_surface, _: u32) callconv(.c) void {}

fn onBufferScale(data: ?*anyopaque, _: ?*c.wl_surface, factor: i32) callconv(.c) void {
    const self = cast(data);
    if (self.viewport != null or factor < 1) return;
    self.scale120 = @intCast(factor * 120);
    self.push(.resize);
}

const fractional_listener = c.wp_fractional_scale_v1_listener{ .preferred_scale = onFractionalScale };

fn onFractionalScale(data: ?*anyopaque, _: ?*c.wp_fractional_scale_v1, scale: u32) callconv(.c) void {
    const self = cast(data);
    self.scale120 = @max(scale, 1);
    self.push(.resize);
}

const frame_listener = c.wl_callback_listener{ .done = onFrame };

fn onFrame(data: ?*anyopaque, cb: ?*c.wl_callback, _: u32) callconv(.c) void {
    c.wl_callback_destroy(cb);
    cast(data).frame_pending = false;
}

const buffer_listener = c.wl_buffer_listener{ .release = onRelease };

fn onRelease(data: ?*anyopaque, _: ?*c.wl_buffer) callconv(.c) void {
    const buf: *Buffer = @ptrCast(@alignCast(data.?));
    buf.busy = false;
}

// ---- seat -------------------------------------------------------------------

const seat_listener = c.wl_seat_listener{ .capabilities = onCapabilities, .name = onSeatName };

fn onSeatName(_: ?*anyopaque, _: ?*c.wl_seat, _: [*c]const u8) callconv(.c) void {}

fn onCapabilities(data: ?*anyopaque, seat: ?*c.wl_seat, caps: u32) callconv(.c) void {
    const self = cast(data);
    // Devices come and go (a Bluetooth trackpad reconnecting, for example).
    if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD == 0) if (self.keyboard) |k| {
        c.wl_keyboard_destroy(k);
        self.keyboard = null;
        self.repeat_key = 0;
    };
    if (caps & c.WL_SEAT_CAPABILITY_POINTER == 0) if (self.pointer) |p| {
        if (self.cursor_device) |d| c.wp_cursor_shape_device_v1_destroy(d);
        c.wl_pointer_destroy(p);
        self.cursor_device = null;
        self.pointer = null;
        self.push(.{ .button = .{ .pressed = false } });
        self.push(.leave);
    };
    if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and self.keyboard == null) {
        self.keyboard = c.wl_seat_get_keyboard(seat);
        _ = c.wl_keyboard_add_listener(self.keyboard, &keyboard_listener, self);
    }
    if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and self.pointer == null) {
        self.pointer = c.wl_seat_get_pointer(seat);
        _ = c.wl_pointer_add_listener(self.pointer, &pointer_listener, self);
        if (self.cursor_shape_manager) |m| self.cursor_device = c.wp_cursor_shape_manager_v1_get_pointer(m, self.pointer);
    }
}

// ---- keyboard ---------------------------------------------------------------

const keyboard_listener = c.wl_keyboard_listener{
    .keymap = onKeymap,
    .enter = onKeyboardEnter,
    .leave = onKeyboardLeave,
    .key = onKey,
    .modifiers = onModifiers,
    .repeat_info = onRepeatInfo,
};

fn onKeymap(data: ?*anyopaque, _: ?*c.wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    const self = cast(data);
    defer _ = c.close(fd);
    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
    const map = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
    if (@intFromPtr(map) == std.math.maxInt(usize)) return;
    defer _ = c.munmap(map, size);
    const keymap = c.xkb_keymap_new_from_string(self.xkb_context, @ptrCast(map), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
    if (self.xkb_state) |s| c.xkb_state_unref(s);
    if (self.keymap) |k| c.xkb_keymap_unref(k);
    self.keymap = keymap;
    self.xkb_state = c.xkb_state_new(keymap);
}

fn onKeyboardEnter(_: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: ?*c.wl_surface, _: [*c]c.wl_array) callconv(.c) void {}

fn onKeyboardLeave(data: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: ?*c.wl_surface) callconv(.c) void {
    cast(data).repeat_key = 0;
}

fn onKey(data: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, _: u32, key: u32, state: u32) callconv(.c) void {
    const self = cast(data);
    if (state != c.WL_KEYBOARD_KEY_STATE_PRESSED) {
        if (key == self.repeat_key) self.repeat_key = 0;
        return;
    }
    const xkb = self.xkb_state orelse return;
    const sym = c.xkb_state_key_get_one_sym(xkb, key + 8);
    self.repeat_key = 0;
    if (self.modified()) return;
    self.push(.{ .key = .{ .sym = sym, .repeated = false } });
    if (self.repeat_rate > 0 and c.xkb_keymap_key_repeats(self.keymap, key + 8) != 0) {
        self.repeat_key = key;
        self.repeat_sym = sym;
        self.repeat_at = now() + self.repeat_delay;
    }
}

fn onModifiers(data: ?*anyopaque, _: ?*c.wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    if (cast(data).xkb_state) |s| _ = c.xkb_state_update_mask(s, depressed, latched, locked, 0, 0, group);
}

fn onRepeatInfo(data: ?*anyopaque, _: ?*c.wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    const self = cast(data);
    self.repeat_rate = rate;
    if (rate <= 0) self.repeat_key = 0;
    self.repeat_delay = delay;
}

// ---- pointer and gestures ---------------------------------------------------

const pointer_listener = c.wl_pointer_listener{
    .enter = onPointerEnter,
    .leave = onPointerLeave,
    .motion = onMotion,
    .button = onButton,
    .axis = onAxis,
    .frame = onPointerFrame,
    .axis_source = onAxisSource,
    .axis_stop = onAxisStop,
    .axis_discrete = onAxisDiscrete,
    .axis_value120 = onAxisValue120,
};

fn motionEvent(self: *Window, x: c.wl_fixed_t, y: c.wl_fixed_t) void {
    self.push(.{ .motion = .{ .x = fixed(x) * self.scale(), .y = fixed(y) * self.scale() } });
}

fn onPointerEnter(data: ?*anyopaque, _: ?*c.wl_pointer, serial: u32, _: ?*c.wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
    const self = cast(data);
    if (self.cursor_device) |d| c.wp_cursor_shape_device_v1_set_shape(d, serial, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
    motionEvent(self, x, y);
}

fn onPointerLeave(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: ?*c.wl_surface) callconv(.c) void {
    cast(data).push(.leave);
}

fn onMotion(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
    motionEvent(cast(data), x, y);
}

fn onButton(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32, button: u32, state: u32) callconv(.c) void {
    if (button == btn_left) cast(data).push(.{ .button = .{ .pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED } });
}

fn onAxis(data: ?*anyopaque, _: ?*c.wl_pointer, _: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
    const self = cast(data);
    if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) self.axis_y += fixed(value);
    // Compositors older than version 5 never send "frame".
    if (c.wl_pointer_get_version(self.pointer) < 5) onPointerFrame(data, self.pointer);
}

fn onPointerFrame(data: ?*anyopaque, _: ?*c.wl_pointer) callconv(.c) void {
    const self = cast(data);
    if (self.axis_y == 0 and self.axis_steps == 0) {
        self.axis_source = null;
        return;
    }
    const finger = if (self.axis_source) |s|
        s == c.WL_POINTER_AXIS_SOURCE_FINGER or s == c.WL_POINTER_AXIS_SOURCE_CONTINUOUS
    else
        false;
    // A wheel without step information: one notch is 15 units.
    var steps = self.axis_steps;
    if (!finger and steps == 0) steps = self.axis_y / 15.0;
    self.push(.{ .scroll = .{
        .dy = self.axis_y * self.scale(),
        .finger = finger,
        .steps = steps,
    } });
    self.axis_y = 0;
    self.axis_steps = 0;
    self.axis_source = null;
}

fn onAxisSource(data: ?*anyopaque, _: ?*c.wl_pointer, source: u32) callconv(.c) void {
    cast(data).axis_source = source;
}

fn onAxisStop(_: ?*anyopaque, _: ?*c.wl_pointer, _: u32, _: u32) callconv(.c) void {}

fn onAxisDiscrete(data: ?*anyopaque, _: ?*c.wl_pointer, axis: u32, discrete: i32) callconv(.c) void {
    if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) cast(data).axis_steps += @floatFromInt(discrete);
}

fn onAxisValue120(data: ?*anyopaque, _: ?*c.wl_pointer, axis: u32, value: i32) callconv(.c) void {
    if (axis == c.WL_POINTER_AXIS_VERTICAL_SCROLL) cast(data).axis_steps += @as(f32, @floatFromInt(value)) / 120.0;
}
