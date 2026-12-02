import Foundation

struct RolloutCursor {
    let path: String
    let identity: String
    let offset: UInt64
    let capturedAt: Date
}

struct DeliveryBaseline {
    let userMessageOrdinal: Int64?
    let rollout: RolloutCursor?
}

enum DeliveryReceiptError: Swift.Error, CustomStringConvertible {
    case unavailable(String)

    var description: String {
        switch self {
        case .unavailable(let message): return "发送回执不可用: \(message)"
        }
    }
}

/// 只读回执：历史库中的新 userMessage，或当前 rollout 文件中新出现的 user 消息。
/// 用于确认 GUI 兜底确实把指令送进了目标对话，而不是只看按键是否成功。
final class DeliveryReceipt {
    let codexHome: String
    private let reader: SQLiteReader

    init(codexHome: String) {
        self.codexHome = codexHome
        self.reader = SQLiteReader(codexHome: codexHome)
    }

    func capture(threadId: String) throws -> DeliveryBaseline {
        let at = Date()
        let ordinal = reader.latestUserMessageOrdinal(threadId: threadId)
        let path = reader.rolloutPath(threadId: threadId)
        let rollout = path.flatMap { RolloutReceipt.capture(path: $0, at: at) }
        guard ordinal != nil || rollout != nil else {
            throw DeliveryReceiptError.unavailable("没有可读的历史或 rollout 基线")
        }
        return DeliveryBaseline(userMessageOrdinal: ordinal, rollout: rollout)
    }

    func received(threadId: String, command: String, after baseline: DeliveryBaseline) throws -> Bool {
        var readable = false
        if let ordinal = baseline.userMessageOrdinal {
            if let result = reader.userMessageReceived(
                threadId: threadId, command: command, afterOrdinal: ordinal
            ) {
                readable = true
                if result { return true }
            }
        }
        if let cursor = baseline.rollout {
            if let result = RolloutReceipt.received(cursor: cursor, command: command) {
                readable = true
                if result { return true }
            }
        }
        guard readable else {
            throw DeliveryReceiptError.unavailable("历史库和 rollout 都暂时不可读")
        }
        return false
    }
}

enum RolloutReceipt {
    static func capture(path: String, at: Date) -> RolloutCursor? {
        let resolved = filePath(path)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved) else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        return RolloutCursor(
            path: resolved,
            identity: identity(attributes),
            offset: size,
            capturedAt: at
        )
    }

    /// nil 表示无法读取；false 表示可读但未发现新消息。
    static func received(cursor: RolloutCursor, command: String) -> Bool? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: cursor.path) else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let sameFile = identity(attributes) == cursor.identity
        let start: UInt64
        if sameFile, size >= cursor.offset {
            start = cursor.offset
        } else {
            // 文件被轮换/截断时只读尾部窗口，避免大对话全量扫描。
            start = size > 2 * 1024 * 1024 ? size - 2 * 1024 * 1024 : 0
        }
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: cursor.path)) else {
            return nil
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: start)
        } catch {
            return nil
        }
        var pending = Data()
        while let chunk = try? handle.read(upToCount: 65536) {
            if chunk.isEmpty { break }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                if matches(line, command: command, since: cursor.capturedAt.addingTimeInterval(-1)) {
                    return true
                }
            }
        }
        return false
    }

    private static func matches(_ data: Data, command: String, since: Date) -> Bool {
        guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let timestamp = row["timestamp"] as? String,
              let time = date(timestamp), time >= since,
              let payload = row["payload"] as? [String: Any] else { return false }
        let text: String
        if row["type"] as? String == "response_item",
           payload["type"] as? String == "message",
           payload["role"] as? String == "user",
           let parts = payload["content"] as? [[String: Any]] {
            text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        } else if row["type"] as? String == "event_msg",
                  payload["type"] as? String == "user_message",
                  let message = payload["message"] as? String {
            text = message
        } else {
            return false
        }
        let expected = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return !expected.isEmpty &&
            text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(expected)
    }

    private static func filePath(_ raw: String) -> String {
        if raw.hasPrefix("file://"), let url = URL(string: raw), url.isFileURL {
            return url.path
        }
        return raw
    }

    private static func identity(_ attributes: [FileAttributeKey: Any]) -> String {
        "\(attributes[.systemNumber] ?? "")/\(attributes[.systemFileNumber] ?? "")"
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
