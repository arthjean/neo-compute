//! The EP-024 controls of `neo-compute selftest` under GNOME: the real
//! mouse and keyboard through the dispatcher, their release, and the
//! physical kill switch, each effect read in the GTK fixture's log.
//!
//! - `mouse`: 20 `left_click` at screenshot coordinates of a full-screen
//!   canvas, each a single left click within 1 px; the first of a new
//!   session after its priming motion (US-090).
//! - `mouse-bounds`: a coordinate outside every display is refused and
//!   nothing reaches the canvas.
//! - `cursor` and A29: at scales 1, 1.5 and 2, `cursor_position` after each
//!   `mouse_move` within 1 px, and a click on a canvas point within 1 px.
//! - `mouse-buttons`, `drag`, `hover`, `scroll` on the fixture's controls.
//! - `session-closed`: a session Mutter ended under an action answers its
//!   message, the next action opens a new one.
//! - `keyboard`: `a`, `;`, `ctrl+a`, `shift+Tab` with their keysyms and
//!   modifiers, and the first key of 20 new sessions (US-091).
//! - `type`: 200 ASCII characters exactly; a character outside the layout
//!   refused before any key; `us` then `fr` followed.
//! - `release-eof`, `release-sigint`, `release-sigterm`, `release-sigkill`,
//!   `release-cancel`, `release-error`: Shift held by `hold_key`, released
//!   within 50 ms (US-093).
//! - `kill-mouse`, `kill-escape`, `kill-pause`, `indicator`,
//!   `extension-lost`, `locked` (US-094).
//!
//! In a test session the physical gestures are the extension's simulated
//! ones (P12); on Arthur's session (`--real-session`) they come from
//! uinput devices, and the controls that would change his session (the
//! display scale, the lock, the extension) are skipped.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const display = core.display;
const keys = core.keys;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const xkb = @import("../wire/xkb.zig");
const ei = @import("../wire/ei.zig");
const shell = @import("shell.zig");
const channel = @import("channel.zig");
const extension = @import("extension.zig");
const displays = @import("displays.zig");
const killswitch = @import("killswitch.zig");
const gnome_input = @import("input.zig");
const Injector = @import("injector.zig").Injector;
const selftest = @import("../selftest.zig");
const gs = @import("selftest_gnome.zig");
const Linux = @import("../../linux.zig").Linux;
const atspi_selftest = @import("../atspi/selftest_atspi.zig");
const Report = selftest.Report;
const FixtureLog = selftest.FixtureLog;
const num = selftest.num;
const isEvent = selftest.isEvent;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Server = gs.Server;
const call = gs.call;
const ms = gs.ms;

const canvas_title = "Canevas neo-compute";
const fixture_title = "Fixture neo-compute";
const test1 = dbus.ifaces.org_neocompute_Shell1_Test;
const exts = dbus.ifaces.org_gnome_Shell_Extensions;
const saver = dbus.ifaces.org_gnome_ScreenSaver;
const uinput = if (extension.has_test_hooks) @import("uinput.zig") else struct {};

const Proc = struct {
    child: std.process.Child,
    log: FixtureLog,
    running: bool = true,

    fn start(a: Allocator, io: std.Io, map: *const Environ.Map, name: []const u8, argv: []const []const u8) ?Proc {
        var e = map.clone(a) catch return null;
        const path = std.fmt.allocPrint(a, "{s}/nc-selftest-input-{s}.log", .{ map.get("XDG_RUNTIME_DIR").?, name }) catch return null;
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        e.put("NC_FIXTURE_LOG", path) catch return null;
        const child = std.process.spawn(io, .{ .argv = argv, .environ_map = &e, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return null;
        return .{ .child = child, .log = .{ .path = path } };
    }

    fn stop(p: *Proc, io: std.Io) void {
        if (!p.running) return;
        p.running = false;
        p.child.kill(io);
    }

    /// Skips what the log holds so far.
    fn drain(p: *Proc, a: Allocator, io: std.Io) void {
        const Any = struct {
            fn is(_: void, _: std.json.ObjectMap) bool {
                return false;
            }
        };
        _ = p.log.wait(a, io, 1, {}, Any.is);
    }
};

fn argsOf(a: Allocator, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(a, f, args) catch "{}";
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn hasMod(o: std.json.ObjectMap, name: []const u8) bool {
    const v = o.get("modifiers") orelse return false;
    if (v != .array) return false;
    for (v.array.items) |m| if (m == .string and std.mem.eql(u8, m.string, name)) return true;
    return false;
}

/// Everything the controls share.
const T = struct {
    policy_file: []const u8,
    r: *Report,
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    a: Allocator,
    backend: *Linux,
    server: *Server,
    bus: *dbus.Connection,
    peer: shell.Peer,
    real: bool,
    rearm: keys.Combo,
    /// The physical gestures of Arthur's session (`--real-session`).
    mouse_dev: if (extension.has_test_hooks) ?uinput.Device else void = if (extension.has_test_hooks) null else {},
    key_dev: if (extension.has_test_hooks) ?uinput.Device else void = if (extension.has_test_hooks) null else {},

    fn tool(t: *T, name: []const u8, args: []const u8) gs.Answer {
        return call(t.server, t.a, name, args);
    }

    fn window(t: *T, title: []const u8) ?shell.Window {
        const list = t.backend.gnome.?.windows(t.a) orelse return null;
        for (list) |w| if (std.mem.eql(u8, w.title, title)) return w;
        return null;
    }

    /// The screenshot pixel of stage point (x, y), on display 0.
    fn shot(t: *T, x: f64, y: f64) [2]i32 {
        t.backend.clearGap();
        const l = t.backend.gnome.?.currentLayout().?;
        const p = l.toPhysical(x, y);
        const dl = t.backend.displays();
        const m = display.Mapping.of(0, dl[0].rect, t.server.session.long_side);
        return m.toScreenshot(p[0], p[1]);
    }

    /// A physical pointer motion of (dx, dy) logical pixels.
    fn physicalMotion(t: *T, dx: i32, dy: i32) ?[]const u8 {
        if (t.real) {
            if (comptime !extension.has_test_hooks) return "no test hooks";
            const d = &(t.mouse_dev orelse return "no uinput mouse");
            d.move(dx, dy) catch return "uinput motion failed";
            return null;
        }
        _ = t.bus.callTyped(t.a, t.peer.dest, shell.object_path, test1.SimulateMotion, .{ dx, dy }, struct {}, 1000) catch
            return argsOf(t.a, "SimulateMotion: {s} {s}", .{ t.bus.errorName(), t.bus.errorText() });
        return null;
    }

    /// A physical key: Escape.
    fn physicalKey(t: *T) ?[]const u8 {
        if (t.real) {
            if (comptime !extension.has_test_hooks) return "no test hooks";
            const d = &(t.key_dev orelse return "no uinput keyboard");
            d.key(1, true) catch return "uinput key failed"; // KEY_ESC
            d.key(1, false) catch return "uinput key failed";
            return null;
        }
        _ = t.bus.callTyped(t.a, t.peer.dest, shell.object_path, test1.SimulatePhysical, .{@as([]const u8, "key")}, struct {}, 1000) catch
            return argsOf(t.a, "SimulatePhysical: {s} {s}", .{ t.bus.errorName(), t.bus.errorText() });
        return null;
    }

    /// The re-arm shortcut pressed on a physical keyboard; `injected`
    /// presses it through an EI context of its own instead.
    fn pressRearm(t: *T, injected: bool) ?[]const u8 {
        if (t.real and !injected) {
            if (comptime !extension.has_test_hooks) return "no test hooks";
            const d = &(t.key_dev orelse return "no uinput keyboard");
            // KEY_LEFTCTRL, KEY_LEFTALT, KEY_LEFTSHIFT, KEY_N, 30 ms apart
            // as a hand presses them. Mutter signals the switch to this
            // keyboard from an idle, after the event's own handlers: a
            // chord written at once is re-armed by its N before the
            // switch of its Ctrl is signalled, which then trips the next
            // action (measured on Arthur's session, 0014).
            const codes = [_]u32{ 29, 56, 42, 49 };
            for (codes) |k| {
                d.key(k, true) catch return "uinput key failed";
                t.io.sleep(.fromMilliseconds(30), .awake) catch {};
            }
            var i: usize = codes.len;
            while (i > 0) {
                i -= 1;
                d.key(codes[i], false) catch return "uinput key failed";
            }
            return null;
        }
        if (!injected) _ = t.bus.callTyped(t.a, t.peer.dest, shell.object_path, test1.SimulateRearm, .{}, struct {}, 1000) catch
            return argsOf(t.a, "SimulateRearm: {s} {s}", .{ t.bus.errorName(), t.bus.errorText() });
        return injectCombo(t, t.rearm);
    }

    fn rearmStats(t: *T) [2]u32 {
        const v = t.bus.callTyped(t.a, t.peer.dest, shell.object_path, test1.RearmStats, .{}, struct { u32, u32 }, 1000) catch return .{ 0, 0 };
        return .{ v[0], v[1] };
    }

    /// Waits for the server to be paused (or not) and gives the time.
    /// Waits for the server to be paused (or not); the time it took since
    /// `since` (the gesture), or since now.
    fn waitPaused(t: *T, want: bool, budget_ms: u32) ?u64 {
        return t.waitPausedSince(want, budget_ms, sock.nowNs());
    }

    fn waitPausedSince(t: *T, want: bool, budget_ms: u32, t0: u64) ?u64 {
        while (sock.nowNs() - t0 < @as(u64, budget_ms) * std.time.ns_per_ms) {
            if (t.server.control.isPaused() == want) return sock.nowNs() - t0;
            t.io.sleep(.fromMicroseconds(200), .awake) catch {};
        }
        return null;
    }

    /// Lifts a pause the way a user does: the physical shortcut.
    fn rearmNow(t: *T) ?[]const u8 {
        if (!t.server.control.isPaused()) return null;
        if (t.pressRearm(false)) |why| return why;
        if (t.waitPaused(false, 1000) == null) {
            const st = t.rearmStats();
            return argsOf(t.a, "the physical re-arm shortcut did not lift the pause within 1 s (grab activations: physical {d}, ignored {d})", .{ st[0], st[1] });
        }
        return null;
    }
};

/// Presses and releases `combo` through an EI context of the selftest's
/// own: input the extension classifies injected.
fn injectCombo(t: *T, combo: keys.Combo) ?[]const u8 {
    var why: []const u8 = "";
    var inj = Injector.open(t.gpa, t.bus, &why) orelse return argsOf(t.a, "EI: {s}", .{why});
    defer inj.close();
    var lib = xkb.Lib.load(xkb.library_name) orelse return "no libxkbcommon";
    defer _ = std.c.dlclose(lib.handle);
    const km_text = inj.ctx.keymap() orelse return "no keymap";
    const buf = t.a.alloc(u8, km_text.text.len + 1) catch return "oom";
    const km = xkb.Keymap.fromString(&lib, km_text.text, buf) orelse return "keymap";
    defer km.deinit();
    const s = gnome_input.resolve(km, combo, km_text.group) catch return "the shortcut has no key on this layout";
    // The first key of a new session is lost (audit 4.1).
    inj.tap(gnome_input.quiet_key) catch {};
    t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    for (s.mods[0..s.mods_len]) |m| inj.key(m, true) catch return "EI key";
    inj.key(s.key, true) catch return "EI key";
    inj.key(s.key, false) catch return "EI key";
    var i = s.mods_len;
    while (i > 0) {
        i -= 1;
        inj.key(s.mods[i], false) catch return "EI key";
    }
    t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    return null;
}

/// The controls' names, skipped together by a build without test hooks:
/// their physical gestures are the extension's simulated ones (P12).
const names = [_][]const u8{ "mouse", "mouse-bounds", "cursor", "a29", "mouse-buttons", "drag", "hover", "scroll", "session-closed", "keyboard", "type", "release-eof", "release-sigint", "release-sigterm", "release-sigkill", "release-cancel", "release-error", "kill-mouse", "kill-escape", "kill-pause", "indicator", "input-private", "extension-lost", "type-unicode", "type-toolkits" };

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map, real_session: bool) void {
    if (comptime !extension.has_test_hooks) {
        for (names) |n| r.skip(n, "built with -Dtest-hooks=false: no simulated gesture", .{});
        return;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var bus = dbus.Connection.session(gpa, map, 1000) catch |e| return r.fail("mouse", "session bus: {t}", .{e});
    defer bus.deinit();
    var owner_buf: [64]u8 = undefined;
    var owner_len: usize = 0;
    if (shell.probe(a, &bus, &owner_buf, &owner_len) != .ready) return r.fail("mouse", "extension not ready", .{});
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    // The fixtures are Python processes started from the launcher, whose
    // cgroup is the terminal's: the built-in rules put them in `click`.
    // Arthur grants them `full`, as policy.json would.
    const py = pythonExe(a) orelse return r.fail("mouse", "cannot resolve /usr/bin/python3", .{});
    // Chrome and KWrite take the text of type-toolkits.
    const rules = a.dupe(core.policy.Rule, &.{ .{ .exe = py, .level = .full }, .{ .exe = "python3", .level = .full }, .{ .exe = "chrome", .level = .full }, .{ .exe = "kwrite", .level = .full } }) catch return;
    const pol: core.policy.Policy = .{ .builtin = Linux.policy_rules, .rules = rules };
    const policy_file = std.fmt.allocPrint(a, "{s}/nc-selftest-policy.json", .{map.get("XDG_RUNTIME_DIR").?}) catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = policy_file, .data = std.fmt.allocPrint(a, "{{\"apps\": {{\"{s}\": \"full\", \"python3\": \"full\", \"chrome\": \"full\", \"kwrite\": \"full\"}}}}", .{py}) catch return }) catch return r.fail("mouse", "cannot write {s}", .{policy_file});
    var server: Server = .init(gpa, io, &backend, .{ .policy = &pol });
    defer server.deinit();
    const rearm = backend.defaultRearm();
    server.options.rearm = rearm;
    backend.startIndicator(&server.control, rearm);
    backend.startKillSwitch(&server.control, rearm);
    const ks = backend.kill orelse return r.fail("mouse", "the kill switch did not start", .{});
    if (!ks.waitArmed(3000)) return r.fail("mouse", "the kill switch did not subscribe to the extension within 3 s", .{});
    if (!ks.rearm_ok.load(.acquire)) return r.fail("kill-pause", "GNOME refused to grab the re-arm shortcut", .{});
    var t: T = .{ .policy_file = policy_file, .r = r, .gpa = gpa, .io = io, .map = map, .a = a, .backend = &backend, .server = &server, .bus = &bus, .peer = .{ .c = &bus, .dest = owner_buf[0..owner_len] }, .real = real_session, .rearm = rearm };
    if (comptime extension.has_test_hooks) if (real_session) {
        t.mouse_dev = uinput.Device.create(.pointer, "neo-compute selftest mouse") catch null;
        t.key_dev = uinput.Device.create(.keyboard, "neo-compute selftest keyboard") catch null;
        // libinput adds a new device after a moment.
        io.sleep(.fromMilliseconds(800), .awake) catch {};
    };
    defer if (comptime extension.has_test_hooks) {
        if (t.mouse_dev) |*d| d.destroy();
        if (t.key_dev) |*d| d.destroy();
    };

    canvasControls(&t);
    fixtureControls(&t);
    toolkitControls(&t);
    releaseControls(&t);
    killControls(&t);
    privateControl(&t);
    if (real_session) r.skip("extension-lost", "real session: the extension is yours", .{}) else extensionLost(&t);
}

/// `locked` (US-094), the last control of the GNOME selftest: the test
/// session stays locked after it, since only a password or logind unlocks
/// it, and `SetActive` is denied (FR-61).
pub fn lockedControl(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map, real_session: bool) void {
    if (comptime !extension.has_test_hooks) return r.skip("locked", "built with -Dtest-hooks=false", .{});
    if (real_session) return r.skip("locked", "real session: the lock screen is yours", .{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var bus = dbus.Connection.session(gpa, map, 1000) catch |e| return r.fail("locked", "session bus: {t}", .{e});
    defer bus.deinit();
    var owner_buf: [64]u8 = undefined;
    var owner_len: usize = 0;
    if (shell.probe(a, &bus, &owner_buf, &owner_len) != .ready) return r.fail("locked", "extension not ready", .{});
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    const py = pythonExe(a) orelse "python3";
    const rules = a.dupe(core.policy.Rule, &.{ .{ .exe = py, .level = .full }, .{ .exe = "python3", .level = .full } }) catch return;
    const pol: core.policy.Policy = .{ .builtin = Linux.policy_rules, .rules = rules };
    var server: Server = .init(gpa, io, &backend, .{ .policy = &pol });
    defer server.deinit();
    const rearm = backend.defaultRearm();
    server.options.rearm = rearm;
    backend.startIndicator(&server.control, rearm);
    backend.startKillSwitch(&server.control, rearm);
    const ks = backend.kill orelse return r.fail("locked", "the kill switch did not start", .{});
    if (!ks.waitArmed(3000)) return r.fail("locked", "the kill switch did not subscribe within 3 s", .{});
    var t: T = .{ .policy_file = "", .r = r, .gpa = gpa, .io = io, .map = map, .a = a, .backend = &backend, .server = &server, .bus = &bus, .peer = .{ .c = &bus, .dest = owner_buf[0..owner_len] }, .real = false, .rearm = rearm };
    locked(&t);
}

/// The executable name of /usr/bin/python3 (python3.15), as the policy
/// reads it.
fn pythonExe(a: Allocator) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink("/usr/bin/python3", &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return "python3";
    return a.dupe(u8, std.fs.path.basename(buf[0..n])) catch null;
}

// ---------------------------------------------------------------- canvas

/// The last layout the fixture wrote, waiting up to `ms_` for a first one.
fn layoutOf(p: *Proc, a: Allocator, io: std.Io, ms_: u32) ?std.json.ObjectMap {
    return lastLayout(&p.log, a, io, ms_);
}

fn lastLayout(log: *FixtureLog, a: Allocator, io: std.Io, ms_: u32) ?std.json.ObjectMap {
    const Any = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "layout");
        }
    };
    var last: ?std.json.ObjectMap = null;
    if (log.wait(a, io, ms_, {}, Any.is)) |l| last = l;
    while (log.wait(a, io, 300, {}, Any.is)) |l| last = l;
    return last;
}

