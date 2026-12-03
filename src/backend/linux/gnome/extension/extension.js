// The neo-compute GNOME Shell extension (tasks/prd-linux-port.md, US-082 to
// US-085; decision 0014, D2). It publishes org.neocompute.Shell1 on the
// session bus: the windows with their stacking order, their activation and
// management without a focus change, the pointer, the monitors' work areas,
// the classification of input by its source device (US-083), and the
// kill switch's re-arm shortcut and control label (US-094).
//
// Only the neo-compute server may call it: a caller is accepted when
// /proc/<pid>/exe of its connection (GetConnectionUnixProcessID) is the
// path `neo-compute setup` wrote in trusted-exe; any other caller gets
// org.freedesktop.DBus.Error.AccessDenied. No method evaluates code.
//
// The extension emits no signal: anyone on the session bus would read a
// signal, a monitor (BecomeMonitor) even a unicast one. What the kill
// switch hears (physical input with the pointer, the re-arm shortcut)
// goes only to the input channels the server opened (OpenInputChannel).

import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import Shell from 'gi://Shell';
import St from 'gi://St';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const BUS_NAME = 'org.neocompute.Shell1';
const OBJECT_PATH = '/org/neocompute/Shell1';
const DENIED = 'org.freedesktop.DBus.Error.AccessDenied';

// TextInput, CommitText and ForwardKey statuses (org.neocompute.Shell1.xml).
const TEXT_READY = 0;
const TEXT_NO_FIELD = 1;
const TEXT_SHELL = 2;
const TEXT_NO_WINDOW = 3;
const TEXT_MOVED = 4;
// How long ForwardKey waits for the client to answer its key.
const KEY_ACK_MS = 150;

// How long Place and SetState wait for the client to take the new frame.
const SETTLE_MS = 250;
// A frame still this long after a change is the application's answer.
const QUIET_MS = 30;
// The control label's look per state (US-094): static, never animated.
const LABEL_STYLE = {
    acting: 'background-color: rgba(176, 96, 0, 0.92); color: white;',
    paused: 'background-color: rgba(176, 0, 32, 0.92); color: white;',
};
const LABEL_BASE = 'font-weight: bold; font-size: 11pt; padding: 4px 12px; border-radius: 6px;';

// Input channel records (org.neocompute.Shell1.xml, OpenInputChannel).
const RECORD_SIZE = 32;
const RECORD_PHYSICAL = 1;
const RECORD_REARM = 2;
const RECORD_FOCUS = 3;
// A focus record's kind: the focus moved inside the processing of a
// gesture of the user that can change the focused window.
const FOCUS_GESTURE = 1;
// Meta.WindowSuspendState, which the typelib does not describe: a window
// hidden for 3 s is suspended, its client gets no frame callback.
const SUSPEND_STATES = 3;
// A focus record goes out this long after the change (US-101): a window
// that takes the focus with an activation token does so outside any input
// event, and Mutter completes the token's startup sequence in the same
// dispatch, before or after the change (measured: 1 ms before, 0 ms after).
const FOCUS_SETTLE_MS = 20;
// A token completed this long before a focus change outside any event
// still explains it.
const TOKEN_SLACK_MS = 100;
// A startup sequence no signal names for this long is forgotten.
const TOKEN_KEEP_MS = 10000;
const KINDS = {pointer: 0, key: 1, touch: 2, tablet: 3};

// A physical input's record ends with its device's name, cut to
// RECORD_NAME bytes.
const RECORD_NAME = 96;
// The window types Mutter focuses when they map (window.c,
// window_state_on_map): KeepBehind leaves the others alone.
const KEEP_TYPES = [Meta.WindowType.NORMAL, Meta.WindowType.DIALOG, Meta.WindowType.MODAL_DIALOG];
// How far up the parent chain a window's process is looked for.
const ANCESTRY_DEPTH = 32;

function record(type, kind, seq, ms, x, y, device = '') {
    let name = new TextEncoder().encode(device);
    if (name.length > RECORD_NAME)
        name = name.subarray(0, RECORD_NAME);
    const b = new Uint8Array(RECORD_SIZE + name.length);
    b.set(name, RECORD_SIZE);
    const v = new DataView(b.buffer);
    v.setUint8(0, type);
    v.setUint8(1, kind);
    v.setBigUint64(8, BigInt(seq), true);
    v.setBigUint64(16, BigInt(ms), true);
    v.setInt32(24, Math.round(x), true);
    v.setInt32(28, Math.round(y), true);
    return b;
}

function readText(path) {
    try {
        const [ok, bytes] = GLib.file_get_contents(path);
        return ok ? new TextDecoder().decode(bytes) : null;
    } catch {
        return null;
    }
}

function rect(r) {
    return [r.x, r.y, r.width, r.height];
}

