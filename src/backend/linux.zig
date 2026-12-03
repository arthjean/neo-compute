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
const gnome_input = @import("linux/gnome/input.zig");
const killswitch = @import("linux/gnome/killswitch.zig");
const ei = @import("linux/wire/ei.zig");
const sock = @import("linux/wire/sock.zig");
const screencast = @import("linux/gnome/screencast.zig");
const gnome_clipboard = @import("linux/gnome/clipboard.zig");
const foreground = @import("linux/gnome/foreground.zig");
const desk_mod = @import("linux/desk.zig");
const Desk = desk_mod.Desk;
const kde = @import("linux/kde/desktop.zig");
const kde_killswitch = @import("linux/kde/killswitch.zig");
const kde_screenshot = @import("linux/kde/screenshot.zig");
const kde_clipboard = @import("linux/kde/clipboard.zig");
const kde_label = @import("linux/kde/label.zig");
const evdev = @import("linux/common/evdev.zig");
const wlr = @import("linux/wlroots/desktop.zig");
const wlr_input = @import("linux/wlroots/input.zig");
const wlr_killswitch = @import("linux/wlroots/killswitch.zig");
const wlr_capture = @import("linux/wlroots/capture.zig");
const wlr_guardian = @import("linux/wlroots/guardian.zig");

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
    /// How the running `type` sends its text (US-092, decision 0014 D9):
    /// through the layout's keys, or, when the layout lacks one of its
    /// characters, all of it through the Shell's input method, so that
    /// one queue keeps its order. Cleared with the gap.
    text_route: enum { keys, input_method } = .keys,
    /// Characters and keys the running tool sent, for the interruption
    /// message.
    typed: u32 = 0,
    text_buf: [384]u8 = undefined,
    /// Return and Tab keys of the input method's route that the client did
    /// not answer within the extension's 150 ms (a field that reports no
    /// surrounding text); the selftest reads it.
    keys_unanswered: u32 = 0,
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
    /// The KDE desktop: its persistent KWin script (US-106). On the heap:
    /// the script's channel thread holds its address.
    kde: ?*kde.Desktop = null,
    /// The wlroots desktop: foreign-toplevel, sway's IPC, the outputs
    /// (US-111), and the capture on its connection (US-122).
    wlr: ?*wlr.Desktop = null,
    wlr_cap: wlr_capture.Capture = .{},
    /// Real input under wlroots (US-110) and its kill switch (US-121).
    wl_input: ?*wlr_input.Input = null,
    wlr_kill: ?*wlr_killswitch.KillSwitch = null,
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
    /// The last scan of the focused window found a password field: under
    /// labwc its place on the screen is unknown (US-122).
    scan_focused_secret: bool = false,
    /// Scratch of the password scan, kept until the next scan.
    scan_arena: std.heap.ArenaAllocator,
    /// Real mouse and keyboard (EP-024), opened at the first input action.
    input: ?*gnome_input.Input = null,
    /// The physical kill switch (US-094): without it no input goes out
    /// (FR-53).
    kill: ?*killswitch.KillSwitch = null,
    /// The kill switch under KDE (US-107).
    kde_kill: ?*kde_killswitch.KillSwitch = null,
    /// The pause shortcut, which input refuses to send under KDE (FR-12).
    rearm: ?keys.Combo = null,
    /// `--physical-input evdev` (P2, P3): the user's mice and touchpads,
    /// read by the kill switch. Without it real input is refused under KDE.
    pointers: ?*evdev.Scan = null,
    physical_input: PhysicalInput = .off,
    /// Where `--physical-input evdev` looks for pointers; a selftest points
    /// it at an empty folder to play a machine without a readable one.
    input_dir: []const u8 = "/dev/input",
    /// `startIndicator` was called: the kill switch shows the label.
    label: bool = false,
    /// libpipewire, loaded at start (P7): without it, no capture (US-097).
    pipewire: ?screencast.Lib = null,
    /// GNOME's ScreenCast streams, opened at the first capture (US-097).
    cast: ?*screencast.ScreenCast = null,
    /// The human control the kill switch shares, for the pause of a
    /// sharing the user stopped (D11).
    control: ?*core.control.Control = null,
    /// The user stopped the screen sharing from GNOME's indicator: the
    /// pause answers why until the re-arm (D11).
    share_stopped: bool = false,
    /// Pixels of a window frame resampled to its physical size.
    window_pixels: std.ArrayList(u8) = .empty,
    /// Under KDE: the connection ScreenShot2 is asked through, and the
    /// memory of the last image (US-108).
    shot_bus: ?dbus.Connection = null,
    shot_arena: std.heap.ArenaAllocator = undefined,
    shot_arena_live: bool = false,
    /// The damage count each display's last look for changes saw.
    look_damage: [8]u64 = @splat(0),
    /// The screen's changes over each watched window, counted from the
    /// damage of its display's stream (`windowEvents`).
    window_damage: [8]WindowDamage = @splat(.{}),
    damage_scratch: [256]screencast.Region = undefined,
    /// GNOME's clipboard, its RemoteDesktop session opened at the first
    /// use (US-098).
    clip: ?*gnome_clipboard.Clipboard = null,
    /// KDE's clipboard through ext-data-control (US-108).
    kde_clip: ?*kde_clipboard.Clipboard = null,
    /// The foreground guard of the background mode (US-101): the kill
    /// switch's thread hears the focus changes and acts through it.
    fg: foreground.Foreground,

    pub const Options = struct {
        /// The library dlopen loads for keyboard layouts.
        xkb_library: [:0]const u8 = xkb.library_name,
        /// The library dlopen loads for ScreenCast's frames.
        pipewire_library: [:0]const u8 = screencast.library_name,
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
        var self: Linux = .{ .windows = .init(gpa), .io = io, .gpa = gpa, .detect_arena = .init(gpa), .call_arena = .init(gpa), .scan_arena = .init(gpa), .session = options.session, .fg = .{ .io = io } };
        self.xkb = xkb.Lib.load(options.xkb_library);
        self.caps.keyboard = self.xkb != null;
        self.pipewire = screencast.Lib.load(options.pipewire_library);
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
        if (self.detected.family == .wlroots and !self.detected.x11_only) {
            if (self.gpa.create(wlr.Desktop)) |w| {
                w.open(self.gpa, self.io, map);
                self.wlr = w;
            } else |_| {}
        }
        if (self.detected.family == .kde and !self.detected.x11_only) {
            if (self.gpa.create(kde.Desktop)) |k| {
                k.open(self.gpa, self.io, map);
                self.kde = k;
            } else |_| {}
        }
        self.compose();
    }

    fn compose(self: *Linux) void {
        const status: shell.Status = if (self.gnome) |g| g.status else .absent;
        const script: kde.Status = if (self.kde) |k| k.status else .refused;
        const physical: detect.Physical = switch (self.physical_input) {
            .off => .off,
            .evdev => if (self.pointers != null and self.pointers.?.len > 0) .evdev else .unreadable,
            .simulated => if (self.pointers != null and self.pointers.?.len > 0) .simulated else .unreadable,
        };
        self.caps = detect.compose(self.detected, self.xkb != null, .{ .status = status, .pipewire = self.pipewire != null, .script = script, .physical = physical });
    }

    /// Where the user's gestures are read from (`--physical-input`).
    pub const PhysicalInput = enum { off, evdev, simulated };

    /// P12: the refusal of `--physical-input simulated` outside a test
    /// bench, or in a build without the test hooks.
    pub const simulated_refused = "--physical-input simulated est réservé aux bancs de test.";

    /// Whether `--physical-input simulated` may start here (P12).
    pub fn simulatedAllowed(env: *const std.process.Environ.Map) bool {
        return @import("build_options").test_hooks and evdev.inBench(env);
    }

    /// `--physical-input evdev` (P2, P3, US-130): opens the mice and
    /// touchpads udev marks and this process may read, never a keyboard,
    /// before the kill switch starts. Without one readable, the server
    /// says so on stderr and real input answers the udev rule's refusal.
    pub fn setPhysicalInput(self: *Linux, mode: PhysicalInput) void {
        self.physical_input = mode;
        if (mode != .evdev) if (self.pointers) |sc| {
            sc.close();
            self.gpa.destroy(sc);
            self.pointers = null;
        };
        if (mode == .evdev and self.pointers == null) {
            const sc = self.gpa.create(evdev.Scan) catch return self.compose();
            sc.* = .{};
            evdev.scan(sc, self.input_dir, "/run/udev/data", self.pointerExtent());
            self.pointers = sc;
            if (sc.len == 0) {
                std.debug.print("neo-compute: --physical-input evdev: no readable mouse or touchpad ({d} refused by permissions, {d} with keyboard keys left unread): real input is refused\n", .{ sc.unreadable, sc.keyboards });
            } else for (sc.slice()) |d| std.debug.print("neo-compute: physical input from {s} ({s})\n", .{ d.path(), d.name() });
        }
        // P12: a FIFO the bench writes evdev records into, in a
        // `-Dtest-hooks` build only.
        if (mode == .simulated and self.pointers == null and @import("build_options").test_hooks) {
            const sc = self.gpa.create(evdev.Scan) catch return self.compose();
            sc.* = .{};
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            if (self.session) |env| if (evdev.simulatedPath(&buf, env, std.os.linux.getpid())) |path| {
                if (!evdev.simulated(sc, path)) std.debug.print("neo-compute: --physical-input simulated: cannot create {s}\n", .{path});
            };
            self.pointers = sc;
        }
        self.compose();
    }

    /// The logical size of the desktop an absolute pointer maps onto.
    fn pointerExtent(self: *Linux) [2]f32 {
        if (self.wlr) |w| if (w.extent()) |e| return e;
        if (self.kde) |k| if (k.currentLayout()) |l| if (l.len > 0) {
            var w: i32 = 0;
            var h: i32 = 0;
            for (l.monitors[0..l.len]) |m| {
                w = @max(w, m.logical.x + m.logical.w);
                h = @max(h, m.logical.y + m.logical.h);
            }
            if (w > 0 and h > 0) return .{ @floatFromInt(w), @floatFromInt(h) };
        };
        return .{ 1920, 1080 };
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

    /// US-112, P3: the background mode needs the stacking order no wlroots
    /// protocol gives; the server refuses to start in it.
    pub fn backgroundRefusal(self: *Linux) ?[]const u8 {
        const w = self.wlr orelse return null;
        return std.fmt.bufPrint(&self.text_buf, detect.no_background_wlroots, .{w.compositor.name()}) catch detect.no_background_wlroots;
    }

    /// `neo-compute bench` (US-115): what `all` runs, the refusal of the
    /// desktop scenarios outside a test session, and the scenarios, run in
    /// a gnome test session by `zig build bench`.
    pub const bench_all = @import("linux/gnome/bench.zig").all;
    pub const benchSession = @import("linux/gnome/bench.zig").session;
    pub const benchScenario = @import("linux/gnome/bench.zig").run;

    /// `neo-compute selftest` in a test session (EP-021).
    pub const selftest = @import("linux/selftest.zig").run;

    /// `neo-compute selftest --background` in a gnome test session
    /// (EP-026): the background mode against a covered fixture, under a
    /// decoy and a witness.
    pub const selftestBackground = @import("linux/gnome/selftest_background.zig").run;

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

    /// `neo-compute capture-probe` (US-095, A25).
    pub const captureProbe = @import("linux/gnome/capture_probe.zig").run;

    /// `neo-compute token-probe` (US-101): where a focus change comes from.
    pub const tokenProbe = @import("linux/gnome/token_probe.zig").run;
    /// US-116: the eval harness's agent in a gnome test session.
    pub const evalAgent = @import("linux/gnome/eval_agent.zig").run;

    /// `neo-compute occlusion-probe linux` (US-114, A31): whether the tree
    /// of a covered Chrome follows the actions sent to it.
    pub const occlusionProbe = @import("linux/common/occlusion_probe.zig").run;

    /// `neo-compute kde-probe` (US-105, A27, A28, A41): what KWin gives
    /// this server without a dialog, and the physical pointer by
    /// subtraction.
    pub const kdeProbe = @import("linux/kde/kde_probe.zig").run;

    /// US-107: the release guardian of KWin's EI input, which `main` forks
    /// at start under KDE, before any thread and before any filter (P9).
    /// under wlroots the release guardian of its virtual input (US-121).
    pub fn startGuardian(env: *const std.process.Environ.Map) void {
        @import("linux/kde/eis_guard.zig").start(env);
        wlr_guardian.start(env);
    }

    /// The policy file and the audit folder (US-070): XDG base
    /// directories, the audit folder created with mode 0700.
    pub const places = xdg.places;

    /// One server per display (US-072, FR-14): a `flock` in
    /// `$XDG_RUNTIME_DIR/neo-compute/`.
    pub const acquireInstance = instance.acquire;

    /// The built-in rules of the Linux policy (decision 0014, P8).
    pub const policy_rules: []const core.policy.Rule = &@import("linux/policy_rules.zig").rules;

    pub fn deinit(self: *Linux) void {
        self.stopKillSwitch();
        if (self.pointers) |sc| {
            sc.close();
            self.gpa.destroy(sc);
        }
        self.pointers = null;
        if (self.input) |in| {
            in.deinit();
            self.gpa.destroy(in);
        }
        self.input = null;
        if (self.wl_input) |in| {
            in.deinit();
            self.gpa.destroy(in);
        }
        self.wl_input = null;
        if (self.cast) |sc| {
            sc.deinit();
            self.gpa.destroy(sc);
        }
        self.cast = null;
        if (self.clip) |cb| {
            cb.deinit();
            self.gpa.destroy(cb);
        }
        self.clip = null;
        if (self.kde_clip) |cb| {
            cb.deinit();
            self.gpa.destroy(cb);
        }
        self.kde_clip = null;
        // libpipewire stays loaded: its threads may outlive the stream
        // they served by a few instructions.
        self.window_pixels.deinit(self.gpa);
        if (self.shot_bus) |*b| b.deinit();
        if (self.shot_arena_live) self.shot_arena.deinit();
        if (self.xkb) |lib| _ = std.c.dlclose(lib.handle);
        if (self.gnome) |*g| g.deinit();
        if (self.kde) |k| {
            k.deinit();
            self.gpa.destroy(k);
        }
        self.kde = null;
        if (self.wlr) |w| {
            self.wlr_cap.deinit(w);
            w.deinit();
            self.gpa.destroy(w);
        }
        self.wlr = null;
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

    /// The session's desktop, without any check.
    fn desk(self: *Linux) ?Desk {
        if (self.gnome) |*g| return .{ .gnome = g };
        if (self.kde) |k| return .{ .kde = k };
        if (self.wlr) |w| if (w.connected()) return .{ .wlroots = w };
        return null;
    }

    /// The desktop for capability `c`, or null: the refusal is set when
    /// the session cannot offer it, nothing when another family will (its
    /// methods are gaps for now).
    fn desktop(self: *Linux, need: ?capabilities.Cap) ?Desk {
        if (self.caps.x11_only) {
            if (self.refused == null) self.refused = capabilities.x11_text;
            return null;
        }
        const d = self.desk() orelse {
            if (need) |c| if (self.caps.refusalOf(c) != null) self.refuse(c);
            return null;
        };
        const c = need orelse return d;
        if (!self.caps.has(c)) {
            switch (d) {
                // The extension may have come (a test session's Shell
                // restart) or gone since the table was composed.
                .gnome => |g| if (g.peer() != null) self.compose(),
                .kde, .wlroots => {},
            }
            if (!self.caps.has(c)) {
                self.refuse(c);
                return null;
            }
        }
        return d;
    }

    /// After a failed call: the helper's status may have changed, and the
    /// tool says why it stopped.
    fn deskFailed(self: *Linux, d: Desk, c: capabilities.Cap) void {
        switch (d) {
            .gnome => |g| self.gnomeFailed(g, c),
            .kde => |k| if (k.takeFailure()) {
                // The script went (KWin restarted) or KWin is stuck.
                if (k.status != .ready) self.compose();
                if (self.refused == null) self.refused = self.caps.refusalOf(c) orelse kde_silent;
            },
            .wlroots => |w| if (w.takeFailure()) {
                if (self.refused == null) self.refused = w.why;
            },
        }
    }

    const kde_silent = "Le script KWin de neo-compute ne répond pas : réessaie dans un instant.";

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

    /// Clears the gap before a tool runs, and pauses first when the user
    /// stopped the screen sharing since the last tool (D11): the dispatcher
    /// reads the pause right after.
    pub fn clearGap(self: *Linux) void {
        self.missing = null;
        self.refused = null;
        self.text_route = .keys;
        self.typed = 0;
        self.checkSharing();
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

    /// The re-arm shortcut under GNOME: Ctrl+Alt+Shift+R is GNOME's screen
    /// recorder (`show-screen-recording-ui`), which Mutter will not let
    /// anyone grab again (decision 0014, Arthur's answer of 2026-11-22).
    pub const gnome_rearm: keys.Combo = .{ .mods = .{ .ctrl = true, .alt = true, .shift = true }, .key = .{ .char = 'n' } };

    /// The default re-arm shortcut of this session (`--rearm-key` names
    /// another).
    pub fn defaultRearm(self: *const Linux) keys.Combo {
        return if (self.detected.family == .gnome) gnome_rearm else core.control.default_rearm;
    }

    /// FR-59: the refusal of input and capture on a locked screen, worded
    /// as the Windows one of an inactive session.
    pub const locked_text = "Injection refusée par GNOME (écran verrouillé ou session inactive) : réessaie quand le bureau est accessible.";

    /// The label is the extension's, shown by the kill switch's thread from
    /// the control state (US-094).
    pub fn startIndicator(self: *Linux, control: *core.control.Control, rearm: keys.Combo) void {
        _ = .{ control, rearm };
        self.label = true;
    }

    pub fn stopIndicator(self: *Linux) void {
        _ = self;
    }

    /// Starts the GNOME kill switch's thread (US-094). Other families have
    /// none yet: their input stays refused (FR-53).
    pub fn startKillSwitch(self: *Linux, control: *core.control.Control, rearm: keys.Combo) void {
        self.control = control;
        if (self.kde) |k| return self.startKdeKill(control, rearm, k);
        if (self.wlr != null) return self.startWlrKill(control);
        if (self.gnome == null or self.kill != null) return;
        const in = self.inputOf() orelse return;
        const ks = self.gpa.create(killswitch.KillSwitch) catch return;
        in.epoch = &control.epoch;
        ks.init(self.gpa, self.io, self.session.?, control, in, rearm, self.label);
        // The kill switch's thread holds these addresses: the backend no
        // longer moves once its kill switch starts.
        ks.fg = &self.fg;
        ks.start() catch |e| {
            std.debug.print("neo-compute: kill switch unavailable ({t}): real input is refused\n", .{e});
            self.gpa.destroy(ks);
            return;
        };
        // Read before each event (US-094): a trip, a lock or a lost
        // subscription stops an action between two of its events.
        in.cancel = &control.cancel;
        in.locked = &ks.locked;
        in.armed = &ks.armed;
        self.fg.listening = &ks.armed;
        self.kill = ks;
    }

    fn startKdeKill(self: *Linux, control: *core.control.Control, rearm: keys.Combo, k: *kde.Desktop) void {
        if (self.kde_kill != null or k.status != .ready) return;
        const in = self.inputOf() orelse return;
        const ks = self.gpa.create(kde_killswitch.KillSwitch) catch return;
        in.epoch = &control.epoch;
        ks.init(self.gpa, self.io, self.session.?, control, in, &k.channel, rearm);
        // The guard, the label and the pointers are set before the thread
        // reads them.
        ks.fg = &self.fg;
        if (self.pointers) |sc| if (sc.len > 0) {
            ks.pointers = sc;
        };
        if (self.label) if (self.gpa.create(kde_label.Label)) |l| {
            l.* = .init(self.gpa, self.session.?);
            ks.label = l;
        } else |_| {};
        ks.start() catch |e| {
            if (ks.label) |l| {
                l.deinit();
                self.gpa.destroy(l);
            }
            std.debug.print("neo-compute: kill switch unavailable ({t}): real input is refused\n", .{e});
            self.gpa.destroy(ks);
            return;
        };
        in.cancel = &control.cancel;
        in.locked = &ks.locked;
        in.armed = &ks.armed;
        in.reserved = rearm;
        self.rearm = rearm;
        self.kde_kill = ks;
        self.fg.listening = &ks.armed;
    }

    /// Under wlroots (US-121, US-112): the lock, the system dialogs and
    /// the label always; armed for real input only with a physical source
    /// to read (P3).
    fn startWlrKill(self: *Linux, control: *core.control.Control) void {
        if (self.wlr_kill != null) return;
        const in = self.wlrInputOf() orelse return;
        const ks = self.gpa.create(wlr_killswitch.KillSwitch) catch return;
        ks.init(self.gpa, self.io, self.session.?, control, in);
        in.epoch = &control.epoch;
        if (self.pointers) |sc| if (sc.len > 0) {
            ks.pointers = sc;
        };
        if (self.label) if (self.gpa.create(kde_label.Label)) |l| {
            l.* = .init(self.gpa, self.session.?);
            ks.label = l;
        } else |_| {};
        ks.start() catch |e| {
            if (ks.label) |l| {
                l.deinit();
                self.gpa.destroy(l);
            }
            std.debug.print("neo-compute: kill switch unavailable ({t}): real input is refused\n", .{e});
            self.gpa.destroy(ks);
            return;
        };
        in.cancel = &control.cancel;
        in.locked = &ks.locked;
        in.armed = &ks.armed;
        self.wlr_kill = ks;
    }

    pub fn stopKillSwitch(self: *Linux) void {
        if (self.wlr_kill) |ks| {
            if (self.wl_input) |in| {
                in.locked = null;
                in.armed = null;
            }
            ks.deinit();
            if (ks.label) |l| {
                l.deinit();
                self.gpa.destroy(l);
            }
            self.gpa.destroy(ks);
            self.wlr_kill = null;
        }
        if (self.kde_kill) |ks| {
            if (self.input) |in| {
                in.locked = null;
                in.armed = null;
                in.reserved = null;
            }
            self.fg.listening = null;
            ks.deinit();
            if (ks.label) |l| {
                l.deinit();
                self.gpa.destroy(l);
            }
            self.gpa.destroy(ks);
            self.kde_kill = null;
        }
        const ks = self.kill orelse return;
        if (self.input) |in| {
            in.locked = null;
            in.armed = null;
        }
        ks.deinit();
        self.fg.listening = null;
        self.gpa.destroy(ks);
        self.kill = null;
    }

    /// A pause the kill switch set itself: while the extension is gone,
    /// input answers why (P1).
    pub fn pausedMessage(self: *Linux) ?[]const u8 {
        if (self.share_stopped) return screencast.stopped_text;
        if (self.wlr_kill) |ks| return if (ks.locked.load(.acquire)) self.lockedText() else null;
        if (self.kde_kill) |ks| {
            if (ks.locked.load(.acquire)) return locked_text_kde;
            return if (ks.lost.load(.acquire)) detect.no_kill_switch_kde else null;
        }
        const ks = self.kill orelse return null;
        // A lock disables the extension (unlock-dialog mode): the lock is
        // what the user must hear of.
        if (ks.locked.load(.acquire)) return locked_text;
        return if (ks.lost.load(.acquire)) detect.no_kill_switch else null;
    }

    fn inputOf(self: *Linux) ?*gnome_input.Input {
        if (self.input) |in| return in;
        const env = self.session orelse return null;
        const in = self.gpa.create(gnome_input.Input) catch return null;
        in.* = .init(self.gpa, self.io, env, self.xkb);
        if (self.kde != null) in.source = .kwin;
        self.input = in;
        return in;
    }

    /// Whether the screen is locked: the kill switch follows
    /// ActiveChanged; without it, the Shell is asked.
    fn screenLocked(self: *Linux) bool {
        if (self.kill) |ks| return ks.locked.load(.acquire);
        if (self.wlr_kill) |ks| return ks.locked.load(.acquire);
        if (self.kde_kill) |ks| return ks.locked.load(.acquire);
        const g = if (self.gnome) |*g| g else return false;
        return g.screenLocked() orelse false;
    }

    /// The input of capability `c`, or null with the refusal set: no
    /// extension (P1), no kill switch subscribed (FR-53), a locked screen
    /// (FR-59).
    fn inputFor(self: *Linux, c: capabilities.Cap) ?*gnome_input.Input {
        _ = self.desktop(c) orelse {
            if (self.refused == null) self.gap("input");
            return null;
        };
        if (self.kde != null) return self.kdeInput();
        if (self.wlr != null) {
            _ = self.wlrInput() orelse return null;
            // The facade's GNOME paths never run under wlroots.
            return null;
        }
        const ks = self.kill orelse {
            self.refused = detect.no_kill_switch;
            return null;
        };
        // Locking disables the extension too (the unlock-dialog session
        // mode): the lock is named first.
        if (ks.locked.load(.acquire)) {
            self.refused = locked_text;
            return null;
        }
        if (!ks.armed.load(.acquire)) {
            self.refused = detect.no_kill_switch;
            return null;
        }
        return self.inputOf();
    }

    /// Under KDE: the kill switch armed, no lock, no system dialog active
    /// (US-107, P9).
    fn kdeInput(self: *Linux) ?*gnome_input.Input {
        const ks = self.kde_kill orelse {
            self.refused = detect.no_kill_switch_kde;
            return null;
        };
        if (ks.locked.load(.acquire)) {
            self.refused = locked_text_kde;
            return null;
        }
        if (!ks.armed.load(.acquire)) {
            self.refused = detect.no_kill_switch_kde;
            return null;
        }
        var name_buf: [96]u8 = undefined;
        if (ks.systemDialog(&name_buf)) |name| {
            self.refused = std.fmt.bufPrint(&self.text_buf, system_dialog_text, .{name}) catch "Un dialogue système est ouvert : réponds-y toi-même. Aucune action exécutée.";
            return null;
        }
        return self.inputOf();
    }

    /// FR-59 under wlroots, worded as the other families' (A47).
    fn lockedText(self: *const Linux) []const u8 {
        const w = self.wlr orelse return locked_text_wlroots[2];
        return locked_text_wlroots[@backingInt(w.compositor)];
    }

    pub const locked_text_wlroots = [_][]const u8{
        "Injection refusée par sway (écran verrouillé ou session inactive) : réessaie quand le bureau est accessible.",
        "Injection refusée par labwc (écran verrouillé ou session inactive) : réessaie quand le bureau est accessible.",
        "Injection refusée par le compositeur (écran verrouillé ou session inactive) : réessaie quand le bureau est accessible.",
    };

    fn wlrInputOf(self: *Linux) ?*wlr_input.Input {
        if (self.wl_input) |in| return in;
        const env = self.session orelse return null;
        const in = self.gpa.create(wlr_input.Input) catch return null;
        in.* = .init(self.gpa, self.io, env, self.xkb);
        if (self.wlr) |w| if (w.extent()) |e| {
            in.extent = e;
        };
        self.wl_input = in;
        return in;
    }

    /// Under wlroots: the capability (P3), the kill switch armed, the
    /// guardian running, no lock, no system dialog active (US-110, US-112,
    /// US-121).
    fn wlrInput(self: *Linux) ?*wlr_input.Input {
        const ks = self.wlr_kill orelse {
            if (self.refused == null) self.refused = self.caps.refusalOf(.pointer) orelse wlr_guardian.absent_text;
            return null;
        };
        if (ks.locked.load(.acquire)) {
            self.refused = self.lockedText();
            return null;
        }
        if (!ks.armed.load(.acquire)) {
            self.refused = self.caps.refusalOf(.pointer) orelse detect.unreadable_pointers;
            return null;
        }
        if (!wlr_guardian.running()) {
            self.refused = wlr_guardian.absent_text;
            return null;
        }
        var name_buf: [96]u8 = undefined;
        if (ks.systemDialog(&name_buf)) |name| {
            self.refused = std.fmt.bufPrint(&self.text_buf, system_dialog_text, .{name}) catch "Un dialogue système est ouvert : réponds-y toi-même. Aucune action exécutée.";
            return null;
        }
        const in = self.wlrInputOf() orelse return null;
        if (self.wlr.?.extent()) |e| in.extent = e;
        return in;
    }

    /// The refusal a failed wlroots input call leaves.
    fn wlrFailed(self: *Linux, in: *wlr_input.Input, e: input.InputError) input.InputError {
        if (e == error.Unmappable) return e;
        if (self.refused == null) self.refused = switch (in.fail) {
            .none, .closed, .suspended => wlr_input.closed_text,
            .open => if (!wlr_guardian.running()) wlr_guardian.absent_text else wlr_input.open_failed_text,
            .keymap => wlr_input.keymap_text,
            .halted => self.pausedMessage() orelse core.control.paused_message,
            .reserved => reserved_text,
        };
        return error.InputBlocked;
    }

    /// The same combination, an ASCII letter in either case: `N` is Shift
    /// and `n` (`ctrl+alt+N` presses `ctrl+alt+shift+n`).
    pub fn sameCombo(a: keys.Combo, b: keys.Combo) bool {
        const na = folded(a);
        const nb = folded(b);
        return @as(u4, @bitCast(na.mods)) == @as(u4, @bitCast(nb.mods)) and std.meta.eql(na.key, nb.key);
    }

    fn folded(c: keys.Combo) keys.Combo {
        var out = c;
        if (c.key == .char and c.key.char < 0x80 and std.ascii.isUpper(@intCast(c.key.char))) {
            out.key = .{ .char = std.ascii.toLower(@intCast(c.key.char)) };
            out.mods.shift = true;
        }
        return out;
    }

    /// US-119's refusal while a system dialog is active.
    pub const system_dialog_text = "Un dialogue système est ouvert ({s}) : réponds-y toi-même. Aucune action exécutée.";
    pub const locked_text_kde = "Injection refusée par KDE (écran verrouillé ou session inactive) : réessaie quand le bureau est accessible.";
    /// FR-12 under KDE: a press of the pause shortcut is never the server's.
    pub const reserved_text = "Combinaison réservée au raccourci de pause de neo-compute : refusée.";

    /// Where a new session's priming motion goes: where the pointer is.
    fn primeAt(self: *Linux, in: *gnome_input.Input) ?[2]f32 {
        if (!in.needsPrime()) return null;
        return self.desk().?.pointerLogical();
    }

    /// The refusal a failed input call leaves.
    fn inputFailed(self: *Linux, in: *gnome_input.Input, e: input.InputError) input.InputError {
        if (e == error.Unmappable) return e;
        if (self.refused == null) self.refused = switch (in.fail) {
            .none, .closed => gnome_input.closed_text,
            // Under KDE the release guardian says why it gave no stream.
            .open => if (in.source == .kwin and in.guard_why.len > 0) in.guard_why else gnome_input.open_failed_text,
            .suspended => ei.suspended_text,
            .keymap => gnome_input.keymap_text,
            // The dispatcher answers a trip with the pause; a lock or a
            // lost extension names itself.
            .halted => self.pausedMessage() orelse core.control.paused_message,
            .reserved => reserved_text,
        };
        return error.InputBlocked;
    }

    /// FR-07, US-093: every held key and button released through EI, then
    /// the session stopped.
    pub fn releaseAllInputs(self: *Linux) void {
        if (self.input) |in| in.releaseAll();
        if (self.wl_input) |in| in.releaseAll();
    }

    /// Real pointer events through EI (US-090): physical pixels become
    /// stage points (logical, A29).
    pub fn sendMouse(self: *Linux, events: []const input.MouseEvent) input.InputError!void {
        if (self.wlr != null) return self.wlrMouse(events);
        const in = self.inputFor(.pointer) orelse return error.InputBlocked;
        const g = self.desk().?;
        var buf: [16]gnome_input.Input.Mouse = undefined;
        var n: usize = 0;
        for (events, 0..) |e, i| {
            if (n == buf.len) {
                in.mouse(buf[0..n], self.primeAt(in)) catch |err| return self.inputFailed(in, err);
                n = 0;
            }
            const m: gnome_input.Input.Mouse = switch (e) {
                .move => |p| .{ .move = g.toLogical(p) orelse {
                    self.deskFailed(g, .pointer);
                    if (self.refused == null) self.refused = gnome_displays.unresponsive;
                    return error.InputBlocked;
                } },
                .down => |b| .{ .down = b },
                .up => |b| .{ .up = b },
                .wheel => |w| .{ .wheel = .{ .horizontal = w.horizontal, .clicks = w.clicks } },
            };
            // The first motion of an action without a held button goes
            // alone and is read back before any button: Mutter applies GNOME's pointer barriers to EI's
            // absolute motions, and from a pointer on the hot corner's one
            // axis stays (measured from (0, 0): (192, 135) read (0, 135)).
            if (i == 0 and m == .move and !in.buttonHeld()) {
                try self.sendChecked(in, m.move);
                continue;
            }
            buf[n] = m;
            n += 1;
        }
        if (n > 0) in.mouse(buf[0..n], self.primeAt(in)) catch |err| return self.inputFailed(in, err);
    }

    /// Under wlroots: physical pixels to layout points, absolute motions.
    fn wlrMouse(self: *Linux, events: []const input.MouseEvent) input.InputError!void {
        _ = self.desktop(.pointer) orelse {
            if (self.refused == null) self.gap("input");
            return error.InputBlocked;
        };
        const in = self.wlrInput() orelse return error.InputBlocked;
        const g = self.desk().?;
        var buf: [16]wlr_input.Mouse = undefined;
        var n: usize = 0;
        for (events) |e| {
            if (n == buf.len) {
                in.mouse(buf[0..n]) catch |err| return self.wlrFailed(in, err);
                n = 0;
            }
            buf[n] = switch (e) {
                .move => |p| .{ .move = g.toLogical(p) orelse {
                    self.deskFailed(g, .pointer);
                    if (self.refused == null) self.refused = gnome_displays.unresponsive;
                    return error.InputBlocked;
                } },
                .down => |b| .{ .down = b },
                .up => |b| .{ .up = b },
                .wheel => |w| .{ .wheel = .{ .horizontal = w.horizontal, .clicks = w.clicks } },
            };
            n += 1;
        }
        if (n > 0) in.mouse(buf[0..n]) catch |err| return self.wlrFailed(in, err);
    }

    /// Logical pixels below a display's top-left corner where a motion
    /// leaves the hot corner without touching its barriers.
    const hot_corner_exit = 64;

    /// One motion, read back through the extension and sent once more when
    /// the pointer stopped short of it: the second one starts off the
    /// barriers.
    fn sendChecked(self: *Linux, in: *gnome_input.Input, p: [2]f32) input.InputError!void {
        const g = self.desk().?;
        // On a top-left corner of a display the pointer sits against the
        // hot corner's two barriers: a motion that pushes into one of them
        // opens the Overview. It first slides down along the edge, which
        // crosses neither.
        if (g.pointerLogical()) |q| if (g.currentLayout()) |l| for (l.slice()) |m| {
            const left: f32 = @floatFromInt(m.logical.x);
            const top: f32 = @floatFromInt(m.logical.y);
            if (q[0] - left < 1 and q[1] - top < 1 and q[0] >= left and q[1] >= top) {
                in.mouse(&.{.{ .move = .{ q[0], top + hot_corner_exit } }}, self.primeAt(in)) catch |err| return self.inputFailed(in, err);
                break;
            }
        };
        for (0..2) |_| {
            in.mouse(&.{.{ .move = p }}, self.primeAt(in)) catch |err| return self.inputFailed(in, err);
            // Mutter applies a motion well under a millisecond after it;
            // the readback waits 20 ms at most.
            const until = sock.nowNs() + 20 * std.time.ns_per_ms;
            while (true) {
                const q = g.pointerLogical() orelse return;
                if (@abs(q[0] - p[0]) <= 1 and @abs(q[1] - p[1]) <= 1) return;
                if (sock.nowNs() >= until) break;
                self.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
        }
    }

    /// `global.get_pointer()` converted to physical pixels (US-084), never
    /// through Orca's bus name (D5).
    pub fn cursorPosition(self: *Linux) [2]i32 {
        const g = self.desktop(.pointer_position) orelse {
            if (self.refused == null) self.gap("cursorPosition");
            return .{ 0, 0 };
        };
        return g.pointerPhysical() orelse {
            self.deskFailed(g, .pointer_position);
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

    /// A key or a combination through the layout the EI keyboard publishes
    /// (US-091).
    pub fn keyCombo(self: *Linux, combo: keys.Combo, action: input.KeyAction) input.InputError!void {
        try self.needKeyboard();
        if (self.wlr != null) {
            _ = self.desktop(.keyboard) orelse return error.InputBlocked;
            const in = self.wlrInput() orelse return error.InputBlocked;
            in.combo(combo, action) catch |e| return self.wlrFailed(in, e);
            self.typed += 1;
            return;
        }
        // Refused before any session opens; `Input.combo` compares the
        // resolved keys too, for a spelling this does not catch.
        if (self.kde != null and action != .release) if (self.rearm) |r| if (sameCombo(r, combo)) {
            self.refused = reserved_text;
            return error.InputBlocked;
        };
        const in = self.inputFor(.keyboard) orelse return error.InputBlocked;
        // The Return of a text on the input method's route keeps its place
        // behind the text before it.
        if (self.text_route == .input_method and action == .tap and !combo.mods.any() and combo.key == .key and combo.key.key == .enter) {
            if (self.kde != null) return self.viaText(in, '\n');
            return self.viaInputMethod('\n');
        }
        if (self.kde != null) in.textBarrier() catch |e| return self.inputFailed(in, e);
        in.combo(combo, action, self.primeAt(in)) catch |e| return self.inputFailed(in, e);
        self.typed += 1;
    }

    /// A pause after each character: the kill switch's Escape and the
    /// application's own reading keep up with the keys.
    pub const type_pace_ns = 2 * std.time.ns_per_ms;

    /// The pause at the end point of `left_click_drag` before the release.
    /// GTK 4 under Mutter dropped nothing in 10 of 20 drags released right
    /// after the last motion, and in none of 60 after a pause of 10 to
    /// 50 ms (decision 0014, EP-024 measures): the drag Mutter starts must
    /// reach the target before the button goes up.
    pub const drag_dwell_ns = 50 * std.time.ns_per_ms;

    /// One character: through the layout, or through the Shell's input
    /// method when `checkText` chose that route for the whole text, or for
    /// the one character `key` names outside the layout.
    pub fn typeText(self: *Linux, units: []const u16) input.InputError!void {
        try self.needKeyboard();
        if (self.wlr != null) {
            _ = self.desktop(.keyboard) orelse return error.InputBlocked;
            const in = self.wlrInput() orelse return error.InputBlocked;
            var wit = std.unicode.Utf16LeIterator.init(units);
            while (wit.nextCodepoint() catch return error.Unmappable) |cp| {
                in.char(cp) catch |e| return self.wlrFailed(in, e);
                self.typed += 1;
            }
            return;
        }
        const in = self.inputFor(.keyboard) orelse return error.InputBlocked;
        var it = std.unicode.Utf16LeIterator.init(units);
        while (it.nextCodepoint() catch return error.Unmappable) |cp| {
            if (self.text_route == .keys) {
                if (in.char(cp, self.primeAt(in))) |_| {
                    self.typed += 1;
                    continue;
                } else |e| if (e != error.Unmappable) return self.inputFailed(in, e);
            }
            if (self.kde != null) {
                try self.viaText(in, cp);
                continue;
            }
            try self.viaInputMethod(cp);
        }
    }

    /// KWin: one character through EI's text interface (A34), Return and
    /// Tab included. A key, even sent once KWin had committed the text
    /// before it, reached GTK after the commit that followed it (a client
    /// applies a commit at once and queues a key): committed, "\n" and
    /// "\t" keep their place, and a one-line field may drop them, as
    /// under GNOME. `key Return` still sends the key.
    fn viaText(self: *Linux, in: *gnome_input.Input, cp: u21) input.InputError!void {
        in.utf8(cp, self.primeAt(in)) catch |e| return self.inputFailed(in, e);
        self.typed += 1;
    }

    /// One character committed, or a Return or a Tab forwarded, through
    /// the Shell's input method: never an EI key, which IBus would hand on
    /// after the commits that follow it (decision 0014, A26 bis).
    fn viaInputMethod(self: *Linux, cp: u21) input.InputError!void {
        const g = &self.gnome.?;
        var buf: [4]u8 = undefined;
        const key: ?[2]u32 = switch (cp) {
            '\n' => .{ 0xff0d, 28 },
            '\t' => .{ 0xff09, 15 },
            else => null,
        };
        const status = if (key) |k| blk: {
            const got = g.forwardKey(k[0], k[1]) orelse break :blk null;
            if (!got[1]) self.keys_unanswered += 1;
            break :blk got[0];
        } else g.commitText(buf[0 .. std.unicode.utf8Encode(cp, &buf) catch return error.Unmappable]);
        const s = status orelse {
            self.gnomeFailed(g, .text);
            return error.InputBlocked;
        };
        if (s != .ready) {
            self.refused = self.textStopped(s);
            return error.InputBlocked;
        }
        self.typed += 1;
    }

    /// Why the input method takes no text (FR-06: the cause, then what to
    /// do).
    fn textCause(status: shell.TextInput) []const u8 {
        return switch (status) {
            .no_field => "aucun champ de texte Wayland n'a le focus de saisie (un bouton, une zone de dessin, une application X11) : clique dans un champ de texte, ou tape seulement les caractères de la disposition",
            .shell => "l'interface de GNOME Shell a le focus (vue d'ensemble, menu ou dialogue) : ferme-la, puis relance type",
            .no_window => "aucune fenêtre n'a le focus : appelle window_focus, puis relance type",
            .moved => "le champ a changé pendant l'envoi du dernier caractère, qui a pu arriver ailleurs : vérifie le champ avant de relancer type",
            else => "la méthode de saisie de GNOME Shell refuse le texte : relance type",
        };
    }

    fn textStopped(self: *Linux, status: shell.TextInput) []const u8 {
        const cause = textCause(status);
        const text = if (self.typed == 0)
            std.fmt.bufPrint(&self.text_buf, "Caractères absents de la disposition active, et {s}. Aucune touche envoyée.", .{cause})
        else
            std.fmt.bufPrint(&self.text_buf, "Saisie interrompue après {d} caractère{s} : {s}. Le reste du texte n'a pas été envoyé.", .{ self.typed, if (self.typed > 1) "s" else "", cause });
        return text catch "Saisie interrompue : la méthode de saisie de GNOME Shell refuse le texte. Le reste du texte n'a pas été envoyé.";
    }

    /// FR-51, US-091, US-092: before any key, a text the active layout
    /// covers goes through its keys; a text with a character it lacks goes
    /// whole through the Shell's input method, once it has a client's
    /// field to reach. Null when the text may go; the refusal otherwise.
    pub fn checkText(self: *Linux, arena: std.mem.Allocator, text: []const u8) ?[]const u8 {
        if (!self.caps.keyboard) return null;
        // wlroots: the characters the layout lacks become keys of the
        // virtual keyboard's keymap (US-110).
        if (self.wlr != null) {
            _ = self.desktop(.text) orelse return null;
            const in = self.wlrInput() orelse return null;
            const m = in.missing(arena, text) orelse return null;
            return in.addKeys(m.syms);
        }
        const in = self.inputFor(.keyboard) orelse return null;
        const m = in.missing(arena, text) orelse return null;
        if (self.caps.refusalOf(.text)) |why|
            return std.fmt.allocPrint(arena, "Caractères absents de la disposition {s} : {s}. {s}", .{ m.layout, m.chars, why }) catch why;
        // KWin: the whole text through EI's text interface. Its keys and
        // its text do not keep their order in a full Plasma session (a
        // space typed between two commits landed after the second, US-129).
        if (self.kde != null) {
            self.text_route = .input_method;
            return null;
        }
        const g = &self.gnome.?;
        const status = g.textInput() orelse {
            self.gnomeFailed(g, .text);
            return self.refused orelse "La méthode de saisie de GNOME Shell ne répond pas. Aucune touche envoyée.";
        };
        if (status == .ready) {
            self.text_route = .input_method;
            return null;
        }
        return std.fmt.allocPrint(arena, "Caractères absents de la disposition {s} : {s}, et {s}. Aucune touche envoyée.", .{ m.layout, m.chars, textCause(status) }) catch "Caractères absents de la disposition active. Aucune touche envoyée.";
    }

    /// No UIPI under Linux: every window of the session takes input. A
    /// window of another uid is refused by US-119.
    pub fn targetAt(self: *Linux, point: ?[2]i32) input.Target {
        _ = .{ self, point };
        return .ok;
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
            self.deskFailed(g, .screen_capture);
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

    // ---------------------------------------------------------------- ScreenCast (US-097)

    /// The ScreenCast reader, or null with the refusal set: no capture
    /// on a locked screen (FR-59), after the user stopped the sharing
    /// until the re-arm (D11), or without libpipewire.
    fn castFor(self: *Linux, c: capabilities.Cap) ?*screencast.ScreenCast {
        if (self.screenLocked()) {
            self.refused = locked_text;
            return null;
        }
        if (self.share_stopped) {
            self.refused = screencast.stopped_text;
            return null;
        }
        _ = self.desktop(c) orelse {
            if (self.refused == null) self.gap("capture");
            return null;
        };
        if (self.cast) |sc| return sc;
        const lib = if (self.pipewire) |*l| l else {
            self.refused = screencast.missing_text;
            return null;
        };
        const sc = self.gpa.create(screencast.ScreenCast) catch return null;
        sc.* = .init(self.gpa, self.io, self.session.?, lib);
        self.cast = sc;
        return sc;
    }

    /// A stream the server did not close ended: the user's stop, unless
    /// the screen locked or the window went (D11). The server then pauses
    /// as on its kill switch, and stays so until the physical re-arm.
    fn checkSharing(self: *Linux) void {
        if (self.share_stopped) {
            // Re-armed since: the next capture opens a new sharing.
            if (self.control) |ctl| if (!ctl.isPaused()) {
                self.share_stopped = false;
            };
            return;
        }
        const sc = self.cast orelse return;
        sc.pollClosed();
        if (!sc.unexpected.load(.acquire)) return;
        if (self.screenLocked()) {
            _ = sc.ended(self, windowGone);
            return;
        }
        if (!sc.ended(self, windowGone)) return;
        self.share_stopped = true;
        if (self.input) |in| in.releaseHeld();
        if (self.control) |ctl| ctl.pause();
    }

    fn windowGone(self: *Linux, id: u64) bool {
        const g = self.desk() orelse return true;
        const list = g.windows(self.scratch()) orelse return false;
        for (list) |w| if (w.id == id) return false;
        return true;
    }

    /// The connector of display `index`.
    fn connectorOf(self: *Linux, index: usize) ?[]const u8 {
        const g = self.desk() orelse return null;
        const l = g.currentLayout() orelse return null;
        if (index >= l.len) return null;
        return l.monitors[index].name();
    }

    fn shotFailed(self: *Linux, sc: *screencast.ScreenCast, shot: screencast.Shot) []const u8 {
        const why = switch (shot) {
            .ok => unreachable,
            .stopped => screencast.stopped_text,
            .ended => blk: {
                // The user's stop, or a lock: either says so now.
                self.checkSharing();
                break :blk self.pausedMessage() orelse if (self.screenLocked()) locked_text else sc.why;
            },
            .failed => |m| m,
        };
        if (self.refused == null) self.refused = why;
        return why;
    }

    /// The last frame ScreenCast gave of display `index` (US-097): the
    /// stream stays open, and a static screen sends no frame.
    pub fn capture(self: *Linux, index: usize, arena: std.mem.Allocator) display.CaptureResult {
        if (self.kde != null) return self.kdeCapture(index, arena);
        if (self.wlr != null) return self.wlrCapture(index);
        const sc = self.castFor(.screen_capture) orelse return .{ .failed = self.refused orelse "unavailable" };
        const connector = self.connectorOf(index) orelse return .{ .failed = gnome_displays.unresponsive };
        const shot = sc.monitor(index, connector);
        const f = switch (shot) {
            .ok => |f| f,
            else => return .{ .failed = self.shotFailed(sc, shot) },
        };
        return .{ .frame = .{ .pixels = f.pixels, .width = f.width, .height = f.height, .stride = f.stride, .fresh = f.fresh } };
    }

    /// What changed on display `index` since the previous look: the
    /// regions Mutter's damage metadata named for the frames that came
    /// since, in global physical pixels (US-096); a still screen sends no
    /// frame. `area` is the core's; the regions are the whole display's.
    pub fn changes(self: *Linux, index: usize, arena: std.mem.Allocator, area: ?display.Rect) display.CaptureResult {
        _ = area;
        // ScreenShot2 and wlroots' copies give no damage: the whole display
        // is new.
        if (self.kde != null or self.wlr != null) {
            var got = if (self.wlr != null) self.wlrCapture(index) else self.kdeCapture(index, arena);
            switch (got) {
                .frame => |*f| f.dirty = arena.dupe(display.Rect, &.{self.displays()[index].rect}) catch &.{},
                .failed => {},
            }
            return got;
        }
        const sc = self.castFor(.screen_capture) orelse return .{ .failed = self.refused orelse "unavailable" };
        const connector = self.connectorOf(index) orelse return .{ .failed = gnome_displays.unresponsive };
        const list = self.displays();
        if (index >= list.len or index >= self.look_damage.len) return .{ .failed = gnome_displays.unresponsive };
        const shot = sc.look(index, connector);
        const f = switch (shot) {
            .ok => |f| f,
            else => return .{ .failed = self.shotFailed(sc, shot) },
        };
        const origin = list[index].rect;
        const d = sc.damageSince(index, self.look_damage[index], &self.damage_scratch) orelse return .{ .failed = self.shotFailed(sc, .ended) };
        self.look_damage[index] = d.seq;
        const dirty: []const display.Rect = if (d.whole)
            arena.dupe(display.Rect, &.{origin}) catch &.{}
        else blk: {
            const out = arena.alloc(display.Rect, d.regions.len) catch break :blk &.{origin};
            for (d.regions, out) |r, *o| o.* = .{ .x = origin.x + r.x, .y = origin.y + r.y, .w = r.w, .h = r.h };
            break :blk out;
        };
        return .{ .frame = .{ .pixels = f.pixels, .width = f.width, .height = f.height, .stride = f.stride, .fresh = f.fresh or dirty.len > 0, .dirty = dirty } };
    }

    /// One window as ScreenCast's RecordWindow gives it (US-097): its own
    /// pixels, whatever covers it, at its physical size. Mutter's image of
    /// a minimized window is wrong (audit 4.1): it is refused first.
    pub fn captureWindow(self: *Linux, handle: u64) display.WindowCapture {
        if (!self.known(handle)) return .closed;
        if (self.kde != null) return self.kdeCaptureWindow(handle);
        if (self.wlr != null) return self.wlrCaptureWindow(handle);
        const sc = self.castFor(.window_capture) orelse return .failed;
        const s = self.findWindow(self.scratch(), handle, .window_list) orelse return if (self.gapped()) .failed else .closed;
        if (s.w.minimized) return .minimized;
        const shot = sc.window(s.w.id);
        const f = switch (shot) {
            .ok => |f| f,
            .ended => return if (self.windowGone(s.w.id)) .closed else blk: {
                _ = self.shotFailed(sc, shot);
                break :blk .failed;
            },
            else => {
                _ = self.shotFailed(sc, shot);
                return .failed;
            },
        };
        const frame = self.windowFrame(f, s.w, s.rect) orelse return .failed;
        return .{ .ok = .{ .frame = frame, .rect = s.rect } };
    }

    /// ScreenShot2's bus connection, opened once; null with the refusal set
    /// (a locked screen, no session bus).
    fn shotBus(self: *Linux, c: capabilities.Cap) ?*dbus.Connection {
        if (self.screenLocked()) {
            self.refused = locked_text_kde;
            return null;
        }
        _ = self.desktop(c) orelse {
            if (self.refused == null) self.gap("capture");
            return null;
        };
        if (self.shot_bus == null) self.shot_bus = dbus.Connection.session(self.gpa, self.session.?, 1000) catch {
            self.refused = kde_screenshot.refused_text;
            return null;
        };
        if (!self.shot_arena_live) {
            self.shot_arena = .init(self.gpa);
            self.shot_arena_live = true;
        }
        _ = self.shot_arena.reset(.retain_capacity);
        return &self.shot_bus.?;
    }

    /// A screen through ScreenShot2's CaptureScreen (US-108): the pixels
    /// come through a pipe, without the label's surface
    /// (`hide-caller-windows`, A43).
    fn kdeCapture(self: *Linux, index: usize, arena: std.mem.Allocator) display.CaptureResult {
        _ = arena;
        const bus = self.shotBus(.screen_capture) orelse return .{ .failed = self.refused orelse "unavailable" };
        const k = self.kde.?;
        const l = k.currentLayout() orelse return .{ .failed = kde_silent };
        if (index >= l.len) return .{ .failed = gnome_displays.unresponsive };
        const img = kde_screenshot.screen(self.shot_arena.allocator(), bus, l.monitors[index].name()) catch |e| return .{ .failed = kde_screenshot.failedText(e) };
        return .{ .frame = .{ .pixels = img.pixels, .width = img.width, .height = img.height, .stride = img.stride, .fresh = true } };
    }

    /// A window through CaptureWindow, covered or minimized: with its
    /// decoration and without its shadow, the image is its frame
    /// (`frameGeometry`); a larger one is cropped to it.
    fn kdeCaptureWindow(self: *Linux, handle: u64) display.WindowCapture {
        const bus = self.shotBus(.window_capture) orelse return .failed;
        const s = self.findWindow(self.scratch(), handle, .window_list) orelse return if (self.gapped()) .failed else .closed;
        const k = self.kde.?;
        const uuid = k.uuidOf(s.w.id) orelse return .closed;
        const img = kde_screenshot.window(self.shot_arena.allocator(), bus, uuid) catch |e| {
            // KWin refuses a window that went meanwhile.
            if (e == error.Refused and self.windowGone(s.w.id)) return .closed;
            self.refused = kde_screenshot.failedText(e);
            return .failed;
        };
        const w: u32 = @intCast(@max(1, s.rect.w));
        const h: u32 = @intCast(@max(1, s.rect.h));
        const cw = @min(w, img.width);
        const ch = @min(h, img.height);
        // A shadow, when KWin adds one anyway, surrounds the frame evenly.
        const ox = (img.width - cw) / 2;
        const oy = (img.height - ch) / 2;
        const base = @as(usize, oy) * img.stride + @as(usize, ox) * 4;
        return .{ .ok = .{ .frame = .{ .pixels = img.pixels[base..], .width = cw, .height = ch, .stride = img.stride }, .rect = .{ .x = s.rect.x, .y = s.rect.y, .w = @intCast(cw), .h = @intCast(ch) } } };
    }

    /// The wlroots desktop for capture `c`, or null with the refusal set:
    /// none on a locked screen (FR-59).
    fn wlrFor(self: *Linux, c: capabilities.Cap) ?*wlr.Desktop {
        if (self.screenLocked()) {
            self.refused = self.lockedText();
            return null;
        }
        const d = self.desktop(c) orelse {
            if (self.refused == null) self.gap("capture");
            return null;
        };
        return d.wlroots;
    }

    pub const labwc_password_text = "Capture de l'écran refusée sous labwc : la fenêtre active contient un champ mot de passe dont la position est inconnue. Capture la fenêtre avec window.";

    /// A display through ext-image-copy-capture, else wlr-screencopy
    /// (US-122). Without window geometry (labwc) a password field of the
    /// active window cannot be placed: the capture is refused.
    fn wlrCapture(self: *Linux, index: usize) display.CaptureResult {
        const w = self.wlrFor(.screen_capture) orelse return .{ .failed = self.refused orelse "unavailable" };
        if (!w.geometry() and self.scan_focused_secret) {
            self.refused = labwc_password_text;
            return .{ .failed = labwc_password_text };
        }
        const img = self.wlr_cap.screen(w, index) catch |e| {
            self.refused = wlr_capture.describe(e);
            return .{ .failed = self.refused.? };
        };
        return .{ .frame = .{ .pixels = img.pixels, .width = img.width, .height = img.height, .stride = img.stride, .fresh = true } };
    }

    /// A window's own pixels, covered or not, through a source of its
    /// foreign-toplevel handle (US-122). Without geometry its rectangle is
    /// its image's, at the origin: AT-SPI's rectangles are relative to it.
    fn wlrCaptureWindow(self: *Linux, handle: u64) display.WindowCapture {
        const w = self.wlrFor(.window_capture) orelse return .failed;
        const s = self.findWindow(self.scratch(), handle, .window_list) orelse return if (self.gapped()) .failed else .closed;
        if (s.w.minimized) return .minimized;
        const ext = w.extHandleOf(s.w.id) orelse return .closed;
        const img = self.wlr_cap.window(w, ext) catch |e| {
            if (e == error.Stopped and self.windowGone(s.w.id)) return .closed;
            self.refused = wlr_capture.describe(e);
            return .failed;
        };
        const rect: display.Rect = if (w.geometry()) s.rect else .{ .x = 0, .y = 0, .w = @intCast(img.width), .h = @intCast(img.height) };
        const cw: u32 = @intCast(@max(1, @min(rect.w, @as(i32, @intCast(img.width)))));
        const ch: u32 = @intCast(@max(1, @min(rect.h, @as(i32, @intCast(img.height)))));
        return .{ .ok = .{ .frame = .{ .pixels = img.pixels, .width = cw, .height = ch, .stride = img.stride }, .rect = .{ .x = rect.x, .y = rect.y, .w = @intCast(cw), .h = @intCast(ch) } } };
    }

    /// Which of the two scales the window's image is at: the one whose
    /// width lands nearest the image's extent on the row through the
    /// frame's middle (the last pixel whose alpha is not zero).
    fn imageScale(f: screencast.Frame, crop: screencast.Region, w: shell.Window, a: f64, b: f64) f64 {
        if (@abs(a - b) < 0.01) return a;
        const bw: f64 = @floatFromInt(w.buffer.w);
        const lo = @min(a, b);
        const mid: f64 = @as(f64, @floatFromInt(w.frame.y - w.buffer.y)) + @as(f64, @floatFromInt(w.frame.h)) / 2;
        // A frame above its buffer has no row of its own to read there.
        if (mid < 0) return a;
        const y: usize = @intCast(crop.y + @as(i32, @intFromFloat(mid * lo)));
        if (y >= f.height) return a;
        const row = f.pixels[y * f.stride ..];
        const end: usize = @min(f.width, @as(usize, @intCast(crop.x)) + @as(usize, @intFromFloat(@ceil(bw * @max(a, b)))) + 2);
        var x = end;
        while (x > 0) : (x -= 1) if (row[(x - 1) * 4 + 3] != 0) break;
        const extent: f64 = @floatFromInt(@as(i64, @intCast(x)) - crop.x);
        return if (@abs(extent - bw * a) <= @abs(extent - bw * b)) a else b;
    }

    /// A window stream's image cropped to the window's frame, at the frame's
    /// physical size. Mutter sizes a window stream for the largest the
    /// window may grow and writes the window's image at the top-left
    /// corner, zeros (alpha included) beyond it. The frame lies in that
    /// image at the buffer-relative offset of `frame`, times the image's
    /// scale, which is one of two: a single-surface window is its texture
    /// copied as it is (the `SPA_META_VideoCrop` size, client-side shadows
    /// included), any other is painted off screen at the actor's resource
    /// scale, the display's scale rounded up, while the crop still gives the
    /// texture's size (Mutter 51.1, `meta_window_actor_paint_to_bitmap`). The
    /// image's extent tells which. An image at another scale than the
    /// frame's is resampled, nearest pixel.
    fn windowFrame(self: *Linux, f: screencast.Frame, w: shell.Window, rect: display.Rect) ?display.Frame {
        if (rect.w <= 0 or rect.h <= 0 or f.width == 0 or f.height == 0 or w.buffer.w <= 0 or w.buffer.h <= 0 or w.frame.w <= 0) return null;
        const crop: screencast.Region = f.crop orelse .{ .x = 0, .y = 0, .w = @intCast(f.width), .h = @intCast(f.height) };
        if (crop.x < 0 or crop.y < 0 or crop.w <= 0 or crop.h <= 0) return null;
        const bw: f64 = @floatFromInt(w.buffer.w);
        const texture_scale = @as(f64, @floatFromInt(crop.w)) / bw;
        const resource_scale = @ceil(@as(f64, @floatFromInt(rect.w)) / @as(f64, @floatFromInt(w.frame.w)) - 0.01);
        const k = imageScale(f, crop, w, texture_scale, resource_scale);
        const kx = k;
        const ky = k;
        const sx0: u32 = @intCast(crop.x + @as(i32, @intFromFloat(@max(0, @round(@as(f64, @floatFromInt(w.frame.x - w.buffer.x)) * kx)))));
        const sy0: u32 = @intCast(crop.y + @as(i32, @intFromFloat(@max(0, @round(@as(f64, @floatFromInt(w.frame.y - w.buffer.y)) * ky)))));
        if (sx0 >= f.width or sy0 >= f.height) return null;
        const sw: u32 = @min(f.width - sx0, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(w.frame.w)) * kx))));
        const sh: u32 = @min(f.height - sy0, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(w.frame.h)) * ky))));
        if (sw == 0 or sh == 0) return null;
        const dw: u32 = @intCast(rect.w);
        const dh: u32 = @intCast(rect.h);
        const base = @as(usize, sy0) * f.stride + @as(usize, sx0) * 4;
        // The buffer's scale is its display's: the frame as it is.
        if (sw == dw and sh == dh) return .{ .pixels = f.pixels[base..], .width = dw, .height = dh, .stride = f.stride };
        self.window_pixels.resize(self.gpa, @as(usize, dw) * dh * 4) catch return null;
        const out = self.window_pixels.items;
        for (0..dh) |y| {
            const sy = @min(sh - 1, @as(u32, @intCast(y * sh / dh)));
            const row = f.pixels[base + sy * f.stride ..];
            for (0..dw) |x| {
                const sx = @min(sw - 1, @as(u32, @intCast(x * sw / dw)));
                out[(y * dw + x) * 4 ..][0..4].* = row[sx * 4 ..][0..4].*;
            }
        }
        return .{ .pixels = out, .width = dw, .height = dh, .stride = @as(usize, dw) * 4 };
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
        self.scan_focused_secret = false;
        const a = self.scan_arena.allocator();
        // Without the extension no window is known (reduced mode, PRD edge
        // case 3): the scan fails, which refuses a window's image only.
        if (window == null and !self.caps.has(.window_list)) return;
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
        const tree = ax.read(a, link, w.win.pid, w.win.place(), self.space(), .{ .window = w.win, .values = false }) catch return;
        self.secrets = tree.secrets;
        self.scan = if (tree.partial or tree.truncated or tree.secret_unknown > 0) .failed else .ok;
        if (window == null) self.scan_focused_secret = tree.secrets.len > 0 or tree.secret_unknown > 0;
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
            self.deskFailed(g, c);
            return null;
        };
        desk_mod.sweep(&self.windows, arena, list);
        const out = arena.alloc(Seen, list.len) catch return null;
        var id_buf: [32]u8 = undefined;
        for (list, out) |w, *o| o.* = .{
            .w = w,
            .handle = self.windows.handleOf(g.idText(&id_buf, w.id)) catch return null,
            .rect = g.physical(w.frame),
        };
        return out;
    }

    /// The window a handle names now, or null when it closed.
    fn findWindow(self: *Linux, arena: std.mem.Allocator, handle: u64, c: capabilities.Cap) ?Seen {
        const id = desk_mod.idOf(self.windows.idOf(handle) orelse return null) orelse return null;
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
        if (stack) |to| to.* = if (self.wlr != null) &.{} else try self.layersOf(arena, seen);
        return out.items;
    }

    /// A window Mutter suspended (hidden for 3.8 s, audit 5.2) draws
    /// nothing, unless a ScreenCast stream records it: the stream makes its
    /// client draw again, though Mutter still reports it suspended
    /// (measured, decision 0014). Only an unrecorded one is `suspended`.
    /// Under Mutter a minimized Chromium window's tree is one action
    /// behind, as a covered one's (US-114, decision 0014).
    pub fn minimizedChromiumLags(self: *const Linux) bool {
        _ = self;
        return true;
    }

    /// A Chromium or Electron process: `resources.pak` beside its
    /// executable (A46). Under Mutter, its covered or minimized window's
    /// tree stops following the page (US-114, decision 0014).
    fn chromiumPid(arena: std.mem.Allocator, pid: u32) bool {
        if (pid == 0) return false;
        const exe = std.fmt.allocPrint(arena, "/proc/{d}/exe", .{pid}) catch return false;
        return launch.chromiumDir(arena, exe) != null;
    }

    fn layersOf(self: *const Linux, arena: std.mem.Allocator, seen: []const Seen) error{OutOfMemory}![]const display.Layer {
        var out: std.ArrayList(display.Layer) = .empty;
        for (seen) |s| {
            // A minimized window of this desktop is a layer too: the core
            // judges its tree (US-114), and it covers nothing.
            const here = s.w.on_active_workspace or s.w.workspace == -1;
            if (!gnome.shown(s.w) and !(s.w.minimized and here)) continue;
            const recorded = if (self.cast) |sc| sc.recording(s.w.id) else false;
            try out.append(arena, .{
                .handle = s.handle,
                .rect = s.rect,
                .outer = s.rect,
                .counted = !shell.popup(s.w),
                .minimized = s.w.minimized,
                .suspended = s.w.suspend_state == shell.suspended and !recorded,
                .chromium = chromiumPid(arena, s.w.pid),
                // KWin keeps drawing a covered client (US-109); Mutter only
                // one a capture stream records (US-114).
                .draws_covered = recorded or self.detected.family == .kde,
            });
        }
        return out.items;
    }

    pub fn windowLayers(self: *Linux, arena: std.mem.Allocator) []const display.Layer {
        // No stacking order under wlroots (D1): nothing is occluded.
        if (self.wlr != null) return &.{};
        const seen = self.readWindows(arena, .window_list) orelse return &.{};
        return self.layersOf(arena, seen) catch &.{};
    }

    pub fn visibleWindows(self: *Linux, arena: std.mem.Allocator) error{OutOfMemory}![]const display.VisibleWindow {
        // The policy's deny rectangles in reduced mode (PRD edge case 3): no
        // window is known, and a screenshot still goes out (US-097).
        if (!self.caps.has(.window_list)) return &.{};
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

    /// The change counter of `window`: its application's AT-SPI events
    /// (US-088), plus, while its display's ScreenCast stream is open, the
    /// frames whose damage touches its frame (US-096). The screen tells of
    /// what accessibility never reports: a canvas, a video, a game.
    pub fn windowEvents(self: *Linux, window: u64) ?u64 {
        const events = self.atspiEvents(window);
        const damage = self.damageOver(window) orelse return events;
        return (events orelse 0) +% damage *% 0x9E3779B97F4A7C15;
    }

    fn atspiEvents(self: *Linux, window: u64) ?u64 {
        const ax = self.accessOf() orelse return null;
        if (ax.linkedCounter(window)) |n| return n;
        const a = self.scratch();
        const w = self.winOf(a, window) orelse return null;
        return ax.counter(a, w.win);
    }

    const WindowDamage = struct { handle: u64 = 0, display: usize = 0, seen: u64 = 0, count: u64 = 0, used_ns: u64 = 0 };

    /// Frames whose damage touched `window` since it was first watched;
    /// null when no stream watches its display.
    fn damageOver(self: *Linux, window: u64) ?u64 {
        const sc = self.cast orelse return null;
        if (self.screenLocked() or self.share_stopped) return null;
        const rect = self.windowRect(window) orelse return null;
        const list = self.displays();
        const index = display.displayAt(list, rect.x + @divTrunc(rect.w, 2), rect.y + @divTrunc(rect.h, 2)) orelse return null;
        if (!sc.watching(index)) return null;
        const slot = blk: {
            var oldest = &self.window_damage[0];
            for (&self.window_damage) |*d| {
                if (d.handle == window and d.display == index) break :blk d;
                if (d.used_ns < oldest.used_ns) oldest = d;
            }
            // First watched now: only what comes from here counts.
            oldest.* = .{ .handle = window, .display = index, .seen = (sc.damageSince(index, std.math.maxInt(u64), &.{}) orelse return null).seq };
            break :blk oldest;
        };
        slot.used_ns = sock.nowNs();
        const d = sc.damageSince(index, slot.seen, &self.damage_scratch) orelse return null;
        slot.seen = d.seq;
        const origin = list[index].rect;
        const touched = d.whole or for (d.regions) |r| {
            const g: display.Rect = .{ .x = origin.x + r.x, .y = origin.y + r.y, .w = r.w, .h = r.h };
            if (g.intersects(rect)) break true;
        } else false;
        if (touched) slot.count += 1;
        return slot.count;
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
        const g = self.desk().?;
        const focused = g.activate(s.w.id) orelse {
            self.deskFailed(g, .window_manage);
            return .refused;
        };
        return if (focused) .ok else .refused;
    }

    pub fn windowPlacement(self: *Linux, handle: u64) ?display.Placement {
        if (!self.known(handle)) return null;
        const s = self.findWindow(self.scratch(), handle, .window_manage) orelse return null;
        return .{ .frame = s.rect, .pid = s.w.pid, .minimized = s.w.minimized, .maximized = s.w.maximized, .elevated = false };
    }

    fn setResult(self: *Linux, g: Desk, r: desk_mod.Set) display.SetResult {
        return switch (r) {
            .ok => |b| .{ .ok = g.physical(b) },
            .closed => .closed,
            .failed => blk: {
                self.deskFailed(g, .window_manage);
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
        const g = self.desk().?;
        if (g == .wlroots and !g.wlroots.geometry()) {
            self.refused = wlr.no_placement_labwc;
            return .failed;
        }
        return self.setResult(g, g.place(s.w.id, g.logical(frame)));
    }

    /// Under KDE a window restored outside the background mode is also
    /// raised, still without being activated (US-106).
    pub fn showWindow(self: *Linux, handle: u64, state: display.ShowState, activate: bool) display.SetResult {
        if (!self.known(handle)) return .closed;
        const s = self.findWindow(self.scratch(), handle, .window_manage) orelse return if (self.gapped()) .failed else .closed;
        const g = self.desk().?;
        return switch (g) {
            .kde => |k| self.setResult(g, switch (k.setStateRaised(s.w.id, @tagName(state), activate and state == .normal)) {
                .ok => |b| .{ .ok = b },
                .closed => .closed,
                .failed => .failed,
            }),
            .gnome, .wlroots => self.setResult(g, g.setState(s.w.id, @tagName(state))),
        };
    }

    pub fn closeWindow(self: *Linux, handle: u64) display.SetResult {
        if (!self.known(handle)) return .closed;
        const s = self.findWindow(self.scratch(), handle, .window_manage) orelse return if (self.gapped()) .failed else .closed;
        const g = self.desk().?;
        const found = g.close(s.w.id) orelse {
            self.deskFailed(g, .window_manage);
            return .failed;
        };
        return if (found) .{ .ok = s.rect } else .closed;
    }

    // ---------------------------------------------------------------- foreground guard

    /// Arms the foreground guard for the action that begins (US-101): from
    /// now on the kill switch's thread gives the focus back when a window
    /// of the session's target takes it with no gesture of the user.
    /// Without that thread, the dispatcher's look after the action still
    /// restores. Never a gap: the guard is the dispatcher's, not the tool's.
    pub fn guardArm(self: *Linux, watch: *guard.Watch) void {
        self.armGuard(watch, null);
    }

    /// Leaves the guard armed for `ms` after the action ended
    /// (`guard.linger_ms`): a dialog may come once the tool returned.
    pub fn guardLinger(self: *Linux, watch: *guard.Watch, ms: u32) void {
        self.armGuard(watch, ms);
    }

    fn armGuard(self: *Linux, watch: *guard.Watch, ms: ?u32) void {
        const g = self.desk() orelse return;
        const list = g.windows(self.scratch()) orelse {
            switch (g) {
                .gnome => |x| x.failure = null,
                .kde => |x| _ = x.takeFailure(),
                .wlroots => |x| _ = x.takeFailure(),
            }
            return;
        };
        var w: foreground.Foreground.Windows = .{ .prev_id = 0, .home_pid = 0, .target_pid = 0 };
        const prev = desk_mod.idOf(self.windows.idOf(watch.prev) orelse return) orelse return;
        const target: ?u64 = if (watch.target != 0) if (self.windows.idOf(watch.target)) |t| desk_mod.idOf(t) else null else null;
        for (list) |win| {
            if (win.id == prev) {
                w.prev_id = win.id;
                w.home_pid = win.pid;
            }
            if (target != null and win.id == target.?) w.target_pid = win.pid;
        }
        if (w.prev_id == 0) return;
        // Under KDE the kill switch's thread activates by UUID.
        if (self.kde_kill) |ks| if (self.kde.?.uuidOf(w.prev_id)) |uuid| ks.setHome(w.prev_id, uuid);
        self.fg.arm(watch, w, ms);
    }

    /// Disarms it, once a restoration in progress has ended. Whether a
    /// gesture of the user changed the focused window since shortly before
    /// the action began; null without the kill switch's channel.
    pub fn guardDisarm(self: *Linux) ?bool {
        return self.fg.disarm();
    }

    /// Gives the focus back to `window` (US-101): Main.activateWindow,
    /// without injected input. Never a refusal of the tool it follows.
    pub fn restoreForeground(self: *Linux, window: u64) bool {
        const g = self.desk() orelse return false;
        const id = desk_mod.idOf(self.windows.idOf(window) orelse return false) orelse return false;
        const focused = g.activate(id) orelse {
            switch (g) {
                .gnome => |x| x.failure = null,
                .kde => |x| _ = x.takeFailure(),
                .wlroots => |x| _ = x.takeFailure(),
            }
            return false;
        };
        return focused;
    }

    // ---------------------------------------------------------------- processes

    /// The base name of the process's executable (US-070).
    pub fn processName(self: *Linux, arena: std.mem.Allocator, pid: u32) ?[]const u8 {
        return proc.exeName(arena, self.io, pid);
    }

    /// The executable, the application id of the cgroup and the Flatpak
    /// id of the process, for the policy (US-070, D8).
    pub fn processNames(self: *Linux, arena: std.mem.Allocator, pid: u32) []const []const u8 {
        // US-099: started by the launcher without a scope, the process
        // sits in its cgroup; its executable alone names it.
        return proc.namesOf(arena, self.io, pid, !launch.launchedUnscoped(pid));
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
        if (self.desk() == null) return .{};
        return .{ .ctx = self, .convert = toPhysical };
    }

    fn toPhysical(ctx: ?*const anyopaque, r: display.Rect) display.Rect {
        const self: *Linux = @ptrCast(@alignCast(@constCast(ctx.?)));
        const g = self.desk() orelse return r;
        return g.physical(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
    }

    const Target = struct { win: atspi.Win, seen: Seen };

    fn targetOf(s: Seen) Target {
        return .{ .seen = s, .win = .{
            .handle = s.handle,
            .pid = s.w.pid,
            .title = s.w.title,
            .frame = .{ .x = s.w.frame.x, .y = s.w.frame.y, .w = s.w.frame.w, .h = s.w.frame.h },
            .buffer = if (s.w.buffer.w > 0 and s.w.buffer.h > 0) .{ .x = s.w.buffer.x, .y = s.w.buffer.y, .w = s.w.buffer.w, .h = s.w.buffer.h } else null,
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
        var tree = ax.read(arena, root, t.win.pid, t.win.place(), self.space(), .{ .window = t.win }) catch |e| return .{ .err = dbus.describe(e) };
        tree.chromium_no_a11y = ax.chromiumWithoutA11y(arena, root, tree);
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
        return .{ .ok = .{ .window = t.win.handle, .elements = elements.items, .roots = roots.items, .partial = partial, .web_text = web, .chromium_no_a11y = first.chromium_no_a11y } };
    }

    pub fn uiSubtree(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64, request: uitree.Request) uitree.SubtreeResult {
        _ = request;
        const ax = self.accessOf() orelse return .{ .failed = self.access_why };
        const t = self.winOf(arena, window) orelse return .gone;
        const f = ax.find(arena, key) orelse return .gone;
        const tree = ax.read(arena, f.ref, f.info.pid, t.win.place(), self.space(), .{}) catch |e| return .{ .failed = dbus.describe(e) };
        if (tree.elements.len == 0) return .gone;
        return .{ .ok = .{ .window = window, .elements = tree.elements, .partial = tree.partial } };
    }

    pub fn uiElement(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64) uitree.ElementResult {
        const ax = self.accessOf() orelse return .{ .failed = self.access_why };
        const t = self.winOf(arena, window) orelse return .gone;
        const f = ax.find(arena, key) orelse return .gone;
        const tree = ax.read(arena, f.ref, f.info.pid, t.win.place(), self.space(), .{ .depth = 0 }) catch |e| return .{ .failed = dbus.describe(e) };
        if (tree.elements.len == 0) return .gone;
        return .{ .ok = tree.elements[0] };
    }

    pub fn uiLive(self: *Linux, arena: std.mem.Allocator, window: u64, key: u64, read: uitree.LiveRead) uitree.LiveResult {
        const ax = self.accessOf() orelse return .{ .failed = self.access_why };
        const t = self.winOf(arena, window) orelse return .gone;
        return ax.live(arena, key, t.win.place(), self.space(), read);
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
        return ax.entries(arena, key, t.win.place(), self.space());
    }

    // ---------------------------------------------------------------- applications

    const entries_of = @import("linux/common/desktop.zig");
    const mime = @import("linux/common/mime.zig");
    const launch = @import("linux/common/launch.zig");

    /// US-099: the launcher process, which `main` creates at start, before
    /// any thread and before the seccomp filter of US-119 (P10, T9).
    pub const startLauncher = launch.start;

    const no_environment = "Linux : environnement de session inconnu, catalogue des applications illisible. Aucune action exécutée.";
    const out_of_memory = "Mémoire insuffisante : réessaie.";

    /// The desktop entries of the session, each listed one an application
    /// (US-099): its name in the session's language, its desktop file id
    /// without `.desktop`, and the executable the policy will see.
    pub fn appCatalog(self: *Linux, arena: std.mem.Allocator, cancel: *const std.atomic.Value(bool)) apps.CatalogResult {
        _ = cancel;
        const env = self.session orelse return .{ .err = no_environment };
        const entries = entries_of.enumerate(arena, env) catch return .{ .err = out_of_memory };
        const desktops = entries_of.currentDesktops(arena, env);
        var out: std.ArrayList(apps.App) = .empty;
        for (entries) |e| {
            if (!e.listed(arena, env, desktops)) continue;
            out.append(arena, .{
                .name = if (e.name.len > 0) e.name else e.appId(),
                .aumid = e.appId(),
                .packaged = false,
                .exe = entries_of.programName(arena, env, e),
            }) catch return .{ .err = out_of_memory };
        }
        return .{ .ok = out.items };
    }

    fn started(reply: launch.Reply) apps.Launch {
        return switch (reply) {
            .launched => |l| .{ .ok = l.pid },
            .refused => |m| .{ .unavailable = m },
        };
    }

    /// Asks the launcher for the entry: its id alone goes (P10), with the
    /// accessibility flag of US-113, which the launcher applies to a
    /// Chromium or Electron program only.
    pub fn launchApp(self: *Linux, arena: std.mem.Allocator, app: apps.App, show: apps.Show, cancel: *const std.atomic.Value(bool)) apps.Launch {
        _ = cancel;
        const id = std.mem.concat(arena, u8, &.{ app.aumid, ".desktop" }) catch return .{ .unavailable = out_of_memory };
        self.keepBehind(show);
        return self.launchedBy(started(launch.request(arena, .{ .id = id, .chromium_a11y = true })), show);
    }

    /// Mutter focuses every new window that brings no activation
    /// information (decision 0014, amendment of 2026-12-03: 19 and 20 of 20
    /// launches): in background mode, before the launcher starts anything,
    /// the extension is told to keep out of the focus the windows of every
    /// process the launcher starts until the launch's wait and the guard's
    /// linger are over (US-123). A gesture of the user to one of them ends
    /// it. The guard stays armed behind it.
    fn keepBehind(self: *Linux, show: apps.Show) void {
        if (show != .no_activate) return;
        const g = if (self.gnome) |*g| g else return;
        const pid = launch.launcherPid() orelse return;
        _ = g.keepBehind(pid, keep_behind_ms);
    }

    /// `app_launch` waits 10 s at most for the window, then the guard
    /// lingers `guard.linger_ms`.
    const keep_behind_ms = 10_000 + guard.linger_ms;

    /// The guard learns the launched process: a window of it that took the
    /// focus anyway is sent back behind the user's (US-101).
    fn launchedBy(self: *Linux, l: apps.Launch, show: apps.Show) apps.Launch {
        if (show == .no_activate) switch (l) {
            .ok => |pid| if (pid) |p| self.fg.launched(p),
            else => {},
        };
        return l;
    }

    pub fn appExe(self: *Linux, arena: std.mem.Allocator, app: apps.App) ?[]const u8 {
        const env = self.session orelse return null;
        const entries = entries_of.enumerate(arena, env) catch return null;
        const id = std.mem.concat(arena, u8, &.{ app.aumid, ".desktop" }) catch return null;
        return entries_of.programName(arena, env, entries_of.find(entries, id) orelse return null);
    }

    /// Opens a document with its default application (US-124): its type
    /// and that application read again from the file as it is now, then
    /// the launcher given the entry's id and the absolute path.
    pub fn openPath(self: *Linux, path: []const u8, show: apps.Show, cancel: *const std.atomic.Value(bool)) apps.Launch {
        _ = cancel;
        const env = self.session orelse return .{ .unavailable = no_environment };
        const arena = self.scratch();
        const doc = mime.document(arena, env, path);
        if (doc.kind == .missing) return .{ .unavailable = std.fmt.allocPrint(arena, "Introuvable : {s}. Vérifie le chemin d'un fichier ou d'un dossier existant.", .{path}) catch out_of_memory };
        if (doc.program) |what| return .{ .unavailable = core.launch.deniedMessage(arena, what) };
        const app = doc.app orelse return .{ .unavailable = core.launch.noApplication(arena, doc.type) };
        self.keepBehind(show);
        return self.launchedBy(started(launch.request(arena, .{ .id = app.id, .args = &.{doc.full}, .chromium_a11y = true })), show);
    }

    /// The application that opens files of extension `ext`, by its name
    /// alone; `pathInfo` reads the file itself, so the core does not ask.
    pub fn defaultApp(self: *Linux, arena: std.mem.Allocator, ext: []const u8) ?[]const u8 {
        const env = self.session orelse return null;
        const db = mime.Database.load(arena, env) catch return null;
        const t = db.byName(arena, std.mem.concat(arena, u8, &.{ "x", ext }) catch return null) orelse return null;
        const entries = entries_of.enumerate(arena, env) catch return null;
        const e = mime.defaultApp(arena, env, &db, entries, t) orelse return null;
        return entries_of.programName(arena, env, e) orelse e.appId();
    }

    /// What the path is, read from the file system: its type
    /// (shared-mime-info), whether it is a program, and the application
    /// its type opens with (US-124).
    pub fn pathInfo(self: *Linux, arena: std.mem.Allocator, path: []const u8) apps.PathInfo {
        const env = self.session orelse return .{ .kind = .missing, .full = path };
        const doc = mime.document(arena, env, path);
        return .{
            .kind = switch (doc.kind) {
                .file => .file,
                .directory => .directory,
                .missing => .missing,
            },
            .full = doc.full,
            .type = if (doc.kind == .missing) null else doc.type,
            .app = if (doc.app) |e| entries_of.programName(arena, env, e) orelse e.appId() else null,
            .program = doc.program,
        };
    }

    /// Extensions that run whatever the file's type: AppImages,
    /// self-extracting installers and desktop entries (FR-25).
    pub fn unsafeType(self: *Linux, ext: []const u8) bool {
        _ = self;
        for ([_][]const u8{ ".appimage", ".run", ".desktop" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
        return false;
    }

    /// No PATHEXT under Linux: the execute bit and the type of the file
    /// say what runs (`pathInfo`).
    pub fn pathExtensions(self: *Linux, arena: std.mem.Allocator) []const u8 {
        _ = .{ self, arena };
        return "";
    }

    // ---------------------------------------------------------------- clipboard

    /// GNOME's clipboard reader and writer, its thread started at the first
    /// use (US-098); null with the refusal set.
    fn clipboardOf(self: *Linux) ?*gnome_clipboard.Clipboard {
        if (self.screenLocked()) {
            self.refused = locked_text;
            return null;
        }
        _ = self.desktop(.clipboard) orelse {
            if (self.refused == null) self.gap("clipboard");
            return null;
        };
        if (self.clip) |cb| return cb;
        const cb = self.gpa.create(gnome_clipboard.Clipboard) catch return null;
        cb.* = .init(self.gpa, self.io, self.session.?);
        self.clip = cb;
        return cb;
    }

    /// The text of the clipboard's owner through Mutter's SelectionRead,
    /// 200 ms at most (US-098, A40).
    pub fn clipboardRead(self: *Linux, arena: std.mem.Allocator, max_chars: usize, cancel: *const std.atomic.Value(bool)) clipboard.Read {
        if (self.kde != null or self.wlr != null) {
            const k = self.kdeClipboard() orelse return .{ .failed = self.refused orelse "unavailable" };
            return k.read(arena, max_chars, cancel);
        }
        const cb = self.clipboardOf() orelse return .{ .failed = self.refused orelse "unavailable" };
        return cb.read(arena, max_chars, cancel);
    }

    /// Makes the server's RemoteDesktop session the owner of `text`,
    /// served to each application that pastes it (US-098).
    pub fn clipboardWrite(self: *Linux, arena: std.mem.Allocator, text: []const u8, cancel: *const std.atomic.Value(bool)) clipboard.Write {
        _ = arena;
        if (self.kde != null or self.wlr != null) {
            const k = self.kdeClipboard() orelse return .{ .failed = self.refused orelse "unavailable" };
            return k.write(text, cancel);
        }
        const cb = self.clipboardOf() orelse return .{ .failed = self.refused orelse "unavailable" };
        return cb.write(text, cancel);
    }

    pub const wlroots_clipboard_text = "Presse-papiers indisponible : le compositeur n'offre ni ext-data-control ni wlr-data-control. Réessaie dans un instant.";

    /// The data-control clipboard of KDE and wlroots, refused on a locked
    /// screen (FR-59).
    fn kdeClipboard(self: *Linux) ?*kde_clipboard.Clipboard {
        if (self.screenLocked()) {
            self.refused = if (self.wlr != null) self.lockedText() else locked_text_kde;
            return null;
        }
        if (self.kde_clip) |cb| return cb;
        const cb = self.gpa.create(kde_clipboard.Clipboard) catch return null;
        cb.* = .init(self.gpa, self.io, self.session.?);
        if (self.wlr != null) cb.failed_text = wlroots_clipboard_text;
        self.kde_clip = cb;
        return cb;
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
    _ = @import("linux/gnome/capture_probe.zig");
    _ = screencast;
    _ = gnome_clipboard;
    if (@import("build_options").test_hooks) _ = @import("linux/gnome/uinput.zig");
    _ = @import("linux/gnome/instrument.zig");
    _ = gnome_input;
    _ = killswitch;
    _ = @import("linux/gnome/channel.zig");
    _ = foreground;
    _ = @import("linux/gnome/selftest_background.zig");
    _ = @import("linux/gnome/token_probe.zig");
    _ = @import("linux/atspi/roles.zig");
    _ = @import("linux/atspi/refs.zig");
    _ = @import("linux/atspi/events.zig");
    _ = @import("linux/atspi/cache.zig");
    _ = atspi;
    _ = @import("linux/common/desktop.zig");
    _ = @import("linux/common/mime.zig");
    _ = @import("linux/common/launch.zig");
    _ = @import("linux/common/selftest_launch.zig");
    _ = @import("linux/common/selftest_chromium.zig");
    _ = @import("linux/common/occlusion_probe.zig");
    _ = @import("linux/common/evdev.zig");
    _ = desk_mod;
    _ = kde;
    _ = @import("linux/kde/kwin.zig");
    _ = @import("linux/kde/subtract.zig");
    _ = @import("linux/kde/screenshot.zig");
    _ = @import("linux/kde/kde_probe.zig");
    _ = @import("linux/kde/clipboard.zig");
    _ = @import("linux/kde/eis_guard.zig");
    _ = @import("linux/kde/label.zig");
    _ = @import("linux/kde/killswitch.zig");
    _ = @import("linux/kde/selftest_kde_image.zig");
    _ = @import("linux/kde/selftest_kde_background.zig");
    _ = @import("linux/common/system_dialogs.zig");
    _ = wlr;
    _ = @import("linux/wlroots/sway.zig");
    _ = wlr_capture;
    _ = wlr_input;
    _ = wlr_killswitch;
    _ = wlr_guardian;
}

test "the pause shortcut is reserved in every spelling of its keys (FR-12, KDE)" {
    const rearm = core.control.default_rearm;
    for ([_][]const u8{ "ctrl+alt+shift+r", "ctrl+alt+shift+R", "shift+alt+ctrl+R", "ctrl+alt+R" }) |text| {
        const c = keys.parse(text).ok;
        try std.testing.expect(Linux.sameCombo(rearm, c));
    }
    for ([_][]const u8{ "ctrl+alt+r", "ctrl+shift+r", "ctrl+alt+shift+t", "r" }) |text| {
        const c = keys.parse(text).ok;
        try std.testing.expect(!Linux.sameCombo(rearm, c));
    }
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
    // A copy of sleep named keepassxc: /proc/<pid>/exe names the copy.
    var copy: @import("test_processes").RenamedCopy = undefined;
    copy.start("/usr/bin/sleep", "keepassxc", &.{"5"}) catch return error.SkipZigTest;
    defer copy.stop();
    var backend: Linux = .init(testing.allocator, io);
    defer backend.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pid = copy.pid();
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
