import AppKit
import Darwin
import Foundation

enum OrcaNavigationExperiment {
    static let environmentKey = "CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT"

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        (environment[environmentKey] ?? "1") == "1"
    }
}

enum OrcaNavigationPrompts {
    static func selection(hint: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "选择 Orca 聊天"
        alert.informativeText = "\(hint)\n\n自动选择仅适用于宿主窗口已处于目标工作区，无法确认具体窗口已选中。跨工作区请手动选择。升级不会取消旧版已经发出的请求。自动匹配会读取最多 8 个候选各 1 条尾历史，并复核匹配项；清单可能含最后回复。"
        alert.addButton(withTitle: "转到 Orca 手动选择")
        alert.addButton(withTitle: "在当前工作区选择聊天")
        alert.addButton(withTitle: "取消")
        return alert
    }

    static func result(_ result: OrcaNavigationResult, hint: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = result.outcome == "responded" ? "Orca 已响应，选中待核对" : "Orca 会话选择"
        alert.informativeText = "\(result.message)\n\n\(hint)"
        alert.addButton(withTitle: "转到 Orca 手动选择")
        alert.addButton(withTitle: "关闭")
        return alert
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
        deadlineUptime: TimeInterval? = nil,
        readDeadlineUptime: TimeInterval? = nil,
        wire: OrcaNavigationWire? = nil,
        isCancelled: () -> Bool = { false }
    ) -> NavigationCommandResult {
        let deadline = min(deadlineUptime ?? .greatestFiniteMagnitude,
                           ProcessInfo.processInfo.systemUptime + timeout)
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
        // Per-descriptor protection must precede launch and EVERY write, including the first payload.
        // Do not alter the process-wide SIGPIPE policy used by unrelated features.
        let controlFD = stdin.fileHandleForWriting.fileDescriptor
        let flags = fcntl(controlFD, F_GETFL)
        guard flags >= 0, fcntl(controlFD, F_SETNOSIGPIPE, 1) == 0,
              fcntl(controlFD, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return NavigationCommandResult(status: -1, output: Data(), failure: "unavailable", started: false)
        }
        do {
            try process.run()
        } catch {
            return NavigationCommandResult(status: -1, output: Data(), failure: "unavailable", started: false)
        }
        try? stdin.fileHandleForReading.close()
        var payload = input
        if wire != nil { payload.append(10) }
        var initialFailure: String?
        var offset = 0
        while offset < payload.count {
            if isCancelled() { initialFailure = "cancelled"; break }
            if ProcessInfo.processInfo.systemUptime >= deadline { initialFailure = "timedOut"; break }
            let count = payload.withUnsafeBytes { Darwin.write(controlFD, $0.baseAddress!.advanced(by: offset), payload.count - offset) }
            if count > 0 { offset += count; continue }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                var fd = pollfd(fd: controlFD, events: Int16(POLLOUT), revents: 0)
                _ = poll(&fd, 1, 20)
                continue
            }
            initialFailure = "unavailable"; break
        }
        if wire == nil || initialFailure != nil { try? stdin.fileHandleForWriting.close() }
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
            try? stdin.fileHandleForWriting.close()
        }
        var captured = Data()
        var pendingOutput = Data()
        var totalBytes = 0
        var failure: String? = initialFailure ?? (nonblocking ? nil : "unavailable")
        var terminalDeadline: TimeInterval?
        var buffer = [UInt8](repeating: 0, count: 8192)
        func writeControl(_ data: Data) throws {
            guard data.count <= 512 else { throw OrcaNavigationLease.Failure.unavailable }
            let written = data.withUnsafeBytes { Darwin.write(controlFD, $0.baseAddress, data.count) }
            guard written == data.count else { throw OrcaNavigationLease.Failure.unavailable }
        }
        func drain() {
            for (index, fd) in descriptors.enumerated() {
                while true {
                    let count = Darwin.read(fd, &buffer, buffer.count)
                    guard count > 0 else { break }
                    totalBytes += count
                    guard totalBytes <= maximumOutputBytes else { failure = "outputTooLarge"; return }
                    if index == 0 {
                        guard let wire else { captured.append(contentsOf: buffer.prefix(count)); continue }
                        pendingOutput.append(contentsOf: buffer.prefix(count))
                        while let newline = pendingOutput.firstIndex(of: 10) {
                            let line = pendingOutput.prefix(upTo: newline)
                            pendingOutput.removeSubrange(...newline)
                            if let frame = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                               frame["_panelControl"] as? Int == 2 {
                                do {
                                    try wire.handle(frame, write: writeControl)
                                } catch { failure = "stateUnavailable"; return }
                            } else { captured.append(line); captured.append(10) }
                        }
                    }
                }
            }
        }
        while true {
            if failure != nil { break }
            drain()
            if failure != nil { break }
            if wire?.owner.hasPendingTerminal == true, terminalDeadline == nil {
                terminalDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + 2)
            }
            do { try wire?.flushTerminal(write: writeControl) }
            catch { failure = "unavailable"; break } // ACK failure; committed evidence remains authoritative.
            if wire?.owner.hasPendingTerminal == true, let terminalDeadline,
               ProcessInfo.processInfo.systemUptime >= terminalDeadline { failure = "terminalPending"; break }
            if isCancelled() { failure = "cancelled"; break }
            if !process.isRunning { drain(); break }
            if ProcessInfo.processInfo.systemUptime >= deadline { failure = "timedOut"; break }
            if let readDeadlineUptime, ProcessInfo.processInfo.systemUptime >= readDeadlineUptime,
               wire?.granted != true { failure = "timedOut"; break }
            var fds = descriptors.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            _ = poll(&fds, nfds_t(fds.count), 20)
        }
        if failure != nil && process.isRunning {
            // Only kill this invocation. Never signal Orca, its agents, or any existing terminal.
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
        // Reaping a child never discards a trusted receipt. Use only the reserved cleanup time,
        // including on cancellation; each attempt is LOCK_NB and this never runs on the main thread.
        if let wire, wire.owner.hasPendingTerminal {
            let cleanupDeadline = terminalDeadline ?? min(deadline, ProcessInfo.processInfo.systemUptime + 2)
            for _ in 0..<100 {
                _ = try? wire.owner.commitTerminal()
                if !wire.owner.hasPendingTerminal { break }
                if ProcessInfo.processInfo.systemUptime >= cleanupDeadline { break }
                _ = poll(nil, 0, 20)
            }
            if wire.owner.hasPendingTerminal { failure = "terminalPending" }
        }
        captured.append(pendingOutput)
        return NavigationCommandResult(status: process.terminationStatus, output: captured, failure: failure, started: true)
    }
}

