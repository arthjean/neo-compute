//! dconf without its library (US-082): a key is read the way dconf's
//! clients read it, from the database files of the profile, else from the
//! compiled GSettings schemas; it is written through
//! `ca.desrt.dconf.Writer.Change` on the session bus, never by a command.
//!
//! The profile (`$DCONF_PROFILE`, else `/etc/dconf/profile/user`, else a
//! user database alone) lists the user database first, then the system
//! ones. The first database that holds the key gives its value, unless a
//! system database locks it: then that one's value stands and a write to
//! the user database would change nothing.

const std = @import("std");
const dbus = @import("../wire/dbus.zig");
const gvdb = @import("../common/gvdb.zig");
const gvariant = @import("../common/gvariant.zig");
const xdg = @import("../common/xdg.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const writer = dbus.ifaces.ca_desrt_dconf_Writer;

pub const Value = gvariant.Value;

/// Where a value came from.
pub const Source = enum { user, system, schema, none };

pub const Read = struct {
    value: ?Value,
    source: Source,
    /// A system database locks the key.
    locked: bool = false,
};

const Profile = struct { user: []const u8 = "user", system: []const []const u8 = &.{} };

fn readFile(a: Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch null;
}

fn profile(a: Allocator, io: std.Io, env: *const Environ.Map) Allocator.Error!Profile {
    const named = env.get("DCONF_PROFILE") orelse "user";
    const path = if (std.fs.path.isAbsolute(named)) named else try std.fmt.allocPrint(a, "/etc/dconf/profile/{s}", .{named});
    const text = readFile(a, io, path) orelse return .{};
    var p: Profile = .{};
    var system: std.ArrayList([]const u8) = .empty;
    var user_seen = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "user-db:")) {
            if (!user_seen) p.user = line["user-db:".len..];
            user_seen = true;
        } else if (std.mem.startsWith(u8, line, "system-db:")) {
            try system.append(a, line["system-db:".len..]);
        }
    }
    p.system = system.items;
    return p;
}

fn decode(a: Allocator, bytes: []const u8) ?Value {
    const boxed = gvariant.unbox(bytes) catch return null;
    return gvariant.value(a, boxed) catch null;
}

/// The default of `schema`'s `key` from the first compiled schemas that
/// hold the schema (`$GSETTINGS_SCHEMA_DIR`, then each
/// `$XDG_DATA_DIRS/glib-2.0/schemas`).
fn schemaDefault(a: Allocator, io: std.Io, env: *const Environ.Map, schema: []const u8, key: []const u8) Allocator.Error!?Value {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (env.get("GSETTINGS_SCHEMA_DIR")) |d| try dirs.append(a, d);
    var it = std.mem.splitScalar(u8, env.get("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (it.next()) |d| if (d.len > 0) try dirs.append(a, try std.fs.path.join(a, &.{ d, "glib-2.0", "schemas" }));
    for (dirs.items) |d| {
        const file = readFile(a, io, try std.fs.path.join(a, &.{ d, "gschemas.compiled" })) orelse continue;
        const root = gvdb.Table.open(file) catch continue;
        const t = (root.table(schema) catch continue) orelse continue;
        const bytes = (t.variant(key) catch continue) orelse continue;
        return decode(a, bytes);
    }
    return null;
}

/// The value of `path` (`/org/gnome/shell/enabled-extensions`), whose
/// schema and key name give its default.
pub fn read(a: Allocator, io: std.Io, env: *const Environ.Map, path: []const u8, schema: []const u8, key: []const u8) Allocator.Error!Read {
    const p = try profile(a, io, env);
    // A lock of a system database wins over the user's value.
    for (p.system) |name| {
        const file = readFile(a, io, try std.fmt.allocPrint(a, "/etc/dconf/db/{s}", .{name})) orelse continue;
        const root = gvdb.Table.open(file) catch continue;
        const locks = (root.table(".locks") catch null) orelse continue;
        if ((locks.find(path) catch null) == null) continue;
        const v = if ((root.variant(path) catch null)) |b| decode(a, b) else null;
        return .{ .value = v orelse try schemaDefault(a, io, env, schema, key), .source = .system, .locked = true };
    }
    if (try xdg.configHome(a, env)) |config| {
        if (readFile(a, io, try std.fs.path.join(a, &.{ config, "dconf", p.user }))) |file| {
            if (gvdb.Table.open(file)) |root| {
                if ((root.variant(path) catch null)) |b| if (decode(a, b)) |v| return .{ .value = v, .source = .user };
            } else |_| {}
        }
    }
    return below(a, io, env, p, path, schema, key);
}

/// What `path` reads once the user's value is reset: a system database's
/// value, else the schema default.
pub fn resetValue(a: Allocator, io: std.Io, env: *const Environ.Map, path: []const u8, schema: []const u8, key: []const u8) Allocator.Error!Read {
    return below(a, io, env, try profile(a, io, env), path, schema, key);
}

fn below(a: Allocator, io: std.Io, env: *const Environ.Map, p: Profile, path: []const u8, schema: []const u8, key: []const u8) Allocator.Error!Read {
    for (p.system) |name| {
        const file = readFile(a, io, try std.fmt.allocPrint(a, "/etc/dconf/db/{s}", .{name})) orelse continue;
        const root = gvdb.Table.open(file) catch continue;
        if ((root.variant(path) catch null)) |b| if (decode(a, b)) |v| return .{ .value = v, .source = .system };
    }
    if (try schemaDefault(a, io, env, schema, key)) |v| return .{ .value = v, .source = .schema };
    return .{ .value = null, .source = .none };
}

/// Writes `value` (null: resets) to `path` in the user database through
/// the dconf service, which writes the file and tells every reader.
pub fn write(a: Allocator, c: *dbus.Connection, path: []const u8, value: ?Value) dbus.Error!void {
    const blob = try gvariant.changeset(a, &.{.{ .key = path, .value = value }});
    _ = try c.callTyped(a, "ca.desrt.dconf", "/ca/desrt/dconf/Writer/user", writer.Change, .{dbus.Bytes{ .bytes = blob }}, struct { []const u8 }, 5000);
}

const testing = std.testing;

test "a profile lists the user database first and the system ones after" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "p", .data = "# comment\nuser-db:mine\n\nsystem-db:local\nsystem-db:site\nservice-db:x\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DCONF_PROFILE", try std.fs.path.join(arena.allocator(), &.{ dir, "p" }));
    const p = try profile(arena.allocator(), testing.io, &env);
    try testing.expectEqualStrings("mine", p.user);
    try testing.expectEqual(@as(usize, 2), p.system.len);
    try testing.expectEqualStrings("site", p.system[1]);
    try env.put("DCONF_PROFILE", "/nonexistent/profile");
    try testing.expectEqualStrings("user", (try profile(arena.allocator(), testing.io, &env)).user);
}

test "without any database the schema default of this machine is read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DCONF_PROFILE", "/nonexistent/profile");
    try env.put("XDG_CONFIG_HOME", "/nonexistent/config");
    const r = try read(arena.allocator(), testing.io, &env, "/org/gnome/shell/disable-user-extensions", "org.gnome.shell", "disable-user-extensions");
    if (r.source == .none) return error.SkipZigTest;
    try testing.expectEqual(Source.schema, r.source);
    try testing.expect(!r.value.?.boolean);
}
