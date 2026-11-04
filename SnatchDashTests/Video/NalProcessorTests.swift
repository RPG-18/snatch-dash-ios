import Foundation
import Testing
@testable import SnatchDash

@Suite("Annex-B NAL processing")
struct NalProcessorTests {
    private let sps = Data([0x67, 0x42, 0xC0, 0x15])
    private let pps = Data([0x68, 0xCE, 0x06, 0xE2])

    @Test("Small IDR uses the dash SPS/start-code/PPS/start-code/IDR bundle")
    func smallIDRBundle() throws {
        let idr = Data([0x65, 0x11, 0x22])
        var processor = NalProcessor()

        let result = processor.process(annexB([sps, pps, idr]))
        let output = try #require(result.first)

        var expected = sps
        expected.append(contentsOf: [0, 0, 0, 1])
        expected.append(pps)
        expected.append(contentsOf: [0, 0, 0, 1])
        expected.append(idr)

        #expect(result.count == 1)
        #expect(output.data == expected)
        #expect(output.endOfAccessUnit)
        #expect(output.data.first.map { ($0 & 0x1F) == 7 } == true)
    }

    @Test("Large IDR emits three NALs and marks only the IDR as the AU end")
    func largeIDRSplitsParameterSets() {
        var idr = Data([0x65])
        idr.append(Data(repeating: 0xA5, count: RTPPacketizer.maximumPayloadSize + 20))
        var processor = NalProcessor()

        let result = processor.process(annexB([sps, pps, idr]))

        #expect(result.map(\.data) == [sps, pps, idr])
        #expect(result.map(\.endOfAccessUnit) == [false, false, true])
    }

    @Test("Only the legacy 67 42 xx 29 SPS shape is rewritten")
    func narrowSPSRewrite() throws {
        let legacy = Data([0x67, 0x42, 0xC0, 0x29, 0xAA])
        let observedEncoderShape = Data([0x67, 0x42, 0xC0, 0x15, 0xBB])
        var largeIDR = Data([0x65])
        largeIDR.append(Data(repeating: 0x33, count: RTPPacketizer.maximumPayloadSize))

        var legacyProcessor = NalProcessor()
        let rewritten = legacyProcessor.process(annexB([legacy, pps, largeIDR]))
        let rewrittenSPS = try #require(rewritten.first?.data)

        var normalProcessor = NalProcessor()
        let unchanged = normalProcessor.process(annexB([observedEncoderShape, pps, largeIDR]))
        let unchangedSPS = try #require(unchanged.first?.data)

        #expect(rewrittenSPS == Data([0x67, 0x42, 0x00, 0x29, 0xAA]))
        #expect(unchangedSPS == observedEncoderShape)
    }

    @Test("SEI and AUD are filtered while slice ordering and final marker survive")
    func filtersRejectedNALTypes() {
        let sei = Data([0x06, 0x01])
        let aud = Data([0x09, 0xF0])
        let firstSlice = Data([0x41, 0x10])
        let secondSlice = Data([0x42, 0x20])
        var processor = NalProcessor()

        let result = processor.process(annexB([aud, firstSlice, sei, secondSlice], startCode: [0, 0, 1]))

        #expect(result.map(\.data) == [firstSlice, secondSlice])
        #expect(result.map(\.endOfAccessUnit) == [false, true])
    }

    @Test("A config update is cached without producing an access unit")
    func separateCodecConfiguration() throws {
        let idr = Data([0x65, 0x77])
        var processor = NalProcessor()
        processor.updateCodecConfiguration(annexB([sps, pps]))

        let output = try #require(processor.process(annexB([idr])).first?.data)

        #expect(output.starts(with: sps))
        #expect(output.suffix(idr.count) == idr)
    }

    @Test("Nonzero-index AU slices preserve NAL boundaries and RTP bytes", arguments: [4, 100])
    func slicedAccessUnit(prefixCount: Int) throws {
        let first = Data([0x41, 0x11, 0x22])
        let second = Data([0x42, 0x33])
        let accessUnit = annexB([first, second])
        let sliced = slice(accessUnit, prefixCount: prefixCount)
        try #require(sliced.startIndex == prefixCount)
        var processor = NalProcessor()
        let nals = processor.process(sliced)
        #expect(nals.map(\.data) == [first, second])
        #expect(nals.map(\.endOfAccessUnit) == [false, true])

        var reference = NalProcessor()
        var packetizer = RTPPacketizer(sequenceNumber: 10, timestampBase: 20, ssrc: 30)
        var referencePacketizer = RTPPacketizer(sequenceNumber: 10, timestampBase: 20, ssrc: 30)
        #expect(
            packetizer.packets(for: nals, presentationTime: .milliseconds(250))
                == referencePacketizer.packets(
                    for: reference.process(accessUnit), presentationTime: .milliseconds(250)
                )
        )
    }

    @Test("Nonzero-index codec configuration retains SPS/PPS for the next IDR", arguments: [4, 100])
    func slicedCodecConfiguration(prefixCount: Int) throws {
        let configuration = annexB([sps, pps], startCode: [0, 0, 1])
        let sliced = slice(configuration, prefixCount: prefixCount)
        try #require(sliced.startIndex == prefixCount)
        var processor = NalProcessor()
        processor.updateCodecConfiguration(sliced)
        let idr = Data([0x65, 0x77])
        let output = try #require(processor.process(annexB([idr])).first)
        var expected = sps
        expected.append(contentsOf: [0, 0, 0, 1])
        expected.append(pps)
        expected.append(contentsOf: [0, 0, 0, 1])
        expected.append(idr)
        #expect(output.data == expected)
        #expect(output.endOfAccessUnit)
    }

    private func slice(_ bytes: Data, prefixCount: Int) -> Data {
        var storage = Data(repeating: 0xEE, count: prefixCount)
        storage.append(bytes)
        storage.append(Data(repeating: 0xEE, count: 32))
        return storage[prefixCount..<(prefixCount + bytes.count)]
    }

    private func annexB(_ nals: [Data], startCode: [UInt8] = [0, 0, 0, 1]) -> Data {
        var result = Data()
        result.reserveCapacity(nals.reduce(0) { $0 + $1.count + startCode.count })
        for nal in nals {
            result.append(contentsOf: startCode)
            result.append(nal)
        }
        return result
    }
}
