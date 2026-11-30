//! `neo-compute selftest --background` under GNOME (EP-026): the proof that
//! every background action reaches its target and takes nothing from the
//! user.
//!
//!   zig build session -- gnome selftest --background
//!
//! A full-screen decoy of another process (`gtk_fixture.py --role decoy
//! --animate`, a strip repainted at every frame) holds the focus, as a user
//! working in their application, and the GTK fixture sits under it. A
//! RemoteDesktop session of the selftest's own plays that user: it presses
//! F15 in the decoy every 250 ms. A witness reads through the extension,
//! every 50 ms, the focused window, the pointer, the changes of the
//! clipboard's owner, and the switches of Mutter's last input device to a
//! virtual device other than the user's (US-083's classification): input
//! someone else injected. A key other than F15 in the decoy's log is a
//! violation too. A control that sees one fails with the sample before and
//! after it.
//!
//! - US-100: `bg-setup`, `bg-must-catch` (an injected click the witness
//!   must catch), `bg-loop` (1,000 actions on the covered fixture, each
//!   effect in its log, 0 violation).
//! - US-102: `bg-target`, `bg-occluded`, `bg-settle` (budget `bg-settle`),
//!   `bg-target-closed`.
//! - US-101: `bg-guard-restore`, `bg-guard-user`, `bg-guard-late`,
//!   `bg-guard-token` (a notification of the target clicked during the
//!   action: the user's click leaves it in front, an injected one does
//!   not), `bg-restore`, `bg-launch`.
//! - US-103: `bg-capture` (budget `bg-capture` in ReleaseFast),
//!   `bg-capture-frozen`, `bg-capture-password`.
//! - US-104: `bg-indicator`, `bg-kill-ignore`, `bg-kill-injected`,
//!   `bg-kill-toggle`.
//!
//! The physical gestures are the extension's simulated ones (P12): a
//! build without test hooks skips every control.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const core = @import("core");
const display = core.display;
const keys = core.keys;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const xkb = @import("../wire/xkb.zig");
const shell = @import("shell.zig");
const extension = @import("extension.zig");
const gnome_input = @import("input.zig");
const Injector = @import("injector.zig").Injector;
const selftest = @import("../selftest.zig");
const gs = @import("selftest_gnome.zig");
const sc = @import("selftest_capture.zig");
const ax = @import("../atspi/selftest_atspi.zig");
const launch_selftest = @import("../common/selftest_launch.zig");
const Linux = @import("../../linux.zig").Linux;
const Report = selftest.Report;
const FixtureLog = selftest.FixtureLog;
const num = selftest.num;
const isEvent = selftest.isEvent;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Server = gs.Server;
const Proc = sc.Proc;
const argsOf = sc.argsOf;
const test1 = dbus.ifaces.org_neocompute_Shell1_Test;

const names = [_][]const u8{
    "bg-setup",         "bg-must-catch",  "bg-target",         "bg-occluded",         "bg-settle",    "bg-loop",
    "bg-guard-restore", "bg-guard-user",  "bg-guard-late",     "bg-guard-token",      "bg-restore",   "bg-launch",
    "bg-target-closed", "bg-capture",     "bg-capture-frozen", "bg-capture-password", "bg-indicator", "bg-kill-ignore",
    "bg-kill-injected", "bg-kill-toggle",
};

const target_title = "Fixture neo-compute";
const decoy_title = "Leurre neo-compute";
const opened_title = "Fenêtre ouverte neo-compute";
/// F15 (KEY_F15, evdev 185) as the decoy's log names it: XKB code 193.
const f15_code = gnome_input.quiet_key + 8;
/// Escape, evdev 1.
const esc_code = 1 + 8;
/// Actions of `bg-loop` (PRD, US-100).
const loop_actions = 1000;
/// Budgets of the PRD background (src/core/bench.zig): settling of an
/// action without effect, the restoration of the foreground.
const settle_budget_ms = 150;
const restore_budget_ms = 200;
const capture_budget_ms = 60;
const toggle_budget_ms = 100;

pub fn run(gpa: Allocator, io: std.Io, env: *const Environ.Map, log: *std.Io.Writer) !?[]const u8 {
    var r: Report = .{ .log = log };
    {
        var backend: Linux = .initSession(gpa, io, env);
        defer backend.deinit();
        backend.writeCapabilities(log) catch {};
    }
    const family = env.get("NC_SESSION") orelse "";
    if (std.mem.eql(u8, family, "kde")) return @import("../kde/selftest_kde_background.zig").run(gpa, io, env, log, false);
    if (std.mem.eql(u8, family, "kde-vm") and @import("input_probe.zig").inVmBench()) return @import("../kde/selftest_kde_background.zig").run(gpa, io, env, log, true);
    if (!std.mem.eql(u8, family, "gnome")) {
        r.fail("platform", "the background selftest runs in a gnome test session of tools/linux-session (zig build session -- gnome selftest --background); NC_SESSION is `{s}`", .{family});
        return r.failed;
    }
    if (std.mem.indexOf(u8, env.get("XDG_RUNTIME_DIR") orelse "", "/nc-") == null) {
        r.fail("platform", "XDG_RUNTIME_DIR is not a test session's: refused", .{});
        return r.failed;
    }
    log.print("selftest: session gnome, background mode\n", .{}) catch {};
    if (comptime !extension.has_test_hooks) {
        for (names) |n| r.skip(n, "built with -Dtest-hooks=false: no simulated gesture", .{});
        return r.failed;
    }
    if (!gs.extensionControl(&r, gpa, io, env)) {
        for (names) |n| r.skip(n, "no extension", .{});
        return r.failed;
    }
    controls(&r, gpa, io, env);
    return r.failed;
}

// ---------------------------------------------------------------- witness

/// What the witness reads of the session through the extension.
const Sample = struct {
    focus: u64 = 0,
    x: i32 = 0,
    y: i32 = 0,
    clipboard: u32 = 0,
    foreign: u32 = 0,
    device_buf: [64]u8 = undefined,
    device_len: usize = 0,
    at_ns: u64 = 0,

    fn device(s: *const Sample) []const u8 {
        return s.device_buf[0..s.device_len];
    }

    fn differs(s: Sample, base: Sample) ?[]const u8 {
        if (s.focus != base.focus) return "focused window";
        if (s.x != base.x or s.y != base.y) return "pointer";
        if (s.clipboard != base.clipboard) return "clipboard owner";
        if (s.foreign != base.foreign) return "injected input";
        return null;
    }

    pub fn format(s: Sample, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("[focus {d}, pointer ({d}, {d}), clipboard changes {d}, injected switches {d}{s}{s}]", .{ s.focus, s.x, s.y, s.clipboard, s.foreign, if (s.device_len > 0) " last " else "", s.device() });
    }
};

const Violation = struct { what: []const u8, before: Sample, after: Sample };

