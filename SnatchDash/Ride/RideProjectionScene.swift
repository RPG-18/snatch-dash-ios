import Foundation
import ThorMapKit

struct RideProjectionScene: Sendable {
    let generation: DashCodecGeneration
    let timestamp: MapTimestamp
    let navigation: NavigationState
    let rider: RiderState

    static func rider(
        _ position: RideNavigation.Position?, matched: Presentation?, at instant: Duration, timestamp: MapTimestamp
    ) -> RiderState {
        guard let position else { return .lost }
        let sample = position.sample
        let (seconds, attoseconds) = (instant - sample.measuredAt).components
        let measurement = MapTimestamp(
            nanoseconds: timestamp.nanoseconds - seconds * 1_000_000_000 - attoseconds / 1_000_000_000)
        let raw = GeoPoint(latitude: sample.coordinate.latitude, longitude: sample.coordinate.longitude)
        let rider = Rider(
            coordinate: matched?.position ?? raw, course: sample.course ?? 0,
            positionTimestamp: matched?.positionTimestamp ?? measurement,
            fixTimestamp: matched?.fixTimestamp ?? measurement, speed: sample.speed)
        return position.reducedAccuracy ? .weak(rider) : .available(rider)
    }
}
