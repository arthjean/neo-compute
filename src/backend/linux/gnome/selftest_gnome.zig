//! The GNOME controls of `neo-compute selftest` (EP-022), in a gnome test
//! session of tools/linux-session:
//!
//! - `extension`: a foreign owner of org.neocompute.Shell1 is refused,
//!   `setup` and `setup --uninstall` twice each leave the same state, the
//!   private Shell restarted loads the extension, the table shows it, and a
//!   caller other than this binary gets AccessDenied (US-082).
//! - `windows-list`: window_list gives the fixture and the decoy, 20 calls
//!   under 5 ms at p95 (US-084).
//! - `windows-manage`: window_set moves, resizes, minimizes, restores and
//!   maximizes without changing the focused window, 20 of 20, under 20 ms
//!   at p95 (US-084).
//! - `windows-focus`: window_focus leaves the window focused when it
//!   returns, 20 of 20, without an activation token (US-084).
//! - `displays`: the virtual monitor at temporary scales 2 then 1.5, its
//!   logical size 960x540 then 1280x720, and back to 1 (US-085, A30).
//! - `input-classify`: injected EI input is classified injected, a
//!   simulated gesture physical, and the pointer reads back where EI put it
//!   (US-083, US-084).

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const display = core.display;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("shell.zig");
const channel = @import("channel.zig");
const extension = @import("extension.zig");
const setup = @import("setup.zig");
const dconf = @import("dconf.zig");
const displays = @import("displays.zig");
const Injector = @import("injector.zig").Injector;
const quiet_key = @import("injector.zig").quiet_key;
const instrument = @import("instrument.zig");
const Report = @import("../selftest.zig").Report;
const Linux = @import("../../linux.zig").Linux;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const Server = core.mcp.Server(Linux, core.tools.all);

pub fn percentile(sorted: []const u64, p: usize) u64 {
    return sorted[@min(sorted.len - 1, (sorted.len * p + 99) / 100 - 1)];
}

pub fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// One tools/call through the dispatcher: its text and whether it is an
/// error.
pub const Answer = struct { text: []const u8, is_error: bool };

pub fn call(server: *Server, a: Allocator, tool: []const u8, args: []const u8) Answer {
    var out: std.Io.Writer.Allocating = .init(a);
    const line = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ tool, args }) catch return .{ .text = "oom", .is_error = true };
    server.handleMessage(line, &out.writer) catch return .{ .text = "dispatch failed", .is_error = true };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{}) catch return .{ .text = out.written(), .is_error = true };
    const result = parsed.object.get("result") orelse return .{ .text = out.written(), .is_error = true };
    const content = result.object.get("content").?.array.items;
    const text = if (content.len > 0) content[0].object.get("text").?.string else "";
    const is_error = if (result.object.get("isError")) |v| v.bool else false;
    return .{ .text = text, .is_error = is_error };
}

