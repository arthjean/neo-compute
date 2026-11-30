//! The `kde-vm` bench (US-129, decision 0014 "Amendement du 2026-11-30 :
//! source physique exacte sous KDE"): a complete Plasma 6.8 session in a
//! local QEMU/KVM VM, so that the KDE backend is proven on a real desktop
//! and its physical input is physical for the guest.
//!
//! - `vm-image kde` builds the base image once. It downloads the pinned
//!   Fedora KDE Plasma Live image and the pinned Fedora Cloud image, both
//!   checked by SHA-256 before any use: the only network step of the
//!   bench. A builder VM of the Cloud image, without any network, copies
//!   the Live image's system onto the base disk and configures it for the
//!   bench (`vm/install.sh`, through cloud-init), then writes its kernel
//!   and an initramfs for a disk to an export disk. The image is kept only
//!   when it carries KWin 6.8.x, as
//!   `$XDG_CACHE_HOME/neo-compute/vm/kde-<key>.{qcow2,vmlinuz,initramfs}`;
//!   the key hashes both images and the install files: a changed file asks
//!   for a new image.
//! - `kde-vm exec -- <command>` boots a throwaway overlay of it without any
//!   network interface, mounts the repository read-only (virtiofs), passes
//!   the bench's settings through fw_cfg, waits for Plasma, runs the
//!   command through the agent in the session (`vm_agent.zig`, vsock) on
//!   the caller's standard streams, then stops the VM and removes the
//!   overlay. The witness compares the host's session before and after.
//! - The guest's `physical.Hand` asks for gestures on a vsock port of the
//!   launcher, which sends them through QMP `input-send-event` to the VM's
//!   virtio tablet, mouse and keyboard: evdev devices for the guest.

const std = @import("std");
const linux = std.os.linux;
const proc = @import("proc.zig");
const vsock = @import("vsock.zig");
const witness = @import("witness.zig");
const session = @import("session.zig");
const Allocator = std.mem.Allocator;

/// A pinned download: its SHA-256 comes from Fedora's CHECKSUM file of
/// the release, whose signature by the Fedora 45 key was checked when it
/// was pinned.
pub const Pinned = struct { name: []const u8, url: []const u8, sha256: *const [64]u8 };

/// The builder VM's system.
pub const cloud: Pinned = .{
    .name = "Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2",
    .url = "https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2",
    .sha256 = "50bdc5e70f6a24f540932d15411c1c6ae9fcfa40fb990d876d83c5cc823b2ad0",
};

/// The Plasma session's system.
pub const plasma: Pinned = .{
    .name = "Fedora-KDE-Desktop-Live-45-1.4.x86_64.iso",
    .url = "https://download.fedoraproject.org/pub/fedora/linux/releases/45/KDE/x86_64/iso/Fedora-KDE-Desktop-Live-45-1.4.x86_64.iso",
    .sha256 = "79703d9f3b21a4f7873f2874ec129d6511cb00a08532d8f9b36daacaa96e97a5",
};

/// The files the builder installs the base image with, relative to the
/// repository: all under `/root/nc` in the builder.
const provision_files = [_]struct { src: []const u8, mode: []const u8 }{
    .{ .src = "tools/linux-session/vm/install.sh", .mode = "0755" },
    .{ .src = "tools/linux-session/vm/nc-boot.sh", .mode = "0755" },
    .{ .src = "tools/linux-session/vm/nc-boot.service", .mode = "0644" },
    .{ .src = "tools/linux-session/vm/nc-agent.service", .mode = "0644" },
    .{ .src = "tools/udev/70-neo-compute-pointers.rules", .mode = "0644" },
};

/// The kernel command line of the runs: the base disk's root.
const kernel_args = "root=LABEL=ncroot rw rootflags=compress=zstd:1 console=ttyS0 quiet";

pub const width = 1280;
pub const height = 800;
const memory_mb = 6144;
const virtiofsd = "/usr/libexec/virtiofsd";
/// The session is ready within this of its boot (US-129: 60 s), with a
/// margin for a loaded host before the run gives up.
const ready_budget_ms = 60_000;

pub const Options = struct {
    log_root: []const u8,
    /// The agent binary to run in the VM.
    agent: ?[]const u8 = null,
    start_timeout_ms: u32 = 120_000,
};

fn say(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("linux-session : " ++ fmt ++ "\n", args);
}

pub fn cacheDir(a: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("XDG_CACHE_HOME")) |c| return std.fmt.allocPrint(a, "{s}/neo-compute/vm", .{c});
    if (env.get("HOME")) |h| return std.fmt.allocPrint(a, "{s}/.cache/neo-compute/vm", .{h});
    return error.NoCacheDir;
}

fn mkdirs(a: Allocator, path: []const u8) !void {
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            const z = try a.dupeSentinel(u8, path[0..i], 0);
            const rc = linux.mkdir(z, 0o755);
            if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) return error.MkdirFailed;
        }
    }
}

fn exists(a: Allocator, path: []const u8) bool {
    const z = a.dupeSentinel(u8, path, 0) catch return false;
    return linux.errno(linux.access(z, linux.F_OK)) == .SUCCESS;
}

/// Runs `argv` to its end, its output to `log` (or inherited); its code.
fn runWait(io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8, log: ?std.Io.File, timeout_ms: u64, abort: *const std.atomic.Value(bool)) !u8 {
    const out: proc.Stdio = if (log) |f| .{ .file = f } else .inherit;
    const pid = try proc.spawn(io, argv, env, null, .ignore, out, out);
    const until = nowMs() + timeout_ms;
    while (true) {
        var status: i32 = 0;
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        if (linux.errno(rc) == .SUCCESS and rc == pid) return proc.exitCode(@bitCast(status));
        if (nowMs() > until or abort.load(.acquire)) {
            _ = linux.kill(pid, .KILL);
            _ = linux.waitpid(pid, &status, 0);
            return error.Timeout;
        }
        sleepMs(100);
    }
}

fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

fn sleepMs(ms: u64) void {
    var ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = linux.nanosleep(&ts, null);
}

fn sha256File(a: Allocator, path: []const u8) ![64]u8 {
    const z = try a.dupeSentinel(u8, path, 0);
    const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    const buf = try a.alloc(u8, 1 << 20);
    defer a.free(buf);
    while (true) {
        const n = linux.read(fd, buf.ptr, buf.len);
        if (linux.errno(n) != .SUCCESS) return error.ReadFailed;
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

/// The cloud-init configuration of the provisioning, from the repository's
/// files (`provision_files`).
pub fn userData(a: Allocator, repo: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a,
        \\#cloud-config
        \\users:
        \\  - name: nc
        \\    uid: 1000
        \\    lock_passwd: true
        \\    shell: /bin/bash
        \\ssh_pwauth: false
        \\write_files:
        \\
    );
    const enc = std.base64.standard.Encoder;
    for (provision_files) |f| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ repo, f.src });
        const bytes = try proc.readAll(a, path, 1 << 20);
        const b64 = try a.alloc(u8, enc.calcSize(bytes.len));
        _ = enc.encode(b64, bytes);
        try out.print(a, "  - path: /root/nc/{s}\n    permissions: '{s}'\n    encoding: b64\n    content: {s}\n", .{ std.fs.path.basename(f.src), f.mode, b64 });
    }
    try out.appendSlice(a,
        \\runcmd:
        \\  - [bash, -c, "/root/nc/install.sh > /dev/console 2>&1 || echo NC-PROVISION-FAILED > /dev/console"]
        \\power_state:
        \\  mode: poweroff
        \\  condition: true
        \\
    );
    return out.items;
}

/// `kde-<16 hex>.qcow2`: both images' hashes and the install files.
pub fn baseName(a: Allocator, user_data: []const u8) ![]const u8 {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    h.update(cloud.sha256);
    h.update(plasma.sha256);
    h.update(user_data);
    var d: [32]u8 = undefined;
    h.final(&d);
    const hex = std.fmt.bytesToHex(d, .lower);
    return std.fmt.allocPrint(a, "kde-{s}.qcow2", .{hex[0..16]});
}

/// Downloads `p` into `dir` unless a file of its hash is there; false
/// once said why.
fn fetch(a: Allocator, io: std.Io, env: *const std.process.Environ.Map, dir: []const u8, p: Pinned, abort: *const std.atomic.Value(bool)) !bool {
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, p.name });
    if (exists(a, path) and std.mem.eql(u8, &(try sha256File(a, path)), p.sha256)) return true;
    say("téléchargement de {s} (SHA-256 épinglé)", .{p.url});
    const part = try std.fmt.allocPrint(a, "{s}.part", .{path});
    const code = runWait(io, env, &.{ "curl", "-sSL", "--fail", "-o", part, p.url }, null, 3_600_000, abort) catch |e| {
        say("téléchargement interrompu ({t})", .{e});
        return false;
    };
    if (code != 0) {
        say("téléchargement refusé (curl {d})", .{code});
        return false;
    }
    const got = try sha256File(a, part);
    if (!std.mem.eql(u8, &got, p.sha256)) {
        _ = linux.unlink(try a.dupeSentinel(u8, part, 0));
        say("SHA-256 de {s} : {s}, {s} attendu : image refusée", .{ p.name, &got, p.sha256 });
        return false;
    }
    _ = linux.rename(try a.dupeSentinel(u8, part, 0), try a.dupeSentinel(u8, path, 0));
    return true;
}

