//! The EP-023 controls of `neo-compute selftest` under GNOME: AT-SPI read,
//! acted on and watched through the dispatcher, against the GTK 4 fixture
//! and the Chrome page of tests/linux.
//!
//! - `ui`: `ui_tree` of the fixture under 50 ms p95 over 20 calls and of
//!   the page under 120 ms, each control there with its role; how the
//!   window was linked to its root (A33).
//! - `ui-find`: each control found by its name and by its role.
//! - `ui-act`: invoke, set_value on a field and on the slider, select, and
//!   scroll on the list's 30th entry, each effect read in the fixture's log;
//!   check on a GTK 4 box and set_value on a Chromium field refused without
//!   sending; a GTK 4 drop-down's SelectChild contradicted.
//! - `ui-find-wait`: `ui_find` with `wait_ms` answers < 100 ms after the
//!   awaited element appears.
//! - `password-mask`: s3cret in both password fields, in no output, no
//!   audit line, no bullet and no length; Peek refused.
//! - `ui-coords` (A32): 20 controls of the fixture at scales 1, 1.5 and 2,
//!   each centre in its control, each edge within 1 px.
//! - `ui-hung`: an application stopped by SIGSTOP gives `{partial:
//!   timeout}` in < 250 ms while the fixture still reads in 50 ms p95.
//! - `ui-find-cpu`: a page with 1,386 additions and removals in 10 s keeps
//!   the server under 5 % of a core during a wait of `ui_find`.

const std = @import("std");
const core = @import("core");
const display = core.display;
const sock = @import("../wire/sock.zig");
const dbus = @import("../wire/dbus.zig");
const selftest = @import("../selftest.zig");
const gs = @import("../gnome/selftest_gnome.zig");
const displays = @import("../gnome/displays.zig");
const shell = @import("../gnome/shell.zig");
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
const percentile = gs.percentile;

const fixture_title = "Fixture neo-compute";
const decoy_title = "Leurre neo-compute";
const page_title = "Fixture neo-compute (Chrome)";
const churn_title = "Churn neo-compute (Chrome)";

