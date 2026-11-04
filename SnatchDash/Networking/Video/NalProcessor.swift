import Foundation

struct ProcessedNAL: Sendable, Equatable {
    let data: Data
    let endOfAccessUnit: Bool
}

/// Converts one Annex-B access unit into the dash-specific sequence of raw NAL payloads.
struct NalProcessor: Sendable {
    private static let startCode = Data([0, 0, 0, 1])

    private var sps: Data?
    private var pps: Data?

    mutating func updateCodecConfiguration(_ annexB: Data) {
        for range in annexBNALRanges(annexB) where !range.isEmpty {
            switch annexB[range.lowerBound] & 0x1F {
            case 7:
                sps = normalizedSPS(annexB.subdata(in: range))
            case 8:
                pps = annexB.subdata(in: range)
            default:
                continue
            }
        }
    }

    mutating func process(_ annexB: Data) -> [ProcessedNAL] {
        var output: [ProcessedNAL] = []
        output.reserveCapacity(4)

        for range in annexBNALRanges(annexB) where !range.isEmpty {
            let type = annexB[range.lowerBound] & 0x1F
            switch type {
            case 7:
                sps = normalizedSPS(annexB.subdata(in: range))
            case 8:
                pps = annexB.subdata(in: range)
            case 5:
                appendIDR(annexB.subdata(in: range), to: &output)
            case 6, 9:
                continue
            case 1...4, 10...12:
                output.append(
                    ProcessedNAL(data: annexB.subdata(in: range), endOfAccessUnit: false)
                )
            default:
                continue
            }
        }

        if let lastIndex = output.indices.last {
            output[lastIndex] = ProcessedNAL(data: output[lastIndex].data, endOfAccessUnit: true)
        }
        return output
    }

    private mutating func appendIDR(_ idr: Data, to output: inout [ProcessedNAL]) {
        guard let sps, let pps else {
            output.append(ProcessedNAL(data: idr, endOfAccessUnit: false))
            return
        }

        let bundledSize = sps.count + Self.startCode.count + pps.count + Self.startCode.count + idr.count
        guard bundledSize <= RTPPacketizer.maximumPayloadSize else {
            output.append(ProcessedNAL(data: sps, endOfAccessUnit: false))
            output.append(ProcessedNAL(data: pps, endOfAccessUnit: false))
            output.append(ProcessedNAL(data: idr, endOfAccessUnit: false))
            return
        }

        var bundle = Data(capacity: bundledSize)
        bundle.append(sps)
        bundle.append(Self.startCode)
        bundle.append(pps)
        bundle.append(Self.startCode)
        bundle.append(idr)
        output.append(ProcessedNAL(data: bundle, endOfAccessUnit: false))
    }

    /// Preserves the narrowly scoped Android compatibility rewrite: only `67 42 xx 29`.
    private func normalizedSPS(_ input: Data) -> Data {
        guard input.count >= 4,
            (input[input.startIndex] & 0x1F) == 7,
            input[input.startIndex + 1] == 0x42,
            input[input.startIndex + 3] == 0x29
        else {
            return input
        }

        var result = input
        result[result.startIndex + 2] = 0
        return result
    }

    /// Matches Android's handling: bytes before the first 3- or 4-byte start code are ignored.
    private func annexBNALRanges(_ data: Data) -> [Range<Int>] {
        guard !data.isEmpty else { return [] }
        let baseIndex = data.startIndex

        return data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)

            func startCode(at index: Int) -> Int? {
                guard index + 2 < bytes.count, bytes[index] == 0, bytes[index + 1] == 0 else {
                    return nil
                }
                if index + 3 < bytes.count, bytes[index + 2] == 0, bytes[index + 3] == 1 {
                    return 4
                }
                return bytes[index + 2] == 1 ? 3 : nil
            }

            var ranges: [Range<Int>] = []
            ranges.reserveCapacity(4)
            var nalStart: Int?
            var index = 0

            while index < bytes.count {
                guard let codeLength = startCode(at: index) else {
                    index += 1
                    continue
                }
                if let nalStart {
                    ranges.append((baseIndex + nalStart)..<(baseIndex + index))
                }
                nalStart = index + codeLength
                index += codeLength
            }

            if let nalStart, nalStart < bytes.count {
                ranges.append((baseIndex + nalStart)..<(baseIndex + bytes.count))
            }

            return ranges
        }
    }
}
