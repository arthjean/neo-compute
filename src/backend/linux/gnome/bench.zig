//! Linux bench scenarios (US-115), in a gnome test session of
//! tools/linux-session: `zig build bench` runs the ReleaseFast server's
//! `bench` there, and the server refuses its desktop scenarios anywhere
//! else (`session`). The scenarios keep the Windows names and the absolute
//! budgets of `src/core/bench.zig`; their fixtures are the GTK 4 ones of
//! the selftests and Chrome on bench/pages/reference.html.
//!
//! The first desktop scenario of a process installs the extension for
//! this binary (`setup`) and asks the launcher for a new Shell, which
//! loads it: the extension answers only the binary its `trusted-exe`
//! names (decision 0014).
//!
//! - `capture`: the last ScreenCast frame of display 0 (US-097).
//! - `screenshot`, `window_list`, `ui_tree`, `window_set`, `marks`,
//!   `chrome`: the real tools through the dispatcher, as on Windows.
//!   `screenshot` has the GTK fixture and its password field in front, so
//!   that the mask stage scans a known window; `window_list` tops the
//!   desktop up to 50 windows (`gtk_fixture.py --role many`).
//! - `apps-catalog`, `apps`: the desktop entries' enumeration, then a
//!   match on the cached catalog.
//! - `click` (Linux only): a `left_click` until the full-screen canvas
//!   logs its press, read on CLOCK_MONOTONIC from the fixture's log
//!   (`delivery` stage). It has a reference and no absolute budget.
//! - `bg-act`, `bg-settle`, `bg-capture`: the background mode behind a
//!   full-screen decoy of another process. `bg-act` is `set_value` on the
//!   fixture's entry (a GTK 4 check box has no action: US-087), `bg-settle`
//!   `invoke` on a button whose effect AT-SPI never reports, observed,
//!   under the animated decoy; `bg-capture` `screenshot` of the covered
//!   2560x1440 swatch.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const bench = core.bench;
const timing = core.timing;
const Timings = timing.Timings;
const CountingAllocator = core.counting_allocator.CountingAllocator;
const display = core.display;
const sock = @import("../wire/sock.zig");
const dbus = @import("../wire/dbus.zig");
const shell = @import("shell.zig");
const setup = @import("setup.zig");
const gs = @import("selftest_gnome.zig");
const sc = @import("selftest_capture.zig");
const selftest = @import("../selftest.zig");
const ax = @import("../atspi/selftest_atspi.zig");
const launch = @import("../common/launch.zig");
const Linux = @import("../../linux.zig").Linux;
const Server = gs.Server;
const Proc = sc.Proc;
const argsOf = sc.argsOf;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// What `all` runs under Linux: the scenarios that hold for the Linux
/// backend, the application one (`chrome`) included, since a test session
/// opens it out of the user's sight. The background ones come last, after
/// those that own the foreground.
pub const all = [_][]const u8{ "transport", "diff", "capture", "screenshot", "window_list", "ui_tree", "window_set", "apps-catalog", "apps", "marks", "click", "chrome", "bg-act", "bg-settle", "bg-capture" };

pub const refused = "bench Linux : les scénarios de bureau tournent dans une session isolée, lance zig build bench.";

/// The session the desktop scenarios run in, set by `session`.
var environ: ?*const Environ.Map = null;

/// Why `which` cannot run here, or null; records the session otherwise.
/// `transport` and `diff` touch no desktop and run anywhere.
pub fn session(env: *const Environ.Map, which: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, which, "transport") or std.mem.eql(u8, which, "diff")) return null;
    // A test session of tools/linux-session, never the real one (P5).
    if (env.get("NC_SESSION") == null or std.mem.indexOf(u8, env.get("XDG_RUNTIME_DIR") orelse "", "/nc-") == null) return refused;
    environ = env;
    return null;
}

const fixture_title = "Fixture neo-compute";
const decoy_title = "Leurre neo-compute";
const canvas_title = "Canevas neo-compute";
const swatch_title = "Nuancier neo-compute";
const chrome_program = "/usr/bin/google-chrome-stable";
const chrome_title = "neo-compute reference page";
const page = "bench/pages/reference.html";

fn unsupported(gpa: Allocator, comptime f: []const u8, args: anytype) bench.Outcome {
    return .{ .unsupported = std.fmt.allocPrint(gpa, f, args) catch "unsupported" };
}

// ---------------------------------------------------------------- preparation

const Prepared = enum { not_yet, ready, failed };
var prepared: Prepared = .not_yet;
var prepare_failure: [512]u8 = undefined;
var prepare_failure_len: usize = 0;

