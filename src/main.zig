//! neo-compute: MCP server giving Claude Code perception and action on the
//! desktop. `neo-compute` (or `neo-compute serve`) speaks MCP on stdio.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const mcp = @import("core").mcp;
const tools = @import("core").tools;
const bench = @import("core").bench;
const display = @import("core").display;
const policy = @import("core").policy;
const audit = @import("core").audit;
const keys = @import("core").keys;
const stop_signals = if (builtin.os.tag == .linux) @import("stop_signals.zig") else struct {
    pub fn name() []const u8 {
        return "";
    }
};

/// The platform backend, one module per OS (build.zig); `-Dfake-backend`
/// builds the server on the fake backend of the tests.
pub const Backend = if (build_options.fake_backend)
    @import("fake").Fake
else switch (builtin.os.tag) {
    .windows => @import("backend_windows").Windows,
    .linux => @import("backend_linux").Linux,
    else => @compileError("no backend for " ++ @tagName(builtin.os.tag)),
};

pub const Server = mcp.Server(Backend, tools.all);

const usage =
    \\usage: neo-compute [serve] [--trace] [--screenshot-size 1024..1920] [--mode a11y|vision|background]
    \\                   [--policy FILE] [--rearm-key COMBO] [--capture auto|gdi] [--no-indicator]
    \\                   [--physical-input evdev]   (Linux: read the mice and touchpads of /dev/input)
    \\       neo-compute bench <all|transport|diff|capture|capture-gdi|snapshot|screenshot|window_list|ui_tree|settle|window_set|marks|click|bg-act|bg-settle|bg-capture|APP>
    \\                         [--iterations N] [--check BASELINE.json] [--write-baseline FILE] [--capture auto|gdi]
    \\                         (Linux: desktop scenarios run in a gnome test session, through zig build bench)
    \\       neo-compute selftest [--capture auto|gdi] [--real-session]
    \\       neo-compute selftest --background
    \\       neo-compute setup [--uninstall]
    \\       neo-compute input-probe [--real-session] [--uinput] [--panel] [SECONDS]
    \\       neo-compute clipboard-probe [SECONDS]
    \\       neo-compute token-probe
    \\       neo-compute bg-probe [dump] [autofocus=on|off] [only=PRIMITIVE]
    \\                            [window|show|launch|notepad|calculator|settings|explorer|chrome|vscode]...
    \\       neo-compute events-probe [window|notepad|calculator|settings|explorer|chrome|vscode|churn]...
    \\       neo-compute occlusion-probe [chrome|vscode|wpf|a23|durable|flush|flush=NAME|pending]... [reps=N] [sit=visible|covered|strip|other_display|minimized]
    \\       neo-compute occlusion-probe linux [reps=N]
    \\       neo-compute --version
    \\
;

/// `--capture gdi` (US-032): every capture goes through GDI instead of
/// DXGI duplication. Returns false for a value other than auto or gdi.
fn captureMode(value: []const u8) bool {
    if (!@hasDecl(Backend, "setCaptureMode")) return std.mem.eql(u8, value, "auto");
    return Backend.setCaptureMode(value);
}

const capture_usage = "neo-compute: --capture needs auto or gdi\n";

