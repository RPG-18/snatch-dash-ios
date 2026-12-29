import Foundation
import Testing
@testable import SnatchDash

@Suite("K1G Android wire goldens")
struct K1GGoldenTests {
    // Expected bytes are transcribed from Android's independent capture-derived
    // K1GGoldenTest and static K1GMediaGoldenTest, never from the Swift serializer under test.
    @Test("Fixed command packets retain captured bytes")
    func fixedCommands() throws {
        let cases: [(K1GCommand, String)] = [
            (.authRequest, "0016000200000000020100054b314720000804000101"),
            (.timeSync(hour: 1, minute: 2, second: 3), "0018000200000000020100054b3147200006060003010203"),
            (.hostnameAnnounce("Snatch"), "001c000200000000020100054b31472001060b0007536e6174636800"),
            (.navContext, "0016000200000000020100054b31472000052e00011e"),
            (.emptyLists, "002a000600000000020100054b31472000052f0001000530000100053100010005320001000533000100"),
            (.navStart, "0016000200000000020100054b31472000068000010b"),
            (.navPlaceholder, "0017000200000000020100054b31472000060a00020000"),
            (.projectionFrame, "0016000200000000020100054b314720000556000155"),
            (.projectionOn, "0016000200000000020100054b314720000605000155"),
            (.projectionStop, "0016000200000000020100054b3147200005560001aa"),
            (.projectionOff, "0016000200000000020100054b3147200006050001aa"),
            (.decoderOpenedAck(keyFrame: true), "0016000200000000020100054b314720000611000155"),
            (.decoderOpenedAck(keyFrame: false), "0016000200000000020100054b314720000612000155"),
            (.buttonAck(0x22), "0016000200000000020100054b314720000680000122"),
            (.zoomLimit(.applied), "0016000200000000020100054b31472000060c000130"),
            (.zoomLimit(.atMaximum), "0016000200000000020100054b31472000060c000120"),
            (.zoomLimit(.atMinimum), "0016000200000000020100054b31472000060c000110"),
            (.callClear, "0016000200000000020100054b314720000522000100"),
        ]
        for (command, expected) in cases {
            #expect(try K1GCodec.encode(command).testHex == expected)
        }
    }

