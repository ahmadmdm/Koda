import Foundation

// Sharing a song as a link on other services, found from the phone itself: Apple's iTunes Search and
// Deezer's search are asked directly, and the recording code (ISRC) Deezer reports is looked up on
// MusicBrainz for Spotify, Tidal and Amazon Music pages. If Spotify wasn't found that way, MusicBrainz
// is searched by title, artist and length. No server of Koda's and no song.link.
//
// Matching follows upstream Koda's `SongMatching.kt` (itself after idonthavespotify's approach,
// MIT): clean both titles, compare by character-bigram similarity, compare artists the same way,
// and require version tags (live, remix, sped up...) and lengths to agree. Anything short of a
// confident match is left out rather than shown.

/// The services a shared song can be linked on, in the order the share sheet lists them.
nonisolated enum MusicLinkService: String, CaseIterable, Identifiable, Sendable {
    case youtubeMusic, youtube, spotify, appleMusic, deezer, tidal, amazonMusic

    var id: String { rawValue }

    var name: String {
        switch self {
        case .youtubeMusic: "YouTube Music"
        case .youtube: "YouTube"
        case .spotify: "Spotify"
        case .appleMusic: "Apple Music"
        case .deezer: "Deezer"
        case .tidal: "Tidal"
        case .amazonMusic: "Amazon Music"
        }
    }

    var symbol: String {
        switch self {
        case .youtubeMusic: "music.note.house.fill"
        case .youtube: "play.rectangle.fill"
        case .spotify: "dot.radiowaves.right"
        case .appleMusic: "applelogo"
        case .deezer: "waveform"
        case .tidal: "water.waves"
        case .amazonMusic: "music.note"
        }
    }
}

/// Where one service stands for the song being shared.
nonisolated enum ServiceLink: Equatable, Sendable {
    case loading
    /// `isSearch` marks a link to the service's search rather than the song itself.
    case found(url: String, detail: String? = nil, isSearch: Bool = false)
    case missing
}

/// What is known about the song being shared, in matcher terms.
nonisolated struct SongQuery: Equatable, Sendable {
    var title: String
    /// Credited artists, one name each. Empty when the artist is unknown.
    var artists: [String]
    /// Length in milliseconds; 0 or less when unknown.
    var durationMs: Int
    /// A plain YouTube upload: its artist is a channel and its length may include an intro.
    var isUpload = false
}

/// A song as another service returned it.
nonisolated struct MatchCandidate: Equatable, Sendable {
    var title: String
    var artist: String
    var durationMs: Int
    var url: String
    var album: String? = nil
    var isrc: String? = nil
}

nonisolated struct VersionTag: Equatable, Sendable {
    var kind: String
    var detail: String = ""
}

nonisolated struct ParsedTitle: Equatable, Sendable {
    /// The title with tags, noise and features removed, bracketed words kept.
    var core: String
    /// `core` with every bracketed part removed too.
    var bare: String
    var versions: [VersionTag]
    var featured: [String]
}

// MARK: Regex helpers

