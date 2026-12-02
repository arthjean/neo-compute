//! The clipboard of KDE (US-108) and wlroots (US-112) through
//! `ext-data-control-v1`, else wlroots' `zwlr_data_control_manager_v1`: a
//! client that reads and sets the selection without a focused surface,
//! which KWin, sway and labwc offer any client. Both protocols have the
//! same requests and events in the same order: one set of opcodes serves
//! both, with the interfaces chosen at the first use.
//!
//! The connection lives on a thread of its own: another application may
//! paste the text this client owns at any moment, between tools, and the
//! compositor then asks for it (`send`). The dispatcher posts one request
//! at a time (`set`, `read`) and waits for its answer, bounded; nothing but
//! the thread touches the connection.
//!
//! An offer whose formats include `x-kde-passwordManagerHint` (KDE's
//! password managers, KeePassXC) is a secret: nothing of it is read
//! (FR-26). Wayland does not name the owner's process.

const std = @import("std");
const linux = std.os.linux;
const core = @import("core");
const wl = @import("../wire/wayland.zig");
const sock = @import("../wire/sock.zig");
const gnome_clip = @import("../gnome/clipboard.zig");
const Allocator = std.mem.Allocator;
const Read = core.clipboard.Read;
const Write = core.clipboard.Write;

const ifc = wl.ifaces;
pub const open_failed_text = "Presse-papiers KDE indisponible : KWin n'offre pas ext-data-control. Réessaie dans un instant.";
pub const empty_text = gnome_clip.empty_text;
pub const unresponsive_text = gnome_clip.unresponsive_text;
pub const secret_mime = gnome_clip.secret_mime;
const read_ms = gnome_clip.read_ms;
const text_mimes = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "TEXT", "STRING" };
const max_read_bytes = 4 << 20;

const Op = enum(u8) { none, set, read };

const Offer = struct { id: u32, mimes: std.ArrayList([]u8) = .empty };

/// The interfaces of one data-control protocol.
const Proto = struct {
    manager: *const wl.Interface,
    device: *const wl.Interface,
    source: *const wl.Interface,
    offer: *const wl.Interface,

    fn of(comptime m: type, comptime d: type, comptime s: type, comptime o: type) Proto {
        return .{ .manager = &m.interface, .device = &d.interface, .source = &s.interface, .offer = &o.interface };
    }
};

const ext_proto: Proto = .of(ifc.ext_data_control_manager_v1, ifc.ext_data_control_device_v1, ifc.ext_data_control_source_v1, ifc.ext_data_control_offer_v1);
const wlr_proto: Proto = .of(ifc.zwlr_data_control_manager_v1, ifc.zwlr_data_control_device_v1, ifc.zwlr_data_control_source_v1, ifc.zwlr_data_control_offer_v1);

comptime {
    // One set of opcodes for both protocols.
    const pairs = .{
        .{ ifc.ext_data_control_manager_v1, ifc.zwlr_data_control_manager_v1 },
        .{ ifc.ext_data_control_device_v1, ifc.zwlr_data_control_device_v1 },
        .{ ifc.ext_data_control_source_v1, ifc.zwlr_data_control_source_v1 },
        .{ ifc.ext_data_control_offer_v1, ifc.zwlr_data_control_offer_v1 },
    };
    for (pairs) |p| {
        for (p[0].interface.requests, 0..) |r, i| std.debug.assert(std.mem.eql(u8, r.name, p[1].interface.requests[i].name) and r.args.len == p[1].interface.requests[i].args.len);
        for (p[0].interface.events, 0..) |e, i| std.debug.assert(std.mem.eql(u8, e.name, p[1].interface.events[i].name) and e.args.len == p[1].interface.events[i].args.len);
    }
}

