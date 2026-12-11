import Foundation

enum ExactOrcaNavigationOutcome: Equatable {
    // Runtime selection and frontmost-app evidence do not prove displayed content.
    case requiresVisualConfirmation(sessionID: String, windowID: Int)
    case selectedButForegroundUnconfirmed(sessionID: String, windowID: Int)
    case failed(code: String, mayHaveSent: Bool, context: ExactOrcaFailureContext? = nil)
}

struct ExactOrcaFailureContext: Equatable {
    enum Stage: String {
        case preflight
        case taskIdentity = "task_identity"
        case targetTabLookup = "target_tab_lookup"
        case windowLookup = "window_lookup"
        case workspaceRequest = "workspace_request"
        case workspaceRecheck = "workspace_recheck"
        case tabActivation = "tab_activation"
        case windowRecheck = "window_recheck"
        case windowRestore = "window_restore"
        case foregroundObservation = "foreground_observation"
    }

    enum WorkspaceKind: String, Decodable {
        case gitWorktree = "git-worktree"
        case folder
    }

    let stage: Stage?
    let workspaceKind: WorkspaceKind?

    init?(stage: String?, workspaceKind: String?) {
        self.stage = stage.flatMap(Stage.init(rawValue:))
        self.workspaceKind = workspaceKind.flatMap(WorkspaceKind.init(rawValue:))
        if self.stage == nil && self.workspaceKind == nil { return nil }
    }

    func logLine(mayHaveSent: Bool) -> String {
        "Orca exact navigation context: stage=\(stage?.rawValue ?? "unknown") "
            + "workspace_kind=\(workspaceKind?.rawValue ?? "unknown") mutation_may_have_been_sent=\(mayHaveSent)"
    }
}

final class OrcaExactNavigationClient {
    typealias Runner = (NavigationCommandInvocation) -> NavigationCommandOutput
    private let node: URL
    private let helper: URL
    private let activationSourcePID: pid_t?
    private let runner: Runner

    init(node: URL, helper: URL, activationSourcePID: pid_t? = nil,
         runner: @escaping Runner = BoundedNavigationCommandRunner.run) {
        self.node = node
        self.helper = helper
        self.activationSourcePID = activationSourcePID
        self.runner = runner
    }

    func navigateTask(threadID raw: String?) -> ExactOrcaNavigationOutcome {
        guard let raw else { return .failed(code: "missing_session_id", mayHaveSent: false) }
        if raw.hasPrefix("orca_session_id:") {
            return .failed(code: "invalid_task_thread_id", mayHaveSent: false)
        }
        guard raw.count == 36, let uuid = UUID(uuidString: raw),
              uuid.uuidString.lowercased() == raw.lowercased() else {
            return .failed(code: "invalid_session_id", mayHaveSent: false)
        }
        let id = uuid.uuidString.lowercased()
        guard node.isFileURL, helper.isFileURL,
              node.path.hasPrefix("/"), helper.path.hasPrefix("/") else {
            return .failed(code: "invalid_helper_path", mayHaveSent: false)
        }
        var arguments = [helper.path, "navigate-task", "--thread", id, "--authorize-exact-navigation"]
        if let activationSourcePID {
            guard activationSourcePID > 0 else { return .failed(code: "invalid_activation_source", mayHaveSent: false) }
            arguments += ["--activation-source-pid", String(activationSourcePID)]
        }
        let output = runner(NavigationCommandInvocation(executable: node, arguments: arguments, timeout: 20))
        if output.launchFailed { return .failed(code: "helper_launch_failed", mayHaveSent: false) }
        if output.captureFailed { return .failed(code: "helper_output_unavailable", mayHaveSent: true) }
        if output.timedOut { return .failed(code: "helper_timed_out", mayHaveSent: true) }
        if output.outputLimitExceeded || output.stdout.count + output.stderr.count > 65_536 {
            return .failed(code: "helper_output_limit", mayHaveSent: true)
        }
        if output.exitCode != 0 {
            let data = output.stderr.isEmpty ? output.stdout : output.stderr
            if let failure = try? JSONDecoder().decode(ProbeFailure.self, from: data),
               failure.ok == false,
               failure.code.range(of: "^[a-z][a-z0-9_]{0,79}$", options: .regularExpression) != nil {
                return .failed(code: failure.code, mayHaveSent: failure.mutationMayHaveBeenSent ?? true,
                    context: ExactOrcaFailureContext(stage: failure.navigationStage, workspaceKind: failure.workspaceKind))
            }
            return .failed(code: "helper_failed", mayHaveSent: true)
        }
        guard let report = try? JSONDecoder().decode(ProbeReport.self, from: output.stdout),
              report.isConsistent(), report.matchesTask(threadID: id) else {
            return .failed(code: "invalid_helper_evidence", mayHaveSent: true)
        }
        return report.appFrontmost
            ? .requiresVisualConfirmation(sessionID: report.identity.sessionID, windowID: report.window.windowID)
            : .selectedButForegroundUnconfirmed(sessionID: report.identity.sessionID, windowID: report.window.windowID)
    }
}

