const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Run only tests whose name contains this string");
    const fake_backend = b.option(bool, "fake-backend", "Build the server on the fake backend of the tests, for any target") orelse false;
    // The simulated physical gestures of the test sessions (decision 0014,
    // P12): in the server and its embedded GNOME extension only when true,
    // the default of `zig build`, the selftests and the bench.
    test_hooks = b.option(bool, "test-hooks", "Build the simulated physical gestures of the test sessions (default true; false for a release)") orelse true;
    const os = target.result.os.tag;
    // A target without a backend fails here rather than building a server
    // that drives no desktop (US-068).
    if (!fake_backend and os != .windows and os != .linux)
        std.process.fatal("Aucun backend pour {t} : neo-compute se construit pour windows et linux, ou avec -Dfake-backend=true pour les tests.", .{os});
    const filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};

    var win32: Win32 = .{ .b = b };
    b.step("bindings", "Generate the Win32/COM bindings").dependOn(win32.gen().step);
    var protocols: Protocols = .{ .b = b };
    linux_protocols = &protocols;

    const exe = addServer(b, &win32, target, optimize, fake_backend);
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run neo-compute").dependOn(&run.step);

    // Unit and integration tests of the portable core against the fake
    // backend: the `core` module with the `fake` module, which imports it
    // back.
    const core_test = coreModule(b, target, optimize, buildOptions(b, true).createModule());
    core_test.addImport("fake", fakeModule(b, target, optimize, core_test, textsModules(b, target, optimize, core_test)));
    core_test.addAnonymousImport("toolset_fixture", .{ .root_source_file = b.path("tests/fixtures/toolset_20260801.json") });
    // `tools/list` of the a11y and vision modes as it was before the
    // background mode (US-041): neither may change.
    core_test.addAnonymousImport("tools_list_a11y", .{ .root_source_file = b.path("tests/fixtures/tools_list_a11y.json") });
    core_test.addAnonymousImport("tools_list_vision", .{ .root_source_file = b.path("tests/fixtures/tools_list_vision.json") });
    // initialize and tools/list of the Windows server before US-071.
    core_test.addAnonymousImport("windows_texts", .{ .root_source_file = b.path("tests/fixtures/windows_texts.json") });
    core_test.addAnonymousImport("baseline_windows", .{ .root_source_file = b.path("bench/baseline.json") });
    core_test.addAnonymousImport("baseline_linux", .{ .root_source_file = b.path("bench/baseline-linux.json") });
    const tests = b.addTest(.{ .root_module = core_test, .filters = filters });
    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // The registry must refuse oversized definitions at compile time.
    const registry_mod = b.createModule(.{ .root_source_file = b.path("src/core/registry.zig"), .target = target, .optimize = optimize });
    registry_mod.addOptions("build_options", buildOptions(b, true));
    for ([_][2][]const u8{
        .{ "tests/compile_errors/long_description.zig", "description is 301 characters, limit is 300" },
        .{ "tests/compile_errors/definition_budget.zig", "tokens, limit is 4500" },
        .{ "tests/compile_errors/always_load_budget.zig", "tokens with always-loaded tool `tool_9`, limit is 1500" },
        .{ "tests/compile_errors/background_intrusion.zig", "tool `click` is listed in the background mode but its intrusion class is `input`: only `none` tools may be listed" },
    }) |case| {
        const bad = b.addObject(.{
            .name = std.fs.path.stem(case[0]),
            .root_module = b.createModule(.{
                .root_source_file = b.path(case[0]),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "registry", .module = registry_mod }},
            }),
        });
        bad.expect_errors = .{ .contains = case[1] };
        test_step.dependOn(&bad.step);
    }

    // The module boundaries (US-069): src/core/ imports no file of
    // src/backend/, and neither OS backend imports the other.
    const imports_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("tests/imports_test.zig"), .target = b.graph.host, .optimize = .Debug }),
        .filters = filters,
    });
    const imports_run = b.addRunArtifact(imports_tests);
    imports_run.setCwd(b.path("."));
    imports_run.has_side_effects = true;
    test_step.dependOn(&imports_run.step);

    // Where a process may be created (US-099, P10, FR-56): nowhere in
    // src/core/, and in src/backend/linux/ only by the launcher, the
    // wlroots guardian and the selftest and probe files.
    const spawn_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("tests/spawn_sites_test.zig"), .target = b.graph.host, .optimize = .Debug }),
        .filters = filters,
    });
    const spawn_run = b.addRunArtifact(spawn_tests);
    spawn_run.setCwd(b.path("."));
    spawn_run.has_side_effects = true;
    test_step.dependOn(&spawn_run.step);

    // A name absent from the metadata fails generation and names the closest one.
    const missing = b.addRunArtifact(win32.gen().generator);
    missing.addFileArg(b.path("tests/fixtures/missing_api.zon"));
    missing.addFileArg(win32.gen().nupkg);
    _ = missing.addOutputFileArg("unused.zig");
    missing.expectExitCode(1);
    missing.expectStdErrMatch("`CoInitializeExx` not found in Windows.Win32.winmd; closest existing name: `CoInitializeEx`");
    test_step.dependOn(&missing.step);

    // The protocol generator (US-077): its own tests, and against the
    // pinned sources a missing name, the denied names and two generations
    // giving the same bytes.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/protogen/main.zig"), .target = b.graph.host, .optimize = .Debug }),
        .filters = filters,
    })).step);
    if (os == .linux) protocols.addTests(test_step);
    // A denied D-Bus member written by hand fails the build (FR-61).
    if (os == .linux) if (protocols.module(target, optimize)) |proto_mod| {
        const wire_dbus = b.createModule(.{
            .root_source_file = b.path("src/backend/linux/wire/dbus.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "protocols", .module = proto_mod }},
        });
        const denied = [_]struct { []const u8, []const u8 }{
            .{ "denied_dbus_member", "`org.gnome.ScreenSaver.SetActive` is denied (FR-61)" },
            .{ "denied_set_keymap", "`org.gnome.Mutter.RemoteDesktop.Session.SetKeymap` is denied (FR-61)" },
        };
        for (denied) |d| {
            const bad = b.addObject(.{
                .name = d[0],
                .root_module = b.createModule(.{
                    .root_source_file = b.path(b.fmt("tests/compile_errors/{s}.zig", .{d[0]})),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "dbus", .module = wire_dbus }},
                }),
            });
            bad.expect_errors = .{ .contains = d[1] };
            test_step.dependOn(&bad.step);
        }
    };

    // Lifecycle checks against the real binary (startup and EOF exit times).
    const test_options = b.addOptions();
    test_options.addOptionPath("server_exe", exe.getEmittedBin());
    // The server on the fake backend, which logs its inputs on stderr
    // (US-072: release on a stop signal).
    test_options.addOptionPath("fake_server_exe", addServer(b, &win32, target, optimize, true).getEmittedBin());
    const process_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/process_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = filters,
    });
    process_tests.root_module.addOptions("test_options", test_options);
    process_tests.root_module.addAnonymousImport("toolset_fixture", .{ .root_source_file = b.path("tests/fixtures/toolset_20260801.json") });
    const process_run = b.addRunArtifact(process_tests);
    process_run.has_side_effects = true;
    test_step.dependOn(&process_run.step);

    if (os == .linux and !fake_backend) {
        // The Linux backend's own tests (window handles, US-071).
        const linux_tests = b.addTest(.{ .root_module = serverModule(b, &win32, target, optimize, false).import_table.get("backend_linux").?, .filters = filters });
        // The processes those tests start (a private bus, a renamed copy of
        // a binary): outside src/backend/linux/, which creates none (P10).
        linux_tests.root_module.addImport("test_processes", b.createModule(.{ .root_source_file = b.path("tests/linux/test_processes.zig"), .target = target, .optimize = optimize }));
        // From the repository root: the byte tests read tests/linux/golden/.
        const linux_run = b.addRunArtifact(linux_tests);
        linux_run.setCwd(b.path("."));
        test_step.dependOn(&linux_run.step);
    }

    // Headless test sessions isolated from the real one (US-074 to US-076):
    // `zig build session -- <famille> exec -- <commande>`, or
    // `zig build session -- <famille> <arguments de neo-compute>`.
    const session_tool: ?*std.Build.Step.Compile = if (os == .linux and b.graph.host.result.os.tag == .linux) addLinuxSession(b, exe, test_step, filters) else null;

    if (os == .windows) {
        // The generated bindings compile and link in full.
        const bindings_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/bindings_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "win32", .module = win32.module(target, optimize) }},
            }),
            .filters = filters,
        });
        test_step.dependOn(&b.addRunArtifact(bindings_tests).step);

        // Struct layouts against the C compiler's sizeof/offsetof on mingw-w64.
        const layout_c = b.addExecutable(.{
            .name = "layout_c",
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        layout_c.root_module.addCSourceFile(.{ .file = b.path("tests/layout/layout.c"), .flags = &.{"-std=c11"} });
        const layout_ref = b.addRunArtifact(layout_c).captureStdOut(.{});
        const layout_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/layout_test.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "win32", .module = win32.module(target, optimize) }},
            }),
            .filters = filters,
        });
        layout_tests.root_module.addAnonymousImport("layout_c", .{ .root_source_file = layout_ref });
        test_step.dependOn(&b.addRunArtifact(layout_tests).step);

        // The import tables of the shipped PE image.
        const pe_tests = b.addTest(.{
            .root_module = b.createModule(.{ .root_source_file = b.path("tests/pe_test.zig"), .target = target, .optimize = optimize }),
            .filters = filters,
        });
        pe_tests.root_module.addOptions("test_options", test_options);
        const pe_run = b.addRunArtifact(pe_tests);
        pe_run.has_side_effects = true;
        test_step.dependOn(&pe_run.step);
    }

    if (os == .linux and !fake_backend) {
        // The dynamic section of the shipped ELF image (P7).
        const elf_tests = b.addTest(.{
            .root_module = b.createModule(.{ .root_source_file = b.path("tests/elf_test.zig"), .target = target, .optimize = optimize }),
            .filters = filters,
        });
        elf_tests.root_module.addOptions("test_options", test_options);
        const elf_run = b.addRunArtifact(elf_tests);
        elf_run.has_side_effects = true;
        test_step.dependOn(&elf_run.step);

        // P12 (US-083): a server built with -Dtest-hooks=false holds no
        // simulated gesture, nor does the extension it embeds.
        const saved = test_hooks;
        test_hooks = false;
        const release = addServer(b, &win32, target, optimize, false);
        test_hooks = saved;
        const hooks_opts = b.addOptions();
        hooks_opts.addOptionPath("no_hooks_server_exe", release.getEmittedBin());
        const hooks_tests = b.addTest(.{
            .root_module = b.createModule(.{ .root_source_file = b.path("tests/test_hooks_test.zig"), .target = target, .optimize = optimize }),
            .filters = filters,
        });
        hooks_tests.root_module.addOptions("test_options", hooks_opts);
        test_step.dependOn(&b.addRunArtifact(hooks_tests).step);

        // The bench guard of the extension's test hooks, under gjs when it
        // is installed (P12: outside a bench, SimulatePhysical is refused).
        const gjs_run = b.addSystemCommand(&.{ "sh", "-c", "command -v gjs >/dev/null 2>&1 || { echo 'gjs absent: benchGuard_test.js skipped'; exit 0; }; exec gjs -m \"$0\"" });
        gjs_run.addFileArg(b.path("tests/linux/gnome/benchGuard_test.js"));
        gjs_run.addFileInput(b.path("src/backend/linux/gnome/extension/benchGuard.js"));
        gjs_run.has_side_effects = true;
        test_step.dependOn(&gjs_run.step);
    }

    // The server of the other OS compiles (US-069): from Linux the Windows
    // server and its probes, from Windows the Linux server for both
    // architectures at the glibc 2.28 floor (decision 0014, P7). Installed
    // under zig-out/cross/<triple>/.
    const cross = b.step("cross", "Compile the server of the other OS (Windows from Linux, Linux x86_64 and aarch64 from Windows)");
    const glibc: std.SemanticVersion = .{ .major = 2, .minor = 28, .patch = 0 };
    const cross_queries: []const std.Target.Query = if (os == .windows) &.{
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu, .glibc_version = glibc },
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu, .glibc_version = glibc },
    } else &.{
        .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    };
    for (cross_queries) |q| {
        const other = b.resolveTargetQuery(q);
        const dir: std.Build.InstallDir = .{ .custom = b.fmt("cross/{t}-{t}-{t}", .{ other.result.cpu.arch, other.result.os.tag, other.result.abi }) };
        var artifacts: [3]*std.Build.Step.Compile = undefined;
        var count: usize = 0;
        artifacts[count] = addServer(b, &win32, other, optimize, false);
        count += 1;
        if (q.os_tag == .windows) {
            const probes = addProbes(b, other, optimize, win32.module(other, optimize));
            artifacts[count] = probes[0];
            artifacts[count + 1] = probes[1];
            count += 2;
        }
        for (artifacts[0..count]) |art|
            cross.dependOn(&b.addInstallArtifact(art, .{ .dest_dir = .{ .override = dir } }).step);
    }

    // Bench on an optimized build: `zig build bench -- --check bench/baseline.json`.
    // Under Linux the ReleaseFast server runs it in a gnome test session of
    // tools/linux-session, the only place its desktop scenarios run
    // (US-115): `zig build bench -- --check bench/baseline-linux.json`.
    const bench_exe = addServer(b, &win32, target, .ReleaseFast, fake_backend);
    const bench_run = if (session_tool != null and !fake_backend) blk: {
        const r = b.addRunArtifact(session_tool.?);
        r.setCwd(b.path("."));
        r.addArgs(&.{ "--log-dir", ".zig-cache/linux-session", "--server" });
        r.addArtifactArg(bench_exe);
        r.addArgs(&.{ "gnome", "bench", "all" });
        r.stdio = .inherit;
        break :blk r;
    } else b.addRunArtifact(bench_exe);
    if (session_tool == null or fake_backend) bench_run.addArgs(&.{ "bench", "all" });
    bench_run.addPassthruArgs();
    bench_run.has_side_effects = true;
    // The explorer scenario runs the C witness probe from zig-out/bin.
    if (os == .windows) bench_run.step.dependOn(b.getInstallStep());
    b.step("bench", "Run the benchmark scenarios (ReleaseFast)").dependOn(&bench_run.step);

    // The Linux evals (US-116): the harness of tools/evals, the tasks of
    // evals/linux, in a gnome test session of tools/linux-session, against
    // the ReleaseFast server. `zig build evals -- --dry-run --solve`.
    if (session_tool) |tool| if (!fake_backend) addEvals(b, tool, bench_exe, test_step, filters);

    // Developer-only: measures the bytes/token ratio through Claude Code
    // (`claude -p`, subscription auth). Never part of the server.
    const calibrate = b.addRunArtifact(b.addExecutable(.{
        .name = "calibrate_tokens",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/calibrate_tokens.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    }));
    calibrate.setCwd(b.path("."));
    calibrate.addArg("bench/token_calibration.json");
    calibrate.addFileArg(b.path("tests/fixtures/toolset_20260801.json"));
    calibrate.has_side_effects = true;
    b.step("calibrate-tokens", "Calibrate text bytes/token through Claude Code (claude -p)").dependOn(&calibrate.step);

    // The US-001 probes exist for a Windows target only.
    if (os == .windows) {
        const probes = addProbes(b, target, optimize, win32.module(target, optimize));
        const probe_run = b.addRunArtifact(probes[0]);
        probe_run.addPassthruArgs();
        b.step("probe", "Run the US-001 COM probe").dependOn(&probe_run.step);
        const probe_c_run = b.addRunArtifact(probes[1]);
        probe_c_run.addPassthruArgs();
        b.step("probe-c", "Run the US-001 C witness probe").dependOn(&probe_c_run.step);
        for (probes) |p| b.installArtifact(p);
    }
}

