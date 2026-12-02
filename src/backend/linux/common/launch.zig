//! The application launcher (US-099, decision 0014 P10, PRD T9). In server
//! mode neo-compute runs no program itself, and the seccomp filter of
//! US-119 will make that a kernel rule. `app_launch` alone has an
//! application run, by this launcher: a process forked at start, before any
//! thread and before the filter, which dies with the server
//! (`PR_SET_PDEATHSIG`). An application started by a filtered server would
//! inherit the filter through `execve` and have no network (`seccomp(2)`).
//!
//! The server sends the launcher a desktop file id, absolute paths or URIs,
//! and the Chromium accessibility flag of US-113, nothing else: the
//! launcher reads the entry itself, builds the argument vector from its
//! `Exec` (common/desktop.zig) and runs it with `posix_spawn`, without a
//! shell. When the user's systemd manager answers, the application then
//! moves to a scope of its own, `app-neocompute-<id>-<pid>.scope`
//! (`StartTransientUnit`), where the policy reads its application id
//! (US-070) as it reads GNOME's `app-gnome-<id>-<pid>.scope`. Without a
//! manager (the private bus of the test sessions) it stays in the
//! launcher's cgroup, whose application id belongs to the terminal that
//! started the server: the policy then knows it by `/proc/<pid>/exe` alone
//! (`launchedUnscoped`).
//!
//! The channel is a `SOCK_SEQPACKET` socket pair: a pipe that keeps each
//! message whole and, written with `MSG_NOSIGNAL`, never raises SIGPIPE in
//! the server when the launcher is gone. A request and its reply are
//! NUL-separated name and value pairs.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const desktop = @import("desktop.zig");
const dbus = @import("../wire/dbus.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const manager = dbus.ifaces.org_freedesktop_systemd1_Manager;

pub const max_message = 64 * 1024;
pub const max_args = 64;
/// A launch is a few system calls and one D-Bus call bounded to 1 s: a
/// launcher silent this long is stuck, and its channel is closed.
const reply_timeout_ms = 10_000;
const systemd_timeout_ms = 1000;

// ---------------------------------------------------------------- protocol

pub const Request = struct {
    /// Desktop file id (`org.gnome.TextEditor.desktop`).
    id: []const u8,
    /// Absolute paths or URIs, for the entry's field codes.
    args: []const []const u8 = &.{},
    /// US-113: start a Chromium or Electron application with its
    /// accessibility tree. Accepted and validated; nothing sets it yet.
    chromium_a11y: bool = false,
};

pub const Reply = union(enum) {
    launched: struct { pid: u32, scope: ?[]const u8 = null },
    /// A message for the model (FR-06).
    refused: []const u8,
};

fn pair(out: *std.ArrayList(u8), arena: Allocator, name: []const u8, value: []const u8) !void {
    try out.appendSlice(arena, name);
    try out.append(arena, 0);
    try out.appendSlice(arena, value);
    try out.append(arena, 0);
}

pub fn encodeRequest(arena: Allocator, r: Request) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try pair(&out, arena, "id", r.id);
    for (r.args) |a| try pair(&out, arena, "arg", a);
    try pair(&out, arena, "chromium-a11y", if (r.chromium_a11y) "on" else "off");
    return out.items;
}

/// The name and value pairs of a message, or null when it is not one.
fn pairs(arena: Allocator, bytes: []const u8) ?[]const [2][]const u8 {
    if (bytes.len == 0 or bytes[bytes.len - 1] != 0) return null;
    var items: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, bytes[0 .. bytes.len - 1], 0);
    while (it.next()) |s| items.append(arena, s) catch return null;
    if (items.items.len % 2 != 0) return null;
    const out = arena.alloc([2][]const u8, items.items.len / 2) catch return null;
    for (out, 0..) |*p, i| p.* = .{ items.items[2 * i], items.items[2 * i + 1] };
    return out;
}

pub const Decoded = union(enum) { ok: Request, invalid: []const u8 };

/// A desktop file id: a file name ending in `.desktop`, without a slash
/// or a control character.
fn validId(id: []const u8) bool {
    if (id.len <= ".desktop".len or id.len > 255 or !std.mem.endsWith(u8, id, ".desktop")) return false;
    if (id[0] == '.' or id[0] == '-') return false;
    for (id) |c| if (c == '/' or c < 0x20 or c == 0x7f) return false;
    return true;
}

/// The request in `bytes`, each field checked: one desktop file id, at
/// most 64 absolute paths or URIs, the flag `on` or `off`, and no other
/// field (P10).
pub fn decodeRequest(arena: Allocator, bytes: []const u8) Decoded {
    const fields = pairs(arena, bytes) orelse return .{ .invalid = "message mal formé" };
    var req: Request = .{ .id = "" };
    var args: std.ArrayList([]const u8) = .empty;
    var flag_seen = false;
    for (fields) |f| {
        const name = f[0];
        const value = f[1];
        if (std.mem.eql(u8, name, "id")) {
            if (req.id.len > 0) return .{ .invalid = "identifiant en double" };
            if (!validId(value)) return .{ .invalid = std.fmt.allocPrint(arena, "identifiant {s} invalide", .{value}) catch "identifiant invalide" };
            req.id = value;
        } else if (std.mem.eql(u8, name, "arg")) {
            if (args.items.len == max_args) return .{ .invalid = "plus de 64 arguments" };
            if (value.len == 0 or (value[0] != '/' and !desktop.isUri(value)))
                return .{ .invalid = std.fmt.allocPrint(arena, "chemin relatif {s}", .{value}) catch "chemin relatif" };
            args.append(arena, value) catch return .{ .invalid = "mémoire insuffisante" };
        } else if (std.mem.eql(u8, name, "chromium-a11y")) {
            if (flag_seen) return .{ .invalid = "drapeau chromium-a11y en double" };
            flag_seen = true;
            if (std.mem.eql(u8, value, "on")) req.chromium_a11y = true else if (!std.mem.eql(u8, value, "off"))
                return .{ .invalid = "drapeau chromium-a11y ni on ni off" };
        } else return .{ .invalid = std.fmt.allocPrint(arena, "champ {s} inconnu", .{name}) catch "champ inconnu" };
    }
    if (req.id.len == 0) return .{ .invalid = "identifiant absent" };
    req.args = args.items;
    return .{ .ok = req };
}

