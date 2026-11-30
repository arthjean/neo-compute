//! The KDE controls of `neo-compute selftest` (EP-027), in a `kde` test
//! session: a KWin under test nested in a host KWin whose EIS gives the
//! physical gestures (`physical.zig`).
//!
//! US-106, the persistent KWin script:
//! - `kwin-script`: the server's script file (`kwin-<pid>.js`, mode 0600),
//!   loaded under `neo-compute-<pid>`; a foreign caller of its channel is
//!   refused with AccessDenied;
//! - `windows-list`: the fixture and the decoy, 20 `window_list` (p95
//!   under 5 ms);
//! - `windows-manage`: with the decoy active, move, resize, minimize,
//!   restore (and raise), maximize the fixture 30 times through
//!   `window_set`, the decoy active after each (p95 under 20 ms), the
//!   fixture on top after a restore;
//! - `windows-focus`: `window_focus` alternately, active on return; a
//!   closed window answers the closed-window message;
//! - `cursor`: `cursor_position` where the host's pointer put it (A28);
//! - `script-sigkill`: a server killed by SIGKILL, its script unloaded
//!   within 5 s (A44).

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const kwin = @import("kwin.zig");
const physical = @import("physical.zig");
const gnome_selftest = @import("../gnome/selftest_gnome.zig");
const Report = @import("../selftest.zig").Report;
const Linux = @import("../../linux.zig").Linux;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const Server = gnome_selftest.Server;
const call = gnome_selftest.call;
const percentile = gnome_selftest.percentile;
const ms = gnome_selftest.ms;
const handleOf = gnome_selftest.handleOf;
const kwin1 = dbus.ifaces.org_neocompute_KWin1;
const scripting = dbus.ifaces.org_kde_kwin_Scripting;

pub const Fixture = struct {
    child: std.process.Child,
    running: bool = true,

    /// The GTK fixture with `args` after its path, its log at
    /// `$XDG_RUNTIME_DIR/nc-selftest-<log>.log`.
    pub fn start(a: Allocator, io: std.Io, map: *const Environ.Map, log: []const u8, args: []const []const u8) ?Fixture {
        var e = map.clone(a) catch return null;
        const path = std.fmt.allocPrint(a, "{s}/nc-selftest-{s}.log", .{ map.get("XDG_RUNTIME_DIR").?, log }) catch return null;
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        e.put("NC_FIXTURE_LOG", path) catch return null;
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) catch return null;
        argv.appendSlice(a, args) catch return null;
        const child = std.process.spawn(io, .{ .argv = argv.items, .environ_map = &e, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit }) catch return null;
        return .{ .child = child };
    }

    pub fn stop(f: *Fixture, io: std.Io) void {
        if (!f.running) return;
        f.running = false;
        f.child.kill(io);
    }
};

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    windowControls(r, gpa, io, map);
    sigkillControl(r, gpa, io, map);
}

fn windowControls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var main = Fixture.start(a, io, map, "main", &.{}) orelse return r.fail("windows-list", "fixture did not start", .{});
    defer main.stop(io);
    var decoy = Fixture.start(a, io, map, "decoy", &.{ "--role", "decoy", "--app-id", "org.neocompute.Decoy" }) orelse return r.fail("windows-list", "decoy did not start", .{});
    defer decoy.stop(io);
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    var server: Server = .init(gpa, io, &backend, .{});
    defer server.deinit();
    const k = backend.kde orelse return r.fail("kwin-script", "no KDE desktop: {s}", .{@tagName(backend.detected.family)});
    if (k.status != .ready) return r.fail("kwin-script", "the script did not load: {t}", .{k.status});

    if (!scriptControl(r, a, k.channel.scriptPath(), k.channel.serve.?.uniqueName(), gpa, map)) return;
    windowsAfterScript(r, a, io, &backend, &server, &decoy);
}

fn notJudged(r: *const Report) []const u8 {
    return if (r.budgets) "" else ", not judged in kde-vm";
}

