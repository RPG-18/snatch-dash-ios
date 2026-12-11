import CoreMedia
import Foundation
import Testing
@testable import SnatchDash

@Suite("AVC output ownership and boundaries")
struct AVCOutputTests {
    @Test("Every supported prefix preserves every NAL in one AU", arguments: [1, 2, 4])
    func multipleNALs(lengthSize: Int) throws {
        let nals = [Data([0x06, 0x11]), Data([0x65, 0x22, 0x33]), Data([0x41, 0x44])]
        let converted = try AVCOutput.annexB(AVCFixture.avcc(nals, lengthSize: lengthSize), lengthSize: lengthSize)
        #expect(converted.bytes == AVCFixture.annexB(nals))
        #expect(converted.containsIDR)
    }

    @Test("Slices with nonzero Data indices remain valid", arguments: [1, 2, 4])
    func slicedData(lengthSize: Int) throws {
        let nals = [Data([0x41, 0x11]), Data([0x41, 0x22])]
        var storage = Data(repeating: 0xFF, count: 17)
        storage.append(AVCFixture.avcc(nals, lengthSize: lengthSize))
        let converted = try AVCOutput.annexB(storage[17...], lengthSize: lengthSize)
        #expect(converted.bytes == AVCFixture.annexB(nals))
        #expect(!converted.containsIDR)
    }

    @Test("Truncated, empty and oversized NALs fail without returning a partial AU", arguments: [1, 2, 4])
    func malformedPayload(lengthSize: Int) {
        let valid = AVCFixture.avcc([Data([0x41, 0xAA])], lengthSize: lengthSize)
        let zero = Data(repeating: 0, count: lengthSize)
        var oversized = Data(repeating: 0xFF, count: lengthSize)
        oversized.append(0x65)
        let cases = [Data(), zero, oversized, valid + zero, valid.dropLast()]
        for payload in cases {
            #expect(throws: DashVideoError.self) {
                try AVCOutput.annexB(payload, lengthSize: lengthSize)
            }
        }
        if lengthSize > 1 {
            #expect(throws: DashVideoError.self) {
                try AVCOutput.annexB(Data(repeating: 0, count: lengthSize - 1), lengthSize: lengthSize)
            }
        }
    }

    @Test("Unsupported length encodings are rejected", arguments: [0, 3, 5])
    func unsupportedPrefix(lengthSize: Int) {
        #expect(throws: DashVideoError.self) {
            try AVCOutput.annexB(Data([1, 0x65]), lengthSize: lengthSize)
        }
    }

    @Test("Length boundaries do not truncate 16-bit or 32-bit lengths", arguments: [2, 4])
    func largeNAL(lengthSize: Int) throws {
        var nal = Data([0x65])
        nal.append(Data(repeating: 0x55, count: 65_534))
        let converted = try AVCOutput.annexB(AVCFixture.avcc([nal], lengthSize: lengthSize), lengthSize: lengthSize)
        #expect(converted.bytes == AVCFixture.annexB([nal]))
    }

    @Test("Noncontiguous blocks preserve NALs split inside both prefixes and bodies", arguments: [1, 2, 4])
    func segmentedBlock(lengthSize: Int) throws {
        let nals = [Data([0x65, 0x11, 0x22]), Data([0x41, 0x33])]
        let payload = AVCFixture.avcc(nals, lengthSize: lengthSize)
        let block = try AVCFixture.block(payload, segmented: true)
        #expect(!CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: payload.count))
        let converted = try AVCOutput.annexB(block: block, lengthSize: lengthSize)
        #expect(converted.bytes == AVCFixture.annexB(nals))
        #expect(converted.containsIDR)
    }

    @Test("Sample format controls configuration and prefix, while sample PTS controls timeline", arguments: [1, 2, 4])
    func sampleMetadata(lengthSize: Int) throws {
        let sample = try AVCFixture.sample(
            nals: [Data([0x06, 0x11]), Data([0x65, 0x22])],
            lengthSize: lengthSize, timestamp: CMTime(value: 7, timescale: 4), segmented: true
        )
        let frame = try AVCOutput.frame(from: sample)
        #expect(frame.configuration == AVCFixture.annexB([Data(AVCFixture.sps), Data(AVCFixture.pps)]))
        #expect(frame.accessUnit.presentationTime == .milliseconds(1750))
        #expect(frame.accessUnit.isKeyFrame)
        #expect(frame.accessUnit.annexB == AVCFixture.annexB([Data([0x06, 0x11]), Data([0x65, 0x22])]))
    }

    @Test("Each sample carries its own configuration rather than a stale cached SPS")
    func configurationChange() throws {
        var changedSPS = AVCFixture.sps
        changedSPS[3] = 0x1F
        let first = try AVCOutput.frame(from: AVCFixture.sample())
        let second = try AVCOutput.frame(from: AVCFixture.sample(sps: changedSPS))
        #expect(first.configuration != second.configuration)
        #expect(second.configuration == AVCFixture.annexB([Data(changedSPS), Data(AVCFixture.pps)]))
        #expect(first.accessUnit.presentationTime == second.accessUnit.presentationTime)
    }

    @Test("A sync attachment cannot turn a non-IDR slice into an IDR")
    func actualKeyframe() throws {
        let sample = try AVCFixture.sample(nals: [Data([0x41, 0x11])])
        let frame = try AVCOutput.frame(from: sample)
        #expect(!frame.accessUnit.isKeyFrame)
    }

    @Test("Invalid sample PTS is rejected")
    func invalidTimestamp() throws {
        let sample = try AVCFixture.sample(timestamp: .invalid)
        #expect(throws: DashVideoError.self) { try AVCOutput.frame(from: sample) }
    }
}

