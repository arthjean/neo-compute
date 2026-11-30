//! The release guardian of KWin's EI input (US-107, decision 0014 P9,
//! P10 and "Gardien de relâche EI").
//!
//! KWin 6.8.3 crashes when the bus name of an EIS context's caller goes
//! while the context holds a modifier (`~DbusEisContext` →
//! `releasePressedAndTouches` → `eis_device_keyboard_send_xkb_modifiers`):
//! a server killed by SIGKILL during `hold_key shift` took the user's
//! session down. The guardian is the caller instead. `main` forks it at
//! start under KDE, before any thread and before any filter, as it does the
//! launcher; it runs no program. For each input session the server asks it
//! on the control socket: it calls `connectToEIS` on its own bus
//! connection, hands the server one end of a socket pair, and relays the EI
//! stream between that end and KWin's, whole messages only, reading each as
//! it passes: the objects and their interfaces, the last serial, the keys
//! and buttons held. When the server's end closes (the session ends, the
//! server exits, crashes or is killed), it forwards what the server wrote
//! whole, releases what is still held, frames it, waits for KWin's answer
//! to a sync, and disconnects in EI: no modifier is held when KWin
//! destroys the context. Once the control socket closes too, it exits and
//! its bus name goes.
//!
//! It calls `setsid`, so a signal to the server's process group does not
//! reach it, and holds none of the server's descriptors but its own.

const std = @import("std");
const linux = std.os.linux;
const sock = @import("../wire/sock.zig");
const dbus = @import("../wire/dbus.zig");
const ei = @import("../wire/ei.zig");
const Allocator = std.mem.Allocator;
const Interface = ei.Interface;
const ifaces = ei.ifaces;

const kwin_eis = dbus.ifaces.org_kde_KWin_EIS_RemoteDesktop;
const kwin_name = "org.kde.KWin";
const kwin_eis_path = "/org/kde/KWin/EIS/RemoteDesktop";
/// Every libeis capability KWin offers (pointer to text).
const kwin_capabilities: i32 = 0x7f;
const max_message = 64 * 1024;
/// How long the guardian waits for KWin's answer to its sync, after the
/// releases.
const sync_ms = 200;

/// The server's end of the control socket, and the guardian's pid.
var channel: ?struct { fd: i32, pid: linux.pid_t } = null;
/// Serializes the requests of several input sessions of one process.
var channel_busy: std.atomic.Value(bool) = .init(false);

/// The desktop the guardian serves: KDE's, as the session names it.
pub fn wanted(env: *const std.process.Environ.Map) bool {
    return std.mem.indexOf(u8, env.get("XDG_CURRENT_DESKTOP") orelse "", "KDE") != null;
}

/// Forks the guardian: called by `main` at start, before any thread.
pub fn start(env: *const std.process.Environ.Map) void {
    if (channel != null or !wanted(env)) return;
    var sv: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &sv)) != .SUCCESS) return;
    const pid = std.c.fork();
    if (pid < 0) {
        _ = linux.close(sv[0]);
        _ = linux.close(sv[1]);
        std.debug.print("neo-compute: no EI release guardian: fork failed\n", .{});
        return;
    }
    if (pid == 0) {
        _ = linux.close(sv[0]);
        guardianMain(sv[1], env);
    }
    _ = linux.close(sv[1]);
    channel = .{ .fd = sv[0], .pid = pid };
}

pub const absent_text = "Entrée KDE refusée : le gardien de relâche EI n'a pas démarré avec le serveur. Relance le serveur.";

