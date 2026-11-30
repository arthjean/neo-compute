//! The physical pointer under KDE by subtraction (decision 0014 P2, D4,
//! A41): KWin gives no script the device an event came from, only the
//! cursor (`workspace.cursorPosChanged`). The server knows where it put the
//! cursor; a cursor more than 8 px (Windows' `move_threshold_px`) from every
//! position it injected lately, and from the last one, was moved by
//! someone else: the user's hand, or another program.
//!
//! Recent positions count, not the last one alone: KWin reports a motion
//! after the server recorded the next, so the report of a position the
//! server injected a moment ago is the server's.

const std = @import("std");

/// Logical pixels between the cursor and the server's positions that make
/// a motion someone else's.
pub const threshold_px = 8;
/// How long an injected position stays the server's, whatever it injected
/// since.
pub const window_ns = 250 * std.time.ns_per_ms;

pub const Subtract = struct {
    history: [32]Moved = undefined,
    len: usize = 0,
    next: usize = 0,
    /// The last position injected, kept past `window_ns`.
    last: ?[2]f32 = null,

    pub const Moved = struct { ns: u64, at: [2]f32 };

    /// The server sends a motion to `at`: recorded before it goes out.
    pub fn injected(s: *Subtract, at: [2]f32, ns: u64) void {
        s.history[s.next] = .{ .ns = ns, .at = at };
        s.next = (s.next + 1) % s.history.len;
        if (s.len < s.history.len) s.len += 1;
        s.last = at;
    }

    /// Forgets every position: a new action starts from where the cursor
    /// is, which the caller injects first or takes as its reference.
    pub fn reset(s: *Subtract) void {
        s.len = 0;
        s.next = 0;
        s.last = null;
    }

    /// The distance from `at` to the nearest position the server may have
    /// put the cursor at by `ns`; null when it injected nothing.
    pub fn distance(s: *const Subtract, at: [2]f32, ns: u64) ?f32 {
        return nearest(s.history[0..s.len], s.last, at, ns);
    }

    /// Whether a cursor at `at`, reported at `ns`, was moved by someone
    /// else than the server. A cursor the server never moved is someone
    /// else's at any motion.
    pub fn physical(s: *const Subtract, at: [2]f32, ns: u64) bool {
        const d = s.distance(at, ns) orelse return true;
        return d > threshold_px;
    }
};

/// The distance from `at` to the last injected position `last` and to
/// each of `moves` (records with `ns` and `at`) sent within `window_ns`
/// before `ns`; null when there is none.
pub fn nearest(moves: anytype, last: ?[2]f32, at: [2]f32, ns: u64) ?f32 {
    var best: ?f32 = if (last) |l| dist(at, l) else null;
    for (moves) |m| {
        if (ns > m.ns and ns - m.ns > window_ns) continue;
        const d = dist(at, m.at);
        if (best == null or d < best.?) best = d;
    }
    return best;
}

fn dist(a: [2]f32, b: [2]f32) f32 {
    return @sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]));
}

test "the server's own positions are not physical, a cursor 9 px away is" {
    var s: Subtract = .{};
    const ms = std.time.ns_per_ms;
    try std.testing.expect(s.physical(.{ 10, 10 }, 0));
    s.injected(.{ 100, 100 }, 1000 * ms);
    s.injected(.{ 300, 300 }, 1010 * ms);
    // The report of the first motion comes after the second went out.
    try std.testing.expect(!s.physical(.{ 100, 100 }, 1012 * ms));
    try std.testing.expect(!s.physical(.{ 300, 300 }, 1013 * ms));
    // KWin's integer cursor: a rounding is not a motion.
    try std.testing.expect(!s.physical(.{ 301, 299 }, 1013 * ms));
    // 9 px from the last position, and far from the older one.
    try std.testing.expect(s.physical(.{ 309, 300 }, 1020 * ms));
    // An old position no longer covers a cursor near it.
    try std.testing.expect(s.physical(.{ 100, 100 }, 2000 * ms));
    // The last one always does.
    try std.testing.expect(!s.physical(.{ 300, 307 }, 5000 * ms));
    s.reset();
    try std.testing.expect(s.physical(.{ 300, 300 }, 5000 * ms));
}
