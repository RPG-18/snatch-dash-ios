import Foundation
import Testing
@testable import SnatchDash

@Suite("K1G timeout boundaries")
struct K1GSessionTimeoutTests {
    @Test("auth re-asks at two seconds and fails at fifteen with a blocked writer")
    func authenticationDeadlineAndReask() async throws {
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
            K1GScripts.initialBurst(hostname: "Snatch", time: sessionTestClockTime()),
            transport: transport,
            clock: clock,
            sentCount: &sentCount
        )
        await clock.waitForSleeper(requested: .seconds(15))
        await clock.waitForSleeper(requested: .seconds(2))
        let authStartedAt = clock.now
        let request = normalizedControlPacket(try K1GCodec.encode(.authRequest))
        let tickRegistration = clock.registrationCount(for: .milliseconds(250))

        clock.advance(by: .milliseconds(1_999))
        try await permitCommand(.heartbeat(), transport: transport, sentCount: &sentCount)
        await clock.waitForRegistration(requested: .milliseconds(250), after: tickRegistration)
        let beforeBoundary = await transport.sentPackets()
        #expect(beforeBoundary.filter { normalizedControlPacket($0.data) == request }.count == 1)

        clock.advance(by: .milliseconds(1))
        let reask = try await permitCommand(.authRequest, transport: transport, sentCount: &sentCount)
        #expect(reask.completedAt == authStartedAt + .seconds(2))
        await clock.waitForSleeper(requested: .seconds(2))

        clock.advance(by: .milliseconds(12_999))
        await transport.waitForPendingSendCount(1)
        #expect(!(await transport.isClosed()))
        clock.advance(by: .milliseconds(1))
        do {
            try await run.value
            Issue.record("Expected authentication to expire at the fifteen-second boundary")
        } catch let error as K1GSessionError {
            #expect(error == .authenticationTimedOut)
        }
        #expect(await transport.isClosed())
    }

    @Test("valid RX resets silence and the watchdog allows exactly ten seconds")
    func watchdogBoundaryAndValidReceive() async throws {
        let harness = try await makeReadySession()
        let telemetry = K1GSessionEvent.telemetry(sub: 1, value: Data([1]))
        await harness.transport.deliver(incomingPacket([(0x0C, 1, Data([1]))]))
        await harness.events.wait(for: telemetry)
        await harness.clock.waitForSleeper(requested: .seconds(1))
        var previous = harness.clock.registrationCount(for: .seconds(1))
        harness.clock.advance(by: .seconds(10))
        await harness.clock.waitForRegistration(requested: .seconds(1), after: previous)
        #expect(!(await harness.events.containsFailure()))

        let refreshed = K1GSessionEvent.telemetry(sub: 2, value: Data([2]))
        await harness.transport.deliver(incomingPacket([(0x0C, 2, Data([2]))]))
        await harness.events.wait(for: refreshed)
        previous = harness.clock.registrationCount(for: .seconds(1))
        harness.clock.advance(by: .seconds(10))
        await harness.clock.waitForRegistration(requested: .seconds(1), after: previous)
        #expect(!(await harness.events.containsFailure()))

        harness.clock.advance(by: .seconds(1))
        await harness.events.wait(for: .failed(K1GSessionError.watchdogTimedOut.localizedDescription))
        await harness.session.close(farewell: false)
        #expect(await harness.transport.isClosed())
        harness.collector.cancel()
    }
}
