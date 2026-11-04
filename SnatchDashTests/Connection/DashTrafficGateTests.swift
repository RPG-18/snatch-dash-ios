import Testing
@testable import SnatchDash

@Suite(.timeLimit(.minutes(1)))
struct DashTrafficGateTests {
    @Test func closingPausedGateCancelsPendingTrafficPermanently() async {
        let gate = DashTrafficGate()
        gate.setPaused(true)
        let pending = Task { try await gate.wait() }
        gate.close()
        await #expect(throws: CancellationError.self) { try await pending.value }
        gate.setPaused(false)
        await #expect(throws: CancellationError.self) { try await gate.wait() }
    }

    @Test func pausedGateRejectsSynchronousSocketAttempt() throws {
        let gate = DashTrafficGate()
        gate.setPaused(true)
        var attempted = false

        let paused = try gate.performSocketAttempt {
            attempted = true
        }
        if case .performed = paused {
            Issue.record("A paused gate performed the socket attempt")
        }
        #expect(!attempted)

        gate.setPaused(false)
        let resumed = try gate.performSocketAttempt {
            attempted = true
        }
        if case .paused = resumed {
            Issue.record("A resumed gate rejected the socket attempt")
        }
        #expect(attempted)
    }
}