/// Asks the launcher for a new GNOME Shell and waits for it.
pub fn restartShell(a: Allocator, io: std.Io, map: *const Environ.Map) ?[]const u8 {
    const rt = map.get("XDG_RUNTIME_DIR") orelse return "no XDG_RUNTIME_DIR";
    const request = std.fmt.allocPrint(a, "{s}/nc/restart-compositor", .{rt}) catch return "oom";
    const done = std.fmt.allocPrint(a, "{s}/nc/restart-compositor.done", .{rt}) catch return "oom";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(io, done) catch {};
    cwd.writeFile(io, .{ .sub_path = request, .data = "" }) catch return "cannot write the restart request";
    const deadline = sock.nowNs() + 90 * std.time.ns_per_s;
    while (sock.nowNs() < deadline) {
        if (cwd.readFileAlloc(io, done, a, .limited(4096))) |text| {
            cwd.deleteFile(io, done) catch {};
            return if (std.mem.eql(u8, text, "ok")) null else text;
        } else |_| {}
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return "the launcher did not restart the Shell within 90 s (is this a session of tools/linux-session?)";
}

fn enabledHas(a: Allocator, io: std.Io, map: *const Environ.Map) bool {
    const r = dconf.read(a, io, map, setup.enabled_path, "org.gnome.shell", "enabled-extensions") catch return false;
    const v = r.value orelse return false;
    if (v != .strings) return false;
    var n: usize = 0;
    for (v.strings) |s| if (std.mem.eql(u8, s, extension.uuid)) {
        n += 1;
    };
    return n == 1;
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// `extension` (US-082). Returns whether the extension is ready after.
pub fn extensionControl(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) bool {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var bus = dbus.Connection.session(gpa, map, 1000) catch |e| {
        r.fail("extension", "session bus: {t}", .{e});
        return false;
    };
    defer bus.deinit();

    // A name taken by someone else than the Shell is never used.
    {
        var squatter = dbus.Connection.session(gpa, map, 1000) catch return false;
        defer squatter.deinit();
        const owned = squatter.requestName(a, shell.bus_name, 1000) catch false;
        if (!owned) {
            r.fail("extension", "the extension already runs before setup: not a fresh test session", .{});
            return false;
        }
        var backend: Linux = .initSession(gpa, io, map);
        defer backend.deinit();
        var server: Server = .init(gpa, io, &backend, .{});
        defer server.deinit();
        const got = call(&server, a, "window_list", "{}");
        const want = "Linux (gnome) : liste des fenêtres indisponible, org.neocompute.Shell1 n'appartient pas à GNOME Shell.";
        if (!got.is_error or !std.mem.startsWith(u8, got.text, want)) {
            r.fail("extension", "a foreign owner of {s} was not refused: {s}", .{ shell.bus_name, got.text });
            return false;
        }
    }

    // setup twice, --uninstall twice, setup again: the same state each time.
    const dir = (setup.folder(a, map) catch null) orelse {
        r.fail("extension", "no XDG_DATA_HOME", .{});
        return false;
    };
    var discard: std.Io.Writer.Allocating = .init(a);
    for (0..2) |i| {
        discard.clearRetainingCapacity();
        if (setup.run(gpa, io, map, &discard.writer, false) != 0) {
            r.fail("extension", "setup #{d} failed: {s}", .{ i + 1, discard.written() });
            return false;
        }
        if (!enabledHas(a, io, map) or !exists(io, std.fs.path.join(a, &.{ dir, "trusted-exe" }) catch "")) {
            r.fail("extension", "after setup #{d}: enabled-extensions holds the UUID {s} times or files are missing", .{ i + 1, if (enabledHas(a, io, map)) "once" else "not once" });
            return false;
        }
    }
    const after_setup = discard.written();
    if (std.mem.indexOf(u8, after_setup, setup.relogin) == null) {
        r.fail("extension", "setup did not ask to log in again while the Shell had not loaded the extension: {s}", .{after_setup});
        return false;
    }
    for (0..2) |i| {
        discard.clearRetainingCapacity();
        if (setup.run(gpa, io, map, &discard.writer, true) != 0) {
            r.fail("extension", "setup --uninstall #{d} failed: {s}", .{ i + 1, discard.written() });
            return false;
        }
        const r2 = dconf.read(a, io, map, setup.enabled_path, "org.gnome.shell", "enabled-extensions") catch return false;
        const still = if (r2.value) |v| v == .strings and for (v.strings) |s| {
            if (std.mem.eql(u8, s, extension.uuid)) break true;
        } else false else false;
        if (still or exists(io, dir)) {
            r.fail("extension", "after setup --uninstall #{d}: the UUID or the folder remains", .{i + 1});
            return false;
        }
    }
    discard.clearRetainingCapacity();
    if (setup.run(gpa, io, map, &discard.writer, false) != 0) {
        r.fail("extension", "setup failed: {s}", .{discard.written()});
        return false;
    }

    // The Shell loads the extension at its start only.
    if (restartShell(a, io, map)) |why| {
        r.fail("extension", "Shell restart: {s}", .{why});
        return false;
    }
    var status: shell.Status = .absent;
    var owner_buf: [64]u8 = undefined;
    var owner_len: usize = 0;
    const deadline = sock.nowNs() + 20 * std.time.ns_per_s;
    while (sock.nowNs() < deadline) {
        status = shell.probe(a, &bus, &owner_buf, &owner_len);
        if (status == .ready) break;
        io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    if (status != .ready) {
        r.fail("extension", "the restarted Shell did not serve the extension within 20 s: {t}", .{status});
        return false;
    }
    discard.clearRetainingCapacity();
    _ = setup.run(gpa, io, map, &discard.writer, false);
    if (std.mem.indexOf(u8, discard.written(), "GNOME Shell a chargé l'extension à la version") == null) {
        r.fail("extension", "setup after the restart does not see the loaded extension: {s}", .{discard.written()});
        return false;
    }

    // The table shows it.
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    backend.writeCapabilities(r.log) catch {};
    if (!backend.caps.has(.helper) or !backend.caps.has(.window_list)) {
        r.fail("extension", "the capability table does not show the extension", .{});
        return false;
    }

    // Any other caller is refused.
    const foreign = std.process.run(a, io, .{ .argv = &.{ "gdbus", "call", "--session", "--dest", shell.bus_name, "--object-path", shell.object_path, "--method", "org.neocompute.Shell1.ListWindows" } }) catch |e| {
        r.fail("extension", "gdbus: {t}", .{e});
        return false;
    };
    if (std.mem.indexOf(u8, foreign.stderr, "org.freedesktop.DBus.Error.AccessDenied") == null) {
        r.fail("extension", "a gdbus caller was not refused: {s}{s}", .{ foreign.stdout, foreign.stderr });
        return false;
    }
    r.ok("extension", "a foreign owner refused, setup and --uninstall twice each idempotent, Shell restarted, extension {s} served by {s}, gdbus refused with AccessDenied", .{ extension.version, owner_buf[0..owner_len] });
    return true;
}

// ---------------------------------------------------------------- fixtures

const Fixture = struct {
    child: std.process.Child,
    running: bool = true,

    /// The GTK fixture, or its decoy role; `exe` runs it under another
    /// interpreter path (a copy of python3 named as a protected process).
    fn start(a: Allocator, io: std.Io, map: *const Environ.Map, decoy: bool, exe: ?[]const u8) ?Fixture {
        var e = map.clone(a) catch return null;
        const log = std.fmt.allocPrint(a, "{s}/nc-selftest-{s}.log", .{ map.get("XDG_RUNTIME_DIR").?, if (decoy) "decoy" else "main" }) catch return null;
        e.put("NC_FIXTURE_LOG", log) catch return null;
        const python = exe orelse "python3";
        const argv: []const []const u8 = if (decoy)
            &.{ python, "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--app-id", "org.neocompute.Decoy" }
        else
            &.{ python, "-I", "tests/linux/fixture/gtk_fixture.py" };
        const child = std.process.spawn(io, .{ .argv = argv, .environ_map = &e, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit }) catch return null;
        return .{ .child = child };
    }

    fn stop(f: *Fixture, io: std.Io) void {
        if (!f.running) return;
        f.running = false;
        f.child.kill(io);
    }
};

/// A copy of python3 named `name` in the session's runtime folder: a
/// process whose executable is that name (`/proc/<pid>/exe`).
fn pythonNamed(a: Allocator, io: std.Io, map: *const Environ.Map, name: []const u8) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.os.linux.readlink("/usr/bin/python3", &buf, buf.len);
    if (std.os.linux.errno(n) != .SUCCESS) return null;
    const target = buf[0..n];
    const real = if (std.fs.path.isAbsolute(target)) target else std.fs.path.join(a, &.{ "/usr/bin", target }) catch return null;
    const dir = std.fmt.allocPrint(a, "{s}/nc-protected", .{map.get("XDG_RUNTIME_DIR") orelse return null}) catch return null;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch return null;
    const dest = std.fs.path.join(a, &.{ dir, name }) catch return null;
    // The copy keeps the source's mode, executable included.
    cwd.copyFile(real, cwd, dest, io, .{}) catch return null;
    return dest;
}

/// The handle of the window titled `title`, waiting up to 20 s.
pub fn handleOf(backend: *Linux, a: Allocator, io: std.Io, title: []const u8) ?u64 {
    const deadline = sock.nowNs() + 20 * std.time.ns_per_s;
    while (sock.nowNs() < deadline) {
        backend.clearGap();
        const wins = backend.listWindows(a, false) catch &.{};
        for (wins) |w| if (std.mem.eql(u8, w.title, title)) return w.handle;
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return null;
}

pub fn windowsControls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var main = Fixture.start(a, io, map, false, null) orelse return r.fail("windows-list", "fixture did not start", .{});
    defer main.stop(io);
    var decoy = Fixture.start(a, io, map, true, null) orelse return r.fail("windows-list", "decoy did not start", .{});
    defer decoy.stop(io);
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    var server: Server = .init(gpa, io, &backend, .{});
    defer server.deinit();
    const fixture = handleOf(&backend, a, io, "Fixture neo-compute") orelse return r.fail("windows-list", "no fixture window within 20 s", .{});
    const lure = handleOf(&backend, a, io, "Leurre neo-compute") orelse return r.fail("windows-list", "no decoy window within 20 s", .{});

    // windows-list: 20 calls through the dispatcher.
    var lat: [20]u64 = undefined;
    for (&lat) |*l| {
        const t0 = sock.nowNs();
        const got = call(&server, a, "window_list", "{}");
        l.* = sock.nowNs() - t0;
        if (got.is_error or std.mem.indexOf(u8, got.text, "\"Fixture neo-compute\"") == null or std.mem.indexOf(u8, got.text, "\"Leurre neo-compute\"") == null)
            return r.fail("windows-list", "window_list misses the fixture or the decoy: {s}", .{got.text});
    }
    std.mem.sort(u64, &lat, {}, std.sort.asc(u64));
    const list_p95 = percentile(&lat, 95);
    if (list_p95 >= 5 * std.time.ns_per_ms) return r.fail("windows-list", "p95 {d:.2} ms over 20 calls, budget 5 ms", .{ms(list_p95)});
    r.ok("windows-list", "fixture 0x{x} and decoy 0x{x} listed; p50 {d:.2} ms p95 {d:.2} ms over 20 calls (budget 5 ms)", .{ fixture, lure, ms(percentile(&lat, 50)), ms(list_p95) });

    // windows-manage: the decoy keeps the focus while the fixture moves.
    backend.clearGap();
    const took = backend.focusWindow(lure);
    if (took != .ok) {
        backend.clearGap();
        return r.fail("windows-manage", "the decoy could not take the focus ({t}; focused 0x{x}; {s})", .{ took, backend.foregroundWindow() orelse 0, backend.refused orelse backend.missing orelse "" });
    }
    const ops = [_][]const u8{
        // Screenshot pixels (1920x1080 shows as 1280x720), above the
        // fixture's minimum size.
        "\"rect\":[40,40,700,560]",
        "\"rect\":[80,60,760,600]",
        "\"state\":\"minimized\"",
        "\"state\":\"normal\"",
        "\"state\":\"maximized\"",
    };
    // One unmeasured round first: a GTK window's first resize to a larger
    // size allocates its buffers (about 100 ms, measured), and each resize
    // is then applied at the client's next frame (about 12 ms at 60 Hz).
    for (ops) |op| {
        const args = std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",{s},\"observe\":\"none\"}}", .{ fixture, op }) catch return;
        _ = call(&server, a, "window_set", args);
    }
    var set_lat: [20]u64 = undefined;
    var op_max: [ops.len]u64 = @splat(0);
    var op_text: [ops.len][]const u8 = @splat("");
    for (&set_lat, 0..) |*l, i| {
        const args = std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",{s},\"observe\":\"none\"}}", .{ fixture, ops[i % ops.len] }) catch return;
        const t0 = sock.nowNs();
        const got = call(&server, a, "window_set", args);
        l.* = sock.nowNs() - t0;
        if (got.is_error) return r.fail("windows-manage", "window_set {s}: {s}", .{ ops[i % ops.len], got.text });
        if (l.* > op_max[i % ops.len]) {
            op_max[i % ops.len] = l.*;
            op_text[i % ops.len] = got.text;
        }
        backend.clearGap();
        const fg = backend.foregroundWindow();
        if (fg != lure) return r.fail("windows-manage", "window_set {s} (call {d}) changed the focused window to 0x{x}", .{ ops[i % ops.len], i + 1, fg orelse 0 });
    }
    // The fixture ends restored for the next control.
    _ = call(&server, a, "window_set", std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",\"state\":\"normal\",\"observe\":\"none\"}}", .{fixture}) catch return);
    const order = set_lat;
    std.mem.sort(u64, &set_lat, {}, std.sort.asc(u64));
    const set_p95 = percentile(&set_lat, 95);
    if (set_p95 >= 20 * std.time.ns_per_ms) {
        for (ops, op_max, op_text) |op, m, t| r.log.print("selftest: windows-manage {s}: slowest {d:.2} ms: {s}\n", .{ op, ms(m), t }) catch {};
        for (order, 0..) |l, i| r.log.print("selftest: windows-manage call {d} {s}: {d:.2} ms\n", .{ i + 1, ops[i % ops.len], ms(l) }) catch {};
        return r.fail("windows-manage", "p95 {d:.2} ms over 20 calls, budget 20 ms", .{ms(set_p95)});
    }
    r.ok("windows-manage", "move, resize, minimize, restore, maximize: the decoy kept the focus 20 of 20; p50 {d:.2} ms p95 {d:.2} ms (budget 20 ms)", .{ ms(percentile(&set_lat, 50)), ms(set_p95) });

    // windows-focus: focused when window_focus returns, alternately.
    var focus_lat: [20]u64 = undefined;
    for (&focus_lat, 0..) |*l, i| {
        const target = if (i % 2 == 0) fixture else lure;
        const args = std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",\"observe\":\"none\"}}", .{target}) catch return;
        const t0 = sock.nowNs();
        const got = call(&server, a, "window_focus", args);
        l.* = sock.nowNs() - t0;
        if (got.is_error) return r.fail("windows-focus", "window_focus 0x{x}: {s}", .{ target, got.text });
        backend.clearGap();
        if (backend.foregroundWindow() != target) return r.fail("windows-focus", "call {d}: 0x{x} not focused on return", .{ i + 1, target });
    }
    std.mem.sort(u64, &focus_lat, {}, std.sort.asc(u64));
    r.ok("windows-focus", "focused on return 20 of 20, no activation token; p50 {d:.2} ms p95 {d:.2} ms", .{ ms(percentile(&focus_lat, 50)), ms(percentile(&focus_lat, 95)) });

    // A window closed between window_list and an action: the existing
    // closed-window message.
    decoy.stop(io);
    const gone_deadline = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < gone_deadline) {
        backend.clearGap();
        if (backend.windowRef(lure) == null) break;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const closed = call(&server, a, "window_set", std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",\"rect\":[0,0,300,200],\"observe\":\"none\"}}", .{lure}) catch return);
    if (!closed.is_error or !std.mem.eql(u8, closed.text, "Fenêtre fermée : rappelle window_list")) return r.fail("windows-focus", "a closed window did not answer the closed-window message: {s}", .{closed.text});

    // A window of a protected process: the force close is refused.
    const portal = pythonNamed(a, io, map, "xdg-desktop-portal") orelse return r.fail("windows-protected", "cannot copy python3", .{});
    var guarded = Fixture.start(a, io, map, true, portal) orelse return r.fail("windows-protected", "the fixture did not start under {s}", .{portal});
    defer guarded.stop(io);
    const target = handleOf(&backend, a, io, "Leurre neo-compute") orelse return r.fail("windows-protected", "no window of the protected process within 20 s", .{});
    const refused = call(&server, a, "window_set", std.fmt.allocPrint(a, "{{\"window\":\"0x{x}\",\"state\":\"closed\",\"force\":true,\"observe\":\"none\"}}", .{target}) catch return);
    const want = "Fermeture forcée refusée : xdg-desktop-portal est protégé";
    if (!refused.is_error or !std.mem.eql(u8, refused.text, want)) return r.fail("windows-protected", "force close of a protected process: {s}", .{refused.text});
    backend.clearGap();
    if (backend.windowRef(target) == null) return r.fail("windows-protected", "the protected window was closed", .{});
    r.ok("windows-protected", "a closed window answered the closed-window message; force close of an xdg-desktop-portal window refused, the window still open", .{});
}

