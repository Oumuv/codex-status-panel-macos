'use strict';

const { join } = require('node:path');
const { spawnSync } = require('node:child_process');

// The same packaged panel executable performs one PID-bound AppKit activation.
// It never launches an application by name, invokes AppleScript or starts a session.
function activateOrcaProcess(window, remaining, run = spawnSync,
    executable = join(__dirname, '../../MacOS/CodexStatusPanel'), sourcePID) {
    const fail = () => { throw Object.assign(new Error(), { code: 'native_activation_unconfirmed' }); };
    if (!Number.isSafeInteger(window?.pid) || window.pid <= 0 || window.pid > 2147483647) fail();
    const budget = remaining();
    if (!Number.isFinite(budget) || budget <= 0) fail();
    const args = ['--activate-orca-process', '--pid', String(window.pid), '--authorize-exact-navigation'];
    if (sourcePID !== undefined) {
        if (!Number.isSafeInteger(sourcePID) || sourcePID <= 0 || sourcePID > 2147483647) fail();
        args.push('--from-pid', String(sourcePID));
    }
    const result = run(executable, args, {
        encoding: 'utf8', timeout: Math.min(2000, budget), maxBuffer: 4096,
        env: { PATH: '/usr/bin:/bin', LC_ALL: 'C' },
    });
    if (result.error || result.status !== 0) fail();
    let report;
    try { report = JSON.parse(result.stdout); } catch { fail(); }
    if (report?.activationAccepted !== true || report.pid !== window.pid) fail();
    return { accepted: true };
}

module.exports = { activateOrcaProcess };
