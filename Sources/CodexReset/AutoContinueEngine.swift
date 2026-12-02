import Foundation
import AppKit
import ApplicationServices

/// 一次 Prompt 投递事务的结果。只有 confirmed / deliveredTurnFailed 表示消息确实已提交。
struct ResumeOutcome: Equatable {
    enum Kind: Equatable {
        case confirmed
        case deliveredTurnFailed
        case notSent
        case deferredLocked
        case deferredBusy
        /// 输入框有用户草稿：不是失败，条件解除后可再次尝试。
        case deferredDraft
        case uncertain
        case needsHuman
    }

    let kind: Kind
    let turnId: String?
    let detail: String
    /// 保留字段：Prompt 投递不涉及 Goal 激活。
    var goal: GoalOutcome = .notNeeded
    /// 是否已在真正提交前把 claim 写入持久化账本（用于崩溃后核对）。
    var claimed: Bool = false

    var didSubmit: Bool { kind == .confirmed || kind == .deliveredTurnFailed }
}

enum GoalOutcome: Equatable {
    case notNeeded
    case activated
    case failed(String)
}

/// 官方 Goal 状态恢复的结果。
enum GoalActivationResult: Equatable {
    case activated
    case alreadyActive
    case failed(String)
}

/// 通过官方 Goal continuation 启动任务的结果。
enum NativeGoalStartResult: Equatable {
    case started(turnId: String, detail: String)
    case noTurn(String)
    case deferred(String)
    case failed(String)
}

