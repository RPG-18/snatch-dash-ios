import CoreLocation
import CoreMedia
import CoreVideo
import Foundation
import Testing
import ThorMapKit
import VideoToolbox
import os

@testable import SnatchDash

@Suite struct RideMapSourceTests {
    enum Archives: CaseIterable, Sendable {
        case missing, corrupt, covered, outside, waiting, overLimit
    }

    @Test(arguments: Archives.allCases)
    func freeRideSelectsMapOrGeographicReserve(_ archives: Archives) async throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appending(path: "maps")
        if archives != .missing {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let pack = directory.appending(path: "north.pmtiles")
            switch archives {
            case .corrupt: try Data("PMTiles not valid".utf8).write(to: pack)
            case .covered, .outside, .waiting: try northPack().write(to: pack)
            case .overLimit:
                let archive = try northPack()
                for index in 0..<65 {
                    try archive.write(to: directory.appending(path: "\(index).pmtiles"))
                }
            case .missing: break
            }
        }
        let navigation = RideNavigation()
        await navigation.start()
        let ride = RideFrameSource(navigation: navigation)
        let map = try await RideMapSource.open(directory: directory)
        #expect(map.rejectedArchives == (archives == .corrupt || archives == .overLimit))
        let timing = DashTiming.continuous
        if archives != .waiting {
            await navigation.receive(
                .measurement(
                    RideLocationSample(
                        coordinate: CLLocationCoordinate2D(
                            latitude: archives == .outside ? 45 : -0.00549,
                            longitude: archives == .outside ? 45 : 0.00549), horizontalAccuracy: 5,
                        speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil, measuredAt: timing.now()),
                    reducedAccuracy: false))
        }
        let buffer = try makePaddedBuffer()
        let schedule = try #require(map.source(for: ride).schedule)
        let preparations = OSAllocatedUnfairLock(initialState: 0)
        let selection = DashFrameSchedule(
            start: schedule.start,
            prepare: { timing, deadline, profile in
                let miss =
                    archives == .covered
                    && preparations.withLock {
                        $0 += 1
                        return $0 == 1
                    }
                try await schedule.prepare(timing, miss ? timing.now() - .milliseconds(1) : deadline, profile)
            },
            beginTick: schedule.beginTick, finishTick: schedule.finishTick, stop: schedule.stop)
        try schedule.start()
        do {
            let expected: FrameKind =
                switch archives {
                case .covered: .map
                case .waiting: .statusOnly
                default: .navigationOnly
                }
            let info = try await select(expected, map: map, schedule: selection, buffer: buffer, timing: timing)
            if archives == .covered { #expect(preparations.withLock { $0 } >= 2) }
            #expect(info.kind == expected)
            #expect(info.riderState == (archives == .waiting ? .lost : .available))
            #expect(info.guidance == .freeRide)
            #expect(info.width == 526 && info.height == 300)
        } catch {
            try await schedule.stop()
            throw error
        }
        try await schedule.stop()
    }

    @Test func downloadedMapRendersAndUpdatesBetweenReaders() async throws {
        let root = try MapTestFiles.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try MapTestFiles.archive()
        let replacement = try MapTestFiles.archive("next version")
        let fixture = MapPackManagerTests.Scenario(root: root, packs: ["north": original])
        try await fixture.install("north", bytes: original)
        try await verifyDownloadedMapAndQueueReplacement(fixture, replacement: replacement)
        let installed = try await mapTestWait(await fixture.manager.updates()) { snapshot in
            snapshot.operations.last?.phase == .complete
        }
        #expect(installed.inventory.first?.size == Int64(replacement.count))
        #expect(try Data(contentsOf: fixture.store.file(named: "north.pmtiles")) == replacement)
        try await verifyDownload(fixture, expected: .map)
        let removal = try await fixture.manager.remove("north")
        _ = try await fixture.wait(removal, .complete)
        try await verifyDownload(fixture, expected: .navigationOnly)
    }

