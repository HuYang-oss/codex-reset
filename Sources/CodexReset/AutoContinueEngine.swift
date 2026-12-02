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

    var didSubmit: Bool { kind == .confirmed || kind == .deliveredTurnFailed }
}

/// GUI 自动化回退（最后手段）：深链打开目标对话，验证窗口标题，
/// 再通过辅助功能点击输入框、粘贴指令并回车。成功与否由本地回执确认。
struct AppleScriptAutomation {
    static func sendContinue(threadId: String,
                             command: String,
                             expectedTitle: String,
                             desktopApp: CodexRuntime.DesktopApp) throws {
        guard ThreadID.isValid(threadId),
              let scheme = desktopApp.urlScheme,
              let url = URL(string: "\(scheme)://threads/\(threadId)") else {
            throw JSONRPCError(code: -1, message: "无效的线程 ID 或 deep link", data: nil)
        }
        guard !ScreenLockMonitor.isSessionLocked() else {
            throw JSONRPCError(code: -1, message: "屏幕已锁定，未执行 GUI 输入", data: nil)
        }
        guard hasAccessibilityPermission() else {
            throw JSONRPCError(code: -1, message: "辅助功能未授权", data: nil)
        }
        guard !expectedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw JSONRPCError(code: -1, message: "目标对话标题为空", data: nil)
        }
        guard NSWorkspace.shared.open(url) else {
            throw JSONRPCError(code: -1, message: "无法打开目标对话", data: nil)
        }
        Thread.sleep(forTimeInterval: 3.0)

        // 剪贴板只在本事务内使用，结束后恢复用户原内容。
        let pasteboard = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = pasteboard.pasteboardItems?.map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            }
        } ?? []
        defer {
            pasteboard.clearContents()
            let items = savedItems.map { contents -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in contents { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
        pasteboard.clearContents()
        pasteboard.setString(command, forType: .string)

        // 指令走剪贴板；标题走 argv，二者都不拼接进 AppleScript 源码。
        // 在输入前再次校验前台窗口标题，避免用户切走后把指令发到别的对话。
        let normalizedTitle = ChatTitleIdentity.normalized(expectedTitle)
        let script = """
        on run argv
            set expectedTitle to item 1 of argv
            tell application id "\(desktopApp.bundleIdentifier)" to activate
            delay 2.0
            tell application "System Events"
                tell process "\(desktopApp.processName)"
                    set frontmost to true
                    delay 0.3
                    set currentTitle to name of front window
                    if currentTitle does not contain expectedTitle then error "目标对话标题不匹配，已取消输入"
                    try
                        set win to front window
                        set p to position of win
                        set s to size of win
                        set cx to (item 1 of p) + (item 1 of s) / 2
                        set cy to (item 2 of p) + (item 2 of s) - 55
                        click at {cx, cy}
                    end try
                end tell
                delay 0.6
                keystroke "v" using command down
                delay 0.5
                key code 36 using command down
            end tell
        end run
        """
        try runAppleScript(script, arguments: [normalizedTitle])
    }

    static func activateApp(bundleIdentifier: String) throws {
        try runAppleScript(#"tell application id "\#(bundleIdentifier)" to activate"#)
    }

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
    private(set) var lastFailureReason: String?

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
        guard ThreadID.isValid(threadId) else {
            return finish(.init(kind: .needsHuman, turnId: nil,
                                detail: "无效的线程 ID", goal: .notNeeded))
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

        // 2) 对话正在执行时不碰它。
        if let latest = reader.latestTurn(threadId: threadId), Self.isActive(latest.status) {
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "对话仍有正在执行的轮次", goal: .notNeeded))
        }

        var goalOutcome: GoalOutcome = .notNeeded
        var appServerBlock: (kind: ResumeOutcome.Kind, detail: String)?

        // 3) 官方 app-server 通道。
        if let client {
            if needsGoalActivation {
                do {
                    let activated = try await client.activateGoal(threadId: threadId)
                    goalOutcome = activated.status.lowercased() == "active"
                        ? .activated
                        : .failed("Goal 激活后状态为 \(activated.status)")
                } catch {
                    goalOutcome = .failed("Goal 激活失败: \(error)")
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
                        return finish(.init(
                            kind: .deliveredTurnFailed,
                            turnId: result.turn.id,
                            detail: "消息已提交，但 turn \(result.turn.id) 状态为 \(status)" +
                                (errorText.map { ": \($0)" } ?? ""),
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
                    switch classify(error) {
                    case .activeWriter:
                        appServerBlock = (.notSent, "app-server 报告目标对话写入锁被占用")
                    case .quota:
                        return finish(.init(kind: .notSent, turnId: nil,
                                            detail: "app-server 仍报告额度不足", goal: goalOutcome))
                    case .auth:
                        return finish(.init(kind: .needsHuman, turnId: nil,
                                            detail: "Codex 登录/权限异常: \(error)", goal: goalOutcome))
                    case .transport:
                        return finish(.init(kind: .uncertain, turnId: nil,
                                            detail: "turn/start 结果未知（连接超时/断开），不会自动重发: \(error)",
                                            goal: goalOutcome))
                    case .rpc, .unknown:
                        return finish(.init(kind: .needsHuman, turnId: nil,
                                            detail: "turn/start 被拒绝: \(error)", goal: goalOutcome))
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
        if let latest = reader.latestTurn(threadId: threadId), Self.isActive(latest.status) {
            return finish(.init(kind: .deferredBusy, turnId: nil,
                                detail: "GUI 兜底前发现对话开始执行", goal: goalOutcome))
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
            try AppleScriptAutomation.sendContinue(
                threadId: threadId, command: command,
                expectedTitle: title, desktopApp: desktopApp
            )
            onLog?("已通过 GUI 兜底发送「\(command)」，等待本地回执确认",
                   "Sent \"\(command)\" through GUI fallback; waiting for a local receipt")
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

    /// 后台监控 turn 完成，结束后释放线程写锁，避免桌面端无法打开对话。
    private func monitorTurnCompletion(client: AppServerClient, threadId: String, turnId: String) {
        Task { [weak self] in
            await Self.waitTurnCompletion(client: client, threadId: threadId, turnId: turnId)
            _ = try? await client.request("thread/unsubscribe", params: ["threadId": threadId])
            self?.onLog?("线程 \(threadId) 的 turn 已结束，已释放线程",
                         "Turn ended for thread \(threadId); thread released")
        }
    }

    private static func waitTurnCompletion(client: AppServerClient, threadId: String, turnId: String) async {
        let deadline = Date().addingTimeInterval(6 * 3600)
        while Date() < deadline {
            do {
                let dict = try await client.request("thread/turns/list", params: ["threadId": threadId])
                if let data = dict["data"] as? [[String: Any]],
                   let turn = data.first(where: { ($0["id"] as? String) == turnId }),
                   let status = turn["status"] as? String,
                   status != "inProgress", status != "queued", status != "pending" {
                    return
                }
            } catch {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
        }
    }
}
