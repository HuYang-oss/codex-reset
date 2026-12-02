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
                return [:]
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
        try await client.initialize()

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
        try await client.initialize()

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
