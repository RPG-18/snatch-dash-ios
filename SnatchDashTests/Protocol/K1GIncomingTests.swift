import Foundation
import Testing
@testable import SnatchDash

@Suite("K1G strict incoming decoder")
struct K1GIncomingTests {
    // Healthy vectors are datagrams captured by the Android project on 2026-09-18.
    @Test("Captured messages retain wire order and typed meaning")
    func capturedMessages() throws {
        let messages = try K1GCodec.decodeIncoming(
            Data(testHex: "0018000200000000010100054b314700220c150003000000")
        )
        #expect(
            messages == [
                .unknown(K1GTLV(type: 0x01, subtype: 0x01, value: Data(testHex: "4b31470022"))),
                .telemetry(subtype: 0x15, value: Data([0, 0, 0])),
            ])

        #expect(
            try K1GCodec.decodeIncoming(Data(testHex: "000d0001000000000900000113")) == [
                .button(code: 0x13, raw: Data([0x13]))
            ]
        )
        #expect(
            try K1GCodec.decodeIncoming(Data(testHex: "00120002000000000c140001000906000155")) == [
                .telemetry(subtype: 0x14, value: Data([0])), .decoderOpened(keyFrame: true),
            ]
        )
        #expect(
            try K1GCodec.decodeIncoming(Data(testHex: "000d00010000000009040001aa")) == [
                .unknown(K1GTLV(type: 0x09, subtype: 0x04, value: Data([0xAA])))
            ]
        )
    }

    @Test("Auth status accepts only byte 01")
    func authStatus() throws {
        for (value, accepted) in [(UInt8(1), true), (0, false), (2, false)] {
            let packet = incomingPacket([(0x07, 0x01, Data([value]))])
            #expect(try K1GCodec.decodeIncoming(packet) == [.authResult(accepted: accepted)])
        }
        #expect(
            try K1GCodec.decodeIncoming(incomingPacket([(0x07, 0x01, Data())])) == [.authResult(accepted: false)]
        )
    }

    @Test("RSA modulus and exponent retain independent TLV values and order")
    func authKeyParts() throws {
        let modulus = Data((0..<128).map(UInt8.init))
        let exponent = Data([0x01, 0x00, 0x01])
        #expect(
            try K1GCodec.decodeIncoming(
                incomingPacket([
                    (0x07, 0x03, exponent),
                    (0x07, 0x00, modulus),
                ])) == [.authExponent(exponent), .authModulus(modulus)]
        )
    }

    @Test("Unknown TLV does not hide a following known TLV")
    func unknownSkippedSafely() throws {
        let messages = try K1GCodec.decodeIncoming(
            incomingPacket([
                (0x42, 0x99, Data([1, 2, 3])),
                (0x09, 0x00, Data([0, 1, 0x22])),
            ]))
        #expect(messages.last == .button(code: 0x22, raw: Data([0, 1, 0x22])))
    }

    @Test("Malformed datagram is all-or-nothing and next packet remains valid")
    func malformedAllOrNothing() throws {
        var malformed = incomingPacket([
            (0x09, 0x00, Data([0x22])),
            (0x07, 0x01, Data([0x01])),
        ])
        malformed[malformed.count - 3] = 0x00
        malformed[malformed.count - 2] = 0x05
        #expect(throws: K1GPacketError.self) {
            try K1GCodec.decodeIncoming(malformed)
        }

        let valid = incomingPacket([(0x09, 0x00, Data([0x05]))])
        #expect(
            try K1GCodec.decodeIncoming(valid) == [.button(code: 0x05, raw: Data([0x05]))]
        )
    }

    @Test("Outer length mismatch, truncated header, count mismatch, and trailing bytes reject")
    func corruptContainers() {
        let valid = incomingPacket([(0x0C, 0x08, Data([0, 0]))])
        var wrongOuter = valid
        wrongOuter[1] &+= 1
        #expect(throws: K1GPacketError.self) { try K1GCodec.decodeIncoming(wrongOuter) }

        var truncatedHeader = Data(testHex: "000a0001000000000c08")
        #expect(throws: K1GPacketError.self) { try K1GCodec.decodeIncoming(truncatedHeader) }

        var countTooLarge = valid
        countTooLarge[3] = 2
        #expect(throws: K1GPacketError.self) { try K1GCodec.decodeIncoming(countTooLarge) }

        var trailing = valid
        trailing.append(0xFF)
        trailing[1] &+= 1
        #expect(throws: K1GPacketError.self) { try K1GCodec.decodeIncoming(trailing) }

        truncatedHeader.removeAll()
        #expect(throws: K1GPacketError.self) { try K1GCodec.decodeIncoming(truncatedHeader) }
    }

    @Test("Control datagram boundary accepts 2048 and rejects 2049")
    func maximumDatagramSize() throws {
        let maximum = incomingPacket([(0x42, 0x01, Data(count: 2_036))])
        #expect(maximum.count == 2_048)
        #expect(try K1GCodec.decodeIncoming(maximum).count == 1)

        let oversized = incomingPacket([(0x42, 0x01, Data(count: 2_037))])
        #expect(oversized.count == 2_049)
        #expect(throws: K1GPacketError.packetTooLarge(actual: 2_049, maximum: 2_048)) {
            try K1GCodec.decodeIncoming(oversized)
        }
    }

    @Test("Incoming decoder accepts a bounded Data slice")
    func slicedDatagram() throws {
        let packet = incomingPacket([(0x09, 0x00, Data([0x22]))])
        var storage = Data([0xEE])
        storage.append(packet)
        storage.append(0xDD)
        let slice = storage[1..<(1 + packet.count)]
        #expect(
            try K1GCodec.decodeIncoming(slice) == [.button(code: 0x22, raw: Data([0x22]))]
        )
    }
}
