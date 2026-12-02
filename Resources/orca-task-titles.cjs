// Read-only title projection. Never emit conversation bodies or select a session.
const path = require('node:path');
const { performance } = require('node:perf_hooks');
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const sessionID = /^[A-Za-z0-9_-]{8,128}$/;
const record = value => value !== null && typeof value === 'object' && !Array.isArray(value);

async function loadTitles(call, { budgetMs = 1100, concurrency = 4 } = {}) {
    const deadline = performance.now() + budgetMs;
    const response = await call('agent.list', {});
    const runtimeID = response?._meta?.runtimeId;
    if (response?.ok !== true || !Array.isArray(response.result?.agents)
        || !response.result.agents.every(record)
        || response.result.truncated !== false || typeof runtimeID !== 'string' || !runtimeID) {
        throw Error('invalidInventory');
    }
    const agents = response.result.agents.filter(a => record(a) && a.agent === 'codex'
        && a.kind === 'chat' && a.hostId === 'local' && typeof a.orcaSessionId === 'string'
        && sessionID.test(a.orcaSessionId) && typeof a.title === 'string' && a.title.trim())
        .sort((a, b) => (Number.isFinite(b.updatedAt) ? b.updatedAt : 0) - (Number.isFinite(a.updatedAt) ? a.updatedAt : 0))
        .map(a => ({ orcaSessionId: a.orcaSessionId, kind: a.kind, agent: a.agent,
            hostId: a.hostId, title: Array.from(a.title.trim()).slice(0, 80).join(''), threadLookupFailed: true }));
    const groups = new Map();
    for (const agent of agents) {
        const group = groups.get(agent.orcaSessionId) ?? [];
        group.push(agent);
        groups.set(agent.orcaSessionId, group);
    }
    const queue = [...groups.values()];
    const failures = Object.create(null);
    let next = 0;
    let expired = false;
    const work = async () => {
        while (!expired && next < queue.length && performance.now() < deadline) {
            const group = queue[next++];
            const sessionId = group[0].orcaSessionId;
            try {
                const history = await call('agentSession.history', { sessionId, direction: 'tail', limit: 1 },
                    { preflightRuntimeId: runtimeID });
                if (expired) return;
                if (history?.ok !== true || history._meta?.runtimeId !== runtimeID
                    || history.result?.ok !== true || history.result.page?.sessionId !== sessionId
                    || history.result.providerSession?.key !== 'session_id'
                    || typeof history.result.providerSession.id !== 'string'
                    || !uuid.test(history.result.providerSession.id)) {
                    throw Object.assign(Error('invalidIdentity'), { code: 'identityMismatch' });
                }
                for (const agent of group) {
                    agent.threadId = history.result.providerSession.id.toLowerCase();
                    agent.threadLookupFailed = false;
                }
            } catch (error) {
                if (expired) return;
                const code = typeof error.code === 'string' && /^[a-zA-Z_]{1,80}$/.test(error.code)
                    ? error.code : 'identityUnavailable';
                failures[code] = (failures[code] ?? 0) + 1;
                const transient = ['runtime_timeout', 'runtime_unavailable', 'ECONNRESET', 'EPIPE', 'ETIMEDOUT'].includes(code);
                for (const agent of group) agent.threadLookupFailed = transient;
            }
        }
    };
    let timeout;
    try {
        await Promise.race([
            Promise.all(Array.from({ length: Math.min(concurrency, queue.length) }, work)),
            new Promise(resolve => { timeout = setTimeout(resolve, Math.max(0, deadline - performance.now())); }),
        ]);
    } finally {
        expired = true;
        clearTimeout(timeout);
    }
    // Copy before returning: late read replies must not change a published snapshot.
    return { ok: true, result: { runtimeID, truncated: false, agents: agents.map(a => ({ ...a })),
        unavailableCount: agents.filter(a => !a.threadId).length, failureCodes: { ...failures } } };
}

if (require.main === module) {
    (async () => {
        const { RuntimeClient } = require(path.join(process.argv[2], 'app.asar.unpacked/out/cli/runtime/client.js'));
        const client = new RuntimeClient(undefined, 650, null, null);
        return loadTitles((...args) => client.call(...args));
    })().then(result => {
        process.stdout.write(JSON.stringify(result) + '\n', () => process.exit(0));
    }, () => {
        process.stdout.write(JSON.stringify({ ok: false }) + '\n', () => process.exit(1));
    });
}

module.exports = { loadTitles };
