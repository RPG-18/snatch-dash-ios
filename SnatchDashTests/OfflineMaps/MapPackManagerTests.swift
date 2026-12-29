import Foundation
import Testing
import os

@testable import SnatchDash

struct MapPackManagerTests {
    @Test func queueCoalescesCommandsAndGivesNewSubscribersCurrentProgress() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = Scenario(root: root, packs: ["north": bytes, "south": bytes])
        let manager = scenario.manager
        let initial = try await manager.reconcileInventory()
        #expect(initial.operations.isEmpty)
        #expect(try await manager.cachedCatalog() == nil)

        let first = try await manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        #expect(!request.cellular)
        #expect(try await manager.install("north", allowsCellular: false) == first)
        await #expect(throws: MapPackFailure.busy) { try await manager.install("north", allowsCellular: true) }
        let second = try await manager.install("south", allowsCellular: true)
        #expect(await manager.snapshot().operations.first { $0.id == second }?.phase == .queued)
        scenario.transfer.progress(request, bytes: 42)
        _ = try await mapTestWait(await manager.updates()) { $0.operations.first?.receivedBytes == 42 }
        let fresh = try await mapTestWait(await manager.updates()) { _ in true }
        #expect(fresh.operations.first?.receivedBytes == 42)
        #expect(try await manager.cancel(first) == .cancelled)
        let next = try await mapTestWait(scenario.transfer.requests) { _ in true }
        #expect(next.url.lastPathComponent == "south.pmtiles")
        try scenario.transfer.finish(request, bytes: bytes)
        try scenario.transfer.finish(next, bytes: bytes)
        let final = try await scenario.wait(second, .complete)
        #expect(final.operations.first { $0.id == first }?.phase == .cancelled)
        #expect(final.inventory.map(\.fileName) == ["south.pmtiles"])
    }

    @Test(arguments: [false, true])
    func unavailableNetworkKeepsTheSameTransferSlot(_ cancelWhileWaiting: Bool) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = Scenario(root: root, packs: ["north": bytes, "south": bytes])
        let manager = scenario.manager
        let first = try await manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        let path = try await mapTestWait(scenario.transfer.paths) { !$0.allowsCellular }
        path.send.yield(false)
        _ = try await scenario.wait(first, .waitingForNetwork)
        let second = try await manager.install("south", allowsCellular: true)
        #expect(await manager.operation(second)?.phase == .queued)
        #expect(await scenario.transfer.activeAttempts() == [request.attempt])

        path.send.yield(true)
        _ = try await scenario.wait(first, .transferring)
        #expect(await manager.operation(first)?.attemptID == request.attempt)
        path.send.yield(false)
        _ = try await scenario.wait(first, .waitingForNetwork)
        scenario.transfer.progress(request, bytes: 42)
        _ = try await scenario.wait(first, .transferring)
        #expect(await manager.operation(first)?.receivedBytes == 42)
        path.send.yield(false)
        _ = try await scenario.wait(first, .waitingForNetwork)

        let observer = try #require(await manager.connectivityJob)
        if cancelWhileWaiting {
            #expect(try await manager.cancel(first) == .cancelled)
        } else {
            try scenario.transfer.finish(request, bytes: bytes)
            _ = try await scenario.wait(first, .complete)
        }
        let next = try await mapTestWait(scenario.transfer.requests) { $0.attempt != request.attempt }
        #expect(next.url.lastPathComponent == "south.pmtiles")
        let nextPath = try await mapTestWait(scenario.transfer.paths) { $0.allowsCellular }
        nextPath.send.yield(false)
        _ = try await scenario.wait(second, .waitingForNetwork)
        await observer.value
        if case .terminated = path.send.yield(true) {} else { Issue.record("Previous observer still accepts paths") }
        scenario.transfer.progress(request, bytes: 99)
        try scenario.transfer.finish(next, bytes: bytes)
        _ = try await scenario.wait(second, .complete)
        #expect(await manager.operation(first)?.receivedBytes == (cancelWhileWaiting ? 42 : Int64(bytes.count)))
    }

    enum JournalOutage: CaseIterable, Sendable { case once, untilRecovery, throughRestart }

    @Test(arguments: JournalOutage.allCases, [false, true])
    func finalJournalWriteCannotUndoFileMutation(_ outage: JournalOutage, removing: Bool) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        if removing {
            let seed = Scenario(root: root, packs: ["north": bytes])
            try await seed.install("north", bytes: bytes)
        }
        let failures = OSAllocatedUnfairLock(initialState: outage == .once ? 1 : Int.max)
        let scenario = Scenario(
            root: root, packs: ["north": bytes, "south": bytes],
            saveJournal: { candidate in
                if candidate.commit == nil, let pending = try store.load().commit,
                    candidate.operations.contains(where: { $0.id == pending.operation && $0.phase == .complete }),
                    failures.withLock({ remaining in
                        guard remaining > 0 else { return false }
                        remaining -= 1
                        return true
                    })
                {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try store.save(candidate)
            })
        func enqueue() async throws -> (UUID, UUID, MapTestTransfer.Request) {
            let reader = try await scenario.access.acquireReader()
            defer { withExtendedLifetime(reader) {} }
            let id: UUID
            if removing {
                id = try await scenario.manager.remove("north")
            } else {
                id = try await scenario.manager.install("north", allowsCellular: false)
                let request = try await mapTestWait(scenario.transfer.requests) {
                    $0.url.lastPathComponent == "north.pmtiles"
                }
                try scenario.transfer.finish(request, bytes: bytes)
            }
            _ = try await scenario.wait(id, .waitingForReaders)
            let next = try await scenario.manager.install("south", allowsCellular: false)
            let request = try await mapTestWait(scenario.transfer.requests) {
                $0.url.lastPathComponent == "south.pmtiles"
            }
            return (id, next, request)
        }
        let (id, next, nextRequest) = try await enqueue()
        try await assertJournalOutcome(
            scenario, id: id, next: next, request: nextRequest, bytes: bytes, removing: removing, outage: outage,
            failures: failures)
    }

    private func assertJournalOutcome(
        _ scenario: Scenario, id: UUID, next: UUID, request: MapTestTransfer.Request, bytes: Data, removing: Bool,
        outage: JournalOutage, failures: OSAllocatedUnfairLock<Int>
    ) async throws {
        let store = scenario.store
        let north = store.file(named: "north.pmtiles")
        if outage != .once {
            _ = try await mapTestWait(await scenario.manager.updates()) { $0.storageError == .noSpace }
            await #expect {
                try await scenario.manager.cancel(id)
            } throws: { ($0 as? CocoaError)?.code == .fileWriteOutOfSpace }
            #expect(try store.load().commit?.operation == id)
            #expect(try MapPackStore.itemExists(north) != removing)
            failures.withLock { $0 = 0 }
            if outage == .throughRestart {
                let transport = MapTestTransfer(staging: store.staging)
                let restored = MapPackManager(root: store.root, maps: store.maps, transfer: transport)
                #expect(try await restored.cancel(id) == .complete)
                #expect(await transport.activeAttempts().isEmpty)
                #expect(try store.load().commit == nil)
                #expect(await restored.snapshot().inventory.map(\.fileName) == (removing ? [] : ["north.pmtiles"]))
                return
            }
            try scenario.transfer.finish(request, bytes: bytes)
            _ = try await scenario.wait(next, .verifying)
            #expect(await scenario.manager.jobs[next] == nil)
            #expect(try await scenario.manager.cancel(id) == .complete)
        }
        let completed = try await scenario.wait(id, .complete)
        #expect(completed.storageError == nil)
        #expect(completed.inventory.contains { $0.fileName == "north.pmtiles" } != removing)
        #expect(try MapPackStore.itemExists(north) != removing)
        if !removing { #expect(try Data(contentsOf: north) == bytes) }
        if outage == .once { try scenario.transfer.finish(request, bytes: bytes) }
        _ = try await scenario.wait(next, .complete)
        #expect(try store.load().commit == nil)
        #expect(await scenario.manager.jobs.isEmpty)
    }

    @Test func rejectsInsufficientSpaceBeforeTransfer() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scenario = try Scenario(
            root: root, packs: ["north": MapTestFiles.archive()],
            capacity: { _ in throw MapPackFailure.noSpace })
        let id = try await scenario.manager.install("north", allowsCellular: false)
        _ = try await scenario.wait(id, .failed(.noSpace))
        #expect(await scenario.transfer.activeAttempts().isEmpty)
    }

    enum FailedUpdate: CaseIterable, Sendable { case outOfSpace, truncated, wrongDigest }

    @Test(arguments: FailedUpdate.allCases)
    func badUpdateKeepsOldMapAvailable(_ problem: FailedUpdate) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try MapTestFiles.archive()
        let new = try MapTestFiles.archive("revision")
        let scenario = Scenario(root: root, packs: ["north": old])
        try await scenario.install("north", bytes: old)
        await scenario.catalog.set(generation: "next", packs: ["north": new])
        #expect(try await scenario.manager.checkUpdates(allowsCellular: false) == ["north": .available])
        let id = try await scenario.manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        switch problem {
        case .outOfSpace:
            scenario.transfer.send(request, result: .failure(.noSpace))
        case .truncated:
            try scenario.transfer.finish(request, bytes: old)
        case .wrongDigest:
            try scenario.transfer.finish(request, bytes: Data(repeating: 0, count: new.count))
        }
        let result = try await scenario.wait(id, .failed(problem == .outOfSpace ? .noSpace : .integrity))
        #expect(result.inventory.first?.size == Int64(old.count))
        #expect(try Data(contentsOf: scenario.store.file(named: "north.pmtiles")) == old)
    }

    @Test func changedCatalogUsesOnlyCurrentPackWithBoundedFullRetries() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try MapTestFiles.archive()
        let scenario = Scenario(root: root, packs: ["north": old])
        let id = try await scenario.manager.install("north", allowsCellular: false)
        for count in 1...3 {
            let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
            #expect(!request.cellular)
            await scenario.catalog.set(generation: "v\(count)", packs: ["north": try MapTestFiles.archive("\(count)")])
            try scenario.transfer.finish(request, bytes: Data())
        }
        let result = try await scenario.wait(id, .failed(.retryLimit))
        #expect(result.inventory.isEmpty)
        #expect(result.operations.first?.retries == 2)
    }

    enum RestoredTransfer: CaseIterable, Sendable { case live, lost, bufferedFailure }

    @Test(arguments: RestoredTransfer.allCases)
    func restartPreservesLiveTransfersAndReportsLostOnes(_ transfer: RestoredTransfer) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = Scenario(root: root, packs: ["north": bytes])
        try scenario.store.prepare()
        let attempt = UUID()
        let region = MapManifest.Region(
            code: "north", path: "north.pmtiles", size: Int64(bytes.count), sha256: MapTestFiles.digest(bytes))
        var operation = MapPackOperation(id: UUID(), code: "north", command: .install(allowsCellular: false))
        operation.phase = .waitingForNetwork
        operation.attemptID = attempt
        operation.region = region
        operation.generatedAt = "first"
        try scenario.store.save(MapPackJournal(operations: [operation]))
        let url = region.url(relativeTo: MapManifest.server)
        switch transfer {
        case .live:
            try scenario.transfer.start(attemptID: attempt, url: url, allowsCellularAccess: false, resumeData: nil)
        case .bufferedFailure:
            scenario.transfer.send(
                .init(attempt: attempt, url: url, cellular: false), result: .failure(.httpStatus(503)))
        case .lost:
            break
        }
        try await scenario.manager.start()
        switch transfer {
        case .live:
            let request = try await mapTestWait(scenario.transfer.requests) { $0.attempt == attempt }
            #expect(await scenario.manager.operation(operation.id)?.phase == .transferring)
            let path = try await mapTestWait(scenario.transfer.paths) { !$0.allowsCellular }
            path.send.yield(false)
            _ = try await scenario.wait(operation.id, .waitingForNetwork)
            #expect(await scenario.manager.operation(operation.id)?.attemptID == attempt)
            try scenario.transfer.finish(request, bytes: bytes)
            _ = try await scenario.wait(operation.id, .complete)
        case .lost:
            _ = try await scenario.wait(operation.id, .failed(.interrupted))
        case .bufferedFailure:
            _ = try await scenario.wait(operation.id, .failed(.http(503)))
        }
        #expect(await scenario.transfer.activeAttempts().isEmpty)
    }

    @Test(arguments: [false, true])
    func resumedAttemptConsumesItsBlobBeforeStarting(_ legacyJournal: Bool) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scenario = try Scenario(root: root, packs: ["north": MapTestFiles.archive()])
        let id = try await scenario.manager.install("north", allowsCellular: false)
        let original = try await mapTestWait(scenario.transfer.requests) { _ in true }
        #expect(!original.usedResumeData)
        let response = try #require(
            HTTPURLResponse(url: original.url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": #""v1""#]))
        let error = NSError(
            domain: NSURLErrorDomain, code: URLError.networkConnectionLost.rawValue,
            userInfo: [NSURLSessionDownloadTaskResumeData: Data([1])])
        let blob = try #require(
            MapTransfer.nativeResumeData(
                from: error, response: response, originalURL: original.url, allowsCellularAccess: false,
                baseURL: MapManifest.server))
        scenario.transfer.send(original, result: .failure(.interrupted(code: error.code, resumeData: blob)))
        let resumed = try await mapTestWait(scenario.transfer.requests) { $0.attempt != original.attempt }
        #expect(resumed.usedResumeData)
        let store = scenario.store
        var journal = try store.load()
        let index = try #require(journal.operations.firstIndex { $0.id == id })
        #expect(journal.operations[index].attemptID == resumed.attempt)
        #expect(journal.operations[index].resumeData == nil)
        if legacyJournal {
            journal.operations[index].resumeData = blob
            try store.save(journal)
        }

        let transport = MapTestTransfer(staging: store.staging)
        let restarted = MapPackManager(root: store.root, maps: store.maps, transfer: transport)
        try await restarted.start()
        #expect(await restarted.operation(id)?.phase == .failed(.interrupted))
        #expect(try store.load().operations[index].resumeData == nil)
        #expect(await transport.activeAttempts().isEmpty)
    }

    @Test func vanishedPackStopsConflictRetryWithoutDownloadingAgain() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scenario = try Scenario(root: root, packs: ["north": MapTestFiles.archive()])
        let id = try await scenario.manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        await scenario.catalog.set(generation: "next", packs: [:])
        scenario.transfer.send(request, result: .failure(.resumeConflict))
        _ = try await scenario.wait(id, .failed(.notInCatalog))
        #expect(await scenario.transfer.activeAttempts().isEmpty)
    }

    @Test(arguments: [false, true])
    func cancellationDuringVerificationNeverPublishesTheArchive(_ updating: Bool) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try MapTestFiles.archive()
        if updating {
            let seed = Scenario(root: root, packs: ["north": old])
            try await seed.install("north", bytes: old)
        }
        let gate = VerificationGate()
        defer { gate.open() }
        let bytes = try MapTestFiles.archive("next")
        let scenario = Scenario(
            root: root, packs: ["north": bytes],
            verifyArchive: { region, file in
                let identity = try await MapPackStore.verifyInBackground(region, file)
                await gate.wait()
                return identity
            })
        await scenario.catalog.set(generation: "next", packs: ["north": bytes])
        _ = try await scenario.manager.refreshCatalog(allowsCellular: false)
        let id = try await scenario.manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        try scenario.transfer.finish(request, bytes: bytes)
        _ = try await mapTestWait(gate.entered) { $0 }
        let job = try #require(await scenario.manager.jobs[id])
        #expect(try await scenario.manager.cancel(id) == .cancelled)
        let next = updating ? try await scenario.manager.install("north", allowsCellular: false) : nil
        gate.open()
        await job.value
        let target = scenario.store.file(named: "north.pmtiles")
        let staging = MapTransfer.stagedURL(for: request.attempt, in: scenario.store.staging)
        #expect(try !MapPackStore.itemExists(staging))
        if let next {
            #expect(next != id)
            #expect(try Data(contentsOf: target) == old)
            let newRequest = try await mapTestWait(scenario.transfer.requests) { $0.attempt != request.attempt }
            try scenario.transfer.finish(newRequest, bytes: bytes)
            _ = try await scenario.wait(next, .complete)
        } else {
            #expect(await scenario.manager.operation(id)?.phase == .cancelled)
            #expect(try !MapPackStore.itemExists(target))
        }
    }

    enum StagedReplacement: CaseIterable, Sendable { case live, restored, legacy }

    @Test(arguments: StagedReplacement.allCases)
    func stagedReplacementCannotOverwriteInstalledMap(_ mode: StagedReplacement) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try MapTestFiles.archive()
        let bytes = try MapTestFiles.archive("next")
        let scenario = Scenario(root: root, packs: ["north": old])
        try await scenario.install("north", bytes: old)
        await scenario.catalog.set(generation: "next", packs: ["north": bytes])
        _ = try await scenario.manager.refreshCatalog(allowsCellular: false)
        let store = scenario.store
        let id = try await replaceVerifiedStage(scenario, bytes: bytes, cancel: mode != .live)
        let manager: MapPackManager
        if mode == .live {
            manager = scenario.manager
        } else {
            var journal = try store.load()
            let index = try #require(journal.operations.firstIndex { $0.id == id })
            journal.operations[index].phase = .waitingForReaders
            if mode == .legacy { journal.operations[index].verifiedIdentity = nil }
            try store.save(journal)
            let transport = MapTestTransfer(staging: store.staging)
            manager = MapPackManager(
                root: store.root, maps: store.maps, catalog: await scenario.manager.catalog, transfer: transport)
            try await manager.start()
        }
        _ = try await mapTestWait(await manager.updates()) {
            $0.operations.contains { $0.id == id && $0.phase == .failed(.integrity) }
        }
        #expect(try Data(contentsOf: store.file(named: "north.pmtiles")) == old)
        #expect(try store.load().records["north"]?.region.sha256 == MapTestFiles.digest(old))
    }

    private func replaceVerifiedStage(_ scenario: Scenario, bytes: Data, cancel: Bool) async throws -> UUID {
        let reader = try await scenario.access.acquireReader()
        defer { withExtendedLifetime(reader) {} }
        let id = try await scenario.manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        try scenario.transfer.finish(request, bytes: bytes)
        let staged = try await scenario.wait(id, .waitingForReaders)
        let verified = try #require(staged.operations.first { $0.id == id }?.verifiedIdentity)
        let path = MapTransfer.stagedURL(for: request.attempt, in: scenario.store.staging)
        if cancel { _ = try await scenario.manager.cancel(id) }
        try Data(repeating: 0, count: bytes.count).write(to: path, options: .atomic)
        if cancel {
            var journal = try scenario.store.load()
            let index = try #require(journal.operations.firstIndex { $0.id == id })
            journal.operations[index].verifiedIdentity = verified
            try scenario.store.save(journal)
        }
        return id
    }

    @Test(arguments: [200, 503])
    func restartRetainsRetryLimitOrSurfacesUpdatedIndexFailure(_ status: Int) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        try store.prepare()
        var operation = MapPackOperation(id: UUID(), code: "north", command: .install(allowsCellular: false))
        operation.phase = .retrying(.resumeConflict)
        operation.retries = 2
        try store.save(MapPackJournal(operations: [operation]))
        let bytes = try MapTestFiles.archive()
        let transport = MapTestTransfer(staging: store.staging)
        let catalog = MapCatalog(root: store.root) { request in
            try MapTestFiles.response(request, status: status, generation: "next", packs: ["north": bytes])
        }
        let manager = MapPackManager(root: store.root, maps: store.maps, catalog: catalog, transfer: transport)
        try await manager.start()
        let id = operation.id
        let expected = MapPackOperation.Phase.failed(status == 200 ? .retryLimit : .http(status))
        _ = try await mapTestWait(await manager.updates()) { snapshot in
            snapshot.operations.contains { $0.id == id && $0.phase == expected }
        }
        #expect(await transport.activeAttempts().isEmpty)
    }

    @Test func deferredDeletionRechecksExternalReplacementAndCancelledInstallStaysInvisible() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = Scenario(root: root, packs: ["north": bytes, "south": bytes])
        try await scenario.install("north", bytes: bytes)
        try await deferAndCancelChanges(scenario, bytes: bytes)
        let settled = try await mapTestWait(await scenario.manager.updates()) { snapshot in
            snapshot.operations.contains { $0.phase == .failed(.changedOnDisk) }
        }
        #expect(settled.inventory.first?.origin == .manual)
        #expect(!FileManager.default.fileExists(atPath: scenario.store.file(named: "south.pmtiles").path))
    }

    private func deferAndCancelChanges(_ scenario: Scenario, bytes: Data) async throws {
        let reader = try await scenario.access.acquireReader()
        defer { withExtendedLifetime(reader) {} }
        let remove = try await scenario.manager.remove("north")
        _ = try await scenario.wait(remove, .waitingForReaders)
        let install = try await scenario.manager.install("south", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        try scenario.transfer.finish(request, bytes: bytes)
        _ = try await scenario.wait(install, .waitingForReaders)
        #expect(try await scenario.manager.cancel(install) == .cancelled)
        let manual = try MapTestFiles.archive("manual")
        try manual.write(to: scenario.store.file(named: "north.pmtiles"), options: .atomic)
    }

    @Test func restoredStageInstallsWithoutDownloadingAgain() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = Scenario(root: root, packs: ["north": bytes])
        let store = scenario.store
        try store.prepare()
        let attempt = UUID()
        let id = UUID()
        let region = MapManifest.Region(
            code: "north", path: "north.pmtiles", size: Int64(bytes.count), sha256: MapTestFiles.digest(bytes))
        var operation = MapPackOperation(id: id, code: "north", command: .install(allowsCellular: false))
        operation.phase = .transferring
        operation.attemptID = attempt
        operation.region = region
        operation.generatedAt = "first"
        try store.save(MapPackJournal(operations: [operation]))
        try bytes.write(to: MapTransfer.stagedURL(for: attempt, in: store.staging))
        try await scenario.manager.start()
        _ = try await scenario.wait(id, .complete)
        #expect(await scenario.transfer.activeAttempts().isEmpty)
        #expect(try Data(contentsOf: store.file(named: "north.pmtiles")) == bytes)
    }
}

