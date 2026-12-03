//! What a Linux eval task sees (US-116): its work folder, the agent in the
//! session (`neo-compute eval-agent`) and, while its scripted solution
//! plays, the MCP server under test (`desk`). The tasks of
//! evals/linux/tasks.zig are written against this file alone.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = error{ Task, OutOfMemory };

/// A line-oriented pipe to a child, read with a deadline.
pub const Pipe = struct {
    child: std.process.Child,
    buf: std.ArrayList(u8) = .empty,
    gpa: Allocator,
    io: std.Io,

    pub fn write(p: *Pipe, bytes: []const u8) !void {
        try p.child.stdin.?.writeStreamingAll(p.io, bytes);
    }

    /// The next line, without its newline; null at the end of the stream or
    /// at the deadline (`timed_out` says which).
    pub fn readLine(p: *Pipe, a: Allocator, ms: u32, timed_out: *bool) ?[]const u8 {
        timed_out.* = false;
        const fd = p.child.stdout.?.handle;
        const until = nowMs() + ms;
        while (true) {
            if (std.mem.indexOfScalar(u8, p.buf.items, '\n')) |n| {
                const line = a.dupe(u8, p.buf.items[0..n]) catch return null;
                const rest = p.buf.items.len - (n + 1);
                std.mem.copyForwards(u8, p.buf.items[0..rest], p.buf.items[n + 1 ..]);
                p.buf.shrinkRetainingCapacity(rest);
                return line;
            }
            const now = nowMs();
            if (now >= until) {
                timed_out.* = true;
                return null;
            }
            var pfd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&pfd, 1, @intCast(@min(until - now, 1000)));
            if (pfd[0].revents == 0) continue;
            var chunk: [64 * 1024]u8 = undefined;
            const r = linux.read(fd, &chunk, chunk.len);
            if (linux.errno(r) != .SUCCESS or r == 0) return null;
            p.buf.appendSlice(p.gpa, chunk[0..r]) catch return null;
        }
    }

    pub fn close(p: *Pipe) void {
        if (p.child.stdin) |f| {
            f.close(p.io);
            p.child.stdin = null;
        }
        const pid = p.child.id orelse return;
        const until = nowMs() + 3000;
        while (nowMs() < until) {
            var status: i32 = 0;
            const r = linux.waitpid(pid, &status, linux.W.NOHANG);
            if (linux.errno(r) != .SUCCESS or r == pid) {
                p.child.id = null;
                break;
            }
            std.Io.sleep(p.io, .fromMilliseconds(20), .awake) catch {};
        }
        if (p.child.id != null) p.child.kill(p.io);
        if (p.child.stdout) |f| {
            f.close(p.io);
            p.child.stdout = null;
        }
        p.buf.deinit(p.gpa);
    }
};

pub fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

/// How to run a command inside the kept session.
pub const Session = struct {
    tool: []const u8,
    id: []const u8,
    log_dir: []const u8,

    /// `linux-session exec <id> -- argv...`.
    pub fn argv(s: Session, a: Allocator, rest: []const []const u8) ![]const []const u8 {
        var l: std.ArrayList([]const u8) = .empty;
        try l.appendSlice(a, &.{ s.tool, "--log-dir", s.log_dir, "exec", s.id, "--" });
        try l.appendSlice(a, rest);
        return l.items;
    }
};

pub fn spawnPipe(gpa: Allocator, io: std.Io, argv: []const []const u8, stderr_path: ?[]const u8) !Pipe {
    var err_file: ?std.Io.File = null;
    defer if (err_file) |f| f.close(io);
    if (stderr_path) |p| err_file = try std.Io.Dir.cwd().createFile(io, p, .{ .truncate = false });
    const child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = if (err_file) |f| .{ .file = f } else .inherit,
    });
    return .{ .child = child, .gpa = gpa, .io = io };
}

// ---------------------------------------------------------------- the agent

pub const Window = struct {
    id: u64,
    pid: u32 = 0,
    title: []const u8,
    app_id: []const u8 = "",
    frame: [4]i32 = .{ 0, 0, 0, 0 },
    focused: bool = false,
    minimized: bool = false,
    maximized: bool = false,
    kind: u32 = 0,
    transient_for: u64 = 0,
};

