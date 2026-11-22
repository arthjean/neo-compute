// gjs -m tests/linux/gnome/benchGuard_test.js: SimulatePhysical's guard
// (decision 0014, P12) accepts a test session only. Run by zig build test.
import {inTestSession} from '../../../src/backend/linux/gnome/extension/benchGuard.js';

const cases = [
    // [NC_SESSION, XDG_RUNTIME_DIR, uid, accepted]
    ['gnome', '/run/user/1000/nc-7gk48t', '1000', true],
    [null, '/run/user/1000/nc-7gk48t', '1000', false],
    ['', '/run/user/1000/nc-7gk48t', '1000', false],
    ['gnome', '/run/user/1000', '1000', false],
    ['gnome', null, '1000', false],
    ['gnome', '/run/user/1001/nc-7gk48t', '1000', false],
    ['gnome', '/run/user/1000/nc-', '1000', false],
    ['gnome', '/run/user/1000/nc-x/../..', '1000', false],
    ['gnome', '/run/user/1000/nc-x/sub', '1000', false],
    ['gnome', '/tmp/run/user/1000/nc-x', '1000', false],
];
let failed = 0;
for (const [session, rt, uid, want] of cases) {
    const got = inTestSession(session, rt, uid);
    if (got !== want) {
        printerr(`benchGuard: inTestSession(${session}, ${rt}, ${uid}) is ${got}, want ${want}`);
        failed++;
    }
}
if (failed > 0)
    imports.system.exit(1);
print(`benchGuard: ${cases.length} cases ok`);
