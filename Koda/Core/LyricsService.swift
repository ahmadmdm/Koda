import Foundation

/// Lyrics from LRCLIB (word-timed where it has them, otherwise line-timed) with YouTube Music's
/// plain lyrics as the fallback. (Upstream's dead sources, NetEase and SimpMusic, were never ported.)
enum LyricsService {
    @MainActor private static var cache: [String: Lyrics] = [:]

    @MainActor static func lyrics(for song: Song, duration: Double?) async -> Lyrics? {
        let cached = cache[song.id]
        if let cached { return cached }
        var result: Lyrics?
        if let lrc = await lrclib(song: song, duration: duration) { result = lrc }
        else if let plain = await MusicAPI.youtubeLyrics(for: song.id), !plain.isEmpty {
            result = Lyrics(synced: [], plain: plain, source: "YouTube Music")
        }
        if let result {
            // One entry per song played (word-timed lyrics run to tens of kilobytes): bounded, or a
            // player left running for days grows until iOS ends it.
            if cache.count >= 100 { cache.removeAll() }
            cache[song.id] = result
        }
        return result
    }

    nonisolated private static func cleanTitle(_ title: String) -> String {
        var t = title
        for pattern in [#"\s*[\(\[][^\)\]]*(official|video|lyric|audio|visualizer|mv|hd|4k)[^\)\]]*[\)\]]"#, #"\s*\|.*$"#] {
            t = t.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Off the main actor: JSON and LRC parsing of a whole song's lyrics.
    @concurrent nonisolated private static func lrclib(song: Song, duration: Double?) async -> Lyrics? {
        let artist = song.artist.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? song.artist
        var comps = URLComponents(string: "https://lrclib.net/api/get")!
        comps.queryItems = [.init(name: "track_name", value: cleanTitle(song.title)), .init(name: "artist_name", value: artist)]
        if let album = song.album { comps.queryItems?.append(.init(name: "album_name", value: album)) }
        if let d = duration ?? song.duration.map(Double.init), d > 0 { comps.queryItems?.append(.init(name: "duration", value: String(Int(d)))) }
        var json = await fetch(comps.url)
        if json == nil || !(json?["syncedLyrics"].string?.isEmpty == false || json?["plainLyrics"].string?.isEmpty == false) {
            var search = URLComponents(string: "https://lrclib.net/api/search")!
            search.queryItems = [.init(name: "track_name", value: cleanTitle(song.title)), .init(name: "artist_name", value: artist)]
            if let list = await fetch(search.url) {
                json = list.array.first { $0["syncedLyrics"].string?.isEmpty == false } ?? list.array.first
            }
        }
        guard let json else { return nil }
        // Word-timed lyrics, for the songs LRCLIB has them for; anything unexpected in the field
        // falls back to the line-synced lyrics.
        if let file = json["lyricsfile"].string, !file.isEmpty, let lines = LrcLibLyricsfile.parse(file) {
            return Lyrics(synced: lines, plain: json["plainLyrics"].string, source: "LRCLIB")
        }
        if let synced = json["syncedLyrics"].string, !synced.isEmpty {
            let lines = parseLRC(synced)
            if !lines.isEmpty { return Lyrics(synced: lines, plain: json["plainLyrics"].string, source: "LRCLIB") }
        }
        if let plain = json["plainLyrics"].string, !plain.isEmpty { return Lyrics(synced: [], plain: plain, source: "LRCLIB") }
        return nil
    }

    nonisolated private static func fetch(_ url: URL?) async -> J? {
        guard let url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Koda iOS (https://github.com/Ivorisnoob/Koda)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return J(data: data)
    }

    nonisolated static func parseLRC(_ text: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        let regex = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\]"#)
        for raw in text.components(separatedBy: .newlines) {
            let ns = raw as NSString
            let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let body = ns.substring(from: last.range.location + last.range.length).trimmingCharacters(in: .whitespaces)
            for m in matches {
                let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
                lines.append(LyricLine(id: 0, time: min * 60 + sec, text: body))
            }
        }
        return lines.sorted { $0.time < $1.time }.enumerated().map { LyricLine(id: $0.offset, time: $0.element.time, text: $0.element.text) }
    }
}

/// A timed word or syllable of a lyric line. A word carries its own trailing space where it ends;
/// syllables of one word carry none.
nonisolated struct LyricWord: Hashable, Sendable {
    var time: Double
    var end: Double
    var text: String
}

nonisolated extension LyricWord {
    /// Joins the syllables of each word into one, so a word is coloured as a whole: scripts whose
    /// letters join (Arabic) or combine must not be split mid-word, or the joins break.
    static func wholeWords(_ spans: [LyricWord]) -> [LyricWord] {
        var words: [LyricWord] = []
        var current: LyricWord?
        for span in spans {
            if var word = current {
                word.text += span.text
                word.end = max(word.end, span.end)
                current = word
            } else {
                current = span
            }
            if let word = current, word.text.last?.isWhitespace == true {
                words.append(word)
                current = nil
            }
        }
        if let current { words.append(current) }
        return words
    }
}

/// LRCLIB's word-timed lyrics: the `lyricsfile` field next to `syncedLyrics` (with `hasWordSync`),
/// a small YAML document, after upstream Koda's `LrcLibLyricsfile.kt` (checked December 2026):
///
///     lines:
///     - text: "That's that me espresso "
///       start_ms: 16774
///       end_ms: 18890
///       words:
///       - text: "That's "
///         start_ms: 16774
///         end_ms: 17049
///
/// A parenthesised line that overlaps the one before it is that line's background vocals. Only
/// these shapes are read, not YAML at large: anything else returns nil.
nonisolated enum LrcLibLyricsfile {
    private struct Timed { var text = ""; var start = -1; var end = -1 }
    private struct Entry { var timed = Timed(); var words: [Timed] = [] }

    static func parse(_ content: String) -> [LyricLine]? {
        guard let entries = readEntries(content) else { return nil }
        var lines: [LyricLine] = []
        var previousEnd = -1
        for entry in entries {
            var spans: [LyricWord] = []
            for (i, word) in entry.words.enumerated() {
                // The last word's trailing space ends the line, not a word inside it.
                var text = word.text
                if i == entry.words.count - 1 { while text.last?.isWhitespace == true { text.removeLast() } }
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                spans.append(LyricWord(time: Double(word.start) / 1000, end: Double(max(word.end, word.start)) / 1000, text: text))
            }
            var text = entry.timed.text.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { text = spans.map(\.text).joined().trimmingCharacters(in: .whitespaces) }
            guard !text.isEmpty else { continue }

            if var previous = lines.last, previous.background.isEmpty, text.hasPrefix("("), text.hasSuffix(")"),
               entry.timed.start < previousEnd, !spans.isEmpty {
                previous.background = spans
                previous.backgroundText = text
                lines[lines.count - 1] = previous
                continue
            }
            lines.append(LyricLine(id: lines.count, time: Double(entry.timed.start) / 1000, text: text, words: spans))
            previousEnd = entry.timed.end
        }
        guard !lines.isEmpty, lines.contains(where: { !$0.words.isEmpty }) else { return nil }
        return lines
    }

    /// The `lines` list. Indentation tells a line's `- ` from a word's: the first item under
    /// `lines:` sets the line indent, and items further in belong to that line's `words`.
    private static func readEntries(_ content: String) -> [Entry]? {
        var entries: [Entry] = []
        var inLines = false
        var lineIndent = -1
        var target: (entry: Int, word: Int?)?
        for raw in content.components(separatedBy: .newlines) {
            guard !raw.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let indent = raw.prefix { $0 == " " }.count
            var body = String(raw.dropFirst(indent))
            if indent == 0, !body.hasPrefix("- ") {
                inLines = body.hasPrefix("lines:")
                target = nil
                continue
            }
            guard inLines else { continue }
            if body.hasPrefix("- ") {
                if lineIndent < 0 { lineIndent = indent }
                if indent <= lineIndent {
                    entries.append(Entry())
                    target = (entries.count - 1, nil)
                } else {
                    guard !entries.isEmpty else { return nil }
                    entries[entries.count - 1].words.append(Timed())
                    target = (entries.count - 1, entries[entries.count - 1].words.count - 1)
                }
                body = String(body.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard let t = target, let colon = body.firstIndex(of: ":"), colon > body.startIndex else { continue }
            let key = body[..<colon].trimmingCharacters(in: .whitespaces)
            let value = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            func set(_ change: (inout Timed) -> Void) {
                if let w = t.word { change(&entries[t.entry].words[w]) } else { change(&entries[t.entry].timed) }
            }
            switch key {
            case "text":
                guard let text = unquote(value) else { return nil }
                set { $0.text = text }
            case "start_ms":
                guard let n = Int(value) else { return nil }
                set { $0.start = n }
            case "end_ms":
                guard let n = Int(value) else { return nil }
                set { $0.end = n }
            default: continue
            }
        }
        guard !entries.isEmpty,
              !entries.contains(where: { $0.timed.start < 0 || $0.words.contains { $0.start < 0 || $0.end < $0.start } }) else { return nil }
        return entries
    }

    /// A YAML scalar on one line: double-quoted, single-quoted or plain.
    static func unquote(_ value: String) -> String? {
        if value.hasPrefix("\"") {
            guard value.count >= 2, value.hasSuffix("\"") else { return nil }
            let inner = Array(value.dropFirst().dropLast())
            var out = ""
            var i = 0
            while i < inner.count {
                let c = inner[i]
                guard c == "\\" else { out.append(c); i += 1; continue }
                guard i + 1 < inner.count else { return nil }
                let next = inner[i + 1]
                switch next {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "u":
                    let hex = String(inner[min(i + 2, inner.count)..<min(i + 6, inner.count)])
                    guard let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) else { return nil }
                    out.unicodeScalars.append(scalar)
                    i += 4
                default: out.append(next)
                }
                i += 2
            }
            return out
        }
        if value.hasPrefix("'") {
            guard value.count >= 2, value.hasSuffix("'") else { return nil }
            return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return value
    }
}