/// Installs the extension for this binary and starts a Shell that loads
/// it, once per process: what the selftests' `extension` control does
/// before the others.
fn prepare(gpa: Allocator, io: std.Io, map: *const Environ.Map) ?[]const u8 {
    switch (prepared) {
        .ready => return null,
        .failed => return prepare_failure[0..prepare_failure_len],
        .not_yet => {},
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const why: ?[]const u8 = blk: {
        var out: std.Io.Writer.Allocating = .init(a);
        if (setup.run(gpa, io, map, &out.writer, false) != 0) break :blk argsOf(a, "setup failed: {s}", .{out.written()});
        if (gs.restartShell(a, io, map)) |w| break :blk argsOf(a, "Shell restart: {s}", .{w});
        var bus = dbus.Connection.session(gpa, map, 1000) catch |e| break :blk argsOf(a, "session bus: {t}", .{e});
        defer bus.deinit();
        var owner_buf: [64]u8 = undefined;
        var owner_len: usize = 0;
        var status: shell.Status = .absent;
        const until = sock.nowNs() + 20 * std.time.ns_per_s;
        while (sock.nowNs() < until) {
            status = shell.probe(a, &bus, &owner_buf, &owner_len);
            if (status == .ready) break;
            io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        if (status != .ready) break :blk argsOf(a, "the restarted Shell did not serve the extension within 20 s: {t}", .{status});
        break :blk null;
    };
    if (why) |w| {
        prepare_failure_len = @min(w.len, prepare_failure.len);
        @memcpy(prepare_failure[0..prepare_failure_len], w[0..prepare_failure_len]);
        prepared = .failed;
        return prepare_failure[0..prepare_failure_len];
    }
    std.debug.print("bench: extension installed for this binary, Shell restarted\n", .{});
    prepared = .ready;
    return null;
}

/// The fixtures are Python processes started from the launcher, whose
/// cgroup is the terminal's: the built-in rules put them in `click`.
/// Arthur grants them `full`, as policy.json would, and Chrome too.
var python_buf: [64]u8 = undefined;
var rules: [3]core.policy.Rule = undefined;
var policy: core.policy.Policy = undefined;

fn benchPolicy() *const core.policy.Policy {
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const n = linux.readlink("/usr/bin/python3", &path, path.len);
    const python: []const u8 = if (linux.errno(n) == .SUCCESS) std.fs.path.basename(path[0..n]) else "python3";
    const len = @min(python.len, python_buf.len);
    @memcpy(python_buf[0..len], python[0..len]);
    rules = .{ .{ .exe = python_buf[0..len], .level = .full }, .{ .exe = "python3", .level = .full }, .{ .exe = "chrome", .level = .full } };
    policy = .{ .builtin = Linux.policy_rules, .rules = &rules };
    return &policy;
}

// ---------------------------------------------------------------- fixtures

/// A fixture process and its window.
const Fixture = struct {
    proc: Proc,
    handle: u64,
    title: []const u8,

    fn start(a: Allocator, io: std.Io, map: *const Environ.Map, backend: *Linux, name: []const u8, argv: []const []const u8, title: []const u8) ?Fixture {
        var p = Proc.start(a, io, map, name, argv) orelse return null;
        const h = gs.handleOf(backend, a, io, title) orelse {
            p.stop(io);
            return null;
        };
        return .{ .proc = p, .handle = h, .title = title };
    }

    /// Ends the process and waits for its window to leave the list: the
    /// next scenario finds its own fixture by the same title.
    fn stop(f: *Fixture, a: Allocator, io: std.Io, backend: *Linux) void {
        f.proc.stop(io);
        waitGone(a, io, backend, f.title);
    }
};

fn waitGone(a: Allocator, io: std.Io, backend: *Linux, title: []const u8) void {
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        backend.clearGap();
        const wins = backend.listWindows(a, false) catch &.{};
        const seen = for (wins) |w| {
            if (std.mem.indexOf(u8, w.title, title) != null) break true;
        } else false;
        if (!seen) return;
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
}

/// The window titled `title` as the extension lists it.
fn shellWindow(backend: *Linux, a: Allocator, title: []const u8) ?shell.Window {
    const list = backend.gnome.?.windows(a) orelse return null;
    for (list) |w| if (std.mem.eql(u8, w.title, title)) return w;
    return null;
}

/// Waits until the window titled `title` has the focus.
fn waitFocused(backend: *Linux, a: Allocator, io: std.Io, title: []const u8, ms: u64) bool {
    const until = sock.nowNs() + ms * std.time.ns_per_ms;
    while (sock.nowNs() < until) {
        if (shellWindow(backend, a, title)) |w| if (w.focused) return true;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return false;
}

// ---------------------------------------------------------------- tool scenarios

/// One `tools/call` per iteration through the dispatcher, into a
/// discarding writer; the server's stage timings become the sample. Lines
/// alternate when there are several. Its total is the whole call: the
/// D-Bus round trips to the extension that no stage names count too.
const ToolScenario = struct {
    pub const whole_call = true;
    server: *Server,
    lines: []const []const u8,
    round: usize = 0,
    sink_buf: [64 * 1024]u8 = undefined,
    sink: std.Io.Writer.Discarding = undefined,

    pub fn step(self: *ToolScenario, t: *Timings) !void {
        try self.server.handleMessage(self.lines[self.round % self.lines.len], &self.sink.writer);
        self.round += 1;
        for (0..timing.stage_count) |s| {
            t.ns[s] += self.server.timings.ns[s];
            t.allocs[s] += self.server.timings.allocs[s];
            if (self.server.timings.used[s]) t.used[s] = true;
        }
    }
};

fn toolLine(a: Allocator, tool: []const u8, args: []const u8) []const u8 {
    return argsOf(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ tool, args });
}

/// Each line once through the dispatcher with its answer read, so that a
/// tool that fails is reported instead of timed; then the series.
fn runTool(gpa: Allocator, io: std.Io, counter: *CountingAllocator, server: *Server, a: Allocator, name: []const u8, tool: []const u8, args: []const []const u8, image: bool, iterations: usize) !bench.Outcome {
    const lines = try a.alloc([]const u8, args.len);
    for (args, lines) |arg, *l| {
        const got = if (image) sc.callImage(server, a, tool, arg) else gs.call(server, a, tool, arg);
        if (got.is_error) return unsupported(gpa, "{s}: {s} {s}: {s}", .{ name, tool, arg, got.text });
        l.* = toolLine(a, tool, arg);
    }
    const s = try gpa.create(ToolScenario);
    defer gpa.destroy(s);
    s.* = .{ .server = server, .lines = lines };
    s.sink = .init(&s.sink_buf);
    // Warm the request arena and the image buffers: steady state only.
    for (0..10) |_| {
        var scratch: Timings = .{};
        try s.step(&scratch);
    }
    return bench.measure(gpa, io, s, iterations, counter);
}

/// Runs one Linux scenario. A missing capability, fixture or application
/// is reported as `unsupported` instead of failing.
pub fn run(gpa: Allocator, io: std.Io, counter: *CountingAllocator, name: []const u8, iterations: ?usize) !bench.Outcome {
    const map = environ orelse return unsupported(gpa, "{s}: {s}", .{ name, refused });
    const family = map.get("NC_SESSION") orelse "";
    if (!std.mem.eql(u8, family, "gnome")) return unsupported(gpa, "{s}: the Linux desktop scenarios run in a gnome test session; NC_SESSION is `{s}`", .{ name, family });
    if (prepare(gpa, io, map)) |why| return unsupported(gpa, "{s}: {s}", .{ name, why });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pol = benchPolicy();
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    if (backend.gnome == null or !backend.caps.has(.window_list)) return unsupported(gpa, "{s}: the extension does not serve this server", .{name});
    const background = std.mem.startsWith(u8, name, "bg-");
    var server: Server = .init(counter.allocator(), io, &backend, .{ .policy = pol, .mode = if (background) .background else .a11y });
    defer server.deinit();
    const c: Ctx = .{ .gpa = gpa, .io = io, .counter = counter, .map = map, .a = a, .backend = &backend, .server = &server, .name = name };

    if (std.mem.eql(u8, name, "capture")) return captureScenario(c, iterations orelse 300);
    if (std.mem.eql(u8, name, "screenshot")) return screenshotScenario(c, iterations orelse 200);
    if (std.mem.eql(u8, name, "window_list")) return windowListScenario(c, iterations orelse 200);
    if (std.mem.eql(u8, name, "ui_tree")) return uiTreeScenario(c, iterations orelse 200);
    if (std.mem.eql(u8, name, "window_set")) return windowSetScenario(c, iterations orelse 100);
    if (std.mem.eql(u8, name, "apps-catalog") or std.mem.eql(u8, name, "apps")) return catalogScenario(c, iterations);
    if (std.mem.eql(u8, name, "marks")) return marksScenario(c, iterations orelse 200);
    if (std.mem.eql(u8, name, "click")) return clickScenario(c, iterations orelse 100);
    if (std.mem.eql(u8, name, "chrome")) return chromeScenario(c, iterations orelse 50);
    if (std.mem.eql(u8, name, "bg-act")) return backgroundScenario(c, false, iterations orelse 200);
    if (std.mem.eql(u8, name, "bg-settle")) return backgroundScenario(c, true, iterations orelse 60);
    if (std.mem.eql(u8, name, "bg-capture")) return backgroundCaptureScenario(c, iterations orelse 100);
    return unsupported(gpa, "{s}: not a Linux scenario", .{name});
}

const Ctx = struct {
    gpa: Allocator,
    io: std.Io,
    counter: *CountingAllocator,
    map: *const Environ.Map,
    a: Allocator,
    backend: *Linux,
    server: *Server,
    name: []const u8,

    fn fail(c: Ctx, comptime f: []const u8, args: anytype) bench.Outcome {
        return unsupported(c.gpa, "{s}: " ++ f, .{c.name} ++ args);
    }

    fn fixture(c: Ctx, log: []const u8, argv: []const []const u8, title: []const u8) ?Fixture {
        return Fixture.start(c.a, c.io, c.map, c.backend, log, argv, title);
    }

    fn sleep(c: Ctx, ms: u64) void {
        c.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
    }

    fn handle(c: Ctx, h: u64) []const u8 {
        return argsOf(c.a, "0x{x}", .{h});
    }

    /// The kill switch and the indicator, as the server starts them: real
    /// input goes out only while the kill switch holds the extension's
    /// channel (FR-53).
    fn armKillSwitch(c: Ctx) ?[]const u8 {
        const rearm = c.backend.defaultRearm();
        c.server.options.rearm = rearm;
        c.backend.startIndicator(&c.server.control, rearm);
        c.backend.startKillSwitch(&c.server.control, rearm);
        const ks = c.backend.kill orelse return "the kill switch did not start";
        if (!ks.waitArmed(3000)) return "the kill switch did not subscribe to the extension within 3 s";
        return null;
    }
};

const main_fixture = [_][]const u8{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" };

/// `capture`: the frame of display 0 ScreenCast last gave.
const CaptureScenario = struct {
    io: std.Io,
    backend: *Linux,
    arena: std.heap.ArenaAllocator,

    pub fn step(self: *CaptureScenario, t: *Timings) !void {
        _ = self.arena.reset(.retain_capacity);
        t.start(self.io, .capture);
        defer t.stop(self.io, .capture);
        switch (self.backend.capture(0, self.arena.allocator())) {
            .frame => {},
            .failed => return error.CaptureFailed,
        }
    }
};

fn captureScenario(c: Ctx, iterations: usize) !bench.Outcome {
    // The first capture opens the stream and waits for its first frame.
    var first: ?[]const u8 = null;
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        c.backend.clearGap();
        switch (c.backend.capture(0, c.a)) {
            .frame => {
                first = null;
                break;
            },
            .failed => |msg| first = msg,
        }
        c.sleep(50);
    }
    if (first) |msg| return c.fail("display 0 capture unavailable: {s}", .{msg});
    var s: CaptureScenario = .{ .io = c.io, .backend = c.backend, .arena = .init(c.gpa) };
    defer s.arena.deinit();
    for (0..10) |_| {
        var scratch: Timings = .{};
        try s.step(&scratch);
    }
    return bench.measure(c.gpa, c.io, &s, iterations, c.counter);
}

/// `screenshot` of display 0 with the GTK fixture in front: the mask
/// stage scans the password field of a known window, as the Windows
/// scenario puts a still window with one in the foreground.
fn screenshotScenario(c: Ctx, iterations: usize) !bench.Outcome {
    var fx = c.fixture("bench-screenshot", &main_fixture, fixture_title) orelse return c.fail("the GTK fixture did not show", .{});
    defer fx.stop(c.a, c.io, c.backend);
    _ = c.backend.focusWindow(fx.handle);
    if (!waitFocused(c.backend, c.a, c.io, fixture_title, 3000)) std.debug.print("bench: screenshot: the fixture is not focused, the mask stage scans another window\n", .{});
    return runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "screenshot", &.{"{\"display\":0}"}, true, iterations);
}

fn windowCount(c: Ctx) usize {
    const wins: []const display.WindowInfo = c.backend.listWindows(c.a, false) catch &.{};
    return wins.len;
}

/// `window_list` on a desktop of 50 windows, the count its budget is
/// stated for.
fn windowListScenario(c: Ctx, iterations: usize) !bench.Outcome {
    const want = 50;
    c.backend.clearGap();
    const have = windowCount(c);
    const count = want -| have;
    var many: ?Proc = null;
    defer if (many) |*p| {
        p.stop(c.io);
        waitGone(c.a, c.io, c.backend, "Fenêtre 1 neo-compute");
    };
    if (count > 0) {
        many = Proc.start(c.a, c.io, c.map, "bench-many", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "many", "--count", argsOf(c.a, "{d}", .{count}) }) orelse return c.fail("the many fixture did not start", .{});
        const Many = struct {
            fn is(_: void, o: std.json.ObjectMap) bool {
                return selftest.isEvent(o, "many");
            }
        };
        _ = many.?.log.wait(c.a, c.io, 30_000, {}, Many.is) orelse return c.fail("the many fixture did not map its {d} windows within 30 s", .{count});
    }
    // A window shows in the list once its client drew its first frame.
    var listed: usize = 0;
    const until = sock.nowNs() + 10 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        c.backend.clearGap();
        listed = windowCount(c);
        if (listed >= want) break;
        c.sleep(100);
    }
    if (listed < want) return c.fail("{d} windows listed, the budget is stated for {d}", .{ listed, want });
    std.debug.print("bench: window_list over {d} windows\n", .{listed});
    return runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "window_list", &.{"{}"}, false, iterations);
}

