//! A reader of GVDB files, GLib's on-disk hash tables (US-082): the dconf
//! databases (`$XDG_CONFIG_HOME/dconf/user`, `/etc/dconf/db/<name>`) and
//! the compiled GSettings schemas (`gschemas.compiled`). dconf has no read
//! method on the bus: its clients read these files themselves, and so does
//! `neo-compute setup`.
//!
//! Layout (little endian): an 8-byte signature `GVariant`, a version, an
//! options word, then the root pointer (start, end). A table at a pointer
//! holds a bloom word count, a bucket count, the bloom words, the buckets,
//! then 24-byte items: hash, parent item, key start, key size, type, a
//! spare byte, and a value pointer. A key is its parents' keys then its
//! own; type `v` holds a GVariant `v`, type `H` a nested table.

const std = @import("std");

pub const Error = error{Malformed};

const no_parent = 0xffff_ffff;
const item_size = 24;

pub const Table = struct {
    file: []const u8,
    items: []const u8,

    fn u32At(bytes: []const u8, pos: usize) Error!u32 {
        if (pos + 4 > bytes.len) return error.Malformed;
        return std.mem.readInt(u32, bytes[pos..][0..4], .little);
    }

    fn at(file: []const u8, start: u32, end: u32) Error!Table {
        if (start > end or end > file.len or end - start < 8) return error.Malformed;
        const bloom = (try u32At(file, start)) & ((1 << 27) - 1);
        const buckets = try u32At(file, start + 4);
        const items_start = @as(u64, start) + 8 + 4 * @as(u64, bloom) + 4 * @as(u64, buckets);
        if (items_start > end) return error.Malformed;
        const items = file[@intCast(items_start)..end];
        if (items.len % item_size != 0) return error.Malformed;
        return .{ .file = file, .items = items };
    }

    /// The root table of a GVDB file.
    pub fn open(file: []const u8) Error!Table {
        if (file.len < 24 or !std.mem.eql(u8, file[0..8], "GVariant")) return error.Malformed;
        return at(file, try u32At(file, 16), try u32At(file, 20));
    }

    fn count(t: Table) usize {
        return t.items.len / item_size;
    }

    fn keyOf(t: Table, i: usize) Error![]const u8 {
        const base = i * item_size;
        const start = try u32At(t.items, base + 8);
        const size = std.mem.readInt(u16, t.items[base + 12 ..][0..2], .little);
        if (@as(u64, start) + size > t.file.len) return error.Malformed;
        return t.file[start..][0..size];
    }

    /// Whether item `i`'s whole key is `key`: its own key ends it, its
    /// parents' keys come before.
    fn matches(t: Table, i: usize, key: []const u8) Error!bool {
        var rest = key;
        var item = i;
        var depth: usize = 0;
        while (true) : (depth += 1) {
            if (depth > t.count()) return error.Malformed;
            const own = try t.keyOf(item);
            if (!std.mem.endsWith(u8, rest, own)) return false;
            rest = rest[0 .. rest.len - own.len];
            const parent = try u32At(t.items, item * item_size + 4);
            if (parent == no_parent) return rest.len == 0;
            if (parent >= t.count()) return error.Malformed;
            item = parent;
        }
    }

    pub const Entry = struct { kind: u8, start: u32, end: u32 };

    /// The entry named `key`, or null.
    pub fn find(t: Table, key: []const u8) Error!?Entry {
        for (0..t.count()) |i| {
            if (!try t.matches(i, key)) continue;
            const base = i * item_size;
            const e: Entry = .{ .kind = t.items[base + 14], .start = try u32At(t.items, base + 16), .end = try u32At(t.items, base + 20) };
            if (e.start > e.end or e.end > t.file.len) return error.Malformed;
            return e;
        }
        return null;
    }

    /// The bytes of the `v` named `key`, or null.
    pub fn variant(t: Table, key: []const u8) Error!?[]const u8 {
        const e = try t.find(key) orelse return null;
        if (e.kind != 'v') return error.Malformed;
        return t.file[e.start..e.end];
    }

    /// The nested table named `key`, or null.
    pub fn table(t: Table, key: []const u8) Error!?Table {
        const e = try t.find(key) orelse return null;
        if (e.kind != 'H') return error.Malformed;
        return try at(t.file, e.start, e.end);
    }
};

