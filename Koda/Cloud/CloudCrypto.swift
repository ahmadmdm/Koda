import CryptoKit
import Foundation
import Synchronization

/// The v1 suite (security.md section 2), on CryptoKit: SHA-256, HMAC-SHA-256, HKDF-SHA-256,
/// XChaCha20-Poly1305 (HChaCha20 here, then CryptoKit's ChaCha20-Poly1305), Ed25519 with the
/// checks of signatures.md, X25519, and HPKE base mode `DHKEM(X25519, HKDF-SHA256)`,
/// `HKDF-SHA256`, `ChaCha20Poly1305`. No key ever reaches a log.
nonisolated enum CloudCrypto {
    // MARK: Hashes

    static func sha256(_ parts: Data...) -> Data { sha256(parts) }

    static func sha256(_ parts: [Data]) -> Data {
        var h = SHA256()
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    /// `H(ctx(c) || parts)`.
    static func hashCtx(_ c: String, _ parts: Data...) -> Data { sha256([CloudBytes.ctx(c)] + parts) }

    /// `HMAC(K, c, x)` = HMAC-SHA-256 over `ctx(c) || x`.
    static func hmac(_ key: Data, _ c: String, _ parts: Data...) -> Data {
        var m = HMAC<SHA256>(key: SymmetricKey(data: key))
        m.update(data: CloudBytes.ctx(c))
        for p in parts { m.update(data: p) }
        return Data(m.finalize())
    }

    /// HKDF-SHA-256; an empty salt is HKDF's default (32 zero bytes, the same HMAC key).
    static func hkdf(_ ikm: Data, salt: Data = Data(), info: String, count: Int = 32) -> Data {
        hkdf(ikm, salt: salt, info: Data(info.utf8), count: count)
    }

    static func hkdf(_ ikm: Data, salt: Data, info: Data, count: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: info, outputByteCount: count)
        return key.withUnsafeBytes { Data($0) }
    }

    // MARK: XChaCha20-Poly1305

    private static func rotl(_ v: UInt32, _ n: UInt32) -> UInt32 { (v << n) | (v >> (32 - n)) }

    private static func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    }

    /// HChaCha20 (draft-irtf-cfrg-xchacha, section 2.2).
    static func hchacha20(key: Data, nonce: Data) -> Data {
        let k = [UInt8](key), n = [UInt8](nonce)
        var s: [UInt32] = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
        for i in 0..<8 { s.append(le32(k, 4 * i)) }
        for i in 0..<4 { s.append(le32(n, 4 * i)) }
        func qr(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            s[a] = s[a] &+ s[b]; s[d] ^= s[a]; s[d] = rotl(s[d], 16)
            s[c] = s[c] &+ s[d]; s[b] ^= s[c]; s[b] = rotl(s[b], 12)
            s[a] = s[a] &+ s[b]; s[d] ^= s[a]; s[d] = rotl(s[d], 8)
            s[c] = s[c] &+ s[d]; s[b] ^= s[c]; s[b] = rotl(s[b], 7)
        }
        for _ in 0..<10 {
            qr(0, 4, 8, 12); qr(1, 5, 9, 13); qr(2, 6, 10, 14); qr(3, 7, 11, 15)
            qr(0, 5, 10, 15); qr(1, 6, 11, 12); qr(2, 7, 8, 13); qr(3, 4, 9, 14)
        }
        var out = Data(capacity: 32)
        for w in [s[0], s[1], s[2], s[3], s[12], s[13], s[14], s[15]] {
            withUnsafeBytes(of: w.littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    private static func xparts(_ key: Data, _ nonce: Data) throws -> (SymmetricKey, ChaChaPoly.Nonce) {
        guard key.count == 32, nonce.count == 24 else { throw CloudError.malformed("XChaCha key or nonce size") }
        let n = nonce.rebased
        let sub = hchacha20(key: key, nonce: n[0..<16])
        let short = Data(count: 4) + n[16..<24]
        return (SymmetricKey(data: sub), try ChaChaPoly.Nonce(data: short))
    }

    /// Ciphertext and tag, without the nonce.
    static func xseal(key: Data, nonce: Data, plaintext: Data, aad: Data) throws -> Data {
        let (k, n) = try xparts(key, nonce)
        let box = try ChaChaPoly.seal(plaintext, using: k, nonce: n, authenticating: aad)
        return box.ciphertext + box.tag
    }

    static func xopen(key: Data, nonce: Data, sealed: Data, aad: Data) throws -> Data {
        guard sealed.count >= 16 else { throw CloudError.badSignature("too short to open") }
        let (k, n) = try xparts(key, nonce)
        let s = sealed.rebased
        let box = try ChaChaPoly.SealedBox(nonce: n, ciphertext: s[0..<(s.count - 16)], tag: s[(s.count - 16)...])
        do { return try ChaChaPoly.open(box, using: k, authenticating: aad) }
        catch { throw CloudError.badSignature("does not open") }
    }

    // MARK: Ed25519

    static func signingKey(seed: Data) throws -> Curve25519.Signing.PrivateKey {
        do { return try Curve25519.Signing.PrivateKey(rawRepresentation: seed) }
        catch { throw CloudError.badKey("Ed25519 seed") }
    }

    static func newSigningSeed() -> Data { CloudBytes.random(32) }

    static func publicKey(seed: Data) throws -> Data { try signingKey(seed: seed).publicKey.rawRepresentation }

    /// Signs `context || 0x00 || message`.
    static func sign(seed: Data, context: String, message: Data) throws -> Data {
        try signingKey(seed: seed).signature(for: CloudBytes.ctx(context) + message)
    }

    /// Keys that passed the point checks: each is checked once, since a chain names the same few
    /// keys in every link and the checks cost a scalar multiplication.
    private static let admitted = Mutex<Set<Data>>([])

    private static func isAdmitted(_ key: Data) -> Bool {
        if admitted.withLock({ $0.contains(key) }) { return true }
        guard CloudEd25519.isValidPublicKey(key) else { return false }
        admitted.withLock { set in
            if set.count > 4096 { set.removeAll() }
            set.insert(key)
        }
        return true
    }

    /// signatures.md: the key must pass the key checks, `R` be canonical and not of small order,
    /// `S < L`, and the cofactorless equation hold.
    static func verify(publicKey: Data, context: String, message: Data, signature: Data) -> Bool {
        guard publicKey.count == 32, signature.count == 64,
              isAdmitted(publicKey),
              CloudEd25519.isCanonicalSignature(signature),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: CloudBytes.ctx(context) + message)
    }

    /// Admits an Ed25519 public key (signatures.md checks 1 to 4).
    static func checkEd25519(_ b: Data) throws -> Data {
        guard b.count == 32, isAdmitted(b) else { throw CloudError.badKey("Ed25519 key") }
        return Data(b)
    }

    // MARK: X25519

    static func x25519Public(privateKey: Data) throws -> Data {
        do { return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey).publicKey.rawRepresentation }
        catch { throw CloudError.badKey("X25519 private key") }
    }

    /// X25519, refusing an all-zero result (RFC 9180 section 7.1.4).
    static func x25519(privateKey: Data, publicKey: Data) throws -> Data {
        do {
            let k = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
            let p = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
            let shared = try k.sharedSecretFromKeyAgreement(with: p).withUnsafeBytes { Data($0) }
            guard shared.contains(where: { $0 != 0 }) else { throw CloudError.badKey("all-zero X25519 result") }
            return shared
        } catch let e as CloudError { throw e } catch { throw CloudError.badKey("all-zero X25519 result") }
    }

    private static let fixedScalar = Data(repeating: 1, count: 32)

    /// Admits an X25519 public key: 32 bytes, top bit clear, below p, not of low order.
    static func checkX25519(_ b: Data) throws -> Data {
        let k = [UInt8](b)
        guard k.count == 32 else { throw CloudError.badKey("X25519 key is not 32 bytes") }
        guard k[31] & 0x80 == 0 else { throw CloudError.badKey("X25519 key has its top bit set") }
        if k[31] == 0x7f && k[1..<31].allSatisfy({ $0 == 0xff }) && k[0] >= 0xed { throw CloudError.badKey("X25519 key is not below p") }
        do { _ = try x25519(privateKey: fixedScalar, publicKey: b) } catch { throw CloudError.badKey("X25519 key has low order") }
        return Data(b)
    }

    // MARK: HPKE

    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly

    /// `enc (32) || ct`, sealed to `recipient` in base mode, single shot.
    static func hpkeSeal(to recipient: Data, info: String, aad: Data, plaintext: Data) throws -> Data {
        do {
            let pk = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipient)
            var sender = try HPKE.Sender(recipientKey: pk, ciphersuite: suite, info: Data(info.utf8))
            let ct = try sender.seal(plaintext, authenticating: aad)
            return sender.encapsulatedKey + ct
        } catch { throw CloudError.badKey("HPKE seal") }
    }

    static func hpkeOpen(privateKey: Data, info: String, aad: Data, sealed: Data) throws -> Data {
        let s = sealed.rebased
        guard s.count >= 48 else { throw CloudError.malformed("sealed too short") }
        let enc = s[0..<32]
        // RFC 9180 section 7.1.4: the KEM refuses an all-zero shared secret.
        _ = try x25519(privateKey: privateKey, publicKey: enc)
        do {
            let sk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
            var r = try HPKE.Recipient(privateKey: sk, ciphersuite: suite, info: Data(info.utf8), encapsulatedKey: enc)
            return try r.open(s[32...], authenticating: aad)
        } catch { throw CloudError.badSignature("does not open") }
    }
}
