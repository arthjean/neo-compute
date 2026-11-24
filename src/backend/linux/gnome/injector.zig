//! Injected input for the GNOME selftest controls and the A24 probe
//! (US-083, US-084): a Mutter RemoteDesktop session and its EI context,
//! the absolute pointer and the keyboard. Test and probe code: the
//! server's own input path is EP-024's.

const std = @import("std");
const dbus = @import("../wire/dbus.zig");
const ei = @import("../wire/ei.zig");
const sock = @import("../wire/sock.zig");
const Allocator = std.mem.Allocator;

const rd = dbus.ifaces.org_gnome_Mutter_RemoteDesktop;
const rds = dbus.ifaces.org_gnome_Mutter_RemoteDesktop_Session;
const mutter_rd = "org.gnome.Mutter.RemoteDesktop";

/// An evdev key nothing of the session binds (KEY_F15).
pub const quiet_key = 185;

pub const Injector = struct {
    arena: std.heap.ArenaAllocator,
    bus: *dbus.Connection,
    session: []const u8,
    ctx: ei.Context,
    abs: *ei.Device,
    kbd: *ei.Device,
    problem: []const u8 = "",

    pub fn open(gpa: Allocator, bus: *dbus.Connection, why: *[]const u8) ?Injector {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const a = arena.allocator();
        const session = (bus.callTyped(a, mutter_rd, "/org/gnome/Mutter/RemoteDesktop", rd.CreateSession, .{}, struct { dbus.ObjectPath }, 1000) catch {
            why.* = "CreateSession refused";
            arena.deinit();
            return null;
        })[0].path;
        _ = bus.callTyped(a, mutter_rd, session, rds.Start, .{}, struct {}, 1000) catch {
            why.* = "Start refused";
            arena.deinit();
            return null;
        };
        const Entry = dbus.DictEntry([]const u8, dbus.Variant);
        const fd = (bus.callTyped(a, mutter_rd, session, rds.ConnectToEIS, .{@as([]const Entry, &.{})}, struct { dbus.Fd }, 1000) catch {
            why.* = "ConnectToEIS refused";
            arena.deinit();
            return null;
        })[0].fd;
        var ctx = ei.Context.init(gpa, fd, &.{ .pointer_absolute, .button, .keyboard }) catch {
            why.* = "EI context";
            arena.deinit();
            return null;
        };
        ctx.waitReady(sock.deadlineIn(3000)) catch {
            why.* = "EIS setup";
            ctx.deinit();
            arena.deinit();
            return null;
        };
        const abs = ctx.waitDevice(.pointer_absolute, sock.deadlineIn(3000)) catch {
            why.* = "no absolute pointer";
            ctx.deinit();
            arena.deinit();
            return null;
        };
        const kbd = ctx.waitDevice(.keyboard, sock.deadlineIn(3000)) catch {
            why.* = "no keyboard";
            ctx.deinit();
            arena.deinit();
            return null;
        };
        ctx.start(abs) catch {};
        ctx.start(kbd) catch {};
        return .{ .arena = arena, .bus = bus, .session = session, .ctx = ctx, .abs = abs, .kbd = kbd };
    }

    pub fn moveTo(i: *Injector, x: f32, y: f32) ei.Error!void {
        try i.ctx.moveTo(i.abs, x, y);
        try i.ctx.frame(i.abs, ei.Context.nowUs());
    }

    pub fn tap(i: *Injector, code: u32) ei.Error!void {
        for ([_]bool{ true, false }) |press| {
            try i.ctx.key(i.kbd, code, press);
            try i.ctx.frame(i.kbd, ei.Context.nowUs());
        }
    }

    pub fn key(i: *Injector, code: u32, press: bool) ei.Error!void {
        try i.ctx.key(i.kbd, code, press);
        try i.ctx.frame(i.kbd, ei.Context.nowUs());
    }

    pub fn close(i: *Injector) void {
        i.ctx.stop(i.abs) catch {};
        i.ctx.stop(i.kbd) catch {};
        i.ctx.close();
        i.ctx.deinit();
        _ = i.bus.callTyped(i.arena.allocator(), mutter_rd, i.session, rds.Stop, .{}, struct {}, 1000) catch {};
        i.arena.deinit();
    }
};