/// `-Dtest-hooks`, read once by `build`.
var test_hooks: bool = true;

fn buildOptions(b: *std.Build, fake_backend: bool) *std.Build.Step.Options {
    const opts = b.addOptions();
    opts.addOption(bool, "fake_backend", fake_backend);
    opts.addOption(bool, "test_hooks", test_hooks);
    opts.addOption(f64, "text_bytes_per_token", readTokenRatio(b));
    return opts;
}

/// Reads the calibrated bytes/token ratio from bench/token_calibration.json.
fn readTokenRatio(b: *std.Build) f64 {
    const path = "bench/token_calibration.json";
    b.dependOnFileContents(b.path(path));
    const bytes = b.root.root_dir.handle.readFileAlloc(b.graph.io, path, b.allocator, .limited(64 * 1024)) catch |err|
        std.debug.panic("cannot read {s}: {t}", .{ path, err });
    const Calibration = struct { text_bytes_per_token: f64 };
    const parsed = std.json.parseFromSliceLeaky(Calibration, b.allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err|
        std.debug.panic("invalid {s}: {t}", .{ path, err });
    return parsed.text_bytes_per_token;
}

/// The portable core (src/core/, root `core.zig`) with the C libraries it
/// links. A module may import no file outside its own directory, so the
/// compiler itself keeps src/core/ out of src/backend/.
fn coreModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, options: *std.Build.Module) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/core/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("build_options", options);
    addJpeg(b, mod, target);
    addPixelHash(b, mod, target);
    return mod;
}