nonisolated private extension NSRegularExpression {
    convenience init(_ pattern: String, caseInsensitive: Bool = false) {
        try! self.init(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }
    func matches(_ s: String) -> [NSTextCheckingResult] {
        matches(in: s, range: NSRange(s.startIndex..., in: s))
    }
    func firstMatch(_ s: String) -> NSTextCheckingResult? {
        firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
    }
    func replacing(_ s: String, with template: String) -> String {
        stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
    func whole(_ s: String) -> Bool {
        guard let m = firstMatch(s) else { return false }
        return m.range == NSRange(s.startIndex..., in: s)
    }
    func split(_ s: String) -> [String] {
        var parts: [String] = []
        var last = s.startIndex
        for m in matches(s) {
            guard let r = Range(m.range, in: s) else { continue }
            parts.append(String(s[last..<r.lowerBound]))
            last = r.upperBound
        }
        parts.append(String(s[last...]))
        return parts
    }
}

nonisolated private extension NSTextCheckingResult {
    func group(_ i: Int, in s: String) -> String {
        guard let r = Range(range(at: i), in: s) else { return "" }
        return String(s[r])
    }
}

// MARK: Text

nonisolated enum SongText {
    /// Lower case, compatibility forms folded, accents dropped from Latin, Greek and Cyrillic letters
    /// only, and everything that is not a letter, number or mark turned into a space. Marks stay on
    /// other scripts (Arabic harakat, Devanagari vowel signs) because there they are spelling.
    static func normalize(_ text: String) -> String {
        let folded = apostrophes.replacing(text.precomposedStringWithCompatibilityMapping.lowercased(), with: "")
            .replacingOccurrences(of: "&", with: " and ")
        var out = String.UnicodeScalarView()
        var baseAccented = false
        for scalar in folded.decomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark:
                if !baseAccented { out.append(scalar) }
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber:
                baseAccented = isAccentedScript(scalar)
                out.append(scalar)
            default:
                baseAccented = false
                out.append(" ")
            }
        }
        return spaces.replacing(String(out).precomposedStringWithCanonicalMapping, with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// `normalize` without spaces, so "AC/DC" meets "ACDC" and titles written without spaces compare
    /// like any other. A title of only symbols or emoji is compared as written instead.
    static func key(_ text: String) -> String {
        let compact = normalize(text).replacingOccurrences(of: " ", with: "")
        if !compact.isEmpty { return compact }
        return String(text.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace })
    }

    /// Sorensen-Dice similarity of the two keys' code-point pairs, 0 to 1.
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = key(a), y = key(b)
        if x.isEmpty || y.isEmpty { return 0 }
        if x == y { return 1 }
        let xs = bigrams(x), ys = bigrams(y)
        if xs.isEmpty || ys.isEmpty { return 0 }
        var counts: [String: Int] = [:]
        for pair in xs { counts[pair, default: 0] += 1 }
        var shared = 0
        for pair in ys where (counts[pair] ?? 0) > 0 {
            shared += 1
            counts[pair]! -= 1
        }
        return 2.0 * Double(shared) / Double(xs.count + ys.count)
    }

    private static func bigrams(_ text: String) -> [String] {
        let points = Array(text.unicodeScalars)
        guard points.count >= 2 else { return [] }
        return (0..<points.count - 1).map { String(String.UnicodeScalarView([points[$0], points[$0 + 1]])) }
    }

    private static func isAccentedScript(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x41...0x24F, 0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xFF21...0xFF5A: true // Latin
        case 0x370...0x3FF, 0x1F00...0x1FFF: true // Greek
        case 0x400...0x52F, 0x2DE0...0x2DFF, 0xA640...0xA69F: true // Cyrillic
        default: false
        }
    }

    private static let apostrophes = NSRegularExpression("['\u{2018}\u{2019}\u{02BC}`\u{00B4}]")
    fileprivate static let spaces = NSRegularExpression("\\s+")
}

/// Splits a display artist into names, for matching only: "A, B & C", "A x B", "A feat. B".
nonisolated func splitArtists(_ display: String) -> [String] {
    let parts = artistSeparators.split(display).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    if !parts.isEmpty { return parts }
    let whole = display.trimmingCharacters(in: .whitespaces)
    return whole.isEmpty ? [] : [whole]
}

nonisolated private let artistSeparators = NSRegularExpression(
    "\\s*,\\s*|\\s+&\\s+|\\s+x\\s+|\\s+and\\s+|\\s+(?:feat\\.?|ft\\.?|featuring|with)\\s+|\\s*/\\s*|\\s*،\\s*",
    caseInsensitive: true)

