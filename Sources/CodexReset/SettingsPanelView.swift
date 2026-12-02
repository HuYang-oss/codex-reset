import SwiftUI

/// 独立设置窗口内容。窗口标题就是唯一标题，不再在正文重复「设置」。
/// 日志属于高级诊断，放在 DisclosureGroup 中，不进入日常概览。
struct SettingsPanelView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }

    @AppStorage("showAllThreads") private var showAllThreads = true
    @State private var diagnosticsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionTitle(L("通用", "General"))
            generalCard

            sectionTitle(L("高级", "Advanced"))
            advancedCard

            Text(L("CodexReset 只读取本地状态库，不会修改 ~/.codex/config.toml。恢复通过本机 app-server 完成。",
                   "CodexReset only reads local state and never edits ~/.codex/config.toml. Recovery runs through the local app-server."))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 440)
        // 标准设置窗口使用系统窗口背景；不叠加自定义不透明色。
        .onChange(of: model.language) { _ in
            Task { @MainActor in AppMainMenu.install() }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }

    private var generalCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingToggleRow(
                title: L("显示全部对话", "Show all chats"),
                isOn: $showAllThreads,
                help: L("在概览中显示其他对话，可手动恢复或发送自定义指令。",
                        "Show other chats in Overview for manual recovery or custom prompts.")
            )

            Divider().overlay(palette.divider)

            HStack(spacing: 12) {
                Text(L("语言", "Language"))
                    .font(.system(size: 13))
                Spacer()
                Picker("", selection: languageBinding) {
                    Text(L("跟随系统", "System")).tag("system")
                    Text("中文").tag("zh")
                    Text("English").tag("en")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 238)
                .accessibilityLabel(Text(L("语言", "Language")))
            }

            Divider().overlay(palette.divider)

            VStack(alignment: .leading, spacing: 6) {
                settingToggleRow(
                    title: L("等待恢复时防止睡眠", "Prevent sleep while waiting"),
                    isOn: $model.keepAwakeForSelectedTasks,
                    help: L("只在已选任务等待额度或执行时阻止空闲睡眠。",
                            "Prevent idle sleep only while selected tasks wait for quota or run.")
                )

                Text(L("只在已勾选任务等待额度恢复或正在执行时，防止 Mac 因空闲进入系统睡眠；结束后自动恢复正常睡眠。显示器仍可熄灭。",
                       "Keep your Mac awake only while a selected task is waiting for quota or running. Normal idle sleep returns afterward; the display may still turn off."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if model.keepAwakeForSelectedTasks {
                    Label(
                        model.idleSleepPreventionActive
                            ? L("正在保持唤醒", "Keeping Mac awake")
                            : L("待命：没有需要保持唤醒的任务", "Standby: no task requires wakefulness"),
                        systemImage: model.idleSleepPreventionActive ? "moon.zzz.fill" : "moon.zzz"
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }

                Text(L("可能增加耗电；不会阻止合盖、手动睡眠或电池耗尽。",
                       "May use more battery. Does not prevent lid-close sleep, manual sleep, or battery depletion."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(cardBackground)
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
                    .font(.system(size: 13))
                Spacer()
                if !model.accessibilityAuthorized {
                    Button(L("打开系统设置…", "Open System Settings…")) {
                        model.openAccessibilitySettings()
                    }
                    .font(.system(size: 13))
                }
            }
            Text(L("仅影响可选的 GUI 兜底；本地 app-server 恢复不受影响。",
                   "Affects the optional GUI fallback only; local app-server recovery is unaffected."))
                .font(.system(size: 11))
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
                        .font(.system(size: 13))
                        .buttonStyle(.link)

                        Spacer()

                        if !model.logLines.isEmpty {
                            Text(L("\(model.logLines.count) 条日志", "\(model.logLines.count) entries"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let logArchiveError = model.logArchiveError {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.warningText)
                                .accessibilityHidden(true)
                            Text(L("日志写入失败：\(logArchiveError)", "Log write failed: \(logArchiveError)"))
                                .font(.system(size: 11))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if model.logLines.isEmpty {
                        Text(L("暂无日志", "No logs yet"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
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
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 1)
                        )
                    }

                    Text(L("Goal 仅保存状态，不保存 objective 文本。",
                           "Only Goal status is kept; objective text is not stored."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            } label: {
                Label(L("诊断与日志", "Diagnostics & Log"), systemImage: "stethoscope")
                    .font(.system(size: 13, weight: .medium))
            }
            .accessibilityValue(Text(diagnosticsExpanded
                                     ? L("已展开", "Expanded")
                                     : L("已收起", "Collapsed")))
        }
        .padding(16)
        .background(cardBackground)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(palette.card)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )
    }

    private func settingToggleRow(title: String, isOn: Binding<Bool>, help: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13))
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

    private var languageBinding: Binding<String> {
        Binding(
            get: { model.language },
            set: { model.language = $0 }
        )
    }
}
