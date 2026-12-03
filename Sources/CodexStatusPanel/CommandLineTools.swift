// 命令行诊断、预览渲染和轻量自测入口。
// 这些函数最终都会调用 exit，因此返回 Never，表示它们不会回到调用位置继续执行。

import AppKit
import CoreGraphics
import Darwin
import Dispatch
import Foundation

func runOrcaNavigationSelfTest() -> Never {
    var failures: [String] = []
    var checks = 0
    func check(_ name: String, _ condition: Bool) {
        checks += 1
        if !condition { failures.append(name) }
    }
    let echo = NavigationCommand.run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["navigation"])
    check("stdout", echo.status == 0 && String(data: echo.output, encoding: .utf8) == "navigation\n")
    let start = ProcessInfo.processInfo.systemUptime
    let timeout = NavigationCommand.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.1)
    check("timeout", timeout.failure == "timedOut" && ProcessInfo.processInfo.systemUptime - start < 2)
    let cancelled = NavigationCommand.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], isCancelled: { true })
    check("cancellation", cancelled.failure == "cancelled")
    let overflow = NavigationCommand.run(executable: URL(fileURLWithPath: "/usr/bin/yes"), arguments: [], maximumOutputBytes: 1024)
    check("output-bound", overflow.failure == "outputTooLarge")
    let errorOutput = NavigationCommand.run(executable: URL(fileURLWithPath: "/usr/bin/perl"), arguments: ["-e", "print STDERR 'x' x 32000; print 'ok'"])
    check("stderr-drained", errorOutput.status == 0 && String(data: errorOutput.output, encoding: .utf8) == "ok")
    check("invalid-json", (try? JSONDecoder().decode(OrcaNavigationResult.self, from: Data("invalid".utf8))) == nil)
    let first = TaskProgressTarget(threadID: "00000000-0000-4000-8000-000000000001", client: .orca,
                                   workingDirectory: "/fixture", rolloutPath: "", orcaSessionID: "first")
    let second = TaskProgressTarget(threadID: "00000000-0000-4000-8000-000000000002", client: .orca,
                                    workingDirectory: "/fixture", rolloutPath: "", orcaSessionID: "second")
    let items = TaskProgressSnapshot.displaying([
        TaskProgressItem(title: "same title", kind: .running, target: first),
        TaskProgressItem(title: "same title", kind: .running, target: second),
    ]).items
    check("same-title-identities", items.count == 2 && items[0].target?.orcaSessionID != items[1].target?.orcaSessionID)
    check("explicit-native-chat", TaskWindowNavigator.usesOrcaChatNavigation(for: first))
    let terminal = TaskProgressTarget(threadID: first.threadID, client: .cli,
                                     workingDirectory: "/fixture", rolloutPath: "", orcaSessionID: first.orcaSessionID)
    check("terminal-session-hint-does-not-reroute", !TaskWindowNavigator.usesOrcaChatNavigation(for: terminal))
    let stateDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("orca-state-self-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: stateDirectory); try? FileManager.default.removeItem(atPath: stateDirectory.path + ".anchor") }
    do {
        let lease = try OrcaNavigationLease(directory: stateDirectory)
        check("empty-record-admitted", try lease.prepare())
        try lease.markUnknown()
        check("unknown-blocks-retry", try !lease.prepare())
        let unknown = lease.reconcile(OrcaNavigationResult(outcome: "timedOut"))
        check("unknown-survives-helper-failure", unknown.requestSent == true && unknown.mutationUncertain == true)
        try lease.markResponded()
        try lease.markResponded()
        check("repeated-terminal-is-idempotent", try lease.prepare())
        let click = ProcessInfo.processInfo.systemUptime
        let token = UUID().uuidString
        let accepted = try lease.revokeBeforeManual(clickUptime: click, token: token)
        check("manual-token-replay-is-idempotent", try lease.revokeBeforeManual(clickUptime: click, token: token) == accepted)
        do { _ = try lease.revokeBeforeManual(clickUptime: click - 0.001); check("old-manual-superseded", false) }
        catch OrcaNavigationLease.Failure.superseded { check("old-manual-superseded", true) }
        let responded = lease.reconcile(OrcaNavigationResult(outcome: "invalidResponse"))
        check("response-not-ui-selection", responded.outcome == "responded" && responded.verification == "host-rpc-response;ui-unconfirmed")
        check("reliable-response-retired-under-lock", try lease.prepare())
        try lease.markUnknown()
        let owner = OrcaNavigationOwner()
        try owner.receiveTerminal("responded", lease: lease)
        check("terminal-receipt-awaits-commit", owner.hasPendingTerminal && owner.pendingResult?.outcome == "terminalPending")
        try owner.commitTerminal()
        check("terminal-receipt-committed", !owner.hasPendingTerminal && owner.reconcileTerminal(OrcaNavigationResult(outcome: "invalidResponse")).outcome == "responded")
    } catch { check("persistent-state-fixture", false) }
    var manualActivations = 0
    check("manual-explicit-only", OrcaTaskNavigator.manualTakeover(stateDirectory: stateDirectory.appendingPathComponent("manual"), candidates: { [{ manualActivations += 1; return true }] }).outcome == "manualActivated"
        && manualActivations == 1)
    check("experiment-default-on", OrcaNavigationExperiment.isEnabled(environment: [:]))
    check("experiment-explicit-one", OrcaNavigationExperiment.isEnabled(environment: [OrcaNavigationExperiment.environmentKey: "1"]))
    check("experiment-disabled-when-zero", !OrcaNavigationExperiment.isEnabled(environment: [OrcaNavigationExperiment.environmentKey: "0"]))
    try? FileManager.default.removeItem(at: stateDirectory)
    guard failures.isEmpty else {
        fputs("orca-navigation-self-test: failed \(failures.joined(separator: ","))\n", stderr)
        exit(1)
    }
    print("orca-navigation-self-test: \(checks)/\(checks) passed")
    exit(0)
}

func runOrcaNavigationDiagnostic(target: TaskProgressTarget, mode: String, allowHistoryRead: Bool = false) -> Never {
    let refusal: OrcaNavigationResult?
    if !OrcaNavigationExperiment.isEnabled() {
        refusal = OrcaNavigationResult(outcome: "experimentDisabled", requestSent: false, mutationUncertain: false)
    } else if !allowHistoryRead {
        refusal = OrcaNavigationResult(outcome: "privacyConsentRequired", requestSent: false, mutationUncertain: false)
    } else {
        refusal = nil
    }
    if let refusal {
        if let data = try? JSONEncoder().encode(refusal), let text = String(data: data, encoding: .utf8) { print(text) }
        fputs("\(refusal.message)\n", stderr)
        exit(1)
    }
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let navigator = TaskWindowNavigator()
    var finished: OrcaNavigationResult?
    var clicks = 0
    navigator.onOrcaNavigation = { if finished == nil { finished = $0 } }
    let deadline = ProcessInfo.processInfo.systemUptime + (mode == "--verify-orca-task-click" ? 90 : 21)
    var selectionAlert: NSAlert?
    var window: NSWindow?
    if mode == "--verify-orca-task-click" {
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        let size = panelSizeForTaskRows(1, showsMarketPrices: false)
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.title = "Orca Navigation Verification"
        let view = QuotaPanelView(frame: NSRect(origin: .zero, size: size))
        view.pointerSide = .bottom
        view.showsMarketPrices = false
        view.showsStockPrices = false
        let item = TaskProgressItem(title: "Orca navigation verification", kind: .running, target: target)
        view.applyTaskProgress(TaskProgressReadResult(allItems: [item], snapshot: .displaying([item])))
        view.onOpenTask = { item in
            guard let target = item.target, finished == nil, selectionAlert == nil else { return }
            guard OrcaNavigationDiagnosticPolicy.mayStart(deadline: deadline) else {
                finished = OrcaNavigationResult(outcome: "timedOut", requestSent: false, mutationUncertain: false); return
            }
            clicks += 1
            navigator.invalidateOrcaNavigation()
            let hint = "目标：\(item.title)\n工作区：\(target.workingDirectory ?? "请在 Orca 内核对")"
            let alert = OrcaNavigationPrompts.selection(hint: hint)
            selectionAlert = alert
            alert.beginSheetModal(for: panel) { response in
                selectionAlert = nil
                guard finished == nil else { return }
                guard OrcaNavigationDiagnosticPolicy.mayStart(deadline: deadline) else {
                    finished = OrcaNavigationResult(outcome: "timedOut", requestSent: false, mutationUncertain: false); return
                }
                switch response {
                case .alertFirstButtonReturn:
                    navigator.takeOverOrcaManually(deadlineUptime: deadline) { if finished == nil { finished = $0 } }
                case .alertSecondButtonReturn:
                    navigator.open(target, allowHistoryRead: allowHistoryRead, deadlineUptime: deadline)
                default: finished = OrcaNavigationResult(outcome: "cancelled", requestSent: false, mutationUncertain: false)
                }
            }
        }
        panel.contentView = view
        panel.center()
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        window = panel
        print("verification-window: ready; timeout=90s")
        fflush(stdout)
    } else if mode == "--navigate-orca-task" {
        navigator.open(target, allowHistoryRead: allowHistoryRead, deadlineUptime: deadline)
    } else {
        navigator.open(target, focus: false, allowHistoryRead: allowHistoryRead, deadlineUptime: deadline)
    }
    while finished == nil && ProcessInfo.processInfo.systemUptime < deadline {
        if let event = application.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) {
            application.sendEvent(event)
        }
        application.updateWindows()
        if let window, !window.isVisible, finished == nil {
            finished = OrcaNavigationResult(outcome: "cancelled", requestSent: false, mutationUncertain: false)
        }
    }
    let requested = finished ?? OrcaNavigationResult(outcome: "timedOut", requestSent: false, mutationUncertain: false)
    if let alert = selectionAlert { alert.window.sheetParent?.endSheet(alert.window, returnCode: .abort); alert.window.orderOut(nil) }
    selectionAlert = nil
    window?.orderOut(nil)
    // Every terminal path, including explicit cancel and successful manual choice, reaps our own work before exit.
    var cleanedUp = false
    navigator.cancelOrcaNavigation {
        finished = OrcaNavigationDiagnosticPolicy.afterCleanup(requested: requested, observed: $0)
        cleanedUp = true
    }
    while !cleanedUp { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    let result = finished!
    if let data = try? JSONEncoder().encode(result.diagnostic), let text = String(data: data, encoding: .utf8) { print(text) }
    fputs("\(result.message)\n", stderr)
    if result.outcome == "terminalPending" {
        fputs("诊断即将结束；退出后不会继续保存内存终态，持久记录仍按未知保护。\n", stderr)
    }
    if window != nil { print("title-click-count: \(clicks)") }
    exit(OrcaNavigationDiagnosticPolicy.exitCode(result.outcome))
}
import QuartzCore

func printQuotaOnce() -> Never {
    // CLI 需要打印一次结果后退出；信号量把异步客户端桥接成有超时的同步等待。
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 1
    let provider = makeQuotaUsageProvider(
        configuration: panelConfig.usageProvider
    )
    provider.fetch { result in
        switch result {
        case .success(let presentation):
            print("\(presentation.sourceName): \(presentation.valueText)")
            exitCode = 0
        case .failure(let error):
            let displayText = quotaErrorDisplayText(error) {
                CodexConfigurationReader.modelProvider(
                    at: codexConfigurationURL()
                )
            }
            fputs("\(displayText)\n", stderr)
        }
        semaphore.signal()
    }
    if semaphore.wait(timeout: .now() + 20) == .timedOut {
        fputs("读取用量超时\n", stderr)
    }
    exit(exitCode)
}

func printMarketPriceOnce(symbol: String, label: String) -> Never {
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 1
    MarketPriceClient(symbol: symbol).fetch { result in
        switch result {
        case .success(let price):
            print(String(format: "\(label): %.2f", price))
            exitCode = 0
        case .failure(let error):
            fputs("\(error.localizedDescription)\n", stderr)
        }
        semaphore.signal()
    }
    if semaphore.wait(timeout: .now() + 12) == .timedOut {
        fputs("读取 \(label) 价格超时\n", stderr)
    }
    exit(exitCode)
}

func printStockQuoteOnce(secid: String) -> Never {
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 1
    EastMoneyMarketClient().fetch(secid: secid) { result in
        switch result {
        case .success(let quote):
            print(String(
                format: "%@(%@): %.2f %+.2f%%",
                quote.name,
                quote.code,
                quote.latest,
                quote.changePercent
            ))
            exitCode = 0
        case .failure(let error):
            fputs("\(error.localizedDescription)\n", stderr)
        }
        semaphore.signal()
    }
    if semaphore.wait(timeout: .now() + 12) == .timedOut {
        fputs("读取 \(secid) 行情超时\n", stderr)
    }
    exit(exitCode)
}

func printPanelConfiguration() -> Never {
    let usageSummary = usageProviderDiagnosticSummary(
        panelConfig.usageProvider
    )
    print(
        "panel-config: version=\(panelVersion) "
            + "bundle=\(panelBundleIdentifier) "
            + "theme=\(panelConfig.theme.id) "
            + "marketPricesEnabled=\(initialMarketPricesEnabled) "
            + "stockPricesEnabled=\(initialStockPricesEnabled) "
            + "cryptoSeconds=\(Int(cryptoRefreshInterval)) "
            + "stockSeconds=\(Int(stockRefreshInterval)) "
            + "stockClosedSeconds=\(Int(stockClosedRefreshInterval)) "
            + "stockCacheWriteSeconds=\(Int(stockCacheWriteInterval)) "
            + "usageProvider=\(usageSummary.provider) "
            + "usageProviderConfigured=\(usageSummary.isConfigured) "
            + "codexConnection=\(panelConfig.widgets.codexConnection) "
            + "followStatus=\(panelConfig.widgets.followStatus) "
            + "width=\(Int(expandedPanelSize.width)) "
            + "height=\(Int(expandedPanelSize.height)) "
            + "gap=\(String(format: "%.1f", panelPetGap))"
    )
    exit(0)
}

func printTaskProgressOnce() -> Never {
    let snapshot = CombinedTaskProgressReader().read()
    let details = snapshot.items.enumerated().map { index, item in
        "\(index + 1):\(item.title)[\(item.kind.rawValue)]"
    }.joined(separator: " | ")
    print("task-progress: count=\(snapshot.items.count) \(details)")
    exit(0)
}

func runPanelConfigurationSelfTest() -> Never {
    var checks = 0
    for configured in [false, true] {
        var config = PanelConfig.fallback
        config.widgets.cryptoPrices = configured
        config.widgets.stockPrices = !configured
        for environmentValue in [nil, "true", "false"] as [String?] {
            var environment: [String: String] = [:]
            if let value = environmentValue {
                environment["CODEX_STATUS_PANEL_SHOW_MARKET_PRICES"] = value
                environment["CODEX_STATUS_PANEL_SHOW_STOCK_PRICES"] = value
            }
            for stored in [nil, false, true] as [Bool?] {
                var reads: [String] = []
                let result = resolvedPanelDisplaySettings(for: config, environment: environment) {
                    reads.append($0)
                    return stored
                }
                guard result.marketPrices == (stored ?? environmentValue.map { $0 == "true" } ?? configured),
                      result.stockPrices == (stored ?? environmentValue.map { $0 == "true" } ?? !configured),
                      reads == [marketPricesPreferenceKey, stockPricesPreferenceKey] else {
                    fputs("panel-configuration-self-test: preference priority failed\n", stderr)
                    exit(1)
                }
                checks += 1
            }
        }
    }
    print("panel-configuration-self-test: passed; priority=\(checks)/\(checks); preferences=memory")
    exit(0)
}

func runMenuControlsSelfTest() -> Never {
    let redrawView = QuotaPanelView(
        frame: NSRect(origin: .zero, size: expandedPanelSize)
    )
    var redrawRequestCount = 0
    let redrawObservation = redrawView.observe(\.needsDisplay) { _, _ in
        redrawRequestCount += 1
    }
    redrawView.followStatusText = "跟随中"
    let followStatusDoesNotInvalidatePanel = redrawRequestCount == 0
    let followStatusValueUpdated = redrawView.followStatusText == "跟随中"
    redrawView.statusText = "已更新"
    let renderedStatusInvalidatesPanel = redrawRequestCount > 0
    withExtendedLifetime(redrawObservation) {}

    let visibleExpandedState = panelMenuControlState(
        isPanelVisible: true,
        isPanelHiddenByUser: false,
        isCollapsed: false,
        isRefreshing: false,
        showsMarketPrices: true,
        showsStockPrices: true
    )
    let hiddenState = panelMenuControlState(
        isPanelVisible: false,
        isPanelHiddenByUser: true,
        isCollapsed: false,
        isRefreshing: false,
        showsMarketPrices: false,
        showsStockPrices: false
    )
    let refreshingState = panelMenuControlState(
        isPanelVisible: true,
        isPanelHiddenByUser: false,
        isCollapsed: true,
        isRefreshing: true,
        showsMarketPrices: true,
        showsStockPrices: false
    )
    let redrawChecks = [
        ("follow-status-invalidated-panel", followStatusDoesNotInvalidatePanel),
        ("follow-status-value-not-updated", followStatusValueUpdated),
        ("rendered-status-did-not-invalidate-panel", renderedStatusInvalidatesPanel),
    ]
    if let failedRedrawCheck = redrawChecks.first(where: { !$0.1 }) {
        fputs("menu-controls-self-test: failed (\(failedRedrawCheck.0))\n", stderr)
        exit(1)
    }

    let checks = [
        statusBarSymbolName(for: menuBarDisplayState(
            isRefreshing: true,
            codexConnectionStatus: "connected",
            followHealthStatus: "following-pet"
        )) == "arrow.clockwise.circle",
        statusBarSymbolName(for: menuBarDisplayState(
            isRefreshing: false,
            codexConnectionStatus: "disconnected",
            followHealthStatus: "following-pet"
        )) == "bolt.slash.circle",
        statusBarSymbolName(for: menuBarDisplayState(
            isRefreshing: false,
            codexConnectionStatus: "connected",
            followHealthStatus: "screen-fallback"
        )) == "location.slash.circle",
        statusBarSymbolName(for: menuBarDisplayState(
            isRefreshing: false,
            codexConnectionStatus: "connected",
            followHealthStatus: "following-pet"
        )) == "bolt.circle",
        collapsedMenuItemTitle(isCollapsed: false) == "折叠面板",
        collapsedMenuItemTitle(isCollapsed: true) == "展开面板",
        panelVisibilityMenuItemTitle(showPanelEnabled: true) == "显示面板",
        panelVisibilityMenuItemTitle(showPanelEnabled: false) == "隐藏面板",
        visibleExpandedState == PanelMenuControlState(
            showPanelEnabled: false,
            hidePanelEnabled: true,
            collapseTitle: "折叠面板",
            refreshQuotaEnabled: true,
            marketPricesEnabled: true,
            stockPricesEnabled: true
        ),
        hiddenState == PanelMenuControlState(
            showPanelEnabled: true,
            hidePanelEnabled: false,
            collapseTitle: "折叠面板",
            refreshQuotaEnabled: true,
            marketPricesEnabled: false,
            stockPricesEnabled: false
        ),
        refreshingState == PanelMenuControlState(
            showPanelEnabled: false,
            hidePanelEnabled: true,
            collapseTitle: "展开面板",
            refreshQuotaEnabled: false,
            marketPricesEnabled: true,
            stockPricesEnabled: false
        ),
        resolvedMarketPricesEnabled(
            storedValue: nil,
            configuredDefault: false
        ) == false,
        resolvedMarketPricesEnabled(
            storedValue: true,
            configuredDefault: false
        ) == true,
        resolvedMarketPricesEnabled(
            storedValue: false,
            configuredDefault: true
        ) == false,
        statusBarTooltip(
            for: .disconnected,
            quotaSourceName: "Sub2API"
        ) == "Codex 状态面板：Sub2API 未连接",
        panelConfigFileURL.path.hasSuffix("default-panel-config.json")
            || panelConfigFileURL.path.hasSuffix("/panel-config.json"),
        editablePanelConfigFileURL == panelConfigFileURL
            || editablePanelConfigFileURL.path.hasSuffix("/panel-config.json"),
    ]

    guard checks.allSatisfy({ $0 }) else {
        fputs("menu-controls-self-test: failed\n", stderr)
        exit(1)
    }

    print("menu-controls-self-test: passed")
    exit(0)
}

func runMarketDataSelfTest() -> Never {
    exit(marketDataSelfTestExitCode())
}

