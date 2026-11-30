//! Real mouse and keyboard under GNOME (EP-024, decision 0014 D14): a
//! Mutter RemoteDesktop session on a connection of its own, its EI context
//! (`ConnectToEIS`), the absolute pointer and the keyboard, and the XKB
//! keymap that keyboard publishes. Under KDE (US-107) the same context
//! comes from KWin's `org.kde.KWin.EIS.RemoteDesktop.connectToEIS`, with
//! no session around it, called and relayed by the release guardian
//! (`kde/eis_guard.zig`).
//!
//! The session opens at the first input action and is primed before it
//! serves: a motion to where the pointer already is (a first click without
//! a motion before it is lost, and the first motion of a new device applies
//! its y alone), then a tap of a key nothing binds (the first key after
//! `Start` is lost, audit 4.1). Every character and key is resolved through
//! the keymap before any event goes out, so a keysym Mutter would drop in
//! silence is refused first (D9, FR-51). `RemoteDesktop.SetKeymap` is never
//! called: protogen denies it (FR-61).
//!
//! The dispatcher's thread acts; the kill switch's thread releases held
//! input (`releaseHeld`) when it trips, when the screen locks or when the
//! extension goes. `lock` serializes both on the one EI context. The
//! session dies with this connection: when the server is killed, Mutter
//! releases whatever is held (measured 2.6/3.0 ms, audit 4.1).

const std = @import("std");
const subtract = @import("../kde/subtract.zig");
const eis_guard = @import("../kde/eis_guard.zig");
const core = @import("core");
const keys = core.keys;
const input = core.input;
const dbus = @import("../wire/dbus.zig");
const ei = @import("../wire/ei.zig");
const xkb = @import("../wire/xkb.zig");
const sock = @import("../wire/sock.zig");
const c = @import("xkbcommon_h");
const Allocator = std.mem.Allocator;

const rd = dbus.ifaces.org_gnome_Mutter_RemoteDesktop;
const rds = dbus.ifaces.org_gnome_Mutter_RemoteDesktop_Session;
const mutter_rd = "org.gnome.Mutter.RemoteDesktop";

pub const closed_text = "Session d'entrée fermée par GNOME : relance l'action.";
pub const open_failed_text = "Session d'entrée GNOME impossible à ouvrir (RemoteDesktop) : réessaie dans un instant.";
pub const keymap_text = "Disposition clavier illisible : le clavier EI de GNOME n'a publié aucune keymap compilable. Réessaie dans un instant.";

/// The key the session is primed with: KEY_F15, which nothing of the
/// session binds.
pub const quiet_key = 185;
/// evdev buttons (BTN_LEFT, BTN_RIGHT, BTN_MIDDLE).
const btn_codes = [3]u32{ 0x110, 0x111, 0x112 };

/// What a failed call leaves for the tool.
pub const Fail = enum {
    none,
    /// Mutter closed the session (or its EIS) during the call.
    closed,
    /// The session could not be opened.
    open,
    /// A device is paused by the compositor.
    suspended,
    /// No keymap to resolve keys with.
    keymap,
    /// The action was cancelled, the kill switch tripped or lost its
    /// source, or the screen locked: nothing more goes out.
    halted,
    /// The keys of the pause shortcut (`reserved`, KDE): never sent.
    reserved,
};

/// A key and the modifier keys pressed around it.
pub const Stroke = struct { key: u32, mods: [6]u32 = undefined, mods_len: usize = 0 };

/// Who gives the EI context.
pub const Source = enum { mutter, kwin };

