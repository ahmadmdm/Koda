import Foundation
import Testing
@testable import Koda

@Suite struct VideoFeedFreshnessTests {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    @Test func comingBackToAPageNeverReloadsAFeedItHas() {
        // Back from a video, the mini player, a channel or another tab: even an hour-old feed stays.
        #expect(!FeedFreshness.needsLoad(hasContent: true, loadedAt: now.addingTimeInterval(-60), trigger: .reappear, now: now))
        #expect(!FeedFreshness.needsLoad(hasContent: true, loadedAt: now.addingTimeInterval(-3600), trigger: .reappear, now: now))
    }

    @Test func aPageWithNothingLoadedLoads() {
        #expect(FeedFreshness.needsLoad(hasContent: false, loadedAt: nil, trigger: .reappear, now: now))
        #expect(FeedFreshness.needsLoad(hasContent: false, loadedAt: now, trigger: .revisit, now: now))
    }

    @Test func returningToTheAppReloadsOnlyAfterHalfAnHour() {
        #expect(!FeedFreshness.needsLoad(hasContent: true, loadedAt: now.addingTimeInterval(-29 * 60), trigger: .revisit, now: now))
        #expect(FeedFreshness.needsLoad(hasContent: true, loadedAt: now.addingTimeInterval(-30 * 60), trigger: .revisit, now: now))
        // Content with no load time (an offline copy) counts as stale.
        #expect(FeedFreshness.needsLoad(hasContent: true, loadedAt: nil, trigger: .revisit, now: now))
    }

    @Test func homeKeysSeparateChipsAccountsAndRegions() {
        let base = VideoFeedStore.homeKey(topic: "For you", account: nil, language: "ar", region: "SA")
        #expect(base == "For you||ar|SA")
        #expect(base != VideoFeedStore.homeKey(topic: "Music", account: nil, language: "ar", region: "SA"))
        #expect(base != VideoFeedStore.homeKey(topic: "For you", account: "A", language: "ar", region: "SA"))
        #expect(base != VideoFeedStore.homeKey(topic: "For you", account: nil, language: "ar", region: "AE"))
    }

    @Test func subscriptionKeyFollowsTheChannelsNotTheirCountOrOrder() {
        let a = VideoFeedStore.subscriptionKey(follows: ["UC1", "UC2"], account: nil)
        #expect(a == VideoFeedStore.subscriptionKey(follows: ["UC2", "UC1"], account: nil))
        // Same number of follows, a different channel: a new feed.
        #expect(a != VideoFeedStore.subscriptionKey(follows: ["UC1", "UC3"], account: nil))
        #expect(a != VideoFeedStore.subscriptionKey(follows: ["UC1", "UC2"], account: "acct"))
    }
}