/// 辅助功能权限检测、系统设置跳转与通知脚本。
/// 实际 GUI 输入在 `GUIContinuation` 中完成（会先拒绝非空草稿）。
struct AppleScriptAutomation {
    static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @discardableResult
    static func runAppleScript(_ script: String, arguments: [String] = []) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script] + arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0 else {
            let msg = String(data: data, encoding: .utf8) ?? "AppleScript 失败"
            throw JSONRPCError(code: -1, message: msg, data: nil)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// 恢复引擎：
/// - Goal 线程优先走官方 `thread/goal/set(active)` + Goal continuation，不发送自定义 Prompt；
/// - 普通对话才使用 `thread/resume` + `turn/start`，必要时 GUI 兜底；
/// - 写入权在别的进程时不抢锁，只观察/更新 Goal 状态。
final class AutoContinueEngine {
    let codexHome: String
    private let reader: SQLiteReader
    private let goals: GoalReader
    private let lockInspector: LockInspector

    var onLog: ((String, String) -> Void)?
    var onNeedAccessibility: (() -> Void)?
    /// 与 AppModel 共享的持久化账本；在真正提交前写入 claim。
    var retryTracker: ResumeRetryTracker?
    /// 桌面端 bundle 路径；由 AppModel 启动时注入，避免后台线程访问 NSWorkspace。
    var desktopBundlePath: String?
    /// 桌面端发现结果缓存；GUI 兜底使用，避免在后台线程调用 NSWorkspace。
    var desktopApp: CodexRuntime.DesktopApp?
    private(set) var lastFailureReason: String?
    private var claimedForCurrentAttempt = false

    init(codexHome: String) {
        self.codexHome = codexHome
        self.reader = SQLiteReader(codexHome: codexHome)
        self.goals = GoalReader(codexHome: codexHome)
        self.lockInspector = LockInspector(codexHome: codexHome)
    }

    // MARK: - 写入权

    /// 只读判断目标线程当前由谁持有写锁。
    /// 本 App 已加载的线程优先按 `thread/loaded/list` 判断；其余用 lsof 查询锁文件
    /// 的打开进程，再用进程路径区分桌面端与其他 Agent。绝不尝试 flock 或删除锁。
    func probeWriterOwner(client: AppServerClient?, threadId: String) async -> WriterOwner {
        // 没有锁文件时一定没有 writer，省掉一次 RPC + lsof。
        let lockPath = codexHome + "/thread-writer-locks/" + threadId + ".lock"
        if !FileManager.default.fileExists(atPath: lockPath) { return .none }
        if let client, let loaded = await client.loadedThreads(), loaded.contains(threadId) {
            return .ours
        }
        let ownPID = client?.serverPID
        let desktopPath = desktopBundlePath
        let inspector = lockInspector
        let result = await Task.detached(priority: .utility) {
            inspector.inspect(threadId: threadId,
                              ownServerPID: ownPID,
                              desktopBundlePath: desktopPath)
        }.value
        return result.owner
    }

    // MARK: - Goal

    /// 只更新 Goal 状态，不 resume、不取写锁、不发送消息。
    /// 适用于桌面端/其他 Agent 持有对话时：当前所有者会在自己的运行时里续跑。
    func activateGoalOnly(client: AppServerClient?, threadId: String) async -> GoalActivationResult {
        guard let client else { return .failed("本地 app-server 未连接") }
        let before: GoalRecord?
        do {
            before = try goals.read(threadId: threadId)
        } catch {
            return .failed("无法读取 Goal 状态: \(error)")
        }
        guard let before else { return .failed("该对话没有 Goal") }
        if before.status == .active { return .alreadyActive }
        guard before.status == .usageLimited else {
            return .failed("Goal 状态为 \(before.status.rawValue)，不自动恢复")
        }
        do {
            let goal = try await client.activateGoal(threadId: threadId)
            let status = goal.status.lowercased()
            guard status == "active" else {
                return .failed("Goal 激活后状态为 \(goal.status)")
            }
            onLog?("已通过官方接口恢复线程 \(threadId) 的 Goal（状态 active），等待当前所有者续跑",
                   "Restored the Goal for thread \(threadId) to active via the official API; waiting for the current owner to continue")
            return .activated
        } catch {
            return .failed("Goal 激活失败: \(error)")
        }
    }

    /// 没有其他 writer 时的原生 Goal 恢复：
    /// resume → `thread/goal/set(active)`（此时线程已加载，会触发官方 continue_if_idle）
    /// → 等待 Goal continuation 产生新 turn。不会发送自定义 Prompt。
    func startNativeGoal(client: AppServerClient?,
                         threadId: String,
                         failedTurnId: String?) async -> NativeGoalStartResult {
        guard ThreadID.isValid(threadId) else { return .failed("无效的线程 ID") }
        guard let client else { return .failed("本地 app-server 未连接") }

        let goal: GoalRecord?
        do {
            goal = try goals.read(threadId: threadId)
        } catch {
            return .failed("无法读取 Goal 状态: \(error)")
        }
        guard let goal else { return .failed("该对话没有 Goal") }
        guard goal.status == .usageLimited || goal.status == .active else {
            return .failed("Goal 状态为 \(goal.status.rawValue)，不自动恢复")
        }

        // 需要一个「恢复前」的 turn 基线；否则可能把旧 turn 误判为新的 continuation。
        let baselineTurnId: String
        if let failedTurnId, !failedTurnId.isEmpty {
            baselineTurnId = failedTurnId
        } else {
            switch reader.latestTurnLookup(threadId: threadId) {
            case .found(let latest): baselineTurnId = latest.turnId
            case .none: baselineTurnId = ""
            case .unavailable:
                return .failed("无法读取最新 turn，暂不启动 Goal 恢复")
            }
        }

        do {
            // 先在未加载状态下把 usageLimited 置为 active（不取写锁）。
            // 这样随后 resume 的 idle lifecycle 就能看到可续跑的 Goal。
            if goal.status == .usageLimited {
                let activated = try await client.activateGoal(threadId: threadId)
                guard activated.status.lowercased() == "active" else {
                    return .failed("Goal 激活后状态为 \(activated.status)")
                }
            }
            _ = try await client.request("thread/resume", params: ["threadId": threadId], timeout: 60)
        } catch {
            switch classify(error) {
            case .activeWriter:
                return .deferred("写入锁已被其他进程持有")
            case .transport:
                return .failed("resume 结果未知（连接异常）: \(error)")
            case .auth:
                return .failed("Codex 登录/权限异常: \(error)")
            case .quota, .rpc, .unknown:
                return .failed("thread/resume 失败: \(error)")
            }
        }

        do {
            // resume 本身可能已经触发 continuation；先给一个很短的观察窗口。
            if let turn = await waitForNewTurn(client: client,
                                              threadId: threadId,
                                              after: baselineTurnId,
                                              timeout: 5) {
                return .started(turnId: turn.turnId,
                                detail: "resume 触发了官方 Goal continuation（\(turn.status)）")
            }
            // 尚未启动：线程已在本进程加载，再次 set active 会走
            // apply_external_goal_set → continue_if_idle。
            let activated = try await client.activateGoal(threadId: threadId)
            guard activated.status.lowercased() == "active" else {
                let released = await releaseThread(client: client, threadId: threadId,
                                                   reason: "Goal 激活后状态异常")
                return .failed("Goal 激活后状态为 \(activated.status)；\(released.detail)")
            }
            onLog?("已恢复线程 \(threadId) 的 Goal，等待官方 continuation 启动",
                   "Goal for thread \(threadId) is active; waiting for the official continuation to start")

            if let turn = await waitForNewTurn(client: client,
                                              threadId: threadId,
                                              after: baselineTurnId,
                                              timeout: 20) {
                if turn.status.lowercased() == "failed",
                   QuotaError.isUsageLimit(turn.errorJson ?? "") {
                    let released = await releaseThread(client: client, threadId: threadId,
                                                       reason: "Goal continuation 仍报额度不足")
                    return .failed("Goal continuation 仍报额度不足；\(released.detail)")
                }
                return .started(turnId: turn.turnId,
                                detail: "官方 Goal continuation 已启动（\(turn.status)）")
            }

            let released = await releaseThread(client: client, threadId: threadId,
                                               reason: "未观察到 Goal continuation")
            return .noTurn("Goal 已恢复为 active，但 20 秒内未启动 continuation；\(released.detail)")
        } catch {
            let released = await releaseThread(client: client, threadId: threadId,
                                               reason: "Goal continuation 启动失败")
            return .failed("Goal continuation 启动失败: \(error)；\(released.detail)")
        }
    }

    // MARK: - Prompt（普通对话）

    /// 发送用户自定义 Prompt。app-server 优先；只有明确未提交才考虑 GUI。
    /// 结果不确定时停止自动重试，绝不转 GUI 补发。
    func continueWithPrompt(client: AppServerClient?,
                            threadId: String,
                            failedTurnId: String?,
                            command: String,
                            fallbackToGUI: Bool) async -> ResumeOutcome {
        lastFailureReason = nil
        claimedForCurrentAttempt = false
        guard ThreadID.isValid(threadId) else {
            return finish(.init(kind: .needsHuman, turnId: nil, detail: "无效的线程 ID"))
        }
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return finish(.init(kind: .needsHuman, turnId: nil, detail: "指令为空，未发送"))
        }

        // 对话正在执行、或状态不可读时不碰它。
        switch reader.latestTurnLookup(threadId: threadId) {
        case .found(let latest) where Self.isActive(latest.status):
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "对话仍有正在执行的轮次"))
        case .unavailable:
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "无法读取对话状态，暂不发送"))
        case .found, .none:
            break
        }

        var appServerBlock: (kind: ResumeOutcome.Kind, detail: String)?

        if let client {
            var resumed = false
            do {
                _ = try await client.request("thread/resume", params: ["threadId": threadId], timeout: 60)
                resumed = true
            } catch {
                switch classify(error) {
                case .activeWriter:
                    appServerBlock = (.notSent, "app-server 报告目标对话写入锁被占用")
                case .transport:
                    appServerBlock = (.notSent, "app-server 连接异常: \(error)")
                case .auth:
                    return finish(.init(kind: .needsHuman, turnId: nil,
                                        detail: "Codex 登录/权限异常: \(error)"))
                case .quota, .rpc, .unknown:
                    appServerBlock = (.notSent, "thread/resume 失败: \(error)")
                }
            }

            if resumed {
                do {
                    if let tracker = retryTracker,
                       let failedTurnId, !failedTurnId.isEmpty {
                        tracker.recordAttempt(threadId: threadId, failedTurnId: failedTurnId)
                        claimedForCurrentAttempt = true
                    }
                    let result = try await client.requestDecoded("turn/start", params: [
                        "threadId": threadId,
                        "input": [["type": "text", "text": command]]
                    ], as: TurnStartResult.self, timeout: 60)
                    let status = result.turn.status.lowercased()
                    let errorText = result.turn.error?.message ?? result.turn.error?.codexErrorInfo
                    if status == "failed" || status == "interrupted" {
                        let released = await releaseThread(
                            client: client, threadId: threadId,
                            reason: "turn \(result.turn.id) \(status)"
                        )
                        return finish(.init(
                            kind: .deliveredTurnFailed,
                            turnId: result.turn.id,
                            detail: "消息已提交，但 turn \(result.turn.id) 状态为 \(status)" +
                                (errorText.map { ": \($0)" } ?? "") +
                                "；\(released.detail)"
                        ))
                    }
                    monitorTurnCompletion(client: client, threadId: threadId, turnId: result.turn.id)
                    return finish(.init(
                        kind: .confirmed,
                        turnId: result.turn.id,
                        detail: "turn/start 已确认（\(result.turn.status)）"
                    ))
                } catch {
                    let released = await releaseThread(
                        client: client, threadId: threadId,
                        reason: "turn/start 失败"
                    )
                    switch classify(error) {
                    case .activeWriter:
                        appServerBlock = (.notSent, "app-server 报告目标对话写入锁被占用；\(released.detail)")
                    case .quota:
                        return finish(.init(kind: .notSent, turnId: nil,
                                            detail: "app-server 仍报告额度不足；\(released.detail)"))
                    case .auth:
                        return finish(.init(kind: .needsHuman, turnId: nil,
                                            detail: "Codex 登录/权限异常: \(error)；\(released.detail)"))
                    case .transport:
                        return finish(.init(kind: .uncertain, turnId: nil,
                                            detail: "turn/start 结果未知（连接超时/断开），不会自动重发；\(released.detail): \(error)"))
                    case .rpc, .unknown:
                        return finish(.init(kind: .needsHuman, turnId: nil,
                                            detail: "turn/start 被拒绝: \(error)；\(released.detail)"))
                    }
                }
            }
        } else {
            appServerBlock = (.notSent, "本地 app-server 未连接")
        }

        // GUI 兜底：只在 app-server 明确未提交时使用。
        guard let block = appServerBlock else {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "app-server 未返回可用结果"))
        }
        guard fallbackToGUI else {
            return finish(.init(kind: block.kind, turnId: nil, detail: block.detail))
        }
        if ScreenLockMonitor.isSessionLocked() {
            return finish(.init(kind: .deferredLocked, turnId: nil,
                                detail: "屏幕已锁定，GUI 兜底延后"))
        }
        guard AppleScriptAutomation.hasAccessibilityPermission() else {
            onNeedAccessibility?()
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "辅助功能未授权，无法执行 GUI 兜底"))
        }
        // GUI 输入会由桌面端自己的 app-server 提交。只有桌面端（或当前无人）
        // 持有时才允许；其他 Agent 持锁时输入注定失败，且可能留下草稿。
        let guiOwner = await probeWriterOwner(client: client, threadId: threadId)
        guard guiOwner == .desktop || guiOwner == .none else {
            return finish(.init(kind: .needsHuman, turnId: nil,
                                detail: "GUI 兜底前复核写入权为 \(guiOwner)，拒绝输入"))
        }
        guard let desktopApp = desktopApp ?? CodexRuntime.discoverDesktopApp() else {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "未找到 ChatGPT/Codex 桌面 app"))
        }
        guard let title = uniqueTitle(threadId: threadId) else {
            return finish(.init(kind: .needsHuman, turnId: nil,
                                detail: "目标对话标题缺失或重名，拒绝 GUI 输入"))
        }
        switch reader.latestTurnLookup(threadId: threadId) {
        case .found(let latest) where Self.isActive(latest.status):
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "GUI 兜底前发现对话开始执行"))
        case .unavailable:
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "GUI 兜底前无法读取对话状态"))
        case .found, .none:
            break
        }

        let receipt = DeliveryReceipt(codexHome: codexHome)
        let baseline: DeliveryBaseline
        do {
            baseline = try receipt.capture(threadId: threadId)
        } catch {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "无法建立发送回执基线，拒绝盲发: \(error)"))
        }
        do {
            try await MainActor.run {
                try GUIContinuation.sendContinue(
                    threadId: threadId, command: command,
                    expectedTitle: title, desktopApp: desktopApp,
                    onWillInput: {
                        if let tracker = retryTracker,
                           let failedTurnId, !failedTurnId.isEmpty {
                            tracker.recordAttempt(threadId: threadId, failedTurnId: failedTurnId)
                            claimedForCurrentAttempt = true
                        }
                    }
                )
            }
            onLog?("已通过 GUI 兜底提交「\(command)」，等待本地回执确认",
                   "Submitted \"\(command)\" through GUI fallback; waiting for a local receipt")
        } catch let guiError as GUISendError {
            switch guiError {
            case .draft(let message):
                return finish(.init(kind: .deferredDraft, turnId: nil,
                                    detail: "GUI 拒绝输入：\(message)"))
            case .preflight(let message):
                return finish(.init(kind: .notSent, turnId: nil,
                                    detail: "GUI 预检失败：\(message)"))
            case .inputUncertain(let message):
                // 已输入但状态不明：先尝试清掉本次输入留下的纯残留，再停止重试。
                let cleanup = await cleanupOwnedDraft(threadId: threadId, command: command,
                                                      expectedTitle: title, desktopApp: desktopApp)
                return finish(.init(kind: .uncertain, turnId: nil,
                                    detail: "GUI 输入后状态未知：\(message)；\(cleanup)"))
            }
        } catch {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "GUI 发送失败: \(error)"))
        }

        for _ in 0..<30 {
            if let received = try? receipt.received(threadId: threadId, command: command, after: baseline),
               received {
                let turnId = reader.latestTurn(threadId: threadId)?.turnId
                return finish(.init(kind: .confirmed, turnId: turnId,
                                    detail: "GUI 发送回执已确认"))
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let cleanup = await cleanupOwnedDraft(threadId: threadId, command: command,
                                              expectedTitle: title, desktopApp: desktopApp)
        return finish(.init(kind: .uncertain, turnId: nil,
                            detail: "GUI 发送后 15 秒内未确认回执，已停止自动重试；\(cleanup)"))
    }

    private func cleanupOwnedDraft(threadId: String,
                                   command: String,
                                   expectedTitle: String,
                                   desktopApp: CodexRuntime.DesktopApp) async -> String {
        await MainActor.run {
            switch GUIContinuation.cleanupOwnedDraft(
                threadId: threadId, command: command,
                expectedTitle: expectedTitle, desktopApp: desktopApp
            ) {
            case .cleared:
                return "已清除本次输入留下的残留文本"
            case .alreadyClean:
                return "输入框为空"
            case .userContentPresent:
                return "输入框内容已被修改，未触碰"
            case .notAttempted(let reason):
                return "未清理输入框（\(reason)）"
            }
        }
    }

    /// 兼容旧调用：只发送 Prompt，不处理 Goal。
    /// 新代码应使用 `continueWithPrompt` 或 `startNativeGoal`。
    func continueThread(client: AppServerClient?,
                        threadId: String,
                        failedTurnId: String?,
                        command: String,
                        fallbackToGUI: Bool) async -> ResumeOutcome {
        await continueWithPrompt(client: client, threadId: threadId,
                                 failedTurnId: failedTurnId, command: command,
                                 fallbackToGUI: fallbackToGUI)
    }

    // MARK: - 新 turn 观察

    /// 等待目标线程出现 failedTurnId 之外的新 turn。
    /// 先查 RPC `thread/turns/list`，再退回只读本地库。
    func waitForNewTurn(client: AppServerClient,
                        threadId: String,
                        after failedTurnId: String?,
                        timeout: TimeInterval) async -> TurnSnapshot? {
        let started = Date()
        let deadline = started.addingTimeInterval(timeout)
        while Date() < deadline {
            let turns = await latestTurns(client: client, threadId: threadId, limit: 5)
            if let newest = turns.first(where: { $0.turnId != failedTurnId }) {
                return newest
            }
            if let snapshot = reader.latestTurn(threadId: threadId),
               snapshot.turnId != failedTurnId {
                return snapshot
            }
            let interval: UInt64 = Date().timeIntervalSince(started) < 5
                ? 500_000_000 : 1_000_000_000
            try? await Task.sleep(nanoseconds: interval)
        }
        return nil
    }

    /// 最近 turn 列表（RPC 优先），用于观察不加载线程。
    private func latestTurns(client: AppServerClient,
                             threadId: String,
                             limit: Int) async -> [TurnSnapshot] {
        guard let dict = try? await client.request(
            "thread/turns/list",
            params: ["threadId": threadId, "limit": limit, "sortDirection": "desc"],
            timeout: 10
        ), let data = dict["data"] as? [[String: Any]] else { return [] }
        return data.compactMap { item in
            guard let id = item["id"] as? String,
                  let status = item["status"] as? String else { return nil }
            let errorJson: String?
            if let error = item["error"] as? [String: Any],
               let encoded = try? JSONSerialization.data(withJSONObject: error) {
                errorJson = String(data: encoded, encoding: .utf8)
            } else {
                errorJson = nil
            }
            return TurnSnapshot(threadId: threadId, turnId: id, status: status, errorJson: errorJson)
        }
    }

    // MARK: - 辅助

    private enum FailureClass {
        case activeWriter
        case quota
        case auth
        case transport
        case rpc
        case unknown
    }

    private func classify(_ error: Error) -> FailureClass {
        if let rpc = error as? JSONRPCError {
            let message = rpc.message.lowercased()
            if message.contains("active writer") || message.contains("write lock") ||
                message.contains("locked by") || message.contains("正在写入") {
                return .activeWriter
            }
            if message.contains("usage limit") || message.contains("rate limit") ||
                message.contains("ratelimit") || message.contains("usage_limit") {
                return .quota
            }
            if message.contains("authentication") || message.contains("unauthorized") ||
                message.contains("login") || message.contains("not logged in") {
                return .auth
            }
            return .rpc
        }
        if error is AppServerClient.ClientError { return .transport }
        if error is StdioTransport.TransportError { return .transport }
        return .transport
    }

    private func finish(_ outcome: ResumeOutcome) -> ResumeOutcome {
        var outcome = outcome
        outcome.claimed = claimedForCurrentAttempt
        if outcome.kind != .confirmed {
            lastFailureReason = outcome.detail
            onLog?("继续未完成：\(outcome.detail)", "Continue not completed: \(outcome.detail)")
        }
        return outcome
    }

    private func uniqueTitle(threadId: String) -> String? {
        let all = reader.allThreads()
        guard let target = all.first(where: { $0.threadId == threadId }) else { return nil }
        let normalized = ChatTitleIdentity.normalized(target.title)
        guard !normalized.isEmpty else { return nil }
        let collisions = all.filter {
            ChatTitleIdentity.normalized($0.title) == normalized
        }
        guard collisions.count == 1 else { return nil }
        return target.title
    }

    private static func isActive(_ status: String) -> Bool {
        RecoveryPolicy.isActive(status)
    }

    /// 后台监控 turn 完成，结束后主动 unsubscribe。
    /// 本 App 的 app-server 以 `thread_unload_delay_secs=0` 启动，因此线程在空闲后
    /// 会立即卸载并释放 `thread-writer-locks`，桌面端随后可以继续打开原对话。
    func monitorTurnCompletion(client: AppServerClient, threadId: String, turnId: String) {
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.waitTurnCompletion(
                client: client, threadId: threadId, turnId: turnId
            )
            let statusText: String
            switch outcome {
            case .terminal(let status): statusText = status
            case .unconfirmed(let reason): statusText = "未确认（\(reason)）"
            case .timeout: statusText = "6 小时仍未确认"
            }
            let released = await self.releaseThread(
                client: client, threadId: threadId,
                reason: "turn \(turnId) \(statusText)"
            )
            self.onLog?(
                "线程 \(threadId) 的 turn \(turnId) 已结束（\(statusText)）；\(released.detail)",
                "Turn \(turnId) on thread \(threadId) ended (\(statusText)); \(released.detail)"
            )
        }
    }

    enum TurnWaitOutcome {
        case terminal(String)
        case unconfirmed(String)
        case timeout
    }

    /// 以 RPC 的 `thread/turns/list` 为主、只读本地 `thread_turns` 为兜底，
    /// 判断线程是否真正空闲。Goal 会在 turn 完成后的 `on_thread_idle` 中自动
    /// 启动下一轮；因此不能在本 turn 一结束就 unsubscribe，而是要求“最新 turn
    /// 连续空闲 settleSeconds 秒”后才释放，给 Goal 续跑留出启动窗口。
    private func waitTurnCompletion(client: AppServerClient,
                                    threadId: String,
                                    turnId: String) async -> TurnWaitOutcome {
        let started = Date()
        let deadline = started.addingTimeInterval(6 * 3600)
        let settleSeconds: TimeInterval = 8
        var idleSince: Date?
        var notFoundSince: Date?
        while Date() < deadline {
            if !client.isConnected {
                return .unconfirmed("写通道已断开，app-server 进程已退出")
            }

            var latest: (id: String, status: String)?
            if let dict = try? await client.request(
                "thread/turns/list",
                params: ["threadId": threadId, "limit": 5, "sortDirection": "desc"],
                timeout: 15
            ), let data = dict["data"] as? [[String: Any]],
               let first = data.first,
               let id = first["id"] as? String,
               let status = first["status"] as? String {
                latest = (id, status)
            }
            if latest == nil, let snapshot = reader.latestTurn(threadId: threadId) {
                latest = (snapshot.turnId, snapshot.status)
            }

            if let latest {
                notFoundSince = nil
                if Self.isActive(latest.status) {
                    idleSince = nil
                } else if let since = idleSince {
                    if Date().timeIntervalSince(since) >= settleSeconds {
                        let note = latest.id == turnId
                            ? "\(latest.status)，线程空闲 \(Int(settleSeconds)) 秒"
                            : "\(latest.status)，线程在 \(latest.id) 后空闲 \(Int(settleSeconds)) 秒"
                        return .terminal(note)
                    }
                } else {
                    idleSince = Date()
                }
            } else if let since = notFoundSince {
                if Date().timeIntervalSince(since) >= 300 {
                    return .unconfirmed("turn 未出现在列表或本地历史中")
                }
            } else {
                notFoundSince = Date()
            }

            let interval: UInt64 = Date().timeIntervalSince(started) < 300
                ? 2_000_000_000 : 10_000_000_000
            try? await Task.sleep(nanoseconds: interval)
        }
        return .timeout
    }

    struct ThreadRelease {
        let detail: String
        let verified: Bool
    }

    /// resume 成功后必须调用。unsubscribe 只会解除订阅，真正的卸载由 app-server
    /// 在空闲时完成；这里等待 loaded/list 确认，避免日志虚报“已释放”。
    func releaseThread(client: AppServerClient,
                       threadId: String,
                       reason: String,
                       unloadTimeout: TimeInterval = 5) async -> ThreadRelease {
        guard client.isConnected else {
            let detail = "写通道已断开，app-server 进程退出后由内核释放写锁"
            onLog?("线程 \(threadId) 释放：\(detail)（\(reason)）",
                   "Thread \(threadId) release: \(detail) (\(reason))")
            return ThreadRelease(detail: detail, verified: false)
        }
        do {
            let result = try await client.request(
                "thread/unsubscribe", params: ["threadId": threadId], timeout: 10
            )
            let status = result["status"] as? String ?? "未知"
            let unloaded = await Self.waitForThreadUnload(
                client: client, threadId: threadId, timeout: unloadTimeout
            )
            let detail = unloaded
                ? "app-server 已卸载线程并释放写锁（unsubscribe=\(status)）"
                : "unsubscribe=\(status)，但线程卸载尚未确认（可能有其他 turn 正在执行）"
            onLog?("线程 \(threadId) 释放：\(detail)（\(reason)）",
                   "Thread \(threadId) release: \(detail) (\(reason)")
            return ThreadRelease(detail: detail, verified: unloaded)
        } catch {
            let detail = "unsubscribe 失败，写锁可能仍由本 App 的 app-server 持有: \(error)"
            onLog?("线程 \(threadId) 释放失败：\(detail)（\(reason)）",
                   "Thread \(threadId) release failed: \(detail) (\(reason)")
            return ThreadRelease(detail: detail, verified: false)
        }
    }

    private static func waitForThreadUnload(client: AppServerClient,
                                            threadId: String,
                                            timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let loaded = await client.loadedThreads(), !loaded.contains(threadId) {
                return true
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }
}
