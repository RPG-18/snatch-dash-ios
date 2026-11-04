import Foundation
import Testing
@testable import SnatchDash

@Suite("K1G album artwork framing")
struct K1GAlbumArtTests {
    @Test("Image boundary sizes preserve every byte", arguments: [1, 1_000, 1_001, 2_000, 2_001, 65_535])
    func framesRoundTrip(size: Int) throws {
        let image = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ $0 / 251) })
        let commands = try K1GAlbumArt.frames(for: image)
        #expect(commands.count >= 2)

        var reconstructed = Data()
        for (index, command) in commands.enumerated() {
            guard case let .albumArtChunk(value) = command else {
                Issue.record("Unexpected artwork command")
                return
            }
            if index == 0 {
                #expect(value[0] == 0)
                #expect(Int(value[1]) << 8 | Int(value[2]) == size)
                reconstructed.append(value.dropFirst(3))
            } else {
                if index == commands.count - 1 {
                    #expect(value[0] == 0xFF)
                } else {
                    #expect(value[0] == UInt8(index))
                }
                reconstructed.append(value.dropFirst())
            }
        }
        #expect(reconstructed == image)
    }

    @Test("Short image has the required empty FF terminator")
    func shortTerminator() throws {
        let commands = try K1GAlbumArt.frames(for: Data([0x12]))
        #expect(
            commands == [
                .albumArtChunk(Data([0x00, 0x00, 0x01, 0x12])),
                .albumArtChunk(Data([0xFF])),
            ])
    }

    @Test("Invalid image lengths are rejected")
    func invalidLengths() {
        #expect(throws: K1GAlbumArtError.emptyImage) {
            try K1GAlbumArt.frames(for: Data())
        }
        #expect(throws: K1GAlbumArtError.imageTooLarge(actual: 65_536)) {
            try K1GAlbumArt.frames(for: Data(count: 65_536))
        }
    }
}
