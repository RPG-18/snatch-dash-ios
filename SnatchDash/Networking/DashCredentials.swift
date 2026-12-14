import Foundation
import Security

struct DashCredentials {
    struct Value: Codable, Equatable {
        let ssid: String
        let password: String
    }

    enum StorageError: Error {
        case keychain(OSStatus)
        case invalidData
    }

    private let service: String

    init(service: String = "io.github.rpg18.snatchdash.wifi") {
        self.service = service
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "dash",
        ]
    }

    func load() throws -> Value? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StorageError.keychain(status) }
        guard let data = result as? Data, let value = try? JSONDecoder().decode(Value.self, from: data) else {
            throw StorageError.invalidData
        }
        return value
    }

    func save(_ value: Value) throws {
        let data = try JSONEncoder().encode(value)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw StorageError.keychain(status) }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StorageError.keychain(status)
        }
    }
}
