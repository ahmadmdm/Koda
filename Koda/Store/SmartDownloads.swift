import Foundation
import Observation
import UIKit
import os

/// Which songs smart downloads keeps, and when it may run: plain rules, tested apart from the store.
nonisolated enum SmartDownloadsMath {
    static let limit = 30
    /// Plays older than this don't count towards "most played".
    static let window: TimeInterval = 90 * 24 * 3600

    /// The listener's top songs: plays in the last 90 days (a full listen counts more than a short
    /// one) plus a bonus for a like, minus anything blocked, disliked or not from YouTube.
    static func selection(plays: [PlayRecord], liked: [LikedSong], affinity: AffinityData,
                          now: Date, limit: Int = limit) -> [Song] {
        var scores: [String: (song: Song, score: Double)] = [:]
        for play in plays where now.timeIntervalSince(play.date) <= window {
            let w = play.seconds >= SkipRule.minimumSeconds ? 1.0 : 0.25
            scores[play.song.id] = (play.song, (scores[play.song.id]?.score ?? 0) + w)
        }
        for like in liked { scores[like.song.id] = (scores[like.song.id]?.song ?? like.song, (scores[like.song.id]?.score ?? 0) + 3) }
        let blocked = Set(affinity.blocked.map(\.id))
        return scores.values
            .filter { !$0.song.isLocal && !AffinityMath.isExcluded($0.song, in: affinity, blocked: blocked, now: now) }
            .sorted { $0.score == $1.score ? $0.song.id < $1.song.id : $0.score > $1.score }
            .prefix(limit).map(\.song)
    }

    /// What to fetch and what to remove. Only songs smart downloads added itself are ever removed;
    /// songs the listener removed by hand are not fetched again.
    static func plan(target: [Song], downloaded: Set<String>, smartAdded: Set<String>, declined: Set<String>)
        -> (download: [Song], remove: [String]) {
        let wanted = Set(target.map(\.id))
        let download = target.filter { !downloaded.contains($0.id) && !declined.contains($0.id) }
        let remove = smartAdded.filter { !wanted.contains($0) && downloaded.contains($0) }.sorted()
        return (download, remove)
    }

    /// On Wi-Fi (not a hotspot), and charging or at least not in Low Power Mode.
    static func canRun(wifi: Bool, expensive: Bool, charging: Bool, lowPower: Bool) -> Bool {
        wifi && !expensive && (charging || !lowPower)
    }
}

/// "Smart downloads" (تنزيل ذكي): keeps the listener's top ~30 songs downloaded for offline, on
/// Wi-Fi only, and removes the ones that dropped out (only those it added itself). Off by default.
@MainActor
@Observable
final class SmartDownloads {
    static let shared = SmartDownloads()
    static let enabledKey = "smartDownloads"
    private static let addedKey = "smartDownloadIds"
    private static let declinedKey = "smartDownloadDeclined"
    private static let lastRunKey = "smartDownloadsLastRun"
    private static let log = Logger(subsystem: "com.koda.ios", category: "smartdownloads")

    private(set) var isRunning = false
    private(set) var lastRun: Date? = UserDefaults.standard.object(forKey: SmartDownloads.lastRunKey) as? Date
    @ObservationIgnored private var task: Task<Void, Never>?

    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    /// The songs smart downloads added and that are still downloaded.
    var addedIds: Set<String> {
        let added = Set(UserDefaults.standard.stringArray(forKey: Self.addedKey) ?? [])
        return added.filter { DownloadManager.shared.isDownloaded($0) }
    }

    private var added: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.addedKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: Self.addedKey) }
    }

    private var declined: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.declinedKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue.suffix(500)), forKey: Self.declinedKey) }
    }

    /// The listener removed this download by hand: smart downloads leaves it alone from now on.
    func userRemoved(_ id: String) {
        guard added.contains(id) else { return }
        added.remove(id)
        declined.insert(id)
    }

    /// Whether the phone is in a state to download now.
    var conditionsMet: Bool {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let charging = device.batteryState == .charging || device.batteryState == .full
        let network = NetworkStatus.shared
        return SmartDownloadsMath.canRun(wifi: network.isWiFi, expensive: network.isExpensive, charging: charging,
                                         lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// Runs when the app comes to the front or Wi-Fi connects; at most every 6 hours unless forced.
    func runIfNeeded(force: Bool = false) {
        guard isEnabled, task == nil else { return }
        if !force, let lastRun, Date.now.timeIntervalSince(lastRun) < 6 * 3600 { return }
        guard conditionsMet else { return }
        task = Task { await run(); task = nil }
    }

    /// The background processing task (Wi-Fi and charging): runs now when enabled and the phone is
    /// in a state for it, and returns once done. Cancelling (the task's time is up) stops it between
    /// batches. Returns whether it ran.
    func runForBackgroundTask() async -> Bool {
        guard isEnabled else { return false }
        // Launched for the task, the network monitor hasn't reported its first path yet.
        for _ in 0..<10 where !conditionsMet && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)) }
        guard conditionsMet, !Task.isCancelled else { return false }
        let running: Task<Void, Never>
        if let task { running = task } else {
            running = Task { await run(); task = nil }
            task = running
        }
        await withTaskCancellationHandler { await running.value } onCancel: { running.cancel() }
        return true
    }

    /// Turned off: the songs it added are removed (the listener's own downloads stay). All at once,
    /// with the other profiles' libraries read once and off the main thread (see `delete(_:bySmartDownloads:)`).
    func disable() {
        task?.cancel()
        task = nil
        let ids = added
        added = []
        for id in ids { DownloadManager.shared.cancel(id) }
        Task { await DownloadManager.shared.delete(ids, bySmartDownloads: true) }
    }

    private func run() async {
        isRunning = true
        defer { isRunning = false }
        let library = LibraryStore.shared, downloads = DownloadManager.shared
        let target = SmartDownloadsMath.selection(plays: library.plays(since: .now.addingTimeInterval(-SmartDownloadsMath.window)),
                                                  liked: library.data.likedSongs, affinity: AffinityStore.shared.data, now: .now)
        let downloaded = Set(library.data.downloads.map(\.song.id)).filter { downloads.isDownloaded($0) }
        let plan = SmartDownloadsMath.plan(target: target, downloaded: downloaded, smartAdded: added, declined: declined)
        Self.log.info("smart downloads: \(target.count) wanted, \(plan.download.count) to fetch, \(plan.remove.count) to remove")
        // The plan is this profile's top songs: after a switch to another profile the rest would be
        // downloaded into its library.
        let profile = library.profiles.activeId
        if !plan.remove.isEmpty {
            added.subtract(plan.remove)
            await downloads.delete(Set(plan.remove), bySmartDownloads: true)
        }
        // Three at a time, checking Wi-Fi and power between batches.
        var queue = plan.download[...]
        while !queue.isEmpty, !Task.isCancelled, isEnabled, conditionsMet, library.profiles.activeId == profile {
            let batch = Array(queue.prefix(3))
            queue = queue.dropFirst(3)
            added.formUnion(batch.map(\.id))
            downloads.download(batch)
            for _ in 0..<300 {
                if Task.isCancelled || batch.allSatisfy({ downloads.active[$0.id] == nil || downloads.active[$0.id].map(Self.isFailed) == true }) { break }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        if queue.isEmpty, !Task.isCancelled {
            lastRun = .now
            UserDefaults.standard.set(lastRun, forKey: Self.lastRunKey)
        }
    }

    private static func isFailed(_ state: DownloadManager.State) -> Bool {
        if case .failed = state { return true }
        return false
    }
}
