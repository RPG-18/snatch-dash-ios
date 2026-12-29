import CommonCrypto
import Foundation
import Security

struct K1GAuthKeyResponse: Sendable, Equatable {
    let ciphertext: Data
    fileprivate let attempt: UInt64
}

enum K1GAuthEvent: Sendable, Equatable {
    case sendKey(K1GAuthKeyResponse)
    case confirmed
    case rejected
    case none
}

enum K1GAuthError: Error, Sendable, Equatable {
    case invalidRandomKeyLength(Int)
    case invalidPublicKey
    case publicKeyImportFailed(Int)
    case unsupportedRSAAlgorithm
    case rsaEncryptionFailed(Int)
    case staleKeyResponse
    case missingSessionKey
    case malformedIdentityCiphertext(Int)
    case aesDecryptionFailed(Int32)
    case invalidIdentityUTF8
    case randomGenerationFailed(Int32)
}

struct K1GAuth: Sendable {
    private static let sessionKeySize = 32
    private static let maximumSSIDBytes = 85

    let ssid: String
    private let randomKey: @Sendable () throws -> Data

    private(set) var hasReceivedKeyPart = false
    private(set) var sessionKey: Data?

    private var modulus: Data?
    private var exponent: Data?
    private var pendingResponse: K1GAuthKeyResponse?
    private var keySent = false
    private(set) var confirmed = false
    private var attempt: UInt64 = 0

    var successEligibleAttempt: UInt64? {
        keySent && !confirmed ? attempt : nil
    }

    init(
        ssid: String,
        randomKey: @escaping @Sendable () throws -> Data = K1GCrypto.secureRandomKey
    ) {
        self.ssid = ssid
        self.randomKey = randomKey
    }

    mutating func ingest(_ message: K1GMessage) throws -> K1GAuthEvent {
        switch message {
        case let .authModulus(value):
            hasReceivedKeyPart = true
            guard pendingResponse == nil else { return .none }
            modulus = value
        case let .authExponent(value):
            hasReceivedKeyPart = true
            guard pendingResponse == nil else { return .none }
            exponent = value
        case let .authResult(accepted):
            if accepted {
                guard keySent, !confirmed else { return .none }
                confirmed = true
                return .confirmed
            }
            return .rejected
        default:
            return .none
        }

        guard pendingResponse == nil, let modulus, let exponent else { return .none }
        let key = try randomKey()
        guard key.count == Self.sessionKeySize else {
            throw K1GAuthError.invalidRandomKeyLength(key.count)
        }
        let ciphertext = try K1GCrypto.encryptSessionKey(
            ssid: ssid,
            sessionKey: key,
            modulus: modulus,
            exponent: exponent,
            maximumSSIDBytes: Self.maximumSSIDBytes
        )
        let response = K1GAuthKeyResponse(ciphertext: ciphertext, attempt: attempt)
        sessionKey = key
        pendingResponse = response
        return .sendKey(response)
    }

    mutating func markKeySent(_ response: K1GAuthKeyResponse) throws {
        guard response.attempt == attempt, pendingResponse == response else {
            throw K1GAuthError.staleKeyResponse
        }
        keySent = true
    }

    mutating func reset() {
        if let count = sessionKey?.count {
            sessionKey?.resetBytes(in: 0..<count)
        }
        sessionKey = nil
        modulus = nil
        exponent = nil
        pendingResponse = nil
        keySent = false
        confirmed = false
        attempt &+= 1
    }

    func decryptIdentity(_ value: Data) throws -> Data {
        guard let sessionKey else { throw K1GAuthError.missingSessionKey }
        return try K1GCrypto.decryptIdentity(value, key: sessionKey)
    }

    func decryptIdentityString(_ value: Data) throws -> String {
        let plaintext = try decryptIdentity(value)
        guard let string = String(data: plaintext, encoding: .utf8) else {
            throw K1GAuthError.invalidIdentityUTF8
        }
        return string
    }
}

