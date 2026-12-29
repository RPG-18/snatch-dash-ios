import Foundation
import Testing
@testable import SnatchDash

@Suite("K1G snapshot transitions")
struct K1GSnapshotTransitionTests {
    @Test("periodic cards send current guidance without video and clear a disappeared call once")
    func currentCardsAndCallClear() async throws {
        let rtp = RTPPacketLog()
        var harness = try await makeReadySession(rtpLog: rtp)
        try await startProjection(&harness)
        let baseline = await harness.transport.sentPackets().count
        let titles = ["Harbor", "Pier", "Marina"]
        for round in titles.indices {
            let title = titles[round]
            let fixture = RideRoute.Maneuver(
                turn: .right, roadName: title, coordinate: .init(latitude: 0, longitude: 0),
                metersAlongRoute: 42, clockwise: nil, roundaboutExit: nil)
            let snapshot = K1GGuidanceSnapshot(
                maneuver: fixture, destinationTitle: "Fallback", metersToManeuver: 42, metersRemaining: 1500,
                secondsRemaining: 0, now: Date(timeIntervalSince1970: 0), calendar: utcCalendar(),
                lifetime: DashCodecGeneration())
            await harness.session.setGuidanceFeed(testGuidanceFeed(snapshot))
            await harness.session.updateCall(round == 0 ? K1GCallSnapshot(callerName: "Alice") : nil)
            for tick in 1...4 {
                await harness.clock.waitForSleeper(requested: .milliseconds(250))
                let previous = harness.clock.registrationCount(for: .milliseconds(250))
                harness.clock.advance(by: .milliseconds(250))
                try await permitCommand(.projectionFrame, transport: harness.transport, sentCount: &harness.sentCount)
                if tick == 4 {
                    var cards: [K1GCommand] = [
                        .routeCard(
                            K1GRouteCard(
                                title: title, projectionOn: true, maneuver: 0x15, primaryUnit: 0x30,
                                totalDistance: 15, totalUnit: 0x10, etaHHMM: "0000")),
                        .activeNav(
                            K1GActiveNav(
                                maneuver: 0x15, primaryDistance: 42, primaryUnit: 0x30,
                                totalDistance: 15, totalUnit: 0x10, projectionOn: true)),
                    ]
                    if round == 0 { cards.append(.callNotify("Alice")) }
                    if round == 1 { cards.append(.callClear) }
                    cards.append(.heartbeat())
                    for card in cards {
                        try await permitCommand(card, transport: harness.transport, sentCount: &harness.sentCount)
                    }
                }
                await harness.clock.waitForRegistration(requested: .milliseconds(250), after: previous)
            }
        }
        #expect(await rtp.isEmpty)
        let packets = await harness.transport.sentPackets().dropFirst(baseline)
        let notify = normalizedControlPacket(try K1GCodec.encode(.callNotify("Alice")))
        let clear = normalizedControlPacket(try K1GCodec.encode(.callClear))
        #expect(packets.filter { normalizedControlPacket($0.data) == notify }.count == 1)
        #expect(packets.filter { normalizedControlPacket($0.data) == clear }.count == 1)
        await harness.session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("closing paced artwork cannot leak old chunks or snapshots into a new session")
    func mediaOwnershipAcrossReconnect() async throws {
        var old = try await makeReadySession()
        try await startProjection(&old)
        let oldMedia = K1GMediaSnapshot(
            title: "Old", album: "", artist: "", playback: .playing,
            artworkJPEG: Data(repeating: 0xA5, count: 2_500)
        )
        await old.session.updateMedia(oldMedia)
        await permitTLV(type: 0x05, subtype: 0x40, transport: old.transport, sentCount: &old.sentCount)
        await old.clock.waitForSleeper(requested: .milliseconds(10))
        await old.session.close(farewell: false)
        let closedBytes = await old.transport.sentPackets().map(\.data)

        var current = try await makeReadySession()
        try await startProjection(&current)
        let baseline = await current.transport.sentPackets().count
        old.clock.advance(by: .seconds(1))
        await old.session.updateMedia(oldMedia)
        await current.session.updateMedia(K1GMediaSnapshot(title: "New", album: "", artist: "", playback: .paused))
        try await permitCommand(
            .nowPlaying(title: "New", album: "", artist: ""),
            transport: current.transport, sentCount: &current.sentCount
        )
        try await permitCommand(.mediaPlayback(false), transport: current.transport, sentCount: &current.sentCount)
        #expect(await old.transport.sentPackets().map(\.data) == closedBytes)
        let newPackets = await current.transport.sentPackets().dropFirst(baseline)
        let oldLabel = normalizedControlPacket(try K1GCodec.encode(.nowPlaying(title: "Old", album: "", artist: "")))
        #expect(!newPackets.contains { normalizedControlPacket($0.data) == oldLabel })
        #expect(!newPackets.contains { $0.data.count > 18 && $0.data[17] == 0x05 && $0.data[18] == 0x40 })
        await current.session.close(farewell: false)
        old.collector.cancel()
        current.collector.cancel()
    }

    @Test("Without a displayed card neither navigation nor an enabled probe is sent", arguments: [false, true])
    func connectionWithoutGuidanceDoesNotSendCards(_ probe: Bool) async throws {
        let feed = K1GGuidanceFeed()
        let owner = UUID()
        let absence = DashCodecGeneration()
        feed.bind(owner: owner) { _ in nil }
        if probe { feed.enableClearProbe(owner: owner) { absence } }
        var harness = try await makeReadySession()
        defer { harness.collector.cancel() }
        await harness.session.setGuidanceFeed(feed)
        try await startProjection(&harness)
        try await permitProjectionCardCycle(&harness)

        let packets = await harness.transport.sentPackets()
        #expect(!packets.contains { isGuidancePacket($0.data) })
        await harness.session.close(farewell: false)
    }

    enum Revocation: CaseIterable, Sendable { case maneuver, owner, clearProbe, supersededProbe }

    @Test("Revoking guidance blocked in transport does not stop projection", arguments: Revocation.allCases)
    func revokedGuidanceDoesNotSendActiveNav(_ revocation: Revocation) async throws {
        let snapshot = K1GGuidanceSnapshot(
            title: "Harbor", etaHHMM: "1845",
            navigation: K1GNavigationSnapshot(
                maneuver: 0x15, primaryDistance: 42, primaryUnit: 0x30, totalDistance: 15, totalUnit: 0x10),
            lifetime: DashCodecGeneration())
        let feed = K1GGuidanceFeed()
        let owner = UUID()
        let absence = DashCodecGeneration()
        var next = snapshot
        next.lifetime = DashCodecGeneration()
        let replacement = next
        feed.bind(owner: owner) { _ in
            if snapshot.lifetime.isValid { return snapshot }
            return absence.isValid ? nil : replacement
        }
        if revocation == .clearProbe || revocation == .supersededProbe {
            feed.enableClearProbe(owner: owner) { snapshot.lifetime.isValid ? nil : absence }
        }
        var harness = try await makeReadySession(guidanceFeed: feed)
        defer { harness.collector.cancel() }
        let startup = await harness.transport.sentPackets().map(\.data).filter(isGuidancePacket)
        #expect(startup.count == 2)
        let startupCard = K1GRouteCard(
            title: "Harbor", projectionOn: false, maneuver: 0x15, primaryUnit: 0x30,
            totalDistance: 15, totalUnit: 0x10, etaHHMM: "1845")
        #expect(startup.first.map(normalizedControlPacket) == (try K1GCodec.encode(.routeCard(startupCard))))

        try await startProjection(&harness)
        let baseline = await harness.transport.sentPackets().count
        for _ in 0..<4 {
            await harness.clock.waitForSleeper(requested: .milliseconds(250))
            harness.clock.advance(by: .milliseconds(250))
            try await permitCommand(.projectionFrame, transport: harness.transport, sentCount: &harness.sentCount)
        }
        var card = startupCard
        card.projectionOn = true
        try await permitCommand(.routeCard(card), transport: harness.transport, sentCount: &harness.sentCount)
        let activeNav = K1GCommand.activeNav(
            K1GActiveNav(
                maneuver: 0x15, primaryDistance: 42, primaryUnit: 0x30, totalDistance: 15, totalUnit: 0x10,
                projectionOn: true))
        try await waitForPendingCommand(activeNav, transport: harness.transport, sentCount: &harness.sentCount)
        if revocation == .owner {
            feed.clear(owner: owner)
            #expect(snapshot.lifetime.isValid)
        } else {
            snapshot.lifetime.invalidate()
        }
        await harness.transport.permitNextSend()
        let countAfterRevocation = await harness.transport.sentPackets().count
        #expect(countAfterRevocation == harness.sentCount)
        harness.sentCount = countAfterRevocation
        if revocation == .clearProbe {
            try await permitCommand(.guidanceClearProbe, transport: harness.transport, sentCount: &harness.sentCount)
        } else if revocation == .supersededProbe {
            try await waitForPendingCommand(
                .guidanceClearProbe, transport: harness.transport, sentCount: &harness.sentCount)
            absence.invalidate()
            await harness.transport.permitNextSend()
            #expect(await harness.transport.sentPackets().count == harness.sentCount)
        }
        try await permitCommand(.heartbeat(), transport: harness.transport, sentCount: &harness.sentCount)
        if revocation != .supersededProbe { try await permitProjectionCardCycle(&harness) }
        let sent = await harness.transport.sentPackets().dropFirst(baseline)
        let guidance = sent.filter { isGuidancePacket($0.data) }.map { normalizedControlPacket($0.data) }
        let expected = try K1GCodec.encode(.routeCard(card))
        let probe = try K1GCodec.encode(.guidanceClearProbe)
        #expect(sent.filter { normalizedControlPacket($0.data) == probe }.count == (revocation == .clearProbe ? 1 : 0))
        #expect(guidance.filter { $0 != probe } == [expected])
        let expectedCount = revocation == .supersededProbe ? 6 : (revocation == .clearProbe ? 12 : 11)
        #expect(sent.count == expectedCount)
        await harness.session.close(farewell: false)
    }

    @Test func rebindingDuringSourceReadDiscardsTheOldResult() throws {
        let feed = K1GGuidanceFeed()
        let first = UUID()
        let second = UUID()
        let snapshot = K1GGuidanceSnapshot(
            title: "Harbor", etaHHMM: "1845",
            navigation: .init(maneuver: 0x15, primaryDistance: 1, primaryUnit: 0, totalDistance: 2, totalUnit: 0),
            lifetime: DashCodecGeneration())
        feed.bind(owner: first) { _ in
            feed.bind(owner: second) { _ in snapshot }
            return snapshot
        }
        #expect(feed.snapshot(at: .now) == nil)
        feed.clear(owner: first)
        let current = try #require(feed.snapshot(at: .now))
        #expect(current.lifetime.isValid)
        feed.reset()
        #expect(!current.lifetime.isValid)
        #expect(snapshot.lifetime.isValid)
    }

    private func permitProjectionCardCycle(_ harness: inout ReadySessionHarness) async throws {
        for tick in 1...4 {
            await harness.clock.waitForSleeper(requested: .milliseconds(250))
            harness.clock.advance(by: .milliseconds(250))
            try await permitCommand(.projectionFrame, transport: harness.transport, sentCount: &harness.sentCount)
            if tick == 4 {
                try await permitCommand(.heartbeat(), transport: harness.transport, sentCount: &harness.sentCount)
            }
        }
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func startProjection(_ harness: inout ReadySessionHarness) async throws {
        let start = Task { [session = harness.session] in try await session.startProjection() }
        try await permitCommand(.projectionOn, transport: harness.transport, sentCount: &harness.sentCount)
        try await start.value
    }
}
