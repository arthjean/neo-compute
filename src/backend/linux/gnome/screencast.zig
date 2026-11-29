//! GNOME's screen and window frames through Mutter's ScreenCast, read with
//! libpipewire loaded by dlopen (US-097, decision 0014 D10 and D11): the
//! capture route since probe A25 found the extension's too slow (361 ms
//! p95 for a 1920x1080 screen against a 30 ms budget).
//!
//! A stream is a ScreenCast session of this process's own D-Bus connection
//! (it dies with it) recording one monitor (`RecordMonitor`) or one window
//! (`RecordWindow`), whose PipeWire node is read by its `object.serial`
//! (audit 4.1). Mutter sends a frame only on damage, and the first one
//! 19 to 37 ms after `Start`: a stream stays open while the server runs,
//! and a capture returns the last frame received. Frames arrive BGRx in a
//! memfd (no modifier is offered, so no DMA-BUF), on PipeWire's own thread
//! (`pw_thread_loop`), which copies each into a triple buffer the
//! dispatcher swaps without copying.
//!
//! Every session lights GNOME's screen sharing indicator, which the user
//! may click to stop them all (D11): an end the server did not ask for,
//! outside a locked screen and for a window still there, is that stop,
//! and the server pauses as on its kill switch until the physical re-arm.
//!
//! The function types come from the pinned headers through translate-c
//! (`pipewire.h`); the inline functions of those headers (the registry's
//! methods, the spa_pod builder) are Zig code of that module. Each defect
//! of this C layer counts for condition 3 of decision 0001 (D12).

const std = @import("std");
const c = @import("pipewire_h");
const dbus = @import("../wire/dbus.zig");
const sock = @import("../wire/sock.zig");
const Allocator = std.mem.Allocator;

const cast_iface = dbus.ifaces.org_gnome_Mutter_ScreenCast;
const session_iface = dbus.ifaces.org_gnome_Mutter_ScreenCast_Session;
const stream_iface = dbus.ifaces.org_gnome_Mutter_ScreenCast_Stream;
const config_iface = dbus.ifaces.org_gnome_Mutter_DisplayConfig;
/// A session Mutter closes this long after a change of the monitors (or
/// before the change is signalled) ended with it, not by the user: Mutter
/// closes every monitor stream when the layout changes (measured, a scale
/// change).
const layout_close_ms = 3000;
/// How long a lone `Closed` waits for the `MonitorsChanged` that may follow
/// it before it counts as the user's stop.
const layout_wait_ms = 300;
pub const cast_name = "org.gnome.Mutter.ScreenCast";
const cast_path = "/org/gnome/Mutter/ScreenCast";

pub const library_name = "libpipewire-0.3.so.0";
/// PRD, edge case 20 and US-097.
pub const missing_text = "libpipewire introuvable : installe pipewire-libs, ou lance neo-compute setup pour la capture par l'extension.";
/// PRD, edge case 19 and US-097 (D11).
pub const stopped_text = "Partage d'écran arrêté par l'utilisateur : en pause. Attends qu'Arthur réarme.";
pub const failed_text = "Capture indisponible : le flux ScreenCast de GNOME n'a rendu aucune image. Réessaie.";

/// How long a new stream may take to give its first frame (audit 4.1:
/// 19 to 37 ms).
const first_frame_ms = 1000;
/// The bound of one ScreenCast call.
const call_ms = 1000;
/// Window streams kept open at once: the oldest goes first.
const max_windows = 4;

/// The functions this reader calls, resolved by name (`pw_` + field).
pub const Lib = struct {
    handle: *anyopaque,
    init: *const c.pw_init,
    thread_loop_new: *const c.pw_thread_loop_new,
    thread_loop_destroy: *const c.pw_thread_loop_destroy,
    thread_loop_start: *const c.pw_thread_loop_start,
    thread_loop_stop: *const c.pw_thread_loop_stop,
    thread_loop_lock: *const c.pw_thread_loop_lock,
    thread_loop_unlock: *const c.pw_thread_loop_unlock,
    thread_loop_get_loop: *const c.pw_thread_loop_get_loop,
    context_new: *const c.pw_context_new,
    context_destroy: *const c.pw_context_destroy,
    context_connect: *const c.pw_context_connect,
    core_disconnect: *const c.pw_core_disconnect,
    properties_new: *const c.pw_properties_new,
    stream_new: *const c.pw_stream_new,
    stream_destroy: *const c.pw_stream_destroy,
    stream_add_listener: *const c.pw_stream_add_listener,
    stream_connect: *const c.pw_stream_connect,
    stream_disconnect: *const c.pw_stream_disconnect,
    stream_dequeue_buffer: *const c.pw_stream_dequeue_buffer,
    stream_queue_buffer: *const c.pw_stream_queue_buffer,
    stream_update_params: *const c.pw_stream_update_params,
    proxy_destroy: *const c.pw_proxy_destroy,

    /// The library named `name`, or null when it is missing or lacks one
    /// of the functions.
    pub fn load(name: [:0]const u8) ?Lib {
        const handle = std.c.dlopen(name, .{ .NOW = true }) orelse return null;
        var lib: Lib = undefined;
        lib.handle = handle;
        inline for (@typeInfo(Lib).@"struct".field_names) |field| {
            if (comptime std.mem.eql(u8, field, "handle")) continue;
            const sym = std.c.dlsym(handle, "pw_" ++ field) orelse {
                _ = std.c.dlclose(handle);
                return null;
            };
            @field(lib, field) = @ptrCast(@alignCast(sym));
        }
        lib.init(null, null);
        return lib;
    }

    pub fn close(lib: *Lib) void {
        _ = std.c.dlclose(lib.handle);
    }
};

/// What a stream records.
pub const Target = union(enum) {
    /// A monitor by its connector (`DisplayConfig`).
    monitor: Connector,
    /// A window by Mutter's id.
    window: u64,
};

pub const Connector = struct {
    buf: [32]u8 = undefined,
    len: usize = 0,

    pub fn of(s: []const u8) Connector {
        var k: Connector = .{ .len = @min(s.len, 32) };
        @memcpy(k.buf[0..k.len], s[0..k.len]);
        return k;
    }

    pub fn text(k: *const Connector) []const u8 {
        return k.buf[0..k.len];
    }
};

fn sameTarget(a: Target, b: Target) bool {
    return switch (a) {
        .monitor => |m| b == .monitor and std.mem.eql(u8, m.text(), b.monitor.text()),
        .window => |w| b == .window and b.window == w,
    };
}