struct OrcaNavigationResult: Codable {
    struct Event: Codable {
        let method: String
        let stage: String
        let elapsedMs: Int
        let code: String
    }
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
    var events: [Event]?

    static func fromCommand(_ command: NavigationCommandResult, mayMutate: Bool) -> OrcaNavigationResult {
        // Process.run is not dispatch evidence. The owner reconciles after this child has been reaped.
        func failure(_ outcome: String) -> OrcaNavigationResult {
            OrcaNavigationResult(outcome: outcome, requestSent: false, mutationUncertain: false)
        }
        if let reason = command.failure { return failure(reason) }
        guard let decoded = try? JSONDecoder().decode(OrcaNavigationResult.self, from: command.output) else {
            return failure("invalidResponse")
        }
        if command.status != 0 && ["resolved", "responded"].contains(decoded.outcome) {
            return failure("invalidResponse")
        }
        if mayMutate, decoded.requestSent == nil || decoded.mutationUncertain == nil {
            return failure("invalidResponse")
        }
        return decoded
    }

    var diagnostic: OrcaNavigationResult {
        var safe = self
        safe.target = nil
        safe.runtimeID = nil
        safe.appPID = nil
        safe.version = nil
        safe.cause = nil
        return safe
    }

    var message: String {
        if outcome == "terminalPending" {
            return "已收到请求终态，但保护记录尚未保存，已阻止新的自动定位。请在 Orca 内手动选择；这不表示旧请求已取消。"
        }
        if mutationUncertain == true {
            return "上次请求结果未知，仍可能晚到执行。已阻止新的自动定位；换 runtime、PID 或重启面板都不能证明取消。请转到 Orca 手动选择。"
        }
        switch outcome {
        case "cancelled": return "已取消本次定位操作；已发出的请求不能据此判定取消。"
        case "superseded": return "这次手动选择已被更新的手动操作替代，未再次置前。"
        case "resolved": return "已核对会话身份，尚未发送导航。"
        case "responded": return "Orca 已响应，窗口选中待核对。仅请求宿主窗口，宿主不一定是当前窗口；跨工作区请在 Orca 内手动选择。"
        case "busy": return "正在处理一次定位，请稍后核对；不会追加导航请求。"
        case "mutationPending": return "先前请求结果未知，已阻止新的自动定位。请转到 Orca 手动选择；旧请求仍可能晚到。"
        case "stateUnavailable": return "无法安全读写定位保护记录，已停止自动定位。请转到 Orca 手动选择。"
        case "incompatibleClient": return "Orca 客户端未通过写前接口核验，未发送有效导航。请手动选择。"
        case "windowUnavailable", "windowChanged": return "Orca 宿主窗口不可用或已变化，未继续导航。请手动选择工作区和聊天。"
        case "ambiguous", "tooManyCandidates", "incompleteInventory": return "Orca 目标不唯一或清单不完整，未继续导航。"
        case "notFound", "targetClosed", "targetChanged", "tab_not_found": return "目标标签已关闭、移动或无法唯一匹配，未新建或恢复聊天。"
        case "experimentDisabled": return "实验定位已禁用，未读取定位历史或发送导航。可设置 CODEX_PANEL_ORCA_NAVIGATION_EXPERIMENT=1 启用。"
        case "privacyConsentRequired": return "未获得本次历史读取许可，未继续定位。匹配最多读取 8 个候选各 1 条尾历史，另复核匹配项；清单和详情也可能含最后回复。"
        case "timedOut", "runtime_timeout":
            if requestSent == true { return "本次等待已到截止；Orca 的响应及窗口选中情况仍需手动核对。" }
            return "本次定位等待超时，尚未获准发送导航。请手动选择，或稍后重新检查。"
        case "manualActivated": return "已请求将唯一运行中的 Orca 带到前台。请手动选择工作区和聊天；没有发送导航，旧请求也未被取消。"
        case "manualUnavailable": return "无法安全完成 Orca 手动接管，请用 macOS 应用切换器手动选择；本次没有发送导航。"
        default: return "未完成 Orca 聊天选择，请在 Orca 内手动核对。"
        }
    }
}

