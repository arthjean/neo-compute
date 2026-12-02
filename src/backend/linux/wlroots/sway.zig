//! sway's IPC, spoken natively on `$SWAYSOCK` (US-111): the i3 framing
//! (`i3-ipc`, a little-endian length and type, then JSON), one connection
//! kept open by the desktop. `get_tree` completes what foreign-toplevel
//! gives (geometry, pid, application id, focus) and names each window's
//! `foreign_toplevel_identifier`, the identifier of its
//! `ext_foreign_toplevel_handle_v1`; `run_command` focuses, places and
//! closes by `con_id`.

const std = @import("std");
const linux = std.os.linux;
const sock = @import("../wire/sock.zig");
const Allocator = std.mem.Allocator;

pub const Type = enum(u32) {
    run_command = 0,
    get_outputs = 3,
    get_tree = 4,
    get_version = 7,
};

const magic = "i3-ipc";
const header_len = 14;
const max_reply = 16 << 20;

pub const Error = error{ Disconnected, Timeout, Malformed, OutOfMemory };

pub const Ipc = struct {
    fd: i32 = -1,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,

    pub fn open(path: []const u8) Ipc {
        var ipc: Ipc = .{};
        const n = @min(path.len, ipc.path_buf.len);
        @memcpy(ipc.path_buf[0..n], path[0..n]);
        ipc.path_len = n;
        return ipc;
    }

    pub fn close(ipc: *Ipc) void {
        if (ipc.fd >= 0) _ = linux.close(ipc.fd);
        ipc.fd = -1;
    }

    fn connect(ipc: *Ipc) Error!void {
        if (ipc.fd >= 0) return;
        ipc.fd = sock.connectUnix(ipc.path_buf[0..ipc.path_len], false) catch return error.Disconnected;
    }

    /// One request and its reply's JSON, `ms` at most; a broken connection
    /// is opened again once.
    pub fn call(ipc: *Ipc, a: Allocator, t: Type, payload: []const u8, ms: u32) Error![]const u8 {
        return ipc.callOnce(a, t, payload, ms) catch |e| switch (e) {
            error.Disconnected => {
                ipc.close();
                return ipc.callOnce(a, t, payload, ms);
            },
            else => {
                // A late reply would answer the next request.
                ipc.close();
                return e;
            },
        };
    }

    fn callOnce(ipc: *Ipc, a: Allocator, t: Type, payload: []const u8, ms: u32) Error![]const u8 {
        try ipc.connect();
        var head: [header_len]u8 = undefined;
        @memcpy(head[0..6], magic);
        std.mem.writeInt(u32, head[6..10], @intCast(payload.len), .little);
        std.mem.writeInt(u32, head[10..14], @backingInt(t), .little);
        sock.sendAll(ipc.fd, &head, &.{}) catch return error.Disconnected;
        if (payload.len > 0) sock.sendAll(ipc.fd, payload, &.{}) catch return error.Disconnected;
        var got: std.ArrayList(u8) = .empty;
        var fds: std.ArrayList(i32) = .empty;
        defer {
            sock.closeAll(fds.items);
            fds.deinit(a);
        }
        const deadline = sock.deadlineIn(ms);
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            if (got.items.len >= header_len) {
                if (!std.mem.eql(u8, got.items[0..6], magic)) return error.Malformed;
                const len = std.mem.readInt(u32, got.items[6..10], .little);
                if (len > max_reply) return error.Malformed;
                if (got.items.len >= header_len + len) {
                    // An event (bit 31) is never subscribed: a reply of
                    // another type is a broken stream.
                    if (std.mem.readInt(u32, got.items[10..14], .little) != @backingInt(t)) return error.Malformed;
                    return got.items[header_len..][0..len];
                }
            }
            const n = sock.recvSome(ipc.fd, &buf, &fds, a, deadline) catch |e| return switch (e) {
                error.Timeout => error.Timeout,
                error.OutOfMemory => error.OutOfMemory,
                else => error.Disconnected,
            };
            if (n == 0) return error.Disconnected;
            try got.appendSlice(a, buf[0..n]);
        }
    }

    /// `run_command`: whether every command of `cmd` succeeded.
    pub fn command(ipc: *Ipc, a: Allocator, cmd: []const u8, ms: u32) Error!bool {
        const body = try ipc.call(a, .run_command, cmd, ms);
        const R = struct { success: bool = false };
        const list = std.json.parseFromSliceLeaky([]const R, a, body, .{ .ignore_unknown_fields = true }) catch return error.Malformed;
        for (list) |r| if (!r.success) return false;
        return list.len > 0;
    }
};

pub const Rect = struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };

/// A window of `get_tree`: a container with a view.
pub const View = struct {
    con_id: i64,
    identifier: []const u8,
    app_id: []const u8,
    pid: u32,
    focused: bool,
    visible: bool,
    floating: bool,
    fullscreen: bool,
    /// The view's content in layout coordinates (logical): the container's
    /// `rect` moved by its `window_rect`.
    content: Rect,
    workspace: []const u8,
};

