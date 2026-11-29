//! The kill switch's private input channel (US-094, decision 0014,
//! amendment of 2026-11-24): one end of a `SOCK_SEQPACKET` socket pair
//! handed to the verified extension (`OpenInputChannel`), which writes a
//! record per physical input, per re-arm and per change of the focused
//! window: 32 bytes, then the device's name for a physical input. Nothing of it crosses
//! the session bus: a signal reaches every connection that asks, and a
//! monitor (`BecomeMonitor`) reads even a unicast one.
//!
//! This end carries `SO_PASSCRED`: the kernel names the process of each
//! record, and a record that does not come from the Shell's process (a
//! copy of the extension's end elsewhere) is dropped and counted.

const std = @import("std");
const linux = std.os.linux;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("shell.zig");
const Allocator = std.mem.Allocator;

const shell1 = dbus.ifaces.org_neocompute_Shell1;

pub const record_size = 32;
/// The longest device name a record carries (the extension cuts it).
pub const max_name = 96;

pub const Kind = enum(u8) { pointer = 0, key = 1, touch = 2, tablet = 3, _ };

pub const Record = union(enum) {
    /// A switch of Mutter's last input device to one with a node: the new
    /// InputState sequence, the Clutter time of the event (ms) and the
    /// pointer then (stage coordinates), and the device's name (valid
    /// until the next read).
    physical: struct { kind: Kind, seq: u64, time_ms: u64, x: i32, y: i32, device: []const u8 },
    /// The re-arm shortcut on a physical keyboard: the count of presses.
    rearm: u64,
    /// The focused window changed (US-101): its Mutter id (0: none) and
    /// process (0: unknown), CLOCK_MONOTONIC in ms, and whether a gesture
    /// of the user that can change the focused window made the change.
    focus: Focus,
};

pub const Focus = struct { window: u64, pid: u32, time_ms: u64, gesture: bool };

/// One record of the extension's layout (org.neocompute.Shell1.xml); null
/// for any other size or type.
pub fn decode(bytes: []const u8) ?Record {
    if (bytes.len < record_size or bytes.len > record_size + max_name) return null;
    const seq = std.mem.readInt(u64, bytes[8..16], .little);
    return switch (bytes[0]) {
        1 => .{ .physical = .{
            .kind = @fromBackingInt(@intCast(bytes[1])),
            .seq = seq,
            .time_ms = std.mem.readInt(u64, bytes[16..24], .little),
            .x = std.mem.readInt(i32, bytes[24..28], .little),
            .y = std.mem.readInt(i32, bytes[28..32], .little),
            .device = bytes[record_size..],
        } },
        2 => if (bytes.len == record_size) .{ .rearm = seq } else null,
        3 => if (bytes.len == record_size) .{ .focus = .{
            .window = seq,
            .pid = @bitCast(std.mem.readInt(i32, bytes[24..28], .little)),
            .time_ms = std.mem.readInt(u64, bytes[16..24], .little),
            .gesture = bytes[1] & 1 != 0,
        } } else null,
        else => null,
    };
}

const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

/// Room for the credentials and for descriptors a forged record could
/// carry (each closed on arrival).
const Control = extern struct {
    hdr: linux.cmsghdr,
    data: [64]u8,
};

pub const Channel = struct {
    fd: i32 = -1,
    /// The process allowed to write: the Shell's.
    writer: i32 = 0,
    /// Records dropped because another process wrote them.
    forged: u32 = 0,
    /// The last record read; one byte more than the longest, so a longer
    /// one is seen and dropped.
    buf: [record_size + max_name + 1]u8 = undefined,

    /// Makes the pair, sets `SO_PASSCRED` on this end and hands the other
    /// to the extension at `p`, whose process is `shell_pid`.
    pub fn open(a: Allocator, p: shell.Peer, shell_pid: u32) !Channel {
        var ch = try pairFor(@intCast(shell_pid));
        errdefer ch.channel.close();
        // `pairFor` keeps the other end in `peer_fd` until it is sent.
        defer _ = linux.close(ch.peer_fd);
        _ = try p.c.callTyped(a, p.dest, shell.object_path, shell1.OpenInputChannel, .{dbus.Fd{ .fd = ch.peer_fd }}, struct {}, shell.timeout_ms);
        return ch.channel;
    }

    const Pair = struct { channel: Channel, peer_fd: i32 };

    fn pairFor(writer: i32) !Pair {
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS) return error.ConnectFailed;
        errdefer sock.closeAll(&fds);
        const on: i32 = 1;
        if (linux.errno(linux.setsockopt(fds[0], linux.SOL.SOCKET, linux.SO.PASSCRED, std.mem.asBytes(&on), @sizeOf(i32))) != .SUCCESS) return error.ConnectFailed;
        return .{ .channel = .{ .fd = fds[0], .writer = writer }, .peer_fd = fds[1] };
    }

    pub fn close(ch: *Channel) void {
        if (ch.fd >= 0) _ = linux.close(ch.fd);
        ch.fd = -1;
    }

    pub fn isOpen(ch: *const Channel) bool {
        return ch.fd >= 0;
    }

    /// The next record already there, null when none is; `Closed` once the
    /// extension's end is gone (extension disabled, Shell ended, channel
    /// full) or the socket failed.
    pub fn read(ch: *Channel) error{Closed}!?Record {
        if (ch.fd < 0) return error.Closed;
        while (true) {
            var iov = [1]std.posix.iovec{.{ .base = &ch.buf, .len = ch.buf.len }};
            var ctl: Control align(@alignOf(linux.cmsghdr)) = undefined;
            var msg: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &ctl, .controllen = @sizeOf(Control), .flags = 0 };
            const rc = linux.recvmsg(ch.fd, &msg, linux.MSG.CMSG_CLOEXEC | linux.MSG.DONTWAIT);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => return null,
                else => return error.Closed,
            }
            const from = credentials(&ctl, msg.controllen);
            if (rc == 0) return error.Closed;
            if (from != ch.writer) {
                ch.forged +|= 1;
                continue;
            }
            if (msg.flags & linux.MSG.TRUNC != 0) continue;
            return decode(ch.buf[0..rc]) orelse continue;
        }
    }

    /// Waits up to `ms` for a record; null at the deadline.
    pub fn next(ch: *Channel, ms: u32) error{Closed}!?Record {
        const deadline = sock.deadlineIn(ms);
        while (true) {
            if (try ch.read()) |r| return r;
            sock.waitReadable(ch.fd, deadline) catch |e| switch (e) {
                error.Timeout => return null,
                else => {},
            };
        }
    }
};

