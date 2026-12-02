//! Keyboard layouts through libxkbcommon, loaded with dlopen (US-080, P7,
//! T3): the binary names no library beyond glibc's, and a system without
//! libxkbcommon keeps every capability but the keyboard. The function
//! types come from the pinned xkbcommon.h through translate-c, never typed
//! by hand.
//!
//! The compositor publishes its keymap on the EI keyboard; `Keymap.find`
//! gives the evdev keycode and the modifiers that produce a keysym in the
//! active layout, so a character absent from it is known before any key
//! is sent (FR-51).

const std = @import("std");
const c = @import("xkbcommon_h");

pub const library_name = "libxkbcommon.so.0";
pub const missing_text = "libxkbcommon introuvable : installe-la pour taper du texte.";

/// The functions this backend calls, resolved by name.
pub const Lib = struct {
    handle: *anyopaque,
    context_new: *const c.xkb_context_new,
    context_unref: *const c.xkb_context_unref,
    keymap_new_from_string: *const c.xkb_keymap_new_from_string,
    keymap_new_from_names: *const c.xkb_keymap_new_from_names,
    keymap_unref: *const c.xkb_keymap_unref,
    keymap_min_keycode: *const c.xkb_keymap_min_keycode,
    keymap_max_keycode: *const c.xkb_keymap_max_keycode,
    keymap_num_layouts: *const c.xkb_keymap_num_layouts,
    keymap_layout_get_name: *const c.xkb_keymap_layout_get_name,
    keymap_num_mods: *const c.xkb_keymap_num_mods,
    keymap_mod_get_name: *const c.xkb_keymap_mod_get_name,
    keymap_mod_get_index: *const c.xkb_keymap_mod_get_index,
    keymap_key_by_name: *const c.xkb_keymap_key_by_name,
    keymap_num_levels_for_key: *const c.xkb_keymap_num_levels_for_key,
    keymap_key_get_syms_by_level: *const c.xkb_keymap_key_get_syms_by_level,
    keymap_key_get_mods_for_level: *const c.xkb_keymap_key_get_mods_for_level,
    utf32_to_keysym: *const c.xkb_utf32_to_keysym,
    context_set_log_level: *const c.xkb_context_set_log_level,
    // wlroots' virtual keyboard (US-110): the client compiles the keymap,
    // adds keys to it, and reports the modifiers itself.
    keymap_get_as_string: *const c.xkb_keymap_get_as_string,
    keymap_key_get_name: *const c.xkb_keymap_key_get_name,
    keysym_get_name: *const c.xkb_keysym_get_name,
    state_new: *const c.xkb_state_new,
    state_unref: *const c.xkb_state_unref,
    state_update_key: *const c.xkb_state_update_key,
    state_serialize_mods: *const c.xkb_state_serialize_mods,
    state_serialize_layout: *const c.xkb_state_serialize_layout,

    /// The library named `name`, or null when it is missing or lacks one
    /// of the functions.
    pub fn load(name: [:0]const u8) ?Lib {
        const handle = std.c.dlopen(name, .{ .NOW = true }) orelse return null;
        var lib: Lib = undefined;
        lib.handle = handle;
        inline for (@typeInfo(Lib).@"struct".field_names) |field| {
            if (comptime std.mem.eql(u8, field, "handle")) continue;
            const sym = std.c.dlsym(handle, "xkb_" ++ field) orelse {
                _ = std.c.dlclose(handle);
                return null;
            };
            @field(lib, field) = @ptrCast(@alignCast(sym));
        }
        return lib;
    }
};

/// A key and the modifiers that produce one keysym.
pub const Stroke = struct {
    /// evdev keycode (an XKB keycode minus 8).
    key: u32,
    /// XKB modifier mask, for `modifierNames`.
    mods: u32,
};

