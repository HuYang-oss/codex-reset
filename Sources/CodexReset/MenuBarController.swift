import AppKit
import SwiftUI
import Combine

/// 菜单栏控制器：用量进度环 + 百分比文本 + 弹出面板
@MainActor
final class MenuBarController: NSObject {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let model: AppModel
    /// 独立设置窗口（右上角齿轮打开）
    private var settingsWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []
    private var titleTimer: Timer?

    init(model: AppModel) {
        self.model = model
        super.init()
        setup()
    }

    private func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            button.imagePosition = .imageLeading
            button.title = "Codex…"
            button.action = #selector(togglePopover)
            button.target = self
            button.toolTip = L("Codex 用量监控", "Codex usage monitor")
        }

        let content = ContentView(onOpenSettings: { [weak self] in
            self?.showSettingsWindow()
        }).environmentObject(model)
        let hosting = NSHostingController(rootView: Self.wrapForTesting(content))
        popover = NSPopover()
        popover.contentSize = NSSize(width: 400, height: 760)
        popover.behavior = .transient
        popover.contentViewController = hosting

        // 数据变化时刷新标题
        model.$rateLimits
            .combineLatest(model.$connectionMode)
            .sink { [weak self] _, _ in
                Task { @MainActor in self?.updateTitle() }
            }
            .store(in: &cancellables)

        // 每秒刷新倒计时
        titleTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateTitle() }
        }
        updateTitle()

        // 仅用于本机 UI 回归截图：不影响正常启动。
        if ProcessInfo.processInfo.environment["CODEXRESET_SHOW_PANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.showPanelForTesting()
            }
        }
        if ProcessInfo.processInfo.environment["CODEXRESET_SHOW_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.showSettingsWindow()
            }
        }
    }

    /// 仅用于本机 UI 回归截图：把 SwiftUI 的 colorScheme 也固定，
    /// 避免系统深色时只改背景导致文字对比度错误。正常运行时原样返回。
    private static func wrapForTesting<V: View>(_ view: V) -> AnyView {
        switch ProcessInfo.processInfo.environment["CODEXRESET_APPEARANCE"]?.lowercased() {
        case "dark": return AnyView(view.environment(\.colorScheme, .dark))
        case "light": return AnyView(view.environment(\.colorScheme, .light))
        default: return AnyView(view)
        }
    }

    private func showPanelForTesting() {
        guard let button = statusItem.button else { return }
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func updateTitle() {
        guard let button = statusItem.button else { return }

        guard model.connectionMode != "connecting",
              model.connectionMode != "none",
              let quota = model.quotaStatus else {
            button.image = nil
            switch model.connectionMode {
            case "none":
                button.title = "Codex ⚠️"
                button.toolTip = model.lastError ?? L("CodexReset 未连接", "CodexReset is not connected")
            default:
                button.title = "Codex…"
            }
            return
        }

        let primaryLeft = max(0, 100 - (quota.main.primary?.usedPercent ?? 0))
        let secondaryLeft = max(0, 100 - (quota.main.secondary?.usedPercent ?? 0))
        button.toolTip = L(
            "Codex 用量监控\n5小时剩余 \(primaryLeft)%\n每周剩余 \(secondaryLeft)%\n后端许可：\(quota.ordinaryUsageAllowed.map { $0 ? "允许" : "等待" } ?? "未知")",
            "Codex usage monitor\n5h left: \(primaryLeft)%\nWeek left: \(secondaryLeft)%\nBackend permission: \(quota.ordinaryUsageAllowed.map { $0 ? "allowed" : "waiting" } ?? "unknown")"
        )

        if quota.isLimited || quota.ordinaryUsageAllowed == false {
            // 已到上限：空环 + 恢复倒计时
            button.image = usageRingImage(percent: 0, forcedColor: .systemRed)
            if let countdown = model.countdownText() {
                button.title = "⏳ \(countdown)"
            } else {
                button.title = "⏳ " + L("已到上限", "limit reached")
            }
        } else if quota.ordinaryUsageAllowed == nil {
            button.image = usageRingImage(percent: quota.remainingPercent, forcedColor: .systemGray)
            button.title = "Codex ?"
        } else {
            // 正常：剩余额度环 + 剩余百分比
            button.image = usageRingImage(percent: quota.remainingPercent)
            button.title = "\(quota.remainingPercent)%"
        }
    }

    /// 绘制剩余额度进度环（深/浅菜单栏均清晰）：灰底环 + 彩色剩余弧
    private func usageRingImage(percent: Int, forcedColor: NSColor? = nil) -> NSImage {
        let pct = min(max(percent, 0), 100)
        // 2 倍尺寸绘制，缩小后更锐利
        let backing = NSImage(size: NSSize(width: 36, height: 36))
        backing.lockFocus()
        let rect = NSRect(x: 4, y: 4, width: 28, height: 28)
        let lineWidth: CGFloat = 4.5

        // 底环（自适应明暗外观）
        let track = NSBezierPath(ovalIn: rect)
        track.lineWidth = lineWidth
        NSColor.tertiaryLabelColor.setStroke()
        track.stroke()

        if pct > 0 || forcedColor != nil {
            let arcColor: NSColor = forcedColor
                ?? (pct <= 20 ? .systemRed : (pct <= 50 ? .systemOrange : .systemGreen))
            let frac = CGFloat(pct) / 100.0
            let arc = NSBezierPath()
            arc.lineWidth = lineWidth
            arc.lineCapStyle = .round
            arc.appendArc(
                withCenter: NSPoint(x: rect.midX, y: rect.midY),
                radius: rect.width / 2,
                startAngle: 90,          // 12 点方向开始
                endAngle: 90 - 360 * frac, // 顺时针扫过 used%
                clockwise: true
            )
            arcColor.setStroke()
            arc.stroke()
        }
        backing.unlockFocus()
        backing.size = NSSize(width: 18, height: 18)
        return backing
    }

    /// 打开独立设置窗口（右上角齿轮）：只创建一次，再次点击时前置
    private func showSettingsWindow() {
        if settingsWindow == nil {
            let hosting = NSHostingController(
                rootView: Self.wrapForTesting(SettingsPanelView().environmentObject(model))
            )
            if #available(macOS 13.0, *) {
                hosting.sizingOptions = [.preferredContentSize]
            }
            let win = NSWindow(contentViewController: hosting)
            win.title = L("CodexReset 设置", "CodexReset Settings")
            win.styleMask = [.titled, .closable, .utilityWindow]
            win.isReleasedWhenClosed = false
            win.isMovableByWindowBackground = true
            settingsWindow = win
        }
        guard let win = settingsWindow else { return }
        if !win.isVisible {
            // 首次打开放到主屏中央
            if let screen = NSScreen.main {
                let rect = screen.visibleFrame
                win.setFrameOrigin(NSPoint(
                    x: rect.midX - win.frame.width / 2,
                    y: rect.midY - win.frame.height / 2
                ))
            }
        }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // 让 Popover 成为 key window，主菜单的编辑快捷键才会命中输入框。
            NSApp.activate(ignoringOtherApps: true)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}