enum OrcaNavigationDiagnosticPolicy {
    static func mayStart(deadline: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool { now < deadline }
    static func exitCode(_ outcome: String) -> Int32 {
        switch outcome {
        case "resolved", "responded", "manualActivated": return 0
        case "cancelled": return 130
        case "timedOut", "runtime_timeout": return 124
        default: return 1
        }
    }
    static func afterCleanup(requested: OrcaNavigationResult, observed: OrcaNavigationResult) -> OrcaNavigationResult {
        if observed.outcome == "terminalPending" { return observed }
        if requested.outcome == "terminalPending" { return observed }
        guard ["cancelled", "timedOut"].contains(requested.outcome) else { return requested }
        var result = requested
        result.requestSent = observed.requestSent ?? false
        result.mutationUncertain = observed.mutationUncertain ?? false
        result.activationStage = observed.activationStage
        result.verification = observed.verification
        result.events = observed.events
        return result
    }
}

final class OrcaTaskNavigator {
    private let queue = DispatchQueue(label: "codex-panel.orca-navigation", qos: .userInitiated)
    private let lock = NSLock()
    private var generation = 0
    private var currentOwner: OrcaNavigationOwner?
    private var lastResult: OrcaNavigationResult?
    // Lives beyond child/foreground completion. All accesses and retries are on queue.
    private var recoveringOwners: [OrcaNavigationOwner] = []
    private var recoveryScheduled = false

    private func recoverTerminals() {
        recoveringOwners.removeAll { owner in
            _ = try? owner.commitTerminal()
            guard !owner.hasPendingTerminal else { return false }
            lastResult = owner.reconcileTerminal(lastResult ?? OrcaNavigationResult(outcome: "cancelled"))
            return true
        }
    }

    private func scheduleRecovery() {
        guard !recoveringOwners.isEmpty, !recoveryScheduled else { return }
        recoveryScheduled = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.recoveryScheduled = false
            self.recoverTerminals() // One nonblocking attempt per owner per batch; never new RPCs.
            self.scheduleRecovery()
        }
    }

    func invalidate() {
        lock.lock()
        generation += 1
        let owner = currentOwner
        lock.unlock()
        owner?.cancel()
    }

    func cancelAndWait(completion: @escaping (OrcaNavigationResult) -> Void) {
        invalidate()
        queue.async { [weak self] in
            self?.recoverTerminals()
            let result = self?.recoveringOwners.first?.pendingResult ?? self?.lastResult ?? OrcaNavigationResult(outcome: "cancelled", requestSent: false, mutationUncertain: false)
            DispatchQueue.main.async { completion(result) }
        }
    }

