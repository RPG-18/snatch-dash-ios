import Foundation

/// One complete encoder output buffer. The PTS comes from the encoded timeline, never receipt time.
struct EncodedAccessUnit: Sendable {
    let annexB: Data
    let presentationTime: Duration
    let isKeyFrame: Bool
    let codecGeneration: DashCodecGeneration?

    init(annexB: Data, presentationTime: Duration, isKeyFrame: Bool, codecGeneration: DashCodecGeneration? = nil) {
        self.annexB = annexB
        self.presentationTime = presentationTime
        self.isKeyFrame = isKeyFrame
        self.codecGeneration = codecGeneration
    }
}

enum RTPEnqueueResult: Sendable, Equatable {
    case accepted
    case queueFull
    case closed
}
enum RTPStreamFailure: Error, Sendable, Equatable {
    case sendFailed(String)
}

/// Owns one session's packetizer, bounded AU queue, sender task, and RTP transport lifetime.
actor RTPStream {
    typealias SendPacket = @Sendable (Data, DashCodecGeneration?) async throws -> DashDatagramSendResult
    typealias CloseTransport = @Sendable () async -> Void
    nonisolated let failures: AsyncStream<RTPStreamFailure>

    private struct QueuedAccessUnit: Sendable {
        let nals: [ProcessedNAL]
        let presentationTime: Duration
        let codecGeneration: DashCodecGeneration?
    }

    private static let maximumWaitingAccessUnits = 4

    private let send: SendPacket
    private let closeTransport: CloseTransport
    private let failureContinuation: AsyncStream<RTPStreamFailure>.Continuation
    private var nalProcessor = NalProcessor()
    private let packetizer: RTPPacketizer
    private var nextSequenceNumber: UInt16
    private var waiting: [QueuedAccessUnit] = []
    private var senderTask: Task<Void, Never>?
    private var closed = false
    private var transportClosed = false
    private(set) var terminalFailure: RTPStreamFailure?

    init(
        sequenceNumber: UInt16 = .random(in: .min ... .max),
        timestampBase: UInt32 = .random(in: .min ... .max),
        ssrc: UInt32 = .random(in: .min ... .max),
        send: @escaping SendPacket,
        closeTransport: @escaping CloseTransport
    ) {
        let failureEvents = AsyncStream<RTPStreamFailure>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        failures = failureEvents.stream
        failureContinuation = failureEvents.continuation
        packetizer = RTPPacketizer(timestampBase: timestampBase, ssrc: ssrc)
        nextSequenceNumber = sequenceNumber
        self.send = send
        self.closeTransport = closeTransport
        waiting.reserveCapacity(Self.maximumWaitingAccessUnits)
    }

    func updateCodecConfiguration(_ annexB: Data) {
        guard !closed else { return }
        nalProcessor.updateCodecConfiguration(annexB)
    }

    /// Returns after the whole AU has either entered the bounded queue or been rejected.
    /// It never waits for network writability.
    func enqueue(_ accessUnit: EncodedAccessUnit) -> RTPEnqueueResult {
        guard !closed else { return .closed }
        guard accessUnit.codecGeneration?.isValid != false else { return .accepted }
        if waiting.first?.codecGeneration?.isValid == false {
            waiting.removeAll { $0.codecGeneration?.isValid == false }
        }
        guard waiting.count < Self.maximumWaitingAccessUnits else { return .queueFull }

        let nals = nalProcessor.process(accessUnit.annexB)
        guard !nals.isEmpty else { return .accepted }

        waiting.append(
            QueuedAccessUnit(
                nals: nals,
                presentationTime: accessUnit.presentationTime,
                codecGeneration: accessUnit.codecGeneration
            )
        )
        startSenderIfNeeded()
        return .accepted
    }

    func close() async {
        if !closed {
            closed = true
            waiting.removeAll(keepingCapacity: false)
            senderTask?.cancel()
        }
        failureContinuation.finish()

        let task = senderTask
        await closeTransportOnce()
        await task?.value
        senderTask = nil
    }

    private func startSenderIfNeeded() {
        guard senderTask == nil else { return }
        senderTask = Task { [weak self] in
            guard let self else { return }
            await self.sendLoop()
        }
    }

    private func sendLoop() async {
        defer { senderTask = nil }

        while !closed, !Task.isCancelled {
            guard !waiting.isEmpty else { return }

            let accessUnit = waiting.removeFirst()
            guard accessUnit.codecGeneration?.isValid != false else { continue }
            let packets = packetizer.packets(
                for: accessUnit.nals,
                presentationTime: accessUnit.presentationTime,
                startingAt: nextSequenceNumber
            )

            for packet in packets {
                guard !closed, !Task.isCancelled else { return }
                guard accessUnit.codecGeneration?.isValid != false else { break }
                do {
                    guard try await send(packet, accessUnit.codecGeneration) == .sent else { break }
                    nextSequenceNumber &+= 1
                } catch {
                    if !closed, !Task.isCancelled {
                        closed = true
                        waiting.removeAll(keepingCapacity: false)
                        let failure = RTPStreamFailure.sendFailed(String(describing: error))
                        terminalFailure = failure
                        failureContinuation.yield(failure)
                        failureContinuation.finish()
                    }
                    await closeTransportOnce()
                    return
                }
            }
        }
    }

    private func closeTransportOnce() async {
        guard !transportClosed else { return }
        transportClosed = true
        await closeTransport()
    }
}
