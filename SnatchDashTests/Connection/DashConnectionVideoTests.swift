import CoreLocation
import CoreVideo
import Foundation
import Observation
import Testing
import ThorMapKit
import VideoToolbox
import os

@testable import SnatchDash

@Suite(.timeLimit(.minutes(1)))
struct DashConnectionVideoTests {
    @Test func producerFailureKeepsControlReadyAndRequiresExplicitRestart() async throws {
        let harness = VideoConnectionHarness()
        let clock = ConnectionTestClock()
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        await connection.connect(ssid: "video-test", password: "")
        _ = await wait(connection) { $0.phase == .ready }
        await harness.rejectConfiguration(true)
        try await connection.startProjection(source: source())
        let failed = try #require(
            await wait(connection) {
                if case .failed = $0.videoState { return true }
                return false
            })
        #expect(failed.phase == .ready)
        #expect(!failed.projectionActive)
        clock.advance(.seconds(30))
        await harness.rejectConfiguration(false)
        // Failure cancelled the projection intention: advancing time cannot restart it.
        let unchanged = try #require(await wait(connection) { $0.phase == .ready })
        #expect(unchanged.videoState == failed.videoState)
        var frames = harness.frames.makeAsyncIterator()
        try await connection.startProjection(source: source())
        let first = try #require(await frames.next())
        #expect(first.isKeyFrame)
        await connection.stopProjection()
        let stopped = try #require(await wait(connection) { $0.videoState == .stopped })
        #expect(stopped.phase == .ready)
        await connection.disconnect()
    }

    @Test func noImageDoesNotBecomeAVideoFrameAndStopDoesNotDisconnect() async throws {
        let harness = VideoConnectionHarness()
        let clock = ConnectionTestClock()
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        await connection.connect(ssid: "video-test", password: "")
        let ready = try #require(await wait(connection) { $0.phase == .ready })
        #expect(ready.videoState == .stopped && !ready.projectionActive)
        let unavailable = DashFrameSource(draw: { _, _ in false })
        try await connection.startProjection(source: unavailable)
        await connection.stopProjection()
        let stopped = try #require(await wait(connection) { $0.videoState == .stopped })
        #expect(stopped.phase == .ready)
        #expect(await harness.received.isEmpty)
        await connection.disconnect()
    }

    @Test func cancellingAppOwnedStartCannotStartProjectionLater() async throws {
        let harness = VideoConnectionHarness()
        let encoder = PreparationGateEncoder()
        let connection = DashConnection(services: harness.services, encoderFactory: { encoder })
        await connection.connect(ssid: "video-test", password: "")
        _ = await wait(connection) { $0.phase == .ready }
        var preparations = encoder.preparations.makeAsyncIterator()
        let source = source()
        let start = Task { try await connection.startProjection(source: source) }
        _ = await preparations.next()
        start.cancel()
        await #expect(throws: CancellationError.self) { try await start.value }
        let stopped = try #require(await wait(connection) { $0.videoState == .stopped })
        #expect(stopped.phase == .ready && !stopped.projectionActive)
        #expect(await harness.received.isEmpty)
        await connection.disconnect()
    }

    @Test func newConnectionRequestRevokesGuidanceAndRejectsLateBindingFromTheOldRequest() async throws {
        let harness = VideoConnectionHarness()
        let connection = DashConnection(services: harness.services)
        let request = UUID(), oldOwner = UUID()
        let snapshot = K1GGuidanceSnapshot(
            title: "Current", etaHHMM: "1845",
            navigation: .init(maneuver: 0x15, primaryDistance: 1, primaryUnit: 0, totalDistance: 2, totalUnit: 0),
            lifetime: DashCodecGeneration())
        await connection.connect(ssid: "video-test", password: "", requestID: request)
        _ = try #require(await wait(connection) { $0.phase == .ready })
        try await connection.setGuidanceSource({ _ in snapshot }, owner: oldOwner, requestID: request)
        let pending = try #require(await harness.currentGuidance(at: .now))

        await connection.disconnect()
        #expect(!pending.lifetime.isValid)
        #expect(snapshot.lifetime.isValid)
        let next = UUID(), owner = UUID()
        await connection.connect(ssid: "video-test", password: "", requestID: next)
        _ = try #require(await wait(connection) { $0.phase == .ready })
        #expect(await harness.currentGuidance(at: .now) == nil)
        try await connection.setGuidanceSource({ _ in snapshot }, owner: owner, requestID: next)
        await #expect(throws: CancellationError.self) {
            try await connection.setGuidanceSource({ _ in nil }, owner: oldOwner, requestID: request)
        }
        await connection.clearGuidanceSource(owner: oldOwner)
        #expect(await harness.currentGuidance(at: .now)?.bindingOwner == owner)
        let nextSource = source()
        try await connection.startProjection(source: nextSource)
        await connection.stopRideProjection(sourceID: UUID())
        #expect(await connection.requestsProjection(nextSource.id))
        await connection.disconnect()
    }

    @MainActor @Test func navigationAndSpeechSurviveVideoReconnect() async throws {
        let origin = GeoPoint(latitude: 0, longitude: 0)
        let goal = GeoPoint(latitude: 0, longitude: 0.003)
        let route = try #require(
            RideRoute(
                geometry: [origin, goal],
                sections: [
                    .init(segment: 0, fraction: 0, endSegment: 0, turn: .straight, roadName: nil, roundaboutExit: nil),
                    .init(
                        segment: 0, fraction: 1.0 / 3, endSegment: 0, turn: .right, roadName: "Pier",
                        roundaboutExit: nil),
                    .init(
                        segment: 0, fraction: 2.0 / 3, endSegment: 0, turn: .left, roadName: "Harbor",
                        roundaboutExit: nil),
                ],
                traffic: [.free], providerMeters: 334, secondsWithTraffic: 120))
        let speech = ReconnectSpeechProbe()
        let test = RideTestSession(
            routeProvider: { _, _, _ in [route] }, speechPlayback: speech)
        do {
            try await exerciseGuidanceReconnect(test, speech: speech, goal: goal)
        } catch {
            await test.cleanUp()
            throw error
        }
        await test.cleanUp()
    }

    @MainActor
    private func exerciseGuidanceReconnect(
        _ test: RideTestSession, speech: ReconnectSpeechProbe, goal: GeoPoint
    ) async throws {
        var receipts = test.harness.receipts.makeAsyncIterator()
        var sleeps = test.clock.sleeps.makeAsyncIterator()
        var utterances = speech.utterances.makeAsyncIterator()
        try await test.startRide()
        let first = try #require(await receipts.next())
        let updates = try #require(await test.ride.navigationUpdates())
        var guidance = updates.makeAsyncIterator()
        test.sendLocation(longitude: 0.0009)
        test.ride.navigate(.setDestination(goal))
        while let update = await guidance.next() {
            if case .choosing(let choices) = update {
                test.ride.navigate(.select(request: choices.request, index: 0))
                break
            }
        }
        #expect(await utterances.next() == .turn(.now, .right, roundaboutExit: nil))
        let before = try #require(await test.harness.currentGuidance(at: test.clock.timing.date()))
        #expect(before.title == "Pier")
        try await test.waitForSleep(.seconds(1), from: &sleeps)
        await test.harness.loseSession()
        _ = try await test.snapshot { $0.phase == .recovering }
        test.clock.advance(.seconds(1))
        try await test.waitForSleep(.milliseconds(1500), from: &sleeps)

        test.sendLocation(longitude: 0.0011)
        #expect(await utterances.next() == .turn(.advance150, .left, roundaboutExit: nil))
        test.clock.advance(.milliseconds(1500))
        var next = await receipts.next()
        while next?.owner == first.owner { next = await receipts.next() }
        let fresh = try #require(next)
        let after = try #require(await test.harness.currentGuidance(at: test.clock.timing.date()))
        #expect(after.title == "Harbor")
        #expect(after.navigation.maneuver == 0x14)
        #expect(after.navigation.totalDistance < before.navigation.totalDistance)
        #expect(fresh.frame.isKeyFrame && fresh.frame.presentationTime == .zero)
        let configuration = try #require(await test.harness.configuration)
        _ = try RideMapSourceTests.decode(configuration: configuration, accessUnit: fresh.frame.annexB)
        #expect(test.location.starts == 1 && test.location.stops == 0)
        #expect(test.ride.phase == .active)
    }

    @Test func networkRecoveryCreatesFreshEncoderForPreservedProjectionIntent() async throws {
        let harness = VideoConnectionHarness()
        let clock = ConnectionTestClock()
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        var receipts = harness.receipts.makeAsyncIterator()
        var sleeps = clock.sleeps.makeAsyncIterator()
        await connection.connect(ssid: "video-test", password: "")
        _ = await wait(connection) { $0.phase == .ready }
        try await connection.startProjection(source: source())
        let first = try #require(await receipts.next())
        while let delay = await sleeps.next(), delay != .seconds(1) {}
        await harness.loseSession()
        _ = await wait(connection) { $0.phase == .recovering }
        clock.advance(.seconds(1))
        while let delay = await sleeps.next(), delay != .milliseconds(1500) {}
        clock.advance(.milliseconds(1500))
        // No second explicit Start: only the connection's retained intention may start this.
        // An old frame may have completed before teardown began; it is not a new-session result.
        var next = await receipts.next()
        while next?.owner == first.owner { next = await receipts.next() }
        let fresh = try #require(next)
        #expect(fresh.owner != first.owner)
        #expect(fresh.frame.isKeyFrame)
        #expect(fresh.frame.presentationTime == .zero)
        await connection.disconnect()
    }

    #if DEBUG
        @MainActor @Test(arguments: CodecInterruption.allCases)
        func rideCodecRecoveryStaysInItsOwner(_ interruption: CodecInterruption) async throws {
            let probe = CodecRecoveryProbe()
            defer { probe.release.signal() }
            try await withRide(encoderFactory: { probe.makeEncoder() }) { test in
                var receipts = test.harness.receipts.makeAsyncIterator()
                var sleeps = test.clock.sleeps.makeAsyncIterator()
                var rebuilding = probe.rebuilding.makeAsyncIterator()
                var outcomes = probe.outcomes.makeAsyncIterator()
                var stops = test.harness.stops.makeAsyncIterator()
                try await test.startRide()
                let first = try #require(await receipts.next())
                var monitorArmed = false
                var producerArmed = false
                while !monitorArmed || !producerArmed {
                    let delay = try #require(await sleeps.next())
                    if delay == .seconds(1) { monitorArmed = true }
                    if delay == .milliseconds(500) { producerArmed = true }
                }
                test.clock.advance(.milliseconds(500))
                try #require(await rebuilding.next() != nil)
                try #require(await outcomes.next() == .started)

                switch interruption {
                case .none:
                    probe.release.signal()
                    try #require(await outcomes.next() == .succeeded)
                    try await test.waitForSleep(.milliseconds(500), from: &sleeps)
                    test.clock.advance(.milliseconds(500))
                    let recovered = try #require(await receipts.next())
                    #expect(recovered.owner == first.owner)
                    #expect(recovered.frame.presentationTime > first.frame.presentationTime)
                    #expect(recovered.frame.isKeyFrame)
                    #expect(await test.harness.projectionStarts == 1)
                case .stop:
                    test.ride.stop()
                    try #require(await stops.next() != nil)
                    probe.release.signal()
                    try #require(await outcomes.next() == .cancelled)
                    await test.ride.waitUntilStopped()
                    try await test.expectControlWithoutVideo(expectedStarts: 1)
                    #expect(await test.harness.received.count == 1)
                    #expect(test.location.stops == 1)
                case .linkLoss:
                    await test.harness.loseSession()
                    _ = try await test.snapshot { $0.phase == .recovering }
                    probe.release.signal()
                    try #require(await outcomes.next() == .cancelled)
                    test.clock.advance(.milliseconds(500))
                    try await test.waitForSleep(.milliseconds(1500), from: &sleeps)
                    test.clock.advance(.milliseconds(1500))
                    let recovered = try #require(await receipts.next())
                    #expect(recovered.owner != first.owner)
                    #expect(recovered.frame.isKeyFrame)
                    #expect(recovered.frame.presentationTime == .zero)
                    #expect(await test.harness.projectionStarts == 2)
                    #expect(test.location.starts == 1 && test.location.stops == 0)
                }
            }
        }

        @Test func anInvalidSessionOutsideARideDoesNotPrepareAReplacement() async throws {
            let probe = CodecRecoveryProbe()
            defer { probe.release.signal() }
            let harness = VideoConnectionHarness()
            let clock = ConnectionTestClock()
            let connection = DashConnection(
                services: harness.services, timing: clock.timing,
                encoderFactory: {
                    probe.makeEncoder()
                })
            var frames = harness.frames.makeAsyncIterator()
            var sleeps = clock.sleeps.makeAsyncIterator()
            await connection.connect(ssid: "video-test", password: "")
            _ = try #require(await wait(connection) { $0.phase == .ready })
            try await connection.startProjection(source: source())
            try #require(await frames.next() != nil)
            while let delay = await sleeps.next(), delay != .milliseconds(500) {}
            clock.advance(.milliseconds(500))
            _ = try #require(
                await wait(connection) {
                    if case .failed = $0.videoState { return true }
                    return false
                })
            #expect(probe.preparations == 1)
            #expect(await harness.projectionStarts == 1)
            await connection.disconnect()
        }

        @Test func modeChangeJoinsHeldFixtureBeforeStartingLiveAndStopKeepsControl() async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let journal = AcceptanceJournal(root: directory)
            let run = UUID()
            try await journal.start(.init(runID: run, event: AcceptanceJournal.startedEvent))
            let harness = VideoConnectionHarness()
            let connection = DashConnection(services: harness.services)
            await connection.setAcceptance(AcceptanceRecorder(runID: run, journal: journal))
            await connection.connect(ssid: "video-test", password: "")
            _ = await wait(connection) { $0.phase == .ready }
            let fixture = try AcceptanceFixture.load()
            let cover = try AcceptanceCover.a.media()
            await connection.updateMedia(cover)
            #expect(await harness.mediaCommands.isEmpty)
            await harness.holdNextEnqueue()
            var held = harness.heldEnqueues.makeAsyncIterator()
            var stops = harness.stops.makeAsyncIterator()
            var frames = harness.frames.makeAsyncIterator()
            try await connection.startAcceptanceFixture(fixture)
            let didHold = await held.next()
            try #require(didHold == true)
            let switchMode = Task { try await connection.startAcceptanceLive(AcceptanceLiveSource()) }
            let didStop = await stops.next()
            try #require(didStop == true)
            #expect(await harness.projectionStarts == 1)
            await harness.releaseEnqueue()
            try await switchMode.value
            let live = try #require(await frames.next())
            #expect(live.isKeyFrame)
            #expect(live.annexB != fixture.accessUnits[0].annexB)
            #expect(await harness.projectionStarts == 2)
            _ = try #require(await wait(connection) { $0.projectionActive })
            await connection.updateMedia(cover)
            await connection.updateMedia(nil)
            #expect(await harness.mediaCommands == ["Обложка A", nil])
            await connection.stopProjection()
            let stopped = try #require(await wait(connection) { $0.videoState == .stopped && !$0.projectionActive })
            #expect(stopped.phase == .ready)
            await connection.updateMedia(cover)
            #expect(await harness.mediaCommands == ["Обложка A", nil])
            await connection.disconnect()
            try await journal.finish(.init(runID: run, event: AcceptanceJournal.finishedEvent))
        }
    #endif

    @MainActor @Test func rideRequestsPermissionOnceAndWaitsForForegroundAndReady() async throws {
        try await withRide(authorization: .notDetermined) { test in
            test.ride.setForeground(true)
            test.ride.start()
            #expect(test.ride.phase == .idle)
            #expect(test.location.requests == 0)

            test.ride.setForeground(false)
            try await test.connect()
            test.ride.start()
            #expect(test.ride.phase == .idle)
            #expect(test.location.requests == 0)

            await test.returnToForeground()
            test.ride.start()
            try #require(test.ride.phase == .authorizing)
            test.location.send(.authorizationChanged)
            test.ride.start()
            #expect(test.location.requests == 1)
            #expect(test.location.starts == 0)

            test.ride.setForeground(false)
            await test.connection.setForeground(false)
            test.location.changeAuthorization(.authorizedWhenInUse)
            test.location.send(.authorizationChanged)
            #expect(test.ride.phase == .authorizing)
            #expect(test.location.starts == 0)

            try await test.beginRecovery()
            await test.returnToForeground()
            #expect(test.ride.phase == .authorizing)
            #expect(test.location.starts == 0)
            test.clock.advance(.milliseconds(1500))

            var receipts = test.harness.receipts.makeAsyncIterator()
            _ = try await test.snapshot { $0.phase == .ready }
            let first = try #require(await receipts.next())
            try await test.waitForPhase(.active)
            #expect(first.frame.isKeyFrame)
            #expect(test.location.requests == 1)
            #expect(test.location.starts == 1)
            #expect(!test.ride.hasFix)
        }
    }

    @MainActor @Test(arguments: [CLAuthorizationStatus.denied, .restricted])
    func refusedPermissionLeavesControlReady(_ status: CLAuthorizationStatus) async throws {
        try await withRide(authorization: .notDetermined) { test in
            try await test.connect()
            await test.returnToForeground()
            test.ride.start()
            try #require(test.ride.phase == .authorizing)
            let late = try #require(test.location.onEvent)
            test.location.changeAuthorization(status)
            late(.authorizationChanged)
            await test.ride.waitUntilStopped()

            #expect(test.ride.phase == .idle)
            #expect(test.location.requests == 1)
            #expect(test.location.starts == 0)
            #expect(test.location.stops == 1)
            #expect(test.location.onEvent == nil)
            if status == .restricted {
                #expect(test.ride.notice?.contains("ограничен") == true)
            } else {
                #expect(test.ride.notice?.contains("Настройках") == true)
            }

            // An explicit retry with a known refusal must not prompt again.
            test.ride.start()
            #expect(test.ride.phase == .idle)
            #expect(test.location.requests == 1)
            try await test.expectControlWithoutVideo(expectedStarts: 0)
        }
    }

    @MainActor @Test func cancellationDuringPermissionRejectsLateCallbacksAcrossAttempts() async throws {
        try await withRide(authorization: .notDetermined) { test in
            try await test.connect()
            await test.returnToForeground()
            test.ride.start()
            let late = try #require(test.location.onEvent)
            test.ride.stop()
            test.ride.stop()
            test.location.authorization = .authorizedWhenInUse
            late(.authorizationChanged)
            #expect(test.ride.phase == .idle)
            #expect(test.location.starts == 0)
            #expect(test.location.stops == 1)
            try await test.expectControlWithoutVideo(expectedStarts: 0)

            test.location.authorization = .notDetermined
            test.ride.start()
            late(.failed)
            #expect(test.ride.phase == .authorizing)
            #expect(test.location.requests == 2)
            #expect(test.location.stops == 1)
        }
    }

    @MainActor @Test func cancellationDuringPreparationJoinsVideoAndStopsLocation() async throws {
        let encoder = PreparationGateEncoder()
        try await withRide(encoderFactory: { encoder }) { test in
            try await test.connect()
            await test.returnToForeground()
            var preparations = encoder.preparations.makeAsyncIterator()
            test.ride.start()
            let prepared: Void? = await preparations.next()
            try #require(prepared != nil)
            try #require(test.ride.phase == .starting)
            let late = try #require(test.location.onEvent)

            test.ride.stop()
            #expect(test.ride.phase == .stopping)
            #expect(test.location.stops == 1)
            test.ride.stop()
            late(TestRideLocation.sample(speed: 10))
            late(.failed)
            await test.ride.waitUntilStopped()

            #expect(test.ride.phase == .idle)
            #expect(test.ride.notice == nil)
            #expect(test.location.requests == 0)
            #expect(test.location.starts == 1)
            #expect(test.location.stops == 1)
            #expect(test.location.onEvent == nil)
            #expect(!test.ride.hasFix)
            try await test.expectControlWithoutVideo(expectedStarts: 0)
        }
    }

    @MainActor @Test func failedPreparationStopsGPSWithoutStartingProjection() async throws {
        let encoder = PreparationGateEncoder()
        try await withRide(encoderFactory: { encoder }) { test in
            try await test.connect()
            await test.returnToForeground()
            var preparations = encoder.preparations.makeAsyncIterator()
            test.ride.start()
            let prepared: Void? = await preparations.next()
            try #require(prepared != nil)
            try #require(test.location.starts == 1)
            await encoder.rejectPreparation()

            try await test.waitForPhase(.idle)
            let control = try await test.snapshot { !$0.projectionActive }
            #expect(control.phase == .ready)
            #expect(test.ride.phase == .idle)
            #expect(test.ride.notice != nil)
            #expect(test.location.requests == 0)
            #expect(test.location.stops == 1)
            #expect(test.location.onEvent == nil)
            #expect(await test.harness.projectionStarts == 0)
            #expect(await test.harness.received.isEmpty)
        }
    }

    @MainActor @Test(arguments: RideInterruption.allCases)
    func rideEndsOnFatalInterruption(_ interruption: RideInterruption) async throws {
        try await withRide { test in
            var receipts = test.harness.receipts.makeAsyncIterator()
            try await test.startRide()
            _ = try #require(await receipts.next())
            #expect(test.location.requests == 0)
            test.location.send(TestRideLocation.sample(speed: 0))
            try #require(test.ride.hasFix)

            switch interruption {
            case .revoked:
                test.location.changeAuthorization(.denied)
            case .onceExpired:
                test.location.changeAuthorization(.notDetermined)
            case .providerDenied:
                test.location.send(.denied)
            case .locationFailure:
                test.location.send(.failed)
            case .producerFailure:
                await test.harness.rejectNextEnqueue()
                var sleeps = test.clock.sleeps.makeAsyncIterator()
                try await test.waitForSleep(DashVideoProfile.idle.interval, from: &sleeps)
                test.clock.advance(DashVideoProfile.idle.interval)
                _ = try await test.snapshot {
                    if case .failed = $0.videoState { return true }
                    return false
                }
            case .disconnect:
                await test.connection.disconnect()
                _ = try await test.snapshot { $0.phase == .idle }
            }
            await test.ride.waitUntilStopped()

            #expect(test.ride.phase == .idle)
            #expect(test.location.requests == 0)
            #expect(test.location.starts == 1)
            #expect(test.location.stops == 1)
            #expect(test.location.onEvent == nil)
            #expect(!test.ride.hasFix)
            let stopped = try await test.snapshot { !$0.projectionActive }
            #expect(stopped.phase == (interruption == .disconnect ? .idle : .ready))
            switch interruption {
            case .revoked, .onceExpired, .providerDenied:
                #expect(test.ride.notice?.contains("Настройках") == true)
            case .locationFailure:
                #expect(test.ride.notice?.contains("Начните поездку заново") == true)
            case .producerFailure:
                #expect(test.ride.notice?.hasPrefix("Ошибка видео:") == true)
                test.ride.start()
                let restarted = try #require(await receipts.next())
                #expect(restarted.frame.isKeyFrame)
                #expect(test.location.starts == 2)
            case .disconnect:
                #expect(test.ride.notice == nil)
            }
        }
    }

    @MainActor @Test func rideKeepsProducingWhileInactiveAfterLocationBecomesUnavailable() async throws {
        try await withRide { test in
            var receipts = test.harness.receipts.makeAsyncIterator()
            var sleeps = test.clock.sleeps.makeAsyncIterator()
            try await test.startRide()
            let first = try #require(await receipts.next())
            try #require(first.frame.isKeyFrame)
            #expect(!test.ride.hasFix)
            test.location.send(TestRideLocation.sample(speed: 0))
            try #require(test.ride.hasFix)

            test.location.send(.unavailable)
            test.ride.setForeground(false)
            await test.connection.setForeground(false)
            try await test.waitForSleep(DashVideoProfile.idle.interval, from: &sleeps)
            test.clock.advance(DashVideoProfile.idle.interval)
            let background = try #require(await receipts.next())

            #expect(background.owner == first.owner)
            #expect(background.frame.presentationTime > first.frame.presentationTime)
            #expect(test.ride.phase == .active)
            #expect(test.ride.hasFix)
            #expect(test.location.starts == 1)
            #expect(test.location.stops == 0)
            #expect(await test.harness.projectionStarts == 1)
        }
    }

    @MainActor @Test func rideRecoversOnAFreshSessionWithoutRestartingLocation() async throws {
        try await withRide { test in
            var receipts = test.harness.receipts.makeAsyncIterator()
            try await test.startRide()
            let first = try #require(await receipts.next())
            test.location.send(TestRideLocation.sample(speed: 10))
            try #require(test.ride.hasFix)

            test.ride.setForeground(false)
            await test.connection.setForeground(false)
            try await test.beginRecovery()
            #expect(test.ride.phase == .active)
            #expect(test.location.stops == 0)
            test.clock.advance(.milliseconds(1500))

            let fresh = try await test.firstReceipt(after: first.owner, from: &receipts)
            #expect(fresh.frame.isKeyFrame)
            #expect(fresh.frame.presentationTime == .zero)
            _ = try await test.snapshot { $0.phase == .ready && $0.projectionActive }
            #expect(test.ride.phase == .active)
            #expect(test.ride.hasFix)
            #expect(test.location.starts == 1)
            #expect(test.location.stops == 0)
            #expect(await test.harness.projectionStarts == 2)
        }
    }

    @MainActor @Test(arguments: MapOpeningInterruption.allCases)
    func recoveryWhileOpeningMapsRetainsOnlyTheCurrentRide(_ interruption: MapOpeningInterruption) async throws {
        let map = MapPreparationGate()
        try await withRide(mapPreparation: map) { test in
            defer { map.release() }
            var openings = map.openings.makeAsyncIterator()
            var receipts = test.harness.receipts.makeAsyncIterator()
            var sleeps = test.clock.sleeps.makeAsyncIterator()
            try await test.connect()
            await test.returnToForeground()
            test.ride.start()
            try #require(await openings.next() != nil)
            try #require(test.ride.phase == .starting)
            try await test.beginRecovery()
            test.sendLocation(longitude: 0.001)
            #expect(test.ride.hasFix)
            #expect(test.location.starts == 1 && test.location.stops == 0)

            if interruption == .terminal {
                test.clock.advance(.seconds(120))
                _ = try await test.snapshot { $0.phase == .failed }
            } else if interruption == .stopWhileOpening {
                test.ride.stop()
            } else {
                map.release()
                _ = try await test.snapshot { $0.phase == .recovering && $0.videoState == .preparing }
                if interruption == .stopWhileWaiting { test.ride.stop() }
            }

            if interruption == .reconnect {
                test.clock.advance(.milliseconds(1500))
                _ = try await test.snapshot { $0.phase == .ready && $0.videoState == .running }
                try await test.waitForSleep(DashVideoProfile.idle.interval, from: &sleeps)
                test.clock.advance(DashVideoProfile.idle.interval)
                let first = try #require(await receipts.next())
                try await test.waitForPhase(.active)
                #expect(first.frame.isKeyFrame)
                #expect(map.sourceStarts == 1)
                #expect(await test.harness.projectionStarts == 1)
                #expect(test.location.starts == 1 && test.location.stops == 0)
                #expect(test.ride.hasFix)
            } else {
                #expect(test.location.stops == 1)
                map.release()
                await test.ride.waitUntilStopped()
                #expect(test.ride.phase == .idle)
                #expect(test.ride.notice == nil)
                #expect(!test.ride.hasFix)
                if interruption != .terminal {
                    test.clock.advance(.milliseconds(1500))
                    _ = try await test.snapshot { $0.phase == .ready }
                    try await test.waitForSleep(.seconds(1), from: &sleeps)
                    try await test.expectControlWithoutVideo(expectedStarts: 0)
                }
                #expect(map.sourceStarts == 0)
                #expect(await test.harness.received.isEmpty)
            }
        }
    }

    @MainActor @Test func destinationFailureBeforeSessionEventPreservesRideForRecovery() async throws {
        try await withRide { test in
            var sleeps = test.clock.sleeps.makeAsyncIterator()
            var receipts = test.harness.receipts.makeAsyncIterator()
            try await test.startRide()
            let first = try #require(await receipts.next())
            var monitorArmed = false
            var producerArmed = false
            while !monitorArmed || !producerArmed {
                let interval = try #require(await sleeps.next())
                if interval == .seconds(1) { monitorArmed = true }
                if interval == DashVideoProfile.idle.interval { producerArmed = true }
            }

            await test.harness.loseSession(notify: false)
            test.clock.advance(DashVideoProfile.idle.interval)
            // Either recovery or a producer failure can settle the old pipeline.
            let interrupted = try await test.snapshot {
                if case .failed = $0.videoState { return true }
                return $0.phase == .recovering && $0.videoState == .stopped
            }
            try #require(interrupted.phase == .recovering)
            #expect(interrupted.videoFailureCount == 0)
            #expect(test.ride.phase == .active)
            #expect(test.location.stops == 0)

            test.clock.advance(DashVideoProfile.idle.interval)
            try await test.waitForSleep(.milliseconds(1500), from: &sleeps)
            test.clock.advance(.milliseconds(1500))
            let recovered = try await test.firstReceipt(after: first.owner, from: &receipts)
            #expect(recovered.frame.isKeyFrame)
            #expect(recovered.frame.presentationTime == .zero)
            #expect(test.location.starts == 1)
        }
    }

    @MainActor @Test func cancellingRideDuringRecoveryPreventsVideoRestart() async throws {
        try await withRide { test in
            var receipts = test.harness.receipts.makeAsyncIterator()
            try await test.startRide()
            _ = try #require(await receipts.next())
            try await test.beginRecovery()
            #expect(test.ride.phase == .active)
            let acceptedBeforeReconnect = await test.harness.received.count
            test.ride.stop()
            await test.ride.waitUntilStopped()
            #expect(test.ride.phase == .idle)
            #expect(test.location.stops == 1)

            var sleeps = test.clock.sleeps.makeAsyncIterator()
            test.clock.advance(.milliseconds(1500))
            _ = try await test.snapshot { $0.phase == .ready }
            // The session worker enters its monitor only after any retained video start.
            try await test.waitForSleep(.seconds(1), from: &sleeps)
            try await test.expectControlWithoutVideo(expectedStarts: 1)
            #expect(await test.harness.received.count == acceptedBeforeReconnect)
            #expect(test.location.starts == 1)
        }
    }

    #if DEBUG
        @MainActor @Test func locationCallbackPrecedesEachBatchResultButNotErrors() {
            enum Signal: Equatable {
                case callback, unavailable, sample(Double?), other
            }

            let provider = RideLocation()
            var signals: [Signal] = []
            provider.onEvent = { event in
                switch event {
                case .locationCallback: signals.append(.callback)
                case .unavailable: signals.append(.unavailable)
                case .sample(let sample): signals.append(.sample(sample.speed))
                default: signals.append(.other)
                }
            }
            let manager = CLLocationManager()
            let timestamp = Date()
            let positionOnly = CLLocation(
                coordinate: .init(latitude: 10, longitude: 20), altitude: 0, horizontalAccuracy: 5,
                verticalAccuracy: 5, course: 0, speed: -1, timestamp: timestamp.addingTimeInterval(-1))
            let withSpeed = CLLocation(
                coordinate: positionOnly.coordinate, altitude: 0, horizontalAccuracy: 5,
                verticalAccuracy: 5, course: 0, speed: 0, timestamp: timestamp)

            provider.locationManager(manager, didUpdateLocations: [])
            provider.locationManager(manager, didUpdateLocations: [positionOnly])
            provider.locationManager(manager, didUpdateLocations: [positionOnly, withSpeed])
            provider.locationManager(manager, didFailWithError: CLError(.locationUnknown))
            #expect(signals == [.callback, .callback, .sample(nil), .callback, .sample(0), .unavailable])
        }

        @available(iOS 17.4, *)
        @MainActor @Test func liveEncoderSelectionSurvivesRepeatingAnAttempt() async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            try await withRide { test in
                let model = AcceptanceRunModel(connection: test.connection, ride: test.ride, journalRoot: directory)
                await model.begin(model: "Test dash", firmware: "Test firmware", sim: .unknown, conditions: "")
                let runID = try #require(model.activeRun)
                model.startAttempt(.lockLive)
                let first = try #require(model.scope)
                try await test.connect()
                var receipts = test.harness.receipts.makeAsyncIterator()

                model.setSoftwareEncoder(true)
                model.live()
                _ = try #require(await receipts.next())
                model.startAttempt(.lockLive)
                let repeated = try #require(model.scope)
                #expect(repeated != first)
                model.setSoftwareEncoder(false)
                #expect(model.softwareEncoder)

                await model.stopVideo()
                model.live()
                _ = try #require(await receipts.next())
                await model.stopVideo()

                model.setSoftwareEncoder(false)
                model.live()
                _ = try #require(await receipts.next())
                await model.finish()

                let saved = try #require(model.history.first { $0.runID == runID })
                let requests = saved.events.filter { $0.event == AcceptanceFact.encoderRequested.rawValue }
                #expect(requests.compactMap(\.attemptID) == [first.id, repeated.id, repeated.id])
                #expect(requests.compactMap { $0.details.codes["mode"] } == ["software", "software", "automatic"])
            }
        }

        @MainActor @Test func completedAcceptanceExportsOnlyRecordedObservations() async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            try await withRide { test in
                let model = AcceptanceRunModel(connection: test.connection, ride: test.ride, journalRoot: directory)
                await model.begin(model: "", firmware: "", sim: .unknown, conditions: "")
                let runID = try #require(model.activeRun)
                model.startAttempt(.control)
                model.observe(.negative, index: 0, note: "  нет реакции  ")
                model.note("  ")
                model.block("  нет оборудования  ")
                model.startAttempt(.control)
                model.block("нет дэша")
                await model.finish()

                let saved = try #require(model.history.first { $0.runID == runID })
                let attempts = AcceptanceEvaluation(snapshot: saved).attempts(for: .control)
                #expect(attempts.map(\.result) == [.failed, .blocked])
                #expect(Set(attempts.map(\.id)).count == 2)
                let observations = saved.events.filter { $0.event == AcceptanceFact.observation.rawValue }
                try #require(observations.count == 1)
                #expect(observations[0].details.observation?.note == "нет реакции")
                #expect(observations[0].details.codes["mark"] == AcceptanceMark.negative.rawValue)
                let blockers = saved.events.filter { $0.event == AcceptanceFact.blocker.rawValue }
                #expect(blockers.compactMap(\.details.observation?.reason) == ["нет оборудования", "нет дэша"])
                #expect(blockers.compactMap(\.attemptID) == attempts.map(\.id))

                await model.export(runID)
                let files = try #require(model.share?.files)
                defer {
                    if let folder = files.first?.deletingLastPathComponent() {
                        try? FileManager.default.removeItem(at: folder)
                    }
                }
                let reportURL = try #require(files.first { $0.lastPathComponent == "report.md" })
                let report = try String(contentsOf: reportURL, encoding: .utf8)
                for text in ["нет оборудования", "нет дэша", "нет реакции", AcceptanceMark.negative.title] {
                    #expect(report.contains(text))
                }
                let eventsURL = try #require(files.first { $0.lastPathComponent == "events.jsonl" })
                let events = try String(contentsOf: eventsURL, encoding: .utf8).split(separator: "\n")
                #expect(events.count == saved.events.count)
                for line in events {
                    let event = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                    #expect((event?["runID"] as? String).flatMap(UUID.init(uuidString:)) == runID)
                }
            }
        }

        @MainActor @Test func missingAcceptanceRunCannotBeShared() async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            try await withRide { test in
                let model = AcceptanceRunModel(connection: test.connection, ride: test.ride, journalRoot: directory)
                await model.export(UUID())
                #expect(model.share == nil)
                #expect(model.error == "Не удалось подготовить файлы для экспорта.")
                #expect(!model.busy)
            }
        }

        @MainActor @Test func finishingLockAcceptanceStopsRideAndCorrelatesLiveStreams() async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            try await withRide { test in
                let model = AcceptanceRunModel(connection: test.connection, ride: test.ride, journalRoot: directory)
                await model.begin(model: "Test dash", firmware: "Test firmware", sim: .unknown, conditions: "")
                let runID = try #require(model.activeRun)
                model.startAttempt(.lockLive)
                let scope = try #require(model.scope)
                try await test.connect()
                await test.returnToForeground()
                let ready = await test.connection.currentSnapshot()

                test.ride.start()  // A run owns the projection; the ordinary form cannot start it.
                #expect(test.ride.phase == .idle)
                test.location.accuracy = .reducedAccuracy
                model.startRide(with: ready)
                #expect(!model.canMarkLock(with: ready))
                model.startAttempt(.lockNetwork)
                model.live()
                #expect(model.scope == scope)
                #expect(!model.requestedTestVideo)

                var receipts = test.harness.receipts.makeAsyncIterator()
                let first = try #require(await receipts.next())
                try await test.waitForPhase(.active)
                let projecting = try await test.snapshot { $0.phase == .ready && $0.projectionActive }
                try #require(model.canMarkLock(with: projecting))
                test.location.send(TestRideLocation.sample(speed: 10))
                test.location.send(TestRideLocation.sample(speed: 11))
                try #require(test.ride.hasFix)
                model.lockMarker(with: projecting)
                model.scene(active: false)
                test.location.send(.locationCallback)
                test.location.send(.unavailable)
                test.location.send(.locationCallback)
                test.location.send(TestRideLocation.sample(speed: nil))
                test.location.send(.locationCallback)
                test.location.send(TestRideLocation.sample(speed: 0))
                test.ride.setForeground(false)
                await test.connection.setForeground(false)

                try await test.beginRecovery()
                test.clock.advance(.milliseconds(1500))
                let recovered = try await test.firstReceipt(after: first.owner, from: &receipts)
                #expect(recovered.frame.isKeyFrame)
                model.scene(active: true)
                await test.returnToForeground()
                await model.finish()

                #expect(model.activeRun == nil)
                #expect(model.error == nil)
                #expect(test.ride.phase == .idle)
                #expect(test.location.starts == 1)
                #expect(test.location.stops == 1)
                try await test.expectControlWithoutVideo(expectedStarts: 2)
                let saved = try #require(model.history.first { $0.runID == runID })
                try checkRideJournal(saved, scope: scope)
            }
        }

        @MainActor @Test(arguments: [false, true])
        func finishedDiagnosticRideDoesNotAuditOrdinaryProjection(cancelled: Bool) async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let gate = PreparationGateEncoder()
            try await withRide(encoderFactory: preparationThenOrdinary(gate)) { test in
                let model = AcceptanceRunModel(connection: test.connection, ride: test.ride, journalRoot: directory)
                await model.begin(model: "Test dash", firmware: "Test firmware", sim: .unknown, conditions: "")
                let runID = try #require(model.activeRun)
                model.startAttempt(.lockLive)
                try await test.connect()
                await test.returnToForeground()
                var preparations = gate.preparations.makeAsyncIterator()
                model.startRide(with: await test.connection.currentSnapshot())
                _ = try #require(await preparations.next())
                if cancelled { test.ride.stop() } else { await gate.rejectPreparation() }
                try await test.waitForPhase(.idle)
                await model.finish()
                #expect(model.activeRun == nil && model.error == nil)
                #expect(await test.connection.currentSnapshot().videoState == .stopped)

                var frames = test.harness.frames.makeAsyncIterator()
                try await test.connection.startProjection(source: source())
                let first = try #require(await frames.next())
                #expect(first.isKeyFrame)
                #expect(await test.harness.projectionStarts == 1)
                let saved = try await AcceptanceJournal(root: directory).snapshot(runID: runID)
                #expect(saved.status == .finished && !saved.hasEvidenceLoss)
                #expect(!saved.events.contains { $0.event == AcceptanceFact.encodedSample.rawValue })
            }
        }

        @MainActor @Test(arguments: [false, true])
        func stoppedDiagnosticPreparationDoesNotBindOrdinaryProjection(cancelled: Bool) async throws {
            let gate = PreparationGateEncoder()
            try await withDiagnosticProjection(encoderFactory: preparationThenOrdinary(gate)) { test, request in
                let renderer = BindingProbe(source: source())
                let connection = test.connection
                var preparations = gate.preparations.makeAsyncIterator()
                let start = Task {
                    try await connection.startAcceptanceRideProjection(
                        renderer, source: renderer.source, softwareEncoder: false, requestID: request)
                }
                _ = try #require(await preparations.next())
                #expect(renderer.bindings.withLock { $0 } == 1)
                if cancelled { start.cancel() } else { await gate.rejectPreparation() }
                if cancelled {
                    await #expect(throws: CancellationError.self) { try await start.value }
                } else {
                    await #expect(throws: DashVideoError.self) { try await start.value }
                }
                await connection.stopRideProjection(sourceID: renderer.source.id)
                #expect(await connection.currentSnapshot().videoState == .stopped)
                var frames = test.harness.frames.makeAsyncIterator()
                try await connection.startProjection(source: source())
                #expect(try #require(await frames.next()).isKeyFrame)
                #expect(renderer.bindings.withLock { $0 } == 1)
            }
        }

        @MainActor @Test(arguments: [false, true])
        func failedSoftwareProjectionDoesNotOwnOrdinaryReplacement(lateStop: Bool) async throws {
            let factories = OSAllocatedUnfairLock(initialState: 0)
            try await withDiagnosticProjection(encoderFactory: {
                factories.withLock { $0 += 1 }
                return DashVideoEncoder()
            }) { test, request in
                let connection = test.connection
                let renderer = BindingProbe(source: source())
                await test.harness.rejectConfiguration(true)
                let started = try await connection.startAcceptanceRideProjection(
                    renderer, source: renderer.source, softwareEncoder: true, requestID: request)
                #expect(started)
                _ = try await test.snapshot {
                    if case .failed = $0.videoState { return true }
                    return false
                }
                #expect(renderer.bindings.withLock { $0 } == 1)
                #expect(factories.withLock { $0 } == 0)
                if !lateStop {
                    await connection.setAcceptance(nil)
                    await connection.stopRideProjection(sourceID: renderer.source.id)
                    #expect(await connection.currentSnapshot().videoState == .stopped)
                }

                await test.harness.rejectConfiguration(false)
                var frames = test.harness.frames.makeAsyncIterator()
                var sleeps = test.clock.sleeps.makeAsyncIterator()
                let replacement = source()
                try await connection.startProjection(source: replacement)
                let first = try #require(await frames.next())
                #expect(first.isKeyFrame)
                let stops = await test.harness.projectionStops
                if lateStop { await connection.stopRideProjection(sourceID: renderer.source.id) }
                #expect(await test.harness.projectionStops == stops)
                #expect(await connection.requestsProjection(replacement.id))
                #expect(await connection.currentSnapshot().phase == .ready)
                try await test.waitForSleep(.milliseconds(500), from: &sleeps)
                test.clock.advance(.milliseconds(500))
                #expect(try #require(await frames.next()).presentationTime > first.presentationTime)
                #expect(await test.harness.projectionStarts == 2)
                #expect(renderer.bindings.withLock { $0 } == 1)
                #expect(factories.withLock { $0 } == 1)
            }
        }

        @MainActor @Test(arguments: [false, true])
        func cancellationWhileJoiningDiagnosticCloseWithdrawsReplacement(loseSession: Bool) async throws {
            try await withDiagnosticProjection(encoderFactory: { DashVideoEncoder() }) { test, request in
                let connection = test.connection
                let renderer = BindingProbe(source: source())
                var sleeps = test.clock.sleeps.makeAsyncIterator()
                var held = test.harness.heldEnqueues.makeAsyncIterator()
                var stops = test.harness.stops.makeAsyncIterator()
                await test.harness.holdNextEnqueue()
                let started = try await connection.startAcceptanceRideProjection(
                    renderer, source: renderer.source, softwareEncoder: false, requestID: request)
                #expect(started)
                try #require(await held.next() == true)
                let replacement = source()
                let start = Task { try await connection.startProjection(source: replacement) }
                let stopped = await stops.next()
                #expect(stopped == true)
                #expect(await connection.requestsProjection(replacement.id))
                #expect(await test.harness.projectionStarts == 1)
                start.cancel()
                if loseSession {
                    await test.harness.loseSession()
                    do {
                        _ = try await test.snapshot { $0.phase == .recovering }
                    } catch {
                        await test.harness.releaseEnqueue()
                        throw error
                    }
                }
                await test.harness.releaseEnqueue()
                await #expect(throws: CancellationError.self) { try await start.value }
                #expect(!(await connection.requestsProjection(replacement.id)))

                if loseSession {
                    try await test.waitForSleep(.seconds(1), from: &sleeps)
                    test.clock.advance(.seconds(1))
                    try await test.waitForSleep(.milliseconds(1500), from: &sleeps)
                    test.clock.advance(.milliseconds(1500))
                    _ = try await test.snapshot { $0.phase == .ready }
                    try await test.waitForSleep(.seconds(1), from: &sleeps)
                }
                try await test.expectControlWithoutVideo(expectedStarts: 1)

                var frames = test.harness.frames.makeAsyncIterator()
                try await connection.startProjection(source: source())
                #expect(try #require(await frames.next()).isKeyFrame)
                #expect(await test.harness.projectionStarts == 2)
                #expect(renderer.bindings.withLock { $0 } == 1)
            }
        }

        private func preparationThenOrdinary(_ gate: PreparationGateEncoder) -> DashVideoEncoderFactory {
            let first = OSAllocatedUnfairLock(initialState: true)
            return {
                if first.withLock({ value in
                    defer { value = false }
                    return value
                }) {
                    return gate
                }
                return DashVideoEncoder()
            }
        }

        @MainActor private func withDiagnosticProjection(
            encoderFactory: @escaping DashVideoEncoderFactory,
            _ body: @MainActor (RideTestSession, UUID) async throws -> Void
        ) async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let journal = AcceptanceJournal(root: directory)
            let run = UUID(), request = UUID()
            try await journal.start(.init(runID: run, event: AcceptanceJournal.startedEvent))
            try await withRide(encoderFactory: encoderFactory) { test in
                let recorder = AcceptanceRecorder(runID: run, journal: journal)
                let connection = test.connection
                await connection.setAcceptance(recorder)
                await connection.connect(ssid: "video-test", password: "", requestID: request)
                _ = try await test.snapshot { $0.phase == .ready }
                try await body(test, request)
                await connection.stopProjection()
                await connection.setAcceptance(nil)
                recorder.seal()
                try await journal.finish(.init(runID: run, event: AcceptanceJournal.finishedEvent))
            }
        }

        private func checkRideJournal(_ saved: AcceptanceJournal.Snapshot, scope: AcceptanceRecorder.Scope) throws {
            #expect(saved.status == .finished)
            #expect(!saved.hasEvidenceLoss)
            let events = saved.events.filter { $0.attemptID == scope.id }
            let sessions = events.filter { $0.event == AcceptanceFact.sessionOpened.rawValue }
            let started = events.filter { $0.event == AcceptanceFact.liveStarted.rawValue }
            let stopped = events.filter {
                $0.event == AcceptanceFact.liveStopped.rawValue || $0.event == AcceptanceFact.liveFailed.rawValue
            }
            let encoded = events.filter { $0.event == AcceptanceFact.encodedSample.rawValue }
            try #require(sessions.count == 2 && started.count == 2 && stopped.count == 2)
            let streamIDs = started.compactMap(\.streamID)
            let sessionIDs = sessions.compactMap(\.sessionID)
            #expect(Set(streamIDs).count == 2)
            #expect(Set(sessionIDs).count == 2)
            #expect(started.compactMap(\.sessionID) == sessionIDs)
            #expect(stopped.compactMap(\.sessionID) == sessionIDs)
            #expect(stopped.compactMap(\.streamID) == streamIDs)
            for sample in encoded {
                let owner = try #require(started.first { $0.sessionID == sample.sessionID })
                #expect(sample.streamID == owner.streamID)
            }
            for owner in started {
                #expect(encoded.contains { $0.streamID == owner.streamID && ($0.details.counts["idr"] ?? 0) > 0 })
            }

            let rideEvents = events.filter { $0.event.hasPrefix("ride") }
            let expected: [AcceptanceFact] = [.rideRequested, .rideLocationStarted, .rideFirstFix, .rideStopped]
            try #require(rideEvents.map(\.event) == expected.map(\.rawValue))
            #expect(rideEvents[1].details.flags == ["reducedAccuracy": true])
            #expect(rideEvents[1].seq < started[0].seq)
            #expect(rideEvents[2].details.counts.isEmpty && rideEvents[2].details.measurements.isEmpty)
            let background = try #require(events.first { $0.event == AcceptanceFact.backgroundDiagnostics.rawValue })
            #expect(background.details.counts["locationCallback"] == 3)
            #expect(background.details.counts["locationPosition"] == 2)
            #expect(background.details.counts["locationSample"] == 1)
            #expect(background.details.measurements.isEmpty && background.details.codes.isEmpty)
            for key in ["latitude", "longitude", "speed"] {
                #expect(background.details.counts[key] == nil)
            }
            #expect(rideEvents[3].details.codes == ["reason": "finish"])
            #expect(rideEvents[3].seq < stopped[1].seq)
            let lock = try #require(events.first { $0.event == AcceptanceFact.locking.rawValue })
            #expect(rideEvents[2].seq < lock.seq && lock.seq < started[1].seq)
        }
    #endif

    private func source() -> DashFrameSource {
        DashFrameSource(draw: { buffer, _ in
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let pointer = CVPixelBufferGetBaseAddress(buffer) else { return false }
            pointer.initializeMemory(as: UInt8.self, repeating: 0x80, count: CVPixelBufferGetDataSize(buffer))
            return true
        })
    }

    private func wait(
        _ connection: DashConnection,
        matching predicate: (DashConnectionSnapshot) -> Bool
    ) async -> DashConnectionSnapshot? {
        for await value in await connection.updates() {
            if predicate(value) { return value }
        }
        return nil
    }
}

