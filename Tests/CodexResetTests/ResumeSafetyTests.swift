import Foundation
import Testing
import SQLite3
@testable import CodexReset

@Suite("Resume safety")
struct ResumeSafetyTests {
    @Test("Only the latest usage-limit failure is eligible")
    func onlyLatestUsageLimitFailureIsEligible() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try executeSQL(at: home.appendingPathComponent("thread_history_1.sqlite"), """
            CREATE TABLE thread_turns (thread_id TEXT, turn_id TEXT, status TEXT, error_json TEXT, started_at INTEGER);
            INSERT INTO thread_turns VALUES ('finished', '001', 'failed', '{"codexErrorInfo":"usageLimitExceeded","message":"usage limit"}', 1);
            INSERT INTO thread_turns VALUES ('finished', '002', 'completed', NULL, 2);
            INSERT INTO thread_turns VALUES ('still-paused', '003', 'failed', '{"codexErrorInfo":"usageLimitExceeded","message":"usage limit"}', 3);
            INSERT INTO thread_turns VALUES ('other-error', '004', 'failed', '{"codexErrorInfo":"usageLimitExceeded","message":"usage limit"}', 4);
            INSERT INTO thread_turns VALUES ('other-error', '005', 'failed', '{"codexErrorInfo":"networkUnavailable","message":"network"}', 5);
            INSERT INTO thread_turns VALUES ('paused-again', '006', 'completed', NULL, 6);
            INSERT INTO thread_turns VALUES ('paused-again', '007', 'failed', '{"codexErrorInfo":"usageLimitExceeded","message":"usage limit"}', 7);
            """)
        try executeSQL(at: home.appendingPathComponent("state_5.sqlite"), """
            CREATE TABLE threads (id TEXT, title TEXT, cwd TEXT, source TEXT, archived INTEGER, updated_at INTEGER, updated_at_ms INTEGER);
            INSERT INTO threads VALUES ('finished', 'Finished task', '/tmp', 'user', 0, 2, 2);
            INSERT INTO threads VALUES ('still-paused', 'Paused task', '/tmp', 'user', 0, 3, 3);
            INSERT INTO threads VALUES ('other-error', 'Different failure', '/tmp', 'user', 0, 5, 5);
            INSERT INTO threads VALUES ('paused-again', 'Paused again', '/tmp', 'user', 0, 7, 7);
            """)
        let paused = SQLiteReader(codexHome: home.path).usageLimitedThreads()
        #expect(Set(paused.map(\.threadId)) == Set(["still-paused", "paused-again"]))
        #expect(paused.first(where: { $0.threadId == "still-paused" })?.failedTurnId == "003")
        #expect(paused.first(where: { $0.threadId == "paused-again" })?.failedTurnId == "007")
    }

    @Test("Handled failures persist and new failures remain eligible")
    func handledFailuresPersistAndNewFailuresRemainEligible() throws {
        let suite = "CodexResetTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = HandledFailures(defaults: defaults, maxEntries: 2)
        #expect(!first.contains(threadId: "t", failedTurnId: "f1"))
        first.record(threadId: "t", failedTurnId: "f1")
        #expect(first.contains(threadId: "t", failedTurnId: "f1"))
        #expect(!first.contains(threadId: "t", failedTurnId: "f2"))

        let relaunched = HandledFailures(defaults: defaults, maxEntries: 2)
        #expect(relaunched.contains(threadId: "t", failedTurnId: "f1"))
        relaunched.record(threadId: "t", failedTurnId: "f2")
        #expect(relaunched.contains(threadId: "t", failedTurnId: "f2"))
        relaunched.record(threadId: "other", failedTurnId: "f3")
        #expect(!relaunched.contains(threadId: "t", failedTurnId: "f1"))
    }

    @Test("Idle-sleep policy only applies to opted-in selected work")
    func idleSleepProtectionOnlyForOptedInSelectedWork() {
        func check(_ enabled: Bool, _ auto: Bool, _ pending: Bool, _ running: Bool, _ sending: Bool = false) -> Bool {
            IdleSleepPolicy.shouldPreventIdleSleep(
                enabled: enabled,
                autoContinueEnabled: auto,
                hasSelectedQuotaFailure: pending,
                hasSelectedRunningTurn: running,
                isSendingContinue: sending
            )
        }
        #expect(!check(false, true, true, false))
        #expect(!check(true, false, true, false))
        #expect(!check(true, true, false, false))
        #expect(check(true, true, true, false))
        #expect(check(true, true, false, true))
        #expect(check(true, true, false, false, true))
        // All selected turns finished: the assertion must be released.
        #expect(!check(true, true, false, false))
    }

    @Test("Active turn detection uses the latest turn per selected thread")
    func activeTurnDetectionUsesLatestTurnPerSelectedThread() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try executeSQL(at: home.appendingPathComponent("thread_history_1.sqlite"), """
            CREATE TABLE thread_turns (thread_id TEXT, turn_id TEXT, status TEXT, error_json TEXT, started_at INTEGER);
            INSERT INTO thread_turns VALUES ('finished', '001', 'inProgress', NULL, 1);
            INSERT INTO thread_turns VALUES ('finished', '002', 'completed', NULL, 2);
            INSERT INTO thread_turns VALUES ('working', '003', 'inProgress', NULL, 3);
            INSERT INTO thread_turns VALUES ('queued', '004', 'queued', NULL, 4);
            INSERT INTO thread_turns VALUES ('failed', '005', 'failed', '{"codexErrorInfo":"usageLimitExceeded","message":"usage limit"}', 5);
            """)
        let reader = SQLiteReader(codexHome: home.path)
        #expect(reader.activeThreadIds(for: ["finished", "working", "queued", "failed"])
                == Set(["working", "queued"]))
        #expect(reader.activeThreadIds(for: ["finished"]).isEmpty)
        #expect(reader.activeThreadIds(for: []).isEmpty)
    }

    @Test("Reader distinguishes unreadable databases from genuinely empty lists")
    func readerDistinguishesUnavailableFromEmpty() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        // Missing databases: unavailable, not "empty".
        let missing = SQLiteReader(codexHome: home.path)
        #expect(missing.usageLimitedThreadsOrNil() == nil)
        #expect(missing.allThreadsOrNil() == nil)
        if case .unavailable = missing.latestTurnLookup(threadId: "t") {
            // expected
        } else {
            Issue.record("missing history database must be unavailable")
        }

        // Existing but empty tables: genuinely empty.
        try executeSQL(at: home.appendingPathComponent("thread_history_1.sqlite"), """
            CREATE TABLE thread_turns (thread_id TEXT, turn_id TEXT, status TEXT, error_json TEXT, started_at INTEGER);
            """)
        try executeSQL(at: home.appendingPathComponent("state_5.sqlite"), """
            CREATE TABLE threads (id TEXT, title TEXT, cwd TEXT, source TEXT, archived INTEGER, updated_at INTEGER, updated_at_ms INTEGER);
            """)
        let empty = SQLiteReader(codexHome: home.path)
        #expect(empty.usageLimitedThreadsOrNil()?.isEmpty == true)
        #expect(empty.allThreadsOrNil()?.isEmpty == true)
        if case .none = empty.latestTurnLookup(threadId: "t") {
            // expected
        } else {
            Issue.record("empty history database must report .none")
        }
    }

    @Test("Targeted summaries only read the requested threads")
    func targetedThreadSummariesOnlyReadRequestedThreads() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        try executeSQL(at: home.appendingPathComponent("state_5.sqlite"), """
            CREATE TABLE threads (id TEXT, title TEXT, cwd TEXT, source TEXT, archived INTEGER, updated_at INTEGER, updated_at_ms INTEGER);
            INSERT INTO threads VALUES ('selected-a', 'Selected A', '/tmp/a', 'user', 0, 3, 3);
            INSERT INTO threads VALUES ('not-selected', 'Not selected', '/tmp/b', 'user', 0, 2, 2);
            INSERT INTO threads VALUES ('selected-b', 'Selected B', '/tmp/c', 'user', 0, 1, 1);
            """)

        let summaries = try #require(SQLiteReader(codexHome: home.path)
            .threadSummaries(ids: ["selected-a", "selected-b"]))
        #expect(Set(summaries.map(\.threadId)) == Set(["selected-a", "selected-b"]))
        #expect(summaries.first(where: { $0.threadId == "selected-a" })?.cwd == "/tmp/a")
        #expect(SQLiteReader(codexHome: home.path).threadSummaries(ids: [] )?.isEmpty == true)

        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(SQLiteReader(codexHome: missing.path).threadSummaries(ids: ["selected-a"]) == nil)
    }

    @Test("Custom desktop thread name is preferred for GUI title matching")
    func customThreadNamePreferredForGUITitle() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let customName = "1202 | AI工具维护 | Codex 桌面端双 Agent 工作台"
        try executeSQL(at: home.appendingPathComponent("thread_history_1.sqlite"), """
            CREATE TABLE thread_turns (thread_id TEXT, turn_id TEXT, status TEXT, error_json TEXT, started_at INTEGER);
            INSERT INTO thread_turns VALUES ('thread-1', '001', 'failed',
                '{"codexErrorInfo":"usageLimitExceeded","message":"usage limit"}', 1);
            """)
        try executeSQL(at: home.appendingPathComponent("state_5.sqlite"), """
            CREATE TABLE threads (id TEXT, title TEXT, name TEXT, cwd TEXT, source TEXT,
                                  archived INTEGER, updated_at INTEGER, updated_at_ms INTEGER);
            INSERT INTO threads VALUES ('thread-1',
                '继续执行已经批准的「Codex 桌面端双 Agent 工作台」增量改造。这是一条很长的首条消息',
                '\(customName)', '/tmp', 'user', 0, 1, 1);
            """)

        let reader = SQLiteReader(codexHome: home.path)
        let paused = try #require(reader.usageLimitedThreadsOrNil()?.first)
        #expect(paused.title == customName)
        let all = try #require(reader.allThreadsOrNil()?.first)
        #expect(all.title == customName)
        #expect(ChatTitleIdentity.matches(windowTitle: all.title, expected: paused.title))
    }

    @Test("SQLite reader works when the database files are read-only")
    func sqliteReaderUsesReadOnlyAccess() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let historyURL = home.appendingPathComponent("thread_history_1.sqlite")
        let stateURL = home.appendingPathComponent("state_5.sqlite")
        try executeSQL(at: historyURL, """
            CREATE TABLE thread_turns (thread_id TEXT, turn_id TEXT, status TEXT, error_json TEXT, started_at INTEGER);
            INSERT INTO thread_turns VALUES ('paused', '001', 'failed', '{"codexErrorInfo":"usageLimitExceeded","message":"usage limit"}', 1);
            """)
        try executeSQL(at: stateURL, """
            CREATE TABLE threads (id TEXT, title TEXT, cwd TEXT, source TEXT, archived INTEGER, updated_at INTEGER, updated_at_ms INTEGER);
            INSERT INTO threads VALUES ('paused', 'Paused task', '/tmp', 'user', 0, 1, 1);
            """)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: historyURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: stateURL.path)

        let paused = SQLiteReader(codexHome: home.path).usageLimitedThreads()
        #expect(paused.map(\.threadId) == ["paused"])
    }

    private func executeSQL(at url: URL, _ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "ResumeSafetyTests", code: 1)
        }
        defer { sqlite3_close(db) }
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &message)
        defer { if let message { sqlite3_free(message) } }
        guard result == SQLITE_OK else {
            let details = message.map { String(cString: $0) } ?? "Unknown SQLite error"
            throw NSError(domain: "ResumeSafetyTests", code: Int(result),
                          userInfo: [NSLocalizedDescriptionKey: details])
        }
    }
}
