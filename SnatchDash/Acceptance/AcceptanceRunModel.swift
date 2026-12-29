#if DEBUG
    import Foundation
    import Observation

    @MainActor
    @Observable
    final class AcceptanceRunModel {
        enum SIM: String, CaseIterable, Identifiable {
            case unknown, available, unavailable
            var id: Self { self }
            var title: String {
                switch self {
                case .unknown: "Не проверено"
                case .available: "Доступна"
                case .unavailable: "Недоступна"
                }
            }
        }

        struct Share: Identifiable {
            let id = UUID()
            let files: [URL]
        }

        private(set) var scope: AcceptanceRecorder.Scope?
        private(set) var current: AcceptanceJournal.Snapshot?
        private(set) var history: [AcceptanceJournal.Snapshot] = []
        private(set) var activeRun: UUID?
        private(set) var busy = false
        private(set) var probing = false
        private(set) var videoStopping = false
        private(set) var moving = false
        private(set) var softwareEncoder = false
        var videoBusy: Bool { videoAction != nil || videoStopping }
        var canChangeEncoder: Bool {
            activeRun != nil && !busy && !videoBusy && !requestedTestVideo && ride.phase == .idle
        }
        private(set) var error: String?
        var share: Share?

        @ObservationIgnored private let connection: DashConnection
        @ObservationIgnored let ride: DashRide
        @ObservationIgnored let stand: RideDiagnosticStand?
        @ObservationIgnored private let journalRoot: URL
        @ObservationIgnored private var recorder: AcceptanceRecorder?
        @ObservationIgnored private var probe: Task<Void, Never>?
        private var videoAction: Task<Void, Never>?
        private(set) var requestedTestVideo = false
        @ObservationIgnored private var shuttingDown = false
        @ObservationIgnored private let renderer = AcceptanceLiveSource()
        @ObservationIgnored private lazy var journal = AcceptanceJournal(root: journalRoot) { [weak self] _ in
            Task { await self?.storageFailed() }
        }

        init(
            connection: DashConnection, ride: DashRide, journalRoot: URL = AcceptanceJournal.defaultRoot,
            stand: RideDiagnosticStand? = nil
        ) {
            self.connection = connection
            self.ride = ride
            self.stand = stand
            self.journalRoot =
                stand == nil ? journalRoot : journalRoot.appending(path: "Stand", directoryHint: .isDirectory)
            _ = AcceptanceJournal.elapsedMilliseconds(at: .now)
        }

        var isSimulator: Bool {
            #if targetEnvironment(simulator)
                true
            #else
                false
            #endif
        }

        func begin(model: String, firmware: String, sim: SIM, conditions: String) async {
            guard activeRun == nil, !busy, ride.phase == .idle else { return }
            busy = true
            defer { busy = false }
            let id = UUID()
            error = nil
            let environment = AcceptanceEvent.Details.Environment(
                dashModel: trimmed(model), dashFirmware: trimmed(firmware), sim: sim.rawValue,
                conditions: trimmed(conditions), isStand: stand != nil)
            do {
                try await journal.start(
                    .init(runID: id, event: AcceptanceJournal.startedEvent, details: .init(environment: environment)))
                let audit = AcceptanceRecorder(runID: id, journal: journal)
                activeRun = id
                recorder = audit
                await connection.setAcceptance(audit)
                if activeRun == id, !shuttingDown { ride.setAcceptance(audit) }
                await refresh()
            } catch { errorMessage() }
        }

        func refresh() async {
            guard let id = activeRun else { return }
            do {
                let snapshot = try await journal.snapshot(runID: id)
                guard id == activeRun, (current?.lastSeq ?? 0) <= snapshot.lastSeq else { return }
                current = snapshot
            } catch {
                if id == activeRun { errorMessage() }
            }
        }

        func loadHistory() async {
            do { history = try await journal.history().filter { $0.status != .active } } catch {
                self.error = "Не удалось прочитать историю приёмки."
            }
        }

        func startAttempt(_ criterion: AcceptanceCriterion) {
            guard !busy, ride.phase == .idle, let recorder else { return }
            scope = recorder.begin(criterion)
        }

        func observe(_ mark: AcceptanceMark, index: Int, note: String) {
            guard !busy, let scope, mark != .unset else { return }
            let text = trimmed(note)
            recorder?.record(
                .observation,
                details: .init(
                    observation: .init(note: text.isEmpty ? nil : text), counts: ["check": Int64(index)],
                    codes: ["mark": mark.rawValue]), source: .operator, scope: scope)
        }

        func note(_ note: String) {
            let text = trimmed(note)
            guard !busy, let scope, !text.isEmpty else { return }
            recorder?.record(
                .observation, details: .init(observation: .init(note: text)), source: .operator, scope: scope)
        }

        func block(_ reason: String) {
            let text = trimmed(reason)
            guard !busy, let scope, !text.isEmpty else { return }
            recorder?.record(
                .blocker, details: .init(observation: .init(reason: text)), source: .operator, scope: scope)
        }

        func recordSigning(_ evidence: AcceptanceSigning) {
            guard !busy, let scope, scope.task == .signing else { return }
            recorder?.record(.signing, details: .init(signing: evidence), source: .external, scope: scope)
        }

        func canMarkLock(with snapshot: DashConnectionSnapshot) -> Bool {
            guard !busy, scope?.task.isLock == true else { return false }
            return ride.phase == .idle
                || (ride.phase == .active && snapshot.videoState == .running
                    && snapshot.projectionActive && snapshot.phase == .ready)
        }

        func lockMarker(with snapshot: DashConnectionSnapshot) {
            guard canMarkLock(with: snapshot) else { return }
            recorder?.record(.locking, source: .operator)
        }
        func scene(active: Bool) { recorder?.record(active ? .foreground : .background) }
        func scenePhase(_ phase: String) {
            recorder?.record(.scenePhase, details: .init(codes: ["phase": phase]))
        }

        func wan(sim: SIM) {
            guard !busy, sim != .unknown, probe == nil, let scope, scope.task == .recovery, let recorder else { return }
            probing = true
            probe = Task {
                let result = await AcceptanceWAN().run(simAvailable: sim == .available)
                if !Task.isCancelled {
                    recorder.record(.wan, details: .init(wan: result), scope: scope)
                    await refresh()
                }
                probing = false
                probe = nil
            }
        }

        func canStartRide(with snapshot: DashConnectionSnapshot) -> Bool {
            !busy && !videoBusy && !requestedTestVideo && scope?.task.isLock == true && ride.canStart(with: snapshot)
        }

        func startRide(with snapshot: DashConnectionSnapshot, map: Bool = false, probeClear: Bool = false) {
            guard canStartRide(with: snapshot), let scope else { return }
            ride.startForAcceptance(scope, softwareEncoder: softwareEncoder, map: map, probeClear: probeClear)
        }

        func setSoftwareEncoder(_ enabled: Bool) {
            guard canChangeEncoder else { return }
            softwareEncoder = enabled
        }

        func live() {
            startVideo { [connection, renderer, softwareEncoder] in
                try await connection.startAcceptanceLive(renderer, softwareEncoder: softwareEncoder)
            }
        }

        func fixture() {
            startVideo { [connection] in
                let fixture = try await Task { @concurrent in try AcceptanceFixture.load() }.value
                try Task.checkCancellation()
                try await connection.startAcceptanceFixture(fixture)
            }
        }

        func stopVideo() async {
            guard !busy, !videoStopping else { return }
            videoStopping = true
            defer { videoStopping = false }
            if ride.phase != .idle {
                ride.stop()
                await ride.waitUntilStopped()
            } else {
                videoAction?.cancel()
                await connection.stopProjection()
                await videoAction?.value
                requestedTestVideo = false
            }
            await refresh()
        }

        func setScene(_ scene: AcceptanceLiveSource.Scene) {
            guard !busy, ride.phase == .idle, activeRun != nil else { return }
            renderer.setScene(scene)
            recorder?.record(
                .sceneRequested, details: .init(codes: ["scene": String(describing: scene)]), source: .operator)
        }

        func setMoving(_ moving: Bool) {
            guard !busy, ride.phase == .idle, activeRun != nil else { return }
            self.moving = moving
            renderer.setMoving(moving)
            recorder?.record(.sceneRequested, details: .init(counts: ["speedMS": moving ? 2 : 0]), source: .operator)
        }

        func media(_ cover: AcceptanceCover?) async {
            guard !busy, let recorder else { return }
            do { try await connection.updateMedia(cover?.media()) } catch {
                recorder.record(.stimulusError, details: .init(codes: ["reason": "jpegGeneration"]))
            }
            await refresh()
        }

        func finish() async {
            guard !busy, let id = activeRun else { return }
            busy = true
            shuttingDown = true
            await shutdown()
            do { try await journal.finish(.init(runID: id, event: AcceptanceJournal.finishedEvent)) } catch {
                errorMessage()
            }
            activeRun = nil
            current = nil
            scope = nil
            await loadHistory()
            shuttingDown = false
            busy = false
        }

        func export(_ id: UUID) async {
            guard !busy else { return }
            busy = true
            defer { busy = false }
            do { share = Share(files: try await journal.export(runID: id, report: AcceptanceReport.render)) } catch {
                self.error = "Не удалось подготовить файлы для экспорта."
            }
        }

        private func startVideo(_ start: @escaping @Sendable () async throws -> Void) {
            guard !busy, !videoBusy, ride.phase == .idle, let recorder else { return }
            requestedTestVideo = true
            error = nil
            let scope = scope
            videoAction = Task {
                do { try await start() } catch {
                    if !(error is CancellationError) {
                        let code = error as? AcceptanceStimulusError
                        recorder.record(
                            .stimulusError,
                            details: .init(codes: ["reason": code.map(String.init(describing:)) ?? "projectionStart"]),
                            scope: scope)
                        self.error =
                            code.map { "Эталон H.264: \($0.localizedDescription)" }
                            ?? (error as? DashVideoError)?.localizedDescription
                            ?? "Не удалось запустить проекцию. Проверьте K1G ready."
                    }
                }
                await refresh()
                videoAction = nil
            }
        }

        private func shutdown() async {
            probe?.cancel()
            videoAction?.cancel()
            ride.stop(reason: .finish)
            await ride.waitUntilStopped()
            if requestedTestVideo { await connection.stopProjection() }
            await probe?.value
            await videoAction?.value
            await connection.setAcceptance(nil)
            ride.setAcceptance(nil)
            recorder?.seal()
            recorder = nil
            requestedTestVideo = false
            softwareEncoder = false
        }

        private func storageFailed() async {
            errorMessage()
            guard !shuttingDown, activeRun != nil else { return }
            shuttingDown = true
            busy = true
            recorder?.seal()
            await shutdown()
            activeRun = nil
            current = nil
            scope = nil
            await loadHistory()
            shuttingDown = false
            busy = false
        }

        private func errorMessage() { error = "Ошибка журнала. Этот прогон не подтверждает аппаратный результат." }

        private func trimmed(_ value: String) -> String {
            String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_500))
        }
    }
#endif
