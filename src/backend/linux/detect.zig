//! Which compositor family the session runs, and what it offers (US-081,
//! T1). GNOME when `org.gnome.Mutter.RemoteDesktop` is on the session bus,
//! KDE when `org.kde.KWin` is, wlroots when `SWAYSOCK` is set or the
//! compositor advertises `zwlr_virtual_pointer_manager_v1` or
//! `ext_image_copy_capture_manager_v1`, unknown otherwise. The version is
//! read from the compositor (GNOME Shell's `ShellVersion`, KWin's support
//! information, sway's IPC) and checked against those decision 0014, P6
//! measured: GNOME 50 and 51, Plasma 6.8, sway 1.12, labwc 0.20. Another
//! version is named in the table, and the server goes on with what it
//! detects.

const std = @import("std");
const dbus = @import("wire/dbus.zig");
const wl = @import("wire/wayland.zig");
const sock = @import("wire/sock.zig");
const capabilities = @import("capabilities.zig");
const shell = @import("gnome/shell.zig");
const screencast = @import("gnome/screencast.zig");
const extension = @import("gnome/extension.zig");
const kde_status = @import("kde/desktop.zig").Status;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Family = capabilities.Family;

pub const Detected = struct {
    family: Family = .inconnue,
    wayland: bool = false,
    x11_only: bool = false,
    /// The compositor's name and version, `?` when unread.
    compositor: []const u8 = "?",
    version: []const u8 = "?",
    supported: bool = false,
    /// Services and globals the capability rows depend on.
    remote_desktop: bool = false,
    screencast: bool = false,
    kwin: bool = false,
    virtual_pointer: bool = false,
    virtual_keyboard: bool = false,
    image_copy: bool = false,
    screencopy: bool = false,
    toplevel_capture: bool = false,
    foreign_toplevel_list: bool = false,
    wlr_toplevel: bool = false,
    data_control: bool = false,
};

const supported_versions = [_]struct { Family, []const u8, []const []const u8 }{
    .{ .gnome, "GNOME Shell", &.{ "50", "51" } },
    .{ .kde, "KWin", &.{"6.8"} },
    .{ .wlroots, "sway", &.{"1.12"} },
    .{ .wlroots, "labwc", &.{"0.20"} },
};

/// Whether `version` is one P6 covers for `compositor`: its major (GNOME)
/// or major.minor (the others) is listed.
pub fn isSupported(compositor: []const u8, version: []const u8) bool {
    for (supported_versions) |s| {
        if (!std.mem.eql(u8, s[1], compositor)) continue;
        for (s[2]) |v| {
            if (!std.mem.startsWith(u8, version, v)) continue;
            if (version.len == v.len or version[v.len] == '.') return true;
        }
    }
    return false;
}

pub fn supportedList(compositor: []const u8) []const u8 {
    if (std.mem.eql(u8, compositor, "GNOME Shell")) return "50, 51";
    if (std.mem.eql(u8, compositor, "KWin")) return "6.8";
    if (std.mem.eql(u8, compositor, "sway")) return "1.12";
    if (std.mem.eql(u8, compositor, "labwc")) return "0.20";
    return "aucune";
}

fn hasOwner(a: Allocator, c: *dbus.Connection, name: []const u8) bool {
    return (c.ownerOf(a, name, 500) catch null) != null;
}

/// The value after "KWin version: " in KWin's support information.
fn kwinVersion(text: []const u8) ?[]const u8 {
    const key = "KWin version: ";
    const at = std.mem.indexOf(u8, text, key) orelse return null;
    const rest = text[at + key.len ..];
    return std.mem.trim(u8, rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len], " \r");
}