/// A fixture process and its log.
const Proc = struct {
    child: std.process.Child,
    log: FixtureLog,
    running: bool = true,

    fn start(a: Allocator, io: std.Io, map: *const Environ.Map, name: []const u8, argv: []const []const u8) ?Proc {
        var e = map.clone(a) catch return null;
        const path = std.fmt.allocPrint(a, "{s}/nc-selftest-atspi-{s}.log", .{ map.get("XDG_RUNTIME_DIR").?, name }) catch return null;
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        e.put("NC_FIXTURE_LOG", path) catch return null;
        const child = std.process.spawn(io, .{ .argv = argv, .environ_map = &e, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return null;
        return .{ .child = child, .log = .{ .path = path } };
    }

    fn stop(p: *Proc, io: std.Io) void {
        if (!p.running) return;
        p.running = false;
        _ = std.os.linux.kill(p.child.id.?, std.os.linux.SIG.CONT);
        p.child.kill(io);
    }

    fn signal(p: *Proc, sig: std.os.linux.SIG) void {
        _ = std.os.linux.kill(p.child.id.?, sig);
    }
};

/// The handle of the first window whose title starts with `prefix`,
/// waiting up to 30 s.
pub fn handleStarting(backend: *Linux, a: Allocator, io: std.Io, prefix: []const u8) ?u64 {
    const deadline = sock.nowNs() + 30 * std.time.ns_per_s;
    while (sock.nowNs() < deadline) {
        backend.clearGap();
        const wins = backend.listWindows(a, false) catch &.{};
        for (wins) |w| if (std.mem.startsWith(u8, w.title, prefix)) return w.handle;
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return null;
}

/// One line of a tree or a search: its id, role, name and rectangle.
pub const Line = struct { id: []const u8, role: []const u8, name: []const u8, rect: [4]i32, text: []const u8 };

pub fn parseLine(raw: []const u8) ?Line {
    const s = std.mem.trimStart(u8, raw, " ");
    const sp = std.mem.indexOfScalar(u8, s, ' ') orelse return null;
    const id = s[0..sp];
    if (id.len < 2 or id[0] != 'e') return null;
    const rest = s[sp + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    const role = rest[0..sp2];
    if (sp2 + 1 >= rest.len or rest[sp2 + 1] != '"') return null;
    const q = rest[sp2 + 2 ..];
    const end = std.mem.indexOfScalar(u8, q, '"') orelse return null;
    const name = q[0..end];
    const at = std.mem.lastIndexOf(u8, s, " @") orelse return null;
    var it = std.mem.splitScalar(u8, s[at + 2 ..], ',');
    var rect: [4]i32 = undefined;
    for (&rect) |*v| v.* = std.fmt.parseInt(i32, std.mem.trim(u8, it.next() orelse return null, " \n"), 10) catch return null;
    return .{ .id = id, .role = role, .name = name, .rect = rect, .text = s };
}

/// The first line of `text` with `role` and exactly `name`.
pub fn lineOf(text: []const u8, role: []const u8, name: []const u8) ?Line {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = parseLine(raw) orelse continue;
        if (std.mem.eql(u8, l.role, role) and std.mem.eql(u8, l.name, name)) return l;
    }
    return null;
}

const Want = struct { role: []const u8, name: []const u8 };

/// The controls of the GTK 4 fixture as AT-SPI names them (labelled-by).
const gtk_controls = [_]Want{
    .{ .role = "button", .name = "Bouton" },
    .{ .role = "checkbox", .name = "Case" },
    .{ .role = "edit", .name = "Texte" },
    .{ .role = "edit", .name = "Mot de passe" },
    .{ .role = "slider", .name = "Curseur" },
    .{ .role = "list", .name = "Liste" },
    .{ .role = "combobox", .name = "Liste déroulante" },
    .{ .role = "edit", .name = "Zone de texte" },
    .{ .role = "button", .name = "Ajouter" },
};

/// The controls of the Chrome page.
const page_controls = [_]Want{
    .{ .role = "button", .name = "Bouton" },
    .{ .role = "checkbox", .name = "Case" },
    .{ .role = "edit", .name = "Texte" },
    .{ .role = "edit", .name = "Mot de passe" },
    .{ .role = "slider", .name = "Curseur" },
    .{ .role = "list", .name = "Liste" },
    .{ .role = "combobox", .name = "Liste déroulante" },
    .{ .role = "edit", .name = "Zone de texte" },
};

fn argsOf(a: Allocator, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(a, f, args) catch "{}";
}

/// Times 20 `ui_tree` calls of `handle`; the last text and the p50/p95.
fn timeTrees(server: *Server, a: Allocator, handle: u64) struct { text: []const u8, p50: u64, p95: u64, err: bool } {
    var lat: [20]u64 = undefined;
    var last: gs.Answer = .{ .text = "", .is_error = true };
    const args = argsOf(a, "{{\"window\":\"0x{x}\"}}", .{handle});
    for (&lat) |*l| {
        const t0 = sock.nowNs();
        last = call(server, a, "ui_tree", args);
        l.* = sock.nowNs() - t0;
        if (last.is_error) break;
    }
    std.mem.sort(u64, &lat, {}, std.sort.asc(u64));
    return .{ .text = last.text, .p50 = percentile(&lat, 50), .p95 = percentile(&lat, 95), .err = last.is_error };
}

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = Proc.start(a, io, map, "gtk", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py" }) orelse return r.fail("ui", "the GTK fixture did not start", .{});
    defer fx.stop(io);
    var page = Proc.start(a, io, map, "chrome", &.{ "python3", "-I", "tests/linux/fixture/chrome_fixture.py" });
    defer if (page) |*p| p.stop(io);
    const audit_dir = std.fmt.allocPrint(a, "{s}/nc-selftest-audit", .{map.get("XDG_RUNTIME_DIR").?}) catch return;
    std.Io.Dir.cwd().deleteTree(io, audit_dir) catch {};
    var log = core.audit.Audit.open(io, audit_dir) catch |e| return r.fail("ui", "audit folder: {t}", .{e});
    defer log.deinit();
    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    var server: Server = .init(gpa, io, &backend, .{ .audit = &log });
    defer server.deinit();

    const gtk = gs.handleOf(&backend, a, io, fixture_title) orelse return r.fail("ui", "no fixture window within 20 s", .{});
    const Layout = struct {
        fn any(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "layout");
        }
    };
    _ = fx.log.wait(a, io, 20_000, {}, Layout.any) orelse return r.fail("ui", "the fixture wrote no layout within 20 s", .{});
    const chrome: ?u64 = if (page != null) handleStarting(&backend, a, io, page_title) else null;
    if (chrome) |h| {
        // Chromium fills its web tree a moment after the window shows.
        const deadline = sock.nowNs() + 20 * std.time.ns_per_s;
        while (sock.nowNs() < deadline) {
            const got = call(&server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{h}));
            if (!got.is_error and lineOf(got.text, "edit", "Mot de passe") != null) break;
            io.sleep(.fromMilliseconds(200), .awake) catch {};
        }
    }

    uiControl(r, &server, &backend, a, gtk, chrome);
    findControl(r, &server, a, gtk, chrome);
    actControl(r, &server, a, io, &fx, gtk, if (page) |*p| p else null, chrome);
    waitControl(r, &server, a, io, &fx, gtk);
    passwordControl(r, &server, a, io, &fx, gtk, if (page) |*p| p else null, chrome, audit_dir);
    hungControl(r, &server, &backend, a, io, map, gtk);
    if (page) |*p| p.stop(io);
    cpuControl(r, &server, &backend, a, io, map);
    coordsControl(r, &server, &backend, a, io, map, &fx, gtk);
}

fn uiControl(r: *Report, server: *Server, backend: *Linux, a: Allocator, gtk: u64, chrome: ?u64) void {
    const g = timeTrees(server, a, gtk);
    if (g.err) return r.fail("ui", "ui_tree of the fixture: {s}", .{g.text});
    for (gtk_controls) |w| if (lineOf(g.text, w.role, w.name) == null)
        return r.fail("ui", "the fixture's tree lacks {s} \"{s}\":\n{s}", .{ w.role, w.name, g.text });
    if (g.p95 >= 50 * std.time.ns_per_ms) return r.fail("ui", "fixture p95 {d:.1} ms over 20 calls, budget 50 ms", .{ms(g.p95)});
    const by = backend.linkedBy(gtk);
    const h = chrome orelse return r.fail("ui", "no Chrome window: install google-chrome or chromium", .{});
    const c = timeTrees(server, a, h);
    if (c.err) return r.fail("ui", "ui_tree of the page: {s}", .{c.text});
    for (page_controls) |w| if (lineOf(c.text, w.role, w.name) == null)
        return r.fail("ui", "the page's tree lacks {s} \"{s}\":\n{s}", .{ w.role, w.name, c.text });
    if (c.p95 >= 120 * std.time.ns_per_ms) return r.fail("ui", "page p95 {d:.1} ms over 20 calls, budget 120 ms", .{ms(c.p95)});
    r.ok("ui", "fixture {d} controls p50 {d:.1} ms p95 {d:.1} ms (budget 50); page {d} controls p50 {d:.1} ms p95 {d:.1} ms (budget 120); fixture linked by {s}, page by {s} (A33)", .{
        gtk_controls.len, ms(g.p50), ms(g.p95), page_controls.len, ms(c.p50), ms(c.p95), linkText(by), linkText(backend.linkedBy(h)),
    });
}

fn linkText(by: ?@import("access.zig").LinkedBy) []const u8 {
    return if (by) |b| switch (b) {
        .mutter => "Mutter's a11y-dbus-name and a11y-object-path",
        .title => "pid and frame title",
    } else "nothing";
}

fn findControl(r: *Report, server: *Server, a: Allocator, gtk: u64, chrome: ?u64) void {
    const Case = struct { handle: u64, list: []const Want, what: []const u8 };
    var cases: [2]Case = .{ .{ .handle = gtk, .list = &gtk_controls, .what = "fixture" }, undefined };
    var n: usize = 1;
    if (chrome) |h| {
        cases[1] = .{ .handle = h, .list = &page_controls, .what = "page" };
        n = 2;
    }
    var found: usize = 0;
    for (cases[0..n]) |cs| for (cs.list) |w| {
        const by_name = call(server, a, "ui_find", argsOf(a, "{{\"query\":\"\\\"{s}\\\"\",\"window\":\"0x{x}\"}}", .{ w.name, cs.handle }));
        if (by_name.is_error or lineOf(by_name.text, w.role, w.name) == null)
            return r.fail("ui-find", "{s}: \"{s}\" by name does not give {s} \"{s}\": {s}", .{ cs.what, w.name, w.role, w.name, by_name.text });
        // The role and the name: Chrome's window holds 71 buttons, past the
        // 20 lines a search shows.
        const by_role = call(server, a, "ui_find", argsOf(a, "{{\"query\":\"role:{s} \\\"{s}\\\"\",\"window\":\"0x{x}\"}}", .{ w.role, w.name, cs.handle }));
        if (by_role.is_error or lineOf(by_role.text, w.role, w.name) == null)
            return r.fail("ui-find", "{s}: role:{s} does not give \"{s}\": {s}", .{ cs.what, w.role, w.name, by_role.text });
        found += 1;
    };
    if (chrome == null) return r.fail("ui-find", "no Chrome window", .{});
    r.ok("ui-find", "{d} controls of the fixture and the page, each by its name and by its role", .{found});
}

/// `ui_act` on the element `id` with `rest` (more JSON fields).
pub fn act(server: *Server, a: Allocator, id: []const u8, action: []const u8, rest: []const u8) gs.Answer {
    return call(server, a, "ui_act", argsOf(a, "{{\"id\":\"{s}\",\"action\":\"{s}\",\"observe\":\"none\"{s}}}", .{ id, action, rest }));
}

pub fn idIn(server: *Server, a: Allocator, handle: u64, query: []const u8, role: []const u8, name: []const u8) ?[]const u8 {
    const got = call(server, a, "ui_find", argsOf(a, "{{\"query\":\"{s}\",\"window\":\"0x{x}\"}}", .{ query, handle }));
    if (got.is_error) return null;
    return (lineOf(got.text, role, name) orelse return null).id;
}

const Ev = struct {
    control: []const u8,
    event: []const u8,
    fn is(w: Ev, o: std.json.ObjectMap) bool {
        const c = o.get("control") orelse return false;
        return isEvent(o, w.event) and c == .string and std.mem.eql(u8, c.string, w.control);
    }
};

fn actControl(r: *Report, server: *Server, a: Allocator, io: std.Io, fx: *Proc, gtk: u64, page: ?*Proc, chrome: ?u64) void {
    const name = "ui-act";
    _ = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    // invoke: its effect is the click the fixture logs; the core reads
    // no state of a button back (US-055).
    const button = idIn(server, a, gtk, "role:button Bouton", "button", "Bouton") orelse return r.fail(name, "no button id", .{});
    const inv = act(server, a, button, "invoke", "");
    if (inv.is_error) return r.fail(name, "invoke: {s}", .{inv.text});
    _ = fx.log.wait(a, io, 2000, Ev{ .control = "button", .event = "activate" }, Ev.is) orelse return r.fail(name, "invoke sent, the fixture logged no activation: {s}", .{inv.text});

    const entry = idIn(server, a, gtk, "role:edit Texte", "edit", "Texte") orelse return r.fail(name, "no entry id", .{});
    const sv = act(server, a, entry, "set_value", ",\"value\":\"bonjour\"");
    if (sv.is_error or std.mem.indexOf(u8, sv.text, "vérifié") == null) return r.fail(name, "set_value on the entry: {s}", .{sv.text});
    const Text = struct {
        fn is(want: []const u8, o: std.json.ObjectMap) bool {
            const v = o.get("value") orelse return false;
            return Ev.is(.{ .control = "entry", .event = "text" }, o) and v == .string and std.mem.eql(u8, v.string, want);
        }
    };
    _ = fx.log.wait(a, io, 2000, @as([]const u8, "bonjour"), Text.is) orelse return r.fail(name, "set_value: the entry never held the text", .{});
    // Observed, the action settles on the fixture's AT-SPI events, not on
    // the screen nor on the re-read floor alone (US-088).
    const obs = call(server, a, "ui_act", argsOf(a, "{{\"id\":\"{s}\",\"action\":\"set_value\",\"value\":\"bonsoir\",\"observe\":\"delta\"}}", .{entry}));
    if (obs.is_error or std.mem.indexOf(u8, obs.text, "settled in") == null or std.mem.indexOf(u8, obs.text, core.a11y.reread_note) != null)
        return r.fail(name, "set_value observed: {s}", .{obs.text});
    _ = fx.log.wait(a, io, 2000, @as([]const u8, "bonsoir"), Text.is) orelse return r.fail(name, "set_value observed: the entry never held the text", .{});
    const settled = std.mem.sliceTo(obs.text[std.mem.indexOf(u8, obs.text, "settled in").?..], '\n');

    const slider = idIn(server, a, gtk, "role:slider", "slider", "Curseur") orelse return r.fail(name, "no slider id", .{});
    const sr = act(server, a, slider, "set_value", ",\"value\":\"42\"");
    if (sr.is_error or std.mem.indexOf(u8, sr.text, "vérifié") == null) return r.fail(name, "set_value on the slider: {s}", .{sr.text});
    const Num = struct {
        fn is(want: f64, o: std.json.ObjectMap) bool {
            return Ev.is(.{ .control = "slider", .event = "value" }, o) and num(o.get("value")) == want;
        }
    };
    _ = fx.log.wait(a, io, 2000, @as(f64, 42), Num.is) orelse return r.fail(name, "set_value: the slider never reached 42", .{});

    const list = idIn(server, a, gtk, "role:list Liste", "list", "Liste") orelse return r.fail(name, "no list id", .{});
    const sel = act(server, a, list, "select", ",\"value\":\"Entrée 3\"");
    if (sel.is_error or std.mem.indexOf(u8, sel.text, "vérifié") == null) return r.fail(name, "select Entrée 3: {s}", .{sel.text});
    const Row = struct {
        fn is(want: f64, o: std.json.ObjectMap) bool {
            return Ev.is(.{ .control = "list", .event = "value" }, o) and num(o.get("value")) == want;
        }
    };
    _ = fx.log.wait(a, io, 2000, @as(f64, 2), Row.is) orelse return r.fail(name, "select: the list never selected its third row", .{});

    // The 30th entry lies below the list's view: scrolled through the scroll
    // pane's bar, GTK 4 having no ScrollTo (audit 5.2).
    const last = idIn(server, a, gtk, "\\\"Entrée 30\\\"", "text", "Entrée 30") orelse return r.fail(name, "no id for Entrée 30", .{});
    const sc = act(server, a, last, "scroll", ",\"value\":\"down 3\"");
    if (sc.is_error or std.mem.indexOf(u8, sc.text, "vérifié") == null) return r.fail(name, "scroll on Entrée 30: {s}", .{sc.text});
    _ = fx.log.wait(a, io, 2000, Ev{ .control = "list", .event = "scroll" }, Ev.is) orelse return r.fail(name, "scroll: the list never moved", .{});
    const into = act(server, a, last, "scroll_into_view", "");
    if (into.is_error) return r.fail(name, "scroll_into_view on Entrée 30: {s}", .{into.text});

    // check on a GTK 4 box: no AT-SPI action, nothing sent.
    const box = idIn(server, a, gtk, "role:checkbox", "checkbox", "Case") orelse return r.fail(name, "no checkbox id", .{});
    const ck = act(server, a, box, "check", "");
    const want_ck = "n'expose aucune action AT-SPI (GTK 4) : impossible de le cocher sans entrée. En mode a11y, clique-le avec left_click.";
    if (!ck.is_error or std.mem.indexOf(u8, ck.text, want_ck) == null) return r.fail(name, "check on the GTK 4 box: {s}", .{ck.text});
    if (fx.log.wait(a, io, 300, Ev{ .control = "checkbox", .event = "value" }, Ev.is) != null) return r.fail(name, "check refused, yet the box changed", .{});

    // A GTK 4 drop-down: its open list takes SelectChild without selecting.
    const dd = idIn(server, a, gtk, "role:button \\\"Liste déroulante\\\"", "button", "Liste déroulante") orelse return r.fail(name, "no drop-down button id", .{});
    const open = act(server, a, dd, "invoke", "");
    if (open.is_error) return r.fail(name, "drop-down open: {s}", .{open.text});
    io.sleep(.fromMilliseconds(400), .awake) catch {};
    const pop = call(server, a, "ui_find", argsOf(a, "{{\"query\":\"role:list\",\"window\":\"0x{x}\"}}", .{gtk}));
    var popup: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, pop.text, '\n');
    while (it.next()) |raw| if (parseLine(raw)) |l| if (std.mem.eql(u8, l.role, "list") and !std.mem.eql(u8, l.name, "Liste")) {
        popup = l.id;
    };
    const pl = popup orelse return r.fail(name, "the drop-down's list is not in the tree once open: {s}", .{pop.text});
    const ds = act(server, a, pl, "select", ",\"value\":\"Trois\"");
    if (std.mem.indexOf(u8, ds.text, "contredit") == null) return r.fail(name, "select Trois in the open drop-down: {s}", .{ds.text});
    // Closed by the fixture itself (SIGUSR1): no key reaches it here.
    fx.signal(.USR1);
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    const Shut = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return Ev.is(.{ .control = "dropdown", .event = "value" }, o);
        }
    };
    if (fx.log.wait(a, io, 300, {}, Shut.is)) |o| return r.fail(name, "the drop-down changed its value to {d} after a contradicted select", .{num(o.get("value"))});

    // set_value on a Chromium web field: no EditableText, nothing sent.
    const h = chrome orelse return r.fail(name, "no Chrome window", .{});
    _ = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{h}));
    const web = idIn(server, a, h, "role:edit Texte", "edit", "Texte") orelse return r.fail(name, "no id for the page's entry", .{});
    const ws = act(server, a, web, "set_value", ",\"value\":\"bonjour\"");
    const want_ws = "n'accepte pas d'écriture AT-SPI (Chromium) : tape le texte avec type après l'avoir cliqué.";
    if (!ws.is_error or std.mem.indexOf(u8, ws.text, want_ws) == null) return r.fail(name, "set_value on the web field: {s}", .{ws.text});
    if (page) |p| if (p.log.wait(a, io, 300, Ev{ .control = "entry", .event = "text" }, Ev.is) != null) return r.fail(name, "set_value refused, yet the web field changed", .{});
    r.ok(name, "invoke delivered and logged; set_value entry and slider, select Entrée 3, scroll on Entrée 30 each verified and logged; set_value observed {s} on events; check on a GTK 4 box and set_value on a web field refused, nothing logged; SelectChild in a GTK 4 drop-down contradicted", .{settled});
}