/// `ui_tree` of the GTK fixture: the steady state of an observation, a
/// delta of an unchanged tree.
fn uiTreeScenario(c: Ctx, iterations: usize) !bench.Outcome {
    var fx = c.fixture("bench-ui-tree", &main_fixture, fixture_title) orelse return c.fail("the GTK fixture did not show", .{});
    defer fx.stop(c.a, c.io, c.backend);
    _ = c.backend.focusWindow(fx.handle);
    c.sleep(500);
    const first = gs.call(c.server, c.a, "ui_tree", argsOf(c.a, "{{\"window\":\"{s}\"}}", .{c.handle(fx.handle)}));
    if (first.is_error) return c.fail("ui_tree: {s}", .{first.text});
    std.debug.print("bench: ui_tree of the GTK fixture: {d} lines\n", .{std.mem.count(u8, first.text, "\n") + 1});
    return runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "ui_tree", &.{argsOf(c.a, "{{\"window\":\"{s}\",\"since\":\"last\"}}", .{c.handle(fx.handle)})}, false, iterations);
}

/// `window_set` of the GTK fixture on the two halves of display 0 in turn,
/// without observation. GNOME keeps a window out of the top bar, and the
/// extension waits 30 ms of quiet before it answers a frame the window did
/// not take as asked (US-084): the series asks for the frames the first
/// two calls obtained, which the window takes at once.
fn windowSetScenario(c: Ctx, iterations: usize) !bench.Outcome {
    var fx = c.fixture("bench-window-set", &main_fixture, fixture_title) orelse return c.fail("the GTK fixture did not show", .{});
    defer fx.stop(c.a, c.io, c.backend);
    const displays = c.backend.displays();
    if (displays.len == 0) return c.fail("no display enumerated", .{});
    const m = display.Mapping.of(0, displays[0].rect, display.default_long_side);
    const half = m.width / 2;
    var args: [2][]const u8 = undefined;
    for (&args, 0..) |*l, i| {
        const asked = argsOf(c.a, "{{\"window\":\"{s}\",\"rect\":[{d},0,{d},{d}],\"display\":0,\"observe\":\"none\"}}", .{ c.handle(fx.handle), i * half, half, m.height });
        const t0 = sock.nowNs();
        const got = gs.call(c.server, c.a, "window_set", asked);
        std.debug.print("bench: window_set half {d}: {d:.1} ms: {s}\n", .{ i, gs.ms(sock.nowNs() - t0), got.text });
        if (got.is_error) return c.fail("window_set: {s}", .{got.text});
        const r = obtained(got.text) orelse return c.fail("no frame in {s}", .{got.text});
        l.* = argsOf(c.a, "{{\"window\":\"{s}\",\"rect\":[{d},{d},{d},{d}],\"display\":0,\"observe\":\"none\"}}", .{ c.handle(fx.handle), r[0], r[1], r[2], r[3] });
    }
    for (args) |arg| {
        const got = gs.call(c.server, c.a, "window_set", arg);
        if (std.mem.indexOf(u8, got.text, "rectangle demandé") != null) return c.fail("the window does not take the frame it obtained: {s}", .{got.text});
    }
    return runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "window_set", &args, false, iterations);
}

