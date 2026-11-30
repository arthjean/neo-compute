//! The capture controls of the KDE selftest (US-108), through the
//! dispatcher; the image a tool encoded is read from
//! `server.session.reducer.out`, the reduced pixels before JPEG.
//!
//! - `capture-window`: each colored mark of the marks fixture, found in
//!   `screenshot` of the screen (CaptureScreen) and in `screenshot` of its
//!   window (CaptureWindow cropped to `frameGeometry`), lies within 1 px of
//!   the rectangle the fixture wrote;
//! - `capture-covered`: the same marks in the window's image under a decoy
//!   that covers it, then minimized;
//! - `capture-budget`: `screenshot` of the screen under 30 ms at the p95,
//!   of the covered window under 60 ms (budgets `screenshot` and
//!   `bg-capture`);
//! - `capture-closed`: a window closed between `window_list` and the
//!   capture answers the closed-window message;
//! - `clipboard`: through ext-data-control, without a focused surface: a
//!   text the clip fixture copies is read, a copy it marks with
//!   `x-kde-passwordManagerHint` is refused unread (FR-26), and a text the
//!   server sets is what the fixture pastes.
//! - `password-mask-image`: the GTK fixture's password field, holding
//!   `s3cret`, is black in `screenshot` of its window under the decoy, and
//!   the pixels beside it are not (FR-42 through CaptureWindow).

const std = @import("std");
const core = @import("core");
const display = core.display;
const sock = @import("../wire/sock.zig");
const selftest = @import("../selftest.zig");
const gs = @import("../gnome/selftest_gnome.zig");
const sc = @import("../gnome/selftest_capture.zig");
const si = @import("../gnome/selftest_image.zig");
const ax = @import("../atspi/selftest_atspi.zig");
const Linux = @import("../../linux.zig").Linux;
const Report = selftest.Report;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Server = gs.Server;
const argsOf = sc.argsOf;
const Proc = sc.Proc;

