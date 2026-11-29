//! GNOME's clipboard through the clipboard of a Mutter RemoteDesktop
//! session (US-098, assumption A40): `SetSelection` makes this session the
//! owner of a text, which it then hands to each application that pastes
//! (`SelectionTransfer`, answered by `SelectionWrite` and
//! `SelectionWriteDone`); `SelectionRead` reads the current owner's
//! content through a pipe Mutter fills; `SelectionOwnerChanged` gives the
//! owner's formats at each change, the first at `EnableClipboard`.
//!
//! The session lives on a connection of its own, which one thread owns:
//! another application may paste at any moment, between tools, and must
//! get its text. The dispatcher posts one request at a time (`set`,
//! `read`) and waits for its answer, bounded; nothing but the thread
//! touches the connection.
//!
//! A format the owner advertises marks a content secret, as KDE's password
//! managers do (`x-kde-passwordManagerHint`, also set by KeePassXC): then
//! nothing of it is read (FR-26). Mutter does not name the owner's
//! process, so a `deny` owner is not recognised by its pid here.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const Allocator = std.mem.Allocator;
const Read = core.clipboard.Read;
const Write = core.clipboard.Write;

const rd = dbus.ifaces.org_gnome_Mutter_RemoteDesktop;
const rds = dbus.ifaces.org_gnome_Mutter_RemoteDesktop_Session;
const mutter_rd = "org.gnome.Mutter.RemoteDesktop";
const Entry = dbus.DictEntry([]const u8, dbus.Variant);

/// PRD, US-098.
pub const unresponsive_text = "Presse-papiers illisible : l'application propriétaire ne répond pas.";
pub const open_failed_text = "Presse-papiers GNOME indisponible : la session RemoteDesktop ne s'ouvre pas. Réessaie dans un instant.";
pub const empty_text = "Le presse-papiers est vide : aucune application n'en est propriétaire.";

/// The formats this session offers for a text it owns, and those it reads,
/// in order of preference.
const text_mimes = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "TEXT", "STRING" };
/// The format a password manager adds to keep monitors away (FR-26).
pub const secret_mime = "x-kde-passwordManagerHint";

/// How long the owner has to give its content (PRD, US-098).
pub const read_ms = 200;
/// The bound of one call to Mutter.
const call_ms = 1000;
/// Bytes read at most: the core cuts the text to its output limit, and
/// counts the characters of what is read for the omission line.
const max_read_bytes = 4 << 20;

const Op = enum(u8) { none, set, read };

