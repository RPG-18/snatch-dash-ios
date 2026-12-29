import Foundation
import ThorMapKit

struct RideOffRouteSeries {
    private var start: Duration?
    private var last: (point: GeoPoint, measuredAt: Duration)?

    mutating func record(_ sample: RideLocationSample, match: TrackingMatch) -> Bool {
        guard match == .offRoute else {
            reset()
            return false
        }
        let time = sample.measuredAt
        let point = GeoPoint(latitude: sample.coordinate.latitude, longitude: sample.coordinate.longitude)
        if let last {
            guard time > last.measuredAt else { return false }
            if time - last.measuredAt > .seconds(RideLocationSample.maximumAge) {
                reset()
            } else if point == last.point {
                return false
            }
        }
        if start == nil { start = time }
        last = (point, time)
        return start.map { time - $0 >= .seconds(5) } ?? false
    }

    mutating func reset() {
        start = nil
        last = nil
    }
}

struct RideReroutePolicy {
    private static let minimum = Duration.seconds(15)
    private var interval = minimum
    private(set) var notBefore: Duration
    private(set) var lastStart: Duration?
    private var lastOrigin: GeoPoint?

    init(now: Duration, previousStart: Duration?) {
        notBefore = previousStart.map { max(now, $0 + Self.minimum) } ?? now
    }

    mutating func start(at now: Duration, from origin: GeoPoint) -> Bool {
        guard now >= notBefore, origin != lastOrigin else { return false }
        lastStart = now
        lastOrigin = origin
        return true
    }

    mutating func failed() {
        guard let lastStart else { return }
        interval = min(.seconds(60), interval * 2)
        notBefore = lastStart + interval
    }
}
