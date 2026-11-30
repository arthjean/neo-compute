//! `neo-compute selftest --background` under KDE (US-109): every
//! background action reaches its covered target and takes nothing from
//! the user.
//!
//!   zig build session -- kde selftest --background
//!
//! A full-screen decoy of another process (`gtk_fixture.py --role decoy
//! --animate`) holds the focus, as a user working in their application,
//! and the GTK fixture sits under it. A second EIS context of KWin plays
//! that user (US-100): it presses F15 in the decoy every 250 ms, and on
//! request moves the pointer or presses a chord. A witness reads every
//! 50 ms, through a KWin script of the selftest's own (not the server's),
//! the active window and the cursor, and through `ext-data-control` the
//! changes of the clipboard's owner; a key other than F15 in the decoy's
//! log, a cursor the selftest did not move, any change of the active
//! window or of the clipboard's owner is a violation, written with the
//! sample before and after it.
//!
//! - `bg-setup`, `bg-must-catch` (a click injected by a third EIS context
//!   the witness must catch), `bg-loop` (1,000 actions on the covered
//!   fixture, each effect in its log, 0 violation).
//! - `bg-guard-restore`: the fixture activated during the action by a
//!   script, with no gesture: the server's guard gives the focus back to
//!   the decoy within 200 ms.
//! - `bg-guard-user`: the same activation after a gesture of the user
//!   (the pointer moved onto the fixture, Alt+Tab, a Meta chord) is left
//!   alone and recorded. In the `kde-vm` bench (US-129, US-130) the server
//!   reads the pointers through evdev, and the gesture is a click of QEMU's
//!   mouse with no motion in the second before it, 10 times, then the
//!   chords.
//! - `bg-restore`: 40 restorations of the minimized fixture, the decoy
//!   active after each; `bg-launch`: `app_launch` leaves the decoy active.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const core = @import("core");
const sock = @import("../wire/sock.zig");
const shell = @import("../gnome/shell.zig");
const desktop = @import("desktop.zig");
const physical = @import("physical.zig");
const kde_clipboard = @import("clipboard.zig");
const selftest = @import("../selftest.zig");
const gs = @import("../gnome/selftest_gnome.zig");
const sc = @import("../gnome/selftest_capture.zig");
const ax = @import("../atspi/selftest_atspi.zig");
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

const names = [_][]const u8{ "bg-setup", "bg-must-catch", "bg-loop", "bg-guard-restore", "bg-guard-user", "bg-restore", "bg-launch" };

const target_title = "Fixture neo-compute";
const decoy_title = "Leurre neo-compute";
/// F15 (evdev 185) as the decoy's log names it: XKB code 193.
const f15_evdev = 185;
const f15_code = f15_evdev + 8;
/// evdev codes of the user's chords.
const key_alt = 56;
const key_tab = 15;
const key_meta = 125;
const key_grave = 41;
const btn_left = 0x110;
const loop_actions = 1000;
const restore_budget_ms = 200;

pub fn run(gpa: Allocator, io: std.Io, env: *const Environ.Map, log: *std.Io.Writer, vm: bool) !?[]const u8 {
    var r: Report = .{ .log = log };
    if (!vm and std.mem.indexOf(u8, env.get("XDG_RUNTIME_DIR") orelse "", "/nc-") == null) {
        r.fail("platform", "XDG_RUNTIME_DIR is not a test session's: refused", .{});
        return r.failed;
    }
    log.print("selftest: session kde{s}, background mode\n", .{if (vm) " (kde-vm, --physical-input evdev)" else ""}) catch {};
    controls(&r, gpa, io, env, vm);
    return r.failed;
}

// ---------------------------------------------------------------- witness