pub fn encodeReply(arena: Allocator, r: Reply) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (r) {
        .launched => |l| {
            try pair(&out, arena, "pid", try std.fmt.allocPrint(arena, "{d}", .{l.pid}));
            if (l.scope) |s| try pair(&out, arena, "scope", s);
        },
        .refused => |m| try pair(&out, arena, "refused", m),
    }
    return out.items;
}

pub fn decodeReply(arena: Allocator, bytes: []const u8) ?Reply {
    const fields = pairs(arena, bytes) orelse return null;
    if (fields.len == 0) return null;
    if (std.mem.eql(u8, fields[0][0], "refused")) return .{ .refused = fields[0][1] };
    if (!std.mem.eql(u8, fields[0][0], "pid")) return null;
    const pid = std.fmt.parseInt(u32, fields[0][1], 10) catch return null;
    var scope: ?[]const u8 = null;
    for (fields[1..]) |f| if (std.mem.eql(u8, f[0], "scope")) {
        scope = f[1];
    };
    return .{ .launched = .{ .pid = pid, .scope = scope } };
}

// ---------------------------------------------------------------- what the launcher does

fn refusal(arena: Allocator, comptime f: []const u8, args: anytype) Reply {
    return .{ .refused = std.fmt.allocPrint(arena, f, args) catch "Lanceur : mémoire insuffisante. Aucune application lancée." };
}

/// Answers one request: the entry read from the data directories, its
/// command built, then `runner.spawn` and `runner.place`. A request that
/// breaks the protocol, an id absent from the catalog or an entry that
/// cannot run is refused before `spawn`.
pub fn handle(arena: Allocator, env: *const Environ.Map, bytes: []const u8, runner: anytype) Reply {
    const req = switch (decodeRequest(arena, bytes)) {
        .ok => |r| r,
        .invalid => |why| return refusal(arena, "Lanceur : requête refusée ({s}). Aucune application lancée.", .{why}),
    };
    const entries = desktop.enumerate(arena, env) catch return refusal(arena, "Lanceur : mémoire insuffisante. Aucune application lancée.", .{});
    const absent = refusal(arena, "Lanceur : {s} absent du catalogue. Aucune application lancée.", .{req.id});
    const e = desktop.find(entries, req.id) orelse return absent;
    // The catalog lists entries shown in menus; a document's handler may
    // be hidden from them (NoDisplay) and still open it.
    const usable = if (req.args.len == 0) e.listed(arena, env, desktop.currentDesktops(arena, env)) else e.installed(arena, env);
    if (!usable) return absent;
    const cmd = switch (desktop.command(arena, env, e, req.args) catch return refusal(arena, "Lanceur : mémoire insuffisante. Aucune application lancée.", .{})) {
        .ok => |ok| ok,
        .refused => |r| return .{ .refused = r.message(arena, e) },
    };
    // US-113: a Chromium or Electron program starts with its accessibility
    // on, unless a browser process of it already runs without: the new
    // window would join that process and ignore its flags.
    var argv = cmd.argv;
    var a11y_env: []const []const u8 = &.{};
    if (req.chromium_a11y) if (chromiumDir(arena, cmd.program)) |dir| {
        if (runner.runningWithoutA11y(arena, dir, profileRoot(argv, env))) return refusal(arena, "{s} tourne déjà sans accessibilité : la nouvelle fenêtre rejoint ce processus. Ferme {s} puis relance-le par app_launch.", .{ shortName(e), shortName(e) });
        const with = arena.alloc([]const u8, argv.len + 1) catch return refusal(arena, "Lanceur : mémoire insuffisante. Aucune application lancée.", .{});
        with[0] = argv[0];
        with[1] = chromium_flag;
        @memcpy(with[2..], argv[1..]);
        argv = with;
        a11y_env = &.{chromium_env};
    };
    const pid = runner.spawn(arena, cmd.program, argv, e.work_dir, a11y_env) catch |err|
        return refusal(arena, "Lancement de {s} impossible ({t}) : vérifie que l'application est installée.", .{ if (e.name.len > 0) e.name else e.id, err });
    return .{ .launched = .{ .pid = pid, .scope = runner.place(arena, e.appId(), pid) } };
}

// ---------------------------------------------------------------- Chromium

/// US-113: what turns a Chromium or Electron application's tree on.
pub const chromium_flag = "--force-renderer-accessibility";
pub const chromium_env = "ACCESSIBILITY_ENABLED=1";

/// The directory of a Chromium or Electron program: the one of its real
/// path, when `resources.pak` or `chrome_100_percent.pak` lies there (A46:
/// Chrome's wrapper script, Helium's, Cursor's executable).
pub fn chromiumDir(arena: Allocator, program: []const u8) ?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = arena.dupeSentinel(u8, program, 0) catch return null;
    const real = std.c.realpath(path_z, &buf) orelse return null;
    const dir = std.fs.path.dirname(std.mem.sliceTo(real, 0)) orelse return null;
    for ([_][]const u8{ "resources.pak", "chrome_100_percent.pak" }) |pak| {
        const p = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, pak }, 0) catch return null;
        if (linux.errno(linux.access(p, linux.F_OK)) == .SUCCESS) return arena.dupe(u8, dir) catch null;
    }
    return null;
}

/// Where the profile a launch of `argv` opens lies: its `--user-data-dir`,
/// else somewhere under the launcher's HOME (Chrome's `~/.config`, an
/// Electron application's userData). A new window joins only a browser
/// process of that profile: one of another session (a test session's own
/// HOME) or of another `--user-data-dir` starts apart. Null without HOME:
/// every browser process of the program counts.
pub fn profileRoot(argv: []const []const u8, env: *const Environ.Map) ?[]const u8 {
    const flag = "--user-data-dir=";
    for (argv[1..]) |a| if (std.mem.startsWith(u8, a, flag)) return std.mem.trimEnd(u8, a[flag.len..], "/");
    return if (env.get("HOME")) |h| std.mem.trimEnd(u8, h, "/") else null;
}