/// A new EI stream to KWin through the guardian, 3 s at most; null with
/// the reason in `why`.
pub fn open(gpa: Allocator, why: *[]const u8) ?i32 {
    const ch = channel orelse {
        why.* = absent_text;
        return null;
    };
    while (channel_busy.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer channel_busy.store(false, .release);
    sock.sendAll(ch.fd, "open", &.{}) catch {
        why.* = absent_text;
        return null;
    };
    var fds: std.ArrayList(i32) = .empty;
    defer fds.deinit(gpa);
    var buf: [256]u8 = undefined;
    const n = sock.recvSome(ch.fd, &buf, &fds, gpa, sock.deadlineIn(3000)) catch {
        why.* = "Entrée KDE refusée : le gardien de relâche EI ne répond pas. Relance le serveur.";
        return null;
    };
    if (fds.items.len != 1 or !std.mem.eql(u8, buf[0..n], "ok")) {
        sock.closeAll(fds.items);
        why.* = "Entrée KDE refusée : KWin a refusé connectToEIS. Réessaie dans un instant.";
        return null;
    }
    return fds.items[0];
}

// ---------------------------------------------------------------- guardian

/// What the guardian reads of the stream.
const State = struct {
    gpa: Allocator,
    objects: std.AutoHashMapUnmanaged(u64, *const Interface) = .empty,
    /// The device each interface object belongs to.
    owner: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    connection: u64 = 0,
    last_serial: u32 = 0,
    /// Keys and buttons held, by the keyboard or button object.
    held: std.ArrayList(Held) = .empty,
    /// The client's next id (its new ids only grow), for the sync.
    max_client_id: u64 = 0,

    const Held = struct { object: u64, code: u32, key: bool };

    fn deinit(s: *State) void {
        s.objects.deinit(s.gpa);
        s.owner.deinit(s.gpa);
        s.held.deinit(s.gpa);
    }

    fn findInterface(name: []const u8) ?*const Interface {
        for (ifaces.all) |i| if (std.mem.eql(u8, i.name, name)) return i;
        return null;
    }

    fn setHeld(s: *State, object: u64, code: u32, key: bool, down: bool) void {
        for (s.held.items, 0..) |h, i| if (h.object == object and h.code == code) {
            if (!down) _ = s.held.swapRemove(i);
            return;
        };
        if (down) s.held.append(s.gpa, .{ .object = object, .code = code, .key = key }) catch {};
    }

    /// One whole message; `client` when the server (the EI client) sent
    /// it. False when it breaks the wire format.
    fn observe(s: *State, bytes: []const u8, client: bool) bool {
        const object = std.mem.readInt(u64, bytes[0..8], .little);
        const opcode = std.mem.readInt(u32, bytes[12..16], .little);
        const iface = s.objects.get(object) orelse return true; // released: KWin drops it too
        const list = if (client) iface.requests else iface.events;
        if (opcode >= list.len) return false;
        const msg = list[opcode];
        var vals: [8]u64 = @splat(0);
        var strs: [8]?[]const u8 = @splat(null);
        var pos: usize = 16;
        for (msg.args, 0..) |spec, i| {
            switch (spec.kind) {
                .uint, .int, .float => {
                    if (bytes.len - pos < 4) return false;
                    vals[i] = std.mem.readInt(u32, bytes[pos..][0..4], .little);
                    pos += 4;
                },
                .uint64, .int64, .object, .new_id => {
                    if (bytes.len - pos < 8) return false;
                    vals[i] = std.mem.readInt(u64, bytes[pos..][0..8], .little);
                    pos += 8;
                },
                .string => {
                    if (bytes.len - pos < 4) return false;
                    const len = std.mem.readInt(u32, bytes[pos..][0..4], .little);
                    pos += 4;
                    if (len == 0) continue;
                    const padded = std.mem.alignForward(usize, len, 4);
                    if (padded > bytes.len - pos) return false;
                    strs[i] = bytes[pos..][0 .. len - 1];
                    pos += padded;
                },
                .fd => {},
                else => return false,
            }
            if (!client and std.mem.eql(u8, spec.name, "serial")) s.last_serial = @truncate(vals[i]);
        }
        // New objects, from either side.
        for (msg.args, 0..) |spec, i| if (spec.kind == .new_id) {
            const name = if (spec.interface) |n| n else if (spec.interface_arg) |ia| (strs[ia] orelse "") else "";
            if (findInterface(name)) |target| s.objects.put(s.gpa, vals[i], target) catch {};
            if (client) s.max_client_id = @max(s.max_client_id, vals[i]);
        };
        if (!client) {
            if (iface == &ifaces.ei_handshake.interface and opcode == ifaces.ei_handshake.event.connection) s.connection = vals[1];
            if (iface == &ifaces.ei_device.interface and opcode == ifaces.ei_device.event.interface) s.owner.put(s.gpa, vals[0], object) catch {};
            if (std.mem.eql(u8, msg.name, "destroyed")) _ = s.objects.remove(object);
        } else {
            if (iface == &ifaces.ei_keyboard.interface and opcode == ifaces.ei_keyboard.request.key)
                s.setHeld(object, @truncate(vals[0]), true, vals[1] != ifaces.ei_keyboard.enums.key_state.released);
            if (iface == &ifaces.ei_button.interface and opcode == ifaces.ei_button.request.button)
                s.setHeld(object, @truncate(vals[0]), false, vals[1] != ifaces.ei_button.enums.button_state.released);
        }
        return true;
    }
};

/// One EI message of `args` (u32 and u64 words, in order).
fn encode(buf: []u8, object: u64, opcode: u32, args: []const Word) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeInt(u64, object, .little) catch unreachable;
    w.writeInt(u32, 0, .little) catch unreachable;
    w.writeInt(u32, opcode, .little) catch unreachable;
    for (args) |a| switch (a) {
        .u32 => |v| w.writeInt(u32, v, .little) catch unreachable,
        .u64 => |v| w.writeInt(u64, v, .little) catch unreachable,
    };
    const bytes = w.buffered();
    std.mem.writeInt(u32, bytes[8..12], @intCast(bytes.len), .little);
    return bytes;
}