/// The `@x,y,w,h` frame of a window_set answer.
fn obtained(text: []const u8) ?[4]i32 {
    const at = std.mem.indexOfScalar(u8, text, '@') orelse return null;
    var it = std.mem.tokenizeAny(u8, text[at + 1 ..], ", ");
    var r: [4]i32 = undefined;
    for (&r) |*v| v.* = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    return r;
}

/// `apps-catalog`: one enumeration of the desktop entries per iteration,
/// the very first printed apart. `apps`: a name match on the cached
/// catalog, over names that hit, are ambiguous, mistyped or missing.
const CatalogScenario = struct {
    io: std.Io,
    backend: *Linux,
    arena: std.heap.ArenaAllocator,
    catalog: core.apps.Catalog = .{},
    enumerate: bool,
    round: usize = 0,
    cancel: std.atomic.Value(bool) = .init(false),

    const queries = [_][]const u8{ "calculatrice", "éditeur de texte", "paramètres", "chrome", "calculatrise", "photoshop", "fichiers", "org.gnome.Calculator" };

    pub fn step(self: *CatalogScenario, t: *Timings) !void {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        t.start(self.io, .catalog);
        defer t.stop(self.io, .catalog);
        if (self.enumerate) {
            switch (self.backend.appCatalog(a, &self.cancel)) {
                .ok => {},
                .err => return error.CatalogFailed,
            }
        } else {
            _ = try core.apps.match(a, self.catalog.apps, queries[self.round % queries.len]);
            self.round += 1;
        }
    }
};

