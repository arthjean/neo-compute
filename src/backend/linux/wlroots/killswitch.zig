//! The physical kill switch under wlroots (US-121, US-125, US-112,
//! decision 0014 P3): a thread that reads the user's mice and touchpads
//! (`--physical-input evdev`, or the bench's simulated source), the
//! compositor's windows and logind, and acts on the control state.
//!
//! - evdev: a virtual pointer or keyboard creates no evdev event (A42), so
//!   every event read is the user's hand. During an action any button
//!   press, or more than 8 px of motion in all, trips the switch.
//!   Keyboards are never read: no key pauses, Escape included (P3).
//! - The paused label takes clicks: one lifts the pause when evdev shows a
//!   press and a release of the same button within 50 ms of the label's
//!   dates of them (the PRD's tolerance, US-125). A click no physical
//!   button made is refused and counted for the audit.
//! - The lock (A47): `LockedHint` of the server's logind session, or, with
//!   windows listed by `zwlr_foreign_toplevel_manager_v1`, none of them
//!   active, which is what an `ext-session-lock` client (swaylock) leaves.
//!   Held input is released and input refused while it lasts (FR-59).
//! - The active window's application id: a polkit agent's refuses input
//!   (US-112, `common/system_dialogs.zig`).

const std = @import("std");
const core = @import("core");
const Control = core.control.Control;
const keys = core.keys;
const indicator = core.indicator;
const dbus = @import("../wire/dbus.zig");
const wl = @import("../wire/wayland.zig");
const sock = @import("../wire/sock.zig");
const evdev = @import("../common/evdev.zig");
const system_dialogs = @import("../common/system_dialogs.zig");
const Label = @import("../kde/label.zig").Label;
const Input = @import("input.zig").Input;
const Allocator = std.mem.Allocator;

const ifc = wl.ifaces;
const wlr_manager = ifc.zwlr_foreign_toplevel_manager_v1;
const wlr_handle = ifc.zwlr_foreign_toplevel_handle_v1;
const login_manager = dbus.ifaces.org_freedesktop_login1_Manager;
const login_session = dbus.ifaces.org_freedesktop_login1_Session;
const props = dbus.ifaces.org_freedesktop_DBus_Properties;

/// More physical motion than this in one action trips the switch.
const motion_px = 8;
/// US-125: how far evdev's edges of a click may be from the label's.
pub const pairing_ms = 50;
pub const click_label = "En pause : clique ici pour reprendre";
const login_name = "org.freedesktop.login1";

pub const Trip = struct {
    cause: Cause,
    d: f32,
    pub const Cause = enum { button, motion };
};

const Top = struct { id: u32, activated: bool = false, app: [96]u8 = undefined, app_len: usize = 0, title: [96]u8 = undefined, title_len: usize = 0 };