pub const Clipboard = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    wake: i32 = -1,
    op: std.atomic.Value(Op) = .init(.none),
    done: std.atomic.Value(bool) = .init(false),
    req_text: std.ArrayList(u8) = .empty,
    answer: Answer = .{ .failed = open_failed_text },
    data: std.ArrayList(u8) = .empty,
    formats_out: std.ArrayList([]const u8) = .empty,
    /// The refusal when no data-control protocol answers, naming the
    /// compositor.
    failed_text: []const u8 = open_failed_text,
    /// Selection changes the compositor announced, and pastes of the owned
    /// text.
    owner_changes: std.atomic.Value(u32) = .init(0),
    transfers: std.atomic.Value(u32) = .init(0),

    // Thread state.
    conn: ?wl.Connection = null,
    proto: Proto = ext_proto,
    manager: u32 = 0,
    device: u32 = 0,
    source: u32 = 0,
    owned: std.ArrayList(u8) = .empty,
    /// Offers announced and not yet the selection, and the selection's.
    pending: std.ArrayList(Offer) = .empty,
    current: ?Offer = null,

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
        cb.data.deinit(cb.gpa);
        cb.formats_out.deinit(cb.gpa);
        cb.pending.deinit(cb.gpa);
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

    fn request(cb: *Clipboard, op: Op, text: []const u8, wait_ms: u32, cancel: *const std.atomic.Value(bool)) ?Answer {
        if (!cb.ensureThread()) return .{ .failed = cb.failed_text };
        const deadline = sock.nowNs() + @as(u64, wait_ms) * std.time.ns_per_ms;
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

    pub fn write(cb: *Clipboard, text: []const u8, cancel: *const std.atomic.Value(bool)) Write {
        const a = cb.request(.set, text, 1500, cancel) orelse return .{ .failed = cb.failed_text };
        return switch (a) {
            .ok => .ok,
            .failed => |m| .{ .failed = m },
            else => .{ .failed = cb.failed_text },
        };
    }

    pub fn read(cb: *Clipboard, arena: Allocator, max_chars: usize, cancel: *const std.atomic.Value(bool)) Read {
        const wait: u32 = if (cb.conn == null) 1000 + read_ms + 100 else read_ms + 100;
        const a = cb.request(.read, "", wait, cancel) orelse return .{ .failed = unresponsive_text };
        return switch (a) {
            .text => |t| .{ .text = .{ .text = arena.dupe(u8, core.clipboard.prefixChars(t.text, max_chars)) catch return .{ .failed = "Mémoire insuffisante : réessaie." }, .total = t.total, .owner_pid = null } },
            .no_text => |f| blk: {
                const out = arena.alloc([]const u8, f.len) catch return .{ .failed = "Mémoire insuffisante : réessaie." };
                for (f, out) |s, *o| o.* = arena.dupe(u8, s) catch return .{ .failed = "Mémoire insuffisante : réessaie." };
                break :blk .{ .no_text = .{ .formats = out, .owner_pid = null } };
            },
            .secret => .{ .secret = .{ .marker = .exclude_monitor, .owner_pid = null } },
            .empty => .{ .failed = empty_text },
            .unresponsive => .{ .failed = unresponsive_text },
            .failed => |m| .{ .failed = m },
            .ok => .{ .failed = cb.failed_text },
        };
    }

    // ------------------------------------------------------------ thread

    fn run(cb: *Clipboard) void {
        var arena: std.heap.ArenaAllocator = .init(cb.gpa);
        defer arena.deinit();
        while (!cb.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            if (cb.conn != null) cb.drain();
            cb.serveRequest(a);
            var pfd = [2]linux.pollfd{
                .{ .fd = cb.wake, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (cb.conn) |c| c.fd else -1, .events = linux.POLL.IN, .revents = 0 },
            };
            if (cb.op.load(.acquire) != .none) continue;
            var ts: linux.timespec = .{ .sec = 1, .nsec = 0 };
            _ = linux.ppoll(&pfd, 2, &ts, null);
            if (pfd[0].revents & linux.POLL.IN != 0) {
                var v: u64 = 0;
                _ = linux.read(cb.wake, std.mem.asBytes(&v), 8);
            }
        }
    }

    fn open(cb: *Clipboard) bool {
        if (cb.conn != null) return true;
        cb.conn = wl.Connection.connect(cb.gpa, cb.env) catch return false;
        const c = &cb.conn.?;
        const deadline = sock.nowNs() + 1000 * std.time.ns_per_ms;
        c.readRegistry(deadline) catch return cb.fail();
        const sg = c.global("wl_seat") orelse return cb.fail();
        if (c.global("ext_data_control_manager_v1")) |mg| {
            cb.proto = ext_proto;
            cb.manager = c.bind(mg, ifc.ext_data_control_manager_v1) catch return cb.fail();
        } else if (c.global("zwlr_data_control_manager_v1")) |mg| {
            cb.proto = wlr_proto;
            cb.manager = c.bind(mg, ifc.zwlr_data_control_manager_v1) catch return cb.fail();
        } else return cb.fail();
        const seat = c.bind(sg, ifc.wl_seat) catch return cb.fail();
        cb.device = c.newId(cb.proto.device) catch return cb.fail();
        c.request(cb.manager, ifc.ext_data_control_manager_v1.request.get_data_device, &.{ .{ .new_id = cb.device }, .{ .object = seat } }) catch return cb.fail();
        // The current selection comes at once, through the sink.
        c.roundtrip(deadline, Sink{ .cb = cb }) catch return cb.fail();
        return cb.conn != null;
    }

    fn fail(cb: *Clipboard) bool {
        cb.close();
        return false;
    }

    fn freeOffer(cb: *Clipboard, o: *Offer) void {
        for (o.mimes.items) |m| cb.gpa.free(m);
        o.mimes.deinit(cb.gpa);
        if (cb.conn) |*c| c.request(o.id, ifc.ext_data_control_offer_v1.request.destroy, &.{}) catch {};
    }

    fn close(cb: *Clipboard) void {
        if (cb.current) |*o| cb.freeOffer(o);
        cb.current = null;
        for (cb.pending.items) |*o| cb.freeOffer(o);
        cb.pending.clearRetainingCapacity();
        if (cb.conn) |*c| c.deinit();
        cb.conn = null;
        cb.source = 0;
    }

    /// Every event the connection holds.
    fn drain(cb: *Clipboard) void {
        while (cb.conn) |*c| {
            const e = c.dispatch(sock.nowNs()) catch |err| {
                if (err != error.Timeout) cb.close();
                return;
            };
            cb.onEvent(e);
        }
    }

    /// The events a round trip reads before its callback.
    const Sink = struct {
        cb: *Clipboard,
        pub fn event(s: Sink, _: *wl.Connection, e: wl.Event) void {
            s.cb.onEvent(e);
        }
    };

    fn offerOf(cb: *Clipboard, id: u32) ?*Offer {
        if (cb.current) |*o| if (o.id == id) return o;
        for (cb.pending.items) |*o| if (o.id == id) return o;
        return null;
    }

    fn is(e: wl.Event, iface: *const wl.Interface, opcode: u16) bool {
        return e.interface == iface and e.opcode == opcode;
    }

    /// Which protocol serves, for the selftest.
    pub fn protocol(cb: *const Clipboard) []const u8 {
        return cb.proto.manager.name;
    }

    fn onEvent(cb: *Clipboard, e: wl.Event) void {
        const c = &cb.conn.?;
        if (is(e, cb.proto.device, ifc.ext_data_control_device_v1.event.data_offer)) {
            cb.pending.append(cb.gpa, .{ .id = e.args[0].new_id }) catch {};
        } else if (is(e, cb.proto.offer, ifc.ext_data_control_offer_v1.event.offer)) {
            const o = cb.offerOf(e.object) orelse return;
            const m = cb.gpa.dupe(u8, e.args[0].string orelse return) catch return;
            o.mimes.append(cb.gpa, m) catch cb.gpa.free(m);
        } else if (is(e, cb.proto.device, ifc.ext_data_control_device_v1.event.selection)) {
            if (cb.current) |*o| cb.freeOffer(o);
            cb.current = null;
            const id = e.args[0].object;
            for (cb.pending.items, 0..) |o, i| if (o.id == id) {
                cb.current = cb.pending.swapRemove(i);
                break;
            };
            _ = cb.owner_changes.fetchAdd(1, .acq_rel);
        } else if (is(e, cb.proto.device, ifc.ext_data_control_device_v1.event.finished)) {
            cb.close();
        } else if (is(e, cb.proto.source, ifc.ext_data_control_source_v1.event.send)) {
            const fd = e.args[1].fd;
            defer _ = linux.close(fd);
            if (e.object != cb.source) return;
            var off: usize = 0;
            while (off < cb.owned.items.len) {
                const n = linux.write(fd, cb.owned.items[off..].ptr, cb.owned.items.len - off);
                if (linux.errno(n) != .SUCCESS) break;
                off += n;
            }
            _ = cb.transfers.fetchAdd(1, .acq_rel);
        } else if (is(e, cb.proto.source, ifc.ext_data_control_source_v1.event.cancelled)) {
            c.request(e.object, ifc.ext_data_control_source_v1.request.destroy, &.{}) catch {};
            if (e.object == cb.source) cb.source = 0;
        }
    }

    fn serveRequest(cb: *Clipboard, a: Allocator) void {
        const op = cb.op.load(.acquire);
        if (op == .none) return;
        cb.answer = switch (op) {
            .none => unreachable,
            .set => cb.doSet(),
            .read => cb.doRead(a),
        };
        cb.done.store(true, .release);
        cb.op.store(.none, .release);
    }

    fn doSet(cb: *Clipboard) Answer {
        if (!cb.open()) return .{ .failed = cb.failed_text };
        const c = &cb.conn.?;
        cb.owned.clearRetainingCapacity();
        cb.owned.appendSlice(cb.gpa, cb.req_text.items) catch return .{ .failed = "Mémoire insuffisante : réessaie." };
        const src = c.newId(cb.proto.source) catch return .{ .failed = cb.failed_text };
        c.request(cb.manager, ifc.ext_data_control_manager_v1.request.create_data_source, &.{.{ .new_id = src }}) catch return .{ .failed = cb.failed_text };
        for (text_mimes) |m| c.request(src, ifc.ext_data_control_source_v1.request.offer, &.{.{ .string = m }}) catch return .{ .failed = cb.failed_text };
        c.request(cb.device, ifc.ext_data_control_device_v1.request.set_selection, &.{.{ .object = src }}) catch return .{ .failed = cb.failed_text };
        cb.source = src;
        c.roundtrip(sock.deadlineIn(1000), Sink{ .cb = cb }) catch return .{ .failed = cb.failed_text };
        return .ok;
    }

    fn doRead(cb: *Clipboard, a: Allocator) Answer {
        if (!cb.open()) return .{ .failed = cb.failed_text };
        const o = cb.current orelse return .empty;
        for (o.mimes.items) |m| if (std.mem.eql(u8, m, secret_mime)) return .secret;
        // This client's own text: answered from it, since the compositor
        // would ask this very thread for it.
        if (cb.source != 0) return cb.textOf(a, cb.owned.items);
        var mime: ?[]const u8 = null;
        outer: for (text_mimes) |want| {
            for (o.mimes.items) |m| if (std.mem.eql(u8, m, want)) {
                mime = want;
                break :outer;
            };
        }
        const chosen = mime orelse {
            cb.formats_out.clearRetainingCapacity();
            for (o.mimes.items) |m| cb.formats_out.append(cb.gpa, m) catch break;
            return .{ .no_text = cb.formats_out.items };
        };
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return .{ .failed = cb.failed_text };
        defer _ = linux.close(fds[0]);
        const c = &cb.conn.?;
        c.request(o.id, ifc.ext_data_control_offer_v1.request.receive, &.{ .{ .string = chosen }, .{ .fd = fds[1] } }) catch {
            _ = linux.close(fds[1]);
            return .{ .failed = cb.failed_text };
        };
        _ = linux.close(fds[1]);
        cb.data.clearRetainingCapacity();
        const until = sock.nowNs() + read_ms * std.time.ns_per_ms;
        var buf: [16 * 1024]u8 = undefined;
        while (cb.data.items.len < max_read_bytes) {
            const now = sock.nowNs();
            if (now >= until) return .unresponsive;
            var pfd = [1]linux.pollfd{.{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&pfd, 1, @intCast(@max(1, (until - now) / std.time.ns_per_ms)));
            if (pfd[0].revents == 0) continue;
            const n = linux.read(fds[0], &buf, buf.len);
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            cb.data.appendSlice(cb.gpa, buf[0..n]) catch break;
        }
        return cb.textOf(a, cb.data.items);
    }

    fn textOf(cb: *Clipboard, a: Allocator, bytes: []const u8) Answer {
        _ = .{ cb, a };
        if (!std.unicode.utf8ValidateSlice(bytes)) return .{ .failed = "Presse-papiers illisible : texte qui n'est pas de l'UTF-8." };
        const total = std.unicode.utf8CountCodepoints(bytes) catch bytes.len;
        return .{ .text = .{ .text = bytes, .total = total } };
    }
};
