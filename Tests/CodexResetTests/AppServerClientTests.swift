import Foundation
import Testing
@testable import CodexReset

@Suite("App-server client decoding and timeouts")
struct AppServerClientTests {
    @Test("Goal get/set decode through the JSON-RPC client")
    func goalCalls() async throws {
        let transport = FakeTransport()
        transport.handler = { method, params, id in
            switch method {
            case "initialize":
                return ["userAgent": "codex_cli_rs/0.173.0 (Mac OS; arm64)"]
            case "thread/goal/get":
                return ["goal": [
                    "threadId": params["threadId"] as? String ?? "",
                    "objective": "test",
                    "status": "usageLimited",
                    "tokenBudget": NSNull(),
                    "tokensUsed": 1,
                    "timeUsedSeconds": 2,
                    "createdAt": 3,
                    "updatedAt": 4
                ]]
            case "thread/goal/set":
                return ["goal": [
                    "threadId": params["threadId"] as? String ?? "",
                    "objective": "test",
                    "status": "active",
                    "tokenBudget": NSNull(),
                    "tokensUsed": 1,
                    "timeUsedSeconds": 2,
                    "createdAt": 3,
                    "updatedAt": 4
                ]]
            default:
                return nil
            }
        }
        let client = AppServerClient(transport: transport)
        try client.connect()
        let version = try await client.initialize()
        #expect(version == "0.173.0")

        let goal = try await client.goal(threadId: "thread-1")
        #expect(goal?.status == "usageLimited")
        #expect(goal?.tokensUsed == 1)

        let activated = try await client.activateGoal(threadId: "thread-1")
        #expect(activated.status == "active")
        #expect(transport.sentMethods.contains("thread/goal/set"))
    }

    @Test("Request timeout resumes the caller instead of hanging")
    func requestTimeout() async throws {
        let transport = FakeTransport()
        transport.handler = { method, _, _ in
            method == "initialize" ? [:] : nil
        }
        let client = AppServerClient(transport: transport)
        try client.connect()
        let version = try await client.initialize()
        #expect(version == nil)

        do {
            _ = try await client.request("never/responds", params: [:], timeout: 0.1)
            Issue.record("Expected a timeout")
        } catch let error as AppServerClient.ClientError {
            #expect(error.description.contains("超时"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

@Suite("Thread writer lock release")
struct ThreadWriterLockReleaseTests {
    @Test("releaseThread unsubscribes and verifies the thread unloaded")
    func releaseVerifiesUnload() async throws {
        let transport = FakeTransport()
        transport.handler = { method, _, _ in
            switch method {
            case "initialize": return [:]
            case "thread/unsubscribe": return ["status": "unsubscribed"]
            case "thread/loaded/list": return ["data": []]
            default: return nil
            }
        }
        let client = AppServerClient(transport: transport)
        try client.connect()
        try await client.initialize()
        let engine = AutoContinueEngine(codexHome: "/tmp/codexreset-test-home")

        let result = await engine.releaseThread(
            client: client, threadId: "thread-1", reason: "test"
        )

        #expect(result.verified)
        #expect(result.detail.contains("已卸载线程"))
        #expect(transport.sentMethods.contains("thread/unsubscribe"))
        #expect(transport.sentMethods.contains("thread/loaded/list"))
    }

    @Test("releaseThread does not claim success when unload is unconfirmed")
    func releaseUnconfirmed() async throws {
        let transport = FakeTransport()
        transport.handler = { method, _, _ in
            switch method {
            case "initialize": return [:]
            case "thread/unsubscribe": return ["status": "unsubscribed"]
            case "thread/loaded/list": return ["data": ["thread-1"]]
            default: return nil
            }
        }
        let client = AppServerClient(transport: transport)
        try client.connect()
        try await client.initialize()
        let engine = AutoContinueEngine(codexHome: "/tmp/codexreset-test-home")

        let result = await engine.releaseThread(
            client: client, threadId: "thread-1", reason: "test",
            unloadTimeout: 0.2
        )

        #expect(!result.verified)
        #expect(result.detail.contains("尚未确认"))
    }

    @Test("Own app-server disables the 60s thread unload delay")
    func ownServerArgumentsDisableUnloadDelay() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let withoutAuth = StdioTransport.appServerArguments(codexHome: home.path)
        #expect(withoutAuth == ["-c", "thread_unload_delay_secs=0", "app-server"])
        #expect(!withoutAuth.joined(separator: " ").contains("cli_auth_credentials_store"))

        FileManager.default.createFile(atPath: home.appendingPathComponent("auth.json").path,
                                       contents: Data())
        let withAuth = StdioTransport.appServerArguments(codexHome: home.path)
        #expect(withAuth.contains("thread_unload_delay_secs=0"))
        #expect(withAuth.joined(separator: " ").contains("cli_auth_credentials_store"))
        #expect(withAuth.last == "app-server")
    }
}

private final class FakeTransport: AppServerTransport {
    var onText: ((String) -> Void)?
    var onClose: ((Swift.Error?) -> Void)?
    var isOpen = false
    var diagnosticTail = ""
    var sentMethods: [String] = []
    /// (method, params, id) -> result object; return nil to simulate no response.
    var handler: ((String, [String: Any], Int) -> [String: Any]?)?

    func start() throws {
        isOpen = true
    }

    func send(_ text: String) throws {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = obj["method"] as? String else { return }
        sentMethods.append(method)
        guard let id = obj["id"] as? Int,
              let result = handler?(method, obj["params"] as? [String: Any] ?? [:], id) else { return }
        let response: [String: Any] = ["id": id, "result": result]
        let responseData = try JSONSerialization.data(withJSONObject: response)
        onText?(String(decoding: responseData, as: UTF8.self))
    }

    func close() {
        isOpen = false
        onClose?(nil)
    }
}
