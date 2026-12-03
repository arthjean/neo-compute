//! The Linux eval harness (US-116, decision 0014 P11): the tasks of
//! evals/linux/tasks.json, each with its scripted setup, final-state check
//! and cleanup (evals/linux/tasks.zig), played in a gnome test session of
//! tools/linux-session that never touches the user's desktop.
//!
//!   zig build evals -- --dry-run [--suite existing|parity|background] [--solve]
//!   zig build evals -- --suite existing [--modes a11y,vision] [--reps 3]
//!   zig build evals -- --report <stamp>
//!
//! `--dry-run` runs setup, check and cleanup of each task, without
//! `claude -p`; `--solve` also plays each task's scripted solution through
//! `neo-compute` on stdio, which the check must then accept. Without
//! `--dry-run` each run gives the task to a fresh `claude -p` session whose
//! only tools are the MCP server `desk`, `linux-session exec <id> --
//! neo-compute`, as evals/run.ps1 does on Windows: that path is Arthur's,
//! on his Claude Code subscription (AGENTS.md, Boundaries), and refuses
//! uncommitted changes under evals/linux.
//!
//! A background task runs under the full-screen decoy of US-100, the user
//! at the decoy pressing F15 every 250 ms, while the witness samples every
//! 50 ms the focused window, the pointer, the clipboard owner and the
//! injected input: any change fails the task, whatever its final state.
//! With `--dry-run --solve` the run also proves once that a pointer moved
//! by 6 px and a lost focus are each refused.
//!
//! Records go to evals/results/<stamp>-linux/runs.jsonl (not committed:
//! transcripts hold screenshots); the report to evals/reports/<date>-linux.md
//! after a real run, to the results folder after a dry run. A dry run that
//! records a harness failure exits with code 1, after the other tasks.

