import Foundation

/// 目标对话的写入权归属。
/// - ours：本 App 自己的 app-server 已加载该线程（`thread/loaded/list` 包含它）。
/// - desktop：ChatGPT/Codex 桌面端自己的 app-server 持有写锁。
/// - otherAgent：VS Code 扩展或其他 Codex 进程持有写锁。
/// - none：当前没有 writer。
/// - unknown：探测失败（lsof 不可用、进程路径不可读等），按保守策略处理。
enum WriterOwner: Equatable {
    case ours
    case desktop
    case otherAgent
    case none
    case unknown
}

/// 用户此刻的意图。自动恢复与手动操作的区别必须进入决策，
/// 不能把「Goal 原生续跑」和「发送自定义 Prompt」混为一谈。
enum RecoveryIntent: Equatable {
    /// 额度恢复后的自动守护。
    case automatic
    /// 用户要求恢复原 Goal/任务，不发送自定义 Prompt。
    case resumeGoal
    /// 用户明确要求把当前自定义指令发给所选对话（新 Prompt 语义）。
    case sendPrompt
}

/// 原生恢复观察的节奏与对象。
enum NativeObservation: Equatable {
    /// 桌面端持有对话且存在 Goal：等待它自行续跑。
    case desktopGoal
    /// 其他 Codex 进程持有对话：只观察，不介入。
    case otherOwner
    /// 写入权不明：保守观察后再重新评估。
    case conservative
}

/// 决策结果。所有会发送消息的分支都必须经过显式的安全条件。
enum RecoveryPlan: Equatable {
    case waitForQuota
    case waitForQuotaConfirmation
    /// 对话已有更新的 turn（或正在执行），无需介入。
    case alreadyActive(String)
    /// 对话已经离开本次额度失败（人工或原生恢复），无需介入。
    case alreadyMovedOn(String)
    /// Goal 处于 paused/blocked/budgetLimited/complete，明确不自动恢复。
    case notRecoverable(String)
    /// 只观察，不发任何消息。
    case observeNative(NativeObservation)
    /// Goal 仍为 usage_limited，但写入权在别的进程：
    /// 只通过官方 `thread/goal/set(active)` 恢复 Goal 状态，然后观察。
    case activateGoalAndObserve(NativeObservation)
    /// 没有其他 writer：resume 后再次 `thread/goal/set(active)`，
    /// 由官方 Goal continuation 启动 turn，而不是发送自定义 Prompt。
    case recoverGoalNatively
    /// 没有其他 writer：resume 后 `turn/start` 发送自定义 Prompt。
    case sendPromptViaServer
    /// 桌面端持有对话：先观察一个有限的宽限期，仍无新 turn 才通过 GUI 提交。
    case observeThenGUIPrompt
    /// 安全条件不满足（草稿、锁屏、辅助功能、其他 Agent 持锁等）。
    case blocked(BlockReason)
}

enum BlockReason: Equatable {
    case otherWriter
    case writerUnknown
    case screenLocked
    case accessibilityMissing
    case desktopNotRunning
    case emptyCommand
    case goalMissing
    case unreadableState

    var message: String {
        switch self {
        case .otherWriter:
            return L("其他 Codex 进程正在使用该对话；不抢占、不强行发送",
                     "Another Codex process is using this chat; not taking over or sending")
        case .writerUnknown:
            return L("无法确认对话写入权，暂不发送",
                     "Cannot confirm chat ownership; not sending")
        case .screenLocked:
            return L("屏幕已锁定，GUI 投递延后",
                     "Screen is locked; GUI delivery deferred")
        case .accessibilityMissing:
            return L("辅助功能未授权，无法执行 GUI 投递",
                     "Accessibility is not granted; GUI delivery unavailable")
        case .desktopNotRunning:
            return L("未找到正在运行的 Codex 桌面端",
                     "The Codex desktop app is not running")
        case .emptyCommand:
            return L("指令为空，未发送",
                     "Command is empty; nothing was sent")
        case .goalMissing:
            return L("该对话没有 Goal，无法执行原生 Goal 恢复",
                     "This chat has no Goal; native Goal recovery is unavailable")
        case .unreadableState:
            return L("对话状态暂时不可读，暂不发送",
                     "Chat state is temporarily unreadable; not sending")
        }
    }
}

/// 决策所需的全部外部信号。纯数据，便于单元测试覆盖竞态。
struct RecoverySignals: Equatable {
    let intent: RecoveryIntent
    let quotaAllowed: Bool
    let quotaConfirmed: Bool
    let commandIsEmpty: Bool
    let goalStatus: GoalStatus?
    /// false 表示 Goal 数据库暂时不可读；此时不得做任何发送决定。
    let goalReadable: Bool
    let latestTurn: TurnSnapshot?
    /// false 表示本地状态库暂时不可读；此时不得做任何发送决定。
    let latestTurnReadable: Bool
    let failedTurnId: String?
    let writerOwner: WriterOwner
    let screenLocked: Bool
    let accessibilityGranted: Bool
    let desktopRunning: Bool

