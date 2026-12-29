import Foundation

/// Monotonic deadlines are independent from the wall clock used in timeSync packets.
struct DashTiming: Sendable {
    var now: @Sendable () -> Duration
    var sleep: @Sendable (Duration) async throws -> Void
    var date: @Sendable () -> Date

    static let processOrigin = ContinuousClock.now

    static let continuous: Self = {
        let clock = ContinuousClock()
        let origin = processOrigin
        return Self(
            now: { origin.duration(to: clock.now) },
            sleep: { try await clock.sleep(for: $0) },
            date: { Date() }
        )
    }()
}
