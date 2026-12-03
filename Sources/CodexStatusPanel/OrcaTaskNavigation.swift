import AppKit
import Darwin
import Foundation

enum OrcaNavigationExperiment {
    static let environmentKey = "CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT"

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        (environment[environmentKey] ?? "1") == "1"
    }
}

struct NavigationCommandResult {
    let status: Int32
    let output: Data
    let failure: String?
    let started: Bool
}

enum NavigationCommand {
    static func run(
        executable: URL,
        arguments: [String],
        input: Data = Data(),
        timeout: TimeInterval = 11,
        maximumOutputBytes: Int = 65_536,
        isCancelled: () -> Bool = { false }
    ) -> NavigationCommandResult {
        guard input.count <= 8192 else {
            return NavigationCommandResult(status: -1, output: Data(), failure: "invalidRequest", started: false)
        }
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        let stdin = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = stdin
        var environment = ProcessInfo.processInfo.environment
        // Navigation is local/default-profile only; never inherit a paired host or injected Node code.
        for key in environment.keys where key.hasPrefix("ORCA_") || key.hasPrefix("NODE_") {
            environment.removeValue(forKey: key)
        }
        process.environment = environment
        do {
            try process.run()
        } catch {
            return NavigationCommandResult(status: -1, output: Data(), failure: "unavailable", started: false)
        }
        try? stdin.fileHandleForWriting.write(contentsOf: input)
        try? stdin.fileHandleForWriting.close()
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
        let descriptors = [output.fileHandleForReading.fileDescriptor, errors.fileHandleForReading.fileDescriptor]
        var nonblocking = true
        for fd in descriptors {
            let flags = fcntl(fd, F_GETFL)
            if flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 { nonblocking = false }
        }
        defer {
            try? output.fileHandleForReading.close()
            try? errors.fileHandleForReading.close()
            try? stdin.fileHandleForReading.close()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var captured = Data()
        var totalBytes = 0
        var failure: String? = nonblocking ? nil : "unavailable"
        var buffer = [UInt8](repeating: 0, count: 8192)
        func drain() {
            for (index, fd) in descriptors.enumerated() {
                while true {
                    let count = Darwin.read(fd, &buffer, buffer.count)
                    guard count > 0 else { break }
                    totalBytes += count
                    guard totalBytes <= maximumOutputBytes else { failure = "outputTooLarge"; return }
                    if index == 0 { captured.append(contentsOf: buffer.prefix(count)) }
                }
            }
        }
        while true {
            if failure != nil { break }
            drain()
            if failure != nil { break }
            if isCancelled() { failure = "cancelled"; break }
            if !process.isRunning { drain(); break }
            if ProcessInfo.processInfo.systemUptime >= deadline { failure = "timedOut"; break }
            var fds = descriptors.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            _ = poll(&fds, nfds_t(fds.count), 20)
        }
        if failure != nil && process.isRunning {
            // Only kill this invocation. Never signal Orca, its agents, or any existing terminal.
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
        return NavigationCommandResult(status: process.terminationStatus, output: captured, failure: failure, started: true)
    }
}

struct OrcaNavigationResult: Codable {
    struct Target: Codable, Equatable {
        let threadID: String
        let orcaSessionID: String
        let worktreeId: String
        let tabId: String
        let paneKey: String?
        let candidateCount: Int
        let mapping: String
    }
    var outcome: String
    var target: Target?
    var runtimeID: String?
    var appPID: Int32?
    var version: String?
    var verification: String?
    var compatibilityEvidence: String?
    var requestSent: Bool?
    var mutationUncertain: Bool?
    var activationStage: String?
    var cause: String?

    static func fromCommand(_ command: NavigationCommandResult, mayMutate: Bool) -> OrcaNavigationResult {
        let mayHaveSubmitted = mayMutate && command.started
        func failure(_ outcome: String) -> OrcaNavigationResult {
            OrcaNavigationResult(outcome: outcome, requestSent: mayHaveSubmitted, mutationUncertain: mayHaveSubmitted)
        }
        if let reason = command.failure { return failure(reason) }
        guard let decoded = try? JSONDecoder().decode(OrcaNavigationResult.self, from: command.output) else {
            return failure("invalidResponse")
        }
        if command.status != 0 && ["resolved", "requested", "focused"].contains(decoded.outcome) {
            return failure("invalidResponse")
        }
        if mayHaveSubmitted, decoded.requestSent == nil || decoded.mutationUncertain == nil {
            return failure("invalidResponse")
        }
        return decoded
    }

    var message: String {
        if mutationUncertain == true && outcome != "partialActivation" && outcome != "mutationPending" {
            return "定位请求可能已经发送，超时或关闭 socket 不能取消服务端操作；已阻止后续自动定位，请手动确认 Orca 状态。"
        }
        switch outcome {
        case "resolved": return "已确认 Orca 会话身份，尚未切换"
        case "requested": return "已发送实验性 Orca 定位请求，可能切换同 runtime 的其他客户端；真实聊天窗口的选中状态尚未核验。"
        case "ambiguous", "tooManyCandidates", "incompleteInventory": return "Orca 目标不唯一或列表不完整，未切换会话。"
        case "notFound", "targetClosed", "targetChanged", "tab_not_found": return "目标会话或标签已关闭、移动或不在当前工作区，未新建或恢复会话。"
        case "unsupportedCapabilities": return "Orca 未提供定位所需的实例隔离或可靠标签清单能力，未切换会话。"
        case "incompatibleClient": return "Orca 本地通信接口不可用或结构已变化，未切换会话。"
        case "invalidResponse": return "Orca 返回的定位数据不符合接口约定，已停止继续切换。"
        case "timedOut": return "Orca 定位超时，不能确认是否切换成功。"
        case "mutationPending": return "先前定位请求可能仍会执行，已阻止后续自动定位；关闭 socket 或切换 runtime/PID 不能撤回它。请手动接管 Orca，重启面板也不是旧请求已取消的证明。"
        case "partialActivation": return "Orca 工作区可能已切换，但标签定位未完成；没有自动回滚或重试。\(mutationUncertain == true ? "请求仍可能执行，后续自动定位已停用。" : "请手动确认当前窗口。")"
        case "experimentDisabled": return "实验定位已禁用，未读取定位历史或发送导航。该项默认启用（1）；移除非 1 设置或设置 CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT=1 可启用（允许有限历史匹配、同 runtime 其他客户端切换及可能晚到的请求）。"
        case "privacyConsentRequired": return "定位需要读取最多 8 个候选各 1 条尾历史，并对匹配项复核 1 次；列表和详情也可能包含最后一条回复。未取得本次读取许可，已停止。"
        case "activationOnly", "unverified": return "未能确认正确会话和前台窗口，不将仅激活 App 视为定位成功。"
        case "identityUnavailable", "identityMismatch", "instanceMismatch", "runtimeChanged": return "Orca 会话身份或实例无法核验，未继续切换。"
        case "runtime_access_denied", "forbidden", "permissionDenied": return "Orca 拒绝导航访问；未修改权限或系统设置。"
        default: return "无法定位 Orca 会话（\(outcome)），未回退到其他工具。"
        }
    }
}

final class OrcaNavigationGate {
    private let lock = NSLock()
    private var inFlight = false
    private var uncertain = false

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !inFlight, !uncertain else { return false }
        inFlight = true
        return true
    }

    func finish(_ result: OrcaNavigationResult) {
        lock.lock()
        defer { lock.unlock() }
        // No identity change, newer click, or late callback is proof that an old mutation was cancelled.
        uncertain = uncertain || result.mutationUncertain == true
        inFlight = false
    }
}

final class OrcaTaskNavigator {
    // shortcut: late mutations can outlive this process; add durable recovery when Orca exposes terminal request status.
    private static let mutationGate = OrcaNavigationGate()
    private let queue = DispatchQueue(label: "codex-panel.orca-navigation", qos: .userInitiated)
    private let lock = NSLock()
    private var generation = 0

