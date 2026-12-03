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
            // 取消勾选即停止守护：取消观察任务并清理该线程的恢复生命周期。
            for threadId in oldValue.subtracting(selectedThreadIds) {
                cancelRecoveryObserver(threadId)
                recoveryJournal.clear(threadId: threadId)
                draftCooldowns.removeValue(forKey: threadId)
            }
            refreshRecoveryRecords()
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
            if !autoContinue {
                for task in recoveryObservers.values { task.cancel() }
                recoveryObservers.removeAll()
            }
            updateIdleSleepPrevention()
        }
    }
    @Published var menuQuotaWindow: MenuQuotaWindow {
        didSet { UserDefaults.standard.set(menuQuotaWindow.rawValue, forKey: "menuQuotaWindow") }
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
    /// 诊断查询模式：不写活动日志、不改用量历史/偏好、不自动继续。
    let readOnly: Bool
    let manager: AppServerManager
    private let reader: SQLiteReader
    private let goalReader: GoalReader
    private let engine: AutoContinueEngine
    private let idleSleepManager = IdleSleepManager()
    private let handledFailures = HandledFailures()
    private let resumeRetries = ResumeRetryTracker()
    private let recoveryJournal = RecoveryJournal()
    /// 每个线程最近一次恢复生命周期，供界面展示「等待/原生恢复/主动恢复/需处理」。
    @Published private(set) var recoveryRecords: [String: RecoveryRecord] = [:]
    /// 已勾选线程的最新 turn 状态；用于没有恢复记录时显示「Codex 正在执行/已结束」。
    @Published private(set) var liveTurnStatuses: [String: String] = [:]
    /// 正在观察原生恢复的线程任务；同一线程只保留一个。
    private var recoveryObservers: [String: Task<Void, Never>] = [:]
    /// 已经记录过的提示状态，避免每 30 秒重复写同一日志。
    private var notedRecoveryStates: Set<String> = []
    /// 检测到用户草稿后，GUI 兜底退避，避免反复抢焦点；手动操作会清除。
    private var draftCooldowns: [String: Date] = [:]
    let activityLogStore = ActivityLogStore()
    private var client: AppServerClient?
    private var connectedCLIVersion: String?
    private var timer: Timer?
    private var reconnectTimer: Timer?
    /// 面板是否可见；只有选择页需要完整对话列表。
    private var panelVisible = false
    private var showingThreadChooser = false
    private var lastAllThreadsRefresh = Date.distantPast
    private var pollTick = 0
    private var isRefreshing = false
    private var idleSleepQueryGeneration = 0
    /// 截图用假额度模式：绝不执行真实恢复/发送。
    private var isFakeQuota = false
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
    /// 连续额度读取失败次数；日志只在首次/每 10 次记录，避免断网时刷屏。
    private var quotaFailureCount = 0
    private var lastLedgerErrorKey: String?
    /// 本地 SQLite 短暂 BUSY/LOCKED 时保留上一次成功列表，不能把“读不到”当成“没有暂停对话”。
    private var pausedReadFailed = false
    private var allReadFailed = false

    private lazy var screenLockMonitor = ScreenLockMonitor { [weak self] in
        Task { @MainActor in self?.handleScreenLockChange() }
    }

    init(codexHome: String = AppModel.defaultCodexHome(), readOnly: Bool = false) {
        self.codexHome = codexHome
        self.readOnly = readOnly
        self.manager = AppServerManager(codexHome: codexHome)
        self.reader = SQLiteReader(codexHome: codexHome)
        self.goalReader = GoalReader(codexHome: codexHome)
        self.engine = AutoContinueEngine(codexHome: codexHome)
        self.selectedThreadIds = Set(UserDefaults.standard.stringArray(forKey: "selectedThreadIds") ?? [])
        self.ignoredThreadIds = Set(UserDefaults.standard.stringArray(forKey: "ignoredThreadIds") ?? [])
        self.autoContinue = UserDefaults.standard.object(forKey: "autoContinue") as? Bool ?? true
        self.menuQuotaWindow = MenuQuotaWindow(preference: UserDefaults.standard.string(forKey: "menuQuotaWindow"))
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
        // 桌面端发现需在主线程完成；缓存给引擎，供后台 lsof 归属判断与 GUI 使用。
        if let desktop = CodexRuntime.discoverDesktopApp() {
            engine.desktopApp = desktop
            engine.desktopBundlePath = desktop.bundleURL.path
        }
        loadResetHistory()
        refreshRecoveryRecords()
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

    // MARK: - 面向界面的状态

    /// 菜单栏/面板顶部的整体状态。优先级：需处理 > 执行中 > 观察中 > 等待额度 > 待命。
    var guardianStatus: GuardianStatus {
        if connectionMode == "connecting" || connectionMode == "reconnecting" {
            return .connecting
        }
        if connectionMode == "none" { return .disconnected }
        let known = Set(pausedThreads.map(\.threadId)).union(allThreads.map(\.threadId))
        let selected = selectedThreadIds.intersection(known)
        guard !selected.isEmpty else { return .idle }
        let records = selected.compactMap { recoveryRecords[$0] }
        let attention = records.filter {
            $0.phase == .needsHuman || $0.phase == .failed || $0.phase == .blocked
        }.count
        if attention > 0 { return .needsAttention(count: attention) }
        let running = records.filter {
            $0.phase == .nativeRunning || $0.phase == .delivering ||
            $0.phase == .awaitingReceipt || $0.phase == .runningOurs
        }.count
        if running > 0 { return .running(count: running) }
        let watching = records.filter {
            $0.phase == .observingNative || $0.phase == .goalActivated ||
            $0.phase == .quotaConfirming
        }.count
        if watching > 0 { return .watching(count: watching) }
        let stopped = records.filter { $0.phase == .stopped }.count
        if stopped > 0 { return .stopped(count: stopped) }
        let pausedSelected = pausedThreads.filter { selected.contains($0.threadId) }
        if quotaStatus?.canAutoResume != true, !pausedSelected.isEmpty {
            return .waitingQuota(
                count: pausedSelected.count,
                resetsAt: quotaStatus?.blockingResetAt ?? quotaStatus?.main.primary?.resetsAt
            )
        }
        return .idle
    }

    /// 单个对话的展示状态。内部状态更细，普通用户只需看懂这一层。
    func taskPresentation(for threadId: String) -> TaskPresentation {
        let isPaused = pausedThreads.contains { $0.threadId == threadId }
        return TaskPresentation.from(
            record: recoveryRecords[threadId],
            goal: goalStatuses[threadId],
            isSelected: selectedThreadIds.contains(threadId),
            isPaused: isPaused,
            quotaWaiting: quotaStatus?.canAutoResume != true,
            liveTurnStatus: liveTurnStatuses[threadId]
        )
    }

    /// 已勾选任务（暂停在前，其他在后），供面板顶部固定展示。
    var selectedTaskPresentations: [(thread: PausedThread, presentation: TaskPresentation)] {
        var seen = Set<String>()
        var result: [(PausedThread, TaskPresentation)] = []
        for thread in pausedThreads + allThreads where selectedThreadIds.contains(thread.threadId) {
            guard seen.insert(thread.threadId).inserted else { continue }
            result.append((thread, taskPresentation(for: thread.threadId)))
        }
        return result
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
        // 启动时只补已选任务的标题/项目，不扫描全部历史。
        if !selectedThreadIds.isEmpty {
            Task { await refreshSelectedThreadSummariesAsync() }
        }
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
        // dispatchMain 不会驱动 RunLoop.main 的 Timer；无头模式直接做一次刷新。
        await performRefresh()
        // 等待用量返回（最多 20 秒）
        for _ in 0..<20 {
            if rateLimits != nil || connectionMode == "none" { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        print("mode=\(connectionMode)")
        print("cli=\(manager.resolvedBinaryPath ?? "nil")")
        print("cliVersion=\(connectedCLIVersion ?? "nil")")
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
        let outcome = await engine.continueWithPrompt(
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
        for task in recoveryObservers.values { task.cancel() }
        recoveryObservers.removeAll()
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
        connectedCLIVersion = nil
        do {
            let own = try manager.startOwnServer()
            do {
                let serverVersion = try await own.initialize()
                guard !isShuttingDown else {
                    own.close()
                    manager.stopOwnServer()
                    return false
                }
                connectedCLIVersion = serverVersion
                own.onTransportClosed = { [weak self] _ in
                    Task { @MainActor in
                        self?.handleConnectionFailure(AppServerClient.ClientError.closed)
                    }
                }
                client = own
                connectionMode = "own-server"
                resetReconnectState()
                let cli = manager.resolvedBinaryPath ?? "未知"
                let version = serverVersion ?? "未知版本"
                engine.desktopBundlePath = manager.desktopApp?.bundleURL.path
                engine.desktopApp = manager.desktopApp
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

    /// 自适应轮询：无任务时尽量少唤醒；临近额度重置时加快；
    /// 一次刷新完成后再安排下一次，避免恢复事务与轮询重叠。
    private func startPolling() {
        scheduleNextPoll(after: 0.2)
    }

    private func scheduleNextPoll(after delay: TimeInterval? = nil) {
        guard !isShuttingDown else { return }
        timer?.invalidate()
        let interval = delay ?? currentPollInterval()
        let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isShuttingDown else { return }
                await self.performRefresh()
                self.scheduleNextPoll()
            }
        }
        t.tolerance = min(5, interval * 0.2)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func currentPollInterval() -> TimeInterval {
        guard let quota = quotaStatus else { return 30 }
        if quota.canAutoResume {
            // 已看到第一次允许读：10 秒后再读一次即可确认，不必等 30 秒。
            if consecutiveAvailableReads > 0 && !quotaObservationConfirmed { return 10 }
            return selectedThreadIds.isEmpty ? 120 : 30
        }
        if let reset = quota.blockingResetAt ?? quota.main.primary?.resetsAt,
           Double(reset) - Date().timeIntervalSince1970 <= 300 {
            return 10
        }
        return 60
    }

    private func performRefresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        pollTick += 1
        if panelVisible || pollTick % 5 == 0 {
            accessibilityAuthorized = AppleScriptAutomation.hasAccessibilityPermission()
        }
        // 额度是最关键的信号：先读额度，再做可能被数据库 BUSY 拖慢的列表扫描。
        if let current = client {
            await refreshRateLimits(client: current)
        } else if !isConnecting && Date() >= nextReconnectAt {
            await connectAndBegin()
        }
        await refreshPausedThreadsAsync()
        if panelVisible {
            await refreshSelectedThreadSummariesAsync()
        }
        await refreshSelectedTurnStatusesAsync()
        await reconcileRecoveryRecordsAsync()
        // 完整列表只在选择页可见时按分钟刷新；概览页不扫描全部历史。
        if panelVisible, showingThreadChooser,
           Date().timeIntervalSince(lastAllThreadsRefresh) >= 45 {
            await refreshAllThreadsAsync()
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

    /// 立即刷新（屏幕解锁、用户操作等）；完成后重新安排下一次自适应轮询。
    func refreshNow() {
        Task { [weak self] in
            guard let self else { return }
            await self.performRefresh()
            self.scheduleNextPoll()
        }
    }

    /// 面板显示/关闭时调整刷新策略。概览页只刷新暂停列表和已选任务，
    /// 完整对话目录由选择页按需加载。
    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        if visible {
            Task {
                await refreshPausedThreadsAsync()
                await refreshSelectedThreadSummariesAsync()
                await refreshSelectedTurnStatusesAsync()
            }
        } else {
            showingThreadChooser = false
        }
        scheduleNextPoll(after: visible ? 1 : nil)
    }

    /// 进入选择页时才读取完整目录；离开后立即恢复轻量轮询。
    func setThreadChooserVisible(_ visible: Bool) {
        let effective = panelVisible && visible
        guard effective != showingThreadChooser else { return }
        showingThreadChooser = effective
        guard effective else { return }
        // 标记为刚刚刷新，避免紧接着的 1 秒轮询再次扫描同一份目录。
        lastAllThreadsRefresh = Date()
        Task { [weak self] in
            guard let self else { return }
            await self.refreshAllThreadsAsync()
        }
        scheduleNextPoll(after: 1)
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
        // 仅用于本机 UI 截图：注入一份可用的额度快照，不读取真实额度、不自动继续。
        if ProcessInfo.processInfo.environment["CODEXRESET_FAKE_QUOTA"] == "1" {
            applyFakeQuotaForScreenshots()
            return
        }
        do {
            let rl = try await client.requestDecoded("account/rateLimits/read", as: AccountRateLimits.self)
            rateLimits = rl
            lastError = nil
            reportedQuotaReadTimeout = false
            if quotaFailureCount > 0 {
                quotaFailureCount = 0
                appendLog("额度读取已恢复", "Usage reads recovered")
            }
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
            quotaFailureCount += 1
            if quotaFailureCount == 1 || quotaFailureCount % 10 == 0 {
                appendLog("读取用量失败（连续 \(quotaFailureCount) 次）: \(error)",
                          "Failed to read usage (consecutive \(quotaFailureCount)): \(error)")
            }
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

    /// 仅用于本机 UI 截图；生产环境不设置 CODEXRESET_FAKE_QUOTA。
    private func applyFakeQuotaForScreenshots() {
        guard rateLimits == nil else { return }
        let now = Int(Date().timeIntervalSince1970)
        let json = """
        {
          "rateLimits": {
            "primary": {"usedPercent": 45, "resetsAt": \(now + 3 * 3600), "windowDurationMins": 300},
            "secondary": {"usedPercent": 30, "resetsAt": \(now + 6 * 86400), "windowDurationMins": 10080},
            "planType": "plus"
          },
          "ordinaryUsageAllowed": true
        }
        """
        guard let data = json.data(using: .utf8),
              let snapshot = try? JSONDecoder().decode(AccountRateLimits.self, from: data) else {
            return
        }
        rateLimits = snapshot
        lastError = nil
        consecutiveAvailableReads = 2
        firstAvailableReadAt = Date().addingTimeInterval(-20)
        lastQuotaReadAt = Date()
        wasLimited = false
        isFakeQuota = true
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
        guard !readOnly else { return }
        guard let window = MenuQuotaWindow.fiveHours.window(in: rl.rateLimits),
              window.displayRemainingPercent != nil,
              let resetsAt = window.resetsAt,
              TimeInterval(resetsAt) > Date().timeIntervalSince1970,
              resetsAt != lastResetsAt else { return }
        // 5 小时窗口起点 = 下次重置时间 - 5h
        let windowStart = resetsAt - 5 * 3600
        appendResetEvent(windowStart: windowStart, nextResetAt: resetsAt, usedPercent: Double(window.usedPercent))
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
        guard !readOnly else { return }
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
    /// 运行中判断放在后台查询，避免每次列表刷新都在主线程打开 SQLite。
    private func updateIdleSleepPrevention() {
        guard !readOnly else {
            applyIdleSleepDecision(false)
            return
        }
        let monitoring = keepAwakeForSelectedTasks && autoContinue && !selectedThreadIds.isEmpty
        let hasPendingFailure = monitoring && pausedThreads.contains {
            selectedThreadIds.contains($0.threadId)
        }
        let sending = monitoring && isWorking
        guard monitoring else {
            applyIdleSleepDecision(false)
            return
        }
        if hasPendingFailure || sending {
            applyIdleSleepDecision(true)
            return
        }
        let selected = selectedThreadIds
        let home = codexHome
        idleSleepQueryGeneration += 1
        let generation = idleSleepQueryGeneration
        Task { [weak self] in
            let active = await Task.detached(priority: .utility) {
                SQLiteReader(codexHome: home).activeThreadIds(for: selected)
            }.value
            guard let self, generation == self.idleSleepQueryGeneration else { return }
            self.applyIdleSleepDecision(!active.isEmpty)
        }
    }

    private func applyIdleSleepDecision(_ shouldPrevent: Bool) {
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

    /// 兼容旧调用：后台读取，不阻塞主线程。
    func refreshAllThreads() {
        Task { await refreshAllThreadsAsync() }
    }

    /// 刷新「全部对话」列表与 Goal 状态（仅选择页需要）。
    /// 数据库短暂不可读时保留上一次成功结果。
    func refreshAllThreadsAsync() async {
        let home = codexHome
        let ignored = ignoredThreadIds
        let snapshot = await Task.detached(priority: .utility) {
            let reader = SQLiteReader(codexHome: home)
            let all = reader.allThreadsOrNil()
            let goals: Result<[String: GoalRecord], Error>
            do {
                goals = .success(try GoalReader(codexHome: home).all())
            } catch {
                goals = .failure(error)
            }
            return (all, goals)
        }.value

        if let all = snapshot.0 {
            allThreads = all.filter { !ignored.contains($0.threadId) }
            if allReadFailed {
                allReadFailed = false
                appendLog("全部对话列表已恢复可读", "All-chat list is readable again")
            }
        } else if !allReadFailed {
            allReadFailed = true
            appendLog("全部对话列表暂时不可读，保留上次结果",
                      "All-chat list temporarily unreadable; keeping the last result")
        }
        switch snapshot.1 {
        case .success(let goals):
            goalStatuses = goals.mapValues { $0.status }
            goalReadError = nil
        case .failure(let error):
            goalStatuses = [:]
            goalReadError = "\(error)"
        }
        lastAllThreadsRefresh = Date()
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
        cancelRecoveryObserver(thread.threadId)
        recoveryJournal.clear(threadId: thread.threadId)
        refreshRecoveryRecords()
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
        cancelRecoveryObserver(thread.threadId)
        recoveryJournal.clear(threadId: thread.threadId)
        refreshRecoveryRecords()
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

    // MARK: - 自动继续（原生优先）

    func autoContinueIfNeeded(quota: QuotaStatus? = nil) async {
        guard !readOnly, !isFakeQuota else { return }
        guard autoContinue, !selectedThreadIds.isEmpty, !autoContinueRunning else { return }
        guard let quota = quota ?? quotaStatus, quota.canAutoResume, quotaObservationConfirmed else { return }
        guard goalReadError == nil else {
            appendLog("Goal 数据库暂时不可读，暂停自动恢复: \(goalReadError ?? "")",
                      "Goal database is unreadable; auto-resume paused")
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
        await refreshPausedThreadsAsync()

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
            if recoveryObservers[paused.threadId] != nil { continue }
            if let until = draftCooldowns[paused.threadId], Date() < until { continue }

            if let stale = recoveryJournal.record(threadId: paused.threadId),
               stale.failedTurnId != failedTurnId {
                // 同一线程出现了新的额度失败轮次；旧记录不再适用。
                recoveryJournal.pruneThread(threadId: paused.threadId, keeping: failedTurnId)
            }
            if let record = recoveryJournal.record(threadId: paused.threadId),
               record.failedTurnId == failedTurnId {
                switch record.phase {
                case .delivering, .awaitingReceipt, .runningOurs, .nativeRunning,
                     .turnFinished, .goalCompleted, .needsHuman, .stopped:
                    continue
                case .failed:
                    switch resumeRetries.decision(threadId: paused.threadId,
                                                  failedTurnId: failedTurnId) {
                    case .wait:
                        continue
                    case .exhausted:
                        if resumeRetries.markExhaustedNotified(
                            threadId: paused.threadId, failedTurnId: failedTurnId
                        ) {
                            notify(title: "Codex 自动恢复已停止",
                                   body: "「\(paused.title)」连续 \(ResumeRetryTracker.maxAttempts) 次未能完成恢复，已停止自动重试。")
                        }
                        continue
                    case .ready(let attempt):
                        if attempt > 1 {
                            appendLog("「\(paused.title)」重试 \(attempt - 1)/\(ResumeRetryTracker.maxRetries)",
                                      "Retry \(attempt - 1)/\(ResumeRetryTracker.maxRetries) for \(paused.title)")
                        }
                    }
                case .waitingQuota, .quotaConfirming, .observingNative, .goalActivated, .blocked:
                    // 重新评估；条件可能已经解除，或重启后 observer 任务不存在。
                    break
                }
            }

            let signals = await recoverySignals(for: paused, failedTurnId: failedTurnId,
                                                intent: .automatic)
            let plan = RecoveryPolicy.plan(signals)
            await execute(plan, for: paused, failedTurnId: failedTurnId,
                          auto: true, signals: signals)
        }
    }

    /// 手动「恢复所选任务」：Goal 对话走原生 Goal 恢复，普通对话发送自定义指令。
    func manualContinue() async {
        await manualRecover(intent: .automatic)
    }

    /// 手动「发送自定义指令」：明确的新 Prompt 语义，对所选对话逐个发送。
    func manualSendPrompt() async {
        await manualRecover(intent: .sendPrompt)
    }

    private func manualRecover(intent: RecoveryIntent) async {
        guard !readOnly, !isFakeQuota else {
            appendLog("截图模式：不执行真实恢复/发送", "Screenshot mode: no real recovery or send")
            return
        }
        guard !isWorking, !autoContinueRunning else {
            appendLog("已有恢复操作在进行，忽略重复点击", "Recovery already running; ignoring duplicate click")
            return
        }
        guard let quota = quotaStatus, quota.canAutoResume else {
            appendLog("额度尚未恢复，未发送（手动操作同样遵守额度许可）",
                      "Quota is not available; nothing was sent (manual actions respect the quota gate)")
            notify(title: "CodexReset", body: "额度尚未恢复，未发送。恢复后可再试。")
            return
        }
        if intent == .sendPrompt,
           continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendLog("指令为空，未发送", "Command is empty; nothing was sent")
            notify(title: "CodexReset", body: "指令为空，未发送。请填写指令或点「恢复默认」。")
            return
        }
        await refreshPausedThreadsAsync()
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
            // 用户显式操作：解除草稿退避，立即重新评估。
            draftCooldowns.removeValue(forKey: paused.threadId)
            let failedTurnId = paused.failedTurnId ?? ""
            if intent == .sendPrompt {
                await sendPrompt(paused, failedTurnId: failedTurnId,
                                 intent: .sendPrompt, auto: false)
                continue
            }
            let signals = await recoverySignals(for: paused, failedTurnId: failedTurnId,
                                                intent: .automatic)
            let plan = RecoveryPolicy.plan(signals)
            await execute(plan, for: paused, failedTurnId: failedTurnId,
                          auto: false, signals: signals)
        }
    }

    // MARK: - 信号与执行

    /// 后台读取最新 turn；返回 (turn, readable)。
    private static func readLatestTurn(codexHome: String, threadId: String) async
        -> (turn: TurnSnapshot?, readable: Bool) {
        await Task.detached(priority: .utility) {
            let reader = SQLiteReader(codexHome: codexHome)
            switch reader.latestTurnLookup(threadId: threadId) {
            case .found(let snapshot): return (snapshot, true)
            case .none: return (nil, true)
            case .unavailable: return (nil, false)
            }
        }.value
    }

    private static func readGoal(codexHome: String, threadId: String) async
        -> (status: GoalStatus?, readable: Bool) {
        await Task.detached(priority: .utility) {
            do {
                return (try GoalReader(codexHome: codexHome)
                    .read(threadId: threadId)?.status, true)
            } catch {
                return (nil, false)
            }
        }.value
    }

    private func recoverySignals(for paused: PausedThread,
                                 failedTurnId: String,
                                 intent: RecoveryIntent) async -> RecoverySignals {
        let lookup = await Self.readLatestTurn(codexHome: codexHome, threadId: paused.threadId)
        // 决策必须使用最新 Goal 状态；缓存只服务于界面徽标。
        let goal = await Self.readGoal(codexHome: codexHome, threadId: paused.threadId)
        let owner = await engine.probeWriterOwner(client: client, threadId: paused.threadId)
        return RecoverySignals(
            intent: intent,
            quotaAllowed: quotaStatus?.canAutoResume == true,
            quotaConfirmed: quotaObservationConfirmed,
            commandIsEmpty: continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            goalStatus: goal.status,
            goalReadable: goal.readable,
            latestTurn: lookup.turn,
            latestTurnReadable: lookup.readable,
            failedTurnId: failedTurnId.isEmpty ? nil : failedTurnId,
            writerOwner: owner,
            screenLocked: ScreenLockMonitor.isSessionLocked(),
            accessibilityGranted: accessibilityAuthorized,
            desktopRunning: manager.desktopApp != nil || CodexRuntime.discoverDesktopApp() != nil
        )
    }

    private func execute(_ plan: RecoveryPlan,
                         for paused: PausedThread,
                         failedTurnId: String,
                         auto: Bool,
                         signals: RecoverySignals) async {
        let threadId = paused.threadId
        let owner = signals.writerOwner
        switch plan {
        case .waitForQuota:
            journalUpdate(threadId, failedTurnId, .waitingQuota, owner: owner,
                          note: "额度未恢复")
        case .waitForQuotaConfirmation:
            journalUpdate(threadId, failedTurnId, .quotaConfirming, owner: owner,
                          note: "等待第二次额度确认")
        case .alreadyActive(let detail):
            noteOnce("active:\(threadId):\(signals.latestTurn?.turnId ?? "")", detail)
            recordHandled(threadId, failedTurnId)
            let turnId = signals.latestTurn?.turnId
            let ownsTurn = turnId.map {
                recoveryJournal.record(threadId: threadId)?.ourTurnIds.contains($0) ?? false
            } ?? false
            journalUpdate(threadId, failedTurnId,
                          ownsTurn ? .runningOurs : .nativeRunning,
                          owner: ownsTurn ? .ours : owner,
                          nativeTurnId: turnId,
                          note: ownsTurn ? "本 App 此前已投递，turn 正在执行" : detail)
            cancelRecoveryObserver(threadId)
            if let turn = signals.latestTurn {
                startFollowTurnChain(threadId: threadId, failedTurnId: failedTurnId,
                                     initial: turn, ownsTurn: ownsTurn)
            }
        case .alreadyMovedOn(let detail):
            noteOnce("moved:\(threadId):\(failedTurnId)", detail)
            recordHandled(threadId, failedTurnId)
            journalUpdate(threadId, failedTurnId, .turnFinished, owner: owner, note: detail)
        case .notRecoverable(let detail):
            noteOnce("blocked:\(threadId):\(failedTurnId):\(detail)", detail)
            recordHandled(threadId, failedTurnId)
            journalUpdate(threadId, failedTurnId, .needsHuman, owner: owner, note: detail)
        case .observeNative(let observation):
            startNativeObserver(threadId: threadId, failedTurnId: failedTurnId,
                                observation: observation)
        case .activateGoalAndObserve(let observation):
            journalUpdate(threadId, failedTurnId, .delivering, owner: owner,
                          note: "通过官方接口恢复 Goal")
            let result = await engine.activateGoalOnly(client: client, threadId: threadId)
            switch result {
            case .activated, .alreadyActive:
                goalStatuses[threadId] = .active
                journalUpdate(threadId, failedTurnId, .goalActivated, owner: owner,
                              note: "Goal 已恢复为 active，等待当前所有者续跑")
                startNativeObserver(threadId: threadId, failedTurnId: failedTurnId,
                                    observation: observation)
            case .failed(let reason):
                journalUpdate(threadId, failedTurnId, .needsHuman, owner: owner, note: reason)
                noteOnce("goalactfail:\(threadId):\(failedTurnId)", "Goal 恢复失败：\(reason)")
            }
        case .recoverGoalNatively:
            journalUpdate(threadId, failedTurnId, .delivering, owner: owner,
                          note: "通过官方 Goal continuation 恢复")
            let result = await engine.startNativeGoal(
                client: client, threadId: threadId, failedTurnId: failedTurnId
            )
            switch result {
            case .started(let turnId, let detail):
                recordHandled(threadId, failedTurnId)
                goalStatuses[threadId] = .active
                appendLog("「\(paused.title)」已由 Codex Goal 原生续跑（turn \(turnId)）",
                          "\(paused.title) resumed by the native Codex Goal continuation (turn \(turnId))")
                journalUpdate(threadId, failedTurnId, .nativeRunning, owner: .ours,
                              nativeTurnId: turnId, note: detail)
                startFollowTurnChain(threadId: threadId, failedTurnId: failedTurnId,
                                     initial: TurnSnapshot(threadId: threadId, turnId: turnId,
                                                           status: "inProgress", errorJson: nil))
                // startNativeGoal 成功后线程仍由本 App 加载；必须监控并在空闲后释放写锁。
                if let client {
                    engine.monitorTurnCompletion(client: client, threadId: threadId,
                                                 turnId: turnId)
                }
            case .noTurn(let reason):
                journalUpdate(threadId, failedTurnId, .failed, owner: owner, note: reason)
                noteOnce("goalnoturn:\(threadId):\(failedTurnId)", reason)
                resumeRetries.recordAttempt(threadId: threadId, failedTurnId: failedTurnId)
            case .deferred(let reason):
                journalUpdate(threadId, failedTurnId, .observingNative, owner: owner, note: reason)
                startNativeObserver(threadId: threadId, failedTurnId: failedTurnId,
                                    observation: .conservative)
            case .failed(let reason):
                journalUpdate(threadId, failedTurnId, .failed, owner: owner, note: reason)
                noteOnce("goalfail:\(threadId):\(failedTurnId)", "Goal 恢复失败：\(reason)")
                resumeRetries.recordAttempt(threadId: threadId, failedTurnId: failedTurnId)
            }
        case .sendPromptViaServer:
            await sendPrompt(paused, failedTurnId: failedTurnId, intent: .automatic, auto: auto)
        case .observeThenGUIPrompt:
            if auto {
                startNativeObserver(threadId: threadId, failedTurnId: failedTurnId,
                                    observation: .desktopGoal, promptAfterGrace: 30)
            } else {
                await sendPrompt(paused, failedTurnId: failedTurnId, intent: .sendPrompt, auto: false)
            }
        case .blocked(let reason):
            // 非终态：条件解除后（填写指令、关闭草稿、授权、其他进程释放锁）
            // 下一轮会自动重新评估，不要求用户重新勾选。
            journalUpdate(threadId, failedTurnId, .blocked, owner: owner,
                          note: reason.message)
            noteOnce("block:\(threadId):\(failedTurnId):\(reason)", reason.message)
        }
    }

    private func sendPrompt(_ paused: PausedThread,
                            failedTurnId: String,
                            intent: RecoveryIntent,
                            auto: Bool) async {
        guard !continueCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appendLog("指令为空，未发送：\(paused.title)", "Command is empty; not sent: \(paused.title)")
            journalUpdate(paused.threadId, failedTurnId, .needsHuman,
                          owner: .unknown, note: "指令为空")
            return
        }
        isWorking = true
        let owner = await engine.probeWriterOwner(client: client, threadId: paused.threadId)
        journalUpdate(paused.threadId, failedTurnId, .delivering, owner: owner,
                      note: auto ? "自动发送自定义指令" : "手动发送自定义指令")
        appendLog("\(auto ? "自动" : "手动")发送指令：\(paused.title)",
                  "\(auto ? "Auto" : "Manual") sending prompt: \(paused.title)")
        let outcome = await engine.continueWithPrompt(
            client: client,
            threadId: paused.threadId,
            failedTurnId: failedTurnId.isEmpty ? nil : failedTurnId,
            command: continueCommand,
            fallbackToGUI: true
        )
        isWorking = false
        applyPromptOutcome(outcome, paused: paused,
                           failedTurnId: failedTurnId.isEmpty ? nil : failedTurnId,
                           auto: auto)
    }

    private func applyPromptOutcome(_ outcome: ResumeOutcome,
                                    paused: PausedThread,
                                    failedTurnId: String?,
                                    auto: Bool) {
        switch outcome.kind {
        case .confirmed:
            recordHandled(paused.threadId, failedTurnId)
            journalUpdate(paused.threadId, failedTurnId ?? "", .runningOurs,
                          owner: .ours, ourTurnId: outcome.turnId,
                          note: "CodexReset 已投递，turn 已确认")
            if let failedTurnId, let turnId = outcome.turnId {
                startFollowTurnChain(
                    threadId: paused.threadId,
                    failedTurnId: failedTurnId,
                    initial: TurnSnapshot(threadId: paused.threadId, turnId: turnId,
                                          status: "inProgress", errorJson: nil),
                    ownsTurn: true
                )
            }
            notify(title: "Codex 已继续", body: "已对「\(paused.title)」发送「\(continueCommand)」")
        case .deliveredTurnFailed:
            recordHandled(paused.threadId, failedTurnId)
            journalUpdate(paused.threadId, failedTurnId ?? "", .failed,
                          owner: .ours, ourTurnId: outcome.turnId, note: outcome.detail)
            notify(title: "Codex 已收到指令，但执行未成功",
                   body: "「\(paused.title)」\n\(outcome.detail)")
        case .uncertain:
            recordHandled(paused.threadId, failedTurnId)
            journalUpdate(paused.threadId, failedTurnId ?? "", .failed,
                          owner: .unknown, note: outcome.detail)
            notify(title: "Codex 发送结果未确认",
                   body: "「\(paused.title)」\n\(outcome.detail)\n已停止自动重试。请人工确认后手动继续。")
        case .deferredLocked, .deferredBusy, .deferredDraft:
            if outcome.kind == .deferredDraft {
                draftCooldowns[paused.threadId] = Date().addingTimeInterval(300)
            }
            journalUpdate(paused.threadId, failedTurnId ?? "", .blocked,
                          owner: .unknown, note: outcome.detail)
            appendLog("「\(paused.title)」暂缓：\(outcome.detail)",
                      "\(paused.title) deferred: \(outcome.detail)")
        case .notSent:
            if let failedTurnId, outcome.claimed {
                let attempts = resumeRetries.trackedFailures.first {
                    $0.threadId == paused.threadId && $0.failedTurnId == failedTurnId
                }?.attempts ?? 1
                if attempts >= ResumeRetryTracker.maxAttempts {
                    notify(title: "Codex 自动恢复已停止",
                           body: "「\(paused.title)」连续 \(attempts) 次未能提交，已停止自动重试。\n\(outcome.detail)")
                    recordHandled(paused.threadId, failedTurnId)
                    journalUpdate(paused.threadId, failedTurnId, .failed,
                                  owner: .unknown, note: outcome.detail)
                } else {
                    journalUpdate(paused.threadId, failedTurnId, .failed,
                                  owner: .unknown, note: outcome.detail)
                    appendLog("「\(paused.title)」未提交，已记录 claim（\(attempts)/\(ResumeRetryTracker.maxAttempts)）：\(outcome.detail)",
                              "\(paused.title) not submitted (claim \(attempts)/\(ResumeRetryTracker.maxAttempts)): \(outcome.detail)")
                }
            } else if client != nil, let failedTurnId {
                let attempts = resumeRetries.recordAttempt(
                    threadId: paused.threadId, failedTurnId: failedTurnId
                )
                journalUpdate(paused.threadId, failedTurnId, .failed,
                              owner: .unknown, note: outcome.detail)
                if attempts >= ResumeRetryTracker.maxAttempts {
                    notify(title: "Codex 自动恢复已停止",
                           body: "「\(paused.title)」连续 \(attempts) 次未能提交，已停止自动重试。\n\(outcome.detail)")
                    recordHandled(paused.threadId, failedTurnId)
                } else {
                    appendLog("「\(paused.title)」未发送，已记录第 \(attempts)/\(ResumeRetryTracker.maxAttempts) 次尝试：\(outcome.detail)",
                              "\(paused.title) not sent (attempt \(attempts)/\(ResumeRetryTracker.maxAttempts)): \(outcome.detail)")
                }
            } else {
                journalUpdate(paused.threadId, failedTurnId ?? "", .failed,
                              owner: .unknown, note: outcome.detail)
                appendLog("「\(paused.title)」未发送：\(outcome.detail)",
                          "\(paused.title) not sent: \(outcome.detail)")
            }
        case .needsHuman:
            recordHandled(paused.threadId, failedTurnId)
            journalUpdate(paused.threadId, failedTurnId ?? "", .needsHuman,
                          owner: .unknown, note: outcome.detail)
            notify(title: "Codex 自动恢复需要人工处理",
                   body: "「\(paused.title)」\n\(outcome.detail)")
        }
    }

    // MARK: - 原生恢复观察

    /// 观察目标线程是否出现非本 App 发起的 turn。
    /// - 桌面端持有 Goal：只观察，给原生续跑留出窗口；
    /// - 普通对话（promptAfterGrace）：宽限期后仍无新 turn，才进入 GUI 投递；
    /// - 任何时刻额度再次不可用都会退出观察。
    private func startNativeObserver(threadId: String,
                                     failedTurnId: String,
                                     observation: NativeObservation,
                                     promptAfterGrace: TimeInterval? = nil) {
        guard recoveryObservers[threadId] == nil else { return }
        let startedAt = Date()
        let graceDeadline = promptAfterGrace.map { startedAt.addingTimeInterval($0) }
        let observedOwner: WriterOwner
        switch observation {
        case .desktopGoal: observedOwner = .desktop
        case .otherOwner: observedOwner = .otherAgent
        case .conservative: observedOwner = .unknown
        }
        journalUpdate(threadId, failedTurnId, .observingNative,
                      owner: observedOwner,
                      note: observation == .desktopGoal
                        ? "等待 Codex 原生恢复（桌面端持有对话）"
                        : "等待安全条件或原生恢复")

        let task = Task { [weak self] in
            guard let self else { return }
            let hardDeadline = startedAt.addingTimeInterval(6 * 3600)
            while !Task.isCancelled && Date() < hardDeadline {
                if let quota = self.quotaStatus, !quota.canAutoResume {
                    self.journalUpdate(threadId, failedTurnId, .waitingQuota,
                                       owner: .unknown, note: "额度再次不可用")
                    self.recoveryObservers.removeValue(forKey: threadId)
                    return
                }
                let lookup = await Self.readLatestTurn(codexHome: self.codexHome, threadId: threadId)
                if lookup.readable, let turn = lookup.turn, turn.turnId != failedTurnId {
                    self.recordHandled(threadId, failedTurnId)
                    let goal = await Self.readGoal(codexHome: self.codexHome, threadId: threadId)
                    let detail = goal.status == .complete
                        ? "Codex 原生恢复，Goal 已报告完成"
                        : "检测到新的 turn（非本 App 发起），判定为 Codex 原生/用户恢复"
                    self.appendLog("「\(self.title(for: threadId))」\(detail)（turn \(turn.turnId)）",
                                   detail + " (turn \(turn.turnId))")
                    self.journalUpdate(threadId, failedTurnId, .nativeRunning,
                                       owner: .unknown, nativeTurnId: turn.turnId, note: detail)
                    await self.followTurnChain(threadId: threadId, failedTurnId: failedTurnId,
                                               initial: turn, ownsTurn: false)
                    self.recoveryObservers.removeValue(forKey: threadId)
                    return
                }
                if let deadline = graceDeadline, Date() >= deadline {
                    self.recoveryObservers.removeValue(forKey: threadId)
                    await self.performPromptAfterGrace(threadId: threadId,
                                                       failedTurnId: failedTurnId)
                    return
                }
                let elapsed = Date().timeIntervalSince(startedAt)
                let interval: UInt64
                if elapsed < 120 { interval = 2_000_000_000 }
                else if elapsed < 600 { interval = 10_000_000_000 }
                else { interval = 60_000_000_000 }
                try? await Task.sleep(nanoseconds: interval)
            }
            if !Task.isCancelled {
                self.journalUpdate(threadId, failedTurnId, .needsHuman,
                                   owner: .unknown, note: "长时间未观察到原生恢复")
            }
            self.recoveryObservers.removeValue(forKey: threadId)
        }
        recoveryObservers[threadId] = task
    }

    /// 宽限期结束：重新核对写入权，仍适合投递才发送自定义 Prompt。
    private func performPromptAfterGrace(threadId: String, failedTurnId: String) async {
        guard let paused = (pausedThreads + allThreads).first(where: { $0.threadId == threadId }) else {
            return
        }
        let signals = await recoverySignals(for: paused,
                                            failedTurnId: failedTurnId,
                                            intent: .automatic)
        guard signals.writerOwner == .desktop else {
            await execute(RecoveryPolicy.plan(signals), for: paused,
                          failedTurnId: failedTurnId, auto: false, signals: signals)
            return
        }
        guard !signals.screenLocked else {
            journalUpdate(threadId, failedTurnId, .needsHuman,
                          owner: .desktop, note: BlockReason.screenLocked.message)
            return
        }
        guard signals.accessibilityGranted else {
            journalUpdate(threadId, failedTurnId, .needsHuman,
                          owner: .desktop, note: BlockReason.accessibilityMissing.message)
            notifyNeedAccessibility()
            return
        }
        await sendPrompt(paused, failedTurnId: failedTurnId, intent: .automatic, auto: true)
    }

    /// 在后台跟随一个已检测到的 turn 链（用于启动时就已在执行的对话）。
    private func startFollowTurnChain(threadId: String,
                                      failedTurnId: String,
                                      initial: TurnSnapshot,
                                      ownsTurn: Bool = false) {
        guard recoveryObservers[threadId] == nil else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.followTurnChain(threadId: threadId,
                                       failedTurnId: failedTurnId,
                                       initial: initial,
                                       ownsTurn: ownsTurn)
            self.recoveryObservers.removeValue(forKey: threadId)
        }
        recoveryObservers[threadId] = task
    }

    private func cancelRecoveryObserver(_ threadId: String) {
        recoveryObservers.removeValue(forKey: threadId)?.cancel()
    }

    /// 跟随 turn 链：Goal 可能连续启动多轮；连续 30 秒没有活动 turn 才判定本轮结束。
    private func followTurnChain(threadId: String,
                                 failedTurnId: String,
                                 initial: TurnSnapshot,
                                 ownsTurn: Bool) async {
        var current = initial
        var idleSince: Date?
        let deadline = Date().addingTimeInterval(6 * 3600)
        while !Task.isCancelled && Date() < deadline {
            let lookup = await Self.readLatestTurn(codexHome: codexHome, threadId: threadId)
            if lookup.readable, let turn = lookup.turn {
                if turn.turnId != current.turnId {
                    current = turn
                    idleSince = nil
                    journalUpdate(threadId, failedTurnId,
                                  ownsTurn ? .runningOurs : .nativeRunning,
                                  owner: ownsTurn ? .ours : .unknown,
                                  nativeTurnId: turn.turnId,
                                  note: ownsTurn ? "CodexReset 已发送，Codex 继续执行"
                                                 : "Goal 继续执行下一轮")
                } else if RecoveryPolicy.isActive(turn.status) {
                    current = turn
                    idleSince = nil
                } else {
                    current = turn
                    if idleSince == nil { idleSince = Date() }
                    if Date().timeIntervalSince(idleSince!) >= 30 {
                        if current.status.lowercased() == "failed" {
                            let quota = QuotaError.isUsageLimit(current.errorJson ?? "")
                            if quota { goalStatuses[threadId] = .usageLimited }
                            journalUpdate(threadId, failedTurnId,
                                          quota ? .waitingQuota : .failed,
                                          owner: .unknown,
                                          note: quota
                                            ? "额度再次耗尽，等待下一轮恢复"
                                            : "最近一轮执行失败（非额度）")
                            return
                        }
                        let goal = await Self.readGoal(codexHome: codexHome, threadId: threadId)
                        if goal.status == .complete {
                            goalStatuses[threadId] = .complete
                            journalUpdate(threadId, failedTurnId, .goalCompleted,
                                          owner: .unknown, note: "Goal 已完成")
                        } else {
                            journalUpdate(threadId, failedTurnId, .turnFinished,
                                          owner: .unknown, note: "最近一轮已结束")
                        }
                        return
                    }
                }
            }
            // 执行中的长 turn 不需要 5 秒级刷新；空闲结算窗口才加快。
            let interval: UInt64 = RecoveryPolicy.isActive(current.status)
                ? 10_000_000_000 : 5_000_000_000
            try? await Task.sleep(nanoseconds: interval)
        }
    }

    private func journalUpdate(_ threadId: String,
                               _ failedTurnId: String,
                               _ phase: RecoveryPhase,
                               owner: WriterOwner,
                               nativeTurnId: String? = nil,
                               ourTurnId: String? = nil,
                               note: String? = nil) {
        guard !failedTurnId.isEmpty else { return }
        recoveryJournal.update(threadId: threadId,
                               failedTurnId: failedTurnId,
                               phase: phase,
                               writerOwner: ownerString(owner),
                               nativeTurnId: nativeTurnId,
                               ourTurnId: ourTurnId,
                               note: note)
        refreshRecoveryRecords()
    }

    private func ownerString(_ owner: WriterOwner) -> String {
        switch owner {
        case .ours: return "ours"
        case .desktop: return "desktop"
        case .otherAgent: return "otherAgent"
        case .none: return "none"
        case .unknown: return "unknown"
        }
    }

    private func noteOnce(_ key: String, _ detail: String) {
        guard notedRecoveryStates.insert(key).inserted else { return }
        appendLog(detail, detail)
    }

    private func title(for threadId: String) -> String {
        (pausedThreads + allThreads).first(where: { $0.threadId == threadId })?.title
            ?? String(threadId.prefix(8))
    }

    /// 后台刷新暂停列表（避免在主线程做 SQLite 查询）。
    func refreshPausedThreadsAsync() async {
        let home = codexHome
        let paused = await Task.detached(priority: .userInitiated) {
            SQLiteReader(codexHome: home).usageLimitedThreadsOrNil()
        }.value
        if let paused {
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

    /// 只补齐已勾选任务的标题/项目和 Goal 状态。概览页不再为几条任务扫描上千条历史。
    private func refreshSelectedThreadSummariesAsync() async {
        let ids = Array(selectedThreadIds)
        guard !ids.isEmpty else { return }
        let home = codexHome
        let snapshot = await Task.detached(priority: .utility) {
            let summaries = SQLiteReader(codexHome: home).threadSummaries(ids: ids)
            let goals: Result<[String: GoalRecord], Error>
            do {
                goals = .success(try GoalReader(codexHome: home).all())
            } catch {
                goals = .failure(error)
            }
            return (summaries, goals)
        }.value

        if let summaries = snapshot.0, !summaries.isEmpty {
            var merged = allThreads
            var changed = false
            for summary in summaries {
                if let index = merged.firstIndex(where: { $0.threadId == summary.threadId }) {
                    if merged[index].title != summary.title || merged[index].cwd != summary.cwd {
                        merged[index] = summary
                        changed = true
                    }
                } else {
                    merged.append(summary)
                    changed = true
                }
            }
            if changed { allThreads = merged }
        }

        // 只更新已选任务，避免为了 UI 判定 Goal 而读取整份线程目录。
        if case .success(let goals) = snapshot.1 {
            var updated = goalStatuses
            for threadId in ids {
                if let goal = goals[threadId] {
                    updated[threadId] = goal.status
                } else {
                    updated.removeValue(forKey: threadId)
                }
            }
            if updated != goalStatuses { goalStatuses = updated }
        }
    }

    /// 读取已勾选线程的最新 turn 状态，供没有恢复记录时展示「Codex 正在执行/已结束」。
    private func refreshSelectedTurnStatusesAsync() async {
        let selected = selectedThreadIds
        guard !selected.isEmpty else {
            if !liveTurnStatuses.isEmpty { liveTurnStatuses = [:] }
            return
        }
        let home = codexHome
        let statuses = await Task.detached(priority: .utility) {
            let reader = SQLiteReader(codexHome: home)
            var result: [String: String] = [:]
            for threadId in selected {
                if case .found(let turn) = reader.latestTurnLookup(threadId: threadId) {
                    result[threadId] = turn.status
                }
            }
            return result
        }.value
        if statuses != liveTurnStatuses {
            liveTurnStatuses = statuses
        }
    }

    private func refreshRecoveryRecords() {
        var latest: [String: RecoveryRecord] = [:]
        for record in recoveryJournal.all() {
            if let existing = latest[record.threadId],
               existing.updatedAt >= record.updatedAt { continue }
            latest[record.threadId] = record
        }
        if latest != recoveryRecords {
            recoveryRecords = latest
        }
    }

    /// 应用重启/观察任务意外丢失后，核对「执行中」记录是否仍然成立。
    /// 不发送任何消息；只把已结束的生命周期收敛为完成状态，并补建观察任务。
    private func reconcileRecoveryRecordsAsync() async {
        for record in recoveryRecords.values where selectedThreadIds.contains(record.threadId) {
            guard record.phase == .nativeRunning || record.phase == .runningOurs else { continue }
            let lookup = await Self.readLatestTurn(codexHome: codexHome, threadId: record.threadId)
            guard lookup.readable else { continue }
            if let turn = lookup.turn, RecoveryPolicy.isActive(turn.status) {
                if recoveryObservers[record.threadId] == nil {
                    startFollowTurnChain(threadId: record.threadId,
                                         failedTurnId: record.failedTurnId,
                                         initial: turn,
                                         ownsTurn: record.phase == .runningOurs)
                }
            } else {
                let goal = await Self.readGoal(codexHome: codexHome, threadId: record.threadId)
                journalUpdate(record.threadId, record.failedTurnId,
                              goal.status == .complete ? .goalCompleted : .turnFinished,
                              owner: owner(from: record.writerOwner),
                              note: "恢复生命周期已结束")
            }
        }
    }

    private func owner(from value: String) -> WriterOwner {
        switch value {
        case "ours": return .ours
        case "desktop": return .desktop
        case "otherAgent": return .otherAgent
        case "none": return .none
        default: return .unknown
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
        for task in recoveryObservers.values { task.cancel() }
        recoveryObservers.removeAll()
        for threadId in selectedThreadIds {
            guard let record = recoveryJournal.record(threadId: threadId),
                  !record.phase.isTerminal else { continue }
            journalUpdate(threadId, record.failedTurnId, .stopped, owner: .unknown,
                          note: "用户已停止自动续跑；Codex 中已运行的任务不会中断")
        }
        appendLog("已停止自动续跑（已在 Codex 中运行的 turn 不会被强行中断）",
                  "Stopped automatic continuation (an already-running Codex turn is not interrupted)")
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
        guard !readOnly else { return }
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
        let cliVersion = connectedCLIVersion ?? "未知"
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
