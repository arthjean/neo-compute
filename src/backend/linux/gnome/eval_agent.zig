//! `neo-compute eval-agent` (US-116, US-123): the hands and eyes of the
//! Linux eval harness inside a gnome test session of tools/linux-session.
//!
//! The harness (tools/evals) runs on the host and reaches the session only
//! through `linux-session exec <id> -- ...`. What it needs inside is here,
//! in the server's binary, because the extension answers only the binary
//! its `trusted-exe` names (decision 0014): the witness of US-100 reads the
//! session through the extension's test interface. The agent installs the
//! extension for this binary once, starts and stops the tasks'
//! applications, lists and places their windows, reads them through an
//! in-process server's read-only tools and its clipboard, and runs the
//! decoy, the user at the decoy and the witness of the background suite.
//!
//! One request per line on standard input, one JSON object per line on
//! standard output: `{"op": ..., ...}` answered `{"ok": true, ...}` or
//! `{"ok": false, "error": "..."}`. Its standard output is the harness's
//! pipe, never an MCP client's.
//!
//! Refused outside a test session (P5) and in a build without test hooks
//! (P12): the witness reads the extension's test interface.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("shell.zig");
const setup = @import("setup.zig");
const extension = @import("extension.zig");
const gs = @import("selftest_gnome.zig");
const sc = @import("selftest_capture.zig");
const bg_witness = @import("bg_witness.zig");
const Injector = @import("injector.zig").Injector;
const proc = @import("../common/proc.zig");
const Linux = @import("../../linux.zig").Linux;
const Server = gs.Server;
const Proc = sc.Proc;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Value = std.json.Value;
const Stringify = std.json.Stringify;

pub const refused_outside = "eval-agent : réservé aux sessions de test de tools/linux-session (zig build evals) ; NC_SESSION=gnome et XDG_RUNTIME_DIR sous /run/user/<uid>/nc-<id> requis.";
const decoy_title = "Leurre neo-compute";

/// The tools the harness may call on the agent's own server: reads, and
/// the clipboard a task's setup fills.
const allowed_tools = [_][]const u8{ "ui_tree", "ui_find", "window_list", "clipboard", "screenshot" };

/// Input a task's setup sends, as evals/windows/lib.ps1's Send-Keys does
/// (an unsaved edit before the decoy comes): refused while the decoy and
/// the witness run.
const setup_tools = [_][]const u8{ "type", "key", "window_focus", "left_click" };

const Child = struct {
    child: std.process.Child,
    pid: i32,
};

const Background = struct {
    decoy: Proc,
    witness: bg_witness.Witness,
    user: bg_witness.User,
    witness_started: bool = false,
    user_started: bool = false,
};

const Agent = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const Environ.Map,
    out: *std.Io.Writer,
    prepared: bool = false,
    backend: ?*Linux = null,
    server: ?*Server = null,
    bus: ?*dbus.Connection = null,
    owner_buf: [64]u8 = undefined,
    owner_len: usize = 0,
    children: std.StringHashMapUnmanaged(Child) = .empty,
    bg: ?*Background = null,
    /// Lives as long as the agent: names of children, the server.
    long: std.heap.ArenaAllocator,

    fn peer(ag: *Agent) shell.Peer {
        return .{ .c = ag.bus.?, .dest = ag.owner_buf[0..ag.owner_len] };
    }
};