export default class NeoComputeExtension extends Extension {
    enable() {
        const xml = readText(`${this.path}/org.neocompute.Shell1.xml`);
        // trusted-exe holds the canonical path of the server, one line.
        this._trusted = (readText(`${this.path}/trusted-exe`) ?? '').trim();
        this._version = this.metadata['version-name'] ?? '';
        // Unique name of a caller to the promise of its verdict.
        this._callers = new Map();
        this._stats = new Map();
        // Unique name of a server to the socket of its input channel.
        this._channels = new Map();
        this._physicalSeq = 0;
        this._lastPhysicalMs = 0;
        this._impl = Gio.DBusExportedObject.wrapJSObject(xml, this);
        this._impl.export(Gio.DBus.session, OBJECT_PATH);
        this._ownerChanged = Gio.DBus.session.signal_subscribe(
            'org.freedesktop.DBus', 'org.freedesktop.DBus', 'NameOwnerChanged',
            '/org/freedesktop/DBus', null, Gio.DBusSignalFlags.NONE,
            (_c, _s, _p, _i, _n, params) => {
                const [name, , owner] = params.deepUnpack();
                if (owner !== '')
                    return;
                this._callers.delete(name);
                this._closeChannel(name);
                // The server's connection went (exit, SIGKILL): its grab
                // and its label go with it.
                this._rearm?.owners.delete(name);
                if (this._rearm?.owners.size === 0)
                    this._ungrab();
                if (this._labelOwner === name)
                    this._hideLabel();
            });
        this._lastDevice = global.backend.connect('last-device-changed',
            (_backend, device) => this._classify(device));
        // The foreground guard of the background mode (US-101): each change
        // of the focused window goes to the input channels, with whether a
        // gesture of the user made it.
        this._simulatedGesture = null;
        this._simulatedDevice = null;
        this._pendingFocus = [];
        this._focusFlush = 0;
        this._focusSignal = global.display.connect('notify::focus-window', () => this._onFocus());
        // KeepBehind (US-123): Mutter focuses a new window that brings no
        // activation information (window.c, intervening_user_event_occurred:
        // "no information about window found"), so a window a background
        // launch opens is hidden in the Shell's map handler, which runs
        // inside meta_window_show before its focus call: Mutter then finds
        // it not showing and does not focus it (window.c, meta_window_focus).
        this._behind = null;
        this._kept = 0;
        this._minimizedKept = 0;
        this._focusChanges = 0;
        this._mapSignal = global.window_manager.connect('map', (_wm, actor) => this._onMap(actor));
        // Activation tokens (US-101): Mutter's startup sequences, as the
        // Shell relays them, each classified when it appears by the input
        // event that made it (a notification, the dash, the overview).
        this._tokens = new Map();
        this._tracker = Shell.WindowTracker.get_default();
        this._sequenceSignal = this._tracker.connect('startup-sequence-changed',
            (_tracker, sequence) => this._onSequence(sequence));
        // The re-arm shortcut (US-094): Mutter names the source device of
        // the key event that activated it.
        this._rearm = null;
        this._rearmSeq = 0;
        this._rearmPhysical = 0;
        this._rearmIgnored = 0;
        this._rearmRepeats = 0;
        this._simulatedRearm = false;
        this._simulatedRearmUntil = 0;
        this._accelerator = global.display.connect('accelerator-activated',
            (_display, action, device) => this._onAccelerator(action, device));
        this._label = null;
        this._labelOwner = null;
        this._labelState = 'hidden';
        this._hooks = null;
        this._loadTestHooks();
        this._nameId = Gio.bus_own_name_on_connection(Gio.DBus.session, BUS_NAME,
            Gio.BusNameOwnerFlags.DO_NOT_QUEUE, null, null);
    }

    disable() {
        Gio.bus_unown_name(this._nameId);
        this._hooks?.disable();
        this._hooks = null;
        this._ungrab();
        global.display.disconnect(this._accelerator);
        global.display.disconnect(this._focusSignal);
        global.window_manager.disconnect(this._mapSignal);
        this._behind = null;
        this._tracker.disconnect(this._sequenceSignal);
        if (this._focusFlush)
            GLib.source_remove(this._focusFlush);
        this._focusFlush = 0;
        this._pendingFocus = [];
        this._label?.destroy();
        this._label = null;
        global.backend.disconnect(this._lastDevice);
        Gio.DBus.session.signal_unsubscribe(this._ownerChanged);
        // The servers read the end of their channel as a lost extension.
        for (const name of [...this._channels.keys()])
            this._closeChannel(name);
        this._channels = null;
        this._impl.unexport();
        this._impl = null;
        this._callers = null;
        this._stats = null;
    }

    // Present only in a build with -Dtest-hooks=true (decision 0014, P12).
    _loadTestHooks() {
        if (this.metadata['neo-compute-test-hooks'] !== true)
            return;
        const file = Gio.File.new_for_path(`${this.path}/testHooks.js`);
        if (!file.query_exists(null))
            return;
        import(file.get_uri()).then(module => {
            if (this._impl)
                this._hooks = new module.TestHooks(this);
        }).catch(e => logError(e, 'neo-compute: test hooks'));
    }

    // ------------------------------------------------------------ caller

    // Resolves to whether the caller of `invocation` is the trusted server.
    _verify(sender) {
        let verdict = this._callers.get(sender);
        if (verdict)
            return verdict;
        verdict = new Promise(resolve => {
            Gio.DBus.session.call('org.freedesktop.DBus', '/org/freedesktop/DBus',
                'org.freedesktop.DBus', 'GetConnectionUnixProcessID',
                new GLib.Variant('(s)', [sender]), new GLib.VariantType('(u)'),
                Gio.DBusCallFlags.NONE, 1000, null, (conn, res) => {
                    try {
                        const [pid] = conn.call_finish(res).deepUnpack();
                        const exe = GLib.file_read_link(`/proc/${pid}/exe`);
                        resolve(this._trusted !== '' && exe === this._trusted);
                    } catch {
                        resolve(false);
                    }
                });
        });
        this._callers.set(sender, verdict);
        return verdict;
    }

