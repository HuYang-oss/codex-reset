import Foundation
import Testing
@testable import CodexReset

/// Opt-in integration test against the real Codex CLI in an isolated CODEX_HOME.
/// Run with: CODEXRESET_LIVE_TEST=1 swift test --filter LiveLockIntegration
/// It never touches the real ~/.codex and never sends a message to a real chat.
@Suite("Live thread-writer lock integration")
struct LiveLockIntegrationTests {
    @Test("A continue transaction releases the writer lock after the turn")
    func continueReleasesWriterLock() async throws {
        guard ProcessInfo.processInfo.environment["CODEXRESET_LIVE_TEST"] == "1" else { return }

        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexreset-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        // 让隔离 app-server 的 turn 在约 20 秒内因连接失败而终止，而不是等待
        // 真实后端或额度。只影响本测试进程及其 app-server 子进程。
        setenv("OPENAI_API_KEY", "dummy", 1)
        setenv("OPENAI_BASE_URL", "http://127.0.0.1:1/v1", 1)
        defer {
            unsetenv("OPENAI_API_KEY")
            unsetenv("OPENAI_BASE_URL")
        }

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
        // The isolated turn fails after ~20s; allow the 2s monitor + unload.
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