/// The texts of each OS (decision 0014, D7): `texts_windows`
/// (src/backend/windows/texts.zig) and `texts_linux`
/// (src/backend/linux/texts.zig), modules of their own so the fake backend
/// can read both while each file stays in one module.
const Texts = struct { windows: *std.Build.Module, linux: *std.Build.Module };

fn textsModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, core: *std.Build.Module) Texts {
    var out: Texts = undefined;
    inline for (.{ "windows", "linux" }) |os| @field(out, os) = b.createModule(.{
        .root_source_file = b.path("src/backend/" ++ os ++ "/texts.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "core", .module = core }},
    });
    return out;
}

/// The fake backend (src/backend/fake.zig), the executable specification
/// of the backend contract, on `core`; it speaks with the Windows texts and
/// carries the Linux ones for their compile-time checks.
fn fakeModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, core: *std.Build.Module, texts: Texts) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/backend/fake.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "texts_windows", .module = texts.windows },
            .{ .name = "texts_linux", .module = texts.linux },
        },
    });
}

/// The server: src/main.zig on `core`, `fake` (the transport bench and
/// `-Dfake-backend`) and the backend module of the target's OS,
/// `backend_windows` (src/backend/windows.zig and windows/, with the
/// generated bindings) or `backend_linux` (src/backend/linux.zig and
/// linux/).
fn serverModule(b: *std.Build, win32: *Win32, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, fake_backend: bool) *std.Build.Module {
    // One module for both: a file belongs to one module only.
    const options = buildOptions(b, fake_backend).createModule();
    const core = coreModule(b, target, optimize, options);
    const texts = textsModules(b, target, optimize, core);
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "fake", .module = fakeModule(b, target, optimize, core, texts) },
        },
    });
    mod.addImport("build_options", options);
    if (!fake_backend) switch (target.result.os.tag) {
        .windows => mod.addImport("backend_windows", b.createModule(.{
            .root_source_file = b.path("src/backend/windows.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "core", .module = core },
                .{ .name = "texts_windows", .module = texts.windows },
                .{ .name = "win32", .module = win32.module(target, optimize) },
            },
        })),
        .linux => {
            const linux = b.createModule(.{
                .root_source_file = b.path("src/backend/linux.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "core", .module = core },
                    .{ .name = "texts_linux", .module = texts.linux },
                    .{ .name = "build_options", .module = options },
                },
            });
            // The generated protocol tables (US-077) and the xkbcommon
            // header (US-080), once their lazy sources are fetched: the
            // first pass of a fresh build only asks for them.
            if (linux_protocols.?.module(target, optimize)) |m| linux.addImport("protocols", m);
            if (b.lazyDependency("libxkbcommon", .{})) |dep| {
                const header = b.addTranslateC(.{ .root_source_file = dep.path("include/xkbcommon/xkbcommon.h"), .target = target, .optimize = optimize });
                header.addIncludePath(dep.path("include"));
                // Loaded with dlopen: its functions become types, so the
                // binary references none of its symbols.
                const types = b.addRunArtifact(linux_protocols.?.tool());
                types.addArg("dlopen-types");
                types.addFileArg(header.getOutput());
                const out = types.addOutputFileArg("xkbcommon.zig");
                linux.addImport("xkbcommon_h", b.createModule(.{ .root_source_file = out, .target = target, .optimize = optimize }));
            }
            // libpipewire's headers (US-097): GNOME's ScreenCast frames,
            // the library loaded with dlopen like libxkbcommon.
            if (b.lazyDependency("pipewire", .{})) |dep| {
                const header = b.addTranslateC(.{ .root_source_file = b.path("src/backend/linux/gnome/pipewire.h"), .target = target, .optimize = optimize, .link_libc = true });
                header.addIncludePath(dep.path("pipewire-1.6.12/src"));
                header.addIncludePath(dep.path("pipewire-1.6.12/spa/include"));
                const types = b.addRunArtifact(linux_protocols.?.tool());
                types.addArg("dlopen-types");
                types.addFileArg(header.getOutput());
                const out = types.addOutputFileArg("pipewire.zig");
                types.addArg("pw_");
                linux.addImport("pipewire_h", b.createModule(.{ .root_source_file = out, .target = target, .optimize = optimize, .link_libc = true }));
            }
            // The kernel's uinput interface, for the A24 probe of a build
            // with test hooks (decision 0014, P12).
            const uinput_h = b.addTranslateC(.{ .root_source_file = b.path("src/backend/linux/gnome/uinput.h"), .target = target, .optimize = optimize, .link_libc = true });
            linux.addImport("uinput_h", uinput_h.createModule());
            mod.addImport("backend_linux", linux);
        },
        else => unreachable,
    };
    return mod;
}