/// `zig build vm-image -- kde`.
pub fn buildImage(a: Allocator, io: std.Io, env: *const std.process.Environ.Map, repo: []const u8, abort: *const std.atomic.Value(bool)) !u8 {
    for ([_][]const u8{ "curl", "genisoimage", "qemu-img", "qemu-system-x86_64", "tar" }) |name| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (proc.which(&buf, env.get("PATH") orelse "", name) == null) {
            say("{s} absent : le banc kde-vm ne peut pas construire son image", .{name});
            return 77;
        }
    }
    const dir = try cacheDir(a, env);
    try mkdirs(a, dir);
    const ud = try userData(a, repo);
    const base_name = try baseName(a, ud);
    const base = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, base_name });
    const stem = base[0 .. base.len - ".qcow2".len];
    if (exists(a, base)) {
        say("image de base à jour : {s}", .{base});
        return 0;
    }
    if (!try fetch(a, io, env, dir, cloud, abort)) return 2;
    if (!try fetch(a, io, env, dir, plasma, abort)) return 2;
    const work = try std.fmt.allocPrint(a, "{s}/build-{d}", .{ dir, linux.getpid() });
    defer removeTree(a, io, work);
    try mkdirs(a, try std.fmt.allocPrint(a, "{s}/seed", .{work}));
    try writeFile(a, try std.fmt.allocPrint(a, "{s}/seed/user-data", .{work}), ud);
    try writeFile(a, try std.fmt.allocPrint(a, "{s}/seed/meta-data", .{work}), "instance-id: nc-kde-vm-builder\nlocal-hostname: nc-kde-vm-builder\n");
    const seed = try std.fmt.allocPrint(a, "{s}/seed.iso", .{work});
    const builder = try std.fmt.allocPrint(a, "{s}/builder.qcow2", .{work});
    const target = try std.fmt.allocPrint(a, "{s}/target.qcow2", .{work});
    const export_disk = try std.fmt.allocPrint(a, "{s}/export.raw", .{work});
    const console = try std.fmt.allocPrint(a, "{s}/install.log", .{dir});
    if (try runWait(io, env, &.{ "genisoimage", "-quiet", "-output", seed, "-volid", "cidata", "-joliet", "-rock", try std.fmt.allocPrint(a, "{s}/seed/user-data", .{work}), try std.fmt.allocPrint(a, "{s}/seed/meta-data", .{work}) }, null, 60_000, abort) != 0) return 2;
    if (try runWait(io, env, &.{ "qemu-img", "create", "-q", "-f", "qcow2", "-b", try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, cloud.name }), "-F", "qcow2", builder, "20G" }, null, 60_000, abort) != 0) return 2;
    if (try runWait(io, env, &.{ "qemu-img", "create", "-q", "-f", "qcow2", target, "30G" }, null, 60_000, abort) != 0) return 2;
    if (try runWait(io, env, &.{ "qemu-img", "create", "-q", "-f", "raw", export_disk, "512M" }, null, 60_000, abort) != 0) return 2;
    say("installation de l'image (Plasma de l'image Live, VM de construction sans réseau) : journal {s}", .{console});
    const code = runWait(io, env, &.{
        "qemu-system-x86_64",                           "-machine",                                                                        "q35,accel=kvm", "-cpu",                                                                          "host",    "-smp",                                                                                                   "4",       "-m",
        try std.fmt.allocPrint(a, "{d}", .{memory_mb}), "-display",                                                                        "none",          "-nodefaults",                                                                   "-serial", try std.fmt.allocPrint(a, "file:{s}", .{console}),                                                        "-drive",  try std.fmt.allocPrint(a, "file={s},if=none,id=ncbuilder,format=qcow2", .{builder}),
        "-device",                                      "virtio-blk-pci,drive=ncbuilder,bootindex=0",                                      "-drive",        try std.fmt.allocPrint(a, "file={s},if=virtio,format=raw,readonly=on", .{seed}), "-drive",  try std.fmt.allocPrint(a, "file={s}/{s},if=none,id=nciso,format=raw,readonly=on", .{ dir, plasma.name }), "-device", "virtio-blk-pci,drive=nciso,serial=nciso",
        "-drive",                                       try std.fmt.allocPrint(a, "file={s},if=none,id=nctarget,format=qcow2", .{target}), "-device",       "virtio-blk-pci,drive=nctarget,serial=nctarget",                                 "-drive",  try std.fmt.allocPrint(a, "file={s},if=none,id=ncexport,format=raw", .{export_disk}),                     "-device", "virtio-blk-pci,drive=ncexport,serial=ncexport",
        "-nic",                                         "none",
    }, null, 3_600_000, abort) catch |e| {
        say("installation interrompue ({t}) : journal {s}", .{ e, console });
        return 2;
    };
    if (code != 0) {
        say("QEMU a échoué ({d}) : journal {s}", .{ code, console });
        return 2;
    }
    const log = try proc.readAll(a, console, 64 << 20);
    if (std.mem.indexOf(u8, log, "NC-PROVISION-DONE") == null) {
        say("installation échouée : journal {s}", .{console});
        return 2;
    }
    const version = versionOf(log) orelse "?";
    if (!std.mem.startsWith(u8, version, "6.8.")) {
        say("l'image porte KWin {s}, 6.8.x attendu : image refusée", .{version});
        return 2;
    }
    if (try runWait(io, env, &.{ "tar", "-xf", export_disk, "-C", work, "vmlinuz", "initramfs.img" }, null, 60_000, abort) != 0) {
        say("noyau et initramfs absents du disque d'export : journal {s}", .{console});
        return 2;
    }
    const part = try std.fmt.allocPrint(a, "{s}.part", .{base});
    if (try runWait(io, env, &.{ "qemu-img", "convert", "-O", "qcow2", target, part }, null, 1_800_000, abort) != 0) return 2;
    for ([_][2][]const u8{ .{ "vmlinuz", "vmlinuz" }, .{ "initramfs.img", "initramfs" } }) |f| {
        const from = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ work, f[0] }, 0);
        const to = try std.fmt.allocPrintSentinel(a, "{s}.{s}", .{ stem, f[1] }, 0);
        if (linux.errno(linux.rename(from, to)) != .SUCCESS) return 2;
    }
    _ = linux.rename(try a.dupeSentinel(u8, part, 0), try a.dupeSentinel(u8, base, 0));
    // One base image at a time.
    const keep = std.fs.path.basename(stem);
    var d = std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (std.mem.startsWith(u8, e.name, "kde-") and !std.mem.startsWith(u8, e.name, keep))
            _ = linux.unlink(try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, e.name }, 0));
    }
    say("image de base prête : {s} (KWin {s})", .{ base, version });
    return 0;
}

pub fn versionOf(log: []const u8) ?[]const u8 {
    const key = "NC-KWIN-VERSION ";
    var at: usize = 0;
    var found: ?[]const u8 = null;
    while (std.mem.indexOfPos(u8, log, at, key)) |i| {
        const s = i + key.len;
        var e = s;
        while (e < log.len and (std.ascii.isDigit(log[e]) or log[e] == '.')) e += 1;
        // The shell's trace quotes the command first: keep a version.
        if (e > s) found = log[s..e];
        at = e;
    }
    return found;
}

fn writeFile(a: Allocator, path: []const u8, bytes: []const u8) !void {
    const z = try a.dupeSentinel(u8, path, 0);
    const rc = linux.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    try vsock.writeAll(fd, bytes);
}

fn removeTree(a: Allocator, io: std.Io, path: []const u8) void {
    _ = a;
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
}

// ---------------------------------------------------------------- runs

