//! The release guardian of wlroots' virtual input (US-121, decision 0014
//! T13, A37).
//!
//! wlroots keeps a key of a virtual keyboard pressed when its client dies:
//! the focused client repeats it (38 s measured, audit 4.3), and a new
//! client that presses then releases the same key ends it. `main` forks
//! this process at start, before any thread and before any filter, as it
//! does the launcher; it runs no program (`exec`). It opens its own Wayland
//! connection, its own virtual keyboard and pointer, and reads on a socket
//! pair the journal of what the server's virtual devices hold: one record
//! per key or button pressed or released. When the server's end closes
//! (the server exits, crashes or is killed), it presses then releases each
//! key and button the journal still holds, waits for the compositor's
//! answer to a sync, and exits.
//!
//! It calls `setsid`, so a signal to the server's process group does not
//! reach it, and keeps none of the server's descriptors but its own.

const std = @import("std");
const linux = std.os.linux;
const wl = @import("../wire/wayland.zig");
const sock = @import("../wire/sock.zig");
const xkb = @import("../wire/xkb.zig");

const ifc = wl.ifaces;

/// One journal record: a key (evdev code) or a button, pressed or released.
pub const Record = extern struct {
    kind: u8,
    down: u8,
    _pad: u16 = 0,
    code: u32,

    pub const key: u8 = 'k';
    pub const button: u8 = 'b';
};

/// The server's end of the journal, and the guardian's pid.
var channel: ?struct { fd: i32, pid: linux.pid_t } = null;

pub const absent_text = "Entrée wlroots refusée : le gardien de relâche n'a pas démarré avec le serveur. Relance le serveur.";

/// A wlroots session, as the environment names it before any detection.
pub fn wanted(env: *const std.process.Environ.Map) bool {
    if (env.get("SWAYSOCK") != null) return true;
    const desk = env.get("XDG_CURRENT_DESKTOP") orelse "";
    for ([_][]const u8{ "sway", "labwc", "wlroots" }) |n| if (std.ascii.findIgnoreCase(desk, n) != null) return true;
    return false;
}

/// Forks the guardian: called by `main` at start, before any thread.
pub fn start(env: *const std.process.Environ.Map) void {
    if (channel != null or !wanted(env) or env.get("WAYLAND_DISPLAY") == null) return;
    var sv: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &sv)) != .SUCCESS) return;
    const child = std.c.fork();
    if (child < 0) {
        _ = linux.close(sv[0]);
        _ = linux.close(sv[1]);
        std.debug.print("neo-compute: no release guardian: fork failed\n", .{});
        return;
    }
    if (child == 0) {
        _ = linux.close(sv[0]);
        guardianMain(sv[1], env);
    }
    _ = linux.close(sv[1]);
    channel = .{ .fd = sv[0], .pid = child };
}

/// Whether the guardian runs for this process.
pub fn running() bool {
    return channel != null;
}

pub fn pid() ?linux.pid_t {
    return if (channel) |c| c.pid else null;
}

/// Tells the guardian a key or button went down or up; false when the
/// journal is gone (the press must not go out then).
pub fn note(kind: u8, code: u32, down: bool) bool {
    const ch = channel orelse return false;
    const r: Record = .{ .kind = kind, .down = @intFromBool(down), .code = code };
    const rc = linux.sendto(ch.fd, std.mem.asBytes(&r), @sizeOf(Record), linux.MSG.NOSIGNAL, null, 0);
    return linux.errno(rc) == .SUCCESS;
}

// ---------------------------------------------------------------- guardian

fn guardianMain(fd_in: i32, env: *const std.process.Environ.Map) noreturn {
    _ = linux.setsid();
    // The journal on descriptor 3, every other one of the server closed,
    // stdin and stdout on /dev/null; stderr stays.
    var ch = fd_in;
    if (ch != 3) {
        if (linux.errno(linux.dup3(ch, 3, @bitCast(linux.O{ .CLOEXEC = true }))) != .SUCCESS) linux.exit_group(1);
        _ = linux.close(ch);
        ch = 3;
    }
    _ = linux.close_range(4, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false });
    const null_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(null_rc) == .SUCCESS) {
        const nfd: i32 = @intCast(null_rc);
        _ = linux.dup2(nfd, 0);
        _ = linux.dup2(nfd, 1);
        if (nfd > 2) _ = linux.close(nfd);
    }
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for ([_]std.posix.SIG{ .INT, .HUP, .TERM, .PIPE }) |sig| std.posix.sigaction(sig, &ignore, null);
    serve(std.heap.c_allocator, ch, env);
    linux.exit_group(0);
}

const Held = struct { kind: u8, code: u32 };

