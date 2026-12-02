//! Real mouse and keyboard under wlroots (US-110, decision 0014 P3): a
//! Wayland connection of this input's own, `zwlr_virtual_pointer_v1` in
//! absolute motion over the layout's extent, and `zwp_virtual_keyboard_v1`
//! with a keymap libxkbcommon compiles from the session's layout names.
//!
//! wlroots hands a virtual keyboard's keys to the focused client without
//! updating any modifier state (`update_state` false): this client keeps
//! its own `xkb_state` and reports the modifiers after each key. A text
//! with characters outside the layout gets them as keys of its own: the
//! keymap is compiled again with one key per missing keysym, on keycodes
//! the layout leaves free, and sent; the client gets it with the next key,
//! and drops that key (audit 4.3), so 200 ms pass after each new keymap
//! before any key.
//!
//! Every key and button pressed or released is written to the release
//! guardian's journal before it goes out (`guardian.zig`): wlroots keeps a
//! key of a dead client's virtual keyboard pressed. A press the journal
//! refuses never goes out.
//!
//! The dispatcher's thread acts; the kill switch's thread releases held
//! input (`releaseHeld`) when it trips or the screen locks. `lock`
//! serializes both.

const std = @import("std");
const core = @import("core");
const keys = core.keys;
const input = core.input;
const wl = @import("../wire/wayland.zig");
const xkb = @import("../wire/xkb.zig");
const sock = @import("../wire/sock.zig");
const guardian = @import("guardian.zig");
const gnome_input = @import("../gnome/input.zig");
const Allocator = std.mem.Allocator;

const ifc = wl.ifaces;
const vp = ifc.zwlr_virtual_pointer_v1;
const vk = ifc.zwp_virtual_keyboard_v1;

/// evdev buttons (BTN_LEFT, BTN_RIGHT, BTN_MIDDLE).
const btn_codes = [3]u32{ 0x110, 0x111, 0x112 };
/// The first key after a new keymap is lost (audit 4.3).
pub const keymap_settle_ms = 200;

pub const closed_text = "Connexion Wayland de l'entrée fermée par le compositeur : relance l'action.";
pub const open_failed_text = "Pointeur ou clavier virtuel wlroots impossible à créer : réessaie dans un instant.";
pub const keymap_text = "Disposition clavier illisible : libxkbcommon ne compile pas la keymap de la session. Vérifie XKB_DEFAULT_LAYOUT.";
pub const no_free_key_text = "Trop de caractères hors disposition dans ce texte : la keymap n'a plus de touche libre. Découpe le texte.";

pub const Fail = gnome_input.Fail;
pub const Mouse = gnome_input.Input.Mouse;
const Stroke = gnome_input.Stroke;