/// The name the refusal gives: Chrome for Google Chrome, else the entry's.
fn shortName(e: desktop.Entry) []const u8 {
    if (std.mem.startsWith(u8, e.name, "Google ")) return e.name["Google ".len..];
    return if (e.name.len > 0) e.name else e.id;
}

/// Whether a browser process of the Chromium program in `dir` runs
/// without accessibility: its executable in `dir` and not the crash
/// handler, no `--type=` (a renderer or a helper) and no flag in its
/// command line, and, given `profile` (`profileRoot`), a file of its own
/// open under it: its environment is lost (below), the files its profile
/// keeps open tell which profile it serves. Chromium writes
/// its process title over its argv and environment: the command line then
/// reads as one string joined by spaces, and the environment is lost, so
/// the flag alone tells (the launcher always adds both). Only this user's
/// processes are readable.
pub fn browserWithoutA11y(arena: Allocator, dir: []const u8, profile: ?[]const u8) bool {
    const proc_fd = linux.open("/proc", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(proc_fd) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(proc_fd));
    var dents: [8192]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(@intCast(proc_fd), &dents, dents.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return false;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) linux.dirent64 = @ptrCast(&dents[off]);
            off += d.reclen;
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&d.name)), 0);
            const pid = std.fmt.parseInt(u32, name, 10) catch continue;
            if (browserWithout(arena, pid, dir, profile)) return true;
        }
    }
}

fn browserWithout(arena: Allocator, pid: u32, dir: []const u8, profile: ?[]const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_link = std.fmt.allocPrintSentinel(arena, "/proc/{d}/exe", .{pid}, 0) catch return false;
    const n = linux.readlink(exe_link, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return false;
    const exe = buf[0..n];
    if (!std.mem.eql(u8, std.fs.path.dirname(exe) orelse "", dir)) return false;
    if (!browserExe(exe)) return false;
    const cmdline = readProc(arena, pid, "cmdline") orelse return false;
    if (rendersA11y(cmdline)) return false;
    return if (profile) |root| holdsUnder(arena, pid, root) else true;
}

/// Whether process `pid` has a file open under `root`.
fn holdsUnder(arena: Allocator, pid: u32, root: []const u8) bool {
    const fd_dir = std.fmt.allocPrintSentinel(arena, "/proc/{d}/fd", .{pid}, 0) catch return false;
    const dfd = linux.open(fd_dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dfd) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(dfd));
    var dents: [8192]u8 align(8) = undefined;
    var target: [std.fs.max_path_bytes]u8 = undefined;
    while (true) {
        const n = linux.getdents64(@intCast(dfd), &dents, dents.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return false;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) linux.dirent64 = @ptrCast(&dents[off]);
            off += d.reclen;
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&d.name)), 0);
            if (name[0] == '.') continue;
            const link = std.fmt.allocPrintSentinel(arena, "/proc/{d}/fd/{s}", .{ pid, name }, 0) catch return false;
            const len = linux.readlink(link, &target, target.len);
            if (linux.errno(len) != .SUCCESS) continue;
            if (under(target[0..len], root)) return true;
        }
    }
}

fn under(path: []const u8, root: []const u8) bool {
    return std.mem.startsWith(u8, path, root) and (path.len == root.len or path[root.len] == '/');
}

test "a browser counts for the profile it holds files under" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "profile");
    const f = try tmp.dir.createFile(io, "profile/Cookies", .{});
    defer f.close(io);
    const self: u32 = @intCast(linux.getpid());
    const profile = try std.fs.path.join(a, &.{ root, "profile" });
    try testing.expect(holdsUnder(a, self, profile));
    try testing.expect(!holdsUnder(a, self, try std.fs.path.join(a, &.{ root, "prof" })));
    try testing.expect(!holdsUnder(a, self, try std.fs.path.join(a, &.{ root, "other" })));
    var env: Environ.Map = .init(a);
    try env.put("HOME", "/run/user/1000/nc-x/home/");
    try testing.expectEqualStrings("/run/user/1000/nc-x/home", profileRoot(&.{ "chrome", "file:///p" }, &env).?);
    try testing.expectEqualStrings("/tmp/p", profileRoot(&.{ "chrome", "--user-data-dir=/tmp/p/", "file:///p" }, &env).?);
    env.clearRetainingCapacity();
    try testing.expectEqual(@as(?[]const u8, null), profileRoot(&.{"chrome"}, &env));
}

/// Whether an executable of a Chromium directory may be its browser: not
/// the crash handler, which every Chrome and Electron process starts
/// beside it (two of them, measured in a `gnome` session) and whose
/// command line carries neither `--type=` nor the flag.
fn browserExe(exe: []const u8) bool {
    return !std.mem.endsWith(u8, std.fs.path.basename(exe), "crashpad_handler");
}

test "the crash handler beside a Chromium browser is not a browser" {
    try testing.expect(!browserExe("/opt/google/chrome/chrome_crashpad_handler"));
    try testing.expect(!browserExe("/usr/share/cursor/chrome_crashpad_handler"));
    try testing.expect(browserExe("/opt/google/chrome/chrome"));
    try testing.expect(browserExe("/usr/share/cursor/cursor"));
}

/// Whether a command line, NUL-separated or rewritten as one string,
/// is a helper's (`--type=`) or carries the accessibility flag.
fn rendersA11y(cmdline: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, cmdline, "\x00 ");
    while (it.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--type=")) return true;
        if (std.mem.eql(u8, arg, chromium_flag)) return true;
    }
    return false;
}

