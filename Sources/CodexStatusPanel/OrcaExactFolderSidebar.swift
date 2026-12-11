import AppKit
import ApplicationServices
import Darwin
import Foundation

enum OrcaExactFolderSidebar {
    enum SearchFailure: String, Error {
        case listNotFound = "folder_sidebar_list_not_found"
        case scanIncomplete = "folder_sidebar_scan_incomplete"
        case rowNotVisible = "folder_sidebar_row_not_visible"
        case ambiguous = "folder_sidebar_row_ambiguous"
    }

    private static let containers: Set<String> = [
        "AXWindow", "AXGroup", "AXSplitGroup", "AXScrollArea", "AXWebArea",
        "AXList", "AXListBox", "AXListItem", "AXOutline", "AXUnknown", "AXRow",
        "AXLayoutArea", "AXLandmarkNavigation"
    ]

    struct Request: Equatable {
        let pid: pid_t
        let windowID: UInt32
        let workspaceID: String

        var rowID: String {
            // Orca 1.4.301 uses encodeURIComponent on host + "|" + workspace ID.
            "worktree-list-option-local%7Cfolder%3A" + workspaceID.dropFirst("folder:".count)
        }
    }

    static func parse(_ arguments: [String]) -> Request? {
        guard arguments.count == 9, arguments[1] == "--select-orca-folder",
              arguments[2] == "--pid", arguments[4] == "--window-id", arguments[6] == "--workspace",
              arguments[8] == "--authorize-exact-navigation",
              arguments[3].range(of: "^[0-9]{1,10}$", options: .regularExpression) != nil,
              arguments[5].range(of: "^[0-9]{1,10}$", options: .regularExpression) != nil,
              let pid = pid_t(arguments[3]), pid > 0,
              let windowID = UInt32(arguments[5]), windowID > 0,
              arguments[7].range(of: #"\Afolder:[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil else { return nil }
        return Request(pid: pid, windowID: windowID, workspaceID: arguments[7])
    }

    static func select(_ request: Request) -> String? {
        guard let application = NSRunningApplication(processIdentifier: request.pid), !application.isTerminated,
              application.bundleIdentifier == "com.stablyai.orca",
              application.bundleURL?.standardizedFileURL.path == "/Applications/Orca.app",
              application.bundleURL.flatMap({ Bundle(url: $0) })?
                .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == "1.4.301",
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return "folder_sidebar_unavailable"
        }
        guard AXIsProcessTrusted() else { return "native_window_permission_required" }
        typealias WindowNumber = @convention(c) (CFTypeRef, UnsafeMutablePointer<UInt32>) -> Int32
        let number = unsafeBitCast(symbol, to: WindowNumber.self)
        let app = AXUIElementCreateApplication(request.pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.9
        func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success ? value : nil
        }
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement], windows.count <= 16 else {
            return "folder_sidebar_unavailable"
        }
        let candidates = windows.filter { window in
            var id: UInt32 = 0
            return number(window, &id) == 0 && id == request.windowID
        }
        guard candidates.count == 1, let window = candidates.first else { return "folder_sidebar_unavailable" }
        let expected = request.rowID
        let result = findRow(in: window, expected: expected,
            withinDeadline: { ProcessInfo.processInfo.systemUptime < deadline },
            role: { attribute($0, kAXRoleAttribute) as? String },
            isWorkspace: { node in
                guard let url = attribute(node, kAXURLAttribute) as? URL else { return false }
                return OrcaExactNavigationCommand.rendererKind(urls: [url.absoluteString]) == "workspace"
            },
            isSidebarList: {
                (attribute($0, "AXDOMClassList") as? [String])?.contains("worktree-sidebar-scrollbar") == true
            },
            identifier: { node in
                var value: CFTypeRef?
                switch AXUIElementCopyAttributeValue(node, "AXDOMIdentifier" as CFString, &value) {
                case .success: return (value is String, value as? String)
                case .noValue, .attributeUnsupported: return (true, nil)
                default: return (false, nil)
                }
            },
            children: { node in
                var value: CFTypeRef?
                switch AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &value) {
                case .success: return value as? [AXUIElement]
                case .noValue, .attributeUnsupported: return []
                default: return nil
                }
            })
        let row: AXUIElement
        switch result {
        case .success(let node): row = node
        case .failure(let error): return error.rawValue
        }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(row, &actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true,
              (attribute(row, kAXEnabledAttribute) as? Bool) != false,
              (attribute(row, "AXDOMIdentifier") as? String) == expected,
              !application.isTerminated, ProcessInfo.processInfo.systemUptime < deadline else { return "folder_sidebar_unavailable" }
        return AXUIElementPerformAction(row, kAXPressAction as CFString) == .success
            ? nil : "folder_sidebar_press_unconfirmed"
    }

    // Looking up the list only reads its program-defined CSS class. Chat and
    // file-tree branches can exceed the discovery bounds without affecting it.
    // Once found, enumerate that list strictly to establish row uniqueness.
    static func findRow<Node>(in window: Node, expected: String, withinDeadline: () -> Bool,
                              role: (Node) -> String?, isWorkspace: (Node) -> Bool,
                              isSidebarList: (Node) -> Bool,
                              identifier: (Node) -> (read: Bool, value: String?),
                              children: (Node) -> [Node]?) -> Result<Node, SearchFailure> {
        var layer = [(node: window, inWorkspace: false)]
        var remainingDiscoveryNodes = 192
        for _ in 0..<24 {
            var lists: [Node] = []
            var branches: [(node: Node, inWorkspace: Bool)] = []
            for (node, inWorkspace) in layer {
                guard remainingDiscoveryNodes > 0, withinDeadline() else { return .failure(.scanIncomplete) }
                remainingDiscoveryNodes -= 1
                guard let nodeRole = role(node), containers.contains(nodeRole) else { continue }
                if nodeRole == "AXList" || nodeRole == "AXListBox" {
                    if inWorkspace && isSidebarList(node) { lists.append(node) }
                } else if nodeRole == "AXWebArea" {
                    if !inWorkspace && isWorkspace(node) { branches.append((node, true)) }
                } else {
                    branches.append((node, inWorkspace))
                }
            }
            if let list = lists.first {
                guard lists.count == 1 else { return .failure(.ambiguous) }
                return scanRows(in: list, expected: expected, withinDeadline: withinDeadline,
                                role: role, identifier: identifier, children: children)
            }
            layer = []
            for (node, inWorkspace) in branches {
                guard withinDeadline() else { return .failure(.scanIncomplete) }
                guard let descendants = children(node), descendants.count <= 48 else { continue }
                guard layer.count + descendants.count <= remainingDiscoveryNodes else {
                    return .failure(.scanIncomplete)
                }
                layer.append(contentsOf: descendants.map { ($0, inWorkspace) })
            }
            if layer.isEmpty { break }
        }
        return .failure(.listNotFound)
    }

    private static func scanRows<Node>(in list: Node, expected: String, withinDeadline: () -> Bool,
                                       role: (Node) -> String?, identifier: (Node) -> (read: Bool, value: String?),
                                       children: (Node) -> [Node]?) -> Result<Node, SearchFailure> {
        guard withinDeadline(), let rootChildren = children(list), rootChildren.count <= 384 else {
            return .failure(.scanIncomplete)
        }
        var queue = rootChildren.map { (node: $0, depth: 1) }
        var index = 0
        var match: Node?
        while index < queue.count {
            guard withinDeadline() else { return .failure(.scanIncomplete) }
            let (node, depth) = queue[index]
            index += 1
            guard let nodeRole = role(node) else { return .failure(.scanIncomplete) }
            // Chromium can expose sidebar options under several AX roles.
            if nodeRole == "AXWebArea" { continue }
            let id = identifier(node)
            guard id.read else { return .failure(.scanIncomplete) }
            if id.value == expected {
                guard match == nil else { return .failure(.ambiguous) }
                match = node
                // The matched element's descendants can repeat its DOM ID.
                continue
            }
            guard containers.contains(nodeRole) else { continue }
            guard let descendants = children(node),
                  descendants.isEmpty || (depth < 16 && queue.count + descendants.count <= 384) else {
                return .failure(.scanIncomplete)
            }
            queue.append(contentsOf: descendants.map { ($0, depth + 1) })
        }
        guard withinDeadline() else { return .failure(.scanIncomplete) }
        return match.map { .success($0) } ?? .failure(.rowNotVisible)
    }
}
