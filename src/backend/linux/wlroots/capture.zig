//! Capture under wlroots (US-122), on the desktop's connection.
//!
//! - A display: `ext_image_copy_capture_manager_v1` on a source of
//!   `ext_output_image_capture_source_manager_v1`, else
//!   `zwlr_screencopy_manager_v1`'s `capture_output`.
//! - A window: `ext_image_copy_capture_manager_v1` on a source of
//!   `ext_foreign_toplevel_image_capture_source_manager_v1`, made from the
//!   window's `ext_foreign_toplevel_handle_v1`: the window's own surfaces,
//!   whatever covers it (2.1 ms measured, audit 4.3).
//!
//! The pixels land in a `wl_shm` buffer of this process, XRGB8888 (BGRx in
//! memory, the core's order), kept until the next capture of its kind: the
//! frame the core reads points into it.

const std = @import("std");
const wl = @import("../wire/wayland.zig");
const sock = @import("../wire/sock.zig");
const Desktop = @import("desktop.zig").Desktop;
const Allocator = std.mem.Allocator;

const ifc = wl.ifaces;
const copy_manager = ifc.ext_image_copy_capture_manager_v1;
const copy_session = ifc.ext_image_copy_capture_session_v1;
const copy_frame = ifc.ext_image_copy_capture_frame_v1;
const output_sources = ifc.ext_output_image_capture_source_manager_v1;
const toplevel_sources = ifc.ext_foreign_toplevel_image_capture_source_manager_v1;
const source_iface = ifc.ext_image_capture_source_v1;
const screencopy = ifc.zwlr_screencopy_manager_v1;
const screencopy_frame = ifc.zwlr_screencopy_frame_v1;

/// wl_shm's formats the core reads as they are.
const format_argb8888: u32 = 0;
const format_xrgb8888: u32 = 1;

/// How long one capture may take.
const capture_ms = 1000;

pub const Error = error{
    /// The compositor offers no capture protocol for this source.
    Unsupported,
    /// The source went (the window closed) or the compositor stopped it.
    Stopped,
    /// The compositor refused the frame, or offered no format the server
    /// reads.
    Failed,
    Disconnected,
    Timeout,
    OutOfMemory,
};

pub const Image = struct { pixels: []const u8, width: u32, height: u32, stride: usize };

pub const failed_text = "Capture wlroots refusée par le compositeur : réessaie dans un instant.";
pub const unsupported_text = "Capture indisponible : le compositeur n'annonce ni ext-image-copy-capture ni wlr-screencopy.";

/// A buffer the compositor writes into, reused while its size holds.
const Slot = struct {
    pool: ?wl.ShmPool = null,
    buffer: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    format: u32 = 0,

    fn ensure(s: *Slot, c: *wl.Connection, shm: u32, w: u32, h: u32, stride: u32, format: u32) Error!void {
        if (s.pool != null and s.width == w and s.height == h and s.stride == stride and s.format == format) return;
        s.release(c);
        const size = @as(usize, stride) * h;
        if (size == 0) return error.Failed;
        s.pool = wl.ShmPool.create(c, shm, size) catch return error.OutOfMemory;
        s.buffer = s.pool.?.buffer(c, 0, @intCast(w), @intCast(h), @intCast(stride), format) catch return error.Disconnected;
        s.width = w;
        s.height = h;
        s.stride = stride;
        s.format = format;
    }

    fn release(s: *Slot, c: ?*wl.Connection) void {
        if (s.pool) |*p| {
            if (c) |conn| {
                conn.request(s.buffer, ifc.wl_buffer.request.destroy, &.{}) catch {};
                p.destroy(conn);
            }
        }
        s.pool = null;
        s.buffer = 0;
        s.width = 0;
    }

    fn image(s: *const Slot) Image {
        return .{ .pixels = s.pool.?.memory[0 .. @as(usize, s.stride) * s.height], .width = s.width, .height = s.height, .stride = s.stride };
    }
};

