import SwiftUI

/// 主面板：单屏展示用量、倒计时、暂停对话与操作。
/// 颜色跟随系统浅色/深色；中文文案保留。
struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }
    /// 右上角「设置」回调（由 MenuBarController 注入：打开独立设置窗口）
    private let onOpenSettings: (() -> Void)?
    /// 全部对话模块展开状态（默认收起）
    @State private var allExpanded = false
    /// 自定义指令输入区展开状态（默认收起）
    @State private var commandExpanded = false
    /// 多行指令编辑器当前高度（3–4 行起步，到上限后内部滚动）
    @State private var commandEditorHeight: CGFloat = 88
    /// 当前 Tab：0=概览 1=用量历史 2=日志
    @State private var selectedTab = 0
    /// 搜索标题或项目路径
    @State private var searchText = ""
    /// 是否在概览中显示「全部对话」模块
    @AppStorage("showAllThreads") private var showAllThreads = true

    init(onOpenSettings: (() -> Void)? = nil) {
        self.onOpenSettings = onOpenSettings
        // 仅用于本机键盘/GUI 回归：正常启动保持收起。
        _commandExpanded = State(
            initialValue: ProcessInfo.processInfo.environment["CODEXRESET_EXPAND_COMMAND"] == "1"
        )
    }

    private var commandIsEmpty: Bool {
        model.continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var commandPreview: String {
        let singleLine = model.continueCommand.replacingOccurrences(of: "\n", with: " ")
        return String(singleLine.prefix(80))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            // 用量摘要固定在顶部，切换 Tab 时仍保留
            usageSection
            searchField
            Divider()
            Picker("", selection: $selectedTab) {
                Text(L("概览", "Overview")).tag(0)
                Text(L("用量历史", "Usage History")).tag(1)
                Text(L("日志", "Log")).tag(2)
            }
            .pickerStyle(.segmented)
            // Tab 内容占满剩余高度：顶部对齐，概览内「立即继续」卡片置底
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 380, height: 720, alignment: .top)
        .background(palette.background)
        .onAppear { model.refreshAllThreads() }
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
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case 0: overviewTab
        case 1: historyTab
        default: logTab
        }
    }

    /// 概览：暂停对话 + 全部对话（可隐藏）+ 自动继续模块（沉底）
    private var overviewTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            pausedSection
            Divider()
            if showAllThreads {
                allSection
            }
            // 自动继续卡片始终置底
            Spacer(minLength: 8)
            controlsSection
        }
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
                Task { await model.confirmDelete(thread) }
            }
        } message: { thread in
            Text(L("将永久删除「\(thread.title)」及其本地对话记录（含派生子对话），无法恢复。请确认这不是仍要使用的对话。",
                   "This permanently deletes \"\(thread.title)\" and its local records (including spawned child chats). This cannot be undone. Confirm this chat is no longer needed."))
        }
    }

    /// 用量历史：5 小时窗口时间线
    private var historyTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("5小时窗口时间线", "5-hour window timeline"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L("共 \(model.resetHistory.count) 个窗口", "\(model.resetHistory.count) windows"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if model.resetHistory.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("暂无记录", "No records yet"))
                    Text(L("App 启动后每 30 秒采样一次，用量窗口重置时自动记录一个点",
                           "Sampled every 30s after launch; a point is recorded automatically when a usage window resets."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.resetHistory.enumerated()), id: \.element.id) { idx, evt in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(spacing: 0) {
                                    Circle()
                                        .fill(idx == 0 ? Color.blue : Color.gray.opacity(0.6))
                                        .frame(width: 8, height: 8)
                                    if idx < model.resetHistory.count - 1 {
                                        Rectangle()
                                            .fill(Color.gray.opacity(0.25))
                                            .frame(width: 2, height: 30)
                                    }
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(L("\(timeText(evt.windowStart)) 窗口开始", "\(timeText(evt.windowStart)) window start"))
                                            .font(.subheadline)
                                        if idx == 0 {
                                            Text(L("当前", "Now"))
                                                .font(.caption2)
                                                .foregroundStyle(.blue)
                                        }
                                    }
                                    Text(L("下次重置：\(timeText(evt.nextResetAt)) · 记录时用量 \(Int(evt.usedPercent))%",
                                           "Next reset: \(timeText(evt.nextResetAt)) · usage at record: \(Int(evt.usedPercent))%"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(maxHeight: 380)
            }
        }
    }

    private func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    /// 底部：辅助功能状态（左）+ 退出（右）
    private var footer: some View {
        HStack(spacing: 8) {
            if model.accessibilityAuthorized {
                Label(L("辅助功能已授权（GUI 兜底可用）", "Accessibility granted (GUI fallback)"),
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Label(L("辅助功能未授权（仅 GUI 兜底需要）", "Accessibility not granted (GUI fallback only)"),
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Button(L("授权", "Grant")) {
                    model.openAccessibilitySettings()
                }
                .font(.caption)
            }
            Spacer()
            Button(L("退出", "Quit")) {
                model.quit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .font(.caption)
        .lineLimit(1)
    }

    // MARK: - 状态头

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.headline)
                .lineLimit(1)
            Spacer()
            // 右上角：设置（打开独立设置窗口）
            Button {
                onOpenSettings?()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L("设置", "Settings"))
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(L("搜索对话或项目路径", "Search chats or project paths"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.caption)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L("清除搜索", "Clear search"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(palette.inset)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var statusColor: Color {
        guard let quota = model.quotaStatus else { return .gray }
        if quota.isLimited || quota.ordinaryUsageAllowed == false { return .red }
        return quota.worstUsedPercent >= 80 ? .orange : .green
    }

    private var statusText: String {
        guard let quota = model.quotaStatus else {
            return model.lastError ?? L("连接中…", "Connecting…")
        }
        if quota.ordinaryUsageAllowed == nil {
            return L("额度状态未知 · 暂停自动恢复", "Quota unknown · auto-resume paused")
        }
        if quota.isLimited || quota.ordinaryUsageAllowed == false {
            if let cd = model.countdownText() {
                return L("已到用量上限 · \(cd)后恢复", "Usage limit reached · resets in \(cd)")
            }
            return L("已到用量上限", "Usage limit reached")
        }
        return L("用量正常 · 剩余 \(quota.remainingPercent)%", "Usage OK · \(quota.remainingPercent)% remaining")
    }

    // MARK: - 用量（固定显示在顶部）

    private var usageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let rl = model.rateLimits {
                windowBar(title: L("5小时剩余", "5h left"), window: rl.rateLimits.primary, color: .orange)
                windowBar(title: L("每周剩余", "Week left"), window: rl.rateLimits.secondary, color: .blue)
                HStack {
                    Text(L("计划：", "Plan: ") + (rl.rateLimits.planType ?? "?"))
                    Spacer()
                    if let balance = rl.rateLimits.credits?.balance {
                        Text(L("点数余额：", "Credit balance: ") + balance)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let quota = model.quotaStatus {
                    Text(quota.ordinaryUsageAllowed == true
                         ? L("后端许可：允许（自动恢复仍会二次确认）", "Backend permission: allowed (auto-resume still double-checks)")
                         : L("后端许可：等待/未知（不会自动发送）", "Backend permission: waiting/unknown (no auto-send)"))
                        .font(.caption2)
                        .foregroundStyle(quota.ordinaryUsageAllowed == true ? Color.green : Color.orange)
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("读取用量中…", "Reading usage…")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func windowBar(title: String, window: RateLimitWindow?, color: Color) -> some View {
        let used = window?.usedPercent ?? 0
        let remaining = max(0, 100 - used)
        return HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .frame(width: 74, alignment: .leading)
            ProgressView(value: Double(remaining), total: 100)
                .tint(used >= 100 ? .red : (used >= 80 ? .orange : color))
            Text("\(remaining)%")
                .font(.caption)
                .monospacedDigit()
                .frame(width: 38, alignment: .trailing)
            Text(resetText(window))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
        }
    }

    private func resetText(_ window: RateLimitWindow?) -> String {
        guard let resetsAt = window?.resetsAt else { return "--" }
        let date = Date(timeIntervalSince1970: Double(resetsAt))
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    // MARK: - 暂停对话（按项目分组）

    private var filteredPaused: [PausedThread] {
        ThreadSearch.filter(model.pausedThreads, query: searchText)
    }

    private var filteredAll: [PausedThread] {
        ThreadSearch.filter(model.allThreads, query: searchText)
    }

    /// 按项目路径分组，保留「最新在前」的原始顺序
    private func groupByProject(_ threads: [PausedThread]) -> [(name: String, threads: [PausedThread])] {
        var order: [(name: String, threads: [PausedThread])] = []
        var seen = Set<String>()
        for paused in threads {
            let key = paused.cwd
            if !seen.contains(key) {
                seen.insert(key)
                let name = key.isEmpty ? L("未分类", "Uncategorized") : (key as NSString).lastPathComponent
                order.append((name, threads.filter { $0.cwd == key }))
            }
        }
        return order
    }

    private var pausedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(searchText.isEmpty
                     ? L("暂停的对话（\(model.pausedThreads.count)）", "Paused chats (\(model.pausedThreads.count))")
                     : L("暂停的对话（\(filteredPaused.count)/\(model.pausedThreads.count)）", "Paused chats (\(filteredPaused.count)/\(model.pausedThreads.count))"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !model.ignoredThreadIds.isEmpty {
                    Button(L("恢复已忽略（\(model.ignoredThreadIds.count)）",
                             "Restore ignored (\(model.ignoredThreadIds.count))")) {
                        model.restoreIgnoredThreads()
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(L("恢复所有被忽略的对话（不会删除 Codex 记录）",
                            "Restore all ignored chats (Codex data is untouched)"))
                }
                if !filteredPaused.isEmpty {
                    let pausedIds = Set(filteredPaused.map { $0.threadId })
                    Button(pausedIds.isSubset(of: model.selectedThreadIds)
                           ? L("取消全选", "Clear all")
                           : L("全选", "Select all")) {
                        if pausedIds.isSubset(of: model.selectedThreadIds) {
                            model.selectedThreadIds.subtract(pausedIds)
                        } else {
                            model.selectedThreadIds.formUnion(pausedIds)
                        }
                    }
                    .font(.caption)
                }
            }
            if model.pausedThreads.isEmpty {
                Text(L("未找到因用量暂停的对话", "No usage-paused chats found"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if filteredPaused.isEmpty {
                Text(L("没有匹配的暂停对话", "No paused chats match the search"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // 列头
                HStack(spacing: 6) {
                    Text(L("项目", "Project"))
                        .frame(width: 88, alignment: .leading)
                    Text(L("对话", "Chat"))
                    Spacer()
                    Text(L("恢复时间", "Recovery"))
                        .frame(width: 74, alignment: .trailing)
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 18)

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(groupByProject(filteredPaused).enumerated()), id: \.offset) { _, group in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.name)
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.secondary)
                                ForEach(group.threads, id: \.threadId) { paused in
                                    threadRow(paused, showRecovery: true)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
        }
    }

    // MARK: - 全部对话（默认收起，可勾选任意对话参与自动继续）

    private var allSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                // 标题行：点击折叠/展开
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { allExpanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: allExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(searchText.isEmpty
                             ? L("全部对话（\(model.allThreads.count)）", "All chats (\(model.allThreads.count))")
                             : L("全部对话（\(filteredAll.count)/\(model.allThreads.count)）", "All chats (\(filteredAll.count)/\(model.allThreads.count))"))
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(allExpanded
                      ? L("收起", "Collapse")
                      : L("展开全部对话", "Expand all chats"))

                Spacer()

                if allExpanded, !filteredAll.isEmpty {
                    let allIds = Set(filteredAll.map { $0.threadId })
                    Button(allIds.isSubset(of: model.selectedThreadIds)
                           ? L("取消全选", "Clear all")
                           : L("全选", "Select all")) {
                        if allIds.isSubset(of: model.selectedThreadIds) {
                            model.selectedThreadIds.subtract(allIds)
                        } else {
                            model.selectedThreadIds.formUnion(allIds)
                        }
                    }
                    .font(.caption)
                }
            }

            if allExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(groupByProject(filteredAll).enumerated()), id: \.offset) { _, group in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.name)
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.secondary)
                                ForEach(group.threads, id: \.threadId) { thread in
                                    threadRow(thread, showRecovery: false)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
    }

    private func threadRow(_ paused: PausedThread, showRecovery: Bool) -> some View {
        HStack(spacing: 4) {
            Toggle(isOn: Binding(
                get: { model.selectedThreadIds.contains(paused.threadId) },
                set: { on in
                    if on {
                        model.selectedThreadIds.insert(paused.threadId)
                    } else {
                        model.selectedThreadIds.remove(paused.threadId)
                    }
                }
            )) {
                HStack(spacing: 6) {
                    Text("–")
                        .foregroundStyle(.secondary)
                    Text(paused.title)
                        .font(.subheadline)
                        .lineLimit(1)
                    if let goal = model.goalStatuses[paused.threadId] {
                        goalBadge(goal)
                    }
                    Spacer(minLength: 4)
                    if showRecovery, let hint = paused.recoveryHint {
                        Text(cleanHint(hint))
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(palette.accent)
                    }
                }
                .contentShape(Rectangle())
                // 双击在 Codex 中打开该对话
                .onTapGesture(count: 2) {
                    model.openInCodex(threadId: paused.threadId)
                }
                .help(L("双击在 Codex 中打开该对话", "Double-click to open in Codex"))
            }
            .toggleStyle(.checkbox)

            Menu {
                Button {
                    model.ignoreThread(paused)
                } label: {
                    Label(L("忽略（仅本 App 隐藏）", "Ignore (hide in this app only)"),
                          systemImage: "eye.slash")
                }
                Button(role: .destructive) {
                    model.requestDelete(paused)
                } label: {
                    Label(L("删除对话…", "Delete chat…"), systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(model.isDeleting)
            .help(L("忽略或删除该对话", "Ignore or delete this chat"))
        }
        .contextMenu {
            Button {
                model.ignoreThread(paused)
            } label: {
                Label(L("忽略（仅本 App 隐藏）", "Ignore (hide in this app only)"),
                      systemImage: "eye.slash")
            }
            Button(role: .destructive) {
                model.requestDelete(paused)
            } label: {
                Label(L("删除对话…", "Delete chat…"), systemImage: "trash")
            }
        }
    }

    private func goalBadge(_ status: GoalStatus) -> some View {
        let text: String
        let color: Color
        switch status {
        case .usageLimited:
            text = L("Goal 等待额度", "Goal waiting")
            color = .orange
        case .active:
            text = L("Goal 进行中", "Goal active")
            color = .blue
        case .paused:
            text = L("Goal 已暂停", "Goal paused")
            color = .secondary
        case .blocked:
            text = L("Goal 受阻", "Goal blocked")
            color = .red
        case .budgetLimited:
            text = L("Goal 预算", "Goal budget")
            color = .orange
        case .complete:
            text = L("Goal 完成", "Goal complete")
            color = .green
        }
        return Text(text)
            .font(.caption2)
            .foregroundStyle(color)
            .lineLimit(1)
    }

    /// 去掉恢复提示末尾的句点，如 "7:27 PM." -> "7:27 PM"
    private func cleanHint(_ hint: String) -> String {
        hint.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    // MARK: - 控制（自动继续模块，轻拟物主卡片：纯白、不使用阴影）

    /// 轻拟物卡片：纯白背景 + 细描边（无渐变、无阴影）
    private func softCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )
    }

    private var controlsSection: some View {
        softCard {
            // 主开关：用量恢复后自动继续
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("用量恢复后自动继续", "Auto-continue after usage resets"))
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text(L("用量窗口重置后，自动把指令发送到已勾选的对话",
                           "When the usage window resets, the command is sent to all selected chats automatically."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $model.autoContinue)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Divider()
                .overlay(palette.divider)

            // 指令输入（默认收起，点标题展开）
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { commandExpanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: commandExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(L("指令", "Command"))
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !commandExpanded, !commandIsEmpty {
                            Text(commandPreview)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .frame(maxWidth: 190, alignment: .trailing)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("展开多行指令编辑器", "Show the multi-line command editor"))

                if commandExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ZStack(alignment: .topLeading) {
                            if commandIsEmpty {
                                Text(L("输入继续指令，支持多行…", "Enter a continuation prompt (multi-line)…"))
                                    .font(.system(size: NSFont.systemFontSize))
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 8)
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
                        }
                        .background(palette.inset)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 1)
                        )

                        HStack(spacing: 8) {
                            Text(L("Enter 换行 · 自动保存", "Enter for newline · auto-saved"))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Button(L("清空", "Clear")) {
                                model.clearContinueCommand()
                            }
                            .font(.caption2)
                            .buttonStyle(.borderless)
                            Button(L("恢复默认", "Reset")) {
                                model.resetContinueCommand()
                            }
                            .font(.caption2)
                            .buttonStyle(.borderless)
                        }

                        if commandIsEmpty {
                            Label(L("指令为空，自动恢复不会发送",
                                    "Command is empty; auto-resume will not send"),
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }

            // 立即继续（大按钮）
            Button {
                Task { await model.manualContinue() }
            } label: {
                HStack(spacing: 6) {
                    if model.isWorking || model.isAutomating {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(model.isAutomating && model.lastBatchWasAutomatic
                             ? L("自动恢复中…", "Auto-resuming…")
                             : L("继续中…", "Continuing…"))
                    } else {
                        Image(systemName: "paperplane.fill")
                        Text(L("立即继续", "Continue Now"))
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [palette.buttonTop, palette.buttonBottom],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isWorking || model.isAutomating || commandIsEmpty)
            .opacity((model.isWorking || model.isAutomating || commandIsEmpty) ? 0.75 : 1)

            if model.isAutomating || model.isWorking {
                Button {
                    model.stopAutomation()
                } label: {
                    Label(L("停止本轮", "Stop this round"), systemImage: "stop.circle")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    // MARK: - 日志 Tab（文案按当前语言显示，切换语言后旧日志也会跟随切换）

    private var logTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("运行日志", "Activity log"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L("共 \(model.logLines.count) 条", "\(model.logLines.count) entries"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Button(L("打开日志文件夹", "Open log folder")) {
                    model.openLogFolder()
                }
                .font(.caption2)
                .buttonStyle(.link)
            }
            if let error = model.logArchiveError {
                Text(L("日志写入失败：\(error)", "Log write failed: \(error)"))
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            if model.logLines.isEmpty {
                Text(L("暂无日志", "No logs yet"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(model.logLines.enumerated().reversed()), id: \.offset) { _, entry in
                            Text("[\(entry.time)] \(entry.display)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 400)
                .frame(maxWidth: .infinity)
                .background(palette.logBackground)
                .cornerRadius(6)
            }
        }
    }
}
