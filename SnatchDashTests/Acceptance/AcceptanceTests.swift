#if DEBUG
    import Foundation
    import Testing

    @testable import SnatchDash

    @Suite struct AcceptanceTests {
        @Test func fixedCatalogMatchesTheOpenTasks() {
            #expect(
                AcceptanceCriterion.allCases.map(\.rawValue) == [
                    "networking/1.2", "networking/4.2", "networking/4.5", "networking/8.2", "networking/8.3",
                    "networking/8.4", "networking/8.5", "video-pipeline/6.1", "video-pipeline/6.2",
                    "video-pipeline/6.3",
                ])
        }

        @Test func readyAndSendDoNotProveDisplay() async throws {
            let result = try await withRun { journal, recorder in
                let scope = recorder.begin(.fixture)
                let session = UUID()
                recorder.record(.ready, session: session, scope: scope)
                fixtureEvidence(recorder, owner: session)
                return try await evaluation(journal, recorder).attempts(for: .fixture)
            }
            let attempt = try #require(result.last)
            #expect(attempt.result == .incomplete)
            #expect(attempt.missing.contains("Запись о том, что фактически наблюдал оператор"))
        }

        @Test func simulatorCannotPassEvenWithCompleteMachineAndManualProof() async throws {
            let result = try await withRun { journal, recorder in
                _ = recorder.begin(.fixture)
                fixtureEvidence(recorder, owner: UUID())
                attest(recorder, criterion: .fixture)
                return try await evaluation(journal, recorder).attempts(for: .fixture)
            }
            let attempt = try #require(result.last)
            #expect(attempt.missing == ["Физический iPhone"])
            #expect(attempt.result == .incomplete)
        }

        @Test func absentMulticastIsSigningBlocker() async throws {
            let result = try await withRun { journal, recorder in
                _ = recorder.begin(.signing)
                var signing = AcceptanceSigning()
                signing.multicast.profile = false
                recorder.record(.signing, details: .init(signing: signing), source: .external)
                return try await evaluation(journal, recorder).attempts(for: .signing)
            }
            #expect(result.last?.result == .blocked)
        }

        @Test func mismatchedSessionAndRepeatCannotBorrowEarlierEvidence() async throws {
            let result = try await withRun { journal, recorder in
                _ = recorder.begin(.fixture)
                fixtureEvidence(recorder, owner: UUID(), mismatchedButton: UUID())
                attest(recorder, criterion: .fixture)
                _ = recorder.begin(.fixture)
                attest(recorder, criterion: .fixture)
                return try await evaluation(journal, recorder).attempts(for: .fixture)
            }
            #expect(result.map(\.result) == [.incomplete, .incomplete])
            #expect(result.allSatisfy { $0.missing.contains(where: { $0.contains("окне RTP") }) })
        }

        @Test func fixtureCannotSatisfyNewLiveEncoding() async throws {
            let result = try await withRun { journal, recorder in
                _ = recorder.begin(.encoding)
                fixtureEvidence(recorder, owner: UUID())
                attest(recorder, criterion: .encoding)
                return try await evaluation(journal, recorder).attempts(for: .encoding)
            }
            #expect(result.last?.missing.contains(where: { $0.contains("Измерены SPS") }) == true)
        }

        @Test func negativeObservationSurvivesEditsInTheSameAttempt() async throws {
            let result = try await withRun { journal, recorder in
                _ = recorder.begin(.fixture)
                recorder.record(
                    .observation, details: .init(counts: ["check": 0], codes: ["mark": "negative"]), source: .operator)
                attest(recorder, criterion: .fixture)
                return try await evaluation(journal, recorder).attempts(for: .fixture)
            }
            #expect(result.last?.result == .failed)
        }

        private func withRun<T>(
            _ action: (AcceptanceJournal, AcceptanceRecorder) async throws -> T
        ) async throws -> T {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let journal = AcceptanceJournal(root: directory)
            let id = UUID()
            try await journal.start(
                .init(
                    runID: id, event: AcceptanceJournal.startedEvent,
                    details: .init(
                        environment: .init(
                            dashModel: "Test dash", dashFirmware: "v1"))))
            let result = try await action(journal, AcceptanceRecorder(runID: id, journal: journal))
            try await journal.finish(.init(runID: id, event: AcceptanceJournal.finishedEvent))
            return result
        }

        private func evaluation(_ journal: AcceptanceJournal, _ recorder: AcceptanceRecorder) async throws
            -> AcceptanceEvaluation
        {
            try await AcceptanceEvaluation(snapshot: journal.snapshot(runID: recorder.runID))
        }

        private func attest(_ recorder: AcceptanceRecorder, criterion: AcceptanceCriterion) {
            for index in criterion.observations.indices {
                recorder.record(
                    .observation,
                    details: .init(
                        observation: .init(note: "Наблюдал лично"),
                        counts: ["check": Int64(index)], codes: ["mark": "confirmed"]), source: .operator)
            }
        }

        private func fixtureEvidence(_ recorder: AcceptanceRecorder, owner: UUID, mismatchedButton: UUID? = nil) {
            let stream = UUID()
            recorder.startStream(.fixtureStarted, session: owner, stream: stream)
            let first = ContinuousClock.now
            let buttonOwner = mismatchedButton ?? owner
            recorder.wire(.buttonReceived(code: 17), session: buttonOwner)
            recorder.wire(.buttonAcknowledged(code: 17), session: buttonOwner)
            recorder.wire(.artworkRequested(revision: 1, marker: .a), session: owner)
            recorder.wire(.artworkCompleted(revision: 1, marker: .a), session: owner)
            recorder.wire(
                .traffic(.init(elapsedSecond: 0, firstAt: first, lastAt: .now, controlTX: 3, controlRX: 2, rtpTX: 5)),
                session: owner)
        }
    }
#endif
