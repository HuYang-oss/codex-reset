import Foundation
import AppKit
import ApplicationServices

/// Goal 处理结果。
enum GoalOutcome: Equatable {
    case notNeeded
    case activated
    case failed(String)
}

/// 一次恢复事务的结果。只有 confirmed / deliveredTurnFailed 表示消息确实已提交。
struct ResumeOutcome: Equatable {
    enum Kind: Equatable {
        case confirmed
        case deliveredTurnFailed
        case notSent
        case deferredLocked
        case deferredBusy
        case uncertain
        case needsHuman
    }

    let kind: Kind
    let turnId: String?
    let detail: String
    let goal: GoalOutcome
    /// 是否已在真正提交前把 claim 写入持久化账本（用于崩溃后核对）。
    var claimed: Bool = false

    var didSubmit: Bool { kind == .confirmed || kind == .deliveredTurnFailed }
}

/// 辅助功能权限检测、系统设置跳转与通知脚本。
/// 实际 GUI 输入在 `GUIContinuation` 中完成（会先拒绝非空草稿）。
struct AppleScriptAutomation {
    /// 检测辅助功能权限
    static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    /// 打开「系统设置 → 隐私与安全性 → 辅助功能」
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

/// 自动继续引擎：
/// - 优先用本 App 独占的 stdio app-server（thread/goal/set + thread/resume + turn/start）
/// - 只有 app-server 明确「未提交」且目标对话空闲、未锁屏、辅助功能已授权时才走 GUI
/// - app-server 结果不确定时立即停止，绝不转 GUI 补发
final class AutoContinueEngine {
    let codexHome: String
    private let reader: SQLiteReader
    private let goals: GoalReader

    var onLog: ((String, String) -> Void)?
    var onNeedAccessibility: (() -> Void)?
    /// 与 AppModel 共享的持久化账本；在真正提交前写入 claim。
    var retryTracker: ResumeRetryTracker?
    private(set) var lastFailureReason: String?
    private var claimedForCurrentAttempt = false

    init(codexHome: String) {
        self.codexHome = codexHome
        self.reader = SQLiteReader(codexHome: codexHome)
        self.goals = GoalReader(codexHome: codexHome)
    }

    func continueThread(client: AppServerClient?,
                        threadId: String,
                        failedTurnId: String?,
                        command: String,
                        fallbackToGUI: Bool) async -> ResumeOutcome {
        lastFailureReason = nil
        claimedForCurrentAttempt = false
        guard ThreadID.isValid(threadId) else {
            return finish(.init(kind: .needsHuman, turnId: nil,
                                detail: "无效的线程 ID", goal: .notNeeded))
        }
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return finish(.init(kind: .needsHuman, turnId: nil,
                                detail: "指令为空，未发送", goal: .notNeeded))
        }

        // 1) Goal 状态：只自动恢复 usage_limited。
        let goalRecord: GoalRecord?
        do {
            goalRecord = try goals.read(threadId: threadId)
        } catch {
            return finish(.init(kind: .needsHuman, turnId: nil,
                                detail: "无法读取 Goal 状态，已停止自动恢复: \(error)",
                                goal: .notNeeded))
        }
        var needsGoalActivation = false
        if let goalRecord {
            switch goalRecord.status {
            case .usageLimited:
                needsGoalActivation = true
            case .active:
                break
            case .paused, .blocked, .budgetLimited, .complete:
                return finish(.init(kind: .needsHuman, turnId: nil,
                                    detail: "Goal 状态为 \(goalRecord.status.rawValue)，不自动恢复",
                                    goal: .notNeeded))
            }
        }

