//! The US-096 controls of `neo-compute selftest` under GNOME: the images
//! of ScreenCast, through the dispatcher (decision 0014, amendment of
//! 2026-11-29). A selftest reads the image a tool encoded from
//! `server.session.reducer.out`, the reduced pixels before JPEG.
//!
//! - `capture-oracle`: at scales 1, 2 and 1.5, the raw frame of the
//!   monitor stream against the Shell's own picture of its stage (the
//!   extension's `CaptureScreen`, the slow path of A25): same size, and
//!   the same pixels but for a fraction of a percent.
//! - `capture-window` (scale 1) and `capture-scale` (2, then 1.5): each
//!   colored mark of the marks fixture, found in `screenshot` of the
//!   screen and in `screenshot` of its window, lies within 1 px of the
//!   rectangle the fixture wrote; the raw frames are the logical sizes
//!   times the scale.
//! - `capture-damage`: Mutter's damage metadata names the region a color
//!   change of the swatch repainted, not the whole display; the change
//!   counter of the swatch's window counts it, though AT-SPI reports
//!   nothing; and an action settles on it: while the swatch animates,
//!   `ui_act` times out its settling once a stream watches the display,
//!   and settles once the animation stops.
//! - `ui-marks`: `ui_tree marks` draws the ids on the image of the GTK
//!   fixture's window, within 8 ms beyond `screenshot` and `ui_tree` of
//!   that window at the p95 (budget `marks`).
//! - `password-mask-image`: in a `zoom` on the GTK fixture's password
//!   field holding s3cret, every pixel of the field is black.
//! - `capture-minimized` and `capture-scan-refused`: a minimized window
//!   answers the PRD's text without an image; a window whose password
//!   scan cannot be done (its client stopped) is refused (FR-42).
//! - `capture-indicator` (D11): GNOME's sharing indicator shows while a
//!   stream is open and is gone once the server's streams closed.
//! - `capture-label`: whether the control label of US-094 shows in the
//!   monitor stream (measured: the decision on it follows the measure).

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const display = core.display;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("shell.zig");
const displays = @import("displays.zig");
const screencast = @import("screencast.zig");
const selftest = @import("../selftest.zig");
const gs = @import("selftest_gnome.zig");
const sc = @import("selftest_capture.zig");
const ax = @import("../atspi/selftest_atspi.zig");
const Linux = @import("../../linux.zig").Linux;
const Report = selftest.Report;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Server = gs.Server;
const call = gs.call;
const argsOf = sc.argsOf;
const Proc = sc.Proc;
const test1 = dbus.ifaces.org_neocompute_Shell1_Test;
const shell1 = dbus.ifaces.org_neocompute_Shell1;

pub const names = [_][]const u8{ "capture-oracle", "capture-window", "capture-scale", "capture-damage", "ui-marks", "password-mask-image", "capture-minimized", "capture-scan-refused", "capture-indicator", "capture-label" };

pub const marks_title = "Repères neo-compute";
/// gtk_fixture.py MARKS, as BGR.
pub const mark_colors = [_][3]u8{ .{ 0, 0, 217 }, .{ 0, 153, 0 }, .{ 217, 0, 0 }, .{ 217, 0, 217 }, .{ 153, 153, 0 }, .{ 0, 0, 0 } };
const memfd_len = 3840 * 2160 * 4 + (1 << 20);

const Ctx = struct {
    r: *Report,
    a: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    backend: *Linux,
    server: *Server,
    peer: shell.Peer,
    memfd: i32 = -1,
    mem: []const u8 = &.{},

    fn tool(t: *Ctx, name: []const u8, args: []const u8) gs.Answer {
        return call(t.server, t.a, name, args);
    }

    fn image(t: *Ctx, name: []const u8, args: []const u8) gs.Answer {
        return sc.callImage(t.server, t.a, name, args);
    }

    /// The reduced image of the last tool, `w` pixels wide.
    fn pixels(t: *Ctx) []const u8 {
        return t.server.session.reducer.out;
    }

    fn window(t: *Ctx, title: []const u8) ?shell.Window {
        const list = t.backend.gnome.?.windows(t.a) orelse return null;
        for (list) |w| if (std.mem.eql(u8, w.title, title)) return w;
        return null;
    }

    fn sleep(t: *Ctx, ms: u64) void {
        t.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
    }
};

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map, backend: *Linux, server: *Server, peer: shell.Peer) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var t: Ctx = .{ .r = r, .a = arena.allocator(), .io = io, .map = map, .backend = backend, .server = server, .peer = peer };
    const fd = linux.memfd_create("neo-compute-selftest", linux.MFD.CLOEXEC);
    if (linux.errno(fd) == .SUCCESS) {
        t.memfd = @intCast(fd);
        if (linux.errno(linux.ftruncate(t.memfd, memfd_len)) == .SUCCESS) {
            const addr = linux.mmap(null, memfd_len, .{ .READ = true }, .{ .TYPE = .SHARED }, t.memfd, 0);
            if (linux.errno(addr) == .SUCCESS) t.mem = @as([*]const u8, @ptrFromInt(addr))[0..memfd_len];
        }
    }
    defer if (t.mem.len > 0) {
        _ = linux.munmap(@constCast(t.mem.ptr), t.mem.len);
    };
    defer if (t.memfd >= 0) {
        _ = linux.close(t.memfd);
    };

    geometryControls(&t);
    damageControl(&t, gpa);
    gtkControls(&t);
    indicatorControl(&t, gpa);
    labelControl(&t);
}

// ---------------------------------------------------------------- geometry