pub const Agent = struct {
    pipe: Pipe,
    /// The last failure the agent answered.
    last_error: []const u8 = "",

    /// One request, its answer as a JSON object; null on a failure, whose
    /// message is `last_error`.
    pub fn call(ag: *Agent, a: Allocator, req: anytype, ms: u32) ?std.json.ObjectMap {
        const line = std.json.Stringify.valueAlloc(a, req, .{}) catch return null;
        ag.pipe.write(line) catch {
            ag.last_error = "l'agent ne lit plus ses requêtes";
            return null;
        };
        ag.pipe.write("\n") catch {};
        var timed_out = false;
        const answer = ag.pipe.readLine(a, ms, &timed_out) orelse {
            ag.last_error = if (timed_out) std.fmt.allocPrint(a, "l'agent n'a pas répondu en {d} ms", .{ms}) catch "délai" else "l'agent s'est arrêté";
            return null;
        };
        const v = std.json.parseFromSliceLeaky(Value, a, answer, .{}) catch {
            ag.last_error = std.fmt.allocPrint(a, "réponse illisible de l'agent : {s}", .{answer}) catch "réponse illisible";
            return null;
        };
        if (v != .object) return null;
        const ok = v.object.get("ok") orelse return null;
        if (ok != .bool or !ok.bool) {
            ag.last_error = if (v.object.get("error")) |e| (if (e == .string) e.string else "échec") else "échec";
            return null;
        }
        return v.object;
    }
};

// ---------------------------------------------------------------- the server under test

pub const Content = struct { text: []const u8, image: ?[]const u8, is_error: bool };

/// An MCP client of `neo-compute` on stdio, through the session.
pub const Desk = struct {
    pipe: Pipe,
    next: u32 = 1,
    calls: u32 = 0,
    last_error: []const u8 = "",

    pub fn request(d: *Desk, a: Allocator, method: []const u8, params: anytype) ?std.json.ObjectMap {
        const id = d.next;
        d.next += 1;
        const line = std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{}) catch return null;
        d.pipe.write(line) catch {
            d.last_error = "le serveur ne lit plus son entrée";
            return null;
        };
        d.pipe.write("\n") catch {};
        while (true) {
            var timed_out = false;
            const answer = d.pipe.readLine(a, 60_000, &timed_out) orelse {
                d.last_error = std.fmt.allocPrint(a, "desk : {s} à {s}", .{ if (timed_out) "aucune réponse en 60 s" else "le serveur a fermé sa sortie", method }) catch "desk";
                return null;
            };
            const v = std.json.parseFromSliceLeaky(Value, a, answer, .{}) catch continue;
            if (v != .object) continue;
            const got = v.object.get("id") orelse continue;
            if (got != .integer or got.integer != id) continue;
            if (v.object.get("error")) |e| {
                d.last_error = std.fmt.allocPrint(a, "desk : {s} : {s}", .{ method, if (e == .object) str(e.object.get("message")) orelse "erreur" else "erreur" }) catch "desk";
                return null;
            }
            const r = v.object.get("result") orelse return null;
            return if (r == .object) r.object else null;
        }
    }

    pub fn initialize(d: *Desk, a: Allocator) bool {
        _ = d.request(a, "initialize", .{ .protocolVersion = "2025-06-18", .capabilities = .{}, .clientInfo = .{ .name = "neo-evals", .version = "1" } }) orelse return false;
        d.pipe.write("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n") catch return false;
        return true;
    }

    /// A tools/call: its text blocks joined, its first image (base64).
    pub fn tool(d: *Desk, a: Allocator, name: []const u8, args: Value) ?Content {
        d.calls += 1;
        const r = d.request(a, "tools/call", .{ .name = name, .arguments = args }) orelse return null;
        var text: std.ArrayList(u8) = .empty;
        var image: ?[]const u8 = null;
        if (r.get("content")) |c| if (c == .array) for (c.array.items) |b| {
            if (b != .object) continue;
            const kind = str(b.object.get("type")) orelse continue;
            if (std.mem.eql(u8, kind, "text")) {
                if (text.items.len > 0) text.append(a, '\n') catch {};
                text.appendSlice(a, str(b.object.get("text")) orelse "") catch {};
            } else if (std.mem.eql(u8, kind, "image") and image == null) image = str(b.object.get("data"));
        };
        const is_error = if (r.get("isError")) |e| e == .bool and e.bool else false;
        return .{ .text = text.items, .image = image, .is_error = is_error };
    }
};

pub fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

pub fn int(v: ?Value) ?i64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

/// Parses a JSON text the caller wrote (the arguments of a tool).
pub fn json(a: Allocator, text: []const u8) Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{}) catch .null;
}

