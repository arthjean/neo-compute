//! Accessibility through AT-SPI (EP-023, chantier L6): the trees of
//! GTK, Qt and Chromium applications read without input, their elements
//! acted on with a verdict, their change events counted and their password
//! fields located. AT-SPI replaces UI Automation without changing the
//! core's model (PRD, overview 2): the core owns the loops and the
//! verdicts, this file gives the primitives.
//!
//! - One connection to the accessibility bus (`org.a11y.Bus.GetAddress`)
//!   for calls, and one for events (events.zig).
//! - A window's root is the AT-SPI object Mutter names
//!   (`a11y-dbus-name`, `a11y-object-path`, given by the extension), else
//!   the frame of the window's process whose name is the window's title.
//! - A snapshot reads `Cache.GetItems` when its answer holds the whole
//!   subtree, else the tree level by level with every call of a level in
//!   flight; rectangles and values are read in flight after. Every call
//!   carries a 200 ms deadline: a stopped application leaves a partial tree.
//! - Under Wayland no toolkit gives screen coordinates (audit 5.2): an
//!   element's screen rectangle is the window's origin plus its `WINDOW`
//!   coordinates (A32). GTK 4 counts them from the frame, Chromium from
//!   its buffer, client-side shadow included: the origin is the buffer's
//!   when the root's extents have the buffer's size (`fromBuffer`).
//! - The text of a password field (role 40) is never read, not even its
//!   length, and its `Peek` action is never called (FR-09, FR-60).

const std = @import("std");
const core = @import("core");
const uitree = core.uitree;
const display = core.display;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const roles = @import("roles.zig");
const refs = @import("refs.zig");
const Events = @import("events.zig").Events;
const cache_mod = @import("cache.zig");
const Allocator = std.mem.Allocator;
const Rect = display.Rect;
const Ref = refs.Ref;

const a11y_bus = dbus.ifaces.org_a11y_Bus;
const accessible = dbus.ifaces.org_a11y_atspi_Accessible;
const application = dbus.ifaces.org_a11y_atspi_Application;
const cache = dbus.ifaces.org_a11y_atspi_Cache;
const component = dbus.ifaces.org_a11y_atspi_Component;
const action = dbus.ifaces.org_a11y_atspi_Action;
const editable = dbus.ifaces.org_a11y_atspi_EditableText;
const text_iface = dbus.ifaces.org_a11y_atspi_Text;
const value_iface = dbus.ifaces.org_a11y_atspi_Value;
const selection = dbus.ifaces.org_a11y_atspi_Selection;
const bus_iface = dbus.ifaces.org_freedesktop_DBus;

pub const root_path = "/org/a11y/atspi/accessible/root";
pub const cache_path = "/org/a11y/atspi/cache";
pub const registry_name = "org.a11y.atspi.Registry";

/// The deadline of every call to an application (US-086): Gio keeps it to
/// the millisecond (200 ms give 200.3 ms, audit 5.2).
pub const call_ms = 200;
/// An action call: GTK 4 answers before its 251 ms press animation.
const act_ms = 1000;
/// Bounds of one read.
const max_nodes = 6000;
const max_depth = 64;
const max_text = 4000;
const max_actions = 24;
/// AtspiCoordType WINDOW, AtspiScrollType ANYWHERE.
const coord_window: u32 = 1;
const scroll_anywhere: u32 = 6;

pub const absent_text = "Bus d'accessibilité AT-SPI introuvable : installe at-spi2-core et relance la session graphique. Utilise window_list en attendant.";
/// What a round waits once an earlier round of the same read passed its
/// deadline.
const stalled_ms = 10;

pub const peek_text = "Action Peek refusée : elle affiche le mot de passe en clair.";

/// A window of the compositor, in its logical stage coordinates.
pub const Win = struct {
    handle: u64,
    pid: u32,
    title: []const u8,
    frame: Rect,
    /// The client's whole surface, client-side shadow included; the
    /// frame when the compositor gives none.
    buffer: ?Rect = null,
    a11y_name: []const u8 = "",
    a11y_path: []const u8 = "",

    pub fn place(w: Win) Place {
        return .{ .frame = w.frame, .buffer = w.buffer orelse w.frame };
    }
};

/// Where a window lies: its frame, and its buffer, which a client that
/// draws its own decorations extends by its shadow.
pub const Place = struct {
    frame: Rect,
    buffer: Rect,

    pub fn of(frame: Rect) Place {
        return .{ .frame = frame, .buffer = frame };
    }
};

/// Whether a window's `WINDOW` coordinates start at its buffer rather than
/// its frame: its root's extents have the buffer's size, not the frame's.
/// Chromium counts its client-side shadow (12 by 10 px on GNOME at scale
/// 1.5: the eval canary's masks sat that far off its fields); GTK 4 does
/// not (A32).
fn fromBuffer(root: Rect, p: Place) bool {
    const near = struct {
        fn f(a: i32, b: i32) bool {
            return @abs(a - b) <= 2;
        }
    }.f;
    if (near(p.frame.w, p.buffer.w) and near(p.frame.h, p.buffer.h)) return false;
    return near(root.w, p.buffer.w) and near(root.h, p.buffer.h);
}

/// Logical stage rectangles to the core's physical pixels.
pub const Space = struct {
    ctx: ?*const anyopaque = null,
    convert: ?*const fn (?*const anyopaque, Rect) Rect = null,

    pub fn rect(s: Space, r: Rect) Rect {
        return if (s.convert) |f| f(s.ctx, r) else r;
    }
};

/// How a window was linked to its AT-SPI root (A33).
pub const LinkedBy = enum { mutter, title };

/// The root of a window, or why there is none.
pub const Link = union(enum) {
    ok: struct { ref: Ref, by: LinkedBy },
    /// No frame of the process carries the title.
    none,
    /// Two frames or more carry it (US-086).
    ambiguous: []const u8,
    failed: []const u8,
};

const App = struct {
    hash: u64 = 0,
    toolkit: refs.Toolkit = .other,
    no_cache: bool = false,
    pid: u32 = 0,
    /// Its `WINDOW` coordinates start at the buffer (`fromBuffer`), as
    /// the last read of one of its windows found.
    from_buffer: bool = false,
};
const max_apps = 64;