/// The latest layout the fixture wrote: its controls in surface
/// coordinates.
fn layoutOf(t: *Ctx, fx: *Proc) ?std.json.ObjectMap {
    const Any = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return selftest.isEvent(o, "layout");
        }
    };
    var last: ?std.json.ObjectMap = null;
    while (fx.log.wait(t.a, t.io, 50, {}, Any.is)) |l| last = l;
    if (last == null) {
        var all: selftest.FixtureLog = .{ .path = fx.log.path };
        while (all.wait(t.a, t.io, 50, {}, Any.is)) |l| last = l;
    }
    return (last orelse return null).get("controls").?.object;
}

/// Control `name` of `layout` in physical desktop pixels, the window's
/// buffer at `buffer` (logical).
fn physicalOf(t: *Ctx, layout: std.json.ObjectMap, name: []const u8, buffer: shell.Box) ?display.Rect {
    const v = layout.get(name) orelse return null;
    const lr = v.array.items;
    const n = selftest.num;
    return t.backend.gnome.?.physical(.{
        .x = @intFromFloat(@round(@as(f64, @floatFromInt(buffer.x)) + n(lr[0]))),
        .y = @intFromFloat(@round(@as(f64, @floatFromInt(buffer.y)) + n(lr[1]))),
        .w = @intFromFloat(@round(n(lr[2]))),
        .h = @intFromFloat(@round(n(lr[3]))),
    });
}

/// The bounding box, in an image `w` x `h`, of the pixels at least half
/// of mark color `color` over white, searched 8 px around `want`.
pub fn findMark(img: []const u8, w: u32, h: u32, want: display.Rect, color: [3]u8) ?display.Rect {
    const x0: i32 = @max(0, want.x - 8);
    const y0: i32 = @max(0, want.y - 8);
    const x1: i32 = @min(@as(i32, @intCast(w)), want.x + want.w + 8);
    const y1: i32 = @min(@as(i32, @intCast(h)), want.y + want.h + 8);
    var bx0: i32 = std.math.maxInt(i32);
    var by0: i32 = std.math.maxInt(i32);
    var bx1: i32 = -1;
    var by1: i32 = -1;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const i = (@as(usize, @intCast(y)) * w + @as(usize, @intCast(x))) * 4;
            if (i + 3 > img.len) return null;
            // How far the pixel went from white toward the mark, on the
            // channels the mark darkens.
            var sum: f64 = 0;
            var k: usize = 0;
            for (0..3) |ch| {
                const c: f64 = @floatFromInt(color[ch]);
                if (255 - c < 100) continue;
                sum += (255 - @as(f64, @floatFromInt(img[i + ch]))) / (255 - c);
                k += 1;
            }
            if (k == 0 or sum / @as(f64, @floatFromInt(k)) < 0.5) continue;
            bx0 = @min(bx0, x);
            by0 = @min(by0, y);
            bx1 = @max(bx1, x + 1);
            by1 = @max(by1, y + 1);
        }
    }
    if (bx1 < 0) return null;
    return .{ .x = bx0, .y = by0, .w = bx1 - bx0, .h = by1 - by0 };
}

pub fn edgeError(got: display.Rect, want: display.Rect) i32 {
    var worst: i32 = 0;
    for ([_]i32{ got.x - want.x, got.y - want.y, got.right() - want.right(), got.bottom() - want.bottom() }) |d| worst = @max(worst, @as(i32, @intCast(@abs(d))));
    return worst;
}

/// Every mark in the last image, `off` its top-left corner in screenshot
/// coordinates; the worst edge error, or a failure.
fn checkMarks(t: *Ctx, rects: []const display.Rect, m: display.Mapping, off: [2]i32, size: [2]u32, why: *[]const u8) ?i32 {
    var worst: i32 = 0;
    for (rects, 0..) |phys, i| {
        var want = m.rectToScreenshot(phys);
        want.x -= off[0];
        want.y -= off[1];
        const got = findMark(t.pixels(), size[0], size[1], want, mark_colors[i]) orelse {
            why.* = argsOf(t.a, "mark {d} not found around {d},{d},{d},{d}", .{ i, want.x, want.y, want.w, want.h });
            return null;
        };
        const e = edgeError(got, want);
        if (e > 1) {
            why.* = argsOf(t.a, "mark {d} at {d},{d},{d},{d}, written {d},{d},{d},{d}", .{ i, got.x, got.y, got.w, got.h, want.x, want.y, want.w, want.h });
            return null;
        }
        worst = @max(worst, e);
    }
    return worst;
}

/// Waits for display 0 at `scale`, and lets the windows settle.
fn applyScale(t: *Ctx, scale: f64) ?[]const u8 {
    displays.applyScale(t.a, t.peer.c, scale) catch |e| return argsOf(t.a, "scale {d}: {t} {s}", .{ scale, e, t.peer.c.errorText() });
    const deadline = sock.nowNs() + 3 * std.time.ns_per_s;
    while (sock.nowNs() < deadline) {
        t.backend.clearGap();
        if (t.backend.displays().len == 1 and t.backend.displayInfo(0).dpi == @as(u32, @intFromFloat(@round(96 * scale)))) break;
        t.sleep(20);
    }
    t.sleep(800);
    return null;
}

