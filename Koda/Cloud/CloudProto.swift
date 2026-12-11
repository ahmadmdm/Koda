import Foundation

/// Protocol Buffers as koda-cloud's `core/src/pb.rs` reads and writes them. Signed payloads and
/// everything inside encrypted envelopes are decoded strictly (encoding.md, "Strict rules"):
/// declared fields only, each with its wire type and at most its count, minimal varints, `uint32`
/// within 32 bits, `bool` 0 or 1, lengths within the field's maximum and UTF-8 strings. Unsigned
/// server answers are read leniently (`CloudReply`). The writer skips default values, as `Enc`.
nonisolated enum CloudPB {
    enum Kind: Sendable { case varint, uint32, bool, bytes, string }

    struct Field: Sendable {
        let num: UInt32
        let kind: Kind
        let maxLen: Int
        let maxCount: Int

        static func varint(_ n: UInt32) -> Field { Field(num: n, kind: .varint, maxLen: 0, maxCount: 1) }
        static func uint32(_ n: UInt32) -> Field { Field(num: n, kind: .uint32, maxLen: 0, maxCount: 1) }
        static func boolean(_ n: UInt32) -> Field { Field(num: n, kind: .bool, maxLen: 0, maxCount: 1) }
        static func bytes(_ n: UInt32, _ max: Int) -> Field { Field(num: n, kind: .bytes, maxLen: max, maxCount: 1) }
        static func string(_ n: UInt32, _ max: Int) -> Field { Field(num: n, kind: .string, maxLen: max, maxCount: 1) }
        static func repeated(_ n: UInt32, _ max: Int, _ count: Int) -> Field { Field(num: n, kind: .bytes, maxLen: max, maxCount: count) }
    }

    enum Value: Sendable { case varint(UInt64), bytes(Data) }

    /// A strictly decoded message.
    struct Msg: Sendable {
        let fields: [(UInt32, Value)]

        private func first(_ n: UInt32) -> Value? { fields.first { $0.0 == n }?.1 }
        func has(_ n: UInt32) -> Bool { first(n) != nil }
        func bytes(_ n: UInt32) -> Data { if case .bytes(let b)? = first(n) { return b }; return Data() }
        func string(_ n: UInt32) -> String { String(decoding: bytes(n), as: UTF8.self) }
        func u64(_ n: UInt32) -> UInt64 { if case .varint(let v)? = first(n) { return v }; return 0 }
        func i64(_ n: UInt32) -> Int64 { Int64(bitPattern: u64(n)) }
        func u32(_ n: UInt32) -> UInt32 { UInt32(truncatingIfNeeded: u64(n)) }
        func all(_ n: UInt32) -> [Data] {
            fields.compactMap { f in if f.0 == n, case .bytes(let b) = f.1 { return b }; return nil }
        }
    }

    static func readVarint(_ b: [UInt8], _ at: inout Int, strict: Bool) throws -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<10 {
            guard at < b.count else { throw CloudError.malformed("truncated varint") }
            let byte = b[at]
            at += 1
            if i == 9 && byte > 1 { throw CloudError.malformed("varint over 64 bits") }
            v |= UInt64(byte & 0x7f) << UInt64(7 * i)
            if byte & 0x80 == 0 {
                if strict && i > 0 && byte == 0 { throw CloudError.malformed("varint not minimal") }
                return v
            }
        }
        throw CloudError.malformed("varint over 64 bits")
    }

    static func decode(_ data: Data, _ schema: [Field]) throws -> Msg {
        let b = [UInt8](data)
        var at = 0
        var counts = [Int](repeating: 0, count: schema.count)
        var out: [(UInt32, Value)] = []
        while at < b.count {
            let key = try readVarint(b, &at, strict: true)
            guard key >> 3 <= UInt64(UInt32.max) else { throw CloudError.malformed("field number") }
            let num = UInt32(key >> 3)
            let wire = key & 7
            guard let i = schema.firstIndex(where: { $0.num == num }) else { throw CloudError.malformed("unknown field") }
            let f = schema[i]
            counts[i] += 1
            if counts[i] > f.maxCount { throw CloudError.malformed(f.maxCount == 1 ? "field repeated" : "too many occurrences") }
            switch (f.kind, wire) {
            case (.varint, 0), (.uint32, 0), (.bool, 0):
                let v = try readVarint(b, &at, strict: true)
                if f.kind == .uint32 && v > UInt64(UInt32.max) { throw CloudError.malformed("uint32 over 32 bits") }
                if f.kind == .bool && v > 1 { throw CloudError.malformed("bool not 0 or 1") }
                out.append((num, .varint(v)))
            case (.bytes, 2), (.string, 2):
                let len = try readVarint(b, &at, strict: true)
                if len > UInt64(f.maxLen) { throw CloudError.malformed("field over its maximum length") }
                let n = Int(len)
                guard n <= b.count - at else { throw CloudError.malformed("truncated field") }
                let v = Data(b[at..<(at + n)])
                at += n
                if f.kind == .string && String(data: v, encoding: .utf8) == nil { throw CloudError.malformed("string not UTF-8") }
                out.append((num, .bytes(v)))
            default:
                throw CloudError.malformed("wrong wire type")
            }
        }
        return Msg(fields: out)
    }

    /// The writer: fields in the order written, defaults left out.
    struct Enc: Sendable {
        private(set) var data = Data()

        private static func varint(_ v: UInt64, into d: inout Data) {
            var v = v
            while v >= 0x80 { d.append(UInt8(v & 0x7f) | 0x80); v >>= 7 }
            d.append(UInt8(v))
        }

        func bytes(_ n: UInt32, _ v: Data) -> Enc {
            guard !v.isEmpty else { return self }
            var e = self
            Enc.varint(UInt64(n) << 3 | 2, into: &e.data)
            Enc.varint(UInt64(v.count), into: &e.data)
            e.data.append(v)
            return e
        }

        func string(_ n: UInt32, _ s: String) -> Enc { bytes(n, Data(s.utf8)) }

        func uint(_ n: UInt32, _ v: UInt64) -> Enc {
            guard v != 0 else { return self }
            var e = self
            Enc.varint(UInt64(n) << 3, into: &e.data)
            Enc.varint(v, into: &e.data)
            return e
        }

        func int(_ n: UInt32, _ v: Int64) -> Enc { uint(n, UInt64(bitPattern: v)) }
        func bool(_ n: UInt32, _ v: Bool) -> Enc { uint(n, v ? 1 : 0) }

        func finish() -> Data { data }
    }
}