    // Runs `answer` for a trusted caller and returns its value, a
    // GLib.Variant of the out arguments, or a promise of one; `refused`
    // runs for any other caller.
    _serve(invocation, answer, refused = null) {
        this._verify(invocation.get_sender()).then(async ok => {
            if (!ok) {
                refused?.();
                invocation.return_dbus_error(DENIED, 'neo-compute: caller is not the trusted server');
                return;
            }
            try {
                invocation.return_value(await answer());
            } catch (e) {
                invocation.return_dbus_error('org.freedesktop.DBus.Error.Failed', String(e));
            }
        });
    }

    // Also used by testHooks.js, for its own interface.
    serveTrusted(invocation, answer) {
        this._serve(invocation, answer);
    }

    // ------------------------------------------------------------ windows

    _find(id) {
        return global.display.list_all_windows().find(w => w.get_id() === id) ?? null;
    }

    _appId(w) {
        const sandboxed = w.get_sandboxed_app_id();
        if (sandboxed)
            return sandboxed;
        const app = Shell.WindowTracker.get_default().get_window_app(w);
        const id = app?.get_id() ?? '';
        return id.startsWith('window:') ? (w.get_gtk_application_id() ?? '') : id;
    }

    // Resolves once `w`'s frame is `want` (or at its first change when
    // null). A frame that changed to something else and then stayed still
    // QUIET_MS is the application's answer (a minimum size): it resolves
    // then. SETTLE_MS bounds the wait.
    _settle(w, want) {
        return new Promise(resolve => {
            const ids = [];
            let timer = 0;
            let quiet = 0;
            let finished = false;
            const done = () => {
                if (finished)
                    return;
                finished = true;
                for (const id of ids)
                    w.disconnect(id);
                for (const t of [timer, quiet]) {
                    if (t)
                        GLib.source_remove(t);
                }
                timer = quiet = 0;
                resolve(rect(w.get_frame_rect()));
            };
            const check = () => {
                const f = w.get_frame_rect();
                if (!want || (f.x === want[0] && f.y === want[1] && f.width === want[2] && f.height === want[3])) {
                    done();
                    return;
                }
                if (quiet)
                    GLib.source_remove(quiet);
                quiet = GLib.timeout_add(GLib.PRIORITY_DEFAULT, QUIET_MS, () => {
                    quiet = 0;
                    done();
                    return GLib.SOURCE_REMOVE;
                });
            };
            ids.push(w.connect('position-changed', check));
            ids.push(w.connect('size-changed', check));
            ids.push(w.connect('unmanaged', done));
            timer = GLib.timeout_add(GLib.PRIORITY_DEFAULT, SETTLE_MS, () => {
                timer = 0;
                done();
                return GLib.SOURCE_REMOVE;
            });
            // Already there: Mutter will signal no change.
            const f = w.get_frame_rect();
            if (want && f.x === want[0] && f.y === want[1] && f.width === want[2] && f.height === want[3])
                done();
        });
    }

    VersionAsync(_params, invocation) {
        this._serve(invocation, () => new GLib.Variant('(s)', [this._version]));
    }

    ListWindowsAsync(_params, invocation) {
        this._serve(invocation, () => {
            const display = global.display;
            const focus = display.focus_window;
            const active = global.workspace_manager.get_active_workspace();
            const sorted = display.sort_windows_by_stacking(display.list_all_windows());
            const out = [];
            for (let i = sorted.length - 1; i >= 0; i--) {
                const w = sorted[i];
                // A window whose client has not shown its first frame yet
                // is not on screen and cannot take the focus.
                if (!w.mapped && !w.minimized && w.located_on_workspace(active))
                    continue;
                const parent = w.get_transient_for();
                const pid = w.get_pid();
                out.push([
                    w.get_id(), w.get_title() ?? '', w.get_wm_class() ?? '', this._appId(w),
                    pid > 0 ? pid : 0, rect(w.get_frame_rect()), rect(w.get_buffer_rect()),
                    w.get_monitor(), sorted.length - 1 - i, w.minimized, w === focus,
                    w.is_on_all_workspaces() ? -1 : (w.get_workspace()?.index() ?? -1),
                    w.located_on_workspace(active), w.is_maximized(),
                    parent ? parent.get_id() : 0, w.a11y_dbus_name ?? '', w.a11y_object_path ?? '',
                    w.get_window_type(), w.is_skip_taskbar(), this._suspendState(w),
                ]);
            }
            return new GLib.Variant('(a(tsssu(iiii)(iiii)iibbibbtssubu))', [out]);
        });
    }

    // Meta.Window's suspend-state property (1 active, 2 hidden, 3
    // suspended), 0 when this Mutter has none.
    _suspendState(w) {
        try {
            const v = w.suspend_state;
            return typeof v === 'number' && v >= 0 && v <= SUSPEND_STATES ? v : 0;
        } catch {
            return 0;
        }
    }

    ActivateAsync([id], invocation) {
        this._serve(invocation, async () => {
            const w = this._find(id);
            if (!w)
                return new GLib.Variant('(b)', [false]);
            // A fresh timestamp: an older one than the window's last user
            // time is focus stealing to Mutter, which then only marks it.
            Main.activateWindow(w, global.display.get_current_time_roundtrip());
            return new GLib.Variant('(b)', [await this._focused(w)]);
        });
    }