/// A thread with a session bus connection of its own, sampling every
/// 50 ms against the base `begin` took.
const Witness = struct {
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    owner_buf: [64]u8 = undefined,
    owner_len: usize = 0,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,
    want_base: bool = false,
    base: ?Sample = null,
    last: Sample = .{},
    count: u64 = 0,
    failures: u32 = 0,
    violation: ?Violation = null,
    /// The decoy's log, read for keys other than F15.
    decoy: *FixtureLog,
    decoy_from: usize = 0,

    fn start(w: *Witness) !void {
        w.thread = try std.Thread.spawn(.{}, loop, .{w});
    }

    fn deinit(w: *Witness) void {
        w.stop.store(true, .release);
        if (w.thread) |t| t.join();
        w.thread = null;
    }

    fn read(a: Allocator, p: shell.Peer) ?Sample {
        const v = p.c.callTyped(a, p.dest, shell.object_path, test1.Witness, .{}, struct { u64, i32, i32, u32, u32, []const u8 }, 1000) catch return null;
        var s: Sample = .{ .focus = v[0], .x = v[1], .y = v[2], .clipboard = v[3], .foreign = v[4], .at_ns = sock.nowNs() };
        s.device_len = @min(v[5].len, s.device_buf.len);
        @memcpy(s.device_buf[0..s.device_len], v[5][0..s.device_len]);
        return s;
    }

    fn loop(w: *Witness) void {
        var bus = dbus.Connection.session(w.gpa, w.map, 1000) catch return;
        defer bus.deinit();
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        const p: shell.Peer = .{ .c = &bus, .dest = w.owner_buf[0..w.owner_len] };
        var next = sock.nowNs();
        while (!w.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const s = read(arena.allocator(), p);
            w.lock.lockUncancelable(w.io);
            if (s) |got| {
                if (w.want_base) {
                    w.base = got;
                    w.want_base = false;
                } else if (w.base) |b| if (w.violation == null) if (got.differs(b)) |what| {
                    w.violation = .{ .what = what, .before = w.last, .after = got };
                };
                w.last = got;
                w.count += 1;
            } else w.failures += 1;
            w.lock.unlock(w.io);
            next += 50 * std.time.ns_per_ms;
            const now = sock.nowNs();
            if (next > now) w.io.sleep(.fromNanoseconds(@intCast(next - now)), .awake) catch {} else next = now;
        }
    }

    /// Takes the session's state as the base; false when no sample came.
    fn begin(w: *Witness, a: Allocator) bool {
        w.lock.lockUncancelable(w.io);
        w.want_base = true;
        w.base = null;
        w.violation = null;
        w.lock.unlock(w.io);
        w.decoy_from = w.decoy.seen;
        // The decoy's log so far: only what comes from here counts.
        const Any = struct {
            fn is(_: void, _: std.json.ObjectMap) bool {
                return false;
            }
        };
        _ = w.decoy.wait(a, w.io, 1, {}, Any.is);
        w.decoy_from = w.decoy.seen;
        const until = sock.nowNs() + 500 * std.time.ns_per_ms;
        while (sock.nowNs() < until) {
            w.lock.lockUncancelable(w.io);
            const got = w.base != null;
            w.lock.unlock(w.io);
            if (got) return true;
            w.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return false;
    }

    const Verdict = struct { violation: ?Violation, keys: u32, f15: u32, samples: u64, other_key: ?[]const u8 };

    /// What changed since `begin`, after one more sample.
    fn end(w: *Witness, a: Allocator) Verdict {
        w.lock.lockUncancelable(w.io);
        const seen = w.count;
        w.lock.unlock(w.io);
        const until = sock.nowNs() + 300 * std.time.ns_per_ms;
        while (sock.nowNs() < until) {
            w.lock.lockUncancelable(w.io);
            const now = w.count;
            w.lock.unlock(w.io);
            if (now > seen + 1) break;
            w.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        w.lock.lockUncancelable(w.io);
        const v = w.violation;
        const samples = w.count;
        w.base = null;
        w.lock.unlock(w.io);
        // Every key the decoy logged since `begin`.
        var verdict: Verdict = .{ .violation = v, .keys = 0, .f15 = 0, .samples = samples, .other_key = null };
        const Key = struct {
            fn is(_: void, o: std.json.ObjectMap) bool {
                return isEvent(o, "key");
            }
        };
        while (w.decoy.wait(a, w.io, 1, {}, Key.is)) |k| {
            const pressed = k.get("pressed") orelse continue;
            if (pressed != .bool or !pressed.bool) continue;
            verdict.keys += 1;
            if (num(k.get("keycode")) == f15_code) {
                verdict.f15 += 1;
            } else if (verdict.other_key == null) {
                const n = k.get("name");
                verdict.other_key = if (n != null and n.? == .string) a.dupe(u8, n.?.string) catch "?" else "?";
            }
        }
        return verdict;
    }

    /// The witness's verdict as a failure, null when none.
    fn problem(a: Allocator, v: Verdict) ?[]const u8 {
        if (v.violation) |x| return argsOf(a, "{s} changed: before {f}, after {f}", .{ x.what, x.before, x.after });
        if (v.other_key) |k| return argsOf(a, "the decoy received {s}, a key other than F15", .{k});
        return null;
    }
};

// ---------------------------------------------------------------- the user

/// The user at the decoy: a RemoteDesktop session of the selftest's own
/// that presses F15 every 250 ms, and on request Escape, or the re-arm
/// shortcut (pressed, or held).
const User = struct {
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    rearm: keys.Combo,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    presses: std.atomic.Value(u32) = .init(0),
    /// 1 Escape, 2 the shortcut, 3 the shortcut held 1.5 s; the thread
    /// sets it back to 0 once done.
    request: std.atomic.Value(u8) = .init(0),
    /// CLOCK_MONOTONIC when the shortcut's key went down.
    chord_ns: std.atomic.Value(u64) = .init(0),

    fn start(u: *User) !void {
        u.thread = try std.Thread.spawn(.{}, loop, .{u});
    }

    fn deinit(u: *User) void {
        u.stop.store(true, .release);
        if (u.thread) |t| t.join();
        u.thread = null;
    }

    fn loop(u: *User) void {
        var bus = dbus.Connection.session(u.gpa, u.map, 1000) catch return u.failed.store(true, .release);
        defer bus.deinit();
        var why: []const u8 = "";
        var inj = Injector.open(u.gpa, &bus, &why) orelse return u.failed.store(true, .release);
        defer inj.close();
        var lib = xkb.Lib.load(xkb.library_name) orelse return u.failed.store(true, .release);
        defer _ = std.c.dlclose(lib.handle);
        var arena: std.heap.ArenaAllocator = .init(u.gpa);
        defer arena.deinit();
        const km_text = inj.ctx.keymap() orelse return u.failed.store(true, .release);
        const buf = arena.allocator().alloc(u8, km_text.text.len + 1) catch return u.failed.store(true, .release);
        const km = xkb.Keymap.fromString(&lib, km_text.text, buf) orelse return u.failed.store(true, .release);
        defer km.deinit();
        const chord = gnome_input.resolve(km, u.rearm, km_text.group) catch return u.failed.store(true, .release);
        // The first key of a new session is lost (audit 4.1).
        inj.tap(gnome_input.quiet_key) catch {};
        u.ready.store(true, .release);
        var next = sock.nowNs();
        while (!u.stop.load(.acquire)) {
            switch (u.request.load(.acquire)) {
                0 => {},
                1 => {
                    inj.tap(1) catch {};
                    u.request.store(0, .release);
                },
                else => |req| {
                    for (chord.mods[0..chord.mods_len]) |m| {
                        inj.key(m, true) catch {};
                        u.io.sleep(.fromMilliseconds(30), .awake) catch {};
                    }
                    u.chord_ns.store(sock.nowNs(), .release);
                    inj.key(chord.key, true) catch {};
                    u.io.sleep(.fromMilliseconds(if (req == 3) 1500 else 30), .awake) catch {};
                    inj.key(chord.key, false) catch {};
                    var i = chord.mods_len;
                    while (i > 0) {
                        i -= 1;
                        inj.key(chord.mods[i], false) catch {};
                    }
                    u.request.store(0, .release);
                },
            }
            const now = sock.nowNs();
            if (now >= next) {
                inj.tap(gnome_input.quiet_key) catch {};
                _ = u.presses.fetchAdd(1, .acq_rel);
                next = now + 250 * std.time.ns_per_ms;
            }
            u.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }

    /// Asks for `req` and waits until it was pressed.
    fn press(u: *User, req: u8) bool {
        u.request.store(req, .release);
        const until = sock.nowNs() + 5 * std.time.ns_per_s;
        while (u.request.load(.acquire) != 0) {
            if (sock.nowNs() > until) return false;
            u.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
        return true;
    }
};

// ---------------------------------------------------------------- shared state

const B = struct {
    r: *Report,
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    a: Allocator,
    backend: *Linux,
    server: *Server,
    bus: *dbus.Connection,
    peer: shell.Peer,
    witness: *Witness,
    user: *User,
    target: *Proc,
    decoy: *Proc,
    target_h: u64 = 0,
    decoy_h: u64 = 0,
    audit_path: []const u8 = "",

    fn tool(b: *B, name: []const u8, args: []const u8) gs.Answer {
        return gs.call(b.server, b.a, name, args);
    }

    fn image(b: *B, name: []const u8, args: []const u8) gs.Answer {
        return sc.callImage(b.server, b.a, name, args);
    }

    fn sleep(b: *B, ms_: u64) void {
        b.io.sleep(.fromMilliseconds(@intCast(ms_)), .awake) catch {};
    }

    fn windows(b: *B) []const shell.Window {
        return b.backend.gnome.?.windows(b.a) orelse &.{};
    }

    fn win(b: *B, title: []const u8) ?shell.Window {
        for (b.windows()) |w| if (std.mem.eql(u8, w.title, title)) return w;
        return null;
    }

    fn idOf(b: *B, handle: u64) u64 {
        const gnome = @import("desktop.zig");
        return gnome.idOf(b.backend.windows.idOf(handle) orelse return 0) orelse 0;
    }

    fn focused(b: *B) u64 {
        for (b.windows()) |w| if (w.focused) return w.id;
        return 0;
    }

    /// The decoy has the focus again, as the user's window.
    fn front(b: *B) bool {
        const id = b.idOf(b.decoy_h);
        const until = sock.nowNs() + 3 * std.time.ns_per_s;
        while (sock.nowNs() < until) {
            if (b.focused() == id) return true;
            _ = shell.activate(b.a, b.peer, id) catch {};
            b.sleep(50);
        }
        return false;
    }

    /// A simulated gesture of `kind` that gives window `id` the focus; why
    /// it failed, or null.
    fn simulate(b: *B, kind: []const u8, id: u64) ?[]const u8 {
        const v = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.SimulateGesture, .{ kind, id }, struct { bool }, 1000) catch
            return argsOf(b.a, "SimulateGesture: {s} {s}", .{ b.bus.errorName(), b.bus.errorText() });
        if (!v[0]) return argsOf(b.a, "SimulateGesture {s}: the window never had the focus", .{kind});
        return null;
    }

    /// The audit lines written since `from` bytes.
    fn audit(b: *B, from: usize) []const u8 {
        const text = std.Io.Dir.cwd().readFileAlloc(b.io, b.audit_path, b.a, .limited(16 << 20)) catch return "";
        return if (from <= text.len) text[from..] else "";
    }

    fn auditLen(b: *B) usize {
        return b.audit(0).len;
    }
};

/// A tool run on another thread, while the selftest acts as the user.
const Running = struct {
    server: *Server,
    tool: []const u8,
    args: []const u8,
    answer: gs.Answer = .{ .text = "", .is_error = false },
    thread: ?std.Thread = null,

    fn start(r: *Running) void {
        r.thread = std.Thread.spawn(.{}, run_, .{r}) catch null;
    }

    fn run_(r: *Running) void {
        r.answer = gs.call(r.server, std.heap.page_allocator, r.tool, r.args);
    }

    fn join(r: *Running) void {
        if (r.thread) |th| th.join();
        r.thread = null;
    }
};

fn waitBusy(server: *Server, io: std.Io) bool {
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        if (server.control.busy.load(.acquire)) return true;
        io.sleep(.fromMicroseconds(200), .awake) catch {};
    }
    return false;
}

fn pythonExe(a: Allocator) []const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink("/usr/bin/python3", &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return "python3";
    return a.dupe(u8, std.fs.path.basename(buf[0..n])) catch "python3";
}

fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var bus = dbus.Connection.session(gpa, map, 1000) catch |e| return r.fail("bg-setup", "session bus: {t}", .{e});
    defer bus.deinit();
    var owner_buf: [64]u8 = undefined;
    var owner_len: usize = 0;
    if (shell.probe(a, &bus, &owner_buf, &owner_len) != .ready) return r.fail("bg-setup", "extension not ready", .{});
    const peer: shell.Peer = .{ .c = &bus, .dest = owner_buf[0..owner_len] };

    // The fixtures are Python processes started from the launcher, whose
    // cgroup is the terminal's: the built-in rules put them in `click`.
    // Arthur grants them `full`, as policy.json would.
    const py = pythonExe(a);
    const rules = a.dupe(core.policy.Rule, &.{ .{ .exe = py, .level = .full }, .{ .exe = "python3", .level = .full } }) catch return;
    const pol: core.policy.Policy = .{ .builtin = Linux.policy_rules, .rules = rules };
    const rt = map.get("XDG_RUNTIME_DIR").?;
    const audit_dir = std.fmt.allocPrint(a, "{s}/nc-selftest-bg-audit", .{rt}) catch return;
    std.Io.Dir.cwd().deleteTree(io, audit_dir) catch {};
    var audit = core.audit.Audit.open(io, audit_dir) catch |e| return r.fail("bg-setup", "audit log {s}: {t}", .{ audit_dir, e });
    defer audit.deinit();

    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    var server: Server = .init(gpa, io, &backend, .{ .policy = &pol, .mode = .background, .audit = &audit });
    defer server.deinit();
    const rearm = backend.defaultRearm();
    server.options.rearm = rearm;
    backend.startIndicator(&server.control, rearm);
    backend.startKillSwitch(&server.control, rearm);
    const ks = backend.kill orelse return r.fail("bg-setup", "the kill switch did not start", .{});
    if (!ks.waitArmed(3000)) return r.fail("bg-setup", "the kill switch did not subscribe to the extension within 3 s", .{});

    // The target first, then the decoy over it: the decoy takes the focus.
    var target = Proc.start(a, io, map, "bg-target", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail("bg-setup", "the GTK fixture did not start", .{});
    defer target.stop(io);
    const target_h = gs.handleOf(&backend, a, io, target_title) orelse return r.fail("bg-setup", "the fixture's window did not show", .{});
    var decoy = Proc.start(a, io, map, "bg-decoy", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen", "--animate" }) orelse return r.fail("bg-setup", "the decoy did not start", .{});
    defer decoy.stop(io);
    const decoy_h = gs.handleOf(&backend, a, io, decoy_title) orelse return r.fail("bg-setup", "the decoy's window did not show", .{});

    var witness: Witness = .{ .gpa = gpa, .io = io, .map = map, .decoy = &decoy.log };
    @memcpy(witness.owner_buf[0..owner_len], owner_buf[0..owner_len]);
    witness.owner_len = owner_len;
    var user: User = .{ .gpa = gpa, .io = io, .map = map, .rearm = rearm };
    var b: B = .{ .r = r, .gpa = gpa, .io = io, .map = map, .a = a, .backend = &backend, .server = &server, .bus = &bus, .peer = peer, .witness = &witness, .user = &user, .target = &target, .decoy = &decoy, .target_h = target_h, .decoy_h = decoy_h, .audit_path = std.fs.path.join(a, &.{ audit_dir, "audit.jsonl" }) catch return };
    if (!setupControl(&b)) return;
    defer witness.deinit();
    defer user.deinit();

    mustCatchControl(&b);
    targetControl(&b);
    occludedControl(&b);
    settleControl(&b);
    loopControl(&b);
    guardRestoreControl(&b);
    guardUserControl(&b);
    guardLateControl(&b);
    guardTokenControl(&b);
    restoreControl(&b);
    launchControl(&b);
    targetClosedControl(&b);
    captureControls(&b);
    indicatorControl(&b);
    killIgnoreControl(&b);
    killInjectedControl(&b);
    killToggleControl(&b);
}

// ---------------------------------------------------------------- US-100

fn setupControl(b: *B) bool {
    const name = "bg-setup";
    if (!b.front()) {
        b.r.fail(name, "the decoy never took the focus", .{});
        return false;
    }
    const target = b.win(target_title) orelse {
        b.r.fail(name, "no fixture window", .{});
        return false;
    };
    const decoy = b.win(decoy_title) orelse {
        b.r.fail(name, "no decoy window", .{});
        return false;
    };
    if (target.pid == decoy.pid) {
        b.r.fail(name, "the decoy and the fixture are one process ({d})", .{target.pid});
        return false;
    }
    b.user.start() catch {
        b.r.fail(name, "the user's thread did not start", .{});
        return false;
    };
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (!b.user.ready.load(.acquire)) {
        if (b.user.failed.load(.acquire) or sock.nowNs() > until) {
            b.r.fail(name, "the user's RemoteDesktop session did not open", .{});
            return false;
        }
        b.sleep(10);
    }
    // Two F15 presses read by the decoy: its EI keyboard is Mutter's last
    // input device, the one the witness names the user's.
    const F15 = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "key") and num(o.get("keycode")) == f15_code;
        }
    };
    var log = b.decoy.log;
    _ = log.wait(b.a, b.io, 3000, {}, F15.is) orelse {
        b.r.fail(name, "the decoy read no F15 within 3 s", .{});
        return false;
    };
    _ = log.wait(b.a, b.io, 1000, {}, F15.is) orelse {
        b.r.fail(name, "the decoy read one F15 only", .{});
        return false;
    };
    const mark = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.WitnessMark, .{}, struct { []const u8 }, 1000) catch {
        b.r.fail(name, "WitnessMark: {s} {s}", .{ b.bus.errorName(), b.bus.errorText() });
        return false;
    };
    if (mark[0].len == 0) {
        b.r.fail(name, "no last input device to name the user's", .{});
        return false;
    }
    b.witness.start() catch {
        b.r.fail(name, "the witness did not start", .{});
        return false;
    };
    if (!b.witness.begin(b.a)) {
        b.r.fail(name, "the witness read nothing from the extension", .{});
        return false;
    }
    const s0 = b.witness.count;
    const t0 = sock.nowNs();
    b.sleep(1000);
    const v = b.witness.end(b.a);
    const period = @as(f64, @floatFromInt(sock.nowNs() - t0)) / @as(f64, @floatFromInt(@max(v.samples - s0, 1))) / std.time.ns_per_ms;
    if (Witness.problem(b.a, v)) |why| {
        b.r.fail(name, "at rest: {s}", .{why});
        return false;
    }
    if (period > 60) {
        b.r.fail(name, "the witness sampled every {d:.1} ms, not 50", .{period});
        return false;
    }
    // The fixture under the decoy, never active.
    const tree = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{b.target_h}));
    if (tree.is_error or std.mem.indexOf(u8, std.mem.sliceTo(tree.text, '\n'), "{occluded}") == null) {
        b.r.fail(name, "the fixture is not covered by the decoy: {s}", .{std.mem.sliceTo(tree.text, '\n')});
        return false;
    }
    b.r.ok(name, "decoy pid {d} in front, fixture pid {d} under it ({{occluded}}); the user's session (device `{s}`) pressed F15 {d} times in 1 s, the decoy read {d}; witness sample every {d:.1} ms", .{ decoy.pid, target.pid, mark[0], v.f15, v.keys, period });
    return true;
}

