//! A kernel input device made through uinput, for probe A24 (US-083). Its
//! events take the path of a real mouse or keyboard: evdev, libinput,
//! Mutter, then the extension, which sees a device node
//! (`/dev/input/eventN`) and classifies them physical. Only a build with
//! -Dtest-hooks=true references this file (decision 0014, P12): a shipped
//! server cannot make input that the kill switch takes for the user's.
//! Structures, codes and ioctl requests come from the kernel headers
//! (`uinput.h`, translated by build.zig).

const std = @import("std");
const linux = std.os.linux;
const c = @import("uinput_h");

pub const Error = error{ NoAccess, Ioctl, Write };

pub const Kind = enum { pointer, keyboard };

pub const Device = struct {
    fd: i32,
    kind: Kind,

    /// Creates the device; the compositor sees it once libinput adds it.
    pub fn create(kind: Kind, name: []const u8) Error!Device {
        const rc = linux.open("/dev/uinput", .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.NoAccess;
        const fd: i32 = @intCast(rc);
        errdefer _ = linux.close(fd);
        try ioctl(fd, c.UI_SET_EVBIT, c.EV_SYN);
        try ioctl(fd, c.UI_SET_EVBIT, c.EV_KEY);
        switch (kind) {
            .pointer => {
                // libinput takes a device with relative axes and a left
                // button for a mouse.
                try ioctl(fd, c.UI_SET_EVBIT, c.EV_REL);
                try ioctl(fd, c.UI_SET_RELBIT, c.REL_X);
                try ioctl(fd, c.UI_SET_RELBIT, c.REL_Y);
                for ([_]c_int{ c.BTN_LEFT, c.BTN_RIGHT, c.BTN_MIDDLE }) |b| try ioctl(fd, c.UI_SET_KEYBIT, b);
            },
            .keyboard => {
                // A keyboard to libinput: the letter keys, and F15, the
                // one key the probe presses (bound to nothing).
                var k: c_int = c.KEY_ESC;
                while (k <= c.KEY_F15) : (k += 1) try ioctl(fd, c.UI_SET_KEYBIT, k);
            },
        }
        var setup: c.struct_uinput_setup = std.mem.zeroes(c.struct_uinput_setup);
        setup.id.bustype = c.BUS_VIRTUAL;
        setup.id.vendor = 0x6e63; // "nc"
        setup.id.product = if (kind == .pointer) 1 else 2;
        const n = @min(name.len, setup.name.len - 1);
        @memcpy(setup.name[0..n], name[0..n]);
        if (linux.errno(linux.ioctl(fd, @intCast(c.UI_DEV_SETUP), @intFromPtr(&setup))) != .SUCCESS) return error.Ioctl;
        if (linux.errno(linux.ioctl(fd, @intCast(c.UI_DEV_CREATE), 0)) != .SUCCESS) return error.Ioctl;
        return .{ .fd = fd, .kind = kind };
    }

    /// Removes the device: libinput releases whatever it still held.
    pub fn destroy(d: *Device) void {
        _ = linux.ioctl(d.fd, @intCast(c.UI_DEV_DESTROY), 0);
        _ = linux.close(d.fd);
        d.fd = -1;
    }

    fn emit(d: *Device, kind: c_int, code: c_int, value: i32) Error!void {
        var ev: c.struct_input_event = std.mem.zeroes(c.struct_input_event);
        ev.type = @intCast(kind);
        ev.code = @intCast(code);
        ev.value = value;
        const bytes = std.mem.asBytes(&ev);
        if (linux.errno(linux.write(d.fd, bytes.ptr, bytes.len)) != .SUCCESS) return error.Write;
    }

    fn sync(d: *Device) Error!void {
        try d.emit(c.EV_SYN, c.SYN_REPORT, 0);
    }

    /// A relative motion of the pointer device.
    pub fn move(d: *Device, dx: i32, dy: i32) Error!void {
        try d.emit(c.EV_REL, c.REL_X, dx);
        try d.emit(c.EV_REL, c.REL_Y, dy);
        try d.sync();
    }

    /// Presses or releases key `code` (evdev) on the keyboard device.
    pub fn key(d: *Device, code: u32, pressed: bool) Error!void {
        try d.emit(c.EV_KEY, @intCast(code), @intFromBool(pressed));
        try d.sync();
    }

    /// Presses and releases F15 on the keyboard device.
    pub fn tapF15(d: *Device) Error!void {
        try d.emit(c.EV_KEY, c.KEY_F15, 1);
        try d.sync();
        try d.emit(c.EV_KEY, c.KEY_F15, 0);
        try d.sync();
    }
};

fn ioctl(fd: i32, request: anytype, arg: c_int) Error!void {
    if (linux.errno(linux.ioctl(fd, @intCast(request), @intCast(arg))) != .SUCCESS) return error.Ioctl;
}

test "the requests and the event come from the kernel headers" {
    // The values the kernel defines on every Linux architecture Zig builds.
    try std.testing.expectEqual(@as(u32, 0x5501), @as(u32, @intCast(c.UI_DEV_CREATE)));
    try std.testing.expectEqual(@as(u32, 0x405c5503), @as(u32, @intCast(c.UI_DEV_SETUP)));
    try std.testing.expectEqual(@as(c_int, 185), c.KEY_F15);
    try std.testing.expectEqual(@as(usize, @sizeOf(linux.timeval) + 8), @sizeOf(c.struct_input_event));
}