#if DEBUG
    enum CodecInterruption: CaseIterable, Sendable {
        case none, stop, linkLoss
    }

    private final class CodecRecoveryProbe: Sendable {
        let rebuilding: AsyncStream<Void>
        let outcomes: AsyncStream<CodecRecoveryOutcome>
        let release = DispatchSemaphore(value: 0)
        private let rebuildingStarted: AsyncStream<Void>.Continuation
        private let outcomeRecorded: AsyncStream<CodecRecoveryOutcome>.Continuation
        private let counters = OSAllocatedUnfairLock(initialState: (encoders: 0, submissions: 0, preparations: 0))

        init() {
            (rebuilding, rebuildingStarted) = AsyncStream.makeStream()
            (outcomes, outcomeRecorded) = AsyncStream.makeStream()
        }

        var preparations: Int { counters.withLock { $0.preparations } }

        func makeEncoder() -> DashVideoEncoder {
            let first = counters.withLock {
                $0.encoders += 1
                return $0.encoders == 1
            }
            guard first else { return DashVideoEncoder() }
            let encoder = DashVideoEncoder(
                encodeFrame: { [self] session, buffer, pts, properties, flags, callback in
                    let count = counters.withLock {
                        $0.submissions += 1
                        return $0.submissions
                    }
                    if count == 2 { return kVTInvalidSessionErr }
                    return VTCompressionSessionEncodeFrame(
                        session, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
                        frameProperties: properties, infoFlagsOut: flags, outputHandler: callback)
                },
                prepareFrames: { [self] session in
                    let count = counters.withLock {
                        $0.preparations += 1
                        return $0.preparations
                    }
                    if count == 2 {
                        rebuildingStarted.yield(())
                        // VT preparation is synchronous on the encoder's dedicated queue.
                        if release.wait(timeout: .now() + .seconds(10)) == .timedOut {
                            return kVTParameterErr
                        }
                    }
                    return VTCompressionSessionPrepareToEncodeFrames(session)
                })
            encoder.setAcceptanceSink { [outcomeRecorded] fact in
                if case .codecRecovery(_, _, let outcome) = fact {
                    outcomeRecorded.yield(outcome)
                }
            }
            return encoder
        }
    }
