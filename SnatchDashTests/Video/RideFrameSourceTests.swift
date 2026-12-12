import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import Testing
import os

@testable import SnatchDash

@Suite struct RideFrameSourceTests {
    @Test func speedUsesFreshOrderedSamplesAndDistinguishesZeroFromUnknown() throws {
        let clock = ConnectionTestClock()
        let renderer = RideFrameSource(timing: clock.timing)
        let source = renderer.source
        let now = clock.timing.date()
        let buffer = try makeBuffer()
        let speedRows = 75..<150
        let unknown = try glyphPixels("— км/ч", rows: speedRows, size: 60, centerY: 186)

        #expect(!renderer.update(speed: 1, timestamp: now.addingTimeInterval(-6), reducedAccuracy: false))
        #expect(!renderer.update(speed: 1, timestamp: now.addingTimeInterval(1), reducedAccuracy: false))
        #expect(!renderer.update(speed: -.infinity, timestamp: now, reducedAccuracy: false))
        #expect(!renderer.update(speed: -1, timestamp: now, reducedAccuracy: false))
        #expect(!renderer.update(speed: .nan, timestamp: now, reducedAccuracy: false))
        #expect(try render(source, into: buffer, rows: speedRows) == unknown)

        #expect(renderer.update(speed: 10, timestamp: now, reducedAccuracy: false))
        #expect(!renderer.update(speed: 2, timestamp: now.addingTimeInterval(-1), reducedAccuracy: false))
        #expect(source.speed() == 10)
        #expect(
            try render(source, into: buffer, rows: speedRows)
                == glyphPixels("36 км/ч", rows: speedRows, size: 60, centerY: 186))
        clock.advance(.seconds(5))
        #expect(source.speed() == 10)
        clock.advance(.seconds(1))
        #expect(source.speed() == 0)
        #expect(try render(source, into: buffer, rows: speedRows) == unknown)

        let stopped = RideFrameSource(timing: clock.timing)
        #expect(stopped.update(speed: 0, timestamp: now.addingTimeInterval(-5), reducedAccuracy: false))
        #expect(stopped.source.speed() == 0)
        #expect(
            try render(stopped.source, into: buffer, rows: speedRows)
                == glyphPixels("0 км/ч", rows: speedRows, size: 60, centerY: 186))
        #expect(stopped.update(speed: 0, timestamp: now.addingTimeInterval(-4), reducedAccuracy: true))
        #expect(
            try render(stopped.source, into: buffer, rows: speedRows)
                == glyphPixels("≈0 км/ч", rows: speedRows, size: 60, centerY: 186))
        clock.advance(.milliseconds(1001))
        #expect(try render(stopped.source, into: buffer, rows: speedRows) == unknown)
    }

    @Test func speedRecoversAfterWallClockRollbackWithoutAcceptingOlderSamples() {
        let clock = ConnectionTestClock()
        let beforeRollback = Date(timeIntervalSince1970: 100)
        let wall = OSAllocatedUnfairLock(initialState: beforeRollback)
        var timing = clock.timing
        timing.date = { wall.withLock { $0 } }
        let renderer = RideFrameSource(timing: timing)
        let source = renderer.source

        #expect(renderer.update(speed: 10, timestamp: beforeRollback, reducedAccuracy: false))
        #expect(source.speed() == 10)

        let afterRollback = beforeRollback.addingTimeInterval(-30)
        wall.withLock { $0 = afterRollback }
        clock.advance(.seconds(6))
        #expect(source.speed() == 0)
        #expect(renderer.update(speed: 12, timestamp: afterRollback, reducedAccuracy: false))

        let older = afterRollback.addingTimeInterval(-1)
        #expect(!renderer.update(speed: 2, timestamp: older, reducedAccuracy: false))
        #expect(!renderer.update(speed: 2, timestamp: afterRollback.addingTimeInterval(-6), reducedAccuracy: false))
        #expect(source.speed() == 12)

        clock.advance(.seconds(6))
        #expect(source.speed() == 0)
        #expect(!renderer.update(speed: 2, timestamp: older, reducedAccuracy: false))
    }

    @Test func elapsedTimeAdvancesEvenWithIdenticalStreamPTSAndNoFix() throws {
        let clock = ConnectionTestClock()
        let renderer = RideFrameSource(timing: clock.timing)
        let first = try makeBuffer()
        let second = try makeBuffer()
        let timeRows = 170..<230

        let before = try render(renderer.source, into: first, rows: timeRows)
        #expect(before == (try glyphPixels("00:00:00", rows: timeRows, size: 40, centerY: 102)))
        clock.advance(.seconds(1))
        let after = try render(renderer.source, into: second, rows: timeRows)
        #expect(after == (try glyphPixels("00:00:01", rows: timeRows, size: 40, centerY: 102)))
        #expect(before != after)
    }

    private func render(_ source: DashFrameSource, into buffer: CVPixelBuffer, rows: Range<Int>) throws -> [Int] {
        try #require(try source.draw(buffer, .zero))
        return try brightPixels(in: buffer, rows: rows)
    }

    private func glyphPixels(_ text: String, rows: Range<Int>, size: CGFloat, centerY: CGFloat) throws -> [Int] {
        let buffer = try makeBuffer()
        try DashFrameDrawing.withContext(buffer) { context, _ in
            context.setFillColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 526, height: 300))
            let line = DashFrameDrawing.text(text, size: size)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            context.textPosition = CGPoint(x: 263 - bounds.midX, y: centerY - bounds.midY)
            CTLineDraw(line, context)
        }
        return try brightPixels(in: buffer, rows: rows)
    }

    private func brightPixels(in buffer: CVPixelBuffer, rows: Range<Int>) throws -> [Int] {
        try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        var pixels: [Int] = []
        for y in rows {
            for x in 0..<width where base[y * stride + x * 4 + 2] >= 128 {
                pixels.append(y * width + x)
            }
        }
        try #require(!pixels.isEmpty)
        return pixels
    }

    private func makeBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 526, 300, kCVPixelFormatType_32BGRA, nil, &buffer)
        try #require(status == kCVReturnSuccess)
        return try #require(buffer)
    }
}
