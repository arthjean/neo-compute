//! The physical kill switch under KDE (US-107, US-130, decision 0014 P2):
//! a thread that reads the user's mice and touchpads (`--physical-input
//! evdev`, `common/evdev.zig`), the events of the server's KWin script
//! (`kwin.Channel`) and a session bus connection of its own, and acts on
//! the control state of the server.
//!
//! - evdev: an injected pointer creates no evdev event (A42), so every
//!   event read is the user's hand. During an action, any button press,
//!   or more than 8 px of motion in all, trips the switch. Keyboards are
//!   never read: no physical key trips it, Escape included (P2). Without
//!   evdev real input is refused (P2), and this switch only guards the
//!   background mode.
//! - `cursor`: the pointer as KWin moves it, for the guard's approximate
//!   rule without evdev; the subtraction (`subtract.zig`) trips nothing
//!   any more and is measured by `kde-probe` alone (A41).
//! - `shortcut`: the pause shortcut the script declared through
//!   KGlobalAccel. The server refuses to inject its combination (FR-12).
//!   Any context of the session may press it, so it pauses and never
//!   lifts a pause: a click on the paused label lifts it, accepted only
//!   when its press and its release, as KWin dates them for the label,
//!   each fall within 1 ms of a press and a release of the same button
//!   read from evdev (A48). In background mode, where the user's gestures
//!   pause nothing (FR-36), the shortcut toggles the pause.
//! - `activated`: the active window, for the system dialog refusal and the
//!   foreground guard of the background mode (US-109): a window of the
//!   target activated with no gesture of the user is sent back to the
//!   user's window through the script (`workspace.activeWindow`). A
//!   gesture is a physical button press within 100 ms before (evdev, the
//!   rule of US-101) or a global shortcut pressed within the second
//!   (kglobalaccel's `globalShortcutPressed` from KWin's own name: Alt+Tab,
//!   any Meta chord). Without evdev, a cursor someone else moved within
//!   the last second onto the window activated counts as a click there:
//!   the approximate rule of decision 0014.
//! - The script's end (KWin restarted, the script unloaded): held input is
//!   released and the server pauses, as for GNOME's lost extension (P1);
//!   input answers the refusal until a new script runs.
//! - `org.freedesktop.ScreenSaver.ActiveChanged` from KWin's own unique
//!   name: on a locked screen held input is released and input is refused
//!   (FR-59).
//!
//! In background mode the user's pointer is theirs: a cursor moved by
//! someone else trips nothing.

const std = @import("std");
const core = @import("core");
const Control = core.control.Control;
const keys = core.keys;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const kwin = @import("kwin.zig");
const Input = @import("../gnome/input.zig").Input;
const Label = @import("label.zig").Label;
const foreground = @import("../gnome/foreground.zig");
const desktop = @import("desktop.zig");
const evdev = @import("../common/evdev.zig");
const system_dialogs = @import("../common/system_dialogs.zig");
const indicator = core.indicator;
const Allocator = std.mem.Allocator;

const bus_iface = dbus.ifaces.org_freedesktop_DBus;
const saver = dbus.ifaces.org_freedesktop_ScreenSaver;
const accel = dbus.ifaces.org_kde_kglobalaccel_Component;
/// How long a cursor someone else moved, or a global shortcut, explains an
/// activation that follows it.
const gesture_ms = 1000;
/// A physical button press this close before an activation made it (the
/// rule of US-101).
const press_gesture_ms = 100;
/// More physical motion than this in one action trips the switch.
const motion_px = 8;
/// A48: how far the label's dates of a click may be from evdev's.
pub const pairing_ms = 1;
/// The paused label under evdev (P2).
pub const click_label = "En pause : clique ici pour reprendre";
pub const saver_name = "org.freedesktop.ScreenSaver";
pub const saver_path = "/ScreenSaver";

/// The polkit agent's application id (US-107, US-119): while its window
/// is active, input is refused.
pub const polkit_app = "org.kde.polkit-kde-authentication-agent-1";

pub const Trip = struct {
    cause: Cause,
    d: f32,
    pub const Cause = enum { cursor, shortcut, lost, button, motion };
};

