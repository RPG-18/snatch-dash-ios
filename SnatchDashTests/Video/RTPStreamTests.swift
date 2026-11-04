import Foundation
import Testing
@testable import SnatchDash

@Suite("Bounded RTP stream")
struct RTPStreamTests {
    @Test("One active plus four waiting AUs rejects the newest whole AU without waiting")
    func queueOverflowRejectsNewestWholeAccessUnit() async throws {
        let sender = ControlledRTPSender(blockFirstPacket: true)
        let stream = makeStream(sender: sender)

        #expect(await stream.enqueue(unit(byte: 0, pts: 0)) == .accepted)
        await sender.waitForPacketCount(1)

        for value in 1...4 {
            #expect(await stream.enqueue(unit(byte: UInt8(value), pts: Int64(value * 100))) == .accepted)
        }
        #expect(await stream.enqueue(unit(byte: 0x7F, pts: 500)) == .queueFull)

        await sender.release()
        await sender.waitForPacketCount(5)

        #expect(await sender.payloadTailBytes() == [0, 1, 2, 3, 4])

        #expect(await stream.enqueue(unit(byte: 6, pts: 600)) == .accepted)
        await sender.waitForPacketCount(6)
        let packets = await sender.snapshot()
        #expect(rtpTimestamp(packets[5]) == 54_000)

        await stream.close()
    }

    @Test("Close during FU-A cancels the remaining fragments")
    func cancellationStopsInsideAccessUnit() async {
        let sender = ControlledRTPSender(blockFirstPacket: true)
        let stream = makeStream(sender: sender)
        var nal = Data([0x65])
        nal.append(Data(repeating: 0xAB, count: RTPPacketizer.maximumPayloadSize * 4))

        #expect(
            await stream.enqueue(
                EncodedAccessUnit(
                    annexB: annexB(nal),
                    presentationTime: .milliseconds(10),
                    isKeyFrame: true
                )
            ) == .accepted)
        await sender.waitForPacketCount(1)

        await stream.close()
        await stream.close()

        #expect(await sender.packetCount() == 1)
        #expect(await sender.closeCount() == 1)
    }

    @Test("Closing drops queued AUs and a new stream sends only its own session data")
    func reconnectDoesNotDrainStaleQueue() async {
        let sender = ControlledRTPSender(blockFirstPacket: true)
        let oldStream = makeStream(sender: sender, ssrc: 1)

        #expect(await oldStream.enqueue(unit(byte: 0x10, pts: 0)) == .accepted)
        await sender.waitForPacketCount(1)
        #expect(await oldStream.enqueue(unit(byte: 0x11, pts: 100)) == .accepted)
        #expect(await oldStream.enqueue(unit(byte: 0x12, pts: 200)) == .accepted)
        await oldStream.close()

        let newStream = makeStream(sender: sender, ssrc: 2)
        #expect(await newStream.enqueue(unit(byte: 0x20, pts: 300)) == .accepted)
        await sender.waitForPacketCount(2)

        let packets = await sender.snapshot()
        #expect(packets.compactMap(\.last) == [0x10, 0x20])
        #expect(packets.map { uint32($0, at: 8) } == [1, 2])
        await newStream.close()
    }

    @Test("Codec config is cached separately and does not consume presentation time")
    func separateConfigDoesNotAdvanceTimeline() async {
        let sender = ControlledRTPSender(blockFirstPacket: false)
        let stream = makeStream(sender: sender, timestampBase: 500)
        let config = annexB(Data([0x67, 0x42, 0, 0x15]), Data([0x68, 0x01]))

        await stream.updateCodecConfiguration(config)
        #expect(
            await stream.enqueue(
                EncodedAccessUnit(
                    annexB: annexB(Data([0x65, 0x55])),
                    presentationTime: .milliseconds(250),
                    isKeyFrame: true
                )
            ) == .accepted)
        await sender.waitForPacketCount(1)

        let packets = await sender.snapshot()
        let packet = packets[0]
        #expect(rtpTimestamp(packet) == 23_000)
        #expect((packet[12] & 0x1F) == 7)
        await stream.close()
    }

    @Test("A terminal send error is observable and closes the stream")
    func sendFailureIsVisibleToOwner() async {
        let recorder = RTPFailureCloseRecorder()
        let stream = RTPStream(
            sequenceNumber: 0,
            timestampBase: 0,
            ssrc: 1,
            send: { _ in throw SyntheticRTPSendError.unavailable },
            closeTransport: { await recorder.close() }
        )
        let observedFailure = Task<RTPStreamFailure?, Never> {
            for await failure in stream.failures {
                return failure
            }
            return nil
        }

        #expect(await stream.enqueue(unit(byte: 1, pts: 0)) == .accepted)
        #expect(await observedFailure.value == .sendFailed("unavailable"))
        #expect(await stream.enqueue(unit(byte: 2, pts: 100)) == .closed)
        await stream.close()
        #expect(await recorder.count() == 1)
    }

    private func makeStream(
        sender: ControlledRTPSender,
        timestampBase: UInt32 = 0,
        ssrc: UInt32 = 1
    ) -> RTPStream {
        RTPStream(
            sequenceNumber: 0,
            timestampBase: timestampBase,
            ssrc: ssrc,
            send: { packet in await sender.send(packet) },
            closeTransport: { await sender.closeTransport() }
        )
    }

    private func unit(byte: UInt8, pts: Int64) -> EncodedAccessUnit {
        EncodedAccessUnit(
            annexB: annexB(Data([0x41, byte])),
            presentationTime: .milliseconds(pts),
            isKeyFrame: false
        )
    }

    private func annexB(_ nals: Data...) -> Data {
        var result = Data()
        for nal in nals {
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(nal)
        }
        return result
    }

    private func rtpTimestamp(_ packet: Data) -> UInt32 {
        uint32(packet, at: 4)
    }

    private func uint32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24
            | UInt32(data[offset + 1]) << 16
            | UInt32(data[offset + 2]) << 8
            | UInt32(data[offset + 3])
    }
}

private actor ControlledRTPSender {
    private var packets: [Data] = []
    private var shouldBlock: Bool
    private var blockedSend: CheckedContinuation<Void, Never>?
    private var packetWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var closes = 0

    init(blockFirstPacket: Bool) {
        shouldBlock = blockFirstPacket
    }

    func send(_ packet: Data) async {
        packets.append(packet)
        resumeSatisfiedWaiters()

        guard shouldBlock else { return }
        await withCheckedContinuation { continuation in
            blockedSend = continuation
        }
    }

    func waitForPacketCount(_ count: Int) async {
        guard packets.count < count else { return }
        await withCheckedContinuation { continuation in
            packetWaiters.append((count, continuation))
        }
    }

    func release() {
        shouldBlock = false
        let continuation = blockedSend
        blockedSend = nil
        continuation?.resume()
    }

    func closeTransport() {
        closes += 1
        release()
    }

    func snapshot() -> [Data] {
        packets
    }

    func packetCount() -> Int {
        packets.count
    }

    func closeCount() -> Int {
        closes
    }

    func payloadTailBytes() -> [UInt8] {
        packets.compactMap(\.last)
    }

    private func resumeSatisfiedWaiters() {
        var remaining: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in packetWaiters {
            if packets.count >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        packetWaiters = remaining
    }
}

private enum SyntheticRTPSendError: Error {
    case unavailable
}

private actor RTPFailureCloseRecorder {
    private var closeCount = 0

    func close() {
        closeCount += 1
    }

    func count() -> Int {
        closeCount
    }
}
