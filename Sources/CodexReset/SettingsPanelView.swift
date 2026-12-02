import SwiftUI

/// 独立设置窗口内容（右上角齿轮打开，避免在面板内做遮罩）
struct SettingsPanelView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    private var palette: AppPalette { AppPalette(scheme: colorScheme) }
    /// 是否在概览中显示「全部对话」模块
    @AppStorage("showAllThreads") private var showAllThreads = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(palette.accent)
                Text(L("设置", "Settings"))
                    .font(.headline)
            }
            settingsCard
        }
        .padding(16)
        .frame(width: 360)
        .background(palette.background)
    }

    /// 语言选择绑定到 AppModel.language（切换后经 objectWillChange 刷新全界面）
    private var languageBinding: Binding<String> {
        Binding(
            get: { self.model.language },
            set: { self.model.language = $0 }
        )
    }

    /// 白色圆角卡片，装设置项
    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 显示全部对话
            HStack(spacing: 10) {
                Text(L("显示全部对话", "Show all chats"))
                    .font(.subheadline)
                Spacer()
                Toggle("", isOn: $showAllThreads)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            .help(L("在概览中显示全部对话，可勾选任意对话参与自动继续",
                    "Show all chats in Overview so any chat can be selected for auto-continue."))

            Divider()
                .overlay(palette.divider)

            // 语言
            HStack(spacing: 10) {
                Text(L("语言", "Language"))
                    .font(.subheadline)
                Spacer()
                Picker("", selection: languageBinding) {
                    Text(L("跟随系统", "System")).tag("system")
                    Text("中文").tag("zh")
                    Text("English").tag("en")
                }
                .pickerStyle(.segmented)
                .frame(width: 205)
            }

            Divider()
                .overlay(palette.divider)

            // Scoped idle-sleep prevention for selected waiting/running chats
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $model.keepAwakeForSelectedTasks) {
                    Text(L("等待恢复时防止睡眠", "Prevent sleep while waiting"))
                        .font(.subheadline)
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Text(L("只在已勾选的任务等待额度恢复或正在执行时，防止 Mac 因空闲进入系统睡眠；结束后自动恢复正常睡眠。显示器仍可熄灭。",
                       "Keep your Mac awake only while a selected task is waiting for quota or running. Normal idle sleep returns automatically afterward; the display may still turn off."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if model.keepAwakeForSelectedTasks {
                    Label(
                        model.idleSleepPreventionActive
                            ? L("正在保持唤醒", "Keeping Mac awake")
                            : L("待命：没有需要保持唤醒的任务", "Standby: no task requires wakefulness"),
                        systemImage: model.idleSleepPreventionActive ? "moon.zzz.slash" : "moon.zzz"
                    )
                    .font(.caption2)
                    .foregroundStyle(model.idleSleepPreventionActive ? Color.green : Color.secondary)
                }

                Text(L("可能增加耗电；不会阻止合盖、手动睡眠或电池耗尽。",
                       "May use more battery. Does not prevent lid-close sleep, manual sleep or battery depletion."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Divider()
                .overlay(palette.divider)

            Text(L("CodexReset 只读取本地状态库，不会修改 ~/.codex/config.toml。继续对话通过本机 app-server 完成。",
                   "CodexReset only reads local state and never modifies ~/.codex/config.toml. Continuations go through the local app-server."))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
                .overlay(palette.divider)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L("诊断", "Diagnostics"))
                        .font(.caption)
                        .fontWeight(.medium)
                    Spacer()
                    Button(L("打开日志文件夹", "Open log folder")) {
                        model.openLogFolder()
                    }
                    .font(.caption2)
                    .buttonStyle(.link)
                }
                Text(model.diagnosticsText())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L("Goal 仅保存状态，不保存 objective 文本。",
                       "Only Goal status is kept in memory; objective text is not stored."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 1)
        )
    }
}