/// Whether the command serves MCP or runs the selftest, the two that call
/// app_launch: no subcommand, `serve`, an option, or `selftest`.
fn launchesApps(args: []const [:0]const u8) bool {
    if (args.len < 2) return true;
    const first: []const u8 = args[1];
    if (std.mem.eql(u8, first, "--version")) return false;
    return std.mem.eql(u8, first, "serve") or std.mem.eql(u8, first, "selftest") or std.mem.startsWith(u8, first, "--");
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (@hasDecl(Backend, "initProcess")) Backend.initProcess();
    // US-099 (P10): the process that runs app_launch's applications, forked
    // before any thread and before any filter, for the server and its
    // selftest alone.
    if (@hasDecl(Backend, "startLauncher") and launchesApps(args)) Backend.startLauncher(init.environ_map);
    // US-107 (P9): under KDE, the release guardian of the EI input, forked
    // the same way.
    if (@hasDecl(Backend, "startGuardian") and launchesApps(args)) Backend.startGuardian(init.environ_map);
    if (args.len > 1 and std.mem.eql(u8, args[1], "bench")) return benchCommand(init, args[2..]);
    if (args.len > 1 and std.mem.eql(u8, args[1], "selftest")) {
        // P5 (US-081): under Linux, `--real-session` lets Arthur run it on
        // his own session; without it a selftest outside a test session is
        // refused with code 2.
        var real_session = false;
        var rest: std.ArrayList([:0]const u8) = .empty;
        for (args[2..]) |a| {
            if (builtin.os.tag == .linux and std.mem.eql(u8, a, "--real-session")) real_session = true else try rest.append(init.arena.allocator(), a);
        }
        if (@hasDecl(Backend, "selftestAllowed")) if (Backend.selftestAllowed(init.environ_map, real_session)) |why| {
            std.debug.print("{s}\n", .{why});
            return 2;
        };
        const sargs = rest.items;
        // US-044: the background actions against a covered window.
        if (sargs.len == 1 and std.mem.eql(u8, sargs[0], "--background")) return selftestCommand(init, true, real_session);
        if (sargs.len == 2 and std.mem.eql(u8, sargs[0], "--capture") and captureMode(sargs[1])) return selftestCommand(init, false, real_session);
        if (sargs.len != 0) {
            std.debug.print("{s}{s}", .{ capture_usage, usage });
            return 2;
        }
        return selftestCommand(init, false, real_session);
    }
    // US-082: installs or removes the GNOME Shell extension (P4).
    if (args.len > 1 and std.mem.eql(u8, args[1], "setup") and @hasDecl(Backend, "setup")) {
        const uninstall = args.len == 3 and std.mem.eql(u8, args[2], "--uninstall");
        if (args.len > 3 or (args.len == 3 and !uninstall)) {
            std.debug.print("{s}", .{usage});
            return 2;
        }
        var out_buf: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
        defer stdout.interface.flush() catch {};
        return Backend.setup(init.gpa, init.io, init.environ_map, &stdout.interface, uninstall);
    }
    // US-083: probe A24, the classification of physical and injected input.
    if (args.len > 1 and std.mem.eql(u8, args[1], "input-probe") and @hasDecl(Backend, "inputProbe")) {
        var err_buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        defer stderr.interface.flush() catch {};
        return Backend.inputProbe(init.gpa, init.io, init.environ_map, &stderr.interface, args[2..]);
    }
    // A11 (US-035): the formats and owner of each new clipboard content,
    // never the content, for SECONDS (default 120).
    if (args.len > 1 and std.mem.eql(u8, args[1], "clipboard-probe") and @hasDecl(Backend, "clipboardProbe")) {
        const seconds = if (args.len > 2) std.fmt.parseInt(u32, args[2], 10) catch {
            std.debug.print("{s}", .{usage});
            return 2;
        } else 120;
        return Backend.clipboardProbe(init.io, seconds);
    }
    // Started by selftest only: a provider that stalls (US-022 timeout).
    if (args.len > 1 and std.mem.eql(u8, args[1], "selftest-stall") and @hasDecl(Backend, "stallProvider")) return Backend.stallProvider();
    // Started by the background probe and selftest only: the user's window (EP-011).
    if (args.len > 1 and std.mem.eql(u8, args[1], "selftest-decoy") and @hasDecl(Backend, "decoyWindow")) return Backend.decoyWindow(args[2..]);
    // Started by the background selftest only: a dialog that takes the foreground (US-050).
    if (args.len > 1 and std.mem.eql(u8, args[1], "selftest-popup") and @hasDecl(Backend, "popupWindow")) return Backend.popupWindow(args[2..]);
    // US-040: which background primitives take the foreground, on stderr.
    if (args.len > 1 and std.mem.eql(u8, args[1], "bg-probe") and @hasDecl(Backend, "bgProbe")) {
        var err_buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        defer stderr.interface.flush() catch {};
        return Backend.bgProbe(init.gpa, init.io, init.environ_map, &stderr.interface, args[2..]);
    }
    // US-047: whether WinEvents report the changes of a covered window, on stderr.
    if (args.len > 1 and std.mem.eql(u8, args[1], "events-probe") and @hasDecl(Backend, "eventsProbe")) {
        var err_buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        defer stderr.interface.flush() catch {};
        return Backend.eventsProbe(init.gpa, init.io, init.environ_map, &stderr.interface, args[2..]);
    }
    // US-058: whether the tree of a covered Chromium window stays current, on stderr.
    if (args.len > 1 and std.mem.eql(u8, args[1], "occlusion-probe") and @hasDecl(Backend, "occlusionProbe")) {
        var err_buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        defer stderr.interface.flush() catch {};
        return Backend.occlusionProbe(init.gpa, init.io, init.environ_map, &stderr.interface, args[2..]);
    }
    // US-060: whether PrintWindow captures a covered window, on stderr;
    // under GNOME, US-095: whether the extension captures within budget.
    if (args.len > 1 and std.mem.eql(u8, args[1], "capture-probe") and @hasDecl(Backend, "captureProbe")) {
        var err_buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        defer stderr.interface.flush() catch {};
        return Backend.captureProbe(init.gpa, init.io, init.environ_map, &stderr.interface, args[2..]);
    }
    // US-101: the origin of each focus change under GNOME, on stderr.
    if (args.len > 1 and std.mem.eql(u8, args[1], "token-probe") and @hasDecl(Backend, "tokenProbe")) {
        var err_buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        defer stderr.interface.flush() catch {};
        return Backend.tokenProbe(init.gpa, init.io, init.environ_map, &stderr.interface, args[2..]);
    }
    // US-105: what KWin gives this server without a dialog (A27, A28, A41), on stderr.
    if (args.len > 1 and std.mem.eql(u8, args[1], "kde-probe") and @hasDecl(Backend, "kdeProbe")) {
        var err_buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        defer stderr.interface.flush() catch {};
        return Backend.kdeProbe(init.gpa, init.io, init.environ_map, &stderr.interface, args[2..]);
    }
    // Started by the Linux eval harness only (US-116): its hands and eyes
    // in a gnome test session, on a pipe of the harness.
    if (args.len > 1 and std.mem.eql(u8, args[1], "eval-agent") and @hasDecl(Backend, "evalAgent")) return Backend.evalAgent(init.gpa, init.io, init.environ_map);
    // Started by selftest only: a still window of another process (US-032 wait CPU).
    if (args.len > 1 and std.mem.eql(u8, args[1], "selftest-still") and @hasDecl(Backend, "stillWindow")) return Backend.stillWindow(args[2..]);

    var trace = false;
    var screenshot_size: u32 = display.default_long_side;
    var mode: mcp.Mode = .a11y;
    var policy_path: ?[]const u8 = null;
    var rearm: ?keys.Combo = null;
    var indicator = true;
    // 0 off, 1 evdev, 2 simulated (P12, test benches only).
    var physical: u2 = 0;
    var i: usize = 1;
    if (i < args.len and std.mem.eql(u8, args[i], "serve")) i += 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--trace")) {
            trace = true;
        } else if (std.mem.eql(u8, a, "--screenshot-size")) {
            const v = if (i + 1 < args.len) args[i + 1] else "";
            screenshot_size = std.fmt.parseInt(u32, v, 10) catch 0;
            if (screenshot_size < display.min_long_side or screenshot_size > display.max_long_side) {
                std.debug.print("neo-compute: --screenshot-size needs a long side from {d} to {d} pixels\n", .{ display.min_long_side, display.max_long_side });
                return 2;
            }
            i += 1;
        } else if (std.mem.eql(u8, a, "--mode")) {
            const v = if (i + 1 < args.len) args[i + 1] else "";
            mode = std.meta.stringToEnum(mcp.Mode, v) orelse {
                std.debug.print("neo-compute: --mode needs a11y, vision or background\n", .{});
                return 2;
            };
            i += 1;
        } else if (std.mem.eql(u8, a, "--policy")) {
            policy_path = if (i + 1 < args.len) args[i + 1] else {
                std.debug.print("neo-compute: --policy needs a file path\n", .{});
                return 2;
            };
            i += 1;
        } else if (std.mem.eql(u8, a, "--rearm-key")) {
            const v = if (i + 1 < args.len) args[i + 1] else "";
            rearm = switch (keys.parse(v)) {
                .ok => |c| c,
                else => {
                    std.debug.print("neo-compute: --rearm-key needs a key combination such as ctrl+alt+shift+r\n", .{});
                    return 2;
                },
            };
            i += 1;
        } else if (std.mem.eql(u8, a, "--capture")) {
            if (!captureMode(if (i + 1 < args.len) args[i + 1] else "")) {
                std.debug.print(capture_usage, .{});
                return 2;
            }
            i += 1;
        } else if (std.mem.eql(u8, a, "--no-indicator")) {
            indicator = false;
        } else if (std.mem.eql(u8, a, "--physical-input")) {
            // P2, P3: the kill switch reads the user's mice and touchpads,
            // never a keyboard. Only a backend that reads them accepts it.
            const v = if (i + 1 < args.len) args[i + 1] else "";
            const sim = std.mem.eql(u8, v, "simulated");
            if ((!std.mem.eql(u8, v, "evdev") and !sim) or !@hasDecl(Backend, "setPhysicalInput")) {
                std.debug.print("neo-compute: --physical-input takes evdev, under Linux only\n", .{});
                return 2;
            }
            // P12: a simulated hand only in a `-Dtest-hooks` build inside a
            // bench of tools/linux-session.
            if (sim) if (@hasDecl(Backend, "simulatedAllowed")) {
                if (!Backend.simulatedAllowed(init.environ_map)) {
                    std.debug.print("neo-compute: {s}\n", .{Backend.simulated_refused});
                    return 2;
                }
            };
            physical = if (sim) 2 else 1;
            i += 1;
        } else if (std.mem.eql(u8, a, "--version")) {
            std.debug.print("{s} {s}\n", .{ mcp.server_name, mcp.server_version });
            return 0;
        } else {
            std.debug.print("neo-compute: unknown argument `{s}`\n{s}", .{ a, usage });
            return 2;
        }
    }
    return serve(init, .{ .trace = trace, .screenshot_size = screenshot_size, .mode = mode }, policy_path, rearm, indicator, physical);
}

