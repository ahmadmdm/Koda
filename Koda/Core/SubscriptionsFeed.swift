import Foundation

/// Builds the Subscriptions feed from the two sources `SubscriptionsView` and the background
/// refresh share:
/// - each followed channel's public RSS feed, whose entries carry an exact publish date;
/// - the signed-in account's `FEsubscriptions` feed, which arrives newest first with only a
///   relative age ("3 hours ago", "قبل ٣ ساعات") and no exact timestamp.
///
/// Merging here gives both sources one order: every video is placed by its own date, so an
/// account-only upload never jumps ahead of a newer RSS upload just because the account feed has
/// no exact timestamps. A video present in both keeps the exact RSS date and fills whatever the
/// other copy had, so the result does not depend on which request finished first.
nonisolated enum SubscriptionsFeed {
    struct Built: Equatable, Sendable {
        var videos: [Video]
        /// Resolved publish date per video id (exact from RSS, otherwise worked out from the age text).
        var dates: [String: Date]
    }

    struct Sources: Sendable {
        var channels: [Video]
        var account: [Video]
        var accountNext: String?
    }

    /// The device's own follows and the active account's channels, as ids. The first set is read
    /// through RSS (works signed out); the second through the account feed when signed in.
    static func split(_ follows: [ChannelSummary]) -> (device: [String], account: [String]) {
        var device: [String] = []
        var account: [String] = []
        for channel in follows {
            if channel.isDeviceFollow { device.append(channel.id) } else { account.append(channel.id) }
        }
        return (device, account)
    }

    /// Fetches the sources concurrently. RSS is requested per channel only for the device's own
    /// follows; when signed in, the account feed already lists the account channels' uploads
    /// newest first, so one request replaces one RSS request per account channel. If that feed
    /// fails or comes back empty while the account's channels are listed, they fall back to RSS so
    /// a bad answer from YouTube cannot empty the tab.
    static func fetchSources(deviceChannelIDs: [String], accountChannelIDs: [String] = [], signedIn: Bool) async -> Sources {
        var devices: [Video] = []
        var accountVideos: [Video] = []
        var accountNext: String?
        var accountOK = true
        await withTaskGroup(of: (Bool, [Video], String?, Bool).self) { group in
            group.addTask { (false, await VideoAPI.rssFeeds(channelIds: deviceChannelIDs), nil, true) }
            if signedIn {
                group.addTask {
                    do {
                        let page = try await AccountAPI.subscriptionsFeed()
                        return (true, page.videos, page.next, !page.videos.isEmpty)
                    } catch {
                        return (true, [], nil, false)
                    }
                }
            }
            for await (isAccount, videos, next, ok) in group {
                if isAccount {
                    accountVideos = videos
                    accountNext = next
                    accountOK = ok
                } else {
                    devices = videos
                }
            }
        }
        if signedIn, !accountOK, !accountChannelIDs.isEmpty, !Task.isCancelled {
            devices += await VideoAPI.rssFeeds(channelIds: accountChannelIDs)
            accountVideos = []
            accountNext = nil
        }
        return Sources(channels: devices, account: accountVideos, accountNext: accountOK ? accountNext : nil)
    }

    /// One list, newest first: dated videos (RSS's exact dates and the account feed's relative
    /// ages resolved against `now`), then videos with no date in their source order. A live stream
    /// with no age ("watching now") counts as happening at `now`, so it stays above fresh uploads.
    /// Equal dates keep source order: RSS channels in follow order, then YouTube's own order inside
    /// the account feed. `knownDates` are dates already resolved for videos on screen (the account
    /// feed's relative ages are fixed at the moment they were read); passing them when an older
    /// page is merged in keeps those ages — and the order — from drifting as time passes.
    static func merge(channelVideos: [Video], accountVideos: [Video], avatars: [String: String] = [:],
                      knownDates: [String: Date] = [:], now: Date = .now) -> Built {
        var order: [String] = []
        var byID: [String: Candidate] = [:]

        for source in [channelVideos, accountVideos] {
            for raw in source {
                var video = raw
                if video.channelAvatar?.isEmpty != false, let channel = video.channelId,
                   let avatar = avatars[channel], !avatar.isEmpty {
                    video.channelAvatar = avatar
                }
                let resolved = video.publishedDate ?? knownDates[video.id] ?? PublishedDate.parse(video.published, now: now)
                if var existing = byID[video.id] {
                    existing.absorb(video, resolved: resolved)
                    byID[video.id] = existing
                } else {
                    order.append(video.id)
                    byID[video.id] = Candidate(video: video, date: resolved, index: order.count - 1)
                }
            }
        }

        let sorted = order.compactMap { byID[$0] }.sorted { a, b in
            let da = a.sortDate(now: now), db = b.sortDate(now: now)
            switch (da, db) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.index < b.index
            }
        }
        var dates: [String: Date] = [:]
        for candidate in sorted {
            if let date = candidate.sortDate(now: now) { dates[candidate.video.id] = date }
        }
        return Built(videos: sorted.map(\.video), dates: dates)
    }

    private struct Candidate {
        var video: Video
        var date: Date?
        var index: Int

        /// A live stream whose row says "watching now" has no age to parse; it is happening now,
        /// so it stays at the top rather than dropping behind every dated upload.
        func sortDate(now: Date) -> Date? {
            date ?? (video.isLive ? now : nil)
        }

        /// Keeps the exact date when either copy has one, and fills blanks from the other copy.
        mutating func absorb(_ other: Video, resolved: Date?) {
            func blank(_ s: String?) -> Bool { s?.isEmpty ?? true }
            if video.publishedDate == nil, let exact = other.publishedDate {
                video.publishedDate = exact
                date = exact
            } else if date == nil {
                date = resolved
            }
            if video.title.isEmpty { video.title = other.title }
            if video.channel.isEmpty { video.channel = other.channel }
            if blank(video.channelId) { video.channelId = other.channelId }
            if blank(video.channelAvatar) { video.channelAvatar = other.channelAvatar }
            if blank(video.thumbnail) { video.thumbnail = other.thumbnail }
            if blank(video.durationText) { video.durationText = other.durationText }
            if blank(video.views) { video.views = other.views }
            if blank(video.published) { video.published = other.published }
            video.isLive = video.isLive || other.isLive
            video.isShort = video.isShort || other.isShort
        }
    }
}
