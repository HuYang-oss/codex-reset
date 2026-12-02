import Foundation

/// app-server JSON-RPC 错误
struct JSONRPCError: Swift.Error, CustomStringConvertible {
    let code: Int
    let message: String
    let data: Any?

    var description: String {
        if let data = data {
            return "\(message) (data: \(data))"
        }
        return message
    }
}

/// 基于 WebSocket 的 Codex app-server JSON-RPC 客户端。
/// 消息为 JSON-RPC 2.0，但不带 "jsonrpc" 字段；先 initialize 再 initialized。
final class AppServerClient {
    enum ClientError: Swift.Error, CustomStringConvertible {
        case timeout(method: String)
        case closed

        var description: String {
            switch self {
            case .timeout(let method):
                return "app-server 请求超时: \(method)"
            case .closed:
                return "app-server 连接已关闭"
            }
        }
    }

    private let ws: WebSocketClient
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Swift.Error>] = [:]
    private var timeoutWorkItems: [Int: DispatchWorkItem] = [:]
    private let lock = NSLock()

    /// 收到的服务端通知回调 (method, params)
    var onNotification: ((String, [String: Any]) -> Void)?

    init(ws: WebSocketClient) {
        self.ws = ws
        ws.onText = { [weak self] text in self?.handle(text) }
        ws.onClose = { [weak self] _ in self?.failAllPending(ClientError.closed) }
    }

    /// 建立 WebSocket 连接并完成握手
    func connect() throws {
        try ws.connect()
    }

    func close() {
        ws.close()
        failAllPending(ClientError.closed)
    }

    /// 协议握手：initialize 请求 + initialized 通知
    func initialize() async throws {
        _ = try await request("initialize", params: [
            "clientInfo": ["name": "CodexReset", "version": "1.0.1"],
            "capabilities": ["experimentalApi": true]
        ])
        try notify("initialized", params: [:])
    }

    /// 发送请求并等待响应。超时会清理 continuation，避免轮询永久挂起。
    func request(_ method: String,
                 params: [String: Any]? = nil,
                 timeout: TimeInterval = 30) async throws -> [String: Any] {
        let id: Int = lock.withLock {
            let value = nextId
            nextId += 1
            return value
        }

        var body: [String: Any] = ["method": method, "id": id]
        if let params { body["params"] = params }

        return try await withCheckedThrowingContinuation { cont in
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let pendingCont: CheckedContinuation<[String: Any], Swift.Error>? = self.lock.withLock {
                    self.timeoutWorkItems.removeValue(forKey: id)
                    return self.pending.removeValue(forKey: id)
                }
                pendingCont?.resume(throwing: ClientError.timeout(method: method))
            }

            lock.withLock {
                pending[id] = cont
                timeoutWorkItems[id] = timeoutItem
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + max(1, timeout),
                execute: timeoutItem
            )

            do {
                let text = try Self.jsonText(body)
                try ws.sendText(text)
                #if DEBUG
                FileHandle.standardError.write("[RPC-SENT] \(method) id=\(id)\n".data(using: .utf8)!)
                #endif
            } catch {
                let pendingCont: CheckedContinuation<[String: Any], Swift.Error>? = lock.withLock {
                    timeoutWorkItems.removeValue(forKey: id)?.cancel()
                    return pending.removeValue(forKey: id)
                }
                pendingCont?.resume(throwing: error)
            }
        }
    }

    /// 发送请求并解码为指定模型
    func requestDecoded<T: Decodable>(_ method: String,
                                      params: [String: Any]? = nil,
                                      as type: T.Type,
                                      timeout: TimeInterval = 30) async throws -> T {
        let dict = try await request(method, params: params, timeout: timeout)
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(type, from: data)
    }

    /// 发送通知（无需响应）
    func notify(_ method: String, params: [String: Any]) throws {
        var body: [String: Any] = ["method": method]
        if !params.isEmpty { body["params"] = params }
        try ws.sendText(try Self.jsonText(body))
    }

    // MARK: - 内部

    private static func jsonText(_ obj: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj)
        guard let text = String(data: data, encoding: .utf8) else {
            throw JSONRPCError(code: -1, message: "JSON 编码失败", data: nil)
        }
        return text
    }

    private func handle(_ text: String) {
        #if DEBUG
        FileHandle.standardError.write("[RPC-RECV] \(text.prefix(200))\n".data(using: .utf8)!)
        #endif
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            #if DEBUG
            FileHandle.standardError.write("[RPC-PARSE-FAIL] \(text.prefix(200))\n".data(using: .utf8)!)
            #endif
            return
        }

        if let method = obj["method"] as? String {
            onNotification?(method, obj["params"] as? [String: Any] ?? [:])
            return
        }
        guard let id = obj["id"] as? Int else { return }

        let (cont, timeoutItem): (CheckedContinuation<[String: Any], Swift.Error>?, DispatchWorkItem?) = lock.withLock {
            let continuation = pending.removeValue(forKey: id)
            let item = timeoutWorkItems.removeValue(forKey: id)
            return (continuation, item)
        }
        timeoutItem?.cancel()

        if let error = obj["error"] as? [String: Any] {
            cont?.resume(throwing: JSONRPCError(
                code: error["code"] as? Int ?? -1,
                message: error["message"] as? String ?? "未知错误",
                data: error["data"]
            ))
        } else if let result = obj["result"] as? [String: Any] {
            cont?.resume(returning: result)
        } else {
            cont?.resume(returning: [:])
        }
    }

    /// 连接断开时结束所有等待者，防止调用方永久挂起。
    private func failAllPending(_ error: Error) {
        let continuations: [CheckedContinuation<[String: Any], Swift.Error>] = lock.withLock {
            let values = Array(pending.values)
            pending.removeAll()
            timeoutWorkItems.values.forEach { $0.cancel() }
            timeoutWorkItems.removeAll()
            return values
        }
        continuations.forEach { $0.resume(throwing: error) }
    }
}
