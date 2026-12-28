import Foundation
import Testing
@testable import Koda

/// The Subscriptions feed mixes exact RSS publish dates with the account feed's relative ages
/// ("3 hours ago", "قبل ٣ ساعات"). These tests pin the merged order and the freshness window that
/// decides when the cached uploads are revalidated.
@Suite struct SubscriptionsFeedTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func rss(_ id: String, published: Date, channelId: String = "UC1", avatar: String? = nil) -> Video {
        var video = Video(id: id, title: "Title \(id)", channel: "Channel", channelId: channelId, channelAvatar: avatar)
        video.publishedDate = published
        video.published = "1 hour ago"
        return video
    }

    private func account(_ id: String, age: String?, live: Bool = false, avatar: String? = nil) -> Video {
        Video(id: id, title: "Title \(id)", channel: "Channel \(id)", channelId: "UC-\(id)", channelAvatar: avatar,
              thumbnail: "https://example.com/\(id).jpg", views: "1K views", published: age, isLive: live)
    }

    @Test func accountUploadsAreSortedAmongDatedRssUploads() {
        let built = SubscriptionsFeed.merge(
            channelVideos: [
                rss("rss-1h", published: now.addingTimeInterval(-3600)),
                rss("rss-5h", published: now.addingTimeInterval(-5 * 3600)),
            ],
            accountVideos: [
                account("account-2h", age: "2 hours ago"),
                account("account-10h", age: "10 hours ago"),
            ],
            now: now)
        #expect(built.videos.map(\.id) == ["rss-1h", "account-2h", "rss-5h", "account-10h"])
        #expect(built.dates["account-2h"] == PublishedDate.parse("2 hours ago", now: now))
        #expect(built.dates["rss-5h"] == now.addingTimeInterval(-5 * 3600))
    }

    @Test func duplicateKeepsExactRssDateAndFillsMissingFields() {
        let exact = now.addingTimeInterval(-9 * 3600)
        var fromRSS = rss("same", published: exact, channelId: "UC1")
        fromRSS.views = nil
        fromRSS.durationText = nil
        var fromAccount = account("same", age: "1 hour ago", avatar: "https://example.com/avatar.jpg")
        fromAccount.durationText = "12:34"

        let built = SubscriptionsFeed.merge(channelVideos: [fromRSS], accountVideos: [fromAccount], now: now)

        #expect(built.videos.map(\.id) == ["same"])
        let video = built.videos[0]
        #expect(video.publishedDate == exact)
        #expect(video.channelAvatar == "https://example.com/avatar.jpg")
        #expect(video.durationText == "12:34")
        #expect(video.views == "1K views")
        // The exact RSS date wins over the account copy's "1 hour ago".
        #expect(built.dates["same"] == exact)
    }

    @Test func uploadsWithTheSameAgeKeepTheAccountFeedsOrder() {
        let built = SubscriptionsFeed.merge(
            channelVideos: [],
            accountVideos: [
                account("first", age: "3 hours ago"),
                account("second", age: "3 hours ago"),
                account("third", age: "1 day ago"),
                account("fourth", age: "3 hours ago"),
            ],
            now: now)
        #expect(built.videos.map(\.id) == ["first", "second", "fourth", "third"])
    }

    @Test func liveStreamStaysAheadAndUndatedUploadsGoLastInSourceOrder() {
        let built = SubscriptionsFeed.merge(
            channelVideos: [rss("rss", published: now.addingTimeInterval(-1800))],
            accountVideos: [
                account("undated-a", age: nil),
                account("live", age: "1,234 watching now", live: true),
                account("undated-b", age: nil),
            ],
            now: now)
        #expect(built.videos.map(\.id) == ["live", "rss", "undated-a", "undated-b"])
        #expect(built.dates["live"] == now)
        #expect(built.dates["undated-a"] == nil)
    }

    @Test func rssUploadGetsItsChannelsAvatarFromTheFollowedChannel() {
        let built = SubscriptionsFeed.merge(
            channelVideos: [rss("v", published: now, channelId: "UC1")],
            accountVideos: [],
            avatars: ["UC1": "https://example.com/uc1.jpg"],
            now: now)
        #expect(built.videos.first?.channelAvatar == "https://example.com/uc1.jpg")
    }

    @Test func emptySourcesBuildAnEmptyFeed() {
        let built = SubscriptionsFeed.merge(channelVideos: [], accountVideos: [], now: now)
        #expect(built.videos.isEmpty)
        #expect(built.dates.isEmpty)
    }

    @Test func deviceFollowsAndAccountChannelsAreSplitBySource() {
        let device = ChannelSummary(id: "d1", name: "Device")
        let accountOnly = ChannelSummary(id: "a1", name: "Account", accounts: ["acct"], onDevice: false)
        let both = ChannelSummary(id: "b1", name: "Both", accounts: ["acct"], onDevice: true)
        let split = SubscriptionsFeed.split([device, accountOnly, both])
        // A follow that is both the device's and the account's is read once, through RSS.
        #expect(split.device == ["d1", "b1"])
        #expect(split.account == ["a1"])
    }

    @Test func anOlderAccountPageKeepsAlreadyResolvedDates() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let seenDate = PublishedDate.parse("1 hour ago", now: t0)
        let existing = SubscriptionsFeed.merge(channelVideos: [], accountVideos: [account("seen", age: "1 hour ago")], now: t0)
        #expect(existing.dates["seen"] == seenDate)

        // Three hours later an older page is merged in. Re-reading the on-screen row's "1 hour ago"
        // at the new time would make it newer than the page's "3 hours ago" row and jump it ahead.
        let later = t0.addingTimeInterval(3 * 3600)
        let merged = SubscriptionsFeed.merge(
            channelVideos: existing.videos,
            accountVideos: [account("seen", age: "1 hour ago"), account("page-new", age: "3 hours ago")],
            knownDates: existing.dates, now: later)
        #expect(merged.videos.map(\.id) == ["page-new", "seen"])
        #expect(merged.dates["seen"] == seenDate)
    }
}

