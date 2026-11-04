import Foundation

enum K1GPacketError: Error, Sendable, Equatable {
    case packetTooShort(actual: Int, minimum: Int)
    case packetTooLarge(actual: Int, maximum: Int)
    case invalidOuterLength(declared: Int, actual: Int)
    case invalidSegmentCount(declared: Int, decoded: Int)
    case truncatedTLVHeader(offset: Int)
    case truncatedTLVValue(offset: Int, declared: Int, available: Int)
    case trailingBytes(Int)
    case outgoingPacketTooLarge(Int)
    case invalidOutgoingPacket
}

enum K1GPacket {
    static let maximumIncomingSize = 2_048
    static let outgoingTLVOffset = 17
    static let incomingTLVOffset = 8

    private static let fixedHeader: [UInt8] = [
        0x00, 0x00, 0x00, 0x00,
        0x02, 0x01, 0x00, 0x05,
        0x4B, 0x31, 0x47, 0x20,
    ]

    static func build(
        _ tlvs: [K1GTLV],
        segmentCount: UInt16? = nil,
        sequence: UInt8 = 0
    ) throws -> Data {
        let payloadSize = tlvs.reduce(into: 0) { $0 += 4 + $1.value.count }
        let totalSize = outgoingTLVOffset + payloadSize
        guard totalSize <= Int(UInt16.max) else {
            throw K1GPacketError.outgoingPacketTooLarge(totalSize)
        }

        var packet = Data(capacity: totalSize)
        packet.appendUInt16BE(UInt16(totalSize))
        packet.appendUInt16BE(segmentCount ?? UInt16(1 + tlvs.count))
        packet.append(contentsOf: fixedHeader)
        packet.append(sequence)
        for tlv in tlvs {
            guard tlv.value.count <= Int(UInt16.max) else {
                throw K1GPacketError.outgoingPacketTooLarge(totalSize)
            }
            packet.append(tlv.type)
            packet.append(tlv.subtype)
            packet.appendUInt16BE(UInt16(tlv.value.count))
            packet.append(tlv.value)
        }
        return packet
    }

    static func patchSequence(_ packet: Data, sequence: UInt8) throws -> Data {
        guard packet.count >= outgoingTLVOffset,
            packet.byte(atOffset: 12) == 0x4B,
            packet.byte(atOffset: 13) == 0x31,
            packet.byte(atOffset: 14) == 0x47,
            packet.byte(atOffset: 15) == 0x20,
            packet.count <= Int(UInt16.max)
        else {
            throw K1GPacketError.invalidOutgoingPacket
        }
        var patched = packet
        patched[patched.index(patched.startIndex, offsetBy: 0)] = UInt8((patched.count >> 8) & 0xFF)
        patched[patched.index(patched.startIndex, offsetBy: 1)] = UInt8(patched.count & 0xFF)
        patched[patched.index(patched.startIndex, offsetBy: 16)] = sequence
        return patched
    }

    static func parseIncoming(_ data: Data) throws -> [K1GTLV] {
        guard data.count <= maximumIncomingSize else {
            throw K1GPacketError.packetTooLarge(actual: data.count, maximum: maximumIncomingSize)
        }
        guard data.count >= incomingTLVOffset else {
            throw K1GPacketError.packetTooShort(actual: data.count, minimum: incomingTLVOffset)
        }

        let declaredLength = Int(data.uint16BE(atOffset: 0))
        guard declaredLength == data.count else {
            throw K1GPacketError.invalidOuterLength(declared: declaredLength, actual: data.count)
        }
        let declaredSegments = Int(data.uint16BE(atOffset: 2))
        let maximumPossibleSegments = (data.count - incomingTLVOffset) / 4
        guard declaredSegments <= maximumPossibleSegments else {
            throw K1GPacketError.invalidSegmentCount(declared: declaredSegments, decoded: 0)
        }
        var result = [K1GTLV]()
        result.reserveCapacity(min(declaredSegments, maximumPossibleSegments))
        var offset = incomingTLVOffset

        for decoded in 0..<declaredSegments {
            guard offset <= data.count - 4 else {
                if offset == data.count {
                    throw K1GPacketError.invalidSegmentCount(declared: declaredSegments, decoded: decoded)
                }
                throw K1GPacketError.truncatedTLVHeader(offset: offset)
            }
            let type = data.byte(atOffset: offset)
            let subtype = data.byte(atOffset: offset + 1)
            let length = Int(data.uint16BE(atOffset: offset + 2))
            offset += 4
            let available = data.count - offset
            guard length <= available else {
                throw K1GPacketError.truncatedTLVValue(
                    offset: offset,
                    declared: length,
                    available: available
                )
            }
            let valueStart = data.index(data.startIndex, offsetBy: offset)
            let valueEnd = data.index(valueStart, offsetBy: length)
            let value = data.subdata(in: valueStart..<valueEnd)
            result.append(K1GTLV(type: type, subtype: subtype, value: value))
            offset += length
        }

        guard offset == data.count else {
            throw K1GPacketError.trailingBytes(data.count - offset)
        }
        return result
    }
}

extension Data {
    fileprivate mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    fileprivate func byte(atOffset offset: Int) -> UInt8 {
        self[index(startIndex, offsetBy: offset)]
    }

    fileprivate func uint16BE(atOffset offset: Int) -> UInt16 {
        (UInt16(byte(atOffset: offset)) << 8) | UInt16(byte(atOffset: offset + 1))
    }
}
