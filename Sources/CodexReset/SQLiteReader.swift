import Foundation
import SQLite3

/// SQLite 的 SQLITE_TRANSIENT 是 C 宏，Swift 里需手动定义
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 从本地 sqlite 定位「因用量用光而暂停」的对话
struct PausedThread: Identifiable {
    var id: String { threadId }
    let threadId: String
    let title: String
    let cwd: String
    /// 错误消息里的恢复提示原文，如 "try again at 1:17 PM"
    let recoveryHint: String?
    /// 该失败轮次时间（Unix 秒）
    let failedAt: Int
    /// Identity of the latest usage-limited failed turn (nil for non-paused threads).
    let failedTurnId: String?
}

struct TurnSnapshot: Equatable {
    let threadId: String
    let turnId: String
    let status: String
    let errorJson: String?
}

final class SQLiteReader {
    let codexHome: String

    init(codexHome: String) {
        self.codexHome = codexHome
    }

    private var threadHistoryPath: String { codexHome + "/thread_history_1.sqlite" }
    private var stateDbPath: String { codexHome + "/state_5.sqlite" }

    private let schemaLock = NSLock()
    private var threadNameColumnCache: Bool?

    /// Codex 0.173.0 的 `threads.name` 是桌面端自定义标题（窗口标题）。
    /// 老库或测试夹具可能没有该列，此时回退到 `title`。
    private func hasThreadNameColumn() -> Bool {
        schemaLock.lock()
        defer { schemaLock.unlock() }
        if let cached = threadNameColumnCache { return cached }
        guard let rows = queryRows(path: stateDbPath, sql: "PRAGMA table_info(threads)") else {
            return false
        }
        let hasName = rows.contains { row in
            row.count > 1 && (row[1] as? String) == "name"
        }
        threadNameColumnCache = hasName
        return hasName
    }

    /// GUI 兜底拿到的窗口标题就是 `threads.name`；优先用它，避免拿长首条消息去匹配窗口标题。
    private var effectiveTitleSQL: String {
        hasThreadNameColumn() ? "COALESCE(NULLIF(name, ''), title)" : "title"
    }

    /// 只将最新轮次因额度耗尽失败的线程视作暂停；忽略其后的成功/其他状态。
    /// thread_turns 中 turn_id 为 ULID，按 turn_id 倒序即按时间倒序。
    /// nil 表示数据库暂时不可读；调用方必须保留上一次成功结果，不能当成“没有暂停对话”。
    func usageLimitedThreadsOrNil(limit: Int = 1000) -> [PausedThread]? {
        guard let rows = queryRows(
            path: threadHistoryPath,
            sql: """
            SELECT t.thread_id, t.turn_id, t.error_json, t.started_at
            FROM thread_turns t
            JOIN (
                SELECT thread_id, MAX(turn_id) AS latest_turn
                FROM thread_turns
                GROUP BY thread_id
            ) m ON t.thread_id = m.thread_id AND t.turn_id = m.latest_turn
            WHERE t.status = 'failed'
            ORDER BY t.turn_id DESC
            LIMIT ?
            """,
            args: [limit]
        ) else { return nil }

        let candidates: [(threadId: String, failedTurnId: String, errorJson: String, failedAt: Int)] =
            rows.compactMap { row in
                guard let threadId = row[0] as? String, !threadId.isEmpty,
                      let failedTurnId = row[1] as? String, !failedTurnId.isEmpty,
                      let errorJson = row[2] as? String,
                      QuotaError.isUsageLimit(errorJson) else { return nil }
                return (threadId, failedTurnId, errorJson, row[3] as? Int ?? 0)
            }
        guard !candidates.isEmpty else { return [] }

        // 一次批量读取标题/项目/来源，避免每个暂停对话各开三次数据库连接。
        let metadata = threadMetadata(threadIds: Array(Set(candidates.map(\.threadId))))
        var result: [PausedThread] = []
        for candidate in candidates {
            let meta = metadata[candidate.threadId]
            // 过滤子代理线程（主对话派生的 subagent，非用户独立对话，无需单独继续）
            if let source = meta?.source,
               source.trimmingCharacters(in: .whitespaces).hasPrefix(#"{"subagent""#) {
                continue
            }
            let title = displayTitle(threadId: candidate.threadId, stateTitle: meta?.title)
            let cwd = meta?.cwd ?? ""
            let hint = Self.extractRecoveryHint(from: candidate.errorJson)
            result.append(PausedThread(threadId: candidate.threadId, title: title, cwd: cwd,
                                       recoveryHint: hint, failedAt: candidate.failedAt,
                                       failedTurnId: candidate.failedTurnId))
        }
        return result
    }

