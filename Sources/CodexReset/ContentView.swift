import SwiftUI
import AppKit

/// 主面板：品牌头、守护状态、额度、已选任务和单一主操作。
/// 设计取向：大留白、少分组、单一滚动区；选择对话/指令编辑/历史/日志移到独立窗口。
struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }

    private let onOpenSettings: (() -> Void)?
    private let onOpenPicker: (() -> Void)?
    @State private var showingSendPromptConfirmation = false

    init(onOpenSettings: (() -> Void)? = nil,
         onOpenPicker: (() -> Void)? = nil) {
        self.onOpenSettings = onOpenSettings
        self.onOpenPicker = onOpenPicker
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    hero
                    quotaCard
                    if !selectedItems.isEmpty {
                        tasksSection
                    }
                    if let attention = attentionItem {
                        attentionRow(attention)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 18)
            }
            footer
        }
        .frame(width: 380)
        .frame(maxHeight: .infinity)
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

    // MARK: - Hero

    private var hero: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(heroTitle)
                .font(.system(size: 24, weight: .semibold))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Text(heroDetail)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heroTitle: String {
        switch model.guardianStatus {
        case .connecting:
            return L("正在连接 Codex", "Connecting to Codex")
        case .disconnected:
            return L("Codex 未连接", "Codex is offline")
        case .idle:
            return selectedItems.isEmpty
                ? L("选择要守护的任务", "Choose tasks to watch")
                : L("准备就绪", "Ready")
        case .waitingQuota:
            return countdownText == L("即将恢复", "soon")
                ? L("即将恢复", "Resetting soon")
                : L("\(countdownText)后恢复", "\(countdownText) to reset")
        case .watching(let count):
            return L("正在守护 \(count) 个任务", "Watching \(count) tasks")
        case .running(let count):
            return L("Codex 正在执行", "Codex is running")
        case .needsAttention(let count):
            return L("有 \(count) 个任务需要处理", "\(count) tasks need attention")
        case .stopped:
            return L("已停止自动续跑", "Auto-continue stopped")
        }
    }

    private var heroDetail: String {
        switch model.guardianStatus {
        case .connecting:
            return L("启动独立 app-server，通常只需几秒", "Starting the local app-server; usually a few seconds")
        case .disconnected:
            return model.lastError ?? L("后台恢复暂不可用；恢复连接后会自动重试",
                                        "Recovery is unavailable; it will retry after reconnecting")
        case .idle:
            return selectedItems.isEmpty
                ? L("额度恢复后，Codex 会自动继续这些任务。",
                    "When quota resets, Codex continues these tasks automatically.")
                : L("\(selectedItems.count) 个任务已就绪", "\(selectedItems.count) tasks ready")
        case .waitingQuota(let count, _):
            return countdownText == L("即将恢复", "soon")
                ? L("等待后端确认 · \(count) 个任务", "Waiting for backend confirmation · \(count) tasks")
                : L("\(count) 个任务等待 · 原生优先恢复", "\(count) tasks waiting · native-first recovery")
        case .watching:
            return L("额度可用时优先让 Codex 原生续跑，不重复发送指令。",
                     "When quota is available, Codex resumes natively; no duplicate prompt is sent.")
        case .running(let count):
            return L("\(count) 个任务进行中；不会重复发送。", "\(count) tasks running; nothing is resent.")
        case .needsAttention:
            return L("请查看下方提示；条件解除后会自动重试。",
                     "See the notice below; it retries when conditions clear.")
        case .stopped:
            return L("Codex 中已运行的任务不会被中断。",
                     "A task already running in Codex is not interrupted.")
        }
    }

    private var countdownText: String {
        guard let text = model.countdownText() else { return L("额度恢复", "quota reset") }
        if text == L("已恢复", "recovered") {
            return L("即将恢复", "soon")
        }
        return text
    }

    // MARK: - Quota

    private var quotaCard: some View {
        SoftCard(padding: 16) {
            if let limits = model.rateLimits {
                HStack(alignment: .top, spacing: 14) {
                    quotaColumn(title: L("5 小时", "5 hours"),
                                window: limits.rateLimits.primary)
                    Rectangle()
                        .fill(palette.divider)
                        .frame(width: 1)
                        .padding(.vertical, 2)
                    quotaColumn(title: L("每周", "Week"),
                                window: limits.rateLimits.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在读取额度…", "Reading quota…"))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }

    private func quotaColumn(title: String, window: RateLimitWindow?) -> some View {
        let remaining = window.map { max(0, 100 - $0.usedPercent) }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: title == L("5 小时", "5 hours") ? "clock" : "calendar")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(remaining.map(String.init) ?? "—")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : Motion.state(reduceMotion: false),
                               value: remaining)
                Text("%")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 3)
            }
            quotaBar(remaining: remaining ?? 0)
            Text(resetText(window?.resetsAt))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(L("\(title)额度剩余", "\(title) quota remaining")))
        .accessibilityValue(Text(remaining.map { "\($0)%" } ?? L("未知", "Unknown")))
    }

    private func quotaBar(remaining: Int) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quinary)
                Capsule()
                    .fill(palette.quotaBarColor(remaining: remaining))
                    .frame(width: max(0, min(geo.size.width,
                                               geo.size.width * CGFloat(remaining) / 100)))
            }
        }
        .frame(height: 4)
        .animation(reduceMotion ? nil : Motion.state(reduceMotion: false), value: remaining)
        .accessibilityHidden(true)
    }

    private func resetText(_ timestamp: Int?) -> String {
        guard let timestamp else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.setLocalizedDateFormatFromTemplate("MdHHmm")
        return formatter.string(from: date)
    }

    // MARK: - Tasks

    private var tasksSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(L("守护中的任务", "Watched tasks"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    onOpenPicker?()
                } label: {
                    Text(L("选择对话…", "Choose chats…"))
                        .font(.system(size: 13))
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.accent)
            }
            SoftCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(selectedItems.enumerated()),
                            id: \.element.thread.threadId) { index, item in
                        taskRow(item.thread, item.presentation)
                        if index < selectedItems.count - 1 {
                            Divider()
                                .overlay(palette.divider)
                                .padding(.leading, 16)
                        }
                    }
                }
            }
        }
    }

    private func taskRow(_ thread: PausedThread,
                         _ presentation: TaskPresentation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(palette.statusColor(for: presentation.tone).opacity(0.12))
                Image(systemName: taskIcon(presentation.tone))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.statusColor(for: presentation.tone))
            }
            .frame(width: 28, height: 28)
            .padding(.top, 1)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(thread.title)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    StatusPill(text: presentation.label,
                               color: palette.statusColor(for: presentation.tone))
                    Text(presentation.detail.isEmpty ? thread.cwd : presentation.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Menu {
                Button {
                    model.openInCodex(threadId: thread.threadId)
                } label: {
                    Label(L("在 Codex 中打开", "Open in Codex"), systemImage: "arrow.up.forward.app")
                }
                Button {
                    model.selectedThreadIds.remove(thread.threadId)
                } label: {
                    Label(L("取消守护", "Stop watching"), systemImage: "minus.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .foregroundStyle(.secondary)
            .help(L("在 Codex 中打开或取消守护", "Open in Codex or stop watching"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.openInCodex(threadId: thread.threadId)
        }
        .help(L("\(thread.title)\n\(presentation.detail)\n\n双击在 Codex 中打开",
                "\(thread.title)\n\(presentation.detail)\n\nDouble-click to open in Codex"))
    }

    private func taskIcon(_ tone: TaskTone) -> String {
        switch tone {
        case .neutral: return "bubble.left"
        case .waiting: return "hourglass"
        case .active: return "bolt.fill"
        case .success: return "checkmark"
        case .warning: return "exclamationmark"
        case .failure: return "xmark"
        }
    }

    private var attentionItem: (thread: PausedThread, presentation: TaskPresentation)? {
        selectedItems.first { $0.presentation.state.needsAttention }
    }

    private func attentionRow(_ item: (thread: PausedThread, presentation: TaskPresentation)) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.warningText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.presentation.label)
                    .font(.system(size: 12, weight: .medium))
                Text(item.presentation.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L("打开", "Open")) {
                model.openInCodex(threadId: item.thread.threadId)
            }
            .font(.system(size: 12))
            .buttonStyle(.plain)
            .foregroundStyle(palette.accent)
            .frame(minHeight: 24)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("额度恢复后自动继续", "Auto-continue after reset"))
                        .font(.system(size: 13))
                    Text(autoSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $model.autoContinue)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel(Text(L("自动续跑", "Auto-continue")))
                    .accessibilityValue(Text(model.autoContinue ? L("开启", "On") : L("关闭", "Off")))
            }

            Button(action: primaryAction) {
                HStack(spacing: 7) {
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: selectedItems.isEmpty ? "person.2" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text(primaryTitle)
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 42)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .frame(maxWidth: .infinity)
            .disabled(primaryDisabled)
            .accessibilityHint(Text(primaryHint))

            if let caption {
                Text(caption)
                    .font(.system(size: 11))
                    .foregroundStyle(captionIsWarning ? palette.warningText : Color.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isBusy {
                Button(L("停止自动续跑", "Stop auto-continue")) {
                    model.stopAutomation()
                }
                .font(.system(size: 11))
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityHint(Text(L("不会中断 Codex 中已运行的任务",
                                          "Does not interrupt a task already running in Codex")))
            }

            HStack(spacing: 14) {
                footerLink(L("发送指令", "Send prompt"), icon: "paperplane") {
                    showingSendPromptConfirmation = true
                }
                .disabled(selectedItems.isEmpty || isBusy)
                footerLink(L("设置", "Settings"), icon: "gearshape") {
                    onOpenSettings?()
                }
                Spacer(minLength: 0)
                footerLink(L("退出", "Quit"), icon: "power") {
                    model.quit()
                }
            }
            .font(.system(size: 11))
            .padding(.top, 2)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .background(alignment: .top) {
            Rectangle()
                .fill(palette.divider)
                .frame(height: 1)
        }
    }

    private func footerLink(_ title: String,
                            icon: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 11))
                .frame(minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }

    private var autoSubtitle: String {
        if selectedItems.isEmpty { return L("尚未选择任务", "No tasks selected") }
        if !model.autoContinue { return L("已关闭 · 可手动恢复", "Off · manual recovery available") }
        return L("已开启 · 已选 \(selectedItems.count) 个", "On · \(selectedItems.count) selected")
    }

    private var primaryTitle: String {
        if isBusy { return L("正在恢复…", "Recovering…") }
        if selectedItems.isEmpty { return L("选择对话…", "Choose chats…") }
        return L("恢复所选任务", "Recover selected tasks")
    }

    private var primaryHint: String {
        if selectedItems.isEmpty {
            return L("打开对话选择窗口", "Open the chat picker")
        }
        return L("Goal 对话恢复 Goal；没有 Goal 的对话发送自定义指令",
                 "Goal chats restore their Goal; chats without a Goal send the custom prompt")
    }

    private var primaryDisabled: Bool {
        if isBusy { return true }
        if case .connecting = model.guardianStatus { return true }
        if case .disconnected = model.guardianStatus { return true }
        if selectedItems.isEmpty { return false }
        if model.quotaStatus?.canAutoResume != true { return true }
        if selectedOrdinaryCount > 0 && commandIsEmpty { return true }
        return false
    }

    private var caption: String? {
        if isBusy { return nil }
        if selectedItems.isEmpty { return nil }
        if case .connecting = model.guardianStatus { return L("连接恢复后可操作", "Available after reconnecting") }
        if case .disconnected = model.guardianStatus { return L("连接恢复后可操作", "Available after reconnecting") }
        if model.quotaStatus?.canAutoResume != true {
            return L("额度尚未恢复；恢复后可再试", "Quota is not available yet")
        }
        if selectedOrdinaryCount > 0 && commandIsEmpty {
            return L("自定义指令为空，普通对话无法恢复（可在设置中填写）",
                     "The custom prompt is empty; ordinary chats cannot recover (edit in Settings)")
        }
        if selectedGoalCount > 0 {
            return L("Goal 对话会恢复 Goal，不发送自定义指令。",
                     "Goal chats restore their Goal without sending a custom prompt.")
        }
        return nil
    }

    private var captionIsWarning: Bool {
        if case .connecting = model.guardianStatus { return true }
        if case .disconnected = model.guardianStatus { return true }
        return model.quotaStatus?.canAutoResume != true
            || (selectedOrdinaryCount > 0 && commandIsEmpty)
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

    private func primaryAction() {
        if selectedItems.isEmpty {
            onOpenPicker?()
            return
        }
        guard !primaryDisabled else { return }
        Task { @MainActor in await model.manualContinue() }
    }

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
}

// MARK: - Shared bits

private struct SoftCard<Content: View>: View {
    let padding: CGFloat
    let content: Content

    init(padding: CGFloat = 18, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.quinary)
            )
    }
}

private struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(.quinary))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(text))
    }
}
