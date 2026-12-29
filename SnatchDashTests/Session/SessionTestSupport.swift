import Foundation
import Testing
@testable import SnatchDash

final class SessionTestClock: @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let requested: Duration
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct SleeperObserver {
        let requested: Duration
        let continuation: CheckedContinuation<Void, Never>
    }
    private struct RegistrationObserver {
        let requested: Duration
        let minimumCount: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var current: Duration = .zero
    private var sleepers: [UUID: Sleeper] = [:]
    private var observers: [SleeperObserver] = []
    private var registrations: [Duration: Int] = [:]
    private var registrationObservers: [RegistrationObserver] = []

    var timing: DashTiming {
        DashTiming(
            now: { self.now },
            sleep: { try await self.sleep(for: $0) },
            date: { sessionTestDate }
        )
    }

    var now: Duration {
        lock.withLock { current }
    }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        guard duration > .zero else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let readyObservers = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return []
                    }
                    registrations[duration, default: 0] += 1
                    sleepers[id] = Sleeper(
                        id: id,
                        requested: duration,
                        deadline: current + duration,
                        continuation: continuation
                    )
                    var ready: [CheckedContinuation<Void, Never>] = []
                    observers.removeAll { observer in
                        if observer.requested == duration {
                            ready.append(observer.continuation)
                            return true
                        }
                        return false
                    }
                    registrationObservers.removeAll { observer in
                        if observer.requested == duration,
                            registrations[duration, default: 0] >= observer.minimumCount
                        {
                            ready.append(observer.continuation)
                            return true
                        }
                        return false
                    }
                    return ready
                }
                for observer in readyObservers {
                    observer.resume()
                }
            }
        } onCancel: {
            let sleeper = self.lock.withLock { self.sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func waitForSleeper(requested duration: Duration) async {
        let alreadyPresent = lock.withLock {
            sleepers.values.contains { $0.requested == duration }
        }
        if alreadyPresent { return }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if sleepers.values.contains(where: { $0.requested == duration }) {
                    return true
                }
                observers.append(SleeperObserver(requested: duration, continuation: continuation))
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func registrationCount(for duration: Duration) -> Int {
        lock.withLock { registrations[duration, default: 0] }
    }

    func waitForRegistration(requested duration: Duration, after count: Int) async {
        let minimum = count + 1
        let alreadyRegistered = lock.withLock {
            registrations[duration, default: 0] >= minimum
        }
        if alreadyRegistered { return }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if registrations[duration, default: 0] >= minimum {
                    return true
                }
                registrationObservers.append(
                    RegistrationObserver(
                        requested: duration,
                        minimumCount: minimum,
                        continuation: continuation
                    )
                )
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func advance(by duration: Duration) {
        let ready = lock.withLock { () -> [Sleeper] in
            current += duration
            let due = sleepers.values.filter { $0.deadline <= current }
            for sleeper in due {
                sleepers.removeValue(forKey: sleeper.id)
            }
            return due
        }
        for sleeper in ready {
            sleeper.continuation.resume()
        }
    }
}

actor SessionTestTransport: K1GTransport {
    struct Sent: Sendable {
        let data: Data
        let completedAt: Duration
    }

    private struct PendingSend {
        let id: UUID
        let data: Data
        let guidanceLifetime: DashCodecGeneration?
        let continuation: CheckedContinuation<DashDatagramSendResult, Error>
    }

    nonisolated let cancelledSends: AsyncStream<Data>

    private let now: @Sendable () -> Duration
    private let cancelledSendContinuation: AsyncStream<Data>.Continuation
    private var sequence: UInt8 = 0
    private var pendingSends: [PendingSend] = []
    private var sendPermits = 0
    private var sent: [Sent] = []
    private var sentWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var pendingWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var incoming: [DashDatagram] = []
    private var receiveContinuation: CheckedContinuation<DashDatagram, Error>?
    private var closed = false

    init(now: @escaping @Sendable () -> Duration) {
        let cancellations = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        cancelledSends = cancellations.stream
        cancelledSendContinuation = cancellations.continuation
        self.now = now
    }

    func send(_ data: Data, guidanceLifetime: DashCodecGeneration?) async throws -> DashDatagramSendResult {
        guard !closed else { throw DashTransportError.closed }
        if sendPermits > 0 {
            sendPermits -= 1
            return complete(data, guidanceLifetime: guidanceLifetime)
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    pendingSends.append(
                        PendingSend(id: id, data: data, guidanceLifetime: guidanceLifetime, continuation: continuation)
                    )
                    resumePendingWaiters()
                }
            }
        } onCancel: {
            Task { await self.cancelSend(id: id) }
        }
    }

    private func cancelSend(id: UUID) {
        guard let index = pendingSends.firstIndex(where: { $0.id == id }) else { return }
        let pending = pendingSends.remove(at: index)
        cancelledSendContinuation.yield(pending.data)
        pending.continuation.resume(throwing: CancellationError())
        resumePendingWaiters()
    }

    func receive() async throws -> DashDatagram {
        guard !closed else { throw DashTransportError.closed }
        if !incoming.isEmpty {
            return incoming.removeFirst()
        }
        return try await withCheckedThrowingContinuation { continuation in
            receiveContinuation = continuation
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        receiveContinuation?.resume(throwing: DashTransportError.closed)
        receiveContinuation = nil
        let pending = pendingSends
        pendingSends.removeAll()
        for item in pending {
            item.continuation.resume(throwing: DashTransportError.closed)
        }
        cancelledSendContinuation.finish()
        resumePendingWaiters()
    }

    func deliver(_ data: Data, host: String = "10.44.0.9", port: UInt16 = 2_002) {
        let datagram = DashDatagram(data: data, host: host, port: port)
        if let continuation = receiveContinuation {
            receiveContinuation = nil
            continuation.resume(returning: datagram)
        } else {
            incoming.append(datagram)
        }
    }

    func permitNextSend() {
        guard !closed else { return }
        if pendingSends.isEmpty {
            sendPermits += 1
            return
        }
        let pending = pendingSends.removeFirst()
        pending.continuation.resume(returning: complete(pending.data, guidanceLifetime: pending.guidanceLifetime))
        resumePendingWaiters()
    }

    func waitForSentCount(_ count: Int) async {
        if sent.count >= count { return }
        await withCheckedContinuation { continuation in
            sentWaiters.append((count, continuation))
        }
    }

    func waitForPendingSendCount(_ count: Int) async {
        if pendingSends.count >= count { return }
        await withCheckedContinuation { continuation in
            pendingWaiters.append((count, continuation))
        }
    }

    func pendingPackets() -> [Data] {
        pendingSends.map(\.data)
    }

    func sentPackets() -> [Sent] {
        sent
    }

    func isClosed() -> Bool {
        closed
    }

    private func complete(_ input: Data, guidanceLifetime: DashCodecGeneration?) -> DashDatagramSendResult {
        guard guidanceLifetime?.isValid != false else { return .obsoleteCodecGeneration }
        var data = input
        if data.count > 16 {
            data[data.startIndex + 16] = sequence
            sequence &+= 1
        }
        sent.append(Sent(data: data, completedAt: now()))
        let ready = sentWaiters.filter { sent.count >= $0.0 }
        sentWaiters.removeAll { sent.count >= $0.0 }
        for (_, continuation) in ready {
            continuation.resume()
        }
        return .sent
    }

    private func resumePendingWaiters() {
        let ready = pendingWaiters.filter { pendingSends.count >= $0.0 }
        pendingWaiters.removeAll { pendingSends.count >= $0.0 }
        for (_, continuation) in ready {
            continuation.resume()
        }
    }
}

actor SessionEventLog {
    enum IdentityWaitError: Error, Equatable { case timeout }

    private var events: [K1GSessionEvent] = []
    private var observers: [(K1GSessionEvent, CheckedContinuation<Void, Never>)] = []
    private var identityObserver: AsyncStream<K1GSessionEvent>.Continuation?

    func append(_ event: K1GSessionEvent) {
        events.append(event)
        if case .identity = event { identityObserver?.yield(event) }
        let ready = observers.filter { $0.0 == event }
        observers.removeAll { $0.0 == event }
        for (_, continuation) in ready {
            continuation.resume()
        }
    }

    func nextIdentity(
        timeout: Duration = .seconds(3), after deliver: @Sendable () async -> Void
    ) async throws -> K1GSessionEvent {
        try #require(identityObserver == nil)
        let (stream, continuation) = AsyncStream<K1GSessionEvent>.makeStream(bufferingPolicy: .bufferingOldest(1))
        identityObserver = continuation
        defer {
            continuation.finish()
            identityObserver = nil
        }
        await deliver()
        return try await withThrowingTaskGroup(of: K1GSessionEvent.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                let event = await iterator.next()
                try Task.checkCancellation()
                guard let event else { throw CancellationError() }
                return event
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw IdentityWaitError.timeout
            }
            defer { group.cancelAll() }
            return try #require(try await group.next())
        }
    }

    func contains(_ event: K1GSessionEvent) -> Bool {
        events.contains(event)
    }
    func containsFailure() -> Bool {
        events.contains {
            if case .failed = $0 { return true }
            return false
        }
    }

    func wait(for event: K1GSessionEvent) async {
        if events.contains(event) { return }
        await withCheckedContinuation { continuation in
            observers.append((event, continuation))
        }
    }
}

actor RTPPacketLog {
    private var packets: [Data] = []
    var isEmpty: Bool { packets.isEmpty }
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var closed = false

    func append(_ packet: Data) {
        packets.append(packet)
        let ready = observers.filter { packets.count >= $0.0 }
        observers.removeAll { packets.count >= $0.0 }
        for (_, continuation) in ready {
            continuation.resume()
        }
    }

    func waitForPacketCount(_ count: Int) async {
        if packets.count >= count { return }
        await withCheckedContinuation { continuation in
            observers.append((count, continuation))
        }
    }

    func close() {
        closed = true
    }
}

// Captured dash RSA-1024 public key from the Android compatibility fixture
// packages/opendash_dash_engine/.../protocol/K1GCodecTest.kt (Huawei, 2026-09-18).
// It is public wire material, not a private key or application credential.
let sessionTestModulus = Data(
    testHex: """
        95DF7B975D9FF4E864C7468B89A205B75D3C6C773BD1E6E4E3A200595ACA2C03
        6836518AA7AE5C519CA8DA31CCD9AF8195FE1FC936122AFC6D7A7F380461C3A8
        31D22C8DFC1AC72F1CC9B5637B7C2AB660E5097EFE7F7D389471C7BF06E7F4B
        C206FA9087F190D6E5AC00DB0C48D8020A93C477DBC3B49AA64EEAB699246BD7B
        """)
let sessionTestExponent = Data([0x01, 0x00, 0x01])
let sessionTestDate = Date(timeIntervalSince1970: 1_700_000_000)

func sessionTestClockTime(calendar: Calendar = .current) -> K1GClockTime {
    let parts = calendar.dateComponents([.hour, .minute, .second], from: sessionTestDate)
    return K1GClockTime(
        hour: parts.hour ?? 0,
        minute: parts.minute ?? 0,
        second: parts.second ?? 0
    )
}

func normalizedControlPacket(_ packet: Data) -> Data {
    var result = packet
    if result.count > 16 {
        result[result.startIndex + 16] = 0
    }
    return result
}
@discardableResult
func permitPacket(
    transport: SessionTestTransport,
    sentCount: inout Int,
    matching predicate: (Data) -> Bool
) async -> SessionTestTransport.Sent {
    while true {
        await transport.waitForPendingSendCount(1)
        await transport.permitNextSend()
        sentCount += 1
        await transport.waitForSentCount(sentCount)
        let packets = await transport.sentPackets()
        let packet = packets[sentCount - 1]
        if predicate(packet.data) {
            return packet
        }
    }
}

@discardableResult
func permitCommand(
    _ command: K1GCommand,
    transport: SessionTestTransport,
    sentCount: inout Int
) async throws -> SessionTestTransport.Sent {
    let expected = normalizedControlPacket(try K1GCodec.encode(command))
    return await permitPacket(transport: transport, sentCount: &sentCount) {
        normalizedControlPacket($0) == expected
    }
}

@discardableResult
func permitTLV(
    type: UInt8,
    subtype: UInt8,
    transport: SessionTestTransport,
    sentCount: inout Int
) async -> SessionTestTransport.Sent {
    await permitPacket(transport: transport, sentCount: &sentCount) {
        $0.count > 18
            && $0[$0.startIndex + 17] == type
            && $0[$0.startIndex + 18] == subtype
    }
}
func waitForPendingCommand(
    _ command: K1GCommand,
    transport: SessionTestTransport,
    sentCount: inout Int
) async throws {
    let expected = normalizedControlPacket(try K1GCodec.encode(command))
    while true {
        await transport.waitForPendingSendCount(1)
        let pending = await transport.pendingPackets()
        if pending.contains(where: { normalizedControlPacket($0) == expected }) {
            return
        }
        await transport.permitNextSend()
        sentCount += 1
        await transport.waitForSentCount(sentCount)
    }
}
func waitForPendingTLV(
    type: UInt8,
    subtype: UInt8,
    transport: SessionTestTransport,
    sentCount: inout Int
) async {
    while true {
        await transport.waitForPendingSendCount(1)
        let pending = await transport.pendingPackets()
        if pending.contains(where: {
            $0.count > 18
                && $0[$0.startIndex + 17] == type
                && $0[$0.startIndex + 18] == subtype
        }) {
            return
        }
        await transport.permitNextSend()
        sentCount += 1
        await transport.waitForSentCount(sentCount)
    }
}

func permitScriptAllowingInterleaving(
    _ steps: [K1GScriptStep],
    transport: SessionTestTransport,
    clock: SessionTestClock,
    sentCount: inout Int
) async throws {
    for (index, step) in steps.enumerated() {
        try await permitCommand(
            step.command,
            transport: transport,
            sentCount: &sentCount
        )
        if index != steps.indices.last, step.pauseAfter > .zero {
            await clock.waitForSleeper(requested: step.pauseAfter)
            clock.advance(by: step.pauseAfter)
        }
    }
}

struct ReadySessionHarness {
    let session: K1GSession
    let transport: SessionTestTransport
    let clock: SessionTestClock
    let events: SessionEventLog
    let collector: Task<Void, Never>
    let identityKey: Data?
    var sentCount: Int
}

func isGuidancePacket(_ packet: Data) -> Bool {
    guard packet.count > 18 else { return false }
    let start = packet.startIndex
    return packet[start + 17] == 0x05 && (0x01...0x02).contains(packet[start + 18])
}

func testGuidanceFeed(_ snapshot: K1GGuidanceSnapshot) -> K1GGuidanceFeed {
    let feed = K1GGuidanceFeed()
    feed.bind(owner: UUID()) { _ in snapshot }
    return feed
}

func makeReadySession(
    guidanceFeed: K1GGuidanceFeed? = nil,
    exponentFirst: Bool = false,
    rtpLog: RTPPacketLog? = nil,
    clearPolicy: K1GClearPolicy = .init(),
    identityPeer: TestRSAKeyPair? = nil,
    customRTPFactory: K1GRTPFactory? = nil
) async throws -> ReadySessionHarness {
    let clock = SessionTestClock()
    let transport = SessionTestTransport(now: { clock.now })
    let link = try DashLink(
        ssid: "K1G-Test",
        interfaceName: "test0",
        interfaceIndex: 1,
        address: "10.44.0.2",
        netmask: "255.255.255.0"
    )
    let factory: K1GRTPFactory =
        customRTPFactory ?? { _, _ in
            RTPStream(
                sequenceNumber: 10,
                timestampBase: 20,
                ssrc: 30,
                send: { packet, _ in
                    await rtpLog?.append(packet)
                    return .sent
                },
                closeTransport: {
                    await rtpLog?.close()
                }
            )
        }
    let session = K1GSession(
        ssid: "K1G-Test",
        transport: transport,
        link: link,
        timing: clock.timing,
        clearPolicy: clearPolicy,
        rtpFactory: factory
    )
    await session.setGuidanceFeed(guidanceFeed)
    let stream = await session.events()
    let eventLog = SessionEventLog()
    let collector = Task {
        for await event in stream {
            await eventLog.append(event)
        }
    }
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

    var keyParts: [(UInt8, UInt8, Data)] = [
        (0x07, 0x00, identityPeer?.modulus ?? sessionTestModulus),
        (0x07, 0x03, identityPeer?.exponent ?? sessionTestExponent),
    ]
    if exponentFirst { keyParts.reverse() }
    for part in keyParts {
        await transport.deliver(incomingPacket([part]))
    }
    let response = await permitTLV(type: 0x08, subtype: 0x00, transport: transport, sentCount: &sentCount)
    let identityKey: Data?
    if let identityPeer {
        let fields = try K1GPacket.parseIncoming(response.data)
        let encrypted = try #require(fields.last)
        let plaintext = try identityPeer.decrypt(encrypted.value)
        identityKey = Data(plaintext.suffix(32))
    } else {
        identityKey = nil
    }
    await transport.deliver(incomingPacket([(0x07, 0x01, Data([0x01]))]))

    let nav = K1GScripts.enterNavMode()
    try await permitScriptAllowingInterleaving(
        nav,
        transport: transport,
        clock: clock,
        sentCount: &sentCount
    )
    if guidanceFeed != nil {
        await permitTLV(type: 0x05, subtype: 0x01, transport: transport, sentCount: &sentCount)
        await permitTLV(type: 0x05, subtype: 0x02, transport: transport, sentCount: &sentCount)
    }
    try await run.value
    await eventLog.wait(for: .ready(peer: "10.44.0.9"))
    // End every ready harness immediately after a completed heartbeat. This gives
    // projection tests a deterministic four-tick window before the next card cycle.
    while true {
        await clock.waitForSleeper(requested: .milliseconds(250))
        let previous = clock.registrationCount(for: .milliseconds(250))
        clock.advance(by: .milliseconds(250))
        while await transport.pendingPackets().isEmpty,
            clock.registrationCount(for: .milliseconds(250)) == previous
        {
            await Task.yield()
        }
        if !(await transport.pendingPackets().isEmpty) {
            try await permitCommand(
                .heartbeat(),
                transport: transport,
                sentCount: &sentCount
            )
            await clock.waitForRegistration(requested: .milliseconds(250), after: previous)
            break
        }
    }

    return ReadySessionHarness(
        session: session,
        transport: transport,
        clock: clock,
        events: eventLog,
        collector: collector,
        identityKey: identityKey,
        sentCount: sentCount
    )
}