pub const Access = struct {
    gpa: Allocator,
    bus: dbus.Connection,
    events: *Events,
    table: refs.Table,
    /// Names, states and children of the elements read, until an event.
    cache: cache_mod.Cache,
    /// Window handle to the key of its root, kept while its pid owns it.
    links: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    apps: [max_apps]App = @splat(.{}),
    app_next: usize = 0,
    /// Password fields of the last scan (`scan`), physical.
    secrets: [64]Rect = undefined,
    secret_count: usize = 0,
    scan_state: display.SecretScan = .failed,

    /// Connects to the accessibility bus of the session `env` names and
    /// registers for events (US-088). Null with `why` when the bus or its
    /// launcher is absent.
    pub fn open(gpa: Allocator, env: *const std.process.Environ.Map, why: *[]const u8) ?*Access {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var session = dbus.Connection.session(gpa, env, 1000) catch {
            why.* = absent_text;
            return null;
        };
        defer session.deinit();
        const address = (session.callTyped(arena.allocator(), "org.a11y.Bus", "/org/a11y/bus", a11y_bus.GetAddress, .{}, struct { []const u8 }, 1000) catch {
            why.* = absent_text;
            return null;
        })[0];
        const self = gpa.create(Access) catch return null;
        const events = gpa.create(Events) catch {
            gpa.destroy(self);
            return null;
        };
        self.* = .{ .gpa = gpa, .bus = dbus.Connection.open(gpa, address, 1000) catch {
            gpa.destroy(events);
            gpa.destroy(self);
            why.* = absent_text;
            return null;
        }, .events = events, .table = .init(gpa), .cache = .init(gpa) };
        events.start(gpa, address) catch {
            self.bus.deinit();
            gpa.destroy(events);
            gpa.destroy(self);
            why.* = absent_text;
            return null;
        };
        return self;
    }

    pub fn close(self: *Access) void {
        self.events.deinit();
        self.gpa.destroy(self.events);
        self.bus.deinit();
        self.table.deinit();
        self.cache.deinit();
        self.links.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    // ------------------------------------------------------------ applications

    fn appOf(self: *Access, name: []const u8) *App {
        const h = std.hash.Wyhash.hash(0, name) | 1;
        for (&self.apps) |*a| if (a.hash == h) return a;
        const a = &self.apps[self.app_next];
        self.app_next = (self.app_next + 1) % max_apps;
        a.* = .{ .hash = h };
        return a;
    }

    /// The logical origin of the `WINDOW` coordinates of `name`'s elements.
    fn originOf(self: *Access, name: []const u8, p: Place) Rect {
        return if (self.appOf(name).from_buffer) p.buffer else p.frame;
    }

    /// The toolkit of the application `name`, read once.
    fn toolkit(self: *Access, arena: Allocator, name: []const u8) refs.Toolkit {
        const a = self.appOf(name);
        if (a.pid != 0) return a.toolkit;
        var b: dbus.Batch = .init(&self.bus, arena);
        const t = b.addGet(name, root_path, application.ToolkitName) catch return .other;
        const p = b.add("org.freedesktop.DBus", "/org/freedesktop/DBus", bus_iface.GetConnectionUnixProcessID, .{name}) catch return .other;
        _ = b.wait(call_ms) catch return .other;
        a.toolkit = if (b.getProp(t, []const u8)) |s| refs.toolkitOf(s) else .other;
        a.pid = if (b.get(p, struct { u32 })) |r| r[0] else 1;
        return a.toolkit;
    }

    /// The change counter of the application behind `win` (US-088).
    pub fn counter(self: *Access, arena: Allocator, win: Win) ?u64 {
        const root = switch (self.link(arena, win)) {
            .ok => |l| l.ref,
            else => return null,
        };
        return self.events.counter(root.name);
    }

    /// The change counter of a window linked before, without a call: a
    /// wait reads it every 20 ms (US-088). Null for a window not linked yet.
    pub fn linkedCounter(self: *Access, handle: u64) ?u64 {
        const key = self.links.get(handle) orelse return null;
        const s = self.table.map.get(key) orelse return null;
        return self.events.counter(self.table.pool.items[s.off..][0..s.name_len]);
    }

    // ------------------------------------------------------------ links

    /// The AT-SPI root of `win` (US-086, A33): the object Mutter names,
    /// else the one frame of its process titled as the window.
    pub fn link(self: *Access, arena: Allocator, win: Win) Link {
        if (win.a11y_name.len > 0 and win.a11y_path.len > 0 and !std.mem.eql(u8, win.a11y_path, "/org/a11y/atspi/null")) {
            const ref: Ref = .{ .name = win.a11y_name, .path = win.a11y_path };
            if (self.table.info(ref.key()) == null) _ = self.table.put(ref, .{ .pid = win.pid, .role = roles.frame }) catch {};
            self.links.put(self.gpa, win.handle, ref.key()) catch {};
            return .{ .ok = .{ .ref = ref, .by = .mutter } };
        }
        if (self.links.get(win.handle)) |key| if (self.table.get(arena, key)) |f| {
            if (self.ownerPid(arena, f.ref.name) == f.info.pid and f.info.pid == win.pid) return .{ .ok = .{ .ref = f.ref, .by = .title } };
        };
        var b: dbus.Batch = .init(&self.bus, arena);
        const top = b.add(registry_name, root_path, accessible.GetChildren, .{}) catch return .{ .failed = "oom" };
        if (!(b.wait(call_ms) catch return .{ .failed = dbus.describe(error.Disconnected) })) return .{ .failed = "Le registre AT-SPI ne répond pas dans le délai : réessaie dans un instant." };
        const apps = (b.get(top, struct { []const RefMsg }) orelse return .none)[0];
        // Each application's pid, from the bus.
        b.reset();
        const pids = arena.alloc(usize, apps.len) catch return .{ .failed = "oom" };
        for (apps, pids) |app, *p| p.* = b.add("org.freedesktop.DBus", "/org/freedesktop/DBus", bus_iface.GetConnectionUnixProcessID, .{app.name}) catch return .{ .failed = "oom" };
        _ = b.wait(call_ms) catch return .{ .failed = dbus.describe(error.Disconnected) };
        var mine: std.ArrayList([]const u8) = .empty;
        for (apps, pids) |app, p| {
            const pid = (b.get(p, struct { u32 }) orelse continue)[0];
            if (pid == win.pid) mine.append(arena, app.name) catch return .{ .failed = "oom" };
        }
        // Their frames, and the frames' names.
        b.reset();
        const kids = arena.alloc(usize, mine.items.len) catch return .{ .failed = "oom" };
        for (mine.items, kids) |name, *k| k.* = b.add(name, root_path, accessible.GetChildren, .{}) catch return .{ .failed = "oom" };
        _ = b.wait(call_ms) catch return .{ .failed = dbus.describe(error.Disconnected) };
        var frames: std.ArrayList(Ref) = .empty;
        for (kids) |k| {
            const list = (b.get(k, struct { []const RefMsg }) orelse continue)[0];
            for (list) |f| frames.append(arena, .{ .name = f.name, .path = f.path.path }) catch return .{ .failed = "oom" };
        }
        b.reset();
        const names = arena.alloc(usize, frames.items.len) catch return .{ .failed = "oom" };
        for (frames.items, names) |f, *n| n.* = b.addGet(f.name, f.path, accessible.Name) catch return .{ .failed = "oom" };
        _ = b.wait(call_ms) catch return .{ .failed = dbus.describe(error.Disconnected) };
        var found: std.ArrayList(Ref) = .empty;
        for (frames.items, names) |f, n| {
            const name = b.getProp(n, []const u8) orelse continue;
            if (std.mem.eql(u8, name, win.title)) found.append(arena, f) catch return .{ .failed = "oom" };
        }
        if (found.items.len == 0) return .none;
        if (found.items.len > 1) {
            var w: std.Io.Writer.Allocating = .init(arena);
            w.writer.print("Deux arbres possibles pour {s} (pid {d}) : ", .{ win.title, win.pid }) catch {};
            for (found.items, 0..) |f, i| w.writer.print("{s}{s}{s}", .{ if (i > 0) ", " else "", f.name, f.path }) catch {};
            w.writer.writeAll(". Passe window avec le handle exact.") catch {};
            return .{ .ambiguous = w.written() };
        }
        const key = self.table.put(found.items[0], .{ .pid = win.pid, .role = roles.frame }) catch return .{ .failed = "oom" };
        self.links.put(self.gpa, win.handle, key) catch {};
        return .{ .ok = .{ .ref = found.items[0], .by = .title } };
    }

    fn ownerPid(self: *Access, arena: Allocator, name: []const u8) u32 {
        const r = self.bus.callTyped(arena, "org.freedesktop.DBus", "/org/freedesktop/DBus", bus_iface.GetConnectionUnixProcessID, .{name}, struct { u32 }, call_ms) catch return 0;
        return r[0];
    }

    // ------------------------------------------------------------ reading

    pub const Options = struct {
        /// The first element is the window's frame, shown as the window.
        window: ?Win = null,
        /// Values of fields and ranges (a password scan reads none).
        values: bool = true,
        /// Levels below the root read at most.
        depth: u16 = max_depth,
    };

    pub const Tree = struct {
        elements: []const uitree.Element,
        partial: bool,
        /// Rectangles of the password fields, physical; `secret_unknown`
        /// counts those whose rectangle could not be computed.
        secrets: []const Rect,
        secret_unknown: usize,
        /// Elements left unread past `max_nodes` or `max_depth`: a password
        /// field may be among them, so no scan vouches for such a tree.
        truncated: bool = false,
        /// A Chromium frame whose only child is the null object (US-113).
        chromium_no_a11y: bool = false,
    };

    /// Whether `root`, read as `tree`, is the frame of a Chromium started
    /// without accessibility: every child it lists is `/org/a11y/atspi/null`
    /// (audit 5.2; measured in a `gnome` session after the server turned
    /// accessibility on: one null child on about:blank, two on the fixture
    /// page).
    pub fn chromiumWithoutA11y(self: *Access, arena: Allocator, root: Ref, tree: Tree) bool {
        if (tree.elements.len > 1) return false;
        if (self.toolkit(arena, root.name) != .chromium) return false;
        const kids = (self.bus.callTyped(arena, root.name, root.path, accessible.GetChildren, .{}, struct { []const RefMsg }, call_ms) catch return false)[0];
        if (kids.len == 0) return false;
        for (kids) |k| if (!std.mem.eql(u8, k.path.path, "/org/a11y/atspi/null")) return false;
        return true;
    }

    /// Reads the tree under `root`, in the window at `place`, through
    /// `space` (US-086). `pid` owns `root.name`.
    pub fn read(self: *Access, arena: Allocator, root: Ref, pid: u32, place: Place, space: Space, o: Options) dbus.Error!Tree {
        const tk = self.toolkit(arena, root.name);
        var nodes: std.ArrayList(Node) = .empty;
        try nodes.append(arena, .{ .ref = root, .parent = -1, .depth = 0 });
        // After a deadline passed, the application is not answering: the
        // later rounds wait `stalled_ms`, so a stopped application costs
        // one deadline, not one per round (US-086: partial in < 250 ms).
        var stalled = false;
        var partial = false;
        var truncated = false;
        switch (self.fromCache(arena, &nodes, tk, &truncated)) {
            .used => {},
            .absent => {
                nodes.shrinkRetainingCapacity(1);
                truncated = false;
                partial = try self.levels(arena, &nodes, o.depth, &stalled, &truncated);
            },
            .timeout => {
                nodes.shrinkRetainingCapacity(1);
                stalled = true;
                partial = true;
            },
        }
        if (try self.details(arena, nodes.items, o.values, o.window != null, stalled)) partial = true;
        var tree = try self.emit(arena, nodes.items, pid, tk, place, space, o, partial);
        tree.truncated = truncated;
        return tree;
    }

    /// The tree from `Cache.GetItems` when its answer is not empty and
    /// holds every child of every element under the root (GTK 4 exports
    /// only the objects already asked for, measured: 2 items before a first
    /// walk, 113 after). Chromium and Qt answer UnknownMethod or nothing.
    fn fromCache(self: *Access, arena: Allocator, nodes: *std.ArrayList(Node), tk: refs.Toolkit, truncated: *bool) Cached {
        const root = nodes.items[0].ref;
        const app = self.appOf(root.name);
        if (app.no_cache or tk != .gtk) return .absent;
        var b: dbus.Batch = .init(&self.bus, arena);
        const i = b.add(root.name, cache_path, cache.GetItems, .{}) catch return .absent;
        if (!(b.wait(call_ms) catch return .absent)) return .timeout;
        switch (b.replies.items[i]) {
            .remote => {
                app.no_cache = true;
                return .absent;
            },
            else => {},
        }
        const items = (b.get(i, struct { []const CacheItem }) orelse return .absent)[0];
        if (items.len == 0) return .absent;
        // Children of each path, in their index order.
        var by_parent: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        var root_item: ?usize = null;
        for (items, 0..) |it, k| {
            if (std.mem.eql(u8, it.self.path.path, root.path)) root_item = k;
            const gop = by_parent.getOrPut(arena, it.parent.path.path) catch return .absent;
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            gop.value_ptr.append(arena, k) catch return .absent;
        }
        const r = root_item orelse return .absent;
        nodes.items[0].fill(items[r].role, items[r].states, items[r].name, items[r].ifs);
        var at: usize = 0;
        while (at < nodes.items.len) : (at += 1) {
            const n = nodes.items[at];
            const item = if (at == 0) items[r] else items[n.item];
            const kids = if (by_parent.get(n.ref.path)) |l| l.items else &.{};
            // A child the cache does not hold: the cache is incomplete. A
            // count of -1 is at-spi2-atk's for an element that manages its
            // descendants (a GTK 3 list): none of them is cached.
            if (item.count < 0 or kids.len != @as(usize, @intCast(item.count))) return .absent;
            const sorted = arena.dupe(usize, kids) catch return .absent;
            std.mem.sort(usize, sorted, items, struct {
                fn lt(all: []const CacheItem, x: usize, y: usize) bool {
                    return all[x].index < all[y].index;
                }
            }.lt);
            if (n.depth >= max_depth or nodes.items.len + sorted.len > max_nodes) {
                if (sorted.len > 0) truncated.* = true;
                continue;
            }
            for (sorted) |k| {
                const it = items[k];
                var child: Node = .{ .ref = .{ .name = root.name, .path = it.self.path.path }, .parent = @intCast(at), .depth = n.depth + 1, .index = it.index, .item = k };
                child.fill(it.role, it.states, it.name, it.ifs);
                nodes.append(arena, child) catch return .absent;
            }
        }
        return .used;
    }

    const Cached = enum { used, absent, timeout };

    /// Level by level, every call of a level in flight (US-086); whether a
    /// deadline cut the read short. A level past its deadline is the last.
    /// An element read before asks nothing its cache entry still holds
    /// (`cache.zig`), and its role and interfaces never: an object keeps
    /// them for its life, and a bus name and path name one object.
    fn levels(self: *Access, arena: Allocator, nodes: *std.ArrayList(Node), depth: u16, stalled: *bool, truncated: *bool) dbus.Error!bool {
        self.cache.sync(self.events);
        const now = sock.nowNs();
        var lo: usize = 0;
        var partial = false;
        while (lo < nodes.items.len) {
            const hi = nodes.items.len;
            var b: dbus.Batch = .init(&self.bus, arena);
            const calls = try arena.alloc([5]?usize, hi - lo);
            const known = try arena.alloc(?refs.Info, hi - lo);
            const hits = try arena.alloc(?cache_mod.Hit, hi - lo);
            for (nodes.items[lo..hi], calls, known, hits) |n, *c, *k, *h| {
                const key = n.ref.key();
                k.* = self.table.info(key);
                // Copied: the cache's buffers move at its next `put`.
                h.* = if (k.* != null) if (self.cachedWithKids(key, now)) |x| .{ .name = try arena.dupe(u8, x.name), .states = x.states, .kids = try arena.dupe(u64, x.kids) } else null else null;
                c.* = @splat(null);
                if (h.* != null) continue;
                if (k.* == null) {
                    c[0] = try b.add(n.ref.name, n.ref.path, accessible.GetRole, .{});
                    c[3] = try b.add(n.ref.name, n.ref.path, accessible.GetInterfaces, .{});
                }
                c[1] = try b.add(n.ref.name, n.ref.path, accessible.GetState, .{});
                c[2] = try b.addGet(n.ref.name, n.ref.path, accessible.Name);
                c[4] = try b.add(n.ref.name, n.ref.path, accessible.GetChildren, .{});
            }
            if (!try b.wait(call_ms)) {
                partial = true;
                stalled.* = true;
            }
            for (calls, known, hits, lo..) |c, seen, hit, at| {
                const n = &nodes.items[at];
                // `n` points into `nodes`, which the appends below may move.
                const below = n.depth + 1;
                const descend = n.depth < depth and !stalled.*;
                if (hit) |h| {
                    n.role = seen.?.role;
                    n.ifs = seen.?.ifs;
                    n.states = .{ .bits = h.states };
                    n.name = h.name;
                    if (cut(below, h.kids.len, nodes.items.len)) truncated.* = true;
                    if (!descend) continue;
                    for (h.kids, 0..) |k, i| {
                        if (nodes.items.len >= max_nodes) break;
                        if (k == 0) continue;
                        const f = self.table.get(arena, k) orelse continue;
                        try nodes.append(arena, .{ .ref = f.ref, .parent = @intCast(at), .depth = below, .index = @intCast(i) });
                    }
                    continue;
                }
                const st = (b.get(c[1].?, struct { []const u32 }) orelse {
                    n.lost = true;
                    continue;
                })[0];
                const name = b.getProp(c[2].?, []const u8) orelse "";
                if (seen) |info| {
                    n.fill(info.role, st, name, &.{});
                    n.ifs = info.ifs;
                } else {
                    const role = (b.get(c[0].?, struct { u32 }) orelse {
                        n.lost = true;
                        continue;
                    })[0];
                    const ifs = if (b.get(c[3].?, struct { []const []const u8 })) |s| s[0] else &.{};
                    n.fill(role, st, name, ifs);
                }
                const kids = (b.get(c[4].?, struct { []const RefMsg }) orelse continue)[0];
                // Kept once the name, the states and the children came.
                if (b.answered(c[2].?)) {
                    // A null child keeps its index (SelectChild counts it) as 0.
                    const keys = try arena.alloc(u64, kids.len);
                    for (kids, keys) |k, *key| key.* = if (std.mem.eql(u8, k.path.path, "/org/a11y/atspi/null")) 0 else (Ref{ .name = k.name, .path = k.path.path }).key();
                    self.cache.put(n.ref.key(), name, n.states.bits, keys, now);
                }
                if (cut(below, kids.len, nodes.items.len)) truncated.* = true;
                if (!descend) continue;
                for (kids, 0..) |k, i| {
                    if (nodes.items.len >= max_nodes) break;
                    if (std.mem.eql(u8, k.path.path, "/org/a11y/atspi/null")) continue;
                    try nodes.append(arena, .{ .ref = .{ .name = k.name, .path = k.path.path }, .parent = @intCast(at), .depth = below, .index = @intCast(i) });
                }
            }
            lo = hi;
        }
        return partial;
    }

    /// Whether children of a node at `below` - 1 are left unread by the
    /// bounds of a read (not by the depth a caller asked for): past
    /// `max_depth`, or with the node list full.
    fn cut(below: usize, kids: usize, len: usize) bool {
        return kids > 0 and (below > max_depth or len + kids > max_nodes);
    }

    /// The cache entry of `key` when every child it lists is in the table
    /// (the table names their bus name and path).
    fn cachedWithKids(self: *Access, key: u64, now: u64) ?cache_mod.Hit {
        const h = self.cache.get(key, now) orelse return null;
        for (h.kids) |k| if (k != 0 and !self.table.map.contains(k)) return null;
        return h;
    }

    /// Rectangles, ranges and field texts, in flight; whether a deadline
    /// passed first.
    /// `frame`: the root is a window's frame, whose extents tell where its
    /// application counts from (`fromBuffer`), whatever its interfaces read.
    fn details(self: *Access, arena: Allocator, nodes: []Node, values: bool, frame: bool, stalled: bool) dbus.Error!bool {
        var b: dbus.Batch = .init(&self.bus, arena);
        // Parents come before their children: a part of a password field
        // (GTK's inner text) is a secret too.
        for (nodes) |*n| {
            if (n.parent >= 0 and (nodes[@intCast(n.parent)].secret() or nodes[@intCast(n.parent)].in_secret)) n.in_secret = true;
        }
        for (nodes) |*n| {
            if (n.lost) continue;
            // A node that is not showing is off-screen whatever its
            // rectangle: it takes its parent's (Chromium's toolbar keeps
            // dozens of hidden menu items).
            if ((n.ifs.component and (n.states.has(.showing) or n.secret())) or (frame and n == &nodes[0])) n.c_ext = try b.add(n.ref.name, n.ref.path, component.GetExtents, .{coord_window});
            if (n.ifs.value and (n.ranged() or n.role == roles.scroll_bar)) {
                n.c_val = try b.addGet(n.ref.name, n.ref.path, value_iface.CurrentValue);
                n.c_min = try b.addGet(n.ref.name, n.ref.path, value_iface.MinimumValue);
                n.c_max = try b.addGet(n.ref.name, n.ref.path, value_iface.MaximumValue);
            }
            // FR-09: a password field's text is never asked for.
            if (values and n.ifs.text and n.field() and !n.secret() and !n.in_secret) n.c_text = try b.add(n.ref.name, n.ref.path, text_iface.GetText, .{ @as(i32, 0), @as(i32, max_text) });
        }
        const partial = !try b.wait(if (stalled) stalled_ms else call_ms);
        for (nodes) |*n| {
            if (n.c_ext) |c| if (b.get(c, struct { Box })) |e| {
                n.ext = .{ .x = e[0].x, .y = e[0].y, .w = e[0].w, .h = e[0].h };
            };
            if (n.c_val) |c| n.val = b.getProp(c, f64);
            if (n.c_min) |c| n.min = b.getProp(c, f64);
            if (n.c_max) |c| n.max = b.getProp(c, f64);
            if (n.c_text) |c| if (b.get(c, struct { []const u8 })) |t| {
                n.text = t[0];
            };
        }
        return partial;
    }

    /// The elements in pre-order, each key recorded with what an action
    /// needs to find it again.
    fn emit(self: *Access, arena: Allocator, nodes: []Node, pid: u32, tk: refs.Toolkit, place: Place, space: Space, o: Options, partial: bool) dbus.Error!Tree {
        const n = nodes.len;
        // Children lists in order: nodes come parent first, siblings in order.
        const first = try arena.alloc(i32, n);
        const next = try arena.alloc(i32, n);
        const last = try arena.alloc(i32, n);
        @memset(first, -1);
        @memset(next, -1);
        @memset(last, -1);
        for (nodes, 0..) |nd, i| {
            if (nd.parent < 0 or nd.lost) continue;
            const p: usize = @intCast(nd.parent);
            if (nodes[p].lost) continue;
            if (last[p] < 0) first[p] = @intCast(i) else next[@intCast(last[p])] = @intCast(i);
            last[p] = @intCast(i);
        }
        // Keys first: a child needs its parent's and its clip's.
        const keys = try arena.alloc(u64, n);
        for (nodes, keys) |nd, *k| k.* = nd.ref.key();
        // Scroll bars of each scroll pane.
        const vbar = try arena.alloc(i32, n);
        const hbar = try arena.alloc(i32, n);
        @memset(vbar, -1);
        @memset(hbar, -1);
        for (nodes, 0..) |nd, i| {
            if (nd.lost or nd.role != roles.scroll_bar or nd.parent < 0) continue;
            const p: usize = @intCast(nd.parent);
            if (nd.states.has(.horizontal)) hbar[p] = @intCast(i) else vbar[p] = @intCast(i);
        }
        // Physical rectangle of each node: one without Component takes its
        // parent's.
        const phys = try arena.alloc(Rect, n);
        var out: std.ArrayList(uitree.Element) = .empty;
        var secrets: std.ArrayList(Rect) = .empty;
        var unknown: usize = 0;
        const Frame = struct { i: usize, clip: ?Rect, clip_key: u64, combo: u64 = 0, depth: u16 };
        var stack: std.ArrayList(Frame) = .empty;
        // A window's frame tells where its application counts from.
        if (o.window != null) if (nodes[0].ext) |e| {
            self.appOf(nodes[0].ref.name).from_buffer = fromBuffer(e, place);
        };
        const origin = self.originOf(nodes[0].ref.name, place);
        const whole = space.rect(place.frame);
        // A subtree read again keeps its root's place in the whole tree: its
        // parent, index, clipping ancestor and combo box.
        const above = self.table.info(keys[0]);
        try stack.append(arena, .{ .i = 0, .clip = whole, .clip_key = if (above) |i| i.clip else 0, .combo = if (above) |i| i.combo else 0, .depth = 0 });
        while (stack.pop()) |f| {
            const nd = nodes[f.i];
            if (nd.lost and f.i != 0) continue;
            const rect: ?Rect = if (f.i == 0 and o.window != null) whole else if (nd.ext) |e| space.rect(.{ .x = origin.x + e.x, .y = origin.y + e.y, .w = e.w, .h = e.h }) else null;
            const parent_key: u64 = if (nd.parent >= 0) keys[@intCast(nd.parent)] else if (above) |i| i.parent else 0;
            _ = try self.table.put(nd.ref, .{
                .pid = pid,
                .role = nd.role,
                .ifs = nd.ifs,
                .parent = parent_key,
                .index = if (f.i == 0 and above != null) above.?.index else nd.index,
                .clip = f.clip_key,
                .vbar = if (vbar[f.i] >= 0) keys[@intCast(vbar[f.i])] else 0,
                .hbar = if (hbar[f.i] >= 0) keys[@intCast(hbar[f.i])] else 0,
                .combo = f.combo,
                .toolkit = tk,
            });
            phys[f.i] = rect orelse if (nd.parent >= 0) phys[@intCast(nd.parent)] else whole;
            var e = nd.element(keys[f.i], f.depth, phys[f.i]);
            if (f.i == 0) if (o.window) |w| {
                e.role = .window;
                e.role_name = null;
                if (e.name.len == 0) e.name = w.title;
            };
            // Clipped by a scroll pane above: GTK 4 keeps SHOWING on rows
            // scrolled out of view (measured).
            if (f.clip) |c| if (rect) |r| if (display.intersection(r, c) == null) {
                e.states.offscreen = true;
            };
            // GTK's peek icon of a password field: invoking it is refused.
            if (nd.parent >= 0 and nodes[@intCast(nd.parent)].secret() and !nd.secret()) e.actions.invoke = true;
            if (vbar[f.i] >= 0 or hbar[f.i] >= 0) e.scroll = .{ .v = barPercent(nodes, vbar[f.i]), .h = barPercent(nodes, hbar[f.i]) };
            // A field that is not showing draws nothing to mask.
            if (nd.secret()) {
                if (rect) |r| try secrets.append(arena, r) else if (nd.states.has(.showing)) unknown += 1;
            }
            try out.append(arena, e);
            // Children, pushed last to first so they pop in order.
            var clip = f.clip;
            var clip_key = f.clip_key;
            if ((nd.role == roles.scroll_pane or nd.role == roles.viewport) and rect != null) {
                clip = if (clip) |c| display.intersection(c, rect.?) orelse rect.? else rect.?;
                clip_key = keys[f.i];
            }
            var kids: std.ArrayList(usize) = .empty;
            var c = first[f.i];
            while (c >= 0) : (c = next[@intCast(c)]) try kids.append(arena, @intCast(c));
            var k = kids.items.len;
            while (k > 0) {
                k -= 1;
                try stack.append(arena, .{ .i = kids.items[k], .clip = clip, .clip_key = clip_key, .combo = if (nd.role == roles.combo_box) keys[f.i] else f.combo, .depth = f.depth + 1 });
            }
        }
        return .{ .elements = out.items, .partial = partial, .secrets = secrets.items, .secret_unknown = unknown };
    }

    // ------------------------------------------------------------ one element

    pub const Found = refs.Table.Found;

    /// The element of `key`, its owner checked: the pid that owned its
    /// bus name when it was read must own it still (US-086).
    pub fn find(self: *Access, arena: Allocator, key: u64) ?Found {
        const f = self.table.get(arena, key) orelse return null;
        if (self.ownerPid(arena, f.ref.name) != f.info.pid) return null;
        return f;
    }

    /// Whether `name` answers an AT-SPI call within 200 ms (US-088): a
    /// GetRole, never Peer.Ping, which GDBus answers from its own thread
    /// while the main thread is blocked (audit 5.2).
    pub fn responsive(self: *Access, arena: Allocator, r: Ref) bool {
        _ = self.bus.callTyped(arena, r.name, r.path, accessible.GetRole, .{}, struct { u32 }, call_ms) catch |e| return e == error.RemoteError;
        return true;
    }

    /// The action names of an element, by index (GetName(i), never the
    /// names of GetActions: Chromium leaves them empty, audit 5.2).
    fn actionNames(self: *Access, arena: Allocator, r: Ref) []const []const u8 {
        var b: dbus.Batch = .init(&self.bus, arena);
        const n_call = b.addGet(r.name, r.path, action.NActions) catch return &.{};
        _ = b.wait(call_ms) catch return &.{};
        const n: usize = @intCast(std.math.clamp(b.getProp(n_call, i32) orelse 0, 0, max_actions));
        b.reset();
        const calls = arena.alloc(usize, n) catch return &.{};
        for (calls, 0..) |*c, i| c.* = b.add(r.name, r.path, action.GetName, .{@as(i32, @intCast(i))}) catch return &.{};
        _ = b.wait(call_ms) catch return &.{};
        const names = arena.alloc([]const u8, n) catch return &.{};
        for (calls, names) |c, *nm| nm.* = if (b.get(c, struct { []const u8 })) |s| s[0] else "";
        return names;
    }

    /// One element as it is now, in one round trip and one more for its
    /// action names (US-087).
    pub fn live(self: *Access, arena: Allocator, key: u64, place: Place, space: Space, what: uitree.LiveRead) uitree.LiveResult {
        const f = self.find(arena, key) orelse return .gone;
        const r = f.ref;
        const frame = self.originOf(r.name, place);
        const info = f.info;
        var b: dbus.Batch = .init(&self.bus, arena);
        const st = b.add(r.name, r.path, accessible.GetState, .{}) catch return .{ .failed = "oom" };
        const narrow = what == .toggle or what == .expand or what == .selected;
        var ext: ?usize = null;
        var clip: ?usize = null;
        var cur: ?usize = null;
        var lo: ?usize = null;
        var hi: ?usize = null;
        var txt: ?usize = null;
        const bars = [2]u64{ info.vbar, info.hbar };
        var bar_calls: [2]?[3]usize = .{ null, null };
        const clip_ref = if (info.clip != 0) self.table.get(arena, info.clip) else null;
        if (!narrow) {
            if (info.ifs.component) ext = b.add(r.name, r.path, component.GetExtents, .{coord_window}) catch return .{ .failed = "oom" };
            if (clip_ref) |c| clip = b.add(c.ref.name, c.ref.path, component.GetExtents, .{coord_window}) catch return .{ .failed = "oom" };
            if (info.ifs.value) {
                cur = b.addGet(r.name, r.path, value_iface.CurrentValue) catch return .{ .failed = "oom" };
                lo = b.addGet(r.name, r.path, value_iface.MinimumValue) catch return .{ .failed = "oom" };
                hi = b.addGet(r.name, r.path, value_iface.MaximumValue) catch return .{ .failed = "oom" };
            }
            for (bars, &bar_calls) |bk, *bc| if (bk != 0) if (self.table.get(arena, bk)) |bar| {
                bc.* = .{
                    b.addGet(bar.ref.name, bar.ref.path, value_iface.CurrentValue) catch return .{ .failed = "oom" },
                    b.addGet(bar.ref.name, bar.ref.path, value_iface.MinimumValue) catch return .{ .failed = "oom" },
                    b.addGet(bar.ref.name, bar.ref.path, value_iface.MaximumValue) catch return .{ .failed = "oom" },
                };
            };
            if (what == .value and info.ifs.text and info.role != roles.password_text and !self.underSecret(info))
                txt = b.add(r.name, r.path, text_iface.GetText, .{ @as(i32, 0), @as(i32, max_text) }) catch return .{ .failed = "oom" };
        }
        if (!(b.wait(call_ms) catch |e| return .{ .failed = dbus.describe(e) }) and !b.answered(st)) return .{ .failed = hung_text };
        const words = (b.get(st, struct { []const u32 }) orelse return .gone)[0];
        const s = roles.States.of(words);
        if (s.has(.defunct)) return .gone;
        var l: uitree.Live = .{ .rect = place.frame };
        l.enabled = s.has(.sensitive) or s.has(.enabled);
        l.password = info.role == roles.password_text;
        l.read_only = s.has(.read_only);
        if (s.has(.checkable) or info.role == roles.check_box) l.toggle = if (s.has(.indeterminate)) .mixed else if (s.has(.checked)) .on else .off;
        if (s.has(.expandable)) l.expand = if (s.has(.expanded)) .expanded else .collapsed;
        if (s.has(.selectable)) l.selected = s.has(.selected);
        // A GTK 4 DropDown's list takes SelectChild and marks the row
        // without selecting it in the DropDown (audit 5.2): the row is
        // selected when the DropDown shows its label.
        if (l.selected != null and info.combo != 0 and info.toolkit == .gtk) if (self.table.get(arena, info.combo)) |combo| blk_combo: {
            // A GTK 3 combo box selects its items itself: its menu's
            // selection is only the highlighted item.
            if (combo.info.ifs.selection and info.index >= 0) {
                const got = self.bus.callTyped(arena, combo.ref.name, combo.ref.path, selection.IsChildSelected, .{info.index}, struct { bool }, call_ms) catch null;
                l.selected = got != null and got.?[0];
                break :blk_combo;
            }
            const shown = self.shownLabel(arena, combo.ref);
            const mine = self.firstLabel(arena, r, 4);
            l.selected = shown != null and mine != null and std.mem.eql(u8, shown.?, mine.?);
        };
        if (narrow) return .{ .ok = l };
        l.offscreen = !s.has(.showing) or !s.has(.visible);
        if (ext) |c| if (b.get(c, struct { Box })) |e| {
            l.rect = space.rect(.{ .x = frame.x + e[0].x, .y = frame.y + e[0].y, .w = e[0].w, .h = e[0].h });
            if (clip) |cc| if (b.get(cc, struct { Box })) |ce| {
                const cr = space.rect(.{ .x = frame.x + ce[0].x, .y = frame.y + ce[0].y, .w = ce[0].w, .h = ce[0].h });
                if (display.intersection(l.rect, cr) == null) l.offscreen = true;
            };
        };
        if (cur) |c| if (b.getProp(c, f64)) |v| {
            const role, _ = roles.of(info.role, false);
            if (role == .slider or role == .spinner or role == .progressbar)
                l.range = .{ .value = v, .min = b.getProp(lo.?, f64) orelse 0, .max = b.getProp(hi.?, f64) orelse 0, .read_only = s.has(.read_only) };
        };
        var sc: uitree.Scroll = .{};
        var has_bar = false;
        for (bar_calls, 0..) |bc, axis| if (bc) |c| {
            const p = percentOf(b.getProp(c[0], f64), b.getProp(c[1], f64), b.getProp(c[2], f64));
            if (axis == 0) sc.v = p else sc.h = p;
            has_bar = true;
        };
        if (has_bar) l.scroll = sc;
        if (txt) |c| if (b.get(c, struct { []const u8 })) |t| {
            l.value_hash = uitree.textHashUtf8(arena, t[0]);
        };
        const names = if (info.ifs.action) self.actionNames(arena, r) else &.{};
        l.actions = liveActions(info, s, names);
        if (self.underSecret(info)) l.actions.invoke = true;
        return .{ .ok = l };
    }

    /// Whether `info` is a part of a password field (GTK's peek icon).
    fn underSecret(self: *const Access, info: refs.Info) bool {
        if (info.role == roles.password_text) return false;
        const p = self.table.info(info.parent) orelse return false;
        return p.role == roles.password_text;
    }

    /// The label a combo box shows: the first label under its button.
    fn shownLabel(self: *Access, arena: Allocator, combo: Ref) ?[]const u8 {
        const kids = (self.bus.callTyped(arena, combo.name, combo.path, accessible.GetChildren, .{}, struct { []const RefMsg }, call_ms) catch return null)[0];
        var b: dbus.Batch = .init(&self.bus, arena);
        const calls = arena.alloc(usize, kids.len) catch return null;
        for (kids, calls) |k, *c| c.* = b.add(k.name, k.path.path, accessible.GetRole, .{}) catch return null;
        _ = b.wait(call_ms) catch return null;
        for (kids, calls) |k, c| {
            const role = (b.get(c, struct { u32 }) orelse continue)[0];
            if (role == roles.toggle_button or role == roles.push_button) return self.firstLabel(arena, .{ .name = k.name, .path = k.path.path }, 4);
        }
        return null;
    }

    /// The name of the first named label under `r`, level by level, at
    /// most `depth` levels down.
    fn firstLabel(self: *Access, arena: Allocator, r: Ref, depth: u16) ?[]const u8 {
        var level: std.ArrayList(Ref) = .empty;
        level.append(arena, r) catch return null;
        var d: u16 = 0;
        while (d < depth and level.items.len > 0) : (d += 1) {
            var b: dbus.Batch = .init(&self.bus, arena);
            const calls = arena.alloc([2]usize, level.items.len) catch return null;
            for (level.items, calls) |x, *c| c.* = .{
                b.add(x.name, x.path, accessible.GetChildren, .{}) catch return null,
                b.add(x.name, x.path, accessible.GetRole, .{}) catch return null,
            };
            _ = b.wait(call_ms) catch return null;
            var next: std.ArrayList(Ref) = .empty;
            for (calls) |c| {
                const kids = (b.get(c[0], struct { []const RefMsg }) orelse continue)[0];
                for (kids) |k| next.append(arena, .{ .name = k.name, .path = k.path.path }) catch return null;
            }
            if (next.items.len == 0) return null;
            b.reset();
            const named = arena.alloc([2]usize, next.items.len) catch return null;
            for (next.items, named) |x, *c| c.* = .{
                b.add(x.name, x.path, accessible.GetRole, .{}) catch return null,
                b.addGet(x.name, x.path, accessible.Name) catch return null,
            };
            _ = b.wait(call_ms) catch return null;
            for (named) |c| {
                const role = (b.get(c[0], struct { u32 }) orelse continue)[0];
                const name = b.getProp(c[1], []const u8) orelse continue;
                if (role == roles.label and name.len > 0) return name;
            }
            level = next;
        }
        return null;
    }

    pub const hung_text = "L'application ne répond pas à AT-SPI dans le délai (200 ms) : réessaie, ou ferme-la avec window_set state: closed et force: true.";

    /// Runs `op` on `key` and nothing else (US-087).
    pub fn act(self: *Access, arena: Allocator, key: u64, op: uitree.Op) uitree.OpResult {
        const f = self.find(arena, key) orelse return .gone;
        const r = f.ref;
        const info = f.info;
        if (!self.responsive(arena, r)) return .{ .failed = hung_text };
        // A part of a password field (GTK's peek icon) shows the password
        // whatever action reaches it: only focus and scrolling go through.
        if (self.underSecret(info) and revealing(op)) return .{ .failed = peek_text };
        const name = self.nameOf(arena, r);
        switch (op) {
            .invoke => {
                const names = if (info.ifs.action) self.actionNames(arena, r) else &.{};
                if (pick(names, &invoke_names)) |i| return self.doAction(arena, r, i);
                // FR-60: Peek shows the password; no other action of the
                // field invokes it either.
                if (pick(names, &.{"peek"}) != null) return .{ .failed = peek_text };
                return .unsupported;
            },
            .toggle => {
                const names = if (info.ifs.action) self.actionNames(arena, r) else &.{};
                if (pick(names, &toggle_names)) |i| return self.doAction(arena, r, i);
                if (info.toolkit == .gtk) return .{ .failed = fmtText(arena, "« {s} » n'expose aucune action AT-SPI (GTK 4) : impossible de le cocher sans entrée. En mode a11y, clique-le avec left_click.", .{name}) };
                return .unsupported;
            },
            .expand, .collapse => {
                const names = if (info.ifs.action) self.actionNames(arena, r) else &.{};
                const want: []const []const u8 = if (op == .expand) &.{ "expand", "open" } else &.{ "collapse", "close" };
                if (pick(names, want)) |i| return self.doAction(arena, r, i);
                return .unsupported;
            },
            .select => {
                // A GTK 3 combo box takes the item's index in its own
                // Selection; its menu's SelectChild only highlights the item.
                if (info.toolkit == .gtk and info.combo != 0 and info.index >= 0) if (self.table.get(arena, info.combo)) |combo| if (combo.info.ifs.selection) {
                    _ = self.bus.callTyped(arena, combo.ref.name, combo.ref.path, selection.SelectChild, .{info.index}, struct { bool }, act_ms) catch |e| return opError(&self.bus, e);
                    return .ok;
                };
                const parent = self.table.get(arena, info.parent) orelse return .unsupported;
                if (parent.info.ifs.selection and info.index >= 0) {
                    const ok = self.bus.callTyped(arena, parent.ref.name, parent.ref.path, selection.SelectChild, .{info.index}, struct { bool }, act_ms) catch |e| return opError(&self.bus, e);
                    _ = ok;
                    return .ok;
                }
                const names = if (info.ifs.action) self.actionNames(arena, r) else &.{};
                if (pick(names, &.{"select"})) |i| return self.doAction(arena, r, i);
                return .unsupported;
            },
            .focus => {
                if (!info.ifs.component) return .unsupported;
                const got = self.bus.callTyped(arena, r.name, r.path, component.GrabFocus, .{}, struct { bool }, act_ms) catch |e| return opError(&self.bus, e);
                return if (got[0]) .ok else .unsupported;
            },
            .scroll_item => {
                const names = if (info.ifs.action) self.actionNames(arena, r) else &.{};
                if (pick(names, &.{"listitem.scroll-to"})) |i| return self.doAction(arena, r, i);
                // GTK 4 answers NotSupported to ScrollTo (audit 5.2).
                if (!info.ifs.component or info.toolkit == .gtk) return .unsupported;
                const got = self.bus.callTyped(arena, r.name, r.path, component.ScrollTo, .{scroll_anywhere}, struct { bool }, act_ms) catch |e| return opError(&self.bus, e);
                return if (got[0]) .ok else .unsupported;
            },
            .set_value => |v| {
                if (!info.ifs.editable_text) {
                    if (info.toolkit == .chromium) return .{ .failed = fmtText(arena, "« {s} » n'accepte pas d'écriture AT-SPI (Chromium) : tape le texte avec type après l'avoir cliqué.", .{name}) };
                    return .unsupported;
                }
                const got = self.bus.callTyped(arena, r.name, r.path, editable.SetTextContents, .{v}, struct { bool }, act_ms) catch |e| return opError(&self.bus, e);
                return if (got[0]) .ok else .read_only;
            },
            .set_range => |x| {
                if (!info.ifs.value) return .unsupported;
                self.bus.setProperty(arena, r.name, r.path, value_iface.CurrentValue, x, act_ms) catch |e| return opError(&self.bus, e);
                return .ok;
            },
            .scroll => |step| return self.scrollBars(arena, info, step, null),
            .scroll_to => |to| return self.scrollBars(arena, info, .{}, to),
            .legacy => return .unsupported,
        }
    }

    fn nameOf(self: *Access, arena: Allocator, r: Ref) []const u8 {
        const got = self.bus.getProperty(arena, r.name, r.path, accessible.Name, []const u8, call_ms) catch return "élément";
        return if (got.len > 0) got else "élément";
    }

    fn doAction(self: *Access, arena: Allocator, r: Ref, i: usize) uitree.OpResult {
        const got = self.bus.callTyped(arena, r.name, r.path, action.DoAction, .{@as(i32, @intCast(i))}, struct { bool }, act_ms) catch |e| return opError(&self.bus, e);
        return if (got[0]) .ok else .unsupported;
    }

    /// A scroll pane's position through its scroll bars' values: GTK 4 has
    /// no other way (ScrollTo answers NotSupported, audit 5.2).
    fn scrollBars(self: *Access, arena: Allocator, info: refs.Info, step: uitree.ScrollStep, to: ?@FieldType(uitree.Op, "scroll_to")) uitree.OpResult {
        var any = false;
        const axes = [2]struct { key: u64, amount: uitree.ScrollAmount, pct: ?f64 }{
            .{ .key = info.vbar, .amount = step.v, .pct = if (to) |t| t.v else null },
            .{ .key = info.hbar, .amount = step.h, .pct = if (to) |t| t.h else null },
        };
        for (axes) |ax| {
            if (ax.amount == .none and ax.pct == null) continue;
            const bar = self.table.get(arena, ax.key) orelse return .unsupported;
            var b: dbus.Batch = .init(&self.bus, arena);
            const c = b.addGet(bar.ref.name, bar.ref.path, value_iface.CurrentValue) catch return .{ .failed = "oom" };
            const lo = b.addGet(bar.ref.name, bar.ref.path, value_iface.MinimumValue) catch return .{ .failed = "oom" };
            const hi = b.addGet(bar.ref.name, bar.ref.path, value_iface.MaximumValue) catch return .{ .failed = "oom" };
            if (!(b.wait(call_ms) catch |e| return .{ .failed = dbus.describe(e) })) return .{ .failed = hung_text };
            const v = b.getProp(c, f64) orelse return .unsupported;
            const min = b.getProp(lo, f64) orelse return .unsupported;
            const max = b.getProp(hi, f64) orelse return .unsupported;
            const span = max - min;
            if (!(span > 0)) return .unsupported;
            const want = if (ax.pct) |p| min + span * p / 100 else switch (ax.amount) {
                .small_forward => v + span / 20,
                .small_back => v - span / 20,
                .large_forward => v + span / 5,
                .large_back => v - span / 5,
                .none => v,
            };
            self.bus.setProperty(arena, bar.ref.name, bar.ref.path, value_iface.CurrentValue, std.math.clamp(want, min, max), act_ms) catch |e| return opError(&self.bus, e);
            any = true;
        }
        return if (any) .ok else .unsupported;
    }

    /// The nearest ancestor with a scroll bar, eight levels at most.
    pub fn scrollHost(self: *Access, key: u64) ?u64 {
        var k = (self.table.info(key) orelse return null).parent;
        var level: usize = 0;
        while (k != 0 and level < uitree.max_scroll_levels) : (level += 1) {
            const i = self.table.info(k) orelse return null;
            if (i.vbar != 0 or i.hbar != 0) return k;
            k = i.parent;
        }
        return null;
    }

    /// The selectable descendants of `key` (US-053), named by their own
    /// name or their first named descendant's: a GTK 4 list row has no name
    /// of its own, its label has.
    pub fn entries(self: *Access, arena: Allocator, key: u64, place: Place, space: Space) uitree.EntriesResult {
        const f = self.find(arena, key) orelse return .gone;
        const t = self.read(arena, f.ref, f.info.pid, place, space, .{ .values = false, .depth = 6 }) catch |e| return .{ .failed = dbus.describe(e) };
        var out: std.ArrayList(uitree.Entry) = .empty;
        for (t.elements, 0..) |e, i| {
            if (i == 0 or !e.actions.select) continue;
            var name = e.name;
            if (name.len == 0) for (t.elements[i + 1 ..]) |d| {
                if (d.depth <= e.depth) break;
                if (d.name.len > 0) {
                    name = d.name;
                    break;
                }
            };
            out.append(arena, .{ .key = e.key, .name = name }) catch return .{ .failed = "oom" };
            if (out.items.len >= uitree.max_entries) break;
        }
        return .{ .ok = out.items };
    }
};

// ---------------------------------------------------------------- helpers

/// Whether `op` runs an action of the element (Peek on a password field's
/// icon, FR-60).
fn revealing(op: uitree.Op) bool {
    return switch (op) {
        .invoke, .toggle, .expand, .collapse, .select, .legacy => true,
        else => false,
    };
}

/// The action names `invoke` calls, in this order (US-087).
const invoke_names = [_][]const u8{ "click", "press", "activate", "doDefault" };
const toggle_names = [_][]const u8{ "toggle", "check", "uncheck", "click", "press", "activate" };

/// The index of the first of `want` among `names`, case folded; `Peek`
/// never matches anything but itself.
fn pick(names: []const []const u8, want: []const []const u8) ?usize {
    for (want) |w| for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, w)) return i;
    return null;
}