const Node = struct {
    id: i64 = 0,
    type: []const u8 = "",
    name: ?[]const u8 = null,
    app_id: ?[]const u8 = null,
    pid: ?i64 = null,
    focused: bool = false,
    visible: ?bool = null,
    fullscreen_mode: i64 = 0,
    rect: Rect = .{},
    window_rect: Rect = .{},
    foreign_toplevel_identifier: ?[]const u8 = null,
    window_properties: ?struct { class: ?[]const u8 = null } = null,
    nodes: []const Node = &.{},
    floating_nodes: []const Node = &.{},
};

/// The views of `get_tree`, in tree order.
pub fn views(a: Allocator, json: []const u8) Error![]const View {
    const root = std.json.parseFromSliceLeaky(Node, a, json, .{ .ignore_unknown_fields = true }) catch return error.Malformed;
    var out: std.ArrayList(View) = .empty;
    try walk(a, &root, "", false, &out);
    return out.items;
}

fn walk(a: Allocator, n: *const Node, workspace: []const u8, floating: bool, out: *std.ArrayList(View)) Error!void {
    const ws = if (std.mem.eql(u8, n.type, "workspace")) n.name orelse "" else workspace;
    // The scratchpad's workspace holds hidden windows: they are listed,
    // not shown (`visible` false).
    const is_view = (std.mem.eql(u8, n.type, "con") or std.mem.eql(u8, n.type, "floating_con")) and n.nodes.len == 0 and n.pid != null;
    if (is_view) try out.append(a, .{
        .con_id = n.id,
        .identifier = n.foreign_toplevel_identifier orelse "",
        .app_id = n.app_id orelse if (n.window_properties) |p| p.class orelse "" else "",
        .pid = if (n.pid) |p| (if (p > 0 and p <= std.math.maxInt(u32)) @intCast(p) else 0) else 0,
        .focused = n.focused,
        .visible = n.visible orelse false,
        .floating = floating or std.mem.eql(u8, n.type, "floating_con"),
        .fullscreen = n.fullscreen_mode != 0,
        .content = .{ .x = n.rect.x + n.window_rect.x, .y = n.rect.y + n.window_rect.y, .width = n.window_rect.width, .height = n.window_rect.height },
        .workspace = ws,
    });
    for (n.nodes) |*c| try walk(a, c, ws, floating, out);
    for (n.floating_nodes) |*c| try walk(a, c, ws, true, out);
}

pub const Output = struct {
    name: []const u8 = "",
    active: bool = false,
    focused: bool = false,
    primary: bool = false,
    scale: f64 = 1,
    rect: Rect = .{},
    current_mode: ?struct { width: i32 = 0, height: i32 = 0 } = null,
};

pub fn outputs(a: Allocator, json: []const u8) Error![]const Output {
    return std.json.parseFromSliceLeaky([]const Output, a, json, .{ .ignore_unknown_fields = true }) catch error.Malformed;
}

/// A JSON string literal's content for a criteria value: sway reads
/// `[con_id=N]` from a number alone, so only ids go into commands.
pub fn conCommand(a: Allocator, con_id: i64, comptime f: []const u8, args: anytype) Error![]const u8 {
    const body = std.fmt.allocPrint(a, f, args) catch return error.OutOfMemory;
    return std.fmt.allocPrint(a, "[con_id={d}] {s}", .{ con_id, body }) catch error.OutOfMemory;
}

test "get_tree: the views, their content rectangle and their foreign-toplevel identifier" {
    const json =
        \\{"id":1,"type":"root","nodes":[{"id":3,"type":"output","name":"HEADLESS-1","nodes":[
        \\ {"id":4,"type":"workspace","name":"1","nodes":[
        \\  {"id":5,"type":"con","name":"Fixture","app_id":"org.neocompute.Fixture","pid":1234,"focused":true,"visible":true,
        \\   "rect":{"x":0,"y":27,"width":1280,"height":693},"window_rect":{"x":2,"y":0,"width":1276,"height":691},
        \\   "foreign_toplevel_identifier":"0555","nodes":[],"floating_nodes":[]}],
        \\  "floating_nodes":[{"id":7,"type":"floating_con","name":"Leurre","app_id":"decoy","pid":99,"focused":false,"visible":true,
        \\   "rect":{"x":100,"y":100,"width":300,"height":200},"window_rect":{"x":0,"y":0,"width":300,"height":200},
        \\   "foreign_toplevel_identifier":"0777","nodes":[],"floating_nodes":[]}]}]}]}
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const v = try views(arena.allocator(), json);
    try std.testing.expectEqual(@as(usize, 2), v.len);
    try std.testing.expectEqualStrings("0555", v[0].identifier);
    try std.testing.expectEqual(Rect{ .x = 2, .y = 27, .width = 1276, .height = 691 }, v[0].content);
    try std.testing.expect(v[0].focused and !v[0].floating);
    try std.testing.expect(v[1].floating);
    try std.testing.expectEqualStrings("1", v[1].workspace);
    try std.testing.expectEqual(@as(u32, 99), v[1].pid);
}
