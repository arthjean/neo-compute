//! The A24 instrument of a build with test hooks (decision 0014, P12):
//! CountEvents and EventCounts of org.neocompute.Shell1.Test, and the
//! tally of what each listening point of the extension saw. An entry's
//! kind is `type@point`, `type` with `-derived` for an event Clutter made
//! from another, or `error@point` for a point that could not listen.

const std = @import("std");
const dbus = @import("../wire/dbus.zig");
const shell = @import("shell.zig");
const Allocator = std.mem.Allocator;

const test_iface = dbus.ifaces.org_neocompute_Shell1_Test;

pub const Point = enum { @"filter-any", @"filter-stage", captured };

pub const Entry = struct { name: []const u8, node: []const u8, kind: []const u8, physical: bool, count: u32 };

/// What one point saw, the events of the devices `ours` names apart.
pub const Tally = struct {
    motion: u32 = 0,
    key: u32 = 0,
    derived: u32 = 0,
    other: u32 = 0,
    physical: u32 = 0,
    injected: u32 = 0,
    ours_motion: u32 = 0,
    ours_key: u32 = 0,
    /// An event of one of `ours` classified injected.
    ours_injected: u32 = 0,
    /// The message of a point that could not listen.
    failed: ?[]const u8 = null,

    pub fn events(t: Tally) u32 {
        return t.motion + t.key + t.other;
    }
};

pub fn countEvents(a: Allocator, p: shell.Peer, on: bool) dbus.Error!void {
    _ = try p.c.callTyped(a, p.dest, shell.object_path, test_iface.CountEvents, .{on}, struct {}, 1000);
}

pub fn eventCounts(a: Allocator, p: shell.Peer) dbus.Error![]const Entry {
    return (try p.c.callTyped(a, p.dest, shell.object_path, test_iface.EventCounts, .{}, struct { []const Entry }, 1000))[0];
}

/// The tally of each point; `ours` tells the probe's own devices.
pub fn tally(list: []const Entry, ours: *const fn ([]const u8) bool) std.EnumArray(Point, Tally) {
    var out: std.EnumArray(Point, Tally) = .initFill(.{});
    for (list) |e| {
        const at = std.mem.lastIndexOfScalar(u8, e.kind, '@') orelse continue;
        const point = std.meta.stringToEnum(Point, e.kind[at + 1 ..]) orelse continue;
        const t = out.getPtr(point);
        const kind = e.kind[0..at];
        if (std.mem.eql(u8, kind, "error")) {
            t.failed = e.name;
            continue;
        }
        if (std.mem.endsWith(u8, kind, "-derived")) {
            t.derived += e.count;
            continue;
        }
        if (std.mem.eql(u8, kind, "motion")) t.motion += e.count else if (std.mem.eql(u8, kind, "key")) t.key += e.count else t.other += e.count;
        if (e.physical) t.physical += e.count else t.injected += e.count;
        if (ours(e.name)) {
            if (!e.physical) t.ours_injected += e.count;
            if (std.mem.eql(u8, kind, "motion")) t.ours_motion += e.count;
            if (std.mem.eql(u8, kind, "key")) t.ours_key += e.count;
        }
    }
    return out;
}

fn none(_: []const u8) bool {
    return false;
}

fn mouse(name: []const u8) bool {
    return std.mem.eql(u8, name, "m");
}

test "each point is tallied apart, derived events and failures aside" {
    const list = [_]Entry{
        .{ .name = "v", .node = "", .kind = "motion@filter-any", .physical = false, .count = 20 },
        .{ .name = "v", .node = "", .kind = "key-derived@filter-any", .physical = false, .count = 6 },
        .{ .name = "m", .node = "/dev/input/event30", .kind = "motion@captured", .physical = true, .count = 3 },
        .{ .name = "boom", .node = "", .kind = "error@filter-stage", .physical = false, .count = 1 },
    };
    const t = tally(&list, &mouse);
    try std.testing.expectEqual(@as(u32, 20), t.get(.@"filter-any").injected);
    try std.testing.expectEqual(@as(u32, 6), t.get(.@"filter-any").derived);
    try std.testing.expectEqual(@as(u32, 3), t.get(.captured).ours_motion);
    try std.testing.expectEqualStrings("boom", t.get(.@"filter-stage").failed.?);
    _ = tally(&list, &none);
}
