import SwiftUI
import AppKit

/// 自适应浅色/深色配色。
///
/// 原则：
/// - 背景、表面、分隔线、强调色全部使用系统语义色，跟随用户强调色、
///   深浅色、Increase Contrast 与 Reduce Transparency；
/// - 橙色只表达“警告/额度偏低”，不再同时承担品牌强调和选中态；
/// - 内容层不使用 Liquid Glass；系统 Popover 自带材质由系统处理；
/// - 自定义状态色仅用于图标/进度等非正文元素，正文一律 `.primary`/`.secondary`。
struct AppPalette {
    let scheme: ColorScheme

    /// 仅用于本机 UI 回归截图；正常运行时跟随系统。
    private var forcedDark: Bool? {
        switch ProcessInfo.processInfo.environment["CODEXRESET_APPEARANCE"]?.lowercased() {
        case "dark": return true
        case "light": return false
        default: return nil
        }
    }

    private var dark: Bool { forcedDark ?? (scheme == .dark) }

    /// 设置窗口/普通测试窗口的内容背景。Popover 不使用它（让系统玻璃透出）。
    var background: Color {
        Color(nsColor: .windowBackgroundColor)
    }

    /// 内容卡片/分组表面，使用系统控件背景。
    var card: Color {
        Color(nsColor: .controlBackgroundColor)
    }

    /// 输入框、编辑器等文本表面。
    var inset: Color {
        Color(nsColor: .textBackgroundColor)
    }

    var border: Color {
        Color(nsColor: .separatorColor)
    }

    var divider: Color {
        Color(nsColor: .separatorColor)
    }

    /// 交互强调色：跟随系统强调色，不再使用固定暖橙。
    var accent: Color {
        Color.accentColor
    }

    /// 选中行背景：低饱和强调色 tint，文字仍用 `.primary`。
    var selectionBackground: Color {
        Color.accentColor.opacity(dark ? 0.16 : 0.09)
    }

    /// 警告条背景/边框：橙色只作为状态信号。
    var warningBackground: Color {
        Color(nsColor: .systemYellow).opacity(dark ? 0.14 : 0.12)
    }

    var warningBorder: Color {
        Color(nsColor: .systemOrange).opacity(0.35)
    }

    /// 警告图标/边框使用的深色琥珀；正文不要用它。
    var warningText: Color {
        dark ? Color(red: 1.0, green: 0.80, blue: 0.43)
             : Color(red: 0.55, green: 0.30, blue: 0.0)
    }

    /// 成功/失败图标色；仅用于小图标或进度，正文用 `.primary`。
    var successText: Color {
        dark ? Color(nsColor: .systemGreen)
             : Color(red: 0.12, green: 0.39, blue: 0.20)
    }

    var dangerText: Color {
        dark ? Color(nsColor: .systemRed)
             : Color(red: 0.67, green: 0.13, blue: 0.10)
    }

    /// 额度条：充裕绿色、临界橙色、耗尽红色（与百分比文字双重编码）。
    func quotaBarColor(remaining: Int) -> Color {
        if remaining <= 20 { return Color(nsColor: .systemRed) }
        if remaining < 50 { return Color(nsColor: .systemOrange) }
        return Color(nsColor: .systemGreen)
    }

    /// 状态图标颜色。TaskTone 本身已表达语义，这里只提供系统色。
    func statusColor(for tone: TaskTone) -> Color {
        switch tone {
        case .neutral:
            return Color(nsColor: .secondaryLabelColor)
        case .waiting, .warning:
            return Color(nsColor: .systemOrange)
        case .active:
            return Color.accentColor
        case .success:
            return Color(nsColor: .systemGreen)
        case .failure:
            return Color(nsColor: .systemRed)
        }
    }

    /// 键盘焦点指示器（系统统一焦点环颜色）。
    var focusRing: Color {
        Color(nsColor: .keyboardFocusIndicatorColor)
    }

    /// 日志文本表面。
    var logBackground: Color {
        Color(nsColor: .textBackgroundColor)
    }
}

/// Shared measurements for the popover and the Settings window.
enum RestDesign {
    static let inset: CGFloat = 16
    static let section: CGFloat = 16
    static let gap: CGFloat = 8
    static let tight: CGFloat = 4
    static let control: CGFloat = 28
    static let taskRow: CGFloat = 54
    static let radius: CGFloat = 6

    static let heading = Font.system(size: 15, weight: .semibold)
    static let sectionTitle = Font.system(size: 12, weight: .semibold)
    static let body = Font.system(size: 13)
    static let rowTitle = Font.system(size: 13, weight: .medium)
    static let detail = Font.system(size: 11)
    static let symbol = Font.system(size: 13, weight: .medium)
    static let number = Font.system(size: 13, weight: .semibold).monospacedDigit()

    static let settingsDefault = NSSize(width: 520, height: 324)
    static let settingsMinimum = NSSize(width: 440, height: 252)
    static let settingsContentMaximum: CGFloat = 580
}
