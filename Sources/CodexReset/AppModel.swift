import Foundation
import AppKit

/// 一条日志：同时保存中英文，展示时按当前语言渲染（切换语言后旧日志也会跟随切换）
struct LogEntry {
    let time: String
    let zh: String
    let en: String
    /// 按当前语言取展示文案
    var display: String { L(zh, en) }
}

/// 全局应用状态与编排：连接 app-server → 轮询用量 → 定位暂停线程 → 到点自动继续
@MainActor
final class AppModel: ObservableObject {
    @Published var connectionMode: String = "connecting"
    @Published var rateLimits: AccountRateLimits?
    @Published var lastError: String?
    /// 所有因用量暂停的对话（最新在前）
    @Published var pausedThreads: [PausedThread] = []
    /// 所有对话（含未暂停），可按项目勾选任意对话参与自动继续
    @Published var allThreads: [PausedThread] = []
    /// 勾选、需要在恢复后自动继续的对话
    @Published var selectedThreadIds: Set<String> = [] {
        didSet {
            UserDefaults.standard.set(Array(selectedThreadIds), forKey: "selectedThreadIds")
            updateIdleSleepPrevention()
        }
    }
    /// 仅在 CodexReset 界面中隐藏的对话；不删除 Codex 本地记录，可随时恢复。
    @Published var ignoredThreadIds: Set<String> = [] {
        didSet { UserDefaults.standard.set(Array(ignoredThreadIds), forKey: "ignoredThreadIds") }
    }
    /// 等待二次确认的删除目标。
    @Published var pendingDeletion: PausedThread?
    /// 删除失败/被拒绝时展示给用户的说明。
    @Published var deletionError: String?
    @Published private(set) var isDeleting = false
    @Published var logLines: [LogEntry] = []
    @Published var logArchiveError: String?
    @Published var autoContinue: Bool {
        didSet {
            UserDefaults.standard.set(autoContinue, forKey: "autoContinue")
            updateIdleSleepPrevention()
        }
    }
    /// Optional, scoped idle-sleep protection. Off until the user opts in.
    @Published var keepAwakeForSelectedTasks: Bool {
        didSet {
            UserDefaults.standard.set(keepAwakeForSelectedTasks, forKey: "keepAwakeForSelectedTasks")
            updateIdleSleepPrevention()
        }
    }
    @Published private(set) var idleSleepPreventionActive = false
    @Published var continueCommand: String {
        didSet { UserDefaults.standard.set(continueCommand, forKey: "continueCommand") }
    }
    @Published var isWorking = false {
        didSet { updateIdleSleepPrevention() }
    }
    @Published private(set) var isAutomating = false
    @Published private(set) var lastBatchWasAutomatic = true
    /// 语言设置：system / zh / en（切换后写回 UserDefaults 并通过 objectWillChange 触发界面刷新）
    @Published var language: String {
        didSet {
            UserDefaults.standard.set(language, forKey: "language")
            // 默认指令跟随语言：仅当指令仍为内置默认值（继续/Continue）时自动同步切换，用户自定义指令不受影响
            if continueCommand == "继续" || continueCommand == "Continue" {
                continueCommand = L("继续", "Continue")
            }
        }
    }
    /// 本 App 是否已获得辅助功能授权（GUI 兜底通道所需；无参检测不弹窗）
    @Published var accessibilityAuthorized: Bool = false
    /// 5 小时窗口时间线（每次用量重置记录一个点）
    @Published var resetHistory: [UsageResetEvent] = []
    /// Goal 状态映射（只存状态，不保存 objective 文本）
    @Published private(set) var goalStatuses: [String: GoalStatus] = [:]
    @Published private(set) var goalReadError: String?

    let codexHome: String
    let manager: AppServerManager
    private let reader: SQLiteReader
    private let goalReader: GoalReader
    private let engine: AutoContinueEngine
    private let idleSleepManager = IdleSleepManager()
    private let handledFailures = HandledFailures()
    private let resumeRetries = ResumeRetryTracker()
    let activityLogStore = ActivityLogStore()
    private var client: AppServerClient?
    private var timer: Timer?
    private var reconnectTimer: Timer?
    /// 记录上一次是否处于「已到上限」状态，用于恢复检测
    private var wasLimited = false
    private var autoContinueRunning = false
    private var automationGeneration = 0

    // 断线重连状态：只针对本地 app-server，不影响 Codex 桌面 app 或其他 Agent。
    private var isConnecting = false
    private var isShuttingDown = false
    private var reconnectAttempt = 0
    private var nextReconnectAt = Date.distantPast
    private var hasLoggedConnectionFailure = false

    // 自动恢复必须等待两次独立额度读取，避免单次快照/时间推断误判。
    private var consecutiveAvailableReads = 0
    private var firstAvailableReadAt: Date?
    private var lastQuotaReadAt: Date?
    private var reportedQuotaUnknown = false
    private var reportedQuotaReadTimeout = false
    private var lastLedgerErrorKey: String?
    /// 本地 SQLite 短暂 BUSY/LOCKED 时保留上一次成功列表，不能把“读不到”当成“没有暂停对话”。
    private var pausedReadFailed = false
    private var allReadFailed = false

    private lazy var screenLockMonitor = ScreenLockMonitor { [weak self] in
        Task { @MainActor in self?.handleScreenLockChange() }
    }

    init(codexHome: String = AppModel.defaultCodexHome()) {
        self.codexHome = codexHome
        self.manager = AppServerManager(codexHome: codexHome)
        self.reader = SQLiteReader(codexHome: codexHome)
        self.goalReader = GoalReader(codexHome: codexHome)
        self.engine = AutoContinueEngine(codexHome: codexHome)
        self.selectedThreadIds = Set(UserDefaults.standard.stringArray(forKey: "selectedThreadIds") ?? [])
        self.ignoredThreadIds = Set(UserDefaults.standard.stringArray(forKey: "ignoredThreadIds") ?? [])
        self.autoContinue = UserDefaults.standard.object(forKey: "autoContinue") as? Bool ?? true
        self.keepAwakeForSelectedTasks = UserDefaults.standard.bool(forKey: "keepAwakeForSelectedTasks")
        self.continueCommand = UserDefaults.standard.string(forKey: "continueCommand") ?? L("继续", "Continue")
        self.language = UserDefaults.standard.string(forKey: "language") ?? "system"
        engine.onLog = { [weak self] zh, en in
            Task { @MainActor in self?.appendLog(zh, en) }
        }
        engine.onNeedAccessibility = { [weak self] in
            Task { @MainActor in self?.notifyNeedAccessibility() }
        }
        engine.retryTracker = resumeRetries
        loadResetHistory()
    }

