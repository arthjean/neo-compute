//! The wlroots desktop (US-111, decision 0014 D1): sway and labwc through
//! their protocols, one Wayland connection the dispatcher's thread owns.
//!
//! - The window list comes from `ext_foreign_toplevel_list_v1`: each handle
//!   gives a stable identifier, a title and an application id. Under sway
//!   the IPC's `get_tree`, spoken natively on `$SWAYSOCK`, completes it by
//!   that identifier (`foreign_toplevel_identifier`): content geometry,
//!   pid, focus, workspace. Elsewhere `zwlr_foreign_toplevel_manager_v1`
//!   gives the state (activated, minimized, maximized), and no geometry nor
//!   pid is known: a window's frame is empty there.
//! - No protocol gives the stacking order (D1): a window has no rank, and
//!   the core never computes `{occluded}` under wlroots.
//! - Under sway, focus, placement and closing go through the IPC by
//!   `con_id`; elsewhere activation, minimization and closing go through
//!   `zwlr_foreign_toplevel_handle_v1`, and placement is refused: wlroots
//!   gives clients no request for it.
//! - The displays come from sway's `get_outputs`, else from `wl_output`
//!   (position, mode, integer scale).
//!
//! The same connection captures (`capture.zig`): a toplevel's capture
//! source is made from its `ext_foreign_toplevel_handle_v1`.

const std = @import("std");
const core = @import("core");
const display = core.display;
const wl = @import("../wire/wayland.zig");
const sock = @import("../wire/sock.zig");
const shell = @import("../gnome/shell.zig");
const displays_mod = @import("../gnome/displays.zig");
const sway = @import("sway.zig");
const Allocator = std.mem.Allocator;
const Rect = display.Rect;

const ifc = wl.ifaces;
const ext_list = ifc.ext_foreign_toplevel_list_v1;
const ext_handle = ifc.ext_foreign_toplevel_handle_v1;
const wlr_manager = ifc.zwlr_foreign_toplevel_manager_v1;
const wlr_handle = ifc.zwlr_foreign_toplevel_handle_v1;

/// How long one read of the compositor may take.
const call_ms = 500;

pub const Compositor = enum {
    sway,
    labwc,
    other,

    pub fn name(c: Compositor) []const u8 {
        return switch (c) {
            .sway => "sway",
            .labwc => "labwc",
            .other => "wlroots",
        };
    }
};

/// US-111: labwc's refusal of a position or a size.
pub const no_placement_labwc = "labwc n'offre pas de déplacement ni de redimensionnement aux clients : seules l'activation, la minimisation et la fermeture sont possibles.";

/// One window of the compositor, from either protocol or both.
const Top = struct {
    /// The window id the backend hands out: the hash of the ext identifier,
    /// never 0.
    id: u64 = 0,
    ext: u32 = 0,
    wlr: u32 = 0,
    identifier: std.ArrayList(u8) = .empty,
    title: std.ArrayList(u8) = .empty,
    app_id: std.ArrayList(u8) = .empty,
    /// wlr's last title and app id, to pair a wlr handle with its ext one.
    wlr_title: std.ArrayList(u8) = .empty,
    wlr_app: std.ArrayList(u8) = .empty,
    activated: bool = false,
    minimized: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
    ext_done: bool = false,
    wlr_done: bool = false,
    closed: bool = false,
    /// Creation order, for the pairing.
    serial: u64 = 0,

    fn deinit(t: *Top, gpa: Allocator) void {
        t.identifier.deinit(gpa);
        t.title.deinit(gpa);
        t.app_id.deinit(gpa);
        t.wlr_title.deinit(gpa);
        t.wlr_app.deinit(gpa);
    }
};

const Output = struct {
    object: u32,
    global: u32,
    name: [32]u8 = @splat(0),
    name_len: usize = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    scale: i32 = 1,
    transform: i32 = 0,
};

pub const Set = union(enum) { ok: shell.Box, closed, failed };