const Click = struct {
    button: f64,
    control: []const u8,
    fn is(w: Click, o: std.json.ObjectMap) bool {
        return isEvent(o, "click") and num(o.get("button")) == w.button and (w.control.len == 0 or std.mem.eql(u8, str(o, "control"), w.control));
    }
};

fn canvasControls(t: *T) void {
    const r = t.r;
    var fx = Proc.start(t.a, t.io, t.map, "canvas", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "canvas", "--fullscreen" }) orelse return r.fail("mouse", "the canvas fixture did not start", .{});
    defer fx.stop(t.io);
    _ = layoutOf(&fx, t.a, t.io, 20_000) orelse return r.fail("mouse", "the canvas wrote no layout within 20 s", .{});
    // The window takes the focus a moment after it reached full screen:
    // until then a click may land on what it is replacing. Mutter says
    // when it has it.
    const focus_until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (true) {
        if (t.window(canvas_title)) |w| if (w.focused) break;
        if (sock.nowNs() >= focus_until) return r.fail("mouse", "the full-screen canvas never took the focus", .{});
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    // The focus moves the frame once more: settled when its layout is.
    _ = layoutOf(&fx, t.a, t.io, 300);
    mouseControl(t, &fx);
    boundsControl(t, &fx);
    scaleControls(t, &fx);
}

/// The canvas's stage rectangle: its window's buffer plus its surface
/// rectangle in the last layout.
fn canvasRect(t: *T, fx: *Proc) ?[4]f64 {
    // Read again from the start: the last one may predate the drain.
    var all: FixtureLog = .{ .path = fx.log.path };
    const lay = lastLayout(&all, t.a, t.io, 50) orelse return null;
    const w = t.window(canvas_title) orelse return null;
    const c = (lay.get("controls") orelse return null).object.get("canvas") orelse return null;
    const v = c.array.items;
    return .{ @as(f64, @floatFromInt(w.buffer.x)) + num(v[0]), @as(f64, @floatFromInt(w.buffer.y)) + num(v[1]), num(v[2]), num(v[3]) };
}

fn mouseControl(t: *T, fx: *Proc) void {
    const r = t.r;
    const name = "mouse";
    const cr = canvasRect(t, fx) orelse return r.fail(name, "no canvas rectangle", .{});
    fx.drain(t.a, t.io);
    const opened = if (t.backend.input) |in| in.opened else 0;
    const fresh = t.backend.input == null or !t.backend.input.?.open();
    var worst: f64 = 0;
    for (0..20) |i| {
        // A 5 x 4 grid: points far apart, so no click counts double.
        const cx = cr[2] * (@as(f64, @floatFromInt(i % 5)) + 0.5) / 5;
        const cy = cr[3] * (@as(f64, @floatFromInt(i / 5)) + 0.5) / 4;
        const s = t.shot(cr[0] + cx, cr[1] + cy);
        const got = t.tool("left_click", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ s[0], s[1] }));
        if (got.is_error) return r.fail(name, "click {d}: {s}", .{ i, got.text });
        const ev = fx.log.wait(t.a, t.io, 2000, Click{ .button = 1, .control = "canvas" }, Click.is) orelse {
            fx.log.tail(t.a, t.io, r.log, 4);
            return r.fail(name, "click {d} at screenshot ({d}, {d}): the canvas logged no left click{s}", .{ i, s[0], s[1], if (i == 0 and fresh) " (first click of a new session)" else "" });
        };
        if (num(ev.get("n_press")) != 1) return r.fail(name, "click {d}: n_press {d}, want a single click", .{ i, num(ev.get("n_press")) });
        const err = @max(@abs(num(ev.get("x")) - cx), @abs(num(ev.get("y")) - cy));
        if (err > 1) return r.fail(name, "click {d}: canvas ({d:.1}, {d:.1}), want ({d:.1}, {d:.1}) within 1 px", .{ i, num(ev.get("x")), num(ev.get("y")), cx, cy });
        worst = @max(worst, err);
    }
    const in = t.backend.input orelse return r.fail(name, "no input session", .{});
    r.ok(name, "20 left clicks on the canvas, each single, worst error {d:.2} logical px; {s}", .{ worst, if (fresh and in.opened == opened + 1) "the first one in a new session, after its priming motion" else "in the open session" });
}

fn boundsControl(t: *T, fx: *Proc) void {
    const r = t.r;
    const name = "mouse-bounds";
    fx.drain(t.a, t.io);
    const moves = if (t.backend.input) |in| in.moves.load(.acquire) else 0;
    const got = t.tool("left_click", "{\"coordinate\":[5000,5000]}");
    if (!got.is_error or std.mem.indexOf(u8, got.text, "Coordonnée hors écran") == null) return r.fail(name, "left_click at (5000, 5000): {s}", .{got.text});
    const Any = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "click") or isEvent(o, "pointer");
        }
    };
    if (fx.log.wait(t.a, t.io, 300, {}, Any.is)) |_| return r.fail(name, "the canvas received input after a refused coordinate", .{});
    if (t.backend.input) |in| if (in.moves.load(.acquire) != moves) return r.fail(name, "a motion went out for a refused coordinate", .{});
    r.ok(name, "left_click at (5000, 5000) refused: {s}; nothing sent", .{got.text});
}

