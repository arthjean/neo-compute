//! `neo-compute occlusion-probe linux [reps=N]` (US-114, assumption A31):
//! does the tree of a covered Chrome follow the actions sent to it, on the
//! compositor of the current session?
//!
//!   zig build session -- gnome exec -- zig-out/bin/neo-compute occlusion-probe linux
//!   zig build session -- kde exec -- zig-out/bin/neo-compute occlusion-probe linux
//!
//! The family is the session's (`NC_SESSION`): the same probe runs under
//! GNOME (US-114), KDE (US-109) and sway (US-122). Chrome opens
//! `tests/linux/pages/a31.html` with its accessibility on, as `app_launch`
//! starts it (US-113), once with a counter changed every second (the slow
//! page) and once every 50 ms (the animated page). A `--mode background`
//! server in this process reads and acts, in five situations, in this
//! order: in view; minimized; behind a decoy of another process that
//! leaves a strip of 16 px in view; entirely behind it; entirely behind it
//! with a window capture of Chrome under way (`screenshot` with `window`
//! before each read: under GNOME a ScreenCast stream that stays open,
//! under KDE one ScreenShot2 capture each time). The capture comes last:
//! a stream once open stays open for the server's life.
//!
//! Each situation measures:
//!
//! - whether the page's own changes reach the tree: the counter read twice,
//!   2.5 s apart;
//! - `reps` toggles of the page's check box through `ui_act`, each against
//!   the truth the probe keeps (every toggle is delivered: the page counts
//!   them, read in view at the end). For each: whether the state read just
//!   before was already behind the truth, whether the tree shows the new
//!   truth within 1 s and within 3 s, and the verdict `ui_act` gave.
//!
//! Lines go to stderr; the page is the probe's own, no other window's
//! content is printed.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const sock = @import("../wire/sock.zig");
const gs = @import("../gnome/selftest_gnome.zig");
const setup = @import("../gnome/setup.zig");
const shell = @import("../gnome/shell.zig");
const dbus = @import("../wire/dbus.zig");
const input_probe = @import("../gnome/input_probe.zig");
const ax = @import("../atspi/selftest_atspi.zig");
const sc = @import("../gnome/selftest_capture.zig");
const launch = @import("launch.zig");
const Linux = @import("../../linux.zig").Linux;
const Server = gs.Server;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const refused = "occlusion-probe linux ouvre Chrome et un leurre et agit sur eux : lance-le par zig build session -- <famille> exec.";
const usage = "usage : neo-compute occlusion-probe linux [reps=N]";

const chrome_program = "/usr/bin/google-chrome-stable";
const page_title = "A31 neo-compute - Google Chrome";
const decoy_title = "Leurre neo-compute";
const default_reps = 10;
const max_reps = 50;
/// The counter is read twice this far apart.
const follow_ms = 2500;
/// How long the tree is read again after an action, and what counts as
/// following (the Windows probe's thresholds, US-058).
const effect_wait_ms = 3000;
const fast_ms = 1000;
/// Mutter suspends a covered client after about 3.8 s (US-103): each
/// covered situation starts after it.
const covered_settle_ms = 5000;
const strip_px = 16;

const Page = struct { name: []const u8, tick_ms: u32 };
const pages = [_]Page{ .{ .name = "lente", .tick_ms = 1000 }, .{ .name = "animée", .tick_ms = 50 } };

const Situation = enum {
    visible,
    minimized,
    strip,
    covered,
    covered_capture,

    fn text(s: Situation) []const u8 {
        return switch (s) {
            .visible => "en vue",
            .minimized => "minimisée",
            .strip => "bande de 16 px",
            .covered => "recouverte",
            .covered_capture => "recouverte, capture en cours",
        };
    }
};

