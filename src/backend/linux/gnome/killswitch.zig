//! The physical kill switch under GNOME (US-094, decision 0014 D4, A24,
//! P1): a thread with a session bus connection of its own and a private
//! input channel from the verified extension (`channel.zig`), which acts
//! on the control state of the server.
//!
//! - A physical input record (a switch of Mutter's last input device to
//!   one with a device node, never an EI device): during an action, a key trips the
//!   switch at once; a pointer trips it once it has moved more than 8 px
//!   (Windows' `move_threshold_px`) from where the server last put it,
//!   read through the extension's `Pointer` every 5 ms until the next
//!   injected motion, the displacements of an action added up. The
//!   extension only sees which device produced an input, never which key
//!   (0014, A24): any physical key pauses (Arthur's decision of
//!   2026-11-22), Escape included.
//! - `InputState` every 100 ms of an action: a sequence above the last
//!   record seen twice in a row is a gesture whose record was lost, and
//!   trips as one.
//! - A re-arm record: the re-arm shortcut, grabbed by the extension and
//!   recorded only for a press of a physical keyboard (FR-12).
//! - The end of the channel, or `NameOwnerChanged` of
//!   `org.neocompute.Shell1` to another owner (extension disabled, Shell
//!   restarted, channel full): held input is released, the server pauses
//!   (P1), and input tools answer the P1 refusal until it is back.
//! - `org.gnome.ScreenSaver.ActiveChanged`: on a locked screen held input
//!   is released and input is refused (FR-59; injected input would reach
//!   the unlock prompt, audit 4.1).
//! - A focus record: a change of the focused window, for the foreground
//!   guard of the background mode (US-101, `foreground.zig`).
//!
//! In background mode (decision 0013, point 2; US-104) the user's pointer
//! and keys are theirs: a physical record trips nothing, and the re-arm
//! shortcut toggles the pause, once per press (the extension drops its
//! auto-repeats). The label then names the shortcut that pauses.
//!
//! It also drives the extension's control label from the control state
//! (`core.indicator`). A unicast signal reaches a connection whatever its
//! match rules, so each handler checks the sender: the bus for
//! `NameOwnerChanged`, the owner of the screen shield for `ActiveChanged`;
//! the channel takes only the records of the Shell's process. A connection
//! that fails blinds the switch: it disarms, releases and pauses as for a
//! lost extension, then connects again.

const std = @import("std");
const core = @import("core");
const Control = core.control.Control;
const indicator = core.indicator;
const keys = core.keys;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("shell.zig");
const channel = @import("channel.zig");
const Input = @import("input.zig").Input;
const foreground = @import("foreground.zig");
const Allocator = std.mem.Allocator;

const shell1 = dbus.ifaces.org_neocompute_Shell1;
const bus_iface = dbus.ifaces.org_freedesktop_DBus;
const saver = dbus.ifaces.org_gnome_ScreenSaver;
/// The Shell's own name for its screen shield, which serves the
/// `org.gnome.ScreenSaver` interface; `org.gnome.ScreenSaver` itself is a
/// bus-activated proxy of it (`/usr/share/gnome-shell/org.gnome.ScreenSaver`),
/// absent from a test session's bus.
pub const saver_name = "org.gnome.Shell.ScreenShield";
pub const saver_path = "/org/gnome/ScreenSaver";

/// Physical displacement during an action that trips the switch (logical
/// pixels; Windows' `move_threshold_px`).
pub const move_threshold_px = 8;
/// How often the pointer is read while a physical motion is being
/// measured, and the thread's wait otherwise.
const motion_poll_ms = 5;
const idle_poll_ms = 20;
/// The lost-signal check of a running action.
const state_check_ms = 100;

/// Why the switch tripped, and the displacement it measured (logical px).
pub const Trip = struct {
    cause: Cause,
    d: [2]f32,
    pub const Cause = enum { key, no_reference, signal, read, summed, lost };
};

