//! The US-099 and US-124 controls of `neo-compute selftest` under GNOME,
//! through the dispatcher and the launcher this process created at start:
//!
//! - `apps-catalog`: the desktop entries the control writes into the
//!   session's private `$XDG_DATA_HOME/applications`, listed or hidden by
//!   `NoDisplay`, `Hidden`, `OnlyShowIn`, `NotShowIn` and `TryExec`; the
//!   whole catalog under the `apps-catalog` budget (300 ms p95) and a
//!   lookup in the cached catalog under the `apps` budget (1 ms p95).
//! - `app-launch`: `app_launch` of the GTK fixture's entry, its window in
//!   `window_list`, its parent the launcher and the launcher's this
//!   process, no scope on the test session's bus so its identity comes
//!   from `/proc/<pid>/exe`; the `Terminal=true` and unknown field code
//!   refusals in the PRD's words; three requests that break the protocol
//!   refused by the launcher without a process.
//! - `open-path`: a `.txt` of the private `HOME` opened by GNOME Text
//!   Editor (its window title names the file); an executable bit, a
//!   `.desktop`, an ELF named `.txt` and a type without application
//!   refused.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const selftest = @import("../selftest.zig");
const gs = @import("../gnome/selftest_gnome.zig");
const sock = @import("../wire/sock.zig");
const launch = @import("launch.zig");
const desktop = @import("desktop.zig");
const proc = @import("proc.zig");
const Linux = @import("../../linux.zig").Linux;
const Report = selftest.Report;
const Server = gs.Server;
const call = gs.call;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const fixture_id = "org.neocompute.Launched";
const fixture_name = "Fixture neo-compute lancée";

/// Entries of the catalog control: `listed` says whether GNOME's catalog
/// shows them.
const Written = struct { id: []const u8, text: []const u8, listed: bool };

fn entries(a: Allocator, fixture_script: []const u8) ![]const Written {
    return a.dupe(Written, &.{
        .{ .id = fixture_id ++ ".desktop", .listed = true, .text = try std.fmt.allocPrint(a,
            \\[Desktop Entry]
            \\Type=Application
            \\Name={s}
            \\Exec=python3 -I "{s}" --app-id {s}
            \\Terminal=false
            \\
        , .{ fixture_name, fixture_script, fixture_id }) },
        .{ .id = "org.neocompute.Console.desktop", .listed = true, .text = "[Desktop Entry]\nType=Application\nName=Console neo-compute\nExec=python3 -I -c pass\nTerminal=true\n" },
        .{ .id = "org.neocompute.BadCode.desktop", .listed = true, .text = "[Desktop Entry]\nType=Application\nName=Code neo-compute\nExec=python3 %z\n" },
        .{ .id = "org.neocompute.NoDisplay.desktop", .listed = false, .text = "[Desktop Entry]\nType=Application\nName=Discret neo-compute\nExec=python3\nNoDisplay=true\n" },
        .{ .id = "org.neocompute.Hidden.desktop", .listed = false, .text = "[Desktop Entry]\nType=Application\nName=Caché neo-compute\nExec=python3\nHidden=true\n" },
        .{ .id = "org.neocompute.KdeOnly.desktop", .listed = false, .text = "[Desktop Entry]\nType=Application\nName=KDE neo-compute\nExec=python3\nOnlyShowIn=KDE;\n" },
        .{ .id = "org.neocompute.NotGnome.desktop", .listed = false, .text = "[Desktop Entry]\nType=Application\nName=Pas GNOME neo-compute\nExec=python3\nNotShowIn=GNOME;\n" },
        .{ .id = "org.neocompute.TryExec.desktop", .listed = false, .text = "[Desktop Entry]\nType=Application\nName=Absent neo-compute\nExec=python3\nTryExec=neo-compute-absent-program\n" },
    });
}

fn percentile(sorted: []const u64, p: usize) u64 {
    return sorted[@min(sorted.len - 1, (sorted.len * p + 99) / 100 - 1)];
}

