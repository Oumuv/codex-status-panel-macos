// 程序唯一入口：先分发一次性 CLI 命令；没有匹配参数时再启动菜单栏 App。
// 把入口保留在 main.swift，可让 Swift 编译器明确识别这里的顶层可执行代码。

import AppKit
import Darwin
import Foundation

if let exitCode = OrcaExactNavigationCommand.run(arguments: CommandLine.arguments) {
    exit(exitCode)
}

let cliFlags: Set<String> = Set([
    "--print-quota",
    "--print-btc",
    "--print-eth",
    "--print-stock",
    "--print-panel-location",
    "--print-saved-panel-location",
    "--print-pet-window-diagnostics",
    "--self-test-placement",
    "--self-test-menu-controls",
    "--self-test-panel-configuration",
    "--self-test-task-progress",
    "--self-test-task-scroll",
    "--self-test-task-ball-animation",
    "--self-test-authentication-fallback",
    "--self-test-usage-provider",
    "--self-test-market-data",
    "--print-panel-config",
    "--print-task-progress",
    "--render-preview",
])
// Integration: keep release's configurePanelFixtures here, before warnings and every command dispatch.
configurePanelFixtures(arguments: CommandLine.arguments, cliFlags: cliFlags)
if CommandLine.arguments.contains(where: cliFlags.contains) {
    reportPanelConfigWarnings()
}

if CommandLine.arguments.contains("--print-quota") {
    printQuotaOnce()
}

if CommandLine.arguments.contains("--print-btc") {
    printMarketPriceOnce(symbol: "BTCUSDT", label: "BTC/USDT")
}

if CommandLine.arguments.contains("--print-eth") {
    printMarketPriceOnce(symbol: "ETHUSDT", label: "ETH/USDT")
}

if let stockFlag = CommandLine.arguments.firstIndex(of: "--print-stock") {
    guard CommandLine.arguments.indices.contains(stockFlag + 1) else {
        fputs("用法：CodexStatusPanel --print-stock <secid>\n", stderr)
        exit(1)
    }
    printStockQuoteOnce(secid: CommandLine.arguments[stockFlag + 1])
}

if CommandLine.arguments.contains("--print-panel-location") {
    printPanelPlacementOnce()
}

if CommandLine.arguments.contains("--print-saved-panel-location") {
    printPanelPlacementOnce(savedStateOnly: true)
}

if CommandLine.arguments.contains("--print-pet-window-diagnostics") {
    printPetWindowDiagnostics()
}

if CommandLine.arguments.contains("--self-test-placement") {
    runPlacementSelfTest()
}

if CommandLine.arguments.contains("--self-test-menu-controls") {
    runMenuControlsSelfTest()
}

if CommandLine.arguments.contains("--self-test-panel-configuration") {
    runPanelConfigurationSelfTest()
}

if CommandLine.arguments.contains("--self-test-task-progress") {
    runTaskProgressSelfTest()
}

if CommandLine.arguments.contains("--self-test-task-scroll") {
    runTaskScrollSelfTest()
}

if CommandLine.arguments.contains("--self-test-task-ball-animation") {
    runTaskBallAnimationSelfTest()
}

if CommandLine.arguments.contains("--self-test-authentication-fallback") {
    runAuthenticationFallbackSelfTest()
}

if CommandLine.arguments.contains("--self-test-usage-provider") {
    runUsageProviderSelfTest()
}

if CommandLine.arguments.contains("--self-test-market-data") {
    runMarketDataSelfTest()
}

if CommandLine.arguments.contains("--print-panel-config") {
    printPanelConfiguration()
}

if CommandLine.arguments.contains("--print-task-progress") {
    printTaskProgressOnce()
}

