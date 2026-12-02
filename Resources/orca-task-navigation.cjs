// Version-bound companion: use Orca's authenticated client, never write its stores.
const fs = require('node:fs');
const path = require('node:path');

const supportedCommit = '303cb6302da8b755878fea4fe6d9fadcad0e39d5';
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const sessionID = /^[A-Za-z0-9_-]{8,128}$/;

class NavigationError extends Error {
    constructor(outcome) { super(outcome); this.outcome = outcome; }
}
function requireCondition(condition, outcome) {
    if (!condition) throw new NavigationError(outcome);
}
function validateRequest(request) {
    requireCondition(request && ['resolve', 'focus'].includes(request.action), 'invalidRequest');
    requireCondition(typeof request.threadID === 'string' && uuid.test(request.threadID), 'invalidRequest');
    requireCondition(typeof request.workingDirectory === 'string'
        && path.isAbsolute(request.workingDirectory) && request.workingDirectory.length < 32768, 'invalidRequest');
    requireCondition(request.orcaSessionID == null || (typeof request.orcaSessionID === 'string'
        && sessionID.test(request.orcaSessionID)), 'invalidRequest');
    requireCondition(request.allowHistoryRead == null || typeof request.allowHistoryRead === 'boolean', 'invalidRequest');
    requireCondition(request.experimentalNavigation == null || typeof request.experimentalNavigation === 'boolean', 'invalidRequest');
    return { ...request, threadID: request.threadID.toLowerCase() };
}
function navigationState() {
    return { requestSent: false, mutationUncertain: false, activationStage: 'none' };
}
function failureResult(error, state = navigationState()) {
    const code = error.outcome ?? error.code;
    const cause = typeof code === 'string' && /^[a-zA-Z_]{1,80}$/.test(code) ? code : 'unavailable';
    const partial = ['worktreeActivated', 'tabRequested', 'tabActivated'].includes(state.activationStage);
    return { outcome: partial ? 'partialActivation' : cause, ...(partial ? { cause } : {}), ...state };
}
function validateRuntimeStatus(status, expectedAppPID, version) {
    requireCondition(Number.isInteger(expectedAppPID) && expectedAppPID > 1, 'invalidRequest');
    requireCondition(status.ok === true && status.result?.target?.kind === 'local'
        && status.result.app?.running === true && status.result.app.pid === expectedAppPID, 'instanceMismatch');
    requireCondition(status.result.runtime?.reachable === true
        && status.result.runtime.appVersion === version
        && typeof status.result.runtime.runtimeId === 'string' && status.result.runtime.runtimeId.length > 0, 'unavailable');
    return status.result.runtime.runtimeId;
}

async function navigate(rawRequest, call, {
    pause = ms => new Promise(resolve => setTimeout(resolve, ms)),
    state = navigationState(),
} = {}) {
    const request = validateRequest(rawRequest);
    requireCondition(request.experimentalNavigation === true, 'experimentDisabled');
    requireCondition(request.allowHistoryRead === true, 'privacyConsentRequired');
    const workspace = await call('worktree.show', { worktree: `path:${request.workingDirectory}`, matchFolderWorkspaces: true });
    const worktreeId = workspace.worktree?.id;
    requireCondition(typeof worktreeId === 'string' && worktreeId.length > 0, 'notFound');
    let rows;
    if (request.orcaSessionID) {
        const shown = await call('agent.show', { id: `orca_session_id:${request.orcaSessionID}` });
        requireCondition(shown.orcaSessionId === request.orcaSessionID, 'identityMismatch');
        rows = shown.places;
    } else {
        const listed = await call('agent.list', { worktreeId });
        requireCondition(listed.truncated === false, 'incompleteInventory');
        rows = listed.agents;
    }
    requireCondition(Array.isArray(rows), 'invalidResponse');
    const candidates = rows.filter(row => row.kind === 'chat' && row.agent === 'codex'
        && row.hostId === 'local' && row.worktreeId === worktreeId
        && typeof row.orcaSessionId === 'string' && sessionID.test(row.orcaSessionId));
    const ids = [...new Set(candidates.map(row => row.orcaSessionId))];
    // At most 8 tails; Swift narrows the focus recheck to the matched session (9 total), plus list/show lastAssistantMessage.
    requireCondition(ids.length <= 8, 'tooManyCandidates');
    const matches = [];
    for (const sessionId of ids) {
        const history = await call('agentSession.history', { sessionId, direction: 'tail', limit: 1 });
        // Discarding the item limits output, but does not mean its body was never read.
        requireCondition(history.ok === true && history.page?.sessionId === sessionId
            && history.providerSession?.key === 'session_id'
            && typeof history.providerSession.id === 'string' && uuid.test(history.providerSession.id), 'identityUnavailable');
        if (history.providerSession.id.toLowerCase() === request.threadID) matches.push(sessionId);
    }
    requireCondition(matches.length > 0, 'notFound');
    requireCondition(matches.length === 1, 'ambiguous');
    const sessionId = matches[0];
    // Even a supplied session hint must not select arbitrarily among multiple places.
    const shown = await call('agent.show', { id: `orca_session_id:${sessionId}` });
    requireCondition(shown.orcaSessionId === sessionId && shown.kind === 'chat'
        && Array.isArray(shown.places), 'identityMismatch');
    const places = shown.places.filter(row => row.kind === 'chat' && row.agent === 'codex'
        && row.hostId === 'local' && row.worktreeId === worktreeId && row.orcaSessionId === sessionId);
    requireCondition(places.length > 0, 'notFound');
    requireCondition(places.length === 1, 'ambiguous');
    const params = { worktree: `id:${worktreeId}` };
    const before = await call('session.tabs.list', params);
    requireCondition(before.worktree === worktreeId && Array.isArray(before.tabs), 'invalidResponse');
    const tabs = before.tabs.filter(tab => tab.type === 'agent-session' && tab.agent === 'codex' && tab.sessionId === sessionId);
    requireCondition(tabs.length > 0, 'notFound');
    requireCondition(tabs.length === 1 && typeof tabs[0].id === 'string', 'ambiguous');
    const tabId = tabs[0].id;
    const target = { threadID: request.threadID, orcaSessionID: sessionId, worktreeId, tabId,
        paneKey: places[0].paneKey, candidateCount: ids.length, mapping: 'provider-session-id' };
    if (request.action === 'resolve') return { outcome: 'resolved', target, ...state };
    requireCondition(request.expected && ['threadID', 'orcaSessionID', 'worktreeId', 'tabId', 'paneKey']
        .every(key => request.expected[key] === target[key]), 'targetChanged');
    async function mutate(method, params, requestedStage, appliedStage) {
        // A dropped socket cannot cancel a server-side mutation. Only requestSent:false proves no dispatch.
        const before = { ...state };
        Object.assign(state, { requestSent: true, mutationUncertain: true, activationStage: requestedStage });
        try {
            const result = await call(method, params);
            Object.assign(state, { mutationUncertain: false, activationStage: appliedStage });
            return result;
        } catch (error) {
            if (error.data?.requestSent === false) Object.assign(state, before);
            throw error;
        }
    }
    // Explicit experimental consent includes all runtime clients. Never reveal/reopen a closed chat.
    await mutate('worktree.activate', { ...params, navigation: 'all' }, 'worktreeRequested', 'worktreeActivated');
    await pause(200);
    await mutate('session.tabs.activate', { ...params, tabId, navigation: 'all', intent: 'user' }, 'tabRequested', 'tabActivated');
    for (let attempt = 0; attempt < 8; attempt++) {
        const after = await call('session.tabs.list', params);
        const current = after.tabs?.filter(tab => tab.type === 'agent-session' && tab.sessionId === sessionId && tab.id === tabId);
        requireCondition(after.worktree === worktreeId && current?.length === 1, 'targetClosed');
        if (current[0].isActive === true && after.activeTabId === tabId) {
            // Selection may be a headless projection, not a real-window acknowledgement.
            return { outcome: 'requested', target, verification: 'runtime-membership-only', ...state };
        }
        await pause(100);
    }
    return { outcome: 'unverified', target, ...state };
}