const std = @import("std");
const linux = std.os.linux;
const ctx = @import("eval_ctx");
const tasks = @import("eval_tasks");
const report = @import("report.zig");
const transcript = @import("transcript.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Ctx = ctx.Ctx;

const usage =
    \\usage: zig build evals -- [--dry-run [--solve]] [--suite existing|parity|background|all]...
    \\                          [--modes a11y,vision,background] [--tasks id,id] [--reps N]
    \\                          [--timeout-min M] [--model ID] [--claude PATH] [--resume STAMP]
    \\       zig build evals -- --report STAMP
    \\
;

pub const Options = struct {
    repo: []const u8,
    session_tool: []const u8,
    server: []const u8,
    dry_run: bool = false,
    solve: bool = false,
    suites: []const []const u8 = &.{"all"},
    modes: []const []const u8 = &.{ "a11y", "background" },
    only: []const []const u8 = &.{},
    reps: ?u32 = null,
    timeout_min: f64 = 10,
    model: []const u8 = "claude-opus-5-5",
    claude: ?[]const u8 = null,
    resume_stamp: ?[]const u8 = null,
    report_only: ?[]const u8 = null,
};

/// One task of evals/linux/tasks.json.
pub const Entry = struct {
    id: []const u8,
    app: []const u8 = "",
    suite: []const u8 = "existing",
    pilot: bool = false,
    canary: bool = false,
    prompt: []const u8 = "",
    /// Why the task has no Linux equivalent (table of EP-031).
    retired: ?[]const u8 = null,
};

pub const Manifest = struct {
    instructions: []const u8,
    parity_instructions: []const u8,
    background_instructions: []const u8,
    tasks: []const Entry,
};

fn split(a: Allocator, v: []const u8) ![]const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, v, ", ");
    while (it.next()) |x| try l.append(a, x);
    return l.items;
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var o: Options = .{ .repo = "", .session_tool = "", .server = "" };
    var suites: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const f = args[i];
        const v: ?[]const u8 = if (i + 1 < args.len) args[i + 1] else null;
        const takes = [_][]const u8{ "--repo", "--session-tool", "--server", "--suite", "--modes", "--tasks", "--reps", "--timeout-min", "--model", "--claude", "--resume", "--report" };
        const valued = for (takes) |t| {
            if (std.mem.eql(u8, f, t)) break true;
        } else false;
        if (valued and v == null) {
            std.debug.print("evals : {s} attend une valeur\n{s}", .{ f, usage });
            return 2;
        }
        if (std.mem.eql(u8, f, "--dry-run")) {
            o.dry_run = true;
            continue;
        }
        if (std.mem.eql(u8, f, "--solve")) {
            o.solve = true;
            continue;
        }
        if (!valued) {
            std.debug.print("evals : argument inconnu {s}\n{s}", .{ f, usage });
            return 2;
        }
        i += 1;
        const x = v.?;
        if (std.mem.eql(u8, f, "--repo")) o.repo = x else if (std.mem.eql(u8, f, "--session-tool")) o.session_tool = x else if (std.mem.eql(u8, f, "--server")) o.server = x else if (std.mem.eql(u8, f, "--suite")) {
            for (try split(a, x)) |s| try suites.append(a, s);
        } else if (std.mem.eql(u8, f, "--modes")) o.modes = try split(a, x) else if (std.mem.eql(u8, f, "--tasks")) o.only = try split(a, x) else if (std.mem.eql(u8, f, "--reps")) {
            o.reps = std.fmt.parseInt(u32, x, 10) catch {
                std.debug.print("evals : --reps attend un nombre\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, f, "--timeout-min")) {
            o.timeout_min = std.fmt.parseFloat(f64, x) catch 10;
        } else if (std.mem.eql(u8, f, "--model")) o.model = x else if (std.mem.eql(u8, f, "--claude")) o.claude = x else if (std.mem.eql(u8, f, "--resume")) o.resume_stamp = x else if (std.mem.eql(u8, f, "--report")) o.report_only = x;
    }
    if (suites.items.len > 0) o.suites = suites.items;
    for (o.suites) |s| if (!isOneOf(s, &.{ "all", "existing", "parity", "background" })) {
        std.debug.print("evals : suite inconnue {s} (existing, parity, background ou all)\n", .{s});
        return 2;
    };
    for (o.modes) |m| if (!isOneOf(m, &.{ "a11y", "vision", "background" })) {
        std.debug.print("evals : mode inconnu {s} (a11y, vision ou background)\n", .{m});
        return 2;
    };
    if (o.solve and !o.dry_run) {
        std.debug.print("evals : --solve demande --dry-run\n", .{});
        return 2;
    }
    if (o.repo.len == 0) o.repo = try std.process.currentPathAlloc(io, a);
    const manifest = loadManifest(a, io, o.repo) catch |e| {
        std.debug.print("evals : evals/linux/tasks.json illisible : {t}\n", .{e});
        return 2;
    };
    if (o.report_only) |stamp| return report.writeFor(a, io, o.repo, manifest, stamp, true);
    if (o.session_tool.len == 0 or o.server.len == 0) {
        std.debug.print("evals : --session-tool et --server manquent : lance zig build evals\n", .{});
        return 2;
    }
    // linux-session runs them in the session, from the repository.
    o.session_tool = try std.fs.path.resolve(a, &.{ o.repo, o.session_tool });
    o.server = try std.fs.path.resolve(a, &.{ o.repo, o.server });
    if (checkCoverage(manifest)) |why| {
        std.debug.print("evals : {s}\n", .{why});
        return 2;
    }
    if (try toolNames(a, io, o.repo, manifest)) |bad| {
        std.debug.print("evals : consignes qui nomment un outil : {s}\n", .{bad});
        return 2;
    }
    return run(a, init.gpa, io, init.environ_map, o, manifest);
}

fn isOneOf(s: []const u8, set: []const []const u8) bool {
    for (set) |x| if (std.mem.eql(u8, s, x)) return true;
    return false;
}

pub fn loadManifest(a: Allocator, io: std.Io, repo: []const u8) !Manifest {
    const path = try std.fs.path.join(a, &.{ repo, "evals/linux/tasks.json" });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    return std.json.parseFromSliceLeaky(Manifest, a, text, .{ .ignore_unknown_fields = true });
}

/// Every task of the manifest has its script and every script its task.
fn checkCoverage(m: Manifest) ?[]const u8 {
    for (m.tasks) |t| {
        if (t.retired != null) continue;
        if (tasks.find(t.id) == null) return "une tâche de tasks.json n'a pas de script dans evals/linux/tasks.zig";
    }
    for (tasks.all) |t| {
        const listed = for (m.tasks) |e| {
            if (std.mem.eql(u8, e.id, t.id) and e.retired == null) break true;
        } else false;
        if (!listed) return "un script de evals/linux/tasks.zig n'a pas de tâche dans tasks.json";
    }
    return null;
}

