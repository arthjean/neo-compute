//! The persistent KWin script and its channel (US-106, decision 0014 T8):
//! KWin gives windows, stacking, activation, the cursor and global
//! shortcuts to its scripts alone, so the server loads one of its own
//! (`script.js`) and talks to it over the session bus.
//!
//! The server exports `org.neocompute.KWin1` on a connection of its own,
//! served by a thread. The script long-polls `Next`, which carries the
//! result of the previous command and is answered with the next one, or
//! with `{}` after a second without one; it reports KWin's events through
//! `Event`. Both are answered only for the unique name that owns
//! `org.kde.KWin`: anyone may call a name on the session bus, only KWin
//! owns that one. The thread only carries messages: a command waits under
//! `lock` for its result, an event goes into a ring the KDE kill switch's
//! thread reads (`nextEvent`), so that thread may itself send commands.
//!
//! The script unloads itself 3 s after the server stops answering (killed),
//! and the server unloads it at its end; a script file left by a killed
//! server is removed by the next one.

const std = @import("std");
const linux = std.os.linux;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const Allocator = std.mem.Allocator;

const kwin1 = dbus.ifaces.org_neocompute_KWin1;
const scripting = dbus.ifaces.org_kde_kwin_Scripting;
const script_iface = dbus.ifaces.org_kde_kwin_Script;
const bus_iface = dbus.ifaces.org_freedesktop_DBus;

pub const object_path = "/org/neocompute/KWin1";
pub const kwin_name = "org.kde.KWin";
const source = @embedFile("script.js");

/// The bound of one command: the script answers in about 0.2 ms (audit
/// 4.2: 0.17 ms per long-poll round trip); a KWin silent for a second is
/// stuck.
pub const call_timeout_ms = 1000;
/// The channels of this process now open, one bit each: a channel takes
/// the lowest free number and gives it back when it stops.
var channels: std.atomic.Value(u64) = .init(0);

fn claimSerial() u32 {
    var cur = channels.load(.acquire);
    while (true) {
        const n: u6 = @intCast(@min(63, @ctz(~cur)));
        const next = cur | (@as(u64, 1) << n);
        cur = channels.cmpxchgWeak(cur, next, .acq_rel, .acquire) orelse return n;
    }
}

fn releaseSerial(n: u32) void {
    _ = channels.fetchAnd(~(@as(u64, 1) << @intCast(n)), .acq_rel);
}
/// The server answers an idle poll after this long; the script takes a
/// server silent for 3 s as gone.
const heartbeat_ms = 1000;
/// A script whose last poll is older than this is not there.
const alive_ms = 2500;

pub const Failure = error{
    /// No session bus, or KWin does not answer on it.
    NoKWin,
    /// KWin refused to load or run the script (scripting disabled).
    Refused,
    /// The script was loaded but never polled.
    Silent,
    OutOfMemory,
};

pub const Event = struct {
    kind: Kind,
    /// The cursor (`cursor`), KWin's logical pixels.
    x: i32 = 0,
    y: i32 = 0,
    /// The activated window's process (`activated`), 0 for none.
    pid: u32 = 0,
    id_buf: [40]u8 = undefined,
    id_len: u8 = 0,
    /// The activated window's `desktopFileName` and caption, cut.
    app_buf: [64]u8 = undefined,
    app_len: u8 = 0,
    title_buf: [96]u8 = undefined,
    title_len: u8 = 0,
    /// The cursor was on the activated window's frame.
    under: bool = false,
    /// CLOCK_MONOTONIC when the server received it.
    ns: u64 = 0,

    pub const Kind = enum { activated, cursor, shortcut };

    pub fn id(e: *const Event) []const u8 {
        return e.id_buf[0..e.id_len];
    }

    pub fn app(e: *const Event) []const u8 {
        return e.app_buf[0..e.app_len];
    }

    pub fn title(e: *const Event) []const u8 {
        return e.title_buf[0..e.title_len];
    }
};

const State = enum { idle, queued, sent, done };