if let previewFlag = CommandLine.arguments.firstIndex(of: "--render-preview") {
    guard CommandLine.arguments.indices.contains(previewFlag + 1) else {
        fputs("用法：CodexStatusPanel --render-preview <output.png> [--collapsed] [--preview-usage <mode>] [--preview-task <mode>] [--preview-navigation-feedback]\n", stderr)
        exit(1)
    }
    let outputPath = CommandLine.arguments[previewFlag + 1]
    if CommandLine.arguments.contains("--preview-navigation-feedback") {
        let feedback = OrcaExactNavigationFeedbackView(content: .accessibilityPermission)
        writePanelPreview(of: feedback, to: outputPath)
    }
    let usageMode: PreviewUsageMode
    if let modeFlag = CommandLine.arguments.firstIndex(
        of: "--preview-usage"
    ) {
        guard CommandLine.arguments.indices.contains(modeFlag + 1),
              let parsed = PreviewUsageMode(
                rawValue: CommandLine.arguments[modeFlag + 1]
              )
        else {
            fputs("用法：--preview-usage <codex|unconfigured|sub2api-wallet|sub2api-empty-wallet|sub2api-rate-1d|sub2api-rate-7d|sub2api-warning|sub2api-danger>\n", stderr)
            exit(1)
        }
        usageMode = parsed
    } else {
        usageMode = .codex
    }
    let taskMode: PreviewTaskMode
    if let modeFlag = CommandLine.arguments.firstIndex(
        of: "--preview-task"
    ) {
        guard CommandLine.arguments.indices.contains(modeFlag + 1),
              let parsed = PreviewTaskMode(
                rawValue: CommandLine.arguments[modeFlag + 1]
              )
        else {
            fputs("用法：--preview-task <showcase|reading|running|waiting|completed|failed|idle|multiple|multiple-scrolled|counts>\n", stderr)
            exit(1)
        }
        taskMode = parsed
    } else {
        taskMode = .showcase
    }
    var scrollOffset: CGFloat = 0
    if let flag = CommandLine.arguments.firstIndex(of: "--preview-scroll-offset") {
        guard CommandLine.arguments.indices.contains(flag + 1),
              let value = Double(CommandLine.arguments[flag + 1]), value.isFinite else {
            fputs("--preview-scroll-offset requires a finite point offset\n", stderr)
            exit(1)
        }
        scrollOffset = CGFloat(value)
    }
    var clickedBall: TaskProgressKind?
    if let flag = CommandLine.arguments.firstIndex(of: "--preview-ball-click") {
        guard CommandLine.arguments.indices.contains(flag + 1),
              let kind = TaskProgressKind(rawValue: CommandLine.arguments[flag + 1]),
              kind != .idle else {
            fputs("--preview-ball-click requires reading|running|waitingForInput|failed|completed\n", stderr)
            exit(1)
        }
        clickedBall = kind
    }
    var clickTime = 0.38
    if let flag = CommandLine.arguments.firstIndex(of: "--preview-ball-click-time") {
        guard clickedBall != nil, CommandLine.arguments.indices.contains(flag + 1),
              let value = Double(CommandLine.arguments[flag + 1]), value.isFinite,
              (0...1.1).contains(value) else {
            fputs("--preview-ball-click-time requires a clicked ball and seconds in 0...1.1\n", stderr)
            exit(1)
        }
        clickTime = value
    }
    renderPreviewOnce(
        to: outputPath,
        collapsed: CommandLine.arguments.contains("--collapsed"),
        usageMode: usageMode,
        taskMode: taskMode,
        reduceMotion: CommandLine.arguments.contains("--preview-reduce-motion"),
        hoverInteraction: CommandLine.arguments.contains("--preview-hover"),
        scrollOffset: scrollOffset,
        clickedBall: clickedBall,
        clickTime: clickTime
    )
}

private func runPanelApplication() {
    let singleInstanceLock: SingleInstanceLock
    do {
        singleInstanceLock = try SingleInstanceLock.acquire()
    } catch SingleInstanceLockError.alreadyRunning {
        fputs("已有 Codex 状态面板实例正在运行，本次启动退出。\n", stderr)
        exit(0)
    } catch {
        fputs("单实例锁初始化失败：\(error.localizedDescription)\n", stderr)
        exit(1)
    }

    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    // NSApplication 的 delegate 是弱引用；显式延长两个对象寿命，直到事件循环退出。
    withExtendedLifetime((singleInstanceLock, delegate)) {
        application.run()
    }
}

runPanelApplication()
