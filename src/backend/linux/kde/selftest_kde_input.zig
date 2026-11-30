//! The input controls of the KDE selftest (US-107, US-130). Real input
//! under KDE needs `--physical-input evdev` (P2), so they run in the
//! `kde-vm` bench (US-129), where QEMU's virtio tablet, mouse and keyboard
//! are the user's hand (`physical.zig`): evdev devices of the guest. The
//! other injector of `kill-pause` is a second EIS context of KWin, which
//! creates no evdev device (A42). In a nested `kde` session only
//! `kde-no-evdev` runs.
//!
//! - `kde-no-evdev`: without `--physical-input evdev`, `left_click`, `key`
//!   and `type` answer P2's refusal and nothing reaches the fixture, while
//!   `screenshot` and `window_list` still answer;
//! - `kde-mouse`: `left_click` on the fixture's button, read in its log;
//! - `kde-keyboard`: `type` of ASCII into the text view;
//! - `type-unicode`: "é ü 😀 中文", a mixed text and Return and Tab inside
//!   one, whole through EI's text interface (A34);
//! - `key-reserved`: `key` and `hold_key` with the pause combination are
//!   refused before anything goes out (FR-12);
//! - `release-eof`, `release-sigint`, `release-sigterm`, `release-sigkill`:
//!   Shift held by a server process, released within 50 ms of its end;
//! - `virtual-no-evdev`: an EIS context opened and 200 motions injected
//!   add no node to `/dev/input` and no event to its pointers (A42);
//! - `kill-mouse`: QEMU's mouse moves 9 units during a `left_click_drag`:
//!   paused within 100 ms; 7 units do not; a physical button press during
//!   `hold_key` pauses within 100 ms;
//! - `kill-pause`: the pause shortcut pressed by the second context pauses
//!   within 100 ms and no longer lifts the pause; an EIS click on the paused
//!   label, alone or right after a QEMU click elsewhere, leaves it; a QEMU
//!   click on the label lifts it, its two edges within 1 ms of evdev's
//!   (A48);
//! - `system-dialog`: a window of the polkit agent's application id active,
//!   input is refused with US-119's text, also by a kill switch that arms
//!   while it is already active;
//! - `locked`, last: a locked screen refuses input (FR-59).

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const display = core.display;
const keys = core.keys;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const physical = @import("physical.zig");
const kde_label = @import("label.zig");
const kde_screenshot = @import("screenshot.zig");
const kde_killswitch = @import("killswitch.zig");
const evdev = @import("../common/evdev.zig");
const detect = @import("../detect.zig");
const selftest = @import("../selftest.zig");
const gs = @import("../gnome/selftest_gnome.zig");
const sc = @import("../gnome/selftest_capture.zig");
const Linux = @import("../../linux.zig").Linux;
const Report = selftest.Report;
const FixtureLog = selftest.FixtureLog;
const num = selftest.num;
const isEvent = selftest.isEvent;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Server = gs.Server;
const call = gs.call;
const ms = gs.ms;

const fixture_title = "Fixture neo-compute";
const unicode_text = "é ü 😀 中文";
const saver = dbus.ifaces.org_freedesktop_ScreenSaver;

fn argsOf(a: Allocator, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(a, f, args) catch "";
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

const Proc = struct {
    child: std.process.Child,
    log: FixtureLog,
    running: bool = true,

    fn start(a: Allocator, io: std.Io, map: *const Environ.Map, name: []const u8, extra: []const []const u8) ?Proc {
        var e = map.clone(a) catch return null;
        const path = std.fmt.allocPrint(a, "{s}/nc-selftest-kde-{s}.log", .{ map.get("XDG_RUNTIME_DIR").?, name }) catch return null;
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        e.put("NC_FIXTURE_LOG", path) catch return null;
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) catch return null;
        argv.appendSlice(a, extra) catch return null;
        const child = std.process.spawn(io, .{ .argv = argv.items, .environ_map = &e, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return null;
        return .{ .child = child, .log = .{ .path = path } };
    }

    fn stop(p: *Proc, io: std.Io) void {
        if (!p.running) return;
        p.running = false;
        p.child.kill(io);
    }

    fn drain(p: *Proc, a: Allocator, io: std.Io) void {
        const Any = struct {
            fn is(_: void, _: std.json.ObjectMap) bool {
                return false;
            }
        };
        _ = p.log.wait(a, io, 1, {}, Any.is);
    }

    fn layout(p: *Proc, a: Allocator, io: std.Io, budget_ms: u32) ?std.json.ObjectMap {
        const L = struct {
            fn is(_: void, o: std.json.ObjectMap) bool {
                return isEvent(o, "layout");
            }
        };
        return p.log.wait(a, io, budget_ms, {}, L.is);
    }
};

const T = struct {
    r: *Report,
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    a: Allocator,
    backend: *Linux,
    server: *Server,
    policy_file: []const u8,
    rearm: keys.Combo,
    /// QEMU's tablet, mouse and keyboard in the `kde-vm` bench.
    hand: *physical.Hand,

    fn tool(t: *T, name: []const u8, args: []const u8) gs.Answer {
        return call(t.server, t.a, name, args);
    }

    /// The screenshot point of logical point (x, y): one display at scale
    /// 1 in the bench, 1280 pixels wide, under the default long side.
    fn shot(t: *T, x: f64, y: f64) [2]i32 {
        t.backend.clearGap();
        const l = t.backend.kde.?.currentLayout().?;
        const p = l.toPhysical(@floatCast(x), @floatCast(y));
        const dl = t.backend.displays();
        const m = display.Mapping.of(0, dl[0].rect, t.server.session.long_side);
        return m.toScreenshot(p[0], p[1]);
    }

    fn waitPausedSince(t: *T, want: bool, budget_ms: u32, t0: u64) ?u64 {
        while (sock.nowNs() - t0 < @as(u64, budget_ms) * std.time.ns_per_ms) {
            if (t.server.control.isPaused() == want) return sock.nowNs() - t0;
            t.io.sleep(.fromMicroseconds(200), .awake) catch {};
        }
        return null;
    }
};

/// The fixture: its window, its controls in surface coordinates.
const Fx = struct {
    proc: *Proc,
    client: display.Rect,
    controls: std.json.ObjectMap,

    fn at(f: *const Fx, t: *T, name: []const u8, fx: f64, fy: f64) ?[2]i32 {
        const v = (f.controls.get(name) orelse return null).array.items;
        const x = @as(f64, @floatFromInt(f.client.x)) + num(v[0]) + num(v[2]) * fx;
        const y = @as(f64, @floatFromInt(f.client.y)) + num(v[1]) + num(v[3]) * fy;
        return t.shot(x, y);
    }
};

fn openFixture(t: *T, p: *Proc, extra_title: []const u8) ?Fx {
    const lay = p.layout(t.a, t.io, 20_000) orelse return null;
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        t.backend.clearGap();
        const list = t.backend.kde.?.windows(t.a) orelse &.{};
        for (list) |w| if (std.mem.eql(u8, w.title, extra_title) and w.pid == @as(u32, @intCast(p.child.id.?))) {
            if (!w.focused) {
                t.io.sleep(.fromMilliseconds(20), .awake) catch {};
                continue;
            }
            return .{ .proc = p, .client = .{ .x = w.buffer.x, .y = w.buffer.y, .w = w.buffer.w, .h = w.buffer.h }, .controls = lay.get("controls").?.object };
        };
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return null;
}

const Click = struct {
    control: []const u8,
    fn is(w: Click, o: std.json.ObjectMap) bool {
        return isEvent(o, "click") and num(o.get("button")) == 1 and std.mem.eql(u8, str(o, "control"), w.control);
    }
};

fn insertedText(t: *T, f: *const Fx, len: usize, budget_ms: u32) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    const I = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "text") and std.mem.eql(u8, str(o, "control"), "textview");
        }
    };
    const until = sock.nowNs() + @as(u64, budget_ms) * std.time.ns_per_ms;
    while (out.items.len < len and sock.nowNs() < until) {
        const o = f.proc.log.wait(t.a, t.io, 200, {}, I.is) orelse continue;
        out.appendSlice(t.a, str(o, "inserted")) catch break;
    }
    return out.items;
}

