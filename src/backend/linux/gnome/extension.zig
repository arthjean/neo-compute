//! The GNOME Shell extension embedded in the binary (US-082, decision 0014
//! D2): its files, its UUID, and its version, the server's version plus a
//! digest of the files, so a rebuilt binary whose extension changed never
//! takes the installed one for its own. `neo-compute setup` writes these
//! files; the server talks to the extension through `org.neocompute.Shell1`
//! (`shell.zig`). The simulated gestures of the test sessions exist only in
//! a build with -Dtest-hooks=true (decision 0014, P12).

const std = @import("std");
const build_options = @import("build_options");
const server_version = @import("core").mcp.server_version;

pub const uuid = "neo-compute@local";
/// GNOME versions measured (decision 0014, P6).
pub const shell_versions = [_][]const u8{ "50", "51" };

pub const File = struct { name: []const u8, data: []const u8 };

const base = [_]File{
    .{ .name = "extension.js", .data = @embedFile("extension/extension.js") },
    .{ .name = "org.neocompute.Shell1.xml", .data = @embedFile("extension/org.neocompute.Shell1.xml") },
};
const test_hooks = [_]File{
    .{ .name = "testHooks.js", .data = @embedFile("extension/testHooks.js") },
    .{ .name = "benchGuard.js", .data = @embedFile("extension/benchGuard.js") },
    .{ .name = "org.neocompute.Shell1.Test.xml", .data = @embedFile("extension/org.neocompute.Shell1.Test.xml") },
};

/// The files written beside metadata.json.
pub const files: []const File = if (build_options.test_hooks) &(base ++ test_hooks) else &base;

/// Whether this build carries the simulated gestures.
pub const has_test_hooks = build_options.test_hooks;

fn digest() [8]u8 {
    @setEvalBranchQuota(10_000_000);
    var h: std.hash.Wyhash = .init(0);
    for (files) |f| {
        h.update(f.name);
        h.update(&.{0});
        h.update(f.data);
    }
    var hex: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x:0>8}", .{@as(u32, @truncate(h.final()))}) catch unreachable;
    return hex;
}

/// `<server version>+<digest>`: what the extension answers to `Version`
/// and what `GetExtensionInfo` shows as `version-name`.
pub const version = server_version ++ "+" ++ digest();

/// metadata.json of the installed extension.
pub const metadata = "{\n" ++
    "  \"uuid\": \"" ++ uuid ++ "\",\n" ++
    "  \"name\": \"neo-compute\",\n" ++
    "  \"description\": \"Windows, stacking, pointer and input classification for the neo-compute MCP server. Answers only the binary named in trusted-exe.\",\n" ++
    "  \"shell-version\": [\"" ++ shell_versions[0] ++ "\", \"" ++ shell_versions[1] ++ "\"],\n" ++
    // A release build's extension never looks for test hooks (P12).
    (if (build_options.test_hooks) "  \"neo-compute-test-hooks\": true,\n" else "") ++
    "  \"version-name\": \"" ++ version ++ "\"\n" ++
    "}\n";

test "the embedded extension evaluates no code and names its version" {
    const testing = std.testing;
    for (files) |f| {
        // No method that evaluates code (US-082): no eval, no Function
        // constructor, no GLib spawn.
        for ([_][]const u8{ "eval(", "Eval", "new Function", "spawn", "Shell.Eval" }) |bad|
            try testing.expect(std.mem.indexOf(u8, f.data, bad) == null);
    }
    try testing.expect(std.mem.indexOf(u8, metadata, version) != null);
    try testing.expect(std.mem.startsWith(u8, version, server_version ++ "+"));
    // The test hooks travel with the test build only.
    var hooks = false;
    for (files) |f| if (std.mem.eql(u8, f.name, "testHooks.js")) {
        hooks = true;
    };
    try testing.expectEqual(build_options.test_hooks, hooks);
}