/// sway's version through its IPC (GET_VERSION, message type 7).
fn swayVersion(a: Allocator, path: []const u8) ?[]const u8 {
    const fd = sock.connectUnix(path, false) catch return null;
    defer _ = std.os.linux.close(fd);
    var msg: [14]u8 = undefined;
    @memcpy(msg[0..6], "i3-ipc");
    std.mem.writeInt(u32, msg[6..10], 0, .little);
    std.mem.writeInt(u32, msg[10..14], 7, .little);
    sock.sendAll(fd, &msg, &.{}) catch return null;
    // The reply: the same 14-byte header, then its JSON.
    var got: std.ArrayList(u8) = .empty;
    var fds: std.ArrayList(i32) = .empty;
    defer sock.closeAll(fds.items);
    const deadline = sock.deadlineIn(500);
    var buf: [4096]u8 = undefined;
    while (true) {
        if (got.items.len >= 14) {
            if (!std.mem.eql(u8, got.items[0..6], "i3-ipc")) return null;
            const len = std.mem.readInt(u32, got.items[6..10], .little);
            if (len > 64 * 1024) return null;
            if (got.items.len >= 14 + len) break;
        }
        const n = sock.recvSome(fd, &buf, &fds, a, deadline) catch return null;
        if (n == 0) return null;
        got.appendSlice(a, buf[0..n]) catch return null;
    }
    const body = got.items[14..][0..std.mem.readInt(u32, got.items[6..10], .little)];
    const Reply = struct { human_readable: []const u8 = "" };
    const r = std.json.parseFromSliceLeaky(Reply, a, body, .{ .ignore_unknown_fields = true }) catch return null;
    // "1.12" or "1.12-dev": the release part.
    return r.human_readable[0 .. std.mem.indexOfAny(u8, r.human_readable, " -") orelse r.human_readable.len];
}

/// Reads the session: environment, session bus, Wayland registry.
pub fn detect(a: Allocator, gpa: Allocator, env: *const Environ.Map, bus: ?*dbus.Connection) Detected {
    var d: Detected = .{};
    d.wayland = env.get("WAYLAND_DISPLAY") != null;
    d.x11_only = !d.wayland and env.get("DISPLAY") != null;
    if (bus) |c| {
        if (hasOwner(a, c, "org.gnome.Mutter.RemoteDesktop")) {
            d.family = .gnome;
            d.remote_desktop = true;
            d.screencast = hasOwner(a, c, "org.gnome.Mutter.ScreenCast");
            d.compositor = "GNOME Shell";
            if (c.getProperty(a, shell.shell_name, "/org/gnome/Shell", dbus.ifaces.org_gnome_Shell.ShellVersion, []const u8, 500)) |v| d.version = v else |_| {}
        } else if (hasOwner(a, c, "org.kde.KWin")) {
            d.family = .kde;
            d.kwin = true;
            d.compositor = "KWin";
            if (c.callTyped(a, "org.kde.KWin", "/KWin", dbus.ifaces.org_kde_KWin.supportInformation, .{}, struct { []const u8 }, 1000)) |r| {
                if (kwinVersion(r[0])) |v| d.version = v;
            } else |_| {}
        }
    }
    if (d.wayland) {
        if (wl.Connection.connect(gpa, env)) |conn| {
            var w = conn;
            defer w.deinit();
            if (w.readRegistry(sock.deadlineIn(1000))) {
                d.virtual_pointer = w.global("zwlr_virtual_pointer_manager_v1") != null;
                d.virtual_keyboard = w.global("zwp_virtual_keyboard_manager_v1") != null;
                d.image_copy = w.global("ext_image_copy_capture_manager_v1") != null;
                d.screencopy = w.global("zwlr_screencopy_manager_v1") != null;
                d.toplevel_capture = w.global("ext_foreign_toplevel_image_capture_source_manager_v1") != null;
                d.foreign_toplevel_list = w.global("ext_foreign_toplevel_list_v1") != null;
                d.wlr_toplevel = w.global("zwlr_foreign_toplevel_manager_v1") != null;
                d.data_control = w.global("ext_data_control_manager_v1") != null or w.global("zwlr_data_control_manager_v1") != null;
            } else |_| {}
        } else |_| {}
    }
    if (d.family == .inconnue and (env.get("SWAYSOCK") != null or d.virtual_pointer or d.image_copy)) {
        d.family = .wlroots;
        if (env.get("SWAYSOCK")) |path| {
            d.compositor = "sway";
            if (swayVersion(a, path)) |v| d.version = v;
        } else if (std.mem.indexOf(u8, env.get("XDG_CURRENT_DESKTOP") orelse "", "labwc") != null) {
            d.compositor = "labwc";
        } else d.compositor = "wlroots";
    }
    d.supported = isSupported(d.compositor, d.version);
    return d;
}