/// The fingerprint hash of src/core/pixel_hash.zig as a static library,
/// always optimized like libjpeg: in a Debug server a maximized window's
/// fingerprint cost 11.5 ms per GDI look (US-032). A separate artifact,
/// because a module's own `optimize` does not change how the Zig code of
/// one compilation is optimized.
fn addPixelHash(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const lib = b.addLibrary(.{
        .name = "neo_pixel_hash",
        .linkage = .static,
        .root_module = b.createModule(.{ .root_source_file = b.path("src/core/pixel_hash.zig"), .target = target, .optimize = .ReleaseFast }),
    });
    mod.linkLibrary(lib);
}

/// libjpeg-turbo (pinned in build.zig.zon) plus the C shim of
/// src/core/jpeg, as a static library, and the shim's header through
/// translate-c. The C code is always optimized: a Debug libjpeg is ten
/// times slower and trips UBSan on its documented shifts.
fn addJpeg(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const lib = jpegLibrary(b, target, b.path("src/core/jpeg/neo_jpeg.c"), "jpeg");
    mod.linkLibrary(lib);

    const header = b.addTranslateC(.{ .root_source_file = b.path("src/core/jpeg/neo_jpeg.h"), .target = target, .optimize = .ReleaseFast });
    mod.addImport("neo_jpeg", header.createModule());
}