/// The child processes of one run, stopped in reverse order.
const Run = struct {
    a: Allocator,
    io: std.Io,
    rt: []const u8,
    log_dir: []const u8,
    overlay: []const u8 = "",
    qemu: i32 = 0,
    fsd: [2]i32 = .{ 0, 0 },
    qmp: i32 = -1,
    hand_listen: i32 = -1,
    hand_port: u32 = 0,
    cid: u32 = 0,

    fn stop(r: *Run) void {
        if (r.qmp >= 0) {
            qmpCommand(r.qmp, "{\"execute\":\"quit\"}") catch {};
            _ = linux.close(r.qmp);
            r.qmp = -1;
        }
        if (r.qemu > 0) killWait(r.qemu, 3000);
        for (r.fsd) |p| if (p > 0) killWait(p, 1000);
        if (r.hand_listen >= 0) _ = linux.close(r.hand_listen);
        if (r.overlay.len > 0) _ = linux.unlink(r.a.dupeSentinel(u8, r.overlay, 0) catch return);
        removeTree(r.a, r.io, r.rt);
    }
};

fn killWait(pid: i32, ms: u64) void {
    var status: i32 = 0;
    const until = nowMs() + ms;
    _ = linux.kill(pid, .TERM);
    while (nowMs() < until) {
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        if (linux.errno(rc) != .SUCCESS or rc == pid) return;
        sleepMs(20);
    }
    _ = linux.kill(pid, .KILL);
    _ = linux.waitpid(pid, &status, 0);
}

fn randomId(buf: *[6]u8) void {
    const chars = "abcdefghijklmnopqrstuvwxyz0123456789";
    var seed: [8]u8 = undefined;
    _ = linux.getrandom(&seed, seed.len, 0);
    var prng: std.Random.DefaultPrng = .init(std.mem.readInt(u64, &seed, .little));
    for (buf) |*c| c.* = chars[prng.random().uintLessThan(usize, chars.len)];
}

/// The base image of the current install files, with its kernel and
/// initramfs beside it, or null.
pub fn currentBase(a: Allocator, env: *const std.process.Environ.Map, repo: []const u8) !?[]const u8 {
    const ud = try userData(a, repo);
    const base = try std.fmt.allocPrint(a, "{s}/{s}", .{ try cacheDir(a, env), try baseName(a, ud) });
    const stem = base[0 .. base.len - ".qcow2".len];
    for ([_][]const u8{ base, try std.fmt.allocPrint(a, "{s}.vmlinuz", .{stem}), try std.fmt.allocPrint(a, "{s}.initramfs", .{stem}) }) |f| if (!exists(a, f)) return null;
    return base;
}

/// `kde-vm exec -- <argv>`: the command's code, 2 when the VM does not
/// start, 3 when the witness found a difference, 77 when a piece is
/// missing.
pub fn oneShot(a: Allocator, io: std.Io, env: *const std.process.Environ.Map, opts: Options, argv: []const []const u8, abort: *const std.atomic.Value(bool), signal_fd: i32, takeSignal: *const fn () u32) !u8 {
    const repo = try std.process.currentPathAlloc(io, a);
    for ([_][]const u8{ "/dev/kvm", "/dev/vhost-vsock", virtiofsd }) |p| if (!exists(a, p)) {
        say("{s} absent : banc kde-vm indisponible", .{p});
        return 77;
    };
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const qemu_bin = proc.which(&path_buf, env.get("PATH") orelse "", "qemu-system-x86_64") orelse {
        say("qemu-system-x86_64 absent : banc kde-vm indisponible", .{});
        return 77;
    };
    const qemu_path = try a.dupe(u8, qemu_bin);
    const agent = opts.agent orelse {
        say("--vm-agent <binaire> est requis (zig build session le passe)", .{});
        return 2;
    };
    const base = (try currentBase(a, env, repo)) orelse {
        say("image de base du banc kde-vm absente ou périmée : lance zig build vm-image -- kde", .{});
        return 77;
    };

    var id: [6]u8 = undefined;
    randomId(&id);
    const uid = linux.getuid();
    const run_user = try std.fmt.allocPrint(a, "/run/user/{d}", .{uid});
    // The runs of launchers that died: their folder, then their overlay.
    session.sweepStale(a, io, run_user, run_user);
    sweepOverlays(a, io, env, run_user);
    const rt = try std.fmt.allocPrint(a, "{s}/nc-{s}", .{ run_user, &id });
    if (linux.errno(linux.mkdir(try a.dupeSentinel(u8, rt, 0), 0o700)) != .SUCCESS) return error.MkdirFailed;
    // As a session's: the next launcher sweeps a run whose launcher died.
    try mkdirs(a, try std.fmt.allocPrint(a, "{s}/nc", .{rt}));
    try writeFile(a, try std.fmt.allocPrint(a, "{s}/nc/launcher.pid", .{rt}), try std.fmt.allocPrint(a, "{d}\n", .{linux.getpid()}));
    const log_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ opts.log_root, &id });
    try mkdirs(a, log_dir);
    try mkdirs(a, try std.fmt.allocPrint(a, "{s}/agent", .{rt}));

    const real: witness.Real = .{ .uid = uid, .home = env.get("HOME") orelse "", .runtime = env.get("XDG_RUNTIME_DIR") orelse run_user, .run_user = run_user };
    const before = try witness.snapshot(a, io, real);
    var watch: witness.Watch = .init(real);
    defer watch.deinit();
    var differences: std.ArrayList([]const u8) = .empty;
    var notes: std.ArrayList([]const u8) = .empty;
    var pids: witness.SessionPids = .empty;
    var reported: witness.SessionPids = .empty;

    var r: Run = .{ .a = a, .io = io, .rt = rt, .log_dir = log_dir };
    const code = runIn(&r, a, io, env, opts, argv, repo, base, agent, qemu_path, abort, signal_fd, takeSignal, &pids) catch |e| blk: {
        say("kde-vm : {t}", .{e});
        break :blk @as(u8, 2);
    };
    // The VM's processes are the launcher's: the witness counts them as the
    // session's until they are gone.
    for ([_]i32{ r.qemu, r.fsd[0], r.fsd[1] }) |p| if (p > 0) pids.put(a, p, {}) catch {};
    witness.live(a, io, real, linux.getpid(), rt, &pids, &reported, &differences) catch {};
    r.stop();
    watch.poll(a, io, real, linux.getpid(), &differences);
    const after = try witness.snapshot(a, io, real);
    witness.compare(a, io, real, before, after, &pids, &watch, &differences, &notes) catch {};
    for (notes.items) |n| say("note du témoin : {s}", .{n});
    if (differences.items.len > 0) {
        say("le témoin a relevé {d} différence(s) de la session réelle :", .{differences.items.len});
        for (differences.items) |d| std.debug.print("  - {s}\n", .{d});
        return 3;
    }
    return code;
}