pub fn run(gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer, args: []const [:0]const u8) u8 {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "linux")) {
        out.print("{s}\n", .{usage}) catch {};
        return 2;
    }
    var reps: u32 = default_reps;
    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "reps=")) {
            reps = std.fmt.parseInt(u32, arg["reps=".len..], 10) catch 0;
            if (reps == 0 or reps > max_reps) {
                out.print("reps entre 1 et {d}.\n", .{max_reps}) catch {};
                return 2;
            }
        } else {
            out.print("{s}\n", .{usage}) catch {};
            return 2;
        }
    }
    if (!input_probe.inBench(map)) {
        out.print("{s}\n", .{refused}) catch {};
        return 2;
    }
    const family = map.get("NC_SESSION").?;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (launch.chromiumDir(a, chrome_program) == null) {
        out.print("occlusion-probe linux : {s} absent, ou sans resources.pak à côté de son chemin réel.\n", .{chrome_program}) catch {};
        return 77;
    }
    if (std.mem.eql(u8, family, "gnome")) if (installExtension(a, gpa, io, map)) |why| {
        out.print("occlusion-probe linux : extension GNOME : {s}\n", .{why}) catch {};
        return 1;
    };
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const page = cwd_buf[0 .. std.Io.Dir.cwd().realPathFile(io, "tests/linux/pages/a31.html", &cwd_buf) catch {
        out.writeAll("occlusion-probe linux : tests/linux/pages/a31.html introuvable : lance-le depuis la racine du dépôt.\n") catch {};
        return 2;
    }];
    out.print("occlusion-probe linux : famille {s}, {d} actions par situation, Chrome {s}\n", .{ family, reps, chrome_program }) catch {};
    out.flush() catch {};
    var failed = false;
    for (pages) |p| {
        var probe: Probe = .{ .gpa = gpa, .io = io, .map = map, .out = out, .a = a, .family = family, .reps = reps, .page = p };
        probe.run(page) catch |e| {
            out.print("a31 {s} page={s} : échec ({t}) {s}\n", .{ family, p.name, e, probe.why }) catch {};
            failed = true;
        };
        out.flush() catch {};
    }
    return if (failed) 1 else 0;
}

