//! `neo-compute kde-probe [--real-session] [SECONDS]` (US-105, probes A27,
//! A28 and A41). Whether KWin gives this server, a process without a
//! `.desktop` file, what the KDE backend rests on, without a dialog:
//!
//! - `eis`: a context opened by `connectToEIS`, closed without any event;
//! - `capture`: `CaptureWindow` of a window the probe opened;
//! - `script`: a KWin script that only lists the windows, loaded then
//!   unloaded;
//! - `pointer`: `workspace.cursorPos` read, a change signal received while
//!   the pointer moves, `org.freedesktop.a11y.PointerLocator.QueryPointer`
//!   called;
//! - `shortcut`: a pause shortcut declared, pressed, then removed with its
//!   script;
//! - `subtract` (A41): for SECONDS (60 by default) the probe injects 200
//!   absolute positions through EIS into its window while at least 30
//!   physical motions of more than 8 px happen, and classifies each cursor
//!   report by subtraction (`subtract.zig`).
//! - `evdev` (US-130, A42), in the `kde-vm` bench: the same physical
//!   motions, QEMU's tablet for the guest, read from `/dev/input`; each
//!   must be read within 100 ms and no evdev event may come without one.
//!   The subtraction is then a measure only, its misses written out.
//!
//! A dialog is a window that appears during a step and that the probe did
//! not open. On a real session the physical motions are the user's, asked
//! for on stderr; in a `kde` test session they come from the host KWin's
//! EIS (`physical.zig`), which reaches the KWin under test as its own
//! pointer, and the probe knows when and where each one went. Outside a
//! test session it needs `--real-session`: it moves the pointer.

const std = @import("std");
const linux = std.os.linux;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const kwin = @import("kwin.zig");
const desktop = @import("desktop.zig");
const physical = @import("physical.zig");
const screenshot = @import("screenshot.zig");
const subtract = @import("subtract.zig");
const shell = @import("../gnome/shell.zig");
const evdev = @import("../common/evdev.zig");
const in_bench = @import("../gnome/input_probe.zig").inBench;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const usage = "neo-compute kde-probe [--real-session] [SECONDS]\n";
pub const refused = "kde-probe déplace le pointeur : lance-le par zig build session -- kde, ou ajoute --real-session dans ta propre session Plasma.";

const locator = dbus.ifaces.org_freedesktop_a11y_PointerLocator;
const scripting = dbus.ifaces.org_kde_kwin_Scripting;
/// A41: each physical motion detected within 100 ms.
const detect_budget_ms = 100;
/// The probe's pause shortcut: free in a fresh session.
const probe_shortcut = "Ctrl+Alt+Shift+F12";
/// KEY_LEFTCTRL, KEY_LEFTALT, KEY_LEFTSHIFT, KEY_F12.
const shortcut_keys = [_]u32{ 29, 56, 42, 88 };

const Step = struct { ok: bool, dialog: bool };