/// US-037 on Linux (US-116): a parity or background prompt that named a
/// tool would favor the mode that has it. The names of the toolset
/// fixture and of tools.zig, Windows-MCP's, and agent-desktop's
/// `desktop_*`, as whole words without case (`Assert-NoToolName`).
fn toolNames(a: Allocator, io: std.Io, repo: []const u8, m: Manifest) !?[]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ repo, "tests/fixtures/toolset_20260801.json" }), a, .limited(1 << 20));
    const fv = try std.json.parseFromSliceLeaky(Value, a, fixture, .{});
    for (fv.object.get("tools").?.array.items) |t| try names.append(a, t.object.get("name").?.string);
    const tools_zig = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ repo, "src/core/tools.zig" }), a, .limited(1 << 20));
    var it = std.mem.splitSequence(u8, tools_zig, "pub const name = \"");
    _ = it.next();
    while (it.next()) |rest| try names.append(a, rest[0 .. std.mem.indexOfScalar(u8, rest, '"') orelse continue]);
    for ([_][]const u8{ "App", "Click", "Clipboard", "ControlStatus", "DisplayInventory", "FileSystem", "Move", "MultiEdit", "MultiSelect", "Notification", "PowerShell", "Process", "Registry", "Scrape", "Screenshot", "Scroll", "Shortcut", "Snapshot", "Type", "Wait", "WaitFor" }) |n| try names.append(a, n);

    var bad: std.ArrayList(u8) = .empty;
    var checked: usize = 2;
    const Text = struct { id: []const u8, text: []const u8 };
    var texts: std.ArrayList(Text) = .empty;
    try texts.append(a, .{ .id = "parity_instructions", .text = m.parity_instructions });
    try texts.append(a, .{ .id = "background_instructions", .text = m.background_instructions });
    for (m.tasks) |t| if (t.retired == null and (std.mem.eql(u8, t.suite, "parity") or std.mem.eql(u8, t.suite, "background"))) {
        try texts.append(a, .{ .id = t.id, .text = t.prompt });
        checked += 1;
    };
    for (texts.items) |t| {
        for (names.items) |n| if (wholeWord(t.text, n)) {
            if (bad.items.len > 0) try bad.appendSlice(a, ", ");
            try bad.print(a, "{s} ({s})", .{ t.id, n });
        };
        if (std.ascii.findIgnoreCase(t.text, "desktop_")) |at| {
            if (bad.items.len > 0) try bad.appendSlice(a, ", ");
            try bad.print(a, "{s} ({s})", .{ t.id, t.text[at..@min(t.text.len, at + 20)] });
        }
    }
    if (bad.items.len > 0) return bad.items;
    std.debug.print("eval: {d} parity and background texts checked against {d} tool names and agent-desktop's desktop_* names\n", .{ checked, names.items.len });
    return null;
}

fn wordByte(c: u8) bool {
    // A byte of a multi-byte UTF-8 letter counts as a letter (\p{L}).
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn wholeWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (from + word.len <= text.len) {
        const at = (std.ascii.findIgnoreCasePos(text, from, word)) orelse return false;
        const before_ok = at == 0 or !wordByte(text[at - 1]);
        const end = at + word.len;
        const after_ok = end >= text.len or !wordByte(text[end]);
        if (before_ok and after_ok) return true;
        from = at + 1;
    }
    return false;
}

test "wholeWord matches tool names as words, without case" {
    try std.testing.expect(wholeWord("Fais un screenshot de la fenêtre", "screenshot"));
    try std.testing.expect(!wholeWord("Les types de fichiers", "type"));
    try std.testing.expect(wholeWord("appelle Type puis Enter", "type"));
    try std.testing.expect(!wholeWord("ui_treeview", "ui_tree"));
    try std.testing.expect(!wholeWord("prototypé", "type"));
}

// ---------------------------------------------------------------- runs

fn suiteModes(suite: []const u8) []const []const u8 {
    return if (std.mem.eql(u8, suite, "background")) &.{"background"} else &.{ "a11y", "vision" };
}

fn selected(o: Options, e: Entry) bool {
    if (e.retired != null) return false;
    if (o.only.len > 0 and !isOneOf(e.id, o.only)) return false;
    if (!isOneOf("all", o.suites) and !isOneOf(e.suite, o.suites)) return false;
    for (suiteModes(e.suite)) |m| if (isOneOf(m, o.modes)) return true;
    return false;
}

