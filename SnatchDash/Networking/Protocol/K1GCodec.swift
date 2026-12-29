import Foundation

enum K1GCodecError: Error, Sendable, Equatable {
    case invalidAuthCiphertextLength(Int)
    case transliterationUnavailable(String)
}

enum K1GCodec {
    private static let maximumDisplayInputUTF16Units = 4_096
    private static let maximumRouteTitleBytes = 60
    private static let maximumMediaFieldBytes = 20
    private static let maximumHostnameBytes = 200

    static func encode(_ command: K1GCommand) throws -> Data {
        switch command {
        case .authRequest:
            return try packet(tlv(0x08, 0x04, 0x01))

        case let .authSendKey(ciphertext):
            guard ciphertext.count == 128 else {
                throw K1GCodecError.invalidAuthCiphertextLength(ciphertext.count)
            }
            return try packet(K1GTLV(type: 0x08, subtype: 0x00, value: ciphertext))

        case let .timeSync(hour, minute, second):
            return try packet(tlv(0x06, 0x06, byte(hour), byte(minute), byte(second)))

        case let .hostnameAnnounce(hostname):
            var value = Data(hostname.utf8.prefix(maximumHostnameBytes))
            value.append(0)
            return try K1GPacket.build(
                [K1GTLV(type: 0x06, subtype: 0x0B, value: value)],
                sequence: 0x01
            )

        case .navContext, .emptyLists, .navStart, .navPlaceholder,
            .projectionFrame, .projectionOn, .projectionStop, .projectionOff:
            return try encodeProjection(command)

        case let .decoderOpenedAck(keyFrame):
            return try packet(tlv(0x06, keyFrame ? 0x11 : 0x12, 0x55))
        case let .buttonAck(code):
            return try packet(tlv(0x06, 0x80, code))
        case let .zoomLimit(state):
            return try packet(tlv(0x06, 0x0C, state.rawValue))

        case let .heartbeat(tempC, musicVolume, callVolume):
            return try K1GPacket.build(
                [
                    tlv(0x06, 0x08, 0x05),
                    tlv(0x06, 0x10, byte(tempC + 40)),
                    tlv(0x06, 0x03, 0x55),
                    tlv(0x06, 0x04, 0xA2),
                    tlv(0x06, 0x0F, 0xAA),
                    tlv(0x06, 0x01, 0x01),
                    tlv(0x05, 0x4C, musicVolume),
                    tlv(0x05, 0x2D, 0x00, 0x00),
                    tlv(0x05, 0x1B, callVolume),
                    tlv(0x05, 0x21, 0x32),
                    tlv(0x05, 0x4D, 0x32),
                ],
                // This captured frame declares eleven for eleven TLVs, unlike normal packets.
                segmentCount: 11
            )

        case let .routeCard(card):
            return try encodeRouteCard(card)
        case let .activeNav(nav):
            return try packet([
                tlv(0x05, 0x02, nav.maneuver),
                K1GTLV(type: 0x05, subtype: 0x04, value: u16(nav.primaryDistance)),
                tlv(0x05, 0x06, nav.primaryUnit),
                K1GTLV(type: 0x05, subtype: 0x09, value: u16(nav.totalDistance)),
                tlv(0x05, 0x46, nav.totalUnit),
                tlv(0x05, 0x0A, 0x55),
                tlv(0x06, 0x05, nav.projectionOn ? 0x55 : 0xAA),
                tlv(0x06, 0x0D, 0xAA),
            ])

        #if DEBUG && os(iOS)
            case .guidanceClearProbe:
                return try packet(tlv(0x05, 0x01, 0x00))
        #endif

        case .nowPlaying, .mediaActive, .mediaPlayback, .albumArtMarker, .albumArtChunk, .callNotify, .callClear:
            return try encodeMedia(command)

        case let .capturedBurstStep(tlvs, sequence, segmentCount):
            return try K1GPacket.build(tlvs, segmentCount: segmentCount, sequence: sequence)
        }
    }