/// The Shell's picture of its stage against the monitor stream's last
/// frame: the share of pixels more than 8 apart on a channel, or a
/// failure.
fn oracle(t: *Ctx, why: *[]const u8) ?f64 {
    if (t.mem.len == 0) {
        why.* = "no memfd";
        return null;
    }
    // A fresh frame of the stream first.
    const shot = t.image("screenshot", "{\"display\":0}");
    if (shot.is_error) {
        why.* = argsOf(t.a, "screenshot: {s}", .{shot.text});
        return null;
    }
    t.backend.clearGap();
    const frame = switch (t.backend.capture(0, t.a)) {
        .frame => |f| f,
        .failed => |m| {
            why.* = argsOf(t.a, "capture: {s}", .{m});
            return null;
        },
    };
    _ = linux.lseek(t.memfd, 0, linux.SEEK.SET);
    const v = t.peer.c.callTyped(t.a, t.peer.dest, shell.object_path, test1.CaptureScreen, .{dbus.Fd{ .fd = t.memfd }}, struct { u32, u32, u32, u32, u64, u64, u64, u64 }, 5000) catch {
        why.* = argsOf(t.a, "CaptureScreen: {s}", .{t.peer.c.errorText()});
        return null;
    };
    const w, const h, const stride, const nch = .{ v[0], v[1], v[2], v[3] };
    if (w != frame.width or h != frame.height) {
        why.* = argsOf(t.a, "the Shell's picture is {d}x{d}, the stream's frame {d}x{d}", .{ w, h, frame.width, frame.height });
        return null;
    }
    var apart: u64 = 0;
    for (0..h) |y| for (0..w) |x| {
        const o = t.mem[y * stride + x * nch ..][0..3];
        const f = frame.pixels[y * frame.stride + x * 4 ..][0..3];
        // The Shell's pixbuf is RGB, the stream BGRx.
        const d = @max(@abs(@as(i16, o[0]) - f[2]), @abs(@as(i16, o[1]) - f[1]), @abs(@as(i16, o[2]) - f[0]));
        if (d > 8) apart += 1;
    };
    return @as(f64, @floatFromInt(apart)) * 100 / @as(f64, @floatFromInt(@as(u64, w) * h));
}

fn geometryControls(t: *Ctx) void {
    var fx = Proc.start(t.a, t.io, t.map, "marks", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "marks", "--size", "560x300" }) orelse {
        for ([_][]const u8{ "capture-oracle", "capture-window", "capture-scale" }) |n| t.r.fail(n, "cannot start the marks fixture", .{});
        return;
    };
    defer fx.stop(t.io);
    const handle = gs.handleOf(t.backend, t.a, t.io, marks_title) orelse {
        for ([_][]const u8{ "capture-oracle", "capture-window", "capture-scale" }) |n| t.r.fail(n, "the marks fixture's window did not show", .{});
        return;
    };
    _ = t.tool("window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{handle}));
    defer _ = displays.applyScale(t.a, t.peer.c, 1) catch {};
    var oracle_lines: [3][]const u8 = undefined;
    var scale_lines: [2][]const u8 = undefined;
    var oracle_failed: ?[]const u8 = null;
    var window_failed: ?[]const u8 = null;
    var scale_failed: ?[]const u8 = null;
    for ([_]f64{ 1, 2, 1.5 }, 0..) |scale, si| {
        const geometry = if (si == 0) "capture-window" else "capture-scale";
        if (applyScale(t, scale)) |e| {
            if (si == 0) window_failed = e else scale_failed = e;
            oracle_failed = oracle_failed orelse e;
            continue;
        }
        // The oracle: the stream's frame is the Shell's own picture.
        var why: []const u8 = "";
        if (oracle(t, &why)) |share| {
            if (share > 0.5) oracle_failed = oracle_failed orelse argsOf(t.a, "scale {d}: {d:.3} % of the pixels more than 8 apart (budget 0.5 %)", .{ scale, share });
            oracle_lines[si] = argsOf(t.a, "scale {d}: {d:.3} % apart", .{ scale, share });
        } else oracle_failed = oracle_failed orelse argsOf(t.a, "scale {d}: {s}", .{ scale, why });

        const fail: *?[]const u8 = if (si == 0) &window_failed else &scale_failed;
        const result = geometryAt(t, &fx, handle, scale) catch |e| {
            fail.* = fail.* orelse argsOf(t.a, "scale {d}: {t}", .{ scale, e });
            continue;
        };
        switch (result) {
            .failed => |m| fail.* = fail.* orelse argsOf(t.a, "scale {d}: {s}", .{ scale, m }),
            .ok => |line| if (si == 0) {
                t.r.ok(geometry, "{s}", .{line});
            } else {
                scale_lines[si - 1] = line;
            },
        }
    }
    if (window_failed) |m| t.r.fail("capture-window", "{s}", .{m});
    if (scale_failed) |m| t.r.fail("capture-scale", "{s}", .{m}) else t.r.ok("capture-scale", "{s}; {s}", .{ scale_lines[0], scale_lines[1] });
    if (oracle_failed) |m| t.r.fail("capture-oracle", "{s}", .{m}) else t.r.ok("capture-oracle", "the monitor stream's raw frame against the Shell's picture of its stage, same size: {s}; {s}; {s}", .{ oracle_lines[0], oracle_lines[1], oracle_lines[2] });
}

const Geometry = union(enum) { ok: []const u8, failed: []const u8 };