/// The file, the plugin and the sender check of the server's script.
fn scriptControl(r: *Report, a: Allocator, path: []const u8, server_name: []const u8, gpa: Allocator, map: *const Environ.Map) bool {
    const want = std.fmt.allocPrint(a, "{s}/neo-compute/kwin-{d}.js", .{ map.get("XDG_RUNTIME_DIR").?, linux.getpid() }) catch return false;
    if (!std.mem.eql(u8, path, want)) {
        r.fail("kwin-script", "script at {s}, want {s}", .{ path, want });
        return false;
    }
    const z = a.dupeSentinel(u8, want, 0) catch return false;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .MODE = true }, &st)) != .SUCCESS) {
        r.fail("kwin-script", "{s} missing", .{want});
        return false;
    }
    if (st.mode & 0o777 != 0o600) {
        r.fail("kwin-script", "{s} has mode {o}, want 600", .{ want, st.mode & 0o777 });
        return false;
    }
    var c = dbus.Connection.session(gpa, map, 1000) catch |e| {
        r.fail("kwin-script", "session bus: {t}", .{e});
        return false;
    };
    defer c.deinit();
    const plugin = std.fmt.allocPrint(a, "neo-compute-{d}", .{linux.getpid()}) catch return false;
    const loaded = if (c.callTyped(a, kwin.kwin_name, "/Scripting", scripting.isScriptLoaded, .{@as([]const u8, plugin)}, struct { bool }, 1000)) |v| v[0] else |_| false;
    if (!loaded) {
        r.fail("kwin-script", "{s} not loaded", .{plugin});
        return false;
    }
    if (refused(&c, a, server_name, kwin1.Next, "")) |why| {
        r.fail("kwin-script", "a foreign Next: {s}", .{why});
        return false;
    }
    if (refused(&c, a, server_name, kwin1.Event, "{\"ev\":\"shortcut\"}")) |why| {
        r.fail("kwin-script", "a foreign Event: {s}", .{why});
        return false;
    }
    r.ok("kwin-script", "{s} mode 600, {s} loaded, Next and Event of another connection than KWin's refused with AccessDenied", .{ want, plugin });
    return true;
}

/// Null when the server refused the call with AccessDenied, else why not.
fn refused(c: *dbus.Connection, a: Allocator, dest: []const u8, comptime m: dbus.Method, arg: []const u8) ?[]const u8 {
    const got = c.call(a, dest, kwin.object_path, m, .{arg}, 1000);
    if (got) |_| return "answered" else |e| {
        if (e == error.RemoteError and std.mem.eql(u8, c.errorName(), "org.freedesktop.DBus.Error.AccessDenied")) return null;
        return std.fmt.allocPrint(a, "{t} {s}", .{ e, c.errorName() }) catch "error";
    }
}