pub const Clipboard = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    /// Wakes the thread for a request or the stop.
    wake: i32 = -1,

    // The request: written by the dispatcher while `op` is none, then
    // published by `op`; the answer is published by `done`.
    op: std.atomic.Value(Op) = .init(.none),
    done: std.atomic.Value(bool) = .init(false),
    /// The text of a `set`, copied from the caller: a request the
    /// dispatcher stopped waiting for still runs after the tool's arena
    /// was reset.
    req_text: std.ArrayList(u8) = .empty,
    /// The answer, valid until the next request.
    answer: Answer = .{ .failed = open_failed_text },
    data: std.ArrayList(u8) = .empty,
    formats_out: std.ArrayList([]const u8) = .empty,

    /// Owner changes Mutter signalled, and transfers served (A40).
    owner_changes: std.atomic.Value(u32) = .init(0),
    transfers: std.atomic.Value(u32) = .init(0),
    /// CLOCK_MONOTONIC of the last owner change.
    owner_ns: std.atomic.Value(u64) = .init(0),

    // Thread state.
    bus: ?dbus.Connection = null,
    mutter_buf: [64]u8 = undefined,
    mutter_len: usize = 0,
    session_buf: [128]u8 = undefined,
    session_len: usize = 0,
    /// The text this session owns, served to each paste.
    owned: std.ArrayList(u8) = .empty,
    /// The current owner's formats, and whether it is this session.
    formats: std.ArrayList([]u8) = .empty,
    is_owner: bool = false,
    has_owner: bool = false,

    pub const Answer = union(enum) {
        ok,
        text: struct { text: []const u8, total: usize },
        no_text: []const []const u8,
        secret,
        empty,
        unresponsive,
        failed: []const u8,
    };

    pub fn init(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map) Clipboard {
        return .{ .gpa = gpa, .io = io, .env = env };
    }

    pub fn deinit(cb: *Clipboard) void {
        cb.stop.store(true, .release);
        cb.signal();
        if (cb.thread) |t| t.join();
        cb.thread = null;
        if (cb.wake >= 0) _ = linux.close(cb.wake);
        cb.wake = -1;
        cb.close();
        cb.owned.deinit(cb.gpa);
        cb.req_text.deinit(cb.gpa);
        cb.freeFormats();
        cb.formats.deinit(cb.gpa);
        cb.data.deinit(cb.gpa);
        cb.formats_out.deinit(cb.gpa);
    }

    fn signal(cb: *Clipboard) void {
        if (cb.wake < 0) return;
        const one: u64 = 1;
        _ = linux.write(cb.wake, std.mem.asBytes(&one), 8);
    }

    fn ensureThread(cb: *Clipboard) bool {
        if (cb.thread != null) return true;
        const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(fd) != .SUCCESS) return false;
        cb.wake = @intCast(fd);
        cb.thread = std.Thread.spawn(.{}, run, .{cb}) catch return false;
        return true;
    }

    /// Posts one request and waits for its answer, `wait_ms` at most;
    /// null when the thread did not answer in time (it still finishes the
    /// request, and the next one waits for it).
    fn request(cb: *Clipboard, op: Op, text: []const u8, wait_ms: u32, cancel: *const std.atomic.Value(bool)) ?Answer {
        if (!cb.ensureThread()) return .{ .failed = open_failed_text };
        const deadline = sock.nowNs() + @as(u64, wait_ms) * std.time.ns_per_ms;
        // A request the thread has not finished yet holds the slot.
        while (cb.op.load(.acquire) != .none) {
            if (sock.nowNs() > deadline or cancel.load(.acquire)) return null;
            cb.io.sleep(.fromMicroseconds(500), .awake) catch {};
        }
        cb.req_text.clearRetainingCapacity();
        cb.req_text.appendSlice(cb.gpa, text) catch return .{ .failed = "Mémoire insuffisante : réessaie." };
        cb.done.store(false, .release);
        cb.op.store(op, .release);
        cb.signal();
        while (!cb.done.load(.acquire)) {
            if (sock.nowNs() > deadline or cancel.load(.acquire)) return null;
            cb.io.sleep(.fromMicroseconds(200), .awake) catch {};
        }
        return cb.answer;
    }

    /// Makes this session the owner of `text`.
    pub fn write(cb: *Clipboard, text: []const u8, cancel: *const std.atomic.Value(bool)) Write {
        const a = cb.request(.set, text, 2 * call_ms + 500, cancel) orelse return .{ .failed = open_failed_text };
        return switch (a) {
            .ok => .ok,
            .failed => |m| .{ .failed = m },
            else => .{ .failed = open_failed_text },
        };
    }

    /// The current owner's text, cut to `max_chars` code points.
    pub fn read(cb: *Clipboard, arena: Allocator, max_chars: usize, cancel: *const std.atomic.Value(bool)) Read {
        // The owner's 200 ms, plus the session's opening on first use.
        const wait: u32 = if (cb.bus == null) 2 * call_ms + read_ms + 100 else read_ms + 100;
        const a = cb.request(.read, "", wait, cancel) orelse return .{ .failed = unresponsive_text };
        return switch (a) {
            .text => |t| .{ .text = .{ .text = arena.dupe(u8, core.clipboard.prefixChars(t.text, max_chars)) catch return .{ .failed = "Mémoire insuffisante : réessaie." }, .total = t.total, .owner_pid = null } },
            .no_text => |f| .{ .no_text = .{ .formats = dupeAll(arena, f) catch return .{ .failed = "Mémoire insuffisante : réessaie." }, .owner_pid = null } },
            // The marker's name is not shown: the refusal is FR-26's.
            .secret => .{ .secret = .{ .marker = .exclude_monitor, .owner_pid = null } },
            .empty => .{ .failed = empty_text },
            .unresponsive => .{ .failed = unresponsive_text },
            .failed => |m| .{ .failed = m },
            .ok => .{ .failed = open_failed_text },
        };
    }

    fn dupeAll(arena: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
        const out = try arena.alloc([]const u8, list.len);
        for (list, out) |s, *o| o.* = try arena.dupe(u8, s);
        return out;
    }

    // ------------------------------------------------------------ thread

    fn run(cb: *Clipboard) void {
        var arena: std.heap.ArenaAllocator = .init(cb.gpa);
        defer arena.deinit();
        while (!cb.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            if (cb.bus) |*b| {
                // Signals first, then the request, then wait for either.
                cb.drain(a, b);
                if (cb.bus == null) continue;
                cb.serveRequest(a);
                if (cb.bus) |*b2| if (!b2.buffered()) cb.waitEvent(b2.fd);
            } else {
                cb.serveRequest(a);
                if (cb.op.load(.acquire) == .none) cb.waitEvent(-1);
            }
        }
    }

    /// Waits for the bus or a request, 1 s at most (the stop is checked
    /// then).
    fn waitEvent(cb: *Clipboard, bus_fd: i32) void {
        var pfd = [2]linux.pollfd{
            .{ .fd = cb.wake, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = bus_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        var ts: linux.timespec = .{ .sec = 1, .nsec = 0 };
        _ = linux.ppoll(&pfd, if (bus_fd >= 0) 2 else 1, &ts, null);
        if (pfd[0].revents & linux.POLL.IN != 0) {
            var v: u64 = 0;
            _ = linux.read(cb.wake, std.mem.asBytes(&v), 8);
        }
    }

    fn serveRequest(cb: *Clipboard, a: Allocator) void {
        const op = cb.op.load(.acquire);
        if (op == .none) return;
        cb.answer = switch (op) {
            .none => unreachable,
            .set => cb.doSet(a),
            .read => cb.doRead(a),
        };
        cb.done.store(true, .release);
        cb.op.store(.none, .release);
    }

    fn session(cb: *const Clipboard) []const u8 {
        return cb.session_buf[0..cb.session_len];
    }

    fn mutter(cb: *const Clipboard) []const u8 {
        return cb.mutter_buf[0..cb.mutter_len];
    }

    /// A RemoteDesktop session with its clipboard enabled.
    fn open(cb: *Clipboard, a: Allocator) bool {
        if (cb.bus != null) return true;
        cb.bus = dbus.Connection.session(cb.gpa, cb.env, call_ms) catch return false;
        const b = &cb.bus.?;
        const owner = (b.ownerOf(a, mutter_rd, call_ms) catch null) orelse return cb.fail();
        if (owner.len > cb.mutter_buf.len) return cb.fail();
        @memcpy(cb.mutter_buf[0..owner.len], owner);
        cb.mutter_len = owner.len;
        const path = (b.callTyped(a, mutter_rd, "/org/gnome/Mutter/RemoteDesktop", rd.CreateSession, .{}, struct { dbus.ObjectPath }, call_ms) catch return cb.fail())[0].path;
        if (path.len > cb.session_buf.len) return cb.fail();
        @memcpy(cb.session_buf[0..path.len], path);
        cb.session_len = path.len;
        _ = b.callTyped(a, mutter_rd, path, rds.Start, .{}, struct {}, call_ms) catch return cb.fail();
        _ = b.callTyped(a, mutter_rd, path, rds.EnableClipboard, .{@as([]const Entry, &.{})}, struct {}, call_ms) catch return cb.fail();
        // The current owner's formats come as a first SelectionOwnerChanged.
        cb.drain(a, b);
        return cb.bus != null;
    }

    fn fail(cb: *Clipboard) bool {
        cb.close();
        return false;
    }

    fn close(cb: *Clipboard) void {
        if (cb.bus) |*b| {
            if (cb.session_len > 0) {
                var arena: std.heap.ArenaAllocator = .init(cb.gpa);
                defer arena.deinit();
                _ = b.callTyped(arena.allocator(), mutter_rd, cb.session(), rds.Stop, .{}, struct {}, 200) catch {};
            }
            b.deinit();
        }
        cb.bus = null;
        cb.session_len = 0;
        cb.is_owner = false;
        cb.has_owner = false;
        cb.freeFormats();
    }

    fn freeFormats(cb: *Clipboard) void {
        for (cb.formats.items) |f| cb.gpa.free(f);
        cb.formats.clearRetainingCapacity();
    }

    /// Handles every message waiting: Mutter's signals to this session.
    fn drain(cb: *Clipboard, a: Allocator, b: *dbus.Connection) void {
        while (true) {
            const m = (b.next(a, 0) catch {
                cb.close();
                return;
            }) orelse return;
            defer m.closeFds();
            // A unicast signal bypasses match rules: only Mutter's count.
            if (m.header.sender == null or !std.mem.eql(u8, m.header.sender.?, cb.mutter())) continue;
            if (m.header.path == null or !std.mem.eql(u8, m.header.path.?, cb.session())) continue;
            if (m.is(rds.SelectionOwnerChanged)) {
                cb.ownerChanged(m);
            } else if (m.is(rds.SelectionTransfer)) {
                cb.transfer(a, b, m);
            } else if (m.is(rds.Closed)) {
                cb.close();
                return;
            }
        }
    }

    fn ownerChanged(cb: *Clipboard, m: dbus.Message) void {
        const opts = (m.read(struct { []const Entry }) catch return)[0];
        cb.freeFormats();
        cb.is_owner = false;
        cb.has_owner = true;
        for (opts) |e| {
            if (std.mem.eql(u8, e.key, "mime-types")) {
                // The RemoteDesktop session wraps the list in a tuple,
                // `(as)` (`pack_mime_types` in Mutter 51), where Mutter's
                // own Clipboard interface sends `as`.
                const list = mimeList(e.value) orelse continue;
                for (list) |f| if (f == .s) {
                    cb.formats.append(cb.gpa, cb.gpa.dupe(u8, f.s) catch continue) catch {};
                };
            } else if (std.mem.eql(u8, e.key, "session-is-owner")) {
                cb.is_owner = e.value.as(bool) catch false;
            }
        }
        cb.owner_ns.store(sock.nowNs(), .release);
        _ = cb.owner_changes.fetchAdd(1, .acq_rel);
    }

    fn mimeList(v: dbus.Variant) ?[]const dbus.Value {
        if (std.mem.eql(u8, v.sig, "as") and v.value == .a) return v.value.a.items;
        if (std.mem.eql(u8, v.sig, "(as)") and v.value == .r and v.value.r.len == 1 and v.value.r[0] == .a) return v.value.r[0].a.items;
        return null;
    }

    /// An application pastes the text this session owns.
    fn transfer(cb: *Clipboard, a: Allocator, b: *dbus.Connection, m: dbus.Message) void {
        const args = m.read(struct { []const u8, u32 }) catch return;
        const serial = args[1];
        const ok = blk: {
            if (!cb.isText(args[0])) break :blk false;
            const fd = (b.callTyped(a, mutter_rd, cb.session(), rds.SelectionWrite, .{serial}, struct { dbus.Fd }, call_ms) catch break :blk false)[0].fd;
            defer _ = linux.close(fd);
            break :blk writeAll(fd, cb.owned.items, sock.nowNs() + call_ms * std.time.ns_per_ms);
        };
        _ = b.callTyped(a, mutter_rd, cb.session(), rds.SelectionWriteDone, .{ serial, ok }, struct {}, call_ms) catch {};
        if (ok) _ = cb.transfers.fetchAdd(1, .acq_rel);
    }

    fn isText(_: *const Clipboard, mime: []const u8) bool {
        for (text_mimes) |t| if (std.mem.eql(u8, t, mime)) return true;
        return false;
    }

    fn doSet(cb: *Clipboard, a: Allocator) Answer {
        if (!cb.open(a)) return .{ .failed = open_failed_text };
        cb.owned.clearRetainingCapacity();
        cb.owned.appendSlice(cb.gpa, cb.req_text.items) catch return .{ .failed = "Mémoire insuffisante : réessaie." };
        const b = &cb.bus.?;
        const mimes = dbus.Variant.of(a, @as([]const []const u8, &text_mimes)) catch return .{ .failed = "Mémoire insuffisante : réessaie." };
        _ = b.callTyped(a, mutter_rd, cb.session(), rds.SetSelection, .{@as([]const Entry, &.{.{ .key = "mime-types", .value = mimes }})}, struct {}, call_ms) catch {
            const why = std.fmt.allocPrint(a, "Presse-papiers GNOME : SetSelection refusé ({s}). Réessaie.", .{b.errorText()}) catch open_failed_text;
            cb.close();
            return .{ .failed = why };
        };
        cb.is_owner = true;
        return .ok;
    }

    fn doRead(cb: *Clipboard, a: Allocator) Answer {
        const t0 = sock.nowNs();
        if (!cb.open(a)) return .{ .failed = open_failed_text };
        const b = &cb.bus.?;
        // Mutter refuses to read a session's own selection: it is the text
        // this session wrote.
        if (cb.is_owner) return cb.textOf(cb.owned.items);
        if (!cb.has_owner) return .empty;
        for (cb.formats.items) |f| if (std.mem.eql(u8, f, secret_mime)) return .secret;
        const chosen = cb.textFormat() orelse {
            cb.formats_out.clearRetainingCapacity();
            for (cb.formats.items) |f| cb.formats_out.append(cb.gpa, f) catch {};
            return .{ .no_text = cb.formats_out.items };
        };
        const deadline = t0 + read_ms * std.time.ns_per_ms;
        const left_ms: u32 = @intCast(@max(1, (deadline -| sock.nowNs()) / std.time.ns_per_ms));
        const fd = (b.callTyped(a, mutter_rd, cb.session(), rds.SelectionRead, .{chosen}, struct { dbus.Fd }, left_ms) catch |e| {
            // A read Mutter still holds from an owner that never answered.
            if (e == error.RemoteError and std.mem.indexOf(u8, b.errorText(), "parallel") != null) return .unresponsive;
            if (e == error.Timeout) return .unresponsive;
            if (e == error.RemoteError and std.mem.indexOf(u8, b.errorText(), "No selection owner") != null) return .empty;
            return .{ .failed = std.fmt.allocPrint(a, "Presse-papiers GNOME : SelectionRead refusé ({s}). Réessaie.", .{if (e == error.RemoteError) b.errorText() else @errorName(e)}) catch open_failed_text };
        })[0].fd;
        defer _ = linux.close(fd);
        cb.data.clearRetainingCapacity();
        if (!readAll(cb.gpa, fd, &cb.data, deadline)) return .unresponsive;
        // An owner that took the selection after the formats were read
        // was signalled before Mutter served the read: its formats, kept
        // in the inbox meanwhile, decide (FR-26).
        const changes = cb.owner_changes.load(.acquire);
        cb.drain(a, b);
        if (cb.bus == null) return .{ .failed = open_failed_text };
        if (cb.owner_changes.load(.acquire) != changes) {
            for (cb.formats.items) |f| if (std.mem.eql(u8, f, secret_mime)) return .secret;
            if (cb.is_owner) return cb.textOf(cb.owned.items);
        }
        return cb.textOf(cb.data.items);
    }

    /// The owner's text format this session prefers.
    fn textFormat(cb: *const Clipboard) ?[]const u8 {
        for (text_mimes) |t| for (cb.formats.items) |f| if (std.mem.eql(u8, f, t)) return t;
        return null;
    }

    fn textOf(_: *Clipboard, bytes: []const u8) Answer {
        // A text that is not UTF-8 is cut at its first invalid byte.
        var view_end: usize = bytes.len;
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            var i: usize = 0;
            while (i < bytes.len) {
                const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch break;
                if (i + n > bytes.len) break;
                _ = std.unicode.utf8Decode(bytes[i..][0..n]) catch break;
                i += n;
            }
            view_end = i;
        }
        const text = bytes[0..view_end];
        return .{ .text = .{ .text = text, .total = std.unicode.utf8CountCodepoints(text) catch text.len } };
    }
};