fn serve(init: std.process.Init, base: mcp.Options, policy_path: ?[]const u8, rearm_arg: ?keys.Combo, indicator: bool, physical: u2) !u8 {
    const arena = init.arena.allocator();
    const env = init.environ_map;
    var options = base;

    // Where this OS keeps the policy file and the audit log (US-017,
    // US-019, US-070): the backend reads its own environment.
    const places: audit.Places = if (@hasDecl(Backend, "places")) try Backend.places(arena, init.io, env) else .{};

    // US-017: the backend's policy file unless --policy names one, over
    // the built-in rules of the OS.
    const path = policy_path orelse places.policy;
    var pol: policy.Policy = if (path) |p| policy.load(arena, init.io, p, policy_path != null) else policy.defaults;
    if (@hasDecl(Backend, "policy_rules")) pol.builtin = Backend.policy_rules;
    if (pol.problem) |why| std.debug.print("neo-compute: {s}: every application is limited to observe\n", .{why});
    options.policy = &pol;

    // US-019: audit.jsonl in the backend's state folder.
    var log: ?audit.Audit = null;
    if (places.audit) |d| {
        log = audit.Audit.open(init.io, d) catch |err| blk: {
            std.debug.print("neo-compute: audit log unavailable ({t}): tool calls are not recorded\n", .{err});
            break :blk null;
        };
    } else std.debug.print("neo-compute: {s}\n", .{places.audit_unset});
    defer if (log) |*l| l.deinit();
    if (log) |*l| options.audit = l;

    // FR-14: one instance controls the desktop; a second one observes.
    const instance = acquireInstance(env);
    options.exclusive = instance == .exclusive;
    switch (instance) {
        .exclusive => {},
        .second => std.debug.print("neo-compute: another neo-compute controls this desktop: this instance refuses actions\n", .{}),
        .refused => |why| {
            options.instance_refusal = why;
            std.debug.print("neo-compute: {s}\n", .{why});
        },
    }

    // Longest accepted line; longer lines are answered with -32700.
    const in_buf = try init.gpa.alloc(u8, 1024 * 1024);
    defer init.gpa.free(in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(init.io, in_buf);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buf);

    var backend: Backend = initBackend(init.gpa, init.io, env);
    // The server of the process tests logs the fake's inputs on stderr.
    if (build_options.fake_backend) backend.trace = true;
    defer if (@hasDecl(Backend, "deinit")) backend.deinit();
    // Before the table and the kill switch: both depend on it.
    if (@hasDecl(Backend, "setPhysicalInput") and physical != 0) backend.setPhysicalInput(if (physical == 2) .simulated else .evdev);
    // US-112: a desktop that gives no stacking order refuses the
    // background mode at start.
    if (@hasDecl(Backend, "backgroundRefusal") and options.mode == .background) if (backend.backgroundRefusal()) |why| {
        std.debug.print("neo-compute: {s}\n", .{why});
        return 2;
    };
    // The re-arm shortcut: --rearm-key, else the backend's default (GNOME
    // binds Ctrl+Alt+Shift+R to its screen recorder, decision 0014), else
    // Ctrl+Alt+Shift+R.
    const rearm: keys.Combo = rearm_arg orelse if (@hasDecl(Backend, "defaultRearm")) backend.defaultRearm() else mcp.control.default_rearm;
    options.rearm = rearm;
    // US-081: what this session offers, on stderr at start.
    if (@hasDecl(Backend, "writeCapabilities")) {
        var cap_buf: [4096]u8 = undefined;
        var cap_err = std.Io.File.stderr().writerStreaming(init.io, &cap_buf);
        backend.writeCapabilities(&cap_err.interface) catch {};
        cap_err.interface.flush() catch {};
    }
    var server: Server = .init(init.gpa, init.io, &backend, options);
    defer server.deinit();
    // US-034: the frame and label shown while an action runs or the server
    // is paused. Stopped after the kill switch, whose thread notifies it.
    if (options.exclusive and indicator and @hasDecl(Backend, "startIndicator")) backend.startIndicator(&server.control, rearm);
    defer if (@hasDecl(Backend, "stopIndicator")) backend.stopIndicator();
    if (options.exclusive and @hasDecl(Backend, "startKillSwitch")) backend.startKillSwitch(&server.control, rearm);
    defer if (@hasDecl(Backend, "stopKillSwitch")) backend.stopKillSwitch();
    // US-072: under Linux, SIGINT, SIGTERM and SIGHUP stop the server the
    // way the end of stdin does.
    var stop_buf: [16]u8 = undefined;
    var stop_reader: ?std.Io.File.Reader = if (builtin.os.tag == .linux)
        if (stop_signals.install()) |f| f.readerStreaming(init.io, &stop_buf) else null
    else
        null;
    try server.serveUntil(&stdin.interface, &stdout.interface, if (stop_reader) |*r| &r.interface else null);
    if (server.stopped.load(.acquire)) std.debug.print("neo-compute: {s}: held inputs released, exiting\n", .{stop_signals.name()});
    return 0;
}