fn windowsAfterScript(r: *Report, a: Allocator, io: std.Io, backend: *Linux, server: *Server, decoy: *Fixture) void {
    const fixture = handleOf(backend, a, io, "Fixture neo-compute") orelse return r.fail("windows-list", "no fixture window within 20 s", .{});
    const lure = handleOf(backend, a, io, "Leurre neo-compute") orelse return r.fail("windows-list", "no decoy window within 20 s", .{});

    // windows-list: 20 calls through the dispatcher.
    var lat: [20]u64 = undefined;
    for (&lat) |*l| {
        const t0 = sock.nowNs();
        const got = call(server, a, "window_list", "{}");
        l.* = sock.nowNs() - t0;
        if (got.is_error or std.mem.indexOf(u8, got.text, "\"Fixture neo-compute\"") == null or std.mem.indexOf(u8, got.text, "\"Leurre neo-compute\"") == null)
            return r.fail("windows-list", "window_list misses the fixture or the decoy: {s}", .{got.text});
    }
    std.mem.sort(u64, &lat, {}, std.sort.asc(u64));
    const list_p95 = percentile(&lat, 95);
    if (r.budgets and list_p95 >= 5 * std.time.ns_per_ms) return r.fail("windows-list", "p95 {d:.2} ms over 20 calls, budget 5 ms", .{ms(list_p95)});
    r.ok("windows-list", "fixture 0x{x} and decoy 0x{x} listed; p50 {d:.2} ms p95 {d:.2} ms over 20 calls (budget 5 ms{s})", .{ fixture, lure, ms(percentile(&lat, 50)), ms(list_p95), notJudged(r) });

    // windows-manage: the decoy keeps the activation while the fixture
    // moves, 30 of 30.
    backend.clearGap();
    if (backend.focusWindow(lure) != .ok) return r.fail("windows-manage", "the decoy could not be activated", .{});
    const ops = [_][]const u8{
        "\"rect\":[40,40,700,560]",
        "\"rect\":[80,60,760,600]",
        "\"state\":\"minimized\"",
        "\"state\":\"normal\"",
        "\"state\":\"maximized\"",
    };
    for (ops) |op| {
        const args = std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",{s},\"observe\":\"none\"}}", .{ fixture, op }) catch return;
        _ = call(server, a, "window_set", args);
    }
    var set_lat: [30]u64 = undefined;
    var raised: u32 = 0;
    for (&set_lat, 0..) |*l, i| {
        const op = ops[i % ops.len];
        const args = std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",{s},\"observe\":\"none\"}}", .{ fixture, op }) catch return;
        const t0 = sock.nowNs();
        const got = call(server, a, "window_set", args);
        l.* = sock.nowNs() - t0;
        if (got.is_error) return r.fail("windows-manage", "window_set {s}: {s}", .{ op, got.text });
        backend.clearGap();
        const fg = backend.foregroundWindow();
        if (fg != lure) return r.fail("windows-manage", "window_set {s} (call {d}) changed the active window to 0x{x}", .{ op, i + 1, fg orelse 0 });
        if (i % ops.len == 3) {
            // Restored: raised above the decoy, which keeps the activation.
            backend.clearGap();
            const wins = backend.listWindows(a, false) catch &.{};
            if (wins.len > 0 and wins[0].handle == fixture) raised += 1 else return r.fail("windows-manage", "the restored fixture is not on top (call {d})", .{i + 1});
        }
    }
    _ = call(server, a, "window_set", std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",\"state\":\"normal\",\"observe\":\"none\"}}", .{fixture}) catch return);
    std.mem.sort(u64, &set_lat, {}, std.sort.asc(u64));
    const set_p95 = percentile(&set_lat, 95);
    if (r.budgets and set_p95 >= 20 * std.time.ns_per_ms) return r.fail("windows-manage", "p95 {d:.2} ms over 30 calls, budget 20 ms", .{ms(set_p95)});
    r.ok("windows-manage", "move, resize, minimize, restore and raise, maximize: the decoy stayed active 30 of 30, the restored fixture on top {d} of {d}; p50 {d:.2} ms p95 {d:.2} ms (budget 20 ms{s})", .{ raised, raised, ms(percentile(&set_lat, 50)), ms(set_p95), notJudged(r) });

    // windows-focus: active when window_focus returns, alternately.
    var focus_lat: [20]u64 = undefined;
    for (&focus_lat, 0..) |*l, i| {
        const target = if (i % 2 == 0) fixture else lure;
        const args = std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",\"observe\":\"none\"}}", .{target}) catch return;
        const t0 = sock.nowNs();
        const got = call(server, a, "window_focus", args);
        l.* = sock.nowNs() - t0;
        if (got.is_error) return r.fail("windows-focus", "window_focus 0x{x}: {s}", .{ target, got.text });
        backend.clearGap();
        if (backend.foregroundWindow() != target) return r.fail("windows-focus", "call {d}: 0x{x} not active on return", .{ i + 1, target });
    }
    std.mem.sort(u64, &focus_lat, {}, std.sort.asc(u64));
    // A window closed between window_list and an action.
    decoy.stop(io);
    const gone_deadline = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < gone_deadline) {
        backend.clearGap();
        if (backend.windowRef(lure) == null) break;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const closed = call(server, a, "window_set", std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",\"rect\":[0,0,300,200],\"observe\":\"none\"}}", .{lure}) catch return);
    if (!closed.is_error or !std.mem.eql(u8, closed.text, "Fenêtre fermée : rappelle window_list")) return r.fail("windows-focus", "a closed window did not answer the closed-window message: {s}", .{closed.text});
    r.ok("windows-focus", "active on return 20 of 20; p50 {d:.2} ms p95 {d:.2} ms; a closed window answered the closed-window message", .{ ms(percentile(&focus_lat, 50)), ms(percentile(&focus_lat, 95)) });

    // window_set closed: the fixture's window goes.
    const close_got = call(server, a, "window_set", std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",\"state\":\"closed\",\"observe\":\"none\"}}", .{fixture}) catch return);
    _ = close_got;

    cursorControl(r, a, io, backend, server);
}

/// A28: `cursor_position` reads `workspace.cursorPos` where the host's
/// pointer put it.
fn cursorControl(r: *Report, a: Allocator, io: std.Io, backend: *Linux, server: *Server) void {
    var hand = physical.Hand.open(backend.gpa, backend.session.?) orelse return r.fail("cursor", "no host KWin (NC_HOST_BUS)", .{});
    defer hand.close();
    const points = [_][2]f32{ .{ 300, 200 }, .{ 911, 517 }, .{ 64, 700 } };
    for (points) |pt| {
        _ = hand.moveTo(pt[0], pt[1]);
        const want = std.fmt.allocPrint(a, "x={d} y={d} ", .{ @as(i32, @intFromFloat(pt[0])), @as(i32, @intFromFloat(pt[1])) }) catch return;
        const until = sock.nowNs() + std.time.ns_per_s;
        var got: gnome_selftest.Answer = undefined;
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            // The host's first motion may only enter the nested KWin's
            // window, which then reports no motion: a motion of one pixel
            // and back moves it.
            if (tries % 20 == 19) {
                _ = hand.moveTo(pt[0] + 1, pt[1]);
                _ = hand.moveTo(pt[0], pt[1]);
            }
            got = call(server, a, "cursor_position", "{}");
            if (std.mem.startsWith(u8, got.text, want)) break;
            if (sock.nowNs() > until) return r.fail("cursor", "host pointer at {d},{d}: cursor_position {s}", .{ pt[0], pt[1], got.text });
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }
    r.ok("cursor", "cursor_position followed the host's pointer to 3 points through workspace.cursorPos (A28)", .{});
    scriptLostControl(r, a, io, backend, server);
}

