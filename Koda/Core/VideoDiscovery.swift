import Foundation

/// Snapshot the content settings for the lifetime of a request, including its pagination.
nonisolated struct VideoMarket: Hashable, Sendable {
    let region: String
    let language: String

    static var current: Self {
        Self(region: InnerTube.shared.region.uppercased(), language: InnerTube.shared.language)
    }

    var name: String { RegionalCatalog.shortCountryName(region) }
    var usesArabic: Bool { RegionalCatalog.isArab(region) }
    var searchName: String {
        if usesArabic {
            if region == "SA" { return "السعودية" }
            if region == "AE" { return "الإمارات" }
            return Locale(identifier: "ar").localizedString(forRegionCode: region) ?? region
        }
        return Locale(identifier: language == "ar" ? "en" : language).localizedString(forRegionCode: region) ?? region
    }

    enum Category: String, CaseIterable, Sendable {
        case entertainment, sport, podcasts, vlogs, gaming
        var title: String {
            switch self {
            case .entertainment: String(localized: "Entertainment")
            case .sport: String(localized: "Sports")
            case .podcasts: String(localized: "Podcasts")
            case .vlogs: String(localized: "Vlogs")
            case .gaming: String(localized: "Gaming")
            }
        }
    }

    func query(_ category: Category?) -> String {
        let term: String
        switch category {
        case .entertainment: term = usesArabic ? "تحديات" : "entertainment"
        case .sport: term = usesArabic ? "كرة القدم" : "sports"
        case .podcasts: term = usesArabic ? "بودكاست" : "podcast"
        case .vlogs: term = usesArabic ? "فلوق" : "vlog"
        case .gaming: term = usesArabic ? "ألعاب" : "gaming"
        case nil: term = usesArabic ? "ترند" : "trending"
        }
        return term + " " + searchName
    }

    /// Among popular matches, lead with titles or channels that explicitly mention the market.
    /// Leave the other results in YouTube order so a regional creator needn't name their country.
    func prioritizeLocal(_ videos: [Video]) -> [Video] {
        let terms: [String]
        switch region {
        case "SA": terms = ["السعود", "سعودي", "الرياض ", "جدة", "مكة", "saudi", "🇸🇦"]
        case "AE": terms = ["الإمارات", "الامارات", "دبي", "أبوظبي", "emirates", "🇦🇪"]
        default: terms = [searchName.lowercased()]
        }
        var lead: [Video] = []
        var mentions: [Video] = []
        var rest: [Video] = []
        for (index, video) in videos.enumerated() {
            let title = video.title.lowercased()
            let channel = video.channel.lowercased()
            // A trailing list of countries or flags carries less weight than the headline.
            let headline = String(title.prefix(40)) + " " + channel + " "
            if index < 10 && !video.isLive && terms.contains(where: headline.contains) {
                lead.append(video)
            } else if index < 10 && terms.contains(where: title.contains) {
                mentions.append(video)
            } else {
                rest.append(video)
            }
        }
        return lead + mentions + rest
    }

    func accepts(_ video: Video) -> Bool {
        guard !video.title.isEmpty, !video.isShort else { return false }
        if usesArabic && language == "ar" {
            // Exclude unrelated foreign-language matches without guessing a creator's nationality.
            return (video.title + video.channel).unicodeScalars.contains {
                (0x0600...0x06ff).contains($0.value) && CharacterSet.letters.contains($0)
            }
        }
        return true
    }
}

