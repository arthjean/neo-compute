//! The Chromium and Electron controls of the Linux selftest (US-113), in
//! a `gnome` test session:
//!
//! - `chromium-a11y`: Chrome started by `app_launch` from an entry of the
//!   session's data directory, on the fixture page: the launcher adds
//!   `--force-renderer-accessibility` and `ACCESSIBILITY_ENABLED=1`, and
//!   `ui_tree` shows the page's document and its controls.
//! - `chromium-no-a11y`: Chrome started by the selftest without them, once
//!   the server turned AT-SPI on: its frame has a null child only, and
//!   `ui_tree` says how to get its tree.
//! - `chromium-running`: with that Chrome running, `app_launch` of Chrome
//!   is refused before anything starts, and says why.
//! - `electron-a11y` (A46): Cursor opens a text file through `app_launch`
//!   with its path, and `ui_find` finds its editor holding the file's text.
//!   Without Cursor, skipped with its reason.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const selftest = @import("../selftest.zig");
const gs = @import("../gnome/selftest_gnome.zig");
const sock = @import("../wire/sock.zig");
const launch = @import("launch.zig");
const Linux = @import("../../linux.zig").Linux;
const Report = selftest.Report;
const Server = gs.Server;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const entry_id = "org.neocompute.ChromeFixture";
const entry_name = "Google Chrome (fixture neo-compute)";
const window_title = "Fixture neo-compute (Chrome) - Google Chrome";
const chrome_program = "/usr/bin/google-chrome-stable";
const chrome_flags = "--ozone-platform=wayland --no-first-run --no-default-browser-check --password-store=basic --disable-background-networking --disable-sync --disable-component-update";
const editor_text = "hello from neo-compute";

