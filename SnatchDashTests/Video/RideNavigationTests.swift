import Foundation
import Testing
import ThorMapKit

@testable import SnatchDash

@Suite(.timeLimit(.minutes(1))) struct RideNavigationTests {
    private let start = GeoPoint(latitude: 1, longitude: 2)
    private let destination = GeoPoint(latitude: 1, longitude: 2.01)

    @Test func waitsForPositionAndExplicitAlternativeSelection() async throws {
        let clock = ConnectionTestClock()
        let provider = RouteProbe()
        let navigation = makeNavigation(clock, provider)
        await navigation.start()
        var updates = await navigation.guidanceUpdates().makeAsyncIterator()
        _ = await updates.next()
        var calls = provider.calls.makeAsyncIterator()

        await navigation.receive(.command(.setDestination(destination, title: "Test destination")))
        guard case .awaitingPosition = await updates.next() else {
            Issue.record("Expected the request to wait for the first fix")
            return
        }
        await navigation.receive(.measurement(sample(at: clock.timing.now()), reducedAccuracy: false))
        let call = try #require(await calls.next())
        #expect(call.origin == start && call.goal == destination)
        let first = try route(to: destination, traffic: .hard, seconds: 100)
        let second = try route(to: .init(latitude: 1.01, longitude: 2.01), traffic: .free, seconds: 120)
        await provider.succeed(call.id, with: [first, second])
        let options = try await choices(from: &updates)
        #expect(navigation.presentation(at: .zero).mode == .routing)
        #expect(options.routes.map(\.secondsWithTraffic) == [100, 120])
        #expect(navigation.dashGuidance(at: clock.timing.date()) == nil)

        await navigation.receive(.command(.select(request: UUID(), index: 1)))
        await navigation.receive(.command(.select(request: options.request, index: 2)))
        #expect(navigation.presentation(at: .zero).mode == .routing)
        await navigation.receive(.command(.select(request: options.request, index: 1)))
        let selected = try await following(from: &updates)
        #expect(selected.geometry == second.geometry)
        #expect(selected.traffic == [.free])
        #expect(selected.secondsWithTraffic == 120)
        let guidance = try #require(navigation.dashGuidance(at: clock.timing.date()))
        #expect(guidance.title == "Test destination")
        #expect(guidance.navigation.maneuver == 0x00)
        await navigation.receive(.command(.cancel))
        #expect(!guidance.lifetime.isValid)
        #expect(navigation.dashGuidance(at: clock.timing.date()) == nil)
        #expect(navigation.presentation(at: .zero).mode == .freeRide)
        #expect(navigation.presentation(at: .zero).position != nil)
        await navigation.stop()
    }

    @Test func emptyResponseAndTimeoutAllowRetryWithoutAnExpiredOrigin() async throws {
        let clock = ConnectionTestClock()
        let provider = RouteProbe()
        let navigation = makeNavigation(clock, provider)
        await navigation.start()
        var updates = await navigation.guidanceUpdates().makeAsyncIterator()
        var calls = provider.calls.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        await navigation.receive(.measurement(sample(at: .zero), reducedAccuracy: false))
        await navigation.receive(.command(.setDestination(destination)))
        let first = try #require(await calls.next())
        #expect(await sleeps.next() == .seconds(30))
        await provider.succeed(first.id, with: [])
        #expect(await failure(from: &updates) == .noRoute)
        await navigation.receive(.command(.retry))
        let retry = try #require(await calls.next())
        #expect(retry.goal == destination)
        #expect(await sleeps.next() == .seconds(30))
        clock.advance(.seconds(29))
        #expect(navigation.presentation(at: clock.timing.now()).mode == .routing)
        clock.advance(.seconds(1))
        #expect(await failure(from: &updates) == .timeout)
        await provider.succeed(retry.id, with: [try route(to: destination, traffic: .free, seconds: 100)])
        await navigation.receive(.command(.retry))
        guard case .awaitingPosition = navigation.presentation(at: clock.timing.now()).guidance else {
            Issue.record("Retry used a stale fix")
            return
        }
        await navigation.receive(.measurement(sample(at: clock.timing.now()), reducedAccuracy: false))
        let recovered = try #require(await calls.next())
        #expect(recovered.goal == destination)
        await provider.succeed(recovered.id, with: [try route(to: destination, traffic: .free, seconds: 100)])
        #expect(try await choices(from: &updates).routes.count == 1)
        await navigation.stop()
    }

    @Test(arguments: [false, true])
    func supersededResponseDoesNotChangeNewRequest(_ failed: Bool) async throws {
        let clock = ConnectionTestClock()
        let provider = RouteProbe()
        let navigation = makeNavigation(clock, provider)
        let oldRoute = try route(to: destination, traffic: .hard, seconds: 100)
        let newGoal = GeoPoint(latitude: 1.01, longitude: 2.01)
        let newRoute = try route(to: newGoal, traffic: .free, seconds: 120)
        await navigation.start()
        var updates = await navigation.guidanceUpdates().makeAsyncIterator()
        var calls = provider.calls.makeAsyncIterator()
        await navigation.receive(.measurement(sample(at: .zero), reducedAccuracy: false))
        await navigation.receive(.command(.setDestination(destination)))
        let first = try #require(await calls.next())
        let oldID = try #require(requestID(navigation.presentation(at: .zero).guidance))
        await navigation.receive(.command(.setDestination(newGoal)))
        let second = try #require(await calls.next())
        let newID = try #require(requestID(navigation.presentation(at: .zero).guidance))

        await navigation.complete(oldID, result: failed ? .failure(.unavailable) : .success([oldRoute]))
        #expect(requestID(navigation.presentation(at: .zero).guidance) == newID)
        #expect(second.goal == newGoal)
        await provider.succeed(first.id, with: [oldRoute])
        await provider.succeed(second.id, with: [newRoute])
        let options = try await choices(from: &updates)
        #expect(options.request == newID)
        #expect(options.routes.first?.geometry == newRoute.geometry)
        await navigation.stop()
    }

    enum DetourReset: CaseIterable, Sendable { case none, match, unavailable }

    @Test(arguments: DetourReset.allCases)
    func routeAcceptanceCountsItsFirstOffRouteFix(_ reset: DetourReset) async throws {
        let clock = ConnectionTestClock()
        let provider = RouteProbe()
        let navigation = makeNavigation(clock, provider)
        let selected = try route(to: destination, traffic: .free, seconds: 135)
        var calls = provider.calls.makeAsyncIterator()
        await navigation.start()
        var updates = await navigation.guidanceUpdates().makeAsyncIterator()
        await navigation.receive(.measurement(sample(at: .zero), reducedAccuracy: false))
        await navigation.receive(.command(.setDestination(destination)))
        let primary = try #require(await calls.next())
        await provider.succeed(primary.id, with: [selected])
        let options = try await choices(from: &updates)
        clock.advance(.seconds(1))
        let off = GeoPoint(latitude: 1.001, longitude: 2)
        await navigation.receive(.measurement(measured(off, time: clock.timing.now()), reducedAccuracy: false))
        await navigation.receive(.command(.select(request: options.request, index: 0)))
        _ = try await following(from: &updates)
        #expect(navigation.presentation(at: clock.timing.now()).progress == nil)

        clock.advance(.seconds(2))
        switch reset {
        case .none: break
        case .match: await navigation.receive(.measurement(sample(at: clock.timing.now()), reducedAccuracy: false))
        case .unavailable: await navigation.receive(.unavailable)
        }
        clock.advance(.seconds(3))
        let moved = GeoPoint(latitude: off.latitude, longitude: 2.0001)
        await navigation.receive(.measurement(measured(moved, time: clock.timing.now()), reducedAccuracy: false))
        let mode = navigation.presentation(at: clock.timing.now()).mode
        #expect(mode == (reset == .none ? .rerouting : .following))
        if mode == .rerouting, let call = await calls.next() {
            #expect(call.origin == moved)
            await provider.succeed(call.id, with: [])
        }
        await navigation.stop()
    }

    @Test func confirmedDetourAcceptsFirstNewRouteUsingLatestFix() async throws {
        let clock = ConnectionTestClock()
        let provider = RouteProbe()
        let navigation = makeNavigation(clock, provider)
        let selected = try route(to: destination, traffic: .hard, seconds: 135)
        let alternative = try route(to: destination, traffic: .light, seconds: 90)
        var calls = provider.calls.makeAsyncIterator()
        await navigation.start()
        var updates = await navigation.guidanceUpdates().makeAsyncIterator()
        await navigation.receive(.measurement(sample(at: .zero), reducedAccuracy: false))
        await navigation.receive(.command(.setDestination(destination)))
        let primary = try #require(await calls.next())
        await provider.succeed(primary.id, with: [alternative, selected])
        await navigation.receive(.command(.select(request: try await choices(from: &updates).request, index: 1)))
        #expect(try await following(from: &updates).secondsWithTraffic == 135)

        let off = GeoPoint(latitude: 1.001, longitude: 2)
        for _ in 0..<7 {
            clock.advance(.seconds(1))
            await navigation.receive(.measurement(measured(off, time: clock.timing.now()), reducedAccuracy: false))
        }
        #expect(navigation.presentation(at: clock.timing.now()).mode == .following)
        clock.advance(.seconds(1))
        await navigation.receive(.measurement(sample(at: clock.timing.now()), reducedAccuracy: false))
        let oldGuidance = try #require(navigation.dashGuidance(at: clock.timing.date()))

        for index in 0...5 {
            clock.advance(.seconds(1))
            let point = GeoPoint(latitude: off.latitude, longitude: off.longitude + Double(index) * 0.0001)
            await navigation.receive(.measurement(measured(point, time: clock.timing.now()), reducedAccuracy: false))
            if index < 5 { #expect(navigation.presentation(at: clock.timing.now()).mode == .following) }
        }
        let reroute = try #require(await calls.next())
        #expect(abs(reroute.origin.longitude - 2.0005) < 0.000001)
        #expect(navigation.presentation(at: clock.timing.now()).mode == .rerouting)
        #expect(navigation.dashGuidance(at: clock.timing.date()) == nil)
        #expect(!oldGuidance.lifetime.isValid)

        await provider.succeed(reroute.id, with: [])
        #expect(await failure(from: &updates) == .noRoute)
        await navigation.receive(.command(.retry))
        let failedReroute = navigation.presentation(at: clock.timing.now())
        guard case .unavailable(.noRoute, rerouting: true) = failedReroute.guidance else {
            Issue.record("An automatic failure must remain in automatic backoff")
            return
        }
        #expect(failedReroute.progress == nil)
        clock.advance(.seconds(29))
        let retryOrigin = GeoPoint(latitude: off.latitude, longitude: 2.001)
        await navigation.receive(.measurement(measured(retryOrigin, time: clock.timing.now()), reducedAccuracy: false))
        #expect(navigation.presentation(at: clock.timing.now()).mode == .unavailable)
        clock.advance(.seconds(1))
        await navigation.receive(.measurement(measured(retryOrigin, time: clock.timing.now()), reducedAccuracy: false))
        let retry = try #require(await calls.next())
        #expect(retry.origin == retryOrigin && retry.goal == destination)

        let latest = GeoPoint(latitude: off.latitude, longitude: 2.002)
        clock.advance(.seconds(2))
        await navigation.receive(.measurement(measured(latest, time: clock.timing.now()), reducedAccuracy: false))
        let first = try #require(
            RideRoute(
                geometry: [retryOrigin, .init(latitude: off.latitude, longitude: 2.005), destination],
                sections: [RideRoute.Section](), traffic: [.free, .light], providerMeters: 1000,
                secondsWithTraffic: 120))
        await provider.succeed(retry.id, with: [first, selected])
        #expect(try await following(from: &updates).traffic == [.free, .light])
        let progress = try #require(navigation.presentation(at: clock.timing.now()).progress)
        #expect(abs(progress.geometry.fraction - 0.25) < 0.001)

        for index in 0...13 {
            clock.advance(.seconds(1))
            let point = GeoPoint(latitude: off.latitude + 0.001, longitude: 2.003 + Double(index) * 0.00001)
            await navigation.receive(.measurement(measured(point, time: clock.timing.now()), reducedAccuracy: false))
        }
        let cancelled = try #require(await calls.next())
        let cancelledID = try #require(requestID(navigation.presentation(at: clock.timing.now()).guidance))
        await navigation.receive(.command(.cancel))
        await navigation.complete(cancelledID, result: .success([selected]))
        await provider.succeed(cancelled.id, with: [selected])
        #expect(navigation.presentation(at: clock.timing.now()).mode == .freeRide)
        #expect(navigation.presentation(at: clock.timing.now()).progress == nil)
        await navigation.stop()
    }

    @Test func rerouteBackoffUsesStartTimeAndCapsAtSixtySeconds() {
        let a = GeoPoint(latitude: 1, longitude: 2)
        let b = GeoPoint(latitude: 1.01, longitude: 2)
        var policy = RideReroutePolicy(now: .seconds(5), previousStart: .zero)
        func attempt(_ time: Duration, _ origin: GeoPoint) -> Bool { policy.start(at: time, from: origin) }

        #expect(!attempt(.milliseconds(14999), a))
        #expect(attempt(.seconds(15), a))
        policy.failed()
        #expect(!attempt(.milliseconds(44999), b))
        #expect(!attempt(.seconds(45), a))
        #expect(attempt(.seconds(45), b))
        policy.failed()
        #expect(!attempt(.milliseconds(104999), a))
        #expect(attempt(.seconds(105), a))
        policy.failed()
        #expect(policy.notBefore == .seconds(165))
    }

    @Test func repeatedProjectionReadsAndTunnelDoNotAdvanceGuidance() async throws {
        let withoutVideo = try await followVehicle(at: nil)
        #expect(try await followVehicle(at: .idle) == withoutVideo)
        #expect(try await followVehicle(at: .moving) == withoutVideo)
        let before = try #require(withoutVideo.first ?? nil)
        #expect(before.nextManeuverIndex == 0)
        #expect(abs(before.metersToManeuver - 2668.68) < 1)
        #expect(abs(before.secondsRemaining - 588) < 0.1)
        #expect(withoutVideo[1] == nil)
        let resumed = try #require(withoutVideo[2])
        #expect(resumed.nextManeuverIndex == 1)
        #expect(abs(resumed.metersRemaining - 111.195) < 0.1)
        #expect(abs(resumed.secondsRemaining - 12) < 0.1)
    }

    @Test(arguments: [5, 6])
    func freshFixExpiresOldProgressBeforeReplacingPosition(seconds: Int) async throws {
        let clock = ConnectionTestClock()
        let provider = RouteProbe()
        let navigation = makeNavigation(clock, provider)
        let origin = GeoPoint(latitude: 0, longitude: 0)
        let goal = GeoPoint(latitude: 0, longitude: 0.01)
        let route = try #require(
            RideRoute(
                geometry: [origin, goal],
                sections: [
                    .init(segment: 0, fraction: 0, endSegment: 0, turn: .straight, roadName: nil, roundaboutExit: nil),
                    .init(segment: 0, fraction: 0.2, endSegment: 0, turn: .left, roadName: nil, roundaboutExit: nil),
                ], traffic: [.free], providerMeters: 1112, secondsWithTraffic: 120))
        await navigation.start()
        var updates = await navigation.guidanceUpdates().makeAsyncIterator()
        var calls = provider.calls.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        await navigation.receive(.measurement(measured(origin, time: .zero), reducedAccuracy: false))
        await navigation.receive(.command(.setDestination(goal)))
        let request = try #require(await calls.next())
        try #require(await sleeps.next() == .seconds(30))
        await provider.succeed(request.id, with: [route])
        let requestID = try await choices(from: &updates).request
        var voice = await navigation.voiceEvents().makeAsyncIterator()
        await navigation.receive(.command(.select(request: requestID, index: 0)))
        _ = try await following(from: &updates)
        guard case .announce(let cue) = await voice.next() else {
            await navigation.stop()
            Issue.record("Expected an advance warning")
            return
        }
        #expect(cue.content == .turn(.advance300, .left, roundaboutExit: nil))
        let card = try #require(navigation.dashGuidance(at: .now)).lifetime
        let scene = navigation.sceneGeneration()
        try #require(await sleeps.next() == .seconds(5) + .nanoseconds(1))

        clock.jumpWithoutWaking(.seconds(seconds))
        let now = clock.timing.now()
        await navigation.receive(.measurement(measured(origin, time: now), reducedAccuracy: false))
        let expired = seconds > 5
        let cardValid = card.isValid
        let sceneValid = scene.isValid
        let cueCurrent = navigation.isCurrent(cue)
        let newCardValid = navigation.dashGuidance(at: .now)?.lifetime.isValid
        let hasProgress = navigation.presentation(at: now).progress != nil
        await navigation.stop()

        #expect(cardValid == !expired)
        #expect(sceneValid == !expired)
        #expect(cueCurrent == !expired)
        #expect(newCardValid == true && hasProgress)
        var tail: [RideVoiceEvent] = []
        while let event = await voice.next() { tail.append(event) }
        #expect(tail == (expired ? [.clear, .clear] : [.clear]))
    }

    private func followVehicle(at profile: DashVideoProfile?) async throws -> [ComparableProgress?] {
        let clock = ConnectionTestClock()
        let provider = RouteProbe()
        let navigation = makeNavigation(clock, provider)
        let route = try #require(
            RideRoute(
                geometry: [.init(latitude: 0, longitude: 0), .init(latitude: 0, longitude: 0.05)],
                sections: [
                    .init(segment: 0, fraction: 0, endSegment: 0, turn: .left, roadName: nil, roundaboutExit: nil),
                    .init(segment: 0, fraction: 0.5, endSegment: 0, turn: .right, roadName: nil, roundaboutExit: nil),
                ], traffic: [.free], providerMeters: 5600, secondsWithTraffic: 600))
        let first = measured(.init(latitude: 0, longitude: 0.001), time: .zero)
        await navigation.start()
        var updates = await navigation.guidanceUpdates().makeAsyncIterator()
        var calls = provider.calls.makeAsyncIterator()
        await navigation.receive(.measurement(first, reducedAccuracy: false))
        await navigation.receive(.command(.setDestination(try #require(route.geometry.last))))
        let request = try #require(await calls.next())
        await provider.succeed(request.id, with: [route])
        let requestID = try await choices(from: &updates).request
        await navigation.receive(.command(.select(request: requestID, index: 0)))
        _ = try await following(from: &updates)
        let before = navigation.presentation(at: .zero).progress

        if let profile {
            for _ in 0..<(profile.fps * 20) {
                clock.advance(profile.interval)
                _ = try await navigation.renderTracking(at: clock.timing.now())
            }
        } else {
            clock.advance(.seconds(20))
        }
        let stale = navigation.presentation(at: clock.timing.now()).progress
        let recovered = measured(.init(latitude: 0, longitude: 0.049), time: clock.timing.now())
        await navigation.receive(.measurement(recovered, reducedAccuracy: false))
        let after = navigation.presentation(at: clock.timing.now()).progress
        await navigation.stop()
        return [before, stale, after].map { $0.map(ComparableProgress.init) }
    }

    @Test func crossingBranchesAndReverseMotionDoNotInventProgress() async throws {
        let crossing = GeoPoint(latitude: 0, longitude: 0)
        let loop = try await tracker(for: [
            .init(latitude: 0, longitude: -0.001), .init(latitude: 0, longitude: 0.001),
            .init(latitude: -0.001, longitude: 0.001), .init(latitude: -0.001, longitude: 0),
            .init(latitude: 0.001, longitude: 0),
        ])
        #expect(try loop.update(measured(crossing, time: .seconds(1))).progress == nil)
        #expect(try loop.presentation(at: .seconds(1))?.match == .uncertain)
        let approach = GeoPoint(latitude: 0, longitude: -0.00015)
        let matched = try #require(try loop.update(measured(approach, time: .seconds(2))).progress)
        let throughCrossing = try #require(try loop.update(measured(crossing, time: .seconds(3), course: 90)).progress)
        #expect(matched.geometry.segment == 0)
        #expect(throughCrossing.geometry.segment == 0)

        let line = try await tracker(for: [crossing, .init(latitude: 0, longitude: 0.002)])
        let before = try #require(
            try line.update(measured(.init(latitude: 0, longitude: 0.001), time: .seconds(1))).progress)
        let reverse = try #require(
            try line.update(measured(.init(latitude: 0, longitude: 0.00082), time: .seconds(2), course: 270)).progress)
        #expect(reverse.metersRemaining > before.metersRemaining)
        #expect(reverse.secondsRemaining > before.secondsRemaining)
    }

    private struct ComparableProgress: Equatable {
        let nextManeuverIndex: Int
        let metersToManeuver: Double
        let metersRemaining: Double
        let secondsRemaining: Double

        init(_ value: RideRouteTracker.Progress) {
            nextManeuverIndex = value.nextManeuverIndex
            metersToManeuver = value.metersToManeuver
            metersRemaining = value.metersRemaining
            secondsRemaining = value.secondsRemaining
        }
    }

    private func tracker(for points: [GeoPoint]) async throws -> RideRouteTracker {
        let route = try #require(
            RideRoute(
                geometry: points, sections: [RideRoute.Section](), traffic: [],
                providerMeters: 300, secondsWithTraffic: 50))
        let native = try await ThorMapEngine().makeRoute(points)
        return try RideRouteTracker(route: route, geometry: native, rideTime: .zero)
    }

    private func measured(_ point: GeoPoint, time: Duration, course: Double? = nil) -> RideLocationSample {
        RideLocationSample(
            coordinate: .init(latitude: point.latitude, longitude: point.longitude), horizontalAccuracy: 3,
            speed: course == nil ? nil : 20, speedAccuracy: course == nil ? nil : 1,
            course: course, courseAccuracy: course == nil ? nil : 10, measuredAt: time)
    }

    @Test func voicePhaseAndManeuverHaveSeparateLifetimesFromTheScene() async throws {
        let route = try route(to: destination, traffic: .free, seconds: 100)
        let geometry = try await ThorMapEngine().makeRoute(route.geometry)
        let tracker = try RideRouteTracker(route: route, geometry: geometry, rideTime: .zero)
        let initial = try #require(try tracker.update(sample(at: .zero)).progress)
        var view = RideNavigation.Presentation()
        var cues = RideVoiceCues()
        func progress(distance: Double, index: Int = 0) -> RideRouteTracker.Progress {
            .init(
                geometry: initial.geometry, nextManeuverIndex: index, metersToManeuver: distance,
                metersRemaining: 500, secondsRemaining: 100)
        }
        view.recordProgress(progress(distance: 50))
        let card = view.maneuverGeneration
        let scene = view.sceneGeneration
        let initialCue = cues.next(version: geometry.version, index: 0, turn: .left, roundaboutExit: nil, distance: 50)
        let cue = try #require(initialCue)
        view.currentVoice = cue
        view.recordProgress(progress(distance: 50))
        #expect(view.currentVoice == cue && view.maneuverGeneration === card)

        for distance in [80.0, 310, 50] {
            view.recordProgress(progress(distance: distance))
            #expect(view.currentVoice == nil)
            #expect(card.isValid)
            let next = cues.next(
                version: geometry.version, index: 0, turn: .left, roundaboutExit: nil, distance: distance)
            #expect(next == nil)
        }
        view.recordProgress(progress(distance: 50, index: 1))
        #expect(!card.isValid)
        #expect(view.sceneGeneration === scene && scene.isValid)

        let arrival = RideVoiceCue(context: .arrival(UUID()), content: .arrived)
        view.currentVoice = arrival
        view.recordProgress(nil)
        #expect(view.currentVoice == arrival)
    }

    @Test func voiceCuesSkipMissedPhasesAndDoNotRepeatWhileStopped() async throws {
        let engine = try ThorMapEngine()
        let first = try await engine.makeRoute([start, destination]).version
        let reroute = try await engine.makeRoute([start, .init(latitude: 1.01, longitude: 2.01)]).version
        var scheduler = RideVoiceCues()
        func phase(_ distance: Double, version: RouteVersion) -> RideVoiceCue.Content? {
            scheduler.next(version: version, index: 0, turn: .left, roundaboutExit: nil, distance: distance)?.content
        }

        #expect(phase(301, version: first) == nil)
        #expect(phase(300, version: first) == .turn(.advance300, .left, roundaboutExit: nil))
        #expect(phase(300, version: first) == nil)
        #expect(phase(150, version: first) == .turn(.advance150, .left, roundaboutExit: nil))
        #expect(phase(150, version: first) == nil)
        #expect(phase(60, version: first) == .turn(.now, .left, roundaboutExit: nil))
        #expect(phase(59, version: first) == nil)
        #expect(phase(150, version: first) == nil)
        #expect(phase(59, version: reroute) == .turn(.now, .left, roundaboutExit: nil))
        #expect(phase(150, version: reroute) == nil)
        let premature = scheduler.next(version: reroute, index: 1, turn: .arrive, roundaboutExit: nil, distance: 0)
        #expect(premature == nil)
    }

    @Test(arguments: [
        (25.0, 25.0, true), (24.99, 24.99, true), (25.01, 24.99, false), (24.99, 25.01, false), (0, 30, false),
    ])
    func arrivalRequiresBothDistances(_ scenario: (Double, Double, Bool)) {
        let (remaining, distanceToGoal, arrived) = scenario
        #expect(RideNavigation.isArrival(remaining: remaining, distanceToGoal: distanceToGoal) == arrived)
    }

    @Test(arguments: [0.0, 0.0005])
    func falseEndpointProjectionAndDepartureDoNotFinishTwice(goalLatitude: Double) async throws {
        let clock = ConnectionTestClock()
        let provider = RouteProbe()
        let navigation = makeNavigation(clock, provider)
        let origin = GeoPoint(latitude: 0, longitude: 0)
        let goal = GeoPoint(latitude: 0, longitude: 0.001)
        let requestedGoal = GeoPoint(latitude: goalLatitude, longitude: goal.longitude)
        var voice = await navigation.voiceEvents().makeAsyncIterator()
        let route = try #require(
            RideRoute(
                geometry: [origin, goal], sections: [RideRoute.Section](), traffic: [.free],
                providerMeters: 100, secondsWithTraffic: 65))
        var calls = provider.calls.makeAsyncIterator()
        await navigation.start()
        var updates = await navigation.guidanceUpdates().makeAsyncIterator()
        await navigation.receive(.measurement(measured(origin, time: .zero), reducedAccuracy: false))
        await navigation.receive(.command(.setDestination(requestedGoal)))
        let call = try #require(await calls.next())
        #expect(call.goal == requestedGoal)
        await provider.succeed(call.id, with: [route])
        await navigation.receive(.command(.select(request: try await choices(from: &updates).request, index: 0)))
        _ = try await following(from: &updates)
        clock.advance(.seconds(4))

        let beyond = RideLocationSample(
            coordinate: .init(latitude: 0, longitude: 0.00125), horizontalAccuracy: 17,
            speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil, measuredAt: clock.timing.now())
        await navigation.receive(.measurement(beyond, reducedAccuracy: false))
        let falseFinish = navigation.presentation(at: clock.timing.now())
        #expect(falseFinish.mode == .following)
        #expect(falseFinish.progress?.metersRemaining == 0)
        let beforeArrival = try #require(navigation.dashGuidance(at: clock.timing.date()))
        clock.advance(.seconds(1))

        await navigation.receive(.measurement(measured(goal, time: clock.timing.now()), reducedAccuracy: false))
        try #require(navigation.presentation(at: clock.timing.now()).mode == .freeRide)
        #expect(await updates.next()?.mode == .arrived)
        #expect(await updates.next()?.mode == .freeRide)
        #expect(navigation.dashGuidance(at: clock.timing.date()) == nil)
        #expect(!beforeArrival.lifetime.isValid)
        #expect(await voice.next() == .clear)
        #expect(await voice.next() == .clear)
        guard case .announce(let arrival) = await voice.next() else {
            Issue.record("No voice announcement for confirmed arrival")
            return
        }
        #expect(arrival.content == .arrived)
        #expect(navigation.isCurrent(arrival))
        clock.advance(.seconds(1))
        await navigation.receive(.measurement(measured(goal, time: clock.timing.now()), reducedAccuracy: false))
        clock.advance(.seconds(1))
        await navigation.receive(.measurement(measured(origin, time: clock.timing.now()), reducedAccuracy: false))
        await navigation.receive(.command(.retry))
        let departed = navigation.presentation(at: clock.timing.now())
        #expect(departed.mode == .freeRide)
        #expect(departed.position?.sample.coordinate.longitude == origin.longitude)
        #expect(departed.progress == nil)
        await navigation.stop()
        #expect(await updates.next()?.mode == .idle)
        #expect(await updates.next() == nil)
        #expect(await voice.next() == .clear)
        #expect(await voice.next() == nil)
        #expect(!navigation.isCurrent(arrival))
    }

    private func makeNavigation(_ clock: ConnectionTestClock, _ provider: RouteProbe) -> RideNavigation {
        RideNavigation(timing: clock.timing) { from, to, _ in try await provider.request(from, to) }
    }

    private func sample(at time: Duration) -> RideLocationSample {
        RideLocationSample(
            coordinate: .init(latitude: start.latitude, longitude: start.longitude), horizontalAccuracy: 5,
            speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil, measuredAt: time)
    }

    private func route(to goal: GeoPoint, traffic: RideRoute.Traffic, seconds: Double) throws -> RideRoute {
        try #require(
            RideRoute(
                geometry: [start, goal], sections: [RideRoute.Section](), traffic: [traffic],
                providerMeters: 1000, secondsWithTraffic: seconds))
    }

    private func requestID(_ guidance: RideNavigation.Guidance) -> UUID? {
        if case .requesting(let id, _) = guidance { return id }
        return nil
    }

    private func choices(from updates: inout AsyncStream<RideNavigation.Guidance>.Iterator) async throws
        -> RideNavigation.Alternatives
    {
        while let update = await updates.next() {
            if case .choosing(let alternatives) = update { return alternatives }
        }
        throw CancellationError()
    }

    private func following(from updates: inout AsyncStream<RideNavigation.Guidance>.Iterator) async throws -> RideRoute
    {
        while let update = await updates.next() {
            if case .following(let route) = update { return route }
        }
        throw CancellationError()
    }

    private func failure(from updates: inout AsyncStream<RideNavigation.Guidance>.Iterator) async
        -> RideNavigation.RouteFailure?
    {
        while let update = await updates.next() {
            if case .unavailable(let failure, _) = update { return failure }
        }
        return nil
    }
}

private actor RouteProbe {
    struct Call: Sendable {
        let id: UUID
        let origin: GeoPoint
        let goal: GeoPoint
    }

    let calls: AsyncStream<Call>
    private let report: AsyncStream<Call>.Continuation
    private var pending: [UUID: CheckedContinuation<[RideRoute], any Error>] = [:]

    init() { (calls, report) = AsyncStream.makeStream() }

    func request(_ from: GeoPoint, _ to: GeoPoint) async throws -> [RideRoute] {
        let id = UUID()
        return try await withCheckedThrowingContinuation {
            pending[id] = $0
            report.yield(Call(id: id, origin: from, goal: to))
        }
    }

    func succeed(_ id: UUID, with routes: [RideRoute]) { pending.removeValue(forKey: id)?.resume(returning: routes) }
}
