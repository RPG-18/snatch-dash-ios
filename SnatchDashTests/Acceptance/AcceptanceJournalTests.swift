#if DEBUG
    import Foundation
    import Testing
    import os

    @testable import SnatchDash

    struct AcceptanceJournalTests {
        @Test func interruptedTailPreservesCompleteRecordsAndExportsOnlyThoseRecords() async throws {
            let root = Self.makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let runID = UUID()
            let attemptID = UUID()
            let marker = AcceptanceEvent(runID: runID, attemptID: attemptID, event: "lockMarked")
            do {
                let journal = AcceptanceJournal(root: root)
                try await journal.start(Self.header(runID))
                #expect(journal.ingest(marker, checkpoint: true))
                try await journal.flush()
            }
            let canonical = Self.eventsFile(root, runID: runID)
            let completeLines = try Data(contentsOf: canonical)
            let partialWrite = try FileHandle(forWritingTo: canonical)
            _ = try partialWrite.seekToEnd()
            try partialWrite.write(contentsOf: Data("{\"seq\":3,\"event\":\"crash".utf8))
            try partialWrite.close()

            let restarted = AcceptanceJournal(root: root)
            let history = try await restarted.history()
            let saved = try #require(history.first)
            #expect(saved.status == .interrupted)
            #expect(saved.hasEvidenceLoss)
            #expect(saved.events.map(\.seq) == [1, 2])
            #expect(saved.events.last?.attemptID == attemptID)
            #expect(saved.events.last?.event == marker.event)
            #expect(!restarted.ingest(marker))

            let files = try await restarted.export(runID: runID) { "\($0.status.rawValue) \($0.lastSeq)" }
            defer { Self.removeExport(files) }
            try #require(files.count == 2)
            #expect(try Data(contentsOf: files[0]) == completeLines)
            #expect(try String(contentsOf: files[1], encoding: .utf8) == "interrupted 2")

            let nextRun = UUID()
            try await restarted.start(Self.header(nextRun))
            try await restarted.finish(AcceptanceEvent(runID: nextRun, event: AcceptanceJournal.finishedEvent))
            #expect(try await restarted.snapshot(runID: nextRun).status == .finished)
        }

        @Test func writeFailureClosesAdmissionAndNotifiesWithoutAnUnderlyingError() async throws {
            let root = Self.makeRoot()
            try Data("not a directory".utf8).write(to: root)
            defer { try? FileManager.default.removeItem(at: root) }
            let failures = OSAllocatedUnfairLock(initialState: [AcceptanceJournal.Failure]())
            let journal = AcceptanceJournal(root: root) { failure in
                failures.withLock { $0.append(failure) }
            }
            let runID = UUID()

            await #expect(throws: AcceptanceJournal.Failure.storage) {
                try await journal.start(Self.header(runID))
            }
            #expect(failures.withLock { $0 } == [.storage])
            #expect(!journal.ingest(AcceptanceEvent(runID: runID, event: "ready")))
            await #expect(throws: AcceptanceJournal.Failure.storage) { try await journal.flush() }
            await #expect(throws: AcceptanceJournal.Failure.storage) {
                try await journal.finish(AcceptanceEvent(runID: runID, event: AcceptanceJournal.finishedEvent))
            }
        }

        @Test func finishedExportAfterRestartContainsOnlyTheJournalAndItsDerivedReport() async throws {
            let root = Self.makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let runID = UUID()
            let sessionID = UUID()
            let note = "На дэше появилась обложка A."
            do {
                let journal = AcceptanceJournal(root: root)
                try await journal.start(Self.header(runID))
                let observed = AcceptanceEvent(
                    runID: runID, taskIDs: ["networking/8.2"], source: .operator, event: "observation",
                    details: .init(observation: .init(note: note)), sessionID: sessionID
                )
                #expect(journal.ingest(observed, checkpoint: true))
                try await journal.finish(AcceptanceEvent(runID: runID, event: AcceptanceJournal.finishedEvent))
            }

            // Unrelated provisioning state is never swept into the share, even beside the journal.
            let canonical = Self.eventsFile(root, runID: runID)
            let secrets = ["private-wifi-ssid", "private-password", "192.0.2.42", "private-identity"]
            let provisioning = canonical.deletingLastPathComponent().appending(path: "provisioning.json")
            try Data(secrets.joined(separator: ",").utf8).write(to: provisioning)

            let restarted = AcceptanceJournal(root: root)
            let files = try await restarted.export(runID: runID) { snapshot in
                let observation = snapshot.events.first { $0.sessionID == sessionID }
                return "\(snapshot.status.rawValue) \(snapshot.lastSeq) #\(observation?.seq ?? 0): "
                    + (observation?.details.observation?.note ?? "")
            }
            defer { Self.removeExport(files) }
            try #require(files.count == 2)
            #expect(files.map(\.lastPathComponent) == ["events.jsonl", "report.md"])
            let events = try Data(contentsOf: files[0])
            #expect(events == (try Data(contentsOf: canonical)))
            let report = try String(contentsOf: files[1], encoding: .utf8)
            #expect(report == "finished 3 #2: \(note)")
            let exportedJSON = String(decoding: events, as: UTF8.self)
            #expect(exportedJSON.contains(note))
            for secret in secrets {
                #expect(!exportedJSON.contains(secret))
                #expect(!report.contains(secret))
            }
        }

        @Test func boundedAdmissionRecordsOneOrderedLossMarkerWithoutChangingAnExistingExport() async throws {
            let root = Self.makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let journal = AcceptanceJournal(root: root, capacity: 2)
            let runID = UUID()
            let button = AcceptanceEvent(runID: runID, event: "button", details: .init(counts: ["code": 7]))
            try await journal.start(Self.header(runID))

            // The report callback executes before the writer can drain the new events submitted here.
            let files = try await journal.export(runID: runID) { snapshot in
                let admitted = (0..<8).map { _ in journal.ingest(button) }.filter { $0 }.count
                return "\(snapshot.lastSeq) / \(admitted)"
            }
            defer { Self.removeExport(files) }
            try await journal.flush()
            #expect(journal.ingest(button))
            try await journal.finish(AcceptanceEvent(runID: runID, event: AcceptanceJournal.finishedEvent))

            try #require(files.count == 2)
            #expect(try String(contentsOf: files[1], encoding: .utf8) == "1 / 2")
            let exportedEvents = try String(contentsOf: files[0], encoding: .utf8)
            #expect(exportedEvents.split(separator: "\n").count == 1)
            #expect(!exportedEvents.contains(AcceptanceJournal.lossEvent))
            let saved = try await journal.snapshot(runID: runID)
            #expect(saved.hasEvidenceLoss)
            #expect(saved.status == .finished)
            #expect(saved.events.map(\.seq) == Array(1...6))
            #expect(
                saved.events.map(\.event) == [
                    AcceptanceJournal.startedEvent, "button", "button", AcceptanceJournal.lossEvent, "button",
                    AcceptanceJournal.finishedEvent,
                ])
            let loss = try #require(saved.events.first { $0.event == AcceptanceJournal.lossEvent })
            #expect(loss.details.counts["dropped"] == 6)
            let elapsed = saved.events.map(\.elapsedMs)
            #expect(elapsed == elapsed.sorted())
        }

        private static func header(_ runID: UUID) -> AcceptanceEvent {
            AcceptanceEvent(
                runID: runID, event: AcceptanceJournal.startedEvent,
                details: .init(environment: .init(dashModel: "Test display", dashFirmware: "1.0"))
            )
        }

        private static func makeRoot() -> URL {
            FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        }

        private static func eventsFile(_ root: URL, runID: UUID) -> URL {
            root.appending(path: runID.uuidString).appending(path: "events.jsonl")
        }

        private static func removeExport(_ files: [URL]) {
            if let folder = files.first?.deletingLastPathComponent() {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }
#endif
