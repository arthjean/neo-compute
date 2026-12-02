//! The US-097 controls of `neo-compute selftest` under GNOME: the capture
//! of ScreenCast read through libpipewire, through the dispatcher.
//!
//! - `screencast`: 20 `screenshot` of display 0 over one ScreenCast session
//!   (the stream stays open), the first one's opening time, and the p50
//!   and p95 of the backend's capture and of the whole tool.
//! - `screencast-window`: `screenshot` with `window` of the swatch fixture
//!   fully covered by the full-screen decoy shows the swatch, not the
//!   decoy, and a color change made under the cover (ScreenCast makes the
//!   client draw again, audit 4.1).
//! - `screencast-password`: in `screenshot` with `window` of the GTK
//!   fixture, every pixel of its password field is black once s3cret is
//!   in it (FR-09).
//! - `clipboard` (US-098, A40): a text copied in the clip fixture is
//!   signalled as an owner change and read through SelectionRead; a text
//!   `set` is pasted by the fixture; a copy with x-kde-passwordManagerHint
//!   answers the secret refusal without its text; 9,000 digits are cut
//!   (FR-16); a stopped owner answers within its 200 ms.
//! - `screencast-stopped` (D11): GNOME's sharing indicator shows while a
//!   stream is open; stopping the sharing as its click does pauses the
//!   server, an action and a capture both answer the stop, and after the
//!   re-arm a capture opens a new session.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const display = core.display;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("shell.zig");
const screencast = @import("screencast.zig");
const selftest = @import("../selftest.zig");
const gs = @import("selftest_gnome.zig");
const ax = @import("../atspi/selftest_atspi.zig");
const Linux = @import("../../linux.zig").Linux;
const Report = selftest.Report;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Server = gs.Server;
const call = gs.call;
const test1 = dbus.ifaces.org_neocompute_Shell1_Test;

const names = [_][]const u8{ "screencast", "screencast-window", "screencast-password", "clipboard", "screencast-stopped" };
const gnome_clipboard = @import("clipboard.zig");
const image = @import("selftest_image.zig");

/// The swatch's colors (gtk_fixture.py SWATCHES), as BGR.
const swatches = [_][3]u8{ .{ 26, 26, 230 }, .{ 26, 204, 26 }, .{ 230, 51, 26 } };

pub fn argsOf(a: Allocator, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(a, f, args) catch "{}";
}

pub const Proc = struct {
    child: std.process.Child,
    log: selftest.FixtureLog,
    running: bool = true,

    pub fn start(a: Allocator, io: std.Io, map: *const Environ.Map, name: []const u8, argv: []const []const u8) ?Proc {
        return startOn(a, io, map, name, argv, true);
    }

    /// `start` with the process's standard error discarded: Chrome writes
    /// hundreds of GLib assertions there (the bench's `chrome`, US-115).
    pub fn startQuiet(a: Allocator, io: std.Io, map: *const Environ.Map, name: []const u8, argv: []const []const u8) ?Proc {
        return startOn(a, io, map, name, argv, false);
    }

    fn startOn(a: Allocator, io: std.Io, map: *const Environ.Map, name: []const u8, argv: []const []const u8, stderr: bool) ?Proc {
        var e = map.clone(a) catch return null;
        const path = std.fmt.allocPrint(a, "{s}/nc-selftest-capture-{s}.log", .{ map.get("XDG_RUNTIME_DIR").?, name }) catch return null;
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        e.put("NC_FIXTURE_LOG", path) catch return null;
        const child = std.process.spawn(io, .{ .argv = argv, .environ_map = &e, .stdin = .ignore, .stdout = .ignore, .stderr = if (stderr) .inherit else .ignore }) catch return null;
        return .{ .child = child, .log = .{ .path = path } };
    }

    pub fn stop(p: *Proc, io: std.Io) void {
        if (!p.running) return;
        p.running = false;
        p.child.kill(io);
    }
};