private struct ProbeFailure: Decodable {
    let ok: Bool
    let code: String
    let mutationMayHaveBeenSent: Bool?
    let navigationStage: String?
    let workspaceKind: String?
}

private struct ProbeReport: Decodable {
    struct ProviderIdentity: Decodable {
        let threadID: String
        let sessionID: String
        let worktreeID: String
        let workspaceKind: ExactOrcaFailureContext.WorkspaceKind
        let hostID: String
        let runtimeFence: Int
        let headLinkID: String
        let claimStatus: String
    }
    struct Identity: Decodable {
        let sessionID: String
        let hostID: String
        let worktreeID: String
        let paneKey: String
    }
    struct Tab: Decodable {
        let sessionID: String
        let worktreeID: String
        let tabID: String
        let groupID: String
        let runtimeID: String
        let publicationEpoch: String
        let snapshotVersion: Int
        let isActive: Bool
    }
    struct Window: Decodable {
        let windowID: Int
        let pid: Int
        let runtimeID: String
    }
    let status: String
    let interfaceSupport: String
    let orcaVersion: String
    let identity: Identity
    let tab: Tab
    let window: Window
    let workspaceRequested: Bool
    let windowRestoreAccepted: Bool
    let appFrontmost: Bool
    let foregroundVerified: Bool
    let displayedSessionVerified: Bool
    let userVisualConfirmationRequired: Bool
    let attemptedStages: [String]
    let providerIdentity: ProviderIdentity?

    func matchesTask(threadID: String) -> Bool {
        guard let proof = providerIdentity else { return false }
        return proof.threadID == threadID && proof.sessionID == identity.sessionID
            && proof.worktreeID == identity.worktreeID && proof.hostID == "local"
            && proof.runtimeFence >= 0 && !proof.headLinkID.isEmpty
            && ["live", "released"].contains(proof.claimStatus)
    }

    func isConsistent() -> Bool {
        let sessionID = identity.sessionID
        guard sessionID.count == 36, let uuid = UUID(uuidString: sessionID),
              uuid.uuidString.lowercased() == sessionID else { return false }
        let panePrefix = "structured-agent-session-\(sessionID):"
        guard identity.paneKey.hasPrefix(panePrefix),
              UUID(uuidString: String(identity.paneKey.dropFirst(panePrefix.count))) != nil else { return false }
        let observed = (status == "exact_tab_active_app_frontmost_display_unverified" && appFrontmost)
            || (status == "exact_tab_selected_foreground_unconfirmed" && !appFrontmost)
        return observed
            && interfaceSupport == "internal_version_bound" && ["1.4.292", "1.4.301"].contains(orcaVersion)
            && identity.sessionID == sessionID && identity.hostID == "local"
            && !identity.worktreeID.isEmpty && tab.sessionID == sessionID
            && tab.worktreeID == identity.worktreeID && !tab.tabID.isEmpty && !tab.groupID.isEmpty
            && !tab.runtimeID.isEmpty && tab.runtimeID == window.runtimeID
            && !tab.publicationEpoch.isEmpty && tab.snapshotVersion >= 0 && tab.isActive
            && window.pid > 0 && window.windowID > 0
            && workspaceRequested && windowRestoreAccepted
            && !foregroundVerified && !displayedSessionVerified && userVisualConfirmationRequired
            && attemptedStages == ["workspace_request", "tab_activation", "window_restore"]
    }
}