pub const Keymap = struct {
    lib: *const Lib,
    context: *c.struct_xkb_context,
    keymap: *c.struct_xkb_keymap,

    /// Compiles the keymap text the compositor published.
    pub fn fromString(lib: *const Lib, text: []const u8, buf: []u8) ?Keymap {
        if (text.len + 1 > buf.len) return null;
        @memcpy(buf[0..text.len], text);
        buf[text.len] = 0;
        const ctx = lib.context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return null;
        // A keymap the compositor sent is checked here, not logged.
        lib.context_set_log_level(ctx, c.XKB_LOG_LEVEL_CRITICAL);
        const km = lib.keymap_new_from_string(ctx, buf.ptr, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse {
            lib.context_unref(ctx);
            return null;
        };
        return .{ .lib = lib, .context = ctx, .keymap = km };
    }

    /// The keymap of the session's layout names (`XKB_DEFAULT_LAYOUT` and
    /// the other `XKB_DEFAULT_*`, which sway and labwc read too), else
    /// xkeyboard-config's defaults (US-110).
    pub fn fromEnvironment(lib: *const Lib) ?Keymap {
        const ctx = lib.context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return null;
        lib.context_set_log_level(ctx, c.XKB_LOG_LEVEL_CRITICAL);
        const km = lib.keymap_new_from_names(ctx, null, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse {
            lib.context_unref(ctx);
            return null;
        };
        return .{ .lib = lib, .context = ctx, .keymap = km };
    }

    pub fn deinit(k: Keymap) void {
        k.lib.keymap_unref(k.keymap);
        k.lib.context_unref(k.context);
    }

    /// The keymap as text (XKB_KEYMAP_FORMAT_TEXT_V1), allocated from `a`.
    pub fn asText(k: Keymap, a: std.mem.Allocator) ?[]u8 {
        const p = k.lib.keymap_get_as_string(k.keymap, c.XKB_KEYMAP_FORMAT_TEXT_V1) orelse return null;
        defer std.c.free(p);
        return a.dupe(u8, std.mem.span(p)) catch null;
    }

    /// Whether XKB keycode `kc` names no key of this keymap.
    pub fn freeKeycode(k: Keymap, kc: u32) bool {
        return k.lib.keymap_key_get_name(k.keymap, kc) == null;
    }

    /// The name of `keysym` (`eacute`, `U1F600`) into `buf`.
    pub fn keysymName(k: Keymap, keysym: u32, buf: []u8) ?[]const u8 {
        const n = k.lib.keysym_get_name(keysym, buf.ptr, buf.len);
        if (n <= 0 or @as(usize, @intCast(n)) >= buf.len) return null;
        return buf[0..@intCast(n)];
    }

    pub fn layoutName(k: Keymap, group: u32) []const u8 {
        const p = k.lib.keymap_layout_get_name(k.keymap, group) orelse return "";
        return std.mem.span(p);
    }

    /// The key that types `keysym` in layout `group` with the fewest
    /// modifiers a key press can produce: a level that needs Lock or
    /// NumLock (a locked modifier, toggled by its key) is skipped. Null
    /// when the layout has none.
    pub fn find(k: Keymap, keysym: u32, group: u32) ?Stroke {
        var locked: u32 = 0;
        for ([_][*:0]const u8{ c.XKB_MOD_NAME_CAPS, c.XKB_MOD_NAME_NUM }) |name| {
            const i = k.lib.keymap_mod_get_index(k.keymap, name);
            if (i != c.XKB_MOD_INVALID and i < 32) locked |= @as(u32, 1) << @intCast(i);
        }
        return k.findWithout(keysym, group, locked);
    }

    fn findWithout(k: Keymap, keysym: u32, group: u32, locked: u32) ?Stroke {
        var best: ?Stroke = null;
        var best_bits: usize = std.math.maxInt(usize);
        var kc = k.lib.keymap_min_keycode(k.keymap);
        const max = k.lib.keymap_max_keycode(k.keymap);
        while (kc <= max) : (kc += 1) {
            if (kc < 8) continue;
            const levels = k.lib.keymap_num_levels_for_key(k.keymap, kc, group);
            var level: u32 = 0;
            while (level < levels) : (level += 1) {
                var syms: [*c]const c.xkb_keysym_t = undefined;
                const n = k.lib.keymap_key_get_syms_by_level(k.keymap, kc, group, level, &syms);
                if (n != 1 or syms[0] != keysym) continue;
                var masks: [4]c.xkb_mod_mask_t = undefined;
                const nm = k.lib.keymap_key_get_mods_for_level(k.keymap, kc, group, level, &masks, masks.len);
                for (masks[0..nm]) |m| {
                    if (m & locked != 0) continue;
                    const bits = @popCount(m);
                    if (bits < best_bits) {
                        best_bits = bits;
                        best = .{ .key = kc - 8, .mods = m };
                    }
                }
            }
        }
        return best;
    }

    /// The evdev keycode of the key XKB names `name` (`FK13`, `KP0`), or
    /// null when this keymap has no such key.
    pub fn keyByName(k: Keymap, name: [*:0]const u8) ?u32 {
        const kc = k.lib.keymap_key_by_name(k.keymap, name);
        if (kc < 8 or kc == c.XKB_KEYCODE_INVALID) return null;
        return kc - 8;
    }

    /// The index of modifier `name` (Shift, Control, Mod1...), or null.
    pub fn modIndex(k: Keymap, name: [*:0]const u8) ?u5 {
        const i = k.lib.keymap_mod_get_index(k.keymap, name);
        if (i == c.XKB_MOD_INVALID or i >= 32) return null;
        return @intCast(i);
    }

    /// The keysym of a Unicode code point (xkb_utf32_to_keysym).
    pub fn keysymOf(k: Keymap, code: u21) u32 {
        return k.lib.utf32_to_keysym(code);
    }

    /// The names of the modifiers of `mask` (Shift, Lock, Control, Mod1,
    /// Mod5...), into `out`.
    pub fn modifierNames(k: Keymap, mask: u32, out: [][]const u8) [][]const u8 {
        var n: usize = 0;
        var i: u32 = 0;
        const count = k.lib.keymap_num_mods(k.keymap);
        while (i < count and i < 32) : (i += 1) {
            if (mask & (@as(u32, 1) << @intCast(i)) == 0 or n == out.len) continue;
            const p = k.lib.keymap_mod_get_name(k.keymap, i) orelse continue;
            out[n] = std.mem.span(p);
            n += 1;
        }
        return out[0..n];
    }
};

/// The modifiers and layout of a keyboard whose keys this client presses
/// itself (wlroots' virtual keyboard reports neither, US-110).
pub const State = struct {
    lib: *const Lib,
    state: *c.struct_xkb_state,

    pub fn init(k: Keymap) ?State {
        return .{ .lib = k.lib, .state = k.lib.state_new(k.keymap) orelse return null };
    }

    pub fn deinit(s: State) void {
        s.lib.state_unref(s.state);
    }

    /// An evdev key pressed or released.
    pub fn update(s: State, key: u32, down: bool) void {
        _ = s.lib.state_update_key(s.state, key + 8, if (down) c.XKB_KEY_DOWN else c.XKB_KEY_UP);
    }

    pub const Mods = struct { depressed: u32, latched: u32, locked: u32, group: u32 };

    pub fn mods(s: State) Mods {
        return .{
            .depressed = s.lib.state_serialize_mods(s.state, c.XKB_STATE_MODS_DEPRESSED),
            .latched = s.lib.state_serialize_mods(s.state, c.XKB_STATE_MODS_LATCHED),
            .locked = s.lib.state_serialize_mods(s.state, c.XKB_STATE_MODS_LOCKED),
            .group = s.lib.state_serialize_layout(s.state, c.XKB_STATE_LAYOUT_EFFECTIVE),
        };
    }
};

/// A keymap's text with one key per keysym of `extra` added, each on an XKB
/// keycode `base` names no key of (US-110): `<NCnn> = kc;` in its keycodes,
/// `key <NCnn> { [ name ] };` in its symbols. `codes` receives the evdev
/// keycode of each. Null when the text has no such sections, or no free
/// keycode is left.
pub fn withKeys(a: std.mem.Allocator, base: Keymap, base_text: []const u8, extra: []const u32, codes: []u32) ?[]u8 {
    const kc_at = sectionEnd(base_text, "xkb_keycodes") orelse return null;
    const sym_at = sectionEnd(base_text, "xkb_symbols") orelse return null;
    if (kc_at > sym_at) return null;
    var keycodes: std.Io.Writer.Allocating = .init(a);
    defer keycodes.deinit();
    var symbols: std.Io.Writer.Allocating = .init(a);
    defer symbols.deinit();
    // Below the keymap's own maximum (708 under evdev) many codes name no
    // key; codes past 255 reach Wayland clients whole.
    var kc: u32 = 255;
    const max = base.lib.keymap_max_keycode(base.keymap);
    for (extra, codes, 0..) |sym, *out, i| {
        while (kc < max and !base.freeKeycode(kc)) kc += 1;
        if (kc >= max) return null;
        var name_buf: [64]u8 = undefined;
        const name = base.keysymName(sym, &name_buf) orelse return null;
        keycodes.writer.print("\t<NC{d:0>2}> = {d};\n", .{ i, kc }) catch return null;
        symbols.writer.print("\tkey <NC{d:0>2}> {{ [ {s} ] }};\n", .{ i, name }) catch return null;
        out.* = kc - 8;
        kc += 1;
    }
    return std.mem.concat(a, u8, &.{ base_text[0..kc_at], keycodes.written(), base_text[kc_at..sym_at], symbols.written(), base_text[sym_at..] }) catch null;
}

/// Where the closing `};` of section `name` begins: the first line that
/// is only that after the section's start.
fn sectionEnd(text: []const u8, name: []const u8) ?usize {
    const start = std.mem.indexOf(u8, text, name) orelse return null;
    const end = std.mem.indexOfPos(u8, text, start, "\n};") orelse return null;
    return end + 1;
}

const testing = std.testing;

test "keys added on free keycodes compile and type their keysyms" {
    var lib = Lib.load(library_name) orelse return error.SkipZigTest;
    const us = named(&lib, "us") orelse return error.SkipZigTest;
    defer us.deinit();
    const a = testing.allocator;
    const base = us.asText(a) orelse return error.SkipZigTest;
    defer a.free(base);
    const extra = [_]u32{ us.keysymOf('é'), us.keysymOf(0x1F600), us.keysymOf('中') };
    var codes: [3]u32 = undefined;
    const t = withKeys(a, us, base, &extra, &codes) orelse return error.NoFreeKeycode;
    defer a.free(t);
    const buf = try a.alloc(u8, t.len + 1);
    defer a.free(buf);
    const km = Keymap.fromString(&lib, t, buf) orelse return error.DidNotCompile;
    defer km.deinit();
    for (extra, codes) |sym, code| {
        const s = km.find(sym, 0) orelse return error.KeysymMissing;
        try testing.expectEqual(code, s.key);
        try testing.expectEqual(@as(u32, 0), s.mods);
    }
    // The layout's own keys are unchanged.
    try testing.expectEqual(Stroke{ .key = 30, .mods = 0 }, km.find(km.keysymOf('a'), 0).?);
}

test "a state reports Shift while its key is held" {
    var lib = Lib.load(library_name) orelse return error.SkipZigTest;
    const us = named(&lib, "us") orelse return error.SkipZigTest;
    defer us.deinit();
    const st = State.init(us) orelse return error.SkipZigTest;
    defer st.deinit();
    st.update(42, true);
    const shift = @as(u32, 1) << us.modIndex("Shift").?;
    try testing.expectEqual(shift, st.mods().depressed);
    st.update(42, false);
    try testing.expectEqual(@as(u32, 0), st.mods().depressed);
}

/// A keymap compiled from the system's layouts (xkeyboard-config).
fn named(lib: *const Lib, layout: [*:0]const u8) ?Keymap {
    const ctx = lib.context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return null;
    const names: c.struct_xkb_rule_names = .{ .rules = "evdev", .model = "pc105", .layout = layout };
    const km = lib.keymap_new_from_names(ctx, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse {
        lib.context_unref(ctx);
        return null;
    };
    return .{ .lib = lib, .context = ctx, .keymap = km };
}

test "a missing library gives no keyboard" {
    try testing.expect(Lib.load("libxkbcommon-absent.so.0") == null);
}

test "a keysym gives its evdev keycode and modifiers in the active layout" {
    var lib = Lib.load(library_name) orelse return error.SkipZigTest;
    const us = named(&lib, "us") orelse return error.SkipZigTest;
    defer us.deinit();
    // KEY_A is 30.
    try testing.expectEqual(Stroke{ .key = 30, .mods = 0 }, us.find(us.keysymOf('a'), 0).?);
    const upper = us.find(us.keysymOf('A'), 0).?;
    try testing.expectEqual(@as(u32, 30), upper.key);
    var names: [8][]const u8 = undefined;
    try testing.expectEqualStrings("Shift", us.modifierNames(upper.mods, &names)[0]);
    // No key types é in us: known before anything is sent.
    try testing.expect(us.find(us.keysymOf('é'), 0) == null);

    const fr = named(&lib, "fr") orelse return error.SkipZigTest;
    defer fr.deinit();
    // é is the unshifted 2 (KEY_2 is 3) in fr; @ is AltGr+0 (KEY_0 is 11).
    try testing.expectEqual(Stroke{ .key = 3, .mods = 0 }, fr.find(fr.keysymOf('é'), 0).?);
    const at = fr.find(fr.keysymOf('@'), 0).?;
    try testing.expectEqual(@as(u32, 11), at.key);
    try testing.expectEqualStrings("Mod5", fr.modifierNames(at.mods, &names)[0]);
    try testing.expectEqualStrings("French", fr.layoutName(0));
    // A key by its XKB name, and a modifier by its name.
    try testing.expectEqual(@as(?u32, 183), us.keyByName("FK13")); // KEY_F13
    try testing.expectEqual(@as(?u32, 82), us.keyByName("KP0")); // KEY_KP0
    try testing.expect(us.keyByName("NOKEY") == null);
    try testing.expect(us.modIndex("Shift") != null);
    // A keypad digit needs NumLock, a locked modifier: no press gives it.
    try testing.expect(us.find(c.XKB_KEY_KP_0, 0) == null);
}

test "a keymap text compiles, and garbage does not" {
    var lib = Lib.load(library_name) orelse return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    try testing.expect(Keymap.fromString(&lib, "xkb_keymap { garbage", &buf) == null);
}
