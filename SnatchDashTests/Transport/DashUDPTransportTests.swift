import Foundation
import Testing
@testable import SnatchDash

struct DashUDPTransportTests {
    @Test func serializesSlowConcurrentSendsAndWrapsSequence() async throws {
        let link = try DashLink(
            ssid: "dash",
            interfaceName: "test0",
            interfaceIndex: 8,
            address: "192.168.50.10",
            netmask: "255.255.255.0"
        )
        let sender = BlockingRecordingSender()
        let receiver = ClosedTestReceiver()
        let transport = DashUDPTransport(
            link: link,
            controlRemotePort: 2_000,
            transmitter: sender,
            receiver: receiver,
            initialSequence: 254
        )

        let first = Task {
            try await transport.send(try controlPacket(marker: 0))
        }
        await sender.waitUntilFirstSendStarts()

        let remaining = (1..<4).map { marker in
            Task {
                try await transport.send(try controlPacket(marker: UInt8(marker)))
            }
        }
        await Task.yield()
        await sender.releaseFirstSend()

        try await first.value
        for task in remaining {
            try await task.value
        }

        let snapshot = await sender.snapshot()
        #expect(snapshot.maximumConcurrentSends == 1)
        #expect(snapshot.datagrams.count == 4)
        #expect(snapshot.datagrams.map { $0.data[16] } == [254, 255, 0, 1])
        #expect(Set(snapshot.datagrams.map { $0.data[17] }) == Set([0, 1, 2, 3]))
        #expect(snapshot.datagrams.allSatisfy { $0.host == link.broadcast })
        #expect(snapshot.datagrams.allSatisfy { $0.port == 2_000 })

        await transport.close()
    }

    @Test func cancellingInFlightSendKeepsTransportUsableAndReusesSequence() async throws {
        let link = try DashLink(
            ssid: "dash",
            interfaceName: "test0",
            interfaceIndex: 8,
            address: "192.168.60.10",
            netmask: "255.255.255.0"
        )
        let sender = BlockingRecordingSender()
        let transport = DashUDPTransport(
            link: link,
            controlRemotePort: 2_000,
            transmitter: sender,
            receiver: ClosedTestReceiver()
        )

        let cancelledSend = Task {
            try await transport.send(try controlPacket(marker: 0x10))
        }
        await sender.waitUntilFirstSendStarts()
        cancelledSend.cancel()
        do {
            try await cancelledSend.value
            Issue.record("Cancelled in-flight send unexpectedly succeeded")
        } catch {
            #expect(error is CancellationError)
        }
        let cancelledSnapshot = await sender.snapshot()
        #expect(cancelledSnapshot.datagrams.isEmpty)

        try await transport.send(try controlPacket(marker: 0x11))
        let snapshot = await sender.snapshot()
        #expect(snapshot.datagrams.count == 1)
        #expect(snapshot.datagrams[0].data[16] == 0)
        #expect(snapshot.datagrams[0].data[17] == 0x11)

        await transport.close()
    }

    @Test func cancellingQueuedSendDoesNotBypassBlockedPacket() async throws {
        let link = try DashLink(
            ssid: "dash",
            interfaceName: "test0",
            interfaceIndex: 8,
            address: "192.168.61.10",
            netmask: "255.255.255.0"
        )
        let sender = BlockingRecordingSender()
        let transport = DashUDPTransport(
            link: link,
            controlRemotePort: 2_000,
            transmitter: sender,
            receiver: ClosedTestReceiver()
        )

        let first = Task {
            try await transport.send(try controlPacket(marker: 0x20))
        }
        await sender.waitUntilFirstSendStarts()

        let invocation = SendInvocationProbe()
        let cancelledQueuedSend = Task {
            await invocation.markStarted()
            try await transport.send(try controlPacket(marker: 0x21))
        }
        await invocation.waitUntilStarted()
        await Task.yield()
        cancelledQueuedSend.cancel()
        do {
            try await cancelledQueuedSend.value
            Issue.record("Cancelled queued send unexpectedly succeeded")
        } catch {
            #expect(error is CancellationError)
        }

        await sender.releaseFirstSend()
        try await first.value

        try await transport.send(try controlPacket(marker: 0x22))
        let snapshot = await sender.snapshot()
        #expect(snapshot.datagrams.map { $0.data[17] } == [0x20, 0x22])
        #expect(snapshot.datagrams.map { $0.data[16] } == [0, 1])
        #expect(snapshot.maximumConcurrentSends == 1)

        await transport.close()
    }