#endif

enum RideInterruption: CaseIterable, Sendable {
    case revoked, onceExpired, providerDenied, locationFailure, producerFailure, disconnect
}

enum MapOpeningInterruption: CaseIterable, Sendable {
    case reconnect, stopWhileOpening, stopWhileWaiting, terminal
}

@MainActor
private final class MapPreparationGate {
    let openings: AsyncStream<Void>
    private let opening: AsyncStream<Void>.Continuation
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false
    private let starts = OSAllocatedUnfairLock(initialState: 0)

    init() { (openings, opening) = AsyncStream.makeStream() }

    var sourceStarts: Int { starts.withLock { $0 } }

    func prepare(_ renderer: RideFrameSource) async -> (source: DashFrameSource, rejectedArchives: Bool) {
        if !released {
            await withCheckedContinuation { continuation in
                waiting = continuation
                opening.yield(())
            }
        }
        let base = renderer.source
        let source = DashFrameSource(
            id: base.id, speed: base.speed, codecRecoveryAllowed: base.codecRecoveryAllowed,
            schedule: .init(
                start: { [starts] in starts.withLock { $0 += 1 } },
                prepare: { _, _, _ in }, beginTick: { _, _ in }, finishTick: {}, stop: {}),
            draw: base.draw)
        return (source, false)
    }