/// One frame for the core: BGRx rows of `stride` bytes, valid until the
/// next capture of the same stream.
pub const Frame = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
    stride: usize,
    /// A frame arrived since the previous capture of this stream.
    fresh: bool,
    /// The part of the frame the source fills (`SPA_META_VideoCrop`): a
    /// window stream is sized for the largest the window may grow, and its
    /// buffer lies at the crop. Null when the frame carried none.
    crop: ?Region = null,
};

pub const Shot = union(enum) {
    ok: Frame,
    /// The user stopped the sharing (D11).
    stopped,
    /// The stream ended without the user: its window went, or the screen
    /// locked.
    ended,
    failed: []const u8,
};

/// One recording: its ScreenCast session and the PipeWire stream that
/// reads its node. Pinned: PipeWire's callbacks hold its address.
const Stream = struct {
    owner: *ScreenCast,
    target: Target,
    session_buf: [128]u8 = undefined,
    session_len: usize = 0,
    stream: ?*c.struct_pw_stream = null,
    hook: c.struct_spa_hook = .{},
    /// Set from PipeWire's thread, read under its lock.
    width: u32 = 0,
    height: u32 = 0,
    bufs: [3][]u8 = .{ &.{}, &.{}, &.{} },
    /// The front buffer a new format replaced: the core may still read
    /// the frame it gave, valid until the next capture of this stream,
    /// which frees it.
    retired: []u8 = &.{},
    /// The crop of each of the three buffers, by buffer index.
    crops: [3]?Region = @splat(null),
    writing: usize = 0,
    ready: usize = 1,
    front: usize = 2,
    /// Frames copied so far, and the count the front buffer holds.
    ready_seq: u64 = 0,
    front_seq: u64 = 0,
    /// Frames copied with a pixel that is not black, sampled.
    lit_seq: u64 = 0,
    /// The regions Mutter said changed (`SPA_META_VideoDamage`), in stream
    /// pixels, newest last: `damage_seq` counts every region pushed, and a
    /// frame without the metadata pushes the whole frame. Written on
    /// PipeWire's thread, read under its lock.
    damage: [damage_ring]Region = undefined,
    damage_seq: u64 = 0,
    /// Frames that came with Mutter's damage metadata.
    damaged_frames: u64 = 0,
    /// Frames whose changed regions came from comparing tiles, Mutter's
    /// damage being the whole frame.
    diffed_frames: u64 = 0,
    /// A frame since the last copy gave the whole frame as its damage.
    whole_pending: bool = false,
    /// Hashes of the last copied frame's tiles (`tile` px), row by row.
    tiles: []u64 = &.{},
    /// The count the last capture and the last look for changes saw.
    shot_seq: u64 = 0,
    look_seq: u64 = 0,
    streaming: bool = false,
    /// PipeWire ended the stream (its node went) without this side
    /// asking.
    ended: bool = false,
    /// This side is closing it: its end is no user's.
    closing: bool = false,
    last_use_ns: u64 = 0,

    fn session(s: *const Stream) []const u8 {
        return s.session_buf[0..s.session_len];
    }

    fn push(s: *Stream, r: Region) void {
        s.damage[@intCast(s.damage_seq % damage_ring)] = r;
        s.damage_seq += 1;
    }

    /// The regions a frame's metadata names; the whole frame without it.
    /// A frame whose chunk is empty or corrupted changed nothing shown.
    /// Mutter 51.1's monitor stream gives the whole frame as every frame's
    /// damage: its damage is gathered in a `BEFORE_PAINT` watch, which the
    /// stage always notifies with no redraw clip, so the whole stream is
    /// damaged (`meta_stage_before_paint`, `meta_stream_source_accumulate_damage`).
    /// Such a frame's regions come from comparing its tiles with the
    /// previous frame's (`diffTiles`); regions Mutter does give are kept.
    fn noteDamage(s: *Stream, b: *c.struct_pw_buffer) void {
        const sb = b.buffer;
        if (sb == null) return;
        if (sb.*.n_datas >= 1 and sb.*.datas[0].chunk != null) {
            const chunk = sb.*.datas[0].chunk;
            if (chunk.*.size == 0 or chunk.*.flags & @as(i32, @intCast(c.SPA_CHUNK_FLAG_CORRUPTED)) != 0) return;
        }
        const whole: Region = .{ .x = 0, .y = 0, .w = @intCast(s.width), .h = @intCast(s.height) };
        const meta = c.spa_buffer_find_meta(sb, c.SPA_META_VideoDamage);
        if (meta == null or meta.*.data == null) return s.wholeFrame(whole);
        s.damaged_frames += 1;
        const n = @min(meta.*.size / @sizeOf(c.struct_spa_meta_region), max_frame_regions);
        const regions: [*]const c.struct_spa_meta_region = @ptrCast(@alignCast(meta.*.data.?));
        var count: usize = 0;
        for (regions[0..n]) |m| {
            // A region of size 0 ends the list (spa_meta_region_is_valid).
            if (m.region.size.width == 0 or m.region.size.height == 0) break;
            count += 1;
        }
        if (count == 0) return;
        const first = regions[0].region;
        if (count == 1 and first.position.x <= 0 and first.position.y <= 0 and first.size.width >= s.width and first.size.height >= s.height) return s.wholeFrame(whole);
        for (regions[0..count]) |m| s.push(.{ .x = m.region.position.x, .y = m.region.position.y, .w = @intCast(m.region.size.width), .h = @intCast(m.region.size.height) });
        // A full list may have dropped regions: the whole frame then.
        if (count == max_frame_regions) s.push(whole);
    }

    fn wholeFrame(s: *Stream, whole: Region) void {
        if (s.target == .monitor) s.whole_pending = true else s.push(whole);
    }

    /// The tiles of the frame just copied (`px`) that differ from the
    /// previous frame's, as runs of tiles along each row of tiles. Every
    /// row is hashed: a sampled hash would miss a change of one pixel row.
    fn diffTiles(s: *Stream, px: []const u8) void {
        const whole: Region = .{ .x = 0, .y = 0, .w = @intCast(s.width), .h = @intCast(s.height) };
        const tw = (s.width + tile - 1) / tile;
        const th = (s.height + tile - 1) / tile;
        const n = @as(usize, tw) * th;
        const row = @as(usize, s.width) * 4;
        const fresh = s.tiles.len != n;
        if (fresh) {
            if (s.tiles.len > 0) s.owner.gpa.free(s.tiles);
            s.tiles = s.owner.gpa.alloc(u64, n) catch &.{};
            if (s.tiles.len != n) return s.push(whole);
            s.push(whole);
        } else s.diffed_frames += 1;
        for (0..th) |ty| {
            var run: ?u32 = null;
            const y0 = ty * tile;
            const y1 = @min(s.height, y0 + tile);
            for (0..tw + 1) |tx| {
                var changed = false;
                if (tx < tw) {
                    const x0 = tx * tile;
                    const x1 = @min(s.width, x0 + tile);
                    const h = neo_pixel_hash(px.ptr, row, x0, x1, y0, y1, 1, 0x6e656f2d636f6d70);
                    const i = ty * tw + tx;
                    changed = !fresh and h != s.tiles[i];
                    s.tiles[i] = h;
                }
                if (changed and run == null) run = @intCast(tx);
                if (!changed) if (run) |r0| {
                    const x0: i32 = @intCast(r0 * tile);
                    s.push(.{ .x = x0, .y = @intCast(y0), .w = @as(i32, @intCast(@min(s.width, tx * tile))) - x0, .h = @intCast(y1 - y0) });
                    run = null;
                };
            }
        }
    }
};

