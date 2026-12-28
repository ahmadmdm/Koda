import BackgroundTasks
import Foundation
import UIKit
import os

/// When the background tasks may run and what they work on: plain rules, tested apart from iOS.
nonisolated enum BackgroundRefreshPolicy {
    enum Kind: String, Sendable { case refresh, processing }

    /// Why a run does nothing.
    enum Skip: Equatable, Sendable {
        /// Before the first unlock after a restart: the library, the accounts and the snapshots
        /// can't be read or written, and a Home made from an empty library would replace the real one.
        case locked
        /// Incognito: nothing runs on its own while it is on (it fails closed, see `IncognitoMode`).
        case incognito
        case offline
        /// Processing only: smart downloads is off, or the phone isn't on Wi-Fi and power.
        case notNeeded
    }

    /// Home and the feeds every ~3 hours (iOS decides when; this is the earliest).
    static let refreshInterval: TimeInterval = 3 * 3600
    /// Smart downloads' own rule is "at most every 6 hours"; asking sooner would only find it done.
    static let processingInterval: TimeInterval = 4 * 3600
    /// The regional category pages fetched: the ones Home shows first (chart, trending, the region's
    /// own genres). The rest load when opened.
    static let categoryLimit = 6

    static func identifier(_ kind: Kind, bundleId: String?) -> String {
        "\(bundleId ?? "com.koda.ios").\(kind.rawValue)"
    }

    static func earliestBegin(_ kind: Kind, after now: Date) -> Date {
        now.addingTimeInterval(kind == .refresh ? refreshInterval : processingInterval)
    }

    static func refreshSkip(protectedDataAvailable: Bool, incognito: Bool, online: Bool) -> Skip? {
        if !protectedDataAvailable { return .locked }
        if incognito { return .incognito }
        if !online { return .offline }
        return nil
    }

    static func processingSkip(protectedDataAvailable: Bool, incognito: Bool, smartDownloadsEnabled: Bool) -> Skip? {
        if !protectedDataAvailable { return .locked }
        if incognito { return .incognito }
        if !smartDownloadsEnabled { return .notNeeded }
        return nil
    }

    /// The processing task is only asked for while there is something for it to do.
    static func wantsProcessing(smartDownloadsEnabled: Bool) -> Bool { smartDownloadsEnabled }

    static func categoriesToPrefetch(_ all: [RegionalCategory]) -> [RegionalCategory] {
        Array(all.prefix(categoryLimit))
    }

    /// Who a run works for. What it fetched is saved only while this is still who is active: a
    /// profile or account switch (or another language or region) in the meantime drops it.
    struct Context: Equatable, Sendable {
        var account: String?
        var profile: String?
        var language: String
        var region: String
    }
}

/// A finished-once guard for a `BGTask`: the work ending and the expiration handler can race, and
/// iOS wants `setTaskCompleted` once.
nonisolated final class BackgroundTaskCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let complete: @Sendable (Bool) -> Void

    init(_ complete: @escaping @Sendable (Bool) -> Void) { self.complete = complete }

    /// True the first time only.
    @discardableResult
    func finish(_ success: Bool) -> Bool {
        let first = lock.withLock { () -> Bool in
            if done { return false }
            done = true
            return true
        }
        if first { complete(success) }
        return first
    }
}

/// The background app refresh (Music Home, the region's category pages and the Subscriptions feed,
/// so A! opens on fresh content) and the background processing task (smart downloads, on Wi-Fi and
/// power). Both are rescheduled after every run and whenever A! goes to the background.
@MainActor
enum BackgroundRefresh {
    nonisolated private static let log = Logger(subsystem: "com.koda.ios", category: "background")

    static var refreshId: String { BackgroundRefreshPolicy.identifier(.refresh, bundleId: Bundle.main.bundleIdentifier) }
    static var processingId: String { BackgroundRefreshPolicy.identifier(.processing, bundleId: Bundle.main.bundleIdentifier) }

    /// Called once at launch, before it finishes (iOS requires the handlers by then).
    static func register() {
        // `using: nil`: iOS calls the handlers on a background queue. They are @Sendable and hop to
        // the main actor themselves (a main-actor closure called there would trap).
        for kind in [BackgroundRefreshPolicy.Kind.refresh, .processing] {
            let id = BackgroundRefreshPolicy.identifier(kind, bundleId: Bundle.main.bundleIdentifier)
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { @Sendable task in
                start(task, kind: kind)
            }
            if !registered { log.error("background task \(id, privacy: .public) not registered") }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { scheduleAll() }
        }
    }

