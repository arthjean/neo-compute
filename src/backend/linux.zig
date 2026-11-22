//! Linux backend (EP-019 onward). The compositor family (GNOME, KDE,
//! wlroots) is chosen at run time and gives a table of capabilities
//! (`tasks/prd-linux-port.md`, T1); this file is its facade. Each method the
//! core calls unconditionally is declared here. A method not implemented
//! yet acts on nothing: it records the gap (`gap`) and returns the
//! failure value of its type, the gap stops the running tool at its next
//! checkpoint (`gapped`), and the dispatcher answers with `unavailable`:
//! "Linux : <tool> n'est pas encore disponible dans ce build. Aucune action
//! exécutée." Later stories replace these bodies one capability at a time.

const std = @import("std");
const core = @import("core");
const display = core.display;
const input = core.input;
const keys = core.keys;
const uitree = core.uitree;
const guard = core.guard;
const apps = core.apps;
const clipboard = core.clipboard;
const handles = @import("linux/handles.zig");
const proc = @import("linux/common/proc.zig");
const xdg = @import("linux/common/xdg.zig");
const instance = @import("linux/common/instance.zig");
const capabilities = @import("linux/capabilities.zig");
const detect = @import("linux/detect.zig");
const xkb = @import("linux/wire/xkb.zig");
const dbus = @import("linux/wire/dbus.zig");
const gnome = @import("linux/gnome/desktop.zig");
const shell = @import("linux/gnome/shell.zig");
const gnome_displays = @import("linux/gnome/displays.zig");
const atspi = @import("linux/atspi/access.zig");

