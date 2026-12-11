'use strict';

const { spawnSync } = require('node:child_process');
const { homedir } = require('node:os');
const { join, isAbsolute } = require('node:path');
const { lstatSync } = require('node:fs');
const { taskIdentityQuery, resolveTaskIdentity } = require('./task-identity.cjs');

// User authorized this one exception to DBX: local SQLite, read-only identity
// projection only. Never load Orca's writer/store, a profile or a transcript.
function createTaskIdentityReader({ remaining, databasePath = join(homedir(),
    'Library/Application Support/Orca/agent-session-domain.db'), run = spawnSync }) {
    return threadID => {
        const sql = taskIdentityQuery(threadID); // Validate before filesystem/I/O.
        const fail = code => { throw Object.assign(new Error(code), { code }); };
        if (!isAbsolute(databasePath) || !Number.isFinite(remaining()) || remaining() <= 0) fail('task_identity_unavailable');
        try { if (!lstatSync(databasePath).isFile()) fail('task_identity_unavailable'); }
        catch { fail('task_identity_unavailable'); }
        const result = run('/usr/bin/sqlite3', ['-batch', '-bail', '-readonly', '-json',
            '-init', '/dev/null', databasePath, 'PRAGMA query_only=ON;\n' + sql], {
            encoding: 'utf8', timeout: Math.min(1500, remaining()), maxBuffer: 16 * 1024,
            // Explicit init file prevents reading ~/.sqliterc. There is no shell.
            env: { PATH: '/usr/bin:/bin', LC_ALL: 'C' },
        });
        if (result.error || result.status !== 0) fail('task_identity_unavailable');
        let rows;
        try { rows = JSON.parse(result.stdout || '[]'); } catch { fail('task_identity_shape_invalid'); }
        return resolveTaskIdentity(rows, threadID);
    };
}

module.exports = { createTaskIdentityReader };
