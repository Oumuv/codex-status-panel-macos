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
            showFeedback(.accessibilityPermission)
            return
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
        showFeedback(.navigation(message))
    }

    private func showFeedback(_ content: OrcaExactNavigationFeedbackView.Content) {
        dismissFeedback()
        let point = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) })
            ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let view = OrcaExactNavigationFeedbackView(content: content, maximumWidth: bounds.width)
        let size = view.frame.size
        let origin = NSPoint(x: max(bounds.minX, min(point.x - size.width / 2, bounds.maxX - size.width)),
                             y: max(bounds.minY, min(point.y - size.height - 14, bounds.maxY - size.height)))
        let panel = NSPanel(contentRect: NSRect(origin: origin, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
        panel.contentView = view
        feedbackPanel = panel
        panel.orderFrontRegardless()
        let dismissal = DispatchWorkItem { [weak self] in self?.dismissFeedback() }
        feedbackDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: dismissal)
    }
}

final class OrcaExactNavigationFeedbackView: NSView {
    enum Content {
        case accessibilityPermission
        case navigation(String)
    }

    private let badgeRect: NSRect
    private let accentColor = NSColor(srgbRed: 0.36, green: 0.80, blue: 1, alpha: 1)

    init(content: Content, maximumWidth: CGFloat = 288) {
        let title: String
        let message: String
        let symbol: String
        switch content {
        case .accessibilityPermission:
            title = "需要辅助功能权限"
            message = "系统设置 → 隐私与安全性 → 辅助功能\n开启「Codex 状态面板」后重试。"
            symbol = "accessibility"
        case .navigation(let detail):
            title = "Orca 会话定位"
            message = detail
            symbol = "info.circle"
        }

        let width = min(288, maximumWidth)
        let padding: CGFloat = 13
        let badgeSize: CGFloat = 30
        let textX = padding + badgeSize + 10
        let textWidth = width - textX - padding
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.textColor = .white.withAlphaComponent(0.96)
        let headingHeight = ceil(heading.intrinsicContentSize.height)

        let body = NSTextField(wrappingLabelWithString: message)
        body.font = .systemFont(ofSize: 12)
        body.textColor = .white.withAlphaComponent(0.80)
        let bodyHeight = ceil(body.sizeThatFits(NSSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        let lineGap: CGFloat = 4
        let height = 2 * padding + max(badgeSize, headingHeight + lineGap + bodyHeight)
        badgeRect = NSRect(x: padding, y: height - padding - badgeSize, width: badgeSize, height: badgeSize)

        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))

        heading.frame = NSRect(x: textX, y: height - padding - headingHeight,
                               width: textWidth, height: headingHeight)
        body.frame = NSRect(x: textX, y: heading.frame.minY - lineGap - bodyHeight,
                            width: textWidth, height: bodyHeight)
        addSubview(heading)
        addSubview(body)

        let icon = NSImageView(frame: badgeRect.insetBy(dx: 6, dy: 6))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        icon.contentTintColor = accentColor
        addSubview(icon)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 14, yRadius: 14)
        NSColor(srgbRed: 0.045, green: 0.06, blue: 0.105, alpha: 0.98).setFill()
        card.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke()
        card.stroke()

        let badge = NSBezierPath(roundedRect: badgeRect, xRadius: 9, yRadius: 9)
        accentColor.withAlphaComponent(0.14).setFill()
        badge.fill()
        accentColor.withAlphaComponent(0.30).setStroke()
        badge.stroke()
    }
}
