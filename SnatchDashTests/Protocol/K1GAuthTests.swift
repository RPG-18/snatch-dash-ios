import Foundation
import Security
import Testing
@testable import SnatchDash

@Suite("K1G authentication and cryptography")
struct K1GAuthTests {
    @Test("RSA parts work in either order and confirmation waits for send", arguments: [false, true])
    func keyOrderAndSendGate(exponentFirst: Bool) throws {
        let keys = try TestRSAKeyPair()
        let sessionKey = Data((0..<32).map(UInt8.init))
        var auth = K1GAuth(ssid: "TRIPPER_1234", randomKey: { sessionKey })
        let first: K1GMessage = exponentFirst ? .authExponent(keys.exponent) : .authModulus(keys.modulus)
        let second: K1GMessage = exponentFirst ? .authModulus(keys.modulus) : .authExponent(keys.exponent)

        #expect(try auth.ingest(first) == .none)
        #expect(auth.hasReceivedKeyPart)
        #expect(try auth.ingest(first) == .none, "duplicate first half must not emit a key")
        let response = try requireKeyResponse(try auth.ingest(second))
        #expect(response.ciphertext.count == 128)
        #expect(try auth.ingest(second) == .none, "duplicate after response must not emit another key")

        let plaintext = try keys.decrypt(response.ciphertext)
        #expect(plaintext == Data("TRIPPER_1234".utf8) + sessionKey)
        #expect(auth.sessionKey == sessionKey)
        #expect(try auth.ingest(.authResult(accepted: true)) == .none)

        try auth.markKeySent(response)
        #expect(try auth.ingest(.authResult(accepted: true)) == .confirmed)
        #expect(try auth.ingest(.authResult(accepted: true)) == .none)
    }

    @Test("Reset clears secrets, retains sticky speech, and rejects stale completion")
    func reset() throws {
        let keys = try TestRSAKeyPair()
        let generator = TestKeySequence([
            Data(repeating: 0x11, count: 32),
            Data(repeating: 0x22, count: 32),
        ])
        var auth = K1GAuth(ssid: "DASH", randomKey: { try generator.next() })

        #expect(try auth.ingest(.authModulus(keys.modulus)) == .none)
        let first = try requireKeyResponse(try auth.ingest(.authExponent(keys.exponent)))
        #expect(auth.sessionKey == Data(repeating: 0x11, count: 32))
        #expect(try auth.ingest(.authResult(accepted: false)) == .rejected)

        auth.reset()
        #expect(auth.sessionKey == nil)
        #expect(auth.hasReceivedKeyPart, "the 2-second auth nag remains stopped after rejection")
        #expect(throws: K1GAuthError.staleKeyResponse) { try auth.markKeySent(first) }
        #expect(throws: K1GAuthError.missingSessionKey) {
            try auth.decryptIdentity(Data(count: 32))
        }

        #expect(try auth.ingest(.authExponent(keys.exponent)) == .none)
        let second = try requireKeyResponse(try auth.ingest(.authModulus(keys.modulus)))
        #expect(auth.sessionKey == Data(repeating: 0x22, count: 32))
        #expect(try keys.decrypt(second.ciphertext) == Data("DASH".utf8) + Data(repeating: 0x22, count: 32))
    }

    @Test("RSA plaintext truncates SSID bytes to the PKCS1 capacity")
    func ssidBoundary() throws {
        let keys = try TestRSAKeyPair()
        let sessionKey = Data(repeating: 0xA5, count: 32)
        var auth = K1GAuth(ssid: String(repeating: "S", count: 86), randomKey: { sessionKey })
        #expect(try auth.ingest(.authModulus(keys.modulus)) == .none)
        let response = try requireKeyResponse(try auth.ingest(.authExponent(keys.exponent)))
        #expect(try keys.decrypt(response.ciphertext) == Data(repeating: 0x53, count: 85) + sessionKey)
    }

    @Test("PKCS1 public key DER treats modulus and exponent as unsigned integers")
    func rsaDER() throws {
        #expect(
            try K1GCrypto.rsaPublicKeyDER(
                modulus: Data([0x00, 0x80]),
                exponent: Data([0x01, 0x00, 0x01])
            ).testHex == "3009020200800203010001"
        )
    }

    @Test("Identity AES-256-CBC vector validates IV and PKCS7 padding")
    func aesIdentityVector() throws {
        // Independently generated with OpenSSL 3 `enc -aes-256-cbc`; IV is carried first.
        let key = Data(testHex: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
        let identity = Data(
            testHex:
                "101112131415161718191a1b1c1d1e1f" + "0e8db7f9c92f28e83a357476490ce939"
        )
        #expect(try K1GCrypto.decryptIdentity(identity, key: key) == Data("K1G identity".utf8))

        // Out-of-range length, zero length, and a mismatched non-final padding byte.
        for (index, mask) in [(15, UInt8(0x80)), (15, 0x04), (14, 0x01)] {
            var corruptPadding = identity
            corruptPadding[index] ^= mask
            #expect(throws: K1GAuthError.self) {
                try K1GCrypto.decryptIdentity(corruptPadding, key: key)
            }
        }
        #expect(throws: K1GAuthError.malformedIdentityCiphertext(17)) {
            try K1GCrypto.decryptIdentity(Data(count: 17), key: key)
        }
    }

    @Test("Random generator must provide exactly 32 bytes")
    func randomKeyLength() throws {
        let keys = try TestRSAKeyPair()
        var auth = K1GAuth(ssid: "DASH", randomKey: { Data(count: 31) })
        #expect(try auth.ingest(.authModulus(keys.modulus)) == .none)
        #expect(throws: K1GAuthError.invalidRandomKeyLength(31)) {
            try auth.ingest(.authExponent(keys.exponent))
        }
    }
}