fn catalogScenario(c: Ctx, iterations: ?usize) !bench.Outcome {
    const s = try c.gpa.create(CatalogScenario);
    defer c.gpa.destroy(s);
    s.* = .{ .io = c.io, .backend = c.backend, .arena = .init(c.gpa), .enumerate = std.mem.eql(u8, c.name, "apps-catalog") };
    defer s.arena.deinit();
    defer s.catalog.deinit();
    const t0 = sock.nowNs();
    const first = c.backend.appCatalog(s.arena.allocator(), &s.cancel);
    const first_us = (sock.nowNs() - t0) / std.time.ns_per_us;
    switch (first) {
        .err => |msg| return c.fail("desktop entries enumeration failed: {s}", .{msg}),
        .ok => |list| {
            std.debug.print("bench: {s} first enumeration {d}.{d:0>3} ms, {d} entries\n", .{ c.name, first_us / 1000, first_us % 1000, list.len });
            try s.catalog.replace(c.gpa, list, 0);
        },
    }
    return bench.measure(c.gpa, c.io, s, iterations orelse if (s.enumerate) 20 else 2000, c.counter);
}

/// `ui_tree` with marks on the GTK fixture's window: what marks adds is
/// budgeted beyond the screenshot of display 0 plus the witness, the same
/// ui_tree without marks timed before and after the series (US-031).
fn marksScenario(c: Ctx, iterations: usize) !bench.Outcome {
    var fx = c.fixture("bench-marks", &main_fixture, fixture_title) orelse return c.fail("the GTK fixture did not show", .{});
    defer fx.stop(c.a, c.io, c.backend);
    _ = c.backend.focusWindow(fx.handle);
    c.sleep(500);
    const plain = argsOf(c.a, "{{\"window\":\"{s}\",\"marks\":false}}", .{c.handle(fx.handle)});
    const marked = argsOf(c.a, "{{\"window\":\"{s}\",\"marks\":true}}", .{c.handle(fx.handle)});
    const before = try runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "ui_tree", &.{plain}, false, iterations);
    var outcome = try runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "ui_tree", &.{marked}, true, iterations);
    const after = try runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "ui_tree", &.{plain}, false, iterations);
    if (outcome == .ok) if (totalP95(before)) |b| if (totalP95(after)) |aft| {
        outcome.ok.witness_p95_ns = (b + aft) / 2;
    };
    return outcome;
}