/// Under GNOME the windows come from the extension: installed, then a new
/// Shell, as the selftest does.
fn installExtension(a: Allocator, gpa: Allocator, io: std.Io, map: *const Environ.Map) ?[]const u8 {
    var discard: std.Io.Writer.Allocating = .init(a);
    if (setup.run(gpa, io, map, &discard.writer, false) != 0) return discard.written();
    if (gs.restartShell(a, io, map)) |why| return why;
    var bus = dbus.Connection.session(gpa, map, 1000) catch return "session bus";
    defer bus.deinit();
    var owner: [64]u8 = undefined;
    var len: usize = 0;
    const deadline = sock.nowNs() + 20 * std.time.ns_per_s;
    while (sock.nowNs() < deadline) {
        if (shell.probe(a, &bus, &owner, &len) == .ready) return null;
        io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    return "the extension did not answer within 20 s";
}

/// What one read of Chrome's tree gives.
const Read = struct {
    box: []const u8 = "",
    checked: bool = false,
    tick: ?u32 = null,
    count: ?u32 = null,
    occluded: bool = false,
};

const Verdicts = struct {
    verified: u32 = 0,
    contradicted: u32 = 0,
    delivered: u32 = 0,
    /// Of `delivered`, those that end with the frozen-tree line of a
    /// covered or minimized window (US-114, as US-066 under Windows).
    with_line: u32 = 0,
    other: u32 = 0,

    fn add(v: *Verdicts, text: []const u8) void {
        const head = std.mem.sliceTo(text, '\n');
        if (std.mem.indexOf(u8, head, "vérifié") != null) {
            v.verified += 1;
        } else if (std.mem.indexOf(u8, head, "contredit") != null) {
            v.contradicted += 1;
        } else if (std.mem.indexOf(u8, head, "délivré") != null) {
            v.delivered += 1;
            if (std.mem.endsWith(u8, text, core.a11y.frozen_covered) or std.mem.endsWith(u8, text, core.a11y.frozen_minimized)) v.with_line += 1;
        } else v.other += 1;
    }
};

const Probe = struct {
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    out: *std.Io.Writer,
    a: Allocator,
    family: []const u8,
    reps: u32,
    page: Page,
    why: []const u8 = "",
    backend: *Linux = undefined,
    server: *Server = undefined,
    chrome: u64 = 0,
    /// The state the page's check box holds, and the toggles delivered.
    truth: bool = false,
    toggles: u32 = 0,

    fn fail(p: *Probe, comptime f: []const u8, args: anytype) error{Probe} {
        p.why = std.fmt.allocPrint(p.a, f, args) catch "oom";
        return error.Probe;
    }

    fn tool(p: *Probe, name: []const u8, comptime f: []const u8, args: anytype) gs.Answer {
        return gs.call(p.server, p.a, name, std.fmt.allocPrint(p.a, f, args) catch "{}");
    }

    fn sleep(p: *Probe, ms: u32) void {
        p.io.sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    fn run(p: *Probe, page_path: []const u8) !void {
        const rules = try p.a.dupe(core.policy.Rule, &.{ .{ .exe = "chrome", .level = .full }, .{ .exe = "python3", .level = .full }, .{ .exe = pythonExe(p.a), .level = .full } });
        const pol: core.policy.Policy = .{ .builtin = Linux.policy_rules, .rules = rules };
        var backend: Linux = .initSession(p.gpa, p.io, p.map);
        defer backend.deinit();
        var server: Server = .init(p.gpa, p.io, &backend, .{ .policy = &pol, .mode = .background });
        defer server.deinit();
        const rearm = backend.defaultRearm();
        server.options.rearm = rearm;
        backend.startIndicator(&server.control, rearm);
        backend.startKillSwitch(&server.control, rearm);
        p.backend = &backend;
        p.server = &server;
        // AT-SPI on before Chrome starts (audit 5.2).
        _ = p.tool("ui_tree", "{{}}", .{});

        var chrome = try p.startChrome(page_path);
        defer {
            chrome.kill(p.io);
            p.waitGone(page_title);
        }
        p.chrome = gs.handleOf(p.backend, p.a, p.io, page_title) orelse return p.fail("Chrome's window did not show", .{});
        // The page's tree is built a moment after its window shows.
        var first: ?Read = null;
        const until = sock.nowNs() + 10 * std.time.ns_per_s;
        while (sock.nowNs() < until) : (p.sleep(250)) {
            const r = p.read(false);
            if (r.box.len > 0 and r.tick != null and r.count != null) {
                first = r;
                break;
            }
        }
        p.truth = (first orelse return p.fail("no check box and counter in Chrome's tree within 10 s", .{})).checked;

        try p.measure(.visible);

        const min = p.tool("window_set", "{{\"window\":\"0x{x}\",\"state\":\"minimized\"}}", .{p.chrome});
        if (min.is_error) return p.fail("window_set minimized: {s}", .{min.text});
        p.sleep(covered_settle_ms);
        try p.measure(.minimized);
        const back = p.tool("window_set", "{{\"window\":\"0x{x}\",\"state\":\"normal\"}}", .{p.chrome});
        if (back.is_error) return p.fail("window_set normal: {s}", .{back.text});
        p.sleep(1000);

        const frame = p.rectOf(p.chrome) orelse return p.fail("Chrome not in window_list", .{});
        var decoy = try p.startDecoy();
        defer {
            decoy.kill(p.io);
            p.waitGone(decoy_title);
        }
        const decoy_h = gs.handleOf(p.backend, p.a, p.io, decoy_title) orelse return p.fail("the decoy's window did not show", .{});
        const strip = p.tool("window_set", "{{\"window\":\"0x{x}\",\"rect\":[{d},{d},{d},{d}]}}", .{ decoy_h, frame[0], frame[1], frame[2] - strip_px, frame[3] });
        if (strip.is_error) return p.fail("window_set on the decoy: {s}", .{strip.text});
        p.sleep(covered_settle_ms);
        try p.measure(.strip);
        const cover = p.tool("window_set", "{{\"window\":\"0x{x}\",\"rect\":[{d},{d},{d},{d}]}}", .{ decoy_h, frame[0] - 20, frame[1] - 20, frame[2] + 40, frame[3] + 40 });
        if (cover.is_error) return p.fail("window_set on the decoy: {s}", .{cover.text});
        p.sleep(covered_settle_ms);
        try p.measure(.covered);
        try p.measure(.covered_capture);

        decoy.kill(p.io);
        p.waitGone(decoy_title);
        p.sleep(2000);
        const last = p.read(false);
        const delivered = last.count orelse 0;
        p.line("a31 {s} page={s} en vue à la fin : {d} bascules comptées par la page pour {d} envoyées", .{ p.family, p.page.name, delivered, p.toggles });
        if (delivered != p.toggles) return p.fail("the page counted {d} toggles, {d} sent: a toggle was lost, the measures are void", .{ delivered, p.toggles });
    }

    fn line(p: *Probe, comptime f: []const u8, args: anytype) void {
        p.out.print(f ++ "\n", args) catch {};
        p.out.flush() catch {};
    }

    fn measure(p: *Probe, sit: Situation) !void {
        const capture = sit == .covered_capture;
        if (capture) try p.captureChrome();
        const r0 = p.readFull(capture);
        p.sleep(follow_ms / 2);
        if (capture) try p.captureChrome();
        p.sleep(follow_ms / 2);
        const r1 = p.readFull(capture);
        const t0 = r0.tick orelse return p.fail("{s}: no counter in the tree", .{sit.text()});
        const t1 = r1.tick orelse return p.fail("{s}: no counter in the tree", .{sit.text()});

        var behind: u32 = 0;
        var fast: u32 = 0;
        var shown: u32 = 0;
        var verdicts: Verdicts = .{};
        var lat: [max_reps]u64 = undefined;
        var n_lat: usize = 0;
        for (0..p.reps) |_| {
            const before = p.readFull(capture);
            if (before.box.len == 0) return p.fail("{s}: no check box in the tree", .{sit.text()});
            if (before.checked != p.truth) behind += 1;
            const t = sock.nowNs();
            const got = p.tool("ui_act", "{{\"id\":\"{s}\",\"action\":\"toggle\",\"observe\":\"none\"}}", .{before.box});
            // A contradicted verdict is an answer: the action went out.
            if (got.is_error and std.mem.indexOf(u8, got.text, "L'action est partie") == null and std.mem.indexOf(u8, got.text, "délivré") == null)
                return p.fail("{s}: ui_act toggle: {s}", .{ sit.text(), got.text });
            p.truth = !p.truth;
            p.toggles += 1;
            verdicts.add(got.text);
            while (sock.nowNs() - t < effect_wait_ms * std.time.ns_per_ms) : (p.sleep(50)) {
                if (p.read(capture).checked == p.truth) {
                    const ms = (sock.nowNs() - t) / std.time.ns_per_ms;
                    shown += 1;
                    if (ms < fast_ms) fast += 1;
                    lat[n_lat] = ms;
                    n_lat += 1;
                    break;
                }
            }
            p.sleep(300);
        }
        std.mem.sort(u64, lat[0..n_lat], {}, std.sort.asc(u64));
        const p50: u64 = if (n_lat > 0) lat[n_lat / 2] else 0;
        p.line("a31 {s} page={s} sit={s} : compteur {d} -> {d} ({s}){s}, vérité lue < 1 s {d}/{d}, < 3 s {d}/{d} (p50 {d} ms), état déjà en retard avant l'action {d}/{d}, verdicts vérifié {d} contredit {d} délivré {d} (ligne de l'arbre figé {d}) autre {d}", .{
            p.family,                               p.page.name,        sit.text(),     t0,                t1,
            if (t1 > t0) "suit" else "figé",
            if (r1.occluded) " {occluded}" else "", fast,               p.reps,         shown,             p.reps,
            p50,                                    behind,             p.reps,         verdicts.verified, verdicts.contradicted,
            verdicts.delivered,                     verdicts.with_line, verdicts.other,
        });
    }

    fn captureChrome(p: *Probe) !void {
        const got = sc.callImage(p.server, p.a, "screenshot", std.fmt.allocPrint(p.a, "{{\"window\":\"0x{x}\"}}", .{p.chrome}) catch "{}");
        if (got.is_error) return p.fail("screenshot window: {s}", .{got.text});
    }

    /// Chrome's tree: the check box, the counters, the occlusion flag. A
    /// capture situation captures before each read.
    fn read(p: *Probe, capture: bool) Read {
        if (capture) p.captureChrome() catch {};
        const got = p.tool("ui_tree", "{{\"window\":\"0x{x}\"}}", .{p.chrome});
        var r: Read = .{};
        if (got.is_error) return r;
        r.occluded = std.mem.indexOf(u8, std.mem.sliceTo(got.text, '\n'), "{occluded}") != null;
        var it = std.mem.splitScalar(u8, got.text, '\n');
        while (it.next()) |raw| {
            const l = ax.parseLine(raw) orelse continue;
            if (std.mem.eql(u8, l.role, "checkbox") and std.mem.eql(u8, l.name, "Case A31")) {
                r.box = l.id;
                r.checked = std.mem.indexOf(u8, raw, "checked") != null and std.mem.indexOf(u8, raw, "unchecked") == null;
            } else if (std.mem.startsWith(u8, l.name, "Tic ")) {
                r.tick = std.fmt.parseInt(u32, l.name[4..], 10) catch null;
            } else if (std.mem.startsWith(u8, l.name, "Bascules ")) {
                r.count = std.fmt.parseInt(u32, l.name[9..], 10) catch null;
            }
        }
        return r;
    }

    /// A read with the counter and the check box: a read cut short (a
    /// partial tree) is taken again, three times at most.
    fn readFull(p: *Probe, capture: bool) Read {
        var r = p.read(capture);
        for (0..2) |_| {
            if (r.tick != null and r.box.len > 0) break;
            p.sleep(100);
            r = p.read(capture);
        }
        return r;
    }

    /// The rectangle of `handle` in window_list, screenshot pixels.
    fn rectOf(p: *Probe, handle: u64) ?[4]i32 {
        const got = p.tool("window_list", "{{}}", .{});
        const prefix = std.fmt.allocPrint(p.a, "0x{x} ", .{handle}) catch return null;
        var it = std.mem.splitScalar(u8, got.text, '\n');
        while (it.next()) |l| {
            if (!std.mem.startsWith(u8, l, prefix)) continue;
            const at = std.mem.indexOf(u8, l, " @") orelse return null;
            var nums = std.mem.tokenizeAny(u8, l[at + 2 ..], ", ");
            var r: [4]i32 = undefined;
            for (&r) |*v| v.* = std.fmt.parseInt(i32, nums.next() orelse return null, 10) catch return null;
            return r;
        }
        return null;
    }

    fn startChrome(p: *Probe, page_path: []const u8) !std.process.Child {
        const cache = p.map.get("XDG_CACHE_HOME") orelse return p.fail("no XDG_CACHE_HOME", .{});
        const profile = try std.fmt.allocPrint(p.a, "{s}/nc-a31-{s}", .{ cache, p.page.name });
        std.Io.Dir.cwd().deleteTree(p.io, profile) catch {};
        var env = try p.map.clone(p.a);
        // As the launcher starts a Chromium program (US-113).
        try env.put("ACCESSIBILITY_ENABLED", "1");
        const argv = [_][]const u8{
            chrome_program,
            launch.chromium_flag,
            try std.fmt.allocPrint(p.a, "--user-data-dir={s}", .{profile}),
            "--ozone-platform=wayland",
            "--no-first-run",
            "--no-default-browser-check",
            "--password-store=basic",
            "--disable-background-networking",
            "--disable-sync",
            "--disable-component-update",
            "--window-size=800,600",
            try std.fmt.allocPrint(p.a, "file://{s}?tick={d}", .{ page_path, p.page.tick_ms }),
        };
        return std.process.spawn(p.io, .{ .argv = &argv, .environ_map = &env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch |e| p.fail("Chrome did not start: {t}", .{e});
    }

    fn startDecoy(p: *Probe) !std.process.Child {
        return std.process.spawn(p.io, .{ .argv = &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy" }, .environ_map = p.map, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch |e| p.fail("the decoy did not start: {t}", .{e});
    }

    /// A window titled `title` gone, 5 s at most.
    fn waitGone(p: *Probe, title: []const u8) void {
        const until = sock.nowNs() + 5 * std.time.ns_per_s;
        while (sock.nowNs() < until) : (p.sleep(50)) {
            p.backend.clearGap();
            const wins = p.backend.listWindows(p.a, false) catch &.{};
            var seen = false;
            for (wins) |w| seen = seen or std.mem.eql(u8, w.title, title);
            if (!seen) return;
        }
    }
};

fn pythonExe(a: Allocator) []const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink("/usr/bin/python3", &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return "python3";
    return a.dupe(u8, std.fs.path.basename(buf[0..n])) catch "python3";
}
