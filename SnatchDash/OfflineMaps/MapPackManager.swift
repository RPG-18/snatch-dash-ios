import Foundation

actor MapPackManager {
    struct Snapshot: Sendable {
        let inventory: [MapPackInventory]
        let operations: [MapPackOperation]
        let storageError: MapPackFailure?
    }

    let store: MapPackStore
    let catalog: MapCatalog
    let access: MapAccess
    let base: URL
    let transfer: any MapTransferring
    let capacity: @Sendable (Int64) throws -> Void
    let verifyArchive: @Sendable (MapManifest.Region, URL) async throws -> MapFileIdentity
    let saveJournal: @Sendable (MapPackJournal) throws -> Void
    let finishBackground: @Sendable (MapBackgroundBarrier) async -> Void
    let backgroundFlushTimeout: Duration
    var journal = MapPackJournal()
    var inventory: [MapPackInventory] = []
    var storageError: MapPackFailure?
    var observers: [UUID: AsyncStream<Snapshot>.Continuation] = [:]
    var jobs: [UUID: Task<Void, Never>] = [:]
    var cancellingTransfers = 0
    var reconciliation: Task<Void, any Error>?
    var eventReader: Task<Void, Never>?
    var connectivityJob: Task<Void, Never>?
    var pendingCompletion: (attempt: UUID, result: Result<URL, MapTransfer.Failure>)?
    var receiptedAttempt: UUID?
    var pendingRemovalConflict: UUID?
    var backgroundFlushDeadline: (attempt: UUID, deadline: ContinuousClock.Instant)?

    init(
        root: URL, maps: URL, access: MapAccess = .shared, base: URL = MapManifest.server,
        catalog: MapCatalog? = nil, transfer: (any MapTransferring)? = nil,
        capacity: (@Sendable (Int64) throws -> Void)? = nil,
        verifyArchive: @escaping @Sendable (MapManifest.Region, URL) async throws -> MapFileIdentity = MapPackStore
            .verifyInBackground,
        saveJournal: (@Sendable (MapPackJournal) throws -> Void)? = nil,
        finishBackground: @escaping @Sendable (MapBackgroundBarrier) async -> Void = { _ in },
        backgroundFlushTimeout: Duration = .seconds(5)
    ) {
        let store = MapPackStore(root: root, maps: maps)
        self.store = store
        self.catalog = catalog ?? MapCatalog(root: root, base: base)
        self.access = access
        self.base = base
        self.transfer = transfer ?? MapTransfer(stagingDirectory: store.staging, baseURL: base)
        self.capacity = capacity ?? { try store.requireCapacity(for: $0) }
        self.verifyArchive = verifyArchive
        self.saveJournal = saveJournal ?? { try store.save($0) }
        self.finishBackground = finishBackground
        self.backgroundFlushTimeout = backgroundFlushTimeout
    }

    deinit {
        eventReader?.cancel()
        connectivityJob?.cancel()
        for job in jobs.values { job.cancel() }
        for observer in observers.values { observer.finish() }
    }

    func start() async throws {
        try await activate()
        drive()
    }

    private func activate() async throws {
        if let reconciliation {
            try await reconciliation.value
            if let id = pendingRemovalConflict { try persistRemovalConflict(id) }
            if journal.commit != nil {
                let lease = try await access.acquireWriter()
                defer { withExtendedLifetime(lease) {} }
                if journal.commit != nil { try resolvePendingCommit() }
            }
            if try persistPendingCompletion(), storageError != nil { try refreshInventory() }
        } else {
            let task = Task { try await self.restore() }
            reconciliation = task
            do {
                try await task.value
            } catch {
                reconciliation = nil
                reportStorageError(error)
                throw error
            }
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(inventory: inventory, operations: journal.operations, storageError: storageError)
    }

    func updates() -> AsyncStream<Snapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.yield(snapshot())
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return stream
    }

    func reconcileInventory() async throws -> Snapshot {
        try await start()
        try refreshInventory()
        return snapshot()
    }

    func cachedCatalog() async throws -> MapManifest? { try await catalog.cached() }

    func refreshCatalog(allowsCellular: Bool) async throws -> MapManifest {
        try await catalog.refresh(allowsCellular: allowsCellular)
    }

    func checkUpdates(allowsCellular: Bool) async throws -> [String: MapCatalog.Update] {
        let snapshot = try await reconcileInventory()
        var installed: [String: String] = [:]
        for pack in snapshot.inventory {
            if case .managed(let record) = pack.origin { installed[record.region.code] = record.region.sha256 }
        }
        return try await catalog.updates(installed: installed, allowsCellular: allowsCellular)
    }

    @discardableResult
    func install(_ code: String, allowsCellular: Bool) async throws -> UUID {
        try await start()
        if let id = try existing(code, .install(allowsCellular: allowsCellular)) { return id }
        let cached = try await catalog.cached()
        let manifest: MapManifest
        if let cached, cached.region(code) != nil {
            manifest = cached
        } else {
            manifest = try await refreshCatalog(allowsCellular: allowsCellular)
        }
        if let storageError { throw storageError }
        guard journal.commit == nil else { throw MapPackFailure.busy }
        if let id = try existing(code, .install(allowsCellular: allowsCellular)) { return id }
        guard let region = manifest.region(code) else { throw MapPackFailure.notInCatalog }
        try refreshInventory()
        try checkDestination(region.fileName)
        var op = MapPackOperation(id: UUID(), code: code, command: .install(allowsCellular: allowsCellular))
        op.region = region
        op.generatedAt = manifest.generatedAt
        op.expectedBytes = region.size
        if journal.records[code]?.region.sha256.lowercased() == region.sha256.lowercased(),
            inventory.contains(where: { $0.fileName == region.fileName })
        {
            op.phase = .complete
        }
        try append(op)
        drive()
        return op.id
    }

    @discardableResult
    func remove(_ code: String) async throws -> UUID {
        try await start()
        if let id = try existing(code, .remove) { return id }
        try refreshInventory()
        guard let record = journal.records[code] else { throw MapPackFailure.notInstalled }
        try checkDestination(record.region.fileName)
        guard inventory.contains(where: { $0.fileName == record.region.fileName }) else {
            throw MapPackFailure.notInstalled
        }
        var op = MapPackOperation(id: UUID(), code: code, command: .remove)
        op.phase = .waitingForReaders
        try append(op)
        drive()
        return op.id
    }

    func cancel(_ id: UUID) async throws -> MapPackOperation.Phase? {
        try await activate()
        defer { drive() }
        guard let op = operation(id) else { return nil }
        if op.phase.isTerminal { return op.phase }
        try transition(id) {
            $0.phase = .cancelled
            $0.verifiedIdentity = nil
            $0.resumeData = nil
        }
        jobs[id]?.cancel()
        if let attempt = op.attemptID {
            if op.phase.occupiesTransferSlot {
                stopConnectivity()
                cancellingTransfers += 1
                await transfer.cancel(attemptID: attempt)
                cancellingTransfers -= 1
            }
            discard(attempt)
        }
        return .cancelled
    }

    func persist(_ candidate: MapPackJournal) throws {
        do {
            try saveJournal(candidate)
            journal = candidate
        } catch {
            reportStorageError(error)
            throw error
        }
    }

    func operation(_ id: UUID) -> MapPackOperation? { journal.operations.first { $0.id == id } }

    func transition(_ id: UUID, _ mutate: (inout MapPackOperation) -> Void) throws {
        guard let index = journal.operations.firstIndex(where: { $0.id == id }) else { return }
        var next = journal
        mutate(&next.operations[index])
        try persist(next)
        notify()
    }

    func refreshInventory(forceNotification: Bool = false) throws {
        do {
            let updated = try store.inventory(journal.records)
            let changed = updated != inventory
            inventory = updated
            let clearedError =
                storageError != nil && journal.commit == nil && pendingCompletion == nil
                && pendingRemovalConflict == nil
            if clearedError { storageError = nil }
            if changed || clearedError || forceNotification { notify() }
        } catch {
            reportStorageError(error)
            throw error
        }
    }

    func reportStorageError(_ error: any Error) {
        storageError = MapPackFailure(error)
        notify()
    }

    func notify() {
        let value = snapshot()
        for observer in observers.values { observer.yield(value) }
    }

    func discard(_ attempt: UUID) {
        let file = MapTransfer.stagedURL(for: attempt, in: store.staging)
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return
        } catch {
            storageError = MapPackFailure(error)
            notify()
        }
    }

    private func append(_ operation: MapPackOperation) throws {
        if let storageError { throw storageError }
        guard journal.commit == nil else { throw MapPackFailure.busy }
        var next = journal
        next.operations.removeAll { $0.code == operation.code && $0.phase.isTerminal }
        next.operations.append(operation)
        try persist(next)
        notify()
    }

    private func existing(_ code: String, _ command: MapPackOperation.Command) throws -> UUID? {
        guard let current = journal.operations.first(where: { $0.code == code && !$0.phase.isTerminal }) else {
            return nil
        }
        guard current.command == command else { throw MapPackFailure.busy }
        return current.id
    }

    private func checkDestination(_ name: String) throws {
        if let entry = inventory.first(where: { $0.fileName.caseInsensitiveCompare(name) == .orderedSame }),
            entry.origin == .manual
        {
            throw MapPackFailure.changedOnDisk
        }
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }
}
