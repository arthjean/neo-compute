//! `--physical-input evdev` (decision 0014 P2 and P3, US-130, and the
//! reader US-121 shares under wlroots): the user's mice and touchpads read
//! from `/dev/input`, the one source that tells a gesture of the hand from
//! an injected one. An EIS or virtual pointer creates no evdev event
//! (A42), so every event read here is physical.
//!
//! Only nodes udev marks `ID_INPUT_MOUSE` or `ID_INPUT_TOUCHPAD` are opened
//! (`/run/udev/data/c13:<minor>`), never one marked `ID_INPUT_KEYBOARD`,
//! and a node that reports any letter key (`KEY_A` to `KEY_Z` in
//! `EVIOCGBIT`) is closed unread, even marked as a pointer: reading it
//! would give keystrokes. The README's udev rule
//! (`tools/udev/70-neo-compute-pointers.rules`) grants the read of those
//! nodes alone. Event times are CLOCK_MONOTONIC (`EVIOCSCLOCKID`), the
//! clock libinput gives the compositor, so that a click a Wayland surface
//! receives can be paired with its evdev events (A48).

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const EV_SYN = 0x00;
pub const EV_KEY = 0x01;
pub const EV_REL = 0x02;
pub const EV_ABS = 0x03;
pub const SYN_REPORT = 0;
pub const REL_X = 0x00;
pub const REL_Y = 0x01;
pub const ABS_X = 0x00;
pub const ABS_Y = 0x01;
pub const BTN_MISC = 0x100;
pub const BTN_LEFT = 0x110;
pub const BTN_TOUCH = 0x14a;
pub const BTN_TOOL_FINGER = 0x145;

/// The evdev codes of the letter keys: a node that has one is a keyboard.
pub const letter_keys = [_]u16{ 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 30, 31, 32, 33, 34, 35, 36, 37, 38, 44, 45, 46, 47, 48, 49, 50 };

pub const InputEvent = extern struct {
    sec: i64,
    usec: i64,
    type: u16,
    code: u16,
    value: i32,
};

pub const AbsInfo = extern struct {
    value: i32,
    minimum: i32,
    maximum: i32,
    fuzz: i32,
    flat: i32,
    resolution: i32,
};

fn ioc(dir: u32, nr: u32, size: u32) u32 {
    return (dir << 30) | (size << 16) | (@as(u32, 'E') << 8) | nr;
}
const ioc_read = 2;
const ioc_write = 1;

pub fn eviocgbit(kind: u32, len: u32) u32 {
    return ioc(ioc_read, 0x20 + kind, len);
}
pub fn eviocgabs(abs: u32) u32 {
    return ioc(ioc_read, 0x40 + abs, @sizeOf(AbsInfo));
}
pub const eviocsclockid = ioc(ioc_write, 0xa0, @sizeOf(c_int));
pub fn eviocgname(len: u32) u32 {
    return ioc(ioc_read, 0x06, len);
}

pub const Kind = enum { mouse, touchpad };

/// What udev's database says of a node: a pointer to read, or null.
pub fn classify(udev_data: []const u8) ?Kind {
    var mouse = false;
    var touchpad = false;
    var it = std.mem.splitScalar(u8, udev_data, '\n');
    while (it.next()) |line| {
        if (std.mem.eql(u8, line, "E:ID_INPUT_KEYBOARD=1")) return null;
        if (std.mem.eql(u8, line, "E:ID_INPUT_MOUSE=1")) mouse = true;
        if (std.mem.eql(u8, line, "E:ID_INPUT_TOUCHPAD=1")) touchpad = true;
    }
    if (touchpad) return .touchpad;
    if (mouse) return .mouse;
    return null;
}

/// Whether the key bits of a node (`EVIOCGBIT(EV_KEY)`) hold a letter key.
pub fn hasLetters(key_bits: []const u8) bool {
    for (letter_keys) |k| {
        const byte = k / 8;
        if (byte < key_bits.len and key_bits[byte] & (@as(u8, 1) << @intCast(k % 8)) != 0) return true;
    }
    return false;
}

/// A gesture: a motion in logical pixels, or a button.
pub const Event = struct {
    /// CLOCK_MONOTONIC of the event, from the kernel.
    ns: u64,
    kind: union(enum) {
        motion: [2]f32,
        button: struct { code: u16, down: bool },
    },
};