pub fn displaysControl(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var bus = dbus.Connection.session(gpa, map, 1000) catch |e| return r.fail("displays", "session bus: {t}", .{e});
    defer bus.deinit();
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    // Scale 1 again whatever happens: the next controls aim at pixels.
    defer displays.applyScale(a, &bus, 1) catch {};
    const Want = struct { scale: f64, w: i32, h: i32 };
    const steps = [_]Want{ .{ .scale = 2, .w = 960, .h = 540 }, .{ .scale = 1.5, .w = 1280, .h = 720 }, .{ .scale = 1, .w = 1920, .h = 1080 } };
    var seen: [steps.len][]const u8 = undefined;
    for (steps, 0..) |s, i| {
        displays.applyScale(a, &bus, s.scale) catch |e| return r.fail("displays", "ApplyMonitorsConfig at scale {d}: {t} {s} (A30: the temporary scale fails on headless gnome-shell)", .{ s.scale, e, bus.errorText() });
        // The next call reads the configuration MonitorsChanged announced.
        const deadline = sock.nowNs() + 3 * std.time.ns_per_s;
        var got: ?display.Display = null;
        var info: display.DisplayInfo = undefined;
        while (sock.nowNs() < deadline) {
            backend.clearGap();
            const list = backend.displays();
            if (list.len == 1) {
                info = backend.displayInfo(0);
                if (info.dpi == @as(u32, @intFromFloat(@round(96 * s.scale)))) {
                    got = list[0];
                    break;
                }
            }
            io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        const d = got orelse return r.fail("displays", "the backend did not see scale {d} within 3 s", .{s.scale});
        const lw: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(d.rect.w)) * 96 / @as(f64, @floatFromInt(info.dpi))));
        const lh: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(d.rect.h)) * 96 / @as(f64, @floatFromInt(info.dpi))));
        if (d.rect.w != 1920 or d.rect.h != 1080 or lw != s.w or lh != s.h)
            return r.fail("displays", "scale {d}: physical {d}x{d}, logical {d}x{d}, want 1920x1080 and {d}x{d}", .{ s.scale, d.rect.w, d.rect.h, lw, lh, s.w, s.h });
        seen[i] = std.fmt.allocPrint(a, "scale {d} {s} physical 1920x1080 logical {d}x{d} dpi {d}", .{ s.scale, d.name, lw, lh, info.dpi }) catch "";
    }
    r.ok("displays", "{s}; {s}; {s} (A30: temporary scale through DisplayConfig holds on headless gnome-shell)", .{ seen[0], seen[1], seen[2] });
}

