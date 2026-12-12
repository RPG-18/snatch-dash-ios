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
        case requestedProfile, codecFormat, encodedSample, stimulusError, sceneRequested
        case rideRequested, rideLocationStarted, rideFirstFix, rideStopped
    }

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
        }

        let runID: UUID
        private let journal: AcceptanceJournal
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(runID: UUID, journal: AcceptanceJournal) {
            self.runID = runID
            self.journal = journal
        }

        func begin(_ task: AcceptanceCriterion) -> Scope {
            state.withLock { state in
                let scope = Scope(id: UUID(), task: task)
                if state.accepting {
                    state.scope = scope
                    emit(.attemptStarted, scope: scope, source: .operator, checkpoint: true)
                }
                return scope
            }
        }

        func seal() { state.withLock { $0.accepting = false } }

        func record(
            _ fact: AcceptanceFact, session: UUID? = nil, stream: UUID? = nil,
            details: AcceptanceEvent.Details = .init(), source: AcceptanceEvent.Source = .app,
            checkpoint: Bool = true, scope restricted: Scope? = nil
        ) {
            state.withLock { state in
                guard state.accepting, restricted == nil || restricted == state.scope else { return }
                emit(
                    fact, scope: state.scope, session: session, stream: stream ?? session.flatMap { state.streams[$0] },
                    details: details, source: source, checkpoint: checkpoint)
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
            case .started: startStream(.liveStarted, session: session, stream: stream)
            case .ended(let failed): endStream(failed ? .liveFailed : .liveStopped, session: session, stream: stream)
            case .failure(let stage, let reason, let status, let operation):
                var details = AcceptanceEvent.Details(codes: ["stage": stage, "reason": reason])
                details.codes["operation"] = operation
                details.counts["status"] = status.map(Int64.init)
                record(.videoFailure, session: session, stream: stream, details: details)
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
