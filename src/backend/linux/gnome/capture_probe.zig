//! `neo-compute capture-probe` under GNOME (US-095, probe A25): whether the
//! extension can capture the screen and a covered window within the
//! budgets of decision 0014 D10, its pixels passed raw through a memfd.
//! In a test session of tools/linux-session only, through the extension's
//! test interface (a build with -Dtest-hooks=true):
//!
//!   zig build session -- gnome exec -- zig-out/bin/neo-compute capture-probe
//!
//! It installs the extension, restarts the Shell, then measures on the
//! session's 1920x1080 display and the swatch fixture (800x600):
//!
//! - 20 captures of the screen and 20 of the fixture, p50 and p95 on the
//!   server's side (call to pixels readable), with the Shell's own split;
//! - the fixture fully covered by the full-screen decoy: its capture shows
//!   its color, the screen's the decoy's;
//! - a change made during the cover, captured 0.5 s later, before (1 s)
//!   and after (6 s) Mutter's `suspended` state (3.8 s, audit 5.2);
//! - the actor's `damaged` signals over 5 s of the fixture at rest, then
//!   5 s animated;
//! - whether Cogl's get_data reaches a Uint8Array GJS passes.
//!
//! The last line is the verdict of A25: validated when the screen's
//! capture holds 30 ms at p95, the covered window gives its own pixels,
//! and the damage signal exists.