    private func verifyDownloadedMapAndQueueReplacement(
        _ fixture: MapPackManagerTests.Scenario, replacement: Data
    ) async throws {
        let map = try await RideMapSource.open(
            directory: fixture.store.maps, access: fixture.access, packStore: fixture.store)
        #expect(try await renderDownloadedMap(map, expected: .map) == .map)
        await fixture.catalog.set(generation: "replacement", packs: ["north": replacement])
        _ = try await fixture.manager.refreshCatalog(allowsCellular: false)
        let update = try await fixture.manager.install("north", allowsCellular: false)
        let request = try await mapTestWait(fixture.transfer.requests) { _ in true }
        try fixture.transfer.finish(request, bytes: replacement)
        _ = try await fixture.wait(update, .waitingForReaders)
        #expect(try Data(contentsOf: fixture.store.file(named: "north.pmtiles")) != replacement)
        #expect(try await renderDownloadedMap(map, expected: .map) == .map)
    }

    private func verifyDownload(_ fixture: MapPackManagerTests.Scenario, expected: FrameKind) async throws {
        let map = try await RideMapSource.open(
            directory: fixture.store.maps, access: fixture.access, packStore: fixture.store)
        #expect(try await renderDownloadedMap(map, expected: expected) == expected)
    }

    private func renderDownloadedMap(_ map: RideMapSource, expected: FrameKind) async throws -> FrameKind {
        let navigation = RideNavigation()
        await navigation.start()
        let timing = DashTiming.continuous
        await navigation.receive(
            .measurement(
                RideLocationSample(
                    coordinate: CLLocationCoordinate2D(latitude: -0.00549, longitude: 0.00549), horizontalAccuracy: 5,
                    speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil, measuredAt: timing.now()),
                reducedAccuracy: false))
        let schedule = try #require(map.source(for: RideFrameSource(navigation: navigation)).schedule)
        try schedule.start()
        do {
            let frame = try await select(
                expected, map: map, schedule: schedule, buffer: makePaddedBuffer(), timing: timing)
            try await schedule.stop()
            return frame.kind
        } catch {
            try await schedule.stop()
            throw error
        }
    }

    @Test func mapReturnsAfterReenteringCoverageInSameStream() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try northPack().write(to: directory.appending(path: "north.pmtiles"))

        let navigation = RideNavigation()
        await navigation.start()
        let map = try await RideMapSource.open(directory: directory)
        let ride = RideFrameSource(navigation: navigation)
        let schedule = try #require(map.source(for: ride).schedule)
        let buffer = try makePaddedBuffer()
        let timing = DashTiming.continuous
        let covered = CLLocationCoordinate2D(latitude: -0.00549, longitude: 0.00549)
        let outside = CLLocationCoordinate2D(latitude: 45, longitude: 45)
        let legs: [(CLLocationCoordinate2D, FrameKind)] = [
            (covered, .map), (outside, .navigationOnly), (covered, .map),
        ]

        try schedule.start()
        do {
            for (coordinate, expected) in legs {
                await navigation.receive(
                    .measurement(
                        RideLocationSample(
                            coordinate: coordinate, horizontalAccuracy: 5,
                            speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil, measuredAt: timing.now()),
                        reducedAccuracy: false))
                let frame = try await select(expected, map: map, schedule: schedule, buffer: buffer, timing: timing)
                #expect(frame.riderState == .available)
                #expect(frame.guidance == .freeRide)
            }
        } catch {
            try await schedule.stop()
            throw error
        }
        try await schedule.stop()
        await navigation.stop()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func videoToolboxPreservesMapAndReserveRaster(hasMap: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if hasMap { try northPack().write(to: directory.appending(path: "north.pmtiles")) }

        let map = try await RideMapSource.open(directory: directory)
        let navigation = RideNavigation()
        await navigation.start()
        let ride = RideFrameSource(navigation: navigation)
        await navigation.receive(
            .measurement(
                RideLocationSample(
                    coordinate: .init(latitude: -0.00549, longitude: 0.00549), horizontalAccuracy: 5,
                    speed: 4, speedAccuracy: nil, course: 90, courseAccuracy: nil,
                    measuredAt: DashTiming.continuous.now()), reducedAccuracy: false))
        let source = map.source(for: ride)
        let originals = OSAllocatedUnfairLock(initialState: [Duration: [Int]]())
        let record = DashFrameSource(
            speed: source.speed, schedule: source.schedule, sceneGeneration: source.sceneGeneration
        ) { buffer, pts in
            guard case .frame(let info) = try map.select(into: buffer),
                info.kind == (hasMap ? .map : .navigationOnly)
            else { return false }
            let pixels = try Self.colors(in: buffer)
            originals.withLock { $0[pts] = pixels }
            return true
        }
        let frames = AsyncStream<(Data, EncodedAccessUnit)>.makeStream()
        let config = OSAllocatedUnfairLock(initialState: Data())
        let destination = DashVideoDestination(
            start: {}, stop: { frames.continuation.finish() },
            configure: { bytes in
                config.withLock { $0 = bytes }
                return true
            },
            enqueue: { frame in
                frames.continuation.yield((config.withLock { $0 }, frame))
                return .accepted
            })
        let pipeline = DashVideoPipeline(destination: destination)
        var incoming = frames.stream.makeAsyncIterator()
        try await pipeline.start(source: record)
        let encoded = await incoming.next()
        await pipeline.stop()

        let (parameters, frame) = try #require(encoded)
        #expect(frame.isKeyFrame)
        let expected = try #require(originals.withLock { $0[frame.presentationTime] })
        let actual = try Self.decode(configuration: parameters, accessUnit: frame.annexB)
        try #require(actual.count == expected.count)
        let differences = zip(actual, expected).map { abs($0 - $1) }
        #expect(differences.reduce(0, +) < actual.count * 18)
        #expect((differences.max() ?? 0) < 70)
    }

