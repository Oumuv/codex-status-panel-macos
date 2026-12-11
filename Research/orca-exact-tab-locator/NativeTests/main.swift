import Darwin
import Foundation

// This executable tests only the new bridge and local synthetic subprocesses.
// It never loads a real Orca helper, user preferences, or a chat session.
let arguments = CommandLine.arguments
if arguments.count >= 3 && arguments[1] == "--fixture" {
    switch arguments[2] {
    case "streams":
        FileHandle.standardOutput.write(Data("out".utf8))
        FileHandle.standardError.write(Data("err".utf8))
        exit(7)
    case "flood":
        let block = Data(repeating: 65, count: 8192)
        for _ in 0..<100 {
            FileHandle.standardOutput.write(block)
            FileHandle.standardError.write(block)
        }
    case "ignore-term":
        signal(SIGTERM, SIG_IGN)
        FileHandle.standardOutput.write(Data("ready".utf8))
        while true { Thread.sleep(forTimeInterval: 0.01) }
    case "eof-before-exit":
        FileHandle.standardOutput.closeFile()
        FileHandle.standardError.closeFile()
        Thread.sleep(forTimeInterval: 5)
    case "environment":
        let env = ProcessInfo.processInfo.environment
        print(env["NODE_OPTIONS"] == nil && env["NODE_PATH"] == nil ? "clean" : "injected")
    case "stdin":
        print(FileHandle.standardInput.readDataToEndOfFile().isEmpty ? "eof" : "unexpected")
    case "hold-pipes":
        Thread.sleep(forTimeInterval: 0.4)
    case "inherited-pipes":
        let child = Process()
        child.executableURL = URL(fileURLWithPath: arguments[0])
        child.arguments = ["--fixture", "hold-pipes"]
        child.standardOutput = FileHandle.standardOutput
        child.standardError = FileHandle.standardError
        try child.run()
    default: exit(99)
    }
    exit(0)
}

var passed = 0
func check(_ name: String, _ test: () throws -> Bool) {
    do {
        guard try test() else { fputs("FAIL: \(name)\n", stderr); exit(1) }
        passed += 1
    } catch { fputs("FAIL: \(name) (synthetic test threw)\n", stderr); exit(1) }
}