pub fn run(gpa: Allocator, io: std.Io, env: *const Environ.Map) !u8 {
    if (std.mem.indexOf(u8, env.get("XDG_RUNTIME_DIR") orelse "", "/nc-") == null or !std.mem.eql(u8, env.get("NC_SESSION") orelse "", "gnome")) {
        std.debug.print("{s}\n", .{refused_outside});
        return 2;
    }
    if (comptime !extension.has_test_hooks) {
        std.debug.print("eval-agent : construit avec -Dtest-hooks=false, sans le témoin de l'extension : refusé.\n", .{});
        return 2;
    }
    const in_buf = try gpa.alloc(u8, 4 << 20);
    defer gpa.free(in_buf);
    var stdin = std.Io.File.stdin().readerStreaming(io, in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var ag: Agent = .{ .gpa = gpa, .io = io, .env = env, .out = &stdout.interface, .long = .init(gpa) };
    defer finish(&ag);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        const line = (stdin.interface.takeDelimiter('\n') catch return 1) orelse return 0;
        const a = arena.allocator();
        const req = std.json.parseFromSliceLeaky(Value, a, line, .{}) catch {
            try reply(&ag, a, .{ .ok = false, .@"error" = "requête JSON illisible" });
            continue;
        };
        if (req != .object) {
            try reply(&ag, a, .{ .ok = false, .@"error" = "requête : un objet attendu" });
            continue;
        }
        const op = str(req.object.get("op")) orelse {
            try reply(&ag, a, .{ .ok = false, .@"error" = "requête sans op" });
            continue;
        };
        if (std.mem.eql(u8, op, "quit")) {
            try reply(&ag, a, .{ .ok = true });
            return 0;
        }
        dispatch(&ag, a, op, req.object) catch |e| {
            try reply(&ag, a, .{ .ok = false, .@"error" = std.fmt.allocPrint(a, "{s} : {t}", .{ op, e }) catch "erreur" });
        };
    }
}

fn finish(ag: *Agent) void {
    stopBackground(ag);
    var it = ag.children.iterator();
    while (it.next()) |e| stopChild(ag, e.value_ptr);
    if (ag.server) |s| s.deinit();
    if (ag.backend) |b| b.deinit();
    if (ag.bus) |b| b.deinit();
    ag.long.deinit();
}

fn reply(ag: *Agent, a: Allocator, v: anytype) !void {
    _ = a;
    try Stringify.value(v, .{}, ag.out);
    try ag.out.writeByte('\n');
    try ag.out.flush();
}

fn fail(ag: *Agent, a: Allocator, comptime f: []const u8, args: anytype) !void {
    try reply(ag, a, .{ .ok = false, .@"error" = std.fmt.allocPrint(a, f, args) catch "erreur" });
}

fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn int(v: ?Value) ?i64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn dispatch(ag: *Agent, a: Allocator, op: []const u8, o: std.json.ObjectMap) !void {
    if (std.mem.eql(u8, op, "prepare")) return prepare(ag, a, o);
    if (!ag.prepared) return fail(ag, a, "{s} avant prepare", .{op});
    if (std.mem.eql(u8, op, "spawn")) return spawn(ag, a, o);
    if (std.mem.eql(u8, op, "kill")) return kill(ag, a, o);
    if (std.mem.eql(u8, op, "windows")) return windowsOp(ag, a);
    if (std.mem.eql(u8, op, "wait_window")) return waitWindow(ag, a, o);
    if (std.mem.eql(u8, op, "activate")) return activate(ag, a, o);
    if (std.mem.eql(u8, op, "close")) return closeOp(ag, a, o);
    if (std.mem.eql(u8, op, "place")) return place(ag, a, o);
    if (std.mem.eql(u8, op, "monitors")) return monitors(ag, a);
    if (std.mem.eql(u8, op, "tool")) return tool(ag, a, o);
    if (std.mem.eql(u8, op, "run")) return runOp(ag, a, o);
    if (std.mem.eql(u8, op, "kill_app")) return killApp(ag, a, o);
    if (std.mem.eql(u8, op, "bg_start")) return bgStart(ag, a);
    if (std.mem.eql(u8, op, "bg_front")) return bgFront(ag, a);
    if (std.mem.eql(u8, op, "bg_stop")) {
        stopBackground(ag);
        return reply(ag, a, .{ .ok = true });
    }
    if (std.mem.eql(u8, op, "witness_begin")) return witnessBegin(ag, a);
    if (std.mem.eql(u8, op, "witness_end")) return witnessEnd(ag, a);
    if (std.mem.eql(u8, op, "nudge")) return nudge(ag, a);
    return fail(ag, a, "op inconnue {s}", .{op});
}

// ---------------------------------------------------------------- preparation