    @Test(.timeLimit(.minutes(1)))
    func frameTickSeparatesRepeatExpiryAndMissingBuffer() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outcomes = OSAllocatedUnfairLock(initialState: [RideMapDiagnostics.Outcome]())
        let map = try await RideMapSource.open(
            directory: directory,
            diagnostics: .init { _, outcome in outcomes.withLock { $0.append(outcome) } })
        let navigation = RideNavigation()
        let ride = RideFrameSource(navigation: navigation)
        let source = map.source(for: ride)
        let schedule = try #require(source.schedule)
        let buffer = try makePaddedBuffer()
        let timing = DashTiming.continuous
        try schedule.start()
        do {
            schedule.beginTick(.moving, false)
            #expect(try !source.draw(buffer, .zero))
            schedule.finishTick()
            let first = try await select(.statusOnly, map: map, schedule: schedule, buffer: buffer, timing: timing)

            let firstPTS = Duration.milliseconds(250)
            schedule.beginTick(.moving, false)
            try #require(try source.draw(buffer, firstPTS))
            schedule.finishTick()
            let firstOutcome = try #require(outcomes.withLock { $0.last })
            guard case let .frame(firstAge, _, firstRecordedPTS) = firstOutcome else {
                Issue.record("The first output frame was not recorded")
                try await schedule.stop()
                return
            }
            #expect(firstRecordedPTS == firstPTS)
            #expect(firstAge >= first.age)

            let repeatPTS = Duration.milliseconds(500)
            schedule.beginTick(.moving, false)
            try #require(try source.draw(buffer, repeatPTS))
            schedule.finishTick()
            let repeatOutcome = try #require(outcomes.withLock { $0.last })
            guard case let .frame(age, repeated, pts) = repeatOutcome else {
                Issue.record("The selected snapshot was not recorded")
                try await schedule.stop()
                return
            }
            #expect(repeated)
            #expect(pts == repeatPTS)
            #expect(age >= firstAge && age <= .milliseconds(500))

            schedule.beginTick(.moving, false)
            schedule.finishTick()
            try await timing.sleep(.milliseconds(501) - age)
            schedule.beginTick(.moving, false)
            #expect(try !source.draw(buffer, .milliseconds(750)))
            schedule.finishTick()

            let recorded = outcomes.withLock { $0 }
            #expect(recorded.contains(.prepared))
            #expect(
                recorded.filter { $0 != .prepared } == [
                    .skipped(.notReady, count: 1), firstOutcome, repeatOutcome, .skipped(.noBuffer, count: 1),
                    .skipped(.expired, count: 1),
                ])
        } catch {
            try await schedule.stop()
            throw error
        }
        try await schedule.stop()
    }

    @Test(arguments: [499_999_999, 500_000_000, 500_000_001])
    func movingFrameAgeLimitIsInclusive(_ nanoseconds: Int64) {
        let age = Duration.nanoseconds(nanoseconds)
        let pts = Duration.seconds(2)
        let outcome = RideMapDiagnostics.Outcome.selected(age: age, repeated: true, pts: pts, profile: .moving)
        if nanoseconds > 500_000_000 {
            #expect(outcome == .skipped(.expired, count: 1))
        } else {
            #expect(outcome == .frame(age: age, repeated: true, pts: pts))
        }
    }

    @Test(arguments: [5, 6])
    func missedTicksAndVisiblePausesHaveSeparateLimits(_ skipped: Int) {
        var ticks = RideMapDiagnostics.MovingTicks()
        ticks.record(.skipped(.missedWake, count: skipped - 1))
        ticks.record(.skipped(.noBuffer, count: 1))
        for _ in skipped..<100 { ticks.record(.frame(age: .zero, repeated: true, pts: .zero)) }

        #expect(ticks.planned == 100)
        #expect(ticks.meetsSkipLimit == (skipped == 5))
        #expect(RideMapDiagnostics.meetsVisiblePauseLimit(.seconds(1)) == true)
        #expect(RideMapDiagnostics.meetsVisiblePauseLimit(.seconds(1) + .nanoseconds(1)) == false)
        #expect(RideMapDiagnostics.meetsVisiblePauseLimit(nil) == nil)
    }

    @Test func indexedLimitPreservesOtherRegionsAndBudgetIsNotRecoverable() throws {
        let first = try MapRegion(file: URL(fileURLWithPath: "/first.pmtiles"), code: "first", sha256: Data(count: 32))
        let second = try MapRegion(
            file: URL(fileURLWithPath: "/second.pmtiles"), code: "second", sha256: Data(count: 32))
        var regions = [first, second]
        #expect(!RideMapSource.rejectRegions(&regions, cause: .budget, failedIndex: 0))
        #expect(!RideMapSource.rejectRegions(&regions, cause: .limit, failedIndex: 2))
        #expect(regions.count == 2)
        #expect(RideMapSource.rejectRegions(&regions, cause: .limit, failedIndex: 0))
        #expect(regions.map(\.code) == ["second"])
    }

    @Test func pressureFlushAppliesOnlyTheLatestPairAfterBusyStop() throws {
        let error = OSAllocatedUnfairLock<ThorMapError?>(initialState: .busy)
        let changes = OSAllocatedUnfairLock(initialState: [String]())
        let pressure = RideMapPressure { thermal, memory in
            if let error = error.withLock({ $0 }) { throw error }
            changes.withLock { $0.append("\(thermal),\(memory)") }
        }
        try pressure.update(.memory(true))
        try pressure.update(.thermal(true))
        try pressure.update(.memory(false))
        #expect(throws: ThorMapError.busy) { try pressure.flush() }
        error.withLock { $0 = nil }
        try pressure.flush()
        try pressure.flush()
        #expect(changes.withLock { $0 } == ["true,false"])
        error.withLock { $0 = .budget }
        #expect(throws: ThorMapError.budget) { try pressure.update(.thermal(false)) }
    }

    @Test func pressureSignalsPreserveEachOthersState() throws {
        let changes = OSAllocatedUnfairLock(initialState: [String]())
        let pressure = RideMapPressure { thermal, memory in
            changes.withLock { $0.append("\(thermal),\(memory)") }
        }
        try pressure.update(.memory(true))
        try pressure.update(.thermal(true))
        try pressure.update(.memory(false))
        try pressure.update(.thermal(false))
        #expect(changes.withLock { $0 } == ["false,true", "true,true", "true,false", "false,false"])
    }

    #if DEBUG
        @Test(.timeLimit(.minutes(1)))
        func routeReplacementDropsBusyEncoderOutputAndKeepsCamera() async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try northPack().write(to: directory.appending(path: "north.pmtiles"))
            let origin = GeoPoint(latitude: -0.00549, longitude: 0.00549)
            let east = GeoPoint(latitude: origin.latitude, longitude: origin.longitude + 0.004)
            let north = GeoPoint(latitude: origin.latitude + 0.004, longitude: origin.longitude)
            let navigation = RideNavigation { _, goal, _ in
                let route = RideRoute(
                    geometry: [origin, goal], sections: [RideRoute.Section](),
                    traffic: [goal == east ? .hard : .free], providerMeters: 430, secondsWithTraffic: 120)
                return route.map { [$0] } ?? []
            }
            await navigation.start()
            var updates = await navigation.guidanceUpdates().makeAsyncIterator()
            let map = try await RideMapSource.open(directory: directory, engine: navigation.mapEngine())
            let ride = RideFrameSource(navigation: navigation)
            await projectionFix(origin, navigation: navigation)
            try await choose(east, navigation: navigation, updates: &updates)
            let callback = RouteFrameCallbackGate()
            let encoder = DashVideoEncoder { session, buffer, pts, properties, flags, handler in
                callback.encode(session, buffer, pts, properties, flags, handler)
            }
            let output = AsyncStream<(Int, Data, EncodedAccessUnit)>.makeStream(bufferingPolicy: .bufferingOldest(16))
            let deliveries = AsyncStream<Duration>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let delivery = OSAllocatedUnfairLock(initialState: (configuration: Data(), phase: 0))
            let destination = DashVideoDestination(
                start: {},
                stop: {
                    output.continuation.finish()
                    deliveries.continuation.finish()
                },
                configure: { bytes in
                    delivery.withLock { $0.configuration = bytes }
                    return true
                },
                enqueue: { unit in
                    delivery.withLock {
                        #expect(unit.codecGeneration?.isValid == true)
                        if case .dropped = output.continuation.yield(($0.phase, $0.configuration, unit)) {
                            Issue.record("Frame delivery overflowed")
                        }
                        deliveries.continuation.yield(unit.presentationTime)
                    }
                    return .accepted
                })
            let pipeline = DashVideoPipeline(destination: destination, encoderFactory: { encoder })
            var frames = output.stream.makeAsyncIterator()
            var delivered = deliveries.stream.makeAsyncIterator()
            var held = callback.held.makeAsyncIterator()
            try await pipeline.start(source: map.source(for: ride))
            do {
                let red = try await frame(in: 0, from: &frames)
                let oldGeneration = try #require(red.1.codecGeneration)
                callback.arm()
                try #require(await held.next() != nil)
                callback.release()
                // Keep a delivered frame of the old phase queued while revoking a different, held frame.
                var queuedPTS = try #require(await delivered.next())
                while queuedPTS <= red.1.presentationTime {
                    queuedPTS = try #require(await delivered.next())
                }
                callback.arm()
                try #require(await held.next() != nil)

                await projectionFix(origin, navigation: navigation)
                try await choose(north, navigation: navigation, updates: &updates)
                #expect(!oldGeneration.isValid)
                delivery.withLock { $0.phase = 1 }
                callback.release()
                let queued = try #require(await frames.next())
                #expect(queued.0 == 0)
                #expect(queued.2.codecGeneration?.isValid == false)
                let green = try await frame(in: 1, from: &frames)
                #expect(green.1.presentationTime > queued.2.presentationTime)

                callback.arm()
                try #require(await held.next() != nil)
                await navigation.receive(.command(.cancel))
                delivery.withLock { $0.phase = 2 }
                callback.release()
                let clear = try await frame(in: 2, from: &frames)
                #expect(clear.1.presentationTime > green.1.presentationTime)

                let redPixels = try Self.decode(
                    configuration: red.0, accessUnit: red.1.annexB, sample: Self.routePixels)
                let greenPixels = try Self.decode(
                    configuration: green.0, accessUnit: green.1.annexB, sample: Self.routePixels)
                let clearPixels = try Self.decode(
                    configuration: clear.0, accessUnit: clear.1.annexB, sample: Self.routePixels)
                #expect(redPixels[0] > clearPixels[0] + 30)
                #expect(greenPixels[1] > clearPixels[1] + 30)
                #expect(greenPixels[0] < redPixels[0] / 2)
                #expect(clearPixels[1] < greenPixels[1] / 2)
                // The four off-route corner samples are at the same camera pose.
                let difference = zip(greenPixels.dropFirst(2), clearPixels.dropFirst(2)).map { abs($0 - $1) }
                #expect(difference.reduce(0, +) < 100)
            } catch {
                callback.release()
                await pipeline.stop()
                await navigation.stop()
                throw error
            }
            await pipeline.stop()
            await navigation.stop()
        }

        private func frame(
            in phase: Int, from frames: inout AsyncStream<(Int, Data, EncodedAccessUnit)>.Iterator
        ) async throws -> (Data, EncodedAccessUnit) {
            var next = try #require(await frames.next())
            while next.0 < phase { next = try #require(await frames.next()) }
            try #require(next.0 == phase)
            #expect(next.2.codecGeneration?.isValid == true)
            #expect(next.2.isKeyFrame)
            return (next.1, next.2)
        }

        private func projectionFix(_ origin: GeoPoint, navigation: RideNavigation) async {
            await navigation.receive(
                .measurement(
                    RideLocationSample(
                        coordinate: .init(latitude: origin.latitude, longitude: origin.longitude),
                        horizontalAccuracy: 5, speed: nil, speedAccuracy: nil, course: nil, courseAccuracy: nil,
                        measuredAt: DashTiming.continuous.now()), reducedAccuracy: false))
        }

        private func choose(
            _ goal: GeoPoint, navigation: RideNavigation, updates: inout AsyncStream<RideNavigation.Guidance>.Iterator
        ) async throws {
            await navigation.receive(.command(.setDestination(goal)))
            while let status = await updates.next() {
                switch status {
                case .choosing(let options):
                    await navigation.receive(.command(.select(request: options.request, index: 0)))
                case .following:
                    return
                case .unavailable(let failure, _):
                    throw failure
                default: break
                }
            }
            throw CancellationError()
        }

        private static func routePixels(in buffer: CVPixelBuffer) throws -> [Int] {
            try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let bytes = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            var red = 0
            var green = 0
            for y in 60..<240 {
                for x in 120..<410 {
                    let i = y * stride + x * 4
                    let (b, g, r) = (bytes[i], bytes[i + 1], bytes[i + 2])
                    if r > 165, g < 95, b < 95 { red += 1 }
                    if g > 165, r < 95, b < 95 { green += 1 }
                }
            }
            var sample = [red, green]
            for y in [28, 268] {
                for x in [28, 498] {
                    let i = y * stride + x * 4
                    sample += [Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2])]
                }
            }
            return sample
        }
    #endif

    private static func colors(in buffer: CVPixelBuffer) throws -> [Int] {
        try #require(CVPixelBufferGetWidth(buffer) == 526 && CVPixelBufferGetHeight(buffer) == 300)
        try #require(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA)
        try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let bytes = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var colors: [Int] = []
        for y in [12, 72, 132, 192, 252, 288] {
            for x in [12, 112, 212, 312, 412, 512] {
                let index = y * stride + x * 4
                colors.append(contentsOf: (0..<3).map { Int(bytes[index + $0]) })
            }
        }
        return colors
    }

    static func decode(
        configuration: Data, accessUnit: Data,
        sample pixels: @escaping @Sendable (CVPixelBuffer) throws -> [Int] = { try colors(in: $0) }
    ) throws -> [Int] {
        let parameters = split(configuration)
        let sps = try #require(parameters.first { $0.first.map { $0 & 31 } == 7 })
        let pps = try #require(parameters.first { $0.first.map { $0 & 31 } == 8 })
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { spsBytes in
            pps.withUnsafeBufferPointer { ppsBytes in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2,
                    parameterSetPointers: [spsBytes.baseAddress!, ppsBytes.baseAddress!],
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description)
            }
        }
        try #require(status == noErr)
        let format = try #require(description)
        let sample = try makeSample(split(accessUnit), format: format)
        var native: VTDecompressionSession?
        try #require(
            VTDecompressionSessionCreate(
                allocator: nil, formatDescription: format, decoderSpecification: nil,
                imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary,
                outputCallback: nil, decompressionSessionOut: &native) == noErr)
        let decoder = try #require(native)
        defer { VTDecompressionSessionInvalidate(decoder) }
        let output = OSAllocatedUnfairLock<[Int]?>(initialState: nil)
        let decoded = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, _, image, _, _ in
            guard status == noErr, let image else { return }
            let colors = try? pixels(image)
            output.withLock { $0 = colors }
        }
        try #require(decoded == noErr)
        try #require(VTDecompressionSessionWaitForAsynchronousFrames(decoder) == noErr)
        return try #require(output.withLock { $0 })
    }

    private static func makeSample(_ nals: [[UInt8]], format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        var bytes = Data()
        for nal in nals {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: nal)
        }
        var block: CMBlockBuffer?
        try #require(
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0,
                blockBufferOut: &block) == noErr)
        let storage = try #require(block)
        let copied = bytes.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: storage, offsetIntoDestination: 0, dataLength: $0.count)
        }
        try #require(copied == noErr)
        var sample: CMSampleBuffer?
        var count = bytes.count
        try #require(
            CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: storage, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                sampleSizeArray: &count, sampleBufferOut: &sample) == noErr)
        return try #require(sample)
    }

    private static func split(_ annexB: Data) -> [[UInt8]] {
        let startCode = Data([0, 0, 0, 1])
        var offset = annexB.startIndex
        var nals: [[UInt8]] = []
        while let code = annexB.range(of: startCode, in: offset..<annexB.endIndex) {
            offset = code.upperBound
            let end = annexB.range(of: startCode, in: offset..<annexB.endIndex)?.lowerBound ?? annexB.endIndex
            if end > offset { nals.append(Array(annexB[offset..<end])) }
            offset = end
        }
        return nals
    }

    private func select(
        _ expected: FrameKind, map: RideMapSource, schedule: DashFrameSchedule, buffer: CVPixelBuffer,
        timing: DashTiming
    ) async throws -> FrameInfo {
        let limit = timing.now() + .seconds(2)
        var match: FrameInfo?
        while match == nil {
            let deadline = timing.now() + .milliseconds(150)
            guard deadline <= limit else { break }
            try await schedule.prepare(timing, deadline, .moving)
            try await timing.sleep(max(.zero, deadline - timing.now()))
            guard timing.now() <= limit else { break }
            do {
                schedule.beginTick(.moving, false)
                defer { schedule.finishTick() }
                if case .frame(let info) = try map.select(into: buffer), info.kind == expected {
                    match = info
                }
            }
        }
        return try #require(match, "Expected \(expected) within the frame selection deadline")
    }

    private func makePaddedBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferBytesPerRowAlignmentKey: 256] as CFDictionary
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 526, 300, kCVPixelFormatType_32BGRA, attributes, &buffer)
        try #require(status == kCVReturnSuccess)
        let result = try #require(buffer)
        try #require(CVPixelBufferGetBytesPerRow(result) > 526 * 4)
        return result
    }

    private func northPack() throws -> Data { try MapTestFiles.archive() }
}