/// A call of the script held until a command is ready.
const Held = struct {
    serial: u32,
    sender_buf: [64]u8 = undefined,
    sender_len: usize = 0,
    since_ns: u64,

    fn sender(h: *const Held) []const u8 {
        return h.sender_buf[0..h.sender_len];
    }
};

pub const Channel = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    serve: ?dbus.Connection = null,
    kwin_buf: [64]u8 = undefined,
    kwin_len: usize = 0,
    plugin_buf: [48]u8 = undefined,
    plugin_len: usize = 0,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    thread: ?std.Thread = null,
    stop_flag: std.atomic.Value(bool) = .init(false),
    /// Written by a caller to wake the thread for a queued command.
    wake: [2]i32 = .{ -1, -1 },
    /// CLOCK_MONOTONIC of the script's last poll.
    last_poll_ns: std.atomic.Value(u64) = .init(0),
    /// Commands answered, for the selftest.
    answered: std.atomic.Value(u32) = .init(0),

    /// One command at a time, whichever thread sends it.
    call_lock: std.Io.Mutex = .init,
    lock: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    seq: u32 = 0,
    cmd: std.ArrayList(u8) = .empty,
    state: State = .idle,
    result: std.ArrayList(u8) = .empty,

    ev_lock: std.Io.Mutex = .init,
    ring: [512]Event = undefined,
    ring_head: usize = 0,
    ring_len: usize = 0,
    /// Readable while events wait (`eventFd`).
    ev_pipe: [2]i32 = .{ -1, -1 },
    /// Events dropped because the ring was full.
    dropped: std.atomic.Value(u32) = .init(0),

    /// Which channel of this process it is (0: the server's).
    serial: u32 = 0,
    claimed: bool = false,

    // Thread state.
    poll: ?Held = null,

    pub fn init(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map) Channel {
        return .{ .gpa = gpa, .io = io, .env = env };
    }

    pub fn plugin(ch: *const Channel) []const u8 {
        return ch.plugin_buf[0..ch.plugin_len];
    }

    pub fn scriptPath(ch: *const Channel) []const u8 {
        return ch.path_buf[0..ch.path_len];
    }

    fn kwin(ch: *const Channel) []const u8 {
        return ch.kwin_buf[0..ch.kwin_len];
    }

    /// Loads and runs the script, then waits for its first poll. The
    /// channel must not move once started.
    pub fn start(ch: *Channel) Failure!void {
        var arena: std.heap.ArenaAllocator = .init(ch.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        ch.serve = dbus.Connection.session(ch.gpa, ch.env, 1000) catch return error.NoKWin;
        errdefer ch.closeServe();
        const s = &ch.serve.?;
        const owner = (s.ownerOf(a, kwin_name, 1000) catch return error.NoKWin) orelse return error.NoKWin;
        if (owner.len > ch.kwin_buf.len) return error.NoKWin;
        @memcpy(ch.kwin_buf[0..owner.len], owner);
        ch.kwin_len = owner.len;
        s.addMatch(a, "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ kwin_name ++ "'", 1000) catch return error.NoKWin;

        const pid = linux.getpid();
        // The server's script is `neo-compute-<pid>`; another channel of
        // the same process (the probe's, the selftest's) adds its number.
        const n = claimSerial();
        ch.serial = n;
        ch.claimed = true;
        errdefer if (ch.claimed) {
            releaseSerial(n);
            ch.claimed = false;
        };
        const name = if (n == 0)
            std.fmt.bufPrint(&ch.plugin_buf, "neo-compute-{d}", .{pid})
        else
            std.fmt.bufPrint(&ch.plugin_buf, "neo-compute-{d}-{d}", .{ pid, n });
        ch.plugin_len = (name catch unreachable).len;
        try ch.writeScript(a, s.uniqueName());
        errdefer ch.removeScript();

        // Loading goes through a connection of its own: the script may
        // poll the serving one before the load returns.
        var ctl = dbus.Connection.session(ch.gpa, ch.env, 1000) catch return error.NoKWin;
        defer ctl.deinit();
        if (ctl.callTyped(a, kwin_name, "/Scripting", scripting.isScriptLoaded, .{ch.plugin()}, struct { bool }, 1000)) |loaded| {
            if (loaded[0]) _ = ctl.callTyped(a, kwin_name, "/Scripting", scripting.unloadScript, .{ch.plugin()}, struct { bool }, 1000) catch {};
        } else |_| return error.Refused;
        const id = (ctl.callTyped(a, kwin_name, "/Scripting", scripting.loadScript, .{ ch.scriptPath(), ch.plugin() }, struct { i32 }, 1000) catch return error.Refused)[0];
        if (id < 0) return error.Refused;
        const path = std.fmt.allocPrint(a, "/Scripting/Script{d}", .{id}) catch return error.OutOfMemory;
        _ = ctl.callTyped(a, kwin_name, path, script_iface.run, .{}, struct {}, 1000) catch return error.Refused;

        if (linux.errno(linux.pipe2(&ch.wake, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.NoKWin;
        if (linux.errno(linux.pipe2(&ch.ev_pipe, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.NoKWin;
        ch.thread = std.Thread.spawn(.{}, run, .{ch}) catch return error.NoKWin;
        const until = sock.nowNs() + 2 * std.time.ns_per_s;
        while (!ch.alive()) {
            if (sock.nowNs() > until) {
                ch.stop();
                return error.Silent;
            }
            ch.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
    }

    fn closeServe(ch: *Channel) void {
        if (ch.serve) |*s| s.deinit();
        ch.serve = null;
    }

    /// `$XDG_RUNTIME_DIR/neo-compute/kwin-<pid>.js`, mode 0600, after the
    /// files of servers no longer running are removed.
    fn writeScript(ch: *Channel, a: Allocator, unique: []const u8) Failure!void {
        const runtime = ch.env.get("XDG_RUNTIME_DIR") orelse return error.NoKWin;
        const dir = std.fmt.allocPrint(a, "{s}/neo-compute", .{runtime}) catch return error.OutOfMemory;
        _ = linux.mkdir(a.dupeSentinel(u8, dir, 0) catch return error.OutOfMemory, 0o700);
        sweep(ch.io, a, dir);
        const path = (if (ch.serial == 0)
            std.fmt.bufPrint(&ch.path_buf, "{s}/kwin-{d}.js", .{ dir, linux.getpid() })
        else
            std.fmt.bufPrint(&ch.path_buf, "{s}/kwin-{d}-{d}.js", .{ dir, linux.getpid(), ch.serial })) catch return error.NoKWin;
        ch.path_len = path.len;
        var text = std.ArrayList(u8).initCapacity(a, source.len + 256) catch return error.OutOfMemory;
        var rest: []const u8 = source;
        const marks = [_]struct { []const u8, []const u8 }{ .{ "@SERVER@", unique }, .{ "@PLUGIN@", ch.plugin() } };
        while (std.mem.indexOfScalar(u8, rest, '@')) |i| {
            text.appendSlice(a, rest[0..i]) catch return error.OutOfMemory;
            rest = rest[i..];
            const mark = for (marks) |m| {
                if (std.mem.startsWith(u8, rest, m[0])) break m;
            } else null;
            if (mark) |m| {
                text.appendSlice(a, m[1]) catch return error.OutOfMemory;
                rest = rest[m[0].len..];
            } else {
                text.append(a, '@') catch return error.OutOfMemory;
                rest = rest[1..];
            }
        }
        text.appendSlice(a, rest) catch return error.OutOfMemory;
        const z = a.dupeSentinel(u8, path, 0) catch return error.OutOfMemory;
        const rc = linux.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }, 0o600);
        if (linux.errno(rc) != .SUCCESS) return error.NoKWin;
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);
        // A file a killed server of the same pid left keeps its mode: set it.
        _ = linux.fchmod(fd, 0o600);
        var off: usize = 0;
        while (off < text.items.len) {
            const n = linux.write(fd, text.items[off..].ptr, text.items.len - off);
            if (linux.errno(n) != .SUCCESS or n == 0) return error.NoKWin;
            off += n;
        }
    }

    fn removeScript(ch: *Channel) void {
        if (ch.path_len == 0) return;
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{ch.scriptPath()}, 0) catch return;
        _ = linux.unlink(z);
        ch.path_len = 0;
    }

    /// Unloads the script, stops the thread and removes the file.
    pub fn stop(ch: *Channel) void {
        if (ch.thread) |t| {
            ch.stop_flag.store(true, .release);
            ch.poke();
            t.join();
        }
        ch.thread = null;
        if (ch.plugin_len > 0) {
            var arena: std.heap.ArenaAllocator = .init(ch.gpa);
            defer arena.deinit();
            if (dbus.Connection.session(ch.gpa, ch.env, 1000)) |conn| {
                var ctl = conn;
                defer ctl.deinit();
                _ = ctl.callTyped(arena.allocator(), kwin_name, "/Scripting", scripting.unloadScript, .{ch.plugin()}, struct { bool }, 1000) catch {};
            } else |_| {}
        }
        ch.removeScript();
        ch.closeServe();
        if (ch.claimed) releaseSerial(ch.serial);
        ch.claimed = false;
        for ([_]*[2]i32{ &ch.wake, &ch.ev_pipe }) |p| for (p) |*fd| if (fd.* >= 0) {
            _ = linux.close(fd.*);
            fd.* = -1;
        };
        ch.last_poll_ns.store(0, .release);
    }

    pub fn deinit(ch: *Channel) void {
        ch.stop();
        ch.cmd.deinit(ch.gpa);
        ch.result.deinit(ch.gpa);
    }

    /// Whether the script polled within the last 2.5 s.
    pub fn alive(ch: *const Channel) bool {
        const last = ch.last_poll_ns.load(.acquire);
        return last != 0 and sock.nowNs() - last < alive_ms * std.time.ns_per_ms;
    }

    fn poke(ch: *Channel) void {
        if (ch.wake[1] < 0) return;
        const b = [1]u8{'w'};
        _ = linux.write(ch.wake[1], &b, 1);
    }

    /// Sends `{"n":<seq>,<body>}` to the script and returns its result
    /// (JSON, copied into `arena`), or null when the script is not there
    /// or did not answer within `call_timeout_ms`.
    pub fn call(ch: *Channel, arena: Allocator, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        if (!ch.alive()) return null;
        ch.call_lock.lockUncancelable(ch.io);
        defer ch.call_lock.unlock(ch.io);
        ch.lock.lockUncancelable(ch.io);
        ch.seq +%= 1;
        ch.cmd.clearRetainingCapacity();
        ch.cmd.print(ch.gpa, "{{\"n\":{d}," ++ fmt ++ "}}", .{ch.seq} ++ args) catch {
            ch.lock.unlock(ch.io);
            return null;
        };
        ch.state = .queued;
        ch.lock.unlock(ch.io);
        ch.poke();
        ch.lock.lockUncancelable(ch.io);
        defer ch.lock.unlock(ch.io);
        const deadline: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(call_timeout_ms), .clock = .awake } };
        const until = deadline.toDeadline(ch.io);
        while (ch.state != .done) {
            ch.cond.waitTimeout(ch.io, &ch.lock, until) catch {
                if (ch.state == .done) break;
                ch.state = .idle;
                return null;
            };
        }
        ch.state = .idle;
        return arena.dupe(u8, ch.result.items) catch null;
    }

    /// The descriptor readable while events wait.
    pub fn eventFd(ch: *const Channel) i32 {
        return ch.ev_pipe[0];
    }

    /// The oldest event not read yet.
    pub fn nextEvent(ch: *Channel) ?Event {
        ch.ev_lock.lockUncancelable(ch.io);
        defer ch.ev_lock.unlock(ch.io);
        if (ch.ring_len == 0) {
            var buf: [64]u8 = undefined;
            while (ch.ev_pipe[0] >= 0) {
                const n = linux.read(ch.ev_pipe[0], &buf, buf.len);
                if (linux.errno(n) != .SUCCESS or n == 0) break;
            }
            return null;
        }
        const e = ch.ring[ch.ring_head];
        ch.ring_head = (ch.ring_head + 1) % ch.ring.len;
        ch.ring_len -= 1;
        return e;
    }

    fn push(ch: *Channel, e: Event) void {
        ch.ev_lock.lockUncancelable(ch.io);
        defer ch.ev_lock.unlock(ch.io);
        if (ch.ring_len == ch.ring.len) {
            ch.ring_head = (ch.ring_head + 1) % ch.ring.len;
            ch.ring_len -= 1;
            _ = ch.dropped.fetchAdd(1, .monotonic);
        }
        ch.ring[(ch.ring_head + ch.ring_len) % ch.ring.len] = e;
        ch.ring_len += 1;
        const b = [1]u8{'e'};
        _ = linux.write(ch.ev_pipe[1], &b, 1);
    }

    // ------------------------------------------------------------ thread

    fn run(ch: *Channel) void {
        var arena: std.heap.ArenaAllocator = .init(ch.gpa);
        defer arena.deinit();
        const s = &ch.serve.?;
        while (!ch.stop_flag.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            if (!s.buffered()) sock.waitAny(&.{ s.fd, ch.wake[0] }, 50);
            var buf: [64]u8 = undefined;
            while (true) {
                const n = linux.read(ch.wake[0], &buf, buf.len);
                if (linux.errno(n) != .SUCCESS or n == 0) break;
            }
            for (0..256) |_| {
                const m = (s.next(a, 0) catch {
                    // The bus went: the script can reach no one.
                    ch.last_poll_ns.store(0, .release);
                    return;
                }) orelse break;
                defer m.closeFds();
                ch.handle(a, s, m);
            }
            ch.answerPoll(a, s);
        }
        // The server stops: the held poll gets the heartbeat, so that the
        // script does not wait for a reply that never comes.
        if (ch.poll != null) ch.replyPoll(arena.allocator(), s, "{}");
    }

    fn replyPoll(ch: *Channel, a: Allocator, s: *dbus.Connection, text: []const u8) void {
        const h = &(ch.poll orelse return);
        const to: dbus.Message = .{ .header = .{ .kind = .call, .serial = h.serial, .sender = h.sender() }, .body = "", .fds = &.{}, .arena = a };
        s.reply(a, to, .{text}) catch {};
        ch.poll = null;
    }

    /// A queued command goes to the held poll; an idle poll gets the
    /// heartbeat after a second.
    fn answerPoll(ch: *Channel, a: Allocator, s: *dbus.Connection) void {
        const h = ch.poll orelse return;
        ch.lock.lockUncancelable(ch.io);
        if (ch.state == .queued) {
            const text = a.dupe(u8, ch.cmd.items) catch {
                ch.lock.unlock(ch.io);
                return;
            };
            ch.state = .sent;
            ch.lock.unlock(ch.io);
            ch.replyPoll(a, s, text);
            return;
        }
        ch.lock.unlock(ch.io);
        if (sock.nowNs() - h.since_ns > heartbeat_ms * std.time.ns_per_ms) ch.replyPoll(a, s, "{}");
    }

    fn fromKWin(ch: *const Channel, m: dbus.Message) bool {
        const sender = m.header.sender orelse return false;
        return ch.kwin_len > 0 and std.mem.eql(u8, sender, ch.kwin());
    }

    fn handle(ch: *Channel, a: Allocator, s: *dbus.Connection, m: dbus.Message) void {
        if (m.is(bus_iface.NameOwnerChanged)) {
            const sender = m.header.sender orelse return;
            if (!std.mem.eql(u8, sender, "org.freedesktop.DBus")) return;
            const v = m.read(struct { []const u8, []const u8, []const u8 }) catch return;
            if (!std.mem.eql(u8, v[0], kwin_name)) return;
            // KWin went or restarted: its scripts went with it.
            ch.kwin_len = @min(v[2].len, ch.kwin_buf.len);
            @memcpy(ch.kwin_buf[0..ch.kwin_len], v[2][0..ch.kwin_len]);
            ch.poll = null;
            ch.last_poll_ns.store(0, .release);
            return;
        }
        if (m.header.kind != .call) return;
        if (m.isCall(kwin1.Next, object_path) or m.isCall(kwin1.Event, object_path)) {
            if (!ch.fromKWin(m)) {
                s.replyError(a, m, "org.freedesktop.DBus.Error.AccessDenied", "neo-compute answers KWin alone") catch {};
                return;
            }
        } else {
            if (m.header.flags & 0x1 == 0) s.replyError(a, m, "org.freedesktop.DBus.Error.UnknownMethod", "unknown method") catch {};
            return;
        }
        const arg = (m.read(struct { []const u8 }) catch {
            s.replyError(a, m, "org.freedesktop.DBus.Error.InvalidArgs", "one string") catch {};
            return;
        })[0];
        if (m.isCall(kwin1.Event, object_path)) {
            s.reply(a, m, .{}) catch {};
            if (parseEvent(a, arg)) |e| ch.push(e);
            return;
        }
        // Next: the result of the command sent, then the poll is held.
        if (arg.len > 0) ch.takeResult(arg);
        if (ch.poll != null) ch.replyPoll(a, s, "{}");
        var h: Held = .{ .serial = m.header.serial, .since_ns = sock.nowNs() };
        const sender = m.header.sender.?;
        h.sender_len = @min(sender.len, h.sender_buf.len);
        @memcpy(h.sender_buf[0..h.sender_len], sender[0..h.sender_len]);
        ch.poll = h;
        ch.last_poll_ns.store(h.since_ns, .release);
    }

    fn takeResult(ch: *Channel, text: []const u8) void {
        const n = seqOf(text) orelse return;
        ch.lock.lockUncancelable(ch.io);
        defer ch.lock.unlock(ch.io);
        if (ch.state != .sent or n != ch.seq) return;
        ch.result.clearRetainingCapacity();
        ch.result.appendSlice(ch.gpa, text) catch return;
        ch.state = .done;
        _ = ch.answered.fetchAdd(1, .monotonic);
        ch.cond.broadcast(ch.io);
    }
};

/// The `n` a result starts with: `{"n":12,...}`.
pub fn seqOf(text: []const u8) ?u32 {
    const key = "{\"n\":";
    if (!std.mem.startsWith(u8, text, key)) return null;
    var end = key.len;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(u32, text[key.len..end], 10) catch null;
}

fn parseEvent(a: Allocator, text: []const u8) ?Event {
    const Raw = struct { ev: []const u8, id: []const u8 = "", pid: i64 = 0, x: f64 = 0, y: f64 = 0, app: []const u8 = "", title: []const u8 = "", under: bool = false };
    const r = std.json.parseFromSliceLeaky(Raw, a, text, .{ .ignore_unknown_fields = true }) catch return null;
    const kind = std.meta.stringToEnum(Event.Kind, r.ev) orelse return null;
    var e: Event = .{ .kind = kind, .x = @intFromFloat(@round(r.x)), .y = @intFromFloat(@round(r.y)), .pid = if (r.pid > 0 and r.pid <= std.math.maxInt(u32)) @intCast(r.pid) else 0, .under = r.under, .ns = sock.nowNs() };
    e.id_len = @intCast(@min(r.id.len, e.id_buf.len));
    @memcpy(e.id_buf[0..e.id_len], r.id[0..e.id_len]);
    e.app_len = @intCast(@min(r.app.len, e.app_buf.len));
    @memcpy(e.app_buf[0..e.app_len], r.app[0..e.app_len]);
    // Cut on a character boundary.
    var tl = @min(r.title.len, e.title_buf.len);
    while (tl > 0 and tl < r.title.len and r.title[tl] & 0xc0 == 0x80) tl -= 1;
    e.title_len = @intCast(tl);
    @memcpy(e.title_buf[0..tl], r.title[0..tl]);
    return e;
}

/// Removes the script files of servers no longer running.
fn sweep(io: std.Io, a: Allocator, dir_path: []const u8) void {
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "kwin-") or !std.mem.endsWith(u8, entry.name, ".js")) continue;
        const stem = entry.name["kwin-".len .. entry.name.len - ".js".len];
        const pid = std.fmt.parseInt(i32, stem[0 .. std.mem.indexOfScalar(u8, stem, '-') orelse stem.len], 10) catch continue;
        if (pid == linux.getpid()) continue;
        if (linux.errno(linux.kill(pid, @fromBackingInt(@intCast(0)))) == .SRCH) {
            const full = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir_path, entry.name }, 0) catch return;
            _ = linux.unlink(full);
        }
    }
}

