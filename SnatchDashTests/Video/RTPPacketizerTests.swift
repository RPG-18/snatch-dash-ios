import Foundation
import Testing
@testable import SnatchDash

@Suite("RTP H.264 packetization")
struct RTPPacketizerTests {
    @Test("1380-byte NAL is single-packet and 1381-byte NAL reconstructs from FU-A")
    func payloadBoundaryAndFUAReconstruction() throws {
        var exact = Data([0x41])
        exact.append(Data(repeating: 0x11, count: RTPPacketizer.maximumPayloadSize - 1))
        var oversized = Data([0x65])
        oversized.append(Data(repeating: 0xA7, count: RTPPacketizer.maximumPayloadSize))
        var packetizer = RTPPacketizer(sequenceNumber: 10, timestampBase: 20, ssrc: 30)

        let exactPackets = packetizer.packets(
            for: [ProcessedNAL(data: exact, endOfAccessUnit: true)],
            presentationTime: .milliseconds(7)
        )
        let oversizedPackets = packetizer.packets(
            for: [ProcessedNAL(data: oversized, endOfAccessUnit: true)],
            presentationTime: .milliseconds(8)
        )

        let exactPacket = try #require(exactPackets.first)
        #expect(exactPackets.count == 1)
        #expect(exactPacket.count == 12 + RTPPacketizer.maximumPayloadSize)
        #expect(exactPacket.dropFirst(12) == exact)
        #expect(payloadType(of: exactPacket) == 96)
        #expect(marker(of: exactPacket))

        try #require(oversizedPackets.count == 2)
        #expect(oversizedPackets.allSatisfy { ($0[12] & 0x1F) == 28 })
        #expect((oversizedPackets[0][13] & 0x80) != 0)
        #expect((oversizedPackets[0][13] & 0x40) == 0)
        #expect((oversizedPackets[1][13] & 0x80) == 0)
        #expect((oversizedPackets[1][13] & 0x40) != 0)
        #expect(!marker(of: oversizedPackets[0]))
        #expect(marker(of: oversizedPackets[1]))
        #expect(reconstructFUA(oversizedPackets) == oversized)
    }

    @Test("Every packet in one AU shares timestamp and only the last packet is marked")
    func multiNALMarkersAndTimestamp() throws {
        let first = Data([0x41, 0x01])
        var last = Data([0x61])
        last.append(Data(repeating: 0xCC, count: RTPPacketizer.maximumPayloadSize * 2))
        var packetizer = RTPPacketizer(sequenceNumber: 100, timestampBase: 4_000, ssrc: 0x0102_0304)

        let packets = packetizer.packets(
            for: [
                ProcessedNAL(data: first, endOfAccessUnit: false),
                ProcessedNAL(data: last, endOfAccessUnit: true),
            ],
            presentationTime: .milliseconds(250)
        )

        try #require(packets.count == 4)
        let lastPacket = try #require(packets.last)
        #expect(packets.dropLast().allSatisfy { !marker(of: $0) })
        #expect(marker(of: lastPacket))
        #expect(Set(packets.map(timestamp(of:))).count == 1)
        #expect(packets.map(sequence(of:)) == [100, 101, 102, 103])
        #expect(packets.allSatisfy { payloadType(of: $0) == 96 })
        #expect(packets.allSatisfy { uint32($0, at: 8) == 0x0102_0304 })
    }

    @Test("Sequence and 90 kHz timestamp wrap at their wire widths")
    func sequenceAndTimestampWrap() {
        var packetizer = RTPPacketizer(
            sequenceNumber: UInt16.max,
            timestampBase: UInt32.max - 44,
            ssrc: 7
        )
        let nals = [
            ProcessedNAL(data: Data([0x41, 1]), endOfAccessUnit: false),
            ProcessedNAL(data: Data([0x41, 2]), endOfAccessUnit: true),
        ]

        let wrapped = packetizer.packets(for: nals, presentationTime: .milliseconds(1))
        let later = packetizer.packets(
            for: [ProcessedNAL(data: Data([0x41, 3]), endOfAccessUnit: true)],
            presentationTime: .milliseconds(Int64(UInt32.max) + 3)
        )

        #expect(wrapped.map(sequence(of:)) == [UInt16.max, 0])
        #expect(wrapped.map(timestamp(of:)) == [45, 45])
        #expect(sequence(of: later[0]) == 1)
        #expect(timestamp(of: later[0]) == 135)
    }

    private func reconstructFUA(_ packets: [Data]) -> Data {
        guard let first = packets.first else { return Data() }
        let nalHeader = (first[12] & 0xE0) | (first[13] & 0x1F)
        var result = Data([nalHeader])
        for packet in packets {
            result.append(packet.dropFirst(14))
        }
        return result
    }

    private func marker(of packet: Data) -> Bool {
        packet[1] & 0x80 != 0
    }

    private func payloadType(of packet: Data) -> UInt8 {
        packet[1] & 0x7F
    }

    private func sequence(of packet: Data) -> UInt16 {
        UInt16(packet[2]) << 8 | UInt16(packet[3])
    }

    private func timestamp(of packet: Data) -> UInt32 {
        uint32(packet, at: 4)
    }

    private func uint32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24
            | UInt32(data[offset + 1]) << 16
            | UInt32(data[offset + 2]) << 8
            | UInt32(data[offset + 3])
    }
}