fn liveActions(info: refs.Info, s: roles.States, names: []const []const u8) uitree.Actions {
    return .{
        .invoke = pick(names, &invoke_names) != null,
        .toggle = s.has(.checkable) or info.role == roles.check_box,
        // A Chromium web field is editable without EditableText: the write
        // is refused with its own message, not as a missing pattern.
        .value = (info.ifs.editable_text or (info.toolkit == .chromium and s.has(.editable))) and info.role != roles.scroll_bar,
        .expand_collapse = s.has(.expandable),
        .select = s.has(.selectable),
        .scroll = pick(names, &.{"listitem.scroll-to"}) != null or (info.ifs.component and info.toolkit != .gtk and info.toolkit != .other),
    };
}

fn percentOf(v: ?f64, lo: ?f64, hi: ?f64) ?f32 {
    const x = v orelse return null;
    const a = lo orelse return null;
    const b = hi orelse return null;
    if (!(b - a > 0)) return null;
    return @floatCast(std.math.clamp((x - a) / (b - a) * 100, 0, 100));
}

fn barPercent(nodes: []const Node, i: i32) ?f32 {
    if (i < 0) return null;
    const n = nodes[@intCast(i)];
    return percentOf(n.val, n.min, n.max);
}

fn opError(c: *const dbus.Connection, e: dbus.Error) uitree.OpResult {
    return switch (e) {
        error.Timeout => .timeout,
        error.RemoteError => if (std.mem.indexOf(u8, c.errorName(), "UnknownObject") != null or std.mem.indexOf(u8, c.errorName(), "ServiceUnknown") != null) .gone else .unsupported,
        else => .{ .failed = dbus.describe(e) },
    };
}