    /// Asks iOS for the next runs (a request with the same identifier replaces the earlier one).
    static func scheduleAll() {
        schedule(.refresh)
        if BackgroundRefreshPolicy.wantsProcessing(smartDownloadsEnabled: SmartDownloads.shared.isEnabled) {
            schedule(.processing)
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: processingId)
        }
    }

    private static func schedule(_ kind: BackgroundRefreshPolicy.Kind) {
        let begin = BackgroundRefreshPolicy.earliestBegin(kind, after: .now)
        let request: BGTaskRequest
        switch kind {
        case .refresh:
            request = BGAppRefreshTaskRequest(identifier: refreshId)
        case .processing:
            let processing = BGProcessingTaskRequest(identifier: processingId)
            processing.requiresNetworkConnectivity = true
            processing.requiresExternalPower = true
            request = processing
        }
        request.earliestBeginDate = begin
        do { try BGTaskScheduler.shared.submit(request) } catch {
            // The simulator refuses every request (and so do Background App Refresh switched off, or
            // Low Power Mode): nothing more to do than note it.
            log.info("background \(kind.rawValue, privacy: .public) not scheduled: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The launch handler, on iOS's background queue.
    nonisolated private static func start(_ task: BGTask, kind: BackgroundRefreshPolicy.Kind) {
        nonisolated(unsafe) let task = task
        let completion = BackgroundTaskCompletion { success in task.setTaskCompleted(success: success) }
        let work = Task { @MainActor in
            // Rescheduled first, so a run that is cut short still has a next one.
            scheduleAll()
            return await run(kind)
        }
        // Time is up: stop the work (each step checks for cancellation and saves nothing
        // half-done) and tell iOS at once.
        task.expirationHandler = { @Sendable in
            work.cancel()
            completion.finish(false)
        }
        Task.detached {
            let success = await work.value
            completion.finish(success)
        }
    }

    /// One run of a task's work; also the test hook (`KodaTests/EngineTests.swift`) and the debug
    /// launch argument `-KodaRunBackgroundTask refresh|processing`. Returns whether it succeeded.
    static func run(_ kind: BackgroundRefreshPolicy.Kind) async -> Bool {
        let begun = Date.now
        let result: Bool
        switch kind {
        case .refresh: result = await refresh()
        case .processing: result = await process()
        }
        log.notice("background \(kind.rawValue, privacy: .public) finished ok=\(result) in \(Date.now.timeIntervalSince(begun), format: .fixed(precision: 2))s")
        return result
    }

    static func currentContext() -> BackgroundRefreshPolicy.Context {
        BackgroundRefreshPolicy.Context(account: AccountModel.shared.active?.id.uuidString,
                                        profile: LibraryStore.shared.profiles.activeId?.uuidString,
                                        language: InnerTube.shared.language, region: InnerTube.shared.region)
    }

    // MARK: Refresh

    private static func refresh() async -> Bool {
        if let skip = BackgroundRefreshPolicy.refreshSkip(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
                                                         incognito: IncognitoMode.isOn, online: NetworkStatus.shared.isOnline) {
            log.info("background refresh skipped: \(String(describing: skip), privacy: .public)")
            return true
        }
        let context = currentContext()
        func stillCurrent() -> Bool { !Task.isCancelled && currentContext() == context }

        // A background refresh is short and iOS decides when it runs: the two feeds A! opens on
        // go first. The regional category pages are only a prefetch and run last, so they cannot
        // use up the task's time before the Subscriptions feed is refreshed.
        let offline = OfflineStore.shared, library = LibraryStore.shared
        let homeKey = MusicHomeView.cacheKey(accountId: context.account, language: context.language, region: context.region)
        var ok = true
        do {
            let seed = library.recentSongs.first ?? library.data.likedSongs.first?.song
            let snapshot = try await MusicHomeView.prefetchSnapshot(seed: seed, previous: offline.musicHome(key: homeKey))
            if stillCurrent() { offline.saveMusicHome(snapshot, key: homeKey) }
        } catch {
            ok = false
            log.info("background refresh: Home failed: \(error.localizedDescription, privacy: .public)")
        }
        guard stillCurrent() else { return false }

        ok = await SubscriptionsFeedSnapshot.refresh(context: context, stillCurrent: stillCurrent) && ok
        guard stillCurrent() else { return false }

        // The region's first category pages (only those past their time to live are fetched).
        for category in BackgroundRefreshPolicy.categoriesToPrefetch(RegionalCatalog.categories(for: context.region)) {
            guard stillCurrent() else { return false }
            _ = try? await RegionalCache.shared.load(category, region: context.region, language: context.language)
        }
        return ok && !Task.isCancelled
    }

    // MARK: Processing

    private static func process() async -> Bool {
        let smart = SmartDownloads.shared
        if let skip = BackgroundRefreshPolicy.processingSkip(protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
                                                            incognito: IncognitoMode.isOn, smartDownloadsEnabled: smart.isEnabled) {
            log.info("background processing skipped: \(String(describing: skip), privacy: .public)")
            return true
        }
        _ = await smart.runForBackgroundTask()
        return !Task.isCancelled
    }

    // MARK: Debug hook

    /// `-KodaRunBackgroundTask refresh` (or `processing`) on the launch arguments runs that task's work
    /// a few seconds after launch, as iOS would: the simulator never runs BGTasks itself.
    static func runDebugHookIfAsked() {
        #if DEBUG
        guard let name = UserDefaults.standard.string(forKey: "KodaRunBackgroundTask"),
              let kind = BackgroundRefreshPolicy.Kind(rawValue: name) else { return }
        Task {
            try? await Task.sleep(for: .seconds(3))
            log.notice("debug hook: running background \(kind.rawValue, privacy: .public)")
            _ = await run(kind)
        }
        #endif
    }
}

/// The Subscriptions feed as `SubscriptionsView` loads it (one RSS feed per followed channel plus the
/// account's own feed), fetched in the background, put in `VideoFeedStore` and saved, so the tab
/// shows it at once after a cold launch too (`restore`).
@MainActor
enum SubscriptionsFeedSnapshot {
    nonisolated struct Saved: Codable, Sendable {
        var key: String
        var feed: [Video]
        var dates: [String: Date]
        var date: Date
        /// Next (older) page of the account feed, when it had one.
        var next: String? = nil
    }

    private static func storageKey(_ feedKey: String) -> String { "subscriptions-feed|\(feedKey)" }

    /// The key `SubscriptionsView` uses for the follows and account active now.
    static func currentKey() -> (key: String, follows: [ChannelSummary]) {
        let account = AccountModel.shared.active
        let follows = LibraryStore.shared.subscriptions(for: account)
        return (VideoFeedStore.subscriptionKey(follows: follows.map(\.id), account: account?.id.uuidString), follows)
    }

    static func refresh(context: BackgroundRefreshPolicy.Context, stillCurrent: () -> Bool) async -> Bool {
        let (key, follows) = currentKey()
        let signedIn = AccountAPI.isSignedIn
        guard !follows.isEmpty || signedIn else { return true }
        let avatars = Dictionary(follows.compactMap { c in c.avatar.map { (c.id, $0) } }, uniquingKeysWith: { a, _ in a })
        let split = SubscriptionsFeed.split(follows)
        let sources = await SubscriptionsFeed.fetchSources(deviceChannelIDs: split.device, accountChannelIDs: split.account,
                                                           signedIn: signedIn)
        // Cancelled requests come back empty: nothing of this may replace a good feed.
        guard stillCurrent(), currentKey().key == key else { return false }
        let now = Date.now
        let built = SubscriptionsFeed.merge(channelVideos: sources.channels, accountVideos: sources.account,
                                            avatars: avatars, now: now)
        let feed = LibraryStore.shared.filtered(built.videos)
        guard !feed.isEmpty else { return false }
        let kept = Set(feed.map(\.id))
        let dates = built.dates.filter { kept.contains($0.key) }
        OfflineStore.shared.save(Saved(key: key, feed: feed, dates: dates, date: now, next: sources.accountNext),
                                 key: storageKey(key))
        apply(feed: feed, dates: dates, key: key, date: now, next: sources.accountNext)
        return true
    }

    /// At launch: the saved feed into the empty store, for the follows and account active now. The
    /// tab still loads a fresh one when this is older than its window (`FeedFreshness`).
    static func restore() async {
        let store = VideoFeedStore.shared
        guard UIApplication.shared.isProtectedDataAvailable, store.subscriptionFeed.isEmpty else { return }
        let key = currentKey().key
        let name = storageKey(key)
        let offline = OfflineStore.shared
        // Hundreds of videos: decoded off the main thread, which is busy with the first screens.
        guard let saved = await offline.loadInBackground(Saved.self, key: name), saved.key == key,
              store.subscriptionFeed.isEmpty, currentKey().key == key else { return }
        apply(feed: saved.feed, dates: saved.dates, key: key, date: saved.date, next: saved.next)
    }

    private static func apply(feed: [Video], dates: [String: Date], key: String, date: Date, next: String?) {
        let store = VideoFeedStore.shared
        store.subscriptionDates = dates
        store.subscriptionFeed = feed
        store.subscriptionKey = key
        store.subscriptionLoaded = true
        store.subscriptionLoadedAt = date
        store.subscriptionMoreToken = next
    }
}