    func invalidate() {
        lock.lock()
        generation += 1
        lock.unlock()
    }

    func open(_ target: TaskProgressTarget, allowHistoryRead: Bool = false,
              completion: @escaping (OrcaNavigationResult) -> Void) {
        lock.lock()
        generation += 1
        let requestGeneration = generation
        lock.unlock()
        let isCurrent = { [weak self] () -> Bool in
            guard let self else { return false }
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.generation == requestGeneration
        }
        // Queueing does not cancel server work; the process-wide gate also fences unresolved mutations.
        queue.async {
            let result = Self.perform(target, focus: true, allowHistoryRead: allowHistoryRead, isCurrent: isCurrent)
            DispatchQueue.main.async {
                guard isCurrent() else { return }
                Self.activateAndVerify(result, isCurrent: isCurrent, completion: completion)
            }
        }
    }

    static func perform(
        _ target: TaskProgressTarget,
        focus: Bool,
        allowHistoryRead: Bool = false,
        isCurrent: () -> Bool = { true }
    ) -> OrcaNavigationResult {
        guard isCurrent() else { return OrcaNavigationResult(outcome: "cancelled") }
        let experimentalNavigation = OrcaNavigationExperiment.isEnabled()
        guard experimentalNavigation else {
            return OrcaNavigationResult(outcome: "experimentDisabled", requestSent: false, mutationUncertain: false)
        }
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca")
        guard applications.count == 1, let application = applications.first,
              let app = application.bundleURL else {
            return OrcaNavigationResult(outcome: applications.isEmpty ? "unavailable" : "ambiguous")
        }
        guard let threadID = target.threadID, UUID(uuidString: threadID) != nil,
              let directory = target.workingDirectory, directory.hasPrefix("/") else {
            return OrcaNavigationResult(outcome: "identityUnavailable")
        }
        let node = app.appendingPathComponent("Contents/Helpers/Orca Agents.app/Contents/MacOS/Orca Agents")
        guard let script = Bundle.main.url(forResource: "orca-task-navigation", withExtension: "cjs"),
              FileManager.default.isExecutableFile(atPath: node.path) else {
            return OrcaNavigationResult(outcome: "unavailable")
        }
        var request: [String: Any] = ["action": "resolve", "threadID": threadID,
                                    "workingDirectory": directory, "expectedAppPID": application.processIdentifier,
                                    "allowHistoryRead": allowHistoryRead || experimentalNavigation,
                                    "experimentalNavigation": experimentalNavigation]
        if let sessionID = target.orcaSessionID { request["orcaSessionID"] = sessionID }
        return submit(request, focus: focus, isCurrent: isCurrent) { request, cancellable in
            guard let input = try? JSONSerialization.data(withJSONObject: request) else {
                return OrcaNavigationResult(outcome: "invalidRequest")
            }
            let result = NavigationCommand.run(
                executable: node, arguments: [script.path, app.path], input: input,
                isCancelled: { cancellable && !isCurrent() }
            )
            return OrcaNavigationResult.fromCommand(result, mayMutate: !cancellable)
        }
    }