/// Installs the extension for this binary and starts a Shell that loads
/// it: before any application, since a new Shell ends every client.
fn prepare(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    if (ag.prepared) return reply(ag, a, .{ .ok = true });
    var out: std.Io.Writer.Allocating = .init(a);
    if (setup.run(ag.gpa, ag.io, ag.env, &out.writer, false) != 0) return fail(ag, a, "setup : {s}", .{out.written()});
    if (gs.restartShell(a, ag.io, ag.env)) |w| return fail(ag, a, "redémarrage du Shell : {s}", .{w});
    const la = ag.long.allocator();
    const bus = try la.create(dbus.Connection);
    bus.* = dbus.Connection.session(ag.gpa, ag.env, 1000) catch |e| return fail(ag, a, "bus de session : {t}", .{e});
    ag.bus = bus;
    var status: shell.Status = .absent;
    const until = sock.nowNs() + 20 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        status = shell.probe(a, bus, &ag.owner_buf, &ag.owner_len);
        if (status == .ready) break;
        ag.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    if (status != .ready) return fail(ag, a, "le Shell redémarré ne sert pas l'extension en 20 s : {t}", .{status});
    const backend = try la.create(Linux);
    backend.* = .initSession(ag.gpa, ag.io, ag.env);
    ag.backend = backend;
    // `full` for the executables of `{"full":[...]}`, as the policy of the
    // server under test grants them: the setup's input reaches them.
    var rules: std.ArrayList(core.policy.Rule) = .empty;
    if (o.get("full")) |f| if (f == .array) for (f.array.items) |x| if (str(x)) |exe| try rules.append(la, .{ .exe = try la.dupe(u8, exe), .level = .full });
    const pol = try la.create(core.policy.Policy);
    pol.* = .{ .builtin = Linux.policy_rules, .rules = rules.items };
    const server = try la.create(Server);
    server.* = .init(ag.gpa, ag.io, backend, .{ .policy = pol });
    ag.server = server;
    ag.prepared = true;
    return reply(ag, a, .{ .ok = true, .extension = ag.owner_buf[0..ag.owner_len] });
}

// ---------------------------------------------------------------- processes

/// `{"op":"spawn","name":N,"argv":[...],"env":{...},"cwd":D,"stdout":F,"stderr":F}`:
/// a process of the session in a process group of its own, with the
/// agent's environment plus `env`; its output to files, else discarded.
fn spawn(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const name = str(o.get("name")) orelse return fail(ag, a, "spawn sans name", .{});
    if (ag.children.contains(name)) return fail(ag, a, "spawn : {s} tourne déjà", .{name});
    const argv_v = o.get("argv") orelse return fail(ag, a, "spawn sans argv", .{});
    if (argv_v != .array or argv_v.array.items.len == 0) return fail(ag, a, "spawn : argv vide", .{});
    var argv: std.ArrayList([]const u8) = .empty;
    for (argv_v.array.items) |x| try argv.append(a, str(x) orelse return fail(ag, a, "spawn : argv de chaînes attendu", .{}));
    var e = try ag.env.clone(a);
    if (o.get("env")) |ev| if (ev == .object) {
        var it = ev.object.iterator();
        while (it.next()) |kv| if (str(kv.value_ptr.*)) |v| try e.put(kv.key_ptr.*, v);
    };
    const cwd = std.Io.Dir.cwd();
    var outs: [2]?std.Io.File = .{ null, null };
    defer for (outs) |f| if (f) |x| x.close(ag.io);
    for ([_][]const u8{ "stdout", "stderr" }, 0..) |key, k| if (str(o.get(key))) |path| {
        outs[k] = cwd.createFile(ag.io, path, .{ .truncate = false }) catch |err| return fail(ag, a, "spawn : {s} {s} : {t}", .{ key, path, err });
    };
    const child = std.process.spawn(ag.io, .{
        .argv = argv.items,
        .environ_map = &e,
        .cwd = if (str(o.get("cwd"))) |d| .{ .path = d } else .inherit,
        .stdin = .ignore,
        .stdout = if (outs[0]) |f| .{ .file = f } else .ignore,
        .stderr = if (outs[1]) |f| .{ .file = f } else .ignore,
        .pgid = 0,
    }) catch |err| return fail(ag, a, "spawn {s} : {t}", .{ argv.items[0], err });
    const pid: i32 = child.id.?;
    try ag.children.put(ag.gpa, try ag.long.allocator().dupe(u8, name), .{ .child = child, .pid = pid });
    return reply(ag, a, .{ .ok = true, .pid = pid });
}

