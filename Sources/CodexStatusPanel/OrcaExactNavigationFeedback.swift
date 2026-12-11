import AppKit
import Foundation

final class OrcaExactNavigationFeedback {
    private static let shared = OrcaExactNavigationFeedback()
    private var inFlight = false
    private var feedbackPanel: NSPanel?
    private var feedbackDismissal: DispatchWorkItem?

    // Resolve the current provider identity afresh for every click. No manual
    // binding, persistent preference, title match or legacy Orca ID is consumed.
    static func openTask(threadID: String?) {
        let owner = shared
        guard !owner.inFlight else { owner.showFeedback("上一次定位仍在进行，请稍候。"); return }
        owner.prepareCooperativeActivation()
        owner.inFlight = true
        owner.dismissFeedback()
        OrcaExactTaskNavigation.openTask(threadID: threadID) { [weak owner] outcome in
            owner?.complete(outcome)
        }
    }

    private func prepareCooperativeActivation() {
        if #available(macOS 14.0, *) {
            let applications = NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca")
                .filter { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == "/Applications/Orca.app" }
            if applications.count == 1 { NSApp.yieldActivation(to: applications[0]) }
        }
    }

    private func complete(_ outcome: ExactOrcaNavigationOutcome) {
        inFlight = false
        dismissFeedback()
        switch outcome {
        case .requiresVisualConfirmation:
            break
        case .selectedButForegroundUnconfirmed:
            showFeedback("已选择聊天，未确认窗口置前。请查看 Orca。")
        case .failed(let code, let mayHaveSent, _):
            setFailureDetail(code, mayHaveSent: mayHaveSent)
        }
    }

    private func setFailureDetail(_ code: String, mayHaveSent: Bool) {
        let message: String
        switch code {
        case "window_ownership_unproven":
            message = "无法确认唯一的 Orca 工作区主窗口；请检查是否有额外工作区窗口或对话框。"
        case "native_window_metadata_unavailable", "native_window_metadata_pending",
             "native_window_metadata_timeout", "window_inventory_changed":
            message = "暂时无法核实 Orca 窗口身份，可能正在恢复窗口。请稍后重试。"
        case "native_window_permission_required":
            message = "请在系统设置的辅助功能中开启「Codex 状态面板」。"
        case "workspace_selector_not_found":
            message = "Orca 无法用此任务的工作区 ID 切换工作区。"
        case "folder_sidebar_row_not_visible":
            message = "Orca 侧栏未显示目标文件夹。请展开所属项目组，滚动到该文件夹后重试。"
        case "folder_sidebar_list_not_found":
            message = "无法找到 Orca 的工作区列表。请打开工作区侧栏后重试。"
        case "folder_sidebar_scan_incomplete":
            message = "暂时无法完整检查 Orca 工作区列表，请稍后重试。"
        case "folder_sidebar_row_ambiguous", "folder_sidebar_unavailable", "folder_sidebar_invalid_request":
            message = "无法从 Orca 侧栏确认这个文件夹的位置。"
        case "folder_sidebar_press_unconfirmed":
            message = "已尝试切换文件夹，未能确认 Orca 的响应。"
        case "folder_open_plugin_unavailable":
            message = "Orca 侧栏未显示目标文件夹，且定位插件不可用。请展开所属项目组，滚动到该文件夹后重试。"
        case "folder_open_plugin_unconfirmed":
            message = "Orca 文件夹定位插件未能确认切换结果。"
        case "chat_tab_not_found":
            message = "Orca 在切换时找不到目标聊天标签。"
        case "session_tab_not_unique", "task_place_not_unique":
            message = "当前无法确认唯一的目标聊天标签。"
        case "selector_not_found":
            message = "Orca 未能识别这次定位请求中的目标。"
        case "exact_tab_not_active":
            message = "Orca 尚未确认切到目标聊天，请稍后重试。"
        case "invalid_session_id", "missing_session_id":
            message = "此任务缺少有效的会话身份，暂时无法确认对应聊天。"
        case "task_identity_not_found", "task_identity_not_unique", "invalid_task_thread_id":
            message = "未找到此任务唯一对应的当前 Orca 聊天；可能已经关闭或会话已被替换。"
        case "task_identity_unavailable":
            message = "暂时无法读取 Orca 的会话身份信息。请确认 Orca 正在运行。"
        case "task_identity_changed", "task_identity_transition", "task_identity_unsettled", "task_identity_head_unproven":
            message = "此任务的会话身份正在变化，本次定位已停止。请稍后重试。"
        case "orca_cli_unavailable":
            message = "未找到 Orca 自带的命令行工具，请检查 Orca.app 是否位于「应用程序」。"
        case "runtime_unavailable", "runtime_restarting", "runtime_changed", "runtime_status_failed":
            message = "暂时无法确认 Orca 的运行状态。请在 Orca 打开后重试。"
        case "runtime_access_denied":
            message = "面板暂时无法连接本机 Orca。"
        case "orca_runtime_client_unavailable", "orca_runtime_pin_unavailable", "orca_navigation_api_unavailable",
             "runtime_id_missing", "inventory_shape_invalid", "task_place_unproven", "publication_epoch_missing",
             "snapshot_version_invalid":
            message = "当前 Orca 未提供面板可核实的定位接口，请在 Orca 中打开目标聊天。"
        case "node_unavailable":
            message = "Orca 会话定位需要 Node.js，目前没有找到可用程序。"
        case "navigation_in_progress":
            message = "上一次定位仍在进行，请稍后再点。"
        default:
            message = mayHaveSent
                ? "已发出定位请求，未能核实最终显示。请查看 Orca 当前画面。"
                : "当前无法确认此任务对应聊天的位置。请确认聊天仍然打开。"
        }
        showFeedback(message)
    }

    private func dismissFeedback() {
        feedbackDismissal?.cancel()
        feedbackDismissal = nil
        feedbackPanel?.orderOut(nil)
        feedbackPanel = nil
    }

    // A short, noninteractive explanation beside the click. Never activate the
    // panel app, enter a modal loop, take keyboard focus or inspect Orca content.
    private func showFeedback(_ message: String) {
        dismissFeedback()
        let point = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) })
            ?? NSScreen.main else { return }
        let size = NSSize(width: 310, height: 78)
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let origin = NSPoint(x: max(bounds.minX, min(point.x - size.width / 2, bounds.maxX - size.width)),
                             y: max(bounds.minY, min(point.y - size.height - 14, bounds.maxY - size.height)))
        let panel = NSPanel(contentRect: NSRect(origin: origin, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
        let view = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        view.material = .popover
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        view.layer?.masksToBounds = true
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 13)
        label.frame = NSRect(x: 14, y: 12, width: size.width - 28, height: size.height - 24)
        view.addSubview(label)
        panel.contentView = view
        feedbackPanel = panel
        panel.orderFrontRegardless()
        let dismissal = DispatchWorkItem { [weak self] in self?.dismissFeedback() }
        feedbackDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: dismissal)
    }
}