/// Turns one device's raw events into gestures, frame by frame.
pub const Decoder = struct {
    /// The absolute axes' ranges, for a tablet or touchpad.
    abs_x: ?AbsInfo = null,
    abs_y: ?AbsInfo = null,
    /// The display extent an absolute axis maps onto (logical pixels).
    extent: [2]f32 = .{ 1280, 800 },
    kind: Kind = .mouse,
    rel: [2]i32 = .{ 0, 0 },
    abs: [2]?i32 = .{ null, null },
    last_abs: [2]?f32 = .{ null, null },
    /// A touchpad's finger lifted: its next position starts anew.
    touching: bool = true,
    pending_buttons: [8]struct { code: u16, down: bool } = undefined,
    pending_len: usize = 0,

    /// Takes the axes' current values (`AbsInfo.value`) as the last
    /// position.
    pub fn place(d: *Decoder) void {
        inline for (0..2) |i| {
            const info = if (i == 0) d.abs_x else d.abs_y;
            if (info) |r| {
                const span: f32 = @floatFromInt(@max(1, r.maximum - r.minimum + 1));
                d.last_abs[i] = @as(f32, @floatFromInt(r.value - r.minimum)) * d.extent[i] / span;
            }
        }
    }

    /// Feeds one event; at a frame's end, appends its gestures to `out`.
    pub fn feed(d: *Decoder, e: InputEvent, out: *std.ArrayList(Event), a: Allocator) !void {
        switch (e.type) {
            EV_REL => switch (e.code) {
                REL_X => d.rel[0] += e.value,
                REL_Y => d.rel[1] += e.value,
                else => {},
            },
            EV_ABS => switch (e.code) {
                ABS_X => d.abs[0] = e.value,
                ABS_Y => d.abs[1] = e.value,
                else => {},
            },
            EV_KEY => {
                if (e.code == BTN_TOUCH) {
                    d.touching = e.value != 0;
                    if (!d.touching) d.last_abs = .{ null, null };
                    return;
                }
                if (e.code >= BTN_MISC and e.code < BTN_TOOL_FINGER and e.value != 2 and d.pending_len < d.pending_buttons.len) {
                    d.pending_buttons[d.pending_len] = .{ .code = e.code, .down = e.value != 0 };
                    d.pending_len += 1;
                }
            },
            EV_SYN => if (e.code == SYN_REPORT) try d.frame(nsOf(e), out, a),
            else => {},
        }
    }

    fn frame(d: *Decoder, ns: u64, out: *std.ArrayList(Event), a: Allocator) !void {
        var dx: f32 = @floatFromInt(d.rel[0]);
        var dy: f32 = @floatFromInt(d.rel[1]);
        d.rel = .{ 0, 0 };
        inline for (0..2) |i| if (d.abs[i]) |v| {
            const info = if (i == 0) d.abs_x else d.abs_y;
            if (info) |r| {
                const span: f32 = @floatFromInt(@max(1, r.maximum - r.minimum + 1));
                const px = @as(f32, @floatFromInt(v - r.minimum)) * d.extent[i] / span;
                if (d.last_abs[i]) |prev| {
                    if (i == 0) dx += px - prev else dy += px - prev;
                }
                d.last_abs[i] = px;
            }
            d.abs[i] = null;
        };
        if (dx != 0 or dy != 0) try out.append(a, .{ .ns = ns, .kind = .{ .motion = .{ dx, dy } } });
        for (d.pending_buttons[0..d.pending_len]) |b| try out.append(a, .{ .ns = ns, .kind = .{ .button = .{ .code = b.code, .down = b.down } } });
        d.pending_len = 0;
    }
};

pub fn nsOf(e: InputEvent) u64 {
    return @as(u64, @intCast(e.sec)) * std.time.ns_per_s + @as(u64, @intCast(e.usec)) * std.time.ns_per_us;
}

/// One opened pointer node.
pub const Device = struct {
    fd: i32,
    path_buf: [32]u8 = undefined,
    path_len: usize = 0,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    decoder: Decoder = .{},

    pub fn path(d: *const Device) []const u8 {
        return d.path_buf[0..d.path_len];
    }

    pub fn name(d: *const Device) []const u8 {
        return d.name_buf[0..d.name_len];
    }
};