fn waitControl(r: *Report, server: *Server, a: Allocator, io: std.Io, fx: *Proc, gtk: u64) void {
    const name = "ui-find-wait";
    const add = idIn(server, a, gtk, "role:button Ajouter", "button", "Ajouter") orelse return r.fail(name, "no id for Ajouter", .{});
    const got = act(server, a, add, "invoke", "");
    if (got.is_error) return r.fail(name, "invoke Ajouter: {s}", .{got.text});
    const found = call(server, a, "ui_find", argsOf(a, "{{\"query\":\"\\\"Apparu\\\"\",\"window\":\"0x{x}\",\"wait_ms\":5000}}", .{gtk}));
    const t1 = sock.nowNs();
    if (found.is_error or lineOf(found.text, "button", "Apparu") == null) return r.fail(name, "ui_find wait_ms: {s}", .{found.text});
    const Appeared = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return isEvent(o, "appeared");
        }
    };
    const ev = fx.log.wait(a, io, 2000, {}, Appeared.is) orelse return r.fail(name, "the fixture logged no appearance", .{});
    const at: u64 = @intFromFloat(num(ev.get("mono_ns")));
    const late = if (t1 > at) t1 - at else 0;
    if (late >= 100 * std.time.ns_per_ms) return r.fail(name, "found {d:.1} ms after the element appeared, budget 100 ms", .{ms(late)});
    r.ok(name, "\"Apparu\" found {d:.1} ms after it appeared (budget 100 ms): {s}", .{ ms(late), std.mem.sliceTo(found.text, '\n') });
}