const Word = union(enum) { u32: u32, u64: u64 };

/// The stream from one side: bytes and descriptors not yet forwarded.
const Side = struct {
    fd: i32,
    rx: std.ArrayList(u8) = .empty,
    fds: std.ArrayList(i32) = .empty,
    open: bool = true,

    fn deinit(d: *Side, gpa: Allocator) void {
        d.rx.deinit(gpa);
        sock.closeAll(d.fds.items);
        d.fds.deinit(gpa);
    }

    /// Reads what is there; false once the peer closed.
    fn fill(d: *Side, gpa: Allocator) bool {
        var buf: [16 * 1024]u8 = undefined;
        const n = sock.recvSome(d.fd, &buf, &d.fds, gpa, sock.nowNs()) catch |e| switch (e) {
            error.Timeout => return true,
            else => {
                d.open = false;
                return false;
            },
        };
        d.rx.appendSlice(gpa, buf[0..n]) catch return false;
        return true;
    }

    /// The next whole message, or null.
    fn next(d: *Side) ?[]const u8 {
        if (d.rx.items.len < 16) return null;
        const len = std.mem.readInt(u32, d.rx.items[8..12], .little);
        if (len < 16 or len % 4 != 0 or len > max_message) return null;
        if (d.rx.items.len < len) return null;
        return d.rx.items[0..len];
    }

    fn consume(d: *Side, len: usize) void {
        d.rx.replaceRangeAssumeCapacity(0, len, &.{});
    }
};

/// Descriptors a message carries, by its spec.
fn fdCount(st: *const State, bytes: []const u8, client: bool) usize {
    const object = std.mem.readInt(u64, bytes[0..8], .little);
    const opcode = std.mem.readInt(u32, bytes[12..16], .little);
    const iface = st.objects.get(object) orelse return 0;
    const list = if (client) iface.requests else iface.events;
    if (opcode >= list.len) return 0;
    var n: usize = 0;
    for (list[opcode].args) |a| n += @intFromBool(a.kind == .fd);
    return n;
}

