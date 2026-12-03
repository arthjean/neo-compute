// Simulated physical gestures (decision 0014, P12). Embedded and installed
// only by a build with -Dtest-hooks=true: a release build ships neither this
// file nor org.neocompute.Shell1.Test.xml. Even then a call is accepted only
// inside a test session of tools/linux-session, the one place without any
// physical device: NC_SESSION set and XDG_RUNTIME_DIR under
// /run/user/<uid>/nc-. Anywhere else the caller gets AccessDenied and no
// event is produced.

import Clutter from 'gi://Clutter';
import Cogl from 'gi://Cogl';
import Gio from 'gi://Gio';
import GioUnix from 'gi://GioUnix';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import Shell from 'gi://Shell';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {inTestSession} from './benchGuard.js';

// The Shell's own screenshot code promisifies these at its start; a second
// call keeps the first wrapper.
Gio._promisify(Shell.Screenshot.prototype, 'screenshot_stage_to_content');
Gio._promisify(Shell.Screenshot, 'composite_to_stream');

// The caller's descriptor at `index` of the message's descriptor list.
function fdOf(invocation, index) {
    try {
        return invocation.get_message().get_unix_fd_list()?.get(index) ?? -1;
    } catch {
        return -1;
    }
}

function microseconds() {
    return GLib.get_monotonic_time();
}

const DENIED = 'org.freedesktop.DBus.Error.AccessDenied';

export class TestHooks {
    constructor(extension) {
        this._extension = extension;
        const xml = new TextDecoder().decode(
            GLib.file_get_contents(`${extension.path}/org.neocompute.Shell1.Test.xml`)[1]);
        this._impl = Gio.DBusExportedObject.wrapJSObject(xml, this);
        this._impl.export(Gio.DBus.session, '/org/neocompute/Shell1');
        this._filters = [];
        this._captured = 0;
        this._counts = null;
        this._damage = null;
        // The witness of the background selftest (US-100).
        this._clipboard = 0;
        this._selection = global.display.get_selection();
        this._ownerChanged = this._selection.connect('owner-changed', (_s, type) => {
            if (type === Meta.SelectionType.SELECTION_CLIPBOARD)
                this._clipboard++;
        });
        this._last = null;
        this._user = null;
        this._foreign = 0;
        this._foreignName = '';
    }

    disable() {
        this._stopTrace();
        this._stopCounting();
        this._stopDamage();
        this._selection.disconnect(this._ownerChanged);
        this._impl.unexport();
    }

    // ------------------------------------------------------------ token probe

    // The Clutter event being processed, as the trace names it.
    _currentEvent() {
        let e = null;
        try {
            e = Clutter.get_current_event();
        } catch {}
        if (!e)
            return null;
        const d = e.get_source_device();
        return {
            type: e.type(),
            device: d?.get_device_name() ?? '',
            node: d?.get_device_node() ?? '',
        };
    }

    // Each startup sequence Mutter adds or removes (an activation token)
    // and each change of the focused window, with the event being
    // processed: the trace of the token probe.
    TraceTokensAsync([on], invocation) {
        this._simulated(invocation, () => {
            this._stopTrace();
            if (on) {
                this._trace = [];
                const t0 = GLib.get_monotonic_time();
                const at = () => Math.round((GLib.get_monotonic_time() - t0) / 1000);
                // Mutter's startup notification, as the Shell relays it.
                const tracker = Shell.WindowTracker.get_default();
                this._traceSn = tracker;
                this._traceSeq = tracker.connect('startup-sequence-changed', (_t, seq) => this._trace.push({
                    t: at(), ev: 'sequence', id: seq.get_id(), app: seq.get_application_id() ?? '',
                    wmclass: seq.get_wmclass() ?? '', timestamp: seq.get_timestamp(),
                    completed: seq.get_completed(), live: tracker.get_startup_sequences().includes(seq),
                    event: this._currentEvent(),
                }));
                this._traceFocus = global.display.connect('notify::focus-window', () => {
                    const w = global.display.focus_window;
                    this._trace.push({
                        t: at(), ev: 'focus', id: w ? w.get_id() : 0, title: w?.get_title() ?? '',
                        pid: w ? w.get_pid() : 0, startup: w?.get_startup_id() ?? null,
                        event: this._currentEvent(),
                    });
                });
            }
            return new GLib.Variant('()', []);
        });
    }

