import Foundation

protocol K1GTransport: Sendable {
    func send(_ data: Data, guidanceLifetime: DashCodecGeneration?) async throws -> DashDatagramSendResult
    func receive() async throws -> DashDatagram
    func close() async
}

extension K1GTransport {
    func send(_ data: Data) async throws {
        _ = try await send(data, guidanceLifetime: nil)
    }
}

actor DashUDPTransport: K1GTransport {
    nonisolated let controlLocalPort: UInt16
    nonisolated let receivePort: UInt16
    private let link: DashLink
    private let controlRemotePort: UInt16
    private let transmitter: any DashDatagramSending
    private let receiver: any DashDatagramReceiving
    private let trafficGate: DashTrafficGate?

    private var nextSequence: UInt8
    private var pendingSends: [PendingControlSend] = []
    private var pendingSendIndex = 0
    private var sendLoopRunning = false
    private var sendLoopTask: Task<Void, Never>?
    private var isClosed = false

    static func open(
        link: DashLink,
        controlLocalPort: UInt16 = 2_000,
        receivePort: UInt16 = 2_002,
        controlRemotePort: UInt16 = 2_000,
        trafficGate: DashTrafficGate? = nil
    ) async throws -> DashUDPTransport {
        let receiver = try await UDPDatagramSocket.open(
            interfaceIndex: link.interfaceIndex,
            localPort: receivePort
        )

        do {
            let transmitter = try await UDPDatagramSocket.open(
                interfaceIndex: link.interfaceIndex,
                localPort: controlLocalPort,
                broadcast: true,
                trafficGate: trafficGate
            )
            return DashUDPTransport(
                link: link,
                controlRemotePort: controlRemotePort,
                transmitter: transmitter,
                receiver: receiver,
                initialSequence: 0,
                controlLocalPort: transmitter.localPort,
                receivePort: receiver.localPort,
                trafficGate: trafficGate
            )
        } catch {
            await receiver.close()
            throw error
        }
    }

    init(
        link: DashLink,
        controlRemotePort: UInt16,
        transmitter: any DashDatagramSending,
        receiver: any DashDatagramReceiving,
        initialSequence: UInt8 = 0,
        controlLocalPort: UInt16 = 0,
        receivePort: UInt16 = 0,
        trafficGate: DashTrafficGate? = nil
    ) {
        self.link = link
        self.controlRemotePort = controlRemotePort
        self.transmitter = transmitter
        self.receiver = receiver
        self.controlLocalPort = controlLocalPort
        self.receivePort = receivePort
        self.trafficGate = trafficGate
        nextSequence = initialSequence
    }

    func send(_ data: Data, guidanceLifetime: DashCodecGeneration?) async throws -> DashDatagramSendResult {
        let cancellation = DashSendCancellation<DashDatagramSendResult>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard !isClosed else {
                throw DashTransportError.closed
            }

            return try await withCheckedThrowingContinuation { continuation in
                cancellation.installCompletion(continuation)
                pendingSends.append(
                    PendingControlSend(
                        data: data,
                        guidanceLifetime: guidanceLifetime,
                        cancellation: cancellation
                    )
                )
                guard !sendLoopRunning else {
                    return
                }
                sendLoopRunning = true
                let task = Task { await drainSends() }
                sendLoopTask = task
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    func receive() async throws -> DashDatagram {
        guard !isClosed else {
            throw DashTransportError.closed
        }
        return try await receiver.receive()
    }

    func close() async {
        guard !isClosed else {
            trafficGate?.close()
            await transmitter.close()
            await receiver.close()
            await sendLoopTask?.value
            return
        }

        isClosed = true
        trafficGate?.close()
        failPendingSends(with: DashTransportError.closed)
        await transmitter.close()
        await receiver.close()
        await sendLoopTask?.value
    }

    private func drainSends() async {
        while pendingSendIndex < pendingSends.count, !isClosed {
            let pending = pendingSends[pendingSendIndex]
            pendingSendIndex += 1
            guard !pending.cancellation.isCancelled else {
                pending.cancellation.resume(throwing: CancellationError())
                continue
            }

            let packet: Data
            do {
                packet = try K1GPacket.patchSequence(pending.data, sequence: nextSequence)
            } catch {
                pending.cancellation.resume(throwing: error)
                continue
            }

            let operation = Task {
                try await transmitter.send(
                    packet,
                    host: link.broadcast,
                    port: controlRemotePort,
                    codecGeneration: pending.guidanceLifetime
                )
            }
            pending.cancellation.install {
                operation.cancel()
            }
            do {
                let result = try await operation.value
                if result == .sent {
                    nextSequence &+= 1
                }
                pending.cancellation.resume(returning: result)
            } catch {
                if pending.cancellation.isCancelled || error is CancellationError {
                    pending.cancellation.resume(throwing: CancellationError())
                    continue
                }

                isClosed = true
                trafficGate?.close()
                await transmitter.close()
                await receiver.close()
                pending.cancellation.resume(throwing: error)
                failPendingSends(with: error)
                sendLoopRunning = false
                sendLoopTask = nil
                return
            }
        }
        pendingSends.removeAll(keepingCapacity: !isClosed)
        pendingSendIndex = 0
        sendLoopRunning = false
        sendLoopTask = nil
    }

    private func failPendingSends(with error: any Error) {
        while pendingSendIndex < pendingSends.count {
            let pending = pendingSends[pendingSendIndex]
            pending.cancellation.resume(
                throwing: pending.cancellation.isCancelled ? CancellationError() : error
            )
            pendingSendIndex += 1
        }
        pendingSends.removeAll(keepingCapacity: false)
        pendingSendIndex = 0
    }
}

private struct PendingControlSend {
    let data: Data
    let guidanceLifetime: DashCodecGeneration?
    let cancellation: DashSendCancellation<DashDatagramSendResult>
}
