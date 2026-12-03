//! The server's side of the neo-compute GNOME extension (US-082, US-084):
//! `org.neocompute.Shell1` on the session bus. The server uses the name
//! only when its owner is also the owner of `org.gnome.Shell` (decision
//! 0014, D2, T7): anyone may take a free name on the session bus, only the
//! Shell owns `org.gnome.Shell`. The extension, for its part, answers only
//! this binary (`trusted-exe`). A version other than the binary's refuses
//! every tool that depends on it.

const std = @import("std");
const dbus = @import("../wire/dbus.zig");
const extension = @import("extension.zig");
const Allocator = std.mem.Allocator;

const shell1 = dbus.ifaces.org_neocompute_Shell1;
pub const bus_name = "org.neocompute.Shell1";
pub const object_path = "/org/neocompute/Shell1";
pub const shell_name = "org.gnome.Shell";
/// The bound of one call to the extension: the Shell answers in about
/// 0.3 ms (audit 4.1); a Shell that does not answer in 1 s is stuck.
pub const timeout_ms = 1000;

/// What the extension is to this server.
pub const Status = union(enum) {
    /// The Shell's extension, at this binary's version.
    ready,
    /// Nobody owns the name: not installed, not enabled, or the Shell has
    /// not loaded it yet.
    absent,
    /// Another connection than the Shell's owns the name.
    foreign,
    /// The extension refuses this binary (its trusted-exe names another).
    denied,
    /// Its version, other than this binary's, held by value: a status is
    /// copied with the Desktop that read it.
    mismatch: Version,
    /// The bus or the Shell failed to answer.
    failed: dbus.Error,
};

/// A version string kept inside the status.
pub const Version = struct {
    buf: [96]u8 = undefined,
    len: usize = 0,

    pub fn of(s: []const u8) Version {
        var v: Version = .{ .len = @min(s.len, 96) };
        @memcpy(v.buf[0..v.len], s[0..v.len]);
        return v;
    }

    pub fn text(v: *const Version) []const u8 {
        return v.buf[0..v.len];
    }
};

pub const Box = struct { x: i32, y: i32, w: i32, h: i32 };

/// One window as ListWindows gives it, top of the stacking order first.
pub const Window = struct {
    id: u64,
    title: []const u8,
    wm_class: []const u8,
    app_id: []const u8,
    pid: u32,
    frame: Box,
    buffer: Box,
    monitor: i32,
    stack: i32,
    minimized: bool,
    focused: bool,
    workspace: i32,
    on_active_workspace: bool,
    maximized: bool,
    transient_for: u64,
    a11y_name: []const u8,
    a11y_path: []const u8,
    kind: u32,
    skip_taskbar: bool,
    /// Mutter's suspend state: 1 active, 2 hidden, 3 suspended (hidden for
    /// 3 s: its client gets no frame callback and draws nothing), 0 when
    /// this Mutter has none.
    suspend_state: u32,
};

pub const suspended: u32 = 3;

/// Meta.WindowType values.
pub const WindowType = struct {
    pub const normal = 0;
    pub const desktop = 1;
    pub const dock = 2;
    pub const dialog = 3;
    pub const modal_dialog = 4;
    pub const toolbar = 5;
    pub const menu = 6;
    pub const utility = 7;
    pub const splashscreen = 8;
    pub const dropdown_menu = 9;
    pub const popup_menu = 10;
    pub const tooltip = 11;
    pub const notification = 12;
    pub const combo = 13;
    pub const dnd = 14;
    pub const override_other = 15;
};

/// Whether a window type is one `window_list` shows, as a Windows
/// top-level window with a title that is not a tool window.
pub fn listed(w: Window) bool {
    return switch (w.kind) {
        WindowType.normal, WindowType.dialog, WindowType.modal_dialog, WindowType.utility => w.title.len > 0,
        else => false,
    };
}

/// Whether a window is a transient popup (menu, tooltip): Chromium's
/// occlusion tracker ignores them, as on Windows.
pub fn popup(w: Window) bool {
    return switch (w.kind) {
        WindowType.menu, WindowType.dropdown_menu, WindowType.popup_menu, WindowType.tooltip, WindowType.notification, WindowType.combo, WindowType.dnd, WindowType.override_other => true,
        else => false,
    };
}

