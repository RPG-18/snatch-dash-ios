import Foundation

extension MapPackManager {
    func commit(_ job: MapPackOperation) async {
        do {
            let lease = try await access.acquireWriter()
            defer { withExtendedLifetime(lease) {} }
            guard storageError == nil, isCurrent(job) else { return }
            try resolvePendingCommit()
            guard isCurrent(job), let op = operation(job.id) else { return }
            do {
                try publish(op)
            } catch {
                if journal.commit != nil { try resolvePendingCommit() }
                if isCurrent(job) { fail(job.id, error) }
            }
        } catch {
            if storageError == nil, isCurrent(job) { fail(job.id, error) }
        }
    }

    /// The caller holds the writer lease until both the archive and journal agree.
    func resolvePendingCommit() throws {
        guard let intent = journal.commit else { return }
        let resolved: MapPackJournal
        do {
            resolved = try store.resolving(journal)
        } catch {
            reportStorageError(error)
            throw error
        }
        try persist(resolved)
        if let op = operation(intent.operation), op.phase.isTerminal, let attempt = op.attemptID {
            discard(attempt)
        }
        try refreshInventory()
        notify()
    }

    private func publish(_ op: MapPackOperation) throws {
        var old = journal.records[op.code]
        let new: MapPackRecord?
        let source: URL?
        switch op.command {
        case .install:
            guard let region = op.region, let generation = op.generatedAt, let attempt = op.attemptID,
                let verified = op.verifiedIdentity
            else {
                throw MapPackFailure.integrity
            }
            let stage = MapTransfer.stagedURL(for: attempt, in: store.staging)
            if let record = old, try !MapPackStore.itemExists(store.file(named: record.region.fileName)) { old = nil }
            new = try store.stageRecord(
                region: region, generatedAt: generation, stage: stage, verifiedIdentity: verified)
            source = stage
        case .remove:
            guard old != nil else { throw MapPackFailure.notInstalled }
            new = nil
            source = nil
        }
        let intent = MapPackJournal.Commit(operation: op.id, code: op.code, old: old, new: new)
        var next = journal
        next.commit = intent
        try persist(next)
        let phase: MapPackOperation.Phase
        do {
            try store.changeFile(intent, stage: source)
            phase = .complete
        } catch MapPackFailure.changedOnDisk where op.command == .remove {
            phase = .failed(.changedOnDisk)
        }
        next.commit = nil
        next.records[op.code] = new
        if let index = next.operations.firstIndex(where: { $0.id == op.id }) {
            next.operations[index].phase = phase
            next.operations[index].verifiedIdentity = nil
        }
        do {
            try persist(next)
        } catch  where phase == .failed(.changedOnDisk) {
            // The archive was not deleted. Keep the durable intent; do not infer success from absence here.
            return
        }
        try refreshInventory()
        notify()
    }
}
