//! The GVariant serialization format (GLib's, not D-Bus's), for the little
//! of it dconf needs (US-082): a changeset `a{smv}` written to
//! `ca.desrt.dconf.Writer.Change`, and the values dconf databases and
//! compiled GSettings schemas hold for a key, read back as `as` or `b`.
//!
//! GVariant aligns each value to its type's alignment within its container
//! and frames variable-size children with offsets at the container's end,
//! each as wide as the container needs: 1 byte up to 255, 2 up to 65535,
//! then 4 and 8. Little endian, as dconf writes it on the hosts neo-compute
//! ships for (x86_64, aarch64).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The value of one dconf key: a string array or a boolean.
pub const Value = union(enum) {
    strings: []const []const u8,
    boolean: bool,

    fn signature(v: Value) []const u8 {
        return switch (v) {
            .strings => "as",
            .boolean => "b",
        };
    }
};

/// One key of a changeset: its new value, or null to reset it.
pub const Change = struct { key: []const u8, value: ?Value };

/// The smallest offset size of a container of `body` bytes framed by `n`
/// offsets.
fn offsetSize(body: usize, n: usize) usize {
    if (body + n == 0) return 0;
    for ([_]usize{ 1, 2, 4 }) |size| {
        const limit = (@as(usize, 1) << @intCast(size * 8)) - 1;
        if (body + n * size <= limit) return size;
    }
    return 8;
}

fn appendOffset(out: *std.ArrayList(u8), a: Allocator, offset: usize, size: usize) Allocator.Error!void {
    var v = offset;
    for (0..size) |_| {
        try out.append(a, @truncate(v));
        v >>= 8;
    }
}

fn pad(out: *std.ArrayList(u8), a: Allocator, start: usize, alignment: usize) Allocator.Error!void {
    while ((out.items.len - start) % alignment != 0) try out.append(a, 0);
}

/// `as`.
fn writeStrings(out: *std.ArrayList(u8), a: Allocator, items: []const []const u8) Allocator.Error!void {
    const start = out.items.len;
    var ends: std.ArrayList(usize) = .empty;
    for (items) |s| {
        try out.appendSlice(a, s);
        try out.append(a, 0);
        try ends.append(a, out.items.len - start);
    }
    const size = offsetSize(out.items.len - start, items.len);
    for (ends.items) |e| try appendOffset(out, a, e, size);
}

/// `v`: the value, a zero byte, its signature.
fn writeVariant(out: *std.ArrayList(u8), a: Allocator, v: Value) Allocator.Error!void {
    switch (v) {
        .strings => |items| try writeStrings(out, a, items),
        .boolean => |b| try out.append(a, @intFromBool(b)),
    }
    try out.append(a, 0);
    try out.appendSlice(a, v.signature());
}

/// The bytes of the changeset `a{smv}` that dconf's clients send to
/// `ca.desrt.dconf.Writer.Change` (`dconf_changeset_serialise`).
pub fn changeset(a: Allocator, changes: []const Change) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var ends: std.ArrayList(usize) = .empty;
    for (changes) |c| {
        // Dict entries align to 8, the alignment of `v` inside `mv`.
        try pad(&out, a, 0, 8);
        const entry = out.items.len;
        try out.appendSlice(a, c.key);
        try out.append(a, 0);
        const key_end = out.items.len - entry;
        try pad(&out, a, entry, 8);
        if (c.value) |v| {
            try writeVariant(&out, a, v);
            // `m` of a variable-size type: a zero byte marks Just.
            try out.append(a, 0);
        }
        // The key is the one variable-size child framed: the last one never is.
        try appendOffset(&out, a, key_end, offsetSize(out.items.len - entry, 1));
        try ends.append(a, out.items.len);
    }
    const size = offsetSize(out.items.len, changes.len);
    for (ends.items) |e| try appendOffset(&out, a, e, size);
    return out.items;
}

pub const Error = error{ Malformed, OutOfMemory };

fn readOffset(bytes: []const u8, at: usize, size: usize) usize {
    var v: usize = 0;
    for (0..size) |i| v |= @as(usize, bytes[at + i]) << @intCast(i * 8);
    return v;
}

/// A `v`: the signature and the bytes of the value it holds.
pub const Boxed = struct { signature: []const u8, body: []const u8 };

pub fn unbox(bytes: []const u8) Error!Boxed {
    const zero = std.mem.lastIndexOfScalar(u8, bytes, 0) orelse return error.Malformed;
    return .{ .signature = bytes[zero + 1 ..], .body = bytes[0..zero] };
}

/// The offset size a reader infers from a container's whole size.
fn sizeFor(total: usize) usize {
    if (total == 0) return 0;
    if (total <= 0xff) return 1;
    if (total <= 0xffff) return 2;
    if (total <= 0xffff_ffff) return 4;
    return 8;
}

