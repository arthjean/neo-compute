//! The Linux capability table (T1, US-081): what the session offers, row by
//! row, composed at start from the detected compositor family
//! (`detect.zig`), written on stderr by the server and at the top of the
//! selftest's output. A tool that needs an absent capability answers,
//! without acting, "Linux (<famille>) : <capacité> indisponible, <raison>.
//! <action suivante>." (FR-06); in an X11 session every action and capture
//! tool answers the X11 refusal.

const std = @import("std");
const xkb = @import("wire/xkb.zig");

pub const Family = enum { gnome, kde, wlroots, inconnue };

pub const Cap = enum {
    pointer,
    keyboard,
    text,
    screen_capture,
    window_capture,
    window_list,
    window_manage,
    clipboard,
    pointer_position,
    physical_input,
    helper,

    /// The French name the refusal gives it.
    pub fn label(c: Cap) []const u8 {
        return switch (c) {
            .pointer => "pointeur",
            .keyboard => "clavier",
            .text => "texte hors disposition",
            .screen_capture => "capture d'écran",
            .window_capture => "capture de fenêtre",
            .window_list => "liste des fenêtres",
            .window_manage => "gestion des fenêtres",
            .clipboard => "presse-papiers",
            .pointer_position => "position du pointeur",
            .physical_input => "entrée physique",
            .helper => "extension ou script",
        };
    }
};

pub const x11_text = "Session X11 : non prise en charge dans cette version. Ouvre une session Wayland (GNOME, KDE ou sway).";

pub const max_text = 256;

pub const Row = struct {
    ok: bool = false,
    /// How the session offers it, or why it does not.
    how_buf: [max_text]u8 = undefined,
    how_len: usize = 0,
    /// The whole refusal of a tool that needs it, when absent.
    refusal_buf: [max_text]u8 = undefined,
    refusal_len: usize = 0,

    pub fn how(r: *const Row) []const u8 {
        return r.how_buf[0..r.how_len];
    }

    pub fn refusal(r: *const Row) []const u8 {
        return r.refusal_buf[0..r.refusal_len];
    }
};

fn copy(buf: []u8, len: *usize, comptime f: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(buf, f, args) catch buf[0..];
    len.* = s.len;
}

