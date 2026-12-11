import Foundation

/// A JSON value, written with sorted keys so the same item always has the same text (the mirror
/// compares what it last synced with what this device would write now).
nonisolated indirect enum CJ: Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([CJ])
    case object([String: CJ])

    static func parse(_ data: Data) -> CJ? {
        guard let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return from(any)
    }

    static func parse(_ text: String) -> CJ? { parse(Data(text.utf8)) }

    static func from(_ any: Any) -> CJ? {
        switch any {
        case is NSNull: return .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        case let s as String: return .string(s)
        case let a as [Any]: return .array(a.compactMap(from))
        case let o as [String: Any]:
            var out: [String: CJ] = [:]
            for (k, v) in o { if let x = from(v) { out[k] = x } }
            return .object(out)
        default: return nil
        }
    }

    subscript(_ key: String) -> CJ { if case .object(let o) = self { return o[key] ?? .null }; return .null }

    var string: String? { if case .string(let s) = self { return s }; return nil }
    var double: Double? { if case .number(let d) = self { return d }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var array: [CJ]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: CJ]? { if case .object(let o) = self { return o }; return nil }
    var isNull: Bool { self == .null }

    /// A whole number within ±9e15, as Kotlin's `whole` reads one.
    var int64: Int64? {
        guard let d = double, d == d.rounded(), abs(d) < 9.0e15 else { return nil }
        return Int64(d)
    }

    var text: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let d):
            if d == d.rounded(), abs(d) < 9.0e15 { return String(Int64(d)) }
            return String(d)
        case .string(let s): return Self.quote(s)
        case .array(let a): return "[" + a.map(\.text).joined(separator: ",") + "]"
        case .object(let o):
            return "{" + o.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
                .map { Self.quote($0) + ":" + o[$0]!.text }.joined(separator: ",") + "}"
        }
    }

    var data: Data { Data(text.utf8) }

    static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
}