    func open(_ target: TaskProgressTarget, focus: Bool = true, allowHistoryRead: Bool = false,
              deadlineUptime: TimeInterval? = nil, completion: @escaping (OrcaNavigationResult) -> Void) {
        invalidate()
        let owner = OrcaNavigationOwner()
        let budget = OrcaNavigationBudget(deadlineUptime: deadlineUptime) // Starts at the click, before queueing.
        lock.lock()
        currentOwner = owner
        generation += 1
        let requestGeneration = generation
        lock.unlock()
        let isCurrent = { [weak self] () -> Bool in
            guard let self else { return false }
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.generation == requestGeneration
        }
        // Queueing does not cancel server work; the shared lease fences unresolved mutations.
        queue.async {
            self.recoverTerminals()
            if let pending = self.recoveringOwners.first?.pendingResult {
                DispatchQueue.main.async { if isCurrent() { completion(pending) } }
                return
            }
            let result = Self.perform(target, focus: focus, allowHistoryRead: allowHistoryRead, budget: budget, owner: owner, isCurrent: isCurrent)
            if owner.hasPendingTerminal {
                self.recoveringOwners.append(owner)
                self.scheduleRecovery()
            }
            self.lastResult = result
            DispatchQueue.main.async {
                guard isCurrent() else { return }
                completion(result)
            }
        }
    }

    static func perform(
        _ target: TaskProgressTarget,
        focus: Bool,
        allowHistoryRead: Bool = false,
        budget: OrcaNavigationBudget = OrcaNavigationBudget(),
        owner: OrcaNavigationOwner = OrcaNavigationOwner(),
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
        return submit(request, focus: focus, budget: budget, owner: owner, isCurrent: isCurrent) { request, cancellable, lease in
            guard let input = try? JSONSerialization.data(withJSONObject: request) else {
                return OrcaNavigationResult(outcome: "invalidRequest")
            }
            let result = NavigationCommand.run(
                executable: node, arguments: [script.path, app.path], input: input,
                timeout: max(0.01, budget.remaining),
                deadlineUptime: budget.start + 20,
                readDeadlineUptime: budget.start + 12,
                wire: OrcaNavigationWire(operation: request["operation"] as! String, budget: budget,
                                         owner: owner, lease: lease, mayMutate: !cancellable),
                isCancelled: { !isCurrent() || !owner.isCurrent }
            )
            return OrcaNavigationResult.fromCommand(result, mayMutate: !cancellable)
        }
    }