fn mustCatchControl(b: *B) void {
    const name = "bg-must-catch";
    if (!b.witness.begin(b.a)) return b.r.fail(name, "the witness read nothing", .{});
    // An intrusive action: a click injected by another RemoteDesktop
    // session than the user's, as a server that sends real input would.
    {
        var why: []const u8 = "";
        var inj = Injector.open(b.gpa, b.bus, &why) orelse return b.r.fail(name, "EI: {s}", .{why});
        defer inj.close();
        const d = b.win(decoy_title) orelse return b.r.fail(name, "no decoy", .{});
        const x: f32 = @floatFromInt(d.frame.x + @divTrunc(d.frame.w, 3));
        const y: f32 = @floatFromInt(d.frame.y + @divTrunc(d.frame.h, 2));
        inj.moveTo(x, y) catch {};
        b.sleep(30);
        for ([_]bool{ true, false }) |press| {
            inj.ctx.button(inj.abs, 0x110, press) catch {};
            inj.ctx.frame(inj.abs, @import("../wire/ei.zig").Context.nowUs()) catch {};
        }
        b.sleep(200);
    }
    const v = b.witness.end(b.a);
    const caught = v.violation orelse return b.r.fail(name, "an injected click went unseen: {d} samples, no change", .{v.samples});
    b.r.ok(name, "the injected click was caught: {s} changed, before {f}, after {f}", .{ caught.what, caught.before, caught.after });
    // The pointer stays where the click left it: the next base takes it.
    _ = b.front();
}

// ---------------------------------------------------------------- US-102

fn targetControl(b: *B) void {
    const name = "bg-target";
    _ = b.front();
    if (!b.witness.begin(b.a)) return b.r.fail(name, "the witness read nothing", .{});
    // Named once, the fixture becomes the session's target.
    const named = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{b.target_h}));
    if (named.is_error) return b.r.fail(name, "ui_tree window: {s}", .{named.text});
    const tree = b.tool("ui_tree", "{}");
    const find = b.tool("ui_find", "{\"query\":\"role:button Bouton\"}");
    const v = b.witness.end(b.a);
    if (tree.is_error) return b.r.fail(name, "ui_tree without window: {s}", .{tree.text});
    const head = std.mem.sliceTo(tree.text, '\n');
    const want = argsOf(b.a, "window=0x{x}", .{b.target_h});
    if (std.mem.indexOf(u8, head, want) == null or ax.lineOf(tree.text, "button", "Bouton") == null)
        return b.r.fail(name, "ui_tree without window read another window than the target 0x{x}: {s}", .{ b.target_h, head });
    if (find.is_error or ax.lineOf(find.text, "button", "Bouton") == null) return b.r.fail(name, "ui_find without window: {s}", .{find.text});
    if (Witness.problem(b.a, v)) |why| return b.r.fail(name, "{s}", .{why});
    b.r.ok(name, "without window, ui_tree and ui_find read the target 0x{x} ({s}), never the decoy 0x{x} in front: {s}", .{ b.target_h, target_title, b.decoy_h, head });
}

fn occludedHead(b: *B) ?bool {
    const tree = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{b.target_h}));
    if (tree.is_error) return null;
    return std.mem.indexOf(u8, std.mem.sliceTo(tree.text, '\n'), "{occluded}") != null;
}

