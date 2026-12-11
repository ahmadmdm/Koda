import Foundation
import Testing
@testable import Koda

private func song(_ id: String, artist: String = "Artist", duration: Int? = 200, local: Bool = false) -> Song {
    Song(id: local ? "local:\(id)" : id, title: "Song \(id)", artist: artist, duration: duration)
}

/// A Gregorian calendar in Riyadh time, whose weekend is Friday and Saturday.
private let riyadh: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Riyadh")!
    c.locale = Locale(identifier: "ar_SA")
    return c
}()

private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int) -> Date {
    riyadh.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
}

@Suite struct SkipRuleTests {
    @Test func earlyLeaveIsASkip() {
        #expect(SkipRule.outcome(listened: 10, duration: 200, ended: false) == .skipped)
        #expect(SkipRule.outcome(listened: 29, duration: 0, ended: false) == .skipped)
        // Over 30 s but under a quarter of a 10-minute song.
        #expect(SkipRule.outcome(listened: 100, duration: 600, ended: false) == .skipped)
    }

    @Test func middleIsPartialAndEndIsComplete() {
        #expect(SkipRule.outcome(listened: 90, duration: 200, ended: false) == .partial)
        #expect(SkipRule.outcome(listened: 170, duration: 200, ended: false) == .completed)
        #expect(SkipRule.outcome(listened: 190, duration: 200, ended: true) == .completed)
        // A 20-second clip heard nearly whole is a full listen, not a skip under 30 s.
        #expect(SkipRule.outcome(listened: 18, duration: 20, ended: false) == .completed)
    }

    @Test func seekingToTheEndIsNotAFullListen() {
        #expect(SkipRule.outcome(listened: 5, duration: 200, ended: true) == .partial)
    }
}

@Suite struct AffinityTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func scoresDecayByHalfEachHalfLife() {
        let s = AffinityScore(value: -2, updated: now)
        #expect(abs(s.value(at: now) + 2) < 1e-9)
        #expect(abs(s.value(at: now.addingTimeInterval(AffinityMath.halfLife)) + 1) < 1e-9)
        #expect(abs(s.value(at: now.addingTimeInterval(2 * AffinityMath.halfLife)) + 0.5) < 1e-9)
    }

    @Test func addingDecaysTheOldValueFirst() {
        var s = AffinityScore(value: 2, updated: now)
        s.add(1, at: now.addingTimeInterval(AffinityMath.halfLife))
        #expect(abs(s.value - 2) < 1e-9)
    }

    @Test func repeatedSkipsExcludeASongAndThenTimeForgivesIt() {
        var data = AffinityData()
        let a = song("a")
        AffinityMath.record(.skipped, for: a, in: &data, now: now)
        #expect(!AffinityMath.isExcluded(a, in: data, blocked: [], now: now))
        AffinityMath.record(.skipped, for: a, in: &data, now: now)
        #expect(AffinityMath.isExcluded(a, in: data, blocked: [], now: now))
        #expect(data.songs["a"]?.skips == 2)
        // Two months later the two skips weigh a quarter as much.
        #expect(!AffinityMath.isExcluded(a, in: data, blocked: [], now: now.addingTimeInterval(2 * AffinityMath.halfLife)))
    }

    @Test func artistKeyIgnoresCaseAndFeatures() {
        #expect(AffinityMath.artistKey(song("x", artist: "Amr Diab, Nancy Ajram")) == "amr diab")
        #expect(AffinityMath.artistKey(song("y", artist: " AMR DIAB ")) == "amr diab")
    }

    @Test func autoplayDropsBlockedAndDislikedAndDemotesMildDislikes() {
        var data = AffinityData()
        let songs = [song("a"), song("b", artist: "B"), song("c", artist: "C"), song("d", artist: "D")]
        data.blocked = [songs[0]]
        AffinityMath.record(.skipped, for: songs[1], in: &data, now: now)
        AffinityMath.record(.skipped, for: songs[1], in: &data, now: now)
        AffinityMath.record(.skipped, for: songs[2], in: &data, now: now)
        let arranged = AffinityMath.arrangeForAutoplay(songs, data: data, now: now).map(\.id)
        #expect(arranged == ["d", "c"])
    }

    @Test func autoplayKeepsDislikedRatherThanNothingButNeverBlocked() {
        var data = AffinityData()
        let songs = [song("a"), song("b", artist: "B")]
        data.blocked = [songs[0]]
        AffinityMath.record(.skipped, for: songs[1], in: &data, now: now)
        AffinityMath.record(.skipped, for: songs[1], in: &data, now: now)
        #expect(AffinityMath.arrangeForAutoplay(songs, data: data, now: now).map(\.id) == ["b"])
    }

    @Test func dataDecodesFromOlderOrPartialFiles() throws {
        let decoded = try JSONDecoder().decode(AffinityData.self, from: Data("{}".utf8))
        #expect(decoded.songs.isEmpty && decoded.blocked.isEmpty)
    }
}