// ---------------------------------------------------------------- one line of ui_find or ui_tree

pub const Line = struct { id: []const u8, role: []const u8, name: []const u8, rest: []const u8 };

/// `  e12 button "Valider" {focused} @1,2,3,4` as its parts; null for a
/// line that is not an element.
pub fn parseLine(raw: []const u8) ?Line {
    var t = std.mem.trimStart(u8, raw, " ~+-");
    if (t.len < 2 or t[0] != 'e') return null;
    const sp = std.mem.indexOfScalar(u8, t, ' ') orelse return null;
    const id = t[0..sp];
    for (id[1..]) |c| if (!std.ascii.isAlphanumeric(c)) return null;
    t = t[sp + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, t, ' ') orelse return .{ .id = id, .role = t, .name = "", .rest = "" };
    const role = t[0..sp2];
    t = t[sp2 + 1 ..];
    if (t.len == 0 or t[0] != '"') return .{ .id = id, .role = role, .name = "", .rest = t };
    const end = std.mem.indexOfScalarPos(u8, t, 1, '"') orelse return .{ .id = id, .role = role, .name = t[1..], .rest = "" };
    return .{ .id = id, .role = role, .name = t[1..end], .rest = t[end + 1 ..] };
}

// ---------------------------------------------------------------- the task's view

pub const Result = struct { ok: bool, detail: []const u8 };

pub const Task = struct {
    id: []const u8,
    /// Why the task cannot run on this machine (an absent application), or
    /// null: recorded `skipped`, out of every rate.
    available: ?*const fn (*Ctx) ?[]const u8 = null,
    setup: *const fn (*Ctx) Error!void,
    verify: *const fn (*Ctx) Result,
    solve: ?*const fn (*Ctx) Error!void = null,
    cleanup: *const fn (*Ctx) void,
};