/// Before the extension is installed (reduced mode, PRD edge case 3):
/// `screenshot` goes through ScreenCast and the capability table says so
/// (`screencast-reduced`); with libpipewire absent, the capability is
/// absent and `screenshot` answers the PRD's message (`screencast-missing`).
pub fn reducedControls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const name = "screencast-reduced";
        var backend: Linux = .initSession(gpa, io, map);
        defer backend.deinit();
        var server: Server = .init(gpa, io, &backend, .{});
        defer server.deinit();
        var table: std.Io.Writer.Allocating = .init(a);
        backend.caps.write(&table.writer) catch {};
        if (backend.caps.has(.window_list)) {
            r.skip(name, "the extension is already installed", .{});
        } else if (backend.pipewire == null) {
            r.skip(name, "{s}", .{screencast.missing_text});
        } else {
            const got = callImage(&server, a, "screenshot", "{\"display\":0}");
            if (got.is_error) {
                r.fail(name, "screenshot without the extension: {s}", .{got.text});
            } else if (!backend.caps.has(.screen_capture) or std.mem.indexOf(u8, table.written(), "Mutter ScreenCast, libpipewire") == null) {
                r.fail(name, "the capability table does not name ScreenCast: {s}", .{table.written()});
            } else {
                const line = std.mem.sliceTo(table.written()[(std.mem.indexOf(u8, table.written(), "screen_capture") orelse 0)..], '\n');
                r.ok(name, "no extension (window_list absent): screenshot {s} through ScreenCast; table: {s}", .{ got.text, line });
            }
        }
    }
    {
        const name = "screencast-missing";
        var backend: Linux = .initWith(gpa, io, .{ .session = map, .pipewire_library = "libpipewire-0.3.so.absent" });
        defer backend.deinit();
        var server: Server = .init(gpa, io, &backend, .{});
        defer server.deinit();
        var table: std.Io.Writer.Allocating = .init(a);
        backend.caps.write(&table.writer) catch {};
        const got = callImage(&server, a, "screenshot", "{\"display\":0}");
        if (backend.caps.has(.screen_capture)) return r.fail(name, "screen_capture present without libpipewire: {s}", .{table.written()});
        if (!got.is_error or std.mem.indexOf(u8, got.text, screencast.missing_text) == null) return r.fail(name, "screenshot without libpipewire answered {s}", .{got.text});
        r.ok(name, "libpipewire not loaded: screen_capture absent, screenshot answered \"{s}\"", .{got.text});
    }
}

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    if (backend.pipewire == null) {
        for (names ++ image.names) |n| r.skip(n, "{s}", .{screencast.missing_text});
        return;
    }
    var server: Server = .init(gpa, io, &backend, .{});
    defer server.deinit();
    var bus = dbus.Connection.session(gpa, map, 1000) catch |e| return r.fail("screencast", "session bus: {t}", .{e});
    defer bus.deinit();
    var owner_buf: [64]u8 = undefined;
    var owner_len: usize = 0;
    if (shell.probe(a, &bus, &owner_buf, &owner_len) != .ready) return r.fail("screencast", "the extension is not ready", .{});
    const peer: shell.Peer = .{ .c = &bus, .dest = owner_buf[0..owner_len] };

    screenControl(r, a, &backend, &server);
    windowControl(r, a, io, map, &backend, &server);
    passwordControl(r, a, io, map, &backend, &server);
    // US-096: the images of ScreenCast.
    image.controls(r, gpa, io, map, &backend, &server, peer);
    clipboardControl(r, a, io, map, &backend, &server);
    stoppedControl(r, a, io, &backend, &server, peer);
}