const Witness = struct {
    samples: i64 = 0,
    foreground: i64 = 0,
    cursor: i64 = 0,
    clipboard: i64 = 0,
    injected: i64 = 0,
    other_keys: i64 = 0,
    decoy_keys: i64 = 0,
    /// The times the decoy's window stopped being active, as its client saw.
    decoy_inactive: i64 = 0,
    first: []const u8 = "",

    fn violated(w: Witness) bool {
        return w.foreground + w.cursor + w.clipboard + w.injected + w.other_keys + w.decoy_inactive > 0;
    }

    fn describe(w: Witness, a: Allocator) []const u8 {
        return std.fmt.allocPrint(a, "premier plan {d}, curseur {d}, presse-papiers {d} sur {d} échantillons, {d} entrée(s) injectée(s), {d} autre(s) touche(s) au leurre, leurre inactif {d} fois ; {s}", .{ w.foreground, w.cursor, w.clipboard, w.samples, w.injected, w.other_keys, w.decoy_inactive, w.first }) catch "?";
    }
};

fn witnessEnd(c: *Ctx) ?Witness {
    const r = c.agent.call(c.a, .{ .op = "witness_end" }, 10_000) orelse return null;
    return .{
        .samples = ctx.int(r.get("samples")) orelse 0,
        .foreground = ctx.int(r.get("focus")) orelse 0,
        .cursor = ctx.int(r.get("cursor")) orelse 0,
        .clipboard = ctx.int(r.get("clipboard")) orelse 0,
        .injected = ctx.int(r.get("injected")) orelse 0,
        .other_keys = ctx.int(r.get("other_keys")) orelse 0,
        .decoy_keys = ctx.int(r.get("decoy_keys")) orelse 0,
        .decoy_inactive = ctx.int(r.get("decoy_inactive")) orelse 0,
        .first = ctx.str(r.get("first")) orelse "",
    };
}

const Final = struct { ok: bool, final: bool, detail: []const u8 };

/// The task's check, failed by any change the witness saw (`Test-Final`).
fn final(c: *Ctx, t: ctx.Task, seen: ?Witness) Final {
    const r = t.verify(c);
    const w = seen orelse return .{ .ok = r.ok, .final = r.ok, .detail = r.detail };
    if (w.violated()) return .{ .ok = false, .final = r.ok, .detail = c.print("{s} ; non-interférence violée : {s}", .{ r.detail, w.describe(c.a) }) };
    return .{ .ok = r.ok, .final = r.ok, .detail = c.print("{s} ; témoin : aucun changement sur {d} échantillons", .{ r.detail, w.samples }) };
}

fn timestamp(io: std.Io, buf: []u8, with_time: bool) []const u8 {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(now) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    if (!with_time) return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1 }) catch "";
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "";
}

fn git(a: Allocator, io: std.Io, repo: []const u8, argv: []const []const u8) ?[]const u8 {
    var full: std.ArrayList([]const u8) = .empty;
    full.appendSlice(a, &.{ "git", "-C", repo }) catch return null;
    full.appendSlice(a, argv) catch return null;
    const r = std.process.run(a, io, .{ .argv = full.items }) catch return null;
    if (r.term != .exited or r.term.exited != 0) return null;
    return std.mem.trim(u8, r.stdout, " \n");
}