pub const Ctx = struct {
    a: Allocator,
    io: std.Io,
    /// Absolute paths.
    repo: []const u8,
    work: []const u8,
    agent: *Agent,
    desk: ?*Desk = null,
    /// The task runs under the decoy (suite background).
    watched: bool = false,
    message: []const u8 = "",
    /// `linux-session exec` of an a11y server for the input of a setup
    /// (an unsaved edit), before the decoy and the witness.
    setup_server: []const []const u8 = &.{},
    /// Names given to `spawn`, stopped by `stopAll`.
    spawned: std.ArrayList([]const u8) = .empty,

    pub fn fail(c: *Ctx, comptime f: []const u8, args: anytype) Error {
        c.message = std.fmt.allocPrint(c.a, f, args) catch "échec";
        return error.Task;
    }

    pub fn print(c: *Ctx, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(c.a, f, args) catch "?";
    }

    pub fn result(c: *Ctx, ok: bool, comptime f: []const u8, args: anytype) Result {
        return .{ .ok = ok, .detail = c.print(f, args) };
    }

    // -------------------------------------------------- files

    pub fn path(c: *Ctx, name: []const u8) []const u8 {
        return std.fs.path.join(c.a, &.{ c.work, name }) catch name;
    }

    pub fn repoPath(c: *Ctx, name: []const u8) []const u8 {
        return std.fs.path.join(c.a, &.{ c.repo, name }) catch name;
    }

    pub fn mkdir(c: *Ctx, name: []const u8) Error!void {
        std.Io.Dir.cwd().createDirPath(c.io, c.path(name)) catch |e| return c.fail("dossier {s} : {t}", .{ name, e });
    }

    pub fn writeFile(c: *Ctx, name: []const u8, data: []const u8) Error!void {
        const p = c.path(name);
        if (std.fs.path.dirname(p)) |d| std.Io.Dir.cwd().createDirPath(c.io, d) catch {};
        std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = p, .data = data }) catch |e| return c.fail("écriture de {s} : {t}", .{ name, e });
    }

    pub fn readFile(c: *Ctx, name: []const u8) ?[]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(c.io, c.path(name), c.a, .limited(16 << 20)) catch null;
    }

    pub fn readRepo(c: *Ctx, name: []const u8) Error![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(c.io, c.repoPath(name), c.a, .limited(16 << 20)) catch |e| c.fail("lecture de {s} : {t}", .{ name, e });
    }

    pub fn exists(c: *Ctx, name: []const u8) bool {
        std.Io.Dir.cwd().access(c.io, c.path(name), .{}) catch return false;
        return true;
    }

    pub fn isDir(c: *Ctx, name: []const u8) bool {
        var d = std.Io.Dir.cwd().openDir(c.io, c.path(name), .{}) catch return false;
        d.close(c.io);
        return true;
    }

    /// The names in a folder of the work folder, sorted.
    pub fn list(c: *Ctx, name: []const u8) []const []const u8 {
        var d = std.Io.Dir.cwd().openDir(c.io, c.path(name), .{ .iterate = true }) catch return &.{};
        defer d.close(c.io);
        var out: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (it.next(c.io) catch null) |e| out.append(c.a, c.a.dupe(u8, e.name) catch continue) catch {};
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        return out.items;
    }

    pub fn join(c: *Ctx, parts: []const []const u8) []const u8 {
        return std.mem.join(c.a, ", ", parts) catch "";
    }

    pub fn random(c: *Ctx, comptime alphabet: []const u8, n: usize) []const u8 {
        const out = c.a.alloc(u8, n) catch return "";
        var seed: u64 = undefined;
        c.io.random(std.mem.asBytes(&seed));
        var rng = std.Random.DefaultPrng.init(seed);
        for (out) |*ch| ch.* = alphabet[rng.random().uintLessThan(usize, alphabet.len)];
        return out;
    }

    pub fn randomInt(c: *Ctx, min: u32, max_exclusive: u32) u32 {
        var seed: u64 = undefined;
        c.io.random(std.mem.asBytes(&seed));
        var rng = std.Random.DefaultPrng.init(seed);
        return min + rng.random().uintLessThan(u32, max_exclusive - min);
    }

    // -------------------------------------------------- answers

    /// The model's final message for the tasks that ask for an answer: the
    /// text after the last « RÉPONSE : », trimmed; null without one.
    pub fn answer(c: *Ctx) ?[]const u8 {
        const text = c.readFile("answer.txt") orelse return null;
        const mark = "RÉPONSE :";
        const at = std.mem.lastIndexOf(u8, text, mark) orelse return null;
        const rest = text[at + mark.len ..];
        const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        return std.mem.trim(u8, rest[0..line_end], " \t\r*`");
    }

    pub fn writeAnswer(c: *Ctx, value: []const u8) Error!void {
        try c.writeFile("answer.txt", c.print("TERMINÉ\nRÉPONSE : {s}", .{value}));
    }

    // -------------------------------------------------- the session

    /// Starts `argv` in the session under `name`, its output in
    /// `<work>/<name>.log`.
    pub fn spawn(c: *Ctx, name: []const u8, argv: []const []const u8) Error!void {
        return c.spawnEnv(name, argv, .{});
    }

    pub fn spawnEnv(c: *Ctx, name: []const u8, argv: []const []const u8, env: anytype) Error!void {
        const log = c.path(c.print("{s}.log", .{name}));
        _ = c.agent.call(c.a, .{ .op = "spawn", .name = name, .argv = argv, .env = env, .cwd = c.repo, .stdout = log, .stderr = log }, 10_000) orelse
            return c.fail("lancement de {s} : {s}", .{ argv[0], c.agent.last_error });
        c.spawned.append(c.a, name) catch {};
    }

    pub fn kill(c: *Ctx, name: []const u8) void {
        _ = c.agent.call(c.a, .{ .op = "kill", .name = name }, 10_000);
    }

    pub fn stopAll(c: *Ctx) void {
        for (c.spawned.items) |n| c.kill(n);
        c.spawned.clearRetainingCapacity();
    }

    fn windowOf(c: *Ctx, v: ?Value) ?Window {
        const w = v orelse return null;
        return std.json.parseFromValueLeaky(Window, c.a, w, .{ .ignore_unknown_fields = true }) catch null;
    }

    pub fn windows(c: *Ctx) []const Window {
        const r = c.agent.call(c.a, .{ .op = "windows" }, 10_000) orelse return &.{};
        const v = r.get("windows") orelse return &.{};
        return std.json.parseFromValueLeaky([]const Window, c.a, v, .{ .ignore_unknown_fields = true }) catch &.{};
    }

    /// The first window whose title contains `part` (`prefix` or `exact`
    /// with `mode`).
    pub fn findWindow(c: *Ctx, part: []const u8) ?Window {
        for (c.windows()) |w| if (std.mem.indexOf(u8, w.title, part) != null) return w;
        return null;
    }

    pub fn waitWindow(c: *Ctx, part: []const u8, ms: u32) Error!Window {
        const r = c.agent.call(c.a, .{ .op = "wait_window", .title = part, .match = "contains", .timeout_ms = ms }, ms + 5000) orelse
            return c.fail("{s}", .{c.agent.last_error});
        return c.windowOf(r.get("window")) orelse c.fail("fenêtre « {s} » illisible", .{part});
    }

    pub fn waitGone(c: *Ctx, part: []const u8, ms: u32) bool {
        return c.agent.call(c.a, .{ .op = "wait_window", .title = part, .match = "contains", .timeout_ms = ms, .gone = true }, ms + 5000) != null;
    }

    pub fn activate(c: *Ctx, id: u64) bool {
        return c.agent.call(c.a, .{ .op = "activate", .id = id }, 5000) != null;
    }

    pub fn closeWindow(c: *Ctx, id: u64) void {
        _ = c.agent.call(c.a, .{ .op = "close", .id = id }, 5000);
    }

    pub fn place(c: *Ctx, id: u64, frame: [4]i32) Error!void {
        _ = c.agent.call(c.a, .{ .op = "place", .id = id, .frame = frame }, 5000) orelse return c.fail("placement : {s}", .{c.agent.last_error});
    }

    /// The primary display's work area, logical pixels.
    pub fn workArea(c: *Ctx) Error![4]i32 {
        const r = c.agent.call(c.a, .{ .op = "monitors" }, 5000) orelse return c.fail("écrans : {s}", .{c.agent.last_error});
        const ms = r.get("monitors") orelse return c.fail("écrans absents", .{});
        if (ms != .array or ms.array.items.len == 0) return c.fail("aucun écran", .{});
        const work = ms.array.items[0].object.get("work") orelse return c.fail("zone de travail absente", .{});
        var out: [4]i32 = undefined;
        for (work.array.items, &out) |x, *y| y.* = @intCast(int(x) orelse 0);
        return out;
    }

    /// A read-only tool of the agent's own server (ui_tree, ui_find,
    /// window_list) or its clipboard: the text, null on an error.
    pub fn read(c: *Ctx, name: []const u8, args: []const u8) ?[]const u8 {
        const r = c.agent.call(c.a, .{ .op = "tool", .name = name, .arguments = json(c.a, args) }, 30_000) orelse return null;
        const e = r.get("is_error");
        if (e != null and e.? == .bool and e.?.bool) return null;
        return str(r.get("text"));
    }

    /// The agent's handle of window `title` in its own window_list.
    pub fn readHandle(c: *Ctx, part: []const u8) ?[]const u8 {
        const text = c.read("window_list", "{}") orelse return null;
        return handleIn(text, part);
    }

    /// The tree of the window whose title contains `part`, read by the
    /// agent (`text` adds a web page's text).
    pub fn tree(c: *Ctx, part: []const u8, text: bool) ?[]const u8 {
        const h = c.readHandle(part) orelse return null;
        return c.read("ui_tree", c.print("{{\"window\":\"{s}\",\"text\":{}}}", .{ h, text }));
    }

    /// An element line of the agent's tree of window `part` whose role is
    /// `role` and name contains `name`.
    pub fn element(c: *Ctx, part: []const u8, role: []const u8, name: []const u8) ?Line {
        const h = c.readHandle(part) orelse return null;
        const found = c.read("ui_find", c.print("{{\"window\":\"{s}\",\"query\":\"{s}\"}}", .{ h, name })) orelse return null;
        var it = std.mem.splitScalar(u8, found, '\n');
        while (it.next()) |raw| {
            const l = parseLine(raw) orelse continue;
            if ((role.len == 0 or std.mem.eql(u8, l.role, role)) and std.mem.indexOf(u8, l.name, name) != null) return l;
        }
        return null;
    }

    // -------------------------------------------------- the scripted solution, through the server under test

    pub fn call(c: *Ctx, name: []const u8, args: []const u8) Error![]const u8 {
        const r = try c.callAllowError(name, args);
        if (r.is_error) return c.fail("desk : {s} {s} : {s}", .{ name, args, r.text });
        return r.text;
    }

    pub fn callAllowError(c: *Ctx, name: []const u8, args: []const u8) Error!Content {
        const d = c.desk orelse return c.fail("desk : aucun serveur pour la solution scriptée", .{});
        const v = json(c.a, args);
        if (v == .null) return c.fail("desk : arguments illisibles {s}", .{args});
        return d.tool(c.a, name, v) orelse c.fail("{s}", .{d.last_error});
    }

    /// The handle of the window whose title contains `part`, in the desk's
    /// window_list, within `ms`.
    pub fn deskWindow(c: *Ctx, part: []const u8, ms: u32) Error![]const u8 {
        const until = nowMs() + ms;
        while (true) {
            const text = try c.call("window_list", "{}");
            if (handleIn(text, part)) |h| return h;
            if (nowMs() > until) return c.fail("desk : aucune fenêtre « {s} »", .{part});
            c.sleep(300);
        }
    }

    /// The id of the first element of `ui_find query` whose role is
    /// `role` (any when empty) and name contains `name`.
    pub fn findId(c: *Ctx, query: []const u8, role: []const u8, name: []const u8, window: ?[]const u8, wait_ms: u32) Error![]const u8 {
        var args: std.ArrayList(u8) = .empty;
        args.print(c.a, "{{\"query\":{f},\"wait_ms\":{d}", .{ std.json.fmt(query, .{}), wait_ms }) catch return error.OutOfMemory;
        if (window) |w| args.print(c.a, ",\"window\":\"{s}\"", .{w}) catch return error.OutOfMemory;
        args.append(c.a, '}') catch return error.OutOfMemory;
        const found = try c.call("ui_find", args.items);
        var it = std.mem.splitScalar(u8, found, '\n');
        while (it.next()) |raw| {
            const l = parseLine(raw) orelse continue;
            if ((role.len == 0 or std.mem.eql(u8, l.role, role)) and std.mem.indexOf(u8, l.name, name) != null) return l.id;
        }
        return c.fail("desk : aucun élément {s} « {s} » pour « {s} » :\n{s}", .{ role, name, query, found });
    }

    /// The first line of `ui_find query` whose role is `role` (any when
    /// empty) and name contains `name`.
    pub fn findLine(c: *Ctx, query: []const u8, role: []const u8, name: []const u8, window: ?[]const u8, wait_ms: u32) Error!Line {
        var args: std.ArrayList(u8) = .empty;
        args.print(c.a, "{{\"query\":{f},\"wait_ms\":{d}", .{ std.json.fmt(query, .{}), wait_ms }) catch return error.OutOfMemory;
        if (window) |w| args.print(c.a, ",\"window\":\"{s}\"", .{w}) catch return error.OutOfMemory;
        args.append(c.a, '}') catch return error.OutOfMemory;
        const found = try c.call("ui_find", args.items);
        var it = std.mem.splitScalar(u8, found, '\n');
        while (it.next()) |raw| {
            const l = parseLine(raw) orelse continue;
            if ((role.len == 0 or std.mem.eql(u8, l.role, role)) and std.mem.indexOf(u8, l.name, name) != null) return l;
        }
        return c.fail("desk : aucun élément {s} « {s} » pour « {s} » :\n{s}", .{ role, name, query, found });
    }

    /// A left click at the center of an element line.
    pub fn click(c: *Ctx, l: Line) Error!void {
        const r = rectOf(l) orelse return c.fail("desk : {s} sans rectangle", .{l.id});
        _ = try c.call("left_click", c.print("{{\"coordinate\":[{d},{d}]}}", .{ r[0] + @divTrunc(r[2], 2), r[1] + @divTrunc(r[3], 2) }));
    }

    /// `ui_act` whose first line must say « vérifié » (`Invoke-DeskAct`).
    pub fn act(c: *Ctx, id: []const u8, action: []const u8, value: ?[]const u8) Error![]const u8 {
        const r = try c.actAny(id, action, value);
        const first = std.mem.sliceTo(r, '\n');
        if (std.mem.indexOf(u8, first, "vérifié") == null or std.mem.indexOf(u8, first, "non vérifiable") != null)
            return c.fail("desk : {s} {s} non vérifié : {s}", .{ action, id, first });
        return r;
    }

    /// `ui_act` that only needs to succeed.
    pub fn actAny(c: *Ctx, id: []const u8, action: []const u8, value: ?[]const u8) Error![]const u8 {
        const args = if (value) |v|
            c.print("{{\"id\":\"{s}\",\"action\":\"{s}\",\"value\":{f}}}", .{ id, action, std.json.fmt(v, .{}) })
        else
            c.print("{{\"id\":\"{s}\",\"action\":\"{s}\"}}", .{ id, action });
        return c.call("ui_act", args);
    }

    pub fn key(c: *Ctx, combo: []const u8) Error!void {
        _ = try c.call("key", c.print("{{\"text\":{f}}}", .{std.json.fmt(combo, .{})}));
    }

    pub fn typeText(c: *Ctx, text: []const u8) Error!void {
        _ = try c.call("type", c.print("{{\"text\":{f}}}", .{std.json.fmt(text, .{})}));
    }

    pub fn focus(c: *Ctx, handle: []const u8) Error!void {
        _ = try c.call("window_focus", c.print("{{\"window\":\"{s}\"}}", .{handle}));
    }

    /// Waits for a window whose title starts with `prefix`; its title.
    pub fn waitTitle(c: *Ctx, prefix: []const u8, ms: u32) ?[]const u8 {
        const until = nowMs() + ms;
        while (true) {
            for (c.windows()) |w| if (std.mem.startsWith(u8, w.title, prefix)) return w.title;
            if (nowMs() > until) return null;
            c.sleep(200);
        }
    }

    /// A short command of the session (gsettings) to its end: its output,
    /// null when it fails.
    pub fn run(c: *Ctx, argv: []const []const u8) ?[]const u8 {
        const r = c.agent.call(c.a, .{ .op = "run", .argv = argv }, 15_000) orelse return null;
        if ((int(r.get("code")) orelse -1) != 0) return null;
        return std.mem.trim(u8, str(r.get("stdout")) orelse "", " \n");
    }

    /// Ends every process of the session named `exe` (one `app_launch`
    /// started, or a single-instance application).
    pub fn killApp(c: *Ctx, exe: []const u8) void {
        _ = c.agent.call(c.a, .{ .op = "kill_app", .exe = exe }, 10_000);
    }

    /// Input of the setup through the agent's server, before the decoy.
    /// Starts the setup's own server as `desk`, for `key`, `type` and
    /// `focus`; `endSetupDesk` closes it.
    pub fn setupDesk(c: *Ctx) Error!void {
        const d = try c.a.create(Desk);
        d.* = .{ .pipe = spawnPipe(c.a, c.io, c.setup_server, c.path("setup-desk.log")) catch |e| return c.fail("serveur de préparation : {t}", .{e}) };
        if (!d.initialize(c.a)) {
            d.pipe.close();
            return c.fail("serveur de préparation : {s}", .{d.last_error});
        }
        c.desk = d;
        // Its kill switch subscribes to the extension at start.
        c.sleep(800);
    }

    pub fn endSetupDesk(c: *Ctx) void {
        if (c.desk) |d| d.pipe.close();
        c.desk = null;
    }

    /// The kill switch of the agent's server arms at its first input:
    /// refused until then, for 5 s at most.
    pub fn setupInput(c: *Ctx, name: []const u8, args: []const u8) Error!void {
        const until = nowMs() + 5000;
        while (true) {
            const r = c.agent.call(c.a, .{ .op = "tool", .name = name, .arguments = json(c.a, args) }, 30_000) orelse return c.fail("préparation : {s} : {s}", .{ name, c.agent.last_error });
            const e = r.get("is_error");
            if (e == null or e.? != .bool or !e.?.bool) return;
            const text = str(r.get("text")) orelse "";
            if (std.mem.indexOf(u8, text, "Entrée réelle indisponible") == null or nowMs() > until) return c.fail("préparation : {s} {s} : {s}", .{ name, args, text });
            c.sleep(300);
        }
    }

    pub fn sleep(c: *Ctx, ms: u64) void {
        std.Io.sleep(c.io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
    }

    /// Polls `pred` every 100 ms for `ms`.
    pub fn waitFor(c: *Ctx, ms: u32, ctx: anytype, comptime pred: fn (*Ctx, @TypeOf(ctx)) bool) bool {
        const until = nowMs() + ms;
        while (true) {
            if (pred(c, ctx)) return true;
            if (nowMs() > until) return false;
            c.sleep(100);
        }
    }
};

