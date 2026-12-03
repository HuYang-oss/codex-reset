import SwiftUI
import AppKit

/// 菜单栏主面板：一行状态、一条紧凑额度、已选任务和固定底栏。
/// 选择对话在同一 Popover 内完成，不再关闭面板另开窗口。
struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var panelState: PanelState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }

    private let onOpenSettings: (() -> Void)?
    @State private var showingSendPromptConfirmation = false

    init(onOpenSettings: (() -> Void)? = nil) {
        self.onOpenSettings = onOpenSettings
    }

    var body: some View {
        Group {
            switch panelState.route {
            case .overview:
                overview
                    .transition(.opacity)
            case .chooser:
                ThreadPickerView(onDone: { panelState.showOverview() })
                    .transition(.opacity)
            }
        }
        .frame(width: PanelLayout.width)
        .frame(maxHeight: .infinity)
        .animation(reduceMotion ? nil : Motion.state(reduceMotion: false), value: panelState.route)
        .confirmationDialog(
            L("发送自定义指令？", "Send custom prompt?"),
            isPresented: $showingSendPromptConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("发送给 \(selectedItems.count) 个对话",
                     "Send to \(selectedItems.count) chats")) {
                Task { @MainActor in await model.manualSendPrompt() }
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(sendPromptConfirmationMessage)
        }
    }

    // MARK: - Overview

    private var overview: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: RestDesign.section) {
                    statusHeader
                    quotaStrip
                    if hasSelection {
                        tasksSection
                    }
                }
                .padding(.horizontal, RestDesign.inset)
                .padding(.vertical, 12)
            }
            footer
        }
    }

    // MARK: - Status

    private var statusHeader: some View {
        HStack(alignment: .center, spacing: RestDesign.gap) {
            Image(systemName: statusSymbol)
                .font(RestDesign.symbol)
                .foregroundStyle(palette.statusColor(for: guardian.tone))
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(heroTitle)
                    .font(RestDesign.heading)
                Text(heroDetail)
                    .font(RestDesign.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if isBusy {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel(Text(L("正在恢复", "Recovering")))
            }
        }
        .help(statusHelp)
    }

    private var guardian: GuardianStatus { model.guardianStatus }

    private var statusSymbol: String {
        switch guardian {
        case .connecting: return "ellipsis.circle"
        case .disconnected: return "wifi.slash"
        case .idle:
            guard hasSelection else { return "circle.dashed" }
            return model.quotaStatus?.canAutoResume == true ? "checkmark.circle" : "questionmark.circle"
        case .waitingQuota: return "hourglass"
        case .watching: return "eye"
        case .running: return "bolt.fill"
        case .needsAttention: return "exclamationmark.triangle.fill"
        case .stopped: return "pause.fill"
        }
    }

    private var heroTitle: String {
        switch guardian {
        case .connecting:
            return L("正在连接 Codex", "Connecting to Codex")
        case .disconnected:
            return L("Codex 未连接", "Codex is offline")
        case .idle:
            if !hasSelection {
                return model.quotaStatus?.canAutoResume == false
                    ? L("额度受限", "Quota limited")
                    : L("尚未选择任务", "No tasks selected")
            }
            return model.quotaStatus?.canAutoResume == true
                ? L("准备就绪", "Ready")
                : L("等待确认额度", "Waiting to confirm quota")
        case .waitingQuota:
            return L("等待额度恢复", "Waiting for quota")
        case .watching(let count):
            return L("正在守护 \(count) 个任务", count == 1 ? "Watching 1 task" : "Watching \(count) tasks")
        case .running(let count):
            return L("\(count) 个任务运行中", count == 1 ? "1 task running" : "\(count) tasks running")
        case .needsAttention(let count):
            return L("\(count) 个任务需要处理", count == 1 ? "1 task needs attention" : "\(count) tasks need attention")
        case .stopped:
            return L("自动续跑已停止", "Auto-continue stopped")
        }
    }

    private var heroDetail: String {
        switch guardian {
        case .connecting:
            return L("正在启动本地 app-server", "Starting the local app-server")
        case .disconnected:
            return L("恢复连接后会自动重试", "The connection retries automatically")
        case .idle:
            if !hasSelection {
                return L("选择需要持续跟进的 Codex 对话", "Choose the Codex chats you want to watch")
            }
            if model.quotaStatus?.canAutoResume == true {
                return L("额度可用", "Quota available")
            }
            return model.autoContinue
                ? L("额度确认后才会续跑", "Recovery starts after quota is confirmed")
                : L("自动续跑已关闭", "Auto-continue is off")
        case .waitingQuota(let count, _):
            if model.autoContinue {
                return L("\(count) 个任务将在额度恢复后自动续跑",
                         count == 1 ? "1 task will resume when quota returns" : "\(count) tasks will resume when quota returns")
            }
            return L("\(count) 个任务等待 · 自动续跑已关闭",
                     count == 1 ? "1 task waiting · Auto-continue is off" : "\(count) tasks waiting · Auto-continue is off")
        case .watching:
            return L("优先等待 Codex 原生续跑", "Waiting for Codex to resume natively")
        case .running:
            return L("正在监测任务进度", "Monitoring task progress")
        case .needsAttention:
            return L("打开 Codex 查看并处理", "Open Codex to review and resolve")
        case .stopped:
            return L("Codex 中运行的任务不会被中断", "A running Codex task is not interrupted")
        }
    }

    private var statusHelp: String {
        if case .disconnected = guardian, let error = model.lastError, !error.isEmpty {
            return error
        }
        return "\(heroTitle)\n\(heroDetail)"
    }

    // MARK: - Quota

    private var quotaStrip: some View {
        VStack(alignment: .leading, spacing: RestDesign.gap) {
            HStack {
                Text(L("剩余额度", "Quota remaining"))
                    .font(RestDesign.sectionTitle)
                Spacer()
                if model.rateLimits != nil, case .disconnected = guardian {
                    Text(L("上次读取", "Last known"))
                        .font(RestDesign.detail)
                        .foregroundStyle(.secondary)
                }
            }
            if let limits = model.rateLimits {
                HStack(alignment: .top, spacing: RestDesign.section) {
                    quotaMetric(title: L("5 小时", "5 hours"), window: MenuQuotaWindow.fiveHours.window(in: limits.rateLimits))
                    quotaMetric(title: L("每周", "Week"), window: MenuQuotaWindow.weekly.window(in: limits.rateLimits))
                }
            } else {
                HStack(spacing: RestDesign.gap) {
                    if case .connecting = guardian {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                    }
                    Text(quotaUnavailableText)
                        .font(RestDesign.detail)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var quotaUnavailableText: String {
        switch guardian {
        case .connecting: return L("等待连接…", "Waiting for connection…")
        case .disconnected: return L("重新连接后更新", "Updates after reconnecting")
        default:
            return model.lastError == nil
                ? L("正在读取…", "Reading…")
                : L("暂时无法读取额度", "Quota currently unavailable")
        }
    }

    private func quotaMetric(title: String, window: RateLimitWindow?) -> some View {
        let remaining = window?.displayRemainingPercent
        return VStack(alignment: .leading, spacing: RestDesign.tight) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(RestDesign.detail)
                    .foregroundStyle(.secondary)
                Spacer(minLength: RestDesign.tight)
                Text(remaining.map { "\($0)%" } ?? "—")
                    .font(RestDesign.number)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : Motion.state(reduceMotion: false),
                               value: remaining)
            }
            quotaBar(remaining: remaining ?? 0)
            Text(remaining == nil ? L("暂无数据", "Unavailable") : resetDescription(window?.resetsAt))
                .font(RestDesign.detail)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(quotaHelp(title: title, remaining: remaining, window: window))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(L("\(title)额度剩余", "\(title) quota remaining")))
        .accessibilityValue(Text(remaining.map { "\($0)%，\(resetDescription(window?.resetsAt))" }
                                 ?? L("未知", "Unknown")))
    }

    private func quotaBar(remaining: Int) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(palette.quotaBarColor(remaining: remaining))
                    .frame(width: max(0, min(geo.size.width,
                                               geo.size.width * CGFloat(remaining) / 100)))
            }
        }
        .frame(height: 2.5)
        .accessibilityHidden(true)
    }

    private func quotaHelp(title: String, remaining: Int?, window: RateLimitWindow?) -> String {
        let value = remaining.map { "\($0)%" } ?? L("未知", "Unknown")
        return "\(title) · \(value) · \(resetDescription(window?.resetsAt))"
    }

    private func resetDescription(_ timestamp: Int?) -> String {
        guard let timestamp else { return L("重置时间未知", "Reset time unknown") }
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        guard date > .now else { return L("等待额度更新", "Awaiting quota update") }
        let locale: Locale
        switch LanguageSetting.current {
        case .zh: locale = Locale(identifier: "zh_Hans")
        case .en: locale = Locale(identifier: "en_US")
        case .system: locale = .current
        }
        let time = date.formatted(.dateTime.hour().minute().locale(locale))
        let day = date.formatted(.dateTime.month(.abbreviated).day().locale(locale))
        if Calendar.current.isDateInToday(date) {
            return L("重置于 \(time)", "Resets \(time)")
        }
        return L("\(day) \(time) 重置", "Resets \(day) \(time)")
    }

    // MARK: - Tasks

    private var tasksSection: some View {
        VStack(alignment: .leading, spacing: RestDesign.tight) {
            HStack(spacing: RestDesign.gap) {
                Text(L("守护任务", "Watched chats"))
                    .font(RestDesign.sectionTitle)
                Text("\(selectedThreadIdsCount)")
                    .font(RestDesign.detail.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("选择对话…", "Choose Chats…")) {
                    panelState.showChooser()
                }
                .controlSize(.small)
                .accessibilityHint(Text(L("选择要守护的对话", "Choose which chats to watch")))
            }

            if selectedItems.isEmpty {
                Text(L("暂时无法显示所选对话", "Selected chats are currently unavailable"))
                    .font(RestDesign.detail)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, RestDesign.gap)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(selectedItems.enumerated()),
                            id: \.element.thread.threadId) { index, item in
                        if index > 0 { Divider().padding(.leading, 24) }
                        OverviewTaskRow(
                            thread: item.thread,
                            presentation: item.presentation,
                            palette: palette,
                            onOpen: { model.openInCodex(threadId: item.thread.threadId) },
                            onStopWatching: { model.selectedThreadIds.remove(item.thread.threadId) }
                        )
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: RestDesign.gap) {
            if let onOpenSettings {
                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(RestDesign.symbol)
                        .frame(width: RestDesign.control, height: RestDesign.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(L("设置", "Settings")))
                .help(L("设置（⌘,）", "Settings (⌘,)"))
            }
            Menu {
                if hasSelection && !isBusy {
                    Button {
                        showingSendPromptConfirmation = true
                    } label: {
                        Label(L("发送自定义指令…", "Send Custom Prompt…"), systemImage: "paperplane")
                    }
                    .disabled(selectedItems.isEmpty || commandIsEmpty)
                }
                if hasSelection && !isBusy { Divider() }
                Button { model.quit() } label: {
                    Label(L("退出 Codex Rest", "Quit Codex Rest"), systemImage: "power")
                }
                .keyboardShortcut("q", modifiers: .command)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(RestDesign.symbol)
                    .frame(width: RestDesign.control, height: RestDesign.control)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(Text(L("更多操作", "More actions")))
            .help(L("更多操作", "More actions"))

            if hasSelection {
                Toggle(L("自动续跑", "Auto-continue"), isOn: $model.autoContinue)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(RestDesign.detail)
                    .fixedSize()
                    .help(autoContinueHelp)
            }
            Spacer(minLength: RestDesign.tight)
            if isBusy {
                Button(L("停止续跑", "Stop Recovery"), action: model.stopAutomation)
                    .help(L("停止自动续跑；Codex 中已经运行的任务会继续", "Stops auto-continue; tasks already running in Codex continue"))
            } else {
                Button(primaryTitle, action: primaryAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(primaryDisabled)
                    .accessibilityHint(Text(primaryHint))
                    .help(primaryHint)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, RestDesign.inset)
        .padding(.vertical, 9)
        .background(alignment: .top) { Divider() }
    }

    private var autoContinueHelp: String {
        if !hasSelection { return L("尚未选择任务", "No tasks selected") }
        return model.autoContinue
            ? L("已开启 · 已选 \(selectedThreadIdsCount) 个", "On · \(selectedThreadIdsCount) selected")
            : L("已关闭 · 可手动恢复", "Off · manual recovery available")
    }

    // MARK: - Primary action

    private var primaryTitle: String {
        if isBusy { return L("正在恢复…", "Recovering…") }
        if !hasSelection { return L("选择对话…", "Choose Chats…") }
        if selectedItems.isEmpty { return L("正在读取…", "Loading…") }
        switch guardian {
        case .connecting: return L("正在连接…", "Connecting…")
        case .disconnected: return L("等待重新连接", "Waiting to reconnect")
        default: break
        }
        if model.quotaStatus?.canAutoResume != true {
            return model.quotaStatus?.isLimited == true
                ? L("等待额度恢复", "Waiting for quota")
                : L("等待确认额度", "Confirming quota")
        }
        if selectedOrdinaryCount > 0 && commandIsEmpty {
            return L("请先填写指令", "Enter a prompt first")
        }
        return L("恢复所选", "Recover Selected")
    }

    private var primaryHint: String {
        if !hasSelection {
            return L("在同一面板中选择要守护的对话", "Choose chats in this panel")
        }
        if selectedItems.isEmpty {
            return L("正在读取已选对话", "Reading the selected chats")
        }
        switch guardian {
        case .connecting:
            return L("连接恢复后可操作", "Available after reconnecting")
        case .disconnected:
            return L("连接恢复后可操作", "Available after reconnecting")
        default:
            break
        }
        if model.quotaStatus?.canAutoResume != true {
            return L("额度尚未恢复；恢复后可再试", "Quota is not available yet")
        }
        if selectedOrdinaryCount > 0 && commandIsEmpty {
            return L("设置中的自定义指令为空，普通对话无法恢复",
                     "The custom prompt is empty; ordinary chats cannot recover")
        }
        return L("Goal 对话恢复 Goal；没有 Goal 的对话发送自定义指令",
                 "Goal chats restore their Goal; chats without a Goal use the custom prompt")
    }

    private var primaryDisabled: Bool {
        if isBusy { return true }
        if !hasSelection { return false }
        if selectedItems.isEmpty { return true }
        if case .connecting = guardian { return true }
        if case .disconnected = guardian { return true }
        if model.quotaStatus?.canAutoResume != true { return true }
        if selectedOrdinaryCount > 0 && commandIsEmpty { return true }
        return false
    }

    private func primaryAction() {
        if !hasSelection {
            panelState.showChooser()
            return
        }
        guard !primaryDisabled else { return }
        Task { @MainActor in await model.manualContinue() }
    }

    // MARK: - Derived state

    private var selectedThreadIdsCount: Int { model.selectedThreadIds.count }
    private var hasSelection: Bool { selectedThreadIdsCount > 0 }

    private var selectedItems: [(thread: PausedThread, presentation: TaskPresentation)] {
        model.selectedTaskPresentations
    }

    private var selectedGoalCount: Int {
        selectedItems.filter { model.goalStatuses[$0.thread.threadId] != nil }.count
    }

    private var selectedOrdinaryCount: Int {
        selectedItems.count - selectedGoalCount
    }

    private var commandIsEmpty: Bool {
        model.continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isBusy: Bool {
        model.isWorking || model.isAutomating
    }

    private var sendPromptConfirmationMessage: String {
        let goals = selectedGoalCount
        if goals > 0 {
            return L("将当前指令作为新的用户消息发送给所有已选对话；其中 \(goals) 个 Goal 对话也会收到这条新 Prompt。",
                     "The custom prompt will be sent to every selected chat, including \(goals) Goal chats.")
        }
        return L("将当前指令作为新的用户消息发送给所有已选对话。",
                 "The custom prompt will be sent to every selected chat.")
    }
}

// MARK: - Task row

private struct OverviewTaskRow: View {
    let thread: PausedThread
    let presentation: TaskPresentation
    let palette: AppPalette
    let onOpen: () -> Void
    let onStopWatching: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            Image(systemName: icon)
                .font(RestDesign.symbol)
                .foregroundStyle(palette.statusColor(for: presentation.tone))
                .frame(width: 16)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(thread.title.isEmpty ? L("未命名对话", "Untitled chat") : thread.title)
                    .font(RestDesign.rowTitle)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    Text(presentation.label)
                        .font(RestDesign.detail)
                        .foregroundStyle(statusTextColor)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Text("·")
                        .font(RestDesign.detail)
                        .foregroundStyle(.tertiary)
                    Text(ThreadDisplay.projectName(thread.cwd))
                        .font(RestDesign.detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 3)

            Menu {
                Button(action: onOpen) {
                    Label(L("在 Codex 中打开", "Open in Codex"), systemImage: "arrow.up.forward.app")
                }
                Button(action: onStopWatching) {
                    Label(L("取消守护", "Stop watching"), systemImage: "minus.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(RestDesign.symbol)
                    .frame(width: RestDesign.control, height: RestDesign.control)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .opacity(hovering ? 1 : 0.58)
            .animation(Motion.feedback(reduceMotion: reduceMotion), value: hovering)
            .accessibilityLabel(Text(L("对话操作", "Chat actions")))
            .help(L("在 Codex 中打开或取消守护", "Open in Codex or stop watching"))
        }
        .padding(.vertical, RestDesign.tight)
        .frame(minHeight: RestDesign.taskRow)
        .contentShape(Rectangle())
        .background(hovering ? Color.primary.opacity(0.035) : Color.clear)
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: onOpen)
        .help(taskHelp)
    }

    private var statusTextColor: Color {
        switch presentation.tone {
        case .warning: return palette.warningText
        case .failure: return palette.dangerText
        case .active: return palette.accent
        default: return .secondary
        }
    }

    private var icon: String {
        switch presentation.tone {
        case .neutral: return "bubble.left"
        case .waiting: return "hourglass"
        case .active: return "bolt.fill"
        case .success: return "checkmark"
        case .warning: return "exclamationmark"
        case .failure: return "xmark"
        }
    }

    private var taskHelp: String {
        let path = thread.cwd.isEmpty ? L("未分类", "Uncategorized") : thread.cwd
        return "\(thread.title)\n\(presentation.label) · \(presentation.detail)\n\(path)\n\n\(L("双击在 Codex 中打开", "Double-click to open in Codex"))"
    }
}
