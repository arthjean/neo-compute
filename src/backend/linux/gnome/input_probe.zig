//! `neo-compute input-probe [--real-session] [--uinput] [SECONDS]` (US-083,
//! probe A24). For SECONDS (60 by default) it injects 200 pointer moves and
//! 100 F15 taps through EI on the GTK fixture, then writes what the
//! extension classified:
//!
//! - the kill switch's unit, each switch of the last input device
//!   (InputStats, InputState's sequence, the input channel's records);
//! - in a build with test hooks, each event, counted by a Clutter event
//!   filter during the probe only (EventCounts);
//! - the devices of the seat, compared with the kernel's
//!   (`/proc/bus/input/devices`).
//!
//! The physical gestures come from the user, or with `--uinput` from a
//! mouse and a keyboard the probe creates through uinput: kernel devices
//! whose events take the path of the user's own (evdev, libinput, Mutter).
//! Each of their 60 gestures follows an injected event, so it must switch
//! the last device to a physical one: the probe times each from its write
//! to its record on the input channel, against the 50 ms of FR-07.
//!
//! `--panel` sends the injected moves over the Shell's top bar, where no
//! client receives them. Measured on Arthur's session (decision 0014,
//! A24): on the native backend no extension hook sees an event Mutter
//! delivers to a Wayland client (0 of 400 at three points), and each one
//! it keeps for the Shell (200 of 200 over the top bar, at all three).
//!
//! Outside a test session it needs `--real-session`: it moves the pointer
//! and types F15 into the fixture. `--uinput` exists in a build with test
//! hooks only (P12); a test session's headless Shell has no libinput, so it
//! sees no uinput device and the probe says so.

const std = @import("std");
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const proc = @import("../common/proc.zig");
const shell = @import("shell.zig");
const channel = @import("channel.zig");
const extension = @import("extension.zig");
const injector = @import("injector.zig");
const instrument = @import("instrument.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const usage = "neo-compute input-probe [--real-session] [--uinput] [--panel] [SECONDS]\n";
pub const refused = "input-probe injecte des entrées : lance-le par zig build session, ou ajoute --real-session sur ta propre session.";

/// Names of the probe's uinput devices.
const uinput_pointer = "neo-compute A24 mouse";
const uinput_keyboard = "neo-compute A24 keyboard";
/// FR-07: a physical gesture stops the agent within 50 ms.
const budget_ms = 50;

/// A test session of tools/linux-session (P12): NC_SESSION set and
/// XDG_RUNTIME_DIR one folder `nc-<id>` under /run/user/<uid>, the rule of
/// the extension's benchGuard.js.
pub fn inBench(map: *const Environ.Map) bool {
    const session: []const u8 = map.get("NC_SESSION") orelse "";
    if (session.len == 0) return false;
    if (std.mem.eql(u8, session, "kde-vm")) return inVmBench();
    return benchRuntime(map.get("XDG_RUNTIME_DIR") orelse return false, std.os.linux.getuid());
}

/// The `kde-vm` bench (US-129): a VM whose `/run/nc/bench` root wrote from
/// the hypervisor's fw_cfg at boot. No other machine has it.
pub fn inVmBench() bool {
    const linux = std.os.linux;
    const rc = linux.open("/run/nc/bench", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &st)) != .SUCCESS or st.uid != 0) return false;
    var buf: [16]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return false;
    return std.mem.eql(u8, std.mem.trim(u8, buf[0..n], " \n"), "kde-vm");
}

fn benchRuntime(rt: []const u8, uid: u32) bool {
    var buf: [48]u8 = undefined;
    const prefix = std.fmt.bufPrint(&buf, "/run/user/{d}/nc-", .{uid}) catch return false;
    if (!std.mem.startsWith(u8, rt, prefix) or rt.len == prefix.len) return false;
    const rest = rt[prefix.len..];
    return std.mem.indexOfScalar(u8, rest, '/') == null and std.mem.indexOf(u8, rest, "..") == null;
}

test "the probe's bench is a test session's runtime folder, as benchGuard.js says" {
    try std.testing.expect(benchRuntime("/run/user/1000/nc-7gk48t", 1000));
    try std.testing.expect(!benchRuntime("/run/user/1000", 1000));
    try std.testing.expect(!benchRuntime("/run/user/1000/nc-", 1000));
    try std.testing.expect(!benchRuntime("/run/user/1001/nc-7gk48t", 1000));
    try std.testing.expect(!benchRuntime("/run/user/1000/nc-x/sub", 1000));
    try std.testing.expect(!benchRuntime("/tmp/run/user/1000/nc-x", 1000));
    try std.testing.expect(!benchRuntime("/home/me/nc-x", 1000));
}

