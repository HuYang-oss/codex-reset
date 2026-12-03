import Foundation
import SQLite3
import Testing
@testable import CodexReset

/// Opt-in integration test against the real Codex CLI in an isolated CODEX_HOME.
/// Run through the local provider fixture documented in AGENTS.md.
/// It never touches the real ~/.codex and never sends a message to a real chat.
@Suite("Live thread-writer lock integration")
struct LiveLockIntegrationTests {
    @Test("Activating a usage-limited Goal from another server starts a turn on the lock owner")
    func crossProcessGoalActivation() async throws {
        guard ProcessInfo.processInfo.environment["CODEXRESET_LIVE_TEST"] == "1" else { return }

        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexreset-xproc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.configureLocalProvider(at: home)

        // Owner A: loads the thread and holds the writer lock.
        let ownerManager = AppServerManager(codexHome: home.path)
        let owner = try ownerManager.startOwnServer()
        try await owner.initialize()
        let started = try await owner.request("thread/start", params: [
            "cwd": home.path, "ephemeral": false, "approvalPolicy": "never"
        ])
        let threadId = ((started["thread"] as? [String: Any])?["id"] as? String) ?? ""
        #expect(!threadId.isEmpty)
        _ = try await owner.request("turn/start", params: [
            "threadId": threadId,
            "input": [["type": "text", "text": "materialize"]]
        ], timeout: 30)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        _ = try await owner.request("thread/goal/set", params: [
            "threadId": threadId, "objective": "synthetic cross-process goal",
            "status": "usageLimited", "origin": "automatic",
        ], timeout: 30)
        _ = try await owner.request("thread/resume", params: ["threadId": threadId],
                                    timeout: 60)
        let loaded = try await owner.request("thread/loaded/list", params: [:])
        #expect((loaded["data"] as? [String])?.contains(threadId) == true)

        let before = Self.turnCount(home: home, threadId: threadId)

        // B does not resume and does not take the lock; it only sets the Goal active.
        let mutatorManager = AppServerManager(codexHome: home.path)
        let mutator = try mutatorManager.startOwnServer()
        try await mutator.initialize()
        let engine = AutoContinueEngine(codexHome: home.path)
        let activation = await engine.activateGoalOnly(client: mutator, threadId: threadId)
        #expect(activation == .activated)

        var after = before
        for attempt in 0..<60 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            after = Self.turnCount(home: home, threadId: threadId)
            if attempt % 10 == 0 {
                print("cross-process wait \(attempt)s turns=\(after) goal=\(Self.goalStatus(home: home, threadId: threadId) ?? "nil")")
            }
            if after > before { break }
        }
        print("cross-process turns before=\(before) after=\(after) goal=\(Self.goalStatus(home: home, threadId: threadId) ?? "nil")")
        #expect(after > before)