    _stopTrace() {
        if (this._traceSeq)
            this._traceSn.disconnect(this._traceSeq);
        if (this._traceFocus)
            global.display.disconnect(this._traceFocus);
        this._traceSeq = 0;
        this._traceFocus = 0;
    }

    // The trace so far as JSON, then cleared.
    TokenTraceAsync(_params, invocation) {
        this._simulated(invocation, () => {
            const text = JSON.stringify(this._trace ?? []);
            this._trace = [];
            return new GLib.Variant('(s)', [text]);
        });
    }

    // The notification titled `title`: its banner's rectangle when shown
    // (stage pixels, 0 0 0 0 otherwise), and, with `activate`, activated
    // as the Shell's own click on it does, outside any input event.
    NotificationAsync([title, activate], invocation) {
        this._simulated(invocation, () => {
            let found = null;
            for (const source of Main.messageTray.getSources()) {
                for (const n of source.notifications) {
                    if (n.title === title)
                        found = n;
                }
            }
            const bin = Main.messageTray._bannerBin;
            let box = [0, 0, 0, 0];
            if (found && bin && bin.visible && Main.messageTray._notification === found) {
                const [x, y] = bin.get_transformed_position();
                const [w, h] = bin.get_transformed_size();
                box = [Math.round(x), Math.round(y), Math.round(w), Math.round(h)];
            }
            if (found && activate)
                found.activate();
            return new GLib.Variant('(b(iiii))', [found !== null, box]);
        });
    }

    // Each switch of Mutter's last input device (extension.js _classify).
    // A virtual device other than the user's is input someone injected.
    lastDevice(device) {
        this._last = device;
        if (this._user && device !== this._user && (device.get_device_node() ?? '') === '') {
            this._foreign++;
            this._foreignName = device.get_device_name() ?? '?';
        }
    }

    WitnessMarkAsync(_params, invocation) {
        this._simulated(invocation, () => {
            this._user = this._last;
            this._foreign = 0;
            this._foreignName = '';
            return new GLib.Variant('(s)', [this._user?.get_device_name() ?? '']);
        });
    }

    WitnessAsync(_params, invocation) {
        this._extension.serveTrusted(invocation, () => {
            const w = global.display.focus_window;
            const [x, y] = global.get_pointer();
            const [, , changes] = this._extension.keptStats();
            return new GLib.Variant('(tiiuusu)', [w ? w.get_id() : 0, x, y, this._clipboard, this._foreign, this._foreignName, changes]);
        });
    }

    KeptWindowAsync([id], invocation) {
        this._extension.serveTrusted(invocation, () => {
            const w = this._extension._find(id);
            if (!w)
                throw new Error('no such window');
            const actor = w.get_compositor_private();
            const focus = global.display.focus_window;
            let below = false;
            if (focus && focus !== w) {
                const s = global.display.sort_windows_by_stacking([w, focus]);
                below = s[s.length - 1] === focus;
            }
            const [kept, minimizedKept] = this._extension.keptStats();
            return new GLib.Variant('(bbuddbuu)', [
                w.located_on_workspace(global.workspace_manager.get_active_workspace()),
                w.minimized, actor?.opacity ?? 0, actor?.scale_x ?? 0, actor?.scale_y ?? 0, below, kept, minimizedKept,
            ]);
        });
    }

    // A gesture of the user that gives the focus to window `id`: a click
    // or Alt+Tab (a gesture that can change the focused window), or key,
    // ordinary typing, after which the window takes the focus on its own.
    SimulateGestureAsync([kind, id], invocation) {
        this._simulated(invocation, async () => {
            if (!['click', 'alt', 'super', 'key'].includes(kind))
                throw new Error(`unknown kind ${kind}`);
            const w = this._extension._find(id);
            if (!w)
                throw new Error('no such window');
            this._extension.simulateGesture(kind);
            Main.activateWindow(w, global.display.get_current_time_roundtrip());
            // Whether it took the focus: the guard may already have given
            // it back for a gesture that does not count.
            return new GLib.Variant('(b)', [await this._extension._focused(w)]);
        });
    }