pub const KillSwitch = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    control: *Control,
    input: *Input,
    ch: *kwin.Channel,
    /// The shortcut in Qt's syntax (`Ctrl+Alt+Shift+R`).
    seq_buf: [64]u8 = undefined,
    seq_len: usize = 0,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    /// The script runs and holds the shortcut: real input may go out.
    armed: std.atomic.Value(bool) = .init(false),
    locked: std.atomic.Value(bool) = .init(false),
    /// The script went during this session and is not back.
    lost: std.atomic.Value(bool) = .init(false),
    trips: std.atomic.Value(u32) = .init(0),
    rearms: std.atomic.Value(u32) = .init(0),
    toggles: std.atomic.Value(u32) = .init(0),
    /// What made the last trip, written before `trips` counts it.
    last_trip: Trip = .{ .cause = .cursor, .d = 0 },
    /// CLOCK_MONOTONIC of the last trip, and of the start of the running
    /// action: a cursor reported before it is the user's between actions.
    trip_ns: std.atomic.Value(u64) = .init(0),
    began_ns: std.atomic.Value(u64) = .init(0),
    seen_epoch: std.atomic.Value(u32) = .init(0),
    /// The active window is the polkit agent's: its caption, under
    /// `dialog_lock`.
    dialog: std.atomic.Value(bool) = .init(false),
    dialog_lock: std.Io.Mutex = .init,
    dialog_buf: [96]u8 = undefined,
    dialog_len: usize = 0,
    /// The foreground guard the activations go to (US-109).
    fg: ?*foreground.Foreground = null,
    /// CLOCK_MONOTONIC of the last cursor someone else moved, and of the
    /// last global shortcut pressed.
    pointer_ns: u64 = 0,
    accel_ns: u64 = 0,
    /// The user's window of the armed guard: its id and KWin UUID, set by
    /// the dispatcher under `home_lock`.
    home_lock: std.Io.Mutex = .init,
    home_id: u64 = 0,
    home_buf: [40]u8 = undefined,
    home_len: usize = 0,
    observer: core.control.Observer = undefined,
    /// The control state changed: the label follows.
    dirty: std.atomic.Value(bool) = .init(true),
    /// The control label (US-108), shown from the control state; null
    /// under `--no-indicator`.
    label: ?*Label = null,
    look: indicator.Look = .hidden,
    shown: indicator.Look = .hidden,
    linger_until: u64 = 0,
    last_epoch: u64 = 0,
    paused_buf: [128]u8 = undefined,
    paused_len: usize = 0,
    acting_buf: [128]u8 = undefined,
    acting_len: usize = 0,

    // Thread state.
    kwin_buf: [64]u8 = undefined,
    kwin_len: usize = 0,

    /// The user's mice and touchpads (`--physical-input evdev`), or null.
    pointers: ?*evdev.Scan = null,
    /// Where the pointers are scanned again once every one went.
    pointer_dirs: [2][]const u8 = .{ "/dev/input", "/run/udev/data" },
    rescan_ns: u64 = 0,
    /// Recent physical button edges, for the label's clicks.
    edges: [32]Edge = undefined,
    edges_len: usize = 0,
    edges_at: usize = 0,
    /// The last physical button press (kernel time), for the guard.
    press_ns: u64 = 0,
    /// Physical motion during the action of `moved_epoch`.
    moved: f32 = 0,
    moved_epoch: u32 = 0,
    /// A click on the label waiting for its evdev edges.
    label_press: ?Label.Click = null,
    pending: ?Pending = null,
    shown_clickable: bool = false,
    /// Clicks on the paused label refused, and their dates against
    /// evdev's for the last one accepted (A48, microseconds).
    refused: std.atomic.Value(u32) = .init(0),
    press_delta_us: std.atomic.Value(i64) = .init(0),
    release_delta_us: std.atomic.Value(i64) = .init(0),
    /// For the last click refused: how far its press lay from the nearest
    /// physical press of the same button, in microseconds.
    refused_gap_us: std.atomic.Value(u64) = .init(0),

    const Edge = struct { code: u16, down: bool, ns: u64 };
    const Pending = struct { press: Label.Click, release: Label.Click, deadline_ns: u64 };

    pub fn init(ks: *KillSwitch, gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, control: *Control, in: *Input, ch: *kwin.Channel, rearm: keys.Combo) void {
        ks.* = .{ .gpa = gpa, .io = io, .env = env, .control = control, .input = in, .ch = ch };
        ks.seq_len = kwin.qtSequence(&ks.seq_buf, rearm).len;
        ks.paused_len = indicator.pausedLabel(&ks.paused_buf, rearm).len;
        ks.acting_len = indicator.backgroundLabel(&ks.acting_buf, rearm).len;
        ks.observer = .{ .ctx = ks, .notify = notify };
    }

    /// On the thread that changed the control state: an action that began
    /// is dated here, before any of its events go out.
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
    }

    /// The window the guard gives the focus back to (dispatcher).
    pub fn setHome(ks: *KillSwitch, id: u64, uuid: []const u8) void {
        ks.home_lock.lockUncancelable(ks.io);
        defer ks.home_lock.unlock(ks.io);
        ks.home_id = id;
        ks.home_len = @min(uuid.len, ks.home_buf.len);
        @memcpy(ks.home_buf[0..ks.home_len], uuid[0..ks.home_len]);
    }

    pub fn waitArmed(ks: *KillSwitch, ms: u32) bool {
        const until = sock.nowNs() + @as(u64, ms) * std.time.ns_per_ms;
        while (!ks.armed.load(.acquire)) {
            if (sock.nowNs() > until) return false;
            ks.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return true;
    }

    pub fn shortcut(ks: *const KillSwitch) []const u8 {
        return ks.seq_buf[0..ks.seq_len];
    }

    /// The caption of the polkit dialog that is active, or null.
    pub fn systemDialog(ks: *KillSwitch, buf: []u8) ?[]const u8 {
        if (!ks.dialog.load(.acquire)) return null;
        ks.dialog_lock.lockUncancelable(ks.io);
        defer ks.dialog_lock.unlock(ks.io);
        const n = @min(buf.len, ks.dialog_len);
        @memcpy(buf[0..n], ks.dialog_buf[0..n]);
        return buf[0..n];
    }

    fn run(ks: *KillSwitch) void {
        while (!ks.stop.load(.acquire)) {
            ks.serve();
            if (ks.stop.load(.acquire)) break;
            ks.disarm();
            ks.io.sleep(.fromMilliseconds(500), .awake) catch {};
        }
    }

    /// Nothing hears the user's pause any more: held input is released and
    /// the server pauses (P1).
    fn disarm(ks: *KillSwitch) void {
        if (!ks.armed.swap(false, .acq_rel)) return;
        ks.lost.store(true, .release);
        ks.input.releaseHeld();
        ks.control.pause();
        ks.trip_ns.store(sock.nowNs(), .release);
        ks.dirty.store(true, .release);
    }

    /// The label follows the control state (US-094): acting while an
    /// action runs and `indicator.linger_ms` after, paused until re-armed.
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
            // Background mode: Escape pauses nothing, the shortcut does.
            .acting => if (ks.background()) ks.acting_buf[0..ks.acting_len] else indicator.acting_label,
            // Under evdev a physical click on the label lifts the pause;
            // the shortcut only toggles it in background mode.
            .paused => if (click) click_label else ks.paused_buf[0..ks.paused_len],
        }, click);
        ks.shown = ks.look;
        ks.shown_clickable = click;
    }

    fn kwinName(ks: *const KillSwitch) []const u8 {
        return ks.kwin_buf[0..ks.kwin_len];
    }

    fn serve(ks: *KillSwitch) void {
        var arena: std.heap.ArenaAllocator = .init(ks.gpa);
        defer arena.deinit();
        var bus = dbus.Connection.session(ks.gpa, ks.env, 1000) catch return;
        defer bus.deinit();
        {
            const a = arena.allocator();
            bus.addMatch(a, "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ kwin.kwin_name ++ "'", 1000) catch return;
            bus.addMatch(a, "type='signal',interface='org.freedesktop.ScreenSaver',member='ActiveChanged'", 1000) catch return;
            bus.addMatch(a, "type='signal',interface='org.kde.kglobalaccel.Component',member='globalShortcutPressed'", 1000) catch return;
            ks.readKWin(a, &bus);
        }
        var probe_ns: u64 = 0;
        var idle_ns: u64 = 0;
        while (!ks.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const now = sock.nowNs();
            if (!ks.armed.load(.acquire) and now - probe_ns > std.time.ns_per_s / 2) {
                probe_ns = now;
                ks.arm(a, &bus);
            } else if (ks.armed.load(.acquire) and !ks.ch.alive()) ks.disarm();
            var fds: [2 + 16]i32 = undefined;
            fds[0] = bus.fd;
            fds[1] = ks.ch.eventFd();
            var nfds: usize = 2;
            if (ks.pointers) |sc| for (sc.slice()) |d| {
                fds[nfds] = d.fd;
                nfds += 1;
            };
            if (!bus.buffered()) sock.waitAny(fds[0..nfds], 20);
            // The hand first: a physical gesture trips before anything
            // else, and precedes the activations it made.
            ks.readPointers(a);
            while (ks.ch.nextEvent()) |e| ks.onEvent(&e);
            for (0..64) |_| {
                const m = (bus.next(a, 0) catch return) orelse break;
                defer m.closeFds();
                ks.handle(a, &bus, m);
            }
            if (now - idle_ns > std.time.ns_per_s) {
                idle_ns = now;
                ks.input.idle();
            }
            ks.labelClicks();
            ks.showLabel();
        }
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
            // Unplugged: its node is gone.
            _ = std.os.linux.close(sc.devices[i].fd);
            sc.devices[i] = sc.devices[sc.len - 1];
            sc.len -= 1;
        }
        const now = sock.nowNs();
        if (sc.len == 0 and now - ks.rescan_ns > 2 * std.time.ns_per_s) {
            ks.rescan_ns = now;
            evdev.scan(sc, ks.pointer_dirs[0], ks.pointer_dirs[1], .{ 1280, 800 });
        }
        for (got.items) |e| ks.onPointer(e);
    }

    fn onPointer(ks: *KillSwitch, e: evdev.Event) void {
        switch (e.kind) {
            .button => |b| {
                ks.edges[ks.edges_at] = .{ .code = b.code, .down = b.down, .ns = e.ns };
                ks.edges_at = (ks.edges_at + 1) % ks.edges.len;
                ks.edges_len = @min(ks.edges_len + 1, ks.edges.len);
                if (b.down) {
                    ks.press_ns = e.ns;
                    ks.physical(.button, 0, e.ns);
                }
            },
            .motion => |m| ks.physical(.motion, @sqrt(m[0] * m[0] + m[1] * m[1]), e.ns),
        }
    }

    /// A gesture of the hand during an action, outside background mode.
    fn physical(ks: *KillSwitch, cause: Trip.Cause, d: f32, ns: u64) void {
        if (!ks.armed.load(.acquire) or ks.background() or !ks.control.busy.load(.acquire)) return;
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

    /// The label takes clicks: paused, outside background mode, with evdev.
    fn clickable(ks: *const KillSwitch) bool {
        return ks.pointers != null and !ks.background() and ks.control.isPaused();
    }

    /// The clicks the paused label received: each is accepted once evdev
    /// shows its two edges (A48), refused when it does not within 100 ms.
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
        ks.refused_gap_us.store(ks.gapOf(pc.press), .release);
        _ = ks.refused.fetchAdd(1, .acq_rel);
        _ = ks.control.refused_rearms.fetchAdd(1, .acq_rel);
        std.debug.print("neo-compute: a click on the paused label that no physical button made (no evdev edge within {d} ms): the pause stays\n", .{pairing_ms});
    }

    /// How far KWin's date of `c` lies from the nearest evdev edge of the
    /// same button and direction, in microseconds; max when none.
    fn gapOf(ks: *const KillSwitch, c: Label.Click) u64 {
        var best: u64 = std.math.maxInt(u64);
        for (ks.edges[0..ks.edges_len]) |e| {
            if (e.code != c.button or e.down != c.down) continue;
            const at = dateNs(e.ns, c.time_ms);
            best = @min(best, (if (at > e.ns) at - e.ns else e.ns - at) / std.time.ns_per_us);
        }
        return best;
    }

    /// The evdev edge of `c`'s button and direction within `pairing_ms` of
    /// KWin's date of it: the difference in microseconds, else null.
    fn edgeNear(ks: *const KillSwitch, c: Label.Click) ?i64 {
        for (ks.edges[0..ks.edges_len]) |e| {
            if (e.code != c.button or e.down != c.down) continue;
            if (pairs(e.ns, c.time_ms)) return @as(i64, @intCast(e.ns / std.time.ns_per_us)) - @as(i64, @intCast(dateNs(e.ns, c.time_ms) / std.time.ns_per_us));
        }
        return null;
    }

    /// KWin's unique name, the one sender of `ActiveChanged` taken, and
    /// the lock state.
    fn readKWin(ks: *KillSwitch, a: Allocator, bus: *dbus.Connection) void {
        const o = (bus.ownerOf(a, kwin.kwin_name, 500) catch null) orelse return;
        if (o.len > ks.kwin_buf.len) return;
        @memcpy(ks.kwin_buf[0..o.len], o);
        ks.kwin_len = o.len;
        if (bus.callTyped(a, saver_name, saver_path, saver.GetActive, .{}, struct { bool }, 500)) |v| ks.locked.store(v[0], .release) else |_| {}
    }

    /// Declares the shortcut in the running script: input may go out.
    fn arm(ks: *KillSwitch, a: Allocator, bus: *dbus.Connection) void {
        if (!ks.ch.alive()) return;
        ks.readKWin(a, bus);
        const got = ks.ch.call(a, "\"op\":\"shortcut\",\"keys\":\"{s}\"", .{ks.shortcut()}) orelse return;
        if (std.mem.indexOf(u8, got, "\"ok\":true") == null) {
            std.debug.print("neo-compute: KWin refused the pause shortcut {s}: pass --rearm-key with a free one\n", .{ks.shortcut()});
            return;
        }
        // A system dialog already active sends no activation: read it
        // before input may go out.
        const active = ks.ch.call(a, "\"op\":\"active\"", .{}) orelse return;
        const Active = struct { app: []const u8 = "", title: []const u8 = "" };
        const w = std.json.parseFromSliceLeaky(Active, a, active, .{ .ignore_unknown_fields = true }) catch return;
        ks.setActive(w.app, w.title);
        ks.lost.store(false, .release);
        ks.armed.store(true, .release);
        ks.dirty.store(true, .release);
    }

    /// The active window's application id and caption: the polkit agent's
    /// refuses input (US-107, P9).
    fn setActive(ks: *KillSwitch, app: []const u8, title: []const u8) void {
        const is_dialog = system_dialogs.isAgent(app);
        if (is_dialog) {
            ks.dialog_lock.lockUncancelable(ks.io);
            const name = if (title.len > 0) title else app;
            const n = @min(name.len, ks.dialog_buf.len);
            @memcpy(ks.dialog_buf[0..n], name[0..n]);
            ks.dialog_len = n;
            ks.dialog_lock.unlock(ks.io);
        }
        ks.dialog.store(is_dialog, .release);
    }

    fn handle(ks: *KillSwitch, a: Allocator, bus: *dbus.Connection, m: dbus.Message) void {
        const sender = m.header.sender orelse return;
        if (m.is(bus_iface.NameOwnerChanged)) {
            if (!std.mem.eql(u8, sender, "org.freedesktop.DBus")) return;
            // KWin restarted: its script went with it.
            ks.disarm();
            ks.readKWin(a, bus);
            return;
        }
        if (m.is(accel.globalShortcutPressed)) {
            // KGlobalAccel lives in KWin: its signal comes from KWin's name.
            if (ks.kwin_len == 0 or !std.mem.eql(u8, sender, ks.kwinName())) return;
            ks.accel_ns = sock.nowNs();
            return;
        }
        if (m.is(saver.ActiveChanged)) {
            if (ks.kwin_len == 0 or !std.mem.eql(u8, sender, ks.kwinName())) return;
            const v = m.read(struct { bool }) catch return;
            ks.locked.store(v[0], .release);
            if (v[0]) {
                ks.input.releaseHeld();
                ks.control.interrupt();
                ks.trip_ns.store(sock.nowNs(), .release);
            }
        }
    }

    fn background(ks: *const KillSwitch) bool {
        return ks.control.background.load(.acquire);
    }

    fn onEvent(ks: *KillSwitch, e: *const kwin.Event) void {
        switch (e.kind) {
            .cursor => {
                // The guard's approximate rule without evdev; nothing trips.
                const at: [2]f32 = .{ @floatFromInt(e.x), @floatFromInt(e.y) };
                if (ks.input.movedByOther(at, e.ns)) ks.pointer_ns = e.ns;
            },
            .shortcut => {
                if (!ks.armed.load(.acquire)) return;
                _ = ks.toggles.fetchAdd(1, .acq_rel);
                if (ks.control.isPaused()) {
                    // Any EIS context may press it: it lifts the pause only
                    // in background mode, which the user's gestures leave
                    // alone (FR-36). Elsewhere the label's click does (P2).
                    if (ks.background() and ks.control.rearm()) _ = ks.rearms.fetchAdd(1, .acq_rel);
                    return;
                }
                if (ks.control.busy.load(.acquire)) return ks.tripNow(.shortcut, 0);
                ks.control.pause();
                ks.input.releaseHeld();
                ks.trip_ns.store(sock.nowNs(), .release);
            },
            .activated => {
                ks.setActive(e.app(), e.title());
                if (ks.fg) |g| if (e.id().len > 0) {
                    const recent = gesture_ms * std.time.ns_per_ms;
                    const pressed = ks.accel_ns != 0 and e.ns -| ks.accel_ns < recent;
                    const hand = if (ks.pointers != null)
                        ks.press_ns != 0 and e.ns >= ks.press_ns and e.ns - ks.press_ns < press_gesture_ms * std.time.ns_per_ms
                    else
                        e.under and ks.pointer_ns != 0 and e.ns -| ks.pointer_ns < recent;
                    const gesture = pressed or hand;
                    g.onFocus(.{ .window = desktop.Desktop.hashOf(e.id()), .pid = e.pid, .time_ms = e.ns / std.time.ns_per_ms, .gesture = gesture }, Restorer{ .ks = ks });
                };
            },
        }
    }

    /// Gives the focus back to the user's window through the script.
    const Restorer = struct {
        ks: *KillSwitch,
        pub fn activate(r: Restorer, id: u64) bool {
            var buf: [40]u8 = undefined;
            const uuid = blk: {
                r.ks.home_lock.lockUncancelable(r.ks.io);
                defer r.ks.home_lock.unlock(r.ks.io);
                if (id != r.ks.home_id or r.ks.home_len == 0) return false;
                @memcpy(buf[0..r.ks.home_len], r.ks.home_buf[0..r.ks.home_len]);
                break :blk buf[0..r.ks.home_len];
            };
            var arena: std.heap.ArenaAllocator = .init(r.ks.gpa);
            defer arena.deinit();
            const reply = r.ks.ch.call(arena.allocator(), "\"op\":\"activate\",\"id\":\"{s}\"", .{uuid}) orelse return false;
            return std.mem.indexOf(u8, reply, "\"ok\":true") != null;
        }
    };

    fn tripNow(ks: *KillSwitch, cause: Trip.Cause, d: f32) void {
        if (!ks.control.trip()) return;
        ks.last_trip = .{ .cause = cause, .d = d };
        ks.input.releaseHeld();
        ks.trip_ns.store(sock.nowNs(), .release);
        _ = ks.trips.fetchAdd(1, .acq_rel);
    }
};