nonisolated enum TitleParser {
    static func parse(_ raw: String, artists: [String] = []) -> ParsedTitle {
        var title = raw.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
        var versions: [VersionTag] = []
        var featured: [String] = []

        // Bracketed parts: a tag, a feature or noise is taken out; anything else is part of the
        // title, as in "(I Can't Get No) Satisfaction".
        var kept = ""
        var last = title.startIndex
        for m in bracketed.matches(title) {
            guard let r = Range(m.range, in: title) else { continue }
            kept += title[last..<r.lowerBound]
            let inner = m.group(1, in: title).trimmingCharacters(in: .whitespaces)
            if !absorb(inner, &versions, &featured) { kept += title[r] }
            last = r.upperBound
        }
        kept += title[last...]
        title = kept

        // " - " parts after the first: "Song - Live at Wembley". A first part naming the artist is a
        // video title's "Artist - Song".
        let parts = dash.split(title).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if parts.count > 1 {
            let headKey = SongMatcher.artistKey(parts[0])
            let headIsArtist = artists.contains {
                let k = SongMatcher.artistKey($0)
                return k == headKey || SongText.similarity(k, headKey) >= 0.9
            }
            let body = headIsArtist ? Array(parts.dropFirst()) : parts
            var rest: [String] = []
            for (i, part) in body.enumerated() where i == 0 || !absorb(part, &versions, &featured) { rest.append(part) }
            title = rest.joined(separator: " - ")
        }

        // An unbracketed "feat." runs to the end of the title.
        if let m = featTail.firstMatch(title), let r = Range(m.range, in: title) {
            featured += splitArtists(m.group(2, in: title))
            title = String(title[..<r.lowerBound])
        }

        title = SongText.spaces.replacing(title, with: " ").trimmingCharacters(in: .whitespaces)
        while title.hasSuffix("-") || title.hasSuffix(" ") { title.removeLast() }
        if title.isEmpty { title = raw.trimmingCharacters(in: .whitespaces) }
        var bare = SongText.spaces.replacing(bracketed.replacing(title, with: " "), with: " ").trimmingCharacters(in: .whitespaces)
        if bare.isEmpty { bare = title }
        return ParsedTitle(core: title, bare: bare, versions: versions, featured: featured)
    }

    /// Files `text` as a feature, a version tag, or noise to drop; false when it belongs to the title.
    private static func absorb(_ text: String, _ versions: inout [VersionTag], _ featured: inout [String]) -> Bool {
        if let m = featHead.firstMatch(text) {
            featured += splitArtists(m.group(2, in: text))
            return true
        }
        let words = SongText.normalize(text)
        if words.isEmpty { return false }
        if let t = tag(words) { versions.append(t); return true }
        return isNeutral(words) || isNoise(words)
    }

    /// The tag a bracket or dash part names, if it changes what is heard.
    static func tag(_ words: String) -> VersionTag? {
        let tokens = words.split(separator: " ").map(String.init)
        func has(_ w: String...) -> Bool { w.contains { tokens.contains($0) } }
        func detail(_ drop: String...) -> String { tokens.filter { !drop.contains($0) && !filler.contains($0) }.joined(separator: " ") }
        if has("remix", "rmx", "rework", "bootleg", "flip", "vip", "mashup") || (has("mix") && !has("original", "album", "radio", "extended")) {
            return VersionTag(kind: "remix", detail: detail("remix", "rmx", "rework", "bootleg", "flip", "vip", "mashup", "mix", "edit"))
        }
        if has("live", "unplugged") || words.hasPrefix("en vivo") || words.hasPrefix("ao vivo") { return VersionTag(kind: "live") }
        if has("acoustic", "stripped") { return VersionTag(kind: "acoustic") }
        if has("instrumental", "inst") || words.contains("off vocal") { return VersionTag(kind: "instrumental") }
        if has("nightcore") || words.contains("sped up") || words.contains("speed up") { return VersionTag(kind: "sped up") }
        if has("slowed", "reverb") { return VersionTag(kind: "slowed") }
        if has("karaoke") { return VersionTag(kind: "karaoke") }
        if has("acapella", "acappella") || words.contains("a cappella") { return VersionTag(kind: "acapella") }
        if has("cover") { return VersionTag(kind: "cover") }
        if has("demo") { return VersionTag(kind: "demo") }
        if has("extended") { return VersionTag(kind: "extended") }
        if has("edit") && !has("radio", "single", "album", "clean", "explicit") { return VersionTag(kind: "remix", detail: detail("edit")) }
        if tokens.last == "version", tokens.count > 1, !isNeutral(words) { return VersionTag(kind: "version", detail: detail("version")) }
        return nil
    }

    /// A tag naming the same recording: remasters, clean or explicit, album or single cut, a soundtrack.
    private static func isNeutral(_ words: String) -> Bool {
        let tokens = words.split(separator: " ").map(String.init)
        if tokens.allSatisfy({ $0.allSatisfy(\.isNumber) || neutralWords.contains($0) }) { return true }
        if tokens.contains(where: { $0.hasPrefix("remaster") }) { return true }
        if let first = tokens.first, ["from", "prod", "produced", "theme", "soundtrack", "ost"].contains(first) { return true }
        return neutralPhrases.contains { words.contains($0) }
    }

    private static func isNoise(_ words: String) -> Bool {
        words.split(separator: " ").allSatisfy { noiseWords.contains(String($0)) }
    }

    private static let bracketed = NSRegularExpression("[(\\[{【〔]([^)\\]}】〕]*)[)\\]}】〕]")
    private static let dash = NSRegularExpression("\\s+[-\u{2013}\u{2014}]\\s+")
    private static let featHead = NSRegularExpression("^(feat\\.?|ft\\.?|featuring|with)\\s+(.+)$", caseInsensitive: true)
    private static let featTail = NSRegularExpression("\\s(feat\\.?|ft\\.?|featuring)\\s+(.+)$", caseInsensitive: true)
    private static let filler: Set<String> = ["version", "the", "a", "by", "x", "and", "official", "extended", "radio", "edit", "s"]
    private static let neutralWords: Set<String> = [
        "remaster", "remastered", "explicit", "clean", "dirty", "mono", "stereo", "deluxe", "bonus", "track",
        "single", "album", "version", "radio", "edit", "original", "mix", "lp", "ep", "uncensored", "censored",
    ]
    private static let neutralPhrases = [
        "album version", "single version", "radio edit", "radio version", "original version",
        "original mix", "remastered version", "explicit version", "clean version", "bonus track",
    ]
    private static let noiseWords: Set<String> = [
        "official", "video", "music", "audio", "lyric", "lyrics", "visualizer", "visualiser", "hd", "hq",
        "4k", "mv", "m", "v", "color", "colour", "coded", "full", "song", "clip", "officiel", "videoclip",
        "performance", "with", "subtitles", "sub", "eng", "han", "rom", "the", "new",
    ]
}

