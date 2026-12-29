import Foundation

struct DashConnectionSnapshot: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        case idle, awaitingForeground, joining, awaitingLink, handshaking, ready, recovering, disconnecting, failed
    }
    var phase: Phase = .idle
    var ssid = ""
    var requestID: UUID?
    var message = "Не подключено"
    var projectionActive = false
    var lastButton: UInt8?
    var videoState: DashVideoState = .stopped
    var videoFailureCount: UInt64 = 0
    var publication: UInt64 = 0
}

/// A session handle keeps lifecycle tests independent from system Wi-Fi and sockets.
struct DashSessionHandle: Sendable {
    enum Signal: Sendable {
        case projection(Bool)
        case button(UInt8)
        case ended(String)
    }
    var run: @Sendable () async throws -> Void
    var close: @Sendable (Bool) async -> Void
    var events: @Sendable () async -> AsyncStream<Signal>
    var setTrafficPaused: @Sendable (Bool) async -> Void
    var updateMedia: @Sendable (K1GMediaSnapshot?) async -> Void
    var setGuidanceFeed: (@Sendable (K1GGuidanceFeed) async -> Void)?
    var video: DashVideoDestination
    var terminalFailure: @Sendable () async -> String? = { nil }
    #if DEBUG && os(iOS)
        var setAcceptanceObserver: (@Sendable ((@Sendable (AcceptanceWireFact) -> Void)?) async -> Void)?
    #endif
}

struct DashConnectionServices: Sendable {
    var join: @Sendable (String, String) async throws -> Void
    var link: @Sendable (String) async throws -> DashLink?
    var open: @Sendable (DashLink) async throws -> DashSessionHandle
}

