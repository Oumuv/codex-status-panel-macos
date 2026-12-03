// Capability-checked companion: use Orca's authenticated client, never write its stores.
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { performance } = require('node:perf_hooks');

const requiredCapabilities = [
    'runtime-source-fence.v1',
    'session-tabs.authoritative-inventory.v1',
];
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
    return { requestSent: false, mutationUncertain: false, activationStage: 'none', events: [] };
}
function failureResult(error, state = navigationState()) {
    // Never echo error messages or arbitrary server error codes (including identifier-shaped secrets).
    const code = error?.outcome ?? error?.code;
    const outcome = safeOutcomes.has(code) ? code : 'unavailable';
    return { outcome, ...state };
}
const safeOutcomes = new Set(['invalidRequest', 'experimentDisabled', 'privacyConsentRequired',
    'instanceMismatch', 'unavailable', 'unsupportedCapabilities', 'notFound', 'identityMismatch',
    'incompleteInventory', 'invalidResponse', 'tooManyCandidates', 'identityUnavailable', 'ambiguous',
    'targetChanged', 'runtimeChanged', 'incompatibleClient', 'timedOut', 'windowUnavailable',
    'windowChanged', 'cancelled', 'mutationPending', 'stateUnavailable', 'runtime_timeout', 'runtime_access_denied']);
function isRecord(value) {
    return value !== null && typeof value === 'object' && !Array.isArray(value);
}
function validateRuntimeStatus(status, expectedAppPID) {
    requireCondition(Number.isInteger(expectedAppPID) && expectedAppPID > 1, 'invalidRequest');
    requireCondition(status?.ok === true && status.result?.target?.kind === 'local'
        && status.result.app?.running === true && status.result.app.pid === expectedAppPID, 'instanceMismatch');
    requireCondition(status.result.runtime?.reachable === true
        && typeof status.result.runtime.runtimeId === 'string' && status.result.runtime.runtimeId.length > 0, 'unavailable');
    const capabilities = status.result.runtime.capabilities;
    requireCondition(Array.isArray(capabilities) && capabilities.every(value => typeof value === 'string')
        && requiredCapabilities.every(value => capabilities.includes(value)), 'unsupportedCapabilities');
    return status.result.runtime.runtimeId;
}

// Exact installed implementations were reviewed together. A version or a callback name alone is no ABI proof.
const verifiedClientFiles = {
    'client.js': 'a37a5b3b77c5008e684d2824bbbb7d1d7efa8c523fbfc26a19ffdacb072beab2',
    'connection/local-runtime-send.js': '53884d1ba5b0cdfae4c0d114439645c7a1b7841cb0078389250df1f3b43472ed',
    'connection/transport.js': 'ae221d14b3756e1a930ddebf57a041646a0d928e5f8ef2ae2ce681f161509608',
};
function supportsSelectionABI(directory) {
    try {
        return Object.entries(verifiedClientFiles).every(([file, hash]) =>
            crypto.createHash('sha256').update(fs.readFileSync(path.join(directory, file))).digest('hex') === hash);
    } catch { return false; }
}
function windowFence(status, runtimeId) {
    requireCondition(status?.runtimeId === runtimeId, 'runtimeChanged');
    requireCondition(status.graphStatus === 'ready' && status.desktopWindowStatus === 'available'
        && Number.isInteger(status.authoritativeWindowId) && status.authoritativeWindowId > 0
        && Number.isInteger(status.rendererGraphEpoch) && status.rendererGraphEpoch >= 0, 'windowUnavailable');
    return { window: status.authoritativeWindowId, epoch: status.rendererGraphEpoch };
}

