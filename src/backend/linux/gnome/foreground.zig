//! The foreground guard of the background mode under GNOME (US-101;
//! decision 0013, amendment of 2026-11-13; `core/guard.zig` decides).
//!
//! The extension watches `notify::focus-window` and writes each change of
//! the focused window to the kill switch's private channel, with the
//! window's process and whether a gesture of the user that can change the
//! focused window made it: Mutter moves the focus of a Wayland window
//! inside the processing of the click or of the Alt or Super key, while a
//! window that maps or asks for activation does so outside any event
//! (`_gestureNow` in extension.js). The kill switch's thread hands each
//! record to `onFocus`, which asks `core.guard` and, for a window of the
//! agent's target that took the focus with no gesture, gives the focus
//! back to the user's window at once through `Activate`
//! (`Main.activateWindow`), while the tool may still be waiting.
//!
//! Mutter focuses every new top-level window that brings no activation
//! information; in background mode `app_launch` first asks the extension
//! to keep the launched processes' windows behind (`KeepBehind`, decision
//! 0014, amendment of 2026-12-03). A window that takes the focus anyway is
//! the guard's: its process is not the session's target yet when the
//! action begins, and the launch names it here (`launched`).

const std = @import("std");
const guard = @import("core").guard;
const sock = @import("../wire/sock.zig");
const channel = @import("channel.zig");

pub const Foreground = struct {
    io: std.Io,
    /// Serializes the kill switch's thread and the dispatcher: no watch
    /// field is read by one while the other writes it, and `disarm` waits
    /// for a restoration in progress.
    lock: std.Io.Mutex = .init,
    watch: ?*guard.Watch = null,
    /// The Mutter ids and processes of the watch's windows, read when it
    /// was armed: the user's window and the session's target.
    prev_id: u64 = 0,
    home_pid: u32 = 0,
    target_pid: u32 = 0,
    /// The process `app_launch` started during the action.
    launched_pid: u32 = 0,
    /// CLOCK_MONOTONIC of the arming, and of the end of a linger (0: armed
    /// until disarmed).
    armed_ns: u64 = 0,
    until_ns: u64 = 0,
    /// The last focus change a gesture of the user made.
    gesture_ns: u64 = 0,
    /// Whether the channel that tells the focus changes is open (the kill
    /// switch is subscribed): without it nothing tells a gesture of the
    /// user, as without the input hooks under Windows.
    listening: ?*const std.atomic.Value(bool) = null,

    pub const Windows = struct { prev_id: u64, home_pid: u32, target_pid: u32 };

    /// Arms the guard over `watch` until `disarm`, or for `ms` (the linger
    /// after an action, `guard.linger_ms`).
    pub fn arm(f: *Foreground, watch: *guard.Watch, w: Windows, ms: ?u32) void {
        f.lock.lockUncancelable(f.io);
        defer f.lock.unlock(f.io);
        const now = sock.nowNs();
        f.watch = watch;
        f.prev_id = w.prev_id;
        f.home_pid = w.home_pid;
        f.target_pid = w.target_pid;
        // A linger keeps the gestures counted since its action began, and
        // the process that action launched: its window may come later.
        if (ms == null) {
            f.armed_ns = now;
            f.launched_pid = 0;
        }
        f.until_ns = if (ms) |m| now + @as(u64, m) * std.time.ns_per_ms else 0;
    }

    /// The process `app_launch` started during the armed action.
    pub fn launched(f: *Foreground, pid: u32) void {
        f.lock.lockUncancelable(f.io);
        defer f.lock.unlock(f.io);
        if (f.watch != null) f.launched_pid = pid;
    }

    /// Disarms once a restoration in progress has ended. Whether a gesture
    /// of the user changed the focused window since shortly before the
    /// action began; null when no channel told the focus changes.
    pub fn disarm(f: *Foreground) ?bool {
        f.lock.lockUncancelable(f.io);
        defer f.lock.unlock(f.io);
        f.watch = null;
        const on = if (f.listening) |l| l.load(.acquire) else false;
        if (!on) return null;
        return f.gestureSince();
    }

    fn gestureSince(f: *const Foreground) bool {
        const slack = guard.gesture_slack_ms * std.time.ns_per_ms;
        return f.gesture_ns != 0 and f.gesture_ns + slack >= f.armed_ns;
    }

    /// A focus record, on the kill switch's thread. `restorer.activate(id)`
    /// gives the focus to window `id` and says whether it has it.
    pub fn onFocus(f: *Foreground, rec: channel.Focus, restorer: anytype) void {
        f.lock.lockUncancelable(f.io);
        defer f.lock.unlock(f.io);
        const now = sock.nowNs();
        if (rec.gesture) f.gesture_ns = now;
        const w = f.watch orelse return;
        if (f.until_ns != 0 and now >= f.until_ns) return;
        // `onForeground` compares the window with `prev` alone.
        const window: u64 = if (rec.window == f.prev_id) w.prev else ~w.prev;
        const taker: ?u32 = if (rec.pid != 0) rec.pid else null;
        const target: ?u32 = if (rec.pid != 0 and rec.pid == f.launched_pid) rec.pid else if (f.target_pid != 0) f.target_pid else null;
        const home: ?u32 = if (f.home_pid != 0) f.home_pid else null;
        if (w.onForeground(window, taker, target, home, f.gestureSince()) != .restore) return;
        const t0 = sock.nowNs();
        const ok = restorer.activate(f.prev_id);
        const t1 = sock.nowNs();
        w.done(ok, t1 - t0);
        w.exposed_ns = @max(w.exposed_ns, t1 -| rec.time_ms * std.time.ns_per_ms);
    }
};

