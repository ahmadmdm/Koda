import Foundation
import Observation

/// When a feed that is already on screen is fetched again. Coming back to a page (from a video, the
/// mini player, a channel, another tab) never reloads it: only a pull to refresh, an explicit change
/// (account, region, chip, follows) or stale data when the viewer returns to the app does.
nonisolated enum FeedFreshness {
    /// Older than this, a feed is reloaded when the viewer comes back to the app or picks its chip again.
    static let staleAfter: TimeInterval = 30 * 60
    /// Subscriptions are checked sooner than Home: an upload can arrive at any moment, while a
    /// Home feed is recommendations that barely change in half an hour. The cached uploads stay on
    /// screen while the refresh runs.
    static let subscriptionsStaleAfter: TimeInterval = 10 * 60

    enum Trigger: Equatable {
        /// The page appeared again (a video closed or minimized, a tab or navigation pop).
        case reappear
        /// The app came back to the foreground, the connection came back, or a cached chip was chosen again.
        case revisit
    }

    static func isStale(loadedAt: Date?, after: TimeInterval = staleAfter, now: Date = .now) -> Bool {
        guard let loadedAt else { return true }
        return now.timeIntervalSince(loadedAt) >= after
    }

    /// Whether `trigger` should load the feed for a key that has `hasContent` loaded at `loadedAt`.
    static func needsLoad(hasContent: Bool, loadedAt: Date?, trigger: Trigger,
                          after: TimeInterval = staleAfter, now: Date = .now) -> Bool {
        guard hasContent else { return true }
        switch trigger {
        case .reappear: return false
        case .revisit: return isStale(loadedAt: loadedAt, after: after, now: now)
        }
    }
}

/// The video Home and Subscriptions feeds, kept outside their views so returning from a video (or any
/// rebuild of the tab's content) finds them exactly as they were: same chip, same shelves, same pages.
@MainActor
@Observable
final class VideoFeedStore {
    static let shared = VideoFeedStore()

    // MARK: Home

    var topic = VideoTopic.all[0]
    /// The key Home showed last, to tell a return to the page from a change of chip, account or region.
    @ObservationIgnored var shownKey: String?
    /// Each key's shelves (topic, account, language and region), so going back to a chip shows what it had at once.
    var feeds: [String: [VideoShelf]] = [:]
    var loadedAt: [String: Date] = [:]
    var errors: [String: String] = [:]
    var loadingKey: String?
    /// Videos appended past the topic's first shelves, keyed like `feeds`.
    var more: [String: [Video]] = [:]
    var moreTokens: [String: String] = [:]
    var moreDone: Set<String> = []
    var moreLoading: Set<String> = []
    var moreErrors: [String: String] = [:]
    var moreVisible: Set<String> = []
    /// When an offline copy on screen was saved.
    var cachedAt: [String: Date] = [:]
    /// Continue watching as it was when Home last loaded: the row (and the card above the feed) only
    /// changes on a load, so watching a video and coming back doesn't push the page down under the
    /// viewer. Progress bars still follow the history.
    var continueIDs: [String]?

    /// Replace pagination only once a refresh succeeds, preserving the last usable page on failure.
    func replaceHome(_ page: VideoAPI.HomePage, key: String) {
        feeds[key] = page.shelves
        more[key] = nil
        moreErrors[key] = nil
        moreTokens[key] = page.weeklyContinuation
        if page.shelves.first?.id == VideoAPI.HomePage.weeklyID, page.weeklyContinuation?.isEmpty != false {
            moreDone.insert(key)
        } else {
            moreDone.remove(key)
        }
    }

    // MARK: Subscriptions

    var subscriptionFeed: [Video] = []
    var subscriptionDates: [String: Date] = [:]
    var subscriptionKey: String?
    var subscriptionLoadedAt: Date?
    var subscriptionLoaded = false
    /// Token and feed key of the load in flight, if any. Automatic clues (foreground, network back)
    /// skip when a token is set, the tab's own task skips only when the running load is for its
    /// same key, and an older load's cleanup cannot clear a newer load's token.
    @ObservationIgnored var subscriptionLoadToken: UUID?
    @ObservationIgnored var subscriptionLoadKey: String?
    /// Next (older) page of the signed-in account feed, when it offered one. Shown as a footer
    /// under the list; nil when signed out, on RSS, or when YouTube has no further page.
    var subscriptionMoreToken: String?

    /// The follows (by id) and the account a Subscriptions feed belongs to.
    nonisolated static func subscriptionKey(follows: [String], account: String?) -> String {
        "\(follows.sorted().joined(separator: ","))|\(account ?? "")"
    }

    /// Home's in-memory key: the chip, the account, and the content language and region.
    nonisolated static func homeKey(topic: String, account: String?, language: String, region: String) -> String {
        "\(topic)|\(account ?? "")|\(language)|\(region)"
    }
}
