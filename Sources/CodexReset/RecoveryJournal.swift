import Foundation

/// 一个「线程 + 额度失败轮次」的恢复生命周期。只记录状态与轮次 ID，
/// 不保存 objective、Prompt 正文或账户信息。
enum RecoveryPhase: String, Codable, Equatable {
    /// 额度仍不可用。
    case waitingQuota
    /// 已看到一次允许读，等待第二次独立确认。
    case quotaConfirming
    /// 额度已确认，正在观察桌面端/原生 Goal 是否自行续跑。
    case observingNative
    /// 已通过官方 Goal 接口恢复 Goal 状态，等待所有者启动 continuation。
    case goalActivated
    /// 检测到非本 App 发起的新 turn（原生 Goal 或用户操作）。
    case nativeRunning
    /// 本 App 正在投递。
    case delivering
    /// GUI 已输入，等待本地回执。
    case awaitingReceipt
    /// 本 App 投递产生的 turn 正在执行。
    case runningOurs
    /// 最近一轮已结束（不代表 Goal 已完成）。
    case turnFinished
    /// Goal 已由 Codex 报告完成。
    case goalCompleted
    /// 安全条件暂时不满足（草稿、锁屏、辅助功能、其他 Agent 持锁等）。
    /// 非终态：下一轮会重新评估，条件解除后继续恢复。
    case blocked
    /// 需要人工处理（Goal 状态等不可自动解除的情况）。
    case needsHuman
    /// 投递结果不确定或失败，已停止自动重试。
    case failed
    /// 用户手动停止本轮自动续跑。
    case stopped

    var isTerminal: Bool {
        switch self {
        case .turnFinished, .goalCompleted, .needsHuman, .failed, .stopped:
            return true
        default:
            return false
        }
    }

    var isWaiting: Bool {
        switch self {
        case .waitingQuota, .quotaConfirming, .observingNative, .goalActivated:
            return true
        default:
            return false
        }
    }
}

struct RecoveryRecord: Codable, Equatable {
    let threadId: String
    let failedTurnId: String
    var phase: RecoveryPhase
    /// 最近一次观察到的写入权（ours/desktop/otherAgent/none/unknown）。
    var writerOwner: String
    /// 非本 App 发起的 turn。
    var nativeTurnId: String?
    /// 本 App 通过 app-server 或 GUI 投递产生的 turn。
    var ourTurnIds: [String]
    var lastActionAt: Date?
    var updatedAt: Date
    /// 面向日志/诊断的简短说明，不含 Prompt 正文或 objective。
    var note: String?

    var key: String { "\(threadId):\(failedTurnId)" }
}

/// 跨重启的恢复生命周期账本。与 `ResumeRetryTracker`（发送次数/退避）
/// 和 `HandledFailures`（按失败 turn 去重）互补：本类只记录「现在处于哪一步」。
final class RecoveryJournal {
    private static let storageKey = "recoveryJournalV1"
    private let defaults: UserDefaults
    private let capacity: Int
    private var records: [String: RecoveryRecord]
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard, capacity: Int = 500) {
        self.defaults = defaults
        self.capacity = max(1, capacity)
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([RecoveryRecord].self, from: data) {
            records = Dictionary(uniqueKeysWithValues: saved.suffix(self.capacity).map { ($0.key, $0) })
        } else {
            records = [:]
        }
    }

    func record(threadId: String) -> RecoveryRecord? {
        lock.lock(); defer { lock.unlock() }
        return records.values
            .filter { $0.threadId == threadId }
            .max { $0.updatedAt < $1.updatedAt }
    }

    func all() -> [RecoveryRecord] {
        lock.lock(); defer { lock.unlock() }
        return Array(records.values)
    }

    /// 只在内容变化时写入磁盘，避免观察轮询造成无意义的 UserDefaults 写。
    @discardableResult
    func update(threadId: String,
                failedTurnId: String,
                phase: RecoveryPhase,
                writerOwner: String = "unknown",
                nativeTurnId: String? = nil,
                ourTurnId: String? = nil,
                note: String? = nil,
                now: Date = Date()) -> RecoveryRecord {
        lock.lock()
        let key = "\(threadId):\(failedTurnId)"
        let isNew = records[key] == nil
        var record = records[key] ?? RecoveryRecord(
            threadId: threadId,
            failedTurnId: failedTurnId,
            phase: phase,
            writerOwner: writerOwner,
            nativeTurnId: nil,
            ourTurnIds: [],
            lastActionAt: nil,
            updatedAt: now,
            note: nil
        )
        let changed = isNew ||
            record.phase != phase ||
            record.writerOwner != writerOwner ||
            (nativeTurnId != nil && record.nativeTurnId != nativeTurnId) ||
            (ourTurnId != nil && !record.ourTurnIds.contains(ourTurnId!)) ||
            record.note != note
        guard changed else {
            lock.unlock()
            return record
        }
        record.phase = phase
        record.writerOwner = writerOwner
        if let nativeTurnId { record.nativeTurnId = nativeTurnId }
        if let ourTurnId, !record.ourTurnIds.contains(ourTurnId) {
            record.ourTurnIds.append(ourTurnId)
            if record.ourTurnIds.count > 8 {
                record.ourTurnIds.removeFirst(record.ourTurnIds.count - 8)
            }
        }
        if phase == .delivering || phase == .awaitingReceipt {
            record.lastActionAt = now
        }
        record.updatedAt = now
        record.note = note
        records[key] = record
        pruneIfNeeded()
        persistLocked()
        lock.unlock()
        return record
    }

    /// 线程离开本次额度失败（出现新 turn / 被取消勾选 / 被删除）时清理。
    func clear(threadId: String, failedTurnId: String? = nil) {
        lock.lock()
        let before = records.count
        if let failedTurnId {
            records.removeValue(forKey: "\(threadId):\(failedTurnId)")
        } else {
            records = records.filter { $0.value.threadId != threadId }
        }
        if records.count != before { persistLocked() }
        lock.unlock()
    }

    /// 只保留每个线程最近一条，避免旧失败 turn 长期占空间。
    func pruneThread(threadId: String, keeping failedTurnId: String) {
        lock.lock()
        let keep = "\(threadId):\(failedTurnId)"
        let before = records.count
        records = records.filter { $0.value.threadId != threadId || $0.key == keep }
        if records.count != before { persistLocked() }
        lock.unlock()
    }

    private func pruneIfNeeded() {
        guard records.count > capacity else { return }
        let sorted = records.values.sorted { $0.updatedAt > $1.updatedAt }
        records = Dictionary(uniqueKeysWithValues: sorted.prefix(capacity).map { ($0.key, $0) })
    }

    private func persistLocked() {
        let values = records.values.sorted { $0.updatedAt > $1.updatedAt }
        if let data = try? JSONEncoder().encode(values) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
