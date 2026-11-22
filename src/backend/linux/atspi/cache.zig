//! What a tree read learned of each element (US-086, US-088): its name,
//! its states and its children, kept until an event of that element says
//! it changed. A toolkit reports a new name, a new state and a new child
//! list of an element with an event whose source is that element
//! (property-change, state-changed, children-changed of the parent), so an
//! element without an event since its last read is not asked again: a
//! Chromium window read at 250 ms intervals while its page rewrites 20
//! texts at 20 Hz asks only for what changed. This is how at-spi2's own
//! client cache works. Two guards bound a missed event: an entry is read
//! again after `max_age_ns`, and a ring that went round empties the cache.
//! Rectangles are never kept: scrolling moves them without an event.

const std = @import("std");
const Events = @import("events.zig").Events;
const Allocator = std.mem.Allocator;

pub const max_age_ns = 2 * std.time.ns_per_s;
/// Bytes of names and children kept before the cache starts again.
const max_bytes = 4 << 20;

const Entry = struct {
    name_off: u32,
    name_len: u32,
    states: u64,
    kids_off: u32,
    kids_len: u32,
    at_ns: u64,
};

pub const Hit = struct { name: []const u8, states: u64, kids: []const u64 };

pub const Cache = struct {
    gpa: Allocator,
    map: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    names: std.ArrayList(u8) = .empty,
    kids: std.ArrayList(u64) = .empty,
    /// Position in the events ring up to which entries were dropped.
    seq: ?u64 = null,

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Cache) void {
        c.map.deinit(c.gpa);
        c.names.deinit(c.gpa);
        c.kids.deinit(c.gpa);
    }

    pub fn clear(c: *Cache) void {
        c.map.clearRetainingCapacity();
        c.names.clearRetainingCapacity();
        c.kids.clearRetainingCapacity();
    }

    /// Drops the entries of every element an event named since the last
    /// call. Called before a read sends anything.
    pub fn sync(c: *Cache, events: *Events) void {
        const from = c.seq orelse {
            c.clear();
            c.seq = events.total.load(.acquire);
            return;
        };
        c.seq = events.since(from, c, drop) orelse blk: {
            c.clear();
            break :blk events.total.load(.acquire);
        };
    }

    fn drop(c: *Cache, key: u64) void {
        _ = c.map.remove(key);
    }

    /// The entry of `key` read less than `max_age_ns` before `now`; its
    /// slices move at the next `put`.
    pub fn get(c: *const Cache, key: u64, now: u64) ?Hit {
        const e = c.map.get(key) orelse return null;
        if (now -% e.at_ns >= max_age_ns) return null;
        return .{
            .name = c.names.items[e.name_off..][0..e.name_len],
            .states = e.states,
            .kids = c.kids.items[e.kids_off..][0..e.kids_len],
        };
    }

    pub fn put(c: *Cache, key: u64, name: []const u8, states: u64, kids: []const u64, now: u64) void {
        if (c.names.items.len + name.len > max_bytes or (c.kids.items.len + kids.len) * 8 > max_bytes) c.clear();
        const name_off: u32 = @intCast(c.names.items.len);
        const kids_off: u32 = @intCast(c.kids.items.len);
        c.names.appendSlice(c.gpa, name) catch return c.clear();
        c.kids.appendSlice(c.gpa, kids) catch return c.clear();
        c.map.put(c.gpa, key, .{ .name_off = name_off, .name_len = @intCast(name.len), .states = states, .kids_off = kids_off, .kids_len = @intCast(kids.len), .at_ns = now }) catch c.clear();
    }
};

const testing = std.testing;

test "an entry lasts until an event names its element or it ages" {
    var events: Events = undefined;
    events.total = .init(0);
    events.ring = @splat(.init(0));
    var c: Cache = .init(testing.allocator);
    defer c.deinit();
    c.sync(&events);
    c.put(7, "Bouton", 3, &.{ 8, 9 }, 100);
    c.put(8, "Case", 1, &.{}, 100);
    const hit = c.get(7, 200).?;
    try testing.expectEqualStrings("Bouton", hit.name);
    try testing.expectEqualSlices(u64, &.{ 8, 9 }, hit.kids);
    try testing.expect(c.get(7, 100 + max_age_ns) == null);
    // An event of element 7: its entry goes, element 8's stays.
    events.ring[0].store(7, .release);
    events.total.store(1, .release);
    c.sync(&events);
    try testing.expect(c.get(7, 200) == null);
    try testing.expect(c.get(8, 200) != null);
    // The ring went round: nothing cached holds.
    events.total.store(1 + Events.ring_len, .release);
    c.sync(&events);
    try testing.expect(c.get(8, 200) == null);
}