/// Owns one desired connection. No task is allowed to publish across a generation change.
actor DashConnection {
    private let services: DashConnectionServices
    private let timing: DashTiming
    private var snapshot = DashConnectionSnapshot()
    private var phaseRevision: UInt64 = 0
    private var subscribers: [UUID: AsyncStream<DashConnectionSnapshot>.Continuation] = [:]
    private var generation: UInt64 = 0
    private var episode: UInt64 = 0
    private var desired = false
    private var foreground = true
    private var worker: Task<Void, Never>?
    private var eventWorker: Task<Void, Never>?
    private var deadlineWorker: Task<Void, Never>?
    private var session: DashSessionHandle?
    private var sessionLink: DashLink?
    private var linkInvalidated = false
    private var opening: Task<DashSessionHandle, Error>?
    private var openingID: UUID?
    private var closing: Task<Void, Never>?
    private var sessionID = UUID()
    private var sessionFailure: String?
    private var projectionSince: Duration?
    private var retries = 0
    private var recoveryDeadline: Duration?
    private let encoderFactory: DashVideoEncoderFactory
    private var videoIntentRevision: UInt64 = 0
    private var videoSource: DashFrameSource? {
        didSet { videoIntentRevision &+= 1 }
    }
    private var deferredVideoStart = false
    private var videoPipeline: DashVideoPipeline?
    private var videoRevision: UInt64 = 0
    private var guidance = K1GGuidanceFeed()

    #if DEBUG && os(iOS)
        private var acceptance: AcceptanceRecorder?
        private var acceptanceLive: (renderer: any AcceptanceLiveRendering, softwareEncoder: Bool)?
        private var acceptanceCommand = UUID()
        private var fixture: (id: UUID, task: Task<Void, Never>, destination: DashVideoDestination)?
        private var fixtureClosing: Task<Void, Never>?
        private var acceptanceVideoClosing: Task<Void, Never>?
        private var acceptanceLinkAvailable: Bool?
        private var acceptanceFixtureStarted = false
    #endif

    init(
        services: DashConnectionServices, timing: DashTiming = .continuous,
        encoderFactory: @escaping DashVideoEncoderFactory = { DashVideoEncoder() }
    ) {
        self.services = services
        self.timing = timing
        self.encoderFactory = encoderFactory
    }

    func updates() -> AsyncStream<DashConnectionSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<DashConnectionSnapshot>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = continuation
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }

    func currentSnapshot() -> DashConnectionSnapshot { snapshot }

    func requestsProjection(_ id: UUID) -> Bool { videoSource?.id == id }

    private func publish(_ phase: DashConnectionSnapshot.Phase, _ message: String) {
        if snapshot.phase != phase || snapshot.message != message { phaseRevision &+= 1 }
        snapshot.phase = phase
        snapshot.message = message
        snapshot.publication &+= 1
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }

    func connect(ssid: String, password: String, requestID: UUID = UUID()) {
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            guard !desired else { return }
            snapshot.requestID = nil
            publish(.failed, DashWiFiError.invalidSSID.localizedDescription)
            return
        }
        if desired, snapshot.ssid == ssid { return }
        resetGuidance()
        #if DEBUG && os(iOS)
            acceptance?.record(.connectRequested)
            acceptanceLinkAvailable = nil
            acceptanceLive = nil
        #endif
        generation &+= 1
        let token = generation
        desired = true
        worker?.cancel()
        eventWorker?.cancel()
        deadlineWorker?.cancel()
        enqueueClose(farewell: true)
        clearProjectionIntent()
        snapshot.ssid = ssid
        snapshot.requestID = requestID
        snapshot.projectionActive = false
        snapshot.lastButton = nil
        retries = 0
        linkInvalidated = false
        armDeadline(token: token)
        publish(.awaitingLink, "Ожидание сети дэша")
        worker = Task { await self.work(ssid: ssid, password: password, token: token) }
    }

    /// Attaches an app-owned source to the current connection, not to a visible view.
    func startProjection(source: DashFrameSource) async throws {
        try Task.checkCancellation()
        guard desired, snapshot.phase == .ready, let current = session else {
            throw DashVideoError.destinationUnavailable
        }
        let token = generation
        let owner = sessionID
        videoSource = source
        let intent = videoIntentRevision
        deferredVideoStart = false
        #if DEBUG && os(iOS)
            if let live = acceptanceLive, live.renderer.source.id != source.id {
                acceptanceLive = nil
                acceptanceCommand = UUID()
                retireAcceptanceVideo()
            }
            if let retiring = acceptanceVideoClosing {
                await retiring.value
                if acceptanceVideoClosing == retiring { acceptanceVideoClosing = nil }
                if Task.isCancelled {
                    withdrawProjectionIntent(generation: token, revision: intent)
                    throw CancellationError()
                }
                guard desired, generation == token, sessionID == owner, sessionFailure == nil,
                    snapshot.phase == .ready, videoSource?.id == source.id
                else { throw CancellationError() }
            }
        #endif
        let pipeline: DashVideoPipeline
        if let existing = videoPipeline {
            pipeline = existing
        } else {
            videoRevision &+= 1
            let revision = videoRevision
            let owner = sessionID
            let factory: DashVideoEncoderFactory
            #if DEBUG && os(iOS)
                let live = acceptanceLive.flatMap { $0.renderer.source.id == source.id ? $0 : nil }
                if live?.softwareEncoder == true {
                    factory = { DashVideoEncoder(softwareOnly: true) }
                } else {
                    factory = encoderFactory
                }
            #else
                factory = encoderFactory
            #endif
            pipeline = DashVideoPipeline(
                destination: current.video, timing: timing, encoderFactory: factory,
                stateChanged: { [weak self] state in
                    await self?.videoChanged(state, sessionID: owner, revision: revision)
                }
            )
            videoPipeline = pipeline
            #if DEBUG && os(iOS)
                if let acceptance, let renderer = live?.renderer {
                    await pipeline.setAcceptanceDiagnostics(bind: { renderer.bind(streamID: $0) }) { stream, fact in
                        acceptance.video(fact, session: owner, stream: stream)
                    }
                    guard desired, generation == token, sessionID == owner, videoPipeline === pipeline,
                        videoSource?.id == source.id
                    else { throw CancellationError() }
                }
            #endif
        }
        do {
            // Await directly: caller cancellation reaches the pipeline's preparation handler.
            try await pipeline.start(source: source)
        } catch {
            if Task.isCancelled {
                withdrawProjectionIntent(generation: token, revision: intent)
                throw CancellationError()
            }
            if generation == token, videoSource?.id == source.id, sessionID != owner || sessionFailure != nil {
                throw CancellationError()
            }
            if generation == token, sessionID == owner, videoIntentRevision == intent,
                error is CancellationError
            {
                videoSource = nil
            }
            throw error
        }
        guard desired, generation == token, sessionID == owner,
            videoPipeline === pipeline, videoSource?.id == source.id
        else { throw CancellationError() }
    }

    private func withdrawProjectionIntent(generation token: UInt64, revision: UInt64) {
        if generation == token, videoIntentRevision == revision { videoSource = nil }
    }

    /// Retains a prepared ride source if the same connection is still being recovered.
    /// Returns true if the producer has started, or false if readiness will start it.
    func startRideProjection(source: DashFrameSource, requestID: UUID) async throws -> Bool {
        try Task.checkCancellation()
        guard desired, snapshot.requestID == requestID else { throw CancellationError() }
        if snapshot.phase == .ready {
            try await startProjection(source: source)
            return true
        }
        videoSource = source
        deferredVideoStart = true
        snapshot.videoState = .preparing
        publish(snapshot.phase, snapshot.message)
        return false
    }

    @discardableResult
    private func clearProjectionIntent() -> Bool {
        videoSource = nil
        guard deferredVideoStart else { return false }
        deferredVideoStart = false
        snapshot.videoState = .stopped
        return true
    }

    func stopProjection() async {
        if clearProjectionIntent() { publish(snapshot.phase, snapshot.message) }
        // Recovery can already have detached the pipeline and handed it to session teardown.
        let retiring = closing
        #if DEBUG && os(iOS)
            acceptanceCommand = UUID()
            let hadDiagnosticOwner = acceptanceLive != nil
            acceptanceLive = nil
            acceptance?.record(.stopRequested, session: session == nil ? nil : sessionID)
            retireFixture()
            if hadDiagnosticOwner || acceptance != nil || acceptanceVideoClosing != nil {
                retireAcceptanceVideo()
                await fixtureClosing?.value
                await acceptanceVideoClosing?.value
                await retiring?.value
                return
            }
        #endif
        await videoPipeline?.stop()
        await retiring?.value
    }

    func stopRideProjection(sourceID: UUID) async {
        var ownerID = videoSource?.id
        #if DEBUG && os(iOS)
            if ownerID == nil { ownerID = acceptanceLive?.renderer.source.id }
        #endif
        if ownerID == sourceID {
            await stopProjection()
        } else {
            // The request may already have retired this pipeline. Join it without stopping a new source.
            let retiring = closing
            #if DEBUG && os(iOS)
                let retiringVideo = acceptanceVideoClosing
                await retiringVideo?.value
            #endif
            await retiring?.value
        }
    }

    func setGuidanceSource(
        _ source: @escaping K1GGuidanceSource, owner: UUID, requestID: UUID,
        absence: K1GGuidanceFeed.GuidanceAbsence? = nil
    ) throws {
        try Task.checkCancellation()
        guard desired, snapshot.requestID == requestID else { throw CancellationError() }
        guidance.bind(owner: owner, absence: absence, source: source)
    }

    private func resetGuidance() {
        guidance.reset()
        guidance = K1GGuidanceFeed()
    }

    func clearGuidanceSource(owner: UUID) {
        guidance.clear(owner: owner)
    }

    #if DEBUG && os(iOS)
        func enableClearProbe(owner: UUID) {
            guard !Task.isCancelled else { return }
            guidance.enableClearProbe(owner: owner)
        }
    #endif

    func updateMedia(_ media: K1GMediaSnapshot?) async {
        guard desired, snapshot.phase == .ready, snapshot.projectionActive, let current = session else { return }
        let owner = sessionID
        await current.updateMedia(media)
        guard sessionID == owner else { return }
    }

    private func videoChanged(_ state: DashVideoState, sessionID owner: UUID, revision: UInt64) async {
        guard sessionID == owner, videoRevision == revision, let session else { return }
        if case .failed = state {
            // The producer can see the closed destination before the session event is forwarded.
            let failure = sessionFailure
            let terminal: String? = if let failure { failure } else { await session.terminalFailure() }
            guard sessionID == owner, videoRevision == revision else { return }
            if let message = sessionFailure ?? terminal {
                snapshot.videoState = .stopped
                if sessionFailure == nil {
                    sessionEnded(message, owner: owner)
                } else {
                    publish(snapshot.phase, snapshot.message)
                }
                return
            }
            snapshot.videoFailureCount &+= 1
            videoSource = nil
        }
        snapshot.videoState = state
        publish(snapshot.phase, snapshot.message)
    }
    func disconnect() async {
        #if DEBUG && os(iOS)
            acceptance?.record(.disconnectRequested, session: session == nil ? nil : sessionID)
            acceptanceLive = nil
        #endif
        generation &+= 1
        clearProjectionIntent()
        desired = false
        resetGuidance()
        worker?.cancel()
        worker = nil
        eventWorker?.cancel()
        eventWorker = nil
        deadlineWorker?.cancel()
        deadlineWorker = nil
        recoveryDeadline = nil
        snapshot.projectionActive = false
        snapshot.requestID = nil
        publish(.disconnecting, "Отключение")
        enqueueClose(farewell: true)
        let token = generation
        await closing?.value
        guard token == generation, !desired else { return }
        publish(.idle, "Не подключено. Wi-Fi-конфигурация сохранена.")
    }

    func setForeground(_ value: Bool) async {
        let returning = value && !foreground
        foreground = value
        guard value, desired else { return }
        let token = generation
        if let deadline = recoveryDeadline, timing.now() >= deadline {
            await fail(DashWiFiError.deadlineExceeded.localizedDescription, token: token)
            return
        }
        guard returning, let current = session, let selectedLink = sessionLink else { return }
        let id = sessionID
        #if DEBUG && os(iOS)
            acceptance?.record(.foregroundCheck, session: id)
        #endif
        await current.setTrafficPaused(true)
        guard desired, generation == token, sessionID == id else { return }
        let previousPhase = snapshot.phase
        let previousMessage = snapshot.message
        publish(.recovering, "Проверка Wi-Fi после возвращения")
        let validationRevision = phaseRevision
        do {
            let currentLink = try await services.link(selectedLink.ssid)
            guard desired, generation == token, sessionID == id else { return }
            #if DEBUG && os(iOS)
                acceptance?.record(
                    currentLink == selectedLink ? .foregroundLinkMatched : .linkChanged, session: id)
            #endif
            if currentLink != selectedLink {
                linkInvalidated = true
                eventWorker?.cancel()
                enqueueClose(farewell: false)
                if recoveryDeadline == nil { armDeadline(token: token) }
                publish(.recovering, "Wi-Fi изменился. Ожидание сети дэша")
                return
            }
            if let deadline = recoveryDeadline, timing.now() >= deadline {
                await fail(DashWiFiError.deadlineExceeded.localizedDescription, token: token)
                return
            }
            await videoPipeline?.resume()
            guard desired, generation == token, sessionID == id else { return }
            await current.setTrafficPaused(false)
            guard desired, generation == token, sessionID == id else { return }
            if phaseRevision == validationRevision {
                publish(previousPhase, previousMessage)
                // Validation can restore the same session without going through finishOpening.
                if previousPhase == .ready, deferredVideoStart { await restartVideoIfRequested() }
            }
        } catch {
            guard desired, generation == token, sessionID == id else { return }
            #if DEBUG && os(iOS)
                acceptance?.record(.failure, session: id, details: auditError(error))
            #endif
            await fail(error.localizedDescription, token: token)
        }
    }

    private func valid(_ token: UInt64) -> Bool {
        desired && token == generation && !Task.isCancelled
    }

    private func enqueueClose(farewell: Bool) {
        let old = session
        #if DEBUG && os(iOS)
            retireFixture()
            let oldFixture = fixtureClosing
            let oldVideo = acceptanceVideoClosing
            let audit = acceptance
            let owner = sessionID
            let pendingOwner = openingID
            if old != nil { audit?.record(.sessionClosing, session: owner) }
        #endif
        let pending = opening
        let pipeline = videoPipeline
        guard old != nil || pending != nil || pipeline != nil else { return }
        pipeline?.invalidateSession()
        videoRevision &+= 1
        videoPipeline = nil
        snapshot.videoState = deferredVideoStart ? .preparing : .stopped
        session = nil
        sessionID = UUID()
        opening = nil
        openingID = nil
        let prior = closing
        closing = Task {
            await prior?.value
            // Closing transport and producer together also unblocks a pending projection start.
            await withTaskGroup(of: Void.self) { group in
                if let old { group.addTask { await old.close(farewell) } }
                if let pipeline { group.addTask { await pipeline.stop() } }
            }
            if let pending, case .success(let opened) = await pending.result {
                await opened.close(false)
            }
            #if DEBUG && os(iOS)
                await oldFixture?.value
                await oldVideo?.value
                if old != nil { audit?.record(.sessionClosed, session: owner) }
                if let pendingOwner { audit?.record(.sessionClosed, session: pendingOwner) }
            #endif
        }
    }

    private func armDeadline(token: UInt64) {
        deadlineWorker?.cancel()
        episode &+= 1
        let currentEpisode = episode
        let deadline = timing.now() + .seconds(120)
        recoveryDeadline = deadline
        #if DEBUG && os(iOS)
            acceptance?.record(.deadline, details: .init(counts: ["budgetMs": 120_000]))
        #endif
        deadlineWorker = Task {
            do {
                try await timing.sleep(.seconds(120))
                await expire(token: token, episode: currentEpisode)
            } catch { /* Cancellation invalidates this deadline. */  }
        }
    }

    private func expire(token: UInt64, episode expected: UInt64) async {
        guard desired, token == generation, expected == episode, recoveryDeadline != nil else { return }
        #if DEBUG && os(iOS)
            acceptance?.record(.failure, details: auditError(DashWiFiError.deadlineExceeded))
        #endif
        await fail(DashWiFiError.deadlineExceeded.localizedDescription, token: token)
    }

    private func clearDeadline() {
        episode &+= 1
        deadlineWorker?.cancel()
        deadlineWorker = nil
        recoveryDeadline = nil
    }

    private func fail(_ message: String, token: UInt64) async {
        guard desired, token == generation else { return }
        desired = false
        resetGuidance()
        worker?.cancel()
        eventWorker?.cancel()
        clearDeadline()
        clearProjectionIntent()
        snapshot.projectionActive = false
        enqueueClose(farewell: false)
        if snapshot.phase == .ready { publish(.disconnecting, "Отключение") }
        await closing?.value
        guard generation == token else { return }
        publish(.failed, message)
    }

    private func work(ssid: String, password: String, token: UInt64) async {
        await closing?.value
        var lastJoin: Duration?
        while valid(token) {
            do {
                if let deadline = recoveryDeadline, timing.now() >= deadline {
                    throw DashWiFiError.deadlineExceeded
                }
                if let link = try await findLink(ssid: ssid, password: password, lastJoin: &lastJoin, token: token) {
                    try await openSession(link: link, token: token)
                    try await monitorSession(link: link, token: token)
                }
            } catch {
                guard await recover(from: error, token: token) else { return }
            }
        }
    }

    private func findLink(
        ssid: String, password: String, lastJoin: inout Duration?, token: UInt64
    ) async throws -> DashLink? {
        let link = try await services.link(ssid)
        guard valid(token) else { throw CancellationError() }
        #if DEBUG && os(iOS)
            if let acceptance, acceptanceLinkAvailable != (link != nil) {
                acceptanceLinkAvailable = link != nil
                acceptance.record(link == nil ? .linkUnconfirmed : .linkMatched)
            }
        #endif
        if let link { return link }
        if recoveryDeadline == nil { armDeadline(token: token) }
        let mayJoin = lastJoin.map { timing.now() - $0 >= .seconds(15) } ?? true
        if foreground, mayJoin {
            publish(.joining, "Подтвердите подключение к Wi-Fi")
            lastJoin = timing.now()
            #if DEBUG && os(iOS)
                acceptance?.record(.joinRequested)
            #endif
            do {
                try await services.join(ssid, password)
                guard valid(token) else { throw CancellationError() }
                #if DEBUG && os(iOS)
                    acceptance?.record(.joinSucceeded)
                #endif
            } catch {
                #if DEBUG && os(iOS)
                    if valid(token) { acceptance?.record(.joinFailed, details: auditError(error)) }
                #endif
                throw error
            }
        }
        publish(
            foreground ? .awaitingLink : .awaitingForeground,
            foreground ? "Ожидание целевого SSID и IPv4" : "Для нового подключения откройте приложение")
        try await timing.sleep(.seconds(1))
        return nil
    }

    private func openSession(link: DashLink, token: UInt64) async throws {
        // A new K1G generation never borrows ports still owned by an old one.
        await closing?.value
        guard valid(token) else { throw CancellationError() }
        publish(.handshaking, "Авторизация K1G")
        let openID = UUID()
        #if DEBUG && os(iOS)
            acceptance?.record(.sessionOpening, session: openID)
        #endif
        let operation = Task { try await services.open(link) }
        openingID = openID
        opening = operation
        let opened: DashSessionHandle
        do {
            opened = try await operation.value
        } catch {
            if openingID == openID {
                opening = nil
                openingID = nil
                #if DEBUG && os(iOS)
                    acceptance?.record(.sessionOpenFailed, session: openID, details: auditError(error))
                #endif
            }
            throw error
        }
        let ownsOpening = openingID == openID
        if ownsOpening {
            opening = nil
            openingID = nil
        }
        guard valid(token) else {
            if ownsOpening { await opened.close(false) }
            throw CancellationError()
        }
        session = opened
        sessionLink = link
        sessionFailure = nil
        projectionSince = nil
        sessionID = openID
        let currentSession = sessionID
        #if DEBUG && os(iOS)
            acceptance?.record(.sessionOpened, session: openID)
            if let acceptance { await attachAudit(acceptance, to: opened, owner: openID) }
            guard valid(token), sessionID == openID else { throw CancellationError() }
        #endif
        try await finishOpening(opened, link: link, token: token, currentSession: currentSession)
    }

    private func finishOpening(
        _ opened: DashSessionHandle, link: DashLink, token: UInt64, currentSession: UUID
    ) async throws {
        let confirmedLink = try await services.link(link.ssid)
        guard valid(token), sessionID == currentSession else { throw CancellationError() }
        guard confirmedLink == link else {
            #if DEBUG && os(iOS)
                acceptance?.record(.linkChanged, session: currentSession)
            #endif
            linkInvalidated = true
            enqueueClose(farewell: false)
            await closing?.value
            throw ConnectionFailure(message: "Wi-Fi изменился во время открытия сессии")
        }
        if let deadline = recoveryDeadline, timing.now() >= deadline {
            throw DashWiFiError.deadlineExceeded
        }
        #if DEBUG && os(iOS)
            acceptance?.record(.linkMatched, session: currentSession)
        #endif
        let events = await opened.events()
        guard valid(token), sessionID == currentSession else { throw CancellationError() }
        eventWorker = Task {
            for await event in events {
                guard !Task.isCancelled else { break }
                self.handle(event, token: token, sessionID: currentSession)
            }
        }
        await opened.setGuidanceFeed?(guidance)
        guard valid(token), sessionID == currentSession else { throw CancellationError() }
        try await opened.run()
        guard valid(token), sessionID == currentSession else { throw CancellationError() }
        if let deadline = recoveryDeadline, timing.now() >= deadline {
            throw DashWiFiError.deadlineExceeded
        }
        if let failure = sessionFailure { throw ConnectionFailure(message: failure) }
        clearDeadline()
        publish(.ready, "K1G готов. Наличие изображения проверяется отдельно.")
        #if DEBUG && os(iOS)
            acceptance?.record(.ready, session: currentSession)
        #endif
        await restartVideoIfRequested()
    }

    private func restartVideoIfRequested() async {
        guard let source = videoSource else { return }
        do {
            try await startProjection(source: source)
        } catch {
            // Producer errors are published separately; K1G errors still reach monitorSession.
        }
    }

    private func monitorSession(link: DashLink, token: UInt64) async throws {
        while valid(token) {
            try await timing.sleep(.seconds(1))
            guard valid(token) else { return }
            if linkInvalidated {
                throw ConnectionFailure(message: "Wi-Fi требует новой сессии после проверки")
            }
            let currentLink = try await services.link(link.ssid)
            guard valid(token) else { return }
            if currentLink != link {
                #if DEBUG && os(iOS)
                    acceptance?.record(.linkChanged, session: sessionID)
                    acceptanceLinkAvailable = nil
                #endif
                eventWorker?.cancel()
                snapshot.projectionActive = false
                projectionSince = nil
                retries = 0
                armDeadline(token: token)
                enqueueClose(farewell: false)
                publish(.recovering, "Wi-Fi изменился. Ожидание сети дэша")
                await closing?.value
                return
            }
            settleProjection()
            if let failure = sessionFailure { throw ConnectionFailure(message: failure) }
        }
    }

    private func settleProjection() {
        if let since = projectionSince, timing.now() - since >= .seconds(20) {
            retries = 0
        }
    }

    private func recover(from error: any Error, token: UInt64) async -> Bool {
        guard valid(token) else { return false }
        #if DEBUG && os(iOS)
            acceptance?.record(.failure, session: session == nil ? nil : sessionID, details: auditError(error))
        #endif
        eventWorker?.cancel()
        settleProjection()
        snapshot.projectionActive = false
        projectionSince = nil
        enqueueClose(farewell: false)
        if snapshot.phase == .ready { publish(.recovering, "Восстановление K1G") }
        await closing?.value
        guard valid(token) else { return false }
        if linkInvalidated {
            linkInvalidated = false
            retries = 0
            if recoveryDeadline == nil { armDeadline(token: token) }
            publish(.recovering, "Wi-Fi изменился. Ожидание сети дэша")
            return true
        }
        if let wifiError = error as? DashWiFiError {
            if wifiError == .foregroundRequired {
                publish(.awaitingForeground, wifiError.localizedDescription)
            } else {
                await fail(wifiError.localizedDescription, token: token)
                return false
            }
        } else {
            retries += 1
            guard retries <= 4 else {
                #if DEBUG && os(iOS)
                    acceptance?.record(.retryExhausted, details: .init(counts: ["limit": 4]))
                #endif
                await fail(
                    "\(DashWiFiError.retryBudgetExceeded.localizedDescription) \(error.localizedDescription)",
                    token: token)
                return false
            }
            if recoveryDeadline == nil { armDeadline(token: token) }
            #if DEBUG && os(iOS)
                if let acceptance {
                    var details = auditError(error)
                    details.counts["retry"] = Int64(retries)
                    details.counts["limit"] = 4
                    if let deadline = recoveryDeadline {
                        details.counts["remainingMs"] = (deadline - timing.now()).components.seconds * 1000
                    }
                    acceptance.record(.retry, details: details)
                }
            #endif
            publish(.recovering, "Повтор K1G \(retries)/4: \(error.localizedDescription)")
        }
        do {
            try await timing.sleep(.milliseconds(1500))
            return valid(token)
        } catch {
            return false
        }
    }

    private func handle(_ event: DashSessionHandle.Signal, token: UInt64, sessionID expected: UUID) {
        guard desired, generation == token, sessionID == expected else { return }
        switch event {
        case .projection(let active):
            #if DEBUG && os(iOS)
                if fixture != nil, active { snapshot.videoState = .running }
            #endif
            if !active { settleProjection() }
            snapshot.projectionActive = active
            projectionSince = active ? timing.now() : nil
            publish(snapshot.phase, snapshot.message)
        case .button(let code):
            snapshot.lastButton = code
            publish(snapshot.phase, snapshot.message)
        case .ended(let message):
            sessionEnded(message, owner: expected)
        }
    }

    private func sessionEnded(_ message: String, owner: UUID) {
        guard sessionFailure == nil else { return }
        videoPipeline?.invalidateSession()
        #if DEBUG && os(iOS)
            acceptance?.record(.sessionEnded, session: owner)
        #endif
        settleProjection()
        projectionSince = nil
        snapshot.projectionActive = false
        sessionFailure = message
        publish(.recovering, message)
    }
}

