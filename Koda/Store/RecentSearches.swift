import Foundation

/// Recent searches: the rules for the lists the music and video searches show while nothing is
/// typed. The lists themselves live in the active profile's library (`LibraryData.musicSearches` /
/// `videoSearches`), so they are per profile, kept on this device, part of a backup, and leave with
/// a deleted profile like the rest of its library.
nonisolated enum RecentSearches {
    /// The most kept, and shown, per list.
    static let limit = 20
    /// `UserDefaults` key of Settings › Privacy › Save Searches (on when nothing is stored).
    static let enabledKey = "saveSearches"

    /// Whether searches are saved at all (the Settings switch).
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        // Launch arguments can supply "NO" as a string. Match @AppStorage's
        // conversion and only default to saving when there is no setting.
        defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey)
    }

    /// The query as it is kept: trimmed, nil when nothing is left.
    static func cleaned(_ query: String) -> String? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? nil : q
    }

    /// What two queries are compared by: case, diacritics (Arabic harakat included) and width
    /// folded, inner runs of spaces collapsed.
    static func matchKey(_ query: String) -> String {
        // Foundation's diacritic folding leaves Arabic vowel marks intact.
        let letters = query.unicodeScalars.filter { !(0x064B...0x0652).contains($0.value) && $0.value != 0x0670 }
        return String(letters).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `list` with `query` at the top, any earlier copy of it removed, capped at `limit`.
    static func inserting(_ query: String, into list: [String]) -> [String] {
        guard let q = cleaned(query) else { return list }
        let key = matchKey(q)
        var out = [q]
        out += list.filter { matchKey($0) != key }
        return deduplicated(out)
    }

    /// `list` without `query` (or any spelling of it that matches).
    static func removing(_ query: String, from list: [String]) -> [String] {
        let key = matchKey(query)
        return list.filter { matchKey($0) != key }
    }

    /// The first copy of each query, empty ones dropped, at most `limit`: what is shown, and what
    /// is kept after a write (libraries from older builds kept 30 with only a case check).
    static func deduplicated(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in list {
            guard let q = cleaned(raw), seen.insert(matchKey(q)).inserted else { continue }
            out.append(q)
            if out.count == limit { break }
        }
        return out
    }
}

extension LibraryStore {
    /// The recent searches to show for `mode`, newest first.
    func recentSearches(_ mode: AppMode) -> [String] {
        RecentSearches.deduplicated(mode == .music ? data.musicSearches : data.videoSearches)
    }

    /// Records a submitted (or tapped) search. Nothing is recorded while incognito is on or
    /// saving searches is turned off. Returns whether it was recorded.
    @discardableResult
    func recordSearch(_ query: String, mode: AppMode,
                      incognito: Bool = IncognitoMode.isOn,
                      saving: Bool = RecentSearches.isEnabled()) -> Bool {
        guard !incognito, saving, RecentSearches.cleaned(query) != nil else { return false }
        setSearches(RecentSearches.inserting(query, into: mode == .music ? data.musicSearches : data.videoSearches), mode)
        return true
    }

    func removeSearch(_ query: String, mode: AppMode) {
        setSearches(RecentSearches.removing(query, from: mode == .music ? data.musicSearches : data.videoSearches), mode)
    }

    /// Clears one list, or both when `mode` is nil.
    func clearSearches(_ mode: AppMode? = nil) {
        if mode != .video, !data.musicSearches.isEmpty { data.musicSearches = [] }
        if mode != .music, !data.videoSearches.isEmpty { data.videoSearches = [] }
    }

    private func setSearches(_ list: [String], _ mode: AppMode) {
        switch mode {
        case .music: if list != data.musicSearches { data.musicSearches = list }
        case .video: if list != data.videoSearches { data.videoSearches = list }
        }
    }
}
