#if DEBUG && os(iOS)
    import Foundation
    import os

    enum AcceptanceArtworkMarker: String, Sendable {
        case a, b, clear, other
    }

    struct AcceptanceWireTraffic: Sendable {
        let elapsedSecond: Int64
        let firstAt: ContinuousClock.Instant
        var lastAt: ContinuousClock.Instant
        var controlTX = 0
        var controlRX = 0
        var rtpTX = 0
        var partial = false
    }

    enum AcceptanceWireFact: Sendable {
        case handshaking
        case navEntryCompleted
        case projection(active: Bool)
        case sessionFailure(K1GSessionError)
        case rtpSendFailed(operation: String, code: Int32?)
        case buttonReceived(code: UInt8)
        case buttonAcknowledged(code: UInt8)
        case artworkRequested(revision: UInt64, marker: AcceptanceArtworkMarker)
        case artworkCompleted(revision: UInt64, marker: AcceptanceArtworkMarker)
        case artworkCancelled(revision: UInt64, marker: AcceptanceArtworkMarker)
        case traffic(AcceptanceWireTraffic)
        case backgroundSample(AcceptanceBackgroundStage)
    }

    /// One recorder per live K1G session, shared by its control actor and RTP socket closure.
    /// The sink is synchronous, does not reenter the recorder and only enqueues evidence.
    final class AcceptanceWireAudit: Sendable {
        typealias Observer = @Sendable (AcceptanceWireFact) -> Void

        enum Direction {
            case controlTX, heartbeatTX, controlRX, rtpTX
        }

        private struct Observation {
            let ticket = UUID()
            let startedAt = ContinuousClock.now
            let sink: Observer
            var traffic: AcceptanceWireTraffic?
            var splitSecond: Int64?

            mutating func flush(at now: ContinuousClock.Instant) {
                guard var traffic else { return }
                traffic.partial =
                    traffic.partial || startedAt.duration(to: now).components.seconds == traffic.elapsedSecond
                self.traffic = nil
                sink(.traffic(traffic))
            }
        }

        private let observation = OSAllocatedUnfairLock<Observation?>(initialState: nil)

        func setObserver(_ sink: Observer?) {
            observation.withLock { state in
                state?.flush(at: .now)
                state = sink.map { Observation(sink: $0) }
            }
        }

        func ticket() -> UUID? {
            observation.withLock { $0?.ticket }
        }

        func emit(_ fact: AcceptanceWireFact, ticket: UUID) {
            observation.withLock { state in
                guard let state, state.ticket == ticket else { return }
                state.sink(fact)
            }
        }

        func projection(active: Bool) {
            observation.withLock { state in
                guard let start = state?.startedAt else { return }
                let now = ContinuousClock.now
                state?.flush(at: now)
                state?.splitSecond = start.duration(to: now).components.seconds
                state?.sink(.projection(active: active))
            }
        }

        func count(_ direction: Direction, ticket: UUID) {
            observation.withLock { state in
                guard let start = state?.startedAt, state?.ticket == ticket else { return }
                let now = ContinuousClock.now
                let second = start.duration(to: now).components.seconds
                if let previous = state?.traffic, previous.elapsedSecond != second {
                    state?.flush(at: now)
                }
                if state?.traffic == nil {
                    let partial = state?.splitSecond == second
                    state?.traffic = AcceptanceWireTraffic(
                        elapsedSecond: second, firstAt: now, lastAt: now, partial: partial
                    )
                }
                state?.traffic?.lastAt = now
                switch direction {
                case .controlTX, .heartbeatTX:
                    state?.traffic?.controlTX += 1
                    state?.sink(.backgroundSample(direction == .heartbeatTX ? .heartbeatTX : .controlTX))
                case .controlRX:
                    state?.traffic?.controlRX += 1
                    state?.sink(.backgroundSample(.controlRX))
                case .rtpTX:
                    state?.traffic?.rtpTX += 1
                    state?.sink(.backgroundSample(.rtpTX))
                }
            }
        }
    }
#endif