    static func submit(
        _ input: [String: Any], focus: Bool,
        stateDirectory: URL = OrcaNavigationLease.defaultDirectory,
        budget: OrcaNavigationBudget = OrcaNavigationBudget(),
        owner: OrcaNavigationOwner = OrcaNavigationOwner(),
        isCurrent: () -> Bool = { true },
        invoke: ([String: Any], Bool, OrcaNavigationLease?) -> OrcaNavigationResult
    ) -> OrcaNavigationResult {
        guard input["experimentalNavigation"] as? Bool == true else {
            return OrcaNavigationResult(outcome: "experimentDisabled", requestSent: false, mutationUncertain: false)
        }
        guard isCurrent() else { return OrcaNavigationResult(outcome: "cancelled") }
        guard budget.readRemaining > 0 else { return OrcaNavigationResult(outcome: "timedOut") }
        var focusResult = OrcaNavigationResult(outcome: "cancelled", requestSent: false, mutationUncertain: false)
        let lease: OrcaNavigationLease?
        do {
            lease = focus ? try OrcaNavigationLease(directory: stateDirectory) : nil
            if let lease, try !lease.prepare() {
                return OrcaNavigationResult(outcome: "mutationPending", mutationUncertain: true)
            }
        } catch OrcaNavigationLease.Failure.busy {
            return OrcaNavigationResult(outcome: "busy")
        } catch {
            return OrcaNavigationResult(outcome: "stateUnavailable")
        }
        var request = input
        request["operation"] = lease?.operation ?? owner.operation
        request["ownerProtocol"] = 2
        let resolved = invoke(request, true, lease)
        guard focus && resolved.outcome == "resolved", let expected = resolved.target,
              let runtimeID = resolved.runtimeID else { return resolved }
        guard isCurrent() else { return OrcaNavigationResult(outcome: "cancelled") }
        request["action"] = "focus"
        request["orcaSessionID"] = expected.orcaSessionID
        request["expected"] = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(expected))
        request["expectedRuntimeID"] = runtimeID
        guard budget.readRemaining > 0 else { return OrcaNavigationResult(outcome: "timedOut") }
        request["operation"] = lease?.operation
        focusResult = invoke(request, false, lease)
        if let lease { focusResult = owner.pendingResult ?? lease.reconcile(focusResult) }
        var events = (resolved.events ?? []) + (focusResult.events ?? [])
        events.append(OrcaNavigationResult.Event(method: "session.tabs.activate",
            stage: focusResult.activationStage ?? "notDispatched", elapsedMs: Int(budget.elapsed * 1000),
            code: focusResult.outcome))
        focusResult.events = events
        return focusResult
    }

    private final class ManualPermit {
        let lease: OrcaNavigationLease
        let generation: String
        init(directory: URL, clickUptime: TimeInterval) throws {
            lease = try OrcaNavigationLease(directory: directory, exclusiveOperation: false)
            generation = try lease.revokeBeforeManual(clickUptime: clickUptime)
        }
        func activate(candidates: () -> [() -> Bool]) -> OrcaNavigationResult {
            do {
                return try lease.afterRevocation(generation) {
                    let running = candidates()
                    guard running.count == 1, running[0]() else { return OrcaNavigationResult(outcome: "manualUnavailable", requestSent: false, mutationUncertain: false) }
                    return OrcaNavigationResult(outcome: "manualActivated", requestSent: false, mutationUncertain: false)
                }
            } catch OrcaNavigationLease.Failure.superseded {
                return OrcaNavigationResult(outcome: "superseded", requestSent: false, mutationUncertain: false)
            } catch { return OrcaNavigationResult(outcome: "manualUnavailable", requestSent: false, mutationUncertain: false) }
        }
    }

    private static func runningOrcaCandidates() -> [() -> Bool] {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca")
            .filter { !$0.isTerminated && $0.bundleURL != nil }
            .map { app in { app.activate(options: []) } }
    }

    func takeOverManually(
        stateDirectory: URL = OrcaNavigationLease.defaultDirectory,
        candidates: @escaping () -> [() -> Bool] = OrcaTaskNavigator.runningOrcaCandidates,
        deadlineUptime: TimeInterval? = nil,
        completion: @escaping (OrcaNavigationResult) -> Void
    ) {
        invalidate()
        let clickUptime = ProcessInfo.processInfo.systemUptime
        lock.lock(); let expected = generation; lock.unlock()
        let isCurrent = { [weak self] () -> Bool in
            guard let self else { return false }
            self.lock.lock(); defer { self.lock.unlock() }
            return self.generation == expected
        }
        queue.async {
            guard isCurrent() else { return }
            if let deadlineUptime, ProcessInfo.processInfo.systemUptime >= deadlineUptime {
                DispatchQueue.main.async { if isCurrent() { completion(OrcaNavigationResult(outcome: "timedOut", requestSent: false, mutationUncertain: false)) } }
                return
            }
            // The queue has already reaped this instance's child. Durable cross-process revocation runs off the UI thread.
            let permit: ManualPermit?
            let preparationFailure: String
            do { permit = try ManualPermit(directory: stateDirectory, clickUptime: clickUptime); preparationFailure = "manualUnavailable" }
            catch OrcaNavigationLease.Failure.superseded { permit = nil; preparationFailure = "superseded" }
            catch { permit = nil; preparationFailure = "manualUnavailable" }
            DispatchQueue.main.async {
                guard isCurrent() else { return }
                if let deadlineUptime, ProcessInfo.processInfo.systemUptime >= deadlineUptime {
                    completion(OrcaNavigationResult(outcome: "timedOut", requestSent: false, mutationUncertain: false)); return
                }
                completion(permit?.activate(candidates: candidates) ?? OrcaNavigationResult(outcome: preparationFailure, requestSent: false, mutationUncertain: false))
            }
        }
    }

    // Synchronous form for isolated diagnostics/self-tests. Product UI uses takeOverManually above.
    @discardableResult
    static func manualTakeover(
        stateDirectory: URL = OrcaNavigationLease.defaultDirectory,
        candidates: () -> [() -> Bool] = OrcaTaskNavigator.runningOrcaCandidates
    ) -> OrcaNavigationResult {
        do {
            let permit = try ManualPermit(directory: stateDirectory, clickUptime: ProcessInfo.processInfo.systemUptime)
            return permit.activate(candidates: candidates)
        } catch { return OrcaNavigationResult(outcome: "manualUnavailable", requestSent: false, mutationUncertain: false) }
    }
}