fn occludedControl(b: *B) void {
    const name = "bg-occluded";
    const g = &b.backend.gnome.?;
    const decoy_id = b.idOf(b.decoy_h);
    const target = b.win(target_title) orelse return b.r.fail(name, "no fixture window", .{});
    // Covered by the full-screen decoy.
    const covered = occludedHead(b) orelse return b.r.fail(name, "ui_tree failed", .{});
    if (!covered) return b.r.fail(name, "the fixture under the full-screen decoy is not {{occluded}}", .{});
    // The decoy minimized: the fixture in view.
    _ = g.setState(decoy_id, "minimized");
    b.sleep(300);
    const in_view = occludedHead(b) orelse return b.r.fail(name, "ui_tree failed", .{});
    // A cover of the fixture's size, 16 px of the fixture left in view,
    // then the whole of it covered.
    var cover = Proc.start(b.a, b.io, b.map, "bg-cover", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--app-id", "org.neocompute.Cover" }) orelse return b.r.fail(name, "the cover did not start", .{});
    defer cover.stop(b.io);
    var cover_id: u64 = 0;
    const until = sock.nowNs() + 20 * std.time.ns_per_s;
    while (cover_id == 0 and sock.nowNs() < until) {
        for (b.windows()) |w| if (std.mem.eql(u8, w.title, decoy_title) and w.id != decoy_id) {
            cover_id = w.id;
        };
        if (cover_id == 0) b.sleep(50);
    }
    if (cover_id == 0) return b.r.fail(name, "the cover's window did not show", .{});
    b.sleep(300);
    const f = target.frame;
    _ = g.place(cover_id, .{ .x = f.x + 16, .y = f.y, .w = f.w, .h = f.h });
    b.sleep(300);
    const strip = occludedHead(b) orelse return b.r.fail(name, "ui_tree failed", .{});
    _ = g.place(cover_id, .{ .x = f.x - 20, .y = f.y - 20, .w = f.w + 40, .h = f.h + 40 });
    b.sleep(300);
    const whole = occludedHead(b) orelse return b.r.fail(name, "ui_tree failed", .{});
    var placed: shell.Box = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    for (b.windows()) |w| if (w.id == cover_id) {
        placed = w.frame;
    };
    cover.stop(b.io);
    _ = g.setState(decoy_id, "normal");
    _ = b.front();
    b.sleep(300);
    const again = occludedHead(b) orelse return b.r.fail(name, "ui_tree failed", .{});
    if (in_view) return b.r.fail(name, "the fixture in view (decoy minimized) is {{occluded}}", .{});
    if (strip) return b.r.fail(name, "a 16 px strip of the fixture in view, it is still {{occluded}}", .{});
    if (!whole) return b.r.fail(name, "the fixture under a cover larger than it is not {{occluded}} (cover {any}, fixture {any})", .{ placed, f });
    if (!again) return b.r.fail(name, "the fixture under the decoy again is not {{occluded}}", .{});
    b.r.ok(name, "{{occluded}} under the full-screen decoy, gone with the decoy minimized and with a 16 px strip in view, back under a larger cover and under the decoy (stacking and frames of the extension)", .{});
}

/// "settled in N ms" of a result, else null.
fn settledMs(text: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, text, "settled in ") orelse return null;
    var it = std.mem.tokenizeScalar(u8, text[at + "settled in ".len ..], ' ');
    return std.fmt.parseInt(u32, it.next() orelse return null, 10) catch null;
}

fn settleControl(b: *B) void {
    const name = "bg-settle";
    _ = b.front();
    const button = ax.idIn(b.server, b.a, b.target_h, "role:button Bouton", "button", "Bouton") orelse return b.r.fail(name, "no id for the button", .{});
    if (!b.witness.begin(b.a)) return b.r.fail(name, "the witness read nothing", .{});
    // An action without an effect AT-SPI reports, under a decoy that
    // repaints at every frame: settling reads the target's events, never
    // the screen.
    var settle_ms: [20]u32 = undefined;
    for (&settle_ms) |*s| {
        const got = b.tool("ui_act", argsOf(b.a, "{{\"id\":\"{s}\",\"action\":\"invoke\"}}", .{button}));
        if (got.is_error) return b.r.fail(name, "ui_act invoke: {s}", .{got.text});
        s.* = settledMs(got.text) orelse return b.r.fail(name, "no settling in {s}", .{std.mem.sliceTo(got.text, '\n')});
    }
    const v = b.witness.end(b.a);
    if (Witness.problem(b.a, v)) |why| return b.r.fail(name, "{s}", .{why});
    std.mem.sort(u32, &settle_ms, {}, std.sort.asc(u32));
    const p95 = settle_ms[@min(settle_ms.len - 1, (settle_ms.len * 95 + 99) / 100 - 1)];
    if (p95 >= settle_budget_ms) return b.r.fail(name, "settling p95 {d} ms, budget {d} ms", .{ p95, settle_budget_ms });
    b.r.ok(name, "20 invokes without an AT-SPI effect under the animated decoy: settled p50 {d} ms, p95 {d} ms (budget {d}); the session unchanged", .{ settle_ms[10], p95, settle_budget_ms });
}

fn loopControl(b: *B) void {
    const name = "bg-loop";
    _ = b.front();
    // GTK 4 delays a button's click 250 ms and drops an activation that
    // comes before it (`gtk_real_button_activate`): the loop's actions are
    // those whose effects never merge.
    const entry = ax.idIn(b.server, b.a, b.target_h, "role:edit Texte", "edit", "Texte") orelse return b.r.fail(name, "no id for the entry", .{});
    const slider = ax.idIn(b.server, b.a, b.target_h, "role:slider", "slider", "Curseur") orelse return b.r.fail(name, "no id for the slider", .{});
    const list = ax.idIn(b.server, b.a, b.target_h, "role:list Liste", "list", "Liste") orelse return b.r.fail(name, "no id for the list", .{});
    // What the fixture logged so far does not count.
    var log = b.target.log;
    const Any = struct {
        fn is(_: void, _: std.json.ObjectMap) bool {
            return false;
        }
    };
    _ = log.wait(b.a, b.io, 1, {}, Any.is);
    if (!b.witness.begin(b.a)) return b.r.fail(name, "the witness read nothing", .{});
    var times: [loop_actions]u64 = undefined;
    var scratch: std.heap.ArenaAllocator = .init(b.gpa);
    defer scratch.deinit();
    for (0..loop_actions) |i| {
        _ = scratch.reset(.retain_capacity);
        const sa = scratch.allocator();
        const args = switch (i % 3) {
            0 => argsOf(sa, "{{\"id\":\"{s}\",\"action\":\"set_value\",\"value\":\"bg-{d}\",\"observe\":\"none\"}}", .{ entry, i }),
            1 => argsOf(sa, "{{\"id\":\"{s}\",\"action\":\"set_value\",\"value\":\"{d}\",\"observe\":\"none\"}}", .{ slider, i % 100 }),
            else => argsOf(sa, "{{\"id\":\"{s}\",\"action\":\"select\",\"value\":\"Entrée {d}\",\"observe\":\"none\"}}", .{ list, 2 + (i / 3) % 2 }),
        };
        const t0 = sock.nowNs();
        const got = gs.call(b.server, sa, "ui_act", args);
        times[i] = sock.nowNs() - t0;
        if (got.is_error) return b.r.fail(name, "action {d}: {s}", .{ i, got.text });
    }
    const v = b.witness.end(b.a);
    // Each action's effect, read in the fixture's log.
    var texts: u32 = 0;
    var values: u32 = 0;
    var rows: u32 = 0;
    const want_texts = (loop_actions + 2) / 3;
    const want_values = (loop_actions + 1) / 3;
    const want_rows = loop_actions / 3;
    const Effect = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "text") or isEvent(o, "value");
        }
    };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const until = sock.nowNs() + 10 * std.time.ns_per_s;
    while (sock.nowNs() < until and (texts < want_texts or values < want_values or rows < want_rows)) {
        const e = log.wait(b.a, b.io, 200, {}, Effect.is) orelse continue;
        const control = e.get("control") orelse continue;
        if (control != .string) continue;
        if (isEvent(e, "text") and std.mem.eql(u8, control.string, "entry")) {
            // GTK may write a set text in two steps: each value once.
            const val = e.get("value") orelse continue;
            if (val != .string or !std.mem.startsWith(u8, val.string, "bg-")) continue;
            const got = seen.getOrPut(b.a, val.string) catch continue;
            if (!got.found_existing) texts += 1;
        }
        if (isEvent(e, "value") and std.mem.eql(u8, control.string, "slider")) values += 1;
        if (isEvent(e, "value") and std.mem.eql(u8, control.string, "list")) rows += 1;
    }
    if (Witness.problem(b.a, v)) |why| return b.r.fail(name, "{s}", .{why});
    // The server never opened an input session: nothing it could inject.
    if (b.backend.input) |in| if (in.opened > 0) return b.r.fail(name, "the server opened {d} RemoteDesktop input sessions in background mode", .{in.opened});
    if (texts < want_texts or values < want_values or rows < want_rows) return b.r.fail(name, "effects in the fixture's log: {d} texts of {d}, {d} slider values of {d}, {d} list rows of {d}", .{ texts, want_texts, values, want_values, rows, want_rows });
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    b.r.ok(name, "{d} actions (set_value of the entry and of the slider, select of a list row) on the covered fixture, each effect logged ({d} texts, {d} slider values, {d} rows); 0 change of focus, pointer or clipboard and 0 injected switch over {d} samples, 0 input session of the server, the decoy read {d} keys, all F15; action p50 {d:.1} ms p95 {d:.1} ms ({s})", .{
        loop_actions, texts, values, rows, v.samples, v.keys, gs.ms(gs.percentile(&times, 50)), gs.ms(gs.percentile(&times, 95)), @tagName(builtin.mode),
    });
}