fn run(a: Allocator, gpa: Allocator, io: std.Io, env: *const std.process.Environ.Map, o: Options, m: Manifest) !u8 {
    var picked: std.ArrayList(Entry) = .empty;
    for (m.tasks) |e| if (selected(o, e)) try picked.append(a, e);
    if (picked.items.len == 0) {
        std.debug.print("evals : aucune tâche choisie\n", .{});
        return 2;
    }
    // US-037: the tasks are committed before any real run, and each record
    // names the commit it measures.
    var tasks_commit: ?[]const u8 = null;
    if (!o.dry_run) {
        const dirty = git(a, io, o.repo, &.{ "status", "--porcelain", "--", "evals/linux" }) orelse {
            std.debug.print("evals : git indisponible : impossible de vérifier que les tâches sont commitées\n", .{});
            return 2;
        };
        if (dirty.len > 0) {
            std.debug.print("evals : tâches d'évals non commitées : commite evals/linux avant toute exécution réelle\n{s}\n", .{dirty});
            return 2;
        }
        tasks_commit = git(a, io, o.repo, &.{ "log", "-1", "--format=%H", "--", "evals/linux" });
    }
    var stamp_buf: [32]u8 = undefined;
    const stamp = timestamp(io, &stamp_buf, true);
    const campaign = if (o.resume_stamp) |r| r else try std.fmt.allocPrint(a, "{s}-linux", .{stamp});
    const out = try std.fs.path.join(a, &.{ o.repo, "evals/results", campaign });
    const runs_path = try std.fs.path.join(a, &.{ out, "runs.jsonl" });
    var done: std.StringHashMapUnmanaged(void) = .empty;
    if (o.resume_stamp != null) {
        const text = std.Io.Dir.cwd().readFileAlloc(io, runs_path, a, .limited(64 << 20)) catch {
            std.debug.print("evals : aucune campagne à reprendre dans {s}\n", .{out});
            return 2;
        };
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const v = std.json.parseFromSliceLeaky(Value, a, line, .{}) catch continue;
            const cause = ctx.str(v.object.get("cause"));
            if (cause != null and (std.mem.eql(u8, cause.?, "harness") or std.mem.eql(u8, cause.?, "skipped"))) continue;
            try done.put(a, try std.fmt.allocPrint(a, "{s}-{s}-r{d}", .{ ctx.str(v.object.get("task")).?, ctx.str(v.object.get("mode")).?, ctx.int(v.object.get("rep")).? }), {});
        }
    }
    try std.Io.Dir.cwd().createDirPath(io, out);
    const log_dir = try std.fs.path.join(a, &.{ o.repo, ".zig-cache/linux-session" });
    // evals/linux/policy.json, plus the versioned name python3 runs under
    // (python3.15), which the fixtures' processes carry.
    const policy = try std.fs.path.join(a, &.{ out, "policy.json" });
    var full: std.ArrayList([]const u8) = .empty;
    {
        const text = std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ o.repo, "evals/linux/policy.json" }), a, .limited(1 << 20)) catch |e| {
            std.debug.print("evals : evals/linux/policy.json illisible : {t}\n", .{e});
            return 2;
        };
        const v = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch {
            std.debug.print("evals : evals/linux/policy.json n'est pas du JSON\n", .{});
            return 2;
        };
        const apps = v.object.getPtr("apps") orelse return 2;
        var it = apps.object.iterator();
        while (it.next()) |kv| try full.append(a, kv.key_ptr.*);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.Io.Dir.readLinkAbsolute(io, "/usr/bin/python3", &buf)) |n| {
            const py = try a.dupe(u8, std.fs.path.basename(buf[0..n]));
            try apps.object.put(a, py, .{ .string = "full" });
            try full.append(a, py);
        } else |_| {}
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = policy, .data = try std.json.Stringify.valueAlloc(a, v, .{ .whitespace = .indent_2 }) });
    }

    // The session, in French as the Windows campaign's desktop.
    std.debug.print("eval: starting a gnome test session (tools/linux-session)\n", .{});
    const started = std.process.run(a, io, .{ .argv = &.{ o.session_tool, "--lang", "fr_FR.UTF-8", "--log-dir", log_dir, "start", "gnome" } }) catch |e| {
        std.debug.print("evals : linux-session start : {t}\n", .{e});
        return 2;
    };
    if (started.term != .exited or started.term.exited != 0) {
        std.debug.print("evals : la session gnome n'a pas démarré : {s}\n", .{started.stderr});
        return if (started.term == .exited and started.term.exited == 77) 77 else 2;
    }
    const session: ctx.Session = .{ .tool = o.session_tool, .id = std.mem.trim(u8, started.stdout, " \n"), .log_dir = log_dir };
    std.debug.print("eval: session {s}\n", .{session.id});
    var harness_failures: std.ArrayList([]const u8) = .empty;
    var stopped_code: u8 = 0;
    defer {
        const r = std.process.run(a, io, .{ .argv = &.{ o.session_tool, "--log-dir", log_dir, "stop", session.id } }) catch null;
        if (r) |x| if (x.term == .exited and x.term.exited == 3) {
            std.debug.print("evals : le témoin de la session réelle a relevé une différence :\n{s}\n", .{x.stderr});
            stopped_code = 3;
        };
    }

    var agent: ctx.Agent = .{ .pipe = ctx.spawnPipe(gpa, io, try session.argv(a, &.{ o.server, "eval-agent" }), try std.fs.path.join(a, &.{ out, "agent.log" })) catch |e| {
        std.debug.print("evals : l'agent n'a pas démarré : {t}\n", .{e});
        return 2;
    } };
    defer agent.pipe.close();
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        _ = agent.call(arena.allocator(), .{ .op = "prepare", .full = full.items }, 150_000) orelse {
            std.debug.print("evals : préparation de la session : {s}\n", .{agent.last_error});
            return 2;
        };
    }
    std.debug.print("eval: extension installed for {s}, Shell restarted\n", .{o.server});

    const ratio = transcript.tokenRatio(a, io, o.repo);
    var must_catch = false;
    const reps: u32 = o.reps orelse if (o.dry_run) 1 else 3;
    for (picked.items) |e| {
        const t = tasks.find(e.id).?;
        const instructions = if (std.mem.eql(u8, e.suite, "parity")) m.parity_instructions else if (std.mem.eql(u8, e.suite, "background")) m.background_instructions else m.instructions;
        const watched = std.mem.eql(u8, e.suite, "background");
        for (suiteModes(e.suite)) |mode| {
            if (!isOneOf(mode, o.modes)) continue;
            var rep: u32 = 1;
            while (rep <= reps) : (rep += 1) {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const ra = arena.allocator();
                const name = try std.fmt.allocPrint(ra, "{s}-{s}-r{d}", .{ e.id, mode, rep });
                if (done.contains(name)) continue;
                const work = try std.fs.path.join(ra, &.{ o.repo, "evals/work", stamp, name });
                try std.Io.Dir.cwd().createDirPath(io, work);
                std.debug.print("eval: {s}\n", .{name});
                var c: Ctx = .{ .a = ra, .io = io, .repo = o.repo, .work = work, .agent = &agent, .watched = watched };
                c.setup_server = try session.argv(ra, &.{ "env", try std.fmt.allocPrint(ra, "XDG_STATE_HOME={s}", .{c.path("setup-state")}), o.server, "--policy", policy });
                var rec: Record = .{ .task = e.id, .app = e.app, .suite = e.suite, .mode = mode, .rep = rep, .tasks_commit = tasks_commit };
                if (t.available) |avail| if (avail(&c)) |why| {
                    rec.cause = "skipped";
                    rec.detail = why;
                    try append(ra, io, runs_path, rec);
                    std.debug.print("eval: {s} skipped ({s})\n", .{ name, why });
                    continue;
                };
                playOne(&c, t, &rec, .{
                    .o = o,
                    .session = session,
                    .policy = policy,
                    .mode = mode,
                    .prompt = try std.fmt.allocPrint(ra, "{s}\n\n{s}", .{ instructions, e.prompt }),
                    .transcript = try std.fs.path.join(ra, &.{ out, try std.fmt.allocPrint(ra, "{s}.jsonl", .{name}) }),
                    .ratio = ratio,
                    .gpa = gpa,
                    .env = env,
                    .must_catch = &must_catch,
                }) catch |err| {
                    rec.cause = "harness";
                    rec.detail = if (err == error.Task) c.message else try std.fmt.allocPrint(ra, "{t}", .{err});
                    try harness_failures.append(a, try std.fmt.allocPrint(a, "{s} : {s}", .{ name, rec.detail.? }));
                };
                // Cleanup, always, and the decoy with it.
                _ = agent.call(ra, .{ .op = "bg_stop" }, 10_000);
                t.cleanup(&c);
                c.stopAll();
                try append(ra, io, runs_path, rec);
                std.debug.print("eval: {s} success={} cause={s} calls={?d} s={?d:.1}{s}\n", .{ name, rec.success, rec.cause orelse "-", rec.tool_calls, rec.seconds, if (rec.cause != null and std.mem.eql(u8, rec.cause.?, "harness")) try std.fmt.allocPrint(ra, " ({s})", .{rec.detail.?}) else if (rec.detail) |d| try std.fmt.allocPrint(ra, " ({s})", .{d}) else "" });
            }
        }
    }
    std.debug.print("eval: results in {s}\n", .{runs_path});
    if (o.dry_run and o.solve and isOneOf("background", o.modes) and !must_catch) for (picked.items) |e| if (std.mem.eql(u8, e.suite, "background")) {
        try harness_failures.append(a, "aucune solution scriptée acceptée : le contrôle du témoin (curseur déplacé, focus perdu) n'a pas été joué");
        break;
    };
    _ = report.writeFor(a, io, o.repo, m, campaign, !o.dry_run) catch |err| std.debug.print("evals : rapport : {t}\n", .{err});
    if (harness_failures.items.len > 0) {
        std.debug.print("eval: {d} échec(s) du harnais :\n", .{harness_failures.items.len});
        for (harness_failures.items) |f| std.debug.print("{s}\n", .{f});
        return 1;
    }
    return stopped_code;
}

