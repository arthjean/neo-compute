//! The GNOME desktop for the Linux backend (US-084, US-085): the windows,
//! their stacking and management through the neo-compute extension, the
//! pointer, and the displays of `org.gnome.Mutter.DisplayConfig`, all in
//! the physical pixels of the core. One session bus connection, used from
//! the dispatcher's thread.

const std = @import("std");
const core = @import("core");
const display = core.display;
const dbus = @import("../wire/dbus.zig");
const handles = @import("../handles.zig");
const proc = @import("../common/proc.zig");
const shell = @import("shell.zig");
const displays_mod = @import("displays.zig");
const Allocator = std.mem.Allocator;
const Rect = display.Rect;

const config = dbus.ifaces.org_gnome_Mutter_DisplayConfig;

pub const Failure = union(enum) {
    /// The extension cannot serve: its status says why.
    helper: shell.Status,
    /// DisplayConfig did not answer within 200 ms.
    displays,
    /// The bus failed.
    bus: dbus.Error,
};

pub const Desktop = struct {
    gpa: Allocator,
    io: std.Io,
    bus: dbus.Connection,
    status: shell.Status = .absent,
    owner_buf: [64]u8 = undefined,
    owner_len: usize = 0,
    /// The last time the status was read, to read it again at most once a
    /// second while the extension is unusable.
    probed_ns: u64 = 0,
    layout: displays_mod.Layout = .{},
    layout_valid: bool = false,
    watching_monitors: bool = false,
    display_buf: [displays_mod.max_monitors]display.Display = undefined,
    /// Work areas of each display, physical, from the extension.
    work: [displays_mod.max_monitors]?Rect = @splat(null),
    work_valid: bool = false,
    /// Reset at each method: the replies of one call.
    scratch: std.heap.ArenaAllocator,
    /// The cause of the last failure, for the refusal.
    failure: ?Failure = null,

    pub fn open(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map) ?Desktop {
        const bus = dbus.Connection.session(gpa, env, 1000) catch return null;
        var d: Desktop = .{ .gpa = gpa, .io = io, .bus = bus, .scratch = .init(gpa) };
        d.probe();
        return d;
    }

    pub fn deinit(d: *Desktop) void {
        d.bus.deinit();
        d.scratch.deinit();
    }

    fn reset(d: *Desktop) Allocator {
        _ = d.scratch.reset(.retain_capacity);
        return d.scratch.allocator();
    }

    /// Reads the extension's status again.
    pub fn probe(d: *Desktop) void {
        d.status = shell.probe(d.scratch.allocator(), &d.bus, &d.owner_buf, &d.owner_len);
        d.probed_ns = @import("../wire/sock.zig").nowNs();
    }

    /// The extension, verified, or null with `failure` set.
    pub fn peer(d: *Desktop) ?shell.Peer {
        if (d.status != .ready) {
            // A Shell that loaded the extension since (a test session's
            // restart) is seen within a second.
            if (@import("../wire/sock.zig").nowNs() - d.probed_ns > std.time.ns_per_s) d.probe();
            if (d.status != .ready) {
                d.failure = .{ .helper = d.status };
                return null;
            }
        }
        return .{ .c = &d.bus, .dest = d.owner_buf[0..d.owner_len] };
    }

    /// A failed extension call: the status follows it.
    fn failed(d: *Desktop, e: dbus.Error) void {
        const s = shell.classify(&d.bus, e);
        switch (s) {
            .failed => d.failure = .{ .bus = e },
            else => {
                d.status = s;
                d.failure = .{ .helper = s };
            },
        }
    }

    // ------------------------------------------------------------ displays

    /// The layout, read again after `MonitorsChanged`.
    pub fn currentLayout(d: *Desktop) ?*const displays_mod.Layout {
        _ = d.reset();
        return d.currentLayoutKeep();
    }

    /// The signals that came since the last call: MonitorsChanged
    /// invalidates the layout and the work areas (US-085).
    fn drain(d: *Desktop, a: Allocator) void {
        if (!d.watching_monitors) {
            const rule = "type='signal',interface='org.gnome.Mutter.DisplayConfig',member='MonitorsChanged'";
            d.bus.addMatch(a, rule, 1000) catch return;
            d.watching_monitors = true;
        }
        while (d.bus.next(a, 0) catch null) |m| {
            if (m.is(config.MonitorsChanged)) {
                d.layout_valid = false;
                d.work_valid = false;
            }
        }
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
        if (!d.work_valid) d.readWork(l);
        return .{ .primary = m.primary, .dpi = @intFromFloat(@round(96 * m.scale)), .work = d.work[index] orelse m.physical };
    }

    /// Work areas from the extension, matched to the layout by logical
    /// geometry; none without the extension.
    fn readWork(d: *Desktop, l: *const displays_mod.Layout) void {
        d.work = @splat(null);
        d.work_valid = true;
        const p = d.peer() orelse return;
        const list = shell.monitors(d.scratch.allocator(), p) catch return;
        for (list) |mon| for (l.slice(), 0..) |*m, i| {
            const g = mon.geometry;
            if (g.x != m.logical.x or g.y != m.logical.y) continue;
            d.work[i] = l.rectToPhysical(.{ .x = mon.work.x, .y = mon.work.y, .w = mon.work.w, .h = mon.work.h });
        };
    }

    // ------------------------------------------------------------ windows

    pub fn windows(d: *Desktop, a: Allocator) ?[]const shell.Window {
        const p = d.peer() orelse return null;
        return shell.listWindows(a, p) catch |e| {
            d.failed(e);
            return null;
        };
    }

    pub fn physical(d: *Desktop, b: shell.Box) Rect {
        const r: Rect = .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
        const l = d.currentLayoutKeep() orelse return r;
        return l.rectToPhysical(r);
    }

    /// The layout without resetting the scratch arena (inside a call that
    /// holds replies in it).
    fn currentLayoutKeep(d: *Desktop) ?*const displays_mod.Layout {
        const a = d.scratch.allocator();
        d.drain(a);
        if (d.layout_valid) return &d.layout;
        d.layout = displays_mod.read(a, &d.bus) catch |e| {
            d.failure = if (e == error.Timeout) .displays else .{ .bus = e };
            return null;
        };
        d.layout_valid = true;
        d.work_valid = false;
        return &d.layout;
    }

    pub fn logical(d: *Desktop, r: Rect) shell.Box {
        const l = d.currentLayoutKeep() orelse return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        const g = l.rectToLogical(r);
        return .{ .x = g.x, .y = g.y, .w = g.w, .h = g.h };
    }

    pub fn pointerPhysical(d: *Desktop) ?[2]i32 {
        const a = d.reset();
        const p = d.peer() orelse return null;
        const at = shell.pointer(a, p) catch |e| {
            d.failed(e);
            return null;
        };
        const l = d.currentLayoutKeep() orelse return null;
        return l.toPhysical(@floatFromInt(at[0]), @floatFromInt(at[1]));
    }

    /// Where the pointer is, in stage coordinates (the extension's
    /// `global.get_pointer`).
    pub fn pointerLogical(d: *Desktop) ?[2]f32 {
        const a = d.reset();
        const p = d.peer() orelse return null;
        const at = shell.pointer(a, p) catch |e| {
            d.failed(e);
            return null;
        };
        return .{ @floatFromInt(at[0]), @floatFromInt(at[1]) };
    }

    /// A physical pixel as a stage point, for EI's absolute pointer.
    pub fn toLogical(d: *Desktop, p: [2]i32) ?[2]f32 {
        _ = d.reset();
        const l = d.currentLayoutKeep() orelse return null;
        const v = l.toLogical(p[0], p[1]);
        return .{ @floatCast(v[0]), @floatCast(v[1]) };
    }

    /// Whether the screen is locked (`org.gnome.ScreenSaver.GetActive`);
    /// null when the Shell does not answer.
    pub fn screenLocked(d: *Desktop) ?bool {
        const v = d.bus.callTyped(d.reset(), "org.gnome.Shell.ScreenShield", "/org/gnome/ScreenSaver", dbus.ifaces.org_gnome_ScreenSaver.GetActive, .{}, struct { bool }, 200) catch return null;
        return v[0];
    }

    pub fn activate(d: *Desktop, id: u64) ?bool {
        const p = d.peer() orelse return null;
        return shell.activate(d.reset(), p, id) catch |e| {
            d.failed(e);
            return null;
        };
    }

    /// Asks the extension to keep out of the focus the windows that the
    /// processes of `pid` map in the next `ms` (US-123). Whether it took
    /// the request: without it the foreground guard alone gives the focus
    /// back.
    pub fn keepBehind(d: *Desktop, pid: u32, ms: u32) bool {
        const p = d.peer() orelse return false;
        shell.keepBehind(d.reset(), p, pid, ms) catch |e| {
            d.failed(e);
            return false;
        };
        return true;
    }

    pub const Set = union(enum) { ok: shell.Box, closed, failed };

    pub fn place(d: *Desktop, id: u64, frame: shell.Box) Set {
        const p = d.peer() orelse return .failed;
        const got = shell.place(d.reset(), p, id, frame) catch |e| {
            d.failed(e);
            return .failed;
        };
        return if (got) |b| .{ .ok = b } else .closed;
    }

    pub fn setState(d: *Desktop, id: u64, state: []const u8) Set {
        const p = d.peer() orelse return .failed;
        const got = shell.setState(d.reset(), p, id, state) catch |e| {
            d.failed(e);
            return .failed;
        };
        return if (got) |b| .{ .ok = b } else .closed;
    }

    /// The input method's target (US-092), or null with `failure` set.
    pub fn textInput(d: *Desktop) ?shell.TextInput {
        const p = d.peer() orelse return null;
        return shell.textInput(d.reset(), p) catch |e| {
            d.failed(e);
            return null;
        };
    }

    pub fn commitText(d: *Desktop, text: []const u8) ?shell.TextInput {
        const p = d.peer() orelse return null;
        return shell.commitText(d.reset(), p, text) catch |e| {
            d.failed(e);
            return null;
        };
    }

    pub fn forwardKey(d: *Desktop, keysym: u32, code: u32) ?struct { shell.TextInput, bool } {
        const p = d.peer() orelse return null;
        return shell.forwardKey(d.reset(), p, keysym, code) catch |e| {
            d.failed(e);
            return null;
        };
    }

    pub fn close(d: *Desktop, id: u64) ?bool {
        const p = d.peer() orelse return null;
        return shell.close(d.reset(), p, id) catch |e| {
            d.failed(e);
            return null;
        };
    }
};