fn targetClosedControl(b: *B) void {
    const name = "bg-target-closed";
    _ = b.front();
    var other = Proc.start(b.a, b.io, b.map, "bg-closing", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--app-id", "org.neocompute.Closing" }) orelse return b.r.fail(name, "the second fixture did not start", .{});
    defer other.stop(b.io);
    // Its window and the target's share their title: the new one.
    b.sleep(200);
    var h: u64 = 0;
    const until = sock.nowNs() + 20 * std.time.ns_per_s;
    while (h == 0 and sock.nowNs() < until) {
        b.backend.clearGap();
        const wins = b.backend.listWindows(b.a, false) catch &.{};
        for (wins) |w| if (std.mem.eql(u8, w.title, target_title) and w.handle != b.target_h) {
            h = w.handle;
        };
        if (h == 0) b.sleep(50);
    }
    if (h == 0) return b.r.fail(name, "the second fixture's window did not show", .{});
    _ = b.front();
    const named = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{h}));
    if (named.is_error) return b.r.fail(name, "ui_tree window: {s}", .{named.text});
    // Closed while an action on it waits (its precondition, 2 s).
    const idle = ax.idIn(b.server, b.a, h, "role:button Inactif", "button", "Inactif") orelse return b.r.fail(name, "no id for Inactif", .{});
    var running: Running = .{ .server = b.server, .tool = "ui_act", .args = argsOf(b.a, "{{\"id\":\"{s}\",\"action\":\"invoke\"}}", .{idle}) };
    running.start();
    if (!waitBusy(b.server, b.io)) {
        running.join();
        return b.r.fail(name, "the action never ran", .{});
    }
    b.sleep(300);
    other.stop(b.io);
    running.join();
    const during = running.answer;
    b.sleep(300);
    const after = b.tool("ui_tree", "{}");
    const then = b.tool("ui_tree", "{}");
    if (!after.is_error or !std.mem.eql(u8, after.text, core.a11y.target_closed)) return b.r.fail(name, "a tool without window after the target closed answered {s}", .{after.text});
    if (!then.is_error or !std.mem.eql(u8, then.text, core.a11y.target_missing)) return b.r.fail(name, "the target was not cleared: the next call answered {s}", .{then.text});
    // Back to the first fixture.
    _ = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{b.target_h}));
    b.r.ok(name, "closed during ui_act ({s}: {s}); the next call answered \"{s}\", the one after \"{s}\"", .{ if (during.is_error) "error" else "ok", std.mem.sliceTo(during.text, '\n'), after.text, then.text });
}

// ---------------------------------------------------------------- US-101

/// The guard line of a result, or "".
fn guardLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| if (std.mem.startsWith(u8, line, "Premier plan")) return line;
    return "";
}

fn closeOpened(b: *B) void {
    _ = linux.kill(b.target.child.id.?, linux.SIG.USR2);
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (b.win(opened_title) != null and sock.nowNs() < until) b.sleep(20);
}

fn guardRestoreControl(b: *B) void {
    const name = "bg-guard-restore";
    const decoy_id = b.idOf(b.decoy_h);
    const target_id = b.idOf(b.target_h);
    // Mutter's own rule first: a window the covered fixture opens, with no
    // activation token, maps without the focus (measured).
    _ = b.front();
    const open = ax.idIn(b.server, b.a, b.target_h, "role:button Ouvrir une fenêtre", "button", "Ouvrir une fenêtre") orelse return b.r.fail(name, "no id for Ouvrir une fenêtre", .{});
    const opened = b.tool("ui_act", argsOf(b.a, "{{\"id\":\"{s}\",\"action\":\"invoke\",\"observe\":\"none\"}}", .{open}));
    if (opened.is_error) return b.r.fail(name, "ui_act: {s}", .{opened.text});
    const until = sock.nowNs() + 3 * std.time.ns_per_s;
    while (b.win(opened_title) == null and sock.nowNs() < until) b.sleep(20);
    if (b.win(opened_title) == null) return b.r.fail(name, "the fixture opened no window", .{});
    b.sleep(300);
    const kept = b.focused() == decoy_id;
    closeOpened(b);
    // The fixture taking the focus on its own while an action runs, as a
    // GTK application does through an activation token: given back.
    b.server.session.enable_wait_ms = 800;
    defer b.server.session.enable_wait_ms = 2000;
    var exposed: [10]u64 = undefined;
    var line: []const u8 = "";
    for (&exposed, 0..) |*e, i| {
        _ = b.front();
        var running: Running = undefined;
        if (!idleAction(b, &running)) return b.r.fail(name, "round {d}: the action never ran", .{i});
        b.sleep(100);
        const took = b.simulate("key", target_id);
        running.join();
        if (took) |why| return b.r.fail(name, "round {d}: {s}", .{ i, why });
        const w = b.server.last_guard;
        if (b.focused() != decoy_id) return b.r.fail(name, "round {d}: the fixture kept the focus: {s}", .{ i, running.answer.text });
        if (w.restores == 0 or !w.early) return b.r.fail(name, "round {d}: the kill switch's thread did not give the focus back ({d} restorations, early {}): {s}", .{ i, w.restores, w.early, running.answer.text });
        e.* = w.exposed_ns;
        if (w.exposed_ns >= restore_budget_ms * std.time.ns_per_ms) return b.r.fail(name, "round {d}: the fixture kept the focus {d:.1} ms, budget {d} ms", .{ i, gs.ms(w.exposed_ns), restore_budget_ms });
        line = b.a.dupe(u8, guardLine(running.answer.text)) catch "";
        if (line.len == 0) return b.r.fail(name, "round {d}: the result does not say the guard restored: {s}", .{ i, running.answer.text });
    }
    std.mem.sort(u64, &exposed, {}, std.sort.asc(u64));
    b.r.ok(name, "a window the covered fixture opened {s}; the fixture in front during the action, no gesture: sent back by Main.activateWindow 10 times of 10, exposed p50 {d:.2} ms, worst {d:.2} ms (budget {d}); \"{s}\"", .{ if (kept) "mapped without the focus (Mutter's focus stealing prevention)" else "took the focus", gs.ms(exposed[5]), gs.ms(exposed[9]), restore_budget_ms, line });
}

fn guardUserControl(b: *B) void {
    const name = "bg-guard-user";
    const target_id = b.idOf(b.target_h);
    const decoy_id = b.idOf(b.decoy_h);
    b.server.session.enable_wait_ms = 800;
    defer b.server.session.enable_wait_ms = 2000;
    var lines: [3][]const u8 = undefined;
    // A click on the fixture, Alt+Tab and Super to it are the user's
    // choice: left alone, and recorded.
    for ([_][]const u8{ "click", "alt", "super" }, 0..) |kind, i| {
        _ = b.front();
        const from = b.auditLen();
        var running: Running = undefined;
        if (!idleAction(b, &running)) return b.r.fail(name, "{s}: the action never ran", .{kind});
        b.sleep(100);
        const why = b.simulate(kind, target_id);
        running.join();
        if (why) |w| return b.r.fail(name, "{s}: {s}", .{ kind, w });
        const got = running.answer;
        const line = guardLine(got.text);
        const audit = b.audit(from);
        const focus = b.focused();
        if (focus != target_id) return b.r.fail(name, "{s}: the fixture the user chose lost the focus (focused {d}, decoy {d}, fixture {d}; {d} restorations): {s}", .{ kind, focus, decoy_id, target_id, b.server.last_guard.restores, got.text });
        if (!std.mem.eql(u8, line, "Premier plan changé pendant l'action (entrée de l'utilisateur) : non restauré")) return b.r.fail(name, "{s}: the result does not say the user's change was left: {s}", .{ kind, got.text });
        if (std.mem.indexOf(u8, audit, "\"guard\":\"user\"") == null) return b.r.fail(name, "{s}: the audit line has no guard user: {s}", .{ kind, audit });
        lines[i] = b.a.dupe(u8, line) catch "";
    }
    _ = b.front();
    b.r.ok(name, "a click on the fixture during the action: \"{s}\"; Alt+Tab to it: \"{s}\"; Super then the fixture: \"{s}\"; each audit line guard user", .{ lines[0], lines[1], lines[2] });
}

fn guardLateControl(b: *B) void {
    const name = "bg-guard-late";
    const decoy_id = b.idOf(b.decoy_h);
    const target_id = b.idOf(b.target_h);
    _ = b.front();
    const button = ax.idIn(b.server, b.a, b.target_h, "role:button Bouton", "button", "Bouton") orelse return b.r.fail(name, "no id for the button", .{});
    const got = b.tool("ui_act", argsOf(b.a, "{{\"id\":\"{s}\",\"action\":\"invoke\",\"observe\":\"none\"}}", .{button}));
    if (got.is_error) return b.r.fail(name, "ui_act: {s}", .{got.text});
    if (guardLine(got.text).len > 0) return b.r.fail(name, "the action's own result names a restoration: {s}", .{got.text});
    // The fixture in front 300 ms after the action returned, within the
    // 2 s the guard stays armed.
    b.sleep(300);
    if (b.simulate("key", target_id)) |why| return b.r.fail(name, "{s}", .{why});
    b.sleep(100);
    const focus_after = b.focused();
    const late = b.server.linger;
    const from = b.auditLen();
    const next = b.tool("ui_tree", "{}");
    const audit = b.audit(from);
    if (focus_after != decoy_id) return b.r.fail(name, "the fixture that came in front after the action kept the focus", .{});
    const line = guardLine(next.text);
    if (std.mem.indexOf(u8, line, "après l'action précédente") == null) return b.r.fail(name, "the next call does not say the late restoration: {s}", .{std.mem.sliceTo(next.text, '\n')});
    if (std.mem.indexOf(u8, audit, "\"guard_late\":\"restored\"") == null) return b.r.fail(name, "the next call's audit line has no guard_late: {s}", .{audit});
    if (late.exposed_ns >= restore_budget_ms * std.time.ns_per_ms) return b.r.fail(name, "the late window kept the focus {d:.1} ms, budget {d}", .{ gs.ms(late.exposed_ns), restore_budget_ms });
    b.r.ok(name, "the fixture in front 300 ms after the action returned was sent back within {d:.2} ms by the lingering guard; the next call: \"{s}\", audit guard_late restored", .{ gs.ms(late.exposed_ns), line });
}

