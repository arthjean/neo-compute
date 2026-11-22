//! `neo-compute setup` and `neo-compute setup --uninstall` (US-082;
//! decision 0014, D2 and P4). `setup` writes the embedded extension into
//! `$XDG_DATA_HOME/gnome-shell/extensions/neo-compute@local/`, with this
//! binary's canonical path in its `trusted-exe` file, and adds the UUID to
//! `org.gnome.shell enabled-extensions` through the dconf service. It
//! changes nothing else (FR-54): never `disable-user-extensions`, which it
//! only reports. `--uninstall` removes the UUID and the folder. Running
//! either twice leaves the same state. The server never runs it (D2).

const std = @import("std");
const linux = std.os.linux;
const dbus = @import("../wire/dbus.zig");
const xdg = @import("../common/xdg.zig");
const dconf = @import("dconf.zig");
const extension = @import("extension.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const enabled_path = "/org/gnome/shell/enabled-extensions";
pub const disabled_path = "/org/gnome/shell/disable-user-extensions";

pub const user_extensions_off = "Les extensions utilisateur sont désactivées dans GNOME : active-les dans Extensions, puis relance neo-compute setup.";
pub const relogin = "Reconnecte-toi pour charger l'extension : GNOME sous Wayland ne recharge pas le Shell.";
pub const accessibility_note = "at-spi2-core écrira org.gnome.desktop.interface toolkit-accessibility=true quand neo-compute s'abonnera aux événements d'accessibilité (décision 0014, D13) : neo-compute ne remet jamais cette clé à false.";

/// The extension's folder.
pub fn folder(a: Allocator, map: *const Environ.Map) !?[]const u8 {
    const data = try xdg.dataHome(a, map) orelse return null;
    return try std.fs.path.join(a, &.{ data, "gnome-shell", "extensions", extension.uuid });
}

/// This binary's canonical path, as `/proc/<pid>/exe` names it.
pub fn selfPath(buf: []u8) ?[]const u8 {
    const n = linux.readlink("/proc/self/exe", buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    const p = buf[0..n];
    return if (std.mem.endsWith(u8, p, " (deleted)")) null else p;
}

fn enabledList(a: Allocator, io: std.Io, map: *const Environ.Map) !dconf.Read {
    return dconf.read(a, io, map, enabled_path, "org.gnome.shell", "enabled-extensions");
}

fn sameList(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// What GNOME Shell reports of the extension: loaded at this binary's
/// version, loaded at another, or not loaded.
const Loaded = union(enum) { current, other: []const u8, none, no_shell };

fn loaded(a: Allocator, c: *dbus.Connection) Loaded {
    const Entry = dbus.DictEntry([]const u8, dbus.Variant);
    const ext = dbus.ifaces.org_gnome_Shell_Extensions;
    const info = (c.callTyped(a, "org.gnome.Shell", "/org/gnome/Shell", ext.GetExtensionInfo, .{@as([]const u8, extension.uuid)}, struct { []const Entry }, 2000) catch return .no_shell)[0];
    var version: []const u8 = "";
    var state: f64 = 0;
    for (info) |e| {
        if (std.mem.eql(u8, e.key, "version-name")) version = e.value.as([]const u8) catch "";
        if (std.mem.eql(u8, e.key, "state")) state = e.value.as(f64) catch 0;
    }
    // ExtensionState.ACTIVE is 1.
    if (info.len == 0 or state != 1) return .none;
    if (!std.mem.eql(u8, version, extension.version)) return .{ .other = version };
    return .current;
}

pub fn run(gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer, uninstall: bool) u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    return (if (uninstall) remove(a, gpa, io, map, out) else install(a, gpa, io, map, out)) catch |e| {
        out.print("neo-compute setup : échec ({t}).\n", .{e}) catch {};
        return 1;
    };
}

fn install(a: Allocator, gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer) !u8 {
    const dir = try folder(a, map) orelse {
        try out.writeAll("Ni XDG_DATA_HOME ni HOME : aucun dossier où installer l'extension.\n");
        return 1;
    };
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = selfPath(&exe_buf) orelse {
        try out.writeAll("Chemin de ce binaire illisible dans /proc/self/exe : relance neo-compute setup depuis le binaire installé.\n");
        return 1;
    };
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    for (extension.files) |f| try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, f.name }), .data = f.data });
    // A build without test hooks leaves none of a previous one behind.
    if (!extension.has_test_hooks) for ([_][]const u8{ "testHooks.js", "benchGuard.js", "org.neocompute.Shell1.Test.xml" }) |name|
        cwd.deleteFile(io, try std.fs.path.join(a, &.{ dir, name })) catch {};
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "metadata.json" }), .data = extension.metadata });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "trusted-exe" }), .data = try std.fmt.allocPrint(a, "{s}\n", .{exe}) });
    try out.print("Extension {s} {s} écrite dans {s} ; seul {s} peut l'appeler.\n", .{ extension.uuid, extension.version, dir, exe });

    var bus = dbus.Connection.session(gpa, map, 2000) catch {
        try out.writeAll("Bus de session introuvable : lance neo-compute setup depuis ta session graphique pour activer l'extension.\n");
        return 1;
    };
    defer bus.deinit();

    const disabled = try dconf.read(a, io, map, disabled_path, "org.gnome.shell", "disable-user-extensions");
    if (disabled.value) |v| if (v == .boolean and v.boolean) try out.print("{s}\n", .{user_extensions_off});

    const enabled = try enabledList(a, io, map);
    const current: []const []const u8 = if (enabled.value) |v| (if (v == .strings) v.strings else &.{}) else &.{};
    if (contains(current, extension.uuid)) {
        try out.print("{s} est déjà dans org.gnome.shell enabled-extensions.\n", .{extension.uuid});
    } else {
        if (enabled.locked) try out.writeAll("org.gnome.shell enabled-extensions est verrouillée par une base dconf du système : l'activation n'aura pas d'effet.\n");
        var list: std.ArrayList([]const u8) = .empty;
        try list.appendSlice(a, current);
        try list.append(a, extension.uuid);
        dconf.write(a, &bus, enabled_path, .{ .strings = list.items }) catch |e| {
            try out.print("Le service dconf a refusé l'écriture ({s}) : extension installée mais pas activée.\n", .{dbus.describe(e)});
            return 1;
        };
        try out.print("{s} ajouté à org.gnome.shell enabled-extensions.\n", .{extension.uuid});
    }
    switch (loaded(a, &bus)) {
        .current => try out.print("GNOME Shell a chargé l'extension à la version {s}.\n", .{extension.version}),
        .other => |v| try out.print("GNOME Shell a chargé la version {s}, pas {s}. {s}\n", .{ v, extension.version, relogin }),
        .none, .no_shell => try out.print("{s}\n", .{relogin}),
    }
    try out.print("{s}\n", .{accessibility_note});
    return 0;
}