/// Overlays whose run folder is gone: their launcher died (SIGKILL, a
/// panic) and QEMU with it (`exit-with-parent`).
fn sweepOverlays(a: Allocator, io: std.Io, env: *const std.process.Environ.Map, run_user: []const u8) void {
    const dir = cacheDir(a, env) catch return;
    var d = std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, "run-nc-") or !std.mem.endsWith(u8, e.name, ".qcow2")) continue;
        const id = e.name["run-".len .. e.name.len - ".qcow2".len];
        const rt = std.fmt.allocPrint(a, "{s}/{s}", .{ run_user, id }) catch continue;
        if (exists(a, rt)) continue;
        say("overlay d'un lanceur mort retiré : {s}", .{e.name});
        _ = linux.unlink(std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, e.name }, 0) catch continue);
    }
}

fn spawnLogged(io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8, log_path: []const u8) !i32 {
    const f = try std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true });
    defer f.close(io);
    return proc.spawn(io, argv, env, null, .ignore, .{ .file = f }, .{ .file = f });
}

fn waitPath(a: Allocator, path: []const u8, ms: u64) bool {
    const until = nowMs() + ms;
    while (nowMs() < until) {
        if (exists(a, path)) return true;
        sleepMs(20);
    }
    return false;
}

fn runIn(r: *Run, a: Allocator, io: std.Io, real_env: *const std.process.Environ.Map, opts: Options, argv: []const []const u8, repo: []const u8, base: []const u8, agent: []const u8, qemu_bin: []const u8, abort: *const std.atomic.Value(bool), signal_fd: i32, takeSignal: *const fn () u32, pids: *witness.SessionPids) !u8 {
    const t0 = nowMs();
    // The VM's processes see none of the user's environment: PATH alone,
    // and the run's folder as HOME and runtime folder (the witness).
    var vm_env: std.process.Environ.Map = .init(a);
    try vm_env.put("PATH", real_env.get("PATH") orelse "/usr/bin:/bin");
    try vm_env.put("HOME", r.rt);
    try vm_env.put("XDG_RUNTIME_DIR", r.rt);
    const env = &vm_env;
    // The agent, in a folder of its own shared read-only.
    const agent_dst = try std.fmt.allocPrint(a, "{s}/agent/vm-agent", .{r.rt});
    try writeFile(a, agent_dst, try proc.readAll(a, agent, 64 << 20));
    _ = linux.chmod(try a.dupeSentinel(u8, agent_dst, 0), 0o755);

    r.overlay = try std.fmt.allocPrint(a, "{s}/run-{s}.qcow2", .{ try cacheDir(a, real_env), std.fs.path.basename(r.rt) });
    if (try runWait(io, env, &.{ "qemu-img", "create", "-q", "-f", "qcow2", "-b", base, "-F", "qcow2", r.overlay }, null, 60_000, abort) != 0) return error.OverlayFailed;

    const shares = [2]struct { tag: []const u8, dir: []const u8 }{ .{ .tag = "ncrepo", .dir = repo }, .{ .tag = "ncagent", .dir = try std.fmt.allocPrint(a, "{s}/agent", .{r.rt}) } };
    var socks: [2][]const u8 = undefined;
    for (shares, 0..) |s, i| {
        socks[i] = try std.fmt.allocPrint(a, "{s}/fs-{s}.sock", .{ r.rt, s.tag });
        r.fsd[i] = try spawnLogged(io, env, &.{ virtiofsd, "--shared-dir", s.dir, "--socket-path", socks[i], "--sandbox", "none", "--readonly" }, try std.fmt.allocPrint(a, "{s}/virtiofsd-{s}.log", .{ r.log_dir, s.tag }));
        try pids.put(a, r.fsd[i], {});
        if (!waitPath(a, socks[i], 5000)) return error.VirtiofsdFailed;
    }

    // The hand's port, on the host's side of vsock.
    var seed: [8]u8 = undefined;
    _ = linux.getrandom(&seed, seed.len, 0);
    var prng: std.Random.DefaultPrng = .init(std.mem.readInt(u64, &seed, .little));
    const rnd = prng.random();
    for (0..20) |_| {
        const port = rnd.intRangeAtMost(u32, 20000, 60000);
        r.hand_listen = vsock.listen(port) catch continue;
        r.hand_port = port;
        break;
    }
    if (r.hand_listen < 0) return error.HandPortFailed;

    const qmp_path = try std.fmt.allocPrint(a, "{s}/qmp.sock", .{r.rt});
    const console = try std.fmt.allocPrint(a, "{s}/console.log", .{r.log_dir});
    var started = false;
    for (0..5) |_| {
        r.cid = rnd.intRangeAtMost(u32, 1000, 1 << 20);
        const q = [_][]const u8{
            qemu_bin,                                       "-machine",                                                                              "q35,accel=kvm,i8042=off,vmport=off",                                                      "-cpu",                                                                          "host",            "-smp",                                                                            "4",       "-m",
            try std.fmt.allocPrint(a, "{d}", .{memory_mb}), "-object",                                                                               try std.fmt.allocPrint(a, "memory-backend-memfd,id=mem,size={d}M,share=on", .{memory_mb}), "-numa",                                                                         "node,memdev=mem", "-display",                                                                        "none",    "-nodefaults",
            "-device",                                      try std.fmt.allocPrint(a, "virtio-vga,id=video0,xres={d},yres={d}", .{ width, height }), "-serial",                                                                                 try std.fmt.allocPrint(a, "file:{s}", .{console}),                               "-drive",          try std.fmt.allocPrint(a, "file={s},if=virtio", .{r.overlay}),                     "-device", try std.fmt.allocPrint(a, "vhost-vsock-pci,guest-cid={d}", .{r.cid}),
            "-chardev",                                     try std.fmt.allocPrint(a, "socket,id=fs0,path={s}", .{socks[0]}),                        "-device",                                                                                 "vhost-user-fs-pci,chardev=fs0,tag=ncrepo",                                      "-chardev",        try std.fmt.allocPrint(a, "socket,id=fs1,path={s}", .{socks[1]}),                  "-device", "vhost-user-fs-pci,chardev=fs1,tag=ncagent",
            "-device",                                      "virtio-tablet-pci,id=tablet,display=video0",                                            "-device",                                                                                 "virtio-mouse-pci,id=mouse,display=video0",                                      "-device",         "virtio-keyboard-pci,id=kbd,display=video0",                                       "-qmp",    try std.fmt.allocPrint(a, "unix:{s},server=on,wait=off", .{qmp_path}),
            "-fw_cfg",                                      "name=opt/nc/bench,string=kde-vm",                                                       "-fw_cfg",                                                                                 try std.fmt.allocPrint(a, "name=opt/nc/hand,string={d}", .{r.hand_port}),        "-fw_cfg",         try std.fmt.allocPrint(a, "name=opt/nc/repo,string={s}", .{repo}),                 "-nic",    "none",
            // A launcher killed takes its VM with it; virtiofsd ends with
            // QEMU's connection.
            "-run-with",                                    "exit-with-parent=on",
            // The base image's own kernel, booted directly.
                                                                              "-kernel",                                                                                 try std.fmt.allocPrint(a, "{s}.vmlinuz", .{base[0 .. base.len - ".qcow2".len]}), "-initrd",         try std.fmt.allocPrint(a, "{s}.initramfs", .{base[0 .. base.len - ".qcow2".len]}), "-append", kernel_args,
        };
        r.qemu = try spawnLogged(io, env, &q, try std.fmt.allocPrint(a, "{s}/qemu.log", .{r.log_dir}));
        try pids.put(a, r.qemu, {});
        // A CID in use fails at once.
        sleepMs(500);
        var status: i32 = 0;
        const rc = linux.waitpid(r.qemu, &status, linux.W.NOHANG);
        if (linux.errno(rc) == .SUCCESS and rc == r.qemu) {
            r.qemu = 0;
            continue;
        }
        started = true;
        break;
    }
    if (!started) {
        say("QEMU ne démarre pas : journal {s}/qemu.log", .{r.log_dir});
        return error.QemuFailed;
    }
    if (!waitPath(a, qmp_path, 5000)) return error.QmpFailed;
    r.qmp = try qmpOpen(a, qmp_path);

    // The agent answers once the Plasma session runs it; Plasma is ready
    // once its shell owns its name.
    const until = t0 + opts.start_timeout_ms;
    var probe: i32 = -1;
    while (probe < 0) {
        if (nowMs() > until or abort.load(.acquire)) {
            say("la session Plasma de la VM n'a pas démarré dans le délai : journal {s}", .{console});
            return 2;
        }
        probe = vsock.connect(r.cid, vsock.agent_port) catch -1;
        if (probe < 0) sleepMs(200);
    }
    _ = linux.close(probe);
    const wait_shell = [_][]const u8{ "sh", "-c", "for i in $(seq 1 600); do busctl --user status org.kde.plasmashell >/dev/null 2>&1 && busctl --user status org.kde.KWin >/dev/null 2>&1 && exit 0; sleep 0.1; done; exit 1" };
    if (try command(r, a, &wait_shell, repo, &.{}, false, signal_fd, takeSignal) != 0) {
        say("Plasma ne s'est pas annoncé dans la VM", .{});
        return 2;
    }
    const ready_ms = nowMs() - t0;
    say("kde-vm prête en {d:.1} s (budget {d} s) : KWin, plasmashell et l'agent répondent", .{ @as(f64, @floatFromInt(ready_ms)) / 1000, ready_budget_ms / 1000 });
    if (ready_ms > ready_budget_ms) say("kde-vm : démarrage au-delà du budget de {d} s", .{ready_budget_ms / 1000});
    const id = std.fs.path.basename(r.rt)["nc-".len..];
    return command(r, a, argv, repo, &.{ .{ "NC_SESSION", "kde-vm" }, .{ "NC_SESSION_ID", id } }, true, signal_fd, takeSignal);
}

