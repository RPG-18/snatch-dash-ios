#if DEBUG
    import Darwin
    import Foundation
    import os

    struct AcceptanceEvent: Codable, Sendable {
        enum Source: String, Codable, Sendable {
            case app, `operator`, external
        }

        struct Details: Codable, Sendable {
            struct Environment: Codable, Sendable {
                let appVersion: String
                let build: String
                let bundleID: String
                let hardwareModel: String
                let osVersion: String
                let isSimulator: Bool
                let isStand: Bool?
                let dashModel: String
                let dashFirmware: String
                let sim: String
                let conditions: String

                init(
                    dashModel: String, dashFirmware: String, sim: String = "unknown", conditions: String = "",
                    isStand: Bool? = nil
                ) {
                    let bundle = Bundle.main
                    appVersion =
                        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
                    build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
                    bundleID = bundle.bundleIdentifier ?? "unknown"
                    hardwareModel = Self.readHardwareModel()
                    let version = ProcessInfo.processInfo.operatingSystemVersion
                    osVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
                    #if targetEnvironment(simulator)
                        isSimulator = true
                    #else
                        isSimulator = false
                    #endif
                    self.dashModel = dashModel
                    self.dashFirmware = dashFirmware
                    self.sim = sim
                    self.conditions = conditions
                    self.isStand = isStand
                }

                private static func readHardwareModel() -> String {
                    #if targetEnvironment(simulator)
                        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
                            return model
                        }
                    #endif
                    var info = utsname()
                    guard uname(&info) == 0 else { return "unknown" }
                    return withUnsafeBytes(of: &info.machine) {
                        String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                    }
                }
            }

            struct Observation: Codable, Sendable {
                var note: String? = nil
                var reason: String? = nil
            }

            var environment: Environment? = nil
            var observation: Observation? = nil
            var signing: AcceptanceSigning? = nil
            var wan: AcceptanceWAN.Result? = nil
            var flags: [String: Bool] = [:]
            var counts: [String: Int64] = [:]
            var measurements: [String: Double] = [:]
            // Only app-defined codes and correlation identifiers; not connection settings or raw errors.
            var codes: [String: String] = [:]
        }

        let schemaVersion: Int
        fileprivate(set) var seq: Int
        fileprivate(set) var utc: Date
        fileprivate(set) var elapsedMs: Int
        let processID: UUID
        let runID: UUID
        let attemptID: UUID?
        let taskIDs: [String]
        let source: Source
        let event: String
        fileprivate(set) var details: Details
        let sessionID: UUID?
        let streamID: UUID?

        init(
            runID: UUID, attemptID: UUID? = nil, taskIDs: [String] = [], source: Source = .app,
            event: String, details: Details = .init(), sessionID: UUID? = nil, streamID: UUID? = nil
        ) {
            schemaVersion = 1
            seq = 0
            utc = Date(timeIntervalSince1970: 0)
            elapsedMs = 0
            processID = AcceptanceJournal.processID
            self.runID = runID
            self.attemptID = attemptID
            self.taskIDs = taskIDs
            self.source = source
            self.event = event
            self.details = details
            self.sessionID = sessionID
            self.streamID = streamID
        }
    }

    final class AcceptanceJournal: Sendable {
        enum Failure: Error, Equatable, Sendable {
            case storage, alreadyActive, noActiveRun, invalidEvent, notFound, unreadable
        }

        struct Snapshot: Sendable {
            enum Status: String, Sendable {
                case active, interrupted, finished
            }

            let runID: UUID
            let events: [AcceptanceEvent]
            let status: Status
            let hasEvidenceLoss: Bool
            var lastSeq: Int { events.last?.seq ?? 0 }
        }

        private struct Pending {
            let event: AcceptanceEvent
            let checkpoint: Bool
        }

        private struct Loss {
            var marker: AcceptanceEvent
            var count: Int64 = 1
        }

        private struct Admission {
            var runID: UUID?
            var accepting = false
            var failedRunID: UUID?
            var seq = 0
            var drainScheduled = false
            var pending: [Pending] = []
            var loss: Loss?
        }

        // Only the private serial queue reads or mutates this state. Producers never touch the file handle.
        private final class Writer: @unchecked Sendable {
            var openFile: FileHandle?
            var runID: UUID?
            let encoder = JSONEncoder()

            init() {
                encoder.dateEncodingStrategy = .custom { date, encoder in
                    var value = encoder.singleValueContainer()
                    try value.encode(date.formatted(AcceptanceJournal.utcFormat))
                }
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            }

            func append(_ event: AcceptanceEvent, checkpoint: Bool) throws {
                guard let openFile else { throw Failure.noActiveRun }
                var line = try encoder.encode(event)
                line.append(0x0A)
                try openFile.write(contentsOf: line)
                if checkpoint { try openFile.synchronize() }
            }
        }

        static let startedEvent = "runStarted"
        static let finishedEvent = "runFinished"
        static let lossEvent = "evidenceLost"
        static let defaultRoot: URL = {
            #if targetEnvironment(simulator)
                if let value = ProcessInfo.processInfo.environment["SNATCHDASH_UI_TEST_RUN_ID"],
                    let id = UUID(uuidString: value)
                {
                    return FileManager.default.temporaryDirectory
                        .appending(path: "AcceptanceUITests")
                        .appending(path: id.uuidString, directoryHint: .isDirectory)
                }
            #endif
            return URL.applicationSupportDirectory.appending(path: "Acceptance", directoryHint: .isDirectory)
        }()
        fileprivate static let processID = UUID()
        private static let utcFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

        private let root: URL
        private let capacity: Int
        private let onFailure: @Sendable (Failure) -> Void
        private let queue = DispatchQueue(label: "SnatchDash.AcceptanceJournal", qos: .utility)
        private let admission = OSAllocatedUnfairLock(initialState: Admission())
        private let writer = Writer()

        init(
            root: URL = AcceptanceJournal.defaultRoot,
            capacity: Int = 512,
            onFailure: @escaping @Sendable (Failure) -> Void = { _ in }
        ) {
            precondition(capacity > 0)
            self.root = root
            self.capacity = capacity
            self.onFailure = onFailure
            _ = DashTiming.processOrigin
        }

        static func elapsedMilliseconds(at instant: ContinuousClock.Instant) -> Int {
            Int(elapsedMilliseconds(DashTiming.processOrigin.duration(to: instant)))
        }

        static func elapsedMilliseconds(_ elapsed: Duration) -> Int64 {
            let parts = elapsed.components
            return parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
        }

        func start(_ header: AcceptanceEvent) async throws {
            guard header.event == Self.startedEvent else { throw Failure.invalidEvent }
            let event = Self.stamped(header, seq: 1)
            try await submit {
                guard self.writer.openFile == nil else { throw Failure.alreadyActive }
                do {
                    self.writer.openFile = try self.createLog(runID: event.runID)
                    self.writer.runID = event.runID
                    try self.writer.append(event, checkpoint: true)
                    self.admission.withLock { state in
                        state.runID = event.runID
                        state.accepting = true
                        state.failedRunID = nil
                        state.seq = event.seq
                    }
                } catch Failure.invalidEvent {
                    throw Failure.invalidEvent
                } catch {
                    throw self.failWriting(runID: event.runID)
                }
            }
        }

        /// Records at the callback boundary without waiting for disk. A false result means this event was not admitted.
        @discardableResult
        func ingest(_ event: AcceptanceEvent, checkpoint: Bool = false) -> Bool {
            guard event.event != Self.startedEvent, event.event != Self.finishedEvent, event.event != Self.lossEvent
            else {
                return false
            }
            return admission.withLock { state in
                guard state.accepting, state.runID == event.runID else { return false }
                if state.loss != nil {
                    state.loss?.count += 1
                    return false
                }
                state.seq += 1
                guard state.pending.count < capacity else {
                    let loss = AcceptanceEvent(runID: event.runID, event: Self.lossEvent)
                    state.loss = Loss(marker: Self.stamped(loss, seq: state.seq))
                    return false
                }
                state.pending.append(Pending(event: Self.stamped(event, seq: state.seq), checkpoint: checkpoint))
                if !state.drainScheduled {
                    state.drainScheduled = true
                    queue.async { self.drain() }
                }
                return true
            }
        }

        /// Synchronizes all events admitted before this call, including any loss marker.
        func flush() async throws {
            try await submit {
                if self.admission.withLock({ $0.failedRunID != nil }) { throw Failure.storage }
                guard let runID = self.writer.runID else { return }
                do {
                    try self.writer.openFile?.synchronize()
                } catch {
                    throw self.failWriting(runID: runID)
                }
            }
        }

        /// Closes admission before queuing the final durable record; late callbacks cannot follow it.
        func finish(_ event: AcceptanceEvent) async throws {
            guard event.event == Self.finishedEvent else { throw Failure.invalidEvent }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                admission.withLock { state in
                    guard state.accepting, state.runID == event.runID else {
                        continuation.resume(
                            throwing: state.failedRunID == event.runID ? Failure.storage : Failure.noActiveRun)
                        return
                    }
                    state.accepting = false
                    let final = Self.stamped(event, seq: state.seq + 1)
                    queue.async { continuation.resume(with: Result { try self.close(final) }) }
                }
            }
        }

        func snapshot(runID: UUID) async throws -> Snapshot {
            try await submit { try self.readSnapshot(runID: runID).snapshot }
        }

        func history() async throws -> [Snapshot] {
            try await submit {
                let folders: [URL]
                do {
                    folders = try FileManager.default.contentsOfDirectory(
                        at: self.root, includingPropertiesForKeys: nil)
                } catch let error as CocoaError where Self.isMissing(error) {
                    return []
                } catch {
                    throw Failure.storage
                }
                var snapshots: [Snapshot] = []
                for folder in folders {
                    guard let runID = UUID(uuidString: folder.lastPathComponent) else { continue }
                    do {
                        snapshots.append(try self.readSnapshot(runID: runID).snapshot)
                    } catch Failure.notFound, Failure.unreadable {
                        // A launch interrupted before its first complete record has no run to recover.
                        continue
                    }
                }
                return snapshots.sorted {
                    let left = $0.events[0].utc
                    let right = $1.events[0].utc
                    return left == right ? $0.runID.uuidString < $1.runID.uuidString : left > right
                }
            }
        }

        /// Both local files refer to the same fixed record prefix, even if acquisition continues during reporting.
        func export(runID: UUID, report: @escaping @Sendable (Snapshot) -> String) async throws -> [URL] {
            try await submit {
                if self.writer.runID == runID {
                    do {
                        try self.writer.openFile?.synchronize()
                    } catch {
                        throw self.failWriting(runID: runID)
                    }
                }
                let (snapshot, events) = try self.readSnapshot(runID: runID)
                let markdown = report(snapshot)
                let folder = FileManager.default.temporaryDirectory
                    .appending(path: "SnatchDashAcceptance", directoryHint: .isDirectory)
                    .appending(path: UUID().uuidString, directoryHint: .isDirectory)
                let jsonl = folder.appending(path: "events.jsonl")
                let reportFile = folder.appending(path: "report.md")
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                    try events.write(to: jsonl, options: options)
                    try Data(markdown.utf8).write(to: reportFile, options: options)
                    return [jsonl, reportFile]
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw Failure.storage
                }
            }
        }
    }

    private extension AcceptanceJournal {
        static func stamped(_ event: AcceptanceEvent, seq: Int) -> AcceptanceEvent {
            var stamped = event
            stamped.seq = seq
            stamped.utc = Date()
            stamped.elapsedMs = elapsedMilliseconds(at: ContinuousClock.now)
            return stamped
        }

        func submit<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
            try await withCheckedThrowingContinuation { continuation in
                // Queue submission and admission are ordered by the same lock.
                admission.withLock { _ in
                    queue.async { continuation.resume(with: Result(catching: body)) }
                }
            }
        }

        func drain() {
            let (batch, loss) = admission.withLock { state in
                let work = (state.pending, state.loss)
                state.pending = []
                state.loss = nil
                state.drainScheduled = false
                return work
            }
            guard let runID = writer.runID else { return }
            do {
                for item in batch {
                    try writer.append(item.event, checkpoint: item.checkpoint)
                }
                if var loss {
                    loss.marker.details.counts["dropped"] = loss.count
                    try writer.append(loss.marker, checkpoint: true)
                }
            } catch {
                _ = failWriting(runID: runID)
            }
        }

        func close(_ final: AcceptanceEvent) throws {
            guard writer.runID == final.runID, let openFile = writer.openFile else { throw Failure.storage }
            do {
                try writer.append(final, checkpoint: true)
                try openFile.close()
                writer.openFile = nil
                writer.runID = nil
                admission.withLock { $0.runID = nil }
            } catch {
                throw failWriting(runID: final.runID)
            }
        }

        func failWriting(runID: UUID) -> Failure {
            try? writer.openFile?.close()
            writer.openFile = nil
            writer.runID = nil
            admission.withLock { state in
                state.runID = nil
                state.accepting = false
                state.failedRunID = runID
                state.pending = []
                state.loss = nil
            }
            onFailure(.storage)
            return .storage
        }

        func runFolder(_ runID: UUID) -> URL {
            root.appending(path: runID.uuidString, directoryHint: .isDirectory)
        }

        func eventsFile(_ runID: UUID) -> URL {
            runFolder(runID).appending(path: "events.jsonl")
        }

        func createLog(runID: UUID) throws -> FileHandle {
            try FileManager.default.createDirectory(at: runFolder(runID), withIntermediateDirectories: true)
            let file = eventsFile(runID)
            do {
                try Data().write(
                    to: file, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication]
                )
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                throw Failure.invalidEvent
            }
            return try FileHandle(forWritingTo: file)
        }

        static func isMissing(_ error: CocoaError) -> Bool {
            error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
        }

        func readSnapshot(runID: UUID) throws -> (snapshot: Snapshot, bytes: Data) {
            let bytes: Data
            do {
                bytes = try Data(contentsOf: eventsFile(runID), options: .mappedIfSafe)
            } catch let error as CocoaError where Self.isMissing(error) {
                throw Failure.notFound
            } catch {
                throw Failure.storage
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                try Self.utcFormat.parse(decoder.singleValueContainer().decode(String.self))
            }
            var events: [AcceptanceEvent] = []
            var end = bytes.startIndex
            var lost = false
            while let newline = bytes[end...].firstIndex(of: 0x0A) {
                guard let event = try? decoder.decode(AcceptanceEvent.self, from: bytes[end..<newline]),
                    event.schemaVersion == 1, event.runID == runID, event.seq == events.count + 1
                else { break }
                end = newline + 1
                events.append(event)
                lost = lost || event.event == Self.lossEvent
            }
            guard events.first?.event == Self.startedEvent else { throw Failure.unreadable }
            let damaged = end != bytes.endIndex
            let failed = admission.withLock { $0.failedRunID == runID }
            let status: Snapshot.Status
            if writer.runID == runID {
                status = .active
            } else if !damaged, !failed, events.last?.event == Self.finishedEvent {
                status = .finished
            } else {
                status = .interrupted
            }
            let snapshot = Snapshot(
                runID: runID, events: events, status: status, hasEvidenceLoss: lost || damaged || failed)
            return (snapshot, bytes[..<end])
        }
    }
#endif