const notifier_title = "Notifieur neo-compute";
const notification_title = "Notification neo-compute";
/// The pointer of a RemoteDesktop session, as Mutter names it.
const virtual_pointer = "Virtual pointer device for seat";

/// The notifier's banner, once it rests in place (it slides in from above
/// the top edge); null after 5 s.
fn restingBanner(b: *B) ?shell.Box {
    var last: shell.Box = .{ .x = 0, .y = -1, .w = 0, .h = 0 };
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        const v = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.Notification, .{ @as([]const u8, notification_title), false }, struct { bool, shell.Box }, 1000) catch return null;
        if (v[0] and v[1].w > 0 and v[1].y >= 0 and std.meta.eql(v[1], last)) return v[1];
        last = v[1];
        b.sleep(100);
    }
    return null;
}

/// A click of a RemoteDesktop pointer at (x, y) of the stage; why it
/// failed, or null. From a display's corner Mutter's barriers keep one axis
/// of the first motion: sent again until the pointer is there.
fn clickAt(b: *B, x: i32, y: i32) ?[]const u8 {
    var why: []const u8 = "";
    var inj = Injector.open(b.gpa, b.bus, &why) orelse return argsOf(b.a, "EI: {s}", .{why});
    defer inj.close();
    var landed = false;
    for (0..10) |_| {
        inj.moveTo(@floatFromInt(x), @floatFromInt(y)) catch return "EI motion failed";
        b.sleep(50);
        const v = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.Witness, .{}, struct { u64, i32, i32, u32, u32, []const u8 }, 1000) catch return "Witness failed";
        if (@abs(v[1] - x) <= 2 and @abs(v[2] - y) <= 2) {
            landed = true;
            break;
        }
    }
    if (!landed) return argsOf(b.a, "the pointer never reached ({d}, {d})", .{ x, y });
    for ([_]bool{ true, false }) |press| {
        inj.ctx.button(inj.abs, 0x110, press) catch return "EI button failed";
        inj.ctx.frame(inj.abs, @import("../wire/ei.zig").Context.nowUs()) catch {};
        b.sleep(30);
    }
    return null;
}

fn guardTokenControl(b: *B) void {
    const name = "bg-guard-token";
    var notifier = Proc.start(b.a, b.io, b.map, "bg-notifier", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "notify" }) orelse return b.r.fail(name, "the notifier did not start", .{});
    defer notifier.stop(b.io);
    const h = gs.handleOf(b.backend, b.a, b.io, notifier_title) orelse return b.r.fail(name, "the notifier's window did not show", .{});
    const notifier_id = b.idOf(h);
    const decoy_id = b.idOf(b.decoy_h);
    b.server.session.enable_wait_ms = 3000;
    defer b.server.session.enable_wait_ms = 2000;
    var log = notifier.log;
    const Is = struct {
        fn notified(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "notified");
        }
        fn invoked(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "action-invoked");
        }
    };
    var lines: [2][]const u8 = undefined;
    // The user's mouse first, then an injected click.
    for ([_]bool{ true, false }, 0..) |user, i| {
        const who = if (user) "the user's click" else "an injected click";
        _ = b.front();
        // The notifier is the session's target, and sends its notification
        // through an action of the background server.
        const named = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{h}));
        if (named.is_error) return b.r.fail(name, "ui_tree window: {s}", .{named.text});
        const send = ax.idIn(b.server, b.a, h, "role:button Notifier", "button", "Notifier") orelse return b.r.fail(name, "no id for Notifier", .{});
        const sent = b.tool("ui_act", argsOf(b.a, "{{\"id\":\"{s}\",\"action\":\"invoke\",\"observe\":\"none\"}}", .{send}));
        if (sent.is_error) return b.r.fail(name, "ui_act Notifier: {s}", .{sent.text});
        _ = log.wait(b.a, b.io, 3000, {}, Is.notified) orelse return b.r.fail(name, "the notifier sent no notification", .{});
        const box = restingBanner(b) orelse return b.r.fail(name, "the notification's banner never showed", .{});
        // Clicked during an action on the notifier.
        const from = b.auditLen();
        var running: Running = undefined;
        if (!idleActionOn(b, h, &running)) return b.r.fail(name, "the action never ran", .{});
        b.sleep(100);
        if (user) _ = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.SimulatePhysicalDevice, .{ @as([]const u8, virtual_pointer), @as(u32, 2000) }, struct {}, 1000) catch {};
        const missed = clickAt(b, box.x + @divTrunc(box.w, 2), box.y + @divTrunc(box.h, 2));
        const invoked = log.wait(b.a, b.io, 3000, {}, Is.invoked) != null;
        running.join();
        if (missed) |why| return b.r.fail(name, "{s}: {s}", .{ who, why });
        if (!invoked) return b.r.fail(name, "{s} on the banner did not activate the notification", .{who});
        b.sleep(100);
        const focus = b.focused();
        const line = guardLine(running.answer.text);
        const w = b.server.last_guard;
        if (user) {
            if (focus != notifier_id) return b.r.fail(name, "{s}: the notifier the user chose lost the focus (focused {d}, notifier {d}, decoy {d}; {d} restorations): {s}", .{ who, focus, notifier_id, decoy_id, w.restores, running.answer.text });
            if (!std.mem.eql(u8, line, "Premier plan changé pendant l'action (entrée de l'utilisateur) : non restauré")) return b.r.fail(name, "{s}: the result does not say the user's change was left: {s}", .{ who, running.answer.text });
            const audit = b.audit(from);
            if (std.mem.indexOf(u8, audit, "\"guard\":\"user\"") == null) return b.r.fail(name, "{s}: the audit line has no guard user: {s}", .{ who, audit });
        } else {
            if (focus != decoy_id) return b.r.fail(name, "{s}: the notifier kept the focus (focused {d}): {s}", .{ who, focus, running.answer.text });
            if (w.restores == 0 or !std.mem.startsWith(u8, line, "Premier plan pris par")) return b.r.fail(name, "{s}: the guard did not give the focus back ({d} restorations): {s}", .{ who, w.restores, running.answer.text });
        }
        lines[i] = b.a.dupe(u8, line) catch "";
    }
    _ = b.front();
    _ = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{b.target_h}));
    b.r.ok(name, "the covered notifier's notification clicked during an action: by the user's mouse, its Shell token made in a physical click, the notifier kept the focus, audit guard user: \"{s}\"; by an injected click, given back: \"{s}\"", .{ lines[0], lines[1] });
}

fn restoreControl(b: *B) void {
    const name = "bg-restore";
    _ = b.front();
    if (!b.witness.begin(b.a)) return b.r.fail(name, "the witness read nothing", .{});
    for (0..20) |i| {
        const min = b.tool("window_set", argsOf(b.a, "{{\"window\":\"0x{x}\",\"state\":\"minimized\"}}", .{b.target_h}));
        if (min.is_error) return b.r.fail(name, "round {d}: minimize: {s}", .{ i, min.text });
        const back = b.tool("window_set", argsOf(b.a, "{{\"window\":\"0x{x}\",\"state\":\"normal\"}}", .{b.target_h}));
        if (back.is_error) return b.r.fail(name, "round {d}: normal: {s}", .{ i, back.text });
        const t = b.win(target_title) orelse return b.r.fail(name, "round {d}: no fixture window", .{i});
        if (t.minimized) return b.r.fail(name, "round {d}: still minimized after state normal", .{i});
    }
    const v = b.witness.end(b.a);
    if (Witness.problem(b.a, v)) |why| return b.r.fail(name, "{s}", .{why});
    b.r.ok(name, "20 of 20 window_set state normal restored the minimized fixture by unminimize, the decoy kept the focus ({d} samples)", .{v.samples});
}

