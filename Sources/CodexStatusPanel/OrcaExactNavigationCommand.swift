import AppKit
import ApplicationServices
import Darwin
import Foundation

enum OrcaExactNavigationCommand {
    // Native window operations invoked by the task navigation helper.
    static func run(arguments: [String]) -> Int32? {
        let command = arguments.dropFirst().first
        if command == "--inspect-orca-windows" { return inspectOrcaWindows(arguments: arguments) }
        if command == "--activate-orca-process" { return activateOrcaProcess(arguments: arguments) }
        if command == "--select-orca-folder" {
            guard let request = OrcaExactFolderSidebar.parse(arguments) else {
                emit(["ok": false, "code": "folder_sidebar_invalid_request"])
                return 1
            }
            if let code = OrcaExactFolderSidebar.select(request) {
                emit(["ok": false, "code": code])
                return 1
            }
            emit(["ok": true, "pid": request.pid, "windowID": request.windowID, "workspaceID": request.workspaceID])
            return 0
        }
        return nil
    }

    private enum InvalidRequest: Error { case invalid }

    static func parseWindowInspection(arguments: [String]) throws -> pid_t {
        guard arguments.count == 4, arguments[1] == "--inspect-orca-windows",
              arguments[2] == "--pid", !arguments[3].isEmpty,
              arguments[3].allSatisfy({ $0.isASCII && $0.isNumber }),
              let pid = Int32(arguments[3]), pid > 0 else { throw InvalidRequest.invalid }
        return pid
    }

    static func rendererKind(urls: [String]) -> String {
        guard urls.count == 1 else { return "unknown" }
        switch urls[0] {
        case "file:///Applications/Orca.app/Contents/Resources/app.asar/out/renderer/index.html": return "workspace"
        case "file:///Applications/Orca.app/Contents/Resources/app.asar/out/renderer/popout.html": return "dashboard"
        default: return "unknown"
        }
    }

    private static func inspectOrcaWindows(arguments: [String]) -> Int32 {
        guard let pid = try? parseWindowInspection(arguments: arguments),
              let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated,
              application.bundleIdentifier == "com.stablyai.orca",
              application.bundleURL?.standardizedFileURL.path == "/Applications/Orca.app",
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            emit(["ok": false, "code": "native_window_metadata_unavailable"])
            return 1
        }
        guard AXIsProcessTrusted() else {
            emit(["ok": false, "code": "native_window_permission_required"])
            return 1
        }
        // macOS's AX-to-CGWindow bridge is private. Resolve it dynamically and
        // refuse unavailable/ambiguous evidence; never equate Electron IDs to CG IDs.
        typealias WindowNumber = @convention(c) (CFTypeRef, UnsafeMutablePointer<UInt32>) -> Int32
        let number = unsafeBitCast(symbol, to: WindowNumber.self)
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var windowValue: CFTypeRef?
        let windowError = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowValue)
        if windowError == .cannotComplete || (windowError == .success && (windowValue as? [AXUIElement])?.isEmpty == true) {
            emit(["ok": false, "code": "native_window_metadata_pending"])
            return 1
        }
        guard windowError == .success, let windows = windowValue as? [AXUIElement],
              !windows.isEmpty, windows.count <= 16 else {
            emit(["ok": false, "code": "native_window_metadata_unavailable"])
            return 1
        }
        var rows = [[String: Any]]()
        for window in windows {
            var windowID: UInt32 = 0
            guard number(window, &windowID) == 0, windowID > 0 else {
                emit(["ok": false, "code": "native_window_metadata_unavailable"])
                return 1
            }
            var urls = [String]()
            var pending: [(AXUIElement, Int)] = [(window, 0)]
            var visited = 0
            while !pending.isEmpty && visited < 64 {
                let (element, depth) = pending.removeFirst()
                visited += 1
                let role = attribute(element, kAXRoleAttribute) as? String ?? ""
                if role == "AXWebArea" {
                    if let url = attribute(element, kAXURLAttribute) as? URL { urls.append(url.absoluteString) }
                    else { urls.append("") }
                    // Never walk WebArea descendants or request titles/values/text.
                } else if depth < 8 && ["AXWindow", "AXGroup", "AXScrollArea"].contains(role) {
                    if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
                        guard children.count <= 64, pending.count + children.count <= 64 else {
                            pending.removeAll(); urls.removeAll(); break
                        }
                        pending.append(contentsOf: children.map { ($0, depth + 1) })
                    }
                }
            }
            let kind = pending.isEmpty ? rendererKind(urls: urls) : "unknown"
            rows.append(["windowID": Int(windowID), "kind": kind])
        }
        guard !application.isTerminated else {
            emit(["ok": false, "code": "native_window_metadata_unavailable"])
            return 1
        }
        emit(["ok": true, "source": "native_ax_surface_url", "pid": Int(pid),
              "bundleID": "com.stablyai.orca", "windows": rows])
        return 0
    }

    static func parseActivation(arguments: [String]) throws -> pid_t {
        guard [5, 7].contains(arguments.count), arguments[1] == "--activate-orca-process",
              arguments[2] == "--pid", arguments[4] == "--authorize-exact-navigation",
              !arguments[3].isEmpty, arguments[3].allSatisfy({ $0.isASCII && $0.isNumber }),
              let pid = Int32(arguments[3]), pid > 0 else { throw InvalidRequest.invalid }
        if arguments.count == 7 {
            guard arguments[5] == "--from-pid", !arguments[6].isEmpty,
                  arguments[6].allSatisfy({ $0.isASCII && $0.isNumber }),
                  let source = Int32(arguments[6]), source > 0 else { throw InvalidRequest.invalid }
        }
        return pid
    }

    private static func activateOrcaProcess(arguments: [String]) -> Int32 {
        guard let pid = try? parseActivation(arguments: arguments),
              let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated,
              application.bundleIdentifier == "com.stablyai.orca",
              application.bundleURL?.standardizedFileURL.path == "/Applications/Orca.app" else {
            emit(["activationAccepted": false])
            return 1
        }
        let accepted: Bool
        if #available(macOS 14.0, *) {
            if arguments.count == 7 {
                guard let sourcePID = Int32(arguments[6]),
                      let source = NSRunningApplication(processIdentifier: sourcePID), !source.isTerminated,
                      source.bundleIdentifier == "io.github.mayday-materials.codex-status-panel",
                      source.bundleURL?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL else {
                    emit(["activationAccepted": false])
                    return 1
                }
                accepted = application.activate(from: source, options: [])
            } else {
                accepted = application.activate(options: [])
            }
        } else {
            accepted = application.activate(options: [.activateIgnoringOtherApps])
        }
        emit(["activationAccepted": accepted, "pid": Int(pid)])
        return accepted ? 0 : 1
    }

    private static func emit(_ object: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { print(text) }
    }
}
