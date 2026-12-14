import Foundation
import Testing
#if DEBUG && os(iOS)
    import os
#endif
@testable import SnatchDash

private enum SessionRTPProbeError: Error {
    case failed
}

private enum ProjectionStartStopRaceEvent: Sendable, Equatable {
    case projectionOnCancelled
    case stopReturned
}
private actor SessionRTPFactoryGate {
    private var invocationCount = 0
    private var released = false
    private var continuations: [CheckedContinuation<RTPStream, Never>] = []
    private var closeCount = 0

    func make() async -> RTPStream {
        invocationCount += 1
        if released {
            return makeStream()
        }
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func waitForInvocation() async {
        while invocationCount == 0 {
            await Task.yield()
        }
    }

    func count() -> Int {
        invocationCount
    }

    func closedCount() -> Int {
        closeCount
    }

    func release() {
        released = true
        let waiting = continuations
        continuations.removeAll()
        for continuation in waiting {
            continuation.resume(returning: makeStream())
        }
    }

    private func makeStream() -> RTPStream {
        RTPStream(
            sequenceNumber: 1,
            timestampBase: 2,
            ssrc: 3,
            send: { _, _ in .sent },
            closeTransport: {
                await self.recordClose()
            }
        )
    }

    private func recordClose() {
        closeCount += 1
    }
}

private actor SessionRTPTransportCloseGate {
    private var invoked = false
    private var released = false
    private var completed = false
    private var invocationWaiters: [CheckedContinuation<Void, Never>] = []
    private var completionWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func close() async {
        invoked = true
        let waitingForInvocation = invocationWaiters
        invocationWaiters.removeAll()
        for waiter in waitingForInvocation {
            waiter.resume()
        }
        if !released {
            await withCheckedContinuation { continuation in
                releaseWaiter = continuation
            }
        }
        completed = true
        let waitingForCompletion = completionWaiters
        completionWaiters.removeAll()
        for waiter in waitingForCompletion {
            waiter.resume()
        }
    }

    func waitForInvocation() async {
        if invoked { return }
        await withCheckedContinuation { continuation in
            invocationWaiters.append(continuation)
        }
    }

    func waitForCompletion() async {
        if completed { return }
        await withCheckedContinuation { continuation in
            completionWaiters.append(continuation)
        }
    }

    func isCompleted() -> Bool {
        completed
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

@Suite("K1G session")
struct K1GSessionTests {
    @Test("run awaits real sends and enters nav exactly once", arguments: [false, true])
    func readyAfterOrderedNavScript(exponentFirst: Bool) async throws {
        let harness = try await makeReadySession(routeTitle: "Harbor", exponentFirst: exponentFirst)
        let packets = await harness.transport.sentPackets()
        let expectedInitial = K1GScripts.initialBurst(
            hostname: "Snatch",
            time: sessionTestClockTime()
        )
        var actualInitial: [SessionTestTransport.Sent] = []
        var cursor = 0
        for expected in expectedInitial {
            let encoded = normalizedControlPacket(try K1GCodec.encode(expected.command))
            let match = try #require(
                packets[cursor...].firstIndex {
                    normalizedControlPacket($0.data) == encoded
                }
            )
            actualInitial.append(packets[match])
            cursor = match + 1
        }
        for index in 1..<actualInitial.count {
            #expect(
                actualInitial[index].completedAt - actualInitial[index - 1].completedAt
                    >= expectedInitial[index - 1].pauseAfter
            )
        }

        let expectedNav = K1GScripts.enterNavMode(destinationName: "Harbor")
        var actualNav: [SessionTestTransport.Sent] = []
        for expected in expectedNav {
            let encoded = normalizedControlPacket(try K1GCodec.encode(expected.command))
            let match = try #require(
                packets[cursor...].firstIndex {
                    normalizedControlPacket($0.data) == encoded
                }
            )
            actualNav.append(packets[match])
            cursor = match + 1
        }
        let navStart = normalizedControlPacket(try K1GCodec.encode(.navStart))
        #expect(
            packets.filter {
                normalizedControlPacket($0.data) == navStart
            }.count == 1
        )
        for index in 1..<actualNav.count {
            let requiredPause = expectedNav[index - 1].pauseAfter
            #expect(actualNav[index].completedAt - actualNav[index - 1].completedAt >= requiredPause)
        }

        #expect(await harness.events.contains(.ready(peer: "10.44.0.9")))
        await harness.session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("button event waits for a slow ACK send")
    func buttonAckCompletesBeforeEvent() async throws {
        let harness = try await makeReadySession()
        var sentCount = harness.sentCount
        await harness.transport.deliver(
            incomingPacket([(0x09, 0x00, Data([0, 1, 0x09]))])
        )
        try await waitForPendingCommand(
            .buttonAck(0x09),
            transport: harness.transport,
            sentCount: &sentCount
        )

        #expect(!(await harness.events.contains(.button(0x09))))
        try await permitCommand(
            .buttonAck(0x09),
            transport: harness.transport,
            sentCount: &sentCount
        )
        await harness.events.wait(for: .button(0x09))

        let packets = await harness.transport.sentPackets()
        let expected = try K1GCodec.encode(.buttonAck(0x09))
        #expect(normalizedControlPacket(packets.last!.data) == normalizedControlPacket(expected))

        await harness.session.close(farewell: false)
        harness.collector.cancel()
    }

    #if DEBUG && os(iOS)
        enum HeartbeatSendOutcome: CaseIterable, Sendable {
            case sent, replacedObserver, closedTransport
        }

        @Test(arguments: HeartbeatSendOutcome.allCases)
        func heartbeatAuditFollowsSuccessfulSend(_ outcome: HeartbeatSendOutcome) async throws {
            let harness = try await makeReadySession()
            defer { harness.collector.cancel() }
            let audit = AcceptanceWireAudit()
            let observed = OSAllocatedUnfairLock<[AcceptanceBackgroundStage]>(initialState: [])
            let replacement = OSAllocatedUnfairLock<[AcceptanceBackgroundStage]>(initialState: [])
            await harness.session.setAcceptanceObserver(Self.txObserver(observed), audit: audit)

            do {
                await harness.clock.waitForSleeper(requested: .milliseconds(250))
                let previous = harness.clock.registrationCount(for: .milliseconds(250))
                var sentCount = harness.sentCount
                harness.clock.advance(by: .seconds(1))
                try await waitForPendingCommand(.heartbeat(), transport: harness.transport, sentCount: &sentCount)
                #expect(observed.withLock { $0.isEmpty })

                if outcome == .replacedObserver {
                    await harness.session.setAcceptanceObserver(Self.txObserver(replacement), audit: audit)
                }
                if outcome == .closedTransport {
                    await harness.transport.close()
                } else {
                    try await permitCommand(.heartbeat(), transport: harness.transport, sentCount: &sentCount)
                    await harness.clock.waitForRegistration(requested: .milliseconds(250), after: previous)
                }
            } catch {
                await harness.session.close(farewell: false)
                throw error
            }

            await harness.session.close(farewell: false)
            #expect(observed.withLock { $0 } == (outcome == .sent ? [.heartbeatTX] : []))
            #expect(replacement.withLock { $0.isEmpty })
        }

        private static func txObserver(
            _ stages: OSAllocatedUnfairLock<[AcceptanceBackgroundStage]>
        ) -> AcceptanceWireAudit.Observer {
            { fact in
                guard case .backgroundSample(let stage) = fact, stage == .heartbeatTX || stage == .controlTX else {
                    return
                }
                stages.withLock { $0.append(stage) }
            }
        }

        @Test("wire records identical button presses separately, each before its completed ACK")
        func wireRecordsDuplicateButtons() async throws {
            enum ButtonFact: Equatable, Sendable {
                case received
                case acknowledged
            }

            let harness = try await makeReadySession()
            let audit = AcceptanceWireAudit()
            let observed = OSAllocatedUnfairLock<[ButtonFact]>(initialState: [])
            await harness.session.setAcceptanceObserver(
                { fact in
                    switch fact {
                    case .buttonReceived(code: 0x09):
                        observed.withLock { $0.append(.received) }
                    case .buttonAcknowledged(code: 0x09):
                        observed.withLock { $0.append(.acknowledged) }
                    default:
                        break
                    }
                },
                audit: audit
            )

            let duplicate = (UInt8(0x09), UInt8(0x00), Data([0, 1, 0x09]))
            // The sentinel ACK cannot start until both preceding buttons have completed.
            await harness.transport.deliver(
                incomingPacket([duplicate, duplicate, (0x09, 0x00, Data([0, 1, 0x0A]))])
            )

            var sentCount = harness.sentCount
            try await waitForPendingCommand(.buttonAck(0x09), transport: harness.transport, sentCount: &sentCount)
            #expect(observed.withLock { $0 } == [.received])
            try await permitCommand(.buttonAck(0x09), transport: harness.transport, sentCount: &sentCount)

            try await waitForPendingCommand(.buttonAck(0x09), transport: harness.transport, sentCount: &sentCount)
            #expect(observed.withLock { $0 } == [.received, .acknowledged, .received])
            try await permitCommand(.buttonAck(0x09), transport: harness.transport, sentCount: &sentCount)
            try await waitForPendingCommand(.buttonAck(0x0A), transport: harness.transport, sentCount: &sentCount)
            #expect(observed.withLock { $0 } == [.received, .acknowledged, .received, .acknowledged])

            await harness.session.close(farewell: false)
            harness.collector.cancel()
        }
    #endif

    @Test("auth reset allows five retries and clears the sixth")
    func authenticationRejectBudget() async throws {
        let clock = SessionTestClock()
        let transport = SessionTestTransport(now: { clock.now })
        let link = try DashLink(
            ssid: "K1G-Test",
            interfaceName: "test0",
            interfaceIndex: 1,
            address: "10.44.0.2",
            netmask: "255.255.255.0"
        )
        let session = K1GSession(
            ssid: "K1G-Test",
            transport: transport,
            link: link,
            timing: clock.timing
        )
        let run = Task { try await session.run() }
        var sentCount = 0
        try await permitScriptAllowingInterleaving(
            K1GScripts.initialBurst(
                hostname: "Snatch",
                time: sessionTestClockTime()
            ),
            transport: transport,
            clock: clock,
            sentCount: &sentCount
        )

        for rejection in 0..<6 {
            await transport.deliver(
                incomingPacket([
                    (0x07, 0x00, sessionTestModulus),
                    (0x07, 0x03, sessionTestExponent),
                ]))
            await permitTLV(
                type: 0x08,
                subtype: 0x00,
                transport: transport,
                sentCount: &sentCount
            )
            await transport.deliver(incomingPacket([(0x07, 0x01, Data([0x00]))]))
            if rejection < 5 {
                try await permitCommand(
                    .authRequest,
                    transport: transport,
                    sentCount: &sentCount
                )
            }
        }

        do {
            try await run.value
            Issue.record("Expected the sixth auth rejection to fail the session")
        } catch let error as K1GSessionError {
            #expect(error == .authenticationRejected)
        }
        #expect(await transport.isClosed())
    }

    @Test("auth success shares no eligibility with key material in its datagram")
    func authSuccessRequiresPreviouslySentKeyDatagram() async throws {
        let clock = SessionTestClock()
        let transport = SessionTestTransport(now: { clock.now })
        let link = try DashLink(
            ssid: "K1G-Test",
            interfaceName: "test0",
            interfaceIndex: 1,
            address: "10.44.0.2",
            netmask: "255.255.255.0"
        )
        let session = K1GSession(
            ssid: "K1G-Test",
            transport: transport,
            link: link,
            timing: clock.timing
        )
        await session.updateRoute(K1GRouteSnapshot(title: "Harbor"))
        let states = await session.states()
        let readyPeer = Task { () -> String? in
            for await state in states {
                if case .ready(let peer) = state {
                    return peer
                }
            }
            return nil
        }
        let run = Task { try await session.run() }
        var sentCount = 0
        try await permitScriptAllowingInterleaving(
            K1GScripts.initialBurst(hostname: "Snatch", time: sessionTestClockTime()),
            transport: transport,
            clock: clock,
            sentCount: &sentCount
        )

        await transport.deliver(
            incomingPacket([
                (0x07, 0x00, sessionTestModulus),
                (0x07, 0x03, sessionTestExponent),
                (0x07, 0x01, Data([0x01])),
            ]),
            host: "10.44.0.9"
        )
        await waitForPendingTLV(
            type: 0x08,
            subtype: 0x00,
            transport: transport,
            sentCount: &sentCount
        )
        await transport.deliver(
            incomingPacket([(0x07, 0x01, Data([0x01]))]),
            host: "10.44.0.10"
        )
        await permitTLV(
            type: 0x08,
            subtype: 0x00,
            transport: transport,
            sentCount: &sentCount
        )
        try await permitScriptAllowingInterleaving(
            K1GScripts.enterNavMode(destinationName: "Harbor"),
            transport: transport,
            clock: clock,
            sentCount: &sentCount
        )
        try await run.value

        let peer = await readyPeer.value
        #expect(peer == "10.44.0.10")
        await session.close(farewell: false)
    }

    @Test("auth success cannot cross a reset to a new sent attempt in one datagram")
    func authSuccessRequiresSamePredatagramAttempt() async throws {
        let clock = SessionTestClock()
        let transport = SessionTestTransport(now: { clock.now })
        let link = try DashLink(
            ssid: "K1G-Test",
            interfaceName: "test0",
            interfaceIndex: 1,
            address: "10.44.0.2",
            netmask: "255.255.255.0"
        )
        let session = K1GSession(
            ssid: "K1G-Test",
            transport: transport,
            link: link,
            timing: clock.timing
        )
        await session.updateRoute(K1GRouteSnapshot(title: "Harbor"))
        let states = await session.states()
        let readyPeer = Task { () -> String? in
            for await state in states {
                if case .ready(let peer) = state {
                    return peer
                }
            }
            return nil
        }
        let run = Task { try await session.run() }
        var sentCount = 0
        try await permitScriptAllowingInterleaving(
            K1GScripts.initialBurst(hostname: "Snatch", time: sessionTestClockTime()),
            transport: transport,
            clock: clock,
            sentCount: &sentCount
        )

        await transport.deliver(
            incomingPacket([
                (0x07, 0x00, sessionTestModulus),
                (0x07, 0x03, sessionTestExponent),
            ])
        )
        await permitTLV(
            type: 0x08,
            subtype: 0x00,
            transport: transport,
            sentCount: &sentCount
        )

        await transport.deliver(
            incomingPacket([
                (0x07, 0x01, Data([0x00])),
                (0x07, 0x00, sessionTestModulus),
                (0x07, 0x03, sessionTestExponent),
                (0x07, 0x01, Data([0x01])),
            ]),
            host: "10.44.0.9"
        )
        try await waitForPendingCommand(
            .authRequest,
            transport: transport,
            sentCount: &sentCount
        )
        await transport.deliver(
            incomingPacket([(0x07, 0x01, Data([0x01]))]),
            host: "10.44.0.10"
        )
        try await permitCommand(
            .authRequest,
            transport: transport,
            sentCount: &sentCount
        )
        await permitTLV(
            type: 0x08,
            subtype: 0x00,
            transport: transport,
            sentCount: &sentCount
        )
        try await permitScriptAllowingInterleaving(
            K1GScripts.enterNavMode(destinationName: "Harbor"),
            transport: transport,
            clock: clock,
            sentCount: &sentCount
        )
        try await run.value

        let peer = await readyPeer.value
        #expect(peer == "10.44.0.10")
        await session.close(farewell: false)
    }

    @Test("projection uses the authenticated peer and sends RTP only while active")
    func projectionRTPRun() async throws {
        let rtp = RTPPacketLog()
        var harness = try await makeReadySession(rtpLog: rtp)
        let readyPacketCount = await harness.transport.sentPackets().count
        let lateReply = K1GSessionEvent.telemetry(sub: 0x7F, value: Data([1]))
        await harness.transport.deliver(
            incomingPacket([(0x07, 0x01, Data([1])), (0x0C, 0x7F, Data([1]))]),
            host: "10.44.0.10"
        )
        await harness.events.wait(for: lateReply)

        let session = harness.session
        let start = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value
        await harness.events.wait(for: .projectionStarted(peer: "10.44.0.9"))

        #expect(
            await harness.session.updateCodecConfiguration(
                Data([0, 0, 0, 1, 0x67, 0x42, 0, 0x29, 0, 0, 0, 1, 0x68, 1, 2])
            )
        )
        let result = await harness.session.enqueue(
            EncodedAccessUnit(
                annexB: Data([0, 0, 0, 1, 0x65, 0xAA, 0xBB]),
                presentationTime: .milliseconds(33),
                isKeyFrame: true
            )
        )
        #expect(result == .accepted)
        await rtp.waitForPacketCount(1)

        let stop = Task { [session = harness.session] in await session.stopProjection() }
        try await permitCommand(
            .projectionStop,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .projectionOff,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        await stop.value
        #expect(await rtp.closed)
        let restart = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await restart.value
        let secondStop = Task { await session.stopProjection() }
        try await permitCommand(
            .projectionStop,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .projectionOff,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        await secondStop.value
        let controlPackets = await harness.transport.sentPackets()
        let projectionStop = normalizedControlPacket(try K1GCodec.encode(.projectionStop))
        let projectionOff = normalizedControlPacket(try K1GCodec.encode(.projectionOff))
        #expect(
            controlPackets.dropFirst(readyPacketCount).filter {
                normalizedControlPacket($0.data) == projectionStop
            }.count == 2
        )
        #expect(
            controlPackets.dropFirst(readyPacketCount).filter {
                normalizedControlPacket($0.data) == projectionOff
            }.count == 2
        )
        #expect(
            await harness.session.enqueue(
                EncodedAccessUnit(
                    annexB: Data([0, 0, 1, 0x61, 1]),
                    presentationTime: .milliseconds(66),
                    isKeyFrame: false
                )
            ) == .notProjecting
        )

        await harness.session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("artwork chunks use gaps from actual send completion")
    func artworkPacing() async throws {
        var harness = try await makeReadySession()
        let session = harness.session
        let start = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value

        await session.updateMedia(
            K1GMediaSnapshot(
                title: "Track",
                album: "Album",
                artist: "Artist",
                artworkJPEG: Data(repeating: 0x5A, count: 1_500)
            )
        )
        try await permitCommand(
            .mediaActive(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .nowPlaying(title: "Track", album: "Album", artist: "Artist"),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .albumArtMarker(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        await permitTLV(
            type: 0x05,
            subtype: 0x40,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        await harness.clock.waitForSleeper(requested: .milliseconds(10))
        harness.clock.advance(by: .milliseconds(9))
        let pendingBeforeGap = await harness.transport.pendingPackets()
        #expect(
            pendingBeforeGap.contains {
                $0.count > 18
                    && $0[$0.startIndex + 17] == 0x05
                    && $0[$0.startIndex + 18] == 0x40
            } == false
        )
        harness.clock.advance(by: .milliseconds(1))

        await permitTLV(
            type: 0x05,
            subtype: 0x40,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )

        let packets = await harness.transport.sentPackets()
        let chunks = packets.filter {
            $0.data.count > 18 && $0.data[$0.data.startIndex + 17] == 0x05 && $0.data[$0.data.startIndex + 18] == 0x40
        }
        #expect(chunks.count == 2)
        #expect(chunks[1].completedAt - chunks[0].completedAt >= .milliseconds(10))

        await session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("replayed playback follows the final artwork chunk")
    func replayPlaybackAfterArtwork() async throws {
        var harness = try await makeReadySession()
        let session = harness.session
        await session.updateMedia(
            K1GMediaSnapshot(
                title: "Track",
                album: "Album",
                artist: "Artist",
                playback: .playing,
                artworkJPEG: Data(repeating: 0x5A, count: 1_500)
            )
        )

        let start = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value
        try await permitCommand(
            .mediaActive(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .nowPlaying(title: "Track", album: "Album", artist: "Artist"),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .albumArtMarker(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )

        var replayPackets: [Data] = []
        var artworkCount = 0
        for _ in 0..<3 {
            let packet = await permitPacket(
                transport: harness.transport,
                sentCount: &harness.sentCount,
                matching: { _ in true }
            )
            replayPackets.append(packet.data)
            let isArtwork =
                packet.data.count > 18
                && packet.data[packet.data.startIndex + 17] == 0x05
                && packet.data[packet.data.startIndex + 18] == 0x40
            if isArtwork {
                artworkCount += 1
                if artworkCount == 1 {
                    await harness.clock.waitForSleeper(requested: .milliseconds(10))
                    harness.clock.advance(by: .milliseconds(10))
                }
            }
        }

        let playback = normalizedControlPacket(try K1GCodec.encode(.mediaPlayback(true)))
        let playbackIndex = try #require(
            replayPackets.firstIndex {
                normalizedControlPacket($0) == playback
            }
        )
        let finalArtworkIndex = try #require(
            replayPackets.lastIndex {
                $0.count > 18
                    && $0[$0.startIndex + 17] == 0x05
                    && $0[$0.startIndex + 18] == 0x40
            }
        )
        #expect(artworkCount == 2)
        #expect(playbackIndex > finalArtworkIndex)

        await session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("media replacement and clear invalidate unsent artwork")
    func mediaRevisionCancellation() async throws {
        var harness = try await makeReadySession()
        let session = harness.session
        let start = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value

        await harness.session.updateMedia(
            K1GMediaSnapshot(
                title: "A",
                album: "Album A",
                artist: "Artist",
                playback: .playing,
                artworkJPEG: Data(repeating: 0xA1, count: 2_500)
            )
        )
        try await permitCommand(
            .mediaActive(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .nowPlaying(title: "A", album: "Album A", artist: "Artist"),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .albumArtMarker(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .mediaPlayback(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        await waitForPendingTLV(
            type: 0x05,
            subtype: 0x40,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )

        await harness.session.updateMedia(
            K1GMediaSnapshot(
                title: "B",
                album: "Album B",
                artist: "Artist",
                playback: .paused,
                artworkJPEG: Data(repeating: 0xB2, count: 2_500)
            )
        )
        try await permitCommand(
            .mediaActive(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .nowPlaying(title: "B", album: "Album B", artist: "Artist"),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .albumArtMarker(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .mediaPlayback(false),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        await waitForPendingTLV(
            type: 0x05,
            subtype: 0x40,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )

        // updateMedia does not return until the blocked, not-yet-sent B chunk is cancelled.
        await harness.session.updateMedia(nil)
        try await permitCommand(
            .mediaActive(false),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .albumArtMarker(false),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )

        let packets = await harness.transport.sentPackets()
        let inactive = try K1GCodec.encode(.mediaActive(false))
        let noArtwork = try K1GCodec.encode(.albumArtMarker(false))
        #expect(normalizedControlPacket(packets[packets.count - 2].data) == normalizedControlPacket(inactive))
        #expect(normalizedControlPacket(packets[packets.count - 1].data) == normalizedControlPacket(noArtwork))
        let artworkChunks = packets.filter {
            $0.data.count > 18 && $0.data[$0.data.startIndex + 17] == 0x05 && $0.data[$0.data.startIndex + 18] == 0x40
        }
        #expect(artworkChunks.isEmpty)

        await harness.session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("invalidating a blocked periodic media refresh keeps the session healthy")
    func stalePeriodicMediaSendIsNotFatal() async throws {
        var harness = try await makeReadySession()
        let start = Task { [session = harness.session] in try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value

        await harness.session.updateMedia(
            K1GMediaSnapshot(title: "A", album: "Album", artist: "Artist")
        )
        try await permitCommand(
            .mediaActive(true),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .nowPlaying(title: "A", album: "Album", artist: "Artist"),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .albumArtMarker(false),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )

        for tick in 1...4 {
            await harness.clock.waitForSleeper(requested: .milliseconds(250))
            harness.clock.advance(by: .milliseconds(250))
            try await permitCommand(
                .projectionFrame,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            if tick == 4 {
                try await permitCommand(
                    .routeCard(K1GRouteCard(title: "Harbor", projectionOn: true)),
                    transport: harness.transport,
                    sentCount: &harness.sentCount
                )
            }
        }
        // The one-second media card is now blocked in the transport.
        try await waitForPendingCommand(
            .nowPlaying(title: "A", album: "Album", artist: "Artist"),
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        await harness.session.updateMedia(
            K1GMediaSnapshot(title: "B", album: "New", artist: "Artist")
        )

        #expect(!(await harness.events.containsFailure()))
        #expect(
            await harness.session.enqueue(
                EncodedAccessUnit(
                    annexB: Data([0, 0, 1, 0x61, 1]),
                    presentationTime: .milliseconds(1),
                    isKeyFrame: false
                )
            ) == .accepted
        )

        await harness.session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("concurrent projection starts share one RTP stream and control transition")
    func concurrentProjectionStartIsSingleFlight() async throws {
        let gate = SessionRTPFactoryGate()
        let harness = try await makeReadySession(
            customRTPFactory: { _, _ in await gate.make() }
        )
        let session = harness.session
        let first = Task { try await session.startProjection() }
        let second = Task { try await session.startProjection() }
        await gate.waitForInvocation()
        for _ in 0..<8 {
            await Task.yield()
        }

        await gate.release()
        var sentCount = harness.sentCount
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &sentCount
        )
        // A spare permit prevents a regressed two-factory implementation from hanging the test.
        await harness.transport.permitNextSend()
        try await first.value
        try await second.value

        #expect(await gate.count() == 1)
        let projectionOn = normalizedControlPacket(try K1GCodec.encode(.projectionOn))
        let packets = await harness.transport.sentPackets()
        #expect(
            packets.filter {
                normalizedControlPacket($0.data) == projectionOn
            }.count == 1
        )

        await harness.session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("stop invalidates a projection start blocked in the RTP factory")
    func stopProjectionDuringRTPFactory() async throws {
        let gate = SessionRTPFactoryGate()
        let harness = try await makeReadySession(
            customRTPFactory: { _, _ in await gate.make() }
        )
        let session = harness.session
        let start = Task { try await session.startProjection() }
        await gate.waitForInvocation()

        await session.stopProjection()
        await gate.release()
        await harness.transport.permitNextSend()
        let startResult = await start.result

        switch startResult {
        case .success:
            Issue.record("Projection start succeeded after stop returned")
        case .failure(let error):
            #expect((error as? K1GSessionError) == .closed)
        }
        let projectionOn = normalizedControlPacket(try K1GCodec.encode(.projectionOn))
        let packets = await harness.transport.sentPackets()
        #expect(
            packets.contains {
                normalizedControlPacket($0.data) == projectionOn
            } == false
        )
        #expect(await gate.closedCount() == 1)
        #expect(
            await session.enqueue(
                EncodedAccessUnit(
                    annexB: Data([0, 0, 1, 0x61, 1]),
                    presentationTime: .milliseconds(1),
                    isKeyFrame: false
                )
            ) == .notProjecting
        )

        await session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("stop cancels a blocked projection On without stopping the writer")
    func stopProjectionDuringProjectionOn() async throws {
        let rtp = RTPPacketLog()
        var harness = try await makeReadySession(rtpLog: rtp)
        let session = harness.session
        let start = Task { try await session.startProjection() }
        try await waitForPendingCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )

        let projectionOn = normalizedControlPacket(try K1GCodec.encode(.projectionOn))
        let race = AsyncStream<ProjectionStartStopRaceEvent>.makeStream(
            bufferingPolicy: .unbounded
        )
        let cancellationObserver = Task { [transport = harness.transport] in
            for await cancelled in transport.cancelledSends {
                if normalizedControlPacket(cancelled) == projectionOn {
                    race.continuation.yield(.projectionOnCancelled)
                    return
                }
            }
        }
        let stop = Task {
            await session.stopProjection()
            race.continuation.yield(.stopReturned)
        }
        var raceIterator = race.stream.makeAsyncIterator()
        let firstEvent = try #require(await raceIterator.next())
        #expect(firstEvent == .projectionOnCancelled)

        let startResult: Result<Void, any Error>
        switch firstEvent {
        case .projectionOnCancelled:
            try await permitCommand(
                .projectionStop,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            try await permitCommand(
                .projectionOff,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            startResult = await start.result
        case .stopReturned:
            try await permitCommand(
                .projectionOn,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            startResult = await start.result
            let cleanupStop = Task { await session.stopProjection() }
            try await permitCommand(
                .projectionStop,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            try await permitCommand(
                .projectionOff,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            await cleanupStop.value
        }
        await stop.value
        race.continuation.finish()
        cancellationObserver.cancel()

        switch startResult {
        case .success:
            Issue.record("Projection start succeeded after stop cancelled projection On")
        case .failure(let error):
            #expect(error is CancellationError || (error as? K1GSessionError) == .closed)
        }
        let packets = await harness.transport.sentPackets()
        #expect(
            packets.contains {
                normalizedControlPacket($0.data) == projectionOn
            } == false
        )
        #expect(await rtp.closed)
        #expect(!(await harness.events.containsFailure()))

        await session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("navigation detail is never sent without a current route")
    func activeNavigationRequiresRoute() async throws {
        var harness = try await makeReadySession()
        let start = Task { [session = harness.session] in try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value

        await harness.session.updateRoute(nil)
        await harness.session.updateNavigation(
            K1GNavigationSnapshot(
                maneuver: 4,
                primaryDistance: 50,
                primaryUnit: 1,
                totalDistance: 500,
                totalUnit: 1
            )
        )
        let beforePackets = await harness.transport.sentPackets()
        let before = beforePackets.count
        for tick in 1...4 {
            await harness.clock.waitForSleeper(requested: .milliseconds(250))
            harness.clock.advance(by: .milliseconds(250))
            try await permitCommand(
                .projectionFrame,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            if tick == 4 {
                try await permitCommand(
                    .routeCard(K1GRouteCard(title: "", projectionOn: true)),
                    transport: harness.transport,
                    sentCount: &harness.sentCount
                )
                try await permitCommand(
                    .heartbeat(),
                    transport: harness.transport,
                    sentCount: &harness.sentCount
                )
            }
        }

        let active = normalizedControlPacket(
            try K1GCodec.encode(
                .activeNav(
                    K1GActiveNav(
                        maneuver: 4,
                        primaryDistance: 50,
                        primaryUnit: 1,
                        totalDistance: 500,
                        totalUnit: 1,
                        projectionOn: true
                    )
                )
            )
        )
        let packets = await harness.transport.sentPackets()
        #expect(
            packets[before...].contains {
                normalizedControlPacket($0.data) == active
            } == false
        )

        await harness.session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("stop racing close emits one Stop and one Off")
    func projectionStopAndCloseShareTermination() async throws {
        var harness = try await makeReadySession()
        let readyPacketCount = await harness.transport.sentPackets().count
        let session = harness.session
        let start = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value

        let stop = Task { await session.stopProjection() }
        try await waitForPendingCommand(
            .projectionStop,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        let close = Task { await session.close(farewell: true) }
        try await permitCommand(
            .projectionStop,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await permitCommand(
            .projectionOff,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        await stop.value
        await close.value

        let projectionStop = normalizedControlPacket(try K1GCodec.encode(.projectionStop))
        let projectionOff = normalizedControlPacket(try K1GCodec.encode(.projectionOff))
        let packets = await harness.transport.sentPackets()
        #expect(
            packets.dropFirst(readyPacketCount).filter {
                normalizedControlPacket($0.data) == projectionStop
            }.count == 1
        )
        #expect(
            packets.dropFirst(readyPacketCount).filter {
                normalizedControlPacket($0.data) == projectionOff
            }.count == 1
        )
        harness.collector.cancel()
    }

    @Test("RTP send failure terminates projection and fails the session")
    func rtpSendFailureEndsSession() async throws {
        let factory: K1GRTPFactory = { _, _ in
            RTPStream(
                sequenceNumber: 1,
                timestampBase: 2,
                ssrc: 3,
                send: { _, _ in throw SessionRTPProbeError.failed },
                closeTransport: {}
            )
        }
        var harness = try await makeReadySession(customRTPFactory: factory)
        let session = harness.session
        let start = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value

        #expect(
            await session.enqueue(
                EncodedAccessUnit(
                    annexB: Data([0, 0, 0, 1, 0x65, 1, 2, 3]),
                    presentationTime: .milliseconds(1),
                    isKeyFrame: true
                )
            ) == .accepted
        )
        let reason =
            K1GSessionError
            .transport("RTP send failed: failed")
            .localizedDescription
        await harness.events.wait(for: .failed(reason))
        await harness.events.wait(for: .stateChanged(.closed))
        #expect(
            await session.enqueue(
                EncodedAccessUnit(
                    annexB: Data([0, 0, 1, 0x61, 4]),
                    presentationTime: .milliseconds(2),
                    isKeyFrame: false
                )
            ) == .closed
        )
        harness.collector.cancel()
    }

    @Test("failed RTP transport closes before the session reaches closed")
    func failedRTPTeardownPrecedesSessionClosed() async throws {
        let closeGate = SessionRTPTransportCloseGate()
        let factory: K1GRTPFactory = { _, _ in
            RTPStream(
                sequenceNumber: 1,
                timestampBase: 2,
                ssrc: 3,
                send: { _, _ in throw SessionRTPProbeError.failed },
                closeTransport: {
                    await closeGate.close()
                }
            )
        }
        var harness = try await makeReadySession(customRTPFactory: factory)
        let session = harness.session
        let start = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value

        #expect(
            await session.enqueue(
                EncodedAccessUnit(
                    annexB: Data([0, 0, 0, 1, 0x65, 1, 2, 3]),
                    presentationTime: .milliseconds(1),
                    isKeyFrame: true
                )
            ) == .accepted
        )
        let reason =
            K1GSessionError
            .transport("RTP send failed: failed")
            .localizedDescription
        await harness.events.wait(for: .failed(reason))
        await closeGate.waitForInvocation()
        for _ in 0..<64 {
            await Task.yield()
        }

        #expect(!(await closeGate.isCompleted()))
        #expect(!(await harness.events.contains(.stateChanged(.closed))))

        await closeGate.release()
        await closeGate.waitForCompletion()
        await harness.events.wait(for: .stateChanged(.closed))
        #expect(await closeGate.isCompleted())
        harness.collector.cancel()
    }

    @Test("periodic scheduler keeps cadence order without catch-up bursts")
    func periodicCadenceAndNoCatchUp() async throws {
        var harness = try await makeReadySession()
        let session = harness.session
        let start = Task { try await session.startProjection() }
        try await permitCommand(
            .projectionOn,
            transport: harness.transport,
            sentCount: &harness.sentCount
        )
        try await start.value

        // Four on-time quarter ticks: three projection-only ticks, then
        // projectionFrame -> routeCard -> heartbeat at the one-second boundary.
        for tick in 1...4 {
            await harness.clock.waitForSleeper(requested: .milliseconds(250))
            harness.clock.advance(by: .milliseconds(250))
            try await permitCommand(
                .projectionFrame,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            if tick == 4 {
                try await permitCommand(
                    .routeCard(K1GRouteCard(title: "Harbor", projectionOn: true)),
                    transport: harness.transport,
                    sentCount: &harness.sentCount
                )
                try await permitCommand(
                    .heartbeat(),
                    transport: harness.transport,
                    sentCount: &harness.sentCount
                )
            }
        }

        let beforeDelayedPackets = await harness.transport.sentPackets()
        let beforeDelayedTicks = beforeDelayedPackets.count
        let jumps: [Duration] = [.seconds(9), .seconds(9), .seconds(9), .seconds(4)]
        let clockTime = sessionTestClockTime()
        for (index, jump) in jumps.enumerated() {
            let telemetry = K1GSessionEvent.telemetry(sub: UInt8(index), value: Data([1]))
            await harness.transport.deliver(
                incomingPacket([(0x0C, UInt8(index), Data([1]))])
            )
            await harness.events.wait(for: telemetry)
            await harness.clock.waitForSleeper(requested: .milliseconds(250))
            harness.clock.advance(by: jump)
            // A delayed wake emits one current tick, never every missed quarter tick.
            try await permitCommand(
                .projectionFrame,
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            try await permitCommand(
                .routeCard(K1GRouteCard(title: "Harbor", projectionOn: true)),
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            try await permitCommand(
                .heartbeat(),
                transport: harness.transport,
                sentCount: &harness.sentCount
            )
            if index == 2 {
                try await permitCommand(
                    .timeSync(
                        hour: clockTime.hour,
                        minute: clockTime.minute,
                        second: clockTime.second
                    ),
                    transport: harness.transport,
                    sentCount: &harness.sentCount
                )
            }
        }
        let afterDelayedPackets = await harness.transport.sentPackets()
        let delayedPacketCount = afterDelayedPackets.count - beforeDelayedTicks
        #expect(delayedPacketCount == 13)

        let packets = await harness.transport.sentPackets()
        let delayed = packets[beforeDelayedTicks...].map { normalizedControlPacket($0.data) }
        let final = Array(delayed.suffix(3))
        #expect(final[0] == normalizedControlPacket(try K1GCodec.encode(.projectionFrame)))
        #expect(
            final[1]
                == normalizedControlPacket(
                    try K1GCodec.encode(.routeCard(K1GRouteCard(title: "Harbor", projectionOn: true)))
                )
        )
        #expect(final[2] == normalizedControlPacket(try K1GCodec.encode(.heartbeat())))
        let timeSync = normalizedControlPacket(
            try K1GCodec.encode(
                .timeSync(
                    hour: clockTime.hour,
                    minute: clockTime.minute,
                    second: clockTime.second
                )
            )
        )
        #expect(delayed.filter { $0 == timeSync }.count == 1)

        await session.close(farewell: false)
        harness.collector.cancel()
    }

    @Test("concurrent close has one bounded farewell and closes blocked IO")
    func concurrentCloseBarrier() async throws {
        let harness = try await makeReadySession()
        let timeoutRegistrations = harness.clock.registrationCount(for: .seconds(1))
        let session = harness.session
        let first = Task { await session.close(farewell: true) }
        let second = Task { await session.close(farewell: true) }
        let third = Task { await session.close(farewell: true) }

        var sentCount = harness.sentCount
        try await waitForPendingCommand(
            .projectionStop,
            transport: harness.transport,
            sentCount: &sentCount
        )
        await harness.clock.waitForRegistration(
            requested: .seconds(1),
            after: timeoutRegistrations
        )
        harness.clock.advance(by: .seconds(1))
        await first.value
        await second.value
        await third.value

        #expect(await harness.transport.isClosed())
        #expect(await harness.events.contains(.stateChanged(.closed)))
        #expect(!(await harness.events.containsFailure()))
        harness.collector.cancel()
    }
}