fn launchControl(b: *B) void {
    const name = "bg-launch";
    const data_home = b.map.get("XDG_DATA_HOME") orelse return b.r.fail(name, "no XDG_DATA_HOME", .{});
    const apps_dir = std.fs.path.join(b.a, &.{ data_home, "applications" }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(b.io, apps_dir) catch |e| return b.r.fail(name, "cannot create {s}: {t}", .{ apps_dir, e });
    var script_buf: [std.fs.max_path_bytes]u8 = undefined;
    const script = cwd.realPathFile(b.io, "tests/linux/fixture/gtk_fixture.py", &script_buf) catch |e| return b.r.fail(name, "fixture path: {t}", .{e});
    const id = "org.neocompute.BgLaunched";
    const entry = argsOf(b.a, "[Desktop Entry]\nType=Application\nName=Fixture neo-compute arrière-plan\nExec=python3 -I \"{s}\" --role swatch --app-id {s}\nTerminal=false\n", .{ script_buf[0..script], id });
    cwd.writeFile(b.io, .{ .sub_path = std.fs.path.join(b.a, &.{ apps_dir, id ++ ".desktop" }) catch return, .data = entry }) catch |e| return b.r.fail(name, "cannot write the entry: {t}", .{e});
    const decoy_id = b.idOf(b.decoy_h);
    const rounds = 21;
    var took: u32 = 0;
    var exposed: [rounds]u64 = @splat(0);
    var times: [rounds]u64 = undefined;
    for (0..rounds) |i| {
        _ = b.front();
        const t0 = sock.nowNs();
        const got = b.tool("app_launch", "{\"name\":\"Fixture neo-compute arrière-plan\",\"observe\":\"none\"}");
        times[i] = sock.nowNs() - t0;
        if (got.is_error) return b.r.fail(name, "round {d}: app_launch: {s}", .{ i, got.text });
        const w = b.server.last_guard;
        const focus = b.focused();
        // The launched process, its pid in the first line.
        const pid_at = std.mem.indexOf(u8, got.text, "pid=") orelse return b.r.fail(name, "round {d}: no pid in {s}", .{ i, got.text });
        var it = std.mem.tokenizeAny(u8, got.text[pid_at + 4 ..], " \n");
        const pid = std.fmt.parseInt(i32, it.next() orelse "0", 10) catch 0;
        defer if (pid > 0) {
            _ = linux.kill(pid, linux.SIG.TERM);
            const until = sock.nowNs() + 3 * std.time.ns_per_s;
            while (b.win("Nuancier neo-compute") != null and sock.nowNs() < until) b.sleep(20);
        };
        if (focus != decoy_id) return b.r.fail(name, "round {d}: the decoy lost the focus to the launched window: {s}", .{ i, got.text });
        if (w.restores > 0) {
            took += 1;
            exposed[i] = w.exposed_ns;
            if (w.exposed_ns >= restore_budget_ms * std.time.ns_per_ms) return b.r.fail(name, "round {d}: the launched window kept the focus {d:.1} ms, budget {d}", .{ i, gs.ms(w.exposed_ns), restore_budget_ms });
        }
    }
    std.mem.sort(u64, &exposed, {}, std.sort.asc(u64));
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    b.r.ok(name, "{d} app_launch in background mode: the new window took the focus {d} times of {d}, given back each time within {d:.1} ms at worst (budget {d}); the decoy active after each; launch p50 {d:.0} ms", .{ rounds, took, rounds, gs.ms(exposed[rounds - 1]), restore_budget_ms, gs.ms(times[rounds / 2]) });
}

// ---------------------------------------------------------------- US-103

fn captureControls(b: *B) void {
    // 2560x1440, larger than the 1920x1080 display: its painted area asks
    // for that size and Mutter keeps it past the display's edges.
    var swatch = Proc.start(b.a, b.io, b.map, "bg-swatch", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "swatch", "--min-size", "2560x1440" }) orelse {
        for ([_][]const u8{ "bg-capture", "bg-capture-frozen" }) |n| b.r.fail(n, "the swatch did not start", .{});
        return;
    };
    defer swatch.stop(b.io);
    const h = gs.handleOf(b.backend, b.a, b.io, "Nuancier neo-compute") orelse {
        for ([_][]const u8{ "bg-capture", "bg-capture-frozen" }) |n| b.r.fail(n, "the swatch's window did not show", .{});
        return;
    };
    _ = swatch.log.wait(b.a, b.io, 10_000, @as(usize, 0), sc.isDrawn);
    _ = b.front();
    frozenControl(b, h, &swatch);
    captureControl(b, h);
    passwordControl(b);
    _ = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{b.target_h}));
}

/// The swatch's red, as BGR.
const red = [3]u8{ 26, 26, 230 };
const green = [3]u8{ 26, 204, 26 };

fn frozenControl(b: *B, h: u64, swatch: *Proc) void {
    const name = "bg-capture-frozen";
    const id = b.idOf(h);
    // Covered by the decoy with no stream: Mutter suspends it after about
    // 3.8 s (audit 5.2).
    var state: u32 = 0;
    const t0 = sock.nowNs();
    const until = t0 + 10 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        for (b.windows()) |w| if (w.id == id) {
            state = w.suspend_state;
        };
        if (state == shell.suspended) break;
        b.sleep(100);
    }
    const after_ms = (sock.nowNs() - t0) / std.time.ns_per_ms;
    if (state != shell.suspended) return b.r.fail(name, "the covered swatch never reached Mutter's suspended state (state {d} after 10 s)", .{state});
    // The client learns the state from its next configure: a change sent
    // at once may still be drawn (1 run of 4, ReleaseFast).
    b.sleep(500);
    // A change under the cover: the suspended client does not draw it.
    _ = linux.kill(swatch.child.id.?, linux.SIG.USR2);
    const drew_suspended = swatch.log.wait(b.a, b.io, 600, @as(usize, 1), sc.isDrawn) != null;
    if (drew_suspended) return b.r.fail(name, "the suspended client drew its change: Mutter's suspended state does not stop it", .{});
    _ = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{h}));
    const first = b.image("screenshot", "{}");
    if (first.is_error) return b.r.fail(name, "screenshot: {s}", .{first.text});
    const size = sc.sizeOf(first.text) orelse return b.r.fail(name, "no size in {s}", .{first.text});
    const px = sc.pixel(b.server, size[0], size[0] / 2, size[1] / 2);
    if (std.mem.indexOf(u8, first.text, core.a11y.frozen_suspended) == null) return b.r.fail(name, "the image of a suspended window does not say it may be frozen: {s}", .{first.text});
    // The stream now records it: its client draws the change, and the
    // next image no longer carries the line.
    const drew = swatch.log.wait(b.a, b.io, 2000, @as(usize, 1), sc.isDrawn) != null;
    var state_after: u32 = 0;
    for (b.windows()) |w| if (w.id == id) {
        state_after = w.suspend_state;
    };
    var px2 = px;
    var second: gs.Answer = first;
    const until2 = sock.nowNs() + 2 * std.time.ns_per_s;
    while (sock.nowNs() < until2) {
        second = b.image("screenshot", "{}");
        if (second.is_error) return b.r.fail(name, "second screenshot: {s}", .{second.text});
        px2 = sc.pixel(b.server, size[0], size[0] / 2, size[1] / 2);
        if (sc.near(px2, green)) break;
        b.sleep(50);
    }
    if (!drew) return b.r.fail(name, "the recorded client never drew its change", .{});
    if (!sc.near(px2, green)) return b.r.fail(name, "the recorded window still shows {any}, not the green it drew", .{px2});
    if (std.mem.indexOf(u8, second.text, core.a11y.frozen_suspended) != null) return b.r.fail(name, "the image of the recorded window still says it may be frozen: {s}", .{second.text});
    b.r.ok(name, "suspended after {d} ms under the decoy, the client did not draw a change in 600 ms; the first image ({any}{s}) carries \"{s}...\"; recorded, the client drew it (Mutter still reports state {d}) and the next image shows it ({any}) without the line", .{
        after_ms, px, if (sc.near(px, green)) ", already the new color" else ", the old frame", std.mem.sliceTo(core.a11y.frozen_suspended, ','), state_after, px2,
    });
}

fn captureControl(b: *B, h: u64) void {
    const name = "bg-capture";
    _ = b.front();
    _ = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{h}));
    // screenshot without window: the target's own pixels under the decoy.
    const shot = b.image("screenshot", "{}");
    if (shot.is_error) return b.r.fail(name, "screenshot: {s}", .{shot.text});
    const size = sc.sizeOf(shot.text) orelse return b.r.fail(name, "no size in {s}", .{shot.text});
    const out = b.server.session.reducer.out;
    const shot_hash = std.hash.Wyhash.hash(0, out[0..@min(out.len, @as(usize, size[0]) * size[1] * 4)]);
    const centre = sc.pixel(b.server, size[0], size[0] / 2, size[1] * 3 / 4);
    if (!sc.near(centre, green) and !sc.near(centre, red)) return b.r.fail(name, "screenshot of the covered swatch shows {any}, not its color", .{centre});
    const zoom = b.image("zoom", argsOf(b.a, "{{\"region\":[{d},{d},{d},{d}]}}", .{ size[0] / 4, size[1] / 2, size[0] / 2, size[1] * 3 / 4 }));
    if (zoom.is_error) return b.r.fail(name, "zoom: {s}", .{zoom.text});
    const zsize = sc.sizeOf(zoom.text) orelse return b.r.fail(name, "no size in {s}", .{zoom.text});
    const zpx = sc.pixel(b.server, zsize[0], zsize[0] / 2, zsize[1] / 2);
    if (!sc.near(zpx, centre)) return b.r.fail(name, "zoom shows {any} where the screenshot showed {any}", .{ zpx, centre });
    const marked = b.image("ui_tree", "{\"marks\":true}");
    if (marked.is_error) return b.r.fail(name, "ui_tree marks: {s}", .{marked.text});
    const msize = sc.sizeOf(marked.text) orelse size;
    if (msize[0] != size[0] or msize[1] != size[1]) return b.r.fail(name, "ui_tree marks gave {d}x{d}, the window's image is {d}x{d}", .{ msize[0], msize[1], size[0], size[1] });
    const rien = ax.idIn(b.server, b.a, h, "role:button Rien", "button", "Rien") orelse return b.r.fail(name, "no id for Rien", .{});
    const observed = b.image("ui_act", argsOf(b.a, "{{\"id\":\"{s}\",\"action\":\"invoke\",\"observe\":\"screenshot\"}}", .{rien}));
    if (observed.is_error) return b.r.fail(name, "ui_act observe screenshot: {s}", .{observed.text});
    const osize = sc.sizeOf(observed.text) orelse return b.r.fail(name, "no size in {s}", .{observed.text});
    const out2 = b.server.session.reducer.out;
    const obs_hash = std.hash.Wyhash.hash(0, out2[0..@min(out2.len, @as(usize, osize[0]) * osize[1] * 4)]);
    if (osize[0] != size[0] or osize[1] != size[1] or obs_hash != shot_hash) return b.r.fail(name, "observe screenshot gave another image ({d}x{d}) than screenshot ({d}x{d})", .{ osize[0], osize[1], size[0], size[1] });
    // The budget: 20 captures of the covered window.
    var times: [20]u64 = undefined;
    for (&times) |*t| {
        const t0 = sock.nowNs();
        const s = b.image("screenshot", "{}");
        t.* = sock.nowNs() - t0;
        if (s.is_error) return b.r.fail(name, "screenshot: {s}", .{s.text});
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    const p95 = gs.percentile(&times, 95);
    const release = builtin.mode != .debug;
    if (release and p95 >= capture_budget_ms * std.time.ns_per_ms) return b.r.fail(name, "screenshot of the covered window p95 {d:.1} ms, budget {d} ms", .{ gs.ms(p95), capture_budget_ms });
    const sw = b.win("Nuancier neo-compute") orelse return b.r.fail(name, "no swatch window", .{});
    if (sw.frame.w < 2560 or sw.frame.h < 1440) return b.r.fail(name, "Mutter shrank the swatch to {d}x{d}", .{ sw.frame.w, sw.frame.h });
    b.r.ok(name, "the covered swatch ({d}x{d} logical) through captureWindow: screenshot {d}x{d} shows its color {any}, zoom the same, ui_tree marks the same size, observe screenshot the same image; screenshot p50 {d:.1} ms p95 {d:.1} ms ({s}; budget {d} ms in ReleaseFast)", .{
        sw.frame.w, sw.frame.h, size[0], size[1], centre, gs.ms(gs.percentile(&times, 50)), gs.ms(p95), @tagName(builtin.mode), capture_budget_ms,
    });
}

