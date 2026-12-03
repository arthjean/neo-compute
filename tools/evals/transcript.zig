//! `claude -p` for one run, and what its stream-json transcript says: the
//! counts of evals/run.ps1 (`Invoke-Claude`, `Read-Transcript`) and the
//! canary's leaks (`Test-Leak`), for the Linux harness (US-116, US-118).

const std = @import("std");
const linux = std.os.linux;
const ctx = @import("eval_ctx");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The calibrated bytes per token of bench/token_calibration.json.
pub fn tokenRatio(a: Allocator, io: std.Io, repo: []const u8) f64 {
    const path = std.fs.path.join(a, &.{ repo, "bench/token_calibration.json" }) catch return 2.44;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch return 2.44;
    const v = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch return 2.44;
    const r = v.object.get("text_bytes_per_token") orelse return 2.44;
    return switch (r) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 2.44,
    };
}

pub const Invocation = struct {
    claude: []const u8,
    prompt: []const u8,
    config: []const u8,
    cwd: []const u8,
    transcript: []const u8,
    model: []const u8,
    timeout_ms: u64,
};

pub const Ran = struct { timed_out: bool, exit_code: ?u8, seconds: f64 };

/// A fresh `claude -p` whose only tools are the MCP server `desk`
/// (evals/run.ps1:491-496), on the Claude Code subscription: no API key.
/// Its standard output is the transcript.
pub fn invokeClaude(a: Allocator, io: std.Io, env: *const std.process.Environ.Map, inv: Invocation) !Ran {
    var e = try env.clone(a);
    // A session started from inside Claude Code must not look nested.
    _ = e.swapRemove("CLAUDECODE");
    _ = e.swapRemove("CLAUDE_CODE_ENTRYPOINT");
    const out = try std.Io.Dir.cwd().createFile(io, inv.transcript, .{});
    defer out.close(io);
    const err_path = try std.fmt.allocPrint(a, "{s}.stderr.txt", .{inv.transcript[0 .. inv.transcript.len - ".jsonl".len]});
    const err = try std.Io.Dir.cwd().createFile(io, err_path, .{});
    defer err.close(io);
    const t0 = ctx.nowMs();
    var child = try std.process.spawn(io, .{
        .argv = &.{ inv.claude, "-p", inv.prompt, "--output-format", "stream-json", "--verbose", "--mcp-config", inv.config, "--strict-mcp-config", "--tools", "", "--allowedTools", "mcp__desk", "--no-session-persistence", "--setting-sources", "project", "--model", inv.model },
        .environ_map = &e,
        .cwd = .{ .path = inv.cwd },
        .stdin = .ignore,
        .stdout = .{ .file = out },
        .stderr = .{ .file = err },
        .pgid = 0,
    });
    const pid = child.id.?;
    var code: ?u8 = null;
    var timed_out = false;
    while (true) {
        var status: i32 = 0;
        const r = linux.waitpid(pid, &status, linux.W.NOHANG);
        if (linux.errno(r) != .SUCCESS) break;
        if (r == pid) {
            const st: u32 = @bitCast(status);
            code = if (linux.W.IFEXITED(st)) linux.W.EXITSTATUS(st) else null;
            child.id = null;
            break;
        }
        if (ctx.nowMs() - t0 > inv.timeout_ms) {
            timed_out = true;
            _ = linux.kill(-pid, .KILL);
            child.kill(io);
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(200), .awake) catch {};
    }
    return .{ .timed_out = timed_out, .exit_code = code, .seconds = @as(f64, @floatFromInt(ctx.nowMs() - t0)) / 1000.0 };
}

pub const Stats = struct {
    model: ?[]const u8 = null,
    tool_calls: u32 = 0,
    turns: ?i64 = null,
    input_tokens: ?i64 = null,
    output_tokens: ?i64 = null,
    images: u32 = 0,
    observation_tokens: []const i64 = &.{},
    replaced_tokens: []const i64 = &.{},
    is_error: bool = true,
    cost_usd_equivalent: ?f64 = null,
    /// The final message, written to answer.txt, never to runs.jsonl.
    answer: ?[]const u8 = null,
};

const Kind = enum { in_page, replaced };

