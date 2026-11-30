//! The agent of the `kde-vm` bench (US-129), run in the VM by a systemd
//! user unit of the Plasma session, so that its commands get the session's
//! environment (Wayland display, session bus, runtime folder). It listens
//! on vsock and answers the host alone (CID 2): each connection carries
//! one command (`vsock.zig`), whose output, input, signals and exit go as
//! frames. It runs nothing on its own.

const std = @import("std");
const linux = std.os.linux;
const vsock = @import("vsock.zig");

pub fn main(init: std.process.Init) !u8 {
    const listen_fd = vsock.listen(vsock.agent_port) catch |e| {
        std.debug.print("vm-agent: vsock port {d}: {t}\n", .{ vsock.agent_port, e });
        return 1;
    };
    // Handlers are children of their own: none is waited for here.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.CHLD, &ignore, null);
    std.posix.sigaction(.PIPE, &ignore, null);
    while (true) {
        var peer: u32 = 0;
        const conn = vsock.accept(listen_fd, &peer) orelse continue;
        if (peer != vsock.host_cid) {
            _ = linux.close(conn);
            continue;
        }
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) {
            _ = linux.close(conn);
            continue;
        }
        if (pid == 0) {
            _ = linux.close(listen_fd);
            const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
            std.posix.sigaction(.CHLD, &dfl, null);
            linux.exit_group(handle(std.heap.page_allocator, conn, init.environ_map));
        }
        _ = linux.close(conn);
    }
}

fn handle(gpa: std.mem.Allocator, conn: i32, own: *const std.process.Environ.Map) u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const buf = a.alloc(u8, vsock.max_frame) catch return 1;
    const first = vsock.recvFrame(conn, buf) catch return 1;
    if (first.kind != 'r') return 1;
    const req = vsock.decodeRequest(a, a.dupe(u8, first.payload) catch return 1) catch return 1;

    // The session's environment, then the request's.
    var env: std.process.Environ.Map = own.clone(a) catch return 1;
    for (req.env) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        env.put(kv[0..eq], kv[eq + 1 ..]) catch return 1;
    }
    var envp: std.ArrayList(?[*:0]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |e| envp.append(a, (std.fmt.allocPrintSentinel(a, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }, 0) catch return 1).ptr) catch return 1;
    envp.append(a, null) catch return 1;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    for (req.argv) |x| argv.append(a, (a.dupeSentinel(u8, x, 0) catch return 1).ptr) catch return 1;
    argv.append(a, null) catch return 1;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = which(&path_buf, env.get("PATH") orelse "/usr/bin:/bin", req.argv[0]) orelse {
        const msg = std.fmt.allocPrint(a, "vm-agent: {s} introuvable dans la VM\n", .{req.argv[0]}) catch "";
        vsock.sendFrame(conn, 'e', msg) catch {};
        var code: [4]u8 = undefined;
        std.mem.writeInt(u32, &code, 127, .little);
        vsock.sendFrame(conn, 'x', &code) catch {};
        return 0;
    };
    const cwd = a.dupeSentinel(u8, req.cwd, 0) catch return 1;

    var in_p: [2]i32 = undefined;
    var out_p: [2]i32 = undefined;
    var err_p: [2]i32 = undefined;
    for ([_]*[2]i32{ &in_p, &out_p, &err_p }) |p| if (linux.errno(linux.pipe2(p, .{ .CLOEXEC = true })) != .SUCCESS) return 1;
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return 1;
    if (pid == 0) {
        _ = linux.setsid();
        _ = linux.dup2(in_p[0], 0);
        _ = linux.dup2(out_p[1], 1);
        _ = linux.dup2(err_p[1], 2);
        if (cwd.len > 0) _ = linux.chdir(cwd);
        _ = linux.execve(exe, @ptrCast(argv.items.ptr), @ptrCast(envp.items.ptr));
        linux.exit_group(127);
    }
    const child: i32 = @intCast(pid);
    _ = linux.close(in_p[0]);
    _ = linux.close(out_p[1]);
    _ = linux.close(err_p[1]);
    var stdin_fd: i32 = in_p[1];
    var outs = [2]i32{ out_p[0], err_p[0] };
    var io_buf: [64 * 1024]u8 = undefined;
    while (outs[0] >= 0 or outs[1] >= 0) {
        var pfd = [3]linux.pollfd{
            .{ .fd = conn, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = outs[0], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = outs[1], .events = linux.POLL.IN, .revents = 0 },
        };
        _ = linux.poll(&pfd, 3, -1);
        if (pfd[0].revents != 0) {
            const f = vsock.recvFrame(conn, buf) catch {
                // The host went: the command goes with it.
                _ = linux.kill(-child, .KILL);
                return 0;
            };
            switch (f.kind) {
                'i' => if (stdin_fd >= 0) vsock.writeAll(stdin_fd, f.payload) catch {},
                'c' => if (stdin_fd >= 0) {
                    _ = linux.close(stdin_fd);
                    stdin_fd = -1;
                },
                's' => if (f.payload.len == 1) {
                    _ = linux.kill(child, @fromBackingInt(f.payload[0]));
                },
                else => {},
            }
        }
        for (0..2) |i| if (outs[i] >= 0 and pfd[i + 1].revents != 0) {
            const n = linux.read(outs[i], &io_buf, io_buf.len);
            if (linux.errno(n) != .SUCCESS or n == 0) {
                _ = linux.close(outs[i]);
                outs[i] = -1;
                continue;
            }
            vsock.sendFrame(conn, if (i == 0) 'o' else 'e', io_buf[0..n]) catch {
                _ = linux.kill(-child, .KILL);
                return 0;
            };
        };
    }
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(child, &status, 0);
        if (linux.errno(rc) != .INTR) break;
    }
    const st: u32 = @bitCast(status);
    const code: u32 = if (linux.W.IFEXITED(st)) linux.W.EXITSTATUS(st) else 128 + @as(u32, @intCast(@backingInt(linux.W.TERMSIG(st))));
    var code_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &code_buf, code, .little);
    vsock.sendFrame(conn, 'x', &code_buf) catch {};
    return 0;
}

fn which(buf: []u8, path: []const u8, name: []const u8) ?[*:0]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const z = std.fmt.bufPrintSentinel(buf, "{s}", .{name}, 0) catch return null;
        return z.ptr;
    }
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        const z = std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ dir, name }, 0) catch continue;
        if (linux.errno(linux.access(z, linux.X_OK)) == .SUCCESS) return z.ptr;
    }
    return null;
}
