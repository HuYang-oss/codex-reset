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
    private let panelState = PanelState()
    private var panelContentInstalled = false
    private var settingsWindow: NSWindow?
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
            button.toolTip = L("Codex Rest 用量与任务状态", "Codex Rest usage and task status")
            button.setAccessibilityLabel(L("Codex Rest 状态", "Codex Rest status"))
        }

        popover = NSPopover()
        popover.contentSize = NSSize(width: PanelLayout.width, height: preferredPanelHeight())
        popover.behavior = .transient
        popover.delegate = self

        AppMainMenu.openSettingsHandler = { [weak self] in self?.showSettingsWindow() }
        AppMainMenu.focusSearchHandler = { [weak self] in
            self?.showChooserPanel()
        }
        AppMainMenu.closeWindowHandler = { [weak self] in self?.closeManagedWindow() }

        // 任何模型状态变化后合并刷新一次菜单栏，不再每秒重绘。
        model.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in self?.scheduleTitleRefresh() }
            }
            .store(in: &cancellables)

        // 面板内路由变化时只调整同一个 Popover 的尺寸和刷新策略。
        panelState.$route
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.panelRouteDidChange() }
            }
            .store(in: &cancellables)

        // 选中任务数变化时，让 Popover 高度贴合内容，避免大块空白。
        model.$selectedThreadIds
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    guard self.popover.isShown || self.testPanelWindow?.isVisible == true else { return }
                    self.updatePopoverSize()
                }
            }
            .store(in: &cancellables)

        // 倒计时按分钟显示，20 秒刷新足以保持准确，且不会造成持续 UI 唤醒。
        let timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateTitle() }
        }
        timer.tolerance = 4
        RunLoop.main.add(timer, forMode: .common)
        titleTimer = timer
        updateTitle()

        // 仅用于本机 UI 回归截图：不影响正常启动。
        if ProcessInfo.processInfo.environment["CODEXRESET_POPOVER_PICKER"] == "1" {
            panelState.showChooser()
        }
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
                self?.showChooserPanel()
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
        popover.contentSize = NSSize(width: PanelLayout.width, height: preferredPanelHeight())
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        clearInitialFocusIfOverview()
        model.setPanelVisible(true)
    }

    /// 仅用于本机 UI 截图：普通窗口承载与 Popover 相同的内容和尺寸。
    private func showTestPanelWindow() {
        if testPanelWindow == nil {
            let content = PanelSurface {
                ContentView(
                    onOpenSettings: { [weak self] in self?.showSettingsWindow() }
                )
                .environmentObject(model)
                .environmentObject(panelState)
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
            window.setContentSize(NSSize(width: PanelLayout.width, height: preferredPanelHeight()))
            window.center()
            testPanelWindow = window
        }
        testPanelWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        clearInitialFocusIfOverview()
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
        guard !panelContentInstalled else { return }
        let content = ContentView(
            onOpenSettings: { [weak self] in self?.showSettingsWindow() }
        )
        .environmentObject(model)
        .environmentObject(panelState)
        popover.contentViewController = NSHostingController(
            rootView: Self.wrapForTesting(content)
        )
        panelContentInstalled = true
    }

    /// NSPopover 关闭后仍会保留窗口。把内容换成空 NSView，确保 SwiftUI
    /// 不再观察 AppModel，也不再因后台轮询重算 body。
    private func unloadPanelContent() {
        panelContentInstalled = false
        let placeholder = NSViewController()
        placeholder.view = NSView(frame: .zero)
        popover.contentViewController = placeholder
    }

    /// ⌘F 或“编辑”：不新开窗口，直接把当前 Popover 切到选择页。
    private func showChooserPanel() {
        panelState.showChooser()
        if popover.isShown {
            panelRouteDidChange()
            NSApp.activate(ignoringOtherApps: true)
            popover.contentViewController?.view.window?.makeKey()
        } else {
            showPanel()
        }
    }

    /// 路由变化时保持同一个 Popover，只调整尺寸和刷新范围。
    private func panelRouteDidChange() {
        updatePopoverSize()
        guard popover.isShown else { return }
        model.setThreadChooserVisible(panelState.route == .chooser)
        clearInitialFocusIfOverview()
    }

    private func showPanel() {
        guard let button = statusItem.button else { return }
        ensurePanelContent()
        updatePopoverSize()
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            reportTestStatusItemFrame(button)
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        clearInitialFocusIfOverview()
    }

    /// Capture only our status item in the isolated preview bundle.
    private func reportTestStatusItemFrame(_ button: NSStatusBarButton) {
        guard Bundle.main.bundleIdentifier == "com.codexreset.ProductPreview",
              ProcessInfo.processInfo.environment["CODEXRESET_TEST_STATUS_FRAME"] == "1",
              let window = button.window,
              let menuTop = NSScreen.screens.first?.frame.maxY else { return }
        let bounds = window.convertToScreen(button.convert(button.bounds, to: nil))
        print("STATUS_ITEM_DISPLAY \(model.menuQuotaWindow.rawValue) \(button.title)")
        print("STATUS_ITEM_FRAME \(bounds.minX) \(menuTop - bounds.maxY) \(bounds.width) \(bounds.height)")
        fflush(stdout)
    }

    /// 概览页默认不抢任何按钮焦点；键盘 Tab 仍可正常进入控件。
    private func clearInitialFocusIfOverview() {
        guard panelState.route == .overview else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.popover.contentViewController?.view.window?.makeFirstResponder(nil)
            self.testPanelWindow?.makeFirstResponder(nil)
        }
    }

    private func preferredPanelHeight() -> CGFloat {
        let screen = statusItem.button?.window?.screen ?? NSScreen.main
        let available = screen?.visibleFrame.height ?? 900
        return PanelLayout.height(route: panelState.route,
                                  selectedCount: model.selectedThreadIds.count,
                                  screenHeight: available)
    }

    private func updatePopoverSize() {
        let size = NSSize(width: PanelLayout.width, height: preferredPanelHeight())
        if popover.contentSize != size {
            popover.contentSize = size
        }
        if let window = testPanelWindow, window.isVisible {
            window.setContentSize(size)
        }
    }

    func popoverDidShow(_ notification: Notification) {
        model.setPanelVisible(true)
        model.setThreadChooserVisible(panelState.route == .chooser)
        clearInitialFocusIfOverview()
    }

    func popoverDidClose(_ notification: Notification) {
        model.setPanelVisible(false)
        // 关闭后释放 SwiftUI 视图树：面板不可见时不再因模型变化重算 body。
        // 下次打开重新创建，并回到概览而不是上次的选择页。
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.popover.isShown else { return }
            self.panelState.showOverview()
            self.unloadPanelContent()
        }
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPanel()
        }
    }

    private func closeManagedWindow() {
        if let settingsWindow, settingsWindow.isKeyWindow {
            settingsWindow.performClose(nil)
            return
        }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        settingsWindow?.performClose(nil)
    }

    // MARK: - Settings

    private func showSettingsWindow() {
        if settingsWindow == nil {
            let hosting = NSHostingController(
                rootView: Self.wrapForTesting(SettingsPanelView().environmentObject(model))
            )
            hosting.sizingOptions = []
            let win = NSWindow(contentViewController: hosting)
            win.title = L("Codex Rest 设置", "Codex Rest Settings")
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.contentMinSize = RestDesign.settingsMinimum
            let available = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size
            var preferred = RestDesign.settingsDefault
            if Bundle.main.bundleIdentifier == "com.codexreset.ProductPreview" {
                switch ProcessInfo.processInfo.environment["CODEXRESET_TEST_SETTINGS_SIZE"] {
                case "minimum": preferred = RestDesign.settingsMinimum
                case "large": preferred = NSSize(width: 830, height: 555)
                default: break
                }
            }
            let visibleHeight = available.map { max(0, $0.height - 44) } ?? preferred.height
            win.setContentSize(NSSize(width: min(preferred.width, available?.width ?? preferred.width),
                                      height: min(preferred.height, visibleHeight)))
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
        settingsWindow?.title = L("Codex Rest 设置", "Codex Rest Settings")
        guard let button = statusItem.button else { return }
        let quota = model.quotaStatus
        let selectedCount = model.selectedThreadIds.count
        let guardian = model.guardianStatus
        let percent = model.menuQuotaWindow.remainingPercent(in: quota?.main)
        let percentText = percent.map { "\($0)%" }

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
                let reset = quota.isLimited ? quota.blockingResetAt ?? quota.main.primary?.resetsAt : nil
                stateText = selectedCount == 0
                    ? L("额度不可用，尚未选择任务", "Quota unavailable; no watched tasks")
                    : L("额度不可用", "Quota unavailable")
                badge = "hourglass"
                shortTitle = shortCountdown(until: reset) ?? percentText ?? "—"
            } else {
                stateText = L("待命", "Standby")
                shortTitle = percentText ?? "—"
            }
        case .waitingQuota(_, let resetsAt):
            let reset = resetsAt ?? quota?.blockingResetAt ?? quota?.main.primary?.resetsAt
            stateText = L("等待额度恢复", "Waiting for quota")
            badge = "hourglass"
            shortTitle = shortCountdown(until: reset) ?? L("等待", "Wait")
        case .watching:
            stateText = L("正在守护任务", "Guarding tasks")
            badge = "eye"
            shortTitle = percentText ?? "—"
        case .running:
            stateText = L("正在恢复或执行", "Recovering or running")
            badge = "bolt.fill"
            shortTitle = percentText ?? L("执行中", "Running")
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

        let primaryLeft = MenuQuotaWindow.fiveHours.remainingPercent(in: quota?.main).map { "\($0)%" } ?? "—"
        let secondaryLeft = MenuQuotaWindow.weekly.remainingPercent(in: quota?.main).map { "\($0)%" } ?? "—"
        let connectionUnavailable: Bool
        switch guardian {
        case .connecting, .disconnected:
            connectionUnavailable = true
        default:
            connectionUnavailable = false
        }
        let quotaLine: String
        if let quota {
            let confirmation: String
            if quota.isLimited {
                confirmation = L("额度受限", "Quota limited")
            } else if quota.canAutoResume {
                confirmation = L("额度可用", "Quota available")
            } else {
                confirmation = L("额度待确认", "Quota unconfirmed")
            }
            quotaLine = connectionUnavailable
                ? L("额度：上次读取结果（5小时剩余 \(primaryLeft) · 每周剩余 \(secondaryLeft)）",
                    "Quota: last known values (5h left \(primaryLeft), week left \(secondaryLeft))")
                : L("5小时剩余 \(primaryLeft) · 每周剩余 \(secondaryLeft) · \(confirmation)",
                    "5h left \(primaryLeft) · week left \(secondaryLeft) · \(confirmation)")
        } else {
            quotaLine = L("额度：暂时不可用", "Quota: unavailable")
        }

        var countdownLine: String?
        switch guardian {
        case .waitingQuota(_, let resetAt):
            if let countdown = shortCountdown(until: resetAt) {
                countdownLine = L("恢复倒计时：\(countdown)", "Reset in: \(countdown)")
            }
        case .idle where quota?.isLimited == true:
            if let countdown = shortCountdown(until: quota?.blockingResetAt ?? quota?.main.primary?.resetsAt) {
                countdownLine = L("恢复倒计时：\(countdown)", "Reset in: \(countdown)")
            }
        default:
            break
        }

        var tooltipLines = ["Codex Rest", stateText]
        if let countdownLine {
            tooltipLines.append(countdownLine)
        }
        tooltipLines.append(quotaLine)
        let windowLabel = model.menuQuotaWindow.title
        let windowLine = L("菜单栏额度：\(windowLabel)", "Menu bar quota: \(windowLabel)")
        tooltipLines.append(windowLine)
        tooltipLines.append(L("已选任务：\(selectedCount) 个", "Selected tasks: \(selectedCount)"))
        let tooltip = tooltipLines.joined(separator: "\n")
        let accessibilityState = [stateText, countdownLine, windowLine]
            .compactMap { $0 }
            .joined(separator: "。")

        // 只更新真正变化的元素：额度环绘制和菜单栏文本重排都不便宜。
        let imageKey = "\(percentText ?? "-")-\(badge ?? "-")"
        if imageKey != lastMenuImageKey {
            button.image = statusImage(percent: percent, badge: badge)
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
            button.setAccessibilityLabel(L("Codex Rest 状态", "Codex Rest status"))
            button.setAccessibilityValue("\(accessibilityState)。\(quotaLine)。\(L("已选任务 \(selectedCount) 个", "\(selectedCount) tasks selected"))")
            button.setAccessibilityHelp(tooltip)
        }
    }

    private func shortCountdown(until timestamp: Int?) -> String? {
        guard let timestamp else { return nil }
        let remaining = TimeInterval(timestamp) - Date().timeIntervalSince1970
        guard remaining > 0 else { return nil }
        let minutes = max(1, Int(ceil(remaining / 60)))
        if minutes >= 1440 {
            let days = Int(ceil(Double(minutes) / 1440))
            return L("\(days)天", "\(days)d")
        }
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours > 0 {
            if remainder == 0 { return L("\(hours)小时", "\(hours)h") }
            return L("\(hours)时\(remainder)分", "\(hours)h \(remainder)m")
        }
        return L("\(minutes)分钟", "\(minutes)m")
    }

    /// 模板图标：保留额度环作为应用状态图标，再用 SF Symbol 小徽标表达守护状态。
    /// 不使用 emoji，深色/浅色菜单栏自动反转。
    private func statusImage(percent: Int?, badge badgeSymbol: String?) -> NSImage {
        let pointSize = NSSize(width: 22, height: 18)
        let image = NSImage(size: NSSize(width: 44, height: 36))
        image.lockFocus()

        let ringRect = NSRect(x: 2, y: 4, width: 28, height: 28)
        let track = NSBezierPath(ovalIn: ringRect)
        track.lineWidth = 4.5
        if percent == nil {
            track.setLineDash([3, 4], count: 2, phase: 0)
        }
        NSColor.black.withAlphaComponent(percent == nil ? 0.48 : 0.26).setStroke()
        track.stroke()

        if let percent, percent > 0 {
            let arc = NSBezierPath()
            arc.appendArc(
                withCenter: NSPoint(x: ringRect.midX, y: ringRect.midY),
                radius: ringRect.width / 2,
                startAngle: 90,
                endAngle: 90 - 360 * (CGFloat(percent) / 100),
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