pub const Capture = struct {
    /// The connection the globals below were bound on.
    bound_fd: i32 = -1,
    manager: u32 = 0,
    outputs: u32 = 0,
    toplevels: u32 = 0,
    screencopy: u32 = 0,
    screen_slot: Slot = .{},
    window_slot: Slot = .{},
    /// What the last capture went through, for the selftest.
    last: []const u8 = "",

    pub fn deinit(cap: *Capture, d: *Desktop) void {
        const c = d.connection();
        cap.screen_slot.release(c);
        cap.window_slot.release(c);
    }

    /// The protocols of the desktop's current connection.
    fn bind(cap: *Capture, d: *Desktop) Error!*wl.Connection {
        const c = d.connection() orelse return error.Disconnected;
        if (cap.bound_fd == c.fd) return c;
        // A new connection: the old objects and buffers went with the old one.
        cap.* = .{};
        cap.bound_fd = c.fd;
        if (c.global("ext_image_copy_capture_manager_v1")) |g| cap.manager = c.bind(g, copy_manager) catch return error.Disconnected;
        if (c.global("ext_output_image_capture_source_manager_v1")) |g| cap.outputs = c.bind(g, output_sources) catch return error.Disconnected;
        if (c.global("ext_foreign_toplevel_image_capture_source_manager_v1")) |g| cap.toplevels = c.bind(g, toplevel_sources) catch return error.Disconnected;
        if (c.global("zwlr_screencopy_manager_v1")) |g| cap.screencopy = c.bind(g, screencopy) catch return error.Disconnected;
        return c;
    }

    /// Display `index`.
    pub fn screen(cap: *Capture, d: *Desktop, index: usize) Error!Image {
        const c = try cap.bind(d);
        const output = d.outputObject(index) orelse return error.Failed;
        if (cap.manager != 0 and cap.outputs != 0) {
            const src = c.newId(&source_iface.interface) catch return error.OutOfMemory;
            c.request(cap.outputs, output_sources.request.create_source, &.{ .{ .new_id = src }, .{ .object = output } }) catch return error.Disconnected;
            cap.last = "ext-image-copy-capture";
            return cap.copySource(d, c, src, &cap.screen_slot);
        }
        if (cap.screencopy != 0) {
            cap.last = "wlr-screencopy";
            return cap.screencopyOutput(d, c, output);
        }
        return error.Unsupported;
    }

    /// The window of ext handle `handle`, its own pixels.
    pub fn window(cap: *Capture, d: *Desktop, handle: u32) Error!Image {
        const c = try cap.bind(d);
        if (cap.manager == 0 or cap.toplevels == 0) return error.Unsupported;
        const src = c.newId(&source_iface.interface) catch return error.OutOfMemory;
        c.request(cap.toplevels, toplevel_sources.request.create_source, &.{ .{ .new_id = src }, .{ .object = handle } }) catch return error.Disconnected;
        cap.last = "ext-image-copy-capture";
        return cap.copySource(d, c, src, &cap.window_slot);
    }

    fn copySource(cap: *Capture, d: *Desktop, c: *wl.Connection, src: u32, slot: *Slot) Error!Image {
        defer c.request(src, source_iface.request.destroy, &.{}) catch {};
        const session = c.newId(&copy_session.interface) catch return error.OutOfMemory;
        c.request(cap.manager, copy_manager.request.create_session, &.{ .{ .new_id = session }, .{ .object = src }, .{ .uint = 0 } }) catch return error.Disconnected;
        defer c.request(session, copy_session.request.destroy, &.{}) catch {};
        const deadline = sock.deadlineIn(capture_ms);
        // The session's constraints, until `done`.
        var w: u32 = 0;
        var h: u32 = 0;
        var format: ?u32 = null;
        while (true) {
            const e = c.dispatch(deadline) catch |err| return mapErr(err);
            if (e.object == session and e.interface == &copy_session.interface) {
                switch (e.opcode) {
                    copy_session.event.buffer_size => {
                        w = e.args[0].uint;
                        h = e.args[1].uint;
                    },
                    copy_session.event.shm_format => {
                        const f = e.args[0].uint;
                        // XRGB first: its fourth byte is never read.
                        if (f == format_xrgb8888 or (f == format_argb8888 and format == null)) format = f;
                    },
                    copy_session.event.done => break,
                    copy_session.event.stopped => return error.Stopped,
                    else => {},
                }
            } else d.handle(e);
        }
        const f = format orelse return error.Failed;
        try slot.ensure(c, d.shm, w, h, w * 4, f);
        const frame = c.newId(&copy_frame.interface) catch return error.OutOfMemory;
        c.request(session, copy_session.request.create_frame, &.{.{ .new_id = frame }}) catch return error.Disconnected;
        defer c.request(frame, copy_frame.request.destroy, &.{}) catch {};
        c.request(frame, copy_frame.request.attach_buffer, &.{.{ .object = slot.buffer }}) catch return error.Disconnected;
        c.request(frame, copy_frame.request.damage_buffer, &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = @intCast(w) }, .{ .int = @intCast(h) } }) catch return error.Disconnected;
        c.request(frame, copy_frame.request.capture, &.{}) catch return error.Disconnected;
        while (true) {
            const e = c.dispatch(deadline) catch |err| return mapErr(err);
            if (e.object == frame and e.interface == &copy_frame.interface) {
                switch (e.opcode) {
                    copy_frame.event.ready => return slot.image(),
                    copy_frame.event.failed => return if (e.args[0].uint == copy_frame.enums.failure_reason.stopped) error.Stopped else error.Failed,
                    else => {},
                }
            } else if (e.object == session and e.interface == &copy_session.interface) {
                if (e.opcode == copy_session.event.stopped) return error.Stopped;
            } else d.handle(e);
        }
    }

    fn screencopyOutput(cap: *Capture, d: *Desktop, c: *wl.Connection, output: u32) Error!Image {
        const frame = c.newId(&screencopy_frame.interface) catch return error.OutOfMemory;
        c.request(cap.screencopy, screencopy.request.capture_output, &.{ .{ .new_id = frame }, .{ .int = 0 }, .{ .object = output } }) catch return error.Disconnected;
        defer c.request(frame, screencopy_frame.request.destroy, &.{}) catch {};
        const deadline = sock.deadlineIn(capture_ms);
        var w: u32 = 0;
        var h: u32 = 0;
        var stride: u32 = 0;
        var format: ?u32 = null;
        var flipped = false;
        var copied = false;
        while (true) {
            const e = c.dispatch(deadline) catch |err| return mapErr(err);
            if (e.object != frame or e.interface != &screencopy_frame.interface) {
                d.handle(e);
                continue;
            }
            switch (e.opcode) {
                screencopy_frame.event.buffer => {
                    const f = e.args[0].uint;
                    if (f == format_xrgb8888 or (f == format_argb8888 and format == null)) {
                        format = f;
                        w = e.args[1].uint;
                        h = e.args[2].uint;
                        stride = e.args[3].uint;
                    }
                },
                // Version 3 ends the list of buffers; version 1 and 2 have
                // the one shm buffer.
                screencopy_frame.event.buffer_done => {
                    try cap.copyInto(c, d, frame, format, w, h, stride);
                    copied = true;
                },
                screencopy_frame.event.flags => flipped = e.args[0].uint & 1 != 0,
                screencopy_frame.event.ready => {
                    if (flipped) flip(&cap.screen_slot);
                    return cap.screen_slot.image();
                },
                screencopy_frame.event.failed => return error.Failed,
                else => {},
            }
            // Before version 3 the copy goes once the buffer is known.
            if (!copied and format != null and screencopyVersion(c) < 3) {
                try cap.copyInto(c, d, frame, format, w, h, stride);
                copied = true;
            }
        }
    }

    fn copyInto(cap: *Capture, c: *wl.Connection, d: *Desktop, frame: u32, format: ?u32, w: u32, h: u32, stride: u32) Error!void {
        const f = format orelse return error.Failed;
        try cap.screen_slot.ensure(c, d.shm, w, h, stride, f);
        c.request(frame, screencopy_frame.request.copy, &.{.{ .object = cap.screen_slot.buffer }}) catch return error.Disconnected;
    }
};

fn screencopyVersion(c: *wl.Connection) u32 {
    const g = c.global("zwlr_screencopy_manager_v1") orelse return 1;
    return @min(g.version, screencopy.interface.version);
}

/// Rows top-down, as the core reads them.
fn flip(s: *Slot) void {
    const p = s.pool orelse return;
    const rows = s.height;
    var top: usize = 0;
    var bottom: usize = rows -| 1;
    while (top < bottom) : ({
        top += 1;
        bottom -= 1;
    }) {
        const a = p.memory[top * s.stride ..][0..s.stride];
        const b = p.memory[bottom * s.stride ..][0..s.stride];
        for (a, b) |*x, *y| std.mem.swap(u8, x, y);
    }
}

fn mapErr(e: wl.Error) Error {
    return switch (e) {
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Disconnected,
    };
}

pub fn describe(e: Error) []const u8 {
    return switch (e) {
        error.Unsupported => unsupported_text,
        error.Timeout => "Le compositeur Wayland ne répond pas dans le délai : réessaie dans un instant.",
        error.Disconnected => wl.disconnected_text,
        error.OutOfMemory => "Mémoire insuffisante : réessaie.",
        error.Stopped, error.Failed => failed_text,
    };
}