/// A combination in Qt's portable key sequence syntax (`Ctrl+Alt+Shift+N`),
/// the one KGlobalAccel reads from a script's `registerShortcut`.
pub fn qtSequence(buf: []u8, combo: @import("core").keys.Combo) []const u8 {
    const keys = @import("core").keys;
    var w: std.Io.Writer = .fixed(buf);
    if (combo.mods.ctrl) w.writeAll("Ctrl+") catch {};
    if (combo.mods.alt) w.writeAll("Alt+") catch {};
    if (combo.mods.shift) w.writeAll("Shift+") catch {};
    if (combo.mods.super) w.writeAll("Meta+") catch {};
    switch (combo.key) {
        .char => |cp| if (cp < 0x80) w.writeByte(std.ascii.toUpper(@intCast(cp))) catch {} else w.print("{u}", .{cp}) catch {},
        .key => |k| {
            const name: []const u8 = switch (k) {
                .f1 => "F1",
                .f2 => "F2",
                .f3 => "F3",
                .f4 => "F4",
                .f5 => "F5",
                .f6 => "F6",
                .f7 => "F7",
                .f8 => "F8",
                .f9 => "F9",
                .f10 => "F10",
                .f11 => "F11",
                .f12 => "F12",
                .escape => "Esc",
                .enter => "Return",
                .tab => "Tab",
                .space => "Space",
                .backspace => "Backspace",
                .delete => "Del",
                .insert => "Ins",
                .home => "Home",
                .end => "End",
                .page_up => "PgUp",
                .page_down => "PgDown",
                .left => "Left",
                .right => "Right",
                .up => "Up",
                .down => "Down",
                .pause => "Pause",
                else => blk: {
                    for (keys.names) |n| if (n.spec == .key and n.spec.key == k) break :blk n.name;
                    break :blk "";
                },
            };
            w.writeAll(name) catch {};
        },
    }
    return w.buffered();
}