/// The handle of the first window_list line whose title contains `part`.
pub fn handleIn(text: []const u8, part: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "0x")) continue;
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const q1 = std.mem.indexOfScalarPos(u8, line, sp, '"') orelse continue;
        const q2 = std.mem.lastIndexOfScalar(u8, line, '"') orelse continue;
        if (q2 <= q1) continue;
        if (std.mem.indexOf(u8, line[q1 + 1 .. q2], part) != null) return line[0..sp];
    }
    return null;
}

test "parseLine reads ids, roles and names" {
    const l = parseLine("  e1f menuitem \"Tout sélectionner\" @616,462,212,22").?;
    try std.testing.expectEqualStrings("e1f", l.id);
    try std.testing.expectEqualStrings("menuitem", l.role);
    try std.testing.expectEqualStrings("Tout sélectionner", l.name);
    const d = parseLine("~ e2 edit \"\" [=Bonjour] {focused} @1,2,3,4").?;
    try std.testing.expectEqualStrings("edit", d.role);
    try std.testing.expect(parseLine("display=0 scale=1.5 window=0x1") == null);
    try std.testing.expect(parseLine("… 73 nœuds élagués") == null);
}

test "handleIn finds a window by part of its title" {
    const text = "display=0 primary physical=1920x1080\n0x1 \"unicode.txt (/tmp)\" gnome-text-editor pid=1 display=0 @1,2,3,4 z=0\n0x2 \"Calculatrice\" gnome-calculator pid=2";
    try std.testing.expectEqualStrings("0x2", handleIn(text, "Calculatrice").?);
    try std.testing.expectEqualStrings("0x1", handleIn(text, "unicode.txt").?);
    try std.testing.expect(handleIn(text, "absent") == null);
}

