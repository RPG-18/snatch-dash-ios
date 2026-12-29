import Foundation
import ThorMapKit
import os

struct RideMapDiagnostics: Sendable {
    enum Skip: String, Sendable {
        case notReady, noCoverage, expired, noBuffer, missedWake, revoked

        init(_ reason: SkipReason) {
            switch reason {
            case .notReady: self = .notReady
            case .noCoverage: self = .noCoverage
            case .expired: self = .expired
            }
        }
    }

    enum Outcome: Equatable, Sendable {
        case prepared
        case frame(age: Duration, repeated: Bool, pts: Duration)
        case skipped(Skip, count: Int)

        static func selected(age: Duration, repeated: Bool, pts: Duration, profile: DashVideoProfile) -> Self {
            if profile == .moving, age > .milliseconds(500) { return .skipped(.expired, count: 1) }
            return .frame(age: age, repeated: repeated, pts: pts)
        }
    }

    struct MovingTicks: Sendable {
        private(set) var planned = 0
        private(set) var skipped = 0

        mutating func record(_ outcome: Outcome) {
            switch outcome {
            case .prepared: break
            case .frame: planned += 1
            case .skipped(_, let count):
                planned += count
                skipped += count
            }
        }

        var meetsSkipLimit: Bool? { planned == 0 ? nil : skipped <= planned / 20 }
    }

    static func meetsVisiblePauseLimit(_ stableLinkPause: Duration?) -> Bool? {
        stableLinkPause.map { $0 <= .seconds(1) }
    }

    let observe: @Sendable (DashVideoProfile, Outcome) -> Void

    func record(_ outcome: Outcome, profile: DashVideoProfile) { observe(profile, outcome) }

    private static let log = Logger(subsystem: "io.github.rpg18.snatchdash", category: "ride-map")

    static let journal = Self { profile, outcome in
        switch outcome {
        case .prepared: log.debug("fps=\(profile.fps) prepared")
        case let .frame(age, repeated, pts):
            log.debug(
                """
                fps=\(profile.fps) ageUs=\(microseconds(age)) repeat=\(repeated) ptsUs=\(microseconds(pts))
                """)
        case let .skipped(reason, count):
            log.debug("fps=\(profile.fps) skip=\(reason.rawValue, privacy: .public) count=\(count)")
        }
    }

    private static func microseconds(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1_000_000 + parts.attoseconds / 1_000_000_000_000
    }
}
