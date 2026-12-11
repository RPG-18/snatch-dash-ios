import CoreMedia
import Foundation

/// Copies codec-owned output into one immutable access unit before it leaves the encoder queue.
enum AVCOutput {
    struct Frame: Sendable {
        let configuration: Data
        let accessUnit: EncodedAccessUnit
    }

    static func frame(from sample: CMSampleBuffer) throws -> Frame {
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) == 1,
            let format = CMSampleBufferGetFormatDescription(sample),
            CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264,
            let block = CMSampleBufferGetDataBuffer(sample)
        else {
            throw DashVideoError.invalidOutput("missing H.264 sample data")
        }
        let (configuration, lengthSize) = try configuration(from: format)
        let converted = try annexB(block: block, lengthSize: lengthSize)
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard timestamp.isNumeric, timestamp.timescale > 0, timestamp.value >= 0 else {
            throw DashVideoError.invalidOutput("invalid presentation timestamp")
        }
        let seconds = timestamp.value / Int64(timestamp.timescale)
        let remainder = timestamp.value % Int64(timestamp.timescale)
        let nanoseconds = remainder * 1_000_000_000 / Int64(timestamp.timescale)
        return Frame(
            configuration: configuration,
            accessUnit: EncodedAccessUnit(
                annexB: converted.bytes,
                presentationTime: .seconds(seconds) + .nanoseconds(nanoseconds),
                isKeyFrame: converted.containsIDR
            )
        )
    }

    private static func configuration(from format: CMFormatDescription) throws -> (Data, Int) {
        var count = 0
        var lengthSize: Int32 = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &lengthSize
        )
        guard status == noErr, count > 0, [1, 2, 4].contains(lengthSize) else {
            throw DashVideoError.invalidOutput("invalid AVC format description")
        }
        var configuration = Data()
        var hasSPS = false
        var hasPPS = false
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer, size > 0 else {
                throw DashVideoError.invalidOutput("missing AVC parameter set")
            }
            let type = pointer.pointee & 0x1F
            guard type == 7 || type == 8 else { continue }
            hasSPS = hasSPS || type == 7
            hasPPS = hasPPS || type == 8
            configuration.append(contentsOf: [0, 0, 0, 1])
            configuration.append(pointer, count: size)
        }
        guard hasSPS, hasPPS else {
            throw DashVideoError.invalidOutput("missing SPS or PPS")
        }
        return (configuration, Int(lengthSize))
    }

    static func annexB(block: CMBlockBuffer, lengthSize: Int) throws -> (bytes: Data, containsIDR: Bool) {
        let count = CMBlockBufferGetDataLength(block)
        guard count > 0 else { throw DashVideoError.invalidOutput("empty AVC block buffer") }
        var contiguousCount = 0
        var pointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: &contiguousCount,
            totalLengthOut: nil, dataPointerOut: &pointer
        )
        if status == noErr, contiguousCount == count, let pointer {
            return try annexB(UnsafeRawBufferPointer(start: pointer, count: count), lengthSize: lengthSize)
        }
        // A block buffer can consist of separately allocated segments. Copy the whole AVCC payload
        // once in that case, never one temporary Data allocation for every individual NAL.
        var data = Data(count: count)
        let copyStatus = data.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: bytes.baseAddress!)
        }
        guard copyStatus == noErr else {
            throw DashVideoError.invalidOutput("unreadable AVC block buffer")
        }
        return try data.withUnsafeBytes { try annexB($0, lengthSize: lengthSize) }
    }

    static func annexB(_ data: Data, lengthSize: Int) throws -> (bytes: Data, containsIDR: Bool) {
        try data.withUnsafeBytes { try annexB($0, lengthSize: lengthSize) }
    }

    private static func annexB(
        _ bytes: UnsafeRawBufferPointer, lengthSize: Int
    ) throws -> (bytes: Data, containsIDR: Bool) {
        guard [1, 2, 4].contains(lengthSize), !bytes.isEmpty else {
            throw DashVideoError.invalidOutput("empty AVC payload or unsupported NAL length")
        }
        var output = Data()
        output.reserveCapacity(bytes.count)
        var offset = 0
        var containsIDR = false
        while offset < bytes.count {
            guard bytes.count - offset >= lengthSize else {
                throw DashVideoError.invalidOutput("truncated NAL length")
            }
            var size = 0
            for byte in bytes[offset..<(offset + lengthSize)] {
                size = (size << 8) | Int(byte)
            }
            offset += lengthSize
            guard size > 0, size <= bytes.count - offset else {
                throw DashVideoError.invalidOutput("empty or oversized NAL")
            }
            containsIDR = containsIDR || bytes[offset] & 0x1F == 5
            output.append(contentsOf: [0, 0, 0, 1])
            output.append(contentsOf: bytes[offset..<(offset + size)])
            offset += size
        }
        return (output, containsIDR)
    }
}