fn passwordControl(r: *Report, server: *Server, a: Allocator, io: std.Io, fx: *Proc, gtk: u64, page: ?*Proc, chrome: ?u64, audit_dir: []const u8) void {
    const name = "password-mask";
    _ = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    const field = idIn(server, a, gtk, "role:edit \\\"Mot de passe\\\"", "edit", "Mot de passe") orelse return r.fail(name, "no id for the password field", .{});
    const before = (lineOf(call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{gtk})).text, "edit", "Mot de passe") orelse return r.fail(name, "no password line", .{})).text;
    const sv = act(server, a, field, "set_value", ",\"value\":\"s3cret\"");
    if (sv.is_error) return r.fail(name, "set_value s3cret: {s}", .{sv.text});
    const Six = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return Ev.is(.{ .control = "password", .event = "text" }, o) and num(o.get("length")) == 6;
        }
    };
    _ = fx.log.wait(a, io, 2000, {}, Six.is) orelse return r.fail(name, "the GTK field never held 6 characters", .{});
    // Peek shows the secret: invoking its icon is refused.
    const peek_icon = idIn(server, a, gtk, "\\\"Show Text\\\"", "image", "Show Text");
    const peek = if (peek_icon) |id| act(server, a, id, "invoke", "") else gs.Answer{ .text = "no Show Text icon", .is_error = false };
    if (!peek.is_error or std.mem.indexOf(u8, peek.text, "Action Peek refusée : elle affiche le mot de passe en clair.") == null)
        return r.fail(name, "invoke on the Peek icon: {s}", .{peek.text});
    var outputs: std.ArrayList([]const u8) = .empty;
    const tree = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
    const after = (lineOf(tree.text, "edit", "Mot de passe") orelse return r.fail(name, "no password line after", .{})).text;
    // The same line whatever the field holds: no length shows.
    if (!std.mem.eql(u8, rectless(before), rectless(after))) return r.fail(name, "the password line changed with its content: `{s}` then `{s}`", .{ before, after });
    outputs.append(a, tree.text) catch return;
    outputs.append(a, call(server, a, "ui_find", argsOf(a, "{{\"query\":\"\\\"Mot de passe\\\"\",\"window\":\"0x{x}\"}}", .{gtk})).text) catch return;
    // A search by the secret finds nothing (its answer repeats the query).
    const by_value = call(server, a, "ui_find", argsOf(a, "{{\"query\":\"value:s3cret\",\"window\":\"0x{x}\"}}", .{gtk}));
    var by_lines = std.mem.splitScalar(u8, by_value.text, '\n');
    while (by_lines.next()) |l| if (parseLine(l) != null) return r.fail(name, "value:s3cret matched: {s}", .{by_value.text});
    outputs.append(a, call(server, a, "ui_find", argsOf(a, "{{\"query\":\"id:{s}\"}}", .{field})).text) catch return;
    if (chrome) |h| {
        _ = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{h}));
        const fill = idIn(server, a, h, "\\\"Remplir le mot de passe\\\"", "button", "Remplir le mot de passe") orelse return r.fail(name, "no fill button in the page", .{});
        const f = act(server, a, fill, "invoke", "");
        if (f.is_error) return r.fail(name, "fill the page's field: {s}", .{f.text});
        if (page) |p| _ = p.log.wait(a, io, 3000, {}, Six.is) orelse return r.fail(name, "the page's field never held 6 characters", .{});
        io.sleep(.fromMilliseconds(100), .awake) catch {};
        outputs.append(a, call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{h})).text) catch return;
        outputs.append(a, call(server, a, "ui_find", argsOf(a, "{{\"query\":\"\\\"Mot de passe\\\"\",\"window\":\"0x{x}\"}}", .{h})).text) catch return;
    } else return r.fail(name, "no Chrome window", .{});
    const audit_path = std.fs.path.join(a, &.{ audit_dir, "audit.jsonl" }) catch return;
    const audit = std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(16 << 20)) catch "";
    if (audit.len == 0) return r.fail(name, "no audit line written", .{});
    outputs.append(a, audit) catch return;
    for (outputs.items, 0..) |o, i| {
        if (std.mem.indexOf(u8, o, "s3cret") != null) return r.fail(name, "output {d} holds s3cret", .{i});
        // GTK's bullet (U+25CF) and Chromium's: one per character.
        for ([_][]const u8{ "●", "••••", "******" }) |bullet| if (std.mem.indexOf(u8, o, bullet) != null) return r.fail(name, "output {d} holds a bullet run `{s}`", .{ i, bullet });
        if (std.mem.indexOf(u8, o, "\"text_len\":6") != null or std.mem.indexOf(u8, o, "length") != null) return r.fail(name, "output {d} tells the length", .{i});
    }
    r.ok(name, "s3cret in the GTK and the Chrome password fields: absent from {d} outputs and the audit, no bullet, the field's line unchanged by its content (`{s}`); Peek refused", .{ outputs.items.len - 1, rectless(after) });
}