/// KWin's millisecond date of an event (`wl_pointer.button`'s time) as the
/// kernel time nearest `ns` that reads `ms` modulo 2^32 milliseconds.
fn dateNs(ns: u64, ms: u32) u64 {
    const at: u32 = @truncate(ns / std.time.ns_per_ms);
    const diff: i64 = @as(i32, @bitCast(ms -% at));
    return @intCast(@as(i64, @intCast((ns / std.time.ns_per_ms) * std.time.ns_per_ms)) + diff * std.time.ns_per_ms);
}

/// Whether KWin's date `ms` of an event is within `pairing_ms` of the
/// evdev time `ns` (A48): libinput passes the kernel's time, which KWin
/// gives in milliseconds.
pub fn pairs(ns: u64, ms: u32) bool {
    const at: u32 = @truncate(ns / std.time.ns_per_ms);
    const diff: i32 = @bitCast(ms -% at);
    return @abs(diff) <= pairing_ms;
}

test "a click's dates pair with evdev's within 1 ms, across the 32-bit wrap" {
    const ns: u64 = 5_000_123_456_789;
    const ms: u32 = @truncate(ns / std.time.ns_per_ms);
    try std.testing.expect(pairs(ns, ms));
    try std.testing.expect(pairs(ns, ms +% 1));
    try std.testing.expect(pairs(ns, ms -% 1));
    try std.testing.expect(!pairs(ns, ms +% 2));
    try std.testing.expect(!pairs(ns, ms -% 20));
    // 2^32 ms after boot, both sides wrap the same way.
    const late: u64 = (@as(u64, 1) << 32) * std.time.ns_per_ms + 7 * std.time.ns_per_ms;
    try std.testing.expect(pairs(late, 7));
    try std.testing.expect(pairs(late, 8));
}