const input_names = [_][]const u8{ "kde-mouse", "kde-keyboard", "type-unicode", "key-reserved", "release-eof", "release-sigint", "release-sigterm", "release-sigkill", "release-sigkill-modifier", "virtual-no-evdev", "kill-mouse", "kill-pause", "indicator", "system-dialog", "locked" };

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map, vm: bool) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    if (backend.kde == null or backend.kde.?.status != .ready) return r.fail("kde-mouse", "the KWin script did not load", .{});
    // The fixtures are Python processes started from the launcher: Arthur
    // grants them `full`, as policy.json would.
    const rules = a.dupe(core.policy.Rule, &.{.{ .exe = "python3", .level = .full }}) catch return;
    const pol: core.policy.Policy = .{ .builtin = Linux.policy_rules, .rules = rules };
    const policy_file = std.fmt.allocPrint(a, "{s}/nc-selftest-kde-policy.json", .{map.get("XDG_RUNTIME_DIR").?}) catch return;
    // The policy names an executable by its file name: python3 links to
    // python3.<minor>.
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink("/usr/bin/python3", &link_buf, link_buf.len);
    const py = if (linux.errno(n) == .SUCCESS) a.dupe(u8, std.fs.path.basename(link_buf[0..n])) catch "python3" else "python3";
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = policy_file, .data = argsOf(a, "{{\"apps\": {{\"{s}\": \"full\", \"python3\": \"full\"}}}}", .{py}) }) catch return r.fail("kde-mouse", "cannot write {s}", .{policy_file});
    const rules2 = a.dupe(core.policy.Rule, &.{ .{ .exe = py, .level = .full }, rules[0] }) catch return;
    const pol2: core.policy.Policy = .{ .builtin = pol.builtin, .rules = rules2 };
    var server: Server = .init(gpa, io, &backend, .{ .policy = &pol2 });
    defer server.deinit();
    const rearm = backend.defaultRearm();
    server.options.rearm = rearm;
    noEvdevControl(r, a, io, map, &backend, &server);
    if (!vm) {
        for (input_names) |skipped| r.skip(skipped, "real input under KDE needs --physical-input evdev (P2): zig build session -- kde-vm selftest", .{});
        return;
    }
    backend.setPhysicalInput(.evdev);
    const pointers = backend.pointers orelse return r.fail("kde-mouse", "--physical-input evdev opened nothing", .{});
    if (pointers.len == 0) return r.fail("kde-mouse", "--physical-input evdev: no readable pointer in the VM ({d} refused, {d} keyboards left unread): is the udev rule in the image?", .{ pointers.unreadable, pointers.keyboards });
    backend.startIndicator(&server.control, rearm);
    backend.startKillSwitch(&server.control, rearm);
    const ks = backend.kde_kill orelse return r.fail("kde-mouse", "the kill switch did not start", .{});
    if (!ks.waitArmed(3000)) return r.fail("kde-mouse", "the kill switch did not declare its shortcut within 3 s", .{});
    var hand = physical.Hand.open(gpa, map) orelse return r.fail("kde-mouse", "no hand of the launcher (/run/nc/hand)", .{});
    defer hand.close();
    if (hand.vm < 0) return r.fail("kde-mouse", "the hand is not QEMU's", .{});
    var t: T = .{ .r = r, .gpa = gpa, .io = io, .map = map, .a = a, .backend = &backend, .server = &server, .policy_file = policy_file, .rearm = rearm, .hand = &hand };

    fixtureControls(&t);
    releaseControls(&t);
    virtualNoEvdev(&t);
    killControls(&t);
    indicatorControl(&t);
    systemDialog(&t);
    locked(&t);
}

/// P2: without `--physical-input evdev` no real input under KDE, the rest
/// answers.
fn noEvdevControl(r: *Report, a: Allocator, io: std.Io, map: *const Environ.Map, backend: *Linux, server: *Server) void {
    const name = "kde-no-evdev";
    var p = Proc.start(a, io, map, "no-evdev", &.{}) orelse return r.fail(name, "the fixture did not start", .{});
    defer p.stop(io);
    backend.startKillSwitch(&server.control, server.options.rearm);
    defer backend.stopKillSwitch();
    if (backend.kde_kill) |ks| _ = ks.waitArmed(3000);
    _ = p.layout(a, io, 20_000) orelse return r.fail(name, "the fixture did not show", .{});
    for ([_][2][]const u8{ .{ "left_click", "{\"coordinate\":[640,400]}" }, .{ "key", "{\"text\":\"a\"}" }, .{ "type", "{\"text\":\"abc\"}" } }) |c| {
        const got = call(server, a, c[0], c[1]);
        if (!got.is_error or std.mem.indexOf(u8, got.text, detect.no_evdev_kde) == null) return r.fail(name, "{s} without evdev: {s}", .{ c[0], got.text });
    }
    const Any = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "click") or isEvent(o, "text") or isEvent(o, "key");
        }
    };
    if (p.log.wait(a, io, 300, {}, Any.is)) |_| return r.fail(name, "an event reached the fixture", .{});
    const shot = sc.callImage(server, a, "screenshot", "{\"display\":0}");
    if (shot.is_error) return r.fail(name, "screenshot without evdev: {s}", .{shot.text});
    const list = call(server, a, "window_list", "{}");
    if (list.is_error) return r.fail(name, "window_list without evdev: {s}", .{list.text});
    var row: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&row);
    backend.writeCapabilities(&w) catch {};
    if (std.mem.indexOf(u8, w.buffered(), "--physical-input evdev") == null) return r.fail(name, "the capability table does not name --physical-input evdev", .{});

    // --physical-input evdev on a machine whose pointers cannot be read:
    // an empty folder for /dev/input.
    const empty = std.fmt.allocPrint(a, "{s}/nc/no-input-{d}", .{ map.get("XDG_RUNTIME_DIR") orelse "/tmp", linux.getpid() }) catch return;
    std.Io.Dir.cwd().createDirPath(io, empty) catch |e| return r.fail(name, "cannot create {s}: {t}", .{ empty, e });
    defer std.Io.Dir.cwd().deleteTree(io, empty) catch {};
    const dir0 = backend.input_dir;
    backend.input_dir = empty;
    backend.setPhysicalInput(.evdev);
    defer {
        backend.setPhysicalInput(.off);
        backend.input_dir = dir0;
    }
    for ([_][2][]const u8{ .{ "left_click", "{\"coordinate\":[640,400]}" }, .{ "key", "{\"text\":\"a\"}" }, .{ "type", "{\"text\":\"abc\"}" } }) |c| {
        const got = call(server, a, c[0], c[1]);
        if (!got.is_error or std.mem.indexOf(u8, got.text, detect.unreadable_pointers) == null) return r.fail(name, "{s} with --physical-input evdev and no readable pointer: {s}", .{ c[0], got.text });
    }
    if (p.log.wait(a, io, 300, {}, Any.is)) |_| return r.fail(name, "an event reached the fixture with no readable pointer", .{});
    r.ok(name, "left_click, key and type refused (\"{s}\"), nothing reached the fixture; screenshot and window_list answer; the capability table names the option. With --physical-input evdev and no readable pointer, the same tools answer \"{s}\"", .{ detect.no_evdev_kde, detect.unreadable_pointers });
}