/// What a scan of `/dev/input` found.
pub const Scan = struct {
    devices: [16]Device = undefined,
    len: usize = 0,
    /// Pointer nodes udev names that this process may not read (the udev
    /// rule is missing).
    unreadable: u32 = 0,
    /// Pointer nodes closed for their letter keys.
    keyboards: u32 = 0,

    pub fn slice(s: *Scan) []Device {
        return s.devices[0..s.len];
    }

    pub fn close(s: *Scan) void {
        for (s.slice()) |d| _ = linux.close(d.fd);
        s.len = 0;
    }
};

fn readSmall(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const got = linux.read(fd, buf[n..].ptr, buf.len - n);
        if (linux.errno(got) != .SUCCESS or got == 0) break;
        n += got;
    }
    return buf[0..n];
}

/// Opens every pointer node of `/dev/input` this process may read, in
/// `dir` (`/dev/input`, or a test's folder) with udev's database in
/// `udev_dir` (`/run/udev/data`).
pub fn scan(out: *Scan, dir: []const u8, udev_dir: []const u8, extent: [2]f32) void {
    var n: u32 = 0;
    while (n < 64) : (n += 1) {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/event{d}", .{ dir, n }, 0) catch continue;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .TYPE = true }, &st)) != .SUCCESS) continue;
        if (st.rdev_major != 13) continue;
        const minor = st.rdev_minor;
        var udev_path: [96]u8 = undefined;
        const up = std.fmt.bufPrintSentinel(&udev_path, "{s}/c13:{d}", .{ udev_dir, minor }, 0) catch continue;
        var data_buf: [4096]u8 = undefined;
        const data = readSmall(up, &data_buf) orelse continue;
        const kind = classify(data) orelse continue;
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) {
            out.unreadable += 1;
            continue;
        }
        const fd: i32 = @intCast(rc);
        var keys: [96]u8 = @splat(0);
        _ = linux.ioctl(fd, eviocgbit(EV_KEY, keys.len), @intFromPtr(&keys));
        if (hasLetters(&keys)) {
            _ = linux.close(fd);
            out.keyboards += 1;
            continue;
        }
        if (out.len == out.devices.len) {
            _ = linux.close(fd);
            continue;
        }
        var clock: c_int = @intCast(@backingInt(linux.CLOCK.MONOTONIC));
        _ = linux.ioctl(fd, eviocsclockid, @intFromPtr(&clock));
        var d: Device = .{ .fd = fd };
        d.path_len = @min(path.len, d.path_buf.len);
        @memcpy(d.path_buf[0..d.path_len], path[0..d.path_len]);
        var name_buf: [64]u8 = @splat(0);
        _ = linux.ioctl(fd, eviocgname(name_buf.len), @intFromPtr(&name_buf));
        const nm = std.mem.sliceTo(&name_buf, 0);
        d.name_len = nm.len;
        @memcpy(d.name_buf[0..nm.len], nm);
        d.decoder = .{ .kind = kind, .extent = extent };
        var evbits: [4]u8 = @splat(0);
        _ = linux.ioctl(fd, eviocgbit(0, evbits.len), @intFromPtr(&evbits));
        if (evbits[0] & (1 << EV_ABS) != 0) {
            var ax: AbsInfo = undefined;
            var ay: AbsInfo = undefined;
            if (linux.errno(linux.ioctl(fd, eviocgabs(ABS_X), @intFromPtr(&ax))) == .SUCCESS) d.decoder.abs_x = ax;
            if (linux.errno(linux.ioctl(fd, eviocgabs(ABS_Y), @intFromPtr(&ay))) == .SUCCESS) d.decoder.abs_y = ay;
            // A tablet's first motion is measured from where it is now; a
            // touchpad's finger starts anew at each touch.
            if (kind == .mouse) d.decoder.place();
        }
        out.devices[out.len] = d;
        out.len += 1;
    }
}

