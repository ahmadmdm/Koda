import Foundation

/// The files one audio representation of a DASH manifest is made of, in order: the initialization
/// segment (if any) and every media segment, with each one's length. Joined end to end they are one
/// playable fragmented MP4; listed in an HLS playlist (`hlsPlaylist`) AVPlayer streams them.
nonisolated struct DashSegments: Equatable, Sendable {
    var initURL: URL?
    var mediaURLs: [URL]
    /// Seconds per media segment; empty when the manifest doesn't say (one whole file).
    var durations: [Double]
    var bandwidth: Int
    var codecs: String?
    var totalSeconds: Double

    /// An HLS media playlist (fMP4, `EXT-X-MAP`) over the same segments. AVPlayer has no DASH, but it
    /// plays FLAC and ALAC in fragmented MP4 through HLS (verified on the iOS 26 simulator).
    func hlsPlaylist() -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-INDEPENDENT-SEGMENTS"]
        let lengths = mediaURLs.indices.map { i in
            i < durations.count ? durations[i] : (totalSeconds > 0 ? totalSeconds / Double(mediaURLs.count) : 10)
        }
        lines.append("#EXT-X-TARGETDURATION:\(Int((lengths.max() ?? 10).rounded(.up)))")
        lines.append("#EXT-X-MEDIA-SEQUENCE:0")
        if let initURL { lines.append("#EXT-X-MAP:URI=\"\(initURL.absoluteString)\"") }
        for (url, length) in zip(mediaURLs, lengths) {
            lines.append(String(format: "#EXTINF:%.3f,", length))
            lines.append(url.absoluteString)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Reads the segment list out of a DASH manifest (port of upstream `DashManifest.kt`).
///
/// Reads the three addressing schemes the standard has - `SegmentTemplate` (with or without a
/// `SegmentTimeline`), `SegmentList` and a single `BaseURL` file - honours `startNumber`, the
/// timescale and `$Number%05d$`-style widths, and resolves `BaseURL`s down the MPD, Period,
/// AdaptationSet and Representation chain. Pure, so it is pinned by unit tests.
nonisolated enum DashManifest {
    final class Node {
        let name: String
        let attributes: [String: String]
        var children: [Node] = []
        var text = ""
        init(name: String, attributes: [String: String]) {
            // Namespaced tags ("mpd:Period") are matched by their local name.
            self.name = name.split(separator: ":").last.map(String.init) ?? name
            self.attributes = attributes
        }
        func attr(_ key: String) -> String? { attributes[key].flatMap { $0.isEmpty ? nil : $0 } }
        func all(_ name: String) -> [Node] { children.filter { $0.name == name } }
        func first(_ name: String) -> Node? { children.first { $0.name == name } }
        var baseURL: String? {
            first("BaseURL").map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    private final class TreeBuilder: NSObject, XMLParserDelegate {
        var stack: [Node] = []
        var root: Node?
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            let node = Node(name: name, attributes: attributes)
            stack.last?.children.append(node)
            if root == nil { root = node }
            stack.append(node)
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { _ = stack.popLast() }
        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    }

    static func tree(_ xml: String) throws -> Node {
        let parser = XMLParser(data: Data(xml.utf8))
        // No external entities: the manifest is from a server, not trusted.
        parser.shouldResolveExternalEntities = false
        let builder = TreeBuilder()
        parser.delegate = builder
        guard parser.parse(), let root = builder.root else { throw LosslessError.malformed("Manifest is not XML") }
        return root
    }

    static func parse(_ xml: String, manifestURL: URL) throws -> DashSegments {
        let result = try parseSegments(xml, manifestURL: manifestURL)
        guard result.initURL.map(MediaNetwork.isCustomSource) != false,
              result.mediaURLs.allSatisfy(MediaNetwork.isCustomSource) else { throw LosslessError.invalidAddress }
        return result
    }

    private static func parseSegments(_ xml: String, manifestURL: URL) throws -> DashSegments {
        let mpd = try tree(xml)
        guard mpd.name == "MPD" else { throw LosslessError.malformed("Not a DASH manifest") }
        let totalSeconds = parseDuration(mpd.attr("mediaPresentationDuration"))
        var base = resolve(manifestURL, mpd.baseURL)
        guard let period = mpd.first("Period") else { throw LosslessError.malformed("Manifest has no Period") }
        base = resolve(base, period.baseURL)
        let periodDuration = parseDuration(period.attr("duration"))
        let periodSeconds = periodDuration > 0 ? periodDuration : totalSeconds

        // The audio set, and in it the richest representation.
        let sets = period.all("AdaptationSet")
        guard let audioSet = sets.first(where: isAudio) ?? sets.first else { throw LosslessError.malformed("Manifest has no AdaptationSet") }
        guard let representation = audioSet.all("Representation").max(by: { Int($0.attr("bandwidth") ?? "") ?? 0 < Int($1.attr("bandwidth") ?? "") ?? 0 }) else {
            throw LosslessError.malformed("Manifest has no Representation")
        }
        let repBase = resolve(resolve(base, audioSet.baseURL), representation.baseURL)
        let repId = representation.attr("id") ?? ""
        let bandwidth = Int(representation.attr("bandwidth") ?? "") ?? 0
        let codecs = representation.attr("codecs") ?? audioSet.attr("codecs")

        // A template on the Representation wins over the set's, attribute by attribute.
        if let template = mergedTemplate(outer: audioSet.first("SegmentTemplate"), inner: representation.first("SegmentTemplate")) {
            return try fromTemplate(template, base: repBase, repId: repId, bandwidth: bandwidth, codecs: codecs,
                                    periodSeconds: periodSeconds, totalSeconds: totalSeconds)
        }
        if let list = representation.first("SegmentList") ?? audioSet.first("SegmentList") {
            let initURL = list.first("Initialization")?.attr("sourceURL").map { resolve(repBase, $0) }
            let media = list.all("SegmentURL").compactMap { $0.attr("media") }.map { resolve(repBase, $0) }
            guard !media.isEmpty else { throw LosslessError.malformed("SegmentList has no segments") }
            let timescale = Double(list.attr("timescale") ?? "").flatMap { $0 > 0 ? $0 : nil } ?? 1
            let duration = Double(list.attr("duration") ?? "") ?? 0
            let durations = duration > 0 ? Array(repeating: duration / timescale, count: media.count) : []
            return DashSegments(initURL: initURL, mediaURLs: media, durations: durations, bandwidth: bandwidth, codecs: codecs, totalSeconds: periodSeconds)
        }
        // SegmentBase or nothing at all: the BaseURL is the whole file.
        return DashSegments(initURL: nil, mediaURLs: [repBase], durations: periodSeconds > 0 ? [periodSeconds] : [],
                            bandwidth: bandwidth, codecs: codecs, totalSeconds: periodSeconds)
    }

    private struct Template {
        let media: String
        let initialization: String?
        let startNumber: Int64
        let timescale: Int64
        let duration: Int64
        let timeline: Node?
    }

    private static func mergedTemplate(outer: Node?, inner: Node?) -> Template? {
        guard outer != nil || inner != nil else { return nil }
        func attr(_ name: String) -> String? { inner?.attr(name) ?? outer?.attr(name) }
        guard let media = attr("media") else { return nil }
        return Template(media: media, initialization: attr("initialization"),
                        startNumber: Int64(attr("startNumber") ?? "") ?? 1,
                        timescale: Int64(attr("timescale") ?? "").flatMap { $0 > 0 ? $0 : nil } ?? 1,
                        duration: Int64(attr("duration") ?? "") ?? 0,
                        timeline: inner?.first("SegmentTimeline") ?? outer?.first("SegmentTimeline"))
    }

    /// Far more segments than any song is cut into (four hours in one-second pieces is 14,400). The
    /// manifest is the server's: a larger count (a huge `r`, a period of years) is broken, and listing
    /// it would hang the player and run out of memory.
    static let maxSegments: Int64 = 100_000

    private static func fromTemplate(_ template: Template, base: URL, repId: String, bandwidth: Int, codecs: String?,
                                     periodSeconds: Double, totalSeconds: Double) throws -> DashSegments {
        // (number, time, duration) of every segment.
        var segments: [(number: Int64, time: Int64, duration: Int64)] = []
        let tooMany = LosslessError.malformed("Manifest lists too many segments")
        if let timeline = template.timeline {
            var number = template.startNumber
            var time: Int64 = 0
            for s in timeline.all("S") {
                if let t = Int64(s.attr("t") ?? "") { time = t }
                guard let d = Int64(s.attr("d") ?? "") else { continue }
                var repeatCount = Int64(s.attr("r") ?? "") ?? 0
                if repeatCount < 0 {
                    // "Until the end of the period": count from the length (in Double: a long period
                    // in a fine timescale is past Int64, and converting it would trap).
                    let end = periodSeconds * Double(template.timescale)
                    let count = d > 0 && end > Double(time) ? ((end - Double(time)) / Double(d)).rounded(.up) : 0
                    repeatCount = count > Double(maxSegments) ? maxSegments : max(0, Int64(count) - 1)
                }
                guard repeatCount < maxSegments - Int64(segments.count) else { throw tooMany }
                for _ in 0...max(0, repeatCount) {
                    segments.append((number, time, d))
                    // Values past Int64 make wrong addresses (which then fail to load), not a trap.
                    number &+= 1
                    time &+= d
                }
            }
        } else {
            guard template.duration > 0, periodSeconds > 0 else {
                throw LosslessError.malformed("Template gives neither a timeline nor a segment duration")
            }
            let segmentSeconds = Double(template.duration) / Double(template.timescale)
            let wanted = (periodSeconds / segmentSeconds - 1e-6).rounded(.up)
            guard wanted <= Double(maxSegments) else { throw tooMany }
            let count = max(1, Int64(wanted))
            for i in 0..<count {
                segments.append((template.startNumber &+ i, i &* template.duration, template.duration))
            }
        }
        guard !segments.isEmpty else { throw LosslessError.malformed("Manifest lists no segments") }
        let initURL = template.initialization.map { resolve(base, fill($0, repId: repId, bandwidth: bandwidth, number: nil, time: nil)) }
        let media = segments.map { resolve(base, fill(template.media, repId: repId, bandwidth: bandwidth, number: $0.number, time: $0.time)) }
        var durations = segments.map { Double($0.duration) / Double(template.timescale) }
        // The last segment of a fixed-duration template is usually shorter than the rest.
        if template.timeline == nil, periodSeconds > 0, let last = durations.indices.last {
            durations[last] = max(0.1, periodSeconds - durations.dropLast().reduce(0, +))
        }
        return DashSegments(initURL: initURL, mediaURLs: media, durations: durations, bandwidth: bandwidth, codecs: codecs,
                            totalSeconds: periodSeconds > 0 ? periodSeconds : totalSeconds)
    }

    private static let identifier = try! NSRegularExpression(pattern: #"\$(RepresentationID|Number|Bandwidth|Time)(%0(\d+)d)?\$|\$\$"#)

    /// Substitutes the template identifiers, widths included.
    static func fill(_ template: String, repId: String, bandwidth: Int, number: Int64?, time: Int64?) -> String {
        let ns = template as NSString
        var out = ""
        var cursor = 0
        for match in identifier.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            cursor = match.range.location + match.range.length
            let whole = ns.substring(with: match.range)
            if whole == "$$" { out += "$"; continue }
            let name = ns.substring(with: match.range(at: 1))
            let width = match.range(at: 3).location != NSNotFound ? Int(ns.substring(with: match.range(at: 3))) : nil
            let value: Int64?
            switch name {
            case "RepresentationID": out += repId; continue
            case "Number": value = number
            case "Bandwidth": value = Int64(bandwidth)
            case "Time": value = time
            default: value = nil
            }
            guard let value else { out += whole; continue }
            // No number needs more than 20 digits; a width of billions would build a gigabyte string.
            out += width.map { String(format: "%0\(min($0, 64))lld", value) } ?? String(value)
        }
        out += ns.substring(from: cursor)
        return out
    }

    /// ISO 8601 durations as DASH writes them: PT1H2M3.5S, P0DT3M.
    static func parseDuration(_ text: String?) -> Double {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return 0 }
        let re = try! NSRegularExpression(pattern: #"^P(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$"#)
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return 0 }
        func part(_ i: Int) -> Double { m.range(at: i).location == NSNotFound ? 0 : Double(ns.substring(with: m.range(at: i))) ?? 0 }
        return part(1) * 86_400 + part(2) * 3_600 + part(3) * 60 + part(4)
    }

    private static func resolve(_ base: URL, _ reference: String?) -> URL {
        guard let reference = reference?.trimmingCharacters(in: .whitespacesAndNewlines), !reference.isEmpty else { return base }
        return URL(string: reference, relativeTo: base)?.absoluteURL ?? base
    }

    private static func isAudio(_ set: Node) -> Bool {
        set.attr("contentType")?.lowercased() == "audio"
            || set.attr("mimeType")?.lowercased().hasPrefix("audio/") == true
            || set.all("Representation").contains { $0.attr("mimeType")?.lowercased().hasPrefix("audio/") == true }
    }
}
