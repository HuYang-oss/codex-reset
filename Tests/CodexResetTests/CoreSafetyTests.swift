import Foundation
import Testing
import SQLite3
@testable import CodexReset

@Suite("Quota, Goal, receipt and persistence safety")
struct CoreSafetyTests {
    @Test("Backend permission is the authoritative auto-resume gate")
    func quotaGate() throws {
        let available = try decodeQuota("""
        {
          "ordinaryUsageAllowed": true,
          "rateLimits": {
            "limitId": "codex",
            "primary": {"usedPercent": 20, "resetsAt": 1000, "windowDurationMins": 300},
            "secondary": {"usedPercent": 30, "resetsAt": 2000, "windowDurationMins": 10080},
            "rateLimitReachedType": "none",
            "spendControlReached": false
          },
          "rateLimitsByLimitId": {
            "codex": {
              "limitId": "codex",
              "primary": {"usedPercent": 20, "resetsAt": 1000, "windowDurationMins": 300},
              "secondary": {"usedPercent": 30, "resetsAt": 2000, "windowDurationMins": 10080},
              "rateLimitReachedType": "none",
              "spendControlReached": false
            }
          }
        }
        """)
        #expect(QuotaStatus(available).canAutoResume)
        #expect(QuotaStatus(available).remainingPercent == 70)

        let waiting = try decodeQuota("""
        {
          "ordinaryUsageAllowed": false,
          "rateLimits": {
            "limitId": "codex",
            "primary": {"usedPercent": 100, "resetsAt": 1000},
            "rateLimitReachedType": "rate_limit_reached"
          }
        }
        """)
        #expect(QuotaStatus(waiting).isLimited)
        #expect(!QuotaStatus(waiting).canAutoResume)

        let unknown = try decodeQuota("""
        {"rateLimits": {"limitId": "codex", "primary": {"usedPercent": 10}}}
        """)
        #expect(!QuotaStatus(unknown).canAutoResume)

        let weekly = try decodeQuota("""
        {
          "ordinaryUsageAllowed": true,
          "rateLimits": {
            "limitId": "codex",
            "primary": {"usedPercent": 10},
            "secondary": {"usedPercent": 100, "resetsAt": 5000}
          }
        }
        """)
        #expect(QuotaStatus(weekly).isLimited)
        #expect(QuotaStatus(weekly).blockingResetAt == 5000)

        let spend = try decodeQuota("""
        {
          "ordinaryUsageAllowed": true,
          "rateLimits": {"limitId": "codex", "primary": {"usedPercent": 10}, "spendControlReached": true}
        }
        """)
        #expect(QuotaStatus(spend).isLimited)

        let individual = try decodeQuota("""
        {
          "ordinaryUsageAllowed": true,
          "rateLimits": {
            "limitId": "codex",
            "primary": {"usedPercent": 10},
            "individualLimit": {"limit": "100", "remainingPercent": 0, "resetsAt": 9000, "used": "100"}
          }
        }
        """)
        #expect(QuotaStatus(individual).isLimited)
        #expect(QuotaStatus(individual).blockingResetAt == 9000)

        let extraBucket = try decodeQuota("""
        {
          "ordinaryUsageAllowed": true,
          "rateLimits": {"limitId": "codex", "primary": {"usedPercent": 10}},
          "rateLimitsByLimitId": {
            "codex": {"limitId": "codex", "primary": {"usedPercent": 10}},
            "other": {"limitId": "other", "rateLimitReachedType": "workspace_owner_usage_limit_reached"}
          }
        }
        """)
        #expect(QuotaStatus(extraBucket).isLimited)
    }