/// A line without its id and rectangle.
fn rectless(line: []const u8) []const u8 {
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return line;
    const at = std.mem.lastIndexOf(u8, line, " @") orelse line.len;
    return line[sp + 1 .. at];
}

fn hungControl(r: *Report, server: *Server, backend: *Linux, a: Allocator, io: std.Io, map: *const Environ.Map, gtk: u64) void {
    const name = "ui-hung";
    var decoy = Proc.start(a, io, map, "decoy", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--app-id", "org.neocompute.Decoy" }) orelse return r.fail(name, "the decoy did not start", .{});
    defer decoy.stop(io);
    const h = gs.handleOf(backend, a, io, decoy_title) orelse return r.fail(name, "no decoy window", .{});
    io.sleep(.fromMilliseconds(500), .awake) catch {};
    const first = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{h}));
    if (first.is_error) return r.fail(name, "ui_tree of the decoy: {s}", .{first.text});
    decoy.signal(.STOP);
    defer decoy.signal(.CONT);
    const t0 = sock.nowNs();
    const stopped = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{h}));
    const took = sock.nowNs() - t0;
    if (std.mem.indexOf(u8, stopped.text, "{partial: timeout}") == null) return r.fail(name, "ui_tree of the stopped decoy: {s}", .{stopped.text});
    if (took >= 250 * std.time.ns_per_ms) return r.fail(name, "partial tree after {d:.1} ms, budget 250 ms", .{ms(took)});
    const g = timeTrees(server, a, gtk);
    if (g.err) return r.fail(name, "ui_tree of the fixture meanwhile: {s}", .{g.text});
    if (g.p95 >= 50 * std.time.ns_per_ms) return r.fail(name, "fixture p95 {d:.1} ms while the decoy is stopped, budget 50 ms", .{ms(g.p95)});
    r.ok(name, "stopped decoy: {{partial: timeout}} in {d:.1} ms (budget 250); fixture meanwhile p50 {d:.1} ms p95 {d:.1} ms (budget 50)", .{ ms(took), ms(g.p50), ms(g.p95) });
}

