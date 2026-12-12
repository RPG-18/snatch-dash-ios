import Foundation
import Testing

@testable import SnatchDash

@Suite(.timeLimit(.minutes(1)))
struct DashConnectionTests {
    private func wait(
        _ connection: DashConnection,
        for phase: DashConnectionSnapshot.Phase
    ) async -> DashConnectionSnapshot? {
        for await value in await connection.updates() {
            if value.phase == phase { return value }
        }
        return nil
    }

    @Test func savedWiFiCredentialsCanBeReplacedAndForgotten() throws {
        let credentials = DashCredentials(service: "SnatchDashTests.\(UUID().uuidString)")
        defer { try? credentials.delete() }
        #expect(try credentials.load() == nil)
        let first = DashCredentials.Value(ssid: "K1G-TEST", password: "first password")
        try credentials.save(first)
        #expect(try credentials.load() == first)
        let replacement = DashCredentials.Value(ssid: "K1G-NEXT", password: "next password")
        try credentials.save(replacement)
        #expect(try credentials.load() == replacement)
        try credentials.delete()
        #expect(try credentials.load() == nil)
    }

    @Test func userDenialStopsAutomaticAttempts() async throws {
        let clock = ConnectionTestClock()
        let harness = ConnectionHarness()
        await harness.setJoinError(.userDenied)
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        await connection.connect(ssid: "K1G-TEST", password: "secret")
        let result = try #require(await wait(connection, for: .failed))
        #expect(result.message == DashWiFiError.userDenied.localizedDescription)
        clock.advance(.seconds(121))
        #expect(await harness.joinCount == 1)
        #expect(await harness.openCount == 0)
        await connection.disconnect()
    }

    @Test func appliedConfigurationDoesNotDeclareReady() async throws {
        let clock = ConnectionTestClock()
        let harness = ConnectionHarness()
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        var sleeps = clock.sleeps.makeAsyncIterator()
        await connection.connect(ssid: "K1G-TEST", password: "")
        while let interval = await sleeps.next(), interval != .seconds(1) {}
        let state = try #require(await wait(connection, for: .awaitingLink))
        #expect(!state.projectionActive)
        #expect(await harness.openCount == 0)
        #expect(await harness.joinCount == 1)
        await connection.disconnect()
    }

    @Test func deadlineIsFiniteAndDoesNotForgetNetwork() async throws {
        let clock = ConnectionTestClock()
        let harness = ConnectionHarness()
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        var sleeps = clock.sleeps.makeAsyncIterator()
        await connection.connect(ssid: "K1G-TEST", password: "")
        while let interval = await sleeps.next(), interval != .seconds(120) {}
        clock.advance(.seconds(120))
        let state = try #require(await wait(connection, for: .failed))
        #expect(state.message == DashWiFiError.deadlineExceeded.localizedDescription)
        #expect(await harness.openCount == 0)
        await connection.disconnect()
    }

    @Test func disconnectInvalidatesDelayedNetworkResult() async throws {
        let harness = ConnectionHarness()
        await harness.blockLink()
        let connection = DashConnection(services: harness.services)
        var requests = harness.requests.makeAsyncIterator()
        await connection.connect(ssid: "K1G-TEST", password: "")
        #expect(await requests.next() == "link")
        await connection.disconnect()
        await harness.releaseLink(try Self.link())
        // An explicit actor barrier follows delivery; no old result may reopen ports.
        await connection.setForeground(true)
        #expect(await harness.openCount == 0)
        let state = try #require(await wait(connection, for: .idle))
        #expect(state.message.contains("сохранена"))
    }

    @Test func existingSessionIgnoresRepeatedConnectAndClosesOnce() async throws {
        let harness = ConnectionHarness()
        await harness.setLink(try Self.link())
        let connection = DashConnection(services: harness.services)
        let accepted = UUID()
        await connection.connect(ssid: "K1G-TEST", password: "", requestID: accepted)
        _ = await wait(connection, for: .ready)
        await connection.connect(ssid: "K1G-TEST", password: "", requestID: UUID())
        await connection.setForeground(false)
        #expect(await connection.currentSnapshot().requestID == accepted)
        #expect(await harness.openCount == 1)
        #expect(await harness.closeCount == 0)
        await connection.disconnect()
        #expect(await harness.closeCount == 1)
    }

    @Test func fourRetriesDoNotResetOnBriefHandshakes() async throws {
        let clock = ConnectionTestClock()
        let harness = ConnectionHarness()
        await harness.setLink(try Self.link())
        await harness.failRun()
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        var sleeps = clock.sleeps.makeAsyncIterator()
        await connection.connect(ssid: "K1G-TEST", password: "")
        for _ in 0..<4 {
            while let interval = await sleeps.next(), interval != .milliseconds(1500) {}
            clock.advance(.milliseconds(1500))
        }
        let state = try #require(await wait(connection, for: .failed))
        #expect(state.message.hasPrefix(DashWiFiError.retryBudgetExceeded.localizedDescription))
        #expect(state.message.contains("transport test denied"))
        #expect(await harness.openCount == 5)
        #expect(await harness.closeCount == 5)
        await connection.disconnect()
    }