fn geometryAt(t: *Ctx, fx: *Proc, handle: u64, scale: f64) !Geometry {
    const layout = layoutOf(t, fx) orelse return .{ .failed = "no layout of the marks fixture" };
    const w = t.window(marks_title) orelse return .{ .failed = "the marks window is gone" };
    var rects: [mark_colors.len]display.Rect = undefined;
    for (&rects, 0..) |*r, i| r.* = physicalOf(t, layout, argsOf(t.a, "mark:{d}", .{i}), w.buffer) orelse return .{ .failed = argsOf(t.a, "the layout lacks mark:{d}", .{i}) };
    const g = &t.backend.gnome.?;
    const lay = g.currentLayout() orelse return .{ .failed = "no display layout" };
    const mon = lay.monitors[0];
    const dl = t.backend.displays();
    const m = display.Mapping.of(0, dl[0].rect, t.server.session.long_side);
    var why: []const u8 = "";

    // The screen.
    const screen = t.image("screenshot", "{\"display\":0}");
    if (screen.is_error) return .{ .failed = argsOf(t.a, "screenshot: {s}", .{screen.text}) };
    const ssize = sc.sizeOf(screen.text) orelse return .{ .failed = screen.text };
    const screen_err = checkMarks(t, &rects, m, .{ 0, 0 }, ssize, &why) orelse return .{ .failed = argsOf(t.a, "screen image: {s}", .{why}) };
    t.backend.clearGap();
    const raw = switch (t.backend.capture(0, t.a)) {
        .frame => |f| f,
        .failed => |e| return .{ .failed = e },
    };
    const want_w: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(mon.logical.w)) * scale));
    if (raw.width != want_w) return .{ .failed = argsOf(t.a, "raw screen frame {d} px wide, logical {d} x {d} = {d}", .{ raw.width, mon.logical.w, scale, want_w }) };

    // The window.
    const win = switch (sc.windowShot(t.server, t.a, handle)) {
        .ok => |s| s,
        .err => |e| return .{ .failed = argsOf(t.a, "screenshot window: {s}", .{e}) },
    };
    const origin = sc.originOf(win.text) orelse return .{ .failed = win.text };
    const window_err = checkMarks(t, &rects, m, origin, win.size, &why) orelse {
        const raw_w = switch (t.backend.cast.?.window(w.id)) {
            .ok => |f| f,
            else => return .{ .failed = argsOf(t.a, "window image: {s}; no raw frame", .{why}) },
        };
        return .{ .failed = argsOf(t.a, "window image: {s}; stream {d}x{d}, crop {any}, buffer {any}, frame {any}, image {d}x{d} at {d},{d}", .{ why, raw_w.width, raw_w.height, raw_w.crop, w.buffer, w.frame, win.size[0], win.size[1], origin[0], origin[1] }) };
    };
    const wraw = switch (t.backend.captureWindow(handle)) {
        .ok => |f| f,
        else => return .{ .failed = "captureWindow failed" },
    };
    const want_ww: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(w.frame.w)) * scale));
    if (@abs(@as(i64, wraw.frame.width) - want_ww) > 1) return .{ .failed = argsOf(t.a, "raw window frame {d} px wide, logical {d} x {d} = {d}", .{ wraw.frame.width, w.frame.w, scale, want_ww }) };
    const stream = t.backend.cast.?.windowSize(w.id) orelse .{ 0, 0 };
    return .{ .ok = argsOf(t.a, "scale {d}: {d} marks, worst edge {d} px on the screen ({d}x{d}) and {d} px in the window image ({d}x{d}); raw screen {d} = {d} x {d}, raw window {d}x{d} for a frame of {d}x{d} logical (window stream {d}x{d})", .{
        scale, rects.len, screen_err, ssize[0], ssize[1], window_err, win.size[0], win.size[1], raw.width, mon.logical.w, scale, wraw.frame.width, wraw.frame.height, w.frame.w, w.frame.h, stream[0], stream[1],
    }) };
}

// ---------------------------------------------------------------- damage

fn invoke(t: *Ctx, server: *Server, id: []const u8) gs.Answer {
    return call(server, t.a, "ui_act", argsOf(t.a, "{{\"id\":\"{s}\",\"action\":\"invoke\",\"observe\":\"delta\"}}", .{id}));
}

fn settleOf(text: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, text, "settle") orelse return "?";
    return std.mem.sliceTo(text[at..], '\n');
}

/// N of "settled in N ms".
fn settledMs(text: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, text, "settled in ") orelse return null;
    const rest = text[at + "settled in ".len ..];
    const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

