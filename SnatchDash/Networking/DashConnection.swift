import Foundation

struct DashConnectionSnapshot: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        case idle, awaitingForeground, joining, awaitingLink, handshaking, ready, recovering, disconnecting, failed
    }
    var phase: Phase = .idle
    var ssid = ""
    var message = "Не подключено"
    var projectionActive = false
    var lastButton: UInt8?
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

    init(services: DashConnectionServices, timing: DashTiming = .continuous) {
        self.services = services
        self.timing = timing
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

    private func publish(_ phase: DashConnectionSnapshot.Phase, _ message: String) {
        if snapshot.phase != phase || snapshot.message != message { phaseRevision &+= 1 }
        snapshot.phase = phase
        snapshot.message = message
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }

    func connect(ssid: String, password: String) {
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            guard !desired else { return }
            publish(.failed, DashWiFiError.invalidSSID.localizedDescription)
            return
        }
        if desired, snapshot.ssid == ssid { return }
        generation &+= 1
        let token = generation
        desired = true
        worker?.cancel()
        eventWorker?.cancel()
        deadlineWorker?.cancel()
        enqueueClose(farewell: true)
        snapshot.ssid = ssid
        snapshot.projectionActive = false
        snapshot.lastButton = nil
        retries = 0
        linkInvalidated = false
        armDeadline(token: token)
        publish(.awaitingLink, "Ожидание сети дэша")
        worker = Task { await self.work(ssid: ssid, password: password, token: token) }
    }

    func disconnect() async {
        generation &+= 1
        desired = false
        worker?.cancel()
        worker = nil
        eventWorker?.cancel()
        eventWorker = nil
        deadlineWorker?.cancel()
        deadlineWorker = nil
        recoveryDeadline = nil
        snapshot.projectionActive = false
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
        await current.setTrafficPaused(true)
        guard desired, generation == token, sessionID == id else { return }
        let previousPhase = snapshot.phase
        let previousMessage = snapshot.message
        publish(.recovering, "Проверка Wi-Fi после возвращения")
        let validationRevision = phaseRevision
        do {
            let currentLink = try await services.link(selectedLink.ssid)
            guard desired, generation == token, sessionID == id else { return }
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
            await current.setTrafficPaused(false)
            guard desired, generation == token, sessionID == id else { return }
            if phaseRevision == validationRevision { publish(previousPhase, previousMessage) }
        } catch {
            guard desired, generation == token, sessionID == id else { return }
            await fail(error.localizedDescription, token: token)
        }
    }

    private func valid(_ token: UInt64) -> Bool {
        desired && token == generation && !Task.isCancelled
    }

    private func enqueueClose(farewell: Bool) {
        let old = session
        let pending = opening
        guard old != nil || pending != nil else { return }
        session = nil
        sessionID = UUID()
        opening = nil
        openingID = nil
        let prior = closing
        closing = Task {
            await prior?.value
            if let old { await old.close(farewell) }
            if let pending, case .success(let opened) = await pending.result {
                await opened.close(false)
            }
        }
    }

    private func armDeadline(token: UInt64) {
        deadlineWorker?.cancel()
        episode &+= 1
        let currentEpisode = episode
        let deadline = timing.now() + .seconds(120)
        recoveryDeadline = deadline
        deadlineWorker = Task {
            do {
                try await timing.sleep(.seconds(120))
                await expire(token: token, episode: currentEpisode)
            } catch { /* Cancellation invalidates this deadline. */  }
        }
    }

    private func expire(token: UInt64, episode expected: UInt64) async {
        guard desired, token == generation, expected == episode, recoveryDeadline != nil else { return }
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
        worker?.cancel()
        eventWorker?.cancel()
        clearDeadline()
        snapshot.projectionActive = false
        enqueueClose(farewell: false)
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
        if let link { return link }
        if recoveryDeadline == nil { armDeadline(token: token) }
        let mayJoin = lastJoin.map { timing.now() - $0 >= .seconds(15) } ?? true
        if foreground, mayJoin {
            publish(.joining, "Подтвердите подключение к Wi-Fi")
            lastJoin = timing.now()
            try await services.join(ssid, password)
            guard valid(token) else { throw CancellationError() }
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
        sessionID = UUID()
        let currentSession = sessionID
        let confirmedLink = try await services.link(link.ssid)
        guard valid(token), sessionID == currentSession else { throw CancellationError() }
        guard confirmedLink == link else {
            linkInvalidated = true
            enqueueClose(farewell: false)
            await closing?.value
            throw ConnectionFailure(message: "Wi-Fi изменился во время открытия сессии")
        }
        if let deadline = recoveryDeadline, timing.now() >= deadline {
            throw DashWiFiError.deadlineExceeded
        }
        let events = await opened.events()
        guard valid(token), sessionID == currentSession else { throw CancellationError() }
        eventWorker = Task {
            for await event in events {
                guard !Task.isCancelled else { break }
                self.handle(event, token: token, sessionID: currentSession)
            }
        }
        try await opened.run()
        guard valid(token), sessionID == currentSession else { throw CancellationError() }
        if let deadline = recoveryDeadline, timing.now() >= deadline {
            throw DashWiFiError.deadlineExceeded
        }
        if let failure = sessionFailure { throw ConnectionFailure(message: failure) }
        clearDeadline()
        publish(.ready, "K1G готов. Наличие изображения проверяется отдельно.")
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
                eventWorker?.cancel()
                enqueueClose(farewell: false)
                await closing?.value
                guard valid(token) else { return }
                snapshot.projectionActive = false
                projectionSince = nil
                retries = 0
                armDeadline(token: token)
                publish(.recovering, "Wi-Fi изменился. Ожидание сети дэша")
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
        eventWorker?.cancel()
        enqueueClose(farewell: false)
        await closing?.value
        guard valid(token) else { return false }
        settleProjection()
        snapshot.projectionActive = false
        projectionSince = nil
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
                await fail(
                    "\(DashWiFiError.retryBudgetExceeded.localizedDescription) \(error.localizedDescription)",
                    token: token)
                return false
            }
            if recoveryDeadline == nil { armDeadline(token: token) }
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
            if !active { settleProjection() }
            snapshot.projectionActive = active
            projectionSince = active ? timing.now() : nil
            publish(snapshot.phase, snapshot.message)
        case .button(let code):
            snapshot.lastButton = code
            publish(snapshot.phase, snapshot.message)
        case .ended(let message):
            settleProjection()
            projectionSince = nil
            snapshot.projectionActive = false
            sessionFailure = message
            publish(.recovering, message)
        }
    }
}

private struct ConnectionFailure: Error, LocalizedError {
    var message: String
    var errorDescription: String? { message }
}