    @Test("Menu bar defaults to the 5-hour quota and keeps distinct windows")
    func menuQuotaWindow() throws {
        let limits = try decodeQuota("""
        {"rateLimits":{"primary":{"usedPercent": 45},"secondary":{"usedPercent": 30}}}
        """).rateLimits
        #expect(MenuQuotaWindow(preference: nil) == .fiveHours)
        #expect(MenuQuotaWindow(preference: "legacy") == .fiveHours)
        #expect(MenuQuotaWindow(preference: nil).remainingPercent(in: limits) == 55)
        #expect(MenuQuotaWindow(preference: "weekly").remainingPercent(in: limits) == 70)
        #expect(MenuQuotaWindow.weekly.remainingPercent(in: nil) == nil)

        let swapped = try decodeQuota("""
        {"rateLimits":{
            "primary":{"usedPercent":30,"windowDurationMins":10080},
            "secondary":{"usedPercent":45,"windowDurationMins":300}
        }}
        """).rateLimits
        #expect(MenuQuotaWindow.fiveHours.remainingPercent(in: swapped) == 55)
        #expect(MenuQuotaWindow.weekly.remainingPercent(in: swapped) == 70)

        let missing = try decodeQuota("""
        {"rateLimits":{"primary":{"usedPercent":45,"windowDurationMins":10080}}}
        """).rateLimits
        #expect(MenuQuotaWindow.fiveHours.remainingPercent(in: missing) == nil)
        #expect(MenuQuotaWindow.weekly.remainingPercent(in: missing) == 55)
    }

    @MainActor
    @Test("Menu quota preference round-trips through the app model")
    func menuQuotaPreferenceRoundTrip() {
        let key = "menuQuotaWindow"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }

