//! Physical gestures in a `kde` test session (US-105, decision 0014): the
//! KWin under test draws into a full-screen window of a host KWin, on the
//! host's bus (`NC_HOST_BUS`). What the host's EIS sends reaches the KWin
//! under test as the pointer and keys of its own seat, the way a user's
//! mouse reaches it through its backend, never through its EIS: for the
//! kill switch and the probe, these are physical. Both are 1280x800, so a
//! host point is the same point under test. Outside a test session there
//! is no host bus, and nothing here acts.
//!
//! In the `kde-vm` bench (US-129) the hand is the launcher's: each gesture
//! goes over vsock to it, and QEMU sends it to the VM's virtio tablet,
//! mouse or keyboard, evdev devices for the guest, so physical in every
//! sense. Only that bench creates `/run/nc/bench` and `/run/nc/hand`, from
//! the hypervisor's fw_cfg, as root.

const std = @import("std");
const dbus = @import("../wire/dbus.zig");
const ei = @import("../wire/ei.zig");
const sock = @import("../wire/sock.zig");
const Allocator = std.mem.Allocator;

const kwin_eis = dbus.ifaces.org_kde_KWin_EIS_RemoteDesktop;

/// Never closed: see `Hand.open`.
var anchor: ?Hand = null;
var anchor_busy: std.atomic.Value(bool) = .init(false);

/// The `kde-vm` bench's marker: `/run/nc/bench` reads `kde-vm`.
pub fn inVm() bool {
    var buf: [16]u8 = undefined;
    const got = readSmall("/run/nc/bench", &buf) orelse return false;
    return std.mem.eql(u8, std.mem.trim(u8, got, " \n"), "kde-vm");
}

fn readSmall(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const linux = std.os.linux;
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}

/// The launcher's hand port in the `kde-vm` bench.
fn vmPort() ?u32 {
    if (!inVm()) return null;
    var buf: [16]u8 = undefined;
    const got = readSmall("/run/nc/hand", &buf) orelse return null;
    return std.fmt.parseInt(u32, std.mem.trim(u8, got, " \n"), 10) catch null;
}

