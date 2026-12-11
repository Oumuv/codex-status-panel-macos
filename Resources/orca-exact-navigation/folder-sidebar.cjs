'use strict';

const { join } = require('node:path');
const { spawnSync } = require('node:child_process');

const refusalCodes = new Set(['folder_sidebar_unavailable', 'folder_sidebar_row_not_visible',
    'folder_sidebar_row_ambiguous', 'folder_sidebar_list_not_found', 'folder_sidebar_scan_incomplete',
    'folder_sidebar_press_unconfirmed', 'native_window_permission_required']);

function selectFolderSidebar(tab, window, { remaining, orcaVersion, onMutation = () => {}, run = spawnSync,
    executable = join(__dirname, '../../MacOS/CodexStatusPanel') }) {
    const fail = code => { throw Object.assign(new Error(code), { code }); };
    if (orcaVersion !== '1.4.301') fail('folder_sidebar_unsupported_version');
    if (tab.runtimeID !== window.runtimeID || typeof tab.worktreeID !== 'string'
        || !/^folder:[A-Za-z0-9_-]{1,128}$/.test(tab.worktreeID)
        || !Number.isSafeInteger(window.pid) || window.pid <= 0 || window.pid > 2147483647
        || !Number.isSafeInteger(window.windowID) || window.windowID <= 0 || window.windowID > 4294967295) {
        fail('folder_sidebar_invalid_request');
    }
    const budget = remaining();
    if (!Number.isFinite(budget) || budget <= 0) fail('deadline_exceeded');
    const args = ['--select-orca-folder', '--pid', String(window.pid), '--window-id', String(window.windowID),
        '--workspace', tab.worktreeID, '--authorize-exact-navigation'];
    const result = run(executable, args, { encoding: 'utf8', timeout: Math.min(1800, budget), maxBuffer: 4096,
        env: { PATH: '/usr/bin:/bin', LC_ALL: 'C' } });
    let report;
    try { report = JSON.parse(result.stdout); } catch { /* Delivery remains uncertain. */ }
    if (!result.error && result.status === 1 && report?.ok === false && refusalCodes.has(report.code)) {
        if (report.code === 'folder_sidebar_press_unconfirmed') onMutation();
        fail(report.code);
    }
    // The subprocess can time out after pressing. Count uncertain delivery as sent.
    onMutation();
    if (result.error || result.status !== 0 || report?.ok !== true || report.pid !== window.pid
        || report.windowID !== window.windowID || report.workspaceID !== tab.worktreeID) {
        fail('folder_sidebar_press_unconfirmed');
    }
    return { ok: true, _meta: { runtimeId: tab.runtimeID }, result: {
        activated: true, worktreeId: report.workspaceID, hostWindow: 'requested',
    } };
}

module.exports = { selectFolderSidebar };