const T = struct {
    r: *Report,
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    a: Allocator,
    backend: *Linux,
    server: *Server,

    fn tool(t: *T, name: []const u8, json: []const u8) gs.Answer {
        return gs.call(t.server, t.a, name, json);
    }

    fn args(t: *T, comptime f: []const u8, v: anytype) []const u8 {
        return std.fmt.allocPrint(t.a, f, v) catch "";
    }

    /// The first window whose title starts with `prefix`, 20 s at most.
    fn windowStarting(t: *T, prefix: []const u8) ?struct { handle: u64, title: []const u8 } {
        const until = sock.nowNs() + 20 * std.time.ns_per_s;
        while (sock.nowNs() < until) {
            t.backend.clearGap();
            const wins = t.backend.listWindows(t.a, false) catch &.{};
            for (wins) |w| if (std.mem.startsWith(u8, w.title, prefix)) return .{ .handle = w.handle, .title = w.title };
            t.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return null;
    }

    /// A window titled `title` gone, 5 s at most.
    fn waitGone(t: *T, title: []const u8) void {
        const until = sock.nowNs() + 5 * std.time.ns_per_s;
        while (sock.nowNs() < until) {
            t.backend.clearGap();
            const wins = t.backend.listWindows(t.a, false) catch &.{};
            var seen = false;
            for (wins) |w| seen = seen or std.mem.eql(u8, w.title, title);
            if (!seen) return;
            t.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
    }
};

/// The pid after `pid=` in a launch result.
fn pidOf(text: []const u8) ?i32 {
    const at = std.mem.indexOf(u8, text, "pid=") orelse return null;
    var it = std.mem.tokenizeAny(u8, text[at + 4 ..], " \n;");
    return std.fmt.parseInt(i32, it.next() orelse return null, 10) catch null;
}

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (launch.chromiumDir(a, chrome_program) == null) {
        for ([_][]const u8{ "chromium-a11y", "chromium-no-a11y", "chromium-running" }) |n| r.skip(n, "{s} absent, or no resources.pak beside its real path", .{chrome_program});
    }
    const rules = a.dupe(core.policy.Rule, &.{ .{ .exe = "chrome", .level = .full }, .{ .exe = "cursor", .level = .full } }) catch return;
    const pol: core.policy.Policy = .{ .builtin = Linux.policy_rules, .rules = rules };
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    var server: Server = .init(gpa, io, &backend, .{ .policy = &pol });
    defer server.deinit();
    var t: T = .{ .r = r, .gpa = gpa, .io = io, .map = map, .a = a, .backend = &backend, .server = &server };
    if (launch.chromiumDir(a, chrome_program) != null) chromeControls(&t);
    electronControl(&t);
}

fn chromeControls(t: *T) void {
    const r = t.r;
    const data_home = t.map.get("XDG_DATA_HOME") orelse return r.fail("chromium-a11y", "no XDG_DATA_HOME", .{});
    const cache = t.map.get("XDG_CACHE_HOME") orelse return r.fail("chromium-a11y", "no XDG_CACHE_HOME", .{});
    const cwd = std.Io.Dir.cwd();
    var page_buf: [std.fs.max_path_bytes]u8 = undefined;
    const page = page_buf[0 .. cwd.realPathFile(t.io, "tests/linux/pages/fixture.html", &page_buf) catch return r.fail("chromium-a11y", "no fixture page", .{})];
    const apps = std.fs.path.join(t.a, &.{ data_home, "applications" }) catch return;
    cwd.createDirPath(t.io, apps) catch {};
    const profile = std.fs.path.join(t.a, &.{ cache, "nc-chromium-a11y" }) catch return;
    cwd.deleteTree(t.io, profile) catch {};
    const entry = t.args("[Desktop Entry]\nType=Application\nName={s}\nExec={s} --user-data-dir={s} {s} file://{s}\nTerminal=false\n", .{ entry_name, chrome_program, profile, chrome_flags, page });
    cwd.writeFile(t.io, .{ .sub_path = std.fs.path.join(t.a, &.{ apps, entry_id ++ ".desktop" }) catch return, .data = entry }) catch |e| return r.fail("chromium-a11y", "cannot write the entry: {t}", .{e});

    // chromium-a11y
    {
        const name = "chromium-a11y";
        const seen = fakeChromium(t) catch |e| return r.fail(name, "fake Chromium: {t}", .{e});
        if (seen) |why| return r.fail(name, "{s}", .{why});
        const got = t.tool("app_launch", t.args("{{\"name\":\"{s}\",\"observe\":\"none\"}}", .{entry_name}));
        if (got.is_error) return r.fail(name, "app_launch: {s}", .{got.text});
        const pid = pidOf(got.text) orelse return r.fail(name, "no pid in {s}", .{got.text});
        defer {
            _ = linux.kill(pid, linux.SIG.TERM);
            t.waitGone(window_title);
            // The next Chrome opens this profile: this one must have let
            // it go, or that one would join it.
            waitExited(t, pid);
        }
        // Chrome writes its title over its argv and environment: the
        // flag still reads in the joined command line, the variable is
        // proven on the fake Chromium before.
        const cmdline = readFile(t.a, t.io, t.args("/proc/{d}/cmdline", .{pid})) orelse "";
        if (std.mem.indexOf(u8, cmdline, launch.chromium_flag) == null) return r.fail(name, "the started Chrome has no {s} in its command line", .{launch.chromium_flag});
        const h = gs.handleOf(t.backend, t.a, t.io, window_title) orelse return r.fail(name, "Chrome's window did not show", .{});
        // Chromium fills its web tree a moment after the window shows.
        var tree: gs.Answer = .{ .text = "", .is_error = true };
        const until = sock.nowNs() + 10 * std.time.ns_per_s;
        while (sock.nowNs() < until) {
            tree = t.tool("ui_find", t.args("{{\"query\":\"role:button Bouton\",\"window\":\"0x{x}\"}}", .{h}));
            if (!tree.is_error) break;
            t.io.sleep(.fromMilliseconds(250), .awake) catch {};
        }
        if (tree.is_error) return r.fail(name, "no fixture button in Chrome's tree: {s}", .{tree.text});
        const full = t.tool("ui_tree", t.args("{{\"window\":\"0x{x}\"}}", .{h}));
        if (std.mem.indexOf(u8, full.text, "document") == null) return r.fail(name, "no web document in ui_tree: {s}", .{full.text});
        // That Chrome, its crash handlers among its processes, is not one
        // running without accessibility: a second app_launch of it goes.
        const dir = launch.chromiumDir(t.a, chrome_program).?;
        if (launch.browserWithoutA11y(t.a, dir, profile)) return r.fail(name, "a Chrome started with the flag reads as one without accessibility: a second app_launch would be refused", .{});
        r.ok(name, "app_launch gave a program with resources.pak beside it {s} first and {s}; started {s} with the flag, ui_tree shows the fixture page's document and ui_find its button ({s}); no process of it reads as a browser without accessibility", .{ launch.chromium_flag, launch.chromium_env, chrome_program, std.mem.trim(u8, lastLine(tree.text), " ") });
    }

    // chromium-no-a11y, then chromium-running with it open: on the
    // entry's profile, the one a new window of the entry would join.
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(t.a, &.{ chrome_program, t.args("--user-data-dir={s}", .{profile}) }) catch return;
    var flags = std.mem.tokenizeScalar(u8, chrome_flags, ' ');
    while (flags.next()) |f| argv.append(t.a, f) catch return;
    argv.append(t.a, t.args("file://{s}", .{page})) catch return;
    var env = t.map.clone(t.a) catch return;
    _ = env.swapRemove("ACCESSIBILITY_ENABLED");
    var plain = std.process.spawn(t.io, .{ .argv = argv.items, .environ_map = &env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return r.fail("chromium-no-a11y", "Chrome did not start", .{});
    defer {
        plain.kill(t.io);
        t.waitGone(window_title);
    }
    {
        const name = "chromium-no-a11y";
        const h = gs.handleOf(t.backend, t.a, t.io, window_title) orelse return r.fail(name, "Chrome's window did not show", .{});
        t.io.sleep(.fromMilliseconds(2000), .awake) catch {};
        const got = t.tool("ui_tree", t.args("{{\"window\":\"0x{x}\"}}", .{h}));
        if (!std.mem.endsWith(u8, got.text, core.a11y.chromium_no_a11y)) return r.fail(name, "ui_tree of a Chrome started without accessibility: {s}", .{got.text});
        r.ok(name, "Chrome started without the flag after AT-SPI was on: every child of its frame is /org/a11y/atspi/null, ui_tree ends with \"{s}\"", .{core.a11y.chromium_no_a11y});
    }
    {
        const name = "chromium-running";
        const before = gs.handleOf(t.backend, t.a, t.io, window_title);
        const got = t.tool("app_launch", t.args("{{\"name\":\"{s}\",\"observe\":\"none\"}}", .{entry_name}));
        const want = "Chrome (fixture neo-compute) tourne déjà sans accessibilité : la nouvelle fenêtre rejoint ce processus. Ferme Chrome (fixture neo-compute) puis relance-le par app_launch.";
        if (!got.is_error or std.mem.indexOf(u8, got.text, want) == null) return r.fail(name, "app_launch with Chrome open without accessibility: {s}", .{got.text});
        t.io.sleep(.fromMilliseconds(500), .awake) catch {};
        t.backend.clearGap();
        const wins = t.backend.listWindows(t.a, false) catch &.{};
        var count: usize = 0;
        for (wins) |w| count += @intFromBool(std.mem.eql(u8, w.title, window_title));
        if (before == null or count != 1) return r.fail(name, "{d} Chrome windows after the refusal, 1 expected", .{count});
        r.ok(name, "app_launch refused before any start: \"{s}\"", .{want});
    }
}

/// A program the launcher must take for Chromium (`resources.pak` beside
/// it) that writes the arguments and the variable it got, then shows the
/// GTK fixture: proves through `app_launch` and the real launcher what
/// Chrome's rewritten title hides. Null when both came.
fn fakeChromium(t: *T) !?[]const u8 {
    const rt = t.map.get("XDG_RUNTIME_DIR") orelse return "no XDG_RUNTIME_DIR";
    const data_home = t.map.get("XDG_DATA_HOME") orelse return "no XDG_DATA_HOME";
    const cwd = std.Io.Dir.cwd();
    var script_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fixture = script_buf[0..try cwd.realPathFile(t.io, "tests/linux/fixture/gtk_fixture.py", &script_buf)];
    const dir = try std.fs.path.join(t.a, &.{ rt, "nc-fake-chromium" });
    try cwd.createDirPath(t.io, dir);
    try cwd.writeFile(t.io, .{ .sub_path = try std.fs.path.join(t.a, &.{ dir, "resources.pak" }), .data = "" });
    const out = try std.fs.path.join(t.a, &.{ dir, "seen" });
    cwd.deleteFile(t.io, out) catch {};
    const program = try std.fs.path.join(t.a, &.{ dir, "browser" });
    try cwd.writeFile(t.io, .{ .sub_path = program, .flags = .{ .permissions = .executable_file }, .data = t.args(
        \\#!/bin/sh
        \\{{ printf 'arg=%s\n' "$@"; printf 'env=%s\n' "$ACCESSIBILITY_ENABLED"; }} > "{s}.tmp" && mv "{s}.tmp" "{s}"
        \\exec python3 -I "{s}" --app-id org.neocompute.FakeChromium
        \\
    , .{ out, out, out, fixture }) });
    const apps = try std.fs.path.join(t.a, &.{ data_home, "applications" });
    try cwd.createDirPath(t.io, apps);
    try cwd.writeFile(t.io, .{ .sub_path = try std.fs.path.join(t.a, &.{ apps, "org.neocompute.FakeChromium.desktop" }), .data = t.args("[Desktop Entry]\nType=Application\nName=Faux Chromium neo-compute\nExec={s} --first\nTerminal=false\n", .{program}) });
    const got = t.tool("app_launch", "{\"name\":\"Faux Chromium neo-compute\",\"observe\":\"none\"}");
    if (got.is_error) return t.args("app_launch of the fake Chromium: {s}", .{got.text});
    const pid = pidOf(got.text) orelse return t.args("no pid in {s}", .{got.text});
    defer {
        _ = linux.kill(pid, linux.SIG.TERM);
        t.waitGone("Fixture neo-compute");
    }
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    var seen: ?[]const u8 = null;
    while (sock.nowNs() < until) : (t.io.sleep(.fromMilliseconds(50), .awake) catch {}) {
        seen = readFile(t.a, t.io, out);
        if (seen != null) break;
    }
    const text = seen orelse return "the fake Chromium wrote nothing within 5 s";
    const want = "arg=" ++ launch.chromium_flag ++ "\narg=--first\nenv=1\n";
    if (!std.mem.eql(u8, text, want)) return t.args("the fake Chromium got \"{s}\", expected \"{s}\"", .{ text, want });
    return null;
}

fn electronControl(t: *T) void {
    const r = t.r;
    const name = "electron-a11y";
    const cursor = "/usr/share/cursor/cursor";
    if (launch.chromiumDir(t.a, cursor) == null) return r.skip(name, "Cursor absent ({s}, with resources.pak beside it)", .{cursor});
    const config = t.map.get("XDG_CONFIG_HOME") orelse return r.fail(name, "no XDG_CONFIG_HOME", .{});
    const rt = t.map.get("XDG_RUNTIME_DIR") orelse return r.fail(name, "no XDG_RUNTIME_DIR", .{});
    const cwd = std.Io.Dir.cwd();
    // In the test session only: text files open with Cursor.
    cwd.writeFile(t.io, .{ .sub_path = std.fs.path.join(t.a, &.{ config, "mimeapps.list" }) catch return, .data = "[Default Applications]\ntext/plain=cursor.desktop\n" }) catch |e| return r.fail(name, "mimeapps.list: {t}", .{e});
    const file = std.fs.path.join(t.a, &.{ rt, "nc-editor.txt" }) catch return;
    cwd.writeFile(t.io, .{ .sub_path = file, .data = editor_text ++ "\nsecond line\n" }) catch |e| return r.fail(name, "{s}: {t}", .{ file, e });
    const got = t.tool("app_launch", t.args("{{\"path\":\"{s}\",\"observe\":\"none\"}}", .{file}));
    if (got.is_error) return r.fail(name, "app_launch {s}: {s}", .{ file, got.text });
    const pid = pidOf(got.text) orelse return r.fail(name, "no pid in {s}", .{got.text});
    // The product name after the file's changes with Cursor's releases
    // ("nc-editor.txt - Grok Build" from 3.32): the file's name decides.
    const prefix = "nc-editor.txt - ";
    const win = t.windowStarting(prefix) orelse return r.fail(name, "Cursor's window on the file did not show (no title starting with \"{s}\")", .{prefix});
    defer {
        _ = linux.kill(pid, linux.SIG.TERM);
        t.waitGone(win.title);
    }
    const h = win.handle;
    var found: gs.Answer = .{ .text = "", .is_error = true };
    const until = sock.nowNs() + 20 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        found = t.tool("ui_find", t.args("{{\"query\":\"role:edit nc-editor.txt\",\"window\":\"0x{x}\"}}", .{h}));
        if (!found.is_error and std.mem.indexOf(u8, found.text, editor_text) != null) break;
        t.io.sleep(.fromMilliseconds(500), .awake) catch {};
    }
    if (found.is_error or std.mem.indexOf(u8, found.text, editor_text) == null) return r.fail(name, "no editor holding the file's text in Cursor's tree: {s}", .{found.text});
    r.ok(name, "Cursor started by app_launch on a text file, with the flag (resources.pak beside {s}): its editor is in the tree, \"{s}\" (A46)", .{ cursor, std.mem.trim(u8, lastLine(found.text), " ") });
}

/// Process `pid` gone (its executable no longer readable: exited, a
/// zombie included), 5 s at most.
fn waitExited(t: *T, pid: i32) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = std.fmt.allocPrintSentinel(t.a, "/proc/{d}/exe", .{pid}, 0) catch return;
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (sock.nowNs() < until) : (t.io.sleep(.fromMilliseconds(50), .awake) catch {}) {
        if (linux.errno(linux.readlink(link, &buf, buf.len)) != .SUCCESS) return;
    }
}

fn lastLine(text: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, text, "\n");
    const at = std.mem.lastIndexOfScalar(u8, t, '\n') orelse return t;
    return t[at + 1 ..];
}

fn readFile(a: Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var r = f.readerStreaming(io, &buf);
    return r.interface.allocRemaining(a, .limited(1 << 20)) catch null;
}