    /// 最新 turn 是否仍属于本次额度失败。
    var latestTurnIsFailedTurn: Bool {
        guard let latestTurn, let failedTurnId else { return false }
        return latestTurn.turnId == failedTurnId
    }

    /// 是否出现了新的 turn（人工/原生恢复/其他客户端）。
    var hasNewerTurn: Bool {
        guard let latestTurn, let failedTurnId else { return false }
        return latestTurn.turnId != failedTurnId
    }
}

enum RecoveryPolicy {
    /// 决策顺序：
    /// 1. 额度未确认 → 等待；
    /// 2. 已有新 turn/执行中 → 不介入；
    /// 3. Goal 不可恢复状态 → 不介入；
    /// 4. 按 Goal 有无、写入权归属选择原生优先路径；
    /// 5. 所有发送分支检查空指令与 GUI 安全条件。
    static func plan(_ s: RecoverySignals) -> RecoveryPlan {
        guard s.quotaAllowed else { return .waitForQuota }
        guard s.quotaConfirmed else { return .waitForQuotaConfirmation }
        guard s.latestTurnReadable, s.goalReadable else { return .blocked(.unreadableState) }

        if let latest = s.latestTurn, Self.isActive(latest.status) {
            return .alreadyActive("对话正在执行（turn \(latest.turnId)）")
        }
        if s.hasNewerTurn {
            return .alreadyMovedOn("对话在额度失败后已有新的 turn，无需重复恢复")
        }
        if let latest = s.latestTurn, s.failedTurnId == nil,
           !Self.isUsageLimit(latest) {
            return .alreadyMovedOn("最新 turn 不是额度失败，无需恢复")
        }

        switch s.intent {
        case .sendPrompt:
            return promptPlan(s)
        case .resumeGoal:
            guard s.goalStatus != nil else { return .blocked(.goalMissing) }
            return goalPlan(s, allowPromptFallback: false)
        case .automatic:
            if s.goalStatus != nil {
                return goalPlan(s, allowPromptFallback: false)
            }
            return promptPlan(s)
        }
    }

    // MARK: - Goal

    private static func goalPlan(_ s: RecoverySignals,
                                 allowPromptFallback: Bool) -> RecoveryPlan {
        guard let goal = s.goalStatus else {
            return allowPromptFallback ? promptPlan(s) : .blocked(.goalMissing)
        }
        switch goal {
        case .paused:
            return .notRecoverable("Goal 已暂停；不自动恢复")
        case .blocked:
            return .notRecoverable("Goal 已受阻；不自动恢复")
        case .budgetLimited:
            return .notRecoverable("Goal 已触及预算上限；不自动恢复")
        case .complete:
            return .notRecoverable("Goal 已完成；不自动恢复")
        case .usageLimited, .active:
            break
        }

        let observation: NativeObservation
        switch s.writerOwner {
        case .desktop: observation = .desktopGoal
        case .otherAgent: observation = .otherOwner
        case .unknown: observation = .conservative
        case .none, .ours: observation = .conservative
        }

        switch (goal, s.writerOwner) {
        case (.usageLimited, .desktop), (.usageLimited, .otherAgent):
            // 不 resume，不抢锁；只更新 Goal 状态，让当前所有者自行续跑。
            return .activateGoalAndObserve(observation)
        case (.usageLimited, .none), (.usageLimited, .ours):
            // 没有其他 writer：本 App 加载线程后用官方 Goal continuation 启动。
            return .recoverGoalNatively
        case (.active, .desktop):
            return .observeNative(.desktopGoal)
        case (.active, .otherAgent):
            return .observeNative(.otherOwner)
        case (.active, .none), (.active, .ours):
            return .recoverGoalNatively
        case (_, .unknown):
            // 写入权不明时，只观察；不由本 App 主动加载线程。
            return .observeNative(.conservative)
        default:
            return .observeNative(.conservative)
        }
    }

    // MARK: - Prompt

    private static func promptPlan(_ s: RecoverySignals) -> RecoveryPlan {
        guard !s.commandIsEmpty else { return .blocked(.emptyCommand) }
        switch s.writerOwner {
        case .none, .ours:
            return .sendPromptViaServer
        case .desktop:
            guard s.desktopRunning else { return .blocked(.desktopNotRunning) }
            if s.screenLocked { return .blocked(.screenLocked) }
            if !s.accessibilityGranted { return .blocked(.accessibilityMissing) }
            // 先给桌面端/用户一个有限的自行恢复窗口，再考虑 GUI。
            return .observeThenGUIPrompt
        case .otherAgent:
            return .blocked(.otherWriter)
        case .unknown:
            return .blocked(.writerUnknown)
        }
    }

    // MARK: - 状态判断

    static func isActive(_ status: String) -> Bool {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "inprogress", "in_progress", "running", "queued", "pending":
            return true
        default:
            return false
        }
    }

    private static func isUsageLimit(_ turn: TurnSnapshot) -> Bool {
        QuotaError.isUsageLimit(turn.errorJson ?? "")
    }
}
