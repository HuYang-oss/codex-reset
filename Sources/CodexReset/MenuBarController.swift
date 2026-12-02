import AppKit
import SwiftUI
import Combine

/// 仅用于测试截图的圆角磨砂表面；生产 Popover 使用系统 Liquid Glass，不叠加此层。
private struct PanelSurface<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
            )
    }
}

/// 测试截图用无边框窗口；默认 borderless 不能成为 key window，Prominent 按钮会呈非激活样式。
private final class KeyBorderlessWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 菜单栏控制器：额度环 + 状态徽标 + 短倒计时或百分比 + 弹出面板。
@MainActor
final class MenuBarController: NSObject, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let model: AppModel
    private var settingsWindow: NSWindow?
    private var threadPickerWindow: NSWindow?
    /// 仅用于 UI 回归截图：把面板内容放进普通窗口，避免状态项在副屏/溢出区时无法截取。
    private var testPanelWindow: NSWindow?
    /// 仅用于 UI 回归截图：Popover 的透明锚点窗口。
    private var testPopoverAnchor: NSWindow?
    private var cancellables: Set<AnyCancellable> = []
    private var titleTimer: Timer?
    private var titleRefreshScheduled = false
    private var lastMenuSignature: String?
    private var lastMenuImageKey: String?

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
            button.imageScaling = .scaleProportionallyDown
            button.title = "…"
            button.action = #selector(togglePopover)
            button.target = self
            button.toolTip = L("CodexReset 用量与任务状态", "CodexReset usage and task status")
            button.setAccessibilityLabel(L("CodexReset 状态", "CodexReset status"))
        }

        popover = NSPopover()
        popover.contentSize = NSSize(width: 380, height: preferredPanelHeight())
        popover.behavior = .transient
        popover.delegate = self

        AppMainMenu.openSettingsHandler = { [weak self] in self?.showSettingsWindow() }
        AppMainMenu.focusSearchHandler = { [weak self] in
            self?.showThreadPickerWindow(focusSearch: true)
        }
        AppMainMenu.closeWindowHandler = { [weak self] in self?.closeManagedWindow() }

        // 任何模型状态变化后合并刷新一次菜单栏，不再每秒重绘。
        model.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in self?.scheduleTitleRefresh() }
            }
            .store(in: &cancellables)

        // 选中任务数变化时，让 Popover 高度贴合内容，避免大块空白。
        model.$selectedThreadIds
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.popover.isShown else { return }
                    self.updatePopoverSize()
                }
            }
            .store(in: &cancellables)

        // 倒计时按分钟显示，20 秒刷新足以保持准确，且不会造成持续 UI 唤醒。
        let timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateTitle() }
        }
        RunLoop.main.add(timer, forMode: .common)
        titleTimer = timer
        updateTitle()

        // 仅用于本机 UI 回归截图：不影响正常启动。
        if ProcessInfo.processInfo.environment["CODEXRESET_SHOW_PANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.showPanel()
            }
        }
        if ProcessInfo.processInfo.environment["CODEXRESET_SHOW_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.showSettingsWindow()
            }
        }
        if ProcessInfo.processInfo.environment["CODEXRESET_PANEL_WINDOW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.showTestPanelWindow()
            }
        }
        if ProcessInfo.processInfo.environment["CODEXRESET_POPOVER_TEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.showTestPopover()
            }
        }
        if ProcessInfo.processInfo.environment["CODEXRESET_SHOW_PICKER"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.showThreadPickerWindow()
            }
        }
    }

    /// 仅用于本机 UI 截图：用透明锚点显示真实 NSPopover，保留系统材质/玻璃效果。
    private func showTestPopover() {
        ensurePanelContent()
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.visibleFrame ?? NSRect(x: 200, y: 200, width: 400, height: 700)
        let anchorWindow = NSWindow(
            contentRect: NSRect(x: frame.midX, y: frame.midY, width: 1, height: 1),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        anchorWindow.isOpaque = false
        anchorWindow.backgroundColor = .clear
        anchorWindow.hasShadow = false
        anchorWindow.level = .floating
        let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        anchorWindow.contentView = anchor
        anchorWindow.orderFront(nil)
        testPopoverAnchor = anchorWindow
        // 测试截图期间保持显示，避免 transient 因焦点切换自动关闭。
        popover.behavior = .applicationDefined
        popover.contentSize = NSSize(width: 380, height: preferredPanelHeight())
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        model.setPanelVisible(true)
    }

    /// 仅用于本机 UI 截图：普通窗口承载与 Popover 相同的内容和尺寸。
    private func showTestPanelWindow() {
        if testPanelWindow == nil {
            let content = PanelSurface {
                ContentView(
                    onOpenSettings: { [weak self] in self?.showSettingsWindow() },
                    onOpenPicker: { [weak self] in self?.showThreadPickerWindow() }
                )
                .environmentObject(model)
            }
            let hosting = NSHostingController(rootView: Self.wrapForTesting(content))
            let window = KeyBorderlessWindow(contentViewController: hosting)
            // 测试窗口与生产 Popover 一样不显示标题栏。
            window.styleMask = [.borderless]
            window.isReleasedWhenClosed = false
            window.isMovableByWindowBackground = true
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = true
            window.setContentSize(NSSize(width: 380, height: preferredPanelHeight()))
            window.center()
            testPanelWindow = window
        }
        testPanelWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.setPanelVisible(true)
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

    // MARK: - Popover lifecycle

    /// 面板内容延迟到第一次打开时创建：面板关闭时 SwiftUI 不参与启动和后台刷新。
    private func ensurePanelContent() {
        guard popover.contentViewController == nil else { return }
        let content = ContentView(
            onOpenSettings: { [weak self] in self?.showSettingsWindow() },
            onOpenPicker: { [weak self] in self?.showThreadPickerWindow() }
        )
        .environmentObject(model)
        popover.contentViewController = NSHostingController(
            rootView: Self.wrapForTesting(content)
        )
    }

    /// 独立的对话选择窗口；从主面板和 ⌘F 打开。
    private func showThreadPickerWindow(focusSearch: Bool = false) {
        if popover.isShown { popover.performClose(nil) }
        let view = ThreadPickerView(
            onClose: { [weak self] in
                self?.threadPickerWindow?.close()
                self?.threadPickerWindow = nil
            },
            focusSearchOnAppear: focusSearch
        )
        .environmentObject(model)
        let hosting = NSHostingController(rootView: Self.wrapForTesting(view))
        let window = NSWindow(contentViewController: hosting)
        window.title = L("选择对话", "Choose chats")
        window.styleMask = [.titled, .closable, .utilityWindow]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 440, height: 540))
        window.center()
        threadPickerWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showPanel() {
        guard let button = statusItem.button else { return }
        ensurePanelContent()
        updatePopoverSize()
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func preferredPanelHeight() -> CGFloat {
        let tasks = min(model.selectedTaskPresentations.count, 4)
        let base: CGFloat = tasks == 0 ? 360 : 470
        let content = base + CGFloat(tasks) * 58
        let screen = statusItem.button?.window?.screen ?? NSScreen.main
        let available = screen?.visibleFrame.height ?? 900
        return min(max(360, content), min(620, available - 80))
    }

    private func updatePopoverSize() {
        popover.contentSize = NSSize(width: 380, height: preferredPanelHeight())
    }

    func popoverDidShow(_ notification: Notification) {
        model.setPanelVisible(true)
    }

    func popoverDidClose(_ notification: Notification) {
        model.setPanelVisible(false)
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPanel()
        }
    }

    private func closeManagedWindow() {
        if let picker = threadPickerWindow, picker.isKeyWindow {
            picker.close()
            threadPickerWindow = nil
            return
        }
        if let settingsWindow, settingsWindow.isKeyWindow {
            settingsWindow.performClose(nil)
            return
        }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        settingsWindow?.performClose(nil)
        threadPickerWindow?.close()
        threadPickerWindow = nil
    }

    // MARK: - Settings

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
        if !win.isVisible, let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let size = win.frame.size
            win.setFrameOrigin(NSPoint(
                x: visible.midX - size.width / 2,
                y: visible.midY - size.height / 2
            ))
        }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Menu bar title

    private func scheduleTitleRefresh() {
        guard !titleRefreshScheduled else { return }
        titleRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.titleRefreshScheduled = false
            self.updateTitle()
        }
    }

    private func updateTitle() {
        settingsWindow?.title = L("CodexReset 设置", "CodexReset Settings")
        guard let button = statusItem.button else { return }
        let quota = model.quotaStatus
        let selectedCount = model.selectedTaskPresentations.count
        let guardian = model.guardianStatus

        let stateText: String
        var badge: String?
        var shortTitle: String

        switch guardian {
        case .connecting:
            stateText = L("正在连接 Codex", "Connecting to Codex")
            badge = "ellipsis"
            shortTitle = "…"
        case .disconnected:
            stateText = L("未连接", "Disconnected")
            badge = "wifi.slash"
            shortTitle = L("离线", "Offline")
        case .idle:
            if let quota, !quota.canAutoResume {
                let reset = quota.blockingResetAt ?? quota.main.primary?.resetsAt
                stateText = selectedCount == 0
                    ? L("额度受限，未选择守护任务", "Quota limited; no watched tasks")
                    : L("额度受限，暂无可自动恢复任务", "Quota limited; no auto-recoverable tasks")
                badge = "hourglass"
                shortTitle = shortCountdown(until: reset) ?? "\(max(0, quota.remainingPercent))%"
            } else {
                stateText = L("待命", "Standby")
                shortTitle = quota.map { "\(max(0, $0.remainingPercent))%" } ?? "—"
            }
        case .waitingQuota(_, let resetsAt):
            let reset = resetsAt ?? quota?.blockingResetAt ?? quota?.main.primary?.resetsAt
            stateText = L("等待额度恢复", "Waiting for quota")
            badge = "hourglass"
            shortTitle = shortCountdown(until: reset) ?? L("等待", "Wait")
        case .watching:
            stateText = L("正在守护任务", "Guarding tasks")
            badge = "eye"
            shortTitle = quota.map { "\(max(0, $0.remainingPercent))%" } ?? "—"
        case .running:
            stateText = L("正在恢复或执行", "Recovering or running")
            badge = "bolt.fill"
            shortTitle = quota.map { "\(max(0, $0.remainingPercent))%" } ?? L("执行中", "Running")
        case .needsAttention(let count):
            let attentionStates = model.selectedTaskPresentations
                .map { $0.presentation.state }
                .filter { $0.needsAttention }
            let blockedOnly = !attentionStates.isEmpty && attentionStates.allSatisfy { state in
                if case .blocked = state { return true }
                return false
            }
            stateText = blockedOnly
                ? L("\(count) 个任务正在等待条件", "\(count) tasks are waiting for conditions")
                : L("\(count) 个任务需要处理", "\(count) tasks need attention")
            badge = blockedOnly ? "hourglass" : "exclamationmark"
            shortTitle = blockedOnly ? L("等待", "Wait") : L("需处理", "Check")
        case .stopped:
            stateText = L("已停止自动续跑", "Auto-continue stopped")
            badge = "pause.fill"
            shortTitle = L("已停止", "Stopped")
        }

        let primaryLeft = max(0, 100 - (quota?.main.primary?.usedPercent ?? 0))
        let secondaryLeft = max(0, 100 - (quota?.main.secondary?.usedPercent ?? 0))
        let connectionUnavailable: Bool
        switch guardian {
        case .connecting, .disconnected:
            connectionUnavailable = true
        default:
            connectionUnavailable = false
        }
        let quotaLine: String
        if let quota {
            let confirmation = connectionUnavailable
                ? L("额度状态未知", "Quota status unknown")
                : (quota.canAutoResume
                   ? L("额度已确认", "Quota confirmed")
                   : L("额度待确认", "Quota unconfirmed"))
            quotaLine = connectionUnavailable
                ? L("额度：上次读取结果（5小时剩余 \(primaryLeft)% · 每周剩余 \(secondaryLeft)%）",
                    "Quota: last known values (5h left \(primaryLeft)%, week left \(secondaryLeft)%)")
                : L("5小时剩余 \(primaryLeft)% · 每周剩余 \(secondaryLeft)% · \(confirmation)",
                    "5h left \(primaryLeft)% · week left \(secondaryLeft)% · \(confirmation)")
        } else {
            quotaLine = L("额度：暂时不可用", "Quota: unavailable")
        }

        var countdownLine: String?
        switch guardian {
        case .waitingQuota:
            countdownLine = L("恢复倒计时：\(shortTitle)", "Reset in: \(shortTitle)")
        case .idle where quota?.canAutoResume != true:
            countdownLine = L("恢复倒计时：\(shortTitle)", "Reset in: \(shortTitle)")
        default:
            break
        }

        var tooltipLines = ["CodexReset", stateText]
        if let countdownLine {
            tooltipLines.append(countdownLine)
        }
        tooltipLines.append(quotaLine)
        tooltipLines.append(L("已选任务：\(selectedCount) 个", "Selected tasks: \(selectedCount)"))
        let tooltip = tooltipLines.joined(separator: "\n")
        let accessibilityState = [stateText, countdownLine]
            .compactMap { $0 }
            .joined(separator: "。")

        // 只更新真正变化的元素：额度环绘制和菜单栏文本重排都不便宜。
        let imageKey = "\(quota?.remainingPercent ?? 0)-\(badge ?? "-")"
        if imageKey != lastMenuImageKey {
            button.image = statusImage(percent: quota?.remainingPercent ?? 0, badge: badge)
            lastMenuImageKey = imageKey
        }
        if button.title != shortTitle {
            button.title = shortTitle
        }
        let signature = [stateText, quotaLine, shortTitle, tooltip,
                         accessibilityState].joined(separator: "|")
        if signature != lastMenuSignature {
            lastMenuSignature = signature
            button.toolTip = tooltip
            button.setAccessibilityLabel(L("CodexReset 状态", "CodexReset status"))
            button.setAccessibilityValue("\(accessibilityState)。\(quotaLine)。\(L("已选任务 \(selectedCount) 个", "\(selectedCount) tasks selected"))")
            button.setAccessibilityHelp(tooltip)
        }
    }

    private func shortCountdown(until timestamp: Int?) -> String? {
        guard let timestamp else { return nil }
        let remaining = TimeInterval(timestamp) - Date().timeIntervalSince1970
        guard remaining > 0 else { return L("<1m", "<1m") }
        let minutes = max(1, Int(ceil(remaining / 60)))
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours > 0 {
            return remainder == 0 ? "\(hours)h" : "\(hours)h\(remainder)m"
        }
        return "\(minutes)m"
    }

    /// 模板图标：保留额度环作为应用状态图标，再用 SF Symbol 小徽标表达守护状态。
    /// 不使用 emoji，深色/浅色菜单栏自动反转。
    private func statusImage(percent: Int, badge badgeSymbol: String?) -> NSImage {
        let pointSize = NSSize(width: 22, height: 18)
        let image = NSImage(size: NSSize(width: 44, height: 36))
        image.lockFocus()

        let ringRect = NSRect(x: 2, y: 4, width: 28, height: 28)
        let track = NSBezierPath(ovalIn: ringRect)
        track.lineWidth = 4.5
        NSColor.black.withAlphaComponent(0.26).setStroke()
        track.stroke()

        let clamped = min(max(percent, 0), 100)
        if clamped > 0 {
            let arc = NSBezierPath()
            arc.appendArc(
                withCenter: NSPoint(x: ringRect.midX, y: ringRect.midY),
                radius: ringRect.width / 2,
                startAngle: 90,
                endAngle: 90 - 360 * (CGFloat(clamped) / 100),
                clockwise: true
            )
            arc.lineWidth = 4.5
            arc.lineCapStyle = .round
            NSColor.black.setStroke()
            arc.stroke()
        }

        if let badgeSymbol,
           let symbolImage = NSImage(systemSymbolName: badgeSymbol, accessibilityDescription: nil),
           let configured = symbolImage.withSymbolConfiguration(
               NSImage.SymbolConfiguration(pointSize: 9, weight: .bold)
           ) {
            configured.isTemplate = true
            configured.draw(in: NSRect(x: 22, y: 0, width: 20, height: 20))
        }

        image.unlockFocus()
        image.size = pointSize
        image.isTemplate = true
        return image
    }
}
