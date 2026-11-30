//! The control label under KDE (US-108, US-094's label): a
//! `zwlr_layer_shell_v1` surface on the overlay layer, at the top of the
//! primary screen, drawn by this server through `wl_shm` with a bitmap of
//! Adwaita Mono (`label_font.zig`), no font library. Its input region is
//! empty: a click on it reaches the window below. ScreenShot2's
//! `hide-caller-windows` leaves it out of the server's own captures (A43).
//!
//! A thread owns the Wayland connection; the kill switch posts the look
//! and the text, and the thread maps, redraws or unmaps the surface.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const indicator = core.indicator;
const wl = @import("../wire/wayland.zig");
const sock = @import("../wire/sock.zig");
const font = @import("label_font.zig");
const Allocator = std.mem.Allocator;

const ifc = wl.ifaces;
/// Pixels around the text.
const pad = 6;
/// The anchor `top` of zwlr_layer_surface_v1, and the overlay layer.
const anchor_top = 1;
const layer_overlay = 3;
/// Background and text, as XRGB8888: acting is amber on dark, paused is
/// white on red. The selftest finds the label by these backgrounds.
pub const acting_bg: [3]u8 = .{ 0x00, 0xb0, 0xff };
pub const paused_bg: [3]u8 = .{ 0x28, 0x28, 0xdc };
const acting_fg: [3]u8 = .{ 0x10, 0x10, 0x10 };
const paused_fg: [3]u8 = .{ 0xff, 0xff, 0xff };