pub fn run(gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer, args: []const [:0]const u8) u8 {
    var real_session = false;
    var use_uinput = false;
    var panel = false;
    var seconds: u32 = 60;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--real-session")) {
            real_session = true;
        } else if (std.mem.eql(u8, a, "--uinput")) {
            use_uinput = true;
        } else if (std.mem.eql(u8, a, "--panel")) {
            panel = true;
        } else seconds = std.fmt.parseInt(u32, a, 10) catch {
            out.writeAll(usage) catch {};
            return 2;
        };
    }
    if (seconds < 5 or seconds > 600) {
        out.writeAll(usage) catch {};
        return 2;
    }
    if (!real_session and !inBench(map)) {
        out.print("{s}\n", .{refused}) catch {};
        return 2;
    }
    // uinput devices belong to the whole machine, not to a test session:
    // only Arthur's own session may get them.
    if (use_uinput and !real_session) {
        out.writeAll("--uinput crée des périphériques du noyau, visibles de toute la machine : ajoute --real-session, sur ta propre session seulement.\n") catch {};
        return 2;
    }
    if (use_uinput and !extension.has_test_hooks) {
        out.writeAll("--uinput n'existe que dans un build -Dtest-hooks=true (décision 0014, P12) : reconstruis avec zig build.\n") catch {};
        return 2;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var p: Probe = .{ .a = arena.allocator(), .gpa = gpa, .io = io, .map = map, .out = out, .seconds = seconds, .use_uinput = use_uinput, .panel = panel };
    return p.run() catch |e| {
        if (e == error.RemoteError) {
            out.print("input-probe : échec, l'extension a répondu {s} : {s}\n", .{ p.remote_name, p.remote_text }) catch {};
        } else out.print("input-probe : échec ({t}).\n", .{e}) catch {};
        return 1;
    };
}