const std = @import("std");
const linux = std.os.linux;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("shell.zig");
const setup = @import("setup.zig");
const extension = @import("extension.zig");
const input_probe = @import("input_probe.zig");
const gs = @import("selftest_gnome.zig");
const selftest = @import("../selftest.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const test1 = dbus.ifaces.org_neocompute_Shell1_Test;

pub const refused = "capture-probe installe l'extension et ouvre des fenêtres : lance-le par zig build session -- gnome exec.";

/// Budgets of decision 0014 D10 (`src/core/bench.zig`).
const screenshot_budget_ms = 30;
const capture_budget_ms = 8;
/// What one capture may take before the probe gives up on it.
const call_ms = 10_000;
const shots = 20;
/// Mutter suspends a fully covered window after 3.8 s (audit 5.2).
const before_suspended_ms = 1000;
const after_suspended_ms = 6000;

const Shot = struct { width: u32, height: u32, stride: u32, channels: u32, render_us: u64, composite_us: u64, write_us: u64, png: u64 };

const swatch_title = "Nuancier neo-compute";
const decoy_title = "Leurre neo-compute";
/// The swatch's colors (gtk_fixture.py SWATCHES), 8-bit.
const swatches = [_][3]u8{ .{ 230, 26, 26 }, .{ 26, 204, 26 }, .{ 26, 51, 230 } };

pub fn run(gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer, args: []const [:0]const u8) u8 {
    _ = args;
    if (!input_probe.inBench(map) or !std.mem.eql(u8, map.get("NC_SESSION") orelse "", "gnome")) {
        out.print("{s}\n", .{refused}) catch {};
        return 2;
    }
    if (!extension.has_test_hooks) {
        out.writeAll("capture-probe passe par l'interface de test de l'extension : reconstruis avec zig build (-Dtest-hooks=true).\n") catch {};
        return 2;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var p: Probe = .{ .a = arena.allocator(), .gpa = gpa, .io = io, .map = map, .out = out };
    defer p.deinit();
    return p.run() catch |e| {
        if (e == error.RemoteError) {
            out.print("capture-probe : échec, l'extension a répondu {s}\n", .{p.bus.errorText()}) catch {};
        } else out.print("capture-probe : échec ({t}).\n", .{e}) catch {};
        out.flush() catch {};
        return 1;
    };
}

const Proc = struct {
    child: std.process.Child,
    log: selftest.FixtureLog,
    running: bool = true,

    fn stop(f: *Proc, io: std.Io) void {
        if (!f.running) return;
        f.running = false;
        f.child.kill(io);
    }
};

const Probe = struct {
    a: Allocator,
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    out: *std.Io.Writer,
    bus: dbus.Connection = undefined,
    bus_open: bool = false,
    peer: shell.Peer = undefined,
    owner_buf: [64]u8 = undefined,
    memfd: i32 = -1,
    pixels: []align(std.heap.page_size_min) u8 = &.{},
    swatch: ?Proc = null,
    decoy: ?Proc = null,

    /// Room for a 4K RGBA image.
    const map_len = 3840 * 2160 * 4 + (1 << 20);

    fn deinit(p: *Probe) void {
        if (p.swatch) |*f| f.stop(p.io);
        if (p.decoy) |*f| f.stop(p.io);
        if (p.pixels.len > 0) _ = linux.munmap(p.pixels.ptr, p.pixels.len);
        if (p.memfd >= 0) _ = linux.close(p.memfd);
        if (p.bus_open) p.bus.deinit();
    }

    fn line(p: *Probe, comptime f: []const u8, args: anytype) void {
        p.out.print("capture-probe : " ++ f ++ "\n", args) catch {};
        p.out.flush() catch {};
    }

    fn run(p: *Probe) !u8 {
        try p.install();
        const fd = linux.memfd_create("neo-compute-capture", linux.MFD.CLOEXEC);
        if (linux.errno(fd) != .SUCCESS) return error.MemfdFailed;
        p.memfd = @intCast(fd);
        if (linux.errno(linux.ftruncate(p.memfd, map_len)) != .SUCCESS) return error.MemfdFailed;
        const addr = linux.mmap(null, map_len, .{ .READ = true }, .{ .TYPE = .SHARED }, p.memfd, 0);
        if (linux.errno(addr) != .SUCCESS) return error.MmapFailed;
        p.pixels = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(addr))[0..map_len];

        // GJS and Cogl: the direct route to the pixels.
        const reach = try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.GetDataReaches, .{}, struct { i32, bool }, call_ms);
        p.line("get_data de Cogl dans un Uint8Array de GJS : {d} octets annoncés, tableau {s}", .{ reach[0], if (reach[1]) "modifié" else "intact (GJS passe une copie)" });

        // The screen.
        var screen: [shots]u64 = undefined;
        var split: [3][shots]u64 = undefined;
        var last: Shot = undefined;
        for (&screen, 0..) |*t, i| {
            const t0 = sock.nowNs();
            last = try p.captureScreen();
            t.* = sock.nowNs() - t0;
            split[0][i] = last.render_us;
            split[1][i] = last.composite_us;
            split[2][i] = last.write_us;
        }
        const s50, const s95 = stats(&screen);
        p.line("écran {d}x{d} ({d} canaux, PNG {d} Ko) : {d} captures, p50 {d:.1} ms, p95 {d:.1} ms côté serveur ; dans le Shell, rendu p95 {d:.1} ms, composite_to_stream p95 {d:.1} ms, écriture p95 {d:.1} ms", .{
            last.width, last.height, last.channels, last.png / 1024, shots, s50, s95, usP95(&split[0]), usP95(&split[1]), usP95(&split[2]),
        });

        // The swatch, in view.
        p.swatch = p.start("swatch", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "swatch", "--size", "800x600" }) orelse return error.FixtureFailed;
        const sw = try p.windowTitled(swatch_title);
        _ = p.swatch.?.log.wait(p.a, p.io, 10_000, {}, isDrawn) orelse return error.FixtureFailed;
        p.io.sleep(.fromMilliseconds(300), .awake) catch {};
        var win: [shots]u64 = undefined;
        var wsplit: [shots]u64 = undefined;
        var wshot: Shot = undefined;
        for (&win, 0..) |*t, i| {
            const t0 = sock.nowNs();
            wshot = try p.captureWindow(sw.id);
            t.* = sock.nowNs() - t0;
            wsplit[i] = wshot.composite_us;
        }
        const w50, const w95 = stats(&win);
        const own = p.center(wshot);
        p.line("fenêtre {d}x{d} (cadre {d}x{d}) : {d} captures, p50 {d:.1} ms, p95 {d:.1} ms côté serveur (composite_to_stream p95 {d:.1} ms) ; centre {any}, rouge attendu : {s}", .{
            wshot.width, wshot.height, sw.frame.w, sw.frame.h, shots, w50, w95, usP95(&wsplit), own, if (near(own, swatches[0])) "oui" else "non",
        });

        // The damage signal: 5 s at rest, then 5 s animated.
        _ = try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.WatchDamage, .{sw.id}, struct {}, call_ms);
        p.io.sleep(.fromSeconds(5), .awake) catch {};
        const idle = (try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.DamageCount, .{}, struct { u32 }, call_ms))[0];
        _ = try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.WatchDamage, .{sw.id}, struct {}, call_ms);
        _ = linux.kill(p.swatch.?.child.id.?, linux.SIG.USR1);
        p.io.sleep(.fromSeconds(5), .awake) catch {};
        const animated = (try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.DamageCount, .{}, struct { u32 }, call_ms))[0];
        _ = linux.kill(p.swatch.?.child.id.?, linux.SIG.USR1);
        _ = try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.WatchDamage, .{@as(u64, 0)}, struct {}, call_ms);
        p.line("signal damaged de l'acteur : {d} en 5 s au repos, {d} en 5 s d'animation", .{ idle, animated });

        // The swatch covered by the full-screen decoy.
        p.decoy = p.start("decoy", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen" }) orelse return error.FixtureFailed;
        try p.waitCovered(sw.id);
        // Covered once the screen shows the decoy where the swatch is: the
        // decoy's first frame may come after Mutter stacks it.
        const cx = sw.frame.x + @divTrunc(sw.frame.w, 2);
        const cy = sw.frame.y + @divTrunc(sw.frame.h, 2);
        var screen_px: [3]u8 = undefined;
        const shown_by = sock.nowNs() + 10 * std.time.ns_per_s;
        while (true) {
            screen_px = p.at(try p.captureScreen(), cx, cy);
            if (!near(screen_px, swatches[0]) or sock.nowNs() > shown_by) break;
        }
        const cover_ns = sock.nowNs();
        const covered = try p.captureWindow(sw.id);
        const covered_px = p.center(covered);
        const own_pixels = near(covered_px, swatches[0]) and !near(screen_px, swatches[0]);
        p.line("fenêtre recouverte par le leurre plein écran : sa capture montre {any} ({s}), l'écran au même point {any}", .{ covered_px, if (near(covered_px, swatches[0])) "la fixture" else "pas la fixture", screen_px });

        // A change during the cover, before and after `suspended`.
        const follows_before = try p.changeCovered(sw.id, cover_ns, before_suspended_ms, 1);
        const follows_after = try p.changeCovered(sw.id, cover_ns, after_suspended_ms, 2);

        const budget = s95 <= screenshot_budget_ms;
        const damage = animated > 0;
        const valid = budget and own_pixels and damage;
        p.line("budgets : capture {d} ms, screenshot {d} ms au p95 ; capture de l'écran p95 {d:.1} ms ({s} {d} ms), fenêtre p95 {d:.1} ms ({s} {d} ms)", .{
            capture_budget_ms, screenshot_budget_ms, s95, if (s95 <= screenshot_budget_ms) "sous" else "au-dessus de", screenshot_budget_ms, w95, if (w95 <= capture_budget_ms) "sous" else "au-dessus de", capture_budget_ms,
        });
        p.line("suivi d'un changement sous couverture : à {d} ms {s}, à {d} ms {s}", .{ before_suspended_ms + 500, if (follows_before) "suivi" else "figé", after_suspended_ms + 500, if (follows_after) "suivi" else "figé" });
        if (valid) {
            p.line("A25 validée : l'écran tient {d} ms au p95, la fenêtre recouverte rend ses propres pixels, le signal de dommage existe", .{screenshot_budget_ms});
        } else {
            p.line("A25 infirmée :{s}{s}{s}", .{
                if (budget) "" else " la capture de l'écran dépasse 30 ms au p95 (GJS n'atteint les pixels que par composite_to_stream, qui encode un PNG avant de rendre l'image) ;",
                if (own_pixels) "" else " la fenêtre recouverte ne rend pas ses propres pixels ;",
                if (damage) "" else " aucun signal de dommage ;",
            });
        }
        return 0;
    }

    /// Installs the extension and restarts the Shell, then waits for it.
    fn install(p: *Probe) !void {
        var discard: std.Io.Writer.Allocating = .init(p.a);
        if (setup.run(p.gpa, p.io, p.map, &discard.writer, false) != 0) {
            p.line("setup : {s}", .{discard.written()});
            return error.SetupFailed;
        }
        if (gs.restartShell(p.a, p.io, p.map)) |why| {
            p.line("redémarrage du Shell : {s}", .{why});
            return error.ShellRestart;
        }
        p.bus = try dbus.Connection.session(p.gpa, p.map, 1000);
        p.bus_open = true;
        var len: usize = 0;
        const deadline = sock.nowNs() + 20 * std.time.ns_per_s;
        while (sock.nowNs() < deadline) {
            if (shell.probe(p.a, &p.bus, &p.owner_buf, &len) == .ready) {
                p.peer = .{ .c = &p.bus, .dest = p.owner_buf[0..len] };
                return;
            }
            p.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        return error.ExtensionNotReady;
    }

    fn start(p: *Probe, name: []const u8, argv: []const []const u8) ?Proc {
        var e = p.map.clone(p.a) catch return null;
        const path = std.fmt.allocPrint(p.a, "{s}/nc-capture-probe-{s}.log", .{ p.map.get("XDG_RUNTIME_DIR").?, name }) catch return null;
        std.Io.Dir.cwd().deleteFile(p.io, path) catch {};
        e.put("NC_FIXTURE_LOG", path) catch return null;
        const child = std.process.spawn(p.io, .{ .argv = argv, .environ_map = &e, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit }) catch return null;
        return .{ .child = child, .log = .{ .path = path } };
    }

    fn windowTitled(p: *Probe, title: []const u8) !shell.Window {
        const deadline = sock.nowNs() + 20 * std.time.ns_per_s;
        while (sock.nowNs() < deadline) {
            for (try shell.listWindows(p.a, p.peer)) |w| if (std.mem.eql(u8, w.title, title) and w.frame.w > 0) return w;
            p.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return error.NoWindow;
    }

    /// Waits until the decoy lies above the swatch and contains its frame.
    fn waitCovered(p: *Probe, id: u64) !void {
        const deadline = sock.nowNs() + 20 * std.time.ns_per_s;
        while (sock.nowNs() < deadline) {
            const list = try shell.listWindows(p.a, p.peer);
            var target: ?shell.Window = null;
            var cover: ?shell.Window = null;
            for (list) |w| {
                if (w.id == id) target = w;
                if (std.mem.eql(u8, w.title, decoy_title) and target == null) cover = w;
            }
            if (target) |t| if (cover) |c| {
                const f = t.frame;
                const g = c.frame;
                if (g.x <= f.x and g.y <= f.y and g.x + g.w >= f.x + f.w and g.y + g.h >= f.y + f.h) return;
            };
            p.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        return error.NotCovered;
    }

    /// At `at_ms` after the cover, the swatch moves to color `index`; 0.5 s
    /// later its capture shows it, or not. The fixture's log tells whether
    /// the client drew it.
    fn changeCovered(p: *Probe, id: u64, cover_ns: u64, at_ms: u64, index: usize) !bool {
        const when = cover_ns + at_ms * std.time.ns_per_ms;
        const now = sock.nowNs();
        if (when > now) p.io.sleep(.fromNanoseconds(when - now), .awake) catch {};
        _ = linux.kill(p.swatch.?.child.id.?, linux.SIG.USR2);
        p.io.sleep(.fromMilliseconds(500), .awake) catch {};
        const drew = p.swatch.?.log.wait(p.a, p.io, 50, index, drewSwatch) != null;
        const s = try p.captureWindow(id);
        const px = p.center(s);
        p.line("changement à {d} ms sous couverture vers la couleur {d} : le client {s}, la capture montre {any} ({s})", .{ at_ms, index, if (drew) "l'a dessiné" else "ne l'a pas dessiné", px, if (near(px, swatches[index])) "la nouvelle couleur" else "pas la nouvelle couleur" });
        return near(px, swatches[index]);
    }

    fn captureScreen(p: *Probe) !Shot {
        _ = linux.lseek(p.memfd, 0, linux.SEEK.SET);
        const r = try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.CaptureScreen, .{dbus.Fd{ .fd = p.memfd }}, struct { u32, u32, u32, u32, u64, u64, u64, u64 }, call_ms);
        return shotOf(r);
    }

    fn captureWindow(p: *Probe, id: u64) !Shot {
        _ = linux.lseek(p.memfd, 0, linux.SEEK.SET);
        const r = try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.CaptureWindow, .{ dbus.Fd{ .fd = p.memfd }, id }, struct { u32, u32, u32, u32, u64, u64, u64, u64 }, call_ms);
        return shotOf(r);
    }

    fn at(p: *Probe, s: Shot, x: i32, y: i32) [3]u8 {
        if (x < 0 or y < 0 or x >= s.width or y >= s.height) return .{ 0, 0, 0 };
        const i = @as(usize, @intCast(y)) * s.stride + @as(usize, @intCast(x)) * s.channels;
        if (i + 3 > p.pixels.len) return .{ 0, 0, 0 };
        return p.pixels[i..][0..3].*;
    }

    fn center(p: *Probe, s: Shot) [3]u8 {
        return p.at(s, @intCast(s.width / 2), @intCast(s.height / 2));
    }
};