pub const Linux = struct {
    /// Instructions and added tool descriptions of the Linux server (D7).
    pub const texts = @import("texts_linux");

    /// Settling and `ui_find`'s wait read the AT-SPI change counter of the
    /// target in every mode, never the screen (US-088).
    pub const settles_on_events = true;

    /// The first method not implemented yet that the running tool called,
    /// cleared by the dispatcher before each tool.
    missing: ?[]const u8 = null,
    /// The refusal of the running tool when it needs a capability this
    /// system lacks (FR-06), cleared with the gap.
    refused: ?[]const u8 = null,
    /// What this system offers (T1).
    caps: capabilities.Table = .{},
    /// libxkbcommon, loaded at start (P7): without it, no keyboard.
    xkb: ?xkb.Lib = null,
    /// Window handles of the session, by compositor id (D7). Without a
    /// compositor that lists windows every handle is unknown: a window
    /// tool answers that the window is closed, before any gap.
    windows: handles.Table,
    io: std.Io,
    gpa: std.mem.Allocator,
    /// What the session is (US-081), read once at start.
    detected: detect.Detected = .{},
    /// The GNOME desktop: its extension and its displays (US-082 to US-085).
    gnome: ?gnome.Desktop = null,
    /// Holds what detection read (versions, names).
    detect_arena: std.heap.ArenaAllocator,
    /// Scratch of the methods the core calls without an arena, reset at
    /// each: it keeps its capacity, so steady state allocates nothing.
    call_arena: std.heap.ArenaAllocator,
    /// The session's environment, for the accessibility bus.
    session: ?*const std.process.Environ.Map = null,
    /// AT-SPI (EP-023), connected at the first accessibility call.
    access: ?*atspi.Access = null,
    access_tried: bool = false,
    access_why: []const u8 = atspi.absent_text,
    /// The last password scan (US-089).
    secrets: []const display.Rect = &.{},
    scan: display.SecretScan = .failed,
    /// Scratch of the password scan, kept until the next scan.
    scan_arena: std.heap.ArenaAllocator,

    pub const Options = struct {
        /// The library dlopen loads for keyboard layouts.
        xkb_library: [:0]const u8 = xkb.library_name,
        /// The environment of the session; without it nothing is detected
        /// (the backend's own unit tests).
        session: ?*const std.process.Environ.Map = null,
    };

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Linux {
        return initWith(gpa, io, .{});
    }

    /// The server's backend: detects the session (US-081).
    pub fn initSession(gpa: std.mem.Allocator, io: std.Io, map: *const std.process.Environ.Map) Linux {
        return initWith(gpa, io, .{ .session = map });
    }

    pub fn initWith(gpa: std.mem.Allocator, io: std.Io, options: Options) Linux {
        var self: Linux = .{ .windows = .init(gpa), .io = io, .gpa = gpa, .detect_arena = .init(gpa), .call_arena = .init(gpa), .scan_arena = .init(gpa), .session = options.session };
        self.xkb = xkb.Lib.load(options.xkb_library);
        self.caps.keyboard = self.xkb != null;
        if (options.session) |map| self.detectSession(map);
        return self;
    }

    /// Classifies the session and composes the capability table (US-081).
    fn detectSession(self: *Linux, map: *const std.process.Environ.Map) void {
        const a = self.detect_arena.allocator();
        var bus = dbus.Connection.session(self.gpa, map, 1000) catch null;
        defer if (bus) |*b| b.deinit();
        self.detected = detect.detect(a, self.gpa, map, if (bus) |*b| b else null);
        if (self.detected.family == .gnome and !self.detected.x11_only) self.gnome = gnome.Desktop.open(self.gpa, self.io, map);
        self.compose();
    }

    fn compose(self: *Linux) void {
        const status: shell.Status = if (self.gnome) |g| g.status else .absent;
        self.caps = detect.compose(self.detected, self.xkb != null, .{ .status = status });
    }

    /// The capability table, on stderr at start and atop the selftest.
    pub fn writeCapabilities(self: *const Linux, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.caps.write(w);
    }

    /// Processes `force` never ends besides neo-compute and its ancestors
    /// (US-084): the Shell, Xwayland, the display manager, the polkit
    /// agents, the portals and the compositors.
    pub const protected_processes: []const []const u8 = &.{
        "gnome-shell",            "Xwayland",                            "gdm",                               "gdm-wayland-session",
        "gdm-x-session",          "polkit-gnome-authentication-agent-1", "polkit-kde-authentication-agent-1", "polkit-mate-authentication-agent-1",
        "lxpolkit",               "xdg-desktop-portal",                  "xdg-desktop-portal-gnome",          "xdg-desktop-portal-gtk",
        "xdg-desktop-portal-kde", "xdg-desktop-portal-wlr",              "kwin_wayland",                      "plasmashell",
        "sway",                   "labwc",                               "neo-compute",
    };

    /// `neo-compute selftest` in a test session (EP-021).
    pub const selftest = @import("linux/selftest.zig").run;

    /// P5 (US-081): a selftest injects input, so outside a test session of
    /// tools/linux-session it needs `--real-session`.
    pub fn selftestAllowed(map: *const std.process.Environ.Map, real_session: bool) ?[]const u8 {
        if (real_session or map.get("NC_SESSION") != null) return null;
        return "selftest injecte des entrées : lance-le par zig build session, ou ajoute --real-session sur ta propre session.";
    }

    /// `neo-compute setup [--uninstall]` (US-082).
    pub const setup = @import("linux/gnome/setup.zig").run;

    /// `neo-compute input-probe` (US-083, A24).
    pub const inputProbe = @import("linux/gnome/input_probe.zig").run;

    /// The policy file and the audit folder (US-070): XDG base
    /// directories, the audit folder created with mode 0700.
    pub const places = xdg.places;

    /// One server per display (US-072, FR-14): a `flock` in
    /// `$XDG_RUNTIME_DIR/neo-compute/`.
    pub const acquireInstance = instance.acquire;

    /// The built-in rules of the Linux policy (decision 0014, P8).
    pub const policy_rules: []const core.policy.Rule = &@import("linux/policy_rules.zig").rules;

    pub fn deinit(self: *Linux) void {
        if (self.xkb) |lib| _ = std.c.dlclose(lib.handle);
        if (self.gnome) |*g| g.deinit();
        if (self.access) |a| a.close();
        self.scan_arena.deinit();
        self.windows.deinit();
        self.detect_arena.deinit();
        self.call_arena.deinit();
    }

    // ---------------------------------------------------------------- refusals

    /// Refuses the running tool for capability `c` (FR-06).
    fn refuse(self: *Linux, c: capabilities.Cap) void {
        if (self.refused != null) return;
        self.refused = self.caps.refusalOf(c) orelse "Linux : capacité indisponible dans cette session. Aucune action exécutée.";
    }

    /// The GNOME desktop for capability `c`, or null: the refusal is set
    /// when the session cannot offer it, nothing when another family
    /// will (its methods are gaps for now).
    fn desktop(self: *Linux, need: ?capabilities.Cap) ?*gnome.Desktop {
        if (self.caps.x11_only) {
            if (self.refused == null) self.refused = capabilities.x11_text;
            return null;
        }
        const c = need orelse return if (self.gnome) |*g| g else null;
        if (self.gnome) |*g| {
            if (!self.caps.has(c)) {
                // The extension may have come (a test session's Shell
                // restart) or gone since the table was composed.
                if (g.peer() != null) self.compose();
                if (!self.caps.has(c)) {
                    self.refuse(c);
                    return null;
                }
            }
            return g;
        }
        if (self.caps.refusalOf(c) != null) self.refuse(c);
        return null;
    }

    /// After a failed GNOME call: the extension's status may have changed,
    /// and the tool says why it stopped.
    fn gnomeFailed(self: *Linux, g: *gnome.Desktop, c: capabilities.Cap) void {
        const f = g.failure orelse return;
        g.failure = null;
        switch (f) {
            .helper => {
                self.compose();
                self.refuse(c);
            },
            .displays => if (self.refused == null) {
                self.refused = gnome_displays.unresponsive;
            },
            .bus => |e| if (self.refused == null) {
                self.refused = dbus.describe(e);
            },
        }
    }

    /// Whether `handle` names an open window of the session.
    fn known(self: *const Linux, handle: u64) bool {
        return self.windows.idOf(handle) != null;
    }

    // ---------------------------------------------------------------- gaps

    fn gap(self: *Linux, comptime method: []const u8) void {
        if (self.missing == null) self.missing = method;
    }

    /// Clears the gap before a tool runs.
    pub fn clearGap(self: *Linux) void {
        self.missing = null;
        self.refused = null;
    }

    /// Whether the running tool reached a method not implemented yet: its
    /// waits and polls stop there, since nothing it waits for can happen.
    pub fn gapped(self: *const Linux) bool {
        return self.missing != null or self.refused != null;
    }

    /// The tool error for a tool that reached a method not implemented yet
    /// (US-069, FR-06), or null.
    pub fn unavailable(self: *const Linux, arena: std.mem.Allocator, tool: []const u8) ?[]const u8 {
        // A tool the dispatcher refused before it ran (pause, second
        // instance, background mode) reached no backend method: its own
        // refusal stands.
        if (self.missing == null and self.refused == null) return null;
        // A tool that needs an absent capability is refused as such,
        // wherever it stopped (FR-06).
        if (self.caps.refusal(tool)) |msg| return msg;
        if (self.refused) |msg| return msg;
        return std.fmt.allocPrint(arena, "Linux : {s} n'est pas encore disponible dans ce build. Aucune action exécutée.", .{tool}) catch
            "Linux : cet outil n'est pas encore disponible dans ce build. Aucune action exécutée.";
    }

    // ---------------------------------------------------------------- input

    /// Nothing can be held: no input method is implemented yet.
    pub fn releaseAllInputs(self: *Linux) void {
        _ = self;
    }

    pub fn sendMouse(self: *Linux, events: []const input.MouseEvent) input.InputError!void {
        _ = events;
        self.gap("sendMouse");
        return error.InputBlocked;
    }

    /// `global.get_pointer()` converted to physical pixels (US-084), never
    /// through Orca's bus name (D5).
    pub fn cursorPosition(self: *Linux) [2]i32 {
        const g = self.desktop(.pointer_position) orelse {
            if (self.refused == null) self.gap("cursorPosition");
            return .{ 0, 0 };
        };
        return g.pointerPhysical() orelse {
            self.gnomeFailed(g, .pointer_position);
            return .{ 0, 0 };
        };
    }

    /// Refuses a key or text before any event when no keyboard layout
    /// can be read (US-080).
    fn needKeyboard(self: *Linux) input.InputError!void {
        if (self.caps.keyboard) return;
        self.refused = xkb.missing_text;
        return error.InputBlocked;
    }

    pub fn keyCombo(self: *Linux, combo: keys.Combo, action: input.KeyAction) input.InputError!void {
        _ = .{ combo, action };
        try self.needKeyboard();
        self.gap("keyCombo");
        return error.InputBlocked;
    }

    pub fn typeText(self: *Linux, units: []const u16) input.InputError!void {
        _ = units;
        try self.needKeyboard();
        self.gap("typeText");
        return error.InputBlocked;
    }

    pub fn targetAt(self: *Linux, point: ?[2]i32) input.Target {
        _ = point;
        self.gap("targetAt");
        return .elevated;
    }

    // ---------------------------------------------------------------- displays and capture

    /// The displays of Mutter's DisplayConfig, primary first, in physical
    /// pixels (US-085); read again after MonitorsChanged.
    pub fn displays(self: *Linux) []const display.Display {
        const g = self.desktop(null) orelse {
            if (self.refused == null) self.gap("displays");
            return &.{};
        };
        return g.displays() orelse {
            self.gnomeFailed(g, .screen_capture);
            return &.{};
        };
    }

    /// Primary flag, DPI (96 times the scale) and work area (the
    /// extension's, else the whole display).
    pub fn displayInfo(self: *Linux, index: usize) display.DisplayInfo {
        const g = self.desktop(null) orelse {
            if (self.refused == null) self.gap("displayInfo");
            return .{ .primary = false, .dpi = 96, .work = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
        };
        return g.displayInfo(index);
    }

    /// The display of the focused window.
    pub fn foregroundDisplay(self: *Linux) ?usize {
        const g = self.desktop(null) orelse {
            if (self.refused == null) self.gap("foregroundDisplay");
            return null;
        };
        const list = g.displays() orelse return null;
        if (!self.caps.has(.window_list)) return null;
        const r = self.windowRect(null) orelse return null;
        return display.displayAt(list, r.x + @divTrunc(r.w, 2), r.y + @divTrunc(r.h, 2));
    }

    pub fn capture(self: *Linux, index: usize, arena: std.mem.Allocator) display.CaptureResult {
        _ = .{ index, arena };
        self.gap("capture");
        return .{ .failed = "unavailable" };
    }

    pub fn changes(self: *Linux, index: usize, arena: std.mem.Allocator, area: ?display.Rect) display.CaptureResult {
        _ = .{ index, arena, area };
        self.gap("changes");
        return .{ .failed = "unavailable" };
    }

    pub fn captureWindow(self: *Linux, handle: u64) display.WindowCapture {
        if (!self.known(handle)) return .closed;
        self.gap("captureWindow");
        return .failed;
    }

    /// The password fields of `window`, else of the focused window
    /// (US-089): every role-40 element of its tree, by its screen
    /// rectangle. A tree read in part, or a field whose rectangle cannot be
    /// computed, fails the scan, and any image of the window is refused
    /// (FR-42).
    pub fn beginSecretScan(self: *Linux, window: ?u64) void {
        _ = self.scan_arena.reset(.retain_capacity);
        self.secrets = &.{};
        self.scan = .failed;
        const a = self.scan_arena.allocator();
        const ax = self.accessOf() orelse return;
        const target = if (window) |h| self.winOf(a, h) else self.focusedWin(a);
        const w = target orelse {
            // Nothing in front: no field to mask.
            if (window == null and !self.gapped()) self.scan = .ok;
            return;
        };
        const link = switch (ax.link(a, w.win)) {
            .ok => |l| l.ref,
            .none => {
                // A window without a tree shows no field AT-SPI knows of.
                self.scan = .ok;
                return;
            },
            else => return,
        };
        const tree = ax.read(a, link, w.win.pid, w.win.frame, self.space(), .{ .window = w.win, .values = false }) catch return;
        self.secrets = tree.secrets;
        self.scan = if (tree.partial or tree.truncated or tree.secret_unknown > 0) .failed else .ok;
    }

    pub fn secretScan(self: *Linux) display.SecretScan {
        return self.scan;
    }

    pub fn secretRects(self: *Linux) []const display.Rect {
        return self.secrets;
    }

    // ---------------------------------------------------------------- windows

    /// One reading of the GNOME windows, top of the stacking order first,
    /// with their handles; the handles of windows gone are forgotten.
    const Seen = struct { w: shell.Window, handle: u64, rect: display.Rect };

    fn readWindows(self: *Linux, arena: std.mem.Allocator, c: capabilities.Cap) ?[]const Seen {
        const g = self.desktop(c) orelse {
            if (self.refused == null) self.gap("windows");
            return null;
        };
        const list = g.windows(arena) orelse {
            self.gnomeFailed(g, c);
            return null;
        };
        gnome.sweep(&self.windows, arena, list);
        const out = arena.alloc(Seen, list.len) catch return null;
        var id_buf: [32]u8 = undefined;
        for (list, out) |w, *o| o.* = .{
            .w = w,
            .handle = self.windows.handleOf(gnome.idText(&id_buf, w.id)) catch return null,
            .rect = g.physical(w.frame),
        };
        return out;
    }

    /// The window a handle names now, or null when it closed.
    fn findWindow(self: *Linux, arena: std.mem.Allocator, handle: u64, c: capabilities.Cap) ?Seen {
        const id = gnome.idOf(self.windows.idOf(handle) orelse return null) orelse return null;
        const seen = self.readWindows(arena, c) orelse return null;
        for (seen) |s| if (s.w.id == id) return s;
        return null;
    }

    /// Scratch for methods the core calls without an arena.
    fn scratch(self: *Linux) std.mem.Allocator {
        _ = self.call_arena.reset(.retain_capacity);
        return self.call_arena.allocator();
    }

    /// The focused window: the one that receives the keyboard.
    pub fn foregroundWindow(self: *Linux) ?u64 {
        const seen = self.readWindows(self.scratch(), .window_list) orelse return null;
        for (seen) |s| if (s.w.focused) return s.handle;
        return null;
    }

    pub fn listWindows(self: *Linux, arena: std.mem.Allocator, include_hidden: bool) error{OutOfMemory}![]const display.WindowInfo {
        return self.listWindowsLayered(arena, include_hidden, null);
    }

    /// The windows `window_list` shows (US-084) and, with `stack`, the
    /// stacking order of every visible one, from one ListWindows.
    pub fn listWindowsLayered(self: *Linux, arena: std.mem.Allocator, include_hidden: bool, stack: ?*[]const display.Layer) error{OutOfMemory}![]const display.WindowInfo {
        const seen = self.readWindows(arena, .window_list) orelse return &.{};
        var out: std.ArrayList(display.WindowInfo) = .empty;
        for (seen) |s| {
            if (!shell.listed(s.w)) continue;
            const other = gnome.otherDesktop(s.w);
            if (other and !include_hidden) continue;
            try out.append(arena, .{
                .handle = s.handle,
                .title = s.w.title,
                .exe = proc.exeName(arena, self.io, s.w.pid) orelse (if (s.w.wm_class.len > 0) s.w.wm_class else "?"),
                .pid = s.w.pid,
                .rect = s.rect,
                .elevated = false,
                .minimized = s.w.minimized,
                .cloaked = false,
                .other_desktop = other,
            });
        }
        if (stack) |to| to.* = try layersOf(arena, seen);
        return out.items;
    }

    fn layersOf(arena: std.mem.Allocator, seen: []const Seen) error{OutOfMemory}![]const display.Layer {
        var out: std.ArrayList(display.Layer) = .empty;
        for (seen) |s| {
            if (!gnome.shown(s.w)) continue;
            try out.append(arena, .{ .handle = s.handle, .rect = s.rect, .outer = s.rect, .counted = !shell.popup(s.w) });
        }
        return out.items;
    }

    pub fn windowLayers(self: *Linux, arena: std.mem.Allocator) []const display.Layer {
        const seen = self.readWindows(arena, .window_list) orelse return &.{};
        return layersOf(arena, seen) catch &.{};
    }

    pub fn visibleWindows(self: *Linux, arena: std.mem.Allocator) error{OutOfMemory}![]const display.VisibleWindow {
        const seen = self.readWindows(arena, .window_list) orelse return &.{};
        var out: std.ArrayList(display.VisibleWindow) = .empty;
        for (seen) |s| if (gnome.shown(s.w)) try out.append(arena, .{ .handle = s.handle, .pid = s.w.pid, .rect = s.rect, .solid = true });
        return out.items;
    }

    /// The frame of `window`, else of the focused window.
    pub fn windowRect(self: *Linux, window: ?u64) ?display.Rect {
        const a = self.scratch();
        if (window) |h| {
            if (!self.known(h)) return null;
            return (self.findWindow(a, h, .window_list) orelse return null).rect;
        }
        const seen = self.readWindows(a, .window_list) orelse return null;
        for (seen) |s| if (s.w.focused) return s.rect;
        return null;
    }

    /// The top visible window under physical `point`, else the focused one.
    pub fn windowAt(self: *Linux, point: ?[2]i32) ?display.WindowRef {
        const seen = self.readWindows(self.scratch(), .window_list) orelse return null;
        for (seen) |s| {
            if (point) |p| {
                if (gnome.shown(s.w) and s.rect.contains(p[0], p[1])) return .{ .handle = s.handle, .pid = s.w.pid };
            } else if (s.w.focused) return .{ .handle = s.handle, .pid = s.w.pid };
        }
        return null;
    }

    pub fn windowRef(self: *Linux, handle: u64) ?display.WindowRef {
        if (!self.known(handle)) return null;
        const s = self.findWindow(self.scratch(), handle, .window_list) orelse return null;
        return .{ .handle = s.handle, .pid = s.w.pid };
    }

    /// Changes when a visible window appears or goes (US-030).
    pub fn topWindowStamp(self: *Linux) u64 {
        const a = self.scratch();
        const seen = self.readWindows(a, .window_list) orelse return 0;
        var ids: std.ArrayList(u64) = .empty;
        for (seen) |s| if (gnome.shown(s.w)) ids.append(a, s.w.id) catch return 0;
        std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(ids.items));
    }

    /// The change counter of the window's application (US-088): the
    /// AT-SPI events it sent since the server registered for them.
    pub fn windowEvents(self: *Linux, window: u64) ?u64 {
        const ax = self.accessOf() orelse return null;
        if (ax.linkedCounter(window)) |n| return n;
        const a = self.scratch();
        const w = self.winOf(a, window) orelse return null;
        return ax.counter(a, w.win);
    }

    /// AT-SPI events reach every listener of the bus: nothing to learn
    /// per window (Windows learns which windows need UI Automation's).
    pub fn treeObserved(self: *Linux, window: u64, changed: ?bool) void {
        _ = .{ self, window, changed };
    }

    /// Main.activateWindow: active on return, without an activation token
    /// (audit 4.1: 20 of 20).
    pub fn focusWindow(self: *Linux, handle: u64) display.FocusResult {
        if (!self.known(handle)) return .closed;
        const s = self.findWindow(self.scratch(), handle, .window_manage) orelse return if (self.gapped()) .refused else .closed;
        const g = &self.gnome.?;
        const focused = g.activate(s.w.id) orelse {
            self.gnomeFailed(g, .window_manage);
            return .refused;
        };
        return if (focused) .ok else .refused;
    }

    pub fn windowPlacement(self: *Linux, handle: u64) ?display.Placement {
        if (!self.known(handle)) return null;
        const s = self.findWindow(self.scratch(), handle, .window_manage) orelse return null;
        return .{ .frame = s.rect, .pid = s.w.pid, .minimized = s.w.minimized, .maximized = s.w.maximized, .elevated = false };
    }

    fn setResult(self: *Linux, g: *gnome.Desktop, r: gnome.Desktop.Set) display.SetResult {
        return switch (r) {
            .ok => |b| .{ .ok = g.physical(b) },
            .closed => .closed,
            .failed => blk: {
                self.gnomeFailed(g, .window_manage);
                break :blk .failed;
            },
        };
    }

    /// Restores a minimized or maximized window without focusing it, then
    /// places its frame (US-084). `activate` changes nothing: under GNOME
    /// no route of window_set focuses the window.
    pub fn placeWindow(self: *Linux, handle: u64, frame: display.Rect, activate: bool) display.SetResult {
        _ = activate;
        if (!self.known(handle)) return .closed;
        const s = self.findWindow(self.scratch(), handle, .window_manage) orelse return if (self.gapped()) .failed else .closed;
        const g = &self.gnome.?;
        return self.setResult(g, g.place(s.w.id, g.logical(frame)));
    }

    pub fn showWindow(self: *Linux, handle: u64, state: display.ShowState, activate: bool) display.SetResult {
        _ = activate;
        if (!self.known(handle)) return .closed;
        const s = self.findWindow(self.scratch(), handle, .window_manage) orelse return if (self.gapped()) .failed else .closed;
        const g = &self.gnome.?;
        return self.setResult(g, g.setState(s.w.id, @tagName(state)));
    }

    pub fn closeWindow(self: *Linux, handle: u64) display.SetResult {
        if (!self.known(handle)) return .closed;
        const s = self.findWindow(self.scratch(), handle, .window_manage) orelse return if (self.gapped()) .failed else .closed;
        const g = &self.gnome.?;
        const found = g.close(s.w.id) orelse {
            self.gnomeFailed(g, .window_manage);
            return .failed;
        };
        return if (found) .{ .ok = s.rect } else .closed;
    }

    // ---------------------------------------------------------------- foreground guard

    pub fn guardArm(self: *Linux, watch: *guard.Watch) void {
        _ = watch;
        self.gap("guardArm");
    }

    pub fn guardLinger(self: *Linux, watch: *guard.Watch, ms: u32) void {
        _ = .{ watch, ms };
        self.gap("guardLinger");
    }

    pub fn guardDisarm(self: *Linux) ?bool {
        self.gap("guardDisarm");
        return null;
    }

    pub fn restoreForeground(self: *Linux, window: u64) bool {
        _ = window;
        self.gap("restoreForeground");
        return false;
    }

    // ---------------------------------------------------------------- processes

    /// The base name of the process's executable (US-070).
    pub fn processName(self: *Linux, arena: std.mem.Allocator, pid: u32) ?[]const u8 {
        return proc.exeName(arena, self.io, pid);
    }

    /// The executable, the application id of the cgroup and the Flatpak
    /// id of the process, for the policy (US-070, D8).
    pub fn processNames(self: *Linux, arena: std.mem.Allocator, pid: u32) []const []const u8 {
        return proc.names(arena, self.io, pid);
    }

    pub fn appPid(self: *Linux, handle: u64) ?u32 {
        if (!self.known(handle)) return null;
        const s = self.findWindow(self.scratch(), handle, .window_list) orelse return null;
        return if (s.w.pid > 0) s.w.pid else null;
    }

    /// This process and its ancestors (Claude Code): `force` ends none.
    pub fn processAncestors(self: *Linux, arena: std.mem.Allocator) []const u32 {
        return proc.ancestors(arena, self.io);
    }

    pub fn processAlive(self: *Linux, pid: u32) bool {
        _ = self;
        return proc.alive(pid);
    }

    pub fn terminateProcess(self: *Linux, pid: u32) bool {
        _ = self;
        return proc.terminate(pid);
    }

    // ---------------------------------------------------------------- accessibility

    /// The accessibility bus, connected once (US-086, US-088). Without it
    /// the accessibility methods answer its absence (`access_why`) through
    /// their own results, never as a refusal of the whole tool: an action
    /// that settles or observes afterwards has run, and its result says so.
    fn accessOf(self: *Linux) ?*atspi.Access {
        if (self.access) |a| return a;
        if (!self.access_tried) {
            self.access_tried = true;
            if (self.session) |env| self.access = atspi.Access.open(self.gpa, env, &self.access_why);
        }
        return self.access;
    }

    /// Logical stage rectangles to physical pixels, through the layout of
    /// the GNOME displays.
    fn space(self: *Linux) atspi.Space {
        const g = if (self.gnome) |*g| g else return .{};
        return .{ .ctx = g, .convert = toPhysical };
    }

    fn toPhysical(ctx: ?*const anyopaque, r: display.Rect) display.Rect {
        const g: *gnome.Desktop = @ptrCast(@alignCast(@constCast(ctx.?)));
        return g.physical(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
    }

    const Target = struct { win: atspi.Win, seen: Seen };

    fn targetOf(s: Seen) Target {
        return .{ .seen = s, .win = .{
            .handle = s.handle,
            .pid = s.w.pid,
            .title = s.w.title,
            .frame = .{ .x = s.w.frame.x, .y = s.w.frame.y, .w = s.w.frame.w, .h = s.w.frame.h },
            .a11y_name = s.w.a11y_name,
            .a11y_path = s.w.a11y_path,
        } };
    }

    fn winOf(self: *Linux, arena: std.mem.Allocator, handle: u64) ?Target {
        if (!self.known(handle)) return null;
        return targetOf(self.findWindow(arena, handle, .window_list) orelse return null);
    }

    fn focusedWin(self: *Linux, arena: std.mem.Allocator) ?Target {
        const seen = self.readWindows(arena, .window_list) orelse return null;
        for (seen) |s| if (s.w.focused) return targetOf(s);
        return null;
    }

    const no_window = "Aucune fenêtre active : passe window avec un handle de window_list.";

    /// The tree of one window, its root linked by Mutter or by its title
    /// (US-086).
    fn readRoot(self: *Linux, ax: *atspi.Access, arena: std.mem.Allocator, t: Target) union(enum) { ok: atspi.Access.Tree, err: []const u8 } {
        const root = switch (ax.link(arena, t.win)) {
            .ok => |l| l.ref,
            .none => return .{ .err = std.fmt.allocPrint(arena, "Aucun arbre d'accessibilité pour « {s} » (pid {d}) : l'application ne publie pas son interface sur AT-SPI.", .{ t.win.title, t.win.pid }) catch "oom" },
            .ambiguous => |m| return .{ .err = m },
            .failed => |m| return .{ .err = m },
        };
        const tree = ax.read(arena, root, t.win.pid, t.win.frame, self.space(), .{ .window = t.win }) catch |e| return .{ .err = dbus.describe(e) };
        return .{ .ok = tree };
    }

    /// How `handle` is linked to its AT-SPI root (A33, selftest `ui`).
    pub fn linkedBy(self: *Linux, handle: u64) ?atspi.LinkedBy {
        const ax = self.accessOf() orelse return null;
        const a = self.call_arena.allocator();
        const t = self.winOf(a, handle) orelse return null;
        return switch (ax.link(a, t.win)) {
            .ok => |l| l.by,
            else => null,
        };
    }

    /// The dialogs of the target window's process that it owns (US-023).
    pub fn uiRoots(self: *Linux, arena: std.mem.Allocator, window: ?u64) []const uitree.RootWindow {
        const seen = self.readWindows(arena, .window_list) orelse return &.{};
        var target: ?Seen = null;
        for (seen) |s| if (if (window) |h| s.handle == h else s.w.focused) {
            target = s;
        };
        const t = target orelse return &.{};
        var out: std.ArrayList(uitree.RootWindow) = .empty;
        for (seen) |s| {
            if (s.handle == t.handle or s.w.pid != t.w.pid or s.w.transient_for != t.w.id) continue;
            if (!gnome.shown(s.w) or !shell.listed(s.w)) continue;
            out.append(arena, .{ .handle = s.handle, .pid = s.w.pid }) catch return out.items;
        }
        return out.items;
    }

    pub fn uiSnapshot(self: *Linux, arena: std.mem.Allocator, window: ?u64, request: uitree.Request) uitree.SnapshotResult {
        const ax = self.accessOf() orelse return .{ .err = self.access_why };
        const t = (if (window) |h| self.winOf(arena, h) else self.focusedWin(arena)) orelse
            return .{ .err = if (self.refused) |m| m else if (window != null) core.screen.window_closed else no_window };
        var elements: std.ArrayList(uitree.Element) = .empty;
        var roots: std.ArrayList(uitree.Root) = .empty;
        var partial = false;
        const first = switch (self.readRoot(ax, arena, t)) {
            .ok => |tree| tree,
            .err => |m| return .{ .err = m },
        };
        elements.appendSlice(arena, first.elements) catch return .{ .err = "oom" };
        partial = first.partial;
        if (request.extra_roots.len > 0) {
            roots.append(arena, .{ .start = 0, .handle = t.win.handle }) catch return .{ .err = "oom" };
            for (request.extra_roots) |r| {
                const et = self.winOf(arena, r.handle) orelse continue;
                const tree = switch (self.readRoot(ax, arena, et)) {
                    .ok => |tree| tree,
                    .err => continue,
                };
                if (tree.elements.len == 0) continue;
                roots.append(arena, .{ .start = @intCast(elements.items.len), .handle = r.handle, .modal = et.seen.w.kind == shell.WindowType.modal_dialog }) catch return .{ .err = "oom" };
                elements.appendSlice(arena, tree.elements) catch return .{ .err = "oom" };
                partial = partial or tree.partial;
            }
            if (roots.items.len == 1) roots.clearRetainingCapacity();
        }
        var web: uitree.WebText = .not_requested;
        if (request.text) {
            web = .no_document;
            for (elements.items) |e| if (e.role == .document) {
                web = .read;
                break;
            };
        }
        return .{ .ok = .{ .window = t.win.handle, .elements = elements.items, .roots = roots.items, .partial = partial, .web_text = web } };
    }

    pub fn uiSubtree(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64, request: uitree.Request) uitree.SubtreeResult {
        _ = request;
        const ax = self.accessOf() orelse return .{ .failed = self.access_why };
        const t = self.winOf(arena, window) orelse return .gone;
        const f = ax.find(arena, key) orelse return .gone;
        const tree = ax.read(arena, f.ref, f.info.pid, t.win.frame, self.space(), .{}) catch |e| return .{ .failed = dbus.describe(e) };
        if (tree.elements.len == 0) return .gone;
        return .{ .ok = .{ .window = window, .elements = tree.elements, .partial = tree.partial } };
    }

    pub fn uiElement(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64) uitree.ElementResult {
        const ax = self.accessOf() orelse return .{ .failed = self.access_why };
        const t = self.winOf(arena, window) orelse return .gone;
        const f = ax.find(arena, key) orelse return .gone;
        const tree = ax.read(arena, f.ref, f.info.pid, t.win.frame, self.space(), .{ .depth = 0 }) catch |e| return .{ .failed = dbus.describe(e) };
        if (tree.elements.len == 0) return .gone;
        return .{ .ok = tree.elements[0] };
    }

    pub fn uiLive(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64, read: uitree.LiveRead) uitree.LiveResult {
        const ax = self.accessOf() orelse return .{ .failed = self.access_why };
        const t = self.winOf(arena, window) orelse return .gone;
        return ax.live(arena, key, t.win.frame, self.space(), read);
    }

    pub fn uiOp(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64, op: uitree.Op) uitree.OpResult {
        const ax = self.accessOf() orelse return .{ .failed = self.access_why };
        if (self.winOf(arena, window) == null) return .gone;
        return ax.act(arena, key, op);
    }

    pub fn uiScrollHost(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64) ?u64 {
        _ = .{ arena, window };
        const ax = self.accessOf() orelse return null;
        return ax.scrollHost(key);
    }

    pub fn uiEntries(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64) uitree.EntriesResult {
        const ax = self.accessOf() orelse return .{ .failed = self.access_why };
        const t = self.winOf(arena, window) orelse return .gone;
        return ax.entries(arena, key, t.win.frame, self.space());
    }

    // ---------------------------------------------------------------- applications

    pub fn appCatalog(self: *Linux, arena: std.mem.Allocator, cancel: *const std.atomic.Value(bool)) apps.CatalogResult {
        _ = .{ arena, cancel };
        self.gap("appCatalog");
        return .{ .err = "unavailable" };
    }

    pub fn launchApp(self: *Linux, arena: std.mem.Allocator, app: apps.App, show: apps.Show, cancel: *const std.atomic.Value(bool)) apps.Launch {
        _ = .{ arena, app, show, cancel };
        self.gap("launchApp");
        return .{ .unavailable = "unavailable" };
    }

    pub fn appExe(self: *Linux, arena: std.mem.Allocator, app: apps.App) ?[]const u8 {
        _ = .{ arena, app };
        self.gap("appExe");
        return null;
    }

    pub fn openPath(self: *Linux, path: []const u8, show: apps.Show, cancel: *const std.atomic.Value(bool)) apps.Launch {
        _ = .{ path, show, cancel };
        self.gap("openPath");
        return .{ .unavailable = "unavailable" };
    }

    pub fn defaultApp(self: *Linux, arena: std.mem.Allocator, ext: []const u8) ?[]const u8 {
        _ = .{ arena, ext };
        self.gap("defaultApp");
        return null;
    }

    pub fn pathInfo(self: *Linux, arena: std.mem.Allocator, path: []const u8) apps.PathInfo {
        _ = arena;
        self.gap("pathInfo");
        return .{ .kind = .missing, .full = path };
    }

    /// Every type counts as unsafe until the Linux file types are read.
    pub fn unsafeType(self: *Linux, ext: []const u8) bool {
        _ = ext;
        self.gap("unsafeType");
        return true;
    }

    pub fn pathExtensions(self: *Linux, arena: std.mem.Allocator) []const u8 {
        _ = arena;
        self.gap("pathExtensions");
        return "";
    }

    // ---------------------------------------------------------------- clipboard

    pub fn clipboardRead(self: *Linux, arena: std.mem.Allocator, max_chars: usize, cancel: *const std.atomic.Value(bool)) clipboard.Read {
        _ = .{ arena, max_chars, cancel };
        self.gap("clipboardRead");
        return .{ .failed = "unavailable" };
    }

    pub fn clipboardWrite(self: *Linux, arena: std.mem.Allocator, text: []const u8, cancel: *const std.atomic.Value(bool)) clipboard.Write {
        _ = .{ arena, text, cancel };
        self.gap("clipboardWrite");
        return .{ .failed = "unavailable" };
    }
};

test {
    _ = handles;
    _ = proc;
    _ = xdg;
    _ = instance;
    _ = @import("linux/policy_rules.zig");
    _ = @import("linux/wire/sock.zig");
    _ = @import("linux/wire/dbus.zig");
    _ = @import("linux/wire/dbus_test.zig");
    _ = @import("linux/wire/wayland.zig");
    _ = @import("linux/wire/wayland_test.zig");
    _ = @import("linux/wire/ei.zig");
    _ = @import("linux/wire/ei_test.zig");
    _ = @import("linux/wire/xkb.zig");
    _ = capabilities;
    _ = detect;
    _ = @import("linux/selftest.zig");
    _ = @import("linux/common/gvariant.zig");
    _ = @import("linux/common/gvdb.zig");
    _ = @import("linux/gnome/dconf.zig");
    _ = @import("linux/gnome/extension.zig");
    _ = @import("linux/gnome/displays.zig");
    _ = @import("linux/gnome/shell.zig");
    _ = @import("linux/gnome/desktop.zig");
    _ = @import("linux/gnome/setup.zig");
    _ = @import("linux/gnome/input_probe.zig");
    if (@import("build_options").test_hooks) _ = @import("linux/gnome/uinput.zig");
    _ = @import("linux/gnome/instrument.zig");
    _ = @import("linux/atspi/roles.zig");
    _ = @import("linux/atspi/refs.zig");
    _ = @import("linux/atspi/events.zig");
    _ = @import("linux/atspi/cache.zig");
    _ = atspi;
}

test "without libxkbcommon, type and key answer its absence through the dispatcher and send nothing" {
    const testing = std.testing;
    var backend: Linux = .initWith(testing.allocator, testing.io, .{ .xkb_library = "libxkbcommon-absent.so.0" });
    defer backend.deinit();
    try testing.expect(!backend.caps.keyboard);
    const Server = core.mcp.Server(Linux, core.tools.all);
    var server: Server = .init(testing.allocator, testing.io, &backend, .{});
    defer server.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const calls = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"type\",\"arguments\":{\"text\":\"bonjour\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"key\",\"arguments\":{\"text\":\"ctrl+a\"}}}",
    };
    for (calls) |line| {
        out.clearRetainingCapacity();
        try server.handleMessage(line, &out.writer);
        try testing.expect(std.mem.indexOf(u8, out.written(), "libxkbcommon introuvable : installe-la pour taper du texte.") != null);
        try testing.expect(std.mem.indexOf(u8, out.written(), "\"isError\":true") != null);
    }
    // A modifier of a click needs the keyboard too: refused before any
    // key event.
    try testing.expectError(error.InputBlocked, backend.keyCombo(.{ .key = .{ .key = .shift } }, .press));
    try testing.expectEqualStrings("libxkbcommon introuvable : installe-la pour taper du texte.", backend.refused.?);
}

