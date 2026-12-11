import Foundation
import Observation
import os

/// When something was played: the part of the day, and whether it was the weekend.
nonisolated struct ListeningMoment: Hashable, Sendable {
    var daypart: Daypart
    var weekend: Bool

    init(daypart: Daypart, weekend: Bool) {
        self.daypart = daypart
        self.weekend = weekend
    }

    /// `calendar` decides the weekend: Friday and Saturday in Saudi Arabia, Saturday and Sunday elsewhere.
    init(date: Date, calendar: Calendar = .current) {
        daypart = Daypart(hour: calendar.component(.hour, from: date))
        weekend = calendar.isDateInWeekend(date)
    }
}

/// "For you now": the scoring and assembly, apart from the network and the player so it can be tested.
nonisolated enum SmartMixMath {
    /// Plays older than this don't shape the mix.
    static let historyWindow: TimeInterval = 180 * 24 * 3600
    /// A play loses half its weight every 45 days.
    static let recencyHalfLife: TimeInterval = 45 * 24 * 3600
    /// Songs played in the last day are left out, so the mix doesn't repeat what was just heard.
    static let freshWindow: TimeInterval = 24 * 3600
    /// Below this many songs, the ones just heard come back (at the end) rather than leaving the mix short.
    static let minimumKnown = 8

    /// How close the moment a song was played is to now: the same part of the day counts most, the
    /// next one partly, the opposite one a little; the same kind of day (weekend or not) counts more.
    static func contextWeight(_ played: ListeningMoment, now: ListeningMoment) -> Double {
        let order = Daypart.allCases
        let a = order.firstIndex(of: played.daypart) ?? 0, b = order.firstIndex(of: now.daypart) ?? 0
        let distance = min(abs(a - b), order.count - abs(a - b))
        let time = distance == 0 ? 1.0 : distance == 1 ? 0.35 : 0.1
        return time * (played.weekend == now.weekend ? 1.0 : 0.6)
    }

    /// A short listen says little; a long one says more, up to a full song.
    static func listenWeight(_ seconds: Double) -> Double {
        seconds < SkipRule.minimumSeconds ? 0.2 : min(1, 0.4 + seconds / 300)
    }

    static func recencyWeight(age: TimeInterval) -> Double { pow(0.5, max(0, age) / recencyHalfLife) }

    /// The listener's own songs, best for this moment first. `plays` in any order.
    static func rank(plays: [PlayRecord], liked: [LikedSong], affinity: AffinityData,
                     now: Date, calendar: Calendar = .current) -> [Song] {
        let moment = ListeningMoment(date: now, calendar: calendar)
        let blocked = Set(affinity.blocked.map(\.id))
        var scores: [String: (song: Song, score: Double)] = [:]
        var lastPlayed: [String: Date] = [:]
        for play in plays {
            let age = now.timeIntervalSince(play.date)
            guard age <= historyWindow, age > -3600 else { continue }
            let w = contextWeight(ListeningMoment(date: play.date, calendar: calendar), now: moment)
                * recencyWeight(age: age) * listenWeight(play.seconds)
            scores[play.song.id] = (play.song, (scores[play.song.id]?.score ?? 0) + w)
            if lastPlayed[play.song.id].map({ play.date > $0 }) ?? true { lastPlayed[play.song.id] = play.date }
        }
        for like in liked {
            // A like counts as a couple of good listens; liked songs never played still get a place.
            let bonus = 0.6 + 0.6 * recencyWeight(age: now.timeIntervalSince(like.date))
            scores[like.song.id] = (scores[like.song.id]?.song ?? like.song, (scores[like.song.id]?.score ?? 0) + bonus)
        }
        var fresh: [(Song, Double)] = [], rest: [(Song, Double)] = []
        for (id, entry) in scores {
            guard !AffinityMath.isExcluded(entry.song, in: affinity, blocked: blocked, now: now) else { continue }
            let learned = max(-3, min(3, AffinityMath.score(entry.song, in: affinity, now: now)))
            let score = entry.score * (1 + 0.15 * learned)
            guard score > 0 else { continue }
            if let last = lastPlayed[id], now.timeIntervalSince(last) < freshWindow { fresh.append((entry.song, score)) }
            else { rest.append((entry.song, score)) }
        }
        // Ties broken by id, so the same history always gives the same mix.
        let order: ((Song, Double), (Song, Double)) -> Bool = { $0.1 == $1.1 ? $0.0.id < $1.0.id : $0.1 > $1.1 }
        let known = rest.sorted(by: order).map(\.0)
        return known.count >= minimumKnown ? known : known + fresh.sorted(by: order).map(\.0)
    }

    /// Two songs the listener knows, then one new to them, without repeats.
    static func assemble(known: [Song], discovered: [Song], limit: Int = 50) -> [Song] {
        var out: [Song] = [], seen = Set<String>()
        var k = known.makeIterator(), d = discovered.makeIterator()
        func take(_ next: () -> Song?) -> Bool {
            while let song = next() { if seen.insert(song.id).inserted { out.append(song); return true } }
            return false
        }
        var knownLeft = true, newLeft = true
        while out.count < limit, knownLeft || newLeft {
            knownLeft = knownLeft && take { k.next() }
            if out.count < limit { knownLeft = knownLeft && take { k.next() } }
            if out.count < limit { newLeft = newLeft && take { d.next() } }
        }
        return Array(out.prefix(limit))
    }

    /// The radio seeds: the best songs that YouTube can make a radio from.
    static func seeds(_ known: [Song], count: Int = 3) -> [Song] {
        Array(known.filter { !$0.isLocal }.prefix(count))
    }

    static func title(for moment: ListeningMoment) -> String {
        switch moment.daypart {
        case .morning: String(localized: "Your Morning")
        case .afternoon: String(localized: "Afternoon Lift")
        case .evening: String(localized: "Quiet Evening")
        case .night: String(localized: "Late Night")
        }
    }

    static func subtitle(for moment: ListeningMoment) -> String {
        moment.weekend ? String(localized: "From what you play on weekends at this hour")
            : String(localized: "From what you play at this hour")
    }
}

