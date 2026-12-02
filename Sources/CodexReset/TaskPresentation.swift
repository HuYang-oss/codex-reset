import SwiftUI

/// 面向用户的任务状态。内部状态更细，这里只保留普通用户需要理解的层级。
enum TaskDisplayState: Equatable {
    case idle
    case waitingQuota
    case confirmingQuota
    case observingNative(owner: WriterOwner)
    case goalActivated
    case nativeRunning
    case delivering
    case awaitingReceipt
    case runningOurs
    case turnFinished
    case goalCompleted
    case blocked(String)
    case needsHuman(String)
    case failed(String)
    case stopped

    var isRunning: Bool {
        switch self {
        case .delivering, .awaitingReceipt, .runningOurs, .nativeRunning:
            return true
        default:
            return false
        }
    }

    var needsAttention: Bool {
        switch self {
        case .blocked, .needsHuman, .failed:
            return true
        default:
            return false
        }
    }
}

/// 状态色调：界面只用系统语义色，不自行发明品牌色。
enum TaskTone {
    case neutral
    case waiting
    case active
    case success
    case warning
    case failure

    var color: Color {
        switch self {
        case .neutral: return .secondary
        case .waiting: return .orange
        case .active: return .accentColor
        case .success: return .green
        case .warning: return .yellow
        case .failure: return .red
        }
    }

    var symbol: String {
        switch self {
        case .neutral: return "minus"
        case .waiting: return "hourglass"
        case .active: return "bolt.horizontal.circle"
        case .success: return "checkmark.circle"
        case .warning: return "exclamationmark.triangle"
        case .failure: return "xmark.octagon"
        }
    }
}

struct TaskPresentation: Equatable {
    let state: TaskDisplayState
    let label: String
    let detail: String
    let tone: TaskTone