pub const Input = struct {
    gpa: Allocator,
    source: Source = .mutter,
    /// Why the release guardian gave no stream (US-107), for the refusal.
    guard_why: []const u8 = "",
    env: *const std.process.Environ.Map,
    /// A copy of the backend's libxkbcommon functions; the backend closes
    /// the library after this input is gone.
    lib: ?xkb.Lib,
    lock: std.Io.Mutex = .init,
    io: std.Io,
    bus: ?dbus.Connection = null,
    session_buf: [160]u8 = undefined,
    session_len: usize = 0,
    ctx: ?ei.Context = null,
    keymap: ?xkb.Keymap = null,
    /// The mapping the compiled keymap came from: a new one (a new
    /// keyboard device, a changed layout) compiles again.
    keymap_src: ?[*]const u8 = null,
    keymap_text: std.ArrayList(u8) = .empty,
    buttons: [3]bool = @splat(false),
    held: [16]u32 = undefined,
    held_len: usize = 0,
    /// The last injected pointer positions (logical) and when they went
    /// out, for the kill switch, under `lock`; `moves` counts injected
    /// motions.
    history: [16]Moved = undefined,
    history_len: usize = 0,
    history_next: usize = 0,
    moves: std.atomic.Value(u32) = .init(0),
    /// Sessions opened, for the selftest.
    opened: u32 = 0,
    /// The action counter of the control (`Control.epoch`): a session
    /// Mutter closes during an action ends that action with
    /// `closed_text`, and only the next action opens a new one.
    epoch: ?*const std.atomic.Value(u32) = null,
    used_epoch: u32 = 0,
    closed_epoch: ?u32 = null,
    fail: Fail = .none,
    /// The session was primed (a motion, then F15): a session opened only
    /// to read its keymap (`missing`) has sent nothing yet.
    primed: bool = false,
    /// Read under `lock` before each event (US-094): the request's cancel
    /// flag (a trip sets it), the kill switch's lock and subscription.
    /// Set by the backend once the kill switch runs.
    cancel: ?*const std.atomic.Value(bool) = null,
    locked: ?*const std.atomic.Value(bool) = null,
    armed: ?*const std.atomic.Value(bool) = null,
    /// The pause shortcut, whose keys no combination may press (KDE,
    /// FR-12): its press must always be someone else's.
    reserved: ?keys.Combo = null,
    /// Text went through EI's text interface since the last key (KWin).
    text_sent: bool = false,

    pub fn init(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, lib: ?xkb.Lib) Input {
        return .{ .gpa = gpa, .io = io, .env = env, .lib = lib };
    }

    pub fn deinit(in: *Input) void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.releaseLocked();
        in.teardown();
        in.keymap_text.deinit(in.gpa);
    }

    fn session(in: *const Input) []const u8 {
        return in.session_buf[0..in.session_len];
    }

    /// Whether a session is open.
    pub fn open(in: *Input) bool {
        return in.ctx != null;
    }

    /// Whether the next event needs the priming motion's position: no
    /// session, or one that has sent nothing yet.
    pub fn needsPrime(in: *Input) bool {
        return in.ctx == null or !in.primed;
    }

    /// Whether nothing may go out any more: a press after a trip, a lock or
    /// a lost subscription would act behind the user's back. Under `lock`.
    fn halted(in: *const Input) bool {
        if (in.cancel) |v| if (v.load(.acquire)) return true;
        if (in.locked) |v| if (v.load(.acquire)) return true;
        if (in.armed) |v| if (!v.load(.acquire)) return true;
        return false;
    }

    fn halt(in: *Input) input.InputError {
        in.fail = .halted;
        return error.InputBlocked;
    }

    /// Whether the absolute pointer and the keyboard are there, resumed and
    /// started; a device Mutter announced since is started here.
    fn devicesLive(x: *ei.Context) bool {
        for ([_]ei.Capability{ .pointer_absolute, .keyboard }) |cap| {
            const d = x.deviceWith(cap) orelse return false;
            if (!d.done or !d.resumed) return false;
            if (!d.emulating) x.start(d) catch return false;
        }
        return true;
    }

    /// Whether a button is held, for the caller's checks.
    pub fn buttonHeld(in: *Input) bool {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        return in.buttons[0] or in.buttons[1] or in.buttons[2];
    }

    /// The session ended from Mutter's side: an action that already used it
    /// fails to its end.
    fn closedNow(in: *Input) void {
        if (in.ctx != null) in.closed_epoch = in.used_epoch;
        in.teardown();
    }

    /// Closes the EI context (Mutter releases what is still held) and
    /// stops the session.
    fn teardown(in: *Input) void {
        if (in.ctx) |*x| {
            x.close();
            x.deinit();
        }
        in.ctx = null;
        if (in.keymap) |k| k.deinit();
        in.keymap = null;
        in.keymap_src = null;
        if (in.bus) |*b| {
            var arena: std.heap.ArenaAllocator = .init(in.gpa);
            defer arena.deinit();
            if (in.session_len > 0) {
                _ = b.callTyped(arena.allocator(), mutter_rd, in.session(), rds.Stop, .{}, struct {}, 200) catch {};
            }
            b.deinit();
        }
        in.bus = null;
        in.session_len = 0;
        in.buttons = @splat(false);
        in.held_len = 0;
        in.primed = false;
    }

    /// Opens a session; it is primed before its first event (`prime`).
    fn start(in: *Input) bool {
        var arena: std.heap.ArenaAllocator = .init(in.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        in.bus = dbus.Connection.session(in.gpa, in.env, 1000) catch return false;
        const b = &in.bus.?;
        if (in.source == .kwin) return in.startKwin(a, b);
        const path = (b.callTyped(a, mutter_rd, "/org/gnome/Mutter/RemoteDesktop", rd.CreateSession, .{}, struct { dbus.ObjectPath }, 1000) catch return false)[0].path;
        if (path.len > in.session_buf.len) return false;
        @memcpy(in.session_buf[0..path.len], path);
        in.session_len = path.len;
        _ = b.callTyped(a, mutter_rd, path, rds.Start, .{}, struct {}, 1000) catch return false;
        const Entry = dbus.DictEntry([]const u8, dbus.Variant);
        const fd = (b.callTyped(a, mutter_rd, path, rds.ConnectToEIS, .{@as([]const Entry, &.{})}, struct { dbus.Fd }, 1000) catch return false)[0].fd;
        in.ctx = ei.Context.init(in.gpa, fd, &.{ .pointer_absolute, .button, .scroll, .keyboard }) catch {
            _ = std.os.linux.close(fd);
            return false;
        };
        const x = &in.ctx.?;
        x.waitReady(sock.deadlineIn(3000)) catch return false;
        // Mutter announces one device per capability group, one after
        // another: wait for each (AGENTS.md, waitDevice).
        const abs = x.waitDevice(.pointer_absolute, sock.deadlineIn(3000)) catch return false;
        x.start(abs) catch return false;
        const kbd = x.waitDevice(.keyboard, sock.deadlineIn(3000)) catch return false;
        x.start(kbd) catch return false;
        in.opened += 1;
        return true;
    }

    /// KWin's context, through the release guardian (`kde/eis_guard.zig`):
    /// the guardian calls `connectToEIS` and relays, so that KWin never
    /// sees the caller of a context that holds a modifier go. KWin
    /// announces the keyboard device once its keymap is ready.
    fn startKwin(in: *Input, a: Allocator, b: *dbus.Connection) bool {
        _ = .{ a, b };
        const fd = eis_guard.open(in.gpa, &in.guard_why) orelse return false;
        in.ctx = ei.Context.init(in.gpa, fd, &.{ .pointer_absolute, .button, .scroll, .keyboard, .text }) catch {
            _ = std.os.linux.close(fd);
            return false;
        };
        const x = &in.ctx.?;
        x.waitReady(sock.deadlineIn(3000)) catch return false;
        const abs = x.waitDevice(.pointer_absolute, sock.deadlineIn(3000)) catch return false;
        x.start(abs) catch return false;
        const kbd = x.waitDevice(.keyboard, sock.deadlineIn(3000)) catch return false;
        if (kbd != abs) x.start(kbd) catch return false;
        in.opened += 1;
        return true;
    }

    /// Priming (audit 4.1, decision 0014): a motion where the pointer
    /// already is (`at`), which moves nothing; then a key nothing binds,
    /// since the first key of a session is lost. A motion that leaves the
    /// pointer on the hot corner's barriers is checked by the caller.
    fn prime(in: *Input, at: ?[2]f32) bool {
        const x = &in.ctx.?;
        if (at) |p| {
            const d = x.deviceWith(.pointer_absolute) orelse return false;
            x.moveTo(d, p[0], p[1]) catch return false;
            x.frame(d, ei.Context.nowUs()) catch return false;
            in.noteMove(p);
            in.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        const k = x.deviceWith(.keyboard) orelse return false;
        for ([_]bool{ true, false }) |press| {
            x.key(k, quiet_key, press) catch return false;
            x.frame(k, ei.Context.nowUs()) catch return false;
        }
        in.io.sleep(.fromMilliseconds(20), .awake) catch {};
        in.primed = true;
        return true;
    }

    /// The session, opened if needed and primed when `send` (an event
    /// follows); on a closed one, the next call opens a new one. Under
    /// `lock`.
    fn ready(in: *Input, at: ?[2]f32, send: bool) bool {
        if (!in.sessionReady()) return false;
        if (!send or in.primed) return true;
        if (in.prime(at)) return true;
        in.teardown();
        in.fail = .open;
        return false;
    }

    fn sessionReady(in: *Input) bool {
        const epoch = if (in.epoch) |e| e.load(.acquire) else 0;
        if (in.ctx) |*x| {
            // What came since: pings, a keymap, a device paused or gone,
            // the end of the connection.
            x.dispatch(sock.nowNs()) catch |e| switch (e) {
                error.Timeout => {},
                else => in.closedNow(),
            };
        }
        if (in.ctx) |*x| if (!devicesLive(x)) {
            // Mutter replaces its devices when the displays change (a new
            // absolute region): what was held went with them.
            if (in.held_len > 0 or in.buttons[0] or in.buttons[1] or in.buttons[2]) {
                in.fail = .closed;
                in.closedNow();
                return false;
            }
            in.teardown();
        };
        if (in.ctx != null) {
            in.used_epoch = epoch;
            return true;
        }
        if (in.closed_epoch) |closed| if (in.epoch != null and closed == epoch) {
            in.fail = .closed;
            return false;
        };
        in.closed_epoch = null;
        if (in.start()) {
            in.used_epoch = epoch;
            return true;
        }
        in.teardown();
        in.fail = .open;
        return false;
    }

    pub const Moved = struct { ns: u64, at: [2]f32 };

    fn noteMove(in: *Input, p: [2]f32) void {
        in.history[in.history_next] = .{ .ns = sock.nowNs(), .at = p };
        in.history_next = (in.history_next + 1) % in.history.len;
        in.history_len = @min(in.history_len + 1, in.history.len);
        _ = in.moves.fetchAdd(1, .acq_rel);
    }

    /// Where the server had put the pointer at `ns` (CLOCK_MONOTONIC), seen
    /// from `at`, the pointer of a physical gesture then: the injected
    /// position nearest `at` among the last one sent before `ns - slack_ns`
    /// and those sent within `slack_ns` of `ns`, since Clutter gives the
    /// gesture's time in whole milliseconds and an injected motion reaches
    /// Mutter after it was sent. Else the oldest one kept; null before any.
    pub fn movedNear(in: *Input, ns: u64, at: [2]f32) ?[2]f32 {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        if (in.history_len == 0) return null;
        const lo = ns -| slack_ns;
        var before: ?Moved = null;
        var oldest: Moved = in.history[(in.history_next + in.history.len - in.history_len) % in.history.len];
        for (0..in.history_len) |i| {
            const m = in.history[(in.history_next + in.history.len - 1 - i) % in.history.len];
            if (m.ns < oldest.ns) oldest = m;
            if (m.ns <= lo and (before == null or m.ns > before.?.ns)) before = m;
        }
        var best: [2]f32 = (before orelse oldest).at;
        for (0..in.history_len) |i| {
            const m = in.history[(in.history_next + in.history.len - 1 - i) % in.history.len];
            if (m.ns <= lo or m.ns > ns + slack_ns) continue;
            if (dist2(m.at, at) < dist2(best, at)) best = m.at;
        }
        return best;
    }

    /// KDE's subtraction (P2, A41): whether a cursor at `at`, reported at
    /// `ns`, is more than 8 px from every position injected lately and
    /// from the last one. A cursor never injected is someone else's.
    pub fn movedByOther(in: *Input, at: [2]f32, ns: u64) bool {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        const last: ?[2]f32 = if (in.history_len == 0) null else in.history[(in.history_next + in.history.len - 1) % in.history.len].at;
        const d = subtract.nearest(in.history[0..in.history_len], last, at, ns) orelse return true;
        return d > subtract.threshold_px;
    }

    /// One character outside the layout through EI's text interface
    /// (KWin, A34): KWin commits it to the focused client.
    pub fn utf8(in: *Input, cp: u21, at: ?[2]f32) input.InputError!void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.fail = .none;
        if (in.halted()) return in.halt();
        if (!in.ready(at, true)) return error.InputBlocked;
        const x = &in.ctx.?;
        const d = x.deviceWith(.text) orelse {
            in.fail = .closed;
            return error.InputBlocked;
        };
        if (!d.emulating) x.start(d) catch |e| return in.failed(e);
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.Unmappable;
        x.text(d, buf[0..n]) catch |e| return in.failed(e);
        x.frame(d, ei.Context.nowUs()) catch |e| return in.failed(e);
        in.text_sent = true;
    }

    /// Before a key that follows text sent through EI's text interface
    /// (KWin): a round trip, so that KWin has committed that text to the
    /// client before the key. Without it a full Plasma session delivered a
    /// space typed between two commits after the second (US-129).
    pub fn textBarrier(in: *Input) input.InputError!void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        if (!in.text_sent) return;
        in.text_sent = false;
        const x = if (in.ctx) |*ctx| ctx else return;
        x.roundtrip(sock.deadlineIn(150)) catch |e| return in.failed(e);
    }

    /// The last injected position, null before any.
    pub fn lastMoved(in: *Input) ?[2]f32 {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        if (in.history_len == 0) return null;
        return in.history[(in.history_next + in.history.len - 1) % in.history.len].at;
    }

    /// Clutter's millisecond plus the time an injected motion takes to
    /// reach Mutter.
    pub const slack_ns = 2 * std.time.ns_per_ms;

    fn dist2(a: [2]f32, b: [2]f32) f32 {
        return (a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]);
    }

    /// After an EI failure: a closed connection ends the session.
    fn failed(in: *Input, e: ei.Error) input.InputError {
        switch (e) {
            error.Suspended => in.fail = .suspended,
            error.Unsupported, error.BadArguments, error.OutOfMemory => in.fail = .closed,
            error.Disconnected, error.Timeout, error.Malformed => {
                in.fail = .closed;
                in.closedNow();
            },
        }
        return error.InputBlocked;
    }

    fn device(in: *Input, cap: ei.Capability) input.InputError!*ei.Device {
        const x = &in.ctx.?;
        return x.deviceWith(cap) orelse {
            in.fail = .closed;
            in.teardown();
            return error.InputBlocked;
        };
    }

    // ------------------------------------------------------------ pointer

    pub const Mouse = union(enum) {
        move: [2]f32,
        down: input.Button,
        up: input.Button,
        wheel: struct { horizontal: bool, clicks: i32 },
    };

    /// Sends `events` in order, each in its own frame. `at` primes a new
    /// session.
    /// Every event, and every notch of a wheel, is checked against
    /// `halted` first: a trip or a lock in the middle of an action stops
    /// the rest of it.
    pub fn mouse(in: *Input, events: []const Mouse, at: ?[2]f32) input.InputError!void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.fail = .none;
        if (in.halted()) return in.halt();
        if (!in.ready(at, true)) return error.InputBlocked;
        for (events) |e| switch (e) {
            // One frame per notch, as a wheel does; EI's positive dy is
            // down, the core's positive clicks are up.
            .wheel => |w| {
                const n: u32 = @abs(w.clicks);
                const step: i32 = if (w.clicks > 0) 120 else -120;
                for (0..n) |i| {
                    if (in.halted()) return in.halt();
                    in.notch(w.horizontal, step) catch |err| return in.failed(err);
                    if (i + 1 < n) {
                        // The kill switch's release waits on `lock`.
                        in.lock.unlock(in.io);
                        in.io.sleep(.fromMilliseconds(2), .awake) catch {};
                        in.lock.lockUncancelable(in.io);
                        if (in.ctx == null) return in.halt();
                    }
                }
            },
            else => {
                if (in.halted()) return in.halt();
                in.mouseOne(e) catch |err| return in.failed(err);
            },
        };
    }

    fn notch(in: *Input, horizontal: bool, step: i32) ei.Error!void {
        const x = &in.ctx.?;
        const d = x.deviceWith(.pointer_absolute) orelse return error.Disconnected;
        if (horizontal) try x.scrollDiscrete(d, step, 0) else try x.scrollDiscrete(d, 0, -step);
        try x.frame(d, ei.Context.nowUs());
    }

    fn mouseOne(in: *Input, e: Mouse) ei.Error!void {
        const x = &in.ctx.?;
        const d = x.deviceWith(.pointer_absolute) orelse return error.Disconnected;
        switch (e) {
            .move => |p| {
                // Counted before it is sent: a pointer read that shows it
                // finds the count already changed (`KillSwitch.measure`).
                in.noteMove(p);
                try x.moveTo(d, p[0], p[1]);
            },
            .down => |b| {
                // Held from before it goes out: a press whose frame fails
                // is still released.
                in.buttons[@backingInt(b)] = true;
                try x.button(d, btn_codes[@backingInt(b)], true);
            },
            .up => |b| {
                try x.button(d, btn_codes[@backingInt(b)], false);
                in.buttons[@backingInt(b)] = false;
            },
            .wheel => unreachable,
        }
        try x.frame(d, ei.Context.nowUs());
    }

    // ------------------------------------------------------------ keyboard

    /// The keymap of the keyboard device, compiled again when the device
    /// published a new one (a changed layout). Under `lock`.
    fn currentKeymap(in: *Input) ?xkb.Keymap {
        const lib = if (in.lib) |*l| l else return null;
        const x = &in.ctx.?;
        const km = x.keymap() orelse return null;
        if (in.keymap != null and in.keymap_src == km.text.ptr) return in.keymap;
        if (in.keymap) |k| k.deinit();
        in.keymap = null;
        in.keymap_text.resize(in.gpa, km.text.len + 1) catch return null;
        in.keymap = xkb.Keymap.fromString(lib, km.text, in.keymap_text.items) orelse return null;
        in.keymap_src = km.text.ptr;
        return in.keymap;
    }

    fn group(in: *Input) u32 {
        return (in.ctx.?.keymap() orelse return 0).group;
    }

    /// The layout's name and the characters of `text` it cannot type,
    /// listed once each; new lines are the Return key. Null when every
    /// character has a key, or when no keymap is known (the keys refuse
    /// then).
    /// The session it opens is not primed: a refused text sends nothing.
    pub fn missing(in: *Input, a: Allocator, text: []const u8) ?struct { layout: []const u8, chars: []const u8 } {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        if (!in.ready(null, false)) return null;
        const km = in.currentKeymap() orelse return null;
        const g = in.group();
        var list: std.ArrayList(u8) = .empty;
        var seen: std.ArrayList(u21) = .empty;
        const view = std.unicode.Utf8View.init(text) catch return null;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp == '\n' or cp == '\r') continue;
            if (charStroke(km, cp, g) != null) continue;
            if (std.mem.indexOfScalar(u21, seen.items, cp) != null) continue;
            seen.append(a, cp) catch return null;
            if (list.items.len > 0) list.appendSlice(a, ", ") catch return null;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch continue;
            list.appendSlice(a, buf[0..n]) catch return null;
        }
        if (seen.items.len == 0) return null;
        return .{ .layout = a.dupe(u8, km.layoutName(g)) catch "?", .chars = list.items };
    }

    /// Presses, releases or taps `combo`. `at` primes a new session.
    pub fn combo(in: *Input, cmb: keys.Combo, action: input.KeyAction, at: ?[2]f32) input.InputError!void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.fail = .none;
        // A release always goes: it only lets go of what is held.
        if (action != .release and in.halted()) return in.halt();
        if (!in.ready(at, action != .release)) return error.InputBlocked;
        const km = in.currentKeymap() orelse {
            in.fail = .keymap;
            return error.InputBlocked;
        };
        const s = try resolve(km, cmb, in.group());
        // Compared as keys: `ctrl+alt+N` presses `ctrl+alt+shift+n`.
        if (action != .release) if (in.reserved) |r| {
            const rs = resolve(km, r, in.group()) catch null;
            if (rs != null and sameStroke(s, rs.?)) {
                in.fail = .reserved;
                return error.InputBlocked;
            }
        };
        in.strokeSend(s, action) catch |e| return in.failed(e);
    }

    /// Types one code point through the layout.
    pub fn char(in: *Input, cp: u21, at: ?[2]f32) input.InputError!void {
        return in.combo(.{ .key = .{ .char = cp } }, .tap, at);
    }

    fn strokeSend(in: *Input, s: Stroke, action: input.KeyAction) ei.Error!void {
        const x = &in.ctx.?;
        const d = x.deviceWith(.keyboard) orelse return error.Disconnected;
        if (action != .release) {
            for (s.mods[0..s.mods_len]) |m| try in.keyEvent(x, d, m, true);
            try in.keyEvent(x, d, s.key, true);
        }
        if (action != .press) {
            try in.keyEvent(x, d, s.key, false);
            var i = s.mods_len;
            while (i > 0) {
                i -= 1;
                try in.keyEvent(x, d, s.mods[i], false);
            }
        }
    }

    fn keyEvent(in: *Input, x: *ei.Context, d: *ei.Device, code: u32, press: bool) ei.Error!void {
        if (!press and std.mem.indexOfScalar(u32, in.held[0..in.held_len], code) == null) return;
        // A press is held from before it goes out: one whose frame fails is
        // still released.
        if (press and std.mem.indexOfScalar(u32, in.held[0..in.held_len], code) == null) {
            if (in.held_len == in.held.len) return error.BadArguments;
            in.held[in.held_len] = code;
            in.held_len += 1;
        }
        try x.key(d, code, press);
        try x.frame(d, ei.Context.nowUs());
        if (press) return;
        if (std.mem.indexOfScalar(u32, in.held[0..in.held_len], code)) |i| {
            in.held[i] = in.held[in.held_len - 1];
            in.held_len -= 1;
        }
    }

    // ------------------------------------------------------------ release

    /// Whether a key or a button is held.
    pub fn holding(in: *Input) bool {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        return in.held_len > 0 or in.buttons[0] or in.buttons[1] or in.buttons[2];
    }

    /// A release that cannot go out (a device gone or paused, a write
    /// that failed) ends the session: Mutter releases what an EI context
    /// held when it closes.
    fn releaseLocked(in: *Input) void {
        const x = if (in.ctx) |*v| v else return;
        var lost = false;
        if (in.held_len > 0) {
            if (x.deviceWith(.keyboard)) |d| {
                while (in.held_len > 0) {
                    const code = in.held[in.held_len - 1];
                    in.keyEvent(x, d, code, false) catch {
                        lost = true;
                        break;
                    };
                }
            } else lost = true;
        }
        if (in.buttons[0] or in.buttons[1] or in.buttons[2]) {
            if (x.deviceWith(.pointer_absolute)) |d| {
                for (&in.buttons, btn_codes) |*held, code| if (held.*) {
                    held.* = false;
                    x.button(d, code, false) catch {
                        lost = true;
                        continue;
                    };
                    x.frame(d, ei.Context.nowUs()) catch {
                        lost = true;
                    };
                };
            } else lost = true;
        }
        if (lost) in.teardown();
    }

    /// Releases every held key and button through EI (kill switch thread
    /// and dispatcher). The session stays.
    pub fn releaseHeld(in: *Input) void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.releaseLocked();
    }

    /// FR-07, US-093: releases what is held through EI, then stops the
    /// session, whose end makes Mutter release anything left. Without
    /// anything held, the session stays for the next action.
    pub fn releaseAll(in: *Input) void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        const any = in.held_len > 0 or in.buttons[0] or in.buttons[1] or in.buttons[2];
        in.releaseLocked();
        if (any) in.teardown();
    }

    /// Releases what is held and ends the session from this side, as the
    /// end of an action set does (selftest: the first key of a new session).
    pub fn endSession(in: *Input) void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.releaseLocked();
        in.teardown();
    }

    /// Ends the session as Mutter does from its side (selftest: a session
    /// closed under the server).
    pub fn stopBehind(in: *Input) void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        const b = if (in.bus) |*v| v else return;
        var arena: std.heap.ArenaAllocator = .init(in.gpa);
        defer arena.deinit();
        _ = b.callTyped(arena.allocator(), mutter_rd, in.session(), rds.Stop, .{}, struct {}, 1000) catch {};
    }

    /// Answers EI pings and notices a closed session between actions (the
    /// kill switch's thread, once a second).
    pub fn idle(in: *Input) void {
        if (!in.lock.tryLock()) return;
        defer in.lock.unlock(in.io);
        const x = if (in.ctx) |*v| v else return;
        x.dispatch(sock.nowNs()) catch |e| switch (e) {
            error.Timeout => {},
            else => in.closedNow(),
        };
    }
};

