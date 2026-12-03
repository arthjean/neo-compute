//! `neo-compute token-probe` under GNOME (US-101): where the focus a window
//! takes comes from. A window of a Wayland client takes the focus inside an
//! input event Mutter processes, or with an activation token: the Shell
//! creates one when the user activates a notification, the dash or the
//! overview, and the client gives it back to Mutter (xdg_activation_v1). The
//! probe records, through the extension's test hooks, each startup sequence
//! Mutter adds or removes and each change of the focused window, with the
//! input event being processed at that moment, in these cases:
//!
//! - A: the covered notifier's notification, sent by an action of the
//!   background server, clicked on its banner by a RemoteDesktop session
//!   (a virtual pointer: a real event, of a device without a node);
//! - B: the same notification activated by the Shell's own code, outside
//!   any event;
//! - C: the covered notifier calling gtk_window_present, which asks Mutter
//!   for a token of its own;
//! - D: a new process's first window (the launcher's posix_spawn gives no
//!   token);
//! - E: Main.activateWindow through the extension's Activate.
//!
//! In a test session of tools/linux-session only, through the extension's
//! test interface (a build with -Dtest-hooks=true):
//!
//!   zig build session -- gnome exec -- zig-out/bin/neo-compute token-probe

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("shell.zig");
const extension = @import("extension.zig");
const input_probe = @import("input_probe.zig");
const Injector = @import("injector.zig").Injector;
const ei = @import("../wire/ei.zig");
const selftest = @import("../selftest.zig");
const gs = @import("selftest_gnome.zig");
const sc = @import("selftest_capture.zig");
const ax = @import("../atspi/selftest_atspi.zig");
const Linux = @import("../../linux.zig").Linux;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const test1 = dbus.ifaces.org_neocompute_Shell1_Test;
const Proc = sc.Proc;
const argsOf = sc.argsOf;
const isEvent = selftest.isEvent;

pub const refused = "token-probe installe l'extension et ouvre des fenêtres : lance-le par zig build session -- gnome exec.";

const notifier_title = "Notifieur neo-compute";
const decoy_title = "Leurre neo-compute";
const notification_title = "Notification neo-compute";

pub fn run(gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer, args: []const [:0]const u8) u8 {
    _ = args;
    if (!input_probe.inBench(map) or !std.mem.eql(u8, map.get("NC_SESSION") orelse "", "gnome")) {
        out.print("{s}\n", .{refused}) catch {};
        return 2;
    }
    if (!extension.has_test_hooks) {
        out.writeAll("token-probe passe par l'interface de test de l'extension : reconstruis avec zig build (-Dtest-hooks=true).\n") catch {};
        return 2;
    }
    var r: selftest.Report = .{ .log = out };
    if (!gs.extensionControl(&r, gpa, io, map)) {
        out.writeAll("token-probe : extension indisponible.\n") catch {};
        return 1;
    }
    return probe(gpa, io, map, out) catch |e| {
        out.print("token-probe : échec ({t}).\n", .{e}) catch {};
        out.flush() catch {};
        return 1;
    };
}