@Suite struct SmartMixTests {
    @Test func momentsUseTheDaypartAndTheLocalWeekend() {
        // 11 Dec 2026 is a Friday: the weekend in Saudi Arabia.
        let friday = ListeningMoment(date: date(2026, 12, 11, 8), calendar: riyadh)
        #expect(friday.daypart == .morning && friday.weekend)
        let sunday = ListeningMoment(date: date(2026, 12, 13, 23), calendar: riyadh)
        #expect(sunday.daypart == .night && !sunday.weekend)
        #expect(ListeningMoment(date: date(2026, 12, 13, 2), calendar: riyadh).daypart == .night)
        #expect(ListeningMoment(date: date(2026, 12, 13, 14), calendar: riyadh).daypart == .afternoon)
        #expect(ListeningMoment(date: date(2026, 12, 13, 19), calendar: riyadh).daypart == .evening)
    }

    @Test func contextWeightFavoursTheSameTimeAndKindOfDay() {
        let now = ListeningMoment(daypart: .morning, weekend: false)
        let same = SmartMixMath.contextWeight(.init(daypart: .morning, weekend: false), now: now)
        let next = SmartMixMath.contextWeight(.init(daypart: .afternoon, weekend: false), now: now)
        let wrapped = SmartMixMath.contextWeight(.init(daypart: .night, weekend: false), now: now)
        let opposite = SmartMixMath.contextWeight(.init(daypart: .evening, weekend: false), now: now)
        let weekend = SmartMixMath.contextWeight(.init(daypart: .morning, weekend: true), now: now)
        #expect(same == 1)
        #expect(next == wrapped && next < same)
        #expect(opposite < next)
        #expect(weekend < same && weekend > next)
    }

    @Test func titlesFollowTheTimeOfDay() {
        #expect(SmartMixMath.title(for: .init(daypart: .morning, weekend: false)) == String(localized: "Your Morning"))
        #expect(SmartMixMath.title(for: .init(daypart: .night, weekend: true)) == String(localized: "Late Night"))
    }

    @Test func rankPrefersSongsPlayedAtThisHourAndLeavesOutYesterdaysAndSkipped() {
        let now = date(2026, 12, 14, 8) // Monday morning
        let morning = song("morning"), night = song("night", artist: "N"), justHeard = song("today", artist: "T")
        let skipped = song("skipped", artist: "S")
        var plays: [PlayRecord] = []
        for day in 1...5 {
            plays.append(PlayRecord(song: morning, date: date(2026, 12, day, 8), seconds: 200))
            plays.append(PlayRecord(song: night, date: date(2026, 12, day, 23), seconds: 200))
            plays.append(PlayRecord(song: skipped, date: date(2026, 12, day, 8), seconds: 200))
        }
        plays.append(PlayRecord(song: justHeard, date: now.addingTimeInterval(-3600), seconds: 200))
        var affinity = AffinityData()
        AffinityMath.record(.skipped, for: skipped, in: &affinity, now: now)
        AffinityMath.record(.skipped, for: skipped, in: &affinity, now: now)
        // Pad with older songs so there are enough without the one just heard.
        for i in 0..<10 { plays.append(PlayRecord(song: song("old\(i)", artist: "O\(i)"), date: date(2026, 11, 20, 9), seconds: 100)) }
        let ranked = SmartMixMath.rank(plays: plays, liked: [], affinity: affinity, now: now, calendar: riyadh).map(\.id)
        #expect(ranked.first == "morning")
        #expect(ranked.firstIndex(of: "morning")! < ranked.firstIndex(of: "night")!)
        #expect(!ranked.contains("today"))
        #expect(!ranked.contains("skipped"))
    }

    @Test func rankFallsBackToJustHeardWhenHistoryIsShort() {
        let now = date(2026, 12, 14, 8)
        let plays = [PlayRecord(song: song("today"), date: now.addingTimeInterval(-600), seconds: 200)]
        let liked = [LikedSong(song: song("liked", artist: "L"), date: now.addingTimeInterval(-86400 * 3))]
        let ranked = SmartMixMath.rank(plays: plays, liked: liked, affinity: AffinityData(), now: now, calendar: riyadh).map(\.id)
        #expect(ranked == ["liked", "today"])
    }