pub const KillSwitch = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    control: *Control,
    input: *Input,
    /// Mutter's syntax of the re-arm shortcut (`<Control><Alt><Shift>n`).
    accel_buf: [96]u8 = undefined,
    accel_len: usize = 0,
    /// The label's texts, and whether to show it (`--no-indicator`).
    label: bool = false,
    paused_buf: [128]u8 = undefined,
    paused_len: usize = 0,
    /// The acting label of the background mode, which names the shortcut.
    acting_buf: [128]u8 = undefined,
    acting_len: usize = 0,
    /// The foreground guard the focus records go to.
    fg: ?*foreground.Foreground = null,
    /// Toggles of the background mode's shortcut.
    toggles: std.atomic.Value(u32) = .init(0),
    /// CLOCK_MONOTONIC of the last toggle.
    toggle_ns: std.atomic.Value(u64) = .init(0),
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    /// Subscribed to the verified extension: real input may go out (FR-53).
    armed: std.atomic.Value(bool) = .init(false),
    /// Mutter accepted the grab of the re-arm shortcut.
    rearm_ok: std.atomic.Value(bool) = .init(false),
    locked: std.atomic.Value(bool) = .init(false),
    /// The extension went during this session and is not back.
    lost: std.atomic.Value(bool) = .init(false),
    /// Highest sequence of the physical input records seen.
    seen_seq: std.atomic.Value(u64) = .init(0),
    trips: std.atomic.Value(u32) = .init(0),
    /// What made the last trip, written before `trips` counts it.
    last_trip: Trip = .{ .cause = .key, .d = .{ 0, 0 } },
    rearms: std.atomic.Value(u32) = .init(0),
    /// CLOCK_MONOTONIC of the last trip and of the last release it made.
    trip_ns: std.atomic.Value(u64) = .init(0),
    /// The control state changed: the label follows.
    dirty: std.atomic.Value(bool) = .init(true),
    observer: core.control.Observer = undefined,

    // Thread state.
    /// The extension's private input channel, open while armed.
    chan: channel.Channel = .{},
    owner_buf: [64]u8 = undefined,
    owner_len: usize = 0,
    /// The unique name of the screen shield, the one sender of
    /// `ActiveChanged` taken.
    saver_buf: [64]u8 = undefined,
    saver_len: usize = 0,
    /// A physical pointer motion under measure: from `ref`, until the
    /// injected motion `moves` changes.
    pending: bool = false,
    ref: [2]f32 = .{ 0, 0 },
    ref_moves: u32 = 0,
    /// Displacement summed over the action (`epoch`).
    sum: [2]f32 = .{ 0, 0 },
    last_d: [2]f32 = .{ 0, 0 },
    epoch: u32 = 0,
    lost_once: u64 = 0,
    look: indicator.Look = .hidden,
    shown: ?indicator.Look = null,
    linger_until: u64 = 0,
    last_epoch: u32 = 0,

    pub fn init(ks: *KillSwitch, gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, control: *Control, in: *Input, rearm: keys.Combo, label: bool) void {
        ks.* = .{ .gpa = gpa, .io = io, .env = env, .control = control, .input = in, .label = label };
        ks.accel_len = accelerator(&ks.accel_buf, rearm).len;
        ks.paused_len = indicator.pausedLabel(&ks.paused_buf, rearm).len;
        ks.acting_len = indicator.backgroundLabel(&ks.acting_buf, rearm).len;
        ks.observer = .{ .ctx = ks, .notify = notify };
    }

    fn notify(ctx: *anyopaque) void {
        const ks: *KillSwitch = @ptrCast(@alignCast(ctx));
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

    /// Waits up to `ms` for the subscription to the extension.
    pub fn waitArmed(ks: *KillSwitch, ms: u32) bool {
        const until = sock.nowNs() + @as(u64, ms) * std.time.ns_per_ms;
        while (!ks.armed.load(.acquire)) {
            if (sock.nowNs() > until) return false;
            ks.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return true;
    }

    fn owner(ks: *const KillSwitch) []const u8 {
        return ks.owner_buf[0..ks.owner_len];
    }

    fn run(ks: *KillSwitch) void {
        while (!ks.stop.load(.acquire)) {
            ks.serve();
            if (ks.stop.load(.acquire)) break;
            ks.disarm();
            ks.io.sleep(.fromMilliseconds(500), .awake) catch {};
        }
    }

    /// Nothing hears the user's gestures any more (the extension went, its
    /// channel ended, the connection failed): held input is released and
    /// the server pauses (P1); the next subscription arms again.
    fn disarm(ks: *KillSwitch) void {
        ks.chan.close();
        if (!ks.armed.swap(false, .acq_rel)) return;
        ks.lost.store(true, .release);
        ks.input.releaseHeld();
        ks.control.pause();
        ks.trip_ns.store(sock.nowNs(), .release);
        ks.pending = false;
    }

    /// The unique names of the screen shield and its lock state.
    fn readLock(ks: *KillSwitch, a: Allocator, bus: *dbus.Connection) void {
        const o = (bus.ownerOf(a, saver_name, 500) catch null) orelse return;
        if (o.len > ks.saver_buf.len) return;
        @memcpy(ks.saver_buf[0..o.len], o);
        ks.saver_len = o.len;
        if (bus.callTyped(a, o, saver_path, saver.GetActive, .{}, struct { bool }, 500)) |v| ks.locked.store(v[0], .release) else |_| {}
    }

    /// One connection, until it fails or the switch stops.
    fn serve(ks: *KillSwitch) void {
        var arena: std.heap.ArenaAllocator = .init(ks.gpa);
        defer arena.deinit();
        var bus = dbus.Connection.session(ks.gpa, ks.env, 1000) catch return;
        defer bus.deinit();
        defer ks.chan.close();
        var probe_ns: u64 = 0;
        var idle_ns: u64 = 0;
        var state_ns: u64 = 0;
        // Owner changes of the extension's name, and the screen lock.
        {
            const a = arena.allocator();
            const rule = "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ shell.bus_name ++ "'";
            bus.addMatch(a, rule, 1000) catch return;
            bus.addMatch(a, "type='signal',sender='" ++ saver_name ++ "',interface='org.gnome.ScreenSaver',member='ActiveChanged'", 1000) catch return;
            ks.readLock(a, &bus);
        }
        while (!ks.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const now = sock.nowNs();
            if (!ks.armed.load(.acquire) and now - probe_ns > std.time.ns_per_s / 2) {
                probe_ns = now;
                ks.arm(a, &bus);
            }
            const wait: u32 = if (ks.pending) motion_poll_ms else idle_poll_ms;
            if (!bus.buffered()) {
                const fds = [2]i32{ bus.fd, ks.chan.fd };
                sock.waitAny(fds[0..if (ks.chan.isOpen()) 2 else 1], wait);
            }
            // The records first: a gesture trips before anything else runs.
            ks.drain(&bus);
            for (0..64) |_| {
                // Null when nothing is there; an error is the connection's end.
                const m = (bus.next(a, 0) catch return) orelse break;
                // A signal may carry descriptors: none is kept.
                defer m.closeFds();
                ks.handle(&bus, m);
            }
            ks.measure(a, &bus);
            if (ks.control.busy.load(.acquire) and ks.armed.load(.acquire) and now - state_ns > state_check_ms * std.time.ns_per_ms) {
                state_ns = now;
                ks.checkLost(a, &bus);
            }
            if (now - idle_ns > std.time.ns_per_s) {
                idle_ns = now;
                ks.input.idle();
            }
            ks.showLabel(a, &bus);
        }
        // The label goes with the server; the extension also hides it when
        // this connection closes.
        if (ks.armed.load(.acquire)) {
            const p: shell.Peer = .{ .c = &bus, .dest = ks.owner() };
            _ = bus.callTyped(arena.allocator(), p.dest, shell.object_path, shell1.SetIndicator, .{ @as([]const u8, "hidden"), @as([]const u8, "") }, struct {}, 200) catch {};
        }
    }

    /// Subscribes to the verified extension and grabs the re-arm shortcut.
    fn arm(ks: *KillSwitch, a: Allocator, bus: *dbus.Connection) void {
        if (shell.probe(a, bus, &ks.owner_buf, &ks.owner_len) != .ready) return;
        // The Shell may have restarted, and a lock ended, since the last
        // subscription.
        ks.readLock(a, bus);
        const o = ks.owner();
        const p: shell.Peer = .{ .c = bus, .dest = o };
        // The channel before the sequence: no gesture falls between them.
        const pid = bus.pidOf(a, o, 1000) catch return;
        ks.chan.close();
        ks.chan = channel.Channel.open(a, p, pid) catch return;
        const state = shell.inputState(a, p) catch return ks.chan.close();
        ks.seen_seq.store(state.seq, .release);
        const ok = bus.callTyped(a, o, shell.object_path, shell1.SetRearm, .{@as([]const u8, ks.accel_buf[0..ks.accel_len])}, struct { bool }, 1000) catch return ks.chan.close();
        ks.rearm_ok.store(ok[0], .release);
        if (!ok[0]) std.debug.print("neo-compute: GNOME refused the re-arm shortcut {s} (another binding holds it): pass --rearm-key with a free one\n", .{ks.accel_buf[0..ks.accel_len]});
        ks.shown = null;
        ks.lost.store(false, .release);
        ks.armed.store(true, .release);
    }

    fn handle(ks: *KillSwitch, bus: *dbus.Connection, m: dbus.Message) void {
        _ = bus;
        const sender = m.header.sender orelse return;
        if (m.is(bus_iface.NameOwnerChanged)) {
            if (!std.mem.eql(u8, sender, "org.freedesktop.DBus")) return;
            const v = m.read(struct { []const u8, []const u8, []const u8 }) catch return;
            if (!std.mem.eql(u8, v[0], shell.bus_name)) return;
            // Gone, or handed to another connection: the owner verified at
            // arming is no longer the one that signals.
            if (std.mem.eql(u8, v[2], ks.owner())) return;
            if (!ks.armed.load(.acquire)) return;
            // P1: the extension went; nothing detects the user's gestures.
            ks.disarm();
            return;
        }
        if (m.is(saver.ActiveChanged)) {
            if (ks.saver_len == 0 or !std.mem.eql(u8, sender, ks.saver_buf[0..ks.saver_len])) return;
            const v = m.read(struct { bool }) catch return;
            ks.locked.store(v[0], .release);
            if (v[0]) {
                // FR-59: nothing stays held on a locked screen, and the
                // running action stops.
                ks.input.releaseHeld();
                if (ks.control.busy.load(.acquire)) ks.control.cancel.store(true, .release);
                ks.trip_ns.store(sock.nowNs(), .release);
            }
            return;
        }
    }

    /// Every record the channel holds; its end disarms.
    fn drain(ks: *KillSwitch, bus: *dbus.Connection) void {
        if (!ks.chan.isOpen()) return;
        while (true) {
            const rec = (ks.chan.read() catch return ks.disarm()) orelse return;
            if (ks.armed.load(.acquire)) ks.onRecord(rec, bus);
        }
    }

    fn background(ks: *const KillSwitch) bool {
        return ks.control.background.load(.acquire);
    }

    fn onRecord(ks: *KillSwitch, rec: channel.Record, bus: *dbus.Connection) void {
        switch (rec) {
            .physical => |v| {
                if (v.seq > ks.seen_seq.load(.acquire)) ks.seen_seq.store(v.seq, .release);
                // Background mode: the user's mouse and keys pause nothing
                // (FR-36).
                if (ks.background() or !ks.control.busy.load(.acquire)) return;
                if (v.kind == .pointer) {
                    ks.startMeasure(v.time_ms, .{ @floatFromInt(v.x), @floatFromInt(v.y) });
                } else ks.tripNow(.key, .{ 0, 0 });
            },
            .rearm => if (ks.background()) {
                // The physical shortcut pauses, cancelling the action that
                // runs, or lifts the pause (US-104).
                if (ks.control.toggle() == .rearmed) _ = ks.rearms.fetchAdd(1, .acq_rel);
                ks.toggle_ns.store(sock.nowNs(), .release);
                _ = ks.toggles.fetchAdd(1, .acq_rel);
            } else if (ks.control.rearm()) {
                _ = ks.rearms.fetchAdd(1, .acq_rel);
            },
            .focus => |f| if (ks.fg) |g| {
                const Restorer = struct {
                    a: Allocator,
                    p: shell.Peer,
                    pub fn activate(r: @This(), id: u64) bool {
                        return shell.activate(r.a, r.p, id) catch false;
                    }
                };
                var arena: std.heap.ArenaAllocator = .init(ks.gpa);
                defer arena.deinit();
                g.onFocus(f, Restorer{ .a = arena.allocator(), .p = .{ .c = bus, .dest = ks.owner() } });
            },
        }
    }

    /// Records the channel dropped because another process than the
    /// Shell's wrote them.
    pub fn forged(ks: *const KillSwitch) u32 {
        return ks.chan.forged;
    }

    fn tripNow(ks: *KillSwitch, cause: Trip.Cause, d: [2]f32) void {
        if (!ks.control.trip()) return;
        ks.last_trip = .{ .cause = cause, .d = d };
        ks.input.releaseHeld();
        ks.trip_ns.store(sock.nowNs(), .release);
        _ = ks.trips.fetchAdd(1, .acq_rel);
        ks.pending = false;
    }

    /// A new action restarts the summed displacement.
    fn epochCheck(ks: *KillSwitch) void {
        const e = ks.control.epoch.load(.acquire);
        if (e == ks.epoch) return;
        ks.epoch = e;
        ks.sum = .{ 0, 0 };
        ks.pending = false;
    }

    /// A physical pointer gesture of Clutter time `time_ms`, the pointer
    /// at `at` then: its displacement from where the server had put the
    /// pointer counts at once, and the pointer is read until the next
    /// injected motion. A pointer the server never moved trips at once.
    fn startMeasure(ks: *KillSwitch, time_ms: u64, at: [2]f32) void {
        ks.epochCheck();
        if (ks.pending) ks.sum = .{ ks.sum[0] + ks.last_d[0], ks.sum[1] + ks.last_d[1] };
        const ref = ks.input.movedNear(eventNs(time_ms, sock.nowNs()), at) orelse return ks.tripNow(.no_reference, .{ 0, 0 });
        ks.pending = true;
        ks.ref = ref;
        ks.ref_moves = ks.input.moves.load(.acquire);
        ks.last_d = whole(.{ at[0] - ref[0], at[1] - ref[1] });
        if (over(.{ ks.sum[0] + ks.last_d[0], ks.sum[1] + ks.last_d[1] })) ks.tripNow(.signal, .{ ks.sum[0] + ks.last_d[0], ks.sum[1] + ks.last_d[1] });
    }

    /// `Pointer` gives whole logical pixels: a fraction of the reference is
    /// not a motion.
    fn whole(d: [2]f32) [2]f32 {
        return .{ if (@abs(d[0]) < 1) 0 else d[0], if (@abs(d[1]) < 1) 0 else d[1] };
    }

    fn dist2(a: [2]f32, b: [2]f32) f32 {
        return (a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]);
    }

    fn over(d: [2]f32) bool {
        const t: f32 = move_threshold_px;
        return d[0] * d[0] + d[1] * d[1] > t * t;
    }

    /// Reads the pointer while a physical motion is measured.
    fn measure(ks: *KillSwitch, a: Allocator, bus: *dbus.Connection) void {
        if (!ks.pending) return;
        ks.epochCheck();
        if (!ks.pending or !ks.control.busy.load(.acquire)) {
            ks.pending = false;
            return;
        }
        if (ks.input.moves.load(.acquire) != ks.ref_moves) {
            // An injected motion moved the pointer: what the user moved
            // before it stays in the sum.
            ks.sum = .{ ks.sum[0] + ks.last_d[0], ks.sum[1] + ks.last_d[1] };
            ks.pending = false;
            if (over(ks.sum)) ks.tripNow(.summed, ks.sum);
            return;
        }
        const p: shell.Peer = .{ .c = bus, .dest = ks.owner() };
        const at = shell.pointer(a, p) catch return;
        // An injected motion sent during the read may be in it: such a
        // read measures the server's motion (a drag step is about 25 px),
        // not the user's. The next read ends the measure on the changed
        // count.
        if (ks.input.moves.load(.acquire) != ks.ref_moves) return;
        // A motion counted before the gesture's signal may reach Mutter
        // after it: the pointer is then where the server put it last.
        const here: [2]f32 = .{ @floatFromInt(at[0]), @floatFromInt(at[1]) };
        var from = ks.ref;
        if (ks.input.lastMoved()) |last| if (dist2(here, last) < dist2(here, from)) {
            from = last;
        };
        const d = whole(.{ here[0] - from[0], here[1] - from[1] });
        // The pointer only goes further: a read that lags the signal keeps
        // the displacement the signal gave.
        if (d[0] * d[0] + d[1] * d[1] > ks.last_d[0] * ks.last_d[0] + ks.last_d[1] * ks.last_d[1]) ks.last_d = d;
        if (over(.{ ks.sum[0] + ks.last_d[0], ks.sum[1] + ks.last_d[1] })) ks.tripNow(.read, .{ ks.sum[0] + ks.last_d[0], ks.sum[1] + ks.last_d[1] });
    }

    /// A sequence above the last record seen, twice in a row 100 ms apart,
    /// is a physical gesture whose record never came.
    fn checkLost(ks: *KillSwitch, a: Allocator, bus: *dbus.Connection) void {
        const p: shell.Peer = .{ .c = bus, .dest = ks.owner() };
        const state = shell.inputState(a, p) catch return;
        // Background mode: a physical gesture trips nothing (FR-36).
        if (ks.background()) {
            if (state.seq > ks.seen_seq.load(.acquire)) ks.seen_seq.store(state.seq, .release);
            return;
        }
        if (state.seq <= ks.seen_seq.load(.acquire)) {
            ks.lost_once = 0;
            return;
        }
        if (ks.lost_once == state.seq) {
            ks.seen_seq.store(state.seq, .release);
            ks.lost_once = 0;
            ks.tripNow(.lost, .{ 0, 0 });
        } else ks.lost_once = state.seq;
    }

    /// The label follows the control state (US-094): acting while an
    /// action runs and `indicator.linger_ms` after, paused until re-armed.
    fn showLabel(ks: *KillSwitch, a: Allocator, bus: *dbus.Connection) void {
        if (!ks.label or !ks.armed.load(.acquire)) return;
        const now = sock.nowNs();
        if (ks.dirty.swap(false, .acq_rel)) {
            const paused = ks.control.isPaused();
            const busy = ks.control.busy.load(.acquire);
            const e = ks.control.epoch.load(.acquire);
            const began = e != ks.last_epoch;
            ks.last_epoch = e;
            const lingering = now < ks.linger_until;
            switch (indicator.lingerOf(paused, busy, began, ks.look, lingering)) {
                .stop => ks.linger_until = 0,
                .start => ks.linger_until = now + indicator.linger_ms * std.time.ns_per_ms,
                .keep => {},
            }
        }
        ks.look = indicator.lookOf(ks.control.isPaused(), ks.control.busy.load(.acquire), now < ks.linger_until);
        if (ks.shown == ks.look) return;
        const text: []const u8 = switch (ks.look) {
            .hidden => "",
            // Background mode: Escape pauses nothing, the shortcut does.
            .acting => if (ks.background()) ks.acting_buf[0..ks.acting_len] else indicator.acting_label,
            .paused => ks.paused_buf[0..ks.paused_len],
        };
        _ = bus.callTyped(a, ks.owner(), shell.object_path, shell1.SetIndicator, .{ @as([]const u8, @tagName(ks.look)), text }, struct {}, 500) catch return;
        ks.shown = ks.look;
    }
};