pub const Table = struct {
    family: Family = .inconnue,
    /// `DISPLAY` without `WAYLAND_DISPLAY`.
    x11_only: bool = false,
    /// The compositor and its version, and whether P6 covers it.
    version_buf: [max_text]u8 = undefined,
    version_len: usize = 0,
    rows: std.EnumArray(Cap, Row) = .initFill(.{}),
    /// libxkbcommon loads (US-080, P7): without it no layout can be read.
    keyboard: bool = false,

    pub fn version(t: *const Table) []const u8 {
        return t.version_buf[0..t.version_len];
    }

    pub fn setVersion(t: *Table, comptime f: []const u8, args: anytype) void {
        copy(&t.version_buf, &t.version_len, f, args);
    }

    /// The capability is there, offered as `how`.
    pub fn yes(t: *Table, c: Cap, comptime f: []const u8, args: anytype) void {
        const r = t.rows.getPtr(c);
        r.ok = true;
        copy(&r.how_buf, &r.how_len, f, args);
        r.refusal_len = 0;
    }

    /// The capability is absent because of `why`; a tool that needs it
    /// answers the standard refusal with `next`.
    pub fn no(t: *Table, c: Cap, why: []const u8, next: []const u8) void {
        const r = t.rows.getPtr(c);
        r.ok = false;
        copy(&r.how_buf, &r.how_len, "{s}", .{why});
        copy(&r.refusal_buf, &r.refusal_len, "Linux ({t}) : {s} indisponible, {s}. {s}", .{ t.family, c.label(), why, next });
    }

    /// Absent with a refusal of its own (PRD, edge cases).
    pub fn noWith(t: *Table, c: Cap, why: []const u8, refusal_text: []const u8) void {
        const r = t.rows.getPtr(c);
        r.ok = false;
        copy(&r.how_buf, &r.how_len, "{s}", .{why});
        copy(&r.refusal_buf, &r.refusal_len, "{s}", .{refusal_text});
    }

    pub fn has(t: *const Table, c: Cap) bool {
        return t.rows.getPtrConst(c).ok;
    }

    /// The capability a tool needs, if one.
    pub fn need(tool: []const u8) ?Cap {
        const map = [_]struct { []const u8, Cap }{
            .{ "left_click", .pointer },               .{ "right_click", .pointer },       .{ "middle_click", .pointer },
            .{ "double_click", .pointer },             .{ "triple_click", .pointer },      .{ "left_click_drag", .pointer },
            .{ "mouse_move", .pointer },               .{ "left_mouse_down", .pointer },   .{ "left_mouse_up", .pointer },
            .{ "scroll", .pointer },                   .{ "type", .keyboard },             .{ "key", .keyboard },
            .{ "hold_key", .keyboard },                .{ "screenshot", .screen_capture }, .{ "zoom", .screen_capture },
            .{ "cursor_position", .pointer_position }, .{ "window_list", .window_list },   .{ "window_focus", .window_manage },
            .{ "window_set", .window_manage },         .{ "clipboard", .clipboard },
        };
        for (map) |m| if (std.mem.eql(u8, m[0], tool)) return m[1];
        return null;
    }

    /// Whether a tool acts or captures: refused in an X11 session.
    fn actsOrCaptures(tool: []const u8) bool {
        const extra = [_][]const u8{ "ui_act", "app_launch" };
        for (extra) |e| if (std.mem.eql(u8, e, tool)) return true;
        const c = need(tool) orelse return false;
        return c != .window_list and c != .pointer_position;
    }

    /// The refusal of a tool that needs an absent capability, or null.
    pub fn refusal(t: *const Table, tool: []const u8) ?[]const u8 {
        if (t.x11_only and actsOrCaptures(tool)) return x11_text;
        const c = need(tool) orelse return null;
        // libxkbcommon's absence names itself (US-080).
        if (c == .keyboard and !t.keyboard) return xkb.missing_text;
        const r = t.rows.getPtrConst(c);
        if (r.ok or r.refusal_len == 0) return null;
        return r.refusal();
    }

    /// The refusal of capability `c` when absent, or null.
    pub fn refusalOf(t: *const Table, c: Cap) ?[]const u8 {
        if (t.x11_only and c != .window_list and c != .pointer_position) return x11_text;
        if (c == .keyboard and !t.keyboard) return xkb.missing_text;
        const r = t.rows.getPtrConst(c);
        if (r.ok) return null;
        return if (r.refusal_len > 0) r.refusal() else null;
    }

    /// The table: a header line, then `name: yes (how)` or `name: no (why)`.
    pub fn write(t: *const Table, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("capabilities: family {t}, {s}{s}\n", .{ t.family, t.version(), if (t.x11_only) "; X11 session: actions and captures refused" else "" });
        for (std.enums.values(Cap)) |key| {
            const e = .{ .key = key, .value = t.rows.getPtrConst(key) };
            const name = @tagName(e.key);
            if (e.key == .keyboard and !t.keyboard) {
                try w.print("  {s}: no ({s})\n", .{ name, xkb.missing_text });
                continue;
            }
            try w.print("  {s}: {s} ({s})\n", .{ name, if (e.value.ok) "yes" else "no", e.value.how() });
        }
    }
};

const testing = std.testing;

test "an absent capability refuses its tools with the family, the cause and the next action" {
    var t: Table = .{ .family = .gnome, .keyboard = true };
    t.no(.window_list, "extension GNOME absente", "Lance neo-compute setup puis reconnecte-toi.");
    try testing.expectEqualStrings("Linux (gnome) : liste des fenêtres indisponible, extension GNOME absente. Lance neo-compute setup puis reconnecte-toi.", t.refusal("window_list").?);
    try testing.expect(t.refusal("ui_tree") == null);
    t.yes(.window_list, "extension neo-compute@local {s}", .{"0.1.0"});
    try testing.expect(t.refusal("window_list") == null);
}

test "the keyboard row and its refusal follow libxkbcommon" {
    const without: Table = .{};
    try testing.expectEqualStrings(xkb.missing_text, without.refusal("type").?);
    try testing.expectEqualStrings(xkb.missing_text, without.refusal("key").?);
    var with: Table = .{ .keyboard = true };
    with.yes(.keyboard, "EI", .{});
    try testing.expect(with.refusal("type") == null);
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try without.write(&w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "  keyboard: no (libxkbcommon introuvable : installe-la pour taper du texte.)\n") != null);
}

test "an X11 session refuses actions and captures, not observations" {
    const t: Table = .{ .x11_only = true, .keyboard = true };
    for ([_][]const u8{ "left_click", "type", "screenshot", "zoom", "window_set", "window_focus", "ui_act", "app_launch", "clipboard" }) |tool|
        try testing.expectEqualStrings(x11_text, t.refusal(tool).?);
    for ([_][]const u8{ "ui_tree", "ui_find", "wait" }) |tool| try testing.expect(t.refusal(tool) == null);
}
