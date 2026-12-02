import Foundation
import Testing
@testable import CodexReset

@Suite("Recovery lifecycle journal")
struct RecoveryJournalTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let name = "codexreset.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, name)
    }

    @Test("Records are keyed by thread and failed turn and persist across instances")
    func persistence() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }

        let journal = RecoveryJournal(defaults: defaults)
        journal.update(threadId: "t1", failedTurnId: "turn-a", phase: .observingNative,
                       writerOwner: "desktop", note: "waiting")
        journal.update(threadId: "t1", failedTurnId: "turn-b", phase: .needsHuman,
                       writerOwner: "otherAgent", note: "draft")

        let reloaded = RecoveryJournal(defaults: defaults)
        let latest = reloaded.record(threadId: "t1")
        #expect(latest?.failedTurnId == "turn-b")
        #expect(latest?.phase == .needsHuman)
        #expect(reloaded.all().count == 2)
    }

    @Test("Updating the same phase does not rewrite or duplicate")
    func idempotentUpdate() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let journal = RecoveryJournal(defaults: defaults)
        let first = journal.update(threadId: "t1", failedTurnId: "turn",
                                   phase: .observingNative, writerOwner: "desktop")
        let second = journal.update(threadId: "t1", failedTurnId: "turn",
                                    phase: .observingNative, writerOwner: "desktop")
        #expect(first.updatedAt == second.updatedAt)
        #expect(journal.all().count == 1)
    }

    @Test("Pruning keeps only the current failed turn for a thread")
    func pruneThread() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let journal = RecoveryJournal(defaults: defaults)
        journal.update(threadId: "t1", failedTurnId: "a", phase: .waitingQuota)
        journal.update(threadId: "t1", failedTurnId: "b", phase: .waitingQuota)
        journal.update(threadId: "t2", failedTurnId: "c", phase: .waitingQuota)
        journal.pruneThread(threadId: "t1", keeping: "b")
        let keys = Set(journal.all().map(\.key))
        #expect(keys == ["t1:b", "t2:c"])
    }

    @Test("Clearing a thread removes every failed turn for it")
    func clearThread() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let journal = RecoveryJournal(defaults: defaults)
        journal.update(threadId: "t1", failedTurnId: "a", phase: .waitingQuota)
        journal.update(threadId: "t1", failedTurnId: "b", phase: .waitingQuota)
        journal.update(threadId: "t2", failedTurnId: "c", phase: .waitingQuota)
        journal.clear(threadId: "t1")
        #expect(journal.all().map(\.threadId) == ["t2"])
    }

    @Test("Our turn IDs are kept bounded and queryable")
    func ourTurnIds() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let journal = RecoveryJournal(defaults: defaults)
        for index in 0..<12 {
            journal.update(threadId: "t1", failedTurnId: "turn", phase: .runningOurs,
                           ourTurnId: "our-\(index)")
        }
        let record = journal.record(threadId: "t1")
        #expect(record?.ourTurnIds.count == 8)
        #expect(record?.ourTurnIds.last == "our-11")
    }
}
