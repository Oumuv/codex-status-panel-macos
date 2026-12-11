'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readWindowRoles } = require('../../../Resources/orca-exact-navigation/window-metadata.cjs');
const { resolveWindow } = require('../../../Resources/orca-exact-navigation/navigation.cjs');
const BUNDLE = 'com.stablyai.orca';
function fixture() {
    const app = { pid: 123, bundleId: BUNDLE, isRunning: true };
    return { ok: true, _meta: { runtimeId: 'runtime-1' }, result: { app,
        windows: [{ id: 7, app, title: 'same' }, { id: 8, app, title: 'same' }],
        nativeWindowRoles: { source: 'native_ax_surface_url', pid: 123, bundleID: BUNDLE,
            windows: [{ windowID: 7, kind: 'workspace' }, { windowID: 8, kind: 'dashboard' }] } } };
}
test('fresh native surface IDs distinguish workspace and dashboard without any title assumption', () => {
    const r = fixture();
    r.result.windows.reverse(); r.result.nativeWindowRoles.windows.reverse();
    assert.deepEqual(resolveWindow(r, undefined, 'runtime-1'), { windowID: 7, pid: 123, runtimeID: 'runtime-1' });
    assert.throws(() => resolveWindow(r, 8, 'runtime-1'), { code: 'requested_window_unavailable' });
});
test('unknown, multiple workspace, or dashboard-only windows cannot become a navigation target', () => {
    for (const kinds of [['workspace', 'unknown'], ['workspace', 'workspace'], ['dashboard', 'dashboard']]) {
        const r = fixture(); r.result.nativeWindowRoles.windows.forEach((w, i) => { w.kind = kinds[i]; });
        assert.throws(() => resolveWindow(r, undefined, 'runtime-1'), { code: 'window_ownership_unproven' });
    }
});
test('inventory races, stale PIDs and duplicated or replaced native IDs are refused', () => {
    const cases = [
        r => { r.result.nativeWindowRoles.pid = 456; },
        r => { r.result.nativeWindowRoles.windows.pop(); },
        r => { r.result.nativeWindowRoles.windows[1].windowID = 9; },
        r => { r.result.nativeWindowRoles.windows[1].windowID = 7; },
        r => { r.result.nativeWindowRoles.source = 'window-title'; },
        r => { r.result.windows[0].app = { pid: 456, bundleId: BUNDLE }; },
    ];
    for (const change of cases) { const r = fixture(); change(r); assert.throws(() => resolveWindow(r, undefined, 'runtime-1')); }
});
test('restart obtains new native IDs and never reuses a previous process/window proof', () => {
    const r = fixture(), previous = resolveWindow(r, undefined, 'runtime-1');
    r.result.app.pid = 456; r.result.nativeWindowRoles.pid = 456;
    r.result.windows.forEach(w => { w.id += 100; });
    r.result.nativeWindowRoles.windows.forEach(w => { w.windowID += 100; });
    assert.equal(resolveWindow(r, undefined, 'runtime-1').windowID, 107);
    assert.throws(() => resolveWindow(r, undefined, 'runtime-1', previous), { code: 'window_process_changed' });
});
test('native metadata reader invokes only a bounded read-only fixed argv and strips other fields', async () => {
    let calls = 0;
    const value = await readWindowRoles(123, () => 6000, (exe, args, options) => {
        calls++; assert.equal(exe, '/synthetic/panel');
        assert.deepEqual(args, ['--inspect-orca-windows', '--pid', '123']);
        assert.equal(options.timeout, 1200); assert.equal(options.maxBuffer, 8192);
        assert.equal(options.shell, undefined);
        return { status: 0, stdout: JSON.stringify({ ok: true, ...fixture().result.nativeWindowRoles,
            private: 'SYNTHETIC_PRIVATE_BODY' }) };
    }, '/synthetic/panel');
    assert.equal(calls, 1); assert(!JSON.stringify(value).includes('PRIVATE'));
});
test('native metadata reader refuses malformed evidence and invalid PIDs without retry or mutation', async () => {
    for (const report of [{}, { error: new Error() }, { status: 1 }, { status: 0, stdout: 'invalid' },
        { status: 0, stdout: JSON.stringify({ ok: true, ...fixture().result.nativeWindowRoles, pid: 456 }) }]) {
        let calls = 0;
        await assert.rejects(readWindowRoles(123, () => 5000, () => { calls++; return report; }),
            { code: 'native_window_metadata_unavailable' });
        assert.equal(calls, 1);
    }
    for (const pid of [0, -1, 2147483648, '123']) {
        await assert.rejects(readWindowRoles(pid, () => 5000, () => assert.fail('must not run')));
    }
});
test('missing accessibility trust is reported without requesting or changing any permission', async () => {
    await assert.rejects(readWindowRoles(123, () => 5000, () => ({ status: 1,
        stdout: JSON.stringify({ ok: false, code: 'native_window_permission_required' }) })),
        { code: 'native_window_permission_required' });
});
test('a transient native read is observed once more using the same PID and fixed argv', async () => {
    for (const first of [
        { error: { code: 'ETIMEDOUT' } },
        { status: 1, stdout: JSON.stringify({ ok: false, code: 'native_window_metadata_pending' }) },
    ]) {
        let calls = 0, waits = 0;
        const value = await readWindowRoles(123, () => 5000, (exe, args) => {
            assert.deepEqual(args, ['--inspect-orca-windows', '--pid', '123']);
            return ++calls === 1 ? first : { status: 0, stdout: JSON.stringify({ ok: true, ...fixture().result.nativeWindowRoles }) };
        }, '/synthetic/panel', async ms => { assert.equal(ms, 60); waits++; });
        assert.equal(calls, 2); assert.equal(waits, 1); assert.equal(value.pid, 123);
    }
});
test('transient reads cannot extend the total budget, spin, or accept changed PID evidence', async () => {
    let clock = 0, calls = 0;
    await assert.rejects(readWindowRoles(123, () => 5000, (exe, args, options) => {
        calls++; clock += options.timeout; return { error: { code: 'ETIMEDOUT' } };
    }, '/synthetic/panel', async ms => { clock += ms; }, () => clock), { code: 'native_window_metadata_timeout' });
    assert.equal(calls, 2); assert(clock <= 2500);
    calls = 0;
    await assert.rejects(readWindowRoles(123, () => 50, () => { calls++; return { error: { code: 'ETIMEDOUT' } }; },
        '/synthetic/panel', async () => assert.fail('budget too small to wait')), { code: 'native_window_metadata_timeout' });
    assert.equal(calls, 1);
    calls = 0;
    await assert.rejects(readWindowRoles(123, () => 5000, () => ++calls === 1
        ? { error: { code: 'ETIMEDOUT' } }
        : { status: 0, stdout: JSON.stringify({ ok: true, ...fixture().result.nativeWindowRoles, pid: 456 }) },
        '/synthetic/panel', async () => {}), { code: 'native_window_metadata_unavailable' });
    assert.equal(calls, 2);
});
