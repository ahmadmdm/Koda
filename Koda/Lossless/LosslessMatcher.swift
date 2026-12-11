import Foundation

/// Picks the server's copy of a YouTube song, or nothing (port of upstream `LosslessMatcher.kt`).
///
/// A candidate has to clear three bars - the title, the artist and, where both sides know it, the
/// length - and versions the request did not ask for (live, remix, acoustic, sped up...) are held
/// against it. No candidate clearing them is an honest "not on the server". Pure, so it is pinned
/// by unit tests.
nonisolated enum LosslessMatcher {
    /// Lengths further apart than this are different recordings.
    static let maxDurationGapSec = 12
    static let minTitleScore = 0.6

    // Remasters and "Taylor's Version" are left out on purpose: they are the same song to the
    // listener, and catalogues spell them differently.
    static let versionWords = [
        "live", "remix", "acoustic", "instrumental", "karaoke", "sped up", "slowed",
        "reverb", "nightcore", "cover", "demo", "radio edit", "extended",
        "a cappella", "acapella", "8d",
    ]

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants; a typo is a programming error caught by the tests.
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    /// Noise YouTube titles carry that a catalogue title never does.
    private static let youtubeNoise = regex(
        #"\((?:official|lyric|lyrics|audio|video|visuali[sz]er|music video|hd|hq|4k)[^)]*\)|\[(?:official|lyric|lyrics|audio|video|visuali[sz]er|music video|hd|hq|4k)[^\]]*\]"#)
    // A bracketed guest anywhere, or a bare "feat." to the end. A bare "with" stays: it is part of
    // too many real titles ("Stay With Me").
    private static let featuring = regex(
        #"[(\[]\s*(?:feat|ft|featuring|with)\b\.?[^)\]]*[)\]]|\s(?:feat|ft|featuring)\.?\s.*$"#)
    private static let artistSplit = regex(
        #"\s*(?:,|&|\band\b|\bx\b|\bvs\.?\b|\bfeat\.?\b|\bft\.?\b|\bfeaturing\b|\bwith\b|/|;)\s*"#)
    private static let nonWord = regex(#"[^\p{L}\p{N}]+"#)
    private static let spaces = regex(#"\s+"#)

    private static func replace(_ re: NSRegularExpression, in text: String, with template: String) -> String {
        re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// The text sent as the search: the clean title and the lead artist.
    static func query(title: String, artist: String) -> String {
        let clean = replace(spaces, in: replace(featuring, in: replace(youtubeNoise, in: title, with: " "), with: " "), with: " ")
            .trimmingCharacters(in: .whitespaces)
        let lead = artists(artist).first ?? ""
        return [clean.isEmpty ? title : clean, lead].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The best candidate for a song of `title` by `artist`, `durationMs` long (0 when unknown), or
    /// nil when none is convincing.
    static func pick(title: String, artist: String, durationMs: Int, candidates: [LosslessTrack]) -> LosslessTrack? {
        let wantedTitle = normalizeTitle(title)
        guard !wantedTitle.isEmpty else { return nil }
        let wantedArtists = artists(artist).map(normalize).filter { !$0.isEmpty }
        let wantedVersions = versions(in: title)
        let wantedSec = durationMs / 1000

        var best: (track: LosslessTrack, score: Double)?
        for candidate in candidates {
            let titleScore = titleScore(wantedTitle, normalizeTitle(candidate.title))
            if titleScore < minTitleScore { continue }

            let candidateArtists = artists(candidate.artist).map(normalize).filter { !$0.isEmpty }
            let artistScore = artistScore(wantedArtists, candidateArtists)
            // A server that names no artist cannot be checked; one that names a different one is a
            // different song.
            if !candidateArtists.isEmpty, !wantedArtists.isEmpty, artistScore == 0 { continue }

            let gap: Int? = wantedSec > 0 && candidate.durationSec > 0 ? abs(wantedSec - candidate.durationSec) : nil
            if let gap, gap > maxDurationGapSec { continue }
            let durationScore: Double = switch gap {
            case nil: 0.5
            case let g? where g <= 2: 1.0
            case let g? where g <= 5: 0.7
            default: 0.3
            }

            // A version the request did not name (or one it did that this copy lacks) is a
            // different recording.
            let candidateVersions = versions(in: candidate.title)
            let extra = candidateVersions.subtracting(wantedVersions).count
            let missing = wantedVersions.subtracting(candidateVersions).count
            let penalty = 0.6 * Double(extra) + 0.4 * Double(missing)

            let score = titleScore * 2.0 + artistScore * 1.5 + durationScore - penalty
            if score < 2.0 { continue }
            if best == nil || score > best!.score { best = (candidate, score) }
        }
        return best?.track
    }

    static func normalize(_ text: String) -> String {
        let decomposed = text.lowercased().decomposedStringWithCanonicalMapping
        let stripped = String(String.UnicodeScalarView(decomposed.unicodeScalars.filter { $0.properties.generalCategory != .nonspacingMark }))
            .replacingOccurrences(of: "&", with: " and ")
        return replace(spaces, in: replace(nonWord, in: stripped, with: " ").trimmingCharacters(in: .whitespaces), with: " ")
    }

    /// The title without YouTube's decorations and featured guests.
    static func normalizeTitle(_ title: String) -> String {
        normalize(replace(featuring, in: replace(youtubeNoise, in: title, with: " "), with: " "))
    }

    static func artists(_ artist: String) -> [String] {
        replace(artistSplit, in: artist, with: "\u{1}").components(separatedBy: "\u{1}")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func versions(in title: String) -> Set<String> {
        let normalized = " \(normalize(title)) "
        return Set(versionWords.filter { normalized.contains(" \($0) ") })
    }

    private static func titleScore(_ wanted: String, _ candidate: String) -> Double {
        if candidate.isEmpty { return 0 }
        if wanted == candidate { return 1 }
        let a = Set(wanted.split(separator: " ")), b = Set(candidate.split(separator: " "))
        let jaccard = Double(a.intersection(b).count) / Double(a.union(b).count)
        // "Song" against "Song - 2011 Remaster": the shorter is all there.
        let contained = candidate.hasPrefix(wanted) || wanted.hasPrefix(candidate)
        return contained ? max(0.8, jaccard) : jaccard
    }

    private static func artistScore(_ wanted: [String], _ candidate: [String]) -> Double {
        if wanted.isEmpty || candidate.isEmpty { return 0.5 }
        let hits = wanted.filter { w in candidate.contains { c in c == w || c.contains(w) || w.contains(c) } }.count
        if hits == 0 { return 0 }
        return candidate.map(normalize).contains(normalize(wanted[0])) ? 1.0 : 0.8
    }
}
