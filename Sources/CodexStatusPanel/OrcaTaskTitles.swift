import AppKit
import Foundation

final class OrcaTaskTitleReader {
    struct Titles: Equatable {
        var bySessionID: [String: String] = [:]
        var byThreadID: [String: String] = [:]
        var threadIDsBySessionID: [String: String] = [:]
        var lookupFailedSessionIDs: Set<String> = []
        var runtimeID: String?
        var failureCodes: [String: Int] = [:]
    }

    private struct Response: Decodable {
        struct Result: Decodable {
            struct Agent: Decodable {
                let orcaSessionId: String
                let kind: String
                let agent: String
                let hostId: String?
                let title: String?
                let threadId: String?
                let threadLookupFailed: Bool?
            }
            let agents: [Agent]
            let runtimeID: String?
            let truncated: Bool?
            let failureCodes: [String: Int]?
        }
        let ok: Bool
        let result: Result?
    }

    private let loadData: () -> Data?
    private var cachedTitles = Titles()
    private var nextRefreshAt = Date.distantPast
    private var verifiedAt: [String: Date] = [:]
    private var lastFailureSummary = ""

    init(loadData: @escaping () -> Data? = OrcaTaskTitleReader.loadLocalAgents) {
        self.loadData = loadData
    }

    func read(at now: Date) -> Titles {
        guard now >= nextRefreshAt else { return cachedTitles }
        nextRefreshAt = now.addingTimeInterval(15)
        if let data = loadData(), var titles = Self.titles(from: data) {
            let summary = titles.failureCodes.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            if summary != lastFailureSummary && !summary.isEmpty {
                fputs("task-titles: 部分线程关联查询失败（\(summary)）；仅限时复用同实例已验证关联\n", stderr)
            }
            lastFailureSummary = summary
            var nextVerifiedAt: [String: Date] = [:]
            for id in titles.threadIDsBySessionID.keys { nextVerifiedAt[id] = now }
            // A transient read failure may reuse a recent binding, never another runtime or a closed session.
            if let runtimeID = titles.runtimeID, runtimeID == cachedTitles.runtimeID {
                for id in titles.lookupFailedSessionIDs {
                    guard let threadID = cachedTitles.threadIDsBySessionID[id],
                          let verified = verifiedAt[id], now.timeIntervalSince(verified) <= 60
                    else { continue }
                    titles.threadIDsBySessionID[id] = threadID
                    nextVerifiedAt[id] = verified
                }
            }
            titles.byThreadID = Self.threadTitles(in: titles)
            verifiedAt = nextVerifiedAt
            cachedTitles = titles
        }
        return cachedTitles
    }

    static func titles(from data: Data) -> Titles? {
        guard data.count <= 4 * 1_048_576,
              let response = try? JSONDecoder().decode(Response.self, from: data),
              response.ok, let result = response.result, result.truncated != true
        else { return nil }
        var titles = Titles()
        titles.runtimeID = result.runtimeID
        titles.failureCodes = (result.failureCodes ?? [:]).filter {
            $0.key.range(of: #"^[a-zA-Z_]{1,80}$"#, options: .regularExpression) != nil && (1...10_000).contains($0.value)
        }
        var sessionTitles: [String: Set<String>] = [:]
        var sessionThreads: [String: Set<String>] = [:]
        for agent in result.agents {
            guard agent.agent == "codex", agent.kind == "chat", agent.hostId == "local",
                  let sessionID = normalizedSessionID(agent.orcaSessionId),
                  let title = agent.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty
            else { continue }
            let titleValue = String(title.prefix(80))
            sessionTitles[sessionID, default: []].insert(titleValue)
            if agent.threadLookupFailed == true { titles.lookupFailedSessionIDs.insert(sessionID) }
            if let rawID = agent.threadId,
               let threadID = UUID(uuidString: rawID)?.uuidString.lowercased() {
                sessionThreads[sessionID, default: []].insert(threadID)
            }
        }
        titles.bySessionID = sessionTitles.compactMapValues { $0.count == 1 ? $0.first : nil }
        for (id, threads) in sessionThreads where threads.count == 1 && titles.bySessionID[id] != nil {
            titles.threadIDsBySessionID[id] = threads.first
            titles.lookupFailedSessionIDs.remove(id)
        }
        titles.byThreadID = threadTitles(in: titles)
        return titles
    }

    static func normalizedSessionID(_ value: String) -> String? {
        guard value.range(of: #"^[A-Za-z0-9_-]{8,128}$"#, options: .regularExpression) != nil else { return nil }
        return UUID(uuidString: value)?.uuidString.lowercased() ?? value
    }

    private static func threadTitles(in titles: Titles) -> [String: String] {
        var threadTitles: [String: Set<String>] = [:]
        for (id, threadID) in titles.threadIDsBySessionID {
            guard let title = titles.bySessionID[id] else { continue }
            threadTitles[threadID, default: []].insert(title)
        }
        // 同一 Codex 线程在多个标签中标题不一致时，不猜测用户指的是哪个标签。
        return threadTitles.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    private static func loadLocalAgents() -> Data? {
        guard let appURL = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.stablyai.orca"
        ).first?.bundleURL else { return nil }
        let executable = appURL.appendingPathComponent("Contents/Resources/bin/orca")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }

        let node = appURL.appendingPathComponent("Contents/Helpers/Orca Agents.app/Contents/MacOS/Orca Agents")
        let resources = appURL.appendingPathComponent("Contents/Resources")
        let client = resources.appendingPathComponent("app.asar.unpacked/out/cli/runtime/client.js")
        let executableURL: URL
        let arguments: [String]
        if FileManager.default.isExecutableFile(atPath: node.path),
           FileManager.default.fileExists(atPath: client.path) {
            guard let script = Bundle.main.url(forResource: "orca-task-titles", withExtension: "cjs") else { return nil }
            executableURL = node
            arguments = [script.path, resources.path]
        } else {
            executableURL = executable
            arguments = ["agent", "list", "--environment", "local", "--json"]
        }
        let result = NavigationCommand.run(executable: executableURL, arguments: arguments,
                                           timeout: 2, maximumOutputBytes: 4 * 1_048_576)
        guard result.failure == nil, result.status == 0 else {
            fputs("task-titles: Orca 标题查询未完成，保留已有标题（\(result.failure ?? "clientFailure")）\n", stderr)
            return nil
        }
        return result.output
    }
}