/// Writes `bytes` to the pipe `fd`, blocking, until `deadline`.
fn writeAll(fd: i32, bytes: []const u8, deadline: u64) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = linux.write(fd, bytes[off..].ptr, bytes.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => off += n,
            .INTR => {},
            .AGAIN => {
                if (sock.nowNs() > deadline) return false;
                var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
                var ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
                _ = linux.ppoll(&pfd, 1, &ts, null);
            },
            else => return false,
        }
    }
    return true;
}

/// Reads the pipe `fd` to its end, `max_read_bytes` at most, until
/// `deadline`; false when the writer did not finish in time.
fn readAll(gpa: Allocator, fd: i32, out: *std.ArrayList(u8), deadline: u64) bool {
    var buf: [16384]u8 = undefined;
    while (true) {
        const now = sock.nowNs();
        if (now >= deadline) return false;
        const left = deadline - now;
        var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        var ts: linux.timespec = .{ .sec = @intCast(left / std.time.ns_per_s), .nsec = @intCast(left % std.time.ns_per_s) };
        const rc = linux.ppoll(&pfd, 1, &ts, null);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return false;
        if (rc == 0) return false;
        const n = linux.read(fd, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR, .AGAIN => continue,
            else => return false,
        }
        if (n == 0) return true;
        if (out.items.len < max_read_bytes) out.appendSlice(gpa, buf[0..@min(n, max_read_bytes - out.items.len)]) catch return false;
    }
}

