import CoreGraphics
import CoreLocation
import CoreText
import CoreVideo
import Foundation
import Testing

@testable import SnatchDash

@Suite struct RideFrameSourceTests {
    @Test func speedExpiresByMeasurementTimeAndDistinguishesZeroFromUnknown() async throws {
        let clock = ConnectionTestClock()
        let navigation = RideNavigation()
        await navigation.start()
        let renderer = RideFrameSource(navigation: navigation, timing: clock.timing)
        let source = renderer.source
        let now = clock.timing.now()
        let buffer = try makeBuffer()
        let speedRows = 75..<150
        let unknown = try glyphPixels("— км/ч", rows: speedRows, size: 60, centerY: 186)

        #expect(try render(source, into: buffer, rows: speedRows) == unknown)

        await navigation.receive(.measurement(sample(speed: 10, at: now), reducedAccuracy: false))
        #expect(source.speed() == 10)
        #expect(
            try render(source, into: buffer, rows: speedRows)
                == glyphPixels("36 км/ч", rows: speedRows, size: 60, centerY: 186))
        clock.advance(.seconds(5))
        #expect(source.speed() == 10)
        clock.advance(.seconds(1))
        #expect(source.speed() == 0)
        #expect(try render(source, into: buffer, rows: speedRows) == unknown)