fn fmtText(arena: Allocator, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(arena, f, args) catch "élément sans action AT-SPI.";
}

const Box = struct { x: i32, y: i32, w: i32, h: i32 };
const RefMsg = struct { name: []const u8, path: dbus.ObjectPath };
const CacheItem = struct {
    self: RefMsg,
    app: RefMsg,
    parent: RefMsg,
    index: i32,
    count: i32,
    ifs: []const []const u8,
    name: []const u8,
    role: u32,
    description: []const u8,
    states: []const u32,
};

/// One element while a tree is read.
const Node = struct {
    ref: Ref,
    parent: i32,
    depth: u16,
    index: i32 = -1,
    /// Its item in `Cache.GetItems`.
    item: usize = 0,
    /// No answer before the deadline: dropped with its subtree.
    lost: bool = false,
    /// Below a password field: its text is never asked for (FR-09).
    in_secret: bool = false,
    role: u32 = 0,
    states: roles.States = .{},
    name: []const u8 = "",
    ifs: roles.Interfaces = .{},
    c_ext: ?usize = null,
    c_val: ?usize = null,
    c_min: ?usize = null,
    c_max: ?usize = null,
    c_text: ?usize = null,
    ext: ?Rect = null,
    val: ?f64 = null,
    min: ?f64 = null,
    max: ?f64 = null,
    text: ?[]const u8 = null,

    fn fill(n: *Node, role: u32, states: []const u32, name: []const u8, ifs: []const []const u8) void {
        n.role = role;
        n.states = .of(states);
        n.name = name;
        n.ifs = .of(ifs);
    }

    fn secret(n: Node) bool {
        return n.role == roles.password_text;
    }

    fn coreRole(n: Node) struct { uitree.Role, ?[]const u8 } {
        return roles.of(n.role, n.states.has(.editable));
    }

    fn ranged(n: Node) bool {
        const r, _ = n.coreRole();
        return r == .slider or r == .spinner or r == .progressbar;
    }

    /// A field whose text is its value.
    fn field(n: Node) bool {
        const r, _ = n.coreRole();
        return r == .edit or r == .combobox;
    }

    fn element(n: Node, key: u64, depth: u16, rect: Rect) uitree.Element {
        const role, const role_name = n.coreRole();
        var e: uitree.Element = .{
            .key = key,
            .depth = depth,
            .role = role,
            .role_name = role_name,
            .name = n.name,
            .password = n.secret(),
            .states = n.states.toCore(),
            .actions = roles.actions(n.role, n.states, n.ifs),
            .rect = rect,
        };
        if (!e.password) {
            if (n.text) |t| e.value = t;
            if (n.ranged()) if (n.val) |v| {
                e.range = .{ .value = v, .min = n.min orelse 0, .max = n.max orelse 0, .read_only = n.states.has(.read_only) };
            };
        }
        return e;
    }
};

