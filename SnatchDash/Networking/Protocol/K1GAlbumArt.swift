import Foundation

enum K1GAlbumArtError: Error, Sendable, Equatable {
    case emptyImage
    case imageTooLarge(actual: Int)
}

enum K1GAlbumArt {
    static func frames(for jpeg: Data) throws -> [K1GCommand] {
        guard !jpeg.isEmpty else { throw K1GAlbumArtError.emptyImage }
        guard jpeg.count <= Int(UInt16.max) else {
            throw K1GAlbumArtError.imageTooLarge(actual: jpeg.count)
        }

        let chunkCount = max(2, (jpeg.count + 999) / 1_000)
        var commands = [K1GCommand]()
        commands.reserveCapacity(chunkCount)

        let firstSize = min(jpeg.count, 1_000)
        var first = Data(capacity: firstSize + 3)
        first.append(0)
        first.append(UInt8(jpeg.count >> 8))
        first.append(UInt8(jpeg.count & 0xFF))
        first.append(contentsOf: jpeg.prefix(firstSize))
        commands.append(.albumArtChunk(first))

        if jpeg.count <= 1_000 {
            commands.append(.albumArtChunk(Data([0xFF])))
            return commands
        }

        var offset = firstSize
        var index: UInt8 = 1
        while offset < jpeg.count {
            let size = min(1_000, jpeg.count - offset)
            let isFinal = offset + size == jpeg.count
            var value = Data(capacity: size + 1)
            value.append(isFinal ? 0xFF : index)
            let start = jpeg.index(jpeg.startIndex, offsetBy: offset)
            let end = jpeg.index(start, offsetBy: size)
            value.append(contentsOf: jpeg[start..<end])
            commands.append(.albumArtChunk(value))
            offset += size
            index &+= 1
        }
        return commands
    }
}