nonisolated enum SongMatcher {
    static let minTitle = 0.85
    static let minTitleLoose = 0.92
    static let minArtist = 0.8

    /// How well `candidate` matches `query`, 0 to 1, or nil when it is not a confident match.
    static func score(_ query: SongQuery, _ candidate: MatchCandidate) -> Double? {
        let uploadArtist = query.isUpload ? uploadHead.firstMatch(query.title).map { $0.group(1, in: query.title) } : nil
        let named = query.artists + [uploadArtist].compactMap { $0 }
        let ours = TitleParser.parse(query.title, artists: named)
        var queryArtists: [String] = []
        for key in (named + ours.featured).map(artistKey) where !key.isEmpty && !queryArtists.contains(key) { queryArtists.append(key) }
        let theirArtists = splitArtists(candidate.artist).map(artistKey).filter { !$0.isEmpty }
        let theirs = TitleParser.parse(candidate.title, artists: splitArtists(candidate.artist))

        guard versionsAgree(ours.versions, theirs.versions) else { return nil }
        let title = titleScore(ours, theirs)
        let diff: Double? = query.durationMs > 0 && candidate.durationMs > 0
            ? Double(abs(query.durationMs - candidate.durationMs)) / 1000 : nil

        if queryArtists.isEmpty {
            // No artist to go on: only an exact title at the same length will do.
            guard title >= 1, let diff, diff <= 2 else { return nil }
            return 0.6 * title + 0.1
        }
        let loose = query.isUpload || diff == nil
        guard title >= (loose ? minTitleLoose : minTitle) else { return nil }
        let artist = artistScore(queryArtists, theirArtists + theirs.featured.map(artistKey))
        guard artist >= minArtist else { return nil }
        let limit = query.isUpload ? 30.0 : 10.0
        let durationScore: Double
        if let diff {
            if diff > limit { return nil }
            durationScore = diff <= 3 ? 1 : 1 - (diff - 3) / (limit - 3)
        } else {
            durationScore = 0.5
        }
        return 0.6 * title + 0.3 * artist + 0.1 * durationScore
    }

    /// The best confident match, or nil. Ties go to the service's own ranking.
    static func best(_ query: SongQuery, _ candidates: [MatchCandidate]) -> MatchCandidate? {
        var best: MatchCandidate?
        var bestScore = 0.0
        for c in candidates {
            guard let s = score(query, c), s > bestScore else { continue }
            best = c
            bestScore = s
        }
        return best
    }

    private static func titleScore(_ a: ParsedTitle, _ b: ParsedTitle) -> Double {
        [(a.core, b.core), (a.bare, b.bare), (a.core, b.bare), (a.bare, b.core)].map { SongText.similarity($0, $1) }.max() ?? 0
    }

    /// Every version that changes the sound must be on both sides, and two remixes by the same hand.
    static func versionsAgree(_ a: [VersionTag], _ b: [VersionTag]) -> Bool {
        let kindsA = Set(a.map(\.kind)), kindsB = Set(b.map(\.kind))
        guard kindsA == kindsB else { return false }
        for kind in kindsA {
            let da = a.filter { $0.kind == kind }.map(\.detail).filter { !$0.isEmpty }
            let db = b.filter { $0.kind == kind }.map(\.detail).filter { !$0.isEmpty }
            if da.isEmpty || db.isEmpty { continue }
            let agree = da.contains { x in
                db.contains { y in
                    let kx = SongText.key(x), ky = SongText.key(y)
                    return SongText.similarity(x, y) >= 0.8 || kx.contains(ky) || ky.contains(kx)
                }
            }
            if !agree { return false }
        }
        return true
    }

    private static func artistScore(_ ours: [String], _ theirs: [String]) -> Double {
        var best = 0.0
        for a in ours { for b in theirs where !a.isEmpty && !b.isEmpty {
            let contained = min(a.count, b.count) >= 3 && (a.contains(b) || b.contains(a))
            best = max(best, contained ? 1 : SongText.similarity(a, b))
        } }
        return best
    }

    /// An artist name as compared: channel decorations ("- Topic", "VEVO", "Official") removed.
    static func artistKey(_ name: String) -> String {
        var key = SongText.key(topic.replacing(name, with: ""))
        for suffix in ["vevo", "official", "officiel"] where key.count > suffix.count + 1 && key.hasSuffix(suffix) {
            key.removeLast(suffix.count)
        }
        return key
    }

    private static let uploadHead = NSRegularExpression("^\\s*([^-\u{2013}\u{2014}]+?)\\s+[-\u{2013}\u{2014}]\\s+\\S")
    private static let topic = NSRegularExpression("\\s*-\\s*topic\\s*$", caseInsensitive: true)
}