@Suite struct AccountFeedContinuationTests {
    @Test func readsNewerAndClassicContinuationRows() {
        let newer = #"{"onResponseReceivedActions":[{"appendContinuationItemsAction":{"continuationItems":[{"continuationItemViewModel":{"continuationCommand":{"innertubeCommand":{"continuationCommand":{"token":"NEXT-VM"}}}}}]}}]}"#
        #expect(AccountAPI.feedContinuation(J(data: Data(newer.utf8))) == "NEXT-VM")
        let classic = #"{"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[{"videoRenderer":{"videoId":"a"}}]}},{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"NEXT-R"}}}}]}}}}]}}}"#
        #expect(AccountAPI.feedContinuation(J(data: Data(classic.utf8))) == "NEXT-R")
        #expect(AccountAPI.feedContinuation(J(data: Data(#"{"contents":{}}"#.utf8))) == nil)
    }

    @Test func savedSnapshotsWithoutANextTokenStillDecode() throws {
        let json = #"{"key":"k","feed":[],"dates":{},"date":0}"#
        let saved = try JSONDecoder().decode(SubscriptionsFeedSnapshot.Saved.self, from: Data(json.utf8))
        #expect(saved.key == "k")
        #expect(saved.next == nil)
    }
}

/// The account's subscriptions feed writes its ages in the content language, which can be any of
/// the seven Settings offers. Ordering it by date depends on reading all of them.
@Suite struct PublishedDateLanguageTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
    private func ago(_ text: String) -> Int? {
        PublishedDate.parse(text, now: now, calendar: calendar).map { Int(now.timeIntervalSince($0).rounded()) }
    }

    @Test func readsTheOtherContentLanguages() {
        #expect(ago("il y a 3 heures") == 3 * 3600)
        #expect(ago("il y a 2 jours") == 2 * 86400)
        #expect(ago("il y a 1 semaine") == 7 * 86400)
        #expect(ago("il y a 3 mois").map { $0 > 80 * 86400 && $0 < 95 * 86400 } == true)
        #expect(ago("vor 3 Stunden") == 3 * 3600)
        #expect(ago("vor 2 Tagen") == 2 * 86400)
        #expect(ago("vor 1 Woche") == 7 * 86400)
        #expect(ago("vor 1 Monat").map { $0 > 27 * 86400 && $0 < 32 * 86400 } == true)
        #expect(ago("hace 5 minutos") == 300)
        #expect(ago("hace 2 días") == 2 * 86400)
        #expect(ago("hace 1 mes").map { $0 > 27 * 86400 && $0 < 32 * 86400 } == true)
        #expect(ago("3 saat önce") == 3 * 3600)
        #expect(ago("2 gün önce") == 2 * 86400)
        #expect(ago("1 hafta önce") == 7 * 86400)
        #expect(ago("1 ay önce").map { $0 > 27 * 86400 && $0 < 32 * 86400 } == true)
        #expect(ago("3 時間前") == 3 * 3600)
        #expect(ago("2 日前") == 2 * 86400)
        #expect(ago("1 週間前") == 7 * 86400)
        #expect(ago("1 か月前").map { $0 > 27 * 86400 && $0 < 32 * 86400 } == true)
        #expect(ago("hace un momento") == 0)
        #expect(ago("nonsense") == nil)
    }
}