    @Test("Auth response requires and preserves one RSA-1024 block")
    func authResponsePacket() throws {
        let ciphertext = Data((0..<128).map(UInt8.init))
        let packet = try K1GCodec.encode(.authSendKey(ciphertext))
        #expect(packet.count == 149)
        #expect(packet.prefix(21).testHex == "0095000200000000020100054b3147200008000080")
        #expect(packet.dropFirst(21) == ciphertext)
        #expect(throws: K1GCodecError.invalidAuthCiphertextLength(127)) {
            try K1GCodec.encode(.authSendKey(Data(count: 127)))
        }
    }

    @Test("Hostname uses a 200-byte raw UTF-8 boundary and keeps its terminator")
    func hostnameBoundary() throws {
        let packet = try K1GCodec.encode(.hostnameAnnounce(String(repeating: "A", count: 250)))
        #expect(packet.count == 222)
        #expect(packet.prefix(21).testHex == "00de000200000000020100054b31472001060b00c9")
        #expect(packet[21..<221] == Data(repeating: 0x41, count: 200))
        #expect(packet[221] == 0)

        let split = try K1GCodec.encode(.hostnameAnnounce(String(repeating: "→", count: 67)))
        #expect(split[219..<222].testHex == "e28600")
    }

    @Test("Heartbeat retains its anomalous segment count")
    func heartbeat() throws {
        #expect(
            try K1GCodec.encode(.heartbeat()).testHex == "0049000b00000000020100054b314720"
                + "0006080001050610000141060300015506040001a2060f0001aa"
                + "0601000101054c000113052d00020000051b0001190521000132054d000132"
        )
        #expect(
            try K1GCodec.encode(.heartbeat(tempC: 25, musicVolume: 0x10, callVolume: 0x1A)).testHex
                == "0049000b00000000020100054b314720" + "0006080001050610000141060300015506040001a2060f0001aa"
                + "0601000101054c000110052d00020000051b00011a0521000132054d000132"
        )
    }

    #if DEBUG && os(iOS)
        @Test func guidanceClearProbeContainsOnlyAnEmptyTitle() throws {
            let datagram = try K1GCodec.encode(.guidanceClearProbe)
            let fields = try K1GPacket.parseIncoming(datagram)
            #expect(fields.count == 2)  // Envelope plus one title TLV.
            #expect(fields.last == K1GTLV(type: 0x05, subtype: 0x01, bytes: 0x00))
        }
    #endif

    @Test("Route and active navigation match captured cards")
    func navigationCards() throws {
        let route = try K1GCodec.encode(.routeCard(K1GRouteCard(title: "Taille de Mas du Gr")))
        #expect(
            route.testHex == "007e001100000000020100054b31472000" + "050100145461696c6c65206465204d617320647520477200"
                + "050200013c050300013405050002000005060001300507000130"
                + "050800043033303305540001300509000200000546000110"
                + "050a000155050c000104050b00063030313030300555000120" + "06050001aa060d0001aa"
        )
        #expect(
            try K1GCodec.encode(.activeNav(K1GActiveNav())).testHex == "003b000900000000020100054b31472000"
                + "05020001090504000201f405060001300509000201f4" + "0546000130050a0001550605000155060d0001aa"
        )

        let live = K1GRouteCard(
            title: "Taille de Mas du Gr",
            projectionOn: true,
            maneuver: 0x15,
            primaryUnit: 0x10,
            totalDistance: 0x1234,
            totalUnit: 0x30,
            etaHHMM: "1845"
        )
        let packet = try K1GCodec.encode(.routeCard(live))
        #expect(packet[45] == 0x15)
        #expect(packet[61] == 0x10)
        #expect(packet[71..<75] == Data("1845".utf8))
        #expect(packet[84] == 0x12 && packet[85] == 0x34)
        #expect(packet[90] == 0x30)
        #expect(packet[120] == 0x55)
        let lossyETA = try K1GCodec.encode(
            .routeCard(
                K1GRouteCard(
                    title: "Taille de Mas du Gr",
                    etaHHMM: "ЯЯЯЯ"
                )))
        #expect(lossyETA[71..<75] == Data("????".utf8))
    }

    @Test("Media, call, and artwork scalar packets match Android vectors")
    func mediaCommands() throws {
        let cases: [(K1GCommand, String)] = [
            (.nowPlaying(title: "A", album: "B", artist: "C"), "001a000200000000020100054b31472000050d00054100420043"),
            (.mediaActive(true), "0016000200000000020100054b314720000517000155"),
            (.mediaActive(false), "0016000200000000020100054b3147200005170001aa"),
            (.mediaPlayback(true), "0016000200000000020100054b314720000519000155"),
            (.mediaPlayback(false), "0016000200000000020100054b3147200005190001aa"),
            (.albumArtMarker(true), "0016000200000000020100054b314720000558000155"),
            (.albumArtMarker(false), "0016000200000000020100054b3147200005580001aa"),
            (
                .albumArtChunk(Data([0x00, 0x03, 0xE9, 0x12, 0x34])),
                "001a000200000000020100054b31472000054000050003e91234"
            ),
            (.albumArtChunk(Data([0xFF])), "0016000200000000020100054b3147200005400001ff"),
            (.callNotify("Motor"), "001b000200000000020100054b31472000052200064d6f746f7200"),
        ]
        for (command, expected) in cases {
            #expect(try K1GCodec.encode(command).testHex == expected)
        }
    }

    @Test("Captured initial burst preserves order, sequence bytes, and count oddity")
    func initialBurst() throws {
        let steps = K1GScripts.initialBurst(
            hostname: "Snatch",
            time: K1GClockTime(hour: 1, minute: 2, second: 3)
        )
        #expect(steps.count == 9)
        #expect(steps.allSatisfy { $0.pauseAfter == .milliseconds(20) })
        let packets = try steps.map { try K1GCodec.encode($0.command) }
        #expect(packets.map { $0[16] } == [0, 1, 0, 3, 4, 5, 6, 8, 9])
        #expect(packets[8].prefix(4).testHex == "0044000a")
        #expect(
            packets[8].testHex == "0044000a00000000020100054b3147200906080001ff060300015506040001a2060f0001aa"
                + "0601000101054c000113052d00020000051b0001190521000132054d000132"
        )
    }

    @Test("Navigation entry has no route or maneuver cards")
    func navigationScript() {
        let steps = K1GScripts.enterNavMode()
        #expect(steps.map(\.command) == [.navContext, .emptyLists, .projectionFrame, .navPlaceholder, .navStart])
        let expectedPauses: [Duration] = [
            .milliseconds(40), .milliseconds(40), .milliseconds(60), .milliseconds(10), .zero,
        ]
        #expect(steps.map(\.pauseAfter) == expectedPauses)
    }

    @Test("Sequence patch changes only byte 16 and wraps as UInt8")
    func patchSequence() throws {
        let original = try K1GCodec.encode(.projectionFrame)
        let patched = try K1GPacket.patchSequence(original, sequence: 0xFF)
        #expect(patched[16] == 0xFF)
        #expect(patched[..<16] == original[..<16])
        #expect(patched.dropFirst(17) == original.dropFirst(17))
    }

    @Test("Sequence patch accepts Data slices with nonzero indices")
    func patchSequenceSlice() throws {
        let packet = try K1GCodec.encode(.projectionFrame)
        var storage = Data([0xEE])
        storage.append(packet)
        storage.append(0xDD)
        let slice = storage[1..<(1 + packet.count)]
        let patched = try K1GPacket.patchSequence(slice, sequence: 0x42)
        #expect(patched[patched.index(patched.startIndex, offsetBy: 16)] == 0x42)
        #expect(patched.count == packet.count)
    }
}