test "a result's sequence number" {
    try std.testing.expectEqual(@as(?u32, 12), seqOf("{\"n\":12,\"ok\":true}"));
    try std.testing.expectEqual(@as(?u32, null), seqOf("{\"ok\":true}"));
    try std.testing.expectEqual(@as(?u32, null), seqOf(""));
}

test "an event of the script" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const e = parseEvent(arena.allocator(), "{\"ev\":\"cursor\",\"x\":10.4,\"y\":20}").?;
    try std.testing.expectEqual(Event.Kind.cursor, e.kind);
    try std.testing.expectEqual(@as(i32, 10), e.x);
    const f = parseEvent(arena.allocator(), "{\"ev\":\"activated\",\"id\":\"{abc}\",\"pid\":42}").?;
    try std.testing.expectEqualStrings("{abc}", f.id());
    try std.testing.expectEqual(@as(u32, 42), f.pid);
    try std.testing.expect(parseEvent(arena.allocator(), "{\"ev\":\"other\"}") == null);
    try std.testing.expect(parseEvent(arena.allocator(), "not json") == null);
}

test "the pause shortcut in Qt's syntax" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl+Alt+Shift+N", qtSequence(&buf, .{ .mods = .{ .ctrl = true, .alt = true, .shift = true }, .key = .{ .char = 'n' } }));
    try std.testing.expectEqualStrings("Ctrl+Meta+F9", qtSequence(&buf, .{ .mods = .{ .ctrl = true, .super = true }, .key = .{ .key = .f9 } }));
}
