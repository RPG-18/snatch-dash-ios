import CommonCrypto
import Foundation
import Testing
@testable import SnatchDash

@Suite("K1G snapshot transitions")
struct K1GSnapshotTransitionTests {
    private static let firmware = K1GClearPolicy.Firmware(
        modelSubtype: 0xF1, model: Data("test-model".utf8),
        versionSubtype: 0xF2, version: Data("test-version".utf8))

    @Test(arguments: [false, true])
    func firmwareRequiresBothExactFieldsInEitherOrder(_ versionFirst: Bool) {
        let rule = Self.firmware
        let model = (rule.modelSubtype, rule.model)
        let version = (rule.versionSubtype, rule.version)
        let (first, second) = versionFirst ? (version, model) : (model, version)
        var policy = K1GClearPolicy(verified: [rule])
        var unverified = K1GClearPolicy()

        policy.observe(subtype: first.0, value: first.1)
        #expect(!policy.allowsEmptyTitle)
        policy.observe(subtype: second.0, value: second.1 + Data([0]))
        #expect(!policy.allowsEmptyTitle)
        policy.observe(subtype: second.0, value: second.1)
        #expect(policy.allowsEmptyTitle)
        #expect(!policy.forNewSession().allowsEmptyTitle)
        policy.observe(subtype: first.0, value: nil)
        #expect(!policy.allowsEmptyTitle)

        unverified.observe(subtype: model.0, value: model.1)
        unverified.observe(subtype: version.0, value: version.1)
        #expect(!unverified.allowsEmptyTitle)
    }

    @Test func firmwareCannotCombineRulesOrUseOneSubtypeForBothFields() {
        let rule = Self.firmware
        let otherVersion = Data("other-version".utf8)
        let other = K1GClearPolicy.Firmware(
            modelSubtype: rule.modelSubtype, model: Data("other-model".utf8),
            versionSubtype: rule.versionSubtype, version: otherVersion)
        let sameSubtype = K1GClearPolicy.Firmware(
            modelSubtype: rule.modelSubtype, model: rule.model, versionSubtype: rule.modelSubtype, version: rule.model)
        let emptyReference = K1GClearPolicy.Firmware(
            modelSubtype: rule.modelSubtype, model: rule.model, versionSubtype: rule.versionSubtype, version: Data())
        var policy = K1GClearPolicy(verified: [rule, other, sameSubtype, emptyReference])
        policy.observe(subtype: rule.modelSubtype, value: rule.model)
        policy.observe(subtype: rule.versionSubtype, value: otherVersion)
        #expect(!policy.allowsEmptyTitle)
        policy.observe(subtype: rule.versionSubtype, value: Data())
        #expect(!policy.allowsEmptyTitle)
    }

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

    enum Clearance: CaseIterable, Sendable {
        case unverified, firmware
        #if DEBUG && os(iOS)
            case probe
        #endif
    }

    @Test("Without a displayed card no guidance packet is sent", arguments: Clearance.allCases)
    func connectionWithoutGuidanceDoesNotSendCards(_ clearance: Clearance) async throws {
        let feed = K1GGuidanceFeed()
        let owner = UUID()
        let absence = DashCodecGeneration()
        feed.bind(owner: owner, absence: { absence }) { _ in nil }
        #if DEBUG && os(iOS)
            if clearance == .probe { feed.enableClearProbe(owner: owner) }
        #endif
        var harness = try await makeReadySession(
            clearPolicy: .init(verified: [Self.firmware]),
            identityPeer: clearance == .firmware ? try TestRSAKeyPair() : nil)
        defer { harness.collector.cancel() }
        do {
            if clearance == .firmware { try await identify(harness) }
            await harness.session.setGuidanceFeed(feed)
            try await startProjection(&harness)
            try await permitProjectionCardCycle(&harness)

            let packets = await harness.transport.sentPackets()
            #expect(!packets.contains { isGuidancePacket($0.data) })
        } catch {
            await harness.session.close(farewell: false)
            throw error
        }
        await harness.session.close(farewell: false)
    }

    enum Revocation: CaseIterable, Sendable {
        case maneuver, owner, clearAllowed, supersededAllowed, permissionLost, foreignFirmware
        #if DEBUG && os(iOS)
            case clearProbe, supersededProbe
        #endif

        var usesFirmware: Bool {
            switch self {
            case .clearAllowed, .supersededAllowed, .permissionLost, .foreignFirmware: true
            default: false
            }
        }

        var clearAttempt: ClearAttempt {
            switch self {
            case .clearAllowed: .send
            case .supersededAllowed: .supersede
            case .permissionLost: .revokePermission
            #if DEBUG && os(iOS)
                case .clearProbe: .send
                case .supersededProbe: .supersede
            #endif
            default: .none
            }
        }
    }