/// Forwards every whole message of `from` to `to`; false when `to` closed
/// or a message broke the format.
fn pump(gpa: Allocator, st: *State, from: *Side, to: *Side, client: bool) bool {
    while (from.next()) |bytes| {
        const len = bytes.len;
        if (!st.observe(bytes, client)) return false;
        const want = @min(fdCount(st, bytes, client), from.fds.items.len);
        // The interface of an object the message creates is known now;
        // its descriptors were counted against the message itself.
        sock.sendAll(to.fd, bytes, from.fds.items[0..want]) catch {
            to.open = false;
            return false;
        };
        sock.closeAll(from.fds.items[0..want]);
        from.fds.replaceRangeAssumeCapacity(0, want, &.{});
        from.consume(len);
    }
    if (from.rx.items.len >= 16) {
        const len = std.mem.readInt(u32, from.rx.items[8..12], .little);
        if (len < 16 or len % 4 != 0 or len > max_message) return false;
    }
    _ = gpa;
    return true;
}

/// One relayed stream: the server's end and KWin's.
const Relay = struct {
    st: State,
    server: Side,
    kwin: Side,

    fn deinit(r: *Relay, gpa: Allocator) void {
        r.st.deinit();
        r.server.deinit(gpa);
        r.kwin.deinit(gpa);
        if (r.server.fd >= 0) _ = linux.close(r.server.fd);
        if (r.kwin.fd >= 0) _ = linux.close(r.kwin.fd);
    }

    /// The server's end closed: what it wrote whole goes to KWin, then the
    /// releases and the disconnection.
    fn finish(r: *Relay, gpa: Allocator) void {
        if (!r.kwin.open) return;
        // What the server wrote before it went and is not read yet.
        for (0..64) |_| {
            const before = r.server.rx.items.len;
            if (!r.server.open or !r.server.fill(gpa) or r.server.rx.items.len == before) break;
        }
        _ = pump(gpa, &r.st, &r.server, &r.kwin, true);
        if (r.kwin.open) release(gpa, &r.st, &r.kwin);
    }

    /// One wake of the relay, `server` and `kwin` the ends that polled
    /// ready; true once it is over.
    fn step(r: *Relay, gpa: Allocator, server: bool, kwin: bool) bool {
        if (kwin) {
            _ = r.kwin.fill(gpa);
            const ok = pump(gpa, &r.st, &r.kwin, &r.server, false);
            if (!r.kwin.open) return true;
            if (!ok) {
                // The server's end went as KWin wrote to it (or KWin broke
                // the format): what is held is released all the same, or
                // KWin would see the guardian's name go with a modifier
                // held (decision 0014).
                r.finish(gpa);
                return true;
            }
        }
        if (server) {
            _ = r.server.fill(gpa);
            if (!r.server.open) {
                r.finish(gpa);
                return true;
            }
            if (!pump(gpa, &r.st, &r.server, &r.kwin, true)) {
                // A message that breaks the format: KWin would drop the
                // client; what is held is released first.
                if (r.kwin.open) release(gpa, &r.st, &r.kwin);
                return true;
            }
        }
        return false;
    }
};

const max_relays = 8;

fn guardianMain(fd_in: i32, env: *const std.process.Environ.Map) noreturn {
    _ = linux.setsid();
    // The control socket on descriptor 3, every other one of the server
    // closed, stdin and stdout on /dev/null; stderr stays.
    var ctl = fd_in;
    if (ctl != 3) {
        if (linux.errno(linux.dup3(ctl, 3, @bitCast(linux.O{ .CLOEXEC = true }))) != .SUCCESS) linux.exit_group(1);
        _ = linux.close(ctl);
        ctl = 3;
    }
    _ = linux.close_range(4, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false });
    const null_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(null_rc) == .SUCCESS) {
        const nfd: i32 = @intCast(null_rc);
        _ = linux.dup2(nfd, 0);
        _ = linux.dup2(nfd, 1);
        if (nfd > 2) _ = linux.close(nfd);
    }
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for ([_]std.posix.SIG{ .INT, .HUP, .TERM, .PIPE }) |sig| std.posix.sigaction(sig, &ignore, null);
    serve(std.heap.c_allocator, ctl, env);
    linux.exit_group(0);
}

