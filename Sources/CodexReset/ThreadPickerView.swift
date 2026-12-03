import SwiftUI
import AppKit

/// 选择对话是主面板内部的一页：返回、搜索、筛选和勾选都在同一 Popover 中完成。
struct ThreadPickerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }

    let onDone: () -> Void

    @State private var searchText = ""
    @State private var filter = 1
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            searchRow
            Divider()
            threadList
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                searchFocused = true
            }
        }
        .onExitCommand(perform: onDone)
        .alert(
            L("删除对话？", "Delete chat?"),
            isPresented: Binding(
                get: { model.pendingDeletion != nil },
                set: { if !$0 { model.cancelDelete() } }
            ),
            presenting: model.pendingDeletion
        ) { thread in
            Button(L("取消", "Cancel"), role: .cancel) { model.cancelDelete() }
            Button(L("删除", "Delete"), role: .destructive) {
                Task { @MainActor in await model.confirmDelete(thread) }
            }
        } message: { thread in
            Text(L("将永久删除「\(thread.title)」及其本地对话记录（含派生子对话），无法恢复。",
                   "This permanently deletes \"\(thread.title)\" and its local records (including child chats). This cannot be undone."))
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
    }

    // MARK: - Header / search

    private var header: some View {
        HStack(spacing: 6) {
            Text(L("选择对话", "Choose Chats"))
                .font(RestDesign.heading)
            Spacer(minLength: 4)

            Text(L("已选 \(model.selectedThreadIds.count)",
                   "\(model.selectedThreadIds.count) selected"))
                .font(RestDesign.detail)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Menu {
                Button {
                    Task { @MainActor in
                        await model.refreshAllThreadsAsync()
                    }
                } label: {
                    Label(L("刷新列表", "Refresh list"), systemImage: "arrow.clockwise")
                }
                if !model.ignoredThreadIds.isEmpty {
                    Divider()
                    Button {
                        model.restoreIgnoredThreads()
                    } label: {
                        Label(L("恢复已忽略（\(model.ignoredThreadIds.count)）",
                                "Restore ignored (\(model.ignoredThreadIds.count))"),
                              systemImage: "eye")
                    }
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
            .accessibilityLabel(Text(L("列表操作", "List actions")))
            .help(L("更多操作", "More actions"))

            Button(L("完成", "Done"), action: onDone)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
                .help(L("返回概览", "Back to overview"))
        }
        .padding(.horizontal, RestDesign.inset)
        .frame(height: 44)
    }

    private var searchRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(RestDesign.symbol)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(L("搜索对话或项目", "Search chats or projects"), text: $searchText)
                    .textFieldStyle(.plain)
                    .font(RestDesign.body)
                    .focused($searchFocused)
                    .accessibilityLabel(Text(L("搜索对话或项目", "Search chats or projects")))
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        DispatchQueue.main.async { searchFocused = true }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(RestDesign.detail)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(L("清除搜索", "Clear search")))
                }
            }
            .padding(.horizontal, RestDesign.gap)
            .frame(height: RestDesign.control)
            .background(.quinary, in: RoundedRectangle(cornerRadius: RestDesign.radius))

            filterMenu
        }
        .padding(.horizontal, RestDesign.inset)
        .padding(.bottom, RestDesign.gap)
    }

    private var filterMenu: some View {
        Menu {
            Button {
                filter = 0
            } label: {
                Text(L("暂停 \(model.pausedThreads.count)", "Paused \(model.pausedThreads.count)"))
            }
            Button {
                filter = 1
            } label: {
                Text(L("全部 \(allCandidateCount)", "All \(allCandidateCount)"))
            }
        } label: {
            Text(filter == 0
                 ? L("暂停 \(model.pausedThreads.count)", "Paused \(model.pausedThreads.count)")
                 : L("全部 \(allCandidateCount)", "All \(allCandidateCount)"))
                .font(RestDesign.detail)
                .lineLimit(1)
                .monospacedDigit()
        }
        .menuStyle(.button)

        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel(Text(L("筛选对话", "Filter chats")))
    }

    // MARK: - List

    private var threadList: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(spacing: 0) {
                if displayed.isEmpty {
                    emptyState
                } else {
                    ForEach(displayed, id: \.threadId) { thread in
                        row(thread)
                        Divider()
                            .padding(.leading, 46)
                            .padding(.trailing, RestDesign.inset)
                    }
                }
            }
            .padding(.bottom, 8)
        }
    }

    private func row(_ thread: PausedThread) -> some View {
        let selected = model.selectedThreadIds.contains(thread.threadId)
        let paused = model.pausedThreads.contains { $0.threadId == thread.threadId }
        let hasGoal = model.goalStatuses[thread.threadId] != nil

        return HStack(spacing: 8) {
            Toggle(isOn: selectionBinding(thread)) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(thread.title.isEmpty ? L("未命名对话", "Untitled chat") : thread.title)
                        .font(RestDesign.rowTitle)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .truncationMode(.tail)

                    HStack(spacing: 4) {
                        Text(ThreadDisplay.projectName(thread.cwd))
                            .font(RestDesign.detail)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if hasGoal {
                            GoalBadge()
                        }
                        if paused {
                            Text(L("额度暂停", "Quota paused"))
                                .font(RestDesign.detail)
                                .foregroundStyle(palette.warningText)
                                .fixedSize()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .toggleStyle(.checkbox)
            .controlSize(.regular)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(Text(thread.title.isEmpty ? L("未命名对话", "Untitled chat") : thread.title))
            .accessibilityValue(Text(selected ? L("已选择", "Selected") : L("未选择", "Not selected")))

            Menu {
                Button {
                    model.openInCodex(threadId: thread.threadId)
                } label: {
                    Label(L("在 Codex 中打开", "Open in Codex"), systemImage: "arrow.up.forward.app")
                }
                Divider()
                Button {
                    model.ignoreThread(thread)
                } label: {
                    Label(L("忽略（仅本 App 隐藏）", "Ignore (hide in this app only)"),
                          systemImage: "eye.slash")
                }
                .disabled(selected)
                Button(role: .destructive) {
                    model.requestDelete(thread)
                } label: {
                    Label(L("删除对话…", "Delete chat…"), systemImage: "trash")
                }
                .disabled(selected)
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
            .help(selected
                  ? L("已勾选自动恢复；先取消勾选再忽略或删除",
                      "Selected for auto-resume; uncheck before ignoring or deleting")
                  : L("在 Codex 中打开、忽略或删除", "Open in Codex, ignore or delete"))
        }
        .padding(.horizontal, RestDesign.inset)
        .padding(.vertical, RestDesign.tight)
        .frame(minHeight: RestDesign.taskRow)
        .background(selected ? palette.selectionBackground : Color.clear)
        .contentShape(Rectangle())
        .animation(Motion.feedback(reduceMotion: reduceMotion), value: selected)
        .help("\(thread.title)\n\(ThreadDisplay.projectName(thread.cwd))")
    }

    private func selectionBinding(_ thread: PausedThread) -> Binding<Bool> {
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

    private var emptyState: some View {
        VStack(spacing: 5) {
            Text(searchText.isEmpty
                 ? L("没有可选择的对话", "No chats to choose")
                 : L("没有匹配的对话", "No matching chats"))
                .font(RestDesign.rowTitle)
            Text(searchText.isEmpty
                 ? (filter == 0
                    ? L("当前没有因额度暂停的对话。", "No chats are paused by quota.")
                    : L("Codex 对话同步后会显示在这里。", "Codex chats appear here after syncing."))
                 : L("清除搜索以查看全部对话。", "Clear the search to see all chats."))
                .font(RestDesign.detail)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 32)
        .padding(.bottom, 24)
    }

    // MARK: - Data

    private var mergedCandidates: [PausedThread] {
        var seen = Set<String>()
        var merged: [PausedThread] = []
        for thread in model.pausedThreads + model.allThreads
        where seen.insert(thread.threadId).inserted {
            merged.append(thread)
        }
        return merged
    }

    private var allCandidateCount: Int {
        mergedCandidates.count
    }

    private var displayed: [PausedThread] {
        let base = filter == 0 ? model.pausedThreads : mergedCandidates
        return ThreadSearch.filter(base, query: searchText)
    }
}

private struct GoalBadge: View {
    var body: some View {
        Text("Goal")
            .font(RestDesign.detail)
            .foregroundStyle(.secondary)
            .fixedSize()
            .accessibilityLabel(Text(L("Goal 对话", "Goal chat")))
    }
}