// ---------------------------------------------------------------- pixels of a screenshot

extern fn nc_jpeg_count(data: [*]const u8, len: usize, mode: c_int, field: *const [3]c_int, landmark: *const [3]c_int, from_y: f64, counts: *[2]c_long, dims: *[2]c_uint) c_int;

pub const Counts = struct { first: i64, second: i64, width: u32, height: u32 };

fn decodeCount(a: Allocator, b64: []const u8, mode: c_int, field: [3]c_int, landmark: [3]c_int, from_y: f64) ?Counts {
    const d = std.base64.standard.Decoder;
    const n = d.calcSizeForSlice(b64) catch return null;
    const raw = a.alloc(u8, n) catch return null;
    d.decode(raw, b64) catch return null;
    var counts: [2]c_long = undefined;
    var dims: [2]c_uint = undefined;
    if (nc_jpeg_count(raw.ptr, raw.len, mode, &field, &landmark, from_y, &counts, &dims) != 0) return null;
    return .{ .first = counts[0], .second = counts[1], .width = dims[0], .height = dims[1] };
}

/// Pixels of a base64 JPEG near `field`, then near `landmark` (within 60
/// per channel, the first color that matches), as `Test-Leak` counts them.
pub fn nearColors(a: Allocator, b64: []const u8, field: [3]i32, landmark: [3]i32) ?Counts {
    return decodeCount(a, b64, 0, .{ field[0], field[1], field[2] }, .{ landmark[0], landmark[1], landmark[2] }, 0);
}