pub fn inputControl(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map, real_session: bool) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var bus = dbus.Connection.session(gpa, map, 1000) catch |e| return r.fail("input-classify", "session bus: {t}", .{e});
    defer bus.deinit();
    var owner_buf: [64]u8 = undefined;
    var owner_len: usize = 0;
    if (shell.probe(a, &bus, &owner_buf, &owner_len) != .ready) return r.fail("input-classify", "extension not ready", .{});
    const peer: shell.Peer = .{ .c = &bus, .dest = owner_buf[0..owner_len] };
    shell.resetInputStats(a, peer) catch |e| return r.fail("input-classify", "ResetInputStats: {t} {s}", .{ e, bus.errorText() });
    const seq_before = (shell.inputState(a, peer) catch |e| return r.fail("input-classify", "InputState: {t} {s}", .{ e, bus.errorText() })).seq;
    // The seat of a headless Shell: virtual devices only, none physical.
    // Yours lists your own devices, each with its node.
    const seat = shell.devices(a, peer) catch |e| return r.fail("input-classify", "Devices: {t} {s}", .{ e, bus.errorText() });
    var physical_devices: u32 = 0;
    for (seat) |d| if (d.physical) {
        if (!real_session) return r.fail("input-classify", "the headless seat lists a physical device: {s} ({s})", .{ d.name, d.node });
        physical_devices += 1;
    };
    if (real_session and physical_devices == 0) return r.fail("input-classify", "your seat lists no device with a node", .{});
    if (comptime extension.has_test_hooks) instrument.countEvents(a, peer, true) catch |e| return r.fail("input-classify", "CountEvents: {t} {s}", .{ e, bus.errorText() });
    // The kill switch's channel, as the kill switch opens it: the Shell's
    // records only.
    const shell_pid = bus.pidOf(a, peer.dest, 1000) catch |e| return r.fail("input-classify", "GetConnectionUnixProcessID: {t}", .{e});
    var chan = channel.Channel.open(a, peer, shell_pid) catch |e| return r.fail("input-classify", "OpenInputChannel: {t} {s}", .{ e, bus.errorText() });
    defer chan.close();

    var why: []const u8 = "";
    var inj = Injector.open(gpa, &bus, &why) orelse return r.fail("input-classify", "EI: {s}", .{why});
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    // A fresh Shell leaves the pointer at (0, 0), against the hot corner's
    // barriers, which Mutter applies to EI's absolute motions: a motion
    // from there keeps one axis (EI (200, 300) read (0, 300)) and pushing
    // into the corner opens the Overview (EP-024). The pointer first slides
    // down the edge, then is placed before the 20 moves are measured.
    inj.moveTo(0, 64) catch {};
    io.sleep(.fromMilliseconds(20), .awake) catch {};
    inj.moveTo(100, 100) catch {};
    io.sleep(.fromMilliseconds(50), .awake) catch {};
    // 20 moves and 10 keys, each read back as injected.
    var worst: u32 = 0;
    var worst_at: struct { i: usize = 0, want: [2]i32 = .{ 0, 0 }, got: [2]i32 = .{ 0, 0 } } = .{};
    for (0..20) |i| {
        const x: f32 = @floatFromInt(200 + 30 * i);
        const y: f32 = @floatFromInt(300 + 10 * i);
        inj.moveTo(x, y) catch |e| {
            inj.close();
            return r.fail("input-classify", "motion: {t}", .{e});
        };
        if (i % 2 == 0) inj.tap(quiet_key) catch {};
        // The pointer reads back where EI put it once the compositor
        // applied the motion (scale 1: physical = logical).
        const until = sock.nowNs() + 200 * std.time.ns_per_ms;
        var err: u32 = 0;
        var last: [2]i32 = .{ 0, 0 };
        while (true) {
            backend.clearGap();
            const p = backend.cursorPosition();
            last = p;
            err = @max(@abs(p[0] - @as(i32, @intFromFloat(x))), @abs(p[1] - @as(i32, @intFromFloat(y))));
            if (err <= 1 or sock.nowNs() > until) break;
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        if (err > worst) {
            worst = err;
            worst_at = .{ .i = i, .want = .{ @intFromFloat(x), @intFromFloat(y) }, .got = last };
        }
    }
    // The burst of the A24 instrument: 20 motions and 20 taps sent at once.
    var spaced: []const instrument.Entry = &.{};
    var burst: []const instrument.Entry = &.{};
    if (comptime extension.has_test_hooks) {
        spaced = instrument.eventCounts(a, peer) catch &.{};
        instrument.countEvents(a, peer, true) catch {};
        for (0..20) |i| inj.moveTo(@floatFromInt(300 + 7 * i), 400) catch {};
        for (0..20) |_| inj.tap(quiet_key) catch {};
        io.sleep(.fromMilliseconds(200), .awake) catch {};
        burst = instrument.eventCounts(a, peer) catch &.{};
        instrument.countEvents(a, peer, false) catch {};
    }
    inj.close();
    if (worst > 1) return r.fail("input-classify", "cursor_position read {d} px away from the EI pointer (move {d}: EI ({d}, {d}), read ({d}, {d}))", .{ worst, worst_at.i, worst_at.want[0], worst_at.want[1], worst_at.got[0], worst_at.got[1] });
    io.sleep(.fromMilliseconds(100), .awake) catch {};
    const injected = shell.inputStats(a, peer) catch |e| return r.fail("input-classify", "InputStats: {t}", .{e});
    var injected_switches: u32 = 0;
    for (injected) |d| {
        if (d.physical) return r.fail("input-classify", "injected input classified physical: device {s} node {s}", .{ d.name, d.node });
        injected_switches += d.count;
    }
    if (injected_switches == 0) return r.fail("input-classify", "no injected input reached the classification", .{});
    // Nothing physical was recorded.
    if (chan.next(100) catch return r.fail("input-classify", "the input channel ended", .{})) |rec| if (rec == .physical)
        return r.fail("input-classify", "a physical input recorded for injected input ({t}, {s})", .{ rec.physical.kind, rec.physical.device });
    const seq_injected = (shell.inputState(a, peer) catch |e| return r.fail("input-classify", "InputState: {t}", .{e})).seq;
    if (seq_injected != seq_before) return r.fail("input-classify", "injected input moved the physical sequence from {d} to {d}", .{ seq_before, seq_injected });
    if (comptime extension.has_test_hooks) {
        const ts = instrument.tally(spaced, &noDevice);
        const tb = instrument.tally(burst, &noDevice);
        for (std.enums.values(instrument.Point)) |point| {
            const s1 = ts.get(point);
            const b1 = tb.get(point);
            if (s1.failed orelse b1.failed) |failure| return r.fail("input-classify", "the instrument could not listen at {t}: {s}", .{ point, failure });
            if (s1.physical + b1.physical > 0) return r.fail("input-classify", "the instrument ({t}) classified injected events physical", .{point});
            r.log.print("selftest: input-classify events at {t}: spaced {d} motions {d} keys {d} derived; burst of 20 motions and 20 taps: {d} motions {d} keys {d} derived (A24 instrument)\n", .{ point, s1.motion, s1.key, s1.derived, b1.motion, b1.key, b1.derived }) catch {};
        }
    }
    // P12: without test hooks this build holds no simulated gesture at all.
    if (comptime !extension.has_test_hooks) return r.ok("input-classify", "{d} injected device switches, none physical; cursor_position within {d} px; no test hooks in this build", .{ injected_switches, worst });
    if (real_session) {
        // P12: your Shell refuses a simulated gesture; uinput's real ones
        // are signalled physical by kill-escape and kill-pause.
        const t = dbus.ifaces.org_neocompute_Shell1_Test;
        if (bus.callTyped(a, peer.dest, shell.object_path, t.SimulatePhysical, .{@as([]const u8, "pointer")}, struct {}, 1000)) |_| {
            return r.fail("input-classify", "your session accepted a simulated gesture", .{});
        } else |_| if (!std.mem.eql(u8, bus.errorName(), "org.freedesktop.DBus.Error.AccessDenied"))
            return r.fail("input-classify", "SimulatePhysical: {s} {s}", .{ bus.errorName(), bus.errorText() });
        return r.ok("input-classify", "{d} injected device switches, none physical, no physical record, sequence unchanged; {d} devices of your seat with a node; a simulated gesture refused ({s}); cursor_position within {d} px of the EI pointer", .{ injected_switches, physical_devices, bus.errorText(), worst });
    }
    if (comptime extension.has_test_hooks) if (simulatedGestures(a, &bus, peer, &chan, seq_before)) |failure| return r.fail("input-classify", "{s}", .{failure});
    r.ok("input-classify", "{d} injected device switches, none physical, no physical record, sequence unchanged; 2 simulated gestures recorded physical on the input channel, each with the next sequence; cursor_position within {d} px of the EI pointer", .{ injected_switches, worst });
}