fn screenControl(r: *Report, a: Allocator, backend: *Linux, server: *Server) void {
    const name = "screencast";
    var tool: [20]u64 = undefined;
    for (&tool) |*t| {
        const t0 = sock.nowNs();
        const got = callImage(server, a, "screenshot", "{\"display\":0}");
        t.* = sock.nowNs() - t0;
        if (got.is_error) return r.fail(name, "screenshot: {s}", .{got.text});
    }
    const sc = backend.cast orelse return r.fail(name, "no ScreenCast reader after screenshot", .{});
    if (sc.opened != 1) return r.fail(name, "{d} ScreenCast sessions for 20 screenshots, 1 expected", .{sc.opened});
    // The backend's capture alone, the stream open.
    var cap: [20]u64 = undefined;
    for (&cap) |*t| {
        backend.clearGap();
        const t0 = sock.nowNs();
        const got = backend.capture(0, a);
        t.* = sock.nowNs() - t0;
        if (got == .failed) return r.fail(name, "capture: {s}", .{got.failed});
    }
    const first = tool[0];
    std.mem.sort(u64, tool[1..], {}, std.sort.asc(u64));
    std.mem.sort(u64, &cap, {}, std.sort.asc(u64));
    const dl = backend.displays();
    r.ok(name, "20 screenshots of {d}x{d} over 1 ScreenCast session, opened to its first frame in {d:.1} ms (first screenshot {d:.1} ms); then screenshot p50 {d:.1} ms p95 {d:.1} ms, capture p50 {d:.3} ms p95 {d:.3} ms (Debug)", .{
        dl[0].rect.w,                        dl[0].rect.h,                        gs.ms(sc.open_ns),              gs.ms(first),
        gs.ms(gs.percentile(tool[1..], 50)), gs.ms(gs.percentile(tool[1..], 95)), gs.ms(gs.percentile(&cap, 50)), gs.ms(gs.percentile(&cap, 95)),
    });
}

/// The BGR of the reduced image's pixel at (x, y), the image the last
/// tool encoded (before JPEG).
pub fn pixel(server: *Server, w: u32, x: u32, y: u32) [3]u8 {
    const out = server.session.reducer.out;
    const i = (@as(usize, y) * w + x) * 4;
    if (i + 3 > out.len) return .{ 0, 0, 0 };
    return out[i..][0..3].*;
}

pub fn near(px: [3]u8, want: [3]u8) bool {
    for (px, want) |p, q| if (@abs(@as(i16, p) - @as(i16, q)) > 16) return false;
    return true;
}

/// `size=WxH` of a screenshot's text.
pub fn sizeOf(text: []const u8) ?[2]u32 {
    const at = std.mem.indexOf(u8, text, "size=") orelse return null;
    const rest = text[at + 5 ..];
    const x = std.mem.indexOfScalar(u8, rest, 'x') orelse return null;
    var end: usize = x + 1;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    return .{ std.fmt.parseInt(u32, rest[0..x], 10) catch return null, std.fmt.parseInt(u32, rest[x + 1 .. end], 10) catch return null };
}

/// `origin=X,Y` of a window screenshot's text.
pub fn originOf(text: []const u8) ?[2]i32 {
    const at = std.mem.indexOf(u8, text, "origin=") orelse return null;
    var it = std.mem.tokenizeAny(u8, text[at + 7 ..], ", ");
    return .{ std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null, std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null };
}

/// One tools/call whose answer is an image then a text: that text, or
/// the error's.
pub fn callImage(server: *Server, a: Allocator, tool: []const u8, args: []const u8) gs.Answer {
    var out: std.Io.Writer.Allocating = .init(a);
    const line = std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ tool, args }) catch return .{ .text = "oom", .is_error = true };
    server.handleMessage(line, &out.writer) catch return .{ .text = "dispatch failed", .is_error = true };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{}) catch return .{ .text = out.written(), .is_error = true };
    const result = parsed.object.get("result") orelse return .{ .text = out.written(), .is_error = true };
    const is_error = if (result.object.get("isError")) |v| v.bool else false;
    var text: []const u8 = "";
    for (result.object.get("content").?.array.items) |item| if (item.object.get("text")) |t| {
        text = t.string;
    };
    return .{ .text = text, .is_error = is_error };
}

