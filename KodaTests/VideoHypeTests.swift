import Foundation
import Testing
@testable import Koda

@Suite struct VideoHypeTests {
    private let video = Video(id: "abcdefghijk", title: "Sample", channel: "Channel")

    @Test func keepsTheOfficialLeaderboard() async throws {
        let shelves = VideoAPI.parseShelves(try Fixture.json("video_topic_hype_ar"))
        let page = try await VideoAPI.hypePage(leaderboard: { shelves }, weekly: {
            Issue.record("A working leaderboard must not trigger search")
            return ([], nil)
        })
        #expect(page.shelves == shelves)
        #expect(page.weeklyContinuation == nil)
    }

    @Test(arguments: [400, 404, 200])
    func rejectedOrEmptyLeaderboardUsesWeeklyResults(_ status: Int) async throws {
        let page = try await VideoAPI.hypePage(leaderboard: {
            if status == 200 { return [VideoShelf(id: "empty", title: nil)] }
            throw InnerTubeError.http(status)
        }, weekly: { ([video], "next") })
        #expect(page.shelves.first?.id == VideoAPI.HomePage.weeklyID)
        #expect(page.shelves.first?.videos == [video])
        #expect(page.weeklyContinuation == "next")
    }

    @Test func cancellationAndOfflineDoNotTriggerSearch() async {
        for error: any Error in [CancellationError(), URLError(.notConnectedToInternet)] {
            do {
                _ = try await VideoAPI.hypePage(leaderboard: { throw error }, weekly: {
                    Issue.record("Unexpected retry")
                    return ([], nil)
                })
                Issue.record("Expected failure")
            } catch let received {
                #expect(received is CancellationError || (received as? URLError)?.code == .notConnectedToInternet)
            }
        }
    }

    @Test func emptySearchDoesNotReplaceSavedFeed() async {
        await #expect(throws: InnerTubeError.self) {
            try await VideoAPI.hypePage(leaderboard: { [] }, weekly: { ([], nil) })
        }
    }

    @MainActor @Test func weeklyCursorSurvivesFirstPageAndResetsOnRecovery() {
        let store = VideoFeedStore()
        let key = "Hype"
        let weekly = VideoShelf(id: VideoAPI.HomePage.weeklyID, title: nil, videos: [video])
        store.replaceHome(.init(shelves: [weekly], weeklyContinuation: "second"), key: key)
        #expect(store.moreTokens[key] == "second")
        #expect(!store.moreDone.contains(key))
        store.replaceHome(.init(shelves: [weekly]), key: key)
        #expect(store.moreDone.contains(key))
        store.replaceHome(.init(shelves: [VideoShelf(id: "0", title: nil, videos: [video])]), key: key)
        #expect(!store.moreDone.contains(key))
        #expect(store.moreTokens[key] == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KODA_HYPE_PROBE"] == "1"))
    func liveArabicFeedAndHTTP400Recovery() async throws {
        let page = try await VideoAPI.feed(topic: .hype, seeds: [])
        let videos = page.shelves.flatMap(\.videos)
        print("HYPE_PROBE \(VideoAPI.api.language)-\(VideoAPI.api.region) shelves=\(page.shelves.count) videos=\(videos.count)")
        #expect(!videos.isEmpty)
        let fallback = try await VideoAPI.hypePage(leaderboard: { throw InnerTubeError.http(400) })
        let first = fallback.shelves.flatMap(\.videos)
        let token = try #require(fallback.weeklyContinuation)
        let more = try await VideoAPI.weeklyVideos(continuation: token).0
        let unique = Set(more.map(\.id)).subtracting(first.map(\.id))
        print("HYPE_RECOVERY weekly=\(first.count) newOnSecondPage=\(unique.count)")
        #expect(!first.isEmpty)
        #expect(!unique.isEmpty)
    }
}
