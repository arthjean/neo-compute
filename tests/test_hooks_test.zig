//! P12 (decision 0014, US-083): a Linux server built with
//! `-Dtest-hooks=false` holds no simulated gesture: neither the server's
//! own call nor the extension's test hooks it would install. Added to
//! `zig build test` for a Linux target only.

const std = @import("std");
const testing = std.testing;
const options = @import("test_options");

test "a server built without test hooks embeds no simulated gesture" {
    const image = try std.Io.Dir.cwd().readFileAlloc(testing.io, options.no_hooks_server_exe, testing.allocator, .limited(512 * 1024 * 1024));
    defer testing.allocator.free(image);
    // The server reached the extension: a build without it proves nothing.
    try testing.expect(std.mem.indexOf(u8, image, "org.neocompute.Shell1") != null);
    // The method, the bench guard of testHooks.js, and the declaration of
    // the test interface (setup names its file only, to remove it).
    // uinput, the A24 probe's kernel devices, is test-hook code too.
    for ([_][]const u8{ "SimulatePhysical", "inTestSession", "interface name=\"org.neocompute.Shell1.Test\"", "/dev/uinput" }) |word| {
        if (std.mem.indexOf(u8, image, word) != null) {
            std.debug.print("{s} is in the -Dtest-hooks=false server\n", .{word});
            return error.TestHookShipped;
        }
    }
}
