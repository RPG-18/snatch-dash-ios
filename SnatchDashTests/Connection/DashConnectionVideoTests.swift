import CoreVideo
import Foundation
import Testing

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

private actor VideoConnectionHarness {
    struct Receipt: Sendable {
        let owner: UUID
        let frame: EncodedAccessUnit
    }
    nonisolated let receipts: AsyncStream<Receipt>
    private let receipt: AsyncStream<Receipt>.Continuation
    private var owner = UUID()
    private var rejects = false
    private var active = false
    private(set) var received: [EncodedAccessUnit] = []
    nonisolated let frames: AsyncStream<EncodedAccessUnit>
    private let continuation: AsyncStream<EncodedAccessUnit>.Continuation
    private var signal: AsyncStream<DashSessionHandle.Signal>.Continuation?
    private var enqueueGate: CheckedContinuation<Void, Never>?
    private var hold = false
    private(set) var projectionStarts = 0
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
    func holdNextEnqueue() { hold = true }
    func releaseEnqueue() {
        enqueueGate?.resume()
        enqueueGate = nil
    }
    func loseSession() { signal?.yield(.ended("test network lost")) }

    private func handle() -> DashSessionHandle {
        owner = UUID()
        let current = owner
        active = false
        let (events, signal) = AsyncStream<DashSessionHandle.Signal>.makeStream()
        self.signal = signal
        return DashSessionHandle(
            run: {}, close: { _ in signal.finish() }, events: { events }, setTrafficPaused: { _ in },
            updateMedia: { await self.recordMedia($0, owner: current) },
            video: DashVideoDestination(
                start: { await self.setActive(true, owner: current) },
                stop: { await self.setActive(false, owner: current) },
                configure: { _ in await self.configures(owner: current) },
                enqueue: { await self.receive($0, owner: current) }
            )
        )
    }

    private func setActive(_ value: Bool, owner: UUID) {
        guard self.owner == owner else { return }
        active = value
        if value { projectionStarts += 1 } else { stopped.yield(true) }
        signal?.yield(.projection(value))
    }
    private func recordMedia(_ media: K1GMediaSnapshot?, owner: UUID) {
        guard self.owner == owner else { return }
        mediaCommands.append(media?.title)
    }

    private func configures(owner: UUID) -> Bool { self.owner == owner && active && !rejects }
    private func receive(_ frame: EncodedAccessUnit, owner: UUID) async -> K1GProjectionEnqueueResult {
        if hold {
            hold = false
            await withCheckedContinuation { continuation in
                enqueueGate = continuation
                heldEnqueue.yield(true)
            }
        }
        guard self.owner == owner, active else { return .notProjecting }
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
    func close() {
        waiter?.resume(throwing: CancellationError())
        waiter = nil
        finished.finish()
    }
}
