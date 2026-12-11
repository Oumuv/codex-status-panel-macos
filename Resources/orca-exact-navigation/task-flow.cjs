'use strict';

const { parseSessionID, resolveIdentity, resolveTab, sameIdentity, checkContinuity } = require('./identity.cjs');
const { sameTaskIdentity, taskPlaceResponse } = require('./task-identity.cjs');
const { resolveWindow, checkWorkspace } = require('./navigation.cjs');
const BUNDLE = 'com.stablyai.orca';
const requireEvidence = (condition, code) => {
    if (!condition) throw Object.assign(new Error(code), { code });
};

// One frame supplies both the exact pane association and tab state. Revalidate
// provider identity at mutation boundaries, without nested duplicate snapshots.
async function navigateProviderTask({ threadID, windowID, authorized, runtimeID,
    readTaskIdentity, runtime, activateWorkspace, selectFolderWorkspace, listWindows, restoreWindow,
    readFrontmost, waitForNextObservation = async () => {}, now = () => performance.now() }) {
    requireEvidence(authorized === true, 'navigation_authorization_required');
    const thread = parseSessionID(threadID);
    const started = now();
    const metrics = { snapshotReads: 0, windowReads: 0, identityReads: 0 };
    const attemptedStages = [];
    let stage = 'task_identity';
    let provider;
    const readProvider = async () => { metrics.identityReads++; return readTaskIdentity(thread); };
    const recheck = async () => requireEvidence(sameTaskIdentity(provider, await readProvider()), 'task_identity_changed');
    let pinnedPlace;
    const snapshot = async () => {
        metrics.snapshotReads++;
        const frame = await runtime.readTabs(provider.worktreeID, runtimeID);
        const place = resolveIdentity(taskPlaceResponse(frame, provider, runtimeID), provider.sessionID, runtimeID);
        if (pinnedPlace) requireEvidence(sameIdentity(pinnedPlace, place), 'place_changed_during_navigation');
        else pinnedPlace = place;
        return { identity: place, tab: resolveTab(frame, place) };
    };
    let pinnedWindow;
    const window = async () => {
        metrics.windowReads++;
        const frame = await listWindows(runtimeID);
        const resolved = resolveWindow(frame, windowID, runtimeID, pinnedWindow);
        requireEvidence(Number.isSafeInteger(resolved.windowID) && resolved.windowID > 0, 'explicit_window_id_required');
        pinnedWindow ??= resolved;
        return resolved;
    };
    try {
        provider = await readProvider();
        stage = 'target_tab_lookup';
        const initial = await snapshot();
        stage = 'window_lookup';
        await window();
        await recheck();
        stage = 'workspace_request'; attemptedStages.push(stage);
        if (provider.workspaceKind === 'folder') {
            requireEvidence(typeof selectFolderWorkspace === 'function', 'folder_sidebar_unavailable');
            checkWorkspace(await selectFolderWorkspace(initial.tab, pinnedWindow), initial.tab);
        } else {
            checkWorkspace(await activateWorkspace(initial.tab), initial.tab);
        }

        stage = 'workspace_recheck';
        const prepared = await snapshot();
        // Workspace materialization can replace a headless tab/group. Bind the
        // new frame through the same exact session, never an old opaque tab ID.
        await window();
        await recheck();
        stage = 'tab_activation'; attemptedStages.push(stage);
        const accepted = resolveTab(await runtime.activateTab(prepared.tab), prepared.identity);
        checkContinuity(prepared.tab, accepted);
        let previous = accepted, active = prepared, consecutive = accepted.isActive ? 1 : 0;
        for (let attempt = 0; attempt < 6 && consecutive < 2; attempt++) {
            if (attempt > 0) await waitForNextObservation();
            active = await snapshot();
            checkContinuity(previous, active.tab);
            previous = active.tab;
            consecutive = active.tab.isActive ? consecutive + 1 : 0;
        }
        requireEvidence(consecutive >= 2, 'exact_tab_not_active');

        stage = 'window_recheck';
        await window();
        await recheck();
        stage = 'window_restore'; attemptedStages.push(stage);
        const restored = await restoreWindow(pinnedWindow);
        requireEvidence(restored?.accepted === true, 'window_restore_unconfirmed');
        // An activation refusal is advisory. Only independent observations can
        // establish whether Orca is actually foreground; do not re-activate it.
        stage = 'foreground_observation';
        let consecutiveFront = 0;
        for (let attempt = 0; attempt < 4 && consecutiveFront < 2; attempt++) {
            if (attempt > 0) await waitForNextObservation();
            let front;
            try { front = await readFrontmost(); }
            catch (error) {
                if (!['foreground_changed', 'foreground_observation_unavailable'].includes(error.code)) throw error;
            }
            consecutiveFront = front?.bundleID === BUNDLE && front.pid === pinnedWindow.pid ? consecutiveFront + 1 : 0;
        }
        await window();
        const final = await snapshot();
        checkContinuity(active.tab, final.tab);
        requireEvidence(final.tab.isActive, 'exact_tab_not_active');
        await recheck();
        const appFrontmost = consecutiveFront >= 2;
        return {
            status: appFrontmost ? 'exact_tab_active_app_frontmost_display_unverified' : 'exact_tab_selected_foreground_unconfirmed',
            identity: final.identity, tab: final.tab, window: pinnedWindow, providerIdentity: provider,
            workspaceRequested: true, windowRestoreAccepted: true, appFrontmost,
            foregroundVerified: false, displayedSessionVerified: false, userVisualConfirmationRequired: true,
            attemptedStages, metrics: { ...metrics, elapsedMS: Math.max(0, Math.round(now() - started)) },
        };
    } catch (error) {
        error.navigationStage = stage;
        error.workspaceKind = provider?.workspaceKind;
        error.attemptedStages = [...attemptedStages];
        throw error;
    }
}

module.exports = { navigateProviderTask };