fn serve(gpa: Allocator, ctl: i32, env: *const std.process.Environ.Map) void {
    var bus: ?dbus.Connection = null;
    defer if (bus) |*b| b.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var relays: std.ArrayList(*Relay) = .empty;
    defer relays.deinit(gpa);
    var ctl_open = true;
    while (ctl_open or relays.items.len > 0) {
        var pfd: [2 + 2 * max_relays]linux.pollfd = undefined;
        var n: usize = 0;
        pfd[n] = .{ .fd = if (ctl_open) ctl else -1, .events = linux.POLL.IN, .revents = 0 };
        n += 1;
        pfd[n] = .{ .fd = if (bus) |b| b.fd else -1, .events = linux.POLL.IN, .revents = 0 };
        n += 1;
        for (relays.items) |r| {
            pfd[n] = .{ .fd = r.server.fd, .events = linux.POLL.IN, .revents = 0 };
            pfd[n + 1] = .{ .fd = r.kwin.fd, .events = linux.POLL.IN, .revents = 0 };
            n += 2;
        }
        const rc = linux.poll(&pfd, n, 1000);
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .INTR) return;
        // The streams first: a server that died closed them with the
        // control socket, and what it held goes before anything else.
        var i: usize = relays.items.len;
        while (i > 0) {
            i -= 1;
            const r = relays.items[i];
            if (r.step(gpa, pfd[2 + 2 * i].revents != 0, pfd[3 + 2 * i].revents != 0)) {
                r.deinit(gpa);
                gpa.destroy(r);
                _ = relays.swapRemove(i);
            }
        }
        if (pfd[0].revents != 0 and ctl_open) {
            var buf: [64]u8 = undefined;
            const got = linux.recvfrom(ctl, &buf, buf.len, 0, null, null);
            if (linux.errno(got) != .SUCCESS or got == 0) {
                ctl_open = false;
            } else if (std.mem.eql(u8, buf[0..got], "open")) {
                _ = arena.reset(.retain_capacity);
                if (bus == null) bus = dbus.Connection.session(gpa, env, 1000) catch null;
                const answer = if (bus) |*b| openRelay(gpa, arena.allocator(), b, &relays) else null;
                if (answer) |fd| {
                    sock.sendAll(ctl, "ok", &.{fd}) catch {};
                    _ = linux.close(fd);
                } else sock.sendAll(ctl, "refused", &.{}) catch {};
            }
        }
        // The bus carries nothing for the guardian: read and dropped.
        if (pfd[1].revents != 0) if (bus) |*b| {
            _ = arena.reset(.retain_capacity);
            while (b.next(arena.allocator(), 0) catch null) |m| m.closeFds();
        };
    }
}

/// `connectToEIS` and a new relay; the server's end of its pair.
fn openRelay(gpa: Allocator, a: Allocator, b: *dbus.Connection, relays: *std.ArrayList(*Relay)) ?i32 {
    if (relays.items.len >= max_relays) return null;
    const got = b.callTyped(a, kwin_name, kwin_eis_path, kwin_eis.connectToEIS, .{kwin_capabilities}, struct { dbus.Fd, i32 }, 1000) catch return null;
    const pair = sock.pair() catch {
        _ = linux.close(got[0].fd);
        return null;
    };
    const r = gpa.create(Relay) catch {
        sock.closeAll(&.{ got[0].fd, pair[0], pair[1] });
        return null;
    };
    r.* = .{ .st = .{ .gpa = gpa }, .server = .{ .fd = pair[1] }, .kwin = .{ .fd = got[0].fd } };
    r.st.objects.put(gpa, 0, &ifaces.ei_handshake.interface) catch {
        r.deinit(gpa);
        gpa.destroy(r);
        _ = linux.close(pair[0]);
        return null;
    };
    relays.append(gpa, r) catch {
        r.deinit(gpa);
        gpa.destroy(r);
        _ = linux.close(pair[0]);
        return null;
    };
    return pair[0];
}