fn damageControl(t: *Ctx, gpa: Allocator) void {
    const name = "capture-damage";
    // A server whose streams are not open yet.
    var backend: Linux = .initSession(gpa, t.io, t.map);
    defer backend.deinit();
    var server: Server = .init(gpa, t.io, &backend, .{});
    defer server.deinit();
    var fx = Proc.start(t.a, t.io, t.map, "damage", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "swatch", "--size", "600x400" }) orelse return t.r.fail(name, "cannot start the swatch", .{});
    defer fx.stop(t.io);
    const handle = gs.handleOf(&backend, t.a, t.io, "Nuancier neo-compute") orelse return t.r.fail(name, "the swatch's window did not show", .{});
    _ = call(&server, t.a, "window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{handle}));
    t.sleep(300);
    const animate = ax.idIn(&server, t.a, handle, "role:button Animer", "button", "Animer") orelse return t.r.fail(name, "no id for Animer", .{});
    const stop = ax.idIn(&server, t.a, handle, "role:button Arrêter", "button", "Arrêter") orelse return t.r.fail(name, "no id for Arrêter", .{});
    const nothing = ax.idIn(&server, t.a, handle, "role:button Rien", "button", "Rien") orelse return t.r.fail(name, "no id for Rien", .{});

    // 1. No stream watches the display: the animation goes unseen.
    const unseen = invoke(t, &server, animate);
    if (unseen.is_error or (settledMs(unseen.text) orelse 999) >= server.session.reread_ms) return t.r.fail(name, "Animer without a stream: {s}", .{settleOf(unseen.text)});
    // 2. A stream watches it: the animation keeps the settling busy.
    const shot = sc.callImage(&server, t.a, "screenshot", "{\"display\":0}");
    if (shot.is_error) return t.r.fail(name, "screenshot: {s}", .{shot.text});
    // The counter moves while the swatch animates, with no action.
    const stats0 = backend.cast.?.damageStats(0);
    var moves: usize = 0;
    var last = backend.windowEvents(handle);
    for (0..20) |_| {
        t.sleep(10);
        backend.clearGap();
        const now = backend.windowEvents(handle);
        if (now == null or last == null or now.? != last.?) moves += 1;
        last = now;
    }
    const stats1 = backend.cast.?.damageStats(0);
    // The counter never stays still 50 ms: the settling ends only on the
    // core's tree re-read, two reads `reread_ms` apart that match.
    const busy = invoke(t, &server, nothing);
    const floor = 2 * server.session.reread_ms - 20;
    if (busy.is_error or (settledMs(busy.text) orelse 0) < floor) return t.r.fail(name, "Rien while the swatch animates under a stream: {s}, expected at least {d} ms, the tree re-read's (the counter moved {d} times in 20 looks 10 ms apart; frames {d} then {d}, with damage metadata {d} then {d})", .{ settleOf(busy.text), floor, moves, stats0[1], stats1[1], stats0[0], stats1[0] });
    // 3. Stopped: it settles.
    const stopped = invoke(t, &server, stop);
    if (stopped.is_error or settledMs(stopped.text) == null) return t.r.fail(name, "Arrêter: {s}", .{settleOf(stopped.text)});
    const quiet = invoke(t, &server, nothing);
    if (quiet.is_error or (settledMs(quiet.text) orelse 999) >= server.session.reread_ms) return t.r.fail(name, "Rien once still: {s}", .{settleOf(quiet.text)});

    // 4. A color change: its region, and the window's counter.
    backend.clearGap();
    const frame_rect = backend.windowRect(handle) orelse return t.r.fail(name, "no frame for the swatch", .{});
    // 500 ms with nothing changed first: what Mutter damages on its own.
    _ = backend.changes(0, t.a, null);
    const idle0 = backend.cast.?.damageStats(0);
    var idle: std.ArrayList(display.Rect) = .empty;
    for (0..50) |_| {
        t.sleep(10);
        backend.clearGap();
        switch (backend.changes(0, t.a, null)) {
            .frame => |f| idle.appendSlice(t.a, f.dirty) catch {},
            .failed => {},
        }
    }
    const idle1 = backend.cast.?.damageStats(0);
    const before = backend.windowEvents(handle) orelse 0;
    _ = linux.kill(fx.child.id.?, linux.SIG.USR2);
    var dirty: std.ArrayList(display.Rect) = .empty;
    const deadline = sock.nowNs() + 2 * std.time.ns_per_s;
    while (sock.nowNs() < deadline) {
        backend.clearGap();
        switch (backend.changes(0, t.a, null)) {
            .frame => |f| dirty.appendSlice(t.a, f.dirty) catch {},
            .failed => |m| return t.r.fail(name, "changes: {s}", .{m}),
        }
        if (dirty.items.len > 0) {
            t.sleep(100);
            backend.clearGap();
            switch (backend.changes(0, t.a, null)) {
                .frame => |f| dirty.appendSlice(t.a, f.dirty) catch {},
                .failed => {},
            }
            break;
        }
        t.sleep(5);
    }
    if (dirty.items.len == 0) return t.r.fail(name, "no damage within 2 s of a color change", .{});
    const after = backend.windowEvents(handle) orelse 0;
    const stats = backend.cast.?.damageStats(0);
    // The bounding box of every region the change damaged.
    var touches = false;
    var box = dirty.items[0];
    for (dirty.items) |d| {
        if (d.intersects(frame_rect)) touches = true;
        const x0 = @min(box.x, d.x);
        const y0 = @min(box.y, d.y);
        box = .{ .x = x0, .y = y0, .w = @max(box.right(), d.right()) - x0, .h = @max(box.bottom(), d.bottom()) - y0 };
    }
    const area = @as(i64, box.w) * box.h;
    const whole = @as(i64, backend.displays()[0].rect.w) * backend.displays()[0].rect.h;
    if (!touches) return t.r.fail(name, "the damage {any} misses the swatch {any}", .{ dirty.items, frame_rect });
    if (stats[0] == 0) return t.r.fail(name, "no frame carried Mutter's damage metadata ({d} frames)", .{stats[1]});
    if (area * 2 > whole) return t.r.fail(name, "the damage spans {any}, {d} % of the display: {d} regions {any} (frames {d} to {d}, {d} with metadata); idle 500 ms before: {d} frames, regions {any}", .{ box, @divTrunc(area * 100, whole), dirty.items.len, dirty.items[0..@min(8, dirty.items.len)], stats[1], stats[1], stats[0], idle1[1] - idle0[1], idle.items[0..@min(8, idle.items.len)] });
    if (after == before) return t.r.fail(name, "the swatch's change counter did not move", .{});
    t.r.ok(name, "without a stream Animer {s}; with one Rien during the animation: {s}, Arrêter {s}, Rien {s}; a color change damaged {d} region{s} within {d},{d},{d},{d} ({d} % of the display) touching the swatch, its window's counter moved; {d} of {d} frames with Mutter's damage metadata, {d} whose whole-frame damage was narrowed by tiles", .{
        settleOf(unseen.text), settleOf(busy.text), settleOf(stopped.text), settleOf(quiet.text), dirty.items.len, if (dirty.items.len > 1) "s" else "", box.x, box.y, box.w, box.h, @divTrunc(area * 100, whole), stats[0], stats[1], stats[2],
    });
}

// ---------------------------------------------------------------- the GTK fixture