// ---------------------------------------------------------------- keys

/// The keysym of a named key, or the XKB name of its key for keys whose
/// keysym depends on the layout (F13 and up) or on NumLock (the keypad).
const Named = union(enum) { sym: u32, name: [*:0]const u8 };

fn namedKey(k: keys.Key) Named {
    return switch (k) {
        .enter => .{ .sym = c.XKB_KEY_Return },
        .tab => .{ .sym = c.XKB_KEY_Tab },
        .escape => .{ .sym = c.XKB_KEY_Escape },
        .backspace => .{ .sym = c.XKB_KEY_BackSpace },
        .delete => .{ .sym = c.XKB_KEY_Delete },
        .insert => .{ .sym = c.XKB_KEY_Insert },
        .home => .{ .sym = c.XKB_KEY_Home },
        .end => .{ .sym = c.XKB_KEY_End },
        .page_up => .{ .sym = c.XKB_KEY_Prior },
        .page_down => .{ .sym = c.XKB_KEY_Next },
        .up => .{ .sym = c.XKB_KEY_Up },
        .down => .{ .sym = c.XKB_KEY_Down },
        .left => .{ .sym = c.XKB_KEY_Left },
        .right => .{ .sym = c.XKB_KEY_Right },
        .space => .{ .sym = c.XKB_KEY_space },
        .caps_lock => .{ .sym = c.XKB_KEY_Caps_Lock },
        .num_lock => .{ .sym = c.XKB_KEY_Num_Lock },
        .scroll_lock => .{ .sym = c.XKB_KEY_Scroll_Lock },
        .pause => .{ .sym = c.XKB_KEY_Pause },
        .print_screen => .{ .sym = c.XKB_KEY_Print },
        .menu => .{ .sym = c.XKB_KEY_Menu },
        .shift => .{ .sym = c.XKB_KEY_Shift_L },
        .ctrl => .{ .sym = c.XKB_KEY_Control_L },
        .alt => .{ .sym = c.XKB_KEY_Alt_L },
        .super => .{ .sym = c.XKB_KEY_Super_L },
        .f1 => .{ .sym = c.XKB_KEY_F1 },
        .f2 => .{ .sym = c.XKB_KEY_F2 },
        .f3 => .{ .sym = c.XKB_KEY_F3 },
        .f4 => .{ .sym = c.XKB_KEY_F4 },
        .f5 => .{ .sym = c.XKB_KEY_F5 },
        .f6 => .{ .sym = c.XKB_KEY_F6 },
        .f7 => .{ .sym = c.XKB_KEY_F7 },
        .f8 => .{ .sym = c.XKB_KEY_F8 },
        .f9 => .{ .sym = c.XKB_KEY_F9 },
        .f10 => .{ .sym = c.XKB_KEY_F10 },
        .f11 => .{ .sym = c.XKB_KEY_F11 },
        .f12 => .{ .sym = c.XKB_KEY_F12 },
        .f13 => .{ .name = "FK13" },
        .f14 => .{ .name = "FK14" },
        .f15 => .{ .name = "FK15" },
        .f16 => .{ .name = "FK16" },
        .f17 => .{ .name = "FK17" },
        .f18 => .{ .name = "FK18" },
        .f19 => .{ .name = "FK19" },
        .f20 => .{ .name = "FK20" },
        .f21 => .{ .name = "FK21" },
        .f22 => .{ .name = "FK22" },
        .f23 => .{ .name = "FK23" },
        .f24 => .{ .name = "FK24" },
        .kp_0 => .{ .name = "KP0" },
        .kp_1 => .{ .name = "KP1" },
        .kp_2 => .{ .name = "KP2" },
        .kp_3 => .{ .name = "KP3" },
        .kp_4 => .{ .name = "KP4" },
        .kp_5 => .{ .name = "KP5" },
        .kp_6 => .{ .name = "KP6" },
        .kp_7 => .{ .name = "KP7" },
        .kp_8 => .{ .name = "KP8" },
        .kp_9 => .{ .name = "KP9" },
        .kp_add => .{ .name = "KPAD" },
        .kp_subtract => .{ .name = "KPSU" },
        .kp_multiply => .{ .name = "KPMU" },
        .kp_divide => .{ .name = "KPDV" },
        .kp_decimal => .{ .name = "KPDL" },
        .kp_enter => .{ .name = "KPEN" },
        .volume_mute => .{ .sym = c.XKB_KEY_XF86AudioMute },
        .volume_up => .{ .sym = c.XKB_KEY_XF86AudioRaiseVolume },
        .volume_down => .{ .sym = c.XKB_KEY_XF86AudioLowerVolume },
        .media_play => .{ .sym = c.XKB_KEY_XF86AudioPlay },
        .media_stop => .{ .sym = c.XKB_KEY_XF86AudioStop },
        .media_next => .{ .sym = c.XKB_KEY_XF86AudioNext },
        .media_prev => .{ .sym = c.XKB_KEY_XF86AudioPrev },
    };
}

