import AppKit
import Dispatch
import Foundation

final class OrcaTaskTitleReader {
    struct Titles: Equatable {
        var bySessionID: [String: String] = [:]
        var byThreadID: [String: String] = [:]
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
            }
            let agents: [Agent]
        }
        let ok: Bool
        let result: Result?
    }

    private let loadData: () -> Data?
    private var cachedTitles = Titles()
    private var nextRefreshAt = Date.distantPast

    init(loadData: @escaping () -> Data? = OrcaTaskTitleReader.loadLocalAgents) {
        self.loadData = loadData
    }

    func read(at now: Date) -> Titles {
        guard now >= nextRefreshAt else { return cachedTitles }
        nextRefreshAt = now.addingTimeInterval(15)
        if let data = loadData(), let titles = Self.titles(from: data) {
            cachedTitles = titles
        }
        return cachedTitles
    }

    static func titles(from data: Data) -> Titles? {
        guard data.count <= 4 * 1_048_576,
              let response = try? JSONDecoder().decode(Response.self, from: data),
              response.ok, let result = response.result
        else { return nil }
        var titles = Titles()
        var threadTitles: [String: Set<String>] = [:]
        for agent in result.agents {
            guard agent.agent == "codex", agent.kind == "chat", agent.hostId == "local",
                  !agent.orcaSessionId.isEmpty, agent.orcaSessionId.utf8.count <= 128,
                  agent.orcaSessionId.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
                  let title = agent.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty
            else { continue }
            let titleValue = String(title.prefix(80))
            titles.bySessionID[agent.orcaSessionId.lowercased()] = titleValue
            if let rawID = agent.threadId,
               let threadID = UUID(uuidString: rawID)?.uuidString.lowercased() {
                threadTitles[threadID, default: []].insert(titleValue)
            }
        }
        // 同一 Codex 线程在多个标签中标题不一致时，不猜测用户指的是哪个标签。
        titles.byThreadID = threadTitles.compactMapValues { $0.count == 1 ? $0.first : nil }
        return titles
    }

    private static func loadLocalAgents() -> Data? {
        guard let appURL = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.stablyai.orca"
        ).first?.bundleURL else { return nil }
        let executable = appURL.appendingPathComponent("Contents/Resources/bin/orca")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }

        let process = Process()
        let pipe = Pipe()
        let node = appURL.appendingPathComponent("Contents/Helpers/Orca Agents.app/Contents/MacOS/Orca Agents")
        let resources = appURL.appendingPathComponent("Contents/Resources")
        let client = resources.appendingPathComponent("app.asar.unpacked/out/cli/runtime/client.js")
        if FileManager.default.isExecutableFile(atPath: node.path),
           FileManager.default.fileExists(atPath: client.path) {
            process.executableURL = node
            process.arguments = ["-e", localTitlesScript, resources.path]
            process.standardError = FileHandle.standardError
        } else {
            process.executableURL = executable
            process.arguments = ["agent", "list", "--environment", "local", "--json"]
            process.standardError = FileHandle.nullDevice
        }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "ORCA_CLI_COMMAND")
        environment.removeValue(forKey: "ORCA_CLI_HANDOFF")
        environment.removeValue(forKey: "NODE_OPTIONS")
        environment.removeValue(forKey: "NODE_REPL_EXTERNAL_MODULE")
        process.environment = environment
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            fputs("task-titles: 无法查询 Orca 标题：\(error.localizedDescription)\n", stderr)
            return nil
        }

        // 仅终止本次只读 CLI 子进程，不让 Orca 响应异常拖住任务刷新。
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: timeout)
        defer {
            timeout.cancel()
            try? pipe.fileHandleForReading.close()
        }
        var data = Data()
        while let chunk = try? pipe.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
            data.append(chunk)
            if data.count > 4 * 1_048_576 {
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
                fputs("task-titles: Orca 标题响应过大，使用任务正文\n", stderr)
                return nil
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            fputs("task-titles: Orca 标题查询未完成，保留已有标题\n", stderr)
            return nil
        }
        return data
    }

    // shortcut: 普通聊天的线程关联依赖 Orca 随包的只读接口；有公开 CLI 字段后改用 CLI。
    private static let localTitlesScript = #"""
    const { RuntimeClient } = require(process.argv[1] + "/app.asar.unpacked/out/cli/runtime/client.js");
    const client = new RuntimeClient(undefined, 1500, null, null);
    (async () => {
        const response = await client.call("agent.list", {});
        const agents = response.result.agents
            .filter(a => a.agent === "codex" && a.kind === "chat" && a.hostId === "local")
            .map(a => ({ orcaSessionId: a.orcaSessionId, kind: a.kind,
                agent: a.agent, hostId: a.hostId, title: a.title }));
        let unavailable = 0;
        await Promise.all(agents.map(async agent => {
            try {
                const history = await client.call("agentSession.history", {
                    sessionId: agent.orcaSessionId, direction: "tail", limit: 1
                });
                if (history.result.ok === true && history.result.page?.sessionId === agent.orcaSessionId
                    && history.result.providerSession?.key === "session_id") {
                    agent.threadId = history.result.providerSession.id;
                }
            } catch { unavailable += 1; }
        }));
        if (unavailable) console.error(`task-titles: ${unavailable} Orca thread lookups unavailable; using fallback titles`);
        process.stdout.write(JSON.stringify({ ok: true, result: { agents } }));
    })().catch(() => {
        console.error("task-titles: cannot read local Orca titles; keeping cached titles");
        process.exitCode = 1;
    });
    """#
}