    static func from(record: RecoveryRecord?,
                     goal: GoalStatus?,
                     isSelected: Bool,
                     isPaused: Bool,
                     quotaWaiting: Bool,
                     liveTurnStatus: String? = nil) -> TaskPresentation {
        guard isSelected else {
            return TaskPresentation(state: .idle,
                                    label: L("未守护", "Not watched"),
                                    detail: L("勾选后参与额度恢复守护", "Select to include in guarded recovery"),
                                    tone: .neutral)
        }
        if let record {
            switch record.phase {
            case .waitingQuota:
                return TaskPresentation(state: .waitingQuota,
                                        label: L("等待额度", "Waiting for quota"),
                                        detail: record.note ?? L("恢复后自动继续", "Will continue after reset"),
                                        tone: .waiting)
            case .quotaConfirming:
                return TaskPresentation(state: .confirmingQuota,
                                        label: L("确认额度", "Confirming quota"),
                                        detail: record.note ?? L("正在等待第二次独立确认", "Waiting for a second independent confirmation"),
                                        tone: .waiting)
            case .observingNative:
                let owner = writerOwner(from: record.writerOwner)
                return TaskPresentation(state: .observingNative(owner: owner),
                                        label: L("观察 Codex 恢复", "Watching Codex"),
                                        detail: record.note ?? L("暂不发送，等待 Codex 自行恢复", "Not sending; waiting for Codex to recover"),
                                        tone: .waiting)
            case .goalActivated:
                return TaskPresentation(state: .goalActivated,
                                        label: L("Goal 已恢复", "Goal restored"),
                                        detail: record.note ?? L("等待 Codex 启动续跑", "Waiting for Codex to continue"),
                                        tone: .waiting)
            case .nativeRunning:
                return TaskPresentation(state: .nativeRunning,
                                        label: L("Codex 正在执行", "Codex is running"),
                                        detail: record.note ?? L("由 Codex 自行恢复，本 App 未发送指令", "Recovered by Codex; this app sent nothing"),
                                        tone: .active)
            case .delivering:
                return TaskPresentation(state: .delivering,
                                        label: L("正在发送", "Sending"),
                                        detail: record.note ?? L("正在提交恢复指令", "Submitting recovery action"),
                                        tone: .active)
            case .awaitingReceipt:
                return TaskPresentation(state: .awaitingReceipt,
                                        label: L("等待回执", "Awaiting receipt"),
                                        detail: record.note ?? L("已输入，正在确认目标对话收到", "Input sent; confirming receipt"),
                                        tone: .active)
            case .runningOurs:
                return TaskPresentation(state: .runningOurs,
                                        label: L("已发送 · 执行中", "Sent · running"),
                                        detail: record.note ?? L("CodexReset 已投递并确认", "Delivered and confirmed by CodexReset"),
                                        tone: .active)
            case .turnFinished:
                return TaskPresentation(state: .turnFinished,
                                        label: L("本轮已结束", "Turn finished"),
                                        detail: record.note ?? L("最近一轮已结束，Goal 可能仍在进行", "The latest turn ended; the Goal may still be active"),
                                        tone: .success)
            case .goalCompleted:
                return TaskPresentation(state: .goalCompleted,
                                        label: L("Goal 已完成", "Goal complete"),
                                        detail: record.note ?? L("Codex 报告 Goal 已完成", "Codex reports the Goal is complete"),
                                        tone: .success)
            case .blocked:
                return TaskPresentation(state: .blocked(record.note ?? ""),
                                        label: L("等待条件", "Waiting for conditions"),
                                        detail: record.note ?? L("条件解除后会自动重试", "Will retry automatically when conditions clear"),
                                        tone: .warning)
            case .needsHuman:
                return TaskPresentation(state: .needsHuman(record.note ?? ""),
                                        label: L("需要处理", "Needs attention"),
                                        detail: record.note ?? L("请打开面板查看原因", "Open the panel for details"),
                                        tone: .warning)
            case .failed:
                return TaskPresentation(state: .failed(record.note ?? ""),
                                        label: L("恢复未完成", "Recovery incomplete"),
                                        detail: record.note ?? L("已停止自动重试", "Automatic retry stopped"),
                                        tone: .failure)
            case .stopped:
                return TaskPresentation(state: .stopped,
                                        label: L("已停止自动续跑", "Auto-continue stopped"),
                                        detail: record.note ?? L("Codex 中已运行的任务不会中断", "A running Codex task is not interrupted"),
                                        tone: .neutral)
            }
        }
        if let liveTurnStatus, RecoveryPolicy.isActive(liveTurnStatus) {
            return TaskPresentation(state: .nativeRunning,
                                    label: L("Codex 正在执行", "Codex is running"),
                                    detail: L("对话当前有运行中的 turn；本 App 未发送新指令",
                                              "A turn is running; this app sent nothing"),
                                    tone: .active)
        }
        if isPaused {
            return TaskPresentation(state: quotaWaiting ? .waitingQuota : .idle,
                                    label: quotaWaiting ? L("等待额度", "Waiting for quota") : L("待恢复", "Pending"),
                                    detail: quotaWaiting
                                        ? L("额度恢复后按原生优先策略恢复", "Recovers with native-first policy after reset")
                                        : L("可通过主操作立即恢复", "Use the primary action to recover now"),
                                    tone: .waiting)
        }
        if let liveTurnStatus,
           liveTurnStatus.lowercased() == "completed" {
            return TaskPresentation(state: .idle,
                                    label: L("待命", "Standby"),
                                    detail: L("最近一轮已结束；本 App 未检测到额度失败",
                                              "The latest turn finished; no quota failure was detected"),
                                    tone: .neutral)
        }
        return TaskPresentation(state: .idle,
                                label: L("待命", "Standby"),
                                detail: goal == .complete
                                    ? L("Goal 已完成", "Goal complete")
                                    : L("没有待恢复的额度失败", "No pending quota failure"),
                                tone: .neutral)
    }

    private static func writerOwner(from value: String) -> WriterOwner {
        switch value {
        case "ours": return .ours
        case "desktop": return .desktop
        case "otherAgent": return .otherAgent
        case "none": return .none
        default: return .unknown
        }
    }
}

/// 菜单栏与面板顶部的整体状态。
enum GuardianStatus: Equatable {
    case connecting
    case disconnected
    case idle
    case waitingQuota(count: Int, resetsAt: Int?)
    case watching(count: Int)
    case running(count: Int)
    case needsAttention(count: Int)
    case stopped(count: Int)

    var tone: TaskTone {
        switch self {
        case .connecting, .idle, .stopped: return .neutral
        case .disconnected: return .failure
        case .waitingQuota, .watching: return .waiting
        case .running: return .active
        case .needsAttention: return .warning
        }
    }
}
