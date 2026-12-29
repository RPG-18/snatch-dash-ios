import Foundation

/// Coordinates app-owned changes to the archive directory with all ride readers.
actor MapAccess {
    static let shared = MapAccess()

    fileprivate enum Kind { case reader, writer }

    final class Lease: Sendable {
        private let access: MapAccess
        private let kind: Kind

        fileprivate init(access: MapAccess, kind: Kind) {
            self.access = access
            self.kind = kind
        }

        deinit {
            Task { [access, kind] in await access.release(kind) }
        }
    }

    private struct Waiter {
        let id: UUID
        let kind: Kind
        let continuation: CheckedContinuation<Lease, any Error>
    }

    private let onReaderWait: @Sendable () -> Void
    private var readers = 0
    private var writing = false
    private var waiters: [Waiter] = []

    init(onReaderWait: @escaping @Sendable () -> Void = {}) {
        self.onReaderWait = onReaderWait
    }

    func acquireReader() async throws -> Lease {
        try await acquire(.reader, onWait: onReaderWait)
    }

    /// Keep the lease alive through the synchronous commit. Check cancellation before mutating files.
    func acquireWriter(onWait: @Sendable () -> Void = {}) async throws -> Lease {
        try await acquire(.writer, onWait: onWait)
    }

    func withWriter<Result: Sendable>(_ commit: @Sendable () throws -> Result) async throws -> Result {
        let lease = try await acquireWriter()
        defer { withExtendedLifetime(lease) {} }
        try Task.checkCancellation()
        return try commit()
    }

    private func acquire(_ kind: Kind, onWait: @Sendable () -> Void) async throws -> Lease {
        try Task.checkCancellation()
        if waiters.isEmpty, canGrant(kind) { return grant(kind) }

        let id = UUID()
        let lease: Lease = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if waiters.isEmpty, canGrant(kind) {
                    continuation.resume(returning: grant(kind))
                } else {
                    waiters.append(Waiter(id: id, kind: kind, continuation: continuation))
                    onWait()
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        try Task.checkCancellation()
        return lease
    }

    private func canGrant(_ kind: Kind) -> Bool {
        !writing && (kind == .reader || readers == 0)
    }

    private func grant(_ kind: Kind) -> Lease {
        switch kind {
        case .reader: readers += 1
        case .writer: writing = true
        }
        return Lease(access: self, kind: kind)
    }

    private func release(_ kind: Kind) {
        switch kind {
        case .reader: readers -= 1
        case .writer: writing = false
        }
        admitWaiters()
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        admitWaiters()
    }

    private func admitWaiters() {
        // A writer at the front stops new readers from indefinitely delaying its commit.
        while let next = waiters.first, canGrant(next.kind) {
            waiters.removeFirst()
            next.continuation.resume(returning: grant(next.kind))
        }
    }
}