fn totalP95(outcome: bench.Outcome) ?u64 {
    return switch (outcome) {
        .ok => |ok| ok.total.p95_ns,
        .unsupported => null,
    };
}

/// `click`: a `left_click` without observation on the full-screen canvas,
/// timed until the canvas logs the press (CLOCK_MONOTONIC on both sides).
/// The points walk a 5 x 4 grid, far apart, so no press counts as part of
/// the click before.
const ClickScenario = struct {
    c: Ctx,
    log: selftest.FixtureLog,
    lines: [20][]const u8,
    round: usize = 0,
    scratch: std.heap.ArenaAllocator,
    sink_buf: [16 * 1024]u8 = undefined,
    sink: std.Io.Writer.Discarding = undefined,

    const Press = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            const control = o.get("control") orelse return false;
            return selftest.isEvent(o, "click") and selftest.num(o.get("button")) == 1 and control == .string and std.mem.eql(u8, control.string, "canvas");
        }
    };

    pub fn step(self: *ClickScenario, t: *Timings) !void {
        _ = self.scratch.reset(.retain_capacity);
        const t0 = sock.nowNs();
        try self.c.server.handleMessage(self.lines[self.round % self.lines.len], &self.sink.writer);
        self.round += 1;
        const ev = self.log.wait(self.scratch.allocator(), self.c.io, 2000, {}, Press.is) orelse return error.ClickNotDelivered;
        const at = selftest.num(ev.get("mono_ns"));
        const got: u64 = if (std.math.isNan(at) or at < @as(f64, @floatFromInt(t0))) 0 else @intFromFloat(at);
        const i = @backingInt(timing.Stage.delivery);
        t.ns[i] = got -| t0;
        t.used[i] = true;
        // GTK counts a press within the double-click time of the previous
        // one, at another point, as a new single click: no pause needed.
    }
};