test "a Chromium command line is read whether its title was rewritten or not" {
    try testing.expect(rendersA11y("/opt/google/chrome/chrome\x00--force-renderer-accessibility\x00"));
    try testing.expect(rendersA11y("/opt/google/chrome/chrome --type=renderer --lang=fr"));
    try testing.expect(rendersA11y("/opt/google/chrome/chrome --user-data-dir=/x --force-renderer-accessibility file:///p"));
    try testing.expect(!rendersA11y("/opt/google/chrome/chrome --user-data-dir=/x file:///p"));
    try testing.expect(!rendersA11y("/opt/google/chrome/chrome\x00--user-data-dir=/x\x00"));
}

/// A file of /proc read to its end (they report a size of 0).
fn readProc(arena: Allocator, pid: u32, file: []const u8) ?[]const u8 {
    const path = std.fmt.allocPrintSentinel(arena, "/proc/{d}/{s}", .{ pid, file }, 0) catch return null;
    const fd = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    var out: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (out.items.len < 1 << 20) {
        const r = linux.read(@intCast(fd), &chunk, chunk.len);
        if (linux.errno(r) != .SUCCESS or r == 0) break;
        out.appendSlice(arena, chunk[0..r]) catch return null;
    }
    return out.items;
}

// ---------------------------------------------------------------- systemd

/// systemd's unit name escaping: letters, digits, `:`, `_` and a `.` that
/// does not start the name stay, any other byte becomes `\xNN`
/// (`proton-pass` gives `proton\x2dpass`).
fn escapeUnit(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c) or c == ':' or c == '_' or (c == '.' and i > 0)) {
            try out.append(arena, c);
        } else try out.print(arena, "\\x{x:0>2}", .{c});
    }
    return out.items;
}

pub fn scopeName(arena: Allocator, app_id: []const u8, pid: u32) ![]const u8 {
    return std.fmt.allocPrint(arena, "app-neocompute-{s}-{d}.scope", .{ try escapeUnit(arena, app_id), pid });
}

const Prop = struct { []const u8, dbus.Variant };
const Aux = struct { []const u8, []const Prop };

/// Moves `pid` into a new scope of the user's systemd manager on bus `c`,
/// as GNOME Shell does for the applications it starts. Null when the
/// manager does not answer within 1 s or refuses.
pub fn placeOn(c: *dbus.Connection, arena: Allocator, app_id: []const u8, pid: u32) ?[]const u8 {
    const unit = scopeName(arena, app_id, pid) catch return null;
    const props = [_]Prop{
        .{ "Description", dbus.Variant.of(arena, @as([]const u8, "Application launched by neo-compute")) catch return null },
        .{ "PIDs", dbus.Variant.of(arena, @as([]const u32, &.{pid})) catch return null },
        .{ "CollectMode", dbus.Variant.of(arena, @as([]const u8, "inactive-or-failed")) catch return null },
    };
    _ = c.callTyped(arena, "org.freedesktop.systemd1", "/org/freedesktop/systemd1", manager.StartTransientUnit, .{
        unit,
        @as([]const u8, "fail"),
        @as([]const Prop, &props),
        @as([]const Aux, &.{}),
    }, struct { dbus.ObjectPath }, systemd_timeout_ms) catch return null;
    return unit;
}

// ---------------------------------------------------------------- posix_spawn

/// glibc's `posix_spawnattr_t` (336 bytes on x86_64 and aarch64) and
/// `posix_spawn_file_actions_t` (80), opaque here, with room to spare.
const SpawnAttr = extern struct { bytes: [512]u8 align(16) = undefined };
const FileActions = extern struct { bytes: [256]u8 align(16) = undefined };

extern "c" fn posix_spawn(pid: *c_int, path: [*:0]const u8, actions: ?*const FileActions, attr: ?*const SpawnAttr, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn posix_spawnattr_init(attr: *SpawnAttr) c_int;
extern "c" fn posix_spawnattr_destroy(attr: *SpawnAttr) c_int;
extern "c" fn posix_spawnattr_setflags(attr: *SpawnAttr, flags: c_short) c_int;
extern "c" fn posix_spawnattr_setsigdefault(attr: *SpawnAttr, set: *const std.c.sigset_t) c_int;
extern "c" fn posix_spawnattr_setsigmask(attr: *SpawnAttr, set: *const std.c.sigset_t) c_int;
extern "c" fn posix_spawn_file_actions_init(actions: *FileActions) c_int;
extern "c" fn posix_spawn_file_actions_destroy(actions: *FileActions) c_int;
extern "c" fn posix_spawn_file_actions_addopen(actions: *FileActions, fd: c_int, path: [*:0]const u8, oflag: c_int, mode: c_uint) c_int;

/// glibc's <spawn.h>.
const SPAWN_SETSIGDEF = 0x04;
const SPAWN_SETSIGMASK = 0x08;
const SPAWN_SETSID = 0x80;

const SpawnError = error{ OutOfMemory, WorkDir, Spawn } || error{SystemResources};

/// The real runner of the launcher process.
const Real = struct {
    env: *const Environ.Map,

    /// Starts `program` with `argv` and the server's environment, in a
    /// session of its own (no terminal signal reaches it), every signal
    /// back to its default and none blocked, its standard streams on
    /// /dev/null: the launcher's descriptors are close-on-exec.
    pub fn spawn(self: Real, arena: Allocator, program: []const u8, argv: []const []const u8, work_dir: ?[]const u8, extra_env: []const []const u8) !u32 {
        const path_z = try arena.dupeSentinel(u8, program, 0);
        const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, 0..) |a, i| argv_z[i] = try arena.dupeSentinel(u8, a, 0);
        const keys = self.env.keys();
        const values = self.env.values();
        const envp = try arena.allocSentinel(?[*:0]const u8, keys.len + extra_env.len, null);
        for (keys, values, 0..) |k, v, i| envp[i] = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ k, v }, 0);
        for (extra_env, keys.len..) |kv, i| envp[i] = try arena.dupeSentinel(u8, kv, 0);

        var attr: SpawnAttr = .{};
        if (posix_spawnattr_init(&attr) != 0) return error.SystemResources;
        defer _ = posix_spawnattr_destroy(&attr);
        var all: std.c.sigset_t = undefined;
        var none: std.c.sigset_t = undefined;
        _ = std.c.sigfillset(&all);
        _ = std.c.sigemptyset(&none);
        if (posix_spawnattr_setsigdefault(&attr, &all) != 0 or posix_spawnattr_setsigmask(&attr, &none) != 0 or
            posix_spawnattr_setflags(&attr, SPAWN_SETSIGDEF | SPAWN_SETSIGMASK | SPAWN_SETSID) != 0) return error.SystemResources;
        var actions: FileActions = .{};
        if (posix_spawn_file_actions_init(&actions) != 0) return error.SystemResources;
        defer _ = posix_spawn_file_actions_destroy(&actions);
        for ([_]c_int{ 0, 1, 2 }) |fd| {
            const flags: c_int = if (fd == 0) 0 else 1; // O_RDONLY, O_WRONLY
            if (posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", flags, 0) != 0) return error.SystemResources;
        }
        // The entry's working directory (`Path`): the launcher has one
        // thread, so it changes its own for the spawn and comes back.
        var back: i32 = -1;
        defer if (back >= 0) {
            _ = linux.fchdir(back);
            _ = linux.close(back);
        };
        if (work_dir) |dir| {
            const rc = linux.open(".", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
            if (linux.errno(rc) != .SUCCESS) return error.WorkDir;
            back = @intCast(rc);
            const dir_z = try arena.dupeSentinel(u8, dir, 0);
            if (linux.errno(linux.chdir(dir_z)) != .SUCCESS) return error.WorkDir;
        }
        var pid: c_int = 0;
        if (posix_spawn(&pid, path_z, &actions, &attr, argv_z, envp) != 0) return error.Spawn;
        return @intCast(pid);
    }

    pub fn runningWithoutA11y(self: Real, arena: Allocator, dir: []const u8, profile: ?[]const u8) bool {
        _ = self;
        return browserWithoutA11y(arena, dir, profile);
    }

    pub fn place(self: Real, arena: Allocator, app_id: []const u8, pid: u32) ?[]const u8 {
        var c = dbus.Connection.session(std.heap.page_allocator, self.env, systemd_timeout_ms) catch return null;
        defer c.deinit();
        return placeOn(&c, arena, app_id, pid);
    }
};