/// `--physical-input simulated` (P12, US-110): a FIFO at `path` that a
/// test bench writes `input_event` records into, read as one relative
/// mouse. Opened read and write, so that no writer leaves it at its end.
/// Only a `-Dtest-hooks` build in a bench calls it (`benchOnly`).
pub fn simulated(out: *Scan, path: [:0]const u8) bool {
    if (out.len == out.devices.len) return false;
    _ = linux.unlink(path);
    if (linux.errno(linux.mknodat(linux.AT.FDCWD, path, linux.S.IFIFO | 0o600, 0)) != .SUCCESS) return false;
    const rc = linux.open(path, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    var d: Device = .{ .fd = @intCast(rc) };
    d.path_len = @min(path.len, d.path_buf.len);
    @memcpy(d.path_buf[0..d.path_len], path[0..d.path_len]);
    const name = "simulated (test bench)";
    d.name_len = name.len;
    @memcpy(d.name_buf[0..name.len], name);
    out.devices[out.len] = d;
    out.len += 1;
    return true;
}

/// P12: a simulated physical source only in a test bench of
/// tools/linux-session, `NC_SESSION` set and `XDG_RUNTIME_DIR` under
/// `/run/user/<uid>/nc-`.
pub fn inBench(env: *const std.process.Environ.Map) bool {
    if (env.get("NC_SESSION") == null) return false;
    const rt = env.get("XDG_RUNTIME_DIR") orelse return false;
    var buf: [64]u8 = undefined;
    const prefix = std.fmt.bufPrint(&buf, "/run/user/{d}/nc-", .{linux.getuid()}) catch return false;
    return std.mem.startsWith(u8, rt, prefix) and std.mem.indexOf(u8, rt, "..") == null;
}

/// Where the simulated source of process `pid` lies.
pub fn simulatedPath(buf: []u8, env: *const std.process.Environ.Map, pid: i32) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/nc-physical-{d}", .{ env.get("XDG_RUNTIME_DIR") orelse return null, pid }, 0) catch null;
}

/// One simulated gesture as `input_event` records, dated now.
pub fn simulatedEvents(out: []InputEvent, kind: union(enum) { motion: [2]i32, button: struct { code: u16, down: bool } }) []InputEvent {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    const at = struct {
        fn ev(t: linux.timespec, ty: u16, code: u16, v: i32) InputEvent {
            return .{ .sec = @intCast(t.sec), .usec = @intCast(@divTrunc(t.nsec, 1000)), .type = ty, .code = code, .value = v };
        }
    };
    var n: usize = 0;
    switch (kind) {
        .motion => |m| {
            out[n] = at.ev(ts, EV_REL, REL_X, m[0]);
            out[n + 1] = at.ev(ts, EV_REL, REL_Y, m[1]);
            n += 2;
        },
        .button => |b| {
            out[n] = at.ev(ts, EV_KEY, b.code, @intFromBool(b.down));
            n += 1;
        },
    }
    out[n] = at.ev(ts, EV_SYN, SYN_REPORT, 0);
    return out[0 .. n + 1];
}

/// Reads what a device has, without blocking, into gestures.
pub fn drain(d: *Device, out: *std.ArrayList(Event), a: Allocator) !bool {
    var buf: [64]InputEvent = undefined;
    while (true) {
        const n = linux.read(d.fd, @ptrCast(&buf), @sizeOf(@TypeOf(buf)));
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return true,
            // ENODEV: unplugged.
            else => return false,
        }
        if (n == 0) return false;
        for (buf[0 .. n / @sizeOf(InputEvent)]) |e| try d.decoder.feed(e, out, a);
    }
}

/// The key bits of sysfs' `capabilities/key` (hexadecimal words, the
/// highest first) as `EVIOCGBIT(EV_KEY)` gives them.
pub fn keyBitsOfSysfs(text: []const u8, out: []u8) void {
    @memset(out, 0);
    var words: [16]u64 = @splat(0);
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \n");
    while (it.next()) |w| : (n += 1) {
        if (n == words.len) return;
        words[n] = std.fmt.parseInt(u64, w, 16) catch 0;
    }
    for (0..n) |i| {
        const word = words[n - 1 - i];
        for (0..8) |b| {
            const at = i * 8 + b;
            if (at < out.len) out[at] = @truncate(word >> @intCast(b * 8));
        }
    }
}

const testing = std.testing;