/// The pid of a record's `SCM_CREDENTIALS`, 0 without one; descriptors
/// that came with it are closed.
fn credentials(ctl: *const Control, len: usize) i32 {
    var pid: i32 = 0;
    var off: usize = 0;
    const bytes = std.mem.asBytes(ctl);
    while (off + @sizeOf(linux.cmsghdr) <= @min(len, bytes.len)) {
        const hdr: *const linux.cmsghdr = @ptrCast(@alignCast(bytes[off..].ptr));
        if (hdr.len < @sizeOf(linux.cmsghdr) or off + hdr.len > bytes.len) break;
        const data = bytes[off + @sizeOf(linux.cmsghdr) .. off + hdr.len];
        if (hdr.level == linux.SOL.SOCKET and hdr.type == linux.SCM.CREDENTIALS and data.len >= @sizeOf(Ucred)) {
            pid = std.mem.bytesToValue(Ucred, data[0..@sizeOf(Ucred)]).pid;
        } else if (hdr.level == linux.SOL.SOCKET and hdr.type == linux.SCM.RIGHTS) {
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) _ = linux.close(std.mem.readInt(i32, data[i..][0..4], .native));
        }
        off += std.mem.alignForward(usize, hdr.len, linux.cmsg_align);
    }
    return pid;
}

const testing = std.testing;

fn physicalBytes(seq: u64, x: i32) [record_size + 4]u8 {
    var b: [record_size + 4]u8 = @splat(0);
    b[0] = 1;
    b[1] = 0;
    std.mem.writeInt(u64, b[8..16], seq, .little);
    std.mem.writeInt(u64, b[16..24], 1234, .little);
    std.mem.writeInt(i32, b[24..28], x, .little);
    std.mem.writeInt(i32, b[28..32], -7, .little);
    @memcpy(b[record_size..], "kbd0");
    return b;
}

test "a record of the extension's layout decodes, any other does not" {
    const p = decode(&physicalBytes(5, 640)).?.physical;
    try testing.expectEqual(Kind.pointer, p.kind);
    try testing.expectEqual(@as(u64, 5), p.seq);
    try testing.expectEqual(@as(u64, 1234), p.time_ms);
    try testing.expectEqual(@as(i32, 640), p.x);
    try testing.expectEqual(@as(i32, -7), p.y);
    try testing.expectEqualStrings("kbd0", p.device);
    var rearm: [record_size]u8 = @splat(0);
    rearm[0] = 2;
    std.mem.writeInt(u64, rearm[8..16], 3, .little);
    try testing.expectEqual(@as(u64, 3), decode(&rearm).?.rearm);
    var focus = rearm;
    focus[0] = 3;
    focus[1] = 1;
    std.mem.writeInt(u64, focus[8..16], 0x2a, .little);
    std.mem.writeInt(u64, focus[16..24], 77, .little);
    std.mem.writeInt(i32, focus[24..28], 4242, .little);
    const f = decode(&focus).?.focus;
    try testing.expectEqual(@as(u64, 0x2a), f.window);
    try testing.expectEqual(@as(u32, 4242), f.pid);
    try testing.expectEqual(@as(u64, 77), f.time_ms);
    try testing.expect(f.gesture);
    var long_focus: [record_size + 1]u8 = @splat(0);
    long_focus[0] = 3;
    try testing.expect(decode(&long_focus) == null);
    rearm[0] = 9;
    try testing.expect(decode(&rearm) == null);
    try testing.expect(decode(rearm[0..31]) == null);
    var long: [record_size + max_name + 1]u8 = @splat(0);
    long[0] = 1;
    try testing.expect(decode(&long) == null);
}

test "only the writer's process is heard; a closed end is the channel's end" {
    // This process writes: as the Shell, its records pass.
    var own = try Channel.pairFor(linux.getpid());
    defer own.channel.close();
    const b = physicalBytes(1, 10);
    try testing.expectEqual(b.len, linux.write(own.peer_fd, &b, b.len));
    const got = (try own.channel.read()).?.physical;
    try testing.expectEqual(@as(u64, 1), got.seq);
    try testing.expectEqualStrings("kbd0", got.device);
    try testing.expect((try own.channel.read()) == null);
    _ = linux.close(own.peer_fd);
    try testing.expectError(error.Closed, own.channel.read());

    // A channel whose writer is another process drops this one's records.
    var other = try Channel.pairFor(linux.getpid() + 1);
    defer other.channel.close();
    defer _ = linux.close(other.peer_fd);
    try testing.expectEqual(b.len, linux.write(other.peer_fd, &b, b.len));
    try testing.expect((try other.channel.read()) == null);
    try testing.expectEqual(@as(u32, 1), other.channel.forged);
}