fn cpuNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.PROCESS_CPUTIME_ID, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn cpuControl(r: *Report, server: *Server, backend: *Linux, a: Allocator, io: std.Io, map: *const Environ.Map) void {
    const name = "ui-find-cpu";
    var churn = Proc.start(a, io, map, "churn", &.{ "python3", "-I", "tests/linux/fixture/chrome_fixture.py", "--page", "tests/linux/pages/churn.html" }) orelse return r.fail(name, "Chrome did not start", .{});
    defer churn.stop(io);
    const h = handleStarting(backend, a, io, churn_title) orelse return r.fail(name, "no churn window", .{});
    io.sleep(.fromMilliseconds(1500), .awake) catch {};
    _ = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{h}));
    const ax = backend.access orelse return r.fail(name, "no accessibility bus", .{});
    const events0 = ax.events.total.load(.monotonic);
    const cpu0 = cpuNs();
    const t0 = sock.nowNs();
    const got = call(server, a, "ui_find", argsOf(a, "{{\"query\":\"\\\"Introuvable\\\"\",\"window\":\"0x{x}\",\"wait_ms\":10000}}", .{h}));
    const wall = sock.nowNs() - t0;
    const cpu = cpuNs() - cpu0;
    const events = ax.events.total.load(.monotonic) - events0;
    if (!got.is_error) return r.fail(name, "ui_find found what the page never shows: {s}", .{got.text});
    const share = @as(f64, @floatFromInt(cpu)) / @as(f64, @floatFromInt(wall)) * 100;
    if (events < 1000) return r.fail(name, "the page sent {d} events in {d:.1} s: not the churn of audit 5.2", .{ events, ms(wall) / 1000 });
    if (share >= 5) return r.fail(name, "{d:.2} % of a core over {d:.1} s with {d} events, budget 5 %", .{ share, ms(wall) / 1000, events });
    r.ok(name, "{d:.2} % of a core over {d:.1} s of ui_find wait_ms on a page that sent {d} events (budget 5 %)", .{ share, ms(wall) / 1000, events });
}

