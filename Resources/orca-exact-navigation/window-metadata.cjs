'use strict';

const { join } = require('node:path');
const { spawnSync } = require('node:child_process');

// Fresh per-request native IDs and renderer roles. No title, user preference,
// saved PID, screenshots or chat content is accepted as window identity.
async function readWindowRoles(pid, remaining, run = spawnSync,
    executable = join(__dirname, '../../MacOS/CodexStatusPanel'),
    wait = ms => new Promise(resolve => setTimeout(resolve, ms)), now = () => performance.now()) {
    const fail = (code = 'native_window_metadata_unavailable') => { throw Object.assign(new Error(), { code }); };
    if (!Number.isSafeInteger(pid) || pid <= 0 || pid > 2147483647) fail();
    const budget = remaining();
    if (!Number.isFinite(budget) || budget <= 0) fail();
    const deadline = now() + Math.min(2500, budget);
    let report;
    for (let attempt = 0; attempt < 2; attempt++) {
        const available = Math.floor(Math.min(remaining(), deadline - now()));
        if (available <= 0) fail('native_window_metadata_timeout');
        const response = run(executable, ['--inspect-orca-windows', '--pid', String(pid)], {
            encoding: 'utf8', timeout: Math.min(1200, available), maxBuffer: 8192,
            env: { PATH: '/usr/bin:/bin', LC_ALL: 'C' },
        });
        const timedOut = response.error?.code === 'ETIMEDOUT';
        if (response.error && !timedOut) fail();
        if (!timedOut) {
            try { report = JSON.parse(response.stdout); } catch { fail(); }
            if (response.status === 0) break;
            if (report?.ok === false && report.code === 'native_window_permission_required') fail(report.code);
            if (report?.ok !== false || report.code !== 'native_window_metadata_pending') fail();
        }
        // Retry only an explicitly transient read. No UI request, permission
        // prompt or previously cached window proof is replayed here.
        const code = timedOut ? 'native_window_metadata_timeout' : 'native_window_metadata_pending';
        if (attempt === 1 || Math.min(remaining(), deadline - now()) <= 60) fail(code);
        await wait(60);
    }
    if (report?.ok !== true || report.source !== 'native_ax_surface_url'
        || report.pid !== pid || report.bundleID !== 'com.stablyai.orca'
        || !Array.isArray(report.windows) || report.windows.length === 0 || report.windows.length > 16) fail();
    const seen = new Set();
    for (const row of report.windows) {
        if (!Number.isSafeInteger(row.windowID) || row.windowID <= 0 || seen.has(row.windowID)
            || !['workspace', 'dashboard', 'unknown'].includes(row.kind)) fail();
        seen.add(row.windowID);
    }
    return { source: report.source, pid, bundleID: report.bundleID,
        windows: report.windows.map(({ windowID, kind }) => ({ windowID, kind })) };
}

module.exports = { readWindowRoles };