fn ev(t: u16, c: u16, v: i32, us: i64) InputEvent {
    return .{ .sec = 10, .usec = us, .type = t, .code = c, .value = v };
}

test "udev's database marks the pointers to read, never a keyboard" {
    try testing.expectEqual(Kind.mouse, classify("E:ID_INPUT=1\nE:ID_INPUT_MOUSE=1\n").?);
    try testing.expectEqual(Kind.touchpad, classify("E:ID_INPUT=1\nE:ID_INPUT_TOUCHPAD=1\nE:ID_INPUT_MOUSE=1\n").?);
    try testing.expect(classify("E:ID_INPUT=1\nE:ID_INPUT_KEYBOARD=1\nE:ID_INPUT_MOUSE=1\n") == null);
    try testing.expect(classify("E:ID_INPUT=1\nE:ID_INPUT_KEY=1\n") == null);
}

test "a node with a letter key is a keyboard, a node with buttons only is not" {
    var bits: [96]u8 = @splat(0);
    bits[BTN_LEFT / 8] |= 1 << (BTN_LEFT % 8);
    try testing.expect(!hasLetters(&bits));
    bits[30 / 8] |= 1 << (30 % 8); // KEY_A
    try testing.expect(hasLetters(&bits));
}

test "a mouse's frames become motions and buttons with the kernel's time" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Decoder = .{};
    var out: std.ArrayList(Event) = .empty;
    for ([_]InputEvent{ ev(EV_REL, REL_X, 5, 100), ev(EV_REL, REL_Y, -3, 100), ev(EV_SYN, SYN_REPORT, 0, 100), ev(EV_KEY, BTN_LEFT, 1, 200), ev(EV_SYN, SYN_REPORT, 0, 200), ev(EV_KEY, BTN_LEFT, 2, 250), ev(EV_SYN, SYN_REPORT, 0, 250), ev(EV_KEY, BTN_LEFT, 0, 300), ev(EV_SYN, SYN_REPORT, 0, 300) }) |e| try d.feed(e, &out, a.allocator());
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqual(@as(f32, 5), out.items[0].kind.motion[0]);
    try testing.expectEqual(@as(f32, -3), out.items[0].kind.motion[1]);
    try testing.expectEqual(@as(u64, 10 * std.time.ns_per_s + 200 * std.time.ns_per_us), out.items[1].ns);
    try testing.expect(out.items[1].kind.button.down);
    try testing.expect(!out.items[2].kind.button.down);
}

test "a tablet's positions become motions in logical pixels; a touchpad's lifted finger starts anew" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const r: AbsInfo = .{ .value = 0, .minimum = 0, .maximum = 0x7fff, .fuzz = 0, .flat = 0, .resolution = 0 };
    var d: Decoder = .{ .abs_x = r, .abs_y = r, .extent = .{ 1280, 800 }, .kind = .touchpad };
    var out: std.ArrayList(Event) = .empty;
    // The first position only places the finger.
    for ([_]InputEvent{ ev(EV_ABS, ABS_X, 0x4000, 1), ev(EV_ABS, ABS_Y, 0x4000, 1), ev(EV_SYN, SYN_REPORT, 0, 1) }) |e| try d.feed(e, &out, a.allocator());
    try testing.expectEqual(@as(usize, 0), out.items.len);
    // 256 units of 32768 over 1280 px: 10 px.
    for ([_]InputEvent{ ev(EV_ABS, ABS_X, 0x4100, 2), ev(EV_SYN, SYN_REPORT, 0, 2) }) |e| try d.feed(e, &out, a.allocator());
    try testing.expectEqual(@as(f32, 10), out.items[0].kind.motion[0]);
    for ([_]InputEvent{ ev(EV_KEY, BTN_TOUCH, 0, 3), ev(EV_SYN, SYN_REPORT, 0, 3), ev(EV_ABS, ABS_X, 0x100, 4), ev(EV_SYN, SYN_REPORT, 0, 4) }) |e| try d.feed(e, &out, a.allocator());
    try testing.expectEqual(@as(usize, 1), out.items.len);
}