const testing = std.testing;

test "a pipe read to its end, and a writer that never finishes is cut at the deadline" {
    var fds: [2]i32 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    _ = linux.write(fds[1], "héllo", 6);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    // The writer is still open: no end before the deadline.
    try testing.expect(!readAll(testing.allocator, fds[0], &out, sock.nowNs() + 20 * std.time.ns_per_ms));
    try testing.expectEqualStrings("héllo", out.items);
    _ = linux.close(fds[1]);
    out.clearRetainingCapacity();
    try testing.expect(readAll(testing.allocator, fds[0], &out, sock.nowNs() + 20 * std.time.ns_per_ms));
    _ = linux.close(fds[0]);
}

test "the owner's formats are read as Mutter's RemoteDesktop session and its Clipboard send them" {
    const items = [_]dbus.Value{ .{ .s = "text/plain" }, .{ .s = secret_mime } };
    const arr: dbus.Value = .{ .a = .{ .elem = "s", .items = &items } };
    try testing.expectEqual(@as(usize, 2), Clipboard.mimeList(.{ .sig = "as", .value = arr }).?.len);
    const tuple = [_]dbus.Value{arr};
    try testing.expectEqualStrings(secret_mime, Clipboard.mimeList(.{ .sig = "(as)", .value = .{ .r = &tuple } }).?[1].s);
    try testing.expect(Clipboard.mimeList(.{ .sig = "s", .value = .{ .s = "x" } }) == null);
}

test "a text cut at its first invalid byte, counted in code points" {
    var cb: Clipboard = undefined;
    const a = cb.textOf("aé\xffz");
    try testing.expectEqualStrings("aé", a.text.text);
    try testing.expectEqual(@as(usize, 2), a.text.total);
}