#if DEBUG
    private final class RouteFrameCallbackGate: Sendable {
        // VideoToolbox output is immutable here and retained until the original handler runs.
        private struct Output: @unchecked Sendable {
            let handler: VTCompressionOutputHandler
            let status: OSStatus
            let info: VTEncodeInfoFlags
            let sample: CMSampleBuffer?

            func forward() { handler(status, info, sample) }
        }

        private enum State: Sendable { case idle, armed, holding(Output) }
        private let state = OSAllocatedUnfairLock(initialState: State.idle)
        let held: AsyncStream<Void>
        private let announced: AsyncStream<Void>.Continuation

        init() { (held, announced) = AsyncStream.makeStream() }

        func arm() { state.withLock { $0 = .armed } }

        func release() {
            let output: Output? = state.withLock { state in
                defer { state = .idle }
                if case .holding(let output) = state { return output }
                return nil
            }
            output?.forward()
        }

        func encode(
            _ session: VTCompressionSession, _ buffer: CVPixelBuffer, _ pts: CMTime, _ properties: CFDictionary?,
            _ flags: UnsafeMutablePointer<VTEncodeInfoFlags>, _ handler: @escaping VTCompressionOutputHandler
        ) -> OSStatus {
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: buffer, presentationTimeStamp: pts, duration: .invalid,
                frameProperties: properties, infoFlagsOut: flags
            ) { status, info, sample in
                let output = Output(handler: handler, status: status, info: info, sample: sample)
                let held = self.state.withLock { state in
                    guard case .armed = state else { return false }
                    state = .holding(output)
                    return true
                }
                if held { self.announced.yield(()) } else { output.forward() }
            }
        }
    }
#endif
