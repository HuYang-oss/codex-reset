import Foundation

/// 对话在面板中的短标签。完整路径保留在 tooltip 中，不在主行重复。
enum ThreadDisplay {
    static func projectName(_ cwd: String) -> String {
        guard !cwd.isEmpty else { return L("未分类", "Uncategorized") }
        return (cwd as NSString).lastPathComponent
    }
}