@Suite struct SubscriptionFreshnessTests {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    @Test func subscriptionsBecomeStaleAfterTenMinutes() {
        #expect(!FeedFreshness.needsLoad(hasContent: true, loadedAt: now.addingTimeInterval(-9 * 60), trigger: .revisit,
                                         after: FeedFreshness.subscriptionsStaleAfter, now: now))
        #expect(FeedFreshness.needsLoad(hasContent: true, loadedAt: now.addingTimeInterval(-10 * 60), trigger: .revisit,
                                        after: FeedFreshness.subscriptionsStaleAfter, now: now))
        // Empty, or cached without a load time (an old snapshot), always loads.
        #expect(FeedFreshness.needsLoad(hasContent: false, loadedAt: now, trigger: .revisit,
                                        after: FeedFreshness.subscriptionsStaleAfter, now: now))
        #expect(FeedFreshness.needsLoad(hasContent: true, loadedAt: nil, trigger: .revisit,
                                        after: FeedFreshness.subscriptionsStaleAfter, now: now))
    }

    @Test func homeKeepsItsHalfHourWindow() {
        #expect(FeedFreshness.subscriptionsStaleAfter < FeedFreshness.staleAfter)
        #expect(!FeedFreshness.needsLoad(hasContent: true, loadedAt: now.addingTimeInterval(-20 * 60),
                                         trigger: .revisit, now: now))
        #expect(FeedFreshness.needsLoad(hasContent: true, loadedAt: now.addingTimeInterval(-30 * 60),
                                        trigger: .revisit, now: now))
    }
}

/// The account's `FEsubscriptions` answer mixes classic `videoRenderer` rows and newer
/// `lockupViewModel` rows in one list. Both must stay interleaved in the order YouTube returned.
@Suite struct AccountFeedOrderTests {
    @Test func mixedRendererRowsKeepTheirOrder() {
        let json = """
        {"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
          {"itemSectionRenderer":{"contents":[
            {"videoRenderer":{"videoId":"a","title":{"simpleText":"A"},"ownerText":{"simpleText":"Chan"},"publishedTimeText":{"simpleText":"1 hour ago"}}},
            {"lockupViewModel":{"contentId":"b","contentType":"VIDEO","metadata":{"lockupMetadataViewModel":{"title":{"content":"B"},"metadata":{"contentMetadataViewModel":{"metadataRows":[{"metadataParts":[{"text":{"content":"Chan"}},{"text":{"content":"1K views · 2 hours ago"}}]}]}}}}}},
            {"videoRenderer":{"videoId":"c","title":{"simpleText":"C"},"ownerText":{"simpleText":"Chan"},"publishedTimeText":{"simpleText":"3 hours ago"}}},
            {"lockupViewModel":{"contentId":"d","contentType":"VIDEO","metadata":{"lockupMetadataViewModel":{"title":{"content":"D"},"metadata":{"contentMetadataViewModel":{"metadataRows":[{"metadataParts":[{"text":{"content":"Chan"}},{"text":{"content":"2K views · 4 hours ago"}}]}]}}}}}}
          ]}}
        ]}}}}]}}}
        """
        let videos = AccountAPI.videos(in: J(data: Data(json.utf8)))
        #expect(videos.map(\.id) == ["a", "b", "c", "d"])
        #expect(videos.map(\.published) == ["1 hour ago", "2 hours ago", "3 hours ago", "4 hours ago"])
    }
}