let sid = "11111111-1111-4111-8111-111111111111"
let other = "22222222-2222-4222-8222-222222222222"
let node = URL(fileURLWithPath: "/synthetic/node")
let helper = URL(fileURLWithPath: "/synthetic/helper $(must-not-run);' .cjs")
check("window inspection requires exactly one positive PID and never accepts activation flags") {
    let args = ["panel", "--inspect-orca-windows", "--pid", "123"]
    guard try OrcaExactNavigationCommand.parseWindowInspection(arguments: args) == 123 else { return false }
    for value in ["", "0", "-1", "2147483648", "123;open"] {
        var invalid = args; invalid[3] = value
        do { _ = try OrcaExactNavigationCommand.parseWindowInspection(arguments: invalid); return false } catch {}
    }
    do { _ = try OrcaExactNavigationCommand.parseWindowInspection(arguments: args + ["--restore-window"]); return false } catch {}
    return true
}
check("renderer roles require the exact installed page, never a title, suffix, query or remote page") {
    let base = "file:///Applications/Orca.app/Contents/Resources/app.asar/out/renderer/"
    guard OrcaExactNavigationCommand.rendererKind(urls: [base + "index.html"]) == "workspace",
          OrcaExactNavigationCommand.rendererKind(urls: [base + "popout.html"]) == "dashboard" else { return false }
    return [[], [base + "index.html?other"], [base + "index.html#other"],
            ["https://example.invalid/index.html"], ["Orca Agent Dashboard"],
            [base + "index.html", base + "popout.html"]].allSatisfy {
        OrcaExactNavigationCommand.rendererKind(urls: $0) == "unknown"
    }
}
check("native foreground helper accepts only one explicit positive PID and authorization") {
    let args = ["panel", "--activate-orca-process", "--pid", "123", "--authorize-exact-navigation"]
    guard try OrcaExactNavigationCommand.parseActivation(arguments: args) == 123 else { return false }
    guard try OrcaExactNavigationCommand.parseActivation(arguments: args + ["--from-pid", "456"]) == 123 else { return false }
    for value in ["", "0", "-1", "2147483648", "123;open", "1.5"] {
        var invalid = args; invalid[3] = value
        do { _ = try OrcaExactNavigationCommand.parseActivation(arguments: invalid); return false } catch {}
    }
    do { _ = try OrcaExactNavigationCommand.parseActivation(arguments: Array(args.dropLast())); return false } catch {}
    do { _ = try OrcaExactNavigationCommand.parseActivation(arguments: args + ["--from-pid", "0"]); return false } catch {}
    return true
}
check("manual navigation CLI switches are no longer dispatched") {
    ["--navigate-orca-exact", "--navigate-orca-task", "--unrelated"].allSatisfy {
        OrcaExactNavigationCommand.run(arguments: ["synthetic-panel", $0]) == nil
    }
}
func report() -> [String: Any] {
    ["status": "exact_tab_active_app_frontmost_display_unverified",
     "interfaceSupport": "internal_version_bound", "orcaVersion": "1.4.292",
     "identity": ["sessionID": sid, "hostID": "local", "worktreeID": "synthetic-worktree",
                  "paneKey": "structured-agent-session-\(sid):44444444-4444-4444-8444-444444444444"],
     "tab": ["sessionID": sid, "worktreeID": "synthetic-worktree", "tabID": "opaque-tab",
             "groupID": "group", "runtimeID": "runtime", "publicationEpoch": "epoch",
             "snapshotVersion": 1, "isActive": true],
     "window": ["windowID": 7, "pid": 123, "runtimeID": "runtime"],
     "workspaceRequested": true, "windowRestoreAccepted": true, "appFrontmost": true,
     "foregroundVerified": false, "displayedSessionVerified": false,
     "userVisualConfirmationRequired": true,
     "attemptedStages": ["workspace_request", "tab_activation", "window_restore"]]
}
func output(_ object: [String: Any]) -> NavigationCommandOutput {
    NavigationCommandOutput(stdout: try! JSONSerialization.data(withJSONObject: object))
}
let expected = ExactOrcaNavigationOutcome.requiresVisualConfirmation(sessionID: sid, windowID: 7)
func taskReport() -> [String: Any] {
    var value = report()
    value["providerIdentity"] = ["threadID": other, "sessionID": sid,
        "hostID": "local", "worktreeID": "synthetic-worktree", "workspaceKind": "git-worktree", "runtimeFence": 4,
        "headLinkID": "synthetic-head", "claimStatus": "released"]
    return value
}
check("updated Orca receipts remain version bound and preserve exact task evidence") {
    for version in ["1.4.292", "1.4.301", "1.4.302", "1.4.301\nother"] {
        var response = taskReport()
        response["orcaVersion"] = version
        let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in output(response) }
        let result = client.navigateTask(threadID: other)
        if ["1.4.292", "1.4.301"].contains(version) {
            guard result == expected else { return false }
        } else {
            guard result == .failed(code: "invalid_helper_evidence", mayHaveSent: true) else { return false }
        }
    }
    return true
}
check("task click automatically resolves a distinct provider ID with shell-free argv") {
    var invocation: NavigationCommandInvocation?
    let client = OrcaExactNavigationClient(node: node, helper: helper) { value in
        invocation = value; return output(taskReport())
    }
    return client.navigateTask(threadID: other.uppercased()) == expected
        && invocation?.executable == node && invocation?.timeout == 20
        && invocation?.arguments == [helper.path, "navigate-task", "--thread", other,
                                     "--authorize-exact-navigation"]
}
check("GUI clicks preserve the panel process as the cooperative activation source") {
    var invocation: NavigationCommandInvocation?
    let client = OrcaExactNavigationClient(node: node, helper: helper, activationSourcePID: 456) { value in
        invocation = value; return output(taskReport())
    }
    return client.navigateTask(threadID: other) == expected
        && invocation?.arguments.suffix(2) == ["--activation-source-pid", "456"]
}
check("task click refuses a different task or missing mapping proof") {
    for response in [report(), taskReport()] {
        let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in output(response) }
        guard client.navigateTask(threadID: sid) == .failed(code: "invalid_helper_evidence", mayHaveSent: true) else { return false }
    }
    return true
}
check("an independently selected chat with unconfirmed foreground remains a distinct partial outcome") {
    var response = taskReport()
    response["status"] = "exact_tab_selected_foreground_unconfirmed"
    response["appFrontmost"] = false
    let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in output(response) }
    return client.navigateTask(threadID: other) == .selectedButForegroundUnconfirmed(sessionID: sid, windowID: 7)
}
check("a partial result cannot hide an unrelated or inactive selected chat") {
    for field in ["sessionID", "isActive"] {
        var response = taskReport()
        response["status"] = "exact_tab_selected_foreground_unconfirmed"
        response["appFrontmost"] = false
        var tab = response["tab"] as! [String: Any]
        tab[field] = field == "sessionID" ? other as Any : false as Any
        response["tab"] = tab
        let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in output(response) }
        guard client.navigateTask(threadID: other) == .failed(code: "invalid_helper_evidence", mayHaveSent: true) else { return false }
    }
    return true
}
check("task proof cannot bind the right thread to an unrelated returned chat") {
    for (field, wrong) in [("sessionID", other), ("worktreeID", "unrelated-worktree"),
                            ("hostID", "remote"), ("claimStatus", "conflicted"), ("headLinkID", "")] {
        var response = taskReport()
        var proof = response["providerIdentity"] as! [String: Any]
        proof[field] = wrong
        response["providerIdentity"] = proof
        let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in output(response) }
        guard client.navigateTask(threadID: other) == .failed(code: "invalid_helper_evidence", mayHaveSent: true) else { return false }
    }
    return true
}
check("task requests never reinterpret a copied Orca ID as a provider thread") {
    let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in fatalError("invalid task reached process") }
    return client.navigateTask(threadID: "orca_session_id:" + sid) == .failed(code: "invalid_task_thread_id", mayHaveSent: false)
}
check("complete UUID is required before any subprocess") {
    let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in
        fatalError("invalid identity reached subprocess")
    }
    return [nil, "", "11111111", sid + "\n", "orca_session_id:" + sid + ";open"].allSatisfy {
        if case .failed(_, false, _) = client.navigateTask(threadID: $0) { return true }; return false
    }
}
for (field, value) in [("status", "success"), ("orcaVersion", "future"), ("displayedSessionVerified", true),
                       ("foregroundVerified", true), ("appFrontmost", false),
                       ("userVisualConfirmationRequired", false),
                       ("attemptedStages", ["tab_activation", "window_restore"])] as [(String, Any)] {
    check("unproven or contradictory evidence: \(field)") {
        var r = taskReport(); r[field] = value
        return OrcaExactNavigationClient(node: node, helper: helper) { _ in output(r) }
            .navigateTask(threadID: other) == .failed(code: "invalid_helper_evidence", mayHaveSent: true)
    }
}
for (section, field, value) in [
    ("identity", "sessionID", other), ("identity", "paneKey", "structured-agent-session-\(other):\(sid)"),
    ("identity", "hostID", "remote"), ("tab", "sessionID", other), ("tab", "worktreeID", "other"),
    ("tab", "isActive", false), ("tab", "groupID", ""), ("tab", "snapshotVersion", -1),
    ("window", "runtimeID", "replacement"), ("window", "pid", 0), ("window", "windowID", -1),
] as [(String, String, Any)] {
    check("identity continuity: \(section).\(field)") {
        var r = taskReport(); var nested = r[section] as! [String: Any]; nested[field] = value; r[section] = nested
        return OrcaExactNavigationClient(node: node, helper: helper) { _ in output(r) }
            .navigateTask(threadID: other) == .failed(code: "invalid_helper_evidence", mayHaveSent: true)
    }
}
check("launch, timeout and overflow remain distinct and never retry") {
    let cases: [(NavigationCommandOutput, ExactOrcaNavigationOutcome)] = [
        (.init(launchFailed: true), .failed(code: "helper_launch_failed", mayHaveSent: false)),
        (.init(timedOut: true), .failed(code: "helper_timed_out", mayHaveSent: true)),
        (.init(outputLimitExceeded: true), .failed(code: "helper_output_limit", mayHaveSent: true)),
        (.init(captureFailed: true), .failed(code: "helper_output_unavailable", mayHaveSent: true)),
        (.init(stdout: Data(repeating: 1, count: 65_537)), .failed(code: "helper_output_limit", mayHaveSent: true)),
        (.init(stdout: Data("not json".utf8)), .failed(code: "invalid_helper_evidence", mayHaveSent: true)),
    ]
    return cases.allSatisfy { input, outcome in
        var calls = 0
        let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in calls += 1; return input }
        return client.navigateTask(threadID: other) == outcome && calls == 1
    }
}
check("failure codes cannot disclose stderr, previews or paths") {
    let privateText = "/synthetic/private chat\nSECRET"
    let data = try! JSONSerialization.data(withJSONObject: ["ok": false, "code": privateText])
    return OrcaExactNavigationClient(node: node, helper: helper) { _ in .init(exitCode: 1, stderr: data) }
        .navigateTask(threadID: other) == .failed(code: "helper_failed", mayHaveSent: true)
}
check("structured failure preserves uncertain delivery and no-mutation evidence") {
    return [true, false].allSatisfy { sent in
        let data = try! JSONSerialization.data(withJSONObject: ["ok": false, "code": "window_ownership_unproven",
                                                               "mutationMayHaveBeenSent": sent])
        return OrcaExactNavigationClient(node: node, helper: helper) { _ in .init(exitCode: 1, stderr: data) }
            .navigateTask(threadID: other) == .failed(code: "window_ownership_unproven", mayHaveSent: sent)
    }
}