/// The fixture's targets of `ui-coords`: a label by its text, or a control
/// by its layout name, with the line ui_tree gives it.
const Target = struct { layout: []const u8, role: []const u8, name: []const u8 };
const targets = [_]Target{
    .{ .layout = "label:Bouton", .role = "text", .name = "Bouton" },
    .{ .layout = "label:Case", .role = "text", .name = "Case" },
    .{ .layout = "label:Texte", .role = "text", .name = "Texte" },
    .{ .layout = "label:Mot de passe", .role = "text", .name = "Mot de passe" },
    .{ .layout = "label:Curseur", .role = "text", .name = "Curseur" },
    .{ .layout = "label:Liste", .role = "text", .name = "Liste" },
    .{ .layout = "label:Liste déroulante", .role = "text", .name = "Liste déroulante" },
    .{ .layout = "label:Zone de texte", .role = "text", .name = "Zone de texte" },
    .{ .layout = "label:Glisser-déposer", .role = "text", .name = "Glisser-déposer" },
    .{ .layout = "label:Survol", .role = "text", .name = "Survol" },
    .{ .layout = "label:Apparition", .role = "text", .name = "Apparition" },
    .{ .layout = "label:Canevas", .role = "text", .name = "Canevas" },
    .{ .layout = "button", .role = "button", .name = "Bouton" },
    .{ .layout = "checkbox", .role = "checkbox", .name = "Case" },
    .{ .layout = "entry", .role = "edit", .name = "Texte" },
    .{ .layout = "password", .role = "edit", .name = "Mot de passe" },
    .{ .layout = "slider", .role = "slider", .name = "Curseur" },
    .{ .layout = "dropdown", .role = "combobox", .name = "Liste déroulante" },
    .{ .layout = "add", .role = "button", .name = "Ajouter" },
    .{ .layout = "list", .role = "pane", .name = "" },
};

/// The line of `t` in a search: the list's scroll pane (no name) is the
/// pane that reports a scroll position.
fn paneOrLine(text: []const u8, t: Target) ?Line {
    if (t.name.len > 0) return lineOf(text, t.role, t.name);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = parseLine(raw) orelse continue;
        if (std.mem.eql(u8, l.role, t.role) and std.mem.indexOf(u8, l.text, "scroll=") != null) return l;
    }
    return null;
}

