//! The displays of GNOME (US-085): `org.gnome.Mutter.DisplayConfig`'s
//! current state, and the correspondence between the Shell's stage
//! coordinates and the physical pixels the core works in
//! (`src/core/display.zig`).
//!
//! In Mutter's logical layout mode a monitor at scale s shows its mode's
//! physical pixels over a logical rectangle s times smaller (measured at 1.5
//! and 2, audit 4.1): a physical pixel is a logical coordinate times the
//! scale. Each monitor's physical rectangle starts at its logical origin
//! times the largest scale of the layout, so monitors of different scales
//! never overlap; with one scale everywhere it is the logical origin times
//! that scale. In the physical layout mode stage coordinates are physical.

const std = @import("std");
const core_display = @import("core").display;
const dbus = @import("../wire/dbus.zig");
const Allocator = std.mem.Allocator;
const Rect = core_display.Rect;

const config = dbus.ifaces.org_gnome_Mutter_DisplayConfig;
pub const service = "org.gnome.Mutter.DisplayConfig";
pub const object_path = "/org/gnome/Mutter/DisplayConfig";

/// How long GetCurrentState may take (US-085).
pub const timeout_ms = 200;
pub const unresponsive = "Écrans illisibles : Mutter ne répond pas. Réessaie.";

pub const max_monitors = 16;

pub const Monitor = struct {
    connector: [32]u8 = @splat(0),
    connector_len: usize = 0,
    /// Logical rectangle (stage coordinates).
    logical: Rect,
    /// Physical rectangle in the core's space.
    physical: Rect,
    scale: f64,
    primary: bool,

    pub fn name(m: *const Monitor) []const u8 {
        return m.connector[0..m.connector_len];
    }
};