/// libjpeg-turbo as a static library named `name`, with the shim `shim`
/// (the server's encoder, or the eval harness's pixel counts).
fn jpegLibrary(b: *std.Build, target: std.Build.ResolvedTarget, shim: std.Build.LazyPath, name: []const u8) *std.Build.Step.Compile {
    const upstream = b.dependency("libjpeg_turbo", .{});
    const version = "3.1.4.1";
    // The fetch strips the archive's single top-level directory, so the
    // package root is the source tree itself on every host.
    const src = upstream.path("src");
    const jconfig = b.addConfigHeader(.{ .style = .{ .cmake = src.path(b, "jconfig.h.in") }, .include_path = "jconfig.h" }, .{
        .JPEG_LIB_VERSION = 62,
        .VERSION = version,
        .LIBJPEG_TURBO_VERSION_NUMBER = 3001004,
        .C_ARITH_CODING_SUPPORTED = null,
        .D_ARITH_CODING_SUPPORTED = null,
        .WITH_SIMD = null,
        .RIGHT_SHIFT_IS_UNSIGNED = null,
    });
    const jconfigint = b.addConfigHeader(.{ .style = .{ .cmake = src.path(b, "jconfigint.h.in") }, .include_path = "jconfigint.h" }, .{
        .BUILD = "neo-compute",
        .CMAKE_PROJECT_NAME = "libjpeg-turbo",
        .VERSION = version,
        .SIZE_T = @as(i64, @intCast(target.result.ptrBitWidth() / 8)),
        .HAVE_BUILTIN_CTZL = true,
        .HAVE_INTRIN_H = null,
        .C_ARITH_CODING_SUPPORTED = null,
        .D_ARITH_CODING_SUPPORTED = null,
        .WITH_SIMD = null,
    });
    jconfigint.addIdent("HIDDEN", "__attribute__((visibility(\"hidden\")))");
    jconfigint.addIdent("INLINE", "__inline__ __attribute__((always_inline))");
    jconfigint.addIdent("THREAD_LOCAL", "_Thread_local");
    const jversion = b.addConfigHeader(.{ .style = .{ .cmake = src.path(b, "jversion.h.in") }, .include_path = "jversion.h" }, .{
        .COPYRIGHT_YEAR = "1991-2026",
    });

    const lib = b.addLibrary(.{
        .name = name,
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true }),
    });
    lib.root_module.addConfigHeader(jconfig);
    lib.root_module.addConfigHeader(jconfigint);
    lib.root_module.addConfigHeader(jversion);
    lib.root_module.addIncludePath(src);
    lib.root_module.addCSourceFiles(.{ .root = src, .files = jpeg_sources, .flags = &.{"-std=gnu11"} });
    lib.root_module.addCSourceFile(.{ .file = shim, .flags = &.{"-std=gnu11"} });
    return lib;
}