fn fixtureControls(t: *T) void {
    const r = t.r;
    var p = Proc.start(t.a, t.io, t.map, "main", &.{}) orelse return r.fail("kde-mouse", "the fixture did not start", .{});
    defer p.stop(t.io);
    const f = openFixture(t, &p, fixture_title) orelse return r.fail("kde-mouse", "the fixture's window did not show active within 20 s", .{});

    // kde-mouse: 10 clicks on the button, each read in the log.
    {
        const b = f.at(t, "button", 0.5, 0.5) orelse return r.fail("kde-mouse", "no button", .{});
        var lat: [10]u64 = undefined;
        for (&lat, 0..) |*l, i| {
            p.drain(t.a, t.io);
            const t0 = sock.nowNs();
            const got = t.tool("left_click", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ b[0], b[1] }));
            if (got.is_error) return r.fail("kde-mouse", "left_click {d}: {s}", .{ i + 1, got.text });
            _ = p.log.wait(t.a, t.io, 2000, Click{ .control = "button" }, Click.is) orelse return r.fail("kde-mouse", "click {d} on the button never reached it", .{i + 1});
            l.* = sock.nowNs() - t0;
            // GTK 4 drops a press within 250 ms of the previous one.
            t.io.sleep(.fromMilliseconds(300), .awake) catch {};
        }
        std.mem.sort(u64, &lat, {}, std.sort.asc(u64));
        const pos = t.tool("cursor_position", "{}");
        const want = argsOf(t.a, "x={d} y={d} ", .{ b[0], b[1] });
        if (!std.mem.startsWith(u8, pos.text, want)) return r.fail("kde-mouse", "cursor_position after the clicks: {s}, want {s}", .{ pos.text, want });
        r.ok("kde-mouse", "10 left_click on the button through KWin's EIS, each in the fixture's log (p50 {d:.1} ms to the log); cursor_position {s}", .{ ms(lat[5]), pos.text });
    }

    // kde-keyboard and type-unicode: into the text view.
    const tv = f.at(t, "textview", 0.5, 0.5) orelse return r.fail("kde-keyboard", "no text view", .{});
    _ = t.tool("left_click", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ tv[0], tv[1] }));
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    {
        p.drain(t.a, t.io);
        const got = t.tool("type", "{\"text\":\"Hello, KWin 42!\"}");
        if (got.is_error) return r.fail("kde-keyboard", "type: {s}", .{got.text});
        const typed = insertedText(t, &f, "Hello, KWin 42!".len, 3000);
        if (!std.mem.eql(u8, typed, "Hello, KWin 42!")) return r.fail("kde-keyboard", "the text view inserted \"{s}\"", .{typed});
        p.drain(t.a, t.io);
        const k = t.tool("key", "{\"text\":\"ctrl+a\"}");
        const bs = t.tool("key", "{\"text\":\"BackSpace\"}");
        if (k.is_error or bs.is_error) return r.fail("kde-keyboard", "key: {s} {s}", .{ k.text, bs.text });
        r.ok("kde-keyboard", "type \"Hello, KWin 42!\" inserted exactly through the layout's keys; key ctrl+a and BackSpace sent", .{});
    }
    {
        const name = "type-unicode";
        for (0..5) |i| {
            p.drain(t.a, t.io);
            const got = t.tool("type", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{unicode_text}));
            if (got.is_error) return r.fail(name, "run {d}: {s}", .{ i + 1, got.text });
            const typed = insertedText(t, &f, unicode_text.len, 3000);
            if (!std.mem.eql(u8, typed, unicode_text)) return r.fail(name, "run {d}: the text view inserted \"{s}\", want \"{s}\" (A34 infirmed)", .{ i + 1, typed, unicode_text });
        }
        p.drain(t.a, t.io);
        const mixed = t.tool("type", "{\"text\":\"aé b😀c中文d\"}");
        if (mixed.is_error) return r.fail(name, "mixed: {s}", .{mixed.text});
        const typed = insertedText(t, &f, "aé b😀c中文d".len, 3000);
        if (!std.mem.eql(u8, typed, "aé b😀c中文d")) return r.fail(name, "mixed: inserted \"{s}\": the text lost its order", .{typed});
        // Return and Tab inside such a text: committed, in their place.
        p.drain(t.a, t.io);
        const lines = t.tool("type", "{\"text\":\"é\\nü\\tx\"}");
        if (lines.is_error) return r.fail(name, "Return and Tab: {s}", .{lines.text});
        const typed2 = insertedText(t, &f, "é\nü\tx".len, 3000);
        if (!std.mem.eql(u8, typed2, "é\nü\tx")) return r.fail(name, "Return and Tab: inserted \"{s}\"", .{typed2});
        r.ok(name, "\"{s}\" 5 times, \"aé b😀c中文d\" and \"é<Return>ü<Tab>x\" inserted exactly: a text with characters outside the layout goes whole through EI's text interface, Return and Tab committed in their place (A34)", .{unicode_text});
    }

    // key-reserved: the pause combination never goes out.
    {
        const name = "key-reserved";
        if (!std.meta.eql(t.rearm, core.control.default_rearm)) return r.fail(name, "the shortcut is not the default one", .{});
        const combo = "ctrl+alt+shift+r";
        p.drain(t.a, t.io);
        const k = t.tool("key", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{combo}));
        const h = t.tool("hold_key", argsOf(t.a, "{{\"text\":\"{s}\",\"duration\":0.1}}", .{combo}));
        const want = Linux.reserved_text;
        if (!k.is_error or !std.mem.eql(u8, k.text, want)) return r.fail(name, "key {s}: {s}", .{ combo, k.text });
        if (!h.is_error or !std.mem.eql(u8, h.text, want)) return r.fail(name, "hold_key {s}: {s}", .{ combo, h.text });
        // Other spellings of the same keys: `R` is Shift and `r`.
        const spellings = [_][]const u8{ "ctrl+alt+shift+R", "shift+alt+ctrl+R", "ctrl+alt+R" };
        for (spellings) |s| {
            const g = t.tool("key", argsOf(t.a, "{{\"text\":\"{s}\"}}", .{s}));
            if (!g.is_error or !std.mem.eql(u8, g.text, want)) return r.fail(name, "key {s}: {s}", .{ s, g.text });
        }
        const Key = struct {
            fn is(_: void, o: std.json.ObjectMap) bool {
                return isEvent(o, "key") and !std.mem.eql(u8, str(o, "name"), "Launch6");
            }
        };
        if (p.log.wait(t.a, t.io, 300, {}, Key.is)) |o| return r.fail(name, "a key reached the fixture: {s}", .{str(o, "name")});
        if (t.server.control.isPaused()) return r.fail(name, "the server paused", .{});
        r.ok(name, "key and hold_key {s}, and key {s}, {s} and {s}, refused (\"{s}\"), no key reached the fixture, the server not paused", .{ combo, spellings[0], spellings[1], spellings[2], want });
    }
}