    KeepBehindAsync([pid, ms], invocation) {
        this._serve(invocation, () => {
            this._behind = pid > 0 && ms > 0 ? {pid, until: GLib.get_monotonic_time() + ms * 1000} : null;
            return new GLib.Variant('()', []);
        });
    }

    /// Whether `w` has the focus, waiting up to SETTLE_MS for Mutter to
    /// give it (a window leaving the overview gets it at the end).
    _focused(w) {
        if (w.has_focus())
            return Promise.resolve(true);
        return new Promise(resolve => {
            let timer = 0;
            const id = global.display.connect('notify::focus-window', () => {
                if (w.has_focus())
                    done();
            });
            const done = () => {
                global.display.disconnect(id);
                if (timer)
                    GLib.source_remove(timer);
                timer = 0;
                resolve(w.has_focus());
            };
            timer = GLib.timeout_add(GLib.PRIORITY_DEFAULT, SETTLE_MS, () => {
                timer = 0;
                done();
                return GLib.SOURCE_REMOVE;
            });
        });
    }

    PlaceAsync([id, frame], invocation) {
        this._serve(invocation, async () => {
            const w = this._find(id);
            if (!w)
                return new GLib.Variant('(b(iiii))', [false, [0, 0, 0, 0]]);
            // unminimize gives no focus (audit 4.1: 0 of 20).
            if (w.minimized)
                w.unminimize();
            if (w.is_maximized())
                w.unmaximize();
            const settled = this._settle(w, frame);
            w.move_resize_frame(false, frame[0], frame[1], frame[2], frame[3]);
            return new GLib.Variant('(b(iiii))', [true, await settled]);
        });
    }

    SetStateAsync([id, state], invocation) {
        this._serve(invocation, async () => {
            const w = this._find(id);
            if (!w)
                return new GLib.Variant('(b(iiii))', [false, [0, 0, 0, 0]]);
            let settled = null;
            switch (state) {
            case 'minimized':
                w.minimize();
                break;
            case 'maximized':
                if (w.minimized)
                    w.unminimize();
                if (!w.is_maximized()) {
                    settled = this._settle(w, null);
                    w.maximize();
                }
                break;
            case 'normal':
                if (w.minimized)
                    w.unminimize();
                if (w.is_maximized()) {
                    settled = this._settle(w, null);
                    w.unmaximize();
                }
                break;
            default:
                throw new Error(`unknown state ${state}`);
            }
            const obtained = settled ? await settled : rect(w.get_frame_rect());
            return new GLib.Variant('(b(iiii))', [true, obtained]);
        });
    }

    CloseAsync([id], invocation) {
        this._serve(invocation, () => {
            const w = this._find(id);
            if (w)
                w.delete(global.get_current_time());
            return new GLib.Variant('(b)', [w !== null]);
        });
    }

    PointerAsync(_params, invocation) {
        this._serve(invocation, () => {
            const [x, y] = global.get_pointer();
            return new GLib.Variant('(ii)', [x, y]);
        });
    }

    MonitorsAsync(_params, invocation) {
        this._serve(invocation, () => {
            const display = global.display;
            const ws = global.workspace_manager.get_active_workspace();
            const out = [];
            for (let i = 0; i < display.get_n_monitors(); i++)
                out.push([rect(display.get_monitor_geometry(i)), rect(ws.get_work_area_for_monitor(i)), display.get_monitor_scale(i)]);
            return new GLib.Variant('(a((iiii)(iiii)d))', [out]);
        });
    }

    // ------------------------------------------------------------ input (US-083)

    // Mutter tells which device produced the last input event: a physical
    // device has a device node (/dev/input/event*); RemoteDesktop and EI
    // create none (audit 7). The extension classifies each switch of the
    // last device, not each event: it runs no JavaScript on the hot path of
    // the compositor's input, and a switch is exactly what a kill switch
    // asks (a physical gesture while the agent injects always makes one).
    _classify(device) {
        if (!device)
            return;
        const node = device.get_device_node() ?? '';
        this._hooks?.lastDevice(device);
        this.recordInput(device.get_device_name() ?? '?', node, this._kind(device));
    }

    _kind(device) {
        switch (device.get_device_type()) {
        case Clutter.InputDeviceType.KEYBOARD_DEVICE:
            return 'key';
        case Clutter.InputDeviceType.TOUCHSCREEN_DEVICE:
            return 'touch';
        case Clutter.InputDeviceType.TABLET_DEVICE:
        case Clutter.InputDeviceType.PEN_DEVICE:
        case Clutter.InputDeviceType.ERASER_DEVICE:
            return 'tablet';
        default:
            return 'pointer';
        }
    }

    // Counts an input of `name` and signals a physical one with the new
    // sequence and the pointer then. Also used by testHooks.js for a
    // simulated gesture, which names its pointer `at`.
    recordInput(name, node, kind, at = null) {
        const physical = node !== '';
        const s = this._stats.get(name) ?? {physical, node, count: 0};
        s.count++;
        this._stats.set(name, s);
        if (!physical)
            return;
        this._physicalSeq++;
        // The time of the event being processed, else now (a simulated one).
        const t = Clutter.get_current_event_time();
        this._lastPhysicalMs = t > 0 ? t : Math.floor(GLib.get_monotonic_time() / 1000);
        const [x, y] = at ?? global.get_pointer();
        this._send(record(RECORD_PHYSICAL, KINDS[kind] ?? KINDS.pointer, this._physicalSeq, this._lastPhysicalMs, x, y, name));
    }