fn shotOf(r: struct { u32, u32, u32, u32, u64, u64, u64, u64 }) Shot {
    return .{ .width = r[0], .height = r[1], .stride = r[2], .channels = r[3], .render_us = r[4], .composite_us = r[5], .write_us = r[6], .png = r[7] };
}

fn isDrawn(_: void, o: std.json.ObjectMap) bool {
    return selftest.isEvent(o, "drawn");
}

fn drewSwatch(index: usize, o: std.json.ObjectMap) bool {
    return selftest.isEvent(o, "drawn") and selftest.num(o.get("swatch")) == @as(f64, @floatFromInt(index));
}

/// Within 12 of each channel: the swatch's color, its animation's shade
/// included.
fn near(px: [3]u8, want: [3]u8) bool {
    for (px, want) |a, b| if (@abs(@as(i16, a) - @as(i16, b)) > 12) return false;
    return true;
}

/// p50 and p95 in milliseconds.
fn stats(ns: []u64) struct { f64, f64 } {
    std.mem.sort(u64, ns, {}, std.sort.asc(u64));
    return .{ gs.ms(gs.percentile(ns, 50)), gs.ms(gs.percentile(ns, 95)) };
}

fn usP95(us: []u64) f64 {
    std.mem.sort(u64, us, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(gs.percentile(us, 95))) / 1000;
}

test "a swatch pixel matches within its animation's shade" {
    try std.testing.expect(near(.{ 225, 26, 26 }, swatches[0]));
    try std.testing.expect(!near(.{ 246, 245, 244 }, swatches[0]));
}
