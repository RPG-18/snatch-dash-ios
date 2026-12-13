import CoreLocation
import Foundation
import Observation

@MainActor
@Observable
final class DashRide {
    enum Phase {
        case idle, authorizing, starting, active, stopping
    }

    enum StopReason: String {
        case user, disconnect, finish, authorization, location, video, connection
    }

    private(set) var phase: Phase = .idle
    private(set) var notice: String?
    private(set) var reducedAccuracy = false
    private(set) var hasFix = false
    private var foreground = false
    @ObservationIgnored private let connection: DashConnection
    @ObservationIgnored private let makeLocation: @MainActor () -> any RideLocationProviding
    @ObservationIgnored private var location: (any RideLocationProviding)?
    @ObservationIgnored private var renderer: RideFrameSource?
    @ObservationIgnored private var attempt: UUID?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var snapshot = DashConnectionSnapshot()
    #if DEBUG
        @ObservationIgnored private var acceptance: AcceptanceRecorder?
        @ObservationIgnored private var acceptanceScope: AcceptanceRecorder.Scope?
        @ObservationIgnored private var acceptanceSoftwareEncoder = false
    #endif

    init(
        connection: DashConnection,
        makeLocation: @escaping @MainActor () -> any RideLocationProviding = { RideLocation() }
    ) {
        self.connection = connection
        self.makeLocation = makeLocation
    }

    func canStart(with snapshot: DashConnectionSnapshot) -> Bool {
        phase == .idle && foreground && Self.canProject(with: snapshot)
    }

    func start() {
        #if DEBUG
            guard acceptance == nil else { return }
        #endif
        requestRide()
    }

    #if DEBUG
        func setAcceptance(_ recorder: AcceptanceRecorder?) { acceptance = recorder }

        func startForAcceptance(_ scope: AcceptanceRecorder.Scope, softwareEncoder: Bool) {
            guard acceptance != nil, scope.task.isLock, canStart(with: snapshot) else { return }
            acceptanceScope = scope
            acceptanceSoftwareEncoder = softwareEncoder
            requestRide()
        }
    #endif

    private func requestRide() {
        guard canStart(with: snapshot) else { return }
        let token = UUID()
        let provider = makeLocation()
        notice = nil
        attempt = token
        location = provider
        phase = .authorizing
        #if DEBUG
            if let acceptanceScope {
                acceptance?.record(.rideRequested, source: .operator, scope: acceptanceScope)
            }
        #endif
        provider.onEvent = { [weak self] event in
            guard let self, self.attempt == token else { return }
            self.receive(event)
        }
        if provider.authorization == .notDetermined {
            provider.requestAccess()
        } else {
            checkAuthorization()
        }
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active { checkAuthorization() }
    }

    func update(_ snapshot: DashConnectionSnapshot) {
        let previous = self.snapshot
        self.snapshot = snapshot
        guard attempt != nil else { return }
        switch snapshot.phase {
        case .idle, .disconnecting, .failed:
            stop(reason: .connection)
            return
        default: break
        }
        if renderer != nil, previous.videoFailureCount != snapshot.videoFailureCount {
            let message =
                if case .failed(let reason) = snapshot.videoState { "Ошибка видео: \(reason)" } else {
                    "Ошибка видео. Начните поездку заново."
                }
            end(reason: .video, notice: message)
        } else if phase == .authorizing {
            checkAuthorization()
        } else if phase == .starting, startTask == nil, snapshot.videoState == .running {
            phase = .active
        }
    }

    func stop(reason: StopReason = .user) {
        guard attempt != nil else { return }
        attempt = nil
        #if DEBUG
            if let acceptanceScope {
                acceptance?.record(
                    .rideStopped, details: .init(codes: ["reason": reason.rawValue]), scope: acceptanceScope)
                self.acceptanceScope = nil
            }
        #endif
        location?.onEvent = nil
        location?.stop()
        location = nil
        hasFix = false
        reducedAccuracy = false
        guard let renderer else {
            phase = .idle
            return
        }
        renderer.clearSpeed()
        self.renderer = nil
        phase = .stopping
        let starting = startTask
        starting?.cancel()
        startTask = nil
        stopTask = Task { [weak self, connection] in
            await starting?.value
            await connection.stopProjection()
            self?.stopTask = nil
            self?.phase = .idle
        }
    }