private func marketDataSelfTestExitCode() -> Int32 {
    let fetchedAt = Date(timeIntervalSince1970: 1_774_201_200)
    let quoteData = Data(#"""
    {
      "rc": 0,
      "data": {
        "f43": 3560.25,
        "f47": "123456",
        "f48": "-",
        "f57": "000001",
        "f58": "上证指数",
        "f169": 23.83,
        "f170": 0.67
      }
    }
    """#.utf8)
    let quoteResult = EastMoneyMarketClient.decodeQuote(
        data: quoteData,
        secid: "1.000001",
        fetchedAt: fetchedAt
    )
    guard case .success(let quote) = quoteResult,
          quote.name == "上证指数",
          quote.latest == 3560.25,
          quote.volume == 123456,
          quote.amount == nil,
          quote.changePercent == 0.67,
          quote.fetchedAt == fetchedAt
    else {
        fputs("market-data-self-test: quote parsing failed\n", stderr)
        return 1
    }

    let nullData = Data(#"{"rc":0,"data":null}"#.utf8)
    let invalidQuote = Data(#"{"rc":0,"data":{"f43":"-","f47":"-","f48":"-","f57":"000001","f58":"上证指数","f169":"-","f170":"-"}}"#.utf8)
    let oversized = Data(
        repeating: 0,
        count: EastMoneyMarketClient.maximumResponseBytes + 1
    )
    guard case .failure = EastMoneyMarketClient.decodeQuote(
        data: nullData,
        secid: "1.000001"
    ), case .failure = EastMoneyMarketClient.decodeQuote(
        data: invalidQuote,
        secid: "1.000001"
    ), case .failure = EastMoneyMarketClient.decodeQuote(
        data: oversized,
        secid: "1.000001"
    ) else {
        fputs("market-data-self-test: invalid response handling failed\n", stderr)
        return 1
    }

    let loader = UsageProviderTestLoader(data: quoteData)
    var fetchedQuote: StockQuote?
    let fetchedTask = EastMoneyMarketClient(
        loader: loader,
        scheduleTimeout: { _, _ in }
    ).fetch(secid: "1.000001") {
        if case .success(let value) = $0 { fetchedQuote = value }
    }
    let requestURL = loader.capturedRequests.first?.url?.absoluteString ?? ""
    var redirectProposal = URLRequest(
        url: URL(string: "https://push2delay.eastmoney.com/api/qt/stock/get")!
    )
    redirectProposal.httpMethod = "GET"
    redirectProposal.setValue("secret", forHTTPHeaderField: "Authorization")
    redirectProposal.setValue("session=secret", forHTTPHeaderField: "Cookie")
    let permittedRedirect = permittedHTTPRedirectRequest(
        from: URL(string: "https://push2.eastmoney.com/api/qt/stock/get"),
        to: redirectProposal,
        allowedHosts: [
            "push2.eastmoney.com",
            "push2delay.eastmoney.com",
        ]
    )
    let blockedRedirect = permittedHTTPRedirectRequest(
        from: URL(string: "https://push2.eastmoney.com/api/qt/stock/get"),
        to: URLRequest(url: URL(string: "https://example.com/redirect")!),
        allowedHosts: [
            "push2.eastmoney.com",
            "push2delay.eastmoney.com",
        ]
    )
    let oversizedLoader = UsageProviderTestLoader(
        data: nil,
        error: HTTPDataLoaderError.responseTooLarge
    )
    var oversizedFetchError: Error?
    EastMoneyMarketClient(
        loader: oversizedLoader,
        scheduleTimeout: { _, _ in }
    ).fetch(secid: "1.000001") {
        if case .failure(let error) = $0 { oversizedFetchError = error }
    }
    guard fetchedQuote?.code == "000001",
          fetchedTask === loader.task,
          requestURL.contains("push2.eastmoney.com/api/qt/stock/get"),
          requestURL.contains("secid=1.000001"),
          requestURL.contains("f43"),
          permittedRedirect?.url?.host == "push2delay.eastmoney.com",
          permittedRedirect?.value(forHTTPHeaderField: "Authorization") == nil,
          permittedRedirect?.value(forHTTPHeaderField: "Cookie") == nil,
          blockedRedirect == nil,
          oversizedFetchError as? EastMoneyMarketClientError
            == .responseTooLarge("1.000001")
    else {
        fputs("market-data-self-test: request construction failed\n", stderr)
        return 1
    }

    // Exercise fetch with the shared fake loader, not just the decoder.
    func fetchedStockError(
        loader: UsageProviderTestLoader
    ) -> Error? {
        var result: Result<StockQuote, Error>?
        var completionCount = 0
        let task = EastMoneyMarketClient(
            loader: loader,
            scheduleTimeout: { _, _ in }
        ).fetch(secid: "1.000001") {
            completionCount += 1
            result = $0
        }
        guard task === loader.task,
              loader.capturedRequests.count == 1,
              completionCount == 1,
              let result,
              case .failure(let error) = result
        else { return nil }
        return error
    }
    for status in [429, 500] {
        let error = fetchedStockError(loader: UsageProviderTestLoader(
            data: quoteData,
            statusCode: status
        ))
        guard error as? EastMoneyMarketClientError
                == .server("1.000001", status) else {
            fputs("market-data-self-test: stock HTTP \(status) failed\n", stderr)
            return 1
        }
    }
    for code in [URLError.notConnectedToInternet, URLError.timedOut] {
        let error = fetchedStockError(loader: UsageProviderTestLoader(
            data: nil,
            error: URLError(code)
        )) as NSError?
        guard error?.domain == NSURLErrorDomain,
              error?.code == code.rawValue else {
            fputs("market-data-self-test: stock transport \(code.rawValue) failed\n", stderr)
            return 1
        }
    }
    let stockFailures: [(String, Data?, EastMoneyMarketClientError)] = [
        ("missing-body", nil, .invalidResponse("1.000001")),
        ("empty-body", Data(), .invalidResponse("1.000001")),
        ("malformed-json", Data("{invalid".utf8), .invalidResponse("1.000001")),
        ("missing-data", nullData, .missingData("1.000001")),
        ("invalid-fields", invalidQuote, .invalidQuote("1.000001")),
        ("api-error", Data(#"{"rc":1,"data":null}"#.utf8), .api("1.000001", 1)),
        ("oversized-body", oversized, .responseTooLarge("1.000001")),
        ("mismatched-code", Data(String(decoding: quoteData, as: UTF8.self)
            .replacingOccurrences(of: "000001", with: "399001").utf8),
            .invalidQuote("1.000001")),
    ]
    for (name, data, expected) in stockFailures {
        let error = fetchedStockError(loader: UsageProviderTestLoader(data: data))
        guard error as? EastMoneyMarketClientError == expected else {
            fputs("market-data-self-test: stock \(name) failed\n", stderr)
            return 1
        }
    }

    // The deadline is driven by the test, so neither sleeps nor networking are needed.
    for synchronousResponse in [false, true] {
        for cancellationCallback in [false, true] {
            let deadlineLoader = UsageProviderTestLoader(data: quoteData)
            deadlineLoader.completes = synchronousResponse
            if cancellationCallback {
                deadlineLoader.task.onCancel = { [weak deadlineLoader] in
                    deadlineLoader?.error = URLError(.cancelled)
                    deadlineLoader?.complete()
                }
            }
            var deadline: (() -> Void)?
            var scheduledDelay: TimeInterval?
            var results: [Result<StockQuote, Error>] = []
            let task = EastMoneyMarketClient(
                loader: deadlineLoader,
                scheduleTimeout: { delay, action in
                    scheduledDelay = delay
                    deadline = action
                }
            ).fetch(secid: "1.000001") { results.append($0) }
            guard task === deadlineLoader.task,
                  deadlineLoader.capturedRequests.count == 1,
                  scheduledDelay == 8,
                  deadline != nil,
                  results.count == (synchronousResponse ? 1 : 0),
                  !deadlineLoader.task.isCancelled else {
                fputs("market-data-self-test: deadline setup failed\n", stderr)
                return 1
            }
            deadline?()
            deadline?()
            deadlineLoader.error = nil
            deadlineLoader.complete()
            deadlineLoader.complete()
            deadlineLoader.error = URLError(.networkConnectionLost)
            deadlineLoader.complete()
            guard results.count == 1,
                  deadlineLoader.task.cancellationCount
                    == (synchronousResponse ? 0 : 1) else {
                fputs("market-data-self-test: deadline completed more than once\n", stderr)
                return 1
            }
            if synchronousResponse {
                guard case .success(let value) = results[0],
                      value.code == "000001" else {
                    fputs("market-data-self-test: deadline replaced synchronous success\n", stderr)
                    return 1
                }
            } else {
                guard case .failure(let error) = results[0],
                      error as? EastMoneyMarketClientError
                        == .timedOut("1.000001") else {
                    fputs("market-data-self-test: timeout or cancellation reentry failed\n", stderr)
                    return 1
                }
            }
        }
    }
    for synchronousResponse in [false, true] {
        let immediateLoader = UsageProviderTestLoader(data: quoteData)
        immediateLoader.completes = synchronousResponse
        var immediateResults: [Result<StockQuote, Error>] = []
        var immediateDelay: TimeInterval?
        let immediateTask = EastMoneyMarketClient(
            loader: immediateLoader,
            totalTimeout: 2,
            scheduleTimeout: { delay, action in
                immediateDelay = delay
                action()
            }
        ).fetch(secid: "1.000001") { immediateResults.append($0) }
        immediateLoader.complete()
        guard immediateTask === immediateLoader.task,
              immediateDelay == 2,
              immediateResults.count == 1,
              immediateLoader.task.cancellationCount
                == (synchronousResponse ? 0 : 1) else {
            fputs("market-data-self-test: immediate deadline failed\n", stderr)
            return 1
        }
        if synchronousResponse {
            guard case .success = immediateResults[0] else {
                fputs("market-data-self-test: immediate timer replaced success\n", stderr)
                return 1
            }
        } else {
            guard case .failure(let error) = immediateResults[0],
                  error as? EastMoneyMarketClientError
                    == .timedOut("1.000001") else {
                fputs("market-data-self-test: immediate timeout error failed\n", stderr)
                return 1
            }
        }
    }

    let independentLoader = UsageProviderTestLoader(data: quoteData)
    independentLoader.completes = false
    var independentDeadlines: [() -> Void] = []
    let independentClient = EastMoneyMarketClient(
        loader: independentLoader,
        scheduleTimeout: { _, action in independentDeadlines.append(action) }
    )
    var firstResults: [Result<StockQuote, Error>] = []
    var secondResults: [Result<StockQuote, Error>] = []
    let firstTask = independentClient.fetch(secid: "1.000001") {
        firstResults.append($0)
    }
    let secondTask = independentClient.fetch(secid: "1.000001") {
        secondResults.append($0)
    }
    guard independentDeadlines.count == 2,
          independentLoader.capturedRequests.count == 2,
          firstTask !== secondTask,
          secondTask === independentLoader.task else {
        fputs("market-data-self-test: independent request setup failed\n", stderr)
        return 1
    }
    independentDeadlines[0]()
    independentLoader.complete(requestIndex: 1)
    independentDeadlines[1]()
    independentLoader.complete(requestIndex: 0)
    guard firstResults.count == 1,
          secondResults.count == 1,
          case .failure(let firstError) = firstResults[0],
          firstError as? EastMoneyMarketClientError == .timedOut("1.000001"),
          case .success = secondResults[0],
          (firstTask as? UsageProviderTestTask)?.cancellationCount == 1,
          independentLoader.task.cancellationCount == 0 else {
        fputs("market-data-self-test: request completion gates were not independent\n", stderr)
        return 1
    }

    // The winning result may vary; exactly-once completion is the invariant.
    for _ in 0..<16 {
        let raceLoader = UsageProviderTestLoader(data: quoteData)
        raceLoader.completes = false
        var raceDeadline: (() -> Void)?
        let resultLock = NSLock()
        var raceResults: [Result<StockQuote, Error>] = []
        EastMoneyMarketClient(
            loader: raceLoader,
            scheduleTimeout: { _, action in raceDeadline = action }
        ).fetch(secid: "1.000001") {
            resultLock.lock()
            raceResults.append($0)
            resultLock.unlock()
        }
        guard let raceDeadline else {
            fputs("market-data-self-test: concurrent deadline setup failed\n", stderr)
            return 1
        }
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { raceLoader.complete() }
        DispatchQueue.global().async(group: group) { raceDeadline() }
        guard group.wait(timeout: .now() + 1) == .success,
              raceResults.count == 1 else {
            fputs("market-data-self-test: concurrent deadline completed incorrectly\n", stderr)
            return 1
        }
        switch raceResults[0] {
        case .success(let value):
            guard value.code == "000001",
                  raceLoader.task.cancellationCount == 0 else {
                fputs("market-data-self-test: concurrent success was cancelled\n", stderr)
                return 1
            }
        case .failure(let error):
            guard error as? EastMoneyMarketClientError == .timedOut("1.000001"),
                  raceLoader.task.cancellationCount == 1 else {
                fputs("market-data-self-test: concurrent timeout failed\n", stderr)
                return 1
            }
        }
    }

    for symbol in ["BTCUSDT", "ETHUSDT"] {
        for price in ["0.00000001", "3560.25", "1e308"] {
            let data = Data("{\"symbol\":\"\(symbol)\",\"price\":\"\(price)\"}".utf8)
            guard case .success(let value) = MarketPriceClient.decodePrice(
                data: data,
                symbol: symbol
            ), value == Double(price), value.isFinite, value > 0 else {
                fputs("market-data-self-test: \(symbol) finite positive price failed\n", stderr)
                return 1
            }
        }
        for price in ["0", "-0", "-1", "NaN", "nan", "Infinity", "-Infinity", "inf", "1e309", "-1e309", "", "-"] {
            let data = Data("{\"symbol\":\"\(symbol)\",\"price\":\"\(price)\"}".utf8)
            guard case .failure = MarketPriceClient.decodePrice(
                data: data,
                symbol: symbol
            ) else {
                fputs("market-data-self-test: \(symbol) accepted invalid price \(price)\n", stderr)
                return 1
            }
        }
        let invalidTickers = [
            Data(),
            Data("{invalid".utf8),
            Data("{\"symbol\":\"\(symbol)\",\"price\":null}".utf8),
            Data("{\"symbol\":\"\(symbol)\",\"price\":1e309}".utf8),
            Data(#"{"symbol":"OTHERUSDT","price":"12.5"}"#.utf8),
        ]
        for data in invalidTickers {
            guard case .failure = MarketPriceClient.decodePrice(
                data: data,
                symbol: symbol
            ) else {
                fputs("market-data-self-test: \(symbol) invalid ticker failed\n", stderr)
                return 1
            }
        }
    }

    let newConfigJSON = #"""
    {
      "version": 1,
      "theme": {"id":"market","displayName":"Market","title":"Codex","backgroundImage":"quota-panel-background.png"},
      "widgets": {"codexQuota":true,"codexConnection":true,"followStatus":true,"cryptoPrices":true,"stockPrices":true},
      "markets": {"stockQuotes":[{"secid":"1.000001","name":"上证指数","badge":"沪","enabled":true}]},
      "tracking": {"mode":"follow-current-codex-desktop","gapPoints":14,"mascotTopPaddingPoints":7,"fallback":"top-right"},
      "refresh": {"quotaSeconds":300,"cryptoSeconds":5,"stockSeconds":15,"stockClosedSeconds":60,"stockCacheWriteSeconds":60,"followSeconds":0.05}
    }
    """#
    let legacyConfigJSON = #"""
    {
      "version": 1,
      "theme": {"id":"market","displayName":"Market","title":"Codex","backgroundImage":"quota-panel-background.png"},
      "widgets": {"codexQuota":true,"codexConnection":true,"followStatus":true,"marketPrices":true},
      "tracking": {"mode":"follow-current-codex-desktop","gapPoints":14,"mascotTopPaddingPoints":7,"fallback":"top-right"},
      "refresh": {"quotaSeconds":300,"marketSeconds":7,"followSeconds":0.05}
    }
    """#
    let newConfig = try? decodePanelConfig(from: Data(newConfigJSON.utf8))
    let legacyConfig = try? decodePanelConfig(from: Data(legacyConfigJSON.utf8))
    guard newConfig?.widgets.cryptoPrices == true,
          newConfig?.widgets.stockPrices == true,
          newConfig?.refresh.stockSeconds == 15,
          legacyConfig?.widgets.cryptoPrices == true,
          legacyConfig?.widgets.stockPrices == false,
          legacyConfig?.refresh.cryptoSeconds == 7,
          legacyConfig?.refresh.stockSeconds == 30
    else {
        fputs("market-data-self-test: config compatibility failed\n", stderr)
        return 1
    }

    func refreshConfig(
        field: String,
        current: Int,
        replacement: String
    ) -> Result<PanelConfig, Error> {
        let json = newConfigJSON.replacingOccurrences(
            of: "\"\(field)\":\(current)",
            with: "\"\(field)\":\(replacement)"
        )
        do {
            return .success(try decodePanelConfig(from: Data(json.utf8)))
        } catch {
            return .failure(error)
        }
    }
    let refreshSpecs = [
        ("cryptoSeconds", 5, 5),
        ("stockSeconds", 15, 15),
        ("stockClosedSeconds", 60, 60),
        ("stockCacheWriteSeconds", 60, 60),
    ]
    for (field, current, minimum) in refreshSpecs {
        guard case .success = refreshConfig(
            field: field,
            current: current,
            replacement: "\(minimum)"
        ), case .success = refreshConfig(
            field: field,
            current: current,
            replacement: "86400"
        ), case .failure(let lowError) = refreshConfig(
            field: field,
            current: current,
            replacement: "\(minimum - 1)"
        ), case .failure(let highError) = refreshConfig(
            field: field,
            current: current,
            replacement: "86401"
        ), lowError.localizedDescription.contains("refresh.\(field)"),
        lowError.localizedDescription.contains("\(minimum)...86400"),
        highError.localizedDescription.contains("refresh.\(field)"),
        highError.localizedDescription.contains("\(minimum)...86400") else {
            fputs("market-data-self-test: \(field) bounds failed\n", stderr)
            return 1
        }
    }
    guard case .failure(let nonFiniteError) = refreshConfig(
        field: "cryptoSeconds",
        current: 5,
        replacement: "1e309"
    ), nonFiniteError.localizedDescription.contains("refresh.cryptoSeconds"),
    nonFiniteError.localizedDescription.contains("5...86400") else {
        fputs("market-data-self-test: non-finite interval failed\n", stderr)
        return 1
    }

    let duplicateMarkets = Data(#"{"stockQuotes":[{"secid":"1.000001","enabled":true},{"secid":"1.000001","enabled":true}]}"#.utf8)
    let tooManyMarkets = Data(#"{"stockQuotes":[{"secid":"1.000001"},{"secid":"0.399001"},{"secid":"0.399006"},{"secid":"1.000300"},{"secid":"1.000016"},{"secid":"1.000688"}]}"#.utf8)
    let nonASCIIStockCode = Data(#"{"stockQuotes":[{"secid":"1.０００００１"}]}"#.utf8)
    let orderedMarkets = try? JSONDecoder().decode(
        PanelMarkets.self,
        from: Data(#"{"stockQuotes":[{"secid":"0.399006"},{"secid":"1.000001"},{"secid":"0.399001"}]}"#.utf8)
    )
    guard (try? JSONDecoder().decode(
        PanelMarkets.self,
        from: duplicateMarkets
    )) == nil,
    (try? JSONDecoder().decode(
        PanelMarkets.self,
        from: tooManyMarkets
    )) == nil,
    (try? JSONDecoder().decode(
        PanelMarkets.self,
        from: nonASCIIStockCode
    )) == nil,
    orderedMarkets?.stockQuotes.map(\.secid)
        == ["0.399006", "1.000001", "0.399001"] else {
        fputs("market-data-self-test: stock config bounds failed\n", stderr)
        return 1
    }

    let iso = ISO8601DateFormatter()
    guard let preOpen = iso.date(from: "2026-07-27T01:29:00Z"),
          let morning = iso.date(from: "2026-07-27T01:30:00Z"),
          let lunch = iso.date(from: "2026-07-27T03:30:00Z"),
          let afternoon = iso.date(from: "2026-07-27T05:00:00Z"),
          let closed = iso.date(from: "2026-07-27T07:00:00Z"),
          let weekend = iso.date(from: "2026-07-25T02:00:00Z"),
          stockSessionPeriod(at: preOpen) == .preOpen,
          stockSessionPeriod(at: morning) == .morningTrading,
          stockSessionPeriod(at: lunch) == .lunchClosed,
          stockSessionPeriod(at: afternoon) == .afternoonTrading,
          stockSessionPeriod(at: closed) == .closed,
          stockSessionPeriod(at: weekend) == .weekend,
          nextStockSessionBoundary(after: preOpen) == morning
    else {
        fputs("market-data-self-test: session schedule failed\n", stderr)
        return 1
    }

    let boundaryCases: [(String, StockSessionPeriod, StockSessionPeriod)] = [
        ("2026-07-27T01:30:00Z", .preOpen, .morningTrading),
        ("2026-07-27T03:30:00Z", .morningTrading, .lunchClosed),
        ("2026-07-27T05:00:00Z", .lunchClosed, .afternoonTrading),
        ("2026-07-27T07:00:00Z", .afternoonTrading, .closed),
    ]
    for (timestamp, beforePeriod, afterPeriod) in boundaryCases {
        guard let boundary = iso.date(from: timestamp),
              nextStockSessionBoundary(after: boundary.addingTimeInterval(-1))
                == boundary else {
            fputs("market-data-self-test: next session boundary \(timestamp) failed\n", stderr)
            return 1
        }
        for offset in [-1.0, 0, 1] {
            let date = boundary.addingTimeInterval(offset)
            let period = offset < 0 ? beforePeriod : afterPeriod
            let expectedDelay: TimeInterval = offset < 0 ? 1
                : (period.expectsTrading ? 15 : 60)
            guard stockSessionPeriod(at: date) == period,
                  stockRefreshDelay(
                    state: beforePeriod.displayState,
                    at: date,
                    activeInterval: 15,
                    closedInterval: 60
                  ) == expectedDelay,
                  let next = nextStockSessionBoundary(after: date),
                  next > date else {
                fputs("market-data-self-test: boundary \(timestamp) offset \(offset) failed\n", stderr)
                return 1
            }
        }
    }
    guard let tradingDate = iso.date(from: "2026-07-27T02:00:00Z"),
          let fridayClosed = iso.date(from: "2026-07-24T07:00:00Z"),
          nextStockSessionBoundary(after: fridayClosed) == morning,
          nextStockSessionBoundary(after: weekend) == morning else {
        fputs("market-data-self-test: next trading day failed\n", stderr)
        return 1
    }
    for state in [StockMarketDisplayState.stale, .offline, .unconfigured] {
        guard stockRefreshDelay(
            state: state,
            at: tradingDate,
            activeInterval: 15,
            closedInterval: 60
        ) == 60 else {
            fputs("market-data-self-test: \(state.rawValue) slow interval failed\n", stderr)
            return 1
        }
    }

    let activityConfigurations = orderedMarkets?.stockQuotes ?? []
    func activityQuote(latest: Double, fetchedAt: Date) -> StockQuote {
        StockQuote(
            secid: quote.secid,
            code: quote.code,
            name: quote.name,
            latest: latest,
            change: quote.change,
            changePercent: quote.changePercent,
            volume: quote.volume,
            amount: quote.amount,
            fetchedAt: fetchedAt
        )
    }
    var partialQuotesBySecID = [quote.secid: quote]
    guard let missingSignature = stockActivitySignature(
        configurations: activityConfigurations,
        quotesBySecID: partialQuotesBySecID
    ), missingSignature == quote.activitySignature,
    stockActivitySignature(
        configurations: activityConfigurations,
        quotesBySecID: [:]
    ) == nil else {
        fputs("market-data-self-test: production signature with missing rows failed\n", stderr)
        return 1
    }

    // Missing configured rows must not prevent observing the available quote.
    var partialTracker = StockActivityTracker()
    let partialCases: [(TimeInterval, Double, StockMarketDisplayState)] = [
        (0, quote.latest, .verifying),
        (30, quote.latest, .verifying),
        (60, quote.latest, .verifying),
        (120, quote.latest, .stale),
        (150, quote.latest + 1, .trading),
    ]
    for (offset, latest, expected) in partialCases {
        partialQuotesBySecID[quote.secid] = activityQuote(
            latest: latest,
            fetchedAt: tradingDate.addingTimeInterval(offset)
        )
        guard let signature = stockActivitySignature(
            configurations: activityConfigurations,
            quotesBySecID: partialQuotesBySecID
        ), (latest == quote.latest
            ? signature == missingSignature : signature != missingSignature),
        stockMarketStateAfterRefresh(
            successCount: 1,
            signature: signature,
            at: tradingDate.addingTimeInterval(offset),
            tracker: &partialTracker
        ) == expected else {
            fputs("market-data-self-test: persistent missing row at \(offset) failed\n", stderr)
            return 1
        }
    }
    let retainedQuote = StockQuote(
        secid: "0.399001",
        code: "399001",
        name: "深证成指",
        latest: 10_842.18,
        change: -34.5,
        changePercent: -0.32,
        volume: 654_321,
        amount: 98_765,
        fetchedAt: tradingDate.addingTimeInterval(-3_600)
    )
    var activeQuotesBySecID = [quote.secid: quote, retainedQuote.secid: retainedQuote]
    guard let initialActiveSignature = stockActivitySignature(
        configurations: activityConfigurations,
        quotesBySecID: activeQuotesBySecID
    ) else {
        fputs("market-data-self-test: production signature with retained quote failed\n", stderr)
        return 1
    }
    var activeSignature = initialActiveSignature
    var activePartialTracker = StockActivityTracker()
    activePartialTracker.reset(signature: activeSignature)
    let activePartialCases: [(TimeInterval, Int, Double, StockMarketDisplayState)] = [
        (0, 2, quote.latest + 1, .trading),
        (30, 1, quote.latest + 1, .trading),
        (60, 1, quote.latest + 1, .trading),
        (120, 1, quote.latest + 1, .stale),
        (150, 0, quote.latest + 1, .offline),
        (180, 1, quote.latest + 2, .trading),
    ]
    for (offset, successCount, latest, expected) in activePartialCases {
        let previousPrice = activeQuotesBySecID[quote.secid]?.latest
        if successCount > 0 {
            activeQuotesBySecID[quote.secid] = activityQuote(
                latest: latest,
                fetchedAt: tradingDate.addingTimeInterval(offset)
            )
        }
        guard let signature = stockActivitySignature(
            configurations: activityConfigurations,
            quotesBySecID: activeQuotesBySecID
        ), signature.contains(retainedQuote.activitySignature),
        activeQuotesBySecID[retainedQuote.secid] == retainedQuote,
        (latest == previousPrice
            ? signature == activeSignature : signature != activeSignature),
        stockMarketStateAfterRefresh(
            successCount: successCount,
            signature: signature,
            at: tradingDate.addingTimeInterval(offset),
            tracker: &activePartialTracker
        ) == expected else {
            fputs("market-data-self-test: active partial failure at \(offset) failed\n", stderr)
            return 1
        }
        activeSignature = signature
    }
    guard stockMarketStateAfterRefresh(
        successCount: 1,
        signature: activeSignature,
        at: lunch,
        tracker: &activePartialTracker
    ) == .lunchClosed,
    activePartialTracker.unchangedCount == 0,
    activePartialTracker.unchangedSince == nil,
    !activePartialTracker.hasObservedActivity,
    stockMarketStateAfterRefresh(
        successCount: 1,
        signature: activeSignature,
        at: afternoon,
        tracker: &activePartialTracker
    ) == .verifying else {
        fputs("market-data-self-test: session activity reset failed\n", stderr)
        return 1
    }

    var activityTracker = StockActivityTracker()
    activityTracker.reset(signature: nil)
    let firstObservation = activityTracker.observe(
        signature: "stable",
        at: fetchedAt
    )
    let unchanged1 = activityTracker.observe(
        signature: "stable",
        at: fetchedAt.addingTimeInterval(30)
    )
    let unchanged2 = activityTracker.observe(
        signature: "stable",
        at: fetchedAt.addingTimeInterval(60)
    )
    let stale = activityTracker.observe(
        signature: "stable",
        at: fetchedAt.addingTimeInterval(120)
    )
    let recovered = activityTracker.observe(
        signature: "changed",
        at: fetchedAt.addingTimeInterval(150)
    )
    guard firstObservation == .verifying,
          unchanged1 == .verifying,
          unchanged2 == .verifying,
          stale == .stale,
          recovered == .trading,
          activityTracker.unchangedCount == 0,
          activityTracker.unchangedSince == nil else {
        fputs("market-data-self-test: activity tracking failed\n", stderr)
        return 1
    }

    let cacheDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "codex-status-panel-stock-cache-\(UUID().uuidString)",
            isDirectory: true
        )
    defer { try? FileManager.default.removeItem(at: cacheDirectory) }
    let cacheURL = cacheDirectory.appendingPathComponent("stock-quotes.json")
    let cache = StockQuoteCache(fileURL: cacheURL)
    let savedToday = fetchedAt.addingTimeInterval(24 * 60 * 60)
    var firstCacheSize = Int.max
    do {
        try cache.save(quotes: [quote], savedAt: fetchedAt)
        firstCacheSize = (try cacheURL.resourceValues(
            forKeys: [.fileSizeKey]
        )).fileSize ?? Int.max
        try cache.save(quotes: [quote], savedAt: savedToday)
    } catch {
        fputs("market-data-self-test: cache write failed: \(error)\n", stderr)
        return 1
    }
    let cached = cache.load(allowedSecIDs: ["1.000001"])
    let cacheFiles = (try? FileManager.default.contentsOfDirectory(
        atPath: cacheDirectory.path
    )) ?? []
    let cacheSize = (try? cacheURL.resourceValues(forKeys: [.fileSizeKey]))?
        .fileSize ?? Int.max
    guard cached?.quotes == [quote],
          cached?.savedAt == savedToday,
          cached?.quotes.first?.fetchedAt == fetchedAt,
          cacheFiles == ["stock-quotes.json"],
          cacheSize == firstCacheSize,
          cacheSize <= StockQuoteCache.maximumBytes
    else {
        fputs("market-data-self-test: bounded cache failed\n", stderr)
        return 1
    }
    let unknownQuote = StockQuote(
        secid: "0.399001",
        code: "399001",
        name: "深证成指",
        latest: 10_842.18,
        change: -34.5,
        changePercent: -0.32,
        volume: 654_321,
        amount: 98_765,
        fetchedAt: fetchedAt.addingTimeInterval(60)
    )
    let visibleConfigurations = orderedMarkets?.stockQuotes ?? []
    let quotesBySecID = [quote.secid: quote, unknownQuote.secid: unknownQuote]
    guard let cached,
          stockQuoteUpdatedAt(
            configurations: visibleConfigurations,
            quotesBySecID: Dictionary(
                uniqueKeysWithValues: cached.quotes.map { ($0.secid, $0) }
            )
          ) == fetchedAt,
          stockQuoteUpdatedAt(
            configurations: visibleConfigurations,
            quotesBySecID: quotesBySecID
          ) == unknownQuote.fetchedAt,
          stockQuoteUpdatedAt(
            configurations: visibleConfigurations.filter {
                $0.secid != unknownQuote.secid
            },
            quotesBySecID: quotesBySecID
          ) == fetchedAt,
          stockQuoteUpdatedAt(
            configurations: [],
            quotesBySecID: quotesBySecID
          ) == nil,
          stockQuoteUpdatedAt(
            configurations: visibleConfigurations,
            quotesBySecID: [:]
          ) == nil else {
        fputs("market-data-self-test: quote timestamp or removed-row timestamp failed\n", stderr)
        return 1
    }
    do {
        try cache.save(
            quotes: [quote, unknownQuote],
            savedAt: fetchedAt.addingTimeInterval(2)
        )
    } catch {
        fputs("market-data-self-test: unknown cache setup failed: \(error)\n", stderr)
        return 1
    }
    guard cache.load(allowedSecIDs: ["1.000001"])?.quotes == [quote] else {
        fputs("market-data-self-test: unknown cache filtering failed\n", stderr)
        return 1
    }
    do {
        try Data("{invalid".utf8).write(to: cacheURL, options: .atomic)
    } catch {
        fputs("market-data-self-test: damaged cache setup failed: \(error)\n", stderr)
        return 1
    }
    guard cache.load(allowedSecIDs: ["1.000001"]) == nil else {
        fputs("market-data-self-test: damaged cache handling failed\n", stderr)
        return 1
    }
    do {
        try Data(
            repeating: 0,
            count: StockQuoteCache.maximumBytes + 1
        ).write(to: cacheURL, options: .atomic)
    } catch {
        fputs("market-data-self-test: oversized cache setup failed: \(error)\n", stderr)
        return 1
    }
    guard cache.load(allowedSecIDs: ["1.000001"]) == nil else {
        fputs("market-data-self-test: oversized cache handling failed\n", stderr)
        return 1
    }

    print(
        "market-data-self-test: parser=pass; stock-fixtures=pass; "
            + "crypto-fixtures=pass; deadline=pass; config=pass; schedule=pass; "
            + "boundaries=12/12; partial-failure=pass; timestamps=pass; "
            + "cache=pass; bounds=pass"
    )
    return 0
}

func printPanelPlacementOnce(savedStateOnly: Bool = false) -> Never {
    // CLI 路径也可能需要读取 NSScreen；先显式完成 AppKit 应用初始化。
    _ = NSApplication.shared
    let locator = PetWindowLocator()
    let result = savedStateOnly ? locator.locateSavedState() : locator.locate()
    guard let location = result else {
        fputs("没有找到已打开的 Codex 桌面窗口或已保存的位置\n", stderr)
        exit(1)
    }

    let placement = panelPlacement(
        petVisibleRect: location.visibleRect,
        panelSize: expandedPanelSize,
        screenVisibleFrame: location.screen.visibleFrame
    )
    print(
        "panel-location: source=\(location.source) "
            + "overlayX=\(Int(location.overlayRect.minX.rounded())) "
            + "overlayY=\(Int(location.overlayRect.minY.rounded())) "
            + "petCenterX=\(Int(location.visibleRect.midX.rounded())) "
            + "petTop=\(Int(location.visibleRect.maxY.rounded())) "
            + "panelX=\(Int(placement.origin.x)) "
            + "panelY=\(Int(placement.origin.y)) "
            + "gap=\(String(format: "%.1f", placement.actualGap)) "
            + "centerError=\(String(format: "%.1f", placement.centerError))"
    )
    exit(0)
}

func printPetWindowDiagnostics() -> Never {
    let diagnostics = PetWindowLocator().windowDiagnostics()
    if diagnostics.isEmpty {
        print("pet-window-diagnostics: 没有可见的 Codex/ChatGPT 窗口")
    } else {
        diagnostics.forEach { print($0) }
    }
    exit(0)
}

func runPlacementSelfTest() -> Never {
    struct TestCase {
        let name: String
        let petRect: NSRect
        let panelSize: NSSize
        let screenRect: NSRect
    }

    // Gap checks need enough headroom regardless of the enabled display widgets.
    let gapPanelSize = NSSize(width: 232, height: 143)
    let cases = [
        TestCase(
            name: "built-in-display",
            petRect: NSRect(x: 1_110, y: 318, width: 163, height: 170),
            panelSize: gapPanelSize,
            screenRect: NSRect(x: 0, y: 0, width: 1_512, height: 982)
        ),
        TestCase(
            name: "external-negative-origin",
            petRect: NSRect(x: -554, y: 500, width: 163, height: 170),
            panelSize: gapPanelSize,
            screenRect: NSRect(x: -1_920, y: -98, width: 1_920, height: 1_080)
        ),
        TestCase(
            name: "scaled-pet",
            petRect: NSRect(x: 420, y: 260, width: 204, height: 213),
            panelSize: gapPanelSize,
            screenRect: NSRect(x: 0, y: 0, width: 1_920, height: 1_080)
        ),
        TestCase(
            name: "collapsed-panel",
            petRect: NSRect(x: 280, y: 210, width: 120, height: 125),
            panelSize: collapsedPanelSize,
            screenRect: NSRect(x: 0, y: 0, width: 1_280, height: 720)
        ),
        TestCase(
            name: "left-screen-edge",
            petRect: NSRect(x: 8, y: 180, width: 80, height: 100),
            panelSize: gapPanelSize,
            screenRect: NSRect(x: 0, y: 0, width: 1_280, height: 720)
        ),
        TestCase(
            name: "right-screen-edge",
            petRect: NSRect(x: 1_192, y: 180, width: 80, height: 100),
            panelSize: gapPanelSize,
            screenRect: NSRect(x: 0, y: 0, width: 1_280, height: 720)
        ),
    ]

    for test in cases {
        // Preserve headroom at the original 14pt fixture position for any configured gap.
        let petRect = test.petRect.offsetBy(dx: 0, dy: 14 - panelPetGap)
        let placement = panelPlacement(
            petVisibleRect: petRect,
            panelSize: test.panelSize,
            screenVisibleFrame: test.screenRect
        )
        guard abs(placement.actualGap - panelPetGap) <= 0.01 else {
            fputs("\(test.name): gap=\(placement.actualGap), expected=\(panelPetGap)\n", stderr)
            exit(1)
        }
        guard abs(placement.centerError) <= 0.01 else {
            fputs("\(test.name): centerError=\(placement.centerError)\n", stderr)
            exit(1)
        }
    }

    let primaryScreen = NSRect(x: 0, y: 0, width: 1_512, height: 982)
    let secondaryScreen = NSRect(x: -1_920, y: -98, width: 1_920, height: 1_080)
    // Keep the unclamped origin at 680, exactly 7pt above the screen limit.
    let clampedPetY = 514 - panelPetGap
    let clampedCases: [(test: TestCase, expectedOrigin: NSPoint)] = [
        (
            TestCase(
                name: "tall-panel-primary-screen",
                petRect: NSRect(x: 1_110, y: clampedPetY, width: 163, height: 170),
                panelSize: NSSize(width: 232, height: 301),
                screenRect: primaryScreen
            ),
            NSPoint(x: 1_075.5, y: 673)
        ),
        (
            TestCase(
                name: "tall-panel-negative-origin",
                petRect: NSRect(x: -554, y: clampedPetY, width: 163, height: 170),
                panelSize: NSSize(width: 232, height: 301),
                screenRect: secondaryScreen
            ),
            NSPoint(x: -588.5, y: 673)
        ),
    ]
    for (test, expectedOrigin) in clampedCases {
        let placement = panelPlacement(
            petVisibleRect: test.petRect,
            panelSize: test.panelSize,
            screenVisibleFrame: test.screenRect
        )
        let frame = NSRect(origin: placement.origin, size: test.panelSize)
        guard placement.origin == expectedOrigin,
              frame.maxY == 974,
              test.screenRect.insetBy(dx: 8, dy: 8).contains(frame),
              placement.pointerCenterX == 116,
              abs(placement.centerError) <= 0.01,
              placement.actualGap == frame.minY + pointerTipBottomInset - test.petRect.maxY,
              abs(placement.actualGap - (panelPetGap - 7)) <= 0.01 else {
            fputs("\(test.name): expected origin=\(expectedOrigin) and 8pt screen margin, got \(placement)\n", stderr)
            exit(1)
        }
    }
    let standaloneSize = NSSize(width: 232, height: 143)
    let savedSecondaryOrigin = NSPoint(x: -500, y: 400)
    guard standalonePanelOrigin(
        savedOrigin: savedSecondaryOrigin,
        panelSize: standaloneSize,
        screenVisibleFrames: [primaryScreen, secondaryScreen],
        preferredScreenVisibleFrame: primaryScreen
    ) == savedSecondaryOrigin else {
        fputs("standalone-placement: saved secondary position was not preserved\n", stderr)
        exit(1)
    }
    guard standalonePanelOrigin(
        savedOrigin: NSPoint(x: 5_000, y: 5_000),
        panelSize: standaloneSize,
        screenVisibleFrames: [primaryScreen, secondaryScreen],
        preferredScreenVisibleFrame: primaryScreen
    ) == NSPoint(x: 1_256, y: 815) else {
        fputs("standalone-placement: offscreen position did not use preferred screen\n", stderr)
        exit(1)
    }
    guard standalonePanelOrigin(
        savedOrigin: NSPoint(x: 1_450, y: 950),
        panelSize: standaloneSize,
        screenVisibleFrames: [primaryScreen, secondaryScreen],
        preferredScreenVisibleFrame: secondaryScreen
    ) == NSPoint(x: 1_272, y: 831) else {
        fputs("standalone-placement: partially visible position was not constrained\n", stderr)
        exit(1)
    }

    guard PetWindowLocator.stateCompatibilitySelfTest(),
          PetWindowLocator.candidateOwnershipSelfTest()
    else {
        fputs("pet-state-compatibility: state parsing or self-window rejection failed\n", stderr)
        exit(1)
    }

    let staleStateURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-panel-stale-display-state-\(UUID().uuidString).json")
    let staleState = #"{"electron-avatar-overlay-open":true,"electron-avatar-overlay-bounds":{"x":500,"y":300,"displayId":2,"placement":"top-end","byDisplayId":{"3":{"x":100,"y":300,"width":356,"height":320,"displayId":3,"placement":"top-end","mascot":{"left":221,"top":196,"width":107,"height":116}}}}}"#
    do {
        try Data(staleState.utf8).write(to: staleStateURL)
    } catch {
        fputs("cross-display-stale-anchor: cannot create state fixture: \(error)\n", stderr)
        exit(1)
    }
    defer { try? FileManager.default.removeItem(at: staleStateURL) }
    setenv("CODEX_STATUS_PANEL_STATE_FILE", staleStateURL.path, 1)
    setenv("CODEX_PANEL_STATE_FILE", staleStateURL.path, 1)

    if let staleLocation = PetWindowLocator().locateSavedState() {
        fputs(
            "cross-display-stale-anchor: expected no saved location, got \(staleLocation.source)\n",
            stderr
        )
        exit(1)
    }

    let currentOverlay = NSRect(x: 1_477, y: 50, width: 408, height: 400)
    guard let fallbackRect = geometricFallbackVisibleRect(in: currentOverlay) else {
        fputs("current-window-geometry: expected a fallback rectangle\n", stderr)
        exit(1)
    }
    guard abs(fallbackRect.midX - currentOverlay.midX) <= 0.01 else {
        fputs("current-window-geometry: center mismatch\n", stderr)
        exit(1)
    }
    let expectedTop = currentOverlay.maxY - 274
    guard abs(fallbackRect.maxY - expectedTop) <= 0.01 else {
        fputs("current-window-geometry: top mismatch\n", stderr)
        exit(1)
    }

    print("placement-self-test: 13/13 passed; standalone=3/3; legacy-state=pass; compact-state=pass; anchor-state=pass; self-window=pass; gap=\(String(format: "%.1f", panelPetGap)); centerError=0.0; screen-clamp=2/2")
    exit(0)
}

private func taskProgressIncrementalFailures(now: Date) throws -> [String] {
    let fileManager = FileManager.default
    let fixtureDirectory = fileManager.temporaryDirectory.appendingPathComponent(
        "codex-status-panel-task-progress-\(UUID().uuidString)",
        isDirectory: true
    )
    try fileManager.createDirectory(
        at: fixtureDirectory,
        withIntermediateDirectories: true
    )
    defer { try? fileManager.removeItem(at: fixtureDirectory) }

    let sessionMetadata = #"{"type":"session_meta","payload":{"thread_source":"user"}}"#
    let navigationThreadID = "12345678-1234-4abc-8def-1234567890ab"
    let navigationMetadata = #"{"type":"session_meta","payload":{"id":"\#(navigationThreadID)","cwd":"/tmp/navigation-project","originator":"codex-tui","source":"cli","thread_source":"user"}}"#
    let userMessage = #"{"type":"event_msg","payload":{"type":"user_message","message":"阶段二增量任务"}}"#
    let started = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
    let endTimestamp = ISO8601DateFormatter().string(from: now)
    let completed = #"{"timestamp":"\#(endTimestamp)","type":"event_msg","payload":{"type":"task_complete"}}"#
    let taskFailed = #"{"timestamp":"\#(endTimestamp)","type":"event_msg","payload":{"type":"task_failed"}}"#
    let aborted = #"{"timestamp":"\#(endTimestamp)","type":"event_msg","payload":{"type":"turn_aborted"}}"#
    let request = #"{"type":"response_item","payload":{"type":"function_call","name":"request_user_input","call_id":"call-stage-2"}}"#
    let response = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call-stage-2"}}"#
    let cliApproval = #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"date\",\"sandbox_permissions\":\"require_escalated\"}","call_id":"call-cli-incremental"}}"#
    var clockOffset: TimeInterval = 0
    var failures: [String] = []

    func nextDate() -> Date {
        clockOffset += 1
        return now.addingTimeInterval(clockOffset)
    }

    @discardableResult
    func setModificationDate(for url: URL) throws -> Date {
        let date = nextDate()
        try fileManager.setAttributes(
            [.modificationDate: date],
            ofItemAtPath: url.path
        )
        return date
    }

    @discardableResult
    func writeLines(_ lines: [String], to url: URL) throws -> Date {
        let text = lines.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: url, options: .atomic)
        return try setModificationDate(for: url)
    }

    @discardableResult
    func append(_ data: Data, to url: URL) throws -> Date {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        return try setModificationDate(for: url)
    }

    @discardableResult
    func overwriteInPlace(_ lines: [String], at url: URL) throws -> Date {
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        return try setModificationDate(for: url)
    }

    func makeReader(
        urls: @escaping () -> [URL]
    ) -> CodexTaskProgressReader {
        CodexTaskProgressReader(
            rolloutURLsProvider: urls,
            threadTitlesOverride: [:],
            unreadThreadIDsOverride: [],
            orcaTitleReader: OrcaTaskTitleReader { nil }
        )
    }

    func record(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }

    let lifecycleURL = fixtureDirectory.appendingPathComponent("lifecycle.jsonl")
    try writeLines([sessionMetadata, userMessage, started], to: lifecycleURL)
    let lifecycleReader = makeReader { [lifecycleURL] }
    let initial = lifecycleReader.read(at: nextDate())
    record(
        "initial-rebuild",
        initial.kind == .running
            && initial.items.first?.title == "阶段二增量任务"
            && lifecycleReader.lastReadDiagnostics.fullRebuildCount == 1
            && lifecycleReader.lastReadDiagnostics.bytesRead > 0
    )

    let unchanged = lifecycleReader.read(at: nextDate())
    record(
        "unchanged-zero-read",
        unchanged == initial
            && lifecycleReader.lastReadDiagnostics.bytesRead == 0
            && lifecycleReader.lastReadDiagnostics.cacheHitCount == 1
    )

    let requestData = Data((request + "\n").utf8)
    try append(requestData, to: lifecycleURL)
    let waiting = lifecycleReader.read(at: nextDate())
    record(
        "append-waiting",
        waiting.kind == .waitingForInput
            && lifecycleReader.lastReadDiagnostics.bytesRead == requestData.count
            && lifecycleReader.lastReadDiagnostics.incrementalReadCount == 1
            && lifecycleReader.lastReadDiagnostics.fullRebuildCount == 0
    )

    let responseData = Data((response + "\n").utf8)
    try append(responseData, to: lifecycleURL)
    let resumed = lifecycleReader.read(at: nextDate())
    record(
        "append-resumed",
        resumed.kind == .running
            && lifecycleReader.lastReadDiagnostics.bytesRead == responseData.count
            && lifecycleReader.lastReadDiagnostics.incrementalReadCount == 1
    )

    let completedData = Data((completed + "\n").utf8)
    try append(completedData, to: lifecycleURL)
    let completedSnapshot = lifecycleReader.read(at: nextDate())
    record(
        "append-completed",
        completedSnapshot.kind == .completed
            && lifecycleReader.lastReadDiagnostics.bytesRead == completedData.count
            && lifecycleReader.lastReadDiagnostics.incrementalReadCount == 1
    )

    let partialURL = fixtureDirectory.appendingPathComponent("partial.jsonl")
    try writeLines([sessionMetadata, started], to: partialURL)
    let partialReader = makeReader { [partialURL] }
    _ = partialReader.read(at: nextDate())
    let requestBytes = Data(cliApproval.utf8)
    let splitIndex = requestBytes.count / 2
    let firstHalf = requestBytes.subdata(in: 0..<splitIndex)
    let secondHalf = requestBytes.subdata(in: splitIndex..<requestBytes.count)
        + Data("\n".utf8)
    try append(firstHalf, to: partialURL)
    let partialSnapshot = partialReader.read(at: nextDate())
    let firstHalfWasBuffered = partialSnapshot.kind == .running
        && partialReader.lastReadDiagnostics.completeLineCount == 0
    try append(secondHalf, to: partialURL)
    let completedPartialSnapshot = partialReader.read(at: nextDate())
    record(
        "partial-cli-approval-line-once",
        firstHalfWasBuffered
            && completedPartialSnapshot.kind == .waitingForInput
            && partialReader.lastReadDiagnostics.completeLineCount == 1
            && partialReader.lastReadDiagnostics.bytesRead == secondHalf.count
    )

    let truncatedURL = fixtureDirectory.appendingPathComponent("truncated.jsonl")
    try writeLines([sessionMetadata, userMessage, started], to: truncatedURL)
    let truncatedReader = makeReader { [truncatedURL] }
    _ = truncatedReader.read(at: nextDate())
    let truncatedTitle = #"{"type":"event_msg","payload":{"type":"user_message","message":"截断后任务"}}"#
    try overwriteInPlace(
        [sessionMetadata, truncatedTitle, started],
        at: truncatedURL
    )
    let truncatedSnapshot = truncatedReader.read(at: nextDate())
    record(
        "truncated-rebuild",
        truncatedSnapshot.items.first?.title == "截断后任务"
            && truncatedReader.lastReadDiagnostics.fullRebuildCount == 1
    )

    let replacedURL = fixtureDirectory.appendingPathComponent("replaced.jsonl")
    try writeLines([sessionMetadata, userMessage, started], to: replacedURL)
    let replacedReader = makeReader { [replacedURL] }
    _ = replacedReader.read(at: nextDate())
    try fileManager.removeItem(at: replacedURL)
    let replacementTitle = #"{"type":"event_msg","payload":{"type":"user_message","message":"替换后任务"}}"#
    try writeLines([sessionMetadata, replacementTitle, started], to: replacedURL)
    let replacedSnapshot = replacedReader.read(at: nextDate())
    record(
        "same-path-replacement",
        replacedSnapshot.items.first?.title == "替换后任务"
            && replacedReader.lastReadDiagnostics.fullRebuildCount == 1
    )

    let oversizedURL = fixtureDirectory.appendingPathComponent("oversized.jsonl")
    try writeLines([sessionMetadata, started], to: oversizedURL)
    let oversizedReader = makeReader { [oversizedURL] }
    _ = oversizedReader.read(at: nextDate())
    let oversizedRecord = "{\"type\":\"noop\",\"padding\":\""
        + String(repeating: "x", count: 1_048_576 + 1_024)
        + "\"}\n"
    try append(Data(oversizedRecord.utf8), to: oversizedURL)
    let oversizedSnapshot = oversizedReader.read(at: nextDate())
    record(
        "oversized-bounded-rebuild",
        oversizedSnapshot.kind == .running
            && oversizedReader.lastReadDiagnostics.fullRebuildCount == 1
            && oversizedReader.lastReadDiagnostics.incrementalReadCount == 0
            && oversizedReader.lastReadDiagnostics.bytesRead <= 1_048_576
    )

    let irrelevantURL = fixtureDirectory.appendingPathComponent("irrelevant.jsonl")
    try writeLines([sessionMetadata, started], to: irrelevantURL)
    let irrelevantReader = makeReader { [irrelevantURL] }
    _ = irrelevantReader.read(at: nextDate())
    let irrelevantRecord = "{\"type\":\"noop\",\"padding\":\""
        + String(repeating: "界", count: 170_000)
        + "\"}\n"
    let irrelevantData = Data(irrelevantRecord.utf8)
    try append(irrelevantData, to: irrelevantURL)
    let irrelevantSnapshot = irrelevantReader.read(at: nextDate())
    record(
        "irrelevant-byte-filter",
        irrelevantSnapshot.kind == .running
            && irrelevantReader.lastReadDiagnostics.bytesRead == irrelevantData.count
            && irrelevantReader.lastReadDiagnostics.incrementalReadCount == 1
            && irrelevantReader.lastReadDiagnostics.stringFilterLineCount == 0
            && irrelevantReader.lastReadDiagnostics.jsonDecodingAttemptCount == 0
    )

    let middleURL = fixtureDirectory.appendingPathComponent("middle.jsonl")
    let middleTitle = #"{"type":"event_msg","payload":{"type":"user_message","message":"中段读取任务"}}"#
    let middleData = Data(
        (navigationMetadata + "\n"
            + String(repeating: "x", count: 1_048_576 + 4_096)
            + "\n\(middleTitle)\n\(started)\n").utf8
    )
    try middleData.write(to: middleURL, options: .atomic)
    try setModificationDate(for: middleURL)
    let middleReader = makeReader { [middleURL] }
    let middleSnapshot = middleReader.read(at: nextDate())
    record(
        "middle-first-line-discarded",
        middleSnapshot.items.first?.title == "中段读取任务"
            && middleSnapshot.items.first?.target?.threadID == navigationThreadID
            && middleSnapshot.items.first?.target?.client == .cli
            && middleSnapshot.items.first?.target?.workingDirectory
                == "/tmp/navigation-project"
            && middleReader.lastReadDiagnostics.bytesRead <= 1_048_576
    )

    let firstCacheURL = fixtureDirectory.appendingPathComponent("cache-1.jsonl")
    let secondCacheURL = fixtureDirectory.appendingPathComponent("cache-2.jsonl")
    let firstCacheTitle = #"{"type":"event_msg","payload":{"type":"user_message","message":"缓存一"}}"#
    let secondCacheTitle = #"{"type":"event_msg","payload":{"type":"user_message","message":"缓存二"}}"#
    try writeLines([sessionMetadata, firstCacheTitle, started], to: firstCacheURL)
    try writeLines([sessionMetadata, secondCacheTitle, started], to: secondCacheURL)
    var cachedURLs = [firstCacheURL]
    let evictionReader = makeReader { cachedURLs }
    _ = evictionReader.read(at: nextDate())
    cachedURLs = [secondCacheURL]
    let secondCacheSnapshot = evictionReader.read(at: nextDate())
    record(
        "cache-eviction",
        secondCacheSnapshot.items.first?.title == "缓存二"
            && evictionReader.lastReadDiagnostics.cacheEntryCount == 1
    )

    let spacedErrorURL = fixtureDirectory.appendingPathComponent("spaced-error.jsonl")
    let spacedError = #"{"timestamp" : "\#(endTimestamp)", "type" : "event_msg", "payload" : {"type" : "error"}}"#
    try writeLines([sessionMetadata, spacedError], to: spacedErrorURL)
    let spacedErrorReader = makeReader { [spacedErrorURL] }
    record(
        "spaced-error-marker",
        spacedErrorReader.read(at: nextDate()).kind == .failed
    )

    let semanticURL = fixtureDirectory.appendingPathComponent("semantic.jsonl")
    let unicodeTitle = #"{"type" : "event_msg", "payload" : {"type" : "user_message", "message" : "蓝色小龙任务"}}"#
    let semanticLines = [unicodeTitle, started, request, response, completed]
    try writeLines([sessionMetadata] + semanticLines, to: semanticURL)
    let semanticReader = makeReader { [semanticURL] }
    let semanticSnapshot = semanticReader.read(at: nextDate())
    let referenceSnapshot = CodexTaskProgressReader.parse(
        lines: semanticLines,
        modificationDate: try semanticURL.resourceValues(
            forKeys: [.contentModificationDateKey]
        ).contentModificationDate ?? now,
        now: nextDate(),
        target: CodexTaskProgressReader.taskTarget(
            sessionMetadataLine: sessionMetadata,
            rolloutURL: semanticURL
        )
    )
    record("semantic-equivalence", semanticSnapshot == referenceSnapshot)

    let orcaURL = fixtureDirectory.appendingPathComponent("orca-title.jsonl")
    let orcaContext = ##"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions\n<INSTRUCTIONS>项目规则</INSTRUCTIONS>"},{"type":"input_text","text":"<environment_context>环境说明</environment_context>"}]}}"##
    let orcaMessage = #"{"type": "response_item", "payload": {"type": "message", "role": "user", "content":[{"type":"input_text","text":"[Image #1] 排查 Orca 标题"},{"type":"input_text","text":"<image name=\"example\"/>"},{"type":"input_image"},{"type":"input_text","text":"</image>"}]}}"#
    let orcaReminder = #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<system-reminder>系统提醒</system-reminder>"}]}}"#
    let assistantMessage = #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"不是用户任务"}]}}"#
    let orcaReader = makeReader { [orcaURL] }
    let orcaStart = [sessionMetadata, started, orcaContext, assistantMessage]
    let contextDate = try writeLines(orcaStart, to: orcaURL)
    let initialOrcaTitle = orcaReader.read(at: contextDate).items.first?.title
    let orcaAppend = Data("\(orcaMessage)\n\(orcaReminder)\n".utf8)
    let messageDate = try append(orcaAppend, to: orcaURL)
    let orcaSnapshot = orcaReader.read(at: messageDate)
    let orcaReference = CodexTaskProgressReader.parse(
        lines: orcaStart + [orcaMessage, orcaReminder],
        modificationDate: contextDate,
        now: messageDate,
        target: orcaSnapshot.items.first?.target
    )
    record(
        "orca-response-title-incremental-and-rebuild",
        initialOrcaTitle == "Codex 任务"
            && orcaSnapshot.items.first?.title == "排查 Orca 标题"
            && orcaSnapshot == orcaReference
            && orcaReader.lastReadDiagnostics.incrementalReadCount == 1
            && makeReader { [orcaURL] }.read(at: messageDate).items.first?.title == "排查 Orca 标题"
    )
    let orcaNextMessage = #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"You are working inside Orca, a multi-agent IDE. You are a dispatched worker.\n=== CLI COMMANDS ===\nCoordinator instructions.\n=== TASK ===\n新一轮 Orca 任务"}]}}"#
    let nextOrcaDate = try append(Data("\(completed)\n\(started)\n\(orcaNextMessage)\n".utf8), to: orcaURL)
    record(
        "orca-next-turn-title",
        orcaReader.read(at: nextOrcaDate).items.first?.title == "新一轮 Orca 任务"
    )
    let legacyAndOrca = CodexTaskProgressReader.parse(
        lines: [orcaMessage, started, orcaReminder, userMessage],
        modificationDate: messageDate,
        now: messageDate
    )
    record(
        "explicit-user-event-wins-over-response-message",
        legacyAndOrca.items.first?.title == "阶段二增量任务"
    )

    let failedURL = fixtureDirectory.appendingPathComponent("task-failed.jsonl")
    try writeLines([sessionMetadata, started], to: failedURL)
    let failedReader = makeReader { [failedURL] }
    _ = failedReader.read(at: nextDate())
    let taskFailedData = Data((taskFailed + "\n").utf8)
    try append(taskFailedData, to: failedURL)
    let failedSnapshot = failedReader.read(at: nextDate())
    record(
        "append-task-failed",
        failedSnapshot.kind == .failed
            && failedReader.lastReadDiagnostics.bytesRead == taskFailedData.count
            && failedReader.lastReadDiagnostics.incrementalReadCount == 1
    )

    let abortedURL = fixtureDirectory.appendingPathComponent("turn-aborted.jsonl")
    try writeLines([sessionMetadata, started], to: abortedURL)
    let abortedReader = makeReader { [abortedURL] }
    _ = abortedReader.read(at: nextDate())
    let abortedData = Data((aborted + "\n").utf8)
    try append(abortedData, to: abortedURL)
    let abortedSnapshot = abortedReader.read(at: nextDate())
    record(
        "append-turn-aborted",
        abortedSnapshot.kind == .failed
            && abortedReader.lastReadDiagnostics.bytesRead == abortedData.count
            && abortedReader.lastReadDiagnostics.incrementalReadCount == 1
    )

    return failures
}

private func orcaTaskTitleFailures(now: Date) throws -> [String] {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let firstID = "12345678-1234-4abc-8def-1234567890ab"
    let secondID = "87654321-4321-4cba-8fed-ba0987654321"
    let unknownID = "abcdef12-3456-4abc-8def-abcdef123456"
    func agent(
        _ id: String, _ title: String, kind: String = "chat", host: String = "local",
        threadID: String? = nil
    ) -> [String: Any] {
        var value: [String: Any] = [
            "orcaSessionId": id, "kind": kind, "agent": "codex", "hostId": host, "title": title,
        ]
        value["threadId"] = threadID
        return value
    }
    func response(_ agents: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["ok": true, "result": ["agents": agents]])
    }
    var currentData: Data? = try response([
        agent(firstID.uppercased(), "核实标准 UniApp 构建"),
        agent(secondID, "构建独立安卓离线界面测试 APK"),
        agent(unknownID, "远端同名会话", host: "remote"),
        agent(unknownID, "终端会话", kind: "terminal"),
        agent(unknownID, "  "),
        agent("invalid id", "无效 ID"),
    ])
    var loads = 0
    let titles = OrcaTaskTitleReader {
        loads += 1
        return currentData
    }
    var failures: [String] = []
    func record(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
    record("filter-unrelated-agents", OrcaTaskTitleReader.titles(from: currentData!)?.bySessionID == [
        firstID: "核实标准 UniApp 构建", secondID: "构建独立安卓离线界面测试 APK",
    ])
    record("reject-invalid-json", OrcaTaskTitleReader.titles(from: Data("invalid".utf8)) == nil)
    record("reject-error-response", OrcaTaskTitleReader.titles(from: Data(#"{"ok":false}"#.utf8)) == nil)

    let started = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
    let regularURL = directory.appendingPathComponent("regular.jsonl")
    try Data("\(started)\n".utf8).write(to: regularURL)
    func makeReader(_ urls: [URL]) -> CodexTaskProgressReader {
        CodexTaskProgressReader(rolloutURLsProvider: { urls }, threadTitlesOverride: [:],
                                unreadThreadIDsOverride: [], orcaTitleReader: titles)
    }
    _ = makeReader([regularURL]).read(at: now)
    record("ordinary-task-does-not-query-orca", loads == 0)

    var urls: [URL] = []
    for (index, id) in [firstID, secondID, unknownID].enumerated() {
        let prompt = """
        You are working inside Orca, a multi-agent IDE. You are a dispatched worker.
        Your coordinator's Orca session ID is: orca_session_id:\(unknownID)
        Your Orca session ID is: orca_session_id:\(id.uppercased())
        === TASK ===
        任务正文 \(index)
        """
        let payload: [String: Any] = index == 1
            ? ["type": "user_message", "message": prompt]
            : ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt]]]
        let data = try JSONSerialization.data(withJSONObject: [
            "type": index == 1 ? "event_msg" : "response_item", "payload": payload,
        ])
        let message = String(decoding: data, as: UTF8.self)
        let lines = index == 1 ? [message, started] : [started, message]
        let url = directory.appendingPathComponent("worker-\(index).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        urls.append(url)
    }
    let reader = makeReader(urls)
    let expected = Set(["核实标准 UniApp 构建", "构建独立安卓离线界面测试 APK", "任务正文 2"])
    let workerItems = reader.readResult(at: now).allItems
    record("exact-worker-id-not-coordinator", Set(workerItems.map(\.title)) == expected
        && Set(workerItems.compactMap { $0.target?.orcaSessionID }) == Set([firstID, secondID, unknownID]))
    record("one-query-for-multiple-workers", loads == 1)
    _ = reader.readResult(at: now.addingTimeInterval(1))
    record("query-is-throttled", loads == 1)
    currentData = try response([agent(firstID, "重命名后的 Orca 标签")])
    let renamed = reader.readResult(at: now.addingTimeInterval(16))
    record("rename-without-log-changes", renamed.allItems.contains { $0.title == "重命名后的 Orca 标签" }
           && reader.lastReadDiagnostics.bytesRead == 0 && loads == 2)
    record("missing-worker-falls-back", renamed.allItems.contains { $0.title == "任务正文 1" })
    currentData = nil
    record("unavailable-keeps-cache", reader.readResult(at: now.addingTimeInterval(32)).allItems
        .contains { $0.title == "重命名后的 Orca 标签" })
    currentData = try response([])
    record("removed-worker-falls-back", reader.readResult(at: now.addingTimeInterval(48)).allItems
        .contains { $0.title == "任务正文 0" })

    let lateURL = directory.appendingPathComponent("late.jsonl")
    try Data("\(started)\n".utf8).write(to: lateURL)
    let lateReader = makeReader([lateURL])
    _ = lateReader.read(at: now.addingTimeInterval(49))
    let handle = try FileHandle(forWritingTo: lateURL)
    defer { try? handle.close() }
    try handle.seekToEnd()
    let message = #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"You are working inside Orca, a multi-agent IDE.\nYour Orca session ID is: orca_session_id:\#(firstID)\n=== TASK ===\n延迟到达的任务正文"}]}}"#
    try handle.write(contentsOf: Data("\(message)\n".utf8))
    currentData = try response([agent(firstID, "延迟到达的 Orca 标签")])
    record("incremental-worker-id", lateReader.read(at: now.addingTimeInterval(64)).items.first?.title
           == "延迟到达的 Orca 标签" && lateReader.lastReadDiagnostics.incrementalReadCount == 1)
    let largeURL = directory.appendingPathComponent("large-orca.jsonl")
    let metadata = #"{"type":"session_meta","payload":{"originator":"orca_desktop"}}"#
    let largeLog = "\(metadata)\n\(started)\n\(message)\n"
        + String(repeating: "x", count: 1_100_000) + "\n\(started)\n"
    try Data(largeLog.utf8).write(to: largeURL)
    record("worker-id-outside-log-tail", makeReader([largeURL]).read(at: now.addingTimeInterval(65))
        .items.first?.title == "延迟到达的 Orca 标签")

    let firstThreadID = "11111111-1234-4abc-8def-1234567890ab"
    let secondThreadID = "22222222-4321-4cba-8fed-ba0987654321"
    let legacyID = "codex_70c5bb37_07ae_49d5_912a_43619c3067cc"
    let legacyThreadID = "33333333-4321-4cba-8fed-ba0987654321"
    let ordinaryAgents = [
        agent(firstID, "第一个 Orca 标签", threadID: firstThreadID.uppercased()),
        agent(secondID, "第二个 Orca 标签", threadID: secondThreadID),
        agent(legacyID, "旧格式 Orca 标签", threadID: legacyThreadID),
        agent(unknownID, "远端不可覆盖", host: "remote", threadID: firstThreadID),
    ]
    var ordinaryData: Data? = try response(ordinaryAgents)
    var ordinaryLoads = 0
    let ordinaryTitles = OrcaTaskTitleReader {
        ordinaryLoads += 1
        return ordinaryData
    }
    func ordinaryLog(_ threadID: String, originator: String = "orca_desktop") -> String {
        let metadata = #"{"type":"session_meta","payload":{"id":"\#(threadID)","originator":"\#(originator)","cwd":"/tmp/same-project"}}"#
        let message = #"{"type":"event_msg","payload":{"type":"user_message","message":"确认"}}"#
        return "\(metadata)\n\(started)\n\(message)\n"
    }
    var ordinaryURLs: [URL] = []
    for (index, id) in [firstThreadID, secondThreadID, legacyThreadID].enumerated() {
        let name = index == 0 ? "ordinary-\(id).jsonl" : "ordinary-\(index).jsonl"
        let url = directory.appendingPathComponent(name)
        try Data(ordinaryLog(id).utf8).write(to: url)
        ordinaryURLs.append(url)
    }
    let cliURL = directory.appendingPathComponent("rollout-\(firstThreadID).jsonl")
    try Data(ordinaryLog(firstThreadID, originator: "codex-tui").utf8).write(to: cliURL)
    let ordinaryReader = CodexTaskProgressReader(
        rolloutURLsProvider: { ordinaryURLs + [cliURL] },
        threadTitlesOverride: [firstThreadID: "旧的 Codex 会话名"],
        unreadThreadIDsOverride: [], orcaTitleReader: ordinaryTitles
    )
    let ordinary = ordinaryReader.readResult(at: now)
    record("ordinary-orca-uses-thread-id-without-worker-prompt",
           Set(ordinary.allItems.filter { $0.target?.client == .orca }.map(\.title))
            == Set(["第一个 Orca 标签", "第二个 Orca 标签", "旧格式 Orca 标签"]))
    record("non-orca-session-keeps-index-title", ordinary.allItems.contains {
        $0.target?.client == .cli && $0.title == "旧的 Codex 会话名"
    })
    record("ordinary-chats-share-one-query", ordinaryLoads == 1)
    let confirmHandle = try FileHandle(forWritingTo: ordinaryURLs[0])
    try confirmHandle.seekToEnd()
    try confirmHandle.write(contentsOf: Data((#"{"type":"event_msg","payload":{"type":"user_message","message":"继续修复"}}"# + "\n").utf8))
    try confirmHandle.close()
    let continued = ordinaryReader.readResult(at: now.addingTimeInterval(1))
    record("followup-message-does-not-replace-orca-title", continued.allItems.contains {
        $0.target?.client == .orca && $0.target?.threadID == firstThreadID && $0.title == "第一个 Orca 标签"
    })
    record("ordinary-query-is-throttled", ordinaryLoads == 1)
    ordinaryData = try response([agent(firstID, "重命名的普通聊天", threadID: firstThreadID)])
    let ordinaryRenamed = ordinaryReader.readResult(at: now.addingTimeInterval(16))
    record("ordinary-rename-without-log-changes", ordinaryRenamed.allItems.contains {
        $0.title == "重命名的普通聊天"
    } && ordinaryReader.lastReadDiagnostics.bytesRead == 0 && ordinaryLoads == 2)
    record("unmapped-ordinary-session-falls-back", ordinaryRenamed.allItems.contains {
        $0.target?.threadID == secondThreadID && $0.title == "确认"
    })
    ordinaryData = nil
    record("ordinary-unavailable-keeps-cache", ordinaryReader.readResult(at: now.addingTimeInterval(32))
        .allItems.contains { $0.title == "重命名的普通聊天" })
    let unavailableReader = CodexTaskProgressReader(
        rolloutURLsProvider: { [ordinaryURLs[1]] }, threadTitlesOverride: [:],
        unreadThreadIDsOverride: [], orcaTitleReader: OrcaTaskTitleReader { nil }
    )
    record("ordinary-unavailable-without-cache-falls-back", unavailableReader.read(at: now)
        .items.first?.title == "确认")
    let ambiguousData = try response([
        agent(firstID, "标签一", threadID: firstThreadID),
        agent(secondID, "标签二", threadID: firstThreadID),
        agent(legacyID, "无效线程", threadID: "invalid-thread"),
    ])
    record("ambiguous-thread-title-is-not-guessed", OrcaTaskTitleReader.titles(from: ambiguousData)?
        .byThreadID.isEmpty == true)
    let prefixedURL = directory.appendingPathComponent("prefixed-worker.jsonl")
    let prefixedPrompt = "You are working inside Orca, a multi-agent IDE.\r\n"
        + "Your coordinator's Orca session ID is: orca_session_id:\(firstID)\r\n"
        + "Your Orca session ID is: orca_session_id:\(legacyID)\r\n=== TASK ===\r\n任务正文"
    let prefixedRecord = try JSONSerialization.data(withJSONObject: [
        "type": "event_msg", "payload": ["type": "user_message", "message": prefixedPrompt],
    ])
    try Data(("\(metadata)\n\(started)\n" + String(decoding: prefixedRecord, as: UTF8.self) + "\n").utf8)
        .write(to: prefixedURL)
    let prefixedReader = CodexTaskProgressReader(rolloutURLsProvider: { [prefixedURL] },
        threadTitlesOverride: [:], unreadThreadIDsOverride: [],
        orcaTitleReader: OrcaTaskTitleReader { try? response([agent(legacyID, "带前缀会话标题")]) })
    let prefixedItems = prefixedReader.readResult(at: now).allItems
    record("prefixed-worker-id-with-crlf", prefixedItems.first?.title == "带前缀会话标题"
        && prefixedItems.first?.target?.orcaSessionID == legacyID)
    return failures
}

func runOrcaTaskTitleSelfTest() {
    do {
        let failures = try orcaTaskTitleFailures(now: Date(timeIntervalSince1970: 1_800_000_000))
        guard failures.isEmpty else {
            fputs("orca-task-titles-self-test: failed: \(failures.joined(separator: ", "))\n", stderr)
            exit(1)
        }
        print("orca-task-titles-self-test: passed; worker-identity=pass; rename=pass; fallback=pass; no-live-runtime")
        exit(0)
    } catch {
        fputs("orca-task-titles-self-test: fixture failure: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

private func codexTerminalVisibilityFailures() throws -> [String] {
    let fileManager = FileManager.default
    let fixtureDirectory = fileManager.temporaryDirectory.appendingPathComponent(
        "codex-status-panel-task-visibility-\(UUID().uuidString)",
        isDirectory: true
    )
    try fileManager.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: fixtureDirectory) }

    let threadID = "12345678-1234-4abc-8def-1234567890ab"
    let url = fixtureDirectory.appendingPathComponent("rollout-\(threadID).jsonl")
    let endedAt = Date(timeIntervalSince1970: 1_800_000_000.125)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let started = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
    let request = #"{"type":"response_item","payload":{"type":"function_call","name":"request_user_input","call_id":"visibility-request"}}"#
    var failures: [String] = []

    func terminal(_ type: String, at date: Date) -> String {
        #"{"timestamp":"\#(formatter.string(from: date))","type":"event_msg","payload":{"type":"\#(type)"}}"#
    }

    func makeReader(unreadIDs: Set<String>) -> CodexTaskProgressReader {
        CodexTaskProgressReader(
            rolloutURLsProvider: { [url] },
            threadTitlesOverride: [:],
            unreadThreadIDsOverride: unreadIDs,
            orcaTitleReader: OrcaTaskTitleReader { nil }
        )
    }

    func record(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }

    let cases: [(String, TaskProgressKind, TimeInterval)] = [
        ("task_complete", .completed, 120),
        ("task_failed", .failed, 300),
        ("turn_aborted", .failed, 300),
        ("error", .failed, 300),
    ]
    for (event, kind, visibility) in cases {
        let endEvent = terminal(event, at: endedAt)
        try Data("\(started)\n\(endEvent)\n".utf8).write(to: url, options: .atomic)
        let expiresAt = endedAt.addingTimeInterval(visibility)
        let justBeforeExpiry = expiresAt.addingTimeInterval(-0.125)
        let unreadReader = makeReader(unreadIDs: [threadID])
        record("\(event)-unread-visible", unreadReader.read(at: justBeforeExpiry).kind == kind)
        record("\(event)-read-visible", makeReader(unreadIDs: []).read(at: justBeforeExpiry).kind == kind)
        let expired = unreadReader.readResult(at: expiresAt)
        record(
            "\(event)-expires-from-cache",
            expired.snapshot == .idle && expired.allItems.isEmpty
                && unreadReader.lastReadDiagnostics.cacheHitCount == 1
        )

        let afterExpiry = expiresAt.addingTimeInterval(10)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        // 后补的普通日志和重复的结束事件都不能重新开始倒计时。
        let duplicateEnd = terminal(event, at: afterExpiry)
        try handle.write(contentsOf: Data("{\"type\":\"noop\"}\n\(duplicateEnd)\n".utf8))
        try fileManager.setAttributes([.modificationDate: afterExpiry], ofItemAtPath: url.path)
        record("\(event)-still-expired-after-append", unreadReader.read(at: afterExpiry) == .idle)
        record("\(event)-still-expired-after-restart", makeReader(unreadIDs: [threadID]).read(at: afterExpiry) == .idle)

        try handle.write(contentsOf: Data("\(started)\n\(request)\n".utf8))
        record("\(event)-new-turn-waits", unreadReader.read(at: afterExpiry).kind == .waitingForInput)
        let nextEnd = terminal(event, at: afterExpiry)
        try handle.write(contentsOf: Data("\(nextEnd)\n".utf8))
        record("\(event)-new-turn-ends", unreadReader.read(at: afterExpiry).kind == kind)
    }

    let missingTimestamp = #"{"type":"event_msg","payload":{"type":"task_complete"}}"#
    let invalidTimestamp = #"{"timestamp":"invalid","type":"event_msg","payload":{"type":"task_failed"}}"#
    for (name, event) in [("missing", missingTimestamp), ("invalid", invalidTimestamp)] {
        record(
            "\(name)-timestamp-does-not-use-mtime",
            CodexTaskProgressReader.parse(
                lines: [started, event], modificationDate: endedAt, now: endedAt
            ) == .idle
        )
    }
    return failures
}

private func piTaskProgressFailures(now: Date) -> [String] {
    var failures: [String] = []
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [
        .withInternetDateTime,
        .withFractionalSeconds,
    ]
    let stateURL = URL(fileURLWithPath: "/tmp/42.json")

    func stateData(
        status: String,
        heartbeatOffset: TimeInterval = 0,
        stateChangedOffset: TimeInterval = 0,
        source: String = "pi",
        title: String = "实现 Pi 状态桥接"
    ) -> Data {
        let payload: [String: Any] = [
            "schemaVersion": 1,
            "source": source,
            "pid": 42,
            "sessionId": "01a12489-c668-74df-a151-df5eeb3fe542",
            "sessionFile": "/tmp/pi-session.jsonl",
            "mode": "tui",
            "cwd": "/tmp/pi-project/../pi-project",
            "title": title,
            "status": status,
            "startedAt": formatter.string(from: now.addingTimeInterval(-30)),
            "stateChangedAt": formatter.string(
                from: now.addingTimeInterval(stateChangedOffset)
            ),
            "heartbeatAt": formatter.string(
                from: now.addingTimeInterval(heartbeatOffset)
            ),
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    func item(
        status: String,
        heartbeatOffset: TimeInterval = 0,
        stateChangedOffset: TimeInterval = 0
    ) -> TaskProgressItem? {
        PiTaskProgressReader.item(
            from: stateData(
                status: status,
                heartbeatOffset: heartbeatOffset,
                stateChangedOffset: stateChangedOffset
            ),
            stateURL: stateURL,
            now: now
        )
    }

    let running = item(status: "running")
    if running?.kind != .running
        || running?.title != "π 实现 Pi 状态桥接"
        || running?.source != .pi
        || abs(
            (running?.startedAt ?? .distantPast).timeIntervalSince(
                now.addingTimeInterval(-30)
            )
        ) > 0.001
        || running?.target?.client != .pi
        || running?.target?.processID != 42
        || running?.target?.workingDirectory != "/tmp/pi-project"
        || running?.target?.rolloutPath != "/tmp/pi-session.jsonl"
    {
        failures.append("running-metadata")
    }
    if item(status: "waitingForInput")?.kind != .waitingForInput {
        failures.append("waiting")
    }
    if item(status: "completed")?.kind != .completed {
        failures.append("completed")
    }
    if item(status: "failed")?.kind != .failed {
        failures.append("failed")
    }
    if item(status: "running", heartbeatOffset: -21) != nil {
        failures.append("stale-heartbeat")
    }
    if item(status: "completed", stateChangedOffset: -121) != nil {
        failures.append("stale-terminal")
    }
    if PiTaskProgressReader.item(
        from: stateData(status: "running", source: "other"),
        stateURL: stateURL,
        now: now
    ) != nil {
        failures.append("source-validation")
    }
    if PiTaskProgressReader.item(
        from: stateData(status: "running", title: String(repeating: "x", count: 81)),
        stateURL: stateURL,
        now: now
    ) != nil {
        failures.append("title-bound")
    }
    if PiTaskProgressReader.item(
        from: stateData(status: "running"),
        stateURL: URL(fileURLWithPath: "/tmp/43.json"),
        now: now
    ) != nil {
        failures.append("pid-filename")
    }

    let codexItem = TaskProgressItem(
        title: "相同任务",
        kind: .running,
        startedAt: now,
        source: .codex
    )
    let piItem = TaskProgressItem(
        title: "相同任务",
        kind: .running,
        startedAt: now,
        source: .pi,
        taskID: "pi-session:42"
    )
    let merged = CombinedTaskProgressReader.merged([
        TaskProgressReadResult(
            allItems: [codexItem],
            snapshot: .displaying([codexItem])
        ),
        TaskProgressReadResult(
            allItems: [piItem, piItem],
            snapshot: .displaying([piItem, piItem])
        ),
    ])
    if merged.allItems.count != 3
        || merged.snapshot.items.count != 2
        || Set(merged.snapshot.items.map(\.source)) != Set([.codex, .pi])
    {
        failures.append("merge-source-dedup")
    }

    return failures
}

func runTaskProgressSelfTest() -> Never {
    let now = Date()
    let started = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
    let endTimestamp = ISO8601DateFormatter().string(from: now)
    let completed = #"{"timestamp":"\#(endTimestamp)","type":"event_msg","payload":{"type":"task_complete"}}"#
    let failed = #"{"timestamp":"\#(endTimestamp)","type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#
    let request = #"{"type":"response_item","payload":{"type":"function_call","name":"request_user_input","call_id":"call-1"}}"#
    let response = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call-1"}}"#
    let cliApproval = #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"date\",\"sandbox_permissions\":\"require_escalated\"}","call_id":"call-cli-approval"}}"#
    let cliApprovalResponse = #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call-cli-approval"}}"#
    let bridgedApproval = #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"const result = await tools.exec_command({ cmd: \"date\", sandbox_permissions: \"require_escalated\" });","call_id":"call-bridged-approval"}}"#
    let bridgedApprovalResponse = #"{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"call-bridged-approval"}}"#
    let regularExec = #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"const result = await tools.exec_command({ cmd: \"date\" });","call_id":"call-regular-exec"}}"#
    let escalationMention = #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"const value = \"sandbox_permissions: require_escalated\";","call_id":"call-escalation-mention"}}"#
    let lifecycleCases: [(String, [String], Date, TaskProgressKind)] = [
        ("running", [started], now, .running),
        ("waiting", [started, request], now, .waitingForInput),
        ("resumed", [started, request, response], now, .running),
        ("cli-approval", [started, cliApproval], now, .waitingForInput),
        (
            "cli-approval-resumed",
            [started, cliApproval, cliApprovalResponse],
            now,
            .running
        ),
        ("bridged-approval", [started, bridgedApproval], now, .waitingForInput),
        (
            "bridged-approval-resumed",
            [started, bridgedApproval, bridgedApprovalResponse],
            now,
            .running
        ),
        ("regular-exec", [started, regularExec], now, .running),
        ("escalation-mention", [started, escalationMention], now, .running),
        ("completed", [started, completed], now, .completed),
        ("failed", [started, failed], now, .failed),
        ("fresh-tail-fallback", [], now, .running),
        ("idle", [], now.addingTimeInterval(-31 * 60), .idle),
    ]

    for test in lifecycleCases {
        let result = CodexTaskProgressReader.parse(
            lines: test.1,
            modificationDate: test.2,
            now: now
        )
        guard result.kind == test.3 else {
            fputs("task progress case \(test.0) failed: \(result.kind.rawValue)\n", stderr)
            exit(1)
        }
    }

    let titledUserMessage = ##"{"type":"event_msg","payload":{"type":"user_message","message":"# Files mentioned by the user:\n/a.png\n## My request for Codex:\n列出具体任务名称"}}"##
    let titled = CodexTaskProgressReader.parse(
        lines: [titledUserMessage, started],
        modificationDate: now,
        now: now
    )
    guard titled.items.first?.title == "列出具体任务名称" else {
        fputs("task title extraction failed\n", stderr)
        exit(1)
    }

    let workerPreamble = """
    You are working inside Orca, a multi-agent IDE. You are a dispatched worker.
    Your task ID is: task_fixture
    === CLI COMMANDS ===
    Coordinator instructions.
    === AFTER YOU SEND worker_done ===
    Return to an idle prompt.
    === SUB-DISPATCH ===
    No helper workers.
    === TASK ===
    """
    let workerTitleCases = [
        ("dispatch", workerPreamble + "\n修复移动端布局", "修复移动端布局"),
        ("distinct-dispatch", workerPreamble + "\n检查离线构建", "检查离线构建"),
        ("crlf", workerPreamble.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n检查模拟器", "检查模拟器"),
        ("empty-task", workerPreamble + "\n ", "Codex 任务"),
        ("missing-task", "You are working inside Orca, a multi-agent IDE.", "Codex 任务"),
        ("ordinary-marker", "解释 === TASK === 的含义", "解释 === TASK === 的含义"),
        ("ordinary-multiline", "检查文档\n=== TASK ===\n保留正文", "检查文档 === TASK === 保留正文"),
    ]
    for (name, prompt, expected) in workerTitleCases {
        let payloads: [[String: Any]] = [
            ["type": "user_message", "message": prompt],
            ["type": "message", "role": "user", "content": [
                ["type": "input_text", "text": prompt],
            ]],
        ]
        for (type, payload) in zip(["event_msg", "response_item"], payloads) {
            let data = try! JSONSerialization.data(withJSONObject: ["type": type, "payload": payload])
            let message = String(decoding: data, as: UTF8.self)
            for lines in [[message, started], [started, message]] {
                let snapshot = CodexTaskProgressReader.parse(lines: lines, modificationDate: now, now: now)
                guard snapshot.items.first?.title == expected else {
                    fputs("Orca worker title case \(name) (\(type)) failed\n", stderr)
                    exit(1)
                }
            }
        }
    }

    let threadID = "12345678-1234-4abc-8def-1234567890ab"
    let rolloutURL = URL(fileURLWithPath: "/tmp/rollout-2026-07-16T16-52-47-\(threadID).jsonl")
    guard CodexTaskProgressReader.resolvedTitle(
        for: rolloutURL,
        indexedTitles: [threadID: "正式任务名称"],
        fallback: "Codex 任务"
    ) == "正式任务名称"
    else {
        fputs("task index title mapping failed\n", stderr)
        exit(1)
    }
    guard CodexTaskProgressReader.resolvedTitle(
        for: rolloutURL,
        indexedTitles: [threadID: "You are working inside Orca, a multi-agent IDE. You are… (2)"],
        fallback: "修复移动端布局"
    ) == "修复移动端布局" else {
        fputs("Orca boilerplate index title must not override the task\n", stderr)
        exit(1)
    }

    let cliMetadata = #"{"type":"session_meta","payload":{"id":"\#(threadID)","cwd":"/tmp/cli-project/../cli-project","originator":"codex-tui","source":"cli","thread_source":"user"}}"#
    let appThreadID = "87654321-4321-4cba-8fed-ba0987654321"
    let appMetadata = #"{"type":"session_meta","payload":{"id":"\#(appThreadID)","cwd":"/tmp/app-project","originator":"Codex Desktop","source":"vscode","thread_source":"user"}}"#
    let cliTarget = CodexTaskProgressReader.taskTarget(
        sessionMetadataLine: cliMetadata,
        rolloutURL: rolloutURL
    )
    let appTarget = CodexTaskProgressReader.taskTarget(
        sessionMetadataLine: appMetadata,
        rolloutURL: URL(fileURLWithPath: "/tmp/app-rollout.jsonl")
    )
    let deepLink = TaskWindowNavigator.codexDeepLink(threadID: appThreadID)
    let lsofOutput = """
    p42
    f7
    n/tmp/other.jsonl
    p73
    f9
    n\(rolloutURL.path)
    """
    let bodyRect = NSRect(x: 10, y: 20, width: 220, height: 180)
    let secondTaskPoint = NSPoint(
        x: bodyRect.midX,
        y: taskProgressRowRect(index: 1, in: bodyRect).midY
    )
    let clientFixtures: [(String, String, CodexTaskClient)] = [
        ("orca_desktop", "vscode", .orca),
        ("codex-tui", "vscode", .cli),
        ("codex_cli_rs", "vscode", .cli),
        ("t3-code", "vscode", .t3),
        ("t3_code", "vscode", .t3),
        ("t3code", "vscode", .t3),
        ("T3 Code", "vscode", .t3),
        ("Codex Desktop", "vscode", .app),
        ("codex_work", "vscode", .app),
        ("another_desktop", "vscode", .unknown),
        ("", "vscode", .unknown),
        ("", "cli", .cli),
    ]
    let clientChecks = clientFixtures.map { originator, source, expected in
        let metadata = #"{"type":"session_meta","payload":{"originator":"\#(originator)","source":"\#(source)"}}"#
        return CodexTaskProgressReader.taskTarget(
            sessionMetadataLine: metadata, rolloutURL: rolloutURL
        ).client == expected
    }
    let navigationChecks = [
        cliTarget.client == .cli
            && cliTarget.threadID == threadID
            && cliTarget.workingDirectory == "/tmp/cli-project",
        appTarget.client == .app && appTarget.threadID == appThreadID,
        deepLink?.absoluteString == "codex://threads/\(appThreadID)",
        TaskWindowNavigator.processIDs(
            fromLsofOutput: lsofOutput,
            rolloutPath: rolloutURL.path
        ) == [73],
        TaskWindowNavigator.tty(
            fromLsofOutput: "p73\nf0\nn/dev/ttys007\n"
        ) == "/dev/ttys007",
        TaskWindowNavigator.terminalKind(
            forBundleIdentifier: "com.apple.Terminal"
        ) == .terminal
            && TaskWindowNavigator.terminalKind(
                forBundleIdentifier: "com.googlecode.iterm2"
            ) == .iTerm2
            && TaskWindowNavigator.terminalKind(
                forBundleIdentifier: "com.mitchellh.ghostty"
            ) == .ghostty
            && TaskWindowNavigator.terminalKind(
                forBundleIdentifier: "dev.warp.Warp-Stable"
            ) == .other,
        TaskWindowNavigator.appleScriptResult(from: "\"focused\"\n")
            == "focused",
        TaskProgressTarget(
            threadID: "pi-session",
            client: .pi,
            workingDirectory: "/tmp/pi-project",
            rolloutPath: "/tmp/pi-session.jsonl",
            processID: 42
        ).processID == 42,
        taskProgressItemIndex(
            at: secondTaskPoint,
            taskCount: 3,
            in: bodyRect
        ) == 1
            && taskProgressItemIndex(
                at: NSPoint(x: bodyRect.midX, y: bodyRect.minY + 10),
                taskCount: 3,
                in: bodyRect
            ) == nil,
        TaskWindowNavigator.tty(fromLsofOutput: "n/dev/tty\nn/dev/ttys009\n") == "/dev/ttys009",
        TaskWindowNavigator.tty(fromLsofOutput: "n/dev/tty\n") == nil,
        TaskWindowNavigator.fallbackApplicationBundleIdentifier(for: .orca) == "com.stablyai.orca",
        TaskWindowNavigator.fallbackApplicationBundleIdentifier(for: .t3) == "com.t3tools.t3code",
        [.cli, .unknown, .pi, .app].allSatisfy {
            TaskWindowNavigator.fallbackApplicationBundleIdentifier(for: $0) == nil
        },
        TaskWindowNavigator.hostBundleIdentifier(
            forExecutablePath: "/tmp/daemon-host/app.noindex/Orca Agents.app/Contents/MacOS/Orca Agents"
        ) == "com.stablyai.orca",
        TaskWindowNavigator.hostBundleIdentifier(
            forExecutablePath: "/tmp/codex"
        ) == nil,
    ] + clientChecks
    guard navigationChecks.allSatisfy({ $0 }) else {
        fputs("task window navigation mapping failed\n", stderr)
        exit(1)
    }

    let otherThreadID = "abcdef12-3456-4abc-8def-abcdef123456"
    let currentUnreadStateData = Data("""
    {
      "electron-thread-read-state-v1": {
        "version": 1,
        "unreadByIdentity": {
          "identity-a": {
            "local-a": ["\(threadID.uppercased())"],
            "remote-a": ["\(otherThreadID)"]
          }
        }
      }
    }
    """.utf8)
    let currentReadStateData = Data("""
    {
      "electron-thread-read-state-v1": {
        "version": 1,
        "unreadByIdentity": {}
      }
    }
    """.utf8)
    let legacyUnreadStateData = Data("""
    {
      "electron-persisted-atom-state": {
        "unread-thread-ids-by-host-v1": {
          "local-a": ["\(threadID.uppercased())"]
        }
      }
    }
    """.utf8)
    let malformedCurrentStateData = Data("""
    {
      "electron-thread-read-state-v1": {
        "version": 1,
        "unreadByIdentity": []
      },
      "electron-persisted-atom-state": {
        "unread-thread-ids-by-host-v1": {
          "local-a": ["\(threadID)"]
        }
      }
    }
    """.utf8)
    guard CodexTaskProgressReader.unreadThreadIDs(from: currentUnreadStateData)
            == Set([threadID, otherThreadID]),
          CodexTaskProgressReader.unreadThreadIDs(from: currentReadStateData) == [],
          CodexTaskProgressReader.unreadThreadIDs(from: legacyUnreadStateData)
            == [threadID],
          CodexTaskProgressReader.unreadThreadIDs(
              from: malformedCurrentStateData
          ) == nil
    else {
        fputs("Codex unread state schema parsing failed\n", stderr)
        exit(1)
    }
    let userMetadata = #"{"type":"session_meta","payload":{"thread_source":"user","source":{"cli":{}}}}"#
    let subagentMetadata = #"{"type":"session_meta","payload":{"thread_source":"subagent","source":{"subagent":{"thread_spawn":{}}}}}"#
    let automationMetadata = #"{"type":"session_meta","payload":{"thread_source":"automation","source":"vscode"}}"#
    var boundarySplitMetadata = Data((subagentMetadata + "\n").utf8)
    boundarySplitMetadata.append(Data(
        repeating: 0x78,
        count: 262_144 - boundarySplitMetadata.count - 1
    ))
    // 模拟 256 KiB 读取块在三字节 UTF-8 字符首字节后截断。
    boundarySplitMetadata.append(0xE7)
    guard CodexTaskProgressReader.isUserVisibleSessionMetadata(line: userMetadata),
          !CodexTaskProgressReader.isUserVisibleSessionMetadata(line: subagentMetadata),
          !CodexTaskProgressReader.isUserVisibleSessionMetadata(line: automationMetadata),
          !CodexTaskProgressReader.isUserVisibleSessionMetadata(
              data: boundarySplitMetadata
          )
    else {
        fputs("task non-user session filtering failed\n", stderr)
        exit(1)
    }

    let incrementalFailures: [String]
    do {
        incrementalFailures = try taskProgressIncrementalFailures(now: now)
    } catch {
        fputs(
            "task progress incremental fixture failed: \(error.localizedDescription)\n",
            stderr
        )
        exit(1)
    }
    guard incrementalFailures.isEmpty else {
        fputs(
            "task progress incremental checks failed: "
                + incrementalFailures.joined(separator: ", ")
                + "\n",
            stderr
        )
        exit(1)
    }

    do {
        let failures = try orcaTaskTitleFailures(now: now)
        guard failures.isEmpty else {
            fputs("Orca task title checks failed: \(failures.joined(separator: ", "))\n", stderr)
            exit(1)
        }
    } catch {
        fputs("Orca task title fixture failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    do {
        let failures = try codexTerminalVisibilityFailures()
        guard failures.isEmpty else {
            fputs("Codex terminal visibility checks failed: \(failures.joined(separator: ", "))\n", stderr)
            exit(1)
        }
    } catch {
        fputs("Codex terminal visibility fixture failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    let piFailures = piTaskProgressFailures(now: now)
    guard piFailures.isEmpty else {
        fputs(
            "Pi task progress checks failed: "
                + piFailures.joined(separator: ", ")
                + "\n",
            stderr
        )
        exit(1)
    }

    let truncated = TaskProgressSnapshot.displaying((0..<7).map { index in
        TaskProgressItem(title: "任务 \(index + 1)", kind: .running, startedAt: now)
    })
    let sameTitleThreads = TaskProgressSnapshot.displaying([
        TaskProgressItem(title: "相同任务", kind: .running, startedAt: now),
        TaskProgressItem(title: "  相同任务  ", kind: .completed, startedAt: now),
    ])
    guard truncated.items.count == maximumVisibleTaskRows,
          truncated.items.last?.title == "任务 5",
          sameTitleThreads.items.count == 1,
          sameTitleThreads.items.first?.kind == .running
    else {
        fputs("task list truncation or deduplication failed\n", stderr)
        exit(1)
    }

    func attentionItem(
        id: String,
        title: String,
        kind: TaskProgressKind
    ) -> TaskProgressItem {
        TaskProgressItem(
            title: title,
            kind: kind,
            startedAt: now,
            target: TaskProgressTarget(
                threadID: id,
                client: .app,
                workingDirectory: nil,
                rolloutPath: "/tmp/\(id).jsonl"
            )
        )
    }

    let tracker = TaskAttentionTracker()
    let attentionRunning = attentionItem(
        id: "attention-running",
        title: "动效任务",
        kind: .running
    )
    let attentionWaiting = attentionItem(
        id: "attention-running",
        title: "动效任务",
        kind: .waitingForInput
    )
    let attentionCompleted = attentionItem(
        id: "attention-running",
        title: "动效任务",
        kind: .completed
    )
    let attentionFailed = attentionItem(
        id: "attention-failed",
        title: "失败任务",
        kind: .failed
    )
    let baselineEvents = tracker.update(with: [attentionRunning])
    let unchangedEvents = tracker.update(with: [attentionRunning])
    let waitingEvents = tracker.update(with: [attentionWaiting])
    let repeatedWaitingEvents = tracker.update(with: [attentionWaiting])
    let completedEvents = tracker.update(with: [attentionCompleted])
    let newFailedEvents = tracker.update(with: [
        attentionCompleted,
        attentionFailed,
    ])
    let attentionChecks = [
        baselineEvents.isEmpty,
        unchangedEvents.isEmpty,
        waitingEvents.count == 1
            && waitingEvents[0].previousKind == .running
            && waitingEvents[0].kind == .waitingForInput,
        repeatedWaitingEvents.isEmpty,
        completedEvents.count == 1
            && completedEvents[0].previousKind == .waitingForInput
            && completedEvents[0].kind == .completed,
        newFailedEvents.count == 1
            && newFailedEvents[0].previousKind == nil
            && newFailedEvents[0].kind == .failed,
        dominantTaskProgressKind(in: [
            attentionRunning,
            attentionWaiting,
            attentionCompleted,
            attentionFailed,
        ]) == .failed,
        dominantTaskProgressKind(in: [
            attentionRunning,
            attentionCompleted,
        ]) == .running,
        taskAttentionIdentifier(for: attentionRunning)
            == "thread:attention-running",
    ]
    guard attentionChecks.allSatisfy({ $0 }) else {
        fputs("task attention transition tracking failed\n", stderr)
        exit(1)
    }

    let oneTaskWithoutMarket = panelSizeForTaskRows(1, showsMarketPrices: false)
    let threeTasksWithMarket = panelSizeForTaskRows(3, showsMarketPrices: true)
    guard abs(
        threeTasksWithMarket.height - oneTaskWithoutMarket.height
            - taskProgressRowHeight * 2
            - marketPriceRowHeight * 2
    ) <= 0.01 else {
        fputs("dynamic panel height failed\n", stderr)
        exit(1)
    }

    let animationChecks = [
        shouldAnimateTaskEffects(
            isWindowVisible: true,
            isWindowOccluded: false,
            reduceMotion: false
        ),
        !shouldAnimateTaskEffects(
            isWindowVisible: false,
            isWindowOccluded: false,
            reduceMotion: false
        ),
        !shouldAnimateTaskEffects(
            isWindowVisible: true,
            isWindowOccluded: true,
            reduceMotion: false
        ),
        !shouldAnimateTaskEffects(
            isWindowVisible: true,
            isWindowOccluded: false,
            reduceMotion: true
        ),
    ]
    guard animationChecks.allSatisfy({ $0 }) else {
        fputs("running task animation lifecycle failed\n", stderr)
        exit(1)
    }

    let sampleVisualCenterOffset = CGPoint(x: 1.0125, y: 2.1375)
    let pinnedTransforms = taskCompletedBallScaleValues.map {
        taskCompletedBallPinnedTransform(
            visualCenterOffset: sampleVisualCenterOffset,
            scale: $0
        )
    }
    let flippedVisualCenterUnitPoint = taskCompletedBallVisualCenterUnitPoint(
        isGeometryFlipped: true
    )
    let unflippedVisualCenterUnitPoint = taskCompletedBallVisualCenterUnitPoint(
        isGeometryFlipped: false
    )
    let pinnedCenters = zip(
        pinnedTransforms,
        taskCompletedBallScaleValues
    ).map { transform, scale in
        CGPoint(
            x: transform.m41 + sampleVisualCenterOffset.x * scale,
            y: transform.m42 + sampleVisualCenterOffset.y * scale
        )
    }
    let sampleBallFrame = CGRect(x: 100, y: 40, width: 36, height: 36)
    let sampleBallCenter = taskCompletedBallVisualCenter(in: sampleBallFrame)
    let sampleScaledBallCenter = taskCompletedBallVisualCenter(
        in: taskCompletedBallScaledFrame(sampleBallFrame, scale: 1.20)
    )
    let taskBallEffectChecks = [
        taskWaitingRadarLineWidth == 1.5,
        taskCompletedBallScaleValues == [1, 1.20, 1],
        taskCompletedBallScaleKeyTimes == [0, 0.45, 1],
        taskCompletedBallScaleDuration == 0.42,
        abs(flippedVisualCenterUnitPoint.x - 0.528125) < 0.0001
            && abs(flippedVisualCenterUnitPoint.y - 0.559375) < 0.0001,
        abs(unflippedVisualCenterUnitPoint.x - 0.528125) < 0.0001
            && abs(unflippedVisualCenterUnitPoint.y - 0.440625) < 0.0001,
        pinnedCenters.allSatisfy {
            abs($0.x - sampleVisualCenterOffset.x) < 0.0001
                && abs($0.y - sampleVisualCenterOffset.y) < 0.0001
        },
        pinnedTransforms.allSatisfy { CATransform3DIsAffine($0) },
        abs(sampleScaledBallCenter.x - sampleBallCenter.x) < 0.0001
            && abs(sampleScaledBallCenter.y - sampleBallCenter.y) < 0.0001,
    ]
    guard taskBallEffectChecks.allSatisfy({ $0 }) else {
        fputs("task ball effect profile failed\n", stderr)
        exit(1)
    }

    let runningTextEffect = taskStatusTextEffectProfile(for: .running)
    let waitingTextEffect = taskStatusTextEffectProfile(for: .waitingForInput)
    let completedTextEffect = taskStatusTextEffectProfile(for: .completed)
    let failedTextEffect = taskStatusTextEffectProfile(for: .failed)
    let readingTextEffect = taskStatusTextEffectProfile(for: .reading)
    let idleTextEffect = taskStatusTextEffectProfile(for: .idle)
    let persistentTextEffects = [
        readingTextEffect,
        runningTextEffect,
        waitingTextEffect,
        completedTextEffect,
        failedTextEffect,
    ]
    let textEffectChecks = [
        taskStatusAmbientScanRepeatCount.isInfinite,
        persistentTextEffects.allSatisfy {
            $0.ambientScanDuration != nil && $0.ambientActiveFraction > 0
        },
        runningTextEffect.ambientScanDuration == 2.4,
        runningTextEffect.ambientActiveFraction > 0.5,
        waitingTextEffect.entranceScanCount == 3,
        waitingTextEffect.ambientScanDuration != nil,
        completedTextEffect.entranceScanCount == 1
            && completedTextEffect.ambientScanDuration != nil,
        failedTextEffect.usesGlitchEntrance
            && failedTextEffect.ambientScanDuration != nil,
        readingTextEffect.ambientScanDuration != nil,
        idleTextEffect.ambientScanDuration == nil
            && idleTextEffect.glowOpacity == 0,
    ]
    guard textEffectChecks.allSatisfy({ $0 }) else {
        fputs("task status text effect profile failed\n", stderr)
        exit(1)
    }

    let celebration = taskCompletionCelebrationProfile
    let particleVectorSum = taskCompletionParticleVectors.reduce(
        CGPoint.zero
    ) {
        CGPoint(x: $0.x + $1.x, y: $0.y + $1.y)
    }
    let completedBallFrame = CGRect(x: 100, y: 40, width: 36, height: 36)
    let completedBallVisualCenter = taskCompletedBallVisualCenter(
        in: completedBallFrame
    )
    let celebrationChecks = [
        celebration.ringCount == 2,
        celebration.particleCount == 14,
        celebration.totalDuration == 10,
        celebration.cycleDuration == 2,
        celebration.cycleCount == 5,
        celebration.totalDuration
            == celebration.cycleDuration * Double(celebration.cycleCount),
        celebration.waveStagger > 0 && celebration.waveStagger < 0.1,
        celebration.waveTravelsFromCompletedBall,
        celebration.repeats,
        !celebration.clipsToBallBand,
        taskCompletionRingDiameters == [34, 40]
            && taskCompletionRingDiameters.count == celebration.ringCount,
        taskCompletedBallAssetPixelSize == CGSize(width: 160, height: 160),
        taskCompletedBallVisibleCenterInPixels == CGPoint(x: 84.5, y: 89.5),
        abs(completedBallVisualCenter.x - 119.0125) < 0.0001
            && abs(completedBallVisualCenter.y - 60.1375) < 0.0001,
        taskCompletionParticleVectors.count == celebration.particleCount,
        abs(particleVectorSum.x) < 0.001
            && abs(particleVectorSum.y) < 0.001,
        taskCompletionWaveOrder == [
            .waitingForInput,
            .reading,
            .running,
            .failed,
        ],
    ]
    guard celebrationChecks.allSatisfy({ $0 }) else {
        fputs("task completion celebration profile failed\n", stderr)
        exit(1)
    }

    let concurrentItems: [TaskProgressItem] = [
        attentionItem(id: "parallel-running", title: "执行", kind: .running),
        attentionItem(id: "parallel-waiting", title: "待确认", kind: .waitingForInput),
        attentionItem(id: "parallel-completed", title: "完成", kind: .completed),
        attentionFailed,
    ]
    let activity = TaskBallActivity(items: concurrentItems, visibleCount: 4)
    let sameStateItems = (0..<7).map {
        attentionItem(id: "parallel-\($0)", title: "同名任务", kind: .running)
    }
    let sameState = TaskBallActivity(items: sameStateItems + [sameStateItems[0]], visibleCount: 5)
    var lifetime = TaskCelebrationLifetime()
    let began = lifetime.start(at: 100)
    let restarted = lifetime.start(at: 105)
    let lifetimeChecks = [began, !restarted, lifetime.deadline == 110,
                          lifetime.isActive(at: 109.99), !lifetime.isActive(at: 110)]
    lifetime.stop()
    let energy = TaskBallEnergyLayers()
    energy.layout(center: CGPoint(x: 20, y: 20))
    energy.update(kind: .running, count: 3, emphasized: true, animated: true)
    let energyRuns = energy.animationCount == 16 && energy.particlePositions.count == 12
    energy.update(kind: .running, count: 4, emphasized: true, animated: true)
    let energyDoesNotStack = energy.animationCount == 16
    energy.update(kind: .running, count: 4, emphasized: true, animated: false)
    let energyReducesMotion = energy.animationCount == 0 && energy.root.opacity > 0
        && energy.particlePositions.isEmpty
    energy.update(kind: .running, count: 0, emphasized: false, animated: true)
    let energyStops = energy.animationCount == 0 && energy.root.opacity == 0
    let allBallKinds: [TaskProgressKind] = [.failed, .running, .reading, .waitingForInput, .completed]
    let particleChecks = allBallKinds.map { kind -> Bool in
        energy.update(kind: kind, count: 1, emphasized: true, animated: true)
        let expectedCount = kind == .completed ? 0 : 12
        let running = energy.particlePositions.count == expectedCount
            && energy.animationCount == (kind == .failed ? 5 : 4) + expectedCount
        let geometry = (0..<12).allSatisfy { index in
            (0...16).allSatisfy { step in
                let position = taskBallParticlePosition(for: kind, index: index,
                                                        progress: CGFloat(step) / 16)
                return hypot(position.x - 21, position.y - 21) <= 19.001
            }
        }
        energy.preparePreviewFrame()
        let preview = energy.animationCount == 0
            && energy.particlePositions.count == expectedCount
        let layoutCenter = CGPoint(x: 20, y: 20)
        let stableLayout = (0..<3).allSatisfy { _ in
            energy.layout(center: layoutCenter)
            return energy.root.position == layoutCenter
                && (energy.root.sublayers ?? []).prefix(5).allSatisfy {
                    let center = $0.convert(CGPoint(x: 21, y: 21), to: energy.root)
                    return $0.bounds == CGRect(x: 0, y: 0, width: 42, height: 42)
                        && hypot(center.x - 21, center.y - 21) < 0.001
                }
        }
        energy.stopAnimations()
        let stopped = energy.animationCount == 0 && energy.particlePositions.isEmpty
        energy.update(kind: kind, count: 1, emphasized: true, animated: false)
        return running && geometry && preview && stableLayout && stopped
            && energy.particlePositions.isEmpty
    }
    energy.update(kind: .running, count: 1, emphasized: true, animated: true)
    let particleLayers = energy.root.sublayers?.first { $0.sublayers?.count == 12 }?.sublayers ?? []
    let fixedParticleLayers = particleLayers.count == 12 && particleLayers.allSatisfy {
        ($0 as? CAGradientLayer)?.colors?.count == 3 && $0.shadowPath != nil
    }
    let originalShadowPath = particleLayers.first?.shadowPath
    for count in 1...1000 {
        energy.update(kind: .running, count: count % 9 + 1, emphasized: true, animated: true)
    }
    let boundedAnimations = energy.animationCount == 16
        && energy.root.sublayers?.count == 6
        && originalShadowPath === particleLayers.first?.shadowPath
        && particleLayers.elementsEqual(energy.root.sublayers?.first {
            $0.sublayers?.count == 12
        }?.sublayers ?? [], by: { $0 === $1 })
    energy.stopAnimations()
    let countBadgeChecks = [0, 1, 2, 9, 10, 999, 2].allSatisfy { count -> Bool in
        energy.update(kind: .running, count: count, emphasized: true, animated: false)
        energy.layout(center: CGPoint(x: 20, y: 20))
        guard let badge = energy.root.sublayers?.last,
              let label = badge.sublayers?.first as? CATextLayer else { return false }
        return badge.isHidden == (count < 2)
            && badge.bounds.size == CGSize(width: count > 9 ? 16 : 11, height: 11)
            && badge.position == CGPoint(x: 33, y: 33)
            && label.string as? String == (count > 9 ? "9+" : String(count))
            && badge.bounds.contains(label.frame)
            && energy.animationCount == 0
    }
    let energyChecks = [
        activity.counts.count == 4 && activity.dominantKind == .failed,
        activity.counts.values.allSatisfy { $0 == 1 },
        sameState.counts[.running] == 7 && sameState.overflowCount == 2,
        TaskProgressSnapshot.displaying(sameStateItems).items.count == 5,
        TaskBallActivity(items: [], visibleCount: 0).counts.isEmpty,
        lifetimeChecks.allSatisfy { $0 } && lifetime.deadline == nil,
        energyRuns, energyDoesNotStack, energyReducesMotion, energyStops,
        particleChecks.allSatisfy { $0 },
        fixedParticleLayers && boundedAnimations,
        countBadgeChecks,
        allBallKinds.allSatisfy { taskBallEffectProfile(for: $0).orbitDuration >= 2.8 },
        zip(allBallKinds, ["01-red.png", "02-blue.png", "03-pink.png", "04-orange.png", "05-green.png"]).allSatisfy {
            guard let url = Bundle.main.resourceURL?.appendingPathComponent($1),
                  let image = NSImage(contentsOf: url),
                  let center = taskBallVisualCenterUnitPoint(in: image) else { return false }
            if $0 == .completed {
                return abs(center.x - flippedVisualCenterUnitPoint.x) < 0.0001
                    && abs(center.y - flippedVisualCenterUnitPoint.y) < 0.0001
            }
            return center.x > 0 && center.x < 1 && center.y > 0 && center.y < 1
        },
    ]
    guard energyChecks.allSatisfy({ $0 }) else {
        fputs("task ball energy checks failed: \(energyChecks.enumerated().filter { !$0.element }.map(\.offset))\n", stderr)
        exit(1)
    }

    let hoverView = QuotaPanelView(frame: CGRect(x: 0, y: 0, width: 232, height: 260),
                                  marketPricesEnabled: false, stockPricesEnabled: false)
    hoverView.pointerSide = .bottom
    hoverView.applyTaskProgress(TaskProgressReadResult(
        allItems: [attentionRunning, attentionFailed],
        snapshot: .displaying([attentionRunning, attentionFailed])
    ))
    hoverView.layoutSubtreeIfNeeded()
    let hoverBody = CGRect(x: panelHorizontalCanvasInset, y: panelVerticalCanvasInset,
                           width: 232 - panelHorizontalCanvasInset * 2,
                           height: 260 - panelVerticalCanvasInset * 2 - panelPointerLength + 1)
    let firstRow = taskProgressRowRect(index: 0, in: hoverBody)
    let hoverPoint = CGPoint(x: firstRow.midX, y: firstRow.midY)
    hoverView.updateInteractionHover(at: hoverPoint, animated: false)
    let hoverLayerCount = hoverView.layer?.sublayers?.count
    var hoverRepaintRequests = 0
    let hoverRepaintObservation = hoverView.observe(\.needsDisplay, options: []) { _, _ in
        hoverRepaintRequests += 1
    }
    for index in 0..<1000 {
        hoverView.updateInteractionHover(
            at: CGPoint(x: hoverPoint.x + CGFloat(index % 5), y: hoverPoint.y), animated: false
        )
    }
    let repeatedHoverIsBounded = hoverView.layer?.sublayers?.count == hoverLayerCount
        && hoverRepaintRequests == 0 && hoverView.interactionAnimationCount == 0
    hoverRepaintObservation.invalidate()
    let interactionChecks = [
        hoverView.interactionTarget(at: hoverPoint) == .task(0),
        hoverView.hoveredInteraction == .task(0),
        hoverView.interactionTarget(at: CGPoint(x: hoverBody.maxX - 29, y: hoverBody.minY + 16)) == .collapse,
        hoverView.interactionTarget(at: .zero) == nil,
        repeatedHoverIsBounded,
    ]
    let clickableKinds: [TaskProgressKind] = [.failed, .running, .reading, .waitingForInput, .completed]
    for kind in clickableKinds {
        guard let center = hoverView.taskBallCenter(for: kind),
              hoverView.interactionTarget(at: center) == .ball(kind),
              hoverView.hitTest(center) === hoverView,
              hoverView.interactionTarget(at: center.applying(CGAffineTransform(translationX: 16.1, y: 0))) == nil else {
            fputs("task ball click hit-test failed: \(kind)\n", stderr)
            exit(1)
        }
        hoverView.prepareTaskBallClickPreview(for: kind, reduceMotion: true)
    }
    guard hoverView.taskBallClickAnimationCounts.values.allSatisfy({ $0 == 0 }) else {
        fputs("reduced-motion ball feedback must be static\n", stderr)
        exit(1)
    }
    hoverView.isCollapsed = true
    guard interactionChecks.allSatisfy({ $0 }), hoverView.hoveredInteraction == nil,
          hoverView.interactionAnimationCount == 0,
          hoverView.interactionTarget(at: hoverPoint) == nil else {
        fputs("interaction feedback self-test failed\n", stderr)
        exit(1)
    }

    hoverView.isCollapsed = false
    let sixItems = Array(sameStateItems.prefix(6))
    hoverView.applyTaskProgress(TaskProgressReadResult(
        allItems: sixItems, snapshot: .displaying(sixItems)
    ))
    hoverView.layoutSubtreeIfNeeded()
    var overflowRepaintRequests = 0
    let overflowRepaintObservation = hoverView.observe(\.needsDisplay, options: []) { _, _ in
        overflowRepaintRequests += 1
    }
    let sevenItemsResult = TaskProgressReadResult(
        allItems: sameStateItems, snapshot: .displaying(sameStateItems)
    )
    hoverView.applyTaskProgress(sevenItemsResult)
    hoverView.applyTaskProgress(sevenItemsResult)
    let hiddenChangesDoNotRepaint = overflowRepaintRequests == 0
    overflowRepaintObservation.invalidate()
    var scrollChecks = [hiddenChangesDoNotRepaint]
    let originalSize = hoverView.frame.size
    let rowHeight = taskProgressRowHeight
    hoverView.scrollTaskList(by: -rowHeight, at: .zero)
    scrollChecks.append(hoverView.taskProgress.items == Array(sameStateItems.prefix(5)))
    hoverView.scrollTaskList(by: -rowHeight / 2, at: hoverPoint)
    scrollChecks.append(hoverView.taskProgress.items.first == sameStateItems[0])
    hoverView.scrollTaskList(by: -rowHeight / 2, at: hoverPoint)
    hoverView.applyTaskProgress(sevenItemsResult)
    scrollChecks.append(hoverView.taskProgress.items == Array(sameStateItems[1...5]))
    let taskClip = hoverView.subviews.first {
        $0.frame.minY == firstRow.minY && $0.frame.height == rowHeight * 5
    }
    let departingRows = taskClip?.subviews.filter { $0.frame.minY == 0 } ?? []
    hoverView.scrollTaskList(by: -rowHeight * 100, at: hoverPoint)
    scrollChecks.append(hoverView.taskProgress.items == Array(sameStateItems[2...6])
        && hoverView.frame.size == originalSize && hoverView.hoveredInteraction == .task(0)
        && !departingRows.isEmpty && departingRows.allSatisfy { $0.superview == nil })
    hoverView.scrollTaskList(by: -rowHeight * 100, at: hoverPoint)
    hoverView.scrollTaskList(by: rowHeight, at: hoverPoint)
    scrollChecks.append(hoverView.taskProgress.items.first == sameStateItems[1])
    var openedTask: TaskProgressItem?
    hoverView.onOpenTask = { openedTask = $0 }
    if let click = NSEvent.mouseEvent(
        with: .leftMouseDown, location: hoverView.convert(hoverPoint, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, eventNumber: 1, clickCount: 1, pressure: 1
    ) {
        hoverView.mouseDown(with: click)
    }
    scrollChecks.append(openedTask == sameStateItems[1])
    hoverView.isCollapsed = true
    hoverView.scrollTaskList(by: rowHeight, at: hoverPoint)
    scrollChecks.append(hoverView.taskProgress.items.first == sameStateItems[1])
    hoverView.isCollapsed = false
    hoverView.scrollTaskList(by: rowHeight * 100, at: hoverPoint)
    hoverView.scrollTaskList(by: rowHeight * 100, at: hoverPoint)
    hoverView.scrollTaskList(by: -rowHeight, at: hoverPoint)
    scrollChecks.append(hoverView.taskProgress.items.first == sameStateItems[1])
    hoverView.applyTaskProgress(TaskProgressReadResult(
        allItems: [attentionRunning, attentionRunning, attentionFailed],
        snapshot: .displaying([attentionRunning, attentionFailed])
    ))
    hoverView.scrollTaskList(by: -rowHeight, at: hoverPoint)
    scrollChecks.append(hoverView.taskProgress.items == [attentionRunning, attentionFailed])
    hoverView.applyTaskProgress(TaskProgressReadResult(allItems: [], snapshot: .idle))
    scrollChecks.append(hoverView.taskProgress == .idle)
    guard scrollChecks.allSatisfy({ $0 }) else {
        fputs("task list scrolling self-test failed: \(scrollChecks.enumerated().filter { !$0.element }.map(\.offset))\n", stderr)
        exit(1)
    }

    let taskIconNames = [
        "task-running-icon.png",
        "task-waiting-icon.png",
        "task-completed-icon.png",
        "task-failed-icon.png",
    ]
    let taskBallNames = [
        "01-red.png",
        "02-blue.png",
        "03-pink.png",
        "04-orange.png",
        "05-green.png",
    ]
    guard let resourceURL = Bundle.main.resourceURL,
          taskIconNames.allSatisfy({
              NSImage(contentsOf: resourceURL.appendingPathComponent($0)) != nil
          }),
          taskBallNames.allSatisfy({
              NSImage(contentsOf: resourceURL.appendingPathComponent($0)) != nil
          })
    else {
        fputs("task status icon assets failed\n", stderr)
        exit(1)
    }

    print("task-progress-self-test: lifecycle=13/13; title=pass; visibility=pass; filtering=pass; incremental=19/19; pi=10/10; navigation=\(navigationChecks.count)/\(navigationChecks.count); attention=9/9; animation=4/4; ball-effects=9/9; energy=\(energyChecks.count)/\(energyChecks.count); interaction=\(interactionChecks.count)/\(interactionChecks.count); scroll=\(scrollChecks.count)/\(scrollChecks.count); text-effects=10/10; celebration=17/17; list=pass; layout=pass; icons=4/4; balls=5/5")
    exit(0)
}

func runTaskScrollSelfTest() -> Never {
    var checks: [(String, Bool)] = []
    func check(_ name: String, _ passed: Bool) { checks.append((name, passed)) }
    let height = taskProgressRowHeight
    var state = TaskListScrollState()
    state.scroll(by: 2.5, maximum: 46, animated: false, at: 0)
    check("continuous-precise-position", state.offset == 2.5 && !state.isAnimating)
    state.scroll(by: 1000, maximum: 46, animated: false, at: 0)
    check("bottom-clamp", state.offset == 46)
    state.scroll(by: -1000, maximum: 46, animated: false, at: 0)
    check("top-clamp", state.offset == 0)
    state.scroll(by: 23, maximum: 46, animated: true, at: 0)
    state.advance(to: 0.03)
    let intermediate = state.offset
    check("wheel-intermediate", intermediate > 0 && intermediate < 23)
    state.scroll(by: -4, maximum: 46, animated: true, at: 0.03)
    state.advance(to: 0.04)
    check("immediate-reversal", state.offset < intermediate)
    state.advance(to: 1)
    check("finite-settle", state.offset == state.target && !state.isAnimating)
    state.scroll(by: 23, maximum: 46, animated: true, at: 1)
    let beforeNative = state.offset
    state.stop(maximum: 46)
    state.scroll(by: 1.25, maximum: 46, animated: false, at: 1)
    state.scroll(by: 0.5, maximum: 46, animated: false, at: 1)
    check("native-momentum-no-extra-tail", state.offset == beforeNative + 1.75 && !state.isAnimating)
    state.scroll(by: 23, maximum: 46, animated: false, at: 1)
    check("reduced-motion-direct", state.offset == state.target && !state.isAnimating)
    state.scroll(by: -10, maximum: 46, animated: true, at: 2)
    let stopped = state.offset
    state.stop(maximum: 46)
    state.advance(to: 3)
    check("stop-freezes-presentation", state.offset == stopped && !state.isAnimating)
    state.stop(maximum: 1)
    check("content-shrink-clamp", state.offset == 1 && state.target == 1)

    var deadlineState = TaskListScrollState()
    deadlineState.scroll(by: height, maximum: 46, animated: true, at: 0)
    deadlineState.advance(to: 0.089)
    check("89ms-still-interpolating", deadlineState.offset > 0
          && deadlineState.offset < height && deadlineState.isAnimating)
    deadlineState.advance(to: 0.09)
    check("90ms-exact-settle", deadlineState.offset == height && !deadlineState.isAnimating)

    for (name, precise, phase, momentum, reduceMotion, expected) in [
        ("wheel", false, NSEvent.Phase(), NSEvent.Phase(), false, true),
        ("precise", true, [], [], false, false),
        ("gesture-began", false, .began, [], false, false),
        ("gesture-changed", false, .changed, [], false, false),
        ("gesture-ended", false, .ended, [], false, false),
        ("momentum-began", false, [], .began, false, false),
        ("momentum-changed", false, [], .changed, false, false),
        ("momentum-ended", false, [], .ended, false, false),
        ("reduced-motion", false, [], [], true, false),
    ] {
        let interpolates = shouldInterpolateTaskScroll(
            hasPreciseScrollingDeltas: precise, phase: phase, momentumPhase: momentum,
            canAnimateEffects: shouldAnimateTaskEffects(
                isWindowVisible: true, isWindowOccluded: false, reduceMotion: reduceMotion))
        check("production-input-routing-\(name)", interpolates == expected)
    }
    check("production-input-routing-ineligible", !shouldInterpolateTaskScroll(
        hasPreciseScrollingDeltas: false, phase: [], momentumPhase: [],
        canAnimateEffects: shouldAnimateTaskEffects(
            isWindowVisible: false, isWindowOccluded: true, reduceMotion: false)))

    let items = (0..<8).map {
        TaskProgressItem(title: "Fixture \($0)", kind: .running,
                         taskID: "scroll-\($0)",
                         target: TaskProgressTarget(threadID: "scroll-\($0)", client: .app,
                                                    workingDirectory: nil, rolloutPath: ""))
    }
    let view = QuotaPanelView(frame: CGRect(x: 0, y: 0, width: 232, height: 330),
                             marketPricesEnabled: false, stockPricesEnabled: false)
    view.pointerSide = .bottom
    func apply(_ items: [TaskProgressItem]) {
        view.applyTaskProgress(TaskProgressReadResult(allItems: items, snapshot: .displaying(items)))
        view.layoutSubtreeIfNeeded()
    }
    apply(items)
    let body = CGRect(x: panelHorizontalCanvasInset, y: panelVerticalCanvasInset,
                      width: 232 - panelHorizontalCanvasInset * 2,
                      height: 330 - panelVerticalCanvasInset * 2 - panelPointerLength + 1)
    let first = taskProgressRowRect(index: 0, in: body)
    let point = CGPoint(x: first.midX, y: first.minY + height * 0.25)
    view.scrollTaskList(by: -height * 0.75, at: point)
    check("view-fractional-position", view.taskListScrollOffset == height * 0.75
          && view.presentedTaskRowRect(index: 0, in: body).minY == first.minY - height * 0.75)
    let edgePoint = CGPoint(x: point.x, y: first.minY + height * 0.5)
    view.updateInteractionHover(at: edgePoint, animated: false)
    check("presented-hover-hit", view.interactionTarget(at: edgePoint) == .task(1)
          && view.hoveredInteraction == .task(1))
    check("clipped-hit", view.interactionTarget(at: CGPoint(x: point.x, y: first.minY - 1)) == nil
          && view.interactionTarget(at: CGPoint(x: point.x, y: first.minY + height * 5)) == nil)
    var opened: TaskProgressItem?
    view.onOpenTask = { opened = $0 }
    if let click = NSEvent.mouseEvent(with: .leftMouseDown,
                                      location: view.convert(edgePoint, to: nil),
                                      modifierFlags: [], timestamp: 0, windowNumber: 0,
                                      context: nil, eventNumber: 1, clickCount: 1, pressure: 1) {
        view.mouseDown(with: click)
    }
    check("presented-click-task", opened == items[1])
    let clip = view.subviews.first { $0.subviews.count == 6 }
    check("status-rows-share-clip-and-offset", clip?.layer?.masksToBounds == true
          && clip?.frame.minY == first.minY
          && clip?.subviews.count == 6
          && clip?.subviews.contains { $0.frame.minY == -height * 0.75 } == true)
    view.scrollTaskList(by: -height * 100, at: point)
    check("view-bottom-clamp", view.taskListScrollOffset == height * 3)
    apply(Array(items.prefix(6)))
    check("update-clamps-visible-rows", view.taskListScrollOffset == height)
    view.scrollTaskList(by: height / 2, at: point)
    apply(Array(items.reversed()))
    check("replacement-retains-valid-offset", view.taskListScrollOffset == height / 2)
    apply(items)
    view.scrollTaskList(by: height * 100, at: point)
    view.scrollTaskList(by: -height * 0.25, at: point)
    view.scrollTaskList(by: -height, at: point, animated: true)
    if let click = NSEvent.mouseEvent(with: .leftMouseDown,
                                      location: view.convert(edgePoint, to: nil),
                                      modifierFlags: [], timestamp: 0, windowNumber: 0,
                                      context: nil, eventNumber: 2, clickCount: 1, pressure: 1) {
        view.mouseDown(with: click)
    }
    check("click-during-interpolation-uses-presentation", opened == items[0]
          && !view.isTaskListScrolling && view.taskListScrollOffset == height * 0.25)
    view.scrollTaskList(by: -height, at: point, animated: true)
    check("wheel-starts-timer", view.isTaskListScrolling)
    apply(Array(items.prefix(7)))
    check("collection-update-stops", !view.isTaskListScrolling)
    view.scrollTaskList(by: -height, at: point, animated: true)
    view.isCollapsed = true
    check("collapse-stops", !view.isTaskListScrolling)
    let collapsedOffset = view.taskListScrollOffset
    view.scrollTaskList(by: height, at: point)
    check("collapsed-ignores-scroll", view.taskListScrollOffset == collapsedOffset)
    view.isCollapsed = false
    view.scrollTaskList(by: -height, at: point, animated: true)
    view.isHidden = true
    check("hidden-stops", !view.isTaskListScrolling)
    view.isHidden = false
    view.scrollTaskList(by: -height, at: point, animated: true)
    view.viewDidMoveToWindow()
    check("detached-stops", !view.isTaskListScrolling)
    apply(Array(items.prefix(2)))
    check("short-list-resets", view.taskListScrollOffset == 0 && view.taskProgress.items.count == 2)
    apply([])
    check("empty-list-idle", view.taskListScrollOffset == 0 && view.taskProgress == .idle)

    // Enable only the offscreen row layers; never create or order a real window.
    let attentionItems = [TaskProgressKind.running, .waitingForInput, .failed].map {
        TaskProgressItem(title: "Hidden fixture", kind: $0, taskID: "hidden-\($0.rawValue)")
    }
    apply(attentionItems)
    let attentionRows = view.subviews.flatMap(\.subviews)
        .compactMap { $0 as? TaskAttentionRowView }.sorted { $0.frame.minY < $1.frame.minY }
    func animationKeys(_ layer: CALayer?) -> [String] {
        guard let layer else { return [] }
        return (layer.animationKeys() ?? []) + (layer.sublayers ?? []).flatMap { animationKeys($0) }
    }
    func enableAttentionRows() {
        for (row, item) in zip(attentionRows, attentionItems) {
            row.update(kind: item.kind, text: item.statusText, animationsEnabled: true)
        }
    }
    enableAttentionRows()
    check("attention-fixture-starts", attentionRows.count == 3
          && attentionRows.allSatisfy { animationKeys($0.layer).contains("ambientScan") }
          && attentionRows.flatMap { animationKeys($0.layer) }.filter { $0 == "ambientGlow" }.count == 2)
    for cycle in 1...2 {
        view.isHidden = true
        check("hide-clears-row-layers-and-enabled-cache-\(cycle)", attentionRows.allSatisfy {
            !$0.animationsEnabled && animationKeys($0.layer).isEmpty
        })
        view.isHidden = false
        // Same enabled update used by production once the window is visible again.
        enableAttentionRows()
        let keys = attentionRows.flatMap { animationKeys($0.layer) }
        check("unhide-rebuilds-unchanged-row-layers-\(cycle)",
              keys.filter { $0 == "ambientScan" }.count == 3
              && keys.filter { $0 == "ambientGlow" }.count == 2
              && !keys.contains("entranceScan") && !keys.contains("entranceGlow"))
    }
    func textLayers(_ layer: CALayer) -> [CATextLayer] {
        let current = (layer as? CATextLayer).map { [$0] } ?? []
        return current
            + (layer.sublayers ?? []).flatMap(textLayers)
            + (layer.mask.map(textLayers) ?? [])
    }
    for kind in [TaskProgressKind.reading, .running, .waitingForInput, .completed, .failed, .idle] {
        let row = TaskAttentionRowView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        row.update(kind: kind, text: "Preview fixture", animationsEnabled: false)
        row.preparePreviewFrame(contentsScale: 2)
        for pass in 0..<4 {
            row.needsLayout = true
            row.layoutSubtreeIfNeeded()
            let layers = textLayers(row.layer!)
            check("preview-text-scale-\(kind.rawValue)-\(pass)",
                  layers.count == 5 && layers.allSatisfy { $0.contentsScale == 2 })
        }
    }
    weak var releasedView: QuotaPanelView?
    autoreleasepool {
        let temporary = QuotaPanelView(frame: view.frame, marketPricesEnabled: false,
                                      stockPricesEnabled: false)
        temporary.pointerSide = .bottom
        temporary.applyTaskProgress(TaskProgressReadResult(allItems: items, snapshot: .displaying(items)))
        temporary.scrollTaskList(by: -height, at: point, animated: true)
        releasedView = temporary
    }
    check("timer-does-not-retain-view", releasedView == nil)
    let failures = checks.filter { !$0.1 }.map(\.0)
    guard failures.isEmpty else {
        fputs("task-scroll-self-test: failed: \(failures.joined(separator: ", "))\n", stderr)
        exit(1)
    }
    print("task-scroll-self-test: passed; checks=\(checks.count); fixture-only; no-window")
    exit(0)
}

func runTaskBallAnimationSelfTest() -> Never {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    application.finishLaunching()
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
        fputs("task-ball-animation-self-test: skipped (系统已开启减少动态效果)\n", stderr)
        exit(1)
    }
    let kinds: [TaskProgressKind] = [.failed, .running, .reading, .waitingForInput, .completed]
    let items = kinds.map {
        TaskProgressItem(title: "动画自测 \($0.rawValue)", kind: $0,
                         startedAt: Date(), taskID: "animation-\($0.rawValue)",
                         target: TaskProgressTarget(threadID: "animation-\($0.rawValue)",
                                                    client: .app, workingDirectory: nil, rolloutPath: ""))
    }
    func result(_ items: [TaskProgressItem]) -> TaskProgressReadResult {
        TaskProgressReadResult(allItems: items, snapshot: .displaying(items))
    }
    func settle(_ seconds: TimeInterval) {
        CATransaction.flush()
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let event = application.nextEvent(
                matching: .any, until: deadline, inMode: .default, dequeue: true
            ) {
                application.sendEvent(event)
            }
            application.updateWindows()
        }
    }
    let size = panelSizeForTaskRows(5, showsMarketPrices: false)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.level = .floating
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    let view = QuotaPanelView(frame: NSRect(origin: .zero, size: size))
    view.pointerSide = .bottom
    view.showsMarketPrices = false
    view.showsStockPrices = false
    view.applyTaskProgress(result(items))
    window.contentView = view
    window.center()
    window.orderFrontRegardless()
    window.displayIfNeeded()
    settle(0.3)
    let visibilityDeadline = Date().addingTimeInterval(2)
    while !window.occlusionState.contains(.visible), Date() < visibilityDeadline {
        settle(0.1)
    }
    guard window.occlusionState.contains(.visible) else {
        window.close()
        fputs("task-ball-animation-self-test: not verified (测试窗口不可见，请在解锁且可显示窗口的桌面运行)\n", stderr)
        exit(1)
    }
    view.setTaskAnimationsEnabled(true)
    settle(0.15)
    var failures: [String] = []
    if !kinds.allSatisfy({ view.taskBallAnimationCounts[$0, default: 0] >= 4 }) {
        fputs("animation-window: visible=\(window.isVisible); occlusion=\(window.occlusionState.rawValue); attached=\(view.window === window); counts=\(view.taskBallAnimationCounts)\n", stderr)
        failures.append("concurrent-orbits")
    }
    let firstFrame = view.taskBallPresentationRotations
    let firstParticles = view.taskBallParticlePositions
    settle(0.35)
    let secondFrame = view.taskBallPresentationRotations
    let secondParticles = view.taskBallParticlePositions
    if !kinds.allSatisfy({
        guard let first = firstFrame[$0], let second = secondFrame[$0] else { return false }
        return abs(first - second) > 0.01
    }) { failures.append("presentation-motion") }
    if !kinds.filter({ $0 != .completed }).allSatisfy({ kind in
        guard let first = firstParticles[kind], let second = secondParticles[kind],
              first.count == 12, second.count == 12 else { return false }
        return zip(first, second).filter {
            hypot($0.x - $1.x, $0.y - $1.y) > 0.5
        }.count >= 8
    }) { failures.append("particle-presentation-motion") }

    func checkClickCenters(_ phase: String, times: [Double], wave: Bool, scale: CGFloat) {
        view.setTaskAnimationsEnabled(false)
        view.setTaskAnimationsEnabled(true)
        if wave {
            let completion = items.first { $0.kind == .completed }!
            view.applyTaskProgress(result(items), events: [TaskAttentionEvent(
                taskID: taskAttentionIdentifier(for: completion)!, previousKind: .running, item: completion)])
        }
        for kind in kinds { view.playTaskBallClick(for: kind, reduceMotion: false) }
        guard let root = view.layer else { failures.append("click-center-no-root"); return }
        let start = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.speed = 0
        root.timeOffset = start
        root.sublayerTransform = CATransform3DMakeScale(scale, scale, 1)
        for layer in view.taskBallMotionLayers {
            for key in ["ambient", "entrance", "completionWave"] {
                if let animation = layer.animation(forKey: key)?.copy() as? CAAnimation {
                    animation.beginTime = start
                    layer.add(animation, forKey: key)
                }
            }
        }
        CATransaction.commit()
        var centers: [TaskProgressKind: [CGPoint]] = [:]
        for time in times {
            root.timeOffset = start + time
            settle(0.035)
            let geometry = view.taskBallClickPresentationCenters
            for kind in kinds {
                guard let sample = geometry[kind], sample.rings.count == 5,
                      sample.origins.count == 8 else {
                    failures.append("click-center-missing-\(phase)-\(kind.rawValue)")
                    continue
                }
                centers[kind, default: []].append(sample.ball)
                let ringError = sample.rings.map { hypot($0.x - sample.ball.x, $0.y - sample.ball.y) }.max()!
                let originError = sample.origins.map { hypot($0.x - sample.ball.x, $0.y - sample.ball.y) }.max()!
                let circleDelta = sample.circleDeltas.max() ?? .infinity
                print(String(format: "click-center: %@ %@ scale=%.2f t=%.3f ring=%.4fpt origin=%.4fpt circle=%.4fpt",
                             phase, kind.rawValue, scale, time, ringError, originError, circleDelta))
                if max(ringError, originError, circleDelta) > 0.5 || sample.circleDeltas.count != 2 {
                    failures.append("click-center-\(phase)-\(kind.rawValue)-\(time)")
                }
            }
        }
        for kind in wave ? kinds.filter({ $0 != .completed }) : [.running, .failed] {
            let samples = centers[kind, default: []]
            let displacement = samples.flatMap { first in samples.map { hypot($0.x - first.x, $0.y - first.y) } }.max() ?? 0
            print(String(format: "click-motion: %@ %@ scale=%.2f displacement=%.4fpt", phase, kind.rawValue, scale, displacement))
            if displacement < 0.5 { failures.append("click-center-no-motion-\(phase)-\(kind.rawValue)") }
        }
        root.speed = 1
        root.timeOffset = 0
        root.sublayerTransform = CATransform3DIdentity
        view.setTaskAnimationsEnabled(false)
        view.setTaskAnimationsEnabled(true)
        settle(0.05)
    }
    checkClickCenters("ambient", times: [0.02, 0.248, 0.496, 0.75, 1.05], wave: false, scale: 1)
    checkClickCenters("completion-wave", times: [0.02, 0.16, 0.28, 0.40, 0.55, 0.70, 1.05], wave: true, scale: 1)
    checkClickCenters("scaled-wave", times: [0.02, 0.16, 0.28, 0.40, 0.55, 0.70, 1.05], wave: true, scale: 1.25)

    let interactionBody = CGRect(x: panelHorizontalCanvasInset, y: panelVerticalCanvasInset,
                                 width: size.width - panelHorizontalCanvasInset * 2,
                                 height: size.height - panelVerticalCanvasInset * 2 - panelPointerLength + 1)
    let interactionRow = taskProgressRowRect(index: 0, in: interactionBody)
    let interactionPoint = CGPoint(x: interactionRow.midX, y: interactionRow.midY)
    var openedTasks = 0
    view.onOpenTask = { _ in openedTasks += 1 }
    view.updateInteractionHover(at: interactionPoint)
    if view.hoveredInteraction != .task(0) || view.interactionAnimationCount == 0 {
        failures.append("interaction-hover")
    }
    if let click = NSEvent.mouseEvent(
        with: .leftMouseDown, location: view.convert(interactionPoint, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 1, pressure: 1
    ) {
        view.mouseDown(with: click)
    }
    if openedTasks != 1 || view.interactionAnimationCount > 3 {
        failures.append("interaction-click")
    }

    func clickBall(_ kind: TaskProgressKind) {
        guard let center = view.taskBallCenter(for: kind),
              let click = NSEvent.mouseEvent(
                with: .leftMouseDown, location: view.convert(center, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 2, clickCount: 1, pressure: 1
              ) else {
            failures.append("ball-click-event-\(kind.rawValue)")
            return
        }
        view.mouseDown(with: click)
    }
    func layerCount(_ layer: CALayer?) -> Int {
        guard let layer else { return 0 }
        return 1 + (layer.sublayers ?? []).map { layerCount($0) }.reduce(0, +)
    }
    let clickLayerCount = layerCount(view.layer)
    for kind in kinds { clickBall(kind) }
    if view.activeTaskBallClicks != Set(kinds)
        || !kinds.allSatisfy({ view.taskBallClickAnimationCounts[$0] == 13 })
        || !view.taskBallClicksAreFinite {
        failures.append("five-ball-click-feedback")
    }
    settle(0.25)
    let clickOpacities = view.taskBallClickOpacities
    settle(0.25)
    if !kinds.allSatisfy({ clickOpacities[$0, default: 0] > 0.1
        && abs(view.taskBallClickOpacities[$0, default: 0] - clickOpacities[$0, default: 0]) > 0.01 }) {
        failures.append("ball-click-presentation-not-moving")
    }
    for _ in 0..<100 { clickBall(.running) }
    if layerCount(view.layer) != clickLayerCount
        || view.taskBallClickAnimationCounts[.running] != 13 || openedTasks != 1 {
        failures.append("ball-click-bounded-no-navigation")
    }
    settle(0.65)
    if view.activeTaskBallClicks != [.running]
        || view.taskBallClickAnimationCounts[.running] != 13 {
        failures.append("ball-click-stale-deadline")
    }
    settle(0.55)
    if !view.activeTaskBallClicks.isEmpty
        || view.taskBallClickAnimationCounts.values.contains(where: { $0 != 0 }) {
        failures.append("ball-click-deadline")
    }
    clickBall(.failed)
    view.isHidden = true
    if !view.activeTaskBallClicks.isEmpty
        || view.taskBallClickAnimationCounts.values.contains(where: { $0 != 0 }) {
        failures.append("ball-click-hidden-cleanup")
    }
    view.isHidden = false
    settle(0.1)
    if !view.activeTaskBallClicks.isEmpty { failures.append("ball-click-no-replay") }
    for kind in kinds { view.playTaskBallClick(for: kind, reduceMotion: true) }
    settle(0.1)
    if view.activeTaskBallClicks != Set(kinds)
        || view.taskBallClickAnimationCounts.values.contains(where: { $0 != 0 })
        || !kinds.allSatisfy({ view.taskBallClickOpacities[$0, default: 0] > 0.1 }) {
        failures.append("ball-click-reduced-static")
    }
    settle(0.25)
    if !view.activeTaskBallClicks.isEmpty
        || view.taskBallClickOpacities.values.contains(where: { $0 > 0 }) {
        failures.append("ball-click-reduced-deadline")
    }
    clickBall(.reading)
    NSWorkspace.shared.notificationCenter.post(
        name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    if !view.activeTaskBallClicks.isEmpty
        || view.taskBallClickAnimationCounts.values.contains(where: { $0 != 0 }) {
        failures.append("ball-click-accessibility-change-cleanup")
    }
    let accessibleBalls = view.subviews.flatMap { [$0] + $0.subviews }
        .filter { $0.accessibilityRole() == .button }
    if accessibleBalls.count != 5 || !accessibleBalls.allSatisfy({ $0.accessibilityPerformPress() })
        || view.activeTaskBallClicks != Set(kinds) {
        failures.append("ball-click-accessibility-press")
    }
    view.reloadPanelConfiguration()
    if !view.activeTaskBallClicks.isEmpty { failures.append("ball-click-config-cleanup") }
    clickBall(.failed)
    window.orderOut(nil)
    // Deliver the visibility notification deterministically in this manual event loop.
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    settle(0.1)
    if !view.activeTaskBallClicks.isEmpty
        || view.taskBallClickAnimationCounts.values.contains(where: { $0 != 0 }) {
        failures.append("ball-click-occlusion-cleanup")
    }
    window.orderFrontRegardless()
    settle(0.15)
    if !view.activeTaskBallClicks.isEmpty { failures.append("ball-click-window-no-replay") }

    let completion = items.first { $0.kind == .completed }!
    let event = TaskAttentionEvent(taskID: taskAttentionIdentifier(for: completion)!,
                                   previousKind: .running, item: completion)
    view.applyTaskProgress(result(items), events: [event])
    let celebrationStart = CACurrentMediaTime()
    settle(0.2)
    if !view.isTaskCelebrationActive { failures.append("celebration-start") }
    clickBall(.completed)
    let extraRunning = TaskProgressItem(title: "第二个执行任务", kind: .running,
                                        startedAt: Date(), taskID: "animation-extra")
    view.applyTaskProgress(result(items + [extraRunning]), events: [event])
    if !view.isTaskCelebrationActive { failures.append("celebration-interrupted") }
    if !view.activeTaskBallClicks.isEmpty { failures.append("ball-click-content-cleanup") }
    settle(1.2)
    if !view.isTaskCelebrationActive || !view.activeTaskBallClicks.isEmpty {
        failures.append("ball-click-interferes-with-celebration")
    }
    settle(max(0, 9.7 - (CACurrentMediaTime() - celebrationStart)))
    if !view.isTaskCelebrationActive { failures.append("celebration-ended-early") }
    settle(max(0, 10.1 - (CACurrentMediaTime() - celebrationStart)))
    if view.isTaskCelebrationActive { failures.append("celebration-deadline") }

    clickBall(.running)
    view.isCollapsed = true
    if view.hoveredInteraction != nil || view.interactionAnimationCount != 0 {
        failures.append("interaction-cleanup")
    }
    if view.taskBallAnimationCounts.values.contains(where: { $0 != 0 })
        || view.taskBallMotionLayers.contains(where: { !($0.animationKeys() ?? []).isEmpty }) {
        failures.append("collapse-cleanup")
    }
    if !view.activeTaskBallClicks.isEmpty { failures.append("ball-click-collapse-cleanup") }
    if accessibleBalls.contains(where: { $0.accessibilityPerformPress() }) {
        failures.append("ball-click-collapsed-accessibility")
    }
    view.isCollapsed = false
    settle(0.1)
    if view.isTaskCelebrationActive { failures.append("historical-celebration-replay") }
    view.applyTaskProgress(result([]))
    if view.taskBallAnimationCounts.values.contains(where: { $0 != 0 })
        || view.taskBallMotionLayers.contains(where: { !($0.animationKeys() ?? []).isEmpty }) {
        failures.append("task-removal-cleanup")
    }
    view.applyTaskProgress(result(items))
    view.setTaskAnimationsEnabled(false)
    window.orderOut(nil)
    settle(0.15)
    if view.taskBallAnimationCounts.values.contains(where: { $0 != 0 })
        || view.taskBallMotionLayers.contains(where: { !($0.animationKeys() ?? []).isEmpty }) {
        failures.append("hidden-window-cleanup")
    }
    window.close()
    guard failures.isEmpty else {
        fputs("task-ball-animation-self-test: failed: \(failures.joined(separator: ", "))\n", stderr)
        exit(1)
    }
    print("task-ball-animation-self-test: passed; concurrent=5/5; presentation=5/5; particles=4/4; interaction=pass; ball-click=5/5; click-replay=bounded; click-deadline=1.1s; celebration=10s; cleanup=pass")
    exit(0)
}

func runAuthenticationFallbackSelfTest() -> Never {
    let fixtureDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "codex-status-panel-auth-\(UUID().uuidString)",
            isDirectory: true
        )
    let fixtureURL = fixtureDirectory.appendingPathComponent("config.toml")

    let doubleQuoted = """
    model_provider = "sub2api"
    model = "gpt-5.4"
    [features]
    test = true
    """
    let singleQuoted = """
      model_provider='custom-provider' # active provider
    [model_providers.custom-provider]
    name = "Custom"
    """
    let nestedOnly = """
    [model_providers.custom-provider]
    model_provider = "nested-value"
    """
    let arrayBeforeProvider = """
    allowed_models = [
      "gpt-5.4",
    ]
    model_provider = "array-safe-provider"
    """

    do {
        try FileManager.default.createDirectory(
            at: fixtureDirectory,
            withIntermediateDirectories: true
        )
        try Data(doubleQuoted.utf8).write(to: fixtureURL, options: .atomic)
    } catch {
        try? FileManager.default.removeItem(at: fixtureDirectory)
        fputs("authentication fixture setup failed: \(error)\n", stderr)
        exit(1)
    }

    var unexpectedConfigurationReads = 0
    let nonAuthenticationText = quotaErrorDisplayText(
        QuotaClientError.noResponse
    ) {
        unexpectedConfigurationReads += 1
        return "must-not-be-read"
    }
    let authenticationText = quotaErrorDisplayText(
        QuotaClientError.authentication("chatgpt authentication required")
    ) {
        "sub2api"
    }
    let checks = [
        CodexConfigurationReader.modelProvider(from: doubleQuoted) == "sub2api",
        CodexConfigurationReader.modelProvider(from: singleQuoted)
            == "custom-provider",
        CodexConfigurationReader.modelProvider(from: nestedOnly) == nil,
        CodexConfigurationReader.modelProvider(from: arrayBeforeProvider)
            == "array-safe-provider",
        CodexConfigurationReader.modelProvider(at: fixtureURL) == "sub2api",
        authenticationText == "model_provider: sub2api",
        quotaErrorDisplayText(
            "ChatGPT Authentication token missing",
            modelProvider: nil
        ) == "Codex 未登录或认证已失效",
        nonAuthenticationText == "Codex 暂未返回额度数据",
        unexpectedConfigurationReads == 0,
    ]

    try? FileManager.default.removeItem(at: fixtureDirectory)
    guard checks.allSatisfy({ $0 }) else {
        fputs("authentication-fallback-self-test: failed\n", stderr)
        exit(1)
    }
    print("authentication-fallback-self-test: parser=5/5; presentation=3/3; minimal-read=pass")
    exit(0)
}

private func usageProviderConfigurationChecks() -> [Bool] {
    let decoder = JSONDecoder()
    let legacyJSON = #"""
    {
      "version": 1,
      "theme": {"id":"legacy","displayName":"Legacy","title":"Codex","backgroundImage":"quota-panel-background.png"},
      "widgets": {"codexQuota":true,"codexConnection":true,"followStatus":true,"marketPrices":false},
      "tracking": {"mode":"follow-current-codex-desktop","gapPoints":14,"mascotTopPaddingPoints":7,"fallback":"top-right"},
      "refresh": {"quotaSeconds":300,"marketSeconds":5,"followSeconds":0.03}
    }
    """#
    let missingProviderJSON = #"{"baseUrl":"https://example.com","apiKey":"self-test-key"}"#
    let malformedProviderFieldJSON = #"""
    {
      "version": 1,
      "usageProvider": {"baseUrl":"https://example.com","apiKey":123,"modelProvider":"sub2api"},
      "theme": {"id":"invalid","displayName":"Invalid","title":"Codex","backgroundImage":"quota-panel-background.png"},
      "widgets": {"codexQuota":true,"codexConnection":true,"followStatus":true,"marketPrices":false},
      "tracking": {"mode":"follow-current-codex-desktop","gapPoints":14,"mascotTopPaddingPoints":7,"fallback":"top-right"},
      "refresh": {"quotaSeconds":300,"marketSeconds":5,"followSeconds":0.03}
    }
    """#
    let malformedProviderObjectJSON = malformedProviderFieldJSON
        .replacingOccurrences(
            of: #"{"baseUrl":"https://example.com","apiKey":123,"modelProvider":"sub2api"}"#,
            with: "123"
        )
    let legacyConfig = try? decodePanelConfig(from: Data(legacyJSON.utf8))
    let defaulted = try? decoder.decode(
        UsageProviderConfiguration.self,
        from: Data(missingProviderJSON.utf8)
    )
    let malformedFieldConfig = try? decodePanelConfig(
        from: Data(malformedProviderFieldJSON.utf8)
    )
    let malformedObjectConfig = try? decodePanelConfig(
        from: Data(malformedProviderObjectJSON.utf8)
    )
    let malformedPanelConfigRejected = (
        try? decodePanelConfig(from: Data("{".utf8))
    ) == nil

    let codexDisabled: Bool
    if case .success(.codex) = resolveUsageProviderConfiguration(nil) {
        codexDisabled = true
    } else {
        codexDisabled = false
    }

    let emptyDisabled: Bool
    if case .success(.codex) = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "",
            apiKey: "",
            modelProvider: "sub2api"
        )
    ) {
        emptyDisabled = true
    } else {
        emptyDisabled = false
    }

    let uppercaseAccepted: Bool
    if case let .success(.sub2api(baseURL, apiKey)) = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://example.com/proxy/",
            apiKey: " self-test-key ",
            modelProvider: " SUB2API "
        )
    ) {
        uppercaseAccepted = baseURL.absoluteString == "https://example.com/proxy/"
            && apiKey == "self-test-key"
    } else {
        uppercaseAccepted = false
    }

    let emptyProviderAccepted: Bool
    if case .success(.sub2api) = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://example.com",
            apiKey: "self-test-key",
            modelProvider: "  "
        )
    ) {
        emptyProviderAccepted = true
    } else {
        emptyProviderAccepted = false
    }

    let missingURLRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "",
            apiKey: "self-test-key",
            modelProvider: "sub2api"
        )
    ) == .failure(.missingBaseURL)
    let missingKeyRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://example.com",
            apiKey: "",
            modelProvider: "sub2api"
        )
    ) == .failure(.missingAPIKey)
    let invalidURLRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "file:///tmp/usage",
            apiKey: "self-test-key",
            modelProvider: "sub2api"
        )
    ) == .failure(.invalidBaseURL)
    let queryRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://example.com?token=value",
            apiKey: "self-test-key",
            modelProvider: "sub2api"
        )
    ) == .failure(.invalidBaseURL)
    let fragmentRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://example.com#usage",
            apiKey: "self-test-key",
            modelProvider: "sub2api"
        )
    ) == .failure(.invalidBaseURL)
    let userInfoRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://demo:secret@localhost",
            apiKey: "self-test-key",
            modelProvider: "sub2api"
        )
    ) == .failure(.invalidBaseURL)
    let unknownRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://example.com",
            apiKey: "self-test-key",
            modelProvider: "other"
        )
    ) == .failure(.unsupportedModelProvider)
    let controlCharacterKeyRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://example.com",
            apiKey: "self-test\r\nkey",
            modelProvider: "sub2api"
        )
    ) == .failure(.invalidAPIKey)
    let oversizedKeyRejected = resolveUsageProviderConfiguration(
        UsageProviderConfiguration(
            baseUrl: "https://example.com",
            apiKey: String(repeating: "k", count: 129),
            modelProvider: "sub2api"
        )
    ) == .failure(.invalidAPIKey)
    let summary = usageProviderDiagnosticSummary(
        UsageProviderConfiguration(
            baseUrl: "https://example.com",
            apiKey: "self-test-key",
            modelProvider: "sub2api"
        )
    )

    return [
        legacyConfig?.usageProvider == nil,
        defaulted?.modelProvider == "sub2api",
        codexDisabled,
        emptyDisabled,
        uppercaseAccepted,
        emptyProviderAccepted,
        missingURLRejected,
        missingKeyRejected,
        invalidURLRejected,
        queryRejected,
        fragmentRejected,
        userInfoRejected,
        unknownRejected,
        malformedFieldConfig.map {
            resolveUsageProviderConfiguration($0.usageProvider)
                == .failure(.invalidFormat)
        } == true,
        malformedObjectConfig.map {
            resolveUsageProviderConfiguration($0.usageProvider)
                == .failure(.invalidFormat)
        } == true,
        malformedPanelConfigRejected,
        controlCharacterKeyRejected,
        oversizedKeyRejected,
        summary == UsageProviderDiagnosticSummary(
            provider: "sub2api",
            isConfigured: true
        ),
        !String(describing: summary).contains("self-test-key"),
    ]
}

private func codexProviderChecks() -> [Bool] {
    let primary = RateLimitsResult(
        rateLimits: RateLimitSnapshot(
            limitId: "codex",
            limitName: "Codex",
            primary: RateLimitWindow(
                usedPercent: 6,
                windowDurationMins: 10_080,
                resetsAt: nil
            ),
            secondary: nil,
            individualLimit: nil
        ),
        rateLimitsByLimitId: nil
    )
    let individual = RateLimitsResult(
        rateLimits: RateLimitSnapshot(
            limitId: "codex",
            limitName: "Codex",
            primary: nil,
            secondary: nil,
            individualLimit: SpendControlLimit(
                remainingPercent: 20,
                resetsAt: 1_800_000_000
            )
        ),
        rateLimitsByLimitId: nil
    )
    let primaryPresentation = try? codexQuotaPresentation(from: primary)
    let individualPresentation = try? codexQuotaPresentation(from: individual)
    return [
        primaryPresentation == QuotaPresentation(
            sourceName: "Codex",
            valueText: "剩余 94%",
            progressPercent: 94,
            detailText: "已用 6%",
            isDepleted: false
        ),
        individualPresentation?.progressPercent == 20,
        individualPresentation?.valueText == "剩余 20%",
    ]
}

private func quotaUIContractChecks() -> [Bool] {
    let normal = QuotaPresentation(
        sourceName: "Sub2API",
        valueText: "剩余 46%",
        progressPercent: 46,
        detailText: "",
        isDepleted: false
    )
    let warning = QuotaPresentation(
        sourceName: "Sub2API",
        valueText: "剩余 45%",
        progressPercent: 45,
        detailText: "",
        isDepleted: false
    )
    let danger = QuotaPresentation(
        sourceName: "Sub2API",
        valueText: "剩余 20%",
        progressPercent: 20,
        detailText: "",
        isDepleted: false
    )
    let wallet = QuotaPresentation(
        sourceName: "Sub2API",
        valueText: "剩余 $12.34",
        progressPercent: nil,
        detailText: "",
        dailyTokenText: "今日Token 1.23亿",
        showsInlineUsageMetrics: true,
        isDepleted: false
    )
    let emptyWallet = QuotaPresentation(
        sourceName: "Sub2API",
        valueText: "剩余 $0.00",
        progressPercent: nil,
        detailText: "",
        dailyTokenText: "今日Token 0.00亿",
        showsInlineUsageMetrics: true,
        isDepleted: true
    )
    let failure: Result<QuotaPresentation, Error> = .failure(
        QuotaPresentationError.noDisplayableUsage
    )

    return [
        quotaDisplayTone(for: normal) == .normal,
        quotaDisplayTone(for: warning) == .warning,
        quotaDisplayTone(for: danger) == .danger,
        quotaDisplayTone(for: wallet) == .normal
            && wallet.progressPercent == nil,
        quotaDisplayTone(for: emptyWallet) == .danger
            && emptyWallet.progressPercent == nil,
        quotaPresentationAfterRefresh(
            previous: wallet,
            result: failure
        ) == wallet,
        quotaPresentationAfterRefresh(
            previous: nil,
            result: failure
        ) == nil,
        quotaPresentationAfterRefresh(
            previous: wallet,
            result: .success(normal)
        ) == normal,
    ]
}

private final class UsageProviderTestTask: HTTPDataTasking {
    private(set) var isCancelled = false
    private(set) var cancellationCount = 0
    var onCancel: (() -> Void)?

    func cancel() {
        isCancelled = true
        cancellationCount += 1
        onCancel?()
    }
}

private final class UsageProviderTestLoader: HTTPDataLoading {
    var capturedRequests: [URLRequest] = []
    var data: Data?
    var statusCode: Int
    var error: Error?
    var completes = true
    private(set) var task = UsageProviderTestTask()
    private var completions: [(Data?, URLResponse?, Error?) -> Void] = []
    private var responses: [HTTPURLResponse?] = []

    init(data: Data?, statusCode: Int = 200, error: Error? = nil) {
        self.data = data
        self.statusCode = statusCode
        self.error = error
    }

    func loadData(
        with request: URLRequest,
        completion: @escaping (Data?, URLResponse?, Error?) -> Void
    ) -> HTTPDataTasking {
        if !capturedRequests.isEmpty {
            task = UsageProviderTestTask()
        }
        capturedRequests.append(request)
        completions.append(completion)
        responses.append(HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ))
        if completes {
            complete()
        }
        return task
    }

    // Retain callbacks so tests can replay cancellation and late responses per request.
    func complete(requestIndex: Int? = nil) {
        let index = requestIndex ?? (completions.count - 1)
        guard completions.indices.contains(index) else { return }
        completions[index](data, responses[index], error)
    }
}

private func fetchedPresentation(
    provider: QuotaUsageFetching
) -> Result<QuotaPresentation, Error>? {
    let semaphore = DispatchSemaphore(value: 0)
    var captured: Result<QuotaPresentation, Error>?
    provider.fetch {
        captured = $0
        semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 1)
    return captured
}

private func sub2APIProviderChecks() -> (
    url: [Bool],
    request: [Bool],
    mapping: [Bool],
    errors: [Bool]
) {
    let root = URL(string: "https://example.com")!
    let prefixed = URL(string: "https://example.com/proxy/")!
    let walletData = Data(#"{"mode":"unrestricted","isValid":true,"planName":"钱包余额","unit":"USD","remaining":12.34,"balance":12.34,"usage":{"today":{"total_tokens":123456789}},"unknown":"ignored"}"#.utf8)
    let loader = UsageProviderTestLoader(data: walletData)
    let client = try! Sub2APIUsageClient(
        baseURL: root,
        apiKey: "self-test-key",
        loader: loader
    )
    let walletResult = fetchedPresentation(provider: client)
    let request = loader.capturedRequests.first

    let quotaData = Data(#"{"mode":"quota_limited","isValid":true,"quota":{"limit":100,"used":6,"remaining":94,"unit":"USD"},"usage":{"today":{"total_tokens":123456789}}}"#.utf8)
    let rateData = Data(#"{"mode":"quota_limited","isValid":true,"unit":"USD","rate_limits":[{"window":"5h","limit":20,"used":12,"remaining":8,"reset_at":"2026-07-25T00:00:00Z"},{"window":"1d","limit":100,"used":10,"remaining":90}],"usage":{"today":{"total_tokens":123456789}}}"#.utf8)
    let switchableRateData = Data(#"{"mode":"quota_limited","isValid":true,"unit":"USD","quota":{"limit":100,"used":6,"remaining":94},"rate_limits":[{"window":"1d","limit":200,"used":19.5068814,"remaining":180.4931186,"reset_at":"2026-07-29T00:00:00+08:00"},{"window":"7d","limit":2000,"used":197.780476,"remaining":1802.219524,"reset_at":"2026-07-31T00:00:00+08:00"}],"usage":{"today":{"total_tokens":123456789}}}"#.utf8)
    let subscriptionData = Data(#"{"mode":"unrestricted","isValid":true,"planName":"Pro","unit":"USD","subscription":{"daily_usage_usd":2,"daily_limit_usd":10,"weekly_usage_usd":70,"weekly_limit_usd":100,"monthly_usage_usd":5,"monthly_limit_usd":100,"weekly_window_start":"2026-07-20T00:00:00Z"},"usage":{"today":{"total_tokens":123456789}}}"#.utf8)
    let zeroWalletData = Data(#"{"mode":"unrestricted","isValid":true,"unit":"USD","balance":0,"usage":{"today":{"total_tokens":0}}}"#.utf8)
    let walletWithoutUsageData = Data(#"{"mode":"unrestricted","isValid":true,"unit":"USD","balance":9.99}"#.utf8)
    let emptyData = Data(#"{"mode":"unrestricted","isValid":true}"#.utf8)
    let incompleteQuotaData = Data(#"{"mode":"quota_limited","isValid":true,"quota":{"limit":100,"unit":"USD"}}"#.utf8)
    let inactiveData = Data(#"{"mode":"unrestricted","isValid":false,"unit":"USD","balance":12.34}"#.utf8)
    let extremeQuotaData = Data(#"{"mode":"quota_limited","isValid":true,"quota":{"limit":1e-308,"remaining":1e308,"unit":"USD"}}"#.utf8)
    let fixedNow = Date(timeIntervalSince1970: 1_774_000_000)

    let quota = try? Sub2APIUsageMapper.presentation(
        from: quotaData,
        now: fixedNow
    )
    let rate = try? Sub2APIUsageMapper.presentation(
        from: rateData,
        now: fixedNow
    )
    let switchableRate = try? Sub2APIUsageMapper.presentation(
        from: switchableRateData,
        now: fixedNow
    )
    let subscription = try? Sub2APIUsageMapper.presentation(
        from: subscriptionData,
        now: fixedNow
    )
    let zeroWallet = try? Sub2APIUsageMapper.presentation(
        from: zeroWalletData,
        now: fixedNow
    )
    let walletWithoutUsage = try? Sub2APIUsageMapper.presentation(
        from: walletWithoutUsageData,
        now: fixedNow
    )
    let extremeQuota = try? Sub2APIUsageMapper.presentation(
        from: extremeQuotaData,
        now: fixedNow
    )
    let weeklyRate: QuotaPresentation?
    if let switchableRate,
       let option = switchableRate.rateLimitOptions.first(where: {
           $0.displayName == "7 天"
       })
    {
        weeklyRate = switchableRate.selectingRateLimit(id: option.id)
    } else {
        weeklyRate = nil
    }
    let refreshedWeeklyRate: QuotaPresentation?
    if let switchableRate, let weeklyRate {
        refreshedWeeklyRate = quotaPresentationAfterRefresh(
            previous: weeklyRate,
            result: .success(switchableRate)
        )
    } else {
        refreshedWeeklyRate = nil
    }
    var boundedBuffer = BoundedHTTPResponseBuffer(maximumBytes: 4)
    let acceptedAtLimit = boundedBuffer.append(Data(repeating: 1, count: 4))
    let rejectedPastLimit = !boundedBuffer.append(Data([2]))

    let timeoutLoader = UsageProviderTestLoader(data: walletData)
    timeoutLoader.completes = false
    let timeoutClient = try! Sub2APIUsageClient(
        baseURL: root,
        apiKey: "self-test-key",
        loader: timeoutLoader,
        totalTimeout: 0.01
    )
    let absoluteTimeoutText: String?
    if case let .failure(error)? = fetchedPresentation(
        provider: timeoutClient
    ) {
        absoluteTimeoutText = error.localizedDescription
    } else {
        absoluteTimeoutText = nil
    }
    let wallet: QuotaPresentation?
    if case let .success(value)? = walletResult {
        wallet = value
    } else {
        wallet = nil
    }

    func normalizedURL(_ value: String) -> String? {
        guard let url = URL(string: value) else { return nil }
        return try? sub2APIUsageURL(from: url).absoluteString
    }

    func errorText(
        status: Int,
        data: Data? = walletData,
        error: Error? = nil
    ) -> String? {
        let stub = UsageProviderTestLoader(
            data: data,
            statusCode: status,
            error: error
        )
        let testClient = try! Sub2APIUsageClient(
            baseURL: root,
            apiKey: "self-test-key",
            loader: stub
        )
        if case let .failure(failure)? = fetchedPresentation(
            provider: testClient
        ) {
            return failure.localizedDescription
        }
        return nil
    }

    let invalidConfigurationProvider = makeQuotaUsageProvider(
        configuration: UsageProviderConfiguration(
            baseUrl: "https://example.com",
            apiKey: "",
            modelProvider: "sub2api"
        ),
        loader: loader
    )
    let invalidConfigurationText: String?
    if case let .failure(error)? = fetchedPresentation(
        provider: invalidConfigurationProvider
    ) {
        invalidConfigurationText = error.localizedDescription
    } else {
        invalidConfigurationText = nil
    }

    return (
        url: [
            normalizedURL("https://example.com")
                == "https://example.com/v1/usage",
            normalizedURL("https://example.com:18443")
                == "https://example.com:18443/v1/usage",
            normalizedURL("https://example.com/v1")
                == "https://example.com/v1/usage",
            normalizedURL("https://example.com/v1/usage/")
                == "https://example.com/v1/usage",
            try? sub2APIUsageURL(from: prefixed).absoluteString
                == "https://example.com/proxy/v1/usage",
        ].map { $0 == true },
        request: [
            request?.httpMethod == "GET",
            request?.value(forHTTPHeaderField: "Accept")
                == "application/json",
            request?.value(forHTTPHeaderField: "Authorization")
                == "Bearer self-test-key",
            request?.value(forHTTPHeaderField: "x-api-key") == nil,
            request?.url?.query == nil,
            request?.httpBody == nil,
            request?.timeoutInterval == 10,
            request?.cachePolicy == .reloadIgnoringLocalCacheData,
        ],
        mapping: [
            quota?.valueText == "剩余 $94.00"
                && quota?.progressPercent == 94,
            quota?.detailText == "今日已用 $6.00"
                && quota?.dailyTokenText == "今日Token 1.23亿"
                && quota?.showsInlineUsageMetrics == true,
            rate?.valueText == "剩余 $8.00"
                && rate?.detailText == "今日已用 $10.00"
                && rate?.dailyTokenText == "今日Token 1.23亿"
                && rate?.showsInlineUsageMetrics == true,
            switchableRate?.valueText == "剩余 $180.49"
                && switchableRate?.progressPercent == 90
                && switchableRate?.detailText == "今日已用 $19.51"
                && switchableRate?.rateLimitOptions.map(\.displayName)
                    == ["1 天", "7 天"]
                && switchableRate?.selectedRateLimitOption?.displayName
                    == "1 天",
            weeklyRate?.valueText == "剩余 $1802.22"
                && weeklyRate?.progressPercent == 90
                && weeklyRate?.detailText == "今日已用 $19.51"
                && weeklyRate?.selectedRateLimitOption?.displayName
                    == "7 天",
            switchableRate?.cyclingRateLimit() == weeklyRate,
            weeklyRate?.cyclingRateLimit()
                .selectedRateLimitOption?.displayName == "1 天",
            refreshedWeeklyRate?.selectedRateLimitOption?.displayName
                == "7 天"
                && refreshedWeeklyRate?.valueText == "剩余 $1802.22",
            switchableRate?.selectingRateLimit(id: "missing")
                == switchableRate,
            subscription?.valueText == "剩余 $30.00"
                && subscription?.detailText == "今日已用 $2.00"
                && subscription?.dailyTokenText == "今日Token 1.23亿"
                && subscription?.showsInlineUsageMetrics == true,
            wallet?.valueText == "剩余 $12.34"
                && wallet?.progressPercent == nil,
            wallet?.detailText.isEmpty == true
                && wallet?.dailyTokenText == "今日Token 1.23亿"
                && wallet?.showsInlineUsageMetrics == true
                && wallet?.isDepleted == false,
            zeroWallet?.isDepleted == true
                && zeroWallet?.progressPercent == nil
                && zeroWallet?.detailText.isEmpty == true
                && zeroWallet?.dailyTokenText == "今日Token 0.00亿",
            walletWithoutUsage?.detailText.isEmpty == true
                && walletWithoutUsage?.dailyTokenText == nil
                && walletWithoutUsage?.valueText == "剩余 $9.99",
            (try? Sub2APIUsageMapper.presentation(
                from: emptyData,
                now: fixedNow
            )) == nil,
            (try? Sub2APIUsageMapper.presentation(
                from: incompleteQuotaData,
                now: fixedNow
            )) == nil,
        ],
        errors: [
            errorText(status: 401)
                == "Sub2API API Key 无效或无权限",
            errorText(
                status: 401,
                error: URLError(.networkConnectionLost)
            ) == "Sub2API API Key 无效或无权限",
            errorText(status: 403)
                == "Sub2API API Key 无效或无权限",
            errorText(status: 429)
                == "Sub2API 请求过于频繁",
            errorText(status: 500)
                == "Sub2API 接口返回 HTTP 500",
            errorText(status: 200, data: Data("not-json".utf8))
                == "Sub2API 响应格式异常",
            errorText(status: 200, data: Data())
                == "Sub2API 返回了空响应",
            errorText(
                status: 200,
                data: Data(repeating: 0, count: 1_048_577)
            ) == "Sub2API 响应过大",
            errorText(status: 200, data: inactiveData)
                == "Sub2API API Key 当前不可用",
            errorText(status: 200, error: URLError(.timedOut))
                == "Sub2API 请求超时",
            errorText(status: 200, error: URLError(.cannotFindHost))
                == "无法连接 Sub2API",
            errorText(
                status: 200,
                error: URLError(.serverCertificateUntrusted)
            ) == "Sub2API TLS 连接失败",
            makeQuotaUsageProvider(configuration: nil)
                is CodexQuotaUsageProvider,
            invalidConfigurationProvider.sourceDisplayName == "Sub2API"
                && invalidConfigurationText
                    == "第三方用量配置缺少 apiKey",
            extremeQuota?.progressPercent == 100,
            acceptedAtLimit && rejectedPastLimit
                && boundedBuffer.data.count == 4,
            absoluteTimeoutText == "Sub2API 请求超时"
                && timeoutLoader.task.isCancelled,
        ]
    )
}

func runUsageProviderSelfTest() -> Never {
    let configChecks = usageProviderConfigurationChecks()
    let codexChecks = codexProviderChecks()
    let uiChecks = quotaUIContractChecks()
    let sub2API = sub2APIProviderChecks()
    guard configChecks.allSatisfy({ $0 }) else {
        fputs("usage-provider-self-test: config failed\n", stderr)
        exit(1)
    }
    guard codexChecks.allSatisfy({ $0 }) else {
        fputs("usage-provider-self-test: codex failed\n", stderr)
        exit(1)
    }
    guard uiChecks.allSatisfy({ $0 }) else {
        fputs("usage-provider-self-test: ui failed\n", stderr)
        exit(1)
    }
    guard sub2API.url.allSatisfy({ $0 }) else {
        fputs("usage-provider-self-test: url failed\n", stderr)
        exit(1)
    }
    guard sub2API.request.allSatisfy({ $0 }) else {
        fputs("usage-provider-self-test: request failed\n", stderr)
        exit(1)
    }
    guard sub2API.mapping.allSatisfy({ $0 }) else {
        fputs("usage-provider-self-test: mapping failed\n", stderr)
        exit(1)
    }
    guard sub2API.errors.allSatisfy({ $0 }) else {
        fputs("usage-provider-self-test: errors failed\n", stderr)
        exit(1)
    }
    print(
        "usage-provider-self-test: "
            + "config=\(configChecks.count)/\(configChecks.count); "
            + "codex=\(codexChecks.count)/\(codexChecks.count); "
            + "ui=\(uiChecks.count)/\(uiChecks.count); "
            + "url=\(sub2API.url.count)/\(sub2API.url.count); "
            + "request=\(sub2API.request.count)/\(sub2API.request.count); "
            + "mapping=\(sub2API.mapping.count)/\(sub2API.mapping.count); "
            + "errors=\(sub2API.errors.count)/\(sub2API.errors.count)"
    )
    exit(0)
}

enum PreviewUsageMode: String {
    case codex
    case unconfigured
    case sub2apiWallet = "sub2api-wallet"
    case sub2apiEmptyWallet = "sub2api-empty-wallet"
    case sub2apiRate1d = "sub2api-rate-1d"
    case sub2apiRate7d = "sub2api-rate-7d"
    case sub2apiWarning = "sub2api-warning"
    case sub2apiDanger = "sub2api-danger"
}

enum PreviewTaskMode: String {
    case showcase
    case reading
    case running
    case waiting
    case completed
    case failed
    case idle
    case multiple
    case multipleScrolled = "multiple-scrolled"
    case counts
}

private func previewSub2APIRateLimitPresentation(
    selectedIndex: Int
) -> QuotaPresentation {
    let options = [
        QuotaRateLimitOption(
            id: "1d",
            displayName: "1 天",
            valueText: "剩余 $180.49",
            progressPercent: 90,
            isDepleted: false
        ),
        QuotaRateLimitOption(
            id: "7d",
            displayName: "7 天",
            valueText: "剩余 $1802.22",
            progressPercent: 90,
            isDepleted: false
        ),
    ]
    let first = options[0]
    let presentation = QuotaPresentation(
        sourceName: "Sub2API",
        valueText: first.valueText,
        progressPercent: first.progressPercent,
        detailText: "今日已用 $19.51",
        dailyTokenText: "今日Token 1.23亿",
        showsInlineUsageMetrics: true,
        rateLimitOptions: options,
        selectedRateLimitID: first.id,
        isDepleted: false
    )
    return presentation.selectingRateLimit(
        id: options[min(max(0, selectedIndex), options.count - 1)].id
    )
}

private func previewQuotaPresentation(
    for mode: PreviewUsageMode
) -> QuotaPresentation? {
    switch mode {
    case .unconfigured:
        return nil
    case .codex:
        return QuotaPresentation(
            sourceName: "Codex",
            valueText: "剩余 94%",
            progressPercent: 94,
            detailText: "已用 6%",
            isDepleted: false
        )
    case .sub2apiWallet:
        return QuotaPresentation(
            sourceName: "Sub2API",
            valueText: "剩余 $12.34",
            progressPercent: nil,
            detailText: "",
            dailyTokenText: "今日Token 1.23亿",
            showsInlineUsageMetrics: true,
            isDepleted: false
        )
    case .sub2apiEmptyWallet:
        return QuotaPresentation(
            sourceName: "Sub2API",
            valueText: "剩余 $0.00",
            progressPercent: nil,
            detailText: "",
            dailyTokenText: "今日Token 0.00亿",
            showsInlineUsageMetrics: true,
            isDepleted: true
        )
    case .sub2apiRate1d:
        return previewSub2APIRateLimitPresentation(selectedIndex: 0)
    case .sub2apiRate7d:
        return previewSub2APIRateLimitPresentation(selectedIndex: 1)
    case .sub2apiWarning:
        return QuotaPresentation(
            sourceName: "Sub2API",
            valueText: "剩余 $45.00",
            progressPercent: 45,
            detailText: "今日已用 $55.00",
            dailyTokenText: "今日Token 1.23亿",
            showsInlineUsageMetrics: true,
            isDepleted: false
        )
    case .sub2apiDanger:
        return QuotaPresentation(
            sourceName: "Sub2API",
            valueText: "剩余 $20.00",
            progressPercent: 20,
            detailText: "今日已用 $80.00",
            dailyTokenText: "今日Token 3.45亿",
            showsInlineUsageMetrics: true,
            isDepleted: false
        )
    }
}

func renderOrcaNavigationPreview(to outputPath: String, mode: String) -> Never {
    // Layout the actual prompt offscreen with synthetic row text. Never runModal or discover a running app.
    NSApplication.shared.setActivationPolicy(.prohibited)
    let hint = "目标：合成测试聊天\n工作区：/fixture/workspace"
    let outcome = mode == "saving" ? "terminalPending" : (mode == "pending" ? "mutationPending" : "responded")
    let alert = mode == "selection" ? OrcaNavigationPrompts.selection(hint: hint)
        : OrcaNavigationPrompts.result(OrcaNavigationResult(outcome: outcome), hint: hint)
    if let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "png") {
        alert.icon = NSImage(contentsOf: icon)
    }
    alert.layout()
    guard let view = alert.window.contentView,
          let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    // NSAlert draws its background in the window, outside contentView. Composite it explicitly so
    // black labels on transparent pixels remain visible in the standalone offscreen PNG.
    guard let composite = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: bitmap.pixelsWide,
        pixelsHigh: bitmap.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: composite)?.cgContext,
        let image = bitmap.cgImage else { exit(1) }
    let rect = CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
    context.setFillColor(NSColor.windowBackgroundColor.cgColor)
    context.fill(rect)
    context.draw(image, in: rect)
    guard let png = composite.representation(using: .png, properties: [:]) else { exit(1) }
    do {
        try png.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        print(outputPath)
        exit(0)
    } catch {
        fputs("orca-navigation-preview: writeFailed\n", stderr)
        exit(1)
    }
}

func renderPreviewOnce(
    to outputPath: String,
    collapsed: Bool,
    usageMode: PreviewUsageMode,
    taskMode: PreviewTaskMode,
    reduceMotion: Bool = false,
    hoverInteraction: Bool = false,
    scrollOffset: CGFloat = 0,
    clickedBall: TaskProgressKind? = nil,
    clickTime: Double = 0.38
) -> Never {
    // 离屏创建 NSView 并缓存到位图，不需要真正显示窗口即可生成 UI 预览 PNG。
    let previewTaskItems: [TaskProgressItem]
    switch taskMode {
    case .counts:
        previewTaskItems = zip(
            [TaskProgressKind.failed, .running, .reading, .waitingForInput, .completed],
            [2, 3, 7, 9, 12]
        ).flatMap { kind, count in
            (0..<count).map {
                TaskProgressItem(title: "并行任务 \($0 + 1)", kind: kind,
                                 taskID: "preview-\(kind.rawValue)-\($0)")
            }
        }
    case .multiple, .multipleScrolled:
        previewTaskItems = (0..<7).map {
            TaskProgressItem(title: "并行任务 \($0 + 1)", kind: .running,
                             taskID: "preview-\($0)",
                             target: TaskProgressTarget(threadID: "preview-\($0)", client: .app,
                                                        workingDirectory: nil, rolloutPath: ""))
        }
    case .showcase:
        previewTaskItems = [
            TaskProgressItem(
                title: "web3+ai科普视频",
                kind: .running,
                startedAt: Date(),
                target: TaskProgressTarget(threadID: "preview", client: .app,
                                           workingDirectory: nil, rolloutPath: "")
            ),
            TaskProgressItem(
                title: "等待发布确认",
                kind: .waitingForInput,
                startedAt: Date()
            ),
            TaskProgressItem(
                title: "蓝色卜卜宠物",
                kind: .completed,
                startedAt: Date()
            ),
            TaskProgressItem(
                title: "回归测试失败",
                kind: .failed,
                startedAt: Date()
            ),
        ]
    case .reading:
        previewTaskItems = TaskProgressSnapshot.reading.items
    case .running:
        previewTaskItems = [TaskProgressItem(
            title: "正在实现任务动效",
            kind: .running,
            startedAt: Date()
        )]
    case .waiting:
        previewTaskItems = [TaskProgressItem(
            title: "等待发布确认",
            kind: .waitingForInput,
            startedAt: Date()
        )]
    case .completed:
        previewTaskItems = [TaskProgressItem(
            title: "任务动效实现",
            kind: .completed,
            startedAt: Date()
        )]
    case .failed:
        previewTaskItems = [TaskProgressItem(
            title: "回归测试失败",
            kind: .failed,
            startedAt: Date()
        )]
    case .idle:
        previewTaskItems = TaskProgressSnapshot.idle.items
    }
    let previewTaskProgress = TaskProgressSnapshot.displaying(previewTaskItems)
    let previewStockConfigurations = Array(
        PanelMarkets.defaults.stockQuotes.prefix(2)
    )
    let previewStockQuotes = [
        StockQuote(
            secid: "1.000001",
            code: "000001",
            name: "上证指数",
            latest: 3_560.25,
            change: 23.83,
            changePercent: 0.67,
            volume: 123_456,
            amount: 987_654_321,
            fetchedAt: Date()
        ),
        StockQuote(
            secid: "0.399001",
            code: "399001",
            name: "深证成指",
            latest: 10_842.18,
            change: -35.20,
            changePercent: -0.32,
            volume: 456_789,
            amount: 123_456_789,
            fetchedAt: Date()
        ),
    ]
    let previewSize = collapsed
        ? collapsedPanelSize
        : panelSizeForTaskRows(
            previewTaskProgress.rowCount,
            showsMarketPrices: true,
            showsStockPrices: true,
            stockRowCount: previewStockConfigurations.count
        )
    let scale: CGFloat = 2
    let view = QuotaPanelView(frame: NSRect(origin: .zero, size: previewSize),
                             marketPricesEnabled: true, stockPricesEnabled: true)
    view.pointerSide = .bottom
    view.isCollapsed = collapsed
    view.showsMarketPrices = true
    view.showsStockPrices = true
    view.applyTaskProgress(TaskProgressReadResult(
        allItems: previewTaskItems,
        snapshot: previewTaskProgress
    ))
    let presentation = previewQuotaPresentation(for: usageMode)
    if let presentation {
        view.quotaSourceName = presentation.sourceName
        view.quotaPresentation = presentation
    } else {
        view.hasUsageProviderConfiguration = false
        view.errorText = "model_provider: sub2api"
    }
    view.statusText = "12:43"
    view.connectionText = "已连接"
    view.followStatusText = "跟随中"
    view.btcPrice = 64_169.97
    view.btcPriceDirection = 1
    view.btcStatusText = "5秒"
    view.ethPrice = 3_420.18
    view.ethPriceDirection = -1
    view.ethStatusText = "5秒"
    view.stockQuotePresentations = zip(
        previewStockConfigurations,
        previewStockQuotes
    ).map {
        StockQuotePresentation(
            configuration: $0.0,
            quote: $0.1,
            isCached: false,
            isOffline: false
        )
    }
    view.stockMarketState = .trading
    view.stockUpdatedText = "14:32"
    view.layoutSubtreeIfNeeded()
    if taskMode == .multipleScrolled || scrollOffset != 0 {
        let firstRow = taskProgressRowRect(index: 0, in: NSRect(
            x: panelHorizontalCanvasInset, y: panelVerticalCanvasInset,
            width: previewSize.width - panelHorizontalCanvasInset * 2, height: previewSize.height
        ))
        view.scrollTaskList(by: -(taskMode == .multipleScrolled ? taskProgressRowHeight * 2 : scrollOffset),
                            at: CGPoint(x: firstRow.midX, y: firstRow.midY))
    }
    view.prepareTaskEffectPreviewFrame(reduceMotion: reduceMotion, contentsScale: scale)
    if let clickedBall {
        view.prepareTaskBallClickPreview(for: clickedBall, reduceMotion: reduceMotion, time: clickTime)
    }
    if hoverInteraction {
        let body = CGRect(x: panelHorizontalCanvasInset, y: panelVerticalCanvasInset,
                          width: previewSize.width - panelHorizontalCanvasInset * 2,
                          height: previewSize.height - panelVerticalCanvasInset * 2 - panelPointerLength + 1)
        let row = taskProgressRowRect(index: 0, in: body)
        let point = taskMode == .showcase || taskMode == .multiple
            ? CGPoint(x: row.midX, y: row.midY)
            : CGPoint(x: body.maxX - 29, y: body.minY + 16)
        view.updateInteractionHover(at: point, animated: false)
    }

    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(previewSize.width * scale),
        pixelsHigh: Int(previewSize.height * scale),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fputs("无法创建预览画布\n", stderr)
        exit(1)
    }
    bitmap.size = previewSize

    view.cacheDisplay(in: view.bounds, to: bitmap)

    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        fputs("无法编码预览图片\n", stderr)
        exit(1)
    }

    do {
        try png.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        print(outputPath)
        exit(0)
    } catch {
        fputs("写入预览失败：\(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