/// Tile side for the frames whose damage is the whole frame.
const tile = 64;

/// src/core/pixel_hash.zig, built ReleaseFast in every mode.
extern fn neo_pixel_hash(src: [*]const u8, stride: usize, x0: usize, x1: usize, y0: usize, y1: usize, step: usize, seed: u64) callconv(.c) u64;

/// The regions of `ring` pushed after count `since`, `seq` being the
/// count now.
fn ringSince(ring: []const Region, seq: u64, since: u64, out: []Region) Damage {
    if (since >= seq) return .{ .seq = seq, .whole = false, .regions = &.{} };
    const n = seq - since;
    if (n > ring.len or n > out.len) return .{ .seq = seq, .whole = true, .regions = &.{} };
    var i: usize = 0;
    var k = since;
    while (k < seq) : (k += 1) {
        out[i] = ring[@intCast(k % ring.len)];
        i += 1;
    }
    return .{ .seq = seq, .whole = false, .regions = out[0..i] };
}

const Node = struct { id: u32, serial: u64 };

/// One changed region of a frame, in its stream's pixels.
pub const Region = struct { x: i32, y: i32, w: i32, h: i32 };

/// Regions kept per stream: more than one look's worth at 60 Hz.
const damage_ring = 256;
/// Regions read from one frame's metadata, at most: Mutter sends one per
/// rectangle of the stage view's redraw clip.
const max_frame_regions = 32;

/// Regions of a stream since a look (`Stream.damage_seq` then).
pub const Damage = struct {
    /// The stream's count now, for the next look.
    seq: u64,
    /// More changed than the ring kept: the whole frame changed.
    whole: bool,
    regions: []const Region,
};