/// `cursor` and A29 at scales 1, 1.5 and 2 (scale 1 alone on Arthur's
/// session: the scale is his).
fn scaleControls(t: *T, fx: *Proc) void {
    const r = t.r;
    const scales: []const f64 = if (t.real) &.{1} else &.{ 1, 1.5, 2 };
    defer if (!t.real) displays.applyScale(t.a, t.bus, 1) catch {};
    var cursor_worst: i32 = 0;
    var click_worst: [3]f64 = @splat(0);
    for (scales, 0..) |scale, si| {
        if (!t.real) {
            displays.applyScale(t.a, t.bus, scale) catch |e| return r.fail("cursor", "scale {d}: {t} {s}", .{ scale, e, t.bus.errorText() });
            const deadline = sock.nowNs() + 3 * std.time.ns_per_s;
            while (sock.nowNs() < deadline) {
                t.backend.clearGap();
                if (t.backend.displays().len == 1 and t.backend.displayInfo(0).dpi == @as(u32, @intFromFloat(@round(96 * scale)))) break;
                t.io.sleep(.fromMilliseconds(20), .awake) catch {};
            }
            // The full-screen canvas takes the new size.
            t.io.sleep(.fromMilliseconds(800), .awake) catch {};
        }
        // cursor_position after each mouse_move.
        t.backend.clearGap();
        const dl = t.backend.displays();
        const m = display.Mapping.of(0, dl[0].rect, t.server.session.long_side);
        for (0..10) |i| {
            const sx: i32 = @intCast(@divTrunc(m.width * (2 * i + 1), 20));
            const sy: i32 = @intCast(@divTrunc(m.height * (2 * (i % 5) + 1), 10));
            const mv = t.tool("mouse_move", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ sx, sy }));
            if (mv.is_error) return r.fail("cursor", "scale {d}: mouse_move ({d}, {d}): {s}", .{ scale, sx, sy, mv.text });
            var last: []const u8 = "";
            var err: i32 = 99;
            const until = sock.nowNs() + 200 * std.time.ns_per_ms;
            while (sock.nowNs() < until) {
                const cp = t.tool("cursor_position", "{}");
                last = cp.text;
                var it = std.mem.tokenizeAny(u8, cp.text, "xy= display");
                const gx = std.fmt.parseInt(i32, it.next() orelse "", 10) catch -999;
                const gy = std.fmt.parseInt(i32, it.next() orelse "", 10) catch -999;
                err = @max(@as(i32, @intCast(@abs(gx - sx))), @as(i32, @intCast(@abs(gy - sy))));
                if (err <= 1) break;
                t.io.sleep(.fromMilliseconds(5), .awake) catch {};
            }
            if (err > 1) return r.fail("cursor", "scale {d}: mouse_move ({d}, {d}) then cursor_position {s}", .{ scale, sx, sy, last });
            cursor_worst = @max(cursor_worst, err);
        }
        // A29: a click at the screenshot coordinate of a canvas point.
        const cr = canvasRect(t, fx) orelse return r.fail("a29", "scale {d}: no canvas rectangle", .{scale});
        fx.drain(t.a, t.io);
        for (0..5) |i| {
            const cx = cr[2] * (@as(f64, @floatFromInt(i)) + 0.5) / 5;
            const cy = cr[3] * (@as(f64, @floatFromInt(i % 3)) + 0.5) / 3;
            const s = t.shot(cr[0] + cx, cr[1] + cy);
            const got = t.tool("left_click", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ s[0], s[1] }));
            if (got.is_error) return r.fail("a29", "scale {d}: {s}", .{ scale, got.text });
            const ev = fx.log.wait(t.a, t.io, 2000, Click{ .button = 1, .control = "canvas" }, Click.is) orelse return r.fail("a29", "scale {d}: no click on the canvas", .{scale});
            const e = @max(@abs(num(ev.get("x")) - cx), @abs(num(ev.get("y")) - cy));
            if (e > 1) return r.fail("a29", "scale {d}: click at canvas ({d:.1}, {d:.1}), want ({d:.1}, {d:.1}) within 1 px", .{ scale, num(ev.get("x")), num(ev.get("y")), cx, cy });
            click_worst[si] = @max(click_worst[si], e);
        }
    }
    if (t.real) {
        r.ok("cursor", "scale 1 (yours): cursor_position within {d} px after 10 mouse_move; a click on the canvas within {d:.2} logical px", .{ cursor_worst, click_worst[0] });
        r.ok("a29", "real session at its own scale: a click on the canvas within {d:.2} logical px", .{click_worst[0]});
    } else {
        r.ok("cursor", "cursor_position within {d} px after each of 10 mouse_move at scales 1, 1.5 and 2", .{cursor_worst});
        r.ok("a29", "a click at the screenshot coordinate of a canvas point lands within {d:.2}, {d:.2} and {d:.2} logical px at scales 1, 1.5 and 2: the EI region is in logical coordinates (A29 validated)", .{ click_worst[0], click_worst[1], click_worst[2] });
    }
}

// ---------------------------------------------------------------- fixture

const Fx = struct {
    proc: *Proc,
    win: shell.Window,
    controls: std.json.ObjectMap,

    /// The screenshot point at the centre of control `name`, or at
    /// fractions (fx, fy) of it.
    fn at(f: *const Fx, t: *T, name: []const u8, fx: f64, fy: f64) ?[2]i32 {
        const v = (f.controls.get(name) orelse return null).array.items;
        const x = @as(f64, @floatFromInt(f.win.buffer.x)) + num(v[0]) + num(v[2]) * fx;
        const y = @as(f64, @floatFromInt(f.win.buffer.y)) + num(v[1]) + num(v[3]) * fy;
        return t.shot(x, y);
    }

    fn surface(f: *const Fx, name: []const u8) ?[4]f64 {
        const v = (f.controls.get(name) orelse return null).array.items;
        return .{ num(v[0]), num(v[1]), num(v[2]), num(v[3]) };
    }
};

fn fixtureControls(t: *T) void {
    const r = t.r;
    var p = Proc.start(t.a, t.io, t.map, "main", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail("mouse-buttons", "the fixture did not start", .{});
    defer p.stop(t.io);
    const lay = layoutOf(&p, t.a, t.io, 20_000) orelse return r.fail("mouse-buttons", "the fixture wrote no layout within 20 s", .{});
    const w = t.window(fixture_title) orelse return r.fail("mouse-buttons", "no fixture window", .{});
    var f: Fx = .{ .proc = &p, .win = w, .controls = lay.get("controls").?.object };
    buttonsControl(t, &f);
    dragControl(t, &f);
    hoverControl(t, &f);
    scrollControl(t, &f);
    closedControl(t, &f);
    keyboardControl(t, &f);
    typeControl(t, &f);
    unicodeControl(t, &f);
}

fn clickAt(t: *T, tool: []const u8, s: [2]i32) gs.Answer {
    return t.tool(tool, argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ s[0], s[1] }));
}

fn buttonsControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "mouse-buttons";
    const Want = struct { tool: []const u8, button: f64, n: f64, frac: [2]f64 };
    // Each on its own point of the canvas, far from the previous one, so
    // no press counts as part of the click before.
    const wants = [_]Want{
        .{ .tool = "right_click", .button = 3, .n = 1, .frac = .{ 0.1, 0.5 } },
        .{ .tool = "middle_click", .button = 2, .n = 1, .frac = .{ 0.3, 0.5 } },
        .{ .tool = "double_click", .button = 1, .n = 2, .frac = .{ 0.5, 0.5 } },
        .{ .tool = "triple_click", .button = 1, .n = 3, .frac = .{ 0.7, 0.5 } },
    };
    f.proc.drain(t.a, t.io);
    var seen: [wants.len][]const u8 = undefined;
    for (wants, 0..) |w, i| {
        const s = f.at(t, "canvas", w.frac[0], w.frac[1]) orelse return r.fail(name, "no canvas", .{});
        const got = clickAt(t, w.tool, s);
        if (got.is_error) return r.fail(name, "{s}: {s}", .{ w.tool, got.text });
        const C = struct {
            fn is(want: Want, o: std.json.ObjectMap) bool {
                return isEvent(o, "click") and num(o.get("button")) == want.button and num(o.get("n_press")) == want.n;
            }
        };
        _ = f.proc.log.wait(t.a, t.io, 2000, w, C.is) orelse {
            f.proc.log.tail(t.a, t.io, r.log, 6);
            return r.fail(name, "{s}: the fixture logged no press of button {d} counted {d}", .{ w.tool, w.button, w.n });
        };
        seen[i] = argsOf(t.a, "{s} button {d} x{d}", .{ w.tool, w.button, w.n });
        // Past the double-click time before the next one.
        t.io.sleep(.fromMilliseconds(450), .awake) catch {};
    }
    // left_mouse_down then left_mouse_up where the pointer is.
    const s = f.at(t, "canvas", 0.9, 0.5) orelse return;
    _ = t.tool("mouse_move", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ s[0], s[1] }));
    const down = t.tool("left_mouse_down", "{}");
    if (down.is_error) return r.fail(name, "left_mouse_down: {s}", .{down.text});
    _ = f.proc.log.wait(t.a, t.io, 2000, Click{ .button = 1, .control = "" }, Click.is) orelse return r.fail(name, "left_mouse_down: no press", .{});
    if (!t.backend.input.?.holding()) return r.fail(name, "left_mouse_down: the button is not counted held", .{});
    const up = t.tool("left_mouse_up", "{}");
    if (up.is_error) return r.fail(name, "left_mouse_up: {s}", .{up.text});
    const Rel = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "release") and num(o.get("button")) == 1;
        }
    };
    _ = f.proc.log.wait(t.a, t.io, 2000, {}, Rel.is) orelse return r.fail(name, "left_mouse_up: no release", .{});
    r.ok(name, "{s}; {s}; {s}; {s}; left_mouse_down then left_mouse_up pressed and released button 1", .{ seen[0], seen[1], seen[2], seen[3] });
}

fn dragControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "drag";
    const from = f.at(t, "drag-source", 0.5, 0.5) orelse return r.fail(name, "no drag source", .{});
    const to = f.at(t, "drop-target", 0.5, 0.5) orelse return r.fail(name, "no drop target", .{});
    const D = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "drop") and std.mem.eql(u8, str(o, "value"), "nc-drag");
        }
    };
    // Ten drags, every one dropped: a single one hid a release that came
    // before Mutter's drag reached the target in half the runs.
    const runs = 10;
    for (0..runs) |i| {
        f.proc.drain(t.a, t.io);
        const got = t.tool("left_click_drag", argsOf(t.a, "{{\"start_coordinate\":[{d},{d}],\"coordinate\":[{d},{d}]}}", .{ from[0], from[1], to[0], to[1] }));
        if (got.is_error) return r.fail(name, "left_click_drag {d}: {s}", .{ i + 1, got.text });
        _ = f.proc.log.wait(t.a, t.io, 3000, {}, D.is) orelse {
            f.proc.log.tail(t.a, t.io, r.log, 6);
            return r.fail(name, "drag {d} of {d}: the drop target logged no drop", .{ i + 1, runs });
        };
    }
    r.ok(name, "{d} left_click_drag from the GTK drag source to its drop target, 8 intermediate motions and a dwell of {d} ms before the release: {d} drops of \"nc-drag\" logged", .{ runs, Linux.drag_dwell_ns / std.time.ns_per_ms, runs });
}

fn hoverControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "hover";
    const in_ = f.at(t, "hover", 0.5, 0.5) orelse return r.fail(name, "no hover zone", .{});
    const out = f.at(t, "hover", 0.5, -1.5) orelse return;
    f.proc.drain(t.a, t.io);
    const E = struct {
        ev: []const u8,
        fn is(w: @This(), o: std.json.ObjectMap) bool {
            return isEvent(o, w.ev) and std.mem.eql(u8, str(o, "control"), "hover");
        }
    };
    const a1 = t.tool("mouse_move", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ in_[0], in_[1] }));
    if (a1.is_error) return r.fail(name, "mouse_move: {s}", .{a1.text});
    _ = f.proc.log.wait(t.a, t.io, 2000, E{ .ev = "enter" }, E.is) orelse return r.fail(name, "no enter", .{});
    const a2 = t.tool("mouse_move", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ out[0], out[1] }));
    if (a2.is_error) return r.fail(name, "mouse_move: {s}", .{a2.text});
    _ = f.proc.log.wait(t.a, t.io, 2000, E{ .ev = "leave" }, E.is) orelse return r.fail(name, "no leave", .{});
    r.ok(name, "the hover zone logged an entry, then a departure", .{});
}

fn scrollControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "scroll";
    const s = f.at(t, "canvas", 0.5, 0.5) orelse return r.fail(name, "no canvas", .{});
    const sums = [2]struct { dir: []const u8, n: u32 }{ .{ .dir = "down", .n = 3 }, .{ .dir = "right", .n = 2 } };
    var got: [2]f64 = .{ 0, 0 };
    for (sums, 0..) |w, i| {
        f.proc.drain(t.a, t.io);
        const ans = t.tool("scroll", argsOf(t.a, "{{\"coordinate\":[{d},{d}],\"scroll_direction\":\"{s}\",\"scroll_amount\":{d}}}", .{ s[0], s[1], w.dir, w.n }));
        if (ans.is_error) return r.fail(name, "scroll {s}: {s}", .{ w.dir, ans.text });
        const W = struct {
            fn is(_: void, o: std.json.ObjectMap) bool {
                return isEvent(o, "wheel");
            }
        };
        var sum: f64 = 0;
        while (f.proc.log.wait(t.a, t.io, 300, {}, W.is)) |o| sum += if (i == 0) num(o.get("dy")) else num(o.get("dx"));
        got[i] = sum;
        if (@abs(sum - @as(f64, @floatFromInt(w.n))) > 0.01) return r.fail(name, "scroll {s} {d}: the fixture read {d:.2} notches", .{ w.dir, w.n, sum });
    }
    r.ok(name, "3 notches down read as dy {d:.0}, then 2 to the right as dx {d:.0}", .{ got[0], got[1] });
}

fn closedControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "session-closed";
    const s = f.at(t, "canvas", 0.2, 0.2) orelse return r.fail(name, "no canvas", .{});
    f.proc.drain(t.a, t.io);
    // Mutter ends the session during hold_key: the action fails to its
    // end with the message, nothing reopens under it.
    var run: Running = .{ .t = t, .tool = "hold_key", .args = "{\"text\":\"shift\",\"duration\":1}" };
    run.start();
    _ = f.proc.log.wait(t.a, t.io, 2000, ShiftEv{ .pressed = true }, ShiftEv.is) orelse {
        run.join();
        return r.fail(name, "hold_key never pressed Shift: {s}", .{run.answer.text});
    };
    const in = t.backend.input.?;
    const before = in.opened;
    in.stopBehind();
    run.join();
    if (!run.answer.is_error or !std.mem.eql(u8, run.answer.text, gnome_input.closed_text)) return r.fail(name, "hold_key across a session Mutter closed: {s}", .{run.answer.text});
    _ = f.proc.log.wait(t.a, t.io, 1000, ShiftEv{ .pressed = false }, ShiftEv.is) orelse return r.fail(name, "Shift stayed held after Mutter closed the session", .{});
    if (in.opened != before) return r.fail(name, "a session was opened under the action", .{});
    f.proc.drain(t.a, t.io);
    const next = clickAt(t, "left_click", s);
    if (next.is_error) return r.fail(name, "the next action: {s}", .{next.text});
    _ = f.proc.log.wait(t.a, t.io, 2000, Click{ .button = 1, .control = "" }, Click.is) orelse return r.fail(name, "the next action's click did not arrive", .{});
    if (in.opened != before + 1) return r.fail(name, "{d} sessions opened for the next action, want 1", .{in.opened - before});
    r.ok(name, "Mutter closed the session during hold_key: Shift released, the tool answered \"{s}\"; the next left_click opened one new session and its click arrived", .{run.answer.text});
}

