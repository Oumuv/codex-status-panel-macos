const assert = require('node:assert/strict');
const { test } = require('node:test');
const { loadTitles } = require('../Resources/orca-task-titles.cjs');
const threadID = '11111111-1234-4abc-8def-1234567890ab';
const sessionID = 'codex_70c5bb37_07ae_49d5_912a_43619c3067cc';
const agent = (id = sessionID) => ({ orcaSessionId: id, kind: 'chat', agent: 'codex', hostId: 'local',
    title: 'Renamed task', lastAssistantMessage: 'PRIVATE_BODY' });
const envelope = result => ({ ok: true, result, _meta: { runtimeId: 'fixture-runtime' } });
const history = id => envelope({ ok: true, page: { sessionId: id },
    providerSession: { key: 'session_id', id: threadID }, items: [{ text: 'PRIVATE_BODY' }] });

test('read-only projection, exact identity, runtime fence, no bodies', async () => {
    const calls = [];
    const result = await loadTitles(async (method, params, options) => {
        calls.push(method);
        if (method === 'agent.list') return envelope({ agents: [agent()], truncated: false });
        assert.equal(method, 'agentSession.history');
        assert.deepEqual(params, { sessionId: sessionID, direction: 'tail', limit: 1 });
        assert.deepEqual(options, { preflightRuntimeId: 'fixture-runtime' });
        return history(sessionID);
    });
    assert.equal(result.result.agents[0].threadId, threadID);
    assert.equal(result.result.agents[0].threadLookupFailed, false);
    assert.equal(result.result.runtimeID, 'fixture-runtime');
    assert(!JSON.stringify(result).includes('PRIVATE_BODY'));
    assert.deepEqual(calls, ['agent.list', 'agentSession.history']);
});

test('remote, terminal and unrelated providers never read history; deduplicate sessions', async () => {
    let histories = 0;
    const rows = [agent(), agent(), { ...agent(), hostId: 'remote' }, { ...agent(), kind: 'terminal' },
        { ...agent(), agent: 'pi' }, { ...agent(), orcaSessionId: 'bad id' }];
    const result = await loadTitles(async (method, params) => {
        if (method === 'agent.list') return envelope({ agents: rows, truncated: false });
        histories++;
        return history(params.sessionId);
    });
    assert.equal(histories, 1);
    assert.equal(result.result.agents.length, 2);
});

test('incomplete or changed inventory is not published as an empty successful snapshot', async () => {
    for (const inventory of [null, {}, envelope({ agents: [], truncated: true }),
        envelope({ agents: [null], truncated: false }),
        envelope({ agents: [] }), { ok: true, result: { agents: [], truncated: false } }]) {
        let calls = 0;
        await assert.rejects(loadTitles(async () => { calls++; return inventory; }));
        assert.equal(calls, 1);
    }
});

test('failed lookup retains session title and explicit failure state without exposing error text', async () => {
    const result = await loadTitles(async method => {
        if (method === 'agent.list') return envelope({ agents: [agent()], truncated: false });
        throw Object.assign(Error('PRIVATE_BODY'), { code: 'runtime_timeout' });
    });
    assert.equal(result.result.agents[0].title, 'Renamed task');
    assert.equal(result.result.agents[0].threadLookupFailed, true);
    assert.equal(result.result.agents[0].threadId, undefined);
    assert.equal(result.result.unavailableCount, 1);
    assert.deepEqual(result.result.failureCodes, { runtime_timeout: 1 });
    assert(!JSON.stringify(result).includes('PRIVATE_BODY'));
});

test('wrong runtime, wrong session and malformed provider identity never produce a binding', async () => {
    for (const invalid of [null, { ...history(sessionID), _meta: { runtimeId: 'replacement' } },
        history('another_session'), envelope({ ok: true, page: { sessionId: sessionID } }),
        envelope({ ok: true, page: { sessionId: sessionID }, providerSession: { key: 'session_id', id: 'not-a-uuid' } })]) {
        const result = await loadTitles(async method => method === 'agent.list'
            ? envelope({ agents: [agent()], truncated: false }) : invalid);
        assert.equal(result.result.agents[0].threadLookupFailed, false);
        assert.equal(result.result.agents[0].threadId, undefined);
    }
});

test('concurrency is bounded and one failing session does not hide successful mappings', async () => {
    let pending = 0, peak = 0;
    const result = await loadTitles(async (method, params) => {
        if (method === 'agent.list') return envelope({ agents: Array.from({ length: 12 }, (_, i) => agent(`session_${i}`)), truncated: false });
        peak = Math.max(peak, ++pending);
        await new Promise(resolve => setTimeout(resolve, 5));
        pending--;
        if (params.sessionId === 'session_3') throw Error('unavailable');
        return history(params.sessionId);
    }, { concurrency: 3 });
    assert.equal(peak, 3);
    assert.equal(result.result.agents.filter(a => a.threadId).length, 11);
});

