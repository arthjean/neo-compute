//! KWin's ScreenShot2 (US-108, audit 4.2): a screen or one window, covered
//! or minimized, written by KWin into a pipe this process hands over.
//! KWin answers the call first, then writes the raw image from a thread of
//! its own (`type` raw, `width`, `height`, `stride` and `format` in the
//! reply); the pipe is read to its end. The pixels come as a QImage format,
//! premultiplied: they are the image composed over black, and leave here
//! as BGRx rows, the core's order.

const std = @import("std");
const linux = std.os.linux;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const Allocator = std.mem.Allocator;

const shot = dbus.ifaces.org_kde_KWin_ScreenShot2;
pub const service = "org.kde.KWin.ScreenShot2";
pub const object_path = "/org/kde/KWin/ScreenShot2";
/// A capture of a 1280x800 screen took 1.85 ms (audit 4.2); KWin may
/// first finish a frame.
pub const timeout_ms = 1000;

pub const Image = struct {
    /// BGRx rows of `stride` bytes.
    pixels: []u8,
    width: u32,
    height: u32,
    stride: usize,
    /// Physical pixels per logical pixel.
    scale: f64,
};

pub const Error = error{
    /// KWin refused the call (no such window, ScreenShot2 absent).
    Refused,
    /// The reply or the pipe did not come in time.
    Timeout,
    /// The reply names a type or format this reader does not know.
    Format,
    OutOfMemory,
};

const Entry = dbus.DictEntry([]const u8, dbus.Variant);

pub const refused_text = "Capture refusée par KWin (ScreenShot2) : réessaie dans un instant.";

/// The tool's text for a failed capture (FR-06).
pub fn failedText(e: Error) []const u8 {
    return switch (e) {
        error.Refused => refused_text,
        error.Timeout => "KWin n'a pas rendu la capture dans le délai (ScreenShot2) : réessaie dans un instant.",
        error.Format => "KWin a rendu une capture dans un format inconnu de neo-compute : capture impossible.",
        error.OutOfMemory => "Mémoire insuffisante : réessaie.",
    };
}

/// QImage::Format values of the 32-bit formats KWin writes.
const Format = enum(u32) {
    rgb32 = 4,
    argb32 = 5,
    argb32_premultiplied = 6,
    rgbx8888 = 16,
    rgba8888 = 17,
    rgba8888_premultiplied = 18,
    _,
};

/// The window of KWin `uuid`: its frame and its shadow, without the
/// cursor; the native resolution.
pub fn window(a: Allocator, bus: *dbus.Connection, uuid: []const u8) Error!Image {
    const opts = [_]Entry{
        .{ .key = "include-cursor", .value = dbus.Variant.of(a, false) catch return error.OutOfMemory },
        .{ .key = "include-decoration", .value = dbus.Variant.of(a, true) catch return error.OutOfMemory },
        .{ .key = "include-shadow", .value = dbus.Variant.of(a, false) catch return error.OutOfMemory },
        .{ .key = "native-resolution", .value = dbus.Variant.of(a, true) catch return error.OutOfMemory },
    };
    return capture(a, bus, shot.CaptureWindow, uuid, &opts);
}

/// Screen `name` (KWin's output name), without the cursor and without the
/// windows of this process (`hide-caller-windows`, the control label).
pub fn screen(a: Allocator, bus: *dbus.Connection, name: []const u8) Error!Image {
    return screenOf(a, bus, name, true);
}

/// Screen `name`, with this process's windows when `hide_caller` is false
/// (the selftest's view of the label).
pub fn screenOf(a: Allocator, bus: *dbus.Connection, name: []const u8, hide_caller: bool) Error!Image {
    const opts = [_]Entry{
        .{ .key = "include-cursor", .value = dbus.Variant.of(a, false) catch return error.OutOfMemory },
        .{ .key = "native-resolution", .value = dbus.Variant.of(a, true) catch return error.OutOfMemory },
        .{ .key = "hide-caller-windows", .value = dbus.Variant.of(a, hide_caller) catch return error.OutOfMemory },
    };
    return capture(a, bus, shot.CaptureScreen, name, &opts);
}