    func release() {
        released = true
        waiting?.resume()
        waiting = nil
    }
}

@MainActor
private func withRide(
    authorization: CLAuthorizationStatus = .authorizedWhenInUse,
    encoderFactory: @escaping DashVideoEncoderFactory = { DashVideoEncoder() },
    mapPreparation: MapPreparationGate? = nil,
    _ body: @MainActor (RideTestSession) async throws -> Void
) async throws {
    let test = RideTestSession(
        authorization: authorization, encoderFactory: encoderFactory, mapPreparation: mapPreparation)
    do {
        try await body(test)
    } catch {
        await test.cleanUp()
        throw error
    }
    await test.cleanUp()
}

@MainActor
private final class RideTestSession {
    let harness = VideoConnectionHarness()
    let clock = ConnectionTestClock()
    let connection: DashConnection
    let location: TestRideLocation
    let ride: DashRide

    init(
        authorization: CLAuthorizationStatus = .authorizedWhenInUse,
        encoderFactory: @escaping DashVideoEncoderFactory = { DashVideoEncoder() },
        mapPreparation: MapPreparationGate? = nil,
        routeProvider: RideNavigation.RouteProvider? = nil,
        speechPlayback: (any RideSpeechPlayback)? = nil
    ) {
        connection = DashConnection(services: harness.services, timing: clock.timing, encoderFactory: encoderFactory)
        let location = TestRideLocation(authorization: authorization)
        self.location = location
        ride = DashRide(
            connection: connection, mapDirectory: mapPreparation == nil ? nil : .temporaryDirectory,
            openMap: { _, renderer, _ in
                let gate = try #require(mapPreparation)
                return await gate.prepare(renderer)
            },
            makeLocation: { location },
            makeNavigation: { [clock] observer in
                if let routeProvider {
                    return RideNavigation(timing: clock.timing, voiceObserver: observer, provider: routeProvider)
                }
                return RideNavigation(voiceObserver: observer)
            }, speechPlayback: speechPlayback)
    }