/// Ends the process group: SIGTERM, then SIGKILL after 2 s.
fn stopChild(ag: *Agent, c: *Child) void {
    _ = linux.kill(-c.pid, .TERM);
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    while (sock.nowNs() < until) {
        var status: i32 = 0;
        const r = linux.waitpid(c.pid, &status, linux.W.NOHANG);
        if (linux.errno(r) != .SUCCESS or r == c.pid) {
            c.child.id = null;
            break;
        }
        ag.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    _ = linux.kill(-c.pid, .KILL);
    if (c.child.id != null) c.child.kill(ag.io);
}

fn kill(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const name = str(o.get("name")) orelse return fail(ag, a, "kill sans name", .{});
    const kv = ag.children.fetchRemove(name) orelse return reply(ag, a, .{ .ok = true, .running = false });
    var c = kv.value;
    stopChild(ag, &c);
    return reply(ag, a, .{ .ok = true, .running = true });
}

// ---------------------------------------------------------------- windows

const WindowOut = struct {
    id: u64,
    pid: u32,
    title: []const u8,
    app_id: []const u8,
    frame: [4]i32,
    focused: bool,
    minimized: bool,
    maximized: bool,
    kind: u32,
    transient_for: u64,
};

fn windowOut(w: shell.Window) WindowOut {
    return .{ .id = w.id, .pid = w.pid, .title = w.title, .app_id = w.app_id, .frame = .{ w.frame.x, w.frame.y, w.frame.w, w.frame.h }, .focused = w.focused, .minimized = w.minimized, .maximized = w.maximized, .kind = w.kind, .transient_for = w.transient_for };
}

fn list(ag: *Agent, a: Allocator) []const shell.Window {
    return shell.listWindows(a, ag.peer()) catch &.{};
}

fn windowsOp(ag: *Agent, a: Allocator) !void {
    const ws = list(ag, a);
    const out = try a.alloc(WindowOut, ws.len);
    for (ws, out) |w, *x| x.* = windowOut(w);
    return reply(ag, a, .{ .ok = true, .windows = out });
}

fn matches(title: []const u8, want: []const u8, mode: []const u8) bool {
    if (std.mem.eql(u8, mode, "exact")) return std.mem.eql(u8, title, want);
    if (std.mem.eql(u8, mode, "prefix")) return std.mem.startsWith(u8, title, want);
    return std.mem.indexOf(u8, title, want) != null;
}

/// `{"op":"wait_window","title":T,"match":"contains|prefix|exact","timeout_ms":N,"gone":false}`.
fn waitWindow(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const want = str(o.get("title")) orelse return fail(ag, a, "wait_window sans title", .{});
    const mode = str(o.get("match")) orelse "contains";
    const ms: u64 = @intCast(int(o.get("timeout_ms")) orelse 20_000);
    const gone = if (o.get("gone")) |g| g == .bool and g.bool else false;
    const until = sock.nowNs() + ms * std.time.ns_per_ms;
    while (true) {
        const ws = list(ag, a);
        const hit: ?shell.Window = for (ws) |w| {
            if (matches(w.title, want, mode)) break w;
        } else null;
        if (gone and hit == null) return reply(ag, a, .{ .ok = true });
        if (!gone) if (hit) |w| return reply(ag, a, .{ .ok = true, .window = windowOut(w) });
        if (sock.nowNs() > until) break;
        ag.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    return fail(ag, a, "{s} « {s} » en {d} ms", .{ if (gone) "fenêtre encore là" else "aucune fenêtre", want, ms });
}

fn idOf(o: std.json.ObjectMap) ?u64 {
    const v = int(o.get("id")) orelse return null;
    return @intCast(v);
}

fn activate(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const id = idOf(o) orelse return fail(ag, a, "activate sans id", .{});
    const done = shell.activate(a, ag.peer(), id) catch |e| return fail(ag, a, "activate : {t}", .{e});
    return reply(ag, a, .{ .ok = done });
}

fn closeOp(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const id = idOf(o) orelse return fail(ag, a, "close sans id", .{});
    const done = shell.close(a, ag.peer(), id) catch |e| return fail(ag, a, "close : {t}", .{e});
    return reply(ag, a, .{ .ok = done });
}

/// `{"op":"place","id":N,"frame":[x,y,w,h]}` in logical pixels.
fn place(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const id = idOf(o) orelse return fail(ag, a, "place sans id", .{});
    const f = o.get("frame") orelse return fail(ag, a, "place sans frame", .{});
    if (f != .array or f.array.items.len != 4) return fail(ag, a, "place : frame [x,y,w,h] attendu", .{});
    var v: [4]i32 = undefined;
    for (f.array.items, &v) |x, *y| y.* = @intCast(int(x) orelse return fail(ag, a, "place : nombres attendus", .{}));
    const got = shell.place(a, ag.peer(), id, .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] }) catch |e| return fail(ag, a, "place : {t}", .{e});
    const b = got orelse return fail(ag, a, "place : fenêtre {d} absente", .{id});
    return reply(ag, a, .{ .ok = true, .frame = [4]i32{ b.x, b.y, b.w, b.h } });
}