/// The extension's state for the table under GNOME.
pub const Helper = struct {
    status: shell.Status = .absent,
    /// libpipewire loads (US-097): ScreenCast's frames can be read.
    pipewire: bool = true,
    /// The persistent KWin script under KDE (US-106).
    script: kde_status = .ready,
    /// `--physical-input` under KDE (P2).
    physical: Physical = .off,
};

/// Where a KDE server reads the user's gestures from.
pub const Physical = enum {
    /// No `--physical-input evdev`: real input is refused (P2).
    off,
    /// `--physical-input evdev` with at least one pointer read.
    evdev,
    /// `--physical-input simulated` in a test bench (P12).
    simulated,
    /// `--physical-input evdev`, and no pointer this process may read.
    unreadable,
};

/// P2: under KDE real input needs `--physical-input evdev`.
pub const no_evdev_kde = "Entrée réelle indisponible sous KDE : aucun kill switch sans --physical-input evdev (lecture des seules souris dans /dev/input). Relance neo-compute avec cette option si tu l'acceptes.";
/// US-121: `--physical-input evdev` with no pointer readable.
pub const unreadable_pointers = "Lecture des souris refusée : ajoute la règle udev du README de neo-compute, qui ne donne que la lecture des souris et des pavés tactiles.";

/// The capability table of a detected session.
pub fn compose(d: Detected, keyboard_layouts: bool, helper: Helper) capabilities.Table {
    var t: capabilities.Table = .{ .family = d.family, .x11_only = d.x11_only, .keyboard = keyboard_layouts };
    if (d.family == .inconnue) {
        t.setVersion("{s}", .{if (d.x11_only) "session X11" else if (d.wayland) "compositeur Wayland inconnu" else "aucun compositeur"});
    } else if (d.supported) {
        t.setVersion("{s} {s} (pris en charge : {s})", .{ d.compositor, d.version, supportedList(d.compositor) });
    } else {
        t.setVersion("{s} {s}, version hors de celles mesurées ({s}) : capacités détectées seulement", .{ d.compositor, d.version, supportedList(d.compositor) });
    }
    const x11 = "session X11";
    if (d.x11_only) {
        inline for (@typeInfo(capabilities.Cap).@"enum".field_names) |n| t.noWith(@field(capabilities.Cap, n), x11, capabilities.x11_text);
        return t;
    }
    switch (d.family) {
        .gnome => composeGnome(&t, d, helper),
        .kde => composeKde(&t, d, helper),
        .wlroots => composeWlroots(&t, d, helper),
        .inconnue => {
            const why = "compositeur non reconnu (ni GNOME, ni KDE, ni wlroots)";
            const next = "Ouvre une session GNOME, KDE ou sway.";
            inline for (@typeInfo(capabilities.Cap).@"enum".field_names) |n| t.no(@field(capabilities.Cap, n), why, next);
        },
    }
    return t;
}

/// PRD, edge case 3: without the extension nothing detects the user's
/// gestures, so real input is refused (P1).
pub const no_kill_switch = "Entrée réelle indisponible : sans l'extension GNOME, aucun kill switch ne peut détecter tes gestes. Lance neo-compute setup puis reconnecte-toi.";

