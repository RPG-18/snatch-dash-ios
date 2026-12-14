#if DEBUG
    import Foundation
    import Testing
    import os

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

        @Test func failureFactsPreserveCauseWithoutTransportDetails() async throws {
            let events = try await withRun { journal, recorder in
                _ = recorder.begin(.lockLive)
                let session = UUID()
                let stream = UUID()
                recorder.startStream(.liveStarted, session: session, stream: stream)
                recorder.wire(.sessionFailure(.transport("private peer address")), session: session)
                recorder.wire(.rtpSendFailed(operation: "sendto", code: 65), session: session)
                recorder.video(
                    .failure(stage: "consume", reason: "destinationUnavailable", status: nil, operation: nil),
                    session: session, stream: stream)
                return try await journal.snapshot(runID: recorder.runID).events
            }
            #expect(events.first(where: { $0.event == "sessionFailure" })?.details.codes["reason"] == "transport")
            #expect(events.first(where: { $0.event == "rtpSendFailed" })?.details.counts["errno"] == 65)
            #expect(events.first(where: { $0.event == "videoFailure" })?.details.codes["stage"] == "consume")
            #expect(!events.description.contains("private peer address"))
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

        @Test(arguments: [AcceptanceCriterion.lockNetwork, .lockLive])
        func rideSummaryCountsOnlyOriginalPairInLatestLockInterval(_ criterion: AcceptanceCriterion) throws {
            let session = UUID()
            let stream = UUID()
            let recoveredSession = UUID()
            let recoveredStream = UUID()
            let attempt = try rideAttempt(
                rideStartup(session: session, stream: stream) + [
                    .init(.rideFirstFix, at: 400),
                    .init(.locking, at: 600),
                    .init(.background, at: 1_000),
                    .traffic(at: 2_000, packets: 1_100...1_500, session: session, stream: stream, rtp: 11),
                    .init(.foreground, at: 2_700),
                    .init(.locking, at: 4_000),
                    .init(.background, at: 5_000),
                    .init(.background, at: 5_100),
                    .traffic(at: 5_400, packets: 4_999...5_200, session: session, stream: stream, rtp: 12),
                    .traffic(at: 6_000, packets: 5_000...5_999, session: session, stream: stream, rtp: 5),
                    .traffic(
                        at: 6_900, packets: 6_200...6_800, session: session, stream: stream, rtp: 13, partial: true),
                    .traffic(
                        at: 6_950, packets: 6_400...6_900, session: session, stream: stream, rtp: 17, partial: nil),
                    .init(.liveStarted, at: 7_000, session: recoveredSession, stream: recoveredStream),
                    .traffic(
                        at: 8_000, packets: 7_100...7_600, session: recoveredSession, stream: recoveredStream, rtp: 7),
                    .traffic(at: 8_100, packets: 7_200...7_500, session: session, stream: recoveredStream, rtp: 14),
                    .traffic(at: 8_200, packets: 7_300...7_700, session: recoveredSession, stream: stream, rtp: 15),
                    .init(.foreground, at: 9_000),
                    .traffic(at: 9_100, packets: 8_999...9_000, session: session, stream: stream, rtp: 16),
                    .init(.foreground, at: 10_000),
                ], criterion: criterion)

            let summary = try #require(AcceptanceReport.rideSummary(attempt))
            #expect(summary.contains("Фон: 4000 мс."))
            #expect(summary.contains("Замер геопозиции до маркера: есть"))
            #expect(summary.contains("controlTX 3, controlRX 2, rtpTX 5; секундных окон с RTP: 1 из 1"))
            #expect(summary.contains("Записан разрыв или смена потока"))
            #expect(summary.contains("Локальные данные, не подтверждение изображения"))
        }

        @Test func rideSummaryCountsDelayedWindowByPacketTimeAndDistinguishesControlOnlyWindow() throws {
            let session = UUID()
            let stream = UUID()
            let attempt = try rideAttempt(
                rideStartup(session: session, stream: stream) + [
                    .init(.locking, at: 700),
                    .init(.background, at: 1_000),
                    .init(.rideFirstFix, at: 1_200),
                    .traffic(at: 2_000, packets: 1_300...1_900, session: session, stream: stream, rtp: 0),
                    .init(.sessionClosed, at: 2_100, session: UUID()),
                    .init(.foreground, at: 3_000),
                    .traffic(at: 3_200, packets: 2_100...2_900, session: session, stream: stream, rtp: 5),
                    .init(.liveStopped, at: 3_500, session: session, stream: stream),
                ])

            let summary = try #require(AcceptanceReport.rideSummary(attempt))
            #expect(summary.contains("Замер геопозиции до маркера: нет"))
            #expect(summary.contains("controlTX 6, controlRX 4, rtpTX 5; секундных окон с RTP: 1 из 2"))
            #expect(summary.contains("Разрыв или смена потока не записаны"))
            #expect(summary.contains("Локальные данные, не подтверждение изображения"))
        }

        @Test(arguments: [true, false])
        func rideSummaryDoesNotReportZeroTrafficWithoutCompleteWindows(includesPartialWindow: Bool) throws {
            let session = UUID()
            let stream = UUID()
            var rows =
                rideStartup(session: session, stream: stream) + [
                    .init(.locking, at: 700),
                    .init(.background, at: 1_000),
                ]
            if includesPartialWindow {
                rows.append(
                    .traffic(at: 2_100, packets: 1_500...2_000, session: session, stream: stream, rtp: 5, partial: true)
                )
            }
            rows.append(.init(.foreground, at: 3_000))

            let attempt = try rideAttempt(rows)
            let summary = try #require(AcceptanceReport.rideSummary(attempt))
            #expect(summary.contains("Нет полных окон обмена в фоне"))
            #expect(!summary.contains("rtpTX"))
            #expect(summary.contains("Локальные данные, не подтверждение изображения"))
        }

        @Test(arguments: [
            AcceptanceFact.rideStopped, .sessionEnded, .sessionClosing, .sessionClosed, .liveStopped, .liveFailed,
            .videoFailure, .rtpSendFailed, .liveStarted,
        ])
        func rideSummaryFlagsDisruptionBetweenMarkerAndBackground(_ fact: AcceptanceFact) throws {
            let session = UUID()
            let stream = UUID()
            let disruption: RideReportRow
            switch fact {
            case .rideStopped: disruption = .init(fact, at: 900)
            case .liveStarted: disruption = .init(fact, at: 900, session: session, stream: UUID())
            default: disruption = .init(fact, at: 900, session: session, stream: stream)
            }
            let attempt = try rideAttempt(
                rideStartup(session: session, stream: stream) + [
                    .init(.locking, at: 700),
                    disruption,
                    .init(.background, at: 1_000),
                    .init(.foreground, at: 3_000),
                ])

            let summary = try #require(AcceptanceReport.rideSummary(attempt))
            #expect(summary.contains("Записан разрыв или смена потока"))
        }

        @Test(arguments: [false, true])
        func rideSummaryCountsSessionFailureBeforeDelayedEnd(matchesSession: Bool) throws {
            let session = UUID()
            let stream = UUID()
            let failed = matchesSession ? session : UUID()
            let attempt = try rideAttempt(
                rideStartup(session: session, stream: stream) + [
                    .init(.locking, at: 700),
                    .init(.background, at: 1_000),
                    .init(.sessionFailure, at: 2_000, session: failed),
                    .init(.foreground, at: 3_000),
                    .init(.sessionEnded, at: 3_100, session: session),
                ])
            let summary = try #require(AcceptanceReport.rideSummary(attempt))
            #expect(summary.contains("Записан разрыв или смена потока") == matchesSession)
        }

        @Test func rideSummaryDoesNotFallBackToEarlierMarkerWhenLatestHasNoForeground() throws {
            let attempt = try rideAttempt(
                rideStartup(session: UUID(), stream: UUID()) + [
                    .init(.locking, at: 700),
                    .init(.background, at: 1_000),
                    .init(.foreground, at: 2_000),
                    .init(.locking, at: 2_500),
                    .init(.background, at: 3_000),
                ])

            #expect(AcceptanceReport.rideSummary(attempt) == "Нет полного интервала проверки поездки")
        }

        @Test func rideSummaryDoesNotBorrowStartupFromBeforeLatestRequest() throws {
            let attempt = try rideAttempt(
                rideStartup(session: UUID(), stream: UUID()) + [
                    .init(.rideStopped, at: 500),
                    .init(.rideRequested, at: 600),
                    .init(.rideLocationStarted, at: 650),
                    .init(.locking, at: 700),
                    .init(.background, at: 1_000),
                    .init(.foreground, at: 3_000),
                ])

            #expect(AcceptanceReport.rideSummary(attempt) == "Нет полного интервала проверки поездки")
        }

        @Test func rideSummaryDoesNotDescribeOrdinaryLiveProjectionOrOtherCriteria() throws {
            let rows =
                rideStartup(session: UUID(), stream: UUID()) + [
                    .init(.locking, at: 700),
                    .init(.background, at: 1_000),
                    .init(.foreground, at: 3_000),
                ]
            let otherCriterion = try rideAttempt(rows, criterion: .live)
            let ordinaryLive = try rideAttempt(Array(rows.dropFirst(2)))

            #expect(AcceptanceReport.rideSummary(otherCriterion) == nil)
            #expect(AcceptanceReport.rideSummary(ordinaryLive) == nil)
        }

        private struct RideReportRow: Encodable {
            private static let process = UUID()
            private static let run = UUID()

            let schemaVersion = 1
            var seq = 0
            let utc = Date(timeIntervalSinceReferenceDate: 0)
            let elapsedMs: Int
            let processID = RideReportRow.process
            let runID = RideReportRow.run
            var attemptID: UUID?
            var taskIDs: [String] = []
            let source: AcceptanceEvent.Source
            let event: String
            let details: AcceptanceEvent.Details
            let sessionID: UUID?
            let streamID: UUID?

            init(
                _ fact: AcceptanceFact, at elapsedMs: Int, session: UUID? = nil, stream: UUID? = nil,
                details: AcceptanceEvent.Details = .init()
            ) {
                self.elapsedMs = elapsedMs
                source = fact == .locking || fact == .rideRequested ? .operator : .app
                event = fact.rawValue
                self.details = details
                sessionID = session
                streamID = stream
            }

            static func traffic(
                at elapsedMs: Int, packets: ClosedRange<Int64>, session: UUID, stream: UUID, rtp: Int64,
                partial: Bool? = false
            ) -> Self {
                .init(
                    .traffic, at: elapsedMs, session: session, stream: stream,
                    details: .init(
                        flags: partial.map { ["partial": $0] } ?? [:],
                        counts: [
                            "firstMs": packets.lowerBound, "lastMs": packets.upperBound,
                            "controlTX": 3, "controlRX": 2, "rtpTX": rtp,
                        ]))
            }
        }

        private func rideStartup(session: UUID, stream: UUID) -> [RideReportRow] {
            [
                .init(.rideRequested, at: 100),
                .init(.rideLocationStarted, at: 200),
                .init(.liveStarted, at: 300, session: session, stream: stream),
            ]
        }

        private func rideAttempt(
            _ rows: [RideReportRow], criterion: AcceptanceCriterion = .lockLive
        ) throws -> AcceptanceEvaluation.Attempt {
            let id = UUID()
            let fixture = rows.enumerated().map { index, row in
                var row = row
                row.seq = index + 1
                row.attemptID = id
                row.taskIDs = [criterion.rawValue]
                return row
            }
            let data = try JSONEncoder().encode(fixture)
            let events = try JSONDecoder().decode([AcceptanceEvent].self, from: data)
            return .init(criterion: criterion, id: id, rows: events, result: .incomplete, missing: [])
        }

        @Test func backgroundDiagnosticsSeparateLockWindowsAndReportStageSilence() async throws {
            let clock = OSAllocatedUnfairLock(initialState: Int64(0))
            try await withRun(nowMs: { clock.withLock { $0 } }) { journal, recorder in
                let first = recorder.begin(.lockLive)
                recorder.record(.background)
                recorder.backgroundSample(.locationSample, scope: first)
                recorder.record(.foreground)

                recorder.record(.locking, source: .operator)
                recorder.backgroundSample(.locationSample, scope: first)
                clock.withLock { $0 = 100 }
                recorder.record(.background)
                clock.withLock { $0 = 140 }
                recorder.backgroundSample(.locationSample, scope: first)
                recorder.video(
                    .backgroundSample(.frameTick, tickDelay: .milliseconds(36)), session: UUID(), stream: UUID())
                let audit = AcceptanceWireAudit()
                let owner = UUID()
                audit.setObserver { recorder.wire($0, session: owner) }
                let ticket = try #require(audit.ticket())
                audit.count(.rtpTX, ticket: ticket)
                audit.count(.controlTX, ticket: ticket)
                clock.withLock { $0 = 200 }
                audit.count(.heartbeatTX, ticket: ticket)
                recorder.record(.background)
                recorder.backgroundSample(.locationSample, scope: first)
                recorder.video(
                    .backgroundSample(.frameTick, tickDelay: .milliseconds(14)), session: UUID(), stream: UUID())
                clock.withLock { $0 = 300 }
                recorder.record(.foreground)
                audit.setObserver(nil)
                recorder.backgroundSample(.locationSample, scope: first)

                let second = recorder.begin(.lockLive)
                recorder.record(.locking, source: .operator)
                recorder.record(.background)
                clock.withLock { $0 = 340 }
                recorder.backgroundSample(.locationSample, scope: first)
                recorder.backgroundSample(.locationSample, scope: second)
                clock.withLock { $0 = 400 }
                recorder.seal()
                recorder.record(.foreground)

                let snapshot = try await journal.snapshot(runID: recorder.runID)
                let rows = snapshot.events.filter { $0.event == AcceptanceFact.backgroundDiagnostics.rawValue }
                try #require(rows.count == 2)
                let complete = rows[0]
                #expect(complete.attemptID == first.id)
                #expect(complete.details.flags["complete"] == true)
                #expect(complete.details.counts["durationMs"] == 200)
                #expect(complete.details.counts["locationSample"] == 2)
                #expect(complete.details.counts["locationSampleLastMs"] == 200)
                #expect(complete.details.counts["locationSampleMaxGapMs"] == 60)
                #expect(complete.details.counts["locationSampleMaxSilenceMs"] == 100)
                #expect(complete.details.counts["maxTickDelayMs"] == 36)
                #expect(complete.details.counts["rtpTX"] == 1)
                #expect(complete.details.counts["controlTX"] == 2)
                #expect(complete.details.counts["heartbeatTX"] == 1)
                #expect(complete.details.counts["controlTXLastMs"] == 200)
                #expect(complete.details.counts["heartbeatTXLastMs"] == 200)
                #expect(complete.details.counts["controlTXMaxGapMs"] == 60)
                let traffic = snapshot.events.filter { $0.event == AcceptanceFact.traffic.rawValue }
                #expect(traffic.reduce(0) { $0 + $1.details.counts["controlTX", default: 0] } == 2)
                #expect(complete.details.counts["encodedAU"] == 0)
                let partial = rows[1]
                #expect(partial.attemptID == second.id)
                #expect(partial.details.flags["complete"] == false)
                #expect(partial.details.counts["locationSample"] == 1)
                #expect(partial.details.counts["locationSampleMaxGapMs"] == nil)
                #expect(partial.details.counts["rtpTX"] == 0)
                let report = AcceptanceReport.render(snapshot)
                #expect(report.contains("Фоновая диагностика: 200 мс (до возврата)"))
                #expect(report.contains("Закодированные AU: нет зарегистрированных событий"))
                #expect(report.contains("Core Location: вызовы didUpdateLocations: нет зарегистрированных событий."))
            }
        }

        @Test func codecRecoveryExportCorrelatesWithOneBackgroundWindowWithoutTerminalFailure() async throws {
            let clock = OSAllocatedUnfairLock(initialState: Int64(100))
            try await withRun(nowMs: { clock.withLock { $0 } }) { journal, recorder in
                let attempt = recorder.begin(.lockLive)
                let session = UUID()
                let stream = UUID()
                recorder.record(.rideRequested, source: .operator)
                recorder.record(.rideLocationStarted)
                recorder.video(.started, session: session, stream: stream)
                recorder.record(.locking, source: .operator)
                recorder.record(.background)
                clock.withLock { $0 = 200 }
                recorder.record(.foreground)

                recorder.record(.locking, source: .operator)
                clock.withLock { $0 = 300 }
                recorder.record(.background)
                let secrets = ["51.507351,-0.127758", "192.0.2.42", "private-password"]
                recorder.wire(.sessionFailure(.transport(secrets.joined(separator: " "))), session: UUID())
                recorder.video(
                    .codecRecovery(operation: "compression callback", status: -12903, outcome: .started),
                    session: session, stream: stream)
                recorder.video(
                    .codecRecovery(operation: "compression callback", status: -12903, outcome: .succeeded),
                    session: session, stream: stream)
                clock.withLock { $0 = 500 }
                recorder.record(.foreground)

                let files = try await journal.export(runID: recorder.runID, report: AcceptanceReport.render)
                let eventsFile = try #require(files.first { $0.lastPathComponent == "events.jsonl" })
                defer { try? FileManager.default.removeItem(at: eventsFile.deletingLastPathComponent()) }
                let reportFile = try #require(files.first { $0.lastPathComponent == "report.md" })
                let jsonl = try String(contentsOf: eventsFile, encoding: .utf8)
                let report = try String(contentsOf: reportFile, encoding: .utf8)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .custom {
                    try Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                        .parse($0.singleValueContainer().decode(String.self))
                }
                let rows = try jsonl.split(separator: "\n").map {
                    try decoder.decode(AcceptanceEvent.self, from: Data($0.utf8))
                }
                let windows = rows.filter { $0.event == "backgroundDiagnostics" }
                #expect(windows.map { $0.details.counts["startMs"] } == [100, 300])
                let background = try #require(rows.last { $0.event == "background" })
                let foreground = try #require(rows.last { $0.event == "foreground" })
                let recovery = rows.filter { $0.event == "codecRecovery" }
                #expect(recovery.map { $0.details.codes["outcome"] } == ["started", "succeeded"])
                for row in recovery {
                    #expect(row.attemptID == attempt.id)
                    #expect(row.sessionID == session)
                    #expect(row.streamID == stream)
                    #expect(row.seq > background.seq && row.seq < foreground.seq)
                    #expect(row.details.counts == ["status": -12903, "backgroundStartMs": 300])
                    #expect(row.details.codes["operation"] == "compression callback")
                }
                #expect(!rows.contains { $0.event == "videoFailure" || $0.event == "liveFailed" })
                let lines = report.split(separator: "\n").filter {
                    $0.contains("Локальное восстановление VideoToolbox")
                }
                #expect(lines.count == 2)
                for fragment in [
                    "сессия \(session.uuidString.prefix(8))", "поток \(stream.uuidString.prefix(8))",
                    "status=-12903", "operation=compression callback", "backgroundStartMs=300",
                ] {
                    #expect(lines.allSatisfy { $0.contains(fragment) })
                }
                #expect(lines.first?.contains("outcome=started") == true)
                #expect(lines.last?.contains("outcome=succeeded") == true)
                #expect(report.contains("Начало окна: +300 мс процесса."))
                #expect(report.contains("Разрыв или смена потока не записаны"))
                for secret in secrets {
                    #expect(!jsonl.contains(secret))
                    #expect(!report.contains(secret))
                }
            }
        }

        @Test func legacyBackgroundReportOmitsLocationCallback() throws {
            let attempt = try rideAttempt([
                RideReportRow(.backgroundDiagnostics, at: 100, details: .init(counts: ["locationSample": 0]))
            ])
            let row = try #require(attempt.rows.first)
            let description = AcceptanceReport.describe(row)
            #expect(!description.contains("didUpdateLocations"))
            #expect(description.contains("Геопозиция: измерения скорости: нет зарегистрированных событий."))
        }

        private func withRun<T>(
            nowMs: @escaping @Sendable () -> Int64 = { Int64(AcceptanceJournal.elapsedMilliseconds(at: .now)) },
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
            let result = try await action(journal, AcceptanceRecorder(runID: id, journal: journal, nowMs: nowMs))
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