pub const Monitor = struct { geometry: Box, work: Box, scale: f64 };

/// The extension's status as seen through connection `c`. `owner_buf`
/// holds the unique name of a ready extension (`owner_len`).
pub fn probe(a: Allocator, c: *dbus.Connection, owner_buf: []u8, owner_len: *usize) Status {
    const owner = (c.ownerOf(a, bus_name, timeout_ms) catch |e| return .{ .failed = e }) orelse return .absent;
    const shell = (c.ownerOf(a, shell_name, timeout_ms) catch |e| return .{ .failed = e }) orelse return .foreign;
    if (!std.mem.eql(u8, owner, shell)) return .foreign;
    const got = c.callTyped(a, owner, object_path, shell1.Version, .{}, struct { []const u8 }, timeout_ms) catch |e| return classify(c, e);
    if (!std.mem.eql(u8, got[0], extension.version)) return .{ .mismatch = .of(got[0]) };
    if (owner.len > owner_buf.len) return .foreign;
    @memcpy(owner_buf[0..owner.len], owner);
    owner_len.* = owner.len;
    return .ready;
}

/// A failed call: AccessDenied means the extension refuses this binary,
/// ServiceUnknown that the name went away.
pub fn classify(c: *const dbus.Connection, e: dbus.Error) Status {
    if (e == error.RemoteError) {
        if (std.mem.eql(u8, c.errorName(), "org.freedesktop.DBus.Error.AccessDenied")) return .denied;
        if (std.mem.eql(u8, c.errorName(), "org.freedesktop.DBus.Error.ServiceUnknown") or
            std.mem.eql(u8, c.errorName(), "org.freedesktop.DBus.Error.NameHasNoOwner") or
            std.mem.eql(u8, c.errorName(), "org.freedesktop.DBus.Error.UnknownObject")) return .absent;
    }
    return .{ .failed = e };
}

/// The cause of an unusable extension, for "Linux (gnome) : <capacité>
/// indisponible, <cause>. <action suivante>." (FR-06).
pub fn cause(s: Status) struct { []const u8, []const u8 } {
    return switch (s) {
        .ready => .{ "", "" },
        .absent => .{ "extension GNOME absente", "Lance neo-compute setup puis reconnecte-toi." },
        .foreign => .{ "org.neocompute.Shell1 n'appartient pas à GNOME Shell", "Ferme le processus qui a pris ce nom, puis relance neo-compute." },
        .denied => .{ "l'extension GNOME n'accepte pas ce binaire (trusted-exe)", "Relance neo-compute setup avec ce binaire puis reconnecte-toi." },
        .mismatch => .{ "extension GNOME d'une autre version", "Relance neo-compute setup puis reconnecte-toi." },
        .failed => .{ "GNOME Shell ne répond pas", "Réessaie dans un instant." },
    };
}

/// The extension's connection, by the unique name `probe` verified: a
/// call never goes to a name that changed owner since.
pub const Peer = struct { c: *dbus.Connection, dest: []const u8 };

pub fn listWindows(a: Allocator, p: Peer) dbus.Error![]const Window {
    return (try p.c.callTyped(a, p.dest, object_path, shell1.ListWindows, .{}, struct { []const Window }, timeout_ms))[0];
}

pub fn activate(a: Allocator, p: Peer, id: u64) dbus.Error!bool {
    return (try p.c.callTyped(a, p.dest, object_path, shell1.Activate, .{id}, struct { bool }, timeout_ms))[0];
}

/// For `ms`, a window of `pid` or of a descendant that maps takes no focus
/// (US-123); `ms` 0 ends it.
pub fn keepBehind(a: Allocator, p: Peer, pid: u32, ms: u32) dbus.Error!void {
    _ = try p.c.callTyped(a, p.dest, object_path, shell1.KeepBehind, .{ pid, ms }, struct {}, timeout_ms);
}

