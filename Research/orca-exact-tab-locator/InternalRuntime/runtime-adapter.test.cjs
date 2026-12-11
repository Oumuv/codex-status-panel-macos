'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createRuntimeAdapter } = require('../../../Resources/orca-exact-navigation/runtime-adapter.cjs');
const SID = '11111111-1111-4111-8111-111111111111';
const tab = { sessionID: SID, worktreeID: 'synthetic::/workspace', tabID: 'opaque-tab', runtimeID: 'runtime-1' };

function fixture(overrides = {}) {
    const calls = [], mutations = [];
    const adapter = createRuntimeAdapter({
        client: { call: async (...args) => { calls.push(args); return { ok: true }; } },
        runtimeID: 'runtime-1', remaining: () => 10000, signal: 'synthetic-signal',
        onMutation: () => mutations.push(true), ...overrides,
    });
    return { adapter, calls, mutations };
}

test('the adapter exposes only scoped reads and one fixed tab activation request', async () => {
    const f = fixture();
    assert.deepEqual(Object.keys(f.adapter).sort(), ['activateTab', 'readTabs']);
    await f.adapter.readTabs(tab.worktreeID);
    assert.deepEqual(f.calls[0], ['session.tabs.list', { worktree: 'id:synthetic::/workspace' }, {
        timeoutMs: 5000, signal: 'synthetic-signal', preflightRuntimeId: 'runtime-1',
    }]);
    assert.equal(f.mutations.length, 0);
});

test('host activation is pinned and cannot broadcast client navigation', async () => {
    const f = fixture(); await f.adapter.activateTab(tab);
    assert.deepEqual(f.calls[0], ['session.tabs.activate', {
        worktree: 'id:synthetic::/workspace', tabId: 'opaque-tab', navigation: 'host', notifyClients: false,
    }, { timeoutMs: 5000, signal: 'synthetic-signal', preflightRuntimeId: 'runtime-1' }]);
    assert.equal(f.mutations.length, 1);
});

test('a changed runtime refuses reads and mutations before transport', () => {
    const f = fixture();
    assert.throws(() => f.adapter.readTabs(tab.worktreeID, 'runtime-2'), { code: 'runtime_changed' });
    assert.throws(() => f.adapter.activateTab({ ...tab, runtimeID: 'runtime-2' }), { code: 'runtime_changed' });
    assert.equal(f.calls.length, 0); assert.equal(f.mutations.length, 0);
});

test('an uncertain mutation cannot be retried', async () => {
    let count = 0;
    const f = fixture({ client: { call: async () => {
        count++; throw Object.assign(new Error('synthetic timeout'), { code: 'deadline_exceeded' });
    } } });
    await assert.rejects(f.adapter.activateTab(tab), { code: 'deadline_exceeded' });
    assert.throws(() => f.adapter.activateTab(tab), { code: 'mutation_already_attempted' });
    assert.equal(count, 1); assert.equal(f.mutations.length, 1);
});

test('an exhausted deadline sends nothing and is not marked as possibly sent', () => {
    const f = fixture({ remaining: () => 0 });
    assert.throws(() => f.adapter.activateTab(tab), { code: 'deadline_exceeded' });
    assert.equal(f.calls.length, 0); assert.equal(f.mutations.length, 0);
});

test('malformed identities never reach the client', () => {
    const f = fixture();
    assert.throws(() => f.adapter.activateTab({ ...tab, sessionID: SID.slice(0, 8) }), { code: 'invalid_session_id' });
    assert.throws(() => f.adapter.activateTab({ ...tab, tabID: '' }), { code: 'tab_id_missing' });
    assert.throws(() => f.adapter.readTabs(''), { code: 'worktree_missing' });
    assert.equal(f.calls.length, 0); assert.equal(f.mutations.length, 0);
});

test('the remaining overall budget limits individual RPCs', async () => {
    const f = fixture({ remaining: () => 71 });
    await f.adapter.readTabs(tab.worktreeID);
    assert.equal(f.calls[0][2].timeoutMs, 71);
});

test('changed task metadata stops activation before transport or possible-delivery marking',async()=>{
    const f=fixture({beforeMutation:async()=>{throw Object.assign(new Error(),{code:'task_identity_changed'});}});
    await assert.rejects(f.adapter.activateTab(tab),{code:'task_identity_changed'});
    assert.equal(f.calls.length,0);assert.equal(f.mutations.length,0);
});

test('a pending identity recheck cannot admit two concurrent activation requests',async()=>{
    let release;
    const waiting=new Promise(resolve=>{release=resolve;});
    const f=fixture({beforeMutation:()=>waiting});
    const first=f.adapter.activateTab(tab);
    assert.throws(()=>f.adapter.activateTab(tab),{code:'mutation_already_attempted'});
    release();await first;assert.equal(f.calls.length,1);
});
