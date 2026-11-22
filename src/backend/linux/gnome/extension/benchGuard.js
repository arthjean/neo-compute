// Whether the Shell runs inside a test session of tools/linux-session
// (decision 0014, P12): NC_SESSION set and XDG_RUNTIME_DIR under
// /run/user/<uid>/nc-. Imports nothing, so gjs runs its test outside the
// Shell (benchGuard_test.js). Shipped with testHooks.js only.

export function inTestSession(session, runtimeDir, uid) {
    if (!session || !runtimeDir || !uid)
        return false;
    const prefix = `/run/user/${uid}/nc-`;
    if (!runtimeDir.startsWith(prefix) || runtimeDir.length === prefix.length)
        return false;
    // One folder below /run/user/<uid>, no way back up.
    const rest = runtimeDir.slice(prefix.length);
    return !rest.includes('/') && !rest.includes('..');
}