/// The single-instance rule of the backend (FR-14): Windows answers with a
/// bool, Linux reads its environment and may refuse (US-072).
fn acquireInstance(env: *const std.process.Environ.Map) mcp.Instance {
    if (!@hasDecl(Backend, "acquireInstance")) return .exclusive;
    if (@typeInfo(@TypeOf(Backend.acquireInstance)).@"fn".param_types.len == 1) return Backend.acquireInstance(env);
    return if (Backend.acquireInstance()) .exclusive else .second;
}

/// A backend that reads files takes the process's `Io` (Linux, US-070);
/// one that detects its session reads the environment too (US-081).
fn initBackend(gpa: std.mem.Allocator, io: std.Io, map: *const std.process.Environ.Map) Backend {
    if (@hasDecl(Backend, "initSession")) return .initSession(gpa, io, map);
    if (!@hasDecl(Backend, "init")) return .{};
    if (@typeInfo(@TypeOf(Backend.init)).@"fn".param_types.len == 2) return .init(gpa, io);
    return .init(gpa);
}

fn benchCommand(init: std.process.Init, args: []const [:0]const u8) !u8 {
    const arena = init.arena.allocator();
    var which: []const u8 = "all";
    var iterations: ?usize = null;
    var check_path: ?[]const u8 = null;
    var baseline_out: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const value = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, a, "--iterations")) {
            iterations = std.fmt.parseInt(usize, value, 10) catch {
                std.debug.print("neo-compute bench: --iterations needs a number\n", .{});
                return 2;
            };
            i += 1;
        } else if (std.mem.eql(u8, a, "--check")) {
            check_path = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--write-baseline")) {
            baseline_out = value;
            i += 1;
        } else if (std.mem.eql(u8, a, "--capture")) {
            if (!captureMode(value)) {
                std.debug.print(capture_usage, .{});
                return 2;
            }
            i += 1;
        } else if (!std.mem.startsWith(u8, a, "--")) {
            which = a;
        } else {
            std.debug.print("neo-compute bench: unknown flag `{s}`\n{s}", .{ a, usage });
            return 2;
        }
    }

    if (!std.mem.eql(u8, which, "all") and !bench.knownName(Backend, which)) {
        std.debug.print("neo-compute bench: unknown scenario `{s}`\n{s}", .{ which, usage });
        return 2;
    }
    // US-115: a backend whose desktop scenarios run in a test session of
    // their own refuses them anywhere else, before anything runs, and
    // otherwise learns the session they run in.
    if (@hasDecl(Backend, "benchSession")) if (Backend.benchSession(init.environ_map, which)) |why| {
        std.debug.print("{s}\n", .{why});
        return 2;
    };

    // A baseline of another OS holds nothing of this host (US-073): refused
    // before any scenario runs.
    const cwd = std.Io.Dir.cwd();
    const baseline: ?[]const u8 = if (check_path) |path| cwd.readFileAlloc(init.io, path, arena, .limited(1 << 20)) catch |err| {
        std.debug.print("neo-compute bench: cannot read {s}: {t}\n", .{ path, err });
        return 2;
    } else null;
    if (baseline) |json| if (try bench.osMismatch(arena, json, @tagName(builtin.os.tag))) |why| {
        std.debug.print("neo-compute bench: {s}\n", .{why});
        return 1;
    };

    const results = bench.run(Backend, @import("fake").Fake, arena, init.io, which, iterations) catch |err| switch (err) {
        error.UnknownScenario => {
            std.debug.print("neo-compute bench: unknown scenario `{s}`\n{s}", .{ which, usage });
            return 2;
        },
        else => return err,
    };

    var out_buf: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    try bench.writeReport(results, &stdout.interface);
    try stdout.interface.flush();

    if (baseline_out) |path| {
        // The references and the noise limits come from several runs (see
        // writeBaseline).
        var passes: [bench.baseline_runs][]const bench.Result = undefined;
        passes[0] = results;
        for (passes[1..]) |*p| p.* = try bench.run(Backend, @import("fake").Fake, arena, init.io, which, iterations);
        var buf: std.Io.Writer.Allocating = .init(arena);
        try bench.writeBaseline(&passes, @tagName(builtin.os.tag), &buf.writer);
        try cwd.writeFile(init.io, .{ .sub_path = path, .data = buf.written() });
    }
    if (check_path) |path| {
        var err_buf: [4096]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        const violations = try bench.check(arena, baseline.?, results, &stderr.interface);
        if (violations > 0)
            try stderr.interface.print("bench: {d} regression(s) against {s}\n", .{ violations, path })
        else
            try stderr.interface.print("bench: no regression against {s}\n", .{path});
        try stderr.interface.flush();
        if (violations > 0) return 1;
    }
    return 0;
}

