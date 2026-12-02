import Foundation

/// 对话列表搜索：标题或项目路径，大小写不敏感。
enum ThreadSearch {
    static func matches(_ thread: PausedThread, query: String) -> Bool {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return true }
        return thread.title.localizedCaseInsensitiveContains(value) ||
            thread.cwd.localizedCaseInsensitiveContains(value)
    }

    static func filter(_ threads: [PausedThread], query: String) -> [PausedThread] {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return threads }
        return threads.filter { matches($0, query: value) }
    }
}