fn passwordControl(b: *B) void {
    const name = "bg-capture-password";
    _ = b.front();
    _ = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{b.target_h}));
    // A client that stopped answering: its password scan cannot be done.
    b.sleep(300);
    _ = linux.kill(b.target.child.id.?, linux.SIG.STOP);
    const got = b.image("screenshot", "{}");
    _ = linux.kill(b.target.child.id.?, linux.SIG.CONT);
    if (!got.is_error or std.mem.indexOf(u8, got.text, "champs mot de passe") == null) return b.r.fail(name, "screenshot of a target whose scan fails answered {s}", .{if (got.is_error) got.text else "an image"});
    b.r.ok(name, "the target's client stopped, its password scan incomplete: \"{s}\"", .{got.text});
}

// ---------------------------------------------------------------- US-104

const Label = struct { state: []const u8, text: []const u8, visible: bool, reactive: bool };

fn label(b: *B) ?Label {
    const v = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.Indicator, .{}, struct { []const u8, []const u8, bool, bool, bool, shell.Box }, 1000) catch return null;
    return .{ .state = v[0], .text = v[1], .visible = v[2], .reactive = v[3] };
}

/// Starts an action that runs `Session.enable_wait_ms` (an invoke of the
/// disabled button) in `running`, which the thread writes: it must not
/// move. False when it never ran.
fn idleAction(b: *B, running: *Running) bool {
    return idleActionOn(b, b.target_h, running);
}

fn idleActionOn(b: *B, handle: u64, running: *Running) bool {
    const idle = ax.idIn(b.server, b.a, handle, "role:button Inactif", "button", "Inactif") orelse return false;
    running.* = .{ .server = b.server, .tool = "ui_act", .args = argsOf(b.a, "{{\"id\":\"{s}\",\"action\":\"invoke\",\"observe\":\"none\"}}", .{idle}) };
    running.start();
    if (!waitBusy(b.server, b.io)) {
        running.join();
        return false;
    }
    return true;
}

fn indicatorControl(b: *B) void {
    const name = "bg-indicator";
    _ = b.front();
    var buf: [128]u8 = undefined;
    const want = core.indicator.backgroundLabel(&buf, b.server.options.rearm);
    var running: Running = undefined;
    if (!idleAction(b, &running)) return b.r.fail(name, "the action never ran", .{});
    var seen: ?Label = null;
    const until = sock.nowNs() + 1500 * std.time.ns_per_ms;
    while (sock.nowNs() < until) {
        if (label(b)) |l| if (std.mem.eql(u8, l.state, "acting")) {
            seen = l;
            break;
        };
        b.sleep(20);
    }
    running.join();
    const l = seen orelse return b.r.fail(name, "the label never showed acting during a background action", .{});
    if (!std.mem.eql(u8, l.text, want)) return b.r.fail(name, "the label reads `{s}`, not `{s}`", .{ l.text, want });
    if (!l.visible or l.reactive) return b.r.fail(name, "the label is {s} and {s}", .{ if (l.visible) "visible" else "hidden", if (l.reactive) "reactive" else "not reactive" });
    b.r.ok(name, "during a background action the label alone reads `{s}`, shown, not reactive", .{l.text});
}

fn killIgnoreControl(b: *B) void {
    const name = "bg-kill-ignore";
    _ = b.front();
    var log = b.decoy.log;
    const Any = struct {
        fn is(_: void, _: std.json.ObjectMap) bool {
            return false;
        }
    };
    _ = log.wait(b.a, b.io, 1, {}, Any.is);
    var running: Running = undefined;
    if (!idleAction(b, &running)) return b.r.fail(name, "the action never ran", .{});
    // A physical motion, a physical key, and Escape typed in the decoy.
    _ = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.SimulateMotion, .{ @as(i32, 40), @as(i32, 0) }, struct {}, 1000) catch {};
    b.sleep(100);
    _ = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.SimulatePhysical, .{@as([]const u8, "key")}, struct {}, 1000) catch {};
    const typed = b.user.press(1);
    b.sleep(300);
    const paused = b.server.control.isPaused();
    const busy = b.server.control.busy.load(.acquire);
    running.join();
    _ = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.SimulateMotion, .{ @as(i32, -40), @as(i32, 0) }, struct {}, 1000) catch {};
    if (paused) return b.r.fail(name, "a physical motion or key paused the background server", .{});
    if (!busy) return b.r.fail(name, "the action stopped under the physical gestures: {s}", .{running.answer.text});
    const Esc = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "key") and num(o.get("keycode")) == esc_code;
        }
    };
    if (!typed or log.wait(b.a, b.io, 1000, {}, Esc.is) == null) return b.r.fail(name, "Escape never reached the decoy: consumed", .{});
    b.r.ok(name, "during a background action, a physical motion of 40 px, a physical key and Escape paused nothing; Escape reached the decoy; the action ended on its own: {s}", .{std.mem.sliceTo(running.answer.text, '\n')});
}

fn killInjectedControl(b: *B) void {
    const name = "bg-kill-injected";
    const ks = b.backend.kill orelse return b.r.fail(name, "no kill switch", .{});
    const before = ks.toggles.load(.acquire);
    // The shortcut pressed on an EI keyboard: injected, counted, ignored.
    if (!b.user.press(2)) return b.r.fail(name, "the shortcut was not pressed", .{});
    b.sleep(300);
    const after = ks.toggles.load(.acquire);
    if (after != before or b.server.control.isPaused()) return b.r.fail(name, "an injected shortcut toggled the pause ({d} toggles)", .{after - before});
    const st = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.RearmStats, .{}, struct { u32, u32 }, 1000) catch return b.r.fail(name, "RearmStats", .{});
    b.r.ok(name, "the shortcut pressed on an injected keyboard toggled nothing (extension: {d} physical, {d} ignored)", .{ st[0], st[1] });
}

fn rearmRepeats(b: *B) u32 {
    const v = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.RearmRepeats, .{}, struct { u32 }, 1000) catch return 0;
    return v[0];
}

fn rearmPhysical(b: *B) u32 {
    const v = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.RearmStats, .{}, struct { u32, u32 }, 1000) catch return 0;
    return v[0];
}

fn killToggleControl(b: *B) void {
    const name = "bg-kill-toggle";
    const ks = b.backend.kill orelse return b.r.fail(name, "no kill switch", .{});
    const repeats0 = rearmRepeats(b);
    const phys0 = rearmPhysical(b);
    // Held 1.5 s on a keyboard the extension counts physical: one toggle.
    const t_before = ks.toggles.load(.acquire);
    _ = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.SimulateRearmHeld, .{@as(u32, 3000)}, struct {}, 1000) catch return b.r.fail(name, "SimulateRearmHeld: {s}", .{b.bus.errorText()});
    b.user.request.store(3, .release);
    // The pause, measured from the key going down.
    var pause_ns: ?u64 = null;
    const until = sock.nowNs() + 3 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        if (b.server.control.isPaused()) {
            const down = b.user.chord_ns.load(.acquire);
            if (down != 0) pause_ns = ks.toggle_ns.load(.acquire) -| down;
            break;
        }
        b.io.sleep(.fromMicroseconds(200), .awake) catch {};
    }
    while (b.user.request.load(.acquire) != 0) b.sleep(5);
    b.sleep(200);
    const held = ks.toggles.load(.acquire) - t_before;
    const repeats = rearmRepeats(b) -% repeats0;
    const phys = rearmPhysical(b) -% phys0;
    const paused = b.server.control.isPaused();
    // A refused action while paused, then a second press re-arms.
    const refused = b.tool("ui_tree", "{}");
    const act_refused = b.tool("window_set", argsOf(b.a, "{{\"window\":\"0x{x}\",\"state\":\"normal\"}}", .{b.target_h}));
    b.user.chord_ns.store(0, .release);
    _ = b.bus.callTyped(b.a, b.peer.dest, shell.object_path, test1.SimulateRearm, .{}, struct {}, 1000) catch {};
    _ = b.user.press(2);
    var rearm_ns: ?u64 = null;
    const until2 = sock.nowNs() + 2 * std.time.ns_per_s;
    while (sock.nowNs() < until2) {
        if (!b.server.control.isPaused()) {
            rearm_ns = ks.toggle_ns.load(.acquire) -| b.user.chord_ns.load(.acquire);
            break;
        }
        b.io.sleep(.fromMicroseconds(200), .awake) catch {};
    }
    if (!paused or held != 1) return b.r.fail(name, "the shortcut held 1.5 s toggled {d} times (paused {}), the extension counted {d} activations and dropped {d} repeats", .{ held, paused, phys, repeats });
    const p = pause_ns orelse return b.r.fail(name, "no time for the pause", .{});
    if (p >= toggle_budget_ms * std.time.ns_per_ms) return b.r.fail(name, "the pause came {d:.1} ms after the key, budget {d} ms", .{ gs.ms(p), toggle_budget_ms });
    if (!act_refused.is_error) return b.r.fail(name, "an action ran while paused: {s}", .{act_refused.text});
    const re = rearm_ns orelse return b.r.fail(name, "a second press did not lift the pause", .{});
    b.r.ok(name, "held 1.5 s: 1 toggle, paused {d:.2} ms after the key (budget {d}), {d} activation, {d} repeats dropped by the extension; paused, ui_tree {s} (an observation) and window_set refused; a second press re-armed in {d:.2} ms", .{
        gs.ms(p), toggle_budget_ms, phys, repeats, if (refused.is_error) "refused" else "ran", gs.ms(re),
    });
}