    func waitUntilStopped() async { await stopTask?.value }

    private static func canProject(with snapshot: DashConnectionSnapshot) -> Bool {
        guard snapshot.phase == .ready, !snapshot.projectionActive else { return false }
        switch snapshot.videoState {
        case .stopped, .failed: return true
        default: return false
        }
    }

    private func checkAuthorization() {
        guard let location, let attempt else { return }
        switch location.authorization {
        case .authorizedWhenInUse, .authorizedAlways:
            let reduced = location.accuracy == .reducedAccuracy
            if reducedAccuracy != reduced {
                renderer?.clearSpeed()
                reducedAccuracy = reduced
            }
            if phase == .authorizing, foreground, Self.canProject(with: snapshot) {
                beginProjection(location: location, token: attempt)
            }
        case .notDetermined where phase == .authorizing: break
        case .restricted:
            end(reason: .authorization, notice: "Доступ к геопозиции ограничен на устройстве.")
        default: denyLocation()
        }
    }

    private func beginProjection(location: any RideLocationProviding, token: UUID) {
        phase = .starting
        let renderer = RideFrameSource()
        self.renderer = renderer
        #if DEBUG
            let audited = acceptanceScope != nil
            let softwareEncoder = acceptanceSoftwareEncoder
            if let acceptanceScope {
                acceptance?.record(
                    .rideLocationStarted, details: .init(flags: ["reducedAccuracy": reducedAccuracy]),
                    scope: acceptanceScope)
            }
        #endif
        location.start()
        guard attempt == token else { return }
        startTask = Task { [weak self, connection] in
            do {
                #if DEBUG
                    if audited {
                        try await connection.startAcceptanceLive(renderer, softwareEncoder: softwareEncoder)
                    } else {
                        try await connection.startProjection(source: renderer.source)
                    }
                #else
                    try await connection.startProjection(source: renderer.source)
                #endif
                guard let self, self.attempt == token else { return }
                self.startTask = nil
                self.phase = .active
            } catch is CancellationError {
                let requested = await connection.requestsProjection(renderer.source.id)
                guard let self, self.attempt == token else { return }
                self.startTask = nil
                if !requested {
                    self.stop(reason: .connection)
                } else if self.snapshot.videoState == .running {
                    self.phase = .active
                }
            } catch {
                guard let self, self.attempt == token else { return }
                self.startTask = nil
                self.end(
                    reason: .video, notice: "Не удалось запустить проекцию. Проверьте K1G и начните поездку заново.")
            }
        }
    }

    private func receive(_ event: RideLocationEvent) {
        switch event {
        case .authorizationChanged: checkAuthorization()
        #if DEBUG
            case .locationCallback:
                if let acceptanceScope { acceptance?.backgroundSample(.locationCallback, scope: acceptanceScope) }
        #endif
        case .sample(let speed, let timestamp):
            #if DEBUG
                if let acceptanceScope { acceptance?.backgroundSample(.locationSample, scope: acceptanceScope) }
            #endif
            if renderer?.update(speed: speed, timestamp: timestamp, reducedAccuracy: reducedAccuracy) == true, !hasFix {
                hasFix = true
                #if DEBUG
                    if let acceptanceScope { acceptance?.record(.rideFirstFix, scope: acceptanceScope) }
                #endif
            }
        case .unavailable: renderer?.clearSpeed()
        case .denied: denyLocation()
        case .failed: end(reason: .location, notice: "Не удалось получить геопозицию. Начните поездку заново.")
        }
    }

    private func denyLocation() {
        end(
            reason: .authorization,
            notice: "Геопозиция недоступна. Проверьте Службы геолокации и доступ Snatch Dash в Настройках.")
    }

    private func end(reason: StopReason, notice: String) {
        self.notice = notice
        stop(reason: reason)
    }
}