const KeyEv = struct {
    name: []const u8,
    alt: []const u8 = "",
    mods: []const []const u8 = &.{},
    fn is(w: KeyEv, o: std.json.ObjectMap) bool {
        const p = o.get("pressed") orelse return false;
        if (!isEvent(o, "key") or p != .bool or !p.bool) return false;
        const n = str(o, "name");
        if (!std.mem.eql(u8, n, w.name) and !(w.alt.len > 0 and std.mem.eql(u8, n, w.alt))) return false;
        for (w.mods) |m| if (!hasMod(o, m)) return false;
        return true;
    }
};

fn focusFixture(t: *T, f: *Fx) ?[]const u8 {
    const h = gs.handleOf(t.backend, t.a, t.io, fixture_title) orelse return "no fixture handle";
    const got = t.tool("window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{h}));
    if (got.is_error) return got.text;
    _ = f;
    return null;
}

fn keyboardControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "keyboard";
    if (focusFixture(t, f)) |why| return r.fail(name, "window_focus: {s}", .{why});
    // Into the canvas: no text field takes the keys.
    const s = f.at(t, "canvas", 0.5, 0.5) orelse return r.fail(name, "no canvas", .{});
    _ = clickAt(t, "left_click", s);
    const cases = [_]struct { text: []const u8, want: KeyEv }{
        .{ .text = "a", .want = .{ .name = "a" } },
        .{ .text = ";", .want = .{ .name = "semicolon" } },
        .{ .text = "ctrl+a", .want = .{ .name = "a", .mods = &.{"control"} } },
        .{ .text = "shift+Tab", .want = .{ .name = "ISO_Left_Tab", .alt = "Tab", .mods = &.{"shift"} } },
    };
    f.proc.drain(t.a, t.io);
    for (cases) |c| {
        const got = t.tool("key", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{c.text}));
        if (got.is_error) return r.fail(name, "key {s}: {s}", .{ c.text, got.text });
        _ = f.proc.log.wait(t.a, t.io, 2000, c.want, KeyEv.is) orelse {
            f.proc.log.tail(t.a, t.io, r.log, 6);
            return r.fail(name, "key {s}: the fixture logged no {s}", .{ c.text, c.want.name });
        };
    }
    // The first key of 20 new sessions: each primed before it (audit 4.1).
    const in = t.backend.input.?;
    const before = in.opened;
    for (0..20) |i| {
        in.endSession();
        const got = t.tool("key", "{\"text\":\"b\"}");
        if (got.is_error) return r.fail(name, "session {d}: key b: {s}", .{ i, got.text });
        _ = f.proc.log.wait(t.a, t.io, 2000, KeyEv{ .name = "b" }, KeyEv.is) orelse return r.fail(name, "session {d}: its first key never arrived", .{i});
    }
    if (in.opened != before + 20) return r.fail(name, "{d} sessions opened, want 20", .{in.opened - before});
    r.ok(name, "a, ; (semicolon), ctrl+a (a with control), shift+Tab (ISO_Left_Tab with shift) logged with their keysyms and modifiers; the first key of 20 new sessions, each primed, all 20 received", .{});
}

/// 200 printable ASCII characters, none that JSON escapes.
const ascii200 = "The quick brown fox jumps over the lazy dog; 0123456789! Pack my box with five dozen liquor jugs? (Sphinx of black quartz, judge my vow) #$%&*+-=/<>@[]^_{|}~ 'quotes' and `grave` keys typed: done!!!!!";

comptime {
    if (ascii200.len != 200) @compileError(std.fmt.comptimePrint("ascii200 has {d} characters", .{ascii200.len}));
}

fn typeControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "type";
    if (focusFixture(t, f)) |why| return r.fail(name, "window_focus: {s}", .{why});
    const s = f.at(t, "textview", 0.5, 0.5) orelse return r.fail(name, "no text view", .{});
    const click = clickAt(t, "left_click", s);
    if (click.is_error) return r.fail(name, "left_click on the text view: {s}", .{click.text});
    t.io.sleep(.fromMilliseconds(100), .awake) catch {};
    const want2 = ascii200;
    f.proc.drain(t.a, t.io);
    const got = t.tool("type", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{ascii200}));
    if (got.is_error) return r.fail(name, "type: {s}", .{got.text});
    const typed = insertedText(t, f, want2.len, 3000);
    if (!std.mem.eql(u8, typed, want2)) return r.fail(name, "the text view holds \"{s}\", want \"{s}\"", .{ typed, want2 });
    // The user switches the layout to fr: what is typed next follows it.
    // On us, "é" goes through the input method (type-unicode); on fr it is
    // a key: the "@" after it, AltGr+0 there, proves the keys' route.
    if (t.real) {
        r.ok(name, "200 ASCII characters typed exactly through the layout's keys; layout switch skipped on your session", .{});
        return;
    }
    if (setLayout(t, "fr")) |why| return r.fail(name, "{s}", .{why});
    defer _ = setLayout(t, "us");
    const deadline = sock.nowNs() + 5 * std.time.ns_per_s;
    var fr_ok = false;
    while (sock.nowNs() < deadline) {
        f.proc.drain(t.a, t.io);
        const ans = t.tool("type", "{\"text\":\"é@\"}");
        // Only the keys' route makes the fixture log the key eacute: until
        // the switch reaches the EI keyboard, the input method types "é".
        if (!ans.is_error and f.proc.log.wait(t.a, t.io, 500, KeyEv{ .name = "eacute" }, KeyEv.is) != null) {
            fr_ok = std.mem.eql(u8, insertedText(t, f, "é@".len, 2000), "é@");
            break;
        }
        t.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    if (!fr_ok) return r.fail(name, "after the switch to fr, \"é@\" did not reach the text view", .{});
    if (setLayout(t, "us")) |why| return r.fail(name, "{s}", .{why});
    r.ok(name, "200 ASCII characters typed exactly through the layout's keys; after the user's switch to fr, \"é@\" typed through its keys", .{});
}

/// The text the text view inserted, up to `len` bytes.
fn insertedText(t: *T, f: *Fx, len: usize, budget_ms: u32) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    const I = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "text") and std.mem.eql(u8, str(o, "control"), "textview");
        }
    };
    const until = sock.nowNs() + @as(u64, budget_ms) * std.time.ns_per_ms;
    while (out.items.len < len and sock.nowNs() < until) {
        const o = f.proc.log.wait(t.a, t.io, 200, {}, I.is) orelse continue;
        out.appendSlice(t.a, str(o, "inserted")) catch break;
    }
    return out.items;
}

// ---------------------------------------------------------------- text outside the layout (US-092)

/// The text of A26, outside the us layout but for its spaces.
const unicode_text = "é ü 😀 中文";

/// `s` written `n` times, at compile time.
fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

/// The id of the first `role` element named `name` in window `h`.
fn idOf(t: *T, h: u64, role: []const u8, name: []const u8) ?[]const u8 {
    const got = t.tool("ui_find", argsOf(t.a, "{{\"query\":\"role:{s} \\\"{s}\\\"\",\"window\":\"0x{x}\"}}", .{ role, name, h }));
    if (got.is_error) return null;
    var lines = std.mem.splitScalar(u8, got.text, '\n');
    while (lines.next()) |l| {
        const line = std.mem.trimStart(u8, l, " ");
        var it = std.mem.splitScalar(u8, line, ' ');
        const id = it.next() orelse continue;
        const r = it.next() orelse continue;
        if (id.len > 1 and id[0] == 'e' and std.mem.eql(u8, r, role)) return id;
    }
    return null;
}

/// The value AT-SPI gives element `id` (`[=...]` of its line).
fn valueOf(t: *T, h: u64, id: []const u8) []const u8 {
    const got = t.tool("ui_find", argsOf(t.a, "{{\"query\":\"id:{s}\",\"window\":\"0x{x}\"}}", .{ id, h }));
    const start = std.mem.indexOf(u8, got.text, "[=") orelse return "";
    const end = std.mem.indexOfPos(u8, got.text, start, "] ") orelse std.mem.lastIndexOfScalar(u8, got.text, ']') orelse return "";
    return got.text[start + 2 .. end];
}

/// Focuses element `id` of window `h`, by a click when it has no Focus.
fn focusElement(t: *T, h: u64, id: []const u8) ?[]const u8 {
    const w = t.tool("window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{h}));
    if (w.is_error) return w.text;
    const got = t.tool("ui_act", argsOf(t.a, "{{\"id\":\"{s}\",\"action\":\"focus\",\"fallback\":\"click\"}}", .{id}));
    if (got.is_error) return got.text;
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    return null;
}

/// Types `json_text` (already JSON-escaped) and compares the text view's
/// insertions with `want`.
fn typedInto(t: *T, f: *Fx, json_text: []const u8, want: []const u8) ?[]const u8 {
    f.proc.drain(t.a, t.io);
    const got = t.tool("type", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{json_text}));
    if (got.is_error) return argsOf(t.a, "type {s}: {s}", .{ json_text, got.text });
    const typed = insertedText(t, f, want.len, 3000);
    if (!std.mem.eql(u8, typed, want)) return argsOf(t.a, "type {s}: the text view inserted \"{s}\", want \"{s}\"", .{ json_text, typed, want });
    return null;
}