fn selftestCommand(init: std.process.Init, background: bool, real_session: bool) !u8 {
    var err_buf: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    defer stderr.interface.flush() catch {};
    if (!@hasDecl(Backend, "selftest")) {
        try stderr.interface.print("selftest: platform FAILED: this build has no platform backend\n", .{});
        return 1;
    }
    if (background and !@hasDecl(Backend, "selftestBackground")) {
        try stderr.interface.print("selftest: platform FAILED: this build has no background selftest\n", .{});
        return 1;
    }
    const failed = if (!background) blk: {
        if (comptime @typeInfo(@TypeOf(Backend.selftest)).@"fn".param_types.len == 5)
            break :blk try Backend.selftest(init.gpa, init.io, init.environ_map, &stderr.interface, real_session);
        break :blk try Backend.selftest(init.gpa, init.io, init.environ_map, &stderr.interface);
    } else if (comptime @hasDecl(Backend, "selftestBackground"))
        try Backend.selftestBackground(init.gpa, init.io, init.environ_map, &stderr.interface)
    else
        unreachable; // refused above
    if (failed) |name| {
        try stderr.interface.print("selftest: FAILED ({s})\n", .{name});
        return 1;
    }
    try stderr.interface.print("selftest: all subtests passed\n", .{});
    return 0;
}