fn remove(a: Allocator, gpa: Allocator, io: std.Io, map: *const Environ.Map, out: *std.Io.Writer) !u8 {
    const enabled = try enabledList(a, io, map);
    const current: []const []const u8 = if (enabled.value) |v| (if (v == .strings) v.strings else &.{}) else &.{};
    var code: u8 = 0;
    if (contains(current, extension.uuid)) {
        var list: std.ArrayList([]const u8) = .empty;
        for (current) |x| if (!std.mem.eql(u8, x, extension.uuid)) try list.append(a, x);
        var bus = dbus.Connection.session(gpa, map, 2000) catch {
            try out.writeAll("Bus de session introuvable : lance neo-compute setup --uninstall depuis ta session graphique.\n");
            return 1;
        };
        defer bus.deinit();
        // The list a reset gives back (the schema's, or a system
        // database's) is restored as a reset: the key follows its default
        // again, as before setup wrote it.
        const fallback = try dconf.resetValue(a, io, map, enabled_path, "org.gnome.shell", "enabled-extensions");
        const fallback_list: []const []const u8 = if (fallback.value) |v| (if (v == .strings) v.strings else &.{}) else &.{};
        const reset = !enabled.locked and sameList(list.items, fallback_list);
        if (dconf.write(a, &bus, enabled_path, if (reset) null else .{ .strings = list.items })) {
            try out.print("{s} retiré de org.gnome.shell enabled-extensions.\n", .{extension.uuid});
        } else |e| {
            try out.print("Le service dconf a refusé l'écriture ({s}).\n", .{dbus.describe(e)});
            code = 1;
        }
    } else try out.print("{s} n'est pas dans org.gnome.shell enabled-extensions.\n", .{extension.uuid});
    if (try folder(a, map)) |dir| {
        std.Io.Dir.cwd().deleteTree(io, dir) catch |e| {
            try out.print("{s} n'a pas pu être supprimé ({t}).\n", .{ dir, e });
            return 1;
        };
        try out.print("{s} supprimé (s'il existait).\n", .{dir});
    }
    return code;
}
