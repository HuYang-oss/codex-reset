import Foundation
import Testing
@testable import CodexReset

/// 2026-12-03 03:01 真实竞态的可重复决策测试。
/// 目标：证明「桌面端持锁 + Goal usage_limited + 有草稿」时不会 resume、不会 GUI，
/// 只在额度确认后通过官方 Goal 接口恢复状态并观察。
@Suite("Native-first recovery policy")
struct RecoveryPolicyTests {
    private func signals(
        intent: RecoveryIntent = .automatic,
        quotaAllowed: Bool = true,
        quotaConfirmed: Bool = true,
        commandIsEmpty: Bool = false,
        goal: GoalStatus? = nil,
        goalReadable: Bool = true,
        latestTurn: TurnSnapshot? = TurnSnapshot(
            threadId: "thread", turnId: "failed", status: "failed",
            errorJson: #"{"codexErrorInfo":"usageLimitExceeded"}"#
        ),
        readable: Bool = true,
        failedTurnId: String? = "failed",
        owner: WriterOwner = .desktop,
        screenLocked: Bool = false,
        accessibility: Bool = true,
        desktopRunning: Bool = true
    ) -> RecoverySignals {
        RecoverySignals(
            intent: intent,
            quotaAllowed: quotaAllowed,
            quotaConfirmed: quotaConfirmed,
            commandIsEmpty: commandIsEmpty,
            goalStatus: goal,
            goalReadable: goalReadable,
            latestTurn: latestTurn,
            latestTurnReadable: readable,
            failedTurnId: failedTurnId,
            writerOwner: owner,
            screenLocked: screenLocked,
            accessibilityGranted: accessibility,
            desktopRunning: desktopRunning
        )
    }

    @Test("Quota gate and second confirmation come first")
    func quotaGate() {
        #expect(RecoveryPolicy.plan(signals(quotaAllowed: false)) == .waitForQuota)
        #expect(RecoveryPolicy.plan(signals(quotaConfirmed: false)) == .waitForQuotaConfirmation)
    }

    @Test("Unreadable state never leads to a send")
    func unreadableState() {
        #expect(RecoveryPolicy.plan(signals(readable: false)) == .blocked(.unreadableState))
        #expect(RecoveryPolicy.plan(signals(goalReadable: false))
                == .blocked(.unreadableState))
    }

    @Test("An active or newer turn means Codex is already recovering")
    func alreadyRecovering() {
        let running = TurnSnapshot(threadId: "thread", turnId: "new", status: "inProgress", errorJson: nil)
        #expect(RecoveryPolicy.plan(signals(latestTurn: running)) == .alreadyActive("对话正在执行（turn new）"))

        let completed = TurnSnapshot(threadId: "thread", turnId: "new", status: "completed", errorJson: nil)
        #expect(RecoveryPolicy.plan(signals(latestTurn: completed))
                == .alreadyMovedOn("对话在额度失败后已有新的 turn，无需重复恢复"))
    }

    @Test("Goal terminal states are never auto-restarted")
    func goalTerminalStates() {
        for status in [GoalStatus.paused, .blocked, .budgetLimited, .complete] {
            let plan = RecoveryPolicy.plan(signals(goal: status))
            guard case .notRecoverable = plan else {
                Issue.record("expected notRecoverable for \(status), got \(plan)")
                continue
            }
        }
    }

    @Test("Desktop holds a usage-limited Goal: activate only, never resume or prompt")
    func desktopGoalActivationOnly() {
        let plan = RecoveryPolicy.plan(signals(goal: .usageLimited, owner: .desktop))
        #expect(plan == .activateGoalAndObserve(.desktopGoal))
        // Even with an empty command, native Goal recovery does not need one.
        #expect(RecoveryPolicy.plan(signals(commandIsEmpty: true, goal: .usageLimited, owner: .desktop))
                == .activateGoalAndObserve(.desktopGoal))
    }

    @Test("No writer: recover Goal natively, without sending a custom prompt")
    func noWriterGoal() {
        #expect(RecoveryPolicy.plan(signals(goal: .usageLimited, owner: .none))
                == .recoverGoalNatively)
        #expect(RecoveryPolicy.plan(signals(goal: .active, owner: .none))
                == .recoverGoalNatively)
    }

    @Test("Desktop holds an active Goal: observe only")
    func desktopActiveGoal() {
        #expect(RecoveryPolicy.plan(signals(goal: .active, owner: .desktop))
                == .observeNative(.desktopGoal))
    }

    @Test("Other Agent holds the writer lock: never take over")
    func otherAgent() {
        #expect(RecoveryPolicy.plan(signals(owner: .otherAgent))
                == .blocked(.otherWriter))
        #expect(RecoveryPolicy.plan(signals(goal: .usageLimited, owner: .otherAgent))
                == .activateGoalAndObserve(.otherOwner))
    }

    @Test("Unknown writer: conservative observation, no send")
    func unknownWriter() {
        #expect(RecoveryPolicy.plan(signals(owner: .unknown))
                == .blocked(.writerUnknown))
        #expect(RecoveryPolicy.plan(signals(goal: .usageLimited, owner: .unknown))
                == .observeNative(.conservative))
    }

    @Test("GUI prompt requires command, desktop, unlock, accessibility")
    func guiPromptSafety() {
        #expect(RecoveryPolicy.plan(signals(commandIsEmpty: true, owner: .desktop))
                == .blocked(.emptyCommand))
        #expect(RecoveryPolicy.plan(signals(owner: .desktop, screenLocked: true))
                == .blocked(.screenLocked))
        #expect(RecoveryPolicy.plan(signals(owner: .desktop, accessibility: false))
                == .blocked(.accessibilityMissing))
        #expect(RecoveryPolicy.plan(signals(owner: .desktop)) == .observeThenGUIPrompt)
    }

    @Test("No writer and no Goal: send the prompt through the app-server")
    func serverPrompt() {
        #expect(RecoveryPolicy.plan(signals(owner: .none)) == .sendPromptViaServer)
    }

    @Test("Explicit prompt intent bypasses Goal semantics")
    func explicitPrompt() {
        let plan = RecoveryPolicy.plan(signals(intent: .sendPrompt, goal: .usageLimited,
                                               owner: .desktop))
        #expect(plan == .observeThenGUIPrompt)
    }

    @Test("Explicit Goal recovery requires an existing Goal")
    func explicitGoalMissing() {
        #expect(RecoveryPolicy.plan(signals(intent: .resumeGoal, goal: nil, owner: .desktop))
                == .blocked(.goalMissing))
    }

    @Test("A synthetic 03:01 race sequence chooses native observation, not GUI")
    func realRaceSequence() {
        // 03:01:42: quota confirmed, desktop holds the lock, Goal is usage_limited,
        // and a draft exists (the draft itself is checked inside the GUI path).
        let beforeNative = signals(goal: .usageLimited, owner: .desktop)
        #expect(RecoveryPolicy.plan(beforeNative) == .activateGoalAndObserve(.desktopGoal))

        // 03:01:45: the desktop starts a goal turn. Even if a new quota poll runs,
        // the decision must be "already active", not another send.
        let nativeTurn = TurnSnapshot(threadId: "thread", turnId: "native-goal",
                                      status: "inProgress", errorJson: nil)
        #expect(RecoveryPolicy.plan(signals(goal: .active, latestTurn: nativeTurn, owner: .desktop))
                == .alreadyActive("对话正在执行（turn native-goal）"))
    }
}