test('a stalled reply cannot consume the whole refresh or mutate a returned snapshot', async () => {
    let release;
    let calls = 0;
    const result = await loadTitles(async (method, params) => {
        if (method === 'agent.list') return envelope({ agents: [agent(), agent('other_session')], truncated: false });
        calls++;
        await new Promise(resolve => { release = resolve; });
        return history(params.sessionId);
    }, { budgetMs: 20, concurrency: 1 });
    assert.equal(calls, 1);
    const before = JSON.stringify(result);
    release();
    await new Promise(resolve => setTimeout(resolve, 5));
    assert.equal(JSON.stringify(result), before);
    assert.equal(result.result.unavailableCount, 2);
});

test('recent active conversations are resolved before older unavailable sessions exhaust the budget', async () => {
    const calls = [];
    const result = await loadTitles(async (method, params) => {
        if (method === 'agent.list') return envelope({ truncated: false, agents: [
            { ...agent('stale_session'), updatedAt: 1 }, { ...agent(), updatedAt: 10 },
        ] });
        calls.push(params.sessionId);
        if (params.sessionId === 'stale_session') return new Promise(() => {});
        return history(params.sessionId);
    }, { budgetMs: 20, concurrency: 1 });
    assert.equal(calls[0], sessionID);
    assert.equal(result.result.agents.find(a => a.orcaSessionId === sessionID).threadId, threadID);
});

if (process.argv.includes('--swift-offline')) {
    test('Swift cache: transient failures, rename, TTL, removal, ambiguity, changed runtime', () => {
        const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
        const { spawnSync } = require('node:child_process');
        const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'orca-task-titles-'));
        try {
            const nav = fs.readFileSync(require.resolve('../Sources/CodexStatusPanel/OrcaTaskNavigation.swift'), 'utf8');
            const command = nav.slice(0, nav.indexOf('struct OrcaNavigationResult:'));
            fs.writeFileSync(path.join(dir, 'Command.swift'), command);
            fs.writeFileSync(path.join(dir, 'main.swift'), `
import Foundation
let id = "${sessionID}", thread = "${threadID}"
func response(_ agents: [[String: Any]], runtime: String = "A", truncated: Bool = false) -> Data {
    try! JSONSerialization.data(withJSONObject: ["ok": true, "result": ["agents": agents, "runtimeID": runtime, "truncated": truncated]])
}
func agent(_ title: String, mapped: Bool = true) -> [String: Any] {
    var row: [String: Any] = ["orcaSessionId": id, "kind": "chat", "agent": "codex", "hostId": "local", "title": title]
    if mapped { row["threadId"] = thread } else { row["threadLookupFailed"] = true }
    return row
}
var data: Data? = response([agent("original")])
let reader = OrcaTaskTitleReader { data }
let now = Date(timeIntervalSince1970: 1000)
precondition(reader.read(at: now).byThreadID[thread] == "original")
data = response([agent("renamed", mapped: false)])
precondition(reader.read(at: now.addingTimeInterval(16)).byThreadID[thread] == "renamed", "transient failure lost the verified mapping")
precondition(reader.read(at: now.addingTimeInterval(61)).byThreadID[thread] == nil, "expired binding was reused")
data = response([agent("restored")])
precondition(reader.read(at: now.addingTimeInterval(80)).byThreadID[thread] == "restored")
data = response([agent("new-runtime", mapped: false)], runtime: "B")
precondition(reader.read(at: now.addingTimeInterval(96)).byThreadID[thread] == nil)
data = response([agent("recovered")], runtime: "B")
precondition(reader.read(at: now.addingTimeInterval(112)).byThreadID[thread] == "recovered")
data = response([], runtime: "B", truncated: true)
precondition(reader.read(at: now.addingTimeInterval(128)).byThreadID[thread] == "recovered")
data = response([], runtime: "B")
precondition(reader.read(at: now.addingTimeInterval(144)).byThreadID.isEmpty)
data = response([agent("reopened", mapped: false)], runtime: "B")
precondition(reader.read(at: now.addingTimeInterval(160)).byThreadID.isEmpty)
let conflicting = OrcaTaskTitleReader.titles(from: response([agent("one"), agent("two")]))!
precondition(conflicting.bySessionID.isEmpty && conflicting.byThreadID.isEmpty)
precondition(OrcaTaskTitleReader.normalizedSessionID(id) == id)
precondition(OrcaTaskTitleReader.normalizedSessionID("bad id") == nil)
print("orca-task-title-cache: 12/12 passed; synthetic responses only")
`);
            const output = path.join(dir, 'test');
            const build = spawnSync('xcrun', ['swiftc', '-swift-version', '5', '-module-cache-path', path.join(dir, 'cache'),
                path.join(dir, 'Command.swift'), require.resolve('../Sources/CodexStatusPanel/OrcaTaskTitles.swift'),
                path.join(dir, 'main.swift'), '-o', output], { encoding: 'utf8', timeout: 60000 });
            assert.equal(build.status, 0, build.stderr);
            const result = spawnSync(output, [], { encoding: 'utf8', timeout: 10000 });
            assert.equal(result.status, 0, result.stderr);
            process.stdout.write(result.stdout);
        } finally { fs.rmSync(dir, { recursive: true, force: true }); }
    });
}