/// The id a handle names in the session table (D7).
pub fn idText(buf: []u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "mutter:{d}", .{id}) catch unreachable;
}

/// The Mutter id behind an id text of `idText`.
pub fn idOf(text: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, text, "mutter:")) return null;
    return std.fmt.parseInt(u64, text["mutter:".len..], 10) catch null;
}

/// Forgets the handles of windows no longer listed: a handle of a closed
/// window stays unknown for good (handles.zig).
pub fn sweep(table: *handles.Table, a: Allocator, listed_ids: []const shell.Window) void {
    var gone: std.ArrayList([]const u8) = .empty;
    var it = table.by_id.keyIterator();
    while (it.next()) |key| {
        const id = idOf(key.*) orelse continue;
        for (listed_ids) |w| {
            if (w.id == id) break;
        } else gone.append(a, key.*) catch return;
    }
    for (gone.items) |key| {
        // `closed` frees the key: copy it first.
        var buf: [32]u8 = undefined;
        const n = @min(key.len, buf.len);
        @memcpy(buf[0..n], key[0..n]);
        table.closed(buf[0..n]);
    }
}

/// A window of another workspace: `window_list` marks it
/// `{other_desktop}`, as a window of another virtual desktop under Windows
/// (US-026, US-084). A window on every workspace (-1) is on this one.
pub fn otherDesktop(w: shell.Window) bool {
    return !w.on_active_workspace and w.workspace != -1;
}