/// JPEG_SOURCES of libjpeg-turbo's CMakeLists.txt, without arithmetic coding.
const jpeg_sources: []const []const u8 = &.{
    "jcapimin.c",            "wrapper/jcapistd-8.c",  "wrapper/jcapistd-12.c", "wrapper/jcapistd-16.c",
    "wrapper/jccoefct-8.c",  "wrapper/jccoefct-12.c", "wrapper/jccolor-8.c",   "wrapper/jccolor-12.c",
    "wrapper/jccolor-16.c",  "wrapper/jcdctmgr-8.c",  "wrapper/jcdctmgr-12.c", "wrapper/jcdiffct-8.c",
    "wrapper/jcdiffct-12.c", "wrapper/jcdiffct-16.c", "jchuff.c",              "jcicc.c",
    "jcinit.c",              "jclhuff.c",             "wrapper/jclossls-8.c",  "wrapper/jclossls-12.c",
    "wrapper/jclossls-16.c", "wrapper/jcmainct-8.c",  "wrapper/jcmainct-12.c", "wrapper/jcmainct-16.c",
    "jcmarker.c",            "jcmaster.c",            "jcomapi.c",             "jcparam.c",
    "jcphuff.c",             "wrapper/jcprepct-8.c",  "wrapper/jcprepct-12.c", "wrapper/jcprepct-16.c",
    "wrapper/jcsample-8.c",  "wrapper/jcsample-12.c", "wrapper/jcsample-16.c", "jctrans.c",
    "jdapimin.c",            "wrapper/jdapistd-8.c",  "wrapper/jdapistd-12.c", "wrapper/jdapistd-16.c",
    "jdatadst.c",            "jdatasrc.c",            "wrapper/jdcoefct-8.c",  "wrapper/jdcoefct-12.c",
    "wrapper/jdcolor-8.c",   "wrapper/jdcolor-12.c",  "wrapper/jdcolor-16.c",  "wrapper/jddctmgr-8.c",
    "wrapper/jddctmgr-12.c", "wrapper/jddiffct-8.c",  "wrapper/jddiffct-12.c", "wrapper/jddiffct-16.c",
    "jdhuff.c",              "jdicc.c",               "jdinput.c",             "jdlhuff.c",
    "wrapper/jdlossls-8.c",  "wrapper/jdlossls-12.c", "wrapper/jdlossls-16.c", "wrapper/jdmainct-8.c",
    "wrapper/jdmainct-12.c", "wrapper/jdmainct-16.c", "jdmarker.c",            "jdmaster.c",
    "wrapper/jdmerge-8.c",   "wrapper/jdmerge-12.c",  "jdphuff.c",             "wrapper/jdpostct-8.c",
    "wrapper/jdpostct-12.c", "wrapper/jdpostct-16.c", "wrapper/jdsample-8.c",  "wrapper/jdsample-12.c",
    "wrapper/jdsample-16.c", "jdtrans.c",             "jerror.c",              "jfdctflt.c",
    "wrapper/jfdctfst-8.c",  "wrapper/jfdctfst-12.c", "wrapper/jfdctint-8.c",  "wrapper/jfdctint-12.c",
    "wrapper/jidctflt-8.c",  "wrapper/jidctflt-12.c", "wrapper/jidctfst-8.c",  "wrapper/jidctfst-12.c",
    "wrapper/jidctint-8.c",  "wrapper/jidctint-12.c", "wrapper/jidctred-8.c",  "wrapper/jidctred-12.c",
    "jmemmgr.c",             "jmemnobs.c",            "jpeg_nbits.c",          "wrapper/jquant1-8.c",
    "wrapper/jquant1-12.c",  "wrapper/jquant2-8.c",   "wrapper/jquant2-12.c",  "wrapper/jutils-8.c",
    "wrapper/jutils-12.c",   "wrapper/jutils-16.c",
};

fn addServer(b: *std.Build, win32: *Win32, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, fake_backend: bool) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "neo-compute",
        .root_module = serverModule(b, win32, target, optimize, fake_backend),
    });
}

/// The US-001 probes, `probe` (generated bindings) and `probe_c` (the C
/// witness), for a Windows target.
fn addProbes(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, win32: *std.Build.Module) [2]*std.Build.Step.Compile {
    const probe = b.addExecutable(.{
        .name = "probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("probe/probe.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "win", .module = win32 }},
        }),
    });
    const probe_c = b.addExecutable(.{
        .name = "probe_c",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    probe_c.root_module.addCSourceFile(.{ .file = b.path("probe/probe_c.c"), .flags = &.{"-std=c11"} });
    for ([_][]const u8{ "ole32", "oleaut32", "user32" }) |lib|
        probe_c.root_module.linkSystemLibrary(lib, .{});
    return .{ probe, probe_c };
}

/// The pinned win32metadata package, downloaded once into the build cache
/// (the step is cached on its arguments). It ships under the Windows SDK
/// license, so it is not redistributed with the sources; winmdgen checks its
/// SHA-256 against bindings/windows.zon before reading it. `zig fetch` cannot
/// be used: NuGet serves it as application/octet-stream with a `.nupkg` name.
const nupkg_url = "https://api.nuget.org/v3-flatcontainer/microsoft.windows.sdk.win32metadata/71.0.37-preview/microsoft.windows.sdk.win32metadata.71.0.37-preview.nupkg";

fn fetchNupkg(b: *std.Build) std.Build.LazyPath {
    const curl = b.addSystemCommand(&.{ "curl", "--fail", "--silent", "--show-error", "--location", "--output" });
    const out = curl.addOutputFileArg("win32metadata.nupkg");
    curl.addArg(nupkg_url);
    return out;
}

/// win32.zig, generated from bindings/windows.zon and the pinned
/// win32metadata package on first use: a build that needs no Windows code
/// downloads nothing. The run step is cached on its inputs, and each
/// target and mode gets its own module of the one generated file.
const Win32 = struct {
    b: *std.Build,
    generated: ?Generated = null,

    const Generated = struct {
        out: std.Build.LazyPath,
        step: *std.Build.Step,
        generator: *std.Build.Step.Compile,
        nupkg: std.Build.LazyPath,
    };

    fn gen(self: *Win32) Generated {
        if (self.generated) |g| return g;
        const b = self.b;
        const generator = b.addExecutable(.{
            .name = "winmdgen",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/winmdgen/main.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseFast,
            }),
        });
        const nupkg = fetchNupkg(b);
        const run = b.addRunArtifact(generator);
        run.addFileArg(b.path("bindings/windows.zon"));
        run.addFileArg(nupkg);
        const out = run.addOutputFileArg("win32.zig");
        self.generated = .{ .out = out, .step = &run.step, .generator = generator, .nupkg = nupkg };
        return self.generated.?;
    }

    fn module(self: *Win32, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
        return self.b.createModule(.{ .root_source_file = self.gen().out, .target = target, .optimize = optimize });
    }
};