/// The key of a modifier XKB names (a real or a virtual modifier).
fn modifierSym(name: []const u8) ?u32 {
    const table = [_]struct { []const u8, u32 }{
        .{ "Shift", c.XKB_KEY_Shift_L },              .{ "Control", c.XKB_KEY_Control_L },           .{ "Mod1", c.XKB_KEY_Alt_L },
        .{ "Alt", c.XKB_KEY_Alt_L },                  .{ "Mod4", c.XKB_KEY_Super_L },                .{ "Super", c.XKB_KEY_Super_L },
        .{ "Mod5", c.XKB_KEY_ISO_Level3_Shift },      .{ "LevelThree", c.XKB_KEY_ISO_Level3_Shift }, .{ "Mod3", c.XKB_KEY_ISO_Level5_Shift },
        .{ "LevelFive", c.XKB_KEY_ISO_Level5_Shift },
    };
    for (table) |t| if (std.mem.eql(u8, t[0], name)) return t[1];
    return null;
}

/// The key of a keysym that needs no modifier (a modifier key itself).
fn plainKey(km: xkb.Keymap, sym: u32, g: u32) ?u32 {
    const s = km.find(sym, g) orelse return null;
    return s.key;
}

/// Whether two strokes press the same key with the same modifier keys, in
/// any order.
pub fn sameStroke(a: Stroke, b: Stroke) bool {
    if (a.key != b.key or a.mods_len != b.mods_len) return false;
    for (a.mods[0..a.mods_len]) |m| if (std.mem.indexOfScalar(u32, b.mods[0..b.mods_len], m) == null) return false;
    return true;
}