    // For `ms`, the virtual device named `name` counts as physical: a
    // RemoteDesktop session of the selftest plays the user's mouse, whose
    // click on a notification must make a token of the user (US-101).
    SimulatePhysicalDeviceAsync([name, ms], invocation) {
        this._simulated(invocation, () => {
            this._extension.simulatePhysicalDevice(name, ms);
            return new GLib.Variant('()', []);
        });
    }

    SimulateRearmHeldAsync([ms], invocation) {
        this._simulated(invocation, () => {
            this._extension.simulateRearmFor(ms);
            return new GLib.Variant('()', []);
        });
    }

    RearmRepeatsAsync(_params, invocation) {
        this._extension.serveTrusted(invocation, () => new GLib.Variant('(u)', [this._extension.rearmRepeats()]));
    }

    _stopCounting() {
        for (const id of this._filters ?? [])
            Clutter.Event.remove_filter(id);
        this._filters = [];
        if (this._captured)
            global.stage.disconnect(this._captured);
        this._captured = 0;
    }

    // The instrument of probe A24: each event the Shell processes, counted
    // by source device and type, while on. It listens at three points at
    // once and keeps their counts apart (a type becomes `type@point`):
    // a Clutter event filter for every stage, one for global.stage, and
    // the stage's captured-event signal. On the session of 2026-11-21 the
    // filter bound to global.stage counted nothing on the native backend,
    // where it counted every event on the headless one: the points tell
    // which one sees the events, a failure to install is counted as
    // `error@point` with its message as the device name.
    CountEventsAsync([on], invocation) {
        this._extension.serveTrusted(invocation, () => {
            this._stopCounting();
            if (on) {
                this._counts = new Map();
                const points = [
                    ['filter-any', () => this._filters.push(Clutter.Event.add_filter(null, e => this._count(e, 'filter-any')))],
                    ['filter-stage', () => this._filters.push(Clutter.Event.add_filter(global.stage, e => this._count(e, 'filter-stage')))],
                    ['captured', () => {
                        this._captured = global.stage.connect('captured-event', (_actor, e) => this._count(e, 'captured'));
                    }],
                ];
                for (const [point, install] of points) {
                    try {
                        install();
                    } catch (e) {
                        this._add(String(e), '', `error@${point}`);
                    }
                }
            }
            return new GLib.Variant('()', []);
        });
    }

    _add(name, node, kind) {
        const key = `${name}\n${kind}`;
        const c = this._counts.get(key) ?? {name, node, kind, count: 0};
        c.count++;
        this._counts.set(key, c);
    }

    _count(event, point) {
        let type;
        switch (event.type()) {
        case Clutter.EventType.MOTION:
            type = 'motion';
            break;
        case Clutter.EventType.BUTTON_PRESS:
        case Clutter.EventType.BUTTON_RELEASE:
            type = 'button';
            break;
        case Clutter.EventType.KEY_PRESS:
        case Clutter.EventType.KEY_RELEASE:
            type = 'key';
            break;
        case Clutter.EventType.SCROLL:
            type = 'scroll';
            break;
        default:
            return Clutter.EVENT_PROPAGATE;
        }
        // An event Clutter derived from another (a key repeat, an input
        // method's replay, a synthetic one) has no gesture of its own.
        const flags = event.get_flags();
        if (flags & (Clutter.EventFlags.FLAG_REPEATED | Clutter.EventFlags.FLAG_INPUT_METHOD | Clutter.EventFlags.FLAG_SYNTHETIC))
            type = `${type}-derived`;
        // Without a source device, the event is counted under the logical
        // device it came through, its node empty.
        const device = event.get_source_device();
        if (device)
            this._add(device.get_device_name() ?? '?', device.get_device_node() ?? '', `${type}@${point}`);
        else
            this._add(`(no source) ${event.get_device()?.get_device_name() ?? '?'}`, '', `${type}@${point}`);
        return Clutter.EVENT_PROPAGATE;
    }