pub const WindowShot = union(enum) { ok: struct { size: [2]u32, text: []const u8 }, err: []const u8 };

pub fn windowShot(server: *Server, a: Allocator, handle: u64) WindowShot {
    const got = callImage(server, a, "screenshot", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{handle}));
    if (got.is_error) return .{ .err = got.text };
    return .{ .ok = .{ .size = sizeOf(got.text) orelse return .{ .err = got.text }, .text = got.text } };
}

pub fn isDrawn(index: usize, o: std.json.ObjectMap) bool {
    if (!selftest.isEvent(o, "drawn")) return false;
    return selftest.num(o.get("swatch")) == @as(f64, @floatFromInt(index));
}

fn windowControl(r: *Report, a: Allocator, io: std.Io, map: *const Environ.Map, backend: *Linux, server: *Server) void {
    const name = "screencast-window";
    var swatch = Proc.start(a, io, map, "swatch", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "swatch", "--size", "800x600" }) orelse return r.fail(name, "cannot start the swatch fixture", .{});
    defer swatch.stop(io);
    const handle = gs.handleOf(backend, a, io, "Nuancier neo-compute") orelse return r.fail(name, "the swatch's window did not show", .{});
    _ = swatch.log.wait(a, io, 10_000, @as(usize, 0), isDrawn) orelse return r.fail(name, "the swatch never drew", .{});
    // Its first window shot, in view: the stream is open before the cover.
    switch (windowShot(server, a, handle)) {
        .ok => {},
        .err => |e| return r.fail(name, "screenshot window in view: {s}", .{e}),
    }
    var decoy = Proc.start(a, io, map, "decoy", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen", "--app-id", "org.neocompute.Decoy" }) orelse return r.fail(name, "cannot start the decoy", .{});
    defer decoy.stop(io);
    _ = gs.handleOf(backend, a, io, "Leurre neo-compute") orelse return r.fail(name, "the decoy's window did not show", .{});
    // Covered once the screen shows the decoy at the swatch's centre.
    backend.clearGap();
    const rect = backend.windowRect(handle) orelse return r.fail(name, "no frame for the swatch", .{});
    const dl = backend.displays();
    const m = display.Mapping.of(0, dl[0].rect, server.session.long_side);
    const c = m.toScreenshot(rect.x + @divTrunc(rect.w, 2), rect.y + @divTrunc(rect.h, 2));
    var screen_px: [3]u8 = undefined;
    const deadline = sock.nowNs() + 10 * std.time.ns_per_s;
    while (true) {
        const got = callImage(server, a, "screenshot", "{\"display\":0}");
        if (got.is_error) return r.fail(name, "screenshot: {s}", .{got.text});
        screen_px = pixel(server, m.width, @intCast(c[0]), @intCast(c[1]));
        if (!near(screen_px, swatches[0])) break;
        if (sock.nowNs() > deadline) return r.fail(name, "the decoy never covered the swatch on screen: {any}", .{screen_px});
        io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    const first = switch (windowShot(server, a, handle)) {
        .ok => |s| s,
        .err => |e| return r.fail(name, "screenshot window: {s}", .{e}),
    };
    const covered = pixel(server, first.size[0], first.size[0] / 2, first.size[1] / 2);
    if (!near(covered, swatches[0])) {
        const w = for (backend.gnome.?.windows(a) orelse &.{}) |win| {
            if (win.title.len > 0 and std.mem.eql(u8, win.title, "Nuancier neo-compute")) break win;
        } else return r.fail(name, "the covered swatch's image shows {any}; no window", .{covered});
        const raw = switch (backend.cast.?.window(w.id)) {
            .ok => |f| f,
            else => return r.fail(name, "the covered swatch's image shows {any}; no raw frame", .{covered}),
        };
        const at = struct {
            fn px(f: screencast.Frame, x: i64, y: i64) [3]u8 {
                if (x < 0 or y < 0 or x >= f.width or y >= f.height) return .{ 1, 1, 1 };
                return f.pixels[@as(usize, @intCast(y)) * f.stride + @as(usize, @intCast(x)) * 4 ..][0..3].*;
            }
        }.px;
        return r.fail(name, "the covered swatch's image shows {any}, not its red; the screen there shows {any}; raw stream {d}x{d}, buffer {any}, frame {any}; raw centre {any}, raw at the frame's centre {any}", .{
            covered, screen_px, raw.width, raw.height, w.buffer, w.frame, at(raw, raw.width / 2, raw.height / 2), at(raw, w.frame.x - w.buffer.x + @divTrunc(w.frame.w, 2), w.frame.y - w.buffer.y + @divTrunc(w.frame.h, 2)),
        });
    }
    // A change under the cover: the stream makes the client draw it.
    _ = linux.kill(swatch.child.id.?, linux.SIG.USR2);
    const t0 = sock.nowNs();
    var after: [3]u8 = undefined;
    while (true) {
        io.sleep(.fromMilliseconds(20), .awake) catch {};
        switch (windowShot(server, a, handle)) {
            .ok => |s| after = pixel(server, s.size[0], s.size[0] / 2, s.size[1] / 2),
            .err => |e| return r.fail(name, "screenshot window after the change: {s}", .{e}),
        }
        if (near(after, swatches[1])) break;
        if (sock.nowNs() - t0 > 2 * std.time.ns_per_s) return r.fail(name, "a change under the cover never reached the window's image within 2 s: {any}", .{after});
    }
    const drew = swatch.log.wait(a, io, 100, @as(usize, 1), isDrawn) != null;
    r.ok(name, "swatch {d}x{d} covered by the decoy: its image shows its red {any} where the screen shows {any}; green drawn under the cover {s} and in the image {d:.0} ms after the change; {s}", .{
        rect.w, rect.h, covered, screen_px, if (drew) "by the client" else "(not logged)", gs.ms(sock.nowNs() - t0), first.text,
    });
}

fn passwordControl(r: *Report, a: Allocator, io: std.Io, map: *const Environ.Map, backend: *Linux, server: *Server) void {
    const name = "screencast-password";
    var fx = Proc.start(a, io, map, "main", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail(name, "cannot start the fixture", .{});
    defer fx.stop(io);
    const gtk = gs.handleOf(backend, a, io, "Fixture neo-compute") orelse return r.fail(name, "the fixture's window did not show", .{});
    // In front of the decoy of the previous control, if any.
    _ = call(server, a, "window_focus", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    const field = ax.idIn(server, a, gtk, "\\\"Mot de passe\\\"", "edit", "Mot de passe") orelse return r.fail(name, "no id for the password field", .{});
    const sv = ax.act(server, a, field, "set_value", ",\"value\":\"s3cret\"");
    if (sv.is_error) return r.fail(name, "set_value s3cret: {s}", .{sv.text});
    const tree = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    const line = ax.lineOf(tree.text, "edit", "Mot de passe") orelse return r.fail(name, "no password line in ui_tree", .{});
    const shot = switch (windowShot(server, a, gtk)) {
        .ok => |s| s,
        .err => |e| return r.fail(name, "screenshot window: {s}", .{e}),
    };
    const origin = originOf(shot.text) orelse return r.fail(name, "no origin in {s}", .{shot.text});
    // The field in the image's pixels, one pixel inside its edges.
    const x0 = line.rect[0] - origin[0] + 1;
    const y0 = line.rect[1] - origin[1] + 1;
    const x1 = line.rect[0] + line.rect[2] - origin[0] - 1;
    const y1 = line.rect[1] + line.rect[3] - origin[1] - 1;
    if (x0 < 0 or y0 < 0 or x1 > shot.size[0] or y1 > shot.size[1] or x1 <= x0 or y1 <= y0) return r.fail(name, "the field @{any} lies outside the image {d}x{d} (origin {any})", .{ line.rect, shot.size[0], shot.size[1], origin });
    var lit: usize = 0;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const p = pixel(server, shot.size[0], @intCast(x), @intCast(y));
            if (p[0] != 0 or p[1] != 0 or p[2] != 0) lit += 1;
        }
    }
    if (lit > 0) return r.fail(name, "{d} pixels of the password field @{any} are not black", .{ lit, line.rect });
    // And the field's surroundings are not: the mask is the field's.
    const outside = pixel(server, shot.size[0], @intCast(@max(0, x0 - 12)), @intCast(@max(0, y0 - 12)));
    r.ok(name, "the password field @{d},{d},{d},{d} holding s3cret is black in the window's image ({d}x{d}), {any} beside it", .{ line.rect[0], line.rect[1], line.rect[2], line.rect[3], shot.size[0], shot.size[1], outside });
}

fn isCopied(_: void, o: std.json.ObjectMap) bool {
    return selftest.isEvent(o, "copied");
}

fn isPasted(_: void, o: std.json.ObjectMap) bool {
    return selftest.isEvent(o, "pasted");
}

/// Waits for Mutter's next owner change after `seen`; its time after the
/// fixture's copy at `copied_ns`, or null.
fn ownerChange(cb: *gnome_clipboard.Clipboard, io: std.Io, seen: u32, copied_ns: u64) ?u64 {
    const deadline = sock.nowNs() + 2 * std.time.ns_per_s;
    while (cb.owner_changes.load(.acquire) <= seen) {
        if (sock.nowNs() > deadline) return null;
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    const at = cb.owner_ns.load(.acquire);
    return if (at > copied_ns) at - copied_ns else 0;
}

fn clipboardControl(r: *Report, a: Allocator, io: std.Io, map: *const Environ.Map, backend: *Linux, server: *Server) void {
    const name = "clipboard";
    var fx = Proc.start(a, io, map, "clip", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "clip" }) orelse return r.fail(name, "cannot start the clip fixture", .{});
    defer fx.stop(io);
    const handle = gs.handleOf(backend, a, io, "Presse-papiers neo-compute") orelse return r.fail(name, "the clip fixture's window did not show", .{});
    // Wayland hands the selection to the focused client only.
    const focus = call(server, a, "window_focus", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{handle}));
    if (focus.is_error) return r.fail(name, "window_focus: {s}", .{focus.text});
    // The first read opens the session and its first owner change.
    _ = call(server, a, "clipboard", "{\"mode\":\"get\"}");
    const cb = backend.clip orelse return r.fail(name, "no clipboard session after get", .{});
    const pid = fx.child.id.?;

    // 1. A copy in the fixture: the owner change, then SelectionRead.
    var seen = cb.owner_changes.load(.acquire);
    _ = linux.kill(pid, linux.SIG.USR1);
    const copied = fx.log.wait(a, io, 2000, {}, isCopied) orelse return r.fail(name, "the fixture logged no copy", .{});
    const copied_ns: u64 = @intFromFloat(selftest.num(copied.get("mono_ns")));
    const change = ownerChange(cb, io, seen, copied_ns) orelse return r.fail(name, "no SelectionOwnerChanged within 2 s of the fixture's copy (A40)", .{});
    seen = cb.owner_changes.load(.acquire);
    const t0 = sock.nowNs();
    const got = call(server, a, "clipboard", "{\"mode\":\"get\"}");
    const read_ns = sock.nowNs() - t0;
    if (got.is_error or !std.mem.eql(u8, got.text, "nc-clip-1 é")) return r.fail(name, "get after the fixture's copy answered {s}", .{got.text});

    // 2. A text set by the server, pasted by the fixture.
    const text = "nc-set é 😀";
    const set = call(server, a, "clipboard", "{\"mode\":\"set\",\"text\":\"" ++ text ++ "\"}");
    if (set.is_error) return r.fail(name, "set: {s}", .{set.text});
    _ = linux.kill(pid, linux.SIG.HUP);
    const pasted = fx.log.wait(a, io, 2000, {}, isPasted) orelse return r.fail(name, "the fixture logged no paste", .{});
    const ptext = if (pasted.get("text")) |v| (if (v == .string) v.string else "") else "";
    if (!std.mem.eql(u8, ptext, text)) return r.fail(name, "the fixture pasted \"{s}\" (error {s}), not \"{s}\"", .{ ptext, if (pasted.get("error")) |e| e.string else "none", text });
    const transfers = cb.transfers.load(.acquire);

    // 3. A copy marked secret: refused, its text absent.
    seen = cb.owner_changes.load(.acquire);
    _ = linux.kill(pid, linux.SIG.USR2);
    _ = fx.log.wait(a, io, 2000, {}, isCopied) orelse return r.fail(name, "the fixture logged no secret copy", .{});
    _ = ownerChange(cb, io, seen, 0) orelse return r.fail(name, "no owner change for the secret copy", .{});
    const secret = call(server, a, "clipboard", "{\"mode\":\"get\"}");
    if (!secret.is_error or std.mem.indexOf(u8, secret.text, "marqué secret") == null or std.mem.indexOf(u8, secret.text, "nc-secret") != null) return r.fail(name, "get of a secret copy answered {s}", .{secret.text});

    // 4. 9,000 digits: cut (FR-16).
    seen = cb.owner_changes.load(.acquire);
    _ = linux.kill(pid, linux.SIG.WINCH);
    _ = fx.log.wait(a, io, 2000, {}, isCopied) orelse return r.fail(name, "the fixture logged no long copy", .{});
    _ = ownerChange(cb, io, seen, 0) orelse return r.fail(name, "no owner change for the long copy", .{});
    const long = call(server, a, "clipboard", "{\"mode\":\"get\"}");
    if (long.is_error or std.mem.indexOf(u8, long.text, "caractères omis") == null or long.text.len > core.tools.max_text_output + 64) return r.fail(name, "get of 9,000 digits answered {d} bytes: {s}", .{ long.text.len, long.text[@min(long.text.len, 8000)..] });
    const omitted = std.mem.trim(u8, long.text[(std.mem.lastIndexOfScalar(u8, long.text, '\n') orelse 0)..], "\n");

    // 5. A stopped owner: answered within its 200 ms.
    seen = cb.owner_changes.load(.acquire);
    _ = linux.kill(pid, linux.SIG.USR1);
    _ = fx.log.wait(a, io, 2000, {}, isCopied) orelse return r.fail(name, "the fixture logged no second copy", .{});
    _ = ownerChange(cb, io, seen, 0) orelse return r.fail(name, "no owner change for the second copy", .{});
    _ = linux.kill(pid, linux.SIG.STOP);
    const s0 = sock.nowNs();
    const stuck = call(server, a, "clipboard", "{\"mode\":\"get\"}");
    const stuck_ns = sock.nowNs() - s0;
    _ = linux.kill(pid, linux.SIG.CONT);
    if (!stuck.is_error or !std.mem.eql(u8, stuck.text, gnome_clipboard.unresponsive_text)) return r.fail(name, "get with the owner stopped answered {s}", .{stuck.text});
    if (stuck_ns > 300 * std.time.ns_per_ms) return r.fail(name, "get with the owner stopped took {d:.1} ms (budget 200 ms and the call)", .{gs.ms(stuck_ns)});
    // Once the owner answers again, a read works again.
    var again: gs.Answer = undefined;
    const back = sock.nowNs() + 3 * std.time.ns_per_s;
    while (true) {
        io.sleep(.fromMilliseconds(100), .awake) catch {};
        again = call(server, a, "clipboard", "{\"mode\":\"get\"}");
        if (!again.is_error or sock.nowNs() > back) break;
    }
    if (again.is_error or !std.mem.eql(u8, again.text, "nc-clip-2 é")) return r.fail(name, "get once the owner went on answered {s}", .{again.text});
    r.ok(name, "A40 holds: the fixture's copy signalled as an owner change {d:.1} ms later, read through SelectionRead in {d:.1} ms; set pasted by the fixture ({d} transfer{s} served); the secret copy refused (\"{s}\"); 9,000 digits cut with \"{s}\"; a stopped owner answered in {d:.1} ms (\"{s}\"), then read again", .{
        gs.ms(change), gs.ms(read_ns), transfers, if (transfers > 1) "s" else "", secret.text, omitted, gs.ms(stuck_ns), stuck.text,
    });
}