check("task failure preserves whitelisted local context through the Swift bridge") {
    let data = try! JSONSerialization.data(withJSONObject: ["ok": false, "code": "workspace_selector_not_found",
        "mutationMayHaveBeenSent": true, "navigationStage": "workspace_request", "workspaceKind": "folder",
        "sessionID": sid, "worktreeID": "/synthetic/private"])
    let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in .init(exitCode: 1, stderr: data) }
    guard case .failed("workspace_selector_not_found", true, let context) = client.navigateTask(threadID: other) else {
        return false
    }
    return context?.logLine(mayHaveSent: true) ==
        "Orca exact navigation context: stage=workspace_request workspace_kind=folder mutation_may_have_been_sent=true"
}

check("task failure context refuses arbitrary strings and keeps the approved stage") {
    let data = try! JSONSerialization.data(withJSONObject: ["ok": false, "code": "task_place_not_unique",
        "mutationMayHaveBeenSent": false, "navigationStage": "target_tab_lookup", "workspaceKind": "/synthetic/private\n"])
    let client = OrcaExactNavigationClient(node: node, helper: helper) { _ in .init(exitCode: 1, stderr: data) }
    guard case .failed("task_place_not_unique", false, let context) = client.navigateTask(threadID: other) else {
        return false
    }
    return context?.stage == .targetTabLookup && context?.workspaceKind == nil
}