    enum ClearAttempt { case none, send, supersede, revokePermission }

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
        feed.bind(owner: owner, absence: { snapshot.lifetime.isValid ? nil : absence }) { _ in
            if snapshot.lifetime.isValid { return snapshot }
            return absence.isValid ? nil : replacement
        }
        #if DEBUG && os(iOS)
            if revocation == .clearProbe || revocation == .supersededProbe { feed.enableClearProbe(owner: owner) }
        #endif
        var harness = try await makeReadySession(
            guidanceFeed: feed, clearPolicy: .init(verified: [Self.firmware]),
            identityPeer: revocation.usesFirmware ? try TestRSAKeyPair() : nil)
        defer { harness.collector.cancel() }
        do {
            if revocation.usesFirmware {
                try await identify(harness, host: revocation == .foreignFirmware ? "10.44.0.10" : "10.44.0.9")
            }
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
            let clear = try K1GCodec.encode(.emptyGuidanceTitle)
            if revocation.clearAttempt != .none {
                await harness.transport.waitForPendingSendCount(1)
                let pending = await harness.transport.pendingPackets().map(normalizedControlPacket)
                try #require(pending == [clear])
                switch revocation.clearAttempt {
                case .send:
                    if revocation == .clearAllowed { try await dropVersion(harness, host: "10.44.0.10") }
                case .supersede:
                    absence.invalidate()
                case .revokePermission:
                    try await dropVersion(harness, host: "10.44.0.9")
                case .none:
                    break
                }
                await harness.transport.permitNextSend()
                // The heartbeat queues whether the clear was sent or skipped.
                await harness.transport.waitForPendingSendCount(1)
                let countAfterClear = await harness.transport.sentPackets().count
                #expect(countAfterClear - harness.sentCount == (revocation.clearAttempt == .send ? 1 : 0))
                harness.sentCount = countAfterClear
            }
            try await permitCommand(.heartbeat(), transport: harness.transport, sentCount: &harness.sentCount)
            if revocation.clearAttempt != .supersede { try await permitProjectionCardCycle(&harness) }
            let sent = await harness.transport.sentPackets().dropFirst(baseline)
            let guidance = sent.filter { isGuidancePacket($0.data) }.map { normalizedControlPacket($0.data) }
            let expected = try K1GCodec.encode(.routeCard(card))
            #expect(guidance == (revocation.clearAttempt == .send ? [expected, clear] : [expected]))
            let expectedCount = revocation.clearAttempt == .supersede ? 6 : (revocation.clearAttempt == .send ? 12 : 11)
            #expect(sent.count == expectedCount)
        } catch {
            await harness.session.close(farewell: false)
            throw error
        }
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

    @Test func identityWaitOnlyReturnsFreshIdentityAndDoesNotFilterItsPayload() async throws {
        let events = SessionEventLog()
        let subtype = Self.firmware.versionSubtype
        let validEvent = K1GSessionEvent.identity(sub: subtype, plaintext: nil)
        let wrongEvent = K1GSessionEvent.identity(sub: subtype, plaintext: Data([0]))
        await events.append(validEvent)
        await #expect(throws: SessionEventLog.IdentityWaitError.timeout) {
            try await events.nextIdentity(timeout: .milliseconds(50)) {
                await events.append(.button(1))
            }
        }

        let wrong = try await events.nextIdentity { await events.append(wrongEvent) }
        #expect(wrong == wrongEvent)
        let fresh = try await events.nextIdentity { await events.append(validEvent) }
        #expect(fresh == validEvent)
    }

    @Test func identityWaitCancellationReleasesTheObserver() async throws {
        let events = SessionEventLog()
        let (registrations, registered) = AsyncStream<Void>.makeStream()
        let waiting = Task {
            defer { registered.finish() }
            return try await events.nextIdentity { registered.yield(()) }
        }
        var iterator = registrations.makeAsyncIterator()
        _ = try #require(await iterator.next())
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }

        let event = K1GSessionEvent.identity(sub: Self.firmware.versionSubtype, plaintext: nil)
        let fresh = try await events.nextIdentity { await events.append(event) }
        #expect(fresh == event)
    }

    private func identify(_ harness: ReadySessionHarness, host: String = "10.44.0.9") async throws {
        let key = try #require(harness.identityKey)
        let rule = Self.firmware
        let transport = harness.transport
        for (subtype, value) in [(rule.modelSubtype, rule.model), (rule.versionSubtype, rule.version)] {
            let cipher = try identityCiphertext(value, key: key)
            let packet = incomingPacket([(0x0F, subtype, cipher)])
            let event = try await harness.events.nextIdentity { await transport.deliver(packet, host: host) }
            try #require(event == .identity(sub: subtype, plaintext: value))
        }
    }

    private func dropVersion(_ harness: ReadySessionHarness, host: String) async throws {
        let subtype = Self.firmware.versionSubtype
        let packet = incomingPacket([(0x0F, subtype, Data([0]))])
        let transport = harness.transport
        let event = try await harness.events.nextIdentity { await transport.deliver(packet, host: host) }
        try #require(event == .identity(sub: subtype, plaintext: nil))
    }

    private func identityCiphertext(_ value: Data, key: Data) throws -> Data {
        // A fixed IV is used only in this isolated accessory fixture.
        let iv = Data(count: kCCBlockSizeAES128)
        let capacity = value.count + kCCBlockSizeAES128
        var ciphertext = Data(count: capacity)
        var written = 0
        let status = ciphertext.withUnsafeMutableBytes { output in
            key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    value.withUnsafeBytes { input in
                        CCCrypt(
                            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count, ivBytes.baseAddress, input.baseAddress, value.count,
                            output.baseAddress, capacity, &written)
                    }
                }
            }
        }
        try #require(status == kCCSuccess)
        return iv + ciphertext.prefix(written)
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
