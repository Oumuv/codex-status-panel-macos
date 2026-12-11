'use strict';

const { selectFolderSidebar } = require('./folder-sidebar.cjs');
const pluginKey = 'local.codex-panel-folder-open-probe';
const handler = 'folder.open';
const sidebarAbsent = new Set(['folder_sidebar_row_not_visible', 'folder_sidebar_list_not_found']);
const pluginAbsent = new Set(['plugin_not_found', 'plugin_system_disabled']);

function fail(code) { throw Object.assign(new Error(code), { code }); }

async function selectFolderWorkspace(tab, window, options) {
    const { client, remaining, signal, orcaVersion, onMutation,
        selectSidebar = selectFolderSidebar } = options;
    try {
        return selectSidebar(tab, window, options);
    } catch (error) {
        if (!sidebarAbsent.has(error.code)) throw error;
        // These AX outcomes are returned before a press. Never retry a press
        // whose delivery or result could not be confirmed.
        if (orcaVersion !== '1.4.301' || tab.runtimeID !== window.runtimeID
            || typeof tab.worktreeID !== 'string' || !/^folder:[A-Za-z0-9_-]{1,128}$/.test(tab.worktreeID)) {
            throw error;
        }
    }

    const budget = Math.min(2200, remaining());
    if (!Number.isFinite(budget) || budget <= 0 || signal?.aborted) fail('deadline_exceeded');
    // Same fixed operation as 'orca plugin dev request', with the probe's
    // existing local transport and runtime pin retained across a restart.
    onMutation();
    let response;
    try {
        response = await client.call('plugins.devRequest', {
            pluginKey, name: handler, input: { workspaceId: tab.worktreeID }, timeoutMs: budget,
        }, { timeoutMs: budget, signal, preflightRuntimeId: tab.runtimeID });
    } catch (error) {
        if (pluginAbsent.has(error.code)) fail('folder_open_plugin_unavailable');
        fail('folder_open_plugin_unconfirmed');
    }

    if (response?._meta?.runtimeId !== tab.runtimeID) fail('runtime_changed');
    const reply = response.result;
    if (response.ok !== true || reply?.pluginKey !== pluginKey || reply.name !== handler
        || reply.result?.opened !== true || reply.result.workspaceId !== tab.worktreeID) {
        fail('folder_open_plugin_unconfirmed');
    }
    return { ok: true, _meta: { runtimeId: tab.runtimeID }, result: {
        activated: true, worktreeId: tab.worktreeID, hostWindow: 'requested',
    } };
}

module.exports = { selectFolderWorkspace };