/// The server is gone: what it held is released and framed, KWin answers
/// a sync, the client disconnects in EI. A message the server left half
/// written is dropped, never forwarded.
fn release(gpa: Allocator, st: *State, kwin: *Side) void {
    var buf: [64]u8 = undefined;
    var framed: [16]u64 = undefined;
    var framed_len: usize = 0;
    for (st.held.items) |h| {
        const op = if (h.key) ifaces.ei_keyboard.request.key else ifaces.ei_button.request.button;
        const bytes = encode(&buf, h.object, op, &.{ .{ .u32 = h.code }, .{ .u32 = 0 } });
        sock.sendAll(kwin.fd, bytes, &.{}) catch return;
        const dev = st.owner.get(h.object) orelse continue;
        for (framed[0..framed_len]) |f| {
            if (f == dev) break;
        } else if (framed_len < framed.len) {
            framed[framed_len] = dev;
            framed_len += 1;
        }
    }
    const now_us: u64 = @intCast(@divTrunc(sock.nowNs(), std.time.ns_per_us));
    for (framed[0..framed_len]) |dev| {
        const bytes = encode(&buf, dev, ifaces.ei_device.request.frame, &.{ .{ .u32 = st.last_serial }, .{ .u64 = now_us } });
        sock.sendAll(kwin.fd, bytes, &.{}) catch return;
    }
    st.held.clearRetainingCapacity();
    if (st.connection == 0) return;
    // A sync: once KWin answers, it has handled the releases.
    const cb = st.max_client_id + 1;
    st.objects.put(gpa, cb, &ifaces.ei_callback.interface) catch return;
    sock.sendAll(kwin.fd, encode(&buf, st.connection, ifaces.ei_connection.request.sync, &.{ .{ .u64 = cb }, .{ .u32 = ifaces.ei_callback.interface.version } }), &.{}) catch return;
    const until = sock.nowNs() + sync_ms * std.time.ns_per_ms;
    wait: while (sock.nowNs() < until) {
        sock.waitAny(&.{kwin.fd}, 10);
        if (!kwin.fill(gpa)) return;
        while (kwin.next()) |bytes| {
            const len = bytes.len;
            const object = std.mem.readInt(u64, bytes[0..8], .little);
            const opcode = std.mem.readInt(u32, bytes[12..16], .little);
            const iface = st.objects.get(object);
            // A ping still wants its pong.
            if (iface == &ifaces.ei_connection.interface and opcode == ifaces.ei_connection.event.ping and len >= 24) {
                const ping = std.mem.readInt(u64, bytes[16..24], .little);
                sock.sendAll(kwin.fd, encode(&buf, ping, ifaces.ei_pingpong.request.done, &.{.{ .u64 = 0 }}), &.{}) catch return;
            }
            const done = object == cb;
            _ = st.observe(bytes, false);
            sock.closeAll(kwin.fds.items);
            kwin.fds.clearRetainingCapacity();
            kwin.consume(len);
            if (done) break :wait;
        }
    }
    sock.sendAll(kwin.fd, encode(&buf, st.connection, ifaces.ei_connection.request.disconnect, &.{}), &.{}) catch {};
}

const testing = std.testing;

