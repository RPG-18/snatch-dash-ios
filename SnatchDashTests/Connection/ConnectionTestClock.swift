import Foundation
import os

@testable import SnatchDash

/// Test-only synchronous time snapshot; all waiter mutation is protected by one lock.
final class ConnectionTestClock: Sendable {
    private struct Waiter {
        var deadline: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }
    private struct State {
        var now: Duration = .zero
        var waiters: [UUID: Waiter] = [:]
        var cancelled: Set<UUID> = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let sleeps: AsyncStream<Duration>
    private let announcements: AsyncStream<Duration>.Continuation

    init() {
        (sleeps, announcements) = AsyncStream.makeStream()
    }

    var timing: DashTiming {
        DashTiming(
            now: { self.state.withLock { $0.now } },
            sleep: { try await self.sleep($0) },
            date: { Date(timeIntervalSince1970: 0) }
        )
    }

    private func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelled = state.withLock { state in
                    if state.cancelled.remove(id) != nil { return true }
                    state.waiters[id] = Waiter(deadline: state.now + duration, continuation: continuation)
                    return false
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    announcements.yield(duration)
                }
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, any Error>? = self.state.withLock { state in
                if let waiter = state.waiters.removeValue(forKey: id) { return waiter.continuation }
                state.cancelled.insert(id)
                return nil
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func advance(_ duration: Duration) {
        let ready = state.withLock { state in
            state.now += duration
            let ids = state.waiters.filter { $0.value.deadline <= state.now }.map(\.key)
            return ids.compactMap { state.waiters.removeValue(forKey: $0)?.continuation }
        }
        for continuation in ready { continuation.resume() }
    }

    func jumpWithoutWaking(_ duration: Duration) {
        state.withLock { $0.now += duration }
    }
}