#if DEBUG && os(iOS)
    extension DashConnection {
        func setAcceptance(_ recorder: AcceptanceRecorder?) async {
            acceptance = recorder
            acceptanceLinkAvailable = nil
            guard let session else { return }
            if let recorder {
                await attachAudit(recorder, to: session, owner: sessionID)
            } else {
                await session.setAcceptanceObserver?(nil)
            }
        }

        private func attachAudit(_ recorder: AcceptanceRecorder, to session: DashSessionHandle, owner: UUID) async {
            await session.setAcceptanceObserver? { recorder.wire($0, session: owner) }
        }

        func startAcceptanceLive(_ renderer: any AcceptanceLiveRendering, softwareEncoder: Bool = false) async throws {
            let request = try await prepareAcceptanceProjection()
            try checkAcceptanceProjection(request)
            acceptanceLive = (renderer, softwareEncoder)
            try await startProjection(source: renderer.source)
        }

        func startAcceptanceRideProjection(
            _ renderer: any AcceptanceLiveRendering, source: DashFrameSource, softwareEncoder: Bool, requestID: UUID
        ) async throws -> Bool {
            let request = try await prepareAcceptanceProjection(waitingFor: requestID)
            try checkAcceptanceProjection(request, waitingFor: requestID)
            acceptanceLive = (renderer, softwareEncoder)
            return try await startRideProjection(source: source, requestID: requestID)
        }

        func startAcceptanceFixture(_ stimulus: AcceptanceFixture) async throws {
            let request = try await prepareAcceptanceProjection()
            try checkAcceptanceProjection(request)
            guard let current = session, let audit = acceptance else { throw CancellationError() }
            let owner = sessionID
            let stream = UUID()
            let destination = current.video
            let playback = DashVideoDestination(
                start: {
                    try await destination.start()
                    try Task.checkCancellation()
                    try await self.fixtureDidStart(id: stream, owner: owner)
                    audit.startStream(.fixtureStarted, session: owner, stream: stream)
                },
                stop: destination.stop, configure: destination.configure, enqueue: destination.enqueue
            )
            snapshot.videoState = .preparing
            publish(snapshot.phase, snapshot.message)
            let task = Task {
                do {
                    try await stimulus.play(to: playback, timing: timing)
                    try Task.checkCancellation()
                    self.fixtureFailed(id: stream, owner: owner)
                } catch {
                    if !Task.isCancelled { self.fixtureFailed(id: stream, owner: owner) }
                }
            }
            fixture = (stream, task, destination)
        }

        private func prepareAcceptanceProjection(waitingFor requestID: UUID? = nil) async throws
            -> (command: UUID, session: UUID)
        {
            try Task.checkCancellation()
            let owner = sessionID
            let ready = snapshot.phase == .ready && session != nil
            guard acceptance != nil, desired else { throw DashVideoError.destinationUnavailable }
            if let requestID {
                guard snapshot.requestID == requestID else { throw CancellationError() }
            } else if !ready {
                throw DashVideoError.destinationUnavailable
            }
            let request = UUID()
            acceptanceCommand = request
            acceptanceLive = nil
            if clearProjectionIntent() { publish(snapshot.phase, snapshot.message) }
            retireFixture()
            retireAcceptanceVideo()
            let fixtureStop = fixtureClosing
            let liveStop = acceptanceVideoClosing
            await fixtureStop?.value
            await liveStop?.value
            return (request, owner)
        }

        private func checkAcceptanceProjection(
            _ request: (command: UUID, session: UUID), waitingFor requestID: UUID? = nil
        ) throws {
            try Task.checkCancellation()
            guard request.command == acceptanceCommand, desired else { throw CancellationError() }
            if let requestID {
                guard snapshot.requestID == requestID else { throw CancellationError() }
            } else {
                guard sessionID == request.session, snapshot.phase == .ready else { throw CancellationError() }
            }
        }

        private func retireAcceptanceVideo() {
            guard let pipeline = videoPipeline else { return }
            pipeline.invalidateSession()
            videoPipeline = nil
            videoRevision &+= 1
            snapshot.videoState = .stopped
            publish(snapshot.phase, snapshot.message)
            acceptanceVideoClosing = Task { await pipeline.stop() }
        }

        private func fixtureDidStart(id: UUID, owner: UUID) throws {
            guard fixture?.id == id, sessionID == owner else { throw CancellationError() }
            acceptanceFixtureStarted = true
        }

        private func retireFixture() {
            guard let old = fixture else { return }
            let started = acceptanceFixtureStarted
            acceptanceFixtureStarted = false
            fixture = nil
            old.task.cancel()
            let audit = acceptance
            let owner = sessionID
            snapshot.videoState = .stopped
            fixtureClosing = Task {
                await old.destination.stop()
                await old.task.value
                if !started { await old.destination.stop() }
                audit?.endStream(.fixtureStopped, session: owner, stream: old.id)
            }
        }

        private func fixtureFailed(id: UUID, owner: UUID) {
            guard fixture?.id == id, owner == sessionID else { return }
            acceptance?.record(.fixtureFailed, session: owner, stream: id)
            retireFixture()
            snapshot.videoState = .failed("Передача эталона H.264 остановилась")
            publish(snapshot.phase, snapshot.message)
        }

        private func auditError(_ error: any Error) -> AcceptanceEvent.Details {
            switch error as? DashWiFiError {
            case .configurationFailed(let code):
                .init(counts: ["code": Int64(code)], codes: ["reason": "wifiConfiguration"])
            case .foregroundRequired: .init(codes: ["reason": "foregroundRequired"])
            case .userDenied: .init(codes: ["reason": "joinDenied"])
            case .invalidSSID: .init(codes: ["reason": "invalidSSID"])
            case .deadlineExceeded: .init(codes: ["reason": "deadlineExceeded"])
            case .retryBudgetExceeded: .init(codes: ["reason": "retryBudgetExceeded"])
            case nil: .init(codes: ["reason": "sessionOrTransport"])
            }
        }
    }
#endif

private struct ConnectionFailure: Error, LocalizedError {
    var message: String
    var errorDescription: String? { message }
}
