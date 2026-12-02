//! The polkit agents whose window is a system dialog (US-107, US-112,
//! US-119, decision 0014 P9): while one is the active window, real input is
//! refused, so that no injected key answers an authentication prompt. A
//! window is matched by its application id (Wayland `app_id`, KWin's
//! `desktopFileName`).

const std = @import("std");

pub const agents = [_][]const u8{
    "org.kde.polkit-kde-authentication-agent-1",
    "polkit-kde-authentication-agent-1",
    "polkit-gnome-authentication-agent-1",
    "org.gnome.PolkitAgent",
    "polkit-mate-authentication-agent-1",
    "lxpolkit",
    "lxqt-policykit-agent",
    "xfce-polkit",
    "hyprpolkitagent",
    "org.hyprland.hyprpolkitagent",
    "polkit-dumb-agent",
};

/// Whether `app_id` names a polkit agent.
pub fn isAgent(app_id: []const u8) bool {
    for (agents) |a| if (std.mem.eql(u8, a, app_id)) return true;
    return false;
}

test "the agents of KDE, GNOME and the wlroots desktops are system dialogs, an editor is not" {
    try std.testing.expect(isAgent("org.kde.polkit-kde-authentication-agent-1"));
    try std.testing.expect(isAgent("polkit-gnome-authentication-agent-1"));
    try std.testing.expect(isAgent("lxqt-policykit-agent"));
    try std.testing.expect(!isAgent("org.gnome.TextEditor"));
    try std.testing.expect(!isAgent(""));
}
