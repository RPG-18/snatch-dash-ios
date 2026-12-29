import Foundation
import ThorMapKit

/// Confined to RideNavigation's executor. Only a new fix advances the tracker.
struct RideRouteTracker {
    struct Progress: Equatable, Sendable {
        let geometry: RouteProgress
        let nextManeuverIndex: Int
        let metersToManeuver: Double
        let metersRemaining: Double
        let secondsRemaining: Double
    }

    struct Assessment {
        let match: TrackingMatch
        let progress: Progress?
    }

    let route: RideRoute
    let geometry: MapRoute
    let traffic: RouteTraffic?
    private let tracker: RouteTracker
    private let anchor: (ride: Duration, sdk: MapTimestamp)

    init(route: RideRoute, geometry: MapRoute, traffic: RouteTraffic? = nil, rideTime: Duration) throws {
        self.route = route
        self.geometry = geometry
        self.traffic = traffic
        tracker = try geometry.makeTracker()
        anchor = (rideTime, .now())
    }

    func update(_ sample: RideLocationSample) throws -> Assessment {
        let observation = LocationObservation(
            coordinate: GeoPoint(latitude: sample.coordinate.latitude, longitude: sample.coordinate.longitude),
            timestamp: timestamp(sample.measuredAt), horizontalAccuracy: sample.horizontalAccuracy,
            speed: sample.speed, speedAccuracy: sample.speedAccuracy, course: sample.course,
            courseAccuracy: sample.courseAccuracy)
        let result = try tracker.update(observation: observation)
        let progress = result.match == .matched ? result.progress.map(distances) : nil
        return Assessment(match: result.match, progress: progress)
    }

    func presentation(at instant: Duration) throws -> Presentation? {
        try tracker.presentation(at: timestamp(instant))
    }

    private func timestamp(_ instant: Duration) -> MapTimestamp {
        let (seconds, attoseconds) = (instant - anchor.ride).components
        return MapTimestamp(nanoseconds: anchor.sdk.nanoseconds + seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
    }

    private func distances(_ progress: RouteProgress) -> Progress {
        let from = route.cumulativeMeters[progress.segment]
        let to = route.cumulativeMeters[progress.segment + 1]
        let traveled = from + (to - from) * progress.fraction
        let total = route.cumulativeMeters[route.cumulativeMeters.count - 1]
        let remaining = max(0, total - traveled)
        var first = 0
        var last = route.maneuvers.count - 1
        while first < last {
            let middle = first + (last - first) / 2
            if route.maneuvers[middle].metersAlongRoute < traveled {
                first = middle + 1
            } else {
                last = middle
            }
        }
        let maneuver = route.maneuvers[first]
        return Progress(
            geometry: progress, nextManeuverIndex: first,
            metersToManeuver: max(0, maneuver.metersAlongRoute - traveled),
            metersRemaining: remaining, secondsRemaining: total > 0 ? route.secondsWithTraffic * remaining / total : 0)
    }
}
