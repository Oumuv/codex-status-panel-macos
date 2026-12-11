'use strict';

// Reviewed against the installed program and metadata-only runtime frames.
// Do not silently admit a patch range: these APIs are internal, not a stable SDK.
const REVIEWED_VERSIONS = Object.freeze(['1.4.292', '1.4.301']);
function checkedVersion(output) {
    const version = typeof output === 'string' ? output.trim() : '';
    if (!REVIEWED_VERSIONS.includes(version)) {
        throw Object.assign(new Error(), { code: 'unsupported_orca_version' });
    }
    return version;
}
module.exports = { checkedVersion };