test "without libxkbcommon, a keyboard tool the dispatcher refuses before it runs keeps that refusal" {
    const testing = std.testing;
    var backend: Linux = .initWith(testing.allocator, testing.io, .{ .xkb_library = "libxkbcommon-absent.so.0" });
    defer backend.deinit();
    const Server = core.mcp.Server(Linux, core.tools.all);
    // A second instance: its actions are refused before any backend call.
    var server: Server = .init(testing.allocator, testing.io, &backend, .{ .exclusive = false, .instance_refusal = "second instance refusal" });
    defer server.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"type\",\"arguments\":{\"text\":\"bonjour\"}}}", &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "second instance refusal") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "libxkbcommon") == null);
}

test "a keepassxc process started outside any application scope is denied by its executable" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A copy of sleep named keepassxc: /proc/<pid>/exe names the copy.
    const sleep = std.Io.Dir.cwd().readFileAlloc(io, "/usr/bin/sleep", testing.allocator, .limited(16 << 20)) catch return error.SkipZigTest;
    defer testing.allocator.free(sleep);
    try tmp.dir.writeFile(io, .{ .sub_path = "keepassxc", .data = sleep, .flags = .{ .permissions = .executable_file } });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const exe = try std.fs.path.join(testing.allocator, &.{ dir, "keepassxc" });
    defer testing.allocator.free(exe);
    var child = try std.process.spawn(io, .{ .argv = &.{ exe, "5" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer {
        child.kill(io);
    }
    var backend: Linux = .init(testing.allocator, io);
    defer backend.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pid: u32 = @intCast(child.id.?);
    const names = backend.processNames(arena.allocator(), pid);
    try testing.expectEqualStrings("keepassxc", names[0]);
    try testing.expectEqualStrings("keepassxc", backend.processName(arena.allocator(), pid).?);
    const p: core.policy.Policy = .{ .builtin = Linux.policy_rules };
    try testing.expectEqual(core.policy.Level.deny, p.levelOfNames(names));
    // A gone process has no name.
    try testing.expectEqual(@as(usize, 0), backend.processNames(arena.allocator(), 0x7fff_fff0).len);
}

test "DisplayConfig silent for 200 ms: screenshot answers that the displays are unreadable, without acting" {
    const testing = std.testing;
    const PrivateBus = @import("linux/wire/dbus_test.zig").PrivateBus;
    var b: PrivateBus = undefined;
    b.start() catch |e| if (e == error.FileNotFound) return error.SkipZigTest else return e;
    defer b.stop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // A Mutter that owns DisplayConfig and never answers.
    var mutter = try dbus.Connection.open(testing.allocator, b.address, 2000);
    defer mutter.deinit();
    try testing.expect(try mutter.requestName(arena.allocator(), "org.gnome.Mutter.DisplayConfig", 1000));
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("DBUS_SESSION_BUS_ADDRESS", b.address);

    var backend: Linux = .initWith(testing.allocator, testing.io, .{});
    defer backend.deinit();
    backend.detected.family = .gnome;
    backend.gnome = gnome.Desktop.open(testing.allocator, testing.io, &map) orelse return error.NoSessionBus;
    const Server = core.mcp.Server(Linux, core.tools.all);
    var server: Server = .init(testing.allocator, testing.io, &backend, .{});
    defer server.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const t0 = @import("linux/wire/sock.zig").nowNs();
    try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"screenshot\",\"arguments\":{}}}", &out.writer);
    const took_ms = (@import("linux/wire/sock.zig").nowNs() - t0) / std.time.ns_per_ms;
    try testing.expect(std.mem.indexOf(u8, out.written(), gnome_displays.unresponsive) != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"isError\":true") != null);
    try testing.expect(took_ms >= 200 and took_ms < 1000);
}