class Budget {
    constructor(totalMs = 20000, readMs = 12000, now = () => performance.now()) {
        requireCondition(Number.isFinite(totalMs) && totalMs > 0 && totalMs <= 20000
            && Number.isFinite(readMs) && readMs > 0 && readMs <= 12000, 'timedOut');
        this.now = now;
        this.start = now();
        this.deadline = this.start + totalMs;
        this.readDeadline = this.start + Math.min(readMs, totalMs - 2000);
    }
    tighten(reply) {
        if (!reply) return;
        const read = BigInt(reply.readDeadlineNanos), total = BigInt(reply.deadlineNanos);
        this.absoluteRead = this.absoluteRead == null || read < this.absoluteRead ? read : this.absoluteRead;
        this.absoluteTotal = this.absoluteTotal == null || total < this.absoluteTotal ? total : this.absoluteTotal;
    }
    remaining(mutation = false) {
        const now = this.now();
        let remaining = Math.min(mutation ? this.deadline - 2000 : this.readDeadline, this.deadline - 2000) - now;
        if (this.absoluteRead != null) {
            const clock = process.hrtime.bigint();
            remaining = Math.min(remaining, Number((mutation ? this.absoluteTotal - 2000000000n : this.absoluteRead) - clock) / 1e6,
                Number(this.absoluteTotal - 2000000000n - clock) / 1e6);
        }
        remaining = Math.floor(remaining);
        requireCondition(remaining > 0, 'timedOut');
        return Math.min(mutation ? 6000 : 3000, remaining);
    }
    async run(task, mutation = false) {
        const timeoutMs = this.remaining(mutation);
        let timer;
        try {
            return await Promise.race([Promise.resolve().then(() => task(timeoutMs)), new Promise((_, reject) => {
                timer = setTimeout(() => reject(new NavigationError('timedOut')), timeoutMs);
            })]);
        } finally { clearTimeout(timer); }
    }
}

// The parent is the only durable-state writer. A dead owner closes stdin, so a read-stage
// orphan cannot obtain its first permit. Replies are private to this child and operation.
function readLineSync(maximum = 8192) {
    const bytes = [], byte = Buffer.alloc(1);
    while (true) {
        const count = fs.readSync(0, byte, 0, 1, null);
        if (!count) { requireCondition(bytes.length > 0, 'cancelled'); return Buffer.from(bytes).toString(); }
        if (byte[0] === 10) return Buffer.from(bytes).toString();
        bytes.push(byte[0]); requireCondition(bytes.length <= maximum, 'invalidRequest');
    }
}
class OwnerChannel {
    constructor(request) {
        requireCondition(request.ownerProtocol === 2 && uuid.test(request.operation ?? ''), 'stateUnavailable');
        this.operation = request.operation;
    }
    request(action) {
        try {
            const atNanoseconds = process.hrtime.bigint().toString();
            fs.writeSync(1, JSON.stringify({ _panelControl: 2, operation: this.operation, action, atNanoseconds }) + '\n');
            const reply = JSON.parse(readLineSync(512));
            requireCondition(reply.operation === this.operation, 'stateUnavailable');
            requireCondition(reply.allow === true, safeOutcomes.has(reply.code) ? reply.code : 'stateUnavailable');
            return reply;
        } catch (error) {
            if (error instanceof NavigationError) throw error;
            throw new NavigationError('cancelled');
        }
    }
    authorizeDispatch() { return this.request('dispatch'); }
    notSent() { this.request('notSent'); }
    responded() { this.request('responded'); }
}