test "coordinates start at the buffer only when the root has its size" {
    // GTK 4 (A32): the root has the frame's size, its shadow is outside.
    const gtk: Place = .{ .frame = .{ .x = 100, .y = 80, .w = 1000, .h = 800 }, .buffer = .{ .x = 86, .y = 68, .w = 1028, .h = 830 } };
    try std.testing.expect(!fromBuffer(.{ .x = 0, .y = 0, .w = 1000, .h = 801 }, gtk));
    // Chromium: the root has the buffer's size, shadow included.
    const chrome: Place = .{ .frame = .{ .x = 333, .y = 26, .w = 615, .h = 690 }, .buffer = .{ .x = 325, .y = 19, .w = 630, .h = 707 } };
    try std.testing.expect(fromBuffer(.{ .x = 0, .y = 0, .w = 630, .h = 706 }, chrome));
    // No shadow: frame and buffer agree, the frame it is.
    try std.testing.expect(!fromBuffer(.{ .x = 0, .y = 0, .w = 615, .h = 690 }, Place.of(chrome.frame)));
}

test "pick finds an action name whatever its case, and only among those wanted" {
    const names = [_][]const u8{ "clipboard.copy", "Click", "peek" };
    try std.testing.expectEqual(@as(?usize, 1), pick(&names, &invoke_names));
    try std.testing.expectEqual(@as(?usize, null), pick(&names, &.{"press"}));
    try std.testing.expectEqual(@as(?usize, 2), pick(&names, &.{"peek"}));
}