fn stoppedControl(r: *Report, a: Allocator, io: std.Io, backend: *Linux, server: *Server, peer: shell.Peer) void {
    const name = "screencast-stopped";
    // The server's control, as the kill switch shares it.
    backend.control = &server.control;
    const got = callImage(server, a, "screenshot", "{\"display\":0}");
    if (got.is_error) return r.fail(name, "screenshot: {s}", .{got.text});
    const before = backend.cast.?.opened;
    const shown = peer.c.callTyped(a, peer.dest, shell.object_path, test1.SharingIndicator, .{}, struct { bool, u32 }, 1000) catch return r.fail(name, "SharingIndicator: {s}", .{peer.c.errorText()});
    if (!shown[0]) return r.fail(name, "GNOME's sharing indicator does not show while a stream is open ({d} handles)", .{shown[1]});
    _ = peer.c.callTyped(a, peer.dest, shell.object_path, test1.StopSharing, .{}, struct {}, 1000) catch return r.fail(name, "StopSharing: {s}", .{peer.c.errorText()});
    const t0 = sock.nowNs();
    // The dispatcher reads the end before each tool (clearGap).
    while (!backend.share_stopped) {
        if (sock.nowNs() - t0 > 2 * std.time.ns_per_s) return r.fail(name, "the stream did not end within 2 s of the stop ({d} handles stopped)", .{shown[1]});
        io.sleep(.fromMilliseconds(5), .awake) catch {};
        backend.clearGap();
    }
    const ended_ms = gs.ms(sock.nowNs() - t0);
    const click = call(server, a, "left_click", "{\"coordinate\":[10,10]}");
    if (!click.is_error or !std.mem.eql(u8, click.text, screencast.stopped_text)) return r.fail(name, "left_click after the stop answered {s}", .{click.text});
    if (!server.control.isPaused()) return r.fail(name, "the server is not paused after the stop", .{});
    const shot = callImage(server, a, "screenshot", "{\"display\":0}");
    if (!shot.is_error or !std.mem.eql(u8, shot.text, screencast.stopped_text)) return r.fail(name, "screenshot after the stop answered {s}", .{shot.text});
    // The physical re-arm (proven by kill-pause) lifts the pause.
    _ = server.control.rearm();
    const again = callImage(server, a, "screenshot", "{\"display\":0}");
    if (again.is_error) return r.fail(name, "screenshot after the re-arm: {s}", .{again.text});
    if (backend.cast.?.opened != before + 1) return r.fail(name, "{d} sessions opened after the re-arm, 1 expected", .{backend.cast.?.opened - before});
    r.ok(name, "the sharing indicator showed ({d} handle{s}); stopped as its click does, the stream ended in {d:.1} ms, left_click and screenshot answered \"{s}\" with the server paused; after the re-arm a new session captured", .{ shown[1], if (shown[1] > 1) "s" else "", ended_ms, screencast.stopped_text });
}
