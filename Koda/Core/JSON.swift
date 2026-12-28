import Foundation

/// A small read-only view over an untyped InnerTube JSON tree.
/// InnerTube responses are deep and drift often, so parsers read them by
/// key paths and recursive searches rather than strict Codable models.
nonisolated struct J: @unchecked Sendable {
    let raw: Any?

    init(_ raw: Any?) { self.raw = raw }

    init(data: Data) {
        raw = try? JSONSerialization.jsonObject(with: data)
    }

    subscript(key: String) -> J {
        J((raw as? [String: Any])?[key])
    }

    subscript(index: Int) -> J {
        guard let array = raw as? [Any], array.indices.contains(index) else { return J(nil) }
        return J(array[index])
    }

    /// Follow a dotted path such as `"header.title.runs"`.
    func path(_ dotted: String) -> J {
        dotted.split(separator: ".").reduce(self) { node, part in
            if let index = Int(part) { return node[index] }
            return node[String(part)]
        }
    }

    var exists: Bool { raw != nil && !(raw is NSNull) }
    var string: String? {
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return nil
    }
    var int: Int? {
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }
    var double: Double? {
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s) }
        return nil
    }
    var bool: Bool? { (raw as? NSNumber)?.boolValue }
    var array: [J] { (raw as? [Any])?.map(J.init) ?? [] }
    var dict: [String: J] { ((raw as? [String: Any]) ?? [:]).mapValues(J.init) }
    var keys: [String] { (raw as? [String: Any]).map { Array($0.keys) } ?? [] }

    /// Every value stored under `key` anywhere beneath this node, in document order.
    func findAll(_ key: String) -> [J] {
        var out: [J] = []
        J.collect(raw, key: key, into: &out)
        return out
    }

    /// Every value stored under one of `keys` anywhere beneath this node. Array order is kept, so
    /// a list mixing renderer shapes (`videoRenderer` next to `lockupViewModel`) stays in the
    /// order it arrived in, instead of one shape being gathered from the whole tree first.
    func findAll(anyOf keys: Set<String>) -> [(key: String, node: J)] {
        var out: [(key: String, node: J)] = []
        J.collect(raw, keys: keys, into: &out)
        return out
    }

    func first(_ key: String) -> J {
        J.firstMatch(raw, key: key).map(J.init) ?? J(nil)
    }

    private static func collect(_ node: Any?, key: String, into out: inout [J]) {
        if let dict = node as? [String: Any] {
            for (k, v) in dict {
                if k == key { out.append(J(v)) }
                collect(v, key: key, into: &out)
            }
        } else if let array = node as? [Any] {
            for v in array { collect(v, key: key, into: &out) }
        }
    }

    private static func collect(_ node: Any?, keys: Set<String>, into out: inout [(key: String, node: J)]) {
        if let dict = node as? [String: Any] {
            for (k, v) in dict {
                if keys.contains(k) { out.append((k, J(v))) }
                collect(v, keys: keys, into: &out)
            }
        } else if let array = node as? [Any] {
            for v in array { collect(v, keys: keys, into: &out) }
        }
    }

    private static func firstMatch(_ node: Any?, key: String) -> Any? {
        if let dict = node as? [String: Any] {
            if let v = dict[key] { return v }
            for (_, v) in dict { if let found = firstMatch(v, key: key) { return found } }
        } else if let array = node as? [Any] {
            for v in array { if let found = firstMatch(v, key: key) { return found } }
        }
        return nil
    }

    /// Text from `runs`, `simpleText`, or `content` - the three ways InnerTube spells a string.
    var text: String? {
        if let s = raw as? String { return s }
        if let simple = self["simpleText"].string { return simple }
        if let content = self["content"].string { return content }
        let runs = self["runs"].array
        if !runs.isEmpty { return runs.compactMap { $0["text"].string }.joined() }
        return nil
    }

    var runs: [J] { self["runs"].array }

    /// The largest thumbnail URL beneath this node.
    var bestThumbnail: String? {
        let lists = findAll("thumbnails") + findAll("sources")
        var best: (Int, String)?
        for list in lists {
            for t in list.array {
                guard let url = t["url"].string else { continue }
                let w = t["width"].int ?? 0
                if best == nil || w > best!.0 { best = (w, url) }
            }
        }
        guard var url = best?.1 else { return nil }
        if url.hasPrefix("//") { url = "https:" + url }
        return url
    }
}

nonisolated extension String {
    /// Decodes numeric (`&#1593;`, `&#x639;`) and the common named HTML entities.
    var decodingHTMLEntities: String {
        guard contains("&") else { return self }
        var out = ""
        var rest = self[...]
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            guard let semi = rest[amp...].firstIndex(of: ";"), rest.distance(from: amp, to: semi) <= 10 else {
                out += "&"; rest = rest[rest.index(after: amp)...]; continue
            }
            let entity = String(rest[rest.index(after: amp)..<semi])
            var decoded: String?
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                decoded = UInt32(entity.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if entity.hasPrefix("#") {
                decoded = UInt32(entity.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                decoded = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "#39": "'", "nbsp": " "][entity]
            }
            if let decoded { out += decoded; rest = rest[rest.index(after: semi)...] }
            else { out += "&"; rest = rest[rest.index(after: amp)...] }
        }
        return out + rest
    }

    /// Upscale googleusercontent / ggpht thumbnails, which carry their size in the URL.
    func upscaledThumbnail(_ size: Int = 544) -> String {
        if let range = range(of: #"=w\d+-h\d+"#, options: .regularExpression) {
            return replacingCharacters(in: range, with: "=w\(size)-h\(size)")
        }
        if let range = range(of: #"=s\d+"#, options: .regularExpression) {
            return replacingCharacters(in: range, with: "=s\(size)")
        }
        return self
    }

    /// "4:27" or "1:02:03" to seconds.
    var durationSeconds: Int? {
        let parts = split(separator: ":").compactMap { Int($0) }
        // A field of 18 digits (text from a title or channel name that only looks like a length)
        // would overflow `* 60` and crash: no real length has a field anywhere near this.
        guard !parts.isEmpty, parts.count == split(separator: ":").count, parts.count <= 3,
              parts.allSatisfy({ $0.magnitude < 100_000_000 }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }
}

nonisolated extension Int {
    /// "4:27" or "1:02:03", in the digits the iPhone is set to use (for display only).
    var formattedDuration: String { LocaleDigits.duration(self) }
}

nonisolated extension Double {
    var formattedDuration: String {
        guard isFinite, self >= 0 else { return 0.formattedDuration }
        // `Int(_:)` traps past Int.max (a stream's or a feed's bogus length): cap it, at 100,000 hours.
        return Int(min(self, 360_000_000)).formattedDuration
    }
}