async function main(state) {
    requireCondition((process.env.CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT ?? '1') === '1', 'experimentDisabled');
    let input = '';
    for await (const chunk of process.stdin) {
        input += chunk;
        requireCondition(Buffer.byteLength(input) <= 8192, 'invalidRequest');
    }
    const request = validateRequest(JSON.parse(input));
    requireCondition(request.experimentalNavigation === true, 'experimentDisabled');
    requireCondition(request.allowHistoryRead === true, 'privacyConsentRequired');
    const appPath = process.argv[2];
    requireCondition(typeof appPath === 'string' && path.isAbsolute(appPath), 'invalidRequest');
    const resources = path.join(appPath, 'Contents/Resources');
    const build = JSON.parse(fs.readFileSync(path.join(resources, 'orca-local-build.json'), 'utf8'));
    // shortcut: private APIs are fenced to the inspected build; use a public reveal API when Orca exposes one.
    requireCondition(build.appId === 'com.stablyai.orca' && build.version === '1.4.284'
        && build.commit === supportedCommit && build.platform === 'darwin', 'unsupportedVersion');
    const { RuntimeClient } = require(path.join(resources, 'app.asar.unpacked/out/cli/runtime/client.js'));
    const client = new RuntimeClient(undefined, 1500, null, null);
    const runtimeId = validateRuntimeStatus(await client.getCliStatus(), request.expectedAppPID, build.version);
    if (request.expectedRuntimeID) requireCondition(runtimeId === request.expectedRuntimeID, 'runtimeChanged');
    const call = async (method, params) => {
        const response = await client.call(method, params, runtimeId ? { preflightRuntimeId: runtimeId } : undefined);
        requireCondition(response.ok === true && typeof response._meta?.runtimeId === 'string', 'invalidResponse');
        requireCondition(response._meta.runtimeId === runtimeId, 'runtimeChanged');
        return response.result;
    };
    const result = await navigate(request, call, { state });
    process.stdout.write(JSON.stringify({ ...result, runtimeID: runtimeId, appPID: request.expectedAppPID,
        version: build.version, versionEvidence: 'runtime-reported-version;disk-commit-only' }) + '\n');
}
if (require.main === module) {
    const state = navigationState();
    const timeout = setTimeout(() => {
        process.stdout.write(JSON.stringify(failureResult({ outcome: 'timedOut' }, state)) + '\n');
        process.exit(1);
    }, 10000);
    main(state).catch(error => {
        process.stdout.write(JSON.stringify(failureResult(error, state)) + '\n');
        process.exitCode = 1;
    }).finally(() => clearTimeout(timeout));
}
module.exports = { navigate, validateRequest, validateRuntimeStatus, navigationState, failureResult, NavigationError };
