import Foundation

/// 每个「线程 + 失败轮次」的发送/重试账本。状态跨重启保存。
/// 首次尝试后至少等待 30 秒，用本地记录确认是否真的产生新轮次；
/// 最多 1 次首发 + 3 次重试。数据库不可读时不消耗重试，也不盲发。
final class ResumeRetryTracker {
    static let maxRetries = 3
    static let maxAttempts = maxRetries + 1
    static let verificationInterval: TimeInterval = 30

    enum Decision: Equatable {
        case ready(attempt: Int)
        case wait
        case exhausted
    }

    struct Entry: Codable, Equatable {
        let threadId: String
        let failedTurnId: String
        var attempts: Int
        var verifyAfter: Date
        var notifiedExhausted: Bool
    }

    private static let storageKey = "quotaResumeAttemptsV2"
    private let defaults: UserDefaults
    private let capacity: Int
    private var records: [Entry]

    init(defaults: UserDefaults = .standard, capacity: Int = 500) {
        self.defaults = defaults
        self.capacity = max(1, capacity)
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            records = Array(saved.suffix(self.capacity))
        } else {
            records = []
        }
    }

    var trackedFailures: [Entry] { records }

    func decision(threadId: String, failedTurnId: String, now: Date = Date()) -> Decision {
        guard let record = records.first(where: {
            $0.threadId == threadId && $0.failedTurnId == failedTurnId
        }) else {
            return .ready(attempt: 1)
        }
        if now < record.verifyAfter { return .wait }
        if record.attempts >= Self.maxAttempts { return .exhausted }
        return .ready(attempt: record.attempts + 1)
    }

    /// 只有真正可能已提交的尝试才计数；锁屏/忙碌/明确未提交不消耗额度。
    @discardableResult
    func recordAttempt(threadId: String, failedTurnId: String, now: Date = Date()) -> Int {
        if let index = records.firstIndex(where: {
            $0.threadId == threadId && $0.failedTurnId == failedTurnId
        }) {
            records[index].attempts = min(records[index].attempts + 1, Self.maxAttempts)
            records[index].verifyAfter = now.addingTimeInterval(Self.verificationInterval)
            records[index].notifiedExhausted = false
            persist()
            return records[index].attempts
        }
        records.append(Entry(
            threadId: threadId,
            failedTurnId: failedTurnId,
            attempts: 1,
            verifyAfter: now.addingTimeInterval(Self.verificationInterval),
            notifiedExhausted: false
        ))
        if records.count > capacity {
            records.removeFirst(records.count - capacity)
        }
        persist()
        return 1
    }

    /// 返回 true 时只通知一次。
    func markExhaustedNotified(threadId: String, failedTurnId: String) -> Bool {
        guard let index = records.firstIndex(where: {
            $0.threadId == threadId && $0.failedTurnId == failedTurnId
        }), records[index].attempts >= Self.maxAttempts,
              !records[index].notifiedExhausted else { return false }
        records[index].notifiedExhausted = true
        persist()
        return true
    }

    func clear(threadId: String, failedTurnId: String) {
        let old = records.count
        records.removeAll { $0.threadId == threadId && $0.failedTurnId == failedTurnId }
        if records.count != old { persist() }
    }

    /// 删除对话后清理该线程的所有发送/重试记录。
    func clear(threadId: String) {
        let old = records.count
        records.removeAll { $0.threadId == threadId }
        if records.count != old { persist() }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
