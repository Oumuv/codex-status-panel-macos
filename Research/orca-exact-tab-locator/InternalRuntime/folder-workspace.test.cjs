'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { selectFolderWorkspace } = require('../../../Resources/orca-exact-navigation/folder-workspace.cjs');

const tab = { runtimeID: 'synthetic-runtime', worktreeID: 'folder:synthetic' };
const window = { runtimeID: tab.runtimeID, pid: 123, windowID: 7 };
const key = 'local.codex-panel-folder-open-probe';
const handler = 'folder.open';
const receipt = { ok: true, _meta: { runtimeId: tab.runtimeID }, result: {
    pluginKey: key, name: handler, result: { opened: true, workspaceId: tab.worktreeID },
} };
const fail = code => { throw Object.assign(new Error(code), { code }); };

function fixture({ sidebarCode = 'folder_sidebar_row_not_visible', reply = receipt, pluginError } = {}) {
    const events = [];
    const options = {
        orcaVersion: '1.4.301', remaining: () => 1900,
        selectSidebar() {
            events.push('sidebar');
            if (sidebarCode) fail(sidebarCode);
            return { sidebar: true };
        },
        client: { async call(...args) {
            events.push(args);
            if (pluginError) fail(pluginError);
            return reply;
        } },
        onMutation() { events.push('possibly delivered'); },
    };
    return { options, events, run: () => selectFolderWorkspace(tab, window, options) };
}

test('folder plugin can open the exact folder when its row or list is hidden', async () => {
    for (const sidebarCode of ['folder_sidebar_row_not_visible', 'folder_sidebar_list_not_found']) {
        const f = fixture({ sidebarCode });
        assert.deepEqual(await f.run(), { ok: true, _meta: { runtimeId: tab.runtimeID },
            result: { activated: true, worktreeId: tab.worktreeID, hostWindow: 'requested' } });
        assert.deepEqual(f.events, ['sidebar', 'possibly delivered', ['plugins.devRequest', {
            pluginKey: key, name: handler, input: { workspaceId: 'folder:synthetic' }, timeoutMs: 1900,
        }, { timeoutMs: 1900, signal: undefined, preflightRuntimeId: tab.runtimeID }]]);
    }
});

test('folder plugin is skipped after sidebar success, ambiguous evidence or uncertain press', async () => {
    const success = fixture({ sidebarCode: null });
    assert.deepEqual(await success.run(), { sidebar: true });
    assert.deepEqual(success.events, ['sidebar']);
    for (const sidebarCode of ['folder_sidebar_row_ambiguous', 'folder_sidebar_press_unconfirmed',
        'folder_sidebar_scan_incomplete']) {
        const f = fixture({ sidebarCode });
        await assert.rejects(f.run(), { code: sidebarCode });
        assert.deepEqual(f.events, ['sidebar']);
    }
});

test('folder plugin refuses stale runtime, unsupported versions, invalid IDs or expired budget', async () => {
    const f = fixture();
    await assert.rejects(selectFolderWorkspace(tab, { ...window, runtimeID: 'changed' }, f.options),
        { code: 'folder_sidebar_row_not_visible' });
    await assert.rejects(selectFolderWorkspace(tab, window, { ...f.options, orcaVersion: '1.4.292' }),
        { code: 'folder_sidebar_row_not_visible' });
    await assert.rejects(selectFolderWorkspace({ ...tab, worktreeID: 'folder:synthetic\n' }, window, f.options),
        { code: 'folder_sidebar_row_not_visible' });
    await assert.rejects(selectFolderWorkspace(tab, window, { ...f.options, remaining: () => 0 }),
        { code: 'deadline_exceeded' });
    assert.deepEqual(f.events, ['sidebar', 'sidebar', 'sidebar', 'sidebar']);
});

test('folder plugin reports unavailable separately and never repeats an uncertain request', async () => {
    for (const pluginError of ['plugin_not_found', 'plugin_system_disabled', 'timeout', 'plugin_request_failed']) {
        const f = fixture({ pluginError });
        const unavailable = pluginError.startsWith('plugin_') && pluginError !== 'plugin_request_failed';
        await assert.rejects(f.run(), { code: unavailable ? 'folder_open_plugin_unavailable' : 'folder_open_plugin_unconfirmed' });
        assert.equal(f.events.filter(Array.isArray).length, 1);
        assert.equal(f.events.at(1), 'possibly delivered');
    }
});

test('folder plugin requires the exact runtime and response identities', async () => {
    const changed = fixture({ reply: { ...receipt, _meta: { runtimeId: 'changed' } } });
    await assert.rejects(changed.run(), { code: 'runtime_changed' });
    for (const result of [{ ...receipt.result, pluginKey: 'different' }, { ...receipt.result, name: 'other' },
        { ...receipt.result, result: { opened: true, workspaceId: 'folder:other' } }]) {
        const f = fixture({ reply: { ...receipt, result } });
        await assert.rejects(f.run(), { code: 'folder_open_plugin_unconfirmed' });
        assert.equal(f.events.filter(Array.isArray).length, 1);
        assert.equal(f.events.at(1), 'possibly delivered');
    }
});
