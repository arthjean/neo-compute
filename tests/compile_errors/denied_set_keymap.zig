//! `RemoteDesktop.Session.SetKeymap` written by hand fails the build
//! (US-091, FR-61): it crashes Mutter 51.1, and the server follows the
//! layout the EI keyboard publishes instead.
const std = @import("std");
const dbus = @import("dbus");

const set_keymap: dbus.Method = .{ .interface = "org.gnome.Mutter.RemoteDesktop.Session", .member = "SetKeymap", .in = "a{sv}", .out = "" };

export fn keymap() void {
    var fds: std.ArrayList(i32) = .empty;
    const Entry = dbus.DictEntry([]const u8, dbus.Variant);
    _ = dbus.buildCall(std.heap.page_allocator, 1, 0, "org.gnome.Mutter.RemoteDesktop", "/org/gnome/Mutter/RemoteDesktop/Session/x", set_keymap, .{@as([]const Entry, &.{})}, &fds) catch {};
}