    nonisolated static func defaultCodexHome() -> String {
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"], !home.isEmpty {
            return home
        }
        return NSHomeDirectory() + "/.codex"
    }

    var quotaStatus: QuotaStatus? {
        rateLimits.map(QuotaStatus.init)
    }

    // MARK: - 启动

    func start() {
        do {
            let formatter = DateFormatter()
            formatter.dateFormat = "MM-dd HH:mm:ss"
            logLines = try activityLogStore.recent(limit: 200).map { entry in
                LogEntry(time: formatter.string(from: entry.timestamp), zh: entry.zh, en: entry.en)
            }
            try? activityLogStore.prune()
        } catch {
            logArchiveError = "\(error)"
        }
        appendLog("CodexReset 启动，CODEX_HOME=\(codexHome)", "CodexReset started, CODEX_HOME=\(codexHome)")
        accessibilityAuthorized = AppleScriptAutomation.hasAccessibilityPermission()
        appendLog(
            accessibilityAuthorized
                ? "辅助功能：已授权（GUI 兜底可用）"
                : "辅助功能：未授权（仅 GUI 兜底不可用，本地协议正常）",
            accessibilityAuthorized
                ? "Accessibility: granted (GUI fallback available)"
                : "Accessibility: not granted (GUI fallback unavailable; local protocol works)"
        )
        _ = screenLockMonitor.isLocked
        refreshPausedThreads()
        refreshAllThreads()
        Task { await connectAndBegin() }
    }

    func connectAndBegin() async {
        guard !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }

        cancelReconnectTimer()
        nextReconnectAt = .distantPast

        // 官方 stdio app-server：本 App 独占子进程，不连接桌面私有 stdio，
        // 也不暴露本地 TCP 端口。
        _ = await startOwnServerFallback()

        if client == nil {
            scheduleReconnect()
        }
        startPolling()
    }

    /// 无头查询：连接、读取用量与暂停线程并打印
    func runHeadlessQuery() async {
        await connectAndBegin()
        // 轮询等待用量返回（最多 20 秒）
        for _ in 0..<20 {
            if rateLimits != nil || connectionMode == "none" { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        print("mode=\(connectionMode)")
        print("cli=\(manager.resolvedBinaryPath ?? "nil")")
        print("cliVersion=\(manager.resolvedBinaryVersion ?? "nil")")
        print("desktopBundle=\(manager.desktopApp?.bundleIdentifier ?? "nil") desktopVersion=\(manager.desktopApp?.version ?? "nil")")
        print("lastError=\(lastError ?? "nil")")
        if let rl = rateLimits, let quota = quotaStatus {
            print("plan=\(rl.rateLimits.planType ?? "?")")
            print("primary.usedPercent=\(rl.rateLimits.primary?.usedPercent ?? -1) resetsAt=\(rl.rateLimits.primary?.resetsAt ?? 0) windowMins=\(rl.rateLimits.primary?.windowDurationMins ?? 0)")
            print("secondary.usedPercent=\(rl.rateLimits.secondary?.usedPercent ?? -1) resetsAt=\(rl.rateLimits.secondary?.resetsAt ?? 0) windowMins=\(rl.rateLimits.secondary?.windowDurationMins ?? 0)")
            print("reached=\(rl.rateLimits.rateLimitReachedType ?? "nil") credits=\(rl.rateLimits.credits?.balance ?? "nil")")
            print("ordinaryUsageAllowed=\(quota.ordinaryUsageAllowed.map(String.init) ?? "nil") limited=\(quota.isLimited) canAutoResume=\(quota.canAutoResume) remaining=\(quota.remainingPercent)%")
        }
        for entry in logLines { print("log: [\(entry.time)] \(entry.display)") }
        refreshPausedThreads()
        refreshAllThreads()
        print("pausedCount=\(pausedThreads.count)")
        for p in pausedThreads {
            let goal = goalStatuses[p.threadId]?.rawValue ?? "none"
            print("pausedThread=\(p.threadId) | goal=\(goal) | \(p.title.prefix(80)) | \(p.cwd) | \(p.recoveryHint ?? "")")
        }
        shutdownConnections()
    }

    /// 无头模式：连接后立即继续指定线程，打印结果
    func runHeadlessContinue(threadId: String) async {
        await connectAndBegin()
        let outcome = await engine.continueThread(
            client: client,
            threadId: threadId,
            failedTurnId: nil,
            command: continueCommand,
            fallbackToGUI: false
        )
        print("delivery=\(outcome.kind)")
        print("goal=\(outcome.goal)")
        print("turnId=\(outcome.turnId ?? "nil")")
        print("detail=\(outcome.detail)")
        shutdownConnections()
    }

    /// 退出：清理自起的 app-server 子进程
    func quit() {
        shutdownConnections()
        NSApp.terminate(nil)
    }

    /// 收到终止信号时的清理（launchd 停止 / kill）
    func stopAndExit() {
        shutdownConnections()
        exit(0)
    }

    /// 供 NSApplicationDelegate 在 Cmd+Q / 注销时调用。
    func prepareForTermination() {
        shutdownConnections()
    }

    private func shutdownConnections() {
        isShuttingDown = true
        automationGeneration += 1
        client?.close()
        client = nil
        timer?.invalidate()
        timer = nil
        cancelReconnectTimer()
        idleSleepManager.stop()
        manager.stopOwnServer()
    }

    private func startOwnServerFallback() async -> Bool {
        guard !isShuttingDown else { return false }
        do {
            let own = try manager.startOwnServer()
            do {
                try await own.initialize()
                own.onTransportClosed = { [weak self] _ in
                    Task { @MainActor in
                        self?.handleConnectionFailure(AppServerClient.ClientError.closed)
                    }
                }
                client = own
                connectionMode = "own-server"
                resetReconnectState()
                let cli = manager.resolvedBinaryPath ?? "未知"
                let version = manager.resolvedBinaryVersion ?? "未知版本"
                appendLog("已启动独立 app-server（CLI: \(cli)，\(version)）",
                          "Started a standalone app-server (CLI: \(cli), \(version))")
                return true
            } catch {
                own.close()
                manager.stopOwnServer()
                client = nil
                connectionMode = "none"
                lastError = "app-server 初始化失败: \(error)"
                appendLog("独立 app-server 初始化失败: \(error)",
                          "Standalone app-server init failed: \(error)")
                return false
            }
        } catch {
            client = nil
            connectionMode = "none"
            let zhMsg = "app-server 启动失败: \(error)"
            lastError = zhMsg
            appendLog(zhMsg, "app-server failed to start: \(error)")
            return false
        }
    }

    private func startPolling() {
        refreshNow()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshNow() }
        }
    }

    // MARK: - 断线重连

    private func resetReconnectState() {
        reconnectAttempt = 0
        nextReconnectAt = .distantPast
        hasLoggedConnectionFailure = false
        cancelReconnectTimer()
    }

    private func scheduleReconnect() {
        reconnectAttempt += 1
        let delay = ReconnectPolicy.delay(forAttempt: reconnectAttempt)
        nextReconnectAt = Date().addingTimeInterval(delay)
        cancelReconnectTimer()
        appendLog("app-server 暂不可用，将在 \(Int(delay)) 秒后重试（第 \(reconnectAttempt) 次）",
                  "app-server is unavailable; retrying in \(Int(delay))s (attempt \(reconnectAttempt))")
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.client == nil, !self.isConnecting else { return }
                await self.connectAndBegin()
            }
        }
    }

    private func cancelReconnectTimer() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
    }

    /// 只有传输层问题才重连；服务端明确返回的 JSON-RPC 错误不应导致断线循环。
    private func isTransportFailure(_ error: Error) -> Bool {
        if let rpc = error as? JSONRPCError {
            return rpc.code == -2 // request timeout
        }
        return true
    }

    private func handleConnectionFailure(_ error: Error) {
        guard !isShuttingDown else { return }
        // 传输层回调和轮询 catch 可能同时到达；已进入重连状态时只保留一个计时器。
        if client == nil && connectionMode == "reconnecting" { return }
        if !hasLoggedConnectionFailure {
            hasLoggedConnectionFailure = true
            appendLog("app-server 连接异常，将自动重试: \(error)",
                      "app-server connection failed; retrying automatically: \(error)")
        }
        let failedClient = client
        client = nil
        failedClient?.close()
        manager.stopOwnServer()
        connectionMode = "reconnecting"
        scheduleReconnect()
    }

    // MARK: - 刷新

    /// 刷新用量与暂停列表（暂停列表本地读取，不依赖 app-server 连接）
    func refreshNow() {
        refreshPausedThreads()
        refreshAllThreads()
        accessibilityAuthorized = AppleScriptAutomation.hasAccessibilityPermission()

        if let current = client {
            Task { await refreshRateLimits(client: current) }
        } else if !isConnecting && Date() >= nextReconnectAt {
            Task { await connectAndBegin() }
        }
    }

    private func handleScreenLockChange() {
        if screenLockMonitor.isLocked {
            appendLog("屏幕已锁定，暂停 GUI 兜底", "Screen locked; GUI fallback paused")
        } else {
            appendLog("屏幕已解锁，重新检查待恢复对话", "Screen unlocked; rechecking pending chats")
            refreshNow()
        }
    }

    private func refreshRateLimits(client: AppServerClient) async {
        do {
            let rl = try await client.requestDecoded("account/rateLimits/read", as: AccountRateLimits.self)
            rateLimits = rl
            lastError = nil
            reportedQuotaReadTimeout = false
            if reconnectAttempt > 0 || hasLoggedConnectionFailure {
                resetReconnectState()
            }
            let quota = QuotaStatus(rl)
            updateQuotaObservation(quota)
            checkRecovery(quota)
            trackWindowReset(rl)
            await reconcileOutstandingAttempts()

            if quota.canAutoResume && quotaObservationConfirmed {
                reportedQuotaUnknown = false
                await autoContinueIfNeeded(quota: quota)
            } else if quota.ordinaryUsageAllowed == nil && !reportedQuotaUnknown {
                reportedQuotaUnknown = true
                appendLog("后端未返回 ordinaryUsageAllowed，暂停自动继续（不以百分比推断恢复）",
                          "Backend did not return ordinaryUsageAllowed; auto-continue paused (no percentage inference)")
            }
        } catch {
            lastError = "读取用量失败: \(error)"
            appendLog("读取用量失败: \(error)", "Failed to read usage: \(error)")
            consecutiveAvailableReads = 0
            firstAvailableReadAt = nil
            if isTransportFailure(error) {
                if client.isConnected {
                    // 请求超时但连接仍在：app-server 可能正在执行长 turn。
                    // 不要因为一次监控读取超时就杀掉它，否则会中断正在写入的原对话。
                    if !reportedQuotaReadTimeout {
                        reportedQuotaReadTimeout = true
                        appendLog("读取用量超时，但 app-server 连接仍在；保留连接（可能正在执行 turn）",
                                  "Usage read timed out while the app-server is still connected; keeping it (a turn may be running)")
                    }
                } else {
                    handleConnectionFailure(error)
                }
            }
        }
    }

    // MARK: - 额度观察

    private func updateQuotaObservation(_ quota: QuotaStatus) {
        let now = Date()
        if quota.canAutoResume {
            if consecutiveAvailableReads > 0,
               let last = lastQuotaReadAt,
               now.timeIntervalSince(last) >= 10 {
                consecutiveAvailableReads += 1
            } else {
                consecutiveAvailableReads = 1
                firstAvailableReadAt = now
            }
        } else {
            consecutiveAvailableReads = 0
            firstAvailableReadAt = nil
        }
        lastQuotaReadAt = now
    }

    private var quotaObservationConfirmed: Bool {
        guard consecutiveAvailableReads >= 2, let first = firstAvailableReadAt else { return false }
        return Date().timeIntervalSince(first) >= 10
    }

    // MARK: - 用量历史（5h 窗口时间线）

    /// 上次观测到的 primary 窗口重置时间（Unix 秒）
    private var lastResetsAt: Int?

    /// 检测 5 小时窗口重置：resetsAt 变化即记录一个新窗口点
    private func trackWindowReset(_ rl: AccountRateLimits) {
        guard let primary = rl.rateLimits.primary, let resetsAt = primary.resetsAt else { return }
        guard lastResetsAt != resetsAt else { return }
        // 5 小时窗口起点 = 下次重置时间 - 5h
        let windowStart = resetsAt - 5 * 3600
        appendResetEvent(windowStart: windowStart, nextResetAt: resetsAt, usedPercent: Double(primary.usedPercent))
        lastResetsAt = resetsAt
    }

    /// 追加一个窗口点并持久化（保留最近 200 条）
    private func appendResetEvent(windowStart: Int, nextResetAt: Int, usedPercent: Double) {
        let evt = UsageResetEvent(
            windowStart: Date(timeIntervalSince1970: TimeInterval(windowStart)),
            nextResetAt: Date(timeIntervalSince1970: TimeInterval(nextResetAt)),
            usedPercent: usedPercent
        )
        resetHistory.insert(evt, at: 0)
        if resetHistory.count > 200 {
            resetHistory.removeLast(resetHistory.count - 200)
        }
        saveResetHistory()
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        appendLog("记录用量窗口：\(f.string(from: evt.windowStart)) 开始，下次重置 \(f.string(from: evt.nextResetAt))（用量 \(Int(usedPercent))%）",
                  "Recorded usage window: start \(f.string(from: evt.windowStart)), next reset \(f.string(from: evt.nextResetAt)) (usage \(Int(usedPercent))%)")
    }

    private func loadResetHistory() {
        guard let data = UserDefaults.standard.data(forKey: "usageResetHistory"),
              let history = try? JSONDecoder().decode([UsageResetEvent].self, from: data) else {
            return
        }
        let deduplicated = UsageHistory.deduplicated(history)
        resetHistory = deduplicated
        if deduplicated.count != history.count {
            saveResetHistory()
        }
        // 启动时以最近一条记录作为已知窗口，避免同一窗口每次启动都重复记录。
        if let latest = deduplicated.first {
            lastResetsAt = Int(latest.nextResetAt.timeIntervalSince1970)
        }
    }

    private func saveResetHistory() {
        if let data = try? JSONEncoder().encode(resetHistory) {
            UserDefaults.standard.set(data, forKey: "usageResetHistory")
        }
    }

    /// 刷新暂停对话列表（不自动勾选；勾选完全由用户控制）。
    /// 数据库短暂不可读时保留上一次成功结果，避免额度恢复瞬间误判为“没有暂停对话”。
    func refreshPausedThreads() {
        if let paused = reader.usageLimitedThreadsOrNil() {
            pausedThreads = paused.filter { !ignoredThreadIds.contains($0.threadId) }
            if pausedReadFailed {
                pausedReadFailed = false
                appendLog("暂停对话列表已恢复可读", "Paused-chat list is readable again")
            }
        } else if !pausedReadFailed {
            pausedReadFailed = true
            appendLog("暂停对话列表暂时不可读，保留上次结果并在下轮重试",
                      "Paused-chat list temporarily unreadable; keeping the last result and retrying")
        }
        updateIdleSleepPrevention()
    }

    /// Assert only when an opted-in selected chat has a pending quota failure or
    /// an active turn; release automatically on completion/deselection/disable.
    private func updateIdleSleepPrevention() {
        let monitoring = keepAwakeForSelectedTasks && autoContinue && !selectedThreadIds.isEmpty
        let hasPendingFailure = monitoring && pausedThreads.contains {
            selectedThreadIds.contains($0.threadId)
        }
        let hasRunningTurn = monitoring &&
            !reader.activeThreadIds(for: selectedThreadIds).isEmpty
        let shouldPrevent = IdleSleepPolicy.shouldPreventIdleSleep(
            enabled: keepAwakeForSelectedTasks,
            autoContinueEnabled: autoContinue,
            hasSelectedQuotaFailure: hasPendingFailure,
            hasSelectedRunningTurn: hasRunningTurn,
            isSendingContinue: isWorking && !selectedThreadIds.isEmpty
        )
        guard idleSleepManager.setActive(shouldPrevent) else { return }
        idleSleepPreventionActive = idleSleepManager.isActive
        appendLog(
            shouldPrevent
                ? "已阻止 Mac 因空闲进入睡眠（已勾选任务等待恢复或正在执行）"
                : "已释放防空闲睡眠限制（没有需要等待或执行的已勾选任务）",
            shouldPrevent
                ? "Preventing idle system sleep for a selected waiting or running task"
                : "Released idle sleep protection; no selected task requires it"
        )
    }

    /// 刷新「全部对话」列表（面板每次打开时调用）。
    /// 数据库短暂不可读时保留上一次成功结果。
    func refreshAllThreads() {
        if let all = reader.allThreadsOrNil() {
            allThreads = all.filter { !ignoredThreadIds.contains($0.threadId) }
            if allReadFailed {
                allReadFailed = false
                appendLog("全部对话列表已恢复可读", "All-chat list is readable again")
            }
        } else if !allReadFailed {
            allReadFailed = true
            appendLog("全部对话列表暂时不可读，保留上次结果",
                      "All-chat list temporarily unreadable; keeping the last result")
        }
        do {
            let goals = try goalReader.all()
            goalStatuses = goals.mapValues { $0.status }
            goalReadError = nil
        } catch {
            goalStatuses = [:]
            goalReadError = "\(error)"
        }
    }

    // MARK: - 忽略 / 删除对话

    private static func isActiveStatus(_ status: String) -> Bool {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "inprogress", "in_progress", "running", "queued", "pending":
            return true
        default:
            return false
        }
    }

    /// 仅在本 App 中隐藏，可恢复；不删除 Codex 的会话或 rollout。
    func ignoreThread(_ thread: PausedThread) {
        guard !isDeleting else { return }
        guard !selectedThreadIds.contains(thread.threadId) else {
            appendLog("「\(thread.title)」已勾选自动恢复，请先取消勾选再忽略",
                      "\(thread.title) is selected for auto-resume; clear the selection before ignoring")
            return
        }
        switch reader.latestTurnLookup(threadId: thread.threadId) {
        case .found(let latest) where Self.isActiveStatus(latest.status):
            appendLog("「\(thread.title)」仍有正在执行的轮次，暂不能忽略",
                      "\(thread.title) still has a running turn; cannot ignore")
            return
        case .unavailable:
            appendLog("无法读取「\(thread.title)」的状态，暂不能忽略",
                      "Cannot read the state of \(thread.title); cannot ignore")
            return
        case .found, .none:
            break
        }
        ignoredThreadIds.insert(thread.threadId)
        pausedThreads.removeAll { $0.threadId == thread.threadId }
        allThreads.removeAll { $0.threadId == thread.threadId }
        appendLog("已忽略「\(thread.title)」（仅本 App 隐藏，未删除 Codex 记录）",
                  "Ignored \(thread.title) (hidden in this app only; Codex data was not deleted)")
    }

    /// 恢复全部被忽略的对话。
    func restoreIgnoredThreads() {
        let count = ignoredThreadIds.count
        guard count > 0 else { return }
        ignoredThreadIds.removeAll()
        refreshPausedThreads()
        refreshAllThreads()
        appendLog("已恢复 \(count) 个被忽略的对话",
                  "Restored \(count) ignored chats")
    }

    /// 只发起删除确认，不直接删除。
    func requestDelete(_ thread: PausedThread) {
        guard !isDeleting else { return }
        guard !isWorking, !isAutomating else {
            deletionError = L("当前有恢复任务在进行，暂不能删除对话。",
                              "A recovery is running; cannot delete a chat now.")
            return
        }
        guard !selectedThreadIds.contains(thread.threadId) else {
            deletionError = L("该对话已勾选自动恢复，请先取消勾选后再删除。",
                              "This chat is selected for auto-resume; clear the selection before deleting.")
            return
        }
        switch reader.latestTurnLookup(threadId: thread.threadId) {
        case .found(let latest) where Self.isActiveStatus(latest.status):
            deletionError = L("该对话仍在执行，暂不能删除。",
                              "This chat is still running; cannot delete it.")
        case .unavailable:
            deletionError = L("无法读取该对话的状态，已取消删除。",
                              "Cannot read the chat state; deletion cancelled.")
        case .found, .none:
            pendingDeletion = thread
        }
    }

    func cancelDelete() {
        pendingDeletion = nil
    }

    /// 二次确认后，通过官方 `thread/delete` 删除线程及其已持久化的派生记录。
    /// 不直接改 SQLite 文件；若桌面端/其他 Codex 进程持有写锁，app-server 会拒绝。
    func confirmDelete(_ thread: PausedThread) async {
        pendingDeletion = nil
        guard !selectedThreadIds.contains(thread.threadId) else {
            deletionError = L("该对话已勾选自动恢复，请先取消勾选后再删除。",
                              "This chat is selected for auto-resume; clear the selection before deleting.")
            return
        }
        guard !isWorking, !isAutomating else {
            deletionError = L("当前有恢复任务在进行，暂不能删除对话。",
                              "A recovery is running; cannot delete a chat now.")
            return
        }
        guard let client else {
            deletionError = L("app-server 未连接，未删除。", "app-server is not connected; nothing was deleted.")
            return
        }

        isDeleting = true
        defer { isDeleting = false }

        // 先确保本 App 的 app-server 不持有该线程；若桌面端持有写锁，delete 会被拒绝。
        _ = await engine.releaseThread(
            client: client, threadId: thread.threadId, reason: "delete"
        )
        do {
            _ = try await client.request(
                "thread/delete",
                params: ["threadId": thread.threadId],
                timeout: 30
            )
        } catch {
            let message = "\(error)"
            let lower = message.lowercased()
            if lower.contains("active writer") || lower.contains("write lock") ||
                lower.contains("locked by") {
                deletionError = L("该对话正在桌面端或其他 Codex 进程中使用；请先关闭该对话再删除。",
                                  "This chat is in use by the desktop app or another Codex process; close it before deleting.")
            } else {
                deletionError = L("删除失败：\(message)", "Delete failed: \(message)")
            }
            appendLog("删除「\(thread.title)」失败：\(message)",
                      "Failed to delete \(thread.title): \(message)")
            return
        }

        ignoredThreadIds.remove(thread.threadId)
        selectedThreadIds.remove(thread.threadId)
        handledFailures.remove(threadId: thread.threadId)
        resumeRetries.clear(threadId: thread.threadId)
        pausedThreads.removeAll { $0.threadId == thread.threadId }
        allThreads.removeAll { $0.threadId == thread.threadId }
        goalStatuses.removeValue(forKey: thread.threadId)
        appendLog("已删除「\(thread.title)」（Codex 本地对话记录已删除）",
                  "Deleted \(thread.title) (local Codex records removed)")
        refreshPausedThreads()
        refreshAllThreads()
    }

    /// Automatic recovery must never target merely selected, already-completed conversations.
    private func selectedTargets(onlyUsageLimited: Bool = false) -> [PausedThread] {
        var seen = Set<String>()
        var result: [PausedThread] = []
        let candidates = onlyUsageLimited ? pausedThreads : pausedThreads + allThreads
        for t in candidates where selectedThreadIds.contains(t.threadId) {
            if seen.insert(t.threadId).inserted { result.append(t) }
        }
        return result
    }

    /// 用量恢复检测 + 自动继续
    private func checkRecovery(_ quota: QuotaStatus) {
        let limited = quota.isLimited || quota.ordinaryUsageAllowed != true
        if wasLimited && !limited {
            appendLog("检测到额度恢复，等待第二次独立确认后自动继续",
                      "Usage recovered; waiting for a second independent confirmation before auto-continue")
            notify(title: "Codex 用量已恢复", body: "正在等待第二次额度确认，然后恢复已勾选对话…")
        }
        wasLimited = limited
    }

    // MARK: - 自动继续

    func autoContinueIfNeeded(quota: QuotaStatus? = nil) async {
        guard autoContinue, !selectedThreadIds.isEmpty, !autoContinueRunning else { return }
        guard let quota = quota ?? quotaStatus, quota.canAutoResume, quotaObservationConfirmed else { return }
        guard goalReadError == nil else {
            appendLog("Goal 数据库暂时不可读，暂停自动恢复: \(goalReadError ?? "")",
                      "Goal database is unreadable; auto-resume paused")
            return
        }
        guard !continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appendLog("指令为空，跳过自动恢复（请在「指令」中填写或恢复默认）",
                      "Command is empty; skipping auto-resume")
            return
        }

        autoContinueRunning = true
        isAutomating = true
        lastBatchWasAutomatic = true
        let generation = automationGeneration
        defer {
            autoContinueRunning = false
            isAutomating = false
        }

        await reconcileOutstandingAttempts()
        refreshPausedThreads()

        for paused in selectedTargets(onlyUsageLimited: true) {
            if Task.isCancelled || generation != automationGeneration || !autoContinue {
                appendLog("自动继续已停止", "Auto-continue stopped")
                break
            }
            guard selectedThreadIds.contains(paused.threadId),
                  let failedTurnId = paused.failedTurnId,
                  !failedTurnId.isEmpty else { continue }
            if handledFailures.contains(threadId: paused.threadId, failedTurnId: failedTurnId) {
                continue
            }
            let decision = resumeRetries.decision(threadId: paused.threadId, failedTurnId: failedTurnId)
            switch decision {
            case .wait:
                continue
            case .exhausted:
                if resumeRetries.markExhaustedNotified(threadId: paused.threadId, failedTurnId: failedTurnId) {
                    notify(title: "Codex 自动恢复已停止",
                           body: "「\(paused.title)」已用完首次发送和 \(ResumeRetryTracker.maxRetries) 次重试，仍未确认成功。")
                }
                continue
            case .ready(let attempt):
                guard let stillFailed = reader.isLatestQuotaFailure(
                    threadId: paused.threadId, failedTurnId: failedTurnId
                ) else {
                    appendLog("无法读取「\(paused.title)」的最新状态，暂停自动恢复",
                              "Cannot read latest state for \(paused.title); auto-resume paused")
                    continue
                }
                if !stillFailed {
                    handledFailures.record(threadId: paused.threadId, failedTurnId: failedTurnId)
                    resumeRetries.clear(threadId: paused.threadId, failedTurnId: failedTurnId)
                    appendLog("「\(paused.title)」已离开额度失败状态，跳过",
                              "\(paused.title) is no longer quota-failed; skipping")
                    continue
                }
                if attempt > 1 {
                    appendLog("「\(paused.title)」重试 \(attempt - 1)/\(ResumeRetryTracker.maxRetries)",
                              "Retry \(attempt - 1)/\(ResumeRetryTracker.maxRetries) for \(paused.title)")
                }
                await runOne(paused: paused, failedTurnId: failedTurnId, auto: true)
            }
        }
    }

    /// 手动立即继续：对所有勾选的对话（暂停 + 全部）执行继续。
    /// 用户显式点击即授权，不受额度 gate 限制；但仍遵守 Goal/锁屏/回执安全规则。
    func manualContinue() async {
        guard !isWorking, !autoContinueRunning else {
            appendLog("已有恢复操作在进行，忽略重复点击", "Recovery already running; ignoring duplicate click")
            return
        }
        guard !continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appendLog("指令为空，未发送", "Command is empty; nothing was sent")
            notify(title: "CodexReset", body: "指令为空，未发送。请填写指令或点「恢复默认」。")
            return
        }
        refreshPausedThreads()
        let targets = selectedTargets()
        guard !targets.isEmpty else {
            appendLog("没有勾选的对话", "No chats selected")
            return
        }
        isAutomating = true
        lastBatchWasAutomatic = false
        let generation = automationGeneration
        defer { isAutomating = false }
        for paused in targets {
            if Task.isCancelled || generation != automationGeneration { break }
            guard selectedThreadIds.contains(paused.threadId) else { continue }
            await runOne(paused: paused, failedTurnId: paused.failedTurnId, auto: false)
        }
    }

    private func runOne(paused: PausedThread, failedTurnId: String?, auto: Bool) async {
        guard !continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appendLog("指令为空，未发送：\(paused.title)", "Command is empty; not sent: \(paused.title)")
            return
        }
        isWorking = true
        appendLog("\(auto ? "自动" : "手动")继续：\(paused.title)",
                  "\(auto ? "Auto" : "Manual") continue: \(paused.title)")
        let outcome = await engine.continueThread(
            client: client,
            threadId: paused.threadId,
            failedTurnId: failedTurnId,
            command: continueCommand,
            fallbackToGUI: true
        )
        isWorking = false
        handleOutcome(outcome, paused: paused, failedTurnId: failedTurnId, auto: auto)
    }

    private func handleOutcome(_ outcome: ResumeOutcome,
                               paused: PausedThread,
                               failedTurnId: String?,
                               auto: Bool) {
        switch outcome.kind {
        case .confirmed:
            recordHandled(paused.threadId, failedTurnId)
            switch outcome.goal {
            case .notNeeded:
                notify(title: "Codex 已继续", body: "已对「\(paused.title)」发送「\(continueCommand)」")
            case .activated:
                notify(title: "Codex 已继续并恢复 Goal", body: "「\(paused.title)」的消息与 Goal 均已确认。")
            case .failed(let reason):
                notify(title: "Codex 已继续，但 Goal 未恢复", body: "「\(paused.title)」\n\(reason)")
            }
        case .deliveredTurnFailed:
            recordHandled(paused.threadId, failedTurnId)
            notify(title: "Codex 已收到指令，但执行未成功",
                   body: "「\(paused.title)」\n\(outcome.detail)")
        case .uncertain:
            // 结果不确定时绝不再自动发送；保留人工“立即继续”入口。
            recordHandled(paused.threadId, failedTurnId)
            notify(title: "Codex 发送结果未确认",
                   body: "「\(paused.title)」\n\(outcome.detail)\n已停止自动重试。请人工确认后手动继续。")
        case .deferredLocked, .deferredBusy:
            appendLog("「\(paused.title)」暂缓：\(outcome.detail)",
                      "\(paused.title) deferred: \(outcome.detail)")
        case .notSent:
            // outcome.claimed 表示引擎已在真正提交前写了持久化 claim；
            // 未 claim 的明确未提交才在这里补记一次有界重试。
            if let failedTurnId, outcome.claimed {
                let attempts = resumeRetries.trackedFailures.first {
                    $0.threadId == paused.threadId && $0.failedTurnId == failedTurnId
                }?.attempts ?? 1
                if attempts >= ResumeRetryTracker.maxAttempts {
                    notify(title: "Codex 自动恢复已停止",
                           body: "「\(paused.title)」连续 \(attempts) 次未能提交，已停止自动重试。\n\(outcome.detail)")
                    recordHandled(paused.threadId, failedTurnId)
                } else {
                    appendLog("「\(paused.title)」未提交，已记录 claim（\(attempts)/\(ResumeRetryTracker.maxAttempts)）：\(outcome.detail)",
                              "\(paused.title) not submitted (claim \(attempts)/\(ResumeRetryTracker.maxAttempts)): \(outcome.detail)")
                }
            } else if client != nil, let failedTurnId {
                let attempts = resumeRetries.recordAttempt(
                    threadId: paused.threadId, failedTurnId: failedTurnId
                )
                if attempts >= ResumeRetryTracker.maxAttempts {
                    notify(title: "Codex 自动恢复已停止",
                           body: "「\(paused.title)」连续 \(attempts) 次未能提交，已停止自动重试。\n\(outcome.detail)")
                    recordHandled(paused.threadId, failedTurnId)
                } else {
                    appendLog("「\(paused.title)」未发送，已记录第 \(attempts)/\(ResumeRetryTracker.maxAttempts) 次尝试：\(outcome.detail)",
                              "\(paused.title) not sent (attempt \(attempts)/\(ResumeRetryTracker.maxAttempts)): \(outcome.detail)")
                }
            } else {
                appendLog("「\(paused.title)」未发送：\(outcome.detail)",
                          "\(paused.title) not sent: \(outcome.detail)")
            }
        case .needsHuman:
            recordHandled(paused.threadId, failedTurnId)
            notify(title: "Codex 自动恢复需要人工处理",
                   body: "「\(paused.title)」\n\(outcome.detail)")
        }
    }

    private func recordHandled(_ threadId: String, _ failedTurnId: String?) {
        if let failedTurnId, !failedTurnId.isEmpty {
            handledFailures.record(threadId: threadId, failedTurnId: failedTurnId)
            resumeRetries.clear(threadId: threadId, failedTurnId: failedTurnId)
        }
    }

    /// 核对所有已发送但尚未确认的尝试。数据库不可读时保持待核实，不盲发。
    private func reconcileOutstandingAttempts() async {
        for entry in resumeRetries.trackedFailures {
            guard Date() >= entry.verifyAfter else { continue }
            guard let stillFailed = reader.isLatestQuotaFailure(
                threadId: entry.threadId, failedTurnId: entry.failedTurnId
            ) else {
                let key = "\(entry.threadId):\(entry.failedTurnId)"
                if lastLedgerErrorKey != key {
                    lastLedgerErrorKey = key
                    appendLog("无法读取发送回执，保留待核实状态（不会重发）",
                              "Delivery receipt unreadable; keeping pending state without resending")
                }
                continue
            }
            lastLedgerErrorKey = nil
            if !stillFailed {
                handledFailures.record(threadId: entry.threadId, failedTurnId: entry.failedTurnId)
                resumeRetries.clear(threadId: entry.threadId, failedTurnId: entry.failedTurnId)
                appendLog("已确认对话 \(entry.threadId) 离开额度失败状态（\(entry.attempts) 次发送）",
                          "Confirmed \(entry.threadId) left the quota-failed state (\(entry.attempts) sends)")
            } else if entry.attempts >= ResumeRetryTracker.maxAttempts,
                      resumeRetries.markExhaustedNotified(
                        threadId: entry.threadId, failedTurnId: entry.failedTurnId
                      ) {
                notify(title: "Codex 自动恢复已停止",
                       body: "对话 \(entry.threadId) 的额度失败在 \(entry.attempts) 次发送后仍未改变。")
            }
        }
    }

    /// 清空指令（自动保存；为空时不会自动/手动发送）。
    func clearContinueCommand() {
        continueCommand = ""
        appendLog("已清空指令；自动恢复不会发送，直到重新填写或恢复默认",
                  "Command cleared; auto-resume will not send until a command is set")
    }

    /// 恢复当前语言的默认指令（中文「继续」/英文 "Continue"）。
    func resetContinueCommand() {
        continueCommand = L("继续", "Continue")
        appendLog("已恢复默认指令：「\(continueCommand)」",
                  "Reset command to the default: \"\(continueCommand)\"")
    }

    /// 用户主动停止本轮自动/手动恢复。不会强行中断已经在 Codex 中运行的 turn。
    func stopAutomation() {
        automationGeneration += 1
        isAutomating = false
        appendLog("已停止本轮自动继续（已在 Codex 中运行的 turn 不会被强行中断）",
                  "Stopped this automation round (an already-running Codex turn is not interrupted)")
    }

    /// 在 Codex 桌面 app 中打开指定对话（官方深链 codex://threads/<id>）
    func openInCodex(threadId: String) {
        let scheme = CodexRuntime.discoverDesktopApp()?.urlScheme ?? "codex"
        guard ThreadID.isValid(threadId),
              let url = URL(string: "\(scheme)://threads/\(threadId)") else { return }
        NSWorkspace.shared.open(url)
        appendLog("已在 Codex 中打开对话 \(threadId)", "Opened chat \(threadId) in Codex")
    }

    // MARK: - 辅助功能授权监控（授权后自动重启生效）

    private var accessibilityMonitorTimer: Timer?

    /// 辅助功能未授权时的通知（不自动弹系统设置，避免反复打扰）
    func notifyNeedAccessibility() {
        accessibilityAuthorized = AppleScriptAutomation.hasAccessibilityPermission()
        notify(title: "CodexReset",
               body: "辅助功能未授权，无法执行 GUI 兜底。请点面板「授权辅助功能」勾选本 App（若勾选过仍提示，请重新勾选一次）。")
    }

    /// 手动打开系统设置引导授权，并轮询检测；一旦授权完成自动重启本 App
    func openAccessibilitySettings() {
        guard !AppleScriptAutomation.hasAccessibilityPermission() else {
            appendLog("辅助功能已授权", "Accessibility granted")
            return
        }
        AppleScriptAutomation.openAccessibilitySettings()
        appendLog("请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选本 App，授权后会自动重启生效",
                  "Please check this app in System Settings → Privacy & Security → Accessibility; it will restart automatically once granted")
        accessibilityMonitorTimer?.invalidate()
        accessibilityMonitorTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if AppleScriptAutomation.hasAccessibilityPermission() {
                    self.accessibilityMonitorTimer?.invalidate()
                    self.accessibilityMonitorTimer = nil
                    self.restartAfterAuthorization()
                }
            }
        }
    }

    /// 授权完成：清理子进程并用 launchctl 重启（由 LaunchAgent 管理）
    private func restartAfterAuthorization() {
        accessibilityAuthorized = true
        appendLog("检测到辅助功能已授权，尝试重启以刷新权限…",
                  "Accessibility granted detected; attempting a restart to refresh permission…")
        shutdownConnections()
        let uid = getuid()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["kickstart", "-k", "gui/\(uid)/com.codexreset.CodexReset"]
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 { exit(0) }
            appendLog("LaunchAgent 重启未成功，权限已实时生效，继续运行",
                      "LaunchAgent kickstart failed; permission is active, continuing without restart")
        } catch {
            appendLog("自动重启失败，权限已实时生效，继续运行：\(error)",
                      "Auto-restart failed; permission is active, continuing: \(error)")
        }
        // 没有 LaunchAgent 时 kickstart 会失败；不要留下一个已经停止连接的 App。
        isShuttingDown = false
        Task { await connectAndBegin() }
    }

    // MARK: - 工具

    private func appendLog(_ zh: String, _ en: String) {
        let now = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        let stamp = formatter.string(from: now)
        logLines.append(LogEntry(time: stamp, zh: zh, en: en))
        if logLines.count > 1000 { logLines.removeFirst(logLines.count - 1000) }
        do {
            try activityLogStore.append(StoredLogEntry(timestamp: now, zh: zh, en: en), now: now)
            logArchiveError = nil
        } catch {
            logArchiveError = "\(error)"
        }
    }

    func openLogFolder() {
        try? FileManager.default.createDirectory(
            at: activityLogStore.directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        NSWorkspace.shared.open(activityLogStore.directoryURL)
    }

    /// 通过 osascript 发通知，标题/正文走 argv，不拼接进 AppleScript 源码，
    /// 避免对话标题里的引号或反斜杠变成可执行脚本。
    private func notify(title: String, body: String) {
        _ = try? AppleScriptAutomation.runAppleScript(
            "on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run",
            arguments: [title, body]
        )
    }

    /// 格式化恢复倒计时
    func countdownText() -> String? {
        guard let quota = quotaStatus else { return nil }
        let reset = quota.blockingResetAt ?? quota.main.primary?.resetsAt
        guard let reset else { return nil }
        let now = Date().timeIntervalSince1970
        let remain = Double(reset) - now
        if remain <= 0 { return L("已恢复", "recovered") }
        let totalMinutes = Int(remain) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 { return L("\(hours)小时\(minutes)分", "\(hours)h \(minutes)m") }
        return L("\(minutes)分钟", "\(minutes)m")
    }

    /// 设置面板诊断信息（不包含 objective、token 或账户 ID）。
    func diagnosticsText() -> String {
        let cli = manager.resolvedBinaryPath ?? "未知"
        let cliVersion = manager.resolvedBinaryVersion ?? "未知"
        let appBundle = manager.desktopApp?.bundleIdentifier ?? "未发现"
        let appVersion = manager.desktopApp?.version ?? "未知"
        let goal = goalReadError == nil ? "\(goalStatuses.count) 个" : "不可读"
        let gate = quotaStatus.map {
            "剩余 \($0.remainingPercent)% / 后端许可 \($0.ordinaryUsageAllowed.map(String.init) ?? "未知") / 自动恢复 \($0.canAutoResume ? "允许" : "等待")"
        } ?? "未知"
        return L("CLI：\(cli)（\(cliVersion)）\n桌面端：\(appBundle)（\(appVersion)）\nGoal：\(goal)\n额度：\(gate)",
                 "CLI: \(cli) (\(cliVersion))\nDesktop: \(appBundle) (\(appVersion))\nGoals: \(goal)\nQuota: \(gate)")
    }
}
