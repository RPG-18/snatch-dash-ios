import Foundation
import ThorMapKit
import os

actor RideNavigation {
    enum Mode: String, Sendable { case idle, freeRide, routing, unavailable, following, rerouting, arrived }
    enum RouteFailure: Error, Equatable { case noRoute, unavailable, timeout }

    struct Position: Sendable {
        let sample: RideLocationSample
        let reducedAccuracy: Bool

        func isFresh(at instant: Duration) -> Bool {
            let age = instant - sample.measuredAt
            return age >= .zero && age <= .seconds(RideLocationSample.maximumAge)
        }
    }

    struct Alternatives: Sendable {
        let request: UUID
        let routes: [RideRoute]
    }

    enum Guidance: Sendable {
        case idle, freeRide, awaitingPosition, choosing(Alternatives), rerouting, arrived
        case requesting(UUID, rerouting: Bool), preparing(rerouting: Bool)
        case unavailable(RouteFailure, rerouting: Bool)
        case following(RideRoute)

        var mode: Mode {
            switch self {
            case .idle: .idle
            case .freeRide: .freeRide
            case .awaitingPosition, .choosing: .routing
            case .requesting(_, let automatic), .preparing(let automatic): automatic ? .rerouting : .routing
            case .rerouting: .rerouting
            case .unavailable: .unavailable
            case .following: .following
            case .arrived: .arrived
            }
        }
    }

    struct Presentation: Sendable {
        var guidance: Guidance = .idle
        var position: Position?
        var progress: RideRouteTracker.Progress?
        var sceneGeneration = DashCodecGeneration()
        var maneuverGeneration = DashCodecGeneration()
        var currentVoice: RideVoiceCue?
        var destinationTitle = ""
        var mode: Mode { guidance.mode }

        mutating func recordProgress(_ progress: RideRouteTracker.Progress?) {
            let geometryChanged = self.progress?.geometry.version != progress?.geometry.version
            let maneuverChanged = geometryChanged || self.progress?.nextManeuverIndex != progress?.nextManeuverIndex
            if maneuverChanged {
                maneuverGeneration.invalidate()
                maneuverGeneration = DashCodecGeneration()
            }
            if let currentVoice, case .turn(let phase, _, _) = currentVoice.content,
                maneuverChanged || progress.flatMap({ RideVoiceCues.phase(for: $0.metersToManeuver) }) != phase
            {
                self.currentVoice = nil
            }
            if geometryChanged {
                sceneGeneration.invalidate()
                sceneGeneration = DashCodecGeneration()
            }
            self.progress = progress
        }
    }

    enum Command: Sendable {
        case setDestination(GeoPoint, title: String = "")
        case select(request: UUID, index: Int)
        case retry
        case cancel
    }

    enum Input: Sendable {
        case measurement(RideLocationSample, reducedAccuracy: Bool)
        case unavailable
        case command(Command)
    }

    typealias RouteProvider = @Sendable (GeoPoint, GeoPoint, Int) async throws -> [RideRoute]

    private let published = OSAllocatedUnfairLock(initialState: Presentation())
    private var lastMeasurement: Duration?
    private var guidance = Guidance.idle
    private var stopped = false
    private var destination: GeoPoint?
    private var destinationTitle = ""
    private var request: Task<Void, Never>?
    private var requestDeadline: Duration?
    private var timeout: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var preparing: UUID?
    private var routeEngine: ThorMapEngine?
    private var tracker: RideRouteTracker?
    private var voiceCues = RideVoiceCues()
    private var progressExpiry: Task<Void, Never>?
    private var voiceObserver: AsyncStream<RideVoiceEvent>.Continuation?
    private var offRoute = RideOffRouteSeries()
    private var reroute: RideReroutePolicy?
    private var lastRerouteStart: Duration?
    private var observers: [UUID: AsyncStream<Guidance>.Continuation] = [:]
    #if DEBUG
        private var diagnostics: (@Sendable (Mode) -> Void)?
    #endif
    private let timing: DashTiming
    private let provider: RouteProvider

    init(
        timing: DashTiming = .continuous, voiceObserver: AsyncStream<RideVoiceEvent>.Continuation? = nil,
        provider: @escaping RouteProvider = { try await YandexRideRouter.shared.routes(from: $0, to: $1, count: $2) }
    ) {
        self.timing = timing
        self.provider = provider
        self.voiceObserver = voiceObserver
    }

    #if DEBUG
        func setDiagnosticObserver(_ observer: (@Sendable (Mode) -> Void)?) { diagnostics = observer }
    #endif

    func start() {
        guard guidance.mode == .idle, !stopped else { return }
        setGuidance(.freeRide)
    }

    func receive(_ input: Input) {
        guard guidance.mode != .idle else { return }
        switch input {
        case let .measurement(sample, reducedAccuracy):
            if let lastMeasurement, sample.measuredAt <= lastMeasurement { return }
            lastMeasurement = sample.measuredAt
            let position = Position(sample: sample, reducedAccuracy: reducedAccuracy)
            updatePosition(position)
        case .unavailable:
            offRoute.reset()
            published.withLock {
                $0.position = nil
                $0.recordProgress(nil)
            }
            updateProgressExpiry(hasProgress: false)
            voiceObserver?.yield(.clear)
        case .command(let command):
            apply(command)
        }
    }

    func stop() {
        stopped = true
        invalidateRequest()
        revokeRoute()
        routeEngine = nil
        destination = nil
        destinationTitle = ""
        lastMeasurement = nil
        published.withLock { $0.position = nil }
        setGuidance(.idle)
        for observer in observers.values { observer.finish() }
        observers.removeAll()
        voiceObserver?.finish()
        voiceObserver = nil
    }

    func voiceEvents() -> AsyncStream<RideVoiceEvent> {
        let (events, observer) = AsyncStream<RideVoiceEvent>.makeStream()
        voiceObserver?.finish()
        voiceObserver = stopped ? nil : observer
        if stopped { observer.finish() }
        return events
    }

    nonisolated func isCurrent(_ cue: RideVoiceCue) -> Bool {
        let view = presentation(at: timing.now())
        guard view.currentVoice == cue else { return false }
        if case .maneuver = cue.context { return view.progress != nil }
        return true
    }

    func guidanceUpdates() -> AsyncStream<Guidance> {
        // Mode changes are infrequent and arrival must survive the immediately following free-ride state.
        let (values, observer) = AsyncStream<Guidance>.makeStream()
        observer.yield(guidance)
        guard !stopped else {
            observer.finish()
            return values
        }
        let id = UUID()
        observers[id] = observer
        observer.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return values
    }

    nonisolated func presentation(at instant: Duration) -> Presentation {
        var value = published.withLock { $0 }
        if let position = value.position, !position.isFresh(at: instant) {
            value.position = nil
            value.progress = nil
        }
        return value
    }

    nonisolated func dashGuidance(at date: Date) -> K1GGuidanceSnapshot? {
        let view = presentation(at: timing.now())
        guard case .following(let route) = view.guidance, let progress = view.progress else { return nil }
        return K1GGuidanceSnapshot(
            maneuver: route.maneuvers[progress.nextManeuverIndex], destinationTitle: view.destinationTitle,
            metersToManeuver: progress.metersToManeuver, metersRemaining: progress.metersRemaining,
            secondsRemaining: progress.secondsRemaining, now: date, lifetime: view.maneuverGeneration)
    }

    nonisolated func sceneGeneration() -> DashCodecGeneration { published.withLock { $0.sceneGeneration } }

    nonisolated func guidanceAbsenceLifetime() -> DashCodecGeneration? {
        published.withLock {
            guard $0.mode != .idle, $0.progress == nil else { return nil }
            return $0.maneuverGeneration
        }
    }

    func mapEngine() throws -> ThorMapEngine {
        if let routeEngine { return routeEngine }
        let engine = try ThorMapEngine()
        routeEngine = engine
        return engine
    }

    func mapScene() throws -> RideProjectionScene {
        let instant = timing.now()
        let timestamp = MapTimestamp.now()
        let view = presentation(at: instant)
        if view.progress == nil { _ = expireProgress(at: instant) }
        let matched = try renderTracking(at: instant)
        let state: NavigationState
        if let tracker, let destination, matched?.match == .matched, let progress = matched?.progress {
            state = .following(
                route: tracker.geometry, progress: progress, traffic: tracker.traffic, destination: destination)
        } else {
            state = .freeRide
        }
        return RideProjectionScene(
            generation: sceneGeneration(), timestamp: timestamp, navigation: state,
            rider: RideProjectionScene.rider(view.position, matched: matched, at: instant, timestamp: timestamp))
    }

    func renderTracking(at instant: Duration) throws -> ThorMapKit.Presentation? {
        guard presentation(at: instant).progress != nil else { return nil }
        return try tracker?.presentation(at: instant)
    }

    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }

    private func setGuidance(_ next: Guidance, progress: RideRouteTracker.Progress? = nil) {
        guidance = next
        published.withLock { [destinationTitle] in
            $0.guidance = next
            $0.destinationTitle = destinationTitle
            $0.recordProgress(progress)
        }
        updateProgressExpiry(hasProgress: progress != nil)
        #if DEBUG
            diagnostics?(next.mode)
        #endif
        for observer in observers.values { observer.yield(next) }
    }

    private func apply(_ command: Command) {
        switch command {
        case .setDestination(let goal, let title):
            invalidateRequest()
            revokeRoute()
            reroute = nil
            lastRerouteStart = nil
            destination = goal
            destinationTitle = title
            requestRoutes()
        case let .select(id, index):
            guard case .choosing(let alternatives) = guidance, alternatives.request == id,
                alternatives.routes.indices.contains(index)
            else { return }
            prepareFollowing(alternatives.routes[index])
        case .retry:
            guard case .unavailable(_, rerouting: false) = guidance else { return }
            requestRoutes()
        case .cancel:
            invalidateRequest()
            revokeRoute()
            reroute = nil
            lastRerouteStart = nil
            destination = nil
            destinationTitle = ""
            setGuidance(.freeRide)
        }
    }

    private func prepareFollowing(_ route: RideRoute) {
        do {
            let engine = try mapEngine()
            let token = UUID()
            preparing = token
            setGuidance(.preparing(rerouting: reroute != nil))
            preparation = Task { [weak self] in
                do {
                    let geometry = try await engine.makeRoute(route.geometry)
                    let traffic =
                        route.traffic.count == geometry.segmentCount
                        ? try await geometry.makeTraffic(revision: 1, segments: route.traffic.map(\.mapColor)) : nil
                    try Task.checkCancellation()
                    await self?.accept(route, geometry: geometry, traffic: traffic, token: token)
                } catch {
                    await self?.failPreparation(token)
                }
            }
        } catch {
            routeFailed(.unavailable)
        }
    }

    private func accept(_ route: RideRoute, geometry: MapRoute, traffic: RouteTraffic?, token: UUID) {
        guard token == preparing else { return }
        do {
            let now = timing.now()
            tracker = try RideRouteTracker(route: route, geometry: geometry, traffic: traffic, rideTime: now)
            preparing = nil
            preparation = nil
            reroute = nil
            let position = presentation(at: now).position
            let assessment = position.flatMap(track)
            setGuidance(.following(route), progress: assessment?.progress)
            if let position { applyAssessment(assessment, to: position) }
        } catch {
            failPreparation(token)
        }
    }

    private func failPreparation(_ token: UUID) {
        guard token == preparing else { return }
        preparing = nil
        preparation = nil
        routeFailed(.unavailable)
    }

    static func isArrival(remaining: Double, distanceToGoal: Double) -> Bool {
        remaining <= 25 && distanceToGoal <= 25
    }

    private func checkArrival(_ position: Position, progress: RideRouteTracker.Progress) {
        guard let endpoint = tracker?.route.geometry.last else { return }
        let coordinate = position.sample.coordinate
        let current = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let distance = RideRoute.distance(current, endpoint)
        guard Self.isArrival(remaining: progress.metersRemaining, distanceToGoal: distance) else { return }
        invalidateRequest()
        revokeRoute()
        reroute = nil
        lastRerouteStart = nil
        self.destination = nil
        destinationTitle = ""
        setGuidance(.arrived)
        announce(RideVoiceCue(context: .arrival(UUID()), content: .arrived))
        setGuidance(.freeRide)
    }

    private func updatePosition(_ position: Position) {
        let assessment = track(position)
        _ = expireProgress(at: timing.now())
        let withdrewVoice = published.withLock { state in
            let previous = state.currentVoice
            state.position = position
            state.recordProgress(assessment?.progress)
            return previous != nil && state.currentVoice == nil
        }
        updateProgressExpiry(hasProgress: assessment?.progress != nil)
        if withdrewVoice { voiceObserver?.yield(.clear) }
        applyAssessment(assessment, to: position)
    }

    private func applyAssessment(_ assessment: RideRouteTracker.Assessment?, to position: Position) {
        if let progress = assessment?.progress { updateGuidance(position, progress: progress) }
        if tracker != nil, offRoute.record(position.sample, match: assessment?.match ?? .unavailable) {
            revokeRoute()
            reroute = RideReroutePolicy(now: timing.now(), previousStart: lastRerouteStart)
            setGuidance(.rerouting)
        }
        switch guidance {
        case .awaitingPosition, .rerouting: requestRoutes()
        case .unavailable(_, rerouting: true): requestRoutes()
        default: break
        }
    }

    private func updateProgressExpiry(hasProgress: Bool) {
        guard hasProgress else {
            progressExpiry?.cancel()
            progressExpiry = nil
            return
        }
        guard progressExpiry == nil else { return }
        progressExpiry = Task { [weak self, timing] in
            while !Task.isCancelled, let deadline = self?.progressDeadline() {
                let remaining = deadline - timing.now()
                do {
                    if remaining > .zero { try await timing.sleep(remaining) }
                    try Task.checkCancellation()
                } catch {
                    return
                }
                if await self?.expireProgress(at: timing.now()) != false { return }
            }
        }
    }

    private nonisolated func progressDeadline() -> Duration? {
        published.withLock { state in
            guard state.progress != nil, let position = state.position else { return nil }
            return position.sample.measuredAt + .seconds(RideLocationSample.maximumAge) + .nanoseconds(1)
        }
    }

    private func expireProgress(at now: Duration) -> Bool {
        guard let deadline = progressDeadline(), now >= deadline else { return false }
        published.withLock { $0.recordProgress(nil) }
        updateProgressExpiry(hasProgress: false)
        voiceObserver?.yield(.clear)
        return true
    }

    private func updateGuidance(_ position: Position, progress: RideRouteTracker.Progress) {
        checkArrival(position, progress: progress)
        guard let tracker else { return }
        let maneuver = tracker.route.maneuvers[progress.nextManeuverIndex]
        if let cue = voiceCues.next(
            version: progress.geometry.version, index: progress.nextManeuverIndex, turn: maneuver.turn,
            roundaboutExit: maneuver.roundaboutExit, distance: progress.metersToManeuver)
        {
            announce(cue)
        }
    }

    private func announce(_ cue: RideVoiceCue) {
        published.withLock { $0.currentVoice = cue }
        voiceObserver?.yield(.announce(cue))
    }

    private func track(_ position: Position) -> RideRouteTracker.Assessment? {
        guard position.isFresh(at: timing.now()) else { return nil }
        return try? tracker?.update(position.sample)
    }

    private func revokeRoute() {
        preparing = nil
        preparation?.cancel()
        preparation = nil
        tracker = nil
        offRoute.reset()
        voiceCues.reset()
        published.withLock { [stopped] in
            $0.recordProgress(nil)
            $0.currentVoice = nil
            if stopped {
                $0.guidance = .idle
                $0.maneuverGeneration.invalidate()
            }
        }
        voiceObserver?.yield(.clear)
    }

    private func requestRoutes() {
        guard let destination else { return }
        let now = timing.now()
        guard let location = presentation(at: now).position?.sample.coordinate else {
            if reroute == nil { setGuidance(.awaitingPosition) }
            return
        }
        let origin = GeoPoint(latitude: location.latitude, longitude: location.longitude)
        if reroute != nil {
            guard reroute?.start(at: now, from: origin) == true else { return }
            lastRerouteStart = now
        }
        let id = UUID()
        let expiry = now + .seconds(30)
        requestDeadline = expiry
        setGuidance(.requesting(id, rerouting: reroute != nil))
        request = Task { [weak self, provider] in
            do {
                let routes = try await provider(origin, destination, 3)
                await self?.complete(id, result: .success(routes))
            } catch {
                await self?.complete(id, result: .failure(.unavailable))
            }
        }
        timeout = Task { [weak self, timing] in
            do {
                let remaining = expiry - timing.now()
                if remaining > .zero { try await timing.sleep(remaining) }
                try Task.checkCancellation()
                await self?.complete(id, result: .failure(.timeout))
            } catch is CancellationError {
                return
            } catch {
                await self?.complete(id, result: .failure(.unavailable))
            }
        }
    }

    func complete(_ id: UUID, result: Result<[RideRoute], RouteFailure>) {
        guard case .requesting(let current, _) = guidance, id == current, let deadline = requestDeadline else { return }
        let result = timing.now() >= deadline ? .failure(.timeout) : result
        if case .failure(.timeout) = result { request?.cancel() }
        request = nil
        requestDeadline = nil
        timeout?.cancel()
        timeout = nil
        switch result {
        case .success(let routes):
            if let first = routes.first {
                if reroute != nil {
                    prepareFollowing(first)
                } else {
                    setGuidance(.choosing(Alternatives(request: id, routes: routes)))
                }
            } else {
                routeFailed(.noRoute)
            }
        case .failure(let failure):
            routeFailed(failure)
        }
    }

    private func routeFailed(_ failure: RouteFailure) {
        reroute?.failed()
        setGuidance(.unavailable(failure, rerouting: reroute != nil))
    }

    private func invalidateRequest() {
        request?.cancel()
        request = nil
        requestDeadline = nil
        timeout?.cancel()
        timeout = nil
    }
}