/// `type-unicode` (US-092) on the GTK 4 fixture: text outside the layout
/// goes whole through the Shell's input method, in order with its Return
/// and Tab and with the calls around it, is read back through AT-SPI, is
/// refused before anything goes out where no client's field would take
/// it, and stops on the kill switch like the keys.
fn unicodeControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "type-unicode";
    // The text of this control is out of the test session's us layout;
    // on yours "é" may be a key of your own layout.
    if (t.real) return r.skip(name, "real session: the layout is yours, the text controls stay in test sessions", .{});
    const h = gs.handleOf(t.backend, t.a, t.io, fixture_title) orelse return r.fail(name, "no fixture handle", .{});
    const view = idOf(t, h, "edit", "Zone de texte") orelse return r.fail(name, "no text view in the tree", .{});
    if (focusElement(t, h, view)) |why| return r.fail(name, "focus on the text view: {s}", .{why});
    // Empty, so that AT-SPI reads this text alone (a long value is cut).
    for ([_][]const u8{ "ctrl+a", "BackSpace" }) |k| _ = t.tool("key", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{k}));
    for (0..5) |i| {
        if (i > 0) for ([_][]const u8{ "ctrl+a", "BackSpace" }) |k| {
            _ = t.tool("key", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{k}));
        };
        if (typedInto(t, f, unicode_text, unicode_text)) |why| return r.fail(name, "run {d}: {s}", .{ i + 1, why });
        const read = valueOf(t, h, view);
        if (!std.mem.eql(u8, read, unicode_text)) return r.fail(name, "run {d}: AT-SPI reads \"{s}\" in the text view, want \"{s}\"", .{ i + 1, read, unicode_text });
    }
    const unanswered0 = t.backend.keys_unanswered;
    for (0..3) |i| if (typedInto(t, f, "aé b😀\\nc中文\\td", "aé b😀\nc中文\td")) |why| return r.fail(name, "mixed run {d}: {s}", .{ i + 1, why });
    const unanswered = t.backend.keys_unanswered - unanswered0;
    const alternate = comptime repeat("aé", 50);
    if (typedInto(t, f, alternate, alternate)) |why| return r.fail(name, "{s}", .{why});
    // The calls around it keep their order: a key before, a key after.
    for (0..10) |i| {
        f.proc.drain(t.a, t.io);
        const k = t.tool("key", "{\"text\":\"x\"}");
        const u = t.tool("type", "{\"text\":\"é\"}");
        const a2 = t.tool("type", "{\"text\":\"y\"}");
        if (k.is_error or u.is_error or a2.is_error) return r.fail(name, "key x, type é, type y: {s} {s} {s}", .{ k.text, u.text, a2.text });
        const typed = insertedText(t, f, "xéy".len, 2000);
        if (!std.mem.eql(u8, typed, "xéy")) return r.fail(name, "round {d}: key x, type é, type y inserted \"{s}\"", .{ i + 1, typed });
    }
    // The kill switch: a physical Escape during 200 characters.
    var run: Running = .{ .t = t, .tool = "type", .args = argsOf(t.a, "{{\"text\":\"{s}\"}}", .{comptime repeat("é", 200)}) };
    f.proc.drain(t.a, t.io);
    run.start();
    if (!waitBusy(t)) return r.fail(name, "type of 200 é never started", .{});
    t.io.sleep(.fromMilliseconds(60), .awake) catch {};
    const g0 = sock.nowNs();
    if (t.physicalKey()) |why| {
        run.join();
        return r.fail(name, "{s}", .{why});
    }
    const paused = t.waitPausedSince(true, 100, g0);
    run.join();
    const took = paused orelse return r.fail(name, "a physical Escape during type of 200 é did not pause within 100 ms: {s}", .{run.answer.text});
    if (!run.answer.is_error or !std.mem.eql(u8, run.answer.text, core.control.paused_message)) return r.fail(name, "type answered: {s}", .{run.answer.text});
    const stopped = insertedText(t, f, 400, 300);
    if (stopped.len >= 400) return r.fail(name, "type went to its end despite the Escape", .{});
    if (t.rearmNow()) |why| return r.fail(name, "re-arm: {s}", .{why});
    // No client's field: a button, then the Shell's overview.
    const button = f.at(t, "button", 0.5, 0.5) orelse return r.fail(name, "no button", .{});
    _ = clickAt(t, "left_click", button);
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    f.proc.drain(t.a, t.io);
    const on_button = t.tool("type", "{\"text\":\"é\"}");
    const want_button = "Caractères absents de la disposition English (US) : é, et aucun champ de texte Wayland n'a le focus de saisie (un bouton, une zone de dessin, une application X11) : clique dans un champ de texte, ou tape seulement les caractères de la disposition. Aucune touche envoyée.";
    if (!on_button.is_error or !std.mem.eql(u8, on_button.text, want_button)) return r.fail(name, "type é on a button: {s}", .{on_button.text});
    const Any = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "text") or (isEvent(o, "key") and !std.mem.eql(u8, str(o, "name"), "Launch6"));
        }
    };
    if (f.proc.log.wait(t.a, t.io, 300, {}, Any.is)) |_| return r.fail(name, "something reached the fixture for a refused text", .{});
    const sup = t.tool("key", "{\"text\":\"super\"}");
    if (sup.is_error) return r.fail(name, "key super: {s}", .{sup.text});
    var on_shell: gs.Answer = .{ .text = "", .is_error = false };
    const until = sock.nowNs() + 3 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        on_shell = t.tool("type", "{\"text\":\"é\"}");
        if (on_shell.is_error and std.mem.indexOf(u8, on_shell.text, "l'interface de GNOME Shell a le focus") != null) break;
        t.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    _ = t.tool("key", "{\"text\":\"Escape\"}");
    t.io.sleep(.fromMilliseconds(600), .awake) catch {};
    const want_shell = "Caractères absents de la disposition English (US) : é, et l'interface de GNOME Shell a le focus (vue d'ensemble, menu ou dialogue) : ferme-la, puis relance type. Aucune touche envoyée.";
    if (!std.mem.eql(u8, on_shell.text, want_shell)) return r.fail(name, "type é in the overview: {s}", .{on_shell.text});
    r.ok(name, "\"{s}\" 5 times, each read back through AT-SPI, \"aé b😀\\nc中文\\td\" 3 times (Return and Tab forwarded, {d} of 6 not answered by the client within 150 ms) and 50 alternations of a and é inserted exactly through the Shell's input method; key x, type é, type y in order 10 times; a physical Escape paused it in {d:.2} ms (budget 100) after {d} bytes; refused before anything went out on a button and in the overview", .{ unicode_text, unanswered, ms(took), stopped.len });
}

/// The value of the last `control` text event of a log, once it is
/// `want` or after `budget_ms`.
fn lastValue(t: *T, log: *FixtureLog, control: []const u8, want: []const u8, budget_ms: u32) []const u8 {
    const C = struct {
        control: []const u8,
        fn is(c: @This(), o: std.json.ObjectMap) bool {
            return isEvent(o, "text") and std.mem.eql(u8, str(o, "control"), c.control);
        }
    };
    var last: []const u8 = "";
    const until = sock.nowNs() + @as(u64, budget_ms) * std.time.ns_per_ms;
    while (!std.mem.eql(u8, last, want) and sock.nowNs() < until) {
        const o = log.wait(t.a, t.io, 100, C{ .control = control }, C.is) orelse continue;
        last = str(o, "value");
    }
    return last;
}

/// `type-toolkits` (US-092): the same route into Qt 6, KTextEditor
/// (KWrite) and Chrome, each run read back from the application itself;
/// and a field that loses the focus midway: the result names the
/// characters it received, no more, no fewer.
fn toolkitControls(t: *T) void {
    const r = t.r;
    const name = "type-toolkits";
    // It opens Qt, KWrite and Chrome fixtures, which belong to test sessions.
    if (t.real) return r.skip(name, "real session: the layout is yours, the text controls stay in test sessions", .{});
    const mixed_json = "aé b😀\\nc中文d";
    const mixed = "aé b😀\nc中文d";
    var done: std.ArrayList(u8) = .empty;
    var skipped: std.ArrayList(u8) = .empty;
    // Qt 6 widgets: the plain text edit, then the line edit.
    for ([_]bool{ false, true }) |line| {
        var qt = Proc.start(t.a, t.io, t.map, "qt", if (line) &.{ "python3", "-I", "tests/linux/fixture/qt_fixture.py", "--line" } else &.{ "python3", "-I", "tests/linux/fixture/qt_fixture.py" }) orelse return r.fail(name, "the Qt fixture did not start", .{});
        defer qt.stop(t.io);
        const h = atspi_selftest.handleStarting(t.backend, t.a, t.io, "Qt neo-compute") orelse {
            skipped.appendSlice(t.a, "Qt (PySide6 absent); ") catch {};
            break;
        };
        const w = t.tool("window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{h}));
        if (w.is_error) return r.fail(name, "window_focus Qt: {s}", .{w.text});
        t.io.sleep(.fromMilliseconds(300), .awake) catch {};
        const control = if (line) "line" else "plain";
        var want: std.ArrayList(u8) = .empty;
        for (0..3) |i| {
            want.appendSlice(t.a, unicode_text) catch {};
            const got = t.tool("type", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{unicode_text}));
            if (got.is_error) return r.fail(name, "Qt {s} run {d}: {s}", .{ control, i + 1, got.text });
            const v = lastValue(t, &qt.log, control, want.items, 2000);
            if (!std.mem.eql(u8, v, want.items)) return r.fail(name, "Qt {s} run {d} holds \"{s}\", want \"{s}\"", .{ control, i + 1, v, want.items });
        }
        if (!line) {
            want.appendSlice(t.a, mixed) catch {};
            const got = t.tool("type", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{mixed_json}));
            if (got.is_error) return r.fail(name, "Qt plain mixed: {s}", .{got.text});
            const v = lastValue(t, &qt.log, control, want.items, 2000);
            if (!std.mem.eql(u8, v, want.items)) return r.fail(name, "Qt plain mixed holds \"{s}\", want \"{s}\"", .{ v, want.items });
        }
        done.appendSlice(t.a, if (line) "Qt QLineEdit 3; " else "Qt QPlainTextEdit 3 and the mixed text; ") catch {};
    }
    // KTextEditor: what KWrite saves.
    const kw_path = argsOf(t.a, "{s}/nc-selftest-kwrite.txt", .{t.map.get("XDG_RUNTIME_DIR").?});
    std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = kw_path, .data = "" }) catch return r.fail(name, "cannot write {s}", .{kw_path});
    if (Proc.start(t.a, t.io, t.map, "kwrite", &.{ "kwrite", kw_path })) |kw_proc| {
        var kw = kw_proc;
        defer kw.stop(t.io);
        const h = atspi_selftest.handleStarting(t.backend, t.a, t.io, "nc-selftest-kwrite") orelse return r.fail(name, "no KWrite window within 30 s", .{});
        const w = t.tool("window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{h}));
        if (w.is_error) return r.fail(name, "window_focus KWrite: {s}", .{w.text});
        t.io.sleep(.fromMilliseconds(800), .awake) catch {};
        for (0..3) |i| {
            for ([_][]const u8{ "ctrl+a", "BackSpace" }) |k| _ = t.tool("key", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{k}));
            const json_text, const want = if (i == 2) .{ mixed_json, mixed } else .{ unicode_text, unicode_text };
            const got = t.tool("type", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{json_text}));
            if (got.is_error) return r.fail(name, "KWrite run {d}: {s}", .{ i + 1, got.text });
            _ = t.tool("key", "{\"text\":\"ctrl+s\"}");
            var saved: []const u8 = "";
            const until = sock.nowNs() + 3 * std.time.ns_per_s;
            while (sock.nowNs() < until) {
                saved = std.mem.trimEnd(u8, std.Io.Dir.cwd().readFileAlloc(t.io, kw_path, t.a, .limited(1 << 20)) catch "", "\n");
                if (std.mem.eql(u8, saved, want)) break;
                t.io.sleep(.fromMilliseconds(100), .awake) catch {};
            }
            if (!std.mem.eql(u8, saved, want)) return r.fail(name, "KWrite run {d} saved \"{s}\", want \"{s}\"", .{ i + 1, saved, want });
        }
        done.appendSlice(t.a, "KWrite 2 and the mixed text, read from the file it saved; ") catch {};
    } else skipped.appendSlice(t.a, "KWrite (absent); ") catch {};
    // Chrome: the page's text field.
    if (Proc.start(t.a, t.io, t.map, "chrome-text", &.{ "python3", "-I", "tests/linux/fixture/chrome_fixture.py" })) |page_proc| {
        var page = page_proc;
        defer page.stop(t.io);
        const h = atspi_selftest.handleStarting(t.backend, t.a, t.io, "Fixture neo-compute (Chrome)") orelse return r.fail(name, "no Chrome window within 30 s", .{});
        var entry: ?[]const u8 = null;
        const until = sock.nowNs() + 20 * std.time.ns_per_s;
        while (entry == null and sock.nowNs() < until) {
            entry = idOf(t, h, "edit", "Texte");
            if (entry == null) t.io.sleep(.fromMilliseconds(200), .awake) catch {};
        }
        const id = entry orelse return r.fail(name, "no text field in Chrome's tree within 20 s", .{});
        if (focusElement(t, h, id)) |why| return r.fail(name, "focus on Chrome's field: {s}", .{why});
        var want: std.ArrayList(u8) = .empty;
        for (0..3) |i| {
            want.appendSlice(t.a, unicode_text) catch {};
            const got = t.tool("type", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{unicode_text}));
            if (got.is_error) return r.fail(name, "Chrome run {d}: {s}", .{ i + 1, got.text });
            const v = lastValue(t, &page.log, "entry", want.items, 2000);
            if (!std.mem.eql(u8, v, want.items)) return r.fail(name, "Chrome run {d} holds \"{s}\", want \"{s}\"", .{ i + 1, v, want.items });
        }
        const read = valueOf(t, h, id);
        if (!std.mem.eql(u8, read, want.items)) return r.fail(name, "AT-SPI reads \"{s}\" in Chrome's field, want \"{s}\"", .{ read, want.items });
        done.appendSlice(t.a, "Chrome 3, read back through AT-SPI; ") catch {};
    } else skipped.appendSlice(t.a, "Chrome (absent); ") catch {};
    // A field that loses the focus after 1, 3 and 7 insertions.
    var cut: std.ArrayList(u8) = .empty;
    for ([_]u32{ 1, 3, 7 }) |n| {
        var fx = Proc.start(t.a, t.io, t.map, "steal", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--steal-focus-after", argsOf(t.a, "{d}", .{n}) }) orelse return r.fail(name, "the fixture did not start", .{});
        defer fx.stop(t.io);
        const lay = layoutOf(&fx, t.a, t.io, 20_000) orelse return r.fail(name, "the fixture wrote no layout", .{});
        const win = t.window(fixture_title) orelse return r.fail(name, "no fixture window", .{});
        var f: Fx = .{ .proc = &fx, .win = win, .controls = lay.get("controls").?.object };
        const h = gs.handleOf(t.backend, t.a, t.io, fixture_title) orelse return r.fail(name, "no fixture handle", .{});
        const view = idOf(t, h, "edit", "Zone de texte") orelse return r.fail(name, "no text view in the tree", .{});
        if (focusElement(t, h, view)) |why| return r.fail(name, "focus on the text view: {s}", .{why});
        fx.drain(t.a, t.io);
        const got = t.tool("type", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{comptime repeat("é", 10)}));
        const want = if (n == 1)
            argsOf(t.a, "Saisie interrompue après 1 caractère : aucun champ de texte Wayland n'a le focus de saisie (un bouton, une zone de dessin, une application X11) : clique dans un champ de texte, ou tape seulement les caractères de la disposition. Le reste du texte n'a pas été envoyé.", .{})
        else
            argsOf(t.a, "Saisie interrompue après {d} caractères : aucun champ de texte Wayland n'a le focus de saisie (un bouton, une zone de dessin, une application X11) : clique dans un champ de texte, ou tape seulement les caractères de la disposition. Le reste du texte n'a pas été envoyé.", .{n});
        if (!got.is_error or !std.mem.eql(u8, got.text, want)) return r.fail(name, "focus lost after {d}: {s}", .{ n, got.text });
        const typed = insertedText(t, &f, 40, 500);
        if (typed.len != n * "é".len) return r.fail(name, "focus lost after {d}: the text view received \"{s}\"", .{ n, typed });
        cut.appendSlice(t.a, argsOf(t.a, "{d} ", .{n})) catch {};
    }
    if (done.items.len == 0) return r.skip(name, "no Qt, KWrite or Chrome: {s}", .{skipped.items});
    r.ok(name, "\"{s}\" exact through the Shell's input method in {s}{s}{s}a field that lost the focus after {s}characters: the result named exactly what it received", .{ unicode_text, done.items, if (skipped.items.len > 0) "skipped: " else "", skipped.items, cut.items });
}

