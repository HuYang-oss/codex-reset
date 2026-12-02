import Foundation

/// 对话标题比较：去掉 Markdown 标题前缀、压缩空白，大小写不敏感。
/// 只用于 GUI 目标校验，不修改 Codex 保存的标题。
enum ChatTitleIdentity {
    static func normalized(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("#") {
            value.removeFirst()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        if value.hasPrefix("\\#") {
            value.removeFirst(2)
            value = value.trimmingCharacters(in: .whitespaces)
        }
        let parts = value.split(whereSeparator: { $0.isWhitespace })
        return parts.joined(separator: " ").lowercased()
    }

    static func matches(windowTitle: String, expected: String) -> Bool {
        let window = normalized(windowTitle)
        let target = normalized(expected)
        guard !target.isEmpty else { return false }
        return window.contains(target)
    }

    static func equivalent(_ lhs: String, _ rhs: String) -> Bool {
        normalized(lhs) == normalized(rhs)
    }
}