/// The CLOCK_MONOTONIC time of a Clutter event time, a 32-bit count of
/// milliseconds that wraps after 49.7 days: the event is that many
/// milliseconds older than now, modulo 2^32. A time ahead of now (a
/// rounding) is now.
pub fn eventNs(time_ms: u64, now_ns: u64) u64 {
    const now_ms = now_ns / std.time.ns_per_ms;
    const age: u32 = @as(u32, @truncate(now_ms)) -% @as(u32, @truncate(time_ms));
    if (age > std.math.maxInt(u32) / 2) return now_ms * std.time.ns_per_ms;
    return (now_ms -| age) * std.time.ns_per_ms;
}

test "a Clutter event time is placed on the monotonic clock across its wrap" {
    const ms = std.time.ns_per_ms;
    // Before the wrap, as is.
    try std.testing.expectEqual(@as(u64, 1000 * ms), eventNs(1000, 1003 * ms));
    // 60 days of uptime: Clutter's time wrapped once, 2 ms ago.
    const now_ms: u64 = 60 * 24 * 3600 * 1000;
    const clutter: u64 = @as(u32, @truncate(now_ms - 2));
    try std.testing.expectEqual((now_ms - 2) * ms, eventNs(clutter, now_ms * ms));
    // A full monotonic time (a simulated gesture) gives the same.
    try std.testing.expectEqual((now_ms - 2) * ms, eventNs(now_ms - 2, now_ms * ms));
    // A time 1 ms ahead of now is now.
    try std.testing.expectEqual(now_ms * ms, eventNs(now_ms + 1, now_ms * ms));
}

