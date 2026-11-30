//! The KDE desktop for the Linux backend (US-106): windows, stacking,
//! management, the cursor and the displays through the persistent KWin
//! script (`kwin.zig`), in the physical pixels of the core. Windows come as
//! the records the GNOME side uses (`shell.Window`): the backend reads both
//! the same way. A KWin window is named by its UUID; its record carries a
//! 64-bit hash of it, and the desktop keeps the UUID of every window it
//! listed.

const std = @import("std");
const core = @import("core");
const display = core.display;
const dbus = @import("../wire/dbus.zig");
const shell = @import("../gnome/shell.zig");
const displays_mod = @import("../gnome/displays.zig");
const kwin = @import("kwin.zig");
const Allocator = std.mem.Allocator;
const Rect = display.Rect;

/// Why the script is not there (FR-06), for the capability table.
pub const Status = enum {
    ready,
    /// KWin's scripting refused the script, or KWin is not on the bus.
    refused,
    /// The script loaded but stopped answering.
    silent,

    pub fn cause(s: Status) struct { []const u8, []const u8 } {
        return switch (s) {
            .ready => .{ "", "" },
            .refused => .{ "scripting de KWin indisponible (org.kde.KWin /Scripting refuse le script de neo-compute)", "Vérifie que KWin accepte les scripts, puis relance neo-compute." },
            .silent => .{ "le script KWin de neo-compute ne répond plus", "Relance neo-compute." },
        };
    }
};

/// The record of one window, as the script lists it.
const Raw = struct {
    id: []const u8,
    title: []const u8 = "",
    pid: i64 = 0,
    cls: []const u8 = "",
    app: []const u8 = "",
    frame: [4]i32 = .{ 0, 0, 0, 0 },
    client: [4]i32 = .{ 0, 0, 0, 0 },
    rank: i32 = 0,
    active: bool = false,
    minimized: bool = false,
    maximized: bool = false,
    screen: i32 = -1,
    type: i32 = 0,
    normal: bool = false,
    dialog: bool = false,
    modal: bool = false,
    popup: bool = false,
    special: bool = false,
    skip: bool = false,
    parent: []const u8 = "",
    here: bool = true,
    hidden: bool = false,
    managed: bool = true,
    deleted: bool = false,
};

const Screen = struct { name: []const u8 = "", geometry: [4]i32, work: [4]i32, scale: f64 = 1 };

