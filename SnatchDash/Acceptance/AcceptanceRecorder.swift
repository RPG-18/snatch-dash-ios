#if DEBUG
    import Foundation
    import os

    enum AcceptanceFact: String, Sendable {
        case attemptStarted, observation, blocker, signing, wan, locking, background, foreground, scenePhase
        case connectRequested, disconnectRequested, joinRequested, joinSucceeded, joinFailed
        case linkMatched, linkUnconfirmed, linkChanged, foregroundCheck, foregroundLinkMatched
        case sessionOpening, sessionOpenFailed, sessionOpened, sessionClosing, sessionClosed, sessionEnded
        case sessionFailure, rtpSendFailed, videoFailure
        case handshaking, navEntryCompleted, ready, projectionStarted, projectionStopped, stopRequested
        case deadline, retry, retryExhausted, failure
        case buttonReceived, buttonAcknowledged, artworkRequested, artworkCompleted, artworkCancelled, traffic
        case fixtureStarted, fixtureStopped, fixtureFailed, liveStarted, liveStopped, liveFailed
        case encoderRequested, encoderSelected, requestedProfile, codecFormat, encodedSample, codecRecovery
        case stimulusError, sceneRequested
        case rideRequested, rideLocationStarted, rideFirstFix, rideStopped
        case backgroundDiagnostics
    }

    #if DEBUG && os(iOS)
        enum AcceptanceBackgroundStage: String, CaseIterable, Sendable {
            case locationCallback, locationSample, frameTick, renderedFrame, encodedAU
            case controlTX, controlRX, heartbeatTX, rtpTX

            var title: String {
                switch self {
                case .locationCallback: "Core Location: вызовы didUpdateLocations"
                case .locationSample: "Геопозиция: измерения скорости"
                case .frameTick: "Кадровый планировщик"
                case .renderedFrame: "Отрисованные кадры"
                case .encodedAU: "Закодированные AU"
                case .controlTX: "K1G TX"
                case .controlRX: "K1G RX"
                case .heartbeatTX: "Heartbeat TX"
                case .rtpTX: "RTP TX"
                }
            }
        }

        /// One accumulator per marked background interval. Never retains individual samples or payloads.
        struct AcceptanceBackground {
            private struct Series {
                var count: Int64 = 0
                var last: Int64?
                var maxGap: Int64?
                var maxSilence: Int64 = 0

                mutating func record(at now: Int64, since start: Int64) {
                    let silence = now - (last ?? start)
                    if last != nil { maxGap = max(maxGap ?? 0, silence) }
                    maxSilence = max(maxSilence, silence)
                    count += 1
                    last = now
                }
            }

            let start: Int64
            private var series: [AcceptanceBackgroundStage: Series] = [:]
            private var maxTickDelay: Int64?

            mutating func record(_ stage: AcceptanceBackgroundStage, at now: Int64, tickDelay: Duration? = nil) {
                if stage == .heartbeatTX {
                    series[.controlTX, default: Series()].record(at: now, since: start)
                }
                series[stage, default: Series()].record(at: now, since: start)
                if let tickDelay {
                    let parts = tickDelay.components
                    let delay = parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
                    maxTickDelay = max(maxTickDelay ?? 0, delay)
                }
            }

            func details(at end: Int64, complete: Bool) -> AcceptanceEvent.Details {
                var counts: [String: Int64] = ["startMs": start, "durationMs": end - start]
                counts["maxTickDelayMs"] = maxTickDelay
                for stage in AcceptanceBackgroundStage.allCases {
                    let samples = series[stage] ?? Series()
                    let key = stage.rawValue
                    counts[key] = samples.count
                    counts[key + "LastMs"] = samples.last
                    counts[key + "MaxGapMs"] = samples.maxGap
                    counts[key + "MaxSilenceMs"] = max(samples.maxSilence, end - (samples.last ?? start))
                }
                return .init(flags: ["complete": complete], counts: counts)
            }
        }
    #endif

    /// The same recorder is shared by the app owner and the production callbacks. The lock only
    /// sequences scope changes and bounded enqueue; file I/O never runs under it.
    final class AcceptanceRecorder: Sendable {
        struct Scope: Sendable, Equatable {
            let id: UUID
            let task: AcceptanceCriterion
        }

        private struct State {
            var scope: Scope?
            var streams: [UUID: UUID] = [:]
            var accepting = true
            var lockArmed = false
            var background: AcceptanceBackground?
        }

        let runID: UUID
        private let journal: AcceptanceJournal
        private let nowMs: @Sendable () -> Int64
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(
            runID: UUID, journal: AcceptanceJournal,
            nowMs: @escaping @Sendable () -> Int64 = { Int64(AcceptanceJournal.elapsedMilliseconds(at: .now)) }
        ) {
            self.runID = runID
            self.journal = journal
            self.nowMs = nowMs
        }

        func begin(_ task: AcceptanceCriterion) -> Scope {
            state.withLock { state in
                let scope = Scope(id: UUID(), task: task)
                if state.accepting {
                    finishBackground(&state, complete: false)
                    state.scope = scope
                    emit(.attemptStarted, scope: scope, source: .operator, checkpoint: true)
                }
                return scope
            }
        }

        func seal() {
            state.withLock {
                finishBackground(&$0, complete: false)
                $0.accepting = false
            }
        }

        func backgroundSample(_ stage: AcceptanceBackgroundStage, tickDelay: Duration? = nil, scope: Scope? = nil) {
            state.withLock {
                guard $0.background != nil, scope == nil || scope == $0.scope else { return }
                $0.background?.record(stage, at: nowMs(), tickDelay: tickDelay)
            }
        }

        private func finishBackground(_ state: inout State, complete: Bool) {
            state.lockArmed = false
            guard let interval = state.background else { return }
            state.background = nil
            emit(.backgroundDiagnostics, scope: state.scope, details: interval.details(at: nowMs(), complete: complete))
        }

        func record(
            _ fact: AcceptanceFact, session: UUID? = nil, stream: UUID? = nil,
            details: AcceptanceEvent.Details = .init(), source: AcceptanceEvent.Source = .app,
            checkpoint: Bool = true, scope restricted: Scope? = nil
        ) {
            state.withLock { state in
                guard state.accepting, restricted == nil || restricted == state.scope else { return }
                var details = details
                if fact == .codecRecovery, let background = state.background {
                    details.counts["backgroundStartMs"] = background.start
                }
                emit(
                    fact, scope: state.scope, session: session, stream: stream ?? session.flatMap { state.streams[$0] },
                    details: details, source: source, checkpoint: checkpoint)
                switch fact {
                case .locking where state.scope?.task.isLock == true && state.background == nil:
                    state.lockArmed = true
                case .background where state.lockArmed && state.background == nil:
                    state.background = AcceptanceBackground(start: nowMs())
                case .foreground where state.background != nil:
                    finishBackground(&state, complete: true)
                default: break
                }
            }
        }

        private func emit(
            _ fact: AcceptanceFact, scope: Scope?, session: UUID? = nil, stream: UUID? = nil,
            details: AcceptanceEvent.Details = .init(), source: AcceptanceEvent.Source = .app, checkpoint: Bool = true
        ) {
            journal.ingest(
                AcceptanceEvent(
                    runID: runID, attemptID: scope?.id, taskIDs: scope.map { [$0.task.rawValue] } ?? [],
                    source: source, event: fact.rawValue, details: details, sessionID: session, streamID: stream),
                checkpoint: checkpoint)
        }

        func startStream(_ fact: AcceptanceFact, session: UUID, stream: UUID) {
            state.withLock { state in
                guard state.accepting else { return }
                state.streams[session] = stream
                emit(fact, scope: state.scope, session: session, stream: stream)
            }
        }

        func endStream(_ fact: AcceptanceFact, session: UUID, stream: UUID) {
            state.withLock { state in
                guard state.accepting else { return }
                if state.streams[session] == stream { state.streams.removeValue(forKey: session) }
                emit(fact, scope: state.scope, session: session, stream: stream)
            }
        }

        func wire(_ fact: AcceptanceWireFact, session: UUID) {
            let event: AcceptanceFact
            let details: AcceptanceEvent.Details
            switch fact {
            case .backgroundSample(let stage):
                backgroundSample(stage)
                return
            case .handshaking: (event, details) = (.handshaking, .init())
            case .navEntryCompleted: (event, details) = (.navEntryCompleted, .init())
            case .projection(let active): (event, details) = (active ? .projectionStarted : .projectionStopped, .init())
            case .sessionFailure(let failure):
                (event, details) = (.sessionFailure, .init(codes: ["reason": sessionFailureReason(failure)]))
            case .rtpSendFailed(let operation, let code):
                var failure = AcceptanceEvent.Details(codes: ["operation": operation])
                failure.counts["errno"] = code.map(Int64.init)
                (event, details) = (.rtpSendFailed, failure)
            case .buttonReceived(let code): (event, details) = (.buttonReceived, .init(counts: ["code": Int64(code)]))
            case .buttonAcknowledged(let code):
                (event, details) = (.buttonAcknowledged, .init(counts: ["code": Int64(code)]))
            case .artworkRequested(let revision, let marker):
                (event, details) = (.artworkRequested, artwork(revision: revision, marker: marker))
            case .artworkCompleted(let revision, let marker):
                (event, details) = (.artworkCompleted, artwork(revision: revision, marker: marker))
            case .artworkCancelled(let revision, let marker):
                (event, details) = (.artworkCancelled, artwork(revision: revision, marker: marker))
            case .traffic(let window):
                (event, details) = (
                    .traffic,
                    .init(
                        flags: ["partial": window.partial],
                        counts: [
                            "second": window.elapsedSecond, "controlTX": Int64(window.controlTX),
                            "controlRX": Int64(window.controlRX),
                            "rtpTX": Int64(window.rtpTX),
                            "firstMs": Int64(AcceptanceJournal.elapsedMilliseconds(at: window.firstAt)),
                            "lastMs": Int64(AcceptanceJournal.elapsedMilliseconds(at: window.lastAt)),
                        ])
                )
            }
            record(event, session: session, details: details, checkpoint: event != .traffic)
        }

        private func sessionFailureReason(_ failure: K1GSessionError) -> String {
            switch failure {
            case .alreadyRun: "alreadyRun"
            case .closed: "closed"
            case .authenticationTimedOut: "authenticationTimedOut"
            case .authenticationRejected: "authenticationRejected"
            case .invalidPeer: "invalidPeer"
            case .watchdogTimedOut: "watchdogTimedOut"
            case .projectionNotReady: "projectionNotReady"
            case .transport: "transport"
            case .protocolFailure: "protocolFailure"
            }
        }

        private func artwork(revision: UInt64, marker: AcceptanceArtworkMarker) -> AcceptanceEvent.Details {
            .init(counts: ["revision": Int64(clamping: revision)], codes: ["cover": String(describing: marker)])
        }

        func video(_ fact: AcceptanceVideoFact, session: UUID, stream: UUID) {
            switch fact {
            case .backgroundSample(let stage, let tickDelay):
                backgroundSample(stage, tickDelay: tickDelay)
            case .started: startStream(.liveStarted, session: session, stream: stream)
            case .encoderRequested(let softwareOnly):
                record(
                    .encoderRequested, session: session, stream: stream,
                    details: .init(codes: ["mode": softwareOnly ? "software" : "automatic"]))
            case .encoderSelected(let hardwareAccelerated):
                let mode = hardwareAccelerated.map { $0 ? "hardware" : "software" } ?? "unknown"
                record(.encoderSelected, session: session, stream: stream, details: .init(codes: ["mode": mode]))
            case .ended(let failed): endStream(failed ? .liveFailed : .liveStopped, session: session, stream: stream)
            case .failure(let stage, let reason, let status, let operation):
                var details = AcceptanceEvent.Details(codes: ["stage": stage, "reason": reason])
                details.codes["operation"] = operation
                details.counts["status"] = status.map(Int64.init)
                record(.videoFailure, session: session, stream: stream, details: details)
            case .codecRecovery(let operation, let status, let outcome):
                record(
                    .codecRecovery, session: session, stream: stream,
                    details: .init(
                        counts: ["status": Int64(status)],
                        codes: [
                            "operation": operation, "outcome": outcome.rawValue,
                        ]))
            case .profileRequested(let fps, let bitrate, let ptsMs):
                record(
                    .requestedProfile, session: session, stream: stream,
                    details: .init(counts: [
                        "fps": Int64(fps), "targetBitrate": Int64(bitrate), "ptsMs": ptsMs,
                    ]))
            case .format(let profile, let level, let width, let height):
                record(
                    .codecFormat, session: session, stream: stream,
                    details: .init(counts: [
                        "profileIDC": Int64(profile), "levelIDC": Int64(level), "width": Int64(width),
                        "height": Int64(height),
                    ]))
            case .sample(let sample):
                var details = AcceptanceEvent.Details(
                    flags: ["partial": sample.partial],
                    counts: [
                        "au": Int64(sample.accessUnits), "bytes": Int64(sample.bytes),
                        "minAUBytes": Int64(sample.minAUBytes), "maxAUBytes": Int64(sample.maxAUBytes),
                        "idr": Int64(sample.idrCount), "submissionDrops": Int64(sample.submissionDrops),
                        "encoderDrops": Int64(sample.encoderDrops), "deliveryDrops": Int64(sample.deliveryDrops),
                    ])
                details.counts["firstPTSMs"] = sample.firstPTSMs
                details.counts["lastPTSMs"] = sample.lastPTSMs
                details.counts["minIntervalMs"] = sample.minIntervalMs
                details.counts["maxIntervalMs"] = sample.maxIntervalMs
                details.measurements["fps"] = sample.fps
                details.measurements["bitrate"] = sample.bitrate
                record(.encodedSample, session: session, stream: stream, details: details, checkpoint: false)
            }
        }
    }
#endif
