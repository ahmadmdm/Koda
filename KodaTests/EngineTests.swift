import Foundation
import Testing
@testable import Koda

/// Background refresh scheduling, the player's position-read rate, and the download manager's
/// launch work moved off the main thread.
@Suite struct EngineTests {
    // MARK: Background tasks

    @Test func identifiersFollowTheBundleAndMatchInfoPlist() throws {
        #expect(BackgroundRefreshPolicy.identifier(.refresh, bundleId: "com.koda.ios.x") == "com.koda.ios.x.refresh")
        #expect(BackgroundRefreshPolicy.identifier(.processing, bundleId: "com.koda.ios.x") == "com.koda.ios.x.processing")
        // An identifier missing from BGTaskSchedulerPermittedIdentifiers makes `register` fail.
        let permitted = try #require(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        let bundle = Bundle.main.bundleIdentifier
        #expect(permitted.contains(BackgroundRefreshPolicy.identifier(.refresh, bundleId: bundle)))
        #expect(permitted.contains(BackgroundRefreshPolicy.identifier(.processing, bundleId: bundle)))
        let modes = try #require(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        #expect(Set(modes).isSuperset(of: ["audio", "fetch", "processing"]))
    }

    @Test func nextRunsAreHoursAway() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let refresh = BackgroundRefreshPolicy.earliestBegin(.refresh, after: now).timeIntervalSince(now)
        let processing = BackgroundRefreshPolicy.earliestBegin(.processing, after: now).timeIntervalSince(now)
        #expect(refresh >= 2 * 3600 && refresh <= 4 * 3600)
        #expect(processing >= 2 * 3600 && processing <= 6 * 3600)
    }

    @Test func refreshNeverRunsLockedOrIncognito() {
        typealias P = BackgroundRefreshPolicy
        #expect(P.refreshSkip(protectedDataAvailable: false, incognito: false, online: true) == .locked)
        // Locked wins: before the first unlock even the incognito flag's store may be unreadable.
        #expect(P.refreshSkip(protectedDataAvailable: false, incognito: true, online: true) == .locked)
        #expect(P.refreshSkip(protectedDataAvailable: true, incognito: true, online: true) == .incognito)
        #expect(P.refreshSkip(protectedDataAvailable: true, incognito: false, online: false) == .offline)
        #expect(P.refreshSkip(protectedDataAvailable: true, incognito: false, online: true) == nil)
    }

    @Test func processingRunsOnlyForSmartDownloads() {
        typealias P = BackgroundRefreshPolicy
        #expect(P.processingSkip(protectedDataAvailable: true, incognito: false, smartDownloadsEnabled: false) == .notNeeded)
        #expect(P.processingSkip(protectedDataAvailable: false, incognito: false, smartDownloadsEnabled: true) == .locked)
        #expect(P.processingSkip(protectedDataAvailable: true, incognito: true, smartDownloadsEnabled: true) == .incognito)
        #expect(P.processingSkip(protectedDataAvailable: true, incognito: false, smartDownloadsEnabled: true) == nil)
        #expect(P.wantsProcessing(smartDownloadsEnabled: true))
        #expect(!P.wantsProcessing(smartDownloadsEnabled: false))
    }

    @Test func prefetchesTheFirstCategoriesOnly() {
        let all = RegionalCatalog.categories(for: "SA")
        let picked = BackgroundRefreshPolicy.categoriesToPrefetch(all)
        #expect(picked.count == min(all.count, BackgroundRefreshPolicy.categoryLimit))
        #expect(picked.map(\.id) == Array(all.prefix(picked.count)).map(\.id))
        #expect(picked.first?.source == .topSongs)
    }

    @Test func aSwitchedProfileOrAccountIsAnotherContext() {
        let a = BackgroundRefreshPolicy.Context(account: "A", profile: "P1", language: "ar", region: "SA")
        var b = a
        #expect(a == b)
        b.profile = "P2"
        #expect(a != b)
        b = a; b.account = nil
        #expect(a != b)
        b = a; b.region = "EG"
        #expect(a != b)
    }

    @Test func taskCompletesOnceWhenExpiryAndWorkRace() async {
        let calls = Counter()
        let completion = BackgroundTaskCompletion { success in calls.add(success) }
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 { group.addTask { completion.finish(i % 2 == 0) } }
        }
        #expect(calls.values.count == 1)
        #expect(!completion.finish(true))
    }

    @MainActor @Test func homeSnapshotKeyMatchesTheView() {
        #expect(MusicHomeView.cacheKey(accountId: nil, language: "ar", region: "SA") == "guest|ar|SA")
        #expect(MusicHomeView.cacheKey(accountId: "X", language: "en", region: "US") == "X|en|US")
    }

    /// The handler itself, as iOS would call it: with incognito on it does nothing and succeeds.
    @MainActor @Test func refreshHandlerDoesNothingWhileIncognito() async {
        let incognito = IncognitoMode.shared
        let was = incognito.enabled
        incognito.enabled = true
        defer { incognito.enabled = was }
        let homeKey = MusicHomeView.cacheKey(accountId: AccountModel.shared.active?.id.uuidString)
        let before = OfflineStore.shared.musicHomeDate(key: homeKey)
        let began = Date.now
        #expect(await BackgroundRefresh.run(.refresh))
        #expect(Date.now.timeIntervalSince(began) < 1)
        #expect(OfflineStore.shared.musicHomeDate(key: homeKey) == before)
        #expect(await BackgroundRefresh.run(.processing))
    }

    @Test func subscriptionsSnapshotRoundTrips() throws {
        let video = Video(id: "abc", title: "t", channel: "c")
        let saved = SubscriptionsFeedSnapshot.Saved(key: "k", feed: [video], dates: ["abc": Date(timeIntervalSince1970: 5)],
                                                    date: Date(timeIntervalSince1970: 9))
        let back = try JSONDecoder().decode(SubscriptionsFeedSnapshot.Saved.self, from: JSONEncoder().encode(saved))
        #expect(back.key == "k" && back.feed.map(\.id) == ["abc"] && back.dates["abc"] == saved.dates["abc"])
    }

    // MARK: Player position reads

    @Test func readsFourTimesASecondOnScreenOnceInTheBackground() {
        #expect(PlayerTickPolicy.interval(uiVisible: true) == 0.25)
        #expect(PlayerTickPolicy.interval(uiVisible: false) == 1)
    }

    @Test func slowReadsAtDoubleSpeedStillCountAsListening() {
        // One read a second at 2×: 2 s of song between reads must count; a seek of 30 s must not.
        let step = PlayerTickPolicy.maxListenStep(interval: 1, rate: 2)
        #expect(2.0 < step && step < 30)
        #expect(PlayerTickPolicy.maxListenStep(interval: 0.25, rate: 1) == 2)
        #expect(PlayerTickPolicy.maxListenStep(interval: 1, rate: 0.5) == 2)
    }

    @Test func exactMomentsOnlyInTheBackgroundAndStillAhead() {
        typealias P = PlayerTickPolicy
        #expect(P.boundaryTimes(uiVisible: true, crossfadeStart: 200, endLimit: 213.4, position: 10).isEmpty)
        #expect(P.boundaryTimes(uiVisible: false, crossfadeStart: 200, endLimit: 213.4, position: 10) == [200, 213.4])
        // Past the crossfade's start: only the end is left.
        #expect(P.boundaryTimes(uiVisible: false, crossfadeStart: 200, endLimit: 213.4, position: 205) == [213.4])
        #expect(P.boundaryTimes(uiVisible: false, crossfadeStart: nil, endLimit: nil, position: 0).isEmpty)
        #expect(P.boundaryTimes(uiVisible: false, crossfadeStart: .nan, endLimit: .infinity, position: 0).isEmpty)
    }

    /// The real song timings feed the boundaries: the end of a YouTube m4a (which plays on in
    /// silence) and the crossfade start, both from the header's exact length.
    @Test func boundariesComeFromTheTrackTiming() {
        let timing = TrackTiming(listed: 213, stream: 213, container: 213.0895, asset: 426.131, assetTrusted: false)
        let times = PlayerTickPolicy.boundaryTimes(uiVisible: false, crossfadeStart: timing.crossfadeStart(fade: 4),
                                                   endLimit: timing.endLimit, position: 100)
        #expect(times.count == 2)
        #expect(abs(times[0] - 209.0895) < 0.001)
        #expect(abs(times[1] - 213.3895) < 0.001)
    }

    // MARK: Video download manager launch

    @Test func onlyPartsFromBeforeLaunchAreStale() {
        let launch = Date(timeIntervalSince1970: 1000)
        #expect(VideoDownloadManager.isStalePartial(name: "a.m4a.1234.part", created: launch.addingTimeInterval(-5), launch: launch))
        // An audio download started after launch, while the sweep ran off the main thread.
        #expect(!VideoDownloadManager.isStalePartial(name: "a.m4a.1234.part", created: launch.addingTimeInterval(1), launch: launch))
        #expect(!VideoDownloadManager.isStalePartial(name: "a.m4a", created: launch.addingTimeInterval(-5), launch: launch))
        #expect(!VideoDownloadManager.isStalePartial(name: "a.m4a.part", created: nil, launch: launch))
    }

    @Test func sweepKeepsFinishedFilesAndNewParts() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("engine-partials-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let old = folder.appendingPathComponent("old.m4a.\(UUID().uuidString).part")
        let done = folder.appendingPathComponent("done.m4a")
        try Data([1]).write(to: old)
        try Data([1]).write(to: done)
        try fm.setAttributes([.creationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: old.path)
        let launch = Date.now
        let fresh = folder.appendingPathComponent("new.m4a.\(UUID().uuidString).part")
        try Data([1]).write(to: fresh)
        try fm.setAttributes([.creationDate: launch.addingTimeInterval(1)], ofItemAtPath: fresh.path)
        VideoDownloadManager.removeStalePartials(createdBefore: launch, in: folder)
        #expect(!fm.fileExists(atPath: old.path))
        #expect(fm.fileExists(atPath: done.path))
        #expect(fm.fileExists(atPath: fresh.path))
    }

    @Test func sessionHolderMakesOneSessionAcrossThreads() async {
        let made = Counter()
        let holder = MadeOnce<NSObject> {
            made.add(true)
            Thread.sleep(forTimeInterval: 0.01)
            return NSObject()
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { _ = holder.session.hash } }
        }
        #expect(made.values.count == 1)
    }
}

nonisolated private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Bool] = []
    func add(_ value: Bool) { lock.withLock { stored.append(value) } }
    var values: [Bool] { lock.withLock { stored } }
}
