import Foundation

private actor K1GControlReceipt {
    private var result: Result<Void, K1GSessionError>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func wait() async throws {
        if let result {
            return try result.get()
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let result {
                    continuation.resume(with: result.mapError { $0 as Error })
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    func succeed() {
        resolve(.success(()))
    }

    func fail(_ error: K1GSessionError) {
        resolve(.failure(error))
    }

    private func cancel(id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func resolve(_ result: Result<Void, K1GSessionError>) {
        guard self.result == nil else { return }
        self.result = result
        let current = waiters.values
        waiters.removeAll(keepingCapacity: false)
        for waiter in current {
            waiter.resume(with: result.mapError { $0 as Error })
        }
    }
}

typealias K1GRTPFactory = @Sendable (DashLink, String) async throws -> RTPStream

actor K1GSession: DashSessionService {
    private static let hostname = "Snatch"
    private static let authTimeout = Duration.seconds(15)
    private static let authNagInterval = Duration.seconds(2)
    private static let tickInterval = Duration.milliseconds(250)
    private static let heartbeatInterval = Duration.seconds(1)
    private static let timeSyncInterval = Duration.seconds(30)
    private static let watchdogInterval = Duration.seconds(1)
    private static let watchdogTimeout = Duration.seconds(10)
    private static let artworkGap = Duration.milliseconds(10)
    private static let farewellTimeout = Duration.seconds(1)
    private static let maximumAuthRejects = 5

    private enum RequestValidity: Sendable {
        case always
        case projectionStart(UUID)
        case guidance(DashCodecGeneration, owner: UUID? = nil)
        case media(epoch: UInt64, artwork: UInt64?, playback: UInt64?)
    }

    private struct WriterRequest: Sendable {
        let command: K1GCommand
        let receipt: K1GControlReceipt?
        let validity: RequestValidity
        let authResponse: K1GAuthKeyResponse?
    }

    private struct PendingArtwork: Sendable {
        let frames: [K1GCommand]
        let epoch: UInt64
        let revision: UInt64
        var index: Int
    }

    private struct DeferredPlayback: Sendable {
        let command: K1GCommand
        let epoch: UInt64
        let revision: UInt64
    }
    private struct ProjectionStartOperation {
        let id: UUID
        let task: Task<Void, any Error>
    }

    private struct ProjectionStartSend {
        let operationID: UUID
        let task: Task<DashDatagramSendResult, any Error>
    }

    private struct ProjectionStopOperation {
        let id: UUID
        let task: Task<Void, Never>
        let completion: K1GControlReceipt
    }

    private let ssid: String
    private let transport: any K1GTransport
    private let link: DashLink
    private let timing: DashTiming
    private let rtpFactory: K1GRTPFactory

    private let eventStream: AsyncStream<K1GSessionEvent>
    private let eventContinuation: AsyncStream<K1GSessionEvent>.Continuation
    private let stateStream: AsyncStream<K1GSessionState>
    private let stateContinuation: AsyncStream<K1GSessionState>.Continuation

    private var state: K1GSessionState = .initialized
    private var initialBurstCompleted = false
    private var hasRun = false
    private var acceptingCommands = true
    private var closeOperation: Task<Void, Never>?
    private var failure: K1GSessionError?

    private var writerTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var periodicTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var authNagTask: Task<Void, Never>?

    private var writerQueue: [WriterRequest] = []
    private var writerHead = 0
    private var writerWaiter: CheckedContinuation<Void, Never>?
    private var writerStopped = false

    private var auth: K1GAuth
    private var authenticated = false
    private var authWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var authRejectCount = 0
    private var peer: String?
    private var lastReceiveAt: Duration?

    private var guidance: K1GGuidanceFeed?
    private var displayedOwner: UUID?
    private var clearPolicy: K1GClearPolicy
    private var clearPermission: DashCodecGeneration?
    private var media: K1GMediaSnapshot?
    private var call: K1GCallSnapshot?
    private var sentCaller: String?

    private var mediaEpoch: UInt64 = 0
    private var artworkRevision: UInt64 = 0
    private var playbackRevision: UInt64 = 0
    private var pendingArtwork: PendingArtwork?
    private var deferredPlayback: DeferredPlayback?
    private var lastArtworkCompletion: Duration?
    private var activeMediaSend: Task<DashDatagramSendResult, Error>?
    private var activeMediaSendID: UUID?
    private var activeProjectionStartSend: ProjectionStartSend?

    private var rtpStream: RTPStream?
    private var failedRTPStream: RTPStream?
    private var rtpFailureTask: Task<Void, Never>?
    private var projectionStartOperation: ProjectionStartOperation?
    private var projectionStopOperation: ProjectionStopOperation?
    private var projectionStopSent = false
    private var projectionOffSent = false

    #if DEBUG && os(iOS)
        private struct AcceptanceArtwork {
            let ticket: UUID
            let revision: UInt64
            let marker: AcceptanceArtworkMarker
            var sentFrames = 0
            var markerSent = false
        }

        private var acceptanceWire: AcceptanceWireAudit?
        private var acceptanceArtwork: AcceptanceArtwork?

        func setAcceptanceObserver(_ observer: AcceptanceWireAudit.Observer?, audit: AcceptanceWireAudit) {
            guard state != .closed else { return }
            acceptanceArtwork = nil
            audit.setObserver(observer)
            acceptanceWire = observer == nil ? nil : audit
        }
    #endif

    init(
        ssid: String,
        transport: any K1GTransport,
        link: DashLink,
        timing: DashTiming = .continuous,
        clearPolicy: K1GClearPolicy = .init(),
        rtpFactory: @escaping K1GRTPFactory = { link, peer in
            let socket = try await UDPDatagramSocket.open(interfaceIndex: link.interfaceIndex)
            return RTPStream(
                send: { data, generation in
                    try await socket.send(data, host: peer, port: 5000, codecGeneration: generation)
                },
                closeTransport: {
                    await socket.close()
                }
            )
        }
    ) {
        self.ssid = ssid
        self.transport = transport
        self.link = link
        self.timing = timing
        self.clearPolicy = clearPolicy.forNewSession()
        self.rtpFactory = rtpFactory
        auth = K1GAuth(ssid: ssid)

        let events = AsyncStream<K1GSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        eventStream = events.stream
        eventContinuation = events.continuation
        let states = AsyncStream<K1GSessionState>.makeStream(bufferingPolicy: .unbounded)
        stateStream = states.stream
        stateContinuation = states.continuation
        stateContinuation.yield(.initialized)
    }

    func events() async -> AsyncStream<K1GSessionEvent> {
        eventStream
    }

    func states() async -> AsyncStream<K1GSessionState> {
        stateStream
    }

    func terminalFailureReason() -> String? { failure?.localizedDescription }

    func run() async throws {
        guard !hasRun else { throw K1GSessionError.alreadyRun }
        guard acceptingCommands else { throw K1GSessionError.closed }
        hasRun = true
        setState(.handshaking)
        #if DEBUG && os(iOS)
            let audit = acceptanceWire
            let ticket = audit?.ticket()
            if let ticket { audit?.emit(.handshaking, ticket: ticket) }
        #endif
        lastReceiveAt = timing.now()

        startWriter()
        startReceiver()
        startPeriodicLoop()

        do {
            try await sendScript(
                K1GScripts.initialBurst(hostname: Self.hostname, time: currentClockTime())
            )
            initialBurstCompleted = true
            guard acceptingCommands else { throw K1GSessionError.closed }

            startAuthNagger()
            try await waitForAuthentication(until: timing.now() + Self.authTimeout)
            authNagTask?.cancel()
            authNagTask = nil

            guard let peer else {
                throw K1GSessionError.protocolFailure("Authentication completed without a peer address.")
            }
            try await sendScript(K1GScripts.enterNavMode())
            try await sendGuidance(projectionOn: false)
            guard acceptingCommands else { throw K1GSessionError.closed }

            setState(.ready(peer: peer))
            #if DEBUG && os(iOS)
                if let ticket { audit?.emit(.navEntryCompleted, ticket: ticket) }
            #endif
            eventContinuation.yield(.ready(peer: peer))
        } catch is CancellationError {
            await close(farewell: false)
            throw CancellationError()
        } catch let error as K1GSessionError {
            if acceptingCommands {
                recordFailure(error)
            }
            await close(farewell: false)
            throw error
        } catch {
            let wrapped = K1GSessionError.protocolFailure(String(describing: error))
            if acceptingCommands {
                recordFailure(wrapped)
            }
            await close(farewell: false)
            throw wrapped
        }
    }

    func startProjection() async throws {
        if let stopping = projectionStopOperation {
            await stopping.task.value
            if projectionStopOperation?.id == stopping.id {
                projectionStopOperation = nil
            }
        }
        if let starting = projectionStartOperation {
            try await starting.task.value
            return
        }
        guard case .ready(let peer) = state, acceptingCommands, rtpStream == nil else {
            throw K1GSessionError.projectionNotReady
        }

        let id = UUID()
        projectionStopSent = false
        projectionOffSent = false
        let task = Task { try await self.performStartProjection(peer: peer, operationID: id) }
        projectionStartOperation = ProjectionStartOperation(id: id, task: task)
        do {
            try await task.value
            if projectionStartOperation?.id == id {
                projectionStartOperation = nil
            }
        } catch {
            if projectionStartOperation?.id == id {
                projectionStartOperation = nil
            }
            throw error
        }
    }

    private func performStartProjection(peer: String, operationID: UUID) async throws {
        let stream: RTPStream
        do {
            stream = try await rtpFactory(link, peer)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw K1GSessionError.transport(String(describing: error))
        }
        guard projectionStartOperation?.id == operationID,
            case .ready(let currentPeer) = state,
            currentPeer == peer,
            acceptingCommands
        else {
            await stream.close()
            throw K1GSessionError.closed
        }

        let watcher = Task {
            for await failure in stream.failures {
                self.handleRTPFailure(failure, stream: stream)
                break
            }
        }
        rtpStream = stream
        rtpFailureTask = watcher

        do {
            try await sendControl(.projectionOn, validity: .projectionStart(operationID))
        } catch {
            if rtpStream === stream {
                rtpStream = nil
                rtpFailureTask = nil
            }
            watcher.cancel()
            await stream.close()
            await watcher.value
            throw error
        }
        guard projectionStartOperation?.id == operationID,
            case .ready(let currentPeer) = state,
            currentPeer == peer,
            acceptingCommands,
            rtpStream === stream
        else {
            if rtpStream === stream {
                rtpStream = nil
                rtpFailureTask = nil
            }
            watcher.cancel()
            await stream.close()
            await watcher.value
            throw K1GSessionError.closed
        }

        replayMediaSnapshot()
        setState(.projecting(peer: peer))
        #if DEBUG && os(iOS)
            acceptanceWire?.projection(active: true)
        #endif
        eventContinuation.yield(.projectionStarted(peer: peer))
    }

    func stopProjection() async {
        if let stopping = projectionStopOperation {
            await stopping.task.value
            return
        }

        if let starting = projectionStartOperation {
            projectionStartOperation = nil
            starting.task.cancel()
            if activeProjectionStartSend?.operationID == starting.id {
                activeProjectionStartSend?.task.cancel()
            }
        }

        let peer: String
        switch state {
        case .projecting(let currentPeer):
            peer = currentPeer
        case .ready(let currentPeer) where rtpStream != nil:
            peer = currentPeer
        default:
            return
        }
        setState(.stoppingProjection(peer: peer))
        let operation = beginProjectionStop(peer: peer, publishStopped: true, terminateControl: true)
        await operation.task.value
        if projectionStopOperation?.id == operation.id {
            projectionStopOperation = nil
        }
    }

    private func beginProjectionStop(
        peer: String?,
        publishStopped: Bool,
        terminateControl: Bool
    ) -> ProjectionStopOperation {
        if let projectionStopOperation {
            return projectionStopOperation
        }
        let id = UUID()
        let completion = K1GControlReceipt()
        let task = Task {
            await self.performProjectionStop(
                peer: peer,
                publishStopped: publishStopped,
                terminateControl: terminateControl
            )
            await completion.succeed()
        }
        let operation = ProjectionStopOperation(id: id, task: task, completion: completion)
        projectionStopOperation = operation
        return operation
    }

    private func performProjectionStop(
        peer: String?,
        publishStopped: Bool,
        terminateControl: Bool
    ) async {
        let mediaSend = activeMediaSend
        #if DEBUG && os(iOS)
            finishAcceptanceArtwork(completed: false)
        #endif
        mediaEpoch &+= 1
        artworkRevision &+= 1
        playbackRevision &+= 1
        pendingArtwork = nil
        deferredPlayback = nil
        mediaSend?.cancel()
        _ = await mediaSend?.result

        let stream = rtpStream ?? failedRTPStream
        let watcher = rtpFailureTask
        rtpStream = nil
        failedRTPStream = nil
        rtpFailureTask = nil
        watcher?.cancel()
        await stream?.close()
        await watcher?.value

        if terminateControl {
            do {
                try await sendProjectionTermination(allowClosing: true)
            } catch {
                if acceptingCommands {
                    if let sessionError = error as? K1GSessionError {
                        recordFailure(sessionError)
                    } else {
                        recordFailure(.transport(String(describing: error)))
                    }
                }
                return
            }
        }
        guard publishStopped, acceptingCommands, let peer else { return }
        setState(.ready(peer: peer))
        #if DEBUG && os(iOS)
            acceptanceWire?.projection(active: false)
        #endif
        eventContinuation.yield(.projectionStopped)
    }

    func setGuidanceFeed(_ feed: K1GGuidanceFeed?) { guidance = feed }

    func updateMedia(_ snapshot: K1GMediaSnapshot?, requireProjection: Bool = false) async {
        if requireProjection {
            guard case .projecting = state, acceptingCommands else { return }
        }
        let activeSend = activeMediaSend
        activeSend?.cancel()
        #if DEBUG && os(iOS)
            finishAcceptanceArtwork(completed: false)
        #endif
        media = snapshot
        artworkRevision &+= 1
        playbackRevision &+= 1
        if snapshot == nil {
            mediaEpoch &+= 1
        }
        let acceptedEpoch = mediaEpoch
        let acceptedArtworkRevision = artworkRevision
        let acceptedPlaybackRevision = playbackRevision
        #if DEBUG && os(iOS)
            if case .projecting = state, acceptingCommands {
                requestAcceptanceArtwork(snapshot)
            }
        #endif
        pendingArtwork = nil
        deferredPlayback = nil
        _ = await activeSend?.result

        guard mediaEpoch == acceptedEpoch,
            artworkRevision == acceptedArtworkRevision,
            playbackRevision == acceptedPlaybackRevision,
            case .projecting = state,
            acceptingCommands
        else { return }
        enqueueMediaSnapshot(snapshot, replay: false)
    }

    func updateCall(_ snapshot: K1GCallSnapshot?) async {
        call = snapshot
    }

    func updateCodecConfiguration(_ annexB: Data) async -> Bool {
        guard case .projecting = state, let rtpStream else { return false }
        await rtpStream.updateCodecConfiguration(annexB)
        return true
    }

    func enqueue(_ accessUnit: EncodedAccessUnit) async -> K1GProjectionEnqueueResult {
        switch state {
        case .initialized, .handshaking:
            return .notReady
        case .ready, .stoppingProjection:
            return .notProjecting
        case .projecting:
            guard let rtpStream else { return .notProjecting }
            switch await rtpStream.enqueue(accessUnit) {
            case .accepted: return .accepted
            case .queueFull: return .queueFull
            case .closed:
                // The producer can see the closed RTP queue before its watcher sees the failure.
                if let failure = await rtpStream.terminalFailure {
                    handleRTPFailure(failure, stream: rtpStream)
                }
                return .closed
            }
        case .closing, .closed, .failed:
            return .closed
        }
    }

    private func handleRTPFailure(_ failure: RTPStreamFailure, stream: RTPStream) {
        guard rtpStream === stream else { return }
        rtpStream = nil
        failedRTPStream = stream
        #if DEBUG && os(iOS)
            acceptanceWire?.projection(active: false)
        #endif
        eventContinuation.yield(.projectionStopped)
        let detail: String
        switch failure {
        case .sendFailed(let message):
            detail = "RTP send failed: \(message)"
        }
        recordFailure(.transport(detail))
    }

    func close(farewell: Bool = true) async {
        if let closeOperation {
            await closeOperation.value
            return
        }
        let operation = Task { await self.performClose(farewell: farewell) }
        closeOperation = operation
        await operation.value
    }

    private func performClose(farewell: Bool) async {
        guard state != .closed else { return }
        let previousState = state
        let projectionPeer: String? =
            switch previousState {
            case .ready(let peer), .projecting(let peer), .stoppingProjection(let peer): peer
            default: nil
            }
        let projectionWasActive = {
            switch previousState {
            case .projecting, .stoppingProjection:
                return true
            default:
                return rtpStream != nil
            }
        }()

        acceptingCommands = false
        if case .failed = state {
            // Keep terminal failure visible until resources have actually closed.
        } else {
            setState(.closing)
        }

        authNagTask?.cancel()
        periodicTask?.cancel()
        watchdogTask?.cancel()
        receiveTask?.cancel()
        failAuthWaiters(K1GSessionError.closed)
        failQueuedWriterRequests(.closed)

        if let starting = projectionStartOperation {
            starting.task.cancel()
            if activeProjectionStartSend?.operationID == starting.id {
                activeProjectionStartSend?.task.cancel()
            }
            _ = await starting.task.result
            if projectionStartOperation?.id == starting.id {
                projectionStartOperation = nil
            }
        }

        let shouldTerminate = farewell && failure == nil && writerTask != nil
        let stopping = beginProjectionStop(
            peer: projectionPeer,
            publishStopped: false,
            terminateControl: shouldTerminate
        )
        await waitForProjectionStopWithinLimit(stopping)

        writerStopped = true
        writerWaiter?.resume()
        writerWaiter = nil
        activeMediaSend?.cancel()
        writerTask?.cancel()
        await transport.close()

        // A timed-out termination is released by writer cancellation and transport close.
        await stopping.task.value
        if projectionStopOperation?.id == stopping.id {
            projectionStopOperation = nil
        }
        if projectionWasActive {
            #if DEBUG && os(iOS)
                acceptanceWire?.projection(active: false)
            #endif
            eventContinuation.yield(.projectionStopped)
        }

        await authNagTask?.value
        await periodicTask?.value
        await watchdogTask?.value
        await receiveTask?.value
        await writerTask?.value

        failQueuedWriterRequests(.closed)
        setState(.closed)
        #if DEBUG && os(iOS)
            acceptanceWire?.setObserver(nil)
            acceptanceWire = nil
        #endif
        eventContinuation.finish()
        stateContinuation.finish()
    }

    private func waitForProjectionStopWithinLimit(_ operation: ProjectionStopOperation) async {
        let timing = timing
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await operation.completion.wait()
            }
            group.addTask {
                try? await timing.sleep(Self.farewellTimeout)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func sendProjectionTermination(allowClosing: Bool = false) async throws {
        if !projectionStopSent {
            try await sendControl(.projectionStop, allowClosing: allowClosing)
            projectionStopSent = true
        }
        if !projectionOffSent {
            try await sendControl(.projectionOff, allowClosing: allowClosing)
            projectionOffSent = true
        }
    }

    private func startWriter() {
        guard writerTask == nil else { return }
        writerTask = Task { await self.writerLoop() }
    }

    private func startReceiver() {
        guard receiveTask == nil else { return }
        receiveTask = Task { await self.receiveLoop() }
    }

    private func startPeriodicLoop() {
        guard periodicTask == nil else { return }
        periodicTask = Task { await self.periodicLoop() }
    }

    private func startWatchdog() {
        guard watchdogTask == nil else { return }
        watchdogTask = Task { await self.watchdogLoop() }
    }

    private func startAuthNagger() {
        guard authNagTask == nil else { return }
        authNagTask = Task { await self.authNagLoop() }
    }

    private func writerLoop() async {
        while !Task.isCancelled, !writerStopped {
            if let request = dequeueWriterRequest() {
                await transmit(request)
                continue
            }
            if var artwork = pendingArtwork {
                guard isCurrentMedia(epoch: artwork.epoch, artwork: artwork.revision, playback: nil) else {
                    #if DEBUG && os(iOS)
                        if acceptanceArtwork?.revision == artwork.revision {
                            finishAcceptanceArtwork(completed: false)
                        }
                    #endif
                    pendingArtwork = nil
                    continue
                }
                if let lastArtworkCompletion {
                    let remaining = lastArtworkCompletion + Self.artworkGap - timing.now()
                    if remaining > .zero {
                        do {
                            try await timing.sleep(remaining)
                        } catch {
                            continue
                        }
                        continue
                    }
                }
                let request = WriterRequest(
                    command: artwork.frames[artwork.index],
                    receipt: nil,
                    validity: .media(epoch: artwork.epoch, artwork: artwork.revision, playback: nil),
                    authResponse: nil
                )
                await transmit(request)
                guard isCurrentMedia(epoch: artwork.epoch, artwork: artwork.revision, playback: nil),
                    pendingArtwork?.revision == artwork.revision
                else {
                    continue
                }
                lastArtworkCompletion = timing.now()
                artwork.index += 1
                #if DEBUG && os(iOS)
                    if let observed = acceptanceArtwork,
                        observed.revision == artwork.revision,
                        artwork.index == artwork.frames.count
                    {
                        finishAcceptanceArtwork(
                            completed: observed.markerSent && observed.sentFrames == artwork.frames.count
                        )
                    }
                #endif
                pendingArtwork = artwork.index == artwork.frames.count ? nil : artwork
                continue
            }
            if let playback = deferredPlayback {
                if isCurrentMedia(epoch: playback.epoch, artwork: nil, playback: playback.revision) {
                    deferredPlayback = nil
                    let request = WriterRequest(
                        command: playback.command,
                        receipt: nil,
                        validity: .media(epoch: playback.epoch, artwork: nil, playback: playback.revision),
                        authResponse: nil
                    )
                    await transmit(request)
                } else {
                    deferredPlayback = nil
                }
                continue
            }
            await waitForWriterWork()
        }
    }

    private func transmit(_ request: WriterRequest) async {
        guard isCurrent(request.validity) else {
            await completeSkipped(request)
            return
        }
        do {
            let packet = try K1GCodec.encode(request.command)
            guard isCurrent(request.validity) else {
                await completeSkipped(request)
                return
            }
            #if DEBUG && os(iOS)
                let isHeartbeat: Bool
                if case .heartbeat = request.command {
                    isHeartbeat = true
                } else {
                    isHeartbeat = false
                }
            #else
                let isHeartbeat = false
            #endif
            let result = try await sendPacket(packet, validity: request.validity, isHeartbeat: isHeartbeat)
            guard result == .sent else {
                await completeSkipped(request)
                return
            }
            #if DEBUG && os(iOS)
                if acceptanceArtwork != nil {
                    recordAcceptanceArtworkSend(request)
                }
            #endif
            switch request.command {
            case .routeCard:
                if case .guidance(_, let owner) = request.validity { displayedOwner = owner }
            case .emptyGuidanceTitle:
                displayedOwner = nil
            default: break
            }
            if let response = request.authResponse {
                try? auth.markKeySent(response)
            }
            await request.receipt?.succeed()
        } catch is CancellationError {
            if !isCurrent(request.validity) {
                await completeSkipped(request)
            } else {
                await request.receipt?.fail(.closed)
            }
        } catch {
            guard acceptingCommands else {
                await request.receipt?.fail(.closed)
                return
            }
            let wrapped = K1GSessionError.transport(String(describing: error))
            await request.receipt?.fail(wrapped)
            recordFailure(wrapped)
        }
    }

    private func completeSkipped(_ request: WriterRequest) async {
        if acceptingCommands {
            switch request.validity {
            case .media, .guidance:
                await request.receipt?.succeed()
                return
            default: break
            }
        }
        await request.receipt?.fail(.closed)
    }

    private func sendDatagram(
        _ packet: Data, isHeartbeat: Bool, guidanceLifetime: DashCodecGeneration? = nil
    ) async throws -> DashDatagramSendResult {
        #if DEBUG && os(iOS)
            let audit = acceptanceWire
            let ticket = audit?.ticket()
        #endif
        let result = try await transport.send(packet, guidanceLifetime: guidanceLifetime)
        #if DEBUG && os(iOS)
            if result == .sent, let ticket {
                audit?.count(isHeartbeat ? .heartbeatTX : .controlTX, ticket: ticket)
            }
        #endif
        return result
    }

    private func sendPacket(
        _ packet: Data, validity: RequestValidity, isHeartbeat: Bool
    ) async throws -> DashDatagramSendResult {
        switch validity {
        case .always:
            return try await sendDatagram(packet, isHeartbeat: isHeartbeat)
        case .guidance(let lifetime, _):
            return try await sendDatagram(packet, isHeartbeat: isHeartbeat, guidanceLifetime: lifetime)
        case .projectionStart(let operationID):
            let operation = Task {
                try await self.sendDatagram(packet, isHeartbeat: isHeartbeat)
            }
            activeProjectionStartSend = ProjectionStartSend(
                operationID: operationID,
                task: operation
            )
            let result: DashDatagramSendResult
            do {
                result = try await operation.value
            } catch {
                if activeProjectionStartSend?.operationID == operationID {
                    activeProjectionStartSend = nil
                }
                if operation.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
            if activeProjectionStartSend?.operationID == operationID {
                activeProjectionStartSend = nil
            }
            guard !operation.isCancelled, isCurrent(validity) else {
                throw CancellationError()
            }
            return result
        case .media:
            let id = UUID()
            let operation = Task {
                try await self.sendDatagram(packet, isHeartbeat: isHeartbeat)
            }
            activeMediaSend = operation
            activeMediaSendID = id
            let result: DashDatagramSendResult
            do {
                result = try await operation.value
            } catch {
                let wasInvalidated = operation.isCancelled
                if activeMediaSendID == id {
                    activeMediaSend = nil
                    activeMediaSendID = nil
                }
                if wasInvalidated {
                    throw CancellationError()
                }
                throw error
            }
            if activeMediaSendID == id {
                activeMediaSend = nil
                activeMediaSendID = nil
            }
            return result
        }
    }

    private func sendControl(
        _ command: K1GCommand,
        validity: RequestValidity = .always,
        authResponse: K1GAuthKeyResponse? = nil,
        allowClosing: Bool = false
    ) async throws {
        guard (!writerStopped && acceptingCommands) || allowClosing else {
            throw K1GSessionError.closed
        }
        let receipt = K1GControlReceipt()
        writerQueue.append(
            WriterRequest(
                command: command,
                receipt: receipt,
                validity: validity,
                authResponse: authResponse
            )
        )
        writerWaiter?.resume()
        writerWaiter = nil
        try await receipt.wait()
    }

    private func enqueueWithoutWaiting(
        _ command: K1GCommand,
        validity: RequestValidity = .always
    ) {
        guard !writerStopped, acceptingCommands else { return }
        writerQueue.append(
            WriterRequest(
                command: command,
                receipt: nil,
                validity: validity,
                authResponse: nil
            )
        )
        writerWaiter?.resume()
        writerWaiter = nil
    }

    private func dequeueWriterRequest() -> WriterRequest? {
        guard writerHead < writerQueue.count else {
            if writerHead > 0 {
                writerQueue.removeAll(keepingCapacity: true)
                writerHead = 0
            }
            return nil
        }
        let request = writerQueue[writerHead]
        writerHead += 1
        if writerHead >= 64, writerHead * 2 >= writerQueue.count {
            writerQueue.removeFirst(writerHead)
            writerHead = 0
        }
        return request
    }

    private func waitForWriterWork() async {
        guard !writerStopped,
            writerHead >= writerQueue.count,
            pendingArtwork == nil,
            deferredPlayback == nil
        else { return }
        await withCheckedContinuation { continuation in
            if writerStopped || writerHead < writerQueue.count || pendingArtwork != nil || deferredPlayback != nil {
                continuation.resume()
            } else {
                writerWaiter = continuation
            }
        }
    }

    private func failQueuedWriterRequests(_ error: K1GSessionError) {
        while let request = dequeueWriterRequest() {
            if let receipt = request.receipt {
                Task { await receipt.fail(error) }
            }
        }
        #if DEBUG && os(iOS)
            finishAcceptanceArtwork(completed: false)
        #endif
        pendingArtwork = nil
        deferredPlayback = nil
    }

    private func isCurrent(_ validity: RequestValidity) -> Bool {
        switch validity {
        case .always:
            return !writerStopped
        case .projectionStart(let operationID):
            return !writerStopped && projectionStartOperation?.id == operationID
        case .guidance(let lifetime, _):
            return acceptingCommands && lifetime.isValid
        case .media(let epoch, let artwork, let playback):
            return isCurrentMedia(epoch: epoch, artwork: artwork, playback: playback)
        }
    }

    private func isCurrentMedia(epoch: UInt64, artwork: UInt64?, playback: UInt64?) -> Bool {
        guard acceptingCommands, mediaEpoch == epoch else { return false }
        if let artwork, artworkRevision != artwork { return false }
        if let playback, playbackRevision != playback { return false }
        return true
    }

    private func sendScript(_ steps: [K1GScriptStep]) async throws {
        for (index, step) in steps.enumerated() {
            try await sendControl(step.command)
            if index != steps.indices.last, step.pauseAfter > .zero {
                try await timing.sleep(step.pauseAfter)
            }
        }
    }

    private func periodicLoop() async {
        var nextTick = timing.now() + Self.tickInterval
        var nextHeartbeat = timing.now() + Self.heartbeatInterval
        var nextTimeSync = timing.now() + Self.timeSyncInterval

        while !Task.isCancelled, acceptingCommands {
            do {
                let wait = nextTick - timing.now()
                if wait > .zero {
                    try await timing.sleep(wait)
                }
                try Task.checkCancellation()
                let now = timing.now()
                if initialBurstCompleted {
                    if case .projecting = state {
                        try await sendControl(.projectionFrame)
                    }
                    if now >= nextHeartbeat {
                        if case .projecting = state {
                            try await sendPeriodicCards()
                        }
                        try await sendControl(.heartbeat())
                        nextHeartbeat = timing.now() + Self.heartbeatInterval
                    }
                    if now >= nextTimeSync {
                        try await sendControl(currentTimeCommand())
                        nextTimeSync = timing.now() + Self.timeSyncInterval
                    }
                }
                let completed = timing.now()
                nextTick = completed >= nextTick ? completed + Self.tickInterval : nextTick + Self.tickInterval
            } catch is CancellationError {
                return
            } catch let error as K1GSessionError {
                guard acceptingCommands else { return }
                recordFailure(error)
                return
            } catch {
                guard acceptingCommands else { return }
                recordFailure(.transport(String(describing: error)))
                return
            }
        }
    }

    private func sendGuidance(projectionOn: Bool) async throws {
        if let snapshot = guidance?.snapshot(at: timing.date()) {
            let validity = RequestValidity.guidance(snapshot.lifetime, owner: snapshot.bindingOwner)
            if isCurrent(validity) {
                try await sendControl(
                    .routeCard(routeCard(from: snapshot, projectionOn: projectionOn)), validity: validity)
                if isCurrent(validity) {
                    try await sendControl(
                        .activeNav(activeNav(from: snapshot.navigation, projectionOn: projectionOn)), validity: validity
                    )
                    if isCurrent(validity) { return }
                }
            }
        }
        try await sendGuidanceClearIfNeeded()
    }

    private func sendGuidanceClearIfNeeded() async throws {
        guard let owner = displayedOwner, acceptingCommands,
            let lifetime = guidance?.clearLifetime(for: owner, permission: clearPermission)
        else { return }
        try await sendControl(.emptyGuidanceTitle, validity: .guidance(lifetime, owner: owner))
    }

    private func sendPeriodicCards() async throws {
        try await sendGuidance(projectionOn: true)
        if let call {
            try await sendControl(.callNotify(call.callerName))
            sentCaller = call.callerName
        } else if sentCaller != nil {
            try await sendControl(.callClear)
            sentCaller = nil
        }
        if let media {
            try await sendControl(
                .nowPlaying(title: media.title, album: media.album, artist: media.artist),
                validity: .media(epoch: mediaEpoch, artwork: artworkRevision, playback: nil)
            )
        }
    }

    #if DEBUG && os(iOS)
        private func requestAcceptanceArtwork(_ snapshot: K1GMediaSnapshot?) {
            guard let audit = acceptanceWire, let ticket = audit.ticket() else { return }
            let marker: AcceptanceArtworkMarker
            if let snapshot {
                guard snapshot.artworkJPEG != nil else { return }
                switch snapshot.title {
                case "Обложка A": marker = .a
                case "Обложка B": marker = .b
                default: marker = .other
                }
            } else {
                marker = .clear
            }
            acceptanceArtwork = AcceptanceArtwork(ticket: ticket, revision: artworkRevision, marker: marker)
            audit.emit(.artworkRequested(revision: artworkRevision, marker: marker), ticket: ticket)
        }

        private func recordAcceptanceArtworkSend(_ request: WriterRequest) {
            guard case .media(let epoch, let revision?, _) = request.validity,
                acceptanceArtwork?.revision == revision,
                isCurrentMedia(epoch: epoch, artwork: revision, playback: nil)
            else { return }

            switch request.command {
            case .albumArtChunk:
                acceptanceArtwork?.sentFrames += 1
            case .albumArtMarker(true):
                acceptanceArtwork?.markerSent = true
            case .albumArtMarker(false) where acceptanceArtwork?.marker == .clear:
                finishAcceptanceArtwork(completed: true)
            default:
                break
            }
        }

        private func finishAcceptanceArtwork(completed: Bool) {
            guard let artwork = acceptanceArtwork else { return }
            acceptanceArtwork = nil
            let fact: AcceptanceWireFact =
                completed
                ? .artworkCompleted(revision: artwork.revision, marker: artwork.marker)
                : .artworkCancelled(revision: artwork.revision, marker: artwork.marker)
            acceptanceWire?.emit(fact, ticket: artwork.ticket)
        }
    #endif

    private func replayMediaSnapshot() {
        guard let media else { return }
        #if DEBUG && os(iOS)
            requestAcceptanceArtwork(media)
        #endif
        enqueueMediaSnapshot(media, replay: true)
    }

    private func enqueueMediaSnapshot(_ snapshot: K1GMediaSnapshot?, replay: Bool) {
        let epoch = mediaEpoch
        let artRevision = artworkRevision
        let playRevision = playbackRevision
        let general = RequestValidity.media(epoch: epoch, artwork: artRevision, playback: nil)

        guard let snapshot else {
            enqueueWithoutWaiting(.mediaActive(false), validity: general)
            enqueueWithoutWaiting(.albumArtMarker(false), validity: general)
            return
        }

        enqueueWithoutWaiting(.mediaActive(true), validity: general)
        enqueueWithoutWaiting(
            .nowPlaying(title: snapshot.title, album: snapshot.album, artist: snapshot.artist),
            validity: general
        )

        if let jpeg = snapshot.artworkJPEG,
            let frames = try? K1GAlbumArt.frames(for: jpeg),
            !frames.isEmpty
        {
            enqueueWithoutWaiting(.albumArtMarker(true), validity: general)
            pendingArtwork = PendingArtwork(
                frames: frames,
                epoch: epoch,
                revision: artRevision,
                index: 0
            )
        } else {
            #if DEBUG && os(iOS)
                finishAcceptanceArtwork(completed: false)
            #endif
            enqueueWithoutWaiting(.albumArtMarker(false), validity: general)
            pendingArtwork = nil
        }

        let playback: K1GCommand?
        switch snapshot.playback {
        case .unknown: playback = nil
        case .paused: playback = .mediaPlayback(false)
        case .playing: playback = .mediaPlayback(true)
        }
        if let playback {
            if replay, pendingArtwork != nil {
                deferredPlayback = DeferredPlayback(
                    command: playback,
                    epoch: epoch,
                    revision: playRevision
                )
            } else {
                enqueueWithoutWaiting(
                    playback,
                    validity: .media(epoch: epoch, artwork: nil, playback: playRevision)
                )
            }
        }
        writerWaiter?.resume()
        writerWaiter = nil
    }

    private func routeCard(from snapshot: K1GGuidanceSnapshot, projectionOn: Bool) -> K1GRouteCard {
        let navigation = snapshot.navigation
        return K1GRouteCard(
            title: snapshot.title,
            projectionOn: projectionOn,
            maneuver: navigation.maneuver,
            primaryUnit: navigation.primaryUnit,
            totalDistance: navigation.totalDistance,
            totalUnit: navigation.totalUnit,
            etaHHMM: snapshot.etaHHMM
        )
    }

    private func activeNav(from snapshot: K1GNavigationSnapshot, projectionOn: Bool) -> K1GActiveNav {
        K1GActiveNav(
            maneuver: snapshot.maneuver,
            primaryDistance: snapshot.primaryDistance,
            primaryUnit: snapshot.primaryUnit,
            totalDistance: snapshot.totalDistance,
            totalUnit: snapshot.totalUnit,
            projectionOn: projectionOn
        )
    }

    private func authNagLoop() async {
        while !Task.isCancelled, acceptingCommands, !authenticated {
            if auth.hasReceivedKeyPart { return }
            do {
                try await timing.sleep(Self.authNagInterval)
                try Task.checkCancellation()
                guard !auth.hasReceivedKeyPart, !authenticated, acceptingCommands else { return }
                try await sendControl(.authRequest)
            } catch {
                return
            }
        }
    }

    private func waitForAuthentication(until deadline: Duration) async throws {
        if authenticated { return }
        let wait = deadline - timing.now()
        guard wait > .zero else { throw K1GSessionError.authenticationTimedOut }
        let timing = timing
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await self.waitForAuthenticationSignal()
                return true
            }
            group.addTask {
                try await timing.sleep(wait)
                return false
            }
            guard let accepted = try await group.next() else {
                throw K1GSessionError.authenticationTimedOut
            }
            group.cancelAll()
            if !accepted {
                throw K1GSessionError.authenticationTimedOut
            }
        }
    }

    private func waitForAuthenticationSignal() async throws {
        if authenticated { return }
        if let failure { throw failure }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if authenticated {
                    continuation.resume()
                } else if let failure {
                    continuation.resume(throwing: failure)
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    authWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelAuthWaiter(id: id) }
        }
    }

    private func cancelAuthWaiter(id: UUID) {
        authWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func completeAuthentication() {
        guard !authenticated else { return }
        authenticated = true
        startWatchdog()
        let waiters = authWaiters.values
        authWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func failAuthWaiters(_ error: K1GSessionError) {
        let waiters = authWaiters.values
        authWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }

    private func receiveLoop() async {
        while !Task.isCancelled, acceptingCommands {
            do {
                let datagram = try await transport.receive()
                try Task.checkCancellation()
                guard link.contains(address: datagram.host) else { continue }
                let messages: [K1GMessage]
                do {
                    messages = try K1GCodec.decodeIncoming(datagram.data)
                } catch {
                    continue
                }
                lastReceiveAt = timing.now()
                #if DEBUG && os(iOS)
                    if let audit = acceptanceWire, let ticket = audit.ticket() {
                        audit.count(.controlRX, ticket: ticket)
                    }
                #endif
                let authEligibleAttempt = auth.successEligibleAttempt
                for message in messages {
                    try await handle(
                        message,
                        source: datagram.host,
                        authEligibleAttempt: authEligibleAttempt
                    )
                }
            } catch is CancellationError {
                return
            } catch let error as K1GSessionError {
                guard acceptingCommands else { return }
                recordFailure(error)
                return
            } catch {
                guard acceptingCommands else { return }
                recordFailure(.transport(String(describing: error)))
                return
            }
        }
    }

    private func handle(
        _ message: K1GMessage,
        source: String,
        authEligibleAttempt: UInt64?
    ) async throws {
        switch message {
        case .authModulus, .authExponent, .authResult:
            if case .authResult(accepted: true) = message,
                auth.successEligibleAttempt != authEligibleAttempt
            {
                return
            }
            switch try auth.ingest(message) {
            case .sendKey(let response):
                try await sendControl(
                    .authSendKey(response.ciphertext),
                    authResponse: response
                )
            case .confirmed:
                if peer == nil {
                    peer = source
                }
                completeAuthentication()
            case .rejected:
                authRejectCount += 1
                auth.reset()
                clearPolicy = clearPolicy.forNewSession()
                clearPermission?.invalidate()
                clearPermission = nil
                if authRejectCount <= Self.maximumAuthRejects {
                    try await sendControl(.authRequest)
                } else {
                    throw K1GSessionError.authenticationRejected
                }
            case .none:
                break
            }
        case .decoderOpened(let keyFrame):
            try await sendControl(.decoderOpenedAck(keyFrame: keyFrame))
            eventContinuation.yield(.decoderOpened(keyFrame: keyFrame))
        case .button(let code, _):
            #if DEBUG && os(iOS)
                let audit = acceptanceWire
                let ticket = audit?.ticket()
                if let ticket { audit?.emit(.buttonReceived(code: code), ticket: ticket) }
            #endif
            try await sendControl(.buttonAck(code))
            #if DEBUG && os(iOS)
                if let ticket { audit?.emit(.buttonAcknowledged(code: code), ticket: ticket) }
            #endif
            eventContinuation.yield(.button(code))
        case .identity(let sub, let cipher):
            let plaintext = try? auth.decryptIdentity(cipher)
            updateClearPermission(subtype: sub, plaintext: plaintext, source: source)
            eventContinuation.yield(.identity(sub: sub, plaintext: plaintext))
        case .telemetry(let sub, let value):
            eventContinuation.yield(.telemetry(sub: sub, value: value))
        case .unknown:
            break
        }
    }

    private func updateClearPermission(subtype: UInt8, plaintext: Data?, source: String) {
        guard authenticated, auth.confirmed, source == peer else { return }
        clearPolicy.observe(subtype: subtype, value: plaintext)
        if clearPolicy.allowsEmptyTitle {
            if clearPermission == nil { clearPermission = DashCodecGeneration() }
        } else {
            clearPermission?.invalidate()
            clearPermission = nil
        }
    }

    private func watchdogLoop() async {
        while !Task.isCancelled, acceptingCommands, authenticated {
            do {
                try await timing.sleep(Self.watchdogInterval)
                try Task.checkCancellation()
                guard let lastReceiveAt else { continue }
                if timing.now() - lastReceiveAt > Self.watchdogTimeout {
                    recordFailure(.watchdogTimedOut)
                    return
                }
            } catch {
                return
            }
        }
    }

    private func currentClockTime() -> K1GClockTime {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: timing.date())
        return K1GClockTime(
            hour: parts.hour ?? 0,
            minute: parts.minute ?? 0,
            second: parts.second ?? 0
        )
    }

    private func currentTimeCommand() -> K1GCommand {
        let time = currentClockTime()
        return .timeSync(hour: time.hour, minute: time.minute, second: time.second)
    }

    private func setState(_ next: K1GSessionState) {
        guard state != next else { return }
        state = next
        stateContinuation.yield(next)
        eventContinuation.yield(.stateChanged(next))
    }

    private func recordFailure(_ error: K1GSessionError) {
        guard failure == nil else { return }
        failure = error
        #if DEBUG && os(iOS)
            if let audit = acceptanceWire, let ticket = audit.ticket() {
                audit.emit(.sessionFailure(error), ticket: ticket)
            }
        #endif
        acceptingCommands = false
        let reason = error.localizedDescription
        setState(.failed(reason))
        eventContinuation.yield(.failed(reason))
        failAuthWaiters(error)
        activeMediaSend?.cancel()
        writerStopped = true
        failQueuedWriterRequests(error)
        writerWaiter?.resume()
        writerWaiter = nil
        Task { await self.close(farewell: false) }
    }
}