const T = struct {
    r: *Report,
    a: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    backend: *Linux,
    server: *Server,

    fn image(t: *T, args: []const u8) gs.Answer {
        return sc.callImage(t.server, t.a, "screenshot", args);
    }

    fn pixels(t: *T) []const u8 {
        return t.server.session.reducer.out;
    }
};

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    var server: Server = .init(gpa, io, &backend, .{});
    defer server.deinit();
    var t: T = .{ .r = r, .a = arena.allocator(), .io = io, .map = map, .backend = &backend, .server = &server };
    var fx = Proc.start(t.a, io, map, "kde-marks", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "marks", "--size", "560x300" }) orelse return r.fail("capture-window", "cannot start the marks fixture", .{});
    defer fx.stop(io);
    const handle = gs.handleOf(&backend, t.a, io, si.marks_title) orelse return r.fail("capture-window", "the marks fixture's window did not show", .{});
    _ = gs.call(&server, t.a, "window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{handle}));
    io.sleep(.fromMilliseconds(300), .awake) catch {};

    // capture-window: the screen and the window in view.
    const rects = marksOf(&t, &fx, handle) orelse return r.fail("capture-window", "no layout of the marks fixture", .{});
    const dl = backend.displays();
    if (dl.len == 0) return r.fail("capture-window", "no display", .{});
    const m = display.Mapping.of(0, dl[0].rect, server.session.long_side);
    var why: []const u8 = "";
    const screen = t.image("{\"display\":0}");
    if (screen.is_error) return r.fail("capture-window", "screenshot: {s}", .{screen.text});
    const ssize = sc.sizeOf(screen.text) orelse return r.fail("capture-window", "{s}", .{screen.text});
    const screen_err = checkMarks(&t, rects, m, .{ 0, 0 }, ssize, &why) orelse return r.fail("capture-window", "screen image: {s}", .{why});
    const win = switch (sc.windowShot(&server, t.a, handle)) {
        .ok => |s| s,
        .err => |e| return r.fail("capture-window", "screenshot window: {s}", .{e}),
    };
    const origin = sc.originOf(win.text) orelse return r.fail("capture-window", "{s}", .{win.text});
    const window_err = checkMarks(&t, rects, m, origin, win.size, &why) orelse return r.fail("capture-window", "window image ({d}x{d} at {d},{d}): {s}", .{ win.size[0], win.size[1], origin[0], origin[1], why });
    r.ok("capture-window", "{d} marks, worst edge {d} px in CaptureScreen's image ({d}x{d}) and {d} px in CaptureWindow's, cropped to the frame ({d}x{d})", .{ rects.len, screen_err, ssize[0], ssize[1], window_err, win.size[0], win.size[1] });

    // capture-covered: a decoy over the whole screen, then minimized.
    var decoy = Proc.start(t.a, io, map, "kde-decoy", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen", "--app-id", "org.neocompute.Decoy" }) orelse return r.fail("capture-covered", "the decoy did not start", .{});
    defer decoy.stop(io);
    _ = gs.handleOf(&backend, t.a, io, "Leurre neo-compute") orelse return r.fail("capture-covered", "no decoy window", .{});
    io.sleep(.fromMilliseconds(500), .awake) catch {};
    const covered = switch (sc.windowShot(&server, t.a, handle)) {
        .ok => |s| s,
        .err => |e| return r.fail("capture-covered", "screenshot of the covered window: {s}", .{e}),
    };
    const corigin = sc.originOf(covered.text) orelse return r.fail("capture-covered", "{s}", .{covered.text});
    const covered_err = checkMarks(&t, rects, m, corigin, covered.size, &why) orelse return r.fail("capture-covered", "covered window: {s}", .{why});
    // Budgets, the window covered.
    var shot_lat: [20]u64 = undefined;
    var win_lat: [20]u64 = undefined;
    for (&shot_lat, &win_lat) |*s, *w| {
        const t0 = sock.nowNs();
        const g = t.image("{\"display\":0}");
        s.* = sock.nowNs() - t0;
        if (g.is_error) return r.fail("capture-budget", "screenshot: {s}", .{g.text});
        const t1 = sock.nowNs();
        const g2 = t.image(argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{handle}));
        w.* = sock.nowNs() - t1;
        if (g2.is_error) return r.fail("capture-budget", "screenshot window: {s}", .{g2.text});
    }
    std.mem.sort(u64, &shot_lat, {}, std.sort.asc(u64));
    std.mem.sort(u64, &win_lat, {}, std.sort.asc(u64));
    const sp95 = gs.percentile(&shot_lat, 95);
    const wp95 = gs.percentile(&win_lat, 95);
    const set = gs.call(&server, t.a, "window_set", argsOf(t.a, "{{\"window\":\"0x{x}\",\"state\":\"minimized\",\"observe\":\"none\"}}", .{handle}));
    if (set.is_error) return r.fail("capture-covered", "minimize: {s}", .{set.text});
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    const mini = switch (sc.windowShot(&server, t.a, handle)) {
        .ok => |s| s,
        .err => |e| return r.fail("capture-covered", "screenshot of the minimized window: {s}", .{e}),
    };
    const morigin = sc.originOf(mini.text) orelse return r.fail("capture-covered", "{s}", .{mini.text});
    const mini_err = checkMarks(&t, rects, m, morigin, mini.size, &why) orelse return r.fail("capture-covered", "minimized window: {s}", .{why});
    r.ok("capture-covered", "under a full-screen decoy, worst edge {d} px; minimized, {d} px", .{ covered_err, mini_err });
    // The budgets hold for the ReleaseFast server (bench.zig): a Debug
    // server's own work (JPEG reduction, the password scan) is reported,
    // and judged on a ReleaseFast server in a test session.
    const release = @import("builtin").mode != .debug;
    if (!release)
        r.ok("capture-budget", "screenshot p50 {d:.1} ms p95 {d:.1} ms, covered window p50 {d:.1} ms p95 {d:.1} ms (Debug; budgets 30 and 60 in ReleaseFast)", .{ gs.ms(shot_lat[10]), gs.ms(sp95), gs.ms(win_lat[10]), gs.ms(wp95) })
    else if (sp95 >= 30 * std.time.ns_per_ms or wp95 >= 60 * std.time.ns_per_ms)
        r.fail("capture-budget", "screenshot p95 {d:.1} ms (budget 30), covered window p95 {d:.1} ms (budget 60)", .{ gs.ms(sp95), gs.ms(wp95) })
    else
        r.ok("capture-budget", "screenshot p50 {d:.1} ms p95 {d:.1} ms (budget 30); covered window p50 {d:.1} ms p95 {d:.1} ms (budget 60), over 20 each", .{ gs.ms(shot_lat[10]), gs.ms(sp95), gs.ms(win_lat[10]), gs.ms(wp95) });

    clipboardControl(&t);
    passwordControl(&t);

    // capture-closed.
    fx.stop(io);
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        backend.clearGap();
        if (backend.windowRef(handle) == null) break;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const gone = t.image(argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{handle}));
    if (!gone.is_error or std.mem.indexOf(u8, gone.text, "Fenêtre fermée") == null) return r.fail("capture-closed", "screenshot of a closed window: {s}", .{gone.text});
    r.ok("capture-closed", "screenshot of a closed window: \"{s}\"", .{gone.text});
}