pub const ScreenCast = struct {
    gpa: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    lib: *const Lib,
    /// This reader's own session bus connection: its sessions die with it.
    bus: ?dbus.Connection = null,
    arena: std.heap.ArenaAllocator,
    loop: ?*c.struct_pw_thread_loop = null,
    context: ?*c.struct_pw_context = null,
    core: ?*c.struct_pw_core = null,
    registry: ?*c.struct_pw_registry = null,
    registry_hook: c.struct_spa_hook = .{},
    /// Nodes of the PipeWire registry, written on its thread.
    nodes: [128]Node = undefined,
    nodes_len: usize = 0,
    monitors: [8]?*Stream = @splat(null),
    windows: [max_windows]?*Stream = @splat(null),
    /// A stream ended that this side did not close: whether it was the
    /// user's stop is decided on the dispatcher's thread (`ended`).
    unexpected: std.atomic.Value(bool) = .init(false),
    /// Why the last call failed.
    why: []const u8 = failed_text,
    /// CLOCK_MONOTONIC of the last `MonitorsChanged`.
    monitors_ns: u64 = 0,
    /// ScreenCast sessions opened so far, and how long the last one took
    /// from CreateSession to its first frame.
    opened: u32 = 0,
    open_ns: u64 = 0,

    pub fn init(gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, lib: *const Lib) ScreenCast {
        return .{ .gpa = gpa, .io = io, .env = env, .lib = lib, .arena = .init(gpa) };
    }

    pub fn deinit(sc: *ScreenCast) void {
        for (&sc.monitors) |*m| if (m.*) |s| sc.close(s, m);
        for (&sc.windows) |*w| if (w.*) |s| sc.close(s, w);
        if (sc.loop) |loop| {
            sc.lib.thread_loop_lock(loop);
            if (sc.registry) |r| sc.lib.proxy_destroy(@ptrCast(r));
            if (sc.core) |core| _ = sc.lib.core_disconnect(core);
            sc.lib.thread_loop_unlock(loop);
            sc.lib.thread_loop_stop(loop);
            if (sc.context) |ctx| sc.lib.context_destroy(ctx);
            sc.lib.thread_loop_destroy(loop);
        }
        if (sc.bus) |*b| b.deinit();
        sc.arena.deinit();
    }

    fn scratch(sc: *ScreenCast) Allocator {
        _ = sc.arena.reset(.retain_capacity);
        return sc.arena.allocator();
    }

    // ------------------------------------------------------------ captures

    /// The last frame of monitor `connector` (display `index`), its stream
    /// opened on first use.
    pub fn monitor(sc: *ScreenCast, index: usize, connector: []const u8) Shot {
        if (index >= sc.monitors.len) return .{ .failed = failed_text };
        return sc.shot(&sc.monitors[index], .{ .monitor = .of(connector) }, false);
    }

    /// The last frame of window `id`: the window alone, whatever covers it
    /// (audit 4.1), its stream opened on first use.
    pub fn window(sc: *ScreenCast, id: u64) Shot {
        for (&sc.windows) |*w| if (w.*) |s| if (s.target == .window and s.target.window == id) return sc.shot(w, .{ .window = id }, false);
        // A free slot, else the stream used longest ago.
        var slot: *?*Stream = &sc.windows[0];
        for (&sc.windows) |*w| {
            if (w.* == null) {
                slot = w;
                break;
            }
            if (w.*.?.last_use_ns < slot.*.?.last_use_ns) slot = w;
        }
        if (slot.*) |s| sc.close(s, slot);
        return sc.shot(slot, .{ .window = id }, false);
    }

    /// Whether monitor `index` changed since the previous look: the frame
    /// with `fresh` set when a new one arrived.
    pub fn look(sc: *ScreenCast, index: usize, connector: []const u8) Shot {
        if (index >= sc.monitors.len) return .{ .failed = failed_text };
        return sc.shot(&sc.monitors[index], .{ .monitor = .of(connector) }, true);
    }

    fn shot(sc: *ScreenCast, slot: *?*Stream, target: Target, looking: bool) Shot {
        if (slot.*) |s| if (s.ended or !sameTarget(s.target, target)) sc.close(s, slot);
        const s = slot.* orelse blk: {
            const opened = sc.open(target) orelse return .{ .failed = sc.why };
            slot.* = opened;
            break :blk opened;
        };
        s.last_use_ns = sock.nowNs();
        const lib = sc.lib;
        lib.thread_loop_lock(sc.loop.?);
        defer lib.thread_loop_unlock(sc.loop.?);
        if (s.ended) return .ended;
        // The previous capture's frame is no longer the core's.
        if (s.retired.len > 0) sc.gpa.free(s.retired);
        s.retired = &.{};
        if (s.ready_seq > s.front_seq) {
            std.mem.swap(usize, &s.ready, &s.front);
            s.front_seq = s.ready_seq;
        }
        const seen = if (looking) &s.look_seq else &s.shot_seq;
        const fresh = s.front_seq > seen.*;
        seen.* = s.front_seq;
        // A new format whose buffers could not be allocated.
        if (s.bufs[s.front].len != @as(usize, s.width) * s.height * 4) return .{ .failed = failed_text };
        return .{ .ok = .{ .pixels = s.bufs[s.front], .width = s.width, .height = s.height, .stride = @as(usize, s.width) * 4, .fresh = fresh, .crop = s.crops[s.front] } };
    }

    /// The regions monitor `index` changed since its count was `since`,
    /// copied into `out`, whose capacity bounds them (else `whole`). Null
    /// without an open stream: nothing watches that display.
    pub fn damageSince(sc: *ScreenCast, index: usize, since: u64, out: []Region) ?Damage {
        if (index >= sc.monitors.len) return null;
        const s = sc.monitors[index] orelse return null;
        const lib = sc.lib;
        lib.thread_loop_lock(sc.loop.?);
        defer lib.thread_loop_unlock(sc.loop.?);
        if (s.ended) return null;
        return ringSince(&s.damage, s.damage_seq, since, out);
    }

    /// Whether any stream of monitor `index` is open.
    pub fn watching(sc: *const ScreenCast, index: usize) bool {
        return index < sc.monitors.len and sc.monitors[index] != null;
    }

    /// Of monitor `index`: frames with Mutter's damage metadata, frames
    /// copied, and frames whose regions came from tiles (the selftest
    /// reads the route taken).
    pub fn damageStats(sc: *ScreenCast, index: usize) [3]u64 {
        if (index >= sc.monitors.len) return .{ 0, 0, 0 };
        const s = sc.monitors[index] orelse return .{ 0, 0, 0 };
        sc.lib.thread_loop_lock(sc.loop.?);
        defer sc.lib.thread_loop_unlock(sc.loop.?);
        return .{ s.damaged_frames, s.ready_seq, s.diffed_frames };
    }

    /// Reads the `Closed` signals that came since the last look: a session
    /// that ends without this side asking ended its stream (the indicator's
    /// stop, a lock, its window gone). PipeWire's stream says nothing when
    /// its node goes (measured: neither error nor unconnected 2 s after the stop).
    pub fn pollClosed(sc: *ScreenCast) void {
        const b = if (sc.bus) |*b| b else return;
        const a = sc.scratch();
        var closed_ns: ?u64 = null;
        while (true) {
            const m = (b.next(a, 0) catch return) orelse break;
            m.closeFds();
            if (m.is(config_iface.MonitorsChanged)) {
                sc.monitors_ns = sock.nowNs();
                continue;
            }
            if (!m.is(session_iface.Closed)) continue;
            const path = m.header.path orelse continue;
            for (sc.monitors ++ sc.windows) |slot| if (slot) |s| if (std.mem.eql(u8, s.session(), path)) {
                if (sc.loop) |loop| sc.lib.thread_loop_lock(loop);
                s.ended = true;
                if (sc.loop) |loop| sc.lib.thread_loop_unlock(loop);
                closed_ns = sock.nowNs();
            };
        }
        const at = closed_ns orelse return;
        // A change of the monitors closes every monitor stream: those ends
        // are reopened at the next capture, silently. The signal may come
        // after the Closed: a lone one waits for it a moment.
        const apart = if (at > sc.monitors_ns) at - sc.monitors_ns else sc.monitors_ns - at;
        if (sc.monitors_ns > 0 and apart < layout_close_ms * std.time.ns_per_ms) return;
        const deadline = sock.nowNs() + layout_wait_ms * std.time.ns_per_ms;
        while (sock.nowNs() < deadline) {
            const left: u32 = @intCast(@max(1, (deadline -| sock.nowNs()) / std.time.ns_per_ms));
            const m = (b.next(a, left) catch break) orelse break;
            m.closeFds();
            if (m.is(config_iface.MonitorsChanged)) {
                sc.monitors_ns = sock.nowNs();
                return;
            }
        }
        sc.unexpected.store(true, .release);
    }

    /// Whether a stream ended that this side did not close; each ended
    /// stream is closed. `window_gone` tells of a window stream whose
    /// window no longer exists.
    pub fn ended(sc: *ScreenCast, ctx: anytype, comptime window_gone: fn (@TypeOf(ctx), u64) bool) bool {
        if (!sc.unexpected.swap(false, .acq_rel)) return false;
        var user = false;
        for (&sc.monitors) |*m| if (m.*) |s| if (s.ended) {
            user = true;
            sc.close(s, m);
        };
        for (&sc.windows) |*w| if (w.*) |s| if (s.ended) {
            if (!window_gone(ctx, s.target.window)) user = true;
            sc.close(s, w);
        };
        return user;
    }

    /// Whether a stream records window `id`: its client then draws again,
    /// suspended or not (US-103, measured).
    pub fn recording(sc: *const ScreenCast, id: u64) bool {
        for (sc.windows) |w| if (w) |s| if (s.target == .window and s.target.window == id) return true;
        return false;
    }

    /// The size of window `id`'s stream, for the selftest.
    pub fn windowSize(sc: *ScreenCast, id: u64) ?[2]u32 {
        for (sc.windows) |w| if (w) |s| if (s.target.window == id) return .{ s.width, s.height };
        return null;
    }

    /// Whether any stream is open (the sharing indicator is on).
    pub fn sharing(sc: *const ScreenCast) bool {
        for (sc.monitors) |s| if (s != null) return true;
        for (sc.windows) |s| if (s != null) return true;
        return false;
    }

    // ------------------------------------------------------------ PipeWire

    /// PipeWire's thread, context and connection, once.
    fn connectPipewire(sc: *ScreenCast) bool {
        if (sc.core != null) return true;
        const lib = sc.lib;
        const loop = sc.loop orelse blk: {
            const l = lib.thread_loop_new("neo-compute-screencast", null) orelse {
                sc.why = "Capture indisponible : le fil de PipeWire ne démarre pas. Réessaie.";
                return false;
            };
            sc.loop = l;
            break :blk l;
        };
        if (sc.context == null) {
            sc.context = lib.context_new(lib.thread_loop_get_loop(loop), null, 0) orelse {
                sc.why = "Capture indisponible : le contexte PipeWire ne s'ouvre pas. Réessaie.";
                return false;
            };
            if (lib.thread_loop_start(loop) < 0) {
                sc.why = "Capture indisponible : le fil de PipeWire ne démarre pas. Réessaie.";
                return false;
            }
        }
        lib.thread_loop_lock(loop);
        defer lib.thread_loop_unlock(loop);
        const core = lib.context_connect(sc.context, null, 0) orelse {
            sc.why = "Capture indisponible : PipeWire ne répond pas sur cette session (pipewire arrêté ?). Réessaie.";
            return false;
        };
        sc.core = core;
        const registry = c.pw_core_get_registry(core, c.PW_VERSION_REGISTRY, 0) orelse {
            sc.why = "Capture indisponible : le registre de PipeWire ne s'ouvre pas. Réessaie.";
            return false;
        };
        sc.registry = registry;
        _ = c.pw_registry_add_listener(registry, &sc.registry_hook, &registry_events, sc);
        return true;
    }

    const registry_events: c.struct_pw_registry_events = .{
        .version = c.PW_VERSION_REGISTRY_EVENTS,
        .global = onGlobal,
        .global_remove = onGlobalRemove,
    };

    fn onGlobal(data: ?*anyopaque, id: u32, permissions: u32, kind: [*c]const u8, version: u32, props: [*c]const c.struct_spa_dict) callconv(.c) void {
        _ = .{ permissions, version };
        const sc: *ScreenCast = @ptrCast(@alignCast(data.?));
        if (kind == null or props == null) return;
        if (!std.mem.eql(u8, std.mem.span(kind), "PipeWire:Interface:Node")) return;
        const serial = dictGet(props, c.PW_KEY_OBJECT_SERIAL) orelse return;
        const n = std.fmt.parseInt(u64, serial, 10) catch return;
        if (sc.nodes_len == sc.nodes.len) {
            std.mem.copyForwards(Node, sc.nodes[0 .. sc.nodes.len - 1], sc.nodes[1..]);
            sc.nodes_len -= 1;
        }
        sc.nodes[sc.nodes_len] = .{ .id = id, .serial = n };
        sc.nodes_len += 1;
    }

    fn onGlobalRemove(data: ?*anyopaque, id: u32) callconv(.c) void {
        const sc: *ScreenCast = @ptrCast(@alignCast(data.?));
        var i: usize = 0;
        while (i < sc.nodes_len) {
            if (sc.nodes[i].id == id) {
                std.mem.copyForwards(Node, sc.nodes[i .. sc.nodes_len - 1], sc.nodes[i + 1 .. sc.nodes_len]);
                sc.nodes_len -= 1;
            } else i += 1;
        }
    }

    fn serialOf(sc: *ScreenCast, id: u32) ?u64 {
        for (sc.nodes[0..sc.nodes_len]) |n| if (n.id == id) return n.serial;
        return null;
    }

    // ------------------------------------------------------------ sessions

    fn sessionBus(sc: *ScreenCast) ?*dbus.Connection {
        if (sc.bus) |*b| return b;
        var b = dbus.Connection.session(sc.gpa, sc.env, call_ms) catch {
            sc.why = "Capture indisponible : le bus de session ne répond pas. Réessaie.";
            return null;
        };
        const a = sc.scratch();
        for ([_][]const u8{
            "type='signal',interface='org.gnome.Mutter.ScreenCast.Stream',member='PipeWireStreamAdded'",
            "type='signal',interface='org.gnome.Mutter.ScreenCast.Session',member='Closed'",
            "type='signal',interface='org.gnome.Mutter.DisplayConfig',member='MonitorsChanged'",
        }) |rule| b.addMatch(a, rule, call_ms) catch {
            b.deinit();
            sc.why = "Capture indisponible : le bus de session ne répond pas. Réessaie.";
            return null;
        };
        sc.bus = b;
        return &sc.bus.?;
    }

    /// A new stream; a window stream whose first second gave black frames
    /// only is opened once more (its texture was not painted yet, measured
    /// once in three runs).
    fn open(sc: *ScreenCast, target: Target) ?*Stream {
        const s = sc.openOnce(target) orelse return null;
        sc.lib.thread_loop_lock(sc.loop.?);
        const lit_once = s.lit_seq > 0;
        sc.lib.thread_loop_unlock(sc.loop.?);
        if (target == .monitor or lit_once) return s;
        sc.destroy(s);
        return sc.openOnce(target);
    }

    fn openOnce(sc: *ScreenCast, target: Target) ?*Stream {
        const bus = sc.sessionBus() orelse return null;
        if (!sc.connectPipewire()) return null;
        const a = sc.scratch();
        const t0 = sock.nowNs();
        const s = sc.gpa.create(Stream) catch return null;
        s.* = .{ .owner = sc, .target = target };
        var keep = false;
        defer if (!keep) sc.destroy(s);
        const no_props: []const dbus.DictEntry([]const u8, dbus.Variant) = &.{};
        const path = (bus.callTyped(a, cast_name, cast_path, cast_iface.CreateSession, .{no_props}, struct { dbus.ObjectPath }, call_ms) catch |e| return sc.busFailed(bus, e))[0].path;
        if (path.len > s.session_buf.len) return null;
        @memcpy(s.session_buf[0..path.len], path);
        s.session_len = path.len;
        // The cursor is not in the image, as under Windows' DXGI.
        const hidden = dbus.Variant.of(a, @as(u32, 0)) catch return null;
        const stream_path = switch (target) {
            .monitor => |*m| (bus.callTyped(a, cast_name, path, session_iface.RecordMonitor, .{ m.text(), @as([]const dbus.DictEntry([]const u8, dbus.Variant), &.{.{ .key = "cursor-mode", .value = hidden }}) }, struct { dbus.ObjectPath }, call_ms) catch |e| return sc.busFailed(bus, e))[0].path,
            .window => |id| blk: {
                const wid = dbus.Variant.of(a, id) catch return null;
                const props = [_]dbus.DictEntry([]const u8, dbus.Variant){ .{ .key = "window-id", .value = wid }, .{ .key = "cursor-mode", .value = hidden } };
                break :blk (bus.callTyped(a, cast_name, path, session_iface.RecordWindow, .{@as([]const dbus.DictEntry([]const u8, dbus.Variant), &props)}, struct { dbus.ObjectPath }, call_ms) catch |e| return sc.busFailed(bus, e))[0].path;
            },
        };
        _ = bus.callTyped(a, cast_name, path, session_iface.Start, .{}, struct {}, call_ms) catch |e| return sc.busFailed(bus, e);
        const added = (bus.waitSignal(a, stream_iface.PipeWireStreamAdded, stream_path, call_ms) catch |e| return sc.busFailed(bus, e)) orelse {
            sc.why = "Capture indisponible : Mutter n'a ouvert aucun flux PipeWire en 1 s. Réessaie.";
            return null;
        };
        const node = (added.read(struct { u32 }) catch return null)[0];
        if (!sc.connectStream(s, node)) return null;
        if (!sc.firstFrame(s)) return null;
        keep = true;
        sc.opened += 1;
        sc.open_ns = sock.nowNs() - t0;
        return s;
    }

    fn busFailed(sc: *ScreenCast, bus: *dbus.Connection, e: dbus.Error) ?*Stream {
        sc.why = std.fmt.allocPrint(sc.arena.allocator(), "Capture indisponible : ScreenCast de Mutter a répondu {s}. Réessaie.", .{if (e == error.RemoteError) bus.errorText() else @errorName(e)}) catch failed_text;
        return null;
    }

    /// The PipeWire stream that reads node `node` (by its serial).
    fn connectStream(sc: *ScreenCast, s: *Stream, node: u32) bool {
        const lib = sc.lib;
        const loop = sc.loop.?;
        // The registry announces the node shortly after Mutter's signal.
        var serial: ?u64 = null;
        const deadline = sock.nowNs() + call_ms * std.time.ns_per_ms;
        while (serial == null) {
            lib.thread_loop_lock(loop);
            serial = sc.serialOf(node);
            lib.thread_loop_unlock(loop);
            if (serial != null) break;
            if (sock.nowNs() > deadline) {
                sc.why = "Capture indisponible : le nœud PipeWire de Mutter n'apparaît pas dans le registre. Réessaie.";
                return false;
            }
            sc.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        var serial_buf: [24]u8 = undefined;
        const serial_text = std.fmt.bufPrintSentinel(&serial_buf, "{d}", .{serial.?}, 0) catch return false;
        lib.thread_loop_lock(loop);
        defer lib.thread_loop_unlock(loop);
        const props = lib.properties_new(c.PW_KEY_MEDIA_TYPE, "Video", c.PW_KEY_MEDIA_CATEGORY, "Capture", c.PW_KEY_MEDIA_ROLE, "Screen", c.PW_KEY_TARGET_OBJECT, serial_text.ptr, @as(?[*:0]const u8, null));
        const stream = lib.stream_new(sc.core, "neo-compute", props) orelse return false;
        s.stream = stream;
        lib.stream_add_listener(stream, &s.hook, &stream_events, s);
        var buf: [1024]u8 align(8) = undefined;
        var params = [_][*c]const c.struct_spa_pod{enumFormat(&buf)};
        if (lib.stream_connect(stream, c.PW_DIRECTION_INPUT, c.PW_ID_ANY, c.PW_STREAM_FLAG_AUTOCONNECT | c.PW_STREAM_FLAG_MAP_BUFFERS, &params, params.len) < 0) {
            sc.why = "Capture indisponible : le flux PipeWire refuse la connexion. Réessaie.";
            return false;
        }
        return true;
    }

    /// Waits for the first frame. A window stream's first frames may be
    /// black, the window's texture not painted yet (measured under load):
    /// a lit one is awaited, and a black one taken at the deadline, which
    /// the core then refuses as blank.
    fn firstFrame(sc: *ScreenCast, s: *Stream) bool {
        const lib = sc.lib;
        const deadline = sock.nowNs() + first_frame_ms * std.time.ns_per_ms;
        var got = false;
        while (sock.nowNs() < deadline) {
            lib.thread_loop_lock(sc.loop.?);
            got = s.ready_seq > 0;
            const shown = s.lit_seq == s.ready_seq and got;
            const gone = s.ended;
            lib.thread_loop_unlock(sc.loop.?);
            if (shown or (got and s.target == .monitor)) return true;
            if (gone) break;
            sc.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        if (got and !s.ended) return true;
        sc.why = "Capture indisponible : le flux ScreenCast de GNOME n'a rendu aucune image en 1 s. Réessaie.";
        return false;
    }

    /// Closes one stream: its PipeWire side, then its session.
    fn close(sc: *ScreenCast, s: *Stream, slot: *?*Stream) void {
        slot.* = null;
        sc.destroy(s);
    }

    fn destroy(sc: *ScreenCast, s: *Stream) void {
        const lib = sc.lib;
        if (sc.loop) |loop| {
            lib.thread_loop_lock(loop);
            s.closing = true;
            if (s.stream) |stream| {
                c.spa_hook_remove(&s.hook);
                _ = lib.stream_disconnect(stream);
                lib.stream_destroy(stream);
            }
            s.stream = null;
            lib.thread_loop_unlock(loop);
        }
        if (s.session_len > 0) if (sc.bus) |*b| {
            _ = b.callTyped(sc.scratch(), cast_name, s.session(), session_iface.Stop, .{}, struct {}, call_ms) catch {};
        };
        for (s.bufs) |b| if (b.len > 0) sc.gpa.free(b);
        if (s.retired.len > 0) sc.gpa.free(s.retired);
        if (s.tiles.len > 0) sc.gpa.free(s.tiles);
        sc.gpa.destroy(s);
    }

    // ------------------------------------------------------------ stream events (PipeWire's thread)

    const stream_events: c.struct_pw_stream_events = .{
        .version = c.PW_VERSION_STREAM_EVENTS,
        .state_changed = onState,
        .param_changed = onParam,
        .process = onProcess,
    };

    fn onState(data: ?*anyopaque, old: c.enum_pw_stream_state, state: c.enum_pw_stream_state, err: [*c]const u8) callconv(.c) void {
        _ = .{ old, err };
        const s: *Stream = @ptrCast(@alignCast(data.?));
        if (state == c.PW_STREAM_STATE_STREAMING) s.streaming = true;
        // Ended: reopened at the next capture. Whether the user stopped it
        // is read from its session's `Closed` (`pollClosed`).
        if ((state == c.PW_STREAM_STATE_ERROR or state == c.PW_STREAM_STATE_UNCONNECTED) and !s.closing) s.ended = true;
    }

    fn onParam(data: ?*anyopaque, id: u32, param: [*c]const c.struct_spa_pod) callconv(.c) void {
        const s: *Stream = @ptrCast(@alignCast(data.?));
        if (id != c.SPA_PARAM_Format or param == null) return;
        const size = videoSize(param) orelse return;
        s.width = size[0];
        s.height = size[1];
        const len = @as(usize, size[0]) * size[1] * 4;
        for (&s.bufs, 0..) |*b, i| {
            if (b.len == len) continue;
            // The front buffer may be the frame the core is reading: it
            // goes at the next capture (`shot`).
            if (i == s.front and b.len > 0) {
                if (s.retired.len > 0) s.owner.gpa.free(s.retired);
                s.retired = b.*;
            } else if (b.len > 0) s.owner.gpa.free(b.*);
            b.* = s.owner.gpa.alloc(u8, len) catch &.{};
            // Black until a frame of the new size lands: never the
            // allocator's old bytes in an image.
            @memset(b.*, 0);
        }
        // Frames in shared memory, never DMA-BUF, with the regions that
        // changed in each.
        var buf: [256]u8 align(8) = undefined;
        var meta_buf: [256]u8 align(8) = undefined;
        var crop_buf: [256]u8 align(8) = undefined;
        var params = [_][*c]const c.struct_spa_pod{ buffersParam(&buf), metaParam(&meta_buf, c.SPA_META_VideoDamage, @sizeOf(c.struct_spa_meta_region) * max_frame_regions), metaParam(&crop_buf, c.SPA_META_VideoCrop, @sizeOf(c.struct_spa_meta_region)) };
        _ = s.owner.lib.stream_update_params(s.stream, &params, params.len);
    }

    fn onProcess(data: ?*anyopaque) callconv(.c) void {
        const s: *Stream = @ptrCast(@alignCast(data.?));
        const lib = s.owner.lib;
        const stream = s.stream orelse return;
        // Only the newest frame's pixels matter, but every frame's damage
        // does.
        var last: ?*c.struct_pw_buffer = null;
        while (lib.stream_dequeue_buffer(stream)) |b| {
            if (last) |l| _ = lib.stream_queue_buffer(stream, l);
            last = b;
            s.noteDamage(b);
        }
        const b = last orelse return;
        defer _ = lib.stream_queue_buffer(stream, b);
        const sb = b.*.buffer;
        if (sb == null or sb.*.n_datas < 1) return;
        const d = &sb.*.datas[0];
        const chunk = d.chunk;
        if (d.data == null or chunk == null) return;
        if (chunk.*.flags & @as(i32, @intCast(c.SPA_CHUNK_FLAG_CORRUPTED)) != 0 or chunk.*.size == 0) return;
        const row = @as(usize, s.width) * 4;
        const dst = s.bufs[s.writing];
        if (row == 0 or dst.len != row * s.height or chunk.*.stride < row) return;
        const stride: usize = @intCast(chunk.*.stride);
        const offset: usize = chunk.*.offset % @max(d.maxsize, 1);
        if (offset + stride * (s.height - 1) + row > d.maxsize) return;
        const src: [*]const u8 = @as([*]const u8, @ptrCast(d.data.?)) + offset;
        if (stride == row) {
            @memcpy(dst, src[0..dst.len]);
        } else for (0..s.height) |y| @memcpy(dst[y * row ..][0..row], src[y * stride ..][0..row]);
        s.crops[s.writing] = cropOf(sb);
        if (s.whole_pending) {
            s.whole_pending = false;
            s.diffTiles(dst);
        }
        std.mem.swap(usize, &s.writing, &s.ready);
        s.ready_seq += 1;
        if (lit(dst)) s.lit_seq = s.ready_seq;
    }
};

/// Whether a BGRx frame has a pixel that is not black, among 256 sampled.
fn lit(pixels: []const u8) bool {
    const n = pixels.len / 4;
    if (n == 0) return false;
    const step = @max(1, n / 256);
    var i: usize = 0;
    while (i < n) : (i += step) {
        const p = pixels[i * 4 ..][0..3];
        if (p[0] | p[1] | p[2] != 0) return true;
    }
    return false;
}

// ---------------------------------------------------------------- pods

/// EnumFormat: raw video, BGRx or BGRA, any size and rate.
fn enumFormat(buf: []align(8) u8) [*c]const c.struct_spa_pod {
    var b: c.struct_spa_pod_builder = .{ .data = buf.ptr, .size = @intCast(buf.len) };
    var obj: c.struct_spa_pod_frame = .{};
    var choice: c.struct_spa_pod_frame = .{};
    _ = c.spa_pod_builder_push_object(&b, &obj, c.SPA_TYPE_OBJECT_Format, c.SPA_PARAM_EnumFormat);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_mediaType, 0);
    _ = c.spa_pod_builder_id(&b, c.SPA_MEDIA_TYPE_video);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_mediaSubtype, 0);
    _ = c.spa_pod_builder_id(&b, c.SPA_MEDIA_SUBTYPE_raw);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_VIDEO_format, 0);
    _ = c.spa_pod_builder_push_choice(&b, &choice, c.SPA_CHOICE_Enum, 0);
    // The first value is the default.
    for ([_]u32{ c.SPA_VIDEO_FORMAT_BGRx, c.SPA_VIDEO_FORMAT_BGRx, c.SPA_VIDEO_FORMAT_BGRA }) |f| _ = c.spa_pod_builder_id(&b, f);
    _ = c.spa_pod_builder_pop(&b, &choice);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_VIDEO_size, 0);
    _ = c.spa_pod_builder_push_choice(&b, &choice, c.SPA_CHOICE_Range, 0);
    _ = c.spa_pod_builder_rectangle(&b, 1920, 1080);
    _ = c.spa_pod_builder_rectangle(&b, 1, 1);
    _ = c.spa_pod_builder_rectangle(&b, 16384, 16384);
    _ = c.spa_pod_builder_pop(&b, &choice);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_VIDEO_framerate, 0);
    _ = c.spa_pod_builder_push_choice(&b, &choice, c.SPA_CHOICE_Range, 0);
    _ = c.spa_pod_builder_fraction(&b, 0, 1);
    _ = c.spa_pod_builder_fraction(&b, 0, 1);
    _ = c.spa_pod_builder_fraction(&b, 1000, 1);
    _ = c.spa_pod_builder_pop(&b, &choice);
    return @ptrCast(@alignCast(c.spa_pod_builder_pop(&b, &obj)));
}

