'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { selectFolderSidebar } = require('../../../Resources/orca-exact-navigation/folder-sidebar.cjs');
const tab = { worktreeID: 'folder:synthetic', runtimeID: 'synth-runtime' };
const window = { windowID: 7, pid: 123, runtimeID: tab.runtimeID };
const defaults = { orcaVersion: '1.4.301', remaining: () => 500, executable: '/synthetic/panel' };

test('sidebar selection requires an exact local workspace and matching native receipt', () => {
    let calls = 0, mutations = 0;
    const result = selectFolderSidebar(tab, window, { ...defaults, onMutation: () => mutations++, run(executable, args, options) {
        calls++;
        assert.equal(executable, defaults.executable);
        assert.deepEqual(args, ['--select-orca-folder', '--pid', '123', '--window-id', '7',
            '--workspace', 'folder:synthetic', '--authorize-exact-navigation']);
        assert.equal(options.timeout, 500);
        return { status: 0, stdout: JSON.stringify({ ok: true, pid: 123, windowID: 7, workspaceID: tab.worktreeID }) };
    } });
    assert.equal(result.result.worktreeId, tab.worktreeID);
    assert.equal(result.result.hostWindow, 'requested');
    assert.equal(calls, 1);
    assert.equal(mutations, 1);
});

test('an unsupported version or unpinned window prevents native sidebar selection', () => {
    const options = { ...defaults, run: () => assert.fail('unexpected subprocess') };
    assert.throws(() => selectFolderSidebar(tab, window, { ...options, orcaVersion: '1.4.292' }),
        { code: 'folder_sidebar_unsupported_version' });
    assert.throws(() => selectFolderSidebar(tab, { ...window, runtimeID: 'wrong' }, options),
        { code: 'folder_sidebar_invalid_request' });
    assert.throws(() => selectFolderSidebar({ ...tab, worktreeID: 'folder:synthetic\n' }, window, options),
        { code: 'folder_sidebar_invalid_request' });
});

test('an ambiguous row or mismatched receipt cannot lead to a second mutation', () => {
    for (const [nativeReply, code] of [
        [{ status: 1, stdout: '{"ok":false,"code":"folder_sidebar_row_ambiguous"}' }, 'folder_sidebar_row_ambiguous'],
        [{ status: 1, stdout: '{"ok":false,"code":"folder_sidebar_list_not_found"}' }, 'folder_sidebar_list_not_found'],
        [{ status: 1, stdout: '{"ok":false,"code":"folder_sidebar_scan_incomplete"}' }, 'folder_sidebar_scan_incomplete'],
        [{ status: 0, stdout: '{"ok":true,"pid":123,"windowID":9,"workspaceID":"folder:synthetic"}' }, 'folder_sidebar_press_unconfirmed'],
        [{ error: { code: 'ETIMEDOUT' } }, 'folder_sidebar_press_unconfirmed'],
    ]) {
        let calls = 0, mutations = 0;
        const run = () => { calls++; return nativeReply; };
        assert.throws(() => selectFolderSidebar(tab, window, { ...defaults, run, onMutation: () => mutations++ }), { code });
        assert.equal(calls, 1);
        assert.equal(mutations, code === 'folder_sidebar_press_unconfirmed' ? 1 : 0);
    }
});