pub const Desktop = struct {
    gpa: Allocator,
    io: std.Io,
    compositor: Compositor = .other,
    conn: ?wl.Connection = null,
    seat: u32 = 0,
    shm: u32 = 0,
    list: u32 = 0,
    manager: u32 = 0,
    tops: std.ArrayList(Top) = .empty,
    outputs: std.ArrayList(Output) = .empty,
    serial: u64 = 0,
    ipc: ?sway.Ipc = null,
    layout: displays_mod.Layout = .{},
    layout_valid: bool = false,
    layout_ns: u64 = 0,
    display_buf: [displays_mod.max_monitors]display.Display = undefined,
    /// The `con_id` of each window sway listed at the last read.
    con_ids: std.AutoHashMapUnmanaged(u64, i64) = .empty,
    failed: bool = false,
    /// Why the connection failed, for the refusal.
    why: []const u8 = wl.disconnected_text,

    /// Connects and reads the windows and outputs announced so far.
    pub fn open(d: *Desktop, gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map) void {
        d.* = .{ .gpa = gpa, .io = io };
        if (env.get("SWAYSOCK")) |p| {
            d.compositor = .sway;
            d.ipc = .open(p);
        } else if (std.mem.indexOf(u8, env.get("XDG_CURRENT_DESKTOP") orelse "", "labwc") != null) d.compositor = .labwc;
        d.conn = wl.Connection.connect(gpa, env) catch return;
        d.bindAll() catch {
            d.closeConn();
            return;
        };
    }

    pub fn deinit(d: *Desktop) void {
        d.closeConn();
        for (d.tops.items) |*t| t.deinit(d.gpa);
        d.tops.deinit(d.gpa);
        d.outputs.deinit(d.gpa);
        d.con_ids.deinit(d.gpa);
        if (d.ipc) |*i| i.close();
    }

    fn closeConn(d: *Desktop) void {
        if (d.conn) |*c| c.deinit();
        d.conn = null;
    }

    pub fn connected(d: *const Desktop) bool {
        return d.conn != null;
    }

    pub fn takeFailure(d: *Desktop) bool {
        const f = d.failed;
        d.failed = false;
        return f;
    }

    /// Whether frames are known: sway's tree gives them, foreign-toplevel
    /// does not.
    pub fn geometry(d: *const Desktop) bool {
        return d.compositor == .sway;
    }

    fn bindAll(d: *Desktop) wl.Error!void {
        const c = &d.conn.?;
        try c.readRegistry(sock.deadlineIn(call_ms));
        if (c.global("wl_seat")) |g| d.seat = try c.bind(g, ifc.wl_seat);
        if (c.global("wl_shm")) |g| d.shm = try c.bind(g, ifc.wl_shm);
        if (c.global("ext_foreign_toplevel_list_v1")) |g| d.list = try c.bind(g, ext_list);
        if (c.global("zwlr_foreign_toplevel_manager_v1")) |g| d.manager = try c.bind(g, wlr_manager);
        try d.bindOutputs();
        try c.roundtrip(sock.deadlineIn(call_ms), Sink{ .d = d });
    }

    /// Binds every wl_output not bound yet (a display plugged since).
    fn bindOutputs(d: *Desktop) wl.Error!void {
        const c = &d.conn.?;
        for (c.globals.items) |g| {
            if (!std.mem.eql(u8, g.interface, "wl_output")) continue;
            for (d.outputs.items) |o| {
                if (o.global == g.name) break;
            } else {
                const id = try c.bind(g, ifc.wl_output);
                try d.outputs.append(d.gpa, .{ .object = id, .global = g.name });
            }
        }
        // An output whose global went.
        var i: usize = d.outputs.items.len;
        while (i > 0) {
            i -= 1;
            const o = d.outputs.items[i];
            for (c.globals.items) |g| {
                if (g.name == o.global) break;
            } else {
                c.request(o.object, ifc.wl_output.request.release, &.{}) catch {};
                _ = d.outputs.orderedRemove(i);
            }
        }
    }

    const Sink = struct {
        d: *Desktop,
        pub fn event(s: Sink, _: *wl.Connection, e: wl.Event) void {
            s.d.onEvent(e);
        }
    };

    /// What the compositor said since the last read, then a round trip: the
    /// list is the compositor's of now.
    fn refresh(d: *Desktop) bool {
        const c = if (d.conn) |*v| v else return false;
        c.roundtrip(sock.deadlineIn(call_ms), Sink{ .d = d }) catch |e| {
            d.why = c.describe(e);
            d.closeConn();
            d.failed = true;
            return false;
        };
        d.bindOutputs() catch {};
        d.sweep();
        return true;
    }

    fn topOf(d: *Desktop, object: u32, comptime which: enum { ext, wlr }) ?*Top {
        for (d.tops.items) |*t| if (@field(t, @tagName(which)) == object) return t;
        return null;
    }

    fn setText(d: *Desktop, list: *std.ArrayList(u8), s: ?[]const u8) void {
        list.clearRetainingCapacity();
        list.appendSlice(d.gpa, s orelse "") catch {};
    }

    fn onEvent(d: *Desktop, e: wl.Event) void {
        const c = &d.conn.?;
        if (e.is(ext_list, ext_list.event.toplevel)) {
            d.serial += 1;
            d.tops.append(d.gpa, .{ .ext = e.args[0].new_id, .serial = d.serial }) catch {};
        } else if (e.interface == &ext_handle.interface) {
            const t = d.topOf(e.object, .ext) orelse return;
            switch (e.opcode) {
                ext_handle.event.identifier => {
                    d.setText(&t.identifier, e.args[0].string);
                    t.id = std.hash.Wyhash.hash(0x776c72, t.identifier.items) | 1;
                },
                ext_handle.event.title => d.setText(&t.title, e.args[0].string),
                ext_handle.event.app_id => d.setText(&t.app_id, e.args[0].string),
                ext_handle.event.done => {
                    t.ext_done = true;
                    d.pair();
                },
                ext_handle.event.closed => {
                    c.request(e.object, ext_handle.request.destroy, &.{}) catch {};
                    t.ext = 0;
                    if (t.wlr == 0) t.closed = true;
                },
                else => {},
            }
        } else if (e.is(wlr_manager, wlr_manager.event.toplevel)) {
            d.serial += 1;
            d.tops.append(d.gpa, .{ .wlr = e.args[0].new_id, .serial = d.serial }) catch {};
        } else if (e.interface == &wlr_handle.interface) {
            const t = d.topOf(e.object, .wlr) orelse return;
            switch (e.opcode) {
                wlr_handle.event.title => d.setText(&t.wlr_title, e.args[0].string),
                wlr_handle.event.app_id => d.setText(&t.wlr_app, e.args[0].string),
                wlr_handle.event.state => {
                    t.activated = false;
                    t.minimized = false;
                    t.maximized = false;
                    t.fullscreen = false;
                    const raw = e.args[0].array;
                    var i: usize = 0;
                    while (i + 4 <= raw.len) : (i += 4) switch (std.mem.readInt(u32, raw[i..][0..4], .little)) {
                        wlr_handle.enums.state.maximized => t.maximized = true,
                        wlr_handle.enums.state.minimized => t.minimized = true,
                        wlr_handle.enums.state.activated => t.activated = true,
                        wlr_handle.enums.state.fullscreen => t.fullscreen = true,
                        else => {},
                    };
                },
                wlr_handle.event.done => {
                    t.wlr_done = true;
                    d.pair();
                },
                wlr_handle.event.closed => {
                    c.request(e.object, wlr_handle.request.destroy, &.{}) catch {};
                    t.wlr = 0;
                    if (t.ext == 0) t.closed = true;
                },
                else => {},
            }
        } else if (e.interface == &ifc.wl_output.interface) {
            for (d.outputs.items) |*o| if (o.object == e.object) {
                switch (e.opcode) {
                    ifc.wl_output.event.geometry => {
                        o.x = e.args[0].int;
                        o.y = e.args[1].int;
                        o.transform = e.args[7].int;
                    },
                    ifc.wl_output.event.mode => if (e.args[0].uint & 1 != 0) {
                        o.w = e.args[1].int;
                        o.h = e.args[2].int;
                    },
                    ifc.wl_output.event.scale => o.scale = @max(1, e.args[0].int),
                    ifc.wl_output.event.name => {
                        const s = e.args[0].string orelse "";
                        o.name_len = @min(s.len, o.name.len);
                        @memcpy(o.name[0..o.name_len], s[0..o.name_len]);
                    },
                    ifc.wl_output.event.done => d.layout_valid = false,
                    else => {},
                }
                break;
            };
        }
    }

    /// A wlr handle and an ext handle of the same window: the same title
    /// and application id, the earliest of each first (both protocols
    /// announce a window as it maps).
    fn pair(d: *Desktop) void {
        for (d.tops.items) |*w| {
            if (w.wlr == 0 or w.ext != 0 or !w.wlr_done or w.closed) continue;
            var best: ?*Top = null;
            for (d.tops.items) |*x| {
                if (x.ext == 0 or x.wlr != 0 or !x.ext_done or x.closed) continue;
                if (!std.mem.eql(u8, x.title.items, w.wlr_title.items) or !std.mem.eql(u8, x.app_id.items, w.wlr_app.items)) continue;
                if (best == null or x.serial < best.?.serial) best = x;
            }
            const x = best orelse continue;
            x.wlr = w.wlr;
            x.activated = w.activated;
            x.minimized = w.minimized;
            x.maximized = w.maximized;
            x.fullscreen = w.fullscreen;
            x.wlr_done = true;
            std.mem.swap(std.ArrayList(u8), &x.wlr_title, &w.wlr_title);
            std.mem.swap(std.ArrayList(u8), &x.wlr_app, &w.wlr_app);
            w.wlr = 0;
            w.closed = true;
        }
    }

    /// Forgets the windows closed in both protocols.
    fn sweep(d: *Desktop) void {
        var i: usize = d.tops.items.len;
        while (i > 0) {
            i -= 1;
            const t = &d.tops.items[i];
            if (!t.closed) continue;
            t.deinit(d.gpa);
            _ = d.tops.orderedRemove(i);
        }
    }

    // ------------------------------------------------------------ windows

    /// The windows, in the order the compositor announced them (no
    /// stacking order exists, D1).
    pub fn windows(d: *Desktop, a: Allocator) ?[]const shell.Window {
        if (!d.refresh()) return null;
        const views: []const sway.View = if (d.ipc) |*ipc| blk: {
            const json = ipc.call(a, .get_tree, "", call_ms) catch {
                d.failed = true;
                d.why = "L'IPC de sway ne répond pas : réessaie dans un instant.";
                return null;
            };
            break :blk sway.views(a, json) catch {
                d.failed = true;
                return null;
            };
        } else &.{};
        d.con_ids.clearRetainingCapacity();
        var out: std.ArrayList(shell.Window) = .empty;
        for (d.tops.items) |*t| {
            if (t.closed or t.ext == 0 and t.wlr == 0) continue;
            // Without the list a window has no identifier: its wlr handle
            // names it.
            const id = if (t.id != 0) t.id else (@as(u64, t.wlr) << 32) | 0x8000_0001;
            const title = if (t.ext != 0) t.title.items else t.wlr_title.items;
            const app = if (t.ext != 0) t.app_id.items else t.wlr_app.items;
            var w: shell.Window = .{
                .id = id,
                .title = a.dupe(u8, title) catch return null,
                .wm_class = "",
                .app_id = a.dupe(u8, app) catch return null,
                .pid = 0,
                .frame = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
                .buffer = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
                .monitor = -1,
                .stack = 0,
                .minimized = t.minimized,
                .focused = t.activated,
                .workspace = 0,
                .on_active_workspace = !t.minimized,
                .maximized = t.maximized or t.fullscreen,
                .transient_for = 0,
                .a11y_name = "",
                .a11y_path = "",
                .kind = shell.WindowType.normal,
                .skip_taskbar = false,
                .suspend_state = 0,
            };
            if (d.compositor == .sway) {
                for (views) |v| if (t.identifier.items.len > 0 and std.mem.eql(u8, v.identifier, t.identifier.items)) {
                    const box: shell.Box = .{ .x = v.content.x, .y = v.content.y, .w = v.content.width, .h = v.content.height };
                    w.frame = box;
                    w.buffer = box;
                    w.pid = v.pid;
                    w.focused = v.focused;
                    // The scratchpad is sway's minimized windows.
                    w.minimized = std.mem.eql(u8, v.workspace, "__i3_scratch");
                    w.on_active_workspace = v.visible;
                    w.workspace = if (v.visible) 0 else 1;
                    w.maximized = v.fullscreen;
                    if (w.app_id.len == 0) w.app_id = a.dupe(u8, v.app_id) catch "";
                    d.con_ids.put(d.gpa, id, v.con_id) catch {};
                    break;
                };
            }
            out.append(a, w) catch return null;
        }
        return out.items;
    }

    /// The ext handle of window `id`, for its capture source.
    pub fn extHandleOf(d: *Desktop, id: u64) ?u32 {
        for (d.tops.items) |t| if (!t.closed and t.id == id and t.ext != 0) return t.ext;
        return null;
    }

    fn wlrHandleOf(d: *Desktop, id: u64) ?u32 {
        for (d.tops.items) |t| {
            if (t.closed or t.wlr == 0) continue;
            const tid = if (t.id != 0) t.id else (@as(u64, t.wlr) << 32) | 0x8000_0001;
            if (tid == id) return t.wlr;
        }
        return null;
    }

    fn findView(d: *Desktop, a: Allocator, id: u64) ?shell.Window {
        const list = d.windows(a) orelse return null;
        for (list) |w| if (w.id == id) return w;
        return null;
    }

    fn command(d: *Desktop, a: Allocator, id: u64, comptime f: []const u8, args: anytype) ?bool {
        const ipc = if (d.ipc) |*i| i else return null;
        const con = d.con_ids.get(id) orelse return false;
        const cmd = sway.conCommand(a, con, f, args) catch return null;
        return ipc.command(a, cmd, call_ms) catch {
            d.failed = true;
            return null;
        };
    }

    /// Focuses the window: sway's `focus`, else wlr's `activate` on the
    /// seat. Whether it is the focused window on return.
    pub fn activate(d: *Desktop, id: u64) ?bool {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        _ = d.findView(a, id) orelse return false;
        if (d.compositor == .sway) {
            const ok = d.command(a, id, "focus", .{}) orelse return null;
            if (!ok) return false;
        } else {
            const h = d.wlrHandleOf(id) orelse return false;
            const c = &d.conn.?;
            c.request(h, wlr_handle.request.activate, &.{.{ .object = d.seat }}) catch {
                d.failed = true;
                return null;
            };
        }
        // The state follows the request in the compositor's next frame.
        const until = sock.nowNs() + 300 * std.time.ns_per_ms;
        while (true) {
            const w = d.findView(a, id) orelse return false;
            if (w.focused) return true;
            if (sock.nowNs() > until) return false;
            d.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }

    pub fn close(d: *Desktop, id: u64) ?bool {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        _ = d.findView(a, id) orelse return false;
        if (d.compositor == .sway) return d.command(a, id, "kill", .{});
        const h = d.wlrHandleOf(id) orelse return false;
        d.conn.?.request(h, wlr_handle.request.close, &.{}) catch {
            d.failed = true;
            return null;
        };
        return true;
    }

    /// Places the window's content at `frame` (logical): under sway it
    /// floats, its container moved so that the content lands there, then
    /// sized, read back and corrected once.
    pub fn place(d: *Desktop, id: u64, frame: shell.Box) Set {
        if (d.compositor != .sway) return .failed;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var w = d.findView(a, id) orelse return .closed;
        if (w.minimized) _ = d.command(a, id, "scratchpad show", .{}) orelse return .failed;
        _ = d.command(a, id, "fullscreen disable, floating enable, resize set width {d} px height {d} px", .{ frame.w, frame.h }) orelse return .failed;
        for (0..2) |_| {
            w = d.findView(a, id) orelse return .closed;
            const dx = frame.x - w.frame.x;
            const dy = frame.y - w.frame.y;
            const dw = frame.w - w.frame.w;
            const dh = frame.h - w.frame.h;
            if (dx == 0 and dy == 0 and dw == 0 and dh == 0) break;
            // `move position` places the container: its decoration stays
            // where it was around the content.
            const tree = d.ipc.?.call(a, .get_tree, "", call_ms) catch return .failed;
            const pos = containerOrigin(a, tree, d.con_ids.get(id) orelse return .closed) orelse return .failed;
            _ = d.command(a, id, "move position {d} px {d} px, resize set width {d} px height {d} px", .{ pos[0] + dx, pos[1] + dy, w.frame.w + dw, w.frame.h + dh }) orelse return .failed;
        }
        w = d.findView(a, id) orelse return .closed;
        return .{ .ok = w.frame };
    }

    /// minimized, maximized or normal. Under sway the scratchpad stands
    /// for minimized and fullscreen for maximized; elsewhere wlr's
    /// requests.
    pub fn setState(d: *Desktop, id: u64, state: []const u8) Set {
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const w = d.findView(a, id) orelse return .closed;
        const want = std.meta.stringToEnum(enum { minimized, maximized, normal }, state) orelse return .failed;
        if (d.compositor == .sway) {
            const ok = switch (want) {
                .minimized => d.command(a, id, "move scratchpad", .{}),
                .maximized => if (w.minimized) d.command(a, id, "scratchpad show, floating disable, fullscreen enable", .{}) else d.command(a, id, "fullscreen enable", .{}),
                .normal => if (w.minimized) d.command(a, id, "scratchpad show, floating disable", .{}) else d.command(a, id, "fullscreen disable", .{}),
            } orelse return .failed;
            if (!ok) return .failed;
        } else {
            const h = d.wlrHandleOf(id) orelse return .closed;
            const c = &d.conn.?;
            const ops: []const u16 = switch (want) {
                .minimized => &.{wlr_handle.request.set_minimized},
                .maximized => &.{ wlr_handle.request.unset_minimized, wlr_handle.request.set_maximized },
                .normal => &.{ wlr_handle.request.unset_minimized, wlr_handle.request.unset_maximized },
            };
            for (ops) |op| c.request(h, op, &.{}) catch {
                d.failed = true;
                return .failed;
            };
        }
        // Read back once the compositor applied it.
        const until = sock.nowNs() + 300 * std.time.ns_per_ms;
        while (true) {
            const now = d.findView(a, id) orelse return .closed;
            const done = switch (want) {
                .minimized => now.minimized,
                .maximized => now.maximized and !now.minimized,
                .normal => !now.maximized and !now.minimized,
            };
            if (done or sock.nowNs() > until) return .{ .ok = now.frame };
            d.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }

    // ------------------------------------------------------------ pointer

    /// No wlroots protocol gives the pointer's position (audit 4.3).
    pub fn pointerLogical(d: *Desktop) ?[2]f32 {
        _ = d;
        return null;
    }

    pub fn pointerPhysical(d: *Desktop) ?[2]i32 {
        _ = d;
        return null;
    }

    // ------------------------------------------------------------ displays

    pub fn currentLayout(d: *Desktop) ?*const displays_mod.Layout {
        const now = sock.nowNs();
        if (d.layout_valid and now - d.layout_ns < std.time.ns_per_s) return &d.layout;
        if (d.ipc) |*ipc| {
            var arena: std.heap.ArenaAllocator = .init(d.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            if (ipc.call(a, .get_outputs, "", call_ms)) |json| {
                if (sway.outputs(a, json)) |list| {
                    d.layout = layoutOfSway(list);
                    d.layout_valid = d.layout.len > 0;
                    d.layout_ns = now;
                    if (d.layout_valid) return &d.layout;
                } else |_| {}
            } else |_| {}
        }
        if (!d.refresh()) return if (d.layout.len > 0) &d.layout else null;
        d.layout = layoutOfOutputs(d.outputs.items);
        d.layout_valid = d.layout.len > 0;
        d.layout_ns = now;
        return if (d.layout_valid) &d.layout else null;
    }

    pub fn displays(d: *Desktop) ?[]const display.Display {
        const l = d.currentLayout() orelse return null;
        for (l.slice(), 0..) |*m, i| d.display_buf[i] = .{ .rect = m.physical, .name = m.name() };
        return d.display_buf[0..l.len];
    }

    /// No protocol gives a work area: the whole display.
    pub fn displayInfo(d: *Desktop, index: usize) display.DisplayInfo {
        const l = d.currentLayout() orelse return .{ .primary = index == 0, .dpi = 96, .work = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        if (index >= l.len) return .{ .primary = false, .dpi = 96, .work = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        const m = &l.monitors[index];
        return .{ .primary = m.primary, .dpi = @intFromFloat(@round(96 * m.scale)), .work = m.physical };
    }

    /// The wl_output of display `index`, for its capture source.
    pub fn outputObject(d: *Desktop, index: usize) ?u32 {
        const l = d.currentLayout() orelse return null;
        if (index >= l.len) return null;
        const name = l.monitors[index].name();
        for (d.outputs.items) |o| if (std.mem.eql(u8, o.name[0..o.name_len], name)) return o.object;
        // Before wl_output v4 no name: the one output.
        if (d.outputs.items.len == 1 and l.len == 1) return d.outputs.items[0].object;
        return null;
    }

    pub fn physical(d: *Desktop, b: shell.Box) Rect {
        const r: Rect = .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
        const l = d.currentLayout() orelse return r;
        return l.rectToPhysical(r);
    }

    pub fn logical(d: *Desktop, r: Rect) shell.Box {
        const l = d.currentLayout() orelse return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        const g = l.rectToLogical(r);
        return .{ .x = g.x, .y = g.y, .w = g.w, .h = g.h };
    }

    pub fn toLogical(d: *Desktop, p: [2]i32) ?[2]f32 {
        const l = d.currentLayout() orelse return null;
        const v = l.toLogical(p[0], p[1]);
        return .{ @floatCast(v[0]), @floatCast(v[1]) };
    }

    /// The logical extent of the whole layout, for an absolute pointer.
    pub fn extent(d: *Desktop) ?[2]f32 {
        const l = d.currentLayout() orelse return null;
        var w: i32 = 0;
        var h: i32 = 0;
        for (l.slice()) |m| {
            w = @max(w, m.logical.x + m.logical.w);
            h = @max(h, m.logical.y + m.logical.h);
        }
        if (w <= 0 or h <= 0) return null;
        return .{ @floatFromInt(w), @floatFromInt(h) };
    }

    /// The connection, for the capture of `capture.zig`.
    pub fn connection(d: *Desktop) ?*wl.Connection {
        return if (d.conn) |*c| c else null;
    }

    /// Dispatches what came on the connection, for the capture's waits:
    /// window events keep the list current meanwhile.
    pub fn handle(d: *Desktop, e: wl.Event) void {
        d.onEvent(e);
    }
};

/// The container origin of `con_id` in a `get_tree`.
fn containerOrigin(a: Allocator, json: []const u8, con_id: i64) ?[2]i32 {
    const N = struct {
        id: i64 = 0,
        rect: sway.Rect = .{},
        deco_rect: sway.Rect = .{},
        nodes: []const @This() = &.{},
        floating_nodes: []const @This() = &.{},
    };
    const root = std.json.parseFromSliceLeaky(N, a, json, .{ .ignore_unknown_fields = true }) catch return null;
    const S = struct {
        fn find(n: *const N, id: i64) ?*const N {
            if (n.id == id) return n;
            for (n.nodes) |*c| if (find(c, id)) |f| return f;
            for (n.floating_nodes) |*c| if (find(c, id)) |f| return f;
            return null;
        }
    };
    const n = S.find(&root, con_id) orelse return null;
    // A floating container's title bar lies above its rect.
    return .{ n.rect.x, n.rect.y - n.deco_rect.height };
}

/// sway's outputs: logical rects, physical modes, the focused one first
/// as primary when none is.
fn layoutOfSway(list: []const sway.Output) displays_mod.Layout {
    var l: displays_mod.Layout = .{};
    var max_scale: f64 = 1;
    for (list) |o| if (o.active) {
        max_scale = @max(max_scale, o.scale);
    };
    for (list) |o| {
        if (!o.active or l.len == displays_mod.max_monitors) continue;
        const mode = o.current_mode orelse continue;
        var m: displays_mod.Monitor = .{
            .logical = .{ .x = o.rect.x, .y = o.rect.y, .w = o.rect.width, .h = o.rect.height },
            .physical = .{
                .x = @intFromFloat(@round(@as(f64, @floatFromInt(o.rect.x)) * max_scale)),
                .y = @intFromFloat(@round(@as(f64, @floatFromInt(o.rect.y)) * max_scale)),
                .w = mode.width,
                .h = mode.height,
            },
            .scale = o.scale,
            .primary = l.len == 0,
        };
        const n = @min(o.name.len, m.connector.len);
        @memcpy(m.connector[0..n], o.name[0..n]);
        m.connector_len = n;
        l.monitors[l.len] = m;
        l.len += 1;
    }
    return l;
}

fn layoutOfOutputs(list: []const Output) displays_mod.Layout {
    var l: displays_mod.Layout = .{};
    var max_scale: i32 = 1;
    for (list) |o| max_scale = @max(max_scale, o.scale);
    for (list) |o| {
        if (o.w <= 0 or o.h <= 0 or l.len == displays_mod.max_monitors) continue;
        // A rotated output's logical size swaps its mode's sides.
        const swap = @mod(o.transform, 2) == 1;
        const pw = if (swap) o.h else o.w;
        const ph = if (swap) o.w else o.h;
        var m: displays_mod.Monitor = .{
            .logical = .{ .x = o.x, .y = o.y, .w = @divTrunc(pw, o.scale), .h = @divTrunc(ph, o.scale) },
            .physical = .{ .x = o.x * max_scale, .y = o.y * max_scale, .w = pw, .h = ph },
            .scale = @floatFromInt(o.scale),
            .primary = l.len == 0,
        };
        m.connector_len = o.name_len;
        @memcpy(m.connector[0..o.name_len], o.name[0..o.name_len]);
        l.monitors[l.len] = m;
        l.len += 1;
    }
    return l;
}

test "wl_output as a layout: logical size the mode over the scale" {
    var o: Output = .{ .object = 3, .global = 9, .w = 2560, .h = 1440, .scale = 2, .x = 0, .y = 0 };
    @memcpy(o.name[0..10], "HEADLESS-1");
    o.name_len = 10;
    const l = layoutOfOutputs(&.{o});
    try std.testing.expectEqual(@as(usize, 1), l.len);
    try std.testing.expectEqual(@as(i32, 1280), l.monitors[0].logical.w);
    try std.testing.expectEqual(@as(i32, 2560), l.monitors[0].physical.w);
    try std.testing.expectEqualStrings("HEADLESS-1", l.monitors[0].name());
}
