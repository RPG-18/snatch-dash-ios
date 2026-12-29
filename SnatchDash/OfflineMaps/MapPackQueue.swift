import Foundation

extension MapPackManager {
    func restore() async throws {
        try store.prepare()
        let active = await transfer.activeAttempts()
        let saved = try store.load()
        let recovery: (known: Set<UUID>, hasReceipt: Bool)
        if saved.commit != nil {
            let lease = try await access.acquireWriter()
            defer { withExtendedLifetime(lease) {} }
            recovery = try restoreJournal(store.resolving(saved), active: active)
        } else {
            recovery = try restoreJournal(saved, active: active)
        }
        for attempt in active.subtracting(recovery.known) { await transfer.cancel(attemptID: attempt) }
        try store.discardOrphans(keeping: recovery.known)
        try refreshInventory(forceNotification: true)
        if recovery.hasReceipt { removeCompletionReceipt() }
        if let op = journal.operations.first(where: { $0.phase.occupiesTransferSlot }),
            let attempt = op.attemptID, case .install(let allowsCellular) = op.command
        {
            observeConnectivity(attempt: attempt, allowsCellular: allowsCellular)
        }
        let events = transfer.events
        eventReader = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.receive(event)
            }
        }
    }

    private func restoreJournal(
        _ saved: MapPackJournal, active: Set<UUID>
    ) throws -> (known: Set<UUID>, hasReceipt: Bool) {
        let receipt = try store.loadReceipt()
        var next = saved
        if let receipt,
            let index = next.operations.firstIndex(where: {
                $0.id == receipt.operation.id && $0.attemptID == receipt.attempt && $0.phase.occupiesTransferSlot
                    && $0.code == receipt.operation.code && $0.command == receipt.operation.command
            })
        {
            next.operations[index] = receipt.operation
        }
        var known: Set<UUID> = []
        for index in next.operations.indices {
            var op = next.operations[index]
            if op.phase.isTerminal {
                next.operations[index].resumeData = nil
                next.operations[index].verifiedIdentity = nil
                continue
            }
            if let attempt = op.attemptID {
                let file = MapTransfer.stagedURL(for: attempt, in: store.staging)
                if op.phase.occupiesTransferSlot {
                    if active.contains(attempt) {
                        op.phase = .transferring
                        known.insert(attempt)
                    } else if try MapPackStore.stageExists(file) {
                        op.phase = .verifying
                        known.insert(attempt)
                    } else if op.resumeData != nil, !op.resumed {
                        op.phase = .queued
                    } else {
                        op.phase = .failed(.interrupted)
                    }
                } else if op.phase == .verifying || op.phase == .waitingForReaders {
                    if let identity = try MapPackStore.identity(file) {
                        if op.phase == .waitingForReaders, let verified = op.verifiedIdentity {
                            if verified == identity {
                                known.insert(attempt)
                            } else {
                                op.phase = .failed(.integrity)
                            }
                        } else {
                            op.phase = .verifying
                            known.insert(attempt)
                        }
                    } else {
                        op.phase = .failed(.interrupted)
                    }
                }
            } else if case .install = op.command, op.phase == .waitingForReaders || op.phase == .verifying {
                op.phase = .failed(.interrupted)
            }
            if op.phase != .waitingForReaders { op.verifiedIdentity = nil }
            if op.resumed || op.phase != .queued { op.resumeData = nil }
            next.operations[index] = op
        }
        try persist(next)
        return (known, receipt != nil)
    }

    func drive() {
        guard storageError == nil, journal.commit == nil, pendingCompletion == nil, pendingRemovalConflict == nil
        else { return }
        for op in journal.operations where jobs[op.id] == nil {
            switch op.phase {
            case .verifying, .waitingForReaders, .retrying:
                jobs[op.id] = Task { [weak self] in await self?.runJob(op) }
            default: break
            }
        }
        guard cancellingTransfers == 0, !journal.operations.contains(where: { $0.phase.occupiesTransferSlot }) else {
            return
        }
        for op in journal.operations where op.phase == .queued {
            do {
                try beginTransfer(op)
                return
            } catch {
                fail(op.id, error)
                if storageError != nil { return }
            }
        }
    }

    private func runJob(_ op: MapPackOperation) async {
        defer {
            jobs[op.id] = nil
            drive()
        }
        guard storageError == nil, isCurrent(op) else { return }
        switch op.phase {
        case .verifying: await verify(op)
        case .waitingForReaders: await commit(op)
        case .retrying(let reason): await retry(op, reason: reason)
        default: break
        }
    }

    func isCurrent(_ op: MapPackOperation) -> Bool {
        guard !Task.isCancelled, let current = operation(op.id) else { return false }
        return current.phase == op.phase && current.attemptID == op.attemptID
    }

    private func beginTransfer(_ op: MapPackOperation) throws {
        guard let region = op.region, case .install(let allowsCellular) = op.command else {
            throw MapPackFailure.notInCatalog
        }
        try capacity(region.size)
        let attempt = UUID()
        let resumeData = op.resumeData
        try transition(op.id) {
            $0.attemptID = attempt
            $0.verifiedIdentity = nil
            $0.phase = .transferring
            $0.receivedBytes = 0
            $0.resumed = resumeData != nil
            $0.resumeData = nil
        }
        do {
            try transfer.start(
                attemptID: attempt, url: region.url(relativeTo: base), allowsCellularAccess: allowsCellular,
                resumeData: resumeData)
            observeConnectivity(attempt: attempt, allowsCellular: allowsCellular)
        } catch MapTransfer.Failure.resumeConflict {
            try prepareRetry(op.id, reason: .resumeConflict)
            drive()
        }
    }

    private func observeConnectivity(attempt: UUID, allowsCellular: Bool) {
        stopConnectivity()
        let paths = transfer.connectivity(allowsCellular: allowsCellular)
        connectivityJob = Task { [weak self] in
            for await available in paths {
                guard let self, !Task.isCancelled else { return }
                await self.updateConnectivity(attempt: attempt, available: available)
            }
        }
    }

    func stopConnectivity() {
        connectivityJob?.cancel()
        connectivityJob = nil
    }

    private func transferIndex(_ attempt: UUID) -> Int? {
        journal.operations.firstIndex { $0.attemptID == attempt && $0.phase.occupiesTransferSlot }
    }

    private func updateConnectivity(attempt: UUID, available: Bool) {
        guard pendingCompletion?.attempt != attempt, let index = transferIndex(attempt) else { return }
        let phase: MapPackOperation.Phase = available ? .transferring : .waitingForNetwork
        guard journal.operations[index].phase != phase else { return }
        journal.operations[index].phase = phase
        notify()
    }

    private func receive(_ event: MapTransfer.Event) async {
        switch event {
        case .progress(let attempt, let received, _):
            guard pendingCompletion?.attempt != attempt, let index = transferIndex(attempt) else { return }
            if received > journal.operations[index].receivedBytes {
                journal.operations[index].phase = .transferring
            }
            journal.operations[index].receivedBytes = received
            notify()
        case .completed(let attempt, let result):
            guard pendingCompletion?.attempt != attempt else { return }
            guard transferIndex(attempt) != nil else {
                acknowledgeLateCompletion(attempt)
                return
            }
            stopConnectivity()
            pendingCompletion = (attempt, result)
            do {
                try persistPendingCompletion()
            } catch {
                return
            }
            drive()
        case .backgroundEventsFinished(let barrier):
            await flushBeforeBackgroundFinish()
            await finishBackground(barrier)
        }
    }

    private func acknowledgeLateCompletion(_ attempt: UUID) {
        transfer.acknowledgeCompletion(attemptID: attempt)
        if !journal.operations.contains(where: { $0.attemptID == attempt && !$0.phase.isTerminal }) {
            discard(attempt)
        }
    }

    private func flushBeforeBackgroundFinish() async {
        guard let attempt = pendingCompletion?.attempt, receiptedAttempt != attempt else { return }
        let clock = ContinuousClock()
        if backgroundFlushDeadline?.attempt != attempt {
            backgroundFlushDeadline = (attempt, clock.now.advanced(by: backgroundFlushTimeout))
        }
        guard let deadline = backgroundFlushDeadline?.deadline else { return }
        while pendingCompletion?.attempt == attempt, receiptedAttempt != attempt, !Task.isCancelled,
            clock.now < deadline
        {
            do {
                if try persistPendingCompletion() {
                    try refreshInventory()
                    drive()
                }
                return
            } catch {
                guard receiptedAttempt != attempt else { return }
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else { return }
                do {
                    try await Task.sleep(for: min(.milliseconds(250), remaining))
                } catch {
                    return
                }
            }
        }
    }

    @discardableResult
    func persistPendingCompletion() throws -> Bool {
        guard let (attempt, result) = pendingCompletion else { return true }
        guard let index = transferIndex(attempt) else {
            pendingCompletion = nil
            backgroundFlushDeadline = nil
            acknowledgeLateCompletion(attempt)
            return cleanReceipt(for: attempt)
        }
        let op = Self.completedOperation(journal.operations[index], result: result)
        do {
            try transition(op.id) { $0 = op }
        } catch {
            if receiptedAttempt != attempt {
                do {
                    try store.saveReceipt(MapCompletionReceipt(attempt: attempt, operation: op))
                    receiptedAttempt = attempt
                } catch {
                    // The journal error remains visible; keep the transfer unacknowledged.
                }
            }
            throw error
        }
        pendingCompletion = nil
        backgroundFlushDeadline = nil
        switch op.phase {
        case .failed, .retrying: discard(attempt)
        default: break
        }
        transfer.acknowledgeCompletion(attemptID: attempt)
        return cleanReceipt(for: attempt)
    }

    private func cleanReceipt(for attempt: UUID) -> Bool {
        guard receiptedAttempt == attempt else { return true }
        receiptedAttempt = nil
        return removeCompletionReceipt()
    }

    @discardableResult
    private func removeCompletionReceipt() -> Bool {
        do {
            try store.removeReceipt()
            return true
        } catch {
            reportStorageError(error)
            return false
        }
    }

    private static func completedOperation(
        _ operation: MapPackOperation, result: Result<URL, MapTransfer.Failure>
    ) -> MapPackOperation {
        var op = operation
        switch result {
        case .success:
            op.phase = .verifying
        case .failure(.resumeConflict):
            setPhase(.retrying(.resumeConflict), of: &op)
        case .failure(.interrupted(_, let data?)) where !op.resumed:
            op.resumeData = data
            op.phase = .queued
        case .failure(let failure):
            setPhase(.failed(Self.failure(failure)), of: &op)
        }
        return op
    }

    private func verify(_ op: MapPackOperation) async {
        guard let region = op.region, let attempt = op.attemptID else {
            fail(op.id, MapPackFailure.integrity)
            return
        }
        let file = MapTransfer.stagedURL(for: attempt, in: store.staging)
        do {
            let identity = try await verifyArchive(region, file)
            guard isCurrent(op) else { return }
            try transition(op.id) {
                $0.phase = .waitingForReaders
                $0.verifiedIdentity = identity
                $0.receivedBytes = region.size
                $0.resumeData = nil
            }
        } catch {
            guard isCurrent(op) else { return }
            if error as? MapPackFailure == .integrity {
                do {
                    try prepareRetry(op.id, reason: .integrity)
                } catch {
                    fail(op.id, error)
                }
            } else {
                fail(op.id, error)
            }
        }
    }

    private static func setPhase(_ phase: MapPackOperation.Phase, of op: inout MapPackOperation) {
        op.phase = phase
        op.verifiedIdentity = nil
        op.resumeData = nil
        if case .retrying = phase { op.attemptID = nil }
    }

    private func prepareRetry(_ id: UUID, reason: MapPackOperation.RetryReason) throws {
        let attempt = operation(id)?.attemptID
        try transition(id) { Self.setPhase(.retrying(reason), of: &$0) }
        if let attempt { discard(attempt) }
    }

    private static var retryLimit: Int { 2 }

    private func retry(_ op: MapPackOperation, reason: MapPackOperation.RetryReason) async {
        guard case .install(let allowsCellular) = op.command else { return }
        let id = op.id
        if reason == .resumeConflict, op.retries >= Self.retryLimit {
            fail(id, MapPackFailure.retryLimit)
            return
        }
        do {
            let latest = try await catalog.refresh(allowsCellular: allowsCellular)
            guard isCurrent(op) else { return }
            if reason == .integrity, latest.generatedAt == op.generatedAt { throw MapPackFailure.integrity }
            guard let replacement = latest.region(op.code) else { throw MapPackFailure.notInCatalog }
            guard op.retries < Self.retryLimit else { throw MapPackFailure.retryLimit }
            try transition(id) {
                $0.region = replacement
                $0.generatedAt = latest.generatedAt
                $0.expectedBytes = replacement.size
                $0.retries += 1
                $0.attemptID = nil
                $0.resumeData = nil
                $0.resumed = false
                $0.receivedBytes = 0
                $0.phase = .queued
            }
        } catch {
            guard isCurrent(op) else { return }
            fail(id, error)
        }
    }

    func fail(_ id: UUID, _ error: any Error) {
        do {
            try recordFailure(id, error)
        } catch {
            // persist publishes the storage error. Do not remove files the journal still owns.
        }
    }

    private func recordFailure(_ id: UUID, _ error: any Error) throws {
        guard let op = operation(id), !op.phase.isTerminal else { return }
        try transition(id) { Self.setPhase(.failed(MapPackFailure(error)), of: &$0) }
        if let attempt = op.attemptID { discard(attempt) }
    }

    private static func failure(_ failure: MapTransfer.Failure) -> MapPackFailure {
        switch failure {
        case .interrupted(let code, _): .network(code)
        case .resumeConflict: .interrupted
        case .httpStatus(let code): .http(code)
        case .invalidResponse, .disallowedURL: .invalidResponse
        case .staging(let code): .storage(code)
        case .cancelled: .interrupted
        case .noSpace: .noSpace
        }
    }
}