/// The Protocols of the Linux backend, set by `build` for serverModule.
var linux_protocols: ?*Protocols = null;

/// The packages of build.zig.zon that hold the protocol descriptions,
/// each passed to protogen as `<name>=<root>`.
const protocol_sources = [_][]const u8{
    "wayland",            "wayland_protocols", "wlr_protocols", "plasma_wayland_protocols", "libei",           "mutter",         "gnome_shell",
    "xdg_desktop_portal", "at_spi2_core",      "kwin_main",     "kwin_properties",          "kwin_screenshot", "kwin_scripting", "glib",
    "dconf",              "wlroots",
};

/// protocols.zig, generated by tools/protogen from bindings/linux.zon and
/// the pinned sources (US-077). The sources are lazy: a build without the
/// Linux backend fetches none, and the first pass of one that needs them
/// gets null here while Zig fetches them.
/// The interface files protogen reads from the repository itself.
const local_protocol_files = [_][]const u8{
    "bindings/linux/introspected/org.a11y.Bus.xml",
    "bindings/linux/introspected/org.freedesktop.DBus.Monitoring.xml",
    "bindings/linux/introspected/org.kde.KWin.EIS.RemoteDesktop.xml",
    "bindings/linux/introspected/org.freedesktop.systemd1.Manager.xml",
    "bindings/linux/introspected/org.kde.kwin.Scripting.xml",
    "bindings/linux/introspected/org.freedesktop.ScreenSaver.xml",
    "bindings/linux/introspected/org.kde.kglobalaccel.Component.xml",
    "bindings/linux/introspected/org.freedesktop.a11y.PointerLocator.xml",
    "bindings/linux/introspected/org.freedesktop.login1.xml",
    "src/backend/linux/kde/protocol/org.neocompute.KWin1.xml",
    "src/backend/linux/gnome/extension/org.neocompute.Shell1.xml",
    "src/backend/linux/gnome/extension/org.neocompute.Shell1.Test.xml",
};

const Protocols = struct {
    b: *std.Build,
    generator: ?*std.Build.Step.Compile = null,
    out: ?std.Build.LazyPath = null,

    fn tool(self: *Protocols) *std.Build.Step.Compile {
        if (self.generator) |g| return g;
        self.generator = self.b.addExecutable(.{
            .name = "protogen",
            .root_module = self.b.createModule(.{
                .root_source_file = self.b.path("tools/protogen/main.zig"),
                .target = self.b.graph.host,
                .optimize = .ReleaseFast,
            }),
        });
        return self.generator.?;
    }

    /// A run of protogen on `list` into `out_name`; null while a source
    /// is not fetched yet.
    fn run(self: *Protocols, list: []const u8, out_name: []const u8) ?struct { *std.Build.Step.Run, std.Build.LazyPath } {
        const b = self.b;
        var deps: [protocol_sources.len]*std.Build.Dependency = undefined;
        var missing = false;
        for (protocol_sources, &deps) |name, *d| {
            if (b.lazyDependency(name, .{})) |dep| d.* = dep else missing = true;
        }
        if (missing) return null;
        const r = b.addRunArtifact(self.tool());
        r.addFileArg(b.path(list));
        const out = r.addOutputFileArg(out_name);
        for (protocol_sources, deps) |name, d| r.addPrefixedDirectoryArg(b.fmt("{s}=", .{name}), d.path(""));
        r.addPrefixedDirectoryArg("introspected=", b.path("bindings/linux/introspected"));
        // The interfaces neo-compute's own GNOME extension publishes.
        r.addPrefixedDirectoryArg("neocompute=", b.path("src/backend/linux/gnome/extension"));
        // The channel of neo-compute's own KWin script (EP-027).
        r.addPrefixedDirectoryArg("neocompute_kde=", b.path("src/backend/linux/kde/protocol"));
        // A directory argument is tracked by its path, not by what it
        // holds: the files protogen reads from the repository are inputs
        // too, or an edited interface keeps its old generated code.
        for (local_protocol_files) |f| r.addFileInput(b.path(f));
        return .{ r, out };
    }

    fn module(self: *Protocols, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) ?*std.Build.Module {
        if (self.out == null) self.out = (self.run("bindings/linux.zon", "protocols.zig") orelse return null)[1];
        return self.b.createModule(.{ .root_source_file = self.out.?, .target = target, .optimize = optimize });
    }

    fn addTests(self: *Protocols, test_step: *std.Build.Step) void {
        const b = self.b;
        if (self.run("tests/fixtures/missing_linux_protocol.zon", "unused.zig")) |r| {
            r[0].expectExitCode(1);
            r[0].expectStdErrMatch("`ei_pointer_absolut` not found in libei/proto/protocol.xml; closest existing name: `ei_pointer_absolute`");
            test_step.dependOn(&r[0].step);
        }
        if (self.run("tests/fixtures/denied_linux_protocol.zon", "unused.zig")) |r| {
            r[0].expectExitCode(1);
            r[0].expectStdErrMatch("`org_kde_kwin_fake_input` is denied");
            r[0].expectStdErrMatch("`org.gnome.Mutter.RemoteDesktop.Session.SetKeymap` is denied");
            r[0].expectStdErrMatch("`org.gnome.ScreenSaver.SetActive` is denied");
            test_step.dependOn(&r[0].step);
        }
        // A second generation, under another output name so the build
        // cache cannot hand back the first, must give the same bytes.
        const one = self.run("bindings/linux.zon", "protocols.zig") orelse return;
        const two = self.run("bindings/linux.zon", "protocols-again.zig") orelse return;
        const opts = b.addOptions();
        opts.addOptionPath("first", one[1]);
        opts.addOptionPath("second", two[1]);
        const same = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("tools/protogen/same_test.zig"), .target = b.graph.host, .optimize = .Debug }) });
        same.root_module.addOptions("generated", opts);
        test_step.dependOn(&b.addRunArtifact(same).step);
    }
};