test "a scroll bar at its middle reads 50 percent; one with no span reads none" {
    try std.testing.expectEqual(@as(?f32, 50), percentOf(5, 0, 10));
    try std.testing.expectEqual(@as(?f32, null), percentOf(0, 0, 0));
}

test "two frames of one process titled as the window are refused by name, before any read" {
    const dbus_test = @import("../wire/dbus_test.zig");
    const linux = std.os.linux;
    var bus_d: dbus_test.PrivateBus = undefined;
    bus_d.start() catch |e| if (e == error.FileNotFound) return error.SkipZigTest else return e;
    defer bus_d.stop();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The registry and one application with two frames named "Notes".
    var service = try dbus.Connection.open(std.testing.allocator, bus_d.address, 2000);
    defer service.deinit();
    try std.testing.expect(try service.requestName(a, registry_name, 1000));
    const Serve = struct {
        fn run(svc: *dbus.Connection, read: *std.atomic.Value(u32)) void {
            var sa: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer sa.deinit();
            const T = struct { []const u8, dbus.ObjectPath };
            const me = svc.uniqueName();
            while (true) {
                const m = (svc.next(sa.allocator(), 2000) catch return) orelse return;
                if (m.header.kind != .call) continue;
                const member = m.header.member orelse "";
                const path = m.header.path orelse "";
                if (std.mem.eql(u8, member, "GetChildren") and std.mem.eql(u8, path, root_path)) {
                    // The registry's root lists the application; the
                    // application's root, its two frames.
                    const kids: []const T = if (std.mem.eql(u8, m.header.destination orelse "", registry_name))
                        &.{.{ me, .{ .path = root_path } }}
                    else
                        &.{ .{ me, .{ .path = "/org/a11y/atspi/accessible/1" } }, .{ me, .{ .path = "/org/a11y/atspi/accessible/2" } } };
                    svc.reply(sa.allocator(), m, .{kids}) catch return;
                } else if (std.mem.eql(u8, member, "Get")) {
                    svc.reply(sa.allocator(), m, .{dbus.Variant.of(sa.allocator(), @as([]const u8, "Notes")) catch return}) catch return;
                } else {
                    // Anything else would be a read of the tree.
                    _ = read.fetchAdd(1, .monotonic);
                    svc.replyError(sa.allocator(), m, "org.freedesktop.DBus.Error.UnknownMethod", member) catch return;
                }
            }
        }
    };
    var reads: std.atomic.Value(u32) = .init(0);
    const t = try std.Thread.spawn(.{}, Serve.run, .{ &service, &reads });
    defer t.join();
    var ax: Access = .{ .gpa = std.testing.allocator, .bus = try dbus.Connection.open(std.testing.allocator, bus_d.address, 2000), .events = undefined, .table = .init(std.testing.allocator), .cache = .init(std.testing.allocator) };
    defer {
        ax.bus.deinit();
        ax.table.deinit();
        ax.cache.deinit();
        ax.links.deinit(std.testing.allocator);
    }
    const pid: u32 = @intCast(linux.getpid());
    const got = ax.link(a, .{ .handle = 1, .pid = pid, .title = "Notes", .frame = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .a11y_name = "", .a11y_path = "" });
    const want = try std.fmt.allocPrint(a, "Deux arbres possibles pour Notes (pid {d}) : {s}/org/a11y/atspi/accessible/1, {s}/org/a11y/atspi/accessible/2. Passe window avec le handle exact.", .{ pid, service.uniqueName(), service.uniqueName() });
    try std.testing.expectEqualStrings(want, got.ambiguous);
    try std.testing.expectEqual(@as(u32, 0), reads.load(.monotonic));
    // A window titled otherwise has no tree.
    try std.testing.expect(ax.link(a, .{ .handle = 2, .pid = pid, .title = "Autre", .frame = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .a11y_name = "", .a11y_path = "" }) == .none);
}