const testing = std.testing;

const Restorer = struct {
    calls: u32 = 0,
    last: u64 = 0,
    pub fn activate(r: *Restorer, id: u64) bool {
        r.calls += 1;
        r.last = id;
        return true;
    }
};

test "a window of the target that takes the focus with no gesture is sent back to the user's window, the user's own switch is not" {
    var on: std.atomic.Value(bool) = .init(true);
    var f: Foreground = .{ .io = testing.io, .listening = &on };
    var w: guard.Watch = .{ .prev = 0x10, .target = 0x20 };
    var r: Restorer = .{};
    f.arm(&w, .{ .prev_id = 7, .home_pid = 100, .target_pid = 200 }, null);
    const now_ms = sock.nowNs() / std.time.ns_per_ms;
    // The target's dialog: given back to window 7.
    f.onFocus(.{ .window = 9, .pid = 200, .time_ms = now_ms, .gesture = false }, &r);
    try testing.expectEqual(@as(u32, 1), r.calls);
    try testing.expectEqual(@as(u64, 7), r.last);
    try testing.expect(w.restored and w.early);
    // The echo of the restoration, another application, no process.
    f.onFocus(.{ .window = 7, .pid = 100, .time_ms = now_ms, .gesture = false }, &r);
    f.onFocus(.{ .window = 11, .pid = 300, .time_ms = now_ms, .gesture = false }, &r);
    f.onFocus(.{ .window = 12, .pid = 0, .time_ms = now_ms, .gesture = false }, &r);
    try testing.expectEqual(@as(u32, 1), r.calls);
    try testing.expectEqual(@as(?bool, false), f.disarm());
    // The user clicks the target's window: left there, and said.
    f.arm(&w, .{ .prev_id = 7, .home_pid = 100, .target_pid = 200 }, null);
    f.onFocus(.{ .window = 9, .pid = 200, .time_ms = now_ms, .gesture = true }, &r);
    try testing.expectEqual(@as(u32, 1), r.calls);
    try testing.expectEqual(@as(?bool, true), f.disarm());
    // Disarmed: nothing acts; without the channel, nothing tells a gesture.
    f.onFocus(.{ .window = 9, .pid = 200, .time_ms = now_ms, .gesture = false }, &r);
    try testing.expectEqual(@as(u32, 1), r.calls);
    on.store(false, .release);
    try testing.expectEqual(@as(?bool, null), f.disarm());
}

test "a window of the process app_launch started is the action's, and a linger ends on its own" {
    var on: std.atomic.Value(bool) = .init(true);
    var f: Foreground = .{ .io = testing.io, .listening = &on };
    var w: guard.Watch = .{ .prev = 0x10 };
    var r: Restorer = .{};
    // No target yet: the launched process is the one that counts.
    f.arm(&w, .{ .prev_id = 7, .home_pid = 100, .target_pid = 0 }, null);
    const now_ms = sock.nowNs() / std.time.ns_per_ms;
    f.onFocus(.{ .window = 9, .pid = 400, .time_ms = now_ms, .gesture = false }, &r);
    try testing.expectEqual(@as(u32, 0), r.calls);
    f.launched(400);
    f.onFocus(.{ .window = 9, .pid = 400, .time_ms = now_ms, .gesture = false }, &r);
    try testing.expectEqual(@as(u32, 1), r.calls);
    _ = f.disarm();
    // Its window comes during the linger, the session's target still the
    // one before the launch: the launched process is still the action's.
    var after: guard.Watch = .{ .prev = 0x10, .target = 0x30 };
    f.arm(&after, .{ .prev_id = 7, .home_pid = 100, .target_pid = 500 }, guard.linger_ms);
    f.onFocus(.{ .window = 13, .pid = 400, .time_ms = now_ms, .gesture = false }, &r);
    try testing.expectEqual(@as(u32, 2), r.calls);
    try testing.expect(after.restored);
    _ = f.disarm();
    // The next action forgets it.
    var next: guard.Watch = .{ .prev = 0x10, .target = 0x30 };
    f.arm(&next, .{ .prev_id = 7, .home_pid = 100, .target_pid = 500 }, null);
    f.onFocus(.{ .window = 13, .pid = 400, .time_ms = now_ms, .gesture = false }, &r);
    try testing.expectEqual(@as(u32, 2), r.calls);
    _ = f.disarm();
    // A linger of 0 ms is over before any record.
    var l: guard.Watch = .{ .prev = 0x10, .target = 0x20 };
    f.arm(&l, .{ .prev_id = 7, .home_pid = 100, .target_pid = 200 }, 0);
    f.onFocus(.{ .window = 9, .pid = 200, .time_ms = now_ms, .gesture = false }, &r);
    try testing.expectEqual(@as(u32, 2), r.calls);
}
