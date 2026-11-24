// Simulated physical gestures (decision 0014, P12). Embedded and installed
// only by a build with -Dtest-hooks=true: a release build ships neither this
// file nor org.neocompute.Shell1.Test.xml. Even then a call is accepted only
// inside a test session of tools/linux-session, the one place without any
// physical device: NC_SESSION set and XDG_RUNTIME_DIR under
// /run/user/<uid>/nc-. Anywhere else the caller gets AccessDenied and no
// event is produced.

import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import {inTestSession} from './benchGuard.js';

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
    }

    disable() {
        this._stopCounting();
        this._impl.unexport();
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
}
