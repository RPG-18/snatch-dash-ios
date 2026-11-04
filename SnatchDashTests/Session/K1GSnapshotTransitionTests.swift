import Foundation
import Testing
@testable import SnatchDash

@Suite("K1G snapshot transitions")
struct K1GSnapshotTransitionTests {
    @Test("periodic cards use current route and clear a disappeared call exactly once")
    func currentCardsAndCallClear() async throws {
        var harness = try await makeReadySession()
        try await startProjection(&harness)
        let baseline = await harness.transport.sentPackets().count
        let titles = ["Harbor", "Pier", "Marina"]
        for round in titles.indices {
            await harness.session.updateRoute(K1GRouteSnapshot(title: titles[round]))
            await harness.session.updateCall(round == 0 ? K1GCallSnapshot(callerName: "Alice") : nil)
            if round == 1 {
                await harness.session.updateNavigation(
                    K1GNavigationSnapshot(
                        maneuver: 3, primaryDistance: 42, primaryUnit: 1,
                        totalDistance: 500, totalUnit: 1
                    )
                )
            }
            for tick in 1...4 {
                await harness.clock.waitForSleeper(requested: .milliseconds(250))
                let previous = harness.clock.registrationCount(for: .milliseconds(250))
                harness.clock.advance(by: .milliseconds(250))
                try await permitCommand(.projectionFrame, transport: harness.transport, sentCount: &harness.sentCount)
                if tick == 4 {
                    var cards: [K1GCommand] = [.routeCard(K1GRouteCard(title: titles[round], projectionOn: true))]
                    if round > 0 {
                        cards.append(
                            .activeNav(
                                K1GActiveNav(
                                    maneuver: 3, primaryDistance: 42, primaryUnit: 1,
                                    totalDistance: 500, totalUnit: 1, projectionOn: true
                                )))
                    }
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

    private func startProjection(_ harness: inout ReadySessionHarness) async throws {
        let start = Task { [session = harness.session] in try await session.startProjection() }
        try await permitCommand(.projectionOn, transport: harness.transport, sentCount: &harness.sentCount)
        try await start.value
    }
}