// ---------------------------------------------------------------- the launcher process

const Channel = struct { fd: i32, pid: i32 };

/// The server's end of the channel and the launcher's pid, set once by
/// `start`.
var channel: ?Channel = null;
var broken = std.atomic.Value(bool).init(false);
var lock: std.atomic.Mutex = .unlocked;

const absent_text = "Lanceur d'applications absent : seul le serveur en crée un, à son démarrage. Aucune application lancée.";
const threads_text = "Lanceur d'applications absent : le processus avait déjà des fils à son démarrage. Redémarre neo-compute. Aucune application lancée.";
const stopped_text = "Lanceur d'applications arrêté : redémarre neo-compute. Aucune application lancée.";
var why_absent: []const u8 = absent_text;

/// The number of threads of this process (`/proc/self/status`).
fn threadCount() ?u32 {
    var buf: [4096]u8 = undefined;
    const rc = linux.open("/proc/self/status", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = linux.read(fd, buf[len..].ptr, buf.len - len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        len += n;
    }
    const at = std.mem.indexOf(u8, buf[0..len], "\nThreads:") orelse return null;
    const rest = std.mem.trimStart(u8, buf[at + "\nThreads:".len .. len], " \t");
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

/// Creates the launcher: called by `main` at start, before any thread
/// (checked: a process with a second thread gets none, since a fork
/// copies only the calling thread and the locks the others hold).
pub fn start(env: *const Environ.Map) void {
    if (channel != null) return;
    if ((threadCount() orelse 1) != 1) {
        why_absent = threads_text;
        std.debug.print("neo-compute: no application launcher: the process already runs threads\n", .{});
        return;
    }
    var sv: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &sv)) != .SUCCESS) {
        std.debug.print("neo-compute: no application launcher: socketpair failed\n", .{});
        return;
    }
    const parent = linux.getpid();
    const pid = std.c.fork();
    if (pid < 0) {
        _ = linux.close(sv[0]);
        _ = linux.close(sv[1]);
        std.debug.print("neo-compute: no application launcher: fork failed\n", .{});
        return;
    }
    if (pid == 0) {
        _ = linux.close(sv[0]);
        launcherMain(sv[1], parent, env);
    }
    _ = linux.close(sv[1]);
    channel = .{ .fd = sv[0], .pid = pid };
}

fn launcherMain(fd_in: i32, parent: linux.pid_t, env: *const Environ.Map) noreturn {
    // Dies with the server, never outlives it: and a server that died
    // before this line leaves the launcher a child of another process.
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @intCast(@backingInt(posix.SIG.KILL)), 0, 0, 0);
    if (linux.getppid() != parent) linux.exit_group(0);
    // The channel on descriptor 3, every other one of the server closed,
    // stdin and stdout on /dev/null: the launcher never holds the client's
    // pipes. stderr stays, for its own diagnostics.
    var fd = fd_in;
    if (fd != 3) {
        if (linux.errno(linux.dup3(fd, 3, @bitCast(linux.O{ .CLOEXEC = true }))) != .SUCCESS) linux.exit_group(1);
        _ = linux.close(fd);
        fd = 3;
    }
    _ = linux.close_range(4, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false });
    const null_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(null_rc) == .SUCCESS) {
        const nfd: i32 = @intCast(null_rc);
        _ = linux.dup2(nfd, 0);
        _ = linux.dup2(nfd, 1);
        if (nfd > 2) _ = linux.close(nfd);
    }
    // A Ctrl+C in the terminal reaches the server's process group: the
    // server stops on it, the launcher follows through its death signal.
    // SIGCHLD ignored: the kernel reaps the applications that end, so none
    // stays a zombie of the launcher. posix_spawn gives each application
    // the default disposition of every signal back.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    for ([_]posix.SIG{ .INT, .HUP, .CHLD }) |sig| posix.sigaction(sig, &ignore, null);
    serve(fd, env);
    linux.exit_group(0);
}