        // 2) 对话正在执行、或状态不可读时不碰它。
        switch reader.latestTurnLookup(threadId: threadId) {
        case .found(let latest) where Self.isActive(latest.status):
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "对话仍有正在执行的轮次", goal: .notNeeded))
        case .unavailable:
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "无法读取对话状态，暂不发送", goal: .notNeeded))
        case .found, .none:
            break
        }

        var goalOutcome: GoalOutcome = .notNeeded
        var appServerBlock: (kind: ResumeOutcome.Kind, detail: String)?

        // 3) 官方 app-server 通道。
        if let client {
            if needsGoalActivation {
                do {
                    let activated = try await client.activateGoal(threadId: threadId)
                    guard activated.status.lowercased() == "active" else {
                        goalOutcome = .failed("Goal 激活后状态为 \(activated.status)")
                        return finish(.init(
                            kind: .needsHuman, turnId: nil,
                            detail: "Goal 激活后状态为 \(activated.status)，未发送继续指令",
                            goal: goalOutcome
                        ))
                    }
                    goalOutcome = .activated
                } catch {
                    goalOutcome = .failed("Goal 激活失败: \(error)")
                    // Goal 仍是 usage_limited 时发送普通消息，可能只产生一次
                    // 不计入 Goal 的失败 turn，造成误发；与 GUI 兜底保持一致，直接停止。
                    return finish(.init(
                        kind: .needsHuman, turnId: nil,
                        detail: "Goal 激活失败，未发送继续指令: \(error)",
                        goal: goalOutcome
                    ))
                }
            }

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
                                        detail: "Codex 登录/权限异常: \(error)", goal: goalOutcome))
                case .quota, .rpc, .unknown:
                    appServerBlock = (.notSent, "thread/resume 失败: \(error)")
                }
            }

            if resumed {
                do {
                    // 提交前持久化 claim：即使进程此刻崩溃，重启后也会先核对再决定是否重发。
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
                        let finalGoal = await refreshGoal(
                            client: client, threadId: threadId,
                            needed: needsGoalActivation, current: goalOutcome
                        )
                        let released = await releaseThread(
                            client: client, threadId: threadId,
                            reason: "turn \(result.turn.id) \(status)"
                        )
                        return finish(.init(
                            kind: .deliveredTurnFailed,
                            turnId: result.turn.id,
                            detail: "消息已提交，但 turn \(result.turn.id) 状态为 \(status)" +
                                (errorText.map { ": \($0)" } ?? "") +
                                "；\(released.detail)",
                            goal: finalGoal
                        ))
                    }
                    let finalGoal = await refreshGoal(
                        client: client, threadId: threadId,
                        needed: needsGoalActivation, current: goalOutcome
                    )
                    monitorTurnCompletion(client: client, threadId: threadId, turnId: result.turn.id)
                    return finish(.init(
                        kind: .confirmed,
                        turnId: result.turn.id,
                        detail: "turn/start 已确认（\(result.turn.status)）",
                        goal: finalGoal
                    ))
                } catch {
                    // resume 已成功，无论 turn/start 是否提交都要 unsubscribe。
                    // 若 turn 仍在运行，app-server 会等它空闲后再卸载，不会中断。
                    let released = await releaseThread(
                        client: client, threadId: threadId,
                        reason: "turn/start 失败"
                    )
                    switch classify(error) {
                    case .activeWriter:
                        appServerBlock = (.notSent, "app-server 报告目标对话写入锁被占用；\(released.detail)")
                    case .quota:
                        return finish(.init(kind: .notSent, turnId: nil,
                                            detail: "app-server 仍报告额度不足；\(released.detail)",
                                            goal: goalOutcome))
                    case .auth:
                        return finish(.init(kind: .needsHuman, turnId: nil,
                                            detail: "Codex 登录/权限异常: \(error)；\(released.detail)",
                                            goal: goalOutcome))
                    case .transport:
                        return finish(.init(kind: .uncertain, turnId: nil,
                                            detail: "turn/start 结果未知（连接超时/断开），不会自动重发；\(released.detail): \(error)",
                                            goal: goalOutcome))
                    case .rpc, .unknown:
                        return finish(.init(kind: .needsHuman, turnId: nil,
                                            detail: "turn/start 被拒绝: \(error)；\(released.detail)",
                                            goal: goalOutcome))
                    }
                }
            }
        } else {
            appServerBlock = (.notSent, "本地 app-server 未连接")
        }

        // 4) GUI 兜底：只在 app-server 明确未提交时使用。
        guard let block = appServerBlock else {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "app-server 未返回可用结果", goal: goalOutcome))
        }
        guard fallbackToGUI else {
            return finish(.init(kind: block.kind, turnId: nil,
                                detail: block.detail, goal: goalOutcome))
        }
        if needsGoalActivation, goalOutcome != .activated {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "Goal 需要本地协议激活，当前不可用；未发送 GUI 消息",
                                goal: goalOutcome))
        }
        if case .failed(let reason) = goalOutcome {
            return finish(.init(kind: .needsHuman, turnId: nil,
                                detail: "Goal 恢复失败，未发送 GUI 消息: \(reason)",
                                goal: goalOutcome))
        }
        if ScreenLockMonitor.isSessionLocked() {
            return finish(.init(kind: .deferredLocked, turnId: nil,
                                detail: "屏幕已锁定，GUI 兜底延后", goal: goalOutcome))
        }
        guard AppleScriptAutomation.hasAccessibilityPermission() else {
            onNeedAccessibility?()
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "辅助功能未授权，无法执行 GUI 兜底", goal: goalOutcome))
        }
        guard let desktopApp = CodexRuntime.discoverDesktopApp() else {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "未找到 ChatGPT/Codex 桌面 app", goal: goalOutcome))
        }
        guard let title = uniqueTitle(threadId: threadId) else {
            return finish(.init(kind: .needsHuman, turnId: nil,
                                detail: "目标对话标题缺失或重名，拒绝 GUI 输入", goal: goalOutcome))
        }
        switch reader.latestTurnLookup(threadId: threadId) {
        case .found(let latest) where Self.isActive(latest.status):
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "GUI 兜底前发现对话开始执行", goal: goalOutcome))
        case .unavailable:
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "GUI 兜底前无法读取对话状态", goal: goalOutcome))
        case .found, .none:
            break
        }

        let receipt = DeliveryReceipt(codexHome: codexHome)
        let baseline: DeliveryBaseline
        do {
            baseline = try receipt.capture(threadId: threadId)
        } catch {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "无法建立发送回执基线，拒绝盲发: \(error)", goal: goalOutcome))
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
                return finish(.init(kind: .needsHuman, turnId: nil,
                                    detail: "GUI 拒绝输入：\(message)", goal: goalOutcome))
            case .preflight(let message):
                return finish(.init(kind: .notSent, turnId: nil,
                                    detail: "GUI 预检失败：\(message)", goal: goalOutcome))
            case .inputUncertain(let message):
                return finish(.init(kind: .uncertain, turnId: nil,
                                    detail: "GUI 输入后状态未知：\(message)", goal: goalOutcome))
            }
        } catch {
            return finish(.init(kind: .notSent, turnId: nil,
                                detail: "GUI 发送失败: \(error)", goal: goalOutcome))
        }

        for _ in 0..<30 {
            if let received = try? receipt.received(threadId: threadId, command: command, after: baseline),
               received {
                let turnId = reader.latestTurn(threadId: threadId)?.turnId
                let finalGoal = await refreshGoal(
                    client: client, threadId: threadId,
                    needed: needsGoalActivation, current: goalOutcome
                )
                return finish(.init(kind: .confirmed, turnId: turnId,
                                    detail: "GUI 发送回执已确认", goal: finalGoal))
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return finish(.init(kind: .uncertain, turnId: nil,
                            detail: "GUI 发送后 15 秒内未确认回执，已停止自动重试",
                            goal: goalOutcome))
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

    private func refreshGoal(client: AppServerClient?,
                             threadId: String,
                             needed: Bool,
                             current: GoalOutcome) async -> GoalOutcome {
        guard needed else { return current }
        if let client {
            do {
                if let goal = try await client.goal(threadId: threadId) {
                    return goal.status.lowercased() == "active"
                        ? .activated
                        : .failed("Goal 状态为 \(goal.status)")
                }
            } catch { }
        }
        do {
            if let record = try goals.read(threadId: threadId) {
                return record.status == .active
                    ? .activated
                    : .failed("Goal 状态为 \(record.status.rawValue)")
            }
        } catch { }
        return current
    }

    private static func isActive(_ status: String) -> Bool {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "inprogress", "in_progress", "running", "queued", "pending":
            return true
        default:
            return false
        }
    }

    /// 后台监控 turn 完成，结束后主动 unsubscribe。
    /// 本 App 的 app-server 以 `thread_unload_delay_secs=0` 启动，因此线程在空闲后
    /// 会立即卸载并释放 `thread-writer-locks`，桌面端随后可以继续打开原对话。
    private func monitorTurnCompletion(client: AppServerClient, threadId: String, turnId: String) {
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

    private enum TurnWaitOutcome {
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
                    // 目标 turn 或 Goal 启动的后续 turn 仍在运行。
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

            // 前 5 分钟用 2 秒间隔，尽快在短 turn 结束后释放锁；
            // 长时间运行的 turn 退避到 10 秒，避免无谓轮询。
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
                   "Thread \(threadId) release: \(detail) (\(reason))")
            return ThreadRelease(detail: detail, verified: unloaded)
        } catch {
            let detail = "unsubscribe 失败，写锁可能仍由本 App 的 app-server 持有: \(error)"
            onLog?("线程 \(threadId) 释放失败：\(detail)（\(reason)）",
                   "Thread \(threadId) release failed: \(detail) (\(reason))")
            return ThreadRelease(detail: detail, verified: false)
        }
    }

    private static func waitForThreadUnload(client: AppServerClient,
                                            threadId: String,
                                            timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let result = try? await client.request(
                "thread/loaded/list", params: [:], timeout: 5
            ), let data = result["data"] as? [String] {
                if !data.contains(threadId) { return true }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }
}