    private static func encodeProjection(_ command: K1GCommand) throws -> Data {
        switch command {
        case .navContext:
            return try packet(tlv(0x05, 0x2E, 0x1E))
        case .emptyLists:
            return try packet((0x2F...0x33).map { tlv(0x05, UInt8($0), 0x00) })
        case .navStart:
            return try packet(tlv(0x06, 0x80, 0x0B))
        case .navPlaceholder:
            return try packet(tlv(0x06, 0x0A, 0x00, 0x00))
        case .projectionFrame:
            return try packet(tlv(0x05, 0x56, 0x55))
        case .projectionOn:
            return try packet(tlv(0x06, 0x05, 0x55))
        case .projectionStop:
            return try packet(tlv(0x05, 0x56, 0xAA))
        case .projectionOff:
            return try packet(tlv(0x06, 0x05, 0xAA))
        default:
            preconditionFailure("Only projection commands are routed to encodeProjection")
        }
    }

    private static func encodeMedia(_ command: K1GCommand) throws -> Data {
        switch command {
        case let .nowPlaying(title, album, artist):
            let fields = try [title, album, artist].map {
                try displayText($0, maximumBytes: maximumMediaFieldBytes)
            }
            var value = Data(capacity: fields.reduce(2) { $0 + $1.count })
            value.append(fields[0])
            value.append(0)
            value.append(fields[1])
            value.append(0)
            value.append(fields[2])
            return try packet(K1GTLV(type: 0x05, subtype: 0x0D, value: value))
        case let .mediaActive(active):
            return try packet(tlv(0x05, 0x17, active ? 0x55 : 0xAA))
        case let .mediaPlayback(playing):
            return try packet(tlv(0x05, 0x19, playing ? 0x55 : 0xAA))
        case let .albumArtMarker(present):
            return try packet(tlv(0x05, 0x58, present ? 0x55 : 0xAA))
        case let .albumArtChunk(value):
            return try packet(K1GTLV(type: 0x05, subtype: 0x40, value: value))
        case let .callNotify(callerName):
            var value = try displayText(callerName, maximumBytes: maximumMediaFieldBytes)
            value.append(0)
            return try packet(K1GTLV(type: 0x05, subtype: 0x22, value: value))
        case .callClear:
            return try packet(tlv(0x05, 0x22, 0x00))
        default:
            preconditionFailure("Only media commands are routed to encodeMedia")
        }
    }

    static func decodeIncoming(_ datagram: Data) throws -> [K1GMessage] {
        try K1GPacket.parseIncoming(datagram).map(classify)
    }

    static func displayText(_ value: String, maximumBytes: Int) throws -> Data {
        guard maximumBytes > 0 else { return Data() }

        let asciiLimit = min(maximumBytes, maximumDisplayInputUTF16Units)
        let probe = value.utf8.prefix(asciiLimit + 1)
        let prefix = probe.prefix(asciiLimit)
        if prefix.allSatisfy({ $0 <= 0x7F }) && (prefix.count == asciiLimit || probe.count == prefix.count) {
            return Data(prefix)
        }

        let source = boundedUTF16Prefix(value)
        var transformed = source.precomposedStringWithCanonicalMapping
        for identifier in ["Russian-Latin/BGN", "Any-Latin", "Latin-ASCII"] {
            guard
                let next = transformed.applyingTransform(
                    StringTransform(rawValue: identifier),
                    reverse: false
                )
            else {
                throw K1GCodecError.transliterationUnavailable(identifier)
            }
            transformed = next
        }

        var result = Data(capacity: maximumBytes)
        for scalar in transformed.unicodeScalars {
            guard result.count < maximumBytes else { break }
            result.append(scalar.value <= 0x7F ? UInt8(scalar.value) : 0x3F)
        }
        return result
    }