const Probe = struct {
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    out: *std.Io.Writer,
    real: bool,
    /// The monitor: windows before and after each step, cursor events.
    mon: *desktop.Desktop,
    hand: ?physical.Hand = null,
    fixture: ?std.process.Child = null,
    fixture_id: u64 = 0,
    steps_failed: u32 = 0,
    /// The subtraction step failed: A41, not A27.
    subtract_failed: bool = false,
    dialogs: u32 = 0,

    fn say(p: *Probe, comptime f: []const u8, args: anytype) void {
        p.out.print("kde-probe: " ++ f ++ "\n", args) catch {};
        p.out.flush() catch {};
    }

    fn ask(p: *Probe, comptime f: []const u8, args: anytype) void {
        p.out.print(">>> " ++ f ++ "\n", args) catch {};
        p.out.flush() catch {};
    }

    /// The ids of the windows listed now.
    fn ids(p: *Probe, a: Allocator) []const u64 {
        const list = p.mon.windows(a) orelse return &.{};
        const out = a.alloc(u64, list.len) catch return &.{};
        for (list, out) |w, *o| o.* = w.id;
        return out;
    }

    /// Windows of `after` absent from `before` and not the probe's: a
    /// dialog the step raised. Waits 300 ms for it to map.
    fn dialogSince(p: *Probe, a: Allocator, before: []const u64) bool {
        p.io.sleep(.fromMilliseconds(300), .awake) catch {};
        const list = p.mon.windows(a) orelse return false;
        var dialog = false;
        for (list) |w| {
            if (std.mem.indexOfScalar(u64, before, w.id) != null) continue;
            if (w.id == p.fixture_id) continue;
            // A window that asks: a normal window, a dialog or a utility.
            // A notification, a tooltip or an on-screen display of the
            // shell asks nothing (a full Plasma session shows one when
            // an EIS context opens).
            const T = shell.WindowType;
            const asks = switch (w.kind) {
                T.normal, T.dialog, T.modal_dialog, T.utility => true,
                else => false,
            };
            p.say("  new {s} during the step: \"{s}\" ({s}, pid {d}, type {d}, {d}x{d} at {d},{d})", .{ if (asks) "window" else "shell surface, not a dialog", w.title, w.wm_class, w.pid, w.kind, w.frame.w, w.frame.h, w.frame.x, w.frame.y });
            if (asks) dialog = true;
        }
        return dialog;
    }

    fn report(p: *Probe, name: []const u8, s: Step, comptime f: []const u8, args: anytype) void {
        if (!s.ok) p.steps_failed += 1;
        if (!s.ok and std.mem.eql(u8, name, "subtract")) p.subtract_failed = true;
        if (s.dialog) p.dialogs += 1;
        p.out.print("kde-probe: {s} {s}, dialog {s} (" ++ f ++ ")\n", .{ name, if (s.ok) "ok" else "FAILED", if (s.dialog) "YES" else "no" } ++ args) catch {};
        p.out.flush() catch {};
    }

    fn startFixture(p: *Probe, a: Allocator) bool {
        var e = p.map.clone(a) catch return false;
        const log = std.fmt.allocPrint(a, "{s}/nc-kde-probe.log", .{p.map.get("XDG_RUNTIME_DIR") orelse "/tmp"}) catch return false;
        e.put("NC_FIXTURE_LOG", log) catch return false;
        p.fixture = std.process.spawn(p.io, .{ .argv = &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--app-id", "org.neocompute.KdeProbe" }, .environ_map = &e, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
        const until = sock.nowNs() + 20 * std.time.ns_per_s;
        while (sock.nowNs() < until) {
            const list = p.mon.windows(a) orelse &.{};
            for (list) |w| if (std.mem.eql(u8, w.title, "Fixture neo-compute") and w.pid == @as(u32, @intCast(p.fixture.?.id.?))) {
                p.fixture_id = w.id;
                return true;
            };
            p.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return false;
    }

    fn fixtureWindow(p: *Probe, a: Allocator) ?shell.Window {
        const list = p.mon.windows(a) orelse return null;
        for (list) |w| if (w.id == p.fixture_id) return w;
        return null;
    }

    // ------------------------------------------------------------ steps

    fn eisStep(p: *Probe, a: Allocator) void {
        const before = p.ids(a);
        var c = dbus.Connection.session(p.gpa, p.map, 1000) catch |e| return p.report("eis", .{ .ok = false, .dialog = false }, "session bus: {t}", .{e});
        defer c.deinit();
        const t0 = sock.nowNs();
        const got = c.callTyped(a, "org.kde.KWin", "/org/kde/KWin/EIS/RemoteDesktop", dbus.ifaces.org_kde_KWin_EIS_RemoteDesktop.connectToEIS, .{@as(i32, 0x7f)}, struct { dbus.Fd, i32 }, 30_000) catch |e|
            return p.report("eis", .{ .ok = false, .dialog = p.dialogSince(a, before) }, "connectToEIS: {t} {s}", .{ e, c.errorText() });
        var ctx = @import("../wire/ei.zig").Context.init(p.gpa, got[0].fd, &.{ .pointer_absolute, .keyboard }) catch
            return p.report("eis", .{ .ok = false, .dialog = false }, "EI context", .{});
        defer ctx.deinit();
        const ready = if (ctx.waitReady(sock.deadlineIn(3000))) true else |_| false;
        const ms = @as(f64, @floatFromInt(sock.nowNs() - t0)) / std.time.ns_per_ms;
        const devices = ctx.devices.items.len;
        ctx.close();
        _ = c.callTyped(a, "org.kde.KWin", "/org/kde/KWin/EIS/RemoteDesktop", dbus.ifaces.org_kde_KWin_EIS_RemoteDesktop.disconnect, .{got[1]}, struct {}, 1000) catch {};
        p.report("eis", .{ .ok = ready, .dialog = p.dialogSince(a, before) }, "cookie {d}, {d} devices, ready in {d:.1} ms, closed without an event", .{ got[1], devices, ms });
    }

    fn captureStep(p: *Probe, a: Allocator) void {
        const before = p.ids(a);
        const w = p.fixtureWindow(a) orelse return p.report("capture", .{ .ok = false, .dialog = false }, "the probe's window is gone", .{});
        var c = dbus.Connection.session(p.gpa, p.map, 1000) catch |e| return p.report("capture", .{ .ok = false, .dialog = false }, "session bus: {t}", .{e});
        defer c.deinit();
        const uuid = p.mon.uuidOf(w.id) orelse return p.report("capture", .{ .ok = false, .dialog = false }, "no UUID", .{});
        const t0 = sock.nowNs();
        const img = screenshot.window(a, &c, uuid) catch |e| return p.report("capture", .{ .ok = false, .dialog = p.dialogSince(a, before) }, "CaptureWindow: {t} {s}", .{ e, c.errorText() });
        const ms = @as(f64, @floatFromInt(sock.nowNs() - t0)) / std.time.ns_per_ms;
        p.report("capture", .{ .ok = img.width > 0 and img.height > 0, .dialog = p.dialogSince(a, before) }, "CaptureWindow {s}: {d}x{d} scale {d}, frame {d}x{d}, {d:.2} ms", .{ uuid, img.width, img.height, img.scale, w.frame.w, w.frame.h, ms });
    }

    fn scriptStep(p: *Probe, a: Allocator) void {
        const before = p.ids(a);
        // A channel of its own: the probe's monitor is a script too, which
        // this step must not count.
        const d = p.gpa.create(desktop.Desktop) catch return;
        defer p.gpa.destroy(d);
        d.open(p.gpa, p.io, p.map);
        if (d.status != .ready) {
            d.deinit();
            return p.report("script", .{ .ok = false, .dialog = p.dialogSince(a, before) }, "loadScript: {t}", .{d.status});
        }
        const plugin = a.dupe(u8, d.channel.plugin()) catch return;
        const listed = if (d.windows(a)) |l| l.len else 0;
        d.deinit();
        var c = dbus.Connection.session(p.gpa, p.map, 1000) catch return;
        defer c.deinit();
        const loaded = if (c.callTyped(a, kwin.kwin_name, "/Scripting", scripting.isScriptLoaded, .{@as([]const u8, plugin)}, struct { bool }, 1000)) |v| v[0] else |_| true;
        p.report("script", .{ .ok = listed > 0 and !loaded, .dialog = p.dialogSince(a, before) }, "{s} listed {d} windows, then unloaded (isScriptLoaded {})", .{ plugin, listed, loaded });
    }

    fn pointerStep(p: *Probe, a: Allocator) void {
        const before = p.ids(a);
        const at = p.mon.pointerLogical() orelse return p.report("pointer", .{ .ok = false, .dialog = false }, "workspace.cursorPos unreadable", .{});
        while (p.mon.channel.nextEvent()) |_| {}
        const target: [2]f32 = .{ if (at[0] > 400) 200 else 600, 300 };
        if (p.hand) |*h| {
            _ = h.moveTo(target[0], target[1]);
        } else p.ask("Bouge la souris maintenant (10 s).", .{});
        const until = sock.nowNs() + 10 * std.time.ns_per_s;
        var signal: ?kwin.Event = null;
        while (signal == null and sock.nowNs() < until) {
            sock.waitAny(&.{p.mon.channel.eventFd()}, 50);
            while (p.mon.channel.nextEvent()) |e| if (e.kind == .cursor) {
                signal = e;
                break;
            };
        }
        var c = dbus.Connection.session(p.gpa, p.map, 1000) catch return;
        defer c.deinit();
        const Entry = dbus.DictEntry([]const u8, dbus.Variant);
        const q = c.callTyped(a, "org.freedesktop.a11y.Manager", "/org/freedesktop/a11y/Manager", locator.QueryPointer, .{}, struct { []const Entry, f64, f64 }, 1000);
        var qpid: u32 = 0;
        var qx: f64 = -1;
        var qy: f64 = -1;
        const queried = if (q) |v| blk: {
            for (v[0]) |e| if (std.mem.eql(u8, e.key, "pid")) {
                qpid = if (e.value.as(i32)) |n| @intCast(@max(0, n)) else |_| e.value.as(u32) catch 0;
            };
            qx = v[1];
            qy = v[2];
            break :blk true;
        } else |_| false;
        const s = signal orelse return p.report("pointer", .{ .ok = false, .dialog = p.dialogSince(a, before) }, "cursorPos ({d},{d}) read, no cursorPosChanged within 10 s; QueryPointer {s}", .{ at[0], at[1], if (queried) "answered" else "refused" });
        p.report("pointer", .{ .ok = queried, .dialog = p.dialogSince(a, before) }, "cursorPos ({d},{d}), cursorPosChanged to ({d},{d}); QueryPointer {s}: pid {d}, ({d:.0},{d:.0}) relative to the window under the pointer", .{ at[0], at[1], s.x, s.y, if (queried) "answered" else "refused", qpid, qx, qy });
    }

    fn shortcutStep(p: *Probe, a: Allocator) void {
        const before = p.ids(a);
        const d = p.gpa.create(desktop.Desktop) catch return;
        defer p.gpa.destroy(d);
        d.open(p.gpa, p.io, p.map);
        if (d.status != .ready) {
            d.deinit();
            return p.report("shortcut", .{ .ok = false, .dialog = false }, "script: {t}", .{d.status});
        }
        const declared = d.declareShortcut(probe_shortcut) orelse false;
        var heard = false;
        if (p.hand) |*h| {
            heard = pressShortcut(h, &d.channel, p.io);
        } else {
            p.ask("Appuie sur {s} (10 s).", .{probe_shortcut});
            heard = waitShortcut(&d.channel, 10_000);
        }
        // Removed with its script: KGlobalAccel drops the script's action.
        const plugin = a.dupe(u8, d.channel.plugin()) catch return;
        d.deinit();
        var c = dbus.Connection.session(p.gpa, p.map, 1000) catch return;
        defer c.deinit();
        const loaded = if (c.callTyped(a, kwin.kwin_name, "/Scripting", scripting.isScriptLoaded, .{@as([]const u8, plugin)}, struct { bool }, 1000)) |v| v[0] else |_| true;
        p.report("shortcut", .{ .ok = declared and heard and !loaded, .dialog = p.dialogSince(a, before) }, "{s} declared {}, its press heard {}, removed with its script (isScriptLoaded {})", .{ probe_shortcut, declared, heard, loaded });
    }

    /// A41: 200 injections through EIS into the probe's window, and the
    /// physical motions, for `seconds`.
    fn subtractStep(p: *Probe, a: Allocator, seconds: u32) void {
        const before = p.ids(a);
        const w = p.fixtureWindow(a) orelse return p.report("subtract", .{ .ok = false, .dialog = false }, "the probe's window is gone", .{});
        var inj = physical.Hand.openSession(p.gpa, p.map) orelse return p.report("subtract", .{ .ok = false, .dialog = p.dialogSince(a, before) }, "connectToEIS refused", .{});
        defer inj.close();
        var prng: std.Random.DefaultPrng = .init(@truncate(sock.nowNs()));
        const rnd = prng.random();
        const total_ns = @as(u64, seconds) * std.time.ns_per_s;
        const t_start = sock.nowNs();
        // The schedule: 200 injections evenly, 40 physical motions at
        // random times (the real session's are the user's).
        var inject_at: [200]u64 = undefined;
        for (&inject_at, 0..) |*t, i| t.* = t_start + total_ns * (i + 1) / 201;
        var hand_at: [40]u64 = undefined;
        for (&hand_at) |*t| t.* = t_start + rnd.uintLessThan(u64, total_ns - std.time.ns_per_s) + std.time.ns_per_s / 2;
        std.mem.sort(u64, &hand_at, {}, std.sort.asc(u64));
        const Truth = struct { ns: u64, at: [2]f32, detected_ns: ?u64 = null, evdev_ns: ?u64 = null };
        // US-130: the guest's pointers, where they are readable (kde-vm).
        var scan: evdev.Scan = .{};
        if (!p.real) evdev.scan(&scan, "/dev/input", "/run/udev/data", .{ 1280, 800 });
        defer scan.close();
        const use_evdev = scan.len > 0;
        var evs: std.ArrayList(evdev.Event) = .empty;
        for (scan.slice()) |*d| _ = evdev.drain(d, &evs, a) catch {};
        evs.clearRetainingCapacity();
        var evdev_unexplained: u32 = 0;
        var hand_moves: std.ArrayList(Truth) = .empty;
        var injections: std.ArrayList(Truth) = .empty;
        var sub: subtract.Subtract = .{};
        var false_physical: u32 = 0;
        var physical_events: u32 = 0;
        var gestures: u32 = 0;
        var last_physical_ns: u64 = 0;
        var cursor: [2]f32 = .{ 0, 0 };
        var ii: usize = 0;
        var hi: usize = 0;
        if (p.hand == null) p.ask("Pendant {d} s, fais au moins 30 mouvements de souris de plus de 8 px, dans la fenêtre ou ailleurs.", .{seconds});
        while (p.mon.channel.nextEvent()) |_| {}
        const client = w.buffer;
        while (true) {
            const now = sock.nowNs();
            if (now - t_start > total_ns + 500 * std.time.ns_per_ms) break;
            if (ii < inject_at.len and now >= inject_at[ii]) {
                const at: [2]f32 = .{
                    @floatFromInt(client.x + 20 + rnd.intRangeAtMost(i32, 0, client.w - 40)),
                    @floatFromInt(client.y + 20 + rnd.intRangeAtMost(i32, 0, client.h - 40)),
                };
                sub.injected(at, sock.nowNs());
                if (inj.moveTo(at[0], at[1])) injections.append(a, .{ .ns = sock.nowNs(), .at = at }) catch {};
                ii += 1;
            }
            if (p.hand) |*h| if (hi < hand_at.len and now >= hand_at[hi]) {
                // A motion of 20 to 120 px from where the cursor is, inside
                // the screen away from its edges.
                const ang = rnd.float(f32) * 2 * std.math.pi;
                const len = 20 + rnd.float(f32) * 100;
                const at: [2]f32 = .{
                    std.math.clamp(@round(cursor[0] + len * @cos(ang)), 60, 1220),
                    std.math.clamp(@round(cursor[1] + len * @sin(ang)), 60, 740),
                };
                hand_moves.append(a, .{ .ns = sock.nowNs(), .at = at }) catch {};
                _ = h.moveTo(at[0], at[1]);
                hi += 1;
            };
            var fds: [17]i32 = undefined;
            fds[0] = p.mon.channel.eventFd();
            for (scan.slice(), 1..) |d, k| fds[k] = d.fd;
            sock.waitAny(fds[0 .. 1 + scan.len], 2);
            if (use_evdev) {
                evs.clearRetainingCapacity();
                for (scan.slice()) |*d| _ = evdev.drain(d, &evs, a) catch {};
                const read_ns = sock.nowNs();
                for (evs.items) |e| {
                    if (e.kind != .motion) continue;
                    // The latest hand motion sent before it was read.
                    var found = false;
                    var k = hand_moves.items.len;
                    while (k > 0) {
                        k -= 1;
                        const m = &hand_moves.items[k];
                        if (m.ns > read_ns or read_ns - m.ns > 500 * std.time.ns_per_ms) break;
                        found = true;
                        if (m.evdev_ns == null) m.evdev_ns = read_ns;
                        break;
                    }
                    if (!found) evdev_unexplained += 1;
                }
            }
            while (p.mon.channel.nextEvent()) |e| {
                if (e.kind != .cursor) continue;
                const at: [2]f32 = .{ @floatFromInt(e.x), @floatFromInt(e.y) };
                cursor = at;
                const phys = sub.physical(at, e.ns);
                // Who moved it: the report of the nearest motion sent.
                const by_hand = latestNear(hand_moves.items, at, e.ns);
                const by_server = latestNear(injections.items, at, e.ns);
                if (phys) {
                    physical_events += 1;
                    if (e.ns - last_physical_ns > 150 * std.time.ns_per_ms) gestures += 1;
                    last_physical_ns = e.ns;
                    if (by_hand) |i| {
                        if (hand_moves.items[i].detected_ns == null) hand_moves.items[i].detected_ns = e.ns;
                    } else if (by_server != null) false_physical += 1;
                } else if (by_hand) |i| {
                    // A hand motion onto a point the server had just used:
                    // nothing tells them apart, and nothing needs to.
                    _ = i;
                }
            }
        }
        // The verdict.
        const dialog = p.dialogSince(a, before);
        if (p.hand != null) {
            var detected: u32 = 0;
            var late: u32 = 0;
            var lat: std.ArrayList(u64) = .empty;
            for (hand_moves.items) |m| if (m.detected_ns) |d| {
                detected += 1;
                const ms = (d - m.ns) / std.time.ns_per_ms;
                if (ms >= detect_budget_ms) late += 1;
                lat.append(a, d - m.ns) catch {};
            };
            std.mem.sort(u64, lat.items, {}, std.sort.asc(u64));
            const p50 = if (lat.items.len > 0) @as(f64, @floatFromInt(lat.items[lat.items.len / 2])) / std.time.ns_per_ms else 0;
            const max = if (lat.items.len > 0) @as(f64, @floatFromInt(lat.items[lat.items.len - 1])) / std.time.ns_per_ms else 0;
            // Each motion missed: the injection nearest in time, and how far
            // its point lies from the motion's.
            for (hand_moves.items) |m| if (m.detected_ns == null) {
                var best: ?Truth = null;
                for (injections.items) |j| {
                    const d = if (j.ns > m.ns) j.ns - m.ns else m.ns - j.ns;
                    const bd = if (best) |b| (if (b.ns > m.ns) b.ns - m.ns else m.ns - b.ns) else std.math.maxInt(u64);
                    if (d < bd) best = j;
                }
                if (best) |b| {
                    const dt = @as(f64, @floatFromInt(@as(i64, @intCast(b.ns)) - @as(i64, @intCast(m.ns)))) / std.time.ns_per_ms;
                    p.say("subtract: motion to ({d:.0},{d:.0}) missed; nearest injection {d:.2} ms {s} it, at ({d:.0},{d:.0}), {d:.1} px away", .{ m.at[0], m.at[1], @abs(dt), if (dt >= 0) "after" else "before", b.at[0], b.at[1], subtract.nearest(&[_]Truth{}, b.at, m.at, 0).? });
                }
            };
            const ok = injections.items.len == inject_at.len and hand_moves.items.len >= 30 and detected == hand_moves.items.len and late == 0 and false_physical == 0;
            if (use_evdev) {
                var ev_detected: u32 = 0;
                var ev_late: u32 = 0;
                var ev_lat: std.ArrayList(u64) = .empty;
                for (hand_moves.items) |m| if (m.evdev_ns) |d| {
                    ev_detected += 1;
                    if (d - m.ns >= detect_budget_ms * std.time.ns_per_ms) ev_late += 1;
                    ev_lat.append(a, d - m.ns) catch {};
                };
                std.mem.sort(u64, ev_lat.items, {}, std.sort.asc(u64));
                const ev_p50 = if (ev_lat.items.len > 0) @as(f64, @floatFromInt(ev_lat.items[ev_lat.items.len / 2])) / std.time.ns_per_ms else 0;
                const ev_max = if (ev_lat.items.len > 0) @as(f64, @floatFromInt(ev_lat.items[ev_lat.items.len - 1])) / std.time.ns_per_ms else 0;
                const ev_ok = injections.items.len == inject_at.len and hand_moves.items.len >= 30 and ev_detected == hand_moves.items.len and ev_late == 0 and evdev_unexplained == 0;
                p.report("evdev", .{ .ok = ev_ok, .dialog = dialog }, "{d} injections through EIS, {d} gestures of QEMU's tablet: {d} read from evdev (p50 {d:.2} ms, max {d:.2} ms, {d} at {d} ms or more), {d} evdev events without a gesture (A42)", .{ injections.items.len, hand_moves.items.len, ev_detected, ev_p50, ev_max, ev_late, detect_budget_ms, evdev_unexplained });
                // The subtraction is a measure only under evdev (US-130).
                p.say("subtract (measure, US-130): {d} injections, {d} physical motions: {d} detected (p50 {d:.2} ms, max {d:.2} ms, {d} at {d} ms or more), {d} injections taken as physical; A41 {s}", .{ injections.items.len, hand_moves.items.len, detected, p50, max, late, detect_budget_ms, false_physical, if (ok) "held" else "fails: see the misses above" });
                p.subtract_failed = !ok;
                return;
            }
            p.report("subtract", .{ .ok = ok, .dialog = dialog }, "{d} injections, {d} physical motions from the host's EIS: {d} detected (p50 {d:.2} ms, max {d:.2} ms, {d} at {d} ms or more), {d} injections taken as physical", .{ injections.items.len, hand_moves.items.len, detected, p50, max, late, detect_budget_ms, false_physical });
        } else {
            const ok = injections.items.len == inject_at.len and gestures >= 30 and false_physical == 0;
            p.report("subtract", .{ .ok = ok, .dialog = dialog }, "{d} injections, {d} physical gestures detected ({d} reports), {d} injections taken as physical; detection delay not measurable on a real session (no time of the hand's motion)", .{ injections.items.len, gestures, physical_events, false_physical });
        }
    }
};

/// The latest motion sent to within 1 px of `at` before `ns`, at most
/// 500 ms before.
fn latestNear(list: anytype, at: [2]f32, ns: u64) ?usize {
    var i = list.len;
    while (i > 0) {
        i -= 1;
        const m = list[i];
        if (m.ns > ns) continue;
        if (ns - m.ns > 500 * std.time.ns_per_ms) return null;
        if (@abs(m.at[0] - at[0]) <= 1 and @abs(m.at[1] - at[1]) <= 1) return i;
    }
    return null;
}

/// The probe's shortcut pressed on the host's keyboard; whether `ch` heard
/// it within a second.
fn pressShortcut(h: *physical.Hand, ch: *kwin.Channel, io: std.Io) bool {
    for (shortcut_keys) |k| {
        _ = h.key(k, true);
        io.sleep(.fromMilliseconds(30), .awake) catch {};
    }
    var i = shortcut_keys.len;
    while (i > 0) {
        i -= 1;
        _ = h.key(shortcut_keys[i], false);
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return waitShortcut(ch, 1000);
}

fn waitShortcut(ch: *kwin.Channel, ms: u32) bool {
    const until = sock.nowNs() + @as(u64, ms) * std.time.ns_per_ms;
    while (sock.nowNs() < until) {
        sock.waitAny(&.{ch.eventFd()}, 20);
        while (ch.nextEvent()) |e| if (e.kind == .shortcut) return true;
    }
    return false;
}

pub fn run(gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer, args: []const [:0]const u8) u8 {
    var real = false;
    var seconds: u32 = 60;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--real-session")) {
            real = true;
        } else seconds = std.fmt.parseInt(u32, arg, 10) catch {
            out.writeAll(usage) catch {};
            return 2;
        };
    }
    if (!real and !in_bench(map)) {
        out.print("{s}\n", .{refused}) catch {};
        return 2;
    }
    if (seconds < 10) seconds = 10;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const mon = gpa.create(desktop.Desktop) catch return 1;
    defer gpa.destroy(mon);
    mon.open(gpa, io, map);
    defer mon.deinit();
    var p: Probe = .{ .gpa = gpa, .io = io, .map = map, .out = out, .real = real, .mon = mon };
    if (mon.status != .ready) {
        p.say("the probe's own KWin script did not load ({t}): scripting is refused, A27 infirmed", .{mon.status});
        return 1;
    }
    const vm = physical.inVm();
    p.say("session {s}, KWin {s}, {s}", .{ map.get("XDG_SESSION_DESKTOP") orelse "?", map.get("NC_SESSION") orelse "real", if (real) "physical motions by the user" else if (vm) "physical motions through QEMU's tablet (evdev in the guest)" else "physical motions through the host KWin's EIS" });
    if (!real) {
        p.hand = physical.Hand.open(gpa, map) orelse {
            p.say("no hand: run it in a kde or kde-vm session of the launcher", .{});
            return 1;
        };
    }
    defer if (p.hand) |*h| h.close();
    if (!p.startFixture(a)) {
        p.say("the probe's fixture window did not show within 20 s", .{});
        return 1;
    }
    defer if (p.fixture) |*f| f.kill(io);

    p.eisStep(a);
    p.captureStep(a);
    p.scriptStep(a);
    p.pointerStep(a);
    p.shortcutStep(a);
    p.subtractStep(a, seconds);

    const a27 = p.steps_failed - @intFromBool(p.subtract_failed and !vm) == 0 and p.dialogs == 0;
    p.say("A27 {s}: EIS, ScreenShot2 and scripting {s}", .{ if (a27) "validated" else "infirmed", if (a27) "without any dialog" else "refused or behind a dialog: see the steps" });
    p.say("A41 {s}: see the subtract {s}", .{ if (p.subtract_failed) "infirmed" else "validated", if (vm) "measure" else "step" });
    return if (p.steps_failed == 0 and p.dialogs == 0) 0 else 1;
}