nonisolated struct SmartMixResult: Sendable {
    var title: String
    var subtitle: String
    var symbol: String
    var songs: [Song]
    var moment: ListeningMoment
    var built: Date
}

/// "For you now" (لك الآن): a mix from the listener's own history, weighted by the time of day and the
/// day of the week, what they skip and like, and kept fresh, topped up with YouTube Music radios of
/// the best seeds. Everything is worked out on the device.
@MainActor
@Observable
final class SmartMix {
    static let shared = SmartMix()
    private static let log = Logger(subsystem: "com.koda.ios", category: "smartmix")

    private(set) var result: SmartMixResult?
    private(set) var isBuilding = false

    /// Whether there is anything to build from.
    var isAvailable: Bool {
        let library = LibraryStore.shared
        return !library.data.plays.isEmpty || !library.data.likedSongs.isEmpty
    }

    /// The title for right now, before the mix is built.
    static func headline(now: Date = .now) -> (title: String, subtitle: String, symbol: String) {
        let moment = ListeningMoment(date: now)
        return (SmartMixMath.title(for: moment), SmartMixMath.subtitle(for: moment), moment.daypart.symbol)
    }

    /// Builds the mix (or returns the one built in the last 20 minutes for this part of the day).
    func build(now: Date = .now, force: Bool = false) async -> SmartMixResult {
        let moment = ListeningMoment(date: now)
        if !force, let result, result.moment == moment, now.timeIntervalSince(result.built) < 20 * 60 { return result }
        isBuilding = true
        defer { isBuilding = false }
        let library = LibraryStore.shared
        let since = now.addingTimeInterval(-SmartMixMath.historyWindow)
        var plays: [PlayRecord] = []
        for play in library.data.plays.reversed() {
            guard play.date >= since else { break }
            plays.append(play)
        }
        let liked = library.data.likedSongs, affinity = AffinityStore.shared.data
        let known = await Self.rank(plays: plays, liked: liked, affinity: affinity, now: now)
        var discovered: [Song] = []
        if NetworkStatus.shared.isOnline {
            let radios = await withTaskGroup(of: (Int, [Song]).self) { group in
                for (i, seed) in SmartMixMath.seeds(known).enumerated() {
                    group.addTask { (i, (try? await MusicAPI.radio(for: seed.id)) ?? []) }
                }
                var out: [(Int, [Song])] = []
                for await r in group { out.append(r) }
                return out.sorted { $0.0 < $1.0 }.map(\.1)
            }
            let heard = RecentlyHeard.ids(in: library.data.plays, now: now)
            discovered = AffinityStore.shared.arrangeForAutoplay(MixPlanner.interleave(radios))
                .filter { !heard.contains($0.id) }
        }
        let songs = SmartMixMath.assemble(known: Array(known.prefix(30)), discovered: discovered)
        let made = SmartMixResult(title: SmartMixMath.title(for: moment), subtitle: SmartMixMath.subtitle(for: moment),
                                  symbol: moment.daypart.symbol, songs: songs, moment: moment, built: now)
        Self.log.info("smart mix: \(known.count) known, \(discovered.count) discovered, \(songs.count) in mix")
        result = made
        return made
    }

    /// Off the main actor: up to 20,000 plays, each with a calendar lookup.
    @concurrent nonisolated private static func rank(plays: [PlayRecord], liked: [LikedSong], affinity: AffinityData, now: Date) async -> [Song] {
        SmartMixMath.rank(plays: plays, liked: liked, affinity: affinity, now: now)
    }

    /// Builds and plays the mix; false when there was nothing to play.
    @discardableResult
    func play() async -> Bool {
        let mix = await build()
        guard !mix.songs.isEmpty else { return false }
        MusicPlayer.shared.play(mix.songs, radio: false)
        SmartSuggestions.donateSmartMix()
        // Next time, a different mix: what is played now becomes "just heard".
        result = nil
        return true
    }
}
