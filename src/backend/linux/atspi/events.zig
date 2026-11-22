//! AT-SPI change events (US-088). A connection of its own registers
//! `object:` and `window:` once with the registry (Registry.RegisterEvent)
//! and a thread counts, per application, the signals it receives: one
//! registered type is enough for GTK, Qt and Chromium to emit all of them
//! (audit 5.2). `windowEvents` reads the counter of a window's application.
//! The server writes no setting itself: at-spi2-core writes
//! `toolkit-accessibility` when a listener registers (D13, FR-54).
//!
//! The thread also writes the element key (`refs.Ref.key`) of each event's
//! source into a ring: the tree reader drops what it cached of those
//! elements (`access.zig`, `Cache`).

const std = @import("std");
const dbus = @import("../wire/dbus.zig");
const refs = @import("refs.zig");
const sock = @import("../wire/sock.zig");
const Allocator = std.mem.Allocator;

const registry = dbus.ifaces.org_a11y_atspi_Registry;
const object = dbus.ifaces.org_a11y_atspi_Event_Object;

pub const registry_name = "org.a11y.atspi.Registry";
pub const registry_path = "/org/a11y/atspi/registry";

/// Applications counted at once; past it the oldest slot is reused.
const max_apps = 128;
/// How long the thread waits for a signal before it looks at `stop`.
const poll_ms = 50;

/// One application's counter. Only the thread writes; readers load the
/// hash then the count, and a slot reused meanwhile only makes a counter
/// change, which calls for one more read of the tree.
const Slot = struct {
    hash: std.atomic.Value(u64) = .init(0),
    count: std.atomic.Value(u64) = .init(0),
    used: u64 = 0,
};

pub const Events = struct {
    gpa: Allocator,
    bus: dbus.Connection,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    slots: [max_apps]Slot = @splat(.{}),
    tick: u64 = 0,
    /// Signals counted since start, all applications.
    total: std.atomic.Value(u64) = .init(0),
    /// Keys of the last `ring_len` sources; `total` counts what was written.
    ring: [ring_len]std.atomic.Value(u64) = @splat(.init(0)),

    pub const ring_len = 4096;

    /// Connects to the accessibility bus at `address`, registers the two
    /// event types and starts the counting thread. The object must not
    /// move afterwards.
    pub fn start(e: *Events, gpa: Allocator, address: []const u8) dbus.Error!void {
        e.* = .{ .gpa = gpa, .bus = try dbus.Connection.open(gpa, address, 1000) };
        errdefer e.bus.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try e.bus.addMatch(a, "type='signal',interface='org.a11y.atspi.Event.Object'", 1000);
        try e.bus.addMatch(a, "type='signal',interface='org.a11y.atspi.Event.Window'", 1000);
        for ([_][]const u8{ "object:", "window:" }) |kind| {
            _ = try e.bus.callTyped(a, registry_name, registry_path, registry.RegisterEvent, .{ kind, @as([]const []const u8, &.{}), @as([]const u8, "") }, struct {}, 1000);
        }
        e.thread = std.Thread.spawn(.{}, run, .{e}) catch return error.OutOfMemory;
    }

    pub fn deinit(e: *Events) void {
        e.stop.store(true, .release);
        if (e.thread) |t| t.join();
        e.bus.deinit();
    }

    fn run(e: *Events) void {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        while (!e.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const m = (e.bus.next(arena.allocator(), poll_ms) catch return) orelse continue;
            if (m.header.kind != .signal) continue;
            const iface = m.header.interface orelse continue;
            if (!std.mem.startsWith(u8, iface, "org.a11y.atspi.Event.")) continue;
            const sender = m.header.sender orelse continue;
            if (m.header.path) |path| {
                const at = e.total.load(.monotonic);
                e.ring[at % ring_len].store((refs.Ref{ .name = sender, .path = path }).key(), .release);
            }
            e.count(sender);
        }
    }

    fn count(e: *Events, sender: []const u8) void {
        const h = std.hash.Wyhash.hash(0, sender) | 1;
        e.tick += 1;
        _ = e.total.fetchAdd(1, .release);
        var oldest: usize = 0;
        for (&e.slots, 0..) |*s, i| {
            if (s.hash.load(.acquire) == h) {
                _ = s.count.fetchAdd(1, .release);
                s.used = e.tick;
                return;
            }
            if (s.used < e.slots[oldest].used) oldest = i;
        }
        const s = &e.slots[oldest];
        s.hash.store(0, .release);
        s.count.store(1, .release);
        s.used = e.tick;
        s.hash.store(h, .release);
    }

    /// Calls `f(ctx, key)` for each source written since `from`, and gives
    /// the new position; null when the ring went round since: everything
    /// cached is then stale.
    pub fn since(e: *Events, from: u64, ctx: anytype, comptime f: fn (@TypeOf(ctx), u64) void) ?u64 {
        const to = e.total.load(.acquire);
        if (to - from > ring_len / 2) return null;
        var i = from;
        while (i < to) : (i += 1) f(ctx, e.ring[i % ring_len].load(.acquire));
        // Overwritten while read: the keys read may be newer ones.
        if (e.total.load(.acquire) - from > ring_len / 2) return null;
        return to;
    }

    /// The change counter of the application that owns `name` on the
    /// accessibility bus: it grows with each event it sends.
    pub fn counter(e: *Events, name: []const u8) u64 {
        const h = std.hash.Wyhash.hash(0, name) | 1;
        for (&e.slots) |*s| if (s.hash.load(.acquire) == h) return s.count.load(.acquire);
        return 0;
    }
};

test {
    _ = object;
}