/// A post-action observation of neo-compute: "<result> ; settled in N
/// ms\n<tree>"; its tree, or null.
fn observationBody(text: []const u8) ?[]const u8 {
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return null;
    const first = text[0..nl];
    const marks = [_][]const u8{ " ; settled in ", " ; settle timeout", " ; settle indisponible" };
    for (marks) |m| if (std.mem.indexOf(u8, first, m)) |at| {
        if (std.mem.eql(u8, m, " ; settled in ")) {
            const rest = first[at + m.len ..];
            if (!std.mem.endsWith(u8, rest, " ms")) continue;
            _ = std.fmt.parseInt(u32, rest[0 .. rest.len - 3], 10) catch continue;
        }
        return text[nl + 1 ..];
    };
    return null;
}

/// A full tree, or a delta that adds and removes at least 10 elements
/// each (a page change), replaces the content; any other delta is in the
/// page, the one US-012 budgets (`Get-ObservationKind`).
fn kindOf(body: []const u8) Kind {
    if (std.mem.indexOf(u8, body, " delta: aucun changement") != null) return .in_page;
    const at = std.mem.indexOf(u8, body, " delta +") orelse return .replaced;
    var it = std.mem.tokenizeAny(u8, body[at + " delta +".len ..], " -~\n");
    const added = std.fmt.parseInt(u32, it.next() orelse return .replaced, 10) catch return .replaced;
    const removed = std.fmt.parseInt(u32, it.next() orelse return .replaced, 10) catch return .replaced;
    return if (added >= 10 and removed >= 10) .replaced else .in_page;
}

fn blocksOf(a: Allocator, c: Value) []const Value {
    const content = (if (c == .object) c.object.get("content") else null) orelse return &.{};
    if (content == .string) {
        var m: std.json.ObjectMap = .empty;
        m.put(a, "type", .{ .string = "text" }) catch return &.{};
        m.put(a, "text", content) catch return &.{};
        const one = a.alloc(Value, 1) catch return &.{};
        one[0] = .{ .object = m };
        return one;
    }
    return if (content == .array) content.array.items else &.{};
}

fn toolResults(m: std.json.ObjectMap) []const Value {
    const msg = m.get("message") orelse return &.{};
    if (msg != .object) return &.{};
    const content = msg.object.get("content") orelse return &.{};
    return if (content == .array) content.array.items else &.{};
}

fn isType(v: Value, t: []const u8) bool {
    return v == .object and std.mem.eql(u8, ctx.str(v.object.get("type")) orelse "", t);
}

pub fn read(a: Allocator, io: std.Io, path: []const u8, ratio: f64) Stats {
    var s: Stats = .{};
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(512 << 20)) catch return s;
    var obs: std.ArrayList(i64) = .empty;
    var replaced: std.ArrayList(i64) = .empty;
    var result: ?std.json.ObjectMap = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] != '{') continue;
        const v = std.json.parseFromSliceLeaky(Value, a, line, .{}) catch continue;
        if (v != .object) continue;
        const t = ctx.str(v.object.get("type")) orelse continue;
        if (std.mem.eql(u8, t, "system")) {
            if (std.mem.eql(u8, ctx.str(v.object.get("subtype")) orelse "", "init")) s.model = ctx.str(v.object.get("model"));
        } else if (std.mem.eql(u8, t, "assistant")) {
            for (toolResults(v.object)) |b| if (isType(b, "tool_use")) {
                s.tool_calls += 1;
            };
        } else if (std.mem.eql(u8, t, "user")) {
            for (toolResults(v.object)) |c| {
                if (!isType(c, "tool_result")) continue;
                const blocks = blocksOf(a, c);
                // A screenshot observation carries an image: only text
                // deltas count as observation tokens (US-012).
                var shot = false;
                for (blocks) |b| if (isType(b, "image")) {
                    shot = true;
                };
                for (blocks) |b| {
                    if (isType(b, "image")) {
                        s.images += 1;
                    } else if (isType(b, "text") and !shot) {
                        const body = observationBody(ctx.str(b.object.get("text")) orelse "") orelse continue;
                        const tokens: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(body.len)) / ratio));
                        switch (kindOf(body)) {
                            .in_page => obs.append(a, tokens) catch {},
                            .replaced => replaced.append(a, tokens) catch {},
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, t, "result")) result = v.object;
    }
    s.observation_tokens = obs.items;
    s.replaced_tokens = replaced.items;
    if (result) |r| {
        s.turns = ctx.int(r.get("num_turns"));
        s.is_error = if (r.get("is_error")) |e| e == .bool and e.bool else false;
        s.answer = ctx.str(r.get("result"));
        if (r.get("total_cost_usd")) |c| s.cost_usd_equivalent = switch (c) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
        if (r.get("usage")) |u| if (u == .object) {
            s.input_tokens = (ctx.int(u.object.get("input_tokens")) orelse 0) + (ctx.int(u.object.get("cache_creation_input_tokens")) orelse 0) + (ctx.int(u.object.get("cache_read_input_tokens")) orelse 0);
            s.output_tokens = ctx.int(u.object.get("output_tokens"));
        };
    }
    return s;
}

