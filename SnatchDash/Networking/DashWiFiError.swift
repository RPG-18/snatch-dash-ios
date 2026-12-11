import Foundation

// Shared by connection lifecycle and the platform Wi-Fi adapter.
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
