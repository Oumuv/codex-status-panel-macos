import AppKit
import Foundation

enum OrcaExactTaskNavigation {
    private static let queue = DispatchQueue(label: "panel.orca-exact-navigation")
    private static let lock = NSLock()
    private static var inFlight = false

    static func openTask(threadID: String?, completion: @escaping (ExactOrcaNavigationOutcome) -> Void) {
        lock.lock()
        guard !inFlight else {
            lock.unlock()
            DispatchQueue.main.async { completion(.failed(code: "navigation_in_progress", mayHaveSent: false)) }
            return
        }
        inFlight = true
        lock.unlock()
        queue.async {
            defer {
                lock.lock()
                inFlight = false
                lock.unlock()
            }
            let nodePaths = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
            guard let path = nodePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
                  let resourceURL = Bundle.main.resourceURL else {
                finish(.failed(code: "node_unavailable", mayHaveSent: false), completion: completion)
                return
            }
            let helper = resourceURL.appendingPathComponent("orca-exact-navigation/probe.cjs")
            guard FileManager.default.fileExists(atPath: helper.path) else {
                finish(.failed(code: "helper_unavailable", mayHaveSent: false), completion: completion)
                return
            }
            let client = OrcaExactNavigationClient(node: URL(fileURLWithPath: path), helper: helper,
                activationSourcePID: ProcessInfo.processInfo.processIdentifier)
            let started = ProcessInfo.processInfo.systemUptime
            let outcome = client.navigateTask(threadID: threadID)
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            fputs("Orca exact navigation timing: total_ms=\(elapsed)\n", stderr)
            finish(outcome, completion: completion)
        }
    }

    private static func finish(_ outcome: ExactOrcaNavigationOutcome,
                               completion: @escaping (ExactOrcaNavigationOutcome) -> Void) {
        // Fixed or validated codes only; never log a response, chat data or user paths.
        if case .failed(let code, let mayHaveSent, let context) = outcome {
            fputs("Orca exact navigation stopped: \(code)\n", stderr)
            if let context { fputs("\(context.logLine(mayHaveSent: mayHaveSent))\n", stderr) }
        }
        DispatchQueue.main.async { completion(outcome) }
    }
}
