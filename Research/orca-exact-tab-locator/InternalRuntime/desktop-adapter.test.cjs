'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createDesktopAdapter } = require('../../../Resources/orca-exact-navigation/desktop-adapter.cjs');
const { readOrcaFrontmost } = require('../../../Resources/orca-exact-navigation/frontmost.cjs');
const window = { windowID: 7, pid: 123, runtimeID: 'runtime-1' };

function fixture(overrides = {}) {
    const calls = [], mutations = [];
    const state = { response: { ok: true, _meta: { runtimeId: 'runtime-1' }, result: {
        app: { bundleId: 'com.stablyai.orca', pid: 123, isRunning: true },
        windows: [{ id: 7, app: { bundleId: 'com.stablyai.orca', pid: 123 }, title: 'SYNTHETIC_PRIVATE_TITLE' }],
        snapshot: { treeText: 'SYNTHETIC_PRIVATE_BODY' },
    } } };
    const adapter = createDesktopAdapter({
        client: { call: async (...args) => { calls.push(args); return state.response; } },
        runtimeID: 'runtime-1', remaining: () => 9000, signal: 'synthetic-signal',
        onMutation: method => mutations.push(method),
        activateApp: async () => ({accepted:true}),
        ...overrides,
    });
    return { adapter, calls, mutations, state };
}

test('desktop enumeration discards titles, trees and unrelated metadata', async () => {
    const f = fixture(); const response = await f.adapter.listWindows('runtime-1');
    assert.equal(f.calls[0][0], 'computer.listWindows');
    assert.deepEqual(f.calls[0][1], { app: 'com.stablyai.orca' });
    assert(!JSON.stringify(response).includes('SYNTHETIC_PRIVATE'));
    assert.equal(f.mutations.length, 0);
});

test('native window roles are freshly queried using the pinned process on every inventory read', async () => {
    const pids = [];
    const f = fixture({ readWindowRoles: async pid => { pids.push(pid); return { pid, source: 'native_ax_surface_url' }; } });
    const r = await f.adapter.listWindows('runtime-1');
    await f.adapter.listWindows('runtime-1');
    assert.deepEqual(pids, [123, 123]); assert.equal(r.result.nativeWindowRoles.pid, 123);
    assert.equal(f.mutations.length, 0);
});

test('restored window also activates the same pinned native process exactly once',async()=>{
    const pids=[];
    const f=fixture({activateApp:async w=>{pids.push(w.pid);return{accepted:true};}});
    await f.adapter.restoreWindow(window);
    assert.deepEqual(pids,[123]);
    await assert.rejects(f.adapter.restoreWindow(window),{code:'mutation_already_attempted'});
    assert.deepEqual(pids,[123]);
});

test('activation refusal preserves the restore receipt for independent foreground checking',async()=>{
    for(const activateApp of [async()=>({accepted:false}),async()=>{throw Object.assign(new Error(),{code:'native_activation_unconfirmed'});}]){
        const f=fixture({activateApp});
        assert.deepEqual(await f.adapter.restoreWindow(window),{accepted:true,appActivationAccepted:false});
        assert.equal(f.calls.length,1);
    }
});

test('workspace and window mutations recheck the provider binding before touching UI',async()=>{
    for(const invoke of [a=>a.activateWorkspace({worktreeID:'synthetic::/workspace',runtimeID:'runtime-1'}),
        a=>a.restoreWindow(window)]){
        const f=fixture({beforeMutation:async()=>{throw Object.assign(new Error(),{code:'task_identity_changed'});}});
        await assert.rejects(invoke(f.adapter),{code:'task_identity_changed'});
        assert.equal(f.calls.length,0);assert.equal(f.mutations.length,0);
    }
});