/// Small synthetic CoreMedia samples exercise the adapter, not decoding or native-codec acceptance.
/// The SPS is the Baseline 4.1 parameter set observed by the real codec probe.
enum AVCFixture {
    static let sps: [UInt8] = [0x27, 0x42, 0x00, 0x29, 0xAB, 0x40, 0x42, 0x13, 0xF5, 0x68]
    static let pps: [UInt8] = [0x28, 0xCE, 0x3C, 0x80]

    static func avcc(_ nals: [Data], lengthSize: Int) -> Data {
        var data = Data()
        for nal in nals {
            for shift in (0..<lengthSize).reversed() {
                data.append(UInt8(truncatingIfNeeded: nal.count >> (shift * 8)))
            }
            data.append(nal)
        }
        return data
    }

    static func annexB(_ nals: [Data]) -> Data {
        var data = Data()
        for nal in nals {
            data.append(contentsOf: [0, 0, 0, 1])
            data.append(nal)
        }
        return data
    }

    static func block(_ data: Data, segmented: Bool = false) throws -> CMBlockBuffer {
        var result: CMBlockBuffer?
        try status(
            CMBlockBufferCreateEmpty(allocator: kCFAllocatorDefault, capacity: 0, flags: 0, blockBufferOut: &result))
        let block = try #require(result)
        let chunks = segmented ? data.map { Data([$0]) } : [data]
        for chunk in chunks {
            var allocated: CMBlockBuffer?
            try status(
                CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: chunk.count,
                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                    dataLength: chunk.count, flags: 0, blockBufferOut: &allocated
                ))
            let segment = try #require(allocated)
            try chunk.withUnsafeBytes { bytes in
                let pointer = try #require(bytes.baseAddress)
                try status(
                    CMBlockBufferReplaceDataBytes(
                        with: pointer, blockBuffer: segment, offsetIntoDestination: 0, dataLength: chunk.count))
            }
            try status(
                CMBlockBufferAppendBufferReference(
                    block, targetBBuf: segment, offsetToData: 0, dataLength: chunk.count, flags: 0
                ))
        }
        return block
    }

    static func sample(
        nals: [Data] = [Data([0x65, 0x11])], lengthSize: Int = 4,
        timestamp: CMTime = CMTime(value: 0, timescale: 4), segmented: Bool = false,
        sps: [UInt8] = AVCFixture.sps
    ) throws -> CMSampleBuffer {
        var format: CMFormatDescription?
        try sps.withUnsafeBufferPointer { spsBytes in
            try pps.withUnsafeBufferPointer { ppsBytes in
                let pointers = [try #require(spsBytes.baseAddress), try #require(ppsBytes.baseAddress)]
                let sizes = [sps.count, pps.count]
                try pointers.withUnsafeBufferPointer { pointerBytes in
                    try sizes.withUnsafeBufferPointer { sizeBytes in
                        try status(
                            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                parameterSetPointers: try #require(pointerBytes.baseAddress),
                                parameterSetSizes: try #require(sizeBytes.baseAddress),
                                nalUnitHeaderLength: Int32(lengthSize), formatDescriptionOut: &format
                            ))
                    }
                }
            }
        }
        let formatDescription = try #require(format)
        let payload = avcc(nals, lengthSize: lengthSize)
        let block = try block(payload, segmented: segmented)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: timestamp, decodeTimeStamp: .invalid)
        var size = payload.count
        var sample: CMSampleBuffer?
        try status(
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
            ))
        return try #require(sample)
    }

    private static func status(_ status: OSStatus) throws {
        try #require(status == noErr)
    }
}
