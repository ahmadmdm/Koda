import Foundation

// MARK: Model

/// Where a regional category's songs come from.
nonisolated enum RegionalSource: Codable, Hashable, Sendable {
    /// The chart country's "Top 100 songs" playlist (found through search), with its charts page.
    case topSongs
    /// The chart country's "Top 20 trending" playlist on the charts page.
    case trending
    /// YouTube Music's New releases page and its new-releases mix.
    case newReleases
    /// A YouTube Music genre (`FEmusic_moods_and_genres_category` params). The query backs it when
    /// the genre page comes back empty (a changed params value, an outage).
    case genre(params: String, fallbackQuery: String)
    /// No YouTube genre matches: a songs search, plus the featured playlists (from a playlist search
    /// and from `parentGenre`'s page) whose titles contain one of `keywords`.
    case search(query: String, keywords: [String], parentGenre: String?)
}

/// One chip: a stable id, a localized title, an SF Symbol, and its source.
nonisolated struct RegionalCategory: Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var symbol: String
    var source: RegionalSource

    /// Charts change daily; genres and searches change slowly.
    var timeToLive: TimeInterval {
        switch source {
        case .topSongs, .trending: 3 * 3600
        case .newReleases: 6 * 3600
        case .genre, .search: 12 * 3600
        }
    }
}

/// What a category page shows: songs to play, then shelves of playlists, albums, videos and artists.
nonisolated struct RegionalCategoryPage: Codable, Sendable {
    var songs: [Song]
    var shelves: [MusicShelf]
    var date: Date = .now
}

// MARK: Region → categories