/// Buffers: shared memory only (memfd, else plain memory).
fn buffersParam(buf: []align(8) u8) [*c]const c.struct_spa_pod {
    var b: c.struct_spa_pod_builder = .{ .data = buf.ptr, .size = @intCast(buf.len) };
    var obj: c.struct_spa_pod_frame = .{};
    _ = c.spa_pod_builder_push_object(&b, &obj, c.SPA_TYPE_OBJECT_ParamBuffers, c.SPA_PARAM_Buffers);
    _ = c.spa_pod_builder_prop(&b, c.SPA_PARAM_BUFFERS_dataType, 0);
    _ = c.spa_pod_builder_int(&b, (1 << c.SPA_DATA_MemFd) | (1 << c.SPA_DATA_MemPtr));
    return @ptrCast(@alignCast(c.spa_pod_builder_pop(&b, &obj)));
}

/// The crop a frame carries, when it is a valid region.
fn cropOf(sb: [*c]c.struct_spa_buffer) ?Region {
    const meta = c.spa_buffer_find_meta(sb, c.SPA_META_VideoCrop);
    if (meta == null or meta.*.data == null or meta.*.size < @sizeOf(c.struct_spa_meta_region)) return null;
    const m: *const c.struct_spa_meta_region = @ptrCast(@alignCast(meta.*.data.?));
    if (m.region.size.width == 0 or m.region.size.height == 0) return null;
    return .{ .x = m.region.position.x, .y = m.region.position.y, .w = @intCast(m.region.size.width), .h = @intCast(m.region.size.height) };
}