/// The user's input source of the test session (gsettings in its dconf).
fn setLayout(t: *T, layout: []const u8) ?[]const u8 {
    const value = argsOf(t.a, "[('xkb', '{s}')]", .{layout});
    var child = std.process.spawn(t.io, .{
        .argv = &.{ "gsettings", "set", "org.gnome.desktop.input-sources", "sources", value },
        .environ_map = t.map,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return "gsettings did not start";
    const term = child.wait(t.io) catch return "gsettings";
    if (term != .exited or term.exited != 0) return "gsettings set failed";
    return null;
}

// ---------------------------------------------------------------- release

/// A server process of this binary, driven over its stdin.
const Child = struct {
    child: std.process.Child,
    wbuf: [1024]u8 = undefined,
    rbuf: [64 * 1024]u8 = undefined,
    w: std.Io.File.Writer = undefined,
    r: std.Io.File.Reader = undefined,

    fn start(c: *Child, t: *T) bool {
        c.child = std.process.spawn(t.io, .{ .argv = &.{ "/proc/self/exe", "--policy", t.policy_file }, .environ_map = t.map, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore }) catch return false;
        c.w = c.child.stdin.?.writerStreaming(t.io, &c.wbuf);
        c.r = c.child.stdout.?.readerStreaming(t.io, &c.rbuf);
        const init_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"selftest\",\"version\":\"0\"}}}\n";
        c.send(init_line) catch return false;
        _ = (c.r.interface.takeDelimiter('\n') catch return false) orelse return false;
        return true;
    }

    fn send(c: *Child, text: []const u8) !void {
        try c.w.interface.writeAll(text);
        try c.w.interface.flush();
    }

    fn line(c: *Child) ?[]const u8 {
        return (c.r.interface.takeDelimiter('\n') catch return null) orelse null;
    }

    fn kill(c: *Child, t: *T) void {
        c.child.kill(t.io);
    }
};

const ShiftEv = struct {
    pressed: bool,
    fn is(w: ShiftEv, o: std.json.ObjectMap) bool {
        const p = o.get("pressed") orelse return false;
        return isEvent(o, "key") and p == .bool and p.bool == w.pressed and std.mem.startsWith(u8, str(o, "name"), "Shift");
    }
};

fn releaseControls(t: *T) void {
    const r = t.r;
    var p = Proc.start(t.a, t.io, t.map, "release", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail("release-eof", "the fixture did not start", .{});
    defer p.stop(t.io);
    _ = layoutOf(&p, t.a, t.io, 20_000) orelse return r.fail("release-eof", "the fixture wrote no layout", .{});
    const Way = enum { eof, sigint, sigterm, sigkill, cancel };
    for (std.enums.values(Way)) |way| {
        const name = switch (way) {
            .eof => "release-eof",
            .sigint => "release-sigint",
            .sigterm => "release-sigterm",
            .sigkill => "release-sigkill",
            .cancel => "release-cancel",
        };
        var c: Child = .{ .child = undefined };
        if (!c.start(t)) return r.fail(name, "the server process did not answer initialize", .{});
        defer c.kill(t);
        // The child's kill switch subscribes a moment after its start:
        // until then real input is refused (FR-53).
        var held = false;
        const deadline = sock.nowNs() + 5 * std.time.ns_per_s;
        var id: u32 = 2;
        var last: []const u8 = "";
        while (!held and sock.nowNs() < deadline) : (id += 1) {
            p.drain(t.a, t.io);
            c.send(argsOf(t.a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"hold_key\",\"arguments\":{{\"text\":\"shift\",\"duration\":20}}}}}}\n", .{id})) catch return r.fail(name, "stdin", .{});
            if (p.log.wait(t.a, t.io, 500, ShiftEv{ .pressed = true }, ShiftEv.is)) |_| {
                held = true;
                break;
            }
            // Refused: its answer came.
            last = c.line() orelse "";
            t.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        if (!held) return r.fail(name, "hold_key shift never pressed Shift in the fixture: {s}", .{last});
        const t0 = sock.nowNs();
        switch (way) {
            .eof => {
                c.child.stdin.?.close(t.io);
                c.child.stdin = null;
            },
            .sigint => _ = linux.kill(c.child.id.?, linux.SIG.INT),
            .sigterm => _ = linux.kill(c.child.id.?, linux.SIG.TERM),
            .sigkill => _ = linux.kill(c.child.id.?, linux.SIG.KILL),
            .cancel => c.send(argsOf(t.a, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}\n", .{id})) catch {},
        }
        const up = p.log.wait(t.a, t.io, 2000, ShiftEv{ .pressed = false }, ShiftEv.is) orelse return r.fail(name, "Shift stayed held 2 s after the {t}", .{way});
        const up_ns: u64 = @intFromFloat(@max(0, num(up.get("mono_ns"))));
        const took = up_ns -| t0;
        if (took >= 50 * std.time.ns_per_ms) return r.fail(name, "Shift released {d:.1} ms after the {t}, budget 50 ms", .{ ms(took), way });
        const who = if (way == .sigkill) "by Mutter as the server's connection died" else "by the server through EI";
        r.ok(name, "Shift held by hold_key, released {d:.2} ms after the {t} {s} (budget 50 ms)", .{ ms(took), way, who });
    }
    errorRelease(t, &p);
}

/// FR-07 on an error: a button held by `left_mouse_down`, then a tool
/// that fails (a coordinate outside every display); the dispatcher
/// releases the button before it answers.
fn errorRelease(t: *T, p: *Proc) void {
    const r = t.r;
    const name = "release-error";
    const lay = (layoutOf(p, t.a, t.io, 50) orelse lastLayout(@constCast(&FixtureLog{ .path = p.log.path }), t.a, t.io, 50)) orelse return r.fail(name, "no layout", .{});
    const w = t.window(fixture_title) orelse return r.fail(name, "no fixture window", .{});
    const f: Fx = .{ .proc = p, .win = w, .controls = lay.get("controls").?.object };
    const s = f.at(t, "canvas", 0.5, 0.5) orelse return r.fail(name, "no canvas", .{});
    const mv = t.tool("mouse_move", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ s[0], s[1] }));
    if (mv.is_error) return r.fail(name, "mouse_move: {s}", .{mv.text});
    p.drain(t.a, t.io);
    const down = t.tool("left_mouse_down", "{}");
    if (down.is_error) return r.fail(name, "left_mouse_down: {s}", .{down.text});
    _ = p.log.wait(t.a, t.io, 2000, Click{ .button = 1, .control = "" }, Click.is) orelse return r.fail(name, "left_mouse_down: no press", .{});
    const t0 = sock.nowNs();
    const bad = t.tool("mouse_move", "{\"coordinate\":[5000,5000]}");
    if (!bad.is_error) return r.fail(name, "mouse_move at (5000, 5000) succeeded", .{});
    const Rel = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "release") and num(o.get("button")) == 1;
        }
    };
    const up = p.log.wait(t.a, t.io, 2000, {}, Rel.is) orelse return r.fail(name, "button 1 stayed held after the tool error", .{});
    const took = @as(u64, @intFromFloat(@max(0, num(up.get("mono_ns"))))) -| t0;
    if (took >= 50 * std.time.ns_per_ms) return r.fail(name, "button 1 released {d:.1} ms after the failing call began, budget 50 ms", .{ms(took)});
    if (t.backend.input.?.holding()) return r.fail(name, "button 1 still counted held", .{});
    r.ok(name, "left_mouse_down, then mouse_move off screen failed (\"{s}\"): button 1 released {d:.2} ms after the call began (budget 50)", .{ bad.text, ms(took) });
}

// ---------------------------------------------------------------- kill switch

/// `input-private` (US-094, 0014 amendment of 2026-11-24): what the kill
/// switch hears never crosses the session bus. A monitor of the bus
/// (`BecomeMonitor`, which sees even unicast messages) watches everything
/// the Shell sends and every `OpenInputChannel` while two physical motions
/// reach the kill switch's channel and one of this test: no message of
/// `org.neocompute.Shell1` but replies. A descriptor the monitor received
/// is a copy of this test's channel end: a record written through it
/// comes from another process than the Shell's, and must be dropped.
fn privateControl(t: *T) void {
    const name = "input-private";
    const r = t.r;
    var mon = dbus.Connection.session(t.gpa, t.map, 1000) catch |e| return r.fail(name, "session bus: {t}", .{e});
    defer mon.deinit();
    const rules = [_][]const u8{
        argsOf(t.a, "sender='{s}'", .{t.peer.dest}),
        "type='method_call',interface='" ++ shell.bus_name ++ "',member='OpenInputChannel'",
    };
    _ = mon.callTyped(t.a, "org.freedesktop.DBus", "/org/freedesktop/DBus", dbus.ifaces.org_freedesktop_DBus_Monitoring.BecomeMonitor, .{ @as([]const []const u8, &rules), @as(u32, 0) }, struct {}, 1000) catch |e|
        return r.fail(name, "BecomeMonitor: {t} {s}", .{ e, mon.errorText() });
    const pid = t.bus.pidOf(t.a, t.peer.dest, 1000) catch |e| return r.fail(name, "GetConnectionUnixProcessID: {t}", .{e});
    var chan = channel.Channel.open(t.a, t.peer, pid) catch |e| return r.fail(name, "OpenInputChannel: {t} {s}", .{ e, t.bus.errorText() });
    defer chan.close();
    const ks = t.backend.kill orelse return r.fail(name, "no kill switch", .{});
    const seen0 = ks.seen_seq.load(.acquire);
    // Each physical motion follows an injected one, so that it switches
    // Mutter's last input device (one record per switch).
    var seqs: [2]u64 = .{ 0, 0 };
    for ([_]i32{ 3, -3 }, 0..) |dx, i| {
        const at = shell.pointer(t.a, t.peer) catch |e| return r.fail(name, "Pointer: {t}", .{e});
        const px = t.shot(@floatFromInt(at[0]), @floatFromInt(at[1]));
        const moved = t.tool("mouse_move", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ px[0], px[1] }));
        if (moved.is_error) return r.fail(name, "mouse_move: {s}", .{moved.text});
        t.io.sleep(.fromMilliseconds(40), .awake) catch {};
        if (t.physicalMotion(dx, 0)) |why| return r.fail(name, "{s}", .{why});
        const deadline = sock.nowNs() + 1000 * std.time.ns_per_ms;
        while (seqs[i] == 0) {
            const now = sock.nowNs();
            if (now >= deadline) return r.fail(name, "no record of physical motion {d} on this test's channel within 1 s", .{i + 1});
            const rec = (chan.next(@intCast(@max(1, (deadline - now) / std.time.ns_per_ms))) catch return r.fail(name, "the channel ended", .{})) orelse continue;
            if (rec == .physical and rec.physical.kind == .pointer and rec.physical.seq > seen0) seqs[i] = rec.physical.seq;
        }
    }
    // The kill switch's own channel heard them too.
    const until = sock.nowNs() + 500 * std.time.ns_per_ms;
    while (ks.seen_seq.load(.acquire) < seqs[1] and sock.nowNs() < until) t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    if (ks.seen_seq.load(.acquire) < seqs[1]) return r.fail(name, "the kill switch heard sequence {d}, this test's channel {d}", .{ ks.seen_seq.load(.acquire), seqs[1] });
    // What the monitor saw meanwhile.
    var shell_msgs: u32 = 0;
    var calls: u32 = 0;
    var copies: std.ArrayList(i32) = .empty;
    defer sock.closeAll(copies.items);
    while (mon.next(t.a, 200) catch |e| return r.fail(name, "monitor: {t}", .{e})) |m| {
        if (m.header.kind == .call and m.header.member != null and std.mem.eql(u8, m.header.member.?, "OpenInputChannel")) {
            calls += 1;
            copies.appendSlice(t.a, m.fds) catch {};
            @memset(m.fds, -1);
            continue;
        }
        defer m.closeFds();
        if (m.header.sender == null or !std.mem.eql(u8, m.header.sender.?, t.peer.dest)) continue;
        shell_msgs += 1;
        if (m.header.interface != null and std.mem.eql(u8, m.header.interface.?, shell.bus_name))
            return r.fail(name, "the bus carried {t} {s} of {s} from the Shell", .{ m.header.kind, m.header.member orelse "?", shell.bus_name });
    }
    if (calls == 0) return r.fail(name, "the monitor saw no OpenInputChannel call: it watched nothing", .{});
    // A copy of this test's channel end, if the bus gave the monitor one:
    // its record comes from this process, not the Shell's.
    var forged: []const u8 = "the monitor received no descriptor";
    if (copies.items.len > 0) {
        var b: [channel.record_size]u8 = @splat(0);
        b[0] = 2;
        std.mem.writeInt(u64, b[8..16], 1, .little);
        var wrote: u32 = 0;
        for (copies.items) |fd| {
            if (std.os.linux.errno(std.os.linux.write(fd, &b, b.len)) == .SUCCESS) wrote += 1;
        }
        const before = chan.forged;
        while (chan.next(50) catch null) |rec| if (rec == .rearm) return r.fail(name, "a re-arm record written through the monitor's copy was taken", .{});
        if (wrote > 0 and chan.forged == before) return r.fail(name, "the monitor's copy wrote {d} records, none dropped as forged", .{wrote});
        forged = argsOf(t.a, "the monitor received {d} descriptors: {d} records written through them dropped as forged", .{ copies.items.len, chan.forged - before });
    }
    r.ok(name, "2 physical motions heard on the kill switch's channel and this test's (sequences {d} and {d}); a bus monitor saw {d} OpenInputChannel calls and {d} messages of the Shell, none of {s}; {s}; the kill switch dropped {d} forged records", .{ seqs[0], seqs[1], calls, shell_msgs, shell.bus_name, forged, ks.forged() });
}