/// The stroke of one code point, or null when the layout lacks it.
pub fn charStroke(km: xkb.Keymap, cp: u21, g: u32) ?Stroke {
    const sym = km.keysymOf(cp);
    if (sym == 0) return null;
    const s = km.find(sym, g) orelse return null;
    var out: Stroke = .{ .key = s.key };
    if (!addMask(km, &out, s.mods, g)) return null;
    return out;
}

fn addMod(out: *Stroke, code: u32) bool {
    if (std.mem.indexOfScalar(u32, out.mods[0..out.mods_len], code) != null) return true;
    if (out.mods_len == out.mods.len) return false;
    out.mods[out.mods_len] = code;
    out.mods_len += 1;
    return true;
}

/// Adds the keys of the modifiers in `mask`; false when one has no key.
fn addMask(km: xkb.Keymap, out: *Stroke, mask: u32, g: u32) bool {
    var names: [8][]const u8 = undefined;
    for (km.modifierNames(mask, &names)) |n| {
        const sym = modifierSym(n) orelse return false;
        const code = plainKey(km, sym, g) orelse return false;
        if (!addMod(out, code)) return false;
    }
    return true;
}

/// A combination on the active layout: its modifiers (ctrl, alt, shift,
/// super, in that order), then those the character needs (Shift for `A`,
/// AltGr for `@` in fr).
pub fn resolve(km: xkb.Keymap, cmb: keys.Combo, g: u32) input.InputError!Stroke {
    var out: Stroke = .{ .key = 0 };
    const order = [_]struct { on: bool, sym: u32 }{
        .{ .on = cmb.mods.ctrl, .sym = c.XKB_KEY_Control_L },
        .{ .on = cmb.mods.alt, .sym = c.XKB_KEY_Alt_L },
        .{ .on = cmb.mods.shift, .sym = c.XKB_KEY_Shift_L },
        .{ .on = cmb.mods.super, .sym = c.XKB_KEY_Super_L },
    };
    for (order) |o| if (o.on) {
        const code = plainKey(km, o.sym, g) orelse return error.Unmappable;
        if (!addMod(&out, code)) return error.Unmappable;
    };
    switch (cmb.key) {
        .key => |k| switch (namedKey(k)) {
            .sym => |sym| {
                const s = km.find(sym, g) orelse return error.Unmappable;
                out.key = s.key;
                if (!addMask(km, &out, s.mods, g)) return error.Unmappable;
            },
            .name => |n| out.key = km.keyByName(n) orelse return error.Unmappable,
        },
        .char => |cp| {
            const s = charStroke(km, cp, g) orelse return error.Unmappable;
            out.key = s.key;
            for (s.mods[0..s.mods_len]) |m| if (!addMod(&out, m)) return error.Unmappable;
        },
    }
    return out;
}