/// Meta of `kind` and `size` bytes in each frame (the changed regions,
/// the crop).
fn metaParam(buf: []align(8) u8, kind: u32, size: usize) [*c]const c.struct_spa_pod {
    var b: c.struct_spa_pod_builder = .{ .data = buf.ptr, .size = @intCast(buf.len) };
    var obj: c.struct_spa_pod_frame = .{};
    _ = c.spa_pod_builder_push_object(&b, &obj, c.SPA_TYPE_OBJECT_ParamMeta, c.SPA_PARAM_Meta);
    _ = c.spa_pod_builder_prop(&b, c.SPA_PARAM_META_type, 0);
    _ = c.spa_pod_builder_id(&b, kind);
    _ = c.spa_pod_builder_prop(&b, c.SPA_PARAM_META_size, 0);
    _ = c.spa_pod_builder_int(&b, @intCast(size));
    return @ptrCast(@alignCast(c.spa_pod_builder_pop(&b, &obj)));
}

/// The size of a negotiated video format: the `size` property, a
/// rectangle, or the default of a choice of rectangles.
fn videoSize(pod: [*c]const c.struct_spa_pod) ?[2]u32 {
    const bytes: [*]const u8 = @ptrCast(pod);
    return sizeIn(bytes[0 .. @sizeOf(c.struct_spa_pod) + pod.*.size]);
}