    EventCountsAsync(_params, invocation) {
        this._extension.serveTrusted(invocation, () => {
            const out = [];
            for (const c of this._counts?.values() ?? [])
                out.push([c.name, c.node, c.kind, c.node !== '', c.count]);
            return new GLib.Variant('(a(sssbu))', [out]);
        });
    }

    SimulatePhysicalAsync([kind], invocation) {
        const uid = String(Gio.Credentials.new().get_unix_user());
        if (!inTestSession(GLib.getenv('NC_SESSION'), GLib.getenv('XDG_RUNTIME_DIR'), uid)) {
            invocation.return_dbus_error(DENIED, 'neo-compute: simulated gestures exist only in a test session');
            return;
        }
        this._extension.serveTrusted(invocation, () => {
            if (kind !== 'pointer' && kind !== 'key')
                throw new Error(`unknown kind ${kind}`);
            this._extension.recordInput('neo-compute simulated device', '/dev/input/simulated', kind);
            return new GLib.Variant('()', []);
        });
    }

    _simulated(invocation, answer) {
        const uid = String(Gio.Credentials.new().get_unix_user());
        if (!inTestSession(GLib.getenv('NC_SESSION'), GLib.getenv('XDG_RUNTIME_DIR'), uid)) {
            invocation.return_dbus_error(DENIED, 'neo-compute: simulated gestures exist only in a test session');
            return;
        }
        this._extension.serveTrusted(invocation, answer);
    }

    // A physical motion: the pointer moves by (dx, dy) from where it is,
    // and the gesture is classified physical with the position it reached.
    SimulateMotionAsync([dx, dy], invocation) {
        this._simulated(invocation, () => {
            const [x, y] = global.get_pointer();
            global.stage.get_context().get_backend().get_default_seat().warp_pointer(x + dx, y + dy);
            this._extension.recordInput('neo-compute simulated device', '/dev/input/simulated', 'pointer', [x + dx, y + dy]);
            return new GLib.Variant('()', []);
        });
    }

    SimulateRearmAsync(_params, invocation) {
        this._simulated(invocation, () => {
            this._extension.simulateNextRearm();
            return new GLib.Variant('()', []);
        });
    }

    RearmStatsAsync(_params, invocation) {
        this._extension.serveTrusted(invocation, () => new GLib.Variant('(uu)', this._extension.rearmStats()));
    }

    IndicatorAsync(_params, invocation) {
        this._extension.serveTrusted(invocation, () => new GLib.Variant('(ssbbb(iiii))', this._extension.indicatorState()));
    }

    // ------------------------------------------------------------ probe A25 (US-095)

    // Writes `texture` (or its `geometry` in texture pixels) raw into `fd`:
    // the one route from Cogl to bytes that GJS gives, since GJS hands a C
    // function that fills an array a copy of it (gjs_byte_array_get_bytes),
    // never the array itself. composite_to_stream reads the texture into a
    // cairo surface, makes a GdkPixbuf of it, writes that pixbuf as PNG to a
    // sink, and only then returns the pixbuf, whose bytes go to the fd.
    async _deliver(fd, texture, geometry, t0) {
        const t1 = microseconds();
        const sink = Gio.MemoryOutputStream.new_resizable();
        const [x, y, w, h] = geometry ?? [0, 0, -1, -1];
        const pixbuf = await Shell.Screenshot.composite_to_stream(texture, x, y, w, h, 1, null, 0, 0, 1, sink);
        sink.close(null);
        const t2 = microseconds();
        const bytes = pixbuf.read_pixel_bytes();
        const out = new GioUnix.OutputStream({fd, close_fd: true});
        const size = bytes.get_size();
        let done = 0;
        while (done < size) {
            const n = out.write_bytes(done === 0 ? bytes : GLib.Bytes.new_from_bytes(bytes, done, size - done), null);
            if (n <= 0)
                throw new Error('short write');
            done += n;
        }
        out.close(null);
        const t3 = microseconds();
        return new GLib.Variant('(uuuutttt)', [pixbuf.get_width(), pixbuf.get_height(), pixbuf.get_rowstride(),
            pixbuf.get_n_channels(), t1 - t0, t2 - t1, t3 - t2, sink.get_data_size()]);
    }

