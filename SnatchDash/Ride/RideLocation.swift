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

enum RideLocationEvent: Sendable {
    #if DEBUG
        case locationCallback
    #endif
    case authorizationChanged
    case sample(speed: Double, timestamp: Date)
    case unavailable
    case denied
    case failed
}

@MainActor
final class RideLocation: NSObject, RideLocationProviding, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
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
        manager.delegate = nil
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }

    // Core Location delivers callbacks on the run loop where the manager was created.
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { onEvent?(.authorizationChanged) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        #if DEBUG
            MainActor.assumeIsolated { onEvent?(.locationCallback) }
        #endif
        guard let last = locations.last, last.horizontalAccuracy.isFinite, last.horizontalAccuracy >= 0,
            last.speed.isFinite, last.speed >= 0
        else {
            MainActor.assumeIsolated { onEvent?(.unavailable) }
            return
        }
        let event = RideLocationEvent.sample(speed: last.speed, timestamp: last.timestamp)
        MainActor.assumeIsolated { onEvent?(event) }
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