    private static func encodeRouteCard(_ card: K1GRouteCard) throws -> Data {
        var title = try displayText(card.title, maximumBytes: maximumRouteTitleBytes)
        title.append(0)
        let eta =
            card.etaHHMM.flatMap { value -> Data? in
                let encoded = lossyASCII(value)
                return encoded.count == 4 ? encoded : nil
            } ?? Data("0303".utf8)

        return try packet([
            K1GTLV(type: 0x05, subtype: 0x01, value: title),
            tlv(0x05, 0x02, card.maneuver ?? 0x3C),
            tlv(0x05, 0x03, 0x34),
            tlv(0x05, 0x05, 0x00, 0x00),
            tlv(0x05, 0x06, card.primaryUnit ?? 0x30),
            tlv(0x05, 0x07, 0x30),
            K1GTLV(type: 0x05, subtype: 0x08, value: eta),
            tlv(0x05, 0x54, 0x30),
            K1GTLV(type: 0x05, subtype: 0x09, value: u16(card.totalDistance ?? 0)),
            tlv(0x05, 0x46, card.totalUnit ?? 0x10),
            tlv(0x05, 0x0A, 0x55),
            tlv(0x05, 0x0C, 0x04),
            K1GTLV(type: 0x05, subtype: 0x0B, value: Data("001000".utf8)),
            tlv(0x05, 0x55, 0x20),
            tlv(0x06, 0x05, card.projectionOn ? 0x55 : 0xAA),
            tlv(0x06, 0x0D, 0xAA),
        ])
    }

    private static func boundedUTF16Prefix(_ value: String) -> String {
        let probe = Array(value.utf16.prefix(maximumDisplayInputUTF16Units + 1))
        var length = min(probe.count, maximumDisplayInputUTF16Units)
        if probe.count > maximumDisplayInputUTF16Units,
            length > 0,
            isLeadSurrogate(probe[length - 1]),
            isTrailSurrogate(probe[length])
        {
            length -= 1
        }
        return String(decoding: probe.prefix(length), as: UTF16.self)
    }

    private static func isLeadSurrogate(_ unit: UInt16) -> Bool {
        (0xD800...0xDBFF).contains(unit)
    }

    private static func isTrailSurrogate(_ unit: UInt16) -> Bool {
        (0xDC00...0xDFFF).contains(unit)
    }

    private static func classify(_ tlv: K1GTLV) -> K1GMessage {
        switch (tlv.type, tlv.subtype) {
        case (0x07, 0x00):
            return .authModulus(tlv.value)
        case (0x07, 0x03):
            return .authExponent(tlv.value)
        case (0x07, 0x01):
            return .authResult(accepted: tlv.value.first == 0x01)
        case (0x09, 0x06) where tlv.value.first == 0x55:
            return .decoderOpened(keyFrame: true)
        case (0x09, 0x04) where tlv.value.first == 0x55:
            return .decoderOpened(keyFrame: false)
        case (0x09, 0x00) where !tlv.value.isEmpty:
            return .button(code: tlv.value.last!, raw: tlv.value)
        case (0x0F, _):
            return .identity(subtype: tlv.subtype, cipher: tlv.value)
        case (0x0C, _):
            return .telemetry(subtype: tlv.subtype, value: tlv.value)
        default:
            return .unknown(tlv)
        }
    }

    private static func packet(_ tlv: K1GTLV) throws -> Data {
        try K1GPacket.build([tlv])
    }

    private static func packet(_ tlvs: [K1GTLV]) throws -> Data {
        try K1GPacket.build(tlvs)
    }

    private static func tlv(_ type: UInt8, _ subtype: UInt8, _ values: UInt8...) -> K1GTLV {
        K1GTLV(type: type, subtype: subtype, value: Data(values))
    }
    private static func lossyASCII(_ value: String) -> Data {
        var data = Data(capacity: 5)
        for scalar in value.unicodeScalars {
            guard data.count < 5 else { break }
            data.append(scalar.value <= 0x7F ? UInt8(scalar.value) : 0x3F)
        }
        return data
    }

    private static func u16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    private static func byte(_ value: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: value)
    }
}