fn readU32(b: []const u8, at: usize) ?u32 {
    if (at + 4 > b.len) return null;
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// An object pod's properties are key, flags, then a pod each, padded to
/// 8 bytes, after the object's 8-byte header and its type and id.
fn sizeIn(b: []const u8) ?[2]u32 {
    if ((readU32(b, 4) orelse return null) != c.SPA_TYPE_Object) return null;
    var at: usize = 16;
    while (at + 16 <= b.len) {
        const key = readU32(b, at).?;
        const vsize = readU32(b, at + 8).?;
        const vtype = readU32(b, at + 12).?;
        const body = at + 16;
        if (key == c.SPA_FORMAT_VIDEO_size) {
            if (vtype == c.SPA_TYPE_Rectangle and vsize >= 8) return .{ readU32(b, body) orelse return null, readU32(b, body + 4) orelse return null };
            // A choice: its kind and flags, then the child pod's header,
            // then its values, the first the default.
            if (vtype == c.SPA_TYPE_Choice and vsize >= 24) {
                if ((readU32(b, body + 12) orelse return null) != c.SPA_TYPE_Rectangle) return null;
                return .{ readU32(b, body + 16) orelse return null, readU32(b, body + 20) orelse return null };
            }
            return null;
        }
        at = body + std.mem.alignForward(usize, vsize, 8);
    }
    return null;
}

fn dictGet(d: [*c]const c.struct_spa_dict, key: []const u8) ?[]const u8 {
    const n = d.*.n_items;
    if (n == 0 or d.*.items == null) return null;
    for (d.*.items[0..n]) |item| {
        if (item.key == null or item.value == null) continue;
        if (std.mem.eql(u8, std.mem.span(item.key), key)) return std.mem.span(item.value);
    }
    return null;
}

const testing = std.testing;

test "the negotiated size is read from a fixed rectangle and from a choice" {
    var buf: [1024]u8 align(8) = undefined;
    const pod = enumFormat(&buf);
    // The EnumFormat pod offers a range whose default is 1920x1080.
    try testing.expectEqual([2]u32{ 1920, 1080 }, videoSize(pod).?);
    var fixed: [256]u8 align(8) = undefined;
    var b: c.struct_spa_pod_builder = .{ .data = &fixed, .size = fixed.len };
    var obj: c.struct_spa_pod_frame = .{};
    _ = c.spa_pod_builder_push_object(&b, &obj, c.SPA_TYPE_OBJECT_Format, c.SPA_PARAM_Format);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_mediaType, 0);
    _ = c.spa_pod_builder_id(&b, c.SPA_MEDIA_TYPE_video);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_VIDEO_size, 0);
    _ = c.spa_pod_builder_rectangle(&b, 800, 600);
    const p: [*c]const c.struct_spa_pod = @ptrCast(@alignCast(c.spa_pod_builder_pop(&b, &obj)));
    try testing.expectEqual([2]u32{ 800, 600 }, videoSize(p).?);
}