test('workspace requests target only the host and use the pinned runtime', async () => {
    const f = fixture(); await f.adapter.activateWorkspace({ worktreeID: 'synthetic::/workspace', runtimeID: 'runtime-1' });
    assert.deepEqual(f.calls[0], ['worktree.activate', {
        worktree: 'id:synthetic::/workspace', navigation: 'host', notifyClients: false,
    }, { timeoutMs: 5000, signal: 'synthetic-signal', preflightRuntimeId: 'runtime-1' }]);
    await assert.rejects(async () => f.adapter.activateWorkspace({ worktreeID: 'synthetic::/workspace', runtimeID: 'runtime-1' }),
        { code: 'mutation_already_attempted' });
    assert.equal(f.calls.length, 1);
});

test('restore pins both process and window and returns no AX content', async () => {
    const f = fixture(); const response = await f.adapter.restoreWindow(window);
    const [method, params, options] = f.calls[0];
    assert.equal(method, 'computer.getAppState');
    assert.equal(params.app, 'pid:123'); assert.equal(params.windowId, 7);
    assert.equal(params.restoreWindow, true); assert.equal(params.noScreenshot, true);
    assert.match(params.session, /^exact-tab-/);
    assert.equal(options.preflightRuntimeId, 'runtime-1');
    assert.deepEqual(response, { accepted: true });
});

test('an uncertain restore is not sent a second time', async () => {
    const f = fixture(); f.state.response = { ok: false };
    await assert.rejects(f.adapter.restoreWindow(window), { code: 'desktop_request_failed' });
    await assert.rejects(f.adapter.restoreWindow(window), { code: 'mutation_already_attempted' });
    assert.equal(f.calls.length, 1);
});

test('replacement runtimes and malformed window identifiers are refused', async () => {
    const f = fixture();
    await assert.rejects(f.adapter.restoreWindow({ ...window, runtimeID: 'runtime-2' }), { code: 'runtime_changed' });
    await assert.rejects(f.adapter.restoreWindow({ ...window, windowID: 0 }), { code: 'window_identity_invalid' });
    assert.equal(f.calls.length, 0);
    f.state.response._meta.runtimeId = 'runtime-2';
    await assert.rejects(f.adapter.listWindows('runtime-1'), { code: 'runtime_changed' });
});

const ASN = 'ASN:0x0-0x111:';
function foregroundRunner({ info, fronts = [ASN, ASN] }) {
    const calls = []; let i = 0;
    const run = args => {
        calls.push(args);
        return args[0] === 'front' ? fronts[Math.min(i++, fronts.length - 1)] : info;
    };
    return { run, calls };
}

test('system foreground observations retain only Orca bundle ID and PID', () => {
    const f = foregroundRunner({ info: '    bundleID="com.stablyai.orca"\n    pid = 123 !synthetic other=ignored' });
    assert.deepEqual(readOrcaFrontmost(f.run), { bundleID: 'com.stablyai.orca', pid: 123 });
    assert.deepEqual(f.calls[1], ['info', '-only', 'bundleid,pid', ASN]);
    const other = foregroundRunner({ info: ' bundleID="synthetic.other"\n pid = 456' });
    assert.deepEqual(readOrcaFrontmost(other.run), { bundleID: null, pid: null });
});

test('a foreground app changing between observations is not accepted', () => {
    const f = foregroundRunner({ info: 'bundleID="com.stablyai.orca"\npid = 123', fronts: [ASN, 'ASN:0x0-0x222:'] });
    assert.throws(() => readOrcaFrontmost(f.run), { code: 'foreground_changed' });
});

test('unavailable system observations cannot fabricate foreground evidence', () => {
    const badASN = foregroundRunner({ info: '', fronts: [''] });
    assert.throws(() => readOrcaFrontmost(badASN.run), { code: 'foreground_observation_unavailable' });
    const badInfo = foregroundRunner({ info: 'bundleID="com.stablyai.orca"' });
    assert.throws(() => readOrcaFrontmost(badInfo.run), { code: 'foreground_observation_unavailable' });
});
