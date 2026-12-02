import SwiftUI

/// 自适应浅色/深色配色。主面板和设置窗口共享，保持原有暖色强调色。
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

    var background: Color {
        dark ? Color(red: 0.07, green: 0.086, blue: 0.118)
             : Color(red: 0.95, green: 0.945, blue: 0.93)
    }

    var card: Color {
        dark ? Color(red: 0.106, green: 0.141, blue: 0.188) : .white
    }

    var inset: Color {
        dark ? Color.white.opacity(0.05) : Color.black.opacity(0.03)
    }

    var border: Color {
        dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)
    }

    var divider: Color {
        dark ? Color.white.opacity(0.10) : Color.black.opacity(0.05)
    }

    var accent: Color {
        dark ? Color(red: 1.0, green: 0.68, blue: 0.42)
             : Color(red: 0.72, green: 0.33, blue: 0.10)
    }

    var buttonTop: Color {
        dark ? Color(red: 0.80, green: 0.42, blue: 0.18)
             : Color(red: 0.86, green: 0.45, blue: 0.15)
    }

    var buttonBottom: Color {
        dark ? Color(red: 0.60, green: 0.28, blue: 0.10)
             : Color(red: 0.72, green: 0.33, blue: 0.10)
    }

    var logBackground: Color {
        dark ? Color.white.opacity(0.04) : Color.black.opacity(0.03)
    }
}