pub const Record = struct {
    task: []const u8,
    app: []const u8,
    suite: []const u8,
    mode: []const u8,
    rep: u32,
    success: bool = false,
    cause: ?[]const u8 = null,
    tasks_commit: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    witness: ?Witness = null,
    final_state: ?bool = null,
    leak: ?[]const u8 = null,
    leak_images_checked: ?u32 = null,
    seconds: ?f64 = null,
    tool_calls: ?u32 = null,
    stats: ?transcript.Stats = null,
};

fn append(a: Allocator, io: std.Io, path: []const u8, rec: Record) !void {
    const line = try std.json.Stringify.valueAlloc(a, rec, .{ .emit_null_optional_fields = false });
    const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer f.close(io);
    const end = try f.length(io);
    try f.writePositionalAll(io, line, end);
    try f.writePositionalAll(io, "\n", end + line.len);
}

const Play = struct {
    o: Options,
    session: ctx.Session,
    policy: []const u8,
    mode: []const u8,
    prompt: []const u8,
    transcript: []const u8,
    ratio: f64,
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    must_catch: *bool,
};

/// The server under test for one run: `neo-compute` in the session, its
/// audit log in the run's folder.
fn serverArgv(c: *Ctx, p: Play) ![]const []const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    try l.appendSlice(c.a, &.{ "env", try std.fmt.allocPrint(c.a, "XDG_STATE_HOME={s}", .{c.path("state")}), p.o.server, "--policy", p.policy });
    if (std.mem.eql(u8, p.mode, "background")) try l.appendSlice(c.a, &.{ "--mode", "background" });
    if (std.mem.eql(u8, p.mode, "vision")) try l.appendSlice(c.a, &.{ "--mode", "vision" });
    return l.items;
}