async function navigate(rawRequest, call, {
    state = navigationState(),
    selectionABI = false,
    owner,
    budget = new Budget(),
} = {}) {
    const request = validateRequest(rawRequest);
    requireCondition(request.experimentalNavigation === true, 'experimentDisabled');
    requireCondition(request.allowHistoryRead === true, 'privacyConsentRequired');
    if (request.action === 'focus') {
        requireCondition(selectionABI, 'incompatibleClient');
        requireCondition(owner && typeof owner.authorizeDispatch === 'function', 'stateUnavailable');
    }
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
    requireCondition(rows.every(isRecord), 'invalidResponse');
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
    requireCondition(shown.places.every(isRecord), 'invalidResponse');
    const places = shown.places.filter(row => row.kind === 'chat' && row.agent === 'codex'
        && row.hostId === 'local' && row.worktreeId === worktreeId && row.orcaSessionId === sessionId);
    requireCondition(places.length > 0, 'notFound');
    requireCondition(places.length === 1, 'ambiguous');
    requireCondition(typeof places[0].paneKey === 'string' && places[0].paneKey.length > 0, 'invalidResponse');
    const params = { worktree: `id:${worktreeId}` };
    const before = await call('session.tabs.list', params);
    requireCondition(before.worktree === worktreeId && Array.isArray(before.tabs), 'invalidResponse');
    requireCondition(before.tabs.every(isRecord), 'invalidResponse');
    const tabs = before.tabs.filter(tab => tab.type === 'agent-session' && tab.agent === 'codex' && tab.sessionId === sessionId);
    requireCondition(tabs.length > 0, 'notFound');
    requireCondition(tabs.length === 1, 'ambiguous');
    requireCondition(typeof tabs[0].id === 'string' && tabs[0].id.length > 0
        && typeof tabs[0].isActive === 'boolean'
        && (before.activeTabId === null || typeof before.activeTabId === 'string'), 'invalidResponse');
    const tabId = tabs[0].id;
    const target = { threadID: request.threadID, orcaSessionID: sessionId, worktreeId, tabId,
        paneKey: places[0].paneKey, candidateCount: ids.length, mapping: 'provider-session-id' };
    if (request.action === 'resolve') return { outcome: 'resolved', target, ...state };
    requireCondition(request.expected && ['threadID', 'orcaSessionID', 'worktreeId', 'tabId', 'paneKey']
        .every(key => request.expected[key] === target[key]), 'targetChanged');
    const runtimeId = request.expectedRuntimeID;
    const initial = windowFence(await call("status.get", {}), runtimeId);
    let selected = false;
    let dispatched = false;
    const dispatchDeadline = budget.now() + budget.remaining(true);
    function requireDispatchTime() {
        budget.remaining(true);
        requireCondition(budget.now() < dispatchDeadline, 'timedOut');
    }
    state.activationStage = "preDispatch";
    const selection = {
        paramsForStatus(status) {
            budget.remaining();
            requireDispatchTime();
            const current = windowFence(status, runtimeId);
            requireCondition(current.window === initial.window && current.epoch === initial.epoch, "windowChanged");
            selected = true;
            return { ...params, tabId, navigation: "host", intent: "user" };
        },
        onDispatch() {
            requireCondition(selected && !dispatched, "incompatibleClient");
            budget.remaining();
            requireDispatchTime();
            // Must complete synchronously before the verified transport writes the target frame.
            let granted = false;
            try {
                const reply = owner.authorizeDispatch();
                granted = true;
                budget.tighten(reply);
                budget.remaining(); // The click READ deadline still applies after durable fsync / IPC.
                requireDispatchTime();
                dispatched = true;
                Object.assign(state, { requestSent: true, mutationUncertain: true, activationStage: "dispatchUnknown" });
            } catch (error) {
                // This callback has not returned: the pinned transport cannot have called socket.write.
                // If acknowledgement fails, parent journal remains unknown; reconciliation is conservative.
                if (granted) { try { owner.notSent(); } catch {} }
                Object.assign(state, { requestSent: false, mutationUncertain: false, activationStage: "notSent" });
                throw error;
            }
        },
    };
    // Invalid placeholder: an old/ignoring client cannot receive a valid navigation target.
    await call("session.tabs.activate", {}, { requestSelection: selection });
    requireCondition(selected && dispatched, "incompatibleClient");
    // A matching successful response proves RPC completion only. Inventory is never a window ACK.
    owner.responded();
    Object.assign(state, { mutationUncertain: false, activationStage: "responded" });
    return { outcome: "responded", verification: "host-rpc-response;ui-unconfirmed", ...state };
}