fn gtkControls(t: *Ctx) void {
    var fx = Proc.start(t.a, t.io, t.map, "image", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse {
        for ([_][]const u8{ "ui-marks", "password-mask-image", "capture-minimized", "capture-scan-refused" }) |n| t.r.fail(n, "cannot start the fixture", .{});
        return;
    };
    defer fx.stop(t.io);
    const gtk = gs.handleOf(t.backend, t.a, t.io, "Fixture neo-compute") orelse {
        for ([_][]const u8{ "ui-marks", "password-mask-image", "capture-minimized", "capture-scan-refused" }) |n| t.r.fail(n, "the fixture's window did not show", .{});
        return;
    };
    _ = t.tool("window_focus", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    t.sleep(300);
    marksControl(t, gtk);
    zoomControl(t, gtk);
    minimizedControl(t, gtk);
    scanControl(t, &fx, gtk);
}

fn p95(ns: []u64) u64 {
    std.mem.sort(u64, ns, {}, std.sort.asc(u64));
    return gs.percentile(ns, 95);
}

fn marksControl(t: *Ctx, gtk: u64) void {
    const name = "ui-marks";
    const plain = switch (sc.windowShot(t.server, t.a, gtk)) {
        .ok => |s| s,
        .err => |e| return t.r.fail(name, "screenshot window: {s}", .{e}),
    };
    const before = t.a.dupe(u8, t.pixels()[0 .. @as(usize, plain.size[0]) * plain.size[1] * 4]) catch return;
    const marked = t.image("ui_tree", argsOf(t.a, "{{\"window\":\"0x{x}\",\"marks\":true}}", .{gtk}));
    if (marked.is_error) return t.r.fail(name, "ui_tree marks: {s}", .{marked.text});
    const msize = sc.sizeOf(marked.text) orelse plain.size;
    if (msize[0] != plain.size[0] or msize[1] != plain.size[1]) return t.r.fail(name, "marks image {d}x{d}, window image {d}x{d}", .{ msize[0], msize[1], plain.size[0], plain.size[1] });
    const after = t.pixels();
    // The tree of the same window gives each element's rectangle, in
    // screenshot coordinates of its display: minus the image's origin.
    const origin = sc.originOf(plain.text) orelse return t.r.fail(name, "no origin: {s}", .{plain.text});
    const tree = t.tool("ui_tree", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    var elements: usize = 0;
    var drawn: usize = 0;
    var lines = std.mem.splitScalar(u8, tree.text, '\n');
    while (lines.next()) |raw| {
        const l = ax.parseLine(raw) orelse continue;
        const x0 = l.rect[0] - origin[0];
        const y0 = l.rect[1] - origin[1];
        if (x0 < 0 or y0 < 0 or x0 + l.rect[2] > plain.size[0] or y0 + l.rect[3] > plain.size[1] or l.rect[2] < 4 or l.rect[3] < 4) continue;
        elements += 1;
        var changed = false;
        var y = @max(0, y0 - 2);
        while (y < @min(@as(i32, @intCast(plain.size[1])), y0 + l.rect[3] + 2) and !changed) : (y += 1) {
            var x = @max(0, x0 - 2);
            while (x < @min(@as(i32, @intCast(plain.size[0])), x0 + l.rect[2] + 2)) : (x += 1) {
                const i = (@as(usize, @intCast(y)) * plain.size[0] + @as(usize, @intCast(x))) * 4;
                if (before[i] != after[i] or before[i + 1] != after[i + 1] or before[i + 2] != after[i + 2]) {
                    changed = true;
                    break;
                }
            }
        }
        if (changed) drawn += 1;
    }
    if (elements == 0 or drawn * 10 < elements * 8) return t.r.fail(name, "{d} of {d} elements marked on the image", .{ drawn, elements });
    // The budget: marks beyond screenshot and ui_tree of the same window.
    var shot_ns: [20]u64 = undefined;
    var tree_ns: [20]u64 = undefined;
    var marks_ns: [20]u64 = undefined;
    for (0..20) |i| {
        var t0 = sock.nowNs();
        _ = t.image("screenshot", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
        shot_ns[i] = sock.nowNs() - t0;
        t0 = sock.nowNs();
        _ = t.tool("ui_tree", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
        tree_ns[i] = sock.nowNs() - t0;
        t0 = sock.nowNs();
        _ = t.image("ui_tree", argsOf(t.a, "{{\"window\":\"0x{x}\",\"marks\":true}}", .{gtk}));
        marks_ns[i] = sock.nowNs() - t0;
    }
    const s95 = p95(&shot_ns);
    const t95 = p95(&tree_ns);
    const m95 = p95(&marks_ns);
    const extra = @as(i64, @intCast(m95)) - @as(i64, @intCast(s95 + t95));
    // The budget holds for the ReleaseFast server (bench.zig): a Debug
    // selftest draws the marks about ten times slower, so its figures are
    // reported, and the budget is measured on a ReleaseFast server in a
    // test session (decision 0014, US-096).
    t.r.ok(name, "{d} of {d} elements marked on the window's image; p95 ui_tree marks {d:.1} ms against screenshot {d:.1} + ui_tree {d:.1}: {d:.1} ms beyond (Debug; budget 8 in ReleaseFast)", .{ drawn, elements, gs.ms(m95), gs.ms(s95), gs.ms(t95), @as(f64, @floatFromInt(extra)) / std.time.ns_per_ms });
}

fn zoomControl(t: *Ctx, gtk: u64) void {
    const name = "password-mask-image";
    const field = ax.idIn(t.server, t.a, gtk, "\\\"Mot de passe\\\"", "edit", "Mot de passe") orelse return t.r.fail(name, "no id for the password field", .{});
    const sv = ax.act(t.server, t.a, field, "set_value", ",\"value\":\"s3cret\"");
    if (sv.is_error) return t.r.fail(name, "set_value s3cret: {s}", .{sv.text});
    const tree = t.tool("ui_tree", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    const line = ax.lineOf(tree.text, "edit", "Mot de passe") orelse return t.r.fail(name, "no password line in ui_tree", .{});
    const shot = switch (sc.windowShot(t.server, t.a, gtk)) {
        .ok => |s| s,
        .err => |e| return t.r.fail(name, "screenshot window: {s}", .{e}),
    };
    const origin = sc.originOf(shot.text) orelse return t.r.fail(name, "no origin", .{});
    // The field in the window image, and a region 12 px around it.
    const fx0 = line.rect[0] - origin[0];
    const fy0 = line.rect[1] - origin[1];
    const fx1 = fx0 + line.rect[2];
    const fy1 = fy0 + line.rect[3];
    const rx0 = @max(0, fx0 - 12);
    const ry0 = @max(0, fy0 - 12);
    const rx1 = @min(@as(i32, @intCast(shot.size[0])), fx1 + 12);
    const ry1 = @min(@as(i32, @intCast(shot.size[1])), fy1 + 12);
    const zoom = t.image("zoom", argsOf(t.a, "{{\"window\":\"0x{x}\",\"region\":[{d},{d},{d},{d}]}}", .{ gtk, rx0, ry0, rx1, ry1 }));
    if (zoom.is_error) return t.r.fail(name, "zoom: {s}", .{zoom.text});
    const zsize = sc.sizeOf(zoom.text) orelse return t.r.fail(name, "no size: {s}", .{zoom.text});
    const kx = @as(f64, @floatFromInt(zsize[0])) / @as(f64, @floatFromInt(rx1 - rx0));
    const ky = @as(f64, @floatFromInt(zsize[1])) / @as(f64, @floatFromInt(ry1 - ry0));
    // The field in the zoom, 2 zoom pixels inside its edges.
    const zx0: usize = @intFromFloat(@as(f64, @floatFromInt(fx0 - rx0)) * kx + 2);
    const zy0: usize = @intFromFloat(@as(f64, @floatFromInt(fy0 - ry0)) * ky + 2);
    const zx1: usize = @intFromFloat(@as(f64, @floatFromInt(fx1 - rx0)) * kx - 2);
    const zy1: usize = @intFromFloat(@as(f64, @floatFromInt(fy1 - ry0)) * ky - 2);
    const img = t.pixels();
    var lit: usize = 0;
    for (zy0..zy1) |y| for (zx0..zx1) |x| {
        const i = (y * zsize[0] + x) * 4;
        if (img[i] | img[i + 1] | img[i + 2] != 0) lit += 1;
    };
    var around: usize = 0;
    for (0..zsize[0]) |x| {
        const i = x * 4;
        if (img[i] | img[i + 1] | img[i + 2] != 0) around += 1;
    }
    if (lit > 0) return t.r.fail(name, "{d} pixels of the password field are not black in the zoom", .{lit});
    if (around == 0) return t.r.fail(name, "the zoom's margin is black too: the mask is not the field's", .{});
    t.r.ok(name, "zoom {d}x{d} on the field holding s3cret and 12 px around it: the field black, {d} of its top row's {d} pixels lit beside it", .{ zsize[0], zsize[1], around, zsize[0] });
}

fn minimizedControl(t: *Ctx, gtk: u64) void {
    const name = "capture-minimized";
    const min = t.tool("window_set", argsOf(t.a, "{{\"window\":\"0x{x}\",\"state\":\"minimized\"}}", .{gtk}));
    if (min.is_error) return t.r.fail(name, "window_set minimized: {s}", .{min.text});
    defer _ = t.tool("window_set", argsOf(t.a, "{{\"window\":\"0x{x}\",\"state\":\"normal\"}}", .{gtk}));
    t.sleep(300);
    const got = t.image("screenshot", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    const want = core.screen.window_minimized;
    if (!got.is_error or !std.mem.startsWith(u8, got.text, want)) return t.r.fail(name, "screenshot of the minimized window answered {s}", .{got.text});
    t.r.ok(name, "\"{s}\", no image", .{got.text});
}

fn scanControl(t: *Ctx, fx: *Proc, gtk: u64) void {
    const name = "capture-scan-refused";
    t.sleep(300);
    _ = linux.kill(fx.child.id.?, linux.SIG.STOP);
    const got = t.image("screenshot", argsOf(t.a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    _ = linux.kill(fx.child.id.?, linux.SIG.CONT);
    if (!got.is_error or std.mem.indexOf(u8, got.text, "champs mot de passe") == null) return t.r.fail(name, "screenshot of a window whose client is stopped answered {s}", .{if (got.is_error) got.text else "an image"});
    t.r.ok(name, "client stopped: \"{s}\"", .{got.text});
}

// ---------------------------------------------------------------- indicator and label

fn sharingIndicator(t: *Ctx) ?[2]u32 {
    const v = t.peer.c.callTyped(t.a, t.peer.dest, shell.object_path, test1.SharingIndicator, .{}, struct { bool, u32 }, 1000) catch return null;
    return .{ @intFromBool(v[0]), v[1] };
}

fn indicatorControl(t: *Ctx, gpa: Allocator) void {
    const name = "capture-indicator";
    // The other servers' streams are closed first: only this one counts.
    // Streams the earlier controls closed leave the Shell's list a moment
    // later: the count must hold 500 ms first.
    var base = sharingIndicator(t) orelse return t.r.fail(name, "SharingIndicator: {s}", .{t.peer.c.errorText()});
    {
        var since = sock.nowNs();
        const until = since + 5 * std.time.ns_per_s;
        while (sock.nowNs() < until and sock.nowNs() - since < 500 * std.time.ns_per_ms) {
            t.sleep(50);
            const now = sharingIndicator(t) orelse base;
            if (now[1] != base[1]) since = sock.nowNs();
            base = now;
        }
    }
    var shown: [2]u32 = undefined;
    {
        var backend: Linux = .initSession(gpa, t.io, t.map);
        defer backend.deinit();
        var server: Server = .init(gpa, t.io, &backend, .{});
        defer server.deinit();
        const shot = sc.callImage(&server, t.a, "screenshot", "{\"display\":0}");
        if (shot.is_error) return t.r.fail(name, "screenshot: {s}", .{shot.text});
        shown = sharingIndicator(t) orelse return t.r.fail(name, "SharingIndicator: {s}", .{t.peer.c.errorText()});
        if (shown[0] == 0 or shown[1] <= base[1]) return t.r.fail(name, "the indicator does not show this server's stream (visible {d}, {d} handles, {d} before)", .{ shown[0], shown[1], base[1] });
    }
    // Its streams closed with it.
    const deadline = sock.nowNs() + 5 * std.time.ns_per_s;
    var after = sharingIndicator(t) orelse .{ 1, 99 };
    while (after[1] > base[1] and sock.nowNs() < deadline) {
        t.sleep(50);
        after = sharingIndicator(t) orelse after;
    }
    if (after[1] > base[1]) return t.r.fail(name, "{d} handles 5 s after the server closed its streams ({d} before it)", .{ after[1], base[1] });
    t.r.ok(name, "the sharing indicator showed while this server's stream was open ({d} handles, {d} before), its handle gone once the server closed it ({d} left: the other servers' of this selftest)", .{ shown[1], base[1], after[1] });
}

/// Mutter 51's monitor stream copies the whole stage view (scanout copy,
/// blit, or a stage paint whose only exclusion is the cursor): the label
/// of US-094, an actor of `uiGroup`, is in it. It stays out of the
/// windows' work area: over the top bar, it hides no window's content.
fn labelControl(t: *Ctx) void {
    const name = "capture-label";
    const work = t.backend.displayInfo(0).work;
    var lines: [2][]const u8 = undefined;
    for ([_][]const u8{ "acting", "paused" }, 0..) |state, si| {
        const text = if (si == 0) "neo-compute is acting: Esc pauses" else "neo-compute is paused: press the re-arm shortcut";
        _ = t.peer.c.callTyped(t.a, t.peer.dest, shell.object_path, shell1.SetIndicator, .{ @as([]const u8, state), @as([]const u8, text) }, struct {}, 1000) catch return t.r.fail(name, "SetIndicator: {s}", .{t.peer.c.errorText()});
        defer _ = t.peer.c.callTyped(t.a, t.peer.dest, shell.object_path, shell1.SetIndicator, .{ @as([]const u8, "hidden"), @as([]const u8, "") }, struct {}, 1000) catch {};
        t.sleep(300);
        const v = t.peer.c.callTyped(t.a, t.peer.dest, shell.object_path, test1.Indicator, .{}, struct { []const u8, []const u8, bool, bool, bool, shell.Box }, 1000) catch return t.r.fail(name, "Indicator: {s}", .{t.peer.c.errorText()});
        if (!v[2]) return t.r.fail(name, "the {s} label does not show ({s})", .{ state, v[0] });
        const rect = t.backend.gnome.?.physical(v[5]);
        const with = frameRegion(t, rect) orelse return t.r.fail(name, "no frame with the {s} label", .{state});
        _ = t.peer.c.callTyped(t.a, t.peer.dest, shell.object_path, shell1.SetIndicator, .{ @as([]const u8, "hidden"), @as([]const u8, "") }, struct {}, 1000) catch {};
        t.sleep(300);
        const without = frameRegion(t, rect) orelse return t.r.fail(name, "no frame without the {s} label", .{state});
        var apart: usize = 0;
        for (with, without) |p, q| {
            if (@abs(@as(i16, p) - q) > 24) apart += 1;
        }
        const share = @as(f64, @floatFromInt(apart)) * 100 / @as(f64, @floatFromInt(@max(1, with.len)));
        if (share < 5) return t.r.fail(name, "the {s} label at {d},{d},{d},{d} changes {d:.1} % of its rectangle in the stream: the measure of decision 0014 no longer holds", .{ state, rect.x, rect.y, rect.w, rect.h, share });
        if (rect.bottom() > work.y) return t.r.fail(name, "the {s} label at {d},{d},{d},{d} reaches into the work area (top {d}): it hides window content in the images", .{ state, rect.x, rect.y, rect.w, rect.h, work.y });
        lines[si] = argsOf(t.a, "{s} at {d},{d},{d},{d}, {d:.1} % of its channels changed", .{ state, rect.x, rect.y, rect.w, rect.h, share });
    }
    t.r.ok(name, "the label is in the monitor stream (Mutter excludes no Shell actor), above the work area that starts at y {d}: {s}; {s}", .{ work.y, lines[0], lines[1] });
}

/// The BGR bytes of `rect` (physical) in a fresh frame of display 0.
fn frameRegion(t: *Ctx, rect: display.Rect) ?[]const u8 {
    const shot = t.image("screenshot", "{\"display\":0}");
    if (shot.is_error) return null;
    t.backend.clearGap();
    const f = switch (t.backend.capture(0, t.a)) {
        .frame => |f| f,
        .failed => return null,
    };
    const origin = t.backend.displays()[0].rect;
    var out: std.ArrayList(u8) = .empty;
    var y: i32 = @max(0, rect.y - origin.y);
    while (y < @min(@as(i32, @intCast(f.height)), rect.y - origin.y + rect.h)) : (y += 1) {
        var x: i32 = @max(0, rect.x - origin.x);
        while (x < @min(@as(i32, @intCast(f.width)), rect.x - origin.x + rect.w)) : (x += 1) {
            const i = @as(usize, @intCast(y)) * f.stride + @as(usize, @intCast(x)) * 4;
            out.appendSlice(t.a, f.pixels[i..][0..3]) catch return null;
        }
    }
    return out.items;
}