func runFixture(_ name: String, timeout: Double = 2) -> NavigationCommandOutput {
    BoundedNavigationCommandRunner.run(.init(executable: URL(fileURLWithPath: arguments[0]),
                                         arguments: ["--fixture", name], timeout: timeout))
}
check("folder selector uses a source-matched local sidebar ID and refuses other selectors") {
    let input = ["synthetic-panel", "--select-orca-folder", "--pid", "123", "--window-id", "7",
                 "--workspace", "folder:opaque-1", "--authorize-exact-navigation"]
    guard let request = OrcaExactFolderSidebar.parse(input) else { return false }
    return request.rowID == "worktree-list-option-local%7Cfolder%3Aopaque-1" && request.pid == 123
        && request.windowID == 7 && OrcaExactFolderSidebar.parse(Array(input.dropLast())) == nil
        && ["folder:opaque-1\n", "folder:other|folder:opaque-1", "id:folder:opaque-1", "opaque-1"].allSatisfy { value in
            var altered = input
            altered[7] = value
            return OrcaExactFolderSidebar.parse(altered) == nil
        }
}

struct SidebarNode {
    let role: String?
    var id: String? = nil
    var isSidebar = false
    var isWorkspace = false
    var children: [SidebarNode]? = []
}

let folderRowID = "worktree-list-option-local%7Cfolder%3Afixture"
let sidebarFolder = SidebarNode(role: "AXStaticText", id: folderRowID)
func searchSidebar(_ nodes: [SidebarNode], otherBranches: [SidebarNode] = [],
                   timedOut: Bool = false) -> Result<SidebarNode, OrcaExactFolderSidebar.SearchFailure> {
    let sidebar = SidebarNode(role: "AXList", isSidebar: true, children: nodes)
    let window = SidebarNode(role: "AXWindow", children: [SidebarNode(role: "AXWebArea", isWorkspace: true,
        children: otherBranches + [SidebarNode(role: "AXGroup", children: [sidebar])])])
    return OrcaExactFolderSidebar.findRow(in: window, expected: folderRowID,
        withinDeadline: { !timedOut }, role: { $0.role }, isWorkspace: { $0.isWorkspace },
        isSidebarList: { $0.isSidebar }, identifier: { (true, $0.id) }, children: { $0.children })
}

check("folder sidebar searches project-group rows and ignores an oversized sibling tree and unrelated list") {
    let busyChat = SidebarNode(role: "AXGroup", children: Array(repeating: sidebarFolder, count: 128))
    let unrelatedList = SidebarNode(role: "AXList", children: [sidebarFolder])
    let project = SidebarNode(role: "AXGroup", id: "worktree-list-option-project-group%3Afixture",
                              children: [SidebarNode(role: "AXGroup", children: [sidebarFolder])])
    guard case .success(let row) = searchSidebar([project], otherBranches: [busyChat, unrelatedList]) else { return false }
    return row.id == folderRowID && row.role == "AXStaticText"
}

