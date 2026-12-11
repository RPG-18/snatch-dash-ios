#if DEBUG
    import CoreGraphics
    import CoreText
    import CoreVideo
    import CryptoKit
    import Foundation
    import ImageIO
    import UniformTypeIdentifiers
    import os

    private func acceptanceBitmapInfo(_ alpha: CGImageAlphaInfo) -> UInt32 {
        CGBitmapInfo.byteOrder32Little.rawValue | alpha.rawValue
    }

    private func acceptanceText(_ text: String, size: CGFloat) -> CTLine {
        CTLineCreateWithAttributedString(
            NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(rawValue: kCTFontAttributeName as String):
                        CTFontCreateWithName("Menlo-Bold" as CFString, size, nil),
                    NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String):
                        CGColor(gray: 1, alpha: 1),
                ]
            ) as CFAttributedString
        )
    }

    enum AcceptanceCover: Sendable, Equatable {
        case a, b

        private static let artworkA = Result { try Self.a.render() }
        private static let artworkB = Result { try Self.b.render() }

        func media() throws -> K1GMediaSnapshot {
            try (self == .a ? Self.artworkA : Self.artworkB).get()
        }

        private func render() throws -> K1GMediaSnapshot {
            let side = 160
            guard
                let context = CGContext(
                    data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: acceptanceBitmapInfo(.noneSkipFirst)
                )
            else { throw AcceptanceStimulusError.artwork }
            if self == .a {
                context.setFillColor(red: 0.62, green: 0.02, blue: 0.06, alpha: 1)
            } else {
                context.setFillColor(red: 0.02, green: 0.18, blue: 0.68, alpha: 1)
            }
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let letter = self == .a ? "A" : "B"
            let line = acceptanceText(letter, size: 130)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            context.textPosition = CGPoint(x: CGFloat(side) / 2 - bounds.midX, y: CGFloat(side) / 2 - bounds.midY)
            CTLineDraw(line, context)
            let data = NSMutableData()
            guard let image = context.makeImage(),
                let jpeg = CGImageDestinationCreateWithData(
                    data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw AcceptanceStimulusError.artwork }
            CGImageDestinationAddImage(jpeg, image, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
            guard CGImageDestinationFinalize(jpeg), (1...Int(UInt16.max)).contains(data.length) else {
                throw AcceptanceStimulusError.artwork
            }
            return K1GMediaSnapshot(
                title: "Обложка \(letter)", album: "", artist: "", playback: .playing, artworkJPEG: data as Data)
        }
    }

    final class AcceptanceLiveSource: Sendable {
        enum Scene: String, Sendable, CaseIterable {
            case simple, stripes, detailed
        }

        private struct Settings: Sendable {
            var scene: Scene = .simple
            var isMoving = false
            var streamLabel = ""
            var frameNumber = 0
        }

        private let id = UUID()
        // draw runs on the codec queue; each draw copies settings once, then renders without the lock.
        private let settings = OSAllocatedUnfairLock(initialState: Settings())

        var source: DashFrameSource {
            DashFrameSource(id: id, speed: { self.settings.withLock { $0.isMoving ? 2 : 0 } }, draw: draw)
        }

        func setScene(_ scene: Scene) { settings.withLock { $0.scene = scene } }
        func setMoving(_ moving: Bool) { settings.withLock { $0.isMoving = moving } }

        func bind(streamID: UUID) {
            let label = String(streamID.uuidString.prefix(8))
            settings.withLock {
                $0.streamLabel = label
                $0.frameNumber = 0
            }
        }

        private func draw(_ buffer: CVPixelBuffer, _: Duration) throws -> Bool {
            let settings = settings.withLock {
                $0.frameNumber += 1
                return $0
            }
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
                throw AcceptanceStimulusError.liveFrame
            }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
            guard let base = CVPixelBufferGetBaseAddress(buffer),
                let context = CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: acceptanceBitmapInfo(.premultipliedFirst)
                )
            else { throw AcceptanceStimulusError.liveFrame }

            switch settings.scene {
            case .simple:
                context.setFillColor(red: 0.12, green: 0.39, blue: 0.27, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            case .stripes:
                for x in stride(from: -48 + settings.frameNumber % 12 * 4, to: width, by: 24) {
                    let bright: CGFloat = ((x + 48) / 24).isMultiple(of: 2) ? 0.92 : 0.16
                    context.setFillColor(red: bright, green: 0.32, blue: 1 - bright, alpha: 1)
                    context.fill(CGRect(x: x, y: 0, width: 24, height: height))
                }
            case .detailed:
                let phase = UInt32(truncatingIfNeeded: settings.frameNumber)
                for y in 0..<height {
                    let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt32.self)
                    let y = UInt32(y)
                    for x in 0..<width {
                        let column = UInt32(x)
                        let mix = (column &* 0x9E37) ^ (y &* 0x7F4B) ^ (phase &* 0x549D)
                        let noise = mix &* 0x45D9F3B
                        let color = (noise ^ (noise >> 13)) & 0x00FF_FFFF
                        row[x] = 0xFF00_0000 | color
                    }
                }
            }

            context.setFillColor(gray: 0.03, alpha: 1)
            context.fill(CGRect(x: 16, y: 52, width: 334, height: 194))
            context.textPosition = CGPoint(x: 28, y: 196)
            CTLineDraw(acceptanceText("LIVE \(settings.streamLabel)", size: 36), context)
            context.textPosition = CGPoint(x: 28, y: 90)
            CTLineDraw(acceptanceText(String(settings.frameNumber), size: 84), context)
            return true
        }
    }

    enum AcceptanceStimulusError: LocalizedError, Equatable {
        case fixtureUnavailable, fixtureChecksum, fixtureStructure, artwork, liveFrame

        var errorDescription: String? {
            switch self {
            case .fixtureUnavailable: "Эталон H.264 отсутствует в сборке или не читается."
            case .fixtureChecksum: "Не совпала контрольная сумма SHA-256 эталона H.264."
            case .fixtureStructure: "Неверная структура кадров эталона H.264."
            case .artwork: "Не удалось создать JPEG для проверки обложки."
            case .liveFrame: "Не удалось нарисовать живой кадр приёмки."
            }
        }
    }

    /// Start codes and payload ranges refer to the original bytes; parsed payloads do not get copied.
    enum AcceptanceAnnexB {
        struct NAL {
            let startCode: Int
            let payload: Range<Int>
            let type: UInt8
        }

        static func units(in data: Data) -> [NAL] {
            data.withUnsafeBytes { bytes in
                var result: [NAL] = []
                var previous: (start: Int, payload: Int)?
                let base = data.startIndex
                var offset = 0
                while offset + 2 < bytes.count {
                    let next: Int
                    if bytes[offset] == 0, bytes[offset + 1] == 0, bytes[offset + 2] == 1 {
                        next = offset + 3
                    } else if offset + 3 < bytes.count, bytes[offset] == 0, bytes[offset + 1] == 0,
                        bytes[offset + 2] == 0, bytes[offset + 3] == 1
                    {
                        next = offset + 4
                    } else {
                        offset += 1
                        continue
                    }
                    if let previous {
                        guard previous.payload < offset else { return [] }
                        result.append(
                            NAL(
                                startCode: base + previous.start, payload: (base + previous.payload)..<(base + offset),
                                type: bytes[previous.payload] & 31))
                    }
                    previous = (offset, next)
                    offset = next
                }
                guard let previous, previous.payload < bytes.count else { return [] }
                result.append(
                    NAL(
                        startCode: base + previous.start, payload: (base + previous.payload)..<data.endIndex,
                        type: bytes[previous.payload] & 31))
                return result
            }
        }
    }

    struct AcceptanceFixture: Sendable {
        private struct Metadata: Decodable {
            struct AccessUnit: Decodable {
                let ptsMilliseconds: Int64
                let byteCount: Int
            }
            let sha256: String
            let accessUnits: [AccessUnit]
        }

        private static let cadence = Duration.milliseconds(250)
        private static let cycleLength = Duration.seconds(1)
        let configuration: Data
        let accessUnits: [EncodedAccessUnit]

        static func load(bundle: Bundle = .main) throws -> Self {
            guard let resource = bundle.url(forResource: "ChangingFrames", withExtension: "h264"),
                let metadata = bundle.url(forResource: "ChangingFrames.fixture", withExtension: "json"),
                let bytes = try? Data(contentsOf: resource), let metadataBytes = try? Data(contentsOf: metadata)
            else { throw AcceptanceStimulusError.fixtureUnavailable }
            return try Self(bytes: bytes, metadata: metadataBytes)
        }

        init(bytes: Data, metadata: Data) throws {
            guard let description = try? JSONDecoder().decode(Metadata.self, from: metadata) else {
                throw AcceptanceStimulusError.fixtureStructure
            }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest == description.sha256 else { throw AcceptanceStimulusError.fixtureChecksum }
            guard description.accessUnits.map(\.ptsMilliseconds) == [0, 250, 500, 750] else {
                throw AcceptanceStimulusError.fixtureStructure
            }
            let nals = AcceptanceAnnexB.units(in: bytes)
            guard nals.first?.startCode == bytes.startIndex else { throw AcceptanceStimulusError.fixtureStructure }
            var offset = bytes.startIndex
            var nalIndex = 0
            var units: [EncodedAccessUnit] = []
            var configuration = Data()
            for (index, unit) in description.accessUnits.enumerated() {
                guard unit.byteCount > 0, unit.byteCount <= bytes.endIndex - offset,
                    nalIndex < nals.count, nals[nalIndex].startCode == offset
                else { throw AcceptanceStimulusError.fixtureStructure }
                let end = offset + unit.byteCount
                let startNAL = nalIndex
                while nalIndex < nals.count, nals[nalIndex].startCode < end {
                    guard nals[nalIndex].payload.upperBound <= end else {
                        throw AcceptanceStimulusError.fixtureStructure
                    }
                    nalIndex += 1
                }
                let parsed = try Self.parsePicture(nals[startNAL..<nalIndex], bytes: bytes, first: index == 0)
                if index == 0 { configuration = parsed.configuration }
                units.append(
                    EncodedAccessUnit(
                        annexB: bytes[offset..<end], presentationTime: .milliseconds(unit.ptsMilliseconds),
                        isKeyFrame: parsed.isKeyFrame))
                offset = end
            }
            guard offset == bytes.endIndex else { throw AcceptanceStimulusError.fixtureStructure }
            self.configuration = configuration
            accessUnits = units
        }

        private static func parsePicture(
            _ nals: ArraySlice<AcceptanceAnnexB.NAL>, bytes: Data, first: Bool
        ) throws -> (configuration: Data, isKeyFrame: Bool) {
            var keyFrame: Bool?
            var configuration = Data()
            var parameterTypes: Set<UInt8> = []
            for nal in nals {
                switch nal.type {
                case 7, 8:
                    guard first, keyFrame == nil, parameterTypes.insert(nal.type).inserted else {
                        throw AcceptanceStimulusError.fixtureStructure
                    }
                    configuration.append(bytes[nal.startCode..<nal.payload.upperBound])
                case 1, 5:
                    // first_mb_in_slice == 0 is Exp-Golomb `1`; subsequent slices must be of the same picture type.
                    let header = nal.payload.lowerBound + 1
                    let isIDR = nal.type == 5
                    guard header < nal.payload.upperBound, (bytes[header] & 0x80 != 0) == (keyFrame == nil),
                        keyFrame == nil || keyFrame == isIDR
                    else { throw AcceptanceStimulusError.fixtureStructure }
                    keyFrame = isIDR
                case 6, 9:
                    guard keyFrame == nil else { throw AcceptanceStimulusError.fixtureStructure }
                default:
                    throw AcceptanceStimulusError.fixtureStructure
                }
            }
            guard let keyFrame, keyFrame == first, !first || parameterTypes == [7, 8] else {
                throw AcceptanceStimulusError.fixtureStructure
            }
            return (configuration, keyFrame)
        }

        /// The session owner cancels and joins this task and closes the old projection before replacing it.
        func play(to destination: DashVideoDestination, timing: DashTiming = .continuous) async throws {
            try Task.checkCancellation()
            try await destination.start()
            try Task.checkCancellation()
            guard await destination.configure(configuration) else { throw DashVideoError.destinationUnavailable }
            let origin = timing.now()
            var cycleStart = origin
            while true {
                for unit in accessUnits {
                    let deadline = cycleStart + unit.presentationTime
                    let remaining = deadline - timing.now()
                    if remaining > .zero { try await timing.sleep(remaining) }
                    try Task.checkCancellation()
                    // A late scheduler never rushes through old P frames. Re-enter at an IDR instead.
                    guard timing.now() - deadline < Self.cadence / 2 else { break }
                    let result = await destination.enqueue(
                        EncodedAccessUnit(
                            annexB: unit.annexB, presentationTime: deadline - origin, isKeyFrame: unit.isKeyFrame))
                    try Task.checkCancellation()
                    switch result {
                    case .accepted: continue
                    case .queueFull: break
                    case .closed, .notProjecting, .notReady: throw DashVideoError.destinationUnavailable
                    }
                    break
                }
                cycleStart = max(cycleStart + Self.cycleLength, timing.now())
            }
        }
    }
#endif