// ---------------------------------------------------------------- release

const Child = struct {
    child: std.process.Child,
    wbuf: [1024]u8 = undefined,
    rbuf: [64 * 1024]u8 = undefined,
    w: std.Io.File.Writer = undefined,
    r: std.Io.File.Reader = undefined,

    fn start(c: *Child, t: *T) bool {
        c.child = std.process.spawn(t.io, .{ .argv = &.{ "/proc/self/exe", "--policy", t.policy_file, "--physical-input", "evdev" }, .environ_map = t.map, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore }) catch return false;
        c.w = c.child.stdin.?.writerStreaming(t.io, &c.wbuf);
        c.r = c.child.stdout.?.readerStreaming(t.io, &c.rbuf);
        const init_line = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"selftest\",\"version\":\"0\"}}}\n";
        c.send(init_line) catch return false;
        _ = (c.r.interface.takeDelimiter('\n') catch return false) orelse return false;
        return true;
    }

    fn send(c: *Child, text: []const u8) !void {
        try c.w.interface.writeAll(text);
        try c.w.interface.flush();
    }

    fn line(c: *Child) ?[]const u8 {
        return (c.r.interface.takeDelimiter('\n') catch return null) orelse null;
    }
};

const KeyEv = struct {
    pressed: bool,
    name: []const u8,
    fn is(w: KeyEv, o: std.json.ObjectMap) bool {
        const p = o.get("pressed") orelse return false;
        return isEvent(o, "key") and p == .bool and p.bool == w.pressed and std.mem.startsWith(u8, str(o, "name"), w.name);
    }
};

/// KWin's pid, through the bus daemon; 0 when unknown.
fn kwinPid(t: *T) u32 {
    var c = dbus.Connection.session(t.gpa, t.map, 1000) catch return 0;
    defer c.deinit();
    const v = c.callTyped(t.a, "org.freedesktop.DBus", "/org/freedesktop/DBus", dbus.ifaces.org_freedesktop_DBus.GetConnectionUnixProcessID, .{@as([]const u8, "org.kde.KWin")}, struct { u32 }, 1000) catch return 0;
    return v[0];
}

fn releaseControls(t: *T) void {
    const r = t.r;
    var p = Proc.start(t.a, t.io, t.map, "release", &.{}) orelse return r.fail("release-eof", "the fixture did not start", .{});
    defer p.stop(t.io);
    _ = openFixture(t, &p, fixture_title) orelse return r.fail("release-eof", "the fixture's window did not show active", .{});
    const Way = enum { eof, sigint, sigterm, sigkill, sigkill_modifier };
    for (std.enums.values(Way)) |way| {
        const name = switch (way) {
            .eof => "release-eof",
            .sigint => "release-sigint",
            .sigterm => "release-sigterm",
            .sigkill => "release-sigkill",
            .sigkill_modifier => "release-sigkill-modifier",
        };
        // KWin 6.8.3 crashes when the bus name of a context goes while one
        // of its keys holds a modifier (decision 0014): the release guardian
        // owns the context, and `release-sigkill-modifier` proves it with
        // Shift held, KWin alive after.
        const key: []const u8, const key_name: []const u8 = if (way == .sigkill) .{ "x", "x" } else .{ "shift", "Shift" };
        const kwin_before = kwinPid(t);
        var c: Child = .{ .child = undefined };
        if (!c.start(t)) return r.fail(name, "the server process did not answer initialize", .{});
        defer c.child.kill(t.io);
        // The child's kill switch declares its shortcut a moment after its
        // start: until then real input is refused.
        var held = false;
        const deadline = sock.nowNs() + 5 * std.time.ns_per_s;
        var id: u32 = 2;
        var last: []const u8 = "";
        while (!held and sock.nowNs() < deadline) : (id += 1) {
            p.drain(t.a, t.io);
            c.send(argsOf(t.a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"hold_key\",\"arguments\":{{\"text\":\"{s}\",\"duration\":20}}}}}}\n", .{ id, key })) catch return r.fail(name, "stdin", .{});
            if (p.log.wait(t.a, t.io, 500, KeyEv{ .pressed = true, .name = key_name }, KeyEv.is)) |_| {
                held = true;
                break;
            }
            last = c.line() orelse "";
            t.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        if (!held) return r.fail(name, "hold_key {s} never pressed it in the fixture: {s}", .{ key, last });
        const t0 = sock.nowNs();
        switch (way) {
            .eof => {
                c.child.stdin.?.close(t.io);
                c.child.stdin = null;
            },
            .sigint => _ = linux.kill(c.child.id.?, linux.SIG.INT),
            .sigterm => _ = linux.kill(c.child.id.?, linux.SIG.TERM),
            .sigkill, .sigkill_modifier => _ = linux.kill(c.child.id.?, linux.SIG.KILL),
        }
        const up = p.log.wait(t.a, t.io, 2000, KeyEv{ .pressed = false, .name = key_name }, KeyEv.is) orelse return r.fail(name, "{s} stayed held 2 s after the {t}", .{ key_name, way });
        const up_ns: u64 = @intFromFloat(@max(0, num(up.get("mono_ns"))));
        const took = up_ns -| t0;
        if (took >= 50 * std.time.ns_per_ms) return r.fail(name, "{s} released {d:.1} ms after the {t}, budget 50 ms", .{ key_name, ms(took), way });
        // KWin outlives the release: same process, its script still answers.
        t.io.sleep(.fromMilliseconds(500), .awake) catch {};
        const kwin_after = kwinPid(t);
        if (kwin_before == 0 or kwin_after != kwin_before) return r.fail(name, "KWin did not survive the {t}: pid {d} before, {d} after", .{ way, kwin_before, kwin_after });
        if (t.backend.kde.?.windows(t.a) == null) return r.fail(name, "KWin's script stopped answering after the {t}", .{way});
        const who = switch (way) {
            .sigkill, .sigkill_modifier => "by the EI release guardian as the server's end closed",
            else => "by the server through EI",
        };
        r.ok(name, "{s} held by hold_key, released {d:.2} ms after the {t} {s} (budget 50 ms); KWin pid {d} alive after", .{ key_name, ms(took), way, who, kwin_after });
    }
}

// ---------------------------------------------------------------- kill switch

const Running = struct {
    t: *T,
    tool: []const u8,
    args: []const u8,
    answer: gs.Answer = .{ .text = "", .is_error = false },
    thread: ?std.Thread = null,

    fn start(r: *Running) void {
        r.thread = std.Thread.spawn(.{}, run, .{r}) catch null;
    }

    fn run(r: *Running) void {
        r.answer = call(r.t.server, std.heap.page_allocator, r.tool, r.args);
    }

    fn join(r: *Running) void {
        if (r.thread) |th| th.join();
        r.thread = null;
    }
};

fn waitBusy(t: *T) bool {
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        if (t.server.control.busy.load(.acquire)) return true;
        t.io.sleep(.fromMicroseconds(200), .awake) catch {};
    }
    return false;
}