pub const Layout = struct {
    monitors: [max_monitors]Monitor = undefined,
    len: usize = 0,
    /// Mutter's `layout-mode` 1: stage coordinates are logical.
    logical_mode: bool = true,
    serial: u32 = 0,

    pub fn slice(l: *const Layout) []const Monitor {
        return l.monitors[0..l.len];
    }

    /// The monitor whose logical rectangle holds stage point (x, y), else
    /// the nearest one, else none.
    pub fn monitorAtLogical(l: *const Layout, x: f64, y: f64) ?*const Monitor {
        var best: ?*const Monitor = null;
        var best_d: f64 = std.math.inf(f64);
        for (l.slice()) |*m| {
            const r = m.logical;
            const fx: f64 = @floatFromInt(r.x);
            const fy: f64 = @floatFromInt(r.y);
            const fr: f64 = @floatFromInt(r.right());
            const fb: f64 = @floatFromInt(r.bottom());
            if (x >= fx and y >= fy and x < fr and y < fb) return m;
            const dx = @max(fx - x, 0, x - fr);
            const dy = @max(fy - y, 0, y - fb);
            if (dx * dx + dy * dy < best_d) {
                best_d = dx * dx + dy * dy;
                best = m;
            }
        }
        return best;
    }

    pub fn monitorAtPhysical(l: *const Layout, x: i32, y: i32) ?*const Monitor {
        var best: ?*const Monitor = null;
        var best_d: i64 = std.math.maxInt(i64);
        for (l.slice()) |*m| {
            const r = m.physical;
            if (r.contains(x, y)) return m;
            const dx: i64 = @max(r.x - x, 0, x - r.right());
            const dy: i64 = @max(r.y - y, 0, y - r.bottom());
            if (dx * dx + dy * dy < best_d) {
                best_d = dx * dx + dy * dy;
                best = m;
            }
        }
        return best;
    }

    fn factor(l: *const Layout, m: *const Monitor) f64 {
        return if (l.logical_mode) m.scale else 1;
    }

    /// Stage point to physical pixel.
    pub fn toPhysical(l: *const Layout, x: f64, y: f64) [2]i32 {
        const m = l.monitorAtLogical(x, y) orelse return .{ @intFromFloat(@floor(x)), @intFromFloat(@floor(y)) };
        const s = l.factor(m);
        return .{
            m.physical.x + @as(i32, @intFromFloat(@floor((x - @as(f64, @floatFromInt(m.logical.x))) * s))),
            m.physical.y + @as(i32, @intFromFloat(@floor((y - @as(f64, @floatFromInt(m.logical.y))) * s))),
        };
    }

    /// Physical pixel to stage point (logical coordinates): where EI's
    /// absolute pointer goes to reach it (A29).
    pub fn toLogical(l: *const Layout, x: i32, y: i32) [2]f64 {
        const m = l.monitorAtPhysical(x, y) orelse return .{ @floatFromInt(x), @floatFromInt(y) };
        const s = l.factor(m);
        return .{
            @as(f64, @floatFromInt(m.logical.x)) + @as(f64, @floatFromInt(x - m.physical.x)) / s,
            @as(f64, @floatFromInt(m.logical.y)) + @as(f64, @floatFromInt(y - m.physical.y)) / s,
        };
    }

    /// Stage rectangle to physical pixels, through the monitor of its center.
    pub fn rectToPhysical(l: *const Layout, r: Rect) Rect {
        const cx = @as(f64, @floatFromInt(r.x)) + @as(f64, @floatFromInt(r.w)) / 2;
        const cy = @as(f64, @floatFromInt(r.y)) + @as(f64, @floatFromInt(r.h)) / 2;
        const m = l.monitorAtLogical(cx, cy) orelse return r;
        const s = l.factor(m);
        const x0 = m.physical.x + roundI(@as(f64, @floatFromInt(r.x - m.logical.x)) * s);
        const y0 = m.physical.y + roundI(@as(f64, @floatFromInt(r.y - m.logical.y)) * s);
        const x1 = m.physical.x + roundI(@as(f64, @floatFromInt(r.right() - m.logical.x)) * s);
        const y1 = m.physical.y + roundI(@as(f64, @floatFromInt(r.bottom() - m.logical.y)) * s);
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// Physical rectangle to stage coordinates, through the monitor of its
    /// center.
    pub fn rectToLogical(l: *const Layout, r: Rect) Rect {
        const m = l.monitorAtPhysical(r.x + @divTrunc(r.w, 2), r.y + @divTrunc(r.h, 2)) orelse return r;
        const s = l.factor(m);
        const x0 = m.logical.x + roundI(@as(f64, @floatFromInt(r.x - m.physical.x)) / s);
        const y0 = m.logical.y + roundI(@as(f64, @floatFromInt(r.y - m.physical.y)) / s);
        const x1 = m.logical.x + roundI(@as(f64, @floatFromInt(r.right() - m.physical.x)) / s);
        const y1 = m.logical.y + roundI(@as(f64, @floatFromInt(r.bottom() - m.physical.y)) / s);
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
};

fn roundI(v: f64) i32 {
    return @intFromFloat(@round(v));
}

const Entry = dbus.DictEntry([]const u8, dbus.Variant);
const MonitorId = struct { connector: []const u8, vendor: []const u8, product: []const u8, serial: []const u8 };
const Mode = struct { id: []const u8, width: i32, height: i32, refresh: f64, preferred_scale: f64, scales: []const f64, props: []const Entry };
const PhysicalMonitor = struct { id: MonitorId, modes: []const Mode, props: []const Entry };
const LogicalMonitor = struct { x: i32, y: i32, scale: f64, transform: u32, primary: bool, monitors: []const MonitorId, props: []const Entry };
pub const State = struct { serial: u32, monitors: []const PhysicalMonitor, logical: []const LogicalMonitor, props: []const Entry };

fn prop(props: []const Entry, key: []const u8) ?dbus.Variant {
    for (props) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
    return null;
}

fn currentMode(state: State, connector: []const u8) ?Mode {
    for (state.monitors) |pm| {
        if (!std.mem.eql(u8, pm.id.connector, connector)) continue;
        for (pm.modes) |mode| if (prop(mode.props, "is-current")) |v| if (v.as(bool) catch false) return mode;
    }
    return null;
}

/// The layout of a GetCurrentState reply: the primary monitor first, then
/// the others from left to right and top to bottom.
pub fn layoutOf(state: State) Layout {
    var l: Layout = .{ .serial = state.serial };
    if (prop(state.props, "layout-mode")) |v| l.logical_mode = (v.as(u32) catch 1) != 2;
    var max_scale: f64 = 1;
    for (state.logical) |lm| max_scale = @max(max_scale, lm.scale);
    for (state.logical) |lm| {
        if (l.len == max_monitors or lm.monitors.len == 0) break;
        const mode = currentMode(state, lm.monitors[0].connector) orelse continue;
        // A rotated monitor (transforms 1, 3, 5, 7) swaps its sides.
        const turned = lm.transform % 2 == 1;
        const pw = if (turned) mode.height else mode.width;
        const ph = if (turned) mode.width else mode.height;
        const s = if (l.logical_mode) lm.scale else 1;
        const origin_factor = if (l.logical_mode) max_scale else 1;
        var m: Monitor = .{
            .logical = .{ .x = lm.x, .y = lm.y, .w = roundI(@as(f64, @floatFromInt(pw)) / s), .h = roundI(@as(f64, @floatFromInt(ph)) / s) },
            .physical = .{ .x = roundI(@as(f64, @floatFromInt(lm.x)) * origin_factor), .y = roundI(@as(f64, @floatFromInt(lm.y)) * origin_factor), .w = pw, .h = ph },
            .scale = lm.scale,
            .primary = lm.primary,
        };
        const n = @min(lm.monitors[0].connector.len, m.connector.len);
        @memcpy(m.connector[0..n], lm.monitors[0].connector[0..n]);
        m.connector_len = n;
        l.monitors[l.len] = m;
        l.len += 1;
    }
    const Order = struct {
        fn less(_: void, a: Monitor, b: Monitor) bool {
            if (a.primary != b.primary) return a.primary;
            if (a.physical.x != b.physical.x) return a.physical.x < b.physical.x;
            return a.physical.y < b.physical.y;
        }
    };
    std.mem.sort(Monitor, l.monitors[0..l.len], {}, Order.less);
    return l;
}

/// GetCurrentState, bounded to 200 ms.
pub fn read(a: Allocator, c: *dbus.Connection) dbus.Error!Layout {
    const state = try c.callTyped(a, service, object_path, config.GetCurrentState, .{}, State, timeout_ms);
    return layoutOf(state);
}

/// A temporary configuration (method 1) that sets every logical monitor
/// to `scale`, the others unchanged: Mutter reverts it by itself unless
/// it is confirmed, and the selftest restores scale 1.
pub fn applyScale(a: Allocator, c: *dbus.Connection, scale: f64) dbus.Error!void {
    const state = try c.callTyped(a, service, object_path, config.GetCurrentState, .{}, State, 1000);
    const MonitorArg = struct { connector: []const u8, mode: []const u8, props: []const Entry };
    const LogicalArg = struct { x: i32, y: i32, scale: f64, transform: u32, primary: bool, monitors: []const MonitorArg };
    var logical: std.ArrayList(LogicalArg) = .empty;
    var x: i32 = 0;
    for (state.logical) |lm| {
        var monitors: std.ArrayList(MonitorArg) = .empty;
        var width: i32 = 0;
        for (lm.monitors) |id| {
            const mode = currentMode(state, id.connector) orelse continue;
            try monitors.append(a, .{ .connector = id.connector, .mode = mode.id, .props = &.{} });
            width = @max(width, roundI(@as(f64, @floatFromInt(mode.width)) / scale));
        }
        // Monitors side by side at their new logical widths: Mutter
        // refuses a layout with gaps or overlaps.
        try logical.append(a, .{ .x = x, .y = 0, .scale = scale, .transform = lm.transform, .primary = lm.primary, .monitors = monitors.items });
        x += width;
    }
    _ = try c.callTyped(a, service, object_path, config.ApplyMonitorsConfig, .{ state.serial, @as(u32, 1), @as([]const LogicalArg, logical.items), @as([]const Entry, &.{}) }, struct {}, 2000);
}

const testing = std.testing;

fn single(scale: f64) Layout {
    var l: Layout = .{};
    l.monitors[0] = .{ .logical = .{ .x = 0, .y = 0, .w = roundI(1920 / scale), .h = roundI(1080 / scale) }, .physical = .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, .scale = scale, .primary = true };
    l.len = 1;
    return l;
}

test "a stage point is the logical coordinate times the scale at 1, 1.5 and 2" {
    for ([_]f64{ 1, 1.5, 2 }) |s| {
        const l = single(s);
        // The pointer at logical (100, 50): physical (100 s, 50 s).
        const p = l.toPhysical(100, 50);
        try testing.expectEqual(@as(i32, @intFromFloat(100 * s)), p[0]);
        try testing.expectEqual(@as(i32, @intFromFloat(50 * s)), p[1]);
        // The last logical pixel lands inside the mode.
        const last = l.toPhysical(@as(f64, @floatFromInt(l.monitors[0].logical.w)) - 0.5, @as(f64, @floatFromInt(l.monitors[0].logical.h)) - 0.5);
        try testing.expect(last[0] < 1920 and last[1] < 1080);
        // A window frame goes there and back.
        const frame: Rect = .{ .x = 40, .y = 30, .w = 400, .h = 300 };
        const phys = l.rectToPhysical(frame);
        try testing.expectEqual(roundI(400 * s), phys.w);
        try testing.expect(l.rectToLogical(phys).eql(frame));
    }
}

test "two monitors of different scales never overlap in physical pixels" {
    var l: Layout = .{};
    // Logical (0,0) 1920x1080 at scale 2 (3840x2160), then (1920,0) at scale 1.
    l.monitors[0] = .{ .logical = .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, .physical = .{ .x = 0, .y = 0, .w = 3840, .h = 2160 }, .scale = 2, .primary = true };
    l.monitors[1] = .{ .logical = .{ .x = 1920, .y = 0, .w = 2560, .h = 1440 }, .physical = .{ .x = 3840, .y = 0, .w = 2560, .h = 1440 }, .scale = 1, .primary = false };
    l.len = 2;
    try testing.expect(!l.monitors[0].physical.intersects(l.monitors[1].physical));
    try testing.expectEqual([2]i32{ 3840 + 10, 20 }, l.toPhysical(1930, 20));
    try testing.expectEqual([2]i32{ 20, 40 }, l.toPhysical(10, 20));
}

test "GetCurrentState of the headless gnome-shell gives one 1920x1080 monitor" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const is_current = [_]Entry{.{ .key = "is-current", .value = try dbus.Variant.of(a, true) }};
    const id: MonitorId = .{ .connector = "Meta-0", .vendor = "MetaVendor", .product = "MetaVirtualMonitor", .serial = "0x00" };
    const state: State = .{
        .serial = 2,
        .monitors = &.{.{ .id = id, .modes = &.{.{ .id = "1920x1080@60.000", .width = 1920, .height = 1080, .refresh = 60, .preferred_scale = 1, .scales = &.{ 1, 1.5, 2 }, .props = &is_current }}, .props = &.{} }},
        .logical = &.{.{ .x = 0, .y = 0, .scale = 2, .transform = 0, .primary = true, .monitors = &.{id}, .props = &.{} }},
        .props = &.{.{ .key = "layout-mode", .value = try dbus.Variant.of(a, @as(u32, 1)) }},
    };
    const l = layoutOf(state);
    try testing.expectEqual(@as(usize, 1), l.len);
    try testing.expectEqualStrings("Meta-0", l.monitors[0].name());
    try testing.expect(l.monitors[0].physical.eql(.{ .x = 0, .y = 0, .w = 1920, .h = 1080 }));
    try testing.expect(l.monitors[0].logical.eql(.{ .x = 0, .y = 0, .w = 960, .h = 540 }));
}