    func sendLocation(longitude: Double) {
        location.send(
            .sample(
                RideLocationSample(
                    coordinate: .init(latitude: 0, longitude: longitude), horizontalAccuracy: 5,
                    speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil, measuredAt: clock.timing.now())))
    }

    func connect() async throws {
        await connection.connect(ssid: "video-test", password: "")
        _ = try await snapshot { $0.phase == .ready }
    }

    func returnToForeground() async {
        await connection.setForeground(true)
        ride.update(await connection.currentSnapshot())
        ride.setForeground(true)
    }

    func startRide() async throws {
        try await connect()
        await returnToForeground()
        ride.start()
        try await waitForPhase(.active)
    }

    func snapshot(matching predicate: (DashConnectionSnapshot) -> Bool) async throws -> DashConnectionSnapshot {
        for await value in await connection.updates() {
            ride.update(value)
            if predicate(value) { return value }
        }
        throw CancellationError()
    }

    func waitForPhase(_ expected: DashRide.Phase) async throws {
        while true {
            let (changes, changed) = AsyncStream<Void>.makeStream()
            defer { changed.finish() }
            let current = withObservationTracking {
                ride.phase
            } onChange: {
                changed.yield(())
            }
            if current == expected { return }
            var iterator = changes.makeAsyncIterator()
            guard await iterator.next() != nil else { throw CancellationError() }
        }
    }