    @Test func failedActualSendPropagatesAndClosesBothDirections() async throws {
        let link = try DashLink(
            ssid: "dash",
            interfaceName: "test0",
            interfaceIndex: 8,
            address: "10.20.30.40",
            netmask: "255.255.255.0"
        )
        let sender = AlwaysFailingSender()
        let receiver = ClosedTestReceiver()
        let transport = DashUDPTransport(
            link: link,
            controlRemotePort: 2_000,
            transmitter: sender,
            receiver: receiver
        )

        do {
            try await transport.send(try controlPacket(marker: 9))
            Issue.record("Failed datagram send unexpectedly succeeded")
        } catch {
            #expect(error as? TestTransportError == .sendFailed)
        }

        #expect(await sender.isClosed())
        #expect(await receiver.isClosed())

        do {
            try await transport.send(try controlPacket(marker: 10))
            Issue.record("Faulted transport accepted another packet")
        } catch {
            #expect(error as? DashTransportError == .closed)
        }
    }

    @Test func rejectsPacketWithoutSequenceByteBeforeTransmission() async throws {
        let link = try DashLink(
            ssid: "dash",
            interfaceName: "test0",
            interfaceIndex: 8,
            address: "172.16.4.3",
            netmask: "255.255.252.0"
        )
        let sender = BlockingRecordingSender(released: true)
        let receiver = ClosedTestReceiver()
        let transport = DashUDPTransport(
            link: link,
            controlRemotePort: 2_000,
            transmitter: sender,
            receiver: receiver
        )

        do {
            try await transport.send(Data(repeating: 0, count: 16))
            Issue.record("Short control packet unexpectedly reached the sender")
        } catch {
            #expect(error as? K1GPacketError == .invalidOutgoingPacket)
        }
        let emptySnapshot = await sender.snapshot()
        #expect(emptySnapshot.datagrams.isEmpty)

        try await transport.send(try controlPacket(marker: 0x44))
        let snapshot = await sender.snapshot()
        #expect(snapshot.datagrams.count == 1)
        #expect(snapshot.datagrams[0].data[16] == 0)
        #expect(snapshot.datagrams[0].data[17] == 0x44)

        await transport.close()
    }
}

private func controlPacket(marker: UInt8) throws -> Data {
    try K1GPacket.build([
        K1GTLV(type: marker, subtype: 0, value: Data())
    ])
}

private struct RecordedDatagram: Sendable, Equatable {
    let data: Data
    let host: String
    let port: UInt16
}

private struct SenderSnapshot: Sendable {
    let datagrams: [RecordedDatagram]
    let maximumConcurrentSends: Int
}

private actor SendInvocationProbe {
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        started = true
        let waiters = waiters
        self.waiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitUntilStarted() async {
        guard !started else {
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private actor BlockingRecordingSender: DashDatagramSending {
    private var datagrams: [RecordedDatagram] = []
    private var activeSends = 0
    private var maximumConcurrentSends = 0
    private var firstSendStarted = false
    private var firstSendReleased: Bool
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var closed = false

    init(released: Bool = false) {
        firstSendReleased = released
    }

    func send(
        _ data: Data, host: String, port: UInt16, codecGeneration: DashCodecGeneration?
    ) async throws -> DashDatagramSendResult {
        guard !closed else {
            throw DashTransportError.closed
        }

        activeSends += 1
        maximumConcurrentSends = max(maximumConcurrentSends, activeSends)
        defer { activeSends -= 1 }

        if !firstSendStarted {
            firstSendStarted = true
            let waiters = startWaiters
            startWaiters.removeAll(keepingCapacity: false)
            for waiter in waiters {
                waiter.resume()
            }
            if !firstSendReleased {
                try await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        releaseWaiters.append(continuation)
                    }
                    try Task.checkCancellation()
                } onCancel: {
                    Task { await self.releaseFirstSend() }
                }
            }
        }

        guard !closed else {
            throw DashTransportError.closed
        }
        guard codecGeneration?.isValid != false else { return .obsoleteCodecGeneration }
        datagrams.append(RecordedDatagram(data: data, host: host, port: port))
        return .sent
    }

    func close() async {
        closed = true
        firstSendReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitUntilFirstSendStarts() async {
        guard !firstSendStarted else {
            return
        }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func releaseFirstSend() {
        firstSendReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    func snapshot() -> SenderSnapshot {
        SenderSnapshot(
            datagrams: datagrams,
            maximumConcurrentSends: maximumConcurrentSends
        )
    }
}

private enum TestTransportError: Error {
    case sendFailed
}

private actor AlwaysFailingSender: DashDatagramSending {
    private var closed = false

    func send(
        _ data: Data, host: String, port: UInt16, codecGeneration: DashCodecGeneration?
    ) async throws -> DashDatagramSendResult {
        throw TestTransportError.sendFailed
    }

    func close() async {
        closed = true
    }

    func isClosed() -> Bool {
        closed
    }
}

private actor ClosedTestReceiver: DashDatagramReceiving {
    private var closed = false

    func receive() async throws -> DashDatagram {
        throw DashTransportError.closed
    }

    func close() async {
        closed = true
    }

    func isClosed() -> Bool {
        closed
    }
}