/// Inputs captured on the main actor. Only the selected video IDs go to YouTube's related-video API.
nonisolated struct VideoPreferences: Sendable {
    var seeds: [String] = []
    var watched: Set<String> = []
    var blockedVideos: Set<String> = []
    var blockedChannels: Set<String> = []
    var preferredChannels: Set<String> = []
    var recentUploads: [Video] = []

    init() {}

    init(history: [VideoEntry], likes: [VideoEntry], follows: [ChannelSummary],
         hiddenVideos: [String], hiddenChannels: [ChannelSummary], hideShorts: Bool) {
        blockedVideos = Set(hiddenVideos)
        blockedChannels = Set(hiddenChannels.map(\.id))
        preferredChannels = Set(follows.map(\.id))
        let recent = history.filter { $0.position > WatchProgress.minimumPosition }
        watched = Set(recent.prefix(100).map(\.id))
        var channels = Set<String>()
        let candidates = Array(recent.prefix(2)) + Array(likes.prefix(5)) + Array(recent.dropFirst(2).prefix(15))
        for entry in candidates {
            let v = entry.video
            guard !v.isLive, !(hideShorts && v.isShort), !blocked(v), !seeds.contains(v.id),
                  channels.insert(Self.channelKey(v)).inserted else { continue }
            seeds.append(v.id)
            if let id = v.channelId { preferredChannels.insert(id) }
            if seeds.count == 3 { break }
        }
    }

    private static func channelKey(_ video: Video) -> String {
        video.channelId ?? (video.channel.isEmpty ? video.id : video.channel.lowercased())
    }

    func blocked(_ video: Video) -> Bool {
        blockedVideos.contains(video.id) || video.channelId.map(blockedChannels.contains) == true
    }

    /// Alternate recommendations from different seeds. Preserve the source's order within each
    /// preference tier, space out repeated channels, and reserve viewed items for Continue Watching.
    func mix(_ groups: [[Video]], limit: Int = 48) -> [Video] {
        var seen = watched.union(seeds)
        let lists = groups.map { list in
            let candidates = list.filter { !$0.isShort && !$0.title.isEmpty && !blocked($0) }
            func preferred(_ v: Video) -> Bool { v.channelId.map(preferredChannels.contains) == true }
            return candidates.filter(preferred) + candidates.filter { !preferred($0) }
        }
        var ordered: [Video] = []
        for index in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where index < list.count {
                let item = list[index]
                if seen.insert(item.id).inserted { ordered.append(item) }
            }
        }
        var result: [Video] = []
        while !ordered.isEmpty, result.count < limit {
            let recent = Set(result.suffix(3).map(Self.channelKey))
            let index = ordered.firstIndex { !recent.contains(Self.channelKey($0)) } ?? 0
            result.append(ordered.remove(at: index))
        }
        return result
    }
}

nonisolated extension VideoAPI {
    /// Hype can return the same leaderboard for different gl values. Local discovery instead
    /// requests popular videos for country-specific queries and identifies the selection as such.
    @concurrent static func regionalPage(_ market: VideoMarket) async throws -> HomePage {
        let categories = VideoMarket.Category.allCases
        let groups = await withTaskGroup(of: (Int, [Video]).self) { group in
            for (i, category) in categories.enumerated() {
                group.addTask {
                    let videos = try? await weeklyVideos(market: market, category: category).0
                    return (i, videos ?? [])
                }
            }
            var groups = Array(repeating: [Video](), count: categories.count)
            for await (index, videos) in group { groups[index] = videos }
            return groups
        }
        try Task.checkCancellation()
        let highlights = market.prioritizeLocal(VideoPreferences().mix(groups, limit: 12))
        if highlights.isEmpty {
            let (videos, token) = try await weeklyVideos(market: market)
            guard !videos.isEmpty else { throw InnerTubeError.empty }
            return HomePage(shelves: [VideoShelf(id: HomePage.weeklyID, title: nil, videos: videos)], weeklyContinuation: token)
        }
        var shelves = [VideoShelf(id: HomePage.localID, title: String(localized: "Popular in \(market.name)"), videos: highlights)]
        var seen = Set(highlights.map(\.id))
        for (category, videos) in zip(categories, groups) {
            let unique = videos.filter { seen.insert($0.id).inserted }
            if !unique.isEmpty { shelves.append(VideoShelf(id: category.rawValue, title: category.title, videos: unique)) }
        }
        return HomePage(shelves: shelves)
    }

    @concurrent static func forYou(_ preferences: VideoPreferences, market: VideoMarket, signedIn: Bool) async throws -> HomePage {
        let sources = await withTaskGroup(of: (Int, [Video]).self) { group in
            if signedIn {
                group.addTask { (0, (try? await AccountAPI.videoHome()) ?? []) }
            }
            for (i, seed) in preferences.seeds.prefix(3).enumerated() {
                group.addTask { (i + 1, (try? await watch(seed).related) ?? []) }
            }
            var groups = Array(repeating: [Video](), count: 4)
            for await (index, videos) in group { groups[index] = videos }
            return groups
        }
        try Task.checkCancellation()
        var picks = preferences.mix(sources + [preferences.recentUploads])
        if picks.count < 10 {
            do {
                let local = try await regionalPage(market)
                // With no history, alternate topic rows instead of repeating the Trending podium.
                let rows = local.shelves.dropFirst().map(\.videos) + [local.shelves.first?.videos ?? []]
                let discovery = preferences.mix(rows)
                if picks.isEmpty {
                    guard !discovery.isEmpty else { throw InnerTubeError.empty }
                    return HomePage(shelves: [VideoShelf(id: "discover", title: nil, videos: discovery)],
                                    weeklyContinuation: local.weeklyContinuation)
                }
                picks = preferences.mix([picks, discovery])
            } catch {
                try Task.checkCancellation()
                if picks.isEmpty { throw error }
            }
        }
        return HomePage(shelves: [VideoShelf(id: "for-you", title: nil, videos: picks)])
    }
}