/// The launcher's loop: one request, one reply, until the server closes
/// its end.
fn serve(fd: i32, env: *const Environ.Map) void {
    const buf = std.heap.page_allocator.alloc(u8, max_message) catch return;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const runner: Real = .{ .env = env };
    while (true) {
        _ = arena.reset(.retain_capacity);
        const n = linux.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return,
        }
        if (n == 0) return;
        const reply = handle(arena.allocator(), env, buf[0..n], runner);
        const bytes = encodeReply(arena.allocator(), reply) catch continue;
        if (linux.errno(linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0)) != .SUCCESS) return;
    }
}

// ---------------------------------------------------------------- the server's side

/// The launcher's pid, or null when there is none.
pub fn launcherPid() ?u32 {
    const c = channel orelse return null;
    return @intCast(c.pid);
}

pub const Exchange = union(enum) { reply: []const u8, failed: []const u8 };

/// Sends `bytes` as one request and returns the reply's bytes, or why
/// there is none: the launcher is absent, gone or silent for 10 s (its
/// channel is then closed for good). The selftest sends raw requests
/// through it.
pub fn exchange(arena: Allocator, bytes: []const u8) Exchange {
    const c = channel orelse return .{ .failed = why_absent };
    while (!lock.tryLock()) _ = linux.nanosleep(&.{ .sec = 0, .nsec = std.time.ns_per_ms }, null);
    defer lock.unlock();
    if (broken.load(.acquire)) return .{ .failed = stopped_text };
    if (bytes.len > max_message) return .{ .failed = "Lanceur : requête trop longue. Aucune application lancée." };
    if (linux.errno(linux.sendto(c.fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0)) != .SUCCESS) return fail();
    var pfd = [1]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const rc = linux.poll(&pfd, 1, reply_timeout_ms);
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return fail(),
        }
    }
    if (pfd[0].revents & linux.POLL.IN == 0) return fail();
    const buf = arena.alloc(u8, max_message) catch return .{ .failed = "Mémoire insuffisante : réessaie." };
    const n = linux.recvfrom(c.fd, buf.ptr, buf.len, 0, null, null);
    if (linux.errno(n) != .SUCCESS or n == 0) return fail();
    return .{ .reply = buf[0..n] };
}

fn fail() Exchange {
    broken.store(true, .release);
    if (channel) |c| _ = linux.close(c.fd);
    return .{ .failed = stopped_text };
}

/// Asks the launcher for `r`. A launch without a scope is remembered, so
/// that the policy knows its process by its executable (`launchedUnscoped`).
pub fn request(arena: Allocator, r: Request) Reply {
    const bytes = encodeRequest(arena, r) catch return .{ .refused = "Mémoire insuffisante : réessaie." };
    const got = switch (exchange(arena, bytes)) {
        .reply => |b| b,
        .failed => |why| return .{ .refused = why },
    };
    const reply = decodeReply(arena, got) orelse return .{ .refused = "Lanceur : réponse illisible. Aucune application lancée." };
    switch (reply) {
        .launched => |l| if (l.scope == null) noteUnscoped(l.pid),
        .refused => {},
    }
    return reply;
}

/// The last processes the launcher started without a scope.
var unscoped: [64]std.atomic.Value(u32) = @splat(.init(0));
var unscoped_next = std.atomic.Value(u32).init(0);

fn noteUnscoped(pid: u32) void {
    const i = unscoped_next.fetchAdd(1, .monotonic) % unscoped.len;
    unscoped[i].store(pid, .release);
}

