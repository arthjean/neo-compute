//! Where a process may be created (US-099, decision 0014 P10, FR-56): in
//! server mode neo-compute runs no program itself. No file of src/core/,
//! and no file of the Linux backend (src/backend/linux.zig and
//! src/backend/linux/) other than the launcher (`common/launch.zig`), the
//! wlroots guardian (`wlroots/guardian.zig`), KDE's EI release guardian
//! (`kde/eis_guard.zig`), the evals' agent (`gnome/eval_agent.zig`,
//! refused outside a test session as the selftests are) and the selftest
//! and probe files (`selftest*.zig`, `*_probe.zig`), names `fork`, `vfork`,
//! `execve`, `execveat`, `posix_spawn`, `std.process.Child` or the std
//! calls that create one (`spawn`, `run`, `replace`, `execv`), or a raw
//! `clone`. Comments and string literals are not code. The unit tests of
//! the backend start their processes through tests/linux/test_processes.zig.
//! Runs from the repository root.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;

/// Identifiers that create a process wherever they appear.
const words = [_][]const u8{ "fork", "vfork", "execve", "execveat", "execv", "execvp", "execvpe", "popen" };
/// Prefixes of identifiers that do (`posix_spawnp`, `posix_spawnattr_init`).
const prefixes = [_][]const u8{"posix_spawn"};
/// Qualified names that do.
/// libc's `system` and `popen` run a shell; `clone3` is a raw clone too.
const qualified = [_][]const u8{ "process.Child", "process.spawn", "process.run", "process.replace", "process.execv", "linux.clone", "SYS.clone", "linux.clone3", "SYS.clone3", "c.system", "c.popen" };

fn ruled(path: []const u8) bool {
    if (std.mem.startsWith(u8, path, "src/core/")) return true;
    if (std.mem.eql(u8, path, "src/backend/linux.zig")) return true;
    if (!std.mem.startsWith(u8, path, "src/backend/linux/")) return false;
    const base = std.fs.path.basename(path);
    if (std.mem.startsWith(u8, base, "selftest") or std.mem.endsWith(u8, base, "_probe.zig")) return false;
    for ([_][]const u8{ "src/backend/linux/common/launch.zig", "src/backend/linux/wlroots/guardian.zig", "src/backend/linux/kde/eis_guard.zig", "src/backend/linux/gnome/eval_agent.zig" }) |allowed|
        if (std.mem.eql(u8, path, allowed)) return false;
    return true;
}

/// `line` without its comment and the contents of its string and
/// character literals.
fn code(buf: []u8, line: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    // A line of a multiline string literal.
    if (std.mem.startsWith(u8, trimmed, "\\\\")) return "";
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and n < buf.len) : (i += 1) {
        const c = line[i];
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') break;
        if (c == '"' or c == '\'') {
            i += 1;
            while (i < line.len and line[i] != c) : (i += 1) {
                if (line[i] == '\\') i += 1;
            }
            buf[n] = ' ';
            n += 1;
            continue;
        }
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Writes one line per process-creating name of `source` and returns
/// their number.
fn checkFile(path: []const u8, source: []const u8, out: *Io.Writer) !usize {
    if (!ruled(path)) return 0;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    var buf: [4096]u8 = undefined;
    while (lines.next()) |raw| {
        number += 1;
        const line = code(&buf, raw);
        var i: usize = 0;
        while (i < line.len) {
            if (!isIdent(line[i]) or (i > 0 and isIdent(line[i - 1]))) {
                i += 1;
                continue;
            }
            var end = i;
            while (end < line.len and isIdent(line[end])) end += 1;
            const ident = line[i..end];
            const hit = for (words) |w| {
                if (std.mem.eql(u8, ident, w)) break true;
            } else for (prefixes) |p| {
                if (std.mem.startsWith(u8, ident, p)) break true;
            } else false;
            if (hit) {
                try out.print("{s}:{d}: `{s}` creates a process (P10: only common/launch.zig, wlroots/guardian.zig, kde/eis_guard.zig, gnome/eval_agent.zig, selftest*.zig and *_probe.zig may)\n", .{ path, number, ident });
                count += 1;
            }
            i = end;
        }
        for (qualified) |q| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, line, from, q)) |at| {
                from = at + q.len;
                const after_ok = from >= line.len or !isIdent(line[from]);
                const before_ok = at == 0 or !isIdent(line[at - 1]);
                if (!after_ok or !before_ok) continue;
                try out.print("{s}:{d}: `{s}` creates a process (P10: only common/launch.zig, wlroots/guardian.zig, kde/eis_guard.zig, gnome/eval_agent.zig, selftest*.zig and *_probe.zig may)\n", .{ path, number, q });
                count += 1;
            }
        }
    }
    return count;
}