fn composeGnome(t: *capabilities.Table, d: Detected, helper: Helper) void {
    const ready = helper.status == .ready;
    const why, const next = shell.cause(helper.status);
    const dependent = [_]capabilities.Cap{ .helper, .window_list, .window_manage, .pointer_position, .physical_input, .text };
    var mismatch_buf: [capabilities.max_text]u8 = undefined;
    const mismatch: ?[]const u8 = switch (helper.status) {
        // US-082: every tool that depends on it names both versions.
        .mismatch => |*v| std.fmt.bufPrint(&mismatch_buf, "Extension GNOME de version {s}, serveur {s} : relance neo-compute setup puis reconnecte-toi.", .{ v.text(), extension.version }) catch null,
        else => null,
    };
    if (ready) {
        t.yes(.helper, "extension {s} {s}", .{ extension.uuid, extension.version });
        t.yes(.window_list, "extension, empilement de Mutter", .{});
        t.yes(.window_manage, "extension, sans changer le focus", .{});
        t.yes(.pointer_position, "extension, global.get_pointer", .{});
        t.yes(.physical_input, "extension, périphérique d'origine de chaque entrée (A24)", .{});
        t.yes(.text, "méthode de saisie de GNOME Shell, text-input-v3 (A26 bis)", .{});
    } else if (mismatch) |text| {
        for (dependent) |c| t.noWith(c, why, text);
    } else for (dependent) |c| t.no(c, why, next);
    if (!d.remote_desktop) {
        t.no(.pointer, "org.gnome.Mutter.RemoteDesktop absent", "Ouvre une session GNOME sous Wayland.");
        t.no(.keyboard, "org.gnome.Mutter.RemoteDesktop absent", "Ouvre une session GNOME sous Wayland.");
        t.no(.clipboard, "org.gnome.Mutter.RemoteDesktop absent", "Ouvre une session GNOME sous Wayland.");
    } else if (!ready) {
        t.noWith(.pointer, "sans l'extension, aucun kill switch (P1)", mismatch orelse no_kill_switch);
        t.noWith(.keyboard, "sans l'extension, aucun kill switch (P1)", mismatch orelse no_kill_switch);
        t.yes(.clipboard, "Mutter RemoteDesktop", .{});
    } else {
        t.yes(.pointer, "Mutter RemoteDesktop, EI", .{});
        t.yes(.keyboard, "Mutter RemoteDesktop, EI, disposition XKB du clavier EI", .{});
        t.yes(.clipboard, "Mutter RemoteDesktop", .{});
    }
    // Probe A25 found the extension's capture too slow (US-095): only
    // ScreenCast captures, read through libpipewire (US-097).
    if (d.screencast and !helper.pipewire) {
        t.noWith(.screen_capture, "libpipewire introuvable", screencast.missing_text);
        t.noWith(.window_capture, "libpipewire introuvable", screencast.missing_text);
    } else if (d.screencast) {
        t.yes(.screen_capture, "Mutter ScreenCast, libpipewire 0.3 (indicateur de partage d'écran allumé, D11)", .{});
        t.yes(.window_capture, "Mutter ScreenCast, RecordWindow, libpipewire 0.3", .{});
    } else {
        t.no(.screen_capture, "org.gnome.Mutter.ScreenCast absent", "Ouvre une session GNOME sous Wayland.");
        t.no(.window_capture, "org.gnome.Mutter.ScreenCast absent", "Ouvre une session GNOME sous Wayland.");
    }
}

/// Under KDE without the script, nothing detects the user's gestures (P2).
pub const no_kill_switch_kde = "Entrée réelle indisponible : sans le script KWin de neo-compute, aucun kill switch ne peut détecter tes gestes. Vérifie que KWin accepte les scripts, puis relance neo-compute.";