/// Whether `pid` is a process the launcher started without a scope: its
/// cgroup is the launcher's, whose application id names the terminal that
/// started the server, not this application.
pub fn launchedUnscoped(pid: u32) bool {
    if (pid == 0) return false;
    for (&unscoped) |*slot| if (slot.load(.acquire) == pid) return true;
    return false;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A runner that records what the launcher would run.
const Recorder = struct {
    spawned: u32 = 0,
    argv: []const []const u8 = &.{},
    env: []const []const u8 = &.{},
    chromium_running: bool = false,
    profile: ?[]const u8 = null,
    placed: ?[]const u8 = null,

    pub fn spawn(self: *Recorder, arena: Allocator, program: []const u8, argv: []const []const u8, work_dir: ?[]const u8, extra_env: []const []const u8) !u32 {
        _ = .{ arena, program, work_dir };
        self.spawned += 1;
        self.argv = argv;
        self.env = extra_env;
        return 4242;
    }

    pub fn runningWithoutA11y(self: *Recorder, arena: Allocator, dir: []const u8, profile: ?[]const u8) bool {
        _ = .{ arena, dir };
        self.profile = profile;
        return self.chromium_running;
    }

    pub fn place(self: *Recorder, arena: Allocator, app_id: []const u8, pid: u32) ?[]const u8 {
        _ = self;
        _ = .{ arena, app_id, pid };
        return null;
    }
};

const Catalog = struct {
    tmp: testing.TmpDir,
    env: Environ.Map,

    fn init(a: Allocator) !Catalog {
        const io = testing.io;
        var c: Catalog = .{ .tmp = testing.tmpDir(.{}), .env = .init(a) };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = try a.dupe(u8, buf[0..try c.tmp.dir.realPath(io, &buf)]);
        try c.tmp.dir.createDirPath(io, "applications");
        const files = [_][2][]const u8{
            .{ "applications/org.neocompute.Ok.desktop", "[Desktop Entry]\nType=Application\nName=Essai\nExec=sh -c true %F\n" },
            .{ "applications/org.neocompute.Term.desktop", "[Desktop Entry]\nType=Application\nName=Console\nExec=sh\nTerminal=true\n" },
            .{ "applications/org.neocompute.Code.desktop", "[Desktop Entry]\nType=Application\nName=Code\nExec=sh %z\n" },
            .{ "applications/org.neocompute.Quiet.desktop", "[Desktop Entry]\nType=Application\nName=Discret\nExec=sh %f\nNoDisplay=true\n" },
        };
        for (files) |f| try c.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        try c.env.put("PATH", "/usr/bin:/bin");
        try c.env.put("XDG_DATA_HOME", root);
        try c.env.put("XDG_DATA_DIRS", "/nonexistent");
        return c;
    }
};

test "a Chromium program starts with its accessibility on, unless it already runs without" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cat = try Catalog.init(a);
    const io = testing.io;
    // A program with resources.pak beside it, as Chrome's wrapper has.
    try cat.tmp.dir.createDirPath(io, "chromium");
    try cat.tmp.dir.writeFile(io, .{ .sub_path = "chromium/resources.pak", .data = "" });
    try cat.tmp.dir.writeFile(io, .{ .sub_path = "chromium/browser", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try cat.tmp.dir.realPath(io, &buf)];
    const entry = try std.fmt.allocPrint(a, "[Desktop Entry]\nType=Application\nName=Google Chrome\nExec={s}/chromium/browser %U\n", .{root});
    try cat.tmp.dir.writeFile(io, .{ .sub_path = "applications/org.neocompute.Chrome.desktop", .data = entry });
    try cat.env.put("HOME", "/home/u");
    var rec: Recorder = .{};
    const on = handle(a, &cat.env, try encodeRequest(a, .{ .id = "org.neocompute.Chrome.desktop", .chromium_a11y = true }), &rec);
    try testing.expect(on == .launched);
    // Only a browser of the profile this launch opens counts.
    try testing.expectEqualStrings("/home/u", rec.profile.?);
    try testing.expectEqualStrings(chromium_flag, rec.argv[1]);
    try testing.expectEqual(@as(usize, 1), rec.env.len);
    try testing.expectEqualStrings(chromium_env, rec.env[0]);
    // The flag off, or a program that is not Chromium: unchanged.
    _ = handle(a, &cat.env, try encodeRequest(a, .{ .id = "org.neocompute.Chrome.desktop" }), &rec);
    try testing.expectEqual(@as(usize, 1), rec.argv.len);
    try testing.expectEqual(@as(usize, 0), rec.env.len);
    _ = handle(a, &cat.env, try encodeRequest(a, .{ .id = "org.neocompute.Ok.desktop", .chromium_a11y = true }), &rec);
    try testing.expectEqualStrings("-c", rec.argv[1]);
    try testing.expectEqual(@as(usize, 0), rec.env.len);
    // A browser process of it already runs without: refused, not started.
    rec.chromium_running = true;
    const spawned = rec.spawned;
    const joined = handle(a, &cat.env, try encodeRequest(a, .{ .id = "org.neocompute.Chrome.desktop", .chromium_a11y = true }), &rec);
    try testing.expectEqualStrings("Chrome tourne déjà sans accessibilité : la nouvelle fenêtre rejoint ce processus. Ferme Chrome puis relance-le par app_launch.", joined.refused);
    try testing.expectEqual(spawned, rec.spawned);
}

fn raw(a: Allocator, fields: []const [2][]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (fields) |f| try pair(&out, a, f[0], f[1]);
    return out.items;
}

test "the launcher rejects an id absent from the catalog, a relative path or an unknown field, and runs nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cat: Catalog = try .init(a);
    defer cat.tmp.cleanup();
    var rec: Recorder = .{};
    const cases = [_]struct { fields: []const [2][]const u8, want: []const u8 }{
        .{ .fields = &.{.{ "id", "org.neocompute.Absent.desktop" }}, .want = "Lanceur : org.neocompute.Absent.desktop absent du catalogue. Aucune application lancée." },
        .{ .fields = &.{ .{ "id", "org.neocompute.Ok.desktop" }, .{ "arg", "notes.txt" } }, .want = "Lanceur : requête refusée (chemin relatif notes.txt). Aucune application lancée." },
        .{ .fields = &.{ .{ "id", "org.neocompute.Ok.desktop" }, .{ "exec", "/bin/sh -c id" } }, .want = "Lanceur : requête refusée (champ exec inconnu). Aucune application lancée." },
        .{ .fields = &.{ .{ "id", "org.neocompute.Ok.desktop" }, .{ "chromium-a11y", "yes" } }, .want = "Lanceur : requête refusée (drapeau chromium-a11y ni on ni off). Aucune application lancée." },
        .{ .fields = &.{.{ "id", "../../bin/sh.desktop" }}, .want = "Lanceur : requête refusée (identifiant ../../bin/sh.desktop invalide). Aucune application lancée." },
        .{ .fields = &.{ .{ "id", "org.neocompute.Ok.desktop" }, .{ "id", "org.neocompute.Term.desktop" } }, .want = "Lanceur : requête refusée (identifiant en double). Aucune application lancée." },
        .{ .fields = &.{.{ "arg", "/tmp/x" }}, .want = "Lanceur : requête refusée (identifiant absent). Aucune application lancée." },
        // A hidden handler opens documents, never alone from the catalog.
        .{ .fields = &.{.{ "id", "org.neocompute.Quiet.desktop" }}, .want = "Lanceur : org.neocompute.Quiet.desktop absent du catalogue. Aucune application lancée." },
        .{ .fields = &.{.{ "id", "org.neocompute.Term.desktop" }}, .want = "Console s'ouvre dans un terminal : refusé, aucun outil de commande (FR-11)." },
        .{ .fields = &.{.{ "id", "org.neocompute.Code.desktop" }}, .want = "Entrée org.neocompute.Code.desktop invalide : code %z inconnu." },
    };
    for (cases) |c| {
        const reply = handle(a, &cat.env, try raw(a, c.fields), &rec);
        try testing.expectEqualStrings(c.want, reply.refused);
    }
    // Not a message at all: no final NUL, an odd count.
    try testing.expect(handle(a, &cat.env, "id\x00x", &rec) == .refused);
    try testing.expect(handle(a, &cat.env, "id\x00", &rec) == .refused);
    try testing.expectEqual(@as(u32, 0), rec.spawned);
    // A valid request runs its entry's command, paths and URIs passed on.
    const ok = handle(a, &cat.env, try encodeRequest(a, .{ .id = "org.neocompute.Ok.desktop", .args = &.{ "/tmp/a b", "https://example.org/" } }), &rec);
    try testing.expectEqual(@as(u32, 4242), ok.launched.pid);
    try testing.expectEqual(@as(u32, 1), rec.spawned);
    try testing.expectEqualStrings("sh", rec.argv[0]);
    try testing.expectEqualStrings("/tmp/a b", rec.argv[3]);
    try testing.expectEqual(@as(usize, 4), rec.argv.len);
    const quiet = handle(a, &cat.env, try encodeRequest(a, .{ .id = "org.neocompute.Quiet.desktop", .args = &.{"/tmp/x"} }), &rec);
    try testing.expect(quiet == .launched);
}