/// KEY_LEFTCTRL, KEY_LEFTALT, KEY_LEFTSHIFT and the letter of the default
/// shortcut, KEY_R.
const shortcut_keys = [_]u32{ 29, 56, 42, 19 };

fn pressShortcut(t: *T, h: *physical.Hand) void {
    for (shortcut_keys) |k| {
        _ = h.key(k, true);
        t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    var i = shortcut_keys.len;
    while (i > 0) {
        i -= 1;
        _ = h.key(shortcut_keys[i], false);
    }
}

fn inputNodes(a: Allocator, io: std.Io) []const u8 {
    var d = std.Io.Dir.openDirAbsolute(io, "/dev/input", .{ .iterate = true }) catch return "";
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| names.append(a, a.dupe(u8, e.name) catch continue) catch {};
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return std.mem.join(a, " ", names.items) catch "";
}

/// A42 under KWin: an EIS context and its motions create no evdev device
/// and no evdev event.
fn virtualNoEvdev(t: *T) void {
    const r = t.r;
    const name = "virtual-no-evdev";
    var scan: evdev.Scan = .{};
    evdev.scan(&scan, "/dev/input", "/run/udev/data", .{ 1280, 800 });
    defer scan.close();
    if (scan.len == 0) return r.fail(name, "no readable pointer", .{});
    var got: std.ArrayList(evdev.Event) = .empty;
    for (scan.slice()) |*d| _ = evdev.drain(d, &got, t.a) catch {};
    got.clearRetainingCapacity();
    const before = inputNodes(t.a, t.io);
    var other = physical.Hand.openSession(t.gpa, t.map) orelse return r.fail(name, "a second EIS context of KWin was refused", .{});
    for (0..200) |i| {
        _ = other.moveTo(@floatFromInt(100 + (i * 37) % 1000), @floatFromInt(100 + (i * 53) % 600));
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    const during = inputNodes(t.a, t.io);
    other.close();
    t.io.sleep(.fromMilliseconds(200), .awake) catch {};
    for (scan.slice()) |*d| _ = evdev.drain(d, &got, t.a) catch {};
    if (!std.mem.eql(u8, before, during)) return r.fail(name, "/dev/input changed with an EIS context open: {s} -> {s} (A42 infirmed)", .{ before, during });
    if (got.items.len > 0) return r.fail(name, "{d} evdev events read during 200 EIS motions (A42 infirmed)", .{got.items.len});
    r.ok(name, "an EIS context of KWin and 200 injected motions: /dev/input unchanged ({s}), 0 event on its {d} readable pointers (A42 validated under KWin)", .{ before, scan.len });
}

/// The paused label as KWin composes it, in logical pixels (one display at
/// scale 1 in the bench).
fn pausedLabel(t: *T) ?display.Rect {
    var bus = dbus.Connection.session(t.gpa, t.map, 1000) catch return null;
    defer bus.deinit();
    const until = sock.nowNs() + std.time.ns_per_s;
    while (sock.nowNs() < until) {
        const ks = t.backend.kde_kill.?;
        const clickable = if (ks.label) |l| l.takes_clicks.load(.acquire) else false;
        if (clickable) if (rawTop(t, &bus, kde_label.paused_bg)) |box| return box;
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return null;
}

/// A click of `h` at (x, y): press, `hold_ms`, release.
fn clickAt(t: *T, h: *physical.Hand, x: f32, y: f32, hold_ms: i64) void {
    _ = h.moveTo(x, y);
    t.io.sleep(.fromMilliseconds(40), .awake) catch {};
    _ = h.button(evdev.BTN_LEFT, true);
    t.io.sleep(.fromMilliseconds(hold_ms), .awake) catch {};
    _ = h.button(evdev.BTN_LEFT, false);
}

/// The user's click on the paused label, through QEMU: the pause lifts.
fn liftPause(t: *T) ?u64 {
    const box = pausedLabel(t) orelse return null;
    const g0 = sock.nowNs();
    clickAt(t, t.hand, @floatFromInt(box.x + @divTrunc(box.w, 2)), @floatFromInt(box.y + @divTrunc(box.h, 2)), 30);
    return t.waitPausedSince(false, 1000, g0);
}

fn killControls(t: *T) void {
    const r = t.r;
    var p = Proc.start(t.a, t.io, t.map, "kill", &.{}) orelse return r.fail("kill-mouse", "the fixture did not start", .{});
    defer p.stop(t.io);
    const f = openFixture(t, &p, fixture_title) orelse return r.fail("kill-mouse", "the fixture's window did not show active", .{});
    var other = physical.Hand.openSession(t.gpa, t.map) orelse return r.fail("kill-pause", "a second EIS context of KWin was refused", .{});
    defer other.close();
    if (!std.meta.eql(t.rearm, core.control.default_rearm)) return r.fail("kill-pause", "the shortcut is not the default one", .{});
    const ks = t.backend.kde_kill.?;
    // A failed control leaves no pause to the next ones.
    defer if (t.server.control.isPaused()) {
        _ = liftPause(t);
    };

    // kill-mouse: QEMU's mouse during a drag from the drag source to the
    // drop target; 7 units first, then 9.
    const from = f.at(t, "drag-source", 0.5, 0.5) orelse return r.fail("kill-mouse", "no drag source", .{});
    const to = f.at(t, "drop-target", 0.5, 0.5) orelse return r.fail("kill-mouse", "no drop target", .{});
    const args = argsOf(t.a, "{{\"start_coordinate\":[{d},{d}],\"coordinate\":[{d},{d}]}}", .{ from[0], from[1], to[0], to[1] });
    var lat: [5]u64 = undefined;
    for (&lat, 0..) |*l, i| {
        for ([_]i32{ 7, 9 }) |dy| {
            var run: Running = .{ .t = t, .tool = "left_click_drag", .args = args };
            const trips0 = ks.trips.load(.acquire);
            run.start();
            if (!waitBusy(t)) {
                run.join();
                return r.fail("kill-mouse", "left_click_drag never started", .{});
            }
            t.io.sleep(.fromMilliseconds(20), .awake) catch {};
            const g0 = sock.nowNs();
            if (!t.hand.moveBy(0, -dy)) {
                run.join();
                return r.fail("kill-mouse", "QEMU refused the motion", .{});
            }
            const paused = t.waitPausedSince(true, 150, g0);
            run.join();
            if (dy == 7) {
                if (paused != null or ks.trips.load(.acquire) != trips0) return r.fail("kill-mouse", "run {d}: 7 units of physical motion paused the server: {s}", .{ i + 1, run.answer.text });
                if (run.answer.is_error) return r.fail("kill-mouse", "run {d}: the drag with a 7 unit motion failed: {s}", .{ i + 1, run.answer.text });
                continue;
            }
            const took = paused orelse return r.fail("kill-mouse", "run {d}: 9 units of physical motion did not pause within 150 ms: {s}", .{ i + 1, run.answer.text });
            if (took >= 100 * std.time.ns_per_ms) return r.fail("kill-mouse", "run {d}: paused {d:.1} ms after the motion, budget 100 ms", .{ i + 1, ms(took) });
            if (!run.answer.is_error or !std.mem.eql(u8, run.answer.text, core.control.paused_message)) return r.fail("kill-mouse", "run {d}: the drag answered: {s}", .{ i + 1, run.answer.text });
            if (t.backend.input.?.holding()) return r.fail("kill-mouse", "run {d}: the button stayed held", .{i + 1});
            if (ks.last_trip.cause != .motion) return r.fail("kill-mouse", "run {d}: tripped by {t}, not by the motion", .{ i + 1, ks.last_trip.cause });
            l.* = took;
            _ = liftPause(t) orelse return r.fail("kill-mouse", "run {d}: a QEMU click on the paused label did not lift the pause", .{i + 1});
        }
    }
    std.mem.sort(u64, &lat, {}, std.sort.asc(u64));
    // A physical button during an action.
    var btn_lat: [5]u64 = undefined;
    for (&btn_lat, 0..) |*l, i| {
        var run: Running = .{ .t = t, .tool = "hold_key", .args = "{\"text\":\"shift\",\"duration\":2}" };
        run.start();
        if (!waitBusy(t)) {
            run.join();
            return r.fail("kill-mouse", "hold_key never started", .{});
        }
        const g0 = sock.nowNs();
        _ = t.hand.button(evdev.BTN_LEFT + 2, true);
        _ = t.hand.button(evdev.BTN_LEFT + 2, false);
        const took = t.waitPausedSince(true, 150, g0);
        run.join();
        l.* = took orelse return r.fail("kill-mouse", "button run {d}: a physical middle button did not pause within 150 ms", .{i + 1});
        if (ks.last_trip.cause != .button) return r.fail("kill-mouse", "button run {d}: tripped by {t}", .{ i + 1, ks.last_trip.cause });
        _ = liftPause(t) orelse return r.fail("kill-mouse", "button run {d}: the label click did not lift the pause", .{i + 1});
    }
    std.mem.sort(u64, &btn_lat, {}, std.sort.asc(u64));
    if (btn_lat[4] >= 100 * std.time.ns_per_ms) return r.fail("kill-mouse", "a physical button paused {d:.1} ms after its press, budget 100 ms", .{ms(btn_lat[4])});
    r.ok("kill-mouse", "QEMU's mouse (evdev) during left_click_drag: 7 units left it running 5 of 5, 9 units paused it 5 of 5 (max {d:.2} ms, budget 100), the button released, the drag answered the pause; a physical middle button during hold_key paused 5 of 5 (max {d:.2} ms); each pause lifted by a QEMU click on the label", .{ ms(lat[4]), ms(btn_lat[4]) });

    // kill-pause.
    const name = "kill-pause";
    var pause_lat: [5]u64 = undefined;
    for (&pause_lat) |*l| {
        var run: Running = .{ .t = t, .tool = "hold_key", .args = "{\"text\":\"shift\",\"duration\":2}" };
        run.start();
        if (!waitBusy(t)) {
            run.join();
            return r.fail(name, "hold_key never started", .{});
        }
        const g0 = sock.nowNs();
        pressShortcut(t, &other);
        const took = t.waitPausedSince(true, 500, g0);
        run.join();
        l.* = took orelse return r.fail(name, "the shortcut did not pause within 500 ms", .{});
        const refused = t.tool("left_click", "{}");
        if (!refused.is_error or !std.mem.eql(u8, refused.text, core.control.paused_message)) return r.fail(name, "an action while paused: {s}", .{refused.text});
        // The shortcut again, from the same context: the pause stays.
        pressShortcut(t, &other);
        if (t.waitPausedSince(false, 500, sock.nowNs()) != null) return r.fail(name, "the shortcut of an EIS context lifted the pause", .{});
        _ = liftPause(t) orelse return r.fail(name, "a QEMU click on the label did not lift the pause", .{});
    }
    std.mem.sort(u64, &pause_lat, {}, std.sort.asc(u64));
    if (pause_lat[4] >= 100 * std.time.ns_per_ms) return r.fail(name, "paused {d:.1} ms after the press began, budget 100 ms", .{ms(pause_lat[4])});
    // The label's clicks while paused.
    pressShortcut(t, &other);
    _ = t.waitPausedSince(true, 500, sock.nowNs()) orelse return r.fail(name, "the shortcut did not pause", .{});
    const box = pausedLabel(t) orelse return r.fail(name, "the paused label does not take clicks", .{});
    const cx: f32 = @floatFromInt(box.x + @divTrunc(box.w, 2));
    const cy: f32 = @floatFromInt(box.y + @divTrunc(box.h, 2));
    const refused0 = ks.refused.load(.acquire);
    const audit0 = t.server.control.refused_rearms.load(.acquire);
    const edges0 = ks.label.?.received.load(.acquire);
    // An EIS click on the label.
    clickAt(t, &other, cx, cy, 30);
    if (t.waitPausedSince(false, 400, sock.nowNs()) != null) return r.fail(name, "an EIS click on the label lifted the pause", .{});
    if (ks.refused.load(.acquire) != refused0 + 1) return r.fail(name, "the EIS click on the label was not refused ({d} refusals)", .{ks.refused.load(.acquire) - refused0});
    // A QEMU click elsewhere (the fixture's button, where it opens
    // nothing), then an EIS click on the label less than 50 ms after it: a
    // 50 ms window would take it (US-125), A48's 1 ms does not. The EIS
    // click goes once the QEMU release has landed, else KWin gives it to
    // the window the physical press grabbed.
    const elsewhere = f.at(t, "button", 0.5, 0.5) orelse return r.fail(name, "no button", .{});
    var gap_us: u64 = std.math.maxInt(u64);
    var tries: u32 = 0;
    while (tries < 3) : (tries += 1) {
        const refused1 = ks.refused.load(.acquire);
        _ = t.hand.moveTo(@floatFromInt(elsewhere[0]), @floatFromInt(elsewhere[1]));
        t.io.sleep(.fromMilliseconds(40), .awake) catch {};
        _ = t.hand.button(evdev.BTN_LEFT, true);
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
        _ = t.hand.button(evdev.BTN_LEFT, false);
        t.io.sleep(.fromMilliseconds(8), .awake) catch {};
        // Another point of the label than the first click's: an absolute
        // motion to the point already reached moves nothing. KWin moves the
        // pointer's focus a moment after the motion: a press 5 ms after it
        // went to the window below.
        _ = other.moveTo(cx + 3 + @as(f32, @floatFromInt(tries)), cy);
        t.io.sleep(.fromMilliseconds(25), .awake) catch {};
        _ = other.button(evdev.BTN_LEFT, true);
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
        _ = other.button(evdev.BTN_LEFT, false);
        if (t.waitPausedSince(false, 400, sock.nowNs()) != null) return r.fail(name, "an EIS click on the label right after a QEMU click elsewhere lifted the pause (A48 infirmed)", .{});
        if (ks.refused.load(.acquire) == refused1 + 1) {
            gap_us = ks.refused_gap_us.load(.acquire);
            if (gap_us < 50 * std.time.us_per_ms) break;
        }
    }
    if (gap_us >= 50 * std.time.us_per_ms) {
        // What the label and evdev saw, in KWin's and the kernel's ms.
        var w: std.Io.Writer.Allocating = .init(t.a);
        const l = ks.label.?;
        const got = l.received.load(.acquire);
        var k: u32 = if (got > l.history.len) got - @as(u32, @intCast(l.history.len)) else 0;
        while (k < got) : (k += 1) {
            const c = l.history[k % l.history.len];
            w.writer.print(" label {x} {s} {d};", .{ c.button, if (c.down) "down" else "up", c.time_ms }) catch {};
        }
        for (ks.edges[0..ks.edges_len]) |e| w.writer.print(" evdev {x} {s} {d};", .{ e.code, if (e.down) "down" else "up", e.ns / std.time.ns_per_ms }) catch {};
        return r.fail(name, "no EIS click reached the label within 50 ms of a QEMU click in 3 tries (last gap {d} us, the label received {d} edges):{s}", .{ gap_us, got - edges0, w.written() });
    }
    if (t.server.control.refused_rearms.load(.acquire) < audit0 + 2) return r.fail(name, "the refusals did not reach the audit counter", .{});
    const gap_ms = @as(f64, @floatFromInt(gap_us)) / std.time.us_per_ms;
    // The user's click on the label.
    const lifted = liftPause(t) orelse return r.fail(name, "a QEMU click on the label did not lift the pause (A48 infirmed?): press {d} us, release {d} us from evdev", .{ ks.press_delta_us.load(.acquire), ks.release_delta_us.load(.acquire) });
    r.ok(name, "{s} pressed by a second EIS context during hold_key: paused 5 of 5 (max {d:.2} ms, budget 100), actions answer the pause, the shortcut again leaves it; an EIS click on the label \"{s}\" and one {d:.1} ms from a QEMU press elsewhere (a 50 ms window would take it): refused, written for the audit (rearm_refused); a QEMU click on it lifts it in {d:.1} ms, KWin's dates of its press and release {d} us and {d} us from evdev's (A48 validated, tolerance {d} ms)", .{ ks.shortcut(), ms(pause_lat[4]), kde_killswitch.click_label, gap_ms, ms(lifted), ks.press_delta_us.load(.acquire), ks.release_delta_us.load(.acquire), kde_killswitch.pairing_ms });
}

// ---------------------------------------------------------------- label

/// The bounding box of the pixels of `color` (BGRX, within 12 per
/// channel) in the top `rows` rows of a 4-byte image.
fn colorBox(img: []const u8, w: u32, h: u32, stride: u32, rows: u32, color: [3]u8) ?display.Rect {
    var x0: i32 = std.math.maxInt(i32);
    var y0: i32 = std.math.maxInt(i32);
    var x1: i32 = -1;
    var y1: i32 = -1;
    for (0..@min(rows, h)) |y| for (0..w) |x| {
        const i = y * stride + x * 4;
        if (i + 3 > img.len) break;
        var near = true;
        for (0..3) |c| near = near and @abs(@as(i32, img[i + c]) - @as(i32, color[c])) <= 12;
        if (!near) continue;
        x0 = @min(x0, @as(i32, @intCast(x)));
        y0 = @min(y0, @as(i32, @intCast(y)));
        x1 = @max(x1, @as(i32, @intCast(x)));
        y1 = @max(y1, @as(i32, @intCast(y)));
    };
    if (x1 < 0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0 + 1, .h = y1 - y0 + 1 };
}

/// The label as KWin composes it, this process's windows included.
fn rawTop(t: *T, bus: *dbus.Connection, color: [3]u8) ?display.Rect {
    const l = t.backend.kde.?.currentLayout() orelse return null;
    const img = kde_screenshot.screenOf(t.a, bus, l.monitors[0].name(), false) catch return null;
    return colorBox(img.pixels, img.width, img.height, @intCast(img.stride), 80, color);
}

/// `indicator`: the label of the control state on the overlay layer at the
/// top of the screen, absent from the server's own `screenshot` (A43),
/// a click on it reaching the window below.
fn indicatorControl(t: *T) void {
    const r = t.r;
    const name = "indicator";
    var bus = dbus.Connection.session(t.gpa, t.map, 1000) catch |e| return r.fail(name, "session bus: {t}", .{e});
    defer bus.deinit();
    var p = Proc.start(t.a, t.io, t.map, "canvas", &.{ "--role", "canvas", "--fullscreen" }) orelse return r.fail(name, "the canvas did not start", .{});
    defer p.stop(t.io);
    _ = p.layout(t.a, t.io, 20_000) orelse return r.fail(name, "the canvas did not show", .{});
    t.io.sleep(.fromMilliseconds(500), .awake) catch {};
    // Acting: an action, then the capture within its linger.
    const mv = t.tool("mouse_move", "{\"coordinate\":[100,500]}");
    if (mv.is_error) return r.fail(name, "mouse_move: {s}", .{mv.text});
    var acting: ?display.Rect = null;
    const until = sock.nowNs() + 800 * std.time.ns_per_ms;
    while (acting == null and sock.nowNs() < until) acting = rawTop(t, &bus, kde_label.acting_bg);
    const box = acting orelse return r.fail(name, "no acting label at the top of KWin's composition within 800 ms of an action", .{});
    // A43: the same moment through the server's screenshot.
    _ = t.tool("mouse_move", "{\"coordinate\":[110,500]}");
    const shot = sc.callImage(t.server, t.a, "screenshot", "{\"display\":0}");
    if (shot.is_error) return r.fail(name, "screenshot: {s}", .{shot.text});
    const out = t.server.session.reducer.out;
    const dl = t.backend.displays();
    const m = display.Mapping.of(0, dl[0].rect, t.server.session.long_side);
    if (colorBox(out, m.width, m.height, m.width * 4, 80, kde_label.acting_bg)) |seen| return r.fail(name, "the server's own screenshot shows its label at {d},{d} {d}x{d} (A43 infirmed)", .{ seen.x, seen.y, seen.w, seen.h });
    if (rawTop(t, &bus, kde_label.acting_bg) == null) return r.fail(name, "the label went before the server's screenshot was compared", .{});
    // Click-through: a click on the label's center reaches the canvas.
    p.drain(t.a, t.io);
    const cx = box.x + @divTrunc(box.w, 2);
    const cy = box.y + @divTrunc(box.h, 2);
    const at = m.toScreenshot(cx + dl[0].rect.x, cy + dl[0].rect.y);
    const click = t.tool("left_click", argsOf(t.a, "{{\"coordinate\":[{d},{d}]}}", .{ at[0], at[1] }));
    if (click.is_error) return r.fail(name, "left_click on the label: {s}", .{click.text});
    _ = p.log.wait(t.a, t.io, 2000, Click{ .control = "canvas" }, Click.is) orelse return r.fail(name, "a click on the label at {d},{d} never reached the canvas below", .{ at[0], at[1] });
    // Hidden once the linger ended.
    t.io.sleep(.fromMilliseconds(1500), .awake) catch {};
    if (rawTop(t, &bus, kde_label.acting_bg)) |still| return r.fail(name, "the acting label stayed 1.5 s after the action ({d}x{d})", .{ still.w, still.h });
    // Paused: the shortcut from a second context, then lifted.
    var other = physical.Hand.openSession(t.gpa, t.map) orelse return r.fail(name, "a second EIS context of KWin was refused", .{});
    defer other.close();
    const g0 = sock.nowNs();
    pressShortcut(t, &other);
    _ = t.waitPausedSince(true, 1000, g0) orelse return r.fail(name, "the shortcut did not pause", .{});
    var paused: ?display.Rect = null;
    const until2 = sock.nowNs() + 800 * std.time.ns_per_ms;
    while (paused == null and sock.nowNs() < until2) paused = rawTop(t, &bus, kde_label.paused_bg);
    const pbox = paused orelse return r.fail(name, "no paused label while paused", .{});
    _ = liftPause(t) orelse return r.fail(name, "a QEMU click on the paused label did not lift the pause", .{});
    r.ok(name, "acting label {d}x{d} at {d},{d} on KWin's overlay layer within the action's linger, absent from the server's own screenshot (hide-caller-windows, A43), a click on it reached the canvas below, gone 1.5 s after; paused label {d}x{d} \"{s}\" taking clicks while paused, lifted by a QEMU click on it", .{ box.w, box.h, box.x, box.y, pbox.w, pbox.h, kde_killswitch.click_label });
}

// ---------------------------------------------------------------- system dialog, lock

fn systemDialog(t: *T) void {
    const r = t.r;
    const name = "system-dialog";
    var p = Proc.start(t.a, t.io, t.map, "polkit", &.{ "--app-id", kde_killswitch.polkit_app }) orelse return r.fail(name, "the fixture did not start", .{});
    defer p.stop(t.io);
    _ = openFixture(t, &p, fixture_title) orelse return r.fail(name, "the fixture's window did not show active", .{});
    const want = argsOf(t.a, Linux.system_dialog_text, .{fixture_title});
    var got: gs.Answer = undefined;
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (true) {
        got = t.tool("left_click", "{\"coordinate\":[640,400]}");
        if (got.is_error and std.mem.eql(u8, got.text, want)) break;
        if (sock.nowNs() > until) return r.fail(name, "left_click with the polkit agent's window active: {s}", .{got.text});
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    const typed = t.tool("type", "{\"text\":\"x\"}");
    if (!typed.is_error or !std.mem.eql(u8, typed.text, want)) return r.fail(name, "type: {s}", .{typed.text});
    // A kill switch armed while the dialog is already active hears no
    // activation: it reads the active window when it arms.
    t.backend.stopKillSwitch();
    t.backend.startKillSwitch(&t.server.control, t.rearm);
    const ks = t.backend.kde_kill orelse return r.fail(name, "the kill switch did not start again", .{});
    if (!ks.waitArmed(3000)) return r.fail(name, "the kill switch did not arm again", .{});
    const rearmed = t.tool("left_click", "{\"coordinate\":[640,400]}");
    if (!rearmed.is_error or !std.mem.eql(u8, rearmed.text, want)) return r.fail(name, "left_click right after the kill switch armed with the dialog already active: {s}", .{rearmed.text});
    const Any = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "click") or isEvent(o, "text");
        }
    };
    if (p.log.wait(t.a, t.io, 300, {}, Any.is)) |_| return r.fail(name, "an event reached the dialog", .{});
    p.stop(t.io);
    // The dialog gone, input goes again.
    const after_until = sock.nowNs() + 3 * std.time.ns_per_s;
    while (true) {
        const mv = t.tool("mouse_move", "{\"coordinate\":[600,380]}");
        if (!mv.is_error) break;
        if (sock.nowNs() > after_until) return r.fail(name, "input still refused once the dialog closed: {s}", .{mv.text});
        t.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    r.ok(name, "a window of {s} active: left_click and type refused (\"{s}\"), also right after a kill switch armed with it already active; nothing reached it; closed, input goes again", .{ kde_killswitch.polkit_app, want });
}

/// Last: the test session stays locked.
fn locked(t: *T) void {
    const r = t.r;
    const name = "locked";
    var c = dbus.Connection.session(t.gpa, t.map, 1000) catch |e| return r.fail(name, "session bus: {t}", .{e});
    defer c.deinit();
    // A lock during an action ends it, answered with the lock: never left
    // unanswered as a client's cancellation is (FR-59).
    const Held = struct {
        got: gs.Answer = .{ .text = "", .is_error = true },
        fn run(h: *@This(), tt: *T) void {
            h.got = tt.tool("hold_key", "{\"text\":\"shift\",\"duration\":4}");
        }
    };
    var held: Held = .{};
    const th = std.Thread.spawn(.{}, Held.run, .{ &held, t }) catch |e| return r.fail(name, "thread: {t}", .{e});
    const busy_until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (!t.server.control.busy.load(.acquire) and sock.nowNs() < busy_until) t.io.sleep(.fromMilliseconds(10), .awake) catch {};
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    const lock_t0 = sock.nowNs();
    _ = c.callTyped(t.a, kde_killswitch.saver_name, kde_killswitch.saver_path, saver.Lock, .{}, struct {}, 5000) catch |e| {
        th.join();
        return r.fail(name, "Lock: {t} {s}", .{ e, c.errorText() });
    };
    th.join();
    const held_ms = ms(sock.nowNs() - lock_t0);
    if (!held.got.is_error or !std.mem.eql(u8, held.got.text, Linux.locked_text_kde)) return r.fail(name, "hold_key during the lock: error {}, \"{s}\"", .{ held.got.is_error, held.got.text });
    if (t.server.control.isPaused()) return r.fail(name, "the lock paused the server", .{});
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (!t.backend.kde_kill.?.locked.load(.acquire)) {
        if (sock.nowNs() > until) return r.fail(name, "ActiveChanged never reached the kill switch within 5 s", .{});
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const got = t.tool("left_click", "{\"coordinate\":[640,400]}");
    if (!got.is_error or !std.mem.eql(u8, got.text, Linux.locked_text_kde)) return r.fail(name, "left_click on a locked screen: error {}, \"{s}\", locked {}, paused {}", .{ got.is_error, got.text, t.backend.kde_kill.?.locked.load(.acquire), t.server.control.isPaused() });
    const k = t.tool("key", "{\"text\":\"a\"}");
    if (!k.is_error or !std.mem.eql(u8, k.text, Linux.locked_text_kde)) return r.fail(name, "key on a locked screen: {s}", .{k.text});
    const shot = t.tool("screenshot", "{\"display\":0}");
    if (!shot.is_error or !std.mem.eql(u8, shot.text, Linux.locked_text_kde)) return r.fail(name, "screenshot on a locked screen: {s}", .{shot.text});
    r.ok(name, "org.freedesktop.ScreenSaver.Lock during hold_key: the action answered the lock {d:.1} ms after it, not paused; then left_click, key and screenshot refused (\"{s}\")", .{ held_ms, Linux.locked_text_kde });
}