/// `as`.
pub fn strings(a: Allocator, body: []const u8) Error![]const []const u8 {
    if (body.len == 0) return &.{};
    const osize = sizeFor(body.len);
    if (osize > body.len) return error.Malformed;
    // The last offset ends the last string: the table starts there.
    const start = readOffset(body, body.len - osize, osize);
    if (start > body.len - osize or (body.len - start) % osize != 0) return error.Malformed;
    const n = (body.len - start) / osize;
    const out = try a.alloc([]const u8, n);
    var begin: usize = 0;
    for (out, 0..) |*s, i| {
        const end = readOffset(body, start + i * osize, osize);
        if (end < begin + 1 or end > start or body[end - 1] != 0) return error.Malformed;
        s.* = body[begin .. end - 1];
        begin = end;
    }
    return out;
}

/// `b`.
pub fn boolean(body: []const u8) Error!bool {
    if (body.len != 1 or body[0] > 1) return error.Malformed;
    return body[0] == 1;
}

/// A dconf or schema value read as `Value`: dconf stores `as` or `b`
/// directly in its variant, a compiled schema a tuple whose first child is
/// the default (`(as)`, `(b)`, possibly with more children).
pub fn value(a: Allocator, boxed: Boxed) Error!Value {
    var sig = boxed.signature;
    var body = boxed.body;
    if (sig.len > 2 and sig[0] == '(' and sig[sig.len - 1] == ')') {
        const inner = sig[1 .. sig.len - 1];
        if (std.mem.eql(u8, inner, "as") or std.mem.eql(u8, inner, "b")) {
            sig = inner;
        } else if (std.mem.startsWith(u8, inner, "as")) {
            // A variable-size first child of several: its end is the last
            // framing offset of the tuple.
            const size = sizeFor(body.len);
            if (size == 0 or size > body.len) return error.Malformed;
            const end = readOffset(body, body.len - size, size);
            if (end > body.len - size) return error.Malformed;
            body = body[0..end];
            sig = "as";
        } else if (std.mem.startsWith(u8, inner, "b")) {
            if (body.len < 1) return error.Malformed;
            body = body[0..1];
            sig = "b";
        } else return error.Malformed;
    }
    if (std.mem.eql(u8, sig, "as")) return .{ .strings = try strings(a, body) };
    if (std.mem.eql(u8, sig, "b")) return .{ .boolean = try boolean(body) };
    return error.Malformed;
}

const testing = std.testing;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

// The reference bytes are GLib's (`GLib.Variant(...).get_data_as_bytes()`
// through PyGObject, GLib 2.90).
test "a changeset is the bytes GLib serializes for a{smv}" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = "/org/gnome/shell/enabled-extensions";
    const two = try changeset(a, &.{.{ .key = key, .value = .{ .strings = &.{ "a@b", "neo-compute@local" } } }});
    try testing.expectEqualSlices(u8, &hex("2f6f72672f676e6f6d652f7368656c6c2f656e61626c65642d657874656e73696f6e730000000000614062006e656f2d636f6d70757465406c6f63616c000416006173002445"), two);
    const reset = try changeset(a, &.{.{ .key = key, .value = null }});
    try testing.expectEqualSlices(u8, &hex("2f6f72672f676e6f6d652f7368656c6c2f656e61626c65642d657874656e73696f6e7300000000002429"), reset);
    const empty = try changeset(a, &.{.{ .key = key, .value = .{ .strings = &.{} } }});
    try testing.expectEqualSlices(u8, &hex("2f6f72672f676e6f6d652f7368656c6c2f656e61626c65642d657874656e73696f6e73000000000000617300242d"), empty);
}

test "values read from dconf and from compiled schemas" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A dconf value: `v` of `as`.
    const v = try value(a, try unbox(&hex("7800797a000205006173")));
    try testing.expectEqual(@as(usize, 2), v.strings.len);
    try testing.expectEqualStrings("yz", v.strings[1]);
    try testing.expect((try value(a, try unbox(&hex("010062")))).boolean);
    // gschemas.compiled: `(as)` and `(b)` defaults of org.gnome.shell.
    const d = try value(a, try unbox(&hex("6261636b67726f756e642d6c6f676f406665646f7261686f737465642e6f726700210028617329")));
    try testing.expectEqualStrings("background-logo@fedorahosted.org", d.strings[0]);
    try testing.expect(!(try value(a, try unbox(&hex("0000286229")))).boolean);
    // Garbage is refused, never read past its end.
    try testing.expectError(error.Malformed, value(a, try unbox(&hex("41ff006173"))));
    try testing.expectError(error.Malformed, value(a, try unbox(&hex("02006273"))));
}

test "a long string array takes two-byte offsets both ways" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items: [40][]const u8 = undefined;
    for (&items, 0..) |*s, i| s.* = try std.fmt.allocPrint(a, "extension-number-{d}@example.org", .{i});
    var out: std.ArrayList(u8) = .empty;
    try writeStrings(&out, a, &items);
    const back = try strings(a, out.items);
    try testing.expectEqual(items.len, back.len);
    for (items, back) |x, y| try testing.expectEqualStrings(x, y);
}