fn capture(a: Allocator, bus: *dbus.Connection, comptime m: dbus.Method, target: []const u8, opts: []const Entry) Error!Image {
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Refused;
    defer _ = linux.close(fds[0]);
    var write_open = true;
    defer if (write_open) {
        _ = linux.close(fds[1]);
    };
    const reply = bus.callTyped(a, service, object_path, m, .{ target, opts, dbus.Fd{ .fd = fds[1] } }, struct { []const Entry }, timeout_ms) catch |e| return switch (e) {
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Refused,
    };
    // KWin holds its own copy: the end of its write is the pipe's end.
    _ = linux.close(fds[1]);
    write_open = false;
    var kind: []const u8 = "";
    var width: u32 = 0;
    var height: u32 = 0;
    var stride: u32 = 0;
    var format: u32 = 0;
    var scale: f64 = 1;
    for (reply[0]) |e| {
        if (std.mem.eql(u8, e.key, "type")) kind = e.value.as([]const u8) catch "";
        if (std.mem.eql(u8, e.key, "width")) width = e.value.as(u32) catch 0;
        if (std.mem.eql(u8, e.key, "height")) height = e.value.as(u32) catch 0;
        if (std.mem.eql(u8, e.key, "stride")) stride = e.value.as(u32) catch 0;
        if (std.mem.eql(u8, e.key, "format")) format = e.value.as(u32) catch 0;
        if (std.mem.eql(u8, e.key, "scale")) scale = e.value.as(f64) catch 1;
    }
    if (!std.mem.eql(u8, kind, "raw") or width == 0 or height == 0 or stride < width * 4) return error.Format;
    const len = @as(usize, stride) * height;
    const pixels = try a.alloc(u8, len);
    try readAll(fds[0], pixels);
    try toBgrx(@fromBackingInt(@intCast(format)), pixels, width, height, stride);
    return .{ .pixels = pixels, .width = width, .height = height, .stride = stride, .scale = scale };
}

/// Reads `out.len` bytes, `timeout_ms` at most.
fn readAll(fd: i32, out: []u8) Error!void {
    const until = sock.nowNs() + timeout_ms * std.time.ns_per_ms;
    var off: usize = 0;
    while (off < out.len) {
        const now = sock.nowNs();
        if (now >= until) return error.Timeout;
        var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&pfd, 1, @intCast(@max(1, (until - now) / std.time.ns_per_ms)));
        const n = linux.read(fd, out[off..].ptr, out.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.Format;
                off += n;
            },
            .INTR, .AGAIN => {},
            else => return error.Refused,
        }
    }
}

/// QImage's 32-bit formats to BGRx in place. The ARGB32 family is a
/// native-endian 0xAARRGGBB word, B G R A in memory here; the RGBA8888
/// family is R G B A bytes.
pub fn toBgrx(format: Format, pixels: []u8, width: u32, height: u32, stride: usize) Error!void {
    switch (format) {
        .rgb32, .argb32, .argb32_premultiplied => {},
        .rgbx8888, .rgba8888, .rgba8888_premultiplied => for (0..height) |y| {
            const row = pixels[y * stride ..][0 .. @as(usize, width) * 4];
            var i: usize = 0;
            while (i < row.len) : (i += 4) std.mem.swap(u8, &row[i], &row[i + 2]);
        },
        _ => return error.Format,
    }
}

test "RGBA8888 rows become BGRx, ARGB32 ones stay" {
    var px = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255, 9, 9 };
    try toBgrx(.rgba8888_premultiplied, &px, 2, 1, 10);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255, 6, 5, 4, 255, 9, 9 }, &px);
    try toBgrx(.argb32_premultiplied, &px, 2, 1, 10);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255, 6, 5, 4, 255, 9, 9 }, &px);
    try std.testing.expectError(error.Format, toBgrx(@fromBackingInt(@intCast(23)), &px, 2, 1, 10));
}