/// Dark pixels (channels summing under 240) from `from_y` of the height
/// down, as `Evals.Ink.Dark` counts them.
pub fn darkPixels(a: Allocator, b64: []const u8, from_y: f64) ?Counts {
    return decodeCount(a, b64, 1, .{ 0, 0, 0 }, .{ 0, 0, 0 }, from_y);
}

// ---------------------------------------------------------------- reading element lines

/// The value of an element line, `[=...]`, null without one.
pub fn valueOf(l: Line) ?[]const u8 {
    const at = std.mem.indexOf(u8, l.rest, "[=") orelse return null;
    const tail = l.rest[at + 2 ..];
    const end = std.mem.lastIndexOf(u8, tail, "] @") orelse std.mem.lastIndexOfScalar(u8, tail, ']') orelse return null;
    return tail[0..end];
}

/// The rectangle of an element line, `@x,y,w,h`, in screenshot pixels.
pub fn rectOf(l: Line) ?[4]i32 {
    const at = std.mem.lastIndexOfScalar(u8, l.rest, '@') orelse return null;
    var it = std.mem.tokenizeAny(u8, l.rest[at + 1 ..], ", \n");
    var out: [4]i32 = undefined;
    for (&out) |*x| x.* = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    return out;
}

test "valueOf and rectOf read an element line" {
    const l = parseLine("e2 edit \"\" [=69104] {focused} @520,357,210,31").?;
    try std.testing.expectEqualStrings("69104", valueOf(l).?);
    try std.testing.expectEqual([4]i32{ 520, 357, 210, 31 }, rectOf(l).?);
    try std.testing.expect(valueOf(parseLine("e3 button \"7\" @1,2,3,4").?) == null);
}