    nonisolated func waitForSleep(
        _ duration: Duration, from sleeps: inout AsyncStream<Duration>.Iterator
    ) async throws {
        while let next = await sleeps.next() {
            if next == duration { return }
        }
        throw CancellationError()
    }

    nonisolated func firstReceipt(
        after owner: UUID, from receipts: inout AsyncStream<VideoConnectionHarness.Receipt>.Iterator
    ) async throws -> VideoConnectionHarness.Receipt {
        while let receipt = await receipts.next() {
            if receipt.owner != owner { return receipt }
        }
        throw CancellationError()
    }

    func beginRecovery() async throws {
        var sleeps = clock.sleeps.makeAsyncIterator()
        try await waitForSleep(.seconds(1), from: &sleeps)
        await harness.loseSession()
        _ = try await snapshot { $0.phase == .recovering }
        clock.advance(.seconds(1))
        try await waitForSleep(.milliseconds(1500), from: &sleeps)
        _ = try await snapshot { $0.phase == .recovering && $0.videoState == .stopped }
    }

    func expectControlWithoutVideo(expectedStarts: Int) async throws {
        let stopped = try await snapshot { !$0.projectionActive }
        #expect(stopped.phase == .ready)
        #expect(stopped.videoState == .stopped)
        #expect(await harness.projectionStarts == expectedStarts)
    }