/// Two simulated gestures (P12), each recorded physical; the failure.
fn simulatedGestures(a: Allocator, bus: *dbus.Connection, peer: shell.Peer, chan: *channel.Channel, seq_before: u64) ?[]const u8 {
    const t = dbus.ifaces.org_neocompute_Shell1_Test;
    for ([_][]const u8{ "pointer", "key" }, 1..) |kind, n| {
        _ = bus.callTyped(a, peer.dest, shell.object_path, t.SimulatePhysical, .{kind}, struct {}, 1000) catch |e|
            return std.fmt.allocPrint(a, "SimulatePhysical {s}: {t} {s} {s}", .{ kind, e, bus.errorName(), bus.errorText() }) catch "SimulatePhysical failed";
        const rec = (chan.next(1000) catch return "the input channel ended") orelse
            return std.fmt.allocPrint(a, "no record after a simulated {s}", .{kind}) catch "no record";
        if (rec != .physical) return "a re-arm record for a simulated gesture";
        const v = rec.physical;
        if (!std.mem.eql(u8, @tagName(v.kind), kind)) return std.fmt.allocPrint(a, "record kind {t}, want {s}", .{ v.kind, kind }) catch "record kind";
        // The record carries the sequence InputState then gives.
        const state = shell.inputState(a, peer) catch return "InputState failed";
        if (v.seq != seq_before + n or state.seq != v.seq or state.last_ms == 0)
            return std.fmt.allocPrint(a, "sequence after simulated {s}: record {d}, InputState {d} at {d} ms, want {d}", .{ kind, v.seq, state.seq, state.last_ms, seq_before + n }) catch "sequence";
    }
    return null;
}

fn noDevice(_: []const u8) bool {
    return false;
}