/// Runs `argv` in the VM through the agent; with `streams`, on the
/// caller's standard streams, else silently. Serves the hand meanwhile.
fn command(r: *Run, a: Allocator, argv: []const []const u8, cwd: []const u8, env: []const [2][]const u8, streams: bool, signal_fd: i32, takeSignal: *const fn () u32) !u8 {
    const fd = try vsock.connect(r.cid, vsock.agent_port);
    defer _ = linux.close(fd);
    try vsock.sendFrame(fd, 'r', try vsock.encodeRequest(a, cwd, argv, env));
    if (!streams) try vsock.sendFrame(fd, 'c', "");
    const buf = try a.alloc(u8, vsock.max_frame);
    defer a.free(buf);
    var stdin_open = streams;
    var hands: std.ArrayList(Hand) = .empty;
    defer for (hands.items) |h| {
        _ = linux.close(h.fd);
    };
    var in_buf: [64 * 1024]u8 = undefined;
    while (true) {
        var pfd: std.ArrayList(linux.pollfd) = .empty;
        try pfd.append(a, .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 });
        try pfd.append(a, .{ .fd = if (stdin_open) 0 else -1, .events = linux.POLL.IN, .revents = 0 });
        try pfd.append(a, .{ .fd = signal_fd, .events = linux.POLL.IN, .revents = 0 });
        try pfd.append(a, .{ .fd = r.hand_listen, .events = linux.POLL.IN, .revents = 0 });
        for (hands.items) |h| try pfd.append(a, .{ .fd = h.fd, .events = linux.POLL.IN, .revents = 0 });
        _ = linux.poll(pfd.items.ptr, pfd.items.len, 500);
        if (pfd.items[2].revents != 0) {
            const sig = takeSignal();
            if (sig != 0) vsock.sendFrame(fd, 's', &.{@intCast(sig)}) catch {};
        }
        if (pfd.items[1].revents != 0) {
            const n = linux.read(0, &in_buf, in_buf.len);
            if (linux.errno(n) != .SUCCESS or n == 0) {
                stdin_open = false;
                vsock.sendFrame(fd, 'c', "") catch {};
            } else vsock.sendFrame(fd, 'i', in_buf[0..n]) catch {};
        }
        // The hands polled, before any new one is appended.
        var hi: usize = pfd.items.len - 4;
        while (hi > 0) {
            hi -= 1;
            if (pfd.items[4 + hi].revents == 0) continue;
            if (!serveHand(r, &hands.items[hi])) {
                _ = linux.close(hands.items[hi].fd);
                _ = hands.swapRemove(hi);
            }
        }
        if (pfd.items[3].revents != 0) {
            var peer: u32 = 0;
            if (vsock.accept(r.hand_listen, &peer)) |h| {
                if (peer == r.cid) try hands.append(a, .{ .fd = h }) else _ = linux.close(h);
            }
        }
        if (pfd.items[0].revents != 0) {
            const f = vsock.recvFrame(fd, buf) catch return error.AgentLost;
            switch (f.kind) {
                'o' => if (streams) vsock.writeAll(1, f.payload) catch {},
                'e' => if (streams) vsock.writeAll(2, f.payload) catch {},
                'x' => return @intCast(@min(255, std.mem.readInt(u32, f.payload[0..4], .little))),
                else => {},
            }
        }
    }
}