test "a pod without a size gives none, and a truncated one is not read past its end" {
    var buf: [256]u8 align(8) = undefined;
    const pod = buffersParam(&buf);
    try testing.expect(videoSize(pod) == null);
    try testing.expect(sizeIn(&.{ 8, 0, 0, 0 }) == null);
}

test "damage since a look: the regions pushed after it, or the whole frame past the ring" {
    var ring: [4]Region = undefined;
    for (&ring, 0..) |*r, i| r.* = .{ .x = @intCast(i), .y = 0, .w = 1, .h = 1 };
    var out: [8]Region = undefined;
    // Count 6: regions 4 and 5 are ring slots 0 and 1.
    const d = ringSince(&ring, 6, 4, &out);
    try testing.expect(!d.whole);
    try testing.expectEqual(@as(usize, 2), d.regions.len);
    try testing.expectEqual(@as(i32, 0), d.regions[0].x);
    try testing.expectEqual(@as(i32, 1), d.regions[1].x);
    try testing.expectEqual(@as(usize, 0), ringSince(&ring, 6, 6, &out).regions.len);
    try testing.expect(ringSince(&ring, 9, 2, &out).whole);
}

test "without libpipewire the reader's library is absent" {
    try testing.expect(Lib.load("libpipewire-absent.so.0") == null);
}