fn composeKde(t: *capabilities.Table, d: Detected, helper: Helper) void {
    _ = d;
    t.yes(.screen_capture, "KWin ScreenShot2", .{});
    t.yes(.window_capture, "KWin ScreenShot2", .{});
    t.yes(.clipboard, "ext-data-control", .{});
    if (helper.script == .ready) {
        t.yes(.window_list, "script KWin, stackingOrder", .{});
        t.yes(.window_manage, "script KWin", .{});
        t.yes(.pointer_position, "script KWin, workspace.cursorPos (A28)", .{});
        t.yes(.helper, "script KWin chargé par /Scripting", .{});
        switch (helper.physical) {
            .evdev, .simulated => {
                t.yes(.pointer, "KWin EIS, kill switch evdev", .{});
                t.yes(.keyboard, "KWin EIS, kill switch evdev", .{});
                t.yes(.text, "interface de texte EI de KWin (A34)", .{});
                t.yes(.physical_input, "evdev : souris et pavés tactiles de /dev/input, jamais un clavier ; reprise par un clic physique sur le libellé (P2, A48)", .{});
            },
            .off => {
                for ([_]capabilities.Cap{ .pointer, .keyboard, .text }) |c| t.noWith(c, "sans --physical-input evdev, aucun kill switch (P2)", no_evdev_kde);
                // The guard of the background mode still runs.
                t.yes(.physical_input, "approximative, garde du mode arrière-plan seulement : raccourci global ou curseur déplacé dans la seconde (P2)", .{});
            },
            .unreadable => {
                for ([_]capabilities.Cap{ .pointer, .keyboard, .text }) |c| t.noWith(c, "--physical-input evdev sans souris lisible", unreadable_pointers);
                t.yes(.physical_input, "approximative, garde du mode arrière-plan seulement : aucune souris lisible (P2)", .{});
            },
        }
        return;
    }
    const why, const next = helper.script.cause();
    for ([_]capabilities.Cap{ .window_list, .window_manage, .physical_input, .helper }) |c| t.no(c, why, next);
    // KWin's pointer locator answers any client, but only with the
    // position inside the window under the pointer and that window's pid,
    // and `UnknownToplevel` over the desktop (measured on KWin 6.8.3,
    // decision 0014): without the script no window's place is known.
    t.no(.pointer_position, "sans le script KWin, a11y.Manager.QueryPointer ne rend qu'une position relative à la fenêtre sous le pointeur", next);
    for ([_]capabilities.Cap{ .pointer, .keyboard, .text }) |c| t.noWith(c, "sans le script KWin, aucun kill switch (P2)", no_kill_switch_kde);
}

/// P3, US-110: real input under wlroots needs evdev.
pub const no_evdev_wlroots = "Entrée réelle indisponible sous {s} : aucun kill switch sans --physical-input evdev (lecture des seules souris dans /dev/input). Relance neo-compute avec cette option si tu l'acceptes.";
/// US-112: no wlroots protocol gives the pointer's position.
pub const no_pointer_wlroots = "Position du pointeur inconnue sous {s} : aucun protocole ne la donne.";
/// US-112, P3: the background mode needs the stacking order.
pub const no_background_wlroots = "Mode arrière-plan indisponible sous {s} : aucun protocole ne donne l'empilement des fenêtres. Relance en mode a11y.";