fn clickScenario(c: Ctx, iterations: usize) !bench.Outcome {
    if (c.armKillSwitch()) |why| return c.fail("{s}", .{why});
    var fx = c.fixture("bench-canvas", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "canvas", "--fullscreen" }, canvas_title) orelse return c.fail("the canvas did not show", .{});
    defer fx.stop(c.a, c.io, c.backend);
    // It takes the focus a moment after it reached full screen.
    if (!waitFocused(c.backend, c.a, c.io, canvas_title, 5000)) return c.fail("the full-screen canvas never took the focus", .{});
    c.sleep(500);
    const displays = c.backend.displays();
    if (displays.len == 0) return c.fail("no display enumerated", .{});
    const m = display.Mapping.of(0, displays[0].rect, display.default_long_side);
    const s = try c.gpa.create(ClickScenario);
    defer c.gpa.destroy(s);
    s.* = .{ .c = c, .log = fx.proc.log, .lines = undefined, .scratch = .init(c.gpa) };
    defer s.scratch.deinit();
    s.sink = .init(&s.sink_buf);
    // Points away from the edges: a corner opens the Overview.
    for (&s.lines, 0..) |*l, i| {
        const x = m.width * (2 * @as(u32, @intCast(i % 5)) + 1) / 10;
        const y = m.height * (2 * @as(u32, @intCast(i / 5)) + 1) / 8;
        l.* = toolLine(c.a, "left_click", argsOf(c.a, "{{\"coordinate\":[{d},{d}],\"observe\":\"none\"}}", .{ x, y }));
    }
    // The first click opens the input session and primes it.
    const first = gs.call(c.server, c.a, "left_click", argsOf(c.a, "{{\"coordinate\":[{d},{d}],\"observe\":\"none\"}}", .{ m.width / 2, m.height / 2 }));
    if (first.is_error) return c.fail("left_click: {s}", .{first.text});
    _ = s.log.wait(c.a, c.io, 2000, {}, ClickScenario.Press.is) orelse return c.fail("the canvas logged no press for the first click", .{});
    for (0..10) |_| {
        var scratch: Timings = .{};
        s.step(&scratch) catch |e| return c.fail("warm-up click: {t}", .{e});
    }
    return bench.measure(c.gpa, c.io, s, iterations, c.counter) catch |e| c.fail("{t}", .{e});
}

/// `chrome`: ui_tree of Chrome on the reference page, with a profile of
/// its own and accessibility on (US-113); the first tree after it shows
/// is timed and printed apart.
fn chromeScenario(c: Ctx, iterations: usize) !bench.Outcome {
    if (launch.chromiumDir(c.a, chrome_program) == null) return c.fail("{s} absent, or without resources.pak beside its real path", .{chrome_program});
    const abs = std.Io.Dir.cwd().realPathFileAlloc(c.io, page, c.a) catch return c.fail("{s} not found: run the bench from the repository root", .{page});
    const cache = c.map.get("XDG_CACHE_HOME") orelse return c.fail("no XDG_CACHE_HOME", .{});
    const profile = argsOf(c.a, "{s}/nc-bench-chrome", .{cache});
    std.Io.Dir.cwd().deleteTree(c.io, profile) catch {};
    // AT-SPI on before Chrome starts (audit 5.2).
    _ = gs.call(c.server, c.a, "ui_tree", "{}");
    var env = try c.map.clone(c.a);
    try env.put("ACCESSIBILITY_ENABLED", "1");
    const argv = [_][]const u8{
        chrome_program,   launch.chromium_flag,         argsOf(c.a, "--user-data-dir={s}", .{profile}), "--ozone-platform=wayland",
        "--no-first-run", "--no-default-browser-check", "--password-store=basic",                       "--disable-background-networking",
        "--disable-sync", "--disable-component-update", "--window-size=1000,760",                       argsOf(c.a, "file://{s}", .{abs}),
    };
    // Started as the selftests start their fixtures (P10: the bench
    // creates no process of its own).
    var chrome = Proc.startQuiet(c.a, c.io, &env, "bench-chrome", &argv) orelse return c.fail("Chrome did not start", .{});
    defer {
        chrome.stop(c.io);
        waitGone(c.a, c.io, c.backend, chrome_title);
    }
    var h: ?u64 = null;
    const until = sock.nowNs() + 20 * std.time.ns_per_s;
    while (h == null and sock.nowNs() < until) {
        c.backend.clearGap();
        const wins: []const display.WindowInfo = c.backend.listWindows(c.a, false) catch &.{};
        for (wins) |w| if (std.mem.indexOf(u8, w.title, chrome_title) != null) {
            h = w.handle;
        };
        if (h == null) c.sleep(100);
    }
    const handle = h orelse return c.fail("Chrome's window did not show within 20 s", .{});
    _ = c.backend.focusWindow(handle);
    // Let the page render and its tree build.
    c.sleep(1500);
    const args = argsOf(c.a, "{{\"window\":\"{s}\"}}", .{c.handle(handle)});
    const t0 = sock.nowNs();
    const first = gs.call(c.server, c.a, "ui_tree", args);
    const first_us = (sock.nowNs() - t0) / std.time.ns_per_us;
    if (first.is_error) return c.fail("ui_tree: {s}", .{first.text});
    std.debug.print("bench: chrome first ui_tree {d}.{d:0>3} ms, {d} lines\n", .{ first_us / 1000, first_us % 1000, std.mem.count(u8, first.text, "\n") + 1 });
    const outcome = try runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "ui_tree", &.{args}, false, iterations);
    const last = gs.call(c.server, c.a, "ui_tree", args);
    std.debug.print("bench: chrome ui_tree after {d} snapshots: {d} lines\n", .{ iterations + 11, std.mem.count(u8, last.text, "\n") + 1 });
    return outcome;
}

