import Foundation

struct RTPPacketizer: Sendable {
    static let maximumPayloadSize = 1_380
    static let payloadType: UInt8 = 96

    private(set) var sequenceNumber: UInt16
    let timestampBase: UInt32
    let ssrc: UInt32

    init(
        sequenceNumber: UInt16 = .random(in: .min ... .max),
        timestampBase: UInt32 = .random(in: .min ... .max),
        ssrc: UInt32 = .random(in: .min ... .max)
    ) {
        self.sequenceNumber = sequenceNumber
        self.timestampBase = timestampBase
        self.ssrc = ssrc
    }

    mutating func packets(for nals: [ProcessedNAL], presentationTime: Duration) -> [Data] {
        let timestamp = timestamp(for: presentationTime)
        var packets: [Data] = []
        packets.reserveCapacity(nals.count)

        for nal in nals where !nal.data.isEmpty {
            if nal.data.count <= Self.maximumPayloadSize {
                packets.append(makeSingleNALPacket(nal.data, marker: nal.endOfAccessUnit, timestamp: timestamp))
            } else {
                appendFUA(
                    nal.data,
                    endOfAccessUnit: nal.endOfAccessUnit,
                    timestamp: timestamp,
                    to: &packets
                )
            }
        }
        return packets
    }

    private func timestamp(for presentationTime: Duration) -> UInt32 {
        let components = presentationTime.components
        let fractionalMilliseconds = components.attoseconds / 1_000_000_000_000_000
        let milliseconds =
            UInt32(truncatingIfNeeded: components.seconds) &* 1_000
            &+ UInt32(truncatingIfNeeded: fractionalMilliseconds)
        return timestampBase &+ (milliseconds &* 90)
    }

    private mutating func appendFUA(
        _ nal: Data,
        endOfAccessUnit: Bool,
        timestamp: UInt32,
        to packets: inout [Data]
    ) {
        guard let firstByte = nal.first else { return }

        let nalType = firstByte & 0x1F
        let fuIndicator = (firstByte & 0xE0) | 28
        var offset = 1
        var isFirst = true

        while offset < nal.count {
            let chunkLength = min(Self.maximumPayloadSize - 2, nal.count - offset)
            let isLast = offset + chunkLength == nal.count
            let fuHeader =
                (isFirst ? 0x80 : 0)
                | (isLast ? 0x40 : 0)
                | nalType
            let payloadSize = 2 + chunkLength
            let packetSequence = takeSequenceNumber()
            var packet = Data(count: 12 + payloadSize)

            packet.withUnsafeMutableBytes { packetBuffer in
                let destination = packetBuffer.bindMemory(to: UInt8.self)
                guard let destinationBase = destination.baseAddress else { return }
                writeHeader(
                    to: destination,
                    marker: isLast && endOfAccessUnit,
                    timestamp: timestamp,
                    sequenceNumber: packetSequence
                )
                destination[12] = fuIndicator
                destination[13] = fuHeader
                nal.withUnsafeBytes { nalBuffer in
                    guard let source = nalBuffer.baseAddress else { return }
                    UnsafeMutableRawPointer(destinationBase.advanced(by: 14))
                        .copyMemory(from: source.advanced(by: offset), byteCount: chunkLength)
                }
            }

            packets.append(packet)
            offset += chunkLength
            isFirst = false
        }
    }

    private mutating func makeSingleNALPacket(
        _ nal: Data,
        marker: Bool,
        timestamp: UInt32
    ) -> Data {
        let packetSequence = takeSequenceNumber()
        var packet = Data(count: 12 + nal.count)
        packet.withUnsafeMutableBytes { packetBuffer in
            let destination = packetBuffer.bindMemory(to: UInt8.self)
            guard let destinationBase = destination.baseAddress else { return }
            writeHeader(
                to: destination,
                marker: marker,
                timestamp: timestamp,
                sequenceNumber: packetSequence
            )
            nal.withUnsafeBytes { nalBuffer in
                guard let source = nalBuffer.baseAddress else { return }
                UnsafeMutableRawPointer(destinationBase.advanced(by: 12))
                    .copyMemory(from: source, byteCount: nal.count)
            }
        }
        return packet
    }

    private mutating func takeSequenceNumber() -> UInt16 {
        defer { sequenceNumber &+= 1 }
        return sequenceNumber
    }

    private func writeHeader(
        to destination: UnsafeMutableBufferPointer<UInt8>,
        marker: Bool,
        timestamp: UInt32,
        sequenceNumber: UInt16
    ) {
        destination[0] = 0x80
        destination[1] = (marker ? 0x80 : 0) | Self.payloadType
        destination[2] = UInt8(truncatingIfNeeded: sequenceNumber >> 8)
        destination[3] = UInt8(truncatingIfNeeded: sequenceNumber)
        destination[4] = UInt8(truncatingIfNeeded: timestamp >> 24)
        destination[5] = UInt8(truncatingIfNeeded: timestamp >> 16)
        destination[6] = UInt8(truncatingIfNeeded: timestamp >> 8)
        destination[7] = UInt8(truncatingIfNeeded: timestamp)
        destination[8] = UInt8(truncatingIfNeeded: ssrc >> 24)
        destination[9] = UInt8(truncatingIfNeeded: ssrc >> 16)
        destination[10] = UInt8(truncatingIfNeeded: ssrc >> 8)
        destination[11] = UInt8(truncatingIfNeeded: ssrc)
    }
}
