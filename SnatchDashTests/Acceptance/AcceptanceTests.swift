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

        @Test func mapSummarySeparatesStagesAndDoesNotHidePausesInP95() async throws {
            let clock = OSAllocatedUnfairLock(initialState: Int64(0))
            try await withRun(nowMs: { clock.withLock { $0 } }) { journal, recorder in
                let scope = recorder.begin(.lockLive)
                let session = UUID(), stream = UUID()
                recorder.record(.rideRequested, details: .init(flags: ["map": true]), scope: scope)
                recorder.video(.started, session: session, stream: stream)
                let map = recorder.mapDiagnostics(for: scope)
                clock.withLock { $0 = 100 }
                map.record(.prepared, profile: .moving)
                for index in 0..<20 {
                    let age: Duration = .milliseconds(index < 19 ? 250 : 499)
                    let outcome = RideMapDiagnostics.Outcome.selected(
                        age: age, repeated: index == 1, pts: .milliseconds(index * 250), profile: .moving)
                    map.record(outcome, profile: .moving)
                }
                clock.withLock { $0 = 200 }
                map.record(.frame(age: .milliseconds(900), repeated: false, pts: .seconds(5)), profile: .idle)
                recorder.video(.backgroundSample(.encodedAU), session: session, stream: stream)
                recorder.wire(.backgroundSample(.rtpTX), session: session)
                recorder.wire(.backgroundSample(.rtpTX), session: UUID())
                map.record(.skipped(.noBuffer, count: 1), profile: .moving)
                clock.withLock { $0 = 1000 }
                map.record(.skipped(.missedWake, count: 3), profile: .moving)
                recorder.video(
                    .missedTicks(first: .milliseconds(250), profile: .moving, count: 3, observed: .milliseconds(1000)),
                    session: session, stream: stream)
                recorder.record(.rideStopped, scope: scope)
                recorder.video(.ended(failed: false), session: session, stream: stream)
                recorder.finishRideMap(scope: scope)
                map.record(.prepared, profile: .moving)
                let snapshot = try await journal.snapshot(runID: recorder.runID)
                let row = try #require(snapshot.events.first { $0.event == AcceptanceFact.mapDiagnostics.rawValue })
                #expect(
                    row.details.counts == [
                        "durationMs": 1000, "movingPlanned": 24, "movingSkipped": 4,
                        "movingP95AgeMs": 250, "movingMaxAgeMs": 499,
                        "prepared": 1, "preparedMaxSilenceMs": 900, "selected": 21, "selectedMaxSilenceMs": 800,
                        "repeated": 1, "repeatedMaxSilenceMs": 900, "skipped": 4, "skippedMaxSilenceMs": 250,
                        "encoded": 1, "encodedMaxSilenceMs": 800, "rtpPackets": 1, "rtpPacketsMaxSilenceMs": 800,
                        "skip_missedWake": 3, "skip_noBuffer": 1,
                    ])
                #expect(row.details.codes.isEmpty && row.details.measurements.isEmpty)
                #expect(row.details.observation == nil)
                let report = AcceptanceReport.render(snapshot)
                #expect(report.contains("Сводка карты (локальные стадии)"))
                #expect(report.contains("movingP95AgeMs=250"))
                #expect(report.contains("selectedMaxSilenceMs=800"))
            }
        }

        @Test func lateMissedTicksReduceSilenceInRideAndLockWindow() async throws {
            let clock = OSAllocatedUnfairLock(initialState: Int64(0))
            try await withRun(nowMs: { clock.withLock { $0 } }) { journal, recorder in
                let scope = recorder.begin(.lockLive)
                let session = UUID(), stream = UUID()
                recorder.record(.rideRequested, details: .init(flags: ["map": true]), scope: scope)
                recorder.video(.started, session: session, stream: stream)
                recorder.record(.locking)
                recorder.record(.background)
                clock.withLock { $0 = 1000 }
                recorder.mapDiagnostics(for: scope).record(.skipped(.noBuffer, count: 1), profile: .moving)
                recorder.video(
                    .missedTicks(first: .milliseconds(250), profile: .moving, count: 3, observed: .milliseconds(1000)),
                    session: session, stream: stream)
                clock.withLock { $0 = 1250 }
                recorder.record(.foreground)
                recorder.video(.backgroundSample(.frameTick), session: session, stream: stream)
                recorder.record(.rideStopped, scope: scope)
                recorder.video(.ended(failed: false), session: session, stream: stream)
                recorder.finishRideMap(scope: scope)

                let snapshot = try await journal.snapshot(runID: recorder.runID)
                let rows = snapshot.events.filter { $0.event == AcceptanceFact.mapDiagnostics.rawValue }
                try #require(rows.count == 2)
                #expect(rows.filter { $0.details.flags["lockWindow"] == true }.count == 1)
                for row in rows {
                    let counts = row.details.counts
                    #expect(counts["durationMs"] == 1250)
                    #expect(counts["skipped"] == 4 && counts["movingSkipped"] == 4)
                    #expect(counts["skip_noBuffer"] == 1 && counts["skip_missedWake"] == 3)
                    #expect(counts["skippedMaxSilenceMs"] == 250)
                }
            }
        }

        @Test func skipSilenceMergesRegularPointsWithMissedRunsAndKeepsCoincidentEvents() {
            var metrics = AcceptanceMapMetrics(start: 0)
            let empty = metrics.details(at: 1000, complete: true).counts
            #expect(empty["skipped"] == 0 && empty["skippedMaxSilenceMs"] == 1000)
            metrics.record(.skipped, at: 250)
            metrics.record(.skipped, at: 750)
            metrics.recordMissedTicks(first: 0, count: 3, step: 500, profile: .idle)
            let interleaved = metrics.details(at: 1000, complete: true).counts
            #expect(interleaved["skipped"] == 5 && interleaved["skippedMaxSilenceMs"] == 250)

            metrics.record(.skipped, at: 1000)
            let coincident = metrics.details(at: 1000, complete: true).counts
            #expect(coincident["skipped"] == 6 && coincident["skippedMaxSilenceMs"] == 250)
        }

        @Test func missedRunDeliveryOrderDoesNotChangeSkipSilence() {
            var metrics = AcceptanceMapMetrics(start: 0)
            metrics.recordMissedTicks(first: 750, count: 2, step: 250, profile: .moving)
            metrics.recordMissedTicks(first: 250, count: 2, step: 250, profile: .moving)
            let counts = metrics.details(at: 1250, complete: true).counts
            #expect(counts["skipped"] == 4 && counts["skippedMaxSilenceMs"] == 250)
        }

        @Test(arguments: [false, true])
        func lateMissedTicksAreClippedToEachClosedLockWindowWithoutInventingFrames(_ fractional: Bool) async throws {
            let clock = OSAllocatedUnfairLock(initialState: Int64(0))
            try await withRun(nowMs: { clock.withLock { $0 } }) { journal, recorder in
                let scope = recorder.begin(.lockLive)
                let session = UUID(), stream = UUID()
                recorder.record(.rideRequested, details: .init(flags: ["map": true]), scope: scope)
                recorder.video(.started, session: session, stream: stream)
                let map = recorder.mapDiagnostics(for: scope)
                recorder.record(.locking)
                recorder.record(.background)
                clock.withLock { $0 = 500 }
                recorder.record(.foreground)
                clock.withLock { $0 = 750 }
                recorder.record(.locking)
                recorder.record(.background)
                clock.withLock { $0 = 1250 }
                recorder.record(.foreground)

                let late = AcceptanceVideoFact.missedTicks(
                    first: .microseconds(fractional ? 250_900 : 250_000), profile: .moving, count: 4,
                    observed: .microseconds(fractional ? 1_250_100 : 1_250_000))
                recorder.video(late, session: session, stream: UUID())
                map.record(.skipped(.missedWake, count: 4), profile: .moving)
                recorder.video(late, session: session, stream: stream)
                map.record(.frame(age: .milliseconds(180), repeated: false, pts: .seconds(2)), profile: .moving)
                recorder.video(.backgroundSample(.frameTick), session: session, stream: stream)
                recorder.record(.rideStopped, scope: scope)
                recorder.video(.ended(failed: false), session: session, stream: stream)
                recorder.finishRideMap(scope: scope)
                recorder.finishRideMap(scope: scope)

                let snapshot = try await journal.snapshot(runID: recorder.runID)
                let background = snapshot.events.filter { $0.event == AcceptanceFact.backgroundDiagnostics.rawValue }
                try #require(background.count == 2)
                #expect(background.map { $0.details.counts["window"] } == [1, 2])
                #expect(background.map { $0.details.counts["frameTick"] } == [0, 0])
                #expect(
                    background.map { $0.details.counts["maxTickDelayMs"] } == (fractional ? [999, 499] : [1000, 500]))
                let maps = snapshot.events.filter { $0.event == AcceptanceFact.mapDiagnostics.rawValue }
                try #require(maps.count == 3)
                #expect(maps.map { $0.details.counts["skip_missedWake"] } == [1, 2, 4])
                #expect(maps.map { $0.details.counts["startMs"] } == [0, 750, nil])
                #expect(maps.map { $0.details.counts["movingP95AgeMs"] } == [nil, nil, 180])
                #expect(maps.map { $0.details.counts["skippedMaxSilenceMs"] } == [250, 250, 250])
                #expect(maps.map { $0.details.flags["lockWindow"] } == [true, true, nil])
                let exported = try JSONDecoder().decode(AcceptanceEvent.self, from: JSONEncoder().encode(maps[1]))
                #expect(exported.details.counts == maps[1].details.counts)
                let report = AcceptanceReport.render(snapshot)
                #expect(report.contains("Фоновая диагностика · Блокировка №1"))
                #expect(report.contains("Сводка карты (локальные стадии) · Блокировка №2"))
            }
        }

        @Test(arguments: [499, 500])
        func lateMissedTickUsesTheScheduledDeadlineAtTheLockBoundary(_ first: Int) async throws {
            let clock = OSAllocatedUnfairLock(initialState: Int64(0))
            try await withRun(nowMs: { clock.withLock { $0 } }) { journal, recorder in
                let scope = recorder.begin(.lockLive)
                let session = UUID(), stream = UUID()
                recorder.record(.rideRequested, details: .init(flags: ["map": true]), scope: scope)
                recorder.video(.started, session: session, stream: stream)
                recorder.record(.locking)
                recorder.record(.background)
                clock.withLock { $0 = 500 }
                recorder.record(.foreground)
                clock.withLock { $0 = 751 }
                recorder.video(
                    .missedTicks(first: .milliseconds(first), profile: .moving, count: 1, observed: .milliseconds(749)),
                    session: session, stream: stream)
                recorder.video(.ended(failed: false), session: session, stream: stream)
                recorder.finishRideMap(scope: scope)

                let snapshot = try await journal.snapshot(runID: recorder.runID)
                let background = try #require(
                    snapshot.events.first { $0.event == AcceptanceFact.backgroundDiagnostics.rawValue })
                let map = try #require(
                    snapshot.events.first {
                        $0.event == AcceptanceFact.mapDiagnostics.rawValue && $0.details.flags["lockWindow"] == true
                    })
                #expect(background.details.counts["maxTickDelayMs"] == (first == 499 ? 250 : nil))
                #expect(map.details.counts["skipped"] == (first == 499 ? 1 : 0))
                #expect(map.details.counts["selected"] == 0)
            }
        }

        @Test func mapWindowUsesTheMapLifetimeAndScopeChangeMarksPendingWindowsIncomplete() async throws {
            let clock = OSAllocatedUnfairLock(initialState: Int64(0))
            try await withRun(nowMs: { clock.withLock { $0 } }) { journal, recorder in
                let first = recorder.begin(.lockLive)
                recorder.record(.locking)
                recorder.record(.background)
                clock.withLock { $0 = 100 }
                recorder.record(.rideRequested, details: .init(flags: ["map": true]), scope: first)
                let session = UUID(), stream = UUID()
                recorder.video(.started, session: session, stream: stream)
                let map = recorder.mapDiagnostics(for: first)
                clock.withLock { $0 = 200 }
                map.record(.frame(age: .milliseconds(80), repeated: true, pts: .zero), profile: .moving)
                recorder.video(.backgroundSample(.encodedAU), session: session, stream: stream)
                clock.withLock { $0 = 350 }
                recorder.record(.rideStopped, scope: first)
                clock.withLock { $0 = 400 }
                recorder.video(.ended(failed: false), session: session, stream: stream)
                recorder.finishRideMap(scope: first)

                let replacement = UUID()
                recorder.video(.started, session: session, stream: replacement)
                clock.withLock { $0 = 500 }
                recorder.record(.foreground)
                recorder.video(.backgroundSample(.frameTick), session: session, stream: stream)
                let second = recorder.begin(.lockLive)
                recorder.record(.locking)
                recorder.record(.background)
                recorder.video(.backgroundSample(.frameTick), session: session, stream: replacement)
                recorder.finishRideMap(scope: first)
                recorder.seal()

                let snapshot = try await journal.snapshot(runID: recorder.runID)
                let mapWindow = try #require(snapshot.events.first { $0.details.flags["lockWindow"] == true })
                #expect(mapWindow.attemptID == first.id)
                #expect(mapWindow.details.flags["complete"] == false)
                #expect(mapWindow.details.counts["startMs"] == 100)
                #expect(mapWindow.details.counts["durationMs"] == 300)
                #expect(mapWindow.details.counts["movingP95AgeMs"] == 80)
                #expect(mapWindow.details.counts["selectedMaxSilenceMs"] == 200)
                #expect(mapWindow.details.counts["encoded"] == 1)
                let background = snapshot.events.filter { $0.event == AcceptanceFact.backgroundDiagnostics.rawValue }
                try #require(background.count == 2)
                #expect(background.map(\.attemptID) == [first.id, second.id])
                #expect(background.map { $0.details.counts["window"] } == [1, 1])
                #expect(background.map { $0.details.counts["frameTick"] } == [0, 0])
            }
        }

        @Test func backgroundDiagnosticsSeparateLockWindowsAndReportStageSilence() async throws {
            let clock = OSAllocatedUnfairLock(initialState: Int64(0))
            try await withRun(nowMs: { clock.withLock { $0 } }) { journal, recorder in
                let first = recorder.begin(.lockLive)
                recorder.record(.background)
                recorder.backgroundPosition(hasSpeed: true, scope: first)
                recorder.record(.foreground)

                recorder.record(.locking, source: .operator)
                recorder.backgroundPosition(hasSpeed: true, scope: first)
                clock.withLock { $0 = 100 }
                recorder.record(.background)
                clock.withLock { $0 = 140 }
                recorder.backgroundPosition(hasSpeed: true, scope: first)
                let audit = AcceptanceWireAudit()
                let owner = UUID(), stream = UUID()
                recorder.video(.started, session: owner, stream: stream)
                recorder.video(
                    .backgroundSample(.frameTick, tickDelay: .milliseconds(36)), session: owner, stream: stream)
                audit.setObserver { recorder.wire($0, session: owner) }
                let ticket = try #require(audit.ticket())
                audit.count(.rtpTX, ticket: ticket)
                audit.count(.controlTX, ticket: ticket)
                clock.withLock { $0 = 200 }
                audit.count(.heartbeatTX, ticket: ticket)
                recorder.record(.background)
                recorder.backgroundPosition(hasSpeed: true, scope: first)
                recorder.video(
                    .backgroundSample(.frameTick, tickDelay: .milliseconds(14)), session: owner, stream: stream)
                clock.withLock { $0 = 250 }
                recorder.backgroundPosition(hasSpeed: false, scope: first)
                clock.withLock { $0 = 300 }
                recorder.record(.foreground)
                recorder.video(.ended(failed: false), session: owner, stream: stream)
                audit.setObserver(nil)
                recorder.backgroundPosition(hasSpeed: true, scope: first)

                let second = recorder.begin(.lockLive)
                recorder.record(.locking, source: .operator)
                recorder.record(.background)
                clock.withLock { $0 = 340 }
                recorder.backgroundPosition(hasSpeed: true, scope: first)
                recorder.backgroundPosition(hasSpeed: true, scope: second)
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
                #expect(complete.details.counts["locationPosition"] == 3)
                #expect(complete.details.counts["locationPositionLastMs"] == 250)
                #expect(complete.details.counts["locationPositionMaxGapMs"] == 60)
                #expect(complete.details.counts["locationPositionMaxSilenceMs"] == 60)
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
                #expect(partial.details.counts["locationPosition"] == 1)
                #expect(partial.details.counts["locationSample"] == 1)
                #expect(partial.details.counts["locationSampleMaxGapMs"] == nil)
                #expect(partial.details.counts["rtpTX"] == 0)
                let report = AcceptanceReport.render(snapshot)
                #expect(report.contains("Фоновая диагностика · Блокировка №1: 200 мс (до возврата)"))
                #expect(report.contains("Закодированные AU: нет зарегистрированных событий"))
                #expect(report.contains("Core Location: вызовы didUpdateLocations: нет зарегистрированных событий."))
                #expect(report.contains("Геопозиция: принятые позиции: 3"))
                #expect(report.contains("Геопозиция: измерения скорости: 2"))
                let legacyReport = AcceptanceReport.describe(
                    .init(
                        runID: recorder.runID, event: AcceptanceFact.backgroundDiagnostics.rawValue,
                        details: .init(counts: ["locationSample": 2])))
                #expect(legacyReport.contains("Геопозиция: измерения скорости: 2"))
                #expect(!legacyReport.contains("принятые позиции"))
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
                recorder.video(.backgroundSample(.frameTick), session: session, stream: stream)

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

    extension AcceptanceTests {
        @Test(arguments: [false, true])
        func linkRequiresClosureOfTheReadySession(wrongSession: Bool) throws {
            let session = UUID()
            let rows =
                [RideReportRow(.linkUnconfirmed, at: 1)] + readyRows(session, at: 10) + [
                    .traffic(at: 20, packets: 15...20, session: session, stream: UUID(), rtp: 0),
                    .init(.linkChanged, at: 30, session: session),
                    .init(.sessionClosed, at: 31, session: wrongSession ? UUID() : session),
                ]
            try expectEvidence(
                .link, rows: rows,
                missing: wrongSession
                    ? "Неподтверждённая сеть → ready и RX на целевой → смена link и закрытие той же сессии" : nil)
        }

        @Test(arguments: [false, true])
        func permissionsRequireConnectAfterForeground(connectFirst: Bool) throws {
            let session = UUID()
            let rows =
                [RideReportRow(.joinRequested, at: 1), .init(.joinSucceeded, at: 2)] + readyRows(session, at: 10) + [
                    .init(.disconnectRequested, at: 20, session: session),
                    .init(.sessionClosed, at: 21, session: session),
                    .init(connectFirst ? .connectRequested : .foreground, at: 22),
                    .init(connectFirst ? .foreground : .connectRequested, at: 23),
                ]
            try expectEvidence(.permissions, rows: rows, missing: connectFirst ? "Новый Connect после foreground" : nil)
        }

        enum ControlEvidence: CaseIterable {
            case complete, wrongRevision, wrongACK, reusedSession
        }

        @Test(arguments: ControlEvidence.allCases)
        func controlCorrelatesACKArtworkAndReconnection(evidence: ControlEvidence) throws {
            let session = UUID()
            var rows = readyRows(session, at: 1)
            rows += buttonRows(session, at: 10, ack: evidence == .wrongACK ? 18 : 17)
            for (index, cover) in ["a", "b", "clear"].enumerated() {
                let revision = Int64(index + 1)
                rows += artworkRows(
                    session, at: 20 + index * 2, cover: cover, revision: revision,
                    completedRevision: evidence == .wrongRevision && cover == "b" ? 9 : revision)
            }
            rows += [
                .init(.disconnectRequested, at: 30, session: session),
                .init(.sessionClosed, at: 31, session: session),
            ]
            rows += readyRows(evidence == .reusedSession ? session : UUID(), at: 40)
            try expectEvidence(
                .control, rows: rows,
                missing: evidence == .complete
                    ? nil : "Nav-entry/ready, ACK кнопки, завершённые A → B → очистка и новая сессия после Disconnect")
        }

        enum LiveEvidence: CaseIterable {
            case complete, repeatedStream, staleRTP
        }

        @Test(arguments: LiveEvidence.allCases)
        func liveRequiresConcurrentTrafficAndNewStreams(evidence: LiveEvidence) throws {
            let missing: String?
            switch evidence {
            case .complete: missing = nil
            case .repeatedStream: missing = "Disconnect/Reconnect: новая сессия и новый поток"
            case .staleRTP: missing = "Одновременно живой RTP, ACK, JPEG и control"
            }
            try expectEvidence(.live, rows: liveRows(evidence), missing: missing)
        }

        @Test(arguments: [false, true])
        func recoveryRequiresEveryRetry(skipThird: Bool) throws {
            var rows = liveRows(.complete)
            for retry in 1...4 where !skipThird || retry != 3 {
                rows.append(.init(.retry, at: 950 + retry, details: .init(counts: ["retry": Int64(retry)])))
            }
            rows += [
                .init(.retryExhausted, at: 960),
                .init(.wan, at: 970, details: .init(wan: .simUnavailable)),
            ]
            try expectEvidence(
                .recovery, rows: rows, missing: skipThird ? "Исчерпан бюджет K1G на доступном Wi-Fi: 1–4 повтора" : nil)
        }

        enum EncodingEvidence: CaseIterable {
            case complete, partialWindow, profileBoundary, foreignStream
        }

        @Test(arguments: EncodingEvidence.allCases)
        func encodingRequiresWholeWindowsOnOneStream(evidence: EncodingEvidence) throws {
            let session = UUID(), stream = UUID()
            let pair = AcceptanceSigning.EntitlementPair(signature: true, profile: true)
            var signing = AcceptanceSigning()
            signing.artifactID = AcceptanceSigning.ArtifactID(rawValue: String(repeating: "a", count: 64))
            signing.hotspotConfiguration = pair
            signing.wifiInfo = pair
            signing.multicast = pair
            signing.usageDescriptionPresent = true
            signing.installedArtifactConfirmed = true
            let rows: [RideReportRow] = [
                .init(.liveStarted, at: 10, session: session, stream: stream),
                .init(
                    .sceneRequested, at: 11, session: session, stream: stream,
                    details: .init(codes: ["scene": "detailed"])),
                .init(
                    .codecFormat, at: 12, session: session, stream: stream,
                    details: .init(counts: ["profileIDC": 66, "levelIDC": 41, "width": 526, "height": 300])),
                .init(
                    .requestedProfile, at: 13, session: session, stream: stream,
                    details: .init(counts: ["ptsMs": 0, "fps": 2])),
                .init(
                    .requestedProfile, at: 1013, session: session, stream: stream,
                    details: .init(counts: ["ptsMs": evidence == .profileBoundary ? 999 : 1000, "fps": 4])),
                encodedWindow(0...999, fps: 2, session: session, stream: stream),
                encodedWindow(
                    1000...1999, fps: 4, session: session, stream: evidence == .foreignStream ? UUID() : stream,
                    partial: evidence == .partialWindow),
            ]
            try expectEvidence(
                .encoding, rows: rows,
                missing: evidence == .complete
                    ? nil : "Измерены SPS, 526×300, IDR и окна idle/moving на одном живом потоке",
                signing: signing)
        }

        private func expectEvidence(
            _ criterion: AcceptanceCriterion, rows: [RideReportRow], missing: String?, signing: AcceptanceSigning? = nil
        ) throws {
            let attempt = try evaluate(criterion, rows: rows, signing: signing)
            var expected = missing.map { [$0] } ?? []
            #if targetEnvironment(simulator)
                expected.append("Физический iPhone")
            #endif
            #expect(attempt.result == (expected.isEmpty ? .passed : .incomplete))
            #expect(attempt.missing == expected)
        }

        private func evaluate(
            _ criterion: AcceptanceCriterion, rows: [RideReportRow], signing: AcceptanceSigning? = nil
        ) throws -> AcceptanceEvaluation.Attempt {
            var fixture: [RideReportRow] = []
            if let signing {
                fixture.append(.init(.signing, at: 0, details: .init(signing: signing)))
            }
            fixture.append(.init(.attemptStarted, at: 0))
            fixture += rows
            let end = try #require(rows.last).elapsedMs
            for index in criterion.observations.indices {
                fixture.append(
                    .init(
                        .observation, at: end + index + 1,
                        details: .init(
                            observation: .init(note: "Наблюдал лично"),
                            counts: ["check": Int64(index)], codes: ["mark": "confirmed"])))
            }
            let events = try rideAttempt(fixture, criterion: criterion).rows
            let runID = try #require(events.first).runID
            let started = AcceptanceEvent(
                runID: runID, event: AcceptanceJournal.startedEvent,
                details: .init(environment: .init(dashModel: "Test dash", dashFirmware: "v1")))
            let snapshot = AcceptanceJournal.Snapshot(
                runID: runID, events: [started] + events, status: .finished, hasEvidenceLoss: false)
            return try #require(AcceptanceEvaluation(snapshot: snapshot).attempts(for: criterion).last)
        }

        private func readyRows(_ session: UUID, at time: Int) -> [RideReportRow] {
            let facts: [AcceptanceFact] = [.sessionOpening, .sessionOpened, .navEntryCompleted, .ready]
            return facts.enumerated().map { .init($0.element, at: time + $0.offset, session: session) }
        }

        private func buttonRows(_ session: UUID, at time: Int, stream: UUID? = nil, ack: Int64 = 17)
            -> [RideReportRow]
        {
            [
                .init(
                    .buttonReceived, at: time, session: session, stream: stream, details: .init(counts: ["code": 17])),
                .init(
                    .buttonAcknowledged, at: time + 1, session: session, stream: stream,
                    details: .init(counts: ["code": ack])),
            ]
        }

        private func artworkRows(
            _ session: UUID, at time: Int, stream: UUID? = nil, cover: String, revision: Int64, completedRevision: Int64
        ) -> [RideReportRow] {
            [
                .init(
                    .artworkRequested, at: time, session: session, stream: stream,
                    details: .init(counts: ["revision": revision], codes: ["cover": cover])),
                .init(
                    .artworkCompleted, at: time + 1, session: session, stream: stream,
                    details: .init(counts: ["revision": completedRevision], codes: ["cover": cover])),
            ]
        }

        private func liveRows(_ evidence: LiveEvidence) -> [RideReportRow] {
            let a = UUID(), b = UUID(), c = UUID()
            let first = UUID(), restarted = UUID(), afterLoss = UUID()
            let afterDisconnect = evidence == .repeatedStream ? afterLoss : UUID()
            // JPEG stays in range for both buckets; only the ACK crosses the 500 ms boundary.
            let lastPacket: Int64 = evidence == .staleRTP ? 100 : 101
            var rows = readyRows(a, at: 1)
            rows += [
                .init(.liveStarted, at: 10, session: a, stream: first),
                .traffic(at: Int(lastPacket), packets: 20...lastPacket, session: a, stream: first, rtp: 5),
            ]
            rows += artworkRows(a, at: 200, stream: first, cover: "a", revision: 1, completedRevision: 1)
            rows += buttonRows(a, at: 600, stream: first)
            rows += [
                .init(.liveStopped, at: 610, session: a, stream: first),
                .init(.liveStarted, at: 620, session: a, stream: restarted),
                .init(.linkChanged, at: 630, session: a),
                .init(.sessionClosed, at: 640, session: a),
            ]
            rows += readyRows(b, at: 700)
            rows += [
                .init(.liveStarted, at: 710, session: b, stream: afterLoss),
                .init(.disconnectRequested, at: 720, session: b),
                .init(.sessionClosed, at: 730, session: b),
            ]
            rows += readyRows(c, at: 800)
            rows.append(.init(.liveStarted, at: 810, session: c, stream: afterDisconnect))
            return rows
        }

        private func encodedWindow(
            _ pts: ClosedRange<Int64>, fps: Double, session: UUID, stream: UUID, partial: Bool = false
        ) -> RideReportRow {
            .init(
                .encodedSample, at: Int(pts.upperBound) + 15, session: session, stream: stream,
                details: .init(
                    flags: ["partial": partial],
                    counts: ["firstPTSMs": pts.lowerBound, "lastPTSMs": pts.upperBound, "idr": fps == 2 ? 1 : 0],
                    measurements: ["fps": fps, "bitrate": 150_000]))
        }
    }
#endif
