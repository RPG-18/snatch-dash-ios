import CryptoKit
import Darwin
import Foundation
import Testing

@testable import SnatchDash

struct MapPackStoreTests {
    @Test func inventoryDistinguishesManualAndManagedWithoutFollowingLinks() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = MapPackManagerTests.Scenario(root: root, packs: ["north": bytes])
        let manager = scenario.manager
        let store = scenario.store
        #expect(try await manager.reconcileInventory().inventory.isEmpty)
        try await scenario.install("north", bytes: bytes)
        let installed = try await manager.reconcileInventory().inventory
        guard case .managed = try #require(installed.first).origin else {
            Issue.record("Expected installed map to remain owned after rename")
            return
        }
        let source = store.file(named: "north.pmtiles")
        let manual = store.file(named: "manual.pmtiles")
        try bytes.write(to: manual)
        try FileManager.default.createSymbolicLink(at: store.file(named: "alias.pmtiles"), withDestinationURL: manual)
        let swapped = try MapTestFiles.archive("external edit")
        try swapped.write(to: source, options: .atomic)
        let changed = try await manager.reconcileInventory().inventory
        #expect(changed.map(\.fileName) == ["manual.pmtiles", "north.pmtiles"])
        #expect(changed.allSatisfy { $0.origin == .manual })
        await #expect(throws: MapPackFailure.changedOnDisk) { try await manager.remove("north") }
        #expect(try Data(contentsOf: source) == swapped)
        try FileManager.default.removeItem(at: source)
        #expect(try await manager.reconcileInventory().inventory.map(\.fileName) == ["manual.pmtiles"])
    }

    enum RideDigestCase: CaseIterable, Sendable {
        case matching, replacement, modifiedTime, otherDirectory, badHash, manual, pending, missingRegistry,
            corruptRegistry
        case duplicateName
    }

    @Test(arguments: RideDigestCase.allCases)
    func rideReusesOnlyUnchangedManagedArchiveHashes(_ mode: RideDigestCase) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let fixture = MapPackManagerTests.Scenario(root: root, packs: ["north": bytes])
        try await fixture.install("north", bytes: bytes)
        let store = fixture.store
        var file = store.file(named: "north.pmtiles")
        var actual = bytes
        var journal = try store.load()
        let record = try #require(journal.records["north"])
        switch mode {
        case .matching: break
        case .replacement:
            actual = Data(repeating: 0, count: bytes.count)
            try actual.write(to: file, options: .atomic)
        case .modifiedTime:
            try FileManager.default.setAttributes(
                [.modificationDate: record.identity.modifiedAt.addingTimeInterval(10)], ofItemAtPath: file.path)
        case .otherDirectory:
            let outside = root.appending(path: "outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            let original = file
            file = outside.appending(path: file.lastPathComponent)
            // Preserve inode and mtime so only the directory check distinguishes this file.
            try FileManager.default.linkItem(at: original, to: file)
        case .badHash:
            let badRegion = MapManifest.Region(
                code: record.region.code, path: record.region.path, size: record.region.size,
                sha256: String(repeating: "g", count: 64))
            journal.records["north"] = MapPackRecord(
                region: badRegion, generatedAt: record.generatedAt, installedAt: record.installedAt,
                identity: record.identity)
            try store.save(journal)
        case .manual:
            file = store.file(named: "manual.pmtiles")
            try bytes.write(to: file)
        case .pending:
            journal.commit = .init(operation: UUID(), code: "north", old: record, new: nil)
            try store.save(journal)
        case .missingRegistry:
            try FileManager.default.removeItem(at: store.root.appending(path: "journal.json"))
        case .corruptRegistry:
            try Data("{".utf8).write(to: store.root.appending(path: "journal.json"), options: .atomic)
        case .duplicateName:
            journal.records["alias"] = record
            try store.save(journal)
        }
        let expected = Data(SHA256.hash(data: actual))
        var reads = 0
        for _ in 0..<2 {
            let lease = try await fixture.access.acquireReader()
            defer { withExtendedLifetime(lease) {} }
            let records = store.rideRecords(in: file.deletingLastPathComponent())
            let digest = try MapPackStore.rideDigest(for: file, record: records[file.lastPathComponent]) {
                reads += 1
                return try MapPackStore.digestBytes($0)
            }
            #expect(digest == expected)
            #expect(digest.count == 32)
        }
        #expect(reads == (mode == .matching ? 0 : 2))
        if mode == .duplicateName {
            try await assertDuplicateJournalRecovery(store: store, journal: journal, file: file, bytes: bytes)
        }
    }

    private func assertDuplicateJournalRecovery(
        store: MapPackStore, journal: MapPackJournal, file: URL, bytes: Data
    ) async throws {
        let journalURL = store.root.appending(path: "journal.json")
        let original = try Data(contentsOf: journalURL)
        #expect {
            try store.inventory(journal.records)
        } throws: { ($0 as? CocoaError)?.code == .fileReadCorruptFile }
        let manager = MapPackManager(
            root: store.root, maps: store.maps, transfer: MapTestTransfer(staging: store.staging))
        await #expect {
            try await manager.start()
        } throws: { ($0 as? CocoaError)?.code == .fileReadCorruptFile }
        let failed = await manager.snapshot()
        #expect(failed.storageError == .storage(CocoaError.fileReadCorruptFile.rawValue))
        #expect(failed.inventory.isEmpty)
        #expect(try Data(contentsOf: journalURL) == original)
        #expect(try Data(contentsOf: file) == bytes)

        var corrected = journal
        corrected.records["alias"] = nil
        try store.save(corrected)
        try await manager.start()
        let recovered = await manager.snapshot()
        let record = try #require(corrected.records["north"])
        #expect(recovered.storageError == nil)
        #expect(recovered.inventory.map(\.origin) == [.managed(record)])
    }

    @Test func unreadableDirectoryIsNotReportedAsAnEmptyInventory() throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        try store.prepare()
        try MapTestFiles.archive().write(to: store.file(named: "manual.pmtiles"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: store.maps.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.maps.path) }
        #expect(throws: (any Error).self) { try store.inventory([:]) }
    }

    @Test(arguments: [false, true])
    func coordinatedRemovalRejectsMovedArchive(_ sameName: Bool) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = MapPackManagerTests.Scenario(root: root, packs: ["north": bytes])
        try await scenario.install("north", bytes: bytes)
        let store = scenario.store
        let record = try #require(try store.load().records["north"])
        let original = store.file(named: record.region.fileName)
        let moved = sameName ? root.appending(path: record.region.fileName) : store.file(named: "renamed.pmtiles")
        try FileManager.default.moveItem(at: original, to: moved)
        #expect(try MapPackStore.identity(moved) == record.identity)

        let intent = MapPackJournal.Commit(operation: UUID(), code: "north", old: record, new: nil)
        #expect(throws: MapPackFailure.changedOnDisk) {
            try MapPackStore.applyCoordinatedChange(intent, stage: nil, target: original, coordinated: moved) {
                Issue.record("Persisted removal intent for a moved archive")
            }
        }
        #expect(try Data(contentsOf: moved) == bytes)
    }

    @Test(arguments: [false, true])
    func archiveChangedWhileHashingIsNotMutated(_ replacing: Bool) async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let manual = try MapTestFiles.archive("manual")
        let scenario = MapPackManagerTests.Scenario(root: root, packs: ["north": bytes])
        try await scenario.install("north", bytes: bytes)
        let store = scenario.store
        let record = try #require(try store.load().records["north"])
        let target = store.file(named: record.region.fileName)
        let stage = replacing ? MapTransfer.stagedURL(for: UUID(), in: store.staging) : nil
        let replacement: MapPackRecord?
        if let stage {
            try bytes.write(to: stage)
            replacement = try store.stageRecord(
                region: record.region, generatedAt: "next", stage: stage,
                verifiedIdentity: MapPackStore.verify(record.region, at: stage))
        } else {
            replacement = nil
        }
        let intent = MapPackJournal.Commit(operation: UUID(), code: "north", old: record, new: replacement)
        #expect(throws: MapPackFailure.changedOnDisk) {
            try MapPackStore.applyCoordinatedChange(
                intent, stage: stage, target: target, coordinated: target,
                hash: { file in
                    let digest = try MapPackStore.digestBytes(file)
                    try manual.write(to: file, options: .atomic)
                    return digest
                }, persistIntent: { Issue.record("Persisted intent after the archive changed during hashing") })
        }
        #expect(try Data(contentsOf: target) == manual)
        if let stage { #expect(try Data(contentsOf: stage) == bytes) }
        #expect(try store.load().commit == nil)
    }

    @Test func failedRemovalIntentLeavesArchiveIntact() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = MapPackManagerTests.Scenario(root: root, packs: ["north": bytes])
        try await scenario.install("north", bytes: bytes)
        let store = scenario.store
        let record = try #require(try store.load().records["north"])
        let target = store.file(named: record.region.fileName)
        let intent = MapPackJournal.Commit(operation: UUID(), code: "north", old: record, new: nil)
        #expect {
            try store.changeFile(intent, stage: nil) { throw CocoaError(.fileWriteOutOfSpace) }
        } throws: { ($0 as? CocoaError)?.code == .fileWriteOutOfSpace }
        #expect(try Data(contentsOf: target) == bytes)
        #expect(try store.load().commit == nil)
    }

    @Test func alreadyRemovedArchiveIsNotDeletedAgainAfterRestart() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = try MapTestFiles.archive()
        let scenario = MapPackManagerTests.Scenario(root: root, packs: ["north": bytes])
        try await scenario.install("north", bytes: bytes)
        let store = scenario.store
        var journal = try store.load()
        let old = try #require(journal.records["north"])
        var op = MapPackOperation(id: UUID(), code: "north", command: .remove)
        op.phase = .waitingForReaders
        let intent = MapPackJournal.Commit(operation: op.id, code: op.code, old: old, new: nil)
        journal.operations = [op]
        journal.commit = intent
        try store.changeFile(intent, stage: nil) { try store.save(journal) }
        let manual = try MapTestFiles.archive("manual")
        try manual.write(to: store.file(named: old.region.fileName))
        let resolved = try store.resolving(store.load())
        #expect(try store.load().commit?.operation == op.id)
        try store.save(resolved)
        let recovered = try store.load()
        #expect(recovered.commit == nil)
        #expect(recovered.operations.first?.phase == .failed(.changedOnDisk))
        #expect(recovered.records.isEmpty)
        #expect(try store.inventory(recovered.records).first?.origin == .manual)
        #expect(try Data(contentsOf: store.file(named: old.region.fileName)) == manual)
    }

    @Test(arguments: [false, true])
    func recoversIntentOnEitherSideOfRename(_ fileWasPublished: Bool) throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MapPackStore(root: root.appending(path: "state"), maps: root.appending(path: "maps"))
        try store.prepare()
        let archive = try MapTestFiles.archive()
        let attempt = UUID()
        let stage = MapTransfer.stagedURL(for: attempt, in: store.staging)
        try archive.write(to: stage)
        let region = MapManifest.Region(
            code: "north", path: "north.pmtiles", size: Int64(archive.count), sha256: MapTestFiles.digest(archive))
        let verified = try MapPackStore.verify(region, at: stage)
        let record = try store.stageRecord(
            region: region, generatedAt: "first", stage: stage, verifiedIdentity: verified)
        var operation = MapPackOperation(id: UUID(), code: "north", command: .install(allowsCellular: false))
        operation.phase = .waitingForReaders
        operation.attemptID = attempt
        let intent = MapPackJournal.Commit(operation: operation.id, code: "north", old: nil, new: record)
        let journal = MapPackJournal(operations: [operation], commit: intent)
        if fileWasPublished {
            try store.changeFile(intent, stage: stage) { try store.save(journal) }
        } else {
            try store.save(journal)
        }
        let resolved = try store.resolving(store.load())
        #expect(try store.load().commit?.operation == operation.id)
        try store.save(resolved)
        let restored = try store.load()
        #expect(restored.commit == nil)
        #expect(restored.operations.first?.phase == (fileWasPublished ? .complete : .waitingForReaders))
        #expect(restored.records["north"] == (fileWasPublished ? record : nil))
        #expect(try MapPackStore.itemExists(stage) != fileWasPublished)
    }
}