        mutator.close()
        mutatorManager.stopOwnServer()
        owner.close()
        ownerManager.stopOwnServer()
    }

    /// A fixture provider in the isolated CODEX_HOME keeps model requests local.
    private static func configureLocalProvider(at home: URL) throws {
        let raw = try #require(ProcessInfo.processInfo.environment["CODEXRESET_LIVE_FIXTURE_URL"])
        let url = try #require(URLComponents(string: raw))
        try #require(url.scheme == "http" && url.host == "127.0.0.1" && url.port != nil &&
                     url.path == "/v1" && url.query == nil && url.fragment == nil &&
                     url.user == nil && url.password == nil)
        let port = try #require(url.port)
        let config = """
            model_provider = "codex_rest_fixture"
            [model_providers.codex_rest_fixture]
            name = "Codex Rest local fixture"
            base_url = "http://127.0.0.1:\(port)/v1"
            wire_api = "responses"
            request_max_retries = 0
            stream_max_retries = 0
            requires_openai_auth = false
            """
        try Data(config.utf8).write(to: home.appendingPathComponent("config.toml"), options: .atomic)
    }

    private static func turnCount(home: URL, threadId: String) -> Int {
        let path = home.appendingPathComponent("thread_history_1.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db else { return 0 }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM thread_turns WHERE thread_id = ?"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadId, -1,
                          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static func goalStatus(home: URL, threadId: String) -> String? {
        let path = home.appendingPathComponent("goals_1.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db else { return nil }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
                                 "SELECT status FROM thread_goals WHERE thread_id = ?",
                                 -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, threadId, -1,
                          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }

    @Test("Native Goal recovery activates the Goal and starts a continuation turn")
    func nativeGoalContinuation() async throws {
        guard ProcessInfo.processInfo.environment["CODEXRESET_LIVE_TEST"] == "1" else { return }

        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexreset-goal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.configureLocalProvider(at: home)

        // 1) Materialize a synthetic thread and a usage_limited Goal.
        let setupManager = AppServerManager(codexHome: home.path)
        let setup = try setupManager.startOwnServer()
        try await setup.initialize()
        let started = try await setup.request("thread/start", params: [
            "cwd": home.path, "ephemeral": false, "approvalPolicy": "never"
        ])
        let threadId = ((started["thread"] as? [String: Any])?["id"] as? String) ?? ""
        #expect(!threadId.isEmpty)
        let turnStart = try await setup.request("turn/start", params: [
            "threadId": threadId,
            "input": [["type": "text", "text": "materialize"]]
        ], timeout: 30)
        let materializeTurn = ((turnStart["turn"] as? [String: Any])?["id"] as? String) ?? ""
        try await Task.sleep(nanoseconds: 3_000_000_000)
        _ = try await setup.request("thread/goal/set", params: [
            "threadId": threadId, "objective": "synthetic native goal",
            "status": "usageLimited", "origin": "automatic",
        ], timeout: 30)
        setup.close()
        setupManager.stopOwnServer()
        try await Task.sleep(nanoseconds: 1_000_000_000)

        // 2) Recover with the same native sequence used by the app.
        let manager = AppServerManager(codexHome: home.path)
        let client = try manager.startOwnServer()
        try await client.initialize()
        let engine = AutoContinueEngine(codexHome: home.path)
        let result = await engine.startNativeGoal(
            client: client, threadId: threadId, failedTurnId: materializeTurn
        )
        print("native goal result=\(result)")

        switch result {
        case .started(let turnId, _):
            #expect(turnId != materializeTurn)
        case .noTurn, .deferred, .failed:
            Issue.record("expected a native Goal continuation turn, got \(result)")
        }

        // 3) Closing the app-server releases the writer lock.
        client.close()
        manager.stopOwnServer()
        let lockPath = home.appendingPathComponent("thread-writer-locks/\(threadId).lock").path
        var lockExists = FileManager.default.fileExists(atPath: lockPath)
        for _ in 0..<40 where lockExists {
            try await Task.sleep(nanoseconds: 500_000_000)
            lockExists = FileManager.default.fileExists(atPath: lockPath)
        }
        #expect(!lockExists)
    }
    @Test("A continue transaction releases the writer lock after the turn")
    func continueReleasesWriterLock() async throws {
        guard ProcessInfo.processInfo.environment["CODEXRESET_LIVE_TEST"] == "1" else { return }

        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexreset-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.configureLocalProvider(at: home)

        // 1) Materialize a synthetic thread with a persisted rollout.
        let setupManager = AppServerManager(codexHome: home.path)
        let setup = try setupManager.startOwnServer()
        try await setup.initialize()
        let started = try await setup.request("thread/start", params: [
            "cwd": home.path, "ephemeral": false, "approvalPolicy": "never"
        ])
        let threadId = ((started["thread"] as? [String: Any])?["id"] as? String) ?? ""
        #expect(!threadId.isEmpty)
        _ = try await setup.request("turn/start", params: [
            "threadId": threadId,
            "input": [["type": "text", "text": "materialize"]]
        ], timeout: 30)
        try await Task.sleep(nanoseconds: 3_000_000_000)
        setup.close()
        setupManager.stopOwnServer()
        try await Task.sleep(nanoseconds: 1_000_000_000)

        let lockPath = home.appendingPathComponent("thread-writer-locks/\(threadId).lock").path
        #expect(!FileManager.default.fileExists(atPath: lockPath))

        // 2) Run the same resume → turn/start → unsubscribe path as the app.
        let writeManager = AppServerManager(codexHome: home.path)
        let client = try writeManager.startOwnServer()
        try await client.initialize()
        let engine = AutoContinueEngine(codexHome: home.path)
        var logs: [String] = []
        engine.onLog = { _, en in logs.append(en) }

        let outcome = await engine.continueThread(
            client: client,
            threadId: threadId,
            failedTurnId: nil,
            command: "lock release probe",
            fallbackToGUI: false
        )
        print("live outcome=\(outcome.kind) detail=\(outcome.detail)")
        print("live logs=\(logs.joined(separator: " | "))")

        // 3) The thread must be unloaded and the writer lock released, whether the
        // turn failed synchronously or the background monitor had to release it.
        // The fixture ends the isolated turn; then allow the monitor to unload it.
        var lockStillExists = true
        for _ in 0..<180 {
            if !FileManager.default.fileExists(atPath: lockPath) {
                lockStillExists = false
                break
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let loaded = try await client.request("thread/loaded/list", params: [:])
        let loadedIds = loaded["data"] as? [String] ?? []
        print("live loaded=\(loadedIds) lockExists=\(lockStillExists)")

        #expect(!lockStillExists)
        #expect(!loadedIds.contains(threadId))

        // 4) A second app-server (standing in for the desktop app) must be able to
        // resume the same thread immediately after the lock is released.
        let verifierManager = AppServerManager(codexHome: home.path)
        let verifier = try verifierManager.startOwnServer()
        try await verifier.initialize()
        let resumed = try await verifier.request(
            "thread/resume", params: ["threadId": threadId], timeout: 60
        )
        let resumedId = (resumed["thread"] as? [String: Any])?["id"] as? String
        #expect(resumedId == threadId)
        verifier.close()
        verifierManager.stopOwnServer()

        client.close()
        writeManager.stopOwnServer()
    }

    @Test("thread/delete is refused while another writer owns the thread")
    func deleteRefusedWhileAnotherWriterIsActive() async throws {
        guard ProcessInfo.processInfo.environment["CODEXRESET_LIVE_TEST"] == "1" else { return }

        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexreset-delete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.configureLocalProvider(at: home)

        let setupManager = AppServerManager(codexHome: home.path)
        let setup = try setupManager.startOwnServer()
        try await setup.initialize()
        let started = try await setup.request("thread/start", params: [
            "cwd": home.path, "ephemeral": false, "approvalPolicy": "never"
        ])
        let threadId = ((started["thread"] as? [String: Any])?["id"] as? String) ?? ""
        #expect(!threadId.isEmpty)
        _ = try await setup.request("turn/start", params: [
            "threadId": threadId,
            "input": [["type": "text", "text": "materialize"]]
        ], timeout: 30)
        try await Task.sleep(nanoseconds: 2_000_000_000)

        let otherManager = AppServerManager(codexHome: home.path)
        let other = try otherManager.startOwnServer()
        try await other.initialize()

        var blocked = false
        do {
            _ = try await other.request("thread/delete", params: ["threadId": threadId], timeout: 30)
        } catch {
            blocked = "\(error)".lowercased().contains("active writer")
        }
        #expect(blocked)
        #expect(SQLiteReader(codexHome: home.path).allThreads().contains { $0.threadId == threadId })

        setup.close()
        setupManager.stopOwnServer()
        try await Task.sleep(nanoseconds: 1_000_000_000)

        _ = try await other.request("thread/delete", params: ["threadId": threadId], timeout: 30)
        let reader = SQLiteReader(codexHome: home.path)
        #expect(!reader.allThreads().contains { $0.threadId == threadId })
        if case .none = reader.latestTurnLookup(threadId: threadId) {
            // expected: history rows removed
        } else {
            Issue.record("thread history should be empty after delete")
        }

        other.close()
        otherManager.stopOwnServer()
    }
}
