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

    typealias MapOpener =
        @MainActor (URL, RideFrameSource, RideMapDiagnostics) async throws -> (
            source: DashFrameSource, rejectedArchives: Bool
        )

    private(set) var phase: Phase = .idle
    private(set) var notice: String?
    private(set) var reducedAccuracy = false
    private(set) var hasFix = false
    private var foreground = false
    @ObservationIgnored private let connection: DashConnection
    @ObservationIgnored private let mapDirectory: URL?
    @ObservationIgnored private let openMap: MapOpener
    @ObservationIgnored private let makeLocation: @MainActor () -> any RideLocationProviding
    @ObservationIgnored private let makeNavigation:
        @MainActor (AsyncStream<RideVoiceEvent>.Continuation) -> RideNavigation
    @ObservationIgnored private let speechPlayback: (any RideSpeechPlayback)?
    @ObservationIgnored private var location: (any RideLocationProviding)?
    @ObservationIgnored private var renderer: RideFrameSource?
    @ObservationIgnored private var navigation: RideNavigation?
    @ObservationIgnored private var navigationInput: AsyncStream<RideNavigation.Input>.Continuation?
    @ObservationIgnored private var navigationTask: Task<Void, Never>?
    @ObservationIgnored private var speech: RideSpeechSession?
    @ObservationIgnored private var speechTask: Task<Void, Never>?
    @ObservationIgnored private var attempt: UUID?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var snapshot = DashConnectionSnapshot()
    #if DEBUG
        @ObservationIgnored private var acceptance: AcceptanceRecorder?
        @ObservationIgnored private var acceptanceScope: AcceptanceRecorder.Scope?
        @ObservationIgnored private var acceptanceSoftwareEncoder = false
        @ObservationIgnored private var acceptanceMap = false
        @ObservationIgnored private var acceptanceClearProbe = false
    #endif

    init(
        connection: DashConnection,
        mapDirectory: URL? = nil,
        openMap: @escaping MapOpener = DashRide.openMapSource,
        makeLocation: @escaping @MainActor () -> any RideLocationProviding = { RideLocation() },
        makeNavigation: @escaping @MainActor (AsyncStream<RideVoiceEvent>.Continuation) -> RideNavigation = {
            RideNavigation(voiceObserver: $0)
        },
        speechPlayback: (any RideSpeechPlayback)? = nil
    ) {
        self.connection = connection
        self.mapDirectory = mapDirectory
        self.openMap = openMap
        self.makeLocation = makeLocation
        self.makeNavigation = makeNavigation
        self.speechPlayback = speechPlayback
    }

    private static func openMapSource(
        directory: URL, renderer: RideFrameSource, diagnostics: RideMapDiagnostics
    ) async throws -> (source: DashFrameSource, rejectedArchives: Bool) {
        let engine = try await renderer.navigation.mapEngine()
        let map = try await RideMapSource.open(directory: directory, engine: engine, diagnostics: diagnostics)
        return (map.source(for: renderer), map.rejectedArchives)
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

        func startForAcceptance(_ scope: AcceptanceRecorder.Scope, softwareEncoder: Bool, map: Bool, probeClear: Bool) {
            guard acceptance != nil, scope.task.isLock, canStart(with: snapshot) else { return }
            acceptanceScope = scope
            acceptanceSoftwareEncoder = softwareEncoder
            acceptanceMap = map
            acceptanceClearProbe = probeClear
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
                acceptance?.record(
                    .rideRequested, details: .init(flags: ["map": acceptanceMap, "probeClear": acceptanceClearProbe]),
                    source: .operator,
                    scope: acceptanceScope)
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
        speech?.setForeground(active)
    }

    func update(_ snapshot: DashConnectionSnapshot) {
        let previous = self.snapshot
        self.snapshot = snapshot
        guard attempt != nil else { return }
        guard previous.requestID == snapshot.requestID else {
            stop(reason: .connection)
            return
        }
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
        guard let owner = attempt else { return }
        attempt = nil
        #if DEBUG
            acceptanceClearProbe = false
            let recorder = acceptance
            let scope = acceptanceScope
            if let scope {
                recorder?.record(.rideStopped, details: .init(codes: ["reason": reason.rawValue]), scope: scope)
                acceptanceScope = nil
            }
        #endif
        location?.onEvent = nil
        location?.stop()
        location = nil
        hasFix = false
        reducedAccuracy = false
        guard let renderer else {
            #if DEBUG
                if let scope { recorder?.finishRideMap(scope: scope) }
            #endif
            phase = .idle
            return
        }
        renderer.end()
        self.renderer = nil
        navigationInput?.finish()
        navigationInput = nil
        navigation = nil
        speechTask?.cancel()
        speechTask = nil
        speech?.receive(.clear)
        speech = nil
        let navigating = navigationTask
        navigating?.cancel()
        navigationTask = nil
        phase = .stopping
        let starting = startTask
        starting?.cancel()
        startTask = nil
        stopTask = Task { [weak self, connection] in
            await connection.clearGuidanceSource(owner: owner)
            await starting?.value
            await connection.stopRideProjection(sourceID: renderer.source.id)
            await navigating?.value
            #if DEBUG
                if let scope { recorder?.finishRideMap(scope: scope) }
            #endif
            self?.stopTask = nil
            self?.phase = .idle
        }
    }

    func waitUntilStopped() async { await stopTask?.value }

    func navigate(_ command: RideNavigation.Command) {
        #if DEBUG
            if case .cancel = command, let acceptanceScope, navigationInput != nil {
                acceptance?.record(
                    .rideGuidance, details: .init(codes: ["command": "cancel"]), source: .operator,
                    scope: acceptanceScope)
            }
        #endif
        navigationInput?.yield(.command(command))
    }

    func navigationUpdates() async -> AsyncStream<RideNavigation.Guidance>? {
        await navigation?.guidanceUpdates()
    }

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
                navigationInput?.yield(.unavailable)
                reducedAccuracy = reduced
            }
            if phase == .authorizing, foreground, Self.canProject(with: snapshot), let requestID = snapshot.requestID {
                beginProjection(location: location, token: attempt, requestID: requestID)
            }
        case .notDetermined where phase == .authorizing: break
        case .restricted:
            end(reason: .authorization, notice: "Доступ к геопозиции ограничен на устройстве.")
        default: denyLocation()
        }
    }

    private func startSpeech(for navigation: RideNavigation, events: AsyncStream<RideVoiceEvent>) {
        let speech = RideSpeechSession(playback: speechPlayback, isCurrent: { navigation.isCurrent($0) })
        speech.setForeground(foreground)
        self.speech = speech
        speechTask = Task { [weak speech] in
            for await event in events {
                guard !Task.isCancelled, let speech else { return }
                speech.receive(event)
            }
        }
    }

    #if DEBUG
        private func makeDiagnosticObserver(
            _ scope: AcceptanceRecorder.Scope
        ) -> (@Sendable (RideNavigation.Mode) -> Void)? {
            guard let acceptance else { return nil }
            return { mode in
                guard mode != .idle, mode != .freeRide else { return }
                acceptance.record(.rideGuidance, details: .init(codes: ["mode": mode.rawValue]), scope: scope)
            }
        }
    #endif

    private func mapDiagnostics() -> RideMapDiagnostics {
        #if DEBUG
            if let acceptance, let acceptanceScope { return acceptance.mapDiagnostics(for: acceptanceScope) }
        #endif
        return .journal
    }

    private var displayMap: Bool {
        #if DEBUG
            acceptanceScope == nil || acceptanceMap
        #else
            true
        #endif
    }

    private func startNavigation() -> RideNavigation {
        let (voiceEvents, voiceObserver) = AsyncStream<RideVoiceEvent>.makeStream()
        let navigation = makeNavigation(voiceObserver)
        self.navigation = navigation
        startSpeech(for: navigation, events: voiceEvents)
        let (inputs, continuation) = AsyncStream<RideNavigation.Input>.makeStream()
        navigationInput = continuation
        #if DEBUG
            let diagnosticObserver = acceptanceScope.flatMap(makeDiagnosticObserver)
        #endif
        navigationTask = Task { @concurrent in
            #if DEBUG
                await navigation.setDiagnosticObserver(diagnosticObserver)
            #endif
            await navigation.start()
            for await input in inputs {
                if Task.isCancelled { break }
                await navigation.receive(input)
            }
            await navigation.stop()
        }
        return navigation
    }

    private func beginProjection(location: any RideLocationProviding, token: UUID, requestID: UUID) {
        phase = .starting
        let navigation = startNavigation()
        let renderer = RideFrameSource(navigation: navigation)
        self.renderer = renderer
        #if DEBUG
            let audited = acceptanceScope != nil
            let softwareEncoder = acceptanceSoftwareEncoder
            let probeClear = acceptanceClearProbe
            if let acceptanceScope {
                acceptance?.record(
                    .rideLocationStarted, details: .init(flags: ["reducedAccuracy": reducedAccuracy]),
                    scope: acceptanceScope)
            }
        #endif
        location.start()
        guard attempt == token else { return }
        let mapDirectory = displayMap ? self.mapDirectory : nil
        let diagnostics = mapDiagnostics()
        startTask = Task { [weak self, connection, openMap] in
            do {
                let source: DashFrameSource
                if let mapDirectory {
                    let map = try await openMap(mapDirectory, renderer, diagnostics)
                    try Task.checkCancellation()
                    guard self?.attempt == token else { return }
                    if map.rejectedArchives {
                        self?.notice = "Некоторые офлайн-карты не удалось открыть."
                    }
                    source = map.source
                } else {
                    source = renderer.source
                }
                try await connection.setGuidanceSource(
                    { navigation.dashGuidance(at: $0) }, owner: token, requestID: requestID,
                    absence: { navigation.guidanceAbsenceLifetime() })
                let started: Bool
                #if DEBUG
                    if audited && probeClear {
                        await connection.enableClearProbe(owner: token)
                    }
                    if audited {
                        started = try await connection.startAcceptanceRideProjection(
                            renderer, source: source, softwareEncoder: softwareEncoder, requestID: requestID)
                    } else {
                        started = try await connection.startRideProjection(source: source, requestID: requestID)
                    }
                #else
                    started = try await connection.startRideProjection(source: source, requestID: requestID)
                #endif
                guard let self, self.attempt == token else { return }
                self.startTask = nil
                if started || self.snapshot.videoState == .running { self.phase = .active }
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
        case .sample(let sample):
            #if DEBUG
                if let acceptanceScope {
                    acceptance?.backgroundPosition(hasSpeed: sample.speed != nil, scope: acceptanceScope)
                }
            #endif
            guard let navigationInput else { return }
            navigationInput.yield(.measurement(sample, reducedAccuracy: reducedAccuracy))
            if !hasFix {
                hasFix = true
                #if DEBUG
                    if let acceptanceScope { acceptance?.record(.rideFirstFix, scope: acceptanceScope) }
                #endif
            }
        case .unavailable: navigationInput?.yield(.unavailable)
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
