//! The `kde-vm` bench's channel between the launcher and the agent in the
//! VM (US-129): vsock streams, never the network. A command goes as one
//! request; its output, its exit and the caller's input and signals go as
//! frames: a kind byte, a little-endian u32 length, the payload.
//!
//! Kinds: host to agent 'i' stdin bytes, 'c' stdin closed, 's' signal (one
//! byte); agent to host 'o' stdout, 'e' stderr, 'x' exit code (u32: the
//! code, or 128 + the signal that killed the command).

const std = @import("std");
const linux = std.os.linux;

/// The agent's port in the VM.
pub const agent_port: u32 = 5000;
/// The host's CID, as the VM reaches it.
pub const host_cid: u32 = 2;
pub const max_frame = 1 << 20;

pub fn listen(port: u32) !i32 {
    const rc = linux.socket(linux.AF.VSOCK, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    const sa: linux.sockaddr.vm = .{ .port = port, .cid = std.math.maxInt(u32), .flags = 0 };
    if (linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.vm))) != .SUCCESS) return error.BindFailed;
    if (linux.errno(linux.listen(fd, 8)) != .SUCCESS) return error.ListenFailed;
    return fd;
}

/// Accepts one connection; `peer` gets its CID.
pub fn accept(fd: i32, peer: *u32) ?i32 {
    var sa: linux.sockaddr.vm = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.vm);
    const rc = linux.accept4(fd, @ptrCast(&sa), &len, linux.SOCK.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return null;
    peer.* = sa.cid;
    return @intCast(rc);
}

pub fn connect(cid: u32, port: u32) !i32 {
    const rc = linux.socket(linux.AF.VSOCK, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    const sa: linux.sockaddr.vm = .{ .port = port, .cid = cid, .flags = 0 };
    if (linux.errno(linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.vm))) != .SUCCESS) return error.ConnectFailed;
    return fd;
}

pub fn writeAll(fd: i32, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = linux.write(fd, bytes[off..].ptr, bytes.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => off += n,
            .INTR, .AGAIN => {},
            else => return error.Disconnected,
        }
    }
}

pub fn readAll(fd: i32, out: []u8) !void {
    var off: usize = 0;
    while (off < out.len) {
        const n = linux.read(fd, out[off..].ptr, out.len - off);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.Disconnected;
                off += n;
            },
            .INTR, .AGAIN => {},
            else => return error.Disconnected,
        }
    }
}

pub fn sendFrame(fd: i32, kind: u8, payload: []const u8) !void {
    var head: [5]u8 = undefined;
    head[0] = kind;
    std.mem.writeInt(u32, head[1..5], @intCast(payload.len), .little);
    try writeAll(fd, &head);
    try writeAll(fd, payload);
}

pub const Frame = struct { kind: u8, payload: []u8 };

/// One whole frame into `buf`.
pub fn recvFrame(fd: i32, buf: []u8) !Frame {
    var head: [5]u8 = undefined;
    try readAll(fd, &head);
    const len = std.mem.readInt(u32, head[1..5], .little);
    if (len > buf.len) return error.FrameTooLarge;
    try readAll(fd, buf[0..len]);
    return .{ .kind = head[0], .payload = buf[0..len] };
}

/// The request of a command: its cwd, then its argv, then `K=V` pairs of
/// its environment, each NUL-terminated, the three lists separated by an
/// empty string.
pub fn encodeRequest(a: std.mem.Allocator, cwd: []const u8, argv: []const []const u8, env: []const [2][]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, cwd);
    try out.append(a, 0);
    for (argv) |x| {
        try out.appendSlice(a, x);
        try out.append(a, 0);
    }
    try out.append(a, 0);
    for (env) |kv| {
        try out.print(a, "{s}={s}", .{ kv[0], kv[1] });
        try out.append(a, 0);
    }
    return out.items;
}

pub const Request = struct { cwd: []const u8, argv: []const []const u8, env: []const []const u8 };

pub fn decodeRequest(a: std.mem.Allocator, bytes: []const u8) !Request {
    var it = std.mem.splitScalar(u8, bytes, 0);
    const cwd = it.next() orelse return error.BadRequest;
    var argv: std.ArrayList([]const u8) = .empty;
    while (it.next()) |x| {
        if (x.len == 0) break;
        try argv.append(a, x);
    }
    var env: std.ArrayList([]const u8) = .empty;
    while (it.next()) |x| if (x.len > 0) try env.append(a, x);
    if (argv.items.len == 0) return error.BadRequest;
    return .{ .cwd = cwd, .argv = argv.items, .env = env.items };
}

test "a request survives its encoding" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try encodeRequest(a, "/repo", &.{ "neo-compute", "selftest" }, &.{.{ "NC_SESSION", "kde-vm" }});
    const r = try decodeRequest(a, bytes);
    try std.testing.expectEqualStrings("/repo", r.cwd);
    try std.testing.expectEqual(@as(usize, 2), r.argv.len);
    try std.testing.expectEqualStrings("selftest", r.argv[1]);
    try std.testing.expectEqualStrings("NC_SESSION=kde-vm", r.env[0]);
}
