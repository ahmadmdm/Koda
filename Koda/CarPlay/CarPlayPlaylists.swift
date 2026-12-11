import Foundation

/// Where a playlist on the car screen comes from. `key` identifies it across rebuilds, for the
/// "now playing" mark and for the playlists played recently in the car.
nonisolated enum CarPlayPlaylistSource: Hashable, Sendable {
    case liked
    case downloads
    case local(UUID)
    /// A playlist in the signed-in account's YouTube Music library (browse id).
    case account(String)
    /// A playlist saved in Koda's own library (browse id).
    case saved(String)

    var key: String {
        switch self {
        case .liked: "liked"
        case .downloads: "downloads"
        case .local(let id): "local:\(id.uuidString)"
        case .account(let id), .saved(let id): "remote:\(Self.normalized(id))"
        }
    }

    /// The browse id of a remote playlist, which can be loaded page by page.
    var browseId: String? {
        switch self {
        case .account(let id), .saved(let id): id
        default: nil
        }
    }

    /// "VLPL…" and "PL…" are the same playlist.
    static func normalized(_ id: String) -> String { id.hasPrefix("VL") ? String(id.dropFirst(2)) : id }
}

/// One playlist row: what it is, what to show, and (when known) how many songs it has.
nonisolated struct CarPlayPlaylistEntry: Hashable, Sendable {
    var source: CarPlayPlaylistSource
    var title: String
    var detail: String
    var artwork: URL?
    var count: Int?
    /// A hue in 0...1 for a drawn cover when the playlist has no artwork.
    var hue: Double = 0.95

    var symbol: String {
        switch source {
        case .liked: "heart.fill"
        case .downloads: "arrow.down.circle.fill"
        default: "music.note.list"
        }
    }
}

/// How far loading the account's playlists got.
nonisolated enum CarPlayAccountState: String, Equatable, Sendable {
    case signedOut, loading, loaded, offline, failed
}

nonisolated enum CarPlayPlaylistRow: Hashable, Sendable {
    case playlist(CarPlayPlaylistEntry)
    case loading
    /// Not signed in: a hint to sign in on the iPhone.
    case signedOut
    /// No connection and nothing cached: the local playlists and downloads still work.
    case offline
    /// The account's library didn't load: tap to try again.
    case failed
}

nonisolated struct CarPlayPlaylistSection: Hashable, Sendable {
    var header: String?
    var rows: [CarPlayPlaylistRow]
}

/// Everything the Playlists tab is built from, read once so the layout below is plain and testable.
nonisolated struct CarPlayPlaylistInputs: Sendable {
    var liked: [Song] = []
    var downloads: [Song] = []
    var local: [LocalPlaylist] = []
    /// Playlists saved in Koda's own library (albums are left out).
    var saved: [MusicCard] = []
    var account: [MusicCard] = []
    var accountState: CarPlayAccountState = .signedOut
    var accountName: String?
}