fn monitors(ag: *Agent, a: Allocator) !void {
    const ms = shell.monitors(a, ag.peer()) catch |e| return fail(ag, a, "monitors : {t}", .{e});
    const Out = struct { geometry: [4]i32, work: [4]i32, scale: f64 };
    const out = try a.alloc(Out, ms.len);
    for (ms, out) |m, *x| x.* = .{ .geometry = .{ m.geometry.x, m.geometry.y, m.geometry.w, m.geometry.h }, .work = .{ m.work.x, m.work.y, m.work.w, m.work.h }, .scale = m.scale };
    return reply(ag, a, .{ .ok = true, .monitors = out });
}

// ---------------------------------------------------------------- tools

/// `{"op":"tool","name":N,"arguments":{...}}` through the agent's own
/// server: the reads a task's check makes, and the clipboard. The image
/// of a screenshot is not returned.
fn tool(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const name = str(o.get("name")) orelse return fail(ag, a, "tool sans name", .{});
    const read = for (allowed_tools) |t| {
        if (std.mem.eql(u8, t, name)) break true;
    } else false;
    const input = for (setup_tools) |t| {
        if (std.mem.eql(u8, t, name)) break true;
    } else false;
    if (!read and !input) return fail(ag, a, "tool : {s} n'est pas un outil de l'agent", .{name});
    if (input and ag.bg != null) return fail(ag, a, "tool : {s} pendant le leurre et le témoin : refusé", .{name});
    const args = if (o.get("arguments")) |v| try Stringify.valueAlloc(a, v, .{}) else "{}";
    ag.backend.?.clearGap();
    const r = gs.call(ag.server.?, a, name, args);
    return reply(ag, a, .{ .ok = true, .text = r.text, .is_error = r.is_error });
}

/// `{"op":"run","argv":[...],"timeout_ms":N}`: a short command of the
/// session (gsettings) to its end; its exit code and output.
fn runOp(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const argv_v = o.get("argv") orelse return fail(ag, a, "run sans argv", .{});
    if (argv_v != .array or argv_v.array.items.len == 0) return fail(ag, a, "run : argv vide", .{});
    var argv: std.ArrayList([]const u8) = .empty;
    for (argv_v.array.items) |x| try argv.append(a, str(x) orelse return fail(ag, a, "run : argv de chaînes attendu", .{}));
    const r = std.process.run(a, ag.io, .{ .argv = argv.items, .environ_map = ag.env, .timeout = .{ .duration = .{ .raw = .fromMilliseconds(int(o.get("timeout_ms")) orelse 10_000), .clock = .awake } } }) catch |e| return fail(ag, a, "run {s} : {t}", .{ argv.items[0], e });
    const code: i64 = switch (r.term) {
        .exited => |c| c,
        else => -1,
    };
    return reply(ag, a, .{ .ok = true, .code = code, .stdout = r.stdout, .stderr = r.stderr });
}

