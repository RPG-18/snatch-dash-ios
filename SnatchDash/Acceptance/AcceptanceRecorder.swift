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
        case rideRequested, rideLocationStarted, rideFirstFix, rideGuidance, rideStopped
        case backgroundDiagnostics, mapDiagnostics
    }

    #if DEBUG && os(iOS)
        enum AcceptanceBackgroundStage: String, CaseIterable, Sendable {
            case locationCallback, locationPosition, locationSample, frameTick, renderedFrame, encodedAU
            case controlTX, controlRX, heartbeatTX, rtpTX

            var title: String {
                switch self {
                case .locationCallback: "Core Location: вызовы didUpdateLocations"
                case .locationPosition: "Геопозиция: принятые позиции"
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
                if let tickDelay { recordDelay(tickDelay) }
            }

            mutating func recordDelay(_ delay: Duration) {
                let milliseconds = Int64((delay / .milliseconds(1)).rounded(.down))
                maxTickDelay = max(maxTickDelay ?? 0, milliseconds)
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

        private struct MissedTicks {
            let first: Int64
            let firstDelay: Duration
            let profile: DashVideoProfile
            let count: Int64

            var step: Int64 { Int64(profile.interval / .milliseconds(1)) }

            func intersection(start: Int64, end: Int64?) -> (first: Int64, count: Int64)? {
                func index(atOrAfter time: Int64) -> Int64 {
                    let offset = max(0, time - first)
                    return (offset + step - 1) / step
                }
                let lower = index(atOrAfter: start)
                let upper = min(count, end.map(index(atOrAfter:)) ?? count)
                guard lower < upper else { return nil }
                return (first + lower * step, upper - lower)
            }
        }

        private struct Stream: Equatable {
            let session: UUID
            let id: UUID
        }

        private struct LockWindow {
            let number: Int64
            var background: AcceptanceBackground
            var map: AcceptanceMapMetrics?
            var mapEnd: Int64?

            mutating func record(_ batch: MissedTicks, end: Int64? = nil) {
                if let ticks = batch.intersection(start: background.start, end: end) {
                    background.recordDelay(batch.firstDelay - .milliseconds(ticks.first - batch.first))
                }
                guard let start = map?.start,
                    let ticks = batch.intersection(start: start, end: mapEnd ?? end)
                else { return }
                map?.recordMissedTicks(first: ticks.first, count: ticks.count, step: batch.step, profile: batch.profile)
            }
        }

        private struct ClosedWindow {
            var window: LockWindow
            let end: Int64
            let stream: Stream
        }

        private struct State {
            var scope: Scope?
            var streams: [UUID: UUID] = [:]
            var accepting = true
            var lockArmed = false
            var background: LockWindow?
            var closedWindows: [ClosedWindow] = []
            var nextWindow: Int64 = 1
            var liveStream: Stream?
            var map: AcceptanceMapMetrics?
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
                    finishPendingWindows(&state)
                    finishBackground(&state, complete: false)
                    finishMap(&state, complete: false)
                    state.scope = scope
                    state.streams.removeAll()
                    state.liveStream = nil
                    state.nextWindow = 1
                    emit(.attemptStarted, scope: scope, source: .operator, checkpoint: true)
                }
                return scope
            }
        }

        func seal() {
            state.withLock {
                finishPendingWindows(&$0)
                finishBackground(&$0, complete: false)
                finishMap(&$0, complete: false)
                $0.accepting = false
            }
        }

        func backgroundSample(
            _ stage: AcceptanceBackgroundStage, tickDelay: Duration? = nil, scope: Scope? = nil,
            session: UUID? = nil, stream: UUID? = nil
        ) {
            state.withLock { state in
                guard state.accepting, scope == nil || scope == state.scope else { return }
                let activeStream = session.flatMap { state.streams[$0] }
                if let stream, stream != activeStream { return }
                if stage == .frameTick, let session, let stream {
                    finishPendingWindows(&state, for: Stream(session: session, id: stream))
                }
                let now = nowMs()
                state.background?.background.record(stage, at: now, tickDelay: tickDelay)
                guard state.map != nil, let session, let activeStream,
                    state.liveStream == Stream(session: session, id: activeStream)
                else { return }
                let mapStage: AcceptanceMapMetrics.Stage
                switch stage {
                case .encodedAU: mapStage = .encoded
                case .rtpTX: mapStage = .rtpPackets
                default: return
                }
                state.map?.record(mapStage, at: now)
                state.background?.map?.record(mapStage, at: now)
            }
        }

        func backgroundPosition(hasSpeed: Bool, scope: Scope) {
            state.withLock {
                guard $0.scope == scope, $0.background != nil else { return }
                let now = nowMs()
                $0.background?.background.record(.locationPosition, at: now)
                if hasSpeed { $0.background?.background.record(.locationSample, at: now) }
            }
        }

        func mapDiagnostics(for scope: Scope) -> RideMapDiagnostics {
            RideMapDiagnostics { [weak self] profile, outcome in
                RideMapDiagnostics.journal.record(outcome, profile: profile)
                if case .skipped(.missedWake, _) = outcome { return }
                guard let self else { return }
                state.withLock {
                    guard $0.accepting, $0.scope == scope, $0.map != nil else { return }
                    let now = nowMs()
                    $0.map?.record(outcome, profile: profile, at: now)
                    $0.background?.map?.record(outcome, profile: profile, at: now)
                }
            }
        }

        func finishRideMap(scope: Scope) {
            state.withLock {
                guard $0.accepting, $0.scope == scope else { return }
                finishMap(&$0, complete: true)
            }
        }

        private func finishMap(_ state: inout State, complete: Bool) {
            guard let map = state.map else { return }
            let end = nowMs()
            state.map = nil
            if state.background?.map != nil { state.background?.mapEnd = end }
            emit(.mapDiagnostics, scope: state.scope, details: map.details(at: end, complete: complete))
        }

        private func emitWindow(_ window: LockWindow, scope: Scope?, end: Int64, complete: Bool) {
            var details = window.background.details(at: end, complete: complete)
            details.counts["window"] = window.number
            emit(.backgroundDiagnostics, scope: scope, details: details)
            if let map = window.map {
                var details = map.details(at: window.mapEnd ?? end, complete: complete)
                details.flags["lockWindow"] = true
                details.counts["window"] = window.number
                details.counts["startMs"] = map.start
                emit(.mapDiagnostics, scope: scope, details: details)
            }
        }

        private func finishBackground(_ state: inout State, complete: Bool) {
            state.lockArmed = false
            guard let window = state.background else { return }
            state.background = nil
            let end = nowMs()
            if complete, let stream = state.liveStream {
                // A resumed or stopping producer can still account for deadlines in the closed interval.
                state.closedWindows.append(ClosedWindow(window: window, end: end, stream: stream))
            } else {
                emitWindow(window, scope: state.scope, end: end, complete: complete)
            }
        }

        private func finishPendingWindows(_ state: inout State, for stream: Stream? = nil) {
            let scope = state.scope
            state.closedWindows.removeAll { pending in
                guard stream == nil || stream == pending.stream else { return false }
                emitWindow(pending.window, scope: scope, end: pending.end, complete: stream != nil)
                return true
            }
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
                    details.counts["backgroundStartMs"] = background.background.start
                }
                emit(
                    fact, scope: state.scope, session: session, stream: stream ?? session.flatMap { state.streams[$0] },
                    details: details, source: source, checkpoint: checkpoint)
                switch fact {
                case .rideRequested where details.flags["map"] == true:
                    let now = nowMs()
                    state.map = AcceptanceMapMetrics(start: now)
                    state.background?.map = AcceptanceMapMetrics(start: now)
                case .rideStopped where state.liveStream == nil:
                    finishMap(&state, complete: true)
                case .locking where state.scope?.task.isLock == true && state.background == nil:
                    state.lockArmed = true
                case .background where state.lockArmed && state.background == nil:
                    let now = nowMs()
                    state.background = LockWindow(
                        number: state.nextWindow, background: AcceptanceBackground(start: now),
                        map: state.map == nil ? nil : AcceptanceMapMetrics(start: now))
                    state.nextWindow += 1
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
                if fact == .liveStarted { state.liveStream = Stream(session: session, id: stream) }
                emit(fact, scope: state.scope, session: session, stream: stream)
            }
        }

        func endStream(_ fact: AcceptanceFact, session: UUID, stream: UUID) {
            state.withLock { state in
                guard state.accepting else { return }
                if state.streams[session] == stream { state.streams.removeValue(forKey: session) }
                let owner = Stream(session: session, id: stream)
                if owner == state.liveStream { state.liveStream = nil }
                finishPendingWindows(&state, for: owner)
                emit(fact, scope: state.scope, session: session, stream: stream)
            }
        }

        func wire(_ fact: AcceptanceWireFact, session: UUID) {
            let event: AcceptanceFact
            let details: AcceptanceEvent.Details
            switch fact {
            case .backgroundSample(let stage):
                backgroundSample(stage, session: session)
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

        private func recordMissedTicks(_ batch: MissedTicks, session: UUID, stream: UUID) {
            let owner = Stream(session: session, id: stream)
            state.withLock { state in
                guard state.accepting, state.liveStream == owner, state.streams[session] == stream else { return }
                if let start = state.map?.start, let ticks = batch.intersection(start: start, end: nil) {
                    state.map?.recordMissedTicks(
                        first: ticks.first, count: ticks.count, step: batch.step, profile: batch.profile)
                }
                state.background?.record(batch)
                for index in state.closedWindows.indices where state.closedWindows[index].stream == owner {
                    let end = state.closedWindows[index].end
                    state.closedWindows[index].window.record(batch, end: end)
                }
            }
        }

        func video(_ fact: AcceptanceVideoFact, session: UUID, stream: UUID) {
            switch fact {
            case .backgroundSample(let stage, let tickDelay):
                backgroundSample(stage, tickDelay: tickDelay, session: session, stream: stream)
            case .missedTicks(let first, let profile, let count, let observed):
                recordMissedTicks(
                    .init(
                        first: AcceptanceJournal.elapsedMilliseconds(first),
                        firstDelay: observed - first, profile: profile, count: Int64(count)
                    ),
                    session: session, stream: stream)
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