const testing = std.testing;

fn named(lib: *const xkb.Lib, layout: [*:0]const u8) ?xkb.Keymap {
    const ctx = lib.context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return null;
    const names: c.struct_xkb_rule_names = .{ .rules = "evdev", .model = "pc105", .layout = layout };
    const km = lib.keymap_new_from_names(ctx, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse {
        lib.context_unref(ctx);
        return null;
    };
    return .{ .lib = lib, .context = ctx, .keymap = km };
}

test "every named key of keys.zig resolves on us, with the modifiers of its combination" {
    var lib = xkb.Lib.load(xkb.library_name) orelse return error.SkipZigTest;
    const us = named(&lib, "us") orelse return error.SkipZigTest;
    defer us.deinit();
    for (std.enums.values(keys.Key)) |k| _ = try resolve(us, .{ .key = .{ .key = k } }, 0);
    // ctrl+a: Control_L (KEY_LEFTCTRL 29) then KEY_A (30).
    const ca = try resolve(us, .{ .mods = .{ .ctrl = true }, .key = .{ .char = 'a' } }, 0);
    try testing.expectEqual(@as(u32, 30), ca.key);
    try testing.expectEqualSlices(u32, &.{29}, ca.mods[0..ca.mods_len]);
    // shift+Tab: KEY_LEFTSHIFT (42) then KEY_TAB (15).
    const st = try resolve(us, .{ .mods = .{ .shift = true }, .key = .{ .key = .tab } }, 0);
    try testing.expectEqual(@as(u32, 15), st.key);
    try testing.expectEqualSlices(u32, &.{42}, st.mods[0..st.mods_len]);
    // `A` adds Shift itself; `;` needs none on us.
    const big = try resolve(us, .{ .key = .{ .char = 'A' } }, 0);
    try testing.expectEqualSlices(u32, &.{42}, big.mods[0..big.mods_len]);
    try testing.expectEqual(@as(usize, 0), (try resolve(us, .{ .key = .{ .char = ';' } }, 0)).mods_len);
    // é has no key on us: refused before anything is sent.
    try testing.expectError(error.Unmappable, resolve(us, .{ .key = .{ .char = 'é' } }, 0));
    // Every printable ASCII character has a key on us.
    for (0x20..0x7f) |cp| try testing.expect(charStroke(us, @intCast(cp), 0) != null);
}

test "fr: é is a plain key, @ needs AltGr (ISO_Level3_Shift)" {
    var lib = xkb.Lib.load(xkb.library_name) orelse return error.SkipZigTest;
    const fr = named(&lib, "fr") orelse return error.SkipZigTest;
    defer fr.deinit();
    const e = charStroke(fr, 'é', 0).?;
    try testing.expectEqual(@as(u32, 3), e.key);
    try testing.expectEqual(@as(usize, 0), e.mods_len);
    const at = charStroke(fr, '@', 0).?;
    try testing.expectEqual(@as(u32, 11), at.key);
    // One key carries ISO_Level3_Shift in fr: <LVL3> (84) or KEY_RIGHTALT (100).
    try testing.expectEqual(@as(usize, 1), at.mods_len);
    try testing.expect(at.mods[0] == 84 or at.mods[0] == 100);
}

test "a physical gesture is measured from the injected position nearest it within Clutter's millisecond" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var in: Input = .init(testing.allocator, testing.io, &env, null);
    const ms = std.time.ns_per_ms;
    // A drag step every 15 ms, 25 px apart, as left_click_drag sends them.
    for ([_]u64{ 100, 115, 130 }, 0..) |t, i| {
        in.history[i] = .{ .ns = t * ms, .at = .{ 100 + 25 * @as(f32, @floatFromInt(i)), 200 } };
    }
    in.history_len = 3;
    in.history_next = 3;
    // The step of 115 ms went out at 115.0; a gesture at 115.6 ms has the
    // Clutter time 115: measured from the step before, a 3 px gesture
    // would be 28 px. It is 3 from the step of 115.
    try testing.expectEqual([2]f32{ 125, 200 }, in.movedNear(115 * ms, .{ 128, 200 }).?);
    // The same gesture while the step of 115 had not reached Mutter yet:
    // 3 px from the step before.
    try testing.expectEqual([2]f32{ 100, 200 }, in.movedNear(115 * ms, .{ 103, 200 }).?);
    // Far from any step, the last one sent before it.
    try testing.expectEqual([2]f32{ 125, 200 }, in.movedNear(122 * ms, .{ 140, 210 }).?);
    // Before any step kept: the oldest.
    try testing.expectEqual([2]f32{ 100, 200 }, in.movedNear(50 * ms, .{ 0, 0 }).?);
    try testing.expectEqual([2]f32{ 150, 200 }, in.lastMoved().?);
}