test "a password field whose rectangle is unknown is counted, never its text; a hidden one is not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ax: Access = .{ .gpa = std.testing.allocator, .bus = undefined, .events = undefined, .table = .init(std.testing.allocator), .cache = .init(std.testing.allocator) };
    defer ax.table.deinit();
    const showing = [_]u32{(1 << @backingInt(roles.State.showing)) | (1 << @backingInt(roles.State.visible))};
    var nodes = [_]Node{
        .{ .ref = .{ .name = ":1.9", .path = "/f" }, .parent = -1, .depth = 0, .ext = .{ .x = 0, .y = 0, .w = 400, .h = 300 } },
        // Shown, with a rectangle: masked.
        .{ .ref = .{ .name = ":1.9", .path = "/p1" }, .parent = 0, .depth = 1, .ext = .{ .x = 10, .y = 20, .w = 100, .h = 24 } },
        // Shown, without a rectangle: the scan cannot vouch for it.
        .{ .ref = .{ .name = ":1.9", .path = "/p2" }, .parent = 0, .depth = 1 },
        // Not shown, without a rectangle: nothing to mask.
        .{ .ref = .{ .name = ":1.9", .path = "/p3" }, .parent = 0, .depth = 1 },
    };
    nodes[0].fill(roles.frame, &showing, "Connexion", &.{});
    nodes[1].fill(roles.password_text, &showing, "Mot de passe", &.{});
    nodes[2].fill(roles.password_text, &showing, "Code", &.{});
    nodes[3].fill(roles.password_text, &.{}, "Ancien", &.{});
    // A text read by mistake would still never be shown.
    nodes[1].text = "s3cret";
    const tree = try ax.emit(a, &nodes, 42, .gtk, .of(.{ .x = 100, .y = 50, .w = 400, .h = 300 }), .{}, .{}, false);
    try std.testing.expectEqual(@as(usize, 1), tree.secrets.len);
    try std.testing.expectEqual(Rect{ .x = 110, .y = 70, .w = 100, .h = 24 }, tree.secrets[0]);
    try std.testing.expectEqual(@as(usize, 1), tree.secret_unknown);
    for (tree.elements) |e| if (e.password) try std.testing.expect(e.value == null);
}