        defaults.removeObject(forKey: key)
        let initial = AppModel(readOnly: true)
        #expect(initial.menuQuotaWindow == .fiveHours)
        initial.menuQuotaWindow = .weekly
        #expect(AppModel(readOnly: true).menuQuotaWindow == .weekly)
    }

    @Test("Malformed quota is unavailable and cannot authorize recovery")
    func malformedQuota() throws {
        let invalid = try decodeQuota("""
        {"ordinaryUsageAllowed": true, "rateLimits": {
            "primary": {"usedPercent": -100},
            "individualLimit": {"limit": "100", "remainingPercent": -9223372036854775808,
                                "resetsAt": 1000, "used": "100"}
        }}
        """)
        let quota = QuotaStatus(invalid)
        #expect(quota.main.primary?.displayRemainingPercent == nil)
        #expect(!quota.canAutoResume)

        let absent = try decodeQuota("""
        {"ordinaryUsageAllowed": true, "rateLimits": {}}
        """)
        #expect(MenuQuotaWindow.fiveHours.remainingPercent(in: absent.rateLimits) == nil)
        #expect(QuotaStatus(absent).canAutoResume)
    }

    @Test("Goal reader maps usage_limited and rejects missing databases")
    func goalReader() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let empty = try GoalReader(codexHome: home.path).all()
        #expect(empty.isEmpty)

        try executeSQL(at: home.appendingPathComponent("goals_1.sqlite"), """
            CREATE TABLE thread_goals (
                thread_id TEXT PRIMARY KEY NOT NULL, goal_id TEXT NOT NULL, objective TEXT NOT NULL,
                status TEXT NOT NULL, token_budget INTEGER, tokens_used INTEGER NOT NULL DEFAULT 0,
                time_used_seconds INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL
            );
            INSERT INTO thread_goals VALUES ('thread-1','goal-1','objective','usage_limited',NULL,10,0,1,2);
            """)
        let record = try #require(try GoalReader(codexHome: home.path).read(threadId: "thread-1"))
        #expect(record.status == .usageLimited)
        #expect(record.status.canAutoResume)
        #expect(!GoalStatus.active.canAutoResume)
    }

    @Test("Retry tracker waits, persists, and exhausts boundedly")
    func retryTracker() throws {
        let suite = "CodexResetCoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let tracker = ResumeRetryTracker(defaults: defaults, capacity: 10)

        #expect(tracker.decision(threadId: "t", failedTurnId: "f", now: now) == .ready(attempt: 1))
        tracker.recordAttempt(threadId: "t", failedTurnId: "f", now: now)
        #expect(tracker.decision(threadId: "t", failedTurnId: "f", now: now.addingTimeInterval(1)) == .wait)
        #expect(tracker.decision(threadId: "t", failedTurnId: "f", now: now.addingTimeInterval(31)) == .ready(attempt: 2))

        tracker.recordAttempt(threadId: "t", failedTurnId: "f", now: now.addingTimeInterval(31))
        tracker.recordAttempt(threadId: "t", failedTurnId: "f", now: now.addingTimeInterval(62))
        tracker.recordAttempt(threadId: "t", failedTurnId: "f", now: now.addingTimeInterval(93))
        #expect(tracker.decision(threadId: "t", failedTurnId: "f", now: now.addingTimeInterval(200)) == .exhausted)
        #expect(tracker.markExhaustedNotified(threadId: "t", failedTurnId: "f"))
        #expect(!tracker.markExhaustedNotified(threadId: "t", failedTurnId: "f"))

        let relaunched = ResumeRetryTracker(defaults: defaults, capacity: 10)
        #expect(relaunched.decision(threadId: "t", failedTurnId: "f", now: now.addingTimeInterval(200)) == .exhausted)
        relaunched.clear(threadId: "t", failedTurnId: "f")
        #expect(relaunched.trackedFailures.isEmpty)
    }

    @Test("Deleting a thread clears its handled-failure and retry ledgers")
    func threadLedgerCleanup() throws {
        let suite = "CodexResetDeleteLedger.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let handled = HandledFailures(defaults: defaults, maxEntries: 10)
        handled.record(threadId: "t", failedTurnId: "f1")
        handled.record(threadId: "t", failedTurnId: "f2")
        handled.record(threadId: "other", failedTurnId: "f3")
        handled.remove(threadId: "t")
        #expect(!handled.contains(threadId: "t", failedTurnId: "f1"))
        #expect(!handled.contains(threadId: "t", failedTurnId: "f2"))
        #expect(handled.contains(threadId: "other", failedTurnId: "f3"))

        let tracker = ResumeRetryTracker(defaults: defaults, capacity: 10)
        tracker.recordAttempt(threadId: "t", failedTurnId: "f1")
        tracker.recordAttempt(threadId: "other", failedTurnId: "f3")
        tracker.clear(threadId: "t")
        #expect(!tracker.trackedFailures.contains { $0.threadId == "t" })
        #expect(tracker.trackedFailures.contains { $0.threadId == "other" })
    }

    @Test("Delivery receipt detects a new user message in history")
    func historyReceipt() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let history = home.appendingPathComponent("thread_history_1.sqlite")
        let state = home.appendingPathComponent("state_5.sqlite")
        try executeSQL(at: history, """
            CREATE TABLE thread_items (thread_id TEXT, rollout_ordinal INTEGER, item_type TEXT, item_json TEXT);
            INSERT INTO thread_items VALUES ('thread-1', 10, 'userMessage', '{"content":[{"text":"old task"}]}');
            """)
        try executeSQL(at: state, """
            CREATE TABLE threads (id TEXT, rollout_path TEXT);
            INSERT INTO threads VALUES ('thread-1', '');
            """)

        let receipt = DeliveryReceipt(codexHome: home.path)
        let baseline = try receipt.capture(threadId: "thread-1")
        #expect(baseline.userMessageOrdinal == 10)
        let before = try receipt.received(threadId: "thread-1", command: "继续", after: baseline)
        #expect(!before)

        try executeSQL(at: history, """
            INSERT INTO thread_items VALUES ('thread-1', 11, 'userMessage', '{"content":[{"text":"继续"}]}');
            """)
        let after = try receipt.received(threadId: "thread-1", command: "继续", after: baseline)
        #expect(after)
    }

    @Test("Activity log persists with private permissions and prunes old files")
    func activityLog() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ActivityLogStore(directoryURL: root, retentionDays: 7)
        let now = Date()
        try store.append(StoredLogEntry(timestamp: now.addingTimeInterval(-1), zh: "一", en: "one"), now: now)
        try store.append(StoredLogEntry(timestamp: now, zh: "二", en: "two"), now: now)
        let recent = try store.recent(limit: 10, now: now)
        #expect(recent.count == 2)
        #expect(recent.last?.zh == "二")

        let file = try #require(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "jsonl" })
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)

        let old = root.appendingPathComponent("activity-2020-01-01.jsonl")
        FileManager.default.createFile(atPath: old.path, contents: Data())
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                              ofItemAtPath: old.path)
        try store.prune(now: now)
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    @Test("Usage history deduplicates the same 5h window")
    func usageHistoryDedup() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = Date(timeIntervalSince1970: 1_800_018_000)
        let a = UsageResetEvent(windowStart: start, nextResetAt: reset, usedPercent: 100,
                                detectedAt: reset.addingTimeInterval(-10))
        let b = UsageResetEvent(windowStart: start.addingTimeInterval(1),
                                nextResetAt: reset.addingTimeInterval(1), usedPercent: 100,
                                detectedAt: reset)
        let older = UsageResetEvent(windowStart: start.addingTimeInterval(-18_000),
                                    nextResetAt: reset.addingTimeInterval(-18_000), usedPercent: 80)
        let result = UsageHistory.deduplicated([b, a, older])
        #expect(result.count == 2)
        #expect(result.first?.id == b.id)
        #expect(result.last?.id == older.id)
    }

    @Test("GUI composer candidate filter rejects search fields and upper-half text")
    func composerCandidate() {
        let window = CGRect(x: 0, y: 0, width: 900, height: 900)
        #expect(GUIContinuation.isComposerCandidate(
            role: "AXTextArea", enabled: true,
            frame: CGRect(x: 100, y: 800, width: 700, height: 40), windowFrame: window
        ))
        #expect(!GUIContinuation.isComposerCandidate(
            role: "AXTextField", enabled: true,
            frame: CGRect(x: 100, y: 800, width: 700, height: 40), windowFrame: window
        ))
        #expect(!GUIContinuation.isComposerCandidate(
            role: "AXTextArea", enabled: true,
            frame: CGRect(x: 100, y: 100, width: 700, height: 40), windowFrame: window
        ))
        #expect(!GUIContinuation.isComposerCandidate(
            role: "AXTextArea", enabled: true,
            frame: CGRect(x: 100, y: 800, width: 80, height: 40), windowFrame: window
        ))
    }

    @Test("Search and title normalization")
    func searchAndTitles() {
        let thread = PausedThread(threadId: "t", title: "示例工作台", cwd: "/Users/example/project",
                                  recoveryHint: nil, failedAt: 0, failedTurnId: nil)
        #expect(ThreadSearch.matches(thread, query: "工作台"))
        #expect(ThreadSearch.matches(thread, query: "PROJECT"))
        #expect(!ThreadSearch.matches(thread, query: "unrelated"))
        #expect(ChatTitleIdentity.normalized("## My request: 修复") == "my request: 修复")
        #expect(ChatTitleIdentity.matches(windowTitle: "ChatGPT - 双 Agent 工作台", expected: "双 Agent 工作台"))
        #expect(ChatTitleIdentity.equivalent("# 继续", "继续"))
    }

    private func decodeQuota(_ json: String) throws -> AccountRateLimits {
        try JSONDecoder().decode(AccountRateLimits.self, from: Data(json.utf8))
    }

    private func executeSQL(at url: URL, _ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "CoreSafetyTests", code: 1)
        }
        defer { sqlite3_close(db) }
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &message)
        defer { if let message { sqlite3_free(message) } }
        guard result == SQLITE_OK else {
            let details = message.map { String(cString: $0) } ?? "Unknown SQLite error"
            throw NSError(domain: "CoreSafetyTests", code: Int(result),
                          userInfo: [NSLocalizedDescriptionKey: details])
        }
    }
}