const Probe = struct {
    a: Allocator,
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    out: *std.Io.Writer,
    seconds: u32,
    use_uinput: bool,
    /// The injected moves go over the Shell's top bar instead of the
    /// fixture: pointer events no client receives.
    panel: bool = false,
    bus: dbus.Connection = undefined,
    peer: shell.Peer = undefined,
    /// The extension's input channel, as the kill switch has one.
    chan: channel.Channel = .{},
    owner_buf: [64]u8 = undefined,
    remote_name: []const u8 = "",
    remote_text: []const u8 = "",

    fn run(p: *Probe) !u8 {
        p.bus = try dbus.Connection.session(p.gpa, p.map, 1000);
        defer p.bus.deinit();
        errdefer {
            p.remote_name = p.a.dupe(u8, p.bus.errorName()) catch "";
            p.remote_text = p.a.dupe(u8, p.bus.errorText()) catch "";
        }
        var owner_len: usize = 0;
        const status = shell.probe(p.a, &p.bus, &p.owner_buf, &owner_len);
        if (status != .ready) {
            const c = shell.cause(status);
            try p.out.print("Extension GNOME indisponible : {s}. {s}\n", .{ c[0], c[1] });
            return 1;
        }
        p.peer = .{ .c = &p.bus, .dest = p.owner_buf[0..owner_len] };

        // The fixture, whose window receives the moves and the keys.
        var fixture_env = try p.map.clone(p.a);
        try fixture_env.put("NC_FIXTURE_LOG", "/dev/null");
        var child = try std.process.spawn(p.io, .{ .argv = &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }, .environ_map = &fixture_env, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit });
        defer child.kill(p.io);
        const fixture = p.waitFixture() orelse {
            try p.out.writeAll("La fixture GTK ne s'est pas ouverte en 20 s (python3-gobject et gtk4 installés ?).\n");
            return 1;
        };
        _ = shell.activate(p.a, p.peer, fixture.id) catch false;

        var why: []const u8 = "";
        var inj = injector.Injector.open(p.gpa, &p.bus, &why) orelse {
            try p.out.print("EI indisponible : {s}.\n", .{why});
            return 1;
        };
        defer inj.close();
        var kernel: Kernel = .{};
        defer kernel.destroy();
        if (comptime extension.has_test_hooks) if (p.use_uinput) {
            if (try kernel.create(p)) |problem| {
                try p.out.print("{s}\n", .{problem});
                return 1;
            }
        };

        // The channel takes the Shell's records only.
        p.chan = try channel.Channel.open(p.a, p.peer, try p.bus.pidOf(p.a, p.peer.dest, 1000));
        defer p.chan.close();
        try shell.resetInputStats(p.a, p.peer);
        const seq0 = (try shell.inputState(p.a, p.peer)).seq;
        if (comptime extension.has_test_hooks) try p.countEvents(true);
        if (p.use_uinput) {
            try p.out.print("input-probe : {d} s, 200 mouvements et 100 touches injectés par EI, 60 gestes par les périphériques uinput.\n", .{p.seconds});
        } else try p.out.print("input-probe : {d} s, 200 mouvements et 100 touches injectés sur la fixture. Fais au moins 50 gestes physiques (souris et clavier) pendant ce temps.\n", .{p.seconds});
        try p.out.flush();

        // 300 injected events spread over the duration, two moves then a
        // key; with uinput, a physical gesture after every fifth.
        const f = fixture.frame;
        const period_ns = @as(u64, p.seconds) * std.time.ns_per_s / 300;
        const start = sock.nowNs();
        var moves: u32 = 0;
        var keys: u32 = 0;
        var latencies: std.ArrayList(u64) = .empty;
        var missed: u32 = 0;
        var step: u32 = 0;
        while (step < 300) : (step += 1) {
            const at = start + period_ns * step;
            const now = sock.nowNs();
            if (at > now) p.io.sleep(.fromNanoseconds(@intCast(at - now)), .awake) catch {};
            if (step % 3 == 2) {
                try inj.tap(injector.quiet_key);
                keys += 1;
            } else {
                const fx: f32 = @floatFromInt(f.x + 20 + @mod(@as(i32, @intCast(moves)) * 37, @max(1, f.w - 40)));
                const fy: f32 = if (p.panel) 4 else @floatFromInt(f.y + 60 + @mod(@as(i32, @intCast(moves)) * 23, @max(1, f.h - 80)));
                try inj.moveTo(fx, fy);
                moves += 1;
            }
            if (comptime extension.has_test_hooks) if (p.use_uinput and step % 5 == 4) {
                // Let the injected event reach the Shell first: the gesture
                // must switch the last device back to a physical one.
                p.io.sleep(.fromMilliseconds(5), .awake) catch {};
                if (try kernel.gesture(p)) |ns| try latencies.append(p.a, ns) else missed += 1;
            };
        }
        p.io.sleep(.fromMilliseconds(200), .awake) catch {};

        var verdict: Verdict = .{};
        try p.report(seq0, moves, keys, &kernel, latencies.items, missed, &verdict);
        if (comptime extension.has_test_hooks) p.countEvents(false) catch {};
        if (verdict.ok()) {
            try p.out.writeAll("A24 : tenue.\n");
            return 0;
        }
        try p.out.print("A24 : infirmée ({s}).\n", .{verdict.first});
        return 1;
    }

    fn waitFixture(p: *Probe) ?shell.Window {
        const deadline = sock.nowNs() + 20 * std.time.ns_per_s;
        while (sock.nowNs() < deadline) {
            const list = shell.listWindows(p.a, p.peer) catch return null;
            for (list) |w| if (std.mem.eql(u8, w.title, "Fixture neo-compute")) return w;
            p.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return null;
    }

    fn countEvents(p: *Probe, on: bool) !void {
        try instrument.countEvents(p.a, p.peer, on);
    }

    fn report(p: *Probe, seq0: u64, moves: u32, keys: u32, kernel: *const Kernel, latencies: []u64, missed: u32, v: *Verdict) !void {
        const out = p.out;
        try out.print("input-probe : {d} mouvements et {d} touches injectés par EI", .{ moves, keys });
        if (p.use_uinput) try out.print(", {d} gestes uinput ({d} mouvements, {d} touches)", .{ kernel.moves + kernel.taps, kernel.moves, kernel.taps });
        try out.writeAll(".\n");

        // The kill switch's unit: switches of the last device.
        const stats = try shell.inputStats(p.a, p.peer);
        var physical: u32 = 0;
        var injected: u32 = 0;
        var to_uinput: u32 = 0;
        try out.writeAll("Changements de périphérique classés (unité du kill switch) :\n");
        for (stats) |d| {
            if (d.physical) physical += d.count else injected += d.count;
            const ours = isOurs(d.name);
            if (ours) to_uinput += d.count;
            try out.print("  {s}: {s} (nœud {s}), {d}\n", .{ if (d.physical) "physique" else "injecté", d.name, if (d.node.len > 0) d.node else "aucun", d.count });
            if (ours and !d.physical) v.fail("un périphérique uinput classé injecté");
        }
        const seq1 = (try shell.inputState(p.a, p.peer)).seq;
        try out.print("  physique {d}, injecté {d} ; séquence {d} -> {d}\n", .{ physical, injected, seq0, seq1 });
        if (seq1 - seq0 != physical) v.fail("la séquence ne suit pas les changements physiques");
        if (injected == 0) v.fail("aucune entrée injectée vue");
        if (p.use_uinput) {
            const gestures = kernel.moves + kernel.taps;
            if (to_uinput != gestures) v.fail("des gestes uinput n'ont pas fait de changement physique");
            if (missed > 0) v.fail("des gestes uinput sans enregistrement sur le canal d'entrée en 200 ms");
            std.mem.sort(u64, latencies, {}, std.sort.asc(u64));
            if (latencies.len > 0) {
                const p50 = latencies[latencies.len / 2];
                const p95 = latencies[@min(latencies.len - 1, (latencies.len * 95 + 99) / 100 - 1)];
                const max = latencies[latencies.len - 1];
                try out.print("Latence geste uinput -> canal d'entrée : p50 {d:.2} ms, p95 {d:.2} ms, max {d:.2} ms sur {d} (budget {d} ms) ; {d} sans enregistrement\n", .{ ms(p50), ms(p95), ms(max), latencies.len, budget_ms, missed });
                if (p95 >= budget_ms * std.time.ns_per_ms) v.fail("latence p95 au-dessus de 50 ms");
            }
        } else if (physical == 0) v.fail("aucun geste physique vu : bouge la souris et tape pendant la sonde");

        // Each event, from the instrument of a build with test hooks: the
        // verdict takes the first point that saw every event.
        if (comptime extension.has_test_hooks) {
            const list = try instrument.eventCounts(p.a, p.peer);
            const t = instrument.tally(list, &isOurs);
            try out.writeAll("Événements classés (instrument de la sonde, par point d'écoute) :\n");
            var complete: ?instrument.Point = null;
            for (std.enums.values(instrument.Point)) |point| {
                const x = t.get(point);
                if (x.failed) |why| {
                    try out.print("  {t} : n'a pas pu écouter ({s})\n", .{ point, why });
                    continue;
                }
                try out.print("  {t} : {d} événements ({d} mouvements, {d} touches, {d} autres), physique {d}, injecté {d}, {d} dérivés exclus", .{ point, x.events(), x.motion, x.key, x.other, x.physical, x.injected, x.derived });
                if (p.use_uinput) try out.print(" ; uinput {d} mouvements sur {d}, {d} touches sur {d}", .{ x.ours_motion, kernel.moves, x.ours_key, 2 * kernel.taps });
                try out.writeAll("\n");
                if (x.ours_injected > 0) v.fail("un événement uinput classé injecté");
                const sees_all = x.injected >= moves + 2 * keys and (!p.use_uinput or (x.ours_motion == kernel.moves and x.ours_key == 2 * kernel.taps));
                if (sees_all and complete == null) complete = point;
            }
            for (list) |e| if (e.count > 0 and std.mem.indexOf(u8, e.name, "(no source)") != null)
                try out.print("  sans périphérique source : {s} {s}, {d}\n", .{ e.name, e.kind, e.count });
            if (complete) |point| {
                try out.print("  point complet : {t}\n", .{point});
            } else v.fail("aucun point d'écoute n'a vu chaque événement");
        }

        // The seat against the kernel: each device with a node is physical.
        const seat = try shell.devices(p.a, p.peer);
        const kernel_list = proc.readRegular(p.a, "/proc/bus/input/devices") orelse "";
        try out.writeAll("Périphériques du seat (Clutter) :\n");
        for (seat) |d| {
            const in_kernel = d.node.len > 0 and kernelHas(kernel_list, d.node);
            try out.print("  {s}: {s} [{s}] nœud {s}{s}\n", .{ if (d.physical) "physique" else "virtuel", d.name, d.kind, if (d.node.len > 0) d.node else "aucun", if (d.node.len > 0 and !in_kernel) " (absent de /proc/bus/input/devices)" else "" });
            if (d.node.len > 0 and !d.physical) v.fail("un périphérique à nœud classé virtuel");
            if (d.node.len > 0 and !in_kernel) v.fail("un nœud que le noyau ne connaît pas");
        }
    }
};