test "after a trip, a lock or a lost subscription nothing more goes out, but a release still may" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var in: Input = .init(testing.allocator, testing.io, &env, null);
    defer in.deinit();
    var cancel: std.atomic.Value(bool) = .init(true);
    var locked: std.atomic.Value(bool) = .init(false);
    var armed: std.atomic.Value(bool) = .init(true);
    in.cancel = &cancel;
    in.locked = &locked;
    in.armed = &armed;
    // Cancelled (a trip sets it): refused before any session opens.
    try testing.expectError(error.InputBlocked, in.mouse(&.{.{ .move = .{ 10, 10 } }}, .{ 0, 0 }));
    try testing.expectEqual(Fail.halted, in.fail);
    try testing.expectError(error.InputBlocked, in.combo(.{ .key = .{ .char = 'a' } }, .tap, null));
    try testing.expectEqual(Fail.halted, in.fail);
    cancel.store(false, .release);
    locked.store(true, .release);
    try testing.expectError(error.InputBlocked, in.combo(.{ .key = .{ .char = 'a' } }, .press, null));
    try testing.expectEqual(Fail.halted, in.fail);
    locked.store(false, .release);
    armed.store(false, .release);
    try testing.expectError(error.InputBlocked, in.mouse(&.{.{ .down = .left }}, null));
    try testing.expectEqual(Fail.halted, in.fail);
    try testing.expectEqual(@as(u32, 0), in.opened);
    // A release is never halted: here it fails only for want of a session
    // bus.
    try testing.expectError(error.InputBlocked, in.combo(.{ .key = .{ .char = 'a' } }, .release, null));
    try testing.expect(in.fail != .halted);
}