        await navigation.receive(.measurement(sample(speed: 0, at: now + .seconds(1)), reducedAccuracy: false))
        #expect(source.speed() == 0)
        #expect(
            try render(source, into: buffer, rows: speedRows)
                == glyphPixels("0 км/ч", rows: speedRows, size: 60, centerY: 186))
        await navigation.receive(.measurement(sample(speed: 0, at: now + .seconds(2)), reducedAccuracy: true))
        #expect(
            try render(source, into: buffer, rows: speedRows)
                == glyphPixels("≈0 км/ч", rows: speedRows, size: 60, centerY: 186))
        clock.advance(.milliseconds(1001))
        #expect(try render(source, into: buffer, rows: speedRows) == unknown)
    }

    @Test func elapsedTimeAdvancesEvenWithIdenticalStreamPTSAndNoFix() throws {
        let clock = ConnectionTestClock()
        let renderer = RideFrameSource(navigation: RideNavigation(), timing: clock.timing)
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

    @Test func freeRideUsesOnlyFreshMeasurementsAndIgnoresUpdatesAfterStop() async {
        let navigation = RideNavigation()
        let first = Duration.seconds(10)
        await navigation.start()

        #expect(navigation.presentation(at: first).mode == .freeRide)
        #expect(navigation.presentation(at: first).position == nil)

        await navigation.receive(.measurement(sample(speed: 1, at: first), reducedAccuracy: false))
        #expect(navigation.presentation(at: first).position?.sample.speed == 1)
        #expect(navigation.presentation(at: first + .seconds(5)).position != nil)

        let recovered = first + .milliseconds(5001)
        #expect(navigation.presentation(at: recovered).position == nil)
        await navigation.receive(.measurement(sample(speed: 2, at: recovered), reducedAccuracy: false))
        #expect(navigation.presentation(at: recovered).position?.sample.speed == 2)

        await navigation.stop()
        await navigation.receive(.measurement(sample(speed: 3, at: recovered + .seconds(1)), reducedAccuracy: false))
        let stopped = navigation.presentation(at: recovered + .seconds(1))
        #expect(stopped.mode == .idle)
        #expect(stopped.position == nil)
    }

    @MainActor @Test func locationBatchKeepsFreshCoordinatesWithoutMotionMeasurements() throws {
        let location = RideLocation()
        let wall = Date(timeIntervalSince1970: 100)
        var samples: [RideLocationSample] = []
        location.onEvent = { if case .sample(let sample) = $0 { samples.append(sample) } }

        location.receive(
            [
                fix(at: wall.addingTimeInterval(-6), latitude: 51),
                fix(at: wall.addingTimeInterval(-2), latitude: 52, speed: 10),
                fix(at: wall.addingTimeInterval(-2), latitude: 53),
                fix(at: wall.addingTimeInterval(-3), latitude: 54),
                fix(at: wall, latitude: 55),
                fix(at: wall.addingTimeInterval(1), latitude: 56),
            ], wall: wall, now: .seconds(10))

        #expect(samples.map(\.coordinate.latitude) == [52, 55])
        #expect(samples.map(\.measuredAt) == [.seconds(8), .seconds(10)])
        let last = try #require(samples.last)
        #expect(last.horizontalAccuracy == 5)
        #expect(last.speed == nil)
        #expect(last.speedAccuracy == nil)
        #expect(last.course == nil)
        #expect(last.courseAccuracy == nil)
    }

    @MainActor @Test(arguments: [-30.0, 30.0])
    func locationClockCorrectionPreservesMonotonicOrder(_ correction: Double) {
        let location = RideLocation()
        let before = Date(timeIntervalSince1970: 100)
        let after = before.addingTimeInterval(correction + 2)
        var samples: [RideLocationSample] = []
        location.onEvent = { if case .sample(let sample) = $0 { samples.append(sample) } }
        location.receive([fix(at: before, latitude: 51)], wall: before, now: .seconds(10))
        location.receive(
            [fix(at: after.addingTimeInterval(-3), latitude: 52), fix(at: after, latitude: 53)],
            wall: after, now: .seconds(12))

        #expect(samples.map(\.coordinate.latitude) == [51, 53])
        #expect(samples.map(\.measuredAt) == [.seconds(10), .seconds(12)])
    }

    @MainActor @Test func smallBackwardClockCorrectionPreservesMonotonicOrderAndReplayProtection() {
        let location = RideLocation()
        let before = Date(timeIntervalSince1970: 100)
        let after = before.addingTimeInterval(-0.25)
        let old = fix(at: before, latitude: 51)
        var samples: [RideLocationSample] = []
        location.onEvent = { if case .sample(let sample) = $0 { samples.append(sample) } }

        location.receive([old], wall: before, now: .seconds(10))
        location.receive([fix(at: after, latitude: 52)], wall: after, now: .milliseconds(10_250))
        location.receive([old], wall: before, now: .milliseconds(10_500))
        let newer = before.addingTimeInterval(0.25)
        location.receive([fix(at: newer, latitude: 53)], wall: newer, now: .milliseconds(10_250))

        #expect(samples.map(\.coordinate.latitude) == [51, 52])
        #expect(samples.map(\.measuredAt) == [.seconds(10), .milliseconds(10_250)])
    }

    @MainActor @Test func subsecondCorrectionAllowsFreshFixAtSameWallTime() {
        let location = RideLocation()
        let wall = Date(timeIntervalSince1970: 100)
        let old = fix(at: wall, latitude: 51)
        var samples: [RideLocationSample] = []
        location.onEvent = { if case .sample(let sample) = $0 { samples.append(sample) } }

        location.receive([old], wall: wall, now: .seconds(10))
        location.receive(
            [old, fix(at: wall, latitude: 52), fix(at: wall, latitude: 53)], wall: wall, now: .milliseconds(10_500))

        #expect(samples.map(\.coordinate.latitude) == [51, 52])
        #expect(samples.map(\.measuredAt) == [.seconds(10), .milliseconds(10_500)])
    }

    @MainActor @Test func locationClockCorrectionRejectsReplayAndAcceptsFreshFixes() {
        let location = RideLocation()
        let before = Date(timeIntervalSince1970: 100)
        let replayedDate = before.addingTimeInterval(-2)
        let after = before.addingTimeInterval(-1)
        var samples: [RideLocationSample] = []
        location.onEvent = { if case .sample(let sample) = $0 { samples.append(sample) } }
        location.receive(
            [fix(at: replayedDate, latitude: 51), fix(at: before, latitude: 52)],
            wall: before, now: .seconds(10))

        // The backward correction makes the old fix appear newer than the last delivered fix.
        // A distinct fix can legitimately reuse the same wall-clock timestamp.
        location.receive([fix(at: replayedDate, latitude: 51)], wall: after, now: .seconds(14))
        location.receive(
            [
                fix(at: replayedDate, latitude: 51), fix(at: replayedDate, latitude: 53),
                fix(at: after, latitude: 54),
            ], wall: after.addingTimeInterval(1), now: .seconds(15))

        #expect(samples.map(\.coordinate.latitude) == [51, 52, 53, 54])
        #expect(samples.map(\.measuredAt) == [.seconds(8), .seconds(10), .seconds(13), .seconds(14)])
    }

    @MainActor @Test(arguments: [1, 70])
    func locationReplayProtectionCoversEntireRideAndExactOneSecondCorrection(_ fixCount: Int) {
        let location = RideLocation()
        let first = Date(timeIntervalSince1970: 100)
        var samples: [RideLocationSample] = []
        location.onEvent = { if case .sample(let sample) = $0 { samples.append(sample) } }
        for index in 0..<fixCount {
            let date = first.addingTimeInterval(Double(index))
            location.receive([fix(at: date, latitude: 51)], wall: date, now: .seconds(index))
        }
        let fresh = fix(at: first, latitude: 52)
        location.receive(
            [fix(at: first, latitude: 51), fresh, fresh], wall: first, now: .seconds(fixCount))
        #expect(samples.count == fixCount + 1)
        #expect(samples.last?.coordinate.latitude == 52)
        #expect(samples.last?.measuredAt == .seconds(fixCount))
    }

    private func sample(speed: Double, at time: Duration) -> RideLocationSample {
        RideLocationSample(
            coordinate: CLLocationCoordinate2D(latitude: 55, longitude: 37), horizontalAccuracy: 5,
            speed: speed, speedAccuracy: nil, course: nil, courseAccuracy: nil, measuredAt: time)
    }

    private func fix(at date: Date, latitude: Double, speed: Double = -1) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: 37), altitude: 0,
            horizontalAccuracy: 5, verticalAccuracy: -1, course: -1, courseAccuracy: -1,
            speed: speed, speedAccuracy: 1, timestamp: date)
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
