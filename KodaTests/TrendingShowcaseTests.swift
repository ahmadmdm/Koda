import Testing
@testable import Koda

@Suite struct TrendingShowcaseTests {
    private func video(_ id: String, short: Bool = false) -> Video {
        Video(id: id, title: id, channel: "Channel", isShort: short)
    }

    @Test func ranksPreserveOriginalPositionsAndQueueOrder() {
        let shelf = VideoShelf(id: "0", title: nil, videos: [
            video("hidden"), video("two"), video("short", short: true), video("four"), video("five")
        ])
        let items = TrendingItem.items(in: shelf, hideShorts: true, hidden: { $0.id == "hidden" })
        #expect(items.map(\.id) == ["two", "four", "five"])
        #expect(items.map(\.rank) == [2, 4, 5])
        #expect(TrendingItem.items(in: shelf, hideShorts: false, hidden: { _ in true }).isEmpty)
    }

    @Test func weeklySearchDoesNotInventRanks() {
        let shelf = VideoShelf(id: VideoAPI.HomePage.weeklyID, title: nil, videos: [video("a"), video("a"), video("b")])
        let items = TrendingItem.items(in: shelf, hideShorts: false, hidden: { _ in false })
        #expect(items.map(\.id) == ["a", "b"])
        #expect(items.allSatisfy { $0.rank == nil })
    }

    @Test func homepageHighlightsAreFromTheLeaderboardOnly() throws {
        let shelves = VideoAPI.parseShelves(try Fixture.json("video_topic_hype_ar"))
        let first = try #require(shelves.first)
        let items = TrendingItem.items(in: first, hideShorts: false, hidden: { _ in false })
        #expect(items.map(\.video) == first.videos)
        #expect(items.prefix(3).map(\.rank) == [1, 2, 3])
        #expect(TrendingItem.items(in: VideoShelf(id: "empty", title: nil), hideShorts: false, hidden: { _ in false }).isEmpty)
    }
}
