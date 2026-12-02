import SwiftUI
import AppKit

private struct GuardianSummary {
    let title: String
    let detail: String
    let symbol: String
    let tone: TaskTone
}

private struct SelectedTaskItem: Identifiable {
    let thread: PausedThread
    let presentation: TaskPresentation
    var id: String { thread.threadId }
}

private struct ProjectGroup: Identifiable {
    let id: String
    let name: String
    let cwd: String
    let threads: [PausedThread]
}

private enum TaskRowRole {
    case selected
    case paused
    case other
}

/// 主面板：额度、守护状态、已选任务、异常提示和操作。
/// 长时间内容只在一个 ScrollView 内滚动，底部操作区始终可见。
struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }

    private let onOpenSettings: (() -> Void)?
    @ObservedObject private var commands: PanelCommandCenter

    @AppStorage("showAllThreads") private var showAllThreads = true

    @State private var selectedTab = 0
    @State private var searchText = ""
    @State private var allExpanded = false
    @State private var commandExpanded: Bool
    @State private var commandEditorHeight: CGFloat = 88
    @State private var commandFocusRequest = 0
    @State private var dismissedAttentionSignature: String?
    @State private var showingSendPromptConfirmation = false

    @FocusState private var searchFocused: Bool
    @FocusState private var focusedTaskId: String?
    @FocusState private var focusedHeading: String?
    @FocusState private var commandDisclosureFocused: Bool

    init(onOpenSettings: (() -> Void)? = nil,
         commands: PanelCommandCenter = PanelCommandCenter()) {
        self.onOpenSettings = onOpenSettings
        _commands = ObservedObject(wrappedValue: commands)
        _commandExpanded = State(
            initialValue: ProcessInfo.processInfo.environment["CODEXRESET_EXPAND_COMMAND"] == "1"
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            divider

            attentionBanner

            usageSection
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            divider
            tabPicker
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            if selectedTab == 0 {
                searchField
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }

            divider
            tabContent

            divider
            actionFooter
        }
        .frame(width: 380)
        .frame(maxHeight: .infinity)
        // 不铺自定义背景：生产 NSPopover 使用系统 Liquid Glass 材质。
        .onAppear {
            model.refreshAllThreads()
            if commandExpanded {
                commandFocusRequest += 1
            }
        }
        .onChange(of: commands.searchFocusToken) { _ in
            focusSearch()
        }
        .onChange(of: attentionSignature) { signature in
            if signature.isEmpty {
                dismissedAttentionSignature = nil
            }
        }
        .alert(
            L("删除失败", "Delete failed"),
            isPresented: Binding(
                get: { model.deletionError != nil },
                set: { if !$0 { model.deletionError = nil } }
            )
        ) {
            Button(L("好", "OK"), role: .cancel) { model.deletionError = nil }
        } message: {
            Text(model.deletionError ?? "")
        }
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

    private var divider: some View {
        Divider().overlay(palette.divider)
    }

    // MARK: - Header

    private var header: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let summary = guardianSummary(now: context.date)
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: summary.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.statusColor(for: summary.tone))
                    .frame(width: 18, height: 20)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    CrossfadeText(
                        text: summary.title,
                        font: .system(size: 15, weight: .semibold),
                        reduceMotion: reduceMotion
                    )
                    .lineLimit(2)

                    Text(summary.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text("\(summary.title)，\(summary.detail)"))

                Spacer(minLength: 6)

                Button {
                    onOpenSettings?()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(L("设置", "Settings"))
                .accessibilityLabel(Text(L("设置", "Settings")))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)
        }
    }

    private func guardianSummary(now: Date) -> GuardianSummary {
        switch model.guardianStatus {
        case .connecting:
            return GuardianSummary(
                title: L("正在连接 Codex…", "Connecting to Codex…"),
                detail: L("正在准备读取额度和守护任务", "Preparing quota and task monitoring"),
                symbol: "ellipsis.circle",
                tone: .neutral
            )
        case .disconnected:
            return GuardianSummary(
                title: L("未连接，当前无法守护", "Disconnected; not guarding"),
                detail: L("正在尝试恢复连接，额度恢复后会自动继续", "Trying to reconnect; guarding resumes automatically"),
                symbol: "wifi.slash",
                tone: .failure
            )
        case .idle:
            let count = selectedItems.count
            if let quota = model.quotaStatus, !quota.canAutoResume {
                let reset = quota.blockingResetAt ?? quota.main.primary?.resetsAt
                let countdown = countdownString(until: reset, now: now)
                let detail = count == 0
                    ? (countdown.map { L("预计 \($0)后恢复 · 尚未选择守护任务", "Expected in \($0) · no tasks watched") }
                        ?? L("额度受限 · 尚未选择守护任务", "Quota limited · no tasks watched"))
                    : (countdown.map { L("预计 \($0)后恢复 · 已选 \(count) 个任务", "Expected in \($0) · \(count) tasks selected") }
                        ?? L("额度受限 · 已选 \(count) 个任务", "Quota limited · \(count) tasks selected"))
                return GuardianSummary(
                    title: L("额度受限，等待恢复", "Quota limited"),
                    detail: detail,
                    symbol: "hourglass",
                    tone: .waiting
                )
            }
            return GuardianSummary(
                title: L("待命", "Standby"),
                detail: count == 0
                    ? L("选择任务后才会自动续跑", "Select a task to start guarding")
                    : L("已选 \(count) 个任务，当前没有等待额度的对话", "\(count) tasks selected; none waiting for quota"),
                symbol: "shield",
                tone: .neutral
            )
        case .waitingQuota(let count, let resetsAt):
            let window = resetsAt ?? model.quotaStatus?.blockingResetAt ?? model.quotaStatus?.main.primary?.resetsAt
            let countdown = countdownString(until: window, now: now)
            let detail = countdown == nil
                ? L("等待新的额度窗口 · \(count) 个任务", "Waiting for a new quota window · \(count) tasks")
                : L("预计 \(countdown!)后恢复 · \(count) 个任务", "Expected in \(countdown!) · \(count) tasks")
            return GuardianSummary(
                title: L("等待额度恢复", "Waiting for quota"),
                detail: detail,
                symbol: "hourglass",
                tone: .waiting
            )
        case .watching(let count):
            let states = selectedItems.map { $0.presentation.state }
            if states.contains(where: { if case .confirmingQuota = $0 { return true }; return false }) {
                return GuardianSummary(
                    title: L("正在确认额度", "Confirming quota"),
                    detail: L("完成第二次确认后开始恢复 · \(count) 个任务", "Recovery starts after the second check · \(count) tasks"),
                    symbol: "checkmark.shield",
                    tone: .waiting
                )
            }
            if states.contains(where: { if case .observingNative = $0 { return true }; return false }) {
                return GuardianSummary(
                    title: L("正在观察 Codex 恢复", "Watching Codex recover"),
                    detail: L("优先让 Codex 自行继续 · \(count) 个任务", "Letting Codex continue first · \(count) tasks"),
                    symbol: "eye",
                    tone: .waiting
                )
            }
            if states.contains(where: { if case .goalActivated = $0 { return true }; return false }) {
                return GuardianSummary(
                    title: L("正在等待 Codex 继续", "Waiting for Codex"),
                    detail: L("Goal 已恢复，等待 Codex 启动续跑 · \(count) 个任务", "Goal restored; waiting for Codex to continue · \(count) tasks"),
                    symbol: "arrow.triangle.2.circlepath",
                    tone: .waiting
                )
            }
            return GuardianSummary(
                title: L("正在守护 \(count) 个任务", "Guarding \(count) tasks"),
                detail: L("等待额度或 Codex 状态变化", "Waiting for quota or Codex state changes"),
                symbol: "shield.lefthalf.filled",
                tone: .waiting
            )
        case .running(let count):
            return GuardianSummary(
                title: L("正在恢复或执行", "Recovering or running"),
                detail: L("\(count) 个任务正在处理中，不会重复发送", "\(count) tasks in progress; no duplicate sends"),
                symbol: "bolt.horizontal.circle",
                tone: .active
            )
        case .needsAttention(let count):
            let blockedOnly = attentionItems.count == count && !attentionItems.isEmpty &&
                attentionItems.allSatisfy { isBlockedState($0.presentation.state) }
            if blockedOnly {
                return GuardianSummary(
                    title: L("\(count) 个任务正在等待条件", "\(count) tasks are waiting for conditions"),
                    detail: L("草稿、锁屏、权限或其他占用解除后会自动重试", "Retries automatically after a draft, lock, permission, or other holder clears"),
                    symbol: "clock",
                    tone: .warning
                )
            }
            return GuardianSummary(
                title: L("\(count) 个任务需要处理", "\(count) tasks need attention"),
                detail: L("查看下方提示，或打开 Codex 处理", "See the notice below, or open Codex"),
                symbol: "exclamationmark.triangle",
                tone: .warning
            )
        case .stopped(let count):
            return GuardianSummary(
                title: L("已停止自动续跑", "Auto-continue stopped"),
                detail: L("\(count) 个任务 · Codex 中已运行的任务不会中断", "\(count) tasks · running Codex work is not interrupted"),
                symbol: "pause.circle",
                tone: .neutral
            )
        }
    }

    private func countdownString(until timestamp: Int?, now: Date) -> String? {
        guard let timestamp else { return nil }
        let remaining = TimeInterval(timestamp) - now.timeIntervalSince1970
        guard remaining > 0 else { return L("不到 1 分钟", "less than a minute") }
        let minutes = max(1, Int(ceil(remaining / 60)))
        let hours = minutes / 60
        let remainder = minutes % 60
        if hours > 0 {
            return L("\(hours) 小时 \(remainder) 分", "\(hours)h \(remainder)m")
        }
        return L("\(minutes) 分钟", "\(minutes)m")
    }

    // MARK: - Attention banner

    private var attentionItems: [SelectedTaskItem] {
        selectedItems.filter { $0.presentation.state.needsAttention }
    }

    private var attentionSignature: String {
        attentionItems.map { "\($0.id):\($0.presentation.label):\($0.presentation.detail)" }
            .joined(separator: "|")
    }

    private func isBlockedState(_ state: TaskDisplayState) -> Bool {
        if case .blocked = state { return true }
        return false
    }

    private func attentionTitle(blocked: Int, needsManual: Int) -> String {
        if needsManual == 0 {
            return L("\(blocked) 个任务正在等待条件", "\(blocked) tasks are waiting for conditions")
        }
        if blocked == 0 {
            return L("\(needsManual) 个任务需要处理", "\(needsManual) tasks need attention")
        }
        return L("\(blocked + needsManual) 个任务需要关注",
                 "\(blocked + needsManual) tasks need attention")
    }

    private var attentionBlockedCount: Int {
        attentionItems.filter { isBlockedState($0.presentation.state) }.count
    }

    @ViewBuilder
    private var attentionBanner: some View {
        if !attentionItems.isEmpty, dismissedAttentionSignature != attentionSignature {
            let first = attentionItems.first {
                !isBlockedState($0.presentation.state)
            } ?? attentionItems[0]
            let title = attentionTitle(blocked: attentionBlockedCount,
                                       needsManual: attentionItems.count - attentionBlockedCount)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.warningText)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(attentionItems.count == 1
                         ? first.presentation.detail
                         : L("\(first.presentation.detail) 等", "\(first.presentation.detail), and more"))
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L("在 Codex 中打开", "Open in Codex")) {
                        model.openInCodex(threadId: first.thread.threadId)
                    }
                    .font(.system(size: 13))
                    .buttonStyle(.borderless)
                    .frame(minHeight: 24)
                    .accessibilityHint(Text(L("打开受影响的任务", "Open the affected task")))
                }

                Spacer(minLength: 4)

                Button {
                    dismissedAttentionSignature = attentionSignature
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(L("关闭提示", "Dismiss notice")))
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.warningBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.warningBorder, lineWidth: 1)
                    )
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
            .transition(.opacity)
            .animation(Motion.state(reduceMotion: reduceMotion), value: attentionSignature)
        }
    }

    // MARK: - Usage

    private var isDisconnected: Bool {
        if case .disconnected = model.guardianStatus { return true }
        return false
    }

    private var isConnecting: Bool {
        if case .connecting = model.guardianStatus { return true }
        return false
    }

    private var usageSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let limits = model.rateLimits {
                windowRow(title: L("5 小时", "5 hours"),
                          window: limits.rateLimits.primary)
                windowRow(title: L("每周", "Week"),
                          window: limits.rateLimits.secondary)

                HStack(spacing: 5) {
                    Image(systemName: quotaConfirmed && !isDisconnected && !isConnecting
                          ? "checkmark.circle"
                          : "clock")
                        .font(.system(size: 10))
                        .foregroundStyle(quotaConfirmed ? palette.successText : Color.secondary)
                        .accessibilityHidden(true)
                    Text(quotaConfirmationText)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                    Spacer()
                    if isDisconnected {
                        Label(L("离线，显示上次读取结果", "Offline; last known values"),
                              systemImage: "wifi.slash")
                            .font(.system(size: 11))
                            .foregroundStyle(.primary)
                    }
                }
            } else {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(isDisconnected
                         ? L("未连接，暂时无法读取额度", "Offline; quota unavailable")
                         : L("读取用量中…", "Reading usage…"))
                        .font(.system(size: 13))
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    private var quotaConfirmed: Bool {
        model.quotaStatus?.canAutoResume == true
    }

    private var quotaConfirmationText: String {
        if isConnecting || isDisconnected {
            return L("额度状态未知", "Quota status unknown")
        }
        if selectedItems.contains(where: { if case .confirmingQuota = $0.presentation.state { return true }; return false }) {
            return L("额度确认中", "Confirming quota")
        }
        return quotaConfirmed
            ? L("额度已确认", "Quota confirmed")
            : L("额度待确认", "Quota unconfirmed")
    }

    private func windowRow(title: String, window: RateLimitWindow?) -> some View {
        let remaining = window.map { max(0, 100 - $0.usedPercent) }
        let tint = remaining.map { palette.quotaBarColor(remaining: $0) } ?? Color.secondary
        return HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 13))
                .frame(width: 54, alignment: .leading)

            ProgressView(value: Double(remaining ?? 0), total: 100)
                .tint(tint)
                .accessibilityLabel(Text(L("\(title)额度剩余", "\(title) quota remaining")))
                .accessibilityValue(Text(remaining.map { "\($0)%" } ?? L("未知", "Unknown")))

            Text(remaining.map { "\($0)%" } ?? "—")
                .font(.system(size: 13))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(Motion.state(reduceMotion: reduceMotion), value: remaining)
                .frame(width: 40, alignment: .trailing)

            Text(resetLabel(window?.resetsAt))
                .font(.system(size: 11))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(.primary)
                .frame(width: 68, alignment: .trailing)
        }
        .frame(minHeight: 20)
    }

    private func resetLabel(_ timestamp: Int?) -> String {
        guard let timestamp else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let calendar = Calendar.current
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "MdHHmm" : "yyyyMdHHmm")
        return formatter.string(from: date)
    }

    // MARK: - Tabs and search

    private var tabPicker: some View {
        Picker("", selection: $selectedTab) {
            Text(L("概览", "Overview")).tag(0)
            Text(L("用量历史", "Usage History")).tag(1)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel(Text(L("内容切换", "Content")))
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(L("搜索对话或项目路径", "Search chats or project paths"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($searchFocused)
                .accessibilityLabel(Text(L("搜索对话或项目路径", "Search chats or project paths")))
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    DispatchQueue.main.async { searchFocused = true }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(L("清除搜索", "Clear search"))
                .accessibilityLabel(Text(L("清除搜索", "Clear search")))
            }
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 28)
        .background(palette.inset)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(searchFocused ? palette.focusRing : Color.clear, lineWidth: 2)
        )
        .accessibilityElement(children: .contain)
    }

    private func focusSearch() {
        selectedTab = 0
        DispatchQueue.main.async {
            searchFocused = true
        }
    }

    // MARK: - Tab content

    @ViewBuilder
    private var tabContent: some View {
        if selectedTab == 0 {
            overviewContent
        } else {
            usageHistoryContent
        }
    }

    private var overviewContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                selectedSection
                pausedSection
                if showAllThreads && (!allOtherThreads.isEmpty || isSearching) {
                    allChatsSection
                }
                commandSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(isSearching ? nil : Motion.state(reduceMotion: reduceMotion),
                       value: overviewListSignature)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert(
            L("删除对话？", "Delete chat?"),
            isPresented: Binding(
                get: { model.pendingDeletion != nil },
                set: { if !$0 { model.cancelDelete() } }
            ),
            presenting: model.pendingDeletion
        ) { thread in
            Button(L("取消", "Cancel"), role: .cancel) {
                model.cancelDelete()
            }
            Button(L("删除", "Delete"), role: .destructive) {
                handleDelete(thread)
            }
        } message: { thread in
            Text(L("将永久删除「\(thread.title)」及其本地对话记录（含派生子对话），无法恢复。请确认这不是仍要使用的对话。",
                   "This permanently deletes \"\(thread.title)\" and its local records (including spawned child chats). This cannot be undone. Confirm this chat is no longer needed."))
        }
    }

    private var usageHistoryContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L("5 小时窗口时间线", "5-hour window timeline"))
                        .font(.system(size: 13, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text(L("\(model.resetHistory.count) 个窗口", "\(model.resetHistory.count) windows"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                if model.resetHistory.isEmpty {
                    emptyHint(
                        title: L("暂无记录", "No records yet"),
                        detail: L("App 启动后每 30 秒采样；检测到窗口重置时记录一个点。",
                                  "Sampled every 30 seconds; a point is recorded when a reset is detected.")
                    )
                } else {
                    ForEach(Array(model.resetHistory.enumerated()), id: \.element.id) { item in
                        let index = item.offset
                        let event = item.element
                        HStack(alignment: .top, spacing: 9) {
                            VStack(spacing: 0) {
                                Circle()
                                    .fill(index == 0 ? palette.accent : Color.secondary.opacity(0.45))
                                    .frame(width: 7, height: 7)
                                if index < model.resetHistory.count - 1 {
                                    Rectangle()
                                        .fill(palette.divider)
                                        .frame(width: 1, height: 30)
                                }
                            }
                            .padding(.top, 5)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(L("\(resetLabel(Int(event.windowStart.timeIntervalSince1970))) 窗口开始",
                                           "Window started \(resetLabel(Int(event.windowStart.timeIntervalSince1970)))"))
                                        .font(.system(size: 13))
                                    if index == 0 {
                                        Text(L("当前", "Now"))
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(palette.accent)
                                    }
                                }
                                Text(L("下次重置：\(resetLabel(Int(event.nextResetAt.timeIntervalSince1970))) · 记录时用量 \(Int(event.usedPercent))%",
                                       "Next reset: \(resetLabel(Int(event.nextResetAt.timeIntervalSince1970))) · \(Int(event.usedPercent))% used"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Derived task lists

    private var selectedItems: [SelectedTaskItem] {
        model.selectedTaskPresentations.map {
            SelectedTaskItem(thread: $0.thread, presentation: $0.presentation)
        }
    }

    private var filteredSelected: [SelectedTaskItem] {
        guard isSearching else { return selectedItems }
        return selectedItems.filter { ThreadSearch.matches($0.thread, query: searchQuery) }
    }

    private var pausedUnselected: [PausedThread] {
        model.pausedThreads.filter { !model.selectedThreadIds.contains($0.threadId) }
    }

    private var filteredPaused: [PausedThread] {
        ThreadSearch.filter(pausedUnselected, query: searchQuery)
    }

    private var allOtherThreads: [PausedThread] {
        let pausedIds = Set(model.pausedThreads.map(\.threadId))
        return model.allThreads.filter {
            !model.selectedThreadIds.contains($0.threadId) && !pausedIds.contains($0.threadId)
        }
    }

    private var filteredAll: [PausedThread] {
        ThreadSearch.filter(allOtherThreads, query: searchQuery)
    }

    private var allRowsVisible: Bool {
        allExpanded || isSearching
    }

    private var isSearching: Bool {
        !searchQuery.isEmpty
    }

    private var searchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectedGoalCount: Int {
        selectedItems.reduce(0) { partial, item in
            model.goalStatuses[item.thread.threadId] == nil ? partial : partial + 1
        }
    }

    private var selectedPausedCount: Int {
        let pausedIds = Set(model.pausedThreads.map(\.threadId))
        return selectedItems.reduce(0) { partial, item in
            pausedIds.contains(item.id) ? partial + 1 : partial
        }
    }

    private var commandIsEmpty: Bool {
        model.continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var commandPreview: String {
        String(model.continueCommand
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(88))
    }

    private var isBusy: Bool {
        model.isWorking || model.isAutomating
    }

    private var overviewListSignature: String {
        var parts: [String] = []
        parts.append("selected:" + filteredSelected.map(\.id).joined(separator: ","))
        parts.append("paused:" + filteredPaused.map(\.threadId).joined(separator: ","))
        if showAllThreads, allRowsVisible {
            parts.append("all:" + filteredAll.map(\.threadId).joined(separator: ","))
        }
        return parts.joined(separator: "|")
    }

    // MARK: - Selected section

    private var selectedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L("已选任务", "Watched tasks"))
                    .font(.system(size: 13, weight: .semibold))
                    .focusable()
                    .focused($focusedHeading, equals: "selected")
                    .accessibilityAddTraits(.isHeader)
                Text(countLabel(visible: filteredSelected.count, total: selectedItems.count))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            if selectedItems.isEmpty {
                emptyHint(
                    title: L("还没有守护任务", "No tasks watched yet"),
                    detail: L("在下方勾选暂停对话或其他对话，进度会显示在这里。",
                              "Select paused or other chats below; their progress appears here.")
                )
            } else if filteredSelected.isEmpty {
                emptyHint(title: L("没有匹配的已选任务", "No watched tasks match"),
                          detail: L("清除搜索以查看全部已选任务。", "Clear the search to see all watched tasks."))
            } else {
                ForEach(filteredSelected) { item in
                    taskRow(thread: item.thread,
                            presentation: item.presentation,
                            isSelected: true,
                            role: .selected)
                }
            }
        }
    }

    // MARK: - Paused section

    private var pausedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L("暂停的对话", "Paused chats"))
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(countLabel(visible: filteredPaused.count, total: pausedUnselected.count))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if !filteredPaused.isEmpty {
                    Button(selectAllLabel) {
                        selectAll(filteredPaused)
                    }
                    .font(.system(size: 13))
                    .buttonStyle(.borderless)
                    .frame(minHeight: 24)
                    .accessibilityHint(Text(L("将筛选结果加入守护", "Add the filtered chats to watched tasks")))
                }
            }

            if !model.ignoredThreadIds.isEmpty {
                Button(L("恢复已忽略（\(model.ignoredThreadIds.count)）",
                         "Restore ignored (\(model.ignoredThreadIds.count))")) {
                    model.restoreIgnoredThreads()
                }
                .font(.system(size: 13))
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .frame(minHeight: 24)
            }

            if model.pausedThreads.isEmpty {
                emptyHint(title: L("当前没有因额度暂停的对话", "No quota-paused chats"),
                          detail: L("额度耗尽后暂停的对话会出现在这里。",
                                    "Chats paused by exhausted quota will appear here."))
            } else if pausedUnselected.isEmpty {
                emptyHint(title: L("所有暂停对话都已加入守护", "All paused chats are watched"),
                          detail: L("可在上方查看当前状态。", "Current state is shown above."))
            } else if filteredPaused.isEmpty {
                emptyHint(title: L("没有匹配的暂停对话", "No paused chats match"),
                          detail: L("清除搜索以查看全部暂停对话。", "Clear the search to see all paused chats."))
            } else {
                groupedRows(filteredPaused, role: .paused)
            }
        }
    }

    // MARK: - All chats section

    private var allChatsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if isSearching {
                    Text(L("全部对话", "All chats"))
                        .font(.system(size: 13, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                } else {
                    Button {
                        setAllExpanded(!allExpanded)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(allExpanded ? 90 : 0))
                                .animation(Motion.state(reduceMotion: reduceMotion), value: allExpanded)
                                .accessibilityHidden(true)
                            Text(L("全部对话", "All chats"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(allExpanded ? L("已展开", "Expanded") : L("已收起", "Collapsed")))
                    .accessibilityHint(Text(L("展开或收起其他对话", "Expand or collapse other chats")))
                }

                Text(countLabel(visible: filteredAll.count, total: allOtherThreads.count))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if allRowsVisible && !filteredAll.isEmpty {
                    Button(selectAllLabel) {
                        selectAll(filteredAll)
                    }
                    .font(.system(size: 13))
                    .buttonStyle(.borderless)
                    .frame(minHeight: 24)
                    .accessibilityHint(Text(L("将筛选结果加入守护", "Add the filtered chats to watched tasks")))
                }
            }

            Text(L("仅显示未在上方列出的对话；这里的对话不会因额度恢复而自动续跑。",
                   "Only chats not listed above; these chats are not auto-resumed after a quota reset."))
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if allRowsVisible {
                if filteredAll.isEmpty {
                    emptyHint(title: L("没有匹配的其他对话", "No other chats match"),
                              detail: L("清除搜索以查看全部对话。", "Clear the search to see all chats."))
                } else {
                    groupedRows(filteredAll, role: .other)
                }
            }
        }
    }

    private var selectAllLabel: String {
        isSearching ? L("选择筛选结果", "Select results") : L("全选", "Select all")
    }

    private func selectAll(_ threads: [PausedThread]) {
        withAnimation(Motion.state(reduceMotion: reduceMotion)) {
            model.selectedThreadIds.formUnion(threads.map(\.threadId))
        }
    }

    private func setAllExpanded(_ expanded: Bool) {
        withAnimation(Motion.structural(reduceMotion: reduceMotion)) {
            allExpanded = expanded
        }
    }

    // MARK: - Rows

    private func groupedRows(_ threads: [PausedThread], role: TaskRowRole) -> some View {
        ForEach(groupThreads(threads)) { group in
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(group.cwd.isEmpty ? group.name : group.cwd)
                    .accessibilityAddTraits(.isHeader)
                ForEach(group.threads, id: \.threadId) { thread in
                    taskRow(thread: thread,
                            presentation: model.taskPresentation(for: thread.threadId),
                            isSelected: false,
                            role: role)
                }
            }
        }
    }

    private func taskRow(thread: PausedThread,
                         presentation: TaskPresentation,
                         isSelected: Bool,
                         role: TaskRowRole) -> some View {
        let project = projectName(for: thread.cwd)
        return HStack(alignment: .top, spacing: 8) {
            Toggle("", isOn: selectionBinding(for: thread))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .frame(width: 24, height: 24, alignment: .leading)
                .padding(.top, 1)
                .focused($focusedTaskId, equals: thread.threadId)
                .accessibilityLabel(Text(L("\(thread.title)，项目 \(project)，\(isSelected ? "已选" : "未选")，状态 \(presentation.label)",
                                           "\(thread.title), project \(project), \(isSelected ? "selected" : "not selected"), status \(presentation.label)")))
                .accessibilityHint(Text(isSelected
                                        ? L("取消守护此对话", "Stop watching this chat")
                                        : L("加入守护", "Add to watched tasks")))

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(thread.title)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    if model.goalStatuses[thread.threadId] != nil {
                        goalBadge()
                    }
                    Spacer(minLength: 2)
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    statusBadge(presentation)
                    Text(role == .selected
                         ? "\(project) · \(presentation.detail)"
                         : presentation.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                model.openInCodex(threadId: thread.threadId)
            }
            .help(L("\(thread.title)\n项目：\(project)\n\(presentation.detail)\n\n双击在 Codex 中打开",
                    "\(thread.title)\nProject: \(project)\n\(presentation.detail)\n\nDouble-click to open in Codex"))

            taskMenu(thread: thread, isSelected: isSelected)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? palette.selectionBackground : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func selectionBinding(for thread: PausedThread) -> Binding<Bool> {
        Binding(
            get: { model.selectedThreadIds.contains(thread.threadId) },
            set: { selected in
                if selected {
                    model.selectedThreadIds.insert(thread.threadId)
                } else {
                    model.selectedThreadIds.remove(thread.threadId)
                }
            }
        )
    }

    private func statusBadge(_ presentation: TaskPresentation) -> some View {
        let tint = palette.statusColor(for: presentation.tone)
        return HStack(spacing: 4) {
            Image(systemName: presentation.tone.symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            CrossfadeText(text: presentation.label,
                          font: .system(size: 11, weight: .medium),
                          reduceMotion: reduceMotion)
                .lineLimit(1)
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.10)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(L("状态：\(presentation.label)", "Status: \(presentation.label)")))
    }

    private func goalBadge() -> some View {
        Text("Goal")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.12)))
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
            .help(L("Goal 对话：主操作会恢复 Goal，不发送自定义指令",
                    "Goal chat: the primary action restores the Goal without sending a custom prompt"))
            .accessibilityLabel(Text(L("Goal 对话", "Goal chat")))
    }

    private func taskMenu(thread: PausedThread, isSelected: Bool) -> some View {
        Menu {
            Button {
                model.openInCodex(threadId: thread.threadId)
            } label: {
                Label(L("在 Codex 中打开", "Open in Codex"), systemImage: "arrow.up.forward.app")
            }

            Divider()

            Button {
                let neighbor = neighborTaskId(for: thread.threadId)
                model.ignoreThread(thread)
                if model.ignoredThreadIds.contains(thread.threadId) {
                    restoreFocus(preferred: neighbor)
                }
            } label: {
                Label(isSelected
                      ? L("忽略（需先取消守护）", "Ignore (stop watching first)")
                      : L("忽略（仅本 App 隐藏）", "Ignore (hide in this app only)"),
                      systemImage: "eye.slash")
            }
            .disabled(isSelected || model.isDeleting)

            Button(role: .destructive) {
                model.requestDelete(thread)
            } label: {
                Label(isSelected
                      ? L("删除对话…（需先取消守护）", "Delete chat… (stop watching first)")
                      : L("删除对话…", "Delete chat…"),
                      systemImage: "trash")
            }
            .disabled(isSelected || model.isDeleting)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .foregroundStyle(.secondary)
        .help(L("打开、忽略或删除该对话", "Open, ignore, or delete this chat"))
        .accessibilityLabel(Text(L("\(thread.title) 的任务操作", "Actions for \(thread.title)")))
    }

    private func projectName(for cwd: String) -> String {
        guard !cwd.isEmpty else { return L("未分类", "Uncategorized") }
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? L("未分类", "Uncategorized") : name
    }

    private func groupThreads(_ threads: [PausedThread]) -> [ProjectGroup] {
        var order: [String] = []
        var buckets: [String: [PausedThread]] = [:]
        for thread in threads {
            let key = thread.cwd.isEmpty ? "__uncategorized__" : thread.cwd
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
            }
            buckets[key]?.append(thread)
        }
        return order.map { key in
            ProjectGroup(
                id: key,
                name: key == "__uncategorized__" ? L("未分类", "Uncategorized") : projectName(for: key),
                cwd: key == "__uncategorized__" ? "" : key,
                threads: buckets[key] ?? []
            )
        }
    }

    private func countLabel(visible: Int, total: Int) -> String {
        isSearching ? "\(visible)/\(total)" : L("\(total) 个", "\(total)")
    }

    private func emptyHint(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Command editor

    private var commandSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    toggleCommandEditor()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(commandExpanded ? 90 : 0))
                            .animation(Motion.state(reduceMotion: reduceMotion), value: commandExpanded)
                            .accessibilityHidden(true)
                        Text(L("自定义指令", "Custom prompt"))
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($commandDisclosureFocused)
                .accessibilityValue(Text(commandExpanded ? L("已展开", "Expanded") : L("已收起", "Collapsed")))
                .accessibilityHint(Text(L("展开多行指令编辑器", "Show the multi-line command editor")))

                Spacer(minLength: 4)

                if !commandExpanded, !commandIsEmpty {
                    Text(commandPreview)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 190, alignment: .trailing)
                }
            }

            Text(L("恢复时仅用于没有 Goal 的对话；发送新 Prompt 时会发给所有已选对话。",
                   "Used for chats without a Goal when recovering; also sent to all selected chats when sending a new prompt."))
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if commandExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .topLeading) {
                        if commandIsEmpty {
                            Text(L("输入继续指令，支持多行…", "Enter a continuation prompt (multi-line)…"))
                                .font(.system(size: 13))
                                .foregroundStyle(Color(nsColor: .placeholderTextColor))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                        MultilineCommandEditor(
                            text: $model.continueCommand,
                            measuredHeight: $commandEditorHeight,
                            minHeight: 84,
                            maxHeight: 132
                        )
                        .frame(height: commandEditorHeight)
                        .background(
                            CommandEditorBridge(
                                focusRequest: commandFocusRequest,
                                canSubmit: primaryDisabledReason == nil,
                                onSubmit: performPrimaryAction
                            )
                        )
                    }
                    .background(palette.card)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.border, lineWidth: 1)
                    )

                    HStack(spacing: 8) {
                        Text(L("Enter 换行 · 自动保存", "Enter for newline · auto-saved"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(L("清空", "Clear")) {
                            model.clearContinueCommand()
                        }
                        .font(.system(size: 13))
                        .buttonStyle(.borderless)
                        .frame(minHeight: 24)
                        Button(L("恢复默认", "Reset")) {
                            model.resetContinueCommand()
                        }
                        .font(.system(size: 13))
                        .buttonStyle(.borderless)
                        .frame(minHeight: 24)
                    }

                    if commandIsEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.warningText)
                                .accessibilityHidden(true)
                            Text(selectedGoalCount > 0
                                 ? L("指令为空；Goal 对话仍可恢复 Goal，没有 Goal 的对话无法恢复或发送。",
                                     "Empty command; Goals can still recover, but chats without a Goal cannot recover or send.")
                                 : L("指令为空；没有 Goal 的对话无法恢复或发送新 Prompt。",
                                     "Empty command; chats without a Goal cannot recover or send a new prompt."))
                                .font(.system(size: 11))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.inset)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 1)
        )
    }

    private func toggleCommandEditor() {
        let willExpand = !commandExpanded
        if willExpand {
            commandFocusRequest += 1
        }
        withAnimation(Motion.structural(reduceMotion: reduceMotion)) {
            commandExpanded = willExpand
        }
        if !willExpand {
            DispatchQueue.main.async {
                commandDisclosureFocused = true
            }
        }
    }

    // MARK: - Footer controls

    private var selectedGoalHint: String? {
        guard selectedGoalCount > 0 else { return nil }
        return selectedGoalCount == 1
            ? L("「恢复所选任务」会恢复 Goal，不发送自定义指令。",
                "“Recover selected tasks” restores the Goal without sending a custom prompt.")
            : L("「恢复所选任务」会恢复 \(selectedGoalCount) 个 Goal，不发送自定义指令。",
                "“Recover selected tasks” restores \(selectedGoalCount) Goals without sending a custom prompt.")
    }

    private var autoContinueSummary: String {
        if !model.autoContinue {
            return L("已暂停；仍可手动恢复", "Paused; manual recovery still available")
        }
        if isConnecting {
            return L("正在连接 Codex…", "Connecting to Codex…")
        }
        if isDisconnected {
            return L("未连接，自动续跑暂不可用", "Offline; auto-continue unavailable")
        }
        if selectedItems.isEmpty {
            return L("已开启，但尚未选择任务", "On, but no tasks selected")
        }
        if commandIsEmpty {
            return L("已开启，但自定义指令为空；自动续跑不会开始",
                     "On, but the custom prompt is empty; auto-continue will not start")
        }
        if selectedPausedCount == 0 {
            return L("已开启；已选任务中没有等待额度的对话",
                     "On; no selected chats are waiting for quota")
        }
        return L("\(selectedPausedCount) 个等待额度任务 · 额度恢复后自动处理",
                 "\(selectedPausedCount) waiting tasks · handled after quota resets")
    }

    private var autoContinueSummaryIsWarning: Bool {
        model.autoContinue && (isConnecting || isDisconnected || selectedItems.isEmpty ||
                               commandIsEmpty || selectedPausedCount == 0)
    }

    private var primaryDisabledReason: String? {
        if isBusy {
            return L("正在恢复中，请稍候", "Recovery is running")
        }
        if isConnecting {
            return L("正在连接 Codex，暂不能恢复", "Connecting to Codex")
        }
        if isDisconnected {
            return L("未连接，恢复可用前不会发送", "Offline; sending is unavailable")
        }
        if model.selectedThreadIds.isEmpty {
            return L("请先选择要恢复的任务", "Select tasks to recover")
        }
        if selectedItems.isEmpty {
            return L("已选任务不在当前列表中，请重新选择", "Selected tasks are no longer available; select again")
        }
        if model.quotaStatus?.canAutoResume != true {
            return L("额度尚未恢复；恢复后可再试", "Quota is not available yet")
        }
        if selectedGoalCount == 0 && commandIsEmpty {
            return L("自定义指令为空；没有 Goal 的对话无法恢复",
                     "The custom prompt is empty; chats without a Goal cannot recover")
        }
        return nil
    }

    private var sendPromptDisabledReason: String? {
        if isBusy {
            return L("正在恢复中，请稍候", "Recovery is running")
        }
        if isConnecting {
            return L("正在连接 Codex", "Connecting to Codex")
        }
        if isDisconnected {
            return L("未连接，无法发送", "Offline; cannot send")
        }
        if selectedItems.isEmpty {
            return L("请先选择任务", "Select tasks first")
        }
        if model.quotaStatus?.canAutoResume != true {
            return L("额度尚未恢复；恢复后可再试", "Quota is not available yet")
        }
        if commandIsEmpty {
            return L("自定义指令为空", "The custom prompt is empty")
        }
        return nil
    }

    private var actionNote: String? {
        if let primaryDisabledReason {
            return primaryDisabledReason
        }
        if commandIsEmpty, selectedGoalCount > 0 {
            return L("自定义指令为空；Goal 对话将恢复 Goal，没有 Goal 的对话无法发送。",
                     "The custom prompt is empty; Goals can recover, but chats without a Goal cannot send.")
        }
        return nil
    }

    private var sendPromptConfirmationMessage: String {
        if selectedGoalCount > 0 {
            return L("将把当前自定义指令作为新的用户消息，发送给 \(selectedItems.count) 个已选对话（其中 \(selectedGoalCount) 个 Goal 对话）。这不会恢复 Goal。",
                     "This sends the custom prompt as a new user message to \(selectedItems.count) selected chats, including \(selectedGoalCount) Goal chats. It does not restore a Goal.")
        }
        return L("将把当前自定义指令作为新的用户消息，发送给 \(selectedItems.count) 个已选对话。",
                 "This sends the custom prompt as a new user message to \(selectedItems.count) selected chats.")
    }

    private var actionFooter: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle(isOn: $model.autoContinue) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(L("自动续跑", "Auto-continue"))
                            .font(.system(size: 13))
                        Text(L("已选 \(selectedItems.count) 个", "\(selectedItems.count) selected"))
                            .font(.system(size: 11))
                            .foregroundStyle(.primary)
                    }
                    Text(autoContinueSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(autoContinueSummaryIsWarning ? Color.primary : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel(Text(L("自动续跑，已选 \(selectedItems.count) 个任务",
                                       "Auto-continue, \(selectedItems.count) tasks selected")))
            .accessibilityValue(Text(model.autoContinue ? L("开启", "On") : L("关闭", "Off")))
            .accessibilityHint(Text(autoContinueSummary))

            Divider().overlay(palette.divider)

            PrimaryActionButton(
                title: isBusy ? L("正在恢复…", "Recovering…") : L("恢复所选任务", "Recover selected tasks"),
                busy: isBusy,
                isEnabled: primaryDisabledReason == nil,
                action: performPrimaryAction
            )

            if let actionNote {
                Text(actionNote)
                    .font(.system(size: 11))
                    .foregroundStyle(primaryDisabledReason == nil && !commandIsEmpty
                                     ? Color.secondary
                                     : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(Text(L("操作说明：\(actionNote)", "Action note: \(actionNote)")))
            }

            if let selectedGoalHint {
                Text(selectedGoalHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(Text(selectedGoalHint))
            }

            if !selectedItems.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button(L("发送自定义指令…", "Send custom prompt…")) {
                        showingSendPromptConfirmation = true
                    }
                    .font(.system(size: 13))
                    .buttonStyle(.bordered)
                    .frame(minHeight: 24)
                    .disabled(sendPromptDisabledReason != nil)
                    .help(sendPromptDisabledReason ?? L("将当前指令作为新的用户消息发送给所有已选对话",
                                                        "Send the current prompt as a new user message to every selected chat"))
                    .accessibilityHint(Text(L("会先显示目标数量并要求确认", "Shows the target count and asks for confirmation")))

                    Text(L("作为新 Prompt 发送给所有已选对话", "New prompt for all selected chats"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }

            if isBusy {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button(L("停止自动续跑", "Stop auto-continue")) {
                        model.stopAutomation()
                    }
                    .font(.system(size: 13))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(minHeight: 24)
                    .accessibilityHint(Text(L("不会中断 Codex 中已经运行的任务",
                                              "Does not interrupt a task already running in Codex")))

                    Text(L("不会中断 Codex 中已运行的任务。", "Does not interrupt a task already running in Codex."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        // 底栏不铺材质：Popover 的系统玻璃已经提供层次，只保留分隔线。
        .overlay(alignment: .top) {
            Rectangle()
                .fill(palette.divider)
                .frame(height: 1)
        }
    }

    private func performPrimaryAction() {
        guard primaryDisabledReason == nil else { return }
        Task { @MainActor in
            await model.manualContinue()
        }
    }

    // MARK: - Focus restoration

    private func neighborTaskId(for threadId: String) -> String? {
        var ids = filteredSelected.map(\.id)
        ids.append(contentsOf: filteredPaused.map(\.threadId))
        if allRowsVisible {
            ids.append(contentsOf: filteredAll.map(\.threadId))
        }
        guard let index = ids.firstIndex(of: threadId) else { return nil }
        if index + 1 < ids.count { return ids[index + 1] }
        if index > 0 { return ids[index - 1] }
        return nil
    }

    private func restoreFocus(preferred threadId: String?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            if let threadId,
               model.pausedThreads.contains(where: { $0.threadId == threadId }) ||
               model.allThreads.contains(where: { $0.threadId == threadId }) {
                focusedTaskId = threadId
            } else {
                focusedHeading = "selected"
            }
        }
    }

    private func handleDelete(_ thread: PausedThread) {
        let neighbor = neighborTaskId(for: thread.threadId)
        Task { @MainActor in
            await model.confirmDelete(thread)
            let stillExists = model.pausedThreads.contains(where: { $0.threadId == thread.threadId }) ||
                model.allThreads.contains(where: { $0.threadId == thread.threadId })
            if !stillExists {
                restoreFocus(preferred: neighbor)
            }
        }
    }
}

// MARK: - Primary button

/// 主操作按钮：交给系统样式处理强调色、悬停、按下、禁用、焦点和 Increase Contrast。
/// macOS 26+ 使用系统 glassProminent；14–15 回退 borderedProminent。
private struct PrimaryActionButton: View {
    let title: String
    let busy: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        // 使用系统 prominent 按钮：在主玻璃面板上保持清晰的“主操作”层级，
        // 并自动跟随系统强调色与 Increase Contrast。
        button
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .frame(maxWidth: .infinity)
            .disabled(!isEnabled)
            .accessibilityLabel(Text(title))
            .accessibilityHint(Text(L("Goal 对话恢复 Goal，没有 Goal 的对话发送当前自定义指令",
                                      "Goal chats restore their Goal; chats without a Goal send the current prompt")))
    }

    private var button: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(isEnabled ? Color.white : Color.secondary)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 30)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

// MARK: - Native editor focus and shortcut bridge

/// 不修改 MultilineCommandEditor 的前提下，负责展开后聚焦，以及编辑器获得
/// 焦点且没有中文输入法组合态时的 ⌘↩ 主操作。
private struct CommandEditorBridge: NSViewRepresentable {
    let focusRequest: Int
    let canSubmit: Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSubmit: onSubmit)
    }

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughView(frame: .zero)
        context.coordinator.hostView = view
        context.coordinator.installKeyMonitor()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.canSubmit = canSubmit
        context.coordinator.onSubmit = onSubmit
        context.coordinator.focusIfNeeded(focusRequest)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.removeKeyMonitor()
    }

    final class Coordinator {
        weak var hostView: NSView?
        var canSubmit = false
        var onSubmit: (() -> Void)?
        private var lastFocusRequest = -1
        private var focusAttempts = 0
        private var monitor: Any?

        init(onSubmit: @escaping () -> Void) {
            self.onSubmit = onSubmit
        }

        deinit {
            removeKeyMonitor()
        }

        func installKeyMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                      self.canSubmit,
                      NSApp.modalWindow == nil,
                      event.isARepeat == false,
                      event.modifierFlags.contains(.command),
                      !event.modifierFlags.contains(.option),
                      !event.modifierFlags.contains(.control),
                      !event.modifierFlags.contains(.shift),
                      event.keyCode == 36 || event.keyCode == 76,
                      let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
                      textView.isEditable,
                      !textView.isFieldEditor,
                      textView.enclosingScrollView != nil,
                      !textView.hasMarkedText()
                else { return event }
                self.onSubmit?()
                return nil
            }
        }

        func removeKeyMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        func focusIfNeeded(_ request: Int) {
            guard request != lastFocusRequest else { return }
            lastFocusRequest = request
            focusAttempts = 0
            scheduleEditorFocus()
        }

        private func scheduleEditorFocus() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self else { return }
                if self.focusEditor() { return }
                if self.focusAttempts < 4 {
                    self.focusAttempts += 1
                    self.scheduleEditorFocus()
                }
            }
        }

        @discardableResult
        private func focusEditor() -> Bool {
            guard let window = hostView?.window,
                  window.isVisible,
                  NSApp.modalWindow == nil,
                  let editor = Self.findEditor(in: window.contentView) else { return false }
            return window.makeFirstResponder(editor)
        }

        private static func findEditor(in view: NSView?) -> NSTextView? {
            guard let view else { return nil }
            if let textView = view as? NSTextView,
               textView.isEditable,
               !textView.isFieldEditor,
               textView.enclosingScrollView != nil {
                return textView
            }
            for subview in view.subviews {
                if let found = findEditor(in: subview) { return found }
            }
            return nil
        }
    }
}

private final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
