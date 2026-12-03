//! The witness and the user of the background mode under GNOME (US-100),
//! shared by `selftest --background` and the Linux evals' agent (US-116,
//! US-123): a thread that reads through the extension's test interface,
//! every 50 ms, the focused window, the pointer, the clipboard owner's
//! changes and the injected input, and a RemoteDesktop session that
//! plays the user at the decoy (F15 every 250 ms).

const std = @import("std");
const keys = @import("core").keys;
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const xkb = @import("../wire/xkb.zig");
const shell = @import("shell.zig");
const gnome_input = @import("input.zig");
const Injector = @import("injector.zig").Injector;
const selftest = @import("../selftest.zig");
const FixtureLog = selftest.FixtureLog;
const num = selftest.num;
const isEvent = selftest.isEvent;
const argsOf = @import("selftest_capture.zig").argsOf;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const test1 = dbus.ifaces.org_neocompute_Shell1_Test;

/// F15 (KEY_F15, evdev 185) as the decoy's log names it: XKB code 193.
pub const f15_code = gnome_input.quiet_key + 8;

// ---------------------------------------------------------------- witness

/// What the witness reads of the session through the extension.
pub const Sample = struct {
    focus: u64 = 0,
    x: i32 = 0,
    y: i32 = 0,
    clipboard: u32 = 0,
    foreign: u32 = 0,
    /// The focused window's changes since the extension's start, each
    /// counted as it happens: a window that takes the focus and gives it
    /// back between two samples changes no `focus` read.
    changes: u32 = 0,
    device_buf: [64]u8 = undefined,
    device_len: usize = 0,
    at_ns: u64 = 0,

    fn device(s: *const Sample) []const u8 {
        return s.device_buf[0..s.device_len];
    }

    fn differs(s: Sample, base: Sample) ?[]const u8 {
        if (s.focus != base.focus or s.changes != base.changes) return "focused window";
        if (s.x != base.x or s.y != base.y) return "pointer";
        if (s.clipboard != base.clipboard) return "clipboard owner";
        if (s.foreign != base.foreign) return "injected input";
        return null;
    }

    pub fn format(s: Sample, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("[focus {d} (changes {d}), pointer ({d}, {d}), clipboard changes {d}, injected switches {d}{s}{s}]", .{ s.focus, s.changes, s.x, s.y, s.clipboard, s.foreign, if (s.device_len > 0) " last " else "", s.device() });
    }
};

pub const Violation = struct { what: []const u8, before: Sample, after: Sample };

/// The samples since `begin` in which each read differed from the base,
/// as the Windows witness counts them (evals/run.ps1).
pub const Kinds = struct {
    focus: u32 = 0,
    pointer: u32 = 0,
    clipboard: u32 = 0,
    injected: u32 = 0,

    pub fn add(k: *Kinds, s: Sample, base: Sample) void {
        if (s.focus != base.focus or s.changes != base.changes) k.focus += 1;
        if (s.x != base.x or s.y != base.y) k.pointer += 1;
        if (s.clipboard != base.clipboard) k.clipboard += 1;
        if (s.foreign != base.foreign) k.injected += 1;
    }
};

