import Testing
@testable import CodexReset

@Suite("Reconnect and identifier safety")
struct ResilienceTests {
    @Test("Backoff grows and is capped")
    func backoff() {
        #expect(ReconnectPolicy.delay(forAttempt: 0) == 5)
        #expect(ReconnectPolicy.delay(forAttempt: 1) == 5)
        #expect(ReconnectPolicy.delay(forAttempt: 2) == 10)
        #expect(ReconnectPolicy.delay(forAttempt: 3) == 20)
        #expect(ReconnectPolicy.delay(forAttempt: 4) == 40)
        #expect(ReconnectPolicy.delay(forAttempt: 5) == 60)
        #expect(ReconnectPolicy.delay(forAttempt: 20) == 60)
    }

    @Test("Thread IDs reject path and script metacharacters")
    func threadIDValidation() {
        #expect(ThreadID.isValid("01a2b3c4-d5e6-7788-99aa-bbccddeeff00"))
        #expect(ThreadID.isValid("thread_123"))
        #expect(!ThreadID.isValid(""))
        #expect(!ThreadID.isValid("../thread"))
        #expect(!ThreadID.isValid("thread/../../etc"))
        #expect(!ThreadID.isValid("thread?x=1"))
        #expect(!ThreadID.isValid("thread\n"))
        #expect(!ThreadID.isValid(String(repeating: "a", count: 129)))
    }

    @Test("Idle sleep manager is idempotent")
    @MainActor
    func idleSleepManagerIdempotent() {
        let manager = IdleSleepManager()
        defer { manager.stop() }
        #expect(!manager.isActive)
        #expect(manager.setActive(true))
        #expect(manager.isActive)
        #expect(!manager.setActive(true))
        #expect(manager.setActive(false))
        #expect(!manager.isActive)
        #expect(!manager.setActive(false))
    }
}