const P = struct {
    a: Allocator,
    gpa: Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    bus: *dbus.Connection,
    peer: shell.Peer,
    server: *gs.Server,
    backend: *Linux,
    notifier: *Proc,

    fn line(p: *P, comptime f: []const u8, args: anytype) void {
        p.out.print("token-probe : " ++ f ++ "\n", args) catch {};
        p.out.flush() catch {};
    }

    fn sleep(p: *P, ms: u64) void {
        p.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
    }

    fn trace(p: *P, on: bool) !void {
        _ = p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.TraceTokens, .{on}, struct {}, 1000) catch |e| {
            p.line("TraceTokens : {s} {s}", .{ p.bus.errorName(), p.bus.errorText() });
            return e;
        };
    }

    fn dump(p: *P, case: []const u8) !void {
        const v = p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.TokenTrace, .{}, struct { []const u8 }, 1000) catch |e| {
            p.line("TokenTrace : {s} {s}", .{ p.bus.errorName(), p.bus.errorText() });
            return e;
        };
        p.line("{s} : {s}", .{ case, v[0] });
    }

    fn notification(p: *P, activate: bool) !struct { bool, shell.Box } {
        return p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.Notification, .{ @as([]const u8, notification_title), activate }, struct { bool, shell.Box }, 1000) catch |e| {
            p.line("Notification : {s} {s}", .{ p.bus.errorName(), p.bus.errorText() });
            return e;
        };
    }

    fn windowId(p: *P, title: []const u8) u64 {
        const list = p.backend.gnome.?.windows(p.a) orelse return 0;
        for (list) |w| if (std.mem.eql(u8, w.title, title)) return w.id;
        return 0;
    }

    fn focused(p: *P) []const u8 {
        const list = p.backend.gnome.?.windows(p.a) orelse return "?";
        for (list) |w| if (w.focused) return p.a.dupe(u8, w.title) catch "?";
        return "(aucune)";
    }

    fn front(p: *P) void {
        const id = p.windowId(decoy_title);
        for (0..60) |_| {
            if (std.mem.eql(u8, p.focused(), decoy_title)) return;
            _ = shell.activate(p.a, p.peer, id) catch {};
            p.sleep(50);
        }
    }

    fn waitLog(p: *P, comptime event: []const u8, ms: u32) ?std.json.ObjectMap {
        const Is = struct {
            fn is(_: void, o: std.json.ObjectMap) bool {
                return isEvent(o, event);
            }
        };
        return p.notifier.log.wait(p.a, p.io, ms, {}, Is.is);
    }

    /// The background server's action on the covered notifier.
    fn invoke(p: *P, handle: u64, name: []const u8) !void {
        const query = argsOf(p.a, "role:button {s}", .{name});
        const id = ax.idIn(p.server, p.a, handle, query, "button", name) orelse return error.NoButton;
        const got = gs.call(p.server, p.a, "ui_act", argsOf(p.a, "{{\"id\":\"{s}\",\"action\":\"invoke\",\"observe\":\"none\"}}", .{id}));
        if (got.is_error) {
            p.line("ui_act {s} : {s}", .{ name, got.text });
            return error.ActionFailed;
        }
    }

    /// Sends the notification and, with `banner`, waits for its banner to
    /// rest in place (it slides in from above the top edge).
    fn notify(p: *P, handle: u64, banner: bool) !shell.Box {
        try p.invoke(handle, "Notifier");
        _ = p.waitLog("notified", 3000) orelse return error.NotNotified;
        var last: shell.Box = .{ .x = 0, .y = -1, .w = 0, .h = 0 };
        const until = sock.nowNs() + 5 * std.time.ns_per_s;
        while (sock.nowNs() < until) {
            const found, const box = try p.notification(false);
            if (found and !banner) return box;
            if (found and box.w > 0 and box.y >= 0 and std.meta.eql(box, last)) return box;
            last = box;
            p.sleep(100);
        }
        return error.NoBanner;
    }
};

