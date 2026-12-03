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
                VStack(alignment: .leading, spacing: 0) {
                    statusHeader
                    quotaStrip
                        .padding(.top, 9)
                    if hasSelection {
                        tasksSection
                            .padding(.top, 10)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 9)
            }
            footer
        }
    }

    // MARK: - Status

    private var statusHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: statusSymbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.statusColor(for: guardian.tone))
                .frame(width: 15, height: 15)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(heroTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(heroDetail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
        case .idle: return hasSelection ? "checkmark.circle" : "circle.dashed"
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
            return L("准备就绪", "Ready")
        case .waitingQuota:
            return L("等待额度恢复", "Waiting for quota")
        case .watching(let count):
            return L("正在守护 \(count) 个任务", "Watching \(count) tasks")
        case .running(let count):
            return L("正在恢复 \(count) 个任务", "Recovering \(count) tasks")
        case .needsAttention(let count):
            return L("\(count) 个任务需要处理", "\(count) tasks need attention")
        case .stopped:
            return L("自动续跑已停止", "Auto-continue stopped")
        }
    }

    private var heroDetail: String {
        switch guardian {
        case .connecting:
            return L("正在启动本地 app-server", "Starting the local app-server")
        case .disconnected:
            return L("恢复连接后会自动重试", "It retries automatically after reconnecting")
        case .idle:
            if !hasSelection {
                return L("选择对话，额度恢复后自动继续", "Choose chats to continue after reset")
            }
            return model.quotaStatus?.canAutoResume == true
                ? L("额度可用 · 可立即恢复", "Quota available · ready to recover")
                : L("额度恢复后自动继续", "Continues automatically after reset")
        case .waitingQuota(let count, _):
            return L("\(count) 个任务等待 · 恢复后自动继续",
                     "\(count) tasks waiting · auto-continues after reset")
        case .watching:
            return L("优先等待 Codex 原生续跑", "Waiting for Codex to resume natively")
        case .running(let count):
            return L("\(count) 个任务进行中 · 不会重复发送",
                     "\(count) tasks running · nothing is resent")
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
        Group {
            if let limits = model.rateLimits {
                HStack(alignment: .center, spacing: 10) {
                    quotaMetric(title: L("5 小时", "5 hours"),
                                window: limits.rateLimits.primary)
                    Rectangle()
                        .fill(palette.divider)
                        .frame(width: 1, height: 20)
                        .accessibilityHidden(true)
                    quotaMetric(title: L("每周", "Week"),
                                window: limits.rateLimits.secondary)
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(L("正在读取额度…", "Reading quota…"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func quotaMetric(title: String, window: RateLimitWindow?) -> some View {
        let remaining = window.map { max(0, min(100, 100 - $0.usedPercent)) }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(remaining.map { "\($0)%" } ?? "—")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : Motion.state(reduceMotion: false),
                               value: remaining)
            }
            quotaBar(remaining: remaining ?? 0)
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
        return L("\(date.formatted(date: .abbreviated, time: .shortened)) 重置",
                 "resets \(date.formatted(date: .abbreviated, time: .shortened))")
    }

    // MARK: - Tasks

    private var tasksSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(L("守护任务", "Watched"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(selectedThreadIdsCount)")
                    .font(.system(size: 9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    panelState.showChooser()
                } label: {
                    Text(L("编辑", "Edit"))
                        .font(.system(size: 10.5))
                        .frame(minHeight: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.accent)
                .accessibilityHint(Text(L("在同一面板中选择或取消守护任务",
                                          "Choose or remove watched chats in this panel")))
            }

            if selectedItems.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(L("正在读取已选对话…", "Reading selected chats…"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 9)
                .frame(height: 34)
                .background(.quinary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(selectedItems.enumerated()),
                            id: \.element.thread.threadId) { index, item in
                        OverviewTaskRow(
                            thread: item.thread,
                            presentation: item.presentation,
                            palette: palette,
                            onOpen: { model.openInCodex(threadId: item.thread.threadId) },
                            onStopWatching: { model.selectedThreadIds.remove(item.thread.threadId) }
                        )
                        if index < selectedItems.count - 1 {
                            Divider()
                                .overlay(palette.divider)
                                .padding(.leading, 8)
                        }
                    }
                }
                .background(.quinary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text(L("自动续跑", "Auto-continue"))
                    .font(.system(size: 11))
                Toggle("", isOn: $model.autoContinue)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .accessibilityLabel(Text(L("自动续跑", "Auto-continue")))
                    .accessibilityValue(Text(model.autoContinue ? L("开启", "On") : L("关闭", "Off")))
                    .help(autoContinueHelp)
                Spacer(minLength: 8)

                Button(action: primaryAction) {
                    HStack(spacing: 5) {
                        if isBusy {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                                .accessibilityHidden(true)
                        } else {
                            Image(systemName: hasSelection ? "play.fill" : "person.2")
                                .font(.system(size: 10, weight: .semibold))
                                .accessibilityHidden(true)
                        }
                        Text(primaryTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .frame(minWidth: 118, minHeight: 26)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(primaryDisabled)
                .accessibilityHint(Text(primaryHint))
                .help(primaryHint)
            }

            HStack(spacing: 12) {
                if isBusy {
                    footerLink(L("停止", "Stop"), icon: "stop.circle") {
                        model.stopAutomation()
                    }
                    .help(L("停止自动续跑；不中断 Codex 中已运行的任务",
                            "Stop auto-continue; a running Codex task is not interrupted"))
                } else if hasSelection {
                    footerLink(L("发送指令", "Send prompt"), icon: "paperplane") {
                        showingSendPromptConfirmation = true
                    }
                    .disabled(selectedItems.isEmpty)
                }

                if let onOpenSettings {
                    footerLink(L("设置", "Settings"), icon: "gearshape") {
                        onOpenSettings()
                    }
                }

                Spacer(minLength: 0)

                footerLink(L("退出", "Quit"), icon: "power") {
                    model.quit()
                }
            }
            .font(.system(size: 10.5))
        }
        .padding(.horizontal, 14)
        .padding(.top, 7)
        .padding(.bottom, 8)
        .background(alignment: .top) {
            Divider()
        }
    }

    private func footerLink(_ title: String,
                            icon: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 10.5))
                .frame(minHeight: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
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
        if !hasSelection { return L("选择对话", "Choose chats") }
        if selectedItems.isEmpty { return L("正在读取…", "Loading…") }
        switch guardian {
        case .connecting: return L("正在连接…", "Connecting…")
        case .disconnected: return L("等待重新连接", "Waiting to reconnect")
        default: break
        }
        if model.quotaStatus?.canAutoResume != true {
            return L("等待额度恢复", "Waiting for quota")
        }
        if selectedOrdinaryCount > 0 && commandIsEmpty {
            return L("请先填写指令", "Enter a prompt first")
        }
        return L("恢复所选任务", "Recover selected tasks")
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
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(palette.statusColor(for: presentation.tone))
                .frame(width: 13)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(thread.title.isEmpty ? L("未命名对话", "Untitled chat") : thread.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 4) {
                    Text(presentation.label)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(statusTextColor)
                        .lineLimit(1)
                    Text("·")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                    Text(ThreadDisplay.projectName(thread.cwd))
                        .font(.system(size: 10))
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
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .opacity(hovering ? 1 : 0.58)
            .animation(Motion.feedback(reduceMotion: reduceMotion), value: hovering)
            .help(L("在 Codex 中打开或取消守护", "Open in Codex or stop watching"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(minHeight: 36)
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
