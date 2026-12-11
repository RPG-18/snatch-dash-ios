import Foundation
import Observation

@MainActor
@Observable
final class DashConnectionModel {
    var ssid = ""
    var password = ""
    private(set) var snapshot = DashConnectionSnapshot()
    @ObservationIgnored private let connection: DashConnection
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var action: Task<Void, Never>?
    #if DEBUG
        @ObservationIgnored let acceptance: AcceptanceRunModel
    #endif

    init(connection: DashConnection = DashConnection(services: .live())) {
        self.connection = connection
        #if DEBUG
            acceptance = AcceptanceRunModel(connection: connection)
        #endif
        observation = Task { [weak self, connection] in
            let updates = await connection.updates()
            for await value in updates {
                guard !Task.isCancelled else { break }
                self?.snapshot = value
            }
        }
    }

    deinit { observation?.cancel() }

    var canConnect: Bool { snapshot.phase == .idle || snapshot.phase == .failed }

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
        let target = ssid
        let secret = password
        password = ""
        let preceding = action
        action = Task { [connection] in
            await preceding?.value
            await connection.connect(ssid: target, password: secret)
        }
    }

    func disconnect() {
        let preceding = action
        action = Task { [connection] in
            await preceding?.value
            await connection.disconnect()
        }
    }

    func setForeground(_ active: Bool) {
        let preceding = action
        action = Task { [connection] in
            await preceding?.value
            await connection.setForeground(active)
        }
    }
}
