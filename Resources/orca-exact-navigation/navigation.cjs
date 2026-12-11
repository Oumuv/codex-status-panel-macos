'use strict';

const BUNDLE = 'com.stablyai.orca';

function requireEvidence(condition, code) {
    if (!condition) throw Object.assign(new Error(code), { code });
}

function resolveWindow(response, windowID, runtimeID, previous) {
    requireEvidence(response?.ok === true, 'window_inventory_failed');
    requireEvidence(response._meta?.runtimeId === runtimeID, 'runtime_changed');
    const app = response.result?.app, windows = response.result?.windows;
    requireEvidence(app?.bundleId === BUNDLE && app.isRunning === true
        && Number.isSafeInteger(app.pid) && app.pid > 0, 'orca_process_unproven');
    requireEvidence(Array.isArray(windows), 'window_inventory_invalid');
    let candidates = windows;
    const roles = response.result.nativeWindowRoles;
    if (roles !== undefined) {
        requireEvidence(roles?.source === 'native_ax_surface_url' && roles.pid === app.pid
            && roles.bundleID === BUNDLE && Array.isArray(roles.windows)
            && roles.windows.length === windows.length, 'window_inventory_changed');
        const ids = new Set();
        for (const w of windows) {
            requireEvidence(Number.isSafeInteger(w?.id) && w.id > 0 && !ids.has(w.id)
                && w.app?.pid === app.pid && w.app?.bundleId === BUNDLE, 'window_inventory_invalid');
            ids.add(w.id);
            const matching = roles.windows.filter(r => r.windowID === w.id);
            requireEvidence(matching.length === 1, 'window_inventory_changed');
            requireEvidence(['workspace', 'dashboard'].includes(matching[0].kind), 'window_ownership_unproven');
        }
        candidates = windows.filter(w => roles.windows.some(r => r.windowID === w.id && r.kind === 'workspace'));
    }
    // A unique workspace renderer can coexist with proven dashboard surfaces.
    // Other windows and multiple workspace renderers remain unsupported.
    requireEvidence(candidates.length === 1, 'window_ownership_unproven');
    const w = candidates[0];
    windowID ??= w.id;
    requireEvidence(w?.id === windowID && w.app?.pid === app.pid
        && w.app?.bundleId === BUNDLE, 'requested_window_unavailable');
    const resolved = { windowID, pid: app.pid, runtimeID };
    if (previous) requireEvidence(previous.pid === resolved.pid
        && previous.windowID === resolved.windowID
        && previous.runtimeID === runtimeID, 'window_process_changed');
    return resolved;
}

function checkWorkspace(response, tab) {
    requireEvidence(response?.ok === true, 'workspace_request_failed');
    requireEvidence(response._meta?.runtimeId === tab.runtimeID, 'runtime_changed');
    const r = response.result;
    requireEvidence(r?.activated === true && r.hostWindow === 'requested'
        && r.worktreeId === tab.worktreeID, 'workspace_request_unconfirmed');
}

module.exports = { resolveWindow, checkWorkspace };