enum K1GCrypto {
    static func secureRandomKey() throws -> Data {
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw K1GAuthError.randomGenerationFailed(status)
        }
        return key
    }

    static func encryptSessionKey(
        ssid: String,
        sessionKey: Data,
        modulus: Data,
        exponent: Data,
        maximumSSIDBytes: Int = 85
    ) throws -> Data {
        guard sessionKey.count == kCCKeySizeAES256 else {
            throw K1GAuthError.invalidRandomKeyLength(sessionKey.count)
        }
        let der = try rsaPublicKeyDER(modulus: modulus, exponent: exponent)
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 1_024,
        ]
        var importError: Unmanaged<CFError>?
        guard
            let publicKey = SecKeyCreateWithData(
                der as CFData,
                attributes as CFDictionary,
                &importError
            )
        else {
            throw K1GAuthError.publicKeyImportFailed(takeErrorCode(&importError))
        }
        guard SecKeyGetBlockSize(publicKey) == 128 else {
            throw K1GAuthError.invalidPublicKey
        }
        guard SecKeyIsAlgorithmSupported(publicKey, .encrypt, .rsaEncryptionPKCS1) else {
            throw K1GAuthError.unsupportedRSAAlgorithm
        }

        var plaintext = Data(capacity: maximumSSIDBytes + sessionKey.count)
        plaintext.append(contentsOf: ssid.utf8.prefix(maximumSSIDBytes))
        plaintext.append(sessionKey)
        let plaintextCount = plaintext.count
        defer { plaintext.resetBytes(in: 0..<plaintextCount) }

        var encryptionError: Unmanaged<CFError>?
        guard
            let encrypted = SecKeyCreateEncryptedData(
                publicKey,
                .rsaEncryptionPKCS1,
                plaintext as CFData,
                &encryptionError
            ) as Data?
        else {
            throw K1GAuthError.rsaEncryptionFailed(takeErrorCode(&encryptionError))
        }
        guard encrypted.count == 128 else { throw K1GAuthError.invalidPublicKey }
        return encrypted
    }

    static func decryptIdentity(_ value: Data, key: Data) throws -> Data {
        guard key.count == kCCKeySizeAES256 else {
            throw K1GAuthError.invalidRandomKeyLength(key.count)
        }
        guard value.count >= kCCBlockSizeAES128 * 2 else {
            throw K1GAuthError.malformedIdentityCiphertext(value.count)
        }
        let encryptedCount = value.count - kCCBlockSizeAES128
        guard encryptedCount.isMultiple(of: kCCBlockSizeAES128) else {
            throw K1GAuthError.malformedIdentityCiphertext(value.count)
        }

        let iv = value.prefix(kCCBlockSizeAES128)
        let encrypted = value.dropFirst(kCCBlockSizeAES128)
        var output = Data(count: encryptedCount)
        var moved = 0
        let status: CCCryptorStatus = output.withUnsafeMutableBytes { outputBuffer in
            key.withUnsafeBytes { keyBuffer in
                iv.withUnsafeBytes { ivBuffer in
                    encrypted.withUnsafeBytes { encryptedBuffer in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0),
                            keyBuffer.baseAddress,
                            keyBuffer.count,
                            ivBuffer.baseAddress,
                            encryptedBuffer.baseAddress,
                            encryptedBuffer.count,
                            outputBuffer.baseAddress,
                            outputBuffer.count,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            output.resetBytes(in: 0..<encryptedCount)
            throw K1GAuthError.aesDecryptionFailed(status)
        }
        // CommonCrypto can return a full block without an error for invalid PKCS7.
        // Decrypt CBC without unpadding and validate every padding byte ourselves.
        let paddingCount = Int(output[encryptedCount - 1])
        var invalidPadding: UInt8 = moved == encryptedCount ? 0 : 1
        if (1...kCCBlockSizeAES128).contains(paddingCount) {
            for index in (encryptedCount - paddingCount)..<encryptedCount {
                invalidPadding |= output[index] ^ UInt8(paddingCount)
            }
        } else {
            invalidPadding = 1
        }
        guard invalidPadding == 0 else {
            output.resetBytes(in: 0..<encryptedCount)
            throw K1GAuthError.aesDecryptionFailed(CCCryptorStatus(kCCDecodeError))
        }
        output.removeLast(paddingCount)
        return output
    }

    static func rsaPublicKeyDER(modulus: Data, exponent: Data) throws -> Data {
        let modulus = try derInteger(modulus)
        let exponent = try derInteger(exponent)
        var body = Data(capacity: modulus.count + exponent.count)
        body.append(modulus)
        body.append(exponent)

        var result = Data([0x30])
        result.append(derLength(body.count))
        result.append(body)
        return result
    }

    private static func derInteger(_ unsignedBytes: Data) throws -> Data {
        guard let firstNonzero = unsignedBytes.firstIndex(where: { $0 != 0 }) else {
            throw K1GAuthError.invalidPublicKey
        }
        var body = Data(unsignedBytes[firstNonzero...])
        if body[body.startIndex] & 0x80 != 0 {
            body.insert(0, at: body.startIndex)
        }
        var result = Data([0x02])
        result.append(derLength(body.count))
        result.append(body)
        return result
    }

    private static func derLength(_ length: Int) -> Data {
        if length < 0x80 { return Data([UInt8(length)]) }
        var value = length
        var bytes = [UInt8]()
        while value > 0 {
            bytes.append(UInt8(value & 0xFF))
            value >>= 8
        }
        bytes.reverse()
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    private static func takeErrorCode(_ error: inout Unmanaged<CFError>?) -> Int {
        guard let error else { return Int(errSecInternalError) }
        return CFErrorGetCode(error.takeRetainedValue())
    }
}
