import SwiftUI
import AppKit

/// 独立的对话选择窗口：搜索、暂停/全部筛选、勾选守护任务。
/// 从主面板拆出，避免把 50+ 条历史对话堆在 Popover 里。
struct ThreadPickerView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }

    let onClose: () -> Void
    let focusSearchOnAppear: Bool

    @State private var searchText = ""
    @State private var filter = 0
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(palette.divider)
            searchField
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 10)
            Picker("", selection: $filter) {
                Text(L("暂停 \(model.pausedThreads.count)", "Paused \(model.pausedThreads.count)")).tag(0)
                Text(L("全部 \(allCandidateCount)", "All \(allCandidateCount)")).tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: 0) {
                    if displayed.isEmpty {
                        emptyState
                    } else {
                        ForEach(displayed, id: \.threadId) { thread in
                            row(thread)
                            Divider()
                                .overlay(palette.divider)
                                .padding(.leading, 20)
                        }
                    }
                }
            }
        }
        .frame(width: 440, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            model.refreshPausedThreads()
            model.refreshAllThreads()
            // 没有暂停对话时默认展示全部，避免打开后是一片空白。
            if model.pausedThreads.count < 3 { filter = 1 }
            if focusSearchOnAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    searchFocused = true
                }
            }
        }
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

    // MARK: - Header / search / footer

    private var header: some View {
        HStack(spacing: 10) {
            Text(L("已选 \(model.selectedThreadIds.count) 个",
                   "\(model.selectedThreadIds.count) selected"))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            if !model.ignoredThreadIds.isEmpty {
                Button(L("恢复已忽略（\(model.ignoredThreadIds.count)）",
                         "Restore ignored (\(model.ignoredThreadIds.count))")) {
                    model.restoreIgnoredThreads()
                }
                .font(.system(size: 11))
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("完成", "Done")) {
                onClose()
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(L("搜索对话或项目", "Search chats or projects"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($searchFocused)
                .accessibilityLabel(Text(L("搜索对话或项目", "Search chats or projects")))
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
                .accessibilityLabel(Text(L("清除搜索", "Clear search")))
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 32)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Rows

    private func row(_ thread: PausedThread) -> some View {
        let selected = model.selectedThreadIds.contains(thread.threadId)
        let goal = model.goalStatuses[thread.threadId]
        let paused = model.pausedThreads.contains { $0.threadId == thread.threadId }
        return HStack(spacing: 10) {
            Toggle(isOn: selectionBinding(thread)) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(thread.title)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(projectName(thread.cwd))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if goal != nil {
                            GoalBadge()
                        }
                        if paused {
                            Text(L("额度暂停", "Quota paused"))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.warningText)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .toggleStyle(.checkbox)
            .controlSize(.regular)
            .frame(maxWidth: .infinity, alignment: .leading)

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
                    .font(.system(size: 13))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .foregroundStyle(.secondary)
            .help(selected
                  ? L("已勾选自动恢复；先取消勾选再忽略或删除",
                      "Selected for auto-resume; uncheck before ignoring or deleting")
                  : L("在 Codex 中打开、忽略或删除", "Open in Codex, ignore or delete"))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? palette.selectionBackground : Color.clear)
        .contentShape(Rectangle())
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
        VStack(spacing: 6) {
            Text(searchText.isEmpty
                 ? L("没有可选择的对话", "No chats to choose")
                 : L("没有匹配的对话", "No matching chats"))
                .font(.system(size: 14, weight: .medium))
            Text(searchText.isEmpty
                 ? L("额度耗尽后暂停的对话会出现在这里。",
                     "Chats paused by a quota limit appear here.")
                 : L("清除搜索以查看全部对话。", "Clear the search to see all chats."))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 32)
    }

    private func projectName(_ cwd: String) -> String {
        guard !cwd.isEmpty else { return L("未分类", "Uncategorized") }
        return (cwd as NSString).lastPathComponent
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
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(.quinary))
            .accessibilityLabel(Text(L("Goal 对话", "Goal chat")))
    }
}