    static func submit(
        _ input: [String: Any], focus: Bool,
        isCurrent: () -> Bool = { true },
        invoke: ([String: Any], Bool) -> OrcaNavigationResult
    ) -> OrcaNavigationResult {
        guard input["experimentalNavigation"] as? Bool == true else {
            return OrcaNavigationResult(outcome: "experimentDisabled", requestSent: false, mutationUncertain: false)
        }
        guard isCurrent() else { return OrcaNavigationResult(outcome: "cancelled") }
        if focus, !mutationGate.begin() { return OrcaNavigationResult(outcome: "mutationPending") }
        var focusResult = OrcaNavigationResult(outcome: "cancelled", requestSent: false, mutationUncertain: false)
        defer { if focus { mutationGate.finish(focusResult) } }
        var request = input
        let resolved = invoke(request, true)
        guard focus && resolved.outcome == "resolved", let expected = resolved.target,
              let runtimeID = resolved.runtimeID else { return resolved }
        guard isCurrent() else { return OrcaNavigationResult(outcome: "cancelled") }
        request["action"] = "focus"
        request["orcaSessionID"] = expected.orcaSessionID
        request["expected"] = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(expected))
        request["expectedRuntimeID"] = runtimeID
        focusResult = invoke(request, false)
        return focusResult
    }

    static func activateAndVerify(
        _ result: OrcaNavigationResult,
        isCurrent: @escaping () -> Bool = { true },
        completion: @escaping (OrcaNavigationResult) -> Void
    ) {
        guard result.outcome == "requested" else { completion(result); return }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca")
        guard isCurrent(), apps.count == 1, let app = apps.first,
              result.appPID == app.processIdentifier else {
            var failed = result
            failed.outcome = "unverified"
            completion(failed)
            return
        }
        _ = app.activate(options: [.activateIgnoringOtherApps])
        func finish() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard isCurrent() else { return }
                var verified = result
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                    verified.outcome = "unverified"
                } else {
                    // Foreground activation is not evidence that the intended chat is selected.
                    verified.verification = "app-frontmost;chat-selection-unverified"
                }
                completion(verified)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard isCurrent() else { return }
            guard !app.isTerminated else {
                var failed = result
                failed.outcome = "unavailable"
                completion(failed)
                return
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier,
                  let url = app.bundleURL else { finish(); return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { opened, _ in
                DispatchQueue.main.async {
                    guard isCurrent() else { return }
                    guard opened?.processIdentifier == app.processIdentifier else {
                        var failed = result
                        failed.outcome = "unverified"
                        completion(failed)
                        return
                    }
                    finish()
                }
            }
        }
    }
}
