//! The processes the Linux backend's unit tests start: a private D-Bus
//! daemon and a renamed copy of a system binary. They live outside
//! src/backend/linux/, where only the launcher, the wlroots guardian and
//! the selftest and probe files create processes (P10, FR-56,
//! tests/spawn_sites_test.zig). The `test_processes` module of the
//! backend's test build only.

const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// A `dbus-daemon` of its own, its configuration in a temporary folder.
/// Its socket is `/tmp/nc-test-bus-<pid>-<n>`: a path under the cache of a
/// worktree passes the 108 bytes of `sun_path` (dbus-daemon: "Socket name
/// too long"), and the witness of the test sessions watches only the
/// `/tmp/dbus-*` files.
pub const PrivateBus = struct {
    tmp: std.testing.TmpDir,
    daemon: std.process.Child,
    address: []const u8,
    buf: [256]u8,
    socket_buf: [64]u8,
    socket: [:0]const u8,

    var count = std.atomic.Value(u32).init(0);

    pub fn start(self: *PrivateBus) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.socket = try std.fmt.bufPrintSentinel(&self.socket_buf, "/tmp/nc-test-bus-{d}-{d}", .{ linux.getpid(), count.fetchAdd(1, .monotonic) }, 0);
        _ = linux.unlink(self.socket);
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = dir_buf[0..try self.tmp.dir.realPath(testing.io, &dir_buf)];
        var conf_buf: [2048]u8 = undefined;
        const conf = try std.fmt.bufPrint(&conf_buf,
            \\<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
            \\ "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
            \\<busconfig>
            \\  <type>session</type>
            \\  <listen>unix:path={s}</listen>
            \\  <auth>EXTERNAL</auth>
            \\  <policy context="default">
            \\    <allow send_destination="*" eavesdrop="true"/>
            \\    <allow eavesdrop="true"/>
            \\    <allow own="*"/>
            \\  </policy>
            \\</busconfig>
            \\
        , .{self.socket});
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "bus.conf", .data = conf });
        var arg_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
        const arg = try std.fmt.bufPrint(&arg_buf, "--config-file={s}/bus.conf", .{dir});
        self.daemon = try std.process.spawn(testing.io, .{ .argv = &.{ "dbus-daemon", "--nofork", "--nopidfile", arg }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        self.address = try std.fmt.bufPrint(&self.buf, "unix:path={s}", .{self.socket});
        const deadline = nowNs() + 5 * std.time.ns_per_s;
        while (nowNs() < deadline) {
            if (linux.errno(linux.access(self.socket, 0)) == .SUCCESS) return;
            _ = linux.nanosleep(&.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms }, null);
        }
        self.daemon.kill(testing.io);
        return error.DaemonDidNotStart;
    }

    pub fn stop(self: *PrivateBus) void {
        self.daemon.kill(testing.io);
        _ = linux.unlink(self.socket);
        self.tmp.cleanup();
    }
};

/// A copy of the binary at `source` named `name` in a temporary folder,
/// started with `args`: `/proc/<pid>/exe` names the copy.
pub const RenamedCopy = struct {
    tmp: std.testing.TmpDir,
    child: std.process.Child,

    pub fn start(self: *RenamedCopy, source: []const u8, name: []const u8, args: []const []const u8) !void {
        const io = testing.io;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, source, testing.allocator, .limited(16 << 20));
        defer testing.allocator.free(bytes);
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes, .flags = .{ .permissions = .executable_file } });
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = path_buf[0..try self.tmp.dir.realPath(io, &path_buf)];
        const exe = try std.fs.path.join(testing.allocator, &.{ dir, name });
        defer testing.allocator.free(exe);
        var argv: [8][]const u8 = undefined;
        argv[0] = exe;
        @memcpy(argv[1..][0..args.len], args);
        self.child = try std.process.spawn(io, .{ .argv = argv[0 .. 1 + args.len], .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    }

    pub fn pid(self: *const RenamedCopy) u32 {
        return @intCast(self.child.id.?);
    }

    pub fn stop(self: *RenamedCopy) void {
        self.child.kill(testing.io);
        self.tmp.cleanup();
    }
};
