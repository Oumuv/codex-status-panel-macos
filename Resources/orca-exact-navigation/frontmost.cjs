'use strict';

// The injected runner receives argv directly, never a shell command.
function readOrcaFrontmost(run) {
    const before = run(['front']).trim();
    if (!/^ASN:0x[0-9a-f]+-0x[0-9a-f]+:$/i.test(before)) {
        throw Object.assign(new Error(), { code: 'foreground_observation_unavailable' });
    }
    const info = run(['info', '-only', 'bundleid,pid', before]);
    const after = run(['front']).trim();
    if (before !== after) throw Object.assign(new Error(), { code: 'foreground_changed' });
    const bundle = info.match(/^\s*bundleID="([^"]+)"/m)?.[1];
    const pid = Number(info.match(/^\s*pid\s*=\s*(\d+)\b/m)?.[1]);
    if (!bundle || !Number.isSafeInteger(pid) || pid <= 0) {
        throw Object.assign(new Error(), { code: 'foreground_observation_unavailable' });
    }
    // Do not return metadata for another application.
    return bundle === 'com.stablyai.orca' ? { bundleID: bundle, pid } : { bundleID: null, pid: null };
}

module.exports = { readOrcaFrontmost };
