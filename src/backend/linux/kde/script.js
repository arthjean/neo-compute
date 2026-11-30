// neo-compute's persistent KWin script (US-106, decision 0014 T8). The
// server writes it to $XDG_RUNTIME_DIR/neo-compute/kwin-<pid>.js (mode
// 0600) with its own unique bus name in place of the markers, loads it
// through /Scripting and runs it.
//
// The script asks the server for its next command with a long call to
// org.neocompute.KWin1.Next, which carries the result of the previous one;
// the server answers it with the command, or with "{}" after a second
// without one. It reports what happens in KWin through Event: a window
// activated, the cursor moved, the pause shortcut pressed (declared by the
// command "shortcut", in Qt's portable syntax).
//
// KWin calls no callback for a call that fails (scripting.cpp, callDBus):
// once the server stops answering for 3 s, it is gone (killed), and the
// script unloads itself (A44).

var SERVER = "@SERVER@";
var PLUGIN = "@PLUGIN@";
var PATH = "/org/neocompute/KWin1";
var IFACE = "org.neocompute.KWin1";
var answered = Date.now();
var unloading = false;
var shortcut = "";

function idOf(w) {
    return String(w.internalId);
}

function find(id) {
    var list = workspace.windowList();
    for (var i = 0; i < list.length; i++) {
        if (idOf(list[i]) === id) return list[i];
    }
    return null;
}

function screenOf(w) {
    var s = workspace.screens;
    for (var i = 0; i < s.length; i++) {
        if (s[i] === w.output) return i;
    }
    return -1;
}

function onCurrentDesktop(w) {
    if (w.onAllDesktops) return true;
    var d = w.desktops;
    for (var i = 0; i < d.length; i++) {
        if (d[i] === workspace.currentDesktop) return true;
    }
    return false;
}

function rect(r) {
    return [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)];
}

function describe(w, rank) {
    return {
        id: idOf(w),
        title: String(w.caption),
        pid: w.pid,
        cls: String(w.resourceClass),
        app: String(w.desktopFileName),
        frame: rect(w.frameGeometry),
        client: rect(w.clientGeometry),
        rank: rank,
        active: w.active,
        minimized: w.minimized,
        maximized: w.maximizeMode === 3,
        screen: screenOf(w),
        type: w.windowType,
        normal: w.normalWindow,
        dialog: w.dialog,
        modal: w.modal,
        popup: w.popupWindow,
        special: w.specialWindow,
        skip: w.skipTaskbar,
        parent: w.transientFor ? idOf(w.transientFor) : "",
        here: onCurrentDesktop(w),
        hidden: w.hidden === true,
        managed: w.managed,
        deleted: w.deleted
    };
}

// Top of the stacking order first.
function windows() {
    var order = workspace.stackingOrder;
    var out = [];
    for (var i = order.length - 1; i >= 0; i--) {
        var w = order[i];
        if (w.deleted) continue;
        out.push(describe(w, out.length));
    }
    return out;
}

function screens() {
    var s = workspace.screens;
    var out = [];
    for (var i = 0; i < s.length; i++) {
        var work = workspace.clientArea(KWin.MaximizeArea, s[i], workspace.currentDesktop);
        out.push({ name: String(s[i].name), geometry: rect(s[i].geometry), work: rect(work), scale: s[i].devicePixelRatio });
    }
    return out;
}

function cursor() {
    var p = workspace.cursorPos;
    return [p.x, p.y];
}

function run(text) {
    var c = JSON.parse(text);
    if (c.n === undefined) return "";
    var r = { n: c.n };
    try {
        var w = c.id ? find(c.id) : null;
        if (c.id && !w) {
            r.gone = true;
            return JSON.stringify(r);
        }
        switch (c.op) {
        case "list":
            r.windows = windows();
            r.cursor = cursor();
            r.screens = screens();
            break;
        case "screens":
            r.screens = screens();
            break;
        case "cursor":
            r.cursor = cursor();
            break;
        case "active":
            // The active window when the server arms: a dialog already
            // active sends no windowActivated.
            var a = workspace.activeWindow;
            r.app = a ? String(a.desktopFileName) : "";
            r.title = a ? String(a.caption) : "";
            break;
        case "activate":
            workspace.activeWindow = w;
            r.ok = workspace.activeWindow === w;
            break;
        case "place":
            // Restored first, without activating it.
            if (w.minimized) w.minimized = false;
            if (w.maximizeMode !== 0) w.setMaximize(false, false);
            w.frameGeometry = { x: c.frame[0], y: c.frame[1], width: c.frame[2], height: c.frame[3] };
            r.frame = rect(w.frameGeometry);
            break;
        case "state":
            if (c.state === "minimized") {
                w.minimized = true;
            } else if (c.state === "maximized") {
                if (w.minimized) w.minimized = false;
                w.setMaximize(true, true);
            } else {
                if (w.minimized) w.minimized = false;
                if (w.maximizeMode !== 0) w.setMaximize(false, false);
            }
            // Raised without being activated.
            if (c.raise) workspace.raiseWindow(w);
            r.frame = rect(w.frameGeometry);
            break;
        case "raise":
            workspace.raiseWindow(w);
            r.ok = true;
            break;
        case "shortcut":
            // One per script: KGlobalAccel drops it when the script goes.
            if (shortcut === "") {
                shortcut = c.keys;
                registerShortcut("neo-compute-pause-" + PLUGIN, "neo-compute : pause", c.keys, function () {
                    send({ ev: "shortcut" });
                });
            }
            r.ok = shortcut === c.keys;
            break;
        case "close":
            w.closeWindow();
            r.ok = true;
            break;
        default:
            r.error = "unknown op " + c.op;
        }
    } catch (e) {
        r.error = String(e);
    }
    return JSON.stringify(r);
}

function poll(result) {
    callDBus(SERVER, PATH, IFACE, "Next", result, function (command) {
        answered = Date.now();
        poll(command === "{}" ? "" : run(command));
    });
}

function send(event) {
    callDBus(SERVER, PATH, IFACE, "Event", JSON.stringify(event));
}

workspace.windowActivated.connect(function (w) {
    // Whether the cursor is on the window: a click there may have
    // activated it (the foreground guard's gesture rule, US-109).
    var p = workspace.cursorPos;
    var g = w ? w.frameGeometry : null;
    var under = !!g && p.x >= g.x && p.y >= g.y && p.x < g.x + g.width && p.y < g.y + g.height;
    send({ ev: "activated", id: w ? idOf(w) : "", pid: w ? w.pid : 0, app: w ? String(w.desktopFileName) : "", title: w ? String(w.caption) : "", under: under });
});

workspace.cursorPosChanged.connect(function () {
    var p = workspace.cursorPos;
    send({ ev: "cursor", x: p.x, y: p.y });
});

var watchdog = new QTimer();
watchdog.interval = 500;
watchdog.timeout.connect(function () {
    if (unloading || Date.now() - answered < 3000) return;
    unloading = true;
    watchdog.stop();
    callDBus("org.kde.KWin", "/Scripting", "org.kde.kwin.Scripting", "unloadScript", PLUGIN);
});
watchdog.start();

poll("");
