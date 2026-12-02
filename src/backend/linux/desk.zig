//! The desktop of the session's family, as the Linux backend reads it:
//! GNOME through the neo-compute extension (US-084), KDE through the
//! persistent KWin script (US-106), wlroots through foreign-toplevel and
//! sway's IPC (US-111). All give windows as `shell.Window`,
//! their frames in logical pixels, and the displays as a layout that
//! converts them to the core's physical pixels.

const std = @import("std");
const core = @import("core");
const display = core.display;
const shell = @import("gnome/shell.zig");
const displays_mod = @import("gnome/displays.zig");
const gnome = @import("gnome/desktop.zig");
const kde = @import("kde/desktop.zig");
const wlroots = @import("wlroots/desktop.zig");
const handles = @import("handles.zig");
const Allocator = std.mem.Allocator;
const Rect = display.Rect;

pub const Set = union(enum) { ok: shell.Box, closed, failed };

pub const Desk = union(enum) {
    gnome: *gnome.Desktop,
    kde: *kde.Desktop,
    wlroots: *wlroots.Desktop,

    pub fn windows(d: Desk, a: Allocator) ?[]const shell.Window {
        return switch (d) {
            inline else => |x| x.windows(a),
        };
    }

    pub fn physical(d: Desk, b: shell.Box) Rect {
        return switch (d) {
            inline else => |x| x.physical(b),
        };
    }

    pub fn logical(d: Desk, r: Rect) shell.Box {
        return switch (d) {
            inline else => |x| x.logical(r),
        };
    }

    pub fn activate(d: Desk, id: u64) ?bool {
        return switch (d) {
            inline else => |x| x.activate(id),
        };
    }

    pub fn close(d: Desk, id: u64) ?bool {
        return switch (d) {
            inline else => |x| x.close(id),
        };
    }

    pub fn place(d: Desk, id: u64, frame: shell.Box) Set {
        return switch (d) {
            inline else => |x| switch (x.place(id, frame)) {
                .ok => |b| .{ .ok = b },
                .closed => .closed,
                .failed => .failed,
            },
        };
    }

    pub fn setState(d: Desk, id: u64, state: []const u8) Set {
        return switch (d) {
            inline else => |x| switch (x.setState(id, state)) {
                .ok => |b| .{ .ok = b },
                .closed => .closed,
                .failed => .failed,
            },
        };
    }

    pub fn pointerLogical(d: Desk) ?[2]f32 {
        return switch (d) {
            inline else => |x| x.pointerLogical(),
        };
    }

    pub fn pointerPhysical(d: Desk) ?[2]i32 {
        return switch (d) {
            inline else => |x| x.pointerPhysical(),
        };
    }

    pub fn toLogical(d: Desk, p: [2]i32) ?[2]f32 {
        return switch (d) {
            inline else => |x| x.toLogical(p),
        };
    }

    pub fn displays(d: Desk) ?[]const display.Display {
        return switch (d) {
            inline else => |x| x.displays(),
        };
    }

    pub fn displayInfo(d: Desk, index: usize) display.DisplayInfo {
        return switch (d) {
            inline else => |x| x.displayInfo(index),
        };
    }

    pub fn currentLayout(d: Desk) ?*const displays_mod.Layout {
        return switch (d) {
            inline else => |x| x.currentLayout(),
        };
    }

    /// The text of a window's id in the session's handle table (D7).
    pub fn idText(d: Desk, buf: []u8, id: u64) []const u8 {
        return switch (d) {
            .gnome => gnome.idText(buf, id),
            .kde => std.fmt.bufPrint(buf, "kwin:{d}", .{id}) catch unreachable,
            .wlroots => std.fmt.bufPrint(buf, "wlr:{d}", .{id}) catch unreachable,
        };
    }
};

/// The window id behind an id text of either family.
pub fn idOf(text: []const u8) ?u64 {
    if (gnome.idOf(text)) |id| return id;
    if (std.mem.startsWith(u8, text, "wlr:")) return std.fmt.parseInt(u64, text["wlr:".len..], 10) catch null;
    if (!std.mem.startsWith(u8, text, "kwin:")) return null;
    return std.fmt.parseInt(u64, text["kwin:".len..], 10) catch null;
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

test "id texts of both families go both ways" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(?u64, 7), idOf("kwin:7"));
    try std.testing.expectEqual(@as(?u64, 12345678901234), idOf("wlr:12345678901234"));
    try std.testing.expectEqual(@as(?u64, 9), idOf(gnome.idText(&buf, 9)));
    try std.testing.expectEqual(@as(?u64, null), idOf("other:1"));
}