/// `{"op":"kill_app","exe":E}`: SIGTERM, then SIGKILL after 2 s, to each
/// process named `E` whose environment holds this session's
/// XDG_RUNTIME_DIR (an application `app_launch` started); a process of
/// the real session never matches.
fn killApp(ag: *Agent, a: Allocator, o: std.json.ObjectMap) !void {
    const exe = str(o.get("exe")) orelse return fail(ag, a, "kill_app sans exe", .{});
    const mark = try std.fmt.allocPrint(a, "XDG_RUNTIME_DIR={s}\x00", .{ag.env.get("XDG_RUNTIME_DIR").?});
    var pids: std.ArrayList(u32) = .empty;
    var dir = std.Io.Dir.cwd().openDir(ag.io, "/proc", .{ .iterate = true }) catch |e| return fail(ag, a, "kill_app : /proc : {t}", .{e});
    defer dir.close(ag.io);
    var it = dir.iterate();
    while (it.next(ag.io) catch null) |e| {
        const pid = std.fmt.parseInt(u32, e.name, 10) catch continue;
        if (pid == linux.getpid()) continue;
        const name = proc.exeName(a, ag.io, pid) orelse continue;
        if (!std.mem.eql(u8, name, exe)) continue;
        const environ = proc.environOf(a, ag.io, pid) orelse continue;
        if (std.mem.indexOf(u8, environ, mark) == null) continue;
        try pids.append(a, pid);
    }
    for (pids.items) |pid| _ = linux.kill(@intCast(pid), .TERM);
    const until = sock.nowNs() + 2 * std.time.ns_per_s;
    for (pids.items) |pid| {
        while (proc.alive(pid) and sock.nowNs() < until) ag.io.sleep(.fromMilliseconds(50), .awake) catch {};
        if (proc.alive(pid)) _ = linux.kill(@intCast(pid), .KILL);
    }
    return reply(ag, a, .{ .ok = true, .killed = pids.items.len });
}

// ---------------------------------------------------------------- background