test "a server gone as KWin writes to it: the guardian still releases what it held" {
    const gpa = testing.allocator;
    const k = try sock.pair();
    const sv = try sock.pair();
    // The guardian's ends are k[0] and sv[0]; the test plays KWin on k[1].
    defer _ = linux.close(k[1]);
    const r = try gpa.create(Relay);
    defer gpa.destroy(r);
    r.* = .{ .st = .{ .gpa = gpa }, .server = .{ .fd = sv[0] }, .kwin = .{ .fd = k[0] } };
    defer r.deinit(gpa);
    try r.st.objects.put(gpa, 4, &ifaces.ei_device.interface);
    try r.st.objects.put(gpa, 5, &ifaces.ei_keyboard.interface);
    try r.st.owner.put(gpa, 5, 4);
    var buf: [64]u8 = undefined;
    // The server held Shift, then died; KWin wrote to it meanwhile.
    try testing.expect(r.st.observe(encode(&buf, 5, ifaces.ei_keyboard.request.key, &.{ .{ .u32 = 42 }, .{ .u32 = 1 } }), true));
    _ = linux.close(sv[1]);
    try sock.sendAll(k[1], encode(&buf, 4, ifaces.ei_device.event.resumed, &.{.{ .u32 = 9 }}), &.{});
    try testing.expect(r.step(gpa, false, true));
    // KWin reads Shift released, then the frame.
    var got: [128]u8 = undefined;
    var fds: std.ArrayList(i32) = .empty;
    defer fds.deinit(gpa);
    const n = try sock.recvSome(k[1], &got, &fds, gpa, sock.deadlineIn(500));
    try testing.expect(n >= 24);
    try testing.expectEqual(@as(u64, 5), std.mem.readInt(u64, got[0..8], .little));
    try testing.expectEqual(ifaces.ei_keyboard.request.key, std.mem.readInt(u32, got[12..16], .little));
    try testing.expectEqual(@as(u32, 42), std.mem.readInt(u32, got[16..20], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, got[20..24], .little));
    try testing.expectEqual(@as(usize, 0), r.st.held.items.len);
}

test "the guardian reads keys and buttons held from the requests it relays, and releases them" {
    var st: State = .{ .gpa = testing.allocator };
    defer st.deinit();
    try st.objects.put(testing.allocator, 5, &ifaces.ei_keyboard.interface);
    try st.objects.put(testing.allocator, 6, &ifaces.ei_button.interface);
    try st.objects.put(testing.allocator, 4, &ifaces.ei_device.interface);
    var buf: [64]u8 = undefined;
    // KWin names the device's keyboard, with a serial on a resume.
    try testing.expect(st.observe(encode(&buf, 4, ifaces.ei_device.event.resumed, &.{.{ .u32 = 77 }}), false));
    try testing.expectEqual(@as(u32, 77), st.last_serial);
    // Shift (42) down, a button down then up, x (45) down then up.
    try testing.expect(st.observe(encode(&buf, 5, ifaces.ei_keyboard.request.key, &.{ .{ .u32 = 42 }, .{ .u32 = 1 } }), true));
    try testing.expect(st.observe(encode(&buf, 6, ifaces.ei_button.request.button, &.{ .{ .u32 = 0x110 }, .{ .u32 = 1 } }), true));
    try testing.expect(st.observe(encode(&buf, 6, ifaces.ei_button.request.button, &.{ .{ .u32 = 0x110 }, .{ .u32 = 0 } }), true));
    try testing.expect(st.observe(encode(&buf, 5, ifaces.ei_keyboard.request.key, &.{ .{ .u32 = 45 }, .{ .u32 = 1 } }), true));
    try testing.expect(st.observe(encode(&buf, 5, ifaces.ei_keyboard.request.key, &.{ .{ .u32 = 45 }, .{ .u32 = 0 } }), true));
    try testing.expectEqual(@as(usize, 1), st.held.items.len);
    try testing.expectEqual(@as(u32, 42), st.held.items[0].code);
    try testing.expect(st.held.items[0].key);
    // A truncated message breaks the format.
    const whole = encode(&buf, 5, ifaces.ei_keyboard.request.key, &.{ .{ .u32 = 42 }, .{ .u32 = 1 } });
    var cut: [20]u8 = undefined;
    @memcpy(&cut, whole[0..20]);
    try testing.expect(!st.observe(&cut, true));
}