    func cleanUp() async {
        ride.stop()
        await ride.waitUntilStopped()
        await connection.disconnect()
    }
}

@MainActor
private final class TestRideLocation: RideLocationProviding {
    var authorization: CLAuthorizationStatus
    var accuracy: CLAccuracyAuthorization = .fullAccuracy
    var onEvent: (@MainActor (RideLocationEvent) -> Void)?
    private(set) var requests = 0
    private(set) var starts = 0
    private(set) var stops = 0

    init(authorization: CLAuthorizationStatus) { self.authorization = authorization }

    static func sample(speed: Double?) -> RideLocationEvent {
        .sample(
            RideLocationSample(
                coordinate: CLLocationCoordinate2D(latitude: 55, longitude: 37), horizontalAccuracy: 5,
                speed: speed, speedAccuracy: nil, course: nil, courseAccuracy: nil,
                measuredAt: DashTiming.continuous.now()))
    }

    func requestAccess() { requests += 1 }
    func start() { starts += 1 }
    func stop() { stops += 1 }
    func send(_ event: RideLocationEvent) { onEvent?(event) }

    func changeAuthorization(_ value: CLAuthorizationStatus) {
        authorization = value
        send(.authorizationChanged)
    }
}

@MainActor
private final class ReconnectSpeechProbe: RideSpeechPlayback {
    let utterances: AsyncStream<RideVoiceCue.Content>
    private let continuation: AsyncStream<RideVoiceCue.Content>.Continuation