/// Whether a window shows on the active workspace now.
pub fn shown(w: shell.Window) bool {
    return !w.minimized and (w.on_active_workspace or w.workspace == -1) and w.frame.w > 0 and w.frame.h > 0;
}

fn testWindow(id: u64) shell.Window {
    return .{ .id = id, .title = "t", .wm_class = "", .app_id = "", .pid = 1, .frame = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .buffer = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .monitor = 0, .stack = 0, .minimized = false, .focused = false, .workspace = 0, .on_active_workspace = true, .maximized = false, .transient_for = 0, .a11y_name = "", .a11y_path = "", .kind = 0, .skip_taskbar = false, .suspend_state = 1 };
}

test "a window of another workspace is of another desktop, a sticky one is not" {
    var w = testWindow(1);
    try std.testing.expect(!otherDesktop(w));
    w.workspace = 1;
    w.on_active_workspace = false;
    try std.testing.expect(otherDesktop(w));
    try std.testing.expect(!shown(w));
    w.workspace = -1;
    w.on_active_workspace = true;
    try std.testing.expect(!otherDesktop(w));
}

test "id texts go both ways" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(?u64, 3421482431), idOf(idText(&buf, 3421482431)));
    try std.testing.expectEqual(@as(?u64, null), idOf("kwin:abc"));
}

test "closed windows lose their handle for good" {
    const testing = std.testing;
    var table: handles.Table = .init(testing.allocator);
    defer table.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [32]u8 = undefined;
    const h1 = try table.handleOf(idText(&buf, 1));
    const h2 = try table.handleOf(idText(&buf, 2));
    const w = testWindow(2);
    sweep(&table, arena.allocator(), &.{w});
    try testing.expect(table.idOf(h1) == null);
    try testing.expect(table.idOf(h2) != null);
    // The same Mutter id later gets a new handle.
    try testing.expect(try table.handleOf(idText(&buf, 1)) != h1);
}