private final class VerificationGate: Sendable {
    private struct State {
        var isOpen = false
        var waiting: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let entry = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var entered: AsyncStream<Bool> { entry.stream }

    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock {
                if $0.isOpen { return true }
                $0.waiting = continuation
                return false
            }
            if isOpen { continuation.resume() } else { entry.continuation.yield(true) }
        }
    }

    func open() {
        let waiting = state.withLock {
            $0.isOpen = true
            let waiting = $0.waiting
            $0.waiting = nil
            return waiting
        }
        waiting?.resume()
    }
}

extension MapPackManagerTests {
    struct Scenario: Sendable {
        let store: MapPackStore
        let manager: MapPackManager
        let transfer: MapTestTransfer
        let catalog: CatalogFixture
        let access = MapAccess()

        init(
            root: URL, packs: [String: Data],
            verifyArchive: @escaping @Sendable (MapManifest.Region, URL) async throws -> MapFileIdentity = MapPackStore
                .verifyInBackground,
            capacity: @escaping @Sendable (Int64) throws -> Void = { _ in },
            saveJournal: (@Sendable (MapPackJournal) throws -> Void)? = nil
        ) {
            let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
            self.store = store
            let transport = MapTestTransfer(staging: store.staging)
            transfer = transport
            let catalog = CatalogFixture(packs: packs)
            self.catalog = catalog
            manager = MapPackManager(
                root: store.root, maps: store.maps, access: access,
                catalog: MapCatalog(root: store.root, fetch: { try await catalog.response($0) }),
                transfer: transport, capacity: capacity, verifyArchive: verifyArchive, saveJournal: saveJournal)
        }

        func install(_ code: String, bytes: Data) async throws {
            let id = try await manager.install(code, allowsCellular: false)
            let request = try await mapTestWait(transfer.requests) { _ in true }
            try transfer.finish(request, bytes: bytes)
            _ = try await wait(id, .complete)
        }

        func wait(_ id: UUID, _ phase: MapPackOperation.Phase) async throws -> MapPackManager.Snapshot {
            try await mapTestWait(await manager.updates()) { snapshot in
                snapshot.operations.contains { $0.id == id && $0.phase == phase }
            }
        }
    }

    actor CatalogFixture {
        var packs: [String: Data]
        var generation = "first"
        init(packs: [String: Data]) { self.packs = packs }
        func set(generation: String, packs: [String: Data]) {
            self.generation = generation
            self.packs = packs
        }
        func response(_ request: URLRequest) throws -> (Data, URLResponse) {
            try MapTestFiles.response(request, generation: generation, packs: packs)
        }
    }
}