pub const Hand = struct {
    bus: dbus.Connection = undefined,
    ctx: ei.Context = undefined,
    cookie: i32 = 0,
    /// The launcher's vsock connection in the `kde-vm` bench, else -1.
    vm: i32 = -1,
    /// The tablet's last position: the kernel drops an absolute event
    /// whose value did not change, so the same point is reached through
    /// its neighbor.
    vm_at: ?[2]i32 = null,

    /// The host's EIS, or null outside a `kde` test session.
    ///
    /// The first call also opens an anchor context that stays until the
    /// process ends: KWin 6.8.3's Wayland backend, which the KWin under
    /// test runs on, crashes at its next cursor frame once the host seat
    /// loses its last pointer (`WaylandEglCursorLayer::endFrame` on a
    /// destroyed `wl_pointer`, measured). A hand closed while the anchor
    /// stays never takes the seat's pointer with it.
    pub fn open(gpa: Allocator, env: *const std.process.Environ.Map) ?Hand {
        if (vmPort()) |port| return openVm(port);
        const address = env.get("NC_HOST_BUS") orelse return null;
        while (anchor_busy.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer anchor_busy.store(false, .release);
        // Its memory is the process's to the end, outside the caller's
        // allocator.
        if (anchor == null) anchor = openAt(std.heap.page_allocator, address) orelse return null;
        return openAt(gpa, address);
    }

    /// An EIS context of the KWin under test itself: an injector other
    /// than the server (the probe's, the bench's second context).
    pub fn openSession(gpa: Allocator, env: *const std.process.Environ.Map) ?Hand {
        return openAt(gpa, env.get("DBUS_SESSION_BUS_ADDRESS") orelse return null);
    }

    fn openAt(gpa: Allocator, address: []const u8) ?Hand {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var bus = dbus.Connection.open(gpa, address, 1000) catch return null;
        const got = bus.callTyped(arena.allocator(), "org.kde.KWin", "/org/kde/KWin/EIS/RemoteDesktop", kwin_eis.connectToEIS, .{@as(i32, 0x7f)}, struct { dbus.Fd, i32 }, 1000) catch {
            bus.deinit();
            return null;
        };
        var ctx = ei.Context.init(gpa, got[0].fd, &.{ .pointer_absolute, .button, .scroll, .keyboard }) catch {
            _ = std.os.linux.close(got[0].fd);
            bus.deinit();
            return null;
        };
        const ready = blk: {
            ctx.waitReady(sock.deadlineIn(3000)) catch break :blk false;
            const abs = ctx.waitDevice(.pointer_absolute, sock.deadlineIn(3000)) catch break :blk false;
            ctx.start(abs) catch break :blk false;
            const kbd = ctx.waitDevice(.keyboard, sock.deadlineIn(3000)) catch break :blk false;
            ctx.start(kbd) catch break :blk false;
            break :blk true;
        };
        if (!ready) {
            ctx.deinit();
            bus.deinit();
            return null;
        }
        return .{ .bus = bus, .ctx = ctx, .cookie = got[1] };
    }

    fn openVm(port: u32) ?Hand {
        const linux = std.os.linux;
        const rc = linux.socket(linux.AF.VSOCK, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        const fd: i32 = @intCast(rc);
        const sa: linux.sockaddr.vm = .{ .port = port, .cid = 2, .flags = 0 };
        if (linux.errno(linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.vm))) != .SUCCESS) {
            _ = linux.close(fd);
            return null;
        }
        return .{ .vm = fd };
    }

    /// One request to the launcher's hand; true once QEMU took it.
    fn ask(h: *Hand, comptime fmt: []const u8, args: anytype) bool {
        const linux = std.os.linux;
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return false;
        var off: usize = 0;
        while (off < line.len) {
            const n = linux.write(h.vm, line[off..].ptr, line.len - off);
            if (linux.errno(n) != .SUCCESS) return false;
            off += n;
        }
        var reply: [64]u8 = undefined;
        var got: usize = 0;
        while (got == 0 or reply[got - 1] != '\n') {
            const n = linux.read(h.vm, reply[got..].ptr, reply.len - got);
            if (linux.errno(n) != .SUCCESS or n == 0) return false;
            got += n;
            if (got == reply.len) return false;
        }
        return std.mem.startsWith(u8, reply[0..got], "ok");
    }

    /// A relative motion of the VM's mouse, in device units (`kde-vm`
    /// only: libinput accelerates it).
    pub fn moveBy(h: *Hand, dx: i32, dy: i32) bool {
        if (h.vm < 0) return false;
        return h.ask("rel {d} {d}", .{ dx, dy });
    }

    pub fn close(h: *Hand) void {
        if (h.vm >= 0) {
            _ = std.os.linux.close(h.vm);
            h.vm = -1;
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(h.bus.gpa);
        defer arena.deinit();
        h.ctx.close();
        h.ctx.deinit();
        _ = h.bus.callTyped(arena.allocator(), "org.kde.KWin", "/org/kde/KWin/EIS/RemoteDesktop", kwin_eis.disconnect, .{h.cookie}, struct {}, 500) catch {};
        h.bus.deinit();
    }

    /// The host's pointer to (x, y): the same point under test.
    pub fn moveTo(h: *Hand, x: f32, y: f32) bool {
        if (h.vm >= 0) {
            const at: [2]i32 = .{ @intFromFloat(@round(x)), @intFromFloat(@round(y)) };
            if (h.vm_at) |last| if (last[0] == at[0] and last[1] == at[1]) {
                if (!h.ask("move {d} {d}", .{ if (at[0] > 0) at[0] - 1 else at[0] + 1, at[1] })) return false;
            };
            h.vm_at = at;
            return h.ask("move {d} {d}", .{ at[0], at[1] });
        }
        h.ctx.dispatch(sock.nowNs()) catch |e| if (e != error.Timeout) return false;
        const d = h.ctx.deviceWith(.pointer_absolute) orelse return false;
        h.ctx.moveTo(d, x, y) catch return false;
        h.ctx.frame(d, ei.Context.nowUs()) catch return false;
        return true;
    }

    /// A key (evdev code) pressed or released on the host's keyboard.
    pub fn key(h: *Hand, code: u32, press: bool) bool {
        if (h.vm >= 0) return h.ask("key {d} {d}", .{ code, @intFromBool(press) });
        h.ctx.dispatch(sock.nowNs()) catch |e| if (e != error.Timeout) return false;
        const d = h.ctx.deviceWith(.keyboard) orelse return false;
        h.ctx.key(d, code, press) catch return false;
        h.ctx.frame(d, ei.Context.nowUs()) catch return false;
        return true;
    }

    /// A button (evdev code) pressed or released.
    pub fn button(h: *Hand, code: u32, press: bool) bool {
        if (h.vm >= 0) return h.ask("button {d} {d}", .{ code, @intFromBool(press) });
        h.ctx.dispatch(sock.nowNs()) catch |e| if (e != error.Timeout) return false;
        const d = h.ctx.deviceWith(.button) orelse return false;
        h.ctx.button(d, code, press) catch return false;
        h.ctx.frame(d, ei.Context.nowUs()) catch return false;
        return true;
    }
};