fn checkTree(gpa: std.mem.Allocator, io: Io, root: Io.Dir, out: *Io.Writer) !usize {
    var src = try root.openDir(io, "src", .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walk(gpa);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const path = try std.mem.concat(gpa, u8, &.{ "src/", entry.path });
        defer gpa.free(path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const source = try entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(4 << 20));
        defer gpa.free(source);
        count += try checkFile(path, source, out);
    }
    return count;
}

test "no file of src/core/ or of the Linux backend creates a process outside the launcher, the guardian, the selftests and the probes" {
    var buf: [16 * 1024]u8 = undefined;
    var out: Io.Writer = .fixed(&buf);
    const count = try checkTree(testing.allocator, testing.io, Io.Dir.cwd(), &out);
    if (count > 0) std.debug.print("{s}", .{out.buffered()});
    try testing.expectEqual(@as(usize, 0), count);
}

test "each process-creating name outside the allowed files is reported with its file and line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "src/core/a.zig", "const pid = std.c.fork();\n// fork() in a comment\nconst s = \"execve\";\n" },
        .{ "src/backend/linux.zig", "var child = try std.process.spawn(io, .{});\n" },
        .{ "src/backend/linux/wire/x_test.zig", "daemon: std.process.Child,\n_ = linux.fork();\n" },
        .{ "src/backend/linux/gnome/y.zig", "extern \"c\" fn posix_spawnp() c_int;\nconst m = map.clone(a);\nconst forked = 1;\n" },
        .{ "src/backend/linux/gnome/w.zig", "_ = linux.syscall2(.clone3, 0, 0); _ = std.os.linux.SYS.clone3;\n_ = std.c.system(\"id\");\nconst bus = dbus.Connection.system(a);\n" },
        // Allowed: the launcher, the guardian, a selftest, a probe, and
        // anything outside the rule.
        .{ "src/backend/linux/common/launch.zig", "const pid = std.c.fork();\n" },
        .{ "src/backend/linux/wlroots/guardian.zig", "const pid = std.c.fork();\n" },
        .{ "src/backend/linux/kde/eis_guard.zig", "const pid = std.c.fork();\n" },
        .{ "src/backend/linux/gnome/eval_agent.zig", "var c = try std.process.spawn(io, .{});\n" },
        .{ "src/backend/linux/gnome/selftest_x.zig", "var c = try std.process.spawn(io, .{});\n" },
        .{ "src/backend/linux/gnome/input_probe.zig", "var c = try std.process.spawn(io, .{});\n" },
        .{ "src/backend/windows/z.zig", "const pid = fork();\n" },
        .{ "src/main.zig", "const pid = fork();\n" },
    };
    for (files) |f| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(f[0]).?);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    var buf: [4096]u8 = undefined;
    var out: Io.Writer = .fixed(&buf);
    const count = try checkTree(testing.allocator, io, tmp.dir, &out);
    const report = out.buffered();
    for ([_][]const u8{
        "src/core/a.zig:1: `fork` creates a process",
        "src/backend/linux.zig:1: `process.spawn` creates a process",
        "src/backend/linux/wire/x_test.zig:1: `process.Child` creates a process",
        "src/backend/linux/wire/x_test.zig:2: `fork` creates a process",
        "src/backend/linux/gnome/y.zig:1: `posix_spawnp` creates a process",
        "src/backend/linux/gnome/w.zig:1: `SYS.clone3` creates a process",
        "src/backend/linux/gnome/w.zig:2: `c.system` creates a process",
    }) |want| {
        if (std.mem.indexOf(u8, report, want) == null) {
            std.debug.print("missing: {s}\nreport:\n{s}", .{ want, report });
            return error.TestExpectedEqual;
        }
    }
    try testing.expectEqual(@as(usize, 7), count);
}