check("folder sidebar refuses duplicate exact IDs across branches of the same list") {
    guard case .failure(.ambiguous) = searchSidebar([sidebarFolder, SidebarNode(role: "AXGroup", children: [sidebarFolder])])
    else { return false }
    return true
}

check("folder sidebar reports that a row is missing when just the group header is rendered") {
    let group = SidebarNode(role: "AXButton", id: "worktree-list-option-project-group%3Afixture")
    let otherFolder = SidebarNode(role: "AXStaticText", id: folderRowID + "-other")
    guard case .failure(.rowNotVisible) = searchSidebar([group, otherFolder]) else { return false }
    return true
}

check("folder sidebar refuses a known match if another sidebar branch could not be enumerated") {
    let brokenBranch = SidebarNode(role: "AXGroup", children: nil)
    let wideBranch = SidebarNode(role: "AXGroup", children: Array(repeating: sidebarFolder, count: 384))
    guard case .failure(.scanIncomplete) = searchSidebar([sidebarFolder, brokenBranch]),
          case .failure(.scanIncomplete) = searchSidebar([sidebarFolder, wideBranch]),
          case .failure(.scanIncomplete) = searchSidebar([sidebarFolder], timedOut: true) else { return false }
    return true
}

check("folder sidebar accepts only a list proven to be in the workspace renderer") {
    let wrongWindow = SidebarNode(role: "AXWebArea", children: [SidebarNode(role: "AXList", isSidebar: true,
        children: [sidebarFolder])])
    guard case .failure(.listNotFound) = OrcaExactFolderSidebar.findRow(in: wrongWindow, expected: folderRowID,
        withinDeadline: { true }, role: { $0.role }, isWorkspace: { $0.isWorkspace },
        isSidebarList: { $0.isSidebar }, identifier: { (true, $0.id) }, children: { $0.children }) else { return false }
    return true
}

check("real subprocess drains both pipes and retains exit status") {
    let r = runFixture("streams")
    return r.exitCode == 7 && r.stdout == Data("out".utf8) && r.stderr == Data("err".utf8)
        && !r.timedOut && !r.outputLimitExceeded && !r.captureFailed
}
check("real subprocess has no interactive stdin") {
    let r = runFixture("stdin")
    return r.exitCode == 0 && r.stdout == Data("eof\n".utf8)
}
check("NODE_OPTIONS and NODE_PATH are removed in the child only") {
    let previous = ["NODE_OPTIONS", "NODE_PATH"].map { ProcessInfo.processInfo.environment[$0] }
    defer {
        for (key, value) in zip(["NODE_OPTIONS", "NODE_PATH"], previous) {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
    }
    setenv("NODE_OPTIONS", "synthetic-injection", 1); setenv("NODE_PATH", "synthetic-path", 1)
    let r = runFixture("environment")
    return r.exitCode == 0 && r.stdout == Data("clean\n".utf8) && getenv("NODE_OPTIONS") != nil
}
check("aggregate output overflow terminates only the fixture with bounded storage") {
    let start = ProcessInfo.processInfo.systemUptime
    let r = runFixture("flood")
    return r.outputLimitExceeded && r.stdout.count + r.stderr.count <= 65_536
        && ProcessInfo.processInfo.systemUptime - start < 3
}
check("timeout escalates when this fixture ignores SIGTERM") {
    let start = ProcessInfo.processInfo.systemUptime
    let r = runFixture("ignore-term", timeout: 0.2)
    return r.timedOut && r.exitCode == SIGKILL && r.stdout == Data("ready".utf8)
        && ProcessInfo.processInfo.systemUptime - start < 2
}
check("EOF does not substitute for process termination") {
    return runFixture("eof-before-exit", timeout: 0.1).timedOut
}
check("inherited pipe handles cannot strand reader threads") {
    let start = ProcessInfo.processInfo.systemUptime
    let r = runFixture("inherited-pipes", timeout: 0.1)
    return r.timedOut && ProcessInfo.processInfo.systemUptime - start < 0.35
}
check("missing executables fail before a mutation is possible") {
    let r = BoundedNavigationCommandRunner.run(.init(executable: node, arguments: [], timeout: 1))
    return r.launchFailed && !r.timedOut
}
print("Native bridge: \(passed)/\(passed) passed (synthetic only)")