test "requests and replies survive their encoding" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = decodeRequest(a, try encodeRequest(a, .{ .id = "org.gnome.TextEditor.desktop", .args = &.{ "/home/a/n.txt", "file:///x" }, .chromium_a11y = true })).ok;
    try testing.expectEqualStrings("org.gnome.TextEditor.desktop", r.id);
    try testing.expectEqual(@as(usize, 2), r.args.len);
    try testing.expect(r.chromium_a11y);
    const l = decodeReply(a, try encodeReply(a, .{ .launched = .{ .pid = 77, .scope = "app-neocompute-x-77.scope" } })).?;
    try testing.expectEqualStrings("app-neocompute-x-77.scope", l.launched.scope.?);
    try testing.expectEqualStrings("non", decodeReply(a, try encodeReply(a, .{ .refused = "non" })).?.refused);
    try testing.expect(decodeReply(a, "pid\x00x\x00") == null);
}

test "a scope name escapes the id as systemd does and gives it back to the policy (US-070)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const proc = @import("proc.zig");
    for ([_][2][]const u8{
        .{ "org.gnome.TextEditor", "app-neocompute-org.gnome.TextEditor-42.scope" },
        .{ "proton-pass", "app-neocompute-proton\\x2dpass-42.scope" },
        .{ "google-chrome", "app-neocompute-google\\x2dchrome-42.scope" },
    }) |c| {
        const unit = try scopeName(a, c[0], 42);
        try testing.expectEqualStrings(c[1], unit);
        const cgroup = try std.fmt.allocPrint(a, "0::/user.slice/user-1000.slice/user@1000.service/app.slice/{s}\n", .{unit});
        try testing.expectEqualStrings(c[0], proc.appIdFromCgroup(a, cgroup).?);
    }
}

test "StartTransientUnit moves the pid into its scope on the user's manager" {
    const PrivateBus = @import("test_processes").PrivateBus;
    var b: PrivateBus = undefined;
    b.start() catch |e| if (e == error.FileNotFound) return error.SkipZigTest else return e;
    defer b.stop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A systemd manager that answers with a job.
    var sd = try dbus.Connection.open(testing.allocator, b.address, 2000);
    var sd_open = true;
    defer if (sd_open) sd.deinit();
    try testing.expect(try sd.requestName(a, "org.freedesktop.systemd1", 1000));
    const Seen = struct { name: []const u8 = "", mode: []const u8 = "", pids: []const u32 = &.{}, props: usize = 0 };
    const Serve = struct {
        fn run(c: *dbus.Connection, seen: *Seen, sa: Allocator) void {
            while (true) {
                const m = (c.next(sa, 2000) catch return) orelse return;
                if (m.header.kind != .call) continue;
                const args = m.read(struct { []const u8, []const u8, []const Prop, []const Aux }) catch return;
                seen.name = args[0];
                seen.mode = args[1];
                seen.props = args[2].len;
                for (args[2]) |p| if (std.mem.eql(u8, p[0], "PIDs") and std.mem.eql(u8, p[1].sig, "au")) {
                    const items = p[1].value.a.items;
                    const pids = sa.alloc(u32, items.len) catch return;
                    for (items, pids) |v, *out| out.* = v.u;
                    seen.pids = pids;
                };
                c.reply(sa, m, .{dbus.ObjectPath{ .path = "/org/freedesktop/systemd1/job/7" }}) catch {};
                return;
            }
        }
    };
    var seen: Seen = .{};
    var serve_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer serve_arena.deinit();
    const t = try std.Thread.spawn(.{}, Serve.run, .{ &sd, &seen, serve_arena.allocator() });
    var client = try dbus.Connection.open(testing.allocator, b.address, 2000);
    defer client.deinit();
    const unit = placeOn(&client, a, "org.neocompute.Fixture", 1234);
    t.join();
    try testing.expectEqualStrings("app-neocompute-org.neocompute.Fixture-1234.scope", unit.?);
    try testing.expectEqualStrings(unit.?, seen.name);
    try testing.expectEqualStrings("fail", seen.mode);
    try testing.expectEqual(@as(usize, 3), seen.props);
    try testing.expectEqualSlices(u32, &.{1234}, seen.pids);
    // No manager on the bus (the test sessions): no scope, at once.
    sd.deinit();
    sd_open = false;
    while (try client.ownerOf(a, "org.freedesktop.systemd1", 1000) != null) {}
    const t0 = std.Io.Clock.awake.now(testing.io).toNanoseconds();
    try testing.expect(placeOn(&client, a, "org.neocompute.Fixture", 1234) == null);
    try testing.expect(std.Io.Clock.awake.now(testing.io).toNanoseconds() - t0 < 500 * std.time.ns_per_ms);
}

test "without a launcher, a request says why and a launched pid without scope is remembered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    if (channel != null) return error.SkipZigTest;
    try testing.expectEqualStrings(absent_text, request(arena.allocator(), .{ .id = "x.desktop" }).refused);
    try testing.expect(!launchedUnscoped(31337));
    noteUnscoped(31337);
    try testing.expect(launchedUnscoped(31337));
    try testing.expect(!launchedUnscoped(0));
}