nonisolated enum CarPlayPlaylistCatalog {
    /// The account's own "Liked music" playlist.
    static let likedMusicId = "VLLM"

    static func songCount(_ count: Int) -> String { String(localized: "\(count) songs") }

    static func likedEntry(_ songs: [Song]) -> CarPlayPlaylistEntry {
        CarPlayPlaylistEntry(source: .liked, title: String(localized: "Liked songs"), detail: songCount(songs.count),
                             artwork: nil, count: songs.count, hue: 0.97)
    }

    static func downloadsEntry(_ songs: [Song]) -> CarPlayPlaylistEntry {
        let detail = songs.isEmpty ? songCount(0) : String(localized: "\(songs.count) songs, no signal needed")
        return CarPlayPlaylistEntry(source: .downloads, title: String(localized: "Downloads"), detail: detail,
                                    artwork: nil, count: songs.count, hue: 0.33)
    }

    static func localEntry(_ p: LocalPlaylist) -> CarPlayPlaylistEntry {
        CarPlayPlaylistEntry(source: .local(p.id), title: p.name, detail: songCount(p.songs.count),
                             artwork: p.songs.first(where: { $0.artwork != nil })?.artwork, count: p.songs.count, hue: p.coverHue)
    }

    static func remoteEntry(_ card: MusicCard, saved: Bool) -> CarPlayPlaylistEntry {
        CarPlayPlaylistEntry(source: saved ? .saved(card.id) : .account(card.id), title: card.title,
                             detail: cleanSubtitle(card.subtitle), artwork: card.artwork, count: songCount(in: card.subtitle),
                             hue: hue(card.id))
    }

    static func likedMusicEntry() -> CarPlayPlaylistEntry {
        CarPlayPlaylistEntry(source: .account(likedMusicId), title: String(localized: "Liked music"),
                             detail: String(localized: "YouTube Music"), artwork: nil, count: nil, hue: 0.0)
    }

    /// The Playlists tab: Liked songs and Downloads first (they work without a signal), then the
    /// playlists made in Koda, the account's YouTube Music playlists, and the saved ones.
    static func sections(_ inputs: CarPlayPlaylistInputs) -> [CarPlayPlaylistSection] {
        var sections = [CarPlayPlaylistSection(header: nil, rows: [.playlist(likedEntry(inputs.liked)),
                                                                   .playlist(downloadsEntry(inputs.downloads))])]
        if !inputs.local.isEmpty {
            sections.append(CarPlayPlaylistSection(header: String(localized: "Your playlists"),
                                                   rows: inputs.local.map { .playlist(localEntry($0)) }))
        }

        let accountHeader = inputs.accountName.map { String(localized: "YouTube Music · \($0)") } ?? String(localized: "YouTube Music")
        var accountIds = Set<String>()
        switch inputs.accountState {
        case .signedOut:
            sections.append(CarPlayPlaylistSection(header: String(localized: "YouTube Music"), rows: [.signedOut]))
        default:
            var rows: [CarPlayPlaylistRow] = [.playlist(likedMusicEntry())]
            for card in inputs.account where card.kind == .playlist {
                let key = CarPlayPlaylistSource.normalized(card.id)
                guard key != "LM", accountIds.insert(key).inserted else { continue }
                rows.append(.playlist(remoteEntry(card, saved: false)))
            }
            // Cached playlists stay on screen while they refresh or when there is no signal.
            if accountIds.isEmpty {
                switch inputs.accountState {
                case .loading: rows.append(.loading)
                case .offline: rows.append(.offline)
                case .failed: rows.append(.failed)
                default: break
                }
            }
            sections.append(CarPlayPlaylistSection(header: accountHeader, rows: rows))
        }

        var seen = accountIds
        let saved = inputs.saved.filter { $0.kind == .playlist && seen.insert(CarPlayPlaylistSource.normalized($0.id)).inserted }
        if !saved.isEmpty {
            sections.append(CarPlayPlaylistSection(header: String(localized: "Saved playlists"),
                                                   rows: saved.map { .playlist(remoteEntry($0, saved: true)) }))
        }
        return sections
    }

    /// The playlists for Home's "Your playlists" row: those played in the car most recently first,
    /// then the rest in the Playlists tab's order, without empty ones.
    static func homeShelf(_ entries: [CarPlayPlaylistEntry], recentKeys: [String], limit: Int) -> [CarPlayPlaylistEntry] {
        let playable = entries.filter { $0.count != 0 }
        var byKey: [String: CarPlayPlaylistEntry] = [:]
        for e in playable where byKey[e.source.key] == nil { byKey[e.source.key] = e }
        var seen = Set<String>()
        let recent = recentKeys.compactMap { byKey[$0] }
        return Array((recent + playable).filter { seen.insert($0.source.key).inserted }.prefix(max(0, limit)))
    }

    /// The most recently played first, without repeats, at most `limit`.
    static func remember(_ key: String, in keys: [String], limit: Int = 12) -> [String] {
        Array(([key] + keys.filter { $0 != key }).prefix(limit))
    }

    /// "Playlist • Ahmad • 25 songs" → "Ahmad • 25 songs": the kind is obvious on this screen.
    static func cleanSubtitle(_ subtitle: String) -> String {
        let parts = subtitle.components(separatedBy: " • ")
        guard parts.count > 1, ["playlist", "قائمة تشغيل"].contains(parts[0].lowercased()) else { return subtitle }
        return parts.dropFirst().joined(separator: " • ")
    }

    /// The song count in a YouTube Music subtitle ("… • 25 songs"), when it says one.
    static func songCount(in subtitle: String) -> Int? {
        for part in subtitle.components(separatedBy: " • ").reversed() {
            let words = part.split(separator: " ")
            guard words.count == 2, ["song", "songs", "track", "tracks"].contains(words[1].lowercased()) else { continue }
            if let n = Int(words[0].filter(\.isNumber)) { return n }
        }
        return nil
    }

    static func hue(_ id: String) -> Double {
        Double(id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }) / 65535
    }
}

/// The songs of a long playlist, loaded a page at a time up to what a car list can show.
nonisolated struct CarPlaySongPager: Sendable {
    private(set) var songs: [Song] = []
    private(set) var continuation: String?
    /// The most songs kept: the car's item limit less the rows around the songs.
    let cap: Int
    var isLoading = false
    var failed = false

    init(cap: Int) { self.cap = max(1, cap) }

    /// The item limit less the Play/Shuffle rows and the "load more" row.
    static func cap(maximumItemCount: Int, reservedRows: Int) -> Int { max(1, maximumItemCount - reservedRows) }

    /// Starts again from a first page.
    mutating func reset(_ first: [Song], next: String?) {
        songs = []
        continuation = nil
        append(first, next: next)
    }

    /// Adds a page, skipping songs already shown, and stops paging once the list is full or a
    /// page brings nothing new (a token that loops would otherwise load forever).
    mutating func append(_ page: [Song], next: String?) {
        var seen = Set(songs.map(\.id))
        let fresh = page.filter { seen.insert($0.id).inserted }
        songs += fresh.prefix(max(0, cap - songs.count))
        continuation = songs.count >= cap || (fresh.isEmpty && !page.isEmpty) || next?.isEmpty != false ? nil : next
        isLoading = false
        failed = false
    }

    var canLoadMore: Bool { continuation != nil && songs.count < cap }

    /// Loads the next pages on its own up to this many songs; past it a "load more" row asks.
    static let automaticLimit = 100

    var shouldLoadAutomatically: Bool { canLoadMore && !isLoading && !failed && songs.count < Self.automaticLimit }
}