// ---------------------------------------------------------------- hand

const Hand = struct {
    fd: i32,
    buf: [512]u8 = undefined,
    len: usize = 0,
};

/// Reads the guest's requests, one per line, and answers each:
/// `move X Y` (logical pixels of the 1280x800 display), `button CODE 0|1`,
/// `key CODE 0|1` (evdev codes), `rel DX DY`.
fn serveHand(r: *Run, h: *Hand) bool {
    const n = linux.read(h.fd, h.buf[h.len..].ptr, h.buf.len - h.len);
    if (linux.errno(n) != .SUCCESS or n == 0) return false;
    h.len += n;
    while (std.mem.indexOfScalar(u8, h.buf[0..h.len], '\n')) |nl| {
        const line = h.buf[0..nl];
        var reply_buf: [128]u8 = undefined;
        const reply = handLine(r, line, &reply_buf);
        vsock.writeAll(h.fd, reply) catch return false;
        std.mem.copyForwards(u8, h.buf[0 .. h.len - nl - 1], h.buf[nl + 1 .. h.len]);
        h.len -= nl + 1;
    }
    if (h.len == h.buf.len) return false;
    return true;
}

fn handLine(r: *Run, line: []const u8, out: []u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const verb = it.next() orelse return "err vide\n";
    var nums: [2]i64 = .{ 0, 0 };
    for (&nums) |*v| v.* = std.fmt.parseInt(i64, it.next() orelse "0", 10) catch return "err nombre\n";
    var json_buf: [512]u8 = undefined;
    const json = qmpEvent(&json_buf, verb, nums[0], nums[1]) orelse return std.fmt.bufPrint(out, "err {s} inconnu\n", .{verb}) catch "err\n";
    qmpCommand(r.qmp, json) catch {
        const why = qmp_error[0..qmp_error_len];
        return std.fmt.bufPrint(out, "err qmp {s}\n", .{why[0..@min(why.len, out.len - 10)]}) catch "err qmp\n";
    };
    return "ok\n";
}