async function main(state) {
    requireCondition((process.env.CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT ?? '1') === '1', 'experimentDisabled');
    const request = validateRequest(JSON.parse(readLineSync()));
    requireCondition(request.experimentalNavigation === true, 'experimentDisabled');
    requireCondition(request.allowHistoryRead === true, 'privacyConsentRequired');
    const appPath = process.argv[2];
    requireCondition(typeof appPath === 'string' && path.isAbsolute(appPath), 'invalidRequest');
    const resources = path.join(appPath, 'Contents/Resources');
    const build = JSON.parse(fs.readFileSync(path.join(resources, 'orca-local-build.json'), 'utf8'));
    requireCondition(build && build.appId === 'com.stablyai.orca' && build.platform === 'darwin', 'instanceMismatch');
    const clientDirectory = path.join(resources, "app.asar.unpacked/out/cli/runtime");
    const selectionABI = supportsSelectionABI(clientDirectory);
    if (request.action === "focus") requireCondition(selectionABI, "incompatibleClient");
    const owner = new OwnerChannel(request);
    const budget = new Budget();
    budget.tighten(owner.request('clock')); // includes cold startup, ABI reads and parent pauses
    budget.remaining();
    let RuntimeClient;
    try {
        ({ RuntimeClient } = require(path.join(resources, 'app.asar.unpacked/out/cli/runtime/client.js')));
    } catch {
        throw new NavigationError('incompatibleClient');
    }
    requireCondition(typeof RuntimeClient === 'function'
        && typeof RuntimeClient.prototype?.getCliStatus === 'function'
        && typeof RuntimeClient.prototype?.call === 'function', 'incompatibleClient');
    const client = new RuntimeClient(undefined, 3000, null, null);
    state.activationStage = "reading";
    const started = performance.now();
    let status;
    try {
        status = await budget.run(() => client.getCliStatus());
        state.events.push({ method: 'status.get', stage: 'readCompleted',
            elapsedMs: Math.round(performance.now() - started), code: 'none' });
    } catch (error) {
        state.events.push({ method: 'status.get', stage: 'readFailed',
            elapsedMs: Math.round(performance.now() - started), code: failureResult(error).outcome });
        throw error;
    }
    const runtimeId = validateRuntimeStatus(status, request.expectedAppPID);
    if (request.expectedRuntimeID) requireCondition(runtimeId === request.expectedRuntimeID, 'runtimeChanged');
    const call = async (method, params, options = {}) => {
        const mutation = method === "session.tabs.activate";
        const started = performance.now();
        try {
            const response = await budget.run(timeoutMs => client.call(method, params, {
                ...options, preflightRuntimeId: runtimeId, timeoutMs,
            }), mutation);
            requireCondition(response?.ok === true && typeof response._meta?.runtimeId === "string"
                && isRecord(response.result), "invalidResponse");
            requireCondition(response._meta.runtimeId === runtimeId, "runtimeChanged");
            state.events.push({ method, stage: mutation ? 'rpcResponded' : 'readCompleted',
                elapsedMs: Math.round(performance.now() - started), code: 'none' });
            return response.result;
        } catch (error) {
            state.events.push({ method, stage: mutation ? state.activationStage : 'readFailed',
                elapsedMs: Math.round(performance.now() - started), code: failureResult(error).outcome });
            throw error;
        }
    };
    const result = await navigate(request, call, { state, budget, owner, selectionABI });
    process.stdout.write(JSON.stringify({ ...result, runtimeID: runtimeId, appPID: request.expectedAppPID,
        version: typeof status.result.runtime.appVersion === 'string' ? status.result.runtime.appVersion : undefined,
        compatibilityEvidence: selectionABI ? 'verified-selection-abi;pinned-runtime;same-socket-window-check' : 'read-only' }) + '\n');
}
if (require.main === module) {
    const state = navigationState();
    // Parent shares its click deadline with both invocations; this last-resort bound includes stdin/startup.
    const timeout = setTimeout(() => {
        process.stdout.write(JSON.stringify(failureResult({ outcome: "timedOut" }, state)) + "\n", () => process.exit(1));
    }, 20000);
    main(state).then(() => {
        clearTimeout(timeout);
        // Do not leave a timed-out underlying read, source-fence, or reconnect loop alive.
        process.stdout.write("", () => process.exit(0));
    }).catch(error => {
        clearTimeout(timeout);
        process.stdout.write(JSON.stringify(failureResult(error, state)) + "\n", () => process.exit(1));
    });
}
module.exports = { navigate, validateRequest, validateRuntimeStatus, navigationState, failureResult,
    NavigationError, OwnerChannel, readLineSync, main, Budget, supportsSelectionABI, windowFence };