pub const KillSwitch = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    control: *Control,
    input: *Input,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    armed: std.atomic.Value(bool) = .init(false),
    locked: std.atomic.Value(bool) = .init(false),
    /// What makes `locked`: logind's hint, and no window active.
    hint: std.atomic.Value(bool) = .init(false),
    none_active: std.atomic.Value(bool) = .init(false),
    trips: std.atomic.Value(u32) = .init(0),
    rearms: std.atomic.Value(u32) = .init(0),
    last_trip: Trip = .{ .cause = .button, .d = 0 },
    trip_ns: std.atomic.Value(u64) = .init(0),
    began_ns: std.atomic.Value(u64) = .init(0),
    seen_epoch: std.atomic.Value(u32) = .init(0),
    dialog: std.atomic.Value(bool) = .init(false),
    dialog_lock: std.Io.Mutex = .init,
    dialog_buf: [96]u8 = undefined,
    dialog_len: usize = 0,
    observer: core.control.Observer = undefined,
    dirty: std.atomic.Value(bool) = .init(true),
    label: ?*Label = null,
    look: indicator.Look = .hidden,
    shown: indicator.Look = .hidden,
    shown_clickable: bool = false,
    linger_until: u64 = 0,
    last_epoch: u64 = 0,
    /// The user's mice and touchpads, or the bench's simulated source.
    pointers: ?*evdev.Scan = null,
    edges: [32]Edge = undefined,
    edges_len: usize = 0,
    edges_at: usize = 0,
    moved: f32 = 0,
    moved_epoch: u32 = 0,
    label_press: ?Label.Click = null,
    pending: ?Pending = null,
    /// Clicks on the paused label refused, and the dates of the last one
    /// accepted against evdev's (microseconds).
    refused: std.atomic.Value(u32) = .init(0),
    press_delta_us: std.atomic.Value(i64) = .init(0),
    release_delta_us: std.atomic.Value(i64) = .init(0),
    /// The windows the compositor lists (thread state).
    tops: std.ArrayList(Top) = .empty,
    conn: ?wl.Connection = null,
    session_buf: [128]u8 = undefined,
    session_len: usize = 0,

    const Edge = struct { code: u16, down: bool, ns: u64 };
    const Pending = struct { press: Label.Click, release: Label.Click, deadline_ns: u64 };

    pub fn init(ks: *KillSwitch, gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, control: *Control, in: *Input) void {
        ks.* = .{ .gpa = gpa, .io = io, .env = env, .control = control, .input = in };
        ks.observer = .{ .ctx = ks, .notify = notify };
    }

    fn notify(ctx: *anyopaque) void {
        const ks: *KillSwitch = @ptrCast(@alignCast(ctx));
        const e = ks.control.epoch.load(.acquire);
        if (ks.control.busy.load(.acquire) and ks.seen_epoch.swap(e, .acq_rel) != e) ks.began_ns.store(sock.nowNs(), .release);
        ks.dirty.store(true, .release);
    }

    pub fn start(ks: *KillSwitch) !void {
        ks.control.observe(&ks.observer);
        ks.thread = try std.Thread.spawn(.{}, run, .{ks});
    }

    pub fn deinit(ks: *KillSwitch) void {
        ks.control.observe(null);
        ks.stop.store(true, .release);
        if (ks.thread) |t| t.join();
        ks.thread = null;
        if (ks.conn) |*c| c.deinit();
        ks.conn = null;
        ks.tops.deinit(ks.gpa);
    }

    pub fn waitArmed(ks: *KillSwitch, ms: u32) bool {
        const until = sock.nowNs() + @as(u64, ms) * std.time.ns_per_ms;
        while (!ks.armed.load(.acquire)) {
            if (sock.nowNs() > until) return false;
            ks.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return true;
    }

    /// The title of the polkit agent's window that is active, or null.
    pub fn systemDialog(ks: *KillSwitch, buf: []u8) ?[]const u8 {
        if (!ks.dialog.load(.acquire)) return null;
        ks.dialog_lock.lockUncancelable(ks.io);
        defer ks.dialog_lock.unlock(ks.io);
        const n = @min(buf.len, ks.dialog_len);
        @memcpy(buf[0..n], ks.dialog_buf[0..n]);
        return buf[0..n];
    }

    fn run(ks: *KillSwitch) void {
        var bus = dbus.Connection.open(ks.gpa, ks.env.get("DBUS_SYSTEM_BUS_ADDRESS") orelse "unix:path=/run/dbus/system_bus_socket", 1000) catch null;
        defer if (bus) |*b| b.deinit();
        var arena: std.heap.ArenaAllocator = .init(ks.gpa);
        defer arena.deinit();
        if (bus) |*b| ks.watchLogind(arena.allocator(), b);
        ks.openWindows();
        // Armed once something reads the hand: without it input is refused
        // before reaching here (P3).
        if (ks.pointers != null) ks.armed.store(true, .release);
        ks.dirty.store(true, .release);
        var idle_ns: u64 = 0;
        while (!ks.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            var fds: [2 + 16]i32 = undefined;
            fds[0] = if (bus) |b| b.fd else -1;
            fds[1] = if (ks.conn) |c| c.fd else -1;
            var nfds: usize = 2;
            if (ks.pointers) |sc| for (sc.slice()) |d| {
                fds[nfds] = d.fd;
                nfds += 1;
            };
            const buffered = if (bus) |*b| b.buffered() else false;
            if (!buffered) sock.waitAny(fds[0..nfds], 20);
            // The hand first: a physical gesture trips before anything else.
            ks.readPointers(a);
            ks.readWindows();
            if (bus) |*b| for (0..64) |_| {
                const m = (b.next(a, 0) catch break) orelse break;
                defer m.closeFds();
                if (m.is(props.PropertiesChanged) and m.header.path != null and std.mem.eql(u8, m.header.path.?, ks.session())) ks.readHint(a, b);
            };
            ks.updateLock();
            const now = sock.nowNs();
            if (now - idle_ns > std.time.ns_per_s) {
                idle_ns = now;
                ks.input.idle();
            }
            ks.labelClicks();
            ks.showLabel();
        }
    }

    fn session(ks: *const KillSwitch) []const u8 {
        return ks.session_buf[0..ks.session_len];
    }

    /// The server's logind session and its lock hint, and their changes.
    fn watchLogind(ks: *KillSwitch, a: Allocator, b: *dbus.Connection) void {
        const pid: u32 = @intCast(std.os.linux.getpid());
        const path = if (b.callTyped(a, login_name, "/org/freedesktop/login1", login_manager.GetSessionByPID, .{pid}, struct { dbus.ObjectPath }, 1000)) |r| r[0].path else |_| "/org/freedesktop/login1/session/auto";
        if (path.len > ks.session_buf.len) return;
        @memcpy(ks.session_buf[0..path.len], path);
        ks.session_len = path.len;
        const rule = std.fmt.allocPrint(a, "type='signal',sender='" ++ login_name ++ "',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',path='{s}'", .{path}) catch return;
        b.addMatch(a, rule, 1000) catch {};
        ks.readHint(a, b);
    }

    fn readHint(ks: *KillSwitch, a: Allocator, b: *dbus.Connection) void {
        const v = b.getProperty(a, login_name, ks.session(), login_session.LockedHint, bool, 1000) catch return;
        ks.hint.store(v, .release);
    }

    /// The lock of either source: what is held goes up, the running action
    /// ends with the lock's answer (FR-59).
    fn updateLock(ks: *KillSwitch) void {
        const now_locked = ks.hint.load(.acquire) or ks.none_active.load(.acquire);
        const was = ks.locked.swap(now_locked, .acq_rel);
        if (now_locked and !was) {
            ks.input.releaseHeld();
            ks.control.interrupt();
            ks.trip_ns.store(sock.nowNs(), .release);
        }
    }

    // ------------------------------------------------------------ windows

    fn openWindows(ks: *KillSwitch) void {
        ks.conn = wl.Connection.connect(ks.gpa, ks.env) catch return;
        const c = &ks.conn.?;
        c.readRegistry(sock.deadlineIn(1000)) catch return ks.closeWindows();
        const g = c.global("zwlr_foreign_toplevel_manager_v1") orelse return ks.closeWindows();
        _ = c.bind(g, wlr_manager) catch return ks.closeWindows();
        c.roundtrip(sock.deadlineIn(1000), Sink{ .ks = ks }) catch return ks.closeWindows();
        ks.judgeWindows();
    }

    fn closeWindows(ks: *KillSwitch) void {
        if (ks.conn) |*c| c.deinit();
        ks.conn = null;
        ks.tops.clearRetainingCapacity();
        ks.none_active.store(false, .release);
    }

    const Sink = struct {
        ks: *KillSwitch,
        pub fn event(s: Sink, _: *wl.Connection, e: wl.Event) void {
            s.ks.onWindow(e);
        }
    };

    fn readWindows(ks: *KillSwitch) void {
        const c = if (ks.conn) |*v| v else return;
        var any = false;
        while (true) {
            const e = c.dispatch(sock.nowNs()) catch |err| {
                if (err != error.Timeout) ks.closeWindows();
                break;
            };
            ks.onWindow(e);
            any = true;
        }
        if (any) ks.judgeWindows();
    }

    fn topOf(ks: *KillSwitch, id: u32) ?*Top {
        for (ks.tops.items) |*t| if (t.id == id) return t;
        return null;
    }

    fn onWindow(ks: *KillSwitch, e: wl.Event) void {
        const c = &ks.conn.?;
        if (e.is(wlr_manager, wlr_manager.event.toplevel)) {
            ks.tops.append(ks.gpa, .{ .id = e.args[0].new_id }) catch {};
            return;
        }
        if (e.interface != &wlr_handle.interface) return;
        const t = ks.topOf(e.object) orelse return;
        switch (e.opcode) {
            wlr_handle.event.app_id => {
                const s = e.args[0].string orelse "";
                t.app_len = @min(s.len, t.app.len);
                @memcpy(t.app[0..t.app_len], s[0..t.app_len]);
            },
            wlr_handle.event.title => {
                const s = e.args[0].string orelse "";
                t.title_len = @min(s.len, t.title.len);
                @memcpy(t.title[0..t.title_len], s[0..t.title_len]);
            },
            wlr_handle.event.state => {
                t.activated = false;
                const raw = e.args[0].array;
                var i: usize = 0;
                while (i + 4 <= raw.len) : (i += 4) {
                    if (std.mem.readInt(u32, raw[i..][0..4], .little) == wlr_handle.enums.state.activated) t.activated = true;
                }
            },
            wlr_handle.event.closed => {
                c.request(e.object, wlr_handle.request.destroy, &.{}) catch {};
                for (ks.tops.items, 0..) |x, i| if (x.id == e.object) {
                    _ = ks.tops.swapRemove(i);
                    break;
                };
            },
            else => {},
        }
    }

    /// After a batch of window events: the active window, and whether
    /// windows exist with none active (A47).
    fn judgeWindows(ks: *KillSwitch) void {
        var active: ?*const Top = null;
        for (ks.tops.items) |*t| if (t.activated) {
            active = t;
        };
        ks.none_active.store(ks.tops.items.len > 0 and active == null, .release);
        const is_dialog = if (active) |t| system_dialogs.isAgent(t.app[0..t.app_len]) else false;
        if (is_dialog) {
            const t = active.?;
            ks.dialog_lock.lockUncancelable(ks.io);
            const name = if (t.title_len > 0) t.title[0..t.title_len] else t.app[0..t.app_len];
            ks.dialog_len = name.len;
            @memcpy(ks.dialog_buf[0..name.len], name);
            ks.dialog_lock.unlock(ks.io);
        }
        ks.dialog.store(is_dialog, .release);
    }

    // ------------------------------------------------------------ evdev

    fn readPointers(ks: *KillSwitch, a: Allocator) void {
        const sc = ks.pointers orelse return;
        var got: std.ArrayList(evdev.Event) = .empty;
        var i: usize = sc.len;
        while (i > 0) {
            i -= 1;
            const live = evdev.drain(&sc.devices[i], &got, a) catch true;
            if (live) continue;
            _ = std.os.linux.close(sc.devices[i].fd);
            sc.devices[i] = sc.devices[sc.len - 1];
            sc.len -= 1;
        }
        for (got.items) |e| ks.onPointer(e);
    }

    fn onPointer(ks: *KillSwitch, e: evdev.Event) void {
        switch (e.kind) {
            .button => |b| {
                ks.edges[ks.edges_at] = .{ .code = b.code, .down = b.down, .ns = e.ns };
                ks.edges_at = (ks.edges_at + 1) % ks.edges.len;
                ks.edges_len = @min(ks.edges_len + 1, ks.edges.len);
                if (b.down) ks.physical(.button, 0, e.ns);
            },
            .motion => |m| ks.physical(.motion, @sqrt(m[0] * m[0] + m[1] * m[1]), e.ns),
        }
    }

    fn physical(ks: *KillSwitch, cause: Trip.Cause, d: f32, ns: u64) void {
        if (!ks.armed.load(.acquire) or !ks.control.busy.load(.acquire)) return;
        if (ns < ks.began_ns.load(.acquire)) return;
        const epoch = ks.control.epoch.load(.acquire);
        if (epoch != ks.moved_epoch) {
            ks.moved_epoch = epoch;
            ks.moved = 0;
        }
        if (cause == .button) return ks.tripNow(.button, 0);
        ks.moved += d;
        if (ks.moved > motion_px) ks.tripNow(.motion, ks.moved);
    }

    fn tripNow(ks: *KillSwitch, cause: Trip.Cause, d: f32) void {
        if (!ks.control.trip()) return;
        ks.last_trip = .{ .cause = cause, .d = d };
        ks.input.releaseHeld();
        ks.trip_ns.store(sock.nowNs(), .release);
        _ = ks.trips.fetchAdd(1, .acq_rel);
    }

    // ------------------------------------------------------------ label

    fn clickable(ks: *const KillSwitch) bool {
        return ks.pointers != null and ks.control.isPaused();
    }

    fn labelClicks(ks: *KillSwitch) void {
        const l = ks.label orelse return;
        while (l.takeClick()) |c| {
            if (c.down) {
                ks.label_press = c;
                continue;
            }
            const p = ks.label_press orelse continue;
            ks.label_press = null;
            if (p.button != c.button) continue;
            ks.pending = .{ .press = p, .release = c, .deadline_ns = sock.nowNs() + 100 * std.time.ns_per_ms };
        }
        const pc = ks.pending orelse return;
        const press = ks.edgeNear(pc.press);
        const release = ks.edgeNear(pc.release);
        if (press != null and release != null) {
            ks.pending = null;
            ks.press_delta_us.store(press.?, .release);
            ks.release_delta_us.store(release.?, .release);
            if (!ks.clickable() or !ks.armed.load(.acquire)) return;
            if (ks.control.rearm()) _ = ks.rearms.fetchAdd(1, .acq_rel);
            return;
        }
        if (sock.nowNs() < pc.deadline_ns) return;
        ks.pending = null;
        if (!ks.control.isPaused()) return;
        _ = ks.refused.fetchAdd(1, .acq_rel);
        _ = ks.control.refused_rearms.fetchAdd(1, .acq_rel);
        std.debug.print("neo-compute: a click on the paused label that no physical button made (no evdev edge within {d} ms): the pause stays\n", .{pairing_ms});
    }

    /// The evdev edge of `c`'s button and direction within `pairing_ms` of
    /// the label's date of it: the difference in microseconds, else null.
    fn edgeNear(ks: *const KillSwitch, c: Label.Click) ?i64 {
        for (ks.edges[0..ks.edges_len]) |e| {
            if (e.code != c.button or e.down != c.down) continue;
            const at: u32 = @truncate(e.ns / std.time.ns_per_ms);
            const diff: i32 = @bitCast(c.time_ms -% at);
            if (@abs(diff) <= pairing_ms) return @as(i64, diff) * std.time.us_per_ms;
        }
        return null;
    }

    fn showLabel(ks: *KillSwitch) void {
        const l = ks.label orelse return;
        const now = sock.nowNs();
        if (ks.dirty.swap(false, .acq_rel)) {
            const paused = ks.control.isPaused();
            const busy = ks.control.busy.load(.acquire);
            const e = ks.control.epoch.load(.acquire);
            const began = e != ks.last_epoch;
            ks.last_epoch = e;
            switch (indicator.lingerOf(paused, busy, began, ks.look, now < ks.linger_until)) {
                .stop => ks.linger_until = 0,
                .start => ks.linger_until = now + indicator.linger_ms * std.time.ns_per_ms,
                .keep => {},
            }
        }
        ks.look = indicator.lookOf(ks.control.isPaused(), ks.control.busy.load(.acquire), now < ks.linger_until);
        const click = ks.look == .paused and ks.clickable();
        if (ks.shown == ks.look and ks.shown_clickable == click) return;
        l.set(ks.look, switch (ks.look) {
            .hidden => "",
            .acting => indicator.acting_label,
            .paused => if (click) click_label else core.control.paused_message,
        }, click);
        ks.shown = ks.look;
        ks.shown_clickable = click;
    }
};
