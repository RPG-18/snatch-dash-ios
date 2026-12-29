import Foundation
import Observation

@MainActor
@Observable
final class DashConnectionModel {
    var ssid = "" {
        didSet {
            if let passwordSSID, ssid != passwordSSID { password = "" }
        }
    }
    var password = "" {
        didSet { passwordSSID = nil }
    }
    private(set) var snapshot = DashConnectionSnapshot()
    private(set) var hasSavedCredentials = false
    private(set) var credentialNotice: String?
    @ObservationIgnored private let connection: DashConnection
    @ObservationIgnored private let credentials: DashCredentials
    @ObservationIgnored private var passwordSSID: String?
    private var pendingConnection: (id: UUID, credentials: DashCredentials.Value)?
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var action: Task<Void, Never>?
    @ObservationIgnored private var activityRevision = 0
    @ObservationIgnored let ride: DashRide
    #if DEBUG
        @ObservationIgnored let acceptance: AcceptanceRunModel
    #endif

    init(connection supplied: DashConnection? = nil, credentials: DashCredentials = DashCredentials()) {
        self.credentials = credentials
        let mapDirectory = URL.documentsDirectory.appending(path: "maps")
        #if DEBUG
            let standRequested = ProcessInfo.processInfo.arguments.contains("--ride-diagnostic-stand")
            let stand = supplied == nil && standRequested ? RideDiagnosticStand() : nil
            let connection =
                supplied ?? (stand == nil ? DashConnection(services: .live()) : RideDiagnosticStand.connection())
            self.connection = connection
            if let stand {
                ride = DashRide(
                    connection: connection, makeLocation: { stand },
                    makeNavigation: { RideNavigation(voiceObserver: $0, provider: RideDiagnosticStand.routes) })
            } else {
                ride = DashRide(connection: connection, mapDirectory: mapDirectory)
            }
            acceptance = AcceptanceRunModel(connection: connection, ride: ride, stand: stand)
            if stand != nil {
                ssid = RideDiagnosticStand.name
            } else {
                loadCredentials()
            }
        #else
            let connection = supplied ?? DashConnection(services: .live())
            self.connection = connection
            ride = DashRide(connection: connection, mapDirectory: mapDirectory)
            loadCredentials()
        #endif
        observation = Task { [weak self, connection] in
            let updates = await connection.updates()
            for await value in updates {
                guard !Task.isCancelled, let self else { break }
                self.consume(value)
            }
        }
    }

    var usesDiagnosticStand: Bool {
        #if DEBUG
            acceptance.stand != nil
        #else
            false
        #endif
    }

    private func loadCredentials() {
        do {
            if let saved = try credentials.load() {
                ssid = saved.ssid
                password = saved.password
                passwordSSID = saved.ssid
                hasSavedCredentials = true
            }
        } catch {
            credentialNotice = Self.credentialError(error)
        }
    }

    deinit { observation?.cancel() }

    var canConnect: Bool { pendingConnection == nil && (snapshot.phase == .idle || snapshot.phase == .failed) }

    var videoStatus: String {
        switch snapshot.videoState {
        case .stopped: "Источник видео не подключён"
        case .preparing: "Подготовка видеопроизводителя"
        case .running: "Видеопроизводитель работает; изображение на дэше проверяется отдельно"
        case .stopping: "Остановка видеопроизводителя"
        case .failed(let reason): "Ошибка видео: \(reason)"
        }
    }

    func connect() {
        guard canConnect else { return }
        let submitted = DashCredentials.Value(ssid: ssid, password: password)
        let id = UUID()
        passwordSSID = submitted.ssid
        pendingConnection = (id, submitted)
        let preceding = action
        action = Task { [weak self, connection] in
            await preceding?.value
            await connection.connect(ssid: submitted.ssid, password: submitted.password, requestID: id)
            let current = await connection.currentSnapshot()
            guard let self else { return }
            self.consume(current)
            // An invalid or already-owned request may return without publishing this ID.
            if self.pendingConnection?.id == id, self.snapshot.requestID != id {
                self.pendingConnection = nil
            }
        }
    }

    private func consume(_ value: DashConnectionSnapshot) {
        // A foreground validation can read a newer snapshot before the stream delivers it.
        guard value.publication > snapshot.publication else { return }
        snapshot = value
        ride.update(value)
        persistCredentialsIfReady(value)
    }

    private func persistCredentialsIfReady(_ value: DashConnectionSnapshot) {
        guard let pendingConnection, value.requestID == pendingConnection.id else { return }
        if value.phase == .failed {
            self.pendingConnection = nil
            return
        }
        guard value.phase == .ready else { return }
        self.pendingConnection = nil
        guard !usesDiagnosticStand else { return }
        do {
            try credentials.save(pendingConnection.credentials)
            hasSavedCredentials = true
            credentialNotice = nil
        } catch {
            credentialNotice = Self.credentialError(error)
        }
    }

    private static func credentialError(_ error: any Error) -> String {
        if case .keychain(let status) = error as? DashCredentials.StorageError {
            return "Не удалось получить или сохранить пароль (Keychain: \(status))."
        }
        return "Не удалось прочитать сохранённые данные подключения."
    }

    func forgetCredentials() {
        guard canConnect else { return }
        do {
            try credentials.delete()
            hasSavedCredentials = false
            credentialNotice = nil
            ssid = ""
            password = ""
        } catch {
            credentialNotice = Self.credentialError(error)
        }
    }

    func disconnect() {
        ride.stop(reason: .disconnect)
        pendingConnection = nil
        let preceding = action
        action = Task { [connection, ride] in
            await preceding?.value
            await ride.waitUntilStopped()
            await connection.disconnect()
        }
    }

    func setForeground(_ active: Bool) {
        activityRevision &+= 1
        let revision = activityRevision
        if !active { ride.setForeground(false) }
        let preceding = action
        action = Task { [weak self, connection] in
            await preceding?.value
            await connection.setForeground(active)
            guard active else { return }
            let current = await connection.currentSnapshot()
            guard let self, self.activityRevision == revision else { return }
            self.consume(current)
            self.ride.setForeground(true)
        }
    }
}