fn composeWlroots(t: *capabilities.Table, d: Detected, helper: Helper) void {
    var buf: [capabilities.max_text]u8 = undefined;
    const refusal = std.fmt.bufPrint(&buf, no_evdev_wlroots, .{d.compositor}) catch no_evdev_wlroots;
    const gate: ?struct { []const u8, []const u8 } = switch (helper.physical) {
        .evdev, .simulated => null,
        .off => .{ "sans --physical-input evdev, aucun kill switch (P3)", refusal },
        .unreadable => .{ "--physical-input evdev sans souris lisible", unreadable_pointers },
    };
    if (!d.virtual_pointer) t.no(.pointer, "zwlr_virtual_pointer_manager_v1 absent", "Utilise un compositeur qui l'annonce.") else if (gate) |g| t.noWith(.pointer, g[0], g[1]) else t.yes(.pointer, "zwlr_virtual_pointer_v1, mouvement absolu ; gardien de relâche", .{});
    for ([_]capabilities.Cap{ .keyboard, .text }) |c| {
        if (!d.virtual_keyboard) t.no(c, "zwp_virtual_keyboard_manager_v1 absent", "Utilise un compositeur qui l'annonce.") else if (gate) |g| t.noWith(c, g[0], g[1]) else if (c == .keyboard) t.yes(c, "zwp_virtual_keyboard_v1, keymap libxkbcommon ; gardien de relâche", .{}) else t.yes(c, "touches ajoutées à la keymap du clavier virtuel", .{});
    }
    if (d.image_copy or d.screencopy) t.yes(.screen_capture, "{s}", .{if (d.image_copy) "ext-image-copy-capture" else "wlr-screencopy"}) else t.no(.screen_capture, "aucun protocole de capture annoncé", "Utilise un compositeur qui annonce ext-image-copy-capture.");
    if (d.image_copy and d.toplevel_capture) t.yes(.window_capture, "ext-image-copy-capture, source ext-foreign-toplevel", .{}) else t.no(.window_capture, "ext_foreign_toplevel_image_capture_source_manager_v1 absent", "Capture l'écran entier.");
    if (d.foreign_toplevel_list or d.wlr_toplevel) t.yes(.window_list, "{s}, sans empilement (D1)", .{if (std.mem.eql(u8, d.compositor, "sway")) "ext-foreign-toplevel-list et IPC de sway" else "foreign-toplevel"}) else t.no(.window_list, "aucun protocole foreign-toplevel annoncé", "Utilise ui_tree.");
    if (std.mem.eql(u8, d.compositor, "sway")) t.yes(.window_manage, "IPC de sway", .{}) else if (d.wlr_toplevel) t.yes(.window_manage, "wlr-foreign-toplevel : activation, minimisation, fermeture", .{}) else t.no(.window_manage, "zwlr_foreign_toplevel_manager_v1 absent", "Utilise un compositeur qui l'annonce.");
    if (d.data_control) t.yes(.clipboard, "data-control", .{}) else t.no(.clipboard, "aucun protocole data-control annoncé", "Utilise un compositeur qui l'annonce.");
    var pbuf: [capabilities.max_text]u8 = undefined;
    t.noWith(.pointer_position, "aucun protocole wlroots ne donne la position du pointeur", std.fmt.bufPrint(&pbuf, no_pointer_wlroots, .{d.compositor}) catch no_pointer_wlroots);
    switch (helper.physical) {
        .evdev => t.yes(.physical_input, "evdev : souris et pavés tactiles de /dev/input, jamais un clavier ; reprise par un clic physique sur le libellé (P3)", .{}),
        .simulated => t.yes(.physical_input, "simulée par le banc de test (P12)", .{}),
        .off => t.noWith(.physical_input, "evdev seulement avec --physical-input evdev (P3)", refusal),
        .unreadable => t.noWith(.physical_input, "--physical-input evdev sans souris lisible", unreadable_pointers),
    }
    t.no(.helper, "aucune extension sous wlroots", "Rien à installer.");
}

test "under sway real input needs --physical-input evdev; the cursor position names its absence" {
    const d: Detected = .{ .family = .wlroots, .wayland = true, .compositor = "sway", .version = "1.12", .supported = true, .virtual_pointer = true, .virtual_keyboard = true, .image_copy = true, .toplevel_capture = true, .foreign_toplevel_list = true, .wlr_toplevel = true, .data_control = true };
    var t = compose(d, true, .{});
    for ([_]capabilities.Cap{ .pointer, .keyboard, .text }) |c| try testing.expectEqualStrings("Entrée réelle indisponible sous sway : aucun kill switch sans --physical-input evdev (lecture des seules souris dans /dev/input). Relance neo-compute avec cette option si tu l'acceptes.", t.refusalOf(c).?);
    try testing.expectEqualStrings("Position du pointeur inconnue sous sway : aucun protocole ne la donne.", t.refusal("cursor_position").?);
    for ([_]capabilities.Cap{ .window_list, .window_manage, .screen_capture, .window_capture, .clipboard }) |c| try testing.expect(t.has(c));
    t = compose(d, true, .{ .physical = .evdev });
    try testing.expect(t.has(.pointer) and t.has(.keyboard) and t.has(.text) and t.has(.physical_input));
    t = compose(d, true, .{ .physical = .unreadable });
    try testing.expectEqualStrings(unreadable_pointers, t.refusalOf(.pointer).?);
}

const testing = std.testing;

test "under KDE without the script, window management and real input are absent with their reason" {
    const d: Detected = .{ .family = .kde, .wayland = true, .compositor = "KWin", .version = "6.8.3", .supported = true };
    var t = compose(d, true, .{ .script = .refused });
    try testing.expect(!t.has(.window_list));
    try testing.expect(!t.has(.window_manage));
    try testing.expect(!t.has(.pointer));
    try testing.expect(t.has(.screen_capture));
    try testing.expect(!t.has(.pointer_position));
    try testing.expect(std.mem.indexOf(u8, t.refusalOf(.window_manage).?, "scripting de KWin indisponible") != null);
    try testing.expectEqualStrings(no_kill_switch_kde, t.refusalOf(.keyboard).?);
    t = compose(d, true, .{ .script = .ready, .physical = .evdev });
    try testing.expect(t.has(.window_manage) and t.has(.pointer) and t.has(.physical_input));
}

