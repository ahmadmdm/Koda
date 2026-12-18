import Foundation
import Testing
@testable import Koda

@Suite struct VideoDiscoveryTests {
    let sa = VideoMarket(region: "SA", language: "ar")
    let eg = VideoMarket(region: "EG", language: "ar")

    private func video(_ id: String, _ channel: String) -> Video {
        Video(id: id, title: "مقطع \(id)", channel: channel, channelId: channel)
    }

    @Test func regionAppearsInEveryQuery() {
        for category in VideoMarket.Category.allCases {
            #expect(sa.query(category).contains("السعودية"))
            #expect(eg.query(category).contains("مصر"))
        }
        #expect(sa.query(nil) != eg.query(nil))
        #expect(sa.accepts(video("1", "channel")))
        let list = [video("1", "رحلات"), video("2", "الدوري السعودي"), video("3", "مصر")]
        #expect(sa.prioritizeLocal(list).map(\.id) == ["2", "1", "3"])
        var footer = video("4", "general")
        footer.title = String(repeating: "تحديات ", count: 8) + " السعودية"
        #expect(sa.prioritizeLocal([footer] + list).first?.id == "2")
        #expect(eg.prioritizeLocal(list).map(\.id) == ["3", "1", "2"])
        #expect(!sa.accepts(Video(id: "2", title: "Foreign", channel: "Channel")))
        #expect(!sa.accepts(Video(id: "3", title: "قصير", channel: "Channel", isShort: true)))
    }

    @Test func personalizesFromDistinctChannelsAndHonorsHiding() {
        func entry(_ id: String, _ channel: String, _ seconds: Double = 90) -> VideoEntry {
            VideoEntry(video: video(id, channel), date: .now, position: seconds)
        }
        let profile = VideoPreferences(
            history: [entry("brief", "B", 1), entry("a", "A"), entry("a2", "A"), entry("c", "C")],
            likes: [entry("hidden", "X"), entry("like", "L")],
            follows: [ChannelSummary(id: "F", name: "Followed")],
            hiddenVideos: ["hidden"], hiddenChannels: [ChannelSummary(id: "D", name: "Hidden")], hideShorts: true)
        #expect(profile.seeds == ["a", "like", "c"])
        let picks = profile.mix([[video("a2", "A"), video("hidden", "X"), video("other", "O"),
                                  video("new", "F"), video("like", "L")],
                                 [video("blocked", "D"), video("new", "F"), video("second", "F")]])
        #expect(picks.map(\.id) == ["new", "other", "second"])
        #expect(profile.mix([]).isEmpty)
    }

    @Test func keepsTheRealReasonWithoutInferringLocation() {
        let json = J(["playabilityStatus": ["reason": "Unavailable",
            "errorScreen": ["playerErrorMessageRenderer": ["subreason": ["simpleText": "Private video"]]]]])
        #expect(InnerTube.refusal(json, status: "ERROR") == "Unavailable\nPrivate video")
        #expect(InnerTube.refusal(J([:]), status: "UNPLAYABLE") == "UNPLAYABLE")
        let api = InnerTube()
        let scope = api.streamScope
        api.invalidateVisitor()
        #expect(scope != api.streamScope)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KODA_HYPE_PROBE"] == "1"))
    func liveMarketsAndPersonalization() async throws {
        let first = try await VideoAPI.regionalPage(sa)
        let second = try await VideoAPI.regionalPage(eg)
        let saIDs = first.shelves.flatMap(\.videos).map(\.id)
        let egIDs = second.shelves.flatMap(\.videos).map(\.id)
        print("REGION_PROBE SA=\(saIDs.count) EG=\(egIDs.count) common=\(Set(saIDs).intersection(egIDs).count)")
        #expect(first.shelves.first?.id == VideoAPI.HomePage.localID)
        #expect(Set(saIDs).count == saIDs.count)
        #expect(!egIDs.isEmpty)
        #expect(saIDs.prefix(12) != egIDs.prefix(12))
        var prefs = VideoPreferences()
        prefs.seeds = [ProcessInfo.processInfo.environment["KODA_MEDIA_ID"] ?? "jNQXAC9IVRw"]
        prefs.watched = Set(saIDs.prefix(4))
        let page = try await VideoAPI.forYou(prefs, market: sa, signedIn: false)
        let picks = page.shelves.flatMap(\.videos).map(\.id)
        print("REGION_PROBE recommendations=\(picks.count) source=\(page.shelves.first?.id ?? "")")
        #expect(!picks.isEmpty)
        #expect(Set(picks).count == picks.count)
        #expect(Set(picks).isDisjoint(with: prefs.watched.union(prefs.seeds)))
    }
}
