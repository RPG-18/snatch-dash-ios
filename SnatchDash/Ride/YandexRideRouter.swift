import Foundation
import ThorMapKit
import YandexMapsMobile

@MainActor
final class YandexRideRouter {
    enum Failure: Error, Equatable {
        case missingKey, provider
    }

    static let shared = YandexRideRouter()

    private struct ResultData: Sendable {
        let geometry: [GeoPoint]
        let sections: [RideRoute.Section]
        let traffic: [RideRoute.Traffic]
        let meters: Double
        let secondsWithTraffic: Double

        init(_ route: YMKDrivingRoute) {
            geometry = route.geometry.points.map { GeoPoint(latitude: $0.latitude, longitude: $0.longitude) }
            sections = route.sections.map { section in
                let annotation = section.metadata.annotation
                return RideRoute.Section(
                    segment: Int(section.geometry.begin.segmentIndex), fraction: section.geometry.begin.segmentPosition,
                    endSegment: Int(section.geometry.end.segmentIndex), turn: .init(annotation.action),
                    roadName: annotation.toponym,
                    roundaboutExit: annotation.actionMetadata?.leaveRoundaboutMetadata.map { Int($0.exitNumber) })
            }
            traffic = route.jamSegments.map { .init($0.jamType) }
            let weight = route.metadata.weight
            meters = weight.distance.value
            secondsWithTraffic = weight.timeWithTraffic.value
        }

        func mapped() -> RideRoute? {
            RideRoute(
                geometry: geometry, sections: sections, traffic: traffic,
                providerMeters: meters, secondsWithTraffic: secondsWithTraffic)
        }
    }

    @MainActor
    private final class Pending {
        private var session: YMKDrivingSession?
        private var continuation: CheckedContinuation<[ResultData], any Error>?

        func start(
            router: YMKDrivingRouter, points: [YMKRequestPoint], count: Int,
            continuation: CheckedContinuation<[ResultData], any Error>
        ) {
            self.continuation = continuation
            let options = YMKDrivingOptions()
            options.routesCount = NSNumber(value: count)
            options.annotationLanguage = NSNumber(value: YMKAnnotationLanguage.english.rawValue)
            let session = router.requestRoutes(with: points, drivingOptions: options, vehicleOptions: .init()) {
                [weak self] routes, error in
                // MapKit's native callbacks and session methods run on the main thread.
                MainActor.assumeIsolated { self?.receive(routes, failed: error != nil) }
            }
            // Some SDK errors can complete the handler before requestRoutes returns.
            guard self.continuation != nil else { return }
            self.session = session
        }

        func cancel() { finish(.failure(CancellationError()), cancelSession: true) }

        private func receive(_ routes: [YMKDrivingRoute]?, failed: Bool) {
            guard continuation != nil else { return }
            if failed {
                finish(.failure(Failure.provider))
            } else {
                finish(.success(routes?.map(ResultData.init) ?? []))
            }
        }

        private func finish(_ result: Result<[ResultData], any Error>, cancelSession: Bool = false) {
            guard let continuation else { return }
            self.continuation = nil
            let session = self.session
            self.session = nil
            if cancelSession { session?.cancel() }
            continuation.resume(with: result)
        }
    }

    private var router: YMKDrivingRouter?

    func routes(from: GeoPoint, to: GeoPoint, count: Int) async throws -> [RideRoute] {
        try Task.checkCancellation()
        let router = try nativeRouter()
        let points = [from, to].map { point in
            YMKRequestPoint(
                point: YMKPoint(latitude: point.latitude, longitude: point.longitude), type: .waypoint,
                pointContext: nil, drivingArrivalPointId: nil, indoorLevelId: nil)
        }
        let request = Pending()
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                request.start(router: router, points: points, count: count, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in request.cancel() }
        }
        try Task.checkCancellation()
        let routes = await Self.map(response)
        try Task.checkCancellation()
        return routes
    }

    private func nativeRouter() throws -> YMKDrivingRouter {
        if let router { return router }
        guard let key = Bundle.main.object(forInfoDictionaryKey: "YandexMapKitAPIKey") as? String, !key.isEmpty else {
            throw Failure.missingKey
        }
        YMKMapKit.sharedInstance().onStart()
        let router = YMKDirectionsFactory.instance().createDrivingRouter(withType: .online)
        self.router = router
        return router
    }

    @concurrent private static func map(_ data: [ResultData]) async -> [RideRoute] {
        data.compactMap { $0.mapped() }
    }
}

extension RideRoute.Turn {
    private static let byAction: [YMKDrivingAction: Self] = [
        .straight: .straight, .slightLeft: .slightLeft, .slightRight: .slightRight,
        .left: .left, .right: .right, .hardLeft: .hardLeft, .hardRight: .hardRight,
        .forkLeft: .forkLeft, .forkRight: .forkRight, .uturnLeft: .uturnLeft, .uturnRight: .uturnRight,
        .enterRoundabout: .enterRoundabout, .leaveRoundabout: .leaveRoundabout,
        .boardFerry: .boardFerry, .leaveFerry: .leaveFerry, .exitLeft: .exitLeft, .exitRight: .exitRight,
        .finish: .finish, .waypoint: .waypoint,
    ]

    fileprivate init(_ action: YMKDrivingAction) { self = Self.byAction[action] ?? .straight }
}

extension RideRoute.Traffic {
    fileprivate init(_ traffic: YMKJamType) {
        self =
            switch traffic {
            case .blocked: .blocked
            case .free: .free
            case .light: .light
            case .hard: .hard
            case .veryHard: .veryHard
            case .unknown: .unknown
            @unknown default: .unknown
            }
    }
}
