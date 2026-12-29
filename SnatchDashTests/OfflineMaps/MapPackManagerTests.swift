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

    enum RejectedInventoryCommand: CaseIterable, Sendable { case installManual, removeManual, removeMissing }

    @Test(arguments: RejectedInventoryCommand.allCases)
    func rejectedCommandNotifiesExistingInventorySubscribers(_ command: RejectedInventoryCommand) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = Scenario(root: root, packs: ["north": bytes])
        try await scenario.install("north", bytes: bytes)
        let manager = scenario.manager
        let updates = await manager.updates()
        let before = await manager.snapshot()
        let initial = try #require(before.inventory.first)
        guard case .managed = initial.origin else {
            Issue.record("Expected managed inventory before the external change")
            return
        }

        let target = scenario.store.file(named: initial.fileName)
        let expected: [MapPackInventory]
        if command == .removeMissing {
            try FileManager.default.removeItem(at: target)
            expected = []
            await #expect(throws: MapPackFailure.notInstalled) { try await manager.remove("north") }
        } else {
            let manual = try MapTestFiles.archive("external edit")
            try manual.write(to: target, options: .atomic)
            expected = [MapPackInventory(fileName: initial.fileName, size: Int64(manual.count), origin: .manual)]
            if command == .installManual {
                await #expect(throws: MapPackFailure.changedOnDisk) {
                    try await manager.install("north", allowsCellular: false)
                }
            } else {
                await #expect(throws: MapPackFailure.changedOnDisk) { try await manager.remove("north") }
            }
        }

        let updated = try await mapTestWait(updates) { $0.inventory == expected }
        let current = await manager.snapshot()
        #expect(updated.inventory == current.inventory)
        #expect(updated.operations == before.operations)
        #expect(current.operations == before.operations)
        #expect(scenario.transfer.requestCount == 1)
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

    enum PendingOutcome: CaseIterable, Sendable { case success, http, resume, conflict, cancel }

    @Test(arguments: PendingOutcome.allCases)
    func completionSurvivesJournalWriteOutage(_ outcome: PendingOutcome) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let replacement = try MapTestFiles.archive("fresh")
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        let blocked = OSAllocatedUnfairLock(initialState: false)
        let (barriers, sink) = AsyncStream.makeStream(of: MapBackgroundBarrier.self)
        defer { sink.finish() }
        let scenario = Scenario(
            root: root, packs: ["north": bytes, "south": bytes],
            saveJournal: { journal in
                if blocked.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
                try store.save(journal)
            }, finishBackground: { sink.yield($0) })
        let manager = scenario.manager
        let first = try await manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        let second = try await manager.install("south", allowsCellular: false)
        blocked.withLock { $0 = true }

        switch outcome {
        case .success, .cancel: try scenario.transfer.finish(request, bytes: bytes)
        case .http: scenario.transfer.send(request, result: .failure(.httpStatus(503)))
        case .resume: scenario.transfer.send(request, result: .failure(try Self.resumableInterruption(request)))
        case .conflict: scenario.transfer.send(request, result: .failure(.resumeConflict))
        }
        scenario.transfer.send(request, result: .failure(.cancelled))
        scenario.transfer.progress(request, bytes: 42)
        let barrier = MapBackgroundBatches().emit("wifi")
        scenario.transfer.finishBackground(barrier)
        _ = try await mapTestWait(barriers) { $0 == barrier }
        let stopped = await manager.snapshot()
        #expect(stopped.storageError == .noSpace)
        #expect(stopped.operations.first { $0.id == first }?.receivedBytes == 0)
        #expect(stopped.operations.first { $0.id == second }?.phase == .queued)
        #expect(try store.load().operations.first { $0.id == first }?.phase == .transferring)
        #expect(await scenario.transfer.activeAttempts() == [request.attempt])
        if outcome == .success || outcome == .cancel {
            let staged = MapTransfer.stagedURL(for: request.attempt, in: store.staging)
            #expect(try Data(contentsOf: staged) == bytes)
        }
        await #expect {
            try await manager.start()
        } throws: { ($0 as? CocoaError)?.code == .fileWriteOutOfSpace }
        #expect(await scenario.transfer.activeAttempts() == [request.attempt])

        await scenario.catalog.set(generation: "fresh", packs: ["north": replacement, "south": bytes])
        blocked.withLock { $0 = false }
        if outcome == .cancel {
            #expect(try await manager.cancel(first) == .cancelled)
        } else {
            try await manager.start()
        }
        try await finishAfterJournalRecovery(scenario, outcome: outcome, bytes: bytes)
        let expected: MapPackOperation.Phase
        switch outcome {
        case .success: expected = .complete
        case .http: expected = .failed(.http(503))
        case .resume: expected = .failed(.network(URLError.networkConnectionLost.rawValue))
        case .conflict: expected = .failed(.retryLimit)
        case .cancel: expected = .cancelled
        }
        _ = try await scenario.wait(first, expected)
        _ = try await scenario.wait(second, .complete)
        #expect(await scenario.transfer.activeAttempts().isEmpty)
        #expect(await manager.snapshot().storageError == nil)
        #expect(try MapPackStore.itemExists(store.file(named: "north.pmtiles")) == (outcome == .success))
    }

    @Test(arguments: PendingOutcome.allCases)
    func completionReceiptSurvivesProcessRestart(_ outcome: PendingOutcome) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        let blocked = OSAllocatedUnfairLock(initialState: false)
        let (barriers, sink) = AsyncStream.makeStream(of: MapBackgroundBarrier.self)
        defer { sink.finish() }
        let scenario = Scenario(
            root: root, packs: ["north": bytes],
            saveJournal: { journal in
                if blocked.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
                try store.save(journal)
            }, finishBackground: { sink.yield($0) })
        let id = try await scenario.manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        blocked.withLock { $0 = true }

        switch outcome {
        case .success, .cancel: try scenario.transfer.finish(request, bytes: bytes)
        case .http: scenario.transfer.send(request, result: .failure(.httpStatus(503)))
        case .resume: scenario.transfer.send(request, result: .failure(try Self.resumableInterruption(request)))
        case .conflict: scenario.transfer.send(request, result: .failure(.resumeConflict))
        }
        let barrier = MapBackgroundBatches().emit("wifi")
        scenario.transfer.finishBackground(barrier)
        _ = try await mapTestWait(barriers) { $0 == barrier }
        #expect(try store.loadReceipt()?.attempt == request.attempt)

        if outcome == .cancel {
            var cancelled = try store.load()
            cancelled.operations[0].phase = .cancelled
            try store.save(cancelled)
        }
        let restored = Scenario(
            root: root, packs: ["north": bytes],
            saveJournal: { journal in
                if blocked.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
                try store.save(journal)
            })
        await restored.catalog.set(generation: "fresh", packs: ["north": bytes])
        await #expect {
            try await restored.manager.start()
        } throws: { ($0 as? CocoaError)?.code == .fileWriteOutOfSpace }
        #expect(try store.loadReceipt()?.attempt == request.attempt)
        blocked.withLock { $0 = false }
        try await restored.manager.start()
        #expect(try store.loadReceipt() == nil)
        switch outcome {
        case .success:
            _ = try await restored.wait(id, .complete)
            #expect(try Data(contentsOf: store.file(named: "north.pmtiles")) == bytes)
            #expect(restored.transfer.requestCount == 0)
        case .http:
            _ = try await restored.wait(id, .failed(.http(503)))
            #expect(restored.transfer.requestCount == 0)
        case .resume, .conflict:
            let next = try await mapTestWait(restored.transfer.requests) { _ in true }
            #expect(next.attempt != request.attempt)
            #expect(next.usedResumeData == (outcome == .resume))
            if outcome == .conflict {
                #expect(await restored.manager.operation(id)?.generatedAt == "fresh")
            }
            try restored.transfer.finish(next, bytes: bytes)
            _ = try await restored.wait(id, .complete)
        case .cancel:
            _ = try await restored.wait(id, .cancelled)
            #expect(restored.transfer.requestCount == 0)
            #expect(try !MapPackStore.itemExists(store.file(named: "north.pmtiles")))
        }
    }

    @Test(arguments: [false, true])
    func backgroundFlushHandlesFailureOfBothWrites(_ hasBudget: Bool) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        let receipt = store.root.appending(path: "pending-completion.json")
        let blocked = OSAllocatedUnfairLock(initialState: false)
        let deliveries = OSAllocatedUnfairLock(initialState: 0)
        let (barriers, sink) = AsyncStream.makeStream(of: MapBackgroundBarrier.self)
        let (failures, failureSink) = AsyncStream.makeStream(of: Void.self)
        defer {
            sink.finish()
            failureSink.finish()
        }
        let scenario = Scenario(
            root: root, packs: ["north": bytes],
            saveJournal: { journal in
                if blocked.withLock({ $0 }) {
                    failureSink.yield(())
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try store.save(journal)
            },
            finishBackground: {
                deliveries.withLock { $0 += 1 }
                sink.yield($0)
            }, backgroundFlushTimeout: hasBudget ? .seconds(5) : .zero)
        let id = try await scenario.manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(scenario.transfer.requests) { _ in true }
        try FileManager.default.createDirectory(at: receipt, withIntermediateDirectories: false)
        blocked.withLock { $0 = true }
        scenario.transfer.send(request, result: .failure(.httpStatus(503)))
        let barrier = MapBackgroundBatches().emit("wifi")
        if hasBudget {
            _ = try await mapTestWait(failures) { _ in true }
            blocked.withLock { $0 = false }
        }
        scenario.transfer.finishBackground(barrier)
        _ = try await mapTestWait(barriers) { $0 == barrier }
        if !hasBudget {
            #expect(await scenario.manager.snapshot().storageError == .noSpace)
            #expect(try store.load().operations.first?.phase == .transferring)
            blocked.withLock { $0 = false }
            try FileManager.default.removeItem(at: receipt)
            try await scenario.manager.start()
        }
        #expect(deliveries.withLock { $0 } == 1)
        #expect(try store.load().operations.first?.phase == .failed(.http(503)))
        let snapshot = try await scenario.wait(id, .failed(.http(503)))
        #expect(snapshot.storageError == nil)
    }

    private func finishAfterJournalRecovery(_ scenario: Scenario, outcome: PendingOutcome, bytes: Data) async throws {
        let next = try await mapTestWait(scenario.transfer.requests) { _ in true }
        if outcome == .resume {
            #expect(next.url.lastPathComponent == "north.pmtiles")
            #expect(next.usedResumeData)
            scenario.transfer.send(next, result: .failure(try Self.resumableInterruption(next)))
        } else {
            #expect(next.url.lastPathComponent == "south.pmtiles")
        }
        let south = outcome == .resume ? try await mapTestWait(scenario.transfer.requests) { _ in true } : next
        #expect(south.url.lastPathComponent == "south.pmtiles")
        #expect(!south.usedResumeData)
        try scenario.transfer.finish(south, bytes: bytes)
        if outcome == .conflict {
            for _ in 0..<2 {
                let retry = try await mapTestWait(scenario.transfer.requests) { _ in true }
                #expect(retry.url.lastPathComponent == "north.pmtiles")
                #expect(!retry.usedResumeData)
                #expect(
                    await scenario.manager.snapshot().operations.first { $0.code == "north" }?.generatedAt == "fresh")
                scenario.transfer.send(retry, result: .failure(.resumeConflict))
            }
        }
    }

    private static func resumableInterruption(_ request: MapTestTransfer.Request) throws -> MapTransfer.Failure {
        let response = try #require(
            HTTPURLResponse(url: request.url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": #""v1""#]))
        let error = NSError(
            domain: NSURLErrorDomain, code: URLError.networkConnectionLost.rawValue,
            userInfo: [NSURLSessionDownloadTaskResumeData: Data([1])])
        let blob = try #require(
            MapTransfer.nativeResumeData(
                from: error, response: response, originalURL: request.url, allowsCellularAccess: false,
                baseURL: MapManifest.server))
        return .interrupted(code: error.code, resumeData: blob)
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

    enum RestoredTransfer: CaseIterable, Sendable { case live, liveFailure, lost, bufferedFailure }

    @Test(arguments: RestoredTransfer.allCases)
    func restartPreservesLiveTransfersAndReportsLostOnes(_ transfer: RestoredTransfer) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let (barriers, sink) = AsyncStream.makeStream(of: MapBackgroundBarrier.self)
        defer { sink.finish() }
        let scenario = Scenario(root: root, packs: ["north": bytes], finishBackground: { sink.yield($0) })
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
        case .live, .liveFailure:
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
        case .liveFailure:
            let request = try await mapTestWait(scenario.transfer.requests) { $0.attempt == attempt }
            #expect(await scenario.manager.operation(operation.id)?.phase == .transferring)
            scenario.transfer.send(request, result: .failure(.httpStatus(503)))
            _ = try await scenario.wait(operation.id, .failed(.http(503)))
            #expect(scenario.transfer.requestCount == 1)
        case .lost:
            _ = try await scenario.wait(operation.id, .failed(.interrupted))
        case .bufferedFailure:
            _ = try await scenario.wait(operation.id, .failed(.http(503)))
        }
        let barrier = MapBackgroundBatches().emit("wifi")
        scenario.transfer.finishBackground(barrier)
        _ = try await mapTestWait(barriers) { $0 == barrier }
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
        let interruption = try Self.resumableInterruption(original)
        guard case .interrupted(_, let blob?) = interruption else {
            Issue.record("Expected interruption with native resume data")
            return
        }
        scenario.transfer.send(original, result: .failure(interruption))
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

    @Test(arguments: [(retries: 2, status: 200), (retries: 2, status: 503), (retries: 1, status: 503)])
    func restartRetainsRetryLimitOrSurfacesUpdatedIndexFailure(_ retries: Int, _ status: Int) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        try store.prepare()
        var operation = MapPackOperation(id: UUID(), code: "north", command: .install(allowsCellular: false))
        operation.phase = .retrying(.resumeConflict)
        operation.retries = retries
        try store.save(MapPackJournal(operations: [operation]))
        let bytes = try MapTestFiles.archive()
        let transport = MapTestTransfer(staging: store.staging)
        let indexRequests = OSAllocatedUnfairLock(initialState: 0)
        let catalog = MapCatalog(root: store.root) { request in
            indexRequests.withLock { $0 += 1 }
            return try MapTestFiles.response(request, status: status, generation: "next", packs: ["north": bytes])
        }
        let manager = MapPackManager(root: store.root, maps: store.maps, catalog: catalog, transfer: transport)
        try await manager.start()
        let id = operation.id
        let expected = MapPackOperation.Phase.failed(retries == 2 ? .retryLimit : .http(status))
        _ = try await mapTestWait(await manager.updates()) { snapshot in
            snapshot.operations.contains { $0.id == id && $0.phase == expected }
        }
        #expect(indexRequests.withLock { $0 } == (retries == 2 ? 0 : 1))
        #expect(transport.requestCount == 0)
    }

    enum RemovalConflictRecovery: CaseIterable, Sendable { case durable, activate, restart }

    @Test(arguments: RemovalConflictRecovery.allCases)
    func deferredRemovalReportsAnArchiveMovedDuringTheRide(_ recovery: RemovalConflictRecovery) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        let blocked = OSAllocatedUnfairLock(initialState: recovery != .durable)
        let scenario = Scenario(
            root: root, packs: ["north": bytes],
            saveJournal: { candidate in
                if blocked.withLock({ $0 }),
                    candidate.operations.contains(where: { $0.phase == .failed(.changedOnDisk) })
                {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try store.save(candidate)
            })
        try await scenario.install("north", bytes: bytes)

        let moved = root.appending(path: "north.pmtiles")
        let removal = try await moveWhileRemoving(scenario, to: moved)
        if recovery != .durable {
            _ = try await mapTestWait(await scenario.manager.updates()) { $0.storageError == .noSpace }
            #expect(try store.load().commit == nil)
            #expect(try store.load().operations.first { $0.id == removal }?.phase == .waitingForReaders)
        }
        blocked.withLock { $0 = false }
        let recovered = recovery == .restart ? Scenario(root: root, packs: ["north": bytes]) : scenario
        if recovery != .durable { try await recovered.manager.start() }
        let failed = try await recovered.wait(removal, .failed(.changedOnDisk))
        #expect(failed.inventory.isEmpty)
        #expect(failed.storageError == nil)
        let saved = try store.load()
        #expect(saved.commit == nil)
        #expect(saved.records.isEmpty)
        #expect(saved.operations.first { $0.id == removal }?.phase == .failed(.changedOnDisk))
        #expect(try Data(contentsOf: moved) == bytes)
    }

    private func moveWhileRemoving(_ scenario: Scenario, to destination: URL) async throws -> UUID {
        let reader = try await scenario.access.acquireReader()
        defer { withExtendedLifetime(reader) {} }
        let removal = try await scenario.manager.remove("north")
        _ = try await scenario.wait(removal, .waitingForReaders)
        try FileManager.default.moveItem(at: scenario.store.file(named: "north.pmtiles"), to: destination)
        return removal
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

    enum RestoredStage: CaseIterable, Sendable { case inactive, buffered, corrupted }

    @Test(arguments: RestoredStage.allCases)
    func restoredStageInstallsWithoutDownloadingAgain(_ mode: RestoredStage) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let (barriers, sink) = AsyncStream.makeStream(of: MapBackgroundBarrier.self)
        defer { sink.finish() }
        let scenario = Scenario(root: root, packs: ["north": bytes], finishBackground: { sink.yield($0) })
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
        let stage = MapTransfer.stagedURL(for: attempt, in: store.staging)
        let request = MapTestTransfer.Request(
            attempt: attempt, url: region.url(relativeTo: MapManifest.server), cellular: false)
        let stagedBytes = mode == .corrupted ? Data(repeating: 0, count: bytes.count) : bytes
        try stagedBytes.write(to: stage)
        if mode != .inactive { scenario.transfer.send(request, result: .success(stage)) }
        try await scenario.manager.start()
        let expected: MapPackOperation.Phase = mode == .corrupted ? .failed(.integrity) : .complete
        _ = try await scenario.wait(id, expected)
        #expect(await scenario.transfer.activeAttempts().isEmpty)
        scenario.transfer.send(request, result: .success(stage))
        let barrier = MapBackgroundBatches().emit("wifi")
        scenario.transfer.finishBackground(barrier)
        _ = try await mapTestWait(barriers) { $0 == barrier }
        #expect(await scenario.transfer.activeAttempts().isEmpty)
        #expect(await scenario.manager.operation(id)?.phase == expected)
        let installed = store.file(named: "north.pmtiles")
        if mode == .corrupted {
            #expect(try !MapPackStore.itemExists(installed))
        } else {
            #expect(try Data(contentsOf: installed) == bytes)
        }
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
            saveJournal: (@Sendable (MapPackJournal) throws -> Void)? = nil,
            finishBackground: @escaping @Sendable (MapBackgroundBarrier) async -> Void = { _ in },
            backgroundFlushTimeout: Duration = .seconds(5)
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
                transfer: transport, capacity: capacity, verifyArchive: verifyArchive, saveJournal: saveJournal,
                finishBackground: finishBackground, backgroundFlushTimeout: backgroundFlushTimeout)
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
