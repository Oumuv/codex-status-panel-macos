'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { parseArguments, failureReport } = require('../../../Resources/orca-exact-navigation/probe.cjs');
const SID = '11111111-1111-4111-8111-111111111111';
const base = ['navigate-task', '--thread', SID, '--authorize-exact-navigation'];
const { checkedVersion } = require('../../../Resources/orca-exact-navigation/compatibility.cjs');
const { resolveRuntimeStatus } = require('../../../Resources/orca-exact-navigation/identity.cjs');

test('reviewed CLI versions still require the running backend to match exactly', () => {
    for (const version of ['1.4.292', '1.4.301']) {
        assert.equal(checkedVersion(version + '\n'), version);
        const status = { ok: true, _meta: { runtimeId: 'runtime-1' }, result: { app: { running: true },
            runtime: { appVersion: version, reachable: true, state: 'ready', runtimeId: 'runtime-1' } } };
        assert.equal(resolveRuntimeStatus(status, checkedVersion(version)), 'runtime-1');
        status.result.runtime.appVersion = version === '1.4.301' ? '1.4.292' : '1.4.301';
        assert.throws(() => resolveRuntimeStatus(status, checkedVersion(version)), { code: 'unsupported_runtime_version' });
    }
    for (const output of ['1.4.302', '1.4.300', '1.5.0', '1.4.301\nother', null]) {
        assert.throws(() => checkedVersion(output), { code: 'unsupported_orca_version' });
    }
});

test('task click accepts a provider thread and optional activation source PID', () => {
    assert.deepEqual(parseArguments(base), { threadID: SID, activationSourcePID: undefined, authorized: true });
    assert.equal(parseArguments([...base, '--activation-source-pid', '456']).activationSourcePID, 456);
});

test('removed prototype commands and invalid requests fail before I/O', () => {
    const cases = [
        [base.slice(0, -1), 'navigation_authorization_required'],
        [[...base, '--thread', SID], 'duplicate_argument'],
        [[...base, '--session', SID], 'unknown_argument'],
        [[...base, '--window-id', '77'], 'unknown_argument'],
        [[...base, '--activation-source-pid', '0'], 'invalid_activation_source'],
        [['navigate-task', '--thread', 'orca_session_id:' + SID, base[3]], 'invalid_task_thread_id'],
        [['navigate-task', '--thread', SID.slice(0, 8), base[3]], 'invalid_session_id'],
        ...['inspect', 'reveal', 'activate', 'navigate'].map(command => [[command], 'expected_task_navigation']),
    ];
    for (const [args, code] of cases) assert.throws(() => parseArguments(args), { code });
});

test('transport error payloads cannot escape through the failure reporter', () => {
    const privateText = '/synthetic/private-path\nSYNTHETIC_CHAT_BODY';
    const report = failureReport({ code: privateText, message: privateText,
        navigationStage: privateText, workspaceKind: privateText, attemptedStages: [privateText], mutationMayHaveBeenSent: true });
    assert.deepEqual(report, { ok: false, code: 'probe_failed', mutationMayHaveBeenSent: true, foregroundVerified: false });
    assert.equal(failureReport({ code: 'runtime_changed', navigationStage: 'preflight' }).navigationStage, 'preflight');
});

test('only errors from the corresponding navigation phase identify a workspace or tab failure', () => {
    assert.deepEqual(failureReport({ code: 'selector_not_found', navigationStage: 'workspace_request', workspaceKind: 'folder' }), {
        ok: false, code: 'workspace_selector_not_found', mutationMayHaveBeenSent: false, foregroundVerified: false,
        navigationStage: 'workspace_request', workspaceKind: 'folder',
    });
    assert.equal(failureReport({ code: 'selector_not_found', navigationStage: 'preflight' }).code,
        'selector_not_found');
    assert.equal(failureReport({ code: 'tab_not_found', navigationStage: 'tab_activation' }).code,
        'chat_tab_not_found');
});