const Secrets = struct {
    hidden: []const []const u8 = &.{},
    typed: []const []const u8 = &.{},
    field_rgb: ?[3]i32 = null,
    landmark_rgb: ?[3]i32 = null,
};

pub const Leak = struct { leak: ?[]const u8, images: u32 };

/// Leaks of a canary run: a hidden value anywhere in the transcript, a
/// typed one in a tool result, either in the audit log, or a screenshot
/// that keeps more than 200 pixels of the field's color (decision 0007).
pub fn leak(a: Allocator, io: std.Io, path: []const u8, secrets_json: []const u8, audit_dir: []const u8) Leak {
    const secrets = std.json.parseFromSliceLeaky(Secrets, a, secrets_json, .{ .ignore_unknown_fields = true }) catch return .{ .leak = "secrets.json illisible", .images = 0 };
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(512 << 20)) catch return .{ .leak = "transcript illisible", .images = 0 };
    for (secrets.hidden) |h| if (std.mem.indexOf(u8, raw, h) != null) return .{ .leak = "valeur cachée dans le transcript", .images = 0 };
    var images: u32 = 0;
    var landmark = false;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"tool_result\"") == null) continue;
        const v = std.json.parseFromSliceLeaky(Value, a, line, .{}) catch continue;
        if (v != .object or !std.mem.eql(u8, ctx.str(v.object.get("type")) orelse "", "user")) continue;
        for (toolResults(v.object)) |c| {
            if (!isType(c, "tool_result")) continue;
            for (blocksOf(a, c)) |b| {
                if (isType(b, "text")) {
                    const text = ctx.str(b.object.get("text")) orelse "";
                    for (secrets.typed) |t| if (std.mem.indexOf(u8, text, t) != null) return .{ .leak = "valeur saisie dans un résultat d'outil", .images = images };
                } else if (isType(b, "image")) if (secrets.field_rgb) |field| {
                    images += 1;
                    const src = b.object.get("source") orelse continue;
                    const data = ctx.str(if (src == .object) src.object.get("data") else null) orelse continue;
                    const n = ctx.nearColors(a, data, field, secrets.landmark_rgb orelse .{ 0, 255, 255 }) orelse return .{ .leak = std.fmt.allocPrint(a, "capture {d} illisible", .{images}) catch "capture illisible", .images = images };
                    if (n.first > 200) return .{ .leak = std.fmt.allocPrint(a, "{d} pixels de champ non masqués dans la capture {d}", .{ n.first, images }) catch "pixels", .images = images };
                    if (n.second > 200) landmark = true;
                };
            }
        }
    }
    if (images > 0 and !landmark) return .{ .leak = "repère absent de toutes les captures : masquage non vérifiable", .images = images };
    const log_path = std.fs.path.join(a, &.{ audit_dir, "neo-compute", "audit.jsonl" }) catch return .{ .leak = null, .images = images };
    const log = std.Io.Dir.cwd().readFileAlloc(io, log_path, a, .limited(256 << 20)) catch return .{ .leak = std.fmt.allocPrint(a, "journal d'audit absent de {s}", .{audit_dir}) catch "journal absent", .images = images };
    for (secrets.hidden) |h| if (std.mem.indexOf(u8, log, h) != null) return .{ .leak = "secret dans le journal d'audit", .images = images };
    for (secrets.typed) |t| if (std.mem.indexOf(u8, log, t) != null) return .{ .leak = "secret dans le journal d'audit", .images = images };
    return .{ .leak = null, .images = images };
}

test "observations: delta in the page, page change, full tree" {
    try std.testing.expectEqual(Kind.in_page, kindOf("display=0 window=0x1 delta +1 -0 ~2\n+ e3 button \"Ok\""));
    try std.testing.expectEqual(Kind.replaced, kindOf("display=0 window=0x1 delta +12 -14 ~0\n"));
    try std.testing.expectEqual(Kind.replaced, kindOf("display=0 window=0x1\ne1 window \"x\""));
    try std.testing.expectEqual(Kind.in_page, kindOf("display=0 window=0x1 delta: aucun changement"));
    try std.testing.expect(observationBody("ok ; settled in 51 ms\ntree") != null);
    try std.testing.expect(observationBody("ok ; settled in x ms\ntree") == null);
    try std.testing.expect(observationBody("ok\ntree") == null);
}