/// An application on a private bus whose tree is one chain `/n/0` to
/// `/n/<last>`: a frame, panels, a password field at `secret`, and below it
/// an editable text (GTK's inner text of a password entry). It counts the
/// GetText calls it receives.
const ChainApp = struct {
    last: u32,
    secret: u32,
    texts: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    fn run(app: *ChainApp, svc: *dbus.Connection) void {
        var sa: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer sa.deinit();
        const T = struct { []const u8, dbus.ObjectPath };
        const B = struct { x: i32, y: i32, w: i32, h: i32 };
        const me = svc.uniqueName();
        while (!app.stop.load(.acquire)) {
            _ = sa.reset(.retain_capacity);
            const a = sa.allocator();
            const m = (svc.next(a, 50) catch return) orelse continue;
            if (m.header.kind != .call) continue;
            const member = m.header.member orelse "";
            const path = m.header.path orelse "";
            const d = if (std.mem.startsWith(u8, path, "/n/")) std.fmt.parseInt(u32, path[3..], 10) catch 0 else 0;
            const showing = (1 << @backingInt(roles.State.showing)) | (1 << @backingInt(roles.State.visible)) | (1 << @backingInt(roles.State.sensitive)) | (1 << @backingInt(roles.State.editable));
            const role: u32 = if (d == 0) roles.frame else if (d == app.secret) roles.password_text else if (d == app.secret + 1) roles.text else 39;
            (if (std.mem.eql(u8, member, "Get"))
                svc.reply(a, m, .{dbus.Variant.of(a, @as([]const u8, if (std.mem.endsWith(u8, path, "root")) "test" else "")) catch return})
            else if (std.mem.eql(u8, member, "GetRole"))
                svc.reply(a, m, .{role})
            else if (std.mem.eql(u8, member, "GetState"))
                svc.reply(a, m, .{@as([]const u32, &.{ showing, 0 })})
            else if (std.mem.eql(u8, member, "GetInterfaces"))
                svc.reply(a, m, .{@as([]const []const u8, &.{ "org.a11y.atspi.Component", "org.a11y.atspi.Text" })})
            else if (std.mem.eql(u8, member, "GetChildren")) blk: {
                const next = std.fmt.allocPrint(a, "/n/{d}", .{d + 1}) catch return;
                const kids: []const T = if (d < app.last) &.{.{ me, .{ .path = next } }} else &.{};
                break :blk svc.reply(a, m, .{kids});
            } else if (std.mem.eql(u8, member, "GetExtents"))
                svc.reply(a, m, .{B{ .x = 10, .y = 10, .w = 100, .h = 20 }})
            else if (std.mem.eql(u8, member, "GetText")) blk: {
                _ = app.texts.fetchAdd(1, .monotonic);
                break :blk svc.reply(a, m, .{@as([]const u8, "s3cret")});
            } else svc.replyError(a, m, "org.freedesktop.DBus.Error.UnknownMethod", member)) catch return;
        }
    }

    /// Reads the chain through `read` as a password scan does.
    fn readChain(last: u32, secret: u32) !struct { tree: Access.Tree, texts: u32, arena: std.heap.ArenaAllocator } {
        const dbus_test = @import("../wire/dbus_test.zig");
        var bus_d: dbus_test.PrivateBus = undefined;
        bus_d.start() catch |e| return if (e == error.FileNotFound) error.SkipZigTest else e;
        defer bus_d.stop();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        errdefer arena.deinit();
        var service = try dbus.Connection.open(std.testing.allocator, bus_d.address, 2000);
        defer service.deinit();
        var app: ChainApp = .{ .last = last, .secret = secret };
        const t = try std.Thread.spawn(.{}, run, .{ &app, &service });
        defer t.join();
        defer app.stop.store(true, .release);
        var events: Events = undefined;
        events.total = .init(0);
        events.ring = @splat(.init(0));
        var ax: Access = .{ .gpa = std.testing.allocator, .bus = try dbus.Connection.open(std.testing.allocator, bus_d.address, 2000), .events = &events, .table = .init(std.testing.allocator), .cache = .init(std.testing.allocator) };
        defer {
            ax.bus.deinit();
            ax.table.deinit();
            ax.cache.deinit();
        }
        const a = arena.allocator();
        const name = try a.dupe(u8, service.uniqueName());
        const tree = try ax.read(a, .{ .name = name, .path = "/n/0" }, @intCast(std.os.linux.getpid()), .of(.{ .x = 0, .y = 0, .w = 400, .h = 300 }), .{}, .{ .values = true });
        return .{ .tree = tree, .texts = app.texts.load(.monotonic), .arena = arena };
    }
};

test "the text under a password field is never asked for, and the field is masked" {
    var got = try ChainApp.readChain(3, 1);
    defer got.arena.deinit();
    try std.testing.expectEqual(@as(u32, 0), got.texts);
    try std.testing.expectEqual(@as(usize, 1), got.tree.secrets.len);
    try std.testing.expect(!got.tree.truncated and !got.tree.partial);
    for (got.tree.elements) |e| try std.testing.expect(e.value == null or !std.mem.eql(u8, e.value.?, "s3cret"));
}

test "a tree cut at the depth bound says so: a password field below it is not vouched for" {
    var deep = try ChainApp.readChain(max_depth + 4, max_depth + 2);
    defer deep.arena.deinit();
    try std.testing.expect(deep.tree.truncated);
    try std.testing.expectEqual(@as(usize, 0), deep.tree.secrets.len);
    var whole = try ChainApp.readChain(max_depth, 2);
    defer whole.arena.deinit();
    try std.testing.expect(!whole.tree.truncated);
}

test "only an action that runs an element's own action is refused under a password field" {
    try std.testing.expect(revealing(.invoke) and revealing(.toggle) and revealing(.select) and revealing(.expand));
    try std.testing.expect(!revealing(.focus) and !revealing(.scroll_item) and !revealing(.{ .set_value = "x" }));
}