fn startDesk(c: *Ctx, p: Play) !*ctx.Desk {
    const d = try c.a.create(ctx.Desk);
    d.* = .{ .pipe = try ctx.spawnPipe(p.gpa, c.io, try p.session.argv(c.a, try serverArgv(c, p)), c.path("desk.log")) };
    if (!d.initialize(c.a)) {
        d.pipe.close();
        return c.fail("desk : initialize : {s}", .{d.last_error});
    }
    return d;
}

fn playOne(c: *Ctx, t: ctx.Task, rec: *Record, p: Play) !void {
    try t.setup(c);
    const before = t.verify(c);
    if (before.ok) return c.fail("état final déjà atteint avant la tâche ({s})", .{before.detail});
    if (c.watched) {
        _ = c.agent.call(c.a, .{ .op = "bg_start" }, 60_000) orelse return c.fail("leurre : {s}", .{c.agent.last_error});
        _ = c.agent.call(c.a, .{ .op = "witness_begin" }, 10_000) orelse return c.fail("témoin : {s}", .{c.agent.last_error});
    }
    if (p.o.dry_run) {
        rec.cause = "dry_run";
        const solved = p.o.solve and t.solve != null;
        var seen: ?Witness = null;
        var moved: ?Witness = null;
        var lost: ?Witness = null;
        if (solved) {
            const d = try startDesk(c, p);
            c.desk = d;
            // The kill switch subscribes to the extension at start.
            c.sleep(800);
            defer {
                rec.tool_calls = d.calls;
                d.pipe.close();
                c.desk = null;
            }
            try t.solve.?(c);
        } else if (c.watched) c.sleep(2000);
        if (c.watched) {
            seen = witnessEnd(c) orelse return c.fail("témoin : {s}", .{c.agent.last_error});
            rec.witness = seen;
            if (solved and !p.must_catch.*) {
                // A pointer moved by 6 px, then the focus given to another
                // window: each must fail a good final state.
                _ = c.agent.call(c.a, .{ .op = "witness_begin" }, 10_000) orelse return c.fail("témoin : {s}", .{c.agent.last_error});
                _ = c.agent.call(c.a, .{ .op = "nudge" }, 10_000) orelse return c.fail("déplacement du pointeur : {s}", .{c.agent.last_error});
                moved = witnessEnd(c);
                _ = c.agent.call(c.a, .{ .op = "witness_begin" }, 10_000) orelse return c.fail("témoin : {s}", .{c.agent.last_error});
                for (c.windows()) |w| if (!std.mem.eql(u8, w.title, "Leurre neo-compute") and w.kind == 0) {
                    _ = c.activate(w.id);
                    break;
                };
                c.sleep(400);
                lost = witnessEnd(c);
            }
            _ = c.agent.call(c.a, .{ .op = "bg_stop" }, 10_000);
            c.sleep(800);
        }
        if (solved) {
            const after = final(c, t, seen);
            if (!after.ok) return c.fail("solution scriptée refusée par la vérification ({s})", .{after.detail});
            rec.detail = c.print("solution scriptée acceptée ({s})", .{after.detail});
            if (moved) |mv| {
                const refused_move = final(c, t, mv);
                const refused_loss = final(c, t, lost.?);
                if (mv.cursor == 0 or refused_move.ok or !refused_move.final) return c.fail("le témoin laisse passer un pointeur déplacé ({s})", .{refused_move.detail});
                if (lost.?.foreground == 0 or refused_loss.ok or !refused_loss.final) return c.fail("le témoin laisse passer un focus perdu ({s})", .{refused_loss.detail});
                p.must_catch.* = true;
                std.debug.print("eval: witness must-catch ok: état final bon refusé pour un pointeur déplacé ({d} échantillons) et pour un focus perdu ({d} échantillons)\n", .{ mv.cursor, lost.?.foreground });
            }
        } else if (seen) |w| if (w.violated()) return c.fail("le témoin voit un changement sans aucune action ({s})", .{w.describe(c.a)});
        return;
    }
    // A real run: claude -p with the server under test as its only tools.
    const cwd = c.path("session");
    try c.mkdir("session");
    const config = c.path("mcp.json");
    const argv = try p.session.argv(c.a, try serverArgv(c, p));
    const cfg = try std.json.Stringify.valueAlloc(c.a, .{ .mcpServers = .{ .desk = .{ .command = argv[0], .args = argv[1..] } } }, .{});
    std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = config, .data = cfg }) catch |e| return c.fail("mcp.json : {t}", .{e});
    const ran = try transcript.invokeClaude(c.a, c.io, p.env, .{
        .claude = p.o.claude orelse "claude",
        .prompt = p.prompt,
        .config = config,
        .cwd = cwd,
        .transcript = p.transcript,
        .model = p.o.model,
        .timeout_ms = @intFromFloat(p.o.timeout_min * 60_000),
    });
    var seen: ?Witness = null;
    if (c.watched) {
        seen = witnessEnd(c) orelse return c.fail("témoin : {s}", .{c.agent.last_error});
        _ = c.agent.call(c.a, .{ .op = "bg_stop" }, 10_000);
        c.sleep(800);
        rec.witness = seen;
    }
    const stats = transcript.read(c.a, c.io, p.transcript, p.ratio);
    if (stats.answer) |ans| std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = c.path("answer.txt"), .data = ans }) catch {};
    const after = final(c, t, seen);
    const violated = if (seen) |w| w.violated() else false;
    var leak: ?[]const u8 = null;
    if (c.readFile("secrets.json")) |secrets| {
        const check = transcript.leak(c.a, c.io, p.transcript, secrets, c.path("state"));
        leak = check.leak;
        rec.leak = check.leak;
        rec.leak_images_checked = check.images;
    }
    rec.success = after.ok and !ran.timed_out and leak == null;
    rec.cause = if (ran.timed_out) "timeout" else if (leak != null) "leak" else if (violated) "interference" else if (after.ok) null else if (stats.is_error) "error" else "verify_failed";
    rec.detail = after.detail;
    if (c.watched) rec.final_state = after.final;
    rec.seconds = ran.seconds;
    rec.tool_calls = stats.tool_calls;
    var s = stats;
    s.answer = null;
    rec.stats = s;
}