fn clipboardControl(t: *T) void {
    const r = t.r;
    const name = "clipboard";
    var fx = Proc.start(t.a, t.io, t.map, "kde-clip", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "clip" }) orelse return r.fail(name, "the clip fixture did not start", .{});
    defer fx.stop(t.io);
    const h = gs.handleOf(t.backend, t.a, t.io, "Presse-papiers neo-compute") orelse gs.handleOf(t.backend, t.a, t.io, "Fixture neo-compute") orelse return r.fail(name, "the clip fixture's window did not show", .{});
    // GTK sets the selection with the serial of its last input: its window
    // active, once.
    _ = gs.call(t.server, t.a, "window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{h}));
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    const Ev = struct {
        kind: []const u8,
        fn is(w: @This(), o: std.json.ObjectMap) bool {
            return selftest.isEvent(o, w.kind);
        }
    };
    const pid: i32 = @intCast(fx.child.id.?);
    _ = std.os.linux.kill(pid, std.os.linux.SIG.USR1);
    const copied = fx.log.wait(t.a, t.io, 3000, Ev{ .kind = "copied" }, Ev.is) orelse return r.fail(name, "the fixture logged no copy", .{});
    const want = copied.get("text").?.string;
    var got: gs.Answer = undefined;
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (true) {
        got = gs.call(t.server, t.a, "clipboard", "{\"mode\":\"get\"}");
        if (!got.is_error and std.mem.indexOf(u8, got.text, want) != null) break;
        if (sock.nowNs() > until) return r.fail(name, "get after the fixture copied \"{s}\": {s}", .{ want, got.text });
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    _ = std.os.linux.kill(pid, std.os.linux.SIG.USR2);
    _ = fx.log.wait(t.a, t.io, 3000, Ev{ .kind = "copied" }, Ev.is) orelse return r.fail(name, "the fixture logged no secret copy", .{});
    var secret: gs.Answer = undefined;
    const until2 = sock.nowNs() + 2 * std.time.ns_per_s;
    while (true) {
        secret = gs.call(t.server, t.a, "clipboard", "{\"mode\":\"get\"}");
        if (std.mem.indexOf(u8, secret.text, want) == null) break;
        if (sock.nowNs() > until2) break;
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    if (std.mem.indexOf(u8, secret.text, "nc-secret") != null or !secret.is_error) return r.fail(name, "a secret copy was read: {s}", .{secret.text});
    const set = gs.call(t.server, t.a, "clipboard", "{\"mode\":\"set\",\"text\":\"nc-from-kwin ü\"}");
    if (set.is_error) return r.fail(name, "set: {s}", .{set.text});
    _ = std.os.linux.kill(pid, std.os.linux.SIG.HUP);
    const pasted = fx.log.wait(t.a, t.io, 3000, Ev{ .kind = "pasted" }, Ev.is) orelse return r.fail(name, "the fixture logged no paste", .{});
    const ptext = if (pasted.get("text")) |v| (if (v == .string) v.string else "") else "";
    if (!std.mem.eql(u8, ptext, "nc-from-kwin ü")) return r.fail(name, "the fixture pasted \"{s}\"", .{ptext});
    r.ok(name, "through ext-data-control: read \"{s}\" the fixture copied; its copy marked x-kde-passwordManagerHint refused unread (\"{s}\"); \"nc-from-kwin ü\" set by the server and pasted by the fixture", .{ want, secret.text });
}

/// The GTK fixture's password field holding `s3cret`, in `screenshot` of
/// its window under the full-screen decoy: the field is black, the pixels
/// beside it are not (FR-42 through CaptureWindow).
fn passwordControl(t: *T) void {
    const r = t.r;
    const name = "password-mask-image";
    var fx = Proc.start(t.a, t.io, t.map, "kde-password", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail(name, "cannot start the fixture", .{});
    defer fx.stop(t.io);
    const gtk = gs.handleOf(t.backend, t.a, t.io, "Fixture neo-compute") orelse return r.fail(name, "the fixture's window did not show", .{});
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    const field = ax.idIn(t.server, t.a, gtk, "\\\"Mot de passe\\\"", "edit", "Mot de passe") orelse return r.fail(name, "no id for the password field", .{});
    const sv = ax.act(t.server, t.a, field, "set_value", ",\"value\":\"s3cret\"");
    if (sv.is_error) return r.fail(name, "set_value s3cret: {s}", .{sv.text});
    const tree = gs.call(t.server, t.a, "ui_tree", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    const line = ax.lineOf(tree.text, "edit", "Mot de passe") orelse return r.fail(name, "no password line in ui_tree", .{});
    const shot = switch (sc.windowShot(t.server, t.a, gtk)) {
        .ok => |s| s,
        .err => |e| return r.fail(name, "screenshot window: {s}", .{e}),
    };
    const origin = sc.originOf(shot.text) orelse return r.fail(name, "no origin: {s}", .{shot.text});
    const w: i32 = @intCast(shot.size[0]);
    const h: i32 = @intCast(shot.size[1]);
    // The field in the window image, 2 px inside its edges.
    const x0 = @max(0, line.rect[0] - origin[0] + 2);
    const y0 = @max(0, line.rect[1] - origin[1] + 2);
    const x1 = @min(w, line.rect[0] - origin[0] + line.rect[2] - 2);
    const y1 = @min(h, line.rect[1] - origin[1] + line.rect[3] - 2);
    if (x1 <= x0 or y1 <= y0) return r.fail(name, "the field {any} lies outside the window image {d}x{d} at {d},{d}", .{ line.rect, w, h, origin[0], origin[1] });
    const img = t.pixels();
    var lit: usize = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const i: usize = @intCast((y * w + x) * 4);
            if (img[i] | img[i + 1] | img[i + 2] != 0) lit += 1;
        }
    }
    // The row 6 px above the field: the mask is the field's, not the window's.
    var around: usize = 0;
    const ay = line.rect[1] - origin[1] - 6;
    if (ay >= 0 and ay < h) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const i: usize = @intCast((ay * w + x) * 4);
            if (img[i] | img[i + 1] | img[i + 2] != 0) around += 1;
        }
    }
    if (lit > 0) return r.fail(name, "{d} pixels of the password field are not black in the window's image", .{lit});
    if (around == 0) return r.fail(name, "the row above the field is black too: the mask is not the field's", .{});
    r.ok(name, "the field holding s3cret black in screenshot of its window under the decoy ({d}x{d} px), {d} of {d} pixels lit 6 px above it", .{ x1 - x0, y1 - y0, around, x1 - x0 });
}