    init() { (utterances, continuation) = AsyncStream.makeStream() }

    func play(_ content: RideVoiceCue.Content) -> Bool {
        continuation.yield(content)
        return true
    }
    func stop() {}
}

#if DEBUG && os(iOS)
    private final class BindingProbe: AcceptanceLiveRendering {
        let source: DashFrameSource
        let bindings = OSAllocatedUnfairLock(initialState: 0)

        init(source: DashFrameSource) { self.source = source }
        func bind(streamID: UUID) { bindings.withLock { $0 += 1 } }
    }
#endif

private actor VideoConnectionHarness {
    struct Receipt: Sendable {
        let owner: UUID
        let frame: EncodedAccessUnit
    }
    nonisolated let receipts: AsyncStream<Receipt>
    private let receipt: AsyncStream<Receipt>.Continuation
    private var owner = UUID()
    private var rejects = false
    private var rejectsNextFrame = false
    private var sessionFailure: String?
    private var guidanceFeed: K1GGuidanceFeed?
    private(set) var configuration: Data?
    private var active = false
    private(set) var received: [EncodedAccessUnit] = []
    nonisolated let frames: AsyncStream<EncodedAccessUnit>
    private let continuation: AsyncStream<EncodedAccessUnit>.Continuation
    private var signal: AsyncStream<DashSessionHandle.Signal>.Continuation?
    private var enqueueGate: CheckedContinuation<Void, Never>?
    private var hold = false
    private(set) var projectionStarts = 0
    private(set) var projectionStops = 0
    private(set) var mediaCommands: [String?] = []
    nonisolated let heldEnqueues: AsyncStream<Bool>
    nonisolated let stops: AsyncStream<Bool>
    private let heldEnqueue: AsyncStream<Bool>.Continuation
    private let stopped: AsyncStream<Bool>.Continuation

    init() {
        (frames, continuation) = AsyncStream.makeStream()
        (receipts, receipt) = AsyncStream.makeStream()
        (heldEnqueues, heldEnqueue) = AsyncStream.makeStream()
        (stops, stopped) = AsyncStream.makeStream()
    }

    nonisolated var services: DashConnectionServices {
        DashConnectionServices(
            join: { _, _ in },
            link: { _ in
                try DashLink(
                    ssid: "video-test", interfaceName: "lo0", interfaceIndex: 1,
                    address: "127.0.0.1", netmask: "255.0.0.0")
            },
            open: { _ in await self.handle() }
        )
    }

    func rejectConfiguration(_ value: Bool) { rejects = value }
    func rejectNextEnqueue() { rejectsNextFrame = true }
    func holdNextEnqueue() { hold = true }
    func releaseEnqueue() {
        enqueueGate?.resume()
        enqueueGate = nil
    }
    func loseSession(notify: Bool = true) {
        let reason = "test network lost"
        sessionFailure = reason
        if notify { signal?.yield(.ended(reason)) }
    }

    func currentGuidance(at date: Date) -> K1GGuidanceSnapshot? { guidanceFeed?.snapshot(at: date) }

    private func setGuidanceFeed(_ feed: K1GGuidanceFeed, owner: UUID) {
        guard self.owner == owner else { return }
        guidanceFeed = feed
    }

    private func terminalFailure(owner: UUID) -> String? { self.owner == owner ? sessionFailure : nil }

    private func handle() -> DashSessionHandle {
        owner = UUID()
        let current = owner
        active = false
        sessionFailure = nil
        guidanceFeed = nil
        configuration = nil
        let (events, signal) = AsyncStream<DashSessionHandle.Signal>.makeStream()
        self.signal = signal
        return DashSessionHandle(
            run: {}, close: { _ in signal.finish() }, events: { events }, setTrafficPaused: { _ in },
            updateMedia: { await self.recordMedia($0, owner: current) },
            setGuidanceFeed: { await self.setGuidanceFeed($0, owner: current) },
            video: DashVideoDestination(
                start: { await self.setActive(true, owner: current) },
                stop: { await self.setActive(false, owner: current) },
                configure: { await self.configure($0, owner: current) },
                enqueue: { await self.receive($0, owner: current) }
            ),
            terminalFailure: { await self.terminalFailure(owner: current) }
        )
    }

    private func setActive(_ value: Bool, owner: UUID) {
        guard self.owner == owner else { return }
        active = value
        if value {
            projectionStarts += 1
        } else {
            projectionStops += 1
            stopped.yield(true)
        }
        signal?.yield(.projection(value))
    }
    private func recordMedia(_ media: K1GMediaSnapshot?, owner: UUID) {
        guard self.owner == owner else { return }
        mediaCommands.append(media?.title)
    }

    private func configure(_ data: Data, owner: UUID) -> Bool {
        guard self.owner == owner, active, !rejects else { return false }
        configuration = data
        return true
    }
    private func receive(_ frame: EncodedAccessUnit, owner: UUID) async -> K1GProjectionEnqueueResult {
        if hold {
            hold = false
            await withCheckedContinuation { continuation in
                enqueueGate = continuation
                heldEnqueue.yield(true)
            }
        }
        guard self.owner == owner, sessionFailure == nil else { return .closed }
        guard active else { return .notProjecting }
        if rejectsNextFrame {
            rejectsNextFrame = false
            return .closed
        }
        received.append(frame)
        continuation.yield(frame)
        receipt.yield(Receipt(owner: owner, frame: frame))
        return .accepted
    }
}

private actor PreparationGateEncoder: DashVideoEncoding {
    nonisolated let output: AsyncThrowingStream<DashEncodedFrame, any Error>
    nonisolated let preparations: AsyncStream<Void>
    private let prepared: AsyncStream<Void>.Continuation
    private let finished: AsyncThrowingStream<DashEncodedFrame, any Error>.Continuation
    private var waiter: CheckedContinuation<Void, any Error>?

    init() {
        (output, finished) = AsyncThrowingStream.makeStream()
        (preparations, prepared) = AsyncStream.makeStream()
    }
    func prepare() async throws {
        try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
            prepared.yield(())
        }
    }
    func submit(
        source: DashFrameSource, presentationTime: Duration, profile: DashVideoProfile, epoch: UInt64
    ) async throws -> Bool { false }
    func acknowledge(_ id: UInt64) {}
    func rejectPreparation() {
        waiter?.resume(throwing: DashVideoError.invalidOutput("test preparation rejected"))
        waiter = nil
    }
    func close() {
        waiter?.resume(throwing: CancellationError())
        waiter = nil
        finished.finish()
    }
}