/// The full-screen animated decoy over the task's windows, the user at
/// the decoy (F15 every 250 ms) and the witness, as `bg-setup` (US-100).
fn bgStart(ag: *Agent, a: Allocator) !void {
    if (ag.bg != null) return fail(ag, a, "bg_start : le leurre tourne déjà", .{});
    const la = ag.long.allocator();
    const bg = try ag.gpa.create(Background);
    bg.* = .{
        .decoy = Proc.start(la, ag.io, ag.env, "eval-decoy", &.{ "python3", "-I", "tests/linux/fixture/gtk_fixture.py", "--role", "decoy", "--fullscreen", "--animate" }) orelse {
            ag.gpa.destroy(bg);
            return fail(ag, a, "le leurre n'a pas démarré", .{});
        },
        .witness = undefined,
        .user = .{ .gpa = ag.gpa, .io = ag.io, .map = ag.env, .rearm = ag.backend.?.defaultRearm() },
    };
    bg.witness = .{ .gpa = ag.gpa, .io = ag.io, .map = ag.env, .decoy = &bg.decoy.log };
    @memcpy(bg.witness.owner_buf[0..ag.owner_len], ag.owner_buf[0..ag.owner_len]);
    bg.witness.owner_len = ag.owner_len;
    ag.bg = bg;
    if (frontDecoy(ag, a, 10_000) == null) {
        stopBackground(ag);
        return fail(ag, a, "le leurre n'a pas pris le focus en 10 s", .{});
    }
    bg.user.start() catch {
        stopBackground(ag);
        return fail(ag, a, "le fil de l'utilisateur n'a pas démarré", .{});
    };
    bg.user_started = true;
    const until = sock.nowNs() + 5 * std.time.ns_per_s;
    while (!bg.user.ready.load(.acquire)) {
        if (bg.user.failed.load(.acquire) or sock.nowNs() > until) {
            stopBackground(ag);
            return fail(ag, a, "la session RemoteDesktop de l'utilisateur ne s'est pas ouverte", .{});
        }
        ag.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    // Two F15 read by the decoy: its EI keyboard is Mutter's last input
    // device, the one the witness names the user's.
    const F15 = struct {
        fn is(_: void, o: std.json.ObjectMap) bool {
            return @import("../selftest.zig").isEvent(o, "key") and @import("../selftest.zig").num(o.get("keycode")) == bg_witness.f15_code;
        }
    };
    for (0..2) |_| _ = bg.decoy.log.wait(a, ag.io, 3000, {}, F15.is) orelse {
        stopBackground(ag);
        return fail(ag, a, "le leurre n'a pas lu F15 en 3 s", .{});
    };
    const test1 = dbus.ifaces.org_neocompute_Shell1_Test;
    const mark = ag.bus.?.callTyped(a, ag.owner_buf[0..ag.owner_len], shell.object_path, test1.WitnessMark, .{}, struct { []const u8 }, 1000) catch {
        stopBackground(ag);
        return fail(ag, a, "WitnessMark : {s} {s}", .{ ag.bus.?.errorName(), ag.bus.?.errorText() });
    };
    bg.witness.start() catch {
        stopBackground(ag);
        return fail(ag, a, "le témoin n'a pas démarré", .{});
    };
    bg.witness_started = true;
    return reply(ag, a, .{ .ok = true, .decoy_pid = bg.decoy.child.id.?, .user_device = mark[0] });
}

/// Gives the decoy the focus again; its window id, or null.
fn frontDecoy(ag: *Agent, a: Allocator, ms: u64) ?u64 {
    const until = sock.nowNs() + ms * std.time.ns_per_ms;
    while (sock.nowNs() < until) {
        for (list(ag, a)) |w| if (std.mem.eql(u8, w.title, decoy_title)) {
            if (w.focused) return w.id;
            _ = shell.activate(a, ag.peer(), w.id) catch {};
        };
        ag.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return null;
}

fn bgFront(ag: *Agent, a: Allocator) !void {
    if (ag.bg == null) return fail(ag, a, "bg_front sans leurre", .{});
    if (frontDecoy(ag, a, 3000) == null) return fail(ag, a, "le leurre n'a pas repris le focus", .{});
    return reply(ag, a, .{ .ok = true });
}

fn stopBackground(ag: *Agent) void {
    const bg = ag.bg orelse return;
    if (bg.witness_started) bg.witness.deinit();
    if (bg.user_started) bg.user.deinit();
    bg.decoy.stop(ag.io);
    ag.gpa.destroy(bg);
    ag.bg = null;
}

fn witnessBegin(ag: *Agent, a: Allocator) !void {
    const bg = ag.bg orelse return fail(ag, a, "witness_begin sans leurre", .{});
    if (!bg.witness.begin(a)) return fail(ag, a, "le témoin n'a rien lu de l'extension", .{});
    return reply(ag, a, .{ .ok = true });
}

/// The witness's counts since `witness_begin`, as evals/run.ps1 records
/// them: samples, then the samples in which each read differed from the
/// start (the focus also by the extension's count of its changes), the
/// decoy's F15, the times the decoy stopped being active, and the first
/// change seen.
fn witnessEnd(ag: *Agent, a: Allocator) !void {
    const bg = ag.bg orelse return fail(ag, a, "witness_end sans leurre", .{});
    const v = bg.witness.end(a);
    const first: []const u8 = if (v.violation) |x|
        std.fmt.allocPrint(a, "{s} changé : avant {f}, après {f}", .{ x.what, x.before, x.after }) catch "?"
    else if (v.other_key) |k|
        std.fmt.allocPrint(a, "le leurre a reçu {s}, une autre touche que F15", .{k}) catch "?"
    else if (v.inactive > 0)
        std.fmt.allocPrint(a, "le leurre a cessé d'être la fenêtre active {d} fois", .{v.inactive}) catch "?"
    else
        "";
    return reply(ag, a, .{
        .ok = true,
        .samples = v.since,
        .focus = v.kinds.focus,
        .cursor = v.kinds.pointer,
        .clipboard = v.kinds.clipboard,
        .injected = v.kinds.injected,
        .decoy_keys = v.f15,
        .other_keys = v.keys - v.f15,
        .decoy_inactive = v.inactive,
        .first = first,
    });
}

/// Moves the pointer 6 px and back through a RemoteDesktop session of
/// the agent's own, as a server that took the user's mouse (the
/// must-catch of evals/run.ps1 -Solve).
fn nudge(ag: *Agent, a: Allocator) !void {
    var why: []const u8 = "";
    var inj = Injector.open(ag.gpa, ag.bus.?, &why) orelse return fail(ag, a, "EI : {s}", .{why});
    defer inj.close();
    const p = shell.pointer(a, ag.peer()) catch |e| return fail(ag, a, "pointeur : {t}", .{e});
    const x: f32 = @floatFromInt(p[0]);
    const y: f32 = @floatFromInt(p[1]);
    inj.moveTo(x + 6, y + 6) catch {};
    ag.io.sleep(.fromMilliseconds(200), .awake) catch {};
    inj.moveTo(x, y) catch {};
    ag.io.sleep(.fromMilliseconds(100), .awake) catch {};
    return reply(ag, a, .{ .ok = true, .from = p });
}