fn probe(gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer) !u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var bus = try dbus.Connection.session(gpa, map, 1000);
    defer bus.deinit();
    var owner_buf: [64]u8 = undefined;
    var owner_len: usize = 0;
    if (shell.probe(a, &bus, &owner_buf, &owner_len) != .ready) return error.ExtensionNotReady;
    const peer: shell.Peer = .{ .c = &bus, .dest = owner_buf[0..owner_len] };

    const rules = try a.dupe(core.policy.Rule, &.{.{ .exe = "python3", .level = .full }});
    var py_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink("/usr/bin/python3", &py_buf, py_buf.len);
    const py = if (linux.errno(n) == .SUCCESS) std.fs.path.basename(py_buf[0..n]) else "python3";
    const all_rules = try std.mem.concat(a, core.policy.Rule, &.{ rules, &.{.{ .exe = py, .level = .full }} });
    const pol: core.policy.Policy = .{ .builtin = Linux.policy_rules, .rules = all_rules };
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    var server: gs.Server = .init(gpa, io, &backend, .{ .policy = &pol, .mode = .background });
    defer server.deinit();

    var notifier = Proc.start(a, io, map, "token-notifier", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "notify" }) orelse return error.FixtureFailed;
    defer notifier.stop(io);
    const handle = gs.handleOf(&backend, a, io, notifier_title) orelse return error.FixtureFailed;
    var decoy = Proc.start(a, io, map, "token-decoy", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen" }) orelse return error.FixtureFailed;
    defer decoy.stop(io);
    _ = gs.handleOf(&backend, a, io, decoy_title) orelse return error.FixtureFailed;

    var p: P = .{ .a = a, .gpa = gpa, .io = io, .out = out, .bus = &bus, .peer = peer, .server = &server, .backend = &backend, .notifier = &notifier };
    p.front();
    p.line("focus au départ : {s}", .{p.focused()});
    // Names the notifier the session's target.
    _ = gs.call(&server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{handle}));

    // A: the banner clicked by a virtual pointer.
    {
        try p.trace(true);
        const box = try p.notify(handle, true);
        var why: []const u8 = "";
        var inj = Injector.open(gpa, &bus, &why) orelse {
            p.line("A : EI indisponible ({s})", .{why});
            return error.NoEi;
        };
        defer inj.close();
        // From a display's corner Mutter's barriers keep one axis of the
        // first motion: sent again until the pointer is on the banner.
        const cx = box.x + @divTrunc(box.w, 2);
        const cy = box.y + @divTrunc(box.h, 2);
        var at: [2]i32 = .{ -1, -1 };
        for (0..10) |_| {
            try inj.moveTo(@floatFromInt(cx), @floatFromInt(cy));
            p.sleep(50);
            const w = try p.bus.callTyped(p.a, p.peer.dest, shell.object_path, test1.Witness, .{}, struct { u64, i32, i32, u32, u32, []const u8, u32 }, 1000);
            at = .{ w[1], w[2] };
            if (@abs(at[0] - cx) <= 2 and @abs(at[1] - cy) <= 2) break;
        }
        p.line("A : pointeur en ({d}, {d}) pour ({d}, {d})", .{ at[0], at[1], cx, cy });
        for ([_]bool{ true, false }) |press| {
            try inj.ctx.button(inj.abs, 0x110, press);
            try inj.ctx.frame(inj.abs, ei.Context.nowUs());
            p.sleep(30);
        }
        const invoked = p.waitLog("action-invoked", 3000);
        p.sleep(700);
        p.line("A (bannière {any}, clic EI) : action reçue {s}, focus {s}", .{ box, if (invoked != null) "oui" else "non", p.focused() });
        try p.dump("A");
    }
    p.front();
    p.sleep(300);
    _ = try p.dump("A, retour au leurre");

    // B: activated by the Shell's code, outside any event.
    {
        _ = try p.notify(handle, false);
        _ = try p.notification(true);
        const invoked = p.waitLog("action-invoked", 3000);
        p.sleep(700);
        p.line("B (activée hors événement) : action reçue {s}, focus {s}", .{ if (invoked != null) "oui" else "non", p.focused() });
        try p.dump("B");
    }
    p.front();
    p.sleep(300);
    _ = try p.dump("B, retour au leurre");

    // C: the client's own token.
    {
        try p.invoke(handle, "Se présenter");
        _ = p.waitLog("presented", 3000);
        p.sleep(1000);
        p.line("C (gtk_window_present du notifieur recouvert) : focus {s}", .{p.focused()});
        try p.dump("C");
    }
    p.front();
    p.sleep(300);
    _ = try p.dump("C, retour au leurre");

    // D: a new process.
    {
        var other = Proc.start(a, io, map, "token-new", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "swatch", "--size", "400x300" }) orelse return error.FixtureFailed;
        defer other.stop(io);
        _ = gs.handleOf(&backend, a, io, "Nuancier neo-compute");
        p.sleep(700);
        p.line("D (nouveau processus) : focus {s}", .{p.focused()});
        try p.dump("D");
        other.stop(io);
        p.sleep(300);
    }
    p.front();
    p.sleep(300);
    try p.dump("E (Activate du leurre)");
    try p.trace(false);
    return 0;
}