// MARK: Queries and links

nonisolated enum SongLinkQueries {
    static let maxQuery = 80

    /// A title fit for a search box: tags, features and upload noise removed, quotes dropped.
    static func searchTitle(_ title: String, artists: [String]) -> String {
        let parsed = TitleParser.parse(title, artists: artists)
        let cleaned = SongText.spaces.replacing(quotes.replacing(parsed.core, with: " "), with: " ").trimmingCharacters(in: .whitespaces)
        return truncate(cleaned.isEmpty ? quotes.replacing(title, with: " ").trimmingCharacters(in: .whitespaces) : cleaned)
    }

    /// The words of each version tag, so a live take is searched for as one.
    static func versionWords(_ title: String) -> String {
        TitleParser.parse(title).versions.map { tag in
            [tag.detail, tag.kind == "version" ? "version" : tag.kind].filter { !$0.isEmpty }.joined(separator: " ")
        }.joined(separator: " ")
    }

    /// Cut at a word boundary; a title without spaces (Chinese, Japanese) where it reaches the limit.
    static func truncate(_ text: String, max: Int = maxQuery) -> String {
        guard text.count > max else { return text }
        let cut = String(text.prefix(max))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) >= max / 2 {
            return String(cut[..<space]).trimmingCharacters(in: .whitespaces)
        }
        return cut.trimmingCharacters(in: .whitespaces)
    }

    static func deezerStrictQuery(title: String, artist: String?) -> String {
        let t = SongText.spaces.replacing(quotes.replacing(title, with: " "), with: " ").trimmingCharacters(in: .whitespaces)
        let a = artist.map { SongText.spaces.replacing(quotes.replacing($0, with: " "), with: " ").trimmingCharacters(in: .whitespaces) } ?? ""
        return a.isEmpty ? "track:\"\(t)\"" : "artist:\"\(a)\" track:\"\(t)\""
    }

    static func plainQuery(_ parts: String?...) -> String {
        truncate(parts.compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " "), max: maxQuery * 2)
    }

    /// The country the iTunes catalogue is searched in: the device's region, else the US.
    static func itunesCountry(_ locale: Locale) -> String {
        let code = (locale.region?.identifier ?? "").uppercased()
        return code.count == 2 && code.allSatisfy({ ("A"..."Z").contains($0) }) ? code : "US"
    }

    static func encode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? text
    }

    static func youtubeMusic(_ videoId: String) -> String { "https://music.youtube.com/watch?v=\(encode(videoId))" }
    static func youtube(_ videoId: String) -> String { "https://www.youtube.com/watch?v=\(encode(videoId))" }

    /// A Spotify search scoped to a recording code, not a direct track link.
    static func spotifyIsrcSearch(_ isrc: String) -> String? {
        let code = isrc.uppercased()
        return isrcPattern.whole(code) ? "https://open.spotify.com/search/isrc%3A\(code)" : nil
    }

    static func spotifySearch(title: String, artist: String?) -> String {
        "https://open.spotify.com/search/" + encode(plainQuery(title, artist))
    }

    static func deezerTrack(_ url: String) -> String? {
        guard let id = URL(string: url)?.lastPathComponent, !id.isEmpty, id.allSatisfy(\.isASCII), id.allSatisfy(\.isNumber) else { return nil }
        return "https://api.deezer.com/track/\(id)"
    }

    static func musicBrainzISRC(_ isrc: String) -> String? {
        isrcPattern.whole(isrc) ? "https://musicbrainz.org/ws/2/isrc/\(isrc)?inc=url-rels&fmt=json" : nil
    }

    static func musicBrainzSearch(_ query: SongQuery) -> String? {
        guard let artist = query.artists.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              !query.title.trimmingCharacters(in: .whitespaces).isEmpty, query.durationMs > 0 else { return nil }
        let title = plainQuery(searchTitle(query.title, artists: query.artists), versionWords(query.title))
        func phrase(_ v: String) -> String { "\"" + v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let terms = "recording:\(phrase(title)) AND artist:\(phrase(truncate(artist)))"
        return "https://musicbrainz.org/ws/2/recording?query=\(encode(terms))&limit=10&fmt=json"
    }

    static func musicBrainzRecording(_ id: String) -> String? {
        let lower = id.lowercased()
        return recordingId.whole(lower) ? "https://musicbrainz.org/ws/2/recording/\(lower)?inc=url-rels&fmt=json" : nil
    }

    static let isrcPattern = NSRegularExpression("^[A-Z]{2}[A-Z0-9]{3}\\d{7}$")
    private static let recordingId = NSRegularExpression("^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$")
    private static let quotes = NSRegularExpression("[\"“”„«»]")
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}