    @Test func assembleWeavesTwoKnownThenOneNewWithoutRepeats() {
        let known = ["a", "b", "c", "d"].map { song($0) }
        let discovered = ["x", "a", "y"].map { song($0) }
        #expect(SmartMixMath.assemble(known: known, discovered: discovered).map(\.id) == ["a", "b", "x", "c", "d", "y"])
        #expect(SmartMixMath.assemble(known: known, discovered: discovered, limit: 4).count == 4)
        #expect(SmartMixMath.seeds([song("l", local: true), song("a")]).map(\.id) == ["a"])
    }
}

@Suite struct SmartDownloadsTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func selectsMostPlayedAndLikedWithinTheLimit() {
        var plays: [PlayRecord] = []
        for i in 0..<40 {
            for _ in 0..<(40 - i) { plays.append(PlayRecord(song: song("s\(i)", artist: "A\(i)"), date: now.addingTimeInterval(-3600), seconds: 200)) }
        }
        // Old plays don't count; local files can't be downloaded.
        for _ in 0..<100 { plays.append(PlayRecord(song: song("ancient"), date: now.addingTimeInterval(-200 * 86400), seconds: 200)) }
        for _ in 0..<100 { plays.append(PlayRecord(song: song("file", local: true), date: now, seconds: 200)) }
        let liked = [LikedSong(song: song("liked", artist: "L"), date: now)]
        var affinity = AffinityData()
        affinity.blocked = [song("s0", artist: "A0")]
        let picked = SmartDownloadsMath.selection(plays: plays, liked: liked, affinity: affinity, now: now).map(\.id)
        #expect(picked.count == 30)
        #expect(picked.first == "s1")
        #expect(!picked.contains("s0") && !picked.contains("ancient") && !picked.contains("local:file"))
    }

    @Test func aLikeCountsLikeSeveralPlays() {
        let plays = (0..<2).map { _ in PlayRecord(song: song("twice"), date: now, seconds: 200) }
            + [PlayRecord(song: song("short", artist: "S"), date: now, seconds: 10)]
        let liked = [LikedSong(song: song("liked", artist: "L"), date: now)]
        let picked = SmartDownloadsMath.selection(plays: plays, liked: liked, affinity: AffinityData(), now: now).map(\.id)
        #expect(picked == ["liked", "twice", "short"])
    }

    @Test func planRemovesOnlyWhatItAddedAndRespectsManualRemovals() {
        let target = ["a", "b", "c"].map { song($0) }
        let plan = SmartDownloadsMath.plan(target: target, downloaded: ["a", "old", "mine"], smartAdded: ["a", "old"], declined: ["c"])
        #expect(plan.download.map(\.id) == ["b"])
        #expect(plan.remove == ["old"])
    }

    @Test func runsOnlyOnWiFiAndWhenPowerAllows() {
        #expect(SmartDownloadsMath.canRun(wifi: true, expensive: false, charging: false, lowPower: false))
        #expect(SmartDownloadsMath.canRun(wifi: true, expensive: false, charging: true, lowPower: true))
        #expect(!SmartDownloadsMath.canRun(wifi: true, expensive: false, charging: false, lowPower: true))
        #expect(!SmartDownloadsMath.canRun(wifi: false, expensive: false, charging: true, lowPower: false))
        #expect(!SmartDownloadsMath.canRun(wifi: true, expensive: true, charging: true, lowPower: false))
    }
}

@Suite struct ChannelSpeedsTests {
    @Test func remembersPerChannelAndForgetsAtNormalSpeed() {
        var s = ChannelSpeeds()
        s.remember(1.5, for: "lectures")
        #expect(s.rateOnOpen(channelId: "lectures", currentRate: 1, previousChannelId: nil) == 1.5)
        #expect(s.rateOnOpen(channelId: "lectures", currentRate: 1.5, previousChannelId: "lectures") == nil)
        // Another channel after a remembered one goes back to normal speed.
        #expect(s.rateOnOpen(channelId: "music", currentRate: 1.5, previousChannelId: "lectures") == 1)
        // A speed the viewer set without it being remembered elsewhere is left alone.
        #expect(s.rateOnOpen(channelId: "music", currentRate: 1.25, previousChannelId: "other") == nil)
        s.remember(1, for: "lectures")
        #expect(s.speeds["lectures"] == nil)
        s.remember(0, for: "x")
        #expect(s.speeds["x"] == nil)
    }

    @Test func keepsOnlyTheMostRecentChannels() {
        var s = ChannelSpeeds()
        for i in 0..<(ChannelSpeeds.maximumChannels + 5) { s.remember(1.5, for: "c\(i)") }
        #expect(s.speeds.count == ChannelSpeeds.maximumChannels)
        #expect(s.speeds["c0"] == nil && s.speeds["c\(ChannelSpeeds.maximumChannels + 4)"] == 1.5)
    }
}
