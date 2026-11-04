import Foundation

enum DashTrafficAttempt<Result> {
    case paused
    case performed(Result)
}

/// Stops new datagrams while the selected Wi-Fi link is being revalidated.
/// Ordinary backgrounding does not pause this gate; only an explicit validation does.
///
/// The lock is also held for each nonblocking socket attempt. A completed pause
/// transition therefore forms a barrier after every attempt already accepted by the
/// kernel and before every attempt that has not started yet.
// Safety: the lock protects all mutable state and waiter continuations; the optional
// Debug callback is immutable. This can become a Mutex-backed value once the deployment
// target permits Synchronization.Mutex.
final class DashTrafficGate: @unchecked Sendable {
    private let lock = NSLock()
    private var paused = false
    private var closed = false
    private var nextWaiterIdentifier: UInt64 = 0
    private var waiters: [UInt64: CheckedContinuation<Void, any Error>] = [:]

    #if DEBUG
        private let onBlocked: (@Sendable () -> Void)?

        init(onBlocked: (@Sendable () -> Void)? = nil) {
            self.onBlocked = onBlocked
        }
    #else
        init() {}
    #endif

    func setPaused(_ value: Bool) {
        let pending: [CheckedContinuation<Void, any Error>] = lock.withLock {
            guard !closed else { return [] }
            paused = value
            guard !value else { return [] }
            let pending = Array(waiters.values)
            waiters.removeAll(keepingCapacity: true)
            return pending
        }
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async throws {
        try Task.checkCancellation()
        let identifier = lock.withLock {
            let identifier = nextWaiterIdentifier
            nextWaiterIdentifier &+= 1
            return identifier
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var result: Swift.Result<Void, any Error>?
                #if DEBUG
                    var blockedCallback: (@Sendable () -> Void)?
                #endif

                lock.lock()
                if Task.isCancelled || closed {
                    result = .failure(CancellationError())
                } else if !paused {
                    result = .success(())
                } else {
                    waiters[identifier] = continuation
                    #if DEBUG
                        blockedCallback = onBlocked
                    #endif
                }
                lock.unlock()

                #if DEBUG
                    blockedCallback?()
                #endif
                switch result {
                case .success:
                    continuation.resume()
                case let .failure(error):
                    continuation.resume(throwing: error)
                case nil:
                    break
                }
            }
        } onCancel: {
            self.cancel(identifier)
        }
    }

    /// Executes one synchronous nonblocking send attempt atomically with pausing.
    /// The body MUST NOT wait for readiness or perform blocking I/O.
    func performSocketAttempt<Result>(
        _ body: () throws -> Result
    ) throws -> DashTrafficAttempt<Result> {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            throw CancellationError()
        }
        guard !paused else {
            return .paused
        }
        return .performed(try body())
    }

    func close() {
        let pending: [CheckedContinuation<Void, any Error>] = lock.withLock {
            guard !closed else { return [] }
            closed = true
            let pending = Array(waiters.values)
            waiters.removeAll(keepingCapacity: false)
            return pending
        }
        for waiter in pending {
            waiter.resume(throwing: CancellationError())
        }
    }

    private func cancel(_ identifier: UInt64) {
        let continuation = lock.withLock {
            waiters.removeValue(forKey: identifier)
        }
        continuation?.resume(throwing: CancellationError())
    }
}