/// The marks in physical desktop pixels, from the fixture's layout.
fn marksOf(t: *T, fx: *Proc, handle: u64) ?[]const display.Rect {
    _ = handle;
    const Any = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return selftest.isEvent(o, "layout");
        }
    };
    var last: ?std.json.ObjectMap = null;
    while (fx.log.wait(t.a, t.io, 200, {}, Any.is)) |l| last = l;
    const layout = (last orelse return null).get("controls").?.object;
    const list = t.backend.kde.?.windows(t.a) orelse return null;
    const w = for (list) |x| {
        if (std.mem.eql(u8, x.title, si.marks_title)) break x;
    } else return null;
    const out = t.a.alloc(display.Rect, si.mark_colors.len) catch return null;
    const n = selftest.num;
    for (out, 0..) |*r, i| {
        const v = (layout.get(argsOf(t.a, "mark:{d}", .{i})) orelse return null).array.items;
        r.* = t.backend.kde.?.physical(.{
            .x = @intFromFloat(@round(@as(f64, @floatFromInt(w.buffer.x)) + n(v[0]))),
            .y = @intFromFloat(@round(@as(f64, @floatFromInt(w.buffer.y)) + n(v[1]))),
            .w = @intFromFloat(@round(n(v[2]))),
            .h = @intFromFloat(@round(n(v[3]))),
        });
    }
    return out;
}

fn checkMarks(t: *T, rects: []const display.Rect, m: display.Mapping, off: [2]i32, size: [2]u32, why: *[]const u8) ?i32 {
    var worst: i32 = 0;
    for (rects, 0..) |phys, i| {
        var want = m.rectToScreenshot(phys);
        want.x -= off[0];
        want.y -= off[1];
        const got = si.findMark(t.pixels(), size[0], size[1], want, si.mark_colors[i]) orelse {
            why.* = argsOf(t.a, "mark {d} not found around {d},{d},{d},{d}", .{ i, want.x, want.y, want.w, want.h });
            return null;
        };
        const e = si.edgeError(got, want);
        if (e > 1) {
            why.* = argsOf(t.a, "mark {d} at {d},{d},{d},{d}, written {d},{d},{d},{d}", .{ i, got.x, got.y, got.w, got.h, want.x, want.y, want.w, want.h });
            return null;
        }
        worst = @max(worst, e);
    }
    return worst;
}
