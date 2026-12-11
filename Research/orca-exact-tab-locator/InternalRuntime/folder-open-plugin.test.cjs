'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');

async function fixture({ available = true, response = { opened: true } } = {}) {
    const { default: activate } = await import('../FolderOpenPlugin/index.mjs');
    let handle;
    const calls = [];
    activate({
        panels: { handle: (name, handler) => {
            assert.equal(name, 'folder.open');
            handle = handler;
        } },
        host: {
            has: name => name === 'workspace.open' && available,
            call: async (...args) => { calls.push(args); return response; },
        },
    });
    return { handle, calls };
}

test('plugin sends only the exact folder ID to Orca workspace.open', async () => {
    const { handle, calls } = await fixture();
    assert.deepEqual(calls, []);
    const input = { workspaceId: 'folder:synthetic-id' };
    assert.deepEqual(await handle(input), { ...input, opened: true });
    assert.deepEqual(calls, [['workspace.open', input]]);
});

test('plugin rejects titles, other kinds, and additional scope fields without opening anything', async () => {
    const { handle, calls } = await fixture();
    for (const input of [null, [], { workspaceId: '需求处理' }, { workspaceId: 'worktree:fixture' },
        { workspaceId: 'folder:synthetic\n' }, { workspaceId: 'folder:synthetic', hostId: 'ssh:other' }]) {
        await assert.rejects(handle(input), { code: 'invalid_folder_workspace_id' });
    }
    assert.deepEqual(calls, []);
});

test('plugin refuses absent API and does not retry unconfirmed delivery', async () => {
    const unavailable = await fixture({ available: false });
    const input = { workspaceId: 'folder:synthetic-id' };
    await assert.rejects(unavailable.handle(input), { code: 'workspace_open_unavailable' });
    assert.deepEqual(unavailable.calls, []);

    const refused = await fixture({ response: { opened: false } });
    await assert.rejects(refused.handle(input), { code: 'workspace_open_unconfirmed' });
    assert.equal(refused.calls.length, 1);
});