// MARK: Parsers

/// Reads each service's answer. Anything unexpected reads as nothing found, never as an error.
nonisolated enum SongLinkParsers {
    static func deezer(_ data: Data) -> [MatchCandidate] {
        J(data: data)["data"].array.compactMap { item in
            guard let title = item["title"].string, !title.isEmpty,
                  let link = item["link"].string, isOn(link, "deezer.com") else { return nil }
            let isrc = item["isrc"].string?.uppercased()
            return MatchCandidate(title: title, artist: item["artist"]["name"].string ?? "",
                                  durationMs: (item["duration"].int ?? 0) * 1000,
                                  url: link.replacingOccurrences(of: "http://", with: "https://"),
                                  album: item["album"]["title"].string.flatMap { $0.isEmpty ? nil : $0 },
                                  isrc: isrc.flatMap { SongLinkQueries.isrcPattern.whole($0) ? $0 : nil })
        }
    }

    static func itunes(_ data: Data) -> [MatchCandidate] {
        J(data: data)["results"].array.compactMap { item in
            guard item["kind"].string == "song", let title = item["trackName"].string, !title.isEmpty,
                  let link = item["trackViewUrl"].string, isOn(link, "music.apple.com") || isOn(link, "itunes.apple.com") else { return nil }
            return MatchCandidate(title: title, artist: item["artistName"].string ?? "",
                                  durationMs: item["trackTimeMillis"].int ?? 0, url: appleMusicLink(link),
                                  album: item["collectionName"].string.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    static func deezerISRC(_ data: Data) -> String? {
        guard let code = J(data: data)["isrc"].string?.uppercased(), SongLinkQueries.isrcPattern.whole(code) else { return nil }
        return code
    }

    /// An ISRC is strong evidence, but only relations on a recording row whose title matches are used.
    static func musicBrainzISRC(_ data: Data, query: SongQuery) -> [MusicLinkService: String] {
        let wanted = TitleParser.parse(query.title, artists: query.artists)
        var links: [MusicLinkService: String] = [:]
        for row in J(data: data)["recordings"].array {
            guard let title = recordingTitle(row) else { continue }
            let found = TitleParser.parse(title)
            guard SongText.key(wanted.core) == SongText.key(found.core),
                  SongMatcher.versionsAgree(wanted.versions, found.versions) else { continue }
            for (service, url) in recordingLinks(row) where links[service] == nil { links[service] = url }
        }
        return links
    }

    /// A text search needs a matching title, artist, version and a known length.
    static func musicBrainzMatch(_ data: Data, query: SongQuery) -> MatchCandidate? {
        guard query.durationMs > 0, query.artists.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let candidates = J(data: data)["recordings"].array.compactMap { row -> MatchCandidate? in
            guard let title = recordingTitle(row), let id = row["id"].string,
                  let url = SongLinkQueries.musicBrainzRecording(id) else { return nil }
            let length = row["length"].int ?? 0
            guard length > 0, abs(length - query.durationMs) <= 8000 else { return nil }
            let artists = row["artist-credit"].array.compactMap { credit -> String? in
                if let n = credit["name"].string, !n.isEmpty { return n }
                if let n = credit["artist"]["name"].string, !n.isEmpty { return n }
                return nil
            }.joined(separator: ", ")
            guard !artists.isEmpty else { return nil }
            return MatchCandidate(title: title, artist: artists, durationMs: length, url: url)
        }
        return SongMatcher.best(query, candidates)
    }

    static func musicBrainzRecording(_ data: Data, requestedURL: String) -> [MusicLinkService: String] {
        let row = J(data: data)
        guard let id = row["id"].string, SongLinkQueries.musicBrainzRecording(id) == requestedURL else { return [:] }
        return recordingLinks(row)
    }

    private static func recordingTitle(_ row: J) -> String? {
        guard let title = row["title"].string, !title.isEmpty else { return nil }
        let note = row["disambiguation"].string ?? ""
        // MusicBrainz sometimes puts "live" or "acoustic" here instead of in the title.
        if let version = TitleParser.tag(SongText.normalize(note)),
           !TitleParser.parse(title).versions.contains(where: { $0.kind == version.kind }) {
            return "\(title) (\(note))"
        }
        return title
    }

    private static func recordingLinks(_ row: J) -> [MusicLinkService: String] {
        var links: [MusicLinkService: String] = [:]
        for rel in row["relations"].array {
            guard let url = rel["url"]["resource"].string, let service = serviceOf(url), links[service] == nil else { continue }
            links[service] = url
        }
        return links
    }

    /// Which service a MusicBrainz link is a track page on. Only https links to one track count.
    static func serviceOf(_ url: String) -> MusicLinkService? {
        guard let comps = URLComponents(string: url), comps.scheme == "https", let host = comps.host?.lowercased() else { return nil }
        let path = comps.path, query = comps.query ?? ""
        if host == "open.spotify.com", path.hasPrefix("/track/") { return .spotify }
        if host == "tidal.com" || host == "listen.tidal.com", path.hasPrefix("/track/") || path.hasPrefix("/browse/track/") { return .tidal }
        if host == "music.apple.com", path.contains("/song/") || query.contains("i=") { return .appleMusic }
        if host == "music.amazon.com", path.hasPrefix("/tracks/") || query.contains("trackAsin=") { return .amazonMusic }
        return nil
    }

    /// iTunes answers with tracking parameters on the link; the plain song link is what a friend needs.
    static func appleMusicLink(_ url: String) -> String {
        guard let comps = URLComponents(string: url) else { return url }
        let base = "https://music.apple.com\(comps.percentEncodedPath)"
        if let track = (comps.percentEncodedQuery ?? "").split(separator: "&").first(where: { $0.hasPrefix("i=") }) {
            return "\(base)?\(track)"
        }
        return base
    }

    private static func isOn(_ url: String, _ domain: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        return host == domain || host.hasSuffix("." + domain)
    }
}

/// The Spotify row: a direct track link when MusicBrainz had one, else Spotify's own search for the
/// recording code, or for title and artist, labelled as a search.
nonisolated func spotifyServiceLink(direct: String?, isrc: String?, title: String, artist: String?, album: String?) -> ServiceLink {
    if let direct { return .found(url: direct, detail: album) }
    let search = isrc.flatMap(SongLinkQueries.spotifyIsrcSearch) ?? SongLinkQueries.spotifySearch(title: title, artist: artist)
    return .found(url: search, isSearch: true)
}

// MARK: Lookup

/// Uses the ISRC first, then a bounded, independent recording search when Spotify is still missing.
nonisolated struct MusicBrainzLookup: Sendable {
    var fetch: @Sendable (String) async -> Data?

    func links(_ query: SongQuery, isrc: String?) async -> [MusicLinkService: String] {
        var byCode: [MusicLinkService: String] = [:]
        if let url = isrc.flatMap(SongLinkQueries.musicBrainzISRC), let data = await fetch(url) {
            byCode = SongLinkParsers.musicBrainzISRC(data, query: query)
        }
        if byCode[.spotify] != nil { return byCode }
        guard let search = SongLinkQueries.musicBrainzSearch(query), let data = await fetch(search),
              let match = SongLinkParsers.musicBrainzMatch(data, query: query) else { return byCode }
        guard let recording = await fetch(match.url) else { return byCode }
        // Links already found by the exact recording code win.
        return SongLinkParsers.musicBrainzRecording(recording, requestedURL: match.url).merging(byCode) { _, code in code }
    }
}

/// Finds a song on other services. Every service answers on its own: one failing or timing out marks
/// only its row as not found. Results are cached for the session.
@MainActor
enum SongLinkFinder {
    private static var cache: [String: [MusicLinkService: ServiceLink]] = [:]

    static func query(for song: Song) -> SongQuery {
        let unknown = song.artist.trimmingCharacters(in: .whitespaces).isEmpty
        return SongQuery(title: song.title, artists: unknown ? [] : splitArtists(song.artist),
                         durationMs: (song.duration ?? 0) * 1000, isUpload: song.isVideo)
    }

    /// Calls `update` with the whole state each time a service answers; returns when all have.
    static func find(_ song: Song, update: @escaping @MainActor ([MusicLinkService: ServiceLink]) -> Void) async {
        if let cached = cache[song.id] { update(cached); return }
        let query = query(for: song)
        let title = SongLinkQueries.searchTitle(song.title, artists: query.artists)
        let artist = query.artists.first
        let versions = SongLinkQueries.versionWords(song.title)

        let box = StateBox()
        if !song.isLocal {
            box.state[.youtubeMusic] = .found(url: SongLinkQueries.youtubeMusic(song.id))
            box.state[.youtube] = .found(url: SongLinkQueries.youtube(song.id))
        }
        box.state[.spotify] = .loading
        box.state[.appleMusic] = .loading
        box.state[.deezer] = .loading
        update(box.state)

        // Two independent lookups; unstructured tasks, cancelled with this one.
        let apple = Task { await appleRow(query, title: title, artist: artist, versions: versions, box: box, update: update) }
        let deezer = Task { await deezerRows(query, title: title, artist: artist, versions: versions, box: box, update: update) }
        await withTaskCancellationHandler {
            await apple.value
            await deezer.value
        } onCancel: {
            apple.cancel()
            deezer.cancel()
        }
        if !box.state.values.contains(.loading) {
            if cache.count > 50 { cache.removeAll() }
            cache[song.id] = box.state
        }
    }

    private static func appleRow(_ query: SongQuery, title: String, artist: String?, versions: String, box: StateBox,
                                 update: @MainActor ([MusicLinkService: ServiceLink]) -> Void) async {
        if let apple = await searchApple(query, title: title, artist: artist, versions: versions) {
            box.state[.appleMusic] = .found(url: apple.url, detail: apple.album)
        } else if box.state[.appleMusic] == .loading {
            box.state[.appleMusic] = .missing
        }
        update(box.state)
    }

    /// Deezer, then MusicBrainz from Deezer's recording code (or a search) for Spotify, Tidal and Amazon.
    private static func deezerRows(_ query: SongQuery, title: String, artist: String?, versions: String, box: StateBox,
                                   update: @MainActor ([MusicLinkService: ServiceLink]) -> Void) async {
        let deezer = await searchDeezer(query, title: title, artist: artist, versions: versions)
        box.state[.deezer] = deezer.map { .found(url: $0.url, detail: $0.album) } ?? .missing
        update(box.state)
        var isrc = deezer?.isrc
        if isrc == nil, let track = deezer.flatMap({ SongLinkQueries.deezerTrack($0.url) }), let data = await get(track) {
            isrc = SongLinkParsers.deezerISRC(data)
        }
        let brainz = await MusicBrainzLookup(fetch: { await getMusicBrainz($0) }).links(query, isrc: isrc)
        box.state[.spotify] = spotifyServiceLink(direct: brainz[.spotify], isrc: isrc, title: title, artist: artist, album: deezer?.album)
        if case .found = box.state[.appleMusic] {} else if let url = brainz[.appleMusic] {
            box.state[.appleMusic] = .found(url: url, detail: deezer?.album)
        }
        if let url = brainz[.tidal] { box.state[.tidal] = .found(url: url) }
        if let url = brainz[.amazonMusic] { box.state[.amazonMusic] = .found(url: url) }
        update(box.state)
    }

    @MainActor private final class StateBox { var state: [MusicLinkService: ServiceLink] = [:] }

    private static func searchApple(_ query: SongQuery, title: String, artist: String?, versions: String) async -> MatchCandidate? {
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [.init(name: "term", value: SongLinkQueries.plainQuery(title, artist, versions)),
                            .init(name: "media", value: "music"), .init(name: "entity", value: "song"),
                            .init(name: "limit", value: "25"), .init(name: "country", value: SongLinkQueries.itunesCountry(.current))]
        guard let url = comps.url?.absoluteString, let data = await get(url) else { return nil }
        return SongMatcher.best(query, SongLinkParsers.itunes(data))
    }

    /// Deezer's field search first, which is precise; its plain search when that finds nothing confident.
    private static func searchDeezer(_ query: SongQuery, title: String, artist: String?, versions: String) async -> MatchCandidate? {
        for q in [SongLinkQueries.deezerStrictQuery(title: title, artist: artist), SongLinkQueries.plainQuery(title, artist, versions)] {
            var comps = URLComponents(string: "https://api.deezer.com/search")!
            comps.queryItems = [.init(name: "q", value: q), .init(name: "limit", value: "25")]
            guard let url = comps.url?.absoluteString, let data = await get(url) else { continue }
            if let best = SongMatcher.best(query, SongLinkParsers.deezer(data)) { return best }
        }
        return nil
    }

    private static var nextMusicBrainzRequest = ContinuousClock.now

    /// MusicBrainz asks apps not to start requests more than once a second, and to name themselves.
    private static func getMusicBrainz(_ url: String) async -> Data? {
        let start = max(ContinuousClock.now, nextMusicBrainzRequest)
        nextMusicBrainzRequest = start + .milliseconds(1100)
        try? await Task.sleep(until: start)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
        return await get(url, agent: "Koda-iOS/\(version) ( https://github.com/Ivorisnoob/Koda )")
    }

    @concurrent nonisolated private static func get(_ url: String, agent: String = "Koda iOS (https://github.com/Ivorisnoob/Koda)") async -> Data? {
        guard let url = URL(string: url) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }
}
