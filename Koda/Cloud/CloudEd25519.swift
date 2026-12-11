import Foundation

/// The point checks of signatures.md that CryptoKit does not make: an Ed25519 key is admitted only
/// if it is canonical, on the curve, not of small order and in the prime-order subgroup; a
/// signature's `R` must be canonical and not of small order and its `S` below the group order.
/// Field and group arithmetic as TweetNaCl does it (16 limbs of 16 bits), which is plenty for
/// checking a handful of keys.
nonisolated enum CloudEd25519 {
    typealias GF = [Int64]

    private static let gf0: GF = Array(repeating: 0, count: 16)
    private static let gf1: GF = [1] + Array(repeating: 0, count: 15)
    private static let D: GF = [0x78a3, 0x1359, 0x4dca, 0x75eb, 0xd8ab, 0x4141, 0x0a4d, 0x0070,
                                0xe898, 0x7779, 0x4079, 0x8cc7, 0xfe73, 0x2b6f, 0x6cee, 0x5203]
    private static let D2: GF = [0xf159, 0x26b2, 0x9b94, 0xebd6, 0xb156, 0x8283, 0x149a, 0x00e0,
                                 0xd130, 0xeef3, 0x80f2, 0x198e, 0xfce7, 0x56df, 0xd9dc, 0x2406]
    private static let I: GF = [0xa0b0, 0x4a0e, 0x1b27, 0xc4ee, 0xe478, 0xad2f, 0x1806, 0x2f43,
                                0xd7a7, 0x3dfb, 0x0099, 0x2b4d, 0xdf0b, 0x4fc1, 0x2480, 0x2b83]
    /// The group order L, little endian.
    static let L: [UInt8] = [0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
                             0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10]

    private static func car(_ o: inout GF) {
        for i in 0..<16 {
            o[i] += 1 << 16
            let c = o[i] >> 16
            if i < 15 { o[i + 1] += c - 1 } else { o[0] += 38 * (c - 1) }
            o[i] -= c << 16
        }
    }

    private static func sel(_ p: inout GF, _ q: inout GF, _ b: Int64) {
        let c = ~(b - 1)
        for i in 0..<16 {
            let t = c & (p[i] ^ q[i])
            p[i] ^= t
            q[i] ^= t
        }
    }

    private static func pack(_ n: GF) -> [UInt8] {
        var t = n
        var m = gf0
        car(&t); car(&t); car(&t)
        for _ in 0..<2 {
            m[0] = t[0] - 0xffed
            for i in 1..<15 {
                m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1)
                m[i - 1] &= 0xffff
            }
            m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1)
            let b = (m[15] >> 16) & 1
            m[14] &= 0xffff
            sel(&t, &m, 1 - b)
        }
        var o = [UInt8](repeating: 0, count: 32)
        for i in 0..<16 {
            o[2 * i] = UInt8(t[i] & 0xff)
            o[2 * i + 1] = UInt8((t[i] >> 8) & 0xff)
        }
        return o
    }

    private static func neq(_ a: GF, _ b: GF) -> Bool { pack(a) != pack(b) }
    private static func par(_ a: GF) -> UInt8 { pack(a)[0] & 1 }

    private static func unpack(_ n: [UInt8]) -> GF {
        var o = gf0
        for i in 0..<16 { o[i] = Int64(n[2 * i]) + (Int64(n[2 * i + 1]) << 8) }
        o[15] &= 0x7fff
        return o
    }

    private static func A(_ a: GF, _ b: GF) -> GF { (0..<16).map { a[$0] + b[$0] } }
    private static func Z(_ a: GF, _ b: GF) -> GF { (0..<16).map { a[$0] - b[$0] } }

    private static func M(_ a: GF, _ b: GF) -> GF {
        var t = [Int64](repeating: 0, count: 31)
        for i in 0..<16 { for j in 0..<16 { t[i + j] += a[i] * b[j] } }
        for i in 0..<15 { t[i] += 38 * t[i + 16] }
        var o = Array(t[0..<16])
        car(&o); car(&o)
        return o
    }

    private static func S(_ a: GF) -> GF { M(a, a) }

    private static func pow2523(_ i: GF) -> GF {
        var c = i
        for a in stride(from: 250, through: 0, by: -1) {
            c = S(c)
            if a != 1 { c = M(c, i) }
        }
        return c
    }

    /// An extended-coordinates point (X, Y, Z, T).
    typealias Point = [GF]

    private static func add(_ p: Point, _ q: Point) -> Point {
        let a = M(Z(p[1], p[0]), Z(q[1], q[0]))
        let b = M(A(p[0], p[1]), A(q[0], q[1]))
        let c = M(M(p[3], q[3]), D2)
        var d = M(p[2], q[2]); d = A(d, d)
        let e = Z(b, a), f = Z(d, c), g = A(d, c), h = A(b, a)
        return [M(e, f), M(h, g), M(g, f), M(e, h)]
    }

    private static func isIdentity(_ p: Point) -> Bool {
        pack(p[0]) == pack(gf0) && pack(p[1]) == pack(p[2])
    }

    private static func scalarMult(_ q: Point, _ s: [UInt8]) -> Point {
        var p: Point = [gf0, gf1, gf1, gf0]
        for i in stride(from: 255, through: 0, by: -1) {
            p = add(p, p)
            if (s[i / 8] >> UInt8(i & 7)) & 1 == 1 { p = add(p, q) }
        }
        return p
    }

    /// Decodes `b` as Ed25519 does, refusing what `compress` would not give back: a `y` at or
    /// above p, or `x = 0` with the sign bit set.
    static func decode(_ b: [UInt8]) -> Point? {
        guard b.count == 32 else { return nil }
        var y = b
        y[31] &= 0x7f
        // y < p = 2^255 - 19.
        if y[31] == 0x7f && y[1..<31].allSatisfy({ $0 == 0xff }) && y[0] >= 0xed { return nil }
        let Y = unpack(b)
        let z = gf1
        let num0 = S(Y)
        var den = M(num0, D)
        let num = Z(num0, z)
        den = A(z, den)
        let den2 = S(den), den4 = S(den2), den6 = M(den4, den2)
        var t = M(den6, num)
        t = M(t, den)
        t = pow2523(t)
        t = M(t, num); t = M(t, den); t = M(t, den)
        var x = M(t, den)
        var chk = M(S(x), den)
        if neq(chk, num) { x = M(x, I) }
        chk = M(S(x), den)
        if neq(chk, num) { return nil }
        let sign = b[31] >> 7
        let xIsZero = pack(x) == pack(gf0)
        if xIsZero && sign == 1 { return nil }
        if par(x) != sign { x = Z(gf0, x) }
        return [x, Y, z, M(x, Y)]
    }

    static func isSmallOrder(_ p: Point) -> Bool {
        var q = p
        for _ in 0..<3 { q = add(q, q) }
        return isIdentity(q)
    }

    static func isTorsionFree(_ p: Point) -> Bool { isIdentity(scalarMult(p, L)) }

    /// signatures.md, "Ed25519 public keys", checks 1 to 4.
    static func isValidPublicKey(_ b: Data) -> Bool {
        guard let p = decode([UInt8](b)) else { return false }
        return !isSmallOrder(p) && isTorsionFree(p)
    }

    /// A signature's `R` (checks 1 to 3) and `S < L`.
    static func isCanonicalSignature(_ sig: Data) -> Bool {
        guard sig.count == 64 else { return false }
        let bytes = [UInt8](sig)
        guard let r = decode(Array(bytes[0..<32])), !isSmallOrder(r) else { return false }
        let s = Array(bytes[32..<64])
        for i in stride(from: 31, through: 0, by: -1) {
            if s[i] < L[i] { return true }
            if s[i] > L[i] { return false }
        }
        return false
    }
}