fn killControls(t: *T) void {
    const r = t.r;
    var p = Proc.start(t.a, t.io, t.map, "kill", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail("kill-mouse", "the fixture did not start", .{});
    defer p.stop(t.io);
    const lay = layoutOf(&p, t.a, t.io, 20_000) orelse return r.fail("kill-mouse", "the fixture wrote no layout", .{});
    const w = t.window(fixture_title) orelse return r.fail("kill-mouse", "no fixture window", .{});
    var f: Fx = .{ .proc = &p, .win = w, .controls = lay.get("controls").?.object };
    killMouse(t, &f);
    killEscape(t, &f);
    killPause(t, &f);
    indicatorControl(t, &f);
}

/// A tool call on a thread of its own, so a gesture can come while it runs.
const Running = struct {
    t: *T,
    tool: []const u8,
    args: []const u8,
    answer: gs.Answer = .{ .text = "", .is_error = false },
    thread: ?std.Thread = null,

    fn start(r: *Running) void {
        r.thread = std.Thread.spawn(.{}, run, .{r}) catch null;
    }

    fn run(r: *Running) void {
        r.answer = call(r.t.server, std.heap.page_allocator, r.tool, r.args);
    }

    fn join(r: *Running) void {
        if (r.thread) |th| th.join();
        r.thread = null;
    }
};

fn waitBusy(t: *T) bool {
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        if (t.server.control.busy.load(.acquire)) return true;
        t.io.sleep(.fromMicroseconds(200), .awake) catch {};
    }
    return false;
}

fn killMouse(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "kill-mouse";
    const from = f.at(t, "drag-source", 0.5, 0.5) orelse return r.fail(name, "no drag source", .{});
    const to = f.at(t, "drop-target", 0.5, 0.5) orelse return r.fail(name, "no drop target", .{});
    const args = argsOf(t.a, "{{\"start_coordinate\":[{d},{d}],\"coordinate\":[{d},{d}]}}", .{ from[0], from[1], to[0], to[1] });
    var results: [6][]const u8 = undefined;
    // A test session's simulated motion moves the pointer by its logical
    // pixels: 9 trips, 8 does not. On your session a uinput motion goes
    // through libinput's acceleration and the display scale (9 units moved
    // 3 logical px at scale 2): each run's units come from the motion they
    // made alone, and its verdict is judged on the displacement its
    // physical record measured from the injected pointer.
    // One motion above the threshold, then five below it: a pointer read
    // that races a drag step would trip one of them.
    var units: [6]i32 = .{ 9, 8, 8, 8, 8, 8 };
    var alone: [6][2]i32 = @splat(.{ 8, 0 });
    alone[0] = .{ 9, 0 };
    // A channel of this test, beside the kill switch's: what it heard.
    var chan: channel.Channel = .{};
    defer chan.close();
    if (t.real) {
        const pid = t.bus.pidOf(t.a, t.peer.dest, 1000) catch |e| return r.fail(name, "GetConnectionUnixProcessID: {t}", .{e});
        chan = channel.Channel.open(t.a, t.peer, pid) catch |e| return r.fail(name, "OpenInputChannel: {t} {s}", .{ e, t.bus.errorText() });
        const move = t.tool("mouse_move", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ from[0], from[1] }));
        if (move.is_error) return r.fail(name, "mouse_move: {s}", .{move.text});
        units = @splat(9);
        // The trip: units doubled until the motion alone is twice the
        // threshold. The keep: halved until it is half of it.
        for ([_]bool{ true, false }, 0..) |trip, i| while (true) {
            const d = uinputAlone(t, units[i]) orelse return r.fail(name, "cannot read the pointer around a uinput motion", .{});
            alone[i] = d;
            const n2 = d[0] * d[0] + d[1] * d[1];
            if (trip and (n2 >= 16 * 16 or units[i] >= 288)) break;
            if (!trip and (n2 <= 4 * 4 or units[i] <= 1)) break;
            units[i] = if (trip) units[i] * 2 else @divTrunc(units[i], 2);
        };
        for (2..units.len) |i| {
            units[i] = units[1];
            alone[i] = alone[1];
        }
        while (chan.next(50) catch null) |_| {}
    }
    for (units, 0..) |u, i| {
        const trip = i == 0;
        var run: Running = .{ .t = t, .tool = "left_click_drag", .args = args };
        run.start();
        if (!waitBusy(t)) return r.fail(name, "the drag never started", .{});
        t.io.sleep(.fromMilliseconds(40), .awake) catch {};
        const g0 = sock.nowNs();
        if (t.physicalMotion(u, 0)) |why| {
            run.join();
            return r.fail(name, "{s}", .{why});
        }
        const paused = t.waitPausedSince(true, if (trip) 100 else 300, g0);
        run.join();
        // What the kill switch saw: the record's pointer against the
        // injected one before it.
        var measured: f32 = @floatFromInt(@max(@abs(alone[i][0]), @abs(alone[i][1])));
        var sigs: []const u8 = "";
        if (t.real) {
            measured = 0;
            while (chan.next(50) catch null) |rec| {
                if (rec != .physical) continue;
                const v = rec.physical;
                if (v.kind != .pointer) {
                    sigs = argsOf(t.a, "{s}{t} {s}; ", .{ sigs, v.kind, v.device });
                    continue;
                }
                const ref = t.backend.input.?.movedNear(v.time_ms * std.time.ns_per_ms, .{ @floatFromInt(v.x), @floatFromInt(v.y) }) orelse continue;
                const dx = @as(f32, @floatFromInt(v.x)) - ref[0];
                const dy = @as(f32, @floatFromInt(v.y)) - ref[1];
                measured = @max(measured, @sqrt(dx * dx + dy * dy));
                sigs = argsOf(t.a, "{s}({d}, {d}) from the injected ({d}, {d}); ", .{ sigs, v.x, v.y, ref[0], ref[1] });
            }
            if (trip and measured <= 8) return r.fail(name, "{d} uinput units ({d}, {d} px alone) measured {d:.1} px in the drag, not above the 8 px threshold: {s}", .{ u, alone[i][0], alone[i][1], measured, sigs });
            if (!trip and measured > 8) return r.fail(name, "{d} uinput units ({d}, {d} px alone) measured {d:.1} px in the drag, above the 8 px threshold: {s}", .{ u, alone[i][0], alone[i][1], measured, sigs });
        }
        const what = if (t.real) argsOf(t.a, "a uinput motion of {d} units ({d:.1} logical px from the injected pointer)", .{ u, measured }) else argsOf(t.a, "{d} px", .{u});
        if (trip) {
            const took = paused orelse return r.fail(name, "{s} during left_click_drag did not pause within 100 ms: {s}; records: {s}", .{ what, run.answer.text, sigs });
            if (!run.answer.is_error or !std.mem.eql(u8, run.answer.text, core.control.paused_message)) return r.fail(name, "the drag answered: {s}", .{run.answer.text});
            if (t.backend.input.?.holding()) return r.fail(name, "the button stayed held after the trip", .{});
            results[i] = argsOf(t.a, "{s} paused in {d:.2} ms (budget 100), the drag answered the pause, its button released", .{ what, ms(took) });
            if (t.rearmNow()) |why| return r.fail(name, "re-arm: {s}", .{why});
        } else {
            if (paused != null) {
                _ = t.rearmNow();
                const why = t.backend.kill.?.last_trip;
                return r.fail(name, "run {d}: {s} paused the server (threshold: more than 8 px): the kill switch tripped on {t} with ({d:.1}, {d:.1}); records: {s}", .{ i, what, why.cause, why.d[0], why.d[1], sigs });
            }
            if (run.answer.is_error) return r.fail(name, "the drag with {s} answered: {s}", .{ what, run.answer.text });
            results[i] = argsOf(t.a, "{s}: the drag went on and answered ok", .{what});
        }
    }
    r.ok(name, "{s}; 5 times {s}", .{ results[0], results[1] });
}

/// The logical displacement of a uinput motion of `units` to the right,
/// sent alone, outside any action; the pointer is moved back after it.
fn uinputAlone(t: *T, units: i32) ?[2]i32 {
    const p0 = shell.pointer(t.a, t.peer) catch return null;
    if (t.physicalMotion(units, 0) != null) return null;
    t.io.sleep(.fromMilliseconds(150), .awake) catch {};
    const p1 = shell.pointer(t.a, t.peer) catch return null;
    if (t.physicalMotion(-units, 0) != null) return null;
    t.io.sleep(.fromMilliseconds(150), .awake) catch {};
    return .{ p1[0] - p0[0], p1[1] - p0[1] };
}

fn killEscape(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "kill-escape";
    if (focusFixture(t, f)) |why| return r.fail(name, "window_focus: {s}", .{why});
    const s = f.at(t, "textview", 0.5, 0.5) orelse return r.fail(name, "no text view", .{});
    _ = clickAt(t, "left_click", s);
    var run: Running = .{ .t = t, .tool = "type", .args = argsOf(t.a, "{{\"text\":\"{s}\"}}", .{ascii200}) };
    run.start();
    if (!waitBusy(t)) return r.fail(name, "type never started", .{});
    t.io.sleep(.fromMilliseconds(60), .awake) catch {};
    const g0 = sock.nowNs();
    if (t.physicalKey()) |why| {
        run.join();
        return r.fail(name, "{s}", .{why});
    }
    const paused = t.waitPausedSince(true, 100, g0);
    run.join();
    const took = paused orelse return r.fail(name, "a physical Escape during type did not pause within 100 ms: {s}", .{run.answer.text});
    if (!run.answer.is_error or !std.mem.eql(u8, run.answer.text, core.control.paused_message)) return r.fail(name, "type answered: {s}", .{run.answer.text});
    const typed = insertedText(t, f, 200, 300);
    if (typed.len >= 200) return r.fail(name, "type went to its end despite the Escape", .{});
    r.ok(name, "a physical Escape during type of 200 characters paused the server in {d:.2} ms (budget 100) after {d} characters; type answered the pause", .{ ms(took), typed.len });
}