const Sample = struct {
    focus: u64 = 0,
    x: f32 = 0,
    y: f32 = 0,
    clipboard: u32 = 0,
    at_ns: u64 = 0,

    fn differs(s: Sample, base: Sample) ?[]const u8 {
        if (s.focus != base.focus) return "active window";
        if (@abs(s.x - base.x) > 0.5 or @abs(s.y - base.y) > 0.5) return "cursor";
        if (s.clipboard != base.clipboard) return "clipboard owner";
        return null;
    }

    pub fn format(s: Sample, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{active 0x{x}, cursor {d:.0},{d:.0}, clipboard changes {d}}}", .{ s.focus, s.x, s.y, s.clipboard });
    }
};

const Violation = struct { what: []const u8, before: Sample, after: Sample };

/// A thread with a KWin script of its own (a `Desktop` of the selftest,
/// not the server's) and an ext-data-control client, sampling every 50 ms
/// against the base `begin` took.
const Witness = struct {
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    desk: *desktop.Desktop,
    clip: *kde_clipboard.Clipboard,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,
    want_base: bool = false,
    base: ?Sample = null,
    last: Sample = .{},
    count: u64 = 0,
    failures: u32 = 0,
    violation: ?Violation = null,
    decoy: *FixtureLog,

    fn start(w: *Witness) !void {
        w.thread = try std.Thread.spawn(.{}, loop, .{w});
    }

    fn deinit(w: *Witness) void {
        w.stop.store(true, .release);
        if (w.thread) |t| t.join();
        w.thread = null;
    }

    fn read(w: *Witness, a: Allocator) ?Sample {
        const list = w.desk.windows(a) orelse return null;
        var s: Sample = .{ .at_ns = sock.nowNs(), .clipboard = w.clip.owner_changes.load(.acquire) };
        for (list) |x| if (x.focused) {
            s.focus = x.id;
        };
        const p = w.desk.pointerLogical() orelse return null;
        s.x = p[0];
        s.y = p[1];
        return s;
    }

    fn loop(w: *Witness) void {
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        var next = sock.nowNs();
        while (!w.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const s = w.read(arena.allocator());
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

    fn begin(w: *Witness, a: Allocator) bool {
        w.lock.lockUncancelable(w.io);
        w.want_base = true;
        w.base = null;
        w.violation = null;
        w.lock.unlock(w.io);
        const Any = struct {
            fn is(_: void, _: std.json.ObjectMap) bool {
                return false;
            }
        };
        _ = w.decoy.wait(a, w.io, 1, {}, Any.is);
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

    fn problem(a: Allocator, v: Verdict) ?[]const u8 {
        if (v.violation) |x| return argsOf(a, "{s} changed: before {f}, after {f}", .{ x.what, x.before, x.after });
        if (v.other_key) |k| return argsOf(a, "the decoy received {s}, a key other than F15", .{k});
        return null;
    }
};

// ---------------------------------------------------------------- the user

/// The user at the decoy: a second EIS context of KWin that presses F15
/// every 250 ms, and on request moves the pointer or presses a chord.
const User = struct {
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    hand: ?physical.Hand = null,
    lock: std.Io.Mutex = .init,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    presses: std.atomic.Value(u32) = .init(0),

    fn start(u: *User) bool {
        u.hand = physical.Hand.openSession(u.gpa, u.map) orelse return false;
        u.thread = std.Thread.spawn(.{}, loop, .{u}) catch return false;
        return true;
    }

    fn deinit(u: *User) void {
        u.stop.store(true, .release);
        if (u.thread) |t| t.join();
        u.thread = null;
        if (u.hand) |*h| h.close();
        u.hand = null;
    }

    fn loop(u: *User) void {
        while (!u.stop.load(.acquire)) {
            u.lock.lockUncancelable(u.io);
            _ = u.hand.?.key(f15_evdev, true);
            u.io.sleep(.fromMilliseconds(15), .awake) catch {};
            _ = u.hand.?.key(f15_evdev, false);
            u.lock.unlock(u.io);
            _ = u.presses.fetchAdd(1, .acq_rel);
            u.io.sleep(.fromMilliseconds(235), .awake) catch {};
        }
    }

    fn moveTo(u: *User, x: f32, y: f32) void {
        u.lock.lockUncancelable(u.io);
        defer u.lock.unlock(u.io);
        _ = u.hand.?.moveTo(x, y);
    }

    /// `mod` held, `key` pressed and released, `mod` released, 30 ms apart
    /// as a hand does.
    fn chord(u: *User, mod: u32, key: u32) void {
        u.lock.lockUncancelable(u.io);
        defer u.lock.unlock(u.io);
        const h = &u.hand.?;
        _ = h.key(mod, true);
        u.io.sleep(.fromMilliseconds(30), .awake) catch {};
        _ = h.key(key, true);
        u.io.sleep(.fromMilliseconds(30), .awake) catch {};
        _ = h.key(key, false);
        u.io.sleep(.fromMilliseconds(30), .awake) catch {};
        _ = h.key(mod, false);
    }
};

// ---------------------------------------------------------------- context

const B = struct {
    r: *Report,
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    a: Allocator,
    backend: *Linux,
    server: *Server,
    /// A KWin script of the selftest's own, for the dispatcher thread:
    /// reads the active window, activates as an application would.
    other: *desktop.Desktop,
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

    fn sleep(b: *B, ms_: u64) void {
        b.io.sleep(.fromMilliseconds(@intCast(ms_)), .awake) catch {};
    }

    fn windows(b: *B) []const shell.Window {
        return b.other.windows(b.a) orelse &.{};
    }

    fn win(b: *B, title: []const u8) ?shell.Window {
        for (b.windows()) |w| if (std.mem.eql(u8, w.title, title)) return w;
        return null;
    }

    fn idOf(b: *B, title: []const u8) u64 {
        return (b.win(title) orelse return 0).id;
    }

    fn focused(b: *B) u64 {
        for (b.windows()) |w| if (w.focused) return w.id;
        return 0;
    }

    /// The decoy has the focus again, as the user's window.
    fn front(b: *B) bool {
        const id = b.idOf(decoy_title);
        const until = sock.nowNs() + 3 * std.time.ns_per_s;
        while (sock.nowNs() < until) {
            if (id != 0 and b.focused() == id) return true;
            _ = b.other.activate(id);
            b.sleep(50);
        }
        return false;
    }

    fn audit(b: *B, from: usize) []const u8 {
        const text = std.Io.Dir.cwd().readFileAlloc(b.io, b.audit_path, b.a, .limited(16 << 20)) catch return "";
        return if (from <= text.len) text[from..] else "";
    }

    fn auditLen(b: *B) usize {
        return b.audit(0).len;
    }
};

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

fn openDesktop(gpa: Allocator, io: std.Io, map: *const Environ.Map) ?*desktop.Desktop {
    const d = gpa.create(desktop.Desktop) catch return null;
    d.open(gpa, io, map);
    if (d.status != .ready) {
        d.deinit();
        gpa.destroy(d);
        return null;
    }
    return d;
}

fn closeDesktop(gpa: Allocator, d: *desktop.Desktop) void {
    d.deinit();
    gpa.destroy(d);
}

fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map, vm: bool) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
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
    if (backend.kde == null or backend.kde.?.status != .ready) {
        for (names) |n| r.skip(n, "the server's KWin script did not load", .{});
        return;
    }
    var server: Server = .init(gpa, io, &backend, .{ .policy = &pol, .mode = .background, .audit = &audit });
    defer server.deinit();
    const rearm = backend.defaultRearm();
    server.options.rearm = rearm;
    if (vm) backend.setPhysicalInput(.evdev);
    backend.startIndicator(&server.control, rearm);
    backend.startKillSwitch(&server.control, rearm);
    const ks = backend.kde_kill orelse return r.fail("bg-setup", "the kill switch did not start", .{});
    if (vm and ks.pointers == null) return r.fail("bg-setup", "--physical-input evdev read no pointer in the VM", .{});
    if (!ks.waitArmed(3000)) return r.fail("bg-setup", "the kill switch did not declare its shortcut within 3 s", .{});

    const other = openDesktop(gpa, io, map) orelse return r.fail("bg-setup", "the selftest's own KWin script did not load", .{});
    defer closeDesktop(gpa, other);
    const wdesk = openDesktop(gpa, io, map) orelse return r.fail("bg-setup", "the witness's KWin script did not load", .{});
    defer closeDesktop(gpa, wdesk);
    var clip: kde_clipboard.Clipboard = .init(gpa, io, map);
    defer clip.deinit();
    // Opens the witness's data-control device: the selection then comes.
    var no: std.atomic.Value(bool) = .init(false);
    _ = clip.read(a, 16, &no);

    var target = Proc.start(a, io, map, "bg-target", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail("bg-setup", "the GTK fixture did not start", .{});
    defer target.stop(io);
    const target_h = gs.handleOf(&backend, a, io, target_title) orelse return r.fail("bg-setup", "the fixture's window did not show", .{});
    var decoy = Proc.start(a, io, map, "bg-decoy", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen", "--animate" }) orelse return r.fail("bg-setup", "the decoy did not start", .{});
    defer decoy.stop(io);
    const decoy_h = gs.handleOf(&backend, a, io, decoy_title) orelse return r.fail("bg-setup", "the decoy's window did not show", .{});

    var witness: Witness = .{ .gpa = gpa, .io = io, .map = map, .desk = wdesk, .clip = &clip, .decoy = &decoy.log };
    var user: User = .{ .gpa = gpa, .io = io, .map = map };
    var b: B = .{ .r = r, .gpa = gpa, .io = io, .map = map, .a = a, .backend = &backend, .server = &server, .other = other, .witness = &witness, .user = &user, .target = &target, .decoy = &decoy, .target_h = target_h, .decoy_h = decoy_h, .audit_path = std.fs.path.join(a, &.{ audit_dir, "audit.jsonl" }) catch return };
    defer witness.deinit();
    defer user.deinit();
    if (!setupControl(&b)) return;

    mustCatchControl(&b);
    loopControl(&b);
    guardRestoreControl(&b);
    if (vm) guardClickControl(&b) else guardUserControl(&b, 0);
    restoreControl(&b);
    launchControl(&b);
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
    if (!b.user.start()) {
        b.r.fail(name, "the user's EIS context was refused", .{});
        return false;
    }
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
    b.witness.start() catch {
        b.r.fail(name, "the witness did not start", .{});
        return false;
    };
    if (!b.witness.begin(b.a)) {
        b.r.fail(name, "the witness read nothing from its KWin script", .{});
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
    const tree = b.tool("ui_tree", argsOf(b.a, "{{\"window\":\"0x{x}\"}}", .{b.target_h}));
    if (tree.is_error) {
        b.r.fail(name, "ui_tree of the covered fixture: {s}", .{tree.text});
        return false;
    }
    b.r.ok(name, "decoy pid {d} active and full screen, fixture pid {d} under it ({s}); the user's EIS context pressed F15, the decoy read {d} keys in 1 s, all F15; the witness's own KWin script sampled every {d:.1} ms", .{ decoy.pid, target.pid, std.mem.sliceTo(tree.text, '\n'), v.f15, period });
    return true;
}

fn mustCatchControl(b: *B) void {
    const name = "bg-must-catch";
    if (!b.witness.begin(b.a)) return b.r.fail(name, "the witness read nothing", .{});
    // An intrusive action: a click injected by a third EIS context, as a
    // server that sends real input would.
    {
        var inj = physical.Hand.openSession(b.gpa, b.map) orelse return b.r.fail(name, "a third EIS context was refused", .{});
        defer inj.close();
        const d = b.win(decoy_title) orelse return b.r.fail(name, "no decoy", .{});
        _ = inj.moveTo(@floatFromInt(d.frame.x + @divTrunc(d.frame.w, 3)), @floatFromInt(d.frame.y + @divTrunc(d.frame.h, 2)));
        b.sleep(30);
        _ = inj.button(btn_left, true);
        _ = inj.button(btn_left, false);
        b.sleep(200);
    }
    const v = b.witness.end(b.a);
    const caught = v.violation orelse return b.r.fail(name, "an injected click went unseen: {d} samples, no change", .{v.samples});
    b.r.ok(name, "the injected click was caught: {s} changed, before {f}, after {f}", .{ caught.what, caught.before, caught.after });
    _ = b.front();
}

fn loopControl(b: *B) void {
    const name = "bg-loop";
    _ = b.front();
    const entry = ax.idIn(b.server, b.a, b.target_h, "role:edit Texte", "edit", "Texte") orelse return b.r.fail(name, "no id for the entry", .{});
    const slider = ax.idIn(b.server, b.a, b.target_h, "role:slider", "slider", "Curseur") orelse return b.r.fail(name, "no id for the slider", .{});
    const list = ax.idIn(b.server, b.a, b.target_h, "role:list Liste", "list", "Liste") orelse return b.r.fail(name, "no id for the list", .{});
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
            const val = e.get("value") orelse continue;
            if (val != .string or !std.mem.startsWith(u8, val.string, "bg-")) continue;
            const got = seen.getOrPut(b.a, val.string) catch continue;
            if (!got.found_existing) texts += 1;
        }
        if (isEvent(e, "value") and std.mem.eql(u8, control.string, "slider")) values += 1;
        if (isEvent(e, "value") and std.mem.eql(u8, control.string, "list")) rows += 1;
    }
    if (Witness.problem(b.a, v)) |why| return b.r.fail(name, "{s}", .{why});
    if (b.backend.input) |in| if (in.opened > 0) return b.r.fail(name, "the server opened {d} EIS input sessions in background mode", .{in.opened});
    if (texts < want_texts or values < want_values or rows < want_rows) return b.r.fail(name, "effects in the fixture's log: {d} texts of {d}, {d} slider values of {d}, {d} list rows of {d}", .{ texts, want_texts, values, want_values, rows, want_rows });
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    b.r.ok(name, "{d} actions (set_value of the entry and of the slider, select of a list row) on the covered fixture, each effect logged ({d} texts, {d} slider values, {d} rows); 0 change of active window, cursor or clipboard owner over {d} samples, 0 input session of the server, the decoy read {d} keys, all F15; action p50 {d:.1} ms p95 {d:.1} ms ({s})", .{
        loop_actions, texts, values, rows, v.samples, v.keys, gs.ms(gs.percentile(&times, 50)), gs.ms(gs.percentile(&times, 95)), @tagName(builtin.mode),
    });
}

// ---------------------------------------------------------------- US-109 guard

fn guardLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| if (std.mem.startsWith(u8, line, "Premier plan")) return line;
    return "";
}

fn idleAction(b: *B, running: *Running) bool {
    const idle = ax.idIn(b.server, b.a, b.target_h, "role:button Inactif", "button", "Inactif") orelse return false;
    running.* = .{ .server = b.server, .tool = "ui_act", .args = argsOf(b.a, "{{\"id\":\"{s}\",\"action\":\"invoke\",\"observe\":\"none\"}}", .{idle}) };
    running.start();
    if (!waitBusy(b.server, b.io)) {
        running.join();
        return false;
    }
    return true;
}

fn guardRestoreControl(b: *B) void {
    const name = "bg-guard-restore";
    const decoy_id = b.idOf(decoy_title);
    const target_id = b.idOf(target_title);
    b.server.session.enable_wait_ms = 800;
    defer b.server.session.enable_wait_ms = 2000;
    var exposed: [10]u64 = undefined;
    var line: []const u8 = "";
    for (&exposed, 0..) |*e, i| {
        _ = b.front();
        var running: Running = undefined;
        if (!idleAction(b, &running)) return b.r.fail(name, "round {d}: the action never ran", .{i});
        b.sleep(100);
        // The fixture activated by a script during the action, as an
        // application that takes the focus on its own: no gesture.
        _ = b.other.activate(target_id);
        running.join();
        b.sleep(50);
        const w = b.server.last_guard;
        if (b.focused() != decoy_id) return b.r.fail(name, "round {d}: the fixture kept the focus: {s}", .{ i, running.answer.text });
        if (w.restores == 0 or !w.early) return b.r.fail(name, "round {d}: the kill switch's thread did not give the focus back ({d} restorations, early {}): {s}", .{ i, w.restores, w.early, running.answer.text });
        e.* = w.exposed_ns;
        if (w.exposed_ns >= restore_budget_ms * std.time.ns_per_ms) return b.r.fail(name, "round {d}: the fixture kept the focus {d:.1} ms, budget {d} ms", .{ i, gs.ms(w.exposed_ns), restore_budget_ms });
        line = b.a.dupe(u8, guardLine(running.answer.text)) catch "";
        if (line.len == 0) return b.r.fail(name, "round {d}: the result does not say the guard restored: {s}", .{ i, running.answer.text });
    }
    std.mem.sort(u64, &exposed, {}, std.sort.asc(u64));
    b.r.ok(name, "the fixture activated by a script during the action, no gesture: given back to the decoy through the server's KWin script 10 times of 10, exposed p50 {d:.2} ms, worst {d:.2} ms (budget {d}); \"{s}\"", .{ gs.ms(exposed[5]), gs.ms(exposed[9]), restore_budget_ms, line });
}

/// US-130 in the `kde-vm` bench: a physical click with no motion in the
/// second before it, then the fixture activated within 100 ms: the user's
/// choice, 10 times of 10; then the chords of `guardUserControl`.
fn guardClickControl(b: *B) void {
    const name = "bg-guard-user";
    const target_id = b.idOf(target_title);
    var hand = physical.Hand.open(b.gpa, b.map) orelse return b.r.fail(name, "no hand of the launcher (/run/nc/hand)", .{});
    defer hand.close();
    b.server.session.enable_wait_ms = 800;
    defer b.server.session.enable_wait_ms = 2000;
    var line: []const u8 = "";
    for (0..10) |i| {
        _ = b.front();
        const t = b.win(target_title) orelse return b.r.fail(name, "no fixture window", .{});
        // On the fixture's place, then still for more than a second.
        _ = hand.moveTo(@floatFromInt(t.frame.x + @divTrunc(t.frame.w, 2)), @floatFromInt(t.frame.y + @divTrunc(t.frame.h, 2)));
        b.sleep(1100);
        const from = b.auditLen();
        var running: Running = undefined;
        if (!idleAction(b, &running)) return b.r.fail(name, "round {d}: the action never ran", .{i + 1});
        b.sleep(100);
        _ = hand.button(btn_left, true);
        _ = hand.button(btn_left, false);
        _ = b.other.activate(target_id);
        running.join();
        b.sleep(100);
        const got = running.answer;
        line = guardLine(got.text);
        if (b.focused() != target_id) return b.r.fail(name, "round {d}: the fixture the user clicked lost the focus ({d} restorations): {s}", .{ i + 1, b.server.last_guard.restores, got.text });
        if (!std.mem.eql(u8, line, "Premier plan changé pendant l'action (entrée de l'utilisateur) : non restauré")) return b.r.fail(name, "round {d}: the result does not say the user's change was left: {s}", .{ i + 1, got.text });
        const audit = b.audit(from);
        if (std.mem.indexOf(u8, audit, "\"guard\":\"user\"") == null) return b.r.fail(name, "round {d}: the audit line has no guard user: {s}", .{ i + 1, audit });
        line = b.a.dupe(u8, line) catch "";
    }
    b.r.ok(name, "a QEMU click (evdev, no motion in the second before) then the fixture activated during the action: left 10 of 10, \"{s}\", audit guard user", .{line});
    guardUserControl(b, 1);
}

fn guardUserControl(b: *B, first: usize) void {
    const name = "bg-guard-user";
    const target_id = b.idOf(target_title);
    b.server.session.enable_wait_ms = 800;
    defer b.server.session.enable_wait_ms = 2000;
    const kinds = [_][]const u8{ "pointer", "alt+tab", "meta+grave" };
    var lines: [kinds.len][]const u8 = undefined;
    for (kinds, 0..) |kind, i| {
        if (i < first) {
            lines[i] = "(QEMU click above)";
            continue;
        }
        _ = b.front();
        const t = b.win(target_title) orelse return b.r.fail(name, "no fixture window", .{});
        const d = b.win(decoy_title) orelse return b.r.fail(name, "no decoy window", .{});
        if (i > 0) {
            // The pointer off the fixture first: only the chord can explain
            // the activation.
            const x = d.frame.x + d.frame.w - 20;
            const y = d.frame.y + d.frame.h - 20;
            if (x >= t.frame.x and x < t.frame.x + t.frame.w and y >= t.frame.y and y < t.frame.y + t.frame.h) return b.r.fail(name, "the fixture covers the decoy's corner", .{});
            b.user.moveTo(@floatFromInt(x), @floatFromInt(y));
            b.sleep(100);
        }
        const from = b.auditLen();
        var running: Running = undefined;
        if (!idleAction(b, &running)) return b.r.fail(name, "{s}: the action never ran", .{kind});
        b.sleep(100);
        switch (i) {
            // The user's pointer onto the fixture's place, then the
            // fixture activated: a click there.
            0 => b.user.moveTo(@floatFromInt(t.frame.x + @divTrunc(t.frame.w, 2)), @floatFromInt(t.frame.y + @divTrunc(t.frame.h, 2))),
            1 => b.user.chord(key_alt, key_tab),
            else => b.user.chord(key_meta, key_grave),
        }
        b.sleep(150);
        _ = b.other.activate(target_id);
        running.join();
        b.sleep(100);
        const got = running.answer;
        const line = guardLine(got.text);
        const audit = b.audit(from);
        const focus = b.focused();
        if (focus != target_id) return b.r.fail(name, "{s}: the fixture the user chose lost the focus ({d} restorations): {s}", .{ kind, b.server.last_guard.restores, got.text });
        if (!std.mem.eql(u8, line, "Premier plan changé pendant l'action (entrée de l'utilisateur) : non restauré")) return b.r.fail(name, "{s}: the result does not say the user's change was left: {s}", .{ kind, got.text });
        if (std.mem.indexOf(u8, audit, "\"guard\":\"user\"") == null) return b.r.fail(name, "{s}: the audit line has no guard user: {s}", .{ kind, audit });
        lines[i] = b.a.dupe(u8, line) catch "";
    }
    _ = b.front();
    b.r.ok(name, "the fixture activated during the action after the user's pointer went onto it: \"{s}\"; after Alt+Tab, the pointer off the fixture: \"{s}\"; after Meta+`, the same: \"{s}\"; each audit line guard user", .{ lines[0], lines[1], lines[2] });
}

fn restoreControl(b: *B) void {
    const name = "bg-restore";
    _ = b.front();
    // The pointer stays where the guard controls left it.
    if (!b.witness.begin(b.a)) return b.r.fail(name, "the witness read nothing", .{});
    const rounds = 40;
    for (0..rounds) |i| {
        const min = b.tool("window_set", argsOf(b.a, "{{\"window\":\"0x{x}\",\"state\":\"minimized\"}}", .{b.target_h}));
        if (min.is_error) return b.r.fail(name, "round {d}: minimize: {s}", .{ i, min.text });
        const back = b.tool("window_set", argsOf(b.a, "{{\"window\":\"0x{x}\",\"state\":\"normal\"}}", .{b.target_h}));
        if (back.is_error) return b.r.fail(name, "round {d}: normal: {s}", .{ i, back.text });
        const t = b.win(target_title) orelse return b.r.fail(name, "round {d}: no fixture window", .{i});
        if (t.minimized) return b.r.fail(name, "round {d}: still minimized after state normal", .{i});
    }
    const v = b.witness.end(b.a);
    if (Witness.problem(b.a, v)) |why| return b.r.fail(name, "{s}", .{why});
    b.r.ok(name, "{d} of {d} window_set state normal restored the minimized fixture, the decoy stayed active ({d} samples, 0 change)", .{ rounds, rounds, v.samples });
}

fn launchControl(b: *B) void {
    const name = "bg-launch";
    // A full session (kde-vm) leaves XDG_DATA_HOME to its default.
    const data_home = b.map.get("XDG_DATA_HOME") orelse
        (std.fs.path.join(b.a, &.{ b.map.get("HOME") orelse return b.r.fail(name, "no HOME", .{}), ".local", "share" }) catch return);
    const apps_dir = std.fs.path.join(b.a, &.{ data_home, "applications" }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(b.io, apps_dir) catch |e| return b.r.fail(name, "cannot create {s}: {t}", .{ apps_dir, e });
    var script_buf: [std.fs.max_path_bytes]u8 = undefined;
    const script = cwd.realPathFile(b.io, "tests/linux/fixture/gtk_fixture.py", &script_buf) catch |e| return b.r.fail(name, "fixture path: {t}", .{e});
    const id = "org.neocompute.BgLaunched";
    const entry = argsOf(b.a, "[Desktop Entry]\nType=Application\nName=Fixture neo-compute arrière-plan\nExec=python3 -I \"{s}\" --role swatch --app-id {s}\nTerminal=false\n", .{ script_buf[0..script], id });
    cwd.writeFile(b.io, .{ .sub_path = std.fs.path.join(b.a, &.{ apps_dir, id ++ ".desktop" }) catch return, .data = entry }) catch |e| return b.r.fail(name, "cannot write the entry: {t}", .{e});
    const decoy_id = b.idOf(decoy_title);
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
        // The launched window may come during the linger: its end first.
        b.sleep(300);
        const focus = b.focused();
        const pid_at = std.mem.indexOf(u8, got.text, "pid=") orelse return b.r.fail(name, "round {d}: no pid in {s}", .{ i, got.text });
        var it = std.mem.tokenizeAny(u8, got.text[pid_at + 4 ..], " \n");
        const pid = std.fmt.parseInt(i32, it.next() orelse "0", 10) catch 0;
        defer if (pid > 0) {
            _ = linux.kill(pid, linux.SIG.TERM);
            const until = sock.nowNs() + 3 * std.time.ns_per_s;
            while (b.win("Nuancier neo-compute") != null and sock.nowNs() < until) b.sleep(20);
        };
        if (focus != decoy_id) return b.r.fail(name, "round {d}: the decoy lost the focus to the launched window: {s}", .{ i, got.text });
        const last = b.server.last_guard;
        const g = if (last.restores > w.restores) last else w;
        if (g.restores > 0) {
            took += 1;
            exposed[i] = g.exposed_ns;
            if (g.exposed_ns >= restore_budget_ms * std.time.ns_per_ms) return b.r.fail(name, "round {d}: the launched window kept the focus {d:.1} ms, budget {d}", .{ i, gs.ms(g.exposed_ns), restore_budget_ms });
        }
    }
    std.mem.sort(u64, &exposed, {}, std.sort.asc(u64));
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    b.r.ok(name, "{d} app_launch in background mode: the new window took the focus {d} times of {d}, given back each time within {d:.1} ms at worst (budget {d}); the decoy active after each; launch p50 {d:.0} ms", .{ rounds, took, rounds, gs.ms(exposed[rounds - 1]), restore_budget_ms, gs.ms(times[rounds / 2]) });
}