pub const Desktop = struct {
    gpa: Allocator,
    io: std.Io,
    channel: kwin.Channel,
    status: Status = .refused,
    layout: displays_mod.Layout = .{},
    layout_valid: bool = false,
    layout_ns: u64 = 0,
    work: [displays_mod.max_monitors]Rect = undefined,
    display_buf: [displays_mod.max_monitors]display.Display = undefined,
    /// UUID of each hash this desktop listed.
    uuids: std.AutoHashMapUnmanaged(u64, [40]u8) = .empty,
    scratch: std.heap.ArenaAllocator,
    failed: bool = false,

    /// Loads the script; a desktop whose script is not there still
    /// answers its status. The desktop must not move once open: the
    /// channel's thread holds its address.
    pub fn open(d: *Desktop, gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map) void {
        d.* = .{ .gpa = gpa, .io = io, .channel = .init(gpa, io, env), .scratch = .init(gpa) };
        d.channel.start() catch |e| {
            d.status = if (e == error.Silent) .silent else .refused;
            return;
        };
        d.status = .ready;
    }

    pub fn deinit(d: *Desktop) void {
        d.channel.deinit();
        d.uuids.deinit(d.gpa);
        d.scratch.deinit();
    }

    fn reset(d: *Desktop) Allocator {
        _ = d.scratch.reset(.retain_capacity);
        return d.scratch.allocator();
    }

    /// The script, or null when it went (KWin restarted, a stuck KWin).
    fn ready(d: *Desktop) bool {
        if (d.status != .ready) return false;
        if (!d.channel.alive()) {
            d.status = .silent;
            return false;
        }
        return true;
    }

    fn call(d: *Desktop, a: Allocator, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        if (!d.ready()) {
            d.failed = true;
            return null;
        }
        return d.channel.call(a, fmt, args) orelse {
            d.failed = true;
            return null;
        };
    }

    /// The failure of the last call, cleared.
    pub fn takeFailure(d: *Desktop) bool {
        const f = d.failed;
        d.failed = false;
        return f;
    }

    pub fn hashOf(uuid: []const u8) u64 {
        // 0 names no window in the guard: never a hash.
        return std.hash.Wyhash.hash(0x6b77696e, uuid) | 1;
    }

    /// The UUID of a window this desktop listed.
    pub fn uuidOf(d: *const Desktop, id: u64) ?[]const u8 {
        const v = d.uuids.getPtr(id) orelse return null;
        return std.mem.sliceTo(v, 0);
    }

    fn remember(d: *Desktop, uuid: []const u8) u64 {
        const h = hashOf(uuid);
        var v: [40]u8 = @splat(0);
        @memcpy(v[0..@min(uuid.len, v.len)], uuid[0..@min(uuid.len, v.len)]);
        d.uuids.put(d.gpa, h, v) catch {};
        return h;
    }

    // ------------------------------------------------------------ windows

    /// The windows, top of the stacking order first.
    pub fn windows(d: *Desktop, a: Allocator) ?[]const shell.Window {
        const text = d.call(a, "\"op\":\"list\"", .{}) orelse return null;
        const R = struct { windows: []const Raw = &.{}, screens: []const Screen = &.{}, gone: bool = false, @"error": []const u8 = "" };
        const r = std.json.parseFromSliceLeaky(R, a, text, .{ .ignore_unknown_fields = true }) catch {
            d.failed = true;
            return null;
        };
        // The screens come with the list: a frame is read against the
        // layout of the same moment, in one round trip.
        if (r.screens.len > 0) {
            d.layout = layoutOf(r.screens, &d.work);
            d.layout_valid = true;
            d.layout_ns = @import("../wire/sock.zig").nowNs();
        }
        const out = a.alloc(shell.Window, r.windows.len) catch return null;
        var n: usize = 0;
        for (r.windows) |w| {
            if (!w.managed or w.deleted) continue;
            const f = w.frame;
            const c = w.client;
            out[n] = .{
                .id = d.remember(w.id),
                .title = w.title,
                .wm_class = w.cls,
                .app_id = w.app,
                .pid = if (w.pid > 0 and w.pid <= std.math.maxInt(u32)) @intCast(w.pid) else 0,
                .frame = .{ .x = f[0], .y = f[1], .w = f[2], .h = f[3] },
                .buffer = .{ .x = c[0], .y = c[1], .w = c[2], .h = c[3] },
                .monitor = w.screen,
                .stack = w.rank,
                .minimized = w.minimized,
                .focused = w.active,
                .workspace = if (w.here) 0 else 1,
                .on_active_workspace = w.here,
                .maximized = w.maximized,
                .transient_for = if (w.parent.len > 0) hashOf(w.parent) else 0,
                .a11y_name = "",
                .a11y_path = "",
                .kind = kindOf(w),
                .skip_taskbar = w.skip,
                .suspend_state = 0,
            };
            n += 1;
        }
        return out[0..n];
    }

    /// NET::WindowType (KWin's `windowType`) as the Meta.WindowType values
    /// the backend reads.
    fn kindOf(w: Raw) u32 {
        const T = shell.WindowType;
        if (w.modal) return T.modal_dialog;
        if (w.dialog) return T.dialog;
        if (w.normal) return T.normal;
        return switch (w.type) {
            0 => T.normal,
            1 => T.desktop,
            2 => T.dock,
            3 => T.toolbar,
            4 => T.menu,
            5 => T.dialog,
            7 => T.utility,
            8 => T.splashscreen,
            9 => T.dropdown_menu,
            10 => T.popup_menu,
            11 => T.tooltip,
            12 => T.notification,
            13 => T.combo,
            14 => T.dnd,
            else => T.override_other,
        };
    }

    pub const Set = union(enum) { ok: shell.Box, closed, failed };

    fn setOf(d: *Desktop, a: Allocator, text: ?[]const u8) Set {
        const t = text orelse return .failed;
        const R = struct { gone: bool = false, frame: ?[4]i32 = null, ok: bool = false, @"error": []const u8 = "" };
        const r = std.json.parseFromSliceLeaky(R, a, t, .{ .ignore_unknown_fields = true }) catch {
            d.failed = true;
            return .failed;
        };
        if (r.gone) return .closed;
        if (r.@"error".len > 0) {
            d.failed = true;
            return .failed;
        }
        const f = r.frame orelse return .{ .ok = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        return .{ .ok = .{ .x = f[0], .y = f[1], .w = f[2], .h = f[3] } };
    }

    fn ok(d: *Desktop, a: Allocator, text: ?[]const u8) ?bool {
        const t = text orelse return null;
        const R = struct { gone: bool = false, ok: bool = false };
        const r = std.json.parseFromSliceLeaky(R, a, t, .{ .ignore_unknown_fields = true }) catch {
            d.failed = true;
            return null;
        };
        if (r.gone) return false;
        return r.ok;
    }

    /// `workspace.activeWindow = w`: whether it is the active window on
    /// return.
    pub fn activate(d: *Desktop, id: u64) ?bool {
        const a = d.reset();
        const uuid = d.uuidOf(id) orelse return false;
        return d.ok(a, d.call(a, "\"op\":\"activate\",\"id\":\"{s}\"", .{uuid}));
    }

    /// Declares the pause shortcut (Qt's portable syntax), once.
    pub fn declareShortcut(d: *Desktop, keys: []const u8) ?bool {
        const a = d.reset();
        return d.ok(a, d.call(a, "\"op\":\"shortcut\",\"keys\":\"{s}\"", .{keys}));
    }

    pub fn raise(d: *Desktop, id: u64) ?bool {
        const a = d.reset();
        const uuid = d.uuidOf(id) orelse return false;
        return d.ok(a, d.call(a, "\"op\":\"raise\",\"id\":\"{s}\"", .{uuid}));
    }

    pub fn close(d: *Desktop, id: u64) ?bool {
        const a = d.reset();
        const uuid = d.uuidOf(id) orelse return false;
        return d.ok(a, d.call(a, "\"op\":\"close\",\"id\":\"{s}\"", .{uuid}));
    }

    pub fn place(d: *Desktop, id: u64, frame: shell.Box) Set {
        const a = d.reset();
        const uuid = d.uuidOf(id) orelse return .closed;
        return d.setOf(a, d.call(a, "\"op\":\"place\",\"id\":\"{s}\",\"frame\":[{d},{d},{d},{d}]", .{ uuid, frame.x, frame.y, frame.w, frame.h }));
    }

    pub fn setState(d: *Desktop, id: u64, state: []const u8) Set {
        return d.setStateRaised(id, state, false);
    }

    /// The state, and with `on_top` the window on top of the others,
    /// still without activating it.
    pub fn setStateRaised(d: *Desktop, id: u64, state: []const u8, on_top: bool) Set {
        const a = d.reset();
        const uuid = d.uuidOf(id) orelse return .closed;
        return d.setOf(a, d.call(a, "\"op\":\"state\",\"id\":\"{s}\",\"state\":\"{s}\",\"raise\":{}", .{ uuid, state, on_top }));
    }

    // ------------------------------------------------------------ cursor

    /// `workspace.cursorPos`, KWin's logical pixels (A28).
    pub fn pointerLogical(d: *Desktop) ?[2]f32 {
        const a = d.reset();
        const text = d.call(a, "\"op\":\"cursor\"", .{}) orelse return null;
        const R = struct { cursor: [2]f64 };
        const r = std.json.parseFromSliceLeaky(R, a, text, .{ .ignore_unknown_fields = true }) catch {
            d.failed = true;
            return null;
        };
        return .{ @floatCast(r.cursor[0]), @floatCast(r.cursor[1]) };
    }

    pub fn pointerPhysical(d: *Desktop) ?[2]i32 {
        const p = d.pointerLogical() orelse return null;
        const l = d.currentLayout() orelse return null;
        return l.toPhysical(p[0], p[1]);
    }

    // ------------------------------------------------------------ displays

    /// The screens, read again at most once a second: KWin moves no screen
    /// without telling its clients, and a test session's never move.
    pub fn currentLayout(d: *Desktop) ?*const displays_mod.Layout {
        const now = @import("../wire/sock.zig").nowNs();
        if (d.layout_valid and now - d.layout_ns < std.time.ns_per_s) return &d.layout;
        var arena: std.heap.ArenaAllocator = .init(d.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = d.call(a, "\"op\":\"screens\"", .{}) orelse return if (d.layout_valid) &d.layout else null;
        const R = struct { screens: []const Screen = &.{} };
        const r = std.json.parseFromSliceLeaky(R, a, text, .{ .ignore_unknown_fields = true }) catch return null;
        d.layout = layoutOf(r.screens, &d.work);
        d.layout_valid = true;
        d.layout_ns = now;
        return &d.layout;
    }

    pub fn displays(d: *Desktop) ?[]const display.Display {
        const l = d.currentLayout() orelse return null;
        for (l.slice(), 0..) |*m, i| d.display_buf[i] = .{ .rect = m.physical, .name = m.name() };
        return d.display_buf[0..l.len];
    }

    pub fn displayInfo(d: *Desktop, index: usize) display.DisplayInfo {
        const l = d.currentLayout() orelse return .{ .primary = index == 0, .dpi = 96, .work = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        if (index >= l.len) return .{ .primary = false, .dpi = 96, .work = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        const m = &l.monitors[index];
        return .{ .primary = m.primary, .dpi = @intFromFloat(@round(96 * m.scale)), .work = l.rectToPhysical(d.work[index]) };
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

    /// A physical pixel as a logical point, for EI's absolute pointer.
    pub fn toLogical(d: *Desktop, p: [2]i32) ?[2]f32 {
        const l = d.currentLayout() orelse return null;
        const v = l.toLogical(p[0], p[1]);
        return .{ @floatCast(v[0]), @floatCast(v[1]) };
    }
};

/// The screens of the script as a layout: KWin's geometry is logical, a
/// screen's physical size its logical size times its scale, its physical
/// origin its logical origin times the largest scale (as Mutter's logical
/// layout mode), the first screen of `workspace.screens` primary.
pub fn layoutOf(screens: []const Screen, work: *[displays_mod.max_monitors]Rect) displays_mod.Layout {
    var l: displays_mod.Layout = .{};
    var max_scale: f64 = 1;
    for (screens) |s| max_scale = @max(max_scale, s.scale);
    for (screens, 0..) |s, i| {
        if (l.len == displays_mod.max_monitors) break;
        const g = s.geometry;
        var m: displays_mod.Monitor = .{
            .logical = .{ .x = g[0], .y = g[1], .w = g[2], .h = g[3] },
            .physical = .{
                .x = @intFromFloat(@round(@as(f64, @floatFromInt(g[0])) * max_scale)),
                .y = @intFromFloat(@round(@as(f64, @floatFromInt(g[1])) * max_scale)),
                .w = @intFromFloat(@round(@as(f64, @floatFromInt(g[2])) * s.scale)),
                .h = @intFromFloat(@round(@as(f64, @floatFromInt(g[3])) * s.scale)),
            },
            .scale = s.scale,
            .primary = i == 0,
        };
        const n = @min(s.name.len, m.connector.len);
        @memcpy(m.connector[0..n], s.name[0..n]);
        m.connector_len = n;
        work[l.len] = .{ .x = s.work[0], .y = s.work[1], .w = s.work[2], .h = s.work[3] };
        l.monitors[l.len] = m;
        l.len += 1;
    }
    return l;
}

test "KWin screens as a layout: a logical point times its scale" {
    var work: [displays_mod.max_monitors]Rect = undefined;
    const l = layoutOf(&.{
        .{ .name = "WL-0", .geometry = .{ 0, 0, 1280, 800 }, .work = .{ 0, 0, 1280, 760 }, .scale = 1 },
        .{ .name = "WL-1", .geometry = .{ 1280, 0, 960, 540 }, .work = .{ 1280, 0, 960, 540 }, .scale = 2 },
    }, &work);
    try std.testing.expectEqual(@as(usize, 2), l.len);
    try std.testing.expectEqualStrings("WL-0", l.monitors[0].name());
    try std.testing.expect(l.monitors[0].primary);
    try std.testing.expectEqual(@as(i32, 1920), l.monitors[1].physical.w);
    try std.testing.expectEqual(@as(i32, 2560), l.monitors[1].physical.x);
    try std.testing.expectEqual(@as(i32, 760), work[0].h);
}

test "a UUID's hash is never 0" {
    try std.testing.expect(Desktop.hashOf("") != 0);
    try std.testing.expect(Desktop.hashOf("{27513f30-9436-4264-aa55-c1fa8e4305fb}") != Desktop.hashOf("{27513f30-9436-4264-aa55-c1fa8e4305fc}"));
}