    // ------------------------------------------------------------ foreground guard (US-101)

    // What made a change of the focused window (decision 0014, amendment
    // of US-101): 'gesture', a gesture of the user that can change the
    // focused window (decision 0013: a click or a touch, or a key with Alt
    // or Super, from a physical device); 'event', any other input event,
    // ordinary typing among them; 'none', no event: a window that maps, or
    // takes the focus with an activation token, which `_flushFocus` judges
    // by the token. An error counts as the user's: never fight the user.
    _focusCause() {
        const simulated = this._simulatedGesture;
        if (simulated) {
            this._simulatedGesture = null;
            GLib.source_remove(simulated.timer);
            return simulated.kind === 'key' ? 'event' : 'gesture';
        }
        try {
            const e = Clutter.get_current_event();
            if (!e)
                return 'none';
            return this._isGesture(e) ? 'gesture' : 'event';
        } catch {
            return 'gesture';
        }
    }

    // Whether `device` is physical: it has a device node, or the test
    // hooks of testHooks.js name it so.
    _isPhysical(device) {
        if ((device?.get_device_node() ?? '') !== '')
            return true;
        const simulated = this._simulatedDevice;
        return simulated !== null && GLib.get_monotonic_time() < simulated.until &&
            (device?.get_device_name() ?? '') === simulated.name;
    }

    _isGesture(e) {
        if (!this._isPhysical(e.get_source_device()))
            return false;
        switch (e.type()) {
        case Clutter.EventType.BUTTON_PRESS:
        case Clutter.EventType.BUTTON_RELEASE:
        case Clutter.EventType.TOUCH_BEGIN:
        case Clutter.EventType.TOUCH_END:
            return true;
        case Clutter.EventType.KEY_PRESS:
        case Clutter.EventType.KEY_RELEASE: {
            const mods = Clutter.ModifierType.MOD1_MASK | Clutter.ModifierType.SUPER_MASK | Clutter.ModifierType.MOD4_MASK;
            if (e.get_state() & mods)
                return true;
            const sym = e.get_key_symbol();
            return sym === Clutter.KEY_Super_L || sym === Clutter.KEY_Super_R || sym === Clutter.KEY_Alt_L || sym === Clutter.KEY_Alt_R;
        }
        default:
            return false;
        }
    }

    // Whether a token made now comes from the user (decision 0014,
    // amendment of US-101): the Shell makes one inside the processing of a
    // physical click, touch or key on its own interface (a notification,
    // the dash, the overview's search), any key, since that key is a
    // command to the Shell, not text that lands in an application. A
    // client's own token, the launcher's absence of one, and the Shell's
    // tokens made outside any event are not the user's.
    _tokenGesture() {
        try {
            const e = Clutter.get_current_event();
            if (!e || !this._isPhysical(e.get_source_device()))
                return false;
            switch (e.type()) {
            case Clutter.EventType.BUTTON_PRESS:
            case Clutter.EventType.BUTTON_RELEASE:
            case Clutter.EventType.TOUCH_BEGIN:
            case Clutter.EventType.TOUCH_END:
            case Clutter.EventType.KEY_PRESS:
            case Clutter.EventType.KEY_RELEASE:
                return true;
            default:
                return false;
            }
        } catch {
            return true;
        }
    }

    // Each startup sequence the Shell relays: classified when first seen,
    // its completion (the client gave the token back to Mutter) timed.
    _onSequence(sequence) {
        const now = Math.floor(GLib.get_monotonic_time() / 1000);
        let id = '';
        try {
            id = sequence.get_id() ?? '';
        } catch {}
        let token = this._tokens.get(id);
        if (!token) {
            token = {gesture: this._tokenGesture(), completedMs: 0, seenMs: now};
            this._tokens.set(id, token);
        }
        token.seenMs = now;
        try {
            if (sequence.get_completed() && token.completedMs === 0)
                token.completedMs = now;
        } catch {}
        for (const [key, t] of this._tokens) {
            if (now - t.seenMs > TOKEN_KEEP_MS)
                this._tokens.delete(key);
        }
    }

    // Used by testHooks.js: for `ms`, the virtual
    // device named `name` counts as physical.
    simulatePhysicalDevice(name, ms) {
        this._simulatedDevice = {name, until: GLib.get_monotonic_time() + ms * 1000};
    }