    private struct ThreadMetadata {
        let title: String?
        let cwd: String
        let source: String?
    }

    /// 批量读取 `threads` 的标题/项目/来源。SQLite 变量上限内分批。
    private func threadMetadata(threadIds: [String]) -> [String: ThreadMetadata] {
        guard !threadIds.isEmpty else { return [:] }
        var result: [String: ThreadMetadata] = [:]
        for start in stride(from: 0, to: threadIds.count, by: 400) {
            let batch = Array(threadIds[start..<min(start + 400, threadIds.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let sql = """
                SELECT id, \(effectiveTitleSQL), cwd, source
                FROM threads
                WHERE id IN (\(placeholders))
                """
            guard let rows = queryRows(path: stateDbPath, sql: sql, args: batch) else { continue }
            for row in rows {
                guard let id = row[0] as? String, !id.isEmpty else { continue }
                result[id] = ThreadMetadata(
                    title: row[1] as? String,
                    cwd: row[2] as? String ?? "",
                    source: row[3] as? String
                )
            }
        }
        return result
    }

    /// 兼容旧调用：无法区分“读取失败”和“没有暂停对话”。安全路径请使用 OrNil 版本。
    func usageLimitedThreads(limit: Int = 1000) -> [PausedThread] {
        usageLimitedThreadsOrNil(limit: limit) ?? []
    }

    /// Find selected conversations whose latest turn is still executing.
    /// Query in batches to stay below SQLite's bind-parameter limit.
    func activeThreadIds(for threadIds: Set<String>) -> Set<String> {
        guard !threadIds.isEmpty else { return [] }
        let ids = Array(threadIds).sorted()
        var active = Set<String>()
        for start in stride(from: 0, to: ids.count, by: 400) {
            let batch = Array(ids[start..<min(start + 400, ids.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let sql = """
                SELECT t.thread_id, t.status
                FROM thread_turns t
                JOIN (
                    SELECT thread_id, MAX(turn_id) AS latest_turn
                    FROM thread_turns
                    WHERE thread_id IN (\(placeholders))
                    GROUP BY thread_id
                ) m ON t.thread_id = m.thread_id AND t.turn_id = m.latest_turn
                """
            guard let rows = queryRows(path: threadHistoryPath, sql: sql, args: batch) else {
                continue
            }
            for row in rows {
                guard let threadId = row[0] as? String,
                      let status = row[1] as? String else { continue }
                switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "inprogress", "in_progress", "running", "queued", "pending":
                    active.insert(threadId)
                default:
                    break
                }
            }
        }
        return active
    }

    // MARK: - 发送回执 / 状态核对

    /// 区分「没有 turn」「数据库暂时不可读」和「找到 turn」。
    enum TurnLookup {
        case found(TurnSnapshot)
        case none
        case unavailable
    }

    func latestTurnLookup(threadId: String) -> TurnLookup {
        guard let rows = queryRows(path: threadHistoryPath, sql: """
            SELECT turn_id, status, error_json
            FROM thread_turns
            WHERE thread_id = ?
            ORDER BY turn_id DESC
            LIMIT 1
            """, args: [threadId]) else { return .unavailable }
        guard let row = rows.first else { return .none }
        guard let turnId = row[0] as? String,
              let status = row[1] as? String else { return .unavailable }
        return .found(TurnSnapshot(threadId: threadId, turnId: turnId, status: status,
                                   errorJson: row[2] as? String))
    }

    /// 旧接口：nil 同时表示“没有 turn”和“数据库不可读”。
    /// 发送前的安全判断必须使用 `latestTurnLookup`。
    func latestTurn(threadId: String) -> TurnSnapshot? {
        if case .found(let snapshot) = latestTurnLookup(threadId: threadId) {
            return snapshot
        }
        return nil
    }

    /// nil 表示数据库暂时不可读；调用方不得把 nil 当成「已恢复」。
    func isLatestQuotaFailure(threadId: String, failedTurnId: String) -> Bool? {
        guard let rows = queryRows(path: threadHistoryPath, sql: """
            SELECT turn_id, status, error_json
            FROM thread_turns
            WHERE thread_id = ?
            ORDER BY turn_id DESC
            LIMIT 1
            """, args: [threadId]),
            let row = rows.first,
            let turnId = row[0] as? String,
            let status = row[1] as? String else { return nil }
        return turnId == failedTurnId && status == "failed" && QuotaError.isUsageLimit(row[2] as? String ?? "")
    }

    /// nil 表示数据库暂时不可读。
    func hasNewTurn(threadId: String, after failedTurnId: String) -> Bool? {
        guard let latest = latestTurn(threadId: threadId) else {
            return queryRows(path: threadHistoryPath,
                             sql: "SELECT 1 FROM thread_turns WHERE thread_id = ? LIMIT 1",
                             args: [threadId]) == nil ? nil : false
        }
        return latest.turnId != failedTurnId
    }

    func latestUserMessageOrdinal(threadId: String) -> Int64? {
        guard let rows = queryRows(path: threadHistoryPath, sql: """
            SELECT MAX(rollout_ordinal)
            FROM thread_items
            WHERE thread_id = ? AND item_type = 'userMessage'
            """, args: [threadId]) else { return nil }
        guard let value = rows.first?.first else { return 0 }
        return Int64(value as? Int ?? 0)
    }

    /// 在基线之后是否出现以 command 结尾的 userMessage。nil 表示数据库不可读。
    func userMessageReceived(threadId: String, command: String, afterOrdinal: Int64) -> Bool? {
        guard let rows = queryRows(path: threadHistoryPath, sql: """
            SELECT item_json
            FROM thread_items
            WHERE thread_id = ? AND item_type = 'userMessage' AND rollout_ordinal > ?
            ORDER BY rollout_ordinal DESC
            """, args: [threadId, Int(afterOrdinal)]) else { return nil }
        let expected = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty else { return false }
        for row in rows {
            guard let json = row[0] as? String,
                  let data = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let parts = obj["content"] as? [[String: Any]] else { continue }
            let text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(expected) {
                return true
            }
        }
        return false
    }

    func rolloutPath(threadId: String) -> String? {
        queryRow(path: stateDbPath,
                 sql: "SELECT rollout_path FROM threads WHERE id = ?",
                 args: [threadId])?[0] as? String
    }

    /// 列出所有对话（含未暂停的），按项目分组用；过滤归档与子代理线程，最新在前。
    /// nil 表示数据库暂时不可读；调用方应保留上一次成功结果。
    func allThreadsOrNil(limit: Int = 1000) -> [PausedThread]? {
        guard let rows = queryRows(path: stateDbPath, sql: """
            SELECT id, \(effectiveTitleSQL), cwd, updated_at
            FROM threads
            WHERE archived = 0 AND source NOT LIKE '{"subagent"%'
            ORDER BY updated_at_ms DESC
            LIMIT ?
        """, args: [limit]) else { return nil }

        var result: [PausedThread] = []
        for row in rows {
            let threadId = row[0] as? String ?? ""
            let rawTitle = row[1] as? String
            let cwd = row[2] as? String ?? ""
            let updatedAt = row[3] as? Int ?? 0
            guard !threadId.isEmpty else { continue }
            let title = displayTitle(threadId: threadId, stateTitle: rawTitle)
            result.append(PausedThread(threadId: threadId, title: title, cwd: cwd,
                                       recoveryHint: nil, failedAt: updatedAt, failedTurnId: nil))
        }
        return result
    }

    func allThreads(limit: Int = 1000) -> [PausedThread] {
        allThreadsOrNil(limit: limit) ?? []
    }

    /// 只读取指定线程的标题与项目，供概览页补齐已选任务。
    /// nil 表示数据库暂时不可读；空数组表示这些线程已不存在。
    func threadSummaries(ids: [String]) -> [PausedThread]? {
        let unique = Array(Set(ids)).filter { !$0.isEmpty }
        guard !unique.isEmpty else { return [] }

        var result: [PausedThread] = []
        for start in stride(from: 0, to: unique.count, by: 400) {
            let batch = Array(unique[start..<min(start + 400, unique.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            guard let rows = queryRows(path: stateDbPath, sql: """
                SELECT id, \(effectiveTitleSQL), cwd, updated_at
                FROM threads
                WHERE id IN (\(placeholders))
                """, args: batch) else { return nil }

            for row in rows {
                let threadId = row[0] as? String ?? ""
                guard !threadId.isEmpty else { continue }
                let title = displayTitle(threadId: threadId, stateTitle: row[1] as? String)
                let cwd = row[2] as? String ?? ""
                let updatedAt = row[3] as? Int ?? 0
                result.append(PausedThread(threadId: threadId, title: title, cwd: cwd,
                                           recoveryHint: nil, failedAt: updatedAt,
                                           failedTurnId: nil))
            }
        }
        return result
    }

    /// 判断是否为子代理线程（state 库 source 以 {"subagent" 开头）
    private func isSubagentThread(threadId: String) -> Bool {
        guard let source = threadSource(threadId: threadId) else { return false }
        return source.trimmingCharacters(in: .whitespaces).hasPrefix(#"{"subagent""#)
    }

    private func threadSource(threadId: String) -> String? {
        queryRow(path: stateDbPath,
                 sql: "SELECT source FROM threads WHERE id = ?",
                 args: [threadId])?[0] as? String
    }

    /// 标题回退：state 库无记录时，从该线程最早一条 userMessage 提取前 40 字作为标题
    private func fallbackTitle(threadId: String) -> String? {
        guard let row = queryRow(path: threadHistoryPath, sql: """
            SELECT item_json
            FROM thread_items
            WHERE thread_id = ? AND item_type = 'userMessage'
            ORDER BY rollout_ordinal ASC
            LIMIT 1
        """, args: [threadId]),
        let json = row[0] as? String,
        let data = json.data(using: .utf8),
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let content = obj["content"] as? [[String: Any]],
        let first = content.first,
        let text = first["text"] as? String else { return nil }

        return Self.cleanedTitle(text, maxLength: 40)
    }

    /// 显示用标题：Codex 会把对话标题自动更新为最新一条 userMessage（如自动发送的「继续」），
    /// 导致列表标题变成「继续」等无意义短标题。这里做智能回退：
    /// 优先用 state 标题；若它是无意义的短标题（<=2 字，如「继续」），回退到最早 userMessage（原始任务）。
    /// 标题也会被截断，避免通知/日志被超长首条消息撑爆。
    private func displayTitle(threadId: String, stateTitle: String?) -> String {
        if let stateTitle, !stateTitle.isEmpty, stateTitle.count >= 3 {
            let cleaned = Self.cleanedTitle(stateTitle, maxLength: 80)
            if !cleaned.isEmpty { return cleaned }
        }
        if let fb = fallbackTitle(threadId: threadId), !fb.isEmpty {
            return fb
        }
        return stateTitle ?? "未命名对话"
    }

    /// 附件上下文块（"# Files mentioned by the user:" 等）不是有意义的标题；
    /// 去掉块后取剩余文本，否则显示「附件对话」。
    private static func cleanedTitle(_ text: String, maxLength: Int) -> String {
        var cleaned = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentPrefixes = ["# Files mentioned by the user:", "# Applications mentioned by the user:"]
        if attachmentPrefixes.contains(where: { cleaned.hasPrefix($0) }) {
            let paragraphs = text.components(separatedBy: "\n\n")
                .map { $0.replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("# ") }
            cleaned = paragraphs.last ?? "附件对话"
        }
        guard !cleaned.isEmpty else { return "" }
        return String(cleaned.prefix(maxLength))
    }

    private func threadTitle(threadId: String) -> String? {
        queryRow(path: stateDbPath,
                 sql: "SELECT \(effectiveTitleSQL) FROM threads WHERE id = ?",
                 args: [threadId])?[0] as? String
    }

    private func threadCwd(threadId: String) -> String? {
        queryRow(path: stateDbPath,
                 sql: "SELECT cwd FROM threads WHERE id = ?",
                 args: [threadId])?[0] as? String
    }

    /// 从错误 JSON 中提取 "try again at ..." 恢复提示
    static func extractRecoveryHint(from errorJson: String) -> String? {
        guard let data = errorJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = obj["message"] as? String else {
            return nil
        }
        if let range = message.range(of: "try again at ") {
            return String(message[range.upperBound...])
        }
        return nil
    }

    // MARK: - 通用查询

    private func queryRow(path: String, sql: String, args: [Any] = []) -> [Any?]? {
        queryRows(path: path, sql: sql, args: args)?.first
    }

    /// 多行查询
    private func queryRows(path: String, sql: String, args: [Any] = []) -> [[Any?]]? {
        guard let db = open(path) else {
            #if DEBUG
            FileHandle.standardError.write("[SQLITE-OPEN-FAIL] \(path)\n".data(using: .utf8)!)
            #endif
            return nil
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            #if DEBUG
            let err = sqlite3_errmsg(db).flatMap { String(cString: $0) } ?? "?"
            FileHandle.standardError.write("[SQLITE-PREPARE-FAIL] \(err)\n".data(using: .utf8)!)
            #endif
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        for (i, arg) in args.enumerated() {
            let idx = Int32(i + 1)
            if let s = arg as? String {
                sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            } else if let n = arg as? Int {
                sqlite3_bind_int64(stmt, idx, Int64(n))
            }
        }

        let count = sqlite3_column_count(stmt)
        var rows: [[Any?]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var row: [Any?] = []
                for i in 0..<count {
                    switch sqlite3_column_type(stmt, i) {
                    case SQLITE_INTEGER:
                        row.append(Int(sqlite3_column_int64(stmt, i)))
                    case SQLITE_TEXT:
                        if let c = sqlite3_column_text(stmt, i) {
                            row.append(String(cString: c))
                        } else {
                            row.append(nil)
                        }
                    case SQLITE_NULL:
                        row.append(nil)
                    case SQLITE_FLOAT:
                        row.append(sqlite3_column_double(stmt, i))
                    default:
                        if let c = sqlite3_column_text(stmt, i) {
                            row.append(String(cString: c))
                        } else {
                            row.append(nil)
                        }
                    }
                }
                rows.append(row)
            } else if rc == SQLITE_DONE {
                break
            } else {
                #if DEBUG
                let err = sqlite3_errmsg(db).flatMap { String(cString: $0) } ?? "rc=\(rc)"
                FileHandle.standardError.write("[SQLITE-STEP-FAIL] \(err)\n".data(using: .utf8)!)
                #endif
                return nil
            }
        }
        return rows
    }

    private func open(_ path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        // CodexReset 只读 Codex 的本地状态库。READONLY + query_only 双重保证
        // 不会在并发写入时修改用户数据库（WAL 库在 -shm 存在时可只读打开）。
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK else {
            let msg = (db.flatMap { sqlite3_errmsg($0) }).flatMap { String(cString: $0) } ?? "rc=\(rc)"
            #if DEBUG
            FileHandle.standardError.write("[SQLITE-OPEN-ERR] \(path): \(msg)\n".data(using: .utf8)!)
            #endif
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 5000)
        sqlite3_exec(db, "PRAGMA query_only = ON", nil, nil, nil)
        return db
    }
}

// CodexReset intentionally does not read or write ~/.codex/config.toml.
// The old remote_control toggle was removed by Codex 0.173.0, and leaving the
// writing code in place would violate the "do not modify user configs" rule.

enum QuotaError {
    /// 只认结构化字段，不用 LIKE/正文模糊匹配。
    static func isUsageLimit(_ errorJson: String) -> Bool {
        guard let data = errorJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = obj["codexErrorInfo"] as? String else { return false }
        return code == "usageLimitExceeded" || code == "usage_limit_exceeded"
    }
}

