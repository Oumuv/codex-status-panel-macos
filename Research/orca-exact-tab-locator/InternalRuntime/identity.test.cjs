'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { parseSessionID, resolveRuntimeStatus, resolveIdentity, resolveTab, checkContinuity } = require('../../../Resources/orca-exact-navigation/identity.cjs');
const SID = '11111111-1111-4111-8111-111111111111';
const OTHER = '22222222-2222-4222-8222-222222222222';
const WORKTREE = '33333333-3333-4333-8333-333333333333::/synthetic/worktree';
const TAB = 'opaque-reopened-tab';
const PANE = `structured-agent-session-${SID}:44444444-4444-4444-8444-444444444444`;
const clone = value => structuredClone(value);

function identity() {
    return { ok: true, result: { orcaSessionId: SID, kind: 'chat', places: [{
        orcaSessionId: SID, kind: 'chat', hostId: 'local', worktreeId: WORKTREE, paneKey: PANE,
        title: 'Duplicate title', lastAssistantMessage: 'SYNTHETIC_PRIVATE_BODY',
    }] } };
}

function inventory() {
    return { ok: true, _meta: { runtimeId: 'runtime-1' }, result: {
        worktree: WORKTREE, publicationEpoch: 'renderer:one', snapshotVersion: 1,
        activeTabId: TAB, activeGroupId: 'group-1', activeTabType: 'agent-session',
        tabs: [{ id: TAB, type: 'agent-session', sessionId: SID, title: 'Duplicate title', isActive: true }],
        tabGroups: [{ id: 'group-1', activeTabId: TAB, tabOrder: [TAB] }],
    } };
}

test('full UUID required; prefixes are not sufficient', () => {
    assert.equal(parseSessionID(`orca_session_id:${SID}`), SID);
    assert.throws(() => parseSessionID(SID.slice(0, 8)), { code: 'invalid_session_id' });
});

test('a ready local runtime uses consistent process identity across version changes', () => {
    const status = { ok: true, _meta: { runtimeId: 'runtime-1' }, result: {
        app: { running: true }, runtime: { reachable: true, state: 'ready', appVersion: '1.4.292', runtimeId: 'runtime-1' },
    } };
    for (const version of ['1.4.292', '1.4.301', '1.4.304', '2.0.0-beta.1', undefined]) {
        status.result.runtime.appVersion = version;
        assert.equal(resolveRuntimeStatus(status), 'runtime-1');
    }
    const differentRuntime = clone(status); differentRuntime._meta.runtimeId = 'runtime-2';
    assert.throws(() => resolveRuntimeStatus(differentRuntime), { code: 'runtime_id_missing' });
    status.result.runtime.state = 'starting';
    assert.throws(() => resolveRuntimeStatus(status), { code: 'runtime_unavailable' });
});

test('public identity responses must come from the pinned runtime when requested', () => {
    const r = identity(); r._meta = { runtimeId: 'runtime-1' };
    assert.equal(resolveIdentity(r, SID, 'runtime-1').sessionID, SID);
    assert.throws(() => resolveIdentity(r, SID, 'runtime-2'), { code: 'runtime_changed' });
    assert.throws(() => resolveIdentity(identity(), SID, 'runtime-1'), { code: 'runtime_changed' });
});

test('opaque tab identity survives title changes and omits previews', () => {
    const original = identity();
    const renamed = clone(original);
    renamed.result.places[0].title = 'Renamed';
    const resolved = resolveIdentity(renamed, SID);
    assert.deepEqual(resolved, resolveIdentity(original, SID));
    const tab = resolveTab(inventory(), resolved);
    assert.equal(tab.tabID, TAB);
    assert(!JSON.stringify({ resolved, tab }).includes('SYNTHETIC_PRIVATE_BODY'));
    assert(!JSON.stringify({ resolved, tab }).includes('Duplicate title'));
});

test('multiple places, terminal kind and remote places are rejected', () => {
    const ambiguous = identity(); ambiguous.result.places.push(clone(ambiguous.result.places[0]));
    assert.throws(() => resolveIdentity(ambiguous, SID), { code: 'place_not_unique' });
    const terminal = identity(); terminal.result.kind = 'terminal';
    assert.throws(() => resolveIdentity(terminal, SID), { code: 'unsupported_session_kind' });
    const remote = identity(); remote.result.places[0].hostId = 'ssh:synthetic';
    assert.throws(() => resolveIdentity(remote, SID), { code: 'nonlocal_place' });
});

test('same-title siblings and duplicate exact tabs are refused', () => {
    const place = resolveIdentity(identity(), SID);
    const wrong = inventory(); wrong.result.tabs[0].sessionId = OTHER;
    assert.throws(() => resolveTab(wrong, place), { code: 'session_tab_not_unique' });
    const repeated = inventory(); repeated.result.tabs.push({ ...repeated.result.tabs[0], id: 'second-tab' });
    assert.throws(() => resolveTab(repeated, place), { code: 'session_tab_not_unique' });
});

test('duplicate tab IDs and membership in two groups are rejected', () => {
    const id = resolveIdentity(identity(), SID);
    const duplicateID = inventory(); duplicateID.result.tabs.push({ id: TAB, type: 'terminal' });
    assert.throws(() => resolveTab(duplicateID, id), { code: 'tab_id_not_unique' });
    const groups = inventory(); groups.result.tabGroups.push({ id: 'group-2', tabOrder: [TAB] });
    assert.throws(() => resolveTab(groups, id), { code: 'tab_group_not_unique' });
    const duplicateGroupID = inventory(); duplicateGroupID.result.tabGroups.push({ id: 'group-1', tabOrder: [] });
    assert.throws(() => resolveTab(duplicateGroupID, id), { code: 'tab_group_not_unique' });
    const emptyGroupID = inventory(); emptyGroupID.result.tabGroups[0].id = '';
    assert.throws(() => resolveTab(emptyGroupID, id), { code: 'tab_group_not_unique' });
});

test('tab continuity rejects a restarted runtime, replaced publication and stale snapshot', () => {
    const before = resolveTab(inventory(), resolveIdentity(identity(), SID));
    assert.throws(() => checkContinuity(before, { ...before, runtimeID: 'runtime-2' }), { code: 'runtime_changed' });
    assert.throws(() => checkContinuity(before, { ...before, publicationEpoch: 'other' }), { code: 'publication_changed' });
    assert.throws(() => checkContinuity(before, { ...before, snapshotVersion: 0 }), { code: 'snapshot_regressed' });
});