    @Test func changedLinkDuringOpenNeverRunsOldHandshake() async throws {
        let harness = ConnectionHarness()
        let old = try Self.link()
        let replacement = try DashLink(
            ssid: old.ssid, interfaceName: old.interfaceName, interfaceIndex: old.interfaceIndex,
            address: "192.168.60.10", netmask: old.netmask
        )
        await harness.setLink(old)
        await harness.replaceLinkOnNextOpen(replacement)
        let connection = DashConnection(services: harness.services)
        await connection.connect(ssid: old.ssid, password: "")
        _ = await wait(connection, for: .ready)
        #expect(await harness.runLinks == [replacement])
        #expect(await harness.closeCount == 1)
        await connection.disconnect()
    }

    @Test func expiredDeadlineCannotBeCancelledByLateReady() async throws {
        let clock = ConnectionTestClock()
        let harness = ConnectionHarness()
        await harness.setLink(try Self.link())
        await harness.jumpClockAfterRun(clock)
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        await connection.connect(ssid: "K1G-TEST", password: "")
        let state = try #require(await wait(connection, for: .failed))
        #expect(state.message == DashWiFiError.deadlineExceeded.localizedDescription)
        #expect(await harness.closeCount == 1)
        await connection.disconnect()
    }

    @Test func resumePausesTrafficUntilSelectedLinkIsRevalidated() async throws {
        let clock = ConnectionTestClock()
        let harness = ConnectionHarness()
        let selected = try Self.link()
        await harness.setLink(selected)
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        await connection.connect(ssid: selected.ssid, password: "")
        _ = await wait(connection, for: .ready)
        await connection.setForeground(false)
        await harness.blockLink()
        var requests = harness.requests.makeAsyncIterator()
        let resume = Task { await connection.setForeground(true) }
        #expect(await requests.next() == "link")
        #expect(await harness.pauseHistory.last == true)
        _ = await wait(connection, for: .recovering)
        await harness.releaseLink(selected)
        await resume.value
        _ = await wait(connection, for: .ready)
        #expect(await harness.pauseHistory == [true, false])
        await connection.disconnect()
    }

    @Test func foregroundCannotSeeReadyWhileOldLinkIsClosing() async throws {
        let clock = ConnectionTestClock()
        let harness = ConnectionHarness()
        let original = try Self.link()
        let replacement = try DashLink(
            ssid: original.ssid, interfaceName: original.interfaceName, interfaceIndex: original.interfaceIndex,
            address: "192.168.60.10", netmask: original.netmask)
        await harness.setLink(original)
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        var sleeps = clock.sleeps.makeAsyncIterator()
        var requests = harness.requests.makeAsyncIterator()
        await connection.connect(ssid: original.ssid, password: "")
        _ = try #require(await wait(connection, for: .ready))
        while let interval = await sleeps.next(), interval != .seconds(1) {}

        await connection.setForeground(false)
        await harness.setLink(replacement)
        await harness.holdNextClose()
        clock.advance(.seconds(1))
        #expect(await requests.next() == "close")

        await connection.setForeground(true)
        let duringClose = await connection.currentSnapshot()
        #expect(duringClose.phase == .recovering)
        #expect(!duringClose.projectionActive)
        await harness.releaseClose()
        _ = try #require(await wait(connection, for: .ready))
        #expect(await harness.runLinks == [original, replacement])
        await connection.disconnect()
    }

    @Test(arguments: [false, true])
    func retrySettlementCountsOnlyLiveProjection(qualifies: Bool) async throws {
        let clock = ConnectionTestClock()
        let harness = ConnectionHarness()
        await harness.setLink(try Self.link())
        await harness.failNextRuns(4)
        let connection = DashConnection(services: harness.services, timing: clock.timing)
        var sleeps = clock.sleeps.makeAsyncIterator()
        await connection.connect(ssid: "K1G-TEST", password: "")
        for _ in 0..<4 {
            while let interval = await sleeps.next(), interval != .milliseconds(1500) {}
            clock.advance(.milliseconds(1500))
        }
        _ = await wait(connection, for: .ready)
        while let interval = await sleeps.next(), interval != .seconds(1) {}
        await harness.emit(.projection(true))
        for await value in await connection.updates() {
            if value.projectionActive { break }
        }
        clock.jumpWithoutWaking(.milliseconds(qualifies ? 20_100 : 19_800))
        await harness.emit(.ended("projection transport failed"))
        _ = await wait(connection, for: .recovering)
        // Delayed polling and teardown must not add post-failure time to stability.
        clock.jumpWithoutWaking(.seconds(1))
        clock.advance(.zero)
        if qualifies {
            while let interval = await sleeps.next(), interval != .milliseconds(1500) {}
            clock.advance(.milliseconds(1500))
            _ = await wait(connection, for: .ready)
            #expect(await harness.openCount == 6)
        } else {
            let value = try #require(await wait(connection, for: .failed))
            #expect(value.message.contains("projection transport failed"))
            #expect(await harness.openCount == 5)
        }
        await connection.disconnect()
    }