pub const Label = struct {
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    wake: i32 = -1,
    /// What to show, posted under `lock`.
    lock: std.atomic.Value(bool) = .init(false),
    look: indicator.Look = .hidden,
    text_buf: [160]u8 = undefined,
    text_len: usize = 0,
    posted: std.atomic.Value(u32) = .init(0),
    /// What is on screen, for the selftest: its rectangle in logical
    /// pixels once KWin placed it (0 wide when unmapped).
    shown_w: std.atomic.Value(u32) = .init(0),
    shown_h: std.atomic.Value(u32) = .init(0),
    shown_look: std.atomic.Value(u8) = .init(0),
    /// The surface takes clicks (P2: the paused label under evdev), else
    /// its input region is empty and clicks go through.
    clickable: bool = false,
    /// Button edges the surface received, under `lock`.
    clicks: [8]Click = undefined,
    clicks_len: usize = 0,
    /// Button edges received in all, and the last ones, for the selftest.
    received: std.atomic.Value(u32) = .init(0),
    history: [16]Click = undefined,
    /// Whether the input region of the mapped surface covers it.
    takes_clicks: std.atomic.Value(bool) = .init(false),

    // Thread state.
    conn: ?wl.Connection = null,
    compositor: u32 = 0,
    shm: u32 = 0,
    shell: u32 = 0,
    seat: u32 = 0,
    pointer: u32 = 0,
    surface: u32 = 0,
    layer: u32 = 0,
    pool: ?wl.ShmPool = null,
    buffer: u32 = 0,
    configured: bool = false,
    drawn: u32 = 0,

    /// A `wl_pointer.button` the label received: KWin's time of the event
    /// (milliseconds of CLOCK_MONOTONIC, the clock of libinput, A48).
    pub const Click = struct { button: u32, down: bool, time_ms: u32 };

    pub fn init(gpa: Allocator, env: *const std.process.Environ.Map) Label {
        return .{ .gpa = gpa, .env = env };
    }

    pub fn deinit(l: *Label) void {
        l.stop.store(true, .release);
        l.signal();
        if (l.thread) |t| t.join();
        l.thread = null;
        if (l.wake >= 0) _ = linux.close(l.wake);
        l.wake = -1;
        l.unmap();
        if (l.conn) |*c| c.deinit();
        l.conn = null;
    }

    fn signal(l: *Label) void {
        if (l.wake < 0) return;
        const one: u64 = 1;
        _ = linux.write(l.wake, std.mem.asBytes(&one), 8);
    }

    /// Shows `text` with `look`, or hides the label; returns at once.
    /// The oldest button edge received and not taken yet.
    pub fn takeClick(l: *Label) ?Click {
        while (l.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer l.lock.store(false, .release);
        if (l.clicks_len == 0) return null;
        const c = l.clicks[0];
        std.mem.copyForwards(Click, l.clicks[0 .. l.clicks_len - 1], l.clicks[1..l.clicks_len]);
        l.clicks_len -= 1;
        return c;
    }

    fn putClick(l: *Label, c: Click) void {
        while (l.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer l.lock.store(false, .release);
        // Full: the oldest goes.
        if (l.clicks_len == l.clicks.len) {
            std.mem.copyForwards(Click, l.clicks[0 .. l.clicks_len - 1], l.clicks[1..l.clicks_len]);
            l.clicks_len -= 1;
        }
        l.clicks[l.clicks_len] = c;
        l.clicks_len += 1;
        const n = l.received.fetchAdd(1, .acq_rel);
        l.history[n % l.history.len] = c;
    }

    pub fn set(l: *Label, look: indicator.Look, text: []const u8, clickable: bool) void {
        if (l.thread == null) {
            const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
            if (linux.errno(fd) != .SUCCESS) return;
            l.wake = @intCast(fd);
            l.thread = std.Thread.spawn(.{}, run, .{l}) catch return;
        }
        while (l.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        l.look = look;
        l.clickable = clickable;
        l.text_len = @min(text.len, l.text_buf.len);
        @memcpy(l.text_buf[0..l.text_len], text[0..l.text_len]);
        l.lock.store(false, .release);
        _ = l.posted.fetchAdd(1, .acq_rel);
        l.signal();
    }

    fn run(l: *Label) void {
        var seen: u32 = 0;
        while (!l.stop.load(.acquire)) {
            const p = l.posted.load(.acquire);
            if (p != seen) {
                seen = p;
                l.apply();
            }
            l.drain();
            var pfd = [2]linux.pollfd{
                .{ .fd = l.wake, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (l.conn) |c| c.fd else -1, .events = linux.POLL.IN, .revents = 0 },
            };
            var ts: linux.timespec = .{ .sec = 1, .nsec = 0 };
            _ = linux.ppoll(&pfd, 2, &ts, null);
            if (pfd[0].revents & linux.POLL.IN != 0) {
                var v: u64 = 0;
                _ = linux.read(l.wake, std.mem.asBytes(&v), 8);
            }
        }
    }

    fn open(l: *Label) bool {
        if (l.conn != null) return true;
        l.conn = wl.Connection.connect(l.gpa, l.env) catch return false;
        const c = &l.conn.?;
        c.readRegistry(sock.deadlineIn(1000)) catch return l.fail();
        const cg = c.global("wl_compositor") orelse return l.fail();
        const sg = c.global("wl_shm") orelse return l.fail();
        const lg = c.global("zwlr_layer_shell_v1") orelse return l.fail();
        l.compositor = c.bind(cg, ifc.wl_compositor) catch return l.fail();
        l.shm = c.bind(sg, ifc.wl_shm) catch return l.fail();
        l.shell = c.bind(lg, ifc.zwlr_layer_shell_v1) catch return l.fail();
        // The seat's pointer: the clicks on the paused label.
        if (c.global("wl_seat")) |g| l.seat = c.bind(g, ifc.wl_seat) catch return l.fail();
        return true;
    }

    fn fail(l: *Label) bool {
        if (l.conn) |*c| c.deinit();
        l.conn = null;
        return false;
    }

    fn drain(l: *Label) void {
        while (l.conn) |*c| {
            const e = c.dispatch(sock.nowNs()) catch |err| {
                if (err != error.Timeout) _ = l.fail();
                return;
            };
            l.onEvent(e);
        }
    }

    fn onEvent(l: *Label, e: wl.Event) void {
        const c = &l.conn.?;
        if (e.is(ifc.zwlr_layer_surface_v1, ifc.zwlr_layer_surface_v1.event.configure) and e.object == l.layer) {
            c.request(l.layer, ifc.zwlr_layer_surface_v1.request.ack_configure, &.{.{ .uint = e.args[0].uint }}) catch return;
            l.configured = true;
            l.commitBuffer();
        } else if (e.is(ifc.zwlr_layer_surface_v1, ifc.zwlr_layer_surface_v1.event.closed) and e.object == l.layer) {
            l.unmap();
        } else if (e.is(ifc.wl_seat, ifc.wl_seat.event.capabilities) and e.object == l.seat) {
            const has_pointer = e.args[0].uint & @as(u32, @intCast(ifc.wl_seat.enums.capability.pointer)) != 0;
            if (has_pointer and l.pointer == 0) {
                l.pointer = c.newId(&ifc.wl_pointer.interface) catch return;
                c.request(l.seat, ifc.wl_seat.request.get_pointer, &.{.{ .new_id = l.pointer }}) catch return;
            }
        } else if (e.is(ifc.wl_pointer, ifc.wl_pointer.event.button) and e.object == l.pointer) {
            // Only this surface is on this connection: a button it gets
            // was pressed or released over the label.
            l.putClick(.{ .button = e.args[2].uint, .down = e.args[3].uint == 1, .time_ms = e.args[1].uint });
        }
    }

    /// The posted look: drawn, or unmapped when hidden.
    fn apply(l: *Label) void {
        while (l.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        const look = l.look;
        const clickable = l.clickable;
        var text: [160]u8 = undefined;
        const n = l.text_len;
        @memcpy(text[0..n], l.text_buf[0..n]);
        l.lock.store(false, .release);
        if (look == .hidden) return l.unmap();
        if (!l.open()) return;
        const c = &l.conn.?;
        const w: u32 = @intCast(n * font.width + 2 * pad);
        const h: u32 = font.height + 2 * pad;
        l.draw(look, text[0..n], w, h) catch return;
        if (l.layer == 0) {
            l.surface = c.newId(&ifc.wl_surface.interface) catch return;
            c.request(l.compositor, ifc.wl_compositor.request.create_surface, &.{.{ .new_id = l.surface }}) catch return;
            l.layer = c.newId(&ifc.zwlr_layer_surface_v1.interface) catch return;
            c.request(l.shell, ifc.zwlr_layer_shell_v1.request.get_layer_surface, &.{ .{ .new_id = l.layer }, .{ .object = l.surface }, .{ .object = 0 }, .{ .uint = layer_overlay }, .{ .string = "neo-compute" } }) catch return;
            c.request(l.layer, ifc.zwlr_layer_surface_v1.request.set_anchor, &.{.{ .uint = anchor_top }}) catch return;
            c.request(l.layer, ifc.zwlr_layer_surface_v1.request.set_margin, &.{ .{ .int = 4 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } }) catch return;
            l.configured = false;
        }
        // The input region: the whole surface while it takes clicks (none
        // set is infinite, clipped to the surface), else empty: every
        // click goes through.
        if (clickable) {
            c.request(l.surface, ifc.wl_surface.request.set_input_region, &.{.{ .object = 0 }}) catch return;
        } else {
            const region = c.newId(&ifc.wl_region.interface) catch return;
            c.request(l.compositor, ifc.wl_compositor.request.create_region, &.{.{ .new_id = region }}) catch return;
            c.request(l.surface, ifc.wl_surface.request.set_input_region, &.{.{ .object = region }}) catch return;
            c.request(region, ifc.wl_region.request.destroy, &.{}) catch return;
        }
        c.request(l.layer, ifc.zwlr_layer_surface_v1.request.set_size, &.{ .{ .uint = w }, .{ .uint = h } }) catch return;
        if (l.configured) {
            l.commitBuffer();
        } else c.request(l.surface, ifc.wl_surface.request.commit, &.{}) catch return;
        c.roundtrip(sock.deadlineIn(1000), Sink{ .l = l }) catch {};
        l.shown_w.store(w, .release);
        l.shown_h.store(h, .release);
        l.shown_look.store(@backingInt(look), .release);
        l.takes_clicks.store(clickable, .release);
    }

    const Sink = struct {
        l: *Label,
        pub fn event(s: Sink, _: *wl.Connection, e: wl.Event) void {
            s.l.onEvent(e);
        }
    };

    fn commitBuffer(l: *Label) void {
        if (l.buffer == 0) return;
        const c = &l.conn.?;
        c.request(l.surface, ifc.wl_surface.request.attach, &.{ .{ .object = l.buffer }, .{ .int = 0 }, .{ .int = 0 } }) catch return;
        c.request(l.surface, ifc.wl_surface.request.damage_buffer, &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = std.math.maxInt(i32) }, .{ .int = std.math.maxInt(i32) } }) catch return;
        c.request(l.surface, ifc.wl_surface.request.commit, &.{}) catch return;
    }

    /// The label's pixels into a new buffer: the background, then each
    /// glyph's alpha blended toward the text color.
    fn draw(l: *Label, look: indicator.Look, text: []const u8, w: u32, h: u32) !void {
        const c = &l.conn.?;
        if (l.pool) |*p| p.destroy(c);
        l.pool = null;
        if (l.buffer != 0) c.request(l.buffer, ifc.wl_buffer.request.destroy, &.{}) catch {};
        l.buffer = 0;
        const stride = w * 4;
        var pool = try wl.ShmPool.create(c, l.shm, stride * h);
        const bg = if (look == .paused) paused_bg else acting_bg;
        const fg = if (look == .paused) paused_fg else acting_fg;
        const px = pool.memory;
        var i: usize = 0;
        while (i < px.len) : (i += 4) px[i..][0..4].* = .{ bg[0], bg[1], bg[2], 0xff };
        for (text, 0..) |ch, k| {
            const g: u8 = if (ch >= font.first and ch <= font.last) ch else '?';
            const base = @as(usize, g - font.first) * font.width * font.height;
            for (0..font.height) |gy| for (0..font.width) |gx| {
                const a: u16 = font.glyphs[base + gy * font.width + gx];
                if (a == 0) continue;
                const o = ((pad + gy) * w + pad + k * font.width + gx) * 4;
                for (0..3) |ch_i| px[o + ch_i] = @intCast((@as(u16, fg[ch_i]) * a + @as(u16, bg[ch_i]) * (255 - a)) / 255);
            };
        }
        l.buffer = try pool.buffer(c, 0, @intCast(w), @intCast(h), @intCast(stride), @intCast(ifc.wl_shm.enums.format.xrgb8888));
        l.pool = pool;
        l.drawn += 1;
    }

    fn unmap(l: *Label) void {
        l.shown_w.store(0, .release);
        l.shown_look.store(@backingInt(indicator.Look.hidden), .release);
        l.takes_clicks.store(false, .release);
        const c = if (l.conn) |*x| x else return;
        if (l.layer != 0) c.request(l.layer, ifc.zwlr_layer_surface_v1.request.destroy, &.{}) catch {};
        if (l.surface != 0) c.request(l.surface, ifc.wl_surface.request.destroy, &.{}) catch {};
        l.layer = 0;
        l.surface = 0;
        l.configured = false;
        c.roundtrip(sock.deadlineIn(500), null) catch {};
    }
};
