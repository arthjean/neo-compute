// The neo-compute GNOME Shell extension (tasks/prd-linux-port.md, US-082 to
// US-085; decision 0014, D2). It publishes org.neocompute.Shell1 on the
// session bus: the windows with their stacking order, their activation and
// management without a focus change, the pointer, the monitors' work areas,
// and the classification of input by its source device (US-083).
//
// Only the neo-compute server may call it: a caller is accepted when
// /proc/<pid>/exe of its connection (GetConnectionUnixProcessID) is the
// path `neo-compute setup` wrote in trusted-exe; any other caller gets
// org.freedesktop.DBus.Error.AccessDenied. No method evaluates code.

import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Shell from 'gi://Shell';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const BUS_NAME = 'org.neocompute.Shell1';
const OBJECT_PATH = '/org/neocompute/Shell1';
const DENIED = 'org.freedesktop.DBus.Error.AccessDenied';
// How long Place and SetState wait for the client to take the new frame.
const SETTLE_MS = 250;
// A frame still this long after a change is the application's answer.
const QUIET_MS = 30;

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
        this._physicalSeq = 0;
        this._lastPhysicalMs = 0;
        this._impl = Gio.DBusExportedObject.wrapJSObject(xml, this);
        this._impl.export(Gio.DBus.session, OBJECT_PATH);
        this._ownerChanged = Gio.DBus.session.signal_subscribe(
            'org.freedesktop.DBus', 'org.freedesktop.DBus', 'NameOwnerChanged',
            '/org/freedesktop/DBus', null, Gio.DBusSignalFlags.NONE,
            (_c, _s, _p, _i, _n, params) => {
                const [name, , owner] = params.deepUnpack();
                if (owner === '') this._callers.delete(name);
            });
        this._lastDevice = global.backend.connect('last-device-changed',
            (_backend, device) => this._classify(device));
        this._hooks = null;
        this._loadTestHooks();
        this._nameId = Gio.bus_own_name_on_connection(Gio.DBus.session, BUS_NAME,
            Gio.BusNameOwnerFlags.DO_NOT_QUEUE, null, null);
    }

    disable() {
        Gio.bus_unown_name(this._nameId);
        this._hooks?.disable();
        this._hooks = null;
        global.backend.disconnect(this._lastDevice);
        Gio.DBus.session.signal_unsubscribe(this._ownerChanged);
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
    // GLib.Variant of the out arguments, or a promise of one.
    _serve(invocation, answer) {
        this._verify(invocation.get_sender()).then(async ok => {
            if (!ok) {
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
                    w.get_window_type(), w.is_skip_taskbar(),
                ]);
            }
            return new GLib.Variant('(a(tsssu(iiii)(iiii)iibbibbtssub))', [out]);
        });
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
    // sequence. Also used by testHooks.js for a simulated gesture.
    recordInput(name, node, kind) {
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
        this._impl.emit_signal('PhysicalInput', new GLib.Variant('(sst)', [kind, name, this._physicalSeq]));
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
}