/// A lenient reading of an unsigned server answer (`client/src/codec.rs`, `read`): unknown fields
/// are skipped, and the last of a repeated singular field wins.
nonisolated struct CloudReply: Sendable {
    private let fields: [(UInt32, CloudPB.Value)]

    init(_ data: Data) throws {
        let b = [UInt8](data)
        var at = 0
        var out: [(UInt32, CloudPB.Value)] = []
        while at < b.count {
            let key = try CloudPB.readVarint(b, &at, strict: false)
            guard key >> 3 <= UInt64(UInt32.max) else { throw CloudError.malformed("field number") }
            let num = UInt32(key >> 3)
            switch key & 7 {
            case 0: out.append((num, .varint(try CloudPB.readVarint(b, &at, strict: false))))
            case 1: at += 8
            case 2:
                let len = try CloudPB.readVarint(b, &at, strict: false)
                guard len <= UInt64(b.count - at) else { throw CloudError.malformed("truncated") }
                let n = Int(len)
                out.append((num, .bytes(Data(b[at..<(at + n)]))))
                at += n
            case 5: at += 4
            default: throw CloudError.malformed("wire type")
            }
            if at > b.count { throw CloudError.malformed("truncated") }
        }
        fields = out
    }

    func bytes(_ n: UInt32) -> Data {
        for f in fields.reversed() where f.0 == n { if case .bytes(let b) = f.1 { return b } }
        return Data()
    }

    func string(_ n: UInt32) -> String { String(decoding: bytes(n), as: UTF8.self) }

    func u64(_ n: UInt32) -> UInt64 {
        for f in fields.reversed() where f.0 == n { if case .varint(let v) = f.1 { return v } }
        return 0
    }

    func i64(_ n: UInt32) -> Int64 { Int64(bitPattern: u64(n)) }

    func all(_ n: UInt32) -> [Data] {
        fields.compactMap { f in if f.0 == n, case .bytes(let b) = f.1 { return b }; return nil }
    }
}