test "an extension of another version names both versions in the refusal of every tool that depends on it" {
    const testing = std.testing;
    const PrivateBus = @import("linux/wire/dbus_test.zig").PrivateBus;
    const extension = @import("linux/gnome/extension.zig");
    var b: PrivateBus = undefined;
    b.start() catch |e| if (e == error.FileNotFound) return error.SkipZigTest else return e;
    defer b.stop();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // A Shell that owns both names and serves an extension of another
    // version.
    var fake = try dbus.Connection.open(testing.allocator, b.address, 2000);
    defer fake.deinit();
    try testing.expect(try fake.requestName(arena.allocator(), shell.shell_name, 1000));
    try testing.expect(try fake.requestName(arena.allocator(), shell.bus_name, 1000));
    const Serve = struct {
        fn run(c: *dbus.Connection) void {
            var sa: std.heap.ArenaAllocator = .init(testing.allocator);
            defer sa.deinit();
            while (true) {
                const m = (c.next(sa.allocator(), 2000) catch return) orelse return;
                if (m.header.kind != .call) continue;
                if (std.mem.eql(u8, m.header.member orelse "", "Version")) {
                    c.reply(sa.allocator(), m, .{@as([]const u8, "0.0.1+0badc0de")}) catch return;
                    return;
                }
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Serve.run, .{&fake});
    var map: std.process.Environ.Map = .init(testing.allocator);
    defer map.deinit();
    try map.put("DBUS_SESSION_BUS_ADDRESS", b.address);

    var backend: Linux = .initWith(testing.allocator, testing.io, .{});
    defer backend.deinit();
    backend.detected = .{ .family = .gnome, .wayland = true, .compositor = "GNOME Shell", .version = "51.1", .supported = true, .remote_desktop = true };
    backend.gnome = gnome.Desktop.open(testing.allocator, testing.io, &map) orelse return error.NoSessionBus;
    t.join();
    backend.compose();
    const want = "Extension GNOME de version 0.0.1+0badc0de, serveur " ++ extension.version ++ " : relance neo-compute setup puis reconnecte-toi.";
    try testing.expectEqualStrings(want, backend.caps.refusal("window_list").?);
    try testing.expectEqualStrings(want, backend.caps.refusal("cursor_position").?);
    // Through the dispatcher, without acting.
    const Server = core.mcp.Server(Linux, core.tools.all);
    var server: Server = .init(testing.allocator, testing.io, &backend, .{});
    defer server.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try server.handleMessage("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"window_list\",\"arguments\":{}}}", &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), want) != null);
}