test "under KDE real input needs --physical-input evdev and a readable pointer (P2); the rest stays" {
    const d: Detected = .{ .family = .kde, .wayland = true, .compositor = "KWin", .version = "6.8.3", .supported = true };
    var t = compose(d, true, .{ .script = .ready });
    for ([_]capabilities.Cap{ .pointer, .keyboard, .text }) |c| {
        try testing.expect(!t.has(c));
        try testing.expectEqualStrings(no_evdev_kde, t.refusalOf(c).?);
    }
    for ([_]capabilities.Cap{ .window_list, .window_manage, .screen_capture, .window_capture, .clipboard, .physical_input }) |c| try testing.expect(t.has(c));
    try testing.expect(std.mem.indexOf(u8, t.rows.getPtrConst(.physical_input).how(), "approximative") != null);
    t = compose(d, true, .{ .script = .ready, .physical = .unreadable });
    try testing.expectEqualStrings(unreadable_pointers, t.refusalOf(.pointer).?);
    t = compose(d, true, .{ .script = .ready, .physical = .evdev });
    try testing.expect(t.has(.pointer) and t.has(.keyboard) and t.has(.text));
}

test "P6 versions are told from the others" {
    try testing.expect(isSupported("GNOME Shell", "51.1"));
    try testing.expect(isSupported("GNOME Shell", "50"));
    try testing.expect(!isSupported("GNOME Shell", "49.2"));
    try testing.expect(!isSupported("GNOME Shell", "510.0"));
    try testing.expect(isSupported("KWin", "6.8.3"));
    try testing.expect(!isSupported("KWin", "6.9.0"));
    try testing.expect(isSupported("sway", "1.12"));
    try testing.expect(!isSupported("sway", "1.11"));
    try testing.expect(isSupported("labwc", "0.20.2"));
    try testing.expect(!isSupported("labwc", "?"));
    try testing.expectEqualStrings("6.8.3", kwinVersion("Version\n=======\nKWin version: 6.8.3\nQt Version: 6.10\n").?);
}

test "a GNOME session without the extension refuses window tools and real input, names the version" {
    const d: Detected = .{ .family = .gnome, .wayland = true, .compositor = "GNOME Shell", .version = "49.0", .supported = false, .remote_desktop = true, .screencast = true };
    const t = compose(d, true, .{ .status = .absent });
    try testing.expectEqualStrings("Linux (gnome) : liste des fenêtres indisponible, extension GNOME absente. Lance neo-compute setup puis reconnecte-toi.", t.refusal("window_list").?);
    try testing.expectEqualStrings(no_kill_switch, t.refusal("left_click").?);
    try testing.expect(t.refusal("clipboard") == null);
    try testing.expect(std.mem.indexOf(u8, t.version(), "49.0, version hors de celles mesurées (50, 51)") != null);
    const ready = compose(.{ .family = .gnome, .wayland = true, .compositor = "GNOME Shell", .version = "51.1", .supported = true, .remote_desktop = true }, true, .{ .status = .ready });
    try testing.expect(ready.refusal("window_list") == null);
    try testing.expect(ready.refusal("left_click") == null);
    try testing.expect(std.mem.indexOf(u8, ready.version(), "51.1 (pris en charge : 50, 51)") != null);
    // The extension captures nothing yet: without ScreenCast no capture.
    try testing.expectEqualStrings("Linux (gnome) : capture d'écran indisponible, org.gnome.Mutter.ScreenCast absent. Ouvre une session GNOME sous Wayland.", ready.refusal("screenshot").?);
}

test "an X11 session refuses every row" {
    const t = compose(.{ .x11_only = true }, true, .{});
    try testing.expectEqualStrings(capabilities.x11_text, t.refusal("screenshot").?);
}
