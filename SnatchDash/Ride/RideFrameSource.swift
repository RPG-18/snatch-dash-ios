import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import os

final class RideFrameSource: Sendable {
    private struct Sample: Sendable {
        let speed: Double
        let expires: Duration
        let reducedAccuracy: Bool
    }

    private struct State: Sendable {
        var latestTimestamp: Date?
        var sample: Sample?
        var ended = false
        #if DEBUG
            var streamLabel: String?
            var frame = 0
        #endif
    }

    private let id = UUID()
    private let timing: DashTiming
    private let start: Duration
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(timing: DashTiming = .continuous) {
        self.timing = timing
        start = timing.now()
    }

    var source: DashFrameSource {
        DashFrameSource(
            id: id, speed: { self.currentSpeed() },
            codecRecoveryAllowed: { self.state.withLock { !$0.ended } }, draw: draw)
    }

    func update(speed: Double, timestamp: Date, reducedAccuracy: Bool) -> Bool {
        guard speed.isFinite, speed >= 0 else { return false }
        return state.withLock {
            let wallDate = timing.date()
            let age = wallDate.timeIntervalSince(timestamp)
            guard (0...5).contains(age) else { return false }
            // A rollback can put the old watermark in the future; start ordering from this fresh fix.
            if let latest = $0.latestTimestamp, latest <= wallDate, timestamp <= latest { return false }
            $0.latestTimestamp = timestamp
            $0.sample = Sample(
                speed: speed, expires: timing.now() + .seconds(5 - age), reducedAccuracy: reducedAccuracy)
            return true
        }
    }

    func clearSpeed() { state.withLock { $0.sample = nil } }

    func end() {
        state.withLock {
            $0.ended = true
            $0.sample = nil
        }
    }

    #if DEBUG
        func bind(streamID: UUID) {
            let label = String(streamID.uuidString.prefix(8))
            state.withLock {
                $0.streamLabel = label
                $0.frame = 0
            }
        }
    #endif

    private func currentSpeed() -> Double {
        let now = timing.now()
        return state.withLock {
            guard let sample = $0.sample, sample.expires >= now else { return 0 }
            return sample.speed
        }
    }

    private func draw(_ buffer: CVPixelBuffer, _: Duration) throws -> Bool {
        let now = timing.now()
        let snapshot = state.withLock {
            #if DEBUG
                if $0.streamLabel != nil { $0.frame += 1 }
            #endif
            return $0
        }
        guard !snapshot.ended else { return false }
        let speed: String
        if let sample = snapshot.sample, sample.expires >= now {
            let kmh = sample.speed * 3.6
            speed =
                kmh.isFinite
                ? "\(sample.reducedAccuracy ? "≈" : "")\(String(format: "%.0f", kmh == 0 ? 0 : kmh)) км/ч"
                : "— км/ч"
        } else {
            speed = "— км/ч"
        }
        let seconds = (now - start).components.seconds
        let time = String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
        try DashFrameDrawing.withContext(buffer) { context, _ in
            let width = CGFloat(context.width)
            let height = CGFloat(context.height)
            context.setFillColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            Self.drawCentered(speed, size: 60, y: height * 0.62, in: context)
            Self.drawCentered(time, size: 40, y: height * 0.34, in: context)
            #if DEBUG
                if let label = snapshot.streamLabel {
                    Self.drawCentered("\(label)  #\(snapshot.frame)", size: 22, y: height * 0.13, in: context)
                }
            #endif
        }
        return true
    }

    private static func drawCentered(_ text: String, size: CGFloat, y: CGFloat, in context: CGContext) {
        let line = DashFrameDrawing.text(text, size: size)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.textPosition = CGPoint(x: CGFloat(context.width) / 2 - bounds.midX, y: y - bounds.midY)
        CTLineDraw(line, context)
    }
}

#if DEBUG
    extension RideFrameSource: AcceptanceLiveRendering {}
#endif