    // The whole stage, as the Shell's screenshot key takes it.
    CaptureScreenAsync([index], invocation) {
        const fd = fdOf(invocation, index);
        this._extension.serveTrusted(invocation, async () => {
            if (fd < 0)
                throw new Error('no descriptor');
            const t0 = microseconds();
            const [content] = await new Shell.Screenshot().screenshot_stage_to_content();
            return this._deliver(fd, content.get_texture(), null, t0);
        });
    }

    // One window's actor painted offscreen (the screenshot-window key's
    // route), cropped to its frame: what covers it is not painted.
    CaptureWindowAsync([index, id], invocation) {
        const fd = fdOf(invocation, index);
        this._extension.serveTrusted(invocation, () => {
            if (fd < 0)
                throw new Error('no descriptor');
            const t0 = microseconds();
            const w = this._extension._find(id);
            const actor = w?.get_compositor_private();
            if (!actor)
                throw new Error('no such window');
            const content = actor.paint_to_content(null);
            if (!content)
                throw new Error('the actor painted nothing');
            const f = w.get_frame_rect();
            const b = w.get_buffer_rect();
            const s = actor.get_resource_scale();
            const geometry = [Math.round((f.x - b.x) * s), Math.round((f.y - b.y) * s), Math.round(f.width * s), Math.round(f.height * s)];
            return this._deliver(fd, content.get_texture(), geometry, t0);
        });
    }

    // Whether Cogl's get_data reaches a Uint8Array GJS passes: the direct
    // route to the pixels, measured rather than read in GJS's source.
    GetDataReachesAsync(_params, invocation) {
        this._extension.serveTrusted(invocation, async () => {
            const [content] = await new Shell.Screenshot().screenshot_stage_to_content();
            const texture = content.get_texture();
            const stride = texture.get_width() * 4;
            const buf = new Uint8Array(stride * texture.get_height());
            const n = texture.get_data(Cogl.PixelFormat.BGRA_8888_PRE, stride, buf);
            return new GLib.Variant('(ib)', [n, buf.some(v => v !== 0)]);
        });
    }

    _stopDamage() {
        if (this._damage?.actor && this._damage.id)
            this._damage.actor.disconnect(this._damage.id);
        this._damage = null;
    }

    // Counts the damage Mutter signals on one window's actor from now on;
    // id 0 stops.
    WatchDamageAsync([id], invocation) {
        this._extension.serveTrusted(invocation, () => {
            this._stopDamage();
            if (id !== 0) {
                const actor = this._extension._find(id)?.get_compositor_private();
                if (!actor)
                    throw new Error('no such window');
                const watch = {actor, id: 0, count: 0};
                watch.id = actor.connect('damaged', () => watch.count++);
                this._damage = watch;
            }
            return new GLib.Variant('()', []);
        });
    }

    DamageCountAsync(_params, invocation) {
        this._extension.serveTrusted(invocation, () => new GLib.Variant('(u)', [this._damage?.count ?? 0]));
    }

    // ------------------------------------------------------------ screen sharing (US-097, D11)

    // GNOME's screen sharing indicator: whether it shows, and the
    // ScreenCast handles it would stop.
    SharingIndicatorAsync(_params, invocation) {
        this._extension.serveTrusted(invocation, () => {
            const indicator = Main.panel.statusArea['screenSharing'];
            return new GLib.Variant('(bu)', [indicator?.visible ?? false, indicator?._handles?.size ?? 0]);
        });
    }

    // What a click on that indicator does: every sharing handle stops.
    StopSharingAsync(_params, invocation) {
        this._simulated(invocation, () => {
            const indicator = Main.panel.statusArea['screenSharing'];
            if (!indicator)
                throw new Error('no screen sharing indicator');
            indicator._stopSharing();
            return new GLib.Variant('()', []);
        });
    }
}