/// A combination in Mutter's accelerator syntax: `<Control><Alt><Shift>n`.
pub fn accelerator(buf: []u8, combo: keys.Combo) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (combo.mods.ctrl) w.writeAll("<Control>") catch {};
    if (combo.mods.alt) w.writeAll("<Alt>") catch {};
    if (combo.mods.shift) w.writeAll("<Shift>") catch {};
    if (combo.mods.super) w.writeAll("<Super>") catch {};
    switch (combo.key) {
        .key => |k| {
            // The first name keys.zig gives a key is its keysym name.
            for (keys.names) |n| if (n.spec == .key and n.spec.key == k) {
                w.writeAll(n.name) catch {};
                break;
            };
        },
        .char => |cp| {
            const named = for (keys.names) |n| {
                if (n.spec == .char and n.spec.char == cp) break n.name;
            } else null;
            if (named) |n| {
                w.writeAll(n) catch {};
            } else if (cp < 0x80) {
                w.writeByte(std.ascii.toLower(@intCast(cp))) catch {};
            } else w.print("U{X:0>4}", .{cp}) catch {};
        },
    }
    return w.buffered();
}

test "the re-arm shortcut in Mutter's syntax" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("<Control><Alt><Shift>n", accelerator(&buf, .{ .mods = .{ .ctrl = true, .alt = true, .shift = true }, .key = .{ .char = 'n' } }));
    try std.testing.expectEqualStrings("<Control><Super>F9", accelerator(&buf, .{ .mods = .{ .ctrl = true, .super = true }, .key = .{ .key = .f9 } }));
    try std.testing.expectEqualStrings("<Alt>semicolon", accelerator(&buf, .{ .mods = .{ .alt = true }, .key = .{ .char = ';' } }));
}