/// The QMP command of one gesture, or null for an unknown one.
pub fn qmpEvent(buf: []u8, verb: []const u8, x: i64, y: i64) ?[]const u8 {
    if (std.mem.eql(u8, verb, "move")) {
        // libinput maps the tablet's 0..0x7fff onto the display:
        // pixel = value * width / 0x8000; the middle of the pixel is aimed.
        const vx = @divTrunc((2 * x + 1) * 0x8000, 2 * width);
        const vy = @divTrunc((2 * y + 1) * 0x8000, 2 * height);
        return std.fmt.bufPrint(buf, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"device\":\"video0\",\"events\":[{{\"type\":\"abs\",\"data\":{{\"axis\":\"x\",\"value\":{d}}}}},{{\"type\":\"abs\",\"data\":{{\"axis\":\"y\",\"value\":{d}}}}}]}}}}", .{ std.math.clamp(vx, 0, 0x7fff), std.math.clamp(vy, 0, 0x7fff) }) catch null;
    }
    if (std.mem.eql(u8, verb, "rel")) {
        return std.fmt.bufPrint(buf, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"device\":\"video0\",\"events\":[{{\"type\":\"rel\",\"data\":{{\"axis\":\"x\",\"value\":{d}}}}},{{\"type\":\"rel\",\"data\":{{\"axis\":\"y\",\"value\":{d}}}}}]}}}}", .{ x, y }) catch null;
    }
    if (std.mem.eql(u8, verb, "button")) {
        const name: []const u8 = switch (x) {
            0x110 => "left",
            0x111 => "right",
            0x112 => "middle",
            else => return null,
        };
        return std.fmt.bufPrint(buf, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"device\":\"video0\",\"events\":[{{\"type\":\"btn\",\"data\":{{\"down\":{},\"button\":\"{s}\"}}}}]}}}}", .{ y != 0, name }) catch null;
    }
    if (std.mem.eql(u8, verb, "key")) {
        const q = qcodeOf(x) orelse return null;
        return std.fmt.bufPrint(buf, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"device\":\"video0\",\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":{},\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{ y != 0, q }) catch null;
    }
    return null;
}

/// QEMU's key names of the evdev codes the controls press.
fn qcodeOf(code: i64) ?[]const u8 {
    const letters = "qwertyuiop";
    if (code >= 16 and code <= 25) return letters[@intCast(code - 16)..][0..1];
    const mid = "asdfghjkl";
    if (code >= 30 and code <= 38) return mid[@intCast(code - 30)..][0..1];
    const low = "zxcvbnm";
    if (code >= 44 and code <= 50) return low[@intCast(code - 44)..][0..1];
    const digits = "1234567890";
    if (code >= 2 and code <= 11) return digits[@intCast(code - 2)..][0..1];
    if (code >= 59 and code <= 68) return ([_][]const u8{ "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10" })[@intCast(code - 59)];
    return switch (code) {
        1 => "esc",
        14 => "backspace",
        15 => "tab",
        28 => "ret",
        29 => "ctrl",
        41 => "grave_accent",
        42 => "shift",
        54 => "shift_r",
        56 => "alt",
        57 => "spc",
        87 => "f11",
        88 => "f12",
        97 => "ctrl_r",
        100 => "alt_r",
        103 => "up",
        105 => "left",
        106 => "right",
        108 => "down",
        125 => "meta_l",
        else => null,
    };
}

// ---------------------------------------------------------------- QMP

fn qmpOpen(a: Allocator, path: []const u8) !i32 {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    var sa: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    if (path.len >= sa.path.len) return error.NameTooLong;
    @memcpy(sa.path[0..path.len], path);
    _ = a;
    if (linux.errno(linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.ConnectFailed;
    var line: [4096]u8 = undefined;
    _ = try readLine(fd, &line); // the greeting
    try qmpCommand(fd, "{\"execute\":\"qmp_capabilities\"}");
    return fd;
}

fn readLine(fd: i32, buf: []u8) ![]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        var c: [1]u8 = undefined;
        const rc = linux.read(fd, &c, 1);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return error.Disconnected;
        if (c[0] == '\n') return buf[0..n];
        buf[n] = c[0];
        n += 1;
    }
    return error.LineTooLong;
}

/// The last QMP error, for the hand's answer.
var qmp_error: [256]u8 = undefined;
var qmp_error_len: usize = 0;

/// Sends one command and waits for its answer; events between are dropped.
fn qmpCommand(fd: i32, json: []const u8) !void {
    try vsock.writeAll(fd, json);
    try vsock.writeAll(fd, "\n");
    var buf: [8192]u8 = undefined;
    while (true) {
        const line = try readLine(fd, &buf);
        if (std.mem.indexOf(u8, line, "\"return\"") != null) return;
        if (std.mem.indexOf(u8, line, "\"error\"") != null) {
            qmp_error_len = @min(line.len, qmp_error.len);
            @memcpy(qmp_error[0..qmp_error_len], line[0..qmp_error_len]);
            return error.QmpError;
        }
    }
}

const testing = std.testing;

test "the provisioning's KWin version is read from the console, not from the shell's trace" {
    const log = "+ echo 'NC-KWIN-VERSION 6.8.3'\nNC-KWIN-VERSION 6.8.3\r\nNC-PROVISION-DONE\n";
    try testing.expectEqualStrings("6.8.3", versionOf(log).?);
    try testing.expect(versionOf("nothing") == null);
}

test "a gesture of the hand becomes one QMP command on the right device" {
    var buf: [512]u8 = undefined;
    const m = qmpEvent(&buf, "move", 0, 799).?;
    try testing.expect(std.mem.indexOf(u8, m, "\"device\":\"video0\"") != null);
    try testing.expect(std.mem.indexOf(u8, m, "\"value\":12") != null);
    try testing.expect(std.mem.indexOf(u8, m, "\"value\":32747") != null);
    const b = qmpEvent(&buf, "button", 0x110, 1).?;
    try testing.expect(std.mem.indexOf(u8, b, "\"down\":true,\"button\":\"left\"") != null);
    const k = qmpEvent(&buf, "key", 42, 0).?;
    try testing.expect(std.mem.indexOf(u8, k, "\"data\":\"shift\"") != null);
    try testing.expect(qmpEvent(&buf, "key", 500, 1) == null);
    try testing.expect(qmpEvent(&buf, "jump", 1, 1) == null);
}