pub fn controls(r: *Report, gpa: Allocator, io: std.Io, map: *const Environ.Map, real_session: bool) void {
    // The control writes entries into the session's data folder: Arthur's
    // own is never touched.
    if (real_session) {
        for ([_][]const u8{ "apps-catalog", "app-launch", "open-path" }) |name| r.skip(name, "real session: the entries and fixtures stay in test sessions", .{});
        return;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const data_home = map.get("XDG_DATA_HOME") orelse return r.fail("apps-catalog", "no XDG_DATA_HOME in the test session", .{});
    const apps_dir = std.fs.path.join(a, &.{ data_home, "applications" }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, apps_dir) catch |e| return r.fail("apps-catalog", "cannot create {s}: {t}", .{ apps_dir, e });
    var script_buf: [std.fs.max_path_bytes]u8 = undefined;
    const script = script_buf[0 .. cwd.realPathFile(io, "tests/linux/fixture/gtk_fixture.py", &script_buf) catch |e| return r.fail("apps-catalog", "gtk_fixture.py: {t}", .{e})];
    const written = entries(a, script) catch return;
    for (written) |w| cwd.writeFile(io, .{ .sub_path = std.fs.path.join(a, &.{ apps_dir, w.id }) catch return, .data = w.text }) catch |e|
        return r.fail("apps-catalog", "cannot write {s}: {t}", .{ w.id, e });
    defer for (written) |w| cwd.deleteFile(io, std.fs.path.join(a, &.{ apps_dir, w.id }) catch continue) catch {};

    var backend: Linux = .initSession(gpa, io, map);
    defer backend.deinit();
    const pol: core.policy.Policy = .{ .builtin = Linux.policy_rules };
    var server: Server = .init(gpa, io, &backend, .{ .policy = &pol });
    defer server.deinit();

    catalogControl(r, gpa, a, &backend, &server, written);
    launchControl(r, a, io, &backend, &server);
    openControl(r, a, io, map, &backend, &server);
}

fn catalogControl(r: *Report, gpa: Allocator, a: Allocator, backend: *Linux, server: *Server, written: []const Written) void {
    var cancel = std.atomic.Value(bool).init(false);
    var lat: [20]u64 = undefined;
    var listed: []const core.apps.App = &.{};
    for (&lat) |*l| {
        var call_arena: std.heap.ArenaAllocator = .init(gpa);
        defer call_arena.deinit();
        const t0 = sock.nowNs();
        const got = backend.appCatalog(call_arena.allocator(), &cancel);
        l.* = sock.nowNs() - t0;
        const list = switch (got) {
            .ok => |list| list,
            .err => |e| return r.fail("apps-catalog", "appCatalog: {s}", .{e}),
        };
        if (listed.len == 0) {
            const copy = a.alloc(core.apps.App, list.len) catch return;
            for (list, copy) |src, *dst| dst.* = .{ .name = a.dupe(u8, src.name) catch return, .aumid = a.dupe(u8, src.aumid) catch return, .packaged = false, .exe = if (src.exe) |e| a.dupe(u8, e) catch return else null };
            listed = copy;
        }
    }
    for (written) |w| {
        const id = w.id[0 .. w.id.len - ".desktop".len];
        const found = for (listed) |app| {
            if (std.mem.eql(u8, app.aumid, id)) break true;
        } else false;
        if (found != w.listed) return r.fail("apps-catalog", "{s} {s} the catalog", .{ w.id, if (found) "is in" else "is missing from" });
    }
    const fixture = for (listed) |app| {
        if (std.mem.eql(u8, app.aumid, fixture_id)) break app;
    } else unreachable;
    if (!std.mem.startsWith(u8, fixture.exe orelse "", "python3")) return r.fail("apps-catalog", "the fixture's executable is {?s}, not python3", .{fixture.exe});
    std.mem.sort(u64, &lat, {}, std.sort.asc(u64));
    const catalog_p95 = percentile(&lat, 95);
    // The lookup app_launch runs on the cached catalog (US-028).
    server.session.catalog.replace(gpa, listed, 0) catch return;
    var look: [200]u64 = undefined;
    for (&look) |*l| {
        var call_arena: std.heap.ArenaAllocator = .init(gpa);
        defer call_arena.deinit();
        const t0 = sock.nowNs();
        const m = core.apps.match(call_arena.allocator(), server.session.catalog.apps, "fixture neo-compute lancee") catch return;
        l.* = sock.nowNs() - t0;
        if (m != .found or !std.mem.eql(u8, m.found.aumid, fixture_id)) return r.fail("apps-catalog", "the lookup of the fixture found {t}", .{m});
    }
    std.mem.sort(u64, &look, {}, std.sort.asc(u64));
    const look_p95 = percentile(&look, 95);
    if (catalog_p95 > 300 * std.time.ns_per_ms) return r.fail("apps-catalog", "catalog p95 {d:.1} ms over the 300 ms budget", .{gs.ms(catalog_p95)});
    if (look_p95 > std.time.ns_per_ms) return r.fail("apps-catalog", "cached lookup p95 {d:.3} ms over the 1 ms budget", .{gs.ms(look_p95)});
    r.ok("apps-catalog", "{d} applications listed, NoDisplay, Hidden, OnlyShowIn=KDE, NotShowIn=GNOME and a missing TryExec hidden; catalog p50 {d:.1} ms p95 {d:.1} ms over 20 (budget 300); cached lookup p50 {d:.3} ms p95 {d:.3} ms over 200 (budget 1)", .{
        listed.len, gs.ms(percentile(&lat, 50)), gs.ms(catalog_p95), gs.ms(percentile(&look, 50)), gs.ms(look_p95),
    });
}

/// The handle, title and pid of the first line of an `app_launch` result:
/// `0x<handle> "<title>" <exe> pid=<pid>`.
const Launched = struct { handle: u64, title: []const u8, pid: u32 };

fn parseLaunched(text: []const u8) ?Launched {
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (!std.mem.startsWith(u8, line, "0x")) return null;
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const handle = std.fmt.parseInt(u64, line[2..sp], 16) catch return null;
    const q1 = std.mem.indexOfScalar(u8, line, '"') orelse return null;
    const q2 = std.mem.indexOfScalarPos(u8, line, q1 + 1, '"') orelse return null;
    const at = std.mem.lastIndexOf(u8, line, " pid=") orelse return null;
    const pid = std.fmt.parseInt(u32, line[at + " pid=".len ..], 10) catch return null;
    return .{ .handle = handle, .title = line[q1 + 1 .. q2], .pid = pid };
}

/// The children of `pid` (`/proc/<pid>/task/<pid>/children`).
fn children(a: Allocator, pid: u32) []const u8 {
    const path = std.fmt.allocPrintSentinel(a, "/proc/{d}/task/{d}/children", .{ pid, pid }, 0) catch return "";
    return proc.readRegular(a, path) orelse "";
}

fn launchControl(r: *Report, a: Allocator, io: std.Io, backend: *Linux, server: *Server) void {
    const launcher = launch.launcherPid() orelse return r.fail("app-launch", "no launcher: main creates it before any thread", .{});
    const self_pid: u32 = @intCast(linux.getpid());
    if (proc.parentOf(a, io, launcher) != self_pid) return r.fail("app-launch", "the launcher {d} is not a child of this process {d}", .{ launcher, self_pid });
    const got = call(server, a, "app_launch", "{\"name\":\"" ++ fixture_name ++ "\",\"observe\":\"none\"}");
    if (got.is_error) return r.fail("app-launch", "app_launch: {s}", .{got.text});
    const l = parseLaunched(got.text) orelse return r.fail("app-launch", "unreadable result: {s}", .{got.text});
    defer _ = proc.terminate(l.pid);
    const parent = proc.parentOf(a, io, l.pid) orelse return r.fail("app-launch", "pid {d} is gone", .{l.pid});
    if (parent != launcher) return r.fail("app-launch", "pid {d} has parent {d}, not the launcher {d}", .{ l.pid, parent, launcher });
    const wins = call(server, a, "window_list", "{}");
    const listed = std.mem.indexOf(u8, wins.text, std.fmt.allocPrint(a, "0x{x}", .{l.handle}) catch return) != null;
    if (wins.is_error or !listed) return r.fail("app-launch", "window 0x{x} not in window_list: {s}", .{ l.handle, wins.text });
    // No systemd manager on the test session's bus: no scope, the launcher's
    // cgroup, and the policy's names from /proc/<pid>/exe alone.
    const cgroup_path = std.fmt.allocPrintSentinel(a, "/proc/{d}/cgroup", .{l.pid}, 0) catch return;
    const cgroup = proc.readRegular(a, cgroup_path) orelse "";
    if (std.mem.indexOf(u8, cgroup, "app-neocompute-") != null) return r.fail("app-launch", "a scope on a bus without systemd: {s}", .{cgroup});
    const inherited = proc.appIdFromCgroup(a, cgroup);
    backend.clearGap();
    const names = backend.processNames(a, l.pid);
    const exe = proc.exeName(a, io, l.pid) orelse "";
    if (names.len != 1 or !std.mem.eql(u8, names[0], exe)) return r.fail("app-launch", "the launched process is known as {d} names, not its executable {s} alone", .{ names.len, exe });

    // The PRD's refusals, through the dispatcher.
    const term = call(server, a, "app_launch", "{\"name\":\"Console neo-compute\",\"observe\":\"none\"}");
    const want_term = "Console neo-compute s'ouvre dans un terminal : refusé, aucun outil de commande (FR-11).";
    if (!term.is_error or !std.mem.eql(u8, term.text, want_term)) return r.fail("app-launch", "Terminal=true: {s}", .{term.text});
    const code = call(server, a, "app_launch", "{\"name\":\"Code neo-compute\",\"observe\":\"none\"}");
    const want_code = "Entrée org.neocompute.BadCode.desktop invalide : code %z inconnu.";
    if (!code.is_error or !std.mem.eql(u8, code.text, want_code)) return r.fail("app-launch", "unknown field code: {s}", .{code.text});

    // Requests that break the protocol, straight to the launcher.
    const before = a.dupe(u8, children(a, launcher)) catch return;
    const bad = [_]struct { bytes: []const u8, want: []const u8 }{
        .{ .bytes = "id\x00org.neocompute.Absent.desktop\x00", .want = "absent du catalogue" },
        .{ .bytes = "id\x00" ++ fixture_id ++ ".desktop\x00arg\x00notes.txt\x00", .want = "chemin relatif notes.txt" },
        .{ .bytes = "id\x00" ++ fixture_id ++ ".desktop\x00exec\x00/bin/sh\x00", .want = "champ exec inconnu" },
    };
    for (bad) |b| {
        const reply = switch (launch.exchange(a, b.bytes)) {
            .reply => |bytes| launch.decodeReply(a, bytes) orelse return r.fail("app-launch", "unreadable launcher reply", .{}),
            .failed => |why| return r.fail("app-launch", "launcher: {s}", .{why}),
        };
        if (reply != .refused or std.mem.indexOf(u8, reply.refused, b.want) == null) return r.fail("app-launch", "the launcher accepted a request that should say `{s}`", .{b.want});
    }
    const after = children(a, launcher);
    if (!std.mem.eql(u8, before, after)) return r.fail("app-launch", "the launcher's children went from `{s}` to `{s}`", .{ before, after });
    // An application that ends leaves no zombie in the launcher.
    _ = proc.terminate(l.pid);
    const reaped_by = sock.nowNs() + 2 * std.time.ns_per_s;
    while (std.mem.trim(u8, children(a, launcher), " \n").len > 0 and sock.nowNs() < reaped_by) io.sleep(.fromMilliseconds(20), .awake) catch {};
    const left = std.mem.trim(u8, children(a, launcher), " \n");
    if (left.len > 0) return r.fail("app-launch", "the launcher still has children `{s}` 2 s after the fixture was killed", .{left});
    r.ok("app-launch", "\"{s}\" 0x{x} pid {d} in window_list, parent the launcher {d}, child of this process {d}; no systemd manager: no scope, names [{s}] from /proc/<pid>/exe (inherited cgroup id {s} dropped); Terminal=true and %z refused in the PRD's words; an absent id, a relative path and an unknown field refused with no process started; the killed fixture reaped", .{
        l.title, l.handle, l.pid, launcher, self_pid, exe, inherited orelse "none",
    });
}

fn openControl(r: *Report, a: Allocator, io: std.Io, map: *const Environ.Map, backend: *Linux, server: *Server) void {
    _ = backend;
    const editor = desktop.findProgram(a, map, "gnome-text-editor") orelse return r.skip("open-path", "GNOME Text Editor (gnome-text-editor) is not installed", .{});
    const home = map.get("HOME") orelse return r.fail("open-path", "no HOME in the test session", .{});
    const data_home = map.get("XDG_DATA_HOME").?;
    const cwd = std.Io.Dir.cwd();
    const doc = std.fs.path.join(a, &.{ home, "notes-neo-compute.txt" }) catch return;
    cwd.writeFile(io, .{ .sub_path = doc, .data = "Bonjour depuis neo-compute.\n" }) catch |e| return r.fail("open-path", "cannot write {s}: {t}", .{ doc, e });
    defer cwd.deleteFile(io, doc) catch {};
    // A type no application opens, from the session's own MIME database.
    const mime_dir = std.fs.path.join(a, &.{ data_home, "mime" }) catch return;
    cwd.createDirPath(io, mime_dir) catch {};
    const globs = std.fs.path.join(a, &.{ mime_dir, "globs2" }) catch return;
    cwd.writeFile(io, .{ .sub_path = globs, .data = "50:application/x-neocompute-test:*.nctest\n" }) catch return;
    defer cwd.deleteFile(io, globs) catch {};
    const refused = [_]struct { name: []const u8, data: []const u8, exec: bool = false, want: []const u8 }{
        .{ .name = "outil", .data = "#!/bin/sh\necho\n", .exec = true, .want = "app_launch n'ouvre que des documents et des dossiers : fichier exécutable refusé" },
        .{ .name = "raccourci.desktop", .data = "[Desktop Entry]\nType=Application\nExec=sh\n", .want = "app_launch n'ouvre que des documents et des dossiers : .desktop refusé" },
        .{ .name = "binaire.txt", .data = "\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00", .want = "app_launch n'ouvre que des documents et des dossiers : application/x-executable refusé" },
        .{ .name = "donnees.nctest", .data = "x", .want = "Aucune application pour application/x-neocompute-test : ouvre le fichier avec une application nommée." },
    };
    for (refused) |f| {
        const path = std.fs.path.join(a, &.{ home, f.name }) catch return;
        cwd.writeFile(io, .{ .sub_path = path, .data = f.data, .flags = .{ .permissions = if (f.exec) .executable_file else .default_file } }) catch return;
        defer cwd.deleteFile(io, path) catch {};
        const got = call(server, a, "app_launch", std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"observe\":\"none\"}}", .{path}) catch return);
        if (!got.is_error or !std.mem.eql(u8, got.text, f.want)) return r.fail("open-path", "{s}: `{s}`, expected `{s}`", .{ f.name, got.text, f.want });
    }
    const got = call(server, a, "app_launch", std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"observe\":\"none\"}}", .{doc}) catch return);
    if (got.is_error) return r.fail("open-path", "app_launch {s}: {s}", .{ doc, got.text });
    const l = parseLaunched(got.text) orelse return r.fail("open-path", "unreadable result: {s}", .{got.text});
    defer _ = proc.terminate(l.pid);
    const exe = proc.exeName(a, io, l.pid) orelse "";
    if (!std.mem.eql(u8, exe, std.fs.path.basename(editor))) return r.fail("open-path", "the window 0x{x} belongs to {s}, not {s}", .{ l.handle, exe, editor });
    // The title may lag the first frame: read it again from window_list.
    const deadline = sock.nowNs() + 10 * std.time.ns_per_s;
    var title: []const u8 = l.title;
    while (std.mem.indexOf(u8, title, "notes-neo-compute") == null and sock.nowNs() < deadline) {
        io.sleep(.fromMilliseconds(100), .awake) catch {};
        const wins = call(server, a, "window_list", "{}");
        const at = std.mem.indexOf(u8, wins.text, std.fmt.allocPrint(a, "0x{x} ", .{l.handle}) catch return) orelse continue;
        const line = wins.text[at .. std.mem.indexOfScalarPos(u8, wins.text, at, '\n') orelse wins.text.len];
        title = a.dupe(u8, line) catch return;
    }
    if (std.mem.indexOf(u8, title, "notes-neo-compute") == null) return r.fail("open-path", "GNOME Text Editor's window says `{s}`, not the file", .{title});
    r.ok("open-path", "{s} opened by org.gnome.TextEditor.desktop: window 0x{x} `{s}`, {s} pid {d}; an execute bit, a .desktop, an ELF named .txt and application/x-neocompute-test refused in the PRD's words", .{
        doc, l.handle, title, exe, l.pid,
    });
}
