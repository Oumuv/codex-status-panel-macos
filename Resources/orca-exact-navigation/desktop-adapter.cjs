'use strict';

const { randomUUID } = require('node:crypto');
const BUNDLE = 'com.stablyai.orca';

// Fixed operations equivalent to current public worktree/computer CLI commands.
function createDesktopAdapter({ client, runtimeID, remaining, signal, onMutation = () => {},
    beforeMutation = async () => {}, activateApp, readWindowRoles }) {
    const attempted = new Set();
    const session = `exact-tab-${randomUUID()}`;
    const requireValue = (condition, code) => {
        if (!condition) throw Object.assign(new Error(code), { code });
    };
    const call = async (method, params, expectedRuntimeID, mutation) => {
        requireValue(expectedRuntimeID === runtimeID, 'runtime_changed');
        let budget = remaining();
        requireValue(Number.isFinite(budget) && budget > 0, 'deadline_exceeded');
        if (mutation) {
            requireValue(!attempted.has(method), 'mutation_already_attempted');
            attempted.add(method);
            await beforeMutation();
            budget = remaining();
            requireValue(Number.isFinite(budget) && budget > 0, 'deadline_exceeded');
            onMutation(method);
        }
        const response = await client.call(method, params, {
            timeoutMs: Math.min(5000, budget), signal, preflightRuntimeId: runtimeID,
        });
        requireValue(response?.ok === true, 'desktop_request_failed');
        requireValue(response._meta?.runtimeId === runtimeID, 'runtime_changed');
        return response;
    };
    return Object.freeze({
        activateWorkspace: tab => {
            requireValue(typeof tab.worktreeID === 'string' && tab.worktreeID.length > 0, 'worktree_missing');
            return call('worktree.activate', { worktree: `id:${tab.worktreeID}`,
                navigation: 'host', notifyClients: false }, tab.runtimeID, true);
        },
        listWindows: async expectedRuntimeID => {
            const response = await call('computer.listWindows', { app: BUNDLE }, expectedRuntimeID);
            const result = response.result;
            const nativeWindowRoles = readWindowRoles ? await readWindowRoles(result?.app?.pid) : undefined;
            // Window titles, paths and geometry are not needed for identity checks.
            return { ok: true, _meta: { runtimeId: runtimeID }, result: {
                app: result?.app && { bundleId: result.app.bundleId, pid: result.app.pid,
                    isRunning: result.app.isRunning },
                windows: Array.isArray(result?.windows) ? result.windows.map(w => ({
                    id: w.id, app: { pid: w.app?.pid, bundleId: w.app?.bundleId },
                })) : undefined,
                ...(nativeWindowRoles ? { nativeWindowRoles } : {}),
            } };
        },
        restoreWindow: async window => {
            requireValue(Number.isSafeInteger(window.windowID) && window.windowID > 0
                && Number.isSafeInteger(window.pid) && window.pid > 0, 'window_identity_invalid');
            await call('computer.getAppState', {
                app: `pid:${window.pid}`, windowId: window.windowID,
                session, restoreWindow: true, noScreenshot: true,
            }, window.runtimeID, true);
            await beforeMutation();
            requireValue(typeof activateApp === 'function', 'native_activation_unavailable');
            let activated;
            try { activated = (await activateApp(window))?.accepted === true; }
            catch (error) {
                if (error.code !== 'native_activation_unconfirmed') throw error;
                activated = false;
            }
            // Do not inspect or expose the AX tree or use it to infer a session.
            return activated ? { accepted: true } : { accepted: true, appActivationAccepted: false };
        },
    });
}

module.exports = { createDesktopAdapter };
