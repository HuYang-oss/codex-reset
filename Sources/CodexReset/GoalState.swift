import Foundation
import SQLite3

/// Codex 的 Goal 状态（数据库存 snake_case，app-server JSON 用 camelCase）。
enum GoalStatus: String, Codable, Equatable {
    case active
    case paused
    case blocked
    case usageLimited = "usage_limited"
    case budgetLimited = "budget_limited"
    case complete

    init?(databaseValue: String) {
        switch databaseValue {
        case "active": self = .active
        case "paused": self = .paused
        case "blocked": self = .blocked
        case "usage_limited", "usageLimited": self = .usageLimited
        case "budget_limited", "budgetLimited": self = .budgetLimited
        case "complete": self = .complete
        default: return nil
        }
    }

    var appServerValue: String {
        switch self {
        case .usageLimited: return "usageLimited"
        case .budgetLimited: return "budgetLimited"
        default: return rawValue
        }
    }

    var canAutoResume: Bool { self == .usageLimited }
}

struct GoalRecord: Equatable {
    let threadId: String
    let goalId: String
    let status: GoalStatus
    let tokenBudget: Int?
    let tokensUsed: Int
    let updatedAt: Int
}

/// 只读 Goal 数据库。遇到 BUSY/LOCKED/SCHEMA 会短暂重试；
/// 不创建 sidecar、不使用 READWRITE、不写 Goal 行。
final class GoalReader {
    enum ReadError: Swift.Error, CustomStringConvertible {
        case database(String)

        var description: String {
            switch self {
            case .database(let message): return "Goal 数据库读取失败: \(message)"
            }
        }
    }

    let codexHome: String
    private var path: String { codexHome + "/goals_1.sqlite" }

    init(codexHome: String) {
        self.codexHome = codexHome
    }

    func all() throws -> [String: GoalRecord] {
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        var lastError: Swift.Error?
        for attempt in 0..<4 {
            do {
                return try readAllOnce()
            } catch {
                lastError = error
                guard Self.isRetryable(error), attempt < 3 else { throw error }
                Thread.sleep(forTimeInterval: [0.25, 0.5, 1.0][attempt])
            }
        }
        throw lastError ?? ReadError.database("unknown")
    }

    func read(threadId: String) throws -> GoalRecord? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var lastError: Swift.Error?
        for attempt in 0..<4 {
            do {
                return try readOnce(threadId: threadId)
            } catch {
                lastError = error
                guard Self.isRetryable(error), attempt < 3 else { throw error }
                Thread.sleep(forTimeInterval: [0.25, 0.5, 1.0][attempt])
            }
        }
        throw lastError ?? ReadError.database("unknown")
    }

    private func openReadOnly() throws -> OpaquePointer {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "rc=\(rc)"
            if let db { sqlite3_close(db) }
            throw ReadError.database(message)
        }
        sqlite3_busy_timeout(db, 500)
        sqlite3_exec(db, "PRAGMA query_only = ON", nil, nil, nil)
        return db
    }

    private func readAllOnce() throws -> [String: GoalRecord] {
        let db = try openReadOnly()
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT thread_id, goal_id, status, token_budget, tokens_used, updated_at_ms FROM thread_goals"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ReadError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        var result: [String: GoalRecord] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw ReadError.database(String(cString: sqlite3_errmsg(db)))
            }
            if let record = record(from: stmt) { result[record.threadId] = record }
        }
        return result
    }

    private func readOnce(threadId: String) throws -> GoalRecord? {
        let db = try openReadOnly()
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT thread_id, goal_id, status, token_budget, tokens_used, updated_at_ms FROM thread_goals WHERE thread_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ReadError.database(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw ReadError.database(String(cString: sqlite3_errmsg(db)))
        }
        return record(from: stmt)
    }

    private func record(from stmt: OpaquePointer) -> GoalRecord? {
        guard let threadId = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
              let goalId = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }),
              let rawStatus = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
              let status = GoalStatus(databaseValue: rawStatus) else { return nil }
        let tokenBudget = sqlite3_column_type(stmt, 3) == SQLITE_NULL
            ? nil : Int(sqlite3_column_int64(stmt, 3))
        return GoalRecord(
            threadId: threadId,
            goalId: goalId,
            status: status,
            tokenBudget: tokenBudget,
            tokensUsed: Int(sqlite3_column_int64(stmt, 4)),
            updatedAt: Int(sqlite3_column_int64(stmt, 5))
        )
    }

    private static func isRetryable(_ error: Swift.Error) -> Bool {
        guard case ReadError.database(let message) = error else { return false }
        return message.contains("database is locked") ||
            message.contains("database schema is locked") ||
            message.contains("unable to open database") ||
            message.contains("attempt to write a readonly database")
    }
}
