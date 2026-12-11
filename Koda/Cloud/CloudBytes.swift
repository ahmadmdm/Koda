import Foundation
import Security

/// Koda Cloud's errors, as koda-cloud's `core` names them. A refusal carries the receiving step
/// of the spec that refused (data.md, keys.md, live.md), so callers can tell "fetch the chain
/// first" (step 5) from a forgery.
nonisolated enum CloudError: Error, Equatable, Sendable, CustomStringConvertible {
    case malformed(String)
    case badSignature(String)
    case badKey(String)
    case conflict(String)
    case refused(step: Int, reason: String)
    case ended(String)
    case limitReached(String)

    var description: String {
        switch self {
        case .malformed(let s): "malformed: \(s)"
        case .badSignature(let s): "bad signature: \(s)"
        case .badKey(let s): "bad key: \(s)"
        case .conflict(let s): "conflict: \(s)"
        case .refused(let step, let s): "refused at step \(step): \(s)"
        case .ended(let s): "ended: \(s)"
        case .limitReached(let s): "limit reached: \(s)"
        }
    }
}

nonisolated enum CloudBytes {
    /// `c || 0x00`: a context string as the spec prefixes hashes, HMACs and signatures with it.
    static func ctx(_ c: String) -> Data { Data(c.utf8) + Data([0]) }

    static func u64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
    static func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

    static func readU64(_ d: Data, at offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(d[d.startIndex + offset + i]) }
        return v
    }

    static func readU32(_ d: Data, at offset: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v = (v << 8) | UInt32(d[d.startIndex + offset + i]) }
        return v
    }

    static func random(_ count: Int) -> Data {
        var d = Data(count: count)
        let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        precondition(ok == errSecSuccess, "the system's random source failed")
        return d
    }

    /// Compares in time that depends only on the lengths.
    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    static func hex(_ d: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(d.count * 2)
        for b in d { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }

    static func unhex(_ s: String) -> Data? {
        let chars = Array(s.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: c - 48
        case 97...102: c - 87
        case 65...70: c - 55
        default: nil
        }
    }

    /// Base64url without padding: session and participant tokens.
    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static let b32 = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)

    /// Lowercase RFC 4648 base32 without padding: ids in URLs (encoding.md, "Ids").
    static func base32(_ d: Data) -> String {
        var out = [UInt8]()
        var acc: UInt32 = 0
        var bits = 0
        for x in d {
            acc = (acc << 8) | UInt32(x)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(b32[Int((acc >> UInt32(bits)) & 31)])
            }
            acc &= (1 << UInt32(bits)) - 1
        }
        if bits > 0 { out.append(b32[Int((acc << UInt32(5 - bits)) & 31)]) }
        return String(decoding: out, as: UTF8.self)
    }

    /// The strict reading: other characters, padding or nonzero unused bits are refused.
    static func unbase32(_ s: String) -> Data? {
        var out = Data()
        var acc: UInt32 = 0
        var bits = 0
        for c in s.utf8 {
            guard let v = b32.firstIndex(of: c) else { return nil }
            acc = (acc << 5) | UInt32(v)
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((acc >> UInt32(bits)) & 0xff))
                acc &= (1 << UInt32(bits)) - 1
            }
        }
        if bits >= 5 || acc != 0 { return nil }
        return out
    }

    /// A 16-byte id that is not all zero (encoding.md).
    static func id16(_ b: Data, _ what: String) throws -> Data {
        guard b.count == 16, b.contains(where: { $0 != 0 }) else { throw CloudError.malformed(what) }
        return Data(b)
    }

    static func exact(_ b: Data, _ n: Int, _ what: String) throws -> Data {
        guard b.count == n else { throw CloudError.malformed(what) }
        return Data(b)
    }
}

nonisolated extension Data {
    /// A copy whose indices start at 0, so slices can be indexed safely.
    var rebased: Data { Data(self) }
}