/// The eval harness (tools/evals) and its tasks (evals/linux/tasks.zig),
/// its `evals` step, and its unit tests in `zig build test`.
fn addEvals(b: *std.Build, session_tool: *std.Build.Step.Compile, server: *std.Build.Step.Compile, test_step: *std.Build.Step, filters: []const []const u8) void {
    const host = b.graph.host;
    const ctx = b.createModule(.{ .root_source_file = b.path("tools/evals/ctx.zig"), .target = host, .optimize = .Debug, .link_libc = true });
    ctx.linkLibrary(jpegLibrary(b, host, b.path("tools/evals/jpeg_count.c"), "jpeg_count"));
    const tasks = b.createModule(.{ .root_source_file = b.path("evals/linux/tasks.zig"), .target = host, .optimize = .Debug });
    tasks.addImport("eval_ctx", ctx);
    const root = b.createModule(.{ .root_source_file = b.path("tools/evals/main.zig"), .target = host, .optimize = .Debug, .link_libc = true });
    root.addImport("eval_ctx", ctx);
    root.addImport("eval_tasks", tasks);
    const harness = b.addExecutable(.{ .name = "evals", .root_module = root });
    const run = b.addRunArtifact(harness);
    run.setCwd(b.path("."));
    run.addArg("--session-tool");
    run.addArtifactArg(session_tool);
    run.addArg("--server");
    run.addArtifactArg(server);
    run.addPassthruArgs();
    run.has_side_effects = true;
    run.stdio = .inherit;
    b.step("evals", "Run the Linux evals in a gnome test session (--dry-run [--solve] without claude -p)").dependOn(&run.step);
    for ([_]*std.Build.Module{ root, ctx, tasks }) |m|
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m, .filters = filters })).step);
}

/// tools/linux-session, built for the host and installed as
/// zig-out/bin/linux-session (`start`, `exec <id>`, `stop <id>` for the
/// evals), its `session` step, and its tests in `zig build test`.
fn addLinuxSession(b: *std.Build, server: *std.Build.Step.Compile, test_step: *std.Build.Step, filters: []const []const u8) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .root_source_file = b.path("tools/linux-session/main.zig"), .target = b.graph.host, .optimize = .Debug });
    const tool = b.addExecutable(.{ .name = "linux-session", .root_module = mod });
    b.installArtifact(tool);
    // The agent of the kde-vm bench, run in the VM's Plasma session (US-129).
    const agent = b.addExecutable(.{ .name = "vm-agent", .root_module = b.createModule(.{ .root_source_file = b.path("tools/linux-session/vm_agent.zig"), .target = b.graph.host, .optimize = .Debug }) });
    const run = b.addRunArtifact(tool);
    run.setCwd(b.path("."));
    run.addArg("--vm-agent");
    run.addArtifactArg(agent);
    run.addArgs(&.{ "--log-dir", ".zig-cache/linux-session", "--server" });
    run.addArtifactArg(server);
    run.addPassthruArgs();
    run.has_side_effects = true;
    run.stdio = .inherit;
    b.step("session", "Run a command or neo-compute in a headless session isolated from the real one").dependOn(&run.step);
    // `zig build vm-image -- kde`: the kde-vm bench's base image (US-129).
    const image = b.addRunArtifact(tool);
    image.setCwd(b.path("."));
    image.addArgs(&.{ "--log-dir", ".zig-cache/linux-session", "vm-image" });
    image.addPassthruArgs();
    image.has_side_effects = true;
    image.stdio = .inherit;
    b.step("vm-image", "Build the base image of the kde-vm bench (downloads the pinned Fedora Cloud image once)").dependOn(&image.step);

    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod, .filters = filters })).step);
    // The launcher against real sessions: witness, start timeout, socket
    // path, missing compositor, start/exec/stop.
    const opts = b.addOptions();
    opts.addOptionPath("linux_session_exe", tool.getEmittedBin());
    const session_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/linux-session/session_test.zig"), .target = b.graph.host, .optimize = .Debug }),
        .filters = filters,
    });
    session_tests.root_module.addOptions("test_options", opts);
    const session_run = b.addRunArtifact(session_tests);
    session_run.setCwd(b.path("."));
    session_run.has_side_effects = true;
    test_step.dependOn(&session_run.step);
    return tool;
}