nonisolated enum RegionalCatalog {
    enum Group: Equatable { case gulf, egypt, levant, iraq, maghreb, otherArab, nonArab }

    static let gulf: Set<String> = ["SA", "AE", "KW", "QA", "BH", "OM"]
    static let levant: Set<String> = ["LB", "SY", "JO", "PS"]
    static let maghreb: Set<String> = ["MA", "DZ", "TN", "LY", "MR"]
    static let otherArab: Set<String> = ["YE", "SD", "SO", "DJ", "KM"]
    static var arab: Set<String> { gulf.union(levant).union(maghreb).union(otherArab).union(["EG", "IQ"]) }

    static func group(_ region: String) -> Group {
        let r = region.uppercased()
        if gulf.contains(r) { return .gulf }
        if r == "EG" { return .egypt }
        if levant.contains(r) { return .levant }
        if r == "IQ" { return .iraq }
        if maghreb.contains(r) { return .maghreb }
        if otherArab.contains(r) { return .otherArab }
        return .nonArab
    }

    static func isArab(_ region: String) -> Bool { group(region) != .nonArab }

    /// Countries YouTube Music has charts for (the country menu on `FEmusic_charts`, December 2026).
    static let chartCountries: Set<String> = [
        "AE", "AR", "AT", "AU", "BE", "BO", "BR", "CA", "CH", "CL", "CO", "CR", "CZ", "DE", "DK", "DO", "EC", "EE",
        "EG", "ES", "FI", "FR", "GB", "GT", "HK", "HN", "HU", "ID", "IE", "IL", "IN", "IS", "IT", "JP", "KE", "KR",
        "LU", "MX", "MY", "NG", "NI", "NL", "NO", "NZ", "PA", "PE", "PH", "PL", "PT", "PY", "RO", "RS", "RU", "SA",
        "SE", "SG", "SV", "TH", "TR", "TW", "TZ", "UA", "UG", "US", "UY", "VN", "ZA", "ZW",
    ]

    /// The charts to show for a region: its own, else the nearest Arab chart, else the global one ("ZZ").
    static func chartCountry(for region: String) -> String {
        let r = region.uppercased()
        if chartCountries.contains(r) { return r }
        if gulf.contains(r) || r == "IQ" || r == "YE" { return "SA" }
        if r == "SD" || r == "LY" { return "EG" }
        if isArab(r) { return "AE" }
        return "ZZ"
    }

    // MARK: Genres YouTube Music offers (the params are the same in every region and language).

    struct Genre { var id, params, query, symbol: String; var title: String }

    static var genres: [String: Genre] {
        let list: [Genre] = [
            Genre(id: "arabic", params: "ggMPOg1uX0hibDduTmdwM0Uz", query: "اغاني عربية", symbol: "music.note", title: String(localized: "Arabic")),
            Genre(id: "khaleeji", params: "ggMPOg1uX3B5UlMzM3VYY3Uz", query: "اغاني خليجية", symbol: "sun.max.fill", title: String(localized: "Khaleeji")),
            Genre(id: "iraqi", params: "ggMPOg1uX0c0NUJRMWpGeHJp", query: "اغاني عراقية", symbol: "music.quarternote.3", title: String(localized: "Iraqi")),
            Genre(id: "arabicHipHop", params: "ggMPOg1uXzdLR2FYc0ZSb29u", query: "راب عربي", symbol: "mic.fill", title: String(localized: "Arabic hip-hop")),
            Genre(id: "pop", params: "ggMPOg1uX1BmNzc2V2p0YXJ5", query: "pop hits", symbol: "sparkles", title: String(localized: "Pop")),
            Genre(id: "hipHop", params: "ggMPOg1uX3hsYzNnREVwRnk1", query: "hip hop hits", symbol: "headphones", title: String(localized: "Hip-hop")),
            Genre(id: "rnb", params: "ggMPOg1uX2JxQ2hxc2J5UFhR", query: "r&b soul", symbol: "heart.fill", title: String(localized: "R&B & soul")),
            Genre(id: "dance", params: "ggMPOg1uX1NPTld3SDN3WGs4", query: "dance electronic", symbol: "waveform", title: String(localized: "Dance & electronic")),
            Genre(id: "rock", params: "ggMPOg1uXzJKTm5jUEZ5Uzlu", query: "rock", symbol: "guitars.fill", title: String(localized: "Rock")),
            Genre(id: "indie", params: "ggMPOg1uX21NWWpBbU01SDgy", query: "indie alternative", symbol: "leaf.fill", title: String(localized: "Indie & alternative")),
            Genre(id: "latin", params: "ggMPOg1uX29wWTRjMHV1dWN5", query: "latin hits", symbol: "flame.fill", title: String(localized: "Latin")),
            Genre(id: "kpop", params: "ggMPOg1uX0JrbjBDOFFPSzJW", query: "k-pop", symbol: "star.fill", title: String(localized: "K-Pop")),
            Genre(id: "jpop", params: "ggMPOg1uXzAwSjVITDBZckJR", query: "j-pop", symbol: "star.circle.fill", title: String(localized: "J-Pop")),
            Genre(id: "mandopop", params: "ggMPOg1uX2hXVUQwc0JTNXlE", query: "mandopop", symbol: "star.square.fill", title: String(localized: "Mandopop & cantopop")),
            Genre(id: "bollywood", params: "ggMPOg1uX2hacTRJOU5KcndD", query: "bollywood songs", symbol: "film.fill", title: String(localized: "Bollywood & Indian")),
            Genre(id: "african", params: "ggMPOg1uX0UzWGxlRE5jMDVk", query: "afrobeats", symbol: "globe.europe.africa.fill", title: String(localized: "African")),
            Genre(id: "reggae", params: "ggMPOg1uX1JUc2lFcDFuUUth", query: "reggae", symbol: "sun.horizon.fill", title: String(localized: "Reggae & caribbean")),
            Genre(id: "classical", params: "ggMPOg1uX1N4VmduTmdUR3dm", query: "classical music", symbol: "pianokeys", title: String(localized: "Classical")),
            Genre(id: "jazz", params: "ggMPOg1uX3lPcDFRaE9wM1BS", query: "jazz", symbol: "music.mic", title: String(localized: "Jazz")),
            Genre(id: "blues", params: "ggMPOg1uX2NXUkgxdW0zUHJp", query: "blues", symbol: "music.note.list", title: String(localized: "Blues")),
            Genre(id: "metal", params: "ggMPOg1uXzdlSXhKZ0hMV1Z4", query: "metal", symbol: "bolt.fill", title: String(localized: "Metal")),
            Genre(id: "decades", params: "ggMPOg1uX29qdlBRVzNRYlJs", query: "throwback hits", symbol: "clock.arrow.circlepath", title: String(localized: "Decades")),
        ]
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    // MARK: Arabic categories YouTube has no genre for: searched.

    struct Searched { var id, query, symbol: String; var keywords: [String]; var parent: String?; var title: String }

    static var searched: [String: Searched] {
        let list: [Searched] = [
            Searched(id: "egyptian", query: "اغاني مصرية", symbol: "music.note.house.fill", keywords: ["مصر", "مصري", "مصريه", "مصرية"], parent: "arabic", title: String(localized: "Egyptian")),
            Searched(id: "levant", query: "اغاني لبنانية", symbol: "tree.fill", keywords: ["لبنان", "لبناني", "شامي", "شامية", "الشام", "سوري"], parent: "arabic", title: String(localized: "Lebanese & Levantine")),
            Searched(id: "shilat", query: "شيلات", symbol: "person.wave.2.fill", keywords: ["شيلات", "شيلة", "شيله"], parent: "khaleeji", title: String(localized: "Shilat")),
            Searched(id: "anasheed", query: "اناشيد", symbol: "moon.stars.fill", keywords: ["أناشيد", "اناشيد", "نشيد", "إنشاد", "انشاد"], parent: nil, title: String(localized: "Anasheed")),
            Searched(id: "tarab", query: "طرب اصيل", symbol: "music.quarternote.3", keywords: ["طرب", "tarab", "زمن الفن الجميل"], parent: "arabic", title: String(localized: "Tarab")),
            Searched(id: "mahraganat", query: "مهرجانات", symbol: "speaker.wave.3.fill", keywords: ["مهرجان", "مهرجانات"], parent: "arabic", title: String(localized: "Mahraganat")),
            Searched(id: "shaabi", query: "اغاني شعبي مصري", symbol: "person.3.fill", keywords: ["شعبي", "هيصة", "فرفشة"], parent: "arabic", title: String(localized: "Shaabi")),
            Searched(id: "maghrebi", query: "اغاني مغربية", symbol: "map.fill", keywords: ["مغرب", "مغربي", "مغربية", "مغاربي", "مغاربية"], parent: "arabic", title: String(localized: "Maghrebi")),
            Searched(id: "rai", query: "اغاني راي", symbol: "music.note.tv", keywords: ["راي", "rai"], parent: "arabic", title: String(localized: "Rai")),
            Searched(id: "dabke", query: "دبكة", symbol: "figure.socialdance", keywords: ["دبك", "دبكات"], parent: "arabic", title: String(localized: "Dabke")),
            Searched(id: "yemeni", query: "اغاني يمنية", symbol: "mountain.2.fill", keywords: ["يمن", "يمني", "يمنية", "صنعاني"], parent: "khaleeji", title: String(localized: "Yemeni")),
            Searched(id: "sudanese", query: "اغاني سودانية", symbol: "drop.fill", keywords: ["سودان", "سوداني", "سودانية"], parent: "arabic", title: String(localized: "Sudanese")),
        ]
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    /// Category ids for a region, most relevant first. "top", "trending" and "new" are the charts
    /// and New releases; the rest are genre or searched ids.
    static func categoryIds(for region: String) -> [String] {
        let international = ["pop", "hipHop", "dance", "rnb"]
        switch group(region) {
        case .gulf:
            return ["top", "trending", "khaleeji", "new", "shilat", "arabic", "egyptian", "levant", "iraqi",
                    "tarab", "anasheed", "arabicHipHop"] + international
        case .egypt:
            return ["top", "trending", "egyptian", "mahraganat", "shaabi", "new", "arabic", "tarab", "arabicHipHop",
                    "levant", "khaleeji", "anasheed"] + international
        case .levant:
            return ["top", "trending", "levant", "arabic", "dabke", "new", "egyptian", "tarab", "khaleeji",
                    "iraqi", "arabicHipHop", "anasheed"] + international
        case .iraq:
            return ["top", "trending", "iraqi", "arabic", "khaleeji", "new", "levant", "egyptian", "tarab",
                    "shilat", "anasheed", "arabicHipHop"] + international
        case .maghreb:
            return ["top", "trending", "maghrebi", "rai", "arabic", "new", "egyptian", "levant", "arabicHipHop",
                    "tarab", "khaleeji", "anasheed"] + international
        case .otherArab:
            let local = region.uppercased() == "YE" ? ["yemeni", "khaleeji"] : region.uppercased() == "SD" ? ["sudanese", "arabic"] : []
            return ["top", "trending"] + local + ["arabic", "khaleeji", "new", "egyptian", "levant", "tarab",
                    "anasheed", "arabicHipHop"].filter { !local.contains($0) } + international
        case .nonArab:
            return ["top", "trending", "new"] + localGenres(region) + ["pop", "hipHop", "rnb", "dance", "rock", "indie",
                    "latin", "kpop", "jpop", "bollywood", "african", "reggae", "classical", "jazz", "metal", "blues",
                    "decades", "arabic"].filter { !localGenres(region).contains($0) }
        }
    }

    /// Genres that lead for a non-Arab region, in YouTube Music's own genre list.
    static func localGenres(_ region: String) -> [String] {
        let r = region.uppercased()
        let latin: Set<String> = ["MX", "AR", "CO", "CL", "PE", "ES", "BO", "CR", "DO", "EC", "GT", "HN", "NI", "PA", "PY", "SV", "UY", "VE", "PR", "BR", "CU"]
        let african: Set<String> = ["NG", "KE", "ZA", "TZ", "UG", "ZW", "GH", "SN", "CI", "CM", "ET"]
        if latin.contains(r) { return ["latin"] }
        if african.contains(r) { return ["african"] }
        switch r {
        case "IN", "PK", "BD", "NP", "LK": return ["bollywood"]
        case "KR": return ["kpop"]
        case "JP": return ["jpop"]
        case "TW", "HK", "CN", "SG", "MO": return ["mandopop"]
        case "JM", "TT", "BS", "BB": return ["reggae"]
        default: return []
        }
    }

    static func categories(for region: String) -> [RegionalCategory] {
        let genres = genres, searched = searched
        return categoryIds(for: region).compactMap { id -> RegionalCategory? in
            switch id {
            case "top":
                return RegionalCategory(id: id, title: topTitle(for: region), symbol: "chart.line.uptrend.xyaxis", source: .topSongs)
            case "trending":
                return RegionalCategory(id: id, title: String(localized: "Trending now"), symbol: "flame.fill", source: .trending)
            case "new":
                return RegionalCategory(id: id, title: String(localized: "New songs"), symbol: "sparkles", source: .newReleases)
            default:
                if let g = genres[id] {
                    return RegionalCategory(id: id, title: g.title, symbol: g.symbol, source: .genre(params: g.params, fallbackQuery: g.query))
                }
                if let s = searched[id] {
                    return RegionalCategory(id: id, title: s.title, symbol: s.symbol,
                                            source: .search(query: s.query, keywords: s.keywords, parentGenre: s.parent.flatMap { genres[$0]?.params }))
                }
                return nil
            }
        }
    }

    // MARK: Country names

    static func topTitle(for region: String) -> String {
        let country = chartCountry(for: region)
        if country == "ZZ" { return String(localized: "Most played worldwide") }
        return String(localized: "Most played in \(shortCountryName(country))")
    }

    /// The country's name in the app's language, with the long Arabic forms shortened.
    static func shortCountryName(_ code: String) -> String {
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        if language == "ar" {
            let short = ["SA": "السعودية", "AE": "الإمارات", "US": "الولايات المتحدة", "GB": "المملكة المتحدة"]
            if let s = short[code] { return s }
        }
        return Locale(identifier: language).localizedString(forRegionCode: code) ?? code
    }

    /// The English name YouTube's chart playlists are found by ("Top 100 Songs Saudi Arabia").
    static func englishCountryName(_ code: String) -> String {
        code == "ZZ" ? "Global" : Locale(identifier: "en_US").localizedString(forRegionCode: code) ?? code
    }
}

// MARK: Fetching and parsing

/// The charts page of one country: its playlists (top videos, trending) and its top artists.
nonisolated struct RegionalCharts: Sendable {
    var playlists: [MusicCard]
    var artists: [MusicCard]

    /// "Top 20 trending" is the album-style (`OLAK5uy`) playlist among the chart playlists.
    var trending: MusicCard? { playlists.first { $0.id.hasPrefix("VLOLAK5uy") || $0.id.hasPrefix("OLAK5uy") } }
}

nonisolated extension MusicAPI {
    /// Featured (YouTube Music editorial) playlists only, not community ones.
    static let featuredPlaylistsParams = "EgeKAQQoADgBagwQDhAKEAMQBRAJEAQ%3D"
    /// YouTube's chart playlists all share this prefix.
    static let chartPlaylistPrefix = "VLPL4fGSI1pDJn"

    @concurrent static func regionalCharts(country: String) async throws -> RegionalCharts {
        let root = try await api.music("browse", ["browseId": "FEmusic_charts", "formData": ["selectedValues": [country]]])
        return parseCharts(root)
    }

    static func parseCharts(_ root: J) -> RegionalCharts {
        let shelves = root.findAll("musicCarouselShelfRenderer").compactMap(parseCarousel)
        let items = shelves.flatMap(\.items)
        return RegionalCharts(playlists: items.filter { $0.kind == .playlist || $0.kind == .album },
                              artists: items.filter { $0.kind == .artist })
    }

    /// The "Top 100 songs" chart playlist among search results: a chart playlist that is not one of
    /// the charts page's video playlists, and not a videos chart.
    static func pickTopSongsPlaylist(_ cards: [MusicCard], excluding: Set<String>) -> MusicCard? {
        cards.first { card in
            card.id.hasPrefix(chartPlaylistPrefix) && !excluding.contains(card.id)
                && !["فيديو", "video", "Video"].contains { card.title.contains($0) }
        }
    }

    /// A genre page: its songs shelf (list rows) becomes the song list; its playlists, music videos
    /// and albums stay shelves.
    static func parseGenrePage(_ root: J) -> (songs: [Song], shelves: [MusicShelf]) {
        var songs: [Song] = [], shelves: [MusicShelf] = []
        for raw in root.findAll("musicCarouselShelfRenderer") {
            guard let shelf = parseCarousel(raw) else { continue }
            if raw["contents"].array.contains(where: { $0["musicResponsiveListItemRenderer"].exists }) {
                songs += shelf.items.compactMap(\.song)
            } else {
                shelves.append(shelf)
            }
        }
        var seen = Set<String>()
        return (songs.filter { seen.insert($0.id).inserted }, shelves)
    }

    /// New releases: its shelves (albums and singles, music videos) and the mixes in its grid.
    static func parseNewReleases(_ root: J) -> (shelves: [MusicShelf], mixes: [MusicCard]) {
        let shelves = root.findAll("musicCarouselShelfRenderer").compactMap(parseCarousel)
        let mixes = root.findAll("gridRenderer").flatMap { $0["items"].array }
            .compactMap { $0["musicTwoRowItemRenderer"].exists ? parseTwoRow($0["musicTwoRowItemRenderer"]) : nil }
            .filter { $0.kind == .playlist }
        return (shelves, mixes)
    }

    /// Playlists whose titles name the category. Arabic is compared without hamza/alef and ta-marbuta variants.
    static func playlists(_ cards: [MusicCard], matching keywords: [String]) -> [MusicCard] {
        let keys = keywords.map(arabicFold)
        return cards.filter { card in
            card.kind == .playlist && keys.contains { arabicFold(card.title).contains($0) }
        }
    }

    static func arabicFold(_ text: String) -> String {
        var s = text.lowercased()
        for (from, to) in [("أ", "ا"), ("إ", "ا"), ("آ", "ا"), ("ة", "ه"), ("ى", "ي"), ("ـ", "")] {
            s = s.replacingOccurrences(of: from, with: to)
        }
        return s.unicodeScalars.filter { !(0x064B...0x0652).contains($0.value) }.map(String.init).joined()
    }

    /// The page of one category in `region`. Throws only when nothing at all could be loaded.
    @concurrent static func regionalPage(_ category: RegionalCategory, region: String) async throws -> RegionalCategoryPage {
        switch category.source {
        case .topSongs, .trending:
            let country = RegionalCatalog.chartCountry(for: region)
            let charts = try await regionalCharts(country: country)
            let chartShelves = [
                MusicShelf(title: String(localized: "Charts"), items: charts.playlists),
                MusicShelf(title: String(localized: "Top artists"), items: charts.artists),
            ].filter { !$0.items.isEmpty }
            if category.source == .trending {
                guard let trending = charts.trending else { return RegionalCategoryPage(songs: [], shelves: chartShelves) }
                let songs = (try? await collection(trending.id).songs) ?? []
                return RegionalCategoryPage(songs: songs, shelves: chartShelves)
            }
            let query = "Top 100 Songs \(RegionalCatalog.englishCountryName(country))"
            let found = (try? await regionalSearch(query, filter: .playlists(featured: true)).0) ?? []
            let existing = Set(charts.playlists.map(\.id))
            // The songs chart, else the videos chart: both are the country's most played.
            let chart = pickTopSongsPlaylist(found, excluding: existing)
                ?? charts.playlists.first { $0.id.hasPrefix(chartPlaylistPrefix) }
            var page = RegionalCategoryPage(songs: [], shelves: chartShelves)
            if let chart {
                page.songs = (try? await collection(chart.id).songs) ?? []
                if !existing.contains(chart.id), !page.shelves.isEmpty { page.shelves[0].items.insert(chart, at: 0) }
            }
            return page

        case .newReleases:
            let root = try await api.music("browse", ["browseId": "FEmusic_new_releases"])
            let (shelves, mixes) = parseNewReleases(root)
            var songs: [Song] = []
            if let mix = mixes.first { songs = (try? await collection(mix.id).songs) ?? [] }
            if songs.isEmpty { songs = shelves.flatMap(\.items).compactMap(\.song) }
            let mixShelf = mixes.isEmpty ? [] : [MusicShelf(title: String(localized: "Playlists"), items: mixes)]
            return RegionalCategoryPage(songs: songs, shelves: shelves + mixShelf)

        case .genre(let params, let fallbackQuery):
            let root = try? await api.music("browse", ["browseId": "FEmusic_moods_and_genres_category", "params": params])
            if let root {
                let (songs, shelves) = parseGenrePage(root)
                if !songs.isEmpty || !shelves.isEmpty { return RegionalCategoryPage(songs: songs, shelves: shelves) }
            }
            return try await searchedPage(query: fallbackQuery, keywords: [], parentGenre: nil)

        case .search(let query, let keywords, let parentGenre):
            return try await searchedPage(query: query, keywords: keywords, parentGenre: parentGenre)
        }
    }

    /// Songs from a search (two pages), and featured playlists that name the category.
    @concurrent static func searchedPage(query: String, keywords: [String], parentGenre: String?) async throws -> RegionalCategoryPage {
        async let songsTask = regionalSearch(query, filter: .songs)
        async let playlistsTask = try? regionalSearch(query, filter: .playlists(featured: true))
        async let parentTask = genrePage(parentGenre)

        var (cards, next) = try await songsTask
        if let next, let more = try? await regionalSearch(query, filter: .songs, continuation: next) { cards += more.0 }
        var seen = Set<String>()
        let songs = cards.compactMap(\.song).filter { seen.insert($0.id).inserted }

        var playlists: [MusicCard] = []
        if let parent = await parentTask { playlists += self.playlists(parseGenrePage(parent).shelves.flatMap(\.items), matching: keywords) }
        let featured = (await playlistsTask)?.0 ?? []
        playlists += keywords.isEmpty ? featured.filter { $0.kind == .playlist } : self.playlists(featured, matching: keywords)
        var seenLists = Set<String>()
        playlists = playlists.filter { seenLists.insert($0.id).inserted }
        let shelves = playlists.isEmpty ? [] : [MusicShelf(title: String(localized: "Playlists"), items: Array(playlists.prefix(15)))]
        return RegionalCategoryPage(songs: songs, shelves: shelves)
    }

    @concurrent static func genrePage(_ params: String?) async -> J? {
        guard let params else { return nil }
        return try? await api.music("browse", ["browseId": "FEmusic_moods_and_genres_category", "params": params])
    }

    /// A search with a filter given as raw params (featured playlists are not a `MusicSearchFilter`).
    @concurrent static func regionalSearch(_ query: String, filter: RegionalSearchFilter, continuation: String? = nil) async throws -> ([MusicCard], String?) {
        let root: J
        if let continuation {
            root = try await api.music("search", ["continuation": continuation])
        } else {
            root = try await api.music("search", ["query": query, "params": filter.params])
        }
        return parseSearch(root)
    }
}

nonisolated enum RegionalSearchFilter: Sendable {
    case songs
    case playlists(featured: Bool)
    var params: String {
        switch self {
        case .songs: MusicSearchFilter.songs.params
        case .playlists(let featured): featured ? MusicAPI.featuredPlaylistsParams : MusicSearchFilter.playlists.params
        }
    }
}

// MARK: Cache

/// Category pages per region and language: in memory, and on disk so Home and the pages open
/// instantly and work offline with the last copy.
nonisolated final class RegionalCache: @unchecked Sendable {
    static let shared = RegionalCache()

    private let lock = NSLock()
    private var memory: [String: RegionalCategoryPage] = [:]
    private let directory: URL

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RegionalCategories", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    static func key(_ category: RegionalCategory, region: String, language: String) -> String {
        "\(region.uppercased())-\(language)-\(category.id)"
    }

    private func url(_ key: String) -> URL { directory.appendingPathComponent(key + ".json") }

    func page(_ key: String) -> RegionalCategoryPage? {
        lock.lock(); defer { lock.unlock() }
        if let page = memory[key] { return page }
        guard let data = try? Data(contentsOf: url(key)),
              let page = try? JSONDecoder().decode(RegionalCategoryPage.self, from: data) else { return nil }
        memory[key] = page
        return page
    }

    func store(_ page: RegionalCategoryPage, key: String) {
        lock.lock(); memory[key] = page; lock.unlock()
        if let data = try? JSONEncoder().encode(page) { try? data.write(to: url(key), options: .atomic) }
    }

    func isFresh(_ page: RegionalCategoryPage, ttl: TimeInterval, now: Date = .now) -> Bool {
        now.timeIntervalSince(page.date) < ttl
    }

    /// The cached page when fresh, else a new one (stored); the stale copy when loading fails.
    func load(_ category: RegionalCategory, region: String, language: String, force: Bool = false) async throws -> RegionalCategoryPage {
        let key = Self.key(category, region: region, language: language)
        let cached = page(key)
        if !force, let cached, isFresh(cached, ttl: category.timeToLive) { return cached }
        do {
            let fresh = try await MusicAPI.regionalPage(category, region: region)
            if fresh.songs.isEmpty && fresh.shelves.isEmpty, let cached { return cached }
            store(fresh, key: key)
            return fresh
        } catch {
            if let cached { return cached }
            throw error
        }
    }
}