private final class TestKeySequence: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [Data]

    init(_ keys: [Data]) {
        self.keys = keys.reversed()
    }

    func next() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard let key = keys.popLast() else { throw ProtocolTestError.securityFailure }
        return key
    }
}

private struct TestRSAKeyPair {
    let privateKey: SecKey
    let modulus: Data
    let exponent: Data

    init() throws {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 1_024,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false],
        ]
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
            let publicKey = SecKeyCopyPublicKey(privateKey),
            let external = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?
        else {
            throw ProtocolTestError.securityFailure
        }
        let parts = try Self.parsePublicKey(external)
        self.privateKey = privateKey
        modulus = parts.modulus
        exponent = parts.exponent
    }

    func decrypt(_ ciphertext: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard
            let plaintext = SecKeyCreateDecryptedData(
                privateKey,
                .rsaEncryptionPKCS1,
                ciphertext as CFData,
                &error
            ) as Data?
        else {
            throw ProtocolTestError.securityFailure
        }
        return plaintext
    }

    private static func parsePublicKey(_ der: Data) throws -> (modulus: Data, exponent: Data) {
        var offset = 0
        guard readByte(der, &offset) == 0x30 else { throw ProtocolTestError.malformedDER }
        let sequenceLength = try readLength(der, &offset)
        guard sequenceLength == der.count - offset else { throw ProtocolTestError.malformedDER }
        let modulus = try readInteger(der, &offset)
        let exponent = try readInteger(der, &offset)
        guard offset == der.count else { throw ProtocolTestError.malformedDER }
        return (stripSignByte(modulus), stripSignByte(exponent))
    }

    private static func readInteger(_ der: Data, _ offset: inout Int) throws -> Data {
        guard readByte(der, &offset) == 0x02 else { throw ProtocolTestError.malformedDER }
        let length = try readLength(der, &offset)
        guard length >= 1, offset <= der.count - length else { throw ProtocolTestError.malformedDER }
        defer { offset += length }
        return der.subdata(in: offset..<(offset + length))
    }

    private static func readLength(_ der: Data, _ offset: inout Int) throws -> Int {
        guard let first = readByte(der, &offset) else {
            throw ProtocolTestError.malformedDER
        }
        if first & 0x80 == 0 { return Int(first) }
        let count = Int(first & 0x7F)
        guard count > 0, count <= 4, offset <= der.count - count else {
            throw ProtocolTestError.malformedDER
        }
        var length = 0
        for _ in 0..<count {
            length = (length << 8) | Int(der[offset])
            offset += 1
        }
        return length
    }

    private static func readByte(_ der: Data, _ offset: inout Int) -> UInt8? {
        guard offset < der.count else { return nil }
        defer { offset += 1 }
        return der[offset]
    }

    private static func stripSignByte(_ integer: Data) -> Data {
        if integer.count > 1, integer.first == 0 { return Data(integer.dropFirst()) }
        return integer
    }
}