fn killPause(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "kill-pause";
    // Paused by the user, through the kill switch.
    t.server.control.beginAction();
    if (t.physicalKey()) |why| return r.fail(name, "{s}", .{why});
    const tripped = t.waitPaused(true, 500);
    _ = t.server.control.endAction();
    if (tripped == null) return r.fail(name, "a physical key during an action did not pause the server", .{});
    const refused = t.tool("left_click", "{}");
    if (!refused.is_error or !std.mem.eql(u8, refused.text, core.control.paused_message)) return r.fail(name, "an action while paused: {s}", .{refused.text});
    // An injected press of the shortcut is ignored.
    const stats0 = t.rearmStats();
    if (t.pressRearm(true)) |why| return r.fail(name, "injected shortcut: {s}", .{why});
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    const stats1 = t.rearmStats();
    if (!t.server.control.isPaused()) return r.fail(name, "an injected press of the re-arm shortcut lifted the pause", .{});
    if (stats1[1] != stats0[1] + 1) {
        f.proc.log.tail(t.a, t.io, r.log, 12);
        return r.fail(name, "the injected press never reached the grab (ignored {d} -> {d})", .{ stats0[1], stats1[1] });
    }
    // A physical one lifts it.
    const g0 = sock.nowNs();
    if (t.pressRearm(false)) |why| return r.fail(name, "physical shortcut: {s}", .{why});
    const lifted = t.waitPausedSince(false, 1000, g0) orelse return r.fail(name, "the physical shortcut did not lift the pause within 1 s", .{});
    const stats2 = t.rearmStats();
    var accel_buf: [96]u8 = undefined;
    r.ok(name, "paused: actions answer the pause; {s} pressed through EI reached Mutter's grab and was ignored, still paused; pressed on a {s} keyboard, re-armed in {d:.1} ms (physical {d}, ignored {d})", .{
        killswitch.accelerator(&accel_buf, t.rearm), if (t.real) "uinput" else "simulated physical", ms(lifted), stats2[0], stats2[1],
    });
}

const Label = struct { state: []const u8, text: []const u8, visible: bool, reactive: bool, focusable: bool, rect: shell.Box };

fn indicatorControl(t: *T, f: *Fx) void {
    const r = t.r;
    const name = "indicator";
    _ = f;
    if (comptime !extension.has_test_hooks) return r.skip(name, "no test hooks in this build", .{});
    const read = struct {
        fn of(tt: *T) ?Label {
            const v = tt.bus.callTyped(tt.a, tt.peer.dest, shell.object_path, test1.Indicator, .{}, struct { []const u8, []const u8, bool, bool, bool, shell.Box }, 1000) catch return null;
            return .{ .state = v[0], .text = v[1], .visible = v[2], .reactive = v[3], .focusable = v[4], .rect = v[5] };
        }
        fn waitState(tt: *T, want: []const u8, budget_ms: u32) ?Label {
            const until = sock.nowNs() + @as(u64, budget_ms) * std.time.ns_per_ms;
            while (sock.nowNs() < until) {
                if (of(tt)) |l| if (std.mem.eql(u8, l.state, want) and l.visible == !std.mem.eql(u8, want, "hidden")) return l;
                tt.io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
            return null;
        }
    };
    // A full-screen canvas under the label: the top bar would take the
    // click otherwise.
    var cv = Proc.start(t.a, t.io, t.map, "indicator", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "canvas", "--fullscreen" }) orelse return r.fail(name, "the canvas fixture did not start", .{});
    defer cv.stop(t.io);
    _ = layoutOf(&cv, t.a, t.io, 20_000) orelse return r.fail(name, "the canvas wrote no layout within 20 s", .{});
    // Acting: during an action and its linger.
    var run: Running = .{ .t = t, .tool = "hold_key", .args = "{\"text\":\"shift\",\"duration\":0.6}" };
    run.start();
    const acting = read.waitState(t, "acting", 500) orelse {
        run.join();
        return r.fail(name, "no acting label during an action", .{});
    };
    run.join();
    if (acting.reactive or acting.focusable) return r.fail(name, "the label is reactive or focusable", .{});
    if (!std.mem.eql(u8, acting.text, core.indicator.acting_label)) return r.fail(name, "acting label \"{s}\"", .{acting.text});
    const lc = acting.rect;
    if (lc.w <= 0 or lc.h <= 0) return r.fail(name, "the label has no size ({d}x{d})", .{ lc.w, lc.h });
    const center_x: f64 = @as(f64, @floatFromInt(lc.x)) + @as(f64, @floatFromInt(lc.w)) / 2;
    const center_y: f64 = @as(f64, @floatFromInt(lc.y)) + @as(f64, @floatFromInt(lc.h)) / 2;
    cv.drain(t.a, t.io);
    const s = t.shot(center_x, center_y);
    const click = clickAt(t, "left_click", s);
    if (click.is_error) return r.fail(name, "left_click on the label: {s}", .{click.text});
    const shown = read.of(t) orelse return r.fail(name, "Indicator", .{});
    const got = cv.log.wait(t.a, t.io, 2000, Click{ .button = 1, .control = "canvas" }, Click.is) orelse return r.fail(name, "a click on the label did not reach the window below (label {s} at {d},{d},{d},{d})", .{ shown.state, lc.x, lc.y, lc.w, lc.h });
    // Paused: its own text.
    t.server.control.beginAction();
    _ = t.physicalKey();
    _ = t.waitPaused(true, 500);
    _ = t.server.control.endAction();
    const paused = read.waitState(t, "paused", 500) orelse return r.fail(name, "no paused label", .{});
    if (t.rearmNow()) |why| return r.fail(name, "re-arm: {s}", .{why});
    _ = read.waitState(t, "hidden", 3000) orelse return r.fail(name, "the label did not hide after the linger", .{});
    r.ok(name, "St.Label in uiGroup, not reactive, not focusable: \"{s}\" while acting at {d},{d},{d},{d}; a left_click on its centre reached the canvas below at ({d:.0}, {d:.0}); \"{s}\" while paused; hidden after the linger", .{ acting.text, lc.x, lc.y, lc.w, lc.h, num(got.get("x")), num(got.get("y")), paused.text });
}

// ---------------------------------------------------------------- extension, lock

fn extensionLost(t: *T) void {
    const r = t.r;
    const name = "extension-lost";
    var p = Proc.start(t.a, t.io, t.map, "lost", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail(name, "the fixture did not start", .{});
    defer p.stop(t.io);
    _ = layoutOf(&p, t.a, t.io, 20_000) orelse return r.fail(name, "the fixture wrote no layout", .{});
    p.drain(t.a, t.io);
    var run: Running = .{ .t = t, .tool = "hold_key", .args = "{\"text\":\"shift\",\"duration\":3}" };
    run.start();
    _ = p.log.wait(t.a, t.io, 2000, ShiftEv{ .pressed = true }, ShiftEv.is) orelse {
        run.join();
        return r.fail(name, "hold_key never pressed Shift: {s}", .{run.answer.text});
    };
    const t0 = sock.nowNs();
    _ = t.bus.callTyped(t.a, "org.gnome.Shell", "/org/gnome/Shell", exts.DisableExtension, .{@as([]const u8, extension.uuid)}, struct { bool }, 2000) catch |e| {
        run.join();
        return r.fail(name, "DisableExtension: {t} {s}", .{ e, t.bus.errorText() });
    };
    const up = p.log.wait(t.a, t.io, 2000, ShiftEv{ .pressed = false }, ShiftEv.is);
    run.join();
    defer _ = t.bus.callTyped(t.a, "org.gnome.Shell", "/org/gnome/Shell", exts.EnableExtension, .{@as([]const u8, extension.uuid)}, struct { bool }, 2000) catch {};
    const u = up orelse return r.fail(name, "Shift stayed held after the extension went", .{});
    const took = @as(u64, @intFromFloat(@max(0, num(u.get("mono_ns"))))) -| t0;
    if (took >= 50 * std.time.ns_per_ms) return r.fail(name, "Shift released {d:.1} ms after DisableExtension, budget 50 ms", .{ms(took)});
    if (!t.server.control.isPaused()) return r.fail(name, "the server did not pause when the extension went", .{});
    const refused = t.tool("left_click", "{}");
    const p1 = @import("../detect.zig").no_kill_switch;
    if (!refused.is_error or !std.mem.eql(u8, refused.text, p1)) return r.fail(name, "an input action without the extension: {s}", .{refused.text});
    _ = t.bus.callTyped(t.a, "org.gnome.Shell", "/org/gnome/Shell", exts.EnableExtension, .{@as([]const u8, extension.uuid)}, struct { bool }, 2000) catch |e| return r.fail(name, "EnableExtension: {t} {s}", .{ e, t.bus.errorText() });
    const ks = t.backend.kill.?;
    if (!ks.waitArmed(5000)) return r.fail(name, "the kill switch did not subscribe again within 5 s of EnableExtension", .{});
    // The extension came back under a new name owner.
    var owner_len: usize = 0;
    var owner_buf: [64]u8 = undefined;
    if (shell.probe(t.a, t.bus, &owner_buf, &owner_len) != .ready) return r.fail(name, "extension not ready after EnableExtension", .{});
    const dest = t.a.dupe(u8, owner_buf[0..owner_len]) catch return;
    t.peer.dest = dest;
    const still = t.tool("left_click", "{}");
    if (!still.is_error or !std.mem.eql(u8, still.text, core.control.paused_message)) return r.fail(name, "back, before the re-arm: {s}", .{still.text});
    if (t.rearmNow()) |why| return r.fail(name, "re-arm: {s}", .{why});
    r.ok(name, "DisableExtension during hold_key: Shift released {d:.2} ms later (budget 50), the server paused, input answered the P1 refusal; once enabled again, still paused until the physical shortcut", .{ms(took)});
}

fn locked(t: *T) void {
    const r = t.r;
    const name = "locked";
    var p = Proc.start(t.a, t.io, t.map, "locked", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail(name, "the fixture did not start", .{});
    defer p.stop(t.io);
    _ = layoutOf(&p, t.a, t.io, 20_000) orelse return r.fail(name, "the fixture wrote no layout", .{});
    p.drain(t.a, t.io);
    var run: Running = .{ .t = t, .tool = "hold_key", .args = "{\"text\":\"shift\",\"duration\":3}" };
    run.start();
    _ = p.log.wait(t.a, t.io, 2000, ShiftEv{ .pressed = true }, ShiftEv.is) orelse {
        run.join();
        return r.fail(name, "hold_key never pressed Shift: {s}", .{run.answer.text});
    };
    // The lock screen takes the keyboard focus: the fixture sees no key
    // release, so the release is read where it leaves, the server's EI
    // state, polled while Lock runs.
    const Poll = struct {
        in: *gnome_input.Input,
        t0: u64,
        released: std.atomic.Value(u64) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        fn loop(pl: *@This()) void {
            while (!pl.stop.load(.acquire)) {
                if (!pl.in.holding()) {
                    pl.released.store(sock.nowNs() - pl.t0, .release);
                    return;
                }
                std.Thread.yield() catch {};
            }
        }
    };
    var poll: Poll = .{ .in = t.backend.input.?, .t0 = sock.nowNs() };
    const poller = std.Thread.spawn(.{}, Poll.loop, .{&poll}) catch return;
    _ = t.bus.callTyped(t.a, killswitch.saver_name, killswitch.saver_path, saver.Lock, .{}, struct {}, 5000) catch |e| {
        poll.stop.store(true, .release);
        poller.join();
        run.join();
        return r.fail(name, "ScreenSaver.Lock: {t} {s} (A30)", .{ e, t.bus.errorText() });
    };
    const wait_until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (poll.released.load(.acquire) == 0 and sock.nowNs() < wait_until) t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    poll.stop.store(true, .release);
    poller.join();
    run.join();
    const took = poll.released.load(.acquire);
    if (took == 0) return r.fail(name, "Shift still counted held 2 s after the lock", .{});
    // The shield reports itself active once the lock screen is shown.
    var active: struct { bool } = .{false};
    const active_until = sock.nowNs() + 3 * std.time.ns_per_s;
    while (!active[0] and sock.nowNs() < active_until) {
        active = t.bus.callTyped(t.a, killswitch.saver_name, killswitch.saver_path, saver.GetActive, .{}, struct { bool }, 1000) catch .{false};
        if (!active[0]) t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    if (!active[0]) return r.fail(name, "GetActive is false after Lock", .{});
    const ks = t.backend.kill.?;
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (!ks.locked.load(.acquire) and sock.nowNs() < until) t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    p.drain(t.a, t.io);
    const click = t.tool("left_click", "{}");
    const key = t.tool("key", "{\"text\":\"a\"}");
    const shot = t.tool("screenshot", "{}");
    for ([_]gs.Answer{ click, key, shot }) |ans| if (!ans.is_error or !std.mem.eql(u8, ans.text, Linux.locked_text))
        return r.fail(name, "an action on the locked screen: {s}", .{ans.text});
    const Any = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "key") or isEvent(o, "click");
        }
    };
    if (p.log.wait(t.a, t.io, 300, {}, Any.is)) |_| return r.fail(name, "input reached the fixture on a locked screen", .{});
    r.ok(name, "org.gnome.ScreenSaver.Lock on the Shell's screen shield with the bench's fake GDM: GetActive true (A30 lock validated), the unlock-dialog mode disabled the extension; Shift held by hold_key released through EI {d:.2} ms after Lock was called{s} (the lock screen takes the focus: the fixture sees no release); left_click, key and screenshot refused (\"{s}\"), nothing reached the fixture", .{ ms(took), if (took >= 50 * std.time.ns_per_ms) " (OVER the 50 ms budget)" else " (budget 50)", Linux.locked_text });
    if (took >= 50 * std.time.ns_per_ms) r.fail(name, "release after the lock took {d:.1} ms, budget 50 ms", .{ms(took)});
}
