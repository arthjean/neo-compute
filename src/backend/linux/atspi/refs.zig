//! Element keys of the AT-SPI backend (US-086). An element is the unique
//! bus name of its application plus its object path; its key is their
//! hash, and the table keeps what an action needs to find it again
//! without reading the tree: the owner's pid (each use checks it still
//! owns the name), its parent, its role and interfaces, the scroll bars of
//! a scroll pane and the nearest ancestor that clips it.

const std = @import("std");
const roles = @import("roles.zig");
const Allocator = std.mem.Allocator;

pub const Ref = struct {
    name: []const u8,
    path: []const u8,

    pub fn key(r: Ref) u64 {
        var h: std.hash.Wyhash = .init(0x61747370);
        h.update(r.name);
        h.update(&.{0});
        h.update(r.path);
        return h.final();
    }

    pub fn eql(a: Ref, b: Ref) bool {
        return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.path, b.path);
    }
};

/// What the table knows of an element, its strings in the table's pool.
pub const Info = struct {
    pid: u32,
    role: u32 = 0,
    ifs: roles.Interfaces = .{},
    /// Key of the parent, 0 for a root.
    parent: u64 = 0,
    /// Index among the parent's children.
    index: i32 = -1,
    /// Key of the nearest scroll pane or viewport above, 0 for none.
    clip: u64 = 0,
    /// A scroll pane's scroll bars (keys), 0 for none.
    vbar: u64 = 0,
    hbar: u64 = 0,
    /// Key of the nearest combo box above, 0 for none.
    combo: u64 = 0,
    /// Toolkit of the application.
    toolkit: Toolkit = .other,
};

pub const Toolkit = enum { gtk, qt, chromium, other };

pub fn toolkitOf(name: []const u8) Toolkit {
    var buf: [16]u8 = undefined;
    const n = @min(name.len, buf.len);
    const low = std.ascii.lowerString(buf[0..n], name[0..n]);
    if (std.mem.startsWith(u8, low, "gtk")) return .gtk;
    if (std.mem.startsWith(u8, low, "qt")) return .qt;
    if (std.mem.startsWith(u8, low, "chromium")) return .chromium;
    return .other;
}

const Slot = struct { off: u32, name_len: u16, path_len: u16, info: Info };

/// Keys to elements. The pool is cleared past `max_pool` bytes: the ids
/// of earlier trees then answer "introuvable", and the next tree gives
/// new ones.
pub const Table = struct {
    gpa: Allocator,
    map: std.AutoHashMapUnmanaged(u64, Slot) = .empty,
    pool: std.ArrayList(u8) = .empty,

    pub const max_pool = 8 << 20;

    pub fn init(gpa: Allocator) Table {
        return .{ .gpa = gpa };
    }

    pub fn deinit(t: *Table) void {
        t.map.deinit(t.gpa);
        t.pool.deinit(t.gpa);
    }

    /// Records `r` with `with`; its key. A known element keeps its strings
    /// and takes the new info.
    pub fn put(t: *Table, r: Ref, with: Info) Allocator.Error!u64 {
        const k = r.key();
        if (t.map.getPtr(k)) |s| {
            s.info = with;
            return k;
        }
        if (r.name.len > std.math.maxInt(u16) or r.path.len > std.math.maxInt(u16)) return error.OutOfMemory;
        if (t.pool.items.len + r.name.len + r.path.len > max_pool) {
            t.map.clearRetainingCapacity();
            t.pool.clearRetainingCapacity();
        }
        const off: u32 = @intCast(t.pool.items.len);
        try t.pool.appendSlice(t.gpa, r.name);
        try t.pool.appendSlice(t.gpa, r.path);
        try t.map.put(t.gpa, k, .{ .off = off, .name_len = @intCast(r.name.len), .path_len = @intCast(r.path.len), .info = with });
        return k;
    }

    pub const Found = struct { ref: Ref, info: Info };

    /// The element of `key`, its strings copied into `arena`: the pool may
    /// move at the next `put`.
    pub fn get(t: *const Table, arena: Allocator, key: u64) ?Found {
        const s = t.map.get(key) orelse return null;
        const name = arena.dupe(u8, t.pool.items[s.off..][0..s.name_len]) catch return null;
        const path = arena.dupe(u8, t.pool.items[s.off + s.name_len ..][0..s.path_len]) catch return null;
        return .{ .ref = .{ .name = name, .path = path }, .info = s.info };
    }

    pub fn info(t: *const Table, key: u64) ?Info {
        return if (t.map.get(key)) |s| s.info else null;
    }
};

const testing = std.testing;

test "a key names its bus name and path, and gives them back with the owner's pid" {
    var t: Table = .init(testing.allocator);
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a: Ref = .{ .name = ":1.5", .path = "/org/a11y/atspi/accessible/12" };
    const b: Ref = .{ .name = ":1.6", .path = "/org/a11y/atspi/accessible/12" };
    const ka = try t.put(a, .{ .pid = 42, .role = 43 });
    const kb = try t.put(b, .{ .pid = 43 });
    try testing.expect(ka != kb);
    const got = t.get(arena.allocator(), ka).?;
    try testing.expect(got.ref.eql(a));
    try testing.expectEqual(@as(u32, 42), got.info.pid);
    // Seen again: same key, new info, no new strings.
    const used = t.pool.items.len;
    try testing.expectEqual(ka, try t.put(a, .{ .pid = 42, .role = 7 }));
    try testing.expectEqual(used, t.pool.items.len);
    try testing.expectEqual(@as(u32, 7), t.info(ka).?.role);
    try testing.expect(t.get(arena.allocator(), 1) == null);
}

test "toolkit names of GTK, Qt and Chromium" {
    try testing.expectEqual(Toolkit.gtk, toolkitOf("GTK"));
    try testing.expectEqual(Toolkit.gtk, toolkitOf("gtk"));
    try testing.expectEqual(Toolkit.qt, toolkitOf("Qt"));
    try testing.expectEqual(Toolkit.chromium, toolkitOf("Chromium"));
    try testing.expectEqual(Toolkit.other, toolkitOf("clutter"));
}