pub const Input = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    lib: ?xkb.Lib,
    lock: std.Io.Mutex = .init,
    conn: ?wl.Connection = null,
    pointer: u32 = 0,
    keyboard: u32 = 0,
    /// The session's layout, and the keymap the keyboard has now: the
    /// layout plus `extra`'s keysyms.
    base: ?xkb.Keymap = null,
    base_text: ?[]u8 = null,
    keymap: ?xkb.Keymap = null,
    keymap_buf: std.ArrayList(u8) = .empty,
    state: ?xkb.State = null,
    extra: std.ArrayList(u32) = .empty,
    /// When the keyboard got its keymap: no key before 200 ms after.
    keymap_ns: u64 = 0,
    buttons: [3]bool = @splat(false),
    held: [16]u32 = undefined,
    held_len: usize = 0,
    last: ?[2]f32 = null,
    moves: std.atomic.Value(u32) = .init(0),
    opened: u32 = 0,
    keymaps_sent: u32 = 0,
    fail: Fail = .none,
    /// The layout's extent the absolute pointer maps onto (logical).
    extent: [2]f32 = .{ 1920, 1080 },
    /// Read under `lock` before each event: the request's cancel flag,
    /// the kill switch's lock and subscription.
    cancel: ?*const std.atomic.Value(bool) = null,
    locked: ?*const std.atomic.Value(bool) = null,
    armed: ?*const std.atomic.Value(bool) = null,
    epoch: ?*const std.atomic.Value(u32) = null,

    pub fn init(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, lib: ?xkb.Lib) Input {
        return .{ .gpa = gpa, .io = io, .env = env, .lib = lib };
    }

    pub fn deinit(in: *Input) void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.releaseLocked();
        in.teardown();
        if (in.base) |k| k.deinit();
        in.base = null;
        if (in.base_text) |t| in.gpa.free(t);
        in.base_text = null;
        in.keymap_buf.deinit(in.gpa);
        in.extra.deinit(in.gpa);
    }

    fn halted(in: *const Input) bool {
        if (in.cancel) |v| if (v.load(.acquire)) return true;
        if (in.locked) |v| if (v.load(.acquire)) return true;
        if (in.armed) |v| if (!v.load(.acquire)) return true;
        return false;
    }

    fn halt(in: *Input) input.InputError {
        in.fail = .halted;
        return error.InputBlocked;
    }

    fn teardown(in: *Input) void {
        if (in.conn) |*c| c.deinit();
        in.conn = null;
        in.pointer = 0;
        in.keyboard = 0;
        if (in.state) |s| s.deinit();
        in.state = null;
        if (in.keymap) |k| k.deinit();
        in.keymap = null;
        in.buttons = @splat(false);
        in.held_len = 0;
    }

    /// The session's layout, compiled once.
    fn baseKeymap(in: *Input) ?xkb.Keymap {
        if (in.base) |k| return k;
        const lib = if (in.lib) |*l| l else return null;
        const km = xkb.Keymap.fromEnvironment(lib) orelse return null;
        in.base_text = km.asText(in.gpa) orelse {
            km.deinit();
            return null;
        };
        in.base = km;
        return km;
    }

    /// The connection and both devices; the keyboard gets the layout.
    fn ready(in: *Input) bool {
        if (in.conn) |*c| {
            // A closed connection or a protocol error since the last call.
            _ = c.dispatch(sock.nowNs()) catch |e| switch (e) {
                error.Timeout => {},
                else => {
                    in.fail = .closed;
                    in.teardown();
                    return false;
                },
            };
            if (in.conn != null) return true;
        }
        if (!guardian.running()) {
            in.fail = .open;
            return false;
        }
        in.conn = wl.Connection.connect(in.gpa, in.env) catch {
            in.fail = .open;
            return false;
        };
        const c = &in.conn.?;
        if (!in.open(c)) {
            in.teardown();
            in.fail = .open;
            return false;
        }
        in.opened += 1;
        return true;
    }

    fn open(in: *Input, c: *wl.Connection) bool {
        c.readRegistry(sock.deadlineIn(1000)) catch return false;
        const seat = c.bind(c.global("wl_seat") orelse return false, ifc.wl_seat) catch return false;
        const pm = c.bind(c.global("zwlr_virtual_pointer_manager_v1") orelse return false, ifc.zwlr_virtual_pointer_manager_v1) catch return false;
        in.pointer = c.newId(&vp.interface) catch return false;
        c.request(pm, ifc.zwlr_virtual_pointer_manager_v1.request.create_virtual_pointer, &.{ .{ .object = seat }, .{ .new_id = in.pointer } }) catch return false;
        if (c.global("zwp_virtual_keyboard_manager_v1")) |g| {
            const km = c.bind(g, ifc.zwp_virtual_keyboard_manager_v1) catch return false;
            in.keyboard = c.newId(&vk.interface) catch return false;
            c.request(km, ifc.zwp_virtual_keyboard_manager_v1.request.create_virtual_keyboard, &.{ .{ .object = seat }, .{ .new_id = in.keyboard } }) catch return false;
            in.extra.clearRetainingCapacity();
            if (!in.sendKeymap()) return false;
        }
        c.roundtrip(sock.deadlineIn(1000), null) catch return false;
        return true;
    }

    /// Compiles the layout plus `extra` and sends it; the state starts
    /// anew. Under `lock`.
    fn sendKeymap(in: *Input) bool {
        const base = in.baseKeymap() orelse return false;
        const lib = if (in.lib) |*l| l else return false;
        var arena: std.heap.ArenaAllocator = .init(in.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const codes = a.alloc(u32, in.extra.items.len) catch return false;
        const text = if (in.extra.items.len == 0) in.base_text.? else xkb.withKeys(a, base, in.base_text.?, in.extra.items, codes) orelse return false;
        in.keymap_buf.resize(in.gpa, text.len + 1) catch return false;
        const km = xkb.Keymap.fromString(lib, text, in.keymap_buf.items) orelse return false;
        const st = xkb.State.init(km) orelse {
            km.deinit();
            return false;
        };
        guardian.uploadKeymap(&in.conn.?, in.keyboard, text) catch {
            st.deinit();
            km.deinit();
            return false;
        };
        if (in.state) |s| s.deinit();
        if (in.keymap) |k| k.deinit();
        in.keymap = km;
        in.state = st;
        in.keymap_ns = sock.nowNs();
        in.keymaps_sent += 1;
        return true;
    }

    /// No key within 200 ms of a new keymap: the client would drop it.
    fn settleKeymap(in: *Input) void {
        const until = in.keymap_ns + keymap_settle_ms * std.time.ns_per_ms;
        const now = sock.nowNs();
        if (now >= until) return;
        // The kill switch's release waits on `lock`.
        in.lock.unlock(in.io);
        in.io.sleep(.fromNanoseconds(until - now), .awake) catch {};
        in.lock.lockUncancelable(in.io);
    }

    fn failed(in: *Input, _: wl.Error) input.InputError {
        in.fail = .closed;
        in.teardown();
        return error.InputBlocked;
    }

    // ------------------------------------------------------------ pointer

    pub fn buttonHeld(in: *Input) bool {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        return in.buttons[0] or in.buttons[1] or in.buttons[2];
    }

    pub fn lastMoved(in: *Input) ?[2]f32 {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        return in.last;
    }

    /// Sends `events` in order, each in its own frame; every event is
    /// checked against `halted` first.
    pub fn mouse(in: *Input, events: []const Mouse) input.InputError!void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.fail = .none;
        if (in.halted()) return in.halt();
        if (!in.ready()) return error.InputBlocked;
        for (events) |e| switch (e) {
            .wheel => |w| {
                const n: u32 = @abs(w.clicks);
                for (0..n) |i| {
                    if (in.halted()) return in.halt();
                    in.notch(w.horizontal, w.clicks > 0) catch |err| return in.failed(err);
                    if (i + 1 < n) {
                        in.lock.unlock(in.io);
                        in.io.sleep(.fromMilliseconds(2), .awake) catch {};
                        in.lock.lockUncancelable(in.io);
                        if (in.conn == null) return in.halt();
                    }
                }
            },
            else => {
                if (in.halted()) return in.halt();
                try in.mouseOne(e);
            },
        };
    }

    /// One notch: wlroots' axis in surface units (15 per notch, as
    /// libinput's wheel) with its discrete step. The core's positive
    /// clicks are up, Wayland's positive axis down.
    fn notch(in: *Input, horizontal: bool, up: bool) wl.Error!void {
        const c = &in.conn.?;
        const t = guardian.nowMs();
        const axis: u32 = if (horizontal) 1 else 0;
        const sign: i32 = if (up) -1 else 1;
        try c.request(in.pointer, vp.request.axis_source, &.{.{ .uint = 0 }});
        try c.request(in.pointer, vp.request.axis_discrete, &.{ .{ .uint = t }, .{ .uint = axis }, .{ .fixed = sign * 15 * 256 }, .{ .int = sign } });
        try c.request(in.pointer, vp.request.frame, &.{});
    }

    fn mouseOne(in: *Input, e: Mouse) input.InputError!void {
        const c = &in.conn.?;
        const t = guardian.nowMs();
        switch (e) {
            .move => |p| {
                const x: u32 = @intFromFloat(@round(std.math.clamp(p[0], 0, in.extent[0] - 1)));
                const y: u32 = @intFromFloat(@round(std.math.clamp(p[1], 0, in.extent[1] - 1)));
                _ = in.moves.fetchAdd(1, .acq_rel);
                c.request(in.pointer, vp.request.motion_absolute, &.{ .{ .uint = t }, .{ .uint = x }, .{ .uint = y }, .{ .uint = @intFromFloat(in.extent[0]) }, .{ .uint = @intFromFloat(in.extent[1]) } }) catch |err| return in.failed(err);
                in.last = p;
            },
            .down => |b| {
                const code = btn_codes[@backingInt(b)];
                // Journaled before it goes out: the guardian releases it
                // whatever happens to this process.
                if (!guardian.note(guardian.Record.button, code, true)) {
                    in.fail = .open;
                    return error.InputBlocked;
                }
                in.buttons[@backingInt(b)] = true;
                c.request(in.pointer, vp.request.button, &.{ .{ .uint = t }, .{ .uint = code }, .{ .uint = 1 } }) catch |err| return in.failed(err);
            },
            .up => |b| {
                const code = btn_codes[@backingInt(b)];
                c.request(in.pointer, vp.request.button, &.{ .{ .uint = t }, .{ .uint = code }, .{ .uint = 0 } }) catch |err| return in.failed(err);
                in.buttons[@backingInt(b)] = false;
                _ = guardian.note(guardian.Record.button, code, false);
            },
            .wheel => unreachable,
        }
        c.request(in.pointer, vp.request.frame, &.{}) catch |err| return in.failed(err);
    }

    // ------------------------------------------------------------ keyboard

    /// The layout's name and the characters of `text` it cannot type,
    /// listed once each, against the session's layout. Null when every
    /// character has a key, or no layout compiles.
    pub fn missing(in: *Input, a: Allocator, text: []const u8) ?struct { layout: []const u8, chars: []const u8, syms: []const u32 } {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        const km = in.baseKeymap() orelse return null;
        var list: std.ArrayList(u8) = .empty;
        var syms: std.ArrayList(u32) = .empty;
        const view = std.unicode.Utf8View.init(text) catch return null;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp == '\n' or cp == '\r' or cp == '\t') continue;
            if (gnome_input.charStroke(km, cp, 0) != null) continue;
            const sym = km.keysymOf(cp);
            if (sym == 0 or std.mem.indexOfScalar(u32, syms.items, sym) != null) continue;
            syms.append(a, sym) catch return null;
            if (list.items.len > 0) list.appendSlice(a, ", ") catch return null;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch continue;
            list.appendSlice(a, buf[0..n]) catch return null;
        }
        if (syms.items.len == 0) return null;
        return .{ .layout = a.dupe(u8, km.layoutName(0)) catch "?", .chars = list.items, .syms = syms.items };
    }

    /// Gives the keyboard a key for each of `syms` it lacks (US-110): the
    /// keymap compiled again and sent, the next key 200 ms later. Null on
    /// success, the refusal otherwise.
    pub fn addKeys(in: *Input, syms: []const u32) ?[]const u8 {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.fail = .none;
        if (!in.ready()) return closed_text;
        const km = in.keymap orelse return keymap_text;
        var added = false;
        for (syms) |s| {
            if (km.find(s, 0) != null) continue;
            in.extra.append(in.gpa, s) catch return "Mémoire insuffisante : réessaie.";
            added = true;
        }
        if (!added) return null;
        // Nothing held may change meaning under a new keymap.
        if (in.held_len > 0) return null;
        if (!in.sendKeymap()) {
            in.extra.clearRetainingCapacity();
            _ = in.sendKeymap();
            return no_free_key_text;
        }
        return null;
    }

    /// Presses, releases or taps `cmb`.
    pub fn combo(in: *Input, cmb: keys.Combo, action: input.KeyAction) input.InputError!void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.fail = .none;
        if (action != .release and in.halted()) return in.halt();
        if (!in.ready()) return error.InputBlocked;
        const km = in.keymap orelse {
            in.fail = .keymap;
            return error.InputBlocked;
        };
        const s = try gnome_input.resolve(km, cmb, 0);
        if (action != .release) in.settleKeymap();
        if (in.conn == null) return in.halt();
        try in.strokeSend(s, action);
    }

    pub fn char(in: *Input, cp: u21) input.InputError!void {
        return in.combo(.{ .key = .{ .char = cp } }, .tap);
    }

    fn strokeSend(in: *Input, s: Stroke, action: input.KeyAction) input.InputError!void {
        if (action != .release) {
            for (s.mods[0..s.mods_len]) |m| try in.keyEvent(m, true);
            try in.keyEvent(s.key, true);
        }
        if (action != .press) {
            try in.keyEvent(s.key, false);
            var i = s.mods_len;
            while (i > 0) {
                i -= 1;
                try in.keyEvent(s.mods[i], false);
            }
        }
    }

    fn keyEvent(in: *Input, code: u32, press: bool) input.InputError!void {
        const is_held = std.mem.indexOfScalar(u32, in.held[0..in.held_len], code) != null;
        if (!press and !is_held) return;
        if (press and !is_held) {
            if (in.held_len == in.held.len) return error.Unmappable;
            if (!guardian.note(guardian.Record.key, code, true)) {
                in.fail = .open;
                return error.InputBlocked;
            }
            in.held[in.held_len] = code;
            in.held_len += 1;
        }
        const c = &in.conn.?;
        c.request(in.keyboard, vk.request.key, &.{ .{ .uint = guardian.nowMs() }, .{ .uint = code }, .{ .uint = @intFromBool(press) } }) catch |e| return in.failed(e);
        if (in.state) |st| {
            st.update(code, press);
            const m = st.mods();
            c.request(in.keyboard, vk.request.modifiers, &.{ .{ .uint = m.depressed }, .{ .uint = m.latched }, .{ .uint = m.locked }, .{ .uint = m.group } }) catch |e| return in.failed(e);
        }
        if (press) return;
        if (std.mem.indexOfScalar(u32, in.held[0..in.held_len], code)) |i| {
            in.held[i] = in.held[in.held_len - 1];
            in.held_len -= 1;
        }
        _ = guardian.note(guardian.Record.key, code, false);
    }

    // ------------------------------------------------------------ release

    pub fn holding(in: *Input) bool {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        return in.held_len > 0 or in.buttons[0] or in.buttons[1] or in.buttons[2];
    }

    /// Releases what is held; a release that cannot go out closes the
    /// connection, and the guardian, told nothing was released, keeps the
    /// journal until this process ends.
    fn releaseLocked(in: *Input) void {
        if (in.conn == null) return;
        while (in.held_len > 0) {
            in.keyEvent(in.held[in.held_len - 1], false) catch break;
        }
        for (&in.buttons, 0..) |*held, i| if (held.*) {
            in.mouseOne(.{ .up = @fromBackingInt(@intCast(i)) }) catch {};
            held.* = false;
        };
        if (in.conn) |*c| c.roundtrip(sock.deadlineIn(200), null) catch {};
    }

    pub fn releaseHeld(in: *Input) void {
        in.lock.lockUncancelable(in.io);
        defer in.lock.unlock(in.io);
        in.releaseLocked();
    }

    /// FR-07: releases what is held; the devices stay for the next action.
    pub fn releaseAll(in: *Input) void {
        in.releaseHeld();
    }

    /// Answers the compositor between actions (the kill switch's thread).
    pub fn idle(in: *Input) void {
        if (!in.lock.tryLock()) return;
        defer in.lock.unlock(in.io);
        const c = if (in.conn) |*v| v else return;
        _ = c.dispatch(sock.nowNs()) catch |e| switch (e) {
            error.Timeout => {},
            else => in.teardown(),
        };
    }
};
