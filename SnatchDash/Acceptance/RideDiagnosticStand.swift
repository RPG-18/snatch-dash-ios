#if DEBUG
    import CoreLocation
    import Foundation
    import ThorMapKit

    @MainActor
    final class RideDiagnosticStand: RideLocationProviding {
        nonisolated static let name = "Локальный стенд"
        nonisolated static let origin = GeoPoint(latitude: 0, longitude: 0)
        private nonisolated static let corner = GeoPoint(latitude: 0.001, longitude: 0)
        nonisolated static let approach = GeoPoint(latitude: 0.0009, longitude: 0)
        nonisolated static let right = GeoPoint(latitude: 0.001, longitude: 0.0005)
        nonisolated static let left = GeoPoint(latitude: 0.001, longitude: -0.0005)
        let authorization = CLAuthorizationStatus.authorizedWhenInUse
        let accuracy = CLAccuracyAuthorization.fullAccuracy
        var onEvent: (@MainActor (RideLocationEvent) -> Void)?
        private var position = RideDiagnosticStand.origin
        private var refresh: Task<Void, Never>?

        func requestAccess() { onEvent?(.authorizationChanged) }

        func start() {
            refresh?.cancel()
            move(to: Self.origin)
            refresh = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { return }
                    self.emit()
                }
            }
        }

        func stop() {
            refresh?.cancel()
            refresh = nil
            onEvent = nil
        }

        func move(to point: GeoPoint) {
            position = point
            emit()
        }

        private func emit() {
            onEvent?(
                .sample(
                    RideLocationSample(
                        coordinate: .init(latitude: position.latitude, longitude: position.longitude),
                        horizontalAccuracy: 5, speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil,
                        measuredAt: DashTiming.continuous.now())))
        }

        nonisolated static func routes(
            from _: GeoPoint, to goal: GeoPoint, alternatives _: Int
        ) async throws -> [RideRoute] {
            guard goal == right || goal == left else { return [] }
            let start = RideRoute.Section(
                segment: 0, fraction: 0, endSegment: 0, turn: .straight, roadName: nil, roundaboutExit: nil)
            let turn = RideRoute.Section(
                segment: 1, fraction: 0, endSegment: 1, turn: goal == right ? .right : .left,
                roadName: nil, roundaboutExit: nil)
            guard
                let route = RideRoute(
                    geometry: [origin, corner, goal], sections: [start, turn], traffic: [.free, .free],
                    providerMeters: RideRoute.distance(origin, corner) + RideRoute.distance(corner, goal),
                    secondsWithTraffic: 40)
            else { return [] }
            return [route]
        }

        nonisolated static func connection() -> DashConnection {
            DashConnection(
                services: .init(
                    join: { _, _ in },
                    link: { ssid in
                        try DashLink(
                            ssid: ssid, interfaceName: "lo0", interfaceIndex: 1,
                            address: "127.0.0.1", netmask: "255.0.0.0")
                    },
                    open: { _ in await RideStandSession().handle() }))
        }
    }

    // Exercise the real video pipeline up to the destination boundary, with no wire or remote display.
    private actor RideStandSession {
        private let events = AsyncStream<DashSessionHandle.Signal>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private var closed = false
        private var projecting = false
        private var configured = false
        private var receiving = false
        private var paused = false

        func handle() -> DashSessionHandle {
            DashSessionHandle(
                run: {}, close: { _ in await self.close() }, events: { self.events.stream },
                setTrafficPaused: { await self.pause($0) }, updateMedia: { _ in },
                video: DashVideoDestination(
                    start: { try await self.start() }, stop: { await self.stop() },
                    configure: { await self.configure($0) }, enqueue: { _ in await self.enqueue() }))
        }

        private func start() throws {
            guard !closed else { throw DashVideoError.destinationUnavailable }
            projecting = true
        }

        private func stop() {
            projecting = false
            configured = false
            if receiving { events.continuation.yield(.projection(false)) }
            receiving = false
        }

        private func close() {
            stop()
            closed = true
            events.continuation.finish()
        }

        private func pause(_ value: Bool) { paused = value }

        private func configure(_ data: Data) -> Bool {
            configured = projecting && !closed && !data.isEmpty
            return configured
        }

        private func enqueue() -> K1GProjectionEnqueueResult {
            guard !closed else { return .closed }
            guard projecting else { return .notProjecting }
            guard configured else { return .notReady }
            if paused { return .queueFull }
            if !receiving {
                receiving = true
                events.continuation.yield(.projection(true))
            }
            return .accepted
        }
    }
#endif