/// The devices and events a kde-vm run recorded
/// (`tests/linux/golden/evdev/capture.py`): QEMU's virtio tablet, mouse
/// and keyboard, and the gestures the launcher's hand sent.
const Golden = struct {
    gestures: []const []const u8,
    devices: []const struct {
        node: []const u8,
        name: []const u8,
        udev: []const u8,
        key_caps: []const u8,
        readable: bool,
        abs_x: ?[6]i32 = null,
        abs_y: ?[6]i32 = null,
    },
    events: std.json.ArrayHashMap([]const u8),
};

fn golden(a: Allocator) !Golden {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, "tests/linux/golden/evdev/vm.json", a, .limited(1 << 20));
    return std.json.parseFromSliceLeaky(Golden, a, bytes, .{});
}

fn absOf(v: [6]i32) AbsInfo {
    return .{ .value = v[0], .minimum = v[1], .maximum = v[2], .fuzz = v[3], .flat = v[4], .resolution = v[5] };
}

fn eventsOf(a: Allocator, b64: []const u8) ![]const InputEvent {
    const dec = std.base64.standard.Decoder;
    const raw = try a.alignedAlloc(u8, .of(InputEvent), try dec.calcSizeForSlice(b64));
    try dec.decode(raw, b64);
    return @as([*]const InputEvent, @ptrCast(raw.ptr))[0 .. raw.len / @sizeOf(InputEvent)];
}

test "recorded devices: the tablet and the mouse are read, the keyboard and the power button never" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const g = try golden(arena.allocator());
    var read: u32 = 0;
    for (g.devices) |d| {
        var bits: [96]u8 = undefined;
        keyBitsOfSysfs(d.key_caps, &bits);
        const kind = classify(d.udev);
        const opened = kind != null and !hasLetters(&bits);
        if (std.mem.eql(u8, d.name, "QEMU Virtio Keyboard")) {
            try testing.expect(hasLetters(&bits));
            try testing.expect(!opened);
            // The udev rule grants no read of it either.
            try testing.expect(!d.readable);
        } else if (std.mem.startsWith(u8, d.name, "QEMU Virtio")) {
            try testing.expect(opened);
            try testing.expect(d.readable);
            read += 1;
        } else try testing.expect(!opened);
    }
    try testing.expectEqual(@as(u32, 2), read);
}

test "recorded events: the hand's gestures come back as motions and buttons" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try golden(a);
    var tablet: ?Decoder = null;
    var mouse: ?Decoder = null;
    var tablet_node: []const u8 = "";
    var mouse_node: []const u8 = "";
    for (g.devices) |d| {
        if (std.mem.eql(u8, d.name, "QEMU Virtio Tablet")) {
            tablet = .{ .abs_x = absOf(d.abs_x.?), .abs_y = absOf(d.abs_y.?), .extent = .{ 1280, 800 } };
            tablet_node = d.node;
        } else if (std.mem.eql(u8, d.name, "QEMU Virtio Mouse")) {
            mouse = .{};
            mouse_node = d.node;
        }
    }
    // move 100 100 places the tablet, move 200 150 moves it 100 and 50 px.
    var out: std.ArrayList(Event) = .empty;
    for (try eventsOf(a, g.events.map.get(tablet_node).?)) |e| try tablet.?.feed(e, &out, a);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectApproxEqAbs(@as(f32, 100), out.items[0].kind.motion[0], 0.1);
    try testing.expectApproxEqAbs(@as(f32, 50), out.items[0].kind.motion[1], 0.1);
    // Buttons and relative motions on the mouse, in order.
    out.clearRetainingCapacity();
    for (try eventsOf(a, g.events.map.get(mouse_node).?)) |e| try mouse.?.feed(e, &out, a);
    try testing.expectEqual(@as(usize, 6), out.items.len);
    try testing.expect(out.items[0].kind.button.code == BTN_LEFT and out.items[0].kind.button.down);
    try testing.expect(out.items[1].kind.button.code == BTN_LEFT and !out.items[1].kind.button.down);
    try testing.expectEqual([2]f32{ 5, -3 }, out.items[2].kind.motion);
    try testing.expectEqual([2]f32{ 9, 0 }, out.items[3].kind.motion);
    try testing.expect(out.items[4].kind.button.code == BTN_LEFT + 1 and out.items[4].kind.button.down);
    try testing.expect(out.items[5].ns > out.items[0].ns);
}