/// A thread with a session bus connection of its own, sampling every
/// 50 ms against the base `begin` took.
pub const Witness = struct {
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    owner_buf: [64]u8 = undefined,
    owner_len: usize = 0,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,
    want_base: bool = false,
    base: ?Sample = null,
    last: Sample = .{},
    count: u64 = 0,
    failures: u32 = 0,
    violation: ?Violation = null,
    kinds: Kinds = .{},
    since: u64 = 0,
    /// The decoy's log, read for keys other than F15.
    decoy: *FixtureLog,
    decoy_from: usize = 0,

    pub fn start(w: *Witness) !void {
        w.thread = try std.Thread.spawn(.{}, loop, .{w});
    }

    pub fn deinit(w: *Witness) void {
        w.stop.store(true, .release);
        if (w.thread) |t| t.join();
        w.thread = null;
    }

    fn read(a: Allocator, p: shell.Peer) ?Sample {
        const v = p.c.callTyped(a, p.dest, shell.object_path, test1.Witness, .{}, struct { u64, i32, i32, u32, u32, []const u8, u32 }, 1000) catch return null;
        var s: Sample = .{ .focus = v[0], .x = v[1], .y = v[2], .clipboard = v[3], .foreign = v[4], .changes = v[6], .at_ns = sock.nowNs() };
        s.device_len = @min(v[5].len, s.device_buf.len);
        @memcpy(s.device_buf[0..s.device_len], v[5][0..s.device_len]);
        return s;
    }

    fn loop(w: *Witness) void {
        var bus = dbus.Connection.session(w.gpa, w.map, 1000) catch return;
        defer bus.deinit();
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        const p: shell.Peer = .{ .c = &bus, .dest = w.owner_buf[0..w.owner_len] };
        var next = sock.nowNs();
        while (!w.stop.load(.acquire)) {
            _ = arena.reset(.retain_capacity);
            const s = read(arena.allocator(), p);
            w.lock.lockUncancelable(w.io);
            if (s) |got| {
                if (w.want_base) {
                    w.base = got;
                    w.want_base = false;
                } else if (w.base) |b| {
                    w.since += 1;
                    w.kinds.add(got, b);
                    if (w.violation == null) if (got.differs(b)) |what| {
                        w.violation = .{ .what = what, .before = w.last, .after = got };
                    };
                }
                w.last = got;
                w.count += 1;
            } else w.failures += 1;
            w.lock.unlock(w.io);
            next += 50 * std.time.ns_per_ms;
            const now = sock.nowNs();
            if (next > now) w.io.sleep(.fromNanoseconds(@intCast(next - now)), .awake) catch {} else next = now;
        }
    }

    /// Takes the session's state as the base; false when no sample came.
    pub fn begin(w: *Witness, a: Allocator) bool {
        w.lock.lockUncancelable(w.io);
        w.want_base = true;
        w.base = null;
        w.violation = null;
        w.kinds = .{};
        w.since = 0;
        w.lock.unlock(w.io);
        w.decoy_from = w.decoy.seen;
        // The decoy's log so far: only what comes from here counts.
        const Any = struct {
            fn is(_: void, _: std.json.ObjectMap) bool {
                return false;
            }
        };
        _ = w.decoy.wait(a, w.io, 1, {}, Any.is);
        w.decoy_from = w.decoy.seen;
        const until = sock.nowNs() + 500 * std.time.ns_per_ms;
        while (sock.nowNs() < until) {
            w.lock.lockUncancelable(w.io);
            const got = w.base != null;
            w.lock.unlock(w.io);
            if (got) return true;
            w.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        return false;
    }

    /// `samples` counts every sample of the thread, `since` those compared
    /// with the base, and `kinds` what each of them saw change.
    /// `inactive` counts the times the decoy's window stopped being active,
    /// as its own client saw it (GTK's `is-active`).
    pub const Verdict = struct { violation: ?Violation, keys: u32, f15: u32, samples: u64, other_key: ?[]const u8, kinds: Kinds = .{}, since: u64 = 0, inactive: u32 = 0 };

    /// What changed since `begin`, after one more sample.
    pub fn end(w: *Witness, a: Allocator) Verdict {
        w.lock.lockUncancelable(w.io);
        const seen = w.count;
        w.lock.unlock(w.io);
        const until = sock.nowNs() + 300 * std.time.ns_per_ms;
        while (sock.nowNs() < until) {
            w.lock.lockUncancelable(w.io);
            const now = w.count;
            w.lock.unlock(w.io);
            if (now > seen + 1) break;
            w.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        w.lock.lockUncancelable(w.io);
        const v = w.violation;
        const samples = w.count;
        const kinds = w.kinds;
        const since = w.since;
        w.base = null;
        w.lock.unlock(w.io);
        // Every key the decoy logged since `begin`, and each time it was
        // no longer the active window.
        var verdict: Verdict = .{ .violation = v, .keys = 0, .f15 = 0, .samples = samples, .other_key = null, .kinds = kinds, .since = since };
        const Key = struct {
            fn is(_: void, o: std.json.ObjectMap) bool {
                return isEvent(o, "key") or isEvent(o, "active");
            }
        };
        while (w.decoy.wait(a, w.io, 1, {}, Key.is)) |k| {
            if (isEvent(k, "active")) {
                const value = k.get("value") orelse continue;
                if (value == .bool and !value.bool) verdict.inactive += 1;
                continue;
            }
            const pressed = k.get("pressed") orelse continue;
            if (pressed != .bool or !pressed.bool) continue;
            verdict.keys += 1;
            if (num(k.get("keycode")) == f15_code) {
                verdict.f15 += 1;
            } else if (verdict.other_key == null) {
                const n = k.get("name");
                verdict.other_key = if (n != null and n.? == .string) a.dupe(u8, n.?.string) catch "?" else "?";
            }
        }
        return verdict;
    }

    /// The witness's verdict as a failure, null when none.
    pub fn problem(a: Allocator, v: Verdict) ?[]const u8 {
        if (v.violation) |x| return argsOf(a, "{s} changed: before {f}, after {f}", .{ x.what, x.before, x.after });
        if (v.other_key) |k| return argsOf(a, "the decoy received {s}, a key other than F15", .{k});
        if (v.inactive > 0) return argsOf(a, "the decoy's window stopped being active {d} times (its own client saw it)", .{v.inactive});
        return null;
    }
};

// ---------------------------------------------------------------- the user

/// The user at the decoy: a RemoteDesktop session of the selftest's own
/// that presses F15 every 250 ms, and on request Escape, or the re-arm
/// shortcut (pressed, or held).
pub const User = struct {
    gpa: Allocator,
    io: std.Io,
    map: *const Environ.Map,
    rearm: keys.Combo,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    presses: std.atomic.Value(u32) = .init(0),
    /// 1 Escape, 2 the shortcut, 3 the shortcut held 1.5 s; the thread
    /// sets it back to 0 once done.
    request: std.atomic.Value(u8) = .init(0),
    /// CLOCK_MONOTONIC when the shortcut's key went down.
    chord_ns: std.atomic.Value(u64) = .init(0),

    pub fn start(u: *User) !void {
        u.thread = try std.Thread.spawn(.{}, loop, .{u});
    }

    pub fn deinit(u: *User) void {
        u.stop.store(true, .release);
        if (u.thread) |t| t.join();
        u.thread = null;
    }

    fn loop(u: *User) void {
        var bus = dbus.Connection.session(u.gpa, u.map, 1000) catch return u.failed.store(true, .release);
        defer bus.deinit();
        var why: []const u8 = "";
        var inj = Injector.open(u.gpa, &bus, &why) orelse return u.failed.store(true, .release);
        defer inj.close();
        var lib = xkb.Lib.load(xkb.library_name) orelse return u.failed.store(true, .release);
        defer _ = std.c.dlclose(lib.handle);
        var arena: std.heap.ArenaAllocator = .init(u.gpa);
        defer arena.deinit();
        const km_text = inj.ctx.keymap() orelse return u.failed.store(true, .release);
        const buf = arena.allocator().alloc(u8, km_text.text.len + 1) catch return u.failed.store(true, .release);
        const km = xkb.Keymap.fromString(&lib, km_text.text, buf) orelse return u.failed.store(true, .release);
        defer km.deinit();
        const chord = gnome_input.resolve(km, u.rearm, km_text.group) catch return u.failed.store(true, .release);
        // The first key of a new session is lost (audit 4.1).
        inj.tap(gnome_input.quiet_key) catch {};
        u.ready.store(true, .release);
        var next = sock.nowNs();
        while (!u.stop.load(.acquire)) {
            switch (u.request.load(.acquire)) {
                0 => {},
                1 => {
                    inj.tap(1) catch {};
                    u.request.store(0, .release);
                },
                else => |req| {
                    for (chord.mods[0..chord.mods_len]) |m| {
                        inj.key(m, true) catch {};
                        u.io.sleep(.fromMilliseconds(30), .awake) catch {};
                    }
                    u.chord_ns.store(sock.nowNs(), .release);
                    inj.key(chord.key, true) catch {};
                    u.io.sleep(.fromMilliseconds(if (req == 3) 1500 else 30), .awake) catch {};
                    inj.key(chord.key, false) catch {};
                    var i = chord.mods_len;
                    while (i > 0) {
                        i -= 1;
                        inj.key(chord.mods[i], false) catch {};
                    }
                    u.request.store(0, .release);
                },
            }
            const now = sock.nowNs();
            if (now >= next) {
                inj.tap(gnome_input.quiet_key) catch {};
                _ = u.presses.fetchAdd(1, .acq_rel);
                next = now + 250 * std.time.ns_per_ms;
            }
            u.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }

    /// Asks for `req` and waits until it was pressed.
    pub fn press(u: *User, req: u8) bool {
        u.request.store(req, .release);
        const until = sock.nowNs() + 5 * std.time.ns_per_s;
        while (u.request.load(.acquire) != 0) {
            if (sock.nowNs() > until) return false;
            u.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
        return true;
    }
};