    private static func link() throws -> DashLink {
        try DashLink(
            ssid: "K1G-TEST", interfaceName: "test-wifi", interfaceIndex: 1,
            address: "192.168.50.10", netmask: "255.255.255.0")
    }
}

private actor ConnectionHarness {
    private var linkValue: DashLink?
    private var joinError: DashWiFiError?
    private var runFails = false
    private var failuresRemaining = 0
    private var signalContinuation: AsyncStream<DashSessionHandle.Signal>.Continuation?
    private var block = false
    private var linkWaiter: CheckedContinuation<DashLink?, Never>?
    private var holdClose = false
    private var closeWaiter: CheckedContinuation<Void, Never>?
    private var replacementAtOpen: DashLink?
    private var jumpClock: ConnectionTestClock?
    private(set) var runLinks: [DashLink] = []
    private(set) var pauseHistory: [Bool] = []
    private(set) var joinCount = 0
    private(set) var openCount = 0
    private(set) var closeCount = 0
    nonisolated let requests: AsyncStream<String>
    private let requestContinuation: AsyncStream<String>.Continuation

    init() { (requests, requestContinuation) = AsyncStream.makeStream() }

    nonisolated var services: DashConnectionServices {
        DashConnectionServices(
            join: { _, _ in try await self.join() },
            link: { _ in await self.link() },
            open: { await self.open($0) }
        )
    }

    func setJoinError(_ error: DashWiFiError) { joinError = error }
    func setLink(_ link: DashLink) { linkValue = link }
    func failRun() { runFails = true }
    func failNextRuns(_ count: Int) { failuresRemaining = count }
    func emit(_ signal: DashSessionHandle.Signal) { signalContinuation?.yield(signal) }
    func blockLink() { block = true }
    func holdNextClose() { holdClose = true }
    func releaseClose() {
        closeWaiter?.resume()
        closeWaiter = nil
    }
    func replaceLinkOnNextOpen(_ link: DashLink) { replacementAtOpen = link }
    func jumpClockAfterRun(_ clock: ConnectionTestClock) { jumpClock = clock }
    func releaseLink(_ value: DashLink) {
        linkWaiter?.resume(returning: value)
        linkWaiter = nil
        block = false
    }

    private func join() throws {
        joinCount += 1
        if let joinError { throw joinError }
    }

    private func link() async -> DashLink? {
        if block {
            return await withCheckedContinuation { continuation in
                linkWaiter = continuation
                requestContinuation.yield("link")
            }
        }
        return linkValue
    }

    private func open(_ selectedLink: DashLink) -> DashSessionHandle {
        openCount += 1
        let fails = runFails || failuresRemaining > 0
        if failuresRemaining > 0 { failuresRemaining -= 1 }
        let (signals, continuation) = AsyncStream<DashSessionHandle.Signal>.makeStream()
        signalContinuation = continuation
        if let replacementAtOpen {
            linkValue = replacementAtOpen
            self.replacementAtOpen = nil
        }
        return DashSessionHandle(
            run: { try await self.run(link: selectedLink, fails: fails) },
            close: { _ in
                continuation.finish()
                await self.closed()
            },
            events: { signals },
            setTrafficPaused: { await self.setPaused($0) },
            updateMedia: { _ in },
            video: DashVideoDestination(
                start: { continuation.yield(.projection(true)) },
                stop: { continuation.yield(.projection(false)) },
                configure: { _ in true },
                enqueue: { _ in .accepted }
            )
        )
    }

    private func closed() async {
        if holdClose {
            holdClose = false
            await withCheckedContinuation { continuation in
                closeWaiter = continuation
                requestContinuation.yield("close")
            }
        }
        closeCount += 1
    }
    private func setPaused(_ value: Bool) { pauseHistory.append(value) }
    private func run(link: DashLink, fails: Bool) throws {
        runLinks.append(link)
        jumpClock?.jumpWithoutWaking(.seconds(121))
        if fails { throw HarnessError() }
    }
}

private struct HarnessError: Error, LocalizedError {
    var errorDescription: String? { "transport test denied" }
}
