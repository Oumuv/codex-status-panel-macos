// Offline only: synthetic histories, sockets, subprocesses and private temporary state directories.
const assert = require('node:assert/strict');
const fs = require('node:fs'), os = require('node:os'), path = require('node:path'), vm = require('node:vm');
const { EventEmitter } = require('node:events');
const { randomUUID } = require('node:crypto');
const { spawn, spawnSync } = require('node:child_process');
const bridge = require('../Resources/orca-task-navigation.cjs');
const { navigate, navigationState, failureResult, Budget } = bridge;
// Synthetic owner adapter only. Production journal/file handling is exclusively in the real Swift lease below.
class PendingRecord {
    constructor(directory, operation) {
        fixtureRequire(path.isAbsolute(directory ?? '') && uuid.test(operation ?? ''), 'invalidRequest');
        const info = fs.lstatSync(directory);
        fixtureRequire(info.isDirectory() && !info.isSymbolicLink()
            && info.uid === process.getuid() && (info.mode & 0o077) === 0, 'stateUnavailable');
        this.directory = directory;
        this.file = path.join(directory, 'pending.json');
        this.operation = operation;
    }
    read() {
        try {
            const stat = fs.lstatSync(this.file);
            fixtureRequire(stat.isFile() && !stat.isSymbolicLink() && stat.size <= 512
                && stat.uid === process.getuid() && (stat.mode & 0o077) === 0, 'stateUnavailable');
            const record = JSON.parse(fs.readFileSync(this.file, 'utf8'));
            fixtureRequire(record.version === 1 && uuid.test(record.operation)
                && ['dispatchUnknown', 'responded', 'notSent'].includes(record.phase), 'stateUnavailable');
            return record;
        } catch (error) {
            if (error.code === 'ENOENT') return null;
            throw new bridge.NavigationError('stateUnavailable');
        }
    }
    check() { fixtureRequire(this.read() === null, 'mutationPending'); }
    syncDirectory() {
        const fd = fs.openSync(this.directory, fs.constants.O_RDONLY);
        try { fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
    }
    dispatch() {
        try {
            const fd = fs.openSync(this.file, fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL
                | fs.constants.O_NOFOLLOW, 0o600);
            try {
                fs.writeFileSync(fd, JSON.stringify({ version: 1, operation: this.operation, phase: 'dispatchUnknown' }));
                fs.fsyncSync(fd);
            } finally { fs.closeSync(fd); }
            this.syncDirectory();
        } catch (error) {
            throw new bridge.NavigationError(error.code === 'EEXIST' ? 'mutationPending' : 'stateUnavailable');
        }
    }
    responded() {
        fixtureRequire(this.read()?.operation === this.operation, 'stateUnavailable');
        const temporary = path.join(this.directory, `response-${this.operation}.json`);
        const fd = fs.openSync(temporary, fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL
            | fs.constants.O_NOFOLLOW, 0o600);
        try {
            fs.writeFileSync(fd, JSON.stringify({ version: 1, operation: this.operation, phase: 'responded' }));
            fs.fsyncSync(fd);
        } finally { fs.closeSync(fd); }
        fs.renameSync(temporary, this.file);
        this.syncDirectory();
    }
}

function fixtureRequire(value, code) { if (!value) throw new bridge.NavigationError(code); }
const uuid = /^[0-9a-f-]{36}$/i;
function fixtureOwner(pending) {
    pending.check();
    return { authorizeDispatch() { pending.dispatch(); }, notSent() {
        fs.writeFileSync(pending.file, JSON.stringify({ version:1, operation:pending.operation, phase:'notSent' }), { mode:0o600 });
    }, responded() { pending.responded(); } };
}
const root = path.resolve(__dirname, '..');
const clientDirectory = '/Applications/Orca.app/Contents/Resources/app.asar.unpacked/out/cli/runtime';
const threadID = '00000000-0000-4000-8000-000000000001', sessionID = 'codex_fixture_session';
const request = { action: 'resolve', threadID, workingDirectory: '/fixture', experimentalNavigation: true, allowHistoryRead: true };
const status = { runtimeId: 'fixture-runtime', graphStatus: 'ready', authoritativeWindowId: 1,
    rendererGraphEpoch: 1, desktopWindowStatus: 'available' };
const sentinel = 'SYNTHETIC_PRIVATE_BODY_DIRECTORY_TITLE_TOKEN';
const temporary = () => fs.mkdtempSync(path.join(os.tmpdir(), 'orca-navigation-fixture-'));
function fixture(options = {}) {
    const place = { kind: 'chat', agent: 'codex', hostId: 'local', worktreeId: 'fixture-worktree', orcaSessionId: sessionID, paneKey: 'fixture-pane' };
    const tab = { type: 'agent-session', agent: 'codex', sessionId: sessionID, id: 'fixture-tab', isActive: false };
    const calls = [];
    return { place, tab, calls, call: async (method, params, selection) => {
        calls.push([method, params]);
        if (options.failRead && !method.endsWith('.activate')) throw { code: 'runtime_timeout' };
        if (method === 'worktree.show') return { worktree: { id: place.worktreeId } };
        if (method === 'agent.list') return { truncated: options.truncated ?? false, agents: options.rows ?? [place] };
        if (method === 'agent.show') return { orcaSessionId: sessionID, kind: 'chat', places: options.places ?? [place] };
        if (method === 'agentSession.history') return { ok: true, page: { sessionId: params.sessionId },
            providerSession: { key: 'session_id', id: options.wrongThread ? randomUUID() : threadID }, items: [{ text: sentinel }] };
        if (method === 'session.tabs.list') return { worktree: place.worktreeId, activeTabId: 'other', tabs: options.tabs ?? [tab] };
        if (method === 'status.get') return options.status ?? status;
        if (method === 'session.tabs.activate') {
            assert.deepEqual(params, {}); // No valid placeholder even when callbacks are ignored.
            if (options.ignoreCallbacks) return {};
            const paramsForStatus = selection.requestSelection.paramsForStatus(options.selectedStatus ?? status);
            assert.deepEqual(paramsForStatus, { worktree: 'id:fixture-worktree', tabId: tab.id, navigation: 'host', intent: 'user' });
            selection.requestSelection.onDispatch();
            if (options.afterDispatch) return options.afterDispatch(paramsForStatus);
            return { activeTabId: 'other', tabs: [tab], lastAssistantMessage: sentinel };
        }
        throw Error('unexpected fixture method');
    } };
}

// Run the installed transport verbatim with synthetic sockets and import stubs. Its actual callback order,
// request-id matching, serialization, timeout and disconnect behavior run unchanged; no RuntimeClient is made.
function transportFixture(options = {}) {
    const writes = [], order = [];
    class ClientError extends Error { constructor(code, message, data) { super(message); Object.assign(this, { code, data }); } }
    class Socket extends EventEmitter {
        constructor() { super(); setImmediate(() => this.emit('connect')); }
        setEncoding() {} end() {} destroy() { setImmediate(() => this.emit('close')); }
        write(line) {
            const frame = JSON.parse(line); writes.push(frame); order.push(`write:${frame.method}`);
            if (frame.method === 'status.get' && options.holdStatus) return;
            if (frame.method !== 'status.get' && options.afterWrite) return options.afterWrite(this, frame);
            setImmediate(() => this.emit('data', JSON.stringify({ id: frame.id, ok: true,
                result: frame.method === 'status.get' ? status : {}, _meta: { runtimeId: 'fixture-runtime' } }) + '\n'));
        }
    }
    const exports = {};
    vm.runInNewContext(fs.readFileSync(path.join(clientDirectory, 'connection/transport.js'), 'utf8'), {
        exports, Buffer, Error, setTimeout, clearTimeout, require(name) {
            if (name === 'node:net') return { createConnection: () => new Socket() };
            if (name === 'node:crypto') return require(name);
            if (name.endsWith('/runtime-bootstrap')) return { findTransport: () => ({ kind: 'unix', endpoint: '/synthetic' }) };
            if (name.endsWith('/runtime-rpc-envelope')) return { isKeepaliveFrame: () => false,
                RuntimeRpcEnvelopeSchema: { safeParse: frame => ({ success: true, data: frame }) } };
            if (name === './types') return { RuntimeClientError: ClientError, RuntimeRpcFailureError: class extends Error {} };
            if (name.endsWith('/timer-delay')) return { isSafeTimerDelayMs: n => Number.isInteger(n) && n >= 0 };
            if (name === './runtime-access-denied') return { runtimeAccessDeniedError: () => null };
            if (name.endsWith('/local-runtime-rpc-limits')) return { MAX_LOCAL_RUNTIME_RPC_MESSAGE_BYTES: options.maxBytes ?? 65536 };
            if (name.endsWith('/daemon-socket-endpoint-path')) return { daemonSocketDirIsTrusted: () => true };
            throw Error('unexpected import');
        },
    }, { filename: 'verified-installed-transport.js' });
    return { writes, order, call: (selection, timeout = 100) => exports.sendRequest(
        { runtimeId: 'fixture-runtime', authToken: 'synthetic' }, 'session.tabs.activate', {}, timeout,
        undefined, undefined, { requestSelection: selection }) };
}
async function focus(f, directory, extra = {}) {
    const resolved = await navigate(request, f.call), state = navigationState();
    try { return await navigate({ ...request, action: 'focus', expected: resolved.target, expectedRuntimeID: status.runtimeId },
        f.call, { state, owner: extra.owner ?? fixtureOwner(extra.pending ?? new PendingRecord(directory, randomUUID())), selectionABI: true, ...extra }); }
    catch (error) { return failureResult(error, state); }
}
function run(command, args, options = {}) {
    const r = spawnSync(command, args, { encoding: 'utf8', timeout: 60000, ...options });
    assert.equal(r.status, 0, r.stderr || r.stdout || String(r.error)); return r.stdout;
}
async function secondReviewChecks() {
    const directory = temporary(), source = name => fs.readFileSync(path.join(root, `Sources/CodexStatusPanel/${name}.swift`),'utf8');
    let failures = 0;
    const check = async (name, action) => { try { await action(); console.log(`PASS second-review ${name}`); }
        catch (error) { failures++; console.log(`FAIL second-review ${name}: ${error.message}`); } };
    try {
        const stateSource = source('OrcaNavigationState'), navigation = source('OrcaTaskNavigation'), task = source('TaskProgress');
        const routing = source('TaskWindowNavigator');
        let manual = routing.slice(routing.indexOf('    func takeOverOrcaManually('),routing.indexOf('    private func openOrca('));
        manual = manual.replace('OrcaTaskNavigator.manualTakeover()', 'OrcaTaskNavigator.manualTakeover(candidates:{ [{ true }] })');
        // The production method owns the real async boundary; inject only fixture state and fake activation.
        manual = manual.replace('orcaNavigator.takeOverManually(', 'orcaNavigator.takeOverManually(stateDirectory:state, candidates:{ [{ true }] }, ');
        const harness = `
final class Manual {
    private let orcaNavigator = OrcaTaskNavigator()
    private var interaction = 0
${manual}
}
let fixtureRoot = URL(fileURLWithPath:CommandLine.arguments[2])
let state = fixtureRoot.appendingPathComponent("state")
switch CommandLine.arguments[1] {
case "writer":
    let lease = try OrcaNavigationLease(directory:state), owner = OrcaNavigationOwner()
    let req:[String:Any] = ["operation":lease.operation,"ownerProtocol":2,"probeDirectory":fixtureRoot.path,"probePhase":"before"]
    let cmd = NavigationCommand.run(executable:URL(fileURLWithPath:${JSON.stringify(process.execPath)}),
        arguments:[${JSON.stringify(__filename)},"--owner-probe"],input:try JSONSerialization.data(withJSONObject:req),timeout:6,
        wire:OrcaNavigationWire(operation:lease.operation,budget:OrcaNavigationBudget(),owner:owner,lease:lease,mayMutate:true))
    print("writer",cmd.status)
case "manual":
    let manual = Manual(); var done = false
    manual.takeOverOrcaManually { result in print(result.outcome); done = true }
    let deadline = Date().addingTimeInterval(2)
    while !done && Date() < deadline { RunLoop.current.run(until:Date().addingTimeInterval(0.01)) }
    precondition(done)
case "restore":
    let lease = try OrcaNavigationLease(directory:state), file = state.appendingPathComponent("operation.lock")
    let original = try Data(contentsOf:file)
    try lease.markUnknown()
    let fd = try FileHandle(forWritingTo:file)
    try fd.truncate(atOffset:0); try fd.write(contentsOf:original); try fd.synchronize(); try fd.close()
    let wire = OrcaNavigationWire(operation:lease.operation,budget:OrcaNavigationBudget(),owner:OrcaNavigationOwner(),lease:lease,mayMutate:true)
    try wire.handle(["_panelControl":2,"operation":lease.operation,"action":"dispatch","atNanoseconds":"1"]) { _ in }
    print(try lease.prepare() ? "admitted" : "blocked")
case "policy":
    precondition(OrcaNavigationDiagnosticPolicy.exitCode("manualActivated") == 0)
    precondition(OrcaNavigationDiagnosticPolicy.exitCode("cancelled") == 130)
    precondition(OrcaNavigationDiagnosticPolicy.exitCode("timedOut") == 124)
    precondition(OrcaNavigationDiagnosticPolicy.exitCode("unavailable") == 1)
    precondition(!OrcaNavigationDiagnosticPolicy.mayStart(deadline:1,now:1))
    precondition(OrcaNavigationDiagnosticPolicy.mayStart(deadline:1,now:0.999))
    let clipped = OrcaNavigationBudget(start:100,deadlineUptime:101,now:{100})
    precondition(clipped.readRemaining == 0)
    let retained = OrcaNavigationDiagnosticPolicy.afterCleanup(requested:OrcaNavigationResult(outcome:"cancelled"),
        observed:OrcaNavigationResult(outcome:"timedOut",requestSent:true,mutationUncertain:true,activationStage:"dispatchUnknown"))
    precondition(retained.outcome == "cancelled" && retained.requestSent == true && retained.mutationUncertain == true)
    print("policy-passed")
case "queued":
    let oldBudget = OrcaNavigationBudget()
    precondition(OrcaTaskNavigator.manualTakeover(stateDirectory:state,candidates:{ [{ true }] }).outcome == "manualActivated")
    let lease = try OrcaNavigationLease(directory:state)
    var allowed = false
    do { try lease.withPermit(budget:oldBudget) { allowed = true } } catch OrcaNavigationLease.Failure.revoked {}
    precondition(!allowed)
    try lease.withPermit(budget:OrcaNavigationBudget()) { allowed = true }
    precondition(allowed)
    print("queued-old-denied-new-click-admitted")
case "mirror-terminal":
    func terminal(_ phase:String) throws {
        let lease = try OrcaNavigationLease(directory:state)
        try lease.markUnknown()
        let mirror = state.appendingPathComponent("pending.json"), old = try Data(contentsOf:mirror)
        if phase == "responded" { try lease.markResponded() } else { try lease.markNotSent() }
        try old.write(to:mirror); try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:mirror.path)
        let admitted = try lease.prepare(); precondition(admitted)
    }
    try terminal("responded"); try terminal("notSent")
    let unknown = try Data(contentsOf:state.appendingPathComponent("pending.json"))
    do {
        let lease = try OrcaNavigationLease(directory:state)
        try lease.markUnknown(); try lease.markResponded()
        try unknown.write(to:state.appendingPathComponent("pending.json"))
        let blocked = try !lease.prepare(); precondition(blocked)
    }
    let duringState = fixtureRoot.appendingPathComponent("during-response")
    let previousUnknown:Data = try {
        let lease = try OrcaNavigationLease(directory:duringState)
        try lease.markUnknown()
        let old = try Data(contentsOf:duringState.appendingPathComponent("pending.json"))
        try lease.markResponded(); return old
    }()
    do {
        let lease = try OrcaNavigationLease(directory:duringState)
        try lease.markUnknown()
        try previousUnknown.write(to:duringState.appendingPathComponent("pending.json"))
        try lease.markResponded()
        let blocked = try !lease.prepare(); precondition(blocked)
        let retained = try Data(contentsOf:duringState.appendingPathComponent("pending.json")); precondition(retained == previousUnknown)
    }
    print("terminal-mirror-order-passed")
case "manual-unknown":
    let lease = try OrcaNavigationLease(directory:state), owner = OrcaNavigationOwner()
    let wire = OrcaNavigationWire(operation:lease.operation,budget:OrcaNavigationBudget(),owner:owner,lease:lease,mayMutate:true)
    try wire.handle(["_panelControl":2,"operation":lease.operation,"action":"dispatch","atNanoseconds":"1"]) { _ in }
    precondition(wire.granted)
    precondition(OrcaTaskNavigator.manualTakeover(stateDirectory:state,candidates:{ [{ true }] }).outcome == "manualActivated")
    let blocked = try !lease.prepare(); precondition(blocked)
    let phase = try lease.record()?.phase; precondition(phase == "dispatchUnknown")
    print("already-granted-stays-unknown")
case "hold-gate":
    let lease = try OrcaNavigationLease(directory:state)
    try lease.withPermit(budget:OrcaNavigationBudget()) { print("holding"); fflush(stdout); _ = readLine() }
    print("released")
case "initial", "initial-wire":
    signal(SIGPIPE,SIG_DFL) // Only this synthetic process; verify product per-fd protection, not inherited signal policy.
    let lease = CommandLine.arguments[1] == "initial-wire" ? try OrcaNavigationLease(directory:state) : nil
    let wire = lease.map { OrcaNavigationWire(operation:$0.operation,budget:OrcaNavigationBudget(),owner:OrcaNavigationOwner(),lease:$0,mayMutate:true) }
    let result = NavigationCommand.run(executable:URL(fileURLWithPath:"/usr/bin/true"),arguments:[],input:Data("first\\n".utf8),wire:wire)
    if let lease { let admitted = try lease.prepare(); precondition(admitted) }
    precondition(result.failure != nil && result.started)
    print("survived-unsent")
default: exit(2)
}
`;
        // Force the exact reviewed timing: the child has exited before product's first payload write.
        const forced = navigation.replace('try process.run()', 'try process.run(); if CommandLine.arguments[1].hasPrefix("initial") { process.waitUntilExit() }');
        const swift = path.join(directory,'probe.swift'), binary = path.join(directory,'probe');
        fs.writeFileSync(swift,stateSource + forced + task.slice(task.indexOf('enum CodexTaskClient'),task.indexOf('struct TaskProgressItem')) + harness);
        run('/usr/bin/swiftc',['-swift-version','5','-module-cache-path',path.join(directory,'cache'),swift,'-o',binary]);
        const waitFile = async file => { const deadline = Date.now()+5000;
            while (!fs.existsSync(file)) { assert(Date.now()<deadline,'fixture barrier timed out'); await new Promise(r=>setTimeout(r,5)); } };
        await check('GUI manual completion revokes older CLI first dispatch',async()=>{
            const overlap=path.join(directory,'overlap'); fs.mkdirSync(overlap,{mode:0o700});
            const writer=spawn(binary,['writer',overlap],{stdio:['ignore','pipe','pipe']});
            const closed=new Promise(resolve=>writer.on('exit',(code,signal)=>resolve({code,signal})));
            try {
                await waitFile(path.join(overlap,'ready'));
                const manual=run(binary,['manual',overlap]); assert.equal(manual.trim(),'manualActivated');
                assert(!fs.existsSync(path.join(overlap,'written')));
                fs.writeFileSync(path.join(overlap,'release'),'');fs.writeFileSync(path.join(overlap,'release-response'),'');
                assert.equal((await closed).code,0);
                await waitFile(path.join(overlap,'result'));
                assert.equal(JSON.parse(fs.readFileSync(path.join(overlap,'result'))).targetWrites,0);
                // A genuinely later explicit operation is still usable; revocation is not a permanent disable switch.
                run(binary,['writer',overlap]);
                const next=JSON.parse(fs.readFileSync(path.join(overlap,'result')));
                assert.equal(next.targetWrites,1);assert.equal(next.outcome,'responded');
            } finally { fs.writeFileSync(path.join(overlap,'release'),'');fs.writeFileSync(path.join(overlap,'release-response'),'');
                if (writer.exitCode==null && writer.signalCode==null) writer.kill('SIGKILL'); }
        });
        await check('child exits before initial stdin write cannot terminate parent',async()=>{
            for (const mode of ['initial','initial-wire']) {
                const result=spawnSync(binary,[mode,directory],{encoding:'utf8',timeout:3000});
                assert.equal(result.signal,null,`parent signal ${result.signal}`);assert.equal(result.status,0,result.stderr);assert.equal(result.stdout.trim(),'survived-unsent');
            }
        });
        await check('restored ready authority cannot override retained unknown evidence',async()=>{
            const fixture=path.join(directory,'restore');fs.mkdirSync(fixture,{mode:0o700});
            assert.equal(run(binary,['restore',fixture]).trim(),'blocked');
        });
        await check('click CLI manual success, cancellation and expired modal have explicit outcomes',async()=>{
            const diagnostic=source('CommandLineTools');
            const match=diagnostic.match(/exit\(\["resolved", "responded"\]\.contains\(result.outcome\) \? 0 : 1\)/);
            assert(!match,'manualActivated still exits 1');
            assert(diagnostic.includes('OrcaNavigationDiagnosticPolicy'), 'no shared deadline/exit policy');
            assert.equal(run(binary,['policy',directory]).trim(),'policy-passed');
            const body = diagnostic.slice(diagnostic.indexOf('func runOrcaNavigationDiagnostic'),diagnostic.indexOf('import QuartzCore'));
            assert(!body.includes('runModal()')); assert(body.includes('beginSheetModal'));
            assert(body.includes('sheetParent?.endSheet'));
            assert(body.includes('while !cleanedUp'));

        });
        for (const [mode,expected] of [['queued','queued-old-denied-new-click-admitted'],['mirror-terminal','terminal-mirror-order-passed'],['manual-unknown','already-granted-stays-unknown']]) {
            await check(mode,async()=>{ const fixture=path.join(directory,mode);fs.mkdirSync(fixture,{mode:0o700});assert.equal(run(binary,[mode,fixture]).trim(),expected); });
        }
        await check('manual cannot complete while another process owns final permit mutex',async()=>{
            const fixture=path.join(directory,'held-gate');fs.mkdirSync(fixture,{mode:0o700});
            const holder=spawn(binary,['hold-gate',fixture],{stdio:['pipe','pipe','pipe']});
            const exited=new Promise(resolve=>holder.on('exit',resolve));
            try {
                await new Promise((resolve,reject)=>{holder.stdout.once('data',data=>data.toString().includes('holding')?resolve():reject(Error('barrier')));holder.once('error',reject);});
                assert.equal(run(binary,['manual',fixture]).trim(),'manualUnavailable');
            } finally { holder.stdin.end('release\n'); await exited; }
            assert.equal(run(binary,['manual',fixture]).trim(),'manualActivated');
        });
    } finally { fs.rmSync(directory,{recursive:true,force:true}); }
    assert.equal(failures,0,`${failures} second-review failures`);
}

async function thirdReviewChecks() {
    const directory = temporary(), source = name => fs.readFileSync(path.join(root, `Sources/CodexStatusPanel/${name}.swift`),'utf8');
    let failures = 0;
    const check = async (name, action) => { try { await action(); console.log(`PASS matrix ${name}`); }
        catch (error) { failures++; console.log(`FAIL matrix ${name}: ${error.message}`); } };
    const stateSource = source('OrcaNavigationState'), task = source('TaskProgress');
    let navigation = source('OrcaTaskNavigation')
        .replace('let permit: ManualPermit?', 'if mode == "async-old" { stamp("old-manual"); barrier("resume-old") }; let permit: ManualPermit?');
    // Observe receipt arrival at the production private-frame boundary; no state/protocol decisions replaced.
    navigation = navigation.replace('try wire.handle(frame, write: writeControl)',
        'if ["responded","notSent"].contains(frame["action"] as? String ?? "") { stamp("terminal-received") }; try wire.handle(frame, write: writeControl)');
    // Test-only entry into the production GUI recovery queue, without running app discovery/RPC.
    navigation = navigation.replace('    func invalidate() {', `
    func fixtureRetain(_ owner: OrcaNavigationOwner) {
        queue.async { self.recoveringOwners.append(owner); self.scheduleRecovery() }
    }
    func invalidate() {`);
    navigation = navigation.replace('let result = Self.perform(', 'let result = fixturePerformTrap(');
    const harness = `
func fixturePerformTrap(_ target:TaskProgressTarget,focus:Bool,allowHistoryRead:Bool,budget:OrcaNavigationBudget,owner:OrcaNavigationOwner,isCurrent:()->Bool)->OrcaNavigationResult { preconditionFailure("pending owner must block before app discovery") }
let fixtureRoot = URL(fileURLWithPath:CommandLine.arguments[2]), state = fixtureRoot.appendingPathComponent("state")
let mode = CommandLine.arguments[1]
func stamp(_ key:String) { try! Data().write(to:fixtureRoot.appendingPathComponent(key)) }
func barrier(_ key:String) {
    let end = ProcessInfo.processInfo.systemUptime + 8
    while !FileManager.default.fileExists(atPath:fixtureRoot.appendingPathComponent(key).path) && ProcessInfo.processInfo.systemUptime < end { _ = poll(nil,0,2) }
    precondition(FileManager.default.fileExists(atPath:fixtureRoot.appendingPathComponent(key).path),key)
}
func frame(_ lease:OrcaNavigationLease,_ action:String)->[String:Any] {
    ["_panelControl":2,"operation":lease.operation,"action":action,"atNanoseconds":"1"]
}
func wireFor(_ lease:OrcaNavigationLease,_ owner:OrcaNavigationOwner)->OrcaNavigationWire {
    OrcaNavigationWire(operation:lease.operation,budget:OrcaNavigationBudget(),owner:owner,lease:lease,mayMutate:true)
}
switch mode {
case "manual","hold-manual","async-old":
    let nav = OrcaTaskNavigator(); var outcome:String?
    nav.takeOverManually(stateDirectory:state,candidates:{ [{
        if mode == "hold-manual" { stamp("held"); barrier("release-gate") }
        stamp("activated-"+mode); return true
    }] }) { outcome=$0.outcome }
    while outcome == nil { RunLoop.current.run(until:Date().addingTimeInterval(0.005)) }
    print(outcome!)
case "writer","queued-writer","reply-writer","licensed-writer","notSent-writer","pending-writer","cancel-writer","cli-writer":
    let budget=OrcaNavigationBudget()
    if mode == "queued-writer" { stamp("queued");barrier("new-lease") }
    let lease=try OrcaNavigationLease(directory:state), owner=OrcaNavigationOwner()
    let req:[String:Any] = ["operation":lease.operation,"ownerProtocol":2,"probeDirectory":fixtureRoot.path,
        "probePhase":mode == "notSent-writer" ? "notSent" : (mode == "licensed-writer" ? "licensed" : (mode == "writer" || mode == "queued-writer" ? "before" : "after"))]
    let invocationStart=ProcessInfo.processInfo.systemUptime
    let cmd=NavigationCommand.run(executable:URL(fileURLWithPath:${JSON.stringify(process.execPath)}),
        arguments:[${JSON.stringify(__filename)},"--owner-probe"],input:try JSONSerialization.data(withJSONObject:req),
        timeout:["pending-writer","cancel-writer"].contains(mode) ? 0.6 : 5,
        wire:OrcaNavigationWire(operation:lease.operation,budget:budget,owner:owner,lease:lease,mayMutate:true),
        isCancelled:{ mode == "cancel-writer" && FileManager.default.fileExists(atPath:fixtureRoot.appendingPathComponent("terminal-received").path) })
    if mode == "cli-writer" {
        precondition(ProcessInfo.processInfo.systemUptime-invocationStart < 3.5)
        precondition(cmd.failure == "terminalPending" && owner.hasPendingTerminal)
        let result=owner.pendingResult!;precondition(result.mutationUncertain == true)
        print(result.outcome);exit(OrcaNavigationDiagnosticPolicy.exitCode(result.outcome))
    }
    if mode == "pending-writer" || mode == "cancel-writer" {
        precondition(cmd.failure == "terminalPending" && owner.hasPendingTerminal)
        precondition(OrcaNavigationDiagnosticPolicy.exitCode("terminalPending") == 1)
        let result=owner.pendingResult!; precondition(result.mutationUncertain == true)
        let nav=OrcaTaskNavigator();nav.fixtureRetain(owner)
        let target=TaskProgressTarget(threadID:"00000000-0000-4000-8000-000000000001",client:.orca,workingDirectory:"/fixture",rolloutPath:"")
        var blocked=false
        nav.open(target) { result in precondition(result.outcome == "terminalPending");blocked=true }
        while !blocked {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        stamp("foreground-finished");barrier("resume-owner")
        var tick=false
        DispatchQueue.main.async { tick=true }
        let end=ProcessInfo.processInfo.systemUptime+3
        while owner.hasPendingTerminal && ProcessInfo.processInfo.systemUptime<end {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        precondition(tick && !owner.hasPendingTerminal)
        var cleaned=false;nav.cancelAndWait { result in precondition(result.outcome == "responded");cleaned=true }
        while !cleaned {RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
    }
    let childResult=(try? JSONDecoder().decode(OrcaNavigationResult.self,from:Data(contentsOf:fixtureRoot.appendingPathComponent("result")))) ?? OrcaNavigationResult.fromCommand(cmd,mayMutate:true)
    print(owner.reconcileTerminal(childResult).outcome)
case "holder":
    let lease=try OrcaNavigationLease(directory:state,exclusiveOperation:false)
    try lease.withStateLock { stamp("held");barrier("release-gate") }
case "probe":
    do { let lease=try OrcaNavigationLease(directory:state);print(try lease.prepare(),try lease.record()!.phase) }
    catch OrcaNavigationLease.Failure.busy {print("busy")}
case "notSent","crash-before","crash-after","duplicates","merge-response-first","merge-manual-first","io-failure","conflict","replay":
    let lease=try OrcaNavigationLease(directory:state),owner=OrcaNavigationOwner(),wire=wireFor(lease,owner)
    if mode == "replay" {
        let click=ProcessInfo.processInfo.systemUptime,token=UUID().uuidString
        let a=try lease.revokeBeforeManual(clickUptime:click,token:token)
        let before=try Data(contentsOf:state.appendingPathComponent("operation.lock"))
        let b=try lease.revokeBeforeManual(clickUptime:click,token:token)
        let after=try Data(contentsOf:state.appendingPathComponent("operation.lock"));precondition(a==b && before == after)
        do { _=try lease.revokeBeforeManual(clickUptime:click);preconditionFailure() } catch OrcaNavigationLease.Failure.superseded {}
        print("replay-passed");break
    }
    try wire.handle(frame(lease,"dispatch")) { _ in }
    if mode == "crash-before" { try owner.receiveTerminal("responded",lease:lease);stamp("received");barrier("never") }
    if mode == "crash-after" {
        try wire.handle(frame(lease,"responded")) { _ in stamp("committed-before-ack");barrier("never") };break
    }
    if mode == "notSent" { stamp("ready");barrier("send-terminal");try wire.handle(frame(lease,"notSent")) { _ in };stamp("terminal-received");barrier("resume-owner");_ = try owner.commitTerminal();precondition(!owner.hasPendingTerminal);print(try lease.prepare());break }
    if mode == "conflict" {
        try owner.receiveTerminal("responded",lease:lease)
        do {try owner.receiveTerminal("notSent",lease:lease);preconditionFailure()} catch {}
        do {_ = try owner.commitTerminal();preconditionFailure()} catch {}
        let phase=try lease.record()!.phase;precondition(owner.hasPendingTerminal && phase == "dispatchUnknown")
        print("conflict-preserved");break
    }
    if mode == "io-failure" {
        let mirror=state.appendingPathComponent("pending.json"), saved=try Data(contentsOf:mirror)
        try FileManager.default.removeItem(at:mirror);try FileManager.default.createSymbolicLink(atPath:mirror.path,withDestinationPath:"/synthetic-missing")
        try wire.handle(frame(lease,"responded")) { _ in preconditionFailure("must not ACK") }
        precondition(owner.hasPendingTerminal)
        for _ in 0..<3 {_ = try? owner.commitTerminal()}
        precondition(owner.hasPendingTerminal)
        try FileManager.default.removeItem(at:mirror);try saved.write(to:mirror);try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:mirror.path)
        _ = try owner.commitTerminal();let admitted=try lease.prepare();precondition(!owner.hasPendingTerminal && admitted);print("recovered");break
    }
    if mode == "duplicates" {
        try wire.handle(frame(lease,"responded")) { _ in }
        try wire.handle(frame(lease,"responded")) { _ in }
        let old=lease.operation
        _=try lease.revokeBeforeManual(clickUptime:ProcessInfo.processInfo.systemUptime)
        let h=try FileHandle(forWritingTo:state.appendingPathComponent("operation.lock"))
        let newer=OrcaNavigationLease.Record(version:3,operation:UUID().uuidString,phase:"dispatchUnknown",takeover:try lease.record()!.takeover)
        let bytes=try JSONEncoder().encode(newer);try h.truncate(atOffset:0);try h.write(contentsOf:bytes);try h.synchronize();try h.close()
        do {try lease.markResponded();preconditionFailure()}catch{}
        let retained=try Data(contentsOf:state.appendingPathComponent("operation.lock"));precondition(retained == bytes)
        precondition(old != newer.operation);print("duplicates-safe");break
    }
    if mode == "merge-response-first" {try wire.handle(frame(lease,"responded")) { _ in }}
    let click=ProcessInfo.processInfo.systemUptime
    let manual=try OrcaNavigationLease(directory:state,exclusiveOperation:false)
    let gen=try manual.revokeBeforeManual(clickUptime:click)
    if mode == "merge-manual-first" {try wire.handle(frame(lease,"responded")) { _ in }}
    let final=try lease.record()!;precondition(final.phase=="responded" && final.takeover?.generation==gen && final.takeover?.uptime==click)
    print("merged")
default:exit(2)
}
`;
    try {
        const swift=path.join(directory,'probe.swift'),binary=path.join(directory,'probe');
        fs.writeFileSync(swift,stateSource+navigation+task.slice(task.indexOf('enum CodexTaskClient'),task.indexOf('struct TaskProgressItem'))+harness);
        run('/usr/bin/swiftc',['-swift-version','5','-module-cache-path',path.join(directory,'cache'),swift,'-o',binary]);
        const waitFile=async(p,k)=>{const end=Date.now()+5000;while(!fs.existsSync(path.join(p,k))){assert(Date.now()<end,'barrier '+k);await new Promise(r=>setTimeout(r,3));}};
        const mark=(p,k)=>fs.writeFileSync(path.join(p,k),'');
        const make=n=>{const p=path.join(directory,n);fs.mkdirSync(p,{mode:0o700});return p;};
        const active=[];
        const start=(m,p)=>{const child=spawn(binary,[m,p],{stdio:['ignore','pipe','pipe']});let out='',err='';child.stdout.on('data',x=>out+=x);child.stderr.on('data',x=>err+=x);
            child.done=new Promise((resolve,reject)=>{child.on('error',reject);child.on('exit',(code,signal)=>resolve({code,signal,out,err}));});active.push(child);return child;};
        const finish=async child=>{const r=await Promise.race([child.done,new Promise((_,rej)=>{const t=setTimeout(()=>rej(Error('child timeout')),6000);t.unref();})]);assert.equal(r.code,0,r.err);return r.out.trim();};
        const next=p=>{mark(p,'release');mark(p,'release-response');assert.equal(run(binary,['writer',p]).trim(),'responded');assert.equal(JSON.parse(fs.readFileSync(path.join(p,'result'))).targetWrites,1);};
        try {
            await check('1 reverse manual persistence keeps latest cutoff and denies queued A',async()=>{
                const p=make('ordered'),old=start('async-old',p);await waitFile(p,'old-manual');
                const a=start('queued-writer',p);await waitFile(p,'queued');assert.equal(run(binary,['manual',p]).trim(),'manualActivated');
                const latest=fs.readFileSync(path.join(p,'state/operation.lock'),'utf8');mark(p,'resume-old');assert.equal(await finish(old),'superseded');assert(!fs.existsSync(path.join(p,'activated-async-old')));assert.equal(fs.readFileSync(path.join(p,'state/operation.lock'),'utf8'),latest);
                mark(p,'new-lease');await waitFile(p,'ready');mark(p,'release');mark(p,'release-response');await finish(a);assert.equal(JSON.parse(fs.readFileSync(path.join(p,'result'))).targetWrites,0);next(p);
                assert.equal(run(binary,['replay',make('replay')]).trim(),'replay-passed');
            });
            await check('2 existing lease revoked before permit',async()=>{const p=make('existing'),a=start('writer',p);await waitFile(p,'ready');assert.equal(run(binary,['manual',p]).trim(),'manualActivated');mark(p,'release');mark(p,'release-response');await finish(a);assert.equal(JSON.parse(fs.readFileSync(path.join(p,'result'))).targetWrites,0);next(p);});
            // The exact post-permit/pre-socket pause is asserted separately by a child fixture below.
            await check('3 already licensed before actual socket write remains possible and unknown',async()=>{const p=make('licensed'),a=start('licensed-writer',p);await waitFile(p,'licensed');assert(!fs.existsSync(path.join(p,'written')));assert.equal(run(binary,['manual',p]).trim(),'manualActivated');assert.equal(JSON.parse(fs.readFileSync(path.join(p,'state/operation.lock'))).phase,'dispatchUnknown');mark(p,'release-write');await waitFile(p,'written');mark(p,'release-response');assert.equal(await finish(a),'responded');assert.equal(JSON.parse(fs.readFileSync(path.join(p,'result'))).targetWrites,1);});
            await check('4 reliable responded survives manual gate contention',async()=>{const p=make('response'),a=start('reply-writer',p);await waitFile(p,'written');const m=start('hold-manual',p);await waitFile(p,'held');mark(p,'release-response');await waitFile(p,'terminal-received');assert.equal(JSON.parse(fs.readFileSync(path.join(p,'state/operation.lock'))).phase,'dispatchUnknown');mark(p,'release-gate');assert.equal(await finish(m),'manualActivated');assert.equal(await finish(a),'responded');assert.equal(run(binary,['probe',p]).trim(),'true responded');assert.equal(JSON.parse(fs.readFileSync(path.join(p,'result'))).targetWrites,1);});
            await check('5 pinned transport callback notSent survives contention with zero target frames',async()=>{const p=make('notSent'),a=start('notSent-writer',p);await waitFile(p,'proof-ready');const h=start('holder',p);await waitFile(p,'held');mark(p,'release-proof');await waitFile(p,'terminal-received');assert.equal(JSON.parse(fs.readFileSync(path.join(p,'state/operation.lock'))).phase,'dispatchUnknown');mark(p,'release-gate');await finish(h);assert.equal(await finish(a),'timedOut');assert.equal(run(binary,['probe',p]).trim(),'true notSent');assert.equal(JSON.parse(fs.readFileSync(path.join(p,'result'))).targetWrites,0);next(p);});
            await check('6 both response/manual lock orders merge latest fields',async()=>{for(const mode of ['merge-response-first','merge-manual-first'])assert.equal(run(binary,[mode,make(mode)]).trim(),'merged');});
            await check('7 duplicate terminal idempotent and old A cannot overwrite B',async()=>{assert.equal(run(binary,['duplicates',make('duplicates')]).trim(),'duplicates-safe');assert.equal(run(binary,['conflict',make('conflict')]).trim(),'conflict-preserved');});
            await check('8 short lock holder crash releases pending commit',async()=>{const p=make('holder-crash'),a=start('reply-writer',p);await waitFile(p,'written');const h=start('holder',p);await waitFile(p,'held');mark(p,'release-response');await waitFile(p,'terminal-received');h.kill('SIGKILL');await h.done;assert.equal(await finish(a),'responded');assert.equal(run(binary,['probe',p]).trim(),'true responded');});
            await check('9 owner crash before commit vs after sync before ACK',async()=>{for(const mode of ['crash-before','crash-after']){const p=make(mode),a=start(mode,p);await waitFile(p,mode==='crash-before'?'received':'committed-before-ack');a.kill('SIGKILL');await a.done;assert.equal(run(binary,['probe',p]).trim(),mode==='crash-before'?'false dispatchUnknown':'true responded');}});
            await check('10 bounded foreground then live GUI owner recovers; IO error retains receipt',async()=>{
                for (const mode of ['pending-writer','cancel-writer']) {const p=make(mode),a=start(mode,p);await waitFile(p,'written');const h=start('holder',p);await waitFile(p,'held');mark(p,'release-response');await waitFile(p,'terminal-received');await waitFile(p,'foreground-finished');assert.equal(run(binary,['probe',p]).trim(),'busy');mark(p,'release-gate');await finish(h);mark(p,'resume-owner');assert.equal(await finish(a),'responded');assert.equal(run(binary,['probe',p]).trim(),'true responded');}
                const p=make('cli-pending'),a=start('cli-writer',p);await waitFile(p,'written');const h=start('holder',p);await waitFile(p,'held');mark(p,'release-response');await waitFile(p,'terminal-received');
                const r=await a.done;assert.equal(r.code,1,r.err);assert.equal(r.out.trim(),'terminalPending');mark(p,'release-gate');await finish(h);assert.equal(run(binary,['probe',p]).trim(),'false dispatchUnknown');
                assert.equal(run(binary,['io-failure',make('io-failure')]).trim(),'recovered');
            });
        } finally {for(const child of active)if(child.exitCode==null&&child.signalCode==null)child.kill('SIGKILL');await Promise.allSettled(active.map(c=>c.done));}
    } finally {fs.rmSync(directory,{recursive:true,force:true});}
    assert.equal(failures,0,`${failures} matrix failures`);
}

async function main() {
    if (process.argv.includes('--third-review')) { await thirdReviewChecks(); return; }
    if (process.argv.includes('--second-review')) { await secondReviewChecks(); return; }
    if (process.argv.includes('--review-failures')) {
        let failed = 0;
        const regression = async (name, test) => {
            try { await test(); console.log(`PASS review ${name}`); }
            catch (error) { failed++; console.log(`FAIL review ${name}: ${error.message}`); }
        };
        for (const reason of ['ownerExited', 'manualTakeover']) {
            await regression(reason + ' denies first dispatch', async () => {
                const directory = temporary();
                try {
                    const f = fixture();
                    const result = await focus(f, directory, { owner: {
                        authorizeDispatch() { throw Object.assign(Error(reason), { outcome: 'cancelled' }); },
                        notSent() {}, responded() {},
                    } });
                    assert.equal(result.requestSent, false);
                } finally { fs.rmSync(directory, { recursive: true }); }
            });
        }
        await regression('crossing only absolute read deadline cannot write', async () => {
            const directory = temporary();
            try {
                let now = 11999;
                const budget = new Budget(20000, 12000, () => 0); budget.now = () => now;
                const pending = new PendingRecord(directory, randomUUID()), persist = pending.dispatch.bind(pending);
                pending.dispatch = () => { persist(); now = 12001; };
                const result = await focus(fixture(), directory, { budget, pending });
                assert.equal(result.requestSent, false);
                assert.equal(result.mutationUncertain, false);
            } finally { fs.rmSync(directory, { recursive: true }); }
        });
        await regression('late completion does not open an application modal', async () => {
            const source = fs.readFileSync(path.join(root, 'Sources/CodexStatusPanel/AppDelegate.swift'), 'utf8');
            const callback = source.slice(source.indexOf('taskWindowNavigator.onOrcaNavigation ='), source.indexOf('quotaView.onWindowDragCompleted'));
            assert(!callback.includes('runModal()'));
        });
        await regression('missing unknown record and FIFO never reopen or block the gate', async () => {
            const directory = temporary();
            try {
                const stateSource = fs.readFileSync(path.join(root, 'Sources/CodexStatusPanel/OrcaNavigationState.swift'), 'utf8');
                const navigation = fs.readFileSync(path.join(root, 'Sources/CodexStatusPanel/OrcaTaskNavigation.swift'), 'utf8');
                const task = fs.readFileSync(path.join(root, 'Sources/CodexStatusPanel/TaskProgress.swift'), 'utf8');
                const persist = stateSource.includes('func markUnknown(') ? 'try lease.markUnknown()' : `
try JSONEncoder().encode(OrcaNavigationLease.Record(version:1, operation:lease.operation, phase:"dispatchUnknown"))
    .write(to: fixture.appendingPathComponent("pending.json"))
try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:fixture.appendingPathComponent("pending.json").path)`;
                const source = path.join(directory, 'main.swift'), binary = path.join(directory, 'probe');
                fs.writeFileSync(source, stateSource + navigation + task.slice(task.indexOf('enum CodexTaskClient'), task.indexOf('struct TaskProgressItem')) + `
let fixture = URL(fileURLWithPath:CommandLine.arguments[1])
let lease = try OrcaNavigationLease(directory:fixture)
if CommandLine.arguments[2] == "missing" {
    ${persist}
    try FileManager.default.removeItem(at:fixture.appendingPathComponent("pending.json"))
} else {
    try FileManager.default.removeItem(at:fixture.appendingPathComponent("pending.json"))
    precondition(mkfifo(fixture.appendingPathComponent("pending.json").path, 0o600) == 0)
}
do { print(try lease.prepare() ? "ready" : "blocked") } catch { print("blocked") }
`);
                run('/usr/bin/swiftc', ['-swift-version', '5', '-module-cache-path', path.join(directory,'cache'), source, '-o', binary]);
                const missing = spawnSync(binary, [path.join(directory, 'missing'), 'missing'], { encoding: 'utf8', timeout: 2000 });
                const fifo = spawnSync(binary, [path.join(directory, 'fifo'), 'fifo'], { encoding: 'utf8', timeout: 2000 });
                assert.equal(missing.stdout.trim(), 'blocked', 'missing pending record reopened gate');
                assert.equal(fifo.status, 0, 'FIFO blocked the owner thread');
            } finally { fs.rmSync(directory, { recursive: true }); }
        });
        console.log(`review-regressions: ${failed} failing regressions`);
        process.exitCode = failed ? 1 : 0;
        return;
    }
    if (process.argv[2] === '--entry-fixture') {
        // Execute the real companion entry/ABI/owner/budget/response wrappers, stubbing only RuntimeClient
        // discovery and reads. The installed transport below still serializes and matches synthetic frames.
        const Module = require('node:module'), originalLoad = Module._load, f = fixture();
        class RuntimeClient {
            async getCliStatus() { return { ok:true, result:{target:{kind:'local'},app:{running:true,pid:42},runtime:{
                reachable:true,runtimeId:status.runtimeId,capabilities:['runtime-source-fence.v1','session-tabs.authoritative-inventory.v1'] } } }; }
            async call(method,params,options) {
                if (method === 'session.tabs.activate') return transportFixture().call(options.requestSelection);
                return { ok:true, result:await f.call(method,params,options), _meta:{runtimeId:status.runtimeId} };
            }
        }
        Module._load = function(name,...args) {
            return name === path.join(clientDirectory,'client.js') ? { RuntimeClient } : originalLoad.call(this,name,...args);
        };
        process.argv[2] = '/Applications/Orca.app'; process.env.CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT = '1';
        const state = navigationState();
        try { await bridge.main(state); } catch (error) { process.stdout.write(JSON.stringify(failureResult(error,state)) + '\n'); }
        finally { Module._load = originalLoad; }
        return;
    }
    if (process.argv[2] === '--owner-probe') {
        const req = JSON.parse(bridge.readLineSync());
        const owner = new bridge.OwnerChannel(req), budget = new Budget(), state = navigationState();
        const directory = req.probeDirectory, phase = req.probePhase;
        const watchdog = setTimeout(() => process.exit(88), 5000);
        const signal = name => fs.writeFileSync(path.join(directory, name), 'reached');
        const wait = async name => { while (!fs.existsSync(path.join(directory, name))) await new Promise(resolve => setTimeout(resolve, 5)); };
        const transport = transportFixture({ afterWrite(socket, frame) {
            signal('written');
            wait('release-response').then(() => socket.emit('data', JSON.stringify({ id:frame.id, ok:true, result:{},
                _meta:{runtimeId:status.runtimeId} }) + '\n'));
        } });
        let result;
        try {
            budget.tighten(owner.request('clock'));
            signal('ready');
            if (phase === 'before') await wait('release');
            const f = fixture(), original = f.call;
            const resolved = await navigate(request, f.call);
            f.call = async (m,p,o) => {
                if (m !== 'session.tabs.activate') return original(m,p,o);
                if (phase === 'licensed' || phase === 'notSent') {
                    const dispatch=o.requestSelection.onDispatch;
                    o.requestSelection.onDispatch=()=>{
                        dispatch(); signal(phase === 'licensed' ? 'licensed' : 'proof-ready');
                        const end=Date.now()+4000, release=phase === 'licensed' ? 'release-write' : 'release-proof';
                        while(!fs.existsSync(path.join(directory,release))) {
                            assert(Date.now()<end,'callback fixture barrier');
                            Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,5);
                        }
                        // Still inside the pinned transport's callback: no target socket.write is possible.
                        if (phase === 'notSent') { owner.notSent(); throw new bridge.NavigationError('timedOut'); }
                    };
                }
                return (await transport.call(o.requestSelection, 1000)).result;
            };
            result = await navigate({ ...request, action:'focus', expected:resolved.target, expectedRuntimeID:status.runtimeId },
                f.call, { state, owner, budget, selectionABI:true });
        } catch (error) { result = failureResult(error,state); }
        fs.writeFileSync(path.join(directory, 'result'), JSON.stringify({ ...result,
            targetWrites:transport.writes.filter(frame => frame.method === 'session.tabs.activate').length }));
        clearTimeout(watchdog);
        return;
    }
    if (process.argv[2] === '--record-dispatch') {
        try { new PendingRecord(process.argv[3], process.argv[4]).dispatch(); process.stdout.write('admitted'); }
        catch { process.stdout.write('blocked'); } return;
    }
    if (process.argv[2] === '--helper-fixture') {
        const req = JSON.parse(bridge.readLineSync()), state = navigationState(), f = fixture();
        const owner = new bridge.OwnerChannel(req), budget = new Budget();
        budget.tighten(owner.request('clock'));
        if (req.fixtureMode === 'read-timeout' || (req.fixtureMode === 'focus-read-timeout' && req.action === 'focus')) {
            process.stdout.write(JSON.stringify(failureResult({ outcome: 'timedOut' }, state))); return;
        }
        const call = async (m, p, o) => {
            if (!m.endsWith('.activate')) return f.call(m, p, o);
            const selection = { ...o.requestSelection, onDispatch() {
                o.requestSelection.onDispatch();
                if (req.fixtureMode === 'crash-before-write') process.exit(17);
            } };
            const transport = transportFixture({ afterWrite(socket, frame) {
                if (req.fixtureMode === 'crash-after-write') process.exit(18);
                setImmediate(() => socket.emit('data', JSON.stringify({ id: frame.id, ok: true,
                    result: {}, _meta: { runtimeId: status.runtimeId } }) + '\n'));
            } });
            return (await transport.call(selection)).result;
        };
        try {
            const r = await navigate(req, call, { state, selectionABI: true,
                owner, budget });
            process.stdout.write(JSON.stringify({ ...r, runtimeID: status.runtimeId, appPID: 42 }));
        } catch (e) { process.stdout.write(JSON.stringify(failureResult(e, state))); } return;
    }
    let count = 0;
    async function check(name, test) { await test(); count++; console.log(`PASS ${name}`); }
    async function isolated(test) { const directory = temporary(); try { await test(directory); } finally { fs.rmSync(directory, { recursive: true }); } }
    await check('ABI admission rejects unknown clients before target dispatch', async () => {
        assert(bridge.supportsSelectionABI(clientDirectory)); assert(!bridge.supportsSelectionABI('/synthetic/missing'));
        const f = fixture(); await assert.rejects(navigate({ ...request, action: 'focus' }, f.call), e => e.outcome === 'incompatibleClient');
        assert.equal(f.calls.length, 0);
    });
    await check('input experiment consent and exact runtime identity', async () => {
        assert.throws(() => bridge.validateRequest({ ...request, threadID: '--shell' }));
        assert.throws(() => bridge.validateRequest({ ...request, workingDirectory: 'relative' }));
        for (const change of [{ experimentalNavigation: false }, { allowHistoryRead: false }]) {
            const f = fixture(); await assert.rejects(navigate({ ...request, ...change }, f.call)); assert.equal(f.calls.length, 0);
        }
        const local = { ok: true, result: { target: { kind: 'local' }, app: { running: true, pid: 42 }, runtime: {
            reachable: true, runtimeId: status.runtimeId, capabilities: ['runtime-source-fence.v1', 'session-tabs.authoritative-inventory.v1'] } } };
        assert.equal(bridge.validateRuntimeStatus(local, 42), status.runtimeId); assert.throws(() => bridge.validateRuntimeStatus(local, 43));
        local.result.runtime.capabilities = []; assert.throws(() => bridge.validateRuntimeStatus(local, 42));
    });
    await check('unique existing chat and bounded history; malformed closed remote and ambiguous reject', async () => {
        const b = fixture();
        for (const options of [{ wrongThread: true }, { truncated: true }, { tabs: [] }, { rows: [null] },
            { places: [b.place, b.place] }, { tabs: [b.tab, b.tab] }, { rows: [{ ...b.place, hostId: 'remote' }] },
            { rows: [{ ...b.place, worktreeId: 'other' }] }, { places: [{ ...b.place, paneKey: '' }] },
            { rows: Array.from({ length: 9 }, (_, n) => ({ ...b.place, orcaSessionId: `candidate_${n}` })) }]) {
            const f = fixture(options); await assert.rejects(navigate(request, f.call)); assert(!f.calls.some(([m]) => m.endsWith('.activate')));
        }
        const f = fixture(); assert.equal((await navigate({ ...request, orcaSessionID: sessionID }, f.call)).target.orcaSessionID, sessionID);
        assert(!f.calls.some(([m]) => m === 'agent.list'));
    });
    await check('one host request; trustworthy response is UI unconfirmed; no inventory ACK', () => isolated(async directory => {
        const f = fixture(), r = await focus(f, directory); assert.equal(r.outcome, 'responded'); assert(!r.mutationUncertain);
        assert.equal(r.verification, 'host-rpc-response;ui-unconfirmed'); assert.equal(f.calls.filter(([m]) => m.endsWith('.activate')).length, 1);
        assert.equal(f.calls.at(-1)[0], 'session.tabs.activate'); assert.equal(JSON.parse(fs.readFileSync(path.join(directory, 'pending.json'))).phase, 'responded');
    }));
    await check('runtime host window and epoch rechecked on the sending socket', async () => {
        for (const change of [{ rendererGraphEpoch: 2 }, { authoritativeWindowId: 2 }, { desktopWindowStatus: 'unavailable' },
            { graphStatus: 'recovering' }, { runtimeId: 'other' }]) await isolated(async directory => {
            const r = await focus(fixture({ selectedStatus: { ...status, ...change } }), directory);
            assert(!r.requestSent); assert(!fs.existsSync(path.join(directory, 'pending.json')));
        });
        await isolated(async directory => {
            const f = fixture(), resolved = await navigate(request, f.call);
            await assert.rejects(navigate({ ...request, action: 'focus', expected: { ...resolved.target, tabId: 'stale' } }, f.call,
                { selectionABI: true, owner: fixtureOwner(new PendingRecord(directory, randomUUID())) }), e => e.outcome === 'targetChanged');
        });
    });
    await check('ignored callbacks receive invalid placeholder; no marker', () => isolated(async directory => {
        const r = await focus(fixture({ ignoreCallbacks: true }), directory); assert.equal(r.outcome, 'incompatibleClient');
        assert(!r.requestSent); assert(!fs.existsSync(path.join(directory, 'pending.json')));
    }));
    await check('installed transport order and serialization or disk failure before socket write', async () => {
        const f = transportFixture(); await f.call({ paramsForStatus() { f.order.push('params'); return { tabId: 'fixture-tab' }; },
            onDispatch() { f.order.push('record'); } });
        assert.deepEqual(f.order, ['write:status.get', 'params', 'record', 'write:session.tabs.activate']);
        const failed = transportFixture(); await assert.rejects(failed.call({ paramsForStatus: () => ({ tabId: 'fixture-tab' }),
            onDispatch() { throw Error('synthetic disk failure'); } })); assert.equal(failed.writes.length, 1);
        let sent = false; const oversized = transportFixture({ maxBytes: 320 });
        await assert.rejects(oversized.call({ paramsForStatus: () => ({ tabId: 'x'.repeat(1000) }), onDispatch() { sent = true; } }));
        assert(!sent); assert.equal(oversized.writes.length, 1);
    });
    await check('renderer later than 200ms and different workspace cannot become a false UI ACK', async () => {
        for (const matches of [true, false]) {
            let selected = false, finish; const rendered = new Promise(resolve => finish = resolve);
            const f = transportFixture({ afterWrite(socket, frame) {
                setTimeout(() => { selected = matches; finish(); }, 230);
                setImmediate(() => socket.emit('data', JSON.stringify({ id: frame.id, ok: true, result: {}, _meta: { runtimeId: status.runtimeId } }) + '\n'));
            } });
            await f.call({ paramsForStatus: () => ({ tabId: 'fixture-tab', navigation: 'host' }) }); assert(!selected);
            await rendered; assert.equal(selected, matches); assert.equal(f.writes.length, 2);
        }
    });
    await check('read timeout unsent; dropped socket late execution and error after dispatch stay unknown', async () => {
        let dispatched = false; const before = transportFixture({ holdStatus: true });
        await assert.rejects(before.call({ onDispatch() { dispatched = true; } }, 20), e => e.data?.requestSent === false); assert(!dispatched);
        await isolated(async directory => {
            const pending = new PendingRecord(directory, randomUUID()); let applied = false, done;
            const late = new Promise(resolve => done = resolve);
            const f = transportFixture({ afterWrite(socket) { socket.destroy(); setTimeout(() => { applied = true; done(); }, 30); } });
            await assert.rejects(f.call({ paramsForStatus: () => ({ tabId: 'fixture-tab' }), onDispatch: () => pending.dispatch() }));
            assert.equal(pending.read().phase, 'dispatchUnknown'); await late; assert(applied); assert.equal(pending.read().phase, 'dispatchUnknown');
        });
        for (const e of [{ code: 'runtime_timeout', data: { requestSent: false } }, { code: 'server_error', response: { ok: false } }]) {
            await isolated(async directory => { const r = await focus(fixture({ afterDispatch() { throw e; } }), directory);
                assert(r.mutationUncertain); assert.equal(JSON.parse(fs.readFileSync(path.join(directory, 'pending.json'))).phase, 'dispatchUnknown'); });
        }
    });
    await check('single monotonic budget including synchronous write-boundary expiry', async () => {
        let now = 0; const b = new Budget(20000, 12000, () => now); now = 11900; assert.equal(b.remaining(), 100);
        now = 12001; assert.throws(() => b.remaining()); assert.equal(b.remaining(true), 5999); now = 18000; assert.throws(() => b.remaining(true));
        await isolated(async directory => {
            now = 0; const budget = new Budget(20000, 12000, () => now), f = fixture(), call = f.call;
            f.call = (m, p, o) => { if (m.endsWith('.activate')) now = 18001; return call(m, p, o); };
            const r = await focus(f, directory, { budget }); assert.equal(r.outcome, 'timedOut'); assert(!r.requestSent);
            assert(!fs.existsSync(path.join(directory, 'pending.json')));
        });
    });
    await check('cross-process exclusive dispatch; restart and A unknown block B', () => isolated(async directory => {
        const child = () => new Promise(resolve => {
            const c = spawn(process.execPath, [__filename, '--record-dispatch', directory, randomUUID()]); let output = '';
            c.stdout.on('data', data => output += data); c.on('close', code => { assert.equal(code, 0); resolve(output); });
        });
        assert.deepEqual((await Promise.all([child(), child()])).sort(), ['admitted', 'blocked']);
        const f = fixture(), r = await focus(f, directory); assert.equal(r.outcome, 'mutationPending');
        assert(!f.calls.some(([m]) => m.endsWith('.activate'))); assert.equal(await child(), 'blocked');
    }));
    await check('corrupt persistent record fails closed and remains intact', () => isolated(async directory => {
        const p = new PendingRecord(directory, randomUUID()); assert.equal(p.read(), null);
        fs.writeFileSync(p.file, '{broken', { mode: 0o600 }); assert.throws(() => p.check());
        assert.equal((await focus(fixture(), directory)).outcome, 'stateUnavailable'); assert.equal(fs.readFileSync(p.file, 'utf8'), '{broken');
    }));
    await check('old response cannot update another operation; write-record failure never writes a target', async () => {
        await isolated(async directory => {
            const old = new PendingRecord(directory, randomUUID()), current = new PendingRecord(directory, randomUUID());
            current.dispatch(); assert.throws(() => old.responded()); assert.equal(current.read().operation, current.operation);
        });
        await isolated(async directory => {
            const childDirectory = path.join(directory, 'removed'); fs.mkdirSync(childDirectory, { mode: 0o700 });
            const pending = new PendingRecord(childDirectory, randomUUID()); fs.rmdirSync(childDirectory);
            const f = transportFixture();
            await assert.rejects(f.call({ paramsForStatus: () => ({ tabId: 'fixture-tab' }), onDispatch: () => pending.dispatch() }));
            assert.equal(f.writes.length, 1);
        });
    });
    await check('slow synchronous write-before record cannot send a frame after the deadline', () => isolated(async directory => {
        let now = 0;
        const budget = new Budget(20000, 12000, () => now), pending = new PendingRecord(directory, randomUUID());
        const persist = pending.dispatch.bind(pending);
        pending.dispatch = () => { persist(); now = 6500; };
        const f = fixture(), read = f.call, transport = transportFixture();
        f.call = async (m, p, o) => m.endsWith('.activate') ? (await transport.call(o.requestSelection)).result : read(m, p, o);
        const r = await focus(f, directory, { budget, pending });
        assert.equal(r.outcome, 'timedOut'); assert(!r.mutationUncertain);
        assert.equal(transport.writes.length, 1); assert.equal(pending.read().phase, 'notSent');
    }));
    await check('unknown installed client is refused by the real helper entry before module load', () => isolated(async directory => {
        const app = path.join(directory, 'Mock.app'), resources = path.join(app, 'Contents/Resources');
        const client = path.join(resources, 'app.asar.unpacked/out/cli/runtime/client.js');
        fs.mkdirSync(path.dirname(client), { recursive: true });
        fs.writeFileSync(path.join(resources, 'orca-local-build.json'), JSON.stringify({ appId: 'com.stablyai.orca', platform: 'darwin' }));
        fs.writeFileSync(client, 'throw Error("PRIVATE_MODULE_MUST_NOT_LOAD")');
        const r = spawnSync(process.execPath, [path.join(root, 'Resources/orca-task-navigation.cjs'), app], {
            input: JSON.stringify({ ...request, action: 'focus', expectedAppPID: 42 }), encoding: 'utf8', timeout: 3000,
            env: { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' },
        });
        assert.equal(r.status, 1); assert.equal(r.stderr, '');
        assert.equal(JSON.parse(r.stdout).outcome, 'incompatibleClient'); assert(!r.stdout.includes('PRIVATE_MODULE'));
        assert(!JSON.parse(r.stdout).requestSent);
    }));
    await check('privacy sentinel and early helper refusal', async () => {
        assert(!JSON.stringify(failureResult({ code: sentinel, message: sentinel })).includes(sentinel));
        await isolated(async directory => assert(!JSON.stringify(await focus(fixture(), directory)).includes(sentinel)));
        for (const change of [{ experimentalNavigation: false }, { allowHistoryRead: false }]) {
            const r = spawnSync(process.execPath, [path.join(root, 'Resources/orca-task-navigation.cjs'), '/no-real-app'],
                { input: JSON.stringify({ ...request, ...change }), encoding: 'utf8', env: { CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT: '1' } });
            assert.equal(r.status, 1); assert.equal(r.stderr, ''); assert.equal(JSON.parse(r.stdout).requestSent, false);
        }
    });
    console.log(`orca-navigation: ${count}/${count} groups passed; installed transport and synthetic sockets only`);
    if (process.argv.includes('--review-regressions')) {
        const source = fs.readFileSync(path.join(root, 'Resources/orca-task-navigation.cjs'), 'utf8');
        assert(!source.includes("navigation: 'all'") && !source.includes('worktree.activate'));
        const appSource = fs.readFileSync(path.join(root,'Sources/CodexStatusPanel/AppDelegate.swift'),'utf8');
        const offer = appSource.slice(appSource.indexOf('private func offerOrcaNavigation'),appSource.indexOf('private func takeOverOrcaManually'));
        assert(offer.indexOf('invalidateOrcaNavigation()') < offer.indexOf('runModal()'));
        const callback = appSource.slice(appSource.indexOf('taskWindowNavigator.onOrcaNavigation ='),appSource.indexOf('quotaView.onWindowDragCompleted'));
        assert(!callback.includes('runModal()'));
        console.log('review-regressions: host-only, single mutation, invalid placeholder and UI-unconfirmed passed');
    }
    if (process.argv.includes('--swift-offline')) { runEntryOfflineChecks(); await runSwiftOfflineChecks(); }
}

async function runSwiftOfflineChecks() {
    const directory = temporary(), source = name => fs.readFileSync(path.join(root, `Sources/CodexStatusPanel/${name}.swift`), 'utf8');
    try {
        const task = source('TaskProgress');
        const harness = `
let fixtureRoot = URL(fileURLWithPath: CommandLine.arguments[1])
let mode = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "run"
if mode == "lock" {
    let lease = try OrcaNavigationLease(directory: fixtureRoot)
    print("locked"); fflush(stdout); _ = readLine(); withExtendedLifetime(lease) {}; exit(0)
}
if mode == "journal-crash" {
    let lease = try OrcaNavigationLease(directory:fixtureRoot)
    try lease.markUnknown()
    _ = kill(getpid(),SIGKILL); exit(99)
}
if mode == "owner-parent" {
    let state = fixtureRoot.appendingPathComponent("state")
    let lease = try OrcaNavigationLease(directory:state), owner = OrcaNavigationOwner(), budget = OrcaNavigationBudget()
    let probe: [String:Any] = ["operation":lease.operation, "ownerProtocol":2,
        "probeDirectory":fixtureRoot.path, "probePhase":CommandLine.arguments[3]]
    _ = NavigationCommand.run(executable:URL(fileURLWithPath:${JSON.stringify(process.execPath)}),
        arguments:[${JSON.stringify(__filename)}, "--owner-probe"], input:try JSONSerialization.data(withJSONObject:probe), timeout:5,
        wire:OrcaNavigationWire(operation:lease.operation, budget:budget, owner:owner, lease:lease, mayMutate:true))
    exit(0)
}
if mode == "probe" {
    do { let lease = try OrcaNavigationLease(directory: fixtureRoot); print(try lease.prepare() ? "ready" : "unknown") }
    catch OrcaNavigationLease.Failure.busy { print("busy") } catch { print("unavailable") }; exit(0)
}
var checks = 0
func check(_ name: String, _ value: Bool) { precondition(value, name); checks += 1 }
let input: [String: Any] = ["action":"resolve", "threadID":"${threadID}", "workingDirectory":"/fixture",
    "expectedAppPID":42, "experimentalNavigation":true, "allowHistoryRead":true]
func submit(_ name: String, _ fixtureMode: String = "normal") -> OrcaNavigationResult {
    var input = input; input["fixtureMode"] = fixtureMode
    let budget = OrcaNavigationBudget(), owner = OrcaNavigationOwner()
    return OrcaTaskNavigator.submit(input, focus: true, stateDirectory: fixtureRoot.appendingPathComponent(name), budget:budget, owner:owner) { request, cancellable, lease in
        let command = NavigationCommand.run(executable: URL(fileURLWithPath:${JSON.stringify(process.execPath)}),
            arguments:[${JSON.stringify(__filename)}, fixtureMode == "normal" ? "--entry-fixture" : "--helper-fixture"], input:try! JSONSerialization.data(withJSONObject:request), timeout:2,
            wire:OrcaNavigationWire(operation:request["operation"] as! String, budget:budget, owner:owner, lease:lease, mayMutate:!cancellable))
        return OrcaNavigationResult.fromCommand(command, mayMutate:!cancellable)
    }
}
let failed = submit("read", "read-timeout")
check("read failure does not lock", failed.requestSent == false && failed.mutationUncertain == false)
check("read retry admitted", submit("read").outcome == "responded")
let focusReadFailure = submit("focus-read", "focus-read-timeout")
check("second helper read timeout does not lock", focusReadFailure.requestSent == false && focusReadFailure.mutationUncertain == false)
check("second helper read failure allows later click", submit("focus-read").outcome == "responded")
for crash in ["crash-before-write", "crash-after-write"] {
    let result = submit(crash, crash)
    check("crash unknown", result.requestSent == true && result.mutationUncertain == true)
    check("restart blocks B", submit(crash).outcome == "mutationPending")
    var changedIdentity = input; changedIdentity["expectedAppPID"] = 43
    changedIdentity["expectedRuntimeID"] = "replacement-runtime"
    changedIdentity["threadID"] = "00000000-0000-4000-8000-000000000099"
    let b = OrcaTaskNavigator.submit(changedIdentity, focus:true, stateDirectory:fixtureRoot.appendingPathComponent(crash)) {
        _, _, _ in preconditionFailure("unknown A must block B before invoking any helper")
    }
    check("new PID runtime and target cannot bypass unknown", b.outcome == "mutationPending")
}
let response = submit("response")
check("response UI unconfirmed", response.outcome == "responded" && response.verification == "host-rpc-response;ui-unconfirmed")
check("reliable response permits later independent click", submit("response").outcome == "responded")
let terminalThenUnsent = submit("response", "focus-read-timeout")
check("prior terminal summary never turns a later unsent read failure into unknown", terminalThenUnsent.requestSent == false && terminalThenUnsent.mutationUncertain == false)
check("later unsent failure after response still permits retry", submit("response").outcome == "responded")
var invoked = 0
let cancelled = OrcaTaskNavigator.submit(input, focus:true, stateDirectory:fixtureRoot.appendingPathComponent("cancel"),
    isCurrent:{ false }) { _, _, _ in invoked += 1; return OrcaNavigationResult(outcome:"unavailable") }
check("generation guard", cancelled.outcome == "cancelled" && invoked == 0)
var current = true
let superseded = OrcaTaskNavigator.submit(input, focus:true, stateDirectory:fixtureRoot.appendingPathComponent("superseded"),
    isCurrent:{ current }) { _, _, _ in
    current = false; invoked += 1
    return OrcaNavigationResult(outcome:"resolved", target:OrcaNavigationResult.Target(threadID:"${threadID}",
        orcaSessionID:"${sessionID}", worktreeId:"fixture-worktree", tabId:"fixture-tab", paneKey:"fixture-pane",
        candidateCount:1, mapping:"provider-session-id"), runtimeID:"fixture-runtime")
}
check("generation rechecked after resolve", superseded.outcome == "cancelled" && invoked == 1)
let expired = OrcaTaskNavigator.submit(input, focus:true, stateDirectory:fixtureRoot.appendingPathComponent("expired"),
    budget:OrcaNavigationBudget(start:ProcessInfo.processInfo.systemUptime - 13)) { _, _, _ in preconditionFailure("expired helper") }
check("queue delay budget", expired.outcome == "timedOut")
// The durable lock remains authoritative when mirrors disappear; replacement and malicious types fail closed.
func stateProbe(_ name: String, mutate: (URL, OrcaNavigationLease) throws -> Void) throws {
    let directory = fixtureRoot.appendingPathComponent(name)
    let lease = try OrcaNavigationLease(directory:directory)
    try lease.markUnknown()
    try mutate(directory,lease)
    do { check(name, try !lease.prepare()) } catch { check(name, true) }
}
try stateProbe("missing-mirror") { directory,_ in try FileManager.default.removeItem(at:directory.appendingPathComponent("pending.json")) }
try stateProbe("fifo-mirror") { directory,_ in
    try FileManager.default.removeItem(at:directory.appendingPathComponent("pending.json"))
    precondition(mkfifo(directory.appendingPathComponent("pending.json").path,0o600) == 0)
}
try stateProbe("symlink-mirror") { directory,_ in
    try FileManager.default.removeItem(at:directory.appendingPathComponent("pending.json"))
    try FileManager.default.createSymbolicLink(atPath:directory.appendingPathComponent("pending.json").path,withDestinationPath:"operation.lock")
}
try stateProbe("missing-lock") { directory,_ in try FileManager.default.removeItem(at:directory.appendingPathComponent("operation.lock")) }
try stateProbe("replaced-directory") { directory,_ in
    try FileManager.default.moveItem(at:directory,to:directory.appendingPathExtension("old"))
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
}
let notSentLease = try OrcaNavigationLease(directory:fixtureRoot.appendingPathComponent("known-not-sent"))
try notSentLease.markUnknown(); try notSentLease.markNotSent()
check("known callback failure permits next click", try notSentLease.prepare())
let cancelledOwner = OrcaNavigationOwner(); cancelledOwner.cancel()
let cancelledLease = try OrcaNavigationLease(directory:fixtureRoot.appendingPathComponent("cancelled-wire"))
let cancelledWire = OrcaNavigationWire(operation:cancelledLease.operation,budget:OrcaNavigationBudget(),owner:cancelledOwner,lease:cancelledLease,mayMutate:true)
var allowed = true
try cancelledWire.handle(["_panelControl":2,"operation":cancelledLease.operation,"action":"dispatch","atNanoseconds":"1"]) {
    allowed = (try JSONSerialization.jsonObject(with:$0) as! [String:Any])["allow"] as! Bool
}
check("manual cancellation before permit denies without journal unknown", try !allowed && !cancelledWire.granted && cancelledLease.prepare())
let expiredLease = try OrcaNavigationLease(directory:fixtureRoot.appendingPathComponent("expired-wire"))
let expiredWire = OrcaNavigationWire(operation:expiredLease.operation,budget:OrcaNavigationBudget(start:ProcessInfo.processInfo.systemUptime - 13),owner:OrcaNavigationOwner(),lease:expiredLease,mayMutate:true)
try expiredWire.handle(["_panelControl":2,"operation":expiredLease.operation,"action":"dispatch","atNanoseconds":"1"]) { _ in }
check("cold startup and paused parent cannot extend read deadline", try !expiredWire.granted && expiredLease.prepare())
let slowLease = try OrcaNavigationLease(directory:fixtureRoot.appendingPathComponent("fsync-read-cutoff"))
var slowNow: TimeInterval = 11.999
let slowBudget = OrcaNavigationBudget(start:0, now:{
    // The real journal/fsync has completed when its authority changes phase. Never move the clock back.
    if (try? slowLease.record()?.phase) == "dispatchUnknown" { slowNow = 12.001 }
    return slowNow
})
let slowWire = OrcaNavigationWire(operation:slowLease.operation,budget:slowBudget,owner:OrcaNavigationOwner(),lease:slowLease,mayMutate:true)
var slowAllowed = true
try slowWire.handle(["_panelControl":2,"operation":slowLease.operation,"action":"dispatch","atNanoseconds":"1000000"]) {
    slowAllowed = (try JSONSerialization.jsonObject(with:$0) as! [String:Any])["allow"] as! Bool
}
check("fsync crosses only read deadline: no permit and durable notSent", try !slowAllowed && !slowWire.granted && slowLease.record()?.phase == "notSent" && slowLease.prepare())
let clockOwner = OrcaNavigationOwner(), clockLease = try OrcaNavigationLease(directory:fixtureRoot.appendingPathComponent("translated-clock"))
var clockNow: TimeInterval = 8
let clockWire = OrcaNavigationWire(operation:clockLease.operation,budget:OrcaNavigationBudget(start:0,now:{ clockNow }),owner:clockOwner,lease:clockLease,mayMutate:true)
var readNanos = ""
try clockWire.handle(["_panelControl":2,"operation":clockLease.operation,"action":"clock","atNanoseconds":"1000000"]) {
    readNanos = (try JSONSerialization.jsonObject(with:$0) as! [String:Any])["readDeadlineNanos"] as! String
}
check("clock handshake subtracts cold startup from child sampled origin", readNanos == "4001000000")
clockNow = 13
try clockWire.handle(["_panelControl":2,"operation":clockLease.operation,"action":"dispatch","atNanoseconds":"1000000"]) { _ in }
check("parent paused after handshake cannot grant", !clockWire.granted)
let failedPipeLease = try OrcaNavigationLease(directory:fixtureRoot.appendingPathComponent("failed-permit-pipe"))
let failedPipeWire = OrcaNavigationWire(operation:failedPipeLease.operation,budget:OrcaNavigationBudget(),owner:OrcaNavigationOwner(),lease:failedPipeLease,mayMutate:true)
let failedPipe = Pipe(), failedFD = failedPipe.fileHandleForWriting.fileDescriptor
try failedPipe.fileHandleForReading.close()
_ = fcntl(failedFD,F_SETFL,fcntl(failedFD,F_GETFL) | O_NONBLOCK)
_ = fcntl(failedFD,F_SETNOSIGPIPE,1)
do {
    try failedPipeWire.handle(["_panelControl":2,"operation":failedPipeLease.operation,"action":"dispatch","atNanoseconds":"1000000"]) { _ in
        let reply = Data("permit".utf8)
        let count = reply.withUnsafeBytes { Darwin.write(failedFD,$0.baseAddress,reply.count) }
        precondition(count == -1 && errno == EPIPE)
        throw OrcaNavigationLease.Failure.unavailable // Real atomic pipe write with no surviving child reader.
    }
} catch {}
check("failed atomic permit write is known notSent", try !failedPipeWire.granted && failedPipeLease.record()?.phase == "notSent" && failedPipeLease.prepare())
var activations = 0
let manual = OrcaTaskNavigator.manualTakeover(stateDirectory:fixtureRoot.appendingPathComponent("manual"), candidates:{ [{ activations += 1; return true }] })
check("explicit manual no RPC", manual.outcome == "manualActivated" && activations == 1)
check("manual ambiguous refuses", OrcaTaskNavigator.manualTakeover(stateDirectory:fixtureRoot.appendingPathComponent("manual"), candidates:{ [{ true }, { true }] }).outcome == "manualUnavailable")
check("manual cannot clear unknown", submit("crash-after-write").outcome == "mutationPending")
let started = OrcaNavigationResult.fromCommand(NavigationCommandResult(status:1, output:Data(), failure:"timedOut", started:true), mayMutate:true)
check("helper started is not dispatched", started.requestSent == false && started.mutationUncertain == false)
let readStart = ProcessInfo.processInfo.systemUptime
let readCutoff = NavigationCommand.run(executable:URL(fileURLWithPath:"/bin/sleep"), arguments:["2"], timeout:3,
    readDeadlineUptime:readStart + 0.05)
check("absolute read deadline includes helper startup", readCutoff.failure == "timedOut" && ProcessInfo.processInfo.systemUptime - readStart < 1)
let totalStart = ProcessInfo.processInfo.systemUptime
let totalCutoff = NavigationCommand.run(executable:URL(fileURLWithPath:"/bin/sleep"), arguments:["2"], timeout:3,
    deadlineUptime:totalStart + 0.05)
check("dispatched helper still obeys click deadline", totalCutoff.failure == "timedOut" && ProcessInfo.processInfo.systemUptime - totalStart < 1)
let target = OrcaNavigationResult.Target(threadID:"${sentinel}", orcaSessionID:"${sentinel}", worktreeId:"${sentinel}",
    tabId:"${sentinel}", paneKey:"${sentinel}", candidateCount:1, mapping:"private")
let diagnostic = OrcaNavigationResult(outcome:"resolved", target:target, runtimeID:"${sentinel}", appPID:42).diagnostic
check("diagnostics redact targets", !String(data:try JSONEncoder().encode(diagnostic), encoding:.utf8)!.contains("${sentinel}"))
print("swift-offline-navigation: \\(checks)/\\(checks) passed")
`;
        const swift = path.join(directory, 'main.swift'), binary = path.join(directory, 'navigation');
        fs.writeFileSync(swift, source('OrcaNavigationState') + '\n' + source('OrcaTaskNavigation')
            + task.slice(task.indexOf('enum CodexTaskClient'), task.indexOf('struct TaskProgressItem')) + harness);
        run('/usr/bin/swiftc', ['-swift-version', '5', '-module-cache-path', path.join(directory, 'cache'), swift, '-o', binary]);
        console.log(run(binary, [path.join(directory, 'states')]));
        assert.equal(run(binary, [path.join(directory, 'states/crash-after-write'), 'probe']).trim(), 'unknown');
        const lockDirectory = path.join(directory, 'concurrent');
        await new Promise((resolve, reject) => {
            const holder = spawn(binary, [lockDirectory, 'lock']); let handled = false;
            holder.stdout.once('data', data => {
                try { assert.equal(data.toString().trim(), 'locked'); assert.equal(run(binary, [lockDirectory, 'probe']).trim(), 'busy'); handled = true; }
                catch (e) { reject(e); } finally { holder.stdin.end('\n'); }
            });
            holder.on('exit', code => { try { assert.equal(code, 0); assert(handled); resolve(); } catch (e) { reject(e); } });
        });
        assert.equal(run(binary, [lockDirectory, 'probe']).trim(), 'ready');
        const journalCrash = path.join(directory,'journal-crash');
        assert.equal(spawnSync(binary,[journalCrash,'journal-crash'],{encoding:'utf8',timeout:3000}).signal,'SIGKILL');
        assert.equal(run(binary,[journalCrash,'probe']).trim(),'unknown');
        for (const type of ['lock-fifo','anchor-fifo','directory-symlink','lock-symlink']) {
            const target = path.join(directory,type); fs.mkdirSync(target,{mode:0o700});
            if (type === 'lock-fifo') run('/usr/bin/mkfifo',[path.join(target,'operation.lock')]);
            if (type === 'anchor-fifo') { run('/usr/bin/mkfifo',[target+'.anchor']); fs.chmodSync(target+'.anchor',0o600); }
            if (type === 'directory-symlink') { fs.rmdirSync(target); fs.symlinkSync(lockDirectory,target); }
            if (type === 'lock-symlink') fs.symlinkSync(path.join(lockDirectory,'operation.lock'),path.join(target,'operation.lock'));
            const rejected = spawnSync(binary,[target,'probe'],{encoding:'utf8',timeout:2000});
            assert.equal(rejected.status,0,`${type} blocked open`); assert.equal(rejected.stdout.trim(),'unavailable');
        }
        const waitForFile = async file => {
            const limit = Date.now() + 5000;
            while (!fs.existsSync(file)) {
                assert(Date.now() < limit, `fixture barrier missing: ${path.basename(file)}`);
                await new Promise(resolve => setTimeout(resolve, 5));
            }
        };
        for (const phase of ['before', 'after']) {
            const probe = path.join(directory, `owner-${phase}`); fs.mkdirSync(probe, { mode:0o700 });
            const parent = spawn(binary, [probe, 'owner-parent', phase], { stdio:['ignore','ignore','pipe'] });
            try {
                const barrier = path.join(probe, phase === 'before' ? 'ready' : 'written');
                await waitForFile(barrier);
                const closed = new Promise(resolve => parent.once('exit', resolve)); parent.kill('SIGKILL'); await closed;
                assert.equal(run(binary,[path.join(probe,'state'),'probe']).trim(),phase === 'before' ? 'ready' : 'unknown');
                fs.writeFileSync(path.join(probe,'release'),''); fs.writeFileSync(path.join(probe,'release-response'),'');
                await waitForFile(path.join(probe,'result'));
                const result = JSON.parse(fs.readFileSync(path.join(probe,'result'),'utf8'));
                assert.equal(result.targetWrites, phase === 'before' ? 0 : 1);
                assert.equal(run(binary,[path.join(probe,'state'),'probe']).trim(),phase === 'before' ? 'ready' : 'unknown');
            } finally {
                if (parent.exitCode == null && parent.signalCode == null) parent.kill('SIGKILL');
                fs.writeFileSync(path.join(probe,'release'),''); fs.writeFileSync(path.join(probe,'release-response'),'');
                // The orphan is self-bounded; never signal a numeric PID that might already have been recycled.
            }
        }
        for (const name of ['missing-mirror','fifo-mirror','symlink-mirror','missing-lock','replaced-directory']) {
            assert.notEqual(run(binary,[path.join(directory,'states',name),'probe']).trim(),'ready');
        }
        console.log('swift-owner-lifecycle: dead parent before permit = zero writes; after permit = durable unknown blocks B; replacement and FIFO fail closed');

        console.log('swift-cross-process-flock: concurrent GUI/CLI refused; own process exit safely released lock');
    } finally { fs.rmSync(directory, { recursive: true }); }
}
function runEntryOfflineChecks() {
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
        const diagnostic = source('CommandLineTools');
        const diagnosticStart = diagnostic.indexOf('func runOrcaNavigationDiagnostic(');
        const diagnosticBoundary = diagnostic.indexOf('    let application = NSApplication.shared', diagnosticStart);
        assert(diagnosticBoundary > diagnosticStart);
        // Exercise the real permission guard, replacing the first GUI/discovery boundary only.
        const authorization = compile('authorization', source('OrcaNavigationState') + navigation
            + task.slice(task.indexOf('enum CodexTaskClient'), task.indexOf('struct TaskProgressItem'))
            + diagnostic.slice(diagnosticStart, diagnosticBoundary) + `
    print("admitted"); exit(0)
}
let fixtureTarget = TaskProgressTarget(threadID:"${threadID}", client:.orca, workingDirectory:"/fixture", rolloutPath:"")
runOrcaNavigationDiagnostic(target:fixtureTarget, mode:CommandLine.arguments[1],
    allowHistoryRead:CommandLine.arguments.contains("--allow-orca-history-read"))
`);
        let authorizationChecks = 0;
        for (const value of [undefined, '', '0', 'true', 'yes', ' 1', '1']) {
            const env = { ...process.env }; delete env.CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT;
            if (value !== undefined) env.CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT = value;
            for (const mode of ['--resolve-orca-task', '--navigate-orca-task', '--verify-orca-task-click']) {
                for (const consent of [false, true]) {
                    const r = spawnSync(authorization, [mode, ...(consent ? ['--allow-orca-history-read'] : [])],
                        { encoding: 'utf8', timeout: 3000, env });
                    const allowed = (value === undefined || value === '1') && consent;
                    assert.equal(r.status, allowed ? 0 : 1);
                    if (allowed) assert.equal(r.stdout, 'admitted\n');
                    else {
                        const refusal = JSON.parse(r.stdout);
                        assert.equal(refusal.outcome, value === undefined || value === '1' ? 'privacyConsentRequired' : 'experimentDisabled');
                        assert.equal(refusal.requestSent, false);
                    }
                    authorizationChecks++;
                }
            }
        }
        console.log(`orca-navigation-history-authorization: ${authorizationChecks}/${authorizationChecks} passed before GUI/discovery boundary`);
    } finally { fs.rmSync(temp, { recursive: true, force: true }); }
}

main().catch(e => { console.error(e); process.exitCode = 1; });