fn coordsControl(r: *Report, server: *Server, backend: *Linux, a: Allocator, io: std.Io, map: *const Environ.Map, fx: *Proc, gtk: u64) void {
    const name = "ui-coords";
    var bus = dbus.Connection.session(backend.gpa, map, 1000) catch |e| return r.fail(name, "session bus: {t}", .{e});
    defer bus.deinit();
    defer displays.applyScale(a, &bus, 1) catch {};
    var seen: [3][]const u8 = undefined;
    for ([_]f64{ 1, 1.5, 2 }, 0..) |scale, si| {
        displays.applyScale(a, &bus, scale) catch |e| return r.fail(name, "scale {d}: {t} {s}", .{ scale, e, bus.errorText() });
        // The backend reads the new layout, the window settles, and the
        // fixture writes its layout again if its size changed.
        const deadline = sock.nowNs() + 3 * std.time.ns_per_s;
        while (sock.nowNs() < deadline) {
            backend.clearGap();
            if (backend.displays().len == 1 and backend.displayInfo(0).dpi == @as(u32, @intFromFloat(@round(96 * scale)))) break;
            io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
        io.sleep(.fromMilliseconds(800), .awake) catch {};
        var layout: ?std.json.ObjectMap = null;
        const Any = struct {
            fn is(_: void, o: std.json.ObjectMap) bool {
                return isEvent(o, "layout");
            }
        };
        while (fx.log.wait(a, io, 50, {}, Any.is)) |l| layout = l;
        if (layout == null) {
            // Unchanged since the last one: read it again from the start.
            var all: FixtureLog = .{ .path = fx.log.path };
            while (all.wait(a, io, 50, {}, Any.is)) |l| layout = l;
        }
        const lay = (layout orelse return r.fail(name, "no fixture layout", .{})).get("controls").?.object;
        const g = &backend.gnome.?;
        const wins = g.windows(a) orelse return r.fail(name, "no window list", .{});
        var buf_box: ?shell.Box = null;
        for (wins) |w| if (std.mem.eql(u8, w.title, fixture_title)) {
            buf_box = w.buffer;
        };
        const buffer = buf_box orelse return r.fail(name, "the fixture's window is gone", .{});
        const tree = call(server, a, "ui_tree", argsOf(a, "{{\"window\":\"0x{x}\"}}", .{gtk}));
        if (tree.is_error) return r.fail(name, "ui_tree: {s}", .{tree.text});
        const dl = backend.displays();
        const m = display.Mapping.of(0, dl[0].rect, display.default_long_side);
        var worst: i32 = 0;
        var checked: usize = 0;
        for (targets) |t| {
            const v = lay.get(t.layout) orelse return r.fail(name, "scale {d}: the layout lacks {s}", .{ scale, t.layout });
            const lr = v.array.items;
            const lx = @as(f64, @floatFromInt(buffer.x)) + num(lr[0]);
            const ly = @as(f64, @floatFromInt(buffer.y)) + num(lr[1]);
            const want_phys = g.physical(.{ .x = @intFromFloat(@round(lx)), .y = @intFromFloat(@round(ly)), .w = @intFromFloat(@round(num(lr[2]))), .h = @intFromFloat(@round(num(lr[3]))) });
            const want = m.rectToScreenshot(want_phys);
            // Searched one by one: at scale 2 the window is larger than the
            // display, and ui_tree prunes what lies below its edge.
            const query = if (t.name.len == 0) argsOf(a, "role:{s}", .{t.role}) else argsOf(a, "role:{s} \\\"{s}\\\"", .{ t.role, t.name });
            const found = call(server, a, "ui_find", argsOf(a, "{{\"query\":\"{s}\",\"window\":\"0x{x}\"}}", .{ query, gtk }));
            const line = paneOrLine(found.text, t) orelse return r.fail(name, "scale {d}: no {s} \"{s}\": {s}", .{ scale, t.role, t.name, found.text });
            const got = line.rect;
            const cx = got[0] + @divTrunc(got[2], 2);
            const cy = got[1] + @divTrunc(got[3], 2);
            if (cx < want.x or cy < want.y or cx >= want.x + want.w or cy >= want.y + want.h)
                return r.fail(name, "scale {d}: {s} centre ({d},{d}) outside its control {d},{d},{d},{d} (got {d},{d},{d},{d})", .{ scale, t.layout, cx, cy, want.x, want.y, want.w, want.h, got[0], got[1], got[2], got[3] });
            for ([_]i32{ got[0] - want.x, got[1] - want.y, got[2] - want.w, got[3] - want.h }) |d| worst = @max(worst, @as(i32, @intCast(@abs(d))));
            checked += 1;
        }
        if (checked < 20) return r.fail(name, "scale {d}: {d} of the 20 controls checked", .{ scale, checked });
        if (worst > 1) return r.fail(name, "scale {d}: a rectangle is {d} px off its control", .{ scale, worst });
        seen[si] = std.fmt.allocPrint(a, "scale {d}: 20 centres in, worst edge {d} px", .{ scale, worst }) catch "";
    }
    r.ok(name, "{s}; {s}; {s} (A32: frame origin plus WINDOW coordinates)", .{ seen[0], seen[1], seen[2] });
}