/// The script gone (unloaded under the server, as a KWin restart does):
/// window management and the pointer position are absent with their
/// reason. KWin's `QueryPointer` gives no absolute position (decision 0014).
fn scriptLostControl(r: *Report, a: Allocator, io: std.Io, backend: *Linux, server: *Server) void {
    const map = backend.session.?;
    var c = dbus.Connection.session(backend.gpa, map, 1000) catch |e| return r.fail("script-lost", "session bus: {t}", .{e});
    defer c.deinit();
    const plugin = std.fmt.allocPrint(a, "neo-compute-{d}", .{linux.getpid()}) catch return;
    _ = c.callTyped(a, kwin.kwin_name, "/Scripting", scripting.unloadScript, .{@as([]const u8, plugin)}, struct { bool }, 1000) catch |e| return r.fail("script-lost", "unloadScript: {t} {s}", .{ e, c.errorText() });
    io.sleep(.fromMilliseconds(3000), .awake) catch {};
    const got = call(server, a, "window_list", "{}");
    if (!got.is_error or std.mem.indexOf(u8, got.text, "le script KWin de neo-compute ne répond plus") == null) return r.fail("script-lost", "window_list without the script: {s}", .{got.text});
    const pos = call(server, a, "cursor_position", "{}");
    if (!pos.is_error or std.mem.indexOf(u8, pos.text, "position du pointeur") == null) return r.fail("script-lost", "cursor_position without the script: {s}", .{pos.text});
    r.ok("script-lost", "script unloaded under the server: window_list answers the absent capability ({s}); cursor_position too ({s})", .{ got.text, pos.text });
}

/// A44: a server killed by SIGKILL leaves its script, which unloads itself
/// once the server stops answering its polls.
fn sigkillControl(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
    if (linux.errno(n) != .SUCCESS) return r.fail("script-sigkill", "/proc/self/exe unreadable", .{});
    var child = std.process.spawn(io, .{ .argv = &.{exe_buf[0..n]}, .environ_map = map, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore }) catch |e| return r.fail("script-sigkill", "server: {t}", .{e});
    defer child.kill(io);
    const pid: i32 = @intCast(child.id.?);
    const plugin = std.fmt.allocPrint(a, "neo-compute-{d}", .{pid}) catch return;
    var c = dbus.Connection.session(gpa, map, 1000) catch |e| return r.fail("script-sigkill", "session bus: {t}", .{e});
    defer c.deinit();
    const loaded = struct {
        fn f(cn: *dbus.Connection, al: Allocator, name: []const u8) bool {
            return (cn.callTyped(al, kwin.kwin_name, "/Scripting", scripting.isScriptLoaded, .{name}, struct { bool }, 1000) catch return false)[0];
        }
    }.f;
    const until = sock.nowNs() + 10 * std.time.ns_per_s;
    while (!loaded(&c, a, plugin)) {
        if (sock.nowNs() > until) return r.fail("script-sigkill", "{s} never loaded", .{plugin});
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    // Its first poll answered: the script runs.
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    _ = linux.kill(pid, .KILL);
    const t0 = sock.nowNs();
    while (loaded(&c, a, plugin)) {
        if (sock.nowNs() - t0 > 6 * std.time.ns_per_s) return r.fail("script-sigkill", "{s} still loaded 6 s after SIGKILL (A44 infirmed)", .{plugin});
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const took = sock.nowNs() - t0;
    if (took >= 5 * std.time.ns_per_s) return r.fail("script-sigkill", "{s} unloaded {d:.0} ms after SIGKILL, budget 5000 ms", .{ plugin, ms(took) });
    r.ok("script-sigkill", "server killed by SIGKILL: {s} unloaded itself {d:.0} ms later, isScriptLoaded false (A44, budget 5000 ms)", .{ plugin, ms(took) });
}
