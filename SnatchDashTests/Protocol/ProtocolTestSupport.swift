import Foundation
import Testing
@testable import SnatchDash

extension Data {
    init(testHex: String) {
        let compact = testHex.filter { !$0.isWhitespace }
        precondition(compact.count.isMultiple(of: 2))
        var bytes = [UInt8]()
        bytes.reserveCapacity(compact.count / 2)
        var index = compact.startIndex
        while index < compact.endIndex {
            let next = compact.index(index, offsetBy: 2)
            bytes.append(UInt8(compact[index..<next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }

    var testHex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

func incomingPacket(_ tlvs: [(UInt8, UInt8, Data)]) -> Data {
    let size = 8 + tlvs.reduce(0) { $0 + 4 + $1.2.count }
    precondition(size <= Int(UInt16.max))
    var data = Data([
        UInt8(size >> 8), UInt8(size & 0xFF),
        UInt8(tlvs.count >> 8), UInt8(tlvs.count & 0xFF),
        0, 0, 0, 0,
    ])
    for (type, subtype, value) in tlvs {
        data.append(type)
        data.append(subtype)
        data.append(UInt8(value.count >> 8))
        data.append(UInt8(value.count & 0xFF))
        data.append(value)
    }
    return data
}

enum ProtocolTestError: Error {
    case unexpectedAuthEvent
    case securityFailure
    case malformedDER
}

func requireKeyResponse(_ event: K1GAuthEvent) throws -> K1GAuthKeyResponse {
    guard case let .sendKey(response) = event else {
        Issue.record("Expected auth key response, got \(event)")
        throw ProtocolTestError.unexpectedAuthEvent
    }
    return response
}