    // Used by testHooks.js (SimulateGesture): the next focus change counts
    // as made by a gesture of `kind` (click, alt, or key: ordinary typing).
    simulateGesture(kind) {
        if (this._simulatedGesture)
            GLib.source_remove(this._simulatedGesture.timer);
        const timer = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 500, () => {
            this._simulatedGesture = null;
            return GLib.SOURCE_REMOVE;
        });
        this._simulatedGesture = {kind, timer};
    }

    // A focus record: the focused window's id and process, the time of the
    // change, and whether a gesture of the user made it. The guard of the
    // server decides. Records go out in order, FOCUS_SETTLE_MS after the
    // first one waiting, once the token of a change outside any event is
    // complete.
    _onFocus() {
        const w = global.display.focus_window;
        const cause = this._focusCause();
        this._focusChanges++;
        // The user chose a window of the launched application: its next
        // windows are the user's to focus.
        if (cause === 'gesture' && w && this._behind && this._descends(w.get_pid(), this._behind.pid))
            this._behind = null;
        if (!this._channels || this._channels.size === 0)
            return;
        this._pendingFocus.push({
            id: w ? w.get_id() : 0,
            pid: w ? Math.max(w.get_pid(), 0) : 0,
            ms: Math.floor(GLib.get_monotonic_time() / 1000),
            cause,
        });
        if (!this._focusFlush) {
            this._focusFlush = GLib.timeout_add(GLib.PRIORITY_DEFAULT, FOCUS_SETTLE_MS, () => {
                this._focusFlush = 0;
                this._flushFocus();
                return GLib.SOURCE_REMOVE;
            });
        }
    }

    // Whether process `pid` is `root` or one of its descendants, by the
    // parent of each process in /proc (`comm`, field 2, may hold spaces
    // and parentheses: the fields read follow its last ')').
    _descends(pid, root) {
        for (let p = pid, depth = 0; p > 1 && depth < ANCESTRY_DEPTH; depth++) {
            if (p === root)
                return true;
            try {
                const [, bytes] = GLib.file_get_contents(`/proc/${p}/stat`);
                const text = new TextDecoder().decode(bytes);
                p = parseInt(text.slice(text.lastIndexOf(')') + 2).split(' ')[1]);
            } catch {
                return false;
            }
        }
        return false;
    }

    // The Shell's map handler, inside meta_window_show and before its
    // focus call (window.c): a window KeepBehind covers goes to another
    // workspace, or is minimized when there is a single one, so that Mutter
    // finds it not showing; it comes back before the next redraw, below the
    // focused window. Mutter has already cleared its first showing, so it
    // never takes the focus on its own later.
    _onMap(actor) {
        const hold = this._behind;
        if (!hold)
            return;
        if (GLib.get_monotonic_time() > hold.until) {
            this._behind = null;
            return;
        }
        const w = actor.meta_window;
        if (!w || !KEEP_TYPES.includes(w.get_window_type()) || w === global.display.focus_window)
            return;
        if (!this._descends(w.get_pid(), hold.pid))
            return;
        const wsm = global.workspace_manager;
        const active = wsm.get_active_workspace();
        let other = null;
        if (!w.is_on_all_workspaces()) {
            for (let i = 0; i < wsm.get_n_workspaces() && !other; i++) {
                if (i !== active.index())
                    other = wsm.get_workspace_by_index(i);
            }
        }
        if (other)
            w.change_workspace(other);
        else
            w.minimize();
        this._kept++;
        if (!other)
            this._minimizedKept++;
        let gone = false;
        const unmanaged = w.connect('unmanaged', () => {
            gone = true;
        });
        global.compositor.get_laters().add(Meta.LaterType.BEFORE_REDRAW, () => {
            if (gone)
                return GLib.SOURCE_REMOVE;
            w.disconnect(unmanaged);
            if (other)
                w.change_workspace(active);
            else
                w.unminimize();
            w.lower();
            return GLib.SOURCE_REMOVE;
        });
    }

    // Used by testHooks.js.
    keptStats() {
        return [this._kept, this._minimizedKept, this._focusChanges];
    }

    _flushFocus() {
        const now = Math.floor(GLib.get_monotonic_time() / 1000);
        const pending = this._pendingFocus;
        this._pendingFocus = [];
        for (const f of pending) {
            let gesture = f.cause === 'gesture';
            if (f.cause === 'none') {
                for (const t of this._tokens.values()) {
                    if (t.gesture && t.completedMs !== 0 && t.completedMs >= f.ms - TOKEN_SLACK_MS && t.completedMs <= now)
                        gesture = true;
                }
            }
            this._send(record(RECORD_FOCUS, gesture ? FOCUS_GESTURE : 0, f.id, f.ms, f.pid, 0));
        }
    }

    // ------------------------------------------------------------ input channel (US-094)

    _closeChannel(name) {
        const socket = this._channels?.get(name);
        if (!socket)
            return;
        this._channels.delete(name);
        try {
            socket.close();
        } catch {}
    }

    // Writes one record to every channel. A record is all or nothing on a
    // SOCK_SEQPACKET socket, and Gio sends with MSG_NOSIGNAL (a closed peer
    // is an error, never SIGPIPE). A channel that is full (a server that
    // stopped reading) or closed is closed: its server reads the end as a
    // lost extension and pauses, never as silence.
    _send(bytes) {
        if (!this._channels)
            return;
        for (const [name, socket] of this._channels) {
            let sent = -1;
            try {
                sent = socket.send(bytes, null);
            } catch {}
            if (sent !== bytes.length)
                this._closeChannel(name);
        }
    }

    // The caller's end of a socket pair: the one way the kill switch hears
    // physical input and the re-arm shortcut. A caller has one channel; a
    // new one replaces it.
    OpenInputChannelAsync([index], invocation) {
        const sender = invocation.get_sender();
        let fd = -1;
        try {
            fd = invocation.get_message().get_unix_fd_list()?.get(index) ?? -1;
        } catch {}
        const drop = () => {
            if (fd >= 0)
                GLib.close(fd);
            fd = -1;
        };
        this._serve(invocation, () => {
            if (fd < 0)
                throw new Error('no descriptor');
            let socket;
            try {
                socket = Gio.Socket.new_from_fd(fd);
            } catch (e) {
                drop();
                throw e;
            }
            fd = -1;
            if (!this._channels || socket.get_family() !== Gio.SocketFamily.UNIX || socket.get_socket_type() !== Gio.SocketType.SEQPACKET) {
                socket.close();
                throw new Error('not a SOCK_SEQPACKET unix socket');
            }
            socket.set_blocking(false);
            this._closeChannel(sender);
            this._channels.set(sender, socket);
            return new GLib.Variant('()', []);
        }, drop);
    }

    InputStateAsync(_params, invocation) {
        this._serve(invocation, () => new GLib.Variant('(tt)', [this._physicalSeq, this._lastPhysicalMs]));
    }

    _seat() {
        return global.stage.get_context().get_backend().get_default_seat();
    }

    DevicesAsync(_params, invocation) {
        this._serve(invocation, () => {
            const out = [];
            // Clutter 51 lists the source devices only, never the logical
            // pointer and keyboard.
            for (const d of this._seat().list_devices()) {
                const node = d.get_device_node() ?? '';
                out.push([d.get_device_name() ?? '?', node, this._kind(d), node !== '']);
            }
            return new GLib.Variant('(a(sssb))', [out]);
        });
    }

    InputStatsAsync(_params, invocation) {
        this._serve(invocation, () => {
            const out = [];
            for (const [name, s] of this._stats)
                out.push([name, s.physical, s.node, s.count]);
            return new GLib.Variant('(a(sbsu))', [out]);
        });
    }

    ResetInputStatsAsync(_params, invocation) {
        this._serve(invocation, () => {
            this._stats.clear();
            return new GLib.Variant('()', []);
        });
    }

    // ------------------------------------------------------------ kill switch (US-094)

    _ungrab() {
        if (!this._rearm)
            return;
        global.display.ungrab_accelerator(this._rearm.action);
        Main.wm.allowKeybinding(this._rearm.name, Shell.ActionMode.NONE);
        this._rearm = null;
    }

    // Only a press from a physical keyboard re-arms (FR-12): an injected
    // one (EI) has no device node and is counted, nothing more.
    _onAccelerator(action, device) {
        if (!this._rearm || action !== this._rearm.action)
            return;
        // A held shortcut toggles once (US-104, the swallow rule of
        // hooks.zig): its auto-repeats are dropped. Mutter repeats a held
        // key, an EI one too (34 activations in 1.5 s, decision 0014), and
        // flags each repeat.
        let repeated = false;
        try {
            repeated = (Clutter.get_current_event()?.get_flags() ?? 0) & Clutter.EventFlags.FLAG_REPEATED;
        } catch {}
        if (repeated) {
            this._rearmRepeats++;
            return;
        }
        const simulated = this._simulatedRearm || GLib.get_monotonic_time() < this._simulatedRearmUntil;
        this._simulatedRearm = false;
        if ((device?.get_device_node() ?? '') === '' && !simulated) {
            this._rearmIgnored++;
            return;
        }
        this._rearmPhysical++;
        this._rearmSeq++;
        this._send(record(RECORD_REARM, 0, this._rearmSeq, 0, 0, 0));
    }

    // Used by testHooks.js (SimulateRearm).
    simulateNextRearm() {
        this._simulatedRearm = true;
    }

    // Used by testHooks.js (SimulateRearmHeld): every activation of the
    // next `ms` counts as a press of a physical keyboard.
    simulateRearmFor(ms) {
        this._simulatedRearmUntil = GLib.get_monotonic_time() + ms * 1000;
    }

    rearmStats() {
        return [this._rearmPhysical, this._rearmIgnored];
    }

    rearmRepeats() {
        return this._rearmRepeats;
    }

    SetRearmAsync([accelerator], invocation) {
        const owner = invocation.get_sender();
        this._serve(invocation, () => {
            // One grab serves every server that asks for the same
            // shortcut: Mutter grabs an accelerator once, and its re-arm
            // record reaches each of their channels.
            const r = this._rearm;
            if (r) {
                r.owners.delete(owner);
                if (accelerator === r.accelerator) {
                    r.owners.add(owner);
                    return new GLib.Variant('(b)', [true]);
                }
                if (r.owners.size > 0)
                    return new GLib.Variant('(b)', [accelerator === '']);
                this._ungrab();
            }
            if (accelerator === '')
                return new GLib.Variant('(b)', [true]);
            const action = global.display.grab_accelerator(accelerator, Meta.KeyBindingFlags.NONE);
            if (action === Meta.KeyBindingAction.NONE)
                return new GLib.Variant('(b)', [false]);
            const name = Meta.external_binding_name_for_action(action);
            // Every mode, the lock screen and the overview included.
            Main.wm.allowKeybinding(name, Shell.ActionMode.ALL);
            this._rearm = {action, name, accelerator, owners: new Set([owner])};
            return new GLib.Variant('(b)', [true]);
        });
    }

    _hideLabel() {
        this._label?.hide();
        this._labelOwner = null;
        this._labelState = 'hidden';
    }

    // Used by testHooks.js (Indicator).
    indicatorState() {
        const l = this._label;
        if (!l)
            return [this._labelState, '', false, false, false, [0, 0, 0, 0]];
        const [x, y] = l.get_transformed_position();
        const [w, h] = l.get_transformed_size();
        return [this._labelState, l.text ?? '', l.visible, l.reactive, l.can_focus,
            [Math.round(x), Math.round(y), Math.round(w), Math.round(h)]];
    }

    // A label the pointer goes through (audit 4.1): not reactive, never
    // focused, at the top of the primary monitor.
    SetIndicatorAsync([state, text], invocation) {
        const owner = invocation.get_sender();
        this._serve(invocation, () => {
            if (state === 'hidden' || !(state in LABEL_STYLE)) {
                this._hideLabel();
                return new GLib.Variant('()', []);
            }
            if (!this._label) {
                this._label = new St.Label({reactive: false, can_focus: false, track_hover: false, name: 'neo-compute-indicator'});
                Main.layoutManager.uiGroup.add_child(this._label);
            }
            this._label.set_style(LABEL_BASE + LABEL_STYLE[state]);
            this._label.text = text;
            const m = Main.layoutManager.primaryMonitor;
            const [, width] = this._label.get_preferred_width(-1);
            const [, height] = this._label.get_preferred_height(width);
            // Within the top bar, centered: the monitor's ScreenCast stream
            // shows every Shell actor, and there the label hides no
            // window's content (decision 0014, US-096).
            const bar = Main.panel?.height ?? 0;
            const top = bar >= height ? Math.floor((bar - height) / 2) : 8;
            if (m)
                this._label.set_position(m.x + Math.floor((m.width - width) / 2), m.y + top);
            Main.layoutManager.uiGroup.set_child_above_sibling(this._label, null);
            this._label.show();
            this._labelOwner = owner;
            this._labelState = state;
            return new GLib.Variant('()', []);
        });
    }

    // ------------------------------------------------------------ text (US-092)

    // Where text from the input method would go. The Shell's own entries
    // take the input method's focus too: the overview's search, a menu or
    // a dialog are refused before the client's field is even looked at.
    _textInput() {
        if (Main.modalCount > 0)
            return TEXT_SHELL;
        const kf = global.stage.get_key_focus();
        if (kf !== null && kf !== global.stage)
            return TEXT_SHELL;
        if (!global.display.focus_window)
            return TEXT_NO_WINDOW;
        if (!Main.inputMethod?.currentFocus)
            return TEXT_NO_FIELD;
        return TEXT_READY;
    }

    // A commit and a forwarded key are both events of Clutter's queue,
    // dispatched in order at the default priority; Mutter sends its
    // text-input done from an idle at the next priority. An idle at
    // DEFAULT_IDLE runs after both: the field has applied the text.
    _afterDone(focus) {
        return new Promise(resolve => {
            GLib.idle_add(GLib.PRIORITY_DEFAULT_IDLE, () => {
                resolve(Main.inputMethod?.currentFocus === focus ? TEXT_READY : TEXT_MOVED);
                return GLib.SOURCE_REMOVE;
            });
        });
    }

    TextInputAsync(_params, invocation) {
        this._serve(invocation, () => new GLib.Variant('(u)', [this._textInput()]));
    }

    CommitTextAsync([text], invocation) {
        this._serve(invocation, async () => {
            const status = this._textInput();
            if (status !== TEXT_READY)
                return new GLib.Variant('(u)', [status]);
            const im = Main.inputMethod;
            const focus = im.currentFocus;
            im.commit(text);
            return new GLib.Variant('(u)', [await this._afterDone(focus)]);
        });
    }

    // A client applies a commit as it reads it but may queue a key for a
    // later turn of its loop (Qt does): a commit sent after the key could
    // pass it. The client answers a key it has handled with its new
    // surrounding text, or loses the field (a Tab): the reply waits for
    // either, KEY_ACK_MS at most for a field that reports neither.
    _afterKey(focus, before) {
        return new Promise(resolve => {
            const start = GLib.get_monotonic_time();
            GLib.timeout_add(GLib.PRIORITY_DEFAULT, 2, () => {
                const im = Main.inputMethod;
                const [text, cursor] = im?.getSurroundingText() ?? [null, 0];
                const answered = im?.currentFocus !== focus || text !== before[0] || cursor !== before[1];
                if (!answered && GLib.get_monotonic_time() - start < KEY_ACK_MS * 1000)
                    return GLib.SOURCE_CONTINUE;
                resolve(answered);
                return GLib.SOURCE_REMOVE;
            });
        });
    }

    ForwardKeyAsync([keysym, code], invocation) {
        this._serve(invocation, async () => {
            const status = this._textInput();
            if (status !== TEXT_READY)
                return new GLib.Variant('(ub)', [status, false]);
            const im = Main.inputMethod;
            const focus = im.currentFocus;
            const before = im.getSurroundingText();
            const time = global.display.get_current_time_roundtrip();
            // Clutter takes the XKB code, the evdev code plus 8.
            im.forward_key(keysym, code + 8, 0, time, true);
            im.forward_key(keysym, code + 8, 0, time, false);
            // A Tab that moves the focus is the key doing its work: the
            // next commit finds where the focus went.
            return new GLib.Variant('(ub)', [TEXT_READY, await this._afterKey(focus, before)]);
        });
    }
}
