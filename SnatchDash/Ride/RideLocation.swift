import CoreLocation
import Foundation

@MainActor
protocol RideLocationProviding: AnyObject {
    var authorization: CLAuthorizationStatus { get }
    var accuracy: CLAccuracyAuthorization { get }
    var onEvent: (@MainActor (RideLocationEvent) -> Void)? { get set }
    func requestAccess()
    func start()
    func stop()
}

struct RideLocationSample: Sendable {
    static let maximumAge: TimeInterval = 5

    let coordinate: CLLocationCoordinate2D
    let horizontalAccuracy: Double
    let speed: Double?
    let speedAccuracy: Double?
    let course: Double?
    let courseAccuracy: Double?
    let measuredAt: Duration
}

enum RideLocationEvent: Sendable {
    #if DEBUG
        case locationCallback
    #endif
    case authorizationChanged
    case sample(RideLocationSample)
    case unavailable
    case denied
    case failed
}

@MainActor
final class RideLocation: NSObject, RideLocationProviding, CLLocationManagerDelegate {
    private struct AcceptedFix: Hashable {
        let timestamp: Date
        let latitude: Double
        let longitude: Double
        let horizontalAccuracy: Double
        let altitude: UInt64
        let verticalAccuracy: UInt64
        let speed: UInt64
        let speedAccuracy: UInt64
        let course: UInt64
        let courseAccuracy: UInt64

        init(_ location: CLLocation, at timestamp: Date) {
            self.timestamp = timestamp
            latitude = location.coordinate.latitude
            longitude = location.coordinate.longitude
            horizontalAccuracy = location.horizontalAccuracy
            // Missing measurements can be NaN; retain their raw bits for exact replay detection.
            altitude = location.altitude.bitPattern
            verticalAccuracy = location.verticalAccuracy.bitPattern
            speed = location.speed.bitPattern
            speedAccuracy = location.speedAccuracy.bitPattern
            course = location.course.bitPattern
            courseAccuracy = location.courseAccuracy.bitPattern
        }
    }

    private let manager = CLLocationManager()
    private var receipt: (wall: Date, monotonic: Duration)?
    private var latest: (wall: Date, monotonic: Duration)?
    // Wall-clock corrections can replay any fix in this ride, not only the most recent ones.
    private var acceptedFixes: Set<AcceptedFix> = []
    var onEvent: (@MainActor (RideLocationEvent) -> Void)?
    var authorization: CLAuthorizationStatus { manager.authorizationStatus }
    var accuracy: CLAccuracyAuthorization { manager.accuracyAuthorization }

    override init() {
        super.init()
        manager.delegate = self
    }

    func requestAccess() {
        manager.requestWhenInUseAuthorization()
    }

    func start() {
        manager.activityType = .automotiveNavigation
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.startUpdatingLocation()
    }

    func stop() {
        onEvent = nil
        acceptedFixes.removeAll()
        manager.delegate = nil
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }

    // Core Location delivers callbacks on the run loop where the manager was created.
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { onEvent?(.authorizationChanged) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            receive(locations, wall: .now, now: DashTiming.continuous.now())
        }
    }

    func receive(_ locations: [CLLocation], wall: Date, now: Duration) {
        #if DEBUG
            onEvent?(.locationCallback)
        #endif
        if let receipt {
            let elapsed: Duration = now - receipt.monotonic
            let parts = elapsed.components
            let elapsedSeconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            if abs(wall.timeIntervalSince(receipt.wall) - elapsedSeconds) >= 1 || latest.map({ $0.wall > wall }) == true
            {
                // A wall-clock correction changes date ordering but not the last delivered monotonic instant.
                latest?.wall = .distantPast
                self.receipt = (wall, now)
            }
        } else {
            receipt = (wall, now)
        }
        for location in locations {
            guard let onEvent else { break }
            let timestamp = location.timestamp
            let age = wall.timeIntervalSince(timestamp)
            guard (0...RideLocationSample.maximumAge).contains(age),
                CLLocationCoordinate2DIsValid(location.coordinate),
                location.horizontalAccuracy.isFinite, location.horizontalAccuracy >= 0
            else { continue }
            let measuredAt = now - .seconds(age)
            if let latest, timestamp <= latest.wall || measuredAt <= latest.monotonic { continue }
            guard acceptedFixes.insert(AcceptedFix(location, at: timestamp)).inserted else { continue }
            latest = (timestamp, measuredAt)
            let speed = Self.validMeasurement(location.speed)
            let course = (0..<360).contains(location.course) ? location.course : nil
            onEvent(
                .sample(
                    RideLocationSample(
                        coordinate: location.coordinate, horizontalAccuracy: location.horizontalAccuracy,
                        speed: speed, speedAccuracy: speed == nil ? nil : Self.validMeasurement(location.speedAccuracy),
                        course: course,
                        courseAccuracy: course == nil ? nil : Self.validMeasurement(location.courseAccuracy),
                        measuredAt: measuredAt)))
        }
    }

    private static func validMeasurement(_ value: Double) -> Double? {
        value.isFinite && value >= 0 ? value : nil
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        let event: RideLocationEvent
        switch (error as? CLError)?.code {
        case .locationUnknown: event = .unavailable
        case .denied: event = .denied
        default: event = .failed
        }
        MainActor.assumeIsolated { onEvent?(event) }
    }
}
