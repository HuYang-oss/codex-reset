import SwiftUI

/// 独立设置窗口：通用、指令、用量历史、高级诊断。
/// 主面板只保留守护状态与主操作；配置和长内容都在这里。
struct SettingsPanelView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }

    @State private var diagnosticsExpanded = false
    @State private var editorHeight: CGFloat = 88

    private enum Page: String, Hashable {
        case general, prompt, usage, diagnostics
    }

    @State private var page = Page.general

    init() {
        if Bundle.main.bundleIdentifier == "com.codexreset.ProductPreview",
           let name = ProcessInfo.processInfo.environment["CODEXRESET_TEST_SETTINGS_PAGE"],
           let initialPage = Page(rawValue: name) {
            _page = State(initialValue: initialPage)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker(L("设置类别", "Settings category"), selection: $page) {
                Text(L("通用", "General")).tag(Page.general)
                Text(L("续跑指令", "Prompt")).tag(Page.prompt)
                Text(L("用量记录", "Usage")).tag(Page.usage)
                Text(L("诊断", "Diagnostics")).tag(Page.diagnostics)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 440)
            .padding(.horizontal, RestDesign.inset)
            .padding(.vertical, 12)

            Divider()

            switch page {
            case .general: settingsPage { generalCard }
            case .prompt: settingsPage { commandCard }
            case .usage: settingsPage { historyCard }
            case .diagnostics: settingsPage { advancedCard }
            }
        }
        .onChange(of: model.language) { _, _ in AppMainMenu.install() }
    }

    private func settingsPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            content()
                .frame(maxWidth: RestDesign.settingsContentMaximum, alignment: .leading)
                .padding(RestDesign.inset)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var generalCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(L("语言", "Language"))
                    .font(RestDesign.body)
                Spacer()
                Picker("", selection: languageBinding) {
                    Text(L("跟随系统", "System")).tag("system")
                    Text("中文").tag("zh")
                    Text("English").tag("en")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
                .accessibilityLabel(Text(L("语言", "Language")))
            }

            Divider().overlay(palette.divider)

            HStack(spacing: 12) {
                Text(L("菜单栏额度", "Menu Bar Quota"))
                    .font(RestDesign.body)
                Spacer()
                Picker(L("菜单栏额度", "Menu Bar Quota"), selection: $model.menuQuotaWindow) {
                    Text(MenuQuotaWindow.fiveHours.title).tag(MenuQuotaWindow.fiveHours)
                    Text(MenuQuotaWindow.weekly.title).tag(MenuQuotaWindow.weekly)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
                .help(L("选择菜单栏数字与进度环显示的额度周期",
                        "Choose the quota window shown in the menu bar"))
            }

            Divider().overlay(palette.divider)

            VStack(alignment: .leading, spacing: 6) {
                settingToggleRow(
                    title: L("等待恢复时防止睡眠", "Prevent sleep while waiting"),
                    isOn: $model.keepAwakeForSelectedTasks,
                    help: L("只在已选任务等待额度或执行时阻止空闲睡眠。",
                            "Prevent idle sleep only while selected tasks wait for quota or run.")
                )
                Text(L("只在已勾选任务等待额度或执行时阻止系统空闲睡眠；显示器仍可熄灭，不会阻止合盖或手动睡眠。",
                       "Keep the Mac awake only while selected tasks wait for quota or run. The display may still turn off; lid-close sleep is not prevented."))
                    .font(RestDesign.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.keepAwakeForSelectedTasks {
                    Label(
                        model.idleSleepPreventionActive
                            ? L("正在保持唤醒", "Keeping Mac awake")
                            : L("待命：没有需要保持唤醒的任务", "Standby: no task requires wakefulness"),
                        systemImage: model.idleSleepPreventionActive ? "moon.zzz.fill" : "moon.zzz"
                    )
                    .font(RestDesign.detail)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var commandCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("没有 Goal 的对话在恢复或手动继续时发送这条指令。Goal 对话由 Codex 原生续跑，不发送它。",
                   "Chats without a Goal send this prompt on recovery or manual continue. Goal chats resume natively and do not send it."))
                .font(RestDesign.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ZStack(alignment: .topLeading) {
                if commandIsEmpty {
                    Text(L("输入继续指令，支持多行…", "Enter a continuation prompt (multi-line)…"))
                        .font(RestDesign.body)
                        .foregroundStyle(Color(nsColor: .placeholderTextColor))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
                MultilineCommandEditor(
                    text: $model.continueCommand,
                    measuredHeight: $editorHeight,
                    minHeight: 84,
                    maxHeight: 132
                )
                .frame(height: editorHeight)
            }
            .background(palette.inset)
            .clipShape(RoundedRectangle(cornerRadius: RestDesign.radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: RestDesign.radius, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )

            HStack(spacing: 10) {
                Text(L("Enter 换行 · 自动保存", "Enter for newline · auto-saved"))
                    .font(RestDesign.detail)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("清空", "Clear")) {
                    model.clearContinueCommand()
                }
                .font(RestDesign.body)
                .buttonStyle(.borderless)
                Button(L("恢复默认", "Reset")) {
                    model.resetContinueCommand()
                }
                .font(RestDesign.body)
                .buttonStyle(.borderless)
            }

            if commandIsEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(RestDesign.detail)
                        .foregroundStyle(palette.warningText)
                        .accessibilityHidden(true)
                    Text(L("指令为空；没有 Goal 的对话不会自动恢复，也不能手动发送。",
                           "The prompt is empty; chats without a Goal cannot recover or send."))
                        .font(RestDesign.detail)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.resetHistory.isEmpty {
                Text(L("暂无额度重置记录", "No quota resets recorded"))
                    .font(RestDesign.rowTitle)
                Text(L("检测到 5 小时额度窗口重置后，记录会显示在这里。",
                       "Detected resets of the 5-hour quota window appear here."))
                    .font(RestDesign.detail)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(model.resetHistory.prefix(5).enumerated()),
                        id: \.element.id) { index, event in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Circle()
                            .fill(index == 0 ? palette.accent : Color.secondary.opacity(0.45))
                            .frame(width: 7, height: 7)
                            .padding(.top, 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("\(shortDate(event.windowStart)) 窗口开始",
                                   "\(shortDate(event.windowStart)) window start"))
                                .font(RestDesign.body)
                            Text(historyDetail(event))
                                .font(RestDesign.detail)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    private var advancedCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: model.accessibilityAuthorized
                      ? "checkmark.circle.fill"
                      : "exclamationmark.triangle.fill")
                    .foregroundStyle(model.accessibilityAuthorized
                                     ? palette.successText
                                     : palette.warningText)
                    .accessibilityHidden(true)
                Text(model.accessibilityAuthorized
                     ? L("辅助功能已授权", "Accessibility granted")
                     : L("辅助功能未授权", "Accessibility not granted"))
                    .font(RestDesign.body)
                Spacer()
                if !model.accessibilityAuthorized {
                    Button(L("打开系统设置…", "Open System Settings…")) {
                        model.openAccessibilitySettings()
                    }
                    .font(RestDesign.body)
                }
            }
            Text(L("仅影响可选的 GUI 兜底；本地 app-server 恢复不受影响。",
                   "Affects the optional GUI fallback only; local app-server recovery is unaffected."))
                .font(RestDesign.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider().overlay(palette.divider)

            DisclosureGroup(isExpanded: $diagnosticsExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.diagnosticsText())
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 12) {
                        Button(L("打开日志文件夹", "Open log folder")) {
                            model.openLogFolder()
                        }
                        .font(RestDesign.body)
                        .buttonStyle(.link)
                        Spacer()
                        if !model.logLines.isEmpty {
                            Text(L("\(model.logLines.count) 条日志", "\(model.logLines.count) entries"))
                                .font(RestDesign.detail)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let logArchiveError = model.logArchiveError {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(RestDesign.detail)
                                .foregroundStyle(palette.warningText)
                                .accessibilityHidden(true)
                            Text(L("日志写入失败：\(logArchiveError)", "Log write failed: \(logArchiveError)"))
                                .font(RestDesign.detail)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if !model.logLines.isEmpty {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(model.logLines.suffix(200).reversed().enumerated()),
                                        id: \.offset) { _, entry in
                                    Text("[\(entry.time)] \(entry.display)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(8)
                        }
                        .frame(maxHeight: 190)
                        .background(palette.logBackground)
                        .clipShape(RoundedRectangle(cornerRadius: RestDesign.radius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: RestDesign.radius, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 1)
                        )
                    }

                    Text(L("Goal 仅保存状态，不保存目标正文。",
                           "Only the Goal status is stored."))
                        .font(RestDesign.detail)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            } label: {
                Label(L("诊断与日志", "Diagnostics & Log"), systemImage: "stethoscope")
                    .font(RestDesign.rowTitle)
            }
            .accessibilityValue(Text(diagnosticsExpanded
                                     ? L("已展开", "Expanded")
                                     : L("已收起", "Collapsed")))
        }
    }

    private func settingToggleRow(title: String, isOn: Binding<Bool>, help: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(RestDesign.body)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(Text(title))
                .accessibilityHint(Text(help))
        }
        .help(help)
    }

    private var commandIsEmpty: Bool {
        model.continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func historyDetail(_ event: UsageResetEvent) -> String {
        let date = shortDate(event.nextResetAt)
        guard (0...100).contains(event.usedPercent) else {
            return L("下次重置 \(date) · 用量未知", "Next reset \(date) · Usage unavailable")
        }
        let used = Int(event.usedPercent)
        return L("下次重置 \(date) · 记录时用量 \(used)%",
                 "Next reset \(date) · \(used)% used")
    }

    private func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.setLocalizedDateFormatFromTemplate("MdHHmm")
        return formatter.string(from: date)
    }

    private var languageBinding: Binding<String> {
        Binding(
            get: { model.language },
            set: { model.language = $0 }
        )
    }
}
