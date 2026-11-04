import Foundation
import Network
import NetworkExtension

/// System Wi-Fi association is not proof that the accessory answered K1G.
actor DashWiFi {
    private var applying: Task<Void, Error>?
    private var applyID: UUID?
    private var monitor: NWPathMonitor?
    private var interfaceNames: [String] = []
    private var pathRevision: UInt64 = 0

    func join(ssid: String, password: String) async throws {
        // NEHotspotConfiguration cannot cancel a displayed system prompt. Let it finish
        // before issuing another prompt, even if the caller has already disconnected.
        while let applying {
            let previousID = applyID
            _ = await applying.result
            if applyID == previousID {
                self.applying = nil
                applyID = nil
            }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        let id = UUID()
        let operation = Task {
            let configuration: NEHotspotConfiguration
            if password.isEmpty {
                configuration = NEHotspotConfiguration(ssid: ssid)
            } else {
                configuration = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
            }
            configuration.joinOnce = false
            do {
                try await NEHotspotConfigurationManager.shared.apply(configuration)
            } catch {
                let value = error as NSError
                if value.domain == NEHotspotConfigurationErrorDomain,
                    value.code == NEHotspotConfigurationError.alreadyAssociated.rawValue
                {
                    return
                }
                if value.domain == NEHotspotConfigurationErrorDomain,
                    value.code == NEHotspotConfigurationError.userDenied.rawValue
                {
                    throw DashWiFiError.userDenied
                }
                if value.domain == NEHotspotConfigurationErrorDomain,
                    value.code == NEHotspotConfigurationError.applicationIsNotInForeground.rawValue
                {
                    throw DashWiFiError.foregroundRequired
                }
                // Do not put credentials or system error userInfo into UI/diagnostics.
                throw DashWiFiError.configurationFailed(code: value.code)
            }
        }
        applyID = id
        applying = operation
        let result = await operation.result
        if applyID == id {
            applying = nil
            applyID = nil
        }
        try Task.checkCancellation()
        try result.get()
    }

    func startMonitoring() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            let names = path.availableInterfaces.filter { $0.type == .wifi }.map(\.name)
            Task { await self?.updateInterfaces(names) }
        }
        self.monitor = monitor
        monitor.start(queue: DispatchQueue(label: "io.github.rpg18.snatchdash.wifi"))
    }

    private func updateInterfaces(_ names: [String]) {
        pathRevision &+= 1
        interfaceNames = names
    }

    func currentLink(ssid: String) async throws -> DashLink? {
        startMonitoring()
        let names = interfaceNames
        let revision = pathRevision
        let network = await NEHotspotNetwork.fetchCurrent()
        try Task.checkCancellation()
        guard network?.ssid == ssid, names == interfaceNames, revision == pathRevision else { return nil }
        // Only consider interface identities supplied by the Wi-Fi path monitor.
        for name in names {
            if let link = try? DashLink.discover(interfaceName: name, ssid: ssid) {
                return link
            }
        }
        return nil
    }

    func stopMonitoring() {
        monitor?.cancel()
        monitor = nil
        interfaceNames = []
        pathRevision &+= 1
        // Do not removeConfiguration: stopping K1G is not forgetting the network.
    }
}

enum DashWiFiError: Error, LocalizedError, Sendable, Equatable {
    case userDenied
    case foregroundRequired
    case configurationFailed(code: Int)
    case invalidSSID
    case deadlineExceeded
    case retryBudgetExceeded

    var errorDescription: String? {
        switch self {
        case .userDenied: "Подключение к Wi-Fi отклонено. Повторите подключение, когда будете готовы."
        case .foregroundRequired: "Откройте приложение, чтобы подтвердить подключение к Wi-Fi."
        case .configurationFailed(let code):
            "Не удалось применить Wi-Fi-конфигурацию (код \(code)). Проверьте сеть и пароль."
        case .invalidSSID: "Укажите точный SSID сети дэша (от 1 до 32 байт UTF-8)."
        case .deadlineExceeded: "Сеть или дэш не ответили за 120 секунд. Повторите подключение."
        case .retryBudgetExceeded: "Дэш не удерживает соединение. Автоматические попытки остановлены."
        }
    }
}
