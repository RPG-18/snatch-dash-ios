import Foundation
import Testing
@testable import SnatchDash

@Suite("K1G display text compatibility")
struct K1GDisplayTextTests {
    // NFC/Й/Ё/expansion/boundary vectors are transcribed from Android
    // K1GDisplayTextTest; the broader Russian and Greek cases pin the same documented ICU chain.
    @Test("NFC and decomposed forms produce identical full fields")
    func normalization() throws {
        #expect(try K1GCodec.displayText("é".repeated(20), maximumBytes: 20) == Data(repeating: 0x65, count: 20))
        #expect(
            try K1GCodec.displayText("e\u{0301}".repeated(20), maximumBytes: 20) == Data(repeating: 0x65, count: 20))
        #expect(try K1GCodec.displayText("Йога", maximumBytes: 20) == Data("Yoga".utf8))
        #expect(try K1GCodec.displayText("И\u{0306}ога", maximumBytes: 20) == Data("Yoga".utf8))
        #expect(
            try K1GCodec.displayText("A\0e\u{0301}\t", maximumBytes: 20) == Data("A\0e\t".utf8)
        )
    }

    @Test("Russian BGN and other-script transliteration are byte-compatible")
    func transliterationVectors() throws {
        #expect(
            try K1GCodec.displayText("Привет Щука Яна Юрий Жора", maximumBytes: 60)
                == Data("Privet Shchuka Yana Yuriy Zhora".utf8)
        )
        #expect(try K1GCodec.displayText("Αθήνα", maximumBytes: 20) == Data("Athena".utf8))
    }

    @Test("Expansion occurs before byte truncation")
    func expansionBeforeTruncation() throws {
        #expect(
            try K1GCodec.displayText("A".repeated(19) + "ß", maximumBytes: 20) == Data(("A".repeated(19) + "s").utf8)
        )
        #expect(
            try K1GCodec.displayText("A".repeated(18) + "e\u{0301}B", maximumBytes: 20)
                == Data(("A".repeated(18) + "eB").utf8)
        )
    }

    @Test("Unsupported supplementary scalar maps to one question mark")
    func unsupportedScalar() throws {
        #expect(
            try K1GCodec.displayText("A😀B", maximumBytes: 20) == Data("A?B".utf8)
        )
        #expect(
            try K1GCodec.displayText("A".repeated(19) + "😀", maximumBytes: 20) == Data(("A".repeated(19) + "?").utf8)
        )
    }

    @Test("ASCII fast path preserves controls and exact limits")
    func asciiFastPath() throws {
        let source = "A\0B\tC"
        #expect(try K1GCodec.displayText(source, maximumBytes: 20) == Data(source.utf8))
        #expect(
            try K1GCodec.displayText("R".repeated(61) + "Ж", maximumBytes: 60) == Data(repeating: 0x52, count: 60)
        )
    }

    @Test("Wire fields apply 60 and 20 byte limits after conversion")
    func wireFieldLimits() throws {
        let caller = try K1GCodec.encode(.callNotify("A".repeated(19) + "ß"))
        #expect(caller.dropFirst(21) == Data(("A".repeated(19) + "s\0").utf8))

        let media = try K1GCodec.encode(
            .nowPlaying(
                title: "é".repeated(21),
                album: "ñ".repeated(21),
                artist: "Å".repeated(21)
            ))
        #expect(
            media.dropFirst(21)
                == Data(
                    ("e".repeated(20) + "\0" + "n".repeated(20) + "\0" + "A".repeated(20)).utf8
                )
        )

        let route = try K1GCodec.encode(.routeCard(K1GRouteCard(title: "é".repeated(61))))
        #expect(route[19] == 0 && route[20] == 61)
        #expect(route[21..<81] == Data(repeating: 0x65, count: 60))
        #expect(route[81] == 0)
    }

    @Test("ASCII field boundaries are measured independently", arguments: [19, 20, 21])
    func asciiBoundaries(length: Int) throws {
        let expectedSize = min(length, 20)
        let media = try K1GCodec.encode(
            .nowPlaying(
                title: "T".repeated(length),
                album: "L".repeated(length),
                artist: "R".repeated(length)
            ))
        let expectedMedia =
            "T".repeated(expectedSize) + "\0" + "L".repeated(expectedSize) + "\0" + "R".repeated(expectedSize)
        #expect(media.dropFirst(21) == Data(expectedMedia.utf8))

        let caller = try K1GCodec.encode(.callNotify("N".repeated(length)))
        #expect(caller.dropFirst(21) == Data(("N".repeated(expectedSize) + "\0").utf8))
    }

    @Test("Route title boundaries remain 59, 60, and 60 bytes", arguments: [59, 60, 61])
    func routeBoundaries(length: Int) throws {
        let expectedSize = min(length, 60)
        let route = try K1GCodec.encode(.routeCard(K1GRouteCard(title: "R".repeated(length))))
        #expect(Int(route[19]) << 8 | Int(route[20]) == expectedSize + 1)
        #expect(route[21..<(21 + expectedSize)] == Data(repeating: 0x52, count: expectedSize))
        #expect(route[21 + expectedSize] == 0)
    }

    @Test("4096 UTF-16 unit guard does not split a surrogate pair")
    func inputGuard() throws {
        let source = "A".repeated(4_095) + "😀" + "B"
        let result = try K1GCodec.displayText(source, maximumBytes: 5_000)
        #expect(result == Data(repeating: 0x41, count: 4_095))
        #expect(
            try K1GCodec.displayText("Z".repeated(5_000), maximumBytes: 5_000) == Data(repeating: 0x5A, count: 4_096)
        )
    }

    @Test("Right context is retained before output truncation")
    func rightContext() throws {
        let caller = try K1GCodec.encode(.callNotify("A".repeated(18) + " Ёлкин"))
        #expect(caller.dropFirst(21) == Data(("A".repeated(18) + " Y\0").utf8))
    }
}

private extension String {
    func repeated(_ count: Int) -> String {
        String(repeating: self, count: count)
    }
}
