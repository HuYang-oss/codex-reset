import Foundation

/// 用量窗口（primary=5小时，secondary=1周）
struct RateLimitWindow: Decodable {
    /// 已用百分比 0-100
    let usedPercent: Int
    /// 恢复时间（Unix 秒）
    let resetsAt: Int?
    /// 窗口时长（分钟）：300=5小时, 10080=1周
    let windowDurationMins: Int?

    var displayRemainingPercent: Int? {
        guard (0...100).contains(usedPercent) else { return nil }
        return 100 - usedPercent
    }
}

/// The status item shows one window, while recovery considers every reported limit.
enum MenuQuotaWindow: String {
    case fiveHours, weekly

    init(preference: String?) {
        self = preference.flatMap(Self.init(rawValue:)) ?? .fiveHours
    }

    func window(in limits: RateLimitSnapshot?) -> RateLimitWindow? {
        guard let limits else { return nil }
        let (preferred, alternate, duration) = switch self {
        case .fiveHours: (limits.primary, limits.secondary, 300)
        case .weekly: (limits.secondary, limits.primary, 10_080)
        }
        if preferred?.windowDurationMins == duration { return preferred }
        if alternate?.windowDurationMins == duration { return alternate }
        // Older snapshots may omit the duration; their positions are the fallback.
        return preferred?.windowDurationMins == nil ? preferred : nil
    }

    func remainingPercent(in limits: RateLimitSnapshot?) -> Int? {
        window(in: limits)?.displayRemainingPercent
    }

    var title: String {
        switch self {
        case .fiveHours: return L("5 小时", "5 Hours")
        case .weekly: return L("每周", "Weekly")
        }
    }
}

/// 点数余额
struct CreditsSnapshot: Decodable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: String?
}

/// 支出控制/个人限额快照
struct SpendControlLimitSnapshot: Decodable {
    let limit: String
    let remainingPercent: Int
    let resetsAt: Int
    let used: String
}

/// 单个限额快照
struct RateLimitSnapshot: Decodable {
    let limitId: String?
    let limitName: String?
    let normalModelSlug: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
    let credits: CreditsSnapshot?
    let planType: String?
    /// rate_limit_reached / workspace_owner_usage_limit_reached 等
    let rateLimitReachedType: String?
    let spendControlReached: Bool?
    let individualLimit: SpendControlLimitSnapshot?
}

/// account/rateLimits/read 响应
struct AccountRateLimits: Decodable {
    let rateLimits: RateLimitSnapshot
    let rateLimitsByLimitId: [String: RateLimitSnapshot]?
    /// 后端权威许可。nil 表示不可用；不得仅凭百分比或 reset 时间推断恢复。
    let ordinaryUsageAllowed: Bool?
}

/// 结构化额度判断。自动恢复必须使用 ordinaryUsageAllowed == true，
/// 并且没有任一 bucket 报告耗尽。
struct QuotaStatus {
    let main: RateLimitSnapshot
    let snapshots: [RateLimitSnapshot]
    let ordinaryUsageAllowed: Bool?
    let isLimited: Bool
    let worstUsedPercent: Int
    let remainingPercent: Int
    let blockingResetAt: Int?
    private let hasMalformedPercentage: Bool

    init(_ response: AccountRateLimits) {
        self.main = response.rateLimits
        var all: [RateLimitSnapshot] = [response.rateLimits]
        if let byId = response.rateLimitsByLimitId {
            for value in byId.values {
                if !all.contains(where: { $0.limitId == value.limitId && $0.primary?.resetsAt == value.primary?.resetsAt }) {
                    all.append(value)
                }
            }
        }
        self.snapshots = all
        self.ordinaryUsageAllowed = response.ordinaryUsageAllowed

        var worst = 0
        var resets: [Int] = []
        var malformed = false
        var limited = response.ordinaryUsageAllowed == false
        for snapshot in all {
            if let reached = snapshot.rateLimitReachedType, reached != "none" {
                limited = true
            }
            if snapshot.spendControlReached == true { limited = true }
            for window in [snapshot.primary, snapshot.secondary].compactMap({ $0 }) {
                if let remaining = window.displayRemainingPercent {
                        worst = max(worst, 100 - remaining)
                } else {
                    malformed = true
                }
                if window.usedPercent >= 100 {
                    limited = true
                    if let reset = window.resetsAt { resets.append(reset) }
                }
            }
            if let individual = snapshot.individualLimit {
                if (0...100).contains(individual.remainingPercent) {
                        worst = max(worst, 100 - individual.remainingPercent)
                } else {
                    malformed = true
                }
                if individual.remainingPercent <= 0 {
                    limited = true
                    resets.append(individual.resetsAt)
                }
            }
        }
        self.isLimited = limited
        self.worstUsedPercent = min(max(worst, 0), 100)
        self.remainingPercent = 100 - self.worstUsedPercent
        self.blockingResetAt = resets.max()
        self.hasMalformedPercentage = malformed
    }

    /// 唯一自动恢复许可：后端明确允许且没有耗尽信号。
    var canAutoResume: Bool {
        ordinaryUsageAllowed == true && !isLimited && !hasMalformedPercentage
    }
}


// MARK: - 线程相关

/// thread/read 返回的线程信息
struct ThreadInfo: Decodable {
    let id: String
    let name: String?
    let preview: String?
    let cwd: String?
    let path: String?
    let source: String?
    let status: ThreadStatus?
    let updatedAt: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, preview, cwd, path, source, status, updatedAt
    }

    struct ThreadStatus: Decodable {
        let type: String
    }
}

struct ThreadReadResult: Decodable {
    let thread: ThreadInfo
}

/// turn/start 启动结果
struct TurnStartResult: Decodable {
    struct Turn: Decodable {
        let id: String
        let status: String
        let error: TurnError?
    }
    struct TurnError: Decodable {
        let codexErrorInfo: String?
        let message: String?
    }
    let turn: Turn
}

// MARK: - 用量历史

/// 一次 5 小时用量窗口（时间线上的一个点）
struct UsageResetEvent: Codable, Identifiable {
    let id: UUID
    /// 窗口开始时间（= 上次重置点）
    let windowStart: Date
    /// 下次重置时间
    let nextResetAt: Date
    /// 记录时的用量百分比
    let usedPercent: Double
    /// 检测到的时间
    let detectedAt: Date

    init(windowStart: Date, nextResetAt: Date, usedPercent: Double, detectedAt: Date = Date()) {
        self.id = UUID()
        self.windowStart = windowStart
        self.nextResetAt = nextResetAt
        self.usedPercent = usedPercent
        self.detectedAt = detectedAt
    }
}

enum UsageHistory {
    /// 同一 5h 窗口在早期版本中可能因每次启动重复写入；按分钟归并，
    /// 保留最新一条（输入应已按最新在前排序）。
    static func deduplicated(_ events: [UsageResetEvent]) -> [UsageResetEvent] {
        var seen = Set<String>()
        var result: [UsageResetEvent] = []
        for event in events {
            let start = Int(event.windowStart.timeIntervalSince1970 / 60)
            let reset = Int(event.nextResetAt.timeIntervalSince1970 / 60)
            let key = "\(start)-\(reset)"
            if seen.insert(key).inserted { result.append(event) }
        }
        return result
    }
}

