import AppKit

// 全局持有 AppModel，供信号处理器做退出清理
var globalModel: AppModel?

/// 菜单栏 app 没有 Dock 图标；Cmd+Q / 注销 / 系统终止时也要关掉
/// 本 App 自己启动的 stdio app-server，避免留下孤儿进程。
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        globalModel?.prepareForTermination()
    }
}

// 优雅退出：先停掉自起的 app-server 子进程
signal(SIGTERM) { _ in
    Task { @MainActor in
        globalModel?.stopAndExit()
    }
}
signal(SIGINT) { _ in
    Task { @MainActor in
        globalModel?.stopAndExit()
    }
}
signal(SIGHUP) { _ in
    Task { @MainActor in
        globalModel?.stopAndExit()
    }
}

// 无头模式：--continue <threadId> 立即继续指定线程后退出
if let idx = CommandLine.arguments.firstIndex(of: "--continue"), idx + 1 < CommandLine.arguments.count {
    let threadId = CommandLine.arguments[idx + 1]
    Task { @MainActor in
        let model = AppModel()
        await model.runHeadlessContinue(threadId: threadId)
        exit(0)
    }
    dispatchMain()
}

// 无头模式：--query 打印用量与暂停线程后退出（便于脚本/调试）。
// 只读模式：不写活动日志、不改用量历史/偏好、不自动继续。
if CommandLine.arguments.contains("--query") {
    Task { @MainActor in
        let model = AppModel(readOnly: true)
        await model.runHeadlessQuery()
        exit(0)
    }
    dispatchMain()
}

// 只读诊断：检查桌面端前台窗口、输入框和草稿状态；不点击、不输入。
if CommandLine.arguments.contains("--gui-preflight") {
    Task { @MainActor in
        print(GUIContinuation.preflightReport())
        exit(0)
    }
    dispatchMain()
}

// 菜单栏应用入口（无 Dock 图标）。
// 顶层代码运行在主线程，用 assumeIsolated 满足 Swift 6 的 MainActor 隔离检查。
let app = NSApplication.shared
// 截图测试模式可强制成为普通 App，以便窗口成为 key window（生产仍为菜单栏 accessory）。
if ProcessInfo.processInfo.environment["CODEXRESET_FORCE_ACTIVE"] == "1" {
    app.setActivationPolicy(.regular)
} else {
    app.setActivationPolicy(.accessory)
}

// 仅用于本机 UI 回归截图：不影响正常启动。
if let appearance = ProcessInfo.processInfo.environment["CODEXRESET_APPEARANCE"]?.lowercased() {
    switch appearance {
    case "dark": app.appearance = NSAppearance(named: .darkAqua)
    case "light": app.appearance = NSAppearance(named: .aqua)
    default: break
    }
}

let appDelegate = AppDelegate()
app.delegate = appDelegate

MainActor.assumeIsolated {
    // LSUIElement App 需要显式主菜单，标准编辑快捷键才能经 responder chain 生效。
    AppMainMenu.install()
    let model = AppModel()
    globalModel = model
    let menuBarController = MenuBarController(model: model)
    model.start()
    _ = menuBarController
    app.run()
}