const Verdict = struct {
    first: []const u8 = "",
    fn fail(v: *Verdict, why: []const u8) void {
        if (v.first.len == 0) v.first = why;
    }
    fn ok(v: Verdict) bool {
        return v.first.len == 0;
    }
};

/// The probe's two uinput devices and the gestures they made. Its uinput
/// code exists in a build with test hooks only (P12).
const Kernel = struct {
    const Uinput = if (extension.has_test_hooks) @import("uinput.zig").Device else void;

    pointer: ?Uinput = null,
    keyboard: ?Uinput = null,
    moves: u32 = 0,
    taps: u32 = 0,

    /// Creates both devices and waits until the Shell lists them; the
    /// problem in French otherwise.
    fn create(k: *Kernel, p: *Probe) !?[]const u8 {
        k.pointer = Uinput.create(.pointer, uinput_pointer) catch
            return "uinput indisponible : /dev/uinput n'est pas accessible en écriture (une ACL utilisateur ou le groupe input le permet).";
        k.keyboard = Uinput.create(.keyboard, uinput_keyboard) catch
            return "uinput indisponible : création du clavier refusée.";
        const deadline = sock.nowNs() + 5 * std.time.ns_per_s;
        while (sock.nowNs() < deadline) {
            var seen: u32 = 0;
            for (try shell.devices(p.a, p.peer)) |d| {
                if (isOurs(d.name) and d.physical) seen += 1;
            }
            if (seen >= 2) return null;
            p.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return "Le Shell ne voit pas les périphériques uinput en 5 s : une session sans libinput (le gnome-shell sans écran du banc) ne lit aucun périphérique du noyau.";
    }

    /// One gesture, alternately a 3 px motion and an F15 tap; the time from
    /// its write to its record on the input channel, or null after 200 ms.
    fn gesture(k: *Kernel, p: *Probe) !?u64 {
        const t0 = sock.nowNs();
        const name = if ((k.moves + k.taps) % 2 == 0) blk: {
            const dx: i32 = if (k.moves % 2 == 0) 3 else -3;
            try k.pointer.?.move(dx, 0);
            k.moves += 1;
            break :blk uinput_pointer;
        } else blk: {
            try k.keyboard.?.tapF15();
            k.taps += 1;
            break :blk uinput_keyboard;
        };
        const deadline = t0 + 200 * std.time.ns_per_ms;
        while (true) {
            const now = sock.nowNs();
            if (now >= deadline) return null;
            const left: u32 = @intCast(@max(1, (deadline - now) / std.time.ns_per_ms));
            const rec = (p.chan.next(left) catch return error.Disconnected) orelse return null;
            // The user's own gestures are recorded too: only ours are timed.
            if (rec == .physical and std.mem.eql(u8, rec.physical.device, name)) return sock.nowNs() - t0;
        }
    }

    fn destroy(k: *Kernel) void {
        if (comptime !extension.has_test_hooks) return;
        if (k.pointer) |*d| d.destroy();
        if (k.keyboard) |*d| d.destroy();
        k.pointer = null;
        k.keyboard = null;
    }
};

fn isOurs(name: []const u8) bool {
    return std.mem.eql(u8, name, uinput_pointer) or std.mem.eql(u8, name, uinput_keyboard);
}

/// Whether `/proc/bus/input/devices` names the event node `node`
/// (`/dev/input/event3` is handler `event3`).
fn kernelHas(list: []const u8, node: []const u8) bool {
    const base = std.fs.path.basename(node);
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "H: Handlers=")) continue;
        var it = std.mem.tokenizeScalar(u8, line["H: Handlers=".len..], ' ');
        while (it.next()) |h| if (std.mem.eql(u8, h, base)) return true;
    }
    return false;
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

test "a node is matched to the kernel's handlers" {
    const list = "I: Bus=0003\nN: Name=\"Mouse\"\nH: Handlers=mouse0 event12 \n\nN: Name=\"Kbd\"\nH: Handlers=sysrq kbd event3 leds\n";
    try std.testing.expect(kernelHas(list, "/dev/input/event12"));
    try std.testing.expect(kernelHas(list, "/dev/input/event3"));
    try std.testing.expect(!kernelHas(list, "/dev/input/event1"));
}

test "--uinput without --real-session is refused before any device or bus, even in a test session" {
    const testing = std.testing;
    var map: Environ.Map = .init(testing.allocator);
    defer map.deinit();
    var buf: [48]u8 = undefined;
    try map.put("NC_SESSION", "gnome");
    try map.put("XDG_RUNTIME_DIR", try std.fmt.bufPrint(&buf, "/run/user/{d}/nc-test", .{std.os.linux.getuid()}));
    // No bus to reach: a run that went further would fail with code 1.
    try map.put("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/bus");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(@as(u8, 2), run(testing.allocator, testing.io, &map, &out.writer, &.{"--uinput"}));
    try testing.expect(std.mem.indexOf(u8, out.written(), "ajoute --real-session") != null);
}