const testing = std.testing;
const gvariant = @import("gvariant.zig");

/// A GVDB file of one table with two keys under a common parent, as dconf
/// writes them: `/a/` (no value), `/a/x` = `as ['p', 'qr']`, `/a/y` = `b true`.
fn fixture(buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const value_x = [_]u8{ 'p', 0, 'q', 'r', 0, 2, 5, 0, 'a', 's' };
    const value_y = [_]u8{ 1, 0, 'b' };
    // Header (24) | table header 8, no bloom, 1 bucket (4) | 3 items (72) | keys | values.
    const items_start = 24 + 8 + 4;
    const keys_start = items_start + 3 * item_size;
    const k0 = keys_start;
    const k1 = k0 + 3; // "/a/"
    const k2 = k1 + 1; // "x"
    const v1 = k2 + 1; // "y"
    const v2 = v1 + value_x.len;
    const end = v2 + value_y.len;
    w.writeAll("GVariant") catch unreachable;
    for ([_]u32{ 0, 0, 24, items_start + 3 * item_size, 0, 1, 0 }) |x| w.writeInt(u32, x, .little) catch unreachable;
    const Item = struct { parent: u32, key: u32, size: u16, kind: u8, start: u32, end: u32 };
    const items = [_]Item{
        .{ .parent = no_parent, .key = k0, .size = 3, .kind = 'L', .start = 0, .end = 0 },
        .{ .parent = 0, .key = k1, .size = 1, .kind = 'v', .start = v1, .end = v2 },
        .{ .parent = 0, .key = k2, .size = 1, .kind = 'v', .start = v2, .end = end },
    };
    for (items) |it| {
        w.writeInt(u32, 0, .little) catch unreachable;
        w.writeInt(u32, it.parent, .little) catch unreachable;
        w.writeInt(u32, it.key, .little) catch unreachable;
        w.writeInt(u16, it.size, .little) catch unreachable;
        w.writeByte(it.kind) catch unreachable;
        w.writeByte(0) catch unreachable;
        w.writeInt(u32, it.start, .little) catch unreachable;
        w.writeInt(u32, it.end, .little) catch unreachable;
    }
    w.writeAll("/a/xy") catch unreachable;
    w.writeAll(&value_x) catch unreachable;
    w.writeAll(&value_y) catch unreachable;
    return w.buffered();
}

test "keys under a parent, their values, a missing key and a truncated file" {
    var buf: [256]u8 = undefined;
    const file = fixture(&buf);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try Table.open(file);
    const x = try gvariant.value(arena.allocator(), try gvariant.unbox((try t.variant("/a/x")).?));
    try testing.expectEqualStrings("qr", x.strings[1]);
    const y = try gvariant.value(arena.allocator(), try gvariant.unbox((try t.variant("/a/y")).?));
    try testing.expect(y.boolean);
    try testing.expect(try t.variant("/a/z") == null);
    try testing.expect(try t.variant("x") == null);
    for (0..file.len) |n| _ = Table.open(file[0..n]) catch continue;
}

test "the compiled schemas of this machine give the defaults of org.gnome.shell" {
    const io = testing.io;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, "/usr/share/glib-2.0/schemas/gschemas.compiled", testing.allocator, .limited(64 << 20)) catch return error.SkipZigTest;
    defer testing.allocator.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const shell = (try (try Table.open(bytes)).table("org.gnome.shell")) orelse return error.SkipZigTest;
    const disabled = try gvariant.value(arena.allocator(), try gvariant.unbox((try shell.variant("disable-user-extensions")).?));
    try testing.expect(!disabled.boolean);
    _ = try gvariant.value(arena.allocator(), try gvariant.unbox((try shell.variant("enabled-extensions")).?));
}
