import Darwin
import Foundation

struct DashLink: Sendable, Equatable {
    let ssid: String
    let interfaceName: String
    let interfaceIndex: UInt32
    let address: String
    let netmask: String
    let broadcast: String

    private let addressValue: UInt32
    private let netmaskValue: UInt32

    init(
        ssid: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        address: String,
        netmask: String
    ) throws {
        guard !ssid.isEmpty else {
            throw DashLinkError.emptySSID
        }
        guard !interfaceName.isEmpty, interfaceIndex != 0 else {
            throw DashLinkError.invalidInterface(interfaceName)
        }

        let addressValue = try IPv4Address.parse(address)
        let netmaskValue = try IPv4Address.parse(netmask)
        let broadcastValue = try Self.validate(address: addressValue, netmask: netmaskValue)

        self.ssid = ssid
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.address = IPv4Address.format(addressValue)
        self.netmask = IPv4Address.format(netmaskValue)
        broadcast = IPv4Address.format(broadcastValue)
        self.addressValue = addressValue
        self.netmaskValue = netmaskValue
    }

    init(
        ssid: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        address: String,
        netmask: String,
        broadcast: String
    ) throws {
        try self.init(
            ssid: ssid,
            interfaceName: interfaceName,
            interfaceIndex: interfaceIndex,
            address: address,
            netmask: netmask
        )
        let suppliedBroadcast = try IPv4Address.parse(broadcast)
        guard try suppliedBroadcast == IPv4Address.parse(self.broadcast) else {
            throw DashLinkError.inconsistentBroadcast(
                expected: self.broadcast,
                actual: IPv4Address.format(suppliedBroadcast)
            )
        }
    }

    func contains(address: String) -> Bool {
        guard let candidate = try? IPv4Address.parse(address) else {
            return false
        }
        return candidate & netmaskValue == addressValue & netmaskValue
    }

    static func discover(interfaceName: String, ssid: String) throws -> DashLink {
        guard !interfaceName.isEmpty else {
            throw DashLinkError.invalidInterface(interfaceName)
        }

        let interfaceIndex = if_nametoindex(interfaceName)
        guard interfaceIndex != 0 else {
            throw DashLinkError.interfaceNotFound(interfaceName)
        }

        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else {
            throw DashLinkError.systemCall(operation: "getifaddrs", code: errno)
        }
        defer { freeifaddrs(first) }

        var candidateError: DashLinkError?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let interface = current.pointee
            defer { cursor = interface.ifa_next }

            guard String(cString: interface.ifa_name) == interfaceName,
                interface.ifa_flags & UInt32(IFF_UP) != 0,
                interface.ifa_flags & UInt32(IFF_BROADCAST) != 0,
                interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                let socketAddress = interface.ifa_addr,
                Int32(socketAddress.pointee.sa_family) == AF_INET,
                let socketNetmask = interface.ifa_netmask
            else {
                continue
            }

            let address = IPv4Address.value(from: socketAddress)
            let netmask = IPv4Address.value(from: socketNetmask)
            do {
                return try DashLink(
                    ssid: ssid,
                    interfaceName: interfaceName,
                    interfaceIndex: interfaceIndex,
                    address: IPv4Address.format(address),
                    netmask: IPv4Address.format(netmask)
                )
            } catch let error as DashLinkError {
                candidateError = error
            }
        }

        if let candidateError {
            throw candidateError
        }
        throw DashLinkError.ipv4Unavailable(interfaceName)
    }

    private static func validate(address: UInt32, netmask: UInt32) throws -> UInt32 {
        let invertedMask = ~netmask
        guard netmask != 0, invertedMask & (invertedMask &+ 1) == 0 else {
            throw DashLinkError.noncontiguousNetmask(IPv4Address.format(netmask))
        }

        let prefixLength = netmask.nonzeroBitCount
        guard (8...30).contains(prefixLength) else {
            throw DashLinkError.unsupportedPrefix(prefixLength)
        }
        guard address & 0xFFFF_0000 != 0xA9FE_0000 else {
            throw DashLinkError.linkLocalAddress(IPv4Address.format(address))
        }

        let firstOctet = address >> 24
        guard firstOctet != 0, firstOctet < 224 else {
            throw DashLinkError.unsupportedAddress(IPv4Address.format(address))
        }

        let hostBits = address & invertedMask
        guard hostBits != 0, hostBits != invertedMask else {
            throw DashLinkError.unsupportedAddress(IPv4Address.format(address))
        }
        return address | invertedMask
    }
}

enum DashLinkError: Error, Sendable, Equatable {
    case emptySSID
    case invalidInterface(String)
    case interfaceNotFound(String)
    case ipv4Unavailable(String)
    case invalidIPv4(String)
    case noncontiguousNetmask(String)
    case unsupportedPrefix(Int)
    case linkLocalAddress(String)
    case unsupportedAddress(String)
    case inconsistentBroadcast(expected: String, actual: String)
    case systemCall(operation: String, code: Int32)
}

extension DashLinkError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .emptySSID:
            "SSID дэша не задан."
        case let .invalidInterface(name):
            "Некорректный сетевой интерфейс «\(name)»."
        case let .interfaceNotFound(name):
            "Сетевой интерфейс «\(name)» больше недоступен."
        case let .ipv4Unavailable(name):
            "Интерфейс «\(name)» не имеет пригодного IPv4-адреса."
        case let .invalidIPv4(address):
            "Некорректный IPv4-адрес «\(address)»."
        case let .noncontiguousNetmask(netmask):
            "Некорректная маска IPv4 «\(netmask)»."
        case let .unsupportedPrefix(prefix):
            "Подсеть /\(prefix) не имеет пригодного directed broadcast."
        case let .linkLocalAddress(address):
            "Адрес \(address) является link-local; DHCP дэша ещё не готов."
        case let .unsupportedAddress(address):
            "IPv4-адрес \(address) непригоден для связи с дэшем."
        case let .inconsistentBroadcast(expected, actual):
            "Broadcast \(actual) не соответствует выбранной подсети; ожидается \(expected)."
        case let .systemCall(operation, code):
            "Не удалось определить адреса интерфейса: \(operation), errno \(code) (\(String(cString: strerror(code))))."
        }
    }
}

private enum IPv4Address {
    static func parse(_ string: String) throws -> UInt32 {
        var address = in_addr()
        guard string.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
            throw DashLinkError.invalidIPv4(string)
        }
        return UInt32(bigEndian: address.s_addr)
    }

    static func format(_ value: UInt32) -> String {
        var address = in_addr(s_addr: value.bigEndian)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let result = withUnsafePointer(to: &address) { pointer in
            inet_ntop(AF_INET, pointer, &buffer, socklen_t(INET_ADDRSTRLEN))
        }
        precondition(result != nil)
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    static func value(from socketAddress: UnsafePointer<sockaddr>) -> UInt32 {
        let address = UnsafeRawPointer(socketAddress)
            .assumingMemoryBound(to: sockaddr_in.self)
            .pointee
            .sin_addr
        return UInt32(bigEndian: address.s_addr)
    }
}