pub fn place(a: Allocator, p: Peer, id: u64, frame: Box) dbus.Error!?Box {
    const r = try p.c.callTyped(a, p.dest, object_path, shell1.Place, .{ id, frame }, struct { bool, Box }, timeout_ms);
    return if (r[0]) r[1] else null;
}

pub fn setState(a: Allocator, p: Peer, id: u64, state: []const u8) dbus.Error!?Box {
    const r = try p.c.callTyped(a, p.dest, object_path, shell1.SetState, .{ id, state }, struct { bool, Box }, timeout_ms);
    return if (r[0]) r[1] else null;
}

pub fn close(a: Allocator, p: Peer, id: u64) dbus.Error!bool {
    return (try p.c.callTyped(a, p.dest, object_path, shell1.Close, .{id}, struct { bool }, timeout_ms))[0];
}

pub fn pointer(a: Allocator, p: Peer) dbus.Error![2]i32 {
    const r = try p.c.callTyped(a, p.dest, object_path, shell1.Pointer, .{}, struct { i32, i32 }, timeout_ms);
    return .{ r[0], r[1] };
}

pub fn monitors(a: Allocator, p: Peer) dbus.Error![]const Monitor {
    return (try p.c.callTyped(a, p.dest, object_path, shell1.Monitors, .{}, struct { []const Monitor }, timeout_ms))[0];
}

/// Where text from the Shell's input method would go (US-092): the
/// statuses of TextInput, CommitText and ForwardKey.
pub const TextInput = enum(u32) { ready = 0, no_field = 1, shell = 2, no_window = 3, moved = 4, _ };

pub fn textInput(a: Allocator, p: Peer) dbus.Error!TextInput {
    return @fromBackingInt(@intCast((try p.c.callTyped(a, p.dest, object_path, shell1.TextInput, .{}, struct { u32 }, timeout_ms))[0]));
}

pub fn commitText(a: Allocator, p: Peer, text: []const u8) dbus.Error!TextInput {
    return @fromBackingInt(@intCast((try p.c.callTyped(a, p.dest, object_path, shell1.CommitText, .{text}, struct { u32 }, timeout_ms))[0]));
}

/// The status, and whether the client answered the key (its surrounding
/// text or its focus changed) before the extension's 150 ms ran out.
pub fn forwardKey(a: Allocator, p: Peer, keysym: u32, code: u32) dbus.Error!struct { TextInput, bool } {
    const r = try p.c.callTyped(a, p.dest, object_path, shell1.ForwardKey, .{ keysym, code }, struct { u32, bool }, timeout_ms);
    return .{ @fromBackingInt(@intCast(r[0])), r[1] };
}

pub const DeviceStat = struct { name: []const u8, physical: bool, node: []const u8, count: u32 };

pub fn inputStats(a: Allocator, p: Peer) dbus.Error![]const DeviceStat {
    return (try p.c.callTyped(a, p.dest, object_path, shell1.InputStats, .{}, struct { []const DeviceStat }, timeout_ms))[0];
}

pub fn resetInputStats(a: Allocator, p: Peer) dbus.Error!void {
    _ = try p.c.callTyped(a, p.dest, object_path, shell1.ResetInputStats, .{}, struct {}, timeout_ms);
}

/// The kill switch's sequence (A24): `seq` grows by one at each switch to
/// a physical device and is never reset; `last_ms` is the Clutter time of
/// the event that made the last one (CLOCK_MONOTONIC, ms).
pub const InputState = struct { seq: u64, last_ms: u64 };

pub fn inputState(a: Allocator, p: Peer) dbus.Error!InputState {
    const r = try p.c.callTyped(a, p.dest, object_path, shell1.InputState, .{}, struct { u64, u64 }, timeout_ms);
    return .{ .seq = r[0], .last_ms = r[1] };
}

/// An input device of the seat, as Clutter sees it.
pub const Device = struct { name: []const u8, node: []const u8, kind: []const u8, physical: bool };

pub fn devices(a: Allocator, p: Peer) dbus.Error![]const Device {
    return (try p.c.callTyped(a, p.dest, object_path, shell1.Devices, .{}, struct { []const Device }, timeout_ms))[0];
}
