const assert = require('node:assert/strict');
const { navigate: navigateBridge, validateRequest, validateRuntimeStatus, navigationState,
    failureResult } = require('../Resources/orca-task-navigation.cjs');
const navigate = (input, call, pause) => navigateBridge(input, call, { pause });

const threadID = '00000000-0000-4000-8000-000000000001';
const sessionID = '00000000-0000-4000-8000-000000000002';
const secondSessionID = '00000000-0000-4000-8000-000000000003';
const worktreeId = 'repo::/fixture';
const request = { action: 'resolve', threadID, workingDirectory: '/fixture', allowHistoryRead: true, experimentalNavigation: true };
const capabilities = ['runtime-source-fence.v1', 'session-tabs.authoritative-inventory.v1'];
function fixture(options = {}) {
    const fixtureSessionID = options.sessionID ?? sessionID;
    const place = { kind: 'chat', agent: 'codex', hostId: 'local', worktreeId, orcaSessionId: fixtureSessionID, paneKey: 'precise-pane' };
    const tab = { type: 'agent-session', id: 'actual-tab-id', sessionId: fixtureSessionID, agent: 'codex', isActive: true };
    const calls = [];
    let activated = false;
    return { calls, call: async (method, params) => {
        calls.push([method, params]);
        if (method === 'worktree.show') return { worktree: { id: worktreeId } };
        if (method === 'agent.list') return { truncated: options.truncated ?? false,
            agents: options.rows ?? [place] };
        if (method === 'agent.show') return { orcaSessionId: fixtureSessionID, kind: 'chat', places: options.places ?? [place] };
        if (method === 'agentSession.history') return { ok: true, page: { sessionId: params.sessionId },
            providerSession: { key: 'session_id', id: options.wrongThread ? secondSessionID : threadID } };
        if (method === 'session.tabs.list') return { worktree: worktreeId, activeTabId: options.noAck && activated ? 'other' : tab.id,
            tabs: options.closed || (options.closeAfter && activated) ? [] : options.tabs ?? [tab] };
        if (method === 'session.tabs.activate') { activated = true; return {}; }
        if (method === 'worktree.activate') return { activated: true };
        throw new Error(`unexpected method ${method}`);
    }, place, tab };
}
async function rejectsWithoutFocus(options, outcome, input = request) {
    for (const action of input.action === 'resolve' ? ['resolve', 'focus'] : [input.action]) {
        const f = fixture(options);
        await assert.rejects(navigate({ ...input, action }, f.call, async () => {}), error => error.outcome === outcome);
        assert(!f.calls.some(([method]) => method.endsWith('.activate') || /create|reveal|restore/.test(method)));
        if (outcome === 'tooManyCandidates') assert(!f.calls.some(([method]) => method === 'agentSession.history'));
    }
}
function runSwiftOfflineChecks() {
    const fs = require('node:fs');
    const os = require('node:os');
    const path = require('node:path');
    const { spawnSync } = require('node:child_process');
    assert.equal(process.env.DEVELOPER_DIR, '/Applications/Xcode.app/Contents/Developer');
    const source = name => fs.readFileSync(require.resolve(`../Sources/CodexStatusPanel/${name}.swift`), 'utf8');
    const main = source('main');
    const navigation = source('OrcaTaskNavigation');
    const task = source('TaskProgress');
    const routing = source('TaskWindowNavigator');
    const marker = '// Integration: keep release\'s configurePanelFixtures here';
    const admission = main.indexOf('if let rejection = PanelCommandLine.rejection');
    assert(admission > 0 && main.indexOf(marker) > admission);
    for (const dispatch of ['runOrcaNavigationDiagnostic(', 'runOrcaNavigationSelfTest()', 'reportPanelConfigWarnings()']) {
        assert(main.indexOf(dispatch) > main.indexOf(marker), `${dispatch} must follow admission and release fixture initialization`);
    }
    const integrated = main.replace(marker, 'configurePanelFixtures(arguments: CommandLine.arguments, cliFlags: cliFlags)\n' + marker);
    assert(integrated.indexOf('configurePanelFixtures(arguments:') > admission);
    assert(integrated.indexOf('configurePanelFixtures(arguments:') < integrated.indexOf('reportPanelConfigWarnings()'));
    assert(!routing.slice(routing.indexOf('private func openCodexTask'), routing.indexOf('private func focusProcess')).includes('openOrca('));
    const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'orca-navigation-offline-'));
    const run = (command, args, environment = {}) => {
        const env = { ...process.env, CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '0', ...environment };
        for (const [key, value] of Object.entries(environment)) {
            if (value === undefined) delete env[key];
        }
        const result = spawnSync(command, args, { encoding: 'utf8', timeout: 60000, env });
        assert.equal(result.status, 0, `${command}: ${result.stderr || result.error || result.stdout}`);
        return result.stdout;
    };
    const compile = (name, text) => {
        const input = path.join(temp, `${name}.swift`);
        const output = path.join(temp, name);
        fs.writeFileSync(input, text);
        run('/usr/bin/swiftc', ['-swift-version', '5', '-module-cache-path', path.join(temp, 'cache'), input, '-o', output]);
        return output;
    };
    try {
        // No AppDelegate, configuration globals, readers, or real app entry is linked; only pure/early-refusal paths execute.
        const entry = compile('entry', main.slice(0, main.indexOf(marker)) + '\nprint("entry-only-admitted")\n');
        const online = ['--navigate-orca-task', threadID, '/fixture'];
        const rejected = [
            ['--self-test-task-progress', ...online], [...online, '--self-test-task-progress'],
            ['--self-test-orca-navigation', ...online], [...online, '--render-preview', '/tmp/no-output.png'],
            ['--self-test-orca-task-titles', ...online],
            [...online, '--fixture-panel-config', '/tmp/no-config.json'], [...online, '--fixture-preferences', '{}'],
            [...online, '--preview-task', 'running'], [...online, '--collapsed'],
            [...online, '--resolve-orca-task', threadID, '/fixture'], [...online, ...online],
            ['--print-btc', '--print-eth'], ['--self-test-task-scroll', '--self-test-task-progress'],
            ['--allow-orca-history-read', '--self-test-orca-navigation'], ['--fixture-panel-config', '/tmp/no-config.json'],
            [...online, '--allow-orca-history-read', '--allow-orca-history-read'],
            ['--self-test-not-registered'], ['--print-not-registered'],
        ];
        for (const args of rejected) {
            const result = spawnSync(entry, args, { encoding: 'utf8', timeout: 3000 });
            assert.equal(result.status, 1, args.join(' '));
            assert.equal(result.stdout, '');
            assert(result.stderr.startsWith(args.some(arg => arg.startsWith('--fixture-')) ? 'panel-config-fixture: ' : 'command-line: '));
        }
        for (const args of [online, [...online, 'codex_70c5bb37_07ae_49d5_912a_43619c3067cc', '--allow-orca-history-read'],
            ['--self-test-task-progress'], ['--self-test-task-progress', '--fixture-panel-config', '/tmp/no-config.json']]) {
            assert.equal(run(entry, args), 'entry-only-admitted\n');
        }
        const dispatchEnd = main.indexOf('if CommandLine.arguments.contains("--print-quota")');
        assert(dispatchEnd > main.indexOf('runOrcaNavigationDiagnostic('));
        // Execute the actual admission and navigation dispatch; /fixture is only a recorded string.
        const dispatch = compile('dispatch', main.slice(0, dispatchEnd)
            + task.slice(task.indexOf('enum CodexTaskClient'), task.indexOf('struct TaskProgressItem')) + `
func reportPanelConfigWarnings() { print("unexpected-config-call") }
func configurePanelFixtures(arguments: [String], cliFlags: Set<String>) {}
func runOrcaNavigationSelfTest() -> Never { print("unexpected-self-test-call"); exit(0) }
func runOrcaTaskTitleSelfTest() -> Never { print("unexpected-self-test-call"); exit(0) }
func runOrcaNavigationDiagnostic(target: TaskProgressTarget, mode: String, allowHistoryRead: Bool) -> Never {
    let record: [String: Any] = ["mode": mode, "threadID": target.threadID as Any? ?? NSNull(),
        "workingDirectory": target.workingDirectory as Any? ?? NSNull(),
        "orcaSessionID": target.orcaSessionID as Any? ?? NSNull(), "allowHistoryRead": allowHistoryRead]
    print(String(data: try! JSONSerialization.data(withJSONObject: record), encoding: .utf8)!)
    exit(0)
}
`);
        const consent = '--allow-orca-history-read';
        const dispatchCases = [];
        for (const mode of ['--resolve-orca-task', '--navigate-orca-task', '--verify-orca-task-click']) {
            for (const hint of [null, 'codex_70c5bb37_07ae_49d5_912a_43619c3067cc']) {
                const base = [mode, threadID, '/fixture', ...(hint ? [hint] : [])];
                const variants = [base, ...base.map((_, index) => [...base.slice(0, index), consent, ...base.slice(index)]), [...base, consent]];
                for (const args of variants) dispatchCases.push({ args, expected: {
                    mode, threadID, workingDirectory: '/fixture', orcaSessionID: hint, allowHistoryRead: args.includes(consent),
                } });
            }
        }
        for (const args of [...rejected, [consent], [consent, '--resolve-orca-task', 'not-a-uuid', '/fixture'],
            ['--resolve-orca-task', threadID, 'relative', consent], ['--resolve-orca-task', threadID, '/fixture', 'bad/id', consent],
            ['--allow-orca-history-read=1', ...online], [...online, '--allow-orca-history-reads'],
            [consent, ...online, consent], [consent, ...online, '--print-panel-config']]) {
            dispatchCases.push({ args, expected: null });
        }
        const dispatchFailures = [];
        for (const { args, expected } of dispatchCases) {
            const result = spawnSync(dispatch, args, { encoding: 'utf8', timeout: 3000,
                env: { ...process.env, SWIFT_BACKTRACE: 'enable=no' } });
            try {
                assert.equal(result.status, expected ? 0 : 1, `exit ${result.status}, signal ${result.signal}`);
                if (expected) {
                    const calls = result.stdout.trim().split('\n').map(line => JSON.parse(line));
                    assert.equal(calls.length, 1);
                    assert.deepEqual(calls[0], expected);
                    assert.equal(result.stderr, '');
                } else {
                    assert.equal(result.stdout, '', 'rejected input must call no stub');
                    assert(result.stderr.startsWith(args.some(arg => arg.startsWith('--fixture-')) ? 'panel-config-fixture: ' : 'command-line: '));
                }
            } catch (error) { dispatchFailures.push(`${args.join(' ')}: ${error.message}`); }
        }
        console.log(`orca-navigation-dispatch-stubs: ${dispatchCases.length - dispatchFailures.length}/${dispatchCases.length} passed; no fixture reads or Orca calls`);
        assert.equal(dispatchFailures.length, 0, dispatchFailures.join('\n'));
        const mockApp = path.join(temp, 'Mock.app');
        const resources = path.join(mockApp, 'Contents/Resources');
        const clientFile = path.join(resources, 'app.asar.unpacked/out/cli/runtime/client.js');
        const callsFile = path.join(temp, 'mock-calls.jsonl');
        const clientEventsFile = path.join(temp, 'mock-client-events.txt');
        const manifestFile = path.join(resources, 'orca-local-build.json');
        const mockConfigFile = path.join(temp, 'mock-config.json');
        const manifest = { appId: 'com.stablyai.orca', version: '1.4.284', platform: 'darwin',
            commit: '303cb6302da8b755878fea4fe6d9fadcad0e39d5' };
        fs.mkdirSync(path.dirname(clientFile), { recursive: true });
        fs.writeFileSync(manifestFile, JSON.stringify(manifest));
        fs.writeFileSync(mockConfigFile, '{}');
        // Only this temporary module is loaded by the real bridge entry; every response is synthetic.
        fs.writeFileSync(clientFile, `
const fs = require('node:fs');
fs.appendFileSync(${JSON.stringify(clientEventsFile)}, 'load\\n');
const threadID = ${JSON.stringify(threadID)}, sessionID = ${JSON.stringify(sessionID)}, worktreeId = ${JSON.stringify(worktreeId)};
${fixture.toString()}
const config = () => JSON.parse(fs.readFileSync(${JSON.stringify(mockConfigFile)}, 'utf8'));
module.exports.RuntimeClient = class {
    constructor() {
        fs.appendFileSync(${JSON.stringify(clientEventsFile)}, 'construct\\n');
        if (Object.keys(process.env).some(key => key.startsWith('ORCA_') || key.startsWith('NODE_')))
            throw Error('injected environment');
    }
    getCliStatus() { return { ok: true, result: { target: { kind: 'local' }, app: { running: true, pid: 42 },
        runtime: { reachable: true, appVersion: JSON.parse(fs.readFileSync(${JSON.stringify(manifestFile)}, 'utf8')).version,
            runtimeId: 'fixture-runtime', capabilities: ${JSON.stringify(capabilities)}, ...config().runtime } } }; }
    async call(method, params, options) {
        if (options.preflightRuntimeId !== 'fixture-runtime') throw Error('missing runtime fence');
        fs.appendFileSync(${JSON.stringify(callsFile)}, JSON.stringify({ method, params }) + '\\n');
        this.f ??= fixture();
        let result = await this.f.call(method, params);
        if (method === 'agent.list') result.agents = [this.f.place, ...Array.from({ length: 7 }, (_, i) =>
            ({ ...this.f.place, orcaSessionId: 'candidate_' + i })), this.f.place];
        if (method === 'agentSession.history' && params.sessionId !== sessionID)
            result.providerSession.id = '00000000-0000-4000-8000-000000000099';
        result.lastAssistantMessage = 'SYNTHETIC_PRIVATE_BODY';
        if (method === 'agentSession.history') result.items = [{ text: 'SYNTHETIC_PRIVATE_BODY' }];
        if (config().malformedMethod === method) result = null;
        return { ok: true, result, _meta: { runtimeId: config().responseRuntimeID ?? 'fixture-runtime' } };
    }
};
`);
        const helper = path.join(mockApp, 'Contents/Helpers/Orca Agents.app/Contents/MacOS/Orca Agents');
        fs.mkdirSync(path.dirname(helper), { recursive: true });
        fs.symlinkSync(process.execPath, helper);
        const diagnostic = source('CommandLineTools');
        const diagnosticStart = diagnostic.indexOf('func runOrcaNavigationDiagnostic(');
        const diagnosticBoundary = diagnostic.indexOf('    let application = NSApplication.shared', diagnosticStart);
        assert(diagnosticStart >= 0 && diagnosticBoundary > diagnosticStart);
        // Keep the real diagnostic guards; replace GUI/discovery/RPC at their first boundary with one record.
        const authorization = compile('authorization', navigation.slice(0, navigation.indexOf('final class OrcaTaskNavigator'))
            + task.slice(task.indexOf('enum CodexTaskClient'), task.indexOf('struct TaskProgressItem'))
            + diagnostic.slice(diagnosticStart, diagnosticBoundary) + `
    print("diagnostic-side-effects:\\(mode)")
    exit(0)
}
if CommandLine.arguments[1] == "--bridge-entry" {
    let command = NavigationCommand.run(executable: URL(fileURLWithPath: ${JSON.stringify(process.execPath)}),
        arguments: [${JSON.stringify(require.resolve('../Resources/orca-task-navigation.cjs'))}, CommandLine.arguments[2]],
        input: Data(CommandLine.arguments[3].utf8))
    precondition(command.started && command.failure == nil)
    print(String(data: command.output, encoding: .utf8)!, terminator: "")
    exit(command.status)
}
let target = TaskProgressTarget(threadID: "${threadID}", client: .orca, workingDirectory: "/fixture", rolloutPath: "")
runOrcaNavigationDiagnostic(target: target, mode: CommandLine.arguments[1],
    allowHistoryRead: CommandLine.arguments.contains("--allow-orca-history-read"))
`);
        const authorizationFailures = [];
        const experimentValues = [undefined, '', '0', 'true', 'yes', ' 1', '1'];
        let bridgeChecks = 0, diagnosticChecks = 0;
        const bridgeInput = { ...request, expectedAppPID: 42, expected: { threadID, orcaSessionID: sessionID,
            worktreeId, tabId: 'actual-tab-id', paneKey: 'precise-pane' } };
        for (const value of experimentValues) {
            const enabled = value === undefined || value === '1';
            const environment = { ...process.env };
            delete environment.CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT;
            if (value !== undefined) environment.CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT = value;
            for (const action of ['resolve', 'focus']) {
                for (const app of enabled ? [mockApp] : [mockApp, path.join(temp, 'Missing.app')]) {
                    bridgeChecks++;
                    const trace = () => [callsFile, clientEventsFile].map(file => fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '');
                    const before = trace();
                    const result = spawnSync(authorization, ['--bridge-entry', app, JSON.stringify({ ...bridgeInput, action })],
                        { encoding: 'utf8', timeout: 3000, env: { ...environment,
                            ORCA_PANEL_TEST: 'not-a-host', NODE_OPTIONS: '--require /no-injected-module', NODE_PATH: '/no-injected-module' } });
                    try {
                        assert.equal(result.status, enabled ? 0 : 1);
                        assert.equal(result.stderr, '');
                        const output = JSON.parse(result.stdout);
                        assert.equal(output.outcome, enabled ? (action === 'focus' ? 'requested' : 'resolved') : 'experimentDisabled');
                        if (!enabled) {
                            assert.equal(output.requestSent, false);
                            assert.equal(output.mutationUncertain, false);
                            assert.deepEqual(trace(), before, 'disabled entry loaded RuntimeClient or sent RPC');
                        } else {
                            assert.notDeepEqual(trace(), before);
                            assert(!result.stdout.includes('SYNTHETIC_PRIVATE_BODY'));
                        }
                    } catch (error) { authorizationFailures.push(`bridge env=${String(value)} ${action} ${path.basename(app)}: ${error.message}`); }
                }
            }
            for (const mode of ['--resolve-orca-task', '--navigate-orca-task', '--verify-orca-task-click']) {
                for (const consent of [false, true]) {
                    diagnosticChecks++;
                    const result = spawnSync(authorization, [mode, ...(consent ? ['--allow-orca-history-read'] : [])],
                        { encoding: 'utf8', timeout: 3000, env: environment });
                    try {
                        const admitted = enabled && consent;
                        assert.equal(result.status, admitted ? 0 : 1);
                        if (admitted) {
                            assert.equal(result.stdout, `diagnostic-side-effects:${mode}\n`);
                            assert.equal(result.stderr, '');
                        } else {
                            assert(!result.stdout.includes('diagnostic-side-effects:'), 'diagnostic reached GUI/discovery/RPC boundary');
                            const output = JSON.parse(result.stdout);
                            assert.equal(output.outcome, enabled ? 'privacyConsentRequired' : 'experimentDisabled');
                            assert.equal(output.requestSent, false);
                            assert.equal(output.mutationUncertain, false);
                        }
                    } catch (error) { authorizationFailures.push(`diagnostic env=${String(value)} ${mode} consent=${consent}: ${error.message}`); }
                }
            }
        }
        console.log(`orca-navigation-authorization: ${bridgeChecks} real-runner/CJS + ${diagnosticChecks} actual-diagnostic-prefix cases; failures ${authorizationFailures.length}`);
        assert.equal(authorizationFailures.length, 0, authorizationFailures.join('\n'));
        fs.rmSync(callsFile, { force: true });
        fs.rmSync(clientEventsFile, { force: true });
        const offlineNavigation = navigation.replace(
            'let applications = NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca")',
            'let applications = [MockNavigationApplication()]').replace(
            'Bundle.main.url(forResource: "orca-task-navigation", withExtension: "cjs")',
            `Optional(URL(fileURLWithPath: ${JSON.stringify(require.resolve('../Resources/orca-task-navigation.cjs'))}))`);
        assert(offlineNavigation.includes('let applications = [MockNavigationApplication()]'));
        assert(!offlineNavigation.includes('Bundle.main.url(forResource: "orca-task-navigation"'));
        const harness = compile('logic', offlineNavigation
            + task.slice(task.indexOf('enum CodexTaskClient'), task.indexOf('struct TaskProgressItem'))
            + routing + `
struct MockNavigationApplication {
    let bundleURL: URL? = URL(fileURLWithPath: ${JSON.stringify(mockApp)})
    let processIdentifier: pid_t = 42
}
if CommandLine.arguments.contains("--mock-click") {
    let target = TaskProgressTarget(threadID: "${threadID}", client: .orca, workingDirectory: "/fixture", rolloutPath: "")
    let result = OrcaTaskNavigator.perform(target, focus: true)
    precondition(result.outcome == "requested" && result.requestSent == true && result.mutationUncertain == false)
    print(String(data: try! JSONEncoder().encode(result), encoding: .utf8)!)
    exit(0)
}
var checks = 0
func check(_ name: String, _ condition: Bool) {
    precondition(condition, name)
    checks += 1
}
for client: CodexTaskClient in [.cli, .unknown, .app, .pi, .t3, .orca] {
    let target = TaskProgressTarget(threadID: "${threadID}", client: client, workingDirectory: "/fixture",
        rolloutPath: "", processID: 42, orcaSessionID: "codex_terminal_hint")
    check("native-chat-only", TaskWindowNavigator.usesOrcaChatNavigation(for: target) == (client == .orca))
    if client == .orca {
        check("disabled-App-navigation-refused-before-runtime", OrcaTaskNavigator.perform(target, focus: true).outcome == "experimentDisabled")
        check("history-flag-alone-cannot-enable-experiment", OrcaTaskNavigator.perform(target, focus: false, allowHistoryRead: true).outcome == "experimentDisabled")
    }
}
let gate = OrcaNavigationGate()
check("A-admitted", gate.begin())
check("B-rejected-while-A-in-flight", !gate.begin())
gate.finish(OrcaNavigationResult(outcome: "timedOut", runtimeID: "old", appPID: 42,
    requestSent: true, mutationUncertain: true))
check("B-rejected-after-A-timeout", !gate.begin())
// A late reply and a different runtime/PID must not release the latched uncertainty.
gate.finish(OrcaNavigationResult(outcome: "requested", runtimeID: "replacement", appPID: 43,
    requestSent: true, mutationUncertain: false))
check("late-A-cannot-unblock-B", !gate.begin())
let unsent = OrcaNavigationGate()
check("unsent-A-admitted", unsent.begin())
unsent.finish(OrcaNavigationResult(outcome: "timedOut", requestSent: false, mutationUncertain: false))
check("definitely-unsent-can-retry", unsent.begin())
unsent.finish(OrcaNavigationResult(outcome: "requested", requestSent: true, mutationUncertain: false))
let echo = NavigationCommand.run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["offline"])
check("runner-stdout", echo.started && echo.status == 0 && String(data: echo.output, encoding: .utf8) == "offline\\n")
let timeout = NavigationCommand.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.05)
check("runner-timeout-started", timeout.started && timeout.failure == "timedOut")
let submittedTimeout = OrcaNavigationResult.fromCommand(timeout, mayMutate: true)
check("runner-timeout-keeps-mutation-uncertainty", submittedTimeout.requestSent == true && submittedTimeout.mutationUncertain == true)
let timeoutGate = OrcaNavigationGate()
check("runner-A-admitted", timeoutGate.begin())
timeoutGate.finish(submittedTimeout)
check("runner-A-timeout-blocks-B", !timeoutGate.begin())
check("read-timeout-does-not-latch-mutation", OrcaNavigationResult.fromCommand(timeout, mayMutate: false).mutationUncertain == false)
let cancelled = NavigationCommand.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], isCancelled: { true })
check("runner-cancelled", cancelled.started && cancelled.failure == "cancelled")
let unavailable = NavigationCommand.run(executable: URL(fileURLWithPath: "/no-offline-executable"), arguments: [])
check("runner-definitely-unstarted", !unavailable.started)
check("unstarted-focus-can-retry", OrcaNavigationResult.fromCommand(unavailable, mayMutate: true).requestSent == false)
let invalid = NavigationCommandResult(status: 1, output: Data("invalid".utf8), failure: nil, started: true)
check("lost-response-fail-closed", OrcaNavigationResult.fromCommand(invalid, mayMutate: true).mutationUncertain == true)
let missingState = NavigationCommandResult(status: 1, output: Data(#"{"outcome":"runtime_timeout"}"#.utf8), failure: nil, started: true)
check("missing-send-state-fail-closed", OrcaNavigationResult.fromCommand(missingState, mayMutate: true).mutationUncertain == true)
let overflow = NavigationCommand.run(executable: URL(fileURLWithPath: "/usr/bin/yes"), arguments: [], maximumOutputBytes: 1024)
check("runner-size-bound", overflow.failure == "outputTooLarge")
let unknown = OrcaNavigationResult(outcome: "runtime_timeout", requestSent: true, mutationUncertain: true)
let encoded = try JSONEncoder().encode(unknown)
let decoded = try JSONDecoder().decode(OrcaNavigationResult.self, from: encoded)
check("uncertainty-survives-JSON", decoded.requestSent == true && decoded.mutationUncertain == true)
check("experiment-default-on", OrcaNavigationExperiment.isEnabled(environment: [:]))
for value in ["0", "", "true", "yes", " 1"] {
    check("experiment-not-truthy", !OrcaNavigationExperiment.isEnabled(environment: [OrcaNavigationExperiment.environmentKey: value]))
}
check("experiment-explicit-one", OrcaNavigationExperiment.isEnabled(environment: [OrcaNavigationExperiment.environmentKey: "1"]))
var request: [String: Any] = ["action": "resolve", "threadID": "${threadID}", "workingDirectory": "/fixture",
    "expectedAppPID": 42, "experimentalNavigation": true, "allowHistoryRead": true]
var disabled = request
disabled["experimentalNavigation"] = false
var disabledCalls = 0
let refused = OrcaTaskNavigator.submit(disabled, focus: true) { _, _ in
    disabledCalls += 1
    return OrcaNavigationResult(outcome: "unexpected")
}
check("disabled-submit-no-transport", refused.outcome == "experimentDisabled" && disabledCalls == 0)
// Opt in only this disposable harness process for the allowed bridge cases below.
setenv(OrcaNavigationExperiment.environmentKey, "1", 1)
let invokeMock: ([String: Any], Bool) -> OrcaNavigationResult = { input, cancellable in
    check("only-resolve-cancellable", cancellable == (input["action"] as? String == "resolve"))
    let command = NavigationCommand.run(executable: URL(fileURLWithPath: ${JSON.stringify(process.execPath)}),
        arguments: [${JSON.stringify(require.resolve('../Resources/orca-task-navigation.cjs'))}, ${JSON.stringify(mockApp)}],
        input: try! JSONSerialization.data(withJSONObject: input))
    check("mock-output-whitelist", !String(data: command.output, encoding: .utf8)!.contains("SYNTHETIC_PRIVATE_BODY"))
    return OrcaNavigationResult.fromCommand(command, mayMutate: !cancellable)
}
let submitted = OrcaTaskNavigator.submit(request, focus: true, invoke: invokeMock)
check("enabled-through-real-bridge", submitted.outcome == "requested" && submitted.requestSent == true && submitted.mutationUncertain == false)
check("not-a-real-chat-ACK", submitted.verification == "runtime-membership-only")
request["orcaSessionID"] = "${sessionID}"
check("hinted-click-through-real-bridge", OrcaTaskNavigator.submit(request, focus: true, invoke: invokeMock).outcome == "requested")
let resolved = OrcaNavigationResult(outcome: "resolved", target: submitted.target, runtimeID: "fixture-runtime", appPID: 42)
for outcome in ["notFound", "ambiguous"] {
    var calls = 0
    let failed = OrcaTaskNavigator.submit(request, focus: true) { _, cancellable in
        calls += 1
        check("failure-is-read-only", cancellable)
        return OrcaNavigationResult(outcome: outcome)
    }
    check("no-create-restore-or-focus-on-failure", failed.outcome == outcome && calls == 1)
}
let unsentFocus = OrcaTaskNavigator.submit(request, focus: true) { _, cancellable in
    cancellable ? resolved : OrcaNavigationResult(outcome: "timedOut", requestSent: false, mutationUncertain: false)
}
check("unsent-transport-known", unsentFocus.requestSent == false)
let partial = OrcaTaskNavigator.submit(request, focus: true) { _, cancellable in
    cancellable ? resolved : OrcaNavigationResult(outcome: "partialActivation", requestSent: true,
        mutationUncertain: false, activationStage: "worktreeActivated")
}
check("definitely-unsent-retry-and-honest-partial", partial.outcome == "partialActivation" && partial.message.contains("没有自动回滚或重试"))
let pending = OrcaTaskNavigator.submit(request, focus: true) { _, cancellable in
    cancellable ? resolved : OrcaNavigationResult(outcome: "timedOut", runtimeID: "fixture-runtime", appPID: 42,
        requestSent: true, mutationUncertain: true)
}
check("sent-timeout-preserved", pending.requestSent == true && pending.mutationUncertain == true)
request["expectedAppPID"] = 43
request["expectedRuntimeID"] = "replacement-runtime"
var bCalls = 0
let b = OrcaTaskNavigator.submit(request, focus: true) { _, _ in bCalls += 1; return resolved }
check("B-blocked-across-identities-before-transport", b.outcome == "mutationPending" && bCalls == 0)
var lateA = false
lateA = true // A server mutation can still apply after the caller timed out.
let afterLate = OrcaTaskNavigator.submit(request, focus: true) { _, _ in bCalls += 1; return resolved }
check("late-A-does-not-admit-B", lateA && afterLate.outcome == "mutationPending" && bCalls == 0)
print("orca-navigation-pure-swift: \\(checks)/\\(checks) passed; no real App or runtime reads")
`);
        process.stdout.write(run(harness, []));
        const clicked = JSON.parse(run(harness, ['--mock-click'], { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: undefined }));
        assert.equal(clicked.outcome, 'requested');
        assert.equal(clicked.verification, 'runtime-membership-only');
        assert(!JSON.stringify(clicked).includes('SYNTHETIC_PRIVATE_BODY'));
        const trace = fs.readFileSync(callsFile, 'utf8');
        assert(!trace.includes('SYNTHETIC_PRIVATE_BODY'));
        const phases = [];
        for (const call of trace.trim().split('\n').map(line => JSON.parse(line))) {
            if (call.method === 'worktree.show') phases.push([]);
            phases.at(-1).push(call);
        }
        assert.deepEqual(phases.map(calls => calls.filter(call => call.method === 'agentSession.history').length), [8, 1, 1, 1, 8, 1]);
        assert.deepEqual(phases.map(calls => calls.length), [12, 8, 5, 8, 12, 8]);
        const calls = phases.flat();
        assert.equal(calls.filter(call => call.method === 'agent.list').length, 2);
        assert.equal(calls.filter(call => call.method.endsWith('.activate')).length, 6);
        assert(calls.filter(call => call.method.endsWith('.activate')).every(call => call.params.navigation === 'all'));
        assert(calls.filter(call => call.method === 'agentSession.history').every(call => call.params.limit === 1 && call.params.direction === 'tail'));
        const bridge = require.resolve('../Resources/orca-task-navigation.cjs');
        for (const [input, build, outcome] of [
            [{ ...request, expectedAppPID: 42 }, { ...manifest, platform: 'other' }, 'instanceMismatch'],
            [{ ...request, expectedAppPID: 43 }, manifest, 'instanceMismatch'],
            [{ ...request, expectedAppPID: 42, expectedRuntimeID: 'replacement' }, manifest, 'runtimeChanged']]) {
            fs.writeFileSync(manifestFile, JSON.stringify(build));
            const result = spawnSync(process.execPath, [bridge, mockApp], { input: JSON.stringify(input), encoding: 'utf8', timeout: 3000,
                env: { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' } });
            assert.equal(result.status, 1);
            assert.equal(JSON.parse(result.stdout).outcome, outcome);
            assert.equal(result.stderr, '');
        }
        const finalCalls = fs.readFileSync(callsFile, 'utf8').trim().split('\n').map(line => JSON.parse(line));
        assert.deepEqual(finalCalls, calls, 'identity/runtime rejection must not reach data RPC');
        const currentManifest = { ...manifest, version: '1.4.286', commit: '400428cb4d842ea3ff70677a219d1742cfb009c1' };
        fs.writeFileSync(manifestFile, JSON.stringify(currentManifest));
        const currentResolved = spawnSync(process.execPath, [bridge, mockApp], {
            input: JSON.stringify({ ...request, expectedAppPID: 42 }), encoding: 'utf8', timeout: 3000,
            env: { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' },
        });
        assert.equal(currentResolved.status, 0, `current build must pass preflight: ${currentResolved.stdout}`);
        assert.equal(JSON.parse(currentResolved.stdout).outcome, 'resolved');
        const currentClicked = JSON.parse(run(harness, ['--mock-click'], { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: undefined }));
        assert.equal(currentClicked.outcome, 'requested');
        assert.equal(currentClicked.version, currentManifest.version);
        assert.equal(currentClicked.mutationUncertain, false);
        assert(!JSON.stringify(currentClicked).includes('SYNTHETIC_PRIVATE_BODY'));
        const currentCalls = fs.readFileSync(callsFile, 'utf8').trim().split('\n').map(line => JSON.parse(line));
        assert.equal(currentCalls.filter(call => call.method.endsWith('.activate')).length - 6, 2);
        for (const build of [
            { ...currentManifest, commit: manifest.commit },
            { ...manifest, commit: currentManifest.commit },
            { ...currentManifest, commit: 'unreviewed' },
            { ...currentManifest, version: '99.0.0-daily' },
            { appId: manifest.appId, platform: manifest.platform },
        ]) {
            fs.writeFileSync(manifestFile, JSON.stringify(build));
            fs.writeFileSync(mockConfigFile, JSON.stringify({ runtime: { appVersion: 'different-running-build',
                capabilities: [...capabilities, 'future-extra-capability'] } }));
            const result = JSON.parse(run(harness, ['--mock-click'], { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: undefined }));
            assert.equal(result.outcome, 'requested', 'compatible contracts must not depend on version or commit');
            assert.equal(result.version, 'different-running-build');
            assert.equal(result.compatibilityEvidence, 'runtime-capabilities;response-contracts;runtime-source-fence');
            assert.equal(result.mutationUncertain, false);
        }
        fs.writeFileSync(mockConfigFile, JSON.stringify({ runtime: { appVersion: null } }));
        const noVersion = JSON.parse(run(harness, ['--mock-click'], { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: undefined }));
        assert.equal(noVersion.outcome, 'requested');
        assert.equal(noVersion.version, undefined);
        fs.writeFileSync(mockConfigFile, '{}');
        const compatibleCalls = fs.readFileSync(callsFile, 'utf8');
        for (const build of [{ ...manifest, appId: 'other.app' }, { ...manifest, platform: 'linux' }, {}, null]) {
            fs.writeFileSync(manifestFile, JSON.stringify(build));
            const eventsBefore = fs.readFileSync(clientEventsFile, 'utf8');
            const result = spawnSync(process.execPath, [bridge, mockApp], {
                input: JSON.stringify({ ...request, expectedAppPID: 42 }), encoding: 'utf8', timeout: 3000,
                env: { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' },
            });
            assert.equal(result.status, 1);
            const rejectedBuild = JSON.parse(result.stdout);
            assert.equal(rejectedBuild.outcome, 'instanceMismatch');
            assert.equal(rejectedBuild.requestSent, false);
            assert.equal(rejectedBuild.mutationUncertain, false);
            assert.equal(fs.readFileSync(clientEventsFile, 'utf8'), eventsBefore, 'wrong App identity must not load RuntimeClient');
        }
        fs.writeFileSync(manifestFile, JSON.stringify(manifest));
        for (const value of [[], capabilities.slice(0, 1), capabilities.slice(1), null, {}, [capabilities[0], 42]]) {
            fs.writeFileSync(mockConfigFile, JSON.stringify({ runtime: { capabilities: value } }));
            const result = spawnSync(process.execPath, [bridge, mockApp], {
                input: JSON.stringify({ ...request, action: 'focus', expectedAppPID: 42 }), encoding: 'utf8', timeout: 3000,
                env: { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' },
            });
            assert.equal(result.status, 1);
            const rejected = JSON.parse(result.stdout);
            assert.equal(rejected.outcome, 'unsupportedCapabilities');
            assert.equal(rejected.requestSent, false);
            assert.equal(rejected.mutationUncertain, false);
        }
        assert.equal(fs.readFileSync(callsFile, 'utf8'), compatibleCalls, 'capability/identity rejection must not reach data RPC');
        for (const config of [{ malformedMethod: 'session.tabs.list' }, { responseRuntimeID: 'replacement-runtime' }]) {
            fs.writeFileSync(mockConfigFile, JSON.stringify(config));
            const before = fs.readFileSync(callsFile, 'utf8');
            const result = spawnSync(process.execPath, [bridge, mockApp], {
                input: JSON.stringify({ ...request, action: 'focus', expectedAppPID: 42 }), encoding: 'utf8', timeout: 3000,
                env: { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' },
            });
            assert.equal(result.status, 1);
            const rejected = JSON.parse(result.stdout);
            assert.equal(rejected.outcome, config.malformedMethod ? 'invalidResponse' : 'runtimeChanged');
            assert.equal(rejected.requestSent, false);
            assert(!fs.readFileSync(callsFile, 'utf8').slice(before.length).includes('.activate'));
        }
        fs.writeFileSync(mockConfigFile, '{}');
        const clientSource = fs.readFileSync(clientFile, 'utf8');
        for (const exported of ['{}', '{ RuntimeClient: {} }', '{ RuntimeClient: class {} }']) {
            fs.writeFileSync(clientFile, `module.exports = ${exported};`);
            const before = fs.readFileSync(callsFile, 'utf8');
            const result = spawnSync(process.execPath, [bridge, mockApp], {
                input: JSON.stringify({ ...request, expectedAppPID: 42 }), encoding: 'utf8', timeout: 3000,
                env: { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' },
            });
            assert.equal(result.status, 1);
            assert.equal(JSON.parse(result.stdout).outcome, 'incompatibleClient');
            assert.equal(fs.readFileSync(callsFile, 'utf8'), before);
        }
        fs.writeFileSync(clientFile, clientSource);
        console.log('orca-navigation-capability-compatibility: arbitrary/missing version and commit passed resolve/focus; missing capabilities, changed contracts and wrong identities refused');
        console.log('orca-navigation-mock-transport: default click + Swift/CJS request path, histories 8+1 and 1+1, all-client mutations 6; no real runtime');
        console.log(`orca-navigation-entry-only: ${rejected.length + 4}/${rejected.length + 4} passed; no application dispatch`);
    } finally {
        fs.rmSync(temp, { recursive: true, force: true });
    }
}
(async () => {
    if (process.argv.includes('--review-regressions')) {
        const fs = require('node:fs');
        const main = fs.readFileSync(require.resolve('../Sources/CodexStatusPanel/main.swift'), 'utf8');
        const routing = fs.readFileSync(require.resolve('../Sources/CodexStatusPanel/TaskWindowNavigator.swift'), 'utf8');
        const bridge = require('../Resources/orca-task-navigation.cjs');
        const cases = [
            ['P1-entry-admission', async () => assert(main.includes('PanelCommandLine.rejection'), 'entry has no pre-dispatch admission')],
            ['P2-native-chat-only', async () => assert(routing.includes('usesOrcaChatNavigation'), 'host ownership must not imply native chat')],
            ['P2-session-id', async () => assert.doesNotThrow(() => validateRequest({ ...request,
                orcaSessionID: 'codex_70c5bb37_07ae_49d5_912a_43619c3067cc' }))],
            ['P2-mutation-uncertainty', async () => {
                assert.equal(typeof bridge.failureResult, 'function', 'transport send uncertainty is discarded');
                const result = bridge.failureResult({ code: 'runtime_timeout', data: { requestSent: true } },
                    { requestSent: true, mutationUncertain: true, activationStage: 'worktreeRequested' });
                assert.equal(result.mutationUncertain, true);
                assert.equal(result.requestSent, true);
            }],
            ['experiment-default-off', async () => {
                for (const action of ['resolve', 'focus']) {
                    const f = fixture();
                    await assert.rejects(navigateBridge({ ...request, action, experimentalNavigation: false }, f.call),
                        error => error.outcome === 'experimentDisabled');
                    assert.equal(f.calls.length, 0);
                }
            }],
            ['experiment-enabled-all-navigation', async () => {
                const f = fixture(); const resolved = await navigate(request, f.call);
                const result = await navigateBridge({ ...request, action: 'focus', expected: resolved.target }, f.call,
                    { pause: async () => {} });
                assert.equal(result.outcome, 'requested');
                const mutations = f.calls.filter(([method]) => method.endsWith('.activate'));
                assert.equal(mutations.length, 2);
                assert(mutations.every(([, params]) => params.navigation === 'all'));
            }],
            ['privacy-before-read', async () => {
                const f = fixture();
                await assert.rejects(navigateBridge({ ...request, allowHistoryRead: false }, f.call), error => error.outcome === 'privacyConsentRequired');
                assert.equal(f.calls.length, 0);
            }],
        ];
        let failures = 0;
        for (const [name, check] of cases) {
            try { await check(); console.log(`PASS ${name}`); }
            catch (error) { failures++; console.error(`FAIL ${name}: ${error.message}`); }
        }
        console.log(`review-regressions: ${cases.length - failures}/${cases.length} passed`);
        process.exitCode = failures ? 1 : 0;
        return;
    }
    let count = 0;
    const check = async fn => { await fn(); count++; };
    await check(async () => assert.throws(() => validateRequest({ ...request, threadID: '--shell' })));
    await check(async () => assert.throws(() => validateRequest({ ...request, workingDirectory: 'relative' })));
    await check(async () => {
        const f = fixture(); const r = await navigate(request, f.call);
        assert.equal(r.outcome, 'resolved'); assert.equal(r.target.tabId, 'actual-tab-id');
        assert(!f.calls.some(([method]) => method === 'session.tabs.activate'));
    });
    await check(async () => {
        const f = fixture(); const r = await navigate(request, f.call);
        const focused = await navigate({ ...request, action: 'focus', expected: r.target }, f.call);
        assert.equal(focused.outcome, 'requested');
        assert.equal(focused.verification, 'runtime-membership-only');
        assert.deepEqual(f.calls.find(([method]) => method === 'worktree.activate')[1],
            { worktree: `id:${worktreeId}`, navigation: 'all' });
        assert.deepEqual(f.calls.find(([method]) => method === 'session.tabs.activate')[1],
            { worktree: `id:${worktreeId}`, tabId: 'actual-tab-id', navigation: 'all', intent: 'user' });
    });
    await check(() => rejectsWithoutFocus({ wrongThread: true }, 'notFound'));
    await check(() => rejectsWithoutFocus({ truncated: true }, 'incompleteInventory'));
    await check(() => rejectsWithoutFocus({ closed: true }, 'notFound'));
    await check(async () => {
        const f = fixture(); await rejectsWithoutFocus({ places: [f.place, f.place] }, 'ambiguous');
    });
    await check(async () => {
        const f = fixture(); await rejectsWithoutFocus({ tabs: [f.tab, { ...f.tab, id: 'second-tab' }] }, 'ambiguous');
    });
    await check(async () => {
        const f = fixture();
        for (const row of [null, [], 42]) {
            await rejectsWithoutFocus({ rows: [f.place, row] }, 'invalidResponse');
            await rejectsWithoutFocus({ places: [f.place, row] }, 'invalidResponse');
            await rejectsWithoutFocus({ tabs: [f.tab, row] }, 'invalidResponse');
        }
    });
    await check(async () => {
        const f = fixture();
        for (const paneKey of [undefined, '', 42]) {
            await rejectsWithoutFocus({ places: [{ ...f.place, paneKey }] }, 'invalidResponse');
        }
        for (const id of [undefined, '', 42]) {
            await rejectsWithoutFocus({ tabs: [{ ...f.tab, id }] }, 'invalidResponse');
        }
        for (const isActive of [undefined, 'true', 1]) {
            await rejectsWithoutFocus({ tabs: [{ ...f.tab, isActive }] }, 'invalidResponse');
        }
    });
    await check(async () => {
        for (const activeTabId of [undefined, 42]) {
            const f = fixture();
            const call = async (method, params) => {
                const result = await f.call(method, params);
                return method === 'session.tabs.list' ? { ...result, activeTabId } : result;
            };
            await assert.rejects(navigate({ ...request, action: 'focus' }, call), e => e.outcome === 'invalidResponse');
            assert(!f.calls.some(([method]) => method.endsWith('.activate')));
        }
    });
    await check(async () => {
        const f = fixture(); await rejectsWithoutFocus({ rows: [f.place, { ...f.place, orcaSessionId: secondSessionID }] }, 'ambiguous');
    });
    await check(async () => {
        const f = fixture(); await rejectsWithoutFocus({ rows: [{ ...f.place, hostId: 'remote' }] }, 'notFound');
    });
    await check(async () => {
        const f = fixture(); await rejectsWithoutFocus({ rows: [{ ...f.place, worktreeId: 'other-workspace' }] }, 'notFound');
    });
    await check(() => rejectsWithoutFocus({}, 'targetChanged', { ...request, action: 'focus', expected: { tabId: 'stale-tab' } }));
    await check(async () => {
        const f = fixture(); const r = await navigate(request, f.call);
        const closed = fixture({ closeAfter: true });
        await assert.rejects(navigate({ ...request, action: 'focus', expected: r.target }, closed.call), e => e.outcome === 'targetClosed');
        assert.equal(closed.calls.filter(([method]) => method === 'session.tabs.activate').length, 1);
    });
    await check(async () => {
        const f = fixture(); const r = await navigate(request, f.call); const noAck = fixture({ noAck: true });
        assert.equal((await navigate({ ...request, action: 'focus', expected: r.target }, noAck.call, async () => {})).outcome, 'unverified');
    });
    await check(async () => {
        const f = fixture(); const hint = await navigate({ ...request, orcaSessionID: sessionID }, f.call);
        assert.equal(hint.target.orcaSessionID, sessionID);
        assert(!f.calls.some(([method]) => method === 'agent.list'));
    });
    await check(async () => {
        const status = { ok: true, result: { target: { kind: 'local' }, app: { running: true, pid: 42 },
            runtime: { reachable: true, appVersion: 'fixture', runtimeId: 'runtime', capabilities } } };
        assert.equal(validateRuntimeStatus(status, 42), 'runtime');
        assert.throws(() => validateRuntimeStatus(status, 43), e => e.outcome === 'instanceMismatch');
        assert.throws(() => validateRuntimeStatus(null, 42), e => e.outcome === 'instanceMismatch');
        for (const appVersion of ['daily-future', undefined, null, 123]) {
            assert.equal(validateRuntimeStatus({ ...status, result: { ...status.result,
                runtime: { ...status.result.runtime, appVersion } } }, 42), 'runtime');
        }
        for (const missing of [undefined, null, [], capabilities.slice(1), capabilities.slice(0, 1), [42]]) {
            assert.throws(() => validateRuntimeStatus({ ...status, result: { ...status.result,
                runtime: { ...status.result.runtime, capabilities: missing } } }, 42), e => e.outcome === 'unsupportedCapabilities');
        }
        assert.throws(() => validateRuntimeStatus({ ...status, result: { ...status.result,
            runtime: { ...status.result.runtime, runtimeId: '' } } }, 42), e => e.outcome === 'unavailable');
        assert.throws(() => validateRuntimeStatus({ ...status, result: { ...status.result,
            target: { kind: 'environment' } } }, 42), e => e.outcome === 'instanceMismatch');
    });
    await check(async () => {
        const f = fixture();
        const rows = [f.place, { ...f.place, orcaSessionId: secondSessionID, paneKey: 'second-pane' }];
        const call = async (method, params) => method === 'agent.list' ? { truncated: false, agents: rows }
            : method === 'agentSession.history' ? { ok: true, page: { sessionId: params.sessionId },
                providerSession: { key: 'session_id', id: params.sessionId === sessionID ? threadID : secondSessionID } }
            : f.call(method, params);
        const result = await navigate(request, call);
        assert.equal(result.target.orcaSessionID, sessionID);
        assert.equal(result.target.candidateCount, 2);
    });
    await check(async () => {
        const prefixed = 'codex_70c5bb37_07ae_49d5_912a_43619c3067cc';
        const f = fixture({ sessionID: prefixed });
        assert.equal((await navigate({ ...request, orcaSessionID: prefixed }, f.call)).target.orcaSessionID, prefixed);
        for (const id of ['a'.repeat(8), 'b'.repeat(128)]) assert.doesNotThrow(() => validateRequest({ ...request, orcaSessionID: id }));
        for (const id of ['a'.repeat(7), 'b'.repeat(129), 'codex/invalid', 12345678]) {
            assert.throws(() => validateRequest({ ...request, orcaSessionID: id }), e => e.outcome === 'invalidRequest');
        }
        assert.throws(() => validateRequest({ ...request, threadID: prefixed }), e => e.outcome === 'invalidRequest');
    });
    await check(async () => {
        const f = fixture();
        const call = (method, params) => method === 'agentSession.history'
            ? { ok: true, page: { sessionId: params.sessionId }, providerSession: { key: 'session_id', id: 'codex_not_a_thread_uuid' } }
            : f.call(method, params);
        await assert.rejects(navigate(request, call), e => e.outcome === 'identityUnavailable');
    });
    await check(async () => {
        for (const allowHistoryRead of [undefined, false]) {
            const f = fixture();
            await assert.rejects(navigateBridge({ ...request, allowHistoryRead }, f.call), e => e.outcome === 'privacyConsentRequired');
            assert.equal(f.calls.length, 0);
        }
    });
    await check(async () => {
        for (const experimentalNavigation of [undefined, false]) {
            for (const action of ['resolve', 'focus']) {
                const f = fixture();
                await assert.rejects(navigateBridge({ ...request, action, experimentalNavigation }, f.call),
                    e => e.outcome === 'experimentDisabled');
                assert.equal(f.calls.length, 0);
            }
        }
    });
    await check(async () => {
        for (const experimentalNavigation of ['1', 1, 'true']) {
            const f = fixture();
            await assert.rejects(navigateBridge({ ...request, experimentalNavigation }, f.call), e => e.outcome === 'invalidRequest');
            assert.equal(f.calls.length, 0);
        }
    });
    await check(async () => {
        const f = fixture(); const resolved = await navigate(request, f.call); const state = navigationState();
        const call = (method, params) => {
            if (method === 'session.tabs.activate') throw { code: 'runtime_timeout', data: { requestSent: false } };
            return f.call(method, params);
        };
        let error;
        try { await navigateBridge({ ...request, action: 'focus', expected: resolved.target }, call,
            { pause: async () => {}, state }); }
        catch (caught) { error = caught; }
        const result = failureResult(error, state);
        assert.equal(result.outcome, 'partialActivation');
        assert.equal(result.activationStage, 'worktreeActivated');
        assert.equal(result.requestSent, true);
        assert.equal(result.mutationUncertain, false);
    });
    await check(async () => {
        const f = fixture(); const resolved = await navigate(request, f.call); const state = navigationState();
        let late;
        const applied = [];
        const call = (method, params) => {
            if (method === 'worktree.activate') {
                late = () => applied.push('A');
                throw { code: 'runtime_timeout', data: { requestSent: true } };
            }
            return f.call(method, params);
        };
        let error;
        try { await navigateBridge({ ...request, action: 'focus', expected: resolved.target }, call,
            { state }); }
        catch (caught) { error = caught; }
        assert.deepEqual(failureResult(error, state), { outcome: 'runtime_timeout', requestSent: true,
            mutationUncertain: true, activationStage: 'worktreeRequested' });
        late();
        assert.deepEqual(applied, ['A']);
        assert.equal(state.mutationUncertain, true, 'late application is not cancellation or a terminal response');
        assert(!f.calls.some(([method]) => method === 'session.tabs.activate'));
    });
    await check(async () => {
        const f = fixture(); const resolved = await navigate(request, f.call); const state = navigationState();
        const call = (method, params) => {
            if (method === 'worktree.activate') throw { code: 'runtime_timeout', data: { requestSent: false } };
            return f.call(method, params);
        };
        let error;
        try { await navigateBridge({ ...request, action: 'focus', expected: resolved.target }, call,
            { state }); }
        catch (caught) { error = caught; }
        assert.deepEqual(failureResult(error, state), { outcome: 'runtime_timeout', requestSent: false,
            mutationUncertain: false, activationStage: 'none' });
        assert.equal((await navigate({ ...request, action: 'focus', expected: resolved.target }, f.call)).outcome, 'requested');
    });
    await check(async () => {
        const f = fixture(); const resolved = await navigate(request, f.call); const state = navigationState();
        const call = (method, params) => {
            if (method === 'session.tabs.activate') throw { code: 'runtime_timeout' };
            return f.call(method, params);
        };
        let error;
        try { await navigateBridge({ ...request, action: 'focus', expected: resolved.target }, call,
            { pause: async () => {}, state }); }
        catch (caught) { error = caught; }
        const result = failureResult(error, state);
        assert.equal(result.outcome, 'partialActivation');
        assert.equal(result.activationStage, 'tabRequested');
        assert.equal(result.mutationUncertain, true);
    });
    await check(async () => {
        const { spawnSync } = require('node:child_process');
        for (const input of [{ ...request, allowHistoryRead: false },
            ...['resolve', 'focus'].map(action => ({ ...request, action, experimentalNavigation: false }))]) {
            const result = spawnSync(process.execPath, [require.resolve('../Resources/orca-task-navigation.cjs'), '/no-real-app'],
                { input: JSON.stringify(input), encoding: 'utf8', timeout: 3000,
                    env: { ...process.env, CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' } });
            assert.equal(result.status, 1);
            const output = JSON.parse(result.stdout);
            assert.equal(output.outcome, input.experimentalNavigation ? 'privacyConsentRequired' : 'experimentDisabled');
            assert.equal(output.requestSent, false);
            assert.equal(output.mutationUncertain, false);
            assert.equal(result.stderr, '');
        }
    });
    await check(async () => {
        const f = fixture();
        const rows = Array.from({ length: 9 }, (_, index) => ({ ...f.place, orcaSessionId: `candidate_${index}` }));
        await rejectsWithoutFocus({ rows }, 'tooManyCandidates');
        const result = failureResult({ code: 'untrusted/private-message' });
        assert.equal(result.outcome, 'unavailable');
        assert(!JSON.stringify(result).includes('private-message'));
    });
    console.log(`orca-navigation-bridge-self-test: ${count}/${count} passed`);
    if (process.argv.includes('--swift-offline')) runSwiftOfflineChecks();
})().catch(error => { console.error(error); process.exitCode = 1; });
