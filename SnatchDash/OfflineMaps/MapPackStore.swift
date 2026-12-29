import CryptoKit
import Darwin
import Foundation

struct MapPackStore: Sendable {
    static let application = MapPackStore(
        root: URL.applicationSupportDirectory.appending(path: "OfflineMaps"),
        maps: URL.documentsDirectory.appending(path: "maps"))

    let root: URL
    let maps: URL
    var staging: URL { root.appending(path: "staging", directoryHint: .isDirectory) }
    private var journalURL: URL { root.appending(path: "journal.json") }
    private var receiptURL: URL { root.appending(path: "pending-completion.json") }

    func prepare() throws {
        try FileManager.default.createDirectory(at: maps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Self.excludeFromBackup(root)
    }

    func load() throws -> MapPackJournal {
        do {
            let journal = try JSONDecoder().decode(MapPackJournal.self, from: Data(contentsOf: journalURL))
            guard journal.records.allSatisfy({ $0.key == $0.value.region.code }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return journal
        } catch CocoaError.fileReadNoSuchFile {
            return MapPackJournal()
        }
    }

    func save(_ journal: MapPackJournal) throws {
        try JSONEncoder().encode(journal).write(
            to: journalURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func saveReceipt(_ receipt: MapCompletionReceipt) throws {
        try JSONEncoder().encode(receipt).write(
            to: receiptURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func loadReceipt() throws -> MapCompletionReceipt? {
        do {
            return try JSONDecoder().decode(MapCompletionReceipt.self, from: Data(contentsOf: receiptURL))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func removeReceipt() throws {
        do {
            try FileManager.default.removeItem(at: receiptURL)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return
        }
    }

    func inventory(_ records: [String: MapPackRecord]) throws -> [MapPackInventory] {
        let records = try Self.recordsByName(records)
        let files = try FileManager.default.contentsOfDirectory(
            at: maps, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var result: [MapPackInventory] = []
        for file in files where file.pathExtension.lowercased() == "pmtiles" {
            guard let identity = try Self.identity(file) else { continue }
            let name = file.lastPathComponent
            let record = records[name].flatMap { $0.identity == identity ? $0 : nil }
            result.append(
                MapPackInventory(fileName: name, size: identity.size, origin: record.map { .managed($0) } ?? .manual))
        }
        return result.sorted { $0.fileName < $1.fileName }
    }

    /// Call while holding a ride reader lease. A bad registry never prevents opening the files.
    func rideRecords(in directory: URL) -> [String: MapPackRecord] {
        guard directory.standardizedFileURL.path == maps.standardizedFileURL.path, let journal = try? load(),
            var records = try? Self.recordsByName(journal.records)
        else { return [:] }
        if let code = journal.commit?.code, let record = journal.records[code] {
            records[record.region.fileName] = nil
        }
        return records
    }

    private static func recordsByName(_ records: [String: MapPackRecord]) throws -> [String: MapPackRecord] {
        var index: [String: MapPackRecord] = [:]
        index.reserveCapacity(records.count)
        for record in records.values {
            guard index.updateValue(record, forKey: record.region.fileName) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return index
    }

    static func rideDigest(
        for file: URL, record: MapPackRecord?, hash: (URL) throws -> Data = digestBytes
    ) throws -> Data {
        if let record, record.region.fileName == file.lastPathComponent,
            record.region.size == record.identity.size, (try? identity(file)) == record.identity,
            let cached = decodeDigest(record.region.sha256)
        {
            return cached
        }
        return try hash(file)
    }

    private static func decodeDigest(_ hex: String) -> Data? {
        let bytes = hex.utf8
        guard bytes.count == 64 else { return nil }
        var digest = Data(capacity: 32)
        var iterator = bytes.makeIterator()
        while let high = iterator.next(), let low = iterator.next() {
            guard let high = hexValue(high), let low = hexValue(low) else { return nil }
            digest.append(high << 4 | low)
        }
        return digest
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    func requireCapacity(for size: Int64) throws {
        let (needed, overflow) = size.addingReportingOverflow(64 << 20)
        let available = try staging.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        guard !overflow, let available, available >= needed else { throw MapPackFailure.noSpace }
    }

    func file(named name: String) -> URL { maps.appending(path: name) }

    func stageRecord(
        region: MapManifest.Region, generatedAt: String, stage: URL, verifiedIdentity: MapFileIdentity
    ) throws -> MapPackRecord {
        guard verifiedIdentity.size == region.size, try Self.identity(stage) == verifiedIdentity else {
            throw MapPackFailure.integrity
        }
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: stage.path)
        try Self.excludeFromBackup(stage)
        return MapPackRecord(region: region, generatedAt: generatedAt, installedAt: Date(), identity: verifiedIdentity)
    }

    func changeFile(_ commit: MapPackJournal.Commit, stage: URL?, persistIntent: () throws -> Void) throws {
        let filename = (commit.new ?? commit.old)?.region.fileName ?? commit.code + ".pmtiles"
        let target = file(named: filename)
        var coordinationError: NSError?
        var outcome: Result<Void, any Error>?
        NSFileCoordinator().coordinate(
            writingItemAt: target, options: stage == nil ? .forDeleting : .forReplacing, error: &coordinationError
        ) { coordinated in
            outcome = Result {
                try Self.applyCoordinatedChange(
                    commit, stage: stage, target: target, coordinated: coordinated, persistIntent: persistIntent)
            }
        }
        if let coordinationError {
            if stage == nil, Self.isMissing(coordinationError) { throw MapPackFailure.changedOnDisk }
            throw coordinationError
        }
        guard let outcome else { throw MapPackFailure.changedOnDisk }
        try outcome.get()
    }

    static func applyCoordinatedChange(
        _ commit: MapPackJournal.Commit, stage: URL?, target: URL, coordinated: URL,
        hash: (URL) throws -> Data = digestBytes, persistIntent: () throws -> Void
    ) throws {
        guard coordinated.standardizedFileURL.path == target.standardizedFileURL.path,
            try matches(commit.old, at: coordinated, hash: hash)
        else { throw MapPackFailure.changedOnDisk }

        func checkStage(_ stage: URL) throws {
            guard let verified = commit.new?.identity, try identity(stage) == verified else {
                throw MapPackFailure.integrity
            }
        }
        if let stage { try checkStage(stage) }
        try persistIntent()
        guard try matchesIdentity(commit.old, at: coordinated) else { throw MapPackFailure.changedOnDisk }
        if let stage {
            try checkStage(stage)
            try publish(stage, to: coordinated, replacing: commit.old != nil)
        } else {
            do {
                try FileManager.default.removeItem(at: coordinated)
            } catch let error as NSError where isMissing(error) {
                throw MapPackFailure.changedOnDisk
            }
        }
    }

    private static func isMissing(_ error: NSError) -> Bool {
        switch (error.domain, error.code) {
        case (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSCocoaErrorDomain, NSFileReadNoSuchFileError),
            (NSPOSIXErrorDomain, Int(ENOENT)):
            true
        default:
            false
        }
    }

    func resolving(_ journal: MapPackJournal) throws -> MapPackJournal {
        guard let commit = journal.commit else { return journal }
        var journal = journal
        let target = file(named: (commit.new ?? commit.old)?.region.fileName ?? commit.code + ".pmtiles")
        let phase: MapPackOperation.Phase?
        if try Self.matches(commit.new, at: target) {
            journal.records[commit.code] = commit.new
            phase = .complete
        } else if try !Self.matches(commit.old, at: target) {
            journal.records[commit.code] = nil
            phase = .failed(.changedOnDisk)
        } else {
            phase = nil
        }
        if let phase, let index = journal.operations.firstIndex(where: { $0.id == commit.operation }) {
            journal.operations[index].phase = phase
            journal.operations[index].resumeData = nil
            journal.operations[index].verifiedIdentity = nil
        }
        journal.commit = nil
        return journal
    }

    func discardOrphans(keeping ids: Set<UUID>) throws {
        for file in try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), !ids.contains(id) else {
                continue
            }
            try FileManager.default.removeItem(at: file)
        }
    }

    static func stageExists(_ file: URL) throws -> Bool { try identity(file) != nil }

    static func itemExists(_ file: URL) throws -> Bool { try attributes(file) != nil }

    @concurrent static func verifyInBackground(_ region: MapManifest.Region, _ file: URL) async throws
        -> MapFileIdentity
    {
        try verify(region, at: file)
    }

    static func verify(_ region: MapManifest.Region, at file: URL) throws -> MapFileIdentity {
        guard let verified = try identity(file), verified.size == region.size,
            try digest(file) == region.sha256.lowercased(), try identity(file) == verified
        else { throw MapPackFailure.integrity }
        return verified
    }

    private static func digest(_ url: URL) throws -> String {
        try digestBytes(url).map { String(format: "%02x", $0) }.joined()
    }

    static func digestBytes(_ url: URL) throws -> Data {
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var sha = SHA256()
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            sha.update(data: chunk)
        }
        try Task.checkCancellation()
        return Data(sha.finalize())
    }

    private static func matchesIdentity(_ record: MapPackRecord?, at file: URL) throws -> Bool {
        if let record { return try identity(file) == record.identity }
        return try attributes(file) == nil
    }

    private static func matches(
        _ record: MapPackRecord?, at file: URL, hash: (URL) throws -> Data = digestBytes
    ) throws -> Bool {
        guard let record else { return try attributes(file) == nil }
        guard try identity(file) == record.identity, let expected = decodeDigest(record.region.sha256),
            try hash(file) == expected
        else { return false }
        return try identity(file) == record.identity
    }

    private static func attributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
    }

    static func identity(_ url: URL) throws -> MapFileIdentity? {
        guard let info = try attributes(url), info[.type] as? FileAttributeType == .typeRegular,
            let inode = info[.systemFileNumber] as? NSNumber, let device = info[.systemNumber] as? NSNumber,
            let size = info[.size] as? NSNumber, let date = info[.modificationDate] as? Date
        else { return nil }
        return MapFileIdentity(
            inode: inode.uint64Value, device: device.uint64Value, size: size.int64Value, modifiedAt: date)
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private static func publish(_ stage: URL, to target: URL, replacing: Bool) throws {
        let result: Int32 = stage.withUnsafeFileSystemRepresentation { source in
            target.withUnsafeFileSystemRepresentation { destination in
                guard let source, let destination else { return -1 }
                return renamex_np(source, destination, replacing ? 0 : UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else {
            let code = errno
            if code == EEXIST { throw MapPackFailure.changedOnDisk }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }
}