/// A full-screen decoy of another process over `target`, holding the
/// focus as the user's window.
fn coverWith(c: Ctx, target: *const Fixture, animate: bool) ?Fixture {
    const argv: []const []const u8 = if (animate)
        &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen", "--animate" }
    else
        &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen" };
    var decoy = c.fixture("bench-decoy", argv, decoy_title) orelse return null;
    _ = c.backend.focusWindow(decoy.handle);
    if (!waitFocused(c.backend, c.a, c.io, decoy_title, 5000)) {
        decoy.stop(c.a, c.io, c.backend);
        return null;
    }
    // Settled once the target reads as covered.
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        const tree = gs.call(c.server, c.a, "ui_tree", argsOf(c.a, "{{\"window\":\"{s}\"}}", .{c.handle(target.handle)}));
        if (!tree.is_error and std.mem.indexOf(u8, std.mem.sliceTo(tree.text, '\n'), "{occluded}") != null) return decoy;
        c.sleep(100);
    }
    decoy.stop(c.a, c.io, c.backend);
    return null;
}

/// A series is valid only behind the decoy: an action that took the
/// focus would have been timed in another regime.
fn stillBehind(c: Ctx, outcome: bench.Outcome) bench.Outcome {
    const w = shellWindow(c.backend, c.a, decoy_title) orelse return c.fail("the decoy's window is gone", .{});
    if (!w.focused) return c.fail("the focus left the decoy during the series", .{});
    return outcome;
}

/// `bg-act` and `bg-settle` (US-048 on Windows) on the GTK fixture
/// covered by the decoy, through a `--mode background` server. `bg-act`:
/// `set_value` on the entry, without observation, so without settling.
/// `bg-settle`: `invoke` on the button "Bouton", an action
/// whose effect AT-SPI never reports, observed with the default delta
/// while the decoy repaints at every frame; its `settle` stage is the
/// wait on the target's change events.
fn backgroundScenario(c: Ctx, settling: bool, iterations: usize) !bench.Outcome {
    if (c.armKillSwitch()) |why| return c.fail("{s}", .{why});
    var target = c.fixture("bench-bg-target", &main_fixture, fixture_title) orelse return c.fail("the GTK fixture did not show", .{});
    defer target.stop(c.a, c.io, c.backend);
    var decoy = coverWith(c, &target, settling) orelse return c.fail("the decoy did not cover the fixture with the focus", .{});
    defer decoy.stop(c.a, c.io, c.backend);
    const args: []const []const u8 = if (settling) blk: {
        const button = ax.idIn(c.server, c.a, target.handle, "role:button Bouton", "button", "Bouton") orelse return c.fail("no id for the button", .{});
        break :blk &.{argsOf(c.a, "{{\"id\":\"{s}\",\"action\":\"invoke\"}}", .{button})};
    } else blk: {
        const entry = ax.idIn(c.server, c.a, target.handle, "role:edit Texte", "edit", "Texte") orelse return c.fail("no id for the entry", .{});
        const list = try c.a.alloc([]const u8, 2);
        for (list, 0..) |*l, i| l.* = argsOf(c.a, "{{\"id\":\"{s}\",\"action\":\"set_value\",\"value\":\"bench-{d}\",\"observe\":\"none\"}}", .{ entry, i });
        break :blk list;
    };
    const outcome = try runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "ui_act", args, false, iterations);
    return stillBehind(c, outcome);
}

/// `bg-capture` (US-061 on Windows, US-103): `screenshot` of the covered
/// 2560x1440 swatch, larger than the display, through a `--mode
/// background` server: the window's ScreenCast stream, the password scan
/// of that window, the reduction and the JPEG.
fn backgroundCaptureScenario(c: Ctx, iterations: usize) !bench.Outcome {
    if (c.armKillSwitch()) |why| return c.fail("{s}", .{why});
    var swatch = c.fixture("bench-bg-swatch", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "swatch", "--min-size", "2560x1440" }, swatch_title) orelse return c.fail("the swatch did not show", .{});
    defer swatch.stop(c.a, c.io, c.backend);
    _ = swatch.proc.log.wait(c.a, c.io, 10_000, @as(usize, 0), sc.isDrawn);
    var decoy = coverWith(c, &swatch, false) orelse return c.fail("the decoy did not cover the swatch with the focus", .{});
    defer decoy.stop(c.a, c.io, c.backend);
    const sw = shellWindow(c.backend, c.a, swatch_title) orelse return c.fail("no swatch window", .{});
    if (sw.frame.w < 2560 or sw.frame.h < 1440) return c.fail("Mutter shrank the swatch to {d}x{d}", .{ sw.frame.w, sw.frame.h });
    const outcome = try runTool(c.gpa, c.io, c.counter, c.server, c.a, c.name, "screenshot", &.{argsOf(c.a, "{{\"window\":\"{s}\"}}", .{c.handle(swatch.handle)})}, true, iterations);
    return stillBehind(c, outcome);
}