/// The guardian's own devices, ready before anything is held.
const Devices = struct {
    conn: wl.Connection,
    keyboard: u32 = 0,
    pointer: u32 = 0,

    fn open(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ?Devices {
        var d: Devices = .{ .conn = wl.Connection.connect(gpa, env) catch return null };
        const c = &d.conn;
        c.readRegistry(sock.deadlineIn(2000)) catch return null;
        const seat = c.bind(c.global("wl_seat") orelse return null, ifc.wl_seat) catch return null;
        if (c.global("zwp_virtual_keyboard_manager_v1")) |g| keyboard: {
            const mgr = c.bind(g, ifc.zwp_virtual_keyboard_manager_v1) catch return null;
            d.keyboard = c.newId(&ifc.zwp_virtual_keyboard_v1.interface) catch return null;
            c.request(mgr, ifc.zwp_virtual_keyboard_manager_v1.request.create_virtual_keyboard, &.{ .{ .object = seat }, .{ .new_id = d.keyboard } }) catch return null;
            // The session's layout: the server's base keymap.
            var lib = xkb.Lib.load(xkb.library_name) orelse {
                d.keyboard = 0;
                break :keyboard;
            };
            const km = xkb.Keymap.fromEnvironment(&lib) orelse {
                d.keyboard = 0;
                break :keyboard;
            };
            defer km.deinit();
            const text = km.asText(gpa) orelse return null;
            defer gpa.free(text);
            uploadKeymap(c, d.keyboard, text) catch return null;
        }
        if (c.global("zwlr_virtual_pointer_manager_v1")) |g| {
            const mgr = c.bind(g, ifc.zwlr_virtual_pointer_manager_v1) catch return null;
            d.pointer = c.newId(&ifc.zwlr_virtual_pointer_v1.interface) catch return null;
            c.request(mgr, ifc.zwlr_virtual_pointer_manager_v1.request.create_virtual_pointer, &.{ .{ .object = seat }, .{ .new_id = d.pointer } }) catch return null;
        }
        c.roundtrip(sock.deadlineIn(2000), null) catch return null;
        return d;
    }

    /// Presses then releases each held key and button: the compositor's
    /// seat ends what the dead client left pressed.
    fn release(d: *Devices, held: []const Held) void {
        const c = &d.conn;
        const t = nowMs();
        for (held) |h| switch (h.kind) {
            Record.key => if (d.keyboard != 0) {
                c.request(d.keyboard, ifc.zwp_virtual_keyboard_v1.request.key, &.{ .{ .uint = t }, .{ .uint = h.code }, .{ .uint = 1 } }) catch {};
                c.request(d.keyboard, ifc.zwp_virtual_keyboard_v1.request.key, &.{ .{ .uint = t }, .{ .uint = h.code }, .{ .uint = 0 } }) catch {};
                c.request(d.keyboard, ifc.zwp_virtual_keyboard_v1.request.modifiers, &.{ .{ .uint = 0 }, .{ .uint = 0 }, .{ .uint = 0 }, .{ .uint = 0 } }) catch {};
            },
            Record.button => if (d.pointer != 0) {
                for ([_]u32{ 1, 0 }) |state| {
                    c.request(d.pointer, ifc.zwlr_virtual_pointer_v1.request.button, &.{ .{ .uint = t }, .{ .uint = h.code }, .{ .uint = state } }) catch {};
                    c.request(d.pointer, ifc.zwlr_virtual_pointer_v1.request.frame, &.{}) catch {};
                }
            },
            else => {},
        };
        c.roundtrip(sock.deadlineIn(500), null) catch {};
    }
};

pub fn uploadKeymap(c: *wl.Connection, keyboard: u32, text: []const u8) wl.Error!void {
    const rc = linux.memfd_create("neo-compute-keymap", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.OutOfMemory;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var off: usize = 0;
    while (off < text.len) {
        const n = linux.write(fd, text[off..].ptr, text.len - off);
        if (linux.errno(n) != .SUCCESS) return error.OutOfMemory;
        off += n;
    }
    // The size counts the terminating zero the compositor reads.
    _ = linux.write(fd, "\x00", 1);
    // XKB_V1.
    try c.request(keyboard, ifc.zwp_virtual_keyboard_v1.request.keymap, &.{ .{ .uint = 1 }, .{ .fd = fd }, .{ .uint = @intCast(text.len + 1) } });
}

pub fn nowMs() u32 {
    return @truncate(sock.nowNs() / std.time.ns_per_ms);
}

fn serve(gpa: std.mem.Allocator, ch: i32, env: *const std.process.Environ.Map) void {
    var devices = Devices.open(gpa, env);
    var held: std.ArrayList(Held) = .empty;
    defer held.deinit(gpa);
    while (true) {
        var pfd = [2]linux.pollfd{
            .{ .fd = ch, .events = linux.POLL.IN, .revents = 0 },
            // The compositor's pings and errors.
            .{ .fd = if (devices) |*d| d.conn.fd else -1, .events = linux.POLL.IN, .revents = 0 },
        };
        const rc = linux.poll(&pfd, 2, -1);
        if (linux.errno(rc) != .SUCCESS) {
            if (linux.errno(rc) == .INTR) continue;
            break;
        }
        if (pfd[1].revents != 0) if (devices) |*d| {
            while (true) _ = d.conn.dispatch(sock.nowNs()) catch |e| {
                if (e != error.Timeout) {
                    d.conn.deinit();
                    devices = null;
                }
                break;
            };
        };
        if (pfd[0].revents == 0) continue;
        var r: Record = undefined;
        const n = linux.recvfrom(ch, std.mem.asBytes(&r), @sizeOf(Record), 0, null, null);
        if (linux.errno(n) == .INTR or linux.errno(n) == .AGAIN) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        if (n != @sizeOf(Record)) continue;
        const at = for (held.items, 0..) |h, i| {
            if (h.kind == r.kind and h.code == r.code) break i;
        } else null;
        if (r.down != 0) {
            if (at == null) held.append(gpa, .{ .kind = r.kind, .code = r.code }) catch {};
        } else if (at) |i| _ = held.swapRemove(i);
    }
    // The server's end closed: what it left held goes up.
    if (held.items.len == 0) return;
    if (devices == null) devices = Devices.open(gpa, env);
    if (devices) |*d| d.release(held.items);
}
